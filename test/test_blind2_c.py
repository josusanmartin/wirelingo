"""Blind protocol test, round 2 (docs/blind2/): TM1637, M-Bus, RDM and PSI5
firmware on the RTL, through the real SPI host port, at 48 MHz.

Each test loads its firmware over SPI, feeds its FIFO over SPI, and runs the
pins-only far end of test/model/ against the pads: tm1637_device.py,
mbus_device.py, rdm_device.py, psi5_device.py. The far ends react to value
changes of the pads and drive back at the nanosecond their own schedule
says, not at a clock edge. Every test is a few milliseconds of bus time.

The clock is 20.834 ns (48 MHz to the simulator's picosecond: 32 ppm slow),
so a figure that is N clocks long measures N * 20.834 ns here.

    make COCOTB_TEST_MODULES=test_blind2_c
    make COCOTB_TEST_MODULES=test_blind2_c COCOTB_TEST_FILTER=rdm_
"""
import importlib.util
import pathlib
import sys

import cocotb
from cocotb.triggers import First, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, sim

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "model"))
import mbus_device as mb
import psi5_device as ps
import rdm_device as rd
import tm1637_device as tm

_spec = importlib.util.spec_from_file_location("pe_post_freeze", HERE / "test_post_freeze.py")
PF = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(PF)
T = PF.T
FW = HERE.parent / "firmware"
CLK_NS = 20.834                     # 48 MHz
SLOW = CLK_NS * 48e6 / 1e9          # 1.000032: this clock against an exact 48 MHz


def bits(v):
    """An integer from a logic value, with x/z read as 0."""
    s = str(v)
    return sum(1 << i for i, c in enumerate(reversed(s)) if c == "1")


def near(got, clocks_at_48mhz_ns, tol=2.0):
    """A pad-to-pad time against its design value (given for an exact 48 MHz)."""
    return abs(got - clocks_at_48mhz_ns * SLOW) <= tol


class FarEnd:
    """Runs a device model against the pads. look(t, uo, uio_out, uio_oe)
    hands it the chip's levels and then puts the model's own outputs on the
    board side (ui_in, or the external uio drivers); next_change(t) says when
    the model wants to be looked at again without a pad having moved."""

    def __init__(self, dut, look, next_change):
        self.dut, self.look, self.next_change = dut, look, next_change
        self.task = cocotb.start_soon(self.run())

    @staticmethod
    def now():
        return get_sim_time(unit="ps") / 1000

    async def run(self):
        d = self.dut
        while True:
            t = self.now()
            self.look(t, bits(d.uo_out.value), bits(d.uio_out.value), bits(d.uio_oe.value))
            trig = [ValueChange(d.uo_out), ValueChange(d.uio_out), ValueChange(d.uio_oe)]
            nc = self.next_change(t)
            if nc is not None:
                trig.append(Timer(max(1, round((nc - t) * 1000)), unit="ps"))
            await First(*trig)
            await Timer(1, unit="ps")   # let every pad of this edge settle

    def stop(self):
        self.task.cancel()


async def end_word(spi, core=0, limit=6000):
    """The words of one exchange: everything up to a word with bit 31 set."""
    words = []
    for _ in range(limit):
        words += await PF.drain(spi, core)
        if words and words[-1] >> 31:
            return words
    raise AssertionError(f"no end word over SPI: {[hex(w) for w in words]}")


# ------------------------------------------------------------------ TM1637

TM_DIO, TM_CLK = 0, 1


async def tm_start(dut, dev):
    spi = await T.setup(dut, clock_ns=CLK_NS)
    dut.pull_up.value = 3
    await spi.write(sim.A_POUT, [3])            # released, before open drain is switched on
    await spi.write(sim.A_OD, [3])
    state = [None]

    def look(t, uo, uio_out, uio_oe):
        low = uio_oe & ~uio_out
        dev.feed(t, (low >> TM_CLK) & 1, (low >> TM_DIO) & 1)
        drv = dev.drive(t)
        if drv != state[0]:
            state[0] = drv
            T.EXT.set(TM_CLK, drv[0], 0)
            T.EXT.set(TM_DIO, drv[1], 0)
    fe = FarEnd(dut, look, dev.next_change)
    prog = asm.assemble((FW / "tm1637.pasm").read_text(), {"CLK": TM_CLK, "DIO": TM_DIO})
    await T.run_program(spi, 0, prog)
    return spi, fe


