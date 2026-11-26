"""Blind protocol test, round 2 (docs/blind2/): four protocols from the public
candidate list, firmware only on the frozen chip, on the RTL through the real
SPI host port at the release chip's 48 MHz.

Each test loads the firmware over SPI, feeds its FIFO over SPI and runs a
pins-only far end written from the public specification (test/model/
microwire_device.py, sdi12_device.py, asi_device.py, spc_device.py). The far
end reacts to value changes of the pads and drives back at the nanosecond its
source says, not at a clock edge. Every test is short in simulated time so
that the file can also run on the gate-level netlist (flow/gl_module_test.py
--module test_blind2_a); nothing here has run there yet.

    make COCOTB_TEST_MODULES=test_blind2_a
    make COCOTB_TEST_MODULES=test_blind2_a COCOTB_TEST_FILTER=mw_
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
import asi_device as ad
import microwire_device as mw
import sdi12_device as sd
import spc_device as sp

_spec = importlib.util.spec_from_file_location("pe_post_freeze", HERE / "test_post_freeze.py")
PF = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(PF)
T = PF.T
FW = HERE.parent / "firmware"
CLK = 20.834                          # 48 MHz within the simulator's 1 ps


def bits(v):
    """An integer from a logic value, with x/z read as 0."""
    s = str(v)
    return sum(1 << i for i, c in enumerate(reversed(s)) if c == "1")


def clocks(ns):
    """A time in whole 48 MHz clocks (the RTL's edges are on that grid)."""
    return round(ns / CLK)


class FarEnd:
    """Runs a device against the pads. feed(t_ns, uo, uio_out, uio_oe) hands
    it the levels; apply(t_ns) drives what it answers (ui bits through the SPI
    object, uio bits through T.EXT); dev.next_change(t) says when to look
    again without a pad change."""

    def __init__(self, dut, dev, feed, apply):
        self.dut, self.dev, self.feed, self.apply = dut, dev, feed, apply
        self.task = cocotb.start_soon(self.run())

    @staticmethod
    def now():
        return get_sim_time(unit="ps") / 1000

    async def run(self):
        d = self.dut
        while True:
            t = self.now()
            self.feed(t, bits(d.uo_out.value), bits(d.uio_out.value), bits(d.uio_oe.value))
            self.apply(t)
            trig = [ValueChange(d.uo_out), ValueChange(d.uio_out), ValueChange(d.uio_oe)]
            nc = self.dev.next_change(t)
            if nc is not None:
                trig.append(Timer(max(1, round((nc - t) * 1000)), unit="ps"))
            await First(*trig)
            await Timer(1, unit="ps")   # let every pad of this edge settle

    def stop(self):
        self.task.cancel()


async def reply(spi, core=0, n=1, limit=20_000):
    """n words from a core's RX FIFO, polling STATUS over SPI."""
    out = []
    for _ in range(limit):
        out += await PF.drain(spi, core)
        if len(out) >= n:
            assert len(out) == n, out
            return out
    raise AssertionError(f"no reply over SPI: {out}")


async def command(spi, word, n=1, core=0):
    await spi.write(sim.core_reg(core, sim.C_FIFO), [word], fixed=True)
    return await reply(spi, core, n)


# ------------------------------------------------------------------ MicroWire

MW_CS, MW_CLK, MW_DI, MW_DO = 9, 8, 10, 16          # uo1, uo0, uo2, ui0
MW_NODUMMY, MW_TIMEOUT, MW_NOBUSY = 1 << 16, 1 << 17, 1 << 18
MW_READ, MW_WRITE, MW_ERASE = 2, 1, 3


def mw_ins(op, addr, data=0, count=1):
    return (1 << 31) | (op << 29) | (addr << 23) | (data << 7) | (count - 1 if op == MW_READ else 0)


MW_EWEN, MW_EWDS = mw_ins(0, 0x30), mw_ins(0, 0)


def mw_prog(pn=2, pt=40000):
    return asm.assemble((FW / "microwire_93c.pasm").read_text(),
                        {"CS": MW_CS, "DO": MW_DO, "ABITS": 6, "DBITS": 16, "PN": pn, "PT": pt})


def mw_farend(dut, spi, dev):
    def feed(t, uo, uio_out, uio_oe):
        dev.feed(t, (uo >> (MW_CS - 8)) & 1, (uo >> (MW_CLK - 8)) & 1, (uo >> (MW_DI - 8)) & 1)

    state = [None]

    def apply(t):
        level, oe = dev.drive(t)
        v = level if oe else 1                      # the board's pull-up on DO
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v)

    return FarEnd(dut, dev, feed, apply)


