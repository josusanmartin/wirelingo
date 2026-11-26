"""spc_master firmware on the cycle model of the release chip (3 cores,
48 MHz) against Hall sensors written from the TLE4998C data sheet
(spc_device.py), which see only the open-drain line. docs/blind2/spc.md."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import spc_device as sp

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1000 / 48
TICK_NS = 8 * CLK_NS                  # CLKDIV 8: 166.67 ns
SPC = 0                               # uio0, open drain, pulled up
GOOD, BUSLOW, NORESP, SYNC, MISSING, RANGE, CRC = range(7)
SRC = (FW / "spc_master.pasm").read_text()
ID_TYP_UT = [10.5, 21.0, 38.0, 64.5]  # the middle of each ID's low-time window
SYNC_TYP_UT = 2.75


def load(smin=756, smax=1260):
    return asm.assemble(SRC, {"SPC": SPC, "SMIN": smin, "SMAX": smax})


def low_ticks(ut_count, ut_ns=3000.0, rise_ns=0.0):
    """L for a low time of ut_count unit times (the firmware adds 2 ticks)."""
    return round((ut_count * ut_ns - rise_ns) / TICK_NS) - 2


class Rig:
    """One core and any number of sensors on one pulled-up line."""

    def __init__(self, *sensors, clkdiv=None, **fw):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.sensors = list(sensors) or [sp.SpcSensor()]
        self.dev = self.sensors[0]
        m = self.mh
        m.write(sim.A_POUT, 1 << SPC)             # released, before open-drain mode is on
        m.write(sim.A_OD, 1 << SPC)
        m.pull_up = 1 << SPC
        kw = {} if clkdiv is None else {"clkdiv": clkdiv}
        m.apply(host.load_program(0, load(**fw), in_pins=SPC, **kw))
        m.write(sim.core_reg(0, sim.C_CRCCTRL), 0x13000D)
        m.start(1)
        self.rx, self.stuck_low = [], False
        self.falls, self.last = [], 1

    def now(self):
        return round(self.mh.chip.cycle * CLK_NS, 4)

    def step(self):
        m, t = self.mh, self.now()
        _, out, oe = m.chip.outputs()
        master_low = 1 if (oe >> SPC) & 1 and not (out >> SPC) & 1 else 0
        low = self.stuck_low
        for s in self.sensors:
            s.feed(t, master_low)
            low |= s.drive(t + CLK_NS - 0.001)[1]
        m.ext_oe, m.uio = (1 << SPC if low else 0), 0
        line = 0 if (master_low or low) else 1
        if line != self.last:
            self.last = line
            if not line:
                self.falls.append(t)
        m.step()
        if m.chip.cores[0].rxf:
            self.rx += m.pop_all(0)

    def trigger(self, L, n=5, count=1, limit=400_000):
        """Queue `count` triggers; (nibbles, result, S) for each."""
        for _ in range(count):
            self.mh.push(0, L | (n << 16))
        for _ in range(limit * count):
            self.step()
            if len(self.rx) >= 2 * count:
                out, self.rx = self.rx, []
                return [([(a >> (4 * (n - 1 - i))) & 15 for i in range(n)], (b >> 16) & 15, b & 0xFFFF)
                        for a, b in zip(out[::2], out[1::2])]
        raise AssertionError(f"no reply: {self.rx}")


def test_size():
    assert len(load().words) == 89


def test_crc_of_the_data_sheets():
    """Figure 18's routine on the one worked example found (status 0000, data
    0111 1001 0011, CRC 0100: the TLE5012B manual's, same polynomial and seed)."""
    assert sp.crc4([0, 7, 9, 3]) == 4


def test_synchronous_frame_and_figures():
    r = Rig()
    L = low_ticks(SYNC_TYP_UT)
    (nib, res, s), = r.trigger(L)
    assert (nib, res, s) == ([0, 7, 9, 3, 4], GOOD, 1008)          # S: 56 unit times of 18 ticks
    assert r.dev.seen["low_ns"] == pytest.approx((L + 2) * TICK_NS, abs=0.01)
    assert sp.SYNC_WINDOW[0] < r.dev.seen["low_ut"] < sp.SYNC_WINDOW[1]
    assert r.dev.seen["low_ut"] == pytest.approx(SYNC_TYP_UT, abs=0.03)
    assert not r.dev.errors, r.dev.errors


