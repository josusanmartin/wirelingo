# Blind test, round 2: SDI-12

**Verdict: fits, as the data recorder (the bus master).** Break, marking, a
command in 7E1 at 1200 baud in SDI-12's inverted logic, release of the line,
and the sensor's response with its timing rules checked, on one core. The
sensor role was not attempted. Evidence level: **cycle model and RTL
simulation** at 48 MHz. Nothing here ran at gate level, in an FPGA or against a
real sensor. Conditions and the candidate list: [blind-test.md](../blind-test.md).

## What was built

| | |
|---|---|
| Firmware | [sdi12_recorder.pasm](../../firmware/sdi12_recorder.pasm), 92 words, one core, v0.3 (`ticks`) |
| Pins | TX and DE (driver enable) on outputs, RX on an input: the 3.3 V side of a 5 V line driver |
| Tick | 1/32 bit: CLKDIV 1250 at 48 MHz is exactly 1200 baud |
| Host | a command word (length, break flag, how long to wait) and the characters, 4 to a word; back come a latency record, one record per character with parity and framing flags, and an end record |
| Far end | [sdi12_device.py](../../test/model/sdi12_device.py): a sensor that checks section 7's rules and answers as late, as fast or as slow as they allow |
| Tests | [test_blind2_sdi12.py](../../test/model/test_blind2_sdi12.py) (model, 33), `sdi_*` in [test_blind2_a.py](../../test/test_blind2_a.py) (RTL through SPI, 2) |

Reported instead of accepted: NORESP (no start bit in the wait), a parity or
framing flag on each character, NOLF (the response did not end with a clean
line feed), GAP (more than 1.66 ms of marking between two characters) and
OVERRUN (the host did not drain the FIFO). The address, the text's format and
the optional CRC are the host's to check; the tests check the CRC against the
specification's own examples.

**The simulated rate.** An exchange lasts 80 ms and more. Two model tests run
it at the real divider (`test_true_rate_*`: 4 million clocks each). Every
other model test runs the same program with CLKDIV 25 and a sensor whose
times are all a fiftieth, and both RTL tests with CLKDIV 10 and 1/125: the
same waveform in ticks, not 1200 baud. So the true rate is model evidence
only.

## Timing figures

Source: "SDI-12: A Serial-Digital Interface Standard for Microprocessor-Based
Sensors", version 1.4 (SDI-12 Support Group, January 10, 2019), section 7 and
Figure 3; frame format section 4.1. Measured by the sensor model at the true
rate on the model (`test_true_rate_exchange_and_figures`).

| Figure | Specification | Measured |
|---|---|---|
| Bit rate | 1200 baud (no tolerance stated) | 40000 clocks per bit; no edge more than 0.01 ns off the grid |
| Break | >= 12 ms of spacing | 12.5 ms |
| Marking after the break | >= 8.33 ms | 8.75 ms |
| Marking between characters | <= 1.66 ms | 0 (stop bits of exactly one bit) |
| Release after the last stop bit | <= 7.5 ms | 0.000 ms |
| Wait for the response | start bit within 15 ms; retry after 16.67 ms | NORESP 16.67 to 17.07 ms after the release (`test_true_rate_no_response`) |
| Sensor response delay | 8.33 to 15 ms | reported per exchange to one tick (26 us): 8.33, 10, 15, 15.4 ms all read back (scaled runs; 9 ms at the true rate) |
| Receive sample point | (middle of the bit) | 50 to 53 % of the bit: a bit right only from 49 to 55 % reads right, windows either side do not (scaled run) |
| Sensor bit rate off | not stated | +-4 % read without error; +-8 % flagged (scaled runs) |

## Not covered

* The sensor role, and the retry schedule (the host's: the firmware gives it
  the break flag and the wait).
* A service request is heard only while a listen command runs (up to 1.7 s per
  command); tested with one.
* No glitch filter on RX: any rise while waiting counts as a start bit.
* The end record comes 8.85 ms after the last character: the firmware ends a
  response on 8.33 ms of marking, not on the line feed.
* High-volume binary commands (not read in the specification).
* Start and stop bit polarity are not stated in the text; the usual
  asynchronous sense on a line idling at marking is assumed on both sides.

## External parts

A 5 V line driver with enable and a receiver (level translation both ways;
the standard wants 1 to 2 kohm source resistance and a three-state line). The
chip sees their 3.3 V side. The firmware does the logic inversion itself.

## What the docs did not say

* How to configure the CRC tap for a program: asm.md has no directive for
  CRCCTRL and `python -m pe.run` / `pe.export` have no option, so a program
  that uses the tap (here as a parity bit) cannot be run by `pe.run`. The
  register write was copied from how existing tests do it.
* isa.md §5.2 says an edge WAIT counts only edges after it began. What follows
  for a UART receiver is not spelled out: nothing may sit between the stop
  bit's sample and the next WAIT. The first draft did its bookkeeping there
  and would have lost a start bit; found by counting ticks before any test.
* That `wait 1 pin 15 timeout rN` is a delay of a computed length (P15 reads
  0, §2) is not suggested anywhere; found by reading the pin table.
* `host.load_program(clkdiv=...)` takes the register value, not a ratio:
  from `tools/pe/host.py`.

## Limits of the instruction set

* An edge detector cannot be armed while other instructions run. Workaround:
  each character's record is built after the *next* start bit and the sample
  grid is then re-aligned from the tick counter (`mov r, ticks`, a subtraction
  and a timed WAIT): 8 words, and the tick had to be 1/32 bit instead of 1/16
  to leave room.
* No parity flag: the CRC tap (width 1) gives the received parity and costs
  the host one more register write; the sent parity is one XOR per bit.
* ALU immediates stop at 13 bits: the 0x4000 and 0x8000 record marks each take
  an LDI into a scratch register (2 words).
* My own errors: the alignment constant was 2 ticks late (an uncounted
  jump), which the sensor's narrow-window fault showed; and the far end first
  closed a character at exactly 10 bits, so a rounding of 0.0001 ns glued the
  next start bit to it. It now closes at 9.75 bits.

## Sources and how they were read

The specification was fetched and read by a research helper (a second instance
of the same model, given the questions and not the firmware). The figures
above are its extracts, with section and page; they were not re-checked
against the PDF by the author of the firmware.

## Results

At the commit that added this section: the four round-2 model files together,
114 passed (this protocol's share is in the table above); `test_blind2_a` on
the RTL through the SPI port, `TESTS=9 PASS=9 FAIL=0`, 15.8 ms of simulated
time in all. The whole model suite was not run for this work, and no mutation
run was made: that the tests catch a wrong firmware rests on the far end's
"teeth" tests named above, not on mutants.