async def tm_txn(spi, bs, read=False):
    bs = bytes(bs)
    ws = [len(bs) | (read << 8)] + [int.from_bytes(bs[i:i + 4], "little") for i in range(0, len(bs), 4)]
    await PF.push_all(spi, 0, ws)
    for _ in range(4000):
        got = await PF.drain(spi, 0)
        if got:
            assert len(got) == 1, got
            return got[0]
    raise AssertionError("no reply over SPI")


@cocotb.test()
async def tm_display_and_key(dut):
    """The datasheet's flow (data command, address + 6 bytes, display on) and a
    key read, with the far end's 1.2 us pull-up rise; every figure it measured."""
    dev = tm.Tm1637(key=tm.key_code(2, 3))
    spi, fe = await tm_start(dut, dev)
    segs = [0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D]
    assert await tm_txn(spi, [0x40]) == 1 << 12
    assert await tm_txn(spi, [0xC0] + segs) == 7 << 12
    assert await tm_txn(spi, [0x8F]) == 1 << 12
    assert await tm_txn(spi, [0x42], read=True) == (1 << 12) | 0xED
    await PF.wait_ns(dut, 30e3, CLK_NS)
    fe.stop()
    assert dev.ram == segs and dev.on and dev.brightness == 7
    assert dev.transactions() == [[0x40], [0xC0] + segs, [0x8F], [0x42, ("key", 0xED)]]
    assert not dev.errors, dev.errors
    dut._log.info(f"TM1637: smallest figures at the device's pins {dev.seen}")
    want = {"start_hold": 5000, "clk_low": 6200, "clk_high": 3800, "period": 11000, "period_key": 10000,
            "setup": 3000, "hold": 6800, "stop_setup": 5000}
    for k, v in want.items():
        assert near(dev.seen[k], v), (k, dev.seen[k], v)


@cocotb.test()
async def tm_nack_and_absent(dut):
    """A device that refuses the fourth byte, then no device at all: both are
    reported, the unsent bytes leave the FIFO, a STOP is still sent."""
    dev = tm.Tm1637(nack_at=3)
    spi, fe = await tm_start(dut, dev)
    assert await tm_txn(spi, [0xC0, 1, 2, 3, 4, 5, 6]) == 0x100 | (3 << 12)
    assert dev.bytes_seen() == [0xC0, 1, 2]
    dev.nack_at, dev.present = None, False
    assert await tm_txn(spi, [0xC0, 9, 8, 7, 6, 5, 4]) == 0x100
    dev.present = True
    assert await tm_txn(spi, [0xC1, 0x77]) == 2 << 12
    await PF.wait_ns(dut, 30e3, CLK_NS)
    fe.stop()
    assert dev.ram[:4] == [1, 0x77, 0, 0] and not dev.errors, (dev.ram, dev.errors)
    assert [k for _, k, _ in dev.log].count("stop") == 3


# ------------------------------------------------------------------ M-Bus

MB_TX, MB_RX, MB_BAUD = 8, 16, 38400


async def mb_start(dut, dev):
    spi = await T.setup(dut, clock_ns=CLK_NS)
    spi.set_low_inputs(1)
    await spi.write(sim.A_POUT, [1 << MB_TX])
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [mb.CRCCTRL])
    state = [1]

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1)
        v = dev.drive(t)
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v)
    fe = FarEnd(dut, look, dev.next_change)
    prog = asm.assemble((FW / "mbus_master.pasm").read_text(), mb.defines(dev.baud, MB_TX, MB_RX))
    await T.run_program(spi, 0, prog, clkdiv=mb.clkdiv(dev.baud)[0])
    return spi, fe


@cocotb.test()
async def mbus_snd_nke(dut):
    """SND_NKE answered with E5 at 38400 baud (CLKDIV 78.125), through a
    level converter that echoes: 2.3 ms of bus time. Bit edges on the grid."""
    dev = mb.MbusSlave(addr=1, baud=MB_BAUD, echo=True)
    spi, fe = await mb_start(dut, dev)
    await PF.push_all(spi, 0, mb.request_words([0x40, 1]))
    data, end = mb.parse(await end_word(spi), MB_BAUD)
    fe.stop()
    assert data == b"\xE5" and end["type"] == mb.T_SINGLE and end["flags"] == 0, (data, end)
    assert dev.requests[0][1] == bytes.fromhex("1040014116") and not dev.errors, dev.errors
    dut._log.info(f"M-Bus: reply after {end['turnaround_bits']:.2f} bit times; far end saw {dev.seen}")
    assert 11.0 <= end["turnaround_bits"] <= 11.13
    assert dev.seen["grid_ns"] <= 11 * 26041.667 * (SLOW - 1) + 1 and abs(dev.seen["pause_ns"]) <= 11


