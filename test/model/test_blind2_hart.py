"""HART firmware on the cycle model against a pins-only field device
(hart_device.py). docs/blind2/hart.md.

Three programs: hart_master (the frame layer and the 1200 bit/s characters,
one core), hart_fsk_tx and hart_fsk_rx (a Bell 202 modulator and demodulator
on the two other cores). Two set-ups:
  * "modem": hart_master alone, the far end behind the digital side of a
    modem IC (TXD, RTS, RXD, CD).
  * "fsk": all three cores, the far end on the FSK line: it reads the chip's
    square wave by its half-cycle lengths and answers with a comparator's
    two-level output.
The chip clock is 48 MHz. A HART bit is 40000 clocks, a short transaction 12
million: too long to simulate often. Except where a test says "true speed",
every CLKDIV is divided by the same factor and the far end runs faster by that
factor (625 for the modem set-up: 64 clocks per bit; 39.0625 for the FSK
set-up: 1024 clocks per bit). The programs count ticks, so their waveforms in
ticks are the same; only the input synchroniser's two clocks are a larger
part of a tick. Times printed are scaled back to real HART time."""
import pathlib
import random
import sys

import pytest

from pe import asm, host, isa, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import hart_device as hd

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
F_CLK = 48e6
CLK_NS = 1e9 / F_CLK
K_MODEM, K_FSK = 625.0, 39.0625


def src(name):
    return (FW / f"{name}.pasm").read_text()


def div(clkdiv, k):
    v = clkdiv / k
    assert v >= 1 and (v * 256) == int(v * 256), v     # an exact divider at this scale
    return int(v * 256)


class Rig:
    """mode "modem": TXD uo0, RTS uo1, RXD ui0, CD ui1. mode "fsk": the FSK
    output on uo0 (core 1), the comparator on ui0 (core 2), and TXD, RTS, RXD,
    CD on virtual pins V2, V3, V0, V1."""

    def __init__(self, mode="modem", k=None, respond=None, hunt=40, **dkw):
        self.mode = mode
        self.k = k = k or (K_MODEM if mode == "modem" else K_FSK)
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        pins = dict(txd=8, rts=9, rxd=16, cd=17) if mode == "modem" else dict(txd=26, rts=27, rxd=24, cd=25)
        self.pins = pins
        prog = asm.assemble(src("hart_master"), hd.defines(done=0, hunt=hunt, **pins))
        mh.apply(host.load_program(0, prog, clkdiv=div(hd.CLKDIV_UART, k), profile=PKG3))
        mh.write(sim.core_reg(0, sim.C_CRCCTRL), hd.CRCCTRL)
        if mode == "fsk":
            tx = asm.assemble(src("hart_fsk_tx"), {"TXD": 26, "RTS": 27, "FSK": 8})
            rx = asm.assemble(src("hart_fsk_rx"), {"FSKIN": 16, "RXDO": 24, "CDO": 25})
            mh.apply(host.load_program(1, tx, clkdiv=div(hd.CLKDIV_FSK, k), profile=PKG3))
            mh.apply(host.load_program(2, rx, clkdiv=div(hd.CLKDIV_FSK, k), profile=PKG3))
            mh.apply(host.pin_owner_writes({8: 1, 24: 2, 25: 2}, profile=PKG3))
            mh.write(sim.A_POUT, (1 << 26) | (1 << 24))       # TXD and RXD idle high
        else:
            mh.write(sim.A_POUT, 1 << 8)
            mh.ui = 1
        self.dev = hd.HartDevice(respond=respond, mode=mode, speed=k, **dkw)
        self.core = mh.chip.cores[0]
        mh.start(7 if mode == "fsk" else 1)
        self.rx = []
        self.force_cd = False       # modem set-up: somebody else's carrier
        self.t_done = self.t_rts_fall = None
        self.rts = 0
        self.rxd_log = [(0.0, 1)]   # fsk set-up: the demodulator's output, for delay measurements

    def t(self):
        return self.mh.chip.cycle * CLK_NS

    def step(self):
        m, t, d = self.mh, self.t(), self.dev
        uo, _, _ = m.chip.outputs()
        edge = t + CLK_NS - 0.001                    # the far end at this cycle's closing edge
        if self.mode == "modem":
            rts = (uo >> 1) & 1
            d.feed(t, uo & 1, rts)
            m.ui = d.rxd(edge) | ((d.cd(edge) | int(self.force_cd)) << 1)
        else:
            rts = (m.chip.pin_out >> 27) & 1
            d.feed(t, uo & 1)
            m.ui = d.fsk(edge)
            lv = (m.chip.pin_out >> 24) & 1
            if lv != self.rxd_log[-1][1]:
                self.rxd_log.append((t, lv))
        if self.rts and not rts:
            self.t_rts_fall = t
        self.rts = rts
        m.step()

    def cycle(self, frame, preambles=5, expect=True, limit=None):
        """One transaction: (status word, the response from its delimiter on)."""
        self.core.txf.extend(hd.request_words(frame, preambles, expect))
        for _ in range(limit or int(1200 * self.dev.tbit / CLK_NS)):
            self.step()
            self.rx += self.core.rxf
            self.core.rxf.clear()
            if self.mh.chip.flags & 1:
                self.t_done = self.t()
                self.mh.chip.flags = 0               # the host's FLAGS_CLR
                out, self.rx = hd.response(self.rx), []
                return out
        raise AssertionError("the transaction did not end")

    def real_us(self, ns):
        return ns * self.k / 1e3


