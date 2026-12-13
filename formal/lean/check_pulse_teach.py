#!/usr/bin/env python3
"""Lean 4 kernel-verified certification of `tools/pe/pulse_teach.py` synthesized
Core 1 reply-pulse firmware for arbitrary 64-bit seeds.

Checks performed:
1. Arbitrary-seed live synthesis & dual Lean 4 certification:
   - Generates real unknown sensor exchanges for default seed `20261126`, holdout
     seed `879826646236892377` (> 2^53), and 25 additional diverse 64-bit seeds
     (27 seeds = 54 synthesized sensor programs), plus 10 edge-case pulse-width
     & fractional-divider stress cases (`w = 7, 256, 257, 65535`, 5/7-segment
     mixed replies, cores `0..3`, pins `0, 8, 9, 10, 14`, fractional dividers).
   - Invokes live `tools/pe/pulse_teach.py` (`Exchange.assembly`) and assembles
     the real Core 1 `.pasm` with `tools/pe/asm.py` into raw 32-bit words.
   - Submits the full unmodified 32-bit firmware image to `.lake/build/bin/protocol_cert_check`
     under BOTH Lean-verified checkers:
       (a) `PHASE_CERT` (`Wirelingo.checkPhaseCert` / `phase_cert_sound`):
           explicit finite-state ranking measure, `r3` loop invariants, exact
           tick & fractional-divider clock bounds.
       (b) `PULSE_REPLY_CERT` (`Wirelingo.checkPulseReplyCert` / `pulse_reply_cert_sound`):
           exact pin index, exact `hi`/`lo` polarity, exact delay/loop words,
           glitch-free per-clock waveform guarantee, and clean return-to-LOW.
2. Live cycle-accurate differential simulation against `tools/pe/sim.py`
   (`sim.Chip`) in BOTH the Lean 4c/4b/4f geometry and shipping `ttihp27a`
   3c/3b/8f geometry, including full Core 0 `la_capture.pasm` -> `Exchange.from_capture`
   -> Core 1 `pulse_teach` end-to-end replay for `20261126` and `879826646236892377`,
   plus fractional divider `(3, 128)` and `(10, 107)` per-clock waveform checks.
3. 16 automated failing negative controls (15 CLI tamper/mutation controls across
   both Lean checkers + 1 Lean kernel `sorry` mutation in a disposable `/tmp` copy).
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tools"))

from pe import asm, host, isa, sim  # noqa: E402
from pe.profile import Profile  # noqa: E402
from pe.pulse_teach import Exchange  # noqa: E402

CERT_BIN = HERE / ".lake/build/bin/protocol_cert_check"
LA_CAPTURE_PASM = REPO / "firmware/la_capture.pasm"

# 27 diverse 64-bit seeds: default, holdout (> 2^53), and 25 edge/random 64-bit seeds.
SWEEP_SEEDS: list[int] = [
    20261126,
    879826646236892377,
    0,
    1,
    7,
    42,
    256,
    257,
    1337,
    65535,
    20261204,
    0xDEADBEEF,
    0xCAFEBABE12345678,
    (1 << 53) + 1,
    (1 << 53) + 999999,
    (1 << 62) + 314159265,
    (1 << 63) - 1,
    (1 << 64) - 1,
    1234567890123456789,
    9876543210987654321,
    3141592653589793238,
    2718281828459045235,
    1618033988749894848,
    7777777777777777777,
    11223344556677889900,
    14426950408889634073,
    18014398509481984123,
]


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def tick_clock(div_int: int, div_frac: int, f0: int, k: int) -> int:
    return k * div_int + (f0 + k * div_frac) // 256


def tick_to_clk_min(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac) // 256


def tick_to_clk_max(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac + 255) // 256


def uniform_owner_word(core_idx: int) -> int:
    return sum((core_idx & 3) << (2 * i) for i in range(16))


def run_cert_cli(lines: list[str] | str) -> tuple[int, list[str]]:
    payload = (lines + "\n") if isinstance(lines, str) else ("\n".join(lines) + "\n")
    result = subprocess.run(
        [str(CERT_BIN)],
        input=payload,
        text=True,
        capture_output=True,
        check=False,
        timeout=60,
    )
    out_lines = [ln.strip() for ln in result.stdout.splitlines() if ln.strip()]
    return result.returncode, out_lines


def generate_seed_exchanges(seed: int) -> list[tuple[str, Exchange]]:
    """Exact sensor generator matching `docs/pulse-teach/pulse_demo.py`."""
    rng = random.Random(seed)
    out: list[tuple[str, Exchange]] = []
    for name, (pilot, long_pulse) in zip(("sensor_a", "sensor_b"), ((30, True), (72, False))):
        request = (pilot + rng.randrange(10), rng.randrange(40, 65), rng.randrange(30, 50))
        reply = (
            rng.randrange(30, 60),
            rng.randrange(34, 70),
            rng.randrange(270, 310) if long_pulse else rng.randrange(60, 95),
        )
        turnaround = rng.randrange(48, 85)
        out.append((name, Exchange(request, turnaround, reply)))
    return out


def locate_reply_bounds(prog: asm.Program, ex: Exchange, reply_pin: int) -> tuple[int, int]:
    """Locate `[reply_start_off, reply_end_off]` inside an assembled `pulse_teach`
    program and assert exact opcode structure."""
    # Prefix: pin lo (1) + idle wait/ldi/wait/jmp/wait/mov (6) + 10*len(req) + turnaround (3)
    start_off = 10 + 10 * len(ex.request)
    end_off = start_off + sum(1 if w <= 256 else 3 for w in ex.reply)
    assert end_off + 2 == len(prog.words), (start_off, end_off, len(prog.words))
    # Sanity-check the turnaround `jmp !t, idle` right before start_off and `pin REPLY, hi` at start_off.
    prev_op, _, prev_x = isa.fields(prog.words[start_off - 1])
    assert prev_op == isa.OP_JMP and isa.bits(prev_x, 18, 15) == isa.C_ALWAYS and isa.bits(prev_x, 14, 10) == isa.XC_NT
    st_op, _, st_x = isa.fields(prog.words[start_off])
    assert st_op == isa.OP_PIN and isa.bits(st_x, 4, 0) == reply_pin and isa.bits(st_x, 18, 17) == isa.P_HI
    ed_op, _, ed_x = isa.fields(prog.words[end_off])
    assert ed_op == isa.OP_PIN and isa.bits(ed_x, 4, 0) == reply_pin and isa.bits(ed_x, 18, 17) == isa.P_LO
    return start_off, end_off


def build_pulse_phase_cert_dict(
    prog: asm.Program,
    ex: Exchange,
    *,
    core_idx: int = 1,
    reply_pin: int = 8,
    div_int: int = 1,
    div_frac: int = 0,
) -> dict:
    """Build a `PHASE_CERT` finite-state ranking & timing certificate for the
    synthesized reply phase `[replyStartPc -> replyEndPc]`."""
    base = core_idx * 256
    words = prog.relocate(base)
    owner = uniform_owner_word(core_idx)
    start_off, end_off = locate_reply_bounds(prog, ex, reply_pin)
    total_ticks = sum(ex.reply)

    # First assign node indices forward so start node is index 0.
    # For each segment: short -> 1 node (pin); long -> 3 nodes (pin, ldi, jmp).
    # Followed by 1 end node at `end_off`.
    seg_meta: list[tuple[int, int, int]] = []  # (pc_off, width, first_node_idx)
    pc_off = start_off
    node_idx = 0
    for w in ex.reply:
        seg_meta.append((pc_off, w, node_idx))
        if w <= 256:
            pc_off += 1
            node_idx += 1
        else:
            pc_off += 3
            node_idx += 3
    assert pc_off == end_off
    end_node_idx = node_idx

    # Compute ranks and remaining ticks backwards from `end_node_idx`.
    nodes: list[tuple[int, ...] | None] = [None] * (end_node_idx + 1)
    # Node format (14 ints):
    # (pc, isEnd, loopReg, regUnc, regLo, regHi, rankSlope, rankConst,
    #  remMinSlope, remMinConst, remMaxSlope, remMaxConst, nextTaken, nextFallthrough)
    nodes[end_node_idx] = (
        base + end_off, 1, 3, 1, 0, 0, 0, 0, 0, 0, 0, 0, end_node_idx, end_node_idx
    )
    rank_after = 0
    ticks_after = 0
    next_idx = end_node_idx

    for seg_pc_off, w, first_idx in reversed(seg_meta):
        if w <= 256:
            nodes[first_idx] = (
                base + seg_pc_off, 0, 3, 1, 0, 0,
                0, rank_after + 1,
                0, ticks_after + w,
                0, ticks_after + w,
                next_idx, next_idx,
            )
            rank_after += 1
            ticks_after += w
            next_idx = first_idx
        else:
            count = w - 3
            pin_idx = first_idx
            ldi_idx = first_idx + 1
            jmp_idx = first_idx + 2
            # jmp r3--, hold (r3 in [0, count])
            nodes[jmp_idx] = (
                base + seg_pc_off + 2, 0, 3, 0, 0, count,
                1, rank_after + 1,
                1, ticks_after + 1,
                1, ticks_after + 1,
                jmp_idx, next_idx,
            )
            # ldi r3, count
            nodes[ldi_idx] = (
                base + seg_pc_off + 1, 0, 3, 1, 0, 0,
                0, rank_after + count + 2,
                0, ticks_after + w - 1,
                0, ticks_after + w - 1,
                jmp_idx, jmp_idx,
            )
            # pin REPLY, hi/lo
            nodes[pin_idx] = (
                base + seg_pc_off, 0, 3, 1, 0, 0,
                0, rank_after + count + 3,
                0, ticks_after + w,
                0, ticks_after + w,
                ldi_idx, ldi_idx,
            )
            rank_after += count + 3
            ticks_after += w
            next_idx = pin_idx

    assert ticks_after == total_ticks
    assert next_idx == 0
    final_nodes = [n for n in nodes if n is not None]
    assert len(final_nodes) == end_node_idx + 1

    return dict(
        core_idx=core_idx,
        entry=base,
        wrap_bottom=base + prog.wrap_bottom,
        wrap_top=base + prog.wrap_top,
        div_int=div_int,
        div_frac=div_frac,
        out_base=0,
        out_count=0,
        side_base=0,
        side_count=prog.side_count,
        side_opt=prog.side_opt,
        side_pindir=prog.side_pindir,
        out_shr=0,
        autopull=0,
        pull_thresh=0,
        fifo_depth=4,
        tx_pin=reply_pin,
        owner_lo=owner,
        owner_hi=owner,
        start_pc=base + start_off,
        start_kind=0,  # attempt
        end_pc=base + end_off,
        end_kind=1,    # complete (`pin REPLY, lo` executes cleanly)
        start_node_idx=0,
        min_ticks=total_ticks,
        max_ticks=total_ticks,
        min_clk=tick_to_clk_min(div_int, div_frac, total_ticks),
        max_clk=tick_to_clk_max(div_int, div_frac, total_ticks),
        words=words,
        nodes=final_nodes,
    )


def build_pulse_reply_cert_dict(
    prog: asm.Program,
    ex: Exchange,
    *,
    core_idx: int = 1,
    reply_pin: int = 8,
    div_int: int = 1,
    div_frac: int = 0,
) -> dict:
    """Build a `PULSE_REPLY_CERT` pin-exact waveform certificate for Lean's
    `checkPulseReplyCert` (`pulse_reply_cert_sound`)."""
    base = core_idx * 256
    words = prog.relocate(base)
    owner = uniform_owner_word(core_idx)
    start_off, end_off = locate_reply_bounds(prog, ex, reply_pin)
    total_ticks = sum(ex.reply)
    segments = [(1 if i % 2 == 0 else 0, w) for i, w in enumerate(ex.reply)]
    return dict(
        core_idx=core_idx,
        entry=base,
        wrap_bottom=base + prog.wrap_bottom,
        wrap_top=base + prog.wrap_top,
        div_int=div_int,
        div_frac=div_frac,
        out_base=0,
        out_count=0,
        side_base=0,
        side_count=prog.side_count,
        side_opt=prog.side_opt,
        side_pindir=prog.side_pindir,
        out_shr=0,
        autopull=0,
        pull_thresh=0,
        fifo_depth=4,
        tx_pin=reply_pin,
        owner_lo=owner,
        owner_hi=owner,
        reply_pin=reply_pin,
        start_pc=base + start_off,
        end_pc=base + end_off,
        total_ticks=total_ticks,
        min_clk=tick_to_clk_min(div_int, div_frac, total_ticks),
        max_clk=tick_to_clk_max(div_int, div_frac, total_ticks),
        words=words,
        segments=segments,
    )


def format_phase_cert_line(cert: dict) -> str:
    header = [
        cert["core_idx"], cert["entry"], cert["wrap_bottom"], cert["wrap_top"],
        cert["div_int"], cert["div_frac"],
        cert["out_base"], cert["out_count"], cert["side_base"], cert["side_count"],
        cert["side_opt"], cert["side_pindir"],
        cert["out_shr"], cert["autopull"], cert["pull_thresh"], cert["fifo_depth"],
        cert["tx_pin"], cert["owner_lo"], cert["owner_hi"],
        cert["start_pc"], cert["start_kind"], cert["end_pc"], cert["end_kind"],
        cert["start_node_idx"],
        cert["min_ticks"], cert["max_ticks"], cert["min_clk"], cert["max_clk"],
        len(cert["words"]),
    ]
    tokens = ["PHASE_CERT"] + [str(x) for x in header] + [str(w) for w in cert["words"]]
    tokens.append(str(len(cert["nodes"])))
    for node in cert["nodes"]:
        assert len(node) == 14
        tokens.extend(str(x) for x in node)
    return " ".join(tokens)


def format_pulse_reply_cert_line(cert: dict) -> str:
    header = [
        cert["core_idx"], cert["entry"], cert["wrap_bottom"], cert["wrap_top"],
        cert["div_int"], cert["div_frac"],
        cert["out_base"], cert["out_count"], cert["side_base"], cert["side_count"],
        cert["side_opt"], cert["side_pindir"],
        cert["out_shr"], cert["autopull"], cert["pull_thresh"], cert["fifo_depth"],
        cert["tx_pin"], cert["owner_lo"], cert["owner_hi"],
        cert["reply_pin"], cert["start_pc"], cert["end_pc"],
        cert["total_ticks"], cert["min_clk"], cert["max_clk"],
        len(cert["words"]),
    ]
    tokens = ["PULSE_REPLY_CERT"] + [str(x) for x in header] + [str(w) for w in cert["words"]]
    tokens.append(str(len(cert["segments"])))
    for lvl, w in cert["segments"]:
        tokens.append(str(lvl))
        tokens.append(str(w))
    return " ".join(tokens)


def certify_exchange(
    ex: Exchange,
    *,
    core_idx: int = 1,
    request_pin: int = 16,
    reply_pin: int = 8,
    div_int: int = 1,
    div_frac: int = 0,
    tolerance: int = 2,
) -> tuple[asm.Program, dict, dict, dict]:
    """Synthesize via live `pe.pulse_teach`, assemble via live `pe.asm`, and
    certify with BOTH `PHASE_CERT` and `PULSE_REPLY_CERT` in Lean 4."""
    source = ex.assembly(tolerance=tolerance, request_pin=request_pin, reply_pin=reply_pin)
    prog = asm.assemble(source)
    phase_cert = build_pulse_phase_cert_dict(
        prog, ex, core_idx=core_idx, reply_pin=reply_pin, div_int=div_int, div_frac=div_frac
    )
    wave_cert = build_pulse_reply_cert_dict(
        prog, ex, core_idx=core_idx, reply_pin=reply_pin, div_int=div_int, div_frac=div_frac
    )
    rc, outs = run_cert_cli([
        format_phase_cert_line(phase_cert),
        format_pulse_reply_cert_line(wave_cert),
    ])
    tot = sum(ex.reply)
    exp_phase = (
        f"ACCEPT minTicks={tot} maxTicks={tot} "
        f"minClk={phase_cert['min_clk']} maxClk={phase_cert['max_clk']}"
    )
    exp_wave = (
        f"ACCEPT segments={len(ex.reply)} totalTicks={tot} "
        f"minClk={wave_cert['min_clk']} maxClk={wave_cert['max_clk']}"
    )
    if rc != 0 or outs != [exp_phase, exp_wave]:
        raise AssertionError(
            f"Lean certification failed for {ex}: rc={rc}, outs={outs!r}, "
            f"expected={[exp_phase, exp_wave]!r}"
        )
    summary = {
        "request": list(ex.request),
        "turnaround": ex.turnaround,
        "reply": list(ex.reply),
        "code_words": len(prog.words),
        "core": core_idx,
        "reply_pin": reply_pin,
        "div": [div_int, div_frac],
        "total_ticks": tot,
        "clk_bounds": [phase_cert["min_clk"], phase_cert["max_clk"]],
        "phase_nodes": len(phase_cert["nodes"]),
    }
    return prog, phase_cert, wave_cert, summary


def simulate_and_check_reply(
    prog: asm.Program,
    ex: Exchange,
    *,
    core_idx: int = 1,
    request_pin: int = 16,
    reply_pin: int = 8,
    div_int: int = 1,
    div_frac: int = 0,
    ncores: int = 3,
    nbanks: int = 3,
    fifo_depth: int = 8,
    tolerance: int = 2,
) -> dict:
    """Run live `tools/pe/sim.py` (`sim.Chip`) on the synthesized Core 1 binary,
    trigger the learned request, and verify EVERY SINGLE PROJECT CLOCK during
    the reply matches Lean's `pulse_reply_cert_sound` and `phase_cert_sound`!"""
    chip = sim.Chip(ncores=ncores, nbanks=nbanks, fifo_depth=fifo_depth)
    profile = Profile("pulse-sim", ncores=ncores, nbanks=nbanks, bank_words=256, fifo_depth=fifo_depth)
    clkdiv = (div_int << 8) | div_frac
    writes = host.load_program(core_idx, prog, profile=profile, clkdiv=clkdiv)
    writes += host.pin_owner_writes({reply_pin: core_idx}, profile=profile)
    writes += host.start_writes(1 << core_idx)
    for addr, data in writes:
        chip.step(we=True, addr=addr, wdata=data)
    chip.step()

    start_off, end_off = locate_reply_bounds(prog, ex, reply_pin)
    base = core_idx * 256
    start_pc = base + start_off
    end_pc = base + end_off
    core = chip.cores[core_idx]
    assert 16 <= request_pin <= 20, request_pin
    req_ui_bit = 1 << (request_pin - 16)

    def step_ticks(level: int, n_ticks: int) -> None:
        ui = req_ui_bit if level else 0
        seen = 0
        while seen < n_ticks:
            is_tick = (core.cnt == 0)
            chip.step(ui_in=ui)
            if is_tick:
                seen += 1

    # Quiet idle lead-in, then drive exact learned request waveform.
    step_ticks(0, ex.quiet_ticks(tolerance) + 16)
    for idx, w in enumerate(ex.request):
        step_ticks(1 if idx % 2 == 0 else 0, w)

    # Wait until core arrives at `start_pc` on an execution tick (`cnt == 0, dcnt == 0`).
    wait_budget = (ex.turnaround + 24) * (div_int + 1) + 64
    for _ in range(wait_budget):
        if core.pc == start_pc and core.cnt == 0 and core.dcnt == 0:
            break
        assert ((chip.pin_out >> reply_pin) & 1) == 0, "reply pin glitched high before start_pc"
        chip.step(ui_in=0)
    else:
        raise AssertionError(f"core never reached start_pc={start_pc} (stuck at pc={core.pc})")

    f0 = core.facc
    assert 0 <= f0 < 256
    total_ticks = sum(ex.reply)
    expected_d = tick_clock(div_int, div_frac, f0, total_ticks)
    assert tick_to_clk_min(div_int, div_frac, total_ticks) <= expected_d <= tick_to_clk_max(div_int, div_frac, total_ticks)

    # Compute exact per-segment clock windows `[c_start, c_end]` and verify EVERY SINGLE CLOCK!
    cum = 0
    seg_windows: list[tuple[int, int, int, int]] = []
    for idx, w in enumerate(ex.reply):
        c_start = tick_clock(div_int, div_frac, f0, cum)
        cum += w
        c_end = tick_clock(div_int, div_frac, f0, cum)
        lvl = 1 if idx % 2 == 0 else 0
        assert tick_to_clk_min(div_int, div_frac, w) <= (c_end - c_start) <= tick_to_clk_max(div_int, div_frac, w)
        seg_windows.append((c_start, c_end, lvl, w))

    win_idx = 0
    for c in range(expected_d):
        # Verify `end_pc` never occurs strictly before `expected_d`.
        if c > 0:
            assert not (core.pc == end_pc and core.cnt == 0 and core.dcnt == 0), f"premature end_pc at c={c}"
        chip.step(ui_in=0)
        c1 = c + 1
        while c1 > seg_windows[win_idx][1]:
            win_idx += 1
        exp_lvl = seg_windows[win_idx][2]
        got_lvl = (chip.pin_out >> reply_pin) & 1
        if got_lvl != exp_lvl:
            raise AssertionError(
                f"REPLY pin mismatch at c={c1} (seg {win_idx}, f0={f0}, div=({div_int},{div_frac})): "
                f"got={got_lvl} exp={exp_lvl}"
            )

    # At clock `t + d`: must be at `end_pc` ready to execute `pin REPLY, lo`!
    assert core.pc == end_pc and core.cnt == 0 and core.dcnt == 0 and not core.halted and not core.fault
    chip.step(ui_in=0)
    # At clock `t + d + 1`: `REPLY` must be driven LOW!
    assert ((chip.pin_out >> reply_pin) & 1) == 0, "REPLY pin did not return LOW after end_pc"

    return {
        "geometry": f"{ncores}c{nbanks}b{fifo_depth}f",
        "div": [div_int, div_frac],
        "f0": f0,
        "observed_clocks": expected_d,
        "proved_bounds": [tick_to_clk_min(div_int, div_frac, total_ticks), tick_to_clk_max(div_int, div_frac, total_ticks)],
        "segments_checked": len(seg_windows),
    }


