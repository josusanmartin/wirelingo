# Formal Lean 4 Verification (`formal/lean/`)

This directory contains the Lean 4 (pinned to `leanprover/lean4:v4.28.0` via [`lean-toolchain`](lean-toolchain)) specifications, proofs, axiom audits, executable certificate checkers, differential cycle-model checks, dual-solver SV→Lean SMT cross-checks, dual-frontend parser equivalence checks, and automated negative controls for Wirelingo's frozen `ttihp27a` core semantics, arbitrary-seed `pulse_teach` synthesized firmware (both reply-only and whole-program request recognition + silent rejection), and **10 shipped protocol firmwares** ([`uart_tx.pasm`](../../firmware/uart_tx.pasm), [`dshot600.pasm`](../../firmware/dshot600.pasm), [`i2s_tx.pasm`](../../firmware/i2s_tx.pasm), [`ws2812.pasm`](../../firmware/ws2812.pasm), [`spi_master.pasm`](../../firmware/spi_master.pasm), [`spi_master_fast.pasm`](../../firmware/spi_master_fast.pasm), [`egress_spi.pasm`](fixtures/egress_spi.pasm), [`bmc8_tx.pasm`](fixtures/bmc8_tx.pasm), [`swd_probe.pasm`](../../firmware/swd_probe.pasm), and [`dmx512_tx.pasm`](../../firmware/dmx512_tx.pasm)).

## Quick Start

From the repository root (with Lean 4.28.0 / Lake installed, e.g. under `$HOME/.elan/bin`):

```sh
bash formal/lean/verify.sh
```

`verify.sh` compiles all Lean modules and probe/checker executables with `-DwarningAsError=true`, audits `#print axioms` on every public `theorem` across all **21 theorem modules (+ 4 machine-extracted RTL modules `RtlExtracted`, `RtlFifoExtracted`, `RtlFullCoreExtracted`, `RtlPeriphExtracted` — covering all 9/9 = 100% of frozen `src/` RTL files): 284 public audited theorems (196 on standard Lean foundations `{propext, Classical.choice, Quot.sound}` only + 88 using `bv_decide` LRAT reflection) and 286 private helper lemmas** (`0 sorryAx`), runs the `WAIT` differential check and negative controls, runs the `uart_tx.pasm` certification and 256-byte differential suite, certifies **27 diverse 64-bit seeds + 8 edge cases (62 live-synthesized `pulse_teach` reply phases)** and **64 whole-program `pulse_teach` binaries** (now lifted directly onto unbounded multi-cycle traces of extracted `src/pe_core.sv` + `src/pe_chip.sv` across **all** legal integer/fractional dividers and all 256 phases via `Wirelingo/RtlPulseTeachFull.lean`, including idle qualification, interval tolerance with mod-`2^16` `tcnt` wraparound, turnaround guard, strict silence on invalid inputs, and `14` wide `CMPW imm16` words), certifies **9 additional shipped protocols across 29 phase certificates** (`19` in `check_protocols.py` + `10` in `check_demo_certs.py`), proves **20 mechanized 8×4 `ttihp27a` physical/architectural Pareto-frontier theorems** ([`Wirelingo/Pareto.lean`](Wirelingo/Pareto.lean)), verifies all 6 committed OCaml `wlcc` certificates (`check_wlcc_cert.py`), verifies **86 automated failing negative controls** (plus **20 SV→Lean RTL mutant controls** via `RUN_RTL_BRIDGE_NEG=1`: `6` dual-layer in [`check_rtl_bridge_neg.py`](check_rtl_bridge_neg.py) + `7` full-ISA in [`check_full_isa_neg.py`](check_full_isa_neg.py) + `7` peripheral/top/chip-full in [`check_periph_bridge_neg.py`](check_periph_bridge_neg.py)), and — when `yosys`, `bitwuzla`, and `boolector` are on `PATH` (enforced in GitHub CI via `REQUIRE_RTL_BRIDGE_SMT=1` in [`.github/workflows/release-smoke.yaml`](../../.github/workflows/release-smoke.yaml)) — runs all five dual-solver SMT equivalence suites (**`58/58 UNSAT`**): [`check_rtl_bridge_smt.py`](check_rtl_bridge_smt.py) (`8/8 UNSAT`, `90` outs), [`check_fifo_bridge_smt.py`](check_fifo_bridge_smt.py) (`8/8 UNSAT` default / `12/12` with `cvc5`, `46` outs), [`check_full_isa_smt.py`](check_full_isa_smt.py) (`6/6 UNSAT`, `267` outs), [`check_periph_bridge_smt.py`](check_periph_bridge_smt.py) (`10/10 UNSAT`, `252` outs; optional `cvc5` `4/5`), and [`check_frontend_equiv.py`](check_frontend_equiv.py) (`13/13` targets `read_verilog -sv` ≡ `read_slang` across all 9 frozen `src/` files, `26/26 UNSAT`).

To certify any arbitrary 64-bit `pulse_teach` seed on demand:

```sh
python3 formal/lean/check_pulse_teach.py --seed 879826646236892377
```

---

## Machine-Checked Certification of `pulse_teach` Synthesized Firmware (`Wirelingo/PulseTeachCert.lean`)

### Dual-Layer Verification for Arbitrary 64-Bit Seeds

[`tools/pe/pulse_teach.py`](../../tools/pe/pulse_teach.py) learns an unknown sensor's request/reply pulse sequence from Core 0 logic-analyzer captures and compiles a Core 1 autonomous responder. Its reply phase emits a sequence of `pin REPLY, hi/lo` pulses using either:
- **Short form (`1 ≤ width ≤ 256`)**: `pin REPLY, hi/lo [width - 1]` (`1 + (width - 1) = width` ticks).
- **Long form (`257 ≤ width ≤ 65535`)**: `pin REPLY, hi/lo` (1 tick), `ldi r3, width - 3` (1 tick), `hold: jmp r3--, hold` (`(width - 3) + 1 = width - 2` ticks; total `width` ticks).
followed by `pin REPLY, lo` at `endPc` returning the reply pin low.

[`check_pulse_teach.py`](check_pulse_teach.py) invokes live `tools/pe/pulse_teach.py` (`Exchange.assembly`) and `tools/pe/asm.py`, and submits the **full unmodified 32-bit assembled binary** (including the `OP_WAIT`/`CMPW` request-recognition prefix) to the compiled Lean 4 checker `.lake/build/bin/protocol_cert_check` ([`ProtocolCertMain.lean`](ProtocolCertMain.lean)) under **two** independent kernel-verified checkers:

1. **General Finite-State Ranking & Deadline Checker (`PHASE_CERT` -> `Wirelingo.checkPhaseCert` / `phase_cert_sound`)**: checks explicit `r3 ∈ [0, w - 3]` loop invariants, strictly decreasing natural-number ranking measure `μ(r)`, exact tick sum `sum(reply)`, pin ownership, and exact fractional-divider floor/ceiling clock bounds `[tickToClkMin, tickToClkMax]`.
2. **Pin-Exact Reply-Waveform Synthesizer Checker (`PULSE_REPLY_CERT` -> `Wirelingo.checkPulseReplyCert` / `pulse_reply_cert_sound`)**: decodes every raw 32-bit reply instruction word directly, verifying exact `REPLY` pin index, exact `hi`/`lo` polarity on every segment, exact delay slot / `ldi` immediate / `jmp rd--` loop register & self-loop target, wrap non-interference, disabled side-set (`sideCount = 0, sideOpt = false`), pin ownership, and exact final `pin REPLY, lo` at `endPc`.

### Proved Theorems in `Wirelingo/PulseTeachCert.lean` (13 Theorems)

| Theorem | What It Establishes |
| --- | --- |
| `segmentsTicks_append`, `segmentStartTicks_zero`, `segmentEndTicks_eq_add`, `segmentStartTicks_le_total`, `segmentEndTicks_le_total` | Exact cumulative segment tick-offset algebra across arbitrary pulse schedules. |
| `pin_instr_sets_txPin` | `OP_PIN` (`hi`/`lo`) drives `ownerWordBit pinOut txPin = level` when `sideCount = 0` and `ownerAt = coreIdx`, immune to arbitrary `env.otherPinWrites`. |
| `no_pin_instr_preserves_txPin` | `ldi` and `jmp r--` preserve `ownerWordBit pinOut txPin` when `sideCount = 0`. |
| `jmp_regDec_self_loop_run` | Zero-delay self-loop `pc: jmp rd--, pc` starting with `rd = n < 65536` runs for **exact** `n + 1` ticks (`tickClock ... (n + 1)` clocks), exits to `pc + 1`, and holds `txPin` constant on every single project clock. |
| `pulse_short_segment_sound` | Short pulse `pin txPin, level [width - 1]` (`1 ≤ width ≤ 256`) holds `observedTxPin = level` on every clock `0 < c ≤ tickClock f0 width` and advances to `pc + 1`. |
| `pulse_long_segment_sound` | Long pulse `pin; ldi rd, width - 3; jmp rd--, pc+2` (`257 ≤ width ≤ 65535`) holds `observedTxPin = level` on every clock `0 < c ≤ tickClock f0 width` and advances to `pc + 3`. |
| `pulse_segment_checked_sound` | Soundness of `checkPulseSegment` unifying short and long encodings. |
| `pulse_segments_run_sound` | Inductive multi-segment waveform soundness across any arbitrary list of `PulseSegment`s. |
| `pulse_reply_cert_sound` | **Main theorem**: for every certificate accepted by `checkPulseReplyCert`, across all legal integer/fractional dividers and all 256 divider phases `f0 < 256`, total duration `d ∈ [claimedMinClk, claimedMaxClk]`, every segment `k` lasts `[tickToClkMin w_k, tickToClkMax w_k]` clocks with glitch-free `observedTxPin = level_k` on **every single project clock**, `endPc` completes cleanly at `t + d`, and `observedTxPin = false` on clock `t + d + 1`. |

