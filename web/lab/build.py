"""Build two self-contained offline pages using the standard library and pe.asm."""

import base64
import hashlib
import json
from pathlib import Path
import sys
import zipfile
import zlib

from examples import EXAMPLES

LAB = Path(__file__).resolve().parent
ROOT = LAB.parents[1]
SRC = LAB / "src"
ASSETS = LAB / "assets"
sys.path.insert(0, str(ROOT / "tools"))
from pe import asm


def read_data(name):
    return json.loads(zlib.decompress(base64.b64decode((ASSETS / name).read_bytes())))


def script_value(obj):
    return json.dumps(obj, separators=(",", ":")).replace("<", "\\u003c")


def site(out):
    out.mkdir(exist_ok=True, parents=True)
    data = read_data("usb-layout.b64")
    data["eth"] = read_data("ethernet.b64")
    for name, sha in data["rtl"].items():
        if hashlib.sha256((ROOT / "src" / name).read_bytes()).hexdigest() != sha:
            raise ValueError(f"RTL mismatch in {name}")
    for name, sha in [
        (next((ROOT / "gds").glob("*.gds")), data["geo"]["sha"]),
        (ROOT / "firmware/usb_enum_ep1.pasm", data["fw"]),
    ]:
        if hashlib.sha256(name.read_bytes()).hexdigest() != sha:
            raise ValueError(f"Source mismatch in {name}")
    compressed = base64.b64encode(
        zlib.compress(json.dumps(data, separators=(",", ":")).encode(), 9)
    )
    css = (SRC / "style.css").read_text()
    page = (SRC / "index.html").read_text().replace("/*STYLE*/", css)
    page = page.replace("__DATA__", compressed.decode())
    for layer in (10, 30, 50):
        image = base64.b64encode((ASSETS / f"{layer}.png").read_bytes()).decode()
        page = page.replace(f"__L{layer}__", "data:image/png;base64," + image)
    names = ["base", "scene", "wave", "story", "ethernet", "app", "model", "controls"]
    page = page.replace(
        "/*SCRIPT*/", "\n".join((SRC / f"{name}.js").read_text() for name in names)
    )
    (out / "index.html").write_text(page)

    recipes = []
    for name, label, defs, test, pins, budget, behavior, experiment in EXAMPLES:
        src = (ROOT / "firmware" / (name + ".pasm")).read_text()
        prog = asm.assemble(src, defs)
        if len(prog.words) > 256:
            raise ValueError(name)
        recipes.append(
            dict(
                name=name,
                label=label,
                defs=defs,
                test=test,
                pins=pins,
                budget=budget,
                behavior=behavior,
                experiment=experiment,
                src=src,
                words=[f"{w:08x}" for w in prog.words],
            )
        )
    guide = (ROOT / "docs/protocol-guide.md").read_text()
    manual = (SRC / "build.html").read_text().replace("/*STYLE*/", css)
    manual = manual.replace("__RECIPES__", script_value(recipes)).replace(
        "__GUIDE__", script_value(guide)
    )
    manual = manual.replace(
        "__RX__", script_value((ROOT / "firmware/uart_rx.pasm").read_text())
    )
    manual = manual.replace(
        "/*CORE*/", (ROOT / "web/studio/wirelingo_core.js").read_text()
    )
    (out / "build.html").write_text(manual)
    (out / "protocol-guide.md").write_text(guide)

    contents = {
        name: (out / name).read_bytes()
        for name in ["index.html", "build.html", "protocol-guide.md"]
    }
    contents["LICENSE"] = (ROOT / "LICENSE").read_bytes()
    contents["README.md"] = (LAB / "README.md").read_bytes()
    for r in recipes:
        contents[f"examples/{r['name']}.pasm"] = r["src"].encode()
    manifest = "".join(
        f"{hashlib.sha256(body).hexdigest()}  {fn}\n"
        for fn, body in sorted(contents.items())
    )
    contents["SHA256SUMS"] = manifest.encode()
    with zipfile.ZipFile(out / "Wirelingo.zip", "w") as archive:
        for name, body in sorted(contents.items()):
            z = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
            z.external_attr = 0o100644 << 16
            archive.writestr(
                z, body, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9
            )


if __name__ == "__main__":
    site(Path(sys.argv[1]))
