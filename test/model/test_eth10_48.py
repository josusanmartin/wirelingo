"""10BASE-T in firmware at the 48 MHz clock (docs/eth10-48.md), on the model.

Transmit (firmware/eth10_48_tx.pasm, eth10_48_tx_fcs.pasm): the TD pads are
sampled every clock and compared with the schedule clock by clock, and the
same bursts go through pe.ethsim's receiver, which knows nothing of the
chip (edge to edge, with its own tolerance) and through an independent FCS.

Receive (firmware/eth10_48_rx.pasm, no line unit, on core 1): an external
sender in continuous time, as test_eth10's: random phase, a frequency
offset, edge jitter (uniform, or every edge at the extreme); 64 to 1518
bytes, a bad FCS, back-to-back frames, link pulses, noise. The margins the
page quotes are measured here (test_rx_jitter_margin), including the figure
it does NOT meet: 802.3's +-13.5 ns.

Loopback: eth10_48_tx_fcs on core 2 to eth10_48_rx on core 1 over virtual
pins, with core 0 and the line unit left alone.

Everything runs the 3-core build's geometry at one clock, 48 MHz.
"""
import pathlib
import random
import struct
import zlib

import pytest

from pe import asm, eth, eth48, ethsim, host, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
F_GO = 7                  # clear of usb_enum's flags 0..5 (test_eth10_48_usb)
TD, RX = 8, 16            # uo0/uo1 and ui0
VTD = 24                  # v0/v1 for the loopback
SPI_WORD_CLOCKS = 64      # the host gives at most one FIFO word per 64 clocks


def frame(nbytes, seed=1):
    """A frame of nbytes (DA .. FCS) with a random payload and a good FCS."""
    rng = random.Random(seed)
    body = bytes.fromhex("ffffffffffff020000c0ffee88b5") + bytes(rng.randrange(256) for _ in range(nbytes - 18))
    return body + struct.pack("<I", zlib.crc32(body))


def words(b):
    b = b + bytes(-len(b) % 4)
    return [int.from_bytes(b[i:i + 4], "little") for i in range(0, len(b), 4)]


def line_edges(bits, t, jitter=0.0, ppm=0.0, rng=None, extreme=False, tp_idl=ethsim.TP_IDL_NS):
    """pe.ethsim.line_edges with test_eth10's second jitter shape: every edge at
    +jitter or -jitter (`extreme`), else uniform in between."""
    half = 50.0 * (1 + ppm * 1e-6)
    out, prev = [], 0
    for b in bits:
        for lv in (1 - b, b):
            if lv != prev:
                j = 0.0
                if jitter:
                    j = (jitter if rng.random() < 0.5 else -jitter) if extreme else rng.uniform(-jitter, jitter)
                out.append((t + j, lv))
                prev = lv
            t += half
    if not prev:
        out.append((t, 1))
    out.append((t + tp_idl, 0))
    return out


