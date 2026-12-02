# Wirelingo: a programmable protocol emulator ASIC

Wirelingo is an entry for the [Jane Street protocol emulator ASIC competition](https://blog.janestreet.com/protocol-emulator-asic-competition/):
a chip with **three small processor cores built for bit-banging**, on IHP SG13CMOS5L through Tiny
Tapeout (8x4 tiles, 48 MHz). No protocol is fixed in the silicon. UART, SPI, I2C, CAN, USB and
10BASE-T are programs in [`firmware/`](firmware/), assembled on a PC ([docs/asm.md](docs/asm.md))
and loaded over SPI into each core's 256-instruction SRAM ([docs/isa.md](docs/isa.md) is the spec).

**Can it run protocols it was not designed for?** With the RTL frozen each time, protocols were
written in firmware alone: 14 on the earlier 2-core chip, and then **all 19 of a published candidate
list**: two drawn by a rule, SENT after the 3-core release, and the 16 that remained, attempted on
the release chip by fresh agents with no choice left in the matter. Of the 19, 11 fit in the role
stated and 8 are working subsets with their limits stated (ATA PIO needs 16 bidirectional pads; the
chip has 8). None was dropped. Evidence: model, RTL simulation and functional gate level on the
release netlist ([below](#tested-after-the-freeze)).

It has not been fabricated. Every result names its evidence level: model, RTL simulation, formal,
gate level, or RTL in FPGA fabric. FPGA is not silicon.

<a id="two-demonstrations"></a>

## Reprogram the frozen chip

**Reprogram one core while the others run.** In gate-level simulation of the release netlist at
48 MHz, the host rewrites core 2 from a UART receiver to the SENT receiver and back. Core 0 keeps
sending UART and core 1 finishes I2C reads during both writes: three protocols at once.

![UART and I2C pin activity during both writes to core 2](docs/figures/live-reload.svg)

**Capture an I2C device, then stand in for it.** Core 0 records an EEPROM's traffic. The host turns
the capture into a program for core 1, which then answers for the EEPROM at 400 kHz with SPI idle
(RTL and gate-level simulation; [docs/i2c-autonomous.md](docs/i2c-autonomous.md)). I2C runs as
controller, target and sniffer; USB is a device only.

**Teach a pulse-coded sensor by example.** Choose a seed to train two different sensors. Wirelingo records the request and reply, then runs the learned timing program with the host idle. Try a pulse just outside the acceptance window and watch the output stay low. [Run the experiment](docs/pulse-teach.md) · [Inspect the waveforms](docs/pulse-teach/index.html).

![Wirelingo's architecture: a host assembles firmware and loads it over SPI into three cores, each with its own 256-word instruction SRAM and FIFOs; core 0 also runs the line unit; pin routing connects the cores to the digital pads](docs/figures/architecture-8x4.svg)

## What is new here

* **WAITs that cannot hang or miss an edge.** Any WAIT can time out, edges are tracked every clock,
  and a second pin can qualify one: `wait fall SDA if pin SCL == 1` is an I2C START detector.
* **A line unit that software configures:** NRZ, NRZI or Manchester, bit stuffing, end of packet and
  receive clock recovery, so one core runs full-speed USB or 10BASE-T receive ([settings](docs/line-unit-settings.md)).
* **A timing checker for firmware.** Deadlines written beside the code (USB's ACK, 8 to 26 clocks
  after the host's packet) are checked over every path of the program ([docs/timing-check.md](docs/timing-check.md)).
* **A verifier whose failures are published.** A separate agent reruns and attacks each item sent
  to it: 52 PASS and 31 FAIL reports ([evidence/verifier](evidence/verifier/README.md)).
* **A release identity.** GitHub's build must reproduce the release netlist and GDS hashes, or the
  workflow fails ([docs/release.md](docs/release.md#github-rebuilds-the-gds-to-the-same-hash)).

| | RP2040 PIO engine | Wirelingo |
|---|---|---|
| Program space | 32 instructions shared by 4 state machines | 256 per core, private |
| WAIT | one pin or IRQ level, no timeout | level or edge, second-pin qualifier, timeout |
| Arithmetic | X and Y counters, 5-bit immediates | four 16-bit registers, ALU, 16-bit immediates, CALL/RET |
| Protocol help | shift registers | CRC tap of 1 to 32 bits; line unit on core 0 |
| Where PIO is better | 133 MHz, 16-bit instructions, on-chip bus and DMA | 48 MHz, 32-bit instructions, external SPI host |

Wirelingo is not faster than PIO and its programs are not smaller. What changes is how much of a
protocol runs in the engine, handshakes included ([docs/pio-comparison.md](docs/pio-comparison.md), on the cycle model).

## Tested after the freeze

* **14 protocols on the earlier 2-core chip (v0.2):** DMX512, LIN, NEC and RC-5 infrared, I2S,
  Wiegand, DShot600 (also bidirectional), DALI, Modbus RTU, MIDI, a quadrature encoder, HDMI-CEC,
  ISO 7816-3 T=0 and SMBus with PEC: 21 programs, checked by sigrok's decoders where one exists.
  Their 16 tests pass in RTL simulation and on that chip's gate-level netlist (also with SDF delays),
  all three rounds ran on that RTL in FPGA fabric, and on today's 3-core chip the 16 pass in RTL
  simulation (GitHub's CI) and on the release netlist at gate level, also with typical-corner SDF
  delays ([receipts](evidence/8x4-release-20261116/post-freeze-gl-20261126/README.md)). The rounds
  recorded 25 limits of the instruction set; v0.3 answers the ones that fit its area and
  verification budget (a third core, a tick counter, a table read, `jmp !t`, a 16-bit compare) and
  the rest stand ([docs/post-freeze-protocols.md](docs/post-freeze-protocols.md#what-v03-did-about-the-limits)).
* **Two protocols drawn by a rule, given to a fresh agent:** HD44780 fits. ATA PIO does not fit as
  specified (16 bidirectional lines; the chip has 8), and an 8-bit subset does. Model, RTL
  simulation and gate level on the release netlist ([docs/blind-test.md](docs/blind-test.md)).
* **The 16 that remained on that list, every one attempted** (2026-11-26, the list public since
  2026-11-17): 9 fit and 7 are working subsets, among them KNX TP1 (225 of 256 words), PROFIBUS FDL
  up to 1.5 Mbit/s, BiSS-C on two cores, Modbus ASCII and DMX RDM. Where an analog modem holds the
  difficulty (HART, AS-Interface, PSI5), the page says the digital side is the easy half. 461 tests,
  cycle model and RTL simulation at 48 MHz; the 44 RTL tests also pass at gate level on the release
  netlist, without delays. The instruction-set limits and doc gaps the agents hit are listed
  ([docs/blind-test-2.md](docs/blind-test-2.md)).
* **SENT, after the 3-core release:** a 77-word SENT (SAE J2716) receiver, written with `src/`
  unchanged, runs in gate-level simulation of the release netlist, also with slow-corner delays
  ([docs/live-reload.md](docs/live-reload.md)). A timing shortfall in the release's I2C controller
  was fixed in firmware alone (model and RTL simulation; [docs/release.md](docs/release.md#firmware-changes-after-the-release)).

## What runs on it

**Gate level** is the 3-core release netlist unless it says fo6, the earlier 6x4 chip. **FPGA** runs
used the earlier two-core RTL. † marks a run of an earlier version of that firmware. **Any**: the
bit rate is a divider setting; most RTL results were simulated at 50 MHz, the suite's default.
The 3-core RTL that ships has passed board smoke tests in FPGA fabric (2026-11-17: bring-up, CRC32
on all three cores, the quad host port, demos between cores) but none of these rows' protocols
against a far end yet ([docs/kv260-3core-bench.md](docs/kv260-3core-bench.md)).

| Protocol | Firmware | Clock | Evidence |
|---|---|---|---|
| UART 8N1 | `uart_tx`, `uart_rx` | any | model, RTL, gate level, FPGA† |
| SPI master, modes 0-3, 4 clocks per SCK | `spi_master*` | any | model; RTL and gate level (mode 0); FPGA (all modes) |
| I2C master, target, sniffer | `i2c_master`, `i2c_device`, `i2c_sniff` | any | model; RTL (master, target); gate level (master†, target); FPGA (all three; master†) |
| Logic analyzer, then a clone of the captured I2C device | `la_capture` + `i2c_device` | any | model, RTL, gate level, FPGA |
| USB device, low and full speed; one that enumerates with no host software | `usb_ls_rx` + `usb_ls_tx`, `usb_ls_dev`, `usb_fs_dev`, `usb_enum`, `usb_enum_ep1` | 48 MHz exactly | model, RTL, gate level (`usb_fs_dev`, `usb_enum` also with SDF; `usb_enum_ep1`† full speed only); FPGA† (`usb_ls_dev`, `usb_fs_dev`, `usb_enum`; the last two also against Linux) |
| 10BASE-T: transmit, receive, FCS in the engine, carrier sense, match and reply | `eth10_tx`, `eth10_rx`, `eth10_*_fcs`, `eth10_tx_cs`, `eth10_match`, `eth10_reply` | 40 or 50 MHz (`eth10_rx_fcs`: 50) | model; RTL (not `eth10_match`); gate level (transmit, receive, FCS; carrier sense on fo6); FPGA (transmit, receive, `eth10_match`; ARP, ping and UDP echo against Linux, one frame at a time) |
| 10BASE-T in firmware alone, at the USB clock, on any core | `eth10_48_tx`, `eth10_48_tx_fcs`, `eth10_48_rx`, `eth10_48_echo_*` | 48 MHz exactly | model, RTL, gate level (no SDF); jitter margins below 802.3's ([docs/eth10-48.md](docs/eth10-48.md)) |
| CAN 2.0A, JTAG, 1-Wire, PS/2, WS2812 | `can_*`, `jtag`, `onewire`, `ps2_device`, `ws2812` | any | model, FPGA (all five; `can_rx`†) |
| The 14 post-freeze protocols above | 21 programs | any | model, RTL, gate level (also with typical-corner SDF; fo6 at all corners), FPGA |
| MDIO, a QSFP-style module map, PMBus; pulse timestamps | `mdio_*`, `smbus_host`, `pps_capture` | any | model, RTL |
| UART to a PC over USB | `usb_uart_*` | 48 MHz exactly | model; RTL and gate level (fo6) for three of four |

Static timing (STA) closes 48 MHz at every corner, 50 MHz at the typical and fast corners only. Full
table, with RMII and the blind-test programs: [docs/status.md](docs/status.md#what-runs-on-it-and-how-far-each-is-proven).

**For USB and Ethernet, what the chip does itself.** USB: the line unit does NRZI, bit stuffing, the
end of packet and receive clock recovery; the core checks CRC16 through its CRC tap as the bits
arrive and answers ACK or NAK with no host involved; `usb_enum` answers a PC's whole enumeration by
itself. 10BASE-T: the line unit decodes Manchester and tracks the sender's phase; firmware appends
and checks the 32-bit FCS in the engine (receive at 50 MHz).

## Limits

* Not fabricated: nothing has been measured through the real pads. Every far end is a model, a
  decoder or a replayed waveform, except Linux's USB host and network stack in FPGA runs of the
  earlier 2-core RTL.
* USB needs a 48 MHz clock and the line unit's 10BASE-T 40 or 50 MHz. 50 MHz closes timing at the
  typical and fast corners only, and 802.3's full receive jitter needs 50 MHz. The firmware-only
  10BASE-T programs run beside full-speed USB at 48 MHz (model and RTL simulation), with less
  jitter margin than 802.3 asks in both directions ([docs/eth10-48.md](docs/eth10-48.md#limits)).
* 10BASE-T receive needs an external comparator circuit that is designed and not built; USB and
  10BASE-T transmit need the resistors and magnetics in [docs/info.md](docs/info.md#external-hardware).
* The line unit serves core 0 only, and its menu of codings is fixed. USB is device only. CAN has
  no error counters or bus-off.
* Host-port reads at SCK = clk need pads faster than Tiny Tapeout's estimate for this process; at
  half the clock they have margin ([docs/isa.md §6.1](docs/isa.md#61-host-port-spi-1-bit-or-quad)).
  The 48 MHz margin (+0.43 ns at the slow corner) belongs to this placement.

## Verification and release

A Python cycle model and the RTL, two implementations of one spec, run random programs side by
side, compared every cycle. Formal proofs cover the FIFOs, host port, core invariants and line unit.
To check the tests themselves, 403 bugs are planted one at a time (69 in the RTL, 54 in firmware,
the rest in the model, tools and scripts), and each must make a named test fail. GitHub's CI killed
367 of 367 at the shipping commit; 36 have been added since ([docs/verification-story.md](docs/verification-story.md)).

A clean harden (layout build) of the shipping commit `2c97c15` passed the release check on
2026-11-16: signoff, STA at every corner, gate level with and without SDF delays, Tiny Tapeout's
precheck, and equivalence of the netlist to the RTL. GitHub rebuilds it and checks the release
hashes (netlist `453d0af7…`, GDS with its dates zeroed `357ea15b…`). The build is pinned to the
tool versions it was signed off with; the precheck of the shuttle's current flow passes on it, and
a trial re-harden on those newer versions closes with four configuration values pinned
([what differs from Tiny Tapeout's template](docs/release-evidence.md#what-differs-from-the-templates-workflow-and-why)).
None of this is silicon
([docs/release.md](docs/release.md), [records](evidence/8x4-release-20261116/README.md)).

![The 3-core 8x4 release layout, the three SRAM banks along the bottom edge](docs/8x4-layout.png)

## Verilog, with an equivalent Hardcaml description

A **Hardcaml** description of the whole chip ([`ocaml/rtl/`](ocaml/rtl/)) is proven equivalent to
the hand-written Verilog in [`src/`](src/) that the chip is built from: `EQUIVALENT` on 10763 of
10763 compared points, with 10 of 10 planted bugs caught (formal, 2026-11-17, at the shipping
commit). The Verilog came first (2026-09-30) and the port follows it (2026-11-02). The port
synthesizes to a different netlist (395 more cells, +1.3 %), so it is a second, checked description
and not what is hardened ([docs/hardcaml-port.md](docs/hardcaml-port.md)).

## Built with AI agents

One person with no prior chip-design experience directed AI agents (Claude in Claude Code, and Codex
models) that wrote the spec, RTL, firmware, tests and these pages. Claims are checked against
evidence an agent can't talk its way past, and a separate verifier agent takes each item sent to it
cold and files a PASS or a FAIL. Which model did what: [docs/methodology.md](docs/methodology.md).

## Try it

```sh
pip install -r test/requirements.txt
PYTHONPATH=tools python -m pytest test/model/test_line.py test/model/test_usb_fs.py  # firmware on the model
cd test && make    # RTL simulation through the SPI port; needs Icarus Verilog
```

The second ends with cocotb's table of 33 tests and `FAIL=0` ([more commands](docs/verification.md#verification-in-one-paragraph)).
To write a program of your own and watch its pins on the cycle model with one command,
`python -m pe.run`: [docs/first-program.md](docs/first-program.md).

**Read more:** [docs/README.md](docs/README.md) (an index of every page) · [docs/summary.md](docs/summary.md)
(the short version) · [docs/guide.md](docs/guide.md) (each claim, its evidence, its command) ·
[docs/explain-wirelingo.md](docs/explain-wirelingo.md) (for readers new to hardware) ·
[docs/info.md](docs/info.md) (datasheet, demo board, external parts).

The SRAM power and PDN plumbing comes from PRISM ([kdp1965/ihp-um-janestreet-prism](https://github.com/kdp1965/ihp-um-janestreet-prism),
Apache-2.0), as each file taken from it says. Code identifiers such as
`tt_um_josusanmartin_protoemu` keep the project's earlier name, protoemu.
