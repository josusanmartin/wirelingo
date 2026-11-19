"""The i2c_master presets (pe.i2c_controller) against NXP UM10204 rev. 7,
Table 11, on the cycle model at exactly 48 MHz: every interval is counted in
project clocks and compared with the minimum in clocks, so no simulator clock
rounding enters. Ideal edges: the bus follows the drivers on the next clock.

With ideal edges the presets meet every minimum, the repeated-START setup
also covers the largest allowed SCL rise time (1000 ns Standard-mode, 300 ns
Fast-mode), and SCL stays at least 5 % below the nominal rate. A target that
stretches SCL can release it at any clock of the controller's tick; the
stretched runs cover every phase and check tHIGH, the repeated-START setup and
the STOP setup measured from the moment SCL actually rises."""
import importlib.util
import pathlib
from fractions import Fraction

import pytest

from pe import host, i2c_controller, i2cbus, sim
from pe.modelhost import ModelHost

ROOT = pathlib.Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("i2c_timing", ROOT / "docs/baseline-protocols/i2c_controller.py")
TIMING = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(TIMING)

F_CLK = 48_000_000
SDA, SCL = 0, 1
TICK = {100: 60, 400: 13}                     # clocks per tick of each preset
RISE_NS = {100: 1000, 400: 300}               # UM10204 tr maximum
PERIOD_MARGIN = Fraction(105, 100)            # SCL period >= 1.05 x the minimum
START, STOP = 2, 3
WR = lambda b: b << 24                         # noqa: E731
READ_ACK, READ_NACK = 1, 5
# A write, an address NACK and a random read with a repeated START.
COMMANDS = [START, WR(0xA0), WR(0x10), WR(0xD3), STOP, START, WR(0xB0), STOP,
            START, WR(0xA0), WR(0x10), START, WR(0xA1), READ_ACK, READ_NACK, STOP]
REPLIES = [0, 0, 0, 1, 0, 0, 0, 0xD3, 0x11]


def limits(rate):
    """UM10204 minima in 48 MHz clocks (exact fractions)."""
    return {name: Fraction(ps * F_CLK, 10**12) for name, ps in TIMING.MINIMUM_PS[rate].items()}


def ns(clocks):
    return float(Fraction(clocks * 10**9, F_CLK))


def run(prog, commands, stretch=None, budget=3_000_000):
    """Run `commands` against an EEPROM model; return (edges, replies, F1).

    edges are (clock, SDA | SCL << 1) of the resolved bus. stretch(n), if
    given, is how many clocks a target keeps SCL low after the controller
    releases it for the n-th time (it holds SCL along with the controller, so
    the bus shows no glitch)."""
    mh = ModelHost()
    mh.apply(host.pin_owner_writes({SDA: 0, SCL: 0}))
    mh.write(sim.A_POUT, 0b11)
    mh.write(sim.A_OD, 0b11)
    mh.pull_up = 0b11
    mh.apply(host.load_program(0, prog, out_pins=(SDA, 1), in_pins=SDA))
    ee = i2cbus.Eeprom(SDA, SCL, 0x50, bytes(range(256)))
    core = mh.chip.cores[0]
    pending = list(commands)
    edges, replies, previous = [], [], 0b11
    held, left, releases, idle = False, None, 0, 0
    mh.start(1)
    for _ in range(budget):
        if pending and len(core.txf) < mh.chip.fifo_depth:
            mh.push(0, pending.pop(0))
        if stretch is not None:
            if mh.chip.outputs()[2] & (1 << SCL):
                held, left = True, None
            elif held:
                if left is None:
                    left, releases = stretch(releases), releases + 1
                if left == 0:
                    held = False
                else:
                    left -= 1
        mh.ext_oe = ee.low | ((1 << SCL) if held else 0)
        bus = mh.bus_uio() & 0b11
        if bus != previous:
            edges.append((mh.chip.cycle, bus))
            previous = bus
        ee.tick(bus)
        mh.step()
        replies += mh.pop_all(0)
        idle = idle + 1 if not pending and not core.txf and core.stalled and core.pc == 0 else 0
        if idle > 4 * TICK[100]:
            return edges, replies, bool(mh.chip.flags & 2)
    raise AssertionError("the controller did not finish")


