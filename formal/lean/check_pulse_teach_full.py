#!/usr/bin/env python3
"""Whole-program Lean 4 kernel-verified certification of `tools/pe/pulse_teach.py`
firmware (`Wirelingo.PulseTeachFull`, standard Lean axioms only, 0 `sorryAx`).

Checks performed:
1. 64 real live `Exchange.assembly(...)` programs certified end-to-end (entry
   `pin REPLY, lo`, idle low-qualifier, rising-edge sync, all `m` 10-word
   `[lo, hi]` request interval matchers incl. BOTH short `ALU CMP imm13` and
   wide `CMPW imm16`, 3-word turnaround guard, reply pulse waveform segments,
   return-to-LOW, and trailing `jmp idle`):
   - 27 diverse 64-bit seeds (= 54 sensor exchanges from `check_pulse_teach.SWEEP_SEEDS`,
     including default `20261126` and holdout `879826646236892377`).
   - 10 boundary & stress exchanges: wide `CMPW` windows (`10000`, `65500`,
     max legal `hi = 65520`), min legal `lo = 16` (`tol = 0`), min/max legal
     turnaround (`16`, `65535`), 1/3/5/7-interval requests, mixed short & long
     replies (`w = 7, 256, 257, 65535`), shipping cores `0..2`, diverse pins
     (`request_pin ∈ {0, 7, 16, 20}`, `reply_pin ∈ {1, 8, 9, 14}`), and
     fractional dividers `(3, 128)` and `(10, 107)`.
2. Live cycle-accurate differential simulation against `tools/pe/sim.py`
   (shipping `ttihp27a` `3c3b8f` profile, `fifo_depth = 8`):
   - Exact **accept** at nominal widths, exact lower bound `w = lo`, exact upper
     bound `w = hi`, AND `tcnt` initialized to `0xFFF0` (wrapping across
     `0xFFFF -> 0x0000` mid-request!), confirming `replyPin == 0` on EVERY clock
     before `edgeM + turnaround`, exact reply entry tick, exact glitch-free reply
     waveform, and clean return to `idle`.
   - Exact **strict silent rejection** (`replyPin == 0` on EVERY single clock!)
     across: idle-qualifier glitch (`g = 0`, `g = quiet - 1`), too-short pulse
     (`lo - 1` on interval 0 and interval 1), too-long pulse (`hi + 1` on
     interval 0 and interval 1), missing edge / timeout, turnaround guard glitch
     (`edgeM + 10` and `edgeM + turnaround - 2`), plus wide `CMPW` (`w = 10000`,
     accept `9998`/`10002`, silent reject `9997`/`10003`).
3. 14 automated tampered CLI negative controls proving `.lake/build/bin/pulse_full_cert_check`
   rejects any broken entry/prefix/window/anti-aliasing/turnaround/reply/return word.
"""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tools"))
sys.path.insert(0, str(HERE))

from pe import asm, host, isa, sim  # noqa: E402
from pe.profile import Profile  # noqa: E402
from pe.pulse_teach import Exchange  # noqa: E402
import check_pulse_teach as cpt  # noqa: E402

BIN = HERE / ".lake/build/bin/pulse_full_cert_check"


def run_cli(line: str) -> tuple[int, str]:
    res = subprocess.run(
        [str(BIN)], input=line + "\n", text=True, capture_output=True, check=False, timeout=30
    )
    return res.returncode, res.stdout.strip()


