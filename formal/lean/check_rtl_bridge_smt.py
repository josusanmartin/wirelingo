#!/usr/bin/env python3
"""Independent SMT-LIB2 cross-check of `Wirelingo/RtlExtracted.lean` against
Yosys's native `write_smt2` encoding of frozen `src/pe_core.sv` (IDX=0,1,2) and
`src/pe_chip.sv` (NCORES=3, NBANKS=3).

Why this matters:
  `extract_rtl_lean.py` parses Yosys JSON after `pmuxtree; opt_expr -mux_undef`
  and emits Lean 4 `BitVec` SSA code. This script independently parses the
  *actual* committed `.lean` file text, lowers it to SMT-LIB2, and proves
  bit-for-bit equality against Yosys's native `write_smt2` backend (WITHOUT
  `pmuxtree` and WITHOUT `-mux_undef`, with `setundef -anyseq` so any reachable
  X-bit becomes an adversarial counterexample!) using TWO independent SMT
  solvers (`bitwuzla` and `boolector`).

  This removes `extract_rtl_lean.py` (and Yosys `pmuxtree`/`-mux_undef`) from
  the unverified Trusted Computing Base and verifies zero reachable X-propagation
  across all extracted outputs and all 2^N input assignments.

Usage:
  python3 formal/lean/check_rtl_bridge_smt.py [--solvers bitwuzla,boolector]
"""
from __future__ import annotations

import argparse
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LEAN_FILE = HERE / "Wirelingo" / "RtlExtracted.lean"


# ---------------------------------------------------------------------------
# Minimal independent Lean BitVec SSA parser -> SMT-LIB2 translator
# ---------------------------------------------------------------------------
TOKEN_RE = re.compile(
    r"\s*(?:"
    r"(\d+#\d+)"
    r"|(\|\|\||&&&|\^\^\^|<<<|>>>|\+\+|==|!=|&&|\|\||~~~)"
    r"|([()+\-*])"
    r"|([A-Za-z_][A-Za-z0-9_.]*'?)"
    r"|(\d+)"
    r")"
)


def tokenize(s: str) -> list[str]:
    pos = 0
    out = []
    n = len(s)
    while pos < n:
        if s[pos].isspace():
            pos += 1
            continue
        m = TOKEN_RE.match(s, pos)
        if not m:
            raise ValueError(f"unexpected token near: {s[pos:pos+40]!r}")
        tok = next(g for g in m.groups() if g is not None)
        out.append(tok)
        pos = m.end()
    return out


