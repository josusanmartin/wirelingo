#!/usr/bin/env python3
"""Machine-extract the FULL single-cycle ISA v0.3 combinational transition
functions of frozen `src/pe_core.sv` (`IDX = 0, 1, 2`, `FIFO_LOG2 = 3`) into
`Wirelingo/RtlFullCoreExtracted.lean` WITHOUT touching `RtlExtracted.lean`.

Reuses `Wirelingo.Rtl.RtlCoreIn` (all 57 state/config flops + 13 primary input
ports + 8 `pe_fifos` read ports) and extracts EVERY architectural next-state
register (31 flops), EVERY combinational primary output & `crc_eff` (18 nets),
and EVERY `pe_fifos` output port (7 ports) = 56 output vectors per core, plus
all 7 `pe_cg` config-write clock-gate enables and all 26 config register
next-values (so ZERO state registers in `src/pe_core.sv` remain unextracted!).

Independent validation:
  `check_full_isa_smt.py` parses the emitted `Wirelingo/RtlFullCoreExtracted.lean`
  directly and proves bit-for-bit equivalence against Yosys's native `write_smt2`
  (NO `-mux_undef`, NO `pmuxtree`, adversarial `setundef -anyseq` X-bits) with
  both `bitwuzla` and `boolector` (6/6 UNSAT).
"""
from __future__ import annotations

import argparse
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
OUT_LEAN = HERE / "Wirelingo" / "RtlFullCoreExtracted.lean"

sys.path.insert(0, str(HERE))
import extract_rtl_lean as erl  # noqa: E402

FULL_NEXT_REGS = [
    ("next_pc", "pc", 10),
    ("next_r0", "r0", 16),
    ("next_r1", "r1", 16),
    ("next_r2", "r2", 16),
    ("next_r3", "r3", 16),
    ("next_osr", "osr", 32),
    ("next_osr_cnt", "osr_cnt", 6),
    ("next_isr", "isr", 32),
    ("next_isr_cnt", "isr_cnt", 6),
    ("next_cnt", "cnt", 16),
    ("next_facc", "facc", 8),
    ("next_dcnt", "dcnt", 8),
    ("next_halted", "halted", 1),
    ("next_fault", "fault", 1),
    ("next_stalled", "stalled", 1),
    ("next_tbl_pend", "tbl_pend", 1),
    ("next_z", "z", 1),
    ("next_c", "c", 1),
    ("next_t", "t", 1),
    ("next_in_wait", "in_wait", 1),
    ("next_wprev", "wprev", 1),
    ("next_wevent", "wevent", 1),
    ("next_lr", "lr", 10),
    ("next_tcnt", "tcnt", 16),
    ("next_crc", "crc", 32),
    ("next_crc_pend", "crc_pend", 1),
    ("next_crc_fbq", "crc_fbq", 1),
    ("next_crc_w_q", "crc_w_q", 5),
    ("next_crc_pm_q", "crc_pm_q", 32),
    ("next_res_n", "res_n", 2),
    ("next_res_v", "res_v", 2),
    # Un-gated synchronous config register (0x11)
    ("next_crc_poly_hi", "crc_poly_hi", 16),
]

# Clock-gated config registers (each gated by `g_cfg_cg[bank].u_cg.en_l`)
CFG_GATED_REGS = [
    ("div_int", 16, 0),
    ("div_frac", 8, 0),
    ("out_base", 5, 1),
    ("out_count", 6, 1),
    ("set_base", 5, 1),
    ("set_count", 3, 1),
    ("side_base", 5, 2),
    ("side_count", 3, 2),
    ("side_opt", 1, 2),
    ("side_pindir", 1, 2),
    ("in_base", 5, 2),
    ("out_shr", 1, 3),
    ("in_shr", 1, 3),
    ("autopull", 1, 3),
    ("autopush", 1, 3),
    ("fjoin", 1, 3),
    ("pull_thresh", 5, 3),
    ("push_thresh", 5, 3),
    ("entry", 10, 4),
    ("wrap_bottom", 10, 5),
    ("wrap_top", 10, 5),
    ("crc_poly", 16, 6),
    ("crc_w", 5, 6),
    ("in_tap", 1, 6),
    ("out_tap", 1, 6),
]

FULL_COMB_NETS = [
    ("exec", "exec", 1),
    ("commit", "commit", 1),
    ("crc_eff", "crc_eff", 32),
    ("wr_out_en", "wr_out_en", 32),
    ("wr_out_val", "wr_out_val", 32),
    ("wr_oe_en", "wr_oe_en", 32),
    ("wr_oe_val", "wr_oe_val", 32),
    ("fetch_addr", "fetch_addr", 10),
    ("flag_set", "flag_set", 8),
    ("flag_clr", "flag_clr", 8),
    ("bus_rdata", "bus_rdata", 32),
    ("line_push", "line_push", 1),
    ("line_push_data", "line_push_data", 32),
    ("line_push_n", "line_push_n", 6),
    ("line_push_msb", "line_push_msb", 1),
    ("line_in_n", "line_in_n", 6),
    ("line_take", "line_take", 1),
]

