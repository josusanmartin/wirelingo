"""biss_c and biss_ma firmware (two cores) on the cycle model against an
encoder written from the protocol documents (biss_c_device.py), which sees
MA and drives SLO, with a line delay that is not a multiple of anything.
48 MHz project clock throughout."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import biss_c_device as bd
from blind2_rig import CLK_NS, couple, now_ns

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
MA, SLO = 8, 16                        # uo0, ui0
GO, CDM = 0, 1                         # flags
WAITS = {"TRDY": 2500, "TACK": 2500, "TBUSY": 2500, "TOUT": 3000}


def programs(h, **over):
    defs = {"SLO": SLO, "H": h, "GO": GO, "CDM": CDM, **WAITS, **over}
    return asm.assemble_all((FW / "biss_c.pasm").read_text(), defs)


class Rig:
    def __init__(self, dev=None, h=3, clkdiv=1, **over):
        self.dev = dev or bd.Encoder()
        self.h, self.clkdiv = h, clkdiv
        self.waits = {**WAITS, **over}
        master, clock = programs(h, **over)
        self.sizes = (len(master.words), len(clock.words))
        m = self.mh = ModelHost(ncores=3, nbanks=3)
        m.write(sim.A_POUT, 1 << MA)                   # MA idles high before anything runs
        m.apply(host.pin_owner_writes({MA: 1}))        # core 1 drives MA
        m.apply(host.load_program(0, master, clkdiv=clkdiv << 8))
        m.write(sim.core_reg(0, sim.C_CRCCTRL), bd.CRCCTRL)
        m.apply(host.load_program(1, clock, side_pins=MA, clkdiv=clkdiv << 8))
        m.ui = 1
        couple(m, self.before)
        m.start(0b11)

    def before(self):
        """The clock edge about to be stepped is at t. MA has had its level since
        the edge before, and SLO is sampled at this one."""
        t = now_ns(self.mh)
        self.dev.feed(t - CLK_NS, self.mh.chip.outputs()[0] & 1)
        self.mh.ui = self.dev.slo(t)

    def cycle(self, cdm=0, limit=400_000):
        n = self.dev.nbits
        self.mh.push(0, bd.cycle_word(n, cdm))
        words = []
        for _ in range(limit):
            self.mh.step()
            words += self.mh.pop_all(0)
            if words and ((words[0] & 0xFFFF) or len(words) == bd.cycle_words(n)):
                return bd.Cycle(words, n, self.waits["TACK"], self.waits["TOUT"])
        raise AssertionError(f"cycle did not end: {[hex(w) for w in words]}")

    def settle(self, ns=60e3):
        for _ in range(int(ns / CLK_NS)):
            self.mh.step()


def good(c, dev):
    return (c.ok and c.crc_ok and not c.stuck
            and (c.position, c.n_err, c.n_warn, c.cds) == dev.sent[-1])


def test_cycles_at_8mhz():
    """H = 3: MA is 6 clocks, 125 ns, the highest 1:1 clock rate 48 MHz gives under
    the 10 MHz limit. 26-bit positions, the error and warning bits both ways."""
    r = Rig()
    d = r.dev
    rng = random.Random(1)
    for i in range(12):
        d.position = rng.getrandbits(26) if i else 0x2ABCDE5
        d.n_err, d.n_warn = (1, 1) if i < 4 else (rng.getrandbits(1), rng.getrandbits(1))
        c = r.cycle()
        assert good(c, d), (c.__dict__, d.sent[-1])
    r.settle()
    assert not d.errors, d.errors
    lo, hi = d.seen["ma_period_ns"]
    assert abs(lo - 125) < 1e-6 and abs(hi - 125) < 1e-6
    assert all(abs(x - 62.5) < 1e-6 for x in d.seen["ma_low_ns"])
    assert d.seen["extra_clocks"] == 1                 # one clock more than the frame, with no line delay
    assert d.cdm == [0] * 12
    assert d.seen["ready_to_start_ns"] > 0             # every cycle began after SLO came back


@pytest.mark.parametrize("h,clkdiv,khz", [(3, 1, 8000), (24, 1, 1000), (86, 1, 279.07), (75, 4, 80)])
def test_ma_rates(h, clkdiv, khz):
    """Both ends of what one build parameter reaches, and the specification's
    lowest rate (80 kHz) with a divider of 4."""
    r = Rig(h=h, clkdiv=clkdiv, TACK=9000, TBUSY=9000, TOUT=9000)
    d = r.dev
    d.position = 0x155AA33
    assert good(r.cycle(), d)
    d.position = 0x2AA55CC
    assert good(r.cycle(), d)
    r.settle()
    assert not d.errors, d.errors
    lo, hi = d.seen["ma_period_ns"]
    assert abs(1e6 / lo - khz) < 0.01 * khz / 100 + 0.01 and hi - lo < 1e-6, (lo, hi)
    assert all(abs(x - lo / 2) < 1e-6 for x in d.seen["ma_low_ns"])


@pytest.mark.parametrize("nbits", [18, 24, 26, 32, 36, 56, 64])
def test_position_lengths(nbits):
    """18, 26, 32 and 36 are a commercial encoder family's lengths; 24 and 56
    make the bits an exact number of words; 64 is three words."""
    d = bd.Encoder(nbits=nbits)
    r = Rig(d)
    rng = random.Random(nbits)
    for value in ((1 << nbits) - 1, 0, 1 << (nbits - 1), 1, rng.getrandbits(nbits), rng.getrandbits(nbits)):
        d.position = value
        c = r.cycle()
        assert good(c, d), (hex(c.position), hex(value))
    assert not d.errors, d.errors


def delays():
    fine = [i * CLK_NS / 4 for i in range(0, 49)]                   # 0 to 250 ns in quarter clocks
    coarse = [417.3, 1000.0, 1234.5, 5000.0, 12345.6, 40000.0]      # to the 40 us the specification allows
    return fine + coarse


def test_line_delay_is_followed_at_8mhz():
    """The delay from MA to SLO as the master sees it, from 0 to 40 us (320 MA
    periods at 8 MHz), in steps finer than the chip's clock. Each bit is right
    only for 62.5 ns (3 clocks) around its middle and wrong outside, so this
    also bounds where the firmware samples."""
    rng = random.Random(3)
    for delay in delays():
        d = bd.Encoder(delay_ns=delay, eye_ns=62.5)
        r = Rig(d)
        for _ in range(2):
            d.position = rng.getrandbits(26)
            c = r.cycle()
            assert good(c, d), (delay, c.__dict__, d.sent[-1])
        r.settle(delay + 60e3)
        assert not d.errors, (delay, d.errors)
        assert d.seen["extra_clocks"] >= delay // 125


def test_sample_point_window():
    """How narrow the eye may be: 2 clocks (41.7 ns) around the middle still
    reads at every delay phase; 1 clock does not at some. So the sample lands
    within about a clock of the bit's middle."""
    def all_read(eye):
        for i in range(0, 24):
            d = bd.Encoder(delay_ns=i * CLK_NS / 4, eye_ns=eye)
            d.position = 0x2AAAAAA ^ (i * 0x10101)
            if not good(Rig(d).cycle(), d):
                return False
        return True
    assert all_read(2 * CLK_NS + 0.1)
    assert not all_read(CLK_NS * 0.9)


