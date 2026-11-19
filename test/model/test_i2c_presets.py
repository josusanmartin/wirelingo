"""The i2c_master presets (pe.i2c_controller) against NXP UM10204 rev. 7,
Table 11, on the cycle model at exactly 48 MHz: every interval is counted in
project clocks and compared with the minimum in clocks, so no simulator clock
rounding enters. Ideal edges: the bus follows the drivers on the next clock.

With ideal edges the presets meet every minimum, the repeated-START setup
also covers the largest allowed SCL rise time (1000 ns Standard-mode, 300 ns
Fast-mode), and the SCL period is at least 5 % above its minimum. A target that
stretches SCL can release it at any clock of the controller's tick; the
stretched runs cover every phase of every kind of SCL release (data and ACK
clocks of writes and reads, repeated STARTs, STOPs) and check tHIGH, the
repeated-START setup and the STOP setup, measured from the moment SCL actually
rises. The model's bus changes only at clock edges; a real target can release
SCL just before the synchroniser's capturing edge (docs/isa.md section 2), so
the honest figure is one clock less. Each honest interval must beat its
minimum plus the mode's largest allowed rise time by at least 50 ns."""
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
TICK = {100: 61, 400: 15}                     # clocks per tick of each preset
RISE_NS = {100: 1000, 400: 300}               # UM10204 tr maximum
PERIOD_MARGIN = Fraction(105, 100)            # SCL period >= 1.05 x the minimum
ALIGN = 1                                     # clocks: a release just before the capturing edge
SPARE_NS = 50                                 # beyond minimum + rise, after the alignment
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
    releases it for the n-th time at that place in the program (counted per
    SCL WAIT, so each kind of release has its own count). The target holds
    SCL along with the controller, so the bus shows no glitch."""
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
    held, left, releases, idle = False, None, {}, 0
    mh.start(1)
    for _ in range(budget):
        if pending and len(core.txf) < mh.chip.fifo_depth:
            mh.push(0, pending.pop(0))
        if stretch is not None:
            if mh.chip.outputs()[2] & (1 << SCL):
                held, left = True, None
            elif held:
                if left is None:
                    count = releases.get(core.pc, 0)
                    left, releases[core.pc] = stretch(count), count + 1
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
    100: {"period": 549, "tLOW": 244, "tHIGH": 305, "tHD;STA": 244, "tSU;STA": 366,
          "tSU;STO": 305, "tBUF": 1220, "tSU;DAT": 122},
    400: {"period": 135, "tLOW": 75, "tHIGH": 60, "tHD;STA": 60, "tSU;STA": 75,
          "tSU;STO": 60, "tBUF": 285, "tSU;DAT": 30},
}
# Every distinct SCL low phase, in ticks: a tick lost or added anywhere fails.
LOW_TICKS = {100: [4, 7, 8, 15, 17, 18, 19, 20], 400: [5, 8, 9, 15, 17, 18, 19, 20]}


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
    assert minima["tSU;STA"] > lim["tSU;STA"] + rise_clocks(rate)
    assert minima["period"] >= PERIOD_MARGIN * lim["period"]
    # A whole divider: every SCL period is a whole number of ticks, whatever
    # the divider's phase.
    assert all(period % TICK[rate] == 0 for period in intervals["period"])
    assert sorted({low // TICK[rate] for low in intervals["tLOW"]}) == LOW_TICKS[rate]
    # STOP drives SDA low three ticks before it releases SCL.
    assert stop_setups(edges) == [3 * TICK[rate]] * 3
    assert abs(i2c_controller.scl_hz(rate) - F_CLK / IDEAL[rate]["period"]) < 1e-6


def stop_setups(edges):
    """For each STOP: how long SDA has been low before the SCL rise that the
    STOP follows (the STOP clock's data setup)."""
    out, previous, sda_low, rise = [], 0b11, None, None
    for clock, bus in edges:
        changed = bus ^ previous
        if changed & 1 and not bus & 1 and not bus & 2:
            sda_low = clock
        if changed & 2 and bus & 2:
            rise = (clock, sda_low)
        if changed & 1 and bus & 1 and bus & 2 and rise:      # SDA rises while SCL is high: STOP
            out.append(rise[0] - rise[1])
        previous = bus
    return out


def rise_clocks(rate):
    return Fraction(RISE_NS[rate] * F_CLK, 10**9)


def stretched_commands(rate):
    """At least one tick's worth of SCL releases of each kind, so that
    consecutive ones meet every phase of the controller's tick: write data and
    ACK clocks, read data and ACK/NACK clocks, repeated STARTs, and STOPs."""
    n = TICK[rate]
    write = [START, WR(0xA0), WR(0x10)] + [WR(b) for b in range(n)] + [STOP]
    read = [START, WR(0xA0), WR(0x10), START, WR(0xA1)] + [READ_ACK] * (n - 1) + [READ_NACK, STOP]
    return write + read + [START] * (n + 1) + [STOP] + [START, STOP] * n


# Clocks, pinned: the shortest intervals over all release phases.
STRETCHED = {100: {"tHIGH": 247, "tSU;STA": 308, "tSU;STO": 247},
             400: {"tHIGH": 48, "tSU;STA": 63, "tSU;STO": 48}}


@pytest.mark.parametrize("rate", [100, 400])
def test_preset_after_a_stretched_clock(rate):
    """A target holds SCL low 2 to 3 ticks past each release, by one more
    clock each time at each SCL WAIT, so every kind of release meets every
    phase of the tick. tHIGH, tSU;STA and tSU;STO are measured from SCL's
    actual rise. Less one clock for the release's alignment, each must beat
    its minimum plus the rise time UM10204 allows by SPARE_NS, since the
    controller times them from its own read-back of SCL."""
    n = TICK[rate]
    commands = stretched_commands(rate)
    edges, replies, f1 = run(i2c_controller.assemble(rate), commands, stretch=lambda k: 2 * n + k % n)
    assert not f1 and len(replies) == sum(1 for c in commands if c & 3 in (0, 1))
    intervals = TIMING.pin_timings(edges)
    assert len(intervals["tSU;STA"]) >= n and len(intervals["tSU;STO"]) >= n and len(intervals["tHIGH"]) >= 4 * n
    minima = {name: min(v) for name, v in intervals.items()}
    print(f"\n{rate} kHz, stretched (ns):", {k: round(ns(minima[k]), 1) for k in STRETCHED[rate]})
    lim = limits(rate)
    assert all(minima[name] >= lim[name] for name in lim), (minima, lim)
    spare = Fraction(SPARE_NS * F_CLK, 10**9)
    honest = {name: minima[name] - ALIGN for name in STRETCHED[rate]}
    print(f"{rate} kHz, honest (ns):", {k: round(ns(v), 1) for k, v in honest.items()})
    assert all(honest[name] >= lim[name] + rise_clocks(rate) + spare for name in honest), honest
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
    assert fast.config["clkdiv"] == (15, 0) and std.config["clkdiv"] == (61, 0)
    assert fast.labels == std.labels and fast.reloc == std.reloc
    with pytest.raises(ValueError, match="100 or 400 kHz"):
        i2c_controller.assemble(200)
