# Blind test, round 2: PSI5, ECU side

**Verdict: a working subset, on weak sources.** The receive path of an ECU:
a sync trigger every 500 us, Manchester frames at 125 kbit/s decoded with
re-synchronisation on every bit, parity or the 3-bit CRC checked, each frame
time-stamped against the sync pulse. Not covered: ECU-to-sensor
communication, 189 kbit/s, and above all the analog half of PSI5, which is
where its difficulty lives. **The PSI5 base standard was not read**:
<https://psi5.org/specification> hands it out through a form that asks for
personal details. Every figure
below rests on secondary sources or on memory, as marked, so "as specified"
cannot be claimed for any of it.

Evidence level: **cycle model and RTL simulation** at 48 MHz against a sensor
model built from those sources. Nothing ran at gate level, in an FPGA or
against a real sensor or transceiver.

## What was built

`firmware/psi5_ecu.pasm`: 52 words, one core, SYNC on an output pad, RX on an
input pad. 1 tick = 0.5 us (CLKDIV 24, exact), 16 ticks per bit. SYNC is a
31 us trigger for an external sync-pulse generator; RX is the output of an
external current comparator. From each mid-bit transition the next bit's
value is sampled 5.5 us later and the next transition is waited for, so the
decoder follows the sensor's own bit time. The CRC tap checks parity (width 1)
or the CRC (width 3, polynomial 011, preset 2); a good frame leaves 0. Two FIFO
words per frame: the bits, and flags with a time stamp. The line unit's
Manchester receiver was not used: it belongs to core 0, and by the loop gains
in `isa.md` §4.7 a sender 5 % off its rate would leave its window after about
20 bits (an estimate from the text, not tried).

## Timing: sources against measured

| Figure | Source | Value | Measured (model; RTL: `psi5_three_slots_parity`) |
|---|---|---|---|
| Coding | Teledyne LeCroy PSI5 decode guide, <https://www.teledynelecroy.com/doc/docview.aspx?id=7720> | 0 = rise, 1 = fall in mid-bit; two start bits 0; 10 to 28 data bits; even parity or 3 CRC bits; idle low | frames of 10, 16, 20, 24 and 28 bits read |
| Bit time | search excerpt of a transceiver datasheet (119 to 132 kbit/s) | 7.6 to 8.4 us | 7.2 to 9.8 us read; at 5.0 and 11.5 us every frame is flagged |
| Edge jitter | none found | - | every edge moved by up to +/- 0.4 us read at 8.0 and 8.4 us per bit, +/- 0.25 us at 7.6 (`test_edge_jitter`) |
| Gap between frames | same excerpt | >= 8.4 us | 8.4 us after a last bit of either value read |
| Sync period, P10P-500/3L | search excerpt of a transceiver application note | 495 to 505 us | 500.000 us |
| Slot 1 start | same excerpt | 44 us | time stamp within 0.26 us of the sensor model's 44, 181.3 and 328.9 us |
| CRC | a transceiver manual quoted on its maker's forum, <https://community.st.com/interface-and-connectivity-ics-52/l9663-1-psi5-transceiver-not-communicating-through-spi-67030>: g(x) = 1 + x + x^3, initial value 111 | - | - |
| Bit order, CRC augmentation, C2 sent before C1, C0 | **memory, unchecked** | - | the tap's preset 2 matches the far end's augmented CRC for every length tried |

The sync pulse's shape and voltage, and the 31 us trigger width, are not from
any source: the pulse belongs to the transceiver.

## Faults the firmware reports

Wrong parity or CRC; a missing mid-bit transition (a frame cut short, or not
Manchester); a second start bit that is not 0; a bit after the last one. If
the host does not read, words are dropped, never waited on, and a marker bit
lets it find the pairs again (`test_faulty_frames_are_reported`,
`test_frame_too_long_is_reported`, `test_slow_host_loses_words_in_a_visible_way`;
RTL: `psi5_three_slots_parity`, `psi5_crc_frames`).

## Not covered, and known limits

* ECU-to-sensor communication (sync pulses left out or lengthened as data).
* 189 kbit/s: 5.29 us is not a whole number of these ticks; it needs its own
  divider and was not tried.
* A frame still running when the period ends is finished before the next sync
  trigger, which is then late (`test_frame_over_the_period_end_delays_one_sync`).
* RX is not watched from SYNC's rise until 3.5 us after its fall (by
  instruction count). In asynchronous mode (no sync pulse) the same gap is
  5.5 us every 30 ms.
* Two sensors sending at once are not told apart from one broken frame.

## External parts

The whole PSI5 physical layer: the supply for the sensor line, the generator
that raises it for the sync pulse, and current sensing with its threshold.
PSI5 transceiver ICs usually contain the Manchester decoder as well and hand
frames over on SPI; with such a part this firmware has no work, and the chip
would run an SPI master. What is shown here is the digital half behind a bare
comparator front end, which is the easy half.

## What the docs did not say

* The far-end plumbing gap of the other pages; `chip.eff_pins()` (for a
  virtual pin) was found in `tools/pe/sim.py`.
* Whether a host-supplied define may override a `.define` in the file.
  `asm.md` says the names must be distinct from labels, nothing on precedence.
  Not tried: PERIOD and SYNCW were made host-supplied.
* Nothing says a core cannot watch a pin and keep time in one instruction
  unless the time is the WAIT's own timeout; that is the design here, read out
  of `isa.md` §5.2. The constant that turns the timeout's remainder into a
  time stamp was wrong by 4 ticks in the first version (a miscount of the
  WAIT's opening attempt); the model test showed 42 us for a 44 us slot.
* `python -m pe.run` cannot attach a far end (a constant `--ui` and a UART
  decoder are what it has), so it was not used for any of the four.

## Limits of the instruction set

* **One WAIT at a time.** Watching RX and keeping the sync period are one
  WAIT whose timeout is the time left in the period, recomputed from `ticks`
  before every frame (6 words). Hence the limits on a frame crossing the
  period's end and on the unwatched microseconds around the trigger.
* **No FIFO-level test other than "full"**: two words cannot be pushed as a
  pair or not at all, hence the marker bit.
* **The CRC tap is the non-augmented form.** PSI5's augmented CRC with preset
  111 needs preset 2 there; found by trying the 8 presets against the far
  end's computation, 0 words of cost.
* `ticks` is 16 bits: a period longer than 32.7 ms needs another scheme.

## Evidence

At commit `e9dd310` (the commit after it touches these report pages alone), on
the build host: `test/model/test_blind2_psi5.py`, 34 tests, passed on the
cycle model (with the group's other three files: 90 passed); the RTL module
`test/test_blind2_c.py` through the SPI port: 10 of 10 passed, 2 of them
this protocol's (`psi5_three_slots_parity`, `psi5_crc_frames`). No mutants were run against these tests, and no
sigrok decoder was tried.
