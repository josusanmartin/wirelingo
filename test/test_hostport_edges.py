"""Host port corners through the pins (docs/isa.md §6.1) that test.py's host-port
tests do not reach: an incrementing read that crosses a FIFO address, a FIFO
read cut one SCK before a word's last bit, and whose pins uo[6:4] are in every
phase of a 1-bit and a quad read. test/mutants.py names these as the judges of
three of its `rtl-hostport-*` mutants, which test.py's host-port tests let through.

    make COCOTB_TEST_MODULES=test_hostport_edges
"""
import importlib.util
import pathlib
import random

import cocotb
from cocotb.triggers import ClockCycles

from pe import asm, sim

HERE = pathlib.Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("pe_top_tests", HERE / "test.py")
T = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(T)

FIFO, STATUS = sim.core_reg(0, sim.C_FIFO), sim.core_reg(0, sim.C_STATUS)
ECHO = """
loop:
    pull block
    mov isr, osr
    push block
    jmp loop
"""                                                     # TX FIFO -> RX FIFO


async def echo(dut):
    spi = await T.setup(dut)
    await T.run_program(spi, 0, asm.assemble(ECHO), clkdiv=1 << 8)
    return spi


async def rx_level(spi):
    return (await spi.read(STATUS))[0] >> 4 & 15


def ports(dut, rng):
    """SCK at clk/8, clk/2 and clk, each at a random phase against clk."""
    clk = T.CLK_NS
    return [T.QuadSpi(dut, period=n * clk, phase=rng.uniform(0, clk), cs_setup=clk, cs_hold=clk, cs_gap=4 * clk)
            for n in (8, 2, 1)]


@cocotb.test()
async def test_read_across_a_fifo_address(dut):
    """An incrementing READ pops a FIFO only for the word read at the FIFO's
    address: as its second word, as its first (the word after it is the next
    register's, not a second pop), as its third."""
    rng = random.Random(21)
    spi = await echo(dut)
    for port in ports(dut, rng):
        words = [rng.getrandbits(32) | 1 for _ in range(3)]
        await port.write(FIFO, words, fixed=True)
        await ClockCycles(dut.clk, 50)
        assert await rx_level(spi) == 3
        assert (await port.read(sim.core_reg(0, sim.C_OSR), 2))[1] == words[0]
        assert await rx_level(spi) == 2
        assert (await port.read(FIFO, 2))[0] == words[1]
        assert await rx_level(spi) == 1
        assert (await port.read(sim.core_reg(0, sim.C_ISR), 3))[2] == words[2]
        assert await rx_level(spi) == 0


async def quad_read(port, cmd, addr, nibbles, watch=lambda phase, pins: None):
    """A quad read cut after `nibbles` data nibbles (QuadSpi.qxfer reads whole
    words). `watch` sees uo[7:4] before each SCK rise, with the phase's name."""
    await port.wait(port.phase)
    port._set(port.CS, 0)
    await port.wait(port.cs_setup)

    async def clock(nib, phase):
        port.ui = (port.ui & ~(0xF << port.IO)) | ((nib & 0xF) << port.IO)
        port.dut.ui_in.value = port.ui
        await port.wait(port.lo)
        pins = (int(port.dut.uo_out.value) >> 4) & 0xF
        watch(phase, pins)
        port._set(port.SCK, 1)
        await port.wait(port.hi)
        port._set(port.SCK, 0)
        return pins
    for i in range(7, -1, -1):
        await clock(((cmd >> i) & 1) << 3, "command")
    for i in range(3, -1, -1):
        await clock(addr >> (4 * i), "address")
    for _ in range(8):
        await clock(0, "dummy")
    got = [await clock(0, "data") for _ in range(nibbles)]
    await port.wait(port.cs_hold)
    port._set(port.CS, 1)
    await port.wait(port.cs_gap)
    return got


@cocotb.test()
async def test_read_cut_before_the_last_bit(dut):
    """A FIFO word is popped only once its last bit has been clocked out: a
    1-bit read cut after 31 of the word's 32 bits, and a quad read cut after 7
    of its 8 nibbles, pop nothing, and the next whole read returns the word."""
    rng = random.Random(22)
    spi = await echo(dut)
    await spi.write(sim.A_HOSTCFG, [1])                     # QUAD_EN
    for port in ports(dut, rng):
        for quad in (False, True):
            word = rng.getrandbits(32) | 1
            await port.write(FIFO, [word], fixed=True)
            await ClockCycles(dut.clk, 50)
            assert await rx_level(spi) == 1
            if quad:
                assert await quad_read(port, 0x4B, FIFO, 7) == [word >> 4 * i & 15 for i in range(7, 0, -1)]
            else:
                port.abort_bits = 8 + 16 + 8 + 31             # command, address, dummy, 31 data bits
                await port.read(FIFO, fixed=True)
                port.abort_bits = None
            await ClockCycles(dut.clk, 20)
            assert await rx_level(spi) == 1, (port.hi + port.lo, quad)
            if quad:
                assert await port.qxfer(0x4B, FIFO, nread=1) == [word]
            else:
                assert await port.read(FIFO, fixed=True) == [word]
            assert await rx_level(spi) == 0


@cocotb.test()
async def test_uo_pins_in_each_read_phase(dut):
    """uo[6:4] are the cores' pins in a 1-bit read from end to end, QUAD_EN or
    not, and in a quad read's command, address and dummy clocks; the port takes
    them for a quad read's data alone."""
    rng = random.Random(23)
    spi = await T.setup(dut)
    await spi.write(sim.A_POUT, [0x7F00])                   # uo[6:0] high, from the PIN_OUT register
    for port in ports(dut, rng):
        for quad_en in (0, 1):
            await spi.write(sim.A_HOSTCFG, [quad_en])
            taken = []

            async def watch_one_bit():
                while True:
                    await ClockCycles(dut.clk, 1)
                    taken.append((int(dut.uo_out.value) >> 4) & 7)
            watcher = cocotb.start_soon(watch_one_bit())
            assert await port.read(sim.A_ID, 2) == [T.BUILD_ID, 0]
            watcher.cancel()
            assert taken and set(taken) == {7}, (port.hi + port.lo, quad_en, sorted(set(taken)))
        seen = {}
        nibbles = await quad_read(port, 0x43, sim.A_ID, 8,
                                  lambda phase, pins: seen.setdefault(phase, set()).add(pins & 7))
        assert sum(n << 4 * i for i, n in enumerate(reversed(nibbles))) == T.BUILD_ID
        assert seen["command"] == seen["address"] == seen["dummy"] == {7}, seen
        assert (int(dut.uo_out.value) >> 4) & 7 == 7
    await spi.write(sim.A_HOSTCFG, [0])
