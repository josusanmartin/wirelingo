#!/usr/bin/env python3
"""Frontend-diversity equivalence check: Yosys native `read_verilog -sv` vs `read_slang`.

Eliminates single-SystemVerilog-parser risk from the formal Trusted Computing Base
by elaborating every frozen shipping RTL module across all 9 files in `src/`
(`2,416` SV/V lines) with BOTH independent SystemVerilog frontends:
  - Gold: Yosys native `read_verilog -sv`
  - Gate: `plugin -i slang; read_slang`

For each module:
  1. Both frontends run `proc; flatten; memory_map; opt_expr; opt_clean` (NO
     `-mux_undef` and NO `pmuxtree`!).
  2. Every sequential element (`$dff`, `$dffe`, `$adff`, `$adffe`, `$sdff`,
     `$sdffe`, `$dlatch`, `$aldff`) and every blackbox submodule instance is
     cut cleanly to canonical primary inputs (`Q` / blackbox outputs) and
     primary outputs (next-state `D` with exact `EN`/`ARST`/`SRST` semantics,
     `CLK`, polarity, reset value, and blackbox inputs), matched 1-to-1 by
     hierarchical RTL register/instance name across both frontends.
  3. Any remaining undefined `x` bit is replaced with an independent adversarial
     symbolic input (`setundef -anyseq`).
  4. Multiple independent SMT solvers (`bitwuzla`, `boolector`, and optionally
     `cvc5`) prove `UNSAT` that ANY primary output, ANY register next-state /
     clock / async-reset expression, or ANY blackbox input can ever differ
     across all 2^N assignments.

Zero edits to `src/`.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = ROOT / "src"

SRAM_STUB = """
(* blackbox *)
module RM_IHPSG13_1P_256x32_c2_bm_bist (
    input  wire        A_CLK, A_MEN, A_WEN, A_REN, A_DLY,
    input  wire [7:0]  A_ADDR,
    input  wire [31:0] A_DIN, A_BM,
    output wire [31:0] A_DOUT,
    input  wire        A_BIST_CLK, A_BIST_EN, A_BIST_MEN, A_BIST_WEN, A_BIST_REN,
    input  wire [7:0]  A_BIST_ADDR,
    input  wire [31:0] A_BIST_DIN, A_BIST_BM
);
endmodule
"""

# Every shipping RTL file in src/ (9 files, 13 parameterized checks):
TARGETS = [
    ("pe_cg",        ["pe_cg.sv"],                                           [],                   "pe_cg",       {},                                                    False),
    ("pe_latch_32",  ["pe_cg.sv"],                                           [],                   "pe_latch",    {"W": 32},                                             False),
    ("pe_fifo_d8",   ["pe_cg.sv", "pe_fifo.sv"],                             ["pe_cg", "pe_latch"],"pe_fifo",     {"LOG2": 3},                                           False),
    ("pe_fifos_d8",  ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv"],              ["pe_fifo"],          "pe_fifos",    {"LOG2": 3},                                           False),
    ("pe_imem_sram", ["pe_imem.sv"],                                         [],                   "pe_imem",     {"BANK_AW": 8, "NBANKS": 3},                           True),
    ("pe_imem_flop", ["pe_imem.sv"],                                         [],                   "pe_imem",     {"BANK_AW": 2, "NBANKS": 3},                           "flop"),
    ("pe_line",      ["pe_line.sv"],                                         [],                   "pe_line",     {},                                                    False),
    ("pe_hostport",  ["pe_hostport.sv"],                                     [],                   "pe_hostport", {},                                                    False),
    ("pe_core_0",    ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv", "pe_core.sv"],["pe_fifos", "pe_cg"],"pe_core",     {"IDX": 0, "FIFO_LOG2": 3},                            False),
    ("pe_core_1",    ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv", "pe_core.sv"],["pe_fifos", "pe_cg"],"pe_core",     {"IDX": 1, "FIFO_LOG2": 3},                            False),
    ("pe_core_2",    ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv", "pe_core.sv"],["pe_fifos", "pe_cg"],"pe_core",     {"IDX": 2, "FIFO_LOG2": 3},                            False),
    ("pe_chip_3c3b", ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv", "pe_imem.sv", "pe_line.sv", "pe_core.sv", "pe_chip.sv"],
                     ["pe_imem", "pe_line", "pe_core"], "pe_chip", {"BANK_AW": 8, "NCORES": 3, "NBANKS": 3, "FIFO_LOG2": 3},                               True),
    ("tt_um_top",    ["pe_cg.sv", "pe_fifo.sv", "pe_fifos.sv", "pe_imem.sv", "pe_line.sv", "pe_core.sv", "pe_hostport.sv", "pe_chip.sv", "project.v"],
                     ["pe_hostport", "pe_chip"], "tt_um_josusanmartin_protoemu", {},                                                                       True),
]

SEQ_TYPES = {"$dff", "$dffe", "$adff", "$adffe", "$aldff", "$aldffe", "$sdff", "$sdffe", "$dlatch", "$sdffce"}


def _bit_to_wire_map(mod_obj: dict) -> dict[int, tuple[str, int]]:
    """Map net bit id -> preferred user-visible (wire_name, bit_offset)."""
    m: dict[int, tuple[str, int]] = {}
    # Prefer non-hidden (non-$) shortest hierarchical names
    names = sorted(
        mod_obj["netnames"].items(),
        key=lambda kv: (kv[1].get("hide_name", 0), kv[0].startswith("$"), len(kv[0]), kv[0]),
    )
    for wname, winfo in names:
        clean = wname.lstrip("\\")
        for idx, b in enumerate(winfo["bits"]):
            if isinstance(b, int) and b not in m:
                m[b] = (clean, idx)
    return m


def _canon_reg_name(q_bits: list, bmap: dict[int, tuple[str, int]], fallback: str) -> str:
    hits = [bmap[b] for b in q_bits if isinstance(b, int) and b in bmap]
    if hits and len({h[0] for h in hits}) == 1:
        wname = hits[0][0]
        offs = [h[1] for h in hits]
        if offs == list(range(len(q_bits))):
            return wname
        return f"{wname}[{offs[-1]}:{offs[0]}]"
    return fallback.lstrip("\\")


def _canon_const_bits(val_str: str, width: int) -> list[str]:
    if isinstance(val_str, int):
        return [("1" if (val_str >> i) & 1 else "0") for i in range(width)]
    s = str(val_str)
    if re.fullmatch(r"[01xz]+", s):
        s = s.zfill(width)[-width:]
        return list(reversed(s))
    iv = int(s)
    return [("1" if (iv >> i) & 1 else "0") for i in range(width)]


def _pbit(p) -> int:
    if isinstance(p, int):
        return p & 1
    return int(str(p), 2) if re.fullmatch(r"[01]+", str(p)) else (int(str(p)) & 1)


def _next_bit_id(mod_obj: dict) -> int:
    mx = 2
    for p in mod_obj["ports"].values():
        for b in p["bits"]:
            if isinstance(b, int) and b > mx:
                mx = b
    for c in mod_obj["cells"].values():
        for con in c["connections"].values():
            for b in con:
                if isinstance(b, int) and b > mx:
                    mx = b
    for w in mod_obj["netnames"].values():
        for b in w["bits"]:
            if isinstance(b, int) and b > mx:
                mx = b
    return mx + 1


def _cut_module_to_comb(jdata: dict, mod_name: str, new_name: str) -> tuple[dict, dict[str, tuple[str, int]]]:
    """Replace every sequential cell & blackbox instance with canonical combinational ports."""
    mod = jdata["modules"][mod_name]
    all_mods = jdata["modules"]
    bmap = _bit_to_wire_map(mod)
    nxt = _next_bit_id(mod)
    new_cells = {}
    ports = {k.lstrip("\\"): dict(v) for k, v in mod["ports"].items()}
    port_meta: dict[str, tuple[str, int]] = {k: (v["direction"], len(v["bits"])) for k, v in ports.items()}
    seq_count = 0
    bb_count = 0
    cell_idx = 0

    def alloc_bits(w: int) -> list[int]:
        nonlocal nxt
        bs = list(range(nxt, nxt + w))
        nxt += w
        return bs

    def add_not(b):
        nonlocal cell_idx
        out = alloc_bits(1)
        new_cells[f"$cut_not_{cell_idx}"] = {
            "hide_name": 1, "type": "$not",
            "parameters": {
                "A_SIGNED": format(0, "032b"),
                "A_WIDTH": format(1, "032b"),
                "Y_WIDTH": format(1, "032b"),
            },
            "port_directions": {"A": "input", "Y": "output"},
            "connections": {"A": [b], "Y": out},
        }
        cell_idx += 1
        return out[0]

    def add_mux(a_bits: list, b_bits: list, sel_bit) -> list:
        nonlocal cell_idx
        w = len(a_bits)
        out = alloc_bits(w)
        new_cells[f"$cut_mux_{cell_idx}"] = {
            "hide_name": 1, "type": "$mux",
            "parameters": {"WIDTH": format(w, "032b")},
            "port_directions": {"A": "input", "B": "input", "S": "input", "Y": "output"},
            "connections": {"A": a_bits, "B": b_bits, "S": [sel_bit], "Y": out},
        }
        cell_idx += 1
        return out

    # Track all net bits consumed by any cell input or module output port so
    # floating blackbox outputs omitted by slang (e.g. txf.head2 in pe_fifos)
    # don't produce spurious port-set mismatches.
    consumed_bits: set[int] = set()
    for pv in mod["ports"].values():
        if pv["direction"] in ("output", "inout"):
            for b in pv["bits"]:
                if isinstance(b, int):
                    consumed_bits.add(b)
    for c in mod["cells"].values():
        pdirs = c.get("port_directions", {})
        for pn, pbits in c["connections"].items():
            if pdirs.get(pn, "input") in ("input", "inout"):
                for b in pbits:
                    if isinstance(b, int):
                        consumed_bits.add(b)

    def add_port(name: str, direction: str, bits: list):
        assert name not in ports, f"duplicate canonical port {name}"
        ports[name] = {"direction": direction, "bits": bits}
        port_meta[name] = (direction, len(bits))

    # Normalize multi-bit vs bit-sliced sequential cells by splitting EVERY sequential cell
    # to per-bit canonical ports `reg__<wire>__<idx>`! That handles slang vs read_verilog
    # packing/splitting differences (e.g. pe_latch 1x32 vs 32x1, or split reg slices) natively!
    for cname, c in sorted(mod["cells"].items()):
        ct = c["type"]
        if ct in SEQ_TYPES:
            seq_count += 1
            con = c["connections"]
            par = c["parameters"]
            q_bits = con["Q"]
            d_bits = con["D"]
            w = len(q_bits)
            # Effective clocked next-state (accounting for EN and SRST)
            eff_d = list(d_bits)
            if ct in ("$dffe", "$adffe", "$aldffe", "$sdffe"):
                en = con["EN"][0]
                if _pbit(par["EN_POLARITY"]) == 0:
                    en = add_not(en)
                eff_d = add_mux(q_bits, eff_d, en)
            if ct in ("$sdff", "$sdffe", "$sdffce"):
                srst = con["SRST"][0]
                if _pbit(par["SRST_POLARITY"]) == 0:
                    srst = add_not(srst)
                sval = _canon_const_bits(par["SRST_VALUE"], w)
                eff_d = add_mux(eff_d, sval, srst)
                if ct == "$sdffce":
                    en = con["EN"][0]
                    if _pbit(par["EN_POLARITY"]) == 0:
                        en = add_not(en)
                    eff_d = add_mux(q_bits, eff_d, en)

            if ct == "$dlatch":
                en = con["EN"][0]
                if _pbit(par["EN_POLARITY"]) == 0:
                    en = add_not(en)
                # Latch output = en ? D : Q_prev
                nxt_bits = add_mux(q_bits, d_bits, en)
                clk_bit = "0"
                arst_bit = "0"
                aval = ["0"] * w
                kind_bits = ["1"]  # latch
            else:
                clk_bit = con["CLK"][0]
                if _pbit(par["CLK_POLARITY"]) == 0:
                    clk_bit = add_not(clk_bit)
                if ct in ("$adff", "$adffe"):
                    arst_bit = con["ARST"][0]
                    if _pbit(par["ARST_POLARITY"]) == 0:
                        arst_bit = add_not(arst_bit)
                    aval = _canon_const_bits(par["ARST_VALUE"], w)
                elif ct in ("$aldff", "$aldffe"):
                    arst_bit = con["ALOAD"][0]
                    if _pbit(par["ALOAD_POLARITY"]) == 0:
                        arst_bit = add_not(arst_bit)
                    aval = list(con["AD"])
                else:
                    arst_bit = "0"
                    aval = ["0"] * w
                # Also fold async reset into next-state comparison (AND expose arst/aval separately)
                nxt_bits = add_mux(eff_d, aval, arst_bit)
                kind_bits = ["0"]  # edge-triggered FF

            # Expose every bit under its canonical user wire name!
            # Group contiguous bits belonging to the same wire so SMT stays compact & word-level!
            for i in range(w):
                qb = q_bits[i]
                if isinstance(qb, int) and qb in bmap:
                    wn, off = bmap[qb]
                    # Strip leading `g_bank[0].` etc differences? Keep exact name!
                    rkey = f"reg__{wn}__{off}"
                else:
                    rkey = f"reg_anon__{cname}__{i}"
                add_port(f"{rkey}__Q", "input", [qb])
                add_port(f"{rkey}__NEXT", "output", [nxt_bits[i]])
                add_port(f"{rkey}__CLK", "output", [clk_bit])
                add_port(f"{rkey}__ARST", "output", [arst_bit])
                add_port(f"{rkey}__AVAL", "output", [aval[i]])
                add_port(f"{rkey}__KIND", "output", kind_bits)
        elif not ct.startswith("$") or (ct in all_mods and all_mods[ct].get("attributes", {}).get("blackbox")):
            bb_count += 1
            inst = cname.lstrip("\\")
            pdirs = c.get("port_directions", {})
            for pn, pbits in sorted(c["connections"].items()):
                d = pdirs.get(pn, "input")
                clean_p = pn.lstrip("\\")
                if d == "output":
                    if not any(isinstance(b, int) and b in consumed_bits for b in pbits):
                        continue
                    add_port(f"bb__{inst}__{clean_p}", "input", pbits)
                else:
                    add_port(f"bb__{inst}__{clean_p}", "output", pbits)
        else:
            new_cells[cname] = c

    out_mod = {
        "attributes": {"top": 1},
        "ports": ports,
        "cells": new_cells,
        "netnames": {},
    }
    return {"creator": "check_frontend_equiv.py", "modules": {new_name: out_mod}}, {
        "ports": port_meta, "seq_cells": seq_count, "bb_cells": bb_count
    }


def _pack_reg_ports(comb_json: dict, mod_name: str) -> dict[str, tuple[str, int]]:
    """Coalesce per-bit `reg__<wire>__<off>__<suf>` ports into word-level ports per wire."""
    mod = comb_json["modules"][mod_name]
    ports = mod["ports"]
    grouped: dict[tuple[str, str], dict[int, list]] = {}
    keep = {}
    pat = re.compile(r"^reg__(.+)__(\d+)__(Q|NEXT|CLK|ARST|AVAL|KIND)$")
    for pn, pv in ports.items():
        m = pat.match(pn)
        if m:
            wn, off, suf = m.group(1), int(m.group(2)), m.group(3)
            grouped.setdefault((wn, suf), {})[off] = (pv["direction"], pv["bits"][0])
        else:
            keep[pn] = pv
    for (wn, suf), offs in sorted(grouped.items()):
        sorted_o = sorted(offs)
        d = offs[sorted_o[0]][0]
        bits = [offs[o][1] for o in sorted_o]
        key = f"reg__{wn}__{sorted_o[0]}_{sorted_o[-1]}__{suf}"
        keep[key] = {"direction": d, "bits": bits}
    mod["ports"] = keep
    return {k: (v["direction"], len(v["bits"])) for k, v in keep.items()}


def _run_solver(solver: str, smt_path: pathlib.Path, timeout: int = 120) -> str:
    r = subprocess.run([solver, str(smt_path)], text=True, capture_output=True, timeout=timeout)
    out = (r.stdout or "").strip().splitlines()
    verdict = out[0].strip() if out else ""
    if solver == "boolector" and r.returncode in (10, 20):
        return verdict
    if r.returncode != 0:
        raise RuntimeError(f"{solver} rc={r.returncode}: {(r.stderr or r.stdout).strip()[:280]}")
    return verdict


def check_target(spec, solvers: list[str], tmp: pathlib.Path) -> tuple[bool, float, str]:
    label, files, blackboxes, mod, params, extra = spec
    t0 = time.monotonic()
    stub_file = tmp / "sram_stub.v"
    stub_file.write_text(SRAM_STUB)
    sv_paths = [str(SRC / f) for f in files]
    if extra is True:
        sv_paths = [str(stub_file)] + sv_paths

    metas = {}
    smt_texts = {}
    for fe, rname in [("rv", "gold"), ("slang", "gate")]:
        if fe == "rv":
            defs = "-DPE_FLOP_IMEM" if extra == "flop" else ""
            chp = ("chparam " + " ".join(f"-set {k} {v}" for k, v in params.items()) + f" {mod}") if params else ""
            read = f"read_verilog -sv {defs} -I{SRC} {' '.join(sv_paths)}\n{chp}\nhierarchy -check -top {mod}"
        else:
            defs = "-D PE_FLOP_IMEM" if extra == "flop" else ""
            gf = " ".join(f"-G {k}={v}" for k, v in params.items())
            kh = "--keep-hierarchy" if (blackboxes or extra is True) else ""
            read = f"plugin -i slang\nread_slang {kh} --top {mod} {defs} -I {SRC} {gf} {' '.join(sv_paths)}\nhierarchy -check -top {mod}"

        bb_cmds = "\n".join(
            f"blackbox {b}\nblackbox {b}$*\nblackbox *$paramod\\{b}\\*\nblackbox *$paramod$*{b}*"
            for b in blackboxes
        )
        if extra is True:
            bb_cmds += "\nblackbox RM_IHPSG13_1P_256x32_c2_bm_bist"

        raw_json = tmp / f"{label}_{fe}.json"
        ys = f"""
{read}
{bb_cmds}
proc; opt_expr; opt_muxtree; opt_clean
flatten
memory_map
opt_expr; opt_clean
write_json {raw_json}
"""
        yp = tmp / f"{label}_{fe}.ys"
        yp.write_text(ys)
        r = subprocess.run(["yosys", "-q", "-s", str(yp)], text=True, capture_output=True, timeout=120)
        if r.returncode != 0:
            return False, time.monotonic() - t0, f"{fe}: {(r.stderr or r.stdout).strip()[-250:]}"

        jdata = json.loads(raw_json.read_text())
        comb_j, info = _cut_module_to_comb(jdata, mod, rname)
        packed = _pack_reg_ports(comb_j, rname)
        info["packed"] = packed
        metas[fe] = info
        comb_path = tmp / f"{label}_{fe}_comb.json"
        comb_path.write_text(json.dumps(comb_j))
        smt_path = tmp / f"{label}_{fe}.smt2"
        ys2 = f"""