def build_full_cert(
    ex: Exchange,
    *,
    tolerance: int = 2,
    core_idx: int = 1,
    request_pin: int = 16,
    reply_pin: int = 8,
    div_int: int = 1,
    div_frac: int = 0,
    fifo_depth: int = 8,
) -> tuple[asm.Program, dict]:
    src = ex.assembly(tolerance=tolerance, request_pin=request_pin, reply_pin=reply_pin)
    prog = asm.assemble(src)
    base = core_idx * 256
    words = prog.relocate(base)
    start_off, end_off = cpt.locate_reply_bounds(prog, ex, reply_pin)
    owner = cpt.uniform_owner_word(core_idx)
    tot = sum(ex.reply)
    wins = [(w - tolerance, w + tolerance) for w in ex.request]
    segs = [(0 if i % 2 else 1, w) for i, w in enumerate(ex.reply)]
    cert = dict(
        core_idx=core_idx,
        entry=base,
        wrap_bottom=base + prog.wrap_bottom,
        wrap_top=base + prog.wrap_top,
        div_int=div_int,
        div_frac=div_frac,
        out_base=0,
        out_count=0,
        side_base=0,
        side_count=0,
        side_opt=0,
        side_pindir=0,
        out_shr=0,
        autopull=0,
        pull_thresh=0,
        fifo_depth=fifo_depth,
        tx_pin=reply_pin,
        owner_lo=owner,
        owner_hi=owner,
        request_pin=request_pin,
        reply_pin=reply_pin,
        quiet_ticks=ex.quiet_ticks(tolerance),
        turnaround=ex.turnaround,
        reply_start_pc=base + start_off,
        reply_end_pc=base + end_off,
        total_reply_ticks=tot,
        min_reply_clk=cpt.tick_to_clk_min(div_int, div_frac, tot),
        max_reply_clk=cpt.tick_to_clk_max(div_int, div_frac, tot),
        words=words,
        wins=wins,
        segs=segs,
    )
    return prog, cert


def format_full_cert(c: dict) -> str:
    hdr = [
        c["core_idx"], c["entry"], c["wrap_bottom"], c["wrap_top"],
        c["div_int"], c["div_frac"],
        c["out_base"], c["out_count"], c["side_base"], c["side_count"],
        c["side_opt"], c["side_pindir"],
        c["out_shr"], c["autopull"], c["pull_thresh"], c["fifo_depth"],
        c["tx_pin"], c["owner_lo"], c["owner_hi"],
        c["request_pin"], c["reply_pin"], c["quiet_ticks"], c["turnaround"],
        c["reply_start_pc"], c["reply_end_pc"],
        c["total_reply_ticks"], c["min_reply_clk"], c["max_reply_clk"],
        len(c["words"]),
    ]
    toks = ["PULSE_FULL_CERT"] + [str(x) for x in hdr] + [str(w) for w in c["words"]]
    toks.append(str(len(c["wins"])))
    for lo, hi in c["wins"]:
        toks.extend([str(lo), str(hi)])
    toks.append(str(len(c["segs"])))
    for lvl, w in c["segs"]:
        toks.extend([str(lvl), str(w)])
    return " ".join(toks)


def accept_cert(label: str, c: dict) -> None:
    rc, out = run_cli(format_full_cert(c))
    exp = (
        f"ACCEPT wins={len(c['wins'])} segs={len(c['segs'])} "
        f"replyTicks={c['total_reply_ticks']} minClk={c['min_reply_clk']} maxClk={c['max_reply_clk']}"
    )
    if rc != 0 or out != exp:
        raise AssertionError(f"{label}: expected {exp!r}, got rc={rc} out={out!r}")


def reject_cert(label: str, c: dict, substr: str) -> None:
    rc, out = run_cli(format_full_cert(c))
    if rc != 1 or not out.startswith("REJECT ") or substr not in out:
        raise AssertionError(f"neg {label}: expected REJECT ...{substr}..., got rc={rc} out={out!r}")


