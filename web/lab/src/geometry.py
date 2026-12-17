"""Render a direct sample of the released GDS. Only top-level routing and SRAM extents."""

from pathlib import Path
import json, hashlib
import gdstk
from PIL import Image, ImageDraw
import sys

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
g = next((Path(__file__).resolve().parents[3] / "gds").glob("*.gds"))
top = gdstk.read_gds(str(g)).top_level()[0]
(x0, y0), (w, h) = top.bounding_box()
assert (x0, y0) == (0, 0)
info = dict(
    size=[w, h],
    sha=hashlib.sha256(g.read_bytes()).hexdigest(),
    banks=[
        r.bounding_box()
        for r in sorted(
            [r for r in top.references if "bist" in r.cell_name],
            key=lambda r: r.origin[0],
        )
    ],
    labels={a.text: a.origin for a in top.labels if a.layer == 50},
    layers=[],
)
# Draw from GDS coordinates directly, y up on the mask. Supersample for low zoom.
for layer, col in [(10, (238, 178, 116)), (30, (100, 231, 227)), (50, (168, 158, 255))]:
    scale = 3
    im = Image.new("L", (round(w * scale), round(h * scale)))
    pen = ImageDraw.Draw(im)
    count = 0
    for poly in top.polygons:
        if poly.layer != layer or poly.datatype:
            continue
        count += 1
        pen.polygon([(x * scale, (h - y) * scale) for x, y in poly.points], fill=255)
    im = im.resize((2400, round(2400 * h / w)), Image.Resampling.LANCZOS)
    im = im.point(lambda v: min(255, round((v / 255) ** 0.77 * 280)))
    rgb = Image.new("RGBA", im.size, col + (255,))
    rgb.putalpha(im)
    rgb.save(out / f"{layer}.png", optimize=True)
    info["layers"].append([layer, count])
print(info["layers"])
(out / "geo.json").write_text(json.dumps(info))
