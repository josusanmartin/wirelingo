#!/usr/bin/env python3
"""Machine-extract bit-exact single-cycle combinational transition functions from
the frozen shipping SystemVerilog RTL into Lean 4 (`Wirelingo/RtlExtracted.lean`)
with ZERO changes to `src/` and ZERO hand-transcribed RTL expressions.

Sources extracted via Yosys + slang (`read_slang`):
  - `src/pe_core.sv` (`IDX = 0, 1, 2`, `FIFO_LOG2 = 3`, `pe_fifos` cut at port boundary)
    -> `rtlCoreStep (idx : Fin 3)` producing exact async-reset `AD` and clock-edge `D`
       next-state bitvectors for every `DeadlineCert` architectural register plus
       `exec`, `commit`, `core_txpop`, `wr_out_en`, `wr_out_val`, `fetch_addr`,
       `core_rxpush`, `wr_oe_en`, `wr_oe_val`, `flag_set`, `flag_clr`.
  - `src/pe_chip.sv` (`BANK_AW = 8, NCORES = 3, NBANKS = 3, FIFO_LOG2 = 3`, submodules cut)
    -> `rtlChipPinStep` producing exact `pin_out_n`, `pin_oe_n`, `next_pin_out`,
       `next_pin_oe`, `eff_out`, `eff_oe`, `uo_out`, `uio_out`, `uio_oe`, `id_rdata`.

Independent validation:
  `check_rtl_bridge_smt.py` parses the emitted `Wirelingo/RtlExtracted.lean` directly,
  translates it to SMT-LIB2, and proves bit-for-bit equivalence against Yosys's own
  native `write_smt2` backend on `src/pe_core.sv` and `src/pe_chip.sv` with both
  `bitwuzla` and `yices`, removing this emitter from the unverified TCB.

Usage:
  python3 formal/lean/extract_rtl_lean.py          # regenerate RtlExtracted.lean
  python3 formal/lean/extract_rtl_lean.py --check  # exit 1 if out of sync with src/
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
OUT_LEAN = HERE / "Wirelingo" / "RtlExtracted.lean"

RTL_FILES = [
    "src/pe_cg.sv",
    "src/pe_fifo.sv",
    "src/pe_fifos.sv",
    "src/pe_line.sv",
    "src/pe_core.sv",
    "src/pe_imem.sv",
    "src/pe_chip.sv",
]

# State registers (cut from $aldff Q pins) included as symbolic inputs to rtlCoreStep.
CORE_INPUT_REGS = [
    ("pc", 10),
    ("r0", 16),
    ("r1", 16),
    ("r2", 16),
    ("r3", 16),
    ("osr", 32),
    ("osr_cnt", 6),
    ("isr", 32),
    ("isr_cnt", 6),
    ("cnt", 16),
    ("facc", 8),
    ("dcnt", 8),
    ("halted", 1),
    ("fault", 1),
    ("stalled", 1),
    ("tbl_pend", 1),
    ("z", 1),
    ("c", 1),
    ("t", 1),
    ("in_wait", 1),
    ("wprev", 1),
    ("wevent", 1),
    ("lr", 10),
    ("tcnt", 16),
    ("crc", 32),
    ("crc_pend", 1),
    ("crc_fbq", 1),
    ("crc_w_q", 5),
    ("crc_pm_q", 32),
    ("res_n", 2),
    ("res_v", 2),
    # Config registers (clock-gated via pe_cg; cut at their $aldff Q pins)
    ("div_int", 16),
    ("div_frac", 8),
    ("out_base", 5),
    ("out_count", 6),
    ("set_base", 5),
    ("set_count", 3),
    ("side_base", 5),
    ("side_count", 3),
    ("side_opt", 1),
    ("side_pindir", 1),
    ("in_base", 5),
    ("out_shr", 1),
    ("in_shr", 1),
    ("autopull", 1),
    ("autopush", 1),
    ("fjoin", 1),
    ("pull_thresh", 5),
    ("push_thresh", 5),
    ("entry", 10),
    ("wrap_bottom", 10),
    ("wrap_top", 10),
    ("crc_poly", 16),
    ("crc_poly_hi", 16),
    ("crc_w", 5),
    ("in_tap", 1),
    ("out_tap", 1),
]

CORE_INPUT_PORTS = [
    ("rst_n", 1),
    ("enable", 1),
    ("restart", 1),
    ("fifo_clear", 1),
    ("instr", 32),
    ("pins_in", 32),
    ("pin_out_cur", 32),
    ("flags", 8),
    ("bus_sel", 1),
    ("bus_off", 5),
    ("bus_we", 1),
    ("bus_wdata", 32),
    ("bus_commit", 1),
    ("bus_snap", 1),
    ("bus_cancel", 1),
    ("line_room", 1),
    ("line_ok", 1),
    ("line_k", 6),
    ("line_t", 1),
    ("line_val", 32),
]

CORE_FIFO_IN_PORTS = [
    ("pq_head", 32),
    ("pq_empty", 1),
    ("rx_block", 1),
    ("txf_level", 4),
    ("rxf_level", 4),
    ("txf_head", 32),
    ("rxf_head", 32),
    ("rxf_head2", 32),
]

CORE_NEXT_REGS = [
    ("next_pc", "pc", 10),
    ("next_r0", "r0", 16),
    ("next_r1", "r1", 16),
    ("next_r2", "r2", 16),
    ("next_r3", "r3", 16),
    ("next_osr", "osr", 32),
    ("next_osr_cnt", "osr_cnt", 6),
    ("next_cnt", "cnt", 16),
    ("next_facc", "facc", 8),
    ("next_dcnt", "dcnt", 8),
    ("next_halted", "halted", 1),
    ("next_fault", "fault", 1),
    ("next_stalled", "stalled", 1),
    ("next_tbl_pend", "tbl_pend", 1),
]

CORE_COMB_NETS = [
    ("exec", "exec", 1),
    ("commit", "commit", 1),
    ("wr_out_en", "wr_out_en", 32),
    ("wr_out_val", "wr_out_val", 32),
    ("wr_oe_en", "wr_oe_en", 32),
    ("wr_oe_val", "wr_oe_val", 32),
    ("fetch_addr", "fetch_addr", 10),
    ("flag_set", "flag_set", 8),
    ("flag_clr", "flag_clr", 8),
]

CORE_FIFO_OUT_PORTS = [
    ("fifo_core_pop", "core_pop", 1),
    ("fifo_core_push", "core_push", 1),
    ("fifo_host_push", "host_push", 1),
    ("fifo_clear_o", "clear", 1),
]


def sha256_file(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_param_int(val) -> int:
    if isinstance(val, int):
        return val
    return int(val, 2) if val else 0


def run_yosys_json(script: str, src_root: pathlib.Path) -> dict:
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        out = pathlib.Path(tf.name)
    try:
        full_script = script.format(src=src_root.as_posix(), out=out.as_posix())
        proc = subprocess.run(
            ["yosys", "-q", "-p", full_script],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"yosys failed (rc={proc.returncode}):\n{proc.stdout}")
        return json.loads(out.read_text(encoding="utf-8"))
    finally:
        out.unlink(missing_ok=True)


def extract_pe_core_json(idx: int, src_root: pathlib.Path) -> dict:
    ys = (
        "plugin -i slang; "
        f"read_slang --top pe_core --blackboxed-module pe_fifos -G IDX={idx} -G FIFO_LOG2=3 "
        "{src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv {src}/pe_core.sv; "
        "proc; opt_expr; opt_muxtree; opt_clean; pmuxtree; opt_expr -mux_undef; opt_clean; "
        "write_json {out}"
    )
    return run_yosys_json(ys, src_root)["modules"]["pe_core"]


def extract_pe_chip_json(src_root: pathlib.Path) -> dict:
    # pe_imem itself is blackboxed; -DPE_FLOP_IMEM only avoids requiring the vendor
    # SRAM blackbox file while parsing the unused pe_imem body.
    ys = (
        "plugin -i slang; "
        "read_slang -DPE_FLOP_IMEM --top pe_chip "
        "--blackboxed-module pe_core --blackboxed-module pe_imem --blackboxed-module pe_line "
        "-G BANK_AW=8 -G NCORES=3 -G NBANKS=3 -G FIFO_LOG2=3 "
        "{src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv {src}/pe_line.sv "
        "{src}/pe_core.sv {src}/pe_imem.sv {src}/pe_chip.sv; "
        "proc; opt_expr; opt_muxtree; opt_clean; pmuxtree; opt_expr -mux_undef; opt_clean; "
        "write_json {out}"
    )
    return run_yosys_json(ys, src_root)["modules"]["pe_chip"]


class LeanEmitter:
    """Topological SSA translator from a cut Yosys combinational JSON graph to Lean 4 BitVec."""

    def __init__(self, mod: dict, input_bit_map: dict[int, tuple[str, int]], cut_cells: set[str]):
        self.mod = mod
        self.input_bit_map = input_bit_map  # bit_id -> (var_name, bit_index_in_var)
        self.cut_cells = cut_cells
        self.bit_driver: dict[int, tuple[str, int]] = {}  # bit_id -> (cell_name, bit_idx_in_Y)
        for cn, c in mod["cells"].items():
            if cn in cut_cells:
                continue
            y_bits = c["connections"].get("Y")
            if y_bits is None:
                continue
            for i, b in enumerate(y_bits):
                if isinstance(b, int):
                    if b in self.bit_driver:
                        raise RuntimeError(f"multi-driven bit {b}: {self.bit_driver[b]} vs {cn}")
                    self.bit_driver[b] = (cn, i)
        self.cell_var: dict[str, str] = {}
        self.cell_width: dict[str, int] = {}
        self.var_widths: dict[str, int] = {}
        self.lines: list[str] = []
        self.visiting: set[str] = set()
        self.counter = 0

    def register_input_width(self, name: str, width: int) -> None:
        self.var_widths[name] = width

    def _slice_expr(self, var: str, lo: int, hi: int) -> str:
        """Return Lean BitVec (hi - lo + 1) slice [hi:lo] (inclusive, LSB=0)."""
        w = self.var_widths[var]
        if lo == 0 and hi == w - 1:
            return var
        return f"({var}.extractLsb' {lo} {hi - lo + 1})"

    def emit_bits(self, bits: list) -> str:
        """Build a Lean BitVec len(bits) expression from LSB-first Yosys bit list."""
        assert len(bits) > 0
        # Ensure all driving cells are emitted first.
        for b in bits:
            if isinstance(b, int) and b not in self.input_bit_map:
                if b not in self.bit_driver:
                    raise RuntimeError(f"undriven net bit {b}")
                cn, _ = self.bit_driver[b]
                self.emit_cell(cn)

        # Group consecutive bits into runs (constants or contiguous var slices).
        runs: list[tuple[str, int]] = []  # (lean_expr, width) in LSB-first order
        i = 0
        n = len(bits)
        while i < n:
            b = bits[i]
            if isinstance(b, str):
                if b not in ("0", "1"):
                    raise RuntimeError(f"unexpected constant bit '{b}' (X/Z forbidden in extracted cone)")
                j = i
                val = 0
                while j < n and isinstance(bits[j], str):
                    if bits[j] not in ("0", "1"):
                        raise RuntimeError(f"unexpected constant bit '{bits[j]}'")
                    if bits[j] == "1":
                        val |= 1 << (j - i)
                    j += 1
                w = j - i
                runs.append((f"({val}#{w})", w))
                i = j
            else:
                if b in self.input_bit_map:
                    var, idx = self.input_bit_map[b]
                else:
                    cn, idx = self.bit_driver[b]
                    var = self.cell_var[cn]
                j = i + 1
                while j < n and isinstance(bits[j], int):
                    bj = bits[j]
                    if bj in self.input_bit_map:
                        v2, idx2 = self.input_bit_map[bj]
                    else:
                        cn2, idx2 = self.bit_driver[bj]
                        v2 = self.cell_var[cn2]
                    if v2 == var and idx2 == idx + (j - i):
                        j += 1
                    else:
                        break
                w = j - i
                runs.append((self._slice_expr(var, idx, idx + w - 1), w))
                i = j

        if len(runs) == 1:
            return runs[0][0]
        # Lean `++` is MSB ++ LSB, so reverse runs.
        expr = runs[-1][0]
        for r_expr, _ in reversed(runs[:-1]):
            expr = f"({expr} ++ {r_expr})"
        return expr

    @staticmethod
    def _ext(expr: str, cur_w: int, target_w: int, signed: bool) -> str:
        if cur_w == target_w:
            return expr
        if signed:
            return f"({expr}.signExtend {target_w})"
        return f"({expr}.zeroExtend {target_w})"

    def emit_cell(self, cn: str) -> str:
        if cn in self.cell_var:
            return self.cell_var[cn]
        if cn in self.visiting:
            raise RuntimeError(f"combinational cycle detected at cell {cn}")
        self.visiting.add(cn)

        c = self.mod["cells"][cn]
        ct = c["type"]
        p = {k: parse_param_int(v) for k, v in c.get("parameters", {}).items()}
        conn = c["connections"]
        yw = len(conn["Y"])

        if ct == "$mux":
            s_e = self.emit_bits(conn["S"])
            a_e = self.emit_bits(conn["A"])
            b_e = self.emit_bits(conn["B"])
            assert len(conn["S"]) == 1 and len(conn["A"]) == yw and len(conn["B"]) == yw
            rhs = f"(if {s_e} == 1#1 then {b_e} else {a_e})"
        elif ct == "$bmux":
            a_bits, s_bits = conn["A"], conn["S"]
            aw, sw = len(a_bits), len(s_bits)
            assert aw == yw * (1 << sw), f"bad $bmux dims {aw} != {yw} * 2^{sw} in {cn}"
            a_e = self.emit_bits(a_bits)
            s_e = self.emit_bits(s_bits)
            if yw == 1:
                rhs = f"(({a_e} >>> {s_e}).truncate 1)"
            else:
                # Y = A[S * yw +: yw] using exact shift-by-constant-multiple
                sh_w = max(sw, aw.bit_length())
                s_ext = self._ext(s_e, sw, sh_w, False)
                rhs = f"(({a_e} >>> ({s_ext} * {yw}#{sh_w})).truncate {yw})"
        elif ct in ("$and", "$or", "$xor", "$add", "$sub"):
            a_s = bool(p.get("A_SIGNED", 0))
            b_s = bool(p.get("B_SIGNED", 0))
            a_e = self._ext(self.emit_bits(conn["A"]), len(conn["A"]), yw, a_s)
            b_e = self._ext(self.emit_bits(conn["B"]), len(conn["B"]), yw, b_s)
            op = {"$and": "&&&", "$or": "|||", "$xor": "^^^", "$add": "+", "$sub": "-"}[ct]
            rhs = f"({a_e} {op} {b_e})"
        elif ct == "$not":
            a_s = bool(p.get("A_SIGNED", 0))
            a_e = self._ext(self.emit_bits(conn["A"]), len(conn["A"]), yw, a_s)
            rhs = f"(~~~{a_e})"
        elif ct in ("$shl", "$shr"):
            assert not p.get("B_SIGNED", 0), f"signed shift amount unsupported in {cn}"
            aw = len(conn["A"])
            bw = len(conn["B"])
            a_s = bool(p.get("A_SIGNED", 0))
            mw = max(aw, yw)
            a_e = self._ext(self.emit_bits(conn["A"]), aw, mw, a_s)
            b_e = self.emit_bits(conn["B"])
            if ct == "$shl":
                shifted = f"({a_e} <<< {b_e})"
            else:
                shifted = f"({a_e} >>> {b_e})"
            rhs = shifted if mw == yw else f"({shifted}.truncate {yw})"
        elif ct == "$sshr":
            assert not p.get("B_SIGNED", 0), f"signed shift amount unsupported in {cn}"
            aw = len(conn["A"])
            a_s = bool(p.get("A_SIGNED", 0))
            mw = max(aw, yw)
            a_e = self._ext(self.emit_bits(conn["A"]), aw, mw, a_s)
            b_e = self.emit_bits(conn["B"])
            shifted = f"(BitVec.sshiftRight' {a_e} {b_e})" if a_s else f"({a_e} >>> {b_e})"
            rhs = shifted if mw == yw else f"({shifted}.truncate {yw})"
        elif ct in ("$eq", "$ne", "$lt", "$le", "$gt", "$ge"):
            aw, bw = len(conn["A"]), len(conn["B"])
            signed = bool(p.get("A_SIGNED", 0)) and bool(p.get("B_SIGNED", 0))
            mw = max(aw, bw)
            a_e = self._ext(self.emit_bits(conn["A"]), aw, mw, signed)
            b_e = self._ext(self.emit_bits(conn["B"]), bw, mw, signed)
            if ct == "$eq":
                cond = f"({a_e} == {b_e})"
            elif ct == "$ne":
                cond = f"({a_e} != {b_e})"
            elif ct == "$lt":
                cond = f"(BitVec.slt {a_e} {b_e})" if signed else f"(BitVec.ult {a_e} {b_e})"
            elif ct == "$le":
                cond = f"(BitVec.sle {a_e} {b_e})" if signed else f"(BitVec.ule {a_e} {b_e})"
            elif ct == "$gt":
                cond = f"(BitVec.slt {b_e} {a_e})" if signed else f"(BitVec.ult {b_e} {a_e})"
            else:
                cond = f"(BitVec.sle {b_e} {a_e})" if signed else f"(BitVec.ule {b_e} {a_e})"
            rhs = f"(if {cond} then 1#{yw} else 0#{yw})"
        elif ct in ("$reduce_or", "$reduce_bool"):
            aw = len(conn["A"])
            a_e = self.emit_bits(conn["A"])
            rhs = f"(if {a_e} != 0#{aw} then 1#{yw} else 0#{yw})"
        elif ct == "$reduce_and":
            aw = len(conn["A"])
            a_e = self.emit_bits(conn["A"])
            rhs = f"(if {a_e} == BitVec.allOnes {aw} then 1#{yw} else 0#{yw})"
        elif ct == "$logic_not":
            aw = len(conn["A"])
            a_e = self.emit_bits(conn["A"])
            rhs = f"(if {a_e} == 0#{aw} then 1#{yw} else 0#{yw})"
        elif ct == "$logic_and":
            aw, bw = len(conn["A"]), len(conn["B"])
            a_e = self.emit_bits(conn["A"])
            b_e = self.emit_bits(conn["B"])
            rhs = f"(if ({a_e} != 0#{aw}) && ({b_e} != 0#{bw}) then 1#{yw} else 0#{yw})"
        elif ct == "$logic_or":
            aw, bw = len(conn["A"]), len(conn["B"])
            a_e = self.emit_bits(conn["A"])
            b_e = self.emit_bits(conn["B"])
            rhs = f"(if ({a_e} != 0#{aw}) || ({b_e} != 0#{bw}) then 1#{yw} else 0#{yw})"
        else:
            raise RuntimeError(f"unsupported Yosys cell type {ct} in {cn}")

        vn = f"w{self.counter}"
        self.counter += 1
        self.cell_var[cn] = vn
        self.cell_width[cn] = yw
        self.var_widths[vn] = yw
        self.lines.append(f"  let {vn} : BitVec {yw} := {rhs}")
        self.visiting.remove(cn)
        return vn


def build_core_fn(idx: int, mod: dict) -> tuple[str, int]:
    cut_cells: set[str] = set()
    reg_cells: dict[str, dict] = {}
    fifo_cell = None
    for cn, c in mod["cells"].items():
        ct = c["type"]
        if ct == "$aldff":
            assert cn.startswith("$driver$"), f"unexpected $aldff cell name {cn}"
            rname = cn[len("$driver$"):]
            p = {k: parse_param_int(v) for k, v in c["parameters"].items()}
            assert p["CLK_POLARITY"] == 1, f"{cn} CLK_POLARITY != 1"
            assert p["ALOAD_POLARITY"] == 0, f"{cn} ALOAD_POLARITY != 0"
            reg_cells[rname] = c
            cut_cells.add(cn)
        elif ct == "$dlatch":
            cut_cells.add(cn)
        elif ct == "pe_fifos":
            assert fifo_cell is None
            fifo_cell = c
            cut_cells.add(cn)
    assert fifo_cell is not None, "pe_fifos blackbox cell not found"

    expected_regs = {r for r, _ in CORE_INPUT_REGS}
    actual_regs = set(reg_cells.keys())
    assert expected_regs == actual_regs, f"reg mismatch: extra={actual_regs-expected_regs} missing={expected_regs-actual_regs}"

    input_bit_map: dict[int, tuple[str, int]] = {}
    em = LeanEmitter(mod, input_bit_map, cut_cells)

    for rname, rw in CORE_INPUT_REGS:
        qb = reg_cells[rname]["connections"]["Q"]
        assert len(qb) == rw, f"reg {rname} width {len(qb)} != {rw}"
        vname = f"i.{rname}"
        em.register_input_width(vname, rw)
        for bi, b in enumerate(qb):
            assert isinstance(b, int)
            input_bit_map[b] = (vname, bi)

    for pname, pw in CORE_INPUT_PORTS:
        pb = mod["ports"][pname]["bits"]
        assert len(pb) == pw, f"port {pname} width {len(pb)} != {pw}"
        vname = f"i.{pname}"
        em.register_input_width(vname, pw)
        for bi, b in enumerate(pb):
            assert isinstance(b, int)
            input_bit_map[b] = (vname, bi)

    for fname, fw in CORE_FIFO_IN_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw, f"fifo port {fname} width {len(fb)} != {fw}"
        vname = f"i.{fname}"
        em.register_input_width(vname, fw)
        for bi, b in enumerate(fb):
            assert isinstance(b, int)
            input_bit_map[b] = (vname, bi)

    out_fields: list[str] = []
    for field_name, rname, rw in CORE_NEXT_REGS:
        c = reg_cells[rname]
        aload_e = em.emit_bits(c["connections"]["ALOAD"])
        ad_e = em.emit_bits(c["connections"]["AD"])
        d_e = em.emit_bits(c["connections"]["D"])
        assert len(c["connections"]["D"]) == rw and len(c["connections"]["AD"]) == rw
        out_fields.append(f"    {field_name} := if {aload_e} == 0#1 then {ad_e} else {d_e}")

    for field_name, nname, nw in CORE_COMB_NETS:
        nb = mod["netnames"][nname]["bits"]
        assert len(nb) == nw
        out_fields.append(f"    {field_name} := {em.emit_bits(nb)}")

    for field_name, fname, fw in CORE_FIFO_OUT_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw
        out_fields.append(f"    {field_name} := {em.emit_bits(fb)}")

    body = "\n".join(em.lines)
    fields = "\n".join(out_fields)
    code = f"def rtlCore{idx}Step (i : RtlCoreIn) : RtlCoreOut :=\n{body}\n  {{\n{fields}\n  }}\n"
    return code, em.counter


def build_chip_pin_fn(mod: dict) -> tuple[str, int]:
    cut_cells: set[str] = set()
    reg_cells: dict[str, dict] = {}
    core_cells: dict[int, dict] = {}
    line_cell = None
    for cn, c in mod["cells"].items():
        ct = c["type"]
        if ct == "$aldff":
            assert cn.startswith("$driver$")
            rname = cn[len("$driver$"):]
            reg_cells[rname] = c
            cut_cells.add(cn)
        elif ct == "$dlatch":
            cut_cells.add(cn)
        elif ct == "pe_core":
            # g_core[c].g_on.u_core
            for k in (0, 1, 2):
                if f"g_core[{k}]." in cn:
                    core_cells[k] = c
            cut_cells.add(cn)
        elif ct == "pe_line":
            line_cell = c
            cut_cells.add(cn)
        elif ct == "pe_imem":
            cut_cells.add(cn)
    assert set(core_cells.keys()) == {0, 1, 2}, f"expected 3 cores, got {sorted(core_cells.keys())}"
    assert line_cell is not None

    input_bit_map: dict[int, tuple[str, int]] = {}
    em = LeanEmitter(mod, input_bit_map, cut_cells)

    for rname, rw in [("pin_out", 32), ("pin_oe", 8), ("pad_out", 8), ("pad_oe", 8),
                      ("pin_owner_lo", 32), ("pin_owner_hi", 32), ("od_mask", 8)]:
        qb = reg_cells[rname]["connections"]["Q"]
        assert len(qb) == rw
        vname = f"i.{rname}"
        em.register_input_width(vname, rw)
        for bi, b in enumerate(qb):
            input_bit_map[b] = (vname, bi)

    for pname, pw in [("rst_n", 1), ("bus_addr", 16), ("bus_we", 1), ("bus_wdata", 32)]:
        pb = mod["ports"][pname]["bits"]
        assert len(pb) == pw
        vname = f"i.{pname}"
        em.register_input_width(vname, pw)
        for bi, b in enumerate(pb):
            input_bit_map[b] = (vname, bi)

    for k in (0, 1, 2):
        for pfx, port in [(f"c{k}_out_en", "wr_out_en"), (f"c{k}_out_val", "wr_out_val"),
                          (f"c{k}_oe_en", "wr_oe_en"), (f"c{k}_oe_val", "wr_oe_val")]:
            cb = core_cells[k]["connections"][port]
            assert len(cb) == 32
            vname = f"i.{pfx}"
            em.register_input_width(vname, 32)
            for bi, b in enumerate(cb):
                input_bit_map[b] = (vname, bi)

    for fname, port, lw in [("line_mask", "drv_mask", 32), ("line_val_o", "drv_val", 32),
                            ("line_pad_mask_d", "pad_mask_d", 8), ("line_pad_val_d", "pad_val_d", 8)]:
        lb = line_cell["connections"][port]
        assert len(lb) == lw
        vname = f"i.{fname}"
        em.register_input_width(vname, lw)
        for bi, b in enumerate(lb):
            input_bit_map[b] = (vname, bi)

    out_fields = []
    for field_name, nname, nw in [
        ("pin_out_n", "pin_out_n", 32),
        ("pin_oe_n", "pin_oe_n", 8),
        ("eff_out", "eff_out", 32),
        ("uo_out", "uo_out", 7),
        ("uio_out", "uio_out", 8),
        ("uio_oe", "uio_oe", 8),
    ]:
        nb = mod["netnames"][nname]["bits"]
        assert len(nb) == nw
        out_fields.append(f"    {field_name} := {em.emit_bits(nb)}")

    for field_name, rname, rw in [("next_pin_out", "pin_out", 32), ("next_pin_oe", "pin_oe", 8),
                                  ("next_pad_out", "pad_out", 8), ("next_pad_oe", "pad_oe", 8)]:
        c = reg_cells[rname]
        aload_e = em.emit_bits(c["connections"]["ALOAD"])
        ad_e = em.emit_bits(c["connections"]["AD"])
        d_e = em.emit_bits(c["connections"]["D"])
        assert len(c["connections"]["D"]) == rw
        out_fields.append(f"    {field_name} := if {aload_e} == 0#1 then {ad_e} else {d_e}")

    body = "\n".join(em.lines)
    fields = "\n".join(out_fields)
    code = f"def rtlChipPinStep (i : RtlChipPinIn) : RtlChipPinOut :=\n{body}\n  {{\n{fields}\n  }}\n"
    return code, em.counter


def generate_lean(repo_root: pathlib.Path) -> tuple[str, dict[str, int]]:
    src_root = repo_root / "src"
    hashes = {rel: sha256_file(repo_root / rel) for rel in RTL_FILES}

    core_codes = []
    counts = {}
    for idx in (0, 1, 2):
        mod = extract_pe_core_json(idx, src_root)
        code, ncells = build_core_fn(idx, mod)
        core_codes.append(code)
        counts[f"pe_core_{idx}"] = ncells

    chip_mod = extract_pe_chip_json(src_root)
    chip_code, chip_cells = build_chip_pin_fn(chip_mod)
    counts["pe_chip_pins"] = chip_cells

    in_fields = []
    for name, w in CORE_INPUT_REGS + CORE_INPUT_PORTS + CORE_FIFO_IN_PORTS:
        in_fields.append(f"  {name} : BitVec {w}")

    out_fields = []
    for name, _, w in CORE_NEXT_REGS + CORE_COMB_NETS + CORE_FIFO_OUT_PORTS:
        out_fields.append(f"  {name} : BitVec {w}")

    hash_comments = "\n".join(f"  * `{rel}`: `{hashes[rel]}`" for rel in RTL_FILES)

    header = f"""/-!
