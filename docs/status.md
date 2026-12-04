# Status in detail

This page holds the README's former opening: what is proven at each evidence
level, the failures found in our own work, the raw evidence in the
repository and the state of each line of work. The README now opens with a
shorter version; [summary.md](summary.md) is the two-page one. Nothing here
was removed from the repository, only moved.

> **Current release update (`ttihp27a`, commit `158eb9d`):** The table below preserves the historical 2026-11-16 (`2c97c15`, 48 MHz) status record. The current `ttihp27a` 3-core 8×4 release (`158eb9d`, netlist `38deb232…`, GDS `912e91f4…`) closes **50.0 MHz** at all corners (`+0.0687 ns` slow setup, `+0.0757 ns` hold at 0.25 ns), passes 10/10 official precheck, 10,754/10,754 formal equivalence, 83/83 extended functional GL + 50 MHz slow-corner SDF suites, and adds judge-replayable `pulse-teach` (default `20261126` and holdout `879826646236892377`), `live-reload`, `i2c-autonomous`, `cold-bmc8` (`12/12 + 8/8`), and the 14-challenger `bench/speed_challenge/` suite — see [evidence/8x4-release-ttihp27a/README.md](../evidence/8x4-release-ttihp27a/README.md) and [docs/release.md](release.md).

The earlier archived 2026-11-16 release build is the 8x4 build with three cores, ISA v0.3, at a 48 MHz
project clock: a clean harden of commit `2c97c15` passed the
release check on 2026-11-16, at the levels STA, gate level, precheck and
formal equivalence; not silicon
([physical.md](physical.md#the-3-core-release-candidate-2026-11-15),
[records](../evidence/8x4-release-20261116/README.md)). The fo6
results below belong to the earlier 6x4, 2-core v0.2 chip.

## What is proven, and at what level

| Level | What has been shown | Limit |
|---|---|---|
| **Silicon, Tiny Tapeout demo board** | Nothing yet | The chip has not been fabricated |
| **FPGA against a real host** | The chip's v0.2 two-core RTL on a Kria KV260, wired to the board's own USB port: Linux enumerated and configured it at low and full speed, and a Linux process moved data through it at full speed ([results](../fpga/kv260/README.md#result-against-linux-low-speed-2026-10-30)) | USB only, one host and hub, no scope, 3.3 V FPGA pins. One attach in about 23 stalls in the data demo, cause not proved. Run with `usb_enum` as it was before `fault-fixes`; the current one needs a rerun |
| **FPGA against our own far ends** | On the v0.2 two-core RTL, most of the firmware, with results equal to the cycle model: UART across real pins, SPI, I2C (master, sniffer, target), the logic analyzer, CAN, JTAG, 1-Wire, PS/2, WS2812, the one-core USB devices against a replayed host, 10BASE-T TX and RX and `eth10_match` on generator frames, all three post-freeze protocol rounds; quad host port at 193.6 Mbit/s ([fpga/kv260](../fpga/kv260/README.md); the "Verified on" column below says which) | The far end is a model or a replayed waveform, not a real device. Not run there: SWD, the two-core USB device, the USB-UART pairs, `eth10_reply`, `pps_capture`, the bench firmware (MDIO, QSFP-style, PMBus), the RMII study, the blind-test firmware and v0.3's `usb_enum_ep1`, `eth10_tx_fcs` and `eth10_rx_fcs`; `eth10_tx_cs` in the 2026-11-03 fabric ping, verified by report 037 ([evidence](../evidence/fabric-ping-20261103/README.md)). `uart_rx`, `i2c_master`, `can_rx` and `usb_enum` ran there in their form before `fault-fixes` ([docs/fault-testing.md](fault-testing.md)) and need a rerun. So do `uart_rx_packed`, `uart_rx_capture` and `uart_rx_capture_peer`, which ran there before their start-bit check of 2026-11-26: the current images have model and RTL-simulation evidence only ([uart-rx-timing.md](uart-rx-timing.md#start-bit-check-in-the-packed-and-declared-length-receivers)). The 3-core v0.3 RTL that ships has one board run, a smoke test on 2026-11-10 (bring-up, a UART ring over three cores, CRC32 on each, the quad host port), made before the CRC retime of 2026-11-12 |
| **Archived 2026-11-16 3-core 8x4 build (`2c97c15`, 48 MHz)** | Signoff clean (DRC, LVS, antenna); 48 MHz at every corner in STA (worst non-latch setup slack +0.4304 ns at the slow corner), 50 MHz missed at the slow corner by 0.40 ns; the same netlist from four hardens; a release rehearsal on a clean harden passing functional GL 30/30 plus `test_pio` and `test_eth_service`, the SDF sets at each corner, a fresh slow STA, clock and reset checks, precheck, and RTL-to-netlist equivalence (10754 of 10754 points) | Superseded by the `ttihp27a` `158eb9d` 50 MHz release above; the earlier `2c97c15` release run passed on 2026-11-16 ([records](../evidence/8x4-release-20261116/README.md)); not silicon. A moved placement (density 48) misses 48 MHz at the slow corner by 0.815 ns, so the margin is this placement's. Timing-annotated gate level covers directed subsets |
| **Historical signed-off layout (6x4 run fo6)** | Netlist formally equivalent to the RTL; 50 MHz at all three corners; DRC, LVS and antenna clean; Tiny Tapeout precheck passes; all 29 top-level tests at gate level | Timing-annotated gate level covers directed subsets, and analogue behaviour is not simulated |
| **Simulation and formal** | A Python model and the RTL compared cycle by cycle; formal proofs of the FIFOs, host port, core invariants and line unit; injected bugs caught | Proofs cover the listed properties, not the whole chip |

## What runs on it, and how far each is proven

This section and its table were the README's; the README now has a shorter table.

Columns: **M** model (cycle-accurate, lockstep-checked against the RTL),
**R** RTL simulation through the real SPI host port, **G** gate level on
fo6's signed-off netlist (the historical 6x4, 2-core v0.2 chip) unless the
row says "3-core", **F** RTL in FPGA fabric (Kria KV260) against the
other core, a pattern generator or, where it says so, Linux. Column F's
results are for the v0.2 two-core RTL: the 3-core v0.3 RTL that ships has
passed board smoke tests only, on 2026-11-17 at 50 MHz, at 48 MHz and at
50 MHz with 12 mA pins (bring-up, a UART ring over the three cores, CRC32 on
each, the quad host port at 199.9 Mbit/s at 50 MHz, and the call, logic
analyzer, SPI and I2C demos between cores in the fabric). No protocol in
the table ran there and nothing reached a real far end
([kv260-3core-bench.md](kv260-3core-bench.md#board-smoke-tests-of-the-three-apps-2026-11-17-rtl-in-fpga-fabric)); an earlier smoke run, 2026-11-10, predates the CRC retime of
2026-11-12 ([fpga/kv260](../fpga/kv260/README.md)). A **\*** means
that level was reached by an earlier version of that firmware, and the
current one needs a rerun there. "Suppl." marks a gate-level run outside the
release gate. No column is silicon. A blank means no test at that level. The
[full firmware table](verification.md#what-runs-on-it) gives each program's limits.

**Clock, and where timing closes.** The release build's project clock is
48 MHz. Its STA closes 48 MHz at every corner, and so any slower clock by
inference (a longer period only adds setup time on same-clock paths; no slower
clock was timed separately); 50 MHz
closes at the typical and fast corners only (the slow corner misses by
0.40 ns; [physical.md](physical.md#the-3-core-release-candidate-2026-11-15)).
In the column, **any** means the program's bit rate is a CLKDIV setting
(its header gives the divider at 48 or 50 MHz), so it runs at 48 MHz with
the divider set for it; `test/test.py` runs the RTL at 50 MHz unless a test
sets another clock, so most of those RTL results are at 50 MHz. "3-core" in
G: the release netlist, which passed the 30 `test/test.py` tests of that day
functionally (in the rehearsal and in the release run). The suite has 33 now;
the 3 added since (`test_i2c_master_100khz`, `test_i2c_master_400khz`,
`test_usb_autonomous_ep1_ls`) have no committed gate-level record. Its SDF
sets ran the slow corner at 20.832 ns (48 MHz)
([release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate)).

| Protocol | Firmware | Clock (timing at it) | M | R | G | F |
|---|---|---|---|---|---|---|
| UART 8N1 | `uart_tx`, `uart_rx` | any | yes | yes | yes (`uart_rx`\*); 3-core | yes (`uart_rx`\*) |
| SPI master: modes 0-3, packed, 4 clocks per SCK | `spi_master`, `spi_master_modes`, `spi_master_packed`, `spi_master_fast` | any | yes | `spi_master`, `spi_master_packed`, `spi_master_fast` (modes 1-3: model and FPGA only) | `spi_master`, `spi_master_fast`; `spi_master_packed` suppl.; 3-core: `spi_master`, `spi_master_fast` | yes |
| I2C master, target, sniffer | `i2c_master`, `i2c_device`, `i2c_sniff` | any (presets: 87.43 and 355.56 kHz at 48 MHz) | yes | master, target | master\*, target; 3-core: master\*, target | yes (master\*) |
| Logic analyzer, then an I2C target cloning the captured device | `la_capture` + `i2c_device` | any | yes | yes | yes; 3-core | yes |
| USB low speed, two cores, no line unit | `usb_ls_rx` + `usb_ls_tx` | exactly 48 MHz: every corner | yes | yes | yes (`usb_ls_tx`\*); 3-core | |
| USB low speed, one core and the line unit | `usb_ls_dev` | exactly 48 MHz: every corner | yes | yes | yes\*; 3-core | yes\* |
| USB full speed (12 Mbit/s), one core and the line unit | `usb_fs_dev` | exactly 48 MHz: every corner | yes | yes | yes\*; 3-core, also with SDF | yes\*, also with Linux |
| USB device that enumerates by itself | `usb_enum` | exactly 48 MHz: every corner | yes | yes | yes\*, also with SDF; 3-core, also with SDF | yes\*, also with Linux |
| The same with an interrupt IN endpoint 1 (v0.3) | `usb_enum_ep1` | exactly 48 MHz: every corner | yes | both speeds | 3-core (full speed)\* | |
| 10BASE-T transmit, receive | `eth10_tx`, `eth10_rx` | 40 MHz (every corner, inferred from the 48 MHz STA, not timed separately) or 50 MHz (typical and fast only), not 48; 802.3's ±13.5 ns jitter only at 50 MHz | yes | yes | yes; 3-core | yes |
| 10BASE-T with carrier sense; ARP, ping and UDP echo with the host's stack | `eth10_tx_cs` + `eth10_rx` | 40 or 50 MHz, as above | yes | yes | yes | yes, one frame at a time, also with Linux |
| 10BASE-T FCS appended and checked in the engine (v0.3, the 32-bit CRC tap) | `eth10_tx_fcs`, `eth10_rx_fcs` | `eth10_rx_fcs`: 50 MHz only (typical and fast only); `eth10_tx_fcs`: 40 or 50 MHz | yes | yes (core 1 to core 0, 50 MHz) | 3-core | |
| 10BASE-T cut-through match; match and reply with no host | `eth10_match`, `eth10_reply` | 40 or 50 MHz, as above | yes | `eth10_reply` | | `eth10_match` |
| 10BASE-T at 48 MHz in firmware, without the line unit ([eth10-48.md](eth10-48.md)): transmit, receive, and a receive-and-reply pair with no host | `eth10_48_tx`, `eth10_48_tx_fcs`, `eth10_48_rx`; `eth10_48_echo_rx` + `eth10_48_echo_tx` | exactly 48 MHz: every corner. Not 802.3's jitter figures: receive takes every frame only up to ±6 ns of edge jitter (802.3: ±13.5 ns), and the transmit schedule alone is outside the ±11 ns transmit figure | yes | `eth10_48_tx`, `eth10_48_tx_fcs`, `eth10_48_rx`, also beside full-speed `usb_enum` (the echo pair: model only) | | |
| RMII, 100 Mbit/s through an external PHY (a study) | `rmii_rx`, `rmii_tx`, `rmii_match` | 50 MHz only (typical and fast only) | yes | yes | | |
| CAN 2.0A | `can_tx`, `can_rx` | any | yes | | | yes (`can_rx`\*) |
| JTAG, 1-Wire, PS/2 device, WS2812 | `jtag`, `onewire`, `ps2_device`, `ws2812` | any | yes | | | yes |
| Post-freeze: DMX512, LIN, NEC, I2S, Wiegand, DShot600, DALI, Modbus RTU, MIDI, quadrature encoder, HDMI-CEC, ISO 7816-3, SMBus, RC-5 | 21 programs | any | yes | yes | yes, also with SDF | yes |
| MDIO, a QSFP-style module map, PMBus | `mdio_master`, `mdio_phy`, `i2c_device`, `smbus_host` | any | yes | yes | | |
| Pulse timestamps | `pps_capture` | any | yes | yes | | |
| UART to a PC over USB | `usb_uart_*`, four variants | exactly 48 MHz: every corner | yes | three of four | the same three, suppl. | |
| HD44780 4-bit, ATA PIO subset (blind test) | `hd44780_4bit`, `ata_pio` | any | yes | yes | | |
| SWD ARM debug probe (`docs/swd-probe/`) | `swd_probe` | 50 MHz | yes | yes | yes, also slow SDF | |

fo6's release gate's gate-level runs used software `5457d8e`; the 3-core release run's used the shipping commit `2c97c15`. The post-freeze,
network-stack and host-workflow runs on the same netlist are supplementary
receipts outside the gate; the host-workflow ones (`test_usb_uart_rtl` 3/3,
`test_spi_packed_host` 1/1, functional, validation `af2c097`) are in
[docs/release-evidence.md](release-evidence.md). The post-freeze SDF runs
pass at the typical corner, and at the slow and fast corners in supplementary
single-case runs. The FPGA runs against
Linux: USB in [fpga/kv260](../fpga/kv260/README.md#result-against-linux-low-speed-2026-10-30)
and [evidence/kv260-usb-20261030](../evidence/kv260-usb-20261030/README.md); the
network stack in
[evidence/fabric-ping-20261103](../evidence/fabric-ping-20261103/README.md).

## Failures we found in our own work, and a test we did not prepare for

* [docs/fault-testing.md](fault-testing.md): seeded wire faults (glitches,
  stuck lines, truncation, bit flips, stretch, jitter) against six firmware on
  the cycle model found six real failures in `uart_rx`, `i2c_master`, `can_rx`
  and `usb_enum`, among them a glitch taken for a start bit, an ACK read from a
  stuck SDA and a missed bus reset inside a token. Four are fixed and tested on
  the model and in RTL simulation; three of the fixed programs (`uart_rx`,
  `i2c_master`, `usb_enum`) also ran at gate level in the 3-core release run
  (2026-11-16), and `can_rx` has no gate-level test. `i2c_master`'s timing
  has changed since ([release.md](release.md#firmware-changes-after-the-release)).
  None has been rerun on the
  FPGA. Two are left, with the reason.
* [docs/blind-test.md](blind-test.md): a fresh agent given two protocols
  drawn by a rule (HD44780 4-bit and ATA PIO), with the chip and tools frozen.
  HD44780 fits in 99 words; ATA PIO does not fit as specified, and an 8-bit
  subset does. Model and RTL simulation only; the draw's list was written by
  an agent and its fixing in advance cannot be proved.
* [evidence/verifier/](../evidence/verifier/README.md): the independent verifier
  agent's items and reports 000-078b, 52 PASS and 31 FAIL, verbatim apart from
  the redactions listed there.

## Raw evidence in the repository

[evidence/](../evidence/README.md) holds the
verifier's reports, the kernel and step logs of the 2026-10-30 real-host USB
runs, and the 2026-11-03 fabric ping (verified,
[verifier report 037](../evidence/verifier/037-fabric-ping-fix3.report.md)). The release
receipts' archive, `wirelingo-release-evidence-7685aba-fo6.tar.gz` (about
55 MB, sha256 `868c5d3ab8010cac27040617a869377076df6067e9fa1f28203ba5cf357409bf`), is not in git, and neither is the 3-core
release's ([records](../evidence/8x4-release-20261116/README.md)). The repository is public but has no GitHub release
yet, so neither archive is published ([docs/release-evidence.md](release-evidence.md)).

## Where it stands

* **Real USB host (2026-10-30):** on the KV260 (the v0.2 RTL), Linux enumerated and configured
  the autonomous USB firmware at both speeds with no host software on the chip's
  side after loading: 32 of 32 attaches, 66,000 of 66,000 descriptor reads
  (`GET_DESCRIPTOR` control transfers) and 188 of 188 bus resets. (That was the
  246-word `usb_enum`; the current 254-word image includes later bus-reset
  and configuration-state fixes and needs a rerun before these results apply.) With
  `usb_fs_dev` and Python on the SPI port, a Linux
  process then wrote random data through USB and read it back, 350 of 350 round
  trips equal, over 2 MB at 17.6 kB/s, a rate set by the Python loop. (That was
  `usb_fs_dev` before the got_in guard of 2026-11-04; not re-run on the board
  with the current 159-word one yet.) Details and
  limits: [fpga/kv260/README.md](../fpga/kv260/README.md); the kernel and step logs
  of the enumeration runs, which hold part of these counts, are in
  [evidence/kv260-usb-20261030/](../evidence/kv260-usb-20261030/README.md).
* **Historical 6x4 release: run fo6**, passing the strict release gate with no
  waiver. The certified software is **`5457d8e`** (2026-10-14): `main`
  `ee3dd25`'s firmware, tools and tests, so the third post-freeze round and
  the `ws2812` and `can_rx` timing fixes are covered. It adds one new,
  supplementary runner (`flow/gl_module_test.py`) and its model test.
  Earlier validation roots `00dfa75` and `4f5179d` (tags `rc-00dfa75-fo6`,
  `rc-4f5179d-fo6`) passed too. Receipts cover the firmware and tests of
  their own validation root; a later change to `firmware/`, `tools/`,
  `test/` or `src/` needs a new run, and `main` has moved since (test and
  tool changes, FPGA demos), so the final freeze reruns it.
  50 MHz is met at all three corners, slow included (+0.010 ns of setup
  slack there; the demos run at 48 MHz, with margin); hold is met everywhere
  (fast corner +0.095 ns); DRC, LVS and antenna are clean, with no slew,
  capacitance or fanout violation at any corner. A clean checkout rebuilt on
  a 4-CPU machine reproduces its netlist bit for bit, and its GDS apart from
  the timestamps in the GDS header. Hash-bound receipts: Tiny Tapeout
  precheck, all 29 top-level tests at gate level, and timing-annotated (SDF) gate level at all
  three corners ([docs/release-evidence.md](release-evidence.md)).
  Its netlist is formally proved equivalent to the RTL
  ([docs/equivalence.md](equivalence.md)). The
  last exception of the previous candidate, t48ba (antenna diodes taking a
  net to 11 loads against the IHP cells' fanout limit of 8), is removed by a
  flow step that buffers such nets after routing ([docs/physical.md](physical.md)).
* Running on a Kria KV260 FPGA at 50 MHz (the v0.2 RTL; the 3-core v0.3 RTL
  has passed smoke tests there, 2026-11-17, at 50 and 48 MHz, with no far end:
  [kv260-3core-bench.md](kv260-3core-bench.md#board-smoke-tests-of-the-three-apps-2026-11-17-rtl-in-fpga-fabric)): firmware loads and runs, UART
  crosses real pins in both directions, and the quad host port moves
  193.6 Mbit/s, matching simulation ([fpga/kv260](../fpga/kv260/README.md)).
  That is against the FPGA's own fabric SPI master on the chip's clock; the
  demo board's MicroPython driver is far slower, and the port's speed through
  the Tiny Tapeout pads is unmeasured ([docs/info.md](info.md#how-to-test)).
  At 48 MHz the autonomous USB device enumerates, at low and full speed,
  against a host model's waveform replayed on its pads by the FPGA's pattern
  generator, with every device edge at the clock the cycle model gives when
  the model samples the pads the way the FPGA drives them. (That was the
  2026-10-14 replay with the 246-word `usb_enum` from before `fault-fixes`;
  the current 254-word one needs a KV260 rerun before it applies.)
* A **full-speed USB (12 Mbit/s) device runs on one 48 MHz core**, with
  handshakes 10.5 clocks after the host's packet (spec: 8–26; g4: 11.5), in RTL and
  gate-level simulation of fo6's signed-off netlist
  ([docs/usb-full-speed.md](usb-full-speed.md)). Its 48 MHz is covered at
  every corner: fo6 met 50 MHz at all three, and the 3-core release
  candidate meets 48 MHz at every corner in STA (it misses 50 MHz at the
  slow corner by 0.40 ns), where the rehearsal also passed
  `test_usb_fs_device` with SDF at 20.834 ns at each corner. With no host
  software after loading, one core also enumerates as a USB device on its
  own, low or full speed ([docs/usb-enumeration.md](usb-enumeration.md)),
  and v0.3's `usb_enum_ep1` adds an interrupt IN endpoint 1 (model and RTL
  simulation at both speeds; at gate level, functionally on the 3-core
  netlist, only its earlier version, at full speed).
* **v0.3's own firmware:** `eth10_tx_fcs` appends the 802.3 FCS and
  `eth10_rx_fcs` checks it in the engine (the 32-bit CRC tap), on the model
  and in RTL simulation (core 1 to core 0 at 50 MHz), and functionally on
  the 3-core rehearsal netlist. `eth10_rx_fcs` needs 50 MHz, which the
  candidate closes at the typical and fast corners only; 10BASE-T's other
  line-unit programs run at 40 or 50 MHz, not 48. The firmware-only
  `eth10_48_*` programs do 10BASE-T at 48 MHz without the line unit, on the
  model and in RTL simulation, with jitter margins below 802.3's
  ([eth10-48.md](eth10-48.md)). The protocol table above gives
  each program's clock and where timing closes at it
  ([above](#what-runs-on-it-and-how-far-each-is-proven)).
* Measured in simulation against the RP2040 PIO's reference programs,
  including where PIO is better ([docs/pio-comparison.md](pio-comparison.md)).
* **Post-freeze protocol challenge:** with the v0.2 RTL frozen at the time
  (tag `rc-01ce16d-t48ba`; its Verilog stayed unchanged through fo6, which
  changed only the hardening config `src/config.json`; v0.3 has since
  changed the RTL for the 3-core build), three rounds of
  protocols were added in firmware, plus one assembler fix (`/` became
  integer division, which bidirectional DShot needed). Round one: DMX512, LIN
  (commander and a self-synchronising responder), NEC infrared (38 kHz carrier and receiver),
  I2S, Wiegand, DShot600 (bidirectional too). Round two: DALI, Modbus RTU,
  MIDI (receive and transmit), a quadrature encoder counter. Round three:
  HDMI-CEC (multi-master arbitration), ISO 7816-3 T=0 smart card, SMBus with
  PEC, RC-5 infrared. Each is checked by the static timing checker, pins-only
  models, sigrok's decoders where one exists and an RTL test through the SPI
  port, which also passes on fo6's gate-level netlist (functional 16/16;
  with SDF at 20 ns 16/16 at the typical corner, two of them after their
  timing assertions got a 1 ns tolerance for sub-ns pad skew; 16/16 at the
  slow and fast corners in supplementary single-case runs of 2026-11-02,
  outside the release gate and with no verifier report). All three rounds also ran on the KV260 FPGA build of the v0.2 RTL,
  against the other core or the FPGA's pattern generator playing our own
  (mostly pre-timed) device models, with results equal to the cycle model's
  ([docs/post-freeze-protocols.md](post-freeze-protocols.md), with the
  25 ISA limitations they ran into).
* **v2** (first signed off as run v2c; fo6 has the same RTL): four small
  additions over g4, each in the spec, RTL, model, assembler, lockstep, formal
  where an invariant applies, and a firmware that uses it. The line unit's NRZI sample
  point moves half a clock earlier (full-speed USB in RTL simulation: 24/24
  packets at 28 ns edge-to-edge distortion, g4 11/24; v2c met 48 MHz only at
  the typical corner, fo6 met 50 MHz at all three); `SYNC_BYPASS` reads
  chosen pad inputs through one synchroniser flop (SPI master at 4 clocks
  per SCK, like PIO, if the pads and
  the device answer within 2 clocks); WAIT kind 7 waits until any of 8 pins
  differs from a register (logic analyzer timestamps to the tick instead of
  5 ticks); CALL/RET with one link register (`i2c_device` 98 → 88
  instructions). docs/isa.md has the details.
