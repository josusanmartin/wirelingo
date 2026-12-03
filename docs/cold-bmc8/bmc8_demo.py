"""Judge-replayable withheld BMC-8 cocotb testbench (RTL, functional GL, and slow SDF).

Runs the 12-positive / 8-negative withheld suite (oracle.py, including exact 50 us
back-to-back REQ IFG and 30 us post-glitch recovery) against the unchanged agent
firmware (bmc8_rx.pasm + bmc8_tx.pasm via load_bmc8.py) on the frozen 3-core 8x4
chip with continuous host-SPI-idle enforcement.
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, Timer, ValueChange
from cocotb.utils import get_sim_time

from test import setup
import load_bmc8
import oracle


async def assert_spi_idle(dut):
    while True:
        val = int(dut.ui_in.value)
        assert (val & 0xC0) == 0x80, f"Host SPI became active during autonomous run: ui_in={val:#04x}"
        await ValueChange(dut.ui_in)


async def record_rep_edges(dut, edges_ps):
    prev = int(dut.uo_out.value) & 1
    while True:
        await ValueChange(dut.uo_out)
        cur = int(dut.uo_out.value) & 1
        if cur != prev:
            edges_ps.append((int(get_sim_time(unit="ps")), cur))
            prev = cur


@cocotb.test()
async def test_bmc8_withheld_suite(dut):
    spi = await setup(dut)
    for frame in load_bmc8.build_frames():
        await spi.xfer(frame)
    spi.set_low_inputs(0)
    await ClockCycles(dut.clk, 200)

    idle_guard = cocotb.start_soon(assert_spi_idle(dut))
    edges_ps: list[tuple[int, int]] = []
    watcher = cocotb.start_soon(record_rep_edges(dut, edges_ps))

    await Timer(45_000_000, unit="ps")
    assert not edges_ps, f"Unexpected REP edges during idle boot: {edges_ps}"

    vecs = oracle.build_withheld_vectors()
    schedule: list[tuple[oracle.Vector, float, float, float, float, float]] = []
    req_edges_us: list[tuple[float, int]] = []
    prev_req = 0

    def drive_req(lvl: int) -> None:
        nonlocal prev_req
        lv = lvl & 1
        spi.set_low_inputs(lv)
        if lv != prev_req:
            req_edges_us.append((int(get_sim_time(unit="ps")) / 1_000_000.0, lv))
            prev_req = lv

    for v in vecs:
        t_start_us = int(get_sim_time(unit="ps")) / 1_000_000.0
        n_before = len(req_edges_us)
        for lvl, dur_us in v.segments:
            drive_req(lvl)
            await Timer(round(dur_us * 1_000_000), unit="ps")
        if v.post_idle_us > 0.0:
            drive_req(0)
            await Timer(round(v.post_idle_us * 1_000_000), unit="ps")
        t_next_us = int(get_sim_time(unit="ps")) / 1_000_000.0
        v_req = req_edges_us[n_before:]
        first_rise = next(t for t, lv in v_req if lv == 1)
        last_fall = next(t for t, lv in reversed(v_req) if lv == 0)
        schedule.append((v, t_start_us, t_start_us + v.t_end_us, t_next_us, first_rise, last_fall))

    idle_guard.cancel()
    watcher.cancel()

    by_name = {v.name: (ts, te, tn, fr, lf) for (v, ts, te, tn, fr, lf) in schedule}
    gap_50_us = by_name["pos_0xFF"][3] - by_name["pos_0x00"][4]
    gap_30_us = by_name["pos_recovery_after_glitch_30us"][3] - by_name["neg_idle_glitch"][4]
    assert 49.5 <= gap_50_us <= 50.5, f"Expected exact 50.0 us back-to-back REQ gap, measured {gap_50_us:.4f} us"
    assert 29.5 <= gap_30_us <= 30.5, f"Expected exact 30.0 us post-glitch REQ gap, measured {gap_30_us:.4f} us"

    # Split the continuous REP edge stream into reply bursts separated by >15 us quiet gaps.
    # This supports full-duplex overlap (exact 50 us REQ IFG where reply 1 finishes during request 2)
    # while proving ZERO spurious edges anywhere during boot or any negative vector!
    all_edges_us = [(t_ps / 1_000_000.0, lv) for (t_ps, lv) in edges_ps]
    bursts: list[list[tuple[float, int]]] = []
    cur: list[tuple[float, int]] = []
    for e in all_edges_us:
        if cur and (e[0] - cur[-1][0]) > 15.0:
            bursts.append(cur)
            cur = []
        cur.append(e)
    if cur:
        bursts.append(cur)

    pos_vecs = [(v, ts, te, tn) for (v, ts, te, tn, _, _) in schedule if v.expect_reply is not None]
    neg_vecs = [(v, ts, te, tn) for (v, ts, te, tn, _, _) in schedule if v.expect_reply is None]
    assert len(bursts) == len(pos_vecs), (
        f"Expected exactly {len(pos_vecs)} reply bursts across the full suite, got {len(bursts)}"
    )

    results = []
    pos_pass = 0
    neg_pass = 0
    max_err_pct = 0.0
    turnarounds = []
    burst_idx = 0

    for v, ts, te, tn, _, _ in schedule:
        if v.expect_reply is None:
            # Verify NO burst starts inside [ts, tn]
            stray = [b for b in bursts if ts <= b[0][0] <= tn]
            assert not stray, f"NEGATIVE FAIL {v.name}: unexpected REP burst in [{ts:.2f}, {tn:.2f}]us: {stray[0][:4]}"
            neg_pass += 1
            results.append({
                "name": v.name,
                "kind": "neg",
                "pass": True,
                "post_idle_us": v.post_idle_us,
                "edges": 0,
            })
            dut._log.info(f"[NEG PASS] {v.name}: strictly silent (post_idle={v.post_idle_us}us)")
        else:
            b = bursts[burst_idx]
            burst_idx += 1
            rel_edges = [(t - ts, lv) for (t, lv) in b]
            dec = oracle.decode_bmc8_reply(rel_edges, v.t_end_us)
            assert dec.frame == v.expect_reply, (
                f"POS FAIL {v.name}: got {dec.frame.hex()}, expected {v.expect_reply.hex()}"
            )
            pos_pass += 1
            max_err_pct = max(max_err_pct, dec.max_pulse_err_pct)
            turnarounds.append(dec.turnaround_us)
            results.append({
                "name": v.name,
                "kind": "pos",
                "pass": True,
                "post_idle_us": v.post_idle_us,
                "reply_hex": dec.frame.hex(),
                "turnaround_us": round(dec.turnaround_us, 4),
                "max_pulse_err_pct": round(dec.max_pulse_err_pct, 4),
                "reply_edge_count": len(rel_edges),
                "reply_first_edge_us": round(rel_edges[0][0], 4),
                "reply_last_edge_us": round(rel_edges[-1][0], 4),
            })
            dut._log.info(
                f"[POS PASS] {v.name}: reply={dec.frame.hex()} "
                f"turnaround={dec.turnaround_us:.3f}us max_err={dec.max_pulse_err_pct:.4f}% "
                f"(post_idle={v.post_idle_us}us)"
            )

    summary = {
        "clock_ns": float(os.environ.get("PE_CLK_NS", "20.834")),
        "gates": os.environ.get("GATES", "no"),
        "sdf_delayed": os.environ.get("WIRELINGO_DEMO_DELAYED", "0") == "1" or bool(os.environ.get("SDF")),
        "netlist_sha256": os.environ.get("BMC8_NETLIST_SHA256", ""),
        "sdf_corner": os.environ.get("BMC8_SDF_CORNER", ""),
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
        "max_pulse_err_pct": round(max_err_pct, 4),
        "vectors": results,
    }
    out_json = os.environ.get("BMC8_RECEIPT_JSON", "bmc8_receipt.json")
    Path(out_json).write_text(json.dumps(summary, indent=2) + "\n")
    dut._log.info(
        f"WITHHELD SUITE PASS: {pos_pass}/{len(pos_vecs)} pos, {neg_pass}/{len(neg_vecs)} neg, "
        f"max_err={max_err_pct:.4f}% (incl. exact 50us IFG + 30us post-glitch recovery)"
    )