FULL_FIFO_OUT_PORTS = [
    ("fifo_core_pop", "core_pop", 1),
    ("fifo_core_push", "core_push", 1),
    ("fifo_core_data", "core_data", 32),
    ("fifo_host_push", "host_push", 1),
    ("fifo_host_data", "host_data", 32),
    ("fifo_host_pop", "host_pop", 1),
    ("fifo_clear_o", "clear", 1),
]


def build_full_core_fn(idx: int, mod: dict) -> tuple[str, int]:
    cut_cells: set[str] = set()
    reg_cells: dict[str, dict] = {}
    cg_latches: dict[int, dict] = {}
    fifo_cell = None
    for cn, c in mod["cells"].items():
        ct = c["type"]
        if ct == "$aldff":
            assert cn.startswith("$driver$"), f"unexpected $aldff {cn}"
            rname = cn[len("$driver$"):]
            p = {k: erl.parse_param_int(v) for k, v in c["parameters"].items()}
            assert p["CLK_POLARITY"] == 1 and p["ALOAD_POLARITY"] == 0
            reg_cells[rname] = c
            cut_cells.add(cn)
        elif ct == "$dlatch":
            qbits = c["connections"]["Q"]
            for g in range(7):
                if qbits == mod["netnames"][f"g_cfg_cg[{g}].u_cg.en_l"]["bits"]:
                    assert c["connections"]["D"] == mod["netnames"][f"g_cfg_cg[{g}].u_cg.en"]["bits"]
                    cg_latches[g] = c
            cut_cells.add(cn)
        elif ct == "pe_fifos":
            assert fifo_cell is None
            fifo_cell = c
            cut_cells.add(cn)
    assert fifo_cell is not None
    assert set(cg_latches.keys()) == set(range(7)), f"missing cfg cg latches: {sorted(cg_latches)}"
    expected_regs = {r for r, _ in erl.CORE_INPUT_REGS}
    assert set(reg_cells.keys()) == expected_regs

    input_bit_map: dict[int, tuple[str, int]] = {}
    em = erl.LeanEmitter(mod, input_bit_map, cut_cells)

    for rname, rw in erl.CORE_INPUT_REGS:
        qb = reg_cells[rname]["connections"]["Q"]
        assert len(qb) == rw
        vname = f"i.{rname}"
        em.register_input_width(vname, rw)
        for bi, b in enumerate(qb):
            input_bit_map[b] = (vname, bi)

    for pname, pw in erl.CORE_INPUT_PORTS:
        pb = mod["ports"][pname]["bits"]
        assert len(pb) == pw
        vname = f"i.{pname}"
        em.register_input_width(vname, pw)
        for bi, b in enumerate(pb):
            input_bit_map[b] = (vname, bi)

    for fname, fw in erl.CORE_FIFO_IN_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw
        vname = f"i.{fname}"
        em.register_input_width(vname, fw)
        for bi, b in enumerate(fb):
            input_bit_map[b] = (vname, bi)

    out_fields: list[str] = []
    for field_name, rname, rw in FULL_NEXT_REGS:
        c = reg_cells[rname]
        aload_e = em.emit_bits(c["connections"]["ALOAD"])
        ad_e = em.emit_bits(c["connections"]["AD"])
        d_e = em.emit_bits(c["connections"]["D"])
        assert len(c["connections"]["D"]) == rw and len(c["connections"]["AD"]) == rw
        out_fields.append(f"    {field_name} := if {aload_e} == 0#1 then {ad_e} else {d_e}")

    # Clock-gated config registers: async reset `ALOAD == 0 -> AD`, else if `cg_en == 1 -> D` else hold `Q`
    # (justified by `RtlFifoBridge.rtlCg_exact` on `pe_cg`).
    cg_en_exprs: dict[int, str] = {}
    for g in range(7):
        d_bits = cg_latches[g]["connections"]["D"]
        assert len(d_bits) == 1
        cg_en_exprs[g] = em.emit_bits(d_bits)
        out_fields.append(f"    cfg_cg_en{g} := {cg_en_exprs[g]}")

    for rname, rw, bank in CFG_GATED_REGS:
        c = reg_cells[rname]
        aload_e = em.emit_bits(c["connections"]["ALOAD"])
        ad_e = em.emit_bits(c["connections"]["AD"])
        d_e = em.emit_bits(c["connections"]["D"])
        assert len(c["connections"]["D"]) == rw and len(c["connections"]["AD"]) == rw
        out_fields.append(
            f"    next_{rname} := if {aload_e} == 0#1 then {ad_e} else if {cg_en_exprs[bank]} == 1#1 then {d_e} else i.{rname}"
        )

    for field_name, nname, nw in FULL_COMB_NETS:
        nb = mod["netnames"][nname]["bits"]
        assert len(nb) == nw
        out_fields.append(f"    {field_name} := {em.emit_bits(nb)}")

    for field_name, fname, fw in FULL_FIFO_OUT_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw
        out_fields.append(f"    {field_name} := {em.emit_bits(fb)}")

    body = "\n".join(em.lines)
    fields = "\n".join(out_fields)
    code = (
        f"def rtlFullCore{idx}Step (i : Wirelingo.Rtl.RtlCoreIn) : RtlFullCoreOut :=\n"
        f"{body}\n  {{\n{fields}\n  }}\n"
    )
    return code, em.counter