@cocotb.test()
async def mbus_req_ud2_bad_checksum(dut):
    """REQ_UD2 answered by a RSP_UD long frame whose checksum is wrong: the
    characters arrive, and the end word says the checksum failed."""
    dev = mb.MbusSlave(addr=5, baud=MB_BAUD, fault="cs", data=b"\x34\x12")
    spi, fe = await mb_start(dut, dev)
    await PF.push_all(spi, 0, mb.request_words([0x5B, 5]))
    data, end = mb.parse(await end_word(spi), MB_BAUD)
    fe.stop()
    assert data == dev.replies[0][1] and len(data) == 12
    assert end["flags"] == mb.F_CS and end["type"] == mb.T_LONG, end
    assert not dev.errors, dev.errors


@cocotb.test()
async def mbus_req_ud2(dut):
    """The same exchange, good: a 12-character RSP_UD, no flag."""
    dev = mb.MbusSlave(addr=5, baud=MB_BAUD, data=b"\x34\x12")
    spi, fe = await mb_start(dut, dev)
    await PF.push_all(spi, 0, mb.request_words([0x5B, 5]))
    data, end = mb.parse(await end_word(spi), MB_BAUD)
    fe.stop()
    assert data == mb.long_frame(0x08, 5, 0x72, b"\x01\x34\x12")
    assert end["flags"] == 0 and end["type"] == mb.T_LONG and not dev.errors, (end, dev.errors)


# ------------------------------------------------------------------ RDM

RDM_TX, RDM_DE, RDM_RX = 8, 9, 16
RDM_CTL, RDM_UID = 0x7FF0000000C1, 0x7FF012345678


async def rdm_start(dut, bus):
    spi = await T.setup(dut, clock_ns=CLK_NS)
    spi.set_low_inputs(1)
    await spi.write(sim.A_POUT, [1 << RDM_TX])
    state = [1]

    def look(t, uo, uio_out, uio_oe):
        bus.feed(t, uo & 1, (uo >> 1) & 1)
        v = bus.drive(t)
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v)
    fe = FarEnd(dut, look, bus.next_change)
    prog = asm.assemble((FW / "rdm_ctrl.pasm").read_text(), {"TX": RDM_TX, "DE": RDM_DE, "RX": RDM_RX})
    await T.run_program(spi, 0, prog)
    return spi, fe


async def rdm_req(spi, pkt, mode):
    await PF.push_all(spi, 0, rd.request_words(pkt[:-2], mode))
    return rd.parse(await end_word(spi))


@cocotb.test()
async def rdm_get(dut):
    """GET DMX_START_ADDRESS: BREAK, MAB, 26 slots with the checksum added
    here, the line turned around, the responder's 28 slots back with a good
    checksum. The controller's figures against Table 3-1 and 3.1.3."""
    r1 = rd.Responder(RDM_UID)
    bus = rd.Bus([r1])
    spi, fe = await rdm_start(dut, bus)
    s, f, ta = await rdm_req(spi, rd.packet(RDM_UID, RDM_CTL, 1, 1, rd.CC_GET, rd.PID_START_ADDRESS), 1)
    fe.stop()
    assert f == 0 and s == r1.sent[0][3] and s[24:26] == b"\x00\x01", (hex(f), s.hex())
    assert not bus.errors, bus.errors
    dut._log.info(f"RDM: response seen {ta} us after our packet; the line model measured {bus.seen}")
    assert 200.0 <= ta <= 201.0
    assert near(bus.seen["break"][0], 184000) and near(bus.seen["mab"][0], 16000)
    assert bus.seen["grid"][1] <= 2 and abs(bus.seen["interslot"][1]) <= 2 and abs(bus.seen["de_off"][1]) <= 2


@cocotb.test()
async def rdm_bad_checksum(dut):
    """A response whose checksum is wrong is reported, not passed as good."""
    r1 = rd.Responder(RDM_UID, fault="cs")
    bus = rd.Bus([r1])
    spi, fe = await rdm_start(dut, bus)
    s, f, ta = await rdm_req(spi, rd.packet(RDM_UID, RDM_CTL, 7, 1, rd.CC_GET, rd.PID_START_ADDRESS), 1)
    fe.stop()
    assert f == rd.F_CS and s == r1.sent[0][3], (hex(f), s.hex())
    assert not bus.errors, bus.errors


