<p align="center">
  <img src="docs/figures/wordmark-banner.webp" alt="Wirelingo" width="100%"/>
</p>

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/lab/#fcs"><strong>Signal Lab</strong></a> ·
  <a href="https://josusanmartin.com/wirelingo/lab/build.html"><strong>Build a protocol</strong></a> ·
  <a href="https://josusanmartin.com/wirelingo/studio/"><strong>Studio</strong></a> ·
  <a href="https://josusanmartin.com/wirelingo/"><strong>3D Die</strong></a> ·
  <a href="docs/info.md">Datasheet</a> ·
  <a href="docs/isa.md">ISA Manual</a> ·
  <a href="https://github.com/josusanmartin/wirelingo/releases">Releases</a>
</p>

# Wirelingo v0.4.1 · Competition Edition

**[Teach the chip a new sensor protocol](https://josusanmartin.com/wirelingo/studio/#pulse)** in your browser. Choose **64-bit seeded suite**, enter your own seed or keep `879826646236892377`, then select **Capture & synthesize Core 1**. In the cycle model, Core 0 records pulse edges. Host software infers timing windows and loads a responder into Core 1. With the host disconnected, Core 1 answers valid requests and stays silent on malformed ones. Inspect the generated assembly or [replay the same seed on RTL](#quick-start).

**[Try 100 Mb/s RMII header matching](https://josusanmartin.com/wirelingo/lab/#fcs)** · [USB retry, clock by clock](https://josusanmartin.com/wirelingo/lab/#usb) · [Ten editable examples](https://josusanmartin.com/wirelingo/lab/build.html) · [Protocol guide](https://josusanmartin.com/wirelingo/lab/guide.html) · [Agent brief](docs/protocol-guide.md) · [Offline kit](https://josusanmartin.com/wirelingo/lab/Wirelingo.zip)

Wirelingo is a 130 nm protocol emulator ASIC for the [Jane Street Protocol Emulator ASIC Competition](https://blog.janestreet.com/protocol-emulator-asic-competition/) on Tiny Tapeout ttihp27a. Each of its three 32-bit timing cores has a private 256 × 32 SRAM bank. A host can replace one core’s firmware over SPI while the other two keep running. The v0.4.1 release retains the [v0.4 ISA](docs/isa.md) and the [same physical design](evidence/v04-release-layout.sha256) as v0.4.0.

- **Zero fixed target protocols** — [96 firmware programs](firmware/) across USB, 10BASE-T, I²C, ARM SWD, UART, SPI, CAN, I²S, SENT, DShot, and WS2812.
- **Live single-core hot-swap** — in three-corner delayed gate simulation, Core 2 reloaded over SPI while I²C clock cadence error stayed at 0 ps and UART edge error stayed within 100 ps ([demos](docs/demos.md)).
- **Autonomous I²C replay** — Core 0 records an EEPROM transaction. Host software builds a target from the captured bytes. Core 1 then serves reads on its own ([capture and replay](docs/demos.md#3-autonomous-ic-capture--replay-docsi2c-autonomous)).
- **Timing-typed OCaml compiler** — write readable cycle budgets in [wlcc](docs/dsl.md) and emit machine-checked Lean 4 deadline certificates.
- **Machine-checked RTL** — [288 Lean 4 theorems](formal/lean/README.md) across all 9 RTL files, [35 SymbiYosys tasks](formal/README.md), and a formally equivalent [Hardcaml twin](ocaml/rtl/).
- **50 MHz post-route closure** — +861.6 ps slow non-latch setup and +243.8 ps fast hold on stock clock synthesis, 0 DRC/LVS errors, 10/10 Tiny Tapeout precheck ([signoff & limits](docs/physical-limits.md)).

Wirelingo has not been fabricated yet. Results here come from software models, formal proofs, RTL and gate-level simulation, and post-route analysis.

## Signal Lab

**Can a corrupt Ethernet frame trigger a match?** In the [100 Mb/s RMII experiment](https://josusanmartin.com/wirelingo/lab/#fcs), an external PHY model supplies two bits per 50 MHz clock. The last field dibit arrives at T139. Core 0 raises HIT at T149, **200 ns later**. The first checksum bits arrive at T316. Flip one FCS bit and the early match still fires. Switch to the 10 Mb/s Manchester responder and it stays silent on the same damaged frame.

[![Signal Lab showing the 100 Mb/s Ethernet header match, firmware blocks and pin traces](docs/figures/signal-lab.jpg)](https://josusanmartin.com/wirelingo/lab/#fcs)

- [USB at 12 and 1.5 Mb/s](https://josusanmartin.com/wirelingo/lab/#usb) · Drop an ACK, change both inputs and inspect the branch that preserves the original report.
- [Three cores at once](https://josusanmartin.com/wirelingo/lab/#tri) · Watch SD, ARINC 429 and T-Format transactions overlap, then follow the state after a malformed word.
- [Physical layout](https://josusanmartin.com/wirelingo/lab/#die) · Separate three routing layers sampled from the released GDS and locate each SRAM bank.
- [Build your own protocol](https://josusanmartin.com/wirelingo/lab/build.html#uart_tx) · Choose **Shorten the bit**. The four-word UART still assembles. A second core now receives FC instead of A5. Select a cycle to see the sampled Core 0 PC and source line. Reset to restore the original timing.

The three SRAM outlines follow the released GDS in every view. Select a bank to see its address range and program size. Core blocks and paths are schematic. The lab replays digital RTL captures. Its editable UART runs the Studio cycle model. [Reproduce the experiments](web/lab/) or give the [implementation guide](docs/protocol-guide.md) to a coding agent. Run `python3 web/lab/check.py all` with pytest from this checkout to exercise the ten examples. The trace viewer identifies the original v0.4.0 hardware reference.

## Studio

[Download Studio](https://josusanmartin.com/wirelingo/lab/Wirelingo-Studio.zip) · [Download the complete offline kit](https://josusanmartin.com/wirelingo/lab/Wirelingo.zip)

Extract either ZIP and open `index.html`. Studio includes the IDE, analyzer, examples, recorded evidence and ISA manual. The full kit adds Signal Lab, Workbench and the guide. Both archives include `SHA256SUMS`.

The OCaml compiler, assembler, three-core cycle simulator, and Pulse-Teach synthesizer run locally in the browser using a 361 KB JavaScript bundle ([launch live](https://josusanmartin.com/wirelingo/studio/) or open [web/studio/index.html](web/studio/index.html) from disk with zero network requests), matching the Python reference across 95 firmware files and 95,703 relocated instruction words with zero mismatches. This comparison excludes the SWD probe, which has its own [target model tests](test/model/test_swd.py).

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/">
    <img src="docs/figures/studio-ide.png" alt="Wirelingo Studio editor and three-core logic analyzer" width="100%"/>
  </a>
</p>

Explore the [live timing-typed compiler](https://josusanmartin.com/wirelingo/studio/#wld), the interactive [Pulse-Teach lab](https://josusanmartin.com/wirelingo/studio/#pulse), or the [recorded post-layout slow-SDF traces](https://josusanmartin.com/wirelingo/studio/#recorded).

## Example

Rather than counting delay slots and allocating registers by hand, protocols can be written in [wlcc](docs/dsl.md). The compiler checks cycle budgets statically with exact rational arithmetic — rejecting unbounded waits or implicit FIFO stalls — emits compact assembly, and generates a Lean 4 proof certificate:

```text
protocol uart_tx {
    clk 50 MHz; clkdiv 2; bit 8 cycles; side_set 1 opt; shift_out right;
    pin tx = uo0; out_pins tx 1; side_pins tx;
}
loop {
    @point stop;  pull block side 1 for 8 cycles;
    @point start; drive tx = 0 for 8 cycles;
    repeat 8 { @point bit; shift_out 1 for 8 cycles; }
}
@budget frame: start.enter -> stop.enter == 72 cycles;
```

## Die & Signoff

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/">
    <img src="docs/figures/v04-die-render.png" alt="Routed 8x4 IHP SG13CMOS5L die layout with three 256x32 SRAM macros along the bottom" width="100%"/>
  </a>
</p>

Hardened on an 8×4 Tiny Tapeout tile (1.225 mm², IHP SG13CMOS5L, LibreLane 3.1.0rc1, PDK e73adb40) with 42,981 standard cells above three private 256×32 SRAM macros ([interactive 3D viewer](https://josusanmartin.com/wirelingo/)). Bidirectional pads use same-cycle registered output and output-enable flops with a reset clamp (0 driven-high open-drain commands in 771 simulated reset cases; 61 ps slow PRBS9 skew on UIO5/6).

| Corner (50 MHz, 250 ps unc.) | Core setup, excluding latches | Core hold | Host SCK (Setup / Hold) | DRC · LVS · Ant |
|---|---:|---:|---:|---|
| Slow (1.08 V, 125 °C) | +861.6 ps (52.3 MHz) | +911.0 ps | +2.75 ns / +1.15 ns | 0 · Unique · 0 |
| Typical (1.20 V, 25 °C) | +5.86 ns (83.6 MHz) | +491.0 ps | +3.44 ns / +0.62 ns | 0 · Unique · 0 |
| Fast (1.32 V, −40 °C) | +5.87 ns (127.8 MHz) | +243.8 ps | +3.87 ns / +0.32 ns | 0 · Unique · 0 |

The [raw metrics](evidence/v04-metrics.json) include time-borrowing FIFO latches, which report zero setup slack. The [per-clock results](evidence/v04-signoff-summary.json) above separate those latches. Parentheses show the clock-specific OpenSTA frequency estimate. The tile is constrained at 50 MHz.

Operating limits ([full electrical & physical analysis](docs/physical-limits.md)): external clock slew is rated to ≤ 2.0 ns; keep host SPI at 6 MHz by default on physical boards until external pad round-trip delay is measured (and hold chip-select high for ≥ 7 clocks after reset); prefer registered UIO pins over combinational UO pins for glitch-free line TX; USB and 10BASE-T require external passives/magnetics and an external RX comparator ([hardware notes](docs/info.md#external-hardware)).

## Quick Start

From a clone or the extracted **v0.4.1 Source code (zip)** on [GitHub Releases](https://github.com/josusanmartin/wirelingo/releases), run the commands below in the repository root. Use Python 3.11+, Make and Icarus Verilog (≥ 13 for delayed SDF). The replays work without Git. The additional checks in the second block require Node.js and a Git checkout for path hygiene.

```bash
python3 -m pip install -r test/requirements.txt

# Replay the three flagship demos on pinned RTL (no Git or PDK required):
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --seed 879826646236892377 --rtl --out /tmp/wl-pulse
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload
python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c

# Anonymous slow-corner SDF replay on the shipping gate netlist (Icarus >= 13):
python3 docs/judge/fetch_pdk_models.py --out /tmp/wl-pdk
python3 docs/judge/fetch_sdf.py --corner slow --out /tmp/wl-slow.sdf
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --release-artifact gds/ --pdk-root /tmp/wl-pdk \
  --sdf /tmp/wl-slow.sdf --corner slow --out /tmp/wl-pulse-slow
```

```bash
# Offline layout manifest, contract, Studio parity, and 33-test RTL suite:
sha256sum --strict -c evidence/v04-release-layout.sha256
PYTHONPATH=tools python3 -m pytest -q \
  test/model/test_v04_contract.py test/model/test_v04_workflows.py \
  test/model/test_home_paths.py test/model/test_tt_bringup_kit.py \
  test/model/test_eth_checked.py
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
make -C test COCOTB_RESULTS_FILE=top.xml && python3 test/check_results.py test/top.xml 33
```

## Navigating

- [src/](src/) — Locked SystemVerilog RTL (three cores, private SRAM wrapper, latch FIFOs, line unit, SPI/QSPI host bridge).
- [gds/](gds/) & [lef/](lef/) — Hardened 8×4 GDS, LEF, and post-route gate-level netlist ([manifest](evidence/v04-release-layout.sha256)).
- [ocaml/](ocaml/) — Timing-typed DSL compiler, assembler, cycle simulator, offline Studio core, and Hardcaml twin.
- [formal/](formal/) — [35 SymbiYosys tasks](formal/README.md), netlist equivalence, and the [288-theorem Lean 4 RTL bridge](formal/lean/README.md).
- [web/studio/](web/studio/) — Offline single-bundle browser IDE, logic analyzer, Pulse-Teach lab, and recorded SDF trace viewers.
- [firmware/](firmware/) — 96 protocol assembly programs across USB, Ethernet, I²C, SWD, UART, SPI, CAN, I²S, SENT, DShot, and WS2812.
- [tools/](tools/) — Python reference cycle model and the six-stage MicroPython [Day-1 bring-up & SRAM BIST kit](tools/micropython/README.md).
- [docs/](docs/) — [Datasheet](docs/info.md), [Architecture](docs/architecture.md), [ISA Manual](docs/isa.md), [Assembler](docs/asm.md), [DSL](docs/dsl.md), [Demos](docs/demos.md), [Physical Limits](docs/physical-limits.md), [Verification](docs/verification.md), and [AI & Attribution](docs/ai-and-attribution.md).
