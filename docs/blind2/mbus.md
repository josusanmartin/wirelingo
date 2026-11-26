# Blind test, round 2: M-Bus (EN 13757-2), master side

**Verdict: a working subset.** The master's data link layer as the M-Bus
documentation describes it: short, control and long frames with checksum,
8E1 characters, the reply window, SND_NKE / REQ_UD2 / RSP_UD / SND_UD, and
every reply fault that text lists reported. Not "as specified": EN 13757-2
itself was not read, the slave role was not built, and retries are left to
the host. The protocol's hard part, the 36 V bus with current-loop reception,
is an external level converter; what the chip sees is a UART at logic levels.

Evidence level: **cycle model and RTL simulation** at 48 MHz against a slave
model written from the same documentation. Nothing ran at gate level, in an
FPGA or against a real meter.

## What was built

`firmware/mbus_master.pasm`: 142 words, one core, TX on an output pad, RX on
an input pad. 16 ticks per bit; CLKDIV = 48 MHz / (16 x baud). The host pushes
C, A and any CI and data bytes; the program adds 10h or 68h L L 68h, the
checksum and 16h, sends them, and for a request that expects a reply receives
and parses it. It pushes each received character, then an end word: frame
type, when the reply started, and the fault flags. The slave is
`test/model/mbus_device.py`.

## Timing: documentation against measured

Source: *The M-Bus: A Documentation*, M-Bus Usergroup, chapter 5 "Data Link
Layer" (5.1 to 5.5), <https://m-bus.com/documentation-wired/05-data-link-layer>,
read through a tool that returned a summary of the page, not its text.

| Figure | Documentation | Measured (model; RTL where named) |
|---|---|---|
| Baud rate | 300 to 9600 | divider exact at 300, 2400, 9600, 38400: 10000, 1250, 312.5, 78.125 clocks per tick (`test_words_and_dividers`) |
| Character | start, 8 data LSB first, even parity, stop | every edge on the bit grid of its start edge, 0 ns off at 2400, 9600 and 38400 baud; RTL (`mbus_snd_nke`): within the clock's 32 ppm |
| Pause inside a telegram | none | 0 ns between characters with the host keeping the FIFO fed |
| Slave's reply | 11 bit times to 330 bit times + 50 ms after the request | watched from 2 bit times after our stop bit; the end word gives the start (11.06 for a slave answering at 11.0; 5 is reported as 5) |
| No reply | fault after 330 bit times + 50 ms | given up on that tick: 58.59 ms after the stop bit at 38400 baud, the end word less than a bit time later (`test_no_reply_times_out_after_330_bits_and_50_ms`) |
| Idle before a request | 33 bit times after a failed exchange | 33 bit times of mark before every request |
| Slave's own bit rate | not given in what was read | 2 % fast or slow is read; 8 % off is flagged, not accepted. By the sample points the stop-bit check is the tightest, near 3 % for a slow slave (an estimate) |

38400 baud is not in that documentation's range; it is used to keep
simulations short (from memory, EN 13757-2 allows it; unchecked). One exchange
runs at 2400 baud and one at 9600 on the model; the RTL tests run at 38400.

## Faults the firmware reports

Wrong checksum, parity error, a low stop bit, second length byte different,
last character not 16h, a reply cut short, no reply, RX at space before a
request (nothing is sent), RX FIFO overflow. Each sets its own flag
(`test_faulty_reply_is_reported`, `test_line_stuck_at_space_is_reported`;
RTL: `mbus_req_ud2_bad_checksum`).

## Not covered

* Retries (the documentation: three attempts) and the FCB sequence: the host's.
* The slave role; secondary addressing and everything above the link layer.
* Collision detection: two slaves answering at once show as parity, framing
  or checksum faults at best. The converter's own collision signal, if it has
  one, is not read.
* 300 baud was not simulated (one SND_NKE is 0.37 s of bus time, 18 million
  clocks): its divider is exact, and the program counts the same ticks.

## External parts

An M-Bus master level converter: bus supply of about 36 V, the voltage
modulator for mark and space, and the current detector that turns a slave's
current pulses into the RX level. (Bus voltages from memory of chapter 4,
not re-read.) Converters that echo the master's characters on RX are handled:
RX is not read while sending (`test_converter_echo_and_slave_pauses`).

## What the docs did not say

* How the CRC tap gets configured. Neither `asm.md` nor `first-program.md`
  says that CRCCTRL is the host's to write and that `host.load_program` does
  not touch it; found by reading `tools/pe/host.py` and the Modbus test in
  `test/test_post_freeze.py`.
* That the CRC tap is a parity generator. `guide.md` mentions PS/2 parity;
  `isa.md` §4.5 has the equations, from which width 1, polynomial 1 gives a
  running XOR. `mov pins, crc` then sends the parity bit. Worked out on paper,
  confirmed by the first run.
* Whether a `.define` may use an earlier one (`.define IDLE 33 * TB`).
  `asm.md` says operand fields take expressions and is silent on directives.
  It works.
* How fast the cycle model is: about 50 000 clocks per second here, so one bit
  at 2400 baud costs 0.4 s. Nothing warns of it; it shaped the tests.

## Limits of the instruction set

* **Four registers.** Bit counter, checksum, status and byte count use them
  all; the reply-timeout remainder lives in the OSR while a reply is received
  (2 words), and the frame-type bits share the status register.
* **No parity flag**: the CRC tap is spent on parity (the host writes
  CRCCTRL). A protocol needing a CRC and parity on one core would have to
  compute one of them with the ALU.
* **16-bit timeout registers** with 16 ticks per bit hold 330 bit times + 50
  ms up to about 75 kbaud; with 32 ticks per bit they would not at 38400.
* **Per-character time.** Between a character's stop bit and the next start
  bit the program has 8 ticks for its bookkeeping. The dispatch on the reply's
  opening character had to be reordered to fit; one path remains at the limit.
* 13-bit ALU immediates: the end word's marker bit needs an `ldi` and an `or`.

## Evidence

At commit `e9dd310` (the commit after it touches these report pages alone), on
the build host: `test/model/test_blind2_mbus.py`, 21 tests, passed on the
cycle model (with the group's other three files: 90 passed); the RTL module
`test/test_blind2_c.py` through the SPI port: 10 of 10 passed, 3 of them
this protocol's (`mbus_snd_nke`, `mbus_req_ud2`, `mbus_req_ud2_bad_checksum`). No mutants were run against these tests, and no
sigrok decoder was tried.
