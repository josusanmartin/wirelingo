"""A stop-and-wait far end, with no calls to the host after loading.

The request generator uses struct and zlib. The reply oracle searches the
two allowed pad values with zlib. It knows neither the PE CRC register's
orientation nor the firmware's rule for picking the pad.
"""
from math import ceil
import pathlib
import random
import sys
import zlib

import pytest

from pe import ethchecked, ethsim, sim, timing
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from test_eth10 import frame, wire_bits  # noqa: E402
from test_eth10_reply import far_frame  # noqa: E402
from test_eth_stack import sampled_decode  # noqa: E402

CLK = 20
THRESHOLD = 1000


def add_fcs(body):
    return body + zlib.crc32(body).to_bytes(4, "little")


def answer(field, dst=bytes.fromhex("0200deadbe01"), src=bytes.fromhex("02574c000002"),
           payload=b"Wirelingo"):
    prefix = dst + src + b"\x88\xb6" + field.to_bytes(2, "little") + payload.ljust(43, b"\0")
    choices = [add_fcs(prefix + bytes([pad])) for pad in (0, 0x80)]
    assert {raw[-1] >> 7 for raw in choices} == {0, 1}
    return next(raw for raw in choices if raw[-1] < 128)


def rejected():
    raw = far_frame(2048)
    bits = wire_bits(raw)
    for i, name in [(12, "preamble"), (63, "SFD"), (277, "payload"), (-1, "FCS")]:
        bad = bits.copy()
        bad[i] ^= 1
        yield name, bad
    yield "below threshold", wire_bits(far_frame(999))
    yield "other type", wire_bits(far_frame(2048, ethertype=0x88B6))
    yield "runt with valid FCS", wire_bits(far_frame(2048, size=63))
    yield "extra bit after valid FCS", bits + [0]
    yield "extra byte after valid FCS", bits + [0] * 8
    # XOR masks on the four FCS bytes that change only one residue bit.
    # A test of half the residue would accept one of these malformed frames.
    for mask, delta in [(0xDB710641, 1), (0x5B358FD3, 1 << 31)]:
        altered = raw[:-4] + (int.from_bytes(raw[-4:], "little") ^ mask).to_bytes(4, "little")
        assert zlib.crc32(altered) ^ zlib.crc32(raw) == delta
        yield f"residue XOR {delta:#x}", wire_bits(altered)


def displaced(delta):
    """Same correlated step as test_eth10_phase, on either side of the SFD."""
    bits = wire_bits(frame(46))
    return [(t + (delta if t < 6400 else -delta), v) for t, v in ethsim.line_edges(bits, 0)[:-1]] + [
        (57_900, 0)]


def split_extension(nbytes=1):
    """A valid prefix, then more data and no new FCS. Displacing just
    the first extension bit early can split the received record there.
    """
    raw = far_frame(2048) + bytes([1]) * nbytes
    assert zlib.crc32(raw) != 0x2144DF1C
    e = ethsim.line_edges(wire_bits(raw), 0)
    return [(t + (-13.5 if 57600 <= t < 57700 else 13.5), v) for t, v in e[:-1]] + [e[-1]]


def bad_trailers():
    raw = next(r for i in range(20) if (r := far_frame(2048, seed=i))[-1] < 128)
    edges = ethsim.line_edges(wire_bits(raw), 3, tp_idl_ns=500)
    yield "no TP_IDL", edges[:-2]
    yield "long TP_IDL", edges


def check_reply(burst, raw):
    bits, _ = ethsim.manchester_decode(burst.edges)
    assert bits == sampled_decode(burst) == wire_bits(raw)
    assert zlib.crc32(raw) == 0x2144DF1C
    assert burst.t1 - burst.t0 == 57_900
    assert burst.edges[-2:] == [(burst.t1 - 300, 1), (burst.t1, 0)]
    # With five clocks per bit, the two half-cells are 40 ns and 60 ns.
    ideal = [(0, -1)] + [(t, 1 if v else -1) for t, v in ethsim.line_edges(bits, 0)[:-2]]
    assert len(ideal) == len(burst.edges) - 2
    for (t, v), (tt, vv) in zip(ideal, burst.edges):
        assert v == vv and abs(tt - burst.t0 - t) == (10 if t % 100 else 0)


