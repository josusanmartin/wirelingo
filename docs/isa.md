# protoemu — architecture & ISA specification (v0.3)

This document is normative: the RTL (`src/`), the golden model
(`tools/pe/sim.py`) and the assembler (`tools/pe/asm.py`) implement exactly
what is written here. When they disagree, this document wins and the other
two get fixed.

v0.3 is the 8x4 build's ISA (the choice is in
[8x4-study.md](8x4-study.md)): a 32-bit CRC of any width (§4.5), a tick
counter (§4.1), a table read, a 16-bit compare, `jmp !t`, `flag tog` and
bank-relative PC writes (§5.2), and a new ID (§6.2). Every addition uses
encoding space that v0.2 reserved or ignored; §8 lists what that changes for
v0.2 programs.

## 1. Overview

protoemu is a programmable protocol engine: up to four small cores ("lanes"),
each a single-issue, one-instruction-per-tick processor specialised for
bit-banging. A build has `NCORES` cores and `NBANKS` instruction-memory banks
(1–4 each). The architecture, register map and encodings always describe four;
see §7 for what a smaller build does with the missing ones.
Each core has its own clock divider, registers, shift registers and FIFOs to
the host. The instruction set is PIO-inspired. The comparison below concerns
the RP2040 PIO engine's encodings, not the entire microcontroller:

| RP2040 PIO engine                        | protoemu                                             |
|------------------------------------------|------------------------------------------------------|
| 32 instructions shared by 4 SMs          | 256 words per core (one bank each)                   |
| X/Y scratch; decrement branches, no general ALU; SET has 5-bit immediates | R0–R3 (16 bit), 16-bit LDI, ADD/SUB/AND/OR/XOR/SHL/SHR/CMP, Z/C flags |
| WAIT has no timeout                      | any WAIT can time out (Rn tick budget), sets T flag  |
| WAIT only on levels                      | WAIT on rise / fall / any edge, sampled every clock  |
| WAIT selects one pin/GPIO/IRQ level       | WAIT qualifier: "SDA falls while SCL is high" in one instruction |
| —                                        | WAIT until any of 8 pins differs from a register, with the timeout counter as a timestamp |
| open drain needs pindir tricks           | per-pin open-drain mode                              |
| SET/OUT/side-set use configured pin mappings | `PIN p, hi/lo/toggle/hiz` on any absolute pin     |
| IRQ flags and GPIO signalling            | flags + 8 virtual pins (internal wires between cores)|
| JMP only                                 | CALL / RET with one link register                    |

The CRC tap is fed by the shift registers (§4.5). FIFO join (§4.4) is inspired
by PIO. A shared hardware line unit (§4.7) assists core 0 with bit stuffing,
NRZI/Manchester coding and receive clock recovery; pure firmware variants
also exist. Comparison source and measured program sizes are in
[guide.md](guide.md).

## 2. Pins

Tiny Tapeout provides `ui_in[7:0]` (input), `uo_out[7:0]` (output) and
`uio[7:0]` (bidirectional). Four are reserved for the host SPI port:

| Pad      | Use          |
|----------|--------------|
| ui[5]    | host MOSI    |
| ui[6]    | host SCK     |
| ui[7]    | host CS_n    |
| uo[7]    | host MISO    |

Cores see a 32-entry **logical pin space**:

| Logical  | Pad          | Direction          | Read value                          |
|----------|--------------|--------------------|-------------------------------------|
| P0–P7    | uio[0..7]    | bidirectional      | synchronised pad input              |
| P8–P14   | uo[0..6]     | output only        | current output register             |
| P15      | —            | —                  | 0                                   |
| P16–P20  | ui[0..4]     | input only         | synchronised pad input              |
| P21–P23  | —            | —                  | 0                                   |
| P24–P31  | V0–V7        | virtual (internal) | current output register             |

* **Synchroniser:** pad inputs pass through a 2-flop synchroniser. A core
  reading a pad input in cycle *t* sees the pad value that was present at the
  clock edge ending cycle *t − 2*.
* **Synchroniser bypass:** with bit *i* of `SYNC_BYPASS` (0x0804) set, pad
  input P*i* (P0–P7, P16–P20) is read from the first flop: in cycle *t* it is
  the pad value at the edge ending cycle *t − 1*. The bit selects what
  `pins_in[i]` is, so it applies everywhere the pin is read: IN/MOV `PINS`,
  JMP pin conditions, WAIT and its edge trackers, the host's `PINS` register
  and the line unit (its falling-edge sample moves with it, §4.7). Every reader
  sees one value stream, so an edge WAIT followed by an IN, or a WAIT
  qualifier on another pin, keeps its meaning. Changing a bit skips one sample
  of that pin (bypass on) or repeats one (off): a one-cycle pulse can be lost
  at that moment, but no edge is invented.
  **Use it only for inputs synchronous to the chip's own outputs** whose round
  trip is known to meet the first flop's setup and hold, such as SPI MISO
  answering our SCK: with one flop, a metastable sample reaches the cores'
  logic. It buys a clock of input latency, which a fast synchronous master
  needs: `spi_master_fast` runs SPI at 4 clocks per SCK (12.5 MHz at 50 MHz)
  with two clocks for the device to answer, where the synchronised input
  needs 8 clocks per SCK (docs/pio-comparison.md). The two clocks must hold
  the chip's clock-to-SCK-pad delay, both board flight times, the device's
  SCK-to-MISO delay, the input pad delay and the flop's setup (40 ns at
  50 MHz); none of the pad terms is characterised yet.
  The control is per pin and global rather than per core because the
  synchroniser is: 13 flops and 13 multiplexers beside it, and `pins_in` keeps
  its width. A per-core choice would route both flops' outputs to every core.
* **Output registers:** one global `pin_out[31:0]` and `pin_oe[31:0]`.
  Writes take effect at the end of the cycle in which the writing instruction
  executes, so the pad changes one cycle later.
* **After reset** `pin_out`, `pin_oe` and `OD_MASK` are all 0: the
  bidirectional pads P0–P7 are released (not driven) and the output-only pads
  P8–P14 drive 0, until a core or the host writes them. A signal that idles
  high therefore belongs on a bidirectional pad with a pull-up, or it is low
  from reset to its first write; an active-low select on P8–P14 is asserted
  from reset.
* **Round trip, in clocks.** The two rules above add up: if an instruction
  writes a pad in cycle *t* and another reads a pad input in cycle *t + d*,
  the reader sees the pad as it was *d − 2* clocks after the written pad
  changed. A far end that answers within one clock is first seen at *d* = 3.
  These are chip clocks, not ticks. With CLKDIV 1 that is three instructions
  later; with a tick of three clocks or more it is the next tick. So a
  program moved to a slower chip clock with a smaller divider keeps every
  output edge on the same tick, but **its input sample point moves**, by up
  to two ticks at CLKDIV 1.
* **Pins without a synchroniser.** P8–P14 and V0–V7 read the output register
  itself: a write in cycle *t* is read in cycle *t + 1*, by any core. A
  signal between two cores on a virtual pin has that one clock of latency.
* **Ownership:** each logical pin has a 2-bit owner (`PIN_OWNER`). A write by
  core *c* to a pin whose owner is not *c* is silently discarded. Reset: every
  pin is owned by core 0.
* **Pad drive:** for P0–P7 `uio_oe = pin_oe`, `uio_out = pin_out`, unless the
  pin is in **open-drain mode** (`OD_MASK[i] = 1`), in which case
  `uio_out = 0` and `uio_oe = ~pin_out`. Writing 1 releases the line; writing
  0 pulls it low. `pin_oe` is ignored for OD pins. For P8–P14 the pad always
  drives `pin_out`.
  **Write `PIN_OUT` before `OD_MASK`.** `pin_out` resets to 0, and 0 means
  "pull low" from the moment a pin's `OD_MASK` bit is set. The host must
  write 1 to the pin's `PIN_OUT` bit first (with `pin_oe` 0 that drives
  nothing) and set `OD_MASK` after it; in the other order the line is pulled
  low from the `OD_MASK` write until the `PIN_OUT` write.
* **Priority** inside one core in one cycle: side-set beats any other write to
  the same pin. Different pins combine.

