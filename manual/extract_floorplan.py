"""Extract routed floorplan geometry from the final ttihp27a DEF into manual/floorplan_data.json."""
from __future__ import annotations

import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
DEFAULT_OUT = HERE / "floorplan_data.json"
# Official IHP RM_IHPSG13_1P_256x32_c2_bm_bist macro footprint (LEF SIZE, um)
SRAM_W_UM = 416.64
SRAM_H_UM = 118.78


def extract_def(def_path: Path) -> dict:
    raw = def_path.read_bytes()
    txt = raw.decode("utf-8", errors="replace")
    units = int(re.search(r"UNITS DISTANCE MICRONS (\d+)", txt).group(1))
    m_die = re.search(r"DIEAREA\s*\(\s*(\d+)\s+(\d+)\s*\)\s*\(\s*(\d+)\s+(\d+)\s*\)", txt)
    die_w = round(int(m_die.group(3)) / units, 2)
    die_h = round(int(m_die.group(4)) / units, 2)

    macros = []
    for m in re.finditer(
        r"-\s+(\S+)\s+(RM_IHPSG13\S*)\s+\+\s+FIXED\s+\(\s*(\d+)\s+(\d+)\s*\)\s+(\S+)", txt
    ):
        inst = m.group(1).replace("\\", "")
        bank_m = re.search(r"g_bank\[(\d+)\]", inst)
        bank = int(bank_m.group(1)) if bank_m else len(macros)
        macros.append({
            "bank": bank,
            "instance": inst,
            "cell": m.group(2),
            "x_um": round(int(m.group(3)) / units, 2),
            "y_um": round(int(m.group(4)) / units, 2),
            "w_um": SRAM_W_UM,
            "h_um": SRAM_H_UM,
            "orient": m.group(5),
        })
    macros.sort(key=lambda d: d["bank"])

    comp_sec = txt.split("COMPONENTS ")[1].split("END COMPONENTS")[0]
    clusters: dict[int, list[tuple[float, float]]] = defaultdict(list)
    std_cells = 0
    for m in re.finditer(
        r"-\s+(\S+)\s+(\S+)\s+\+\s+(?:PLACED|FIXED)\s+\(\s*(\d+)\s+(\d+)\s*\)", comp_sec
    ):
        inst, cell, x, y = m.group(1), m.group(2), int(m.group(3)) / units, int(m.group(4)) / units
        if cell.startswith(("sg13cmos5l_fill", "sg13cmos5l_decap", "sg13cmos5l_tap", "sg13cmos5l_ant", "RM_IHPSG13")):
            continue
        std_cells += 1
        cm = re.search(r"g_core\\?\[(\d+)\\?\]", inst)
        if cm:
            clusters[int(cm.group(1))].append((x, y))

    fifo_clusters = []
    for cid in sorted(clusters):
        pts = clusters[cid]
        xs = sorted(p[0] for p in pts)
        ys = sorted(p[1] for p in pts)
        n = len(pts)
        fifo_clusters.append({
            "core": cid,
            "cells": n,
            "x_p10_um": round(xs[n // 10], 1),
            "x_p90_um": round(xs[9 * n // 10], 1),
            "y_p10_um": round(ys[n // 10], 1),
            "y_p90_um": round(ys[9 * n // 10], 1),
        })

    pins_sec = txt.split("PINS ")[1].split("END PINS")[0]
    north_pins = []
    for m in re.finditer(r"-\s+(\S+)\s+\+\s+NET.*?\+\s+PLACED\s+\(\s*(\d+)\s+(\d+)\s*\)", pins_sec, re.S):
        name, x, y = m.group(1), round(int(m.group(2)) / units, 2), round(int(m.group(3)) / units, 2)
        if y > die_h - 5.0:
            north_pins.append({"name": name, "x_um": x, "y_um": y})
    north_pins.sort(key=lambda d: d["x_um"])

    return {
        "source_def_name": def_path.name,
        "source_def_sha256": hashlib.sha256(raw).hexdigest(),
        "die_w_um": die_w,
        "die_h_um": die_h,
        "std_cells_non_fill": std_cells,
        "macros": macros,
        "fifo_clusters": fifo_clusters,
        "north_pin_count": len(north_pins),
        "north_pins": north_pins,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("def_path", type=Path, help="Path to final routed tt_um_josusanmartin_protoemu.def")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args()
    data = extract_def(args.def_path)
    args.out.write_text(json.dumps(data, indent=2) + "\n")
    print(f"Extracted {args.out}: die {data['die_w_um']}x{data['die_h_um']} um, {len(data['macros'])} macros, {data['north_pin_count']} north pins")


if __name__ == "__main__":
    main()