@pytest.mark.parametrize("ack_clocks", [1, 2, 7, 100, 319])
def test_ack_length(ack_clocks):
    """The slave holds ACK while it works: from 1 clock up to tbusy = 40 us (320 clocks at 8 MHz)."""
    d = bd.Encoder(ack_clocks=ack_clocks)
    r = Rig(d)
    d.position = 0x3C3C3C3
    c = r.cycle()
    assert good(c, d)
    assert not d.errors, d.errors
    # the header's measurement: GO to ACK is the same whatever ACK's length
    assert 10 <= c.ack_ticks <= 16, c.ack_ticks


@pytest.mark.parametrize("timeout_ns", [12.5e3, 20e3, 40e3])
def test_timeout_is_waited_for(timeout_ns):
    """Two cycles asked for at once: the second must not start until SLO is
    high again. The trailer's measurement of the timeout agrees with the slave's."""
    d = bd.Encoder(timeout_ns=timeout_ns)
    r = Rig(d)
    r.mh.push(0, bd.cycle_word(26))
    r.mh.push(0, bd.cycle_word(26))
    words = []
    for _ in range(20000):
        r.mh.step()
        words += r.mh.pop_all(0)
        if len(words) == 2 * bd.cycle_words(26):
            break
    a = bd.Cycle(words[:4], 26, WAITS["TACK"], WAITS["TOUT"])
    b = bd.Cycle(words[4:], 26, WAITS["TACK"], WAITS["TOUT"])
    r.settle()
    assert a.ok and a.crc_ok and b.ok and b.crc_ok
    assert not d.errors, d.errors
    assert d.cycles == [40, 40]
    assert 0 < d.seen["ready_to_start_ns"] < 1000
    # from the last bit's middle: half a bit, the extra clock, then the timeout
    assert abs(a.timeout_ticks * CLK_NS - timeout_ns) < 400, a.timeout_ticks