## 3. Instruction memory

Four banks of `BANK_WORDS` 32-bit words (256 in the SRAM build; the flop
build may have fewer, in which case addresses alias within a bank). An
instruction address is 10 bits: `bank = addr[9:8]`, word = `addr[7:0]`.

Bank *b* is core *b*'s: its fetch port serves core *b* only. Every core has
a 10-bit PC; if a core is about to execute outside its own bank, it
**faults** and halts (`STATUS.fault = 1`).

(Earlier versions let a register, `BANK_OWNER`, give any bank to any core, so
one core could run a program longer than 256 words. Every bank's 32-bit
output then had to reach every core and every core's address every bank:
about 128 wires across the die on its only horizontal routing layer. Fixing
the mapping removed the routing congestion and about 1 ns from the slowest
path; docs/physical.md.)

IMEM is loaded by the host and is write-only from the host's side. Fetches
are registered (SRAM-like): the core presents its next PC every cycle, so
there's no branch penalty. A core can also read a word of its own bank as
data, through the same port (the table read, §5.2). A host-side rule
follows from this:

* Write a bank only while its core is disabled.

Why (`src/pe_imem.sv`): in the chip each bank is a single-port SRAM macro, and
a write cycle does not read: the macro's output keeps the previous word. A core
that fetches (or table-reads) from its bank in a cycle when the host writes
that bank gets that previous word, not the word at its PC, and executes it.
Only the written bank's core is affected. Nothing in the RTL enforces the
rule, and no test covers a write to a running core's bank; the flop build
(`PE_FLOP_IMEM`, simulation only) reads normally during a write and does not
show the effect. The MicroPython driver's `load()` says the core must be
stopped; it does not check.

## 4. Core programming model

Per-core architectural state:

| State        | Width | Reset / restart value            |
|--------------|-------|----------------------------------|
| PC           | 10    | `ENTRY`                          |
| R0–R3        | 16    | 0 at reset; kept on restart      |
| LR           | 10    | 0 at reset; kept on restart (link register, §5.2) |
| ISR          | 32    | 0                                |
| ISR_CNT      | 6     | 0 (bits shifted in, saturates at 32) |
| OSR          | 32    | 0                                |
| OSR_CNT      | 6     | 32 (bits shifted out; 32 = empty) |
| Z, C, T      | 1 each| 0                                |
| TICKS        | 16    | 0 (the tick counter, §4.1)       |
| CRC          | 32    | 0 at reset; kept on restart (§4.5) |
| TXF          | D×32  | empty at reset; kept on restart (host → core) |
| RXF          | D×32  | empty at reset; kept on restart (core → host) |

Restart keeps both FIFOs, so the host can queue data before starting a core.
A `CTRL` FIFO-clear bit (`[19:16]`, §6.2) empties them.

### 4.1 Ticks, clock divider

Each core runs on its own tick, generated by a 16.8 fractional divider
(`CLKDIV.INT`, `CLKDIV.FRAC`). Divider state is `cnt` (16 bits) and `facc`
(8 bits). Each clock cycle while the core is enabled:

```
if cnt == 0:  tick = 1; {carry, facc} = facc + FRAC; cnt = INT - 1 + carry   (mod 2^16)
else:         tick = 0; cnt = cnt - 1
```

`INT=1, FRAC=0` ticks every cycle (reset value). With `INT=0`, a tick
without fractional carry reloads 65535, so the next tick is 65536 clocks
later. A tick with fractional carry reloads 0, so the next clock is a tick.
Thus `INT=0, FRAC=0` means 65536 clocks per tick; nonzero FRAC mixes
65536-clock and 1-clock intervals, not 65536-clock and 65537-clock intervals.
For example, FRAC=128 alternates those intervals after restart. Software
that needs a conventional fractional period should use INT >= 1.
Restart clears `cnt` and `facc`, so the first enabled cycle after a restart
is a tick.

**Tick counter.** `TICKS` counts the core's ticks: every tick while the core
is enabled adds 1 (mod 2^16), whether the core runs, waits, delays, is
halted or has faulted. Reset and restart clear it, and a disabled core's
counter holds. An instruction reads it as source 15 (`MOV r, ticks`,
`IN ticks, n`) and sees the count before its own tick: the first instruction
after a restart reads 0. So the time between two events anywhere in a
program, not only inside a WAIT, is one subtraction (mod 2^16), in ticks.
The host can't read or write it.

### 4.2 Execution

On each tick, a core is in one of these states:

* **DELAY** (`dcnt > 0`): `dcnt -= 1`, and nothing else happens.
* **RUN**: attempt the instruction at PC. Side-set (if enabled) is applied on
  every attempt. If the instruction **completes**, its effects are committed,
  the PC advances (below) and `dcnt = delay`. If it **stalls** (WAIT not
  satisfied, blocking PUSH/PULL, autopush/autopull blocked), no state
  changes except side-set, the WAIT trackers and a timeout counter. The
  instruction is retried on the next tick.
* **HALTED / FAULT**: nothing happens until the host restarts the core.

An instruction with delay *d* takes at least 1 + *d* ticks. The delay follows
every instruction that completes, whatever it did: a conditional JMP or CALL
that is **not taken** completes too, so its delay is spent on both paths, and
so is the delay of a WAIT that ends by its timeout. A table read
(§5.2) also takes the clock after its tick: if that clock is a tick, the core
spends it on the read (no instruction, no delay countdown).

**Next PC** after a completed instruction is the jump target if a jump was
taken. Otherwise it's `WRAP_BOTTOM` if `PC == WRAP_TOP`, else
`PC + 1` (mod 1024).

Disabling a core (`CTRL.enable = 0`) freezes all of its state, including the
divider and the WAIT trackers. Re-enabling continues where it left off.
**Restart** sets PC = ENTRY and resets the state marked above. R0–R3 are kept,
so the host can preload them.

### 4.3 Side-set and delay

Bits [26:19] of every instruction are shared between side-set and delay,
configured per core by `SIDE_COUNT` (0–4 pins; 5–7 behave as 4) and
`SIDE_OPT`:

```
[26:19] = { en (only if SIDE_OPT), side[SIDE_COUNT-1:0], delay[...] }
```

`delay` gets the remaining `8 − SIDE_COUNT − SIDE_OPT` low bits (at least 3).
Without `SIDE_OPT`, every instruction drives its side-set pins. With
`SIDE_OPT`, it drives them only when `en = 1`. Side-set drives `SIDE_COUNT`
pins starting at `SIDE_BASE` (mod 32). If `SIDE_PINDIR` is set, it writes
`pin_oe` instead of `pin_out`.

A stalled instruction applies its side-set on every attempt (§4.2), and it
is the same value each time: the pins hold that level for as long as the
instruction waits. A core cannot toggle a pin while it is stalled, so one
that waits for an edge cannot make a clock at the same time; that takes a
second core, or a WAIT timeout as the time base.

### 4.4 Shifting

`OUT_SHIFT_RIGHT` and `IN_SHIFT_RIGHT` choose the shift direction.

* **OUT** *n* bits (1 ≤ *n* ≤ 32):
  - Right: `data = OSR[n-1:0]; OSR >>= n`.
  - Left: `data = OSR[31:32-n]; OSR <<= n`.
  - Either way, `OSR_CNT = min(32, OSR_CNT + n)`.
* **IN** *n* bits from `src`:
  - Right: `ISR = (ISR >> n) | (src[n-1:0] << (32-n))`.
  - Left: `ISR = (ISR << n) | src[n-1:0]`.
  - Either way, `ISR_CNT = min(32, ISR_CNT + n)`.
* **Autopull** (if enabled): an OUT that finds `OSR_CNT ≥ PULL_THRESH` first
  refills OSR from TXF (`OSR_CNT = 0`), then shifts from the refilled value in
  the same tick. If TXF is empty, the OUT stalls.
* **Autopush** (if enabled): an IN whose result has `ISR_CNT ≥ PUSH_THRESH`
  pushes the new ISR to RXF, then clears ISR and ISR_CNT. If RXF is full, the
  IN stalls and nothing is shifted.
