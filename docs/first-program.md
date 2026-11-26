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

## 5. Test it against a model of the far end

`pe.run` can hold `ui[4:0]` at a constant and decode a UART; it cannot
attach a device that answers. A test of a program with an input drives the
cycle model itself, through `ModelHost` (`tools/pe/modelhost.py`), with the
far end as a piece of Python that sees only pad levels. A sketch, run by
hand for this page (it is not one of the commands the page's test runs):

```python
from pe import asm, host
from pe.modelhost import ModelHost
from pe.profile import PKG3

mh = ModelHost(ncores=3, nbanks=3)             # the release chip; ModelHost() alone has 4 cores
prog = asm.assemble(open("hello.pasm").read())
mh.apply(host.load_program(0, prog, profile=PKG3))
mh.start(1)                                    # a mask: core 0

seen = []
def far_end():                                 # runs before every clock
    uo, uio_out, uio_oe = mh.chip.outputs()    # the pads since the last edge
    seen.append(uo & 1)                        # uo0
    mh.ui = uo & 1                             # ui0 at the coming edge: uo0 looped back

for _ in range(2000):
    far_end()
    mh.step()                                  # one clock edge
```

What the tools' source says, and a far end has to respect:

* **A step is one rising clock edge.** `mh.chip.outputs()` returns
  `(uo_out[6:0], uio_out, uio_oe)`: what the chip has driven since the
  previous edge. What is in `mh.ui` (`ui[4:0]`), `mh.uio` and `mh.ext_oe`
  (the levels the far end drives on `uio`, and on which bits) and
  `mh.pull_up` when the step is made is what the chip samples at that edge.
  With `t = mh.chip.cycle` clock periods before the step, the outputs are
  those of the interval from *t* to *t* + 1 and the inputs are sampled at
  *t* + 1. So "read the outputs, set the inputs, step" is a far end that
  answers within the same clock. A far end with delays asks itself what it
  shows just before *t* + 1; one that treats the outputs and the sampled
  inputs as the same instant gives itself a clock it does not have. From
  there the chip's own two clocks of input synchroniser apply
  ([isa.md §2](isa.md#2-pins)).
* `mh.bus_uio()` is the resolved `uio` bus (the chip's drive, the far end's,
  the pull-ups), which is what an open-drain far end should look at.
  A virtual pin never reaches a pad: read it from `mh.chip.eff_pins()`
  (`pin_out`, `pin_oe`; V0 is bit 24).
* **Host calls take clocks, and they step the chip themselves.**
  `mh.write`, `mh.push` and `mh.start` are one clock each (so are the
  writes of `mh.apply`), `mh.read` two, and `mh.pop_all(core)` three for
  every word it pops (none if the FIFO is empty). A far end that is called
  only from the test's own loop misses those clocks, and loses edges if the
  chip was talking to it meanwhile. Hook it onto every clock instead, as
  `couple(mh, before)` in `test/model/blind2_rig.py` does.
  `mh.tx_level(core)`, `outputs()` and `bus_uio()` take no clock.
* `host.load_program` checks against the 2-core chip unless told
  (`profile=PKG3`, [asm.md](asm.md)), and writes neither CRCCTRL nor the pin
  owners ([asm.md](asm.md#what-a-program-file-does-not-set)).
* The model is slow for slow protocols: the agents of the second blind test
  measured 50 000 to 60 000 clocks a second on their machine
  ([blind2/mbus.md](blind2/mbus.md), [blind2/sirc.md](blind2/sirc.md); not a
  benchmark), so one bit at 2400 baud costs about 0.4 s. Tests of such
  protocols scale the divider down, and say so.

Working examples: `test/model/test_hd44780.py`, and
`test/model/test_blind2_max6675.py` with its far end `max6675_device.py`
(a device written from the datasheet, with its delays at their maximums).
On the RTL the same far ends run under cocotb (`test/test_blind.py`); the
harness's `setup(dut)` runs the chip at 50 MHz unless given
`clock_ns=20.834` for 48 MHz.

A new file in `firmware/` has two entries to make in the model suite:
`test/model/test_firmware_words.py` fails until the file is recorded
(`PYTHONPATH=tools python3 test/model/test_firmware_words.py --write`), and
`test/model/test_v03_isa.py` lists in `V03_FIRMWARE` the files that use a
v0.3 instruction form.
