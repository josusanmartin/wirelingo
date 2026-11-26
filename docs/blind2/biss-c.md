# Blind test, round 2: BiSS-C

**Verdict: fits** for what the candidate list names: a point-to-point master
reading single-cycle data (MA, SLO, ACK, START, CDS, position, error and
warning bits, the 6-bit CRC, the BiSS timeout), with the line delay followed
bit by bit. It takes **two cores**. MA runs at up to 8 MHz, not the 10 MHz the
protocol allows. Register access (the protocol built from the CDM and CDS
bits) is **not** implemented: the two bits are carried, one of each per cycle.
Evidence level: **cycle model and RTL simulation**. Nothing here ran at gate
level, in an FPGA or against a real encoder.

## What was built

`firmware/biss_c.pasm`, two programs:

* `biss_ma`, 5 words, any core but 0: MA on a side-set pin, H ticks low and H
  high while a global flag is set, idle high; with a second flag set it then
  holds MA low until told (CDM = 1).
* `biss_c`, 47 words, core 0: checks that SLO is high (the slave's timeout has
  ended), starts MA, waits for ACK and then for the START bit's rising edge
  with edge WAITs (caught at clock resolution), and samples every later bit
  2 H ticks apart from 1.5 bit times after that edge. CDS is kept; position,
  nE, nW and the CRC go through the CRC tap (width 6, polynomial 0x03) and to
  the host; then it stops MA and times SLO's return.

Why two cores: a core that waits for an edge cannot toggle a pin (side-set on
a stalled instruction repeats one value), and the START edge has to be found
while MA keeps running. Sampling from the START edge instead of from MA's own
edges is what the specification calls line delay compensation: the delay may
be any length, and MA simply runs until the last bit has been read (a
point-to-point slave sends zeros for the extra clocks).

Pins: MA on an output pad, SLO on an input pad. Tick = 1 clock (CLKDIV 1):
H = 3 is 8 MHz, H = 24 is 1 MHz, H <= 86 (279 kHz); slower with a divider
(CLKDIV 4, H = 75 is 80 kHz).

## Timing figures

Sources: *BiSS C Protocol Description* rev. D2 (biss-interface.com), Table 10
and pp. 5-14; Renishaw, *BiSS C-mode (unidirectional) for RESOLUTE and FORTiS
encoders* (CRC, nE/nW, "the MA clock frequency must be constant", duty 1:1);
*BiSS AN21* (a CRC example). All read as text extracted from the PDFs.

| Figure | Specification | Got | Where |
|---|---|---|---|
| MA frequency | 80 kHz to 10 MHz (D2 Table 10) | 8 MHz (125.000 ns, 62.5 low), 1 MHz, 279 kHz, 80 kHz, each constant inside a cycle. **10 MHz is not reached**: 48 MHz / 10 MHz is 4.8 clocks; 5 clocks (9.6 MHz) would be a 40/60 clock and was not built | model `test_ma_rates`; RTL at 8 and 1 MHz |
| Line delay | 0 to 40 us, measured from MA's 2nd rising edge to SLO's fall (D2 Table 10) | 0 to 40 us read right, in quarter-clock steps from 0 to 250 ns, at 8 MHz | model `test_line_delay_is_followed_at_8mhz`; RTL at 333.3 ns |
| Sample point | none given for the master ("not fixed", D2 p.5) | within one clock (20.8 ns) after the bit's middle: with each bit valid for only 2 clocks (41.8 ns) around its middle every delay phase reads; with 1 clock some do not | model `test_sample_point_window` |
| ACK length (slave busy) | start bit 2 MA periods to 40 us after the latch (D2 Table 10) | 1 to 319 clocks of ACK at 8 MHz read right | model `test_ack_length` |
| BiSS timeout | 12.5 to 40 us (D2 Table 10); the next cycle only after SLO is high (p.9) | slaves with 12.5, 20 and 40 us: the next cycle starts 0.6 us after SLO rises, never before; the measured length agrees within 0.4 us (RTL: 20.38 us read for 20) | model `test_timeout_is_waited_for`; RTL |
| CRC | x^6 + x + 1, start 0, inverted, MSB first, over position, nE, nW | AN21's vector (0x1C for 010011010101) in the far end; a wrong CRC bit and a wrong data bit are both reported | model, RTL |
| CDM | MA level during the timeout, inverted (D2 Fig. 9) | 16 random bits arrive at the slave; 16 random CDS bits arrive at the host | model; RTL 4 cycles |