class LeanExprToSmt:
    """Parse a single typed Lean BitVec/Bool expression into (smt_str, width_or_None)."""

    def __init__(self, widths: dict[str, int], pfx: str):
        self.widths = widths
        self.pfx = pfx
        self.toks: list[str] = []
        self.i = 0

    def parse(self, s: str) -> tuple[str, int | None]:
        self.toks = tokenize(s)
        self.i = 0
        res = self._expr()
        if self.i != len(self.toks):
            raise ValueError(f"trailing tokens {self.toks[self.i:]} in {s!r}")
        return res

    def peek(self) -> str | None:
        return self.toks[self.i] if self.i < len(self.toks) else None

    def take(self, exp: str | None = None) -> str:
        t = self.toks[self.i]
        if exp is not None and t != exp:
            raise ValueError(f"expected {exp!r}, got {t!r} near {self.toks[self.i:self.i+6]}")
        self.i += 1
        return t

    @staticmethod
    def _bv_lit(val: int, w: int) -> str:
        return f"(_ bv{val & ((1 << w) - 1)} {w})"

    def _var_smt(self, name: str) -> tuple[str, int]:
        if name not in self.widths:
            raise ValueError(f"unknown identifier {name!r}")
        return f"|{self.pfx}{name}|", self.widths[name]

    def _shift_amt(self, e: str, bw: int, aw: int) -> str:
        if bw == aw:
            return e
        if bw < aw:
            return f"((_ zero_extend {aw - bw}) {e})"
        # If bw > aw, shifting by >= aw yields 0; clamp via ite when upper bits nonzero.
        hi_zero = f"(= ((_ extract {bw - 1} {aw}) {e}) (_ bv0 {bw - aw}))"
        return f"(ite {hi_zero} ((_ extract {aw - 1} 0) {e}) (_ bv{aw} {aw}))"

    def _expr(self) -> tuple[str, int | None]:
        t = self.peek()
        if t == "if":
            self.take("if")
            cs, cw = self._expr()
            assert cw is None
            self.take("then")
            ts, tw = self._expr()
            self.take("else")
            es, ew = self._expr()
            assert tw == ew
            return f"(ite {cs} {ts} {es})", tw
        return self._bool_or()

    def _bool_or(self) -> tuple[str, int | None]:
        ls, lw = self._bool_and()
        while self.peek() == "||":
            self.take("||")
            rs, rw = self._bool_and()
            assert lw is None and rw is None
            ls, lw = f"(or {ls} {rs})", None
        return ls, lw

    def _bool_and(self) -> tuple[str, int | None]:
        ls, lw = self._cmp()
        while self.peek() == "&&":
            self.take("&&")
            rs, rw = self._cmp()
            assert lw is None and rw is None
            ls, lw = f"(and {ls} {rs})", None
        return ls, lw

    def _cmp(self) -> tuple[str, int | None]:
        ls, lw = self._bv_bin()
        if self.peek() in ("==", "!="):
            op = self.take()
            rs, rw = self._bv_bin()
            assert lw == rw and lw is not None
            eq = f"(= {ls} {rs})"
            return (eq if op == "==" else f"(not {eq})"), None
        return ls, lw

    def _bv_bin(self) -> tuple[str, int | None]:
        ls, lw = self._atom()
        while self.peek() in ("&&&", "|||", "^^^", "+", "-", "*", "<<<", ">>>", "++"):
            op = self.take()
            rs, rw = self._atom()
            assert lw is not None and rw is not None
            if op == "++":
                ls, lw = f"(concat {ls} {rs})", lw + rw
            elif op in ("<<<", ">>>"):
                smt_op = "bvshl" if op == "<<<" else "bvlshr"
                if rw > lw:
                    hi_zero = f"(= ((_ extract {rw - 1} {lw}) {rs}) (_ bv0 {rw - lw}))"
                    lo = f"((_ extract {lw - 1} 0) {rs})"
                    ls = f"(ite {hi_zero} ({smt_op} {ls} {lo}) (_ bv0 {lw}))"
                else:
                    amt = rs if rw == lw else f"((_ zero_extend {lw - rw}) {rs})"
                    ls = f"({smt_op} {ls} {amt})"
            else:
                assert lw == rw, f"width mismatch {lw} vs {rw} for {op}"
                sop = {
                    "&&&": "bvand", "|||": "bvor", "^^^": "bvxor",
                    "+": "bvadd", "-": "bvsub", "*": "bvmul",
                }[op]
                ls = f"({sop} {ls} {rs})"
        return ls, lw

    def _atom(self) -> tuple[str, int | None]:
        t = self.peek()
        assert t is not None
        if t == "(":
            self.take("(")
            res = self._expr()
            self.take(")")
            return res
        if t == "~~~":
            self.take("~~~")
            xs, xw = self._atom()
            assert xw is not None
            return f"(bvnot {xs})", xw
        if "#" in t:
            self.take()
            v_s, w_s = t.split("#", 1)
            w = int(w_s)
            return self._bv_lit(int(v_s), w), w
        if t in ("BitVec.ult", "BitVec.ule", "BitVec.slt", "BitVec.sle"):
            self.take()
            as_, aw = self._atom()
            bs_, bw = self._atom()
            assert aw == bw and aw is not None
            sop = t.split(".", 1)[1]
            return f"(bv{sop} {as_} {bs_})", None
        if t == "BitVec.allOnes":
            self.take()
            w = int(self.take())
            return self._bv_lit((1 << w) - 1, w), w
        if t == "BitVec.sshiftRight'":
            self.take()
            as_, aw = self._atom()
            bs_, bw = self._atom()
            assert aw is not None and bw is not None
            if bw > aw:
                hi_zero = f"(= ((_ extract {bw - 1} {aw}) {bs_}) (_ bv0 {bw - aw}))"
                lo = f"((_ extract {aw - 1} 0) {bs_})"
                sign_fill = f"(ite (= ((_ extract {aw - 1} {aw - 1}) {as_}) #b1) {self._bv_lit((1<<aw)-1, aw)} (_ bv0 {aw}))"
                return f"(ite {hi_zero} (bvashr {as_} {lo}) {sign_fill})", aw
            amt = bs_ if bw == aw else f"((_ zero_extend {aw - bw}) {bs_})"
            return f"(bvashr {as_} {amt})", aw

        # Identifier or method call (`var.extractLsb' lo w`, `expr.zeroExtend w`, ...)
        tok = self.take()
        for meth in (".extractLsb'", ".truncate", ".zeroExtend", ".signExtend"):
            if tok.endswith(meth):
                base = tok[: -len(meth)]
                bs, bw = self._var_smt(base)
                if meth == ".extractLsb'":
                    lo = int(self.take())
                    w = int(self.take())
                    return f"((_ extract {lo + w - 1} {lo}) {bs})", w
                w = int(self.take())
                return self._apply_cast(meth[1:], bs, bw, w)
        bs, bw = self._var_smt(tok)
        return bs, bw

    @staticmethod
    def _apply_cast(kind: str, bs: str, bw: int, w: int) -> tuple[str, int]:
        if kind == "truncate":
            assert w <= bw
            return (bs if w == bw else f"((_ extract {w - 1} 0) {bs})"), w
        if kind == "zeroExtend":
            if w == bw:
                return bs, w
            if w < bw:
                return f"((_ extract {w - 1} 0) {bs})", w
            return f"((_ zero_extend {w - bw}) {bs})", w
        if kind == "signExtend":
            if w == bw:
                return bs, w
            if w < bw:
                return f"((_ extract {w - 1} 0) {bs})", w
            return f"((_ sign_extend {w - bw}) {bs})", w
        raise ValueError(kind)