class Rig:
    """The 3-core chip at 48 MHz with pe.ethsim's wire on ui0 and uo0/uo1, the
    TD state of every clock in `trace`, and an ideal host that drains the
    receive core's FIFO every clock and feeds a transmit core at SPI speed."""

    def __init__(self):
        self.mh = mh = ModelHost(ncores=3, nbanks=3)
        self.wire = ethsim.Wire(mh, eth48.CLOCK_HZ)
        self.trace = []
        step = mh.chip.step

        def traced(*a, **kw):
            step(*a, **kw)
            self.trace.append(mh.chip.outputs()[0] & 3)
        mh.chip.step = traced
        self.owners, self.rx_core, self.fifo = {}, None, []

    def load(self, core, name, defines, **pins):
        prog = asm.assemble((FW / f"{name}.pasm").read_text(), defines)
        self.mh.apply(host.load_program(core, prog, profile=PKG3, **pins))
        return prog

    def tx(self, core, fcs=True, pin=TD):
        self.owners.update({pin: core, pin + 1: core})
        self.mh.apply(host.pin_owner_writes(self.owners, profile=PKG3))
        prog = self.load(core, "eth10_48_tx_fcs" if fcs else "eth10_48_tx", {"F_GO": F_GO}, side_pins=pin)
        if fcs:
            self.mh.apply(eth48.crc_writes(core, eth48.TX_CRC))
        self.mh.start(1 << core)
        self.tx_core, self.tx_fcs = core, fcs
        return prog

    def rx(self, core, pin=RX):
        prog = self.load(core, "eth10_48_rx", {"RX": pin}, in_pins=pin)
        self.mh.apply(eth48.crc_writes(core, eth48.RX_CRC))
        self.mh.start(1 << core)
        self.rx_core = core
        return prog

    def step(self, n=1):
        for _ in range(n):
            self.mh.step()
            if self.rx_core is not None:
                self.fifo += self.mh.pop_all(self.rx_core)

    def records(self):
        recs, self.fifo = eth48.decode_records(self.fifo), []
        return recs

    def now_ns(self):
        return self.wire.now_ns()

    # -- transmit: the host's side of eth10_48_tx / eth10_48_tx_fcs
    def send(self, raw, tail=60):
        """Queue a frame (DA .. FCS) and start it; returns the trace index at F_GO.
        eth10_48_tx gets preamble, SFD and the FCS from here, eth10_48_tx_fcs
        only DA .. payload."""
        mh, core = self.mh, self.tx_core
        data = raw[:-4] if self.tx_fcs else b"\x55" * 7 + b"\xd5" + raw
        w = words(data)
        mh.write(sim.core_reg(core, sim.C_R0), 8 * len(data) - 1)
        for x in w[:16]:
            mh.push(core, x)
        self.step(16)                                # the TXF -> RXF moves
        mh.write(sim.A_FSET, 1 << F_GO)
        start, last = len(self.trace), -SPI_WORD_CLOCKS
        for x in w[16:]:
            while mh.tx_level(core) >= 8 or mh.chip.cycle - last < SPI_WORD_CLOCKS:
                self.step()
            last = mh.chip.cycle
            mh.push(core, x)
        while mh.chip.flags >> F_GO & 1:
            self.step()
        self.step(tail)
        return start

    # -- receive: an external sender on ui0
    def drive(self, raw=None, bits=None, jitter=0.0, ppm=0.0, seed=0, extreme=False,
              gap_ns=400.0, tp_idl=ethsim.TP_IDL_NS, phase=None):
        """Put one frame on the wire `gap_ns` from now plus a phase within a
        clock (random from `seed`, or `phase` in clocks); returns its end time."""
        rng = random.Random(seed)
        w = self.wire
        ph = rng.random() if phase is None else phase
        t0 = max(w.now_ns(), w.edges[-1][0] if w.edges[w.i:] else 0.0) + gap_ns + ph * w.clk
        e = line_edges(eth48.wire_bits(raw) if bits is None else bits, t0, jitter, ppm, rng, extreme, tp_idl)
        w.edges = w.edges[w.i:] + e
        w.i = 0
        return e[-1][0]

    def receive(self, raw=None, settle_ns=3000.0, **kw):
        end = self.drive(raw, **kw) + settle_ns
        while self.now_ns() < end:
            self.step()
        return self.records()


def rx_rig(core=1):
    r = Rig()
    r.rx(core)
    r.step(20)
    return r


# ---------------------------------------------------------------- the sources


def test_sizes_and_generated_source():
    """The word counts the page quotes, and eth10_48_tx_fcs.pasm is what its
    generator prints (edit the generator, not the file)."""
    size = {n: len(asm.assemble((FW / f"eth10_48_{n}.pasm").read_text(), {"F_GO": F_GO, "RX": RX}).words)
            for n in ("tx", "tx_fcs", "rx")}
    assert size == {"tx": 66, "tx_fcs": 180, "rx": 40}
    assert (FW / "eth10_48_tx_fcs.pasm").read_text() == eth48.tx_fcs_source()


def test_crc_constants_for_complemented_bits():
    """A good frame fed complemented, from the moved preset, ends at RX_RESIDUE
    for every length; the firmware's table word and compares are those values."""
    assert (eth48.U, eth48.RX_PRESET, eth48.RX_RESIDUE) == (0x03BF0B6D, 0xFC40F492, 0xC4BBD616)
    assert eth48.RX_CRC == (0x009F1DB7, 0x04C1) and eth48.TX_CRC == (0x00AF1DB7, 0x04C1)
    for n in (64, 65, 300, 1518):
        true, comp = 0xFFFFFFFF, eth48.RX_PRESET
        for bit in eth48.wire_bits(frame(n, seed=n))[64:]:
            true, comp = eth48.crc_step(true, bit), eth48.crc_step(comp, 1 - bit)
            assert comp == true ^ eth48.U
        assert (true, comp) == (eth48.RESIDUE, eth48.RX_RESIDUE)
    text = (FW / "eth10_48_rx.pasm").read_text()
    for value in ("0xFC40F492", "0xD616", "0xC4BB", "0x009F1DB7", "0x04C1"):
        assert value in text


