#!/usr/bin/env python3
"""Planted-mutant negative controls for the Tier 1/2 formal proofs:
  - formal/top_wrapper.sby  (src/project.v seam, quad-read mux, 2-flop rst_s)
  - formal/line_equiv.sby   (src/pe_line.sv full functional equivalence)
  - formal/chip_mmio.sby    (src/pe_chip.sv full MMIO & inter-core fabric equivalence)

Each mutant injects a subtle single-line RTL bug into a scratch copy of the
target file (the repository `src/` tree is NEVER modified) and verifies that
SymbiYosys kills it with a genuine reachable BMC counterexample from reset
(`DONE (FAIL)` — never a spurious induction failure).

Usage:
    python3 formal/formal_tier2_mutants.py [-j N] [name ...]
"""
from __future__ import annotations

import argparse
import concurrent.futures
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
FORMAL = ROOT / "formal"

# name: (sby_file, task, bmc_depth, rel_src_file, old_text, new_text, description)
MUTANTS = {
    # --- top_wrapper (4 bugs in src/project.v) ---
    "top-quad-mux-corrupt-lo": (
        "top_wrapper.sby", "prove", 6, "src/project.v",
        "assign uo_out[3:0] = chip_uo[3:0];",
        "assign uo_out[3:0] = io_oe ? 4'h0 : chip_uo[3:0];",
        "quad read blanks uo_out[3:0] outside QSPI lane set",
    ),
    "top-quad-mux-invert-oe": (
        "top_wrapper.sby", "prove", 6, "src/project.v",
        "assign uo_out[6:4] = io_oe ? io_out[2:0] : chip_uo[6:4];",
        "assign uo_out[6:4] = !io_oe ? io_out[2:0] : chip_uo[6:4];",
        "inverted io_oe polarity on uo_out[6:4]",
    ),
    "top-rst-single-flop": (
        "top_wrapper.sby", "prove", 6, "src/project.v",
        "wire rstn = rst_s[1];",
        "wire rstn = rst_s[0];",
        "bypass 2nd reset synchronizer stage",
    ),
    "top-param-fifo-depth4": (
        "top_wrapper.sby", "prove", 4, "src/project.v",
        "`define PE_FIFO_LOG2 3",
        "`define PE_FIFO_LOG2 2",
        "wrong shipping FIFO_LOG2 default (2 instead of 3)",
    ),
    "top-rst-clamp-drop": (
        "top_wrapper.sby", "prove", 6, "src/project.v",
        "assign uio_oe = chip_oe & {8{rst_n && rstn}};",
        "assign uio_oe = chip_oe;",
        "v0.4 reset clamp dropped on uio_oe",
    ),
    # --- line_equiv (11 bugs in src/pe_line.sv) ---
    "line-room-drop-push32": (
        "line_equiv.sby", "prove", 6, "src/pe_line.sv",
        "assign room = en && e_cnt != 2'd2;",
        "assign room = en && e_cnt != 2'd2 && !(push && push_n == 6'd32);",
        "DUT falsely drops room on push_n==32 (assumption-hole regression test)",
    ),
    "line-inok-drop-take1": (
        "line_equiv.sby", "prove", 8, "src/pe_line.sv",
        "      if (rcount >= in_n) begin\n        in_ok = 1'b1;",
        "      if (rcount >= in_n) begin\n        in_ok = !(take && in_n == 6'd1);",
        "DUT falsely drops in_ok on take with in_n==1 (assumption-hole regression test)",
    ),
    "line-nrzi-toggle-on-one": (
        "line_equiv.sby", "prove", 8, "src/pe_line.sv",
        "if (!b) n_level = !n_level;",
        "if (b) n_level = !n_level;",
        "NRZI toggles on 1 instead of 0",
    ),
    "line-manch-half1-invert": (
        "line_equiv.sby", "prove", 8, "src/pe_line.sv",
        "n_half = 1'b1;\n          n_level = bit_q;",
        "n_half = 1'b1;\n          n_level = !bit_q;",
        "Manchester 2nd half drives !bit_q instead of bit_q",
    ),
    "line-usb-eop-skip-idle": (
        "line_equiv.sby", "prove", 10, "src/pe_line.sv",
        "if (endm == 2'd1 && !eop_idle) begin",
        "if (endm == 2'd1 && 1'b0) begin",
        "USB EOP omits trailing IDLE bit after SE0",
    ),
    "line-stuff-ones-wrong-bit": (
        "line_equiv.sby", "prove", 10, "src/pe_line.sv",
        "b = ones ? 1'b0 : !n_trunbit;",
        "b = ones ? 1'b1 : !n_trunbit;",
        "USB ones-stuffing inserts 1 instead of 0",
    ),
    "line-tx-msb-offby1": (
        "line_equiv.sby", "prove", 8, "src/pe_line.sv",
        "wire [5:0] head_idx = e_msb0 ? e_n0 - 6'd1 - e_pos : e_pos;",
        "wire [5:0] head_idx = e_msb0 ? e_n0 - e_pos : e_pos;",
        "MSB-first TX bit index off by 1",
    ),
    "line-rx-nrzi-invert": (
        "line_equiv.sby", "prove", 10, "src/pe_line.sv",
        "deliver(nrzi ? (rx == rlast) : rx);",
        "deliver(nrzi ? (rx != rlast) : rx);",
        "NRZI RX decodes polarity backwards",
    ),
    "line-rx-cdr-age-swap": (
        "line_equiv.sby", "prove", 8, "src/pe_line.sv",
        "wire signed [20:0] m_age = edge1 ? 21'sd96 : 21'sd32;",
        "wire signed [20:0] m_age = edge1 ? 21'sd32 : 21'sd96;",
        "Manchester CDR swaps first/second half-cycle edge ages",
    ),
    "line-rx-cdr-round-drop": (
        "line_equiv.sby", "prove", 10, "src/pe_line.sv",
        "wire signed [20:0] m_r = (m_e + (21'sd1 <<< (m_g - 3'd1))) >>> m_g;",
        "wire signed [20:0] m_r = m_e >>> m_g;",
        "Manchester CDR drops +0.5 rounding term in loop correction",
    ),
    "line-rx-endpend-prio": (
        "line_equiv.sby", "prove", 10, "src/pe_line.sv",
        "if (new_end || cut) end_pend <= 1'b1;\n      else if (take && in_ok && in_t) end_pend <= 1'b0;",
        "if (take && in_ok && in_t) end_pend <= 1'b0;\n      else if (new_end || cut) end_pend <= 1'b1;",
        "IN LINE clear overrides simultaneous new_end/cut frame termination",
    ),
    "line-remap-drop-guard": (
        "line_equiv.sby", "prove", 6, "src/pe_line.sv",
        "else if (remap) guard <= 2'd2;",
        "else if (remap) guard <= 2'd0;",
        "v0.4 RX remap fails to load post-remap guard",
    ),
    "line-pad-mask-drop": (
        "line_equiv.sby", "prove", 6, "src/pe_line.sv",
        "assign pad_mask_d = plus_d | minus_d;",
        "assign pad_mask_d = 8'd0;",
        "v0.4 registered-pad TX lookahead mask dropped",
    ),
    # --- chip_mmio (8 bugs in src/pe_chip.sv) ---
    "chip-id-wrong-ver": (
        "chip_mmio.sby", "prove", 4, "src/pe_chip.sv",
        "localparam [31:0] ID_VALUE = {16'h5045, ID_NB, ID_NC, 8'h04};",
        "localparam [31:0] ID_VALUE = {16'h5045, ID_NB, ID_NC, 8'h03};",
        "CHIP_ID reports ISA version 3 instead of 4",
    ),
    "chip-ctrl-no-delay": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "if (ctrl_pend) enable <= ctrl_data[3:0];",
        "if (ctrl_w) enable <= bus_wdata[3:0];",
        "CTRL.ENABLE takes effect immediately instead of 1 cycle late",
    ),
    "chip-flag-clr-beats-set": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "flags <= (flags & ~all_clr) | all_set;",
        "flags <= (flags | all_set) & ~all_clr;",
        "simultaneous flag clear beats set",
    ),
    "chip-sync-bypass-invert": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "wire [12:0] pad_in = (sync2 & ~sync_byp) | (sync1 & sync_byp);",
        "wire [12:0] pad_in = (sync1 & ~sync_byp) | (sync2 & sync_byp);",
        "SYNC_BYPASS selects wrong synchronizer stage",
    ),
    "chip-vpins-zeroed": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "wire [31:0] pins_in = {eff_out[31:24], 3'd0, pad_in[12:8], 1'b0, eff_out[14:8], pad_in[7:0]};",
        "wire [31:0] pins_in = {8'd0, 3'd0, pad_in[12:8], 1'b0, eff_out[14:8], pad_in[7:0]};",
        "virtual inter-core pins V0..V7 stuck at 0",
    ),
    "chip-od-drives-high": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "else pad_out <= value_d & ~od_d;",
        "else pad_out <= value_d;",
        "open-drain mask fails to clamp registered pad_out low",
    ),
    "chip-pad-oe-stale-od": (
        "chip_mmio.sby", "prove", 8, "src/pe_chip.sv",
        "else pad_oe <= (drive_d & ~od_d) | (~value_d & od_d);",
        "else pad_oe <= (drive_d & ~od_mask) | (~value_d & od_mask);",
        "registered pad_oe uses stale od_mask instead of same-cycle od_d",
    ),
    "chip-rxmid-ignore-byp": (
        "chip_mmio.sby", "prove", 10, "src/pe_chip.sv",
        "assign line_rx_mid = rx_is_pad ? (rx_byp ? rx_hq : rx_h2) : pins_in[line_rxp];",
        "assign line_rx_mid = rx_is_pad ? rx_h2 : pins_in[line_rxp];",
        "half-cycle line_rx_mid ignores SYNC_BYPASS",
    ),
    # --- physical SRAM bank port contract (1 targeted bug in src/pe_imem.sv) ---
    "imem-drop-wen-ff": (
        "chip_isolation.sby", "active_pins", 4, "src/pe_imem.sv",
        ".we(we && waddr[9:8] == b),",
        ".we(we && waddr[9:8] == b && waddr[7:0] != 8'hFF),",
        "physical SRAM bank drops A_WEN at word 0xFF (abstract-response regression test)",
    ),
}