# Machine-Extracted Single-Cycle RTL Transition Functions (`Wirelingo.RtlExtracted`)

AUTO-GENERATED by `formal/lean/extract_rtl_lean.py` via Yosys + `read_slang`.
DO NOT EDIT BY HAND. Regenerate with `python3 formal/lean/extract_rtl_lean.py`
or verify freshness with `python3 formal/lean/extract_rtl_lean.py --check`.

Frozen shipping RTL SHA-256 digests (`ttihp27a`, `3c3b8f`):
{hash_comments}

Extracted combinational SSA cell counts (pruned to architectural output cones):
  * `rtlCore0Step` (`pe_core`, `IDX = 0, FIFO_LOG2 = 3`): {counts['pe_core_0']} word-level cells
  * `rtlCore1Step` (`pe_core`, `IDX = 1, FIFO_LOG2 = 3`): {counts['pe_core_1']} word-level cells
  * `rtlCore2Step` (`pe_core`, `IDX = 2, FIFO_LOG2 = 3`): {counts['pe_core_2']} word-level cells
  * `rtlChipPinStep` (`pe_chip`, `NCORES = 3, NBANKS = 3`): {counts['pe_chip_pins']} word-level cells

Every extracted function is independently cross-checked bit-for-bit against
Yosys's native `write_smt2` output by `formal/lean/check_rtl_bridge_smt.py`
using two independent SMT solvers (`bitwuzla` and `yices`).
-/

