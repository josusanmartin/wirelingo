"""profibus_fdl firmware on the cycle model against a pins-only PROFIBUS
station (profibus_device.py), which decodes the bus by its own bit clock,
checks each request and answers. docs/blind2/profibus.md.

48 MHz throughout. 1.5 Mbit/s is CLKDIV 1 with 32 ticks per bit; the other
rates change CLKDIV only."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, isa, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import profibus_device as pb

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
F_CLK = 48e6
CLK_NS = 1e9 / F_CLK
TX, DE, RX = 8, 9, 16             # uo0, uo1, ui0
TB = 32
ADDR, MASTER = 5, 2


def source():
    return (FW / "profibus_fdl.pasm").read_text()


def echo(p):
    """The station's answers: SD1 gets SD1, SD2 its data reversed, SD3 its data plus one."""
    if p["kind"] == "SD1":
        return pb.sd1(p["sa"], p["da"], 0x00)
    if p["kind"] == "SD3":
        return pb.sd3(p["sa"], p["da"], 0x08, bytes((b + 1) & 255 for b in p["du"]))
    return pb.sd2(p["sa"], p["da"], 0x08, p["du"][::-1])


class Rig:
    def __init__(self, respond=echo, bit_rate=1_500_000, text=None, tsl_bits=300, **skw):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.bit = 1e9 / bit_rate
        prog = asm.assemble(text or source(), pb.defines(tsl_bits=tsl_bits))
        self.div = host.clkdiv_for(F_CLK, TB * bit_rate)
        self.mh.apply(host.load_program(0, prog, clkdiv=self.div))
        self.mh.write(sim.core_reg(0, sim.C_CRCCTRL), pb.CRCCTRL)
        self.mh.write(sim.A_POUT, 1 << TX)
        self.mh.ui = 1
        self.st = pb.Station(ADDR, respond, bit_rate=bit_rate, **skw)
        self.core = self.mh.chip.cores[0]
        self.mh.start(1)
        self.rx = []
        self.drain = True           # the host reads the RX FIFO as words appear (False: only after the answer)
        self.feed_gap = 0           # clocks the host lets pass between refills of the TX FIFO
        self.de = [(0.0, 0)]
        self.t_done = None

    def t(self):
        return self.mh.chip.cycle * CLK_NS

    def step(self):
        m, t = self.mh, self.t()
        uo, _, _ = m.chip.outputs()
        tx, de = (uo >> (TX - 8)) & 1, (uo >> (DE - 8)) & 1
        if de != self.de[-1][1]:
            self.de.append((t, de))
        self.st.feed(t, tx, de)
        m.ui = self.st.bus(t + CLK_NS - 0.001)      # the bus at this cycle's closing edge
        m.step()
        if self.drain or self.st.tx is None:        # a lazy host reads only once the bus is quiet
            while self.core.rxf:
                self.rx.append(self.core.rxf.pop(0))

    def cycle(self, frame, expect=True, limit=None):
        """One message cycle: (status word, the response's characters)."""
        words = pb.request_words(frame, expect)
        self.core.txf.extend(words[:8])             # one burst, as the header asks
        words = words[8:]
        self.rx = []
        wait = 0
        for _ in range(limit or int(40_000 * self.bit / CLK_NS)):
            if words and len(self.core.txf) < 8:
                if wait:
                    wait -= 1
                else:
                    self.core.txf.append(words.pop(0))
                    wait = self.feed_gap
            self.step()
            if self.mh.chip.flags & 1:
                self.t_done = self.t()
                self.rx += self.core.rxf
                self.core.rxf.clear()
                self.mh.chip.flags = 0              # the host's FLAGS_CLR
                return pb.response(self.rx)
        raise AssertionError("the cycle did not end")


def clean(st):
    assert not st.errors, st.errors
    assert st.contention == 0
    assert all(abs(g) < 1.0 for g in st.gaps), max(st.gaps, key=abs)
    assert all(abs(x) < 1.0 for x in st.de_lag), st.de_lag
    assert all(x >= pb.TSYN for x in st.tsyn), st.tsyn


def test_fits_and_uses_v02_words_only():
    p = asm.assemble(source(), pb.defines())
    assert len(p.words) == 153
    assert not {isa.v03_feature(w) for w in p.words} - {None}


def test_sd1_cycle_and_timing_at_the_pads():
    """A request without data and its answer at 1.5 Mbit/s: what the station
    decoded by its own bit clock, and every timing figure it measured."""
    r = Rig()
    for _ in range(3):
        st, data = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
        assert (st, data) == (6, pb.sd1(MASTER, ADDR, 0x00))
    s = r.st
    assert [q[1] for q in s.requests] == [pb.sd1(ADDR, MASTER, 0x49)] * 3
    clean(s)
    print(f"\nPROFIBUS 1.5 Mbit/s: idle before a request {min(s.tsyn):.2f} bits; start-to-start less 11 bits "
          f"{max(map(abs, s.gaps)):.3f} ns; edge off the bit grid {s.skew:.3f} ns; DE on {s.de_lead[0]:.0f} ns "
          f"before the start bit, off {max(map(abs, s.de_lag)):.3f} ns after the last stop bit")
    assert s.skew < 1.0                              # every edge on the 666.67 ns grid
    assert all(round(x / CLK_NS) == TB + 2 for x in s.de_lead)
    # back to back: the next request waits for 42 bits of high line, counted from about the
    # middle of the answer's last stop bit, and the driver's lead adds one more
    assert all(43 <= x < 45 for x in s.tsyn[1:]), s.tsyn


