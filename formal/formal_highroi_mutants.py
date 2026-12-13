#!/usr/bin/env python3
"""Planted-mutant negative controls for the high-ROI formal proofs:
  - formal/core_isa.sby        (full single-cycle ISA v0.3 equivalence, 2^32 encodings)
  - formal/chip_isolation.sby  (3-core live-reload non-interference, pin ownership,
                                open-drain safety, and concrete 3x256x32 IMEM isolation)

Each mutant injects a subtle single-line RTL bug into a scratch copy of
src/pe_core.sv, src/pe_chip.sv, or src/pe_imem.sv (the repository src/ tree is
NEVER modified) and verifies that SymbiYosys finds a genuine reachable
counterexample (`DONE (FAIL)` in bounded model checking from reset — never
spurious induction failures!).

Exit status 1 if any mutant survives or fails to elaborate.

    python3 formal/formal_highroi_mutants.py [-j N] [name ...]
"""
import argparse
import concurrent.futures
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]

# name: (suite, task, bmc_depth, rel_src_file, old_text, new_text, description)
MUTANTS = {
    # --- core_isa (13 subtle bugs in src/pe_core.sv) ---
    # Note: under multiclock (2 global steps per clk), rst_n rises at step 2, first
    # active instruction evaluates at step 3, first post-reset flop commits at step 4,
    # and config-write + exec + flop-commit completes at steps 6..9. BMC stops at the
    # very first failing step, so generous depth adds zero cost for early kills.
    "core-funnel-shift-offby1": (
        "core_isa.sby", "prove_c0", 10, "src/pe_core.sv",
        "wire [5:0]  fs_amt = in_line ? line_k : shr ? n : {1'b0, 5'd0 - x[4:0]};",
        "wire [5:0]  fs_amt = in_line ? line_k : shr ? n : {1'b0, 5'd31 - x[4:0]};",
        "shared 64-bit funnel shifter off-by-one on left shift",
    ),
    "core-out-shr-flipped": (
        "core_isa.sby", "prove_c0", 10, "src/pe_core.sv",
        "wire [31:0] out_data = out_shr ? (osr0 & nmask) : fs[63:32];",
        "wire [31:0] out_data = !out_shr ? (osr0 & nmask) : fs[63:32];",
        "OUT extracts from wrong end of OSR",
    ),
    "core-sideset-precedence": (
        "core_isa.sby", "prove_c0", 10, "src/pe_core.sv",
        "assign wr_out_val = side_to_out ? ((side_val & s_mask) | (pw_val_out & ~s_mask)) : pw_val_out;",
        "assign wr_out_val = side_to_out ? ((pw_val_out & m_out) | (side_val & ~m_out)) : pw_val_out;",
        "instruction pin write beats side-set on colliding pins",
    ),
    "core-cmpw-carry-le": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "3'd1, 3'd7: alu_res = {(alu_a < alu_s), alu_a - alu_s};",
        "3'd1, 3'd7: alu_res = {(alu_a <= alu_s), alu_a - alu_s};",
        "SUB/CMP/CMPW borrow flag uses <= instead of <",
    ),
    "core-cmpw-imm-hi-drop": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "wire [15:0] alu_imm = {is_cmpw ? x[17:16] : 2'd0, x[13] && is_cmpw, x[12:0]};",
        "wire [15:0] alu_imm = {2'd0, x[13] && is_cmpw, x[12:0]};",
        "CMPW drops upper 2 immediate bits x[17:16]",
    ),
    "core-jmp-dec-by2": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "if (cond == 4'd3) begin\n          reg_we = 1'b1;\n          reg_sel = jsel[1:0];\n          reg_val = jr - 16'd1;",
        "if (cond == 4'd3) begin\n          reg_we = 1'b1;\n          reg_sel = jsel[1:0];\n          reg_val = jr - 16'd2;",
        "JMP r-- decrements loop register by 2 instead of 1",
    ),
    "core-call-drop-link": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "lr_we = op == OP_CALL && cond_ok;           // a taken CALL links",
        "lr_we = 1'b0;                               // mutant: drop link",
        "taken CALL fails to write link register lr",
    ),
    "core-wait-timeout-flag": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "end else if (w_timeout) begin\n          t_we = 1'b1;\n          t_nv = 1'b1;",
        "end else if (w_timeout) begin\n          t_we = 1'b1;\n          t_nv = 1'b0;",
        "WAIT timeout fails to set sticky timeout flag t",
    ),
    "core-wait-pin1-drop-qual": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "W_PIN1:  wbase = wpin && qual;",
        "W_PIN1:  wbase = wpin;",
        "WAIT PIN1 ignores qualifier condition",
    ),
    "core-mov-bitrev-drop": (
        "core_isa.sby", "prove_c0", 8, "src/pe_core.sv",
        "wire [31:0] mov_val = (mop == 2'd1) ? ~src_val : (mop == 2'd2) ? rev32(src_val) : src_val;",
        "wire [31:0] mov_val = (mop == 2'd1) ? ~src_val : src_val;",
        "MOV :: (bit-reverse) passes src_val unreversed",
    ),
    "core-in-autopush-no-clear": (
        "core_isa.sby", "prove_c0", 10, "src/pe_core.sv",
        "core_rxpush = 1'b1;\n            core_rxdata = in_isr;\n            isr_we = 1'b1;\n            isr_nv = 32'd0;\n            isr_cnt_nv = 6'd0;",
        "core_rxpush = 1'b1;\n            core_rxdata = in_isr;\n            isr_we = 1'b1;\n            isr_nv = in_isr;\n            isr_cnt_nv = 6'd0;",
        "IN autopush forgets to zero ISR after pushing to RXF",
    ),
    "core-crc-fb-invert": (
        "core_isa.sby", "prove_c0", 10, "src/pe_core.sv",
        "wire        crc_fb = crc_eff[crc_w] ^ crc_bit;",
        "wire        crc_fb = crc_eff[crc_w] & crc_bit;",
        "retimed CRC feedback uses AND instead of XOR",
    ),
    "core-tbl-bank-leak": (
        "core_isa.sby", "prove_c1", 8, "src/pe_core.sv",
        "if (mop == 2'd3) begin\n          // table read (§5.2): the word's address goes out on MOV PC's jump path, the\n          // PC continues at pc_seq (below), and the word lands in the OSR next clock\n          jump = 1'b1;\n          jump_target = {pc[9:8], mov_val[7:0]};",
        "if (mop == 2'd3) begin\n          jump = 1'b1;\n          jump_target = mov_val[9:0];",
        "MOV table read lets Core 1 read outside its own bank",
    ),

    # --- chip_isolation (7 subtle bugs in src/pe_chip.sv and src/pe_imem.sv) ---
    "chip-imem-bank-alias": (
        "chip_isolation.sby", "reload_c2", 8, "src/pe_imem.sv",
        ".we(we && waddr[9:8] == b),",
        ".we(we && waddr[8] == b[0]),",
        "IMEM bank write decode drops waddr[9] (bank 2 aliases bank 0)",
    ),
    "chip-core-mmio-alias": (
        "chip_isolation.sby", "reload_c2", 8, "src/pe_chip.sv",
        ".bus_sel(sel_core && core_idx == c),",
        ".bus_sel(sel_core && core_idx[0] == c[0]),",
        "host MMIO core decode drops core_idx[1] (Core 2 aliases Core 0)",
    ),
    "chip-ctrl-restart-leak": (
        "chip_isolation.sby", "reload_c2", 12, "src/pe_chip.sv",
        ".restart(restart[c]),",
        ".restart(c == 0 ? (restart[0] | restart[2]) : restart[c]),",
        "CTRL.restart[2] leaks into sibling Core 0",
    ),
    "chip-pin-owner-bypass": (
        "chip_isolation.sby", "active_pins", 10, "src/pe_chip.sv",
        "if (w_out_en[32*pin_owner[2*p +: 2] + p]) pin_out_n[p] = w_out_val[32*pin_owner[2*p +: 2] + p];",
        "if (w_out_en[32*pin_owner[2*p +: 2] + p]) pin_out_n[p] = w_out_val[32*pin_owner[2*p +: 2] + p];\n      if (w_out_en[64 + p]) pin_out_n[p] = w_out_val[64 + p];",
        "Core 2 pin writes bypass PIN_OWNER exclusivity",
    ),
    "chip-od-drives-high": (
        "chip_isolation.sby", "active_pins", 10, "src/pe_chip.sv",
        "else pad_out <= value_d & ~od_d;",
        "else pad_out <= value_d;",
        "open-drain pad drives HIGH instead of staying 0 when od_mask is set",
    ),
    "chip-imem-dual-en": (
        "chip_isolation.sby", "active_pins", 4, "src/pe_imem.sv",
        ".A_REN(!we),",
        ".A_REN(1'b1),",
        "single-port SRAM asserts A_REN simultaneously with A_WEN",
    ),
    "imem-concrete-bank-alias": (
        "chip_isolation.sby", "imem_concrete", 2, "src/pe_imem.sv",
        ".we(we && waddr[9:8] == b),",
        ".we(we && waddr[8] == b[0]),",
        "concrete 3x256x32 pe_imem catches bank-2 -> bank-0 write aliasing",
    ),
}


