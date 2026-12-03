#!/usr/bin/env bash
# Deterministically rebuild web/pulse-teach/wirelingo_core.js and
# web/pulse-teach/recorded_evidence.js from ocaml/ and pinned docs/ evidence.
# Requires an opam environment with js_of_ocaml and zarith_stubs_js.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out="$repo/web/pulse-teach"

mkdir -p "$out"

(
  cd "$repo/ocaml"
  dune build --profile=jsoo jsoo/wirelingo_core.bc.js bin/wl_gate0.exe
  cp -f _build/default/jsoo/wirelingo_core.bc.js "$out/wirelingo_core.js"
  chmod 644 "$out/wirelingo_core.js"
)

python3 - "$repo" "$out/recorded_evidence.js" <<'EOF'
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
out_path = Path(sys.argv[2])

def extract_const_json(path, var_name):
    text = path.read_text(encoding="utf-8")
    m = re.search(rf"const\s+{re.escape(var_name)}\s*=\s*(\{{.*\}})\s*;", text, re.S)
    assert m, f"could not parse {var_name} in {path}"
    return json.loads(m.group(1))

pulse_rec = extract_const_json(root / "docs/pulse-teach/record.js", "pulseExample")
reload_rec = extract_const_json(root / "docs/sent-fast/live-reload/trace.js", "reloadCaptures")
i2c_rec = extract_const_json(root / "docs/i2c-autonomous/trace.js", "snapshotTrace")
pulse_a_hex = (root / "docs/pulse-teach/pulse-a.hex").read_text(encoding="utf-8").strip()
pulse_b_hex = (root / "docs/pulse-teach/pulse-b.hex").read_text(encoding="utf-8").strip()

# Pin the provenance of the archived Nov 2026 48 MHz recordings independently of
# docs/judge/replay.py's live SOURCE_REVISION so rebuilds stay byte-for-byte
# deterministic and never misattribute historical waveforms to a newer build.
ARCHIVED_RECORD_REVISION = "90bdb465f4070cb053211245b1f5cebdd4667d8b"

payload = {
    "schema_version": "wirelingo-pulse-teach-web-v1",
    "pinned_replay_revision": ARCHIVED_RECORD_REVISION,
    "pinned_clock_mhz": 48,
    "pinned_clock_ps": 20834,
    "sources": {
        "pulse_teach_record": "docs/pulse-teach/record.js",
        "pulse_a_hex": "docs/pulse-teach/pulse-a.hex",
        "pulse_b_hex": "docs/pulse-teach/pulse-b.hex",
        "live_reload_trace": "docs/sent-fast/live-reload/trace.js",
        "i2c_autonomous_trace": "docs/i2c-autonomous/trace.js",
    },
    "archived_hex": {
        "pulse_a": pulse_a_hex,
        "pulse_b": pulse_b_hex,
    },
    "pulse_teach": pulse_rec,
    "live_reload": reload_rec,
    "i2c_autonomous": i2c_rec,
}

body = (
    "/* Auto-generated from pinned repo evidence in docs/pulse-teach/, "
    "docs/sent-fast/live-reload/, and docs/i2c-autonomous/.\n"
    " * Immutable archived post-layout simulation records — never modified by live cycle-model edits.\n"
    " */\n"
    "\"use strict\";\n"
    "window.WIRELINGO_RECORDED_EVIDENCE = Object.freeze("
    + json.dumps(payload, separators=(",", ":"))
    + ");\n"
)
out_path.write_text(body, encoding="utf-8")
EOF

# Verify zero source maps or machine home paths leaked into the built assets
if grep -rnE "sourceMappingURL|/home/|/Users/|/tmp/claude-" "$out/wirelingo_core.js" "$out/recorded_evidence.js"; then
  echo "ERROR: forbidden path or sourceMappingURL found in $out" >&2
  exit 1
fi
if find "$out" -name "*.map" | grep -q .; then
  echo "ERROR: .map file found in $out" >&2
  exit 1
fi
ls -lh "$out"