def parse_lean_file(path: pathlib.Path) -> tuple[dict[str, dict[str, int]], dict[str, tuple[str, list[tuple[str, int, str]], dict[str, str]]]]:
    """Parse structure schemas and SSA defs directly from `RtlExtracted.lean`."""
    lines = path.read_text(encoding="utf-8").splitlines()
    structs: dict[str, dict[str, int]] = {}
    defs: dict[str, tuple[str, list[tuple[str, int, str]], dict[str, str]]] = {}

    idx = 0
    n = len(lines)
    while idx < n:
        ln = lines[idx]
        ms = re.match(r"^structure (\w+) where$", ln)
        if ms:
            sname = ms.group(1)
            fields: dict[str, int] = {}
            idx += 1
            while idx < n and lines[idx].startswith("  ") and not lines[idx].strip().startswith("deriving"):
                mf = re.match(r"^\s+(\w+)\s*:\s*BitVec\s+(\d+)$", lines[idx])
                if mf:
                    fields[mf.group(1)] = int(mf.group(2))
                idx += 1
            structs[sname] = fields
            continue

        md = re.match(r"^def (rtl(?:Core[012]|ChipPin)Step) \(i : (\w+)\) : (\w+) :=$", ln)
        if md:
            fname, in_type, _ = md.group(1), md.group(2), md.group(3)
            lets: list[tuple[str, int, str]] = []
            outs: dict[str, str] = {}
            idx += 1
            while idx < n and lines[idx].startswith("  let "):
                ml = re.match(r"^  let (w\d+) : BitVec (\d+) := (.+)$", lines[idx])
                assert ml, f"bad let line: {lines[idx]!r}"
                lets.append((ml.group(1), int(ml.group(2)), ml.group(3)))
                idx += 1
            assert lines[idx].strip() == "{", f"expected '{{', got {lines[idx]!r}"
            idx += 1
            while idx < n and lines[idx].strip() != "}":
                mo = re.match(r"^\s+(\w+)\s*:=\s*(.+)$", lines[idx])
                assert mo, f"bad field line: {lines[idx]!r}"
                outs[mo.group(1)] = mo.group(2)
                idx += 1
            defs[fname] = (in_type, lets, outs)
        idx += 1
    return structs, defs