async def mw_start(dut, dev, **fw):
    spi = await T.setup(dut, clock_ns=CLK)
    spi.set_low_inputs(1)
    fe = mw_farend(dut, spi, dev) if dev else None
    await T.run_program(spi, 0, mw_prog(**fw), out_pins=(MW_DI, 1), in_pins=MW_DO, side_pins=MW_CLK)
    return spi, fe


@cocotb.test()
async def mw_write_read_figures(dut):
    """EWEN, two WRITEs with the ready/busy poll (a 150 us cycle), a
    sequential READ, an ERASE; then every input time of the data sheet's
    Table 1-2 as the far end measured it at the pads."""
    dev = mw.Eeprom93(twc=150e3)
    spi, fe = await mw_start(dut, dev)
    assert await command(spi, mw_ins(MW_WRITE, 5, 0xA55A)) == [MW_NOBUSY]     # write-disabled after power-on
    assert await command(spi, MW_EWEN) == [0]
    assert await command(spi, mw_ins(MW_WRITE, 5, 0xA55A)) == [0]
    assert await command(spi, mw_ins(MW_WRITE, 6, 0x1234)) == [0]
    assert dev.mem[5:7] == [0xA55A, 0x1234]
    assert await command(spi, mw_ins(MW_READ, 5, count=3), 3) == [0xA55A, 0x1234, 0xFFFF]
    assert await command(spi, mw_ins(MW_ERASE, 5)) == [0]
    assert await command(spi, mw_ins(MW_READ, 5)) == [0xFFFF]
    fe.stop()
    assert not dev.errors, dev.errors
    assert dev.extra_clocks == 0
    seen = {k: clocks(v) for k, v in dev.seen.items()}
    dut._log.info(f"B2 MicroWire: smallest figures at the pads, ns {dev.seen}")
    # in 48 MHz clocks: 750, 500, 500, 1000, 500, 500, 250, 500 ns
    assert seen == {"tCSS": 36, "tCKH": 24, "tCKL": 24, "period": 48, "tDIS": 24, "tDIH": 24,
                    "tCSH": 12, "tCSL": 24}, seen
    tm = mw.LC_2V5
    assert all(dev.seen[k] >= v for k, v in (("tCSS", tm.tcss), ("tCKH", tm.tckh), ("tCKL", tm.tckl),
                                             ("period", tm.period), ("tDIS", tm.tdis), ("tDIH", tm.tdih),
                                             ("tCSL", tm.tcsl)))


@cocotb.test()
async def mw_stuck_busy_and_empty_socket(dut):
    """A device that never leaves busy: TIMEOUT after the build's 2 waits of
    200 ticks, and the core goes on. Then no device at all: a READ reports the
    missing dummy zero, a WRITE the missing busy."""
    dev = mw.Eeprom93(stuck_busy=True)
    spi, fe = await mw_start(dut, dev, pn=2, pt=199)
    assert await command(spi, MW_EWEN) == [0]
    t0 = FarEnd.now()
    assert await command(spi, mw_ins(MW_WRITE, 3, 0xBEEF)) == [MW_TIMEOUT]
    dut._log.info(f"B2 MicroWire: TIMEOUT reported {(FarEnd.now() - t0) / 1e3:.1f} us after the push")
    dev.t_done = 0                                  # the device recovers
    assert await command(spi, mw_ins(MW_READ, 3)) == [0xBEEF]
    assert not dev.errors, dev.errors
    fe.stop()
    spi.set_low_inputs(1)                           # the socket is empty: only the pull-up
    assert await command(spi, mw_ins(MW_READ, 3)) == [MW_NODUMMY | 0xFFFF]
    assert await command(spi, mw_ins(MW_WRITE, 3, 0)) == [MW_NOBUSY]


