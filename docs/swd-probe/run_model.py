"""Standalone Python cycle-model runner for the SWD ARM Cortex-M Debug Probe Demo.

Drives the unmodified firmware/swd_probe.pasm engine on pe.modelhost.ModelHost
(3-core PKG3 geometry at 50.0 MHz, CLKDIV=3 -> 4.167 MHz SWCLK) against the
cycle-accurate ARM ADIv5.2 DAP target responder (SwdDapTarget).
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

from pe import asm, host, profile, sim
from pe.modelhost import ModelHost
import swd_protocol as swd

FW = REPO_ROOT / "firmware" / "swd_probe.pasm"
CLK_NS = 20.0
CLK_PS = 20_000
CLKDIV = 3 << 8  # 3 clocks/tick * 4 ticks/SWCLK = 12 clocks/SWCLK = 4.167 MHz at 50 MHz


class ModelSwdProbe:
    def __init__(self, mh: ModelHost, target: swd.SwdDapTarget, mon: swd.SwdWireMonitor):
        self.mh = mh
        self.target = target
        self.mon = mon
        self.prev_clk = 0
        self._orig_step = mh.step
        # Hook mh.step so EVERY chip clock cycle (including cycles stepped inside
        # ModelHost.push/pop_all/read/write) is observed by the wire monitor and target!
        mh.step = self._observed_step

    def _observed_step(self, n: int = 1) -> None:
        m = self.mh
        for _ in range(n):
            bus = m.bus_uio()
            clk = (bus >> swd.SWCLK) & 1
            dio = (bus >> swd.SWDIO) & 1
            _, uio_out, uio_oe = m.chip.outputs()
            t_ps = m.chip.cycle * CLK_PS
            self.mon.observe(
                t_ps,
                clk,
                (uio_out >> swd.SWDIO) & 1,
                (uio_oe >> swd.SWDIO) & 1,
                (m.ext_oe >> swd.SWDIO) & 1,
                dio,
            )
            if clk and not self.prev_clk:
                self.target.on_swclk_rise(dio)
                bus_after = m.bus_uio()
                self.mon.observe(
                    t_ps,
                    clk,
                    (uio_out >> swd.SWDIO) & 1,
                    (uio_oe >> swd.SWDIO) & 1,
                    (m.ext_oe >> swd.SWDIO) & 1,
                    (bus_after >> swd.SWDIO) & 1,
                )
            self.prev_clk = clk
            self._orig_step(1)

    def run_until(self, cond, limit: int = 200_000) -> None:
        for _ in range(limit):
            if cond():
                return
            self.mh.step(1)
        raise TimeoutError("SWD model probe timed out waiting for core 0 FIFO")

    def write_bits(self, n: int, value: int) -> None:
        self.mh.push(0, n - 1)
        for i in range(0, n, 32):
            self.mh.push(0, (value >> i) & 0xFFFFFFFF)
        self.run_until(lambda: len(self.mh.chip.cores[0].rxf) >= 1)
        assert self.mh.pop_all(0) == [0]

    def read_bits(self, n: int) -> int:
        self.mh.push(0, (n - 1) | (1 << 9))
        want = (n + 31) // 32
        assert want <= self.mh.chip.cores[0].rxf_depth if hasattr(self.mh.chip.cores[0], "rxf_depth") else want <= 8
        self.run_until(lambda: len(self.mh.chip.cores[0].rxf) >= want)
        got = self.mh.pop_all(0)
        return sum(w << (32 * i) for i, w in enumerate(got[:want]))

    def line_reset_jtag_to_swd(self) -> None:
        """ADIv5.2 B5.2.2: >=50 ones + 0xE79E + >=50 ones + >=2 idle zeros."""
        self.write_bits(56, (1 << 56) - 1)
        self.write_bits(16, swd.JTAG_TO_SWD)
        self.write_bits(56, (1 << 56) - 1)
        self.write_bits(8, 0)

    def read_reg(self, apndp: int, addr: int) -> tuple[int, int, bool]:
        self.write_bits(8, swd.build_request(apndp, 1, addr))
        ack_raw = self.read_bits(4)  # 1 host->target trn + 3 ack
        ack = (ack_raw >> 1) & 7
        if ack in swd.VALID_NON_OK_ACKS:
            self.read_bits(1)        # Arm Table B4-6: valid WAIT/FAULT -> 1 released return trn
            self.write_bits(8, 0)    # idle
            return ack, 0, False
        if ack != swd.ACK_OK:
            self.read_bits(34)       # Arm Table B4-6: invalid/no-ACK -> 34 released clks (32 data + 1 par + 1 trn)
            self.write_bits(8, 0)    # idle
            return ack, 0, False
        raw = self.read_bits(34)     # 32 data + 1 parity + 1 released return turnaround
        self.write_bits(8, 0)        # idle
        data = raw & 0xFFFFFFFF
        par = (raw >> 32) & 1
        return ack, data, par == swd.swd_parity(data)

    def write_reg(self, apndp: int, addr: int, val: int) -> int:
        self.write_bits(8, swd.build_request(apndp, 0, addr))
        ack_raw = self.read_bits(4)  # 1 host->target trn + 3 ack
        ack = (ack_raw >> 1) & 7
        if ack in swd.VALID_NON_OK_ACKS:
            self.read_bits(1)        # Arm Table B4-6: valid WAIT/FAULT -> 1 released return trn
            self.write_bits(8, 0)    # idle
            return ack
        if ack != swd.ACK_OK:
            self.read_bits(34)       # Arm Table B4-6: invalid/no-ACK -> 34 released clks (prevent header as WDATA)
            self.write_bits(8, 0)    # idle
            return ack
        self.read_bits(1)            # turnaround cycle before WDATA
        self.write_bits(33, (val & 0xFFFFFFFF) | (swd.swd_parity(val) << 32))
        self.write_bits(8, 0)        # idle
        return ack

    def read_with_wait_retry(self, apndp: int, addr: int, max_retries: int = 5) -> tuple[int, int, bool, int]:
        waits = 0
        for _ in range(max_retries + 1):
            ack, data, par_ok = self.read_reg(apndp, addr)
            if ack == swd.ACK_WAIT:
                waits += 1
                continue
            return ack, data, par_ok, waits
        return swd.ACK_WAIT, 0, False, waits


def run_swd_model() -> dict:
    mh = ModelHost(
        ncores=profile.PKG3.ncores,
        nbanks=profile.PKG3.nbanks,
        bank_words=profile.PKG3.bank_words,
        fifo_depth=profile.PKG3.fifo_depth,
    )
    prog = asm.assemble(FW.read_text())
    mh.apply(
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
    mh.write(sim.A_POE, 1 << swd.SWCLK)
    mh.pull_up = 1 << swd.SWDIO
    mh.start(1)
    mh.step(20)

    def drive_swdio(bit: int | None) -> None:
        if bit is None:
            mh.ext_oe &= ~(1 << swd.SWDIO)
        else:
            mh.ext_oe |= 1 << swd.SWDIO
            mh.uio = (mh.uio & ~(1 << swd.SWDIO)) | ((bit & 1) << swd.SWDIO)

    target = swd.SwdDapTarget(drive_swdio)
    mon = swd.SwdWireMonitor(ownership_scope="every_chip_clock_cycle_including_host_spi")
    probe = ModelSwdProbe(mh, target, mon)

    checks = []

    # 1. Pre-switch negative check: target locked in JTAG mode -> ACK=0b111
    ack, _, _ = probe.read_reg(0, 0x0)
    assert ack == swd.ACK_NO_TARGET and target.mode == "JTAG_LOCKED", (ack, target.mode)
    checks.append({"step": "jtag_locked_no_ack", "ack": ack, "pass": True})

    # 2. Full ADIv5.2 Line Reset + JTAG-to-SWD (0xE79E) + Line Reset + Idle
    probe.line_reset_jtag_to_swd()
    assert target.mode == "SWD_ACTIVE", target.mode
    checks.append({"step": "line_reset_jtag_to_swd", "target_mode": target.mode, "pass": True})

    # 3. Read DPIDR (0x2BA01477)
    ack, dpidr, par_ok = probe.read_reg(0, 0x0)
    assert ack == swd.ACK_OK and par_ok and dpidr == swd.DPIDR_CORTEX_M, (ack, hex(dpidr), par_ok)
    checks.append({"step": "read_dpidr", "ack": ack, "value": f"0x{dpidr:08X}", "parity_ok": par_ok, "pass": True})

    # 4. Write ABORT (0x0000001E)
    ack = probe.write_reg(0, 0x0, 0x0000001E)
    assert ack == swd.ACK_OK
    checks.append({"step": "write_abort_clear", "ack": ack, "value": "0x0000001E", "pass": True})

    # 5. Write CTRL/STAT (0x50000000) and read back power-up ACKs (0xF0000000)
    ack = probe.write_reg(0, 0x4, 0x50000000)
    assert ack == swd.ACK_OK
    ack, cstat, par_ok = probe.read_reg(0, 0x4)
    assert ack == swd.ACK_OK and par_ok and cstat == 0xF0000000, (ack, hex(cstat), par_ok)
    checks.append({"step": "write_read_ctrl_stat", "ack": ack, "value": f"0x{cstat:08X}", "parity_ok": par_ok, "pass": True})

    # 6. Write SELECT (APSEL=0, APBANKSEL=0xF)
    ack = probe.write_reg(0, 0x8, 0x000000F0)
    assert ack == swd.ACK_OK
    checks.append({"step": "write_select_ap_bank_f", "ack": ack, "value": "0x000000F0", "pass": True})

    # 7. Pipelined AP IDR Read (AP 0xC + DP RDBUFF 0xC -> 0x24770011)
    ack1, _, par1 = probe.read_reg(1, 0xC)
    assert ack1 == swd.ACK_OK and par1
    ack2, ap_idr, par2 = probe.read_reg(0, 0xC)
    assert ack2 == swd.ACK_OK and par2 and ap_idr == swd.AP_IDR_AHB_M4, (ack2, hex(ap_idr), par2)
    checks.append({"step": "ap_read_idr_pipelined", "ack": ack2, "value": f"0x{ap_idr:08X}", "parity_ok": par2, "pass": True})

    # 8. AP Bank 0 TAR Read (SELECT=0x0, AP 0x4 + DP RDBUFF -> 0xE000ED00)
    assert probe.write_reg(0, 0x8, 0x00000000) == swd.ACK_OK
    ack1, _, par1 = probe.read_reg(1, 0x4)
    assert ack1 == swd.ACK_OK and par1
    ack2, tar, par2 = probe.read_reg(0, 0xC)
    assert ack2 == swd.ACK_OK and par2 and tar == swd.AP_TAR_CPUID, (ack2, hex(tar), par2)
    checks.append({"step": "ap_read_tar_bank0", "ack": ack2, "value": f"0x{tar:08X}", "parity_ok": par2, "pass": True})

    # 9. Error handling: ACK=WAIT retry on eligible AP CSW access (Arm ADIv5.2 B4.2.3)
    #    Verify DP CTRL/STAT remains exempt (ACK=OK) even while WAITs are armed.
    target.inject_wait_count = 2
    ack_cs_w, cstat_w, par_cs_w = probe.read_reg(0, 0x4)
    assert ack_cs_w == swd.ACK_OK and par_cs_w and cstat_w == 0xF0000000
    assert target.inject_wait_count == 2
    ack, _, par_ok, waits = probe.read_with_wait_retry(1, 0x0)
    assert waits == 2 and ack == swd.ACK_OK and par_ok
    ack_rb, ap_csw, par_rb = probe.read_reg(0, 0xC)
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
    ack_f, _, _ = probe.read_reg(1, 0x4)
    assert ack_f == swd.ACK_FAULT, ack_f
    # Arm ADIv5.2 B4.2.4: DP CTRL/STAT must remain accessible with ACK=OK while sticky_fault is active!
    ack_cs_f, cstat_f, par_cs_f = probe.read_reg(0, 0x4)
    assert ack_cs_f == swd.ACK_OK and par_cs_f and cstat_f == 0xF0000020, (ack_cs_f, hex(cstat_f), par_cs_f)
    assert probe.write_reg(0, 0x0, 0x0000001E) == swd.ACK_OK
    ack_cs_clr, cstat_clr, par_cs_clr = probe.read_reg(0, 0x4)
    assert ack_cs_clr == swd.ACK_OK and par_cs_clr and cstat_clr == 0xF0000000
    ack_ap, _, par_ap = probe.read_reg(1, 0x4)
    assert ack_ap == swd.ACK_OK and par_ap
    ack_r, tar_r, par_r = probe.read_reg(0, 0xC)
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
    ack_p, bad_val, par_bad = probe.read_reg(0, 0x0)
    assert ack_p == swd.ACK_OK and not par_bad and bad_val == swd.DPIDR_CORTEX_M
    ack_ok, good_val, par_good = probe.read_reg(0, 0x0)
    assert ack_ok == swd.ACK_OK and par_good and good_val == swd.DPIDR_CORTEX_M
    checks.append({"step": "error_parity_detect_and_recover", "bad_parity_detected": not par_bad, "recovered_parity_ok": par_good, "value": f"0x{good_val:08X}", "pass": True})

    # 12. Error handling: Corrupted outbound ACK bit on valid DPIDR read (0b001 -> 0b011)
    #     Target still transmits its queued 32-bit RDATA + parity; per Arm ADIv5.2
    #     Table B4-6 the host clocks 34 released cycles with zero simultaneous SWDIO
    #     OE overlap, then immediately reads DPIDR cleanly (0x2BA01477, valid parity).
    contention_before = mon.contention_events
    target.inject_corrupt_ack_xor_once = 0b010  # flips ACK[1]: 0b001 -> 0b011
    ack_bad, bad_data, bad_par = probe.read_reg(0, 0x0)
    assert ack_bad == 0b011 and bad_data == 0 and not bad_par, (ack_bad, bad_data, bad_par)
    assert mon.contention_events == contention_before == 0, mon.summary()
    assert mon.invalid_ack_released_clks and mon.invalid_ack_released_clks[-1] == (0b011, 34), mon.invalid_ack_released_clks
    ack_rec, rec_dpidr, rec_par = probe.read_reg(0, 0x0)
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

    st = mh.chip.cores[0].status()
    assert (st & ((1 << 13) | (1 << 14))) == 0, hex(st)
    timing = mon.summary()
    assert timing["bus_contention_events"] == 0, timing
    assert timing["bus_contention_duration_ps"] == 0, timing
    assert timing["return_trn_clocks_min"] >= 1, timing
    assert timing["invalid_ack_released_clks_min"] >= 34, timing
    assert timing["write_trn_clocks_min"] >= 1, timing
    assert timing["return_trn_violations"] == 0, timing
    assert timing["invalid_ack_trn_violations"] == 0, timing
    assert timing["write_trn_violations"] == 0, timing
    assert timing["trn_ext_oe_violations"] == 0, timing
    assert timing["read_ok_transactions"] == 16, timing
    assert timing["write_ok_transactions"] == 5, timing
    assert timing["wait_fault_ack_transactions"] == 3, timing
    assert timing["invalid_ack_transactions"] == 2, timing
    assert timing["non_ok_ack_transactions"] == 5, timing
    assert 235.0 <= timing["swclk_period_min_ns"] <= timing["swclk_period_max_ns"] <= 245.0, timing
    assert timing["swclk_high_min_ns"] >= 115.0 and timing["swclk_low_min_ns"] >= 115.0, timing
    assert timing["swdio_write_setup_min_ns"] >= 115.0 and timing["swdio_write_hold_min_ns"] >= 115.0, timing

    return {
        "layer": "python_cycle_model",
        "clock_mhz": 50.0,
        "clock_ns": CLK_NS,
        "firmware": "firmware/swd_probe.pasm",
        "firmware_words": len(prog.words),
        "clkdiv_reg": f"0x{CLKDIV:06X}",
        "checks_passed": len(checks),
        "checks_total": len(checks),
        "timing": timing,
        "checks": checks,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, help="Optional path to write JSON receipt")
    args = ap.parse_args()
    receipt = run_swd_model()
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(receipt, indent=2) + "\n")
    t = receipt["timing"]
    print(
        f"SWD Probe model PASS: {receipt['checks_passed']}/{receipt['checks_total']} DAP checks, "
        f"SWCLK={t['swclk_freq_mhz']:.3f} MHz ({t['swclk_rising_edges']} edges), "
        f"SWDIO write setup/hold={t['swdio_write_setup_min_ns']:.1f}/{t['swdio_write_hold_min_ns']:.1f} ns, "
        f"contention={t['bus_contention_events']}, words={receipt['firmware_words']}"
    )


if __name__ == "__main__":
    main()
