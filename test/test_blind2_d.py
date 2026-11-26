"""Blind protocol test, round 2, group d (docs/blind2/): firmware added on the
frozen RTL for MAX6675, nRF24L01+ SPI framing, a PROFIBUS FDL master and a
HART master, on the RTL through the real SPI host port.

Each test loads firmware over SPI, feeds its FIFO over SPI and runs a
pins-only far end written from the public datasheet or specification
(test/model/*_device.py). The far ends react to value changes of the pads and
drive back at the nanosecond their tables say, not at a clock edge.

The chip clock is 48 MHz (20.834 ns, the nearest the simulator's 1 ps step
allows) in every test. Tests are short: a few milliseconds of simulated time at
most. Where a protocol's real frame lasts longer (a MAX6675 conversion is
0.22 s, a HART frame 0.1 s), the docstring says what was shortened and how.

    make COCOTB_TEST_MODULES=test_blind2_d
    make COCOTB_TEST_MODULES=test_blind2_d COCOTB_TEST_FILTER=max_
"""
import importlib.util
import pathlib
import sys

import cocotb
from cocotb.triggers import ClockCycles, First, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, sim

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "model"))
import max6675_device as mx

_spec = importlib.util.spec_from_file_location("pe_top_tests_b2d", HERE / "test.py")
T = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(T)
FW = HERE.parent / "firmware"
CLK = 20.834                      # ns: 48 MHz within the simulator's 1 ps


def bits(v):
    """An integer from a logic value, with x/z read as 0."""
    s = str(v)
    return sum(1 << i for i, c in enumerate(reversed(s)) if c == "1")


def now():
    return get_sim_time(unit="ps") / 1000


class FarEnd:
    """Runs a device against the pads. `look(t_ns, uo, uio_out, uio_oe)` hands
    it the levels the chip drives; `act(t_ns)` lets it drive the chip's inputs
    (through spi.set_low_inputs or T.EXT); `next_change(t_ns)` says when it
    wants to act again without a pad change."""

    def __init__(self, dut, look, act, next_change):
        self.dut, self.look, self.act, self.next_change = dut, look, act, next_change
        self.task = cocotb.start_soon(self.run())

    async def run(self):
        d = self.dut
        while True:
            t = now()
            self.look(t, bits(d.uo_out.value), bits(d.uio_out.value), bits(d.uio_oe.value))
            self.act(t)
            trig = [ValueChange(d.uo_out), ValueChange(d.uio_out), ValueChange(d.uio_oe)]
            nc = self.next_change(t)
            if nc is not None:
                trig.append(Timer(max(1, round((nc - t) * 1000)), unit="ps"))
            await First(*trig)
            await Timer(1, unit="ps")   # let every pad of this edge settle

    def stop(self):
        self.task.cancel()


class Inputs:
    """ui[4:0] as the far ends drive them, written only when a bit changes."""

    def __init__(self, spi, value=0):
        self.spi, self.v = spi, value
        spi.set_low_inputs(value)

    def set(self, bit, level):
        v = (self.v & ~(1 << bit)) | (int(level) << bit)
        if v != self.v:
            self.v = v
            self.spi.set_low_inputs(v)


async def replies(dut, spi, n, core=0, limit=4000):
    """n words from a core's RX FIFO, polling STATUS over SPI."""
    st_addr, fifo = sim.core_reg(core, sim.C_STATUS), sim.core_reg(core, sim.C_FIFO)
    out = []
    for _ in range(limit):
        st = (await spi.read(st_addr))[0]
        k = min((st >> 4) & 15, n - len(out))
        if k:
            out += await spi.read(fifo, k, fixed=True)
            if len(out) == n:
                return out
        else:
            await ClockCycles(dut.clk, 40)
    raise AssertionError(f"{len(out)} of {n} replies over SPI")


async def push(spi, core, words):
    """Push words into a core's TX FIFO, waiting for room (8 deep)."""
    fifo, words = sim.core_reg(core, sim.C_FIFO), list(words)
    while words:
        st = (await spi.read(sim.core_reg(core, sim.C_STATUS)))[0]
        room = 8 - (st & 15)
        if room:
            await spi.write(fifo, words[:room], fixed=True)
            words = words[room:]