def check_pad_edges(sampled, pads, delayed, repeat=False):
    """Match every raw TD change in ps to its falling-clock sample in ns.

    A polarity change may pass briefly through 00 or 11 when the two
    flops have different delays. At the start of a repeat burst only,
    zero-delay simulation may expose the saved TP_IDL polarity before
    the first bit in the same delta group. No physical pulse is allowed.
    """
    i, prior, worst = 0, 0, 0
    high = []
    for t, level in sampled:
        launch = round(t * 1000) - 10_000
        settled = (0, 1, 2)[level]
        start = i
        while i < len(pads) and pads[i][0] < launch + 10_000:
            assert launch <= pads[i][0], ("unmatched TD edge", launch, pads[i])
            i += 1
        assert i - start in (1, 2), (launch, pads[start:i])
        when, value = pads[i - 1]
        assert value == settled and prior != value
        assert delayed or when == launch, (when, launch)
        if i - start == 2:
            first, mid = pads[start]
            turn = prior in (1, 2) and value == 3 - prior and mid in (0, 3)
            delta = (repeat and not delayed and start == 0 and prior == 0
                     and mid == 1 and value == 2 and when == first)
            assert turn or delta, (launch, prior, value, mid, pads[start:i])
            width = when - first
            assert 0 <= width <= (1000 if delayed else 0), (mid, first, width)
            worst = max(worst, width)
            if mid == 3:
                high.append(level)
        prior = value
    assert i == len(pads) and prior == 0, pads[i:]
    return high, worst


def test_pad_oracle():
    sampled = [(10, 1), (50, -1), (110, 0)]
    clean = [(0, 1), (40_000, 2), (100_000, 0)]
    assert check_pad_edges(sampled, clean, False) == ([], 0)
    opening = [(10, -1), (50, 0)]
    delta = [(0, 1), (0, 2), (40_000, 0)]
    assert check_pad_edges(opening, delta, False, True) == ([], 0)
    for timed, repeat in ((True, True), (False, False), (True, False)):
        with pytest.raises(AssertionError):
            check_pad_edges(opening, delta, timed, repeat)
    with pytest.raises(AssertionError):
        check_pad_edges(opening, [(0, 1), (1, 2), (40_000, 0)], False, True)
    for mid in (0, 3):
        edges = [(0, 1), (41_000, mid), (42_000, 2), (100_000, 0)]
        assert check_pad_edges(sampled, edges, True) == ([-1] if mid else [], 1000)
        with pytest.raises(AssertionError):
            check_pad_edges(sampled, edges, False)
    for wrong in (
        [(0, 3), *clean],                     # both high from idle
        [*clean[:2], (90_000, 0), *clean[2:]],  # idle too early
        [clean[0], (40_000, 3), (41_001, 2), clean[2]],  # excessive skew
        [clean[0], (50_000, 2), clean[2]],    # reached the falling clock
        [clean[0], clean[2]],                 # missing transition
        [*clean, (119_000, 1)],               # spurious activity
    ):
        with pytest.raises(AssertionError):
            check_pad_edges(sampled, wrong, True)


