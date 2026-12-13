import hashlib
import json
from pathlib import Path

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost
from pe.profile import PKG3
from pe.pulse_teach import Exchange


def fifo(states):
    # A record follows a seven-clock capture loop. Times below are absolute.
    words = [0xF0000000]
    previous = 0
    for time, state in states:
        words.append(0xFF000000 | (state << 16) | (65535 - (time - previous - 7)))
        previous = time
    return words


def test_learn_one_pulse_across_empty_fifo_reads():
    words = fifo([(24, 1), (59, 0), (100, 2), (356, 0)])
    assert Exchange.from_capture([0, *words, 0]) == Exchange((35,), 41, (256,))


@pytest.mark.parametrize("lead", [
    [0xFF000000, 0xFF01FFFF],  # changed on rearm after an idle timeout
    [0xFF010000],              # counter expired, then MOV sampled a changed level
])
def test_refuse_ambiguous_wait_boundary(lead):
    words = [0xF0000000, *lead, 0xFF00FFDE, 0xFF02FFDE, 0xFF00FFDE]
    with pytest.raises(ValueError, match="ambiguous"):
        Exchange.from_capture(iter(words))


@pytest.mark.parametrize("lead", [
    [0xFF000000, 0xFF01FFFE],  # one tick after the next WAIT started
    [0xFF010001],              # one tick before the timeout
])
def test_learn_inside_wait_window(lead):
    words = [0xF0000000, *lead, 0xFF00FFDE, 0xFF02FFDE, 0xFF00FFDE]
    assert Exchange.from_capture(iter(words)) == Exchange((40,), 40, (40,))


@pytest.mark.parametrize("words", [
    [], [0xF0000000], [0xF0010000], [0xF0000000, 0xFC000000],
    [0xF0000000, 0xFF00FFAA], fifo([(24, 1), (59, 0), (100, 2)]),
    fifo([(24, 1), (59, 3), (100, 2), (150, 0)]),
    fifo([(24, 1), (59, 2), (100, 0)]),
    fifo([(24, 1), (59, 0), (100, 2), (107, 0)]),
])
def test_refuse_ambiguous_training(words):
    with pytest.raises(ValueError):
        Exchange.from_capture(words)


@pytest.mark.parametrize("exchange, tolerance, reason", [
    (Exchange((20,), 45, (32,)), -1, "request windows"),
    (Exchange((17,), 45, (32,)), 2, "request windows"),
    (Exchange((65520,), 45, (32,)), 1, "request windows"),
    (Exchange((40,), 15, (32,)), 2, "turnaround"),
    (Exchange((40,), 45, (65536,)), 2, "reply intervals"),
    (Exchange((40, 40), 45, (32,)), 2, "complete high pulses"),
    (Exchange((40,) * 25, 45, (32,)), 2, "256-word bank"),
])
def test_refuse_unrepresentable_images(exchange, tolerance, reason):
    with pytest.raises(ValueError, match=reason):
        exchange.assembly(tolerance)


def test_timestamps_wrap_and_reply_crosses_instruction_delay_limit():
    mh = ModelHost(ncores=3, nbanks=3)
    exchange = Exchange((51,), 30, (256, 257, 8))
    mh.apply(host.pin_owner_writes({8: 1}, profile=PKG3))
    mh.apply(host.load_program(1, asm.assemble(exchange.assembly(0)), profile=PKG3))
    mh.start(2)
    mh.step(65510)
    mh.ui = 1
    mh.step(51)
    mh.ui = 0
    previous = 0
    edges = []
    for tick in range(600):
        mh.step()
        output = (mh.chip.pin_out >> 8) & 1
        if output != previous:
            edges.append(tick)
            previous = output
    assert len(edges) == 4
    assert 30 <= edges[0] <= 34
    assert [b - a for a, b in zip(edges, edges[1:])] == [256, 257, 8]