* **FIFO join** (`FJOIN_TX`): RXF becomes a second TX stage, giving 2·D
  words of TX buffering for protocols the host can't keep up with
  (10BASE-T). The host pushes into TXF as usual. Each cycle, if TXF is not
  empty and RXF is not full (start-of-cycle levels), the TXF head moves to
  RXF. PULL, autopull and `txne` use RXF. PUSH and autopush act as if RXF
  were full, and so does the `rxf` condition. Host FIFO reads return 0 and
  pop nothing. STATUS still reports both levels, so the host sees
  `TXF lvl < D` as "room to push". The move runs whether or not the core is
  enabled. Change `FJOIN_TX` only with both FIFOs empty (or clear them).
* Thresholds are 5-bit fields where 0 means 32. `OUT_COUNT` > 32 behaves as
  32, and `SET_COUNT` 6–7 behave as 5.
* No operand reads `ISR_CNT` or `OSR_CNT` (§5.1). A program sees them only
  through `push iffull`, `pull ifempty`, `jmp !osre` and the automatic push
  and pull; one that must know how full a last word is counts in a register.

### 4.5 CRC tap

Each core has a 32-bit CRC register fed by its shift registers, for protocols
that append a CRC (USB CRC5/CRC16, CAN CRC15, CAN FD CRC17/CRC21, CRC-CCITT,
Modbus, the 802.3 FCS, ...). `CRCCTRL` sets the polynomial's low half
`POLY[15:0]`, the width `W = CRC_W + 1` (1–32; `CRC_W` is 5 bits, its top bit
at CRCCTRL[23]) and which shifts feed it; `POLY_HI` (core offset 0x11) sets
`POLY[31:16]`. `POLY` is the polynomial without its top term (CRC-32:
0x04C11DB7). Only the low W bits of `POLY` are used, so for W ≤ 16, POLY_HI
doesn't matter and the tap is v0.2's 16-bit one. The shifts that feed it:

* `IN_TAP`: every `IN src, 1` feeds the bit shifted into the ISR.
* `OUT_TAP`: every `OUT dst, 1` feeds the bit shifted out of the OSR.

Only 1-bit shifts update the CRC. Each fed bit `b` does:

```
fb  = CRC[W-1] ^ b
CRC = ((CRC << 1) & CRC_MASK) ^ (fb ? POLY & CRC_MASK : 0)      CRC_MASK = 2^W - 1
```

This is the non-reflected LFSR over bits in time order (for USB and
Ethernet, the order they appear on the wire). Its smallest case is a parity
register: with W = 1 and POLY = 1 each fed bit does `CRC = CRC ^ b`, so the
register is the parity of the bits fed since it was 0, or its complement
after the preset below (odd parity; `ps2_device` and `mbus_master` use it). `MOV crc, ~null` presets all
ones, and `MOV r, crc` reads the CRC back for a compare (`MOV isr, crc` or
`IN crc, 32` all 32 bits). Over a correct USB DATA packet (payload plus its
inverted CRC16) the register ends at the residue 0x800D; over a correct
token it ends at 0b01100; over a correct 802.3 frame (DA to FCS, W = 32,
POLY = 0x04C11DB7, preset all ones) at 0xC704DD7B. The FCS to send is the
complement of the register after the data, its most significant bit first.
The CRC is not changed by restart or by a CRCCTRL write; the host can write it
through `CRC` (core block 0x07), which stores `value[15:0]`, and
`value[31:16]` too when W > 16 (so with v0.2 settings it is v0.2's 16-bit
register).

### 4.6 Flags

* **Z, C** are set only by ALU instructions.
* **T** is set by a WAIT with timeout: 1 if it timed out, 0 if the condition
  was met. Other instructions leave it unchanged.
* **Global flags F0–F7** are shared by all cores and the host. Any core can set
  or clear them (`FLAG`), wait on them (`WAIT`) and branch on them (`JMP`).

### 4.7 Line unit (core 0)

One line unit per chip does the bit-level work of serial lines: line coding,
bit stuffing, bit timing and clock recovery. Core 0 feeds and drains it with
`OUT LINE, n` and `IN LINE, n` (operand code 13). Other cores see LINE as
NULL. With it, a USB low-speed device fits on one core, and 10BASE-T receive
becomes possible.

| Register | Address | Fields |
|---|---|---|
| LINECFG | 0x080C | `[0]` EN, `[2:1]` CODE (0 NRZ, 1 NRZI, 2 Manchester), `[5:3]` STUFF_K (0 = off), `[6]` STUFF_ONES, `[7]` DIFF, `[9:8]` END, `[12:10]` END_BITS, `[13]` IDLE, `[14]` RX_EN |
| LINEDIV | 0x080D | `[15:8]` INT, `[7:0]` FRAC: TX clocks per symbol (≥ 2); `[31:16]` RX clocks per bit (≥ 4) |
| LINEPINS | 0x080E | `[4:0]` TXP, `[12:8]` RXP; with DIFF, TXN = TXP + 1 and RXN = RXP + 1 (mod 32) |
| LINESTAT | 0x080F | read-only: `[1:0]` TX entries queued, `[13:8]` RX bits available, `[16]` TX active, `[17]` RX in a frame, `[18]` RX frame end pending, `[19]` RX overflow (sticky until EN = 0) |

A symbol is a bit in NRZ and NRZI, and half a bit in Manchester. Writing
LINECFG with EN = 0 empties both queues and returns the unit to idle.

Enable the unit before its receiver when RX may idle high: write LINECFG with
EN = 1 and RX_EN = 0 first, then with RX_EN = 1. The receiver starts a frame on
any transition of `rx` against the level it saw in the previous enabled cycle.
That level is cleared to 0 at reset and by a LINECFG write with EN = 0, and is
not updated while EN = 0 (`src/pe_line.sv`). Setting EN and RX_EN in one write while `rx` is high
therefore starts a frame at once, with no edge on the wire (a phantom frame).
With EN set first, the unit has sampled `rx` before RX_EN is set. The shipped
USB and 10BASE-T settings idle low and are not affected.

**Core 0 side.**

* `OUT LINE, n` queues the `n` bits OUT produced (§4.4) as one entry, to be
  sent in the order they left the OSR (`data[0]` first if OUT_SHIFT_RIGHT,
  else `data[n-1]` first). The TX queue holds two entries; it stalls while
  both are taken.
* `IN LINE, n` takes `n` received bits, oldest first, into the ISR as IN does
  (the oldest bit is shifted in first), with T = 0. If fewer than `n` are
  available and a frame end is pending, it takes the `k < n` that are there
  (possibly none), shifting by `k`, sets T = 1 and clears the pending end.
  Otherwise it stalls.
* The RX queue has no frame boundaries: a frame end is one pending flag, not
  a position. Bits of a following frame that arrive before core 0 has taken
  the end are queued behind the earlier frame's bits and are returned with
  T = 0; the end is then reported once for both. Core 0 must take the end
  before the next frame's first bit.

**Transmitter** (each enabled cycle; outputs change on the following cycle):

```
idle:      if the queue is not empty: start (load the next bit, below)
sending:   if the symbol counter is 0:
             reload it (the fractional divider of §4.1 with INT/FRAC)
             Manchester, first half done:  second half (level = bit)
             ending:   one end symbol fewer; at 0, release the pins
             else:     load the next bit
           else: count down
next bit:  if STUFF_K and the run reached STUFF_K: send a stuff bit
             (STUFF_ONES: a 0 after K ones; else the complement of the last
             K equal bits); the run restarts with it
           elif the queue has a bit: take it; update the run
           else: end: drive END for END_BITS bits (0: release now)
           NRZ: level = bit; NRZI: level toggles for a 0;
           Manchester: first half, level = !bit (802.3: a 1 is low then high)
```

The run counts consecutive equal data bits (STUFF_ONES: consecutive ones). A
stuff bit is sent even after the last queued bit. TXP = level; with DIFF,
TXN = !level. The line starts each frame from IDLE. END is one of:

* 0: release;
* 1: SE0 (TXP = TXN = 0) for END_BITS bits, then IDLE for one bit (a USB EOP);
* 2: high (TXP = 1, TXN = 0) for END_BITS bits (10BASE-T TP_IDL);
* 3: hold the last level for END_BITS bits.