def test_sd2_every_length_mod_4_and_sd3():
    """Data lengths 1..21 (the longest request one FIFO load holds), so the
    packing of both directions is used at every remainder; and SD3."""
    r = Rig()
    rng = random.Random(3)
    for n in range(1, 22):
        du = bytes(rng.randrange(256) for _ in range(n))
        st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
        want = pb.sd2(MASTER, ADDR, 0x08, du[::-1])
        assert (st, data) == (len(want), want), (n, hex(st), data.hex())
        assert r.st.requests[-1][1] == pb.sd2(ADDR, MASTER, 0x5D, du)
    du = bytes(range(8))
    st, data = r.cycle(pb.sd3(ADDR, MASTER, 0x5D, du))
    assert (st, data) == (14, pb.sd3(MASTER, ADDR, 0x08, bytes(range(1, 9))))
    clean(r.st)


def test_every_byte_value_both_ways():
    """All 256 byte values as data, both directions: the parity of each."""
    r = Rig()
    for base in range(0, 256, 16):
        du = bytes(range(base, base + 16))
        st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
        assert st == 25 and pb.parse(data)["du"] == du[::-1]
    clean(r.st)


def test_short_acknowledgement_and_token():
    r = Rig(respond=lambda p: bytes([pb.SC]))
    assert r.cycle(pb.sd2(ADDR, MASTER, 0x43, b"\x01\x02")) == (1, bytes([pb.SC]))
    # a token to another master: three characters, no FCS, no ED, nothing expected
    assert r.cycle(pb.sd4(3, MASTER), expect=False) == (0, b"")
    assert r.st.requests[-1][1] == pb.sd4(3, MASTER) and r.st.requests[-1][2]["kind"] == "SD4"
    # a token as the answer is received as its three characters
    r.st.respond = lambda p: pb.sd4(MASTER, ADDR)
    assert r.cycle(pb.sd1(ADDR, MASTER, 0x49)) == (3, pb.sd4(MASTER, ADDR))
    clean(r.st)


def test_long_frames_with_the_host_keeping_up():
    """244 data bytes each way: the host refills the TX FIFO during the
    request and reads the RX FIFO during the answer. No idle appears between
    the request's characters."""
    r = Rig()
    du = bytes((7 * i + 1) & 255 for i in range(244))
    st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
    assert st == 253 and data == pb.sd2(MASTER, ADDR, 0x08, du[::-1])
    assert r.st.requests[-1][1] == pb.sd2(ADDR, MASTER, 0x5D, du)
    clean(r.st)


def test_rx_overflow_is_reported():
    """The host does not read during a 60-character answer: 8 words are kept,
    the rest dropped, and the status says so."""
    r = Rig()
    r.drain = False
    st, _ = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, bytes(20)), expect=True)
    assert st == 29                                  # 29 characters fit (7 words and the status)
    r.st.respond = lambda p: pb.sd2(p["sa"], p["da"], 0x08, bytes(51))
    st, _ = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
    assert st & pb.ST_OVERFLOW and st & 0xFF == 60, hex(st)


@pytest.mark.parametrize("fault,flag,nchars", [
    ("fcs", pb.ST_FCS, 15), ("ed", pb.ST_ED, 15), ("le", pb.ST_SD, 3),
    (("parity", 0), pb.ST_PARITY, 15), (("parity", 7), pb.ST_PARITY, 15), (("parity", 14), pb.ST_PARITY, 15),
    (("stop", 6), pb.ST_FRAMING, 7), (("gap", 5, 2.0), pb.ST_SHORT, 5), (("gap", 14, 1.0), pb.ST_SHORT, 14),
    (("short", 9), pb.ST_SHORT, 9), (("short", 1), pb.ST_SHORT, 1), ("silent", pb.ST_NO_RESPONSE, 0)])
def test_faults_in_the_answer_are_reported(fault, flag, nchars):
    """Each fault the far end can put in its answer sets its own status bit,
    and the cycle after it is clean again."""
    r = Rig()
    du = b"\x11\x22\x33\x44\x55\x66"
    r.st.fault = fault
    st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
    assert st & 0xFF00 == flag and st & 0xFF == nchars, (fault, hex(st))
    st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
    assert (st, data) == (15, pb.sd2(MASTER, ADDR, 0x08, du[::-1]))
    assert not r.st.errors, r.st.errors


