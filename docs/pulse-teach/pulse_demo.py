"""Teach two pulse-coded sensors through pins and substitute their replies in silicon simulation."""

from dataclasses import asdict
import hashlib
import json
import os
from pathlib import Path
import random

import cocotb
from cocotb.triggers import FallingEdge, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, sim
from pe.pulse_teach import Exchange
from test import CLK_NS, SCK_HALF, TimedSpi, PROFILE, UI, UO, load_fw, setup


PERIOD_PS = round(CLK_NS * 1000)
TOLERANCE = 2


async def ticks(count):
    await Timer(count * PERIOD_PS, unit="ps")


async def drive_pulses_ps(spi, bit, widths_ps):
    """Start high now, alternate for the specified picoseconds, then idle low."""
    for index, width in enumerate(widths_ps):
        spi.set_low_inputs(bit if index % 2 == 0 else 0)
        await Timer(width, unit="ps")
    spi.set_low_inputs(0)


async def teach(dut, spi, request, turnaround, reply, *, phase_ps=0):
    # Keep the host on falling edges throughout each teaching transaction.
    await FallingEdge(dut.clk)
    await spi.write(sim.A_CTRL, [3 << 16])  # disable cores and clear both FIFOs
    await spi.apply(host.load_program(0, load_fw("la_capture", MASK=3), profile=PROFILE, in_pins=UI(0)))
    await spi.apply(host.start_writes(1))
    initial = await spi.read(sim.core_reg(0, sim.C_FIFO))
    assert initial[0] >> 24 == 0xF0
    await FallingEdge(dut.clk)
    if phase_ps:
        await Timer(phase_ps, unit="ps")
    await drive_pulses_ps(spi, 1, (w * PERIOD_PS for w in request))
    await ticks(turnaround)
    await drive_pulses_ps(spi, 2, (w * PERIOD_PS for w in reply))
    await ticks(24)
    # The separate teaching peer has stopped. Freeze the sampler before draining.
    await spi.write(sim.A_CTRL, [0])
    status, = await spi.read(sim.core_reg(0, sim.C_STATUS))
    count = (status >> 4) & 15
    assert count == len(request) + len(reply) + 2
    words = initial + await spi.read(sim.core_reg(0, sim.C_FIFO), count, fixed=True)
    exchange = Exchange.from_capture(words)
    assert exchange.request == request and exchange.reply == reply and exchange.turnaround == turnaround
    return exchange, words


async def record_changes(signal, mask, changes):
    previous = int(signal.value) & mask
    while True:
        await ValueChange(signal)
        value = int(signal.value) & mask
        if value != previous:
            changes.append((int(get_sim_time(unit="ps")), value))
            previous = value


async def trial(dut, spi, exchange, widths_ps, expect_reply, *, phase_ps=0, truncate_first=False):
    await ticks(exchange.quiet_ticks(TOLERANCE) + 20)
    await FallingEdge(dut.clk)
    reference = int(get_sim_time(unit="ps"))
    assert int(dut.ui_in.value) & 0xC2 == 0x80  # CS high, SCK low, teaching peer idle
    assert int(dut.uo_out.value) & 1 == 0
    edges, input_edges, bus_changes = [], [], []
    output = cocotb.start_soon(record_changes(dut.uo_out, 1, edges))
    stimulus = cocotb.start_soon(record_changes(dut.ui_in, 1, input_edges))
    bus = cocotb.start_soon(record_changes(dut.ui_in, 0xC2, bus_changes))
    try:
        await Timer(PERIOD_PS + phase_ps, unit="ps")
        if truncate_first:
            await drive_pulses_ps(spi, 1, (exchange.request[0] * PERIOD_PS,))
            await ticks(exchange.request_gap_ticks(TOLERANCE))
        await drive_pulses_ps(spi, 1, widths_ps)
        await ticks(exchange.turnaround + sum(exchange.reply) + sum(exchange.request) + 24)
        observed_until = int(get_sim_time(unit="ps"))
    finally:
        output.cancel()
        stimulus.cancel()
        bus.cancel()
    assert not bus_changes, f"SPI or teaching peer changed during substitution: {bus_changes}"
    assert input_edges[0][0] == reference + PERIOD_PS + phase_ps
    gap_ps = None
    if truncate_first:
        (rise, high), (fall, low) = input_edges[:2]
        assert (high, low, fall - rise) == (1, 0, exchange.request[0] * PERIOD_PS)
        input_edges = input_edges[2:]
        gap_ps = input_edges[0][0] - fall
        assert gap_ps == exchange.request_gap_ticks(TOLERANCE) * PERIOD_PS
    assert [level for _, level in input_edges] == [int(i % 2 == 0) for i in range(len(widths_ps) + 1)]
    observed_widths = [b[0] - a[0] for a, b in zip(input_edges, input_edges[1:])]
    assert observed_widths == widths_ps
    end = input_edges[-1][0]
    relative = [time - end for time, _ in edges]
    if expect_reply:
        assert [level for _, level in edges] == [int(i % 2 == 0) for i in range(len(exchange.reply) + 1)], edges
        assert exchange.turnaround * PERIOD_PS <= relative[0] <= (exchange.turnaround + 4) * PERIOD_PS, relative
        for a, b, width in zip(relative, relative[1:], exchange.reply):
            assert abs(b - a - width * PERIOD_PS) < PERIOD_PS // 2, (relative, exchange.reply)
    else:
        assert not edges, (widths_ps, edges)
    return {"request_widths_ps": observed_widths,
            "request_edge_phases_ps": [(time - reference) % PERIOD_PS for time, _ in input_edges],
            "gap_after_truncation_ps": gap_ps,
            "reply_edges_ps_after_request": relative, "observed_until_ps_after_request": observed_until - end}