def setup_chip(prog: asm.Program, *, core_idx: int = 1, reply_pin: int = 8, init_tcnt: int = 0) -> sim.Chip:
    chip = sim.Chip(ncores=3, nbanks=3, fifo_depth=8)
    prof = Profile("ttihp27a-full", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
    writes = host.load_program(core_idx, prog, profile=prof, clkdiv=1 << 8)
    writes += host.pin_owner_writes({reply_pin: core_idx}, profile=prof)
    writes += host.start_writes(1 << core_idx)
    # Bypass 2-flop input synchronizer so ui_in corresponds directly to sampled core tick input.
    writes.append((sim.A_SYNCBYP, 0xFFFF_FFFF))
    for addr, data in writes:
        chip.step(we=True, addr=addr, wdata=data)
    chip.cores[core_idx].tcnt = init_tcnt
    return chip


def run_trace_sim(
    prog: asm.Program,
    req_seq: list[int],
    *,
    core_idx: int = 1,
    request_pin: int = 16,
    reply_pin: int = 8,
    init_tcnt: int = 0,
) -> tuple[list[int], list[int]]:
    chip = setup_chip(prog, core_idx=core_idx, reply_pin=reply_pin, init_tcnt=init_tcnt)
    core = chip.cores[core_idx]
    req_bit = 1 << (request_pin - 16)
    rep_bit = 1 << reply_pin
    pcs: list[int] = []
    reps: list[int] = []
    for lvl in req_seq:
        pcs.append(core.pc)
        chip.step(ui_in=req_bit if lvl else 0)
        reps.append(1 if (chip.pin_out & rep_bit) else 0)
    return pcs, reps


def check_live_sim_accept(
    label: str, ex: Exchange, widths: tuple[int, ...], *, tol: int = 2, init_tcnt: int = 0
) -> None:
    prog, cert = build_full_cert(ex, tolerance=tol)
    quiet = ex.quiet_ticks(tol)
    base = 256
    # tick 0: entry pin REPLY, lo -> tick 1: idle (low) -> tick 2: ldi -> tick 3..2+quiet: wait 1 timeout
    # -> tick 3+quiet: jmp !t -> tick 4+quiet: wait 1 (rise at e0 = 4+quiet+gap)
    gap = 3
    e0 = 1 + 3 + quiet + gap
    req = [0] * e0
    for i, w in enumerate(widths):
        req.extend([1 if i % 2 == 0 else 0] * w)
    eM = len(req)
    tot = sum(ex.reply)
    req.extend([0] * (ex.turnaround + tot + 6))
    pcs, reps = run_trace_sim(prog, req, init_tcnt=init_tcnt)
    # With SYNC_BYPASS=1, `sim.Chip.step(ui_in=...)` delivers `ui_in` to `pins_in`
    # 1 cycle later (matching `src/pe_chip.sv`'s input sampler), so observed edges
    # are shifted by +1 clock (`eM_seen = eM + 1`).
    t_rep = eM + 1 + ex.turnaround
    assert pcs[t_rep] == cert["reply_start_pc"], f"{label}: pc[{t_rep}]={pcs[t_rep]} != {cert['reply_start_pc']}"
    assert all(r == 0 for r in reps[:t_rep]), f"{label}: non-silent before reply entry!"
    pos = t_rep
    for idx, w in enumerate(ex.reply):
        want = 0 if idx % 2 else 1
        assert all(reps[pos + k] == want for k in range(w)), f"{label}: reply seg {idx} mismatch"
        pos += w
    assert reps[pos] == 0, f"{label}: return-to-LOW mismatch"
    assert pcs[pos + 2] == base + 1 and reps[pos + 1] == 0, f"{label}: return to idle mismatch"


def check_live_sim_silent(label: str, ex: Exchange, req: list[int], *, tol: int = 2, init_tcnt: int = 0) -> None:
    prog, cert = build_full_cert(ex, tolerance=tol)
    pcs, reps = run_trace_sim(prog, req, init_tcnt=init_tcnt)
    assert all(r == 0 for r in reps), f"{label}: expected strict silence, saw HIGH pulse!"
    assert cert["reply_start_pc"] not in pcs, f"{label}: unexpectedly reached reply_start_pc!"


def main() -> int:
    if not BIN.is_file():
        raise SystemExit(f"missing {BIN}; run `lake build pulse_full_cert_check`")

    # 1a. 27 diverse 64-bit seeds = 54 live pulse_teach sensor programs
    certified = 0
    for seed in cpt.SWEEP_SEEDS:
        for name, ex in cpt.generate_seed_exchanges(seed):
            _, cert = build_full_cert(ex, tolerance=2, core_idx=1, request_pin=16, reply_pin=8)
            accept_cert(f"seed={seed}:{name}", cert)
            certified += 1

    # 1b. 10 boundary, CMPW (imm16 >= 8192), core, pin & fractional-divider stress cases
    stress = [
        ("cmpw_10000", Exchange((10000, 12000, 9000), 30, (20, 300, 15)), dict(tolerance=2)),
        ("cmpw_max_65520", Exchange((65518,), 24, (7, 256, 257)), dict(tolerance=2)),
        ("min_win_16_tol0", Exchange((16, 16, 16), 16, (7,)), dict(tolerance=0)),
        ("max_turn_65535", Exchange((40, 30, 50), 65535, (65535,)), dict(tolerance=2)),
        ("req_5seg_mixed", Exchange((20, 25, 30, 35, 40), 22, (10, 260, 12, 500, 8)), dict(tolerance=2)),
        ("req_7seg_cmpw", Exchange((20, 8192, 8191, 16384, 32768, 25, 50), 40, (15, 15, 15)), dict(tolerance=1)),
        ("core0_pin0_1", Exchange((45, 30, 60), 28, (32, 32, 32)), dict(core_idx=0, request_pin=0, reply_pin=1)),
        ("core2_pin7_14", Exchange((55, 40, 35), 25, (100, 400, 20)), dict(core_idx=2, request_pin=7, reply_pin=14)),
        ("frac_3_128", Exchange((36, 28, 44), 24, (18, 280, 9)), dict(request_pin=20, reply_pin=9, div_int=3, div_frac=128)),
        ("frac_10_107", Exchange((48, 32, 64), 32, (256, 257, 64)), dict(div_int=10, div_frac=107)),
    ]
    cmpw_seen = 0
    for label, ex, kw in stress:
        prog, cert = build_full_cert(ex, **kw)
        for w in prog.words:
            op, _, x = isa.fields(w)
            if op == 8 and ((x >> 18) & 1) == 1:
                cmpw_seen += 1
        accept_cert(label, cert)
        certified += 1
    assert cmpw_seen >= 10, f"expected >=10 CMPW instructions verified, got {cmpw_seen}"

    # 2. Live 3c3b8f cycle-model simulation: accept (incl. 16-bit tcnt wrap!) + silent reject
    ex3 = Exchange((40, 30, 50), 28, (25, 300, 15))
    tol = 2
    quiet = ex3.quiet_ticks(tol)
    sim_ok = 0
    check_live_sim_accept("nom", ex3, (40, 30, 50)); sim_ok += 1
    check_live_sim_accept("all_lo", ex3, (38, 28, 48)); sim_ok += 1
    check_live_sim_accept("all_hi", ex3, (42, 32, 52)); sim_ok += 1
    check_live_sim_accept("tcnt_wrap_fff0", ex3, (40, 30, 50), init_tcnt=0xFFF0); sim_ok += 1
    check_live_sim_accept("tcnt_wrap_fffe", ex3, (38, 32, 48), init_tcnt=0xFFFE); sim_ok += 1

    # Idle-qualifier glitches (g=0 and g=quiet-1)
    for g in (0, quiet - 1):
        seq = [0] * (1 + 2 + g) + [1] + [0] * 120
        check_live_sim_silent(f"idle_glitch_{g}", ex3, seq); sim_ok += 1

    def make_req_seq(widths: tuple[int, ...], tail_extra: list[int] | None = None) -> list[int]:
        s = [0] * (1 + 3 + quiet + 3)
        for i, w in enumerate(widths):
            s.extend([1 if i % 2 == 0 else 0] * w)
        s.extend(tail_extra if tail_extra is not None else [0] * (ex3.turnaround + sum(ex3.reply) + 40))
        return s

    # Too-short, too-long, timeout
    check_live_sim_silent("short_i0", ex3, make_req_seq((37, 30, 50))); sim_ok += 1
    check_live_sim_silent("short_i1", ex3, make_req_seq((40, 27, 50))); sim_ok += 1
    check_live_sim_silent("short_i2", ex3, make_req_seq((40, 30, 47))); sim_ok += 1
    check_live_sim_silent("long_i0", ex3, make_req_seq((43, 30, 50))); sim_ok += 1
    check_live_sim_silent("long_i1", ex3, make_req_seq((40, 33, 50))); sim_ok += 1
    check_live_sim_silent("long_i2", ex3, make_req_seq((40, 30, 53))); sim_ok += 1
    check_live_sim_silent("timeout_i0", ex3, make_req_seq((90,))); sim_ok += 1
    check_live_sim_silent("timeout_i1", ex3, make_req_seq((40, 80))); sim_ok += 1
    # Turnaround guard glitches (at edgeM + 10 and edgeM + turnaround - 2)
    for g_off in (10, ex3.turnaround - 2):
        tail = [0] * g_off + [1] + [0] * (ex3.turnaround + sum(ex3.reply) + 40)
        check_live_sim_silent(f"turn_glitch_{g_off}", ex3, make_req_seq((40, 30, 50), tail)); sim_ok += 1

    # Wide CMPW live sim (lo=9998, hi=10002)
    ex_w = Exchange((10000,), 24, (12,))
    check_live_sim_accept("cmpw_lo", ex_w, (9998,), init_tcnt=0xF000); sim_ok += 1
    check_live_sim_accept("cmpw_hi", ex_w, (10002,), init_tcnt=0xF000); sim_ok += 1
    qw = ex_w.quiet_ticks(2)
    check_live_sim_silent("cmpw_short", ex_w, [0] * (1 + 3 + qw + 2) + [1] * 9997 + [0] * 120); sim_ok += 1
    check_live_sim_silent("cmpw_long", ex_w, [0] * (1 + 3 + qw + 2) + [1] * 10003 + [0] * 120); sim_ok += 1

    # 3. 14 automated tampered CLI negative controls
    _, base_c = build_full_cert(ex3, tolerance=2)
    def mut_words(idx: int, val: int) -> dict:
        c = dict(base_c); ws = list(c["words"]); ws[idx] = val; c["words"] = ws; return c

    neg = 0
    reject_cert("entry_pin_hi", mut_words(0, base_c["words"][0] ^ (1 << 17)), "wrongPrefixInstr"); neg += 1
    reject_cert("idle_wait_pol", mut_words(1, base_c["words"][1] ^ (1 << 16)), "wrongPrefixInstr"); neg += 1
    reject_cert("wrong_quiet", dict(base_c, quiet_ticks=base_c["quiet_ticks"] + 1), "wrongPrefixInstr"); neg += 1
    reject_cert("wrong_lo", dict(base_c, wins=[(39, 42)] + base_c["wins"][1:]), "wrongPrefixInstr"); neg += 1
    reject_cert("wrong_hi", dict(base_c, wins=[(38, 43)] + base_c["wins"][1:]), "wrongPrefixInstr"); neg += 1
    reject_cert("hi_antialias_65521", dict(base_c, wins=[(38, 65521)] + base_c["wins"][1:]), "invalidReqWindow"); neg += 1
    reject_cert("lo_too_small_15", dict(base_c, wins=[(15, 42)] + base_c["wins"][1:]), "invalidReqWindow"); neg += 1
    reject_cert("bad_jmp_t_target", mut_words(10, base_c["words"][10] + 1), "wrongPrefixInstr"); neg += 1
    reject_cert("bad_jmp_c_target", mut_words(14, base_c["words"][14] + 1), "wrongPrefixInstr"); neg += 1
    reject_cert("bad_turnaround", dict(base_c, turnaround=base_c["turnaround"] + 1), "wrongPrefixInstr"); neg += 1
    reject_cert("bad_turn_jmp", mut_words(39, base_c["words"][39] + 1), "wrongPrefixInstr"); neg += 1
    reject_cert("bad_reply_pol", mut_words(40, base_c["words"][40] ^ (1 << 17)), "replyCertFailed"); neg += 1
    reject_cert("bad_return_jmp", mut_words(len(base_c["words"]) - 1, base_c["words"][-1] + 1), "wrongReturnJmpInstr"); neg += 1
    reject_cert("same_pins", dict(base_c, request_pin=8, reply_pin=8), "pinsMustDiffer"); neg += 1

    print(
        f"PASS: {certified}/64 whole-program pulse_teach certificates ACCEPTED by Lean 4 "
        f"({cmpw_seen} CMPW imm16 words), {sim_ok}/{sim_ok} live 3c3b8f accept/silent-reject "
        f"sim traces matched (incl. 16-bit tcnt wraparound), {neg}/{neg} negative controls rejected"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
