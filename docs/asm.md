# protoemu assembly (`.pasm`)

The assembler lives in `tools/pe/asm.py`. The instruction semantics are in
[isa.md](isa.md).
New here? [demos.md](demos.md) and [web/studio/index.html](../web/studio/index.html) let you assemble and simulate programs immediately.

```python
from pe import asm, host
prog = asm.assemble(open("firmware/uart_rx.pasm").read(), {"RX": 16})
writes = host.load_program(core=1, prog=prog, in_pins=16, clkdiv=host.clkdiv_for(48e6, 8 * 115200))
```

`clkdiv_for` takes the project clock: 48 MHz on the release chip, which gives
8 ticks per bit at 115200 baud with a divider of 52.08. A divider computed for
another clock (54.25 at 50 MHz) is 4 % slow at 48 MHz, more than a UART
tolerates. `load_program`'s `clkdiv=` is the CLKDIV register value that
`clkdiv_for` returns (INT << 8 | FRAC), not a ratio; the `.clkdiv` directive
and the command lines' `--clkdiv` take the ratio.

* **One program or several.** `asm.assemble(text, defines)` returns the one
  program of a file and raises `AsmError` if the file has more than one
  `.program` block. `asm.assemble_all(text, defines)` returns them all, as a
  list in file order (each has a `.name`). On the command lines,
  `--program NAME` picks one.
* **Which chip `load_program` checks against.** With neither `profile=` nor
  `chip_id=` it uses the 2-core profile (`pe.profile.TAPEOUT`), so
  `load_program(2, prog)` is refused: "core has no instruction bank in
  selected profile". For the release chip pass `profile=pe.profile.PKG3`, or
  `chip_id=` with the ID read from the chip. The command lines `pe.run` and
  `pe.export` default to the release chip (`--profile pkg3`).
