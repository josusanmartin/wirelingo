# `wlcc` Protocol DSL — Slow-Corner SDF Verification Receipts (`ttihp27a-rel1`)

End-to-end verification of all four high-level `.wld` protocols compiled by the OCaml timing-typed DSL compiler (`ocaml/bin/wlcc.exe`) strictly on top of the **frozen 3-core `ttihp27a-rel1` RTL & post-layout netlist** (`src/` unmodified).

## Netlist & Post-Layout Timing Identity

| Artifact | Value |
|---|---|
| Release | `ttihp27a-rel1` (3 cores, 3 × 256-word SRAM banks, 8-deep FIFOs) |
| Final netlist SHA-256 | `38deb232f35d7ca09745efc0ba0fa704923ee81f4925746bcc12c2ad0d9da71a` |
| Slow-corner SDF (`nom_slow_1p08V_125C`, date-zeroed SHA-256) | `efb02abe2c609896e96c30603a03e9e37886b0136b1032c7540647b266bb5b1c` |
| PDK Verilog models | Official release PDK `89d42ee6d2fd9b50b86a1aada6fee6673c3e6008` (all 5 SHA-256s pinned in `docs/judge/pdk-models.json` & `results.json`) |
| Simulation clock | `50.0 MHz` (`20.0 ns` period, `SDF_MTM=typ`, `TB_EXT_DELAY=4 ns`; note `info.yaml` sets `48 MHz` for USB-FS while `ttihp27a` closes 50 MHz STA across all corners) |
| Simulator | Icarus Verilog `14.0 (devel)` (`-gspecify -ginterconnect`) + `cocotb` |
| Annotation check | Clean (`$sdf_annotate` ran on all 4 cases; zero unexpected VPI/SDF errors outside standard OpenSTA empty-typ header lines 9 & 11; `sdf_delayed = true` asserted) |

## Verification Gate Summary

| Gate | Result | Notes |
|---|---|---|
| OCaml DSL tests (`dune test` in `ocaml/`) | **30 / 30 PASS** (`4` expect + `26` unit) | Lexer, parser, liveness regalloc, per-statement delay synthesis, nested `repeat`/long-delay/`if(txne)` tail regressions, `@budget` soundness (explicit & implicit `autopull`/`autopush`/`line` stalls, timed `wait` late-match upper bound, computed PC, state limit), exact rational 256-phase physical timing, aliased ALU lowering, unified `origin`/bank placement, nested-loop/`repeat 3000` cert termination, strict named-budget binding, `CERT`/`PHASE_CERT` mirrors, cycle-model witnesses, negative controls |
| Dual-assembler parity (`wl_asm.exe` vs `tools/pe/asm.py`) | **4 / 4 PASS** | Byte-for-byte identical canonical dumps on all 4 compiled `.pasm` outputs |
| Hand-written firmware word parity (`uart_tx`, `spi_master`) | **2 / 2 EXACT** | Bit-identical 32-bit machine words to `firmware/uart_tx.pasm` and `firmware/spi_master.pasm` |
| Lean 4 `protocol_cert_check` (`wlcc emit-cert --format lean`) | **6 / 6 ACCEPT (+ 4 / 4 NEG REJECT in `check_wlcc_cert.py`)** | Live Lean 4.28.0 `CERT`/`PHASE_CERT` verdicts on all 4 core-0 `.wld` examples (`uart_tx`, `spi_master`, `ws2812`, `dshot600`) plus the 2 SDF-bank-placed certificates (`spi_master` core 2, `dshot600` core 1), all re-checked by `formal/lean/check_wlcc_cert.py` in `verify.sh` |
| Cycle model (`tools/pe/sim.py`, 50 MHz) | **4 / 4 PASS** | `0.0 ns` quantized error on all 4 protocols |
| Frozen 3-core RTL (`src/*.sv` + `sram_model.v`, 50 MHz) | **4 / 4 PASS** | `0 ps` timing error (`clk_to_pin_ps = [0, 0]`, `sdf_delayed = false`) |
| Authenticated `ttihp27a-rel1` 50 MHz slow-corner SDF (official `89d42ee6` PDK) | **4 / 4 PASS** | All 4 assert `sdf_delayed = true`; max pulse error `140–280 ps`, `0 ps` period drift |