### Seed Sweep & Edge-Case Coverage (`check_pulse_teach.py`)

- **27 diverse 64-bit seeds (54 live-synthesized sensor programs)**:
  - Default seed `20261126`: `sensor_a` (`reply=[49, 39, 288]`, 47w, `376` ticks), `sensor_b` (`reply=[33, 60, 82]`, 45w, `175` ticks).
  - Holdout seed `879826646236892377` (`> 2^53`): `sensor_a` (`reply=[35, 47, 307]`, 47w, `389` ticks), `sensor_b` (`reply=[43, 41, 66]`, 45w, `150` ticks).
  - **25 additional diverse 64-bit seeds** (`0`, `1`, `7`, `42`, `256`, `257`, `1337`, `65535`, `20261204`, `0xDEADBEEF`, `0xCAFEBABE12345678`, `2^53 + 1`, `2^53 + 999999`, `2^62 + 314159265`, `2^63 - 1`, `2^64 - 1`, plus 9 64-bit seeds) across integer and fractional dividers `(1,0)`, `(2,0)`, `(3,128)`, `(10,107)`, `(52,21)`.
- **8 edge-case stress programs**: minimum legal width `w = 7` (`[7, 7]` clk), exact delay-slot boundary `(256, 257, 7)` (`[520, 520]` clk), maximum 16-bit width `w = 65535` (`[65535, 65535]` clk at `(1,0)` and `[4294901504, 4294901505]` clk at max divider `(65535, 255)`), 5-segment and 7-segment mixed short/long replies, and multi-core/multi-pin placements (`core ∈ {0,1,2,3}`, `reply_pin ∈ {0,8,9,10,12,14}`).
- **End-to-end 2-core live simulation**: Core 0 runs `firmware/la_capture.pasm` -> `Exchange.from_capture` -> Core 1 `pulse_teach` replay on `sim.Chip` for both `20261126` and `879826646236892377`, plus 6 fractional-divider boundary differential runs in both `4c4b4f` and shipping `3c3b8f` geometries, asserting exact pin level on every clock.

### Whole-Program Request Recognition & Silent Rejection (`Wirelingo/PulseTeachFull.lean`, 21 Standard-Axiom Theorems)

[`Wirelingo/PulseTeachFull.lean`](Wirelingo/PulseTeachFull.lean) (`2,536` lines, CLI [`PulseFullCertMain.lean`](PulseFullCertMain.lean) -> `.lake/build/bin/pulse_full_cert_check`, audited by [`PulseTeachFullAudit.lean`](PulseTeachFullAudit.lean)) extends `PulseTeachCert` from reply entry backward to the **entire synthesized `pulse_teach` binary** (both short `ALU CMP imm13` `op=9` and wide `CMPW imm16` `op=8, x[18]=1` encodings) using **strictly standard Lean foundations `{propext, Classical.choice, Quot.sound}` (`0` LRAT axioms, `0 sorryAx`)**:

- **Strict silence (`pulse_full_prefix_step_silent`, `pulse_full_prefix_silent`):** across any arbitrary request pin waveform `req : Nat → Bool`, no instruction in the recognition prefix (`entry`, idle qualifier, request interval matchers, turnaround guard) ever modifies the reply pin.
- **Entry, idle qualification & glitch rejection (`pulse_full_entry_to_idle`, `pulse_full_idle_glitch_rejects`, `pulse_full_idle_qualify_accept`):** verifies reset entry drives `REPLY` low and waits for continuous idle quiet before arming; any idle glitch restarts cleanly while keeping `REPLY` silent.
- **Interval matching, mod-`2^16` wraparound & anti-aliasing (`pulse_full_interval_accept`, `pulse_full_interval_reject_short`, `pulse_full_interval_reject_long`, `pulse_full_interval_reject_timeout`):** proves exact modulo-`2^16` `tcnt` cancellation across `0xFFFF → 0x0000`, rejection on `< lo`, `> hi` (anti-aliasing via `hi ≤ 65520 ⇒ w ≤ 65530 < 65536`), and timeout expiry, all strictly silent.
- **Turnaround & grand theorem (`pulse_full_turnaround_accept`, `pulse_full_turnaround_glitch_rejects`, `pulse_full_reply_cert_valid`, `pulse_full_reply_waveform`, `pulse_full_accept_and_reply`):** connects full valid request recognition + clean turnaround directly to exact reply-phase waveform generation.
- **Verification sweep ([`check_pulse_teach_full.py`](check_pulse_teach_full.py)):** **64/64** whole-program certificates accepted (`27` 64-bit seeds = `54` sensor exchanges + `10` boundary/stress cases including `14` `CMPW imm16` words), **21/21** live `3c3b8f` `sim.py` accept/silent-reject traces matched (including `tcnt = 0xFFF0 / 0xFFFE / 0xF000` wraparound, exact `lo`/`hi`, `lo-1`/`hi+1`, timeout, idle/turnaround glitches, and wide `CMPW 10000`), and **14/14** tampered CLI negative controls rejected.
- **Unbounded multi-cycle silicon RTL composition ([`Wirelingo/RtlPulseTeachFull.lean`](Wirelingo/RtlPulseTeachFull.lean), `26` public theorems: `4` std + `22` inherited LRAT, `70` private lemmas, zero new `bv_decide` calls):** lifts the entire `PulseTeachFull` suite directly onto Yosys-extracted `src/pe_core.sv` (`rtlFullCoreStep`, all 31 architectural flops), `src/pe_chip.sv` (`rtlChipPinStep`, immune to concurrent sibling-core writes), and 1-cycle registered IMEM pre-fetch across **all legal integer/fractional dividers** (`1 ≤ divInt < 65536`, `divFrac < 256`) and **all 256 initial fractional phases** — proving `rtl_pulse_full_prefix_silent`, `rtl_pulse_full_entry_to_idle`, `rtl_pulse_full_idle_glitch_rejects`, `rtl_pulse_full_interval_reject_{short,long,timeout}`, `rtl_pulse_full_turnaround_glitch_rejects`, `rtl_pulse_full_reply_waveform`, **`rtl_pulse_full_accept_and_reply`**, and `rtl_pulse_full_accept_and_reply_div1`.

---

## Multi-Protocol Lean 4 Deadline Certification (`checkPhaseCert` & `check_protocols.py`)

[`Wirelingo/DeadlineCert.lean`](Wirelingo/DeadlineCert.lean) preserves `checkCert` and `cert_sound` verbatim for `uart_tx.pasm` and adds the generalized executable checker `checkPhaseCert` with its kernel-checked soundness theorem **`Wirelingo.phase_cert_sound`**, adding timing-accurate `src/pe_core.sv`-matched decoding & operational semantics (manual specification; `MOV` from pins/ticks/PC/status evaluates to `0` and output-enable `OE` is outside the model) for:
- `OP_PIN` (`lo`/`hi`/`toggle`/`hiz`), `OP_ALU` (`add`/`sub`/`and`/`or`/`xor`/`shl`/`shr`/`cmp`), non-table/non-PC `OP_MOV` (`r0..r3`/`osr`), and `OP_OUT` to `r0..r3`/`null` (`outReg`/`outNull`).
- Data-dependent conditional branches (`jmp !rd` / `jmp rd` on registers distinct from the loop counter, checking both taken and fallthrough edges).
- Periodic / self-loop deadlines (`startEv.pc = endEv.pc`), by restricting edges to `target ≠ startNodeIdx` and enforcing `pc ≠ endEv.pc` on all non-start, non-end nodes.
- Sound handling of `autopull` (permitting `out*` with `autopull = true` only at `startNode` when `startEv.kind = .complete`, guaranteeing no stall on clock `t`) and `OP_IN` (conservatively modeled as potentially stalling and permitted only at `isEnd` when `endEv.kind = .attempt`, requiring no RX FIFO room assumption).

[`check_protocols.py`](check_protocols.py) assembles **5 real shipped firmware programs** live with `tools/pe/asm.py`, cross-checks `tools/pe/timing.py` annotations, certifies **19 certificates** through `.lake/build/bin/protocol_cert_check`, and differentially verifies every protocol against `tools/pe/sim.py` in both `4c4b4f` and shipping `ttihp27a` `3c3b8f` geometries:

