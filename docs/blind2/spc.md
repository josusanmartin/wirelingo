# Blind test, round 2: Hall-sensor SPC (Short PWM Code)

**Verdict: fits, as the master (the control unit's side).** The trigger pulse
on an open-drain line, then the sensor's SENT-like frame measured edge to edge,
scaled by the sensor's own synchronisation period and CRC-checked, in the
synchronous and the ID-selection (bus) modes of the TLE4998C, on one core.
Evidence level: **cycle model and RTL simulation** at 48 MHz. Nothing here ran
at gate level, in an FPGA or against a real sensor. Conditions and the
candidate list: [blind-test.md](../blind-test.md).

## What was built

| | |
|---|---|
| Firmware | [spc_master.pasm](../../firmware/spc_master.pasm), 89 words, one core, v0.3 (`ticks`, `jmp !t`) |
| Pin | one bidirectional pad in open-drain mode, pulled up to 3.3 V |
| Tick | 1/6 us (CLKDIV 8 at 48 MHz): 18 ticks per nominal 3 us unit time |
| Host | one TX word per trigger (low time in ticks, nibbles to expect); two RX words: the nibbles, then the result code and the synchronisation period in ticks |
| Far end | [spc_device.py](../../test/model/spc_device.py): sensors that measure the trigger with their own clock and answer only inside their window |
| Tests | [test_blind2_spc.py](../../test/model/test_blind2_spc.py) (model, 38), `spc_*` in [test_blind2_a.py](../../test/test_blind2_a.py) (RTL through SPI, 2) |

Reported instead of accepted: BUSLOW (the line low before the trigger: nothing
is sent), NORESP, SYNC (synchronisation period out of range), MISSING (an edge
that did not come), RANGE (a nibble outside 12 to 27 unit times) and CRC.

## Timing figures

Source: Infineon, "TLE4998C3, TLE4998C4 Programmable Linear Hall Sensor", data
sheet Rev 1.0 (2008-12), chapter 13 and Table 24; the CRC's worked example is
from the TLE5012B user's manual Rev 1.2 (same polynomial and seed). SAE J2716
itself was not read. Measured by the far end, on the model
(`test_synchronous_frame_and_figures`, `test_retrigger_waits_for_the_sensor`)
and on the RTL (`spc_synchronous_frames_and_figures`).

| Figure | Data sheet | Measured |
|---|---|---|
| Master low time, synchronous mode | 1.5 to 4 unit times, 2.75 typical | 8.333 us for 2.75 asked (50 ticks): 2.78 unit times at 3 us; settable in steps of 1/18 unit time |
| Master low time, ID 0 to 3 | 10.5, 21, 38, 64.5 unit times; ID 3's window is +-4.6 % | each of four sensors on one line selected by its pulse and no other |
| Sensor clock | +-20 % | frames read at 2.4 to 3.6 us per unit time, every nibble value; the 2 us setting at -20 % (1.6 us) too |
| Nibble | 12 to 27 unit times, falling edge to falling edge | 11.6 and 27.4 round to 0 and 15; 11 and 28 are RANGE |
| Synchronisation period | 56 unit times | reported in ticks: 1008 at 3 us, within 1 tick at every clock tried |
| Idle before the next trigger | 90 us after the end pulse's falling edge | 110 us (model) and 113 us (RTL, another CRC nibble): 100 us of quiet after the last nibble's arithmetic |
| No answer | (frame at most 1 ms) | NORESP 400 us after the release |

## Not covered

* The dynamic-range mode's three windows were not run (the firmware does not
  know modes: the host picks the low time).
* Choosing the low time is the host's work. The line's rise time (the data
  sheet's circuit: 2.2 kohm and a few nF, 20 us typical) lengthens the pulse
  the sensor sees; the host subtracts it (`test_line_rise_time`, with 7 us).
  ID 3's +-4.6 % window cannot be hit blind on a +-20 % clock: the host scales
  the pulse once a frame has given the synchronisation period
  (`test_low_time_scaled_from_the_measured_unit_time`).
* The end pulse is not measured; the firmware only waits for the line to be
  quiet. Its length is not in the TLE4998C sheet as read.
* Rise and fall are ideal in both simulations: edges are digital.
* A low time outside every window: the data sheet says what happens only for
  "too long"; the far end stays silent for any miss.

## External parts

The pull-up (2.2 kohm to 3.3 V: the data sheet allows the receiver's supply)
and the sheet's 50 ohm and capacitor filter. No level shifter: the sensor's
thresholds (1.1 to 1.8 V) are inside 3.3 V logic. The sensor needs its own 5 V.

## What the docs did not say

* Nothing new was missing for this one beyond the CRC tap's configuration (no
  assembler directive, no `pe.run` option: see [sdi12.md](sdi12.md)). isa.md
  §4.5's worked rule (`fb = CRC[W-1] ^ b`, bits in time order) was enough to
  see that the tap is this sensor's CRC with seed 5 and that a frame followed
  by its own CRC nibble ends at 0.
* That the host must write the pad's PIN_OUT bit to 1 *before* it sets
  OD_MASK is in §2 only by implication: PIN_OUT resets to 0, and 0 means
  "pull low" the moment open-drain mode is on. In the other order the line is
  low for one SPI transaction, about 3 unit times, which is inside the
  synchronous trigger window. Found by reading §2 after writing the RTL test
  the wrong way round; the RTL test now asserts the line was not touched.

## Limits of the instruction set

* No multiply or divide. 56 t is two shifts and a subtraction; the division by
  the synchronisation period is repeated subtraction, 3 ticks a step, at most
  16 steps: 8 us of a nibble that lasts 29 us or more.
* 16-bit registers bound the tick: 56 t must stay under 65536, so a tick finer
  than 1/6 us would overflow on the longest nibble of a slow sensor.
* Four registers are not enough: 11.5 S is parked in the OSR, the nibble
  counter in LR (so no CALL), the nibbles in the ISR.
* The CRC tap takes only 1-bit shifts, lowest bit of the source: feeding a
  nibble most significant bit first is 10 words.
* An edge WAIT counts only edges after it began, so all of a nibble's
  arithmetic (78 ticks, 13 us, worst case counted by hand, not measured) must
  end before the next falling edge. At the 2 us unit-time setting 20 % fast
  the shortest nibble is 19.2 us (`test_two_microsecond_unit_time_setting`).
* My own error: predicted 100 to 104 us of idle before a retrigger; it is 110
  to 113 (the quiet time starts after the last nibble's arithmetic, whose
  length depends on the nibble). The RTL test's first bound was wrong for it.

## Sources and how they were read

The data sheets were fetched and read by a research helper (a second instance
of the same model, given the questions and not the firmware). The figures
above are its extracts, with section and table; they were not re-checked
against the PDFs by the author of the firmware.

## Results

At the commit that added this section: the four round-2 model files together,
114 passed (this protocol's share is in the table above); `test_blind2_a` on
the RTL through the SPI port, `TESTS=9 PASS=9 FAIL=0`, 15.8 ms of simulated
time in all. The whole model suite was not run for this work, and no mutation
run was made: that the tests catch a wrong firmware rests on the far end's
"teeth" tests named above, not on mutants.