While the transmitter is active it drives TXP (and TXN) as outputs,
overriding pin ownership. When it releases them, the pins show the PIN_OUT and
PIN_OE registers again. Those (or open drain and a pull-up) must hold the line
at the IDLE level between frames, or the receiver misses the first edge.
Write those idle levels into PIN_OUT (TXP = IDLE and, with DIFF, TXN = !IDLE;
PIN_OE = 0 where a pull-up holds the line) before enabling the unit. With
PIN_OUT at 0, TXN's output value falls in the same clock in which its enable
turns off, by separate paths; if the enable is the slower one, the pad drives
a short low pulse on a line the pull-up holds high. Zero-delay simulation
does not show it and nothing has measured it.

**Receiver** (each enabled cycle with RX_EN; P = RX clocks per bit, `rx` =
RXP from `pins_in`):

```
idle:     a transition on rx starts a frame
NRZ/NRZI: a transition sets the sample counter to P/2, or to P/2 - 1
          if the falling-edge sample (below) already showed it;
          otherwise at 0 it samples and reloads P, else counts down
          sample: with DIFF, RXP = RXN = 0 (SE0) ends the frame;
                  bit = rx (NRZ), or 1 if rx equals the last sample (NRZI)
          without a transition for STUFF_K + 2 bits (8 if STUFF_K = 0): end
Manchester: a tracked phase (below) predicts the next mid-bit transition;
          a transition at most a quarter bit before the prediction (3/8 bit
          while locking) is the mid-bit one: bit = rx after it. Earlier
          transitions are bit boundaries. The frame's first transition counts
          as mid-bit, so a frame must start with a bit whose first half is the
          idle level (a 1 after a low line, as the 10BASE-T preamble does).
          No mid-bit transition until half a bit after the prediction: end.
bit:      if STUFF_K and the run reached STUFF_K: drop it as a stuff bit
          (if it isn't the expected one: end the frame); else queue it
```

**NRZ/NRZI sample point.** A pad edge reaches `pins_in` 1 to 2 clocks after
it happens (the synchroniser, §2). The falling-edge sample (below) tells which
half of that clock it fell in: if it fell before the falling edge, the counter
starts one clock shorter. So the sample lands 1.5–2.5 clocks after the real
edge instead of 2–3, centred in the bit at P = 4 (USB full speed at 48 MHz:
an edge-to-edge interval may shrink by about 31 ns instead of 21; USB allows
18.5). An internal pin's falling-edge sample equals `pins_in`, so it always
takes the shorter count, which is harmless with no analog edge. P ≥ 4 keeps the
count from wrapping (it is 16 bits, mod 2^16). With the RX pad in
`SYNC_BYPASS` everything happens a clock earlier (an asynchronous line such
as USB should not use the bypass).

**Manchester timing.** The RX pin is sampled at both clock edges: a pad pin
(P0–P7, P16–P20) also at the falling edge, half a clock before the
synchronized sample it is read as (the first flop's with `SYNC_BYPASS`, §2) (internal pins change only at rising edges), so each
transition is placed in one half of a clock. That placement assumes a project
clock with a 50 % duty cycle: the falling-edge sample is counted as exactly
half a clock before the rising one. With the falling edge at 1/3 or 2/3 of
the period, the two sampling intervals at 50 MHz are 6.7 and 13.3 ns instead
of 10 and 10, so the worst placement error grows from 5 to 6.7 ns, and the
difference comes off the jitter the receiver tolerates (arithmetic, not
simulated; the demo board's clock duty is not measured). The phase `q`, in 1/64
half-cycles, counts from the predicted next mid-bit transition (P ≤ 4095;
higher bits of the RX period are ignored for Manchester):

```
start:     q = age - B            B = 128·P (one bit); age = 96 if the
                                  transition came before the falling-edge
                                  sample (1.5 half-cycles ago), else 32
each clock: q += 128
transition: e = q - age
           e ≥ -48·P (n < 32) or -32·P: mid-bit; q = q - B - round(e / 2^g),
           g = 1, 2, 3, 4, 5 for n = 0-5, 6-11, 12-17, 18-23, 24 and up; n += 1
no mid-bit transition and q ≥ 64·P: end of frame
```

So the loop locks on the first mid-bit transitions with a wide window and a
fast loop gain, then follows the sender with gain 1/32 and a quarter-bit
window: it measures each transition against a prediction rather than against
the previous (also jittered) transition. At 50 MHz (P = 5) it receives
10BASE-T with 802.3's ±13.5 ns of edge jitter and ±200 ppm (a one-off model
sweep when the loop was added: 30/30 frames at ±15 ns; the regression tests
run ±13.5 ns). The wide window holds for the first 32 mid-bit
transitions, which the 802.3 preamble's 62 alternating bits cover; a sender
without a preamble works with up to about ±7 ns of jitter there.

The RX queue holds 32 bits. Bits beyond that are dropped and set the overflow bit.
The end of a frame sets the pending end that `IN LINE` reports.

## 5. Instruction encoding

All instructions are 32 bits:

```
 31      27 26            19 18                           0
+----------+----------------+------------------------------+
|  opcode  |  side / delay  |           operand            |
+----------+----------------+------------------------------+
```

Reserved operand bits should be 0. The assembler emits 0 and the hardware
ignores them. Reserved opcodes execute as NOP and complete.

| Op | Mnemonic | Operand layout                                                             |
|----|----------|----------------------------------------------------------------------------|
| 0  | `JMP`    | `[18:15] cond  [14:10] sel  [9:0] addr`                                    |
| 1  | `WAIT`   | `[18:16] kind  [15:11] idx  [10] timeout  [9:8] treg  [7] clear  [6] qen  [5] qpol  [4:0] qpin`; kind 7: `[15:14] rref  [10] timeout  [9:8] treg  [7:0] mask` |
| 2  | `IN`     | `[18:15] src  [4:0] count (0 = 32)`                                        |
| 3  | `OUT`    | `[18:15] dst  [4:0] count (0 = 32)`                                        |
| 4  | `PUSH`   | `[18] iffull  [17] block`                                                  |
| 5  | `PULL`   | `[18] ifempty  [17] block`                                                 |
| 6  | `MOV`    | `[18:15] dst  [14:13] op  [12:9] src`; op 3: table read                    |
| 7  | `SET`    | `[18] pindirs  [4:0] value`                                                |
| 8  | `LDI`    | `[18] 0  [17:16] rd  [15:0] imm`                                           |
| 8  | `CMPW`   | `[18] 1  [17:16] imm[15:14]  [15:14] rd  [13:0] imm[13:0]`                 |
| 9  | `ALU`    | `[18:16] aop  [15:14] rd  [13] imm  [12:0] imm13 / [1:0] rs`               |
| 10 | `PIN`    | `[18:17] action  [4:0] pin`                                                |
| 11 | `FLAG`   | `[18] clear  [17] toggle  [2:0] idx`                                       |
| 12 | `HALT`   | —                                                                          |
| 13 | `CALL`   | as JMP: `[18:15] cond  [14:10] sel  [9:0] addr`                            |
| 14–31 | —     | reserved                                                                   |

v0.3's additions (CMPW, `jmp !t`, the table read, `flag tog`, source 15)
take bits that v0.2 marked reserved or ignored: LDI's `[18]`, FLAG's `[17]`,
MOV op 3, JMP/CALL `sel` with cond 0, operand code 15 as a source. Opcodes
14–31 stay reserved.

### 5.1 Operand codes (`src` / `dst`)

| Code | Name     | as source                                  | as destination                               |
|------|----------|--------------------------------------------|----------------------------------------------|
| 0–3  | R0–R3    | zero-extended to 32 bits                   | low 16 bits                                  |
| 4    | PINS     | `rotr(pins_in, IN_BASE)`                   | `OUT_COUNT` pins from `OUT_BASE` → `pin_out` |
| 5    | PINDIRS  | 0                                          | `OUT_COUNT` pins from `OUT_BASE` → `pin_oe`  |
| 6    | ISR      | ISR                                        | ISR (and `ISR_CNT = 0`)                      |
| 7    | OSR      | OSR                                        | OSR (and `OSR_CNT = 0`); not an OUT destination |
| 8    | NULL     | 0                                          | discard                                      |
| 9    | STATUS   | `[3:0]` TXF level, `[7:4]` RXF level, `[8]` Z, `[9]` C, `[10]` T | discard            |
| 10   | FLAGS    | `{24'b0, F7..F0}`                          | discard                                      |
| 11   | PC       | `{22'b0, PC}`                              | jump to `{PC[9:8], value[7:0]}`: in the core's own bank |
| 12   | CRC      | `CRC` (32 bits)                            | `CRC = value & CRC_MASK` (§4.5)              |
| 13   | LINE     | IN: received bits (§4.7; core 0)           | OUT: queue bits to transmit (§4.7; core 0); MOV: discard |
| 14   | LR       | `{22'b0, LR}`                              | MOV: `LR = value[9:0]`; OUT: discard (the assembler rejects it) |
| 15   | TICKS    | `{16'b0, TICKS}` (§4.1)                    | discard (the assembler rejects OUT)          |

A PC write by MOV or OUT is **bank-relative**: it keeps the bank bits of the
PC, so a computed jump or a RET from a table assembled at address 0 works on
any core. (v0.2 jumped to `value[9:0]` and faulted outside the bank.) RET
(`MOV PC, LR`) is unchanged whenever the CALL's link is in its bank: for
every CALL except one in the bank's last word with no wrap there, whose link
is the next bank's first word (core 3's word 1023: word 0). v0.2's RET went
there and faulted; v0.3's goes to word 0 of the core's own bank.