@cocotb.test()
async def mw_read_sample_point(dut):
    """DO is sampled 22 clocks (458 ns) after the CLK pad rises: a device with
    tPD = 440 ns reads right, one with 480 ns reads the complement the far end
    drives until its data is valid. The data sheet's maximum is 250 ns."""
    dev = mw.Eeprom93(mem=[0xA5C3] * 64)
    spi, fe = await mw_start(dut, dev)
    assert await command(spi, mw_ins(MW_READ, 9)) == [0xA5C3]
    dev.tm = dev.tm._replace(tpd=440)
    assert await command(spi, mw_ins(MW_READ, 9)) == [0xA5C3]
    dev.tm = dev.tm._replace(tpd=480)
    assert await command(spi, mw_ins(MW_READ, 9)) == [0x5A3C]
    fe.stop()


# ------------------------------------------------------------------ SDI-12

SDI_TX, SDI_DE, SDI_RX = 8, 9, 16                   # uo0, uo1, ui0
SDI_SPEED = 125                                     # see the tests' docstrings
SDI_LAT, SDI_END = 0x4000, 0x8000
SDI_FERR, SDI_PERR, SDI_NORESP = 0x100, 0x200, 0x100
SDI_TICK_MS = 1 / 1.2 / 32


def sdi_words(text, brk=True, wait=640):
    b = text.encode("latin-1")
    return [len(b) | (brk << 8) | (wait << 16)] + [int.from_bytes(b[i:i + 4], "little") for i in range(0, len(b), 4)]


def sdi_farend(dut, spi, dev):
    pins = [0, 0]

    def feed(t, uo, uio_out, uio_oe):
        pins[0], pins[1] = (uo >> (SDI_TX - 8)) & 1, (uo >> (SDI_DE - 8)) & 1
        dev.feed(t, pins[0], pins[1])

    state = [None]

    def apply(t):
        level, oe = dev.drive(t)
        v = pins[0] if pins[1] else (level if oe else 0)        # nobody driving: marking
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v)

    return FarEnd(dut, dev, feed, apply)