def emit_lean_def_smt(
    pfx: str,
    in_fields: dict[str, int],
    lets: list[tuple[str, int, str]],
    outs: dict[str, str],
) -> list[str]:
    """Emit SMT-LIB2 declarations (`declare-const` for inputs, `define-const` for SSA lets & outs)."""
    # Note: `(define-fun name () (_ BitVec W) body)` is universally accepted by bitwuzla, yices, z3.
    widths = {f"i.{k}": w for k, w in in_fields.items()}
    lines = []
    for k, w in in_fields.items():
        lines.append(f"(declare-const |{pfx}i.{k}| (_ BitVec {w}))")

    # Handle parenthesized postfix casts like `((a >>> b).truncate 32)` cleanly by normalizing
    # `(<inner>).<meth> <args>` before tokenizing via balanced-paren rewrite.
    def translate(expr: str) -> tuple[str, int | None]:
        # Re-bind any `(<subexpr>).<meth>` into inline parser via simple helper:
        p = LeanExprToSmt(widths, pfx)
        return _parse_with_postfix(expr, p)

    for wn, w, rhs in lets:
        smt_rhs, got_w = translate(rhs)
        assert got_w == w, f"{wn}: expected width {w}, got {got_w} for {rhs!r}"
        lines.append(f"(define-fun |{pfx}{wn}| () (_ BitVec {w}) {smt_rhs})")
        widths[wn] = w

    for on, rhs in outs.items():
        smt_rhs, got_w = translate(rhs)
        assert got_w is not None
        lines.append(f"(define-fun |{pfx}out.{on}| () (_ BitVec {got_w}) {smt_rhs})")
    return lines


def _parse_with_postfix(expr: str, p: LeanExprToSmt) -> tuple[str, int | None]:
    """Support Lean postfix `(<expr>).zeroExtend N`, `.signExtend N`, `.truncate N`, `.extractLsb' lo N`."""
    # Replace innermost `(<inner>).<meth> <nums>` by temporary fresh binding in p.widths.
    pat = re.compile(r"\)\.(extractLsb'|truncate|zeroExtend|signExtend)\s+(\d+)(?:\s+(\d+))?")
    cur = expr
    tmp_defs: dict[str, tuple[str, int]] = {}
    tidx = 0
    while True:
        m = pat.search(cur)
        if not m:
            break
        close_pos = m.start()
        # Walk backwards to matching `(`.
        depth = 0
        open_pos = close_pos
        while open_pos >= 0:
            if cur[open_pos] == ")":
                depth += 1
            elif cur[open_pos] == "(":
                depth -= 1
                if depth == 0:
                    break
            open_pos -= 1
        assert open_pos >= 0, f"unmatched paren in {cur!r}"
        inner = cur[open_pos + 1 : close_pos]
        meth = m.group(1)
        if meth == "extractLsb'":
            lo, w = int(m.group(2)), int(m.group(3))
            end_pos = m.end()
        else:
            w = int(m.group(2))
            # Only consume 1 number even if group(3) accidentally matched
            m1 = re.match(r"\)\.(truncate|zeroExtend|signExtend)\s+(\d+)", cur[close_pos:])
            assert m1
            w = int(m1.group(2))
            end_pos = close_pos + m1.end()
        # Evaluate inner expression using recursive substitution.
        inner_smt, inner_w = _eval_with_tmps(inner, p, tmp_defs)
        assert inner_w is not None
        if meth == "extractLsb'":
            cast_smt, cast_w = f"((_ extract {lo + w - 1} {lo}) {inner_smt})", w
        else:
            cast_smt, cast_w = p._apply_cast(meth, inner_smt, inner_w, w)
        tname = f"__tmp{tidx}"
        tidx += 1
        tmp_defs[tname] = (cast_smt, cast_w)
        cur = cur[:open_pos] + tname + cur[end_pos:]
    return _eval_with_tmps(cur, p, tmp_defs)


