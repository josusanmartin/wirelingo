"""max6675 firmware on the cycle model against a datasheet far end
(max6675_device.py), which sees only pad levels. docs/blind2/max6675.md.

The chip runs at 48 MHz with CLKDIV 6 (a 125 ns tick). The conversion wait is
(CONV + 1) * 64 ticks; the tests shorten it together with the far end's
conversion time (0.22 s at 48 MHz is 10.6 million clocks per read). One test,
run only with BLIND2_SLOW=1, measures the shipped CONV against the
datasheet's 0.22 s."""
import os
import pathlib
import sys

import pytest

from pe import asm, host, isa
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import max6675_device as mx

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1e9 / 48e6
CS, SCK, SO = 8, 9, 16            # uo0, uo1, ui0
CONV_SHIPPED = 30000              # the header's value: 240 ms
NO_DEVICE, OPEN = 1 << 16, 1 << 18


def load(conv):
    return asm.assemble((FW / "max6675.pasm").read_text(), {"CS": CS, "CONV": conv})


def wait_ns(conv, tick_ns=125.0):
    """The firmware's conversion wait: (CONV + 1) * 64 ticks."""
    return (conv + 1) * 64 * tick_ns


class Rig:
    def __init__(self, dev=None, conv=30, clkdiv=6 << 8, clk_ns=CLK_NS, pull=1, t_conv=None):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.clk_ns, self.pull = clk_ns, pull
        tick = clk_ns * (clkdiv >> 8)
        self.dev = dev or mx.Max6675(t_conv=wait_ns(conv, tick) if t_conv is None else t_conv)
        self.mh.apply(host.load_program(0, load(conv), side_pins=SCK, in_pins=SO, clkdiv=clkdiv))
        self.cs_log = []
        self.mh.start(1)
        self.rx = []

    def t(self):
        return self.mh.chip.cycle * self.clk_ns

    def step(self):
        m = self.mh
        t = self.t()
        uo, _, _ = m.chip.outputs()
        cs, sck = (uo >> (CS - 8)) & 1, (uo >> (SCK - 8)) & 1
        if not self.cs_log or self.cs_log[-1][1] != cs:
            self.cs_log.append((t, cs))
        self.dev.feed(t, cs, sck)
        # what SO shows just before this cycle's closing edge, the one that samples the pads
        v, oe = self.dev.drive(t + self.clk_ns - 0.001)
        m.ui = v if oe else self.pull
        m.step()
        c = m.chip.cores[0]
        while c.rxf:
            self.rx.append(c.rxf.pop(0))

    def read(self, limit=3_000_000):
        """One request, one reply."""
        self.mh.chip.cores[0].txf.append(1)
        n = len(self.rx)
        for _ in range(limit):
            self.step()
            if len(self.rx) > n:
                return self.rx[-1]
        raise AssertionError("no reply")


def test_fits_and_uses_v02_words_only():
    p = load(CONV_SHIPPED)
    assert len(p.words) == 19
    assert not {isa.v03_feature(w) for w in p.words} - {None}


def test_reads_and_figures_at_the_pads():
    """Readings across the range, and the smallest figures the far end saw
    against the datasheet's limits (and the exact values the header gives)."""
    r = Rig()
    for temp in (0, 1, 0x555, 0xAAA, 0xABC, 4095, 100 * 4):
        r.dev.temp = temp
        w = r.read()
        assert w >> 16 == 0, hex(w)
        assert (w >> 3) & 0xFFF == temp, (hex(w), temp)
        assert w & 6 == 0
    assert not r.dev.errors, r.dev.errors
    assert all(fresh and n == 16 for _, _, fresh, n in r.dev.reads)
    s = r.dev.seen
    print(f"\nMAX6675 figures at the pads, ns: {s}")
    assert s["tCSS"] >= mx.T_CSS and s["tCH"] >= mx.T_CH and s["tCL"] >= mx.T_CL and s["period"] >= mx.T_PERIOD
    assert {k: round(v, 3) for k, v in s.items() if k != "cs_high"} == \
        {"tCSS": 375.0, "tCH": 250.0, "tCL": 250.0, "period": 500.0}


def test_every_temperature_bit():
    r = Rig()
    for k in range(12):
        for temp in (1 << k, 4095 ^ (1 << k)):
            r.dev.temp = temp
            assert (r.read() >> 3) & 0xFFF == temp
    assert not r.dev.errors, r.dev.errors


def test_sample_point():
    """SO is read 208 ns after the SCK fall's pad edge (10 clocks): a device
    as slow as 200 ns still reads right, one at 215 ns does not. The
    datasheet's maximum is 100 ns."""
    for t_do, good in ((100.0, True), (200.0, True), (215.0, False)):
        r = Rig(mx.Max6675(t_conv=wait_ns(30), t_do=t_do))
        r.dev.temp = 0xA5A
        w = r.read()
        assert ((w >> 3) & 0xFFF == 0xA5A) == good, (t_do, hex(w))
    # D15, enabled by CS: read 333 ns after CS falls (16 clocks)
    for t_dv, good in ((100.0, True), (330.0, True), (340.0, False)):
        r = Rig(mx.Max6675(t_conv=wait_ns(30), t_dv=t_dv), pull=1)
        r.dev.temp = 0x123
        w = r.read()
        assert (w & NO_DEVICE == 0) == good, (t_dv, hex(w))


def test_open_thermocouple_is_reported():
    r = Rig()
    r.dev.temp = 0x200
    assert r.read() >> 16 == 0
    r.dev.open_tc = True
    w = r.read()
    assert w & OPEN and w & 4 and not w & NO_DEVICE, hex(w)
    r.dev.open_tc = False
    assert r.read() >> 16 == 0
    assert not r.dev.errors, r.dev.errors


