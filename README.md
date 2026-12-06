# Wirelingo

<p align="center">
  <img src="docs/figures/hero-overview.svg" alt="Wirelingo overview: 3-core programmable protocol emulator ASIC targeting Tiny Tapeout ttihp27a" width="100%"/>
</p>

<p align="center">
  <strong><a href="https://josusanmartin.com/wirelingo/">Explore the Chip in 3D (Live ttihp27a GDS Viewer)</a></strong> ·
  <strong><a href="https://josusanmartin.com/wirelingo/studio/">Wirelingo Studio (Live OCaml/JS Browser IDE &amp; .wld Compiler)</a></strong> ·
  <a href="https://josusanmartin.com/wirelingo/manual/wirelingo-manual.pdf">Technical Manual (PDF)</a> ·
  <a href="https://josusanmartin.com/wirelingo/manual/wirelingo-wall-poster-A3.pdf">A3 Wall Poster (PDF)</a> ·
  <a href="https://josusanmartin.com/wirelingo/manual/wirelingo-reference-card.pdf">ISA Reference Card (PDF)</a>
</p>

Wirelingo (`protoemu` in the source) is an entry for the [Jane Street Protocol Emulator ASIC Competition](https://blog.janestreet.com/protocol-emulator-asic-competition/) targeting the March 2027 Tiny Tapeout `ttihp27a` shuttle (IHP SG13CMOS5L 130 nm, 8×4 tiles, `1.225 mm²`, ID `0x50453303`). **No target workload protocol is fixed in silicon** (only the SPI/QSPI host control port and Core 0's selectable line-coding menu are fixed logic). Three bit-banging cores—each with a private 256×32 instruction SRAM bank, joinable 8/16-word FIFOs, a 1..32-bit hardware CRC tap, and qualified timeout-bounded `WAIT` instructions—run protocols compiled from our OCaml timing-typed DSL ([`wlcc`](docs/dsl.md)) or assembled offline ([docs/asm.md](docs/asm.md)) and loaded over 1-bit or quad SPI ([docs/isa.md](docs/isa.md)).

Wirelingo was built by one person with no prior chip-design background, directing AI coding agents (Claude and Codex) checked by adversarial verifier agents that assume claims are wrong and file pass/fail reports ([evidence/verifier/](evidence/verifier/README.md), [docs/methodology.md](docs/methodology.md)). Three local clean-tree hardens (`cand1`, `rel1`, `rel2`) **and** public GitHub Actions CI on the base release commit `5ae40e51` ([`gds` run `47189724107`](https://github.com/josusanmartin/wirelingo/actions/runs/47189724107)) all reproduced the exact `ttihp27a` netlist (`38deb232…`) and date-zeroed GDS (`912e91f4…`) bit for bit, closing 50.0 MHz across all corners with zero timing waivers and passing all 4 hosted workflows (`gds` 6/6 incl. `precheck`/`gl_test`/`viewer`, `test` 3/3 incl. `formal`/`mutants`, `release-smoke`, `docs`).

| Stack Layer | What It Delivers on Frozen `ttihp27a` RTL & Netlist (`src/` Untouched) | Evidence Level |
|---|---|---|
| **Layout & 3D GDS** | 3-core 8×4, `3×256×32` SRAM, **50.0 MHz** slow/typ/fast STA closure (`0` vio, `0.25 ns` hold audit), 10/10 precheck, 10,754/10,754 formal equiv, [Live 3D Viewer](https://josusanmartin.com/wirelingo/) | Hosted CI (`47189724107` on `5ae40e51`), OpenSTA, Formal, GL/SDF |
| **Browser Studio & `.vcd`** | Zero-CDN OCaml→JS Studio ([Live](https://josusanmartin.com/wirelingo/studio/) · offline [web/studio/index.html](web/studio/index.html)): live `.pasm` **and** `.wld` (`wlcc`) IDE, 8 presets, zoomable 3-core oscilloscope, IEEE 1364 `.vcd` export, validated MicroPython loader export, Draw-Your-Own-Protocol `Pulse-Teach` lab | `js_of_ocaml` Gate 0 (`0` mismatches: 13 assembled + 80 diagnostics), Chromium (`file://` + HTTP) |
| **OCaml Protocol DSL (`wlcc`)** | Timing-typed `.wld` compiler ([docs/dsl.md](docs/dsl.md)): per-statement `[delay]` synthesis, 4-reg allocator, sound `@budget` verifier (rejecting unbounded waits, explicit/implicit FIFO/LINE stalls, state-cap exhaustion, exact rational physical budgets), Lean 4 `CERT`/`PHASE_CERT` emission for all 4 shipped examples | `30/30` DSL inline tests (`dune runtest`), dual-asm parity, **6/6 Lean 4 `ACCEPT`**, **50 MHz slow SDF** (official `89d42ee6` PDK, `140–280 ps`) |
| **Lean 4 Proofs & Pareto** | **152/152** public audited theorems (+ 39 private helper lemmas) across 11 modules (`0 sorry`, standard axioms only): reply-phase proofs for **62 live-synthesized `pulse_teach` images**, **6 shipped protocols**, **6 `wlcc` certs** (4 base + 2 SDF-bank placed), and **20 receipt-calibrated 8×4 Pareto-frontier theorems** ([docs/pareto-frontier.md](docs/pareto-frontier.md)) | Lean 4.28.0 kernel (`verify.sh`), **60/60** negative controls rejected |
| **Post-Freeze Demos** | **7 flagship slow-SDF demos** (`48 MHz`: Pulse-Teach, Live-Reload, I²C clone, BMC-8; `50 MHz`: 1 Gbit/s speed ladder, **Autonomous 3-Core Firewall Bridge**, **ADIv5.2 SWD Debug Probe**) + 19-protocol list + 14 earlier protocols | Model, RTL, Functional GL, **48/50 MHz slow-corner SDF** (official `89d42ee6` PDK) |
| **Hardcaml Twin & Day-1 Kit** | Full 3-core Hardcaml RTL formally proved `EQUIVALENT` (10,763/10,763 pts at `2c97c15`, re-verified on today's `src/`) + refreshed `ttihp27a` parity; single-file RP2040/RP2350 bring-up & complementary 24,576-bit + bidirectional cross-bank SRAM BIST kit ([tools/micropython/tt_bringup_kit.py](tools/micropython/tt_bringup_kit.py)) | Formal, OCaml parity (`2M` cycles), 6/6 Hardcaml cocotb, 24/24 BIST pytest + MicroPython 1.22.1 |

> **Epistemic status — read first:** Wirelingo has not been fabricated. Every result below states its exact evidence level (*cycle model*, *RTL simulation*, *SymbiYosys formal*, *Hardcaml equivalence*, *Lean 4 proof*, *functional gate-level*, *slow-corner SDF gate-level*, or *RTL in FPGA fabric*). On the Kria KV260 FPGA board: the earlier 2-core v0.2 RTL ran real Linux USB host enumeration (32/32 attaches and 66,000 reads in the verified run; 5/116 historical attaches saw configuration timeouts, [fpga/kv260/README.md](fpga/kv260/README.md)) and a Linux network-stack test over an internal frame-at-a-time FPGA fabric bridge (no Ethernet cable, PHY/comparator, or PMOD signal); 3-core v0.3 KV260 runs cover internal fabric smoke tests and a `193.6 Mbit/s` 64-word QSPI write only. FPGA is not silicon.

---

## Try Wirelingo in 60 Seconds

### Option A — Zero-Install Browser Studio (Live Hosted or Offline `file://`)

Launch **[Wirelingo Studio live in your browser](https://josusanmartin.com/wirelingo/studio/)** — or open [`web/studio/index.html`](web/studio/index.html) offline directly via `file://` (zero CDNs, zero external fonts, zero `fetch()` calls — runs compiled OCaml `Wirelingo_dsl` (`wlcc`) + `Wirelingo_asm` + `Wirelingo_sim.Chip` + `Wirelingo_pulse` via `js_of_ocaml`, 340 KB, Gate 0 verified with 0 mismatches across 93 `firmware/*.pasm` files [13 assembled + 80 exact diagnostics; `swd_probe.pasm` verified separately]):

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/"><img src="web/studio/preview-wld.png" alt="Wirelingo Studio in live .wld OCaml DSL mode: compile-time @budget badges, OCaml certificate precheck, exact picosecond .vcd export, and 3-core oscilloscope" width="100%"/></a>
</p>

- **Tab 1 — Live `.pasm` & `.wld` OCaml DSL IDE + 3-Core Logic Analyzer:** Toggle between raw **`.pasm` Assembly** (8 working firmware presets) and high-level **`.wld` OCaml DSL (`wlcc`)** (all 4 shipped `.wld` protocols with instant compile-time `@budget` verdicts, relocated per-core machine words, and OCaml `checkCert`/`checkPhaseCert` certificate precheck; offline Lean 4 verifies the committed `.cert.json` files). Zoom/pan the oscilloscope (`uo`, `uio` incl. High-Z, `ui`, `V0..V7`, flags, per-core PCs), click any clock cycle to highlight the executing source line across Cores 0–2, download a full-resolution (`1 ps` timescale) IEEE 1364 **`.vcd`** file for GTKWave/Surfer, or export a validated **MicroPython loader** matching the exact Studio configuration.
- **Tab 2 — `Pulse-Teach` Lab (4 modes):** Sketch any custom pulse protocol with draggable waveform edges, run any 64-bit decimal/hex seed (including holdout `879826646236892377`), test explicit custom in/out-of-tolerance probes (`tol = 0` supported), or decode raw 32-bit `la_capture` `.hex` FIFO dumps (incl. archived `pulse-a.hex` / `pulse-b.hex`). Inspect synthesized Core 1 `.pasm` & Bank 1 SRAM words, raw FIFO hex records, interval tolerance tables, and click **"Open in IDE →"**.
- **Tab 3 — Recorded `ttihp27a-rel1` Post-PnR Signoff & Slow-Corner SDF Receipts:** Includes interactive SVG viewers for the archived post-layout SDF recordings (`pulse-teach`, `live-reload`, `i2c-autonomous` EEPROM + 28/28 recovery) plus all 14 leaderboard entries, strictly separated from live ideal-clock JS simulation, and **[Open 3D GDS viewer ↗](https://josusanmartin.com/wirelingo/)**.

<details>
<summary>More Studio Screenshots: 3-Core Concurrent Mix IDE &amp; Draw-Your-Own-Protocol Lab</summary>
<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/"><img src="web/studio/preview-ide.png" alt="Wirelingo Studio 3-Core Concurrent Mix: live .pasm IDE, 3-core oscilloscope, and Cycle Inspector" width="100%"/></a>
</p>
<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/"><img src="web/studio/preview-pulse.png" alt="Wirelingo Studio Tab 2: Interactive Draw-Your-Own-Protocol Pulse-Teach Lab with draggable pulse edges and live adversarial verification" width="100%"/></a>
</p>
</details>

### Option B — One-Command Judge Replay (RTL or Hosted Slow-Corner SDF)

`docs/judge/replay.py` stages a hash-verified snapshot of the pinned source and fixtures (authenticated via Git on full clones, or consistency-checked against `docs/judge/source-manifest.json` on `--depth 1` shallow clones or GitHub ZIP archives). Public `ttihp27a` CI run [`47189724107`](https://github.com/josusanmartin/wirelingo/actions/runs/47189724107) (`tt_submission` `15788702750`, `GDS_logs` `15788942268`) is wired into [`docs/judge/sdf-public.json`](docs/judge/sdf-public.json) so `fetch_sdf.py` downloads only `~3.1 MB` via HTTP byte-range reads out of `550.7 MB`.

```sh
pip install -r test/requirements.txt

# 1. Teach two unknown pulse sensors from holdout seed 879826646236892377 on pinned 3-core RTL (~20–50 s):
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 --rtl --out out-pulse-rtl

# 2. Download the hosted tt_submission + official 89d42ee6 PDK models + slow-corner SDF and replay:
gh run download 47189724107 -R josusanmartin/wirelingo -n tt_submission -D wirelingo-submission
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/fetch_sdf.py --out slow.sdf          # signed-in gh CLI (or --archive GDS_logs.zip)
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --corner slow --out out-pulse-slow

# 3. Also available: --demo live-reload | --demo i2c-autonomous | --demo bmc8
#    Full Lean 4 formal verification suite (152 public theorems, 11 modules, 60 negative controls):
bash formal/lean/verify.sh
```

---

## Compiler, Formal Proofs & Mechanized 8×4 Pareto Frontier

### 1. Timing-Typed Protocol DSL Compiler in OCaml ([docs/dsl.md](docs/dsl.md))

Rather than forcing protocol authors to count `[delay]` slots and allocate `r0..r3` by hand, **`wlcc`** (`ocaml/dsl/`, `ocaml/bin/wlcc.ml`) compiles high-level timing-typed `.wld` protocol specs directly to tight `.pasm` (≤ 256 words), statically checks `@budget` paths (rejecting unbounded waits, blocking FIFO ops, computed jumps, state-cap exhaustion, out-of-bank `origin` placements, conflicting `crc_init` configs, and fractional-divider phase violations), and emits Lean 4 `CERT` / `PHASE_CERT` certificates (`wlcc emit-cert --format lean`):

```text
protocol uart_tx {
    clk 50 MHz; clkdiv 2; bit 8 cycles; side_set 1 opt; shift_out right;
    pin tx = uo0; out_pins tx 1; side_pins tx;
}
loop {
    @point stop;  pull block side 1 for 8 cycles;
    @point start; drive tx = 0 for 8 cycles;
    repeat 8 { @point bit; shift_out 1 for 8 cycles; }
}
@budget frame: start.enter -> stop.enter == 72 cycles;
```

All four shipped `.wld` examples pass **`30/30` DSL inline tests** (`4` expect + `26` unit tests, plus `wirelingo_wave_test` and `line_cyclesim` in `dune runtest`), dual-assembler parity (`wl_asm.exe` == `tools/pe/asm.py`), **live Lean 4.28.0 `protocol_cert_check` (`6/6 ACCEPT` — all 4 base Core 0 certs plus SDF-placed Core 2 `spi_master` and Core 1 `dshot600`, `4/4` tampered negative controls `REJECT`)**, cycle model, frozen 3-core RTL, and **authenticated 50 MHz slow-corner SDF using the 5 official `89d42ee6` release PDK models** ([evidence/8x4-release-ttihp27a/dsl-sdf/](evidence/8x4-release-ttihp27a/dsl-sdf/README.md)):

| Compiled `.wld` Protocol | Core | Words | Lean 4 `protocol_cert_check` Verdict | Verified Slow-Corner SDF (Official `89d42ee6` PDK, 50 MHz) | Max Quantized Error |
|---|---:|---:|---|---|---:|
| [`uart_tx.wld`](ocaml/dsl/examples/uart_tx.wld) | 0 | `4 / 256` | `CERT` (`frame`): `ACCEPT [72, 72]t = [144, 144]clk` | 8 B (`3.125 Mbaud`, bit-identical to `firmware/uart_tx.pasm`) | `280 ps` (`0.0875%`) |
| [`spi_master.wld`](ocaml/dsl/examples/spi_master.wld) | 2 | `2 / 256` | `PHASE_CERT` (`sck_lo`, Core 0 & Core 2): `ACCEPT [2, 2]t = [4, 4]clk` | 6 B full-duplex, 48 SCK (`6.25 MHz`, bit-identical to `spi_master.pasm`) | `140 ps` (`0.1750%`) |
| [`ws2812.wld`](ocaml/dsl/examples/ws2812.wld) | 0 | `4 / 256` | `PHASE_CERT` (`bit_loop_post_refill`): `ACCEPT [62, 62]t = [62, 62]clk` | 3 GRB LEDs (72 bits), `1,240 ns` intra-word period (refill gap outside cert) | `280 ps` (`0 ps` period drift) |
| [`dshot600.wld`](ocaml/dsl/examples/dshot600.wld) | 1 | `24 / 256` | `PHASE_CERT` (`frame_total`, Core 0 & Core 1): `ACCEPT [1844, 1844]t = [1844, 1844]clk` | 4 frames w/ HW CRC-4 (`1,660 ns` bit, `36.88 µs` frame) | `280 ps` (`0 ps` bit/frame drift) |

### 2. Lean 4 Reply-Phase, Multi-Protocol & `wlcc` Certificate Proofs ([formal/lean/README.md](formal/lean/README.md))

- **152/152 public audited theorems (+ 39 private helper lemmas) across 11 Lean 4.28.0 modules** (`-DwarningAsError=true`, `0 sorry`, standard Lean foundations `{propext, Classical.choice, Quot.sound}` only — timing-accurate manual ISA specification, not Verilog-to-Lean RTL extraction).
- **Lean-Checked Reply Phase of Synthesized `Pulse-Teach` Images (`Wirelingo.pulse_reply_cert_sound`):** For **62 live-synthesized `pulse_teach` Core 1 binaries** (default `20261126`, holdout `879826646236892377`, 25 diverse 64-bit seeds, and 8 extreme edge/max-divider cases up to `[4,294,901,504 .. 4,294,901,505]` clocks), `protocol_cert_check` verifies raw 32-bit assembled words (rejecting non-canonical `≥ 2³²` words) and proves—**once execution reaches reply entry under an idle/non-interfering host**—guaranteed termination, exact per-segment and total clock bounds across all 256 fractional divider phases, and glitch-free, pin-exact, polarity-exact `observedTxPin = level_k` on every project clock. *(Request recognition, acceptance tolerance, turnaround, and silent rejection of invalid inputs are outside Lean and covered by cycle-model, RTL, and slow-corner SDF receipts.)*
- **Six Shipped Protocols + All Six Committed `wlcc` Certs:** `uart_tx.pasm`, `dshot600.pasm`, `i2s_tx.pasm`, `ws2812.pasm`, `spi_master.pasm`, and `spi_master_fast.pasm` (`19` phase certs), plus `check_wlcc_cert.py` verifying all 6 committed `wlcc` `.cert.json` files (4 Core 0 base + SDF-placed Core 2 `spi_master` & Core 1 `dshot600`) inside `verify.sh`, with **60/60 automated negative controls rejected**.

### 3. Mechanized 8×4 `ttihp27a` Pareto-Frontier Proof ([docs/pareto-frontier.md](docs/pareto-frontier.md))

Could we push Wirelingo to 120 MHz, add a 4th core/SRAM, or add hardware features with zero tradeoff? [`Wirelingo/Pareto.lean`](formal/lean/Wirelingo/Pareto.lean) formalizes the measured 8×4 `ttihp27a` layout (`1,724.16 × 710.64 µm`, bare `RM_IHPSG13_1P_256x32` `416.64 µm` / halo-inclusive `420.64 µm` macro width, and measured `19.9313 ns` slow-corner critical path matching both `+0.0687 ns` @ 50 MHz and `+0.9007 ns` @ 48 MHz to 0.1 ps) together with chosen routability thresholds (`≥ 100 µm` bottom channel, `≤ 65.0%` Metal3 total-utilization ceiling) and proves **20 audited Lean 4 theorems**:

- **`cores_le_three` & `cores_le_three_from_area_alone`:** While 4 bare `256×32` SRAM macros geometrically fit in `1,718.40 µm`, they collapse the bottom-edge routing channel from `465.12 µm` measured inter-macro gap sum (`465.60 µm` model spare row width, ~`232 µm`/gap) to `48.96 µm` (`16.32 µm`/gap, matching P&R failure) and exceed the `≤ 65%` Metal3 utilization ceiling on area alone (`72.7–77.6%`), forcing `cores ≤ 3` and `sramBanks ≤ 3`.
- **`ttihp27a_strictly_dominates_prior_builds`:** `(3 cores, 3 banks, 50 MHz, 1-cycle)` strictly Pareto-dominates all four prior hardened Wirelingo builds (`fo6` 6×4 2-core, `apbase` 8×4 2-core 48 MHz, `fallback-8x4` 8×4 2-core 50 MHz, and archived Nov 2026 `2c97c15` 8×4 3-core 48 MHz — spanning three distinct `(cores, banks, MHz)` tuples).
- **`ttihp27a_pareto_undominated` & `ttihp27a_pareto_undominated_uncapped`:** Within our explicit 8×4 feasibility model—**even without relying on Tiny Tapeout's unmeasured `~66 MHz` pad estimate**—no feasible point strictly dominates `wirelingo_ttihp27a`. Moving above 50 MHz (e.g., 120 MHz) breaks single-cycle slow-corner closure (`single_cycle_freq_le_50`) and forces pipelining (a strict tradeoff, not dominance), while `50 MHz` already covers both `48 MHz` USB-FS/LS and `50 MHz` 10BASE-T/RMII (`clock_covers_usb48_and_eth50`).
- **Explicit scope (no overclaiming):** These 20 theorems are exact mathematical consequences of the explicitly parameterized `Feasible8x4` / `Feasible8x4Uncapped` model calibrated to Wirelingo's measured `ttihp27a-rel1` receipts—not a universal claim over arbitrary non-Wirelingo ASICs, alternative SRAM macros, or unfabricated silicon. Out-of-model v0.4 microarchitectural tradeoffs surfaced by [docs/blind-test-2.md](docs/blind-test-2.md) (sticky edge latches, direct core-to-core FIFO link, firmware-writable `CRCCTRL`) are catalogued explicitly in [docs/pareto-frontier.md](docs/pareto-frontier.md).

---

## Seven Post-Freeze Experiments on Frozen RTL & Netlist

All seven experiments keep `src/` (`854166a2…`, 18 tracked files) completely unchanged.

### 1. Teach an Unknown Pulse Sensor by Example (`pulse-teach`, 48 MHz)

Pick any 64-bit seed to generate two unseen pulse-coded sensors. Core 0 records raw pin edges with `la_capture`; `tools/pe/pulse_teach.py` infers the acceptance window and compiles standalone Core 1 firmware (whose reply-emission phase is Lean-4-checked via `check_pulse_teach.py`); host SPI goes idle. On holdout seed `879826646236892377` (above JavaScript's `2^53` integer ceiling, team-reported 26 Nov 2026 reviewer selection, reproduced on frozen RTL and authenticated December `ttihp27a-rel1` slow-corner SDF `38deb232…`), Wirelingo answered **8 of 8 valid requests** (`0 ps` RTL / `280 ps` max reply-width error on `ttihp27a` slow SDF) and stayed LOW on **18 of 18 invalid requests** (12 near-miss widths ±3 ticks, 2 other-sensor, 2 truncated, 2 extra-pulse). Receipts: [evidence/8x4-release-ttihp27a/pulse-teach-holdout/](evidence/8x4-release-ttihp27a/pulse-teach-holdout/slow-sdf/pulse_exchange.json) · [docs/pulse-teach.md](docs/pulse-teach.md) · [Browser Studio (Pulse-Teach Lab)](https://josusanmartin.com/wirelingo/studio/#pulse) · [Recorded SDF Traces](https://josusanmartin.com/wirelingo/studio/#recorded).

<p align="center">
  <img src="docs/figures/pulse-teach-story.svg" alt="Pulse-teach post-freeze workflow: capture on Core 0, compile for Core 1, 8/8 valid replies and 18/18 silent rejections" width="100%"/>
</p>

<a id="two-demonstrations"></a>

### 2. Reprogram Core 2 Live While UART and I²C Keep Running (`live-reload`, 48 MHz)

Because each core owns a private 256-word SRAM bank, the host halts and reprograms Core 2 over SPI without stalling Cores 0 or 1. In 48 MHz gate-level simulation, Core 2 hot-swaps from a UART receiver to a 77-word post-freeze SAE J2716 SENT receiver (`414.9 µs` write) and back to UART (`78.9 µs` write) while Core 0 streams 8N1 UART on `uo[0]` and Core 1 completes two I²C EEPROM reads on `uio[0:1]`. On `ttihp27a-rel1` (`38deb232…`) slow-corner SDF, max UART interval error is `280 ps` (`< 2.7%` of the `10,416 ps` half-clock limit) and `0 ps` SCL error ([docs/live-reload.md](docs/live-reload.md)).

<p align="center">
  <img src="docs/figures/live-reload.svg" alt="UART and I2C pin activity continuing uninterrupted during both live SPI writes to Core 2" width="100%"/>
</p>

### 3. Capture, Clone & Recover Under I²C Wire Faults (`i2c-autonomous`, 48 MHz)

Core 0 captures an I²C EEPROM exchange; the host compiles a standalone target image for Core 1, which answers for the EEPROM at 400 kHz with host SPI idle ([docs/i2c-autonomous.md](docs/i2c-autonomous.md)). When an AI review agent caught `firmware/i2c_device.pasm` wedging on a mid-byte `STOP` or repeated `START`, rewriting `rxbits` in firmware saved 9 instructions and recovered **28 of 28** interrupted transfers byte for byte on both functional and slow-corner SDF gate-level netlists.

### 4. Unseen Framing Challenge (`BMC-8`, 48 MHz) & 19-Protocol Candidate List

- **Fresh-context AI agent challenge (`BMC-8`):** We specified a 250 kbit/s Bi-Phase Mark transponder (`T = 4.0 µs`, illegal `1.5T = 6.0 µs` H/L sync mark, 24-bit `[ADDR, DATA, CRC-8/SMBUS]` frame, autonomous `20.0 ± 2.0 µs` reply, zero host SPI) and launched a fresh-context AI agent (zero prior history; team-reported `21 min 35 s` wall time; role separation team-attested). The agent wrote a 2-core, 141-word transponder (`93 + 48` words) using the v0.3 hardware CRC-8 tap, `TICKS`, virtual pins `V0..V7`, and `Flag F0`. Originally evaluated on 19 withheld cases and extended to 20 cases (adding exact measured `50.0 µs` back-to-back REQ gap overlapping Core 1's active reply and `30.0 µs` post-glitch valid recovery), it passes **12/12 positive frames** (`±6%` jitter) and **8/8 fault frames strictly silent** on model, RTL, functional GL, and **`ttihp27a-rel1` slow-corner SDF** (`19.9855–20.0027 µs` turnaround, `0.0172%` max TX pulse error; [docs/cold-bmc8/README.md](docs/cold-bmc8/README.md)).

<p align="center">
  <img src="docs/figures/bmc8-cold-challenge.svg" alt="BMC-8 post-freeze framing challenge architecture and wire frame anatomy" width="100%"/>
</p>

<a id="tested-after-the-freeze"></a>

- **19-protocol candidate list & 14 earlier v0.2 protocols:** Fresh AI agents attempted all 19 protocols on the published candidate list (**11 full-role + 8 working bounded subsets, 0 dropped**; [docs/blind-test.md](docs/blind-test.md), [docs/blind-test-2.md](docs/blind-test-2.md)), following 14 earlier frozen-v0.2 protocols (21 programs, 16 RTL/GL tests; [docs/post-freeze-protocols.md](docs/post-freeze-protocols.md)). (`tools/pe/run.py` and `tools/pe/export.py` now also support `--crc-ctrl` / `--crc-poly` / `--crc-poly-hi` / `--crc-init`, closing the CLI gap noted in `blind-test-2.md`; 33 unit tests in `test/model/test_pe_crcctrl.py`.)

### 5. Frozen-RTL Digital Throughput Scaling (`100 Mbit/s → 1.000 Gbit/s` Burst, 50 MHz)

`bench/speed_challenge/` authenticates all 18 tracked `src/` files, the release netlist (`38deb232…`), date-normalized SDF corner, and all 5 IHP PDK models before every Gate 3 run ([bench/speed_challenge/LEADERBOARD.md](bench/speed_challenge/LEADERBOARD.md)). **14 of 14 challengers pass Gate 3 on authenticated `ttihp27a-rel1` 50.0 MHz slow-corner SDF** (digital simulation—not measured through real pads), accompanied by an unconfounded 100 MHz (`10.0 ns`) slow-SDF negative timing control:

- **Burst pin rates (`tx600`, `tx750_15bit`, `fd1000_20pin`):** `fd1000_20pin` drives all 20 protocol pins for `48` clocks (`0.96 µs`) per round (**`1,000.0 Mbit/s` active pin rate**, `843.75 Mbit/s` framed, `743.75 Mbit/s` payload, dual IEEE CRC-32; excluding host staging/drain—~`58 Mbit/s` averaged over a full ~926-clock round). Typical-corner `14.0 ns` (`71.43 MHz`) appendix: `1.071 Gbit/s` TX / `1.429 Gbit/s` aggregate burst.
- **Continuous 400 Mbit/s RX (`rx400_fletcher_match`):** 3-core 6-clock phase-interleaved loop on shared `uio[7:0]` (zero `SYNC_BYPASS`, zero host SPI), verified over `4,620 B` (incl. 1518 B frames) with 96-bit HW Fletcher-32×3 error detection and `180 ns` (`9`-clock) external-pin cut-through match latency.
- **Host-coupled 200 Mbit/s MII-50 Ethernet (`mii50_tx_200m`, `mii50_rx_200m`):** 8-frame RX batch (`3,428 B`, 36-clock IFG, out-of-band `IRQ` pulse-width framing + 4 valid-FCS `0xBEEF` payload regression frames; `200.0 Mbit/s` quad peak / `183.7 Mbit/s` elapsed goodput; physical TT reads expected to require `SCK <= clk/2`, ~100 Mbit/s, under ~10 ns pad RTT).

<p align="center">
  <img src="docs/figures/speed-challenge-1g.svg" alt="Frozen-RTL 100 Mbit/s to 1.000 Gbit/s speed ladder and 3-core 6-clock 400 Mbit/s RX pipeline on slow-corner SDF" width="100%"/>
</p>

### 6. Autonomous 3-Core CRC-Validated Protocol Firewall & Translator (`autonomous-bridge`, 50 MHz)

All 3 cores collaborate autonomously across virtual pins `V0..V7` and cross-core flags `F0/F1` with **strictly zero host SPI activity across the `901.01 µs` forwarding window** (followed by 6 explicit diagnostic reads after the watcher closes; `108 / 768` total instruction words; [docs/autonomous-bridge/README.md](docs/autonomous-bridge/README.md)):
- **Core 0 (`56w`):** 1 Mbps framed 8N1 UART ingress + hardware CRC-8/SMBUS verifier (silently drops bad-CRC/bad-stop/truncated frames, pulses `CRC_ERR`; nominal `±1%` baud passes `8/8`, `+2%` fast fails; `3.60 µs` post-stop idle timeout).
- **Core 1 (`29w`):** Hardware allowlist policy firewall (`0x10 <= ADDR <= 0x1F`) + address translator (`0x80 | (ADDR & 0x0F)`, pulses `FW_DROP` on blocked addresses).
- **Core 2 (`23w`):** Autonomous `2.500 MHz` SPI Mode 0 master egress with live hardware CRC-8/SMBUS framing (SCK period asserted `400 ± 5 ns`).
- **4-Layer Receipts (17-frame adversarial suite incl. malformed low stop-bit & zero-gap allowed→rejected boundary):** **8/8 allowed frames forwarded, 9/9 dropped with 0 stray SPI edges** on model, 50 MHz RTL, functional GL, and **authenticated `ttihp27a-rel1` 50 MHz slow-corner SDF (official `89d42ee6` PDK)**: CRC-validated end-of-packet forwarding latency **`0.7753 µs`** (final stop-bit center → `CS_n`) / **`0.2753 µs`** (packet EOF → `CS_n`), SCK **`199.680 / 200.320 ns`**, MOSI setup/hold **`100.481 / 199.279 ns`**, `CS_n` setup/hold **`280.553 / 100.047 ns`** ([evidence/8x4-release-ttihp27a/autonomous-bridge/](evidence/8x4-release-ttihp27a/autonomous-bridge/gl_slow_sdf_50mhz.json)).

### 7. ADIv5.2 SWD ARM Cortex-M Debug Probe (`swd-probe`, 50 MHz)

The unmodified 22-word [`firmware/swd_probe.pasm`](firmware/swd_probe.pasm) drives a complete **12-step ADIv5.2 SWD Debug Access Port sequence** at `4.1667 MHz` SWCLK (`JTAG_LOCKED`, >50-bit Line Reset + `0xE79E` JTAG-to-SWD switch, `DPIDR 0x2BA01477`, `ABORT`, `CTRL/STAT` power-up handshake, `SELECT`, pipelined `AP IDR 0x24770011` & `TAR 0xE000ED00`, mandatory 1-bit released return turnarounds on every read & valid `WAIT`/`FAULT`, **Arm ADIv5.2 Table B4-6 34-clock Hi-Z release on invalid/corrupted ACK** verified by a corrupted-ACK `001 → 011` DPIDR read fault control with `0` OE overlap, `ACK=WAIT` on `AP CSW` + `ACK=FAULT` on `AP TAR` while `DP CTRL/STAT` remains accessible with `ACK=OK`, and read-parity recovery — host driver enforces retry/parity policy): **12/12 PASS** across model (`120.0 ns` min high), RTL, functional GL, **identical 79-annotation `libsigrokdecode` `swd` decode (model & RTL)**, and **50 MHz slow-corner `ttihp27a-rel1` SDF (official `89d42ee6` PDK)**: **`1,441` `SWCLK` rising edges**, `119.86 / 120.14 ns` H/L, `119.88 / 119.57 ns` SWDIO setup/hold, `0` transition-level bus contention ([docs/swd-probe/README.md](docs/swd-probe/README.md)).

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

<details>
<summary>ISA v0.3 32-Bit Instruction Matrix, 24-Pad Pinout &amp; Qualified WAIT Timing Waveforms</summary>

<p align="center">
  <img src="docs/figures/isa-bitfields.svg" alt="Wirelingo ISA v0.3 32-bit Fixed-Width Instruction Encoding Matrix" width="100%"/>
</p>

<p align="center">
  <img src="docs/figures/pinout-ttihp27a.svg" alt="Tiny Tapeout 8x4 24-Pad Pinout and Dual-Mode QSPI Multiplexing" width="100%"/>
</p>

<p align="center">
  <img src="docs/figures/wait-timing-waveforms.svg" alt="Cycle-exact timing waveforms: qualified edge WAIT, timeout WAIT, and Quad-SPI snap/commit/cancel" width="100%"/>
</p>
</details>

---

## Layout Floorplan, 3D GDS Viewer & Post-PnR Signoff (`ttihp27a`, Zero Waivers)

Hardened on the official `ttihp27a` flow (`LibreLane 3.1.0.dev4`, IHP Open PDK `89d42ee6`, `tt-support-tools` `21568ef7`, preset `rt10-8x4-ttihp27a`, `TIMING_VIOLATION_CORNERS="*"`). Three local clean hardens (`cand1 == rel1 == rel2`) **and** hosted GitHub Actions CI on `5ae40e51` ([`47189724107`](https://github.com/josusanmartin/wirelingo/actions/runs/47189724107)) produced identical physical outputs closing **50.0 MHz** across all three corners and clearing a 2.5× tightened `0.25 ns` hold-uncertainty OpenSTA audit with zero violations. **[Inspect the routed GDS interactively in 3D →](https://josusanmartin.com/wirelingo/)**

<p align="center">
  <img src="docs/figures/die-floorplan-annotated.svg" alt="ttihp27a Routed Floorplan and Post-PnR Signoff Scoreboard" width="100%"/>
</p>

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/"><img src="docs/8x4-layout-ttihp27a.png" alt="KLayout GDSII render of the routed 8x4 ttihp27a layout showing 3 bottom-edge SRAM macros (click for 3D viewer)" width="92%"/></a>
</p>

| Corner & Period | Non-Latch Setup Worst Slack | Hold Worst Slack (`0.10 ns` unc.) | Tightened Hold (`0.25 ns` unc.) | Setup / Hold Vio | DRC / LVS / Ant |
|---|---:|---:|---:|---:|---:|
| `nom_slow_1p08V_125C` @ 50.0 MHz (`20.000 ns`) | `+0.0687 ns` (`_52701_/D`) | `+0.7609 ns` | `+0.6109 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_slow_1p08V_125C` @ 48.0 MHz (`20.832 ns`) | `+0.9007 ns` (`_52701_/D`) | `+0.7609 ns` | `+0.6109 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_typ_1p20V_25C` @ 50.0 MHz (`20.000 ns`) | `+3.4809 ns` (`sck`) / `+6.31 ns` (`clk`) | `+0.4336 ns` | `+0.2836 ns` | `0 / 0` | `0 / 0 / 0` |
| `nom_fast_1p32V_m40C` @ 50.0 MHz (`20.000 ns`) | `+3.8998 ns` (`sck`) / `+6.20 ns` (`clk`) | `+0.2257 ns` | `+0.0757 ns` (`_52750_/D`) | `0 / 0` | `0 / 0 / 0` |

<details>
<summary>Detailed Physical Metrics &amp; Hosted ttihp27a Release Artifact IDs</summary>

- **Die & cells (routed estimates):** `1,724.16 × 710.64 µm` (`1.225 mm²`), `43,427` stdcells (`55.2%` stdcell util / `60.7%` incl. 3 SRAM macros), `3,882` sequential cells, `79` ICGs, `2.669 m` routed wirelength, `344,621` vias, `15.71 mW` total power (`34.1 µW` leakage), `0.417 mV` worst static IR drop, `0` max slew/cap/fanout violations, `LATE_CLOCK` delaying `64` output/OE registers across `21` branches (`flow/sram_clock_advance.tcl`).
- **Hosted public CI rebuild on `5ae40e51` (`gds` run [`47189724107`](https://github.com/josusanmartin/wirelingo/actions/runs/47189724107)):** `GDS_logs` (`15788942268`), `tt_submission` (`15788702750`), `gds_render` (`15788129635`), `precheck_reports` (`15790175540`), `gatelevel_test_results` (`15802137923`).
- **Frozen hashes:** Final netlist `38deb232f35d7ca09745efc0ba0fa704923ee81f4925746bcc12c2ad0d9da71a`, date-zeroed GDS `912e91f48677d4c2a6f995395f7d15be08f5c70ebd15271a2c68835a229ec109`, slow SDF (date-zeroed) `efb02abe2c609896e96c30603a03e9e37886b0136b1032c7540647b266bb5b1c`. Earlier 6×4 (`fo6`) and 2-core 8×4 chronology: [docs/history.md](docs/history.md).
</details>

---

## Day-1 Tiny Tapeout Bring-Up Kit & Protocol Inventory

Targeting the March 2027 `ttihp27a` shuttle (boards following fabrication, subject to foundry schedule), [`tools/micropython/tt_bringup_kit.py`](tools/micropython/tt_bringup_kit.py) ([docs](tools/micropython/README.md)) provides a single-file MicroPython/CPython **Day-1 Bring-Up & 6-Stage Hardware BIST** (verified on the cycle model & Unix MicroPython 1.22.1; not yet run on a physical board):
1. Chip ID (`0x50453303`) & register readback (`CTRL`, `STATUS`, `R0..R3`, `FLAGS`)
2. **Complementary 24,576-bit (`3 × 256 × 32`) SRAM pattern BIST** driving both `0` and `1` on every single bit of every word via v0.3 `MOV OSR, [r0]` table reads, writing all 3 banks before reading back to catch physical bank aliasing in both Pass A (`0..249`) and Pass B (`250..255`)
3. Simultaneous 3-core ALU + FIFO execution
4. Hardware IEEE CRC-32 (`"123456789"` → `0xCBF43926`)
5. Cross-core `Flag` (`F0→F1→F2`) & virtual pin `V0..V7` handoff
6. Opt-in Quad-SPI burst test with `try/finally` rollback guaranteeing clean 1-bit recovery even after partial enable failure, plus interactive presets (`blink`, `uart_hello`, `spi_ping`, `crc32_check`). Verified by **`20/20` pytest tests** in [`test/model/test_tt_bringup_kit.py`](test/model/test_tt_bringup_kit.py) (incl. stuck-0/stuck-1 Pass A/B, 3-bank aliasing, Stage 1/3 faults, and partial QSPI rollback).

<details>
<summary>Full Protocol &amp; Evidence-Level Matrix (Geometry, Clock, Peer &amp; Limits)</summary>

Every row separates 2-core v0.2 KV260 FPGA runs from 3-core v0.3 KV260 fabric smoke tests and 3-core gate-level / SDF simulations. Full inventory: [docs/status.md](docs/status.md#what-runs-on-it-and-how-far-each-is-proven).

| Protocol / Capability | Geometry | Clock | Peer / Simulator | Evidence & Limits |
|---|---|---|---|---|
| Pulse-teach (seed-driven learning) | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, `ttihp27a` slow SDF; Lean 4 reply phase | Holdout `879826646236892377`: 8/8 valid (`280 ps` SDF), 18/18 silent; 62 reply phases Lean-4-checked ([docs/pulse-teach.md](docs/pulse-teach.md)) |
| Live Core-2 hot-swap (SENT ↔ UART) | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func & slow SDF | Core 0 UART + Core 1 I²C uninterrupted (`280 ps` UART / `0 ps` SCL on `ttihp27a` slow SDF; [docs/live-reload.md](docs/live-reload.md)) |
| I²C controller, target, sniffer & clone | 3-core 8×4 v0.3 | any | Model, RTL, GL func & slow SDF; v0.2 FPGA | 400 kHz autonomous clone + 28/28 mid-byte STOP/START reads recovered ([docs/i2c-autonomous.md](docs/i2c-autonomous.md)) |
| BMC-8 post-freeze transponder | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func & slow SDF | 141 words / 2 cores by fresh-context AI agent; 12/12 pos (`0.0172%` SDF, 50 µs IFG, 30 µs glitch recovery) + 8/8 silent ([docs/cold-bmc8/README.md](docs/cold-bmc8/README.md)) |
| Autonomous 3-core firewall bridge | 3-core 8×4 v0.3 | 50 MHz | Model, RTL, GL func & slow SDF (`89d42ee6` PDK) | 108w across 3 cores, `901 µs` idle host SPI: 1 Mbps UART+CRC8 → firewall → 2.5 MHz SPI+CRC8 (`8/8` fwd, `9/9` drop, `0.7753 µs` EOP; [docs/autonomous-bridge/README.md](docs/autonomous-bridge/README.md)) |
| ADIv5.2 SWD ARM debug probe | 3-core 8×4 v0.3 | 50 MHz | Model, RTL, GL func, sigrok (model & RTL) & slow SDF (`89d42ee6` PDK) | 22w unmodified `swd_probe.pasm`, 12/12 DAP steps (`DPIDR 0x2BA01477`, 1-clk `WAIT`/`FAULT` + 34-clk invalid-ACK Table B4-6 release + corrupted-ACK control, `DP CTRL/STAT` exemption, 79-annotation sigrok, `0` contention; [docs/swd-probe/README.md](docs/swd-probe/README.md)) |
| `wlcc` OCaml DSL compiled protocols | 3-core 8×4 v0.3 | 50 MHz | OCaml `dune`, Model, RTL, slow SDF (`89d42ee6`), Lean 4 (all 4) | `uart_tx` (4w), `spi_master` (2w, `140 ps`), `ws2812` (4w), `dshot600` (24w): `0 ps` quantized period drift, `140–280 ps` pulse err ([docs/dsl.md](docs/dsl.md)) |
| 19-protocol candidate list | 3-core 8×4 v0.3 | 48 MHz | Model, RTL, GL func (SENT slow SDF) | 11 full-role + 8 bounded subset (0 dropped) ([docs/blind-test.md](docs/blind-test.md), [docs/blind-test-2.md](docs/blind-test-2.md)) |
| 14 earlier post-freeze protocols | v0.2 & 3-core v0.3 | 48/50 MHz | Model, RTL, sigrok, GL + typ SDF; v0.2 FPGA | 21 programs / 16 RTL tests pass on 3-core RTL & GL ([docs/post-freeze-protocols.md](docs/post-freeze-protocols.md)) |
| USB LS/FS device & autonomous enum | v0.2 FPGA · v0.3 SDF | 48 MHz exact | v0.2 KV260 vs real Linux USB host; v0.3 3-corner SDF | v0.2 FPGA: 32/32 attaches, 66,000 reads vs real Linux host (5/116 historical config timeouts). v0.3: 3-corner SDF pass (not yet re-run vs Linux) |
| 10BASE-T Ethernet (`eth10_*`, `eth10_48_*`) | v0.2 FPGA · v0.3 GL | 50 MHz (`48` fw) | v0.2 KV260 Linux fabric bridge; v0.3 RTL + GL | v0.2 FPGA: Linux ARP/ping/UDP over internal frame-at-a-time FPGA fabric bridge (no cable/PHY/PMOD). v0.3: 50 MHz STA + GL; RX comparator unbuilt |
| RMII 100 Mbit/s (`rmii_tx/rx/match`) | 3-core 8×4 v0.3 | 50 MHz | Model, RTL, `ttihp27a` slow SDF | 100 Mbit/s digital RX/TX + cut-through match on frozen netlist ([docs/rmii-study.md](docs/rmii-study.md)) |
| UART, SPI, CAN, JTAG, 1-Wire, PS/2, WS2812 | v0.2 FPGA · v0.3 RTL/GL | any | Model, RTL, sigrok, GL (UART/SPI), v0.2 FPGA | UART/SPI also GL; CAN omits error counters/bus-off |
| 3-core KV260 board bring-up | 3-core 8×4 v0.3 | 50 MHz | Kria KV260 FPGA fabric (internal) | Internal fabric smoke, 3-core CRC32, inter-core demos, `193.6 Mbit/s` 64-word QSPI write (no external interop; [docs/kv260-3core-bench.md](docs/kv260-3core-bench.md)) |
</details>

---

## Verification Stack & What the Audit Caught

<p align="center">
  <img src="docs/figures/verification-pyramid.svg" alt="Seven Independent Verification Layers Below an Explicit Unfabricated-Silicon Boundary" width="100%"/>
</p>

- **3-core RTL lockstep & mutation suite:** Random programs, pin stimulus, and host traffic run side by side on the Python cycle model and 3-core RTL. In `test/mutants.py`, 419 bugs are planted one at a time (84 in the RTL, 55 in firmware, the rest in the model, tools and scripts); for the prior `2c97c15` release, GitHub CI killed 367 of 367 at the shipping commit; 52 have been added since ([docs/verification-story.md](docs/verification-story.md)), and the hosted `test` + `mutants` + `formal` workflow also passed green on `5ae40e51`.
- **SymbiYosys formal proofs (18/18 PASS):** k-induction on FIFOs (depths 4 & 8 + `rxf_head2`), host port vs. pin-level reference (13/13 CDC & protocol mutants killed), core safety + host-FIFO reservation invariants (16/16 mutants killed), line unit (`1..32` bits), and clock-gating equivalence (`pe_cg_equiv`).
- **Hardcaml / OCaml second RTL (`ocaml/rtl/`):** Formally proved `EQUIVALENT` to `src/` at 10,763/10,763 compared points (3-core, 10/10 mutants) and 7,978/7,978 (2-core, 10/10 mutants) at `2c97c15` (and independently re-confirmed on today's unchanged `src/`), plus **refreshed `ttihp27a` parity on 2026-12-04** ([evidence/hardcaml-ttihp27a-20261204/](evidence/hardcaml-ttihp27a-20261204/README.md)): bit-identical `wirelingo_hc.v` (`4f40aacf…`), `dune test`, `6,534`-case `asm_parity` (`0` disagree), `200,000`-word `host_parity` (`0` bad), `2,000,000`-cycle `line_cyclesim`, and `6/6` cocotb RTL smoke on Hardcaml Verilog. SystemVerilog `src/` remains the shipping tape-out source ([docs/hardcaml-port.md](docs/hardcaml-port.md)).
- **Official `ttihp27a` precheck & routed-netlist equivalence:** 10/10 official Tiny Tapeout `ttihp27a` precheck rules pass (locally and in public CI `47189724107`). `formal/equiv/equiv_check.sh --mutants` proves the routed `ttihp27a` netlist (`38deb232…`) formally `EQUIVALENT` to RTL (10,754/10,754 points proven, 0 unproven, `ABC &cec` equivalent, 59 cell types with 50 combinational models matched to Liberty, 9/9 planted netlist mutants caught).
- **Lean 4 proofs ([formal/lean/README.md](formal/lean/README.md)):** **152 public audited theorems (+ 39 private helper lemmas) across 11 manual-specification modules** (`0 sorry`, `{propext, Classical.choice, Quot.sound}` only): `DeadlineCert`/`phase_cert_sound`/`pulse_reply_cert_sound` verifying `uart_tx.pasm`, 62 live-synthesized `pulse_teach` reply phases, 5 additional shipped protocols (`dshot600`, `i2s_tx`, `ws2812`, `spi_master`, `spi_master_fast`), all 6 committed `wlcc` `.cert.json` files (`check_wlcc_cert.py`, incl. SDF-placed Core 2 `spi_master` & Core 1 `dshot600`), and 20 receipt-calibrated 8×4 Pareto-frontier theorems (`Wirelingo/Pareto.lean`), with **60/60 automated negative controls rejected**. Earlier finite checks (`541,184` transitions) are archived in [docs/lean-verification.md](docs/lean-verification.md).
- **Pre-push audit catches fixed before publication:** Two independent adversarial reviewers audited every commit across multiple rounds before publication and forced concrete fixes throughout the stack: (1) `mii50_rx_200m` out-of-band `IRQ` framing, `BMC-8` exact `50 µs` IFG & `30 µs` post-glitch recovery, `ttihp27a` slow-SDF holdout receipt (`280 ps`), shallow-clone/ZIP replay + bidirectional manifest verification; (2) `wlcc` timing soundness (unbounded `wait`, explicit & implicit `autopull`/`autopush`/`LINE` stalls, timed-`WAIT` full success range, exact `zarith`-free rational physical budgets, iterative non-overflowing `cert.ml` + strict named-budget event binding, aliased `x = y - x` codegen, nested-`repeat` jump-delay preservation, unified `origin` relocation, and 6/6 Lean `CERT`/`PHASE_CERT` receipts); (3) Browser Studio validated MicroPython export, full-resolution `1 ps` `.vcd` export, fail-closed invalidation on compile errors, relocated nonzero-bank Machine Words, explicit `tol = 0`, and Pulse-Teach IDE handoff; (4) SWD ADIv5.2 return turnarounds, Table B4-6 34-clock invalid-ACK Hi-Z release + corrupted-ACK contention control, AP `WAIT`/`FAULT` + `DP CTRL/STAT` exemption, and transition-level contention check; (5) complementary 24,576-bit + pairwise/bidirectional cross-bank SRAM BIST and genuine 1-bit recovery + `try/finally` QSPI rollback; and (6) regenerating all new slow-corner SDF receipts against the **5 official `89d42ee6` release PDK models** (`140 ps` SPI vs `160 ps` on older local models).

---

## Limits

- **Not fabricated:** No pad capacitance, external comparator, or physical-silicon measurement exists.
- **KV260 FPGA scope:** Real Linux USB host enumeration ran on earlier 2-core v0.2 RTL (32/32 verified run; 5/116 historical config timeouts); v0.2 Linux Ethernet ran over an internal frame-at-a-time FPGA fabric bridge (no cable/PHY/comparator); 3-core v0.3 KV260 runs cover internal fabric smoke tests and `193.6 Mbit/s` 64-word QSPI writes only.
- **External circuits:** 10BASE-T receive needs an external comparator circuit (designed, unbuilt); USB and 10BASE-T transmit need series resistors / magnetics ([docs/info.md](docs/info.md#external-hardware)).
- **Host-port pad timing:** Reads at `SCK = clk` need pads faster than Tiny Tapeout's ~10 ns round-trip estimate; reads at `SCK = clk/2` retain margin ([docs/isa.md §6.1](docs/isa.md#61-host-port-spi-1-bit-or-quad)).
- **Line unit & CAN:** Line unit serves Core 0 only with a fixed selectable menu; USB is device-only; CAN omits error counters/bus-off.
- **Icarus SDF:** Simulates net and cell delays (with `flow/sdf_prep.py` preserving all sequential/latch/CG/SRAM interconnects), not Verilog `TIMINGCHECK` setup/hold assertions (3,964 blocks dropped by Icarus; static setup/hold closure is established by OpenSTA + the `0.25 ns` hold audit).

---

## Technical Manual, Wall Poster, Reference Card & Docs Index

- **[Technical Reference Manual (PDF)](https://josusanmartin.com/wirelingo/manual/wirelingo-manual.pdf)** ([repo file](manual/wirelingo-manual.pdf)) — Wide-margin monograph covering architecture, `ttihp27a` physical signoff, ISA v0.3, host port, post-freeze proofs, speed scaling, and judge replay *(note: print PDFs snapshot the `5ae40e51` release; see `README.md`, `docs/dsl.md`, `docs/pareto-frontier.md`, and `formal/lean/README.md` for the 152-theorem / `wlcc` / Studio / bridge / SWD additions)*
- **[Wall Poster (A3 Landscape PDF)](https://josusanmartin.com/wirelingo/manual/wirelingo-wall-poster-A3.pdf)** ([repo file](manual/wirelingo-wall-poster-A3.pdf)) — 3-core microarchitecture, GDS render, signoff table, 24-pad pinout, and 32-bit ISA encoding matrix on one sheet
- **[Architectural Reference Card ("Green Card", 2-Page Duplex PDF)](https://josusanmartin.com/wirelingo/manual/wirelingo-reference-card.pdf)** ([repo file](manual/wirelingo-reference-card.pdf)) — Side A: pinout, GDS render & ISA matrix; Side B: MMIO register map, condition/WAIT/ALU tables, QSPI timing & protocol cookbook
- **[Full Documentation Reading Order (`docs/README.md`)](docs/README.md)** · **[Interactive 3D GDS Viewer](https://josusanmartin.com/wirelingo/)** · **[Wirelingo Browser Studio](https://josusanmartin.com/wirelingo/studio/)**
- Vector diagrams in [`docs/figures/`](docs/figures/) are rendered by [`manual/gen_diagrams.py`](manual/gen_diagrams.py) from `tools/pe/isa.py`, [`manual/floorplan_data.json`](manual/floorplan_data.json), and `docs/sent-fast/live-reload-slow.json`.
