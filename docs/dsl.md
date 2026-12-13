# `wlcc` — Timing-Typed High-Level Protocol DSL Compiler

`wlcc` is an OCaml compiler (`ocaml/dsl/`, `ocaml/bin/wlcc.ml`) that compiles declarative, **timing-typed** protocol descriptions (`.wld`) into cycle-exact Wirelingo assembly (`.pasm`) and `DeadlineCert`-compatible formal timing certificates (`.json`) — running strictly on top of the frozen 3-core `ttihp27a` silicon (`src/` untouched).

Instead of hand-counting `[delay]` slots, manually juggling `r0..r3`, and subtracting loop-backedge or branch cycles by hand, a `.wld` program states **exact physical pulse durations** (`400 ns`, `800 ns`, `8 cycles`) and **compile-time timing contracts** (`@budget`). `wlcc` performs duration type-checking, liveness-based 4-register allocation, timing-aware control-flow folding, static path-exact timing verification, and dual-assembler self-verification before emitting `.pasm`.

---

## Architecture

```
  protocol.wld
       │
       ▼
  Lexer + Recursive-Descent Parser    (ocaml/dsl/lexer.ml, parser.ml)
       │
       ▼
  Sema & Timing Type-Checker          (ocaml/dsl/sema.ml)
    • Resolves clk / clkdiv -> exact tick_ns
    • Rejects non-integer ns/us durations at compile time
    • Backward liveness analysis + exact 4-coloring (r0..r3) with `@ rN` pinning
       │
       ▼
  Timing-Aware Code Generator         (ocaml/dsl/codegen.ml)
    • Prologue `ldi` fusion into preceding pure-delay `nop` before `repeat N`
    • Loop-backedge delay absorption (single-tail and `if/else` dual-tail)
    • Out-of-line `else` placement after `.wrap` + tail-jump folding
    • Per-statement `[delay]` synthesis: single `[d]`, chained `nop`, or 2-word `ldi + jmp r--` loop
       │
       ▼
  Static Timing Verifier              (ocaml/dsl/timing.ml)
    • Unified core bank placement (including `origin`) & 256-word fit check
    • Soundness guards: rejects unbounded `wait`, explicit & implicit (`autopull`/`autopush`/`line`) blocking ops, computed `pc` jumps, and state-limit truncation inside `@budget`
    • Exact timed-`wait` match/timeout range and exact rational 256-phase physical time comparison (`ns`/`us`/`ms`/`s`)
       │
       ├──► Annotated .pasm (self-checked via Wirelingo_asm.Asm.assemble)
       └──► Lean 4 CERT / PHASE_CERT JSON & wire format (ocaml/dsl/cert.ml -> protocol_cert_check)
```

---

## CLI Usage

Build in `ocaml/`:

```bash
cd ocaml && dune build bin/wlcc.exe && dune test
```

Three modes:

```bash
# 1. Type-check, allocate registers, verify all @budget contracts & 256-word fit
ocaml/_build/default/bin/wlcc.exe check ocaml/dsl/examples/dshot600.wld

# 2. Compile to annotated .pasm (supports -D NAME=VAL overrides & --core N)
ocaml/_build/default/bin/wlcc.exe compile ocaml/dsl/examples/ws2812.wld -o ws2812.pasm

# 3. Emit Lean 4 CERT / PHASE_CERT JSON (supports --budget, --from/--to, --cert-kind)
ocaml/_build/default/bin/wlcc.exe emit-cert ocaml/dsl/examples/dshot600.wld -o dshot600.cert.json

# 4. Stream exact Lean 4 wire certificate directly into kernel-verified protocol_cert_check
ocaml/_build/default/bin/wlcc.exe emit-cert --format lean ocaml/dsl/examples/dshot600.wld \
  | formal/lean/.lake/build/bin/protocol_cert_check
```