async def sdi_start(dut, dev):
    """CLKDIV 10 at 48 MHz: the firmware's ticks, 125 times faster than the
    1200 baud divider (1250), with a sensor whose times are all 1/125."""
    spi = await T.setup(dut, clock_ns=CLK)
    fe = sdi_farend(dut, spi, dev)
    prog = asm.assemble((FW / "sdi12_recorder.pasm").read_text(), {"TX": SDI_TX, "DE": SDI_DE, "RX": SDI_RX})
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [0x100001])
    await T.run_program(spi, 0, prog, out_pins=(SDI_TX, 1), in_pins=SDI_RX, clkdiv=(1250 // SDI_SPEED) << 8)
    return spi, fe


async def sdi_cmd(spi, text, brk=True):
    await PF.push_all(spi, 0, sdi_words(text, brk))
    recs = []
    for _ in range(20_000):
        recs += await PF.drain(spi, 0)
        if recs and recs[-1] & SDI_END:
            chars = [r for r in recs if not r & (SDI_LAT | SDI_END)]
            return recs, "".join(chr(r & 0x7F) for r in chars), chars
    raise AssertionError(f"no end record: {recs}")


@cocotb.test()
async def sdi_break_command_response(dut):
    """Break, marking, `0!`, release, the sensor's `0<CR><LF>` 9 ms later;
    then `0D0!` without a break. The sensor's figures against section 7 of
    the specification, in its milliseconds. The run is the 1200 baud waveform
    in ticks with the divider at 1/125 (the true rate, CLKDIV 1250, runs on
    the cycle model: test_true_rate_exchange_and_figures)."""
    dev = sd.Sdi12Sensor(speed=SDI_SPEED, resp_ms=9.0, values="+1.2")
    spi, fe = await sdi_start(dut, dev)
    recs, text, chars = await sdi_cmd(spi, "0!")
    assert text == "0\r\n" and recs[-1] == SDI_END | 3 and not any(c & 0x300 for c in chars), recs
    lat = next(r & 0x3FFF for r in recs if r & SDI_LAT)
    dut._log.info(f"B2 SDI-12: figures {dev.seen}, latency record {lat} ticks = {(lat + 4) * SDI_TICK_MS:.3f} ms")
    assert 0 <= (lat + 4) * SDI_TICK_MS - 9.0 < SDI_TICK_MS + 0.005
    recs, text, chars = await sdi_cmd(spi, "0D0!", brk=False)
    assert text == "0+1.2\r\n" and recs[-1] == SDI_END | 7, recs
    fe.stop()
    assert dev.commands == ["0!", "0D0!"] and not dev.errors and not dev.ignored, (dev.errors, dev.ignored)
    seen = dev.seen
    assert abs(seen["break_ms"] - 12.5) < 0.01 and abs(seen["mark_after_break_ms"] - 8.75) < 0.01
    assert seen["bit_edge_err_ns"] < 60 * SDI_SPEED     # no edge further than the 20.834 ns clock's rounding
    assert abs(seen["gap_ms"]) < 0.01 and abs(seen["release_ms"]) < 0.01 and abs(seen["stop_bits"] - 1) < 0.01


@cocotb.test()
async def sdi_parity_fault_and_no_response(dut):
    """A response whose second character has a wrong parity bit is delivered
    with that character flagged; a sensor that does not answer gives NORESP."""
    dev = sd.Sdi12Sensor(speed=SDI_SPEED, parity_fault=1)
    spi, fe = await sdi_start(dut, dev)
    recs, text, chars = await sdi_cmd(spi, "0!")
    assert [c & 0x300 for c in chars] == [0, SDI_PERR, 0] and text[0] == "0" and text[2] == "\n", recs
    assert recs[-1] == SDI_END | 3
    dev.mute = True
    recs, text, chars = await sdi_cmd(spi, "0!")
    assert recs == [SDI_END | SDI_NORESP], recs
    fe.stop()
    assert not dev.errors, dev.errors


# ------------------------------------------------------------------ AS-Interface

ASI_TX, ASI_RX = 0, 16                              # uio0 with a pull-up, ui0
ASI_END, ASI_PARITY, ASI_CODE, ASI_LENGTH, ASI_NORESP = 0x100, 0x400, 0x800, 0x1000, 0x2000


def asi_req(cb, addr, info):
    return (cb << 31) | (addr << 26) | (info << 21)


async def asi_start(dut, bus):
    spi = await T.setup(dut, clock_ns=CLK)
    dut.pull_up.value = 1 << ASI_TX
    spi.set_low_inputs(1)

    def feed(t, uo, uio_out, uio_oe):
        bus.feed(t, (uio_out >> ASI_TX) & 1 if (uio_oe >> ASI_TX) & 1 else 1)

    state = [1]

    def apply(t):
        v = bus.drive(t)[0]
        if v != state[0]:
            state[0] = v
            spi.set_low_inputs(v)

    fe = FarEnd(dut, bus, feed, apply)
    prog = asm.assemble((FW / "asi_master.pasm").read_text(), {"TX": ASI_TX, "RX": ASI_RX})
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [0x100001])
    await T.run_program(spi, 0, prog, out_pins=(ASI_TX, 1), in_pins=ASI_RX)
    return spi, fe


async def asi_ask(spi, *reqs):
    await spi.write(sim.core_reg(0, sim.C_FIFO), [asi_req(*r) for r in reqs], fixed=True)
    return [(w & 15, w & 0x3F00, w >> 16) for w in await reply(spi, 0, len(reqs))]


@cocotb.test()
async def asi_requests_and_figures(dut):
    """Data_Exchange, Read_Status and the broadcast reset, bit for bit on the
    line; then three requests queued in one SPI burst for the figures: every
    edge on the 3 us grid, an 84 us request, the next start bit 20 us after
    the response."""
    bus = ad.AsiBus(address=1, inputs=0x9, status=0x1)
    spi, fe = await asi_start(dut, bus)
    assert not bus.edges                               # idle high since reset: the pull-up
    assert await asi_ask(spi, (0, 1, 0x06)) == [(0x9, 0, 31)]
    assert bus.outputs == 0x6 and bus.telegrams[-1] == [0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 1, 1]
    assert await asi_ask(spi, (1, 1, ad.READ_STATUS)) == [(0x1, 0, 31)]
    assert bus.telegrams[-1] == [0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 0, 1]
    assert await asi_ask(spi, (1, 31, 0b10101)) == [(0, ASI_NORESP, 127)]
    assert bus.telegrams[-1] == [0, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 1, 1, 1]
    bus.seen.clear()
    assert await asi_ask(spi, (0, 1, 1), (0, 1, 2), (0, 1, 3)) == [(0x9, 0, 31)] * 3
    fe.stop()
    assert not bus.errors, bus.errors
    dut._log.info(f"B2 AS-i: figures at the pads {bus.seen}")
    assert bus.seen["edge_err_ns"] < 5                 # the 20.834 ns clock against 20.8333
    assert clocks(bus.seen["request_ns"]) == 4032      # 84 us
    assert clocks(bus.seen["cycle_ns"]) == 7872        # 164 us
    assert abs(bus.seen["pause_after_response_bits"] - 40 / 12) < 0.01


@cocotb.test()
async def asi_faulty_responses(dut):
    """A response with a wrong parity bit, one with a bit that has no
    transition in its middle, one with no end bit, one a bit too long, and
    none at all: each is reported, and the next exchange is clean."""
    bus = ad.AsiBus(address=1)
    spi, fe = await asi_start(dut, bus)
    for fault, flags in (("parity", ASI_PARITY), ("code", ASI_CODE | ASI_PARITY), ("end", ASI_END | ASI_PARITY),
                         ("long", ASI_LENGTH), ("none", ASI_NORESP)):
        bus.fault = fault
        got = (await asi_ask(spi, (0, 1, 0)))[0][1]
        assert got == flags, (fault, hex(got))
        bus.fault = None
        assert await asi_ask(spi, (0, 1, 0)) == [(5, 0, 31)]
    fe.stop()
    assert not bus.errors, bus.errors


# ------------------------------------------------------------------ SPC

SPC_PIN = 0                                         # uio0: open drain, pulled up
SPC_TICK = 8 * 1000 / 48                            # ns, CLKDIV 8
SPC_GOOD, SPC_NORESP, SPC_CRC = 0, 2, 6


def spc_low_ticks(ut_count):
    return round(ut_count * 3000 / SPC_TICK) - 2


async def spc_start(dut, sensors):
    spi = await T.setup(dut, clock_ns=CLK)
    dut.pull_up.value = 1 << SPC_PIN
    await spi.write(sim.A_POUT, [1 << SPC_PIN])     # released first, then open drain: no low pulse in between
    await spi.write(sim.A_OD, [1 << SPC_PIN])

    class All:
        def next_change(self, t):
            c = [x for x in (s.next_change(t) for s in sensors) if x is not None]
            return min(c) if c else None

    def feed(t, uo, uio_out, uio_oe):
        low = 1 if (uio_oe >> SPC_PIN) & 1 and not (uio_out >> SPC_PIN) & 1 else 0
        for s in sensors:
            s.feed(t, low)

    def apply(t):
        T.EXT.set(SPC_PIN, any(s.drive(t)[1] for s in sensors), 0)

    fe = FarEnd(dut, All(), feed, apply)
    prog = asm.assemble((FW / "spc_master.pasm").read_text(), {"SPC": SPC_PIN, "SMIN": 756, "SMAX": 1260})
    await spi.write(sim.core_reg(0, sim.C_CRCCTRL), [0x13000D])
    await T.run_program(spi, 0, prog, in_pins=SPC_PIN)
    return spi, fe


async def spc_trigger(spi, L, n=5, count=1):
    await spi.write(sim.core_reg(0, sim.C_FIFO), [L | (n << 16)] * count, fixed=True)
    w = await reply(spi, 0, 2 * count)
    return [([(a >> (4 * (n - 1 - i))) & 15 for i in range(n)], (b >> 16) & 15, b & 0xFFFF)
            for a, b in zip(w[::2], w[1::2])]


@cocotb.test()
async def spc_synchronous_frames_and_figures(dut):
    """Two triggers queued in one SPI burst to a sensor in synchronous mode:
    the nibbles, the synchronisation period in ticks, the low time the sensor
    measured (2.75 unit times asked for) and the idle time before the second
    trigger (the data sheet asks for 90 us after the end pulse's edge)."""
    s = sp.SpcSensor(data=(0xA, 0x5, 0xF))
    spi, fe = await spc_start(dut, [s])
    assert not s.seen and not s.refused             # loading and configuring did not touch the line
    L = spc_low_ticks(2.75)
    out = await spc_trigger(spi, L, count=2)
    fe.stop()
    assert out == [(s.nibbles(), SPC_GOOD, 1008)] * 2, out
    assert not s.errors, s.errors
    dut._log.info(f"B2 SPC: sensor saw {s.seen}")
    assert L == 48 and clocks(s.seen["low_ns"]) == 8 * (L + 2) and abs(s.seen["low_ut"] - 2.75) < 0.05
    assert 100e3 <= s.seen["idle_before_trigger_ns"] < 120e3


@cocotb.test()
async def spc_bus_of_two_and_faults(dut):
    """ID selection on a line with two sensors (one 15 % fast), then a frame
    with a wrong CRC nibble, then a sensor that does not answer."""
    s1 = sp.SpcSensor(mode="id", ident=1, data=(1, 2, 3))
    s2 = sp.SpcSensor(mode="id", ident=2, data=(13, 14, 15), ut_ns=2850.0)
    spi, fe = await spc_start(dut, [s1, s2])
    (nib, res, sync), = await spc_trigger(spi, spc_low_ticks(21.0))
    assert (nib, res, sync) == (s1.nibbles(), SPC_GOOD, 1008) and nib[0] == 1
    (nib, res, sync), = await spc_trigger(spi, spc_low_ticks(38.0 * 0.95))
    assert (nib, res) == (s2.nibbles(), SPC_GOOD) and nib[0] == 2 and abs(sync - 1008 * 0.95) <= 1
    assert (len(s1.frames), len(s2.frames)) == (1, 1)
    s1.bad_crc = True
    (nib, res, sync), = await spc_trigger(spi, spc_low_ticks(21.0))
    assert res == SPC_CRC and nib[:4] == s1.nibbles()[:4]
    s1.mute = True
    (nib, res, sync), = await spc_trigger(spi, spc_low_ticks(21.0))
    assert (res, sync) == (SPC_NORESP, 0)
    fe.stop()
    assert not s1.errors and not s2.errors, (s1.errors, s2.errors)
