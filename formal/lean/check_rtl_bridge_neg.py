#!/usr/bin/env python3
"""Automated negative controls & shipped-firmware cleanliness checks for the
SV RTL <-> Lean 4 single-cycle & multi-cycle bridge (`RtlExtracted`, `RtlBridge`,
`RtlTraceProofs`).

Verifies:
  1. Every word in all 6 shipped certified firmwares (`uart_tx`, `dshot600`,
     `i2s_tx`, `ws2812`, `spi_master`, `spi_master_fast`) and live-synthesized
     `pulse_teach` reply phases satisfies `isMovSrcCleanWord` (every non-table
     `OP_MOV` reads strictly from `{r0, r1, r2, r3, osr, null}`) and fits in
     32 bits.
  2. 6 planted single-line bugs in scratch copies of `src/pe_core.sv` and
     `src/pe_chip.sv` (repository `src/` is NEVER modified!):
       - Detected as `SAT` (mismatch!) by `check_rtl_bridge_smt.py` when
         compared against the frozen `Wirelingo/RtlExtracted.lean`.
       - Detected as `FAIL` (counterexample!) by Lean 4 `bv_decide` when
         re-extracted directly into a scratch Lean module!
"""
from __future__ import annotations

import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(HERE))

from pe import asm as pe_asm  # type: ignore
from pe import pulse_teach  # type: ignore

SHIPPED_FIRMWARES = [
    ("firmware/uart_tx.pasm", None),
    ("firmware/dshot600.pasm", {"GAP": 454}),
    ("firmware/i2s_tx.pasm", None),
    ("firmware/ws2812.pasm", None),
    ("firmware/spi_master.pasm", None),
    ("firmware/spi_master_fast.pasm", None),
]