# Optional strictly input-only legal trace prefixes (never modifying assertions or
# state) so multi-cycle config+exec mutants kill quickly in BMC without timeout.
INPUT_GUIDANCE = {
    "core-crc-fb-invert": (
        "core_isa_props.sv",
        """
  // Legal input-only prefix: write CRCCTRL (poly=0x8005, width=16, in_tap=1), then IN pins, 1 (pins_in=1).
  always @(*) begin
    assume (!restart_i && !fifo_clear_i && !bus_commit_i && !bus_snap_i && !bus_cancel_i);
    if (!rst_n)
      assume (bus_sel_i && bus_we_i && bus_off_i == 5'h06 && bus_wdata_i == 32'h001F_8005 && !enable_i);
    else
      assume (!bus_sel_i && !bus_we_i && enable_i && instr_i == 32'h1002_0001 && pins_in_i == 32'd1);
  end
endmodule""",
    ),
    "core-in-autopush-no-clear": (
        "core_isa_props.sv",
        """
  // Legal input-only prefix: write SHIFTCTRL (autopush=1, push_thresh=1), then IN pins, 1 (pins_in=1).
  always @(*) begin
    assume (!restart_i && !fifo_clear_i && !bus_commit_i && !bus_snap_i && !bus_cancel_i);
    if (!rst_n)
      assume (bus_sel_i && bus_we_i && bus_off_i == 5'h03 && bus_wdata_i == 32'h0001_0008 && !enable_i);
    else
      assume (!bus_sel_i && !bus_we_i && enable_i && instr_i == 32'h1002_0001 && pins_in_i == 32'd1);
  end
endmodule""",
    ),
}