def run(edges, want, threshold=THRESHOLD, *, triggers=None, td_pin=ethchecked.TD_PIN, **kwargs):
    mh = ModelHost(ncores=3, nbanks=3)
    wire = ethsim.Wire(mh, 50e6, td_pin=td_pin)
    mh.apply(ethchecked.load_writes(threshold, td_pin=td_pin, **kwargs))
    expected_oe = ethchecked.TD_MASK if td_pin == ethchecked.TD_PIN else 0
    assert mh.chip.outputs()[2] == expected_oe
    assert edges[0][0] >= wire.now_ns(), "stimulus starts before the loader returns"
    wire.edges = edges
    busy = []
    for _ in range(int((edges[-1][0] + 75_000) / CLK)):
        mh.step()
        uo, _, oe = mh.chip.outputs()
        assert oe == expected_oe
        if ((uo >> 2) & 1) != len(busy) % 2:
            busy.append(wire.now_ns() - CLK)
    assert not wire.both_high and wire.open is None
    assert mh.chip.read(sim.A_LINESTAT) == 0
    assert list(mh.chip.cores[0].rxf) == [field for field, _ in want][:8]
    assert len(wire.bursts) == len(want)
    if triggers is None:
        triggers = [end for _, end in want]
    assert len(triggers) == len(want)
    assert busy == [t for first, b in zip(triggers, wire.bursts)
                    for t in (ceil(first/CLK)*CLK + 460, b.t1 - CLK + 400)]
    for b, (field, end) in zip(wire.bursts, want):
        check_reply(b, answer(field, **kwargs))
        # Wire stamps the end of the cycle in which TD changed.
        assert 0 <= b.t0 - CLK - end - 9600 < CLK
    return wire


def test_program_and_deadline():
    chk, res = timing.check_source(ethchecked.FW.read_text(), ethchecked.defines(THRESHOLD))
    assert not chk.errors
    assert all(d.status == "PASS (conditional)" for d in res)
    assert [(d.deadline.name, d.lo, d.hi) for d in res] == [("ifg", 477, 477), ("ifg_retry", 477, 477)]
    assert len(ethchecked.program(THRESHOLD).words) == 142
    for bad in [-1, 65536, 1.0]:
        with pytest.raises(ValueError):
            ethchecked.load_writes(bad)
    for bad in [dict(dst=b""), dict(src=b""), dict(payload=bytes(44))]:
        with pytest.raises(ValueError):
            ethchecked.load_writes(0, **bad)


def test_pad_has_exactly_one_solution_per_field():
    assert {answer(n)[59] for n in range(65536)} == {0, 128}


def test_reject_and_rearm():
    edges = []
    at = 10_003
    for _, bits in rejected():
        edges += ethsim.line_edges(bits, at)
        at = edges[-1][0] + 75_000
    edges += ethsim.line_edges(wire_bits(far_frame(THRESHOLD)), at)
    run(edges, [(THRESHOLD, edges[-1][0])])


def test_minimum_gap_defers_and_ignores_second_match():
    edges = ethsim.line_edges(wire_bits(far_frame(2048)), 10_003)
    first = edges[-1][0]
    edges += ethsim.line_edges(wire_bits(far_frame(4096)), first - 300 + 9600)
    run(edges, [(2048, edges[-1][0])], triggers=[first])


def test_rearm_after_each_rejection():
    # Put a different valid request one quiet interval after every fault.
    # Check every BUSY and TD transition, including after the log fills.
    faults = [ethsim.line_edges(bits, 0) for _, bits in rejected()]
    faults += [edges for _, edges in bad_trailers()]
    faults += [split_extension(), displaced(13.5), displaced(-13.5)]
    edges, want = [], []
    start = 10_003
    for field, fault in enumerate(faults, 4000):
        edges.extend((start+t, v) for t, v in fault)
        edges += ethsim.line_edges(wire_bits(far_frame(field)), edges[-1][0] + 9600)
        end = edges[-1][0]
        want.append((field, end))
        # Next fault starts 9603 ns after the reply returns to idle.
        start = ceil(end/CLK)*CLK + 9600 + 57900 + 9603
    assert len(want) == 16
    run(edges, want)


@pytest.mark.parametrize("step", [0, 13.5, -13.5])
def test_phase_step_fails_closed(step):
    edges = [(10_000 + t, v) for t, v in displaced(step)]
    run(edges, [(0x3025, edges[-1][0])] if not step else [])


@pytest.mark.parametrize("nbytes", [1, 2])
def test_split_extension(nbytes):
    edges = [(10_000 + t, v) for t, v in split_extension(nbytes)]
    run(edges, [])


def test_reject_missing_or_late_idle():
    for _, e in bad_trailers():
        run([(10_000 + t, v) for t, v in e], [])