# ------------------------------------------------------------------ MAX6675

MX_CS, MX_SCK, MX_SO = 8, 9, 16       # uo0, uo1, ui0
MX_CONV = 30                          # (30 + 1) * 64 ticks = 248 us, in place of the shipped 240 ms
MX_NO_DEVICE, MX_OPEN = 1 << 16, 1 << 18


async def mx_start(dut, dev, pull=1):
    spi = await T.setup(dut, clock_ns=CLK)
    ins = Inputs(spi, pull)

    def look(t, uo, uio_out, uio_oe):
        dev.feed(t, uo & 1, (uo >> 1) & 1)

    def act(t):
        v, oe = dev.drive(t)
        ins.set(0, v if oe else pull)

    fe = FarEnd(dut, look, act, dev.next_change)
    prog = asm.assemble((FW / "max6675.pasm").read_text(), {"CS": MX_CS, "CONV": MX_CONV})
    await T.run_program(spi, 0, prog, side_pins=MX_SCK, in_pins=MX_SO, clkdiv=6 << 8)
    return spi, fe


async def mx_read(dut, spi):
    await spi.write(sim.core_reg(0, sim.C_FIFO), [1], fixed=True)
    return (await replies(dut, spi, 1))[0]


@cocotb.test()
async def max_read_and_figures(dut):
    """Readings, the open-thermocouple bit, and the smallest figures the far
    end saw at the pads against the datasheet's limits. The conversion wait is
    shortened to 248 us (CONV 30) and the far end's conversion time with it:
    the 0.22 s wait at the shipped CONV is a model test."""
    dev = mx.Max6675(t_conv=(MX_CONV + 1) * 64 * 6 * CLK)
    spi, fe = await mx_start(dut, dev)
    for temp in (0x000, 0xABC, 0xFFF):
        dev.temp = temp
        w = await mx_read(dut, spi)
        assert w >> 16 == 0 and (w >> 3) & 0xFFF == temp, hex(w)
    dev.open_tc = True
    w = await mx_read(dut, spi)
    assert w & MX_OPEN and w & 4 and not w & MX_NO_DEVICE, hex(w)
    fe.stop()
    assert not dev.errors, dev.errors
    assert all(fresh and n == 16 for _, _, fresh, n in dev.reads) and len(dev.reads) == 4
    s = dev.seen
    dut._log.info(f"MAX6675: smallest figures at the pads, ns: {s}")
    assert s["tCSS"] >= mx.T_CSS and s["tCH"] >= mx.T_CH and s["tCL"] >= mx.T_CL and s["period"] >= mx.T_PERIOD
    clocks = {k: round(v / CLK, 2) for k, v in s.items()}
    assert (clocks["tCSS"], clocks["tCH"], clocks["tCL"], clocks["period"]) == (18, 12, 12, 24), clocks
    assert s["cs_high"] >= dev.t_conv


@cocotb.test()
async def max_sample_point(dut):
    """SO is read 10 clocks (208 ns) after the SCK fall's pad edge: a far end
    whose data is valid 200 ns after the fall reads right, one at 215 ns does
    not. The datasheet's maximum is 100 ns."""
    dev = mx.Max6675(t_conv=(MX_CONV + 1) * 64 * 6 * CLK)
    dev.temp = 0xA5A
    spi, fe = await mx_start(dut, dev)
    for t_do, good in ((200.0, True), (215.0, False)):
        dev.t_do = t_do
        w = await mx_read(dut, spi)
        assert ((w >> 3) & 0xFFF == 0xA5A) == good, (t_do, hex(w))
    fe.stop()


@cocotb.test()
async def max_no_device(dut):
    """Nothing drives SO and a pull-up holds it: the reply says no device."""
    dev = mx.Max6675(present=False)
    spi, fe = await mx_start(dut, dev, pull=1)
    w = await mx_read(dut, spi)
    fe.stop()
    assert w & 0xFFFF == 0xFFFF and w & MX_NO_DEVICE, hex(w)
