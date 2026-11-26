# Write your first program

A program for one of the chip's three cores is a short text file. This page
writes one, runs it on a PC, checks its timing and loads it on the demo board.
Evidence level: **model**. [test_first_program.py](../test/model/test_first_program.py)
runs every command below on the cycle model and compares every output line,
and runs the board step against a stand-in for the board's SDK. Nothing here
has run on the fabricated chip or on a demo board.

## 1. Write it

Save this as `hello.pasm` in the repository root. It sends "Hi" as serial
data (115200 baud, 8N1) on output pin `uo0`, forever, with no host involved:

```
; hello.pasm: send "Hi" on uo0 as 8N1 serial, 115200 baud at the chip's 48 MHz.
; @deadline bit_time from=bit to=bit avoid=stop min=8 max=8 unit=tick "one data bit"
.program hello
.clkdiv 52.083                      ; one tick = 48 MHz / (8 * 115200) clocks: 8 ticks per bit
.side_set 1 opt                     ; `side v` sets one pin as an instruction starts
.side_pins uo0
.out_pins uo0 1                     ; `out pins, 1` shifts one bit out to the same pin
.shift_out right                    ; least significant bit first
.wrap_target
    ldi r1, 0x6948      side 1 [7]  ; 'H' = 0x48 goes first, then 'i' = 0x69; line idle (high)
    mov osr, r1
    ldi r2, 1                       ; two bytes: r2 counts 1, 0
byte:
    ldi r0, 7           side 0 [7]  ; start bit: low for 1 + 7 ticks           @point start
bit:
    out pins, 1                     ; one data bit                             @point bit
    jmp r0--, bit       [6]         ; 8 ticks per bit, 8 bits
    jmp r2--, byte      side 1 [7]  ; stop bit, then the next byte             @point stop
.wrap
```

`[n]` after an instruction waits n more ticks. The syntax is in
[asm.md](asm.md), the instructions in [isa.md](isa.md).

## 2. Run it

```
$ PYTHONPATH=tools python -m pe.run hello.pasm --uart uo0 --vcd hello.vcd
hello: 7 words on core 0 at 0, clock 48 MHz, 1 tick = 52.082 clocks
ran 48000 clocks = 1000.000 us
uo0 (P8): 75 changes, starts 0, changes at 0.062, 10.896, 45.625, 54.312, 71.667, 80.354, 89.021, 97.708, ... us
uart on uo0, 115200 baud 8N1: 10 bytes: 48 69 48 69 48 69 48 69 48 69  "HiHiHiHiHi"
rx fifo: nothing pushed
core 0: running at address 4 (`out pins, 1`)
wrote hello.vcd: uo0
```

`pe.run` loads the program on one core of the model and runs 48000 clocks
(`--cycles`). `hello.vcd` opens in GTKWave or PulseView. `--tx WORD` gives
the program data from the host, `--ui VALUE` sets `ui[4:0]`, and `--core 1`
or `--core 2` uses another core.

## 3. Check a deadline

The `@deadline` comment says one data bit must last exactly 8 ticks. The
[timing checker](timing-check.md) bounds it over every path, from the words:

```
$ PYTHONPATH=tools python -m pe.timing hello.pasm
hello: 7 words, CLKDIV 52+21/256 (1 tick = 52.082 clk)
deadline bit_time (line 2): bit.done -> bit.done  -- one data bit
  bound: [8, 8] ticks = [416, 417] clk
  required: >= 8 and <= 8 tick  ->  PASS
  worst path (8 ticks):
    line 16 `out pins, 1`                            +1
    line 17 `jmp r0--, bit       [6]`                +7
    line 16 `out pins, 1`                            +0  (end)
```

Change `[6]` to `[5]` and the same command reports `FAIL`, with exit status 1.

## 4. Load it on the demo board

```
$ PYTHONPATH=tools python -m pe.export hello.pasm
# hello: 7 words at 0, profile fixed-bank-v1-3c3b8f
pe.load(core=0, base=0, words=[0x46396948, 0x30038200, 0x40020001, 0x44380007, 0x18020001, 0x318004, 0x6398803],
        clkdiv=0x3415, pinctrl0=0x108, pinctrl1=0x1108,
        shiftctrl=0x1, wrap=0x60000)
```

A program with `.data` tables gets one more argument after `wrap`,
`data=[...]`: the indices of its table words, which `pe.load` then does not
check as jumps (without it the board's loader refuses a table word that
reads as a jump out of the core's bank). `hello.pasm` has no table, so
nothing is added here. Tested on the cycle model
(`test/model/test_board_load_tables.py`), not on a board.

Save that output as `hello_fw.py` and copy it to the board next to
`protoemu.py`, `protoemu_fw.py` and `bringup.py` from `tools/micropython`
([info.md](info.md), "How to test"). Then, at the board's MicroPython prompt:

```
>>> import bringup
>>> pe = bringup.setup()
>>> exec(open("hello_fw.py").read())
>>> pe.start(1)
```

`setup()` selects the project, starts the 48 MHz clock and checks the chip's
ID; `pe.start(1)` starts core 0. A USB serial adapter with its RX on `uo0`
should then show `HiHiHi...` at 115200 baud.