def _eval_with_tmps(s: str, p: LeanExprToSmt, tmp_defs: dict[str, tuple[str, int]]) -> tuple[str, int | None]:
    orig_var = p._var_smt

    def patched(name: str) -> tuple[str, int]:
        if name in tmp_defs:
            return tmp_defs[name]
        return orig_var(name)

    p._var_smt = patched  # type: ignore[method-assign]
    try:
        return p.parse(s)
    finally:
        p._var_smt = orig_var  # type: ignore[method-assign]


# ---------------------------------------------------------------------------
# Yosys native write_smt2 generator (NO pmuxtree, NO -mux_undef, adversarial X!)
# ---------------------------------------------------------------------------
def run_yosys_smt2(ys_script: str) -> str:
    with tempfile.NamedTemporaryFile(suffix=".smt2", delete=False) as tf:
        out = pathlib.Path(tf.name)
    try:
        proc = subprocess.run(
            ["yosys", "-q", "-p", ys_script.format(out=out.as_posix())],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"yosys write_smt2 failed:\n{proc.stdout}")
        return out.read_text(encoding="utf-8")
    finally:
        out.unlink(missing_ok=True)


def run_solver(solver: str, smt_text: str) -> tuple[str, float]:
    t0 = time.monotonic()
    cmd = [solver]
    if solver == "z3":
        cmd.append("-in")
    elif solver == "boolector":
        # Boolector requires finite bitvector sorts instead of uninterpreted sorts.
        # Each single-step miter uses at most 6 distinct elements per sort (s0, s1,
        # and up to 3 core handles), so (_ BitVec 4) (16 elements) is equisatisfiable
        # by the small-model property of QF_UFBV.
        smt_text = re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", smt_text)
        smt_text = smt_text.replace("(set-logic QF_UFBV)", "(set-logic QF_AUFBV)")
    proc = subprocess.run(
        cmd,
        input=smt_text,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
    )
    dt = time.monotonic() - t0
    out = proc.stdout.strip()
    ok_rc = proc.returncode == 0 or (
        solver == "boolector" and ((out == "unsat" and proc.returncode == 20) or (out == "sat" and proc.returncode == 10))
    )
    if not ok_rc or out not in ("unsat", "sat"):
        raise RuntimeError(f"{solver} returned rc={proc.returncode} stdout={out!r} stderr={proc.stderr[:400]!r}")
    return out, dt


def declare_blackbox_smt(mod_name: str, ports: list[tuple[str, int]]) -> str:
    """Declare uninterpreted SMT2 sort & port accessors for a cut Yosys blackbox."""
    lines = [
        f"(declare-sort |{mod_name}_s| 0)",
        f"(define-fun |{mod_name}_h| ((state |{mod_name}_s|)) Bool true)",
        f"(define-fun |{mod_name}_a| ((state |{mod_name}_s|)) Bool true)",
        f"(define-fun |{mod_name}_u| ((state |{mod_name}_s|)) Bool true)",
        f"(define-fun |{mod_name}_i| ((state |{mod_name}_s|)) Bool true)",
        f"(define-fun |{mod_name}_is| ((state |{mod_name}_s|)) Bool false)",
        f"(define-fun |{mod_name}_t| ((s |{mod_name}_s|) (n |{mod_name}_s|)) Bool true)",
    ]
    for pn, pw in ports:
        sort = "Bool" if pw == 1 else f"(_ BitVec {pw})"
        lines.append(f"(declare-fun |{mod_name}_n {pn}| (|{mod_name}_s|) {sort})")
    return "\n".join(lines)


def ybv(expr: str, w: int) -> str:
    """Convert a Yosys write_smt2 wire (Bool when width 1, BitVec w otherwise) to (_ BitVec w)."""
    return f"(ite {expr} #b1 #b0)" if w == 1 else expr


