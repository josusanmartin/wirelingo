# Wirelingo (`tt_um_josusanmartin_protoemu`)

**A three-core programmable protocol emulator ASIC for Tiny Tapeout `ttihp27a` (IHP SG13CMOS5L 130 nm, 8×4 tiles, ISA `v0.4`, ID `0x50453304`).**

Wirelingo puts three deterministic 32-bit bit-banging cores onto an 8×4 tile (`1,724.16 × 710.64 µm`), each backed by its own `256 × 32` SRAM instruction bank and 8-word TX/RX FIFOs, plus a shared NRZ/NRZI/Manchester line unit on Core 0 and a source-synchronous SPI/QSPI host port. A host can capture an unknown wire signal, compile a standalone state machine for it, load it into one core while the other two keep running, and disconnect.

> **Status:** Hardened locally on the pinned `ttihp27a` toolchain (`LibreLane 3.1.0rc1`, IHP Open PDK `e73adb40`, `tt-support-tools` `a329b99e`) with **0 DRC / 0 LVS / 10/10 local Tiny Tapeout precheck**. **Nothing has been fabricated yet** — every result below comes from formal proofs, extracted OpenSTA, or digital simulation, never silicon measurements.

<p align="center">
  <img src="docs/figures/v04-layout.png" alt="Wirelingo v0.4 routed 8x4 GDS layout" width="92%">
</p>

## What the chip does (three runnable demonstrations)

1. **Teach, change, refuse (`docs/pulse-teach/`)** — Core 0 captures an unknown pulse sensor with a logic-analyzer image (`la_capture.pasm`), the host synthesizes a standalone Core 1 responder (47 words for Sensor A, 45 for Sensor B) and loads Core 1's SRAM bank over SPI, and Core 1 then replays autonomously with the host SPI idle (accepting valid timings and staying silent on out-of-spec/truncated/extra pulses).
2. **Live core hot-swap under traffic (`docs/sent-fast/`)** — Because each core owns a private 256-word SRAM bank, the host halts and reloads Core 2 (77-word SAE J2716 SENT, then back to 14-word UART) over SPI while Core 0 transmits continuous 8N1 UART (`≤ 100 ps` slow-SDF error vs `10,416 ps` budget) and Core 1 reads an I²C EEPROM (`0 ps` SCL cadence error).
3. **Autonomous I²C capture and replay (`docs/i2c-autonomous/`)** — Core 0 passively captures an I²C bus (`387` records), the host assembles a 67-word + 64-word-table standalone target and loads it into Core 1's SRAM bank, and Core 1 then replays all 13 bus transactions plus 28 interrupted-frame recovery cases with zero host intervention after setup.

An offline browser IDE with the independent OCaml (`js_of_ocaml`) assembler, cycle simulator, `wlcc` timing-typed DSL compiler, Pulse-Teach synthesizer, and recorded `v0.4` receipts lives at [`web/studio/index.html`](web/studio/index.html) (works directly via `file://`, zero external requests).

## Verification & physical signoff (`v0.4`, `0x50453304`)

| Layer | Result | Scope & explicit boundary |
|---|---|---|
| **RTL & cycle model** | `33/33` top-level SPI tests (RTL & GL), random 3-core lockstep, `95/95` OCaml↔Python assembler parity (`95,703` relocated words), `v0.4` Hardcaml RTL port formally equivalent to `src/` | Digital simulation (Icarus Verilog + cocotb) and independent OCaml/Hardcaml stack (`ocaml/`) |
| **Formal (SymbiYosys + Lean 4)** | `35/35` SBY tasks (`24` prove + `11` cover across `11` suites; `47` formal mutation checks / `45` distinct edits across `formal_highroi_mutants.py` & `formal_tier2_mutants.py`); Lean 4 `288` audited theorems (`0 sorry`) + `32/32` UNSAT dual-solver SV→Lean SMT (`bitwuzla`+`boolector`) + `13/13` Yosys/Slang frontend equiv | Proves architectural, isolation, reset-clamp, FIFO, line-unit, and `wlcc`/Pulse-Teach timing properties on `src/` RTL; does not model analog pads or metastability |
| **Extracted OpenSTA (`50 MHz`)** | Slow setup **`+861.6 ps`** (`52.3 MHz`, `bank 1 A_DOUT[29] → PIN_OUT[14]`), fast hold **`+243.8 ps`**, SCK `+2,754 / +320 ps`, `0` violations all 3 PVT | Propagated `clk` & `sck` (`20 ns`), `600 ps` slew, `250 ps` setup & hold uncertainty, 5% derate; stock CTS (`0` manual clock skew); rated to `≤ 2.0 ns` input slew (`+843 ps`) |
| **Physical signoff & layout** | `0` route DRC, `0` antenna, `0` KLayout DRC (`328` rules), Netgen LVS unique, `10/10` local TT precheck, `42,419/42,419` drawn-GDS nets verified | `42,981` stdcells (`55.7%` util), `2.588 m` wire; Magic extraction notes `142` overlaps = `50` SRAM `VPWR` macro crossings (no raw Magic-clean claim); tile-only static DC IR sensitivity |
| **3-Corner digital SDF** | `33/33` TT13 GL CI rehearsal, `99/99` (`33×3 PVT`) vector + `99/99` per-bit SRAM SDF (+ 100 MHz overspeed negatives), `771/771` OD reset (`0` HIGH), `1,158/1,158` host reset, `792/792` quad-SPI, `25/25` flagship demos, `18/18` 50 MHz SWD/bridge/DSL | Delayed digital functional exercise only; extracted STA is authoritative for setup/hold (Icarus 14 merges multi-bit SRAM `A_DOUT` delays, cross-checked with per-bit SRAM SDF); **unfabricated silicon** |