@cocotb.test()
async def rdm_discovery(dut):
    """DISC_UNIQUE_BRANCH: the response without a BREAK (7 preamble slots,
    separator, encoded UID and checksum) is taken and its checksum verified;
    the end word comes 5.8 ms after the request, as Table 3-2 requires."""
    r1 = rd.Responder(RDM_UID)
    bus = rd.Bus([r1])
    spi, fe = await rdm_start(dut, bus)
    pd = bytes(6) + (0xFFFFFFFFFFFE).to_bytes(6, "big")
    t0 = get_sim_time(unit="ns")
    s, f, ta = await rdm_req(spi, rd.packet(rd.BROADCAST, RDM_CTL, 1, 1, rd.CC_DISC, rd.PID_DUB, pd), 2)
    t1 = get_sim_time(unit="ns")
    fe.stop()
    assert f == rd.F_DUB and rd.dub_decode(s) == (RDM_UID, True), (hex(f), s.hex())
    assert not bus.errors, bus.errors
    assert t1 - bus.packets[0][1] >= 5.8e6 and t1 - t0 < 8.5e6


# ------------------------------------------------------------------ PSI5

PS_SYNC, PS_RX = 10, 17


async def ps_run(dut, sensors, n, check, periods):
    spi = await T.setup(dut, clock_ns=CLK_NS)
    bus = ps.Psi5Bus(sensors)
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [ps.CRCCTRL[check]])
    state = [0]

    def look(t, uo, uio_out, uio_oe):
        bus.feed(t, (uo >> (PS_SYNC - 8)) & 1)
        v = bus.drive(t)
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v << (PS_RX - 16))
    fe = FarEnd(dut, look, bus.next_change)
    prog = asm.assemble((FW / "psi5_ecu.pasm").read_text(), ps.defines(PS_SYNC, PS_RX, n, check))
    await T.run_program(spi, 0, prog)
    words = []
    while len(bus.syncs) <= periods:
        words += await PF.drain(spi, 0)
    words += await PF.drain(spi, 0)
    fe.stop()
    return bus, ps.frames(words, n)


@cocotb.test()
async def psi5_three_slots_parity(dut):
    """Three sensors in three slots for three sync periods (1.5 ms), bit times
    8.0, 8.4 and 7.6 us; the third sensor's parity bit is wrong. Sync period
    500 us to the clock; every frame at its slot time."""
    s = [ps.Sensor(44.0, values=[0x155, 0x2AA, 0x3FF]), ps.Sensor(181.3, bit_us=8.4, values=[1, 2, 3]),
         ps.Sensor(328.9, bit_us=7.6, values=[0x200, 0x100, 0x080], fault="check")]
    bus, got = await ps_run(dut, s, 10, "parity", 3)
    dut._log.info(f"PSI5: {[(hex(g[0]), hex(g[2]), g[3]) for g in got]}; far end saw {bus.seen}")
    assert [g[0] for g in got] == [0x155, 1, 0x200, 0x2AA, 2, 0x100, 0x3FF, 3, 0x080]
    assert [g[2] for g in got] == [0, 0, ps.F_CHECK] * 3
    for i, g in enumerate(got):
        want = s[i % 3].slot / 1000 + (s[i % 3].tbit - 8000) / 2000
        assert abs(g[3] - want) <= 0.3, (i, g[3], want)
    assert not bus.errors, bus.errors
    assert near(bus.seen["sync_period"][0], 500000, 1) and near(bus.seen["sync_period"][1], 500000, 1)
    assert near(bus.seen["sync_width"][0], 31000, 1)


@cocotb.test()
async def psi5_crc_frames(dut):
    """16-bit frames with the 3-bit CRC, one sensor good, one with a flipped
    data bit, one cut short: flags per frame."""
    s = [ps.Sensor(44.0, n=16, check="crc", values=[0x1234, 0xFFFF, 0xA5A5]),
         ps.Sensor(210.0, n=16, check="crc", values=[0x0F0F] * 3, fault="data"),
         ps.Sensor(380.0, n=16, check="crc", values=[0x8001] * 3, fault="short")]
    bus, got = await ps_run(dut, s, 16, "crc", 3)
    assert [(g[0], g[2]) for g in got[0::3]] == [(0x1234, 0), (0xFFFF, 0), (0xA5A5, 0)], got
    assert all(g[2] == ps.F_CHECK for g in got[1::3]) and all(g[2] & ps.F_VIOL for g in got[2::3]), got
    assert len(got) == 9 and not bus.errors, bus.errors
