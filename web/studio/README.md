# Wirelingo Studio

**Offline-first browser IDE, 3-core logic analyzer, interactive Pulse-Teach Lab, and recorded `v0.4` post-PnR signoff & SDF receipt viewer.**

[Download the standalone IDE](https://josusanmartin.com/wirelingo/lab/Wirelingo-Studio.zip)
or get the [full offline kit](https://josusanmartin.com/wirelingo/lab/Wirelingo.zip).
Extract the archive and open `index.html`. Both include the ISA manual and
a `SHA256SUMS` file. The browser runs the compiler and simulator locally.
The standalone package links to the companion tools online.

Build both packages with `python3 web/lab/build.py out/lab` at the repository root.
To run Studio directly from a checkout use

```bash
xdg-open web/studio/index.html   # or: python3 -m http.server -d web/studio 8080
```

Studio opens with a running UART loopback. Core 1 receives `WL!3` in an
820-cycle simulation. Use the UART, SPI and I²C shortcuts or select any
PASM or WLD preset from the dropdown. **Reset** reloads that
preset and discards edits. **Assemble & Run** simulates the enabled cores
and shows a run number, elapsed time and cycle count beside the controls.
It does not send commands to a board.

For hosting, run `python3 web/studio/standalone.py out/studio.html` with
an existing output directory. The generated page embeds the styles,
simulator, programs and application script together so browsers cannot
combine an older script with a newer page.

## Tabs & Epistemic Boundaries

1. **IDE & Analyzer (LIVE CYCLE MODEL):** Compiles `.pasm` and `.wld` protocols in-browser via the Js_of_ocaml-compiled `WirelingoCore` (`wirelingo_core.js`, Gate-0 verified against Python across 95 firmware programs and 4 Pulse-Teach seeds with `0` mismatches) and simulates all 3 cores with ideal clocks.
2. **Pulse-Teach Lab (LIVE CYCLE MODEL):** Runs the full Core 0 capture → compiler synthesis → Core 1 replacement workflow interactively in the browser on arbitrary seeds and timing edits.
3. **Signoff & SDF Receipts (IMMUTABLE RECORDED `v0.4` EVIDENCE):** Displays recorded post-PnR OpenSTA, KLayout DRC/LVS, Tiny Tapeout precheck, and post-layout SDF gate-level traces for the shipping **`v0.4` (`0x50453304`)** layout (`gds/tt_um_josusanmartin_protoemu.v`, SHA-256 `f774452c…`). Edits in Tabs 1 & 2 never alter Tab 3.

## Files

- `index.html`, `suite.css`, `style.css`, `app.js` — self-contained browser UI (no bundler or external dependencies).
- `wirelingo_core.js` — compiled OCaml assembler (`wl_asm`), DSL compiler (`wlcc`), and 3-core cycle simulator.
- `presets.js` — curated `.pasm` and `.wld` protocol presets.
- `ttihp27a_evidence.js` — recorded `v0.4` (`0x50453304`) OpenSTA, precheck, and post-layout SDF verification summary.
- `recorded_evidence.js` — embedded `v0.4` post-layout captures for `pulse-teach`, `live-reload`, and `i2c-autonomous` (derived from `docs/pulse-teach/`, `docs/sent-fast/live-reload/`, and `docs/i2c-autonomous/`).

## Verification

```bash
# Gate-0 parity (OCaml JS bundle vs Python reference across 95 firmware files + 4 Pulse-Teach seeds):
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js

# Browser UI & preset unit tests:
for t in ocaml/test/studio_*.js; do node "$t"; done
```
