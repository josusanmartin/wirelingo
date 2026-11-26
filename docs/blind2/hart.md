# HART (blind test, round 2)

**Verdict: a working subset.** Two things were built and they deserve
different words.

* **The frame layer behind a modem IC: covered**, as a master doing one
  transaction. With a HART modem chip (TXD, RTS, RXD, CD) the digital side is
  a 1200 bit/s UART with odd parity and a frame parser. That is easy; the
  protocol's difficulty is in the modem.
* **The Bell 202 modem's digital halves on the two other cores: shown on
  ideal signals only.** A core can make phase-continuous 1200/2200 Hz as a
  square wave, and another can tell the tones apart by timing a comparator's
  edges. The analog part (wave shaping, the band-pass filter, the comparator,
  coupling to the current loop) is external, nothing analog was simulated,
  and a square wave from a pad is not a compliant HART signal.

Not covered: the master's bus arbitration timers, burst mode, retries, the
slave role, and any physical-layer figure (amplitude, wave shape, carrier
detect level). The protocol was read from secondary sources (below), not from
the HART specifications.

Evidence level: **cycle model and RTL simulation**. Nothing ran at gate
level, in an FPGA, through a modem or against a field device.

## What was built

| Program | Words | Core | Tick at 48 MHz |
|---|---|---|---|
| `firmware/hart_master.pasm`: frames and 8O1 characters | 172 | 0 | CLKDIV 625: 64 ticks per bit, exact |
| `firmware/hart_fsk_tx.pasm`: modulator | 13 | 1 | CLKDIV 39 + 16/256: 204800 steps/s, exact |
| `firmware/hart_fsk_rx.pasm`: demodulator and carrier detect | 24 | 2 | the same |

No v0.3 instruction in any of them. With a modem IC: 4 pads and one core.
With the two FSK cores: one output pad, one input pad, all three cores, and
the four modem signals on virtual pins.

`hart_master`: the host pushes a header and the frame from delimiter to last
data byte. The firmware refuses to talk over a carrier, raises RTS, sends the
preambles, the bytes and the check byte it computes, and drops RTS at the end
of the last stop bit. It then waits for carrier (slave time-out), looks for
two 0xFF followed by a delimiter, and follows the frame's length from the
delimiter and the byte count. The host pops the answer's characters and a
status word with one bit per fault.

`hart_fsk_tx`: a 16-bit phase accumulator stepped 204800 times a second; each
carry toggles the pad. Steps of 768 and 1408 give 1200.000 and 2200.000 Hz on
average, and changing the step changes the tone without a jump in phase.

`hart_fsk_rx`: after each comparator edge it waits about 280 us for the next
(`wait pins != rN`, a level compare, so no edge is lost between waits). An
edge in time is 2200 Hz; none is 1200 Hz. Carrier detect needs 6 half cycles
in band.