For a PINS/PINDIRS destination, pin `(OUT_BASE + i) mod 32` gets `value[i]`
for `0 ≤ i < OUT_COUNT`.

### 5.2 Instruction semantics

**JMP cond, sel, addr.** If `cond` holds, the next PC is `addr`.

| cond | Syntax     | Holds when                                                  |
|------|------------|-------------------------------------------------------------|
| 0    | (none)     | always (`sel` = 0; any `sel` other than 1)                  |
| 0    | `!t`       | `sel` = 1: T == 0                                           |
| 1    | `!rN`      | `R[sel[1:0]] == 0`                                          |
| 2    | `rN`       | `R[sel[1:0]] != 0`                                          |
| 3    | `rN--`     | `R[sel[1:0]] != 0`; the register is decremented either way (0 → 0xFFFF) |
| 4    | `pin p`    | `pins_in[sel] == 1` (absolute pin)                          |
| 5    | `!pin p`   | `pins_in[sel] == 0`                                         |
| 6    | `z`        | Z == 1                                                      |
| 7    | `!z`       | Z == 0                                                      |
| 8    | `c`        | C == 1                                                      |
| 9    | `!c`       | C == 0                                                      |
| 10   | `t`        | T == 1                                                      |
| 11   | `!osre`    | `OSR_CNT < PULL_THRESH`                                     |
| 12   | `txne`     | TXF not empty                                               |
| 13   | `rxf`      | RXF full                                                    |
| 14   | `f k`      | `F[sel[2:0]] == 1`                                          |
| 15   | `!f k`     | `F[sel[2:0]] == 0`                                          |