def test_long_and_overlong():
    edges = ethsim.line_edges(wire_bits(far_frame(65535, size=1519)), 10_003)
    edges += ethsim.line_edges(wire_bits(far_frame(65535, size=1518)), edges[-1][0] + 75_000)
    run(edges, [(65535, edges[-1][0])], threshold=65535)


def test_original_wiring_is_selectable():
    assert ethchecked.TD_PIN == 5 and ethchecked.TD_MASK == 0x60
    for bad in (True, 0, 5.0, 7, 9, 14, 31):
        with pytest.raises(ValueError):
            ethchecked.load_writes(THRESHOLD, td_pin=bad)
    field = THRESHOLD + 77
    edges = ethsim.line_edges(wire_bits(far_frame(field)), 10_001)
    run(edges, [(field, edges[-1][0])], td_pin=8)


def test_interior_good_residue_then_more_data():
    raw = add_fcs(far_frame(2048) + b"extra")
    edges = ethsim.line_edges(wire_bits(raw), 10_003)
    run(edges, [(2048, edges[-1][0])])


def test_full_log_does_not_block_tx():
    edges, want = [], []
    rng = random.Random(128)
    for i in range(12):
        bits = wire_bits(far_frame(i, size=64 + i, seed=i))
        edges += ethsim.line_edges(bits, 10_000 + i * 155_000 + rng.uniform(0, CLK),
                                   13.5, (-200, 0, 200)[i % 3], rng, (250, 350)[i % 2])
        want.append((i, edges[-1][0]))
    run(edges, want, threshold=0, payload=bytes(range(43)), dst=b"ABCDEF", src=b"GHIJKL")


def test_early_idle_pulse():
    # TP_IDL falls 1 ns after a rising clock. A half-bit pulse follows
    # 20 ns later, high on two consecutive pad samples. Reject the
    # malformed request and accept a clean one at the next quiet gap.
    edges = ethsim.line_edges(wire_bits(far_frame(2048)), 10_001)
    end = edges[-1][0]
    for gap in (20, 120):
        run(edges + [(end+gap, 1), (end+gap+50, 0)], [])
    edges += [(end+20, 1), (end+70, 0)]
    edges += ethsim.line_edges(wire_bits(far_frame(4096)), end+70+9600)
    run(edges, [(4096, edges[-1][0])])


def test_high_on_entry_to_quiet_waits():
    # A held comparator level can start between the two waits or during
    # rearm after deferral. Already high must also count as activity.
    for repeat in (False, True):
        edges = ethsim.line_edges(wire_bits(far_frame(2048)), 10_001)
        end = edges[-1][0]
        edges += [(end+420, 1), (end+14500, 0)]
        if repeat:
            edges += [(end+14520, 1), (end+29000, 0)]
        run(edges, [(2048, edges[-1][0])], triggers=[end])


def test_last_sample_before_commit():
    # First reply would start at 77,520 ns. The second preamble's first
    # transition reaches RXP 1 ns before the final sample at 77,420 ns.
    edges = ethsim.line_edges(wire_bits(far_frame(2048)), 10_001)
    first = edges[-1][0]
    second = ethsim.line_edges(wire_bits(far_frame(4096)), first+9468)
    assert second[0] == (77_419, 1)
    run(edges + second, [(2048, second[-1][0])], triggers=[first])


def test_short_pulses_before_deferral():
    # Pulse spans checks 21 and 22. A second trial hits retry tick 2.
    # Each pulse ends before the low wait begins. The 480-clock bound
    # is relative to that wait, so also check the full gap from the pad.
    edges = ethsim.line_edges(wire_bits(far_frame(2048)), 10_001)
    end = edges[-1][0]
    for tail, reference, gap in (
            ([(420, 1), (470, 0)], 68_420, 9649),
            ([(1200, 1), (14500, 0), (14550, 1), (14570, 0)], 82_540, 9669)):
        trace = edges + [(end+offset, level) for offset, level in tail]
        wire = run(trace, [(2048, reference)], triggers=[end])
        assert wire.bursts[0].t0 - CLK - trace[-1][0] == gap
