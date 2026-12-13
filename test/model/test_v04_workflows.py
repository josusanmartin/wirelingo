"""v0.4 workflow, toolchain pin, config, and ISA doc hygiene checks."""
import json
from pathlib import Path
import re

import pytest

ROOT = Path(__file__).resolve().parents[2]
WF_DIR = ROOT / ".github/workflows"
PINS = json.loads((ROOT / "flow/release_pins.json").read_text())

ACTION_SHA = "715292c32fb10dbb8efe8e4378e66828e6977c05"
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
