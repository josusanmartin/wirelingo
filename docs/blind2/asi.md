# Blind test, round 2: AS-Interface

**Verdict: a working subset: the master's telegram layer behind an external
AS-i transceiver.** The firmware sends the 14-bit master request in
Manchester-II at 6 us per bit, times the master pause, and receives and checks
the 7-bit slave response, on one core. **It does not do the modem**:
alternating pulse modulation (sin^2 current pulses on the 30 V supply pair,
read back through comparators) is analog, and the pulse-level checks belong to
it. With a transceiver IC in its master mode doing that, what is left for the
chip is the easy part of AS-i, and this page should be read that way. The slave
role was not attempted. Evidence level: **cycle model and RTL simulation** at
48 MHz. Nothing here ran at gate level, in an FPGA or on a real AS-i line.
Conditions and the candidate list: [blind-test.md](../blind-test.md).

## What was built

| | |
|---|---|
| Firmware | [asi_master.pasm](../../firmware/asi_master.pasm), 68 words, one core, no v0.3 instruction |
| Pins | TX on a bidirectional pad with a pull-up (released, so idle, from reset), RX on an input |
| Tick | 0.5 us (CLKDIV 24 at 48 MHz): 6 ticks per half bit, exact |
| Host | one TX word per request (CB, A4..A0, I4..I0); one RX word: I3..I0, six error flags, the measured pause |
| Far end | [asi_device.py](../../test/model/asi_device.py): the transceiver's two digital pins with one slave behind them, echo of the send signal included |
| Tests | [test_blind2_asi.py](../../test/model/test_blind2_asi.py) (model, 26), `asi_*` in [test_blind2_a.py](../../test/test_blind2_a.py) (RTL through SPI, 2) |

The start bit, the even parity bit and the end bit are added by the firmware.
Reported instead of accepted: NORESP, START, CODE (a bit without two different
halves), PARITY, END and LENGTH (the line not idle in the bit time after the
end bit).

## Timing figures

Sources: Siemens, "AS-Interface / ASIsafe System Manual" 11/2008, sections
4.2.4 and 4.3; IDT, "ASI4U / ASI4U-E / ASI4U-F Datasheet" (January 26, 2016),
sections 3.4 and 4.12; IDT, "SAP51 / SAP5S Datasheet" (January 28, 2016).
**These are secondary sources: EN 50295 / IEC 62026-2 is not free and was not
read.** Measured at the pads by the far end, the same on the model
(`test_figures_at_the_pads`) and on the RTL (`asi_requests_and_figures`).

| Figure | Source | Measured |
|---|---|---|
| Bit time | 6 us | 288 clocks; every edge of a request on the 3 us grid (0 ns off on the model, 2.5 ns on the RTL, whose clock is 20.834 ns; +1 / -0.5 us allowed for line pulses) |
| Master request | 14 bits | 84.0 us |
| Master pause | 2 to 10 bit times | a response starting 2, 2.5, 3, 5, 8 and 10 bit times after the request is read, and the pause reported to 1/12 bit; the wait ends 11.6 bit times after the request (10, plus the start bit's first half, plus 6.5 us for the transceiver) |
| Slave pause before the next request | 1.5 to 2 bit times | 3.33 bit times (20 us) |
| One exchange, slave answering after 3 bit times | "normally" 156 us | 164 us: 5 % over, so 32 exchanges take 5.25 ms where the manual gives 5 ms |
| Slave bit time off | not found | +-3 % read without error; +-9 % flagged |

## Not covered

* The modem, as said: pulse shaping, amplitude, and the alternation and timing
  checks on pulses. An ASI4U or SAP5 in master mode gives a Manchester-II send
  input and a Manchester-II receive output; the far end models those pins and
  nothing behind them.
* The receive signal's polarity is taken as the send signal's (idle high). A
  transceiver that presents it the other way round needs an inverter.
* The echo of the request on the receive pin is skipped by time, not compared
  with what was sent.
* No resynchronisation inside the response: each bit is sampled at fixed times
  after the edge in the middle of the start bit.
* The slave role; the master's higher layers (lists of slaves, address
  assignment sequences) are the host's.
* The 164 us exchange is 8 us longer than the nominal one because the reply is
  built before the next request is taken.

## External parts

An AS-i transceiver with a master mode (or a discrete current-sink transmitter
and pulse comparators with their own logic), the AS-i power supply with its
data decoupling, a pull-up on the TX pad.

## What the docs did not say

* isa.md §2 does not give the reset state of the pads: that a bidirectional pad
  is released and an output-only pad drives 0 until written decides which pad
  an idle-high signal may use. Round 1 noted the output half; the released
  half was confirmed here by a test (`test_line_idles_high_before_the_first_request`).
* Whether the line unit's Manchester receiver (§4.7) would take this signal:
  its rule that a frame starts with a bit whose first half is the idle level
  fits AS-i's start bit on an idle-high line. Not tried: `IN LINE` has no
  time-out (§4.7, "otherwise it stalls"), and a master needs one.
* The CRC tap's configuration has no assembler directive (see
  [sdi12.md](sdi12.md)).

## Limits of the instruction set

* 12 ticks per bit with a sample in each half: the loop (sample, sample,
  shift in, compare the halves, accumulate, count) is 8 instructions, so
  nothing else fits in a bit and every check is made after the last one.
* The error word is assembled flag by flag with shifts and ORs: 25 words, a
  third of the program.
* `IN LINE` cannot time out (above), so core 0's line unit was not used and
  the Manchester coding is in firmware; that also lets it run on any core.

## Sources and how they were read

The documents were fetched and read by a research helper (a second instance of
the same model, given the questions and not the firmware). It could not find
the standard's own wording for the master pause or for a bit-time tolerance,
and the three sources differ on the pause (2 to 10 bit times is the Siemens
manual's). The figures above are its extracts; they were not re-checked
against the PDFs by the author of the firmware.

## Results

At the commit that added this section: the four round-2 model files together,
114 passed (this protocol's share is in the table above); `test_blind2_a` on
the RTL through the SPI port, `TESTS=9 PASS=9 FAIL=0`, 15.8 ms of simulated
time in all. The whole model suite was not run for this work, and no mutation
run was made: that the tests catch a wrong firmware rests on the far end's
"teeth" tests named above, not on mutants.