def run_one(name: str) -> tuple[str, bool, float, str]:
    sby_file, task, depth, rel_src, old, new, desc = MUTANTS[name]
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix=f"pe-t2mut-{name}-") as td:
        tmp = pathlib.Path(td)
        src_copy = tmp / "src"
        frm_copy = tmp / "formal"
        shutil.copytree(ROOT / "src", src_copy)
        frm_copy.mkdir()
        for f in FORMAL.iterdir():
            if f.is_file():
                shutil.copy2(f, frm_copy / f.name)

        target = tmp / rel_src
        txt = target.read_text()
        if txt.count(old) != 1:
            return name, False, time.monotonic() - t0, f"pattern match count={txt.count(old)} in {rel_src}"
        target.write_text(txt.replace(old, new, 1))

        # Rewrite task to BMC mode at bmc_depth so every kill is a genuine reachable trace from reset.
        sby_path = frm_copy / sby_file
        stxt = sby_path.read_text()
        stxt = re.sub(rf"^{re.escape(task)}:\s*mode\s+prove\s*$", f"{task}: mode bmc", stxt, flags=re.M)
        stxt = re.sub(rf"^{re.escape(task)}:\s*depth\s+\d+\s*$", f"{task}: depth {depth}", stxt, flags=re.M)
        sby_path.write_text(stxt)

        r = subprocess.run(
            ["sby", "-f", sby_file, task],
            cwd=str(frm_copy),
            text=True,
            capture_output=True,
            timeout=120,
        )
        out = r.stdout + "\n" + r.stderr
        dt = time.monotonic() - t0
        if "DONE (FAIL" in out and "Assert failed" in out:
            m = re.search(r"Assert failed in [^\n]+", out)
            note = m.group(0)[:100] if m else "BMC FAIL"
            return name, True, dt, note
        if "DONE (PASS" in out:
            return name, False, dt, f"SURVIVED BMC depth {depth}! ({desc})"
        tail = " | ".join(out.strip().splitlines()[-4:])
        return name, False, dt, f"ERROR rc={r.returncode}: {tail[:160]}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("-j", "--jobs", type=int, default=4, help="Parallel workers")
    ap.add_argument("names", nargs="*", help="Optional subset of mutant names")
    args = ap.parse_args()
    names = args.names or list(MUTANTS)
    unknown = [n for n in names if n not in MUTANTS]
    if unknown:
        print(f"unknown mutants: {unknown}", file=sys.stderr)
        return 2

    t0 = time.monotonic()
    killed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = {ex.submit(run_one, n): n for n in names}
        for fut in concurrent.futures.as_completed(futs):
            name, ok, dt, note = fut.result()
            status = "KILLED" if ok else "MISS  "
            print(f"[{status}] {name:28s} ({dt:4.1f}s) {note}", flush=True)
            if ok:
                killed += 1
    dt_all = time.monotonic() - t0
    print(f"\nTier 1/2 formal mutant suite: {killed}/{len(names)} killed ({dt_all:.1f}s)")
    return 0 if killed == len(names) else 1


if __name__ == "__main__":
    raise SystemExit(main())