def test_schedule_arithmetic():
    """The numbers docs/eth10-48.md gives for the transmit schedule: 24 clocks
    per five bits, half bits of 2 or 3 clocks, every edge within 8.33 ns of
    its ideal time, and the two intervals a conformance test measures."""
    assert [eth48.half_boundary(j + 1) - eth48.half_boundary(j) for j in range(10)] == \
        [x for pair in eth48.HALF_CLOCKS for x in pair]
    assert eth48.half_boundary(10) == 24
    (early, late), at = eth48.schedule_error_ns()
    assert (round(early, 2), round(late, 2)) == (-8.33, 8.33)
    assert tuple(round(x, 2) for x in at[8.0]) == (-8.33, 12.5)
    assert tuple(round(x, 2) for x in at[8.5]) == (-16.67, 4.17)


# ---------------------------------------------------------------- transmit


def tp_idl_ns(burst):
    """High time before the line goes idle, from the last transition, in ns."""
    return burst.edges[-1][0] - burst.edges[-2][0]


def check_wire(r, start, sent):
    """The frames in `sent` are on TD since trace index `start`: each clock on
    the schedule (one frame) and each burst decoded by pe.ethsim's receiver."""
    if len(sent) == 1:
        eth48.check_tx(r.trace[start:], sent[0], eth48.TP_IDL_CLOCKS)
    got = [b for b in r.wire.bursts if not b.pulse]
    assert r.wire.frames()[-len(sent):] == sent and not r.wire.both_high
    for b, raw in zip(got[-len(sent):], sent):
        assert 250 <= tp_idl_ns(b) <= 350, tp_idl_ns(b)
        bits, _ = ethsim.manchester_decode(b.edges)
        assert bits == eth48.wire_bits(raw)


@pytest.mark.parametrize("core", [0, 2])
def test_tx_frames_on_the_schedule(core):
    """eth10_48_tx (the host supplies preamble, SFD and FCS): 64 to 68 bytes,
    so the last bit falls on each of the five phases, ending in a 0 and in a 1."""
    r = Rig()
    r.tx(core, fcs=False)
    r.step(100)
    last = set()
    for n in range(64, 69):
        for want in (0, 1):
            raw = next(f for f in (frame(n, seed=s) for s in range(1, 200)) if f[-1] >> 7 == want)
            check_wire(r, r.send(raw), [raw])
            last.add((n % 5, want))
    assert len(last) == 10


def test_tx_fcs_every_handoff():
    """eth10_48_tx_fcs: the body-to-FCS handoff at each of the five phases with
    both values of the bit on either side of it (20 cases), FCS from the engine."""
    r = Rig()
    r.tx(2)
    r.step(100)
    seen = set()
    for n in range(64, 69):
        for edge in ((0, 0), (0, 1), (1, 0), (1, 1)):
            raw = next(f for f in (frame(n, seed=s) for s in range(1, 400)) if (f[-5] >> 7, f[-4] & 1) == edge)
            check_wire(r, r.send(raw), [raw])
            seen.add((n % 5, edge))
    assert len(seen) == 20


@pytest.mark.parametrize("fcs", [False, True])
def test_tx_max_frame_streamed(fcs):
    """1518 bytes through a host that gives a word every 64 clocks (the line
    takes one every 153.6); then a short frame straight after."""
    r = Rig()
    r.tx(2, fcs=fcs)
    r.step(100)
    raw = frame(1518)
    check_wire(r, r.send(raw), [raw])
    raw2 = frame(65, seed=9)                       # a part-used last word
    check_wire(r, r.send(raw2), [raw2])