`emit-cert` automatically emits `CERT` (`Wirelingo.checkCert`) when a protocol falls in the whole-program deterministic subset (e.g. `uart_tx.wld`) and `PHASE_CERT` (`Wirelingo.checkPhaseCert`) when sub-phase, periodic, `autopull`, ALU/MOV, or `in pins`-at-end features are present (`spi_master.wld`, `ws2812.wld`, `dshot600.wld`). Both `--format lean` and `--lean-wire` emit the exact stdin line accepted by `formal/lean/.lake/build/bin/protocol_cert_check`. You can also target an arbitrary sub-phase with `--from POINT[.enter|.done] --to POINT[.enter|.done]` (e.g., `--from rise.enter --to bit_low.enter` on `ws2812.wld` for the 40-tick `post_rise` window, or `--from rise.enter --to L_next_2.enter` on `dshot600.wld` for the 82-tick bit cell).

Use `--budget NAME` to certify a declared budget, or `--from` and `--to`
together for an independent interval. These modes are exclusive. A
certificate can cover more paths than the static checker. For example,
a register known to be zero on entry may be unconstrained in the
certificate. If the checker finds 1 tick but the certificate allows 1–21,
`emit-cert` rejects a 1-tick limit. Automatic selection can still choose
a different budget whose own requirement holds. For unambiguous binding,
use unique budget names and one instruction address per certified endpoint.
At the same instruction, `.enter` to `.done` measures the current stall.
The certificate format tracks a later visit, so this interval is available
only to the static checker. For a one-word program without a budget,
`program_span` measures entry to the next entry.

---

## Language Summary (`.wld`)

- **Protocol header:** `protocol <name> { clk <MHz|kHz|Hz>; clkdiv <f>; bit <dur>; side_set <0..4> [opt] [pindirs]; shift_out right|left [autopull] [<thresh>]; shift_in right|left [autopush] [<thresh>]; fifo join_tx; out_pins <base> <cnt>; set_pins <base> <cnt>; side_pins <base>; in_pins <base>; pin <alias> = <pin>; const <NAME> = <expr>; }`
- **Registers:** `reg x;` (auto-allocated to `r0..r3` via liveness coloring), `reg last @ r0;` (hardware-pinned when ISA semantics require a specific register, e.g. `pull noblock` reloading `r0`).
- **Timing-typed wire primitives:**
  - `pull [ifempty] [block|noblock] [side v] [for dur];` / `push [iffull] [block|noblock] [side v] [for dur];`
  - `drive side v for dur;` / `drive pin = 0|1|toggle|hiz for dur;` / `emit val [to pins|pindirs] over dur;` / `delay dur [side v];`
  - `shift_out n [-> dst] [side v] [for dur];` / `shift_in n [from src] [side v] [for dur];`
  - `wait_rise|wait_fall|wait_edge|wait_high|wait_low <pin> [if <qpin> == 0|1] [timeout <N|reg>];` / `wait_flag <k> == 0|1 [clear];`
  - `crc_init <poly> <width> [preset 0|1];` / `crc_feed <src>;` / `set_pindir <pin>, out|in;` / `flag set|clr|tog <k>;`
- **Structured control flow:** `loop { ... }` (zero-cycle `.wrap_target` / `.wrap` on the first top-level loop), `repeat <N|reg> { ... }`, `if (<cond>) [side v] [for dur] { ... } else { ... }`, `while (<cond>) { ... }`.
- **Compile-time timing assertions:** `@point <name>;` and `@budget [name:] <A>[.enter|.done] -> <B>[.enter|.done] [avoid P, ...] (== | <= | >= | in lo..hi) <dur>;`.

### Operand and timing compatibility

- A `cycle` or `tick` is a core tick. At `clkdiv 1.5`, two ticks take
  three input clocks. A single tick may take one or two input clocks.
- An explicit `if ... for` spans the condition from its first instruction
  through the branch delay on either path. Without `for`, a native branch
  takes one tick and a compare followed by a branch takes two. A condition
  requiring a compare needs at least two ticks. Long conditions sample on
  the original tick and may use extra words after `.wrap` for the taken
  path. A computed PC write must fit its duration in one instruction.
