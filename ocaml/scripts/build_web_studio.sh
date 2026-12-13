#!/usr/bin/env bash
# Deterministically rebuild web/studio/wirelingo_core.js (and sync the shared
# web/pulse-teach/wirelingo_core.js bundle) from ocaml/ using js_of_ocaml --opt=3.
#
# Uses local opam/dune when available, or automatically runs inside the pinned
# Docker image protoemu-jsoo:24.04 mounted at /work (zero /home/ path leaks).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
studio_out="$repo/web/studio"
pulse_out="$repo/web/pulse-teach"
docker_img="${WIRELINGO_JSOO_IMAGE:-protoemu-jsoo:24.04}"

mkdir -p "$studio_out" "$pulse_out"

if command -v dune >/dev/null 2>&1; then
  (
    cd "$repo/ocaml"
    dune build --profile=jsoo jsoo/wirelingo_core.bc.js bin/wl_gate0.exe
    cp -f _build/default/jsoo/wirelingo_core.bc.js "$studio_out/wirelingo_core.js"
    cp -f _build/default/jsoo/wirelingo_core.bc.js "$pulse_out/wirelingo_core.js"
    chmod 644 "$studio_out/wirelingo_core.js" "$pulse_out/wirelingo_core.js"
  )
else
  if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: neither dune nor docker is available in PATH" >&2
    exit 1
  fi
  docker run --rm \
    -v "$repo:/work" \
    -w /work/ocaml \
    "$docker_img" \
    bash -lc '
      set -euo pipefail
      eval "$(opam env)"
      build_dir="/tmp/wl_jsoo_build"
      rm -rf "$build_dir"
      dune build --build-dir="$build_dir" --profile=jsoo jsoo/wirelingo_core.bc.js bin/wl_gate0.exe
      cp -f "$build_dir/default/jsoo/wirelingo_core.bc.js" /work/web/studio/wirelingo_core.js
      cp -f "$build_dir/default/jsoo/wirelingo_core.bc.js" /work/web/pulse-teach/wirelingo_core.js
      chmod 644 /work/web/studio/wirelingo_core.js /work/web/pulse-teach/wirelingo_core.js
    '
fi

# Verify zero source maps or machine home paths leaked into the built assets
for f in "$studio_out/wirelingo_core.js" "$pulse_out/wirelingo_core.js"; do
  if grep -rnE "sourceMappingURL|/home/|/Users/|/tmp/claude-" "$f"; then
    echo "ERROR: forbidden path or sourceMappingURL found in $f" >&2
    exit 1
  fi
done
if find "$studio_out" "$pulse_out" -name "*.map" | grep -q .; then
  echo "ERROR: .map file found in web output" >&2
  exit 1
fi

ls -lh "$studio_out/wirelingo_core.js" "$pulse_out/wirelingo_core.js"
