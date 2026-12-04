# Wirelingo Studio (Offline OCaml/JS IDE, `wlcc` DSL Compiler & 3-Core Logic Analyzer)

**Wirelingo Studio** is a zero-CDN, zero-`fetch()`, fully self-contained browser IDE, live timing-typed `.wld` protocol compiler (`wlcc`), 3-core cycle-accurate logic analyzer with IEEE 1364 `.vcd` waveform export, and interactive draw-your-own-protocol Pulse-Teach lab compiled directly from `ocaml/` via `js_of_ocaml` (`--opt=3`, 32-bit int + Zarith).

It runs identically when opened directly via `file://` or served over any static HTTP server.

## Open Locally

```sh
# Option 1: open directly via file:// (zero server required)
xdg-open web/studio/index.html    # Linux
open web/studio/index.html        # macOS

# Option 2: serve over local HTTP
python3 -m http.server 8000
# then visit http://127.0.0.1:8000/web/studio/
```

## What Runs Live vs What Is Recorded

- **Tab 01 (`.pasm` Assembly + `.wld` OCaml DSL Mode & 3-Core Logic Analyzer):** Runs the real compiled OCaml `Wirelingo_dsl.Compiler` (`wlcc`), `Wirelingo_asm`, and `Wirelingo_sim.Chip` in-browser with ideal clocks and direct register loads (`Modelhost`). Preloads real repo `.pasm` firmware and all 4 shipped `.wld` protocols (`uart_tx.wld`, `spi_master.wld`, `ws2812.wld`, `dshot600.wld`) with live compile-time `@budget` verdicts, Lean 4 `DeadlineCert` JSON preview, and one-click client-side IEEE 1364 `.vcd` export (`Export .vcd` for GTKWave / Surfer). Excludes external SPI framing overhead and post-layout SDF gate delays.
- **Tab 02 (Draw-Your-Own-Protocol Pulse-Teach Lab):** Runs the real compiled OCaml `Wirelingo_pulse` capture, inference, and Core 1 verification flow live in-browser.
- **Tab 03 (Recorded `ttihp27a-rel1` Post-PnR & SDF Receipts):** Displays immutable post-PnR OpenSTA and slow-corner SDF (`nom_slow_1p08V_125C`, netlist `38deb232…`) signoff & simulation records from `evidence/8x4-release-ttihp27a/`, `docs/cold-bmc8/receipts/gl_slow_sdf.json`, and `bench/speed_challenge/LEADERBOARD.md`.

## Deterministic Rebuild & Gate-0 Parity Check

```sh
# Rebuild web/studio/wirelingo_core.js (and sync web/pulse-teach/wirelingo_core.js)
./ocaml/scripts/build_web_studio.sh

# Verify 0 mismatches across 32-bit edge cases, 4 pulse-teach seeds, and 93 firmware/*.pasm files (13 assembled + 80 diagnostics)
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
```

## Interactive 3D GDS Viewer

Inspect the routed Tiny Tapeout `ttihp27a` GDSII layout in 3D: <https://josusanmartin.com/wirelingo/>