## Proof-Carrying `wlcc` -> Lean 4 `protocol_cert_check` Verdicts

Every shipped `.wld` protocol emits a self-contained affine ranking certificate via `wlcc emit-cert --format lean <example.wld> | formal/lean/.lake/build/bin/protocol_cert_check` (using the exact declared budget endpoints, with zero endpoint substitution):

| Protocol | Core | Command | Budget / Span | Divider | Nodes | Live Lean 4 Verdict | Receipt |
|---|---:|---|---|---|---:|---|---|
| `uart_tx` | 0 | `CERT` | `frame` (`start.enter -> stop.enter`) | `2 + 0/256` | 4 | `ACCEPT minTicks=72 maxTicks=72 minClk=144 maxClk=144` | [uart_tx.cert.json](uart_tx.cert.json) |
| `spi_master` | 0 | `PHASE_CERT` | `sck_lo` (`sck_low.done -> sck_high.enter`) | `2 + 0/256` | 2 | `ACCEPT minTicks=2 maxTicks=2 minClk=4 maxClk=4` | [spi_master.cert.json](spi_master.cert.json) |
| `spi_master` (SDF bank) | 2 | `PHASE_CERT` | `sck_lo` (`sck_low.done -> sck_high.enter`, entry 512) | `2 + 0/256` | 2 | `ACCEPT minTicks=2 maxTicks=2 minClk=4 maxClk=4` | [spi_master_core2.cert.json](spi_master_core2.cert.json) |
| `ws2812` | 0 | `PHASE_CERT` | `bit_loop_post_refill` (`bit_low.done -> bit_low.enter`) | `1 + 0/256` | 5 | `ACCEPT minTicks=62 maxTicks=62 minClk=62 maxClk=62` | [ws2812.cert.json](ws2812.cert.json) |
| `dshot600` | 0 | `PHASE_CERT` | `frame_total` (`frame_start.enter -> frame_start.enter`) | `1 + 0/256` | 25 | `ACCEPT minTicks=1844 maxTicks=1844 minClk=1844 maxClk=1844` | [dshot600.cert.json](dshot600.cert.json) |
| `dshot600` (SDF bank) | 1 | `PHASE_CERT` | `frame_total` (`frame_start.enter -> frame_start.enter`, entry 256) | `1 + 0/256` | 25 | `ACCEPT minTicks=1844 maxTicks=1844 minClk=1844 maxClk=1844` | [dshot600_core1.cert.json](dshot600_core1.cert.json) |

Tampered negative controls confirmed `REJECT` by `protocol_cert_check`:
- `uart_tx` tightened `claimedMaxClk` (`144 -> 143`): `REJECT Wirelingo.CertError.clockBoundTooTight`
- `spi_master` unsound `endEv.kind = complete` on `in pins, 1`: `REJECT Wirelingo.CertError.unsupportedInstruction 1`
- `ws2812` unsound `startEv.kind = attempt` on `out r0, 1` under `autopull`: `REJECT Wirelingo.CertError.blockingInstrInsideTx 0`
- `dshot600` 1-tick delay tamper on zero-branch word 23: `REJECT Wirelingo.CertError.tickBoundMismatch 18`
- `dshot600` unowned ESC pin (`ownerLo` reassigned to core 2): `REJECT Wirelingo.CertError.txPinNotOwned`

## Slow-Corner SDF Measurements (`50 MHz`, `nom_slow_1p08V_125C`)