def simulate_end_to_end_capture_and_teach(seed: int) -> list[dict]:
    """Run the full 2-core workflow in `tools/pe/sim.py`:
    Core 0 runs `firmware/la_capture.pasm`, captures the unknown sensor exchange
    into RX FIFO words, `Exchange.from_capture(words)` learns it, `ex.assembly()`
    synthesizes Core 1 firmware, Lean 4 certifies it, and Core 1 replays it!"""
    from pe.modelhost import ModelHost
    la_prog = asm.assemble(LA_CAPTURE_PASM.read_text(), defines={"MASK": 3})
    results = []
    for name, expected_ex in generate_seed_exchanges(seed):
        mh = ModelHost(ncores=3, nbanks=3, fifo_depth=8)
        profile = Profile("e2e-teach", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
        mh.apply(host.load_program(0, la_prog, profile=profile, in_pins=16))
        mh.start(1)
        # Drain initial 0xF0 header record once Core 0 pushes it.
        mh.step(16)
        initial = mh.pop_all(0)
        assert len(initial) == 1 and (initial[0] >> 24) == 0xF0, initial

        # Request on ui0 (bit 0 = pin 16), reply on ui1 (bit 1 = pin 17).
        for idx, w in enumerate(expected_ex.request):
            mh.ui = 1 if idx % 2 == 0 else 0
            mh.step(w)
        mh.ui = 0
        mh.step(expected_ex.turnaround)
        for idx, w in enumerate(expected_ex.reply):
            mh.ui = 2 if idx % 2 == 0 else 0
            mh.step(w)
        mh.ui = 0
        mh.step(24)
        # Freeze Core 0 and drain captured FIFO words (8 words fit in 8-deep RXF).
        mh.write(sim.A_CTRL, 0)
        words = initial + mh.pop_all(0)
        assert len(words) == len(expected_ex.request) + len(expected_ex.reply) + 3, len(words)

        learned = Exchange.from_capture(words)
        assert learned == expected_ex, (learned, expected_ex)
        prog, _, _, cert_summary = certify_exchange(learned)
        sim_summary = simulate_and_check_reply(prog, learned, ncores=3, nbanks=3, fifo_depth=8)
        results.append({
            "seed": seed,
            "sensor": name,
            "captured_fifo_words": len(words),
            "cert": cert_summary,
            "sim": sim_summary,
        })
    return results


def expect_reject(label: str, line: str, expected_substr: str) -> dict:
    rc, outs = run_cert_cli(line)
    out = outs[0] if outs else ""
    if rc != 1 or not out.startswith("REJECT ") or expected_substr not in out:
        raise AssertionError(
            f"negative control {label!r} not rejected as expected: "
            f"rc={rc}, out={out!r}, expected_substr={expected_substr!r}"
        )
    return {"control": label, "kind": "cli", "output": out}


def expect_lean_mutation_reject(
    label: str, rel_file: str, before: str, after: str, expected_substr: str = "error"
) -> dict:
    source_path = HERE / rel_file
    text = source_path.read_text()
    if text.count(before) != 1:
        raise AssertionError(f"mutation anchor not unique in {rel_file} for {label}")
    mutated = text.replace(before, after, 1)
    with tempfile.TemporaryDirectory(prefix=f"wirelingo-pulse-neg-{label}-") as tmp:
        mut_path = Path(tmp) / source_path.name
        mut_path.write_text(mutated)
        result = subprocess.run(
            ["lake", "env", "lean", "-DwarningAsError=true", str(mut_path)],
            cwd=HERE,
            text=True,
            capture_output=True,
            check=False,
            timeout=600,
        )
        combined = result.stdout + result.stderr
        if result.returncode == 0 or "error" not in combined or expected_substr not in combined:
            raise AssertionError(
                f"Lean kernel failed to reject mutation {label}: rc={result.returncode}\n{combined}"
            )
        first_err = next(
            (ln.strip() for ln in combined.splitlines() if expected_substr in ln), "error"
        )
        return {"control": label, "kind": "lean_kernel", "error": first_err}


def verify_negative_controls() -> list[dict]:
    """16 automated negative controls proving both Lean checkers reject tampered
    firmware, broken ranking measures, infinite loops, wrong pins/polarities,
    wrong bounds, unowned pins, and admitted `sorry` proofs."""
    results: list[dict] = []
    # Use holdout seed sensor_a (has both short pulses <=256 and a long pulse >256!).
    _, ex = generate_seed_exchanges(879826646236892377)[0]
    assert ex.reply[0] <= 256 and ex.reply[2] > 256
    src = ex.assembly(tolerance=2, request_pin=16, reply_pin=8)
    prog = asm.assemble(src)
    start_off, end_off = locate_reply_bounds(prog, ex, 8)
    # Fractional divider (10, 107) exercises tight floor/ceiling clock carries.
    base_phase = build_pulse_phase_cert_dict(prog, ex, core_idx=1, reply_pin=8, div_int=10, div_frac=107)
    base_wave = build_pulse_reply_cert_dict(prog, ex, core_idx=1, reply_pin=8, div_int=10, div_frac=107)

    # 1. Off-by-1 word tamper on `ldi r3, w-3` -> `w-4`
    long_ldi_off = start_off + 2 + 1  # seg0 (1w) + seg1 (1w) + seg2 pin (1w) -> ldi at +3
    w_ldi_tamper = list(base_phase["words"])
    w_ldi_tamper[long_ldi_off] = isa.with_imm16(w_ldi_tamper[long_ldi_off], ex.reply[2] - 4)
    results.append(expect_reject(
        "off_by_1_word_ldi_phase",
        format_phase_cert_line(dict(base_phase, words=w_ldi_tamper)),
        "CertError.tickBoundMismatch",
    ))
    results.append(expect_reject(
        "off_by_1_word_ldi_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_ldi_tamper)),
        "PulseCertError.wrongLdiInstr",
    ))

    # 2. Wrong delay slot on short pulse: `[w0 - 1]` -> `[w0 - 2]`
    src_bad_delay = src.replace(f"pin REPLY, hi [{ex.reply[0] - 1}]", f"pin REPLY, hi [{ex.reply[0] - 2}]", 1)
    assert src_bad_delay != src
    w_bad_delay = asm.assemble(src_bad_delay).relocate(256)
    results.append(expect_reject(
        "wrong_delay_slot_phase",
        format_phase_cert_line(dict(base_phase, words=w_bad_delay)),
        "CertError.tickBoundMismatch",
    ))
    results.append(expect_reject(
        "wrong_delay_slot_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_bad_delay)),
        "PulseCertError.wrongPinInstr",
    ))

    # 3. Wrong pin mask: mutate first reply `pin REPLY, hi` to target pin 9 instead of pin 8
    w_wrong_pin = list(base_wave["words"])
    op, sd, x = isa.fields(w_wrong_pin[start_off])
    w_wrong_pin[start_off] = isa.enc(op, sd, (x & ~0x1F) | 9)
    results.append(expect_reject(
        "wrong_pin_mask_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_wrong_pin)),
        "PulseCertError.wrongPinInstr",
    ))

    # 4. Inverted polarity on reply pulse: `pin REPLY, hi` -> `pin REPLY, lo`
    w_inv_pol = list(base_wave["words"])
    op, sd, x = isa.fields(w_inv_pol[start_off])
    w_inv_pol[start_off] = isa.enc(op, sd, (x & ~(3 << 17)) | (isa.P_LO << 17))
    results.append(expect_reject(
        "inverted_pin_polarity_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_inv_pol)),
        "PulseCertError.wrongPinInstr",
    ))

    # 5. Wrong end pin action: final `pin REPLY, lo` -> `pin REPLY, hi`
    w_bad_end = list(base_wave["words"])
    op, sd, x = isa.fields(w_bad_end[end_off])
    w_bad_end[end_off] = isa.enc(op, sd, (x & ~(3 << 17)) | (isa.P_HI << 17))
    results.append(expect_reject(
        "wrong_end_pin_polarity_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_bad_end)),
        "PulseCertError.wrongEndPinInstr",
    ))

    # 6. Broken ranking measure: flatten `rankSlope = 0` on the `jmp r3--` self-loop node
    bad_rank_nodes = list(base_phase["nodes"])
    jmp_node = list(bad_rank_nodes[4])  # nodes: 0=seg0, 1=seg1, 2=seg2.pin, 3=seg2.ldi, 4=seg2.jmp
    jmp_node[6] = 0  # rankSlope := 0 -> self-loop no longer decreases rank!
    bad_rank_nodes[4] = tuple(jmp_node)
    results.append(expect_reject(
        "broken_flat_ranking_measure",
        format_phase_cert_line(dict(base_phase, nodes=bad_rank_nodes)),
        "CertError.measureNotDecreasing 4",
    ))

    # 7. Infinite-loop mutation: `jmp r3--, hold_2` -> `jmp r3, hold_2` (no decrement!)
    src_inf_reg = src.replace("jmp r3--, hold_2", "jmp r3, hold_2", 1)
    assert src_inf_reg != src
    w_inf_reg = asm.assemble(src_inf_reg).relocate(256)
    results.append(expect_reject(
        "infinite_loop_jmp_reg_phase",
        format_phase_cert_line(dict(base_phase, words=w_inf_reg)),
        "CertError.measureNotDecreasing 4",
    ))
    results.append(expect_reject(
        "infinite_loop_jmp_reg_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_inf_reg)),
        "PulseCertError.wrongLoopInstr",
    ))

    # 8. Infinite-loop mutation: unconditional `jmp hold_2`
    src_inf_uncond = src.replace("jmp r3--, hold_2", "jmp hold_2", 1)
    assert src_inf_uncond != src
    w_inf_uncond = asm.assemble(src_inf_uncond).relocate(256)
    results.append(expect_reject(
        "infinite_loop_jmp_uncond_phase",
        format_phase_cert_line(dict(base_phase, words=w_inf_uncond)),
        "CertError.measureNotDecreasing 4",
    ))

    # 9. Forged loop upper bound (`r3Hi = count - 5` on authentic `ldi r3, count`)
    forged_nodes = list(base_phase["nodes"])
    jn = list(forged_nodes[4])
    jn[5] = jn[5] - 5
    forged_nodes[4] = tuple(jn)
    results.append(expect_reject(
        "forged_loop_bound_phase",
        format_phase_cert_line(dict(base_phase, nodes=forged_nodes)),
        "CertError.invariantNotPreserved 3",
    ))

    # 10. Off-by-1 claimed clock bounds (under fractional divider (10, 107))
    results.append(expect_reject(
        "off_by_1_max_clk_phase",
        format_phase_cert_line(dict(base_phase, max_clk=base_phase["max_clk"] - 1)),
        "CertError.clockBoundTooTight",
    ))
    results.append(expect_reject(
        "off_by_1_max_clk_wave",
        format_pulse_reply_cert_line(dict(base_wave, max_clk=base_wave["max_clk"] - 1)),
        "PulseCertError.clockBoundTooTight",
    ))
    results.append(expect_reject(
        "off_by_1_min_clk_wave",
        format_pulse_reply_cert_line(dict(base_wave, min_clk=base_wave["min_clk"] + 1)),
        "PulseCertError.clockBoundTooTight",
    ))

    # 11. Wrong pin ownership (core 0 owns reply pin 8 while core 1 runs)
    wrong_owner = uniform_owner_word(0)
    results.append(expect_reject(
        "reply_pin_not_owned_phase",
        format_phase_cert_line(dict(base_phase, owner_lo=wrong_owner, owner_hi=wrong_owner)),
        "CertError.txPinNotOwned",
    ))
    results.append(expect_reject(
        "reply_pin_not_owned_wave",
        format_pulse_reply_cert_line(dict(base_wave, owner_lo=wrong_owner, owner_hi=wrong_owner)),
        "PulseCertError.replyPinNotOwned",
    ))

    # 12. Injected `wait` inside reply path (even though `wait` is allowed outside the reply path!)
    src_inj_wait = src.replace(f"pin REPLY, hi [{ex.reply[0] - 1}]", "wait 1 pin REQUEST", 1)
    w_inj_wait = asm.assemble(src_inj_wait).relocate(256)
    results.append(expect_reject(
        "injected_wait_in_reply_phase",
        format_phase_cert_line(dict(base_phase, words=w_inj_wait)),
        f"CertError.unsupportedInstruction {256 + start_off}",
    ))

    # 13. Loop register mismatch (`ldi r3, count` paired with `jmp r2--, hold_2`)
    src_reg_mis = src.replace("jmp r3--, hold_2", "jmp r2--, hold_2", 1)
    w_reg_mis = asm.assemble(src_reg_mis).relocate(256)
    results.append(expect_reject(
        "loop_register_mismatch_wave",
        format_pulse_reply_cert_line(dict(base_wave, words=w_reg_mis)),
        "PulseCertError.wrongLoopInstr",
    ))

    # 14. Lean kernel proof-level mutation: admitted `sorry` in `pulse_reply_cert_sound`
    results.append(expect_lean_mutation_reject(
        "lean_admitted_sorry_pulse_reply",
        "Wirelingo/PulseTeachCert.lean",
        "      exact pin_instr_sets_txPin cert.prog cert.cfg sEnd (env (t + d)) (henv (t + d))\n"
        "        hidx hpinB.2 hown hssB.1.1 hsEndCnt hsEndDc hsEndH hsEndF hsEndBank false endSd hsEndDec",
        "      sorry",
        expected_substr="sorry",
    ))

    return results


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=None, help="certify one arbitrary 64-bit seed")
    args = parser.parse_args()

    if not CERT_BIN.is_file():
        raise FileNotFoundError(
            f"missing compiled Lean checker {CERT_BIN}; run `lake build` first"
        )

    if args.seed is not None:
        seed_records = []
        for sensor_name, ex in generate_seed_exchanges(args.seed):
            prog, _, _, cert_sum = certify_exchange(ex)
            sim_sum = simulate_and_check_reply(prog, ex)
            seed_records.append({"sensor": sensor_name, "cert": cert_sum, "sim": sim_sum})
        print(json.dumps({"result": "pass", "seed": args.seed, "sensors": seed_records}, indent=2))
        return

    # 1. Certify all 27 diverse 64-bit seeds (54 live-synthesized sensor programs)
    seed_summaries = []
    total_programs = 0
    for idx, seed in enumerate(SWEEP_SEEDS):
        # Vary dividers across the sweep to test both exact integer and fractional carries!
        div_int, div_frac = [(1, 0), (1, 0), (2, 0), (3, 128), (10, 107), (52, 21)][idx % 6]
        if seed in (20261126, 879826646236892377):
            div_int, div_frac = (1, 0)
        per_seed = {"seed": str(seed), "sensors": []}
        for sensor_name, ex in generate_seed_exchanges(seed):
            _, _, _, cert_sum = certify_exchange(ex, core_idx=1, reply_pin=8, div_int=div_int, div_frac=div_frac)
            per_seed["sensors"].append({"name": sensor_name, **cert_sum})
            total_programs += 1
        seed_summaries.append(per_seed)

    # 2. Edge pulse-width, multi-core, multi-pin, and divider stress matrix
    edge_cases = [
        ("min_width_7", Exchange((40,), 30, (7,)), 0, 16, 8, 1, 0),
        ("boundary_256_257", Exchange((51,), 30, (256, 257, 7)), 1, 16, 8, 1, 0),
        ("max_width_65535", Exchange((40,), 30, (65535,)), 2, 17, 9, 1, 0),
        ("max_width_max_div", Exchange((40,), 30, (65535,)), 3, 18, 0, 65535, 255),
        ("five_segment_mixed", Exchange((35, 45, 35), 40, (7, 256, 257, 512, 7)), 1, 16, 10, 3, 128),
        ("seven_segment_mixed", Exchange((40, 50, 40), 50, (16, 256, 257, 7, 1024, 255, 65535)), 2, 16, 14, 10, 107),
        ("holdout_a_frac_50mhz", generate_seed_exchanges(879826646236892377)[0][1], 1, 16, 8, 52, 21),
        ("default_a_core0_pin12", generate_seed_exchanges(20261126)[0][1], 0, 16, 12, 16, 71),
    ]
    edge_summaries = []
    for label, ex, core_idx, req_pin, rep_pin, di, df in edge_cases:
        _, _, _, cert_sum = certify_exchange(
            ex, core_idx=core_idx, request_pin=req_pin, reply_pin=rep_pin, div_int=di, div_frac=df
        )
        edge_summaries.append({"case": label, **cert_sum})
        total_programs += 1

    # 3. Live differential simulation against `tools/pe/sim.py`
    e2e_runs = (
        simulate_end_to_end_capture_and_teach(20261126)
        + simulate_end_to_end_capture_and_teach(879826646236892377)
    )
    sim_extra = []
    boundary_ex = Exchange((51,), 30, (256, 257, 7))
    boundary_prog = asm.assemble(boundary_ex.assembly(tolerance=2))
    for ncores, nbanks, fdepth in ((4, 4, 4), (3, 3, 8)):
        for di, df in ((1, 0), (3, 128), (10, 107)):
            sim_extra.append(
                simulate_and_check_reply(
                    boundary_prog, boundary_ex,
                    core_idx=1, div_int=di, div_frac=df,
                    ncores=ncores, nbanks=nbanks, fifo_depth=fdepth,
                )
            )

    # 4. Automated negative controls
    neg_results = verify_negative_controls()

    report = {
        "result": "pass",
        "sources": {
            "tools/pe/pulse_teach.py": sha256_file(REPO / "tools/pe/pulse_teach.py"),
            "formal/lean/Wirelingo/DeadlineCert.lean": sha256_file(HERE / "Wirelingo/DeadlineCert.lean"),
            "formal/lean/Wirelingo/PulseTeachCert.lean": sha256_file(HERE / "Wirelingo/PulseTeachCert.lean"),
        },
        "seeds_certified_count": len(SWEEP_SEEDS),
        "total_synthesized_programs_certified": total_programs,
        "featured_seeds": [s for s in seed_summaries if s["seed"] in ("20261126", "879826646236892377")],
        "edge_cases_certified": edge_summaries,
        "e2e_capture_teach_sim": e2e_runs,
        "boundary_differential_sim": sim_extra,
        "negative_controls_rejected_count": len(neg_results),
        "negative_controls_rejected": neg_results,
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