read_json {comb_path}
hierarchy -top {rname}
opt_expr; opt_clean
setundef -anyseq
write_smt2 -wires {smt_path}
"""
        yp2 = tmp / f"{label}_{fe}_s2.ys"
        yp2.write_text(ys2)
        r2 = subprocess.run(["yosys", "-q", "-s", str(yp2)], text=True, capture_output=True, timeout=120)
        if r2.returncode != 0:
            err = ((r2.stderr or "") + "\n" + (r2.stdout or "")).strip()[-350:]
            return False, time.monotonic() - t0, f"{fe} smt2 (rc={r2.returncode}): {err}"
        smt_texts[fe] = smt_path.read_text()

    gp = metas["rv"]["packed"]
    tp = metas["slang"]["packed"]
    # Compare port sets (ignoring bit-offset coalescing only if identical)
    if set(gp) != set(tp):
        only_g = sorted(set(gp) - set(tp))
        only_t = sorted(set(tp) - set(gp))
        return False, time.monotonic() - t0, f"port set diff: rv={only_g[:4]} slang={only_t[:4]}"
    for k in gp:
        if gp[k] != tp[k]:
            return False, time.monotonic() - t0, f"port type diff on {k}: {gp[k]} vs {tp[k]}"

    # Escape any `\` in Yosys smt2 symbol names (`write_smt2` preserves `\` -> `/`)
    def smt_fn(smt: str, prefix: str, pname: str) -> str:
        cand = pname.replace("\\", "/")
        if f"|{prefix}_n {cand}|" in smt:
            return f"|{prefix}_n {cand}|"
        raise KeyError(f"missing {prefix}_n {cand}")

    bg = "\n".join(l for l in smt_texts["rv"].splitlines() if not l.startswith("(set-"))
    bt = "\n".join(l for l in smt_texts["slang"].splitlines() if not l.startswith("(set-"))
    # Equate all primary inputs (incl. cut register Q bits & blackbox outputs)
    # and assert disjunction of all primary outputs (incl. cut NEXT/CLK/ARST/AVAL/KIND & blackbox inputs).
    assumes = ["(declare-const g |gold_s|)", "(declare-const t |gate_s|)"]
    diffs = []
    n_in = n_out = 0
    for pn, (d, w) in sorted(gp.items()):
        gf = smt_fn(bg, "gold", pn)
        tf = smt_fn(bt, "gate", pn)
        if d == "input":
            assumes.append(f"(assert (= ({gf} g) ({tf} t)))")
            n_in += 1
        else:
            diffs.append(f"(distinct ({gf} g) ({tf} t))")
            n_out += 1

    verdicts = []
    for solver in solvers:
        if solver == "boolector":
            bg_s = re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", bg)
            bt_s = re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", bt)
        else:
            bg_s, bt_s = bg, bt
        query = "\n".join([
            "(set-logic QF_UFBV)",
            bg_s,
            bt_s,
            *assumes,
            "(assert (or " + " ".join(diffs) + "))",
            "(check-sat)",
        ])
        qp = tmp / f"{label}_{solver}.smt2"
        qp.write_text(query)
        v = _run_solver(solver, qp, timeout=45)
        verdicts.append(f"{solver}={v}")
        if v != "unsat":
            return False, time.monotonic() - t0, f"{solver}={v} ({n_in} ins, {n_out} outs)"

    return True, time.monotonic() - t0, f"{n_in} ins, {n_out} outs (bb={metas['rv']['bb_cells']}): " + ", ".join(verdicts)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--solvers", default="bitwuzla,boolector", help="Comma-separated SMT solvers")
    ap.add_argument("targets", nargs="*", help="Optional target names")
    args = ap.parse_args()
    solvers = [s.strip() for s in args.solvers.split(",") if s.strip()]
    selected = set(args.targets)
    targets = [t for t in TARGETS if not selected or t[0] in selected]
    t_all = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="pe-frontend-eq-") as td:
        tmp = pathlib.Path(td)
        ok_all = True
        for spec in targets:
            try:
                ok, dt, msg = check_target(spec, solvers, tmp)
            except Exception as exc:
                ok, dt, msg = False, 0.0, str(exc)
            print(f"[{'PASS' if ok else 'FAIL'}] {spec[0]:14s} ({dt:5.2f}s) {msg}", flush=True)
            if not ok:
                ok_all = False
    if not ok_all:
        return 1
    print(f"PASS: all {len(targets)}/{len(targets)} RTL modules EQUIVALENT across read_verilog -sv vs read_slang ({', '.join(solvers)}, {time.monotonic()-t_all:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