def test_tx_link_pulses():
    """Idle: a link pulse of 5 clocks (104 ns) at the start, and the next one
    16 ms after a frame's end (eth10_48_tx_fcs restarts its count in TP_IDL)."""
    r = Rig()
    r.tx(2)
    r.step(100)
    raw = frame(64)
    r.send(raw)
    end = r.wire.bursts[-1].t1
    r.step(770_000)
    pulses = r.wire.pulse_bursts()
    assert len(pulses) == 2 and len(r.wire.frames()) == 1
    for p in pulses:
        assert round((p.t1 - p.t0) / eth48.CLK_NS) == 5 and [lv for _, lv in p.edges] == [1, 0]
    ms = (pulses[1].t0 - end) * 1e-6
    assert 15.9 < ms < 16.1, ms
    print(f"link pulse {pulses[0].t1 - pulses[0].t0:.1f} ns wide; {ms:.3f} ms after the frame")


def test_tx_into_the_line_unit_receiver_on_another_clock():
    """The one receiver here that meets 802.3's +-13.5 ns, the line unit at
    50 MHz (eth10_rx_fcs, test_eth10_fcs), takes the 48 MHz transmitter's
    frames: a second chip on its own clock, +-100 and +-200 ppm from the
    sender's, at random phases. A model of a tolerant receiver, not a network
    card; the page's estimate leans on it and says so."""
    import bisect
    import test_eth10_fcs as fcs
    r = Rig()
    r.tx(2)
    r.step(100)
    sent = [frame(n, seed=n) for n in (64, 65, 66, 67, 68, 300, 1518)]
    for raw in sent:
        r.send(raw)
    bursts = [b for b in r.wire.bursts if not b.pulse]
    assert len(bursts) == len(sent)
    clk, ok, total = 20.0, 0, 0
    for i, (raw, burst) in enumerate(zip(sent, bursts)):
        for ppm in (-200, -100, 100, 200):
            mh = ModelHost()
            fcs.setup(mh, 5, RX)
            mh.start(1)
            phase = random.Random(100 * i + ppm).random() * clk
            t0 = burst.edges[0][0]
            ev = [(200.0 + phase + (t - t0) * (1 + ppm * 1e-6), int(lv > 0)) for t, lv in burst.edges]
            times = [t for t, _ in ev]

            def level(t):
                k = bisect.bisect_right(times, t) - 1
                return ev[k][1] if k >= 0 else 0
            step0 = mh.chip.step

            def step(ui_in=0, *a, step0=step0, level=level, mh=mh, **kw):
                c = mh.chip.cycle
                step0(level(c * clk), *a, ui_mid=level((c - 0.5) * clk), **kw)
            mh.chip.step = step
            got = []
            while mh.chip.cycle * clk < times[-1] + 2000:
                mh.step()
                got += mh.pop_all(0)
            ok += [(x[0], x[1]) for x in fcs.records(got)] == [(raw, True)]
            total += 1
    print(f"eth10_48_tx_fcs into the line unit receiver at 50 MHz on another clock: {ok}/{total} frames")
    assert (ok, total) == (28, 28)


# ---------------------------------------------------------------- receive


@pytest.mark.parametrize("core", [0, 1, 2])
def test_rx_any_core_min_to_max(core):
    """64, 65, 66, 67 and 1518 bytes from an external sender, random phase,
    +-100 ppm, no jitter: one record each, FCS good, on any core."""
    r = rx_rig(core)
    for i, n in enumerate((64, 65, 66, 67, 1518)):
        raw = frame(n, seed=n)
        assert r.receive(raw, ppm=(100, -100)[i & 1], seed=n) == [(raw, True, 8 * n)]
    assert not r.mh.chip.line.en                     # the line unit was never configured


@pytest.mark.parametrize("extreme", [False, True])
@pytest.mark.parametrize("nbytes,frames", [(64, 24), (1518, 3)])
def test_rx_with_jitter_inside_its_margin(nbytes, frames, extreme):
    """+-6 ns on every edge (uniform, or every edge at +-6 ns), +-100 ppm,
    random phase: every frame is received. 6 ns is inside what the firmware's
    timing guarantees (+-6.25 ns when both edges of a pair are at opposite
    extremes: 12.5 ns edge to edge)."""
    r = rx_rig()
    for s in range(frames):
        raw = frame(nbytes, seed=s)
        got = r.receive(raw, jitter=6.0, ppm=(100, -100)[s & 1], seed=100 + s, extreme=extreme)
        assert got == [(raw, True, 8 * nbytes)], s