## Quick start

**Prerequisites:** `Python 3.11+`, `make`, `iverilog` (Icarus Verilog ≥ 13, e.g. Tiny Tapeout `13.0-1` or `14`, for Step 3 delayed SDF `-ginterconnect`), `cocotb` + `pytest` (`pip install -r test/requirements.txt pytest`), and `node` (for `gate0_parity.py`). `git` is needed only for the `test_home_paths.py` repository hygiene check in Step 1 (`67/67` with `git`; `66/67` without it) — the judge replay CLI in Steps 2–3 runs directly from a release Source ZIP without `git`.

**1. Fast offline sanity (layout integrity, v0.4 contract, workflows, Studio parity, RTL suite):**
```bash
sha256sum --strict -c evidence/v04-release-layout.sha256
PYTHONPATH=tools python3 -m pytest -q test/model/test_v04_contract.py test/model/test_v04_workflows.py test/model/test_home_paths.py test/model/test_tt_bringup_kit.py test/model/test_eth_checked.py
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
make -C test COCOTB_RESULTS_FILE=top.xml && python3 test/check_results.py test/top.xml 33
```

**2. Replay any flagship demo on pinned RTL (works from a full clone, shallow clone, or release ZIP even without `git`):**
```bash
python3 docs/judge/replay.py --source . --demo pulse-teach --rtl --out /tmp/wl-pulse-rtl
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload-rtl
python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c-rtl
```

**3. Anonymous delayed SDF replay on the hash-checked `v0.4` gate netlist (requires Icarus Verilog ≥ 13, e.g. Tiny Tapeout `iverilog 13.0-1` or `14`, for `-ginterconnect`; no `gh auth` needed):**
```bash
python3 docs/judge/fetch_pdk_models.py --out /tmp/wl-pdk
python3 docs/judge/fetch_sdf.py --corner slow --out /tmp/wl-slow.sdf   # also typ, fast
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --release-artifact gds/ --pdk-root /tmp/wl-pdk \
  --sdf /tmp/wl-slow.sdf --corner slow --out /tmp/wl-pulse-slow
```

## Documentation map

- **[`docs/info.md`](docs/info.md)** — Tiny Tapeout project datasheet (pinout, SPI host port, external circuits).
- **[`docs/architecture.md`](docs/architecture.md)** — 3-core / 3-bank / FIFO / line-unit / host-SPI architecture and floorplan.
- **[`docs/isa.md`](docs/isa.md)** — Normative ISA `v0.4` specification, register map, reset/OD and host-port contracts.
- **[`docs/asm.md`](docs/asm.md)** & **[`docs/dsl.md`](docs/dsl.md)** — `.pasm` assembler and timing-typed `.wld` DSL (`wlcc`).
- **[`docs/demos.md`](docs/demos.md)** — Step-by-step reproduction guide for the three demonstrations and line-coder modes.
- **[`docs/verification.md`](docs/verification.md)** & **[`formal/README.md`](formal/README.md)** — Verification architecture and formal property matrix.
- **[`docs/physical-limits.md`](docs/physical-limits.md)** — Measured STA, slew/hold/SPI budgets, reset & LINE skew limits, IR/Magic audit, and `v0.4` vs `v0.3` ablation.
- **[`docs/ai-and-attribution.md`](docs/ai-and-attribution.md)** — AI-use disclosure, authorship, and third-party attributions.
