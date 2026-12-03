# Formal Lean 4 Verification (`formal/lean/`)

This directory contains the Lean 4 (pinned to `leanprover/lean4:v4.28.0` via [`lean-toolchain`](lean-toolchain)) specifications, proofs, axiom audits, executable checkers, and automated negative controls for Wirelingo's core timing, execution gating, side-set, pin ownership, RX autopush, and the shipped UART TX firmware ([`firmware/uart_tx.pasm`](../../firmware/uart_tx.pasm)).

## Quick Start

From the repository root (with Lean 4.28.0 / Lake installed, e.g. under `$HOME/.elan/bin`):

```sh
bash formal/lean/verify.sh
```

`verify.sh` compiles all Lean modules and probe/checker executables with `-DwarningAsError=true`, audits `#print axioms` on every declared theorem across all 9 Lean modules (rejecting `sorryAx` and any non-standard axiom), runs the `WAIT` differential check and negative controls, and runs the `uart_tx.pasm` assembly-binding, certificate-checker, 256-byte differential simulation, and 19 negative-control checks.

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
- **Model scope & geometry boundary**: The Lean transition system models a **4-core, 4-deep TX FIFO** (`fifoDepth = 4`) and proves the post-routing digital pin level `observedTxPin` (`Wirelingo/DeadlineCert.lean`) — it is a manually written Lean specification, not a Verilog-to-Lean RTL extraction or electrical pad model. The shipping `ttihp27a` chip has **3 cores, 3 banks, and 8-deep FIFOs** (`src/project.v`); `check_uart_tx.py` differentially verifies all **539 frames (`207,657` clocks)** against `tools/pe/sim.py` in **both** the 4-core/4-deep model geometry and the 3-core/3-bank/8-deep shipping geometry.
- **Unconstrained by `EnvContract`** (universally quantified in the theorems):
  - All 256 byte values (`0x00..0xFF`), all 4 cores (`coreIdx < 4`), all 32 TX pin indices (`txPin < 32`).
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

Every module below is compiled with `-DwarningAsError=true` and audited by [`audit_axioms.py`](audit_axioms.py), which enforces that every declared `theorem` appears in `#print axioms` output and depends **only** on standard Lean foundations (`propext`, `Classical.choice`, `Quot.sound`) with **0 `sorry`**:

| Module | Audit File | Theorems | Scope |
| --- | --- | ---: | --- |
| [`Wirelingo/Wait.lean`](Wirelingo/Wait.lean) | [`Audit.lean`](Audit.lean) | 15 | Resolved-condition `WAIT` attempt, timeout priority, budget/wrap |
| [`Wirelingo/Event.lean`](Wirelingo/Event.lean) | [`EventAudit.lean`](EventAudit.lean) | 15 | Sticky edge/`DIFF` event tracker and `WAIT` composition |
| [`Wirelingo/Gating.lean`](Wirelingo/Gating.lean) | [`GatingAudit.lean`](GatingAudit.lean) | 16 | Fractional clock divider carry/reload and closed execution gate |
| [`Wirelingo/RtlGating.lean`](Wirelingo/RtlGating.lean) | [`RtlGatingAudit.lean`](RtlGatingAudit.lean) | 4 | One-step bit-width arithmetic equivalence for RTL gating |
| [`Wirelingo/SideSet.lean`](Wirelingo/SideSet.lean) | [`SideSetAudit.lean`](SideSetAudit.lean) | 7 | Per-pin side-set mask/value, optional suppression, stalled-attempt side-set |
| [`Wirelingo/PinOwnership.lean`](Wirelingo/PinOwnership.lean) | [`PinOwnershipAudit.lean`](PinOwnershipAudit.lean) | 6 | 4-core registered per-pin ownership, noninterference, direct `POUT` priority |
| [`Wirelingo/RxAutopush.lean`](Wirelingo/RxAutopush.lean) | [`RxAutopushAudit.lean`](RxAutopushAudit.lean) | 13 | `IN8`/autopush32 + `UART-IN1`/partial-`PUSH` preservation & resume |
| [`Wirelingo/DeadlineCert.lean`](Wirelingo/DeadlineCert.lean) | [`DeadlineCertAudit.lean`](DeadlineCertAudit.lean) | 27 | Raw 32-bit decode, cycle semantics, general `checkCert`, `cert_sound` |
| [`Wirelingo/UartTx.lean`](Wirelingo/UartTx.lean) | [`UartTxAudit.lean`](UartTxAudit.lean) | 15 | Exact `uart_tx.pasm` reachability, deadline, 256-byte waveform, idle-ready, tightness |
| **Total** | | **118** | **0 `sorry`; standard Lean foundations only** |

---

## Automated Negative Controls

`verify.sh` verifies **23 failing negative controls** across two scripts (none modifying checked-in files):

- **[`check_negative_controls.py`](check_negative_controls.py) (4 controls for `WAIT`)**:
  - Lean mutations in disposable `/tmp` copies: `timeout-priority`, `lost-decrement`, `admitted-proof` (`sorry`).
  - Python cycle-model mutant: `Python model timeout-priority`.