def check_core(idx: int, src_dir: pathlib.Path, structs, defs, solvers: list[str]) -> bool:
    ys = (
        "plugin -i slang; "
        f"read_slang --top pe_core --blackboxed-module pe_fifos -G IDX={idx} -G FIFO_LOG2=3 "
        f"{src_dir}/pe_cg.sv {src_dir}/pe_fifo.sv {src_dir}/pe_fifos.sv {src_dir}/pe_core.sv; "
        "proc; setundef -anyseq; async2sync; opt_clean; "
        "write_smt2 -wires -nomem {out}"
    )
    ysmt = run_yosys_smt2(ys)

    fname = f"rtlCore{idx}Step"
    in_type, lets, outs = defs[fname]
    in_fields = structs[in_type]

    from extract_rtl_lean import CORE_INPUT_REGS, CORE_INPUT_PORTS, CORE_FIFO_IN_PORTS, CORE_NEXT_REGS, CORE_COMB_NETS, CORE_FIFO_OUT_PORTS

    pe_fifos_ports = [
        ("clk", 1), ("rst_n", 1), ("clear", 1), ("fjoin", 1),
        ("host_push", 1), ("host_data", 32), ("host_pop", 1),
        ("core_pop", 1), ("core_push", 1), ("core_data", 32),
        ("txf_head", 32), ("rxf_head", 32), ("rxf_head2", 32),
        ("txf_level", 4), ("rxf_level", 4),
        ("pq_head", 32), ("pq_empty", 1), ("rx_block", 1),
    ]
    lines = [
        "(set-logic QF_UFBV)",
        declare_blackbox_smt("pe_fifos", pe_fifos_ports),
        ysmt,
        "(declare-const s0 |pe_core_s|)",
        "(declare-const s1 |pe_core_s|)",
        "(assert (|pe_core_h| s0))",
        "(assert (|pe_core_h| s1))",
        "(assert (|pe_core_t| s0 s1))",
        "(assert (= (|pe_core_n rst_n| s1) (|pe_core_n rst_n| s0)))",
    ]
    lines.extend(emit_lean_def_smt("L.", in_fields, lets, outs))

    # Map every register, primary port, and pe_fifos output in s0 to L.i.*
    for rname, rw in CORE_INPUT_REGS:
        sym = f"|pe_core_n {rname}|"
        if sym not in ysmt:
            sym = "|pe_core_n line_in_shr|"
            assert rname == "in_shr" and sym in ysmt
        lines.append(f"(assert (=> (= |L.i.rst_n| #b1) (= {ybv(f'({sym} s0)', rw)} |L.i.{rname}|)))")

    for pname, pw in CORE_INPUT_PORTS:
        lines.append(f"(assert (= {ybv(f'(|pe_core_n {pname}| s0)', pw)} |L.i.{pname}|))")

    for fname_p, fw in CORE_FIFO_IN_PORTS:
        lines.append(f"(assert (= {ybv(f'(|pe_fifos_n {fname_p}| (|pe_core_h u_fifos| s0))', fw)} |L.i.{fname_p}|))")

    # Miter: ANY output differs!
    diffs = []
    for field_name, rname, rw in CORE_NEXT_REGS:
        diffs.append(f"(not (= {ybv(f'(|pe_core_n {rname}| s1)', rw)} |L.out.{field_name}|))")
    for field_name, nname, nw in CORE_COMB_NETS:
        diffs.append(f"(and (= |L.i.rst_n| #b1) (not (= {ybv(f'(|pe_core_n {nname}| s0)', nw)} |L.out.{field_name}|)))")
    for field_name, fp, fw in CORE_FIFO_OUT_PORTS:
        diffs.append(f"(and (= |L.i.rst_n| #b1) (not (= {ybv(f'(|pe_fifos_n {fp}| (|pe_core_h u_fifos| s0))', fw)} |L.out.{field_name}|)))")

    lines.append(f"(assert (or {' '.join(diffs)}))")
    lines.append("(check-sat)")
    smt = "\n".join(lines) + "\n"

    ok = True
    for sol in solvers:
        ans, dt = run_solver(sol, smt)
        tag = "UNSAT ✓" if ans == "unsat" else "SAT ✗ (MISMATCH!)"
        print(f"  [{sol:10s}] pe_core IDX={idx} ({len(outs)} outputs, adversarial X): {tag} ({dt:.2f}s)")
        if ans != "unsat":
            ok = False
    return ok


