# Blind test, round 2: DMX RDM (ANSI E1.20), controller side

**Verdict: a working subset.** The controller's side of an RDM transaction on
a DMX512 line: request with BREAK, MAB and checksum, line turnaround, the
response with its checksum verified, the DISC_UNIQUE_BRANCH response format,
and the packet spacing of Table 3-2. Not covered: the responder role, and
interleaving with the NULL START code (dimmer level) packets a real DMX line
also carries.

Evidence level: **cycle model and RTL simulation** at 48 MHz against a line
model written from the standard. Nothing ran at gate level, in an FPGA or
against a real fixture.

## What was built

`firmware/rdm_ctrl.pasm`: 148 words, one core. TX and DE on output pads, RX on
an input pad, an RS-485 transceiver outside. 1 tick = 0.5 us (CLKDIV 24,
exact), 8 ticks per bit. The host pushes a header (slot count, mode) and the
packet without its checksum; the program sends it, adds the checksum, turns
the line around, and pushes the response's slots and an end word with the
fault flags. Mode 2 takes the discovery response, which has no BREAK: it skips
up to 7 preamble slots, wants the separator, takes 16 encoded slots and
verifies the encoded checksum. The host ANDs the 6 UID pairs
(`rdm_device.dub_decode`). The line model is `test/model/rdm_device.py`; the
project's `dmx512_tx.pasm` was read as an example of BREAK and slot timing.

## Timing: standard against measured

Source: ANSI E1.20-2010, sections 3.1 and 3.2 (Tables 3-1 to 3-4, 3.1.3),
6.2 and 7.5 (Tables 7-1, 7-2), read in the copy at
<https://getdlight.com/media/kunena/attachments/42/ANSI_E1-20_2010.pdf> (not
the publisher's site, which refused the download). Measured by the line model
on the cycle model (`test_get_set_and_every_figure` and the tests named);
`rdm_get` and `rdm_discovery` check the controller's figures on the RTL.

| Figure | E1.20 | Measured |
|---|---|---|
| BREAK, transmit | 176 to 352 us | 184.000 us |
| MARK AFTER BREAK, transmit | 12 to 88 us | 16.000 us |
| Slot | 44 us, 4 us per bit | every edge on the slot's grid, 0 ns off |
| Inter-slot time, transmit | 0 to 2.0 ms, 76 us on average | 0 with the host keeping up; a late host stretches it (`test_late_host_stretches_the_mark_between_slots`) |
| Driver off after the last stop bit (3.1.3) | within 88 us | 0 ns: the clock the stop bit ends |
| Response at the controller (Table 3-2) | 176 us to 2.8 ms | watched from 2 us to 2.8 ms; 176 us and 2.7 ms read, 2.9 ms is "no response" |
| Response BREAK, receive | 88 to 352 us | designed to take 88 to 400 us; 180 us read, 60 us and 500 us flagged |
| Inter-slot time, receive | up to 2.1 ms | cut short after 2.1 ms; 150 us read |
| Next BREAK after a response | >= 176 us | 200 us |
| Next BREAK after a broadcast | >= 176 us | 186 us |
| Next BREAK after a lost response | >= 3.0 ms | 3.011 ms |
| Next BREAK after a discovery request | >= 5.8 ms | 5.81 ms |

A responder 1.5 % fast or slow is read (`test_responder_at_the_edges_of_its_timing`).

## Faults the firmware reports

No response in 2.8 ms; wrong checksum; a low stop bit; a BREAK too short or
too long; a response cut short; in discovery, a wrong start, a wrong encoded
checksum, and two responders answering at once (`test_faulty_response_is_reported`,
`test_discovery_response_faults`, `test_discovery_of_two_responders_with_a_collision`;
RTL: `rdm_bad_checksum`). The collision is modelled as the wired AND of the
two responses, one possible outcome on RS-485, not the only one.

## Not covered

* The responder role, in-line devices and proxies.
* NULL START code packets between RDM packets. The program sends any START
  code, but always appends a checksum, which DMX512 data has not.
* What the response means (ACK_TIMER, ACK_OVERFLOW, queued messages), the
  transaction number and the discovery tree: the host's. The test runs the
  tree of section 7.3 for two responders.
* START code and sub-START code of a response are passed on, not checked.

## External parts

A 3.3 V half-duplex RS-485 transceiver with driver enable, the line's
termination and the bias that holds mark while nobody drives (the standard
requires it of the controller), and whatever isolation the installation needs.

## What the docs did not say

* The same far-end plumbing gap as the other pages (`tools/pe/modelhost.py`,
  `tools/pe/sim.py`, `test/test.py`, `test/test_post_freeze.py` were read).
* `asm.md` gives the delay field as `8 - side_count - opt` bits. That a BREAK
  of 368 ticks therefore takes two instructions is the reader's arithmetic.
* `isa.md` §5.2 on the WAIT timeout ("gives up after N + 1 unsuccessful
  ticks") and §4.1 on `ticks` were exact enough to place the 2.8 ms window
  and the 5.8 ms spacing by counting instructions; the model confirmed both
  without a correction. One count was wrong: the loop that skips the preamble
  allowed 6 slots, not 7, and the discovery test caught it on its run.

## Limits of the instruction set

* **Four registers.** The time the packet ended is kept in the OSR (2 words).
  Decoding the UID here would need a fifth value across a slot's reception;
  it was left to the host (6 ANDs) instead.
* **No test of how many bits the ISR holds**, so slots are not packed four to
  a FIFO word: one word per slot. At 44 us per slot the SPI port keeps up
  (the RTL tests read at SCK = clk / 8); the 8-word FIFO covers 350 us of
  host absence.
* **One program, one role**: 148 of 256 words. A responder would be a second
  program of similar size on another core.
* The 8-bit delay field (BREAK in two instructions) and 13-bit immediates
  (`ldi` + `or` for the end marker) cost a word each.

## Evidence

At commit `e9dd310` (the commit after it touches these report pages alone), on
the build host: `test/model/test_blind2_rdm.py`, 21 tests, passed on the
cycle model (with the group's other three files: 90 passed); the RTL module
`test/test_blind2_c.py` through the SPI port: 10 of 10 passed, 3 of them
this protocol's (`rdm_get`, `rdm_bad_checksum`, `rdm_discovery`). No mutants were run against these tests, and no
sigrok decoder was tried.
