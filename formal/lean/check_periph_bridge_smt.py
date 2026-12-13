#!/usr/bin/env python3
"""Independent dual-solver SMT-LIB2 cross-check of `Wirelingo/RtlPeriphExtracted.lean`
against Yosys's native `write_smt2` backend on frozen shipping RTL:
  - `src/project.v`     (`rtlTopStep`,      19 outputs)
  - `src/pe_imem.sv`    (`rtlImemStep`,     46 outputs)
  - `src/pe_hostport.sv`(`rtlHostportStep`, 41 outputs)
  - `src/pe_line.sv`    (`rtlLineStep`,     47 outputs)
  - `src/pe_chip.sv`    (`rtlChipFullStep`, 99 outputs)
Total: 252 output vectors (10/10 UNSAT across `bitwuzla` + `boolector`).

NO `-mux_undef`, NO `pmuxtree`, and NO `setundef -zero` on the Yosys reference
path: every remaining `x` bit is converted into an adversarial symbolic variable
(`setundef -anyseq`). Also verifies embedded SHA-256 digests against frozen `src/`.

Usage:
    python3 formal/lean/check_periph_bridge_smt.py [--solvers bitwuzla,boolector]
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
LEAN_FILE = HERE / "Wirelingo" / "RtlPeriphExtracted.lean"

sys.path.insert(0, str(HERE))
import check_rtl_bridge_smt as crb  # noqa: E402
import extract_periph_lean as ep  # noqa: E402
import extract_rtl_lean as erl  # noqa: E402


def parse_periph_lean(text: str):
    lines = text.splitlines()
    structs: dict[str, dict[str, int]] = {}
    defs: dict[str, tuple[str, str, list[tuple[str, int, str]], dict[str, str]]] = {}
    i, n = 0, len(lines)
    while i < n:
        ln = lines[i]
        ms = re.match(r"^structure (\w+) where$", ln)
        if ms:
            sname = ms.group(1)
            fields: dict[str, int] = {}
            i += 1
            while i < n and lines[i].startswith("  ") and not lines[i].startswith("  deriving"):
                mf = re.match(r"^  (\w+) : BitVec (\d+)$", lines[i])
                assert mf, f"bad field in {sname}: {lines[i]!r}"
                fields[mf.group(1)] = int(mf.group(2))
                i += 1
            structs[sname] = fields
            continue
        md = re.match(r"^def (\w+) \(i : (\w+)\) : (\w+) :=$", ln)
        if md:
            fname, in_ty, out_ty = md.groups()
            lets: list[tuple[str, int, str]] = []
            outs: dict[str, str] = {}
            i += 1
            while i < n and lines[i].startswith("  let "):
                ml = re.match(r"^  let (w\d+) : BitVec (\d+) := (.+)$", lines[i])
                assert ml, f"bad let in {fname}: {lines[i]!r}"
                lets.append((ml.group(1), int(ml.group(2)), ml.group(3)))
                i += 1
            assert lines[i].strip() == "{", f"expected '{{' in {fname}, got {lines[i]!r}"
            i += 1
            while i < n and lines[i].strip() != "}":
                mo = re.match(r"^\s+(\w+)\s*:=\s*(.+)$", lines[i])
                assert mo, f"bad out in {fname}: {lines[i]!r}"
                outs[mo.group(1)] = mo.group(2)
                i += 1
            defs[fname] = (in_ty, out_ty, lets, outs)
        i += 1
    return structs, defs


def _alloc_helper(mod: dict):
    max_bit = 1
    for p in mod["ports"].values():
        for b in p["bits"]:
            if isinstance(b, int) and b > max_bit:
                max_bit = b
    for c in mod["cells"].values():
        for bs in c["connections"].values():
            for b in bs:
                if isinstance(b, int) and b > max_bit:
                    max_bit = b
    for nn in mod["netnames"].values():
        for b in nn["bits"]:
            if isinstance(b, int) and b > max_bit:
                max_bit = b
    mux_id = 0

    def add_mux(sel_bit, a_bits: list, b_bits: list) -> list[int]:
        nonlocal max_bit, mux_id
        assert len(a_bits) == len(b_bits)
        w = len(a_bits)
        y = list(range(max_bit + 1, max_bit + 1 + w))
        max_bit += w
        mod["cells"][f"$ref_mux_{mux_id}"] = {
            "hide_name": 1,
            "type": "$mux",
            "parameters": {"WIDTH": format(w, "032b")},
            "attributes": {},
            "port_directions": {"A": "input", "B": "input", "S": "input", "Y": "output"},
            "connections": {"A": a_bits, "B": b_bits, "S": [sel_bit], "Y": y},
        }
        mux_id += 1
        return y

    return add_mux


def _aldff_mux(add_mux, c: dict) -> list:
    p = {k: erl.parse_param_int(v) for k, v in c["parameters"].items()}
    aload = c["connections"]["ALOAD"][0]
    ad, d = c["connections"]["AD"], c["connections"]["D"]
    # $mux outputs B when S==1, A when S==0
    if p["ALOAD_POLARITY"] == 1:
        return add_mux(aload, d, ad)
    return add_mux(aload, ad, d)


def _write_ref_smt(tmp: pathlib.Path, tag: str, top: str, data: dict) -> str:
    cut_json = tmp / f"{tag}_cut.json"
    smt_path = tmp / f"{tag}_ref.smt2"
    cut_json.write_text(json.dumps(data))
    ys = (
        f"read_json {cut_json}\n"
        f"hierarchy -top {top}\n"
        "setundef -anyseq\n"
        "opt_clean\n"
        f"write_smt2 -wires {smt_path}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    return smt_path.read_text()


def _build_ref_top(tmp: pathlib.Path) -> tuple[str, str, set[str]]:
    src = ROOT / "src"
    raw = tmp / "top_raw.json"
    ys = (
        "plugin -i slang\n"
        "read_slang --top tt_um_josusanmartin_protoemu "
        "--blackboxed-module pe_hostport --blackboxed-module pe_chip "
        f"{src}/project.v {src}/pe_hostport.sv {src}/pe_chip.sv {src}/pe_core.sv "
        f"{src}/pe_fifos.sv {src}/pe_fifo.sv {src}/pe_cg.sv {src}/pe_imem.sv "
        f"{src}/pe_line.sv {src}/macros/RM_IHPSG13_1P_256x32_c2_bm_bist.v\n"
        "proc; opt_clean\n"
        f"write_json {raw}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    data = json.loads(raw.read_text())
    top = "tt_um_josusanmartin_protoemu"
    mod = data["modules"][top]
    add_mux = _alloc_helper(mod)
    rst_c = mod["cells"].pop("$driver$rst_s")
    host_c = mod["cells"].pop("u_host")
    chip_c = mod["cells"].pop("u_chip")
    mod["ports"]["ref_i_rst_s"] = {"direction": "input", "bits": rst_c["connections"]["Q"]}
    for fn, _ in ep.TOP_HOST_OUTS:
        mod["ports"][f"ref_i_host_{fn}"] = {"direction": "input", "bits": host_c["connections"][fn]}
    for fn, _ in ep.TOP_CHIP_OUTS:
        mod["ports"][f"ref_i_chip_{fn}"] = {"direction": "input", "bits": chip_c["connections"][fn]}
    mod["ports"]["ref_o_next_rst_s"] = {"direction": "output", "bits": _aldff_mux(add_mux, rst_c)}
    for pn in ("uo_out", "uio_out", "uio_oe"):
        mod["ports"][f"ref_o_{pn}"] = {"direction": "output", "bits": mod["ports"][pn]["bits"]}
    for fn, _ in ep.TOP_HOST_INS:
        mod["ports"][f"ref_o_to_host_{fn}"] = {"direction": "output", "bits": host_c["connections"][fn]}
    for fn, _ in ep.TOP_CHIP_INS:
        mod["ports"][f"ref_o_to_chip_{fn}"] = {"direction": "output", "bits": chip_c["connections"][fn]}
    return top, _write_ref_smt(tmp, "top", top, data), {"rst_n", "ena", "ui_in", "uio_in"}


def _build_ref_imem(tmp: pathlib.Path) -> tuple[str, str, set[str]]:
    src = ROOT / "src"
    raw = tmp / "imem_raw.json"
    ys = (
        "plugin -i slang\n"
        "read_slang --top pe_imem -G BANK_AW=8 -G NBANKS=3 "
        "--blackboxed-module RM_IHPSG13_1P_256x32_c2_bm_bist "
        f"{src}/pe_imem.sv {src}/macros/RM_IHPSG13_1P_256x32_c2_bm_bist.v\n"
        "proc; opt_clean\n"
        f"write_json {raw}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    data = json.loads(raw.read_text())
    top = "pe_imem"
    mod = data["modules"][top]
    srams = [mod["cells"].pop(f"g_bank[{b}].g_on.u_bank.sram") for b in range(3)]
    for b in range(3):
        mod["ports"][f"ref_i_sram{b}_dout"] = {"direction": "input", "bits": srams[b]["connections"]["A_DOUT"]}
    mod["ports"]["ref_o_bank_rdata"] = {"direction": "output", "bits": mod["ports"]["bank_rdata"]["bits"]}
    for b in range(3):
        for pn, _ in ep.SRAM_IN_PORTS:
            mod["ports"][f"ref_o_sram{b}_{pn.lower()}"] = {"direction": "output", "bits": srams[b]["connections"][pn]}
    return top, _write_ref_smt(tmp, "imem", top, data), {"fetch_addr", "we", "waddr", "wdata"}


def _build_ref_hostport(tmp: pathlib.Path) -> tuple[str, str, set[str]]:
    src = ROOT / "src"
    raw = tmp / "hp_raw.json"
    ys = f"plugin -i slang\nread_slang --top pe_hostport {src}/pe_hostport.sv\nproc; opt_clean\nwrite_json {raw}\n"
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    data = json.loads(raw.read_text())
    top = "pe_hostport"
    mod = data["modules"][top]
    add_mux = _alloc_helper(mod)
    regs = {r[0]: mod["cells"].pop(f"$driver${r[0]}") for r in ep.HOSTPORT_REGS}
    for rn, *_ in ep.HOSTPORT_REGS:
        mod["ports"][f"ref_i_{rn}"] = {"direction": "input", "bits": regs[rn]["connections"]["Q"]}
    for pn in ("io_out", "io_oe"):
        mod["ports"][f"ref_o_{pn}"] = {"direction": "output", "bits": mod["ports"][pn]["bits"]}
    for rn, *_ in ep.HOSTPORT_REGS:
        mod["ports"][f"ref_o_next_{rn}"] = {"direction": "output", "bits": _aldff_mux(add_mux, regs[rn])}
    return top, _write_ref_smt(tmp, "hp", top, data), {p for p, _ in ep.HOSTPORT_IN_PORTS}


def _build_ref_line(tmp: pathlib.Path) -> tuple[str, str, set[str]]:
    src = ROOT / "src"
    raw = tmp / "line_raw.json"
    ys = f"plugin -i slang\nread_slang --top pe_line {src}/pe_line.sv\nproc; opt_clean\nwrite_json {raw}\n"
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    data = json.loads(raw.read_text())
    top = "pe_line"
    mod = data["modules"][top]
    add_mux = _alloc_helper(mod)
    regs = {r[0]: mod["cells"].pop(f"$driver${r[0]}") for r in ep.LINE_REGS}
    for rn, _ in ep.LINE_REGS:
        mod["ports"][f"ref_i_{rn}"] = {"direction": "input", "bits": regs[rn]["connections"]["Q"]}
    for pn, _ in ep.LINE_OUT_PORTS:
        mod["ports"][f"ref_o_{pn}"] = {"direction": "output", "bits": mod["ports"][pn]["bits"]}
    for rn, _ in ep.LINE_REGS:
        mod["ports"][f"ref_o_next_{rn}"] = {"direction": "output", "bits": _aldff_mux(add_mux, regs[rn])}
    return top, _write_ref_smt(tmp, "line", top, data), {p for p, _ in ep.LINE_IN_PORTS}


def _build_ref_chip_full(tmp: pathlib.Path) -> tuple[str, str, set[str]]:
    src = ROOT / "src"
    raw = tmp / "chip_raw.json"
    ys = (
        "plugin -i slang\n"
        "read_slang --top pe_chip --keep-hierarchy -G BANK_AW=8 -G NCORES=3 -G NBANKS=3 -G FIFO_LOG2=3 "
        "--blackboxed-module pe_core --blackboxed-module pe_imem --blackboxed-module pe_line "
        f"{src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv {src}/pe_line.sv "
        f"{src}/pe_core.sv {src}/pe_imem.sv {src}/pe_chip.sv "
        f"{src}/macros/RM_IHPSG13_1P_256x32_c2_bm_bist.v\n"
        "hierarchy -top pe_chip; proc; flatten; opt_clean\n"
        f"write_json {raw}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys], check=True)
    data = json.loads(raw.read_text())
    top = "pe_chip"
    mod = data["modules"][top]
    add_mux = _alloc_helper(mod)
    regs: dict[str, dict] = {}
    cg_en: dict[int, list] = {}
    cores: dict[int, dict] = {}
    imem = line = None
    for cn in list(mod["cells"].keys()):
        c = mod["cells"][cn]
        ct = c["type"]
        if ct == "$aldff":
            regs[cn[len("$driver$"):]] = mod["cells"].pop(cn)
        elif ct == "$dlatch":
            qb = c["connections"]["Q"]
            for g in range(4):
                if qb == mod["netnames"][f"g_gcfg_cg[{g}].u_cg.en_l"]["bits"]:
                    cg_en[g] = list(mod["netnames"][f"g_gcfg_cg[{g}].u_cg.en"]["bits"])
            mod["cells"].pop(cn)
        elif ct == "pe_core":
            for ci in range(3):
                if cn == f"g_core[{ci}].g_on.u_core":
                    cores[ci] = mod["cells"].pop(cn)
        elif cn == "u_imem":
            imem = mod["cells"].pop(cn)
        elif cn == "u_line":
            line = mod["cells"].pop(cn)
    assert len(cg_en) == 4 and len(cores) == 3 and imem is not None and line is not None

    for rn, _, _ in ep.CHIP_UNGATED_REGS + ep.CHIP_GATED_REGS:
        mod["ports"][f"ref_i_{rn}"] = {"direction": "input", "bits": regs[rn]["connections"]["Q"]}
    mod["ports"]["ref_i_imem_bank_rdata"] = {"direction": "input", "bits": imem["connections"]["bank_rdata"]}
    for ci in range(3):
        for pn, _ in ep.CHIP_CORE_OUT_PORTS:
            mod["ports"][f"ref_i_c{ci}_{pn}"] = {"direction": "input", "bits": cores[ci]["connections"][pn]}
    for pn, _ in ep.CHIP_LINE_OUT_PORTS:
        mod["ports"][f"ref_i_line_{pn}"] = {"direction": "input", "bits": line["connections"][pn]}

    for pn in ("uo_out", "uio_out", "uio_oe", "bus_rdata", "quad_en"):
        mod["ports"][f"ref_o_{pn}"] = {"direction": "output", "bits": mod["ports"][pn]["bits"]}
    for rn, _, _ in ep.CHIP_UNGATED_REGS:
        mod["ports"][f"ref_o_next_{rn}"] = {"direction": "output", "bits": _aldff_mux(add_mux, regs[rn])}
    for g in range(4):
        mod["ports"][f"ref_o_gcfg_cg_en{g}"] = {"direction": "output", "bits": cg_en[g]}
    for rn, _, g in ep.CHIP_GATED_REGS:
        c = regs[rn]
        gated = add_mux(cg_en[g][0], c["connections"]["Q"], c["connections"]["D"])
        y = add_mux(c["connections"]["ALOAD"][0], c["connections"]["AD"], gated)
        mod["ports"][f"ref_o_next_{rn}"] = {"direction": "output", "bits": y}
    for pn in ("fetch_addr", "we", "waddr", "wdata"):
        mod["ports"][f"ref_o_imem_{pn}"] = {"direction": "output", "bits": imem["connections"][pn]}
    for ci in range(3):
        for pn, _ in ep.CHIP_CORE_IN_PORTS:
            mod["ports"][f"ref_o_to_c{ci}_{pn}"] = {"direction": "output", "bits": cores[ci]["connections"][pn]}
    for pn, _ in ep.CHIP_LINE_IN_PORTS:
        mod["ports"][f"ref_o_to_line_{pn}"] = {"direction": "output", "bits": line["connections"][pn]}
    return top, _write_ref_smt(tmp, "chip_full", top, data), {p for p, _ in ep.CHIP_IN_PORTS}


TARGETS = [
    ("project", "rtlTopStep", _build_ref_top),
    ("pe_imem", "rtlImemStep", _build_ref_imem),
    ("pe_hostport", "rtlHostportStep", _build_ref_hostport),
    ("pe_line", "rtlLineStep", _build_ref_line),
    ("pe_chip_full", "rtlChipFullStep", _build_ref_chip_full),
]


def check_target(tmp: pathlib.Path, solvers: list[str], tag: str, fn_name: str,
                 builder, structs, defs) -> tuple[bool, float, int, str]:
    t0 = time.monotonic()
    in_ty, out_ty, lets, outs = defs[fn_name]
    in_fields = structs[in_ty]
    out_struct = structs[out_ty]
    top, ref_smt, direct_ports = builder(tmp)

    bool_ports = set(re.findall(rf"\(define-fun \|{re.escape(top)}_n ([^|]+)\| \(\(state \|{re.escape(top)}_s\|\)\) Bool", ref_smt))

    def yport(name: str, w: int) -> str:
        expr = f"(|{top}_n {name}| st)"
        if name in bool_ports:
            assert w == 1
            return f"(ite {expr} #b1 #b0)"
        return expr

    body = [
        f"(declare-const st |{top}_s|)",
        f"(assert (|{top}_h| st))",
    ]
    body.extend(crb.emit_lean_def_smt("ln_", in_fields, lets, outs))
    for k, w in in_fields.items():
        yname = k if k in direct_ports else f"ref_i_{k}"
        body.append(f"(assert (= |ln_i.{k}| {yport(yname, w)}))")
    diffs = [f"(distinct |ln_out.{on}| {yport(f'ref_o_{on}', w)})" for on, w in out_struct.items()]
    body.append(f"(assert (or {' '.join(diffs)}))")
    body.append("(check-sat)")

    ok = True
    msgs = []
    for s in solvers:
        ref_s = (
            re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", ref_smt)
            if s == "boolector"
            else ref_smt
        )
        qs = tmp / f"{tag}_{s}.smt2"
        qs.write_text("(set-logic QF_UFBV)\n" + ref_s + "\n" + "\n".join(body) + "\n")
        cmd = [s, str(qs)] if s != "cvc5" else ["cvc5", "--lang", "smt2", str(qs)]
        try:
            r = subprocess.run(cmd, text=True, capture_output=True, timeout=180, check=False)
            ans = (r.stdout.strip().splitlines() or ["err"])[0]
            if ans != "unsat" or r.returncode not in (0, 20):
                ok = False
                msgs.append(f"{s}={ans}({r.stderr.strip()[:80]})")
            else:
                msgs.append(f"{s}=unsat")
        except subprocess.TimeoutExpired:
            ok = False
            msgs.append(f"{s}=timeout(180s)")
    return ok, time.monotonic() - t0, len(out_struct), " ".join(msgs)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--solvers", default="bitwuzla,boolector")
    args = ap.parse_args()
    solvers = [s.strip() for s in args.solvers.split(",") if s.strip()]

    text = LEAN_FILE.read_text(encoding="utf-8")
    for rel in ep.PERIPH_RTL_FILES:
        want = hashlib.sha256((ROOT / rel).read_bytes()).hexdigest()
        if f"-- {rel}: {want}" not in text:
            raise SystemExit(f"FAIL: SHA-256 mismatch for {rel} in {LEAN_FILE.name}")

    structs, defs = parse_periph_lean(text)
    t_all = time.monotonic()
    ok_all = True
    total_outs = 0
    with tempfile.TemporaryDirectory(prefix="pe-periph-smt-") as td:
        tmp = pathlib.Path(td)
        for tag, fn_name, builder in TARGETS:
            ok, dt, nouts, msg = check_target(tmp, solvers, tag, fn_name, builder, structs, defs)
            total_outs += nouts
            print(f"[{'PASS' if ok else 'FAIL'}] {tag:14s} ({nouts:2d} outs, {dt:4.2f}s) {msg}", flush=True)
            if not ok:
                ok_all = False
    if not ok_all:
        return 1
    tot = len(TARGETS) * len(solvers)
    print(f"PASS: Periph+Top+ChipFull SV->Lean bridge verified ({tot}/{tot} UNSAT, {total_outs}/{total_outs} outputs across {', '.join(solvers)}, adversarial X, {time.monotonic()-t_all:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