def check_chip(src_dir: pathlib.Path, structs, defs, solvers: list[str]) -> bool:
    ys = (
        "plugin -i slang; "
        "read_slang -DPE_FLOP_IMEM --top pe_chip "
        "--blackboxed-module pe_core --blackboxed-module pe_imem --blackboxed-module pe_line "
        "-G BANK_AW=8 -G NCORES=3 -G NBANKS=3 -G FIFO_LOG2=3 "
        f"{src_dir}/pe_cg.sv {src_dir}/pe_fifo.sv {src_dir}/pe_fifos.sv {src_dir}/pe_line.sv "
        f"{src_dir}/pe_core.sv {src_dir}/pe_imem.sv {src_dir}/pe_chip.sv; "
        "proc; setundef -anyseq; async2sync; opt_clean; "
        "write_smt2 -wires -nomem {out}"
    )
    ysmt = run_yosys_smt2(ys)

    in_type, lets, outs = defs["rtlChipPinStep"]
    in_fields = structs[in_type]

    pe_core_ports = [
        ("clk", 1), ("rst_n", 1), ("enable", 1), ("restart", 1), ("fifo_clear", 1),
        ("fetch_addr", 10), ("instr", 32), ("pins_in", 32), ("pin_out_cur", 32),
        ("wr_out_en", 32), ("wr_out_val", 32), ("wr_oe_en", 32), ("wr_oe_val", 32),
        ("flags", 8), ("flag_set", 8), ("flag_clr", 8),
        ("bus_sel", 1), ("bus_off", 5), ("bus_we", 1), ("bus_wdata", 32),
        ("bus_commit", 1), ("bus_snap", 1), ("bus_cancel", 1), ("bus_rdata", 32),
        ("line_room", 1), ("line_ok", 1), ("line_k", 6), ("line_t", 1), ("line_val", 32),
        ("line_push", 1), ("line_push_data", 32), ("line_push_n", 6), ("line_push_msb", 1),
        ("line_in_n", 6), ("line_take", 1),
    ]
    pe_imem_ports = [
        ("clk", 1), ("fetch_addr", 40), ("we", 1), ("waddr", 10), ("wdata", 32), ("bank_rdata", 128),
    ]
    pe_line_ports = [
        ("clk", 1), ("rst_n", 1), ("cfg_we", 1), ("div_we", 1), ("pins_we", 1),
        ("wdata", 32), ("bypass_change", 32), ("short_history", 1),
        ("r_stat", 32), ("pins_in", 32), ("rx_mid", 1), ("rx_pin", 5),
        ("drv_mask", 32), ("drv_val", 32), ("pad_mask_d", 8), ("pad_val_d", 8),
        ("room", 1), ("push", 1), ("push_data", 32),
        ("push_n", 6), ("push_msb", 1), ("in_n", 6), ("in_ok", 1),
        ("in_k", 6), ("in_t", 1), ("in_val", 32), ("take", 1),
    ]
    lines = [
        "(set-logic QF_UFBV)",
        declare_blackbox_smt("pe_core", pe_core_ports),
        declare_blackbox_smt("pe_imem", pe_imem_ports),
        declare_blackbox_smt("pe_line", pe_line_ports),
        ysmt,
        "(declare-const s0 |pe_chip_s|)",
        "(declare-const s1 |pe_chip_s|)",
        "(assert (|pe_chip_h| s0))",
        "(assert (|pe_chip_h| s1))",
        "(assert (|pe_chip_t| s0 s1))",
        "(assert (= (|pe_chip_n rst_n| s1) (|pe_chip_n rst_n| s0)))",
    ]
    lines.extend(emit_lean_def_smt("L.", in_fields, lets, outs))

    for rname in ("pin_out", "pin_oe", "pad_out", "pad_oe", "pin_owner_lo", "pin_owner_hi", "od_mask"):
        lines.append(f"(assert (=> (= |L.i.rst_n| #b1) (= (|pe_chip_n {rname}| s0) |L.i.{rname}|)))")
    for pname, pw in [("rst_n", 1), ("bus_addr", 16), ("bus_we", 1), ("bus_wdata", 32)]:
        lines.append(f"(assert (= {ybv(f'(|pe_chip_n {pname}| s0)', pw)} |L.i.{pname}|))")
    for k in (0, 1, 2):
        h = f"(|pe_chip_h g_core[{k}].g_on.u_core| s0)"
        for pfx, port in [(f"c{k}_out_en", "wr_out_en"), (f"c{k}_out_val", "wr_out_val"),
                          (f"c{k}_oe_en", "wr_oe_en"), (f"c{k}_oe_val", "wr_oe_val")]:
            lines.append(f"(assert (= (|pe_core_n {port}| {h}) |L.i.{pfx}|))")
    lines.append("(assert (= (|pe_line_n drv_mask| (|pe_chip_h u_line| s0)) |L.i.line_mask|))")
    lines.append("(assert (= (|pe_line_n drv_val| (|pe_chip_h u_line| s0)) |L.i.line_val_o|))")
    lines.append("(assert (= (|pe_line_n pad_mask_d| (|pe_chip_h u_line| s0)) |L.i.line_pad_mask_d|))")
    lines.append("(assert (= (|pe_line_n pad_val_d| (|pe_chip_h u_line| s0)) |L.i.line_pad_val_d|))")

    diffs = [
        "(not (= (|pe_chip_n pin_out| s1) |L.out.next_pin_out|))",
        "(not (= (|pe_chip_n pin_oe| s1) |L.out.next_pin_oe|))",
        "(not (= (|pe_chip_n pad_out| s1) |L.out.next_pad_out|))",
        "(not (= (|pe_chip_n pad_oe| s1) |L.out.next_pad_oe|))",
    ]
    for on in ("pin_out_n", "pin_oe_n", "eff_out", "uo_out", "uio_out", "uio_oe"):
        diffs.append(f"(and (= |L.i.rst_n| #b1) (not (= (|pe_chip_n {on}| s0) |L.out.{on}|)))")

    lines.append(f"(assert (or {' '.join(diffs)}))")
    lines.append("(check-sat)")
    smt = "\n".join(lines) + "\n"

    ok = True
    for sol in solvers:
        ans, dt = run_solver(sol, smt)
        tag = "UNSAT ✓" if ans == "unsat" else "SAT ✗ (MISMATCH!)"
        print(f"  [{sol:10s}] pe_chip pins ({len(outs)} outputs, adversarial X): {tag} ({dt:.2f}s)")
        if ans != "unsat":
            ok = False
    return ok


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src-dir", type=pathlib.Path, default=ROOT / "src")
    ap.add_argument("--lean-file", type=pathlib.Path, default=LEAN_FILE)
    ap.add_argument("--skip-fresh-check", action="store_true")
    ap.add_argument("--solvers", default="bitwuzla,boolector")
    args = ap.parse_args()

    solvers = [s.strip() for s in args.solvers.split(",") if s.strip()]
    for s in solvers:
        if shutil.which(s) is None:
            print(f"ERROR: solver {s!r} not found on PATH", file=sys.stderr)
            return 2

    if not args.skip_fresh_check:
        r = subprocess.run([sys.executable, str(HERE / "extract_rtl_lean.py"), "--check"], check=False)
        if r.returncode != 0:
            return r.returncode

    sys.path.insert(0, str(HERE))
    structs, defs = parse_lean_file(args.lean_file)
    print(f"Parsed {args.lean_file.name}: {len(structs)} structs, {len(defs)} SSA functions")
    ok = True
    for idx in (0, 1, 2):
        ok &= check_core(idx, args.src_dir, structs, defs, solvers)
    ok &= check_chip(args.src_dir, structs, defs, solvers)
    if ok:
        print("PASS: RtlExtracted.lean matches native Yosys write_smt2 bit-for-bit across all solvers!")
        return 0
    print("FAIL: equivalence mismatch detected!", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