| Protocol | Core | Words | Verified Traffic | Measured Slow-Corner Timing | Max Quantized Error | `clk -> pin` Delay | Status |
|---|---:|---:|---|---|---:|---:|---|
| `uart_tx` | 0 | `4 / 256` | 8 bytes (`WLCC!\x00\x55\xaa`), 0 framing errors | `320,000 ps/bit` nominal (`3.125 Mbaud`) | `280 ps` (`0.0875%`) | `5,298–5,578 ps` | **PASS** |
| `spi_master` | 2 | `2 / 256` | 6 full-duplex bytes, 48 SCK pulses (`6.25 MHz`) | `SCK_H = 79,860 ps`, `SCK_L = 80,140 ps` (nom `80,000 ps`) | `140 ps` (`0.1750%`) | `4,809–4,949 ps` | **PASS** |
| `ws2812` | 0 | `4 / 256` | 3 GRB LEDs (72 bits), `1,240,000 ps` exact period | `T0H = 399,720 ps`, `T1H = 799,720 ps`, `T0L = 840,280 ps`, `T1L = 440,280 ps` | `280 ps` (`0.0700%`) | `5,298–5,578 ps` | **PASS** |
| `dshot600` | 1 | `24 / 256` | 4 frames (3 unique + 1 empty-FIFO repeat), HW CRC4 | `T0H = 619,720 ps`, `T1H = 1,239,720 ps`, `bit = 1,660,000 ps`, `frame = 36,880,000 ps` | `280 ps` (`0.0452%`; `10.28 ns` vs spec) | `5,298–5,578 ps` | **PASS** |

Note on the measured `280 ps` (`uo_out[0]`) and `140 ps` (`uio_out[2]`) pulse-width deltas under the official `89d42ee6` PDK models: these equal the exact slow-corner (`1.08 V, 125 °C`) rise-vs-fall clock-to-pad delay asymmetry (`5,578 - 5,298 = 280 ps` on `uo_out[0]`; `4,949 - 4,809 = 140 ps` on `uio_out[2]`). Rising-edge-to-rising-edge bit periods (`1,240,000 ps` on WS2812, `1,660,000 ps` on DShot600) and frame period (`36,880,000 ps` on DShot600) show **0 ps** quantized drift.

## Files

- [results.json](results.json) — Machine-readable receipt combining compiler outputs, Lean certificate digests, dual-assembler parity, cycle-model, RTL, and slow-corner SDF measurements.
- [uart_tx.cert.json](uart_tx.cert.json) — Lean 4 `CERT` JSON emitted by `wlcc emit-cert ocaml/dsl/examples/uart_tx.wld` (`[72, 72]` ticks = `[144, 144]` clk, `ACCEPT`).
- [spi_master.cert.json](spi_master.cert.json) — Lean 4 `PHASE_CERT` JSON emitted by `wlcc emit-cert ocaml/dsl/examples/spi_master.wld` (core 0, `[2, 2]` ticks = `[4, 4]` clk, `ACCEPT`).
- [spi_master_core2.cert.json](spi_master_core2.cert.json) — Lean 4 `PHASE_CERT` JSON emitted by `wlcc emit-cert --core 2 ocaml/dsl/examples/spi_master.wld` (SDF harness core 2, entry 512, `[2, 2]` ticks = `[4, 4]` clk, `ACCEPT`).
- [ws2812.cert.json](ws2812.cert.json) — Lean 4 `PHASE_CERT` JSON emitted by `wlcc emit-cert ocaml/dsl/examples/ws2812.wld` (`bit_loop_post_refill`: `bit_low.done -> bit_low.enter`, `[62, 62]` ticks = `[62, 62]` clk, `ACCEPT`).
- [dshot600.cert.json](dshot600.cert.json) — Lean 4 `PHASE_CERT` JSON emitted by `wlcc emit-cert ocaml/dsl/examples/dshot600.wld` (core 0, `[1844, 1844]` ticks = `[1844, 1844]` clk, `ACCEPT`).
- [dshot600_core1.cert.json](dshot600_core1.cert.json) — Lean 4 `PHASE_CERT` JSON emitted by `wlcc emit-cert --core 1 ocaml/dsl/examples/dshot600.wld` (SDF harness core 1, entry 256, `[1844, 1844]` ticks = `[1844, 1844]` clk, `ACCEPT`).
