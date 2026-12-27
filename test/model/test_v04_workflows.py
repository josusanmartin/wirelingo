"""v0.4 workflow, toolchain pin, config, and ISA doc hygiene checks."""
import json
from pathlib import Path
import re

import pytest

ROOT = Path(__file__).resolve().parents[2]
WF_DIR = ROOT / ".github/workflows"
PINS = json.loads((ROOT / "flow/release_pins.json").read_text())

ACTION_SHA = "cb8b42247b1281559588339aa31dc0229e10a273"
TOOLS_SHA = "a329b99ef7e38e8c7953c06e2a02fb94bf67dbdd"
PDK_SHA = "e73adb4045731ddec21634146d536380057f6a26"


def test_release_pins_match_v04_toolchain():
    assert PINS["librelane_version"] == "3.1.0rc1"
    assert PINS["pdk"] == PDK_SHA
    assert PINS["tt_gds_action"] == ACTION_SHA
    assert PINS["tt_support_tools"] == TOOLS_SHA
    pdk_models = json.loads((ROOT / "docs/judge/pdk-models.json").read_text())
    assert pdk_models["pdk_revision"] == PDK_SHA


def test_all_workflows_pin_ttihp27a_action_and_retire_v3_generator():
    found = {}
    for path in sorted(WF_DIR.glob("*.yaml")):
        raw = path.read_text()
        active = "\n".join(l for l in raw.splitlines() if not l.lstrip().startswith("#"))
        assert "3.1.0.dev4" not in active, path.name
        assert "gen_config.py" not in active, path.name
        assert "runpy.run_path" not in active, path.name
        uses = re.findall(rf"uses: TinyTapeout/tt-gds-action(?:/[\w/]+)?@{ACTION_SHA} # ttihp27a\n", active + "\n")
        assert len(re.findall("TinyTapeout/tt-gds-action", active)) == len(uses), path.name
        found[path.name] = len(uses)
    assert found == {
        "docs.yaml": 1,
        "fpga.yaml": 1,
        "gds.yaml": 3,
        "release-smoke.yaml": 0,
        "test.yaml": 0,
    }


def test_gds_workflow_uses_official_custom_gds_precheck_and_explicit_pdk_gl_test():
    text = (WF_DIR / "gds.yaml").read_text()
    jobs = re.findall(r"^  ([A-Za-z_]+):\n", text.split("\njobs:\n", 1)[1], flags=re.M)
    assert jobs == ["gds", "precheck", "gl_test", "viewer"]
    assert f"uses: TinyTapeout/tt-gds-action/custom_gds@{ACTION_SHA} # ttihp27a" in text
    assert f"uses: TinyTapeout/tt-gds-action/precheck@{ACTION_SHA} # ttihp27a" in text
    assert f"uses: TinyTapeout/tt-gds-action/viewer@{ACTION_SHA} # ttihp27a" in text
    assert "TinyTapeout/tt-gds-action/gl_test" not in text
    assert "verilog_path: gds/${{ steps.top_module.outputs.TOP_MODULE }}.v" in text
    assert f"tools-ref: {TOOLS_SHA}" in text
    assert f"pdk_version: {PDK_SHA}" in text
    assert "GATES=yes PDK_ROOT=\"$PDK_ROOT\" make" in text
    assert "cmp -s \"tt_submission/${TOP_MODULE}.v\" \"gds/${TOP_MODULE}.v\"" in text
    assert "sha256sum --strict -c evidence/v04-release-layout.sha256" in text
    assert "inventory mismatch" in text
    assert "if [ -f evidence/v04-release-layout.sha256 ]" not in text
    assert "test/sim_build/gl/wave.fst" in text
    assert "test/tb.vcd" not in text and "test/tb.fst" not in text


def test_gds_workflow_layout_guard_enforces_exact_32_entry_inventory():
    """Extract and validate the exact 32-path inventory (29 reviewed inputs + GDS/LEF/NL)
    from gds.yaml and confirm every 29-input path exists in the staging tree."""
    text = (WF_DIR / "gds.yaml").read_text()
    m = re.search(r"expected_paths = \{(.*?)\n          \}", text, re.S)
    assert m, "missing expected_paths inventory in gds.yaml"
    literals = re.findall(r'"([^"]+)"', m.group(1))
    assert len(literals) == 32, len(literals)
    static_inputs = [p for p in literals if "{top}" not in p]
    outputs = [p for p in literals if "{top}" in p]
    assert len(static_inputs) == 29 and len(outputs) == 3
    assert set(outputs) == {"gds/{top}.gds", "lef/{top}.lef", "gds/{top}.v"}
    for rel in static_inputs:
        assert (ROOT / rel).is_file(), f"missing reviewed input {rel}"


