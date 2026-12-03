"""Standalone Python cycle-model runner for the 20-vector withheld BMC-8 suite.

Runs the unchanged cold-agent firmware (bmc8_rx.pasm + bmc8_tx.pasm via load_bmc8.py)
against oracle.build_withheld_vectors() on pe.sim.Chip at 48.0 MHz and optionally
writes a JSON receipt.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
sys.path.insert(0, str(REPO_ROOT / "tools"))
sys.path.insert(0, str(HERE))

from pe import sim
from pe.profile import PKG3
import load_bmc8
import oracle


def run_withheld_model() -> dict:
    chip = sim.Chip(
        ncores=PKG3.ncores,
        nbanks=PKG3.nbanks,
        bank_words=PKG3.bank_words,
        fifo_depth=PKG3.fifo_depth,
    )
    load_bmc8.apply_frames(chip, load_bmc8.build_frames())
    for _ in range(200):
        chip.step()

    edges_us: list[tuple[float, int]] = []
    req_edges_us: list[tuple[float, int]] = []
    prev_rep = chip.outputs()[0] & 1
    prev_req = 0
    clk_idx = 0
    cum_us = 0.0

    def step_us(level: int, dur_us: float) -> None:
        nonlocal prev_rep, prev_req, clk_idx, cum_us
        if dur_us <= 0.0:
            return
        lvl = level & 1
        if lvl != prev_req:
            req_edges_us.append((clk_idx / 48.0, lvl))
            prev_req = lvl
        cum_us += dur_us
        target_clk = round(cum_us * 48.0)
        n_clks = max(1, target_clk - clk_idx)
        ui = 0x80 | lvl  # CS_n=1, SCK=0, REQ=level
        for _ in range(n_clks):
            chip.step(ui, 0)
            clk_idx += 1
            cur = chip.outputs()[0] & 1
            if cur != prev_rep:
                edges_us.append((clk_idx / 48.0, cur))
                prev_rep = cur

    step_us(0, 45.0)
    assert not edges_us, f"Unexpected REP edges during idle boot: {edges_us}"

    vecs = oracle.build_withheld_vectors()
    schedule: list[tuple[oracle.Vector, float, float, float, float, float]] = []
    for v in vecs:
        t_start = clk_idx / 48.0
        n_before = len(req_edges_us)
        for lvl, dur in v.segments:
            step_us(lvl, dur)
        if v.post_idle_us > 0.0:
            step_us(0, v.post_idle_us)
        t_next = clk_idx / 48.0
        v_req = req_edges_us[n_before:]
        first_rise = next(t for t, lv in v_req if lv == 1)
        last_fall = next(t for t, lv in reversed(v_req) if lv == 0)
        schedule.append((v, t_start, t_start + v.t_end_us, t_next, first_rise, last_fall))

    by_name = {v.name: (ts, te, tn, fr, lf) for (v, ts, te, tn, fr, lf) in schedule}
    gap_50_us = by_name["pos_0xFF"][3] - by_name["pos_0x00"][4]
    gap_30_us = by_name["pos_recovery_after_glitch_30us"][3] - by_name["neg_idle_glitch"][4]
    assert 49.5 <= gap_50_us <= 50.5, f"Expected exact 50.0 us back-to-back REQ gap, measured {gap_50_us:.4f} us"
    assert 29.5 <= gap_30_us <= 30.5, f"Expected exact 30.0 us post-glitch REQ gap, measured {gap_30_us:.4f} us"

    bursts: list[list[tuple[float, int]]] = []
    cur: list[tuple[float, int]] = []
    for e in edges_us:
        if cur and (e[0] - cur[-1][0]) > 15.0:
            bursts.append(cur)
            cur = []
        cur.append(e)
    if cur:
        bursts.append(cur)

    pos_vecs = [(v, ts, te, tn) for (v, ts, te, tn, _, _) in schedule if v.expect_reply is not None]
    neg_vecs = [(v, ts, te, tn) for (v, ts, te, tn, _, _) in schedule if v.expect_reply is None]
    assert len(bursts) == len(pos_vecs), f"Expected {len(pos_vecs)} bursts, got {len(bursts)}"

    results = []
    turnarounds = []
    max_err = 0.0
    pos_pass = 0
    neg_pass = 0
    bidx = 0
    for v, ts, te, tn, _, _ in schedule:
        if v.expect_reply is None:
            stray = [b for b in bursts if ts <= b[0][0] <= tn]
            assert not stray, f"NEGATIVE FAIL {v.name}: unexpected burst in [{ts:.2f}, {tn:.2f}]us"
            neg_pass += 1
            results.append({"name": v.name, "kind": "neg", "pass": True, "post_idle_us": v.post_idle_us, "edges": 0})
        else:
            b = bursts[bidx]
            bidx += 1
            rel = [(t - ts, lv) for (t, lv) in b]
            dec = oracle.decode_bmc8_reply(rel, v.t_end_us)
            assert dec.frame == v.expect_reply, f"POS FAIL {v.name}: {dec.frame.hex()} != {v.expect_reply.hex()}"
            pos_pass += 1
            turnarounds.append(dec.turnaround_us)
            max_err = max(max_err, dec.max_pulse_err_pct)
            results.append({
                "name": v.name,
                "kind": "pos",
                "pass": True,
                "post_idle_us": v.post_idle_us,
                "reply_hex": dec.frame.hex(),
                "turnaround_us": round(dec.turnaround_us, 4),
                "max_pulse_err_pct": round(dec.max_pulse_err_pct, 4),
                "reply_edge_count": len(rel),
            })

    return {
        "layer": "python_cycle_model",
        "clock_mhz": 48.0,
        "pos_pass": pos_pass,
        "pos_total": len(pos_vecs),
        "neg_pass": neg_pass,
        "neg_total": len(neg_vecs),
        "back_to_back_req_gap_us": round(gap_50_us, 4),
        "glitch_recovery_req_gap_us": round(gap_30_us, 4),
        "back_to_back_50us_checked": bool(49.5 <= gap_50_us <= 50.5),
        "glitch_30us_recovery_checked": bool(29.5 <= gap_30_us <= 30.5),
        "turnaround_min_us": round(min(turnarounds), 4),
        "turnaround_max_us": round(max(turnarounds), 4),
        "max_pulse_err_pct": round(max_err, 4),
        "vectors": results,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, help="Optional path to write JSON receipt")
    args = ap.parse_args()
    summary = run_withheld_model()
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(summary, indent=2) + "\n")
    print(
        f"BMC-8 model withheld suite PASS: {summary['pos_pass']}/{summary['pos_total']} pos, "
        f"{summary['neg_pass']}/{summary['neg_total']} neg, "
        f"turnaround {summary['turnaround_min_us']:.4f}–{summary['turnaround_max_us']:.4f} us, "
        f"max_err={summary['max_pulse_err_pct']:.4f}%"
    )


if __name__ == "__main__":
    main()