* **What it writes.** The program's words and six registers of that core:
  CLKDIV, PINCTRL0, PINCTRL1, SHIFTCTRL, ENTRY and WRAP. Everything else is
  left as it was ([below](#what-a-program-file-does-not-set)).

## Lexical rules

* **Comments:** `;` or `//` to end of line. Comments may carry `@point`,
  `@deadline`, ... annotations for the timing checker
  (`python3 -m pe.timing`, see [verification.md](verification.md)); the assembler ignores them.
* **Labels:** `name:`, either on their own line or before an instruction.
* **Numbers:** decimal, `0x…` or `0b…`. Operand fields accept simple
  expressions (`+ - * / % << >> | & ~`).
* **Symbols:** from `.define`, labels, the `defines` argument of `assemble()`,
  and built-in pin names:

  | Pin name  | Logical pins |
  |-----------|--------------|
  | `uio0–7`  | P0–P7        |
  | `uo0–6`   | P8–P14       |
  | `ui0–4`   | P16–P20      |
  | `v0–7`    | P24–P31 (virtual) |
  | `p0–31`   | P0–P31       |

* **Case** matters for symbols. Mnemonics and the `.side_set` options
  accept mixed case. Spell directive names, `side`, shift options and
  `join_tx` in lowercase.

**A caller's constant wins over the file's.** A name given in `defines`, or
as `--define NAME=value` (also spelled `-D`) to `python -m pe.export`,
`pe.run` or `pe.timing`, replaces a `.define` of the same name in the file:
the file's value is a default, and later `.define`s computed from it follow
the caller's value. Until 2026-11-26 such a caller's value was ignored
without a message.

A `.define`'s expression may use the `.define`s before it, the caller's
constants and the pin names (`.define IDLE 33 * TB`, `.define HDR 3 + ABITS`
with `ABITS` from the caller). It may not use a label.

In each `.program` block, labels need distinct names from `.define` constants
and host-supplied definitions. Labels may still share names with built-in pin
aliases, as in the `p1` and `p2` Wiegand transmit loops. An instruction that
uses such a name resolves it to the label.

## Directives

| Directive | Effect |
|-----------|--------|
| `.program name` | start a program (a file may contain several) |
| `.define NAME expr` | constant; a default if the caller defines `NAME` (above) |
| `.origin addr` | load address (otherwise the host picks one) |
| `.side_set N [opt] [pindirs]` | N side-set pins (0–4); `opt` makes side-set optional per instruction; `pindirs` drives OE instead of the value |
| `.wrap_target` / `.wrap` | loop bounds: execution falls from the instruction before `.wrap` back to `.wrap_target` for free |
| `.clkdiv f` | default clock divider (e.g. `.clkdiv 52.08`: 8 ticks per bit at 115200 baud and 48 MHz) |
| `.out_pins base count`, `.set_pins base count`, `.side_pins base`, `.in_pins base` | default pin mapping |
| `.shift_out right\|left [autopull] [thresh]`, `.shift_in right\|left [autopush] [thresh]` | default shift configuration |
| `.fifo join_tx` | set SHIFTCTRL.FJOIN_TX: RXF becomes a second TX stage (2·D words of TX buffering) |
| `.word value` | raw 32-bit instruction word |
| `.data value` | a 32-bit table word for `mov osr, [src]` (v0.3): never relocated, and the loader doesn't check it as a jump (`python -m pe.export` prints the table's indices as `data=[...]` so that the board's `pe.load` doesn't either) |

Both raw-word directives accept signed or unsigned 32-bit values
(`-0x80000000` through `0xffffffff`). Negative values use two's complement.
To keep the low 32 bits of a wider expression, write `expr & 0xffffffff`.

The single pin expressions in `.side_pins uo0 + 2` and `.in_pins ui0 + 1`
select `uo2` and `ui1`. Older assemblers silently dropped everything after
the first token, so use `uo0+2` and `ui0+1` for compatibility. For directives
with several fields, separate fields with spaces and keep each expression
together, as in `.out_pins uo0+1 2` or `.shift_in left autopush 4+4`.
Use one number for `.clkdiv`. The optional `opt` and `pindirs` keywords
can appear once each in either order. Omit the syntax brackets and commas.
Both wrap directives take no argument. Use one program name without spaces.
A shift direction can have one automatic action and one threshold, in either order.
A delay needs an instruction. Both `jmp` and `call` need a condition if a comma
precedes the target. An omitted `--clkdiv` keeps the program default. Explicit
zero or infinite dividers raise a diagnostic.

Pin and shift directives are defaults. `host.load_program(..., out_pins=…)`
and friends override them.
The assembler rejects pin bases outside 0–31, OUT counts outside 0–32,
SET counts outside 0–5, and side-set counts outside 0–4. A zero count
disables that mapping; a valid mapping may wrap past P31. This prevents a
mistyped count or base from silently becoming a different register field.

Three more inputs are errors since 2026-11-26; each used to be accepted
silently or to end in a bare Python exception (`test/model/test_asm_strict.py`):

* **Operands after `nop`, `ret` or `halt`** (`nop r0`, `halt 3`): an
  `AsmError`, "takes no operands", with the line. `side` and `[d]` are still
  accepted after them.
* **A directive with too few arguments** (`.side_set`, `.clkdiv`,
  `.side_pins` or `.in_pins` with none; `.out_pins` or `.set_pins` with
  fewer than two): an `AsmError` naming the line and the number needed.
* **An override outside its register field** in `host.core_config` or
  `host.load_program`: a `ValueError`. The ranges are the directives': a pin
  base 0–31, an OUT count 0–32, a SET count 0–5, a shift threshold 1–32; and
  `clkdiv` must be a CLKDIV register value from `0x100` to `0xFFFFFF`, as
  `host.clkdiv_for` returns. Such a value used to be masked into another pin
  or count.

For Python `shift_in` and `shift_out` overrides, pass
`(right, auto, threshold)`. Both flags take booleans or integer 0 or 1.
The host and timing checker reject other values. For example, packing
`shift_in=(False, 2, 32)` unchecked would set `FJOIN_TX`, turning the
receive FIFO into a transmit queue.

## What a program file does not set

A `.pasm` file carries its words and the directives above, and
`host.load_program` writes only those (the words, CLKDIV, PINCTRL0/1,
SHIFTCTRL, ENTRY, WRAP). No directive, and no option of `python -m pe.run`
or `pe.export`, sets anything else. The host writes the rest itself, as
ordinary register writes ([isa.md §6.2](isa.md#62-register-map-32-bit-word-addresses)),
and loading a program leaves all of it alone:

* **CRCCTRL and POLY_HI**, which a program that uses the CRC tap needs
  (polynomial, width and which shifts feed it, isa.md §4.5), and the CRC
  register's start value if it is not preset by the program. Such a program
  cannot be run by `pe.run` today, and `pe.export`'s output does not include
  the write: say in the file's header what CRCCTRL must be, as
  `firmware/ps2_device.pasm` does. In a test:
  `mh.write(sim.core_reg(core, sim.C_CRCCTRL), value)`.
* **PIN_OWNER.** Every pin is core 0's after reset; a program on another
  core writes nothing until the host gives it its pins
  (`host.pin_owner_writes({pin: core, ...})`). `pe.run` gives every pin to
  the core it runs.
* **PIN_OUT, PIN_OE and OD_MASK** (for open drain write PIN_OUT first,
  isa.md §2), **SYNC_BYPASS**, the **line unit's registers** and the
  **flags**.

## Instruction suffixes

Every instruction can end with `side v` (side-set value) and/or `[d]` (delay
in ticks), in either order: `out pins, 1 side 0 [7]`. The number of delay
bits is `8 − side_count − opt`, so the longest delay is 255 ticks with no
side-set and 7 with four side-set pins and `opt`; a longer wait takes several
instructions or a WAIT timeout. Without `opt`, `side` is mandatory on every
instruction. The delay follows every instruction that completes: also a
conditional `jmp` or `call` that is **not taken** (isa.md §4.2), which
matters for every timed branch.

## Instructions

```
jmp [cond,] target
    cond: !rN  rN  rN--  pin p  !pin p  z  !z  c  !c  t  !t  !osre  txne  rxf  f k  !f k
          (`!t`: v0.3)
call [cond,] target       ; as jmp; when taken, LR = the next PC (one level: save LR to nest)
ret                       ; mov pc, lr
wait 1|0 pin p   [if pin q == v] [timeout rN]
wait rise|fall|edge p   [if pin q == v] [timeout rN]
wait 1 flag k [clear] [timeout rN]      wait 0 flag k
wait pins != rN [mask m] [timeout rT]   ; the 8 pins from IN_BASE, masked (default 0xFF), differ from rN's low byte
in  src, n        ; src: r0-r3 pins isr osr null status flags pc crc lr ticks
out dst, n        ; dst: r0-r3 pins pindirs isr pc crc null
push [iffull] [block|noblock]
pull [ifempty] [block|noblock]
mov dst, [~|::]src        ; ~ invert, :: bit-reverse; `mov crc, ~null` presets the CRC tap; `mov lr, rN` / `mov rN, lr`
mov osr, [src]            ; v0.3 table read: OSR = the own bank's word at src[7:0] (one more clock)
set pins|pindirs, v       ; v = 0..31
ldi rN, imm16
add|sub|and|or|xor|shl|shr|cmp rN, rM|imm13
cmp rN, imm16             ; v0.3: K >= 8192 assembles as CMPW (Z, C; no write)
cmpw rN, imm16            ; v0.3: always CMPW
pin p, lo|hi|toggle|hiz
flag set|clr k
flag tog k                ; v0.3: set if this core sees it clear, else clear
halt
nop
```

`x`/`y` are accepted as aliases of `r0`/`r1`. JMP and CALL targets are
relative to the program start and are relocated by `Program.relocate(base)`.
Computed jumps (`out pc`, `mov pc`) are not relocated; RET returns to the
absolute address CALL linked. In v0.3 a computed jump keeps the core's bank
(docs/isa.md §5.1), so a value from `ldi rN, label` works on any core when
the program starts at its bank's first word. A table index is a bank index
the same way: `ldi r1, table` then `mov osr, [r1]` reads the `.data` word at
`table` if the program is loaded at a multiple of 256 (the default base);
loaded elsewhere, add the base's low byte. `ticks` is the core's tick
counter (docs/isa.md §4.1). The v0.3 forms need a v0.3 chip: on a v0.2 chip
they mean something else (docs/isa.md §8).

## Example

```
; UART receiver, 8N1, 8 ticks per bit
.program uart_rx
.shift_in right
start:
    wait fall RX                    ; start bit edge, caught at clock resolution
    ldi r0, 7                  [10] ; to the middle of data bit 0
bitloop:
    in pins, 1
    jmp r0--, bitloop          [6]
    jmp pin RX, good                ; stop bit must be high
    flag set 0                      ; framing error
    wait 1 pin RX
    jmp start
good:
    in null, 24                     ; right-align the byte
    push block
```
