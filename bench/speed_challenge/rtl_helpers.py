"""Shared cocotb helpers for Gate 2 (RTL) and Gate 3 (post-layout SDF) challengers.

Provides conflict-free shared `ui_in` ownership so external protocol drivers on
`ui[1:0]` (or `ui[4:0]` when idle) never collide with the QSPI hostport on `ui[7:2]`,
plus strict zero-X/Z verification on active output pins.
"""
import os
import pathlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer

from pe import asm, host, sim
from pe.profile import Profile

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = CHALLENGE_DIR.parents[1]
FW_DIR = CHALLENGE_DIR / "firmware"
MAIN_FW_DIR = REPO_ROOT / "firmware"

PROFILE = Profile("ttihp27a", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
CLK_NS = float(os.environ.get("PE_CLK_NS", "20.0"))
HOST_SCK_NS = float(os.environ.get("SPEED_HOST_SCK_NS", str(CLK_NS)))
CLOCK_MHZ = 1000.0 / CLK_NS
GATE_NUM = int(os.environ.get("SPEED_GATE", "2"))
SDF_CORNER = os.environ.get("SPEED_SDF_CORNER", "none")
NETLIST_SHA = os.environ.get("SPEED_NETLIST_SHA", "")


def load_pasm(name: str, main_repo: bool = False, defines: dict | None = None):
    p = (MAIN_FW_DIR if main_repo else FW_DIR) / name
    return asm.assemble(p.read_text(), defines or {})


def check_resolved(sig, mask: int, label: str = "output") -> int:
    """Return integer value of signal masked by `mask`, asserting zero X/Z on all bits in `mask`."""
    raw = str(sig.value)
    width = len(raw)
    val = 0
    for bit in range(width):
        ch = raw[width - 1 - bit]
        if (mask >> bit) & 1:
            if ch not in ("0", "1"):
                raise AssertionError(f"Unresolved bit '{ch}' on {label}[{bit}] (raw={raw})")
            if ch == "1":
                val |= 1 << bit
        else:
            if ch == "1":
                val |= 1 << bit
    return val


class UiShared:
    """Shared shadow register for dut.ui_in[7:0] preventing concurrent coroutine clobber."""

    def __init__(self, dut):
        self.dut = dut
        self.val = 0x80  # CS_n (ui[7]) high
        dut.ui_in.value = self.val

    def set_bits(self, mask: int, bits: int) -> None:
        self.val = (self.val & ~mask) | (bits & mask)
        self.dut.ui_in.value = self.val

    def set_bit(self, bit: int, v: int) -> None:
        self.set_bits(1 << bit, (1 if v else 0) << bit)


class SpeedHostSpi:
    """Real SPI + Quad-SPI host master through pe_hostport (ui[7:2] in, uo[7:4] out).

    Uses UiShared so ui[1:0] (or ui[4:0] during 1-bit/idle) remain completely intact.
    """

    CS = 7
    SCK = 6
    MOSI = 5
    IO_SHIFT = 2

    def __init__(self, dut, ui: UiShared, period_ns: float = HOST_SCK_NS):
        self.dut = dut
        self.ui = ui
        self.period = period_ns
        self.hi = period_ns * 0.5
        self.lo = period_ns - self.hi
        self.cs_setup = max(period_ns, CLK_NS)
        self.cs_hold = max(period_ns, CLK_NS)
        self.cs_gap = 4.0 * max(period_ns, CLK_NS)
        # Keep 1-bit SPI setup safely slow (~6.25 MHz) even if CLK_NS is overclocked
        self.slow_half = max(4, round(80.0 / CLK_NS))

    async def _wait(self, ns: float):
        if ns > 0:
            await Timer(round(ns * 1000), unit="ps")

    async def write1(self, addr: int, words: list[int], fixed: bool = False):
        """1-bit SPI write (touches only ui[7:5], never ui[4:0])."""
        cmd = host.CMD_WRITE_FIXED if fixed else host.CMD_WRITE
        data = host.spi_frame(cmd, addr, words)
        self.ui.set_bit(self.CS, 0)
        await ClockCycles(self.dut.clk, self.slow_half)
        for byte in data:
            for i in range(7, -1, -1):
                self.ui.set_bit(self.MOSI, (byte >> i) & 1)
                await ClockCycles(self.dut.clk, self.slow_half)
                self.ui.set_bit(self.SCK, 1)
                await ClockCycles(self.dut.clk, self.slow_half)
                self.ui.set_bit(self.SCK, 0)
        await ClockCycles(self.dut.clk, self.slow_half)
        self.ui.set_bit(self.CS, 1)
        await ClockCycles(self.dut.clk, self.slow_half)

    async def read1(self, addr: int, n: int = 1, fixed: bool = False) -> list[int]:
        """1-bit SPI read (touches only ui[7:5] and uo[7])."""
        cmd = host.CMD_READ_FIXED if fixed else host.CMD_READ
        data = host.spi_frame(cmd, addr, nread=n)
        out = bytearray()
        self.ui.set_bit(self.CS, 0)
        await ClockCycles(self.dut.clk, self.slow_half)
        for byte in data:
            r = 0
            for i in range(7, -1, -1):
                self.ui.set_bit(self.MOSI, (byte >> i) & 1)
                await ClockCycles(self.dut.clk, self.slow_half)
                uo = check_resolved(self.dut.uo_out, 0x80, "uo_out(MISO)")
                r = (r << 1) | ((uo >> 7) & 1)
                self.ui.set_bit(self.SCK, 1)
                await ClockCycles(self.dut.clk, self.slow_half)
                self.ui.set_bit(self.SCK, 0)
            out.append(r)
        await ClockCycles(self.dut.clk, self.slow_half)
        self.ui.set_bit(self.CS, 1)
        await ClockCycles(self.dut.clk, self.slow_half)
        r = out[3 + host.READ_DUMMY:]
        return [int.from_bytes(r[4 * i:4 * i + 4], "big") for i in range(n)]

    async def enable_quad(self):
        await self.write1(sim.A_HOSTCFG, [1])

    async def qxfer(self, cmd: int, addr: int, words=(), nread: int = 0, word_pause_clks: int = 0) -> list[int]:
        """Quad-SPI burst transfer at SCK = 1/self.period (up to 50 MHz).
        Touches ui[7:2] only; leaves ui[1:0] completely undisturbed.
        """
        out = []
        self.ui.set_bit(self.CS, 0)
        await self._wait(self.cs_setup)

        async def sck_nib(nib: int, sample_quad: bool = False) -> int:
            self.ui.set_bits(0x3C, (nib & 0xF) << self.IO_SHIFT)
            await self._wait(self.lo)
            r = 0
            if sample_quad:
                uo = check_resolved(self.dut.uo_out, 0xF0, "uo_out(QSPI_IO)")
                r = (uo >> 4) & 0xF
            self.ui.set_bit(self.SCK, 1)
            await self._wait(self.hi)
            self.ui.set_bit(self.SCK, 0)
            return r

        for i in range(7, -1, -1):
            await sck_nib(((cmd >> i) & 1) << 3)
        for i in range(3, -1, -1):
            await sck_nib(addr >> (4 * i))
        for w in words:
            if word_pause_clks > 0:
                await self._wait(word_pause_clks * self.period)
            for i in range(7, -1, -1):
                await sck_nib(w >> (4 * i))
        if nread:
            for _ in range(8):
                await sck_nib(0)
            for _ in range(nread):
                if word_pause_clks > 0:
                    await self._wait(word_pause_clks * self.period)
                w = 0
                for _ in range(8):
                    w = (w << 4) | await sck_nib(0, sample_quad=True)
                out.append(w)

        await self._wait(self.cs_hold)
        self.ui.set_bit(self.CS, 1)
        await self._wait(self.cs_gap)
        return out

    async def qwrite(self, addr: int, words: list[int], fixed: bool = False, word_pause_clks: int = 0):
        await self.qxfer(0x4A if fixed else 0x42, addr, words=words, word_pause_clks=word_pause_clks)

    async def qread(self, addr: int, nread: int = 1, fixed: bool = False, word_pause_clks: int = 0) -> list[int]:
        return await self.qxfer(0x4B if fixed else 0x43, addr, nread=nread, word_pause_clks=word_pause_clks)

    async def apply_quad(self, writes):
        for a, words in host.coalesce(writes):
            await self.qwrite(a, list(words), fixed=False)


_CLOCK_STARTED = False


async def setup_dut(dut, ext_oe: int = 0, ext_val: int = 0, quad: bool = True):
    """Reset the chip cleanly (respecting the >=7-clk CS_n high contract) and return (ui, spi)."""
    global _CLOCK_STARTED
    if not _CLOCK_STARTED:
        cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
        _CLOCK_STARTED = True
    ui = UiShared(dut)
    dut.ena.value = 1
    dut.ext_oe.value = ext_oe
    dut.ext_val.value = ext_val
    dut.pull_up.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 10)  # >= 7 clocks with CS_n high (docs/isa.md §6.1)
    spi = SpeedHostSpi(dut, ui, period_ns=HOST_SCK_NS)
    # Sanity-check frozen 3-core v0.3 ID over real SPI
    chip_id = (await spi.read1(sim.A_ID, 1))[0]
    expected_id = sim.id_value(3, 3)
    assert chip_id == expected_id, f"unexpected chip ID 0x{chip_id:08X} != 0x{expected_id:08X}"
    if quad:
        await spi.enable_quad()
    dut._log.info(
        f"[setup_dut] PASS: chip_id=0x{chip_id:08X} clk={CLK_NS:g}ns host_sck={HOST_SCK_NS:g}ns quad={quad}"
    )
    return ui, spi
