# PROFIBUS DP frame (blind test, round 2)

**Verdict: a working subset.** What is covered: the FDL frame layer on the
digital side of an RS-485 transceiver, as the active station of one message
cycle, at 9.6 kbit/s to 1.5 Mbit/s. All five frame formats are sent and
received (SD1, SD2, SD3, SD4, SC) with 8E1 characters, no idle between the
characters sent, the FCS computed and checked in firmware, the idle before a
request and the slot time. What is not: 3, 6 and 12 Mbit/s, the passive
(slave) role, and everything above the frame: the token ring and the DP state
machine.

Evidence level: **cycle model and RTL simulation**. Nothing here ran at gate
level, in an FPGA, through a transceiver or against a real PROFIBUS station.
The protocol was read from a secondary source (below), not from IEC 61158.

## What was built

`firmware/profibus_fdl.pasm`: 153 words, one core, no v0.3 instruction. Pins:
TX and DE on output pads, RX on an input pad. A bit is 32 ticks; the bit rate
is set by CLKDIV alone. The host pushes a header word and the frame's bytes
without FCS and ED; it pops the answer's characters, 4 per word, and a status
word with one bit per fault, then a global flag says the cycle is over. The
frame's length is followed from its start delimiter and LE, not from silence.

Far end: `test/model/profibus_device.py`: a character decoder working from
the bus levels by its own bit clock, and a passive station that checks each
request (idle before it, spacing of its characters, parity, FCS) and answers
after a set station delay, with a choice of faults. Tests:
`test/model/test_blind2_profibus.py` (15 tests, 33 cases) and `pb_*` in
`test/test_blind2_d.py` (3 tests, RTL through the SPI host port).

## Bit rates at 48 MHz

| Bit rate | CLKDIV | Clocks per bit | Status |
|---|---|---|---|
| 9.6 k | 156.25 | 5000 | exact divider; not run (same program as 19.2 k) |
| 19.2 k | 78.125 | 2500 | model test |
| 45.45 k | 33 + 1/256 | 1056.1 | model test; 45449 bit/s (-0.002 %) |
| 93.75 k, 187.5 k | 16, 8 | 512, 256 | model test |
| 500 k | 3 | 96 | model and RTL |
| 1.5 M | 1 | 32 | model and RTL |
| 3 M, 6 M, 12 M | - | 16, 8, 4 | **not reachable with this program** |

Why not above 1.5 Mbit/s: between two received characters the firmware does
about 24 ticks of work (parity compare, packing, FCS, the length count), and
a tick cannot be shorter than a clock. At 3 Mbit/s a bit is 16 clocks and the
half bit between a stop bit's middle and the next start bit is 8. A receiver
that left parity and FCS to the host might reach 3 Mbit/s; at 12 Mbit/s a bit
is 4 clocks and the two-clock synchroniser alone is half of it. Neither was
attempted.

## Timing figures

Source: M. Felser, PROFIBUS Manual, <https://www.felser.ch/profibus-manual/>,
pages "UART coding", "Telegram formats", "Checksum", "Time relationships".
Measured by the station at 1.5 Mbit/s; the same asserts run in the model and
in RTL.

| Figure | Manual | Measured |
|---|---|---|
| Character | start, 8 data, even parity, stop: 11 bits | every edge on the station's 666.67 ns grid (0.000 ns off in the model, under 1 ns in RTL) |
| Idle between characters of a frame | none | start to start is 11 bits, 0.000 ns over (model); under 1 ns (RTL) |
| Idle before a request (SYN) | >= 33 bits | 43.3 bits after an answer |
| Driver enable | not in the pages read | on 34 ticks (708 ns) before the start bit, off at the end of the last stop bit (0 ns) |
| min TSDR | 11 bits | an answer starting 11 bits after the request is received |
| max TSDR at 1.5 M | 150 bits | received |
| Slot time TSL at 1.5 M | 300 bits | an answer at 295 bits is taken, one at 305 is "no response"; the status comes 300.4 bits after the driver is released |

The idle before a request is 43 bits, not 33, on purpose: the firmware sees
levels, not characters, and a character can end with 9 high bits. Waiting for
42 bits of high line guarantees 33 bits of idle; a first version waited 33
and the station measured 32.3 after an aborted answer.

## Faults the firmware reports

Each sets its own status bit, each is injected by the station in a test, and
the cycle after is clean: parity error; framing error (low stop bit, start bit
gone); the frame stopped early or had more than about 0.75 bit of idle inside
(0.5 bit passes, 1 bit does not); FCS wrong; ED wrong; unknown start delimiter
or bad SD2 header (LE and LEr differ, LE outside 4..249); RX FIFO overflow; no
response within TSL. The station's bit clock was run 1 % and 2 % off over a
255-character answer and read right; the tolerance the standard asks was not
in the pages read.

## Not covered

* **3, 6, 12 Mbit/s**: above.
* **The slave role**: answering within max TSDR needs the reply in firmware.
* **The DP state machine** (Set_Prm, Chk_Cfg, Data_Exchange sequencing,
  diagnostics), **the token ring** (LAS, GAP update, target rotation time)
  and **retries**: left to the host. A token frame can be sent and received
  as a frame; nothing acts on it.
* **A late host.** One FIFO load holds a request of 28 bytes before FCS; a
  longer one needs the host to refill during the frame, and a word that comes
  late leaves idle inside the request. The firmware cannot see it; the
  station does, and a test shows it.
* min TSDR is not checked: an answer that starts too early is accepted.
* Data bits LSB first and "LE counts DA, SA, FC and the data" are from
  memory, not from the pages read.

## External parts

An RS-485 transceiver with separate driver enable (DE) and the receiver
always enabled, bus termination and biasing so that an undriven bus reads 1,
and for 1.5 Mbit/s a transceiver rated for it.

## What the docs did not say

* isa.md §4.5 lists the CRC tap's protocols but not its smallest case: with
  width 1 and polynomial 1 the register is the running parity of the bits
  shifted. That replaces a 12-instruction parity fold (as `modbus_rtu` does
  it) with `mov pins, crc`. Worked out from §4.5's formula, confirmed on the
  model.
* `host.load_program` checks against the 2-core profile unless told
  otherwise, and `ModelHost()` builds 4 cores: neither is the release chip.
  Found in `tools/pe/profile.py` and `tools/pe/modelhost.py`.
* The global flags are shown in isa.md as a way for cores to signal each
  other; that the host can use one as "reply complete" (FLAGS_SET reads the
  flags) is there but easy to miss. Used here because the last word of a
  variable-length reply is otherwise indistinguishable from data.
* Read as examples: `firmware/modbus_rtu.pasm`, `test/model/test_modbus.py`,
  `test/test_post_freeze.py`.

## Limits of the instruction set

* **Four registers.** The FCS sum, the bytes left, the fault bits and the
  character count share two registers as high and low bytes; a loop test is
  then 3 instructions (`mov`, `and`, `jmp`) instead of `jmp rN--`.
* **No wait until a given tick.** "No idle between characters" means every
  path from a stop bit to the next start bit is the same length: each was
  counted by hand to 6 ticks and padded.
* **MOV to the ISR clears its count**, so 4-per-word packing while also
  reading each byte needs the OSR as a second copy and a counter.
* **One link register**: the receive routine cannot call anything.
* 13-bit ALU immediates: two fault bits cost an `ldi` each.
* The line unit's NRZ receiver cannot take UART characters (a character can
  hold 10 equal bits; it ends a frame after 8), so core 0's line unit does
  not help here.
