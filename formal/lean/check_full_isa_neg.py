#!/usr/bin/env python3
"""Planted-mutant negative controls for the Full-ISA v0.3 SV -> Lean 4 bridge
(`Wirelingo/RtlFullCoreExtracted.lean` + `Wirelingo/RtlFullIsa.lean`).

Confirms that 1-bit mutations in extracted RTL outputs across all major newly
bridged ISA features (`next_tcnt`, `next_lr`, `crc_eff`, `bus_rdata`, `line_take`,
`cfg_cg_en3`) are immediately caught as SAT by `check_full_isa_smt.py` (`bitwuzla`),
and that a mutated `CMPW` carry formula in `fullExecStep` is rejected by Lean 4
`bv_decide` in a disposable `/tmp` file.
"""
from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check_full_isa_smt as cf  # noqa: E402


def main() -> int:
    base_txt = cf.BASE_LEAN.read_text(encoding="utf-8")
    full_txt = cf.FULL_LEAN.read_text(encoding="utf-8")
    in_f, out_s, _ = cf.parse_full_lean(base_txt, full_txt)

    # 6 single-output 1-bit flip mutations on rtlFullCore0Step
    mutants = [
        ("next_tcnt_flip", "next_tcnt", "1#16"),
        ("next_lr_flip", "next_lr", "1#10"),
        ("crc_eff_flip", "crc_eff", "1#32"),
        ("bus_rdata_flip", "bus_rdata", "1#32"),
        ("line_take_flip", "line_take", "1#1"),
        ("cfg_cg_en3_flip", "cfg_cg_en3", "1#1"),
    ]
    killed = 0
    with tempfile.TemporaryDirectory(prefix="pe-fullisa-neg-") as td:
        tmp = pathlib.Path(td)
        for label, field, mask in mutants:
            pat = re.compile(rf"(^\s+{re.escape(field)} := )(.+)$", re.M)
            mut_txt, nrep = pat.subn(rf"\1(\2 ^^^ {mask})", full_txt, count=1)
            assert nrep == 1, f"anchor missing for {field}"
            _, _, defs = cf.parse_full_lean(base_txt, mut_txt)
            lets, outs = defs["rtlFullCore0Step"]
            ok, dt, msg = cf.check_core(tmp, ["bitwuzla"], 0, in_f, out_s, lets, outs)
            if ok or "sat" not in msg:
                raise AssertionError(f"mutant {label} SURVIVED: ok={ok} msg={msg}")
            print(f"[KILL] {label:18s} ({dt:4.2f}s) {msg}")
            killed += 1

        # 1 Lean kernel bv_decide negative control: flip CMPW strict `<` to `<=`
        lean_probe = tmp / "NegCmpw.lean"
        lean_probe.write_text(
            "import Std.Tactic.BVDecide\n"
            "import Wirelingo.RtlFullIsa\n"
            "open Wirelingo.Rtl Wirelingo.RtlFull Wirelingo.RtlFullIsa\n"
            "theorem bad_cmpw (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true)\n"
            "    (hr : i.rst_n = 1#1) (hex : canExecOf 0#2 i = true)\n"
            "    (hnh : (i.bus_sel == 1#1 && i.bus_we == 1#1) = false)\n"
            "    (hop : i.instr.extractLsb' 27 5 = 8#5)\n"
            "    (hw : i.instr.extractLsb' 18 1 = 1#1) :\n"
            "    (rtlFullCoreStep ⟨0, by decide⟩ i).next_c =\n"
            "      b1 (BitVec.ule (readReg i (i.instr.extractLsb' 14 2))\n"
            "                     (i.instr.extractLsb' 16 2 ++ i.instr.extractLsb' 0 14)) := by\n"
            "  have h := (rtlFullCore_cmpw_exact ⟨0, by decide⟩ i hk hr hex hnh hop hw).2.1\n"
            "  rw [h]; simp only [readReg, b1]; bv_decide\n",
            encoding="utf-8",
        )
        r = subprocess.run(
            ["lake", "env", "lean", str(lean_probe)],
            cwd=HERE, text=True, capture_output=True, timeout=60, check=False,
        )
        if r.returncode == 0 or "counterexample" not in (r.stdout + r.stderr).lower():
            raise AssertionError(f"Lean bv_decide mutant bad_cmpw unexpectedly passed: rc={r.returncode}\n{r.stdout}\n{r.stderr}")
        print("[KILL] lean_bad_cmpw_ule  bv_decide found counterexample")
        killed += 1

    print(f"PASS: all {killed}/{killed} Full-ISA SV->Lean negative controls killed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