def echo(p):
    """Response data: two status bytes, then the request's data reversed."""
    return bytes([0x00, 0x40]) + p["data"][::-1]


def answer(req, data):
    p = hd.parse(req)
    return hd.frame((p["delim"] & 0x80) | hd.ACK, p["addr"], p["cmd"], data)


def test_fit_and_v02_words_only():
    sizes = {}
    for name, defs in (("hart_master", hd.defines(8, 9, 16, 17)), ("hart_fsk_tx", {"TXD": 26, "RTS": 27, "FSK": 8}),
                       ("hart_fsk_rx", {"FSKIN": 16, "RXDO": 24, "CDO": 25})):
        p = asm.assemble(src(name), defs)
        sizes[name] = len(p.words)
        assert not {isa.v03_feature(w) for w in p.words} - {None}
    assert sizes == {"hart_master": 172, "hart_fsk_tx": 13, "hart_fsk_rx": 24}, sizes


# ------------------------------------------------------------------ the frame layer, behind a modem IC

def test_command_0_and_what_the_device_saw():
    """A short-frame command 0 and its 12-byte answer. The device decoded the
    request by its own bit clock: five preambles, the frame with the check
    byte the firmware computed, characters back to back, RTS around them."""
    ident = bytes([0x00, 0x00, 254, 0x26, 0x04, 5, 5, 1, 1, 0, 0x12, 0x34, 0x56])
    r = Rig(respond=lambda p: bytes([0, 0]) + ident[2:])
    req = hd.request(0, 0)
    st, data = r.cycle(req)
    assert (st, data) == (len(answer(req, ident)), answer(req, ident)), (hex(st), data.hex())
    d = r.dev
    assert [(q[1], q[3]) for q in d.requests] == [(req, 5)] and isinstance(d.requests[0][2], dict)
    assert not d.errors, d.errors
    print(f"\nHART request: carrier on {d.lead[0]:.2f} bits before the first start bit, off {d.tail[0]:+.3f} bits "
          f"after the last stop bit; largest idle between characters {d.max_gap:.3f} bits; edges off the bit grid "
          f"{d.skew * r.k / 1e3:.3f} us")
    assert 1.0 <= d.lead[0] < 1.2 and abs(d.tail[0]) < 0.01 and d.max_gap < 0.12 and d.skew < 1.0


