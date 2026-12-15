<h1 align="center">Wirelingo</h1>

<p align="center">
  A three-core programmable protocol emulator ASIC in 130 nm CMOS — with private SRAM per core, a timing-typed OCaml compiler, machine-checked Lean 4 proofs, and an offline browser studio.
</p>

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/"><strong>Launch Studio</strong></a>
  &nbsp;·&nbsp;
  <a href="https://josusanmartin.com/wirelingo/"><strong>Explore 3D Die</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/josusanmartin/wirelingo/releases/tag/v0.4.0">Release v0.4.0</a>
  &nbsp;·&nbsp;
  <a href="docs/info.md">Datasheet</a>
  &nbsp;·&nbsp;
  <a href="docs/isa.md">ISA Manual</a>
</p>

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/">
    <img src="docs/figures/v04-die-render.png" alt="Wirelingo v0.4 routed 8x4 silicon die layout on IHP SG13CMOS5L showing three 256x32 SRAM macros along the bottom" width="100%"/>
  </a>
</p>

<p align="center">
  <em>Routed 8×4 die (1.225 mm², IHP SG13CMOS5L) for Tiny Tapeout ttihp27a: 42,981 standard cells above three private 256×32 SRAM macros, closing 50 MHz (+861.6 ps slow setup, +243.8 ps fast hold) with stock clock synthesis and zero DRC or LVS errors.</em>
</p>

---

Most protocol chips hard-code UART, SPI, or I²C peripherals in Verilog. Wirelingo takes the opposite approach: zero target workload protocols are fixed in silicon. Three deterministic 32-bit timing cores share one die, each backed by its own private 256-word instruction SRAM, joinable latch FIFOs, hardware CRC, and cross-core signaling — allowing a host to capture an unseen wire protocol, compile a standalone state machine for it, hot-swap one core while the others stay on the wire, and disconnect.

