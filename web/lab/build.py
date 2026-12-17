"""Build the suite and standalone Studio from the same checked-in sources."""

import base64
import hashlib
import json
from pathlib import Path
import sys
import zipfile
import zlib

from examples import EXAMPLES
from guide import guide_html

LAB = Path(__file__).resolve().parent
ROOT = LAB.parents[1]
SRC = LAB / "src"
ASSETS = LAB / "assets"
STUDIO = ROOT / "web/studio"
sys.path.insert(0, str(ROOT / "tools"))
from pe import asm


def read_data(name):
    return json.loads(zlib.decompress(base64.b64decode((ASSETS / name).read_bytes())))


def script_value(obj):
    return json.dumps(obj, separators=(",", ":")).replace("<", "\\u003c")


def template(name, current):
    studio = STUDIO
    page = (SRC / name).read_text()
    css = ((studio if current == "workbench" else SRC) / "style.css").read_text() + (
        studio / "suite.css"
    ).read_text()
    nav = (
        (studio / "index.html")
        .read_text()
        .split("<!--SUITE BEGIN-->")[1]
        .split("<!--SUITE END-->")[0]
    )
    nav = nav.replace(' aria-current="page"', "").replace(
        f'data-page="{current}"', f'data-page="{current}" aria-current="page"'
    )
    nav = nav.replace(
        'href="https://josusanmartin.com/wirelingo/lab/"', 'href="index.html"'
    ).replace('href="https://josusanmartin.com/wirelingo/lab/', 'href="')
    policy = """<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; base-uri 'none'; form-action 'none'"><link rel="icon" href="data:,">"""
    return (
        page.replace("<!--SUITE-->", nav)
        .replace("/*STYLE*/", css)
        .replace("<title>", policy + "<title>")
    )


def site(out):
    out.mkdir(exist_ok=True, parents=True)
    data = read_data("usb-layout.b64")
    # Bind each GDS box to its actual bank identity using the placement file.
    cells = json.loads((ROOT / "src/config.json").read_text())["MACROS"]
    macros = cells["RM_IHPSG13_1P_256x32_c2_bm_bist"]["instances"]
    positions = {
        tuple(m["location"]): int(k.split("g_bank[")[1].split("]")[0])
        for k, m in macros.items()
    }
    ids = [positions[tuple(round(v, 6) for v in lo)] for lo, hi in data["geo"]["banks"]]
    if sorted(ids) != [0, 1, 2]:
        raise ValueError("SRAM mapping mismatch")
    data["geo"]["bankIds"] = ids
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
    page = template("index.html", "lab")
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
    toc, article = guide_html(guide)
    (out / "guide.html").write_text(
        template("guide.html", "guide")
        .replace("__TOC__", toc)
        .replace("__ARTICLE__", article)
    )
    manual = template("build.html", "workbench")
    app = (STUDIO / "app.js").read_text()
    shared = []
    for name in ("ESCAPE", "PASM"):
        shared.append(
            app.split("// BEGIN SHARED " + name + "\n")[1].split(
                "// END SHARED " + name + "\n"
            )[0]
        )
    manual = manual.replace("/*WORKBENCH*/", (SRC / "workbench.js").read_text())
    manual = manual.replace("/*HIGHLIGHT*/", "\n".join(shared))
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
        for name in ["index.html", "build.html", "guide.html", "protocol-guide.md"]
    }
    contents["LICENSE"] = (ROOT / "LICENSE").read_bytes()
    contents["README.md"] = (LAB / "README.md").read_bytes()
    for r in recipes:
        contents[f"examples/{r['name']}.pasm"] = r["src"].encode()
    studio_files = {
        f"web/studio/{name}": (STUDIO / name).read_bytes()
        for name in (
            "index.html",
            "style.css",
            "suite.css",
            "wirelingo_core.js",
            "app.js",
            "presets.js",
            "ttihp27a_evidence.js",
            "recorded_evidence.js",
            "README.md",
        )
    }
    html = "web/studio/index.html"
    studio_files[html] = (
        studio_files[html]
        .replace(
            b"https://github.com/josusanmartin/wirelingo/blob/main/docs/isa.md",
            b"../../docs/isa.md",
        )
        .replace(b'id="studio-download"', b'id="studio-download" hidden')
    )
    studio_files["docs/isa.md"] = (ROOT / "docs/isa.md").read_bytes()
    studio_files["LICENSE"] = contents["LICENSE"]
    studio_files["index.html"] = (
        '<!doctype html><meta charset="utf-8"><title>Wirelingo Studio</title>'
        '<meta http-equiv="refresh" content="0;url=web/studio/index.html">'
        '<a href="web/studio/index.html">Open Wirelingo Studio</a>'
    ).encode()
    studio_files["README.md"] = (
        b"# Wirelingo Studio\n\nExtract the whole archive and open index.html in a browser. "
        b"The IDE, examples, simulator, recorded evidence and docs/isa.md work offline. "
        b"Signal Lab, Workbench, Guide, 3D die and GitHub links open online.\n"
    )
    archive_files(out / "Wirelingo-Studio.zip", studio_files)
    contents["index.html"] = contents["index.html"].replace(
        b'class="kit"', b'class="kit" hidden'
    )
    for key in ("index.html", "build.html", "guide.html"):
        contents[key] = (
            contents[key]
            .replace(
                b'href="https://josusanmartin.com/wirelingo/studio/"',
                b'href="web/studio/index.html"',
            )
            .replace(
                b"https://github.com/josusanmartin/wirelingo/blob/main/docs/isa.md",
                b"docs/isa.md",
            )
        )
    for key, value in studio_files.items():
        if key.startswith(("web/", "docs/")):
            contents[key] = value
    contents[html] = (
        contents[html]
        .replace(b'https://josusanmartin.com/wirelingo/lab/"', b'../../index.html"')
        .replace(b"https://josusanmartin.com/wirelingo/lab/", b"../../")
        .replace(b"https://josusanmartin.com/wirelingo/studio/", b"index.html")
    )
    archive_files(out / "Wirelingo.zip", contents)


def archive_files(path, contents):
    contents = contents.copy()
    manifest = "".join(
        f"{hashlib.sha256(body).hexdigest()}  {fn}\n"
        for fn, body in sorted(contents.items())
    )
    contents["SHA256SUMS"] = manifest.encode()
    with zipfile.ZipFile(path, "w") as archive:
        for name, body in sorted(contents.items()):
            z = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
            z.external_attr = 0o100644 << 16
            archive.writestr(
                z, body, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9
            )


if __name__ == "__main__":
    site(Path(sys.argv[1]))