def test_lengths_long_address_and_preamble_counts():
    """Byte counts 0 to 25 both ways (every packing remainder), a long-frame
    address, 20 preambles each way."""
    r = Rig(respond=echo)
    rng = random.Random(7)
    for n in (0, 1, 2, 3, 4, 5, 6, 7, 13, 25):
        data = bytes(rng.randrange(256) for _ in range(n))
        req = hd.request(0, 33, data)
        st, got = r.cycle(req)
        assert (st, got) == (len(answer(req, echo(hd.parse(req)))), answer(req, echo(hd.parse(req)))), n
    long_req = hd.request(0, 1, b"\xaa", long_addr=bytes([0x26, 0x04, 0x12, 0x34, 0x56]))
    assert long_req[0] == 0x82 and len(long_req) == 10
    st, got = r.cycle(long_req)
    assert got == answer(long_req, bytes([0, 0x40, 0xAA])) and st == len(got)
    r.dev.preambles = 20
    st, got = r.cycle(hd.request(0, 2), preambles=20)
    assert st == 7 and r.dev.requests[-1][3] == 20
    assert not r.dev.errors, r.dev.errors


def test_every_byte_value_both_ways():
    r = Rig(respond=echo)
    for base in range(0, 256, 32):
        data = bytes(range(base, base + 32))
        req = hd.request(0, 9, data)
        st, got = r.cycle(req)
        # 0xFF as data is not taken for a preamble: the message has started
        assert hd.parse(got)["data"] == bytes([0, 0x40]) + data[::-1] and st == len(got)
    assert not r.dev.errors, r.dev.errors


@pytest.mark.parametrize("fault,flag,nchars", [
    ("check", hd.ST_CHECK, 10), (("parity", 1), hd.ST_PARITY, 10), (("parity", 6), hd.ST_PARITY, 10),
    (("parity", 0), hd.ST_CUT, 0), (("stop", 4), hd.ST_FRAMING, None), (("gap", 3, 1.2), hd.ST_CUT, 3),
    (("cut", 6), hd.ST_CUT, 6), ("no_som", hd.ST_CUT, 0), ("silent", hd.ST_NO_CARRIER, 0)])
def test_faults_in_the_answer_are_reported(fault, flag, nchars):
    """Each fault the device can put in its answer is reported; the
    transaction after it is clean. A delimiter with a parity error is not a
    start of message, so that answer is reported as a carrier with no message
    (cut, 0 characters), like one with a single preamble byte. After a low
    stop bit the following characters are read out of step, so other bits may
    be set beside the framing error."""
    r = Rig(respond=echo)
    req = hd.request(0, 3, b"\x11\x22\x33")
    r.dev.fault = fault
    st, _ = r.cycle(req)
    assert st & flag, (fault, hex(st))
    if nchars is not None:
        assert st == flag | nchars, (fault, hex(st))
    st, got = r.cycle(req)
    assert (st, got) == (10, answer(req, bytes([0, 0x40, 0x33, 0x22, 0x11])))
    assert not r.dev.errors, r.dev.errors


def test_slave_time_out_is_28_character_times():
    r = Rig(respond=echo)
    r.dev.fault = "silent"
    st, _ = r.cycle(hd.request(0, 0))
    waited = (r.t_done - r.t_rts_fall) / r.dev.tchar
    print(f"\nno carrier: status {waited:.2f} character times after RTS fell (STO 28: 256.7 ms)")
    assert st == hd.ST_NO_CARRIER and 28 <= waited < 28.2


def test_a_gap_under_a_character_time_is_accepted():
    """The rule read: a gap between two characters must be under one character
    time. 0.9 passes, 1.2 is reported (previous test)."""
    r = Rig(respond=echo)
    r.dev.fault = ("gap", 4, 0.9)
    req = hd.request(0, 3, b"\x01\x02")
    st, got = r.cycle(req)
    assert st == len(got) == 9 and got == answer(req, bytes([0, 0x40, 2, 1]))


def test_no_start_of_message_in_hunt_characters():
    """One 0xFF only, then 30 characters with no pair of 0xFF: after HUNT (8
    here) characters the firmware gives up and says so."""
    r = Rig(respond=lambda p: bytes(range(30)), hunt=8)
    r.dev.fault = "no_som"
    st, _ = r.cycle(hd.request(0, 0))
    assert st == hd.ST_NO_SOM