Built for the [Jane Street Protocol Emulator ASIC Competition](https://blog.janestreet.com/protocol-emulator-asic-competition/) on Tiny Tapeout ttihp27a (ISA v0.4, chip ID 0x50453304). Wirelingo has not been fabricated yet; every timing, physical, and protocol result below comes from formal proofs, post-route static timing analysis, or digital gate-level simulation rather than measured silicon.

---

## Try the Entire Stack in Your Browser

Open [Wirelingo Studio](https://josusanmartin.com/wirelingo/studio/) online — or open [web/studio/index.html](web/studio/index.html) directly from disk with zero external network requests. The real OCaml timing-typed compiler, assembler, v0.4 three-core cycle simulator, and Pulse-Teach synthesizer run natively in the browser via a single 361 KB offline bundle, verified bit-for-bit against the Python reference across 95 firmware files and 95,703 relocated instruction words with zero mismatches.

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/studio/">
    <img src="docs/figures/studio-ide.png" alt="Wirelingo Studio showing the protocol assembly editor alongside the three-core logic analyzer waveform viewer" width="100%"/>
  </a>
</p>

<p align="center">
  <em>Wirelingo Studio running a live two-core UART loopback: click any cycle on the logic analyzer to inspect executing lines, registers, and drained RX FIFOs, or export 1 ps VCD traces and MicroPython bring-up loaders.</em>
</p>

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <a href="https://josusanmartin.com/wirelingo/studio/#wld">
        <img src="docs/figures/studio-wld.png" alt="Live OCaml timing-typed .wld compiler inside Wirelingo Studio verifying cycle budgets" width="100%"/>
      </a>
      <br/>
      <strong><a href="https://josusanmartin.com/wirelingo/studio/#wld">Live Timing-Typed Compiler</a></strong><br/>
      <em>Write readable protocol specs and check exact cycle budgets in the browser before touching assembly.</em>
    </td>
    <td width="50%" align="center" valign="top">
      <a href="https://josusanmartin.com/wirelingo/studio/#pulse">
        <img src="docs/figures/studio-pulse.png" alt="Interactive Pulse-Teach waveform sketchpad synthesizing standalone Core 1 firmware" width="100%"/>
      </a>
      <br/>
      <strong><a href="https://josusanmartin.com/wirelingo/studio/#pulse">Pulse-Teach Lab</a></strong><br/>
      <em>Drag pulse edges or test 64-bit seeds to synthesize standalone Core 1 responders and probe adversarial near-misses.</em>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center" valign="top">
      <a href="https://josusanmartin.com/wirelingo/studio/#recorded">
        <img src="docs/figures/studio-recorded.png" alt="Recorded post-layout v0.4 slow-corner SDF trace viewer and OpenSTA signoff receipts" width="100%"/>
      </a>
      <br/>
      <strong><a href="https://josusanmartin.com/wirelingo/studio/#recorded">Recorded Post-Layout SDF Traces</a></strong><br/>
      <em>Inspect immutable slow-corner waveforms captured from the shipping v0.4 gate-level netlist.</em>
    </td>
    <td width="50%" align="center" valign="top">
      <a href="https://josusanmartin.com/wirelingo/">
        <img src="docs/figures/die-floorplan-annotated.svg" alt="Annotated 8x4 floorplan showing three SRAM banks, routing stats, and 50 MHz signoff summary" width="100%"/>
      </a>
      <br/>
      <strong><a href="https://josusanmartin.com/wirelingo/">Floorplan &amp; Interactive 3D GDS</a></strong><br/>
      <em>Inspect all metal layers, 42,981 standard cells, and the three private SRAM banks in 3D WebGL.</em>
    </td>
  </tr>
</table>

---

## What the Chip Does

Every flagship demonstration runs identically across the Python and OCaml cycle models, locked SystemVerilog RTL, functional gate-level netlist, and all three corners (fast, typical, slow) of extracted post-layout SDF timing at 48 MHz.

### Learn an Unknown Protocol by Example

Feed an unseen pulse-coded sensor into Core 0. Wirelingo records raw pin transitions into its RX FIFO, infers timing acceptance windows, compiles a standalone 45-to-47-word Core 1 responder whose entire program is verified in Lean 4 on extracted RTL, and disconnects the host SPI port. Across the default suite and holdout seed 879826646236892377, Core 1 answers all 16 valid requests within 100 ps slow-corner SDF error (80 ps typical, 40 ps fast) and stays strictly silent on all 42 invalid, truncated, extra-pulse, and wrong-sensor probes.

<p align="center">
  <img src="docs/figures/pulse-teach-story.svg" alt="Pulse-Teach workflow: Core 0 captures an unknown sensor, host synthesizes Core 1 responder, valid requests pass and invalid probes stay silent" width="100%"/>
</p>

### Reprogram One Core Live Without Stalling the Others

Because each core fetches from its own private 256-word SRAM bank rather than a shared bus, the host can halt and reload Core 2 over SPI while Cores 0 and 1 stay on the wire uninterrupted. Across two live swaps (UART to a 77-word SAE J2716 SENT decoder and back to UART — 35 SPI frames, 91 uploaded words), Core 0 streams continuous 8N1 UART within 100 ps slow-corner SDF error (budget 10,416 ps) while Core 1 completes two I²C EEPROM reads with 0 ps clock cadence error across 72 overlapping edges.

<p align="center">
  <img src="docs/figures/live-reload.svg" alt="UART and I2C waveforms continuing undisturbed across two live SPI instruction reloads into Core 2" width="100%"/>
</p>

### Clone an I²C Bus and Survive Mid-Byte Wire Faults

Core 0 passively records 387 FIFO words from an active I²C bus; the host compiles a 67-word standalone target plus a 64-word data table into Core 1, removes the original EEPROM, and leaves SPI idle. Core 1 answers all 13 bus transactions at 400 kHz — pointer writes, multi-byte reads, wraparound, and address/write-protect NACKs — and recovers byte-for-byte from all 28 mid-address and mid-pointer repeated-START and STOP interruptions across RTL, functional gates, and all three SDF corners.

<details>
<summary>View the I²C capture-to-replay flow diagram and interactive demo viewers</summary>
<p align="center">
  <img src="docs/figures/i2c-snapshot.svg" alt="Autonomous I2C EEPROM capture and standalone Core 1 target replay" width="100%"/>
</p>
<p>
  Offline interactive viewers: <a href="docs/pulse-teach/index.html">Pulse-Teach Inspector</a> · <a href="docs/sent-fast/live-reload/index.html">Live-Reload Trace Viewer</a> · <a href="docs/i2c-autonomous/index.html">I²C Snapshot Inspector</a> · <a href="docs/demos.md">Full Reproduction Guide</a>.
</p>
</details>

### Beyond the Flagships: 96 Shipped Protocol Programs

The [firmware library](firmware/) ships 96 protocol programs covering USB low-speed and full-speed (48 MHz, concurrent SPI service verified in RTL and gate-level tests), 10BASE-T Ethernet (61 ps slow / 51 ps typical / 31 ps fast PRBS9 skew on registered pins UIO5/6), a 22-word ADIv5.2 ARM SWD debug probe, a three-core autonomous UART-to-SPI CRC firewall bridge, and all four timing-typed DSL examples (all 18 delayed 50 MHz three-corner SDF runs pass), alongside CAN, I²S, SPI, JTAG, 1-Wire, SENT, DShot, WS2812, DMX512, LIN, MDIO, PMBus, and QSFP stand-in firmware.

---

## Architecture & Why v0.4 Matters

<p align="center">
  <img src="docs/figures/architecture-8x4.svg" alt="Wirelingo 8x4 three-core microarchitecture showing three cores, three private SRAM banks, latch FIFOs, line unit, and host SPI bridge" width="100%"/>
</p>

Each core pairs a 16.8 fractional clock divider, four 16-bit registers, a 16-bit ALU, single-cycle table reads, joinable 8/16-word latch FIFOs, and a 1-to-32-bit retimed hardware CRC tap with qualified, timeout-bounded WAIT primitives (level, edge, or differential pair with an optional second-pin qualifier and 16-bit timeout). Eight virtual pins and eight cross-core flags connect all three cores without waking the host, while Core 0 adds a selectable NRZ, NRZI, and Manchester line unit with clock-data recovery.

Compared with RP2040 PIO, Wirelingo is neither faster in clock rate (50 MHz vs. 133 MHz) nor denser in code bytes (32-bit vs. 16-bit words). What changes is how much of a real protocol — framing, CRCs, address filtering, bus turnarounds, and mid-frame fault recovery — runs autonomously inside private 256-word banks without CPU intervention.

### Four Targeted RTL Changes in v0.4

Keeping instruction encodings completely compatible with v0.3, v0.4 changed four SystemVerilog files to solve real physical and electrical limits: trimming 24 unused output-enable flops to physical 8-bit PIN_OE, registering final open-drain and line outputs on the same clock edge with a raw-plus-synchronized reset clamp, simplifying the Core 0 line-unit RX funnel with clean guarded pin remaps, and retiring all 64 manual clock-skew buffers in favor of stock OpenROAD clock synthesis.

Running the previous v0.3 RTL through the exact same LibreLane 3.1.0rc1 and IHP PDK e73adb40 recipe proves the improvement comes directly from the RTL rather than the flow upgrade ([full ablation and electrical limits](docs/physical-limits.md)):

| Build (same 3.1.0rc1 flow, 600 ps slew, 250 ps setup & hold unc.) | Clock Tree | Slow Setup (50 MHz) | Failing Endpoints | Fast Hold | Slow OD Reset Glitch |
|---|---|---:|---:|---:|---:|
| Prior v0.3 RTL on v0.4 recipe (retuned 120 µm CTS) | 120 µm | −2,117.3 ps | 222 | +253.5 ps | Up to 806 ps |
| v0.4 RTL matched 120 µm control *(identical config)* | 120 µm | 52.39 MHz Fmax | 0 | +228.5 ps | 0 ps |
| **Shipping v0.4 RTL (stock 240 µm CTS, 0 manual skew)** | **240 µm** | **+861.6 ps (52.26 MHz)** | **0** | **+243.8 ps** | **0 of 771 cases** |

<details>
<summary>Inspect the 32-bit ISA bitfields, 24-pad pinout, and qualified WAIT timing waveforms</summary>

<p align="center">
  <img src="docs/figures/isa-bitfields.svg" alt="Wirelingo 32-bit fixed-width instruction encoding matrix" width="100%"/>
</p>
<p align="center">
  <img src="docs/figures/pinout-ttihp27a.svg" alt="Tiny Tapeout 8x4 24-pad pinout and single/quad SPI host multiplexing" width="100%"/>
</p>
<p align="center">
  <img src="docs/figures/wait-timing-waveforms.svg" alt="Cycle-exact timing waveforms for qualified edge WAIT, timeout WAIT, and quad-SPI framing" width="100%"/>
</p>
</details>

---

## Timing-Typed Compiler & Machine-Checked Proofs

Instead of counting delay slots by hand, protocols can be written in a small timing-typed language compiled by [wlcc](docs/dsl.md) (written in OCaml). The compiler allocates registers, rejects unbounded waits or implicit stalls with exact rational arithmetic, emits compact assembly, and generates machine-checked Lean 4 deadline certificates:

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

Every layer of the design — from cycle models and an independent Hardcaml RTL twin to SymbiYosys proofs, Lean 4 theorems, drawn-GDS connectivity, and three-corner SDF — is verified independently below an explicit unfabricated-silicon boundary:

<p align="center">
  <img src="docs/figures/verification-pyramid.svg" alt="Seven independent verification layers below an explicit unfabricated-silicon boundary" width="100%"/>
</p>

- **RTL, gate-level & mutation testing:** 33 top-level SPI tests pass on RTL, Tiny Tapeout Icarus 13 gate-level CI, and 3-corner vector and per-bit SRAM SDF (with 100 MHz overspeed negative controls), alongside 3,237 pytest checks, random 3-core lockstep, and 216 of 216 planted mutants killed.
- **Independent OCaml & Hardcaml v0.4 twin:** Complete Hardcaml RTL implementation of the v0.4 chip formally proved equivalent to shipping SystemVerilog via ABC and Yosys across both 3-core (10,748 cells, 2,344 flops) and 2-core (7,963 cells, 1,825 flops) builds with 20 of 20 planted faults caught, plus 95-file / 95,703-word Studio assembler parity.
- **SymbiYosys formal suite:** All 35 tasks (24 proofs and 11 covers across 11 suites) pass on locked v0.4 RTL — covering full 32-bit ISA equivalence, 3-core SRAM/pin isolation, top-level reset clamping, line-unit equivalence, chip MMIO, latch FIFOs, and the SPI host bridge — backed by 47 formal mutation checks (45 distinct edits).
- **Lean 4 & 9-of-9 RTL bridge:** 288 axiom-audited public theorems with zero admitted proofs (194 on standard Lean foundations, 94 via verified LRAT reflection), extracting all 9 locked RTL files into Lean 4 and cross-checking them with dual SMT solvers (Bitwuzla + Boolector, 32 of 32 UNSAT across 659 output vectors) and dual SystemVerilog frontends (Yosys vs. Slang, 13 of 13 targets equivalent).
- **Physical signoff & connectivity:** Zero OpenROAD route DRC, zero antenna violations, zero KLayout DRC errors across 328 rules, unique Netgen LVS match, 10 of 10 local Tiny Tapeout prechecks, and independent drawn-GDS verification of all 42,419 routed nets, 135,282 signal pins, and 203,164 supply labels across four reproducible 80-stage builds.

### Explicit Boundaries

- **Unfabricated silicon:** No pad capacitance, comparator, crystal, or physical board measurement exists yet; extracted OpenSTA is authoritative for setup/hold while Icarus SDF serves as delayed functional verification.
- **Clock & host SPI limits:** External clock slew is rated up to 2.0 ns (+843 ps slow setup). Under Tiny Tapeout's illustrative 10 ns external pad round-trip estimate, 48 MHz SPI misses setup while 37 MHz clears; keep 6 MHz as the conservative board default until silicon pads are measured, and hold chip-select high for at least 7 clock cycles after reset releases.
- **Line TX pins & external hardware:** Prefer registered UIO pairs (such as UIO5/6, 61 ps slow PRBS9 skew) for glitch-free line transmission; avoid combinational UO pins for high-speed line TX. USB and 10BASE-T TX require external passives or magnetics, and 10BASE-T RX requires an external comparator ([external hardware notes](docs/info.md#external-hardware)).
- **Magic & FPGA notes:** KLayout is the signoff DRC checker; raw Magic extraction emits 142 overlap fragments matching the 50 SRAM power-rail macro crossings (no raw Magic-clean claim). Kria KV260 FPGA scripts are updated for v0.4; earlier v0.2/v0.3 FPGA runs are never claimed as v0.4 board measurements.

---

## Reproducing Results Locally

**Prerequisites:** Python 3.11+, Make, Icarus Verilog (version 13 or newer, such as Tiny Tapeout 13.0-1 or 14, for delayed SDF), cocotb and pytest (`pip install -r test/requirements.txt pytest`), and Node.js (for Studio parity). Git is needed only for the repository path-hygiene test in the sanity command below (67 of 67 pass with Git; 66 of 67 without it) — the judge replay tool itself works directly from the [v0.4.0 source archive](https://github.com/josusanmartin/wirelingo/releases/tag/v0.4.0) without Git or GitHub authentication.

```bash
# Replay any flagship demo on pinned v0.4 RTL (works from a clone or release ZIP, no Git required):
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 --rtl --out /tmp/wl-pulse-rtl
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload-rtl
python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c-rtl

# Anonymous slow-corner SDF replay on the hash-checked v0.4 gate netlist (requires Icarus >= 13):
python3 docs/judge/fetch_pdk_models.py --out /tmp/wl-pdk
python3 docs/judge/fetch_sdf.py --corner slow --out /tmp/wl-slow.sdf   # also typ, fast
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --release-artifact gds/ --pdk-root /tmp/wl-pdk \
  --sdf /tmp/wl-slow.sdf --corner slow --out /tmp/wl-pulse-slow
```

```bash
# Fast offline sanity (32-file layout manifest, v0.4 contract, Studio parity, 33 top-level RTL tests):
sha256sum --strict -c evidence/v04-release-layout.sha256
PYTHONPATH=tools python3 -m pytest -q test/model/test_v04_contract.py test/model/test_v04_workflows.py test/model/test_home_paths.py test/model/test_tt_bringup_kit.py test/model/test_eth_checked.py
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
make -C test COCOTB_RESULTS_FILE=top.xml && python3 test/check_results.py test/top.xml 33
```

For post-fabrication board bring-up, [tools/micropython/tt_bringup_kit.py](tools/micropython/tt_bringup_kit.py) ([guide](tools/micropython/README.md)) provides a six-stage MicroPython/CPython hardware self-test covering chip ID and MMIO readback, a complementary 24,576-bit cross-bank SRAM pattern test via table reads, simultaneous three-core execution, hardware IEEE CRC-32, cross-core flags and virtual pins, and opt-in quad-SPI with guaranteed 1-bit recovery.

---

## Documentation

- [Tiny Tapeout Datasheet](docs/info.md) — Pinout, host SPI timing, and external hardware circuits
- [Architecture](docs/architecture.md) — Three-core system design, private SRAM banks, and v0.4 RTL changes
- [ISA v0.4 Specification](docs/isa.md) — Normative instruction set, register map, reset, and host-port contracts
- [Assembler](docs/asm.md) & [Timing-Typed DSL](docs/dsl.md) — Assembly syntax and the OCaml wlcc compiler
- [Reproducible Demonstrations](docs/demos.md) — Step-by-step guide for all three demos and line-coder modes
- [Physical Signoff & Electrical Limits](docs/physical-limits.md) — OpenSTA tables, v0.4 vs. v0.3 ablation, slew/SPI/skew limits, power, and IR sensitivity
- [Verification Stack](docs/verification.md), [SymbiYosys Matrix](formal/README.md) & [Lean 4 Bridge](formal/lean/README.md) — Proofs, mutation suites, and trusted computing base
- [AI Disclosure & Licensing](docs/ai-and-attribution.md) — Authorship, AI-assisted workflow disclosure, and Apache-2.0 license
