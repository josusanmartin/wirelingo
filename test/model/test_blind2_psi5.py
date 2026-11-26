"""psi5_ecu firmware on the cycle model (the release chip, 48 MHz) against
psi5_device.py: sensors behind a transceiver, seen at its two logic pins.
docs/blind2/psi5.md. The far end rests on secondary sources (its docstring)."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import psi5_device as ps

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
NS = 1e9 / 48e6
SYNC, RX = 10, 17                   # uo2, ui1
PERIOD_CLK = 24000                  # 500 us


class Rig:
    def __init__(self, sensors, n=10, check="parity", sync=SYNC, sync_mode=True, drain=True, **over):
        self.n, self.check, self.drain = n, check, drain
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        self.bus = ps.Psi5Bus(sensors, sync_mode=sync_mode)
        self.prog = asm.assemble((FW / "psi5_ecu.pasm").read_text(), {**ps.defines(sync, RX, n, check), **over})
        mh.write(sim.core_reg(0, sim.C_CRCCTRL), ps.CRCCTRL[check])
        mh.apply(host.load_program(0, self.prog))
        mh.start(1)
        self.words = []
        self.sync_pin = sync
        self.uo_seen = 0

    def run(self, periods):
        mh = self.mh
        for _ in range(int(periods * PERIOD_CLK)):
            t = mh.chip.cycle * NS
            out, _ = mh.chip.eff_pins()
            self.uo_seen |= mh.chip.outputs()[0]
            self.bus.feed(t, (out >> self.sync_pin) & 1 if self.sync_pin < 15 else 0)
            mh.ui = self.bus.drive(t + NS - 0.001) << (RX - 16)
            mh.step()
            if self.drain and mh.chip.cores[0].rxf:
                self.words += mh.pop_all(0)
        return ps.frames(self.words, self.n)


def test_words():
    r = Rig([])
    assert len(r.prog.words) == 52


def test_three_slots_parity_and_sync_figures():
    """Three sensors in the slots of P10P-500/3L, the outer two at the ends
    of the +/- 5 % bit time: every frame, its slot time to half a microsecond,
    and a sync trigger every 500 us to the clock."""
    vals = [[0x155, 0x2AA, 0x3FF, 0x000, 0x001, 0x200], [1, 2, 3, 4, 5, 6], [0x3F0, 0x00F, 0x111, 0x222, 0x333, 0x0AA]]
    s = [ps.Sensor(44.0, values=vals[0]), ps.Sensor(181.3, bit_us=8.4, values=vals[1]),
         ps.Sensor(328.9, bit_us=7.6, values=vals[2])]
    r = Rig(s)
    got = r.run(6.2)
    assert len(got) == 18
    for i, (v, chk, flags, t_us) in enumerate(got):
        k = i % 3
        assert v == vals[k][i // 3] and flags == 0 and chk == bin(v).count("1") & 1
        assert abs(t_us - (s[k].slot / 1000 + (s[k].tbit - 8000) / 2000)) <= 0.26, (i, t_us)
    assert r.bus.seen == {"sync_period": (500000.0, 500000.0), "sync_width": (31000.0, 31000.0)}
    assert not r.bus.errors


@pytest.mark.parametrize("n", [10, 16, 20, 24, 28])
def test_crc_frames(n):
    """The 3-bit CRC, for every frame length class: the tap preset to 2 ends
    at 0 over the data and C2, C1, C0 of the far end's augmented computation."""
    rng = random.Random(n)
    vals = [0, (1 << n) - 1, 1, 1 << (n - 1)] + [rng.getrandbits(n) for _ in range(8)]
    s = ps.Sensor(44.0, n=n, check="crc", values=vals)
    r = Rig([s], n=n, check="crc")
    got = r.run(len(vals) + 0.2)
    assert [(g[0], g[2]) for g in got] == [(v, 0) for v in vals]
    for g, (_, _, bits) in zip(got, s.sent):
        assert g[1] == bits[-3] | bits[-2] << 1 | bits[-1] << 2      # C2 first


@pytest.mark.parametrize("fault,check,flag", [
    ("check", "parity", ps.F_CHECK), ("data", "parity", ps.F_CHECK), ("check", "crc", ps.F_CHECK),
    ("data", "crc", ps.F_CHECK), ("flat", "parity", ps.F_VIOL), ("short", "crc", ps.F_VIOL),
    ("start", "parity", ps.F_START)])
def test_faulty_frames_are_reported(fault, check, flag):
    """A wrong parity bit or CRC, a flipped data bit, a missing mid-bit
    transition, a frame cut short, a wrong start bit: each is flagged, and
    the good frames around it are not."""
    n = 10 if check == "parity" else 16
    good = ps.Sensor(44.0, n=n, check=check, values=[5, 6, 7, 8])
    bad = ps.Sensor(250.0, n=n, check=check, values=[0x2B5 if n == 10 else 0x92B5] * 4, fault=fault)
    r = Rig([good, bad], n=n, check=check)
    got = r.run(4.2)
    first = [g for g in got if g[3] < 150]
    second = [g for g in got if g[3] >= 150]
    assert [(g[0], g[2]) for g in first] == [(v, 0) for v in (5, 6, 7, 8)]
    assert len(second) == 4 and all(g[2] & flag for g in second), [hex(g[2]) for g in second]


