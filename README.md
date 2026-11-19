# Wirelingo: a programmable protocol emulator ASIC

Wirelingo is an entry for the [Jane Street protocol emulator ASIC competition](https://blog.janestreet.com/protocol-emulator-asic-competition/):
a chip with **three small cores built for bit-banging**, on IHP SG13CMOS5L
through Tiny Tapeout (8x4 tiles). Each core has its own 256-instruction SRAM
bank, FIFOs to the host, a fractional clock divider, registers with an ALU and
a CRC tap. Beside core 0 sits a configurable line coder, the line unit. A host,
such as the Tiny Tapeout demo board's RP2350, loads firmware over SPI (1-bit
or quad) and exchanges data through the FIFOs. It has not been fabricated.
Every result below names its evidence level: model, RTL simulation, formal,
gate level, or RTL in FPGA fabric. FPGA is not silicon.

![Wirelingo's architecture: a host assembles firmware and loads it over SPI into three cores, each with its own 256-word instruction SRAM and FIFOs; core 0 also runs the line unit; pin routing connects the cores to the digital pads](docs/figures/architecture-8x4.svg)

## Protocols are programs

No protocol is fixed in the silicon. UART, SPI, I2C, CAN, USB, 10BASE-T and
the rest are files in [`firmware/`](firmware/), assembled on a PC
([docs/asm.md](docs/asm.md)) and loaded over SPI. A fixed-function chip has
the protocols it was built with. A PIO-style block leaves much of a protocol
to a CPU (in Raspberry Pi's pico-examples, I2C's START and STOP; in the
third-party Pico-PIO-USB library, USB's CRCs and handshake timing). Here a core has 256 instructions, WAITs that time
out and catch edges at full clock resolution, an ALU and a CRC tap of up to 32
bits, so a whole protocol, handshakes included, runs in the engine
([docs/pio-comparison.md](docs/pio-comparison.md), with where PIO is better).
The line unit is a fixed menu that software picks from: NRZ, NRZI or
Manchester, bit stuffing, frame ends, clock recovery
([docs/line-unit-settings.md](docs/line-unit-settings.md)).

**Tested after the freeze.** With the earlier v0.2 chip's Verilog frozen (tag
`rc-01ce16d-t48ba`), three rounds of protocols it was not designed for were
written in firmware only, with no RTL change: DMX512, LIN, NEC and RC-5
infrared, I2S, Wiegand, DShot600 (also bidirectional), DALI, Modbus RTU, MIDI,
a quadrature encoder, HDMI-CEC, ISO 7816-3 T=0 and SMBus with PEC: 21
programs, checked by sigrok's decoders where one exists. Their 16 tests pass in
RTL simulation and on that chip's signed-off gate-level netlist, all three
rounds ran on the v0.2 RTL in FPGA fabric, and CI still runs the 16 tests on
today's 3-core RTL
([docs/post-freeze-protocols.md](docs/post-freeze-protocols.md)). A fresh agent
later added HD44780 and an ATA PIO subset the same way
([docs/blind-test.md](docs/blind-test.md)).

## Two demonstrations

**Reprogram one core while the others run.** In gate-level simulation of the
release netlist at 48 MHz, the host rewrites core 2 from a UART receiver to a
77-word SENT receiver and back. Core 0 keeps sending UART and core 1 finishes
I2C reads during both writes. Pin captures, a viewer and the RTL reproduction:
[docs/live-reload.md](docs/live-reload.md).

**Capture an I2C device, then stand in for it.** Core 0 records the traffic
of an EEPROM. The host turns the capture into a program for core 1, which
then answers for the EEPROM at 400 kHz with SPI idle (RTL and gate-level
simulation). An inspector follows each returned byte back to its SRAM word
and to the capture: [docs/i2c-autonomous.md](docs/i2c-autonomous.md).

## What runs on it

The levels each row reached. "Gate level" is the 3-core release netlist
unless it says fo6 (the earlier 6x4 chip). FPGA runs used the v0.2 two-core
RTL. † marks a run of an earlier version of that firmware. **Any** means the bit
rate is a divider setting, so the program can run at the 48 MHz release clock;
most of the RTL results were simulated at 50 MHz, `test/test.py`'s default.

| Protocol | Firmware | Clock | Evidence |
|---|---|---|---|
| UART 8N1 | `uart_tx`, `uart_rx` | any | model, RTL, gate level, FPGA† |
| SPI master, modes 0-3, 4 clocks per SCK | `spi_master*` | any | model; RTL and gate level (mode 0); FPGA (all modes) |
| I2C master, target, sniffer | `i2c_master`, `i2c_device`, `i2c_sniff` | any | model; RTL (master, target); gate level (master†, target); FPGA (all three; master†) |
| Logic analyzer, then a clone of the captured I2C device | `la_capture` + `i2c_device` | any | model, RTL, gate level, FPGA |
| USB low speed device on two cores, no line unit | `usb_ls_rx` + `usb_ls_tx` | 48 MHz exactly | model, RTL, gate level |
| USB low and full speed device, one core and the line unit | `usb_ls_dev`, `usb_fs_dev` | 48 MHz exactly | model, RTL, gate level (full speed also with SDF), FPGA† (full speed also against Linux) |
| USB device that enumerates with no host software | `usb_enum`, `usb_enum_ep1` | 48 MHz exactly | model; RTL (both speeds); gate level (`usb_enum` both speeds, also with SDF; `usb_enum_ep1`† full speed only); FPGA† (`usb_enum`, also against Linux) |
| 10BASE-T transmit and receive; FCS in the engine | `eth10_tx`, `eth10_rx`, `eth10_*_fcs` | 40 or 50 MHz (`eth10_rx_fcs`: 50) | model, RTL, gate level; FPGA (not the FCS pair) |
| 10BASE-T with carrier sense: ARP, ping and UDP echo | `eth10_tx_cs` + `eth10_rx` | 40 or 50 MHz | model, RTL, gate level (fo6), FPGA against Linux, one frame at a time |
| 10BASE-T match, and match and reply with no host | `eth10_match`, `eth10_reply` | 40 or 50 MHz | model; RTL (`eth10_reply`); FPGA (`eth10_match`) |
| RMII, 100 Mbit/s through an external PHY (a study) | `rmii_*` | 50 MHz | model, RTL |
| CAN 2.0A, JTAG, 1-Wire, PS/2, WS2812 | `can_*`, `jtag`, `onewire`, `ps2_device`, `ws2812` | any | model, FPGA (all five; `can_rx`†) |
| The 14 post-freeze protocols above | 21 programs | any | model, RTL, gate level (fo6, with SDF), FPGA |
| MDIO, a QSFP-style module map, PMBus; pulse timestamps | `mdio_*`, `smbus_host`, `pps_capture` | any | model, RTL |
| UART to a PC over USB | `usb_uart_*` | 48 MHz exactly | model; RTL and gate level (fo6) for three of four |

STA closes 48 MHz at every corner (40 MHz by inference, not timed), 50 MHz at
the typical and fast corners only. Full table:
[docs/status.md](docs/status.md#what-runs-on-it-and-how-far-each-is-proven);
each program's limits: [docs/verification.md](docs/verification.md#what-runs-on-it).

**Controller firmware.** The I2C master's presets, at 87.43 and 355.56 kHz,
meet UM10204's Standard- and Fast-mode minima at 48 MHz. After a stretched
clock they still beat each minimum by more than the rise time the mode
allows (model and RTL simulation;
[presets](docs/guide.md#i2c-controller-presets-at-48-mhz)). The release's
100 kHz image fell short of Standard-mode; the fix is firmware only
([docs/release.md](docs/release.md#firmware-changes-after-the-release)).
`usb_enum_ep1` resends an unacknowledged report unchanged until the host ACKs
it ([docs/usb-enumeration.md](docs/usb-enumeration.md#interrupt-in-retry-behavior)).

## How the design is described

The chip is described in **Hardcaml** ([`ocaml/rtl/`](ocaml/rtl/)), a port
of the hand-written Verilog in [`src/`](src/), proven equivalent to it: the
generated Verilog and `src/` are `EQUIVALENT` on 10763 of 10763 compared
points, and the check caught 10 of 10 planted bugs (formal; rerun on
2026-11-17 at the shipping commit). The chip is hardened from `src/`, the
hand-written Verilog the design began in (2026-09-30) and the port was made
from (2026-11-02), which carries the release receipts. The Hardcaml Verilog
synthesizes to a different netlist (395 more cells, +1.3 %), so building from
it would be a new chip ([docs/hardcaml-port.md](docs/hardcaml-port.md)).

[docs/isa.md](docs/isa.md) is the normative spec. A Python cycle model and the
RTL run random programs side by side, compared every cycle. Formal proofs
cover the FIFOs, host port, core invariants and line unit, and the release
netlist is proven equivalent to the RTL. To check the tests,
`test/mutants.py` now defines 371 mutants (25 of them judged by 3-core tests:
the 22 3-core lockstep entries and the 3 top-level entries; the others by
model, flow or 2-core RTL tests); CI killed all 367 it defined at the shipping
commit ([docs/verification.md](docs/verification.md)).

## Release status

The release build is three cores, ISA v0.3, at a 48 MHz project clock. A
clean harden of the shipping commit `2c97c15` passed the release check on
2026-11-16: signoff, STA at every corner, gate level with and without SDF
delays, Tiny Tapeout's precheck, and netlist equivalence. The repository's
GDS workflow rebuilds it on GitHub and checks the result against the release hashes
(netlist `453d0af7…`, GDS with its dates zeroed `357ea15b…`). None of this
is silicon: nothing through the real pads has been measured
([docs/release.md](docs/release.md), [records](evidence/8x4-release-20261116/README.md)).

![The 8x4 layout](docs/8x4-layout.png)

*The 3-core release layout, from the `gds_render` image of GitHub's GDS build
on `main` (run 44034950929), scaled down to 1600 pixels wide. The three SRAM
banks are along the bottom edge ([docs/release.md](docs/release.md)).*

## Built with AI agents

One person with no prior chip-design experience directed AI agents (Claude in
Claude Code, and Codex models) that wrote the spec, RTL, firmware, tests and
these pages. Claims are checked against evidence an agent can't talk its way
past. Which model did what, and the commit counts:
[docs/methodology.md](docs/methodology.md).

## Read more

[docs/summary.md](docs/summary.md) (two pages) ·
[docs/guide.md](docs/guide.md) (each claim, its evidence and the command that
reproduces it; the repository's layout) ·
[docs/explain-wirelingo.md](docs/explain-wirelingo.md) (for readers new to
hardware) · [docs/status.md](docs/status.md) (what is proven, what is open) ·
[docs/release-evidence.md](docs/release-evidence.md) (the receipts) ·
[docs/info.md](docs/info.md) (datasheet; testing on the demo board).

To try it: `pip install -r test/requirements.txt`, then
`PYTHONPATH=tools python -m pytest test/model/test_line.py test/model/test_usb_fs.py`
(firmware on the model) and, with Icarus Verilog, `cd test && make` (RTL
simulation through the SPI port); more in
[docs/verification.md](docs/verification.md#verification-in-one-paragraph).

The SRAM power and PDN plumbing comes from PRISM
([kdp1965/ihp-um-janestreet-prism](https://github.com/kdp1965/ihp-um-janestreet-prism),
Apache-2.0), as each file taken from it says. Code identifiers such as
`tt_um_josusanmartin_protoemu` keep the project's earlier name, protoemu.
