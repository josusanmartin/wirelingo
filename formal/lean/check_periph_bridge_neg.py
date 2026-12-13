#!/usr/bin/env python3
"""Planted-mutant negative controls for the 9/9-RTL SV -> Lean 4 peripheral,
top-wrapper, IMEM, hostport, line-unit, and full-chip MMIO bridge
(`Wirelingo/RtlPeriphExtracted.lean`).

Kills 6/6 single-bit mutations across every module in `RtlPeriphExtracted.lean`:
  1. `project_uo_out_flip`     (`src/project.v` `uo_out` 1-bit flip -> SAT)
  2. `imem_sram1_wen_flip`     (`src/pe_imem.sv` `sram1_a_wen` 1-bit flip -> SAT)
  3. `hostport_io_oe_flip`     (`src/pe_hostport.sv` `io_oe` 1-bit flip -> SAT)
  4. `hostport_outst_flip`     (`src/pe_hostport.sv` `next_outstanding` 1-bit flip -> SAT)
  5. `line_cdr_q_flip`         (`src/pe_line.sv` `next_q` 1-bit flip -> SAT)
  6. `chip_full_rdata_flip`    (`src/pe_chip.sv` `bus_rdata` 1-bit flip -> SAT)
  7. `lean_bad_hostport_io_oe` (Lean `bv_decide` rejects claiming `io_oe` omits `host_ready`)
"""
from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check_periph_bridge_smt as cp  # noqa: E402


def main() -> int:
    text = cp.LEAN_FILE.read_text(encoding="utf-8")
    target_map = {t[0]: t for t in cp.TARGETS}
    mutants = [
        ("project_uo_out_flip", "project", "uo_out", "1#8"),
        ("imem_sram1_wen_flip", "pe_imem", "sram1_a_wen", "1#1"),
        ("hostport_io_oe_flip", "pe_hostport", "io_oe", "1#1"),
        ("hostport_outst_flip", "pe_hostport", "next_outstanding", "1#2"),
        ("line_cdr_q_flip", "pe_line", "next_q", "1#21"),
        ("chip_full_rdata_flip", "pe_chip_full", "bus_rdata", "1#32"),
    ]
    killed = 0
    with tempfile.TemporaryDirectory(prefix="pe-periph-neg-") as td:
        tmp = pathlib.Path(td)
        for label, tag, field, mask in mutants:
            _, fn_name, builder = target_map[tag]
            structs, defs = cp.parse_periph_lean(text)
            in_ty, out_ty, lets, outs = defs[fn_name]
            assert field in outs, f"field {field} missing from {fn_name}"
            mut_outs = dict(outs)
            mut_outs[field] = f"(({outs[field]}) ^^^ {mask})"
            mut_defs = dict(defs)
            mut_defs[fn_name] = (in_ty, out_ty, lets, mut_outs)
            ok, dt, _, msg = cp.check_target(tmp, ["bitwuzla"], tag, fn_name, builder, structs, mut_defs)
            if ok or "sat" not in msg:
                raise AssertionError(f"mutant {label} SURVIVED: ok={ok} msg={msg}")
            print(f"[KILL] {label:24s} ({dt:4.2f}s) {msg}")
            killed += 1

        # 1 Lean kernel bv_decide negative control: dropping `host_ready = 1` from `io_oe`
        probe = tmp / "NegHostport.lean"
        probe.write_text(
            "import Std.Tactic.BVDecide\n"
            "import Wirelingo.RtlHostportBridge\n"
            "open Wirelingo.RtlPeriph Wirelingo.RtlHostportBridge\n"
            "theorem bad_io_oe (i : RtlHostportIn)\n"
            "    (hcs : i.cs_n = 0#1) (hph : i.phase = 3#3)\n"
            "    (hrd : i.rd = 1#1) (hq : i.quad = 1#1) :\n"
            "    (rtlHostportStep i).io_oe = 1#1 := by\n"
            "  rw [rtlHostport_io_oe_safe]\n"
            "  cases i; dsimp only at *; bv_decide\n",
            encoding="utf-8",
        )
        r = subprocess.run(
            ["lake", "env", "lean", str(probe)],
            cwd=HERE, text=True, capture_output=True, timeout=60, check=False,
        )
        if r.returncode == 0 or "counterexample" not in (r.stdout + r.stderr).lower():
            raise AssertionError(f"Lean mutant bad_io_oe unexpectedly passed: rc={r.returncode}\n{r.stdout}\n{r.stderr}")
        print("[KILL] lean_bad_hostport_io_oe  bv_decide found counterexample")
        killed += 1

    print(f"PASS: all {killed}/{killed} Periph+Top+ChipFull SV->Lean negative controls killed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
