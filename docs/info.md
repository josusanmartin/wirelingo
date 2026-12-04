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
v0.3, hardened on the official Tiny Tapeout **`ttihp27a`** shuttle flow
(`LibreLane 3.1.0.dev4`, IHP Open PDK `89d42ee6`, `tt-support-tools` `21568ef7`).
Its layout passes signoff (`0` routing/KLayout DRC, `0` LVS, `0` antenna) and
all **10/10** official Tiny Tapeout precheck rules, and static timing meets
**50.0 MHz** at all three corners (`+0.0687 ns` worst non-latch slow setup,
`+0.9007 ns` at 48 MHz, and `+0.0757 ns` fast hold even under a 2.5× tightened
`0.25 ns` hold-uncertainty audit). Nothing has been fabricated. Full-speed USB
requires an exact 48 MHz clock; line-unit 10BASE-T uses 40 or 50 MHz, so with
the line unit USB and 10BASE-T still use different clocks. Firmware-only
programs (`eth10_48_*`) run 10BASE-T at 48 MHz beside full-speed USB on the
cycle model, RTL, and `ttihp27a` functional gate-level netlist (`test_eth10_48`),
with less jitter margin than 802.3 asks for ([eth10-48.md](eth10-48.md)).
Details: [release.md](release.md). Print-grade documentation:
`manual/wirelingo-manual.pdf` (10-page monograph), `manual/wirelingo-wall-poster-A3.pdf`,
and `manual/wirelingo-reference-card.pdf`.

Programs live in on-chip SRAM: each core has its own bank of 256 instructions.
In the pin table, P*n* is logical pin *n*, the number firmware uses: P0-P7
are `uio[0..7]`, P8-P14 are `uo[0..6]`, P16-P20 are `ui[0..4]`.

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
checked on the cycle model, which is lockstep-checked against the RTL. The
22-word SWD debug probe (`firmware/swd_probe.pasm`) is verified on model, 50 MHz
RTL, functional GL, and `ttihp27a-rel1` slow-corner SDF ([swd-probe/README.md](swd-probe/README.md)).
Most of these programs have also run on an FPGA build of the v0.2 two-core
RTL (Kria KV260) against pins-only device models or the other core (the 3-core
v0.3 RTL that ships has board smoke tests only: bring-up, CRC32 on all three
cores, the quad host port and demos between cores, 2026-11-17, at 50 and
48 MHz): not SWD, the two-core USB
device or the UART-over-USB pairs, and none of the bench firmware (MDIO,
QSFP-style, PMBus), `pps_capture`, `eth10_reply`, the blind-test firmware or
v0.3's three programs.
Four of those programs (UART RX, I2C master, CAN RX
and the autonomous USB device) were changed afterwards, on 2026-11-03, and
three more (the packed and the two declared-length UART receivers) on
2026-11-26; they
need an FPGA rerun before those results apply to them. None of it has run on
silicon yet.
The `ttihp27a` release build's routed netlist (`38deb232…`) is formally proved
equivalent to the v0.3 RTL (`10,754` of `10,754` points proven, `0` unproven,
`59` cell types with `50` combinational models matched to Liberty, `9` of `9`
planted netlist bugs caught), as the historical fo6 netlist is to its v0.2 RTL:
functionally, for every input and state, under the assumptions listed in
`docs/equivalence.md`. Timing is checked separately by STA and slow-corner SDF
simulation (including the fresh-context AI agent `BMC-8` transponder `12/12 + 8/8`
and the `100 Mbit/s → 1.000 Gbit/s` frozen-silicon speed suite `14/14`).

The full specification is in `docs/isa.md` in the repository.

## How to test

The host talks to the chip over SPI mode 0:

* `ui[7]` = CS_n, `ui[6]` = SCK, `ui[5]` = MOSI, `uo[7]` = MISO.
* By design SCK runs up to the project clock: 1 bit per SCK, or in an
  optional quad mode 4 bits per SCK on ui[5:2] / uo[7:4] (docs/isa.md §6.1).
  Through the pads, plan on SCK at half the project clock or less for reads
  (24 MHz at 48 MHz): see "Host port speed" below. The project clock must be
  running, at or above the SCK rate, for the port to answer.
  Reads have 8 dummy SCK (one byte) after the address.
* Transaction: `cmd addr[15:0] data…`. The commands are 0x02 write, 0x03 read,
  0x0A write-fixed and 0x0B read-fixed. Data is 32-bit big-endian words.
* Reading address 0x0800 returns the ID: `0x50453303` on the 8x4 chip (3 cores),
  `0x50452203` on a 2-core build, `0x50450002` on the 6x4 v0.2 chip
  (docs/isa.md §6.2).