def test_gds_workflow_layout_guard_rejects_dropped_gds_double_error(tmp_path):
    """Execute the actual inline guard script from gds.yaml in a scratch tree:
    complete 32-entry manifest passes; dropping the GDS line (W6 double-error)
    or duplicating/adding an entry fails."""
    import hashlib
    import subprocess
    import sys

    text = (WF_DIR / "gds.yaml").read_text()
    body = text.split("python3 - <<'EOF'\n", 1)[1].split("\n          EOF\n", 1)[0]
    script = "\n".join(l[10:] for l in body.splitlines()) + "\n"

    top = "tt_um_josusanmartin_protoemu"
    m = re.search(r"expected_paths = \{(.*?)\n          \}", text, re.S)
    paths = [p.format(top=top) for p in re.findall(r'"([^"]+)"', m.group(1))]
    assert len(paths) == 32

    for rel in paths:
        dst = tmp_path / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if rel == "src/config.json":
            dst.write_text((ROOT / "src/config.json").read_text())
        elif rel == f"gds/{top}.v":
            dst.write_text("module top; sg13cmos5l_buf_1 u0(); RM_IHPSG13_1P_256x32_c2_bm_bist s0(); endmodule\n")
        else:
            dst.write_text(f"dummy {rel}\n")

    manifest = tmp_path / "evidence/v04-release-layout.sha256"
    manifest.parent.mkdir(parents=True, exist_ok=True)
    lines = [f"{hashlib.sha256((tmp_path / rel).read_bytes()).hexdigest()}  {rel}" for rel in sorted(paths)]
    manifest.write_text("\n".join(lines) + "\n")

    env = {"TOP_MODULE": top, "PATH": "/usr/bin:/bin"}
    ok = subprocess.run([sys.executable, "-c", script], cwd=tmp_path, env=env, capture_output=True, text=True)
    assert ok.returncode == 0, ok.stderr

    # Negative control 1: W6 double-error (drop GDS line + stale nonempty GDS)
    (tmp_path / f"gds/{top}.gds").write_text("stale gds payload\n")
    manifest.write_text("\n".join(l for l in lines if not l.endswith(f"gds/{top}.gds")) + "\n")
    bad1 = subprocess.run([sys.executable, "-c", script], cwd=tmp_path, env=env, capture_output=True, text=True)
    assert bad1.returncode != 0 and "inventory mismatch" in bad1.stderr

    # Negative control 2: duplicate entry
    manifest.write_text("\n".join(lines + [lines[0]]) + "\n")
    bad2 = subprocess.run([sys.executable, "-c", script], cwd=tmp_path, env=env, capture_output=True, text=True)
    assert bad2.returncode != 0 and "duplicate entries" in bad2.stderr

    # Negative control 3: extra unexpected path
    manifest.write_text("\n".join(lines + [f"{'0' * 64}  src/extra.sv"]) + "\n")
    bad3 = subprocess.run([sys.executable, "-c", script], cwd=tmp_path, env=env, capture_output=True, text=True)
    assert bad3.returncode != 0 and "inventory mismatch" in bad3.stderr


def test_docs_workflow_pins_ihp_sg13cmos5l_and_tools_ref():
    text = (WF_DIR / "docs.yaml").read_text()
    assert f"uses: TinyTapeout/tt-gds-action/docs@{ACTION_SHA} # ttihp27a" in text
    assert "pdk: ihp-sg13cmos5l" in text
    assert f"tools-ref: {TOOLS_SHA}" in text


def test_v04_config_json_uses_stock_cts_without_clock_hacks():
    cfg = json.loads((ROOT / "src/config.json").read_text())
    assert cfg["CLOCK_PERIOD"] == 20
    assert cfg["CTS_APPLY_NDR"] == "root_only"
    assert cfg["RUN_KLAYOUT_DRC"] == 1
    assert cfg["RUN_CTS"] == 1
    assert cfg["CTS_MACRO_CLUSTERING_MAX_DIAMETER"] == 300
    assert cfg["CTS_DISTANCE_BETWEEN_BUFFERS"] == 240
    dump = json.dumps(cfg)
    for legacy in ("LATE_CLOCK", "SramClockAdvance", "ClockFanout"):
        assert legacy not in dump


def test_isa_doc_matches_v04_normative_contract():
    isa = (ROOT / "docs/isa.md").read_text()
    assert "(v0.4)" in isa.splitlines()[0]
    assert "`0x5045BC04`" in isa
    assert "`0x50453304`" in isa
    assert "`pin_oe[7:0]`" in isa
    assert "`pin_oe[31:0]`" not in isa.split("## 9. v0.4 against v0.3")[0]
    assert "rst_n && rstn" in isa
    assert "RX_ABORT" in isa and "RX_WAIT" in isa
    assert "## 9. v0.4 against v0.3" in isa