def test_missing_device_is_reported_with_a_pull_up_only():
    """Nothing drives SO. Pulled up, the 16 bits are all ones and the reply
    says no device. Pulled down they are 0x0000, a legal 0 degC: the limit the
    header states."""
    r = Rig(mx.Max6675(present=False), pull=1)
    w = r.read()
    assert w & 0xFFFF == 0xFFFF and w & NO_DEVICE, hex(w)
    r = Rig(mx.Max6675(present=False), pull=0)
    assert r.read() == 0


def test_d0_is_not_driven():
    """D0 is three-state: the reply's bit 0 is whatever the pad floats to."""
    for pull in (0, 1):
        r = Rig(pull=pull)
        r.dev.temp = 0x7FF
        w = r.read()
        assert w & 1 == pull and (w >> 3) & 0xFFF == 0x7FF and w >> 16 == 0


def test_requests_in_a_burst_each_get_a_whole_conversion():
    """Three requests pushed at once: CS stays high a whole conversion before
    each, so every reading is fresh and follows the thermocouple."""
    r = Rig()
    r.mh.chip.cores[0].txf += [1, 1, 1]
    got = []
    for temp in (10, 20, 30):
        r.dev.temp = temp
        n = len(r.rx)
        while len(r.rx) == n:
            r.step()
        got.append((r.rx[-1] >> 3) & 0xFFF)
    assert got == [10, 20, 30]
    assert not r.dev.errors and all(f for _, _, f, _ in r.dev.reads)
    assert r.dev.seen["cs_high"] >= r.dev.t_conv
    # exactly: the wait, then ldi, pull and pin (3 ticks)
    assert round(r.dev.seen["cs_high"], 3) == wait_ns(30) + 3 * 125


def test_a_late_request_is_served_at_once():
    r = Rig()
    r.dev.temp = 77
    for _ in range(40000):                 # 833 us idle: more than the 248 us wait of CONV 30
        r.step()
    t0 = r.t()
    assert (r.read() >> 3) & 0xFFF == 77
    falls = [t for t, v in r.cs_log if v == 0 and t >= t0]
    assert falls and falls[0] - t0 < 2 * 125 + 3 * CLK_NS, falls[0] - t0


def test_far_end_catches_a_read_before_the_conversion_ends():
    """Teeth: firmware built with too short a wait reads early; the far end
    says so and gives the old result."""
    r = Rig(conv=10, t_conv=wait_ns(30))
    r.dev.temp = 50
    r.read()                               # after power-up: too early as well
    r.dev.temp = 60
    w = r.read()
    assert (w >> 3) & 0xFFF != 60
    assert any("into a conversion" in e for e in r.dev.errors)


def test_far_end_catches_a_fast_clock():
    """Teeth: the same program with a 41.7 ns tick has 83 ns SCK phases."""
    r = Rig(clkdiv=2 << 8, t_conv=0)
    r.read()
    assert any("tCH" in e for e in r.dev.errors) and any("tCL" in e for e in r.dev.errors)
    assert any("4.3 MHz" in e for e in r.dev.errors)


def test_conversion_wait_is_exactly_the_formula():
    """CS high before a read is (CONV + 1) * 64 ticks plus 3, measured for two
    values of CONV. By that formula the shipped CONV gives 240.008 ms against
    the 220 ms maximum conversion time (the next test measures it)."""
    for conv in (30, 300):
        r = Rig(conv=conv)
        r.read()
        assert round(r.dev.seen["cs_high"], 3) == wait_ns(conv) + 3 * 125 and not r.dev.errors
    assert wait_ns(CONV_SHIPPED) >= mx.T_CONV_NS and wait_ns(CONV_SHIPPED) == 240.008e6


@pytest.mark.skipif(not os.environ.get("BLIND2_SLOW"), reason="3.8 million clocks: set BLIND2_SLOW=1")
def test_shipped_conversion_wait_against_the_datasheet():
    """The shipped CONV against the datasheet's 0.22 s, start to first read.
    Run with CLKDIV 2 at a 16 MHz clock: the same 125 ns tick as CLKDIV 6 at
    48 MHz and a third of the clocks to simulate. (Not CLKDIV 1 at 8 MHz: the
    synchroniser's 2 clocks would then be 2 ticks and SO would be read at the
    SCK fall itself. A slower clock keeps the output waveform, not the input
    sample point.)"""
    r = Rig(mx.Max6675(), conv=CONV_SHIPPED, clkdiv=2 << 8, clk_ns=62.5)
    r.dev.temp = 0x321
    core = r.mh.chip.cores[0]
    core.txf.append(1)
    while not r.rx:
        if core.dcnt > 2:                  # inside the wait loop's delay: nothing moves on the pins
            for _ in range(2 * (core.dcnt - 1)):
                r.mh.chip.step(r.mh.ui, 0)
        r.step()
    assert (r.rx.pop() >> 3) & 0xFFF == 0x321
    assert not r.dev.errors, r.dev.errors
    assert all(f for _, _, f, _ in r.dev.reads)
    print(f"\nCS high before a read: {r.dev.seen['cs_high'] / 1e6:.4f} ms (conversion <= 220 ms)")
    assert r.dev.seen["cs_high"] >= mx.T_CONV_NS
    assert round(r.dev.seen["cs_high"]) == (CONV_SHIPPED + 1) * 64 * 125 + 3 * 125