def test_retrigger_waits_for_the_sensor():
    """Triggers queued back to back: the next one comes 100 us of quiet line
    after the last nibble's arithmetic, which lasts 8 to 16 us with the
    nibble's value: 110 us here after the end pulse's falling edge (the sensor
    asks for 90)."""
    r = Rig()
    out = r.trigger(low_ticks(SYNC_TYP_UT), count=3)
    assert [o[1] for o in out] == [GOOD] * 3
    assert not r.dev.errors, r.dev.errors
    idle = r.dev.seen["idle_before_trigger_ns"]
    assert 100e3 <= idle < 120e3, idle
    assert idle == pytest.approx(110333.3, abs=1)


@pytest.mark.parametrize("n_data", [3, 4, 5, 6])
def test_frame_lengths(n_data):
    """12 or 16 bit Hall value, with and without the 8 bit temperature."""
    rng = random.Random(n_data)
    r = Rig()
    for _ in range(6):
        r.dev.data = [rng.randrange(16) for _ in range(n_data)]
        (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT), n=n_data + 2)
        assert (nib, res) == (r.dev.nibbles(), GOOD)
    assert not r.dev.errors, r.dev.errors


def test_every_nibble_value_in_every_place():
    r = Rig()
    for v in range(16):
        r.dev.data = [v, 15 - v, v ^ 5]
        r.dev.state = v & 3
        (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
        assert (nib, res) == (r.dev.nibbles(), GOOD)


@pytest.mark.parametrize("ut", [2400.0, 2550.0, 2700.0, 3000.0, 3300.0, 3450.0, 3600.0])
def test_sensor_clock_off_by_up_to_20_percent(ut):
    """The data sheet's +-20 % oscillator: the same nominal trigger still
    falls in the synchronous window, and nibbles are scaled by the measured
    synchronisation period."""
    rng = random.Random(int(ut))
    r = Rig(sp.SpcSensor(ut_ns=ut))
    for data in ([15, 15, 15], [0, 0, 0], [0, 15, 0]) + tuple([rng.randrange(16) for _ in range(3)] for _ in range(5)):
        r.dev.data = list(data)
        (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
        assert (nib, res) == (r.dev.nibbles(), GOOD)
        assert abs(s - 56 * ut / TICK_NS) <= 1
    assert not r.dev.errors, r.dev.errors


def test_two_microsecond_unit_time_setting():
    """The shortest programmable unit time (2 us) at -20 %: 9.6 ticks per unit."""
    r = Rig(sp.SpcSensor(ut_ns=1600.0), smin=500, smax=850)
    for data in ([15, 15, 15], [0, 0, 0], [5, 10, 15]):
        r.dev.data = data
        (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT, 2000.0))
        assert (nib, res) == (r.dev.nibbles(), GOOD)


def test_four_sensors_on_one_line():
    """ID selection: the low time picks the sensor, whose status nibble
    carries its number; the other three stay silent."""
    sensors = [sp.SpcSensor(mode="id", ident=i, data=(i, i + 1, i + 2)) for i in range(4)]
    r = Rig(*sensors)
    for i in (2, 0, 3, 1):
        (nib, res, s), = r.trigger(low_ticks(ID_TYP_UT[i]))
        assert (nib, res) == (sensors[i].nibbles(), GOOD) and nib[0] & 3 == i
        assert [len(x.frames) for x in sensors].count(1) >= 1
    assert [len(x.frames) for x in sensors] == [1, 1, 1, 1]
    assert not any(x.errors for x in sensors), [x.errors for x in sensors]


def test_low_time_scaled_from_the_measured_unit_time():
    """ID 3's window is +-4.6 %. A sensor 15 % slow does not answer the
    nominal pulse (NORESP); the pulse scaled by 1.15 selects it, and the
    reported synchronisation period confirms the factor for later triggers."""
    r = Rig(sp.SpcSensor(mode="id", ident=3, ut_ns=3450.0))
    assert r.trigger(low_ticks(ID_TYP_UT[3]))[0][1:] == (NORESP, 0)
    (nib, res, s), = r.trigger(low_ticks(ID_TYP_UT[3], 3450.0))
    assert (nib, res) == (r.dev.nibbles(), GOOD)
    assert s / 1008 == pytest.approx(1.15, abs=0.002)
    assert len(r.dev.refused) == 1


def test_line_rise_time():
    """7 us from release to the threshold (2.2 kohm and the line's
    capacitance): the host shortens the pulse by it, and edges still decode."""
    r = Rig(sp.SpcSensor(rise_ns=7000.0, data=(15, 0, 15)))
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT, rise_ns=7000.0))
    assert (nib, res, s) == (r.dev.nibbles(), GOOD, 1008)
    assert r.dev.seen["low_ut"] == pytest.approx(SYNC_TYP_UT, abs=0.03)