- **[`check_uart_tx.py`](check_uart_tx.py) (19 controls for `DeadlineCert` / `UartTx`)**:
  - **1-tick delay errors (3)**: `1tick_delay_jmp` (`jmp r0--, bitloop [5]` -> `CertError.tickBoundMismatch 2`), `1tick_delay_ldi` (`ldi r0, 7 side 0 [6]` -> `CertError.tickBoundMismatch 0`), and Lean kernel mutation `lean_1tick_delay_error` (`0x00318002 -> 0x00298002`).
  - **Forged loop bound / non-terminating loop / bypassed end / excluded opcodes (9)**: `forged_loop_bound` (`CertError.invariantNotPreserved 0`), `nonterminating_jmp_reg` (`jmp r0, bitloop [6]` -> `CertError.measureNotDecreasing 2`), `nonterminating_jmp_uncond` (`jmp bitloop [6]` -> `CertError.measureNotDecreasing 2`), `wrong_flat_measure` (`CertError.measureNotDecreasing 2`), `bypassed_end_wrap` (`wrap_bottom = 1` -> `CertError.targetPcMismatch 2`), `excluded_table_read` (`mov osr, [r0]` -> `CertError.unsupportedInstruction 2`), `excluded_halt` (`CertError.unsupportedInstruction 2`), `excluded_wait` (`CertError.unsupportedInstruction 2`), `tx_pin_not_owned` (`CertError.txPinNotOwned`).
  - **Wrong divider phase/carry or off-by-1 clock bounds (6)**: `dropped_frac_carry` (`3744` -> `CertError.clockBoundTooTight`), `off_by_1_max_clk` (`3749` -> `CertError.clockBoundTooTight`), `off_by_1_min_clk` (`3750` -> `CertError.clockBoundTooTight`), `illegal_div_int_zero` (`CertError.invalidDivider`), `illegal_div_frac_256` (`CertError.invalidDivider`), and Lean kernel mutation `lean_dropped_divider_carry` (removing `+ 255` from `tickToClkMax`).
  - **Admitted proof (1)**: `lean_admitted_sorry` (replacing `uart_tx_frame_deadline` proof with `sorry` -> rejected by Lean kernel under `-DwarningAsError=true`).

---

## Honest Trusted Boundary

Zero `sorry` and clean `#print axioms` establish mathematical truth **inside the Lean 4 kernel for the manual Lean specification**. They do **not** by themselves prove that the SystemVerilog RTL or fabricated silicon implements that specification. The boundary is:

### What Is Formally Proved in Lean
- Soundness of the executable certificate checker `checkCert` (`cert_sound`) against the manual Lean operational semantics (`evalCycle` / `stepCycle` / `runCycles`), reusing the proved `Divider`, `SideSet`, and `PinOwnership` definitions.
- Non-vacuous reachability, exact 72-tick / `[L(72), U(72)]`-clock progress, 10-window 8N1 TX digital pin levels for all 256 byte values and all legal dividers/phases, zero interior transitions on consecutive identical bits, back-to-back framing, and idle-ready retention for the exact assembled `firmware/uart_tx.pasm` words.

### What Is Explicitly Excluded from the Lean Proof
- **No machine-extracted SystemVerilog refinement**: Lean does not parse or compile `src/pe_core.sv`, `src/pe_chip.sv`, or `src/pe_fifos.sv`.
- **Excluded ISA/chip features in `DeadlineCert`**: `OP_WAIT`, `OP_HALT`, `M_TBL` table reads (`mov osr, [src]`), blocking `OP_PULL` inside a certified transaction, `autopull`, `side_pindir`, open-drain resolution, line-unit TX override, and dynamic reconfiguration during a frame. `checkCert` explicitly rejects unsupported instructions and configurations rather than assuming them away.
- **No physical/analog timing sign-off**: Lean counts digital instruction ticks and synchronous project clocks, not pad propagation delay, slew rate, clock-source jitter, or SDF corner slacks.
- **Untrusted Python producer**: `tools/pe/timing.py` and the Python certificate builder in `check_uart_tx.py` are not proved sound; a generated certificate is trusted only because `checkCert` validates it.

### Independent Bridges to the Cycle Model, RTL, and Release Netlist
The manual Lean core semantics are independently cross-checked against the implemented chip through multiple layers:
1. **Python cycle-accurate golden model (`tools/pe/sim.py`)**:
   - `check_uart_tx.py` runs `sim.Chip` loaded via `tools/pe/host.py` with the exact `tools/pe/asm.py` output across **539 frames / 207,657 clocks** (sweeping all 256 bytes at `(1,0)` and `(3,128)`, plus organically reaching `facc ∈ {0, 127, 255}` from cold reset at nominal `CLKDIV = 52 + 21/256` and verifying `uo_out` pin mapping, zero interior transitions, idle hold, and resume).
   - `check_model.py` checks 541,184 `WAIT` transitions against `sim.Core.step`.
2. **RTL lockstep & functional pin observations**:
   - `test/test_lockstep.py` checks cycle-by-cycle lockstep agreement between `tools/pe/sim.py` and the SystemVerilog RTL (`src/pe_chip.sv`).
   - `test/test.py` (`test_uart_tx`) and `test/test_sigrok.py` (`sigrok_uart_tx`) observe and independently decode UART TX waveforms directly from RTL output pins.
   - `formal/core.sby` and `formal/fifos.sby` check RTL invariants via SymbiYosys.
   - [`docs/lean-verification.md`](../../docs/lean-verification.md) documents the standalone Icarus-backed RTL/Lean finite witnesses (`run_fetch_ownership.py` and `check_rtl_rx_autopush.py` for `in8` and historical `uart-in1`).
3. **Post-layout netlist & SDF timing**:
   - Gate-level netlist simulations and static timing / SDF observations are documented separately in [`docs/release-evidence.md`](../../docs/release-evidence.md).
