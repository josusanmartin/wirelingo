# Wirelingo Offline Interactive `pulse-teach` Vertical Slice

This directory is a 100% self-contained static web application placed strictly outside `docs/` so it is never bundled into the Tiny Tapeout `tt_submission` artifact.

- **Zero external dependencies, CDNs, or fonts**
- **Zero `.map` source maps or local machine paths**
- **Identical offline (`file://`) and HTTP behavior** (classic `<script defer>` loading; no `fetch()` calls)

## Opening the demo

- **Offline (`file://`)**: open [index.html](index.html) directly in any modern browser.
- **Local HTTP**:
  ```sh
  python3 -m http.server 8000 --directory .
  # then open http://127.0.0.1:8000/web/pulse-teach/
  ```

## What runs live vs. what is recorded

1. **Live JS Cycle Model (`wirelingo_core.js`)**: Compiled directly from `ocaml/asm/`, `ocaml/sim/`, and `ocaml/pulse/` via `js_of_ocaml` (32-bit `int` runtime, verified bit-exact against native 64-bit OCaml and Python `tools/pe/` by `ocaml/test/gate0_parity.py`). Arbitrary-precision seeds (including holdout `879826646236892377 > Number.MAX_SAFE_INTEGER`) are passed end-to-end as decimal strings into OCaml `Z.t` (Zarith) and exact CPython MT19937. The cycle model uses direct register loading (`Modelhost.apply`), excludes the SPI slave, and runs ideal digital clocks without post-layout SDF delays.
2. **Recorded Post-Layout SDF Simulation (`recorded_evidence.js`)**: Immutable archived Nov 2026 48 MHz post-layout gate-level and slow-corner SDF observations extracted from `docs/pulse-teach/record.js`, `docs/sent-fast/live-reload/trace.js`, and `docs/i2c-autonomous/trace.js` (archived origin revision `90bdb465`, netlist `453d0af7…`, pinned independently in `ocaml/scripts/build_web_pulse_teach.sh` so rebuilds stay byte-for-byte deterministic and never relabel historical captures). Editing the live cycle model never alters these recordings.

## Rebuilding deterministically

Run `ocaml/scripts/build_web_pulse_teach.sh` using an OCaml 5.3 + `js_of_ocaml` + `zarith_stubs_js` environment:

```sh
# Inside protoemu-jsoo:24.04 (or any opam switch with js_of_ocaml 6.5.0 + zarith_stubs_js v0.17.0):
ocaml/scripts/build_web_pulse_teach.sh

# Verify Gate 0 parity (compiled JS vs native 64-bit OCaml vs Python tools/pe/):
python3 ocaml/test/gate0_parity.py \
  --bundle web/pulse-teach/wirelingo_core.js \
  --native ocaml/_build/default/bin/wl_gate0.exe
```

## Pinned toolchain & dependency notices

`wirelingo_core.js` was compiled from this repository's OCaml sources with:

- `ocaml` 5.3.0 (LGPL-2.1-only WITH OCaml-LGPL-linking-exception)
- `dune` 3.25.0 (MIT)
- `zarith` 1.14 (LGPL-2.0-only WITH OCaml-LGPL-linking-exception)
- `zarith_stubs_js` v0.17.0 (MIT, Jane Street)
- `js_of_ocaml` / `js_of_ocaml-compiler` 6.5.0 (LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception)
- Compiler profile: `dune build --profile=jsoo` (`whole_program`, `--opt=3`, no source maps)
