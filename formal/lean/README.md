# Formal Lean 4 Verification (`formal/lean/`)

This directory contains the Lean 4 (pinned to `leanprover/lean4:v4.28.0` via [`lean-toolchain`](lean-toolchain)) specifications, proofs, axiom audits, executable certificate checkers, differential cycle-model checks, and automated negative controls for Wirelingo's frozen `ttihp27a` core semantics, arbitrary-seed `pulse_teach` synthesized firmware, and six shipped protocol firmwares ([`uart_tx.pasm`](../../firmware/uart_tx.pasm), [`dshot600.pasm`](../../firmware/dshot600.pasm), [`i2s_tx.pasm`](../../firmware/i2s_tx.pasm), [`ws2812.pasm`](../../firmware/ws2812.pasm), [`spi_master.pasm`](../../firmware/spi_master.pasm), and [`spi_master_fast.pasm`](../../firmware/spi_master_fast.pasm)).

## Quick Start

From the repository root (with Lean 4.28.0 / Lake installed, e.g. under `$HOME/.elan/bin`):

```sh
bash formal/lean/verify.sh
```

`verify.sh` compiles all Lean modules and probe/checker executables with `-DwarningAsError=true`, audits `#print axioms` on every public `theorem` across all **11 Lean modules (152 public audited theorems + 39 private helper lemmas)** (rejecting `sorryAx` and any non-standard axiom), runs the `WAIT` differential check and negative controls, runs the `uart_tx.pasm` certification and 256-byte differential suite, certifies **27 diverse 64-bit seeds + 8 edge cases (62 live-synthesized `pulse_teach` reply phases)** with full pin-level waveform proofs once the core reaches reply entry under an idle/non-interfering host, certifies **5 additional shipped protocols across 19 certificates**, proves **20 mechanized 8×4 `ttihp27a` physical/architectural Pareto-frontier theorems** ([`Wirelingo/Pareto.lean`](Wirelingo/Pareto.lean), [`docs/pareto-frontier.md`](../../docs/pareto-frontier.md)), verifies all 6 committed OCaml `wlcc` certificates (4 core-0 protocol certs for `uart_tx`, `spi_master`, `ws2812`, `dshot600` plus 2 SDF-bank-placed certs for `spi_master` on core 2 and `dshot600` on core 1 via `check_wlcc_cert.py`), and verifies **60 automated failing negative controls**.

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
- **Model scope & geometry boundary**: The Lean transition system models a **4-core, 4-deep TX FIFO** (`fifoDepth = 4`) and proves the post-routing digital pin level `observedTxPin` (`Wirelingo/DeadlineCert.lean`) — it is a manually written Lean specification, not a Verilog-to-Lean RTL extraction or electrical pad model. The shipping `ttihp27a` chip has **3 cores, 3 banks, and 8-deep FIFOs** (`src/project.v`); `check_uart_tx.py`, `check_pulse_teach.py`, and `check_protocols.py` differentially verify against `tools/pe/sim.py` in **both** the 4-core/4-deep model geometry and the 3-core/3-bank/8-deep shipping geometry.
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

## Complete Lean Module & Axiom Audit Coverage

Every module below is compiled with `-DwarningAsError=true` and audited by [`audit_axioms.py`](audit_axioms.py), which enforces that every public `theorem` declaration appears in `#print axioms` output and depends **only** on standard Lean foundations (`propext`, `Classical.choice`, `Quot.sound`) with **0 `sorry`** (private helper lemmas invoked by public theorems are checked by Lean with `-DwarningAsError=true` and transitively audited via `#print axioms`):

| Module | Audit File | Public Theorems | Private Lemmas | Scope |
| --- | --- | ---: | ---: | --- |
| [`Wirelingo/Wait.lean`](Wirelingo/Wait.lean) | [`Audit.lean`](Audit.lean) | 15 | 0 | Resolved-condition `WAIT` attempt, timeout priority, budget/wrap |
| [`Wirelingo/Event.lean`](Wirelingo/Event.lean) | [`EventAudit.lean`](EventAudit.lean) | 15 | 0 | Sticky edge/`DIFF` event tracker and `WAIT` composition |
| [`Wirelingo/Gating.lean`](Wirelingo/Gating.lean) | [`GatingAudit.lean`](GatingAudit.lean) | 16 | 0 | Fractional clock divider carry/reload and closed execution gate |
| [`Wirelingo/RtlGating.lean`](Wirelingo/RtlGating.lean) | [`RtlGatingAudit.lean`](RtlGatingAudit.lean) | 4 | 0 | One-step bit-width arithmetic equivalence for RTL gating |
| [`Wirelingo/SideSet.lean`](Wirelingo/SideSet.lean) | [`SideSetAudit.lean`](SideSetAudit.lean) | 7 | 0 | Per-pin side-set mask/value, optional suppression, stalled-attempt side-set |
| [`Wirelingo/PinOwnership.lean`](Wirelingo/PinOwnership.lean) | [`PinOwnershipAudit.lean`](PinOwnershipAudit.lean) | 6 | 0 | 4-core registered per-pin ownership, noninterference, direct `POUT` priority |
| [`Wirelingo/RxAutopush.lean`](Wirelingo/RxAutopush.lean) | [`RxAutopushAudit.lean`](RxAutopushAudit.lean) | 13 | 0 | `IN8`/autopush32 + `UART-IN1`/partial-`PUSH` preservation & resume |
| [`Wirelingo/DeadlineCert.lean`](Wirelingo/DeadlineCert.lean) | [`DeadlineCertAudit.lean`](DeadlineCertAudit.lean) | 28 | 26 | Raw 32-bit decode, cycle semantics, `checkCert`/`cert_sound`, multi-protocol `checkPhaseCert`/`phase_cert_sound` |
| [`Wirelingo/UartTx.lean`](Wirelingo/UartTx.lean) | [`UartTxAudit.lean`](UartTxAudit.lean) | 15 | 6 | Exact `uart_tx.pasm` reachability, deadline, 256-byte waveform, idle-ready, tightness |
| [`Wirelingo/PulseTeachCert.lean`](Wirelingo/PulseTeachCert.lean) | [`PulseTeachCertAudit.lean`](PulseTeachCertAudit.lean) | 13 | 7 | Arbitrary-seed `pulse_teach` reply-pulse waveform, pin/polarity & timing soundness (`pulse_reply_cert_sound`) |
| [`Wirelingo/Pareto.lean`](Wirelingo/Pareto.lean) | [`ParetoAudit.lean`](ParetoAudit.lean) | 20 | 0 | Measured 8×4 `ttihp27a` physical/architectural feasibility model, exact 2-point Pareto frontier, strict dominance over prior builds, and pad-uncapped undominatedness ([`docs/pareto-frontier.md`](../../docs/pareto-frontier.md)) |
| **Total** | | **152** | **39** | **0 `sorry`; standard Lean foundations only** |