def test_busy_line_nothing_is_sent():
    """Somebody else's carrier for longer than STO: the request is dropped
    whole (its words too), the status says busy, the next one goes out."""
    r = Rig(respond=echo)
    r.force_cd = True
    st, got = r.cycle(hd.request(0, 3, bytes(range(9))))
    assert (st, got) == (hd.ST_BUSY, b"") and not r.dev.requests
    r.force_cd = False
    req = hd.request(0, 3, b"\x05")
    assert r.cycle(req) == (8, answer(req, bytes([0, 0x40, 5])))
    assert not r.dev.errors, r.dev.errors


def test_no_response_expected():
    r = Rig(respond=echo)
    req = hd.request(0, 6, b"\x00")
    assert r.cycle(req, expect=False) == (0, b"")
    assert r.dev.requests[-1][1] == req


@pytest.mark.parametrize("scale", [0.98, 0.99, 1.01, 1.02])
def test_device_bit_clock_off(scale):
    """The device's bit clock 1 % and 2 % off over a 40-character answer: each
    character is re-synchronised on its start bit. (HART's own tolerance was
    not in what was read.)"""
    r = Rig(respond=echo, bit_scale=scale)
    req = hd.request(0, 3, bytes(range(30)))
    st, got = r.cycle(req)
    assert st == len(got) == 37 and hd.parse(got)["data"][2:] == bytes(range(30))[::-1], hex(st)


def test_true_speed_character_timing():
    """True speed: CLKDIV 625 at 48 MHz. One preamble character on TXD: the
    start bit is 833.333 us, and the next preamble character starts 11 bits
    and 3 ticks after it (frame bytes: 7 ticks, 0.11 bit of extra stop)."""
    r = Rig(k=1.0)
    r.core.txf.extend(hd.request_words(hd.request(0, 0), preambles=5))
    edges, last = [], 1
    while len(edges) < 3:
        t = r.t()
        tx = r.mh.chip.outputs()[0] & 1
        if tx != last:
            edges.append(t)
            last = tx
        r.mh.step()
    bit, char = edges[1] - edges[0], edges[2] - edges[0]
    print(f"\ntrue speed: start bit {bit / 1e3:.3f} us (833.333), character to character {char / 1e3:.2f} us "
          f"(11 bits = 9166.67)")
    assert abs(bit - 1e9 / 1200) < 1.0
    assert abs(char - (11 + 3 / 64) * 1e9 / 1200) < 1.0


# ------------------------------------------------------------------ the FSK cores

def test_fsk_transaction_through_both_cores():
    """All three cores, the device on the FSK line. The device reads the
    chip's square wave by half-cycle lengths: the two tones' mean frequencies,
    phase continuity (no half cycle shorter than a 2200 Hz one or longer than
    a 1200 Hz one by more than a modulator step), the bit edges it implies;
    and the chip reads the device's answer through its own demodulator."""
    r = Rig("fsk", respond=echo, phase=0.3)
    req = hd.request(0, 3, b"\x12\x34\x56")
    st, got = r.cycle(req)
    assert (st, got) == (10, answer(req, bytes([0, 0x40, 0x56, 0x34, 0x12]))), (hex(st), got.hex())
    d, tr = r.dev, r.dev.tones
    assert [(q[1], q[3]) for q in d.requests] == [(req, 5)] and not d.errors, d.errors
    fm, fs = tr.freq(1) / r.k, tr.freq(0) / r.k
    lo, hi = min(h[1] for h in tr.halves), max(h[1] for h in tr.halves)
    step = 1e9 / 204800 / r.k
    print(f"\nFSK out: mark {fm:.2f} Hz, space {fs:.2f} Hz over {len(tr.pure[1])} and {len(tr.pure[0])} half cycles; "
          f"half cycles {r.real_us(lo):.1f} to {r.real_us(hi):.1f} us (227.3 to 416.7 and a 4.9 us step); bit edges "
          f"off the device's grid by at most {r.real_us(d.skew):.1f} us; carrier on {d.lead[0]:.2f} bits before the "
          f"first start bit")
    assert abs(fm - 1200) < 12 and abs(fs - 2200) < 22              # 1 %
    assert lo > d.hs - 1.01 * step and hi < d.hm + 1.01 * step       # phase continuous
    assert r.real_us(d.skew) < 40                                    # under 5 % of a bit