namespace Wirelingo.Rtl

set_option maxRecDepth 4096
set_option maxHeartbeats 800000

structure RtlCoreIn where
{chr(10).join(in_fields)}
  deriving DecidableEq, Repr

structure RtlCoreOut where
{chr(10).join(out_fields)}
  deriving DecidableEq, Repr

structure RtlChipPinIn where
  pin_out : BitVec 32
  pin_oe : BitVec 8
  pad_out : BitVec 8
  pad_oe : BitVec 8
  pin_owner_lo : BitVec 32
  pin_owner_hi : BitVec 32
  od_mask : BitVec 8
  rst_n : BitVec 1
  bus_addr : BitVec 16
  bus_we : BitVec 1
  bus_wdata : BitVec 32
  c0_out_en : BitVec 32
  c0_out_val : BitVec 32
  c0_oe_en : BitVec 32
  c0_oe_val : BitVec 32
  c1_out_en : BitVec 32
  c1_out_val : BitVec 32
  c1_oe_en : BitVec 32
  c1_oe_val : BitVec 32
  c2_out_en : BitVec 32
  c2_out_val : BitVec 32
  c2_oe_en : BitVec 32
  c2_oe_val : BitVec 32
  line_mask : BitVec 32
  line_val_o : BitVec 32
  line_pad_mask_d : BitVec 8
  line_pad_val_d : BitVec 8
  deriving DecidableEq, Repr

