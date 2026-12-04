# Wirelingo in two pages

Wirelingo (repository `josusanmartin/wirelingo`; `protoemu` in its module and tool names) is an entry for the
[Jane Street protocol emulator ASIC competition](https://blog.janestreet.com/protocol-emulator-asic-competition/):
a Tiny Tapeout design on IHP SG13CMOS5L, 8x4 tiles. It has not been
fabricated. Every result below names its evidence level: model, RTL
simulation, formal, gate level, RTL in FPGA fabric. FPGA is not silicon.

**Release build:** 8x4 tiles, three cores, three 256-word instruction
SRAM banks and 8-word FIFOs, implementing ISA v0.3, at a 48 MHz project
clock. A clean harden of the shipping commit `2c97c15` passed the release
check on 2026-11-16, at the levels STA, gate level, precheck and formal
equivalence; not silicon
([below](#physical-status-the-3-core-8x4-release-build),
[records](../evidence/8x4-release-20261116/README.md)). Earlier builds (a
2-core 8x4 search and the 6x4 chip called fo6) are in
[release.md](release.md); where a result below comes from one, it says so.

## What it is

Three small processor cores built for bit-banging. Each has its own SRAM bank
of 256 32-bit instructions, 8-word FIFOs to the host, a fractional clock
divider, four 16-bit registers with an ALU, and a CRC tap fed by its shift
registers. Beside core 0 sits a line unit: a configurable line coder (NRZ,
NRZI or Manchester, bit stuffing, end of packet, receive clock recovery). A
host, such as the Tiny Tapeout demo board's RP2350, loads programs over SPI
(1-bit or quad) and exchanges data through the FIFOs. The instruction set
starts from the RP2040's PIO and adds what protocols kept asking for: WAITs
that time out, catch edges at full clock resolution and can be qualified by a
second pin; registers and arithmetic; per-pin open drain; CALL/RET
([isa.md](isa.md)).

## What it does after fabrication

**A protocol is a program.** No protocol is fixed in the silicon. UART, SPI,
I2C, CAN, USB, 10BASE-T and the rest are files in `firmware/`, assembled on a PC and loaded over SPI. A new protocol needs a new
program, not a new chip. v0.3 adds three: `eth10_tx_fcs` and `eth10_rx_fcs`
append and check the 10BASE-T FCS in the engine (model, RTL simulation and
the 3-core netlist, functional; `eth10_rx_fcs` needs 50 MHz), and
`usb_enum_ep1` is the autonomous USB device with an interrupt IN endpoint
(model and RTL simulation at both speeds; at gate level only its earlier
version, at full speed, functional). The protocol table
in [status.md](status.md#what-runs-on-it-and-how-far-each-is-proven) gives each
program's clock and where timing closes at it.

**The line unit is a fixed menu that software picks from.** It offers line
codings (NRZ, NRZI, Manchester), stuffing rules, frame endings and receive
clock recovery. The menu was built with USB and 10BASE-T in mind, and
CAN-style stuffing also fits; software chooses from it but cannot add a
coding. The host picks with three register writes (LINECFG, LINEDIV,
LINEPINS) when it loads the program. Two protocols use it: full-speed USB
(4 clocks per bit at 48 MHz; the pure-firmware receiver, `usb_ls_rx`, the
low-speed one, takes at least 13 instructions per bit, so it cannot keep up)
and 10BASE-T receive (what the unit adds is the rate and the jitter
tolerance, not the coding: firmware alone decodes Manchester at slow rates,
in `rc5_rx` and `dali_ctrl`. The unit samples at both clock edges and tracks
the sender's phase, while a core sees one sample per clock; this is the
mechanism, not a measured comparison). [line-unit-settings.md](line-unit-settings.md) lists
each setting a test uses, the protocols it serves and the firmware.

**Tested after the freeze, first on v0.2.** With that chip's Verilog frozen at tag
`rc-01ce16d-t48ba` (v0.3 changes the RTL), three rounds of protocols the chip was
not designed for were added in firmware only: DMX512, LIN, NEC and RC-5
infrared, I2S, Wiegand, DShot600 (also bidirectional), DALI, Modbus RTU, MIDI,
a quadrature encoder counter, HDMI-CEC, ISO 7816-3 T=0 and SMBus with PEC:
21 programs. Each is checked against pins-only device models and against
sigrok's decoder where one exists. Their 16 RTL tests through the SPI port
also pass on fo6's signed-off gate-level netlist (functional 16/16; with SDF
delays at the typical corner 16/16, two after their timing assertions got a
1 ns tolerance). All three rounds also ran on the v0.2 RTL in FPGA fabric (Kria
KV260) against the other core or a pattern generator playing our own device
models ([post-freeze-protocols.md](post-freeze-protocols.md), with the 25
ISA limitations they ran into). Later, a fresh agent was given two protocols
drawn by a rule, with chip and tools frozen: HD44780 4-bit fits; ATA PIO
does not fit as specified, and an 8-bit subset does (model and RTL
simulation, [blind-test.md](blind-test.md)).

**Then the limits went back into the design, and the test was repeated.**
v0.3 answers the limits that fit its area and verification budget: a third
core, a tick counter, a table read, `jmp !t` and a 16-bit compare
([which limit led to which addition](post-freeze-protocols.md#what-v03-did-about-the-limits)).
The 16 post-freeze tests pass on the 3-core v0.3 RTL in GitHub's CI (RTL
simulation). After the 3-core release, with `src/` unchanged, a 77-word SENT
receiver was written and run in gate-level simulation of the release
netlist, also with slow-corner delays ([live-reload.md](live-reload.md)),
and a timing shortfall in the release's I2C controller was fixed in firmware
alone ([release.md](release.md#firmware-changes-after-the-release)).

## Results that show what the chip can do

| Result | Level | Where |
|---|---|---|
| A full-speed USB device on one core at 48 MHz, handshake 10.5 clocks after the host's packet (spec 8-26) | RTL simulation; gate level on the release netlist with SDF delays at each corner (and on the earlier 6x4 netlist with an earlier version of the firmware) | [usb-full-speed.md](usb-full-speed.md), [release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate) |
| USB enumeration with no host software after loading: Linux enumerated and configured it at low and full speed, 32 of 32 attaches, 66,000 of 66,000 descriptor reads, 188 of 188 bus resets | v0.2 RTL in FPGA fabric, with the 246-word `usb_enum` from before `fault-fixes` (the current 254-word one has not run there) | [fpga/kv260](../fpga/kv260/README.md#result-against-linux-low-speed-2026-10-30) |
| 10BASE-T receive with 802.3's ±13.5 ns edge jitter at 50 MHz (which the release build meets in STA at the typical and fast corners, not the slow one; at 40 MHz, met at every corner by inference from the 48 MHz STA, not timed separately, ±12 ns in a one-off model sweep) | Model, RTL simulation | [isa.md §4.7](isa.md#47-line-unit-core-0) |
| 10BASE-T cut-through match: a pin rises 200-220 ns after a frame field's last mid-bit edge at 50 MHz (250-275 ns at 40 MHz), before the frame ends | Model; v0.2 RTL in FPGA fabric on generator frames, at 50 MHz | [eth10-cut-through.md](eth10-cut-through.md) |
| Logic analyzer, then an I2C target that clones what it captured | RTL simulation; v0.2 RTL in FPGA fabric | [reverse-engineering.md](reverse-engineering.md) |
| Quad host port: 193 Mbit/s of payload at a 50 MHz clock (SCK = clk); through the pads, reads are expected to need SCK = clk/2 ([Limits](#limits)) | RTL simulation; 193.6 Mbit/s in FPGA fabric against its own SPI master at 50 MHz, on the v0.2 RTL and again in the v0.3 smoke run | [fpga/kv260](../fpga/kv260/README.md) |

## How it is verified

The design was built by one person with no prior chip-design experience,
with AI agents writing the spec, RTL, firmware and tests
([methodology.md](methodology.md)). So each claim needs a check that does not
rest on an agent's word:

* **Two implementations of the spec**, a Python cycle model and the RTL, run
  random programs, pin stimulus and host traffic side by side, compared
  every cycle ([verification.md](verification.md)). A third, a Hardcaml and
  OCaml port, generates Verilog that is formally proved equal to the current
  RTL (after the CRC retime) at 3 cores and at 2, in the independent
  verifier's rerun ([record](../evidence/hardcaml-equiv-20261112/README.md));
  its full parity gates ran on v0.3 before the retime
  ([hardcaml-port.md](hardcaml-port.md)).
* **Formal proofs** of the FIFOs, the host port against a pin-level
  reference, core invariants and line-unit bounds.
* **Mutation testing**, to check the tests themselves: 419 bugs are planted
  one at a time in the RTL, the firmware, the model, the tools and the
  scripts, and each must make a named test fail. GitHub's CI killed 367 of
  367 at the shipping commit, before 52 more were added (4 for I2C timing, 32 in
  the line unit and the host port)
  ([records](../evidence/8x4-release-20261116/README.md);
  [verification-story.md](verification-story.md) says how many a 3-core test
  judges).
* **The release build's netlist is formally equivalent to the v0.3 RTL**
  under the checker's model (10754 of 10754 points, 9 of 9 planted netlist
  bugs caught), and passes the gate-level release tests, functional and with
  SDF delays ([physical.md](physical.md#the-3-core-release-candidate-2026-11-15)).
* **The historical fo6 netlist is formally equivalent to its v0.2 RTL** (7429 of 7429
  points, two engines, 5 of 5 planted bugs caught) and passes all 29
  top-level tests at gate level ([equivalence.md](equivalence.md),
  [release-evidence.md](release-evidence.md)).
* **Oracles that don't share our assumptions:** sigrok's protocol decoders,
  a real Linux USB stack on the FPGA build, and seeded wire faults (six real
  failures found, four fixed: [fault-testing.md](fault-testing.md)).
* **An independent verifier agent** that reruns and attacks the claims of each item sent to it: 83
  reports (000-078b), 52 PASS and 31 FAIL, kept verbatim apart from listed redactions
  ([evidence/verifier](../evidence/verifier/README.md)).

## Physical status: the 3-core 8x4 release build

Signoff passes: 0 routing DRC, KLayout DRC clean, LVS clean, no antenna
violation, and no slew or capacitance violation at any corner. **Clock:
48 MHz.** In static timing at 20.832 ns the worst non-latch setup slack is
+0.4304 ns at the slow corner, +3.3180 ns typical and +3.9191 ns fast; hold
is at least +0.105 ns; the FIFO latches borrow time, within limits. At 50 MHz
the slow corner misses by 0.4016 ns, so 50 MHz is not claimed. Four hardens
of the same inputs give the same netlist bit for bit, one of them confined
to 4 CPUs and 16 GB; a run with a moved placement misses 48 MHz at the slow
corner by 0.815 ns, so the margin belongs to this placement. The release
run, a clean harden of the shipping commit `2c97c15` (2026-11-15 23:20 to
2026-11-16 01:42 UTC), gave the same netlist and the same GDS once its dates
are zeroed, and passed the release check on 2026-11-16: functional and SDF
gate level, a fresh slow-corner STA, clock and reset checks, precheck and
equivalence ([records](../evidence/8x4-release-20261116/README.md)). It is
the release build, not a fabricated chip. Evidence levels: STA, gate level,
precheck, formal equivalence; not silicon
([physical.md](physical.md#the-3-core-release-candidate-2026-11-15),
[release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate)).

## Limits

Nothing has been fabricated. Pad timing, the host port's speed through the
pads and every analogue interface are unmeasured. USB needs a 48 MHz clock
and 10BASE-T through the line unit needs 40 or 50 MHz, so with the line unit
the two cannot run at the same time. The firmware-only `eth10_48_*` programs
do 10BASE-T at 48 MHz beside full-speed USB, on the model and in RTL
simulation only, with jitter margins below 802.3's
([eth10-48.md](eth10-48.md)). The
line unit serves core 0 only, and software cannot add a coding to it. USB is
a device only. Host-port reads at SCK = clk assume a faster path through the
pads than Tiny Tapeout's estimate for this process; reads at half the clock
have margin ([isa.md §6.1](isa.md#61-host-port-spi-1-bit-or-quad)). FPGA runs used 3.3 V FPGA
pins and, apart from the Linux USB host, far ends that are our own models or
replayed waveforms; they ran the v0.2 two-core RTL. The 3-core v0.3 RTL that
ships has passed board smoke tests only (2026-11-17, at 50 and 48 MHz:
bring-up, CRC32 on all three cores, the quad host port, demos between cores;
[kv260-3core-bench.md](kv260-3core-bench.md#board-smoke-tests-of-the-three-apps-2026-11-17-rtl-in-fpga-fabric)). None of the protocols ran on the 3-core RTL against a far end. Seven programs
have changed since software `5457d8e`, the software of fo6's gate-level
receipts (`uart_rx`, `i2c_master`, `can_rx`, `usb_enum`, `usb_fs_dev`,
`usb_ls_dev`, `usb_ls_tx`). The 3-core release run's gate-level suite
(2026-11-16) ran the version of that day of all of them but `can_rx`, which
has no gate-level test; `i2c_master`'s timing has changed since
([release.md](release.md#firmware-changes-after-the-release)). Three more
changed on 2026-11-26 (`uart_rx_packed`, `uart_rx_capture`,
`uart_rx_capture_peer`: a start-bit check) and have model and RTL-simulation
evidence only. Their FPGA
results apply to them only after a rerun; the
[firmware table](verification.md#what-runs-on-it) and
[verification-story.md](verification-story.md) say which run used which
version. The 22-word SWD probe (`firmware/swd_probe.pasm`) was later verified on model, 50 MHz RTL, functional GL, and `ttihp27a-rel1` slow-corner SDF ([swd-probe/README.md](swd-probe/README.md)); it has not run on the FPGA.

**Read next:** [status.md](status.md) and [verification.md](verification.md) for the full tables;
[guide.md](guide.md) maps each claim to the command that reproduces it;
[explain-wirelingo.md](explain-wirelingo.md) walks through the design for a
reader with no hardware background.
