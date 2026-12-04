"""Standalone Python cycle-model runner for the Autonomous 3-Core Protocol Firewall & Translator.

Runs all 3 cores simultaneously on pe.sim.Chip at 50.0 MHz with ZERO host SPI
activity during the forwarding window, verifies the 17-frame adversarial test suite
(including malformed stop-bit framing error and zero-gap allowed -> rejected boundary),
measures CRC-validated end-of-packet forwarding latency and SPI Mode 0 timing margins,
and optionally writes a JSON receipt.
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
import load_bridge
import vectors


def run_model_suite() -> dict:
    chip = sim.Chip(
        ncores=PKG3.ncores,
        nbanks=PKG3.nbanks,
        bank_words=PKG3.bank_words,
        fifo_depth=PKG3.fifo_depth,
    )
    load_bridge.apply_frames(chip, load_bridge.build_frames())

    # Boot settle with UART idle HIGH (ui0=1) and host SPI strictly idle (CS_n=1, SCK=0)
    for _ in range(100):
        chip.step(0x81, 0)

    uo0_init = chip.outputs()[0] & 0x1F
    assert uo0_init == 0x01, f"Expected CS_n=1 and all other outputs 0 after boot, got {uo0_init:#04x}"

    clk_ps = 20_000  # 50.0 MHz -> 20.0 ns = 20,000 ps
    clk_idx = 0
    events_ps: list[tuple[int, int]] = []
    prev_uo = uo0_init

    def step_us(level: int, dur_us: float) -> None:
        nonlocal clk_idx, prev_uo
        n_clks = round(dur_us * 50.0)
        ui = 0x80 | (level & 1)  # CS_n=1, SCK=0, MOSI=0, ui0=level
        for _ in range(n_clks):
            chip.step(ui, 0)
            clk_idx += 1
            cur = chip.outputs()[0] & 0x1F
            if cur != prev_uo:
                events_ps.append((clk_idx * clk_ps, cur))
                prev_uo = cur

    t_window_open_ps = clk_idx * clk_ps
    step_us(1, 5.0)
    assert not events_ps, f"Unexpected output transitions during idle boot: {events_ps}"

    vecs = vectors.build_adversarial_vectors()
    windows: list[tuple[vectors.BridgeVector, int, int, int, int]] = []

    for v in vecs:
        t_start_ps = clk_idx * clk_ps
        segs, stop_center_us, eof_us = vectors.encode_uart_segments(
            v.raw_bytes, bad_stop_byte_idx=v.bad_stop_byte_idx
        )
        for lvl, dur in segs:
            step_us(lvl, dur)
        t_stop_center_ps = t_start_ps + round(stop_center_us * 1_000_000)
        t_eof_ps = t_start_ps + round(eof_us * 1_000_000)
        if v.post_idle_us > 0.0:
            step_us(1, v.post_idle_us)
        t_window_end_ps = clk_idx * clk_ps
        windows.append((v, t_start_ps, t_stop_center_ps, t_eof_ps, t_window_end_ps))

    # Drain tail
    step_us(1, 20.0)
    host_spi_idle_window_us = round((clk_idx * clk_ps - t_window_open_ps) / 1_000_000.0, 2)

    txns = vectors.decode_spi_transactions(events_ps)
    fw_drops = vectors.extract_pulses(events_ps, 3)
    crc_errs = vectors.extract_pulses(events_ps, 4)

    allow_vecs = [w for w in windows if w[0].expect_spi is not None]
    assert len(txns) == len(allow_vecs), f"Expected {len(allow_vecs)} SPI txns, got {len(txns)}: {txns}"

    expected_fw_drops = sum(1 for v in vecs if v.expect_fw_drop)
    expected_crc_errs = sum(1 for v in vecs if v.expect_crc_err)
    assert len(fw_drops) == expected_fw_drops, f"Expected {expected_fw_drops} FW_DROP pulses, got {len(fw_drops)}"
    assert len(crc_errs) == expected_crc_errs, f"Expected {expected_crc_errs} CRC_ERR pulses, got {len(crc_errs)}"

    # Verify post-run on-chip registers & core health
    for c in range(3):
        st = chip.cores[c].status()
        assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core {c} halted/faulted: status={st:#x}"
    fw_pass_reg = chip.cores[1].r[2]
    fw_drop_reg = chip.cores[1].r[3]
    spi_tx_reg = chip.cores[2].r[2]
    assert fw_pass_reg == len(allow_vecs), f"Core 1 FW_PASS_COUNT={fw_pass_reg}, want {len(allow_vecs)}"
    assert fw_drop_reg == expected_fw_drops, f"Core 1 FW_DROP_COUNT={fw_drop_reg}, want {expected_fw_drops}"
    assert spi_tx_reg == len(allow_vecs), f"Core 2 TX_FRAME_COUNT={spi_tx_reg}, want {len(allow_vecs)}"

    # Causal scoreboard attribution: associate egress frames and audit pulses with completed ingress frames
    results, lat_stop_us, lat_eof_us, allow_pass, drop_pass = vectors.score_bridge_run(
        windows, txns, fw_drops, crc_errs
    )

    summary = load_bridge.program_summary()
    return {
        "layer": "python_cycle_model",
        "clock_mhz": 50.0,
        "clock_ns": 20.0,
        "forwarding_mode": "crc_validated_end_of_packet",
        "host_spi_idle_during_forwarding_window": True,
        "host_spi_idle_window_us": host_spi_idle_window_us,
        "post_window_diagnostic_spi_reads": 0,
        "firmware_words": {
            "core0_ingress": summary["programs"][0]["words"],
            "core1_firewall": summary["programs"][1]["words"],
            "core2_egress": summary["programs"][2]["words"],
            "total": summary["total_words"],
        },
        "allow_pass": allow_pass,
        "allow_total": len(allow_vecs),
        "drop_pass": drop_pass,
        "drop_total": len(vecs) - len(allow_vecs),
        "counters": {
            "core1_fw_pass": fw_pass_reg,
            "core1_fw_drop": fw_drop_reg,
            "core2_spi_tx": spi_tx_reg,
            "fw_drop_pulses": len(fw_drops),
            "crc_err_pulses": len(crc_errs),
        },
        "forwarding_stop_center_min_us": round(min(lat_stop_us), 4),
        "forwarding_stop_center_max_us": round(max(lat_stop_us), 4),
        "forwarding_eof_min_us": round(min(lat_eof_us), 4),
        "forwarding_eof_max_us": round(max(lat_eof_us), 4),
        "spi_margins": {
            "sck_freq_mhz_min": round(min(t["sck_freq_mhz"] for t in txns), 4),
            "sck_freq_mhz_max": round(max(t["sck_freq_mhz"] for t in txns), 4),
            "sck_high_min_ns": round(min(t["sck_high_min_ns"] for t in txns), 3),
            "sck_low_min_ns": round(min(t["sck_low_min_ns"] for t in txns), 3),
            "mosi_setup_min_ns": round(min(t["mosi_setup_min_ns"] for t in txns), 3),
            "mosi_hold_min_ns": round(min(t["mosi_hold_min_ns"] for t in txns), 3),
            "cs_setup_min_ns": round(min(t["cs_setup_ns"] for t in txns), 3),
            "cs_hold_min_ns": round(min(t["cs_hold_ns"] for t in txns), 3),
        },
        "vectors": results,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, help="Optional path to write JSON receipt")
    args = ap.parse_args()
    receipt = run_model_suite()
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(receipt, indent=2) + "\n")
    print(
        f"Autonomous 3-Core Bridge model PASS: "
        f"{receipt['allow_pass']}/{receipt['allow_total']} forwarded, "
        f"{receipt['drop_pass']}/{receipt['drop_total']} dropped (0 stray SPI), "
        f"EOP latency {receipt['forwarding_stop_center_min_us']:.4f}–{receipt['forwarding_stop_center_max_us']:.4f} us from stop-bit center "
        f"({receipt['forwarding_eof_min_us']:.4f}–{receipt['forwarding_eof_max_us']:.4f} us from EOF), "
        f"SPI SCK={receipt['spi_margins']['sck_freq_mhz_min']:.3f} MHz, "
        f"MOSI setup/hold={receipt['spi_margins']['mosi_setup_min_ns']:.1f}/{receipt['spi_margins']['mosi_hold_min_ns']:.1f} ns, "
        f"words={receipt['firmware_words']['total']}"
    )


if __name__ == "__main__":
    main()