def test_cdm_out_and_cds_in():
    """The control bits a register access is built from, one of each per cycle:
    CDM is MA's level during the timeout, inverted; CDS follows START."""
    rng = random.Random(9)
    cdm = [rng.getrandbits(1) for _ in range(16)]
    cds = [rng.getrandbits(1) for _ in range(16)]
    d = bd.Encoder(cds=cds)
    r = Rig(d)
    got = []
    for bit in cdm:
        d.position = rng.getrandbits(26)
        c = r.cycle(cdm=bit)
        assert good(c, d)
        got.append(c.cds)
    r.settle()
    assert d.cdm == cdm and got == cds
    assert not d.errors, d.errors


@pytest.mark.parametrize("fault", ["crc", "data"])
def test_a_wrong_crc_is_reported(fault):
    d = bd.Encoder(fault=fault)
    r = Rig(d)
    d.position = 0x1234567
    c = r.cycle()
    assert c.ok and not c.crc_ok
    d.fault = None                                      # and the next cycle is good again
    assert good(r.cycle(), d)


@pytest.mark.parametrize("fault,code,wait", [("no_ack", bd.NO_ACK, "TACK"), ("no_start", bd.NO_START, "TBUSY"),
                                             ("stuck_low", bd.NOT_READY, "TRDY")])
def test_a_silent_encoder_is_reported(fault, code, wait):
    """No encoder, an encoder that never finishes, a line stuck low: one header
    word with the reason, after the tick budget of the wait that failed, and MA
    back at rest."""
    d = bd.Encoder(fault=fault)
    r = Rig(d)
    t0 = now_ns(r.mh)
    c = r.cycle()
    took = now_ns(r.mh) - t0
    assert not c.ok and c.code == code
    assert WAITS[wait] * CLK_NS < took < (WAITS[wait] + 80) * CLK_NS, took
    r.settle()
    assert r.mh.chip.outputs()[0] & 1 == 1              # MA idle high
    assert not (r.mh.chip.flags >> GO) & 1
    if fault != "stuck_low":
        d.fault = None
        d.busy = False
        assert good(r.cycle(), d)


def test_slo_never_released_is_reported():
    d = bd.Encoder(fault="stuck_timeout")
    r = Rig(d)
    c = r.cycle()
    assert c.ok and c.crc_ok and c.stuck
    c = r.cycle()                                       # SLO is still low: the next cycle is refused
    assert c.code == bd.NOT_READY


def test_far_end_has_teeth():
    """The encoder model objects to a master outside the specification:
    a 12 MHz clock, and too few clocks."""
    d = bd.Encoder()
    r = Rig(d, h=2)                                     # 4 clocks per MA period: 12 MHz
    r.cycle()
    r.settle()
    assert any("outside 80 kHz to 10 MHz" in e for e in d.errors), d.errors
    d = bd.Encoder(nbits=26)
    r = Rig(d)
    r.mh.push(0, bd.cycle_word(20))                     # the host asks for 6 bits too few
    r.settle(200e3)
    assert any("MA stopped after" in e for e in d.errors), d.errors


def test_crc_vector_from_the_application_note():
    """AN21: data 010011010101 gives 0x1C as transmitted. The firmware's
    constant: the register after a right frame, from the same routine."""
    bits = [int(c) for c in "010011010101"]
    assert bd.crc6(bits) ^ 0x3F == 0x1C
    for value in (0, 1, 0x2ABCDE5, 0x3FFFFFF):
        assert bd.crc6(bd.frame_bits(value, 26)) == 0x02


def test_program_sizes():
    assert Rig().sizes == (47, 5)