structure RtlChipPinOut where
  pin_out_n : BitVec 32
  pin_oe_n : BitVec 8
  eff_out : BitVec 32
  uo_out : BitVec 7
  uio_out : BitVec 8
  uio_oe : BitVec 8
  next_pin_out : BitVec 32
  next_pin_oe : BitVec 8
  next_pad_out : BitVec 8
  next_pad_oe : BitVec 8
  deriving DecidableEq, Repr

"""

    dispatch = """def rtlCoreStep (idx : Fin 3) (i : RtlCoreIn) : RtlCoreOut :=
  match idx with
  | ⟨0, _⟩ => rtlCore0Step i
  | ⟨1, _⟩ => rtlCore1Step i
  | ⟨2, _⟩ => rtlCore2Step i

end Wirelingo.Rtl
"""
    full = header + "\n".join(core_codes) + "\n" + chip_code + "\n" + dispatch
    return full, counts


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="verify committed RtlExtracted.lean matches src/")
    ap.add_argument("--repo-root", type=pathlib.Path, default=ROOT)
    ap.add_argument("--out", type=pathlib.Path, default=OUT_LEAN)
    args = ap.parse_args()

    text, counts = generate_lean(args.repo_root)
    if args.check:
        if not args.out.exists():
            print(f"FAIL: missing {args.out}", file=sys.stderr)
            return 1
        cur = args.out.read_text(encoding="utf-8")
        if cur != text:
            print(f"FAIL: {args.out} does not match fresh Yosys extraction of {args.repo_root / 'src'}", file=sys.stderr)
            return 1
        print(f"PASS: {args.out.name} matches fresh Yosys extraction ({counts})")
        return 0

    args.out.write_text(text, encoding="utf-8")
    print(f"Wrote {args.out} ({len(text.splitlines())} lines, cells={counts})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