def test_sdf_digests_match_across_judge_evidence_and_studio():
    judge_sdf = json.loads((ROOT / "docs/judge/sdf-public.json").read_text())
    summary = json.loads((ROOT / "evidence/v04-signoff-summary.json").read_text())
    studio_ev = (ROOT / "web/studio/ttihp27a_evidence.js").read_text()

    digests = judge_sdf["sdf_sha256_without_date"]
    assert set(digests) == {"slow", "typ", "fast"}
    for corner, digest in digests.items():
        assert re.fullmatch(r"[0-9a-f]{64}", digest), corner
    assert summary["artifacts"]["sdf_sha256_without_date"] == digests
    assert f'slowSdfSha256: "{digests["slow"]}"' in studio_ev
    assert f'typSdfSha256: "{digests["typ"]}"' in studio_ev
    assert f'fastSdfSha256: "{digests["fast"]}"' in studio_ev
    assert f'slow SDF {digests["slow"][:8]}…' in studio_ev
    assert "bb38305b" not in studio_ev

    rel = judge_sdf["release_sdf_archive"]
    assert rel["url"].startswith("https://github.com/josusanmartin/wirelingo/releases/download/")
    assert re.fullmatch(r"[0-9a-f]{64}", rel["sha256"])
    assert isinstance(rel["bytes"], int) and rel["bytes"] > 0


def test_sdf_identity_and_fetch_archive_roots_and_negatives(tmp_path):
    import hashlib
    import sys
    from zipfile import ZipFile

    judge_dir = str(ROOT / "docs/judge")
    if judge_dir not in sys.path:
        sys.path.insert(0, judge_dir)
    import fetch_sdf
    from sdf_identity import verify_sdf

    sample = {
        c: f'(DELAYFILE\n (SDFVERSION "3.0")\n (DATE "Mon Dec 14 11:44:00 2026")\n (CELL "{c}")\n)\n'.encode()
        for c in ("slow", "typ", "fast")
    }
    expected = {
        c: hashlib.sha256(
            re.sub(rb'(?m)^ \(DATE "[^"\r\n]*"\)$', b' (DATE "")', raw)
        ).hexdigest()
        for c, raw in sample.items()
    }

    for root in ("runs/wokwi", "runs/local"):
        arc = tmp_path / f"{root.replace('/', '_')}.zip"
        with ZipFile(arc, "w") as zf:
            for c, raw in sample.items():
                d = fetch_sdf.CORNER_DIRS[c]
                zf.writestr(f"{root}/final/sdf/{d}/tt_um_josusanmartin_protoemu__{d}.sdf", raw)
        for c in ("slow", "typ", "fast"):
            got, digest = fetch_sdf.read_sdf(arc, c, expected)
            assert got == sample[c] and digest == expected[c]

    # Negative controls: wrong corner, mutated payload, missing/duplicate DATE
    wrong_arc = tmp_path / "wrong_corner.zip"
    with ZipFile(wrong_arc, "w") as zf:
        d = fetch_sdf.CORNER_DIRS["slow"]
        zf.writestr(f"runs/wokwi/final/sdf/{d}/tt_um_josusanmartin_protoemu__{d}.sdf", sample["fast"])
    with pytest.raises(ValueError, match="expected the slow SDF, found the fast SDF"):
        fetch_sdf.read_sdf(wrong_arc, "slow", expected)

    mutated = sample["slow"].replace(b'"slow"', b'"slog"')
    with pytest.raises(ValueError, match="does not match"):
        verify_sdf(mutated, expected)

    no_date = re.sub(rb'(?m)^ \(DATE "[^"\r\n]*"\)\n', b"", sample["slow"])
    with pytest.raises(ValueError, match="expected one OpenSTA DATE"):
        verify_sdf(no_date, expected)


def test_studio_manual_link_and_v04_receipts_heading():
    html = (ROOT / "web/studio/index.html").read_text()
    app = (ROOT / "web/studio/app.js").read_text()
    assert (
        'id="manual-link" href="https://github.com/josusanmartin/wirelingo/blob/main/docs/isa.md"'
        in html
    )
    assert 'if (window.location.protocol === "file:") byId("manual-link").href = "../../docs/isa.md";' in app
    assert "ttihp27a-rel1" not in html