---

## Automated Negative Controls

`verify.sh` verifies **60 failing negative controls** across five scripts (none modifying checked-in files):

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

---

## Honest Trusted Boundary

Zero `sorry` and clean `#print axioms` establish mathematical truth **inside the Lean 4 kernel for the manual Lean specification**. They do **not** by themselves prove that the SystemVerilog RTL or fabricated silicon implements that specification. The boundary is:

### What Is Formally Proved in Lean
- Soundness of the executable certificate checkers `checkCert` (`cert_sound`), `checkPhaseCert` (`phase_cert_sound`), and `checkPulseReplyCert` (`pulse_reply_cert_sound`) against the manual Lean operational semantics (`evalCycle` / `stepCycle` / `runCycles`), reusing the proved `Divider`, `SideSet`, and `PinOwnership` definitions.
- Non-vacuous reachability, exact 72-tick / `[L(72), U(72)]`-clock progress, 10-window 8N1 TX digital pin levels for all 256 byte values and all legal dividers/phases, zero interior transitions on consecutive identical bits, back-to-back framing, and idle-ready retention for the exact assembled `firmware/uart_tx.pasm` words.
- Glitch-free, pin-exact, polarity-exact, per-segment and total clock-bounded reply-pulse waveform execution for every accepted `pulse_teach` synthesized image across arbitrary seeds, pulse widths `1..65535`, legal dividers, and all 256 fractional phases.
- Guaranteed termination and exact fractional-divider clock bounds for all certified deadlines of `dshot600.pasm`, `i2s_tx.pasm`, `ws2812.pasm`, `spi_master.pasm`, and `spi_master_fast.pasm`.
- Within the explicit, receipt-calibrated 8×4 `ttihp27a` feasibility model (`Wirelingo/Pareto.lean`), strict Pareto dominance of `wirelingo_ttihp27a = (3, 3, 50, true)` over all earlier hardened Wirelingo builds, pad-capped and pad-uncapped Pareto undominatedness, and exact 2-point frontier characterization (`{wirelingo_ttihp27a, pipelined_pad_cap}`).

### What Is Explicitly Excluded from the Lean Proof
- **No global ASIC optimality claim (`Wirelingo/Pareto.lean`)**: `Pareto.lean` proves exact mathematical consequences of its explicitly defined `Feasible8x4` / `Feasible8x4Uncapped` constraints calibrated to Wirelingo's measured `ttihp27a-rel1` layout and OpenSTA receipts; it does not cover alternative SRAM macro geometries/rotations, smaller non-Wirelingo cores, stripped-down ISAs, or future v0.4 microarchitectural additions ([`docs/pareto-frontier.md`](../../docs/pareto-frontier.md#explicit-scope--non-claims)).
- **No machine-extracted SystemVerilog refinement**: Lean does not parse or compile `src/pe_core.sv`, `src/pe_chip.sv`, or `src/pe_fifos.sv`.
- **Excluded ISA/chip features in `DeadlineCert` / `PulseTeachCert`**: `OP_WAIT`, `OP_HALT`, `M_TBL` table reads (`mov osr, [src]`), indirect `MOV PC`, blocking `OP_PULL` inside a transaction, `autopull` on interior `out` instructions, `OP_IN` completion (RXF fullness), `side_pindir`, open-drain resolution, line-unit TX override, and dynamic reconfiguration during a transaction. `checkCert`, `checkPhaseCert`, and `checkPulseReplyCert` explicitly reject unsupported instructions and configurations rather than assuming them away.
- **No physical/analog timing sign-off**: Lean counts digital instruction ticks and synchronous project clocks, not pad propagation delay, slew rate, clock-source jitter, or SDF corner slacks.
- **Untrusted Python producers**: `tools/pe/timing.py`, `tools/pe/pulse_teach.py`, and the Python certificate builders in `check_uart_tx.py`, `check_pulse_teach.py`, and `check_protocols.py` are not proved sound; a generated binary or certificate is trusted only because the Lean-verified checkers validate its raw 32-bit words.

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
   - [`docs/lean-verification.md`](../../docs/lean-verification.md) documents the standalone Icarus-backed RTL/Lean finite witnesses (`run_fetch_ownership.py` and `check_rtl_rx_autopush.py` for `in8` and historical `uart-in1`).
3. **Post-layout netlist & SDF timing**:
   - Gate-level netlist simulations and static timing / SDF observations are documented separately in [`docs/release-evidence.md`](../../docs/release-evidence.md).