# name: (rel_file, old_text, new_text, target_kind, lean_probe_theorem, description)
MUTANTS = [
    (
        "bridge-out-shr-flip",
        "src/pe_core.sv",
        "wire [31:0] out_data = out_shr ? (osr0 & nmask) : fs[63:32];",
        "wire [31:0] out_data = !out_shr ? (osr0 & nmask) : fs[63:32];",
        "core",
        "theorem neg (i : RtlCoreIn) (hp : rtlStepPrecond i = true) (hw : bvIsPhaseCleanWord i.instr = true) : "
        "(rtlCore0Step i).wr_out_val &&& (rtlCore0Step i).wr_out_en = (bvCoreStep 0#2 i).wr_out_val_masked := by "
        "cases i; simp -zeta only [rtlStepPrecond, bvIsPhaseCleanWord, rtlCore0Step, bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *; bv_decide",
        "OUT extracts from wrong end of OSR",
    ),
    (
        "bridge-sideset-prio",
        "src/pe_core.sv",
        "assign wr_out_val = side_to_out ? ((side_val & s_mask) | (pw_val_out & ~s_mask)) : pw_val_out;",
        "assign wr_out_val = side_to_out ? ((pw_val_out & m_out) | (side_val & ~m_out)) : pw_val_out;",
        "core",
        "theorem neg (i : RtlCoreIn) (hp : rtlStepPrecond i = true) (hw : bvIsPhaseCleanWord i.instr = true) : "
        "(rtlCore0Step i).wr_out_val &&& (rtlCore0Step i).wr_out_en = (bvCoreStep 0#2 i).wr_out_val_masked := by "
        "cases i; simp -zeta only [rtlStepPrecond, bvIsPhaseCleanWord, rtlCore0Step, bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *; bv_decide",
        "instruction pin write beats side-set on collision",
    ),
    (
        "bridge-jmp-dec-by2",
        "src/pe_core.sv",
        "if (cond == 4'd3) begin\n          reg_we = 1'b1;\n          reg_sel = jsel[1:0];\n          reg_val = jr - 16'd1;",
        "if (cond == 4'd3) begin\n          reg_we = 1'b1;\n          reg_sel = jsel[1:0];\n          reg_val = jr - 16'd2;",
        "core",
        "theorem neg (i : RtlCoreIn) (hp : rtlStepPrecond i = true) (hw : bvIsPhaseCleanWord i.instr = true) : "
        "(rtlCore0Step i).next_r0 = (bvCoreStep 0#2 i).next_r0 := by "
        "cases i; simp -zeta only [rtlStepPrecond, bvIsPhaseCleanWord, rtlCore0Step, bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *; bv_decide",
        "JMP r-- decrements by 2 instead of 1",
    ),
    (
        "bridge-alu-xor-to-or",
        "src/pe_core.sv",
        "3'd4:       alu_res = {1'b0, alu_a ^ alu_s};",
        "3'd4:       alu_res = {1'b0, alu_a | alu_s};",
        "core",
        "theorem neg (i : RtlCoreIn) (hp : rtlStepPrecond i = true) (hw : bvIsPhaseCleanWord i.instr = true) : "
        "(rtlCore0Step i).next_r0 = (bvCoreStep 0#2 i).next_r0 := by "
        "cases i; simp -zeta only [rtlStepPrecond, bvIsPhaseCleanWord, rtlCore0Step, bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *; bv_decide",
        "ALU XOR replaced with OR (breaks DShot checksum)",
    ),
    (
        "bridge-chip-pin-owner",
        "src/pe_chip.sv",
        "if (w_out_en[32*pin_owner[2*p +: 2] + p]) pin_out_n[p] = w_out_val[32*pin_owner[2*p +: 2] + p];",
        "if (w_out_en[32*pin_owner[2*p +: 2] + p]) pin_out_n[p] = w_out_val[32*pin_owner[2*p +: 2] + p];\n      if (w_out_en[64 + p]) pin_out_n[p] = w_out_val[64 + p];",
        "chip",
        "theorem neg (i : RtlChipPinIn) (p : BitVec 5) : "
        "(((rtlChipPinStep i).pin_out_n >>> p) &&& 1#32 == 1#32) = bvOwnerBit i p := by "
        "cases i; simp -zeta only [rtlChipPinStep, bvOwnerBit, bvOwnerAt]; bv_decide",
        "Core 2 bypasses PIN_OWNER exclusivity",
    ),
    (
        "bridge-chip-od-high",
        "src/pe_chip.sv",
        "    else pad_out <= value_d & ~od_d;",
        "    else pad_out <= value_d;",
        "chip",
        "theorem neg (i : RtlChipPinIn) "
        "(hno : !((i.bus_we == 1#1) && (i.bus_addr == 0x0807#16)) = true) : "
        "(rtlChipPinStep i).next_pad_out &&& i.od_mask = 0#8 := by "
        "cases i; simp -zeta only [rtlChipPinStep] at *; bv_decide",
        "registered open-drain pad drives HIGH when od_mask is set",
    ),
]


def is_mov_src_clean(w: int) -> bool:
    op = (w >> 27) & 0x1F
    x = w & 0x7FFFF
    mop = (x >> 13) & 0x3
    src = (x >> 9) & 0xF
    if op == 6 and mop != 3:
        return src in (0, 1, 2, 3, 7, 8)
    return True


def check_shipped_clean() -> None:
    total_words = 0
    for rel, defines in SHIPPED_FIRMWARES:
        prog = pe_asm.assemble((ROOT / rel).read_text(encoding="utf-8"), defines=defines)
        for off, w in enumerate(prog.words):
            assert 0 <= w < (1 << 32), f"{rel}[{off}] out of 32-bit range"
            assert is_mov_src_clean(w), f"{rel}[{off}]=0x{w:08x} violates isMovSrcCleanWord!"
        total_words += len(prog.words)
    # Also check representative short + long (256/257/65535) live pulse_teach programs
    samples = [
        pulse_teach.Exchange((24, 28, 22), 30, (49, 39, 288)),
        pulse_teach.Exchange((24, 32, 20), 25, (33, 60, 82)),
        pulse_teach.Exchange((26, 24, 30), 40, (35, 47, 307)),
        pulse_teach.Exchange((22, 22, 22), 20, (7, 256, 257, 65535, 12)),
    ]
    for i, ex in enumerate(samples):
        prog = pe_asm.assemble(ex.assembly())
        # Reply phase begins at the first OP_PIN (`pin REPLY, hi`) following request recognition.
        pin_offs = [k for k, w in enumerate(prog.words) if ((w >> 27) & 0x1F) == 10 and k > 0]
        reply_off = pin_offs[0]
        for off in range(reply_off, len(prog.words)):
            w = prog.words[off]
            assert 0 <= w < (1 << 32)
            assert is_mov_src_clean(w), f"pulse_teach sample={i}[{off}]=0x{w:08x} not MOV-clean"
            assert ((w >> 27) & 0x1F) in (0, 8, 10), f"unexpected reply opcode in sample={i}[{off}]"
        total_words += len(prog.words) - reply_off
    print(f"PASS: all 6 shipped protocols + {len(samples)} live pulse_teach reply phases ({total_words} words) satisfy isMovSrcCleanWord")