@pytest.mark.parametrize("phase,tone,bit", [(0.55, 0.99, 1.01), (0.8, 1.01, 0.99)])
def test_fsk_answer_at_other_phases_and_one_percent_off(phase, tone, bit):
    """The device's tone phase at carrier-on, its tones 1 % off and its bit
    clock 1 % off the other way: the answer is still read."""
    r = Rig("fsk", respond=echo, phase=phase, tone_scale=tone, bit_scale=bit)
    req = hd.request(0, 1, b"\xa5\x00\xff")
    st, got = r.cycle(req)
    assert (st, got) == (10, answer(req, bytes([0, 0x40, 0xFF, 0x00, 0xA5]))), (hex(st), got.hex())
    assert not r.dev.errors, r.dev.errors


def demod_rig(k=K_FSK):
    """hart_fsk_rx alone on core 2: the comparator on ui0, RXDO and CDO on V0, V1."""
    mh = ModelHost(ncores=3, nbanks=3)
    rx = asm.assemble(src("hart_fsk_rx"), {"FSKIN": 16, "RXDO": 24, "CDO": 25})
    mh.apply(host.load_program(2, rx, clkdiv=div(hd.CLKDIV_FSK, k), profile=PKG3))
    mh.apply(host.pin_owner_writes({24: 2, 25: 2}, profile=PKG3))
    mh.write(sim.A_POUT, 1 << 24)
    mh.start(4)
    return mh


def test_demodulator_delay_spread():
    """hart_fsk_rx alone against 400 random bits of ideal FSK: the delay from
    each bit edge on the line to the edge on RXDO. The header's arithmetic
    says 116 to 396 us; the UART needs every edge to settle before mid-bit.
    The sender's bit clock is 0.37 % slow, so that bit edges fall at every
    phase of the tones (at the exact rate a 1200 Hz cycle is one bit and only
    six phases occur)."""
    k = K_FSK
    mh = demod_rig(k)
    tbit, hm, hs = 1.0037e9 / (1200 * k), 1e9 / (2400 * k), 1e9 / (4400 * k)
    rng = random.Random(202)
    bits = [1, 1, 1, 1]
    while len(bits) < 404:
        bits.append(rng.randrange(2))
    t0 = 10 * tbit
    levels, lv = [(t0 - 1, 1)], 1
    for i, b in enumerate(bits):
        if b != lv:
            levels.append((t0 + i * tbit, b))
            lv = b
    t_off = t0 + len(bits) * tbit
    edges = hd.fsk_edges(levels, t0, t_off, hm, hs, phase=0.37)
    out, cd = [(0.0, 1)], [(0.0, 0)]
    import bisect
    for _ in range(int((t_off + 4 * tbit) / CLK_NS)):
        t = mh.chip.cycle * CLK_NS
        for log, pin in ((out, 24), (cd, 25)):
            v = (mh.chip.pin_out >> pin) & 1
            if v != log[-1][1]:
                log.append((t, v))
        e = t + CLK_NS - 0.001
        mh.ui = (1 - (bisect.bisect_right(edges, e) & 1)) if t0 <= e < t_off else 0
        mh.step()
    want = levels[1:]
    got = [x for x in out[1:] if x[0] < t_off]
    assert [lv for _, lv in got] == [lv for _, lv in want], (len(got), len(want))
    delays = [(g[0] - w[0]) * k / 1e3 for g, w in zip(got, want)]
    to_space = [d for d, w in zip(delays, want) if w[1] == 0]
    to_mark = [d for d, w in zip(delays, want) if w[1] == 1]
    print(f"\ndemodulator delay over {len(delays)} bit edges: to space {min(to_space):.0f}..{max(to_space):.0f} us, "
          f"to mark {min(to_mark):.0f}..{max(to_mark):.0f} us (arithmetic: about 116..400); spread "
          f"{max(delays) - min(delays):.0f} us = {(max(delays) - min(delays)) / 833.33:.2f} bit")
    assert 100 < min(delays) and max(delays) < 416                   # every edge settled before mid-bit
    assert max(delays) - min(delays) < 300
    # carrier detect: up after 6 half cycles in band, down within 480 us of the carrier's end
    assert [v for _, v in cd] == [0, 1, 0]
    up, down = (cd[1][0] - t0) * k / 1e3, (cd[2][0] - t_off) * k / 1e3
    print(f"carrier detect: up {up:.0f} us after the carrier starts, down {down:.0f} us after it stops")
    assert 2000 < up < 3200 and 0 <= down < 520


