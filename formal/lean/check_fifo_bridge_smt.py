#!/usr/bin/env python3
"""Independent dual-solver SMT-LIB2 cross-check of `Wirelingo/RtlFifoExtracted.lean`
against Yosys's native `write_smt2` backend on frozen:
  - `src/pe_cg.sv`    (`pe_cg`, `pe_latch #(.W(32))`)
  - `src/pe_fifo.sv`  (`pe_fifo #(.W(32), .LOG2(3))`, latch storage, NO `PE_FIFO_NO_CG`)
  - `src/pe_fifos.sv` (`pe_fifos #(.W(32), .LOG2(3))`, normal 8+8 & joined 16-word FJOIN_TX)

NO `-mux_undef` and NO `pmuxtree` on the Yosys reference path; any remaining `x`
bit is turned into an adversarial symbolic variable (`setundef -anyseq`).
Proves bit-for-bit equality across all 4 targets using TWO independent SMT
solvers (`bitwuzla` and `boolector`, = 8/8 UNSAT), plus verifies embedded SHA-256
digests against `src/`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LEAN_FILE = HERE / "Wirelingo" / "RtlFifoExtracted.lean"

sys.path.insert(0, str(HERE))
import check_rtl_bridge_smt as crb  # noqa: E402
import check_frontend_equiv as cfe  # noqa: E402


def parse_struct(text: str, name: str) -> list[tuple[str, int]]:
    m = re.search(rf"structure {re.escape(name)} where\n(.*?)\n  deriving", text, re.S)
    assert m, f"missing structure {name}"
    fields = []
    for ln in m.group(1).splitlines():
        fm = re.match(r"\s*([A-Za-z0-9_]+)\s*:\s*BitVec\s+(\d+)\s*$", ln)
        assert fm, f"bad field line: {ln!r}"
        fields.append((fm.group(1), int(fm.group(2))))
    return fields


def parse_def(text: str, name: str, in_fields: list[tuple[str, int]]) -> tuple[list[tuple[str, int, str]], dict[str, str]]:
    m = re.search(rf"def {re.escape(name)} \(i : [A-Za-z0-9_]+\) : [A-Za-z0-9_]+ :=\n(.*?)\n(?=\n(?:structure|def|end))", text, re.S)
    assert m, f"missing def {name}"
    body = m.group(1)
    lets: list[tuple[str, int, str]] = []
    idx = body.index("{")
    let_part = body[:idx]
    rec_part = body[idx + 1:body.rindex("}")]
    for ln in let_part.splitlines():
        ln = ln.strip()
        if not ln:
            continue
        lm = re.match(r"let\s+([A-Za-z0-9_]+)\s*:\s*BitVec\s+(\d+)\s*:=\s*(.+)$", ln)
        assert lm, f"bad let line: {ln!r}"
        lets.append((lm.group(1), int(lm.group(2)), lm.group(3)))
    outs: dict[str, str] = {}
    # Split top-level comma-separated field := expr (respecting parens)
    depth = 0
    cur = []
    parts = []
    for ch in rec_part:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append("".join(cur))
            cur = []
            continue
        cur.append(ch)
    if "".join(cur).strip():
        parts.append("".join(cur))
    for p in parts:
        p = p.strip()
        if not p:
            continue
        fn, ex = p.split(":=", 1)
        outs[fn.strip()] = ex.strip()
    return lets, outs


_TOK_RE = re.compile(
    r"\s*(?:"
    r"(\d+#\d+)"
    r"|(\|\|\||&&&|\^\^\^|<<<|>>>|\+\+|==|!=|&&|\|\||~~~)"
    r"|([()+\-*])"
    r"|(\.[A-Za-z_][A-Za-z0-9_]*'?)"
    r"|([A-Za-z_][A-Za-z0-9_.]*'?)"
    r"|(\d+)"
    r")"
)


def _tokenize_ext(s: str) -> list[str]:
    pos, out, n = 0, [], len(s)
    while pos < n:
        if s[pos].isspace():
            pos += 1
            continue
        m = _TOK_RE.match(s, pos)
        if not m:
            raise ValueError(f"unexpected token near: {s[pos:pos+40]!r}")
        out.append(next(g for g in m.groups() if g is not None))
        pos = m.end()
    return out


class _ExtLeanExprToSmt(crb.LeanExprToSmt):
    def parse(self, s: str) -> tuple[str, int | None]:
        self.toks = _tokenize_ext(s)
        self.i = 0
        res = self._expr()
        if self.i != len(self.toks):
            raise ValueError(f"trailing tokens {self.toks[self.i:]} in {s!r}")
        return res

    def _atom(self) -> tuple[str, int | None]:
        ls, lw = super()._atom()
        while self.peek() in (".zeroExtend", ".truncate", ".extractLsb'"):
            meth = self.take()
            assert lw is not None
            if meth == ".zeroExtend":
                tw = int(self.take())
                if tw > lw:
                    ls = f"((_ zero_extend {tw - lw}) {ls})"
                elif tw < lw:
                    ls = f"((_ extract {tw - 1} 0) {ls})"
                lw = tw
            elif meth == ".truncate":
                tw = int(self.take())
                if tw < lw:
                    ls = f"((_ extract {tw - 1} 0) {ls})"
                elif tw > lw:
                    ls = f"((_ zero_extend {tw - lw}) {ls})"
                lw = tw
            else:
                lo = int(self.take())
                tw = int(self.take())
                ls = f"((_ extract {lo + tw - 1} {lo}) {ls})"
                lw = tw
        return ls, lw


def lean_fn_to_smt(
    text: str, fn_name: str, in_struct: str, out_struct: str, pfx: str
) -> tuple[list[tuple[str, int]], list[tuple[str, int]], str]:
    in_f = parse_struct(text, in_struct)
    out_f = parse_struct(text, out_struct)
    lets, outs = parse_def(text, fn_name, in_f)
    widths: dict[str, int] = {f"i.{k}": w for k, w in in_f}
    decls = [f"(declare-const {pfx}_i_{k} (_ BitVec {w}))" for k, w in in_f]
    parser = _ExtLeanExprToSmt(widths, pfx)

    def xlate(expr: str) -> str:
        s, _ = parser.parse(expr)
        return s

    for wn, ww, ex in lets:
        s = xlate(ex)
        decls.append(f"(define-fun {pfx}_{wn} () (_ BitVec {ww}) {s})")
        widths[wn] = ww
    for fn, fw in out_f:
        s = xlate(outs[fn])
        decls.append(f"(define-fun {pfx}_o_{fn} () (_ BitVec {fw}) {s})")
    return in_f, out_f, "\n".join(decls)


def yosys_comb_smt(tmp: pathlib.Path, label: str, ys_read: str, mod: str) -> tuple[str, dict]:
    raw = tmp / f"{label}_raw.json"
    ys = f"""
{ys_read}
proc; opt_expr; opt_clean
write_json {raw}
"""
    yp = tmp / f"{label}_1.ys"
    yp.write_text(ys)
    r = subprocess.run(["yosys", "-q", "-s", str(yp)], text=True, capture_output=True, timeout=60)
    if r.returncode != 0:
        raise RuntimeError(r.stderr + r.stdout)
    j = json.loads(raw.read_text())
    comb_j, _ = cfe._cut_module_to_comb(j, mod, "gold")
    packed = cfe._pack_reg_ports(comb_j, "gold")
    cp = tmp / f"{label}_comb.json"
    cp.write_text(json.dumps(comb_j))
    sp = tmp / f"{label}_gold.smt2"
    ys2 = f"""