Far end: `test/model/hart_device.py`: a field device behind either a modem's
digital side or the FSK line. On the FSK line it reads the chip's square wave
by half-cycle lengths (its own method, not the firmware's) and answers with
an ideal comparator's output at a chosen phase. Tests:
`test/model/test_blind2_hart.py` (16 tests, 28 cases) and `hart_*` in
`test/test_blind2_d.py` (3 tests, RTL through the SPI host port).

## Time scaling: what ran at true speed

A HART bit is 40000 clocks at 48 MHz and a short transaction about 12 million.
So most tests divide every CLKDIV by one factor and run the far end faster by
the same factor: 625 for the frame layer alone (CLKDIV 1, 64 clocks per bit),
39.0625 for the three cores (1024 clocks per bit). The programs count ticks,
so their waveforms in ticks are the same; the input synchroniser's two clocks
become a larger part of a tick, which these programs do not depend on at this
resolution. **At the real dividers** only this ran: one character's timing
(model), and the tones with a loop-back through the demodulator (model: 16 ms;
RTL: the modulator alone for 4.4 ms). No whole transaction ran at true speed.

## Timing figures

Sources: TI application note SLAAEH0, "A Basic Guide to the HART Protocol"
(November 2023), <https://www.ti.com/lit/pdf/slaaeh0>, 1.3 and 1.5; FieldComm
Group support article "How is Character Time calculated?",
<https://support.fieldcommgroup.org/support/solutions/articles/8000040648>.

| Figure | Source | Measured |
|---|---|---|
| Bit | 833.33 us | start bit 833.333 us (true speed, model) |
| Character | 11 bits, odd parity | preamble characters 11 bits + 3 ticks apart, frame bytes + 7 ticks (0.11 bit) |
| Gap between characters | under 1 character time | sent: 0.11 bit at most. Received: 0.9 character accepted, 1.2 reported |
| Slave time-out STO | 28 character times (256.7 ms) | "no carrier" 28.02 character times after RTS fell |
| Mark, space | 1200, 2200 Hz | 1200.00 and 2201.12 Hz over 12 and 23 half cycles (true speed, model); within 1 % asserted in the scaled runs |
| Half cycle | 416.67, 227.27 us | each within one step (4.88 us: 1.2 % and 2.1 %) of its value; across a change of tone none outside 224.6 to 419.9 us |
| Carrier around a request | not in what was read | on 1.09 bits before the first start bit, off at the end of the last stop bit |
| Demodulator delay | - | 125 to 406 us from a bit edge on the line to RXD, over 195 edges |
| Carrier detect | not in what was read | up 2.35 ms after the carrier starts |

The tones' 1 % tolerance is from memory. One half cycle can be 2.1 % off
because edges fall on 4.88 us steps; the average is exact.

### The demodulator's margin

The tone is known only when a half cycle ends (2200 Hz) or runs past the
280 us threshold (1200 Hz). For a bit edge that falls a fraction *f* into a
half cycle, the delay to RXD works out to between about 116 and 400 us in
both directions (to space: 164 to 391; to mark: 116 to 396, for a threshold of
exactly 280 us). The measured 125 to 406 us is a spread of 0.34 bit. A UART
that times its mid-bit sample from a start edge delayed by one such value,
and reads data edges delayed by another, keeps about 0.17 bit of margin
before the sender's clock error. The far end's bit clock and tones were run
1 % off in opposite directions and the answer was read; 2 % was not tried on
the FSK path. A filter, or placing each bit edge from the length of the half
cycle that holds it, would do better. Neither was built.

## Faults the firmware reports

Check byte wrong; parity error; framing error; the message cut (no start bit
within 11.5 bits, or carrier but no message); no start of message in HUNT
characters; no carrier within STO; line busy for STO (nothing sent, the
request's words dropped); RX FIFO overflow. Each is injected by the far end in
a model test. A delimiter with a parity error is, by the rule read, not a
start of message: it is reported as "carrier but no message".

## External parts

With a modem IC: the modem and its loop coupling; RTS is active high here, so
an active-low modem input needs an inverter. Without one: a wave-shaping
filter and loop driver after the FSK pad, a band-pass filter and a comparator
with hysteresis before the input pad, and the coupling network. None of this
is designed here.

## What the docs did not say

* isa.md §5.2 was clear where it mattered most: an edge WAIT only counts
  edges after it began, `wait pins != rN` is offered for exactly this, and
  its time-out counts from the wait's first attempt. The consequence is the
  writer's arithmetic: the 8 ticks between two waits are taken off the
  threshold by hand. (The v0.3 tick counter would time edge to edge exactly;
  this program was kept to v0.2 words and does not use it.)
* The CRC tap as a parity generator (preset 1 for odd), the profile default
  of `host.load_program`, and how far ends and RTL tests are written: see
  [profibus.md](profibus.md) and [max6675.md](max6675.md).
* isa.md §2 says a virtual pin reads its output register. It follows, but is
  not said, that a signal between two cores has no synchroniser delay.

## Limits of the instruction set

* **No multiply and no filter**: the demodulator can only time zero
  crossings. The cost is the 0.34 bit spread above.
* **Four registers and one link register**: the same packing of two values
  per register as in the PROFIBUS program, and three copies of the
  preamble-hunt code (9 words each) because the receive routine cannot be
  called from a subroutine.
* **Tones that do not divide the clock**: 2200 Hz is not a whole number of
  clocks or ticks; a phase accumulator with the fractional divider makes the
  average exact at the cost of 4.88 us steps. A finer step (0.3 us) fits the
  divider but then the time-scaled tests could not use one factor for all
  three cores; it was not built.
* All three cores are used: with the FSK cores nothing else runs on the chip.
