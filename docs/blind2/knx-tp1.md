# Blind test, round 2: KNX TP1

**Verdict: a working subset.** One core is a bit-level TP1 node on the digital
side of an analog-only KNX transceiver: it sends standard frames with bus
access and arbitration, receives every frame on the pair, checks parities
and the check octet, and answers frames addressed to it with ACK or NAK at
the right time. What keeps it from "fits" is under *What is not covered*: the
TP1 volume of the KNX standard could not be opened, so no tolerance is known
and the far end's limits are its author's; group addresses need the host
inside the acknowledge deadline; repetition, BUSY and extended frames are
not in the firmware. Evidence level: **cycle model and RTL simulation**.
Nothing here ran at gate level, in an FPGA, on a transceiver or on a KNX
installation.

## What was built

`firmware/knx_tp1.pasm`: 225 of 256 words, one core, two pins (TX high for
the 35 us of an active pulse, RX high while the pair is pulled), 48 ticks per
bit (tick 2.17 us, CLKDIV 104 + 43/256).

One loop does both directions. Every character is read from RX bit by bit,
17 us into the pulse time; while the node is sending, the same loop drives
the bits. So its own frames come back to the host like anyone's, a collision
is a bit read that differs from the bit driven, and a sender that loses
simply goes on as the receiver of the winner's frame. The check octet is
made and checked by the CRC tap (width 8, polynomial 0x01: the register
then holds the XOR of the octets).

* Send: the host pushes a count and the octets. The firmware waits for 50
  bit times of silence (53 on request, for normal and low priority), sends
  the characters 13 bit times apart, appends the check octet, listens for
  the acknowledge and reports it.
* Receive: three octets per word, then an end word with the octet count,
  the acknowledge character seen or sent, and eight flags (ours, lost
  arbitration, parity or framing error, not addressed to us, FIFO full, ...).
* Acknowledge: a frame of 6 octets or more whose destination is this node's
  individual address (a build constant) is answered 15 bit times after its
  last stop bit: ACK if parities and check octet are right, NAK if not. For
  any other frame the host can ask for the answer by setting a flag while
  the frame runs, as a TP-UART's host does.

## Timing figures

Sources: onsemi NCN5110 data sheet and EVBUM2715, ST STKNX data sheet (bit
coding and the TX/RX pins); KNX 03_03_02 *Data Link Layer General*
v01.02.02, Table 1 (13, 15, 50 and 53 bit times), found as a copy on a
vendor's forum; the KNX Association's tutorial *Serial Data Transmission and
KNX Protocol* (frame, check field, ACK/NAK/BUSY values); G. Neugschwandtner's
TU Wien thesis, section 3 (collision rule). All but the Data Link Layer
volume are secondary. All read as extracted text.

