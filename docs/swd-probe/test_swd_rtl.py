"""Cocotb verification of the SWD ARM Cortex-M Debug Probe (firmware/swd_probe.pasm)
on frozen 50 MHz RTL, ttihp27a functional GL, and authenticated ttihp27a slow-corner SDF.

Drives firmware/swd_probe.pasm over the real 1-bit SPI host port against a
cycle-accurate ARM ADIv5.2 SW-DP + AHB-AP target responder on uio[2]=SWCLK,
uio[3]=SWDIO (with external pull-up and TB_EXT_DELAY=4 ns on slow SDF).
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, First, RisingEdge, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, profile, sim
from test import BUILD_ID, CLK_NS, Ext, setup

import swd_protocol as swd

REPO_ROOT = Path(__file__).resolve().parents[2]
FW = REPO_ROOT / "firmware" / "swd_probe.pasm"
CLKDIV = 3 << 8  # 3 clocks/tick * 4 ticks/SWCLK = 12 clocks/SWCLK = 4.167 MHz at 50 MHz
CLK_PS = round(CLK_NS * 1000)


class CocotbSwdProbe:
    def __init__(self, dut, spi):
        self.dut = dut
        self.spi = spi
        self.fifo = sim.core_reg(0, sim.C_FIFO)
        self.stat = sim.core_reg(0, sim.C_STATUS)

    async def write_bits(self, n: int, value: int) -> None:
        words = [n - 1]
        for i in range(0, n, 32):
            words.append((value >> i) & 0xFFFFFFFF)
        assert len(words) <= 8, "write_bits burst exceeds 8-deep TX FIFO"
        await self.spi.write(self.fifo, words, fixed=True)
        # Wait for the wire transfer (~12 clocks/bit + setup/align) before polling completion
        await ClockCycles(self.dut.clk, max(24, n * 12 + 30))
        for _ in range(500):
            st, = await self.spi.read(self.stat)
            assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core 0 halted/faulted: {st:#x}"
            if ((st >> 4) & 15) >= 1:
                got = await self.spi.read(self.fifo, 1, fixed=True)
                assert got == [0], f"Expected completion word 0, got {got}"
                return
            await ClockCycles(self.dut.clk, 20)
        raise TimeoutError(f"SWD write_bits({n}) timed out")

    async def read_bits(self, n: int) -> int:
        want = (n + 31) // 32
        await self.spi.write(self.fifo, [(n - 1) | (1 << 9)], fixed=True)
        # Include right-alignment padding ticks (up to 31 * 3 = 93 clocks)
        await ClockCycles(self.dut.clk, max(24, n * 12 + 120))
        got: list[int] = []
        for _ in range(500):
            st, = await self.spi.read(self.stat)
            assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core 0 halted/faulted: {st:#x}"
            rxf_lvl = (st >> 4) & 15
            if rxf_lvl:
                take = min(rxf_lvl, want - len(got))
                got.extend(await self.spi.read(self.fifo, take, fixed=True))
                if len(got) >= want:
                    return sum(w << (32 * i) for i, w in enumerate(got[:want]))
            await ClockCycles(self.dut.clk, 20)
        raise TimeoutError(f"SWD read_bits({n}) timed out")

    async def line_reset_jtag_to_swd(self) -> None:
        await self.write_bits(56, (1 << 56) - 1)
        await self.write_bits(16, swd.JTAG_TO_SWD)
        await self.write_bits(56, (1 << 56) - 1)
        await self.write_bits(8, 0)

    async def read_reg(self, apndp: int, addr: int) -> tuple[int, int, bool]:
        await self.write_bits(8, swd.build_request(apndp, 1, addr))
        ack_raw = await self.read_bits(4)
        ack = (ack_raw >> 1) & 7
        if ack in swd.VALID_NON_OK_ACKS:
            await self.read_bits(1)      # Arm Table B4-6: valid WAIT/FAULT -> 1 released return trn
            await self.write_bits(8, 0)  # idle
            return ack, 0, False
        if ack != swd.ACK_OK:
            await self.read_bits(34)     # Arm Table B4-6: invalid/no-ACK -> 34 released clks (32 data + 1 par + 1 trn)
            await self.write_bits(8, 0)  # idle
            return ack, 0, False
        raw = await self.read_bits(34)   # 32 data + 1 parity + 1 released return turnaround
        await self.write_bits(8, 0)      # idle
        data = raw & 0xFFFFFFFF
        par = (raw >> 32) & 1
        return ack, data, par == swd.swd_parity(data)

    async def write_reg(self, apndp: int, addr: int, val: int) -> int:
        await self.write_bits(8, swd.build_request(apndp, 0, addr))
        ack_raw = await self.read_bits(4)
        ack = (ack_raw >> 1) & 7
        if ack in swd.VALID_NON_OK_ACKS:
            await self.read_bits(1)      # Arm Table B4-6: valid WAIT/FAULT -> 1 released return trn
            await self.write_bits(8, 0)  # idle
            return ack
        if ack != swd.ACK_OK:
            await self.read_bits(34)     # Arm Table B4-6: invalid/no-ACK -> 34 released clks (prevent header as WDATA)
            await self.write_bits(8, 0)  # idle
            return ack
        await self.read_bits(1)          # turnaround cycle before WDATA
        await self.write_bits(33, (val & 0xFFFFFFFF) | (swd.swd_parity(val) << 32))
        await self.write_bits(8, 0)      # idle
        return ack

    async def read_with_wait_retry(self, apndp: int, addr: int, max_retries: int = 5) -> tuple[int, int, bool, int]:
        waits = 0
        for _ in range(max_retries + 1):
            ack, data, par_ok = await self.read_reg(apndp, addr)
            if ack == swd.ACK_WAIT:
                waits += 1
                continue
            return ack, data, par_ok, waits
        return swd.ACK_WAIT, 0, False, waits


async def run_swd_target_and_monitor(dut, ext: Ext, target: swd.SwdDapTarget, mon: swd.SwdWireMonitor):
    """Watch SWCLK, SWDIO, chip OE, and delayed pad-side target OE at EVERY transition."""
    prev_clk = (int(dut.uio_out.value) >> swd.SWCLK) & 1
    while True:
        await First(
            ValueChange(dut.uio_out),
            ValueChange(dut.uio_oe),
            ValueChange(dut.ext_oe_d),
            ValueChange(dut.ext_val_d),
        )
        t_ps = int(get_sim_time(unit="ps"))
        uio_out = int(dut.uio_out.value)
        uio_oe = int(dut.uio_oe.value)
        uio_in = int(dut.uio_in.value)
        ext_oe_d = int(dut.ext_oe_d.value)
        clk = (uio_out >> swd.SWCLK) & 1
        dio_out = (uio_out >> swd.SWDIO) & 1
        dio_in = (uio_in >> swd.SWDIO) & 1
        chip_oe = (uio_oe >> swd.SWDIO) & 1
        ext_oe = (ext_oe_d >> swd.SWDIO) & 1

        mon.observe(t_ps, clk, dio_out, chip_oe, ext_oe, dio_in)
        if clk and not prev_clk:
            target.on_swclk_rise(dio_in)
        prev_clk = clk


@cocotb.test(timeout_time=30, timeout_unit="ms")
async def test_swd_dap_50mhz(dut):
    assert BUILD_ID == 0x50453303, f"Expected 3-core v0.3 build, got {BUILD_ID:#010x}"
    assert abs(CLK_NS - 20.0) < 0.01, f"Expected 50 MHz clock (20.0 ns), got {CLK_NS}"

    spi = await setup(dut, clock_ns=CLK_NS)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    ext = Ext(dut)
    dut.pull_up.value = 1 << swd.SWDIO
    await ClockCycles(dut.clk, 8)
    assert await spi.read(sim.A_ID) == [BUILD_ID]

    prog = asm.assemble(FW.read_text())
    await spi.write(sim.A_CTRL, [0x00070000])
    await spi.apply(
        host.load_program(
            0,
            prog,
            profile=profile.PKG3,
            out_pins=(swd.SWDIO, 1),
            set_pins=(swd.SWDIO, 1),
            side_pins=swd.SWCLK,
            in_pins=swd.SWDIO,
            clkdiv=CLKDIV,
        )
    )
    await spi.write(sim.A_POE, [1 << swd.SWCLK])
    await spi.apply(host.start_writes(1))
    await ClockCycles(dut.clk, 20)

    def drive_swdio(bit: int | None) -> None:
        if bit is None:
            ext.set(swd.SWDIO, 0, 0)
        else:
            ext.set(swd.SWDIO, 1, bit & 1)

    target = swd.SwdDapTarget(drive_swdio)
    mon = swd.SwdWireMonitor(
        t_clk_rise_ps=t_clk_rise_ps,
        clk_ps=CLK_PS,
        ownership_scope="all_transitions_uio_out_uio_oe_ext_oe_d_ext_val_d",
    )
    watcher = cocotb.start_soon(run_swd_target_and_monitor(dut, ext, target, mon))
    probe = CocotbSwdProbe(dut, spi)

    checks = []
    try:
        # 1. Pre-switch negative check: target locked in JTAG mode -> ACK=0b111
        ack, _, _ = await probe.read_reg(0, 0x0)
        assert ack == swd.ACK_NO_TARGET and target.mode == "JTAG_LOCKED", (ack, target.mode)
        checks.append({"step": "jtag_locked_no_ack", "ack": ack, "pass": True})

        # 2. Full ADIv5.2 Line Reset + JTAG-to-SWD (0xE79E) + Line Reset + Idle
        await probe.line_reset_jtag_to_swd()
        assert target.mode == "SWD_ACTIVE", target.mode
        checks.append({"step": "line_reset_jtag_to_swd", "target_mode": target.mode, "pass": True})

        # 3. Read DPIDR (0x2BA01477)
        ack, dpidr, par_ok = await probe.read_reg(0, 0x0)
        assert ack == swd.ACK_OK and par_ok and dpidr == swd.DPIDR_CORTEX_M, (ack, hex(dpidr), par_ok)
        checks.append({"step": "read_dpidr", "ack": ack, "value": f"0x{dpidr:08X}", "parity_ok": par_ok, "pass": True})

        # 4. Write ABORT (0x0000001E)
        ack = await probe.write_reg(0, 0x0, 0x0000001E)
        assert ack == swd.ACK_OK
        checks.append({"step": "write_abort_clear", "ack": ack, "value": "0x0000001E", "pass": True})

        # 5. Write CTRL/STAT (0x50000000) and read back power-up ACKs (0xF0000000)
        ack = await probe.write_reg(0, 0x4, 0x50000000)
        assert ack == swd.ACK_OK
        ack, cstat, par_ok = await probe.read_reg(0, 0x4)
        assert ack == swd.ACK_OK and par_ok and cstat == 0xF0000000, (ack, hex(cstat), par_ok)
        checks.append({"step": "write_read_ctrl_stat", "ack": ack, "value": f"0x{cstat:08X}", "parity_ok": par_ok, "pass": True})

        # 6. Write SELECT (APSEL=0, APBANKSEL=0xF)
        ack = await probe.write_reg(0, 0x8, 0x000000F0)
        assert ack == swd.ACK_OK
        checks.append({"step": "write_select_ap_bank_f", "ack": ack, "value": "0x000000F0", "pass": True})

        # 7. Pipelined AP IDR Read (AP 0xC + DP RDBUFF 0xC -> 0x24770011)
        ack1, _, par1 = await probe.read_reg(1, 0xC)
        assert ack1 == swd.ACK_OK and par1
        ack2, ap_idr, par2 = await probe.read_reg(0, 0xC)
        assert ack2 == swd.ACK_OK and par2 and ap_idr == swd.AP_IDR_AHB_M4, (ack2, hex(ap_idr), par2)
        checks.append({"step": "ap_read_idr_pipelined", "ack": ack2, "value": f"0x{ap_idr:08X}", "parity_ok": par2, "pass": True})

        # 8. AP Bank 0 TAR Read (SELECT=0x0, AP 0x4 + DP RDBUFF -> 0xE000ED00)
        assert await probe.write_reg(0, 0x8, 0x00000000) == swd.ACK_OK
        ack1, _, par1 = await probe.read_reg(1, 0x4)
        assert ack1 == swd.ACK_OK and par1
        ack2, tar, par2 = await probe.read_reg(0, 0xC)
        assert ack2 == swd.ACK_OK and par2 and tar == swd.AP_TAR_CPUID, (ack2, hex(tar), par2)
        checks.append({"step": "ap_read_tar_bank0", "ack": ack2, "value": f"0x{tar:08X}", "parity_ok": par2, "pass": True})

        # 9. Error handling: ACK=WAIT retry on eligible AP CSW access (Arm ADIv5.2 B4.2.3)
        #    Verify DP CTRL/STAT remains exempt (ACK=OK) even while WAITs are armed.
        target.inject_wait_count = 2
        ack_cs_w, cstat_w, par_cs_w = await probe.read_reg(0, 0x4)
        assert ack_cs_w == swd.ACK_OK and par_cs_w and cstat_w == 0xF0000000
        assert target.inject_wait_count == 2
        ack, _, par_ok, waits = await probe.read_with_wait_retry(1, 0x0)
        assert waits == 2 and ack == swd.ACK_OK and par_ok
        ack_rb, ap_csw, par_rb = await probe.read_reg(0, 0xC)
        assert ack_rb == swd.ACK_OK and par_rb and ap_csw == swd.AP_CSW_DEFAULT, (ack_rb, hex(ap_csw), par_rb)
        checks.append({
            "step": "error_ack_wait_retry",
            "target_access": "AP_CSW",
            "ctrl_stat_exempt_ok": True,
            "wait_retries": waits,
            "ack": ack_rb,
            "value": f"0x{ap_csw:08X}",
            "parity_ok": par_rb,
            "pass": True,
        })

        # 10. Error handling: ACK=FAULT on eligible AP TAR access + CTRL/STAT access during fault
        #     + ABORT clear + AP recovery (Arm ADIv5.2 B4.2.4)
        target.sticky_fault = True
        ack_f, _, _ = await probe.read_reg(1, 0x4)
        assert ack_f == swd.ACK_FAULT, ack_f
        # Arm ADIv5.2 B4.2.4: DP CTRL/STAT must remain accessible with ACK=OK while sticky_fault is active!
        ack_cs_f, cstat_f, par_cs_f = await probe.read_reg(0, 0x4)
        assert ack_cs_f == swd.ACK_OK and par_cs_f and cstat_f == 0xF0000020, (ack_cs_f, hex(cstat_f), par_cs_f)
        assert await probe.write_reg(0, 0x0, 0x0000001E) == swd.ACK_OK
        ack_cs_clr, cstat_clr, par_cs_clr = await probe.read_reg(0, 0x4)
        assert ack_cs_clr == swd.ACK_OK and par_cs_clr and cstat_clr == 0xF0000000
        ack_ap, _, par_ap = await probe.read_reg(1, 0x4)
        assert ack_ap == swd.ACK_OK and par_ap
        ack_r, tar_r, par_r = await probe.read_reg(0, 0xC)
        assert ack_r == swd.ACK_OK and par_r and tar_r == swd.AP_TAR_CPUID, (ack_r, hex(tar_r), par_r)
        checks.append({
            "step": "error_ack_fault_and_abort_recovery",
            "target_access": "AP_TAR",
            "fault_ack": ack_f,
            "ctrl_stat_during_fault_ack": ack_cs_f,
            "ctrl_stat_during_fault_value": f"0x{cstat_f:08X}",
            "recovered_ack": ack_r,
            "value": f"0x{tar_r:08X}",
            "pass": True,
        })

        # 11. Error handling: Read parity error detection + clean recovery
        target.inject_bad_parity_once = True
        ack_p, bad_val, par_bad = await probe.read_reg(0, 0x0)
        assert ack_p == swd.ACK_OK and not par_bad and bad_val == swd.DPIDR_CORTEX_M
        ack_ok, good_val, par_good = await probe.read_reg(0, 0x0)
        assert ack_ok == swd.ACK_OK and par_good and good_val == swd.DPIDR_CORTEX_M
        checks.append({"step": "error_parity_detect_and_recover", "bad_parity_detected": not par_bad, "recovered_parity_ok": par_good, "value": f"0x{good_val:08X}", "pass": True})

        # 12. Error handling: Corrupted outbound ACK bit on valid DPIDR read (0b001 -> 0b011)
        #     Target still transmits its queued 32-bit RDATA + parity; per Arm ADIv5.2
        #     Table B4-6 the host clocks 34 released cycles with zero simultaneous SWDIO
        #     OE overlap, then immediately reads DPIDR cleanly (0x2BA01477, valid parity).
        contention_before = mon.contention_events
        target.inject_corrupt_ack_xor_once = 0b010  # flips ACK[1]: 0b001 -> 0b011
        ack_bad, bad_data, bad_par = await probe.read_reg(0, 0x0)
        assert ack_bad == 0b011 and bad_data == 0 and not bad_par, (ack_bad, bad_data, bad_par)
        assert mon.contention_events == contention_before == 0, mon.summary()
        assert mon.invalid_ack_released_clks and mon.invalid_ack_released_clks[-1] == (0b011, 34), mon.invalid_ack_released_clks
        ack_rec, rec_dpidr, rec_par = await probe.read_reg(0, 0x0)
        assert ack_rec == swd.ACK_OK and rec_par and rec_dpidr == swd.DPIDR_CORTEX_M, (ack_rec, hex(rec_dpidr), rec_par)
        checks.append({
            "step": "error_corrupt_ack_no_contention",
            "corrupted_ack": ack_bad,
            "released_clks": mon.invalid_ack_released_clks[-1][1],
            "contention_events": mon.contention_events - contention_before,
            "recovered_ack": ack_rec,
            "value": f"0x{rec_dpidr:08X}",
            "parity_ok": rec_par,
            "pass": True,
        })
    finally:
        watcher.cancel()

    st, = await spi.read(sim.core_reg(0, sim.C_STATUS))
    assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core 0 halted/faulted: {st:#x}"

    timing = mon.summary()
    sdf_delayed, clk_to_pin_ps = mon.sdf_delay_stats()
    timing["clk_to_pin_ps"] = clk_to_pin_ps
    assert timing["bus_contention_events"] == 0, f"Bus contention detected: {timing}"
    assert timing["bus_contention_duration_ps"] == 0, f"Bus contention duration > 0: {timing}"
    assert timing["return_trn_clocks_min"] >= 1, f"Missing return turnaround: {timing}"
    assert timing["invalid_ack_released_clks_min"] >= 34, f"Short invalid-ACK release: {timing}"
    assert timing["write_trn_clocks_min"] >= 1, f"Missing write turnaround: {timing}"
    assert timing["return_trn_violations"] == 0, f"Return turnaround violations: {timing}"
    assert timing["invalid_ack_trn_violations"] == 0, f"Invalid-ACK turnaround violations: {timing}"
    assert timing["write_trn_violations"] == 0, f"Write turnaround violations: {timing}"
    assert timing["trn_ext_oe_violations"] == 0, f"Target OE active on turnaround: {timing}"
    assert timing["read_ok_transactions"] == 16, timing
    assert timing["write_ok_transactions"] == 5, timing
    assert timing["wait_fault_ack_transactions"] == 3, timing
    assert timing["invalid_ack_transactions"] == 2, timing
    assert timing["non_ok_ack_transactions"] == 5, timing
    assert 235.0 <= timing["swclk_period_min_ns"] <= timing["swclk_period_max_ns"] <= 245.0, timing
    assert timing["swclk_high_min_ns"] >= 115.0 and timing["swclk_low_min_ns"] >= 115.0, timing
    assert timing["swdio_write_setup_min_ns"] >= 115.0 and timing["swdio_write_hold_min_ns"] >= 115.0, timing

    expect_sdf = os.environ.get("SWD_EXPECT_SDF", "0") == "1" or bool(os.environ.get("SWD_RAW_SDF"))
    if expect_sdf:
        assert sdf_delayed, f"SDF-labeled SWD run observed zero clock-to-pin delay: {clk_to_pin_ps}"

    gates = os.environ.get("GATES", os.environ.get("SWD_GATES", "no"))
    if sdf_delayed:
        default_layer = "gl_slow_sdf_50mhz"
    elif gates == "yes":
        default_layer = "gl_func_50mhz"
    else:
        default_layer = "rtl_50mhz"

    prov = swd.collect_pdk_provenance(
        REPO_ROOT,
        os.environ.get("PDK_ROOT") if gates == "yes" else None,
        os.environ.get("SWD_RAW_NL"),
        os.environ.get("SWD_RAW_SDF"),
    )

    receipt = {
        "layer": os.environ.get("SWD_LAYER", default_layer),
        "clock_mhz": 50.0,
        "clock_ns": CLK_NS,
        "gates": gates,
        "sdf_delayed": sdf_delayed,
        "netlist_sha256": prov.get("netlist_sha256", os.environ.get("SWD_NETLIST_SHA256", "")),
        "sdf_corner": os.environ.get("SWD_SDF_CORNER", ""),
        "sdf_date_zeroed_sha256": prov.get("sdf_date_zeroed_sha256", ""),
        "pdk_revision": prov.get("pdk_revision", ""),
        "pdk_models_sha256": prov.get("pdk_models_sha256", {}),
        "firmware": "firmware/swd_probe.pasm",
        "firmware_words": len(prog.words),
        "clkdiv_reg": f"0x{CLKDIV:06X}",
        "checks_passed": len(checks),
        "checks_total": len(checks),
        "timing": timing,
        "checks": checks,
    }
    out_path = os.environ.get("SWD_RECEIPT_OUT")
    if out_path:
        p = Path(out_path)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(receipt, indent=2) + "\n")

    dut._log.info(
        "SWD %s PASS: %d/%d DAP checks, SWCLK=%.4f MHz (%d edges), "
        "SWDIO write setup/hold=%.2f/%.2f ns, contention=%d, ret_trn_min=%d, sdf_delayed=%s",
        receipt["layer"],
        len(checks),
        len(checks),
        timing["swclk_freq_mhz"],
        timing["swclk_rising_edges"],
        timing["swdio_write_setup_min_ns"],
        timing["swdio_write_hold_min_ns"],
        timing["bus_contention_events"],
        timing["return_trn_clocks_min"],
        sdf_delayed,
    )