def run_mutant(name: str, scratch: pathlib.Path):
    suite, task, depth, rel_src, old_s, new_s, desc = MUTANTS[name]
    t0 = time.monotonic()
    work = pathlib.Path(tempfile.mkdtemp(prefix=f"{name}-", dir=scratch))
    (work / "src").mkdir()
    (work / "formal").mkdir()
    for p in (ROOT / "src").glob("*.sv"):
        shutil.copy2(p, work / "src" / p.name)
    for p in ("core_isa.sby", "core_isa_ref.sv", "core_isa_props.sv",
              "chip_isolation.sby", "chip_isolation_props.sv"):
        shutil.copy2(ROOT / "formal" / p, work / "formal" / p)

    target = work / rel_src
    txt = target.read_text(encoding="utf-8")
    n_occ = txt.count(old_s)
    if n_occ != 1:
        return name, False, f"PATTERN_ERR (expected 1 match in {rel_src}, found {n_occ})", 0.0
    target.write_text(txt.replace(old_s, new_s, 1), encoding="utf-8")

    if name in INPUT_GUIDANCE:
        g_file, g_snip = INPUT_GUIDANCE[name]
        gp = work / "formal" / g_file
        gp.write_text(gp.read_text(encoding="utf-8").replace("endmodule", g_snip, 1), encoding="utf-8")

    # Switch only the chosen task to fast BMC (proves a genuine reachable counterexample
    # starting from reset, avoiding slow induction/VCD bloat on intentional bugs).
    sby_path = work / "formal" / suite
    sby_txt = sby_path.read_text(encoding="utf-8")
    sby_txt = sby_txt.replace(f"{task}: mode prove", f"{task}: mode bmc")
    sby_txt = sby_txt.replace(f"{task}: depth 4", f"{task}: depth {depth}")
    sby_txt = sby_txt.replace(f"{task}: depth 2", f"{task}: depth {depth}")
    sby_txt = sby_txt.replace("[options]\n", "[options]\nvcd off\n", 1)
    sby_path.write_text(sby_txt, encoding="utf-8")

    try:
        proc = subprocess.run(
            ["sby", "-f", suite, task],
            cwd=work / "formal",
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=420,
        )
    except subprocess.TimeoutExpired:
        dt = time.monotonic() - t0
        return name, False, f"TIMEOUT (>420s) — {desc}", dt
    dt = time.monotonic() - t0
    out_dir = work / "formal" / f"{suite[:-4]}_{task}"
    st_file = out_dir / "status"
    st = st_file.read_text(encoding="utf-8").split()[0] if st_file.exists() else f"RC{proc.returncode}"
    if st == "FAIL":
        step = "?"
        for line in proc.stdout.splitlines():
            if "Assert failed" in line or "Checking assertions in step" in line:
                if "step " in line:
                    step = line.split("step ")[-1].strip(". ")
        shutil.rmtree(work, ignore_errors=True)
        return name, True, f"KILLED ({suite[:-4]}_{task}, bmc step {step}) — {desc}", dt
    tail = "\n".join(proc.stdout.splitlines()[-15:])
    return name, False, f"SURVIVED/ERR ({st}) — {desc}\n{tail}", dt


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("-j", "--jobs", type=int, default=4, help="parallel SBY workers")
    ap.add_argument("names", nargs="*", help="optional subset of mutant names")
    args = ap.parse_args()

    names = args.names or list(MUTANTS.keys())
    unknown = [n for n in names if n not in MUTANTS]
    if unknown:
        print(f"unknown mutant(s): {', '.join(unknown)}", file=sys.stderr)
        return 2

    scratch = pathlib.Path(tempfile.mkdtemp(prefix="pe-highroi-mutants-"))
    t_all = time.monotonic()
    killed = 0
    failed = []
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
            futs = {ex.submit(run_mutant, n, scratch): n for n in names}
            for fut in concurrent.futures.as_completed(futs):
                name, ok, msg, dt = fut.result()
                tag = "OK  " if ok else "MISS"
                print(f"[{tag}] {name:28s} {dt:5.1f}s  {msg}", flush=True)
                if ok:
                    killed += 1
                else:
                    failed.append(name)
    finally:
        if not failed:
            shutil.rmtree(scratch, ignore_errors=True)
        else:
            print(f"Kept scratch dir for debugging: {scratch}", file=sys.stderr)

    print(f"\nHigh-ROI formal mutant check: {killed}/{len(names)} killed in {time.monotonic() - t_all:.1f}s")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
