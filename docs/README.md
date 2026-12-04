# The pages in this folder

A reading order. The first group is written for a judge or a new reader; the
last holds working notes and history, kept because the record matters, not
because a first reading needs them. Every page names the evidence level of
what it reports: model, RTL simulation, formal, gate level, RTL in FPGA
fabric. Nothing here is silicon.

## Read first

| Page | What it answers |
|---|---|
| [summary.md](summary.md) | The whole entry in a few pages: what it is, what it does, how it is verified, its limits |
| [guide.md](guide.md) | Each claim, its evidence, and the command that reproduces it; where things are in the repository |
| [isa.md](isa.md) | The architecture and instruction set (normative) |
| [asm.md](asm.md) | The assembler's syntax, with an example program |
| [methodology.md](methodology.md) | How AI agents were used, who did what, and what the checks caught |
| [verification-story.md](verification-story.md) | Each claim with its level and its limit; how an agent's claim gets checked |
| [post-freeze-protocols.md](post-freeze-protocols.md) | 14 protocols written with the RTL frozen, the 25 limits they found, and what v0.3 did about them |
| [blind-test.md](blind-test.md) | Two protocols drawn by a rule and given to a fresh agent; one does not fit as specified |
| [blind-test-2.md](blind-test-2.md) | The 16 candidates that remained, all attempted in firmware on the frozen 3-core chip: 9 fit, 7 are subsets; the limits and doc gaps they found. One page per protocol in [blind2/](blind2/) |
| [eth10-48.md](eth10-48.md) | 10BASE-T in firmware alone at the USB clock, beside full-speed USB, and why its jitter margins fall short of 802.3's |
| [first-program.md](first-program.md) | Write a program, run it on the cycle model with one command, check its timing, export it for the board |
| [live-reload.md](live-reload.md) | One core reprogrammed while two others keep running (gate-level simulation) |
| [i2c-autonomous.md](i2c-autonomous.md) | An I2C device captured, then replaced by a core, with SPI idle |
| [pulse-teach.md](pulse-teach.md) | Two pulse-coded sensor exchanges taught from logic-analyzer captures, then replayed with SPI idle (plus offline OCaml/JS Studio in `web/studio/index.html` and `web/pulse-teach/index.html`) |
| [dsl.md](dsl.md) | `wlcc` timing-typed OCaml Protocol DSL compiler (`.wld` → `.pasm` + static `@budget` verifier + Lean 4 `CERT`/`PHASE_CERT` emission for all 4 shipped examples; verified on 50 MHz slow-corner `ttihp27a` SDF with official `89d42ee6` PDK) |
| [pareto-frontier.md](pareto-frontier.md) | Mechanized Lean 4 Pareto-frontier analysis (`Wirelingo/Pareto.lean`, 20 audited theorems) calibrated to measured 8×4 `ttihp27a` layout & OpenSTA receipts, with explicit model scope & v0.4 tradeoff catalog |
| [autonomous-bridge/README.md](autonomous-bridge/README.md) | Autonomous 3-core CRC-validated protocol firewall & translator (108w, zero host SPI during forwarding window: 1 Mbps UART+CRC-8 → allowlist firewall → 2.5 MHz SPI+CRC-8, 17-frame suite verified on 50 MHz slow-corner `ttihp27a` SDF) |
| [swd-probe/README.md](swd-probe/README.md) | Unmodified 22w `swd_probe.pasm` running a 12-step ADIv5.2 ARM Cortex-M DAP sequence (`DPIDR`, `AP IDR/TAR`, 1-clk `WAIT`/`FAULT` + 34-clk invalid-ACK Table B4-6 release + corrupted-ACK control, `DP CTRL/STAT` exemption, 79-annotation sigrok decode on model & RTL) on 50 MHz slow-corner `ttihp27a` SDF |
| [cold-bmc8/README.md](cold-bmc8/README.md) | Fresh-context AI agent unseen framing challenge (`BMC-8` 250 kbit/s + CRC-8): 141 words, 12/12 positive (incl. exact 50 µs IFG & 30 µs post-glitch recovery) + 8/8 silent on model, RTL, GL func, and slow-corner SDF |
| [../bench/speed_challenge/LEADERBOARD.md](../bench/speed_challenge/LEADERBOARD.md) | Hash-locked frozen-silicon digital speed suite: 14/14 challengers (`100 Mbit/s → 1.000 Gbit/s` digital burst) verified on authenticated 50 MHz slow-corner `ttihp27a` SDF |
| [../formal/lean/README.md](../formal/lean/README.md) | Lean 4 finite-deadline certificate checker, reply-phase `pulse_teach` proofs, 6 shipped protocols, 6 `wlcc` certs (4 base + 2 SDF-bank placed) & 8×4 Pareto proofs (152 public audited theorems across 11 modules, 0 `sorry`, 60/60 negative controls) |
| [../tools/micropython/README.md](../tools/micropython/README.md) | Day-1 Tiny Tapeout RP2040/RP2350 demo board bring-up & 6-stage hardware BIST kit (24,576-bit complementary + pairwise/bidirectional cross-bank SRAM BIST, HW CRC-32, genuine 1-bit QSPI recovery & rollback, 24/24 pytest; simulation verified, board pending) |
| [../manual/wirelingo-manual.pdf](../manual/wirelingo-manual.pdf) | Print-grade 10-page Technical Reference Manual, plus A3 Wall Poster (`manual/wirelingo-wall-poster-A3.pdf`) and 2-page Duplex Green Card (`manual/wirelingo-reference-card.pdf`) |
| [history.md](history.md) | Historical 6×4 (`fo6`) and 2-core 8×4 build chronology archived from the README |
| [info.md](info.md) | The Tiny Tapeout datasheet: pins, how to test on the demo board, external parts |