@cocotb.test()
async def test_taught_pulse_exchange(dut):
    seed = int(os.environ.get("WIRELINGO_PULSE_SEED", "20261126"), 0)
    rng = random.Random(seed)
    examples = []
    for pilot, long_pulse in ((30, True), (72, False)):
        request = (pilot + rng.randrange(10), rng.randrange(40, 65), rng.randrange(30, 50))
        reply = (rng.randrange(30, 60), rng.randrange(34, 70), rng.randrange(270, 310) if long_pulse
                 else rng.randrange(60, 95))
        examples.append((request, rng.randrange(48, 85), reply))
    await setup(dut)
    spi = TimedSpi(dut, 2 * SCK_HALF * CLK_NS, cs_gap=SCK_HALF * CLK_NS)
    result = {"seed": seed, "clock_ps": PERIOD_PS, "tolerance_ticks": TOLERANCE, "images": []}
    for index, (request, turnaround, reply) in enumerate(examples):
        exchange, words = await teach(dut, spi, request, turnaround, reply)
        source = exchange.assembly(TOLERANCE)
        program = asm.assemble(source)
        await spi.apply(host.pin_owner_writes({UO(0): 1}, profile=PROFILE))
        await spi.apply(host.load_program(1, program, profile=PROFILE))
        await spi.apply(host.start_writes(2))
        name = "ab"[index]
        Path(f"pulse-{name}.hex").write_text("".join(f"{word:08x}\n" for word in words))
        image = {**asdict(exchange), "code_words": len(program.words),
                 "assembly_sha256": hashlib.sha256(source.encode()).hexdigest(), "trials": {}}
        cases = [
            ("other_sensor", examples[1 - index][0], False),
            ("truncated", request[:1], False),
            ("extra_pulse", (*request, 18, 24), False),
            ("exact", request, True),
        ]
        for bit, width in enumerate(request):
            for sign in (-1, 1):
                changed = list(request)
                changed[bit] = width + sign * (TOLERANCE + 1)
                cases.append((f"outside_{bit}_{sign:+d}", changed, False))
        cases.extend([("lower_limit", [v - TOLERANCE for v in request], True),
                      ("upper_limit", [v + TOLERANCE for v in request], True),
                      ("recovered", request, True)])
        for label, pattern, valid in cases:
            measured = await trial(dut, spi, exchange, [w * PERIOD_PS for w in pattern], valid)
            image["trials"][label] = {
                "request_ticks": [w // PERIOD_PS for w in measured["request_widths_ps"]],
                "reply_edges_ps_after_request": measured["reply_edges_ps_after_request"],
                "observed_until_ps_after_request": measured["observed_until_ps_after_request"],
            }
        result["images"].append(image)
    Path("pulse_exchange.json").write_text(json.dumps(result, indent=2) + "\n")


@cocotb.test(timeout_time=6, timeout_unit="ms")
async def test_pulse_request_phases(dut):
    """Exercise eight staggered edge-phase patterns for the same taught request."""
    await setup(dut)
    spi = TimedSpi(dut, 2 * SCK_HALF * CLK_NS, cs_gap=SCK_HALF * CLK_NS)
    phases = [n * PERIOD_PS // 8 for n in (1, 3, 5, 7)]  # offsets from a falling clock edge
    exchange, _ = await teach(dut, spi, (37, 120, 31), 32, (24, 20, 22), phase_ps=phases[0])
    program = asm.assemble(exchange.assembly(TOLERANCE))
    await spi.apply(host.pin_owner_writes({UO(0): 1}, profile=PROFILE))
    await spi.apply(host.load_program(1, program, profile=PROFILE))
    await spi.apply(host.start_writes(2))
    results = []
    for start in range(len(phases)):
        for direction in (-1, 1):
            offsets = [phases[(start + i * direction) % len(phases)] for i in range(len(exchange.request) + 1)]
            base = [w * PERIOD_PS + b - a for w, a, b in zip(exchange.request, offsets, offsets[1:])]
            # The fractional changes are under one tick. A five-tick error on
            # one interval remains outside the two-tick window after sampling.
            for bad_interval in (None, 0, 1, 2):
                widths = base.copy()
                valid = bad_interval is None
                if not valid:
                    widths[bad_interval] += direction * 5 * PERIOD_PS
                measured = await trial(dut, spi, exchange, widths, valid, phase_ps=offsets[0],
                                       truncate_first=valid)
                assert measured["request_edge_phases_ps"] == offsets
                results.append({"offset_error_ticks": 0 if valid else direction * 5,
                                "changed_interval": bad_interval, **measured})
    Path("pulse_phases.json").write_text(json.dumps({
        "clock_ps": PERIOD_PS, "tolerance_ticks": TOLERANCE, "taught": asdict(exchange),
        "phase_reference": "falling clock edge", "trials": results}, indent=2) + "\n")