read_json {cp}
hierarchy -top gold
opt_expr; opt_clean
setundef -anyseq
write_smt2 -wires {sp}
"""
    yp2 = tmp / f"{label}_2.ys"
    yp2.write_text(ys2)
    r2 = subprocess.run(["yosys", "-q", "-s", str(yp2)], text=True, capture_output=True, timeout=60)
    if r2.returncode != 0:
        raise RuntimeError(r2.stderr + r2.stdout)
    return sp.read_text(), packed


def run_check(
    tmp: pathlib.Path,
    solvers: list[str],
    lean_text: str,
    label: str,
    fn_name: str,
    in_struct: str,
    out_struct: str,
    ys_read: str,
    mod: str,
    in_map: dict[str, str],
    out_map: dict[str, str],
) -> tuple[bool, float, str]:
    t0 = time.monotonic()
    in_f, out_f, lsmt = lean_fn_to_smt(lean_text, fn_name, in_struct, out_struct, "ln_")
    ysmt, packed = yosys_comb_smt(tmp, label, ys_read, mod)
    for k, _ in in_f:
        lsmt = lsmt.replace(f"|ln_i.{k}|", f"ln__i_{k}").replace(f"ln_i.{k}", f"ln__i_{k}")
    lsmt = lsmt.replace("ln__i_", "ln_i_").replace("ln__o_", "ln_o_").replace("ln__w", "ln_w")
    lsmt = re.sub(r"\|ln_(w\d+)\|", r"ln_\1", lsmt)
    bg = "\n".join(l for l in ysmt.splitlines() if not l.startswith("(set-"))

    def gfn(pname: str) -> str:
        c = pname.replace("\\", "/")
        assert f"|gold_n {c}|" in bg, f"missing gold port {c}; have {sorted(packed)[:15]}"
        return f"|gold_n {c}|"

    def is_bool_port(gk: str) -> bool:
        sym = re.escape(gfn(gk))
        return bool(re.search(rf"^\((?:declare|define)-fun {sym} \([^\n]*\) Bool\b", bg, re.M))

    assumes = ["(declare-const g |gold_s|)"]
    for lk, w in in_f:
        gk = in_map[lk]
        if w == 1 and is_bool_port(gk):
            assumes.append(f"(assert (= (= ln_i_{lk} #b1) ({gfn(gk)} g)))")
        else:
            assumes.append(f"(assert (= ln_i_{lk} ({gfn(gk)} g)))")
    diffs = []
    for lk, w in out_f:
        gk = out_map[lk]
        if w == 1 and is_bool_port(gk):
            diffs.append(f"(distinct (= ln_o_{lk} #b1) ({gfn(gk)} g))")
        else:
            diffs.append(f"(distinct ln_o_{lk} ({gfn(gk)} g))")

    verdicts = []
    for solver in solvers:
        bg_s = (
            re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", bg)
            if solver == "boolector"
            else bg
        )
        q = "\n".join([
            "(set-logic QF_UFBV)",
            bg_s,
            lsmt,
            *assumes,
            "(assert (or " + " ".join(diffs) + "))",
            "(check-sat)",
        ])
        qp = tmp / f"{label}_{solver}.smt2"
        qp.write_text(q)
        v = cfe._run_solver(solver, qp, timeout=60)
        verdicts.append(f"{solver}={v}")
        if v != "unsat":
            return False, time.monotonic() - t0, f"{solver}={v}"
    return True, time.monotonic() - t0, f"{len(out_f)} outs: " + ", ".join(verdicts)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--solvers", default="bitwuzla,boolector")
    args = ap.parse_args()
    solvers = [s.strip() for s in args.solvers.split(",") if s.strip()]
    ltext = LEAN_FILE.read_text()

    # Verify embedded SHA-256 digests match live src/
    for m in re.finditer(r"^--\s+(src/\S+):\s+([0-9a-f]{64})$", ltext, re.M):
        rel, want = m.group(1), m.group(2)
        got = hashlib.sha256((ROOT / rel).read_bytes()).hexdigest()
        if got != want:
            print(f"FAIL: SHA-256 mismatch on {rel}: lean={want} src={got}", file=sys.stderr)
            return 1

    src = ROOT / "src"
    fifo_in = {
        "rst_n": "rst_n", "clear": "clear", "push": "push", "push_data": "push_data", "pop": "pop",
        "rd": "reg__rd__0_2__Q", "wr": "reg__wr__0_2__Q", "cnt": "reg__cnt__0_3__Q",
        "wd": "reg__wd__0_31__Q",
        **{f"ent{e}": f"bb__g_ent[{e}].u_lat__q" for e in range(8)},
    }
    fifo_out = {
        "head": "head", "head2": "head2", "level": "level",
        "next_rd": "reg__rd__0_2__NEXT", "next_wr": "reg__wr__0_2__NEXT", "next_cnt": "reg__cnt__0_3__NEXT",
        "wd_cg_en": "bb__u_wd_cg__en", "wd_d": "reg__wd__0_31__NEXT",
        **{f"ent_cg_en{e}": f"bb__g_ent[{e}].u_cg__en" for e in range(8)},
        **{f"ent_lat_d{e}": f"bb__g_ent[{e}].u_lat__d" for e in range(8)},
    }
    fifos_in = {
        "rst_n": "rst_n", "clear": "clear", "fjoin": "fjoin",
        "host_push": "host_push", "host_data": "host_data", "host_pop": "host_pop",
        "core_pop": "core_pop", "core_push": "core_push", "core_data": "core_data",
        "txf_head_in": "bb__txf__head", "txf_level_in": "bb__txf__level",
        "rxf_head_in": "bb__rxf__head", "rxf_head2_in": "bb__rxf__head2", "rxf_level_in": "bb__rxf__level",
    }
    fifos_out = {
        "txf_rst_n": "bb__txf__rst_n", "txf_clear": "bb__txf__clear",
        "txf_push": "bb__txf__push", "txf_push_data": "bb__txf__push_data", "txf_pop": "bb__txf__pop",
        "rxf_rst_n": "bb__rxf__rst_n", "rxf_clear": "bb__rxf__clear",
        "rxf_push": "bb__rxf__push", "rxf_push_data": "bb__rxf__push_data", "rxf_pop": "bb__rxf__pop",
        "txf_head": "txf_head", "rxf_head": "rxf_head", "rxf_head2": "rxf_head2",
        "txf_level": "txf_level", "rxf_level": "rxf_level",
        "pq_head": "pq_head", "pq_empty": "pq_empty", "rx_block": "rx_block",
    }

    checks = [
        ("pe_cg", "rtlCgStep", "RtlCgIn", "RtlCgOut",
         f"plugin -i slang\nread_slang --top pe_cg {src}/pe_cg.sv", "pe_cg",
         {"clk": "clk", "en": "en", "en_l": "reg__en_l__0_0__Q"},
         {"next_en_l": "reg__en_l__0_0__NEXT", "gclk": "gclk"}),
        ("pe_latch_32", "rtlLatch32Step", "RtlLatch32In", "RtlLatch32Out",
         f"plugin -i slang\nread_slang --top pe_latch -G W=32 {src}/pe_cg.sv", "pe_latch",
         {"en": "en", "d": "d", "r": "reg__q__0_31__Q"},
         {"next_r": "reg__q__0_31__NEXT", "q": "q"}),
        ("pe_fifo_d8", "rtlFifoCombStep", "RtlFifoIn", "RtlFifoOut",
         f"plugin -i slang\nread_slang --top pe_fifo --keep-hierarchy --blackboxed-module pe_cg --blackboxed-module pe_latch -G W=32 -G LOG2=3 {src}/pe_cg.sv {src}/pe_fifo.sv",
         "pe_fifo", fifo_in, fifo_out),
        ("pe_fifos_d8", "rtlFifosCombStep", "RtlFifosIn", "RtlFifosOut",
         f"plugin -i slang\nread_slang --top pe_fifos --keep-hierarchy --blackboxed-module pe_fifo -G W=32 -G LOG2=3 {src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv",
         "pe_fifos", fifos_in, fifos_out),
    ]

    t_all = time.monotonic()
    ok_all = True
    with tempfile.TemporaryDirectory(prefix="pe-fifo-smt-") as td:
        tmp = pathlib.Path(td)
        for row in checks:
            ok, dt, msg = run_check(tmp, solvers, ltext, *row)
            print(f"[{'PASS' if ok else 'FAIL'}] {row[0]:14s} ({dt:4.2f}s) {msg}", flush=True)
            if not ok:
                ok_all = False
    if not ok_all:
        return 1
    tot = len(checks) * len(solvers)
    print(f"PASS: FIFO SV->Lean bridge verified ({tot}/{tot} UNSAT across {', '.join(solvers)}, adversarial X, {time.monotonic()-t_all:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
