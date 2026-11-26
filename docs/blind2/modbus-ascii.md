# Blind test, round 2: Modbus ASCII

**Verdict: fits**, in the client (master) role: the request is framed and sent,
the reply is received, checked and reported. One core, firmware only.
Evidence level: **cycle model and RTL simulation**. Nothing here ran at gate
level, in an FPGA or against a real Modbus device, and no electrical property
was examined. The digital side is a UART with framing on top: of the four
protocols in this batch it is the easy one, and is counted as such.

## What was built

`firmware/modbus_ascii.pasm`: 164 words, one core, three pins (TX and driver
enable on output pads, RX on an input pad), 192 ticks per bit.

* Request: the host pushes a count and the bytes (address, function, data). The
  firmware sends `:`, two characters `0-9 A-F` per byte, the LRC it computed,
  CR LF, as 7-bit characters with even parity (odd by a build constant), and
  holds the transceiver's driver enable high from before the first start bit
  to the end of the last stop bit.
* Reply: characters are resynchronised on each start bit and sampled at
  mid-bit. A `:` starts a frame anew, as the specification's receive diagram
  says. The host gets two bytes per word and an end word that says why the
  frame ended (CR LF, no response, silence, CR without LF), the running sum,
  and one bit "good": CR LF seen, sum 0, whole bytes, no parity error, no
  framing error, no character outside `0-9 A-F`.

## Timing figures

Source: *MODBUS over Serial Line Specification and Implementation Guide
V1.02* (modbus.org), 2.5.2, 2.5.2.1, 2.5.2.2, 3.2, read as text extracted from
the PDF.

| Figure | Specification | Got | Where |
|---|---|---|---|
| Bit time, 19200 baud (the required default) | 52 083 ns, transmitter within 1 % (3.2) | 52 078 ns (CLKDIV 13 + 5/256: -0.010 %); worst edge 0.2 % off its start bit's grid or less | model, `test_read_at_19200_and_the_bit_time` |
| Bit time, 115200 baud (optional rate) | 8 681 ns, within 1 % | 8 688 ns (CLKDIV 2 + 44/256: +0.08 %) | model and RTL, `mb_read_register_115200` |
| Receiver's tolerance | accepts 2 % (3.2) | reads 56 characters from a sender 2 % fast and 2 % slow; still reads at 4 %, not at 7 % | model |
| Silence between characters | up to 1 s; longer is an error (2.5.2.1) | default constants: 61 loops of 61 440 ticks = 1.0167 s at 19200 baud, **by count, an estimate**: no test runs a second. With 4 loops of 1004 ticks, a gap one bit short of the limit passes and one bit over ends the frame with "silence" | model |
| Driver enable | not in the specification | on 3 ticks before the start bit, off within 2 ticks of the last stop bit's end | model |

## Evidence

Model: 27 tests in `test/model/test_blind2_modbus_ascii.py` (two at 19200 baud, the rest at 115200 with
short timeouts). RTL through the SPI port: 3 tests in `test/test_blind2_b.py` (`mb_`), 115200 baud, up to
5.2 ms of simulated time. The far end is `test/model/modbus_ascii_device.py`.

## What is not covered

* The server (slave) role, and anything above framing (function codes are the
  host's).
* The no-parity format (two stop bits), and a changed end character (2.5.2.1's
  remark on LF).
* The frame length limit of 513 characters is not enforced on a reply.
* The specification does not say what a receiver does when CR is followed by
  something other than LF or `:`. This firmware ends the frame with its own
  reason code.
* A reply longer than 16 bytes needs the host to read while it arrives (8
  words of FIFO, two bytes each); if it does not, the end word says a word was
  lost (`test_fifo_overflow_is_reported_not_hidden`).
* The far end is one reading of the specification. No real device has
  disagreed with it because none was tried.

## External parts

An RS-485 (or RS-232) transceiver. The pads are 3.3 V CMOS.

## What the docs did not say

Read for this: `docs/isa.md`, `docs/asm.md`, `docs/first-program.md`,
`docs/blind-test.md`; as examples `firmware/modbus_rtu.pasm`, `nec_rx.pasm`,
`nec_tx.pasm`, `test/test_blind.py`, `test/test.py`, `test/test_post_freeze.py`,
`test/model/test_hd44780.py`. `docs/guide.md` was not opened.

* No doc says how to drive the model from a test. `ModelHost`, `load_program`,
  `clkdiv_for`, `chip.outputs()` and the register constants were learned from
  `tools/pe/modelhost.py`, `host.py` and `sim.py`: reading the model's source,
  admitted.
* `ModelHost.pop_all` steps the chip (a FIFO read is three host-bus clocks). A
  far end that is called once per `step()` of the test loop misses those
  clocks. Found in the BiSS-C work when a far end lost clock edges; the tests
  now hook the far end onto every clock the model steps
  (`test/model/blind2_rig.py`).
* `asm.md` gives `[d]` as "delay in ticks". That the delay also follows a
  conditional jump that is **not** taken is only implied by isa.md 4.2
  ("if the instruction completes ... dcnt = delay"). It matters for every
  timed branch.

## Limits of the instruction set that were hit

* **Four registers.** While receiving, the status (sum, nibble count, error
  bits) lives in the OSR between characters: 2 words and 2 ticks per
  character to fetch and store it.
* **One link register.** `tx_hex` falls through into `tx_char` instead of
  calling it, and the byte loop is written flat.
* **16-bit registers.** One second is 3.7 million ticks: the timeout is a loop
  of WAITs, 4 words more than a single WAIT.
* **No read of the ISR's bit count.** The count of nibbles waiting is kept by
  hand in the status word (5 words).
* `jmp !t` (v0.3) is used once; a v0.2 chip would need `jmp t` around a
  jump there.

## Reproduce

```
# model (pytest), from the repository root
PYTHONPATH=tools python -m pytest -q test/model/test_blind2_modbus_ascii.py
# RTL through the SPI port
cd test && make COCOTB_TEST_MODULES=test_blind2_b COCOTB_TEST_FILTER=mb_
```