| Shipped Firmware | Certified Deadline | Ticks | Exact / Fractional Proved Clock Bounds | Key Features Exercised |
| --- | --- | ---: | --- | --- |
| [`firmware/dshot600.pasm`](../../firmware/dshot600.pasm) (`GAP=454`, 25w) | `period` (`frame -> frame`) | `600` | `[6000, 6000]` @ 48 MHz `(10,0)`; `[6250, 6251]` @ 50 MHz `(10,107)`; `[2562, 2563]` (`GAP=100`, 246t) | `pull noblock`, ALU checksum (`and`/`shr`/`xor`/`shl`/`or`), `mov`, `out null/r3`, data-dependent `jmp !r3`, `r1--` & `r3--` loops |
| [`firmware/dshot600.pasm`](../../firmware/dshot600.pasm) | `bit_rise_to_next` (`rise -> next`) | `7` | `[70, 70]` @ 48 MHz `(10,0)`; `[72, 73]` @ 50 MHz `(10,107)` | Equal-duration 0-bit and 1-bit branches |
| [`firmware/i2s_tx.pasm`](../../firmware/i2s_tx.pasm) (14w) | `frame` (`frame -> frame`) | `64` | `[1024, 1024]` @ 49.152 MHz `(16,0)`; `[1041, 1042]` @ 50 MHz `(16,71)` | `.side_set 2` (BCLK+WS), two 14-iter `r1--` loops, underrun-safe `pull noblock` |
| [`firmware/i2s_tx.pasm`](../../firmware/i2s_tx.pasm) | `ws_high` (`ws_r -> ws_l`) & `ws_low` (`ws_l -> ws_r`) | `32` | `[512, 512]` @ 49.152 MHz `(16,0)`; `[520, 521]` @ 50 MHz `(16,71)` | Exact 16-BCLK right & left channel half-frames |
| [`firmware/ws2812.pasm`](../../firmware/ws2812.pasm) (4w) | `bit_cell` (`bitloop.complete -> bitloop.attempt`) | `10` | `[60, 60]` @ 48 MHz `(6,0)`; `[62, 63]` @ 50 MHz `(6,64)` | `.shift_out left autopull 24`, data-dependent `0`-bit (`3H+7L`) / `1`-bit (`7H+3L`) branches |
| [`firmware/ws2812.pasm`](../../firmware/ws2812.pasm) | `post_rise` (`rise -> bitloop.attempt`) | `7` | `[42, 42]` @ 48 MHz `(6,0)`; `[43, 44]` @ 50 MHz `(6,64)` | Unconditional 7-tick post-rise phase |
| [`firmware/spi_master.pasm`](../../firmware/spi_master.pasm) (2w) | `sck_low` (`out.complete -> in.attempt`) | `2` | `[4, 4]` @ `(2,0)`; `[7, 7]` @ `(3,128)` | Unconditional SCK-low half-period with `autopull 8` / `autopush 8` (no RXF assumption) |
| [`firmware/spi_master_fast.pasm`](../../firmware/spi_master_fast.pasm) (3w) | `mosi_to_sample` (`out.complete -> in.attempt`) | `3` | `[3, 3]` @ `(1,0)`; `[7, 8]` @ `(2,128)` | 3-tick MOSI-drive to MISO-sample span via `nop side 1` |

### Additional Shipped Demo Certificates (`check_demo_certs.py` — 4 Firmwares, 10 Certificates)

[`check_demo_certs.py`](check_demo_certs.py) extends `checkPhaseCert` coverage to **4 additional shipped demo/protocol firmwares** (**10/10 certificates accepted** by `.lake/build/bin/protocol_cert_check`, **12/12** live `3c3b8f` `sim.py` traces matched, all phase words verified `isMovSrcCleanWord` for the SV→Lean RTL bridge, **12/12** tampered negative controls rejected):

| Shipped Demo Firmware | Core / Div | Certified Phases | Proved Ticks / Clocks |
| --- | --- | --- | --- |
| [`fixtures/egress_spi.pasm`](fixtures/egress_spi.pasm) | C2, `(1,0)` | `payload16`, `crc8_tail`, `done_hold` (`pc 20→22`, CS_n hold + deassert) | `[324, 324]`, `[157, 157]`, `[5, 5]` t/clk |
| [`fixtures/bmc8_tx.pasm`](fixtures/bmc8_tx.pasm) | C1, `(1,0)` | `preamble_sync`, `payload16` (`0x0000`/`0xFFFF`/`0xA55A`), `crc8` | `[2101, 2101]`, `[3206, 3206]`, `[1530, 1530]` t/clk |
| [`firmware/swd_probe.pasm`](../../firmware/swd_probe.pasm) | C0, `(3,0)` | `write_low`, `read_low` | `[2, 2]` t (`[6, 6]` clk) each |
| [`firmware/dmx512_tx.pasm`](../../firmware/dmx512_tx.pasm) (`TX=8, MTBS=0`) | C0, `(50,0)` | `break_mab`, `slot_8n2` | `[176, 176]` t (`8800` clk = `176.0 µs`), `[36, 36]` t (`1800` clk = `36.0 µs`) |

---

## Verified Deadline Certificate Checker & `firmware/uart_tx.pasm`

### Architecture: Untrusted Producer + Lean-Verified Checker

To avoid trusting an unverified static analyzer (or vacuous `@loop max` bounds that silently discard non-terminating paths), deadline verification is split cleanly into:

1. **Untrusted certificate producer** ([`check_uart_tx.py`](check_uart_tx.py)): assembles `firmware/uart_tx.pasm` live with `tools/pe/asm.py`, relocates it for any core `0..3`, and constructs a finite-state control-flow certificate carrying per-node register range invariants, an **explicit strictly decreasing natural-number ranking measure** `μ(r) = rankSlope * r + rankConst`, affine remaining-tick bounds, and claimed clock bounds `[L, U]`.
2. **Lean-verified certificate checker** ([`Wirelingo/DeadlineCert.lean`](Wirelingo/DeadlineCert.lean), CLI [`UartTxCertMain.lean`](UartTxCertMain.lean) -> `.lake/build/bin/uart_tx_cert_check`): decodes raw 32-bit assembled instruction words directly, verifies configuration/pin-ownership/divider legality, rejects excluded instructions (`OP_WAIT`, `OP_HALT`, `M_TBL` table reads, and blocking `OP_PULL` inside a transaction), checks invariant preservation, checks **strict ranking decrease** (`evalRank v r' < evalRank u r`) on every control-flow edge, checks tick-cost composition, and checks exact fractional-divider floor/ceiling clock bounds:
   - `tickToClkMin(divInt, divFrac, n) = n * divInt + (n * divFrac) / 256`
   - `tickToClkMax(divInt, divFrac, n) = n * divInt + (n * divFrac + 255) / 256`
3. **Kernel-checked soundness theorem** (`Wirelingo.cert_sound`): for **every** certificate accepted by `checkCert`, from any reachable state satisfying the explicit environment contract `EnvContract`, whenever `startEv` occurs at clock `t`, `endEv` is **guaranteed to occur** (progress / no hang or livelock), and its **first occurrence** is at `t + d` with `claimedMinClk ≤ d ≤ claimedMaxClk`.

### Exact Assembled `firmware/uart_tx.pasm` Image

[`Wirelingo/UartTx.lean`](Wirelingo/UartTx.lean) proves theorems over the exact 32-bit words emitted by `tools/pe/asm.py` on `firmware/uart_tx.pasm` (relocated by `coreIdx * 256` for any `coreIdx < 4`):

| Offset | Word | Decoded Instruction (`decodeWord`) | Annotation |
| --- | --- | --- | --- |
| `0` | `0x2e3a0000` | `pull block side 1 [7]` | `@point stop` (stop bit / idle high) |
| `1` | `0x44380007` | `ldi r0, 7 side 0 [7]` | `@point start` (start bit, 8 ticks) |
| `2` | `0x18020001` | `out pins, 1` | `@point bit` (LSB-first data bit) |
| `3` | `0x00318002` | `jmp r0--, bitloop [6]` | 8-tick bit loop (`r0` counts `7 → 0`) |

`check_uart_tx.py` queries `.lake/build/bin/uart_tx_cert_check` (`UART_TX_WORDS`) and asserts exact equality with live `tools/pe/asm.py` output (`prog.words`), wrap bounds (`0..3`), side-set settings (`side_count=1, side_opt=1, side_pindir=0`), right shift-out (`shift_out=(True, False, 32)`), and `tools/pe/timing.py` bounds.

### Explicit Environment Contract (`EnvContractStep`) & Model Scope