def test_gds_viewer_manual_copy_handles_absent_empty_and_populated(tmp_path):
    import shutil
    import subprocess

    text = (WF_DIR / "gds.yaml").read_text()
    marker = "- name: Stage Browser Studio and print PDFs for GitHub Pages\n"
    block = text.split(marker, 1)[1].split("      - uses: TinyTapeout/tt-gds-action/viewer@", 1)[0]
    run_body = block.split("        run: |\n", 1)[1]
    script = "\n".join(line[10:] for line in run_body.splitlines()) + "\n"
    assert "shopt -s nullglob" in script

    for case in ("absent", "empty", "populated"):
        work = tmp_path / case
        studio_src = work / "site-src/web/studio"
        shutil.copytree(ROOT / "web/studio", studio_src)
        if case in ("empty", "populated"):
            (work / "site-src/manual").mkdir(parents=True)
        if case == "populated":
            (work / "site-src/manual/guide.pdf").write_text("%PDF-1.4\n")
        res = subprocess.run(["bash", "-euo", "pipefail", "-c", script], cwd=work, capture_output=True, text=True)
        assert res.returncode == 0, (case, res.stderr)
        page = (work / "gh-pages/studio/index.html").read_text()
        assert '<script defer src=' not in page and '<link rel="stylesheet"' not in page
        for name in ("wirelingo_core.js", "presets.js", "app.js", "style.css", "suite.css"):
            assert (ROOT / "web/studio" / name).read_text() in page
        assert (work / "gh-pages/.nojekyll").is_file()
        assert not (work / "site-src").exists()
        if case == "populated":
            assert (work / "gh-pages/manual/guide.pdf").is_file()
        else:
            assert not (work / "gh-pages/manual").exists()


def test_figures_previews_and_release_smoke_delayed_job():
    import subprocess
    import sys

    res = subprocess.run([sys.executable, str(ROOT / "docs/figures/live_reload.py"), "--check"],
                         capture_output=True, text=True)
    assert res.returncode == 0, res.stdout + res.stderr

    pt_svg = (ROOT / "docs/figures/pulse-teach-story.svg").read_text()
    assert "100 ps" in pt_svg and "280 ps" not in pt_svg
    assert "web/studio/index.html#pulse" in pt_svg and "web/pulse-teach" not in pt_svg
    assert "rel1" not in pt_svg

    arch_svg = (ROOT / "docs/figures/architecture-8x4.svg").read_text()
    assert "42,981 stdcells" in arch_svg and "43,427" not in arch_svg

    assert list((ROOT / "web/studio").glob("preview-*.png")) == []

    bundle = (ROOT / "web/studio/wirelingo_core.js").read_text()
    assert "1346699267" not in bundle, "stale v0.3 ID constant in wirelingo_core.js"

    rs = (WF_DIR / "release-smoke.yaml").read_text()
    assert "delayed-sdf-replay:" in rs
    assert "iverilog_13.0-1_amd64.deb" in rs
    assert "studio_firmware_check.py" in rs
    assert "live_reload.py --check" in rs


def test_replay_git_probe_handles_missing_git_binary(monkeypatch, tmp_path):
    import sys

    judge_dir = str(ROOT / "docs/judge")
    if judge_dir not in sys.path:
        sys.path.insert(0, judge_dir)
    import replay

    def raise_enoent(*args, **kwargs):
        raise FileNotFoundError("git")

    monkeypatch.setattr(replay.subprocess, "run", raise_enoent)
    assert replay._git_has_revision(tmp_path, replay.SOURCE_REVISION) is False


@pytest.mark.parametrize("status,corrupt", [(503, False), (503, True), (200, True), (404, False)])
def test_pdk_fetch_only_falls_back_on_transient_errors(monkeypatch, tmp_path, status, corrupt):
    import hashlib
    from io import BytesIO
    from urllib.error import HTTPError

    monkeypatch.syspath_prepend(str(ROOT / "docs/judge"))
    import fetch_pdk_models as pdk

    good = b"module cell_model; endmodule\n"
    manifest = tmp_path / "models.json"
    manifest.write_text(json.dumps({
        "pdk_revision": PDK_SHA,
        "sha256": {"cell.v": hashlib.sha256(good).hexdigest()},
        "upstream_paths": {"cell.v": "src/cell.v"},
    }))
    monkeypatch.setattr(pdk, "MANIFEST", manifest)
    calls = []

    def retrieve(request, timeout):
        calls.append(request)
        if len(calls) == 1:
            assert request == f"{pdk.UPSTREAM}{PDK_SHA}/src/cell.v"
            if status != 200:
                raise HTTPError(request, status, "test", {}, BytesIO())
        else:
            assert request.full_url == f"{pdk.CONTENTS}src/cell.v?ref={PDK_SHA}"
            assert request.get_header("Accept") == "application/vnd.github.raw+json"
        return BytesIO(good + b"!" if corrupt else good)

    monkeypatch.setattr(pdk, "urlopen", retrieve)
    out = tmp_path / "pdk"
    if corrupt:
        with pytest.raises(ValueError, match="digest mismatch"):
            pdk.fetch(out)
    elif status == 404:
        with pytest.raises(HTTPError) as exc:
            pdk.fetch(out)
        assert exc.value.code == 404
    else:
        assert pdk.fetch(out) == 1
        assert (out / "cell.v").read_bytes() == good
    assert len(calls) == (2 if status == 503 else 1)
    if corrupt or status == 404:
        assert not out.exists()