def passes(r, nbytes, jitter, extreme, frames, ppm=100, seed0=1000):
    ok = 0
    for s in range(frames):
        raw = frame(nbytes, seed=s)
        ok += r.receive(raw, jitter=jitter, ppm=(ppm, -ppm)[s & 1], seed=seed0 + s, extreme=extreme) == [(raw, True, 8 * nbytes)]
    return ok


def test_rx_jitter_margin():
    """The sweep behind the page's table (model): 30 64-byte frames, +-100 ppm,
    edge jitter of +-J, fixed seeds, so the counts are exact. Every frame
    passes up to 6.5 ns, most at 8, and at 802.3's 13.5 ns none does: this
    receiver does NOT meet the standard's jitter tolerance, and the test
    holds the page to that. With every edge at +-J the cliff is at 6.25 ns,
    where two neighbouring edges are 12.5 ns closer or further apart."""
    r = rx_rig()
    n = 30
    got = {j: passes(r, 64, j, False, n) for j in (4.0, 6.0, 6.5, 7.0, 8.0, 10.0, 13.5)}
    print("64 bytes, uniform +-J ns: " + ", ".join(f"{j:g}: {k}/{n}" for j, k in got.items()))
    assert got == {4.0: 30, 6.0: 30, 6.5: 30, 7.0: 29, 8.0: 23, 10.0: 2, 13.5: 0}
    ext = {j: passes(r, 64, j, True, n) for j in (6.0, 7.0, 8.0)}
    print("64 bytes, every edge at +-J ns: " + ", ".join(f"{j:g}: {k}/{n}" for j, k in ext.items()))
    assert ext == {6.0: 30, 7.0: 2, 8.0: 0}


def test_rx_long_frames_lose_lock_sooner_with_jitter():
    """1518 bytes have 24 times the edges of 64: at +-7 ns, where 64-byte frames
    nearly always pass, a maximum frame does not."""
    r = rx_rig()
    got = {j: passes(r, 1518, j, False, 4) for j in (6.0, 7.0, 8.0)}
    print("1518 bytes, uniform +-J ns: " + ", ".join(f"{j:g}: {k}/4" for j, k in got.items()))
    assert got == {6.0: 4, 7.0: 0, 8.0: 0}


@pytest.mark.parametrize("ppm", [-10000, -1000, 1000, 10000])
def test_rx_frequency_offset_does_not_accumulate(ppm):
    """The sample point is re-timed on every bit, so a maximum frame survives a
    sender 0.1 % off (10 times 802.3's +-100 ppm), and even 1 %."""
    r = rx_rig()
    raw = frame(1518, seed=7)
    assert r.receive(raw, ppm=ppm, seed=ppm) == [(raw, True, 8 * 1518)]


@pytest.mark.parametrize("flip", [0, 111, 300, 8 * 64 - 1])
def test_rx_a_flipped_bit_fails_the_fcs(flip):
    r = rx_rig()
    raw = frame(64, seed=3)
    bits = eth48.wire_bits(raw)
    bits[64 + flip] ^= 1
    recs = r.receive(bits=bits, jitter=4.0, seed=flip)
    assert len(recs) == 1 and recs[0][1:] == (False, 512) and recs[0][0] != raw
    assert r.receive(raw, seed=1) == [(raw, True, 512)]       # and the next frame is fine


def test_rx_back_to_back_link_pulses_and_noise():
    """Frames 9.6 us apart (the inter-frame gap), link pulses and a 40 ns glitch
    between them: one record per frame, nothing else."""
    r = rx_rig()
    sent = [frame(n, seed=n) for n in (64, 1518, 71, 64, 200)]
    end = 0.0
    for i, raw in enumerate(sent):
        end = r.drive(raw, gap_ns=ethsim.IFG_NS, ppm=(100, -100)[i & 1], jitter=5.0, seed=i)
    w = r.wire
    t = end + 5000
    w.pulses([t, t + 4000])                         # two link pulses, 100 ns each
    w.edges = w.edges[w.i:] + [(t + 8000.0, 1), (t + 8040.0, 0)]
    w.i = 0
    last = frame(64, seed=99)
    end = r.drive(last, gap_ns=3000.0, seed=5)
    while r.now_ns() < end + 3000:
        r.step()
    recs = r.records()
    assert [x for x in recs if x[2]] == [(raw, True, 8 * len(raw)) for raw in sent + [last]]
    # the glitch looks like the end of an SFD (a 1 after a 1): at most an empty record
    assert all(x == (b"", False, 0) for x in recs if not x[2]) and len(recs) <= len(sent) + 2