def after(r, expect=GOOD):
    """The next trigger works: the core is alive and waited for the line."""
    r.dev.mute, r.dev.bad_crc, r.dev.truncate, r.dev.stretch = False, False, None, None
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert (nib, res) == (r.dev.nibbles(), expect)
    assert not r.dev.errors, r.dev.errors


def test_bad_crc_is_reported():
    r = Rig(sp.SpcSensor(bad_crc=True))
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert res == CRC and nib == [0, 7, 9, 3, 5]
    after(r)


def test_no_response_times_out():
    r = Rig(sp.SpcSensor(mute=True))
    t0 = r.now()
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert (res, s) == (NORESP, 0)
    assert 400e3 < r.now() - t0 < 415e3              # 2401 ticks after the release
    after(r)


@pytest.mark.parametrize("edges,result", [(1, MISSING), (2, MISSING), (4, MISSING), (6, MISSING)])
def test_frame_cut_short(edges, result):
    r = Rig(sp.SpcSensor(truncate=edges))
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert res == result
    after(r)


@pytest.mark.parametrize("length", [10.0, 11.0, 28.0, 30.0])
def test_nibble_out_of_range(length):
    r = Rig(sp.SpcSensor(stretch=(2, length)))
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert res == RANGE
    after(r)


def test_nibble_limits_of_the_rounding():
    """11.6 and 27.4 unit times still round to 0 and 15 (and then fail the
    CRC only if the value is wrong: here they are the sensor's real values)."""
    r = Rig(sp.SpcSensor(data=(0, 15, 3), stretch=(1, 11.6)))
    assert r.trigger(low_ticks(SYNC_TYP_UT))[0][:2] == (r.dev.nibbles(), GOOD)
    r = Rig(sp.SpcSensor(data=(0, 15, 3), stretch=(2, 27.4)))
    assert r.trigger(low_ticks(SYNC_TYP_UT))[0][:2] == (r.dev.nibbles(), GOOD)


@pytest.mark.parametrize("ut", [2100.0, 3900.0])
def test_sync_period_out_of_range(ut):
    r = Rig(sp.SpcSensor(ut_ns=ut))
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT, ut))
    assert res == SYNC and abs(s - 56 * ut / TICK_NS) <= 1
    r.dev.ut = 3000.0
    after(r)


def test_line_stuck_low_sends_nothing():
    r = Rig()
    r.stuck_low = True
    (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT))
    assert res == BUSLOW and "low_ns" not in r.dev.seen
    r.stuck_low = False
    after(r)


def test_far_end_refuses_a_wrong_pulse_and_an_early_trigger():
    r = Rig()
    assert r.trigger(low_ticks(6.0))[0][1] == NORESP           # between the windows
    assert r.dev.refused == [pytest.approx(6.0, abs=0.03)]
    s = sp.SpcSensor()
    s.feed(0.0, 1)
    s.feed(8250.0, 0)
    end = s.t_last_end
    s.feed(end + 50e3, 1)                                      # 50 us after the end pulse's edge
    assert any("available" in e for e in s.errors), s.errors


@pytest.mark.parametrize("seed", range(3))
def test_random_frames(seed):
    rng = random.Random(seed)
    for _ in range(4):
        n = rng.choice([3, 4, 5, 6])
        ut = rng.uniform(2400.0, 3600.0)
        r = Rig(sp.SpcSensor(ut_ns=ut, data=[rng.randrange(16) for _ in range(n)], state=rng.randrange(4)))
        for _ in range(4):
            r.dev.data = [rng.randrange(16) for _ in range(n)]
            (nib, res, s), = r.trigger(low_ticks(SYNC_TYP_UT), n=n + 2)
            assert (nib, res) == (r.dev.nibbles(), GOOD), (ut, r.dev.data)
        assert not r.dev.errors, r.dev.errors
