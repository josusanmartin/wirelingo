"""modbus_ascii firmware on the cycle model against a far end written from the
specification (modbus_ascii_device.py), which sees only pad levels.
48 MHz project clock throughout. Two tests run at 19200 baud, the rate the
specification makes the default; the rest run at 115200 baud (an optional rate)
with short timeouts to keep the runs short: the firmware counts ticks, so the
only thing that changes is the divider."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import modbus_ascii_device as mb
from blind2_rig import CLK_NS, F_CLK, couple

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
TX, DE, RX = 8, 9, 16                 # uo0, uo1, ui0
TB = 192
SHORT = {"RT_N": 4, "ICT_N": 4, "TO_T": 1000}        # 4 * 1004 ticks = 20.9 bit times
DEFAULT = {"RT_N": 61, "ICT_N": 61, "TO_T": 61436}   # the header's values for 19200 baud


def program(**over):
    defs = {"TX": TX, "DE": DE, "RX": RX, "TB": TB, "PAR": 0, **SHORT, **over}
    return asm.assemble((FW / "modbus_ascii.pasm").read_text(), defs)


class Rig:
    def __init__(self, dev=None, baud=115200, drain=True, div_scale=1.0, **over):
        self.baud = baud
        self.dev = dev or mb.Server(baud=baud)
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.mh.write(sim.A_POUT, 1 << TX)            # TX idles high before the core runs
        self.div = round(host.clkdiv_for(F_CLK, TB * baud) * div_scale)
        self.mh.apply(host.load_program(0, program(**over), clkdiv=self.div))
        self.mh.ui = 1
        couple(self.mh, self.before)
        self.mh.start(1)
        self.drain = drain
        self.words = []
        self.word_times = []

    def now(self):
        return self.mh.chip.cycle * CLK_NS

    def before(self):
        """Ahead of every clock: the pins since the last edge, and RX at this one."""
        t = self.now()
        uo = self.mh.chip.outputs()[0]
        self.dev.feed(t - CLK_NS, uo & 1, (uo >> 1) & 1)
        self.mh.ui = self.dev.rx(t)

    def step(self):
        m = self.mh
        m.step()
        if self.drain and m.chip.cores[0].rxf:
            self.words += m.pop_all(0)
            self.word_times.append(self.now())

    def run_ns(self, ns):
        for _ in range(int(ns / CLK_NS)):
            self.step()

    def exchange(self, data, expect=True, limit_bits=1500):
        todo = mb.request_words(data, expect)
        self.words = []
        for _ in range(int(limit_bits * 1e9 / self.baud / CLK_NS)):
            if todo and self.mh.tx_level(0) < 8:
                self.mh.push(0, todo.pop(0))
            self.step()
            if self.words and (self.words[-1] >> 7) & 1 and ((self.words[-1] >> 16) & 7) != mb.RESTART:
                return mb.Response(self.words)
            if not expect and not todo and self.dev.de_edges and self.dev.de_edges[-1][1] == 0:
                self.run_ns(30e9 / self.baud)
                return None
        raise AssertionError("no end word")


READ3 = bytes([0x11, 3, 0, 2, 0, 3])


def test_read_at_19200_and_the_bit_time():
    """The specification's default rate. The far end decodes the request and
    judges every edge against the 1 % a transmitter is allowed (3.2)."""
    r = Rig(baud=19200)
    resp = r.exchange(READ3)
    d = r.dev
    assert not d.errors, d.errors
    assert d.requests == [READ3]
    assert resp.good and resp.why == 0 and not resp.status & 0x7F
    want = bytes([0x11, 3, 6]) + b"".join(d.reg[i].to_bytes(2, "big") for i in (2, 3, 4))
    assert resp.body == want and resp.data[-1] == mb.lrc(want)
    # the divider: 13 + 5/256 clocks per tick, 192 ticks per bit
    assert r.div == (13 << 8) | 5
    bit_ns = TB * (13 + 5 / 256) * CLK_NS
    assert abs(bit_ns - 1e9 / 19200) / (1e9 / 19200) < 2e-4
    # measured on the wire: inside each character, from its start edge to an edge 8 or 9 bits later
    assert all(abs(x - bit_ns) < 5 for x in d.seen["bit_ns"]), (d.seen, bit_ns)
    e = d.tx_edges
    assert d.seen["rate_error"] < 0.002, d.seen
    # the driver: on before the first start bit, off at the end of the last stop bit
    on, off = d.de_edges[0][0], d.de_edges[1][0]
    tick = (13 + 5 / 256) * CLK_NS
    assert abs((e[0][0] - on) / tick - 3) < 0.5              # on 3 ticks before the start bit
    last_stop_end = d.rx_uart.chars[-1][0] + 10 * bit_ns     # by the sender's own bit time
    assert -CLK_NS <= off - last_stop_end <= 2 * tick, (off - last_stop_end) / tick
    assert len(d.rx_uart.chars) == 1 + 2 * 7 + 2


def test_write_register_and_every_hex_digit():
    r = Rig()
    rng = random.Random(7)
    for value in (0xABCD, 0xEF01, 0x2345, 0x6789, rng.getrandbits(16)):
        req = bytes([0x11, 6, 0, 5]) + value.to_bytes(2, "big")
        resp = r.exchange(req)
        assert resp.good and resp.body == req, (resp.data.hex(), hex(resp.status))
        assert r.dev.reg[5] == value
    assert not r.dev.errors, r.dev.errors


def test_broadcast_is_sent_and_nothing_is_awaited():
    r = Rig()
    assert r.exchange(bytes([0, 6, 0, 1, 0x12, 0x34]), expect=False) is None
    assert r.dev.reg[1] == 0x1234 and not r.dev.replies and not r.dev.errors
    assert not r.words and not r.mh.chip.cores[0].rxf
    resp = r.exchange(bytes([0x11, 3, 0, 1, 0, 1]))        # and the core is ready for the next request
    assert resp.good and resp.body == bytes([0x11, 3, 2, 0x12, 0x34])


def test_a_long_request_and_an_exception_reply():
    """23 bytes: six FIFO words, a count that is not a multiple of 4, an LRC over all of it."""
    r = Rig()
    req = bytes([0x11, 16, 0, 0, 0, 8, 16]) + bytes(range(0xF0, 0x100))
    resp = r.exchange(req)
    assert r.dev.requests == [req] and not r.dev.errors, r.dev.errors
    assert resp.good and resp.body == bytes([0x11, 0x90, 1])


def test_odd_parity_build():
    r = Rig(mb.Server(baud=115200, parity=1), PAR=1)
    resp = r.exchange(READ3)
    assert resp.good and not r.dev.errors, r.dev.errors
    r = Rig(mb.Server(baud=115200, parity=1))               # an even-parity build hears parity errors
    resp = r.exchange(READ3)
    assert r.dev.errors and resp.why == 1                    # and the server does not answer it


@pytest.mark.parametrize("fault,why,flags", [
    ("lrc", 0, 0),
    ("parity", 0, mb.ST_PAR),
    ("stop", 0, mb.ST_FRAME),
    ("bad_char", 0, mb.ST_BAD),
    ("lowercase", 0, mb.ST_BAD),
    ("odd", 0, 0),
    ("no_lf", 3, 0),
    ("cut", 2, 0),
    ("silent", 1, mb.ST_HUNT),
])
def test_a_broken_reply_is_reported(fault, why, flags):
    """One rule broken by the far end in each run: the end word must say so
    and must not call the frame good."""
    r = Rig(mb.Server(baud=115200, fault=fault))
    resp = r.exchange(READ3)
    assert not r.dev.errors, r.dev.errors
    assert not resp.good and resp.why == why, (resp.why, hex(resp.status))
    assert resp.status & 0x7C == flags, hex(resp.status)
    if fault == "lrc":
        assert resp.sum != 0
    if fault == "odd":
        assert resp.half
    if fault == "silent":
        assert resp.data == b""


def test_good_reply_is_called_good_by_the_same_checks():
    r = Rig(mb.Server(baud=115200))
    resp = r.exchange(READ3)
    assert resp.good and resp.why == 0 and resp.sum == 0 and not resp.half


@pytest.mark.parametrize("fault", ["restart", "restart_after_cr", "noise_first"])
def test_colon_restarts_the_frame(fault):
    """2.5.2.1: a ':' always starts a frame anew; characters before the first ':' are not a frame."""
    r = Rig(mb.Server(baud=115200, fault=fault))
    resp = r.exchange(READ3)
    want = r.dev.replies[0]
    assert resp.good and resp.body == want, (resp.data.hex(), hex(resp.status))
    assert resp.restarted == (fault != "noise_first")


@pytest.mark.parametrize("err", [-0.02, 0.02])
def test_receiver_takes_a_sender_2_percent_off(err):
    """3.2: a receiver accepts 2 %. 27 bytes, so 56 characters each resynchronised on its start bit."""
    r = Rig(mb.Server(baud=115200, rate_error=err))
    resp = r.exchange(bytes([0x11, 3, 0, 0, 0, 12]))
    assert resp.good and len(resp.body) == 27, (resp.why, hex(resp.status))


def test_receiver_margin_beyond_the_specification():
    """Not required: where this receiver stops. 4 % off still reads; 7 % does not."""
    r = Rig(mb.Server(baud=115200, rate_error=0.04))
    assert r.exchange(READ3).good
    r = Rig(mb.Server(baud=115200, rate_error=0.07))
    assert not r.exchange(READ3).good


def timeout_ticks(loops, to_t):
    return loops * (to_t + 4)


def test_silence_between_characters():
    """The inter-character timeout, with short settings: a gap just inside it
    is accepted, one just beyond it ends the frame with 'silence'."""
    tick_ns = (2 + 44 / 256) * CLK_NS
    assert host.clkdiv_for(F_CLK, TB * 115200) == (2 << 8) | 44
    limit = timeout_ticks(SHORT["ICT_N"], SHORT["TO_T"]) * tick_ns
    bit = 1e9 / 115200
    r = Rig(mb.Server(baud=115200, gap_at=6, gap_ns=limit - bit))
    assert r.exchange(READ3).good
    dev = mb.Server(baud=115200, gap_at=6, gap_ns=limit + bit)
    r = Rig(dev)
    resp = r.exchange(READ3)
    assert resp.why == 2 and not resp.good
    assert resp.data == dev.replies[0][:3]                 # ':' and 6 characters arrived
    # when the end word appeared: the timeout, counted from the middle of the last stop bit
    stop_mid = dev.wave_start + 7 * 10 * bit - bit / 2
    waited = r.word_times[-1] - stop_mid
    assert abs(waited - limit) < 60 * tick_ns, (waited - limit) / tick_ns


def test_no_response_timeout_length():
    dev = mb.Server(baud=115200, fault="silent")
    r = Rig(dev)
    resp = r.exchange(READ3)
    assert resp.why == 1
    tick_ns = (2 + 44 / 256) * CLK_NS
    waited = r.word_times[-1] - dev.de_edges[1][0]
    assert abs(waited - timeout_ticks(SHORT["RT_N"], SHORT["TO_T"]) * tick_ns) < 30 * tick_ns


def test_default_timeouts_are_one_second_by_count():
    """Arithmetic on the header's defaults, not a run: at 19200 baud a tick is
    1 / 3 686 400 s, a loop 61440 ticks, 61 loops 1.0167 s."""
    ticks_per_s = TB * 19200
    assert ticks_per_s == 3_686_400
    t = timeout_ticks(DEFAULT["ICT_N"], DEFAULT["TO_T"]) / ticks_per_s
    assert 1.0 + 0.5 / 19200 < t < 1.02
    program(**DEFAULT)                                     # and the defaults assemble


def test_fifo_overflow_is_reported_not_hidden():
    """A host that does not read: 27 bytes are 14 words, the FIFO holds 8."""
    r = Rig(mb.Server(baud=115200), drain=False)
    todo = mb.request_words(bytes([0x11, 3, 0, 0, 0, 12]))
    for w in todo:
        r.mh.push(0, w)
    r.run_ns(120 * 10e9 / 115200)
    assert len(r.mh.chip.cores[0].rxf) == 8                  # full, and the end word is waiting behind it
    words = []
    for _ in range(2000):
        words += r.mh.pop_all(0)
        r.step()
    end = words[-1]
    assert len(words) == 9 and not any(w & mb.ST_END for w in words[:8])
    assert end & mb.ST_END and end & mb.ST_LOST, hex(end)      # the wire was good; the flag tells the loss
    got = b"".join(((w >> 16) & 0xFFFF).to_bytes(2, "big") for w in words[:8])
    assert got == r.dev.replies[0][:16]                       # what did arrive is the reply's first 16 bytes


def test_far_end_has_teeth():
    """The same firmware with its divider 3 % slow: the far end still decodes
    the request, and objects to it (an edge more than 1 % off the grid)."""
    r = Rig(div_scale=1.03)
    r.exchange(READ3)
    assert any("1 % off the bit grid" in e for e in r.dev.errors), r.dev.errors
    assert r.dev.seen["rate_error"] > 0.025


def test_program_size():
    p = program()
    assert len(p.words) <= 256
    assert len(p.words) == 164, len(p.words)