def main() -> int:
    t_all = time.monotonic()
    check_shipped_clean()

    import extract_rtl_lean as ext  # type: ignore
    import check_rtl_bridge_smt as smtc  # type: ignore

    frozen_structs, frozen_defs = smtc.parse_lean_file(HERE / "Wirelingo" / "RtlExtracted.lean")
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="pe-rtl-bridge-neg-"))
    try:
        for name, rel, old_s, new_s, kind, lean_thm, desc in MUTANTS:
            t0 = time.monotonic()
            mroot = scratch / name
            (mroot / "src").mkdir(parents=True)
            for p in (ROOT / "src").glob("*.sv"):
                shutil.copy2(p, mroot / "src" / p.name)
            tgt = mroot / rel
            txt = tgt.read_text(encoding="utf-8")
            assert txt.count(old_s) == 1, f"{name}: expected 1 match in {rel}"
            tgt.write_text(txt.replace(old_s, new_s, 1), encoding="utf-8")

            # Check 1: SMT translator check catches mutated src/ vs frozen RtlExtracted.lean!
            if kind == "core":
                smt_ok = smtc.check_core(0, mroot / "src", frozen_structs, frozen_defs, ["bitwuzla"])
            else:
                smt_ok = smtc.check_chip(mroot / "src", frozen_structs, frozen_defs, ["bitwuzla"])
            if smt_ok:
                print(f"FAIL: SMT check MISSED mutant {name} ({desc})!", file=sys.stderr)
                return 1

            # Check 2: Re-extract mutated src/ and prove Lean 4 `bv_decide` REJECTS it!
            if kind == "core":
                mod = ext.extract_pe_core_json(0, mroot / "src")
                fn_code, _ = ext.build_core_fn(0, mod)
                probe_src = (
                    "import Std.Tactic.BVDecide\n"
                    "import Wirelingo.RtlBridge\n"
                    "open Wirelingo.Rtl Wirelingo.RtlBridge\n"
                    "namespace NegProbe\n"
                    "set_option maxRecDepth 65536\n"
                    "set_option maxHeartbeats 4000000\n"
                    + fn_code
                    + "\n"
                    + lean_thm
                    + "\nend NegProbe\n"
                )
            else:
                mod = ext.extract_pe_chip_json(mroot / "src")
                fn_code, _ = ext.build_chip_pin_fn(mod)
                probe_src = (
                    "import Std.Tactic.BVDecide\n"
                    "import Wirelingo.RtlBridge\n"
                    "open Wirelingo.Rtl Wirelingo.RtlBridge\n"
                    "namespace NegProbe\n"
                    "set_option maxRecDepth 65536\n"
                    "set_option maxHeartbeats 4000000\n"
                    + fn_code
                    + "\n"
                    + lean_thm
                    + "\nend NegProbe\n"
                )
            pf = mroot / "probe.lean"
            pf.write_text(probe_src, encoding="utf-8")
            r = subprocess.run(
                ["lake", "env", "lean", str(pf)],
                cwd=HERE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=180,
            )
            if r.returncode == 0 or "counterexample" not in r.stdout.lower():
                print(f"FAIL: Lean bv_decide did NOT produce counterexample for {name} (rc={r.returncode}):\n{r.stdout[-600:]}", file=sys.stderr)
                return 1
            dt = time.monotonic() - t0
            print(f"[OK  ] {name:24s} {dt:5.1f}s  SMT=SAT + Lean bv_decide=counterexample — {desc}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    print(f"PASS: all {len(MUTANTS)}/{len(MUTANTS)} SV->Lean bridge negative controls caught by BOTH SMT and Lean bv_decide in {time.monotonic() - t_all:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
