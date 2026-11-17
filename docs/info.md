<!---
This file is used to generate the project datasheet.
-->

## How it works

Wirelingo (repository `josusanmartin/wirelingo`; `protoemu` in its module and tool names) is a programmable protocol emulator:
small processor cores built for
bit-banging, which implement serial protocols in firmware instead of fixed
logic. Each core executes one 32-bit instruction per tick and has:

* a fractional clock divider;
* registers R0–R3 with a 16-bit ALU;
* input and output shift registers with auto-push/pull;
* a configurable CRC tap of 1–32 bits fed by the shift registers;
* 8-word FIFOs to the host, which can be joined into one 16-word TX FIFO.

This chip is the **8x4 build with three cores and three SRAM banks**, ISA
v0.3, at a **48 MHz** project clock. It is the release build: a clean
harden of the shipping commit `2c97c15` passed the release check on
2026-11-16, at the levels STA, gate level (functional and with SDF),
precheck and formal equivalence ([records](../evidence/8x4-release-20261116/README.md)). Nothing has been
fabricated. Its
layout passes signoff (DRC, LVS and antenna clean) and, in static timing,
meets 48 MHz at every corner: the worst non-latch setup slack at the slow
corner is +0.4304 ns, a margin that belongs to this placement (a run with a
moved placement missed 48 MHz), hold at least +0.105 ns. 50 MHz is met at the typical
and fast corners and missed at the slow corner by 0.40 ns. The netlist is
formally equivalent to the RTL under the checker's model, and passes the
gate-level release tests, functional and with SDF delays
([physical.md](physical.md#the-3-core-release-candidate-2026-11-15)).
Full-speed USB needs exactly 48 MHz, which closes at every corner. The
in-core 10BASE-T FCS receiver (`eth10_rx_fcs`) and the RMII examples require
50 MHz, which the slow corner does not meet; 10BASE-T's other programs run at
40 MHz (every corner, inferred from the 48 MHz STA, not timed separately) or
50 MHz, not 48. 10BASE-T receive meets 802.3's
±13.5 ns edge jitter at 50 MHz; at 40 MHz it tolerated ±12 ns in a one-off
model sweep. The 2-core 8x4 build is not a live option (a 2-core harden of
the current RTL misses 48 MHz at the slow corner), and the 6x4, 2-core fo6
results are historical.

Programs live in on-chip SRAM: each core has its own bank of 256 instructions.

The instruction set is inspired by the RP2040's PIO, with additions that make
real protocols fit:

* WAIT with a timeout, on levels or on rising/falling/any edges (tracked every
  clock cycle), optionally qualified by a second pin. For example,
  `wait 0 pin DP if pin DM == 0` detects a USB end-of-packet.
* An ALU with flags, 16-bit immediates, and branches on registers, pins, flags
  and FIFO state.
* Per-pin open drain, direct single-pin control on any pin, virtual pins and
  global flags for coordinating cores.
* Table reads from the core's instruction bank, a free-running tick counter,
  16-bit immediate comparisons and flag toggles (v0.3).
* CALL/RET with one link register, a WAIT until masked pins differ from a
  register, and a per-pin bypass of the input synchroniser.
* A line unit on core 0 for NRZ, NRZI and Manchester framing with bit
  stuffing, sampled mid-bit on a half-cycle phase so that full-speed USB
  tolerates the specification's edge jitter. Its codings, stuffing rules
  and frame endings are a fixed menu, built with USB and 10BASE-T in mind;
  the host picks from it with register writes when it loads a program
  (`docs/line-unit-settings.md`).

The firmware verified in simulation covers UART TX/RX, SPI master, I2C master
(with clock stretching), USB devices at low and full speed (48 MHz), including
one that enumerates on its own with no host traffic after the load, a
10BASE-T transmitter (at 40 MHz, with link pulses) and receiver, CAN 2.0A
TX/RX, a JTAG engine, 1-Wire, PS/2, WS2812, an I2C sniffer,
an 8-channel logic analyzer and an I2C target for reverse engineering,
DMX512, LIN, NEC infrared, I2S, Wiegand, DShot600 (also bidirectional), DALI,
Modbus RTU, MIDI, a quadrature encoder counter, HDMI-CEC, ISO 7816-3 T=0,
SMBus with PEC and RC-5 infrared, and, new with v0.3, a 10BASE-T transmitter
that appends the FCS and a receiver that checks it in the engine
(`eth10_tx_fcs`, `eth10_rx_fcs`) and the autonomous USB device with an
interrupt IN endpoint (`usb_enum_ep1`). The level differs by program, and the
firmware table ([verification.md](verification.md#what-runs-on-it)) gives it for each: most run through the SPI port in
RTL simulation, while CAN, JTAG, 1-Wire, PS/2, WS2812 and the I2C sniffer are
checked on the cycle model, which is lockstep-checked against the RTL. An SWD
debug probe exists on the model only, and is parked.
Most of these programs have also run on an FPGA build of the v0.2 two-core
RTL (Kria KV260) against pins-only device models or the other core (the 3-core
v0.3 RTL that ships has one board smoke run, 2026-11-10, made before the CRC
retime): not SWD, the two-core USB
device or the UART-over-USB pairs, and none of the bench firmware (MDIO,
QSFP-style, PMBus), `pps_capture`, `eth10_reply`, the blind-test firmware or
v0.3's three programs.
Four of those programs (UART RX, I2C master, CAN RX
and the autonomous USB device) were changed afterwards, on `fault-fixes`, and
need an FPGA rerun before those results apply to them. None of it has run on
silicon yet.
The release build's netlist is formally proved equivalent to the v0.3
RTL (10754 of 10754 points, 9 of 9 planted netlist bugs caught), as the
historical fo6 netlist is to its v0.2 RTL: functionally, for every input and
state, under the assumptions listed in `docs/equivalence.md`. Timing is
checked separately, by STA.

The full specification is in `docs/isa.md` in the repository.

## How to test

The host talks to the chip over SPI mode 0:

* `ui[7]` = CS_n, `ui[6]` = SCK, `ui[5]` = MOSI, `uo[7]` = MISO.
* SCK up to the project clock: 1 bit per SCK (48 Mbit/s at 48 MHz), or in an
  optional quad mode 4 bits per SCK (192 Mbit/s on the wire at 48 MHz) on
  ui[5:2] / uo[7:4] (docs/isa.md §6.1). The rates were shown at a 50 MHz
  clock in RTL simulation (a quad burst moves 193 Mbit/s of payload) and in
  FPGA fabric (the v0.2 RTL, and the v0.3 RTL in its 2026-11-10 smoke run), where
  the KV260's own fabric SPI master runs on the chip's 50 MHz clock: 199.9
  Mbit/s for 4096-word quad bursts, 193.6 Mbit/s for a 64-word write, and
  183.6 Mbit/s from a separate 45.93 MHz clock (`fpga/kv260/README.md`).
  Through the Tiny Tapeout pads and the demo board they are unmeasured; at
  SCK = clk the host has half a clock period, less pad and board delays, to
  sample MISO. STA at the tile's pins (not silicon) closes at 50 MHz SCK
  only while the delay between the host's pins and the tile's (pads, pin mux
  and board), SCK in plus MISO back, stays within about 6.8 ns, 3.4 ns each
  way if equal, on an earlier 3-core layout (GRT-estimated); at 48 MHz the
  same slack gives about 3.6 ns each way (an estimate). A slower path needs a
  slower SCK, about 21 MHz for 10 ns
  (docs/isa.md §6.1, "Pad timing"). The default demo-board
  driver (`tools/micropython/protoemu.py`) bit-bangs the port from MicroPython
  and is far slower than either figure (an estimate: it has not been
  measured). The optional PIO/DMA transport it points to (`quad_spi.py`,
  docs/board-transport.md) defaults to SCK at half the project clock, at most
  96 Mbit/s on the wire at 48 MHz, and has not run on a board.
  Reads have 8 dummy SCK (one byte) after the address.
* Transaction: `cmd addr[15:0] data…`. The commands are 0x02 write, 0x03 read,
  0x0A write-fixed and 0x0B read-fixed. Data is 32-bit big-endian words.
* Reading address 0x0800 returns the ID: `0x50453303` on the 8x4 chip (3 cores),
  `0x50452203` on a 2-core build, `0x50450002` on the 6x4 v0.2 chip
  (docs/isa.md §6.2).

On the demo board, copy `tools/micropython/protoemu.py`, `protoemu_fw.py` and
`bringup.py` to the RP2350, then:

```
import bringup
pe = bringup.setup()            # select the project, 48 MHz clock, reset, check the ID
bringup.uart_loopback(pe)       # no wiring: core 0 UART TX -> internal pin -> core 1 UART RX
bringup.uart_tx(pe, b"hi\r\n")  # 115200 8N1 on uo[0]
```

SPI master and UART receive helpers use core 0 and the `uio` pins (the driver
writes all of `ui_in`): SCK `uio[2]`, MOSI `uio[3]`, MISO `uio[4]`, CS `uio[5]`
(add a pull-up: CS floats until the first SPI call), UART RX `uio[6]`.

```
rx = bringup.spi_transfer(pe, b"\x9f\0\0\0", mode=3)  # modes 0-3, CS held low by the host
bringup.spi_packed_setup(pe, mode=0)                   # firmware CS: exact 8N-bit frames
rx = bringup.spi_packed_transfer(pe, [b"\x06", b"\x02\0\x10" + data])  # queued, 1-8192 B each
bringup.spi_preloaded_setup(pe)                        # mode 0, 1-32 B preloaded, halts after
rx = bringup.spi_preloaded_transfer(pe, bytes(range(32)))
data, framing_error = bringup.uart_capture(pe, 16)     # 8N1: 1-32 B, or a multiple of 4 above
```

SCK is 1 MHz by default (`div=12`: 4 ticks of 12 clocks per bit). The
packed/preloaded framing and the capture's framing-error rule are those of
`docs/spi-packed-host.md` and `docs/uart-capture-host.md`. These helpers pass
model tests (`test/model/test_micropython_spi_uart.py`); none has run on a
demo board yet.

`protoemu_fw.py` holds assembled programs (UART, UART capture, SPI in modes 0-3,
packed and preloaded SPI, I2C, WS2812, USB, 10BASE-T TX)
ready for `pe.load(**PROGRAM)`, the autonomous USB device for
`bringup.usb_enum(pe, "low")` or `"full"`, and the UART-to-USB pairs for
`bringup.usb_uart(pe, "overlap4")`, `"envelope3"` or `"byte"` (UART in on
`uio[6]`, reports read by a PC; wiring below). Assemble your own with `tools/pe/asm.py`.
Clock per demo: 48 MHz for UART/I2C/SPI/USB, 40 MHz for 10BASE-T
(`bringup.setup(40_000_000)`, then `pe.eth10_send(core, frame)`).
The optional [PIO/DMA transport](board-transport.md) keeps the same driver
interface. It requires explicit state-machine/GPIO ownership and a compatible
PIO GPIO window; its board throughput and sampling margin are unmeasured.

## External hardware

None for the loopback and UART demos. For the others (3.3 V I/O; values are
derived from the specifications, not yet validated on silicon):

* **USB low-speed device:** D+ on `uio[0]`, D- on `uio[1]`, each through 27 Ω
  to the connector; 1.5 kΩ from D- to 3.3 V (marks a low-speed device);
  48 MHz project clock. Copy the generated `usb_device.py`/`usb_bits.py`,
  `protoemu.py`, `protoemu_fw.py` and `bringup.py` to the RP2350; call
  `sw = bringup.usb_setup(pe)` and repeatedly call `sw.service()`. This example
  advertises an endpoint-zero vendor interface, with no HID/report endpoint or
  string descriptors. It is digitally tested; board enumeration remains a
  separate hardware check. Each received DATA packet arrives as a record:
  payload words, then a trailer with the bit count in [31:16], the reversed
  PID in [15:8], [7] = 1, SETUP association in [1] and CRC/PID good in [0]
  (`firmware/usb_ls_rx.pasm`).
* **Autonomous USB device (low or full speed):** 48 MHz project clock, 27 Ω in
  series with each line. Low speed: D+ on `uio[0]`, D- on `uio[1]`, 1.5 kΩ from
  D- to 3.3 V. Full speed: D- on `uio[0]`, D+ on `uio[1]`, 1.5 kΩ from D+ to
  3.3 V. Call `bringup.usb_enum(pe, speed)`, then connect the cable; the chip
  answers the PC's enumeration by itself (vendor ID 0x1209, product 0x5634,
  one configuration, no data endpoint), and `bringup.usb_enum_state(pe)` reads
  the address and Configured state afterwards. The firmware it loads today
  has 254 words; its rejected-configuration fix is tested on the cycle model
  at both speeds and both core counts. The prior 253-word bus-reset fix has
  model and RTL coverage. The 246-word firmware
  before it was also tested in timing-annotated gate-level simulation, and on
  the KV260 FPGA build of the v0.2 RTL against a host model's waveform replayed on
  its pins (no PHY); on that FPGA build, wired to the board's own USB port,
  Linux enumerated and configured it at low and full speed (2026-10-30).
  Those results are for the earlier firmware. The current one ran at gate
  level on the 3-core release netlist in the release run (2026-11-16),
  functional and with SDF at 20.834 ns at each corner; it needs an FPGA
  rerun before the FPGA results apply to it. Signalling through
  the chip's pads is unmeasured.
* **10BASE-T TX:** TD+ on `uo[0]`, TD- on `uo[1]`, into an RJ45 jack with 1:1
  magnetics. 802.3 asks for 2.2–2.8 V peak differential into 100 Ω. The two
  nominal pins swing ±3.3 V differentially. The proposed 15–20 Ω series
  resistors per leg are an unmeasured starting point: actual pad resistance,
  magnetics and waveform need characterization. The documented TX mode uses
  a 40 MHz project clock; no electrical compliance result is established.
* **10BASE-T RX:** the digital test drives a binary comparator output on `ui[0]`
  (P16): high for positive receive differential voltage, low for negative,
  idle low. The input must be 0..3.3 V with no negative excursion, and have
  enough edge fidelity for the ±13.5 ns digital jitter test. An implementation
  needs receive magnetics and a terminated differential comparator stage;
  the comparator threshold, idle squelch, hysteresis, propagation delay and
  supply protection have not been measured. The
  [receive bench circuit](eth10-receiver.md) now specifies magnetics, component
  values, package pins and a finite FCS-checked capture service. Its schematic
  is proposed and unbuilt; the passing receive tests use a binary digital input.
  External RX tests use 50 MHz and the original TX mode uses 40 MHz. A digital
  internal TX→RX loopback now passes at 50 MHz with TX divider 1.25 and RX
  period 5. Its TX half cells are 40/60 ns; that mode has no established
  electrical compliance or simultaneous board result. The release clock is
  48 MHz; 50 MHz closes STA at the typical and fast corners, not the slow
  one.
* **UART over USB to a PC (overlap4, envelope3 and the one-byte mailbox):**
  48 MHz project clock. USB as for the low-speed device above: D+ on `uio[0]`,
  D- on `uio[1]`, 27 Ω in series with each, 1.5 kΩ from D- to 3.3 V. The UART
  sender's TX goes to `uio[6]` (3.3 V, 115200 8N1; a 10 kΩ pull-up to 3.3 V
  keeps it idle high when the sender is unplugged) and its flow-control input
  to READY on `uo[0]`, active high. The sender may start one frame per fresh
  READY rise, only while READY is high, and must finish each frame it starts;
  a USB-UART adapter's active-low, byte-granular CTS is not this contract, so
  the sender is typically a small microcontroller. ERROR on `uo[1]` (overlap4,
  envelope3) goes high, sticky, after a bad STOP bit. On the RP2350 call
  `bringup.usb_uart(pe, "overlap4")` (or `"envelope3"`, `"byte"`): it loads both
  cores and starts them, and the chip needs no host-port traffic afterwards.
  On the PC, `PYTHONPATH=tools python3 -m pe.usb_uart_reports overlap4` (or
  `envelope3`, `byte`) polls the vendor request and prints the UART bytes; it
  needs pyusb, the decoders do not. The pairs' own default RX is `ui[0]`, which
  the board driver holds low, so the board images move RX to `uio[6]`; that
  changes only the receiving core's words and the pin owners. Tested on the
  cycle model only (`test/model/test_micropython_usb_uart.py`: the board code
  loads the pair, a pins-only sender drives `uio[6]`, the USB host model
  enumerates and the PC reader reads the reports). It has not run on a demo
  board or a PC; the RTL tests ran the default `ui[0]` images.
* **I2C:** SDA `uio[0]`, SCL `uio[1]`, open drain (set `OD_MASK`), 4.7 kΩ
  pull-ups to 3.3 V.
* **CAN:** a 3.3 V transceiver (for example SN65HVD230); TXD from an output
  pin, RXD to an input pin.
* **SWD / JTAG:** direct to the target's debug header at 3.3 V.
