#!/usr/bin/env python3
"""Machine-extract bit-exact combinational logic of the frozen shipping latch
FIFO hierarchy (`src/pe_cg.sv` + `src/pe_fifo.sv` + `src/pe_fifos.sv`, `W=32`,
`LOG2=3`, depth 8 per direction, 16 words joined) into Lean 4
(`Wirelingo/RtlFifoExtracted.lean`) with ZERO edits to `src/`.

Extracted hardware slices (all verified against Yosys native `write_smt2` with
adversarial `setundef -anyseq` X-bits by `check_fifo_bridge_smt.py`):
  1. `rtlCgStep`       — `src/pe_cg.sv` `pe_cg` low-transparent ICG latch (`en_l`, `gclk`)
  2. `rtlLatch32Step`  — `src/pe_cg.sv` `pe_latch #(.W(32))` high-transparent 32-bit `dlhq`
  3. `rtlFifoCombStep` — `src/pe_fifo.sv` `pe_fifo #(.W(32), .LOG2(3))` pointer/level/head/
                         head2 logic + `u_wd_cg` & `g_ent[0..7].{u_cg, u_lat}` port wiring
  4. `rtlFifosCombStep`— `src/pe_fifos.sv` `pe_fifos #(.W(32), .LOG2(3))` normal 8+8 &
                         joined `FJOIN_TX` 16-word transfer/routing logic

Usage:
    python3 formal/lean/extract_fifo_lean.py          # regenerate RtlFifoExtracted.lean
    python3 formal/lean/extract_fifo_lean.py --check  # exit 1 if out of sync with src/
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
OUT_LEAN = HERE / "Wirelingo" / "RtlFifoExtracted.lean"

sys.path.insert(0, str(HERE))
import extract_rtl_lean as erl  # noqa: E402

FIFO_RTL_FILES = [
    "src/pe_cg.sv",
    "src/pe_fifo.sv",
    "src/pe_fifos.sv",
]


def _sha256_map(root: pathlib.Path) -> dict[str, str]:
    return {rel: hashlib.sha256((root / rel).read_bytes()).hexdigest() for rel in FIFO_RTL_FILES}


def _run_ys(script: str, src_root: pathlib.Path) -> dict:
    with tempfile.TemporaryDirectory(prefix="pe-fifo-ext-") as td:
        out_p = pathlib.Path(td) / "out.json"
        ys_p = pathlib.Path(td) / "run.ys"
        ys_p.write_text(script.format(src=src_root / "src", out=out_p))
        r = subprocess.run(["yosys", "-q", "-s", str(ys_p)], text=True, capture_output=True, timeout=120)
        if r.returncode != 0:
            raise RuntimeError(f"yosys failed:\n{r.stderr}\n{r.stdout}")
        return json.loads(out_p.read_text())


def _find_reg_cell(mod: dict, name: str) -> tuple[str, dict]:
    """Locate sequential cell driving wire `name`."""
    wbits = mod["netnames"][name]["bits"]
    for cn, c in mod["cells"].items():
        if c["type"] in ("$dff", "$dffe", "$adff", "$adffe", "$aldff", "$aldffe", "$sdff", "$dlatch"):
            if c["connections"]["Q"] == wbits:
                return cn, c
    raise KeyError(f"register cell for '{name}' not found")


def _emit_pe_cg(src_root: pathlib.Path) -> tuple[str, int]:
    j = _run_ys(
        "plugin -i slang; read_slang --top pe_cg {src}/pe_cg.sv; "
        "proc; opt_expr -mux_undef; opt_clean; write_json {out}",
        src_root,
    )
    mod = j["modules"]["pe_cg"]
    cn, lc = _find_reg_cell(mod, "en_l")
    assert lc["type"] == "$dlatch"
    imap: dict[int, tuple[str, int]] = {}
    for pn in ("clk", "en"):
        imap[mod["ports"][pn]["bits"][0]] = (f"i.{pn}", 0)
    imap[lc["connections"]["Q"][0]] = ("i.en_l", 0)
    em = erl.LeanEmitter(mod, imap, {cn})
    for nm in ("i.clk", "i.en", "i.en_l"):
        em.register_input_width(nm, 1)
    en_expr = em.emit_bits(lc["connections"]["EN"])
    d_expr = em.emit_bits(lc["connections"]["D"])
    pol = int(str(lc["parameters"]["EN_POLARITY"]), 2) if isinstance(lc["parameters"]["EN_POLARITY"], str) else int(lc["parameters"]["EN_POLARITY"])
    cond = f"{en_expr} == {pol}#1"
    next_en_l = f"(if {cond} then {d_expr} else i.en_l)"
    gclk_expr = em.emit_bits(mod["ports"]["gclk"]["bits"])
    body = "\n".join(f"  {ln}" for ln in em.lines)
    code = (
        "structure RtlCgIn where\n"
        "  clk : BitVec 1\n"
        "  en : BitVec 1\n"
        "  en_l : BitVec 1\n"
        "  deriving DecidableEq, Repr\n\n"
        "structure RtlCgOut where\n"
        "  next_en_l : BitVec 1\n"
        "  gclk : BitVec 1\n"
        "  deriving DecidableEq, Repr\n\n"
        "def rtlCgStep (i : RtlCgIn) : RtlCgOut :=\n"
        + (body + "\n" if body else "")
        + f"  {{ next_en_l := {next_en_l}, gclk := {gclk_expr} }}\n"
    )
    return code, em.counter


def _emit_pe_latch(src_root: pathlib.Path) -> tuple[str, int]:
    j = _run_ys(
        "plugin -i slang; read_slang --top pe_latch -G W=32 {src}/pe_cg.sv; "
        "proc; opt_expr -mux_undef; opt_clean; write_json {out}",
        src_root,
    )
    mod = j["modules"]["pe_latch"]
    r_bits = mod["netnames"]["r"]["bits"]
    bit_to_idx = {b: idx for idx, b in enumerate(r_bits)}
    dl_cells = [(cn, c) for cn, c in sorted(mod["cells"].items()) if c["type"] == "$dlatch"]
    assert dl_cells, f"no $dlatch cells in pe_latch: {list(mod['cells'])}"
    cut = {cn for cn, _ in dl_cells}
    imap: dict[int, tuple[str, int]] = {}
    imap[mod["ports"]["en"]["bits"][0]] = ("i.en", 0)
    for k, b in enumerate(mod["ports"]["d"]["bits"]):
        imap[b] = ("i.d", k)
    for k, b in enumerate(r_bits):
        imap[b] = ("i.r", k)
    em = erl.LeanEmitter(mod, imap, cut)
    em.register_input_width("i.en", 1)
    em.register_input_width("i.d", 32)
    em.register_input_width("i.r", 32)
    if len(dl_cells) == 1 and dl_cells[0][1]["connections"]["Q"] == r_bits:
        lc = dl_cells[0][1]
        en_expr = em.emit_bits(lc["connections"]["EN"])
        d_expr = em.emit_bits(lc["connections"]["D"])
        pol = int(str(lc["parameters"]["EN_POLARITY"]), 2) if isinstance(lc["parameters"]["EN_POLARITY"], str) else int(lc["parameters"]["EN_POLARITY"])
        next_r = f"(if {en_expr} == {pol}#1 then {d_expr} else i.r)"
    else:
        bit_exprs: list[str | None] = [None] * 32
        for _, lc in dl_cells:
            en_e = em.emit_bits(lc["connections"]["EN"])
            pol = int(str(lc["parameters"]["EN_POLARITY"]), 2) if isinstance(lc["parameters"]["EN_POLARITY"], str) else int(lc["parameters"]["EN_POLARITY"])
            for qb, db in zip(lc["connections"]["Q"], lc["connections"]["D"]):
                idx = bit_to_idx[qb]
                de = em.emit_bits([db])
                bit_exprs[idx] = f"(if {en_e} == {pol}#1 then {de} else (i.r.extractLsb' {idx} 1))"
        assert all(x is not None for x in bit_exprs)
        # Concatenate MSB..LSB
        acc = bit_exprs[31]
        for idx in range(30, -1, -1):
            acc = f"({acc} ++ {bit_exprs[idx]})"
        next_r = acc
    q_expr = em.emit_bits(mod["ports"]["q"]["bits"])
    body = "\n".join(f"  {ln}" for ln in em.lines)
    code = (
        "structure RtlLatch32In where\n"
        "  en : BitVec 1\n"
        "  d : BitVec 32\n"
        "  r : BitVec 32\n"
        "  deriving DecidableEq, Repr\n\n"
        "structure RtlLatch32Out where\n"
        "  next_r : BitVec 32\n"
        "  q : BitVec 32\n"
        "  deriving DecidableEq, Repr\n\n"
        "def rtlLatch32Step (i : RtlLatch32In) : RtlLatch32Out :=\n"
        + (body + "\n" if body else "")
        + f"  {{ next_r := {next_r}, q := {q_expr} }}\n"
    )
    return code, em.counter


def _reg_next_expr(em: erl.LeanEmitter, c: dict, cur_var: str) -> str:
    ct = c["type"]
    con = c["connections"]
    par = c["parameters"]
    d_e = em.emit_bits(con["D"])
    if ct == "$dff":
        return d_e
    if ct == "$adff":
        ar = em.emit_bits(con["ARST"])
        pol = int(str(par["ARST_POLARITY"]), 2)
        aval_s = str(par["ARST_VALUE"])
        w = len(con["Q"])
        aval = int(aval_s, 2)
        return f"(if {ar} == {pol}#1 then {aval}#{w} else {d_e})"
    if ct == "$aldff":
        al = em.emit_bits(con["ALOAD"])
        pol = int(str(par["ALOAD_POLARITY"]), 2)
        ad = em.emit_bits(con["AD"])
        return f"(if {al} == {pol}#1 then {ad} else {d_e})"
    if ct == "$dffe":
        en = em.emit_bits(con["EN"])
        pol = int(str(par["EN_POLARITY"]), 2)
        return f"(if {en} == {pol}#1 then {d_e} else {cur_var})"
    raise RuntimeError(f"unsupported cell type {ct}")


def _emit_pe_fifo(src_root: pathlib.Path) -> tuple[str, int]:
    j = _run_ys(
        "plugin -i slang; read_slang --top pe_fifo --keep-hierarchy "
        "--blackboxed-module pe_cg --blackboxed-module pe_latch "
        "-G W=32 -G LOG2=3 {src}/pe_cg.sv {src}/pe_fifo.sv; "
        "proc; opt_expr; opt_muxtree; opt_clean; pmuxtree; opt_expr -mux_undef; opt_clean; "
        "write_json {out}",
        src_root,
    )
    mod = j["modules"]["pe_fifo"]
    cut_cells: set[str] = set()
    imap: dict[int, tuple[str, int]] = {}
    in_fields: list[tuple[str, int]] = []

    def reg_in(name: str, bits: list):
        in_fields.append((name, len(bits)))
        for k, b in enumerate(bits):
            imap[b] = (f"i.{name}", k)

    # Primary inputs (excluding clk, handled by 2-phase hardware wrapper)
    for pn in ("rst_n", "clear", "push", "push_data", "pop"):
        reg_in(pn, mod["ports"][pn]["bits"])

    # Sequential registers: rd, wr, cnt, wd
    reg_cells: dict[str, dict] = {}
    for rn in ("rd", "wr", "cnt", "wd"):
        cn, c = _find_reg_cell(mod, rn)
        cut_cells.add(cn)
        reg_cells[rn] = c
        reg_in(rn, c["connections"]["Q"])

    # Cut blackbox instances: u_wd_cg, g_ent[e].u_cg, g_ent[e].u_lat
    wd_cg = None
    ent_cg: dict[int, dict] = {}
    ent_lat: dict[int, dict] = {}
    for cn, c in mod["cells"].items():
        clean = cn.lstrip("\\")
        if clean == "u_wd_cg":
            cut_cells.add(cn)
            wd_cg = c
        elif clean.startswith("g_ent[") and clean.endswith("].u_cg"):
            idx = int(clean[6:clean.index("]")])
            cut_cells.add(cn)
            ent_cg[idx] = c
        elif clean.startswith("g_ent[") and clean.endswith("].u_lat"):
            idx = int(clean[6:clean.index("]")])
            cut_cells.add(cn)
            ent_lat[idx] = c
    assert wd_cg is not None and len(ent_cg) == 8 and len(ent_lat) == 8
    # Note: verify wd's clock pin IS u_wd_cg.gclk, and ent_lat[e].en IS ent_cg[e].gclk!
    assert reg_cells["wd"]["connections"]["CLK"] == wd_cg["connections"]["gclk"]
    for e in range(8):
        assert ent_lat[e]["connections"]["en"] == ent_cg[e]["connections"]["gclk"]
        reg_in(f"ent{e}", ent_lat[e]["connections"]["q"])

    em = erl.LeanEmitter(mod, imap, cut_cells)
    for fn, fw in in_fields:
        em.register_input_width(f"i.{fn}", fw)

    outs: list[tuple[str, int, str]] = [
        ("head", 32, em.emit_bits(mod["ports"]["head"]["bits"])),
        ("head2", 32, em.emit_bits(mod["ports"]["head2"]["bits"])),
        ("level", 4, em.emit_bits(mod["ports"]["level"]["bits"])),
        ("next_rd", 3, _reg_next_expr(em, reg_cells["rd"], "i.rd")),
        ("next_wr", 3, _reg_next_expr(em, reg_cells["wr"], "i.wr")),
        ("next_cnt", 4, _reg_next_expr(em, reg_cells["cnt"], "i.cnt")),
        ("wd_cg_en", 1, em.emit_bits(wd_cg["connections"]["en"])),
        ("wd_d", 32, em.emit_bits(reg_cells["wd"]["connections"]["D"])),
    ]
    for e in range(8):
        outs.append((f"ent_cg_en{e}", 1, em.emit_bits(ent_cg[e]["connections"]["en"])))
        outs.append((f"ent_lat_d{e}", 32, em.emit_bits(ent_lat[e]["connections"]["d"])))

    in_def = "\n".join(f"  {fn} : BitVec {fw}" for fn, fw in in_fields)
    out_def = "\n".join(f"  {fn} : BitVec {fw}" for fn, fw, _ in outs)
    body = "\n".join(f"  {ln}" for ln in em.lines)
    ret = ",\n".join(f"    {fn} := {ex}" for fn, _, ex in outs)
    code = (
        "structure RtlFifoIn where\n"
        f"{in_def}\n"
        "  deriving DecidableEq, Repr\n\n"
        "structure RtlFifoOut where\n"
        f"{out_def}\n"
        "  deriving DecidableEq, Repr\n\n"
        "def rtlFifoCombStep (i : RtlFifoIn) : RtlFifoOut :=\n"
        f"{body}\n"
        "  {\n"
        f"{ret}\n"
        "  }\n"
    )
    return code, em.counter


def _emit_pe_fifos(src_root: pathlib.Path) -> tuple[str, int]:
    j = _run_ys(
        "plugin -i slang; read_slang --top pe_fifos --keep-hierarchy "
        "--blackboxed-module pe_fifo "
        "-G W=32 -G LOG2=3 {src}/pe_cg.sv {src}/pe_fifo.sv {src}/pe_fifos.sv; "
        "proc; opt_expr; opt_muxtree; opt_clean; pmuxtree; opt_expr -mux_undef; opt_clean; "
        "write_json {out}",
        src_root,
    )
    mod = j["modules"]["pe_fifos"]
    cut_cells = {cn for cn in mod["cells"] if cn.lstrip("\\") in ("txf", "rxf")}
    txf = mod["cells"]["txf"]
    rxf = mod["cells"]["rxf"]
    assert txf["connections"]["clk"] == mod["ports"]["clk"]["bits"]
    assert rxf["connections"]["clk"] == mod["ports"]["clk"]["bits"]

    imap: dict[int, tuple[str, int]] = {}
    in_fields: list[tuple[str, int]] = []

    def reg_in(name: str, bits: list):
        in_fields.append((name, len(bits)))
        for k, b in enumerate(bits):
            imap[b] = (f"i.{name}", k)

    for pn in ("rst_n", "clear", "fjoin", "host_push", "host_data", "host_pop", "core_pop", "core_push", "core_data"):
        reg_in(pn, mod["ports"][pn]["bits"])
    reg_in("txf_head_in", txf["connections"]["head"])
    reg_in("txf_level_in", txf["connections"]["level"])
    reg_in("rxf_head_in", rxf["connections"]["head"])
    reg_in("rxf_head2_in", rxf["connections"]["head2"])
    reg_in("rxf_level_in", rxf["connections"]["level"])

    em = erl.LeanEmitter(mod, imap, cut_cells)
    for fn, fw in in_fields:
        em.register_input_width(f"i.{fn}", fw)

    outs: list[tuple[str, int, str]] = [
        ("txf_rst_n", 1, em.emit_bits(txf["connections"]["rst_n"])),
        ("txf_clear", 1, em.emit_bits(txf["connections"]["clear"])),
        ("txf_push", 1, em.emit_bits(txf["connections"]["push"])),
        ("txf_push_data", 32, em.emit_bits(txf["connections"]["push_data"])),
        ("txf_pop", 1, em.emit_bits(txf["connections"]["pop"])),
        ("rxf_rst_n", 1, em.emit_bits(rxf["connections"]["rst_n"])),
        ("rxf_clear", 1, em.emit_bits(rxf["connections"]["clear"])),
        ("rxf_push", 1, em.emit_bits(rxf["connections"]["push"])),
        ("rxf_push_data", 32, em.emit_bits(rxf["connections"]["push_data"])),
        ("rxf_pop", 1, em.emit_bits(rxf["connections"]["pop"])),
        ("txf_head", 32, em.emit_bits(mod["ports"]["txf_head"]["bits"])),
        ("rxf_head", 32, em.emit_bits(mod["ports"]["rxf_head"]["bits"])),
        ("rxf_head2", 32, em.emit_bits(mod["ports"]["rxf_head2"]["bits"])),
        ("txf_level", 4, em.emit_bits(mod["ports"]["txf_level"]["bits"])),
        ("rxf_level", 4, em.emit_bits(mod["ports"]["rxf_level"]["bits"])),
        ("pq_head", 32, em.emit_bits(mod["ports"]["pq_head"]["bits"])),
        ("pq_empty", 1, em.emit_bits(mod["ports"]["pq_empty"]["bits"])),
        ("rx_block", 1, em.emit_bits(mod["ports"]["rx_block"]["bits"])),
    ]

    in_def = "\n".join(f"  {fn} : BitVec {fw}" for fn, fw in in_fields)
    out_def = "\n".join(f"  {fn} : BitVec {fw}" for fn, fw, _ in outs)
    body = "\n".join(f"  {ln}" for ln in em.lines)
    ret = ",\n".join(f"    {fn} := {ex}" for fn, _, ex in outs)
    code = (
        "structure RtlFifosIn where\n"
        f"{in_def}\n"
        "  deriving DecidableEq, Repr\n\n"
        "structure RtlFifosOut where\n"
        f"{out_def}\n"
        "  deriving DecidableEq, Repr\n\n"
        "def rtlFifosCombStep (i : RtlFifosIn) : RtlFifosOut :=\n"
        + (body + "\n" if body else "")
        + "  {\n"
        f"{ret}\n"
        "  }\n"
    )
    return code, em.counter


def generate(src_root: pathlib.Path) -> str:
    hashes = _sha256_map(src_root)
    cg_code, n_cg = _emit_pe_cg(src_root)
    lat_code, n_lat = _emit_pe_latch(src_root)
    fifo_code, n_fifo = _emit_pe_fifo(src_root)
    fifos_code, n_fifos = _emit_pe_fifos(src_root)

    hdr_hashes = "\n".join(f"--   {k}: {v}" for k, v in hashes.items())
    return (
        "/-!\n"
        "# Machine-Extracted Latch FIFO RTL (`Wirelingo.RtlFifoExtracted`)\n\n"
        "AUTO-GENERATED by `formal/lean/extract_fifo_lean.py` via Yosys + `read_slang`.\n"
        "DO NOT EDIT BY HAND. Cross-checked against Yosys native `write_smt2` (with\n"
        "adversarial `setundef -anyseq` X-bits) by `check_fifo_bridge_smt.py`.\n\n"
        "Source SHA-256 digests:\n"
        f"{hdr_hashes}\n\n"
        f"Extracted SSA cells: pe_cg={n_cg}, pe_latch_32={n_lat}, "
        f"pe_fifo_d8={n_fifo}, pe_fifos_d8={n_fifos}.\n"
        "-/\n\n"
        "namespace Wirelingo.Rtl\n\n"
        + cg_code + "\n"
        + lat_code + "\n"
        + fifo_code + "\n"
        + fifos_code + "\n"
        + "end Wirelingo.Rtl\n"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="Fail if RtlFifoExtracted.lean differs")
    args = ap.parse_args()
    text = generate(ROOT)
    if args.check:
        if not OUT_LEAN.exists() or OUT_LEAN.read_text() != text:
            print(f"ERROR: {OUT_LEAN} is out of date; re-run extract_fifo_lean.py", file=sys.stderr)
            return 1
        print(f"PASS: {OUT_LEAN.name} matches frozen src/ RTL SHA-256 & Yosys extraction")
        return 0
    OUT_LEAN.write_text(text)
    print(f"Wrote {OUT_LEAN} ({len(text.splitlines())} lines)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