def test_true_speed_tones_and_loopback():
    """True speed, CLKDIV 39 + 16/256 at 48 MHz, modulator and demodulator
    only: TXD and RTS driven from pads, the FSK pad wired to the comparator
    input. 6 ms of mark, 6 of space, then bits: the tones' frequencies and
    the modulator's step, and RXDO following TXD."""
    mh = ModelHost(ncores=3, nbanks=3)
    tx = asm.assemble(src("hart_fsk_tx"), {"TXD": 17, "RTS": 18, "FSK": 8})
    rx = asm.assemble(src("hart_fsk_rx"), {"FSKIN": 16, "RXDO": 24, "CDO": 25})
    mh.apply(host.load_program(1, tx, clkdiv=div(hd.CLKDIV_FSK, 1), profile=PKG3))
    mh.apply(host.load_program(2, rx, clkdiv=div(hd.CLKDIV_FSK, 1), profile=PKG3))
    mh.apply(host.pin_owner_writes({8: 1, 24: 2, 25: 2}, profile=PKG3))
    mh.write(sim.A_POUT, 1 << 24)
    mh.start(6)
    tbit = 1e9 / 1200
    plan = [(0.0, 1), (6e6, 0), (12e6, 1), (12e6 + tbit, 0), (12e6 + 2 * tbit, 1), (12e6 + 4 * tbit, 0)]
    t_end = 12e6 + 5 * tbit
    fsk, rxd, last = [], [(0.0, 1)], 0
    import bisect
    for _ in range(int(t_end / CLK_NS)):
        t = mh.chip.cycle * CLK_NS
        pad = mh.chip.outputs()[0] & 1
        if pad != last:
            fsk.append(t)
            last = pad
        v = (mh.chip.pin_out >> 24) & 1
        if v != rxd[-1][1]:
            rxd.append((t, v))
        txd = plan[bisect.bisect_right(plan, (t, 2)) - 1][1]
        mh.ui = pad | (txd << 1) | (1 << 2)          # the loop-back, TXD, RTS high
        mh.step()
    halves = [(a, b - a) for a, b in zip(fsk, fsk[1:])]
    mark = [l for a, l in halves if 0.5e6 < a and a + l < 6e6]
    space = [l for a, l in halves if 6.5e6 < a and a + l < 12e6]
    fm, fs = 1e9 / (2 * sum(mark) / len(mark)), 1e9 / (2 * sum(space) / len(space))
    step = 1e9 / 204800
    print(f"\ntrue speed: mark {fm:.2f} Hz over {len(mark)} half cycles ({min(mark) / 1e3:.2f}..{max(mark) / 1e3:.2f} us), "
          f"space {fs:.2f} Hz over {len(space)} ({min(space) / 1e3:.2f}..{max(space) / 1e3:.2f} us); "
          f"step {step / 1e3:.2f} us")
    assert abs(fm - 1200) < 6 and abs(fs - 2200) < 11                # 0.5 % over 5.5 ms
    assert max(abs(l - 1e9 / 2400) for l in mark) < 1.01 * step and max(abs(l - 1e9 / 4400) for l in space) < 1.01 * step
    assert min(l for _, l in halves) > 1e9 / 4400 - 1.01 * step and max(l for _, l in halves) < 1e9 / 2400 + 1.01 * step
    # the demodulator follows TXD: the same levels, each 100 to 416 us late
    assert [v for _, v in rxd[1:]] == [v for _, v in plan[1:]], rxd
    delays = [(g[0] - w[0]) / 1e3 for g, w in zip(rxd[1:], plan[1:])]
    print(f"loop-back: RXDO follows TXD by {min(delays):.0f}..{max(delays):.0f} us")
    assert all(100 < d < 416 for d in delays), delays