- A separate jump to skip an arm can add a tick. For example,
  `if (txne) side 1 for 5 cycles { ... }` without an `else` drives high
  for five ticks on the test, then spends another tick high skipping
  the body when TX is empty. A final pure drive can include a jump in
  its own duration, and hardware wrap costs zero ticks. Use `@budget`
  between named instruction entries to check the whole interval.
- Put `@point` before an instruction in the same block. An uninitialized
  register declaration emits no instruction. A trailing point is rejected
  even if the next arm starts with an instruction. A branch that exits at
  the hardware wrap boundary returns directly to the wrap target. Nested
  loops use jumps and can incur an extra tick for the backedge.
- On a bidirectional pad, `drive p = 1` and `drive p = 0` set both data
  and output enable. `drive p = hiz` clears output enable and
  `drive p = toggle` changes only data. A plain `drive side` writes data
  only, or enable only with `side_set ... pindirs`. See [pad ownership and
  open-drain mode](isa.md#2-pins). A matching one-bit side-set operation
  can replace a high or low drive on output-only P8–P14. On other pins the
  compiler retains the PIN instruction, which can require an extra jump or
  loop setup tick. An explicit `drive` that conflicts with its own
  side-set bits is rejected. Raw assembly follows the ISA priority rule.
- Constant expressions are range-checked before conversion to an instruction
  operand. For example, `1 << 32` is never pin 1. A register immediate
  accepts −32768 through 65535, while a CRC polynomial can use the full
  unsigned 32-bit range. A constant right shift sign-extends negative
  operands. A register right shift operates on the unsigned 16-bit value.
- Rename registers that collide with a pin alias (including `p0` or `v2`),
  a constant, a hardware location or one of the reserved operands
  `pin`, `flag`, `timeout`, `osre`, `osr_not_empty`, `tx_not_empty`, `txne`,
  `rx_full`, `rxf`, `in`, `out`. With `reg t`, use `t == 0` for the
  register and `!timeout` for the flag. The legacy `!t` alias is ambiguous
  in that case and the compiler rejects it.

---

## Side-by-Side Examples (`.wld` vs Compiled `.pasm`)

### 1. UART TX 8N1 (`uart_tx.wld` -> 4 / 256 words)

**Source (`ocaml/dsl/examples/uart_tx.wld`):**

```text
protocol uart_tx {
    clk 50 MHz;
    clkdiv 2;
    bit 8 cycles;
    side_set 1 opt;
    shift_out right;
    pin tx = uo0;
    out_pins tx 1;
    side_pins tx;
}

loop {
    @point stop;
    pull block side 1 for 8 cycles;
    @point start;
    drive tx = 0 for 8 cycles;
    repeat 8 {
        @point bit;
        shift_out 1 for 8 cycles;
    }
}

@budget start_bit: start.enter -> bit.done == 8 cycles;
@budget data_bit:  bit.done -> bit.done avoid stop == 8 cycles;
@budget last_bit:  bit.done -> stop.enter avoid bit == 8 cycles;
@budget frame:     start.enter -> stop.enter == 72 cycles;
```

**Compiled `.pasm` (bit-exact match to `firmware/uart_tx.pasm`):**

```asm
.program uart_tx
.side_set 1 opt
.shift_out right
.clkdiv 2
.out_pins 8 1
.side_pins 8
.wrap_target
L_loop_0:
    pull block             side 1 [7] ; [00] 8 ticks (320 ns) @point stop
    ldi r0, 7              side 0 [7] ; [01] 8 ticks (320 ns) @point start — fused repeat 8 init
L_repeat_1:
    out pins, 1                      ; [02] 1 tick (40 ns) @point bit
    jmp r0--, L_repeat_1   [6]        ; [03] 7 ticks (280 ns) — repeat backedge (absorbed 7-tick tail)
.wrap
```

Assembled words: `0x2e3a0000, 0x44380007, 0x18020001, 0x00318002` — **100% bit-identical** to `firmware/uart_tx.pasm` and `formal/lean/Wirelingo/UartTx.lean`. `wlcc emit-cert` automatically synthesizes the exact 4-node affine ranking certificate (`rank = 17, 2*r0+2, 2*r0+1, 0`; `rem = 72, 8*r0+8, 8*r0+7, 0`) passing our mirror of Lean's `DeadlineCert.checkCert` (`lean_check_cert_ok: true`).

---

### 2. SPI Master Mode 0 (`spi_master.wld` -> 2 / 256 words)

**Source (`ocaml/dsl/examples/spi_master.wld`):**

```text
protocol spi_master {
    clk 50 MHz;
    clkdiv 2;
    bit 4 cycles;
    side_set 1;
    shift_out left autopull 8;
    shift_in left autopush 8;
    pin sck  = uio2;
    pin mosi = uio3;
    pin miso = uio4;
    out_pins mosi 1;
    side_pins sck;
    in_pins miso;
}

loop {
    @point sck_low;
    shift_out 1 side 0 for 80 ns;
    @point sck_high;
    shift_in  1 side 1 for 80 ns;
}

@budget sck_lo: sck_low.done -> sck_high.enter == 80 ns;
@budget sck_hi: sck_high.done -> sck_low.enter == 80 ns;
```

**Compiled `.pasm` (bit-exact match to `firmware/spi_master.pasm`):**

```asm
.program spi_master
.side_set 1
.shift_out left autopull 8
.shift_in left autopush 8
.clkdiv 2
.out_pins 3 1
.side_pins 2
.in_pins 4
.wrap_target
L_loop_0:
    out pins, 1            side 0 [1] ; [00] 2 ticks (80 ns) @point sck_low
    in pins, 1             side 1 [1] ; [01] 2 ticks (80 ns) @point sck_high
.wrap
```

Assembled words: `0x180a0001, 0x140a0001` — **100% bit-identical** to `firmware/spi_master.pasm`.

---

### 3. WS2812B 800 kHz NeoPixel (`ws2812.wld` -> 4 / 256 words)

**Source (`ocaml/dsl/examples/ws2812.wld`):**

```text
protocol ws2812 {
    clk 50 MHz;
    clkdiv 1;
    bit 1240 ns;
    side_set 1;
    shift_out left autopull 24;
    pin dout = uo0;
    side_pins dout;
}

reg bit;

loop {
    @point bit_low;
    shift_out 1 -> bit side 0 for 440 ns;
    @point rise;
    if (bit != 0) side 1 for 400 ns {
        @point one_hi;
        drive side 1 for 400 ns;
    } else {
        @point zero_lo;
        drive side 0 for 400 ns;
    }
}

@budget t0h:                  rise.enter -> zero_lo.enter avoid one_hi == 400 ns;
@budget t1h:                  rise.enter -> bit_low.enter avoid zero_lo == 800 ns;
@budget t0l_pre_refill:       zero_lo.enter -> bit_low.enter avoid one_hi == 400 ns;
@budget t1l:                  bit_low.done -> rise.enter == 440 ns;
@budget bit_loop_post_refill: bit_low.done -> bit_low.enter == 1240 ns;
```

**Compiled `.pasm` (zero fractional-divider jitter at 50 MHz):**

```asm
.program ws2812
.side_set 1
.shift_out left autopull 24
.clkdiv 1
.side_pins 8
.wrap_target
L_loop_0:
    out r0, 1              side 0 [21] ; [00] 22 ticks (440 ns) @point bit_low
    jmp !r0, L_else_1      side 1 [19] ; [01] 20 ticks (400 ns) @point rise
    jmp L_loop_0           side 1 [19] ; [02] 20 ticks (400 ns) @point one_hi — folded branch
L_else_1:
    nop                    side 0 [19] ; [03] 20 ticks (400 ns) @point zero_lo
.wrap
```

---

### 4. DShot600 ESC Protocol (`dshot600.wld` -> 24 / 256 words)

`ocaml/dsl/examples/dshot600.wld` computes the 4-bit DShot checksum `(v ^ (v >> 4) ^ (v >> 8)) & 0xF` in hardware, repeats the last command via `pull noblock` (`reg last @ r0;`), shifts 16 bits MSB-first at `1660 ns/bit` (`T0H = 620 ns`, `T1H = 1240 ns` at 50 MHz with zero fractional jitter), and synthesizes the `GAP = 500` cycle (`10.0 µs`) inter-frame idle low gap into a 2-word countdown loop. Liveness coloring automatically reuses dead registers `r2` (loop counter for `repeat 16`) and `r1` (delay loop counter for `delay GAP cycles`) without spilling, and branch-tail absorption folds `else` into a single out-of-line `jmp L_next_2 side 0 [50]` after `.wrap`.

Verified parametric budget: `-D GAP=4906` compiles cleanly and proves `frame_total == 6250 cycles` (exact `125.000 µs` = `8.000 kHz` ESC refresh rate).

---

## Compile-Time Negative Controls

All negative controls are regression-tested in `ocaml/dsl/test/test_dsl.ml` (`dune test`):

| Negative Control | Failure Mode Caught by `wlcc` |
|---|---|
| Impossible `@budget` (`start.enter -> stop.enter == 70 cycles` on `uart_tx`) | `timing budget 'impossible' FAILED: actual [72, 72] ticks ([144, 144] clk), required == 70 ticks` + full min/max witness path |
| Non-integer physical duration (`drive side 1 for 15 ns` at 50 MHz) | `timing type error: duration 15 ns is not an exact integer multiple of tick period 20 ns (0.7500 ticks)` |
| Register exhaustion (5 simultaneously live `reg` variables) | `register allocation failed: program requires more than 4 simultaneous registers (hardware has r0..r3; ...)` |
| Conflicting register pins (`reg a @ r0; reg b @ r0;` both live) | `register pinning conflict: 'b' and 'a' are simultaneously live and both pinned to r0` |
| Bank overflow (260 instructions) | `program 'too_big' exceeds 256-word core SRAM bank limit (260 / 256 words)` |
| Missing mandatory `side` (`side_set 1` without `opt`) | `side-set is mandatory on every instruction` |
| Unbounded loop inside `@budget` (`while (pin p0)`) | `timing budget 'bound' FAILED: unbounded cycle detected` |
| Unbounded `wait_*`, explicit `pull`/`push block`, implicit `autopull`/`autopush`/`line` stalls, or computed `pc = null` inside `@budget` | Rejected loudly (`unbounded 'wait'`, `blocking 'pull block'`, `implicit blocking 'out' with autopull`, `implicit blocking 'in' with autopush`, `blocking 'in line'`/`'out line'`, `computed jump`) with `.enter` vs `.done` endpoint distinction |
| Late-matching finite timed `wait_* ... timeout r` | Exact RTL `[min, max]` tick range over all legal match attempts `0..T` (or `1..T` for edge waits) and timeout expiration at `T`, preserving `timeout` branch correlation |
| State-space exhaustion (`> 200,000` reachable control-flow states) | `timing analysis inconclusive: reachable state exploration exceeded 200000 states` (never silently passes) |
| Fractional divider exact physical duration (`clkdiv 1.5` at 50 MHz claiming `30 ns`, or off-by-one-clock `29999980 ns` vs `30000000 ns` at `1e6` ticks) | Exact arbitrary-precision rational comparison against the full 256-phase worst-case envelope (zero floating-point tolerance) |
| Named `--budget` crossing an unbounded stall (e.g., `rise.enter -> rise.enter` across `autopull` on `ws2812`) | `emit-cert` binds strictly to the requested source events and rejects stall-crossing spans instead of silently substituting endpoints |
| Nested countdown loops in `emit-cert` | Iterative, cycle-checked synthesizer cleanly rejects nested countdown loops without hanging or overflowing the stack |
| Aliased binary op `x = y - x` with no free scratch register | Preserves RHS via scratch register when available; fails loudly if all 4 registers `r0..r3` are live |
| Multiple incompatible `crc_init` widths/polynomials | `conflicting crc_init configuration` (hardware has one host-configured `CRCCTRL`/`POLY_HI` per core) |
| Out-of-bank `origin` (`origin 255;` on a multi-word program or wrong core bank) | Unified placement check rejects `origin + word_count > 256` and wrong-bank origins; valid `origin 4;` emits relocated `CERT` accepted by Lean 4 |
| Tampered `CERT` / `PHASE_CERT` (tightened clock, broken rank, `autopull` `.attempt`, `inPins` `.complete`, unowned pin) | Rejected by both OCaml mirrors (`verify_lean_cert` / `verify_lean_phase_cert`) and live Lean 4 `protocol_cert_check` |

---

## Known Limits

- **Computed jumps and repeated pulses.** A reachable write to `pc` can
  re-enter any part of a program, even from outside a measured interval.
  In that case `wlcc` checks the interval for arbitrary register and flag
  values. A jump through `pc` inside the interval prevents a proof.
  A pulse that takes 2 cycles on entry and 22 after re-entry needs a
  budget that includes both. Use `.enter` for a `halt` endpoint since
  the instruction has no completion event.

- **Timeout flag and LINE.** An untimed wait preserves the last T flag.
  A timed wait writes T on completion, and core 0 also writes T when it
  completes `IN LINE` (see [ISA §4.6](isa.md#46-flags)). For relocatable
  programs, `wlcc` conservatively allows for core 0 behavior on every core,
  including possible LINE stalls. The Python timing checker can instead
  use a fixed core assumption. LINE behaves as NULL on cores 1 and 2.

- **Repeat overhead.** A constant `repeat` can reuse a preceding pure delay
  for counter initialization and a spare tick of body delay for the
  backedge. An explicit `repeat ... side v` can share only a compatible
  side value. A conflicting value requires a separate tick. Even without
  side-set, `repeat 8 { shift_out 1 for 1 cycles; }` takes **2 ticks per bit**
  because the body has no spare delay. Check pulse width separately from
  the interval between successive pulses.
- **Register counts.** In `repeat x { ... }`, the count is the unsigned
  16-bit value of `x` at entry. The loop does not consume `x`. Body reads
  and writes use the original register, and a nested repeat samples its
  own count. A zero count takes just the one-tick guard. A nonzero count
  takes three setup ticks (guard, copy, subtract) and one backedge tick
  per iteration in addition to the body. If the count register is unused
  in the body and dead on exit, the compiler reuses it as the counter and
  omits the copy. These instructions use the repeat header's side value.
  A live count and its private counter both need hardware registers. The
  compiler rejects programs requiring more than four at once. A bare
  declaration such as `reg x @ r0` emits no initialization on re-entry.
- **Refill and stall scoping:** `autopull` (`out`), `autopush` (`in`), `line` I/O (`in line` / `out line`), `pull block`, `push block`, and unbounded `wait_*` can stall unboundedly when FIFOs or external pins are not ready. A finite `@budget` (and any Lean certificate) cannot cross a stalling attempt; stall-free intervals must begin after completion (`.done`) and end at or before the next blocking attempt (`.enter`). For example, `ws2812.wld` certifies `bit_loop_post_refill: bit_low.done -> bit_low.enter == 1240 ns` (the intra-word bit cell after refill completes), whereas an empty TX FIFO between 24-bit words intentionally stalls low at `bit_low` to emit the LED reset gap.
- **Timed `wait` branch bounds:** For `wait_* ... timeout r` with known counter `T`, the verifier bounds all legal match attempts `0..T` (`1..T` for edge waits `wait_rise`/`wait_fall`/`wait_edge`, since attempt 0 arms the edge tracker) plus timeout expiration at `T`, matching RTL's match-over-timeout priority when `r == 0`.
- **Single-register affine certificate scope (`emit-cert`):** Lean's `DeadlineCert` / `PhaseCert` format tracks at most one countdown loop register per CFG node. Sequential countdown loops (such as `dshot600.wld`'s 16-bit loop followed by its `delay GAP` loop) certify directly, whereas nested countdown loops (such as `repeat 2 { repeat 3 { ... } }` or `repeat 2 { delay 200 cycles; }`) are verified statically by `wlcc check` / `wlcc compile` but cleanly rejected by `wlcc emit-cert` rather than hanging or overflowing the stack.
- **Static state-space exploration cap:** `wlcc` bounds static state exploration to `200,000` reachable control-flow states and fails closed (`inconclusive`) if a program exceeds that cap.

---

## Proof-Carrying Lean 4 Verification (All 4 `.wld` Protocols + Placed SDF Banks)

All 4 shipped `.wld` protocols (plus the 2 SDF-bank-placed images for `spi_master` on core 2 and `dshot600` on core 1) emit certificates directly accepted by the compiled Lean 4.28.0 kernel-verified checker (`formal/lean/.lake/build/bin/protocol_cert_check`), verified against the `v0.4` 3-PVT post-layout netlist ([evidence/v04-signoff-summary.json](../evidence/v04-signoff-summary.json)):

| Protocol | Core | Wire Command | Budget (Exact Source Endpoints) | Nodes | Live Lean 4 `protocol_cert_check` Verdict |
|---|---:|---|---|---:|---|
| `uart_tx.wld` | 0 | `CERT` | `frame` (`start.enter -> stop.enter`) | 4 | `ACCEPT minTicks=72 maxTicks=72 minClk=144 maxClk=144` |
| `spi_master.wld` | 0 / 2 | `PHASE_CERT` | `sck_lo` (`sck_low.done -> sck_high.enter`) | 2 | `ACCEPT minTicks=2 maxTicks=2 minClk=4 maxClk=4` |
| `ws2812.wld` | 0 | `PHASE_CERT` | `bit_loop_post_refill` (`bit_low.done -> bit_low.enter`) | 5 | `ACCEPT minTicks=62 maxTicks=62 minClk=62 maxClk=62` |
| `dshot600.wld` | 0 / 1 | `PHASE_CERT` | `frame_total` (`frame_start.enter -> frame_start.enter`) | 25 | `ACCEPT minTicks=1844 maxTicks=1844 minClk=1844 maxClk=1844` |

```bash
# Live-verify all 4 shipped .wld protocols through Lean 4 protocol_cert_check:
for p in uart_tx spi_master ws2812 dshot600; do
  ocaml/_build/default/bin/wlcc.exe emit-cert --format lean ocaml/dsl/examples/$p.wld \
    | formal/lean/.lake/build/bin/protocol_cert_check
done
```

---

## End-to-End Verification Results

Every number below is measured on the shipping **`v0.4` (`0x50453304`)** post-layout netlist (`f774452c498b90a61dd67ebaf09a1db813f0903bccd7c8feb2f1f0884c34f175`) across all three PVT SDF corners (`nom_slow_1p08V_125C`, `nom_typ_1p20V_25C`, `nom_fast_1p32V_m40C`, PDK `e73adb40` pinned in [docs/judge/pdk-models.json](judge/pdk-models.json)) at `50 MHz` (`20 ns` clock — `info.yaml` sets `48 MHz` for USB-FS while `v0.4` closes `50 MHz` STA across all three corners with `+861.6 ps` worst slow setup slack).

| Protocol | Words | Dual-Asm Parity (`wl_asm` = `asm.py`) | Cycle Model (50 MHz) | `v0.4` 3-Core RTL (50 MHz) | `v0.4` 3-PVT Post-Layout SDF (50 MHz, slow / typ / fast) |
|---|---:|---|---|---|---|
| `uart_tx` | `4 / 256` | Exact (`= firmware/uart_tx.pasm`) | 16 B, `0.0 ns` err | 8 B, `0 ps` err | **PASS (3/3 PVT)** — 8 B, `0` framing err, `clk→pin` `6.199–6.299` / `3.899–3.979` / `2.579–2.619 ns` (`≤ 100 ps` slow spread) |
| `spi_master` | `2 / 256` | Exact (`= firmware/spi_master.pasm`) | 6 B, `0.0 ns` err | 6 B (48 SCK), `0 ps` err | **PASS (3/3 PVT)** — 6 B full-duplex, registered `UIO` `clk→pin` `1.773–1.783` / `1.153–1.163` / `0.803 ns` (`≤ 10 ps` slow spread) |
| `ws2812` | `4 / 256` | Exact | 4 LEDs (96 b), `0.0 ns` err | 3 LEDs (72 b), `0 ps` err | **PASS (3/3 PVT)** — 3 LEDs (72 b), exact `1240.00 ns` period, `clk→pin` `6.199–6.299` / `3.899–3.979` / `2.579–2.619 ns` (`≤ 100 ps` slow spread) |
| `dshot600` | `24 / 256` | Exact | 9 frames, `0.0 ns` quant err | 4 frames + repeat, `0 ps` quant err | **PASS (3/3 PVT)** — 4 frames + HW CRC4 + empty-FIFO repeat, `clk→pin` `6.199–6.299` / `3.899–3.979` / `2.579–2.619 ns` (`≤ 100 ps` slow spread) |

- **OCaml test suite (`dune test` in `ocaml/`):** `30 / 30` DSL inline tests (`4` expect tests + `26` unit tests) PASS (plus `wirelingo_wave_test` and `line_cyclesim` 200,000-cycle tests PASS).
- **Dual-assembler parity (`ocaml/dsl/verify/check_parity_and_model.py`):** `4 / 4` byte-for-byte identical canonical dumps between `ocaml/bin/wl_asm.exe` and `tools/pe/asm.py`.
- **`v0.4` 3-core RTL (`ocaml/dsl/verify/test_dsl_cocotb.py`):** `4 / 4` PASS across cores `0`, `1`, and `2` via the real host SPI port (`0 ps` timing error).
- **3-PVT SDF (`nom_slow_1p08V_125C`, `nom_typ_1p20V_25C`, `nom_fast_1p32V_m40C`, `50 MHz`):** `12 / 12` DSL runs PASS (plus `6 / 6` 3-PVT runs of the autonomous UART→SPI firewall bridge and SWD DAP examples) with confirmed sub-clock physical pad delays (`sdf_delayed: true`) and clean `$sdf_annotate` logs.

---

## Reproducing All Checks

```bash
# 1. Build wlcc and run all OCaml unit & expect tests
cd ocaml && dune build bin/wlcc.exe bin/wl_asm.exe && dune test && cd ..

# 2. Run dual-assembler parity + 50 MHz cycle-model suite
python3 ocaml/dsl/verify/check_parity_and_model.py

# 3. Run v0.4 3-core RTL cocotb verification (50 MHz)
PYTHONPATH=ocaml/dsl/verify:test:tools \
  make -C test SIM=icarus TB=top IMEM=sram FST=-none PE_CLK_NS=20 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \
  COCOTB_TEST_MODULES=test_dsl_cocotb
```

For post-layout SDF verification, prepare `netlist.v` and `annotate.sdf` from `gds/tt_um_josusanmartin_protoemu.v` and a hardened `v0.4` SDF corner with `flow/sdf_prep.py`, then invoke `test/Makefile` with `GATES=yes SDF_MTM=typ TB_EXT_DELAY=4 PE_CLK_NS=20 COCOTB_TEST_MODULES=test_dsl_cocotb` using Icarus Verilog 14.0 (`-gspecify -ginterconnect`). Note that SDF simulation is a delayed functional exercise; post-route OpenSTA (`evidence/v04-signoff-summary.json`) is authoritative for setup and hold signoff.
