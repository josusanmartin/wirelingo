"""sirc_tx and sirc_rx firmware on the cycle model against far ends written
from the public descriptions (sirc_device.py), which see only pad levels.
48 MHz project clock throughout. A frame period is 45 ms, 2.16 million
clocks, so most tests run both dividers 60 times faster (5 and 8 instead of
300 and 480): the programs count ticks, so every figure in ticks is the same,
and the far ends scale their times by the same 60. Two tests run the real
dividers and compare nanoseconds."""
import pathlib
import random
import sys

import pytest

from pe import asm, host
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import sirc_device as sd
from blind2_rig import CLK_NS, couple, now_ns

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
LED, RXD = 8, 16                       # uo0, ui0
FAST = 60


def program(name, pin):
    return next(p for p in asm.assemble_all((FW / "sirc.pasm").read_text(), {"IR": pin}) if p.name == name)


class Rig:
    """tx: sirc_tx on core 0 with a Monitor on its pin. rx: sirc_rx on core 1,
    fed by `source` (a Remote, or a Tsop looking at the transmitter's pin)."""

    def __init__(self, speed=FAST, tx=True, rx=True, source=None, tx_div=None):
        self.speed = speed
        m = self.mh = ModelHost(ncores=3, nbanks=3)
        self.mon = sd.Monitor(speed)
        self.source = source
        mask = 0
        if tx:
            m.apply(host.load_program(0, program("sirc_tx", LED), clkdiv=(tx_div or sd.TX_CLKDIV // speed) << 8))
            mask |= 1
        if rx:
            m.apply(host.load_program(1, program("sirc_rx", RXD), clkdiv=(sd.RX_CLKDIV // speed) << 8))
            mask |= 2
        m.ui = 1
        couple(m, self.before)
        m.start(mask)
        self.words = []

    def before(self):
        t = now_ns(self.mh)
        led = self.mh.chip.outputs()[0] & 1
        self.mon.feed(t - CLK_NS, led)
        s = self.source
        if isinstance(s, sd.Tsop):
            s.feed(t - CLK_NS, led)
        if s is not None:
            self.mh.ui = s.out(t)

    def run_ms(self, ms):
        """ms of protocol time (divided by the speed-up)."""
        for _ in range(int(ms * 1e6 / self.speed / CLK_NS)):
            self.mh.step()
            if self.mh.chip.cores[1].rxf:
                self.words += self.mh.pop_all(1)

    def records(self):
        return [sd.rx_record(w) for w in self.words]


def frame_ms(nbits, value):
    return (sd.START_NS + sd.SPACE_NS + sum((sd.ONE_NS if (value >> i) & 1 else sd.ZERO_NS) + sd.SPACE_NS
                                            for i in range(nbits))) / 1e6


# ------------------------------------------------------------------ transmit

def test_tx_one_frame_real_divider():
    """CLKDIV 300: every carrier period, burst and space in nanoseconds."""
    r = Rig(speed=1, rx=False)
    r.mh.push(0, sd.tx_word(12, 0x095))
    r.run_ms(frame_ms(12, 0x095) + 1)
    frames = r.mon.frames()
    assert [(n, v) for _, n, v in frames] == [(12, 0x095)]
    assert not r.mon.errors, r.mon.errors
    s = r.mon.seen
    assert all(abs(x - 25000) < 1e-3 for x in s["carrier_ns"]), s      # 40 kHz exactly: 1200 clocks
    assert all(abs(x - 0.25) < 1e-6 for x in s["duty"]), s
    assert all(abs(x - 600e3) < 1e-3 for x in s["space_ns"]), s
    assert sorted({n for _, n in r.mon.bursts()}) == [24, 48, 96]      # 0.6, 1.2 and 2.4 ms of carrier


def test_tx_frame_period_real_divider():
    """Two copies of one frame: 45 ms from start to start."""
    r = Rig(speed=1, rx=False)
    r.mh.push(0, sd.tx_word(12, 0x001, copies=2))
    r.run_ms(45 + frame_ms(12, 0x001) + 1)
    frames = r.mon.frames()
    assert [(n, v) for _, n, v in frames] == [(12, 1), (12, 1)]
    assert not r.mon.errors, r.mon.errors
    assert all(abs(x - 45e6) < 1e-2 for x in r.mon.seen["frame_ns"]), r.mon.seen


@pytest.mark.parametrize("nbits", sd.LENGTHS)
def test_tx_lengths_and_copies(nbits):
    rng = random.Random(nbits)
    values = [(1 << nbits) - 1, 0, rng.getrandbits(nbits), rng.getrandbits(nbits)]
    r = Rig(rx=False)
    want = []
    for v, copies in zip(values, (3, 1, 2, 1)):
        r.mh.push(0, sd.tx_word(nbits, v, copies))
        want += [(nbits, v)] * copies
    r.run_ms(45 * len(want) + 2)
    frames = r.mon.frames()
    assert [(n, v) for _, n, v in frames] == want
    assert not r.mon.errors, r.mon.errors
    # 7200 ticks between copies; 7205 when the next word was already waiting
    gaps = [round((b[0] - a[0]) / (CLK_NS * (sd.TX_CLKDIV // FAST))) for a, b in zip(frames, frames[1:])]
    assert gaps == [7200, 7200, 7205, 7205, 7200, 7205], gaps
    assert r.mh.chip.outputs()[0] & 1 == 0                              # the LED is off at rest


def test_monitor_has_teeth():
    """The same firmware with a divider 3 % off is refused by the far end, and
    so is a frame of 13 bits."""
    r = Rig(speed=1, rx=False, tx_div=310)
    r.mh.push(0, sd.tx_word(12, 0x095))
    r.run_ms(4)
    r.mon.frames()
    assert any("carrier period" in e for e in r.mon.errors), r.mon.errors
    r = Rig(rx=False)
    r.mh.push(0, sd.tx_word(13, 0x1095))
    r.run_ms(40)
    r.mon.frames()
    assert any("13 bits" in e for e in r.mon.errors), r.mon.errors


# ------------------------------------------------------------------ receive

def remote_rig(speed=FAST):
    rem = sd.Remote(speed)
    return Rig(speed=speed, tx=False, source=rem), rem


def test_rx_one_frame_real_divider():
    r, rem = remote_rig(speed=1)
    end = rem.frame(0.2e6, 12, 0xA95)
    r.run_ms(end / 1e6 + 6)
    assert r.records() == [(12, 0xA95, 0)]


@pytest.mark.parametrize("nbits", sd.LENGTHS)
def test_rx_lengths(nbits):
    rng = random.Random(100 + nbits)
    values = [(1 << nbits) - 1, 0, 1, 1 << (nbits - 1)] + [rng.getrandbits(nbits) for _ in range(4)]
    r, rem = remote_rig()
    t = 1e6 / FAST
    for v in values:
        rem.frame(t, nbits, v)
        t += sd.FRAME_NS / FAST                         # 45 ms from start to start
    r.run_ms(45 * len(values) + 1)
    assert r.records() == [(nbits, v, 0) for v in values]


@pytest.mark.parametrize("rate,stretch_us", [(r, s) for r in (0.9, 1.0, 1.1) for s in (-100, 0, 100)])
def test_rx_tolerates_remote_and_module(rate, stretch_us):
    """A remote 10 % fast or slow (the sources give no tolerance: this is what
    the windows allow), seen through a module that lengthens or shortens
    every burst by its data sheet's 4 carrier periods."""
    r, rem = remote_rig()
    rng = random.Random(int(rate * 100) + stretch_us)
    want, t = [], 1e6 / FAST
    for nbits in sd.LENGTHS:
        v = rng.getrandbits(nbits)
        rem.frame(t, nbits, v, rate=rate, stretch_ns=stretch_us * 1e3)
        want.append((nbits, v, 0))
        t += sd.FRAME_NS * rate / FAST
    r.run_ms(45 * 3 * rate + 6)
    assert r.records() == want


def test_rx_window_edges():
    """Where the windows are, to 30 us: a burst is a 0 from 0.3 ms, a 1 from 0.9 ms, too long from 1.5 ms."""
    def one(burst_us):
        r, rem = remote_rig()
        rem.wave += [(0, 0), (2.4e6 / FAST, 1)]
        t = 3.0e6 / FAST
        for i in range(12):
            b = burst_us * 1e3 if i == 3 else sd.ZERO_NS
            rem.wave += [(t, 0), (t + b / FAST, 1)]
            t += (b + sd.SPACE_NS) / FAST
        r.run_ms(t * FAST / 1e6 + 6)
        return r.records()
    assert one(870) == [(12, 0, 0)]
    assert one(930) == [(12, 8, 0)]
    assert one(1470) == [(12, 8, 0)]
    assert one(1530)[0][2] & sd.LONG
    assert one(330) == [(12, 0, 0)]
    assert one(270)[0][2] & sd.SLIVER


@pytest.mark.parametrize("fault,flag", [("long_burst", sd.LONG), ("sliver", sd.SLIVER), ("hole", sd.HOLE)])
def test_rx_reports_a_broken_frame(fault, flag):
    r, rem = remote_rig()
    end = rem.frame(1e6 / FAST, 12, 0xA95, fault=fault)
    rem.frame(end + 30e6 / FAST, 12, 0x123)             # and the next frame is read normally
    r.run_ms(end * FAST / 1e6 + 30 + 30)
    recs = r.records()
    assert len(recs) == 2 and recs[0][2] & flag, recs
    assert recs[1] == (12, 0x123, 0)


@pytest.mark.parametrize("nbits", [1, 11, 13, 14, 16, 19, 21, 24])
def test_rx_reports_a_wrong_bit_count(nbits):
    r, rem = remote_rig()
    end = rem.frame(1e6 / FAST, nbits, (1 << nbits) - 2)
    r.run_ms(end * FAST / 1e6 + 6)
    (n, _, flags), = r.records()
    assert n == nbits and flags & sd.BAD_COUNT


def test_rx_ignores_what_is_not_a_start():
    r, rem = remote_rig()
    end = rem.frame(1e6 / FAST, 12, 0xA95, fault="short_start")
    rem.frame(end + 20e6 / FAST, 15, 0x5A5A)
    r.run_ms(end * FAST / 1e6 + 20 + 40)
    assert r.records() == [(15, 0x5A5A, 0)]


def test_rx_20_bits_of_ones_repeated():
    """The shortest silence between frames: 6.6 ms after 20 ones. GAP is 5 ms."""
    r, rem = remote_rig()
    for i in range(3):
        rem.frame((1e6 + i * sd.FRAME_NS) / FAST, 20, 0xFFFFF)
    r.run_ms(45 * 3 + 1)
    assert r.records() == [(20, 0xFFFFF, 0)] * 3


# ------------------------------------------------------------------ both

@pytest.mark.parametrize("td,stretch_us", [(7.1, -99), (10, 0), (12.9, 99), (7.1, 99), (12.9, -99)])
def test_tx_to_rx_through_a_receiver_module(td, stretch_us):
    """sirc_tx on core 0, a TSOP4840 model at the corners of its data sheet,
    sirc_rx on core 1."""
    r = Rig(source=sd.Tsop(td, stretch_us * 1e3, FAST))
    rng = random.Random(int(td * 10) + stretch_us)
    want = []
    for nbits in sd.LENGTHS:
        v = rng.getrandbits(nbits)
        r.mh.push(0, sd.tx_word(nbits, v, 2))
        want += [(nbits, v, 0)] * 2
    r.run_ms(45 * 6 + 2)
    assert r.records() == want
    r.mon.frames()
    assert not r.mon.errors, r.mon.errors


def test_program_sizes():
    assert len(program("sirc_tx", LED).words) == 30
    assert len(program("sirc_rx", RXD).words) == 54