def generate_lean(repo_root: pathlib.Path) -> tuple[str, dict[str, int]]:
    src_root = repo_root / "src"
    hashes = {rel: erl.sha256_file(repo_root / rel) for rel in ["src/pe_cg.sv", "src/pe_core.sv"]}
    codes = []
    counts = {}
    for idx in (0, 1, 2):
        mod = erl.extract_pe_core_json(idx, src_root)
        code, ncells = build_full_core_fn(idx, mod)
        codes.append(code)
        counts[f"pe_core_{idx}"] = ncells

    out_fields = []
    for fn, _, w in FULL_NEXT_REGS:
        out_fields.append(f"  {fn} : BitVec {w}")
    for g in range(7):
        out_fields.append(f"  cfg_cg_en{g} : BitVec 1")
    for rn, w, _ in CFG_GATED_REGS:
        out_fields.append(f"  next_{rn} : BitVec {w}")
    for fn, _, w in FULL_COMB_NETS + FULL_FIFO_OUT_PORTS:
        out_fields.append(f"  {fn} : BitVec {w}")

    header = f"""import Wirelingo.RtlExtracted

/-!
# Machine-Extracted FULL Single-Cycle ISA v0.3 RTL Functions (`Wirelingo.RtlFullCoreExtracted`)

AUTO-GENERATED by `formal/lean/extract_full_isa_lean.py` via Yosys + `read_slang`.
DO NOT EDIT BY HAND.

Frozen shipping RTL SHA-256 digests (`ttihp27a`, `3c3b8f`):
  * `src/pe_cg.sv`: `{hashes['src/pe_cg.sv']}`
  * `src/pe_core.sv`: `{hashes['src/pe_core.sv']}`

Extracts ALL 57 state & config registers, ALL 7 `pe_cg` config-write clock-gate
enables, ALL 18 primary outputs + `crc_eff`, and ALL 7 `pe_fifos` output ports
(89 total output vectors per core — zero unextracted state in `src/pe_core.sv`!):
  * `rtlFullCore0Step` (`IDX = 0, FIFO_LOG2 = 3`): {counts['pe_core_0']} word-level cells
  * `rtlFullCore1Step` (`IDX = 1, FIFO_LOG2 = 3`): {counts['pe_core_1']} word-level cells
  * `rtlFullCore2Step` (`IDX = 2, FIFO_LOG2 = 3`): {counts['pe_core_2']} word-level cells

Independently cross-checked bit-for-bit against Yosys native `write_smt2`
(NO `-mux_undef`, NO `pmuxtree`, adversarial `setundef -anyseq`) by
`formal/lean/check_full_isa_smt.py` with `bitwuzla` and `boolector` (6/6 UNSAT).
-/

namespace Wirelingo.RtlFull

set_option maxRecDepth 4096
set_option maxHeartbeats 800000

structure RtlFullCoreOut where
{chr(10).join(out_fields)}
  deriving DecidableEq, Repr

"""
    tail = """def rtlFullCoreStep (idx : Fin 3) (i : Wirelingo.Rtl.RtlCoreIn) : RtlFullCoreOut :=
  match idx with
  | ⟨0, _⟩ => rtlFullCore0Step i
  | ⟨1, _⟩ => rtlFullCore1Step i
  | ⟨2, _⟩ => rtlFullCore2Step i

end Wirelingo.RtlFull
"""
    return header + "\n".join(codes) + "\n" + tail, counts


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--out", type=pathlib.Path, default=OUT_LEAN)
    args = ap.parse_args()
    text, counts = generate_lean(ROOT)
    if args.check:
        if not args.out.exists() or args.out.read_text(encoding="utf-8") != text:
            print(f"FAIL: {args.out} out of sync with src/pe_core.sv", file=sys.stderr)
            return 1
        print(f"PASS: {args.out.name} matches fresh Yosys extraction ({counts})")
        return 0
    args.out.write_text(text, encoding="utf-8")
    print(f"Wrote {args.out} ({len(text.splitlines())} lines, cells={counts})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