## Reference

| Page | What it holds |
|---|---|
| [status.md](status.md) | What is proven at each level, and the full protocol table |
| [verification.md](verification.md) | The verification flow in detail, each program's limits, bugs the flow found |
| [release.md](release.md) | The release build: timing, signoff, GitHub's rebuild to the same hashes, firmware changed since |
| [release-evidence.md](release-evidence.md) | The build and test records behind the release, run by run |
| [physical.md](physical.md) | Physical design notes: settings searches, timing, the 6x4 and 8x4 layouts |
| [equivalence.md](equivalence.md) | The netlist proved equivalent to the RTL, and under which assumptions |
| [formal-hostport.md](formal-hostport.md) | The host port's formal proof against a pin-level reference |
| [timing-check.md](timing-check.md) | The static timing checker for firmware: deadlines beside the code, checked over every path |
| [line-unit-settings.md](line-unit-settings.md) | Each line-unit setting a test uses, and the protocol it serves |
| [hardcaml-port.md](hardcaml-port.md) | The Hardcaml description of the chip and its equivalence to the Verilog |
| [pio-comparison.md](pio-comparison.md) | Measured against RP2040 PIO programs on the model, with where PIO is better |
| [fault-testing.md](fault-testing.md) | Seeded wire faults against existing firmware: what broke, what was fixed |
| [explain-wirelingo.md](explain-wirelingo.md) | A walkthrough for readers new to hardware (written against the v0.2 RTL) |

## Protocol pages

| Page | Protocol |
|---|---|
| [usb-full-speed.md](usb-full-speed.md) | A full-speed USB device on one core and the line unit |
| [usb-enumeration.md](usb-enumeration.md) | A USB device that enumerates with no host software |
| [eth10-network.md](eth10-network.md) | 10BASE-T with carrier sense: ARP, ping and UDP echo |
| [eth10-cut-through.md](eth10-cut-through.md) | A pin raised on a frame field before the frame ends |
| [eth10-reaction.md](eth10-reaction.md) | Match a frame, then answer it with no host |
| [eth10-receiver.md](eth10-receiver.md) | The 10BASE-T receive circuit (designed, not built) |
| [rmii-study.md](rmii-study.md) | 100 Mbit/s Ethernet through an external PHY (a study) |
| [reverse-engineering.md](reverse-engineering.md) | Logic analyzer, then an I2C target that clones the captured device |
| [bench-firmware.md](bench-firmware.md) | MDIO, a QSFP-style module map, PMBus |
| [pps-capture.md](pps-capture.md) | Pulse timestamps |
| [board-transport.md](board-transport.md) | An optional PIO and DMA transport for the demo board's RP2350 |

## History and working notes

| Page | What it is |
|---|---|
| [8x4-study.md](8x4-study.md) | The study behind what v0.3 added, each candidate read against the recorded limits (2026-11-09) |
| [v3-study.md](v3-study.md) | An earlier study of small ISA additions |
| [review.md](review.md) | An independent review's findings and their fixes (October 2026) |
| [claims-audit.md](claims-audit.md) | An audit of the write-up's claims (2026-10-14) |
| [rules-check.md](rules-check.md) | The entry read against the competition's rules (2026-11-03, with later notes) |
| [team-integration-checklist.md](team-integration-checklist.md) | A hand-off note between agent teams (October 2026) |
| [hardware-day.md](hardware-day.md) | The runbook for a bench day with the FPGA board |
| [lean-verification.md](lean-verification.md), [lean-verification-history.md](lean-verification-history.md) | Lean 4 manual-specification proofs (WAIT/Event/Gating/SideSet/PinOwnership/RxAutopush + `DeadlineCert`/`UartTx` finite-deadline suite) and archived history |
| [uart-rx-timing.md](uart-rx-timing.md), [uart-capture-host.md](uart-capture-host.md), [spi-packed-host.md](spi-packed-host.md) | Host-workflow notes for UART capture and packed SPI |
| [usb-uart-coexist.md](usb-uart-coexist.md), [usb-uart-byte.md](usb-uart-byte.md), [usb-uart-batch4.md](usb-uart-batch4.md), [usb-uart-envelope3.md](usb-uart-envelope3.md), [usb-uart-overlap4.md](usb-uart-overlap4.md) | Variants of one optional demonstration: UART to a PC over USB |