None of the steps below has run on a demo board yet. On the demo board, copy
`tools/micropython/protoemu.py`, `protoemu_fw.py` and `bringup.py` to the
RP2350, then:

```
import bringup
pe = bringup.setup()            # select the project, 48 MHz clock, reset, check the ID
bringup.uart_loopback(pe)       # no wiring: core 0 UART TX -> internal pin -> core 1 UART RX
bringup.uart_tx(pe, b"hi\r\n")  # 115200 8N1 on uo[0]
bringup.three_cores(pe)         # no wiring, 3-core chip: UART core 0 -> core 1, SPI looped back on core 2
```

`three_cores` and `usb_enum(pe, speed, ep1=True)` (the autonomous USB device
with an interrupt IN endpoint 1) need a second file on the board,
`protoemu_fw3.py`, which holds the images for the 3-core v0.3 chip.

In the mode `setup()` selects, the RP2350 drives all eight `ui` pins, so a
device wired to `ui[4:0]` fights an output. Call
`bringup.release_inputs(pe)` (or with a mask, bit i = `ui[i]`) before
starting a program that reads one of them; `bringup.drive_inputs(pe)` undoes
it. `eth10_receive()` and `usb_enum(..., ep1=True)` call it themselves.

`bringup.setup(soft_spi=500_000)` sends the host-port traffic with
MicroPython's `machine.SoftSPI` instead of the driver's Python loop. It is
opt-in: the Python loop stays the default, and if the ID does not read back
through SoftSPI the Python loop is selected again and an error raised. It
has not been tested on a board, only against a stand-in for the SDK's pins
(`test/model/test_board_inputs.py`); `three_cores` and `ep1=True` are tested
on the cycle model only (`test/model/test_board_three_cores.py`).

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
`bringup.usb_enum(pe, "low")` or `"full"` (with `ep1=True`, the one with the
interrupt endpoint, from `protoemu_fw3.py`), and the UART-to-USB pairs for
`bringup.usb_uart(pe, "overlap4")`, `"envelope3"` or `"byte"` (UART in on
`uio[6]`, reports read by a PC; wiring below). Assemble your own with `tools/pe/asm.py`.
Clock per demo: 48 MHz for UART/I2C/SPI/USB, 40 MHz for 10BASE-T
(`bringup.setup(40_000_000)`, then `pe.eth10_send(core, frame)`).
The optional [PIO/DMA transport](board-transport.md) keeps the same driver
interface. It requires explicit state-machine/GPIO ownership and a compatible
PIO GPIO window; its board throughput and sampling margin are unmeasured.

### Host port speed

Nothing has measured the host port through the Tiny Tapeout pads or from the
demo board.

* **In simulation and in FPGA fabric** the port runs at SCK = clk: 48 Mbit/s
  at 48 MHz, or 192 Mbit/s on the wire in quad mode. The rates were shown at
  a 50 MHz clock in RTL simulation (a quad burst moves 193 Mbit/s of
  payload) and in FPGA fabric (the v0.2 RTL, and the v0.3 RTL in its
  smoke runs of 2026-11-17), where the KV260's own fabric SPI master runs on the
  chip's 50 MHz clock: 199.9 Mbit/s for 4096-word quad bursts, 193.6 Mbit/s
  for a 64-word write, and 183.6 Mbit/s from a separate 45.93 MHz clock
  (`fpga/kv260/README.md`).
* **Through the pads, reads are bounded by the round trip.** The host samples
  MISO half an SCK period after the chip launches it, less the delay of SCK
  going in and the data coming back. Sign-off assumes a 4 ns round trip
  outside the tile (2 ns each way: a short board trace, with no pad or pin
  mux in it). Tiny Tapeout's estimate for this process, as the competition's
  FAQ quotes it, is about 10 ns through the pads and mux: an estimate with no
  silicon behind it. By the formula in docs/isa.md §6.1 ("Pad timing") a
  10 ns round trip bounds read data at about 38 MHz SCK, so reads at
  SCK = clk = 48 MHz are not expected to work through the pads. Reads at
  SCK = clk/2 have margin: at 24 MHz the SCK low time leaves 17.6 ns for the
  round trip. These are STA figures at the tile's pins, not silicon.
* **Writes are unaffected:** SCK and the data travel the same way, so the
  round trip does not limit them.