All 16 conditions were taken, so `!t` (the inverse of `t`, for "the WAIT was
met") lives in cond 0, whose `sel` field v0.2 ignored. `call !t` is the same.

**CALL cond, sel, addr** (opcode 13). Exactly JMP: the same fields and
conditions, and `rN--` decrements either way. When the condition holds it also
links: `LR` = the PC the core would have gone to without the jump
(`WRAP_BOTTOM` if `PC == WRAP_TOP`, else `PC + 1`). **RET** is `MOV PC, LR`
(assembler `ret`). There is one link register and no stack: a subroutine that
calls another saves LR first (`mov r3, lr` … `mov lr, r3`), which costs two
instructions per extra level. Neither the host nor a restart touches LR, and
it is not on the host bus.
Why one register: protocol firmware rarely nests (the shared pieces of
`i2c_device` are leaves), and a 10-bit register costs 10 flops and a 2:1
multiplexer in front of them, plus one input on the source multiplexer. A
2-entry stack would double the flops and add a pointer and a second
multiplexer level for no firmware that needs it. CALL reuses JMP's decode and
condition logic, so the opcode costs one compare.

**WAIT kind, idx [qualifier] [clear] [timeout].** Stalls until the condition
holds. `p = idx` is an absolute pin; `k = idx[2:0]` is a flag.

| kind | Syntax            | Base condition                                        |
|------|-------------------|-------------------------------------------------------|
| 0    | `wait 1 pin p`    | `pins_in[p] == 1`                                     |
| 1    | `wait 0 pin p`    | `pins_in[p] == 0`                                     |
| 2    | `wait rise p`     | a 0→1 transition of `p` has been observed             |
| 3    | `wait fall p`     | a 1→0 transition has been observed                    |
| 4    | `wait edge p`     | any transition has been observed                      |
| 5    | `wait 1 flag k`   | `F[k] == 1`; with `clear`, the flag is cleared when the WAIT completes |
| 6    | `wait 0 flag k`   | `F[k] == 0`                                           |
| 7    | `wait pins != rN [mask m]` | `(rotr(pins_in, IN_BASE)[7:0] ^ R[rref][7:0]) & mask != 0` (see below) |

**Pin-set difference** (kind 7). The 8 pins from `IN_BASE` (the low byte of
the `PINS` source), masked by `mask`, are compared with the low byte of
`R[rref]` (`rref = x[15:14]`, which is `idx[4:3]`; `idx[2:0]` are reserved, 0). Kind 7 has no
qualifier and no `clear`: its operand bits `[7:0]` are the mask. The condition
`D` is a level, checked on every attempt including the first, so a WAIT that
starts while the pins already differ completes at once. While the WAIT is in
progress, every enabled cycle (tick or not) also sets the sticky `event` bit
when `D` holds, as an edge WAIT does (below), and the WAIT completes on a tick
where `D || event`. So a difference that lasts a single clock is caught even
when the core ticks slowly. With a timeout, `R[treg]` counts the waiting ticks
down, which makes it the timestamp of the change: started at `N`, it ends at
`N − k` when the WAIT completes on its *k*-th tick after the first attempt
(`la_capture` timestamps edges to the tick this way). The reference is read
every cycle; if `rref = treg`, the decrements count.
Why a register reference and not "a change since the WAIT began": the
firmware records a sample, then waits for the pins to differ from *that
sample*, so a change between the sample and the WAIT's first attempt is still
caught (on the first attempt). Why a register and an immediate mask: the
reference needs a register anyway, and an 8-bit mask fills the operand bits
the qualifier uses; the comparison reuses the `PINS` rotator, the edge
tracker's event bit and the ALU's register selector: `rref` sits where ALU
puts `rd` (bits [15:14]), so only an 8-bit XOR/AND/OR is new. (With its own
selector on bits [12:11] the routed core had about 1 % more wire in
`flow/core_route.sh` runs at three densities.)

**Qualifier** (`qen = 1`, syntax `if pin q == v`, kinds 0–6): `Q = (pins_in[qpin] == qpol)`.
For level kinds (0, 1, 5, 6) the condition is `base && Q`, evaluated on the tick.
For edge kinds, a transition counts only if `Q` holds in the same clock cycle
as the transition.

**Edge tracking.** A WAIT is *in progress* from its first stalled attempt
until it completes, or until the host writes PC or restarts the core. The
first attempt samples `prev = pins_in[p]`, clears the sticky `event` bit, and
never completes for edge kinds. After that, every enabled clock cycle (tick
or not):

```
ev    = transition(prev, pins_in[p]) && (!qen || Q)     // rise: !prev && cur, fall: prev && !cur, edge: prev != cur
                                                        // kind 7: ev = D (the pin-set difference)
done  = event || ev                                     // used if this cycle is a tick
event = event || ev;  prev = pins_in[p]                 // (prev follows pin idx for every kind)
```

So edges are caught at full clock resolution even when the core ticks slowly.
Only edges that happen after the WAIT began count. (Kind 7 also completes on
its first attempt if `D` holds then; a stalled first attempt clears `event`
like the others.)

**Timeout** (`timeout = 1`) uses `R[treg]` as a tick budget. On each tick
where the WAIT attempts but its condition doesn't hold:

* If `R[treg] == 0`, the WAIT completes with `T = 1`.
* Otherwise `R[treg] -= 1` and the WAIT stalls.

If the condition holds, the WAIT completes with `T = 0`. So `ldi r3, N`
followed by `wait … timeout r3` gives up after N + 1 unsuccessful ticks.
On a pin that never meets the condition this is a delay whose length is
computed at run time: P15 always reads 0 (§2), so `wait 1 pin 15 timeout rN`
takes `R[N]` + 1 ticks and leaves the register at 0.

**IN src, n.** Shift *n* bits of `src` into ISR (§4.4).

**OUT dst, n.** Shift *n* bits out of OSR (§4.4) and write `data` to `dst`
(§5.1). A PC destination jumps. An ISR destination sets ISR and
`ISR_CNT = n`. OSR, STATUS and FLAGS are not OUT destinations: the shift
happens and `data` is discarded, as for NULL. The assembler rejects them.

**PUSH [iffull] [block|noblock]** (default `block`):

1. If `iffull` and `ISR_CNT < PUSH_THRESH`, do nothing.
2. Otherwise, if RXF is full: stall if `block`; else complete and clear ISR,
   dropping the data.
3. Otherwise push ISR, then clear ISR and ISR_CNT.

**PULL [ifempty] [block|noblock]**:

1. If `ifempty` and `OSR_CNT < PULL_THRESH`, do nothing.
2. Otherwise, if TXF is empty: stall if `block`; else `OSR = R0` and
   `OSR_CNT = 0`.
3. Otherwise `OSR = pop(TXF)` and `OSR_CNT = 0`.

After a `pull noblock` the OSR looks full either way, so it cannot answer
"was a word waiting?": test `jmp txne` before the pull.

**MOV dst, op src.** `value = op(src)`, where op 0 = none, 1 = invert (`~`,
32-bit) and 2 = bit-reverse (`::`, 32-bit). The value is then written to
`dst` (§5.1). MOV does not touch flags. Op 3 is the table read.

**Table read: `MOV OSR, [src]`** (MOV op 3, `dst` = 7). It reads the word at
`{PC[9:8], src[7:0]}`, that is index `src[7:0]` of the core's own bank, into
the OSR, with `OSR_CNT = 0`. The word comes through the core's fetch port, so
it arrives one clock later:

* the MOV completes on its tick as any MOV does (side-set, delay, next PC);
  it writes nothing else;
* on the next clock the bank returns the word, and at the end of that clock
  it is in the OSR. That clock belongs to the read: if it is one of the
  core's ticks, the core spends it there (no instruction is attempted and a
  delay doesn't count down). So at CLKDIV 1 a table read takes 2 + *delay*
  ticks; at INT ≥ 2 the clock is never a tick and it takes 1 + *delay*;
  at INT 1 with a fraction it is a tick unless the divider's carry
  stretched that period. At INT 0 it is a tick exactly when the MOV's
  tick generated fractional carry (the modulo-65536 reload in §4.1);
* the write happens whether or not the core is enabled in that clock. A
  restart in that clock wins (the OSR is cleared), and a host write to the
  core's PC in the MOV's own clock cancels it (the OSR keeps its value; the
  fetch port serves the host's PC);
* a host read of the OSR in that clock returns the old value.

Other `dst` values with op 3 are reserved and behave as OSR; the assembler
only emits `mov osr, [src]`. Only the OSR: a register load is
`mov osr, [r1]` then `mov r0, osr`. A table word is any 32-bit value, written
with `.data` (docs/asm.md). Why this shape: the address goes out on the
jump path MOV PC already has (bank-relative, so the address multiplexer in
front of the SRAM is v0.2's), and the only new datapath is the OSR's input
from the SRAM output, one more load on each of its 32 bits.

**SET pins|pindirs, v.** Write `v` to `SET_COUNT` pins from `SET_BASE`.

**LDI rd, imm16** (`[18]` = 0). `R[rd] = imm16`.

**CMPW rd, imm16** (LDI with `[18]` = 1; assembler `cmp rN, K` for
K ≥ 8192, or `cmpw rN, K`). `Z = (R[rd] == imm16)`, `C = (R[rd] < imm16)`,
as ALU `cmp`; no register is written. The immediate is split,
`imm16 = {x[17:16], x[13:0]}`, so that `rd` sits in `[15:14]` as in ALU and
WAIT kind 7 and shares their register selector. It is for the 16-bit
constants a 13-bit ALU immediate can't hold (USB token filters, the 802.3
SFD pattern, LIN masks in compares).

**ALU aop, rd, (rs | #imm13).** Compute on `a = R[rd]` and `s`, where
`s = imm ? zext(imm13) : R[rs]`:

| aop | Mnemonic | Result written to rd     | Z            | C                         |
|-----|----------|--------------------------|--------------|---------------------------|
| 0   | `add`    | `a + s` (16 bit)         | result == 0  | carry out of bit 15       |
| 1   | `sub`    | `a − s`                  | result == 0  | borrow (`a < s` unsigned) |
| 2   | `and`    | `a & s`                  | result == 0  | 0                         |
| 3   | `or`     | `a \| s`                 | result == 0  | 0                         |
| 4   | `xor`    | `a ^ s`                  | result == 0  | 0                         |
| 5   | `shl`    | `a << s[3:0]`            | result == 0  | 0                         |
| 6   | `shr`    | `a >> s[3:0]` (logical)  | result == 0  | 0                         |
| 7   | `cmp`    | — (like sub, no write)   | `a == s`     | `a < s`                   |

**PIN p, action.** Direct control of one absolute pin:

* 0 = `lo`: `pin_out = 0`, `pin_oe = 1`
* 1 = `hi`: `pin_out = 1`, `pin_oe = 1`
* 2 = `toggle`: `pin_out ^= 1`
* 3 = `hiz`: `pin_oe = 0`

**FLAG set|clr k.** Set or clear global flag `F[k]` (`[17]` = 0).

**FLAG tog k** (`[17]` = 1; `[18]` is ignored). A set of `F[k]` if this core
sees it 0 at the start of the cycle, else a clear. It goes through the
normal set and clear of §5.3, so it needs no new wire to the flag register,
and it is not atomic against another core's or the host's write to the same
flag in the same cycle (a set wins). Used for a per-endpoint DATA0/DATA1
toggle in one word.

**HALT.** The core stops with `STATUS.halted = 1` until it is restarted.

### 5.3 Cycle semantics and conflicts

The whole chip is one synchronous state machine. Every core, the host bus and
the pin/flag logic read the state at the start of cycle *t*, and their
effects combine into the state for cycle *t + 1*.

* Host register writes in cycle *t* take effect for cycle *t + 1*. The core
  uses the old configuration during *t*.
* A host write to R0–R3 or PC overrides the core's own write to that register
  in the same cycle. A host PC write also cancels any pending delay and any
  in-progress WAIT, and a table read the core issues in the same cycle (§5.2).
* A `CTRL` write is the exception: it is registered first, so a write in
  cycle *t* acts in cycle *t + 1*. Its restart or FIFO clear overrides
  everything that core (or that FIFO) would do in *t + 1*, and its enable
  takes effect for *t + 2*. (This keeps the host address decode out of the
  cores' execute path. The SPI host cannot observe the extra cycle.)
* FIFO full/empty are evaluated at the start of the cycle. A host push to a
  full TXF is dropped even if the core pops in the same cycle, and a core
  can't pull a word the host pushes in the same cycle.
* Global flags: `F(t+1) = (F(t) & ~clears) | sets`, over all cores and the
  host. When a set and a clear land in the same cycle, the set wins.

## 6. Host interface

### 6.1 Host port (SPI, 1-bit or quad)

SPI mode 0 (CPOL = 0, CPHA = 0), MSB first, `CS_n` active low.
**Source-synchronous:** SCK clocks the port's shift registers directly, so the
logic takes SCK at up to the system clock: about 50 Mbit/s in 1-bit mode and
200 Mbit/s wire rate in quad mode at 50 MHz (`test_host_port_fast` measures
193 Mbit/s payload for a quad burst in RTL simulation). What a board can run
also depends on pad and board delays, which nothing has measured; STA at the
tile's pins, and the delays it assumes, are under *Pad timing* below.

| Line | 1-bit | Quad |
|---|---|---|
| `ui[7]` | CS_n | CS_n |
| `ui[6]` | SCK | SCK |
| `ui[5]` | MOSI | IO3 (MSB of each nibble, and the command bit) |
| `ui[4:2]` | protocol inputs | IO2..IO0 (host to chip) |
| `uo[7]` | MISO | IO3 |
| `uo[6:4]` | protocol outputs | IO2..IO0 during a quad read's data, else the cores' |

The host samples on SCK rises and changes its outputs on SCK falls; so does
the chip. Each transaction (CS_n low → high) is:

```
cmd[7:0]  addr[15:0]  [8 dummy SCK, reads only]  32-bit words...
```

The command byte is always sent 1-bit on IO3. After a quad command, the
address and data move 4 bits per SCK (IO3 = MSB).

| cmd  | Quad cmd | Name          | Data                                              |
|------|----------|---------------|---------------------------------------------------|
| 0x02 | 0x42 | WRITE         | 32-bit words; addr increments after each              |
| 0x0A | 0x4A | WRITE_FIXED   | 32-bit words, all to addr (FIFO bursts)               |
| 0x03 | 0x43 | READ          | after 8 dummy SCK, 32-bit words; addr increments      |
| 0x0B | 0x4B | READ_FIXED    | after 8 dummy SCK, 32-bit words, all from addr        |

* **Quad commands** are accepted only while `HOSTCFG.QUAD_EN` = 1, which a
  1-bit write sets; otherwise they are ignored like unknown commands. Change
  `QUAD_EN` only between transactions. The pins it borrows
  (`ui[4:2]`, `uo[6:4]`) are the board designer's to give up.
* **Writes** happen when the last bit of each word has been received.
* **Reads:** the 8 dummy SCK let the port fetch the first word, and it keeps
  one word ahead after that. Read data is captured (a *snapshot*) before the
  word is sent. A word's side effect (a FIFO pop) happens only once its last
  bit has been clocked out. Ending the transaction (or aborting mid-word)
  cancels the words fetched ahead. So FIFO reads lose nothing. On the
  internal host bus this is three operations, at most one per cycle and at
  most two words outstanding:
  * `snap` captures the data at an address. At a core's FIFO address it
    reserves the next unread RXF entry (the head, or the one after a real
    reservation) and records whether it was a real entry; an empty or joined
    FIFO reads 0.
  * `commit` marks the oldest snapped word as sent, and pops it if it was real.
  * `cancel` (the transaction ended) drops all reservations; so does a FIFO
    clear.

  A word the core pushes while the host reads an empty RXF (and gets 0)
  stays for the next read.
* **Unknown commands** are ignored until CS_n goes high.

Timing, in system clocks (clk), at any phase between SCK and clk:

| Parameter | Min |
|---|---|
| SCK period | 1 (SCK ≤ clk) |
| SCK high / low time | 0.5 each |
| CS_n low to the first SCK rise | 1 |
| last SCK fall to CS_n high | 1 |
| CS_n high between transactions | 4 |
| CS_n high after global reset release, before starting SCK | 7 |

Global reset aborts a selected transaction, including pending reads. Keep CS_n
high for at least seven clk cycles after reset release. If held low through
reset, all continuing SCK activity is ignored until CS_n returns high. Reset
assertion works with SCK stopped. After reset release the clk side accepts
host-port events only once it has seen CS_n high for three clk cycles, and it
starts sampling only after the reset synchroniser's two clocks
(`src/project.v`, `src/pe_hostport.sv`): five cycles in all, with no margin for
where the release falls between clock edges, so a host that starts exactly
five cycles after the pin is released can have its first transaction ignored.
Seven cycles give two cycles of margin. The SCK side resets when CS_n rises,
as between any two transactions.

Words cross from the SCK domain to clk through 2-flop synchronizers, and their
data is held for at least 8 SCK, longer than the crossing. SDC bounds all
cross-clock datapaths to one clk period; unrelated cross-clock hold checks
alone are cut. This requires post-route verification on the selected build.
`test_host_port_fast` runs both modes at SCK = clk and clk/2 at random
phases. `test_spi_port_timing` sweeps slower SCK, duty cycles and CS timing.
Those digital tests don't establish the physical sampling margin below.

**Pad timing.** Each data line gets one SCK phase: the read data the SCK
low time, MOSI/IO the low time too (from the host's fall to the chip's
rise). That is half an SCK period at 50 % duty, which the SDC assumes; the
table above allows any duty with high and low ≥ 0.5 clk. The chip's input
flops take MOSI/IO on SCK rises, and its output register `osh` changes on
falls (`src/pe_hostport.sv`). The host changes MOSI/IO on falls and samples
MISO/IO on rises. CS_n resets the SCK side while high, so its edges must keep
the clk distances in the table above from SCK's edges. The signoff SDC
(`src/protoemu.sdc`) times exactly this at the tile's pins, with labelled
assumptions in place of measurements:

* **MOSI/IO** change within ±1 ns of the SCK fall (`PROTOEMU_HOST_SKEW_NS`).
  SCK and the data are assumed to have equal flights, so the flight cancels;
  a mismatch spends input margin (several ns are left, docs/physical.md).
* **CS_n** changes at least 1 clk before the next SCK rise and 1 clk after
  the last fall (setup and recovery, hold and removal).
* **MISO/IO out:** SCK's flight in, the data's flight back
  (`PROTOEMU_HOST_BOARD_NS`, 2 ns each way) and the host's 1 ns setup must
  fit in the SCK low time after the chip's fall. The 2 ns stands for a short
  board trace. Tiny Tapeout's pads and pin mux are not in it.

STA with those defaults, not silicon (docs/physical.md, *Host-port pad
timing*): every host-port check closes at SCK = clk = 50 MHz, on the
signed-off 6x4 run (extracted parasitics) and on a 3-core layout
(GRT-estimated). The read data is the tight path, so **at 50 MHz SCK's
flight in plus the data's flight back, between the host's pins and the
tile's, may total at most about 7.2 ns (6x4) or 6.8 ns (3-core,
GRT-estimated)**: 3.6 and 3.4 ns each way if the two are equal. That delay
includes the pads, the pin mux and the board, and nothing has measured them
on IHP. A larger one-way delay D needs a longer SCK low time:
t_low ≥ 1.96 + 0.25 + 2D + 1 ns on the 3-core layout, so at 50 % duty
T_sck ≥ 2 (1.96 + 0.25 + 2D + 1) ns.

**What that means on this process.** Signoff assumes a 4 ns round trip
outside the tile (2D = 4 ns, the 2 ns each way above). Tiny Tapeout's
estimate for this process, as the competition's FAQ quotes it, is about
10 ns round trip through the pads and mux. It is an estimate with no silicon
behind it. With 2D = 10 ns and no board delay,
t_low ≥ 1.96 + 0.25 + 10 + 1 = 13.2 ns, so read data closes up to about
38 MHz SCK at 50 % duty and not at SCK = clk = 48 MHz (10.4 ns low, which
leaves 7.2 ns for the round trip). Reads at SCK = clk/2 have margin: at
24 MHz the low time is 20.8 ns and leaves 17.6 ns. Writes are not limited by
the round trip, because SCK and the data travel the same way.
`quad_spi.py` defaults to SCK = clk/8 (6 MHz at 48 MHz), because the demo
board's pad and mux delays are unmeasured, and takes up to clk/2 when asked
(`sck_hz=`). The 1.96 ns is the earlier 3-core
layout's (GRT-estimated); the release layout's own figure is not recorded.
Until a board measurement exists, SCK = clk is shown in RTL simulation and
in FPGA fabric (not silicon) only.

### 6.2 Register map (32-bit word addresses)

| Address            | Name         | Access | Description                                  |
|--------------------|--------------|--------|----------------------------------------------|
| 0x0000–0x03FF      | IMEM         | W      | instruction words                            |
| 0x0400 + 0x20·c    | core *c* block | —    | see below                                    |
| 0x0800             | ID           | R      | `0x5045BC03`: B = NBANKS, C = NCORES, 03 = v0.3 (below) |
| 0x0801             | CTRL         | RW     | `[3:0]` enable; write-only, self-clearing: `[11:8]` restart, `[19:16]` FIFO clear |
| 0x0802             | FLAGS_SET    | RW     | R: flags; W: set bits where 1                |
| 0x0803             | FLAGS_CLR    | RW     | R: flags; W: clear bits where 1              |
| 0x0804             | SYNC_BYPASS  | W      | `[7:0]` P0–P7, `[20:16]` P16–P20: read the pad through one synchroniser flop instead of two (§2); reset 0. (Was BANK_OWNER.) |
| 0x0805             | PIN_OWNER_LO | W      | `[2i+1:2i]` owner of pin i (0–15)            |
| 0x0806             | PIN_OWNER_HI | W      | owner of pin 16+i                            |
| 0x0807             | OD_MASK      | W      | `[7:0]` open-drain enable for P0–P7          |
| 0x0808             | PINS         | R      | `pins_in[31:0]`                              |
| 0x0809             | PIN_OUT      | RW     | `pin_out[31:0]`; a write replaces it (see below) |
| 0x080A             | PIN_OE       | RW     | `pin_oe[31:0]`; a write replaces it          |
| 0x080B             | HOSTCFG      | W      | `[0]` QUAD_EN: accept quad commands (§6.1)   |
| 0x080C             | LINECFG      | W      | line unit configuration (§4.7)               |
| 0x080D             | LINEDIV      | W      | line unit TX/RX timing (§4.7)                |
| 0x080E             | LINEPINS     | W      | line unit pins (§4.7)                        |
| 0x080F             | LINESTAT     | R      | line unit status (§4.7)                      |

**ID.** `[31:16]` = 0x5045 ("PE"), `[15:12]` NBANKS, `[11:8]` NCORES,
`[7:0]` the ISA version, 0x03. The 3-core 8x4 build reads `0x50453303`, its
a two-core build `0x50452203`; v0.2 builds (the 6x4 build and its FPGA
bitstreams) read `0x50450002`, with no geometry. Host software can so tell a
stale bitstream from the new one, and the core count from the ID.

**Configuration registers are write-only** (W: reads return 0); the host
keeps its own copy of what it wrote. State and status stay readable. Dropping
the configuration read path took a third of the chip's routing congestion away
(docs/physical.md).

Core block (offset from `0x0400 + 0x20·c`):

| Off  | Name      | Access | Fields                                                                 |
|------|-----------|--------|------------------------------------------------------------------------|
| 0x00 | CLKDIV    | W      | `[23:8]` INT, `[7:0]` FRAC (reset INT = 1)                              |
| 0x01 | PINCTRL0  | W      | `[4:0]` OUT_BASE, `[13:8]` OUT_COUNT, `[20:16]` SET_BASE, `[26:24]` SET_COUNT |
| 0x02 | PINCTRL1  | W      | `[4:0]` SIDE_BASE, `[10:8]` SIDE_COUNT, `[12]` SIDE_OPT, `[13]` SIDE_PINDIR, `[20:16]` IN_BASE |
| 0x03 | SHIFTCTRL | W      | `[0]` OUT_SHIFT_RIGHT, `[1]` IN_SHIFT_RIGHT, `[2]` AUTOPULL, `[3]` AUTOPUSH, `[4]` FJOIN_TX (§4.4), `[12:8]` PULL_THRESH, `[20:16]` PUSH_THRESH |
| 0x04 | ENTRY     | W      | `[9:0]` restart PC (reset 256·c)                                       |
| 0x05 | WRAP      | W      | `[9:0]` WRAP_BOTTOM (reset 0), `[25:16]` WRAP_TOP (reset 1023)         |
| 0x06 | CRCCTRL   | W      | `[15:0]` POLY[15:0], `[19:16]` CRC_W[3:0], `[20]` IN_TAP, `[21]` OUT_TAP, `[23]` CRC_W[4] (width − 1 = CRC_W, §4.5) |
| 0x07 | CRC       | RW     | `[31:0]` CRC register; a write stores `[31:16]` only when CRC_W ≥ 16 (§4.5) |
| 0x08 | PC        | RW     | current PC; a write sets it                                            |
| 0x09 | STATUS    | R      | `[3:0]` TXF lvl, `[7:4]` RXF lvl, `[8]` Z, `[9]` C, `[10]` T, `[12]` stalled, `[13]` halted, `[14]` fault |
| 0x0A–0x0D | R0–R3 | RW   | registers                                                              |
| 0x0E | ISR       | R      |                                                                        |
| 0x0F | OSR       | R      |                                                                        |
| 0x10 | FIFO      | RW     | W: push TXF (dropped if full); R: pop RXF (0 if empty)                 |
| 0x11 | POLY_HI   | W      | `[15:0]` POLY[31:16], the CRC polynomial's top half (reset 0, §4.5)     |

A host write to PIN_OUT or PIN_OE replaces the whole register, ignoring pin
ownership and overriding every core's writes in that cycle. It is meant for
putting pins into a known state (for example releasing open-drain lines)
before starting programs, and for host-driven GPIO.

`STATUS.stalled` is 1 when the last attempted instruction stalled. Unlisted
addresses read as 0 and ignore writes.

## 7. Reduced builds

A build may implement fewer than four cores (`NCORES`) and IMEM banks
(`NBANKS`), and chooses the FIFO depth `D` (4 or 8 words per direction;
"full" in this document means D entries). The 3-core 8x4 configuration's values
(3 cores, 3 banks, D = 8) are the defaults in `src/project.v`; a 2-core
build is the same RTL with 2 cores and 2 banks (`PE_NCORES=2`), and the 6x4 v0.2
build had 2, 2 and 8. For the parts that don't exist:

* **Missing core *c*:** its register block reads as 0 and ignores writes
  (including FIFO pushes). `CTRL.enable[c]` and `CTRL.restart[c]` are stored or
  accepted but have no effect. Pins and flags are never written by it. A pin
  owned by a missing core keeps its value unless the host writes `PIN_OUT` or
  `PIN_OE`.
* **Missing bank *b*:** host writes to it are ignored and fetches from it read
  instruction 0 (`jmp 0`), so a present core *b* without its bank jumps to 0
  and faults there (§3) unless *b* = 0.

## 8. v0.3 against v0.2

Every v0.3 addition takes encoding space v0.2 reserved ("should be 0", "the
hardware ignores them") or left unused. Every word the v0.2 assembler can
emit keeps its v0.2 meaning, except a PC write (MOV/OUT PC, RET) whose value
leaves the core's bank, and the register reset values are unchanged
(the new state, TICKS, the CRC's top half and POLY_HI, resets to 0). Every
program in `firmware/` assembles to the same words as before (checked when
the v0.3 assembler landed). What a v0.2 program can see differently:

| v0.2 | v0.3 | Who notices |
|---|---|---|
| ID `0x50450002` | `0x5045BC03` (§6.2) | host software that checks the ID |
| `MOV`/`OUT` PC: jump to `value[9:0]`, a fault outside the bank | `{PC[9:8], value[7:0]}` | only a computed jump that left its bank (which faulted) |
| RET after a CALL in a bank's last word (no wrap there): LR is the next bank's first word, a fault | word 0 of the own bank | the same: a program whose CALL ends its bank (none in `firmware/`) |
| LDI with `[18]` set: an LDI | CMPW | only a hand-made word (`.word`) with a reserved bit set |
| FLAG with `[17]` set: a set or clear by `[18]` | a toggle | the same |
| MOV op 3: a plain MOV | a table read | the same; the v0.2 assembler never emitted op 3 |
| JMP/CALL cond 0 with `sel` = 1: always | `!t` | the same; the assembler emits `sel` = 0 |
| source 15: 0 | TICKS | the same; v0.2 had no name for it |
| CRCCTRL `[23]`, offset 0x11: ignored | CRC_W[4], POLY_HI | a host that wrote reserved bits or an unlisted address |
| CRC reads `{16'b0, CRC[15:0]}` | 32 bits, the top half 0 unless W > 16 was set | the same |