For every clock `t`, `EnvContractStep (env t)` (`Wirelingo/DeadlineCert.lean`) explicitly states:
- **Continuity**: `rstN = true`, `enable = true`, `restart = false`.
- **Stable program/configuration & push-pull pin**: `hostPcWrite = none`, `hostCfgWrite = false`, `hostImemWrite = false`, `hostPoutWrite = false`, `lineMaskTx = false`, `odMaskTx = false`.
- **Model scope & geometry boundary**: The original `UartTx` / `DeadlineCert` theorems check a manually written Lean specification (supporting arbitrary `fifoDepth`, historically exercised at `fifoDepth = 4` alongside `4`-core `ownerSlot`). [`Wirelingo/RtlExtracted.lean`](Wirelingo/RtlExtracted.lean), [`Wirelingo/RtlBridge.lean`](Wirelingo/RtlBridge.lean), and [`Wirelingo/RtlTraceProofs.lean`](Wirelingo/RtlTraceProofs.lean) (see [Machine-Extracted SystemVerilog RTL ≡ Lean 4 ISA Bridge](#machine-extracted-systemverilog-rtl--lean-4-isa-bridge)) bridge that specification directly to Yosys-extracted shipping **`ttihp27a` `3`-core / `3`-bank / `8`-deep RTL** (`src/pe_core.sv`, `src/pe_chip.sv`). In addition, `check_uart_tx.py`, `check_pulse_teach.py`, and `check_protocols.py` differentially verify against `tools/pe/sim.py` in **both** `4c4b4f` and shipping `3c3b8f` geometries. Electrical pad models remain outside Lean.
- **Unconstrained by `EnvContract`** (universally quantified in the theorems):
  - All 256 byte values (`0x00..0xFF`), all 4 cores (`coreIdx < 4`), all 32 pin indices (`txPin < 32`).
  - All legal dividers (`1 ≤ divInt < 65536`, `divFrac < 256`) and all 256 initial fractional accumulator phases (`f0 < 256`).
  - Arbitrary concurrent pin writes from other cores (`env.otherPinWrites`) — ruled non-interfering via `PinOwnership.owner_selected_update` / `owner_no_write_retains`.
  - Arbitrary `env.hostPush` schedules during a frame (including empty FIFO or refill during transmission).

### Proved Theorems in `Wirelingo/UartTx.lean` (15 Theorems)

| Theorem | What It Establishes |
| --- | --- |
| `ownerAt_uniformOwnerWord` | Uniform pin-owner word assigns every pin `0..31` to `coreIdx < 4`. |
| `uart_tx_decode_words` | Exact raw-word decoding for all 4 relocated instructions across all 4 cores. |
| `uart_tx_cert_accepted` | `checkCert (uartTxCert coreIdx txPin divInt divFrac) = .ok ()` parametrically for all cores, TX pins, and legal integer/fractional dividers. |
| `uart_tx_frame_deadline` | Finite deadline with progress (`start → stop.enter` first occurrence in `[tickToClkMin 72, tickToClkMax 72]`) directly via `cert_sound`. |
| `uart_tx_stalled_pull_drives_high` | Stalled `pull block side 1 [7]` on empty FIFO drives `observedTxPin = true` via side-set while retaining `pc = base, dcnt = 0, stalled = true`. |
| `uart_tx_completed_pull_reaches_start` | Non-empty `pull block` pops one word into `osr`, holds TX=`1` for 8 ticks, and reaches `start`. |
| `uart_tx_stop_window_any_fifo` | Stop bit holds TX=`1` across all 8 ticks regardless of whether TX FIFO is empty or populated (and regardless of concurrent host pushes). |
| `quietEnv_satisfies_contract` | Concrete constructive environment satisfying `EnvContract`. |
| `uart_tx_start_reachable_direct` | **Non-vacuity witness #1**: from cold reset with a preloaded TX FIFO word, `start` is reached at `tickClock divInt divFrac 0 8` with `osr = word % 2^32`. |
| `uart_tx_start_reachable_after_idle_stall` | **Non-vacuity witness #2**: from cold reset with an empty FIFO and `pinOut = 0`, stalled `pull block` drives TX=`1` via side-set; after a host push, `start` is reached with TX=`1` held throughout. |
| `uart_tx_waveform_all_256_bytes` | Across **all 256 byte values (`0x00..0xFF`)**, all legal dividers, and all 256 phases: exact TX pin level on **every single clock** of all 10 8-tick windows (start bit `0`, LSB-first `b0..b7`, stop bit `1`), exact `[L(8), U(8)]` clock span per window, and exact first occurrence of `stop.enter` in `[L(72), U(72)]`. |
| `uart_tx_no_interior_transition_special_bytes` | Explicit zero-interior-transition corollaries for consecutive identical bits: `0x00` (continuous `0` across 72 ticks of start + 8 zero bits), `0xFF` (continuous `1` across 72 ticks of 8 one bits + stop bit), and `0x0F` (continuous `1` across `b0..b3`, continuous `0` across `b4..b7`). |
| `uart_tx_back_to_back_next_start` | With next word queued by tick 72, next `start` occurs at `tickClock ... 80 ∈ [L(80), U(80)]` with the next word in `osr`. |
| `uart_tx_empty_reaches_idle_ready` | With TX FIFO empty at tick 72 and no further push, core enters idle-ready (`pc = base, dcnt = 0, stalled = true, halted = false, fault = false`) and holds TX=`1` for all `k ≥ 1` idle ticks. |
| `uart_tx_nominal_115200_tight_bounds` | Exact tightness witnesses for nominal 115200 baud @ 48 MHz (`CLKDIV = 52 + 21/256`): `[416, 417]` clk/bit, `[3749, 3750]` clk/frame, `[4166, 4167]` clk/byte+stop, attained at `f0 = 0` and `f0 = 255`. |

---

## Machine-Extracted SystemVerilog RTL ≡ Lean 4 ISA Bridge

Without modifying a single line of frozen shipping `src/` (`854166a2…`), **all 9 of 9 (`100%`) frozen SystemVerilog/Verilog RTL files** (`src/pe_core.sv`, `src/pe_chip.sv`, `src/pe_cg.sv`, `src/pe_fifo.sv`, `src/pe_fifos.sv`, `src/pe_imem.sv`, `src/pe_hostport.sv`, `src/pe_line.sv`, `src/project.v`) are extracted into Lean 4 as word-level `BitVec` circuits at shipping geometry (`NCORES = 3, NBANKS = 3, FIFO_LOG2 = 3`), lifting the unmodified certificate checkers, whole-program `pulse_teach`, full `2^32` ISA v0.3 semantics, and every peripheral/top-wrapper module directly onto extracted silicon RTL:

1. **Deterministic word-level core/chip extraction ([`extract_rtl_lean.py`](extract_rtl_lean.py) → [`Wirelingo/RtlExtracted.lean`](Wirelingo/RtlExtracted.lean), `2,891` lines):** runs Yosys + `read_slang` on frozen shipping SystemVerilog (keeping native `$bmux`; blackboxing `pe_fifos` for the standalone core slice), emits `rtlCore0Step` (`767` cells), `rtlCore1Step` (`743` cells), `rtlCore2Step` (`743` cells), `rtlChipPinStep` (`337` cells), and embeds SHA-256 digests of `src/*.sv` (`--check` verifies exact reproducibility). Cross-checked by [`check_rtl_bridge_smt.py`](check_rtl_bridge_smt.py) across all **90 output vectors** (`27 × 3` core + `9` chip pin) against native Yosys `write_smt2` (without `pmuxtree`/`-mux_undef`, with adversarial `setundef -anyseq` X-bits) using `bitwuzla` and `boolector`: **`8/8 UNSAT`**.
2. **Single-cycle phase-clean refinement ([`Wirelingo/RtlBridge.lean`](Wirelingo/RtlBridge.lean), [`RtlBridgeAudit.lean`](RtlBridgeAudit.lean), 16 public theorems: `6` std + `10` LRAT):** proves `rtlCore{0,1,2}_reset_exact` and `rtlCore{0,1,2}_exec_all_words` (`[propext, Quot.sound]` only), plus `rtlCore{0,1,2}_refines_bvStep` (all 21 outputs × all `2^32` words satisfying `bvIsPhaseCleanWord`, including arbitrary concurrent host `TXF` pushes at `bus_off = 0x10` and `fetch_addr == next_pc`), `rtlCore{0,1,2}_noexec_all_words`, `rtlChip_pinOut_bit_exact`, `rtlChip_nextPinOut_exact`, `rtlChip_opendrain_safe`, and `rtlChip_pad_matches_pinOut` via `bv_decide` (CaDiCaL untrusted; every UNSAT proof verified by Lean 4.28's compiled LRAT checker).
3. **Unbounded multi-cycle trace bisimulation & lifted checkers ([`Wirelingo/RtlTraceProofs.lean`](Wirelingo/RtlTraceProofs.lean), [`RtlTraceAudit.lean`](RtlTraceAudit.lean), 9 public theorems: `2` std + `7` LRAT):** proves `absEnv_satisfies_contract`, `rtl_exec_eq_evalCycle_exec`, `rtlObservedPad_eq_observedTxPin`, `rtl_noexec_step_eq`, `rtl_step_bisim`, `rtl_runCycles_bisim`, **`rtl_cert_sound`**, **`rtl_phase_cert_sound`**, and **`rtl_pulse_reply_cert_sound`** with 1-cycle registered IMEM pre-fetch and arbitrary `cfg.fifoDepth` (including shipping `fifoDepth = 8`).
4. **Standalone 256-byte `uart_tx` waveform on extracted RTL ([`Wirelingo/RtlUartTx.lean`](Wirelingo/RtlUartTx.lean), [`RtlUartTxAudit.lean`](RtlUartTxAudit.lean), 6 public theorems: `2` std + `4` LRAT):** composes `uart_tx_waveform_all_256_bytes` with `rtl_runCycles_bisim` to prove **`rtl_uart_tx_waveform_all_256_bytes_any_depth`** and **`rtl_uart_tx_waveform_all_256_bytes_silicon`** (exact glitch-free 8N1 waveform across all 256 byte values `0x00..0xFF`, all legal integer/fractional dividers, and all 256 fractional phases), plus both cold-reset reachability witnesses (`rtl_uart_tx_start_reachable_direct`, `rtl_uart_tx_start_reachable_after_idle_stall`).
5. **Latch FIFOs pulled inside Lean 4 — zero `pe_fifos` blackbox cut ([`extract_fifo_lean.py`](extract_fifo_lean.py) → [`Wirelingo/RtlFifoExtracted.lean`](Wirelingo/RtlFifoExtracted.lean) `230` lines; [`Wirelingo/RtlFifoBridge.lean`](Wirelingo/RtlFifoBridge.lean) + [`RtlFifoBridgeAudit.lean`](RtlFifoBridgeAudit.lean), 14 public theorems: `2` std + `12` LRAT):** extracts `src/pe_cg.sv` (`1` cell), `pe_latch_32` (`1` cell), `src/pe_fifo.sv` depth-8 (`34` cells), and `src/pe_fifos.sv` depth-8 (`13` cells). Cross-checked by [`check_fifo_bridge_smt.py`](check_fifo_bridge_smt.py) across `46` output vectors with adversarial X-bits: **`8/8 UNSAT`** in `verify.sh` (`bitwuzla` + `boolector`, `0.3s`; **`12/12 UNSAT`** with optional `cvc5`). Proves exact 2-phase latch cycle refinement to `List (BitVec 32)` (including push-while-full drop and joined 16-word `FJOIN_TX` queue mode) and eliminates the `pe_fifos` cut completely via **`rtlFullChip_step_bisim`**, **`rtlFullChip_runCycles_bisim`**, **`rtlFullChip_phase_cert_sound`**, **`rtlFullChip_pulse_reply_cert_sound`**, and **`rtlFullChip_uart_tx_waveform_all_256_bytes`**.
6. **Full ISA v0.3 SV→Lean 4 bridge across ALL `2^32` encodings ([`extract_full_isa_lean.py`](extract_full_isa_lean.py) → [`Wirelingo/RtlFullCoreExtracted.lean`](Wirelingo/RtlFullCoreExtracted.lean) `3,618` lines; [`Wirelingo/RtlFullIsa.lean`](Wirelingo/RtlFullIsa.lean) + [`RtlFullIsaAudit.lean`](RtlFullIsaAudit.lean), 11 public theorems: `11` LRAT):** extracts **all 89 output vectors per core** (`pe_core_0=1105`, `pe_core_1=1053`, `pe_core_2=1053` cells — all `31` arch flops, `crc_poly_hi`, `7` `pe_cg` clock-gate enables `cfg_cg_en0..6`, `25` clock-gated config flops, `18` primary outputs incl. `crc_eff`, and `7` `pe_fifos` ports; **zero unextracted state in `src/pe_core.sv`**). Cross-checked by [`check_full_isa_smt.py`](check_full_isa_smt.py): **`6/6 UNSAT`** (`267/267` outputs across `bitwuzla` + `boolector`, adversarial X-bits, `38.0s`). Proves `rtlFullCore0_exact` (sole hypothesis `line_k ≤ 32`, discharged explicitly in `formal/line_props.sv`), unconditional `rtlFullCore1_exact` & `rtlFullCore2_exact`, `rtlFullCore_exact`, **`rtlFullCore_retimed_crc_exact`** (1-cycle retimed CRC feedback ≡ immediate MSB-first LFSR across all 32 widths and `2^32` polynomials), `rtlFullCore_res_n_inv`, `rtlFullCore_tbl_pend_landing`, `rtlFullCore_no_side_effects_when_idle`, `rtlFullCore_halt_exact`, `rtlFullCore_cmpw_exact`, and **`rtlFullCore_wait_level_timeout_exact`** (direct link to `PulseTeachFull.stepTick`) across 30 `bv_decide` output cones (`10` cones × `3` cores).
7. **Remaining 4 RTL files + full `pe_chip` MMIO/fabric — 9/9 (`100%`) of frozen `src/` inside Lean 4 ([`extract_periph_lean.py`](extract_periph_lean.py) → [`Wirelingo/RtlPeriphExtracted.lean`](Wirelingo/RtlPeriphExtracted.lean), `2,004` lines, `252` outputs; [`check_periph_bridge_smt.py`](check_periph_bridge_smt.py) `10/10 UNSAT` in `9.8 s`; optional `cvc5` `4/5 UNSAT`, `pe_chip_full` 180 s timeout):**
   - [`Wirelingo/RtlTopImemBridge.lean`](Wirelingo/RtlTopImemBridge.lean) (`11` public: `4` std + `7` LRAT, `8` priv): exact refinement of `src/project.v` (`rtlTop_exact` & `rtlTop_ena_irrelevant` purely on `[propext, Quot.sound]`, quad-read `io_oe` mux isolation, 2-flop async-assert / sync-deassert `rst_s`), `src/pe_imem.sv` (`rtlImem_exact` & `rtlImem_bank_isolation` purely on standard axioms across all `46` pins of the `3 × RM_IHPSG13_1P_256x32_c2_bm_bist` SRAM macros, BIST tie-offs, absent bank 3 = `0`), **full `src/pe_chip.sv` MMIO & inter-core fabric** (`99` outs: `ID = 0x50453303`, 1-cycle-delayed `CTRL`, `FLAGS`, `V0..V7`, `SYNC_BYPASS`, `OD_MASK`, `HOSTCFG.QUAD_EN`, `gcfg_cg_en0..3`, negedge `rx_n1`, absent Core 3 = `0`, open-drain safety, all submodule routing), and `rtlTop_physical_pads_eq_pinOut`.
   - [`Wirelingo/RtlHostportBridge.lean`](Wirelingo/RtlHostportBridge.lean) (`10` public: `2` std + `8` LRAT, `2` priv): complete refinement of `src/pe_hostport.sv` across all **3 clock domains** (`posedge sck`, `negedge sck`, `posedge clk`, all `39` async-reset flops + `io_out`/`io_oe` = `41` outs), plus `rtlHostport_io_oe_safe`, `rtlHostport_quad_cmd_gated`, `rtlHostport_bus_onehot`, `rtlHostport_cs_preserves_holds`, and inductive `rtlHostport_outstanding_inv` (matching `src/pe_hostport.sv:264-267`).
   - [`Wirelingo/RtlLineBridge.lean`](Wirelingo/RtlLineBridge.lean) (`8` public: `1` std + `7` LRAT, `4` priv): complete refinement of `src/pe_line.sv` (`38` flops + `9` comb outputs = `47` outs across NRZ/NRZI/Manchester, bit stuffing, USB EOP, fractional TX divider, 21-bit signed CDR), inductive `rtlLine_queue_bounds_inv`, 21-vs-23-bit `rtlLine_manch_cdr_nowrap` (`Q_LO = -720720 ≤ q ≤ 262208 = Q_HI`), `rtlLine_nrz_rload_lt_half_p`, `rtlLine_in_k_le_32`, and **`rtlCore0_with_line_unconditional`** (discharging Core 0's sole `line_k ≤ 32` assumption directly inside Lean 4!).
8. **Whole-program `pulse_teach` multi-cycle RTL composition ([`Wirelingo/RtlPulseTeachFull.lean`](Wirelingo/RtlPulseTeachFull.lean), `26` public: `4` std + `22` inherited LRAT, `70` priv, zero new `bv_decide` calls):** stitches `PulseTeachFull` directly onto `rtlFullCoreStep` + `rtlChipPinStep` + 1-cycle registered IMEM pre-fetch across all legal integer/fractional dividers and all 256 fractional phases (`rtl_pulse_full_prefix_silent`, `rtl_pulse_full_accept_and_reply`).
9. **Dual-frontend SystemVerilog parser equivalence ([`check_frontend_equiv.py`](check_frontend_equiv.py)):** proves Yosys's native `read_verilog -sv` agrees bit-for-bit with `read_slang` across **all 9 frozen `src/` files** (**13/13** parameterized targets `EQUIVALENT`, **`26/26 UNSAT`** across `bitwuzla` + `boolector` with adversarial `setundef -anyseq`, `65.0 s`; optional `cvc5` spot check passes `6/7` targets with `pe_hostport` hitting the 45 s timeout vs `1.04 s` in `bitwuzla`+`boolector`). Eliminates single-parser (`slang`) risk from the TCB.
10. **Planted RTL mutant negative controls (`RUN_RTL_BRIDGE_NEG=1`, 20 controls):**
    - [`check_rtl_bridge_neg.py`](check_rtl_bridge_neg.py) (**6 dual-layer controls**): confirms all 6 baseline certified firmwares + 4 live `pulse_teach` reply phases (`82` words) satisfy `isMovSrcCleanWord`, and catches **6/6** single-line mutants in `src/pe_core.sv` and `src/pe_chip.sv` by **both** `check_rtl_bridge_smt.py` (`SAT`) and Lean 4 `bv_decide`.
    - [`check_full_isa_neg.py`](check_full_isa_neg.py) (**7 controls**): kills **6/6** 1-bit flip SMT mutants on `rtlFullCore0Step` (`next_tcnt`, `next_lr`, `crc_eff`, `bus_rdata`, `line_take`, `cfg_cg_en3`, `bitwuzla=sat`) plus **1/1** Lean kernel `bv_decide` mutant (`lean_bad_cmpw_ule`).
    - [`check_periph_bridge_neg.py`](check_periph_bridge_neg.py) (**7 controls**): kills **6/6** 1-bit flip SMT mutants across all 5 modules of `RtlPeriphExtracted.lean` (`project_uo_out_flip`, `imem_sram1_wen_flip`, `hostport_io_oe_flip`, `hostport_outst_flip`, `line_cdr_q_flip`, `chip_full_rdata_flip`) plus **1/1** Lean kernel `bv_decide` mutant (`lean_bad_hostport_io_oe`).

```sh
# Cross-check all 4 extracted Lean RTL modules + dual SV frontend (bitwuzla + boolector, 58/58 UNSAT):
python3 formal/lean/check_rtl_bridge_smt.py
python3 formal/lean/check_fifo_bridge_smt.py          # --solvers bitwuzla,boolector,cvc5 for 12/12
python3 formal/lean/check_full_isa_smt.py
python3 formal/lean/check_periph_bridge_smt.py        # 10/10 UNSAT (optional cvc5: 4/5)
python3 formal/lean/check_frontend_equiv.py

# Run all 20 SV->Lean mutant negative controls:
python3 formal/lean/check_rtl_bridge_neg.py           # 6/6 dual-layer (~158 s)
python3 formal/lean/check_full_isa_neg.py             # 7/7 full-ISA (~7 s)
python3 formal/lean/check_periph_bridge_neg.py        # 7/7 periph/top/chip-full (~3 s)
```

---

## Complete Lean Module & Axiom Audit Coverage

Every module below is compiled with `-DwarningAsError=true` and audited by [`audit_axioms.py`](audit_axioms.py), which enforces that every public `theorem` declaration appears in `#print axioms` output with **0 `sorryAx`**. All **11 original modules (152 theorems)** plus **`PulseTeachFull` (21 theorems)** remain strictly restricted to standard Lean foundations (`propext`, `Classical.choice`, `Quot.sound`). The nine SV→Lean bridge theorem modules pass `--allow-bv-decide`, permitting Lean 4.28's verified LRAT reflection axioms (`Lean.ofReduceBool`, `Lean.trustCompiler`) alongside standard foundations (`23` of the `111` bridge theorems still use standard foundations only):

| Module | Audit File | Public Theorems | Private Lemmas | Axiom Profile | Scope |
| --- | --- | ---: | ---: | --- | --- |
| [`Wirelingo/Wait.lean`](Wirelingo/Wait.lean) | [`Audit.lean`](Audit.lean) | 15 | 0 | Standard | Resolved-condition `WAIT` attempt, timeout priority, budget/wrap |
| [`Wirelingo/Event.lean`](Wirelingo/Event.lean) | [`EventAudit.lean`](EventAudit.lean) | 15 | 0 | Standard | Sticky edge/`DIFF` event tracker and `WAIT` composition |
| [`Wirelingo/Gating.lean`](Wirelingo/Gating.lean) | [`GatingAudit.lean`](GatingAudit.lean) | 16 | 0 | Standard | Fractional clock divider carry/reload and closed execution gate |
| [`Wirelingo/RtlGating.lean`](Wirelingo/RtlGating.lean) | [`RtlGatingAudit.lean`](RtlGatingAudit.lean) | 4 | 0 | Standard | One-step bit-width arithmetic equivalence for RTL gating |
| [`Wirelingo/SideSet.lean`](Wirelingo/SideSet.lean) | [`SideSetAudit.lean`](SideSetAudit.lean) | 7 | 0 | Standard | Per-pin side-set mask/value, optional suppression, stalled-attempt side-set |
| [`Wirelingo/PinOwnership.lean`](Wirelingo/PinOwnership.lean) | [`PinOwnershipAudit.lean`](PinOwnershipAudit.lean) | 6 | 0 | Standard | 4-core registered per-pin ownership, noninterference, direct `POUT` priority |
| [`Wirelingo/RxAutopush.lean`](Wirelingo/RxAutopush.lean) | [`RxAutopushAudit.lean`](RxAutopushAudit.lean) | 13 | 0 | Standard | `IN8`/autopush32 + `UART-IN1`/partial-`PUSH` preservation & resume |
| [`Wirelingo/DeadlineCert.lean`](Wirelingo/DeadlineCert.lean) | [`DeadlineCertAudit.lean`](DeadlineCertAudit.lean) | 28 | 26 | Standard | Raw 32-bit decode, cycle semantics, `checkCert`/`cert_sound`, multi-protocol `checkPhaseCert`/`phase_cert_sound` |
| [`Wirelingo/UartTx.lean`](Wirelingo/UartTx.lean) | [`UartTxAudit.lean`](UartTxAudit.lean) | 15 | 6 | Standard | Exact `uart_tx.pasm` reachability, deadline, 256-byte waveform, idle-ready, tightness |
| [`Wirelingo/PulseTeachCert.lean`](Wirelingo/PulseTeachCert.lean) | [`PulseTeachCertAudit.lean`](PulseTeachCertAudit.lean) | 13 | 7 | Standard | Arbitrary-seed `pulse_teach` reply-pulse waveform, pin/polarity & timing soundness (`pulse_reply_cert_sound`) |
| [`Wirelingo/Pareto.lean`](Wirelingo/Pareto.lean) | [`ParetoAudit.lean`](ParetoAudit.lean) | 20 | 0 | Standard | Measured 8×4 `ttihp27a` physical/architectural feasibility model, exact 2-point Pareto frontier, strict dominance over prior builds, and pad-uncapped undominatedness |
| [`Wirelingo/PulseTeachFull.lean`](Wirelingo/PulseTeachFull.lean) | [`PulseTeachFullAudit.lean`](PulseTeachFullAudit.lean) | 21 | 36 | Standard | Whole-program `pulse_teach` idle qualification, interval match (incl. mod-`2^16` `tcnt` wrap & `CMPW`), turnaround, strict silence on invalid, and reply waveform |
| [`Wirelingo/RtlExtracted.lean`](Wirelingo/RtlExtracted.lean) | [`check_rtl_bridge_smt.py`](check_rtl_bridge_smt.py) | 0 | 0 | Dual-SMT (`8/8 UNSAT`) | Machine-extracted word-level `BitVec` RTL circuits for `pe_core` (`IDX=0,1,2`) and `pe_chip` (`NCORES=3`, `90` outs) |
| [`Wirelingo/RtlBridge.lean`](Wirelingo/RtlBridge.lean) | [`RtlBridgeAudit.lean`](RtlBridgeAudit.lean) | 16 | 1 | `6` std · `10` LRAT | Single-cycle `bv_decide` LRAT refinement of extracted `src/pe_core.sv` & `src/pe_chip.sv` (`2^32` words) |
| [`Wirelingo/RtlTraceProofs.lean`](Wirelingo/RtlTraceProofs.lean) | [`RtlTraceAudit.lean`](RtlTraceAudit.lean) | 9 | 52 | `2` std · `7` LRAT | Multi-cycle extracted-RTL trace bisimulation & lifted `rtl_cert_sound`, `rtl_phase_cert_sound`, `rtl_pulse_reply_cert_sound` |
| [`Wirelingo/RtlUartTx.lean`](Wirelingo/RtlUartTx.lean) | [`RtlUartTxAudit.lean`](RtlUartTxAudit.lean) | 6 | 15 | `2` std · `4` LRAT | Standalone 256-byte `uart_tx` 8N1 waveform theorem + cold-reset reachability directly on extracted silicon RTL |
| [`Wirelingo/RtlFifoExtracted.lean`](Wirelingo/RtlFifoExtracted.lean) | [`check_fifo_bridge_smt.py`](check_fifo_bridge_smt.py) | 0 | 0 | Dual-SMT (`8/8`, `12/12` w/ `cvc5`) | Machine-extracted `pe_cg`, `pe_latch_32`, depth-8 `pe_fifo`, and `pe_fifos` (`46` outs) |
| [`Wirelingo/RtlFifoBridge.lean`](Wirelingo/RtlFifoBridge.lean) | [`RtlFifoBridgeAudit.lean`](RtlFifoBridgeAudit.lean) | 14 | 23 | `2` std · `12` LRAT | 2-phase latch FIFO refinement (`FJOIN_TX` 16-word + full-drop) & `rtlFullChip_*` (zero `pe_fifos` blackbox cut) |
| [`Wirelingo/RtlFullCoreExtracted.lean`](Wirelingo/RtlFullCoreExtracted.lean) | [`check_full_isa_smt.py`](check_full_isa_smt.py) | 0 | 0 | Dual-SMT (`6/6 UNSAT`) | Complete `src/pe_core.sv` extraction (`IDX=0,1,2`, `89×3 = 267` outs, zero unextracted state) |
| [`Wirelingo/RtlFullIsa.lean`](Wirelingo/RtlFullIsa.lean) | [`RtlFullIsaAudit.lean`](RtlFullIsaAudit.lean) | 11 | 36 | `0` std · `11` LRAT | Full ISA v0.3 single-cycle exactness across all `2^32` encodings, retimed CRC, `M_TBL`, `OP_WAIT`, `OP_HALT`, `CMPW`, `cfg_cg_en0..6` |
| [`Wirelingo/RtlPulseTeachFull.lean`](Wirelingo/RtlPulseTeachFull.lean) | [`RtlPulseTeachFullAudit.lean`](RtlPulseTeachFullAudit.lean) | 26 | 70 | `4` std · `22` LRAT | Unbounded multi-cycle composition of `PulseTeachFull` onto extracted `pe_core` + `pe_chip` + registered IMEM across all legal fractional dividers & 256 phases |
| [`Wirelingo/RtlPeriphExtracted.lean`](Wirelingo/RtlPeriphExtracted.lean) | [`check_periph_bridge_smt.py`](check_periph_bridge_smt.py) | 0 | 0 | Dual-SMT (`10/10 UNSAT`) | Extracted `project.v` (`19`), `pe_imem.sv` (`46`), `pe_hostport.sv` (`41`), `pe_line.sv` (`47`), & full `pe_chip.sv` (`99` outs = `252` total; optional `cvc5` `4/5`) |
| [`Wirelingo/RtlTopImemBridge.lean`](Wirelingo/RtlTopImemBridge.lean) | [`RtlTopImemAudit.lean`](RtlTopImemAudit.lean) | 11 | 8 | `4` std · `7` LRAT | Exact `project.v` wrapper, `pe_imem` 3×256×32 bank isolation (std axioms), full `pe_chip` MMIO/fabric (`ID=0x50453303`, `V0..V7`, `F0..F7`, `rx_n1`, `OD_MASK`), pad seam |
| [`Wirelingo/RtlHostportBridge.lean`](Wirelingo/RtlHostportBridge.lean) | [`RtlHostportAudit.lean`](RtlHostportAudit.lean) | 10 | 2 | `2` std · `8` LRAT | Exact `pe_hostport.sv` across 3 clock domains (`39` flops), `io_oe` safety, `quad_en` gate, bus one-hot, `cs_n` hold preservation, inductive `outstanding` invariant |
| [`Wirelingo/RtlLineBridge.lean`](Wirelingo/RtlLineBridge.lean) | [`RtlLineAudit.lean`](RtlLineAudit.lean) | 8 | 4 | `1` std · `7` LRAT | Exact `pe_line.sv` TX/RX/21-bit CDR (`47` outs), queue bounds, 21-vs-23-bit CDR no-wrap, & in-Lean `line_k ≤ 32` discharge (`rtlCore0_with_line_unconditional`) |
| **Total** | | **284** | **286** | **`196` std · `88` LRAT** | **0 `sorryAx`; `-DwarningAsError=true`; `58/58 UNSAT` dual-SMT** |

---

## Automated Negative Controls

`verify.sh` verifies **86 failing negative controls** across seven scripts by default (plus **20 SV→Lean RTL mutant controls** when `RUN_RTL_BRIDGE_NEG=1`, **106 total**; none modifying checked-in files):

- **[`check_negative_controls.py`](check_negative_controls.py) (4 controls for `WAIT`)**:
  - Lean mutations in disposable `/tmp` copies: `timeout-priority`, `lost-decrement`, `admitted-proof` (`sorry`).
  - Python cycle-model mutant: `Python model timeout-priority`.
- **[`check_uart_tx.py`](check_uart_tx.py) (19 controls for `DeadlineCert` / `UartTx`)**:
  - **1-tick delay errors (3)**: `1tick_delay_jmp`, `1tick_delay_ldi`, and Lean kernel mutation `lean_1tick_delay_error`.
  - **Forged loop bound / non-terminating loop / bypassed end / excluded opcodes (9)**: `forged_loop_bound`, `nonterminating_jmp_reg`, `nonterminating_jmp_uncond`, `wrong_flat_measure`, `bypassed_end_wrap`, `excluded_table_read`, `excluded_halt`, `excluded_wait`, `tx_pin_not_owned`.
  - **Wrong divider phase/carry or off-by-1 clock bounds (6)**: `dropped_frac_carry`, `off_by_1_max_clk`, `off_by_1_min_clk`, `illegal_div_int_zero`, `illegal_div_frac_256`, and Lean kernel mutation `lean_dropped_divider_carry`.
  - **Admitted proof (1)**: `lean_admitted_sorry`.
- **[`check_pulse_teach.py`](check_pulse_teach.py) (20 controls for `pulse_teach` synthesized firmware)**:
  - **Word & delay tampering (4)**: `off_by_1_word_ldi_phase`, `off_by_1_word_ldi_wave`, `wrong_delay_slot_phase`, `wrong_delay_slot_wave`.
  - **Pin mask & polarity tampering (3)**: `wrong_pin_mask_wave` (mutating `pin REPLY, hi` to another pin), `inverted_pin_polarity_wave` (`hi -> lo`), `wrong_end_pin_polarity_wave` (final `lo -> hi`).
  - **Ranking measure, infinite loops & register bounds (6)**: `broken_flat_ranking_measure`, `infinite_loop_jmp_reg_phase`, `infinite_loop_jmp_reg_wave`, `infinite_loop_jmp_uncond_phase`, `forged_loop_bound_phase`, `loop_register_mismatch_wave`.
  - **Clock bounds, ownership, excluded opcodes & Lean `sorry` (7)**: `off_by_1_max_clk_phase`, `off_by_1_max_clk_wave`, `off_by_1_min_clk_wave`, `reply_pin_not_owned_phase`, `reply_pin_not_owned_wave`, `injected_wait_in_reply_phase`, and Lean kernel mutation `lean_admitted_sorry_pulse_reply`.
- **[`check_protocols.py`](check_protocols.py) (13 controls across `dshot600`, `i2s_tx`, `ws2812`, `spi_master`)**:
  - **DShot600 (5)**: `dshot600_1tick_zero_branch_delay`, `dshot600_1tick_gap_mismatch`, `dshot600_infinite_bit_loop`, `dshot600_off_by_1_frac_50mhz`, `dshot600_pin_not_owned`.
  - **I2S TX (3)**: `i2s_1tick_right_loop_count`, `i2s_blocking_pull_inside_frame`, `i2s_off_by_1_frac_50mhz`.
  - **WS2812 (2)**: `ws2812_1tick_one_branch_delay`, `ws2812_attempt_start_with_autopull` (rejecting potentially stalling `autopull` on `.attempt`).
  - **SPI Master (2)**: `spi_complete_end_on_in_pins` (rejecting RXF-dependent `.complete` on `in pins, 1`), `spi_1tick_sck_low_delay`.
  - **Admitted proof (1)**: `lean_admitted_sorry_phase_cert` (Lean kernel rejection under `-DwarningAsError=true`).
- **[`check_wlcc_cert.py`](check_wlcc_cert.py) (4 controls for OCaml `wlcc` -> Lean `protocol_cert_check` bridge across all 6 committed `.cert.json` files)**:
  - Tightened `claimedMaxClk` (`-1`, rejected), perturbed `uart_tx` JMP condition bit (`word[3] ^ (1 << 16)`, rejected), non-canonical 33-bit instruction word (`word[0] + 2^32`, rejected with `PARSE_ERROR` by `ProtocolCertMain.lean`'s 32-bit word range check), and perturbed `dshot600` `PHASE_CERT` delay word (`word[23] - (1 << 18)`, rejected).
- **[`check_demo_certs.py`](check_demo_certs.py) (12 controls across `egress_spi`, `bmc8_tx`, `swd_probe`, `dmx512_tx`)**:
  - Tampered delay slots, loop counts, tight clock bounds, pin ownership, and injected blocking/excluded instructions rejected across all 4 shipped demos.
- **[`check_pulse_teach_full.py`](check_pulse_teach_full.py) (14 controls for whole-program `pulse_teach` recognition + silence + reply)**:
  - Tampered prefix/idle/interval/turnaround bounds, `CMP`/`CMPW` immediates, `hi > 65520` wraparound-aliasing rejection, injected prefix reply-pin writes, corrupted reply words, and non-canonical 33-bit words rejected by `pulse_full_cert_check`.
- **Optional `RUN_RTL_BRIDGE_NEG=1` (+20 SV→Lean RTL mutant controls)**:
  - [`check_rtl_bridge_neg.py`](check_rtl_bridge_neg.py): `6/6` planted single-line RTL mutants in `pe_core.sv` / `pe_chip.sv` caught by **both** `check_rtl_bridge_smt.py` (`SAT`) and Lean `bv_decide`.
  - [`check_full_isa_neg.py`](check_full_isa_neg.py): `6/6` 1-bit flip SMT mutants on `rtlFullCore0Step` (`next_tcnt`, `next_lr`, `crc_eff`, `bus_rdata`, `line_take`, `cfg_cg_en3`) + `1/1` Lean kernel `bv_decide` mutant (`lean_bad_cmpw_ule`).
  - [`check_periph_bridge_neg.py`](check_periph_bridge_neg.py): `6/6` 1-bit flip SMT mutants across all 5 modules of `RtlPeriphExtracted.lean` (`project_uo_out_flip`, `imem_sram1_wen_flip`, `hostport_io_oe_flip`, `hostport_outst_flip`, `line_cdr_q_flip`, `chip_full_rdata_flip`) + `1/1` Lean kernel `bv_decide` mutant (`lean_bad_hostport_io_oe`).

---

## Honest Trusted Boundary

Zero `sorryAx` and clean `#print axioms` establish mathematical truth **inside Lean 4.28.0**. All 11 original modules (`152` theorems) plus `PulseTeachFull` (`21` theorems) plus `23` standard-foundation theorems in the SV→Lean bridge (**196/284 total**) use strictly `{propext, Classical.choice, Quot.sound}`. The thirteen SV→Lean bridge files (`4` extracted RTL files + `9` theorem modules, `111` additional theorems) formally connect Wirelingo's specifications directly to **all 9 of 9 (`100%`) frozen `src/` RTL files** (`pe_core.sv`, `pe_chip.sv`, `pe_cg.sv`, `pe_fifo.sv`, `pe_fifos.sv`, `pe_imem.sv`, `pe_hostport.sv`, `pe_line.sv`, `project.v`) at shipping geometry (`NCORES=3, NBANKS=3, FIFO_LOG2=3`), with the exact Trusted Computing Base below:

### What Is Formally Proved in Lean
- Soundness of the executable certificate checkers `checkCert` (`cert_sound`), `checkPhaseCert` (`phase_cert_sound`), and `checkPulseReplyCert` (`pulse_reply_cert_sound`) against the Lean operational semantics, **lifted onto unbounded multi-cycle traces of machine-extracted `src/pe_core.sv` + `src/pe_chip.sv`** (`rtl_cert_sound`, `rtl_phase_cert_sound`, `rtl_pulse_reply_cert_sound`) **and with extracted `src/pe_cg.sv` + `src/pe_fifo.sv` + `src/pe_fifos.sv` latch FIFOs wired directly in** (`rtlFullChip_*` — zero `pe_fifos` blackbox cut!).
- **Unbounded multi-cycle whole-program `pulse_teach` silicon RTL proof (`RtlPulseTeachFull`):** for every certificate accepted by `checkPulseFullCert` (`64/64` seeds & edge cases, short `CMP` & wide `CMPW imm16`), across **all** legal integer/fractional dividers and all 256 fractional phases, extracted `src/pe_core.sv` + `src/pe_chip.sv` + 1-cycle registered IMEM pre-fetch stays strictly silent during request recognition for any arbitrary input stream, rejects idle glitches / short / long (anti-aliased `hi ≤ 65520`) / timeout / turnaround glitches silently across `0xFFFF → 0x0000` `tcnt` wraparound, and emits the exact glitch-free reply-pulse waveform on valid requests (`rtl_pulse_full_prefix_silent`, `rtl_pulse_full_accept_and_reply`).
- **Complete single-cycle extraction & refinement of all 9/9 frozen `src/` RTL files:** `pe_core.sv` (`267` outs across all `2^32` encodings, unconditional Core 0 via `rtlCore0_with_line_unconditional`), `pe_chip.sv` (`99` outs full MMIO & inter-core fabric), `pe_cg.sv`/`pe_fifo.sv`/`pe_fifos.sv` (`46` outs), `pe_imem.sv` (`46` outs + 3×256×32 bank isolation on standard axioms), `pe_hostport.sv` (`41` outs across 3 clock domains + `io_oe`/one-hot/`outstanding` invariants), `pe_line.sv` (`47` outs + queue bounds + 21-vs-23-bit CDR no-wrap + `in_k ≤ 32`), and `project.v` (`19` outs + `ena` irrelevance + quad-read mux + 2-flop `rst_s` + top-level pad seam).
- Standalone 256-byte `uart_tx.pasm` 8N1 waveform theorem directly on extracted silicon RTL (`rtl_uart_tx_waveform_all_256_bytes_silicon`, `rtlFullChip_uart_tx_waveform_all_256_bytes`) plus cold-reset reachability, exact 72-tick progress, zero interior transitions, back-to-back framing, idle-ready retention, and 115200-baud tightness.
- Guaranteed termination and exact fractional-divider clock bounds for all certified deadlines across **10 shipped firmwares** (`uart_tx`, `dshot600`, `i2s_tx`, `ws2812`, `spi_master`, `spi_master_fast`, `egress_spi`, `bmc8_tx`, `swd_probe`, `dmx512_tx`).
- Within the explicit, receipt-calibrated 8×4 `ttihp27a` feasibility model (`Wirelingo/Pareto.lean`), strict Pareto dominance of `wirelingo_ttihp27a = (3, 3, 50, true)` over all earlier hardened Wirelingo builds, pad-capped and pad-uncapped Pareto undominatedness, and exact 2-point frontier characterization.

### Explicit Trusted Computing Base & Exclusions
- **Verified LRAT reflection (`88` of `284` theorems):** CaDiCaL is untrusted; every UNSAT proof produced by `bv_decide` is checked by Lean 4.28.0's compiled LRAT checker, introducing `Lean.ofReduceBool` and `Lean.trustCompiler` for `10` theorems in `RtlBridge`, `7` in `RtlTraceProofs`, `4` in `RtlUartTx`, `12` in `RtlFifoBridge`, `11` in `RtlFullIsa`, `22` in `RtlPulseTeachFull` (inherited — zero new `bv_decide` calls), `7` in `RtlTopImemBridge`, `8` in `RtlHostportBridge`, and `7` in `RtlLineBridge`. All `152` original theorems, all `21` `PulseTeachFull` theorems, and `23` bridge theorems (**196/284**) use only `{propext, Classical.choice, Quot.sound}`.
- **Dual-frontend elaboration & independent extraction check:** All four Python extractors (`extract_rtl_lean.py`, `extract_fifo_lean.py`, `extract_full_isa_lean.py`, `extract_periph_lean.py`) and Yosys `pmuxtree`/`-mux_undef`/`setundef -zero` are **removed** from the TCB by `check_rtl_bridge_smt.py` (`8/8 UNSAT`), `check_fifo_bridge_smt.py` (`8/8 UNSAT` default / `12/12` w/ `cvc5`), `check_full_isa_smt.py` (`6/6 UNSAT`), and `check_periph_bridge_smt.py` (`10/10 UNSAT` default; optional `cvc5` `4/5`, `pe_chip_full` 180 s timeout) against native `write_smt2` with adversarial `setundef -anyseq` X-bits (**`32/32 UNSAT`, `655` output vectors**). Single-parser (`slang`) risk is **discharged** across all 9 frozen `src/` files by `check_frontend_equiv.py` (`13/13` targets / `26/26 UNSAT`; optional `cvc5` `6/7`, `pe_hostport` 45 s timeout). Yosys's shared RTLIL/SMT backend remains in the TCB.
- **Vendor macros, inter-module composition & independent SymbiYosys cross-checks (`35/35 PASS`):**
  - All 9/9 frozen `src/` RTL files are now extracted and proved **inside Lean 4** (including `pe_cg`/`pe_fifo`/`pe_fifos`, `pe_imem`, `pe_hostport`, `pe_line`, full `pe_chip`, and `project.v`). The only remaining blackbox leaf cells are the **3 vendor IHP `RM_IHPSG13_1P_256x32_c2_bm_bist` single-port SRAM macros**, modeled as abstract `BitVec 8 → BitVec 32` registered-read banks (`sramStep`).
  - All module theorems are independently double-checked in SymbiYosys (`formal/Makefile`, `35/35 PASS` + `43/43` new RTL mutants): `core_isa.sby`, `chip_isolation.sby`, `top_wrapper.sby`, `line_equiv.sby`, `chip_mmio.sby`, `fifos.sby`, `hostport_ref.sby`, `hostport.sby`, `core.sby`, `line.sby`, `pe_cg_equiv.sby`. Note asynchronous CDC metastability between `sck` and `clk` in `pe_hostport` is abstracted to arbitrary clock-edge interleaving (analog metastability resolution lies outside digital logic).
  - Routed `ttihp27a` gate-level netlist equivalence: `formal/equiv/equiv_check.sh` (`10,754/10,754` points).
- **`MOV` source domain & multi-cycle trace scope:** `DeadlineCert` / `RtlTraceProofs` / `RtlFifoBridge` check phase-clean binaries (`isMovSrcCleanWord`, verified on all 10 shipped certified firmwares + 4 live `pulse_teach` reply phases); `RtlPulseTeachFull` additionally lifts `OP_WAIT` (unqualified level w/ timeout), `MOV TICKS`, `ALU sub/cmp`, and wide `CMPW imm16` across unbounded multi-cycle traces with arbitrary fractional dividers; `RtlFullIsa` proves single-cycle exactness across all `2^32` encodings (`OP_HALT`, `M_TBL`, `CALL`/`RET`, `IN`/`OUT LINE`, `side_pindir`, retimed CRC). Composing `pe_hostport` async multi-cycle SPI protocol transactions into one unified chip-level multi-cycle Lean theorem (beyond `hostport_ref.sby`) remains optional future work.
- **No global ASIC optimality claim (`Wirelingo/Pareto.lean`):** `Pareto.lean` proves exact mathematical consequences of its explicitly defined `Feasible8x4` / `Feasible8x4Uncapped` constraints calibrated to Wirelingo's measured 8×4 tile budget; it does not cover alternative SRAM macro geometries/rotations, smaller non-Wirelingo cores, or stripped-down ISAs.
- **No physical/analog timing sign-off:** Lean counts digital instruction ticks and synchronous project clocks, not pad propagation delay, slew rate, clock-source jitter, or SDF corner slacks. Wirelingo has not been fabricated.
- **Untrusted Python producers:** `tools/pe/timing.py`, `tools/pe/pulse_teach.py`, and the Python certificate builders in `check_uart_tx.py`, `check_pulse_teach.py`, `check_pulse_teach_full.py`, `check_protocols.py`, and `check_demo_certs.py` are not proved sound; a generated binary or certificate is trusted only because the Lean-verified checkers validate its raw 32-bit words.

### Independent Bridges to the Cycle Model, RTL, and Release Netlist
The manual Lean core semantics are independently cross-checked against the implemented chip through multiple layers:
1. **Python cycle-accurate golden model (`tools/pe/sim.py`)**:
   - `check_uart_tx.py` runs `sim.Chip` loaded via `tools/pe/host.py` with the exact `tools/pe/asm.py` output across **1,078 frames / 415,314 clocks** (539 frames / 207,657 clocks in each of `4c4b4f` and shipping `3c3b8f` geometries).
   - `check_pulse_teach.py` runs full 2-core `la_capture.pasm` -> `Exchange.from_capture` -> Core 1 `pulse_teach` replay on `20261126` and `879826646236892377` plus 6 fractional-divider boundary differential simulations across `4c4b4f` and `3c3b8f`.
   - `check_protocols.py` differentially simulates `dshot600`, `i2s_tx`, `ws2812`, `spi_master`, and `spi_master_fast` across exact and fractional dividers in both `4c4b4f` and `3c3b8f` geometries.
   - `check_model.py` checks 541,184 `WAIT` transitions against `sim.Core.step`.
2. **RTL lockstep & functional pin observations**:
   - `test/test_lockstep.py` checks cycle-by-cycle lockstep agreement between `tools/pe/sim.py` and the SystemVerilog RTL (`src/pe_chip.sv`).
   - `test/test.py` (`test_uart_tx`, `test_dshot`, `test_i2s`, `test_ws2812`, `test_spi`) and `test/test_sigrok.py` observe waveforms directly from RTL output pins.
   - `formal/core.sby` and `formal/fifos.sby` check RTL invariants via SymbiYosys.
   - [`docs/verification.md`](../../docs/verification.md) and [`formal/README.md`](../README.md) index the full SymbiYosys + Lean 4 property suite.
3. **Post-layout netlist & SDF timing**:
   - Gate-level netlist simulations and static timing / SDF observations are documented separately in [`docs/physical-limits.md`](../../docs/physical-limits.md) and [`evidence/v04-signoff-summary.json`](../../evidence/v04-signoff-summary.json).