A missing encoder (no ACK), one that never sends START, a line stuck low and
a slave that never releases SLO each end the cycle with their own code after
a tick budget (`test_a_silent_encoder_is_reported`,
`test_slo_never_released_is_reported`).

## Evidence

Model: 32 tests in `test/model/test_blind2_biss_c.py`. RTL through the SPI port: 3 tests in
`test/test_blind2_b.py` (`biss_`), under 1 ms of simulated time each. The encoder is
`test/model/biss_c_device.py`.

## What is not covered

* **Register communication.** The frame of CDM bits a register access needs
  (and its CRC) is host software that was not written.
* **10 MHz**, and any MA period that is not an even number of clocks.
* Bus structures with several slaves, and BiSS Safety. Position lengths of 18
  to 64 bits were run; the host tells the firmware the length.
* The host must take a cycle's words before asking for the next (4 to 5 words
  of an 8-word FIFO); the firmware does not check.
* The encoder model is one reading of the documents; the adaptive timeout
  variant is not modelled. No real encoder has been tried. Jitter on the line
  was not examined: the 2-clock window above is all the margin there is at
  8 MHz.
* **Reset window.** Output pads are 0 from reset until the host writes
  PIN_OUT, so MA is low for that time and then rises once. A slave sees one
  edge and times out; the first cycle waits for SLO high. Not tested against
  a real encoder.

## External parts

RS-422 driver (MA) and receiver (SLO). The pads are 3.3 V CMOS.

## What the docs did not say

Read for this: as for [Modbus ASCII](modbus-ascii.md), plus
`tools/pe/asm.py` for `assemble_all`.

* `asm.md` says a file may hold several `.program` blocks but not how to get
  them: `asm.assemble` refuses such a file; `asm.assemble_all` was found in
  the source.
* A program's file cannot say that it needs the CRC tap set up or a pin
  given to another core: there is no directive for CRCCTRL or PIN_OWNER, and
  `load_program` writes neither. The host writes both (isa.md 6.2); the
  register names came from `tools/pe/sim.py`.
* isa.md 4.5 gives the CRC residues for USB and Ethernet. For a CRC sent
  inverted with start value 0 (BiSS) the register ends at the CRC of the
  inverted bits alone, 0x02 here; computed, then checked against the far end.
* **Whose clock edge is a model step?** `chip.step(ui_in)` takes "the pads at
  this rising edge", and `chip.outputs()` before the step is what the pads
  have shown since the edge before. A test that labels both with the same
  time gives the far end one clock of extra round trip. The first version of
  the line-delay test had that error (round 1 reports the same trap); the
  sample-point test above found it.
* A FIFO read through `ModelHost` steps the chip: see Modbus ASCII.
* The first firmware sampled one clock late (a `jmp t` between the WAIT and
  the timed instruction was not counted). The narrow-eye far end showed it,
  not the plain one.

## Limits of the instruction set that were hit

* **A stalled instruction cannot toggle a pin**, so "clock out while waiting
  for an edge" costs a second core and two global flags. This is the limit
  that shapes the design.
* **Delay field.** 7 bits with one side-set pin (H <= 128), 8 without; the
  sampler's longest delay is 3 H - 5, so H <= 86 at one divider setting.
* **Tick = clock at best**, so 8 MHz is the highest 1:1 MA rate and the sample
  point is known to one clock.
* The CRC tap at width 6 worked as isa.md says; nothing to add.
* `jmp !t` (v0.3) is used once.

## Reproduce

```
PYTHONPATH=tools python -m pytest -q test/model/test_blind2_biss_c.py
cd test && make COCOTB_TEST_MODULES=test_blind2_b COCOTB_TEST_FILTER=biss_
```
