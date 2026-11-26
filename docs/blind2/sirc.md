# Blind test, round 2: Sony SIRC infrared

**Verdict: fits**, transmit and receive, 12-, 15- and 20-bit frames, each
direction one core. With the caveat that there is no public Sony
specification: every figure comes from secondary descriptions, which give no
tolerances. Evidence level: **cycle model and RTL simulation**. Nothing here
ran at gate level, in an FPGA, or with an LED and a receiver module.

## What was built

`firmware/sirc.pasm`, two independent programs:

* `sirc_tx`, 30 words: the 40 kHz carrier on one output pad (1 tick on, 3
  off: tick 6.25 us, CLKDIV 300), a 2.4 ms start burst, then per bit a 0.6 ms
  space and a burst of 0.6 ms (0) or 1.2 ms (1), least significant bit first.
  The host's word gives the bit count, the bits and how many copies to send;
  copies start 45 ms apart, timed with the tick counter.
* `sirc_rx`, 54 words: reads the output of a 40 kHz receiver module (active
  low) with level WAITs and timeouts (tick 10 us, CLKDIV 480). One word per
  frame: the bits, their count, and four fault bits (count not 12, 15 or 20;
  a hole inside the frame; a burst too short; a burst too long).

## Timing figures

Sources, all secondary: SB-Projects, *Sony SIRC Protocol*
(sbprojects.net/knowledge/ir/sirc.php); K. Shirriff's article on Sony codes
(righto.com) for "a minimum of three times"; Vishay data sheet 82459
(TSOP48..: the TSOP4840 is the 40 kHz part) for the receiver module.

| Figure | Source says | Got | Where |
|---|---|---|---|
| Carrier | 40 kHz, duty 1/4 or 1/3 (SB) | 25 000.0 ns, 25.0 % | model and RTL at the real divider |
| Start burst | 2.4 ms | 96 carrier periods | model, RTL |
| Bit bursts | 0.6 ms (0), 1.2 ms (1) | 24 and 48 carrier periods | model, RTL |
| Space | 0.6 ms | 600.0 us (from the end of a burst's last period to the next burst) | model, RTL |
| Frame period | 45 ms start to start (SB) | 45.000 ms between copies (7200 ticks); 45.031 ms to the next word's frame | model at the real divider; RTL in ticks |
| Receiver windows | none published | start 1.8 to 3.0 ms; 0: 0.3 to 0.9 ms; 1: 0.9 to 1.5 ms; space up to 1.0 ms; all to 30 us (`test_rx_window_edges`) | model |
| Remote and module tolerance | module: burst +-4 carrier periods, delay 7 to 13 (Vishay Fig. 1) | reads remotes 10 % fast and slow through a module at +-100 us; reads its own transmitter through the module model at its corners | model; RTL one setting |
| End of frame | "wait at least 10 ms" after 12 or 15 bits (SB) | **5 ms**, for all lengths: a 20-bit frame of ones leaves only 6.6 ms before its repeat | model `test_rx_20_bits_of_ones_repeated` |

## Evidence

Model: 39 tests in `test/model/test_blind2_sirc.py`. RTL through the SPI port: 3 tests in
`test/test_blind2_b.py` (`sirc_`), up to 5.9 ms of simulated time. The far ends are in
`test/model/sirc_device.py`.

## What is not covered

* **Anything Sony specifies and the secondary sources do not.** SB-Projects
  says of its own page that it was not verified in practice.
* The receiver takes each frame as it comes. Requiring two equal frames in a
  row, as receivers commonly do, is left to the host; so is sending the
  customary three copies (the word has a copies field).
* Demodulating the carrier is the receiver module's job. The far end's module
  answers from 7 carrier cycles, the data sheet asks for 10: no test relies on
  it.
* Frame periods are 45 ms, 2.16 million clocks, so most model tests and all
  RTL receive tests run both dividers 60 times faster with the far ends'
  times scaled the same. The real dividers are run for: one
  transmitted frame and the frame period (model), one received frame (model),
  the start of a frame (RTL).

## External parts

An infrared LED with a driver transistor; a 40 kHz receiver module
(TSOP4840 class). The carrier and all timing are made in the chip, so this
one is not "trivial once the analog part exists" on the transmit side; on the
receive side the module does the hard part and the firmware measures pulse
widths.

## What the docs did not say

Read for this: as for [Modbus ASCII](modbus-ascii.md).

* isa.md says `MOV r, ticks` "sees the count before its own tick". That was
  enough to pad a frame to 7200 ticks exactly on the first try, with one
  constant found by counting instructions.
* A level WAIT with a timeout leaves the ticks **not** used in its register
  (isa.md 5.2). The burst that is being measured began before the WAIT did:
  2 or 3 ticks have gone by. The windows were 30 us off until the constants
  allowed for it; found by sweeping burst lengths, not by reading.
* Nothing says how long the cycle model takes: about 60 000 clocks a second
  here, so a 45 ms frame is over half a minute. Hence the scaled dividers.

## Limits of the instruction set that were hit

* None that changed the design. The 16-bit tick counter wraps every 0.41 s at
  this tick, far beyond one frame.
* The carrier's on-time is whole ticks: 25 % (1 of 4) here; 1/3 would need a
  divider of 400 and 3 ticks per period.
* v0.3 only: `mov r, ticks`, `jmp !t`. Without the tick counter the pad to
  45 ms would be bookkeeping in every branch, as `nec_tx` does it.

## Reproduce

```
PYTHONPATH=tools python -m pytest -q test/model/test_blind2_sirc.py
cd test && make COCOTB_TEST_MODULES=test_blind2_b COCOTB_TEST_FILTER=sirc_
```
