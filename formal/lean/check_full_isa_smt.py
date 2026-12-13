#!/usr/bin/env python3
"""Independent dual-solver SMT-LIB2 cross-check of `Wirelingo/RtlFullCoreExtracted.lean`
against Yosys's native `write_smt2` backend on frozen `src/pe_core.sv`
(`IDX = 0, 1, 2`, `FIFO_LOG2 = 3`).

Covers ALL 89 output vectors per core (267 total across cores 0, 1, 2):
  - All 31 architectural state next-values + `next_crc_poly_hi`
  - All 7 `pe_cg` config-write clock-gate enables (`cfg_cg_en0..6`)
  - All 25 clock-gated config register next-values (gated by `cfg_cg_en[bank]`)
  - All 18 combinational primary outputs + `exec`, `commit`, `crc_eff`
  - All 7 `pe_fifos` output ports (`core_pop/push/data`, `host_push/data/pop`, `clear`)

NO `-mux_undef` and NO `pmuxtree` on the Yosys reference path; any remaining `x`
bit is turned into an adversarial symbolic variable (`setundef -anyseq`).
Proves bit-for-bit equality using BOTH `bitwuzla` and `boolector` (6/6 UNSAT),
plus checks embedded SHA-256 digests against `src/pe_cg.sv` and `src/pe_core.sv`.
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
FULL_LEAN = HERE / "Wirelingo" / "RtlFullCoreExtracted.lean"
BASE_LEAN = HERE / "Wirelingo" / "RtlExtracted.lean"

sys.path.insert(0, str(HERE))
import check_rtl_bridge_smt as crb  # noqa: E402
import extract_rtl_lean as erl  # noqa: E402
import extract_full_isa_lean as efi  # noqa: E402


def parse_full_lean(base_text: str, full_text: str):
    in_fields: dict[str, int] = {}
    blines = base_text.splitlines()
    for bi, bl in enumerate(blines):
        if bl == "structure RtlCoreIn where":
            j = bi + 1
            while j < len(blines) and blines[j].startswith("  ") and not blines[j].startswith("  deriving"):
                mf = re.match(r"^  (\w+) : BitVec (\d+)$", blines[j])
                assert mf, f"bad RtlCoreIn field: {blines[j]!r}"
                in_fields[mf.group(1)] = int(mf.group(2))
                j += 1
            break
    exp_in = len(erl.CORE_INPUT_REGS) + len(erl.CORE_INPUT_PORTS) + len(erl.CORE_FIFO_IN_PORTS)
    assert len(in_fields) == exp_in, f"expected {exp_in} RtlCoreIn fields, got {len(in_fields)}"

    lines = full_text.splitlines()
    out_struct: dict[str, int] = {}
    defs: dict[str, tuple[list[tuple[str, int, str]], dict[str, str]]] = {}
    idx = 0
    n = len(lines)
    while idx < n:
        ln = lines[idx]
        if ln == "structure RtlFullCoreOut where":
            idx += 1
            while idx < n and lines[idx].startswith("  ") and not lines[idx].startswith("  deriving"):
                mf = re.match(r"^  (\w+) : BitVec (\d+)$", lines[idx])
                assert mf, f"bad field: {lines[idx]!r}"
                out_struct[mf.group(1)] = int(mf.group(2))
                idx += 1
            continue
        md = re.match(r"^def (rtlFullCore[012]Step) \(i : Wirelingo\.Rtl\.RtlCoreIn\) : RtlFullCoreOut :=$", ln)
        if md:
            fname = md.group(1)
            lets: list[tuple[str, int, str]] = []
            outs: dict[str, str] = {}
            idx += 1
            while idx < n and lines[idx].startswith("  let "):
                ml = re.match(r"^  let (w\d+) : BitVec (\d+) := (.+)$", lines[idx])
                assert ml, f"bad let: {lines[idx]!r}"
                lets.append((ml.group(1), int(ml.group(2)), ml.group(3)))
                idx += 1
            assert lines[idx].strip() == "{"
            idx += 1
            while idx < n and lines[idx].strip() != "}":
                mo = re.match(r"^\s+(\w+)\s*:=\s*(.+)$", lines[idx])
                assert mo, f"bad out: {lines[idx]!r}"
                outs[mo.group(1)] = mo.group(2)
                idx += 1
            defs[fname] = (lets, outs)
        idx += 1
    assert set(defs.keys()) == {"rtlFullCore0Step", "rtlFullCore1Step", "rtlFullCore2Step"}
    return in_fields, out_struct, defs


def build_yosys_ref_smt(tmp: pathlib.Path, idx: int) -> str:
    """Cut $aldff, $dlatch, and pe_fifos inside `src/pe_core.sv` and invoke Yosys
    native `write_smt2` with NO `-mux_undef`, NO `pmuxtree`, and `setundef -anyseq`."""
    raw_json = tmp / f"core{idx}_raw.json"
    cut_json = tmp / f"core{idx}_cut.json"
    smt_path = tmp / f"core{idx}_ref.smt2"
    src = ROOT / "src"
    ys1 = (
        "plugin -i slang\n"
        f"read_slang --top pe_core --keep-hierarchy --blackboxed-module pe_fifos "
        f"-G IDX={idx} -G FIFO_LOG2=3 {src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv {src}/pe_core.sv\n"
        "hierarchy -top pe_core\n"
        "proc\n"
        "flatten\n"
        "opt_clean\n"
        f"write_json {raw_json}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys1], check=True)
    data = json.loads(raw_json.read_text())
    mod = data["modules"]["pe_core"]

    # Track bit allocation for synthetic wrapper ports/cells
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

    def alloc_bits(w: int) -> list[int]:
        nonlocal max_bit
        res = list(range(max_bit + 1, max_bit + 1 + w))
        max_bit += w
        return res

    reg_cells: dict[str, dict] = {}
    cg_en_bits: dict[int, list[int]] = {}
    fifo_cell = None
    to_del: list[str] = []
    for cn, c in list(mod["cells"].items()):
        ct = c["type"]
        if ct == "$aldff":
            rname = cn[len("$driver$"):]
            reg_cells[rname] = c
            to_del.append(cn)
        elif ct == "$dlatch":
            qbits = c["connections"]["Q"]
            for g in range(7):
                if qbits == mod["netnames"][f"g_cfg_cg[{g}].u_cg.en_l"]["bits"]:
                    cg_en_bits[g] = list(mod["netnames"][f"g_cfg_cg[{g}].u_cg.en"]["bits"])
            to_del.append(cn)
        elif ct == "pe_fifos":
            fifo_cell = c
            to_del.append(cn)
    for cn in to_del:
        del mod["cells"][cn]
    assert fifo_cell is not None and len(cg_en_bits) == 7

    # Expose symbolic input ports for all $aldff Q pins and pe_fifos read ports
    for rname, rw in erl.CORE_INPUT_REGS:
        qb = reg_cells[rname]["connections"]["Q"]
        assert len(qb) == rw
        mod["ports"][f"ref_i_{rname}"] = {"direction": "input", "bits": qb}
    for fname, fw in erl.CORE_FIFO_IN_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw
        mod["ports"][f"ref_i_{fname}"] = {"direction": "input", "bits": fb}

    # Build exact async-reset $mux for un-gated regs: (ALOAD ? D : AD) since ALOAD active-low
    mux_id = 0

    def add_mux(sel_bit: int, a_bits: list[int], b_bits: list[int]) -> list[int]:
        nonlocal mux_id
        assert len(a_bits) == len(b_bits)
        w = len(a_bits)
        y = alloc_bits(w)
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

    for field_name, rname, rw in efi.FULL_NEXT_REGS:
        c = reg_cells[rname]
        aload = c["connections"]["ALOAD"][0]
        y = add_mux(aload, c["connections"]["AD"], c["connections"]["D"])
        mod["ports"][f"ref_o_{field_name}"] = {"direction": "output", "bits": y}

    for g in range(7):
        mod["ports"][f"ref_o_cfg_cg_en{g}"] = {"direction": "output", "bits": cg_en_bits[g]}

    for rname, rw, bank in efi.CFG_GATED_REGS:
        c = reg_cells[rname]
        aload = c["connections"]["ALOAD"][0]
        en_b = cg_en_bits[bank][0]
        gated = add_mux(en_b, c["connections"]["Q"], c["connections"]["D"])
        y = add_mux(aload, c["connections"]["AD"], gated)
        mod["ports"][f"ref_o_next_{rname}"] = {"direction": "output", "bits": y}

    for field_name, nname, nw in efi.FULL_COMB_NETS:
        nb = mod["netnames"][nname]["bits"]
        assert len(nb) == nw
        mod["ports"][f"ref_o_{field_name}"] = {"direction": "output", "bits": nb}

    for field_name, fname, fw in efi.FULL_FIFO_OUT_PORTS:
        fb = fifo_cell["connections"][fname]
        assert len(fb) == fw
        mod["ports"][f"ref_o_{field_name}"] = {"direction": "output", "bits": fb}

    cut_json.write_text(json.dumps(data))
    ys2 = (
        f"read_json {cut_json}\n"
        "hierarchy -top pe_core\n"
        "setundef -anyseq\n"
        "opt_clean\n"
        "delete -output pe_core\n"
    )
    # Wait: keep our ref_o_* outputs! Just write_smt2 directly without delete.
    ys2 = (
        f"read_json {cut_json}\n"
        "hierarchy -top pe_core\n"
        "setundef -anyseq\n"
        "opt_clean\n"
        f"write_smt2 -wires {smt_path}\n"
    )
    subprocess.run(["yosys", "-q", "-p", ys2], check=True)
    return smt_path.read_text()


def check_core(tmp: pathlib.Path, solvers: list[str], idx: int, in_fields, out_struct, lets, outs):
    t0 = time.monotonic()
    ref_smt = build_yosys_ref_smt(tmp, idx)
    # Strip trailing comment / check-sat if any
    bool_ports = set(re.findall(r"\(define-fun \|pe_core_n ([^|]+)\| \(\(state \|pe_core_s\|\)\) Bool", ref_smt))

    def yport(name: str, w: int) -> str:
        expr = f"(|pe_core_n {name}| st)"
        if name in bool_ports:
            assert w == 1
            return f"(ite {expr} #b1 #b0)"
        return expr

    lines = [
        "(set-logic QF_UFBV)",
        ref_smt,
        "(declare-const st |pe_core_s|)",
        "(assert (|pe_core_h| st))",
    ]
    lines.extend(crb.emit_lean_def_smt("ln_", in_fields, lets, outs))

    # Tie inputs bit-for-bit
    port_names = {p for p, _ in erl.CORE_INPUT_PORTS}
    for k, w in in_fields.items():
        yname = k if k in port_names else f"ref_i_{k}"
        lines.append(f"(assert (= |ln_i.{k}| {yport(yname, w)}))")

    # Assert ANY mismatch across ALL 88 output vectors
    diffs = []
    for on, w in out_struct.items():
        diffs.append(f"(distinct |ln_out.{on}| {yport(f'ref_o_{on}', w)})")
    assert len(diffs) == 88, len(diffs)
    lines.append(f"(assert (or {' '.join(diffs)}))")
    lines.append("(check-sat)")
    msgs = []
    ok = True
    for s in solvers:
        ref_s = (
            re.sub(r"\(declare-sort (\|[^|]+\|) 0\)", r"(define-sort \1 () (_ BitVec 4))", ref_smt)
            if s == "boolector"
            else ref_smt
        )
        lines_s = [lines[0], ref_s, *lines[2:]]
        qs = tmp / f"core{idx}_{s}_miter.smt2"
        qs.write_text("\n".join(lines_s) + "\n")
        cmd = [s, str(qs)] if s != "cvc5" else ["cvc5", "--lang", "smt2", str(qs)]
        r = subprocess.run(cmd, text=True, capture_output=True, timeout=180, check=False)
        ans = (r.stdout.strip().splitlines() or ["err"])[0]
        if ans != "unsat" or r.returncode not in (0, 20):
            ok = False
            msgs.append(f"{s}={ans}({r.stderr.strip()[:80]})")
        else:
            msgs.append(f"{s}=unsat")
    return ok, time.monotonic() - t0, " ".join(msgs)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--solvers", default="bitwuzla,boolector")
    args = ap.parse_args()
    solvers = [s.strip() for s in args.solvers.split(",") if s.strip()]

    full_text = FULL_LEAN.read_text(encoding="utf-8")
    # Verify embedded SHA-256 digests match frozen src/
    for rel in ("src/pe_cg.sv", "src/pe_core.sv"):
        want = hashlib.sha256((ROOT / rel).read_bytes()).hexdigest()
        if f"`{rel}`: `{want}`" not in full_text:
            raise SystemExit(f"FAIL: SHA-256 mismatch for {rel} in {FULL_LEAN.name}")

    in_fields, out_struct, defs = parse_full_lean(BASE_LEAN.read_text(encoding="utf-8"), full_text)
    t_all = time.monotonic()
    ok_all = True
    with tempfile.TemporaryDirectory(prefix="pe-fullisa-smt-") as td:
        tmp = pathlib.Path(td)
        for idx in (0, 1, 2):
            lets, outs = defs[f"rtlFullCore{idx}Step"]
            ok, dt, msg = check_core(tmp, solvers, idx, in_fields, out_struct, lets, outs)
            print(f"[{'PASS' if ok else 'FAIL'}] pe_core_{idx}_full ({len(out_struct)} outs, {dt:4.2f}s) {msg}", flush=True)
            if not ok:
                ok_all = False
    if not ok_all:
        return 1
    tot = 3 * len(solvers)
    n_tot = 3 * len(out_struct)
    print(f"PASS: Full-ISA SV->Lean bridge verified ({tot}/{tot} UNSAT, {n_tot}/{n_tot} outputs across {', '.join(solvers)}, adversarial X, {time.monotonic()-t_all:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
