"""Check the ttihp27a Metal4 rails across three IHP SRAMs.

The original PSM log stays in the step directory. Check every reported
overlap against the placed rails, the macro power pins and the macro GDS.
Only the two read-only power checks use the derived connectivity view.
"""
import hashlib
import json
import os
import re
import subprocess
from collections import Counter
from decimal import Decimal
from pathlib import Path

import klayout.db as k

if not __debug__:
    raise RuntimeError("Power-grid checks require Python assertions")

SRAM = "RM_IHPSG13_1P_256x32_c2_bm_bist"
# Exact, sorted (net, left, bottom, right, top) Metal4 rails in tile DBU.
# The independent geometry check catches a missing redundant connection.
RAILS = "4fe3e0b6cb1fe25850be88196f1126b685cd08ad1c52730d83049b233151b33d"
SRAM_GDS = "e77a4d177e02541fe6c58351008455f9a05a715b504f8e318599f3d41bf5f959"
SRAM_LEF = "2f1e886f5c363d743da550c5d255b9f31dd62569dda1405a64e2c90b2278127f"


def digest(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def dbu(coords):
    result = []
    for coord in coords:
        value = Decimal(coord) * 1000
        assert value == int(value)
        result.append(int(value))
    return tuple(result)


def tile_rails(text):
    assert "UNITS DISTANCE MICRONS 1000 ;" in text
    special = text.split("SPECIALNETS 2 ;", 1)[1].split("END SPECIALNETS", 1)[0]
    assert "( PIN VPWR ) ( * VDD ) ( * VDDARRAY! ) ( * VDD! ) + USE POWER" in special
    assert "( PIN VGND ) ( * VSS ) ( * VSS! ) + USE GROUND" in special
    column = r"\bMetal4 (\d+) \+ SHAPE STRIPE \( (\d+) (\d+) \) \( (\d+) (\d+) \)"
    rails = []
    for net in ("VPWR", "VGND"):
        body = special.split(" - " + net + " ", 1)[1].split(" ;", 1)[0]
        for values in re.findall(column, body):
            width, x, y, xx, yy = map(int, values)
            assert width in (2810, 2100) and x == xx and y < yy
            rails.append((net, x - width // 2, y, x + width // 2, yy))
    assert len(set(rails)) == len(rails) == special.count("Metal4") == 132
    packed = json.dumps(sorted(rails), separators=(",", ":")).encode()
    assert hashlib.sha256(packed).hexdigest() == RAILS, "Changed Metal4 power grid"
    return rails


def supply_gaps(design, lef, gds, violations):
    assert digest(gds) == SRAM_GDS and digest(lef) == SRAM_LEF
    layout = k.Layout()
    layout.read(str(gds))
    cell = layout.top_cell()
    assert cell.name == SRAM and layout.dbu == 0.001
    assert all(i.datatype in (0, 2, 25) for i in layout.layer_infos() if i.layer == 50)
    assert all(i.datatype == 0 for i in layout.layer_infos() if i.layer == 49)

    def drawn(layer):
        index = layout.find_layer(layer, 0)
        assert index is not None
        return k.Region(cell.begin_shapes_rec(index)).merged()

    metal, via = drawn(50), drawn(49)
    abstract = lef.read_text()
    heading = "    LAYER Metal4 SPACING 0.21 ;\n"
    prefix, obs = abstract.split(heading)
    assert prefix.count("  OBS\n") == 1
    rect = r"RECT +([\d.]+) +([\d.]+) +([\d.]+) +([\d.]+) ;"

    def pin(name):
        port = prefix.split("  PIN " + name + "\n")[1].split("  END " + name)[0]
        return {dbu(m) for m in re.findall(rect, port.split("LAYER Metal4 ;", 1)[1])}

    vdd, array, gnd = map(pin, ("VDD!", "VDDARRAY!", "VSS!"))
    blocks = {dbu(m) for m in re.findall(rect, obs)}
    assert vdd and array and gnd and blocks
    text = design.read_text()
    inst = r"^\s*- (\S+) " + SRAM + r" \+ FIXED \( (\d+) (\d+) \) FS ;"
    macros = re.findall(inst, text, re.M)
    assert len(macros) == text.count(SRAM) == 3
    rails = tile_rails(text)
    matched, slots = [], set()
    for name, x, y in macros:
        ox, oy = int(x), int(y)
        for net, x1, y1, x2, y2 in rails:
            if net != "VPWR" or not ox <= (x1 + x2) // 2 < ox + 416640:
                continue
            left, right = x1 - ox, x2 - ox
            assert y1 <= oy and y2 >= oy + 118780 and right - left == 2810
            assert all(g[0] >= right + 240 or g[2] <= left - 240 for g in gnd)
            overlap = [b for b in blocks if b[0] < right and b[2] > left]
            if not overlap:
                assert (left, 0, right, 118780) in vdd
                continue
            ((a, bottom, b, top),) = overlap
            assert (bottom, top) == (39085, 45205) and a < left < right < b
            assert (left, 0, right, 38825) in vdd
            assert (left, 45465, right, 118780) in array
            # Both lands must be real metal. Include 260 nm lateral clearance.
            lands = k.Region(k.Box(left, 37825, right, 38825))
            lands += k.Region(k.Box(left, 45465, right, 46465))
            gap = k.Region(k.Box(left - 260, 38825, right + 260, 45465))
            assert (lands - metal).is_empty()
            assert (gap & metal).is_empty() and (gap & via).is_empty()
            matched.append((name, (x1, oy + 118780 - top, x2, oy + 118780 - bottom)))
            slots.add((left, right))

    row = (r"violation type: Shorts\n\tsrcs: inst:(\S+) net:VPWR\n"
           r"\tbbox = \(([\d.]+), ([\d.]+)\) - \(([\d.]+), ([\d.]+)\) on Layer Metal4\n")
    report = violations.read_text()
    assert re.sub(row, "", report) == "", "Unexpected raw power-grid marker"
    actual = [(m[0], dbu(m[1:])) for m in re.findall(row, report)]
    assert len(set(matched)) == len(matched) == 50 and len(slots) == 18
    assert Counter(matched) == Counter(actual), "PSM and drawn power connections disagree"

    opened = set()

    def piece(*coords):
        return "      RECT " + " ".join(str(Decimal(n) / 1000) for n in coords) + " ;\n"

    def split(match):
        a, bottom, b, top = dbu(match.groups())
        if (bottom, top) != (39085, 45205):
            return match[0]
        found = [(x, y) for x, y in slots if a <= x < y <= b]
        if not found:
            return match[0]
        ((left, right),) = found
        assert (left, right) not in opened
        opened.add((left, right))
        return piece(a, bottom, left, top) + piece(right, bottom, b, top)

    updated = re.sub("^      " + rect + "\n", split, obs, flags=re.M)
    assert opened == slots
    return prefix + heading + updated, matched


RAW = r"""
read_db $::env(GRID_ODB)
write_def grid.def
foreach net {VPWR VGND} {
    set report $net.rpt
    close [open $report w]
    set status [catch {check_power_grid -net $net -error_file $report} value]
    puts "RAW $net $status $value"
}
"""

REVIEW = r"""
foreach path [split $::env(GRID_LEFS) "\n"] {read_lef $path}
read_lef grid.lef
read_def grid.def
write_db grid.odb
"""


def reviewed_database(folder, database, libraries, lef, gds):
    """Produce an isolated power-analysis input. Never return a design view."""
    if not __debug__:
        raise RuntimeError("Power-grid checks require Python assertions")
    folder = Path(folder) / "supply-check"
    folder.mkdir()
    files = [Path(database), Path(lef), Path(gds), *map(Path, libraries)]
    sources = {str(f): digest(f) for f in files}

    def run(label, script):
        command = ["openroad", "-no_splash", "-no_init", "-threads", "1", "-exit", label + ".tcl"]
        (folder / command[-1]).write_text(script + '\nputs "END OF CHECK"\n')
        env = dict(os.environ, GRID_ODB=str(database), GRID_LEFS="\n".join(map(str, libraries)))
        log = folder / (label + ".log")
        with log.open("w") as out:
            subprocess.run(command, cwd=folder, env=env, stdout=out, stderr=subprocess.STDOUT, check=True)
        text = log.read_text()
        assert text.endswith("END OF CHECK\n"), log
        return text

    raw = run("original", RAW)
    codes = re.findall(r"^\[(ERROR|WARNING) ([^]]+)\]", raw, re.M)
    assert Counter(codes) == {("WARNING", "PSM-0043"): 50, ("ERROR", "PSM-0069"): 1}, codes[:4]
    assert "RAW VPWR 1 PSM-0069\n" in raw and "RAW VGND 0 1\n" in raw
    assert (folder / "VGND.rpt").stat().st_size == 0
    abstract, markers = supply_gaps(folder / "grid.def", Path(lef), Path(gds), folder / "VPWR.rpt")
    (folder / "grid.lef").write_text(abstract)
    reviewed = run("connectivity", REVIEW)
    assert "[ERROR " not in reviewed and "[WARNING " not in reviewed
    assert all(digest(path) == sources[str(path)] for path in files)
    receipt = dict(sources=sources, markers=markers, raw_psm="PSM-0069", analysis_only=True,
                   derived={p.name: digest(p) for p in sorted(folder.iterdir()) if p.is_file()})
    (folder / "coverage.json").write_text(json.dumps(receipt, indent=2) + "\n")
    return folder / "grid.odb"