| Figure | Source says | Got | Where |
|---|---|---|---|
| Bit time | 104 us (9600 bit/s) | 104.168 us (9599.9 bit/s, 12.5 ppm long); bit starts within 0.05 us of the grid | model, real divider |
| Active pulse | 35 us; no tolerance found | 34.72 us (16 ticks) | model, real divider |
| Character to character | 13 bit times | 1354.2 us | model, real divider |
| Our acknowledge | 15 bit times after the frame | 15.02 bit times on the model, 15.03 on the RTL (2 to 3 us late: the frame's end is known from RX) | model and RTL, scaled divider |
| Bus access | 50 bit times of silence; 53 at normal and low priority | 50.3 and 53.1 bit times after the last character | model, scaled divider |
| Collision | a sender reading a 0 it did not send withdraws | stops in that bit: no pulse of ours after it | model and RTL |

The real divider is run once on the model (`test_send_at_the_real_divider`).
Every other test, and every RTL test, runs the divider 13 times faster with
the bus model's times scaled the same: an exchange is 20 ms, a million
clocks, and the program counts ticks either way.

## Evidence

Model: 28 tests in `test/model/test_blind2_knx_tp1.py`. RTL through the SPI port: 3 tests in
`test/test_blind2_b.py` (`knx_`), up to 4.3 ms of simulated time. The bus and the peer are
`test/model/knx_tp1_device.py`.

## What is not covered

* **Tolerances.** No source read gives the allowed pulse width or bit
  position error for a transmitter, or what a receiver must accept. The bus
  model's limits (1 us on the pulse, 2 us on the grid, 5 us on the pauses)
  are its author's choice. The firmware samples each bit once, 17 us after
  the bit's nominal start; whether that meets the standard's receiver window
  is unknown.
* **Group addresses.** The firmware compares one individual address. A
  device normally acknowledges the group addresses in its table; here the
  host must read the first two words and set a flag before the frame ends
  (`test_host_asks_for_an_acknowledge_of_a_group_frame`). Over SPI that
  leaves about 3 ms on the shortest frame; it was not run against a real
  host.
* **BUSY** is never sent. **Repetition** after NAK, BUSY, no answer or lost
  arbitration is the host's: it is told and must push the frame again.
* **Extended frames** and poll frames. Reception counts up to 255 octets and
  reports them all, but nothing longer than a standard frame was tested;
  sending is limited to 22 octets and the check octet.
* **A host that does not read stalls the receiver**: the end word waits for
  room in the RX FIFO, and the core is deaf meanwhile. Dropped data words set
  a flag (`test_rx_fifo_overflow_is_flagged`).
* All words of a frame to send must be pushed in one burst: the firmware
  pulls them with the bus already taken.
* It uses **all eight global flags**, so no other program on the chip can use
  flags beside it.
* The transceiver's analog side (the equalisation pulse, the bus voltage, the
  receiver threshold) is the external part's. The bus model is one reading of
  the sources; the peer in it follows the same sources.

## External parts

An analog-only KNX transceiver (NCN5110 or STKNX class) with its bus
coupling. A TP-UART-style part would reduce the chip's job to a 19200 baud
UART, which the chip already does; that would have been the easy answer and
is not what was built.

## What the docs did not say

Read for this: as for [Modbus ASCII](modbus-ascii.md).

* **A delay follows a jump that is not taken.** Three timed branches in the
  first draft were one tick off for that reason; isa.md 4.2 implies it
  ("completes ... dcnt = delay") and asm.md does not mention it. Found by
  counting, before any run.
* `pull noblock` on an empty FIFO loads R0 and marks the OSR full (isa.md
  5.2). A program that wants "is a frame waiting?" has to ask `jmp txne`
  first; nothing warns that the non-blocking pull cannot answer it.
* isa.md lists FLAGS as an IN source; that made the end word one instruction.
  That the eight flags are the only state a program has beyond its four
  registers, two shift registers and the CRC is nowhere said as a budget.
* Nothing in the docs says which registry tests a new firmware file must be
  entered in. `test/model/test_firmware_words.py` and `test_v03_isa.py` were
  read to find out (not run, not changed).

## Limits of the instruction set that were hit

* **Four registers.** The octet count, the octets still to send and the
  parity share r0; eight global flags hold the rest of the state. Without the
  flags this would not fit one core.
* **No bit test and no ISR bit count.** The last bit received is
  `mov r1, ::isr` / `and r1, 1`; the address compare is the same with 0xFF,
  against bit-reversed constants.
* **13-bit ALU immediates.** Clearing bit 0 of r0 is `shr` then `shl` (2
  words, 2 ticks) because the mask 0x3FFE does not fit.
* **The CRC tap as XOR.** Width 8, polynomial 0x01 gives the XOR of the
  octets bit-reversed; turning it round to send costs 3 words through the
  OSR, which is free only because the frame's data is gone by then.
* **One link register, and timing.** The character loop is entered from six
  places at a fixed tick; it is written flat, with no CALL at all.
* 225 of 256 words: BUSY or a repeat counter would still fit, a group
  address table would not (and a table read needs the OSR, which holds the
  frame).
* v0.3 only: `mov r, ticks` (the 13, 15 and 50 bit times are all timed from
  one tick-count sample per character), `jmp !t`.

## Reproduce

```
PYTHONPATH=tools python -m pytest -q test/model/test_blind2_knx_tp1.py
cd test && make COCOTB_TEST_MODULES=test_blind2_b COCOTB_TEST_FILTER=knx_
```