# Clocks, pinned so that a change to the presets' timing is deliberate.
IDEAL = {
    100: {"period": 540, "tLOW": 240, "tHIGH": 300, "tHD;STA": 240, "tSU;STA": 300,
          "tSU;STO": 300, "tBUF": 1140, "tSU;DAT": 120},
    400: {"period": 130, "tLOW": 78, "tHIGH": 52, "tHD;STA": 52, "tSU;STA": 52,
          "tSU;STO": 52, "tBUF": 234, "tSU;DAT": 26},
}


@pytest.mark.parametrize("rate", [100, 400])
def test_preset_ideal_edges(rate):
    edges, replies, f1 = run(i2c_controller.assemble(rate), COMMANDS)
    assert replies == REPLIES and not f1
    intervals = TIMING.pin_timings(edges)
    assert {name: len(v) for name, v in intervals.items()} == {
        "period": 81, "tHIGH": 81, "tLOW": 85, "tSU;DAT": 81, "tHD;STA": 4,
        "tSU;STA": 1, "tSU;STO": 3, "tBUF": 2}
    minima = {name: min(v) for name, v in intervals.items()}
    print(f"\n{rate} kHz, ideal edges (ns):", {k: round(ns(v), 1) for k, v in minima.items()})
    assert minima == IDEAL[rate]
    lim = limits(rate)
    assert all(minima[name] >= lim[name] for name in lim), (minima, lim)
    assert minima["tSU;STA"] >= lim["tSU;STA"] + Fraction(RISE_NS[rate] * F_CLK, 10**9)
    assert minima["period"] >= PERIOD_MARGIN * lim["period"]
    # A whole divider: every SCL period is a whole number of ticks, whatever
    # the divider's phase.
    assert all(period % TICK[rate] == 0 for period in intervals["period"])


def stretched_commands(rate):
    """Enough SCL releases of each kind that consecutive ones meet every
    phase of the controller's tick: data and ACK clocks, repeated STARTs,
    STOPs (each after a START)."""
    n = TICK[rate]
    data = [START, WR(0xA0), WR(0x10)] + [WR(b) for b in range(n // 9 + 1)] + [STOP]
    return data + [START] * (n + 1) + [STOP] + [START, STOP] * n


# Clocks, pinned: the shortest intervals over all release phases.
STRETCHED = {100: {"tHIGH": 243, "tSU;STA": 243, "tSU;STO": 243},
             400: {"tHIGH": 42, "tSU;STA": 42, "tSU;STO": 42}}


@pytest.mark.parametrize("rate", [100, 400])
def test_preset_after_a_stretched_clock(rate):
    """A target holds SCL low 2 to 3 ticks past each release, by one more
    clock each time, so the releases cover every phase of the tick. tHIGH,
    tSU;STA and tSU;STO are measured from SCL's actual rise."""
    n = TICK[rate]
    commands = stretched_commands(rate)
    edges, replies, f1 = run(i2c_controller.assemble(rate), commands, stretch=lambda k: 2 * n + k % n)
    assert not f1 and len(replies) == sum(1 for c in commands if c & 3 in (0, 1))
    intervals = TIMING.pin_timings(edges)
    assert len(intervals["tSU;STA"]) >= n and len(intervals["tSU;STO"]) >= n and len(intervals["tHIGH"]) >= n
    minima = {name: min(v) for name, v in intervals.items()}
    print(f"\n{rate} kHz, stretched (ns):", {k: round(ns(minima[k]), 1) for k in STRETCHED[rate]})
    lim = limits(rate)
    assert all(minima[name] >= lim[name] for name in lim), (minima, lim)
    assert {name: minima[name] for name in STRETCHED[rate]} == STRETCHED[rate]
    # The stretch is real: every low phase is at least two ticks longer.
    assert minima["tLOW"] >= IDEAL[rate]["tLOW"] + 2 * n


def test_presets_share_the_program():
    pins = {"SDA": 3, "SCL": 2}
    from pe import asm
    stock = asm.assemble((ROOT / "firmware/i2c_master.pasm").read_text(), pins)
    std = i2c_controller.assemble(100, sda=3, scl=2)
    fast = i2c_controller.assemble(400, sda=3, scl=2)
    assert std.words == stock.words                 # the source's defaults are Standard-mode
    assert len(fast.words) == len(std.words) == 90
    assert fast.config["clkdiv"] == (13, 0) and std.config["clkdiv"] == (60, 0)
    assert fast.labels == std.labels and fast.reloc == std.reloc
    with pytest.raises(ValueError, match="100 or 400 kHz"):
        i2c_controller.assemble(200)