* The default demo-board driver (`tools/micropython/protoemu.py`) bit-bangs
  the port from MicroPython and is far slower than any of these figures (an
  estimate: it has not been measured). The optional PIO/DMA transport
  (`quad_spi.py`, docs/board-transport.md) defaults to SCK at an eighth of
  the project clock (6 MHz at 48 MHz, 24 Mbit/s on the wire), because the
  board's pad and mux delays are unmeasured; it takes up to half the project
  clock on request (`sck_hz=`: at most 96 Mbit/s on the wire at 48 MHz). It
  has not run on a board.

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
  internal TX→RX loopback passes at 50 MHz with TX divider 1.25 and RX
  period 5. Its TX half cells are 40/60 ns; that mode has no established
  electrical compliance or simultaneous board result. On the `ttihp27a` release
  build, 50.0 MHz closes STA across all three corners (slow, typical, and fast).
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
* **JTAG / SWD:** direct to the target's debug header at 3.3 V (SWD verified on model, 50 MHz RTL, functional GL, and slow-corner SDF in [swd-probe/README.md](swd-probe/README.md); not yet run on FPGA/hardware).

**The other demonstrated protocols**, protocol by protocol: what goes between
the pins and the wire. Every row is from the specification, not validated:
it comes from the protocol's specification or the part's usual application
circuit, and none of these parts has been connected to the design. The pins
are 3.3 V I/O, and nothing here establishes that they tolerate 5 V, so a 5 V
bus needs a level shifter. Pins are assembler defines; each program's header
in `firmware/` names the ones it uses.

| Protocol (firmware) | Between the pins and the wire (from the specification, not validated) |
|---|---|
| DMX512 (`dmx512_tx`) | An RS-485 driver (TX to its DI, driver enabled); 120 Ω termination at the far end of the line |
| Modbus RTU (`modbus_rtu`) | An RS-485 transceiver: TX to DI, DE to its driver enable, RX from RO; termination and bias resistors on the bus |
| LIN (`lin_commander`, `lin_responder`) | A LIN transceiver on the 12 V bus (TXD, RXD); the commander node adds the 1 kΩ pull-up with its series diode |
| NEC and RC-5 infrared (`nec_*`, `rc5_*`) | Transmit: an infrared LED with a transistor driver and a series resistor. Receive: a demodulating receiver module at 3.3 V, 38 kHz for NEC and 36 kHz for RC-5 |
| I2S (`i2s_tx`) | None to a 3.3 V DAC that needs only BCLK, WS and SD; the program makes no master clock |
| Wiegand (`wiegand_tx`, `wiegand_rx`) | Open-drain D0 and D1 with pull-ups; readers and panels are commonly 5 V, so a level shifter |
| DShot600 (`dshot600`, `dshot_bidir`) | Direct to the ESC's signal input; the bidirectional form uses one `uio` pin with a pull-up |
| DALI (`dali_ctrl`) | A DALI bus interface (the bus idles near 16 V and is shorted to signal; interfaces are usually opto-isolated) and a DALI bus power supply |
| MIDI (`midi_rx`, `midi_tx`) | In: an opto-isolator, as the MIDI specification requires. Out: the current-loop resistors to a 5-pin DIN socket |
| Quadrature encoder (`quad_enc`) | None for a 3.3 V encoder; pull-ups for open-collector outputs; a level shifter for a 5 V encoder |
| HDMI-CEC (`cec`) | One open-drain `uio` pin on the CEC line, with the bus's pull-up to 3.3 V (27 kΩ in the specification) |
| ISO 7816-3 (`iso7816`, `iso7816_clk`) | A card socket: I/O on an open-drain `uio` pin with a pull-up, CLK, RST and a 3 V card supply (class B); a 5 V card needs level shifting |
| SMBus, PMBus, the QSFP-style map (`smbus_host`, `i2c_device`) | Pull-ups to 3.3 V on SDA and SCL, open drain |
| WS2812 (`ws2812`) | A level shifter to the data input of LEDs powered at 5 V |
| PS/2 (`ps2_device`) | Open-drain CLK and DAT with pull-ups; the bus is 5 V, so a level shifter |
| 1-Wire (`onewire`) | A pull-up on DQ (open drain), 4.7 kΩ typical |
| MDIO (`mdio_master`, `mdio_phy`) | A pull-up on MDIO; MDC is driven directly |
| RMII (`rmii_*`, a study) | An external 10/100 PHY with an RMII interface and its 50 MHz reference clock |
| HD44780 (`hd44780_4bit`) | A 3.3 V LCD module, directly; a 5 V module needs level shifting on the lines the LCD drives |
| ATA PIO subset (`ata_pio`) | A 40-pin ATA connector; a device may drive 5 V TTL levels, so level shifting on the lines it drives |
| UART, SPI, pulse timestamps (`uart_*`, `spi_master*`, `pps_capture`) | None at 3.3 V; RS-232 levels need a transceiver |
