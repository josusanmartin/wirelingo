"""Cocotb verification of the Autonomous 3-Core Protocol Firewall & Translator
on frozen 50 MHz RTL, ttihp27a functional GL, and authenticated ttihp27a slow-corner SDF.

Loads all 3 core programs strictly over the real 1-bit SPI host port via
load_bridge.build_frames(), then enforces CS_n=1, SCK=0, MOSI=0 continuously
for the entire 17-frame autonomous forwarding window (followed by 6 post-window
diagnostic host SPI reads of core status and counters).

Run on RTL:
    PYTHONPATH=docs/autonomous-bridge:test:tools \\
        make -C test PE_CLK_NS=20 COCOTB_TEST_MODULES=test_bridge_rtl
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import sim
from test import BUILD_ID, CLK_NS, setup

import load_bridge
import vectors

REPO_ROOT = Path(__file__).resolve().parents[2]
CLK_PS = round(CLK_NS * 1000)


async def assert_host_spi_idle(dut):
    """Fail immediately if host CS_n drops, SCK toggles, or MOSI moves during autonomous run."""
    while True:
        val = int(dut.ui_in.value)
        assert (val & 0xE0) == 0x80, (
            f"Host SPI became active during autonomous run: ui_in={val:#04x}"
        )
        await ValueChange(dut.ui_in)


async def record_uo_events(dut, events_ps: list[tuple[int, int]]):
    """Record every change on uo_out[4:0] (CS_n, SCK, MOSI, FW_DROP, CRC_ERR)."""
    prev = int(dut.uo_out.value) & 0x1F
    while True:
        await ValueChange(dut.uo_out)
        cur = int(dut.uo_out.value) & 0x1F
        if cur != prev:
            events_ps.append((int(get_sim_time(unit="ps")), cur))
            prev = cur


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_autonomous_bridge_50mhz(dut):
    assert BUILD_ID == 0x50453303, f"Expected 3-core v0.3 build, got {BUILD_ID:#010x}"
    assert abs(CLK_NS - 20.0) < 0.01, f"Expected 50 MHz clock (20.0 ns), got {CLK_NS}"

    spi = await setup(dut, clock_ns=CLK_NS)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    spi.set_low_inputs(1)  # UART ingress ui[0] idles HIGH
    await ClockCycles(dut.clk, 8)
    assert await spi.read(sim.A_ID) == [BUILD_ID]

    # Load all 3 cores strictly over real 1-bit SPI host frames
    for frame in load_bridge.build_frames():
        await spi.xfer(frame)
    spi._set(spi.MOSI, 0)  # park MOSI LOW alongside CS_n=1, SCK=0 before autonomous run
    await ClockCycles(dut.clk, 40)

    uo_init = int(dut.uo_out.value) & 0x1F
    assert uo_init == 0x01, f"Expected CS_n=1 and SCK/MOSI/audit=0 after boot, got {uo_init:#04x}"

    # Start autonomous forwarding window: host SPI strictly idle throughout!
    t_window_open_ps = int(get_sim_time(unit="ps"))
    events_ps: list[tuple[int, int]] = []
    watchers = [
        cocotb.start_soon(assert_host_spi_idle(dut)),
        cocotb.start_soon(record_uo_events(dut, events_ps)),
    ]

    vecs = vectors.build_adversarial_vectors()
    windows: list[tuple[vectors.BridgeVector, int, int, int, int]] = []

    try:
        # Align cleanly away from rising clk edge (avoids zero-delay race on RTL & matches TB_EXT_DELAY)
        await FallingEdge(dut.clk)
        await Timer(5_000_000, unit="ps")  # 5 us idle boot check
        assert not events_ps, f"Unexpected output edges during idle boot: {events_ps}"

        for v in vecs:
            t_start_ps = int(get_sim_time(unit="ps"))
            segs, stop_center_us, eof_us = vectors.encode_uart_segments(
                v.raw_bytes, bad_stop_byte_idx=v.bad_stop_byte_idx
            )
            for lvl, dur_us in segs:
                spi.set_low_inputs(lvl & 1)
                await Timer(round(dur_us * 1_000_000), unit="ps")
            t_stop_center_ps = t_start_ps + round(stop_center_us * 1_000_000)
            t_eof_ps = t_start_ps + round(eof_us * 1_000_000)
            spi.set_low_inputs(1)
            if v.post_idle_us > 0.0:
                await Timer(round(v.post_idle_us * 1_000_000), unit="ps")
            t_end_ps = int(get_sim_time(unit="ps"))
            windows.append((v, t_start_ps, t_stop_center_ps, t_eof_ps, t_end_ps))

        # Drain tail
        await Timer(20_000_000, unit="ps")
        t_window_close_ps = int(get_sim_time(unit="ps"))
    finally:
        for w in watchers:
            w.cancel()

    host_spi_idle_window_us = round((t_window_close_ps - t_window_open_ps) / 1_000_000.0, 2)

    # Measure real clock-to-pin delay offsets from recorded output transitions
    offsets = [(t - t_clk_rise_ps) % CLK_PS for t, _ in events_ps]
    sdf_delayed = any(o != 0 for o in offsets)
    clk_to_pin_ps = [min(offsets), max(offsets)] if offsets else [0, 0]

    expect_sdf = os.environ.get("BRIDGE_EXPECT_SDF", "0") == "1" or bool(os.environ.get("BRIDGE_RAW_SDF"))
    if expect_sdf:
        assert sdf_delayed, f"SDF-labeled bridge run observed zero clock-to-pin delay: {clk_to_pin_ps}"

    # Decode & verify all SPI Mode 0 egress transactions and audit pulses
    txns = vectors.decode_spi_transactions(events_ps)
    fw_drops = vectors.extract_pulses(events_ps, 3)
    crc_errs = vectors.extract_pulses(events_ps, 4)

    allow_vecs = [w for w in windows if w[0].expect_spi is not None]
    expected_fw_drops = sum(1 for v in vecs if v.expect_fw_drop)
    expected_crc_errs = sum(1 for v in vecs if v.expect_crc_err)

    assert len(txns) == len(allow_vecs), f"Expected {len(allow_vecs)} SPI txns, got {len(txns)}: {txns}"
    assert len(fw_drops) == expected_fw_drops, f"Expected {expected_fw_drops} FW_DROP pulses, got {len(fw_drops)}"
    assert len(crc_errs) == expected_crc_errs, f"Expected {expected_crc_errs} CRC_ERR pulses, got {len(crc_errs)}"

    # Post-window diagnostic health & on-chip counter readback (6 explicit SPI reads after watcher stops)
    for c in range(3):
        st, = await spi.read(sim.core_reg(c, sim.C_STATUS))
        assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core {c} halted/faulted: status={st:#x}"
    fw_pass_reg, = await spi.read(sim.core_reg(1, sim.C_R0 + 2))
    fw_drop_reg, = await spi.read(sim.core_reg(1, sim.C_R0 + 3))
    spi_tx_reg, = await spi.read(sim.core_reg(2, sim.C_R0 + 2))
    assert fw_pass_reg == len(allow_vecs), f"Core 1 FW_PASS_COUNT={fw_pass_reg}, want {len(allow_vecs)}"
    assert fw_drop_reg == expected_fw_drops, f"Core 1 FW_DROP_COUNT={fw_drop_reg}, want {expected_fw_drops}"
    assert spi_tx_reg == len(allow_vecs), f"Core 2 TX_FRAME_COUNT={spi_tx_reg}, want {len(allow_vecs)}"

    # Causal scoreboard attribution: associate egress frames and audit pulses with completed ingress frames
    results, lat_stop_us, lat_eof_us, allow_pass, drop_pass = vectors.score_bridge_run(
        windows, txns, fw_drops, crc_errs
    )

    gates = os.environ.get("GATES", os.environ.get("BRIDGE_GATES", "no"))
    if sdf_delayed:
        default_layer = "gl_slow_sdf_50mhz"
    elif gates == "yes":
        default_layer = "gl_func_50mhz"
    else:
        default_layer = "rtl_50mhz"

    prov = vectors.collect_pdk_provenance(
        REPO_ROOT,
        os.environ.get("PDK_ROOT") if gates == "yes" else None,
        os.environ.get("BRIDGE_RAW_NL"),
        os.environ.get("BRIDGE_RAW_SDF"),
    )

    summary = load_bridge.program_summary()
    receipt = {
        "layer": os.environ.get("BRIDGE_LAYER", default_layer),
        "clock_mhz": 50.0,
        "clock_ns": CLK_NS,
        "gates": gates,
        "sdf_delayed": sdf_delayed,
        "clk_to_pin_ps": clk_to_pin_ps,
        "netlist_sha256": prov.get("netlist_sha256", os.environ.get("BRIDGE_NETLIST_SHA256", "")),
        "sdf_corner": os.environ.get("BRIDGE_SDF_CORNER", ""),
        "sdf_date_zeroed_sha256": prov.get("sdf_date_zeroed_sha256", ""),
        "pdk_revision": prov.get("pdk_revision", ""),
        "pdk_models_sha256": prov.get("pdk_models_sha256", {}),
        "forwarding_mode": "crc_validated_end_of_packet",
        "host_spi_idle_during_forwarding_window": True,
        "host_spi_idle_window_us": host_spi_idle_window_us,
        "post_window_diagnostic_spi_reads": 6,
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
    out_path = os.environ.get("BRIDGE_RECEIPT_OUT")
    if out_path:
        p = Path(out_path)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(receipt, indent=2) + "\n")

    dut._log.info(
        "BRIDGE %s PASS: %d/%d forwarded, %d/%d dropped, EOP latency=%.4f..%.4f us "
        "(EOF: %.4f..%.4f us), SCK=%.4f MHz, MOSI setup/hold=%.2f/%.2f ns, sdf_delayed=%s",
        receipt["layer"],
        allow_pass,
        len(allow_vecs),
        drop_pass,
        len(vecs) - len(allow_vecs),
        receipt["forwarding_stop_center_min_us"],
        receipt["forwarding_stop_center_max_us"],
        receipt["forwarding_eof_min_us"],
        receipt["forwarding_eof_max_us"],
        receipt["spi_margins"]["sck_freq_mhz_min"],
        receipt["spi_margins"]["mosi_setup_min_ns"],
        receipt["spi_margins"]["mosi_hold_min_ns"],
        sdf_delayed,
    )