def test_rx_frame_without_tp_idl_and_truncated_frame():
    """A sender that stops without TP_IDL (the line just goes low) is received
    the same; a frame cut in the middle of a byte gives a record with a bad
    FCS and its bit count, and the receiver is ready for the next frame."""
    r = rx_rig()
    raw = frame(64, seed=11)
    assert r.receive(raw, tp_idl=0.0, seed=1) == [(raw, True, 512)]
    cut = eth48.wire_bits(raw)[:64 + 203]
    recs = r.receive(bits=cut, seed=2)
    assert len(recs) == 1 and not recs[0][1] and 200 <= recs[0][2] <= 208
    assert r.receive(raw, seed=3) == [(raw, True, 512)]


def test_rx_a_host_that_does_not_drain_loses_the_frame_not_the_receiver():
    """The bit loop has no buffer but the RX FIFO: with the host away for a
    whole frame the FIFO fills, the frame's record is bad, and the next frame
    (host back) is received."""
    r = rx_rig()
    raw = frame(200, seed=4)
    end = r.drive(raw, seed=4)
    while r.now_ns() < end + 3000:
        r.mh.step()                                  # nobody reads the FIFO
    r.step(200)
    recs = r.records()
    assert recs and all(x[:2] != (raw, True) for x in recs)
    assert r.receive(raw, seed=5) == [(raw, True, 1600)]


# ---------------------------------------------------------------- loopback, two cores


def test_loopback_core2_to_core1():
    """eth10_48_tx_fcs on core 2 to eth10_48_rx on core 1 over virtual pins v0/v1
    at one 48 MHz clock: neither FCS is computed by the host, and core 0 and
    the line unit are not used. 64, 65, 300 and 1518 bytes, back to back."""
    r = Rig()
    r.tx(2, pin=VTD)
    r.rx(1, pin=VTD)
    r.step(100)
    sent = [frame(n, seed=n) for n in (64, 65, 300, 1518, 64)]
    for raw in sent:
        r.send(raw, tail=40)
    r.step(200)
    assert r.records() == [(raw, True, 8 * len(raw)) for raw in sent]
    assert not r.mh.chip.enable & 1 and not r.mh.chip.line.en and not any(r.trace)


def schedule_edges(raw, t0, ppm):
    """eth10_48_tx's own waveform (edges on its 2/3-clock schedule) from another
    chip whose clock is `ppm` off ours."""
    clk = eth48.CLK_NS * (1 + ppm * 1e-6)
    lv = [2 - x for x in eth48.expected_levels(raw)] + [1] * eth48.TP_IDL_CLOCKS + [0]
    out, prev = [], 0
    for i, v in enumerate(lv):
        if v != prev:
            out.append((t0 + i * clk, v))
            prev = v
    return out


def test_two_chips_have_no_margin():
    """A limit, measured: the 48 MHz transmitter's half bits of 62.5 ns and bits
    of 83.3 ns sit exactly on the 48 MHz receiver's limits (a boundary edge by
    three clocks, the next mid-bit edge not before four). From a second chip
    on its own clock some frames are lost with no jitter at all. On one chip
    (test_loopback_core2_to_core1) the edges are synchronous and it is exact."""
    r = rx_rig()
    ok = total = 0
    for ppm in (-100, -30, 30, 100):
        for s in range(6):
            raw = frame(300, seed=s)
            w = r.wire
            t0 = w.now_ns() + 400 + random.Random(s * 7 + ppm).random() * w.clk
            e = schedule_edges(raw, t0, ppm)
            w.edges, w.i = w.edges[w.i:] + e, 0
            while r.now_ns() < e[-1][0] + 3000:
                r.step()
            ok += r.records() == [(raw, True, 2400)]
            total += 1
    print(f"eth10_48_tx's waveform from a chip on another clock (+-30, +-100 ppm), 300 bytes: {ok}/{total} received")
    assert 0 < ok < total