@pytest.mark.parametrize("extra", [0, 1])
def test_frame_too_long_is_reported(extra):
    """One bit more than configured, a 0 or a 1, after either kind of last
    bit: the frame's info word says so."""
    for v in (0x155, 0x2AA):
        s = ps.Sensor(44.0, values=[v] * 3, fault="long")
        s.extra = extra
        r = Rig([s])
        got = r.run(3.2)
        assert len(got) == 3 and all(g[2] & ps.F_LONG for g in got), (v, extra, got)


@pytest.mark.parametrize("bit_us", [7.2, 7.6, 8.4, 9.0, 9.8])
def test_bit_time_tolerance(bit_us):
    """Beyond the sensors' +/- 5 % (7.6 to 8.4 us): 7.2 to 9.8 us per bit are read."""
    vals = [0x155, 0x2AA, 0x3FF, 0, 0x0F0, 0x30C]
    r = Rig([ps.Sensor(44.0, bit_us=bit_us, values=vals)])
    assert [(g[0], g[2]) for g in r.run(6.2)] == [(v, 0) for v in vals]


@pytest.mark.parametrize("bit_us", [5.0, 11.5])
def test_far_off_bit_time_is_not_read_silently(bit_us):
    """5.0 and 11.5 us per bit: every frame is flagged (here at start bit 2)."""
    vals = [0x155, 0x2AA, 0x3FF, 0, 0x0F0, 0x30C]
    got = Rig([ps.Sensor(44.0, bit_us=bit_us, values=vals)]).run(6.2)
    assert len(got) == 6 and all(g[2] for g in got), got


@pytest.mark.parametrize("bit_us,jitter_ns", [(8.0, 400.0), (7.6, 250.0), (8.4, 400.0)])
def test_edge_jitter(bit_us, jitter_ns):
    """Every edge moved at random by up to +/- 0.4 us at 8.0 and 8.4 us per
    bit, +/- 0.25 us at 7.6. By the sample points the room is 1 us between two
    edges at 8.0 us and 0.6 us at 7.6 (the decoder samples 5.5 to 6 us after a
    mid-bit transition and looks for the next from 6.5 to 7 us after it)."""
    rng = random.Random(3)
    vals = [rng.getrandbits(10) for _ in range(12)]
    r = Rig([ps.Sensor(44.0, bit_us=bit_us, values=vals, jitter_ns=jitter_ns, seed=9)])
    assert [(g[0], g[2]) for g in r.run(12.2)] == [(v, 0) for v in vals]


@pytest.mark.parametrize("bit_us", [7.6, 8.0, 8.4])
def test_shortest_gap_between_two_frames(bit_us):
    """A second sensor starting 8.4 us after the first one's last bit ends
    (the shortest gap of the far end's sources), after a last bit of either
    value: both frames are read and neither is flagged."""
    va, vb = [0x2AA, 0x155, 0x3FE, 0x001], [0x111, 0x222, 0x333, 0x0F0]
    a = ps.Sensor(44.0, bit_us=bit_us, values=va)
    b = ps.Sensor(44.0 + 13 * bit_us + 8.4, values=vb)
    got = Rig([a, b]).run(4.2)
    assert [(g[0], g[2]) for g in got] == [(v, 0) for pair in zip(va, vb) for v in pair], got


def test_asynchronous_mode():
    """SYNC on a virtual pin: no pulse leaves the chip, the sensors send on
    their own every 250 us, and the frames are read."""
    vals = list(range(100, 110))
    r = Rig([ps.Sensor(0.0, values=vals)], sync=24, sync_mode=False, PERIOD=60000, SYNCW=3)
    got = ps.frames(r.run(6.0) and r.words, 10, 60000)
    assert [(g[0], g[2]) for g in got] == [(v, 0) for v in vals]
    assert r.uo_seen == 0 and not r.bus.syncs


def test_slow_host_loses_words_in_a_visible_way():
    """Nobody reads the FIFO for 6 periods (12 frames, room for 4): words are
    dropped, never blocked on; the sync period does not move; once the host
    reads again the pairs are back in step."""
    vals = list(range(1, 25))
    s = [ps.Sensor(44.0, values=vals[0::2]), ps.Sensor(250.0, values=vals[1::2])]
    r = Rig(s, drain=False)
    r.run(6.2)
    assert len(r.mh.chip.cores[0].rxf) == 8
    r.words += r.mh.pop_all(0)
    r.drain = True
    got = r.run(6.0)
    assert [g[0] for g in got] == [1, 2, 3, 4] + vals[12:]
    assert all(g[2] == 0 for g in got)
    assert r.bus.seen["sync_period"] == (500000.0, 500000.0)


def test_line_stuck_high_or_noisy_does_not_stop_the_sync():
    """A comparator stuck high gives no frame; the sync pulses go on."""
    class Stuck(ps.Psi5Bus):
        def drive(self, t):
            return 1
    r = Rig([])
    r.bus = Stuck([])
    assert r.run(4.2) == []
    assert len(r.bus.syncs) == 5 and r.bus.seen["sync_period"] == (500000.0, 500000.0)


def test_frame_over_the_period_end_delays_one_sync():
    """A limit, pinned: a frame still running when the period ends is read to
    its end, so that one sync trigger is late (the far end reports the period)."""
    s = ps.Sensor(430.0, values=[0x155, 0x155])
    r = Rig([s])
    got = r.run(3.2)
    assert got and got[0][0] == 0x155
    assert r.bus.errors and r.bus.seen["sync_period"][1] > 505000.0


def test_far_end_rejects_a_wrong_period():
    r = Rig([], PERIOD=900)
    r.run(3.2)
    assert r.bus.errors and r.bus.seen["sync_period"] == (450000.0, 450000.0)