def test_unknown_start_delimiter_is_reported():
    r = Rig(respond=lambda p: bytes([0x69, 1, 2, 3]))
    st, data = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
    assert st == pb.ST_SD | 1 and data == b"\x69"
    for le in (3, 250):
        r.st.respond = lambda p, le=le: bytes([pb.SD2, le, le, pb.SD2, 1, 2, 3, 6, pb.ED])
        st, _ = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
        assert st == pb.ST_SD | 3, (le, hex(st))


def test_a_small_idle_between_answer_characters_is_tolerated_a_large_one_is_not():
    """The receiver re-arms about a quarter bit before a stop bit ends and
    gives up GAP = 32 ticks later: an idle of half a bit passes, one bit does
    not (the manual allows none; a station that leaves one is out of its
    specification either way)."""
    r = Rig()
    du = b"\x01\x02\x03"
    r.st.fault = ("gap", 6, 0.5)
    assert r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))[0] == 12
    r.st.fault = ("gap", 6, 1.0)
    assert r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))[0] == pb.ST_SHORT | 6


def test_response_time_window():
    """An answer at min TSDR (11 bits) is received: the receiver is armed in
    time. One at the 1.5 Mbit/s max TSDR (150 bits) too. With TSL = 300 bits,
    an answer starting at 295 bits is taken and one at 305 is reported as
    no response; the slot time measures 300 bits."""
    for tsdr, ok in ((11, True), (150, True), (295, True), (305, False)):
        r = Rig(tsdr=tsdr)
        st, data = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
        assert (st == 6) == ok and (st == pb.ST_NO_RESPONSE) == (not ok), (tsdr, hex(st))
        if not ok:
            waited = (r.t_done - r.de[-1][0]) / r.bit
            print(f"\nno response: status {waited:.2f} bits after the driver was released (TSL 300)")
            assert 300 <= waited < 301.5


@pytest.mark.parametrize("scale", [0.98, 0.99, 1.01, 1.02])
def test_station_bit_clock_off(scale):
    """The station's own bit clock 1 % and 2 % fast and slow over a 255
    character answer: every character is re-synchronised on its start bit.
    (The tolerance the standard asks for was not in the pages read.)"""
    r = Rig(tx_bit_scale=scale)
    du = bytes((i * 3) & 255 for i in range(246))
    st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du[:10]))
    assert st == 19
    r.st.respond = lambda p: pb.sd2(p["sa"], p["da"], 0x08, du)
    st, data = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
    assert st == 255 and data == pb.sd2(MASTER, ADDR, 0x08, du), hex(st)


@pytest.mark.parametrize("bit_rate,div", [(500_000, 3.0), (187_500, 8.0), (93_750, 16.0), (45_450, 33.0),
                                          (19_200, 78.125)])
def test_other_bit_rates(bit_rate, div):
    """The same program with another CLKDIV. The station runs at the nominal
    rate; 45.45 kbit/s gets 45449 bit/s from CLKDIV 33 + 1/256 (-0.002 %)."""
    r = Rig(bit_rate=bit_rate, tsl_bits=pb.TSL[bit_rate])
    assert abs(r.div / 256 - div) < 0.005, r.div
    du = b"\x5a\xa5\x00\xff"
    st, data = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, du))
    assert (st, data) == (13, pb.sd2(MASTER, ADDR, 0x08, du[::-1]))
    s = r.st
    assert not s.errors and s.contention == 0 and min(s.tsyn) >= pb.TSYN
    worst = max(max(map(abs, s.gaps)), s.skew) / r.bit
    print(f"\n{bit_rate} bit/s, CLKDIV {r.div / 256}: request timing off the station's grid by at most {worst * 100:.3f} % of a bit")
    assert worst < 0.01


def test_far_end_catches_idle_between_request_characters():
    """Teeth: a stop bit two ticks long (one edit of the firmware), and a host
    that is late with a word, both leave idle inside a request. The station
    reports each. The firmware cannot see the second: the limit its header
    states."""
    bad = source().replace("pin TX, hi                [TB - 8]", "pin TX, hi                [TB - 6]")
    assert bad != source()
    r = Rig(text=bad)
    r.cycle(pb.sd1(ADDR, MASTER, 0x49))
    assert any("idle between characters" in e for e in r.st.errors)
    r = Rig()
    r.feed_gap = 6000                                # the host refills a word every 125 us: too slow
    st, _ = r.cycle(pb.sd2(ADDR, MASTER, 0x5D, bytes(60)))
    assert any("idle between characters" in e for e in r.st.errors)
    assert st == pb.ST_NO_RESPONSE                   # the station does not answer a broken request


def test_far_end_catches_a_wrong_fcs_in_a_request():
    """Teeth: the firmware's FCS with one byte left out of the sum."""
    bad = source().replace("    add r1, r0\n", "    nop\n")
    assert bad != source()
    r = Rig(text=bad)
    st, _ = r.cycle(pb.sd1(ADDR, MASTER, 0x49))
    assert st == pb.ST_NO_RESPONSE and any("FCS" in e for e in r.st.errors)
