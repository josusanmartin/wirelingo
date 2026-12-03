# A guide for reviewers

Wirelingo (`protoemu` in the code) is a protocol emulator built as **firmware on small bit-banging
cores**, not as fixed peripherals. This page maps each claim to its evidence
and the command that reproduces it. Setup is in the README and in
[verification.md](verification.md#verification-in-one-paragraph) (Python venv, OSS
CAD Suite).
To write and run a program of your own, start with [first-program.md](first-program.md).

## What is new

* **WAITs that can't hang and don't miss edges.** Any WAIT can time out
  (`i2c_master`: every SCL release, so a stuck bus can't hang the core). Edge
  WAITs are tracked every clock even when the core ticks slowly. A WAIT can be
  qualified by a second pin: `wait fall SDA if pin SCL == 1` is an I2C START
  detector in one instruction (`i2c_sniff`).
* **A CRC tap** fed by the shift registers checks USB CRC16, CAN CRC15 and PS/2
  parity in firmware.
* **A line unit** does line coding (NRZ, NRZI, Manchester), bit stuffing and
  clock recovery for core 0: USB low-speed fits on one core, and 10BASE-T
  receive works.
* **FIFO join** (from PIO) plus in-core preamble generation make 10BASE-T TX
  fit through the host port; the port itself is source-synchronous (SCK up to
  the core clock in RTL; through the pads see [isa.md](isa.md) §6.1, "Pad
  timing") with a quad mode: 193 Mbit/s payload in RTL simulation at a 50 MHz clock (SCK = clk).
* **Verification as part of the design:**
  * a cycle-accurate model is checked against the RTL every cycle on random
    programs, with required coverage goals;
  * formal proofs of the FIFOs, the host port (bus safety, and its protocol
    against a pin-level reference model), core invariants and the line unit;
  * mutation checks;
* firmware tested against independent device models.

The comparison is with the RP2040 PIO instruction engine, not with the whole
microcontroller or its dedicated USB peripheral. RP2040 has two PIO blocks,
each with four state machines and 32 shared instruction slots. Its WAIT
encoding selects one GPIO, mapped pin or IRQ level. Implementing a timeout
or second-pin qualification therefore needs additional program or host logic;
this is an inference from the encoding. See the
[RP2040 datasheet, chapter 3](https://datasheets.raspberrypi.com/rp2040/rp2040-datasheet.pdf).
No head-to-head hardware throughput benchmark has been performed.
A simulated head-to-head against the pico-examples PIO programs (UART, SPI,
I2C, with fault injection) and Pico-PIO-USB is in
[pio-comparison.md](pio-comparison.md), including where PIO is better.

| Dimension | RP2040 PIO engine | Wirelingo, the 3-core 8x4 release build |
|---|---|---|
| Program storage | 32 slots shared by four state machines per block | Three private 256-word banks |
| WAIT | GPIO/pin/IRQ level | Level/edge, optional second-pin qualifier and register timeout |
| FIFO transport | On-chip bus and DMA | External SPI; sustained board transport remains unmeasured |
| Protocol assistance | Shift registers and instruction sequencing | CRC tap and one shared line unit for core 0 |

Program sizes below come from the generated board bundle. They describe
occupancy, not a speed comparison:

| Demonstration | Instructions / cores | Evidence |
|---|---|---|
| UART over virtual pin 24 | TX 4 + RX 14 / two cores | Generated bundle loaded via RTL SPI; 53 bytes in 4.639 ms simulated, including a 187.5-us service stall (RTL, `test.py::test_generated_uart_virtual_loopback` with the 14-word RX: `evidence/model-usb-guard-20261104/rtl-test-module-c4003a2.log`) |
| USB without line unit | RX 143 + TX 56 / two cores | Concurrent SPI service, descriptors, errors, retries and bus reset |
| USB with line unit | 130 / core 0 | Same software service and end-to-end RTL checks; core 1 remains available |
| I2C master | 90 / one core | Device-model transactions and stuck-clock recovery |
| Pulse-teach (learn by example) | `la_capture` (18w) + compiled recognizer (45–47w) / two cores | Captures an unknown sensor exchange on Core 0 and synthesizes Core 1 firmware (`docs/pulse-teach.md`); verified on RTL and `ttihp27a` slow-corner SDF (default seed `20261126` and holdout seed `879826646236892377`) |
| Cold BMC-8 transponder | 93 + 48 = 141 / two cores | Unseen 250 kbit/s Bi-Phase Mark + CRC-8/SMBUS protocol authored by a fresh-context AI agent (`docs/cold-bmc8/README.md`); 12/12 pos + 8/8 silent on model, RTL, functional GL, and `ttihp27a` slow-corner SDF |

The UART test demonstrates two independent programs communicating internally.
The USB variants demonstrate moving bit coding between firmware and the line
unit while preserving the host application interface. Physical timing and
board measurements still need their own evidence.

### I2C controller presets at 48 MHz

Select `I2C_MASTER` for Standard-mode or `I2C_MASTER_400KHZ` for Fast-mode in
the generated MicroPython bundle. Both use SDA on `uio0` and SCL on `uio1`.
Assign both pads to core 0, release them in `PIN_OUT`, enable open drain, and
connect external pull-ups before starting the controller. Both presets take
the same FIFO commands and return the same reply format.

From a checkout, assemble for the Python host tools with
`pe.i2c_controller.assemble(400, sda=0, scl=1)`. To emit standalone source
with its project-clock divider, run
`PYTHONPATH=tools python -m pe.i2c_controller --rate 400`.

| Preset | SCL rate | Data bit, low + high | Clock divider | Timeout after an SCL release |
|---|---|---|---|---|
| `I2C_MASTER`, Standard-mode | 87.43 kHz | 4 + 5 ticks | 61 | 2.54 ms |
| `I2C_MASTER_400KHZ`, Fast-mode | 355.56 kHz | 5 + 4 ticks | 15 | 0.63 ms |

`--rate 100` and `--rate 400` name the mode, not the rate. Both dividers are
whole numbers, so each SCL period is a fixed number of project clocks: 549
and 135, which is 11.44 µs and 2.81 µs at exactly 48 MHz. Each high phase is
measured from the controller's own SCL read-back: it starts on the tick on
which the WAIT sees SCL high, not at the release. Each divider is the
smallest whole one that meets the rule below.

The table gives the shortest times at exactly 48 MHz on the cycle model
([test_i2c_presets.py](../test/model/test_i2c_presets.py)). "Stretched" is
the shortest over every release phase of a stretched clock, for every kind of
SCL release (write and read data and ACK clocks, repeated STARTs, STOPs),
measured from SCL's rise, less one clock: the model's bus changes on clock
edges, and a target can release SCL just before the synchroniser's capturing
edge ([isa.md §2](isa.md)). The top-level tests `test_i2c_master_100khz` and
`test_i2c_master_400khz` check the same images in RTL simulation, with and
without a stretching target.

| UM10204 minimum | Standard-mode | `I2C_MASTER` | Fast-mode | `I2C_MASTER_400KHZ` |
|---|---:|---:|---:|---:|
| SCL period | 10 µs | 11.44 µs | 2.5 µs | 2.81 µs |
| tLOW | 4.7 µs | 5.083 µs | 1.3 µs | 1.563 µs |
| tHIGH | 4.0 µs | 6.354 µs, stretched 5.125 µs | 0.6 µs | 1.25 µs, stretched 0.979 µs |
| tHD;STA | 4.0 µs | 5.083 µs | 0.6 µs | 1.25 µs |
| tSU;STA | 4.7 µs | 7.625 µs, stretched 6.396 µs | 0.6 µs | 1.563 µs, stretched 1.292 µs |
| tSU;STO | 4.0 µs | 6.354 µs, stretched 5.125 µs | 0.6 µs | 1.25 µs, stretched 0.979 µs |
| tBUF | 4.7 µs | 25.42 µs | 1.3 µs | 5.938 µs |
| tSU;DAT | 0.25 µs | 2.542 µs | 0.1 µs | 0.625 µs |

**The rule.** UM10204 measures these times from the 0.7·VDD point of a rising
SCL, and on a board SCL rises in up to 1000 ns (Standard-mode) or 300 ns
(Fast-mode). Every stretched interval above beats its minimum plus that rise
time by at least 50 ns. The closest are tHIGH and tSU;STO: by 125 ns at
Standard-mode and 79 ns at Fast-mode (tSU;STA: 696 ns and 392 ns). One
divider less fails: CLKDIV 60 leaves 42 ns and CLKDIV 14 leaves 17 ns. With
ideal edges the repeated-START setup exceeds its minimum by 2.9 µs and
0.96 µs, and each SCL period is at least 5 % over its minimum. These are
digital simulations. Rise and fall times on a board depend on the pull-ups
and the load.
[NXP UM10204, Table 11](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=44).

**The release's image was short of Standard-mode.** The `I2C_MASTER` image
shipped with the release (`2c97c15`) held START for 2.5 µs, below the
4.0 µs minimum, and its period was exactly 10 µs. After a stretched clock
its tHIGH fell to 3.79 µs, its repeated-START setup to 3.79 µs and its STOP
setup to 2.54 µs (the model's shortest less one clock, as above). These are
model measurements at CLKDIV 60 and 48 MHz. The
fix is in firmware alone: the chip needs no change
([release.md](release.md#firmware-changes-after-the-release)).

## Claims and evidence

The [live-reload demonstration](live-reload.md) shows reprogramming in
gate-level simulation of the 48 MHz release netlist: one core switches from
UART to SENT and back while the others keep UART and I2C running. It has the
archived pin traces and an RTL reproduction command.

| Claim | Evidence | Reproduce |
|---|---|---|
| The three-core RTL matches the cycle model in lockstep | Registers, WAIT trackers and FIFOs are compared every cycle during constrained-random programs, pin stimulus and host traffic. The test requires its coverage goals to be met. | [Reproduce three-core lockstep](#reproduce-three-core-lockstep) |
| The tests catch bugs | 419 mutation definitions in model, RTL, firmware, assembler, host driver and flow; the runner requires a passing baseline and an executed target-test failure; GitHub's `mutants` job killed 367 of 367 at `2c97c15`, `bc8882b` and `00cd1c6`, before 52 more were added ([records](../evidence/8x4-release-20261116/README.md)) | `python3 test/mutants.py` (use its recorded results for killed counts) |
| FIFOs (incl. join) are correct for all input sequences | k-induction against reference queues, depths 4 and 8 | `make -C formal fifos` |
| The host port is fast and safe | 193 Mbit/s simulated quad payload at SCK = clk = 50 MHz; phase/duty sweeps and reset aborts; formal bus safety | `cd test && make COCOTB_TEST_FILTER=test_host_port_fast`; `make -C formal hostport` |
| Protocols work through the real host port | RTL UART, SPI, I2C, concurrent USB service, full Ethernet RX frames and overflow recovery | `cd test && make` |
| The routed netlist does the same | Run fo6's final netlist passes all 29 top-level tests at gate level (functional; main suite 25, compiled PIO 2, Ethernet capture 2); with its SDF, a five-test subset passes at typ, slow and fast at 50 MHz and a control case fails at slow/100 MHz; the v2-feature set (fast SPI with `SYNC_BYPASS`, WAIT kind 7, CALL/RET at 50 MHz, full-speed USB at 48 MHz) and autonomous USB enumeration (low and full speed, 48 MHz) pass at all three corners. Hash-bound receipts for validation roots `00dfa75`, `4f5179d` and `5457d8e` (the certified software) ([release-evidence.md](release-evidence.md)). Those runs used the firmware of those roots: `uart_rx`, `i2c_master`, `can_rx` and `usb_enum` as changed by `fault-fixes` have not run on fo6's netlist. On the 3-core release netlist the release run (2026-11-16) ran the shipping firmware: `test/test.py` 30/30 functional, `uart_rx`, `i2c_master` and `usb_enum` included (`can_rx` has no gate-level test) ([records](../evidence/8x4-release-20261116/README.md)); `i2c_master` and `usb_enum_ep1` have changed since ([release.md](release.md#firmware-changes-after-the-release)) | `flow/release_evidence.py <run> --validation-commit <rev>`, or `flow/gl_test.sh <run>`; `flow/gl_sdf_test.sh <run> [v2\|v2long]` |
| USB device service, on two cores or one | Concurrent RTL service at 48 MHz; address changes, lost ACK, malformed PID/CRC/stuffing, duplicate OUT, interrupted SETUP and reset | `cd test && make COCOTB_TEST_FILTER=test_usb_concurrent_service`; model USB tests |
| Capture, understand, impersonate (reverse engineering) | core 0 captures a master and an EEPROM; the host decodes the transcript and register image; core 1 clones the EEPROM at the decoded address: same answers, same transcript; then a man in the middle changes a register. Capture timestamps within one 5-tick sample; sustained edge rate measured through the port | [reverse-engineering.md](reverse-engineering.md); `cd test && make COCOTB_TEST_FILTER=test_reverse_engineering`; `pytest test/model/test_reverse_engineering.py` |
| I2C can't hang | SCL stuck low at every one of 19 releases, plus before START | `pytest test/model/test_i2c_timeout.py` |
| 10BASE-T TX and RX | TX waveform decoded (Manchester, FCS, TP_IDL, link pulses), a 1518-byte frame streamed; RX from core 1's TX and from an external sender with jitter | `pytest test/model/test_eth10.py` |
| Match, then answer | A matching frame gets a fixed reply frame from core 0 alone, no host after loading: 0-1 clock after 96 bit times from the far end's last edge (bound from pe.timing, checked per reply), frames back to back, collisions (not handled: our reply goes out whole), link pulses. Model and RTL; no FPGA, cable or silicon | [eth10-reaction.md](eth10-reaction.md); `pytest test/model/test_eth10_reply.py`; `make -C test COCOTB_TEST_MODULES=test_eth_reply_rtl SIM_BUILD=sim_build/test_eth_reply_rtl` |
| A network station | ARP, ping and UDP echo read off the TD pads, on the model, and on RTL and fo6's netlist (functional) through the real host port; Linux's own stack pings the model through a TAP; carrier sense; the host port's rate limits. On the KV260 (RTL in FPGA fabric, 2026-11-03), one 64-byte frame at a time over signals inside the FPGA: ARP, ping and UDP echo answered, and Linux's own stack got 5 of 5 pings and a UDP echo. No cable, magnetics, pads or silicon yet | [eth10-network.md](eth10-network.md); [the FPGA run](../evidence/fabric-ping-20261103/README.md); `pytest test/model/test_eth_stack.py`; `make -C test COCOTB_TEST_MODULES=test_eth_stack_rtl SIM_BUILD=sim_build/eth_stack COCOTB_RESULTS_FILE=eth_stack.xml` |
| Host software works | the MicroPython driver and bring-up script, unmodified, against the model via an SPI port model, including the SPI master (modes 0-3, packed, preloaded) and UART capture helpers against pin-level devices; the PC reader of the UART-over-USB reports against the model's control transfers; the UART-over-USB pairs loaded by `bringup.usb_uart()` (RX on uio6) and read end to end by that reader with the host port idle. Not yet run on a demo board or a PC | `pytest test/model/test_micropython_driver.py test/model/test_micropython_spi_uart.py test/model/test_usb_uart_reports.py test/model/test_micropython_usb_uart.py` |
| Optional RP2 PIO/DMA transport | Compiled PIO instruction traces drive the ASIC SPI port; API/error-path tests use fakes; board rate and pad margin remain unmeasured | [board-transport.md](board-transport.md); `make -C test COCOTB_TEST_MODULES=test_pio SIM_BUILD=sim_build/pio COCOTB_RESULTS_FILE=pio.xml` |
| Finite Ethernet board capture | Actual capture driver over RTL/checkpoint GL SPI: 64/1518-byte frames, FCS failure and overflow cleanup; analog circuit remains unbuilt | [eth10-receiver.md](eth10-receiver.md); `make -C test COCOTB_TEST_MODULES=test_eth_service SIM_BUILD=sim_build/eth_service COCOTB_RESULTS_FILE=eth_service.xml` |
| Physical signoff, archived 2026-11-16 3-core 8x4 build (`2c97c15`, 48 MHz) | Superseded by the 50 MHz `ttihp27a` release (`158eb9d`, [records](../evidence/8x4-release-ttihp27a/README.md)). DRC/LVS/antenna clean, no slew or capacitance violation; at 48 MHz worst non-latch setup slack +0.4304 / +3.3180 / +3.9191 ns slow / typ / fast, hold at least +0.105 ns; 50 MHz missed at the slow corner (−0.4016 ns); the same netlist from four hardens; passed the release check on 2026-11-16 ([records](../evidence/8x4-release-20261116/README.md)) | `flow/harden.sh NAME` in a clean clone, then `flow/release_evidence.py RUN --validation-root S --slow-mhz 48 --require-nonlatch-floor 0.3 --expect S/evidence/8x4-release-expected.json` and `formal/equiv/equiv_check.sh --mutants` ([release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate)) |
| Physical signoff (historical) | Run fo6: DRC/LVS/antenna clean, setup met at 50 MHz (worst slow-corner flop or SRAM slack +0.010 ns; the demos run at 48 MHz) and hold met at all three corners, no slew, capacitance or fanout violation at any corner; `flow/release_check.py` passes with no waiver | `flow/harden.sh NAME`, then `python3 flow/signoff.py <run>/runs/wokwi` and `flow/release_check.py` ([release-evidence.md](release-evidence.md)) |
| The RTL runs on hardware | The v0.2 two-core RTL built for a Kria KV260 FPGA at 50 MHz (48 MHz for USB): firmware loading, UART across real pins, quad host port at 193.6 Mbit/s, most firmware including all post-freeze protocols against the other core or the FPGA's pattern generator, autonomous USB enumeration against a replayed host waveform. FPGA fabric, not the IHP netlist or its pads. `uart_rx`, `i2c_master`, `can_rx` and `usb_enum` ran there before `fault-fixes` changed them, and `uart_rx_packed`, `uart_rx_capture` and `uart_rx_capture_peer` before their start-bit check of 2026-11-26; they need a rerun. The 3-core v0.3 RTL that ships (with the CRC retime) has board smoke tests (2026-11-17, 50, 48 and 50 MHz with 12 mA pins: bring-up, CRC32 on all three cores, the quad host port at 199.9 Mbit/s, the call/la/spi/i2c demos against on-fabric far ends), no real far end yet | [fpga/kv260](../fpga/kv260/README.md) (needs the board) |
| Protocols added with the RTL frozen | 14 protocols in firmware after the freeze tag: static timing checker, pins-only models, sigrok decoders, RTL through the SPI port; the same 16 tests on fo6's gate-level netlist (functional 16/16; with SDF at typ 16/16, two after a 1 ns tolerance for sub-ns pad skew), KV260 | [post-freeze-protocols.md](post-freeze-protocols.md); `make -C test COCOTB_TEST_MODULES=test_post_freeze`; `flow/gl_module_test.py run <run> --validation-root .` |

| Pulse timestamps to the clock, intervals and drift against the chip's own clock | Every path of the firmware, every phase of both rollovers, known offset, jitter and drift, a missed pulse and a runt, on the model and on the RTL through the SPI port. RTL train at 70000 clocks, plus one 1 s interval run once (`PPS_LONG=1`); no UTC reference | [pps-capture.md](pps-capture.md); `pytest test/model/test_pps.py`; `make -C test COCOTB_TEST_MODULES=test_pps` |
| Existing firmware under wire faults | 576 seeded cases on the model: no hang, no needs-reset, six findings pinned with minimal cases, four of them fixed on `fault-fixes` (model and RTL tests) | [fault-testing.md](fault-testing.md); `pytest test/model/test_faults.py` |

(`pytest` = `PYTHONPATH=tools python -m pytest -q` from the repo root.)

### Reproduce three-core lockstep

This uses the submission CI configuration with three cores, three SRAM
banks and eight-word FIFOs. The constrained-random test uses 40 seeds
and 1,000 cycles per seed. Run from the repository root with Icarus,
GNU Make and cocotb on PATH. [CI configuration](../.github/workflows/test.yaml).

```sh
(
  set -e
  cd test
  unset LOCKSTEP_GOALS LOCKSTEP_SEED0
  LOCKSTEP_SEEDS=40 LOCKSTEP_CYCLES=1000 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \
    make TB=chip SIM=icarus GATES=no IMEM=sram FST=-none \
    COCOTB_TEST_MODULES=test_lockstep COCOTB_TEST_FILTER= COCOTB_TESTCASE= \
    COCOTB_RESULTS_FILE=lockstep_tapeout.xml
  python3 check_results.py lockstep_tapeout.xml "$(grep -c '^@cocotb.test()' test_lockstep.py)"
)
```

## Known limits

* Three cores on 8x4 at 48 MHz are the release build: a clean harden of the
  shipping commit `2c97c15` passed the release check on 2026-11-16 (STA,
  gate level, precheck and formal equivalence; not silicon;
  [records](../evidence/8x4-release-20261116/README.md)). Two cores on 8x4 are not a live
  option: the receipted 2-core build predates the CRC retime now in the
  RTL, and a 2-core harden of the current RTL misses 48 MHz at the slow
  corner by 0.433 ns ([records](../evidence/8x4-search-20261111/README.md)).
  Neither inherits the historical 6x4 fo6 release receipts. The release build
  misses 50 MHz at the slow corner by 0.40 ns (STA), and its +0.4304 ns at
  48 MHz belongs to its placement; see
  [physical.md](physical.md#the-3-core-release-candidate-2026-11-15).
* 10BASE-T RX needs the 50 MHz clock for 802.3's ±13.5 ns of jitter (the 3-core release build meets 50 MHz in STA at the typical and fast corners, not the slow one); at 40 MHz (12.5 ns half-cycles; every corner by inference from the 48 MHz STA, not timed separately) it tolerates ±12 ns (a one-off model sweep, not a regression test: 0/100 frames failed at ±12, 27/100 at ±13.5 with every edge at the extreme).
* USB has host-serviced examples and autonomous firmware. `usb_enum`
  handles endpoint 0 in core code; `usb_enum_ep1` adds interrupt IN endpoint
  1. Their tests and version-specific limits are in [usb-enumeration.md](usb-enumeration.md).
* Host link: 193 Mbit/s simulated payload (quad SPI, SDR, SCK = clk = 50 MHz,
  96.5 % of the wire rate); no sustained board measurement. STA at the
  tile's pins (not silicon) closes that SCK only while pads, pin mux and board
  add at most about 6.8 ns for SCK in plus data back, 3.4 ns each way if
  equal (3-core, GRT-estimated); nothing has
  measured them ([isa.md](isa.md) §6.1, "Pad timing"). Tiny Tapeout's
  estimate for this process is about 10 ns round trip through the pads and
  mux, with no silicon behind it; by that page's formula it bounds reads at
  about 38 MHz SCK, so plan on SCK = clk/2 for reads (writes are unaffected). DDR was evaluated
  and left out: words would arrive every 4 SCK,
  but the clock side needs about 6 cycles to commit a sent word and fetch the
  next, and it reads 2 words ahead, so full-rate DDR reads need a third read
  reservation per core (another FIFO read port: the kind of mux that cost 4 %
  of a core's wiring). Without it DDR reads run at about SCK = 33 MHz, 264
  Mbit/s, with half the timing window on TT's pads.
* CAN: frames with stuffing, CRC, arbitration, ACK and stuff-error detection;
  not a full controller (no error counters or bus-off).
* Protocol timing is checked in clock cycles against behavioural device models,
  not against electrical specifications.
* Gate-level simulation is functional (no SDF) in TT's CI. The SDF-annotated
  runs (Icarus, on the compute runner) have no setup/hold checks and cover only exercised paths, so
  delay validation needs STA.

## Where things are

The repository's layout (this table was the README's):

| Path | What |
|------|------|
| `docs/` | `release.md` (the release build), `summary.md` (two pages), `status.md` (status in detail), `line-unit-settings.md`, `isa.md` (spec), `asm.md` (assembler), `methodology.md` (AI-assisted design and verification), `verification.md`, `physical.md`, `info.md` (TT datasheet) |
| `src/` | RTL: `pe_core`, `pe_fifos`/`pe_fifo`, `pe_chip` (cores + IMEM + pins), `pe_imem`, `pe_hostport` (SPI, 1-bit or quad), TT top `project.v` |
| `tools/pe/` | `isa`, `asm` (assembler), `sim` (golden model), `host` (register writes), `modelhost`, `randprog`, USB/CAN helpers, `postfreeze` (host side and pins-only models of the post-freeze protocols) |
| `tools/micropython/` | demo-board driver and generated firmware bundle |
| `firmware/` | `.pasm` programs |
| `test/` | cocotb top-level and lockstep tests; `test/model/` pytest firmware tests |
| `formal/` | SymbiYosys proofs |
| `ocaml/` | the chip described in Hardcaml (`ocaml/rtl/`, a port of `src/`, proven equivalent to it), and the assembler, cycle model and host tools in OCaml ([hardcaml-port.md](hardcaml-port.md)) |
| `fpga/kv260/` | Kria KV260 build, app packaging, fabric SPI master and hardware bring-up tests |
| `flow/`, `librelane_plugin_protoemu.py` | hardening config generator, SRAM power stripes, experiment and GL scripts |

And in particular:

* [isa.md](isa.md): the spec.
* [verification.md](verification.md): the method, its limits, bugs found.
* [physical.md](physical.md): floorplan, routability, signoff.
* `firmware/`: one `.pasm` per protocol; each header documents its timing and
  host protocol.