@pytest.mark.parametrize("exchange,truncated", [
    (Exchange((37, 120, 31), 16, (8,)), True),       # wait for a missing rise
    (Exchange((37, 54, 31), 68, (49, 39, 288)), False),  # finish a long reply
])
def test_retry_measured_from_last_request_fall(exchange, truncated):
    mh = ModelHost(ncores=3, nbanks=3)
    mh.apply(host.pin_owner_writes({8: 1}, profile=PKG3))
    mh.apply(host.load_program(1, asm.assemble(exchange.assembly()), profile=PKG3))
    mh.start(2)
    edges = []

    def hold(level, ticks):
        mh.ui = level
        for _ in range(ticks):
            mh.step()
            output = (mh.chip.pin_out >> 8) & 1
            if output != len(edges) % 2:
                edges.append(mh.chip.cycle)

    def request(widths):
        for index, ticks in enumerate(widths):
            hold(1 - index % 2, ticks)

    hold(0, exchange.quiet_ticks(2) + 12)
    request(exchange.request[:1] if truncated else exchange.request)
    end = mh.chip.cycle
    hold(0, exchange.request_gap_ticks(2))
    prior = [] if truncated else [end]
    request(exchange.request)
    prior.append(mh.chip.cycle)
    hold(0, exchange.turnaround + sum(exchange.reply) + 10)
    stride = len(exchange.reply) + 1
    assert len(edges) == stride * len(prior)
    for index, fall in enumerate(prior):
        reply = edges[index * stride:(index + 1) * stride]
        assert exchange.turnaround <= reply[0] - fall <= exchange.turnaround + 4
        assert [b - a for a, b in zip(reply, reply[1:])] == list(exchange.reply)


def test_archived_captures_generate_the_inspected_programs():
    directory = Path(__file__).resolve().parents[2] / "docs/pulse-teach"
    prefix = "const pulseExample = "
    script = (directory / "record.js").read_text()
    assert script.startswith(prefix) and script.endswith(";\n")
    record = json.loads(script[len(prefix):-2])
    assert len(record["images"]) == 2
    for name, image in zip(("a", "b"), record["images"]):
        words = [int(word, 16) for word in (directory / f"pulse-{name}.hex").read_text().split()]
        learned = Exchange.from_capture(words)
        assert (list(learned.request), learned.turnaround, list(learned.reply)) == (
            image["request"], image["turnaround"], image["reply"])
        source = learned.assembly(record["tolerance_ticks"])
        assert hashlib.sha256(source.encode()).hexdigest() == image["assembly_sha256"]
        assert len(asm.assemble(source).words) == image["code_words"]


def test_custom_request_and_reply_pins():
    ex = Exchange((40,), 30, (20,))
    src = ex.assembly(2, request_pin=17, reply_pin=9)
    assert ".define REQUEST 17\n" in src and ".define REPLY 9\n" in src
    assert len(asm.assemble(src).words) <= 256
    for req, rep in ((8, 8), (15, 8), (16, 15), (2, 2)):
        with pytest.raises(ValueError):
            ex.assembly(2, request_pin=req, reply_pin=rep)


def test_quantized_request_can_match_two_lessons():
    # Project pad edges at eighth-tick resolution onto digital sample
    # clocks. The synchronizers add the same delay to both transitions.
    def high_ticks(phase, duration):
        return (phase + duration + 7) // 8 - (phase + 7) // 8

    source = Path(__file__).resolve().parents[2] / "firmware/la_capture.pasm"
    sampler = asm.assemble(source.read_text(), {"MASK": 3})
    mh = ModelHost(ncores=3, nbanks=3)
    mh.apply(host.pin_owner_writes({8: 1, 9: 2}, profile=PKG3))
    for core, nominal in ((1, 40), (2, 44)):
        # Teach 40.25 and 44.25 ticks, rising 1/8 tick after a clock.
        capture = ModelHost(ncores=3, nbanks=3)
        capture.apply(host.load_program(0, sampler, in_pins=16, profile=PKG3))
        capture.start(1)
        high = high_ticks(1, nominal*8 + 2)
        for level, ticks in ((0, 25), (1, high), (0, 32), (2, 32), (0, 16)):
            capture.ui = level
            capture.step(ticks)
        capture.write(sim.A_CTRL, 0)
        learned = Exchange.from_capture(capture.pop_all(0))
        assert learned == Exchange((nominal,), 32, (32,))
        image = asm.assemble(learned.assembly(2, reply_pin=7+core))
        mh.apply(host.load_program(core, image, profile=PKG3))
    mh.start(6)

    # Identical 42.25-tick input on ui[0]. Both inclusive windows
    # contain 42. Only the second contains 43. Observe both outputs.
    for phase, measured, responders in ((1, 42, 3), (7, 43, 2)):
        high = high_ticks(phase, 42*8 + 2)
        assert high == measured
        edges = []
        previous = 0
        for tick in range(-40-high, 100):
            mh.ui = int(-high <= tick < 0)
            mh.step()
            pins = mh.chip.outputs()[0]
            if pins != previous:
                edges.append((tick, pins))
                previous = pins
        assert edges == [(34, responders), (66, 0)]
