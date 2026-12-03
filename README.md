# Wirelingo

<p align="center">
  <img src="docs/figures/hero-overview.svg" alt="Wirelingo overview: 3-core programmable protocol emulator ASIC targeting Tiny Tapeout ttihp27a" width="100%"/>
</p>

Wirelingo (`protoemu` in the source) is an entry for the [Jane Street Protocol Emulator ASIC Competition](https://blog.janestreet.com/protocol-emulator-asic-competition/) targeting Tiny Tapeout `ttihp27a` (IHP SG13CMOS5L 130 nm, 8×4 tiles, `1.225 mm²`, ID `0x50453303`). No protocol is fixed in silicon. Three bit-banging cores—each with a private 256×32 instruction SRAM bank, joinable 8/16-word FIFOs, a 1..32-bit hardware CRC tap, and qualified timeout-bounded `WAIT` instructions—run protocols assembled offline ([docs/asm.md](docs/asm.md)) and loaded over 1-bit or quad SPI ([docs/isa.md](docs/isa.md)).

Wirelingo was built by one person with no prior chip-design background, directing AI coding agents (Claude and Codex) checked by an adversarial verifier agent that assumes claims are wrong and files pass/fail reports ([evidence/verifier/](evidence/verifier/README.md), [docs/methodology.md](docs/methodology.md)). Three local clean-tree hardens (`cand1`, `rel1`, `rel2`) reproduced the exact `ttihp27a` netlist (`38deb232…`) and date-zeroed GDS (`912e91f4…`) bit for bit, closing 50.0 MHz at all corners with zero timing waivers and passing 10/10 official Tiny Tapeout precheck rules.

> **Epistemic status — read first:** Wirelingo has not been fabricated. Every result below states its exact evidence level (*cycle model*, *RTL simulation*, *SymbiYosys formal*, *Hardcaml equivalence*, *Lean 4 proof*, *functional gate-level*, *slow-corner SDF gate-level*, or *RTL in FPGA fabric*). On the Kria KV260 FPGA board: the earlier 2-core v0.2 RTL ran real Linux USB host enumeration and a Linux network-stack test over an internal frame-at-a-time FPGA fabric bridge (no Ethernet cable, PHY/comparator, or PMOD signal); 3-core v0.3 KV260 runs cover internal fabric smoke tests and a `193.6 Mbit/s` 64-word QSPI write only. FPGA is not silicon.

---

## Try One Replay in a Minute

`docs/judge/replay.py` stages a snapshot of the pinned source and fixtures (authenticated via Git on full clones, or consistency-checked against the in-tree `docs/judge/source-manifest.json` on `--depth 1` shallow clones or GitHub ZIP archives) and runs at 48 MHz (`20.834 ns`; 50 MHz slow-corner closure is established separately by OpenSTA, the 83/83 extended functional GL suite, and the timed slow-corner SDF suites `flow/gl_sdf_test.sh` and `bench/speed_challenge/`).

```sh
pip install -r test/requirements.txt
# 1. Teach two unknown pulse sensors from holdout seed 879826646236892377 on pinned 3-core RTL (~20 s):
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 --rtl --out out-pulse-rtl

# 2. Or replay on a hash-checked ttihp27a submission directory + slow-corner SDF:
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --corner slow --out out-pulse-slow

# 3. Also available: --demo live-reload | --demo i2c-autonomous | --demo bmc8
#    Model unit tests & full 3-core SPI RTL testbench:
PYTHONPATH=tools python3 -m pytest test/model/test_line.py test/model/test_usb_fs.py
(cd test && make)
```

Hosted GitHub Actions `ttihp27a` artifact IDs are pending the first public `ttihp27a` CI run; supply a local `tt_submission` directory and `slow.sdf` until published.

---

## Five Post-Freeze Experiments on Frozen Silicon

All five experiments keep `src/` (`158eb9d`, 18 tracked files) unchanged.

### 1. Teach an Unknown Pulse Sensor by Example (`pulse-teach`)

Pick any 64-bit seed to generate two unseen pulse-coded sensors. Core 0 records raw pin edges with `la_capture`; `tools/pe/pulse_teach.py` infers the acceptance window and compiles standalone Core 1 firmware; host SPI goes idle. On 26 November 2026 (team-reported selection date, bound to the earlier 3-core release candidate), an AI reviewer agent picked holdout seed `879826646236892377` (above JavaScript's `2^53` integer ceiling); we reproduced that exact holdout on both frozen 3-core RTL and authenticated December `ttihp27a-rel1` slow-corner SDF (`nom_slow_1p08V_125C`, `38deb232…`). Wirelingo answered 8 of 8 valid requests (`0 ps` RTL / `280 ps` max reply-width error on `ttihp27a` slow SDF) and stayed LOW on 18 of 18 invalid requests (12 near-miss widths ±3 ticks, 2 other-sensor, 2 truncated, 2 extra-pulse). Receipts: [evidence/8x4-release-ttihp27a/pulse-teach-holdout/](evidence/8x4-release-ttihp27a/pulse-teach-holdout/slow-sdf/pulse_exchange.json) · [docs/pulse-teach.md](docs/pulse-teach.md) · [Offline OCaml/JS Studio](web/pulse-teach/index.html) · [Archived 2026-11-16 trace inspector](docs/pulse-teach/index.html).

<p align="center">
  <img src="docs/figures/pulse-teach-story.svg" alt="Pulse-teach post-freeze workflow: capture on Core 0, compile for Core 1, 8/8 valid replies and 18/18 silent rejections" width="100%"/>
</p>

<a id="two-demonstrations"></a>

### 2. Reprogram Core 2 Live While UART and I²C Keep Running (`live-reload`)

Because each core owns a private 256-word SRAM bank, the host halts and reprograms Core 2 over SPI without stalling Cores 0 or 1. In 48 MHz gate-level simulation, Core 2 hot-swaps from a UART receiver to a 77-word post-freeze SAE J2716 SENT receiver (`414.9 µs` write) and back to UART (`78.9 µs` write) while Core 0 streams 8N1 UART on `uo[0]` and Core 1 completes two I²C EEPROM reads on `uio[0:1]`. On `ttihp27a-rel1` (`38deb232…`) slow-corner SDF, max UART interval error is `280 ps` (`< 2.7%` of the `10,416 ps` half-clock limit) and `0 ps` SCL error (archived Nov 2026 `453d0af7…` inspector trace: `0 ps` functional / `80 ps` slow SDF; [docs/live-reload.md](docs/live-reload.md)).

<p align="center">
  <img src="docs/figures/live-reload.svg" alt="UART and I2C pin activity continuing uninterrupted during both live SPI writes to Core 2" width="100%"/>
</p>

### 3. Capture, Clone & Recover Under I²C Wire Faults (`i2c-autonomous`)

Core 0 captures an I²C EEPROM exchange; the host compiles a standalone target image for Core 1, which answers for the EEPROM at 400 kHz with host SPI idle ([docs/i2c-autonomous.md](docs/i2c-autonomous.md)). When an AI review agent caught `firmware/i2c_device.pasm` wedging on a mid-byte `STOP` or repeated `START`, rewriting `rxbits` in firmware saved 9 instructions and recovered 28 of 28 interrupted transfers byte for byte on both functional and slow-corner SDF gate-level netlists.

### 4. Unseen Framing Challenge (`BMC-8`) & 19-Protocol Candidate List

- **Fresh-context AI agent challenge (`BMC-8`):** We wrote a specification for a 250 kbit/s Bi-Phase Mark transponder (`T = 4.0 µs`, illegal `1.5T = 6.0 µs` H/L sync mark, 24-bit `[ADDR, DATA, CRC-8/SMBUS]` frame, autonomous `20.0 ± 2.0 µs` reply, zero host SPI) and launched a fresh-context AI agent (zero prior conversation history; team-reported `21 min 35 s` wall time) in the repository with `spec.md`, `docs/isa.md`, `docs/asm.md`, `tools/pe/`, and `test/`/`src/` available for self-testing, while `oracle.py` was kept separate. Role separation is team-attested (`spec.md` and `oracle.py` were committed 53 minutes after the implementation commit on the development branch; the six agent-authored files were not modified afterward). The agent wrote a 2-core, 141-word transponder (`93 + 48` words) using the v0.3 hardware CRC-8 tap, `TICKS`, virtual pins `V0..V7`, and `Flag F0`. Originally evaluated on 19 withheld cases (11/11 + 8/8) and extended on 2026-12-03 to 20 cases adding exact measured `50.0 µs` back-to-back REQ gap overlapping Core 1's active reply and `30.0 µs` post-glitch valid recovery—12/12 positive frames (including `±6%` sender jitter) and 8/8 fault frames strictly silent—the unchanged firmware passes the cycle model (`run_model.py`), 48 MHz frozen RTL, functional GL, and `ttihp27a-rel1` slow-corner SDF (`19.9855–20.0027 µs` turnaround, `0.0172%` max TX pulse error; [docs/cold-bmc8/README.md](docs/cold-bmc8/README.md)).

<p align="center">
  <img src="docs/figures/bmc8-cold-challenge.svg" alt="BMC-8 post-freeze framing challenge architecture and wire frame anatomy" width="100%"/>
</p>

<a id="tested-after-the-freeze"></a>

- **19-protocol candidate list:** After the 3-core RTL freeze, fresh AI agents attempted all 19 protocols on the published candidate list (two drawn by rule in [docs/blind-test.md](docs/blind-test.md), SENT in [docs/live-reload.md](docs/live-reload.md), and 16 in [docs/blind-test-2.md](docs/blind-test-2.md)). 11 fit in the full stated role and 8 are working bounded subsets with documented limits (for example, ATA PIO specifies 16 bidirectional data lines while the chip has 8; analog modems such as HART/PSI5 cover the digital baseband). Zero were dropped.
- **14 earlier protocols on frozen v0.2:** DMX512, LIN, NEC/RC-5 IR, I2S, Wiegand, DShot600, DALI, Modbus RTU, MIDI, quadrature encoder, HDMI-CEC, ISO 7816-3 T=0, and SMBus with PEC (21 programs, 16 RTL tests passing on 3-core RTL and GL). Their 25 documented ISA limits directly motivated ISA v0.3's five backward-compatible extensions ([docs/post-freeze-protocols.md](docs/post-freeze-protocols.md)).

### 5. Frozen-Silicon Digital Throughput Scaling (`100 Mbit/s → 1.000 Gbit/s` Burst)

Because `ttihp27a` closes 50.0 MHz across all corners, `bench/speed_challenge/` authenticates all 18 tracked `src/` files, the release netlist (`38deb232…`), date-normalized SDF corner, and all 5 IHP PDK Verilog models before every Gate 3 run ([bench/speed_challenge/LEADERBOARD.md](bench/speed_challenge/LEADERBOARD.md)). All 14 of 14 challengers pass Gate 3 on authenticated `ttihp27a-rel1` 50.0 MHz slow-corner SDF (`nom_slow_1p08V_125C`, digital simulation—not measured through real pads), accompanied by an unconfounded 100 MHz (`10.0 ns`) slow-SDF negative timing control (with host SCK held at 20 ns so SPI setup succeeds before the datapath fails):

- **Burst pin rates (`tx600`, `tx750_15bit`, `fd1000_20pin`):** `fd1000_20pin` drives all 20 protocol pins simultaneously for `48` clocks (`0.96 µs`) per round (`1,000.0 Mbit/s` active pin rate, `843.75 Mbit/s` framed, `743.75 Mbit/s` application payload; dual IEEE CRC-32; excluding host staging/drain—roughly `58 Mbit/s` averaged over a full ~926-clock round). `tx750_15bit` drives all 15 output pins (`750.0 Mbit/s` active pin rate, `656.25 Mbit/s` framed, `593.75 Mbit/s` application payload). Typical-corner `14.0 ns` (`71.43 MHz`) appendix (`nom_typ_1p20V_25C`): `1.071 Gbit/s` TX and `1.429 Gbit/s` aggregate burst.
- **Continuous 400 Mbit/s RX (`rx400_fletcher_match`):** 3-core 6-clock phase-interleaved loop on shared `uio[7:0]` (zero `SYNC_BYPASS`, zero host SPI), verified over a finite `4,620 B` stream (including 1518 B frames) with 96-bit HW Fletcher-32×3 error detection (9/9 single-bit-flip model tests; 1 corrupted frame in GL) and `180 ns` (`9`-clock) external-pin (`7`-clock core) cut-through match latency.
- **Host-coupled 200 Mbit/s MII-50 Ethernet (`mii50_tx_200m`, `mii50_rx_200m`):** Tested 8-frame RX batch (`3,428 B` at a 36-clock IFG—Core 1 pushes 1 length/frame via `push noblock` into an 8-entry FIFO drained post-batch—covering all `N%4` phases, all-zero payloads, and 4 valid-FCS frames containing `0xBEEF`/`0xA55A0001` words) using out-of-band `IRQ` pulse-width framing + Core 1 exact length (`200.0 Mbit/s` quad data-phase peak; `183.7 Mbit/s` measured elapsed host goodput; physical Tiny Tapeout reads are expected to require `SCK <= clk/2`, ~100 Mbit/s, under the unmeasured ~10 ns pad round-trip).

<p align="center">
  <img src="docs/figures/speed-challenge-1g.svg" alt="Frozen-silicon 100 Mbit/s to 1.000 Gbit/s speed ladder and 3-core 6-clock 400 Mbit/s RX pipeline on slow-corner SDF" width="100%"/>
</p>

---

## Architecture, Pinout, ISA v0.3 & Timing Primitives

<p align="center">
  <img src="docs/figures/architecture-8x4.svg" alt="Wirelingo 8x4 Three-Core System Microarchitecture" width="100%"/>
</p>

| Dimension | RP2040 PIO Engine | Wirelingo (8×4, 3-Core ISA v0.3) |
|---|---|---|
| Program space | 32 × 16-bit instructions shared across 4 SMs | 256 × 32-bit private SRAM per core (768 words total) |
| `WAIT` primitives | Single pin or IRQ level; no timeout | Level / rise / fall / edge / diff + 2nd-pin qualifier + 16-bit timeout |
| Registers & ALU | Two 32-bit counters (`X`, `Y`), 5-bit immediates | 4× 16-bit regs (`R0–R3`), 16-bit ALU, `CMPW`, `TICKS`, `CALL/RET`, table read |
| Protocol offload | Shift registers (`OSR`/`ISR`) | Shift regs + 1..32-bit hardware CRC tap + Core 0 Line Unit (NRZ/NRZI/Manch/CDR) |
| Where PIO wins | 133 MHz, 16-bit code density, on-chip DMA | 50 MHz, 32-bit instructions, external SPI/QSPI host |

Wirelingo is neither faster than PIO nor smaller in code bytes; what changes is how much of a protocol—framing, CRCs, arbitration, turnarounds, fault recovery—executes autonomously inside the engine ([docs/pio-comparison.md](docs/pio-comparison.md)).

<p align="center">
  <img src="docs/figures/isa-bitfields.svg" alt="Wirelingo ISA v0.3 32-bit Fixed-Width Instruction Encoding Matrix" width="100%"/>
</p>

<p align="center">
  <img src="docs/figures/pinout-ttihp27a.svg" alt="Tiny Tapeout 8x4 24-Pad Pinout and Dual-Mode QSPI Multiplexing" width="100%"/>
</p>

<p align="center">
  <img src="docs/figures/wait-timing-waveforms.svg" alt="Cycle-exact timing waveforms: qualified edge WAIT, timeout WAIT, and Quad-SPI snap/commit/cancel" width="100%"/>
</p>

---

## Silicon Floorplan & Post-PnR Signoff (`ttihp27a`, Zero Waivers)

Hardened on the official `ttihp27a` flow (`LibreLane 3.1.0.dev4`, IHP Open PDK `89d42ee6`, `tt-support-tools` `21568ef7`, preset `rt10-8x4-ttihp27a`, `TIMING_VIOLATION_CORNERS="*"`). Unlike the earlier `3.1.0.dev3` build (which closed 48 MHz at slow corner), the `ttihp27a` build closes 50.0 MHz across all three corners and clears a 2.5× tightened `0.25 ns` hold-uncertainty OpenSTA audit with zero violations.

<p align="center">
  <img src="docs/figures/die-floorplan-annotated.svg" alt="ttihp27a Routed Floorplan and Post-PnR Signoff Scoreboard" width="100%"/>
</p>

<p align="center">
  <img src="docs/8x4-layout-ttihp27a.png" alt="KLayout GDSII render of the routed 8x4 ttihp27a layout showing 3 bottom-edge SRAM macros" width="92%"/>
</p>

| Corner & Period | Non-Latch Setup Worst Slack | Hold Worst Slack (`0.10 ns` unc.) | Tightened Hold (`0.25 ns` unc.) | Setup / Hold Vio | DRC / LVS / Ant |
|---|---:|---:|---:|---:|---:|
| `nom_slow_1p08V_125C` @ 50.0 MHz (`20.000 ns`) | `+0.0687 ns` (`_52701_/D`) | `+0.7609 ns` | `+0.6109 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_slow_1p08V_125C` @ 48.0 MHz (`20.832 ns`) | `+0.9007 ns` (`_52701_/D`) | `+0.7609 ns` | `+0.6109 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_typ_1p20V_25C` @ 50.0 MHz (`20.000 ns`) | `+3.4809 ns` (`sck`) / `+6.31 ns` (`clk`) | `+0.4336 ns` | `+0.2836 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_fast_1p32V_m40C` @ 50.0 MHz (`20.000 ns`) | `+3.8998 ns` (`sck`) / `+6.20 ns` (`clk`) | `+0.2257 ns` | `+0.0757 ns` (`_52750_/D`) | `0 / 0` | `0 / 0 / 0` |

Physical summary: `1,724.16 × 710.64 µm` (`1.225 mm²`), `43,427` stdcells (`55.2%` stdcell util / `60.7%` incl. 3 SRAM macros), `3,882` sequential cells, `79` ICGs, `2.669 m` routed wirelength, `344,621` vias, `15.71 mW` total power (`34.1 µW` leakage), `0.417 mV` worst static IR drop, `0` max slew/cap/fanout violations, `LATE_CLOCK` delaying `64` output/OE registers across `21` branches (`flow/sram_clock_advance.tcl`). Earlier 6×4 (`fo6`) and 2-core 8×4 chronology: [docs/history.md](docs/history.md).

---

## What Runs on It (Geometry, Clock, Peer & Limits)

Every row separates 2-core v0.2 KV260 FPGA runs from 3-core v0.3 KV260 fabric smoke tests and 3-core gate-level / SDF simulations. Full inventory: [docs/status.md](docs/status.md#what-runs-on-it-and-how-far-each-is-proven).

| Protocol / Capability | Geometry | Clock | Peer / Simulator | Evidence & Limits |
|---|---|---|---|---|
| Pulse-teach (seed-driven learning) | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, `ttihp27a` slow SDF | Holdout `879826646236892377`: 8/8 valid (`280 ps` SDF), 18/18 silent ([docs/pulse-teach.md](docs/pulse-teach.md)) |
| Live Core-2 hot-swap (SENT ↔ UART) | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func & slow SDF | Core 0 UART + Core 1 I²C uninterrupted (`280 ps` UART / `0 ps` SCL on `ttihp27a` slow SDF; [docs/live-reload.md](docs/live-reload.md)) |
| I²C controller, target, sniffer & clone | 3-core 8×4 v0.3 | any | Model, RTL, GL func & slow SDF; v0.2 FPGA | 400 kHz autonomous clone + 28/28 mid-byte STOP/START reads recovered ([docs/i2c-autonomous.md](docs/i2c-autonomous.md)) |
| BMC-8 post-freeze transponder | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func & slow SDF | 141 words / 2 cores by fresh-context AI agent; 12/12 pos (`0.0172%` SDF, 50 µs IFG, 30 µs glitch recovery) + 8/8 silent ([docs/cold-bmc8/README.md](docs/cold-bmc8/README.md)) |
| 19-protocol candidate list | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func (SENT slow SDF) | 11 full-role + 8 bounded subset (0 dropped) ([docs/blind-test.md](docs/blind-test.md), [docs/blind-test-2.md](docs/blind-test-2.md)) |
| 14 earlier post-freeze protocols | v0.2 & 3-core v0.3 | 48/50 MHz | Model, RTL, sigrok, GL + typ SDF; v0.2 FPGA | 21 programs / 16 RTL tests pass on 3-core RTL & GL ([docs/post-freeze-protocols.md](docs/post-freeze-protocols.md)) |
| USB LS/FS device & autonomous enum | v0.2 FPGA · v0.3 SDF | 48 MHz exact | v0.2 KV260 vs real Linux USB host; v0.3 3-corner SDF | v0.2 FPGA: 32/32 attaches, 66,000 reads vs real Linux USB host. v0.3: 3-corner SDF pass (not yet re-run vs Linux) |
| 10BASE-T Ethernet (`eth10_*`, `eth10_48_*`) | v0.2 FPGA · v0.3 GL | 50 MHz (`48` fw) | v0.2 KV260 Linux fabric bridge; v0.3 RTL + GL | v0.2 FPGA: Linux ARP/ping/UDP over internal frame-at-a-time FPGA fabric bridge (no cable/PHY/PMOD). v0.3: 50 MHz STA + GL; RX comparator unbuilt |
| RMII 100 Mbit/s (`rmii_tx/rx/match`) | 3-core 8×4 v0.3 | 50 MHz | Model, RTL, `ttihp27a` slow SDF | 100 Mbit/s digital RX/TX + cut-through match on frozen silicon ([docs/rmii-study.md](docs/rmii-study.md)) |
| UART, SPI, CAN, JTAG, 1-Wire, PS/2, WS2812 | v0.2 FPGA · v0.3 RTL/GL | any | Model, RTL, sigrok, GL (UART/SPI), v0.2 FPGA | UART/SPI also GL; CAN omits error counters/bus-off |
| 3-core KV260 board bring-up | 3-core 8×4 v0.3 | 50 MHz | Kria KV260 FPGA fabric (internal) | Internal fabric smoke, 3-core CRC32, inter-core demos, `193.6 Mbit/s` 64-word QSPI write (no external interop; [docs/kv260-3core-bench.md](docs/kv260-3core-bench.md)) |

---

## Verification Stack & What the Audit Caught

<p align="center">
  <img src="docs/figures/verification-pyramid.svg" alt="Seven Independent Verification Layers Below an Explicit Unfabricated-Silicon Boundary" width="100%"/>
</p>

- **3-core RTL lockstep & mutation suite:** Random programs, pin stimulus, and host traffic run side by side on the Python cycle model and 3-core RTL. In `test/mutants.py`, 419 bugs are planted one at a time (84 in the RTL, 55 in firmware, the rest in the model, tools and scripts); for the prior `2c97c15` release, GitHub CI killed 367 of 367 at the shipping commit; 52 have been added since ([docs/verification-story.md](docs/verification-story.md)).
- **SymbiYosys formal proofs (18/18 PASS):** k-induction on FIFOs (depths 4 & 8 + `rxf_head2`), host port vs. pin-level reference (13/13 CDC & protocol mutants killed), core safety + host-FIFO reservation invariants (16/16 mutants killed), line unit (`1..32` bits), and clock-gating equivalence (`pe_cg_equiv`).
- **Hardcaml / OCaml second RTL (`ocaml/rtl/`):** Formally proved `EQUIVALENT` to `src/` at 10,763/10,763 compared points (3-core, 10/10 mutants) and 7,978/7,978 (2-core, 10/10 mutants), plus 272M+ cycles of model lockstep with 0 mismatches and 33/33 `self_check.sh` planted bugs caught. Because Hardcaml synthesis uses 395 more cells (+1.4% stdcell area), SystemVerilog `src/` remains the shipping tape-out source ([docs/hardcaml-port.md](docs/hardcaml-port.md)).
- **Official `ttihp27a` precheck & routed-netlist equivalence:** 10/10 official Tiny Tapeout `ttihp27a` precheck rules pass. `formal/equiv/equiv_check.sh --mutants` proves the routed `ttihp27a` netlist (`38deb232…`) formally `EQUIVALENT` to RTL (10,754/10,754 points proven, 0 unproven, `ABC &cec` equivalent, 59 cell types with 50 combinational models matched to Liberty, 9/9 planted netlist mutants caught).
- **Lean 4 proofs ([formal/lean/README.md](formal/lean/README.md)):** 118 theorems across 9 separate manual-specification modules (`0 sorry`, standard Lean foundations `{propext, Classical.choice, Quot.sound}`—not a Verilog-to-Lean RTL extraction). Includes a finite-deadline certificate checker (`DeadlineCert`) and `firmware/uart_tx.pasm` proof (`UartTx`) over a 4-deep FIFO model and logical TX pin across all 256 bytes and all legal fractional divider phases. Separately, Python differential simulation cross-checks `tools/pe/sim.py` across 539 frames (`207,657` clocks) in both the 4/4/4 model geometry and the shipping 3/3/8 geometry (`1,078` frames total), with 23/23 failing negative controls (including 1-tick delay mutants and dropped divider carry). Earlier finite checks (`541,184` transitions) and a pre-26-Nov `uart_rx` RTL witness are archived in [docs/lean-verification.md](docs/lean-verification.md).
- **Pre-push audit catches fixed before freeze/release:** Beyond the earlier verifier catches ([docs/verification-story.md](docs/verification-story.md#what-the-checks-caught)), two pre-push AI audits caught and forced fixes for: (1) an in-band `0xBEEF` payload collision in `mii50_rx_200m` (replaced with out-of-band `IRQ` pulse-width framing + 4 valid-FCS `0xBEEF` regression frames), (2) missing `50 µs` IFG and `30 µs` post-glitch adjacencies in `BMC-8` (added and verified 12/12 + 8/8 on `ttihp27a` slow SDF), (3) missing `ttihp27a` slow-SDF receipt for holdout seed `879826646236892377` (run and committed, updating error from the archived netlist's `80 ps` to `ttihp27a`'s measured `280 ps`), (4) two false-green failure paths in `web/pulse-teach/app.js`, and (5) shallow-clone/ZIP replay support and full Gate 3 netlist/SDF/PDK authentication.

---

## Limits

- **Not fabricated:** No pad capacitance, external comparator, or physical-silicon measurement exists.
- **KV260 FPGA scope:** Real Linux USB host enumeration ran on earlier 2-core v0.2 RTL; v0.2 Linux Ethernet ran over an internal frame-at-a-time FPGA fabric bridge (no cable/PHY/comparator); 3-core v0.3 KV260 runs cover internal fabric smoke tests and `193.6 Mbit/s` 64-word QSPI writes only.
- **External circuits:** 10BASE-T receive needs an external comparator circuit (designed, unbuilt); USB and 10BASE-T transmit need series resistors / magnetics ([docs/info.md](docs/info.md#external-hardware)).
- **Host-port pad timing:** Reads at `SCK = clk` need pads faster than Tiny Tapeout's ~10 ns round-trip estimate; reads at `SCK = clk/2` retain margin ([docs/isa.md §6.1](docs/isa.md#61-host-port-spi-1-bit-or-quad)).
- **Line unit & CAN:** Line unit serves Core 0 only with a fixed selectable menu; USB is device-only; CAN omits error counters/bus-off.
- **Icarus SDF:** Simulates net and cell delays (with `flow/sdf_prep.py` preserving all sequential/latch/CG/SRAM interconnects), not Verilog `TIMINGCHECK` setup/hold assertions (3,964 blocks dropped by Icarus; static setup/hold closure is established by OpenSTA + the `0.25 ns` hold audit).

---

## Technical Manual, Wall Poster & Reference Card

- **[Technical Reference Manual (PDF)](manual/wirelingo-manual.pdf)** — Wide-margin monograph covering architecture, `ttihp27a` physical signoff, ISA v0.3, host port, post-freeze proofs, speed scaling, and judge replay
- **[Wall Poster (A3 Landscape PDF)](manual/wirelingo-wall-poster-A3.pdf)** — 3-core microarchitecture, GDS render, signoff table, 24-pad pinout, and 32-bit ISA encoding matrix on one sheet
- **[Architectural Reference Card ("Green Card", 2-Page Duplex PDF)](manual/wirelingo-reference-card.pdf)** — Side A: pinout, GDS render & ISA matrix; Side B: MMIO register map, condition/WAIT/ALU tables, QSPI timing & protocol cookbook
- Vector diagrams in [`docs/figures/`](docs/figures/) are rendered by [`manual/gen_diagrams.py`](manual/gen_diagrams.py) from `tools/pe/isa.py`, [`manual/floorplan_data.json`](manual/floorplan_data.json) (extracted from the routed `ttihp27a` DEF by [`manual/extract_floorplan.py`](manual/extract_floorplan.py)), and `docs/sent-fast/live-reload-slow.json`.

Full documentation map: [docs/README.md](docs/README.md) · Historical 6×4 & 2-core chronology: [docs/history.md](docs/history.md) · Release evidence: [docs/release.md](docs/release.md).
