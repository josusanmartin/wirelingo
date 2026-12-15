<h1 align="center">Wirelingo</h1>

<p align="center">
  <strong>A 3-core, zero-fixed-protocol emulator ASIC in 130 nm CMOS — closing 50 MHz with +861.6 ps slow setup and +243.8 ps fast hold on stock CTS, backed by an OCaml timing-typed DSL compiler, a formally equivalent Hardcaml twin, 35/35 SymbiYosys proofs, a 288-theorem 9/9-RTL SV-to-Lean 4 stack, and a zero-CDN Browser Studio.</strong>
</p>

<p align="center">
  Entry for the <a href="https://blog.janestreet.com/protocol-emulator-asic-competition/">Jane Street Protocol Emulator ASIC Competition</a> · Tiny Tapeout <code>ttihp27a</code> (IHP SG13CMOS5L, 8×4 tiles) · ISA <code>v0.4</code> · Chip ID <code>0x50453304</code>
</p>

<p align="center">
  <strong><a href="https://josusanmartin.com/wirelingo/studio/">Launch Wirelingo Studio</a></strong> ·
  <strong><a href="https://josusanmartin.com/wirelingo/">Explore 3D GDS</a></strong> ·
  <a href="https://josusanmartin.com/wirelingo/studio/#wld">Live <code>.wld</code> Compiler</a> ·
  <a href="https://josusanmartin.com/wirelingo/studio/#pulse">Pulse-Teach Lab</a> ·
  <a href="https://josusanmartin.com/wirelingo/studio/#recorded">Recorded <code>v0.4</code> SDF Traces</a> ·
  <a href="https://github.com/josusanmartin/wirelingo/releases/tag/v0.4.0">Release <code>v0.4.0</code></a>
</p>

<p align="center">
  <a href="https://josusanmartin.com/wirelingo/">
    <img src="docs/figures/v04-layout.png" alt="Wirelingo v0.4 routed 8x4 ttihp27a GDS layout with three 256x32 SRAM macros" width="96%"/>
  </a>
</p>

| Die & SRAM | 50 MHz OpenSTA (`250 ps` unc.) | Physical Signoff | Formal RTL & Hardcaml | Lean 4 + SV Bridge | Browser Studio |
| :---: | :---: | :---: | :---: | :---: | :---: |
| **8×4 · 1.225 mm²**<br/>`3×256×32` private SRAM | **`+861.6 ps`** slow (`52.3 MHz`)<br/>**`+243.8 ps`** fast hold · `0` vio | **`0` DRC · `0` LVS · `0` Ant**<br/>`10/10` TT precheck · stock CTS | **`35/35` SBY** · **`47`** checks<br/>**`10,748`** Hardcaml equiv | **`288` theorems** · **`9/9`** RTL<br/>`0 sorry` · **`58/58`** SMT | **`361 KB`** OCaml/JS<br/>Zero CDNs · `file://` |

> **Epistemic boundary — read first:** Wirelingo (`tt_um_josusanmartin_protoemu`) has **not been fabricated yet**. Every number in this repository comes from machine-checked Lean 4 / SymbiYosys proofs, post-route extracted OpenSTA (`LibreLane 3.1.0rc1`, IHP Open PDK `e73adb40`), physical DRC/LVS/connectivity checks, or digital RTL/gate-level/SDF simulation — never measured silicon or board waveforms.

---

## Contents

[What Makes Wirelingo Stand Out](#what-makes-wirelingo-stand-out) ·
[What v0.4 Solved](#what-v04-solved-causal-ablation-vs-v03) ·
[Wirelingo Studio](#wirelingo-studio--try-the-entire-stack-in-30-seconds) ·
[Demonstrations & 3-PVT SDF](#demonstrations-on-locked-v04-rtl--3-pvt-sdf) ·
[OCaml DSL, Hardcaml & Lean 4](#ocaml-timing-typed-dsl-hardcaml-v04-twin--288-theorem-lean-4-stack) ·
[Architecture vs. RP2040 PIO](#architecture-design-choices--comparison-vs-rp2040-pio) ·
[Physical Layout & Signoff](#physical-layout-3d-gds--extracted-signoff) ·
[Verification & Limits](#verification-stack--explicit-boundaries) ·
[Quick Start & Judge Replay](#quick-start-anonymous-judge-replay--day-1-bring-up-kit) ·
[Docs & Repo Map](#documentation--repository-map)

---

## What Makes Wirelingo Stand Out

Most protocol-emulator ASICs hard-code a fixed list of peripherals in Verilog. Wirelingo takes the opposite approach: **zero target workload protocols are hard-coded in silicon** (only the SPI/QSPI host bridge and Core 0's selectable NRZ/NRZI/Manchester line coder are fixed logic). On one locked 8×4 chip, we built the complete vertical stack — silicon RTL, physical closure, timing-typed compiler, dual-RTL equivalence, machine-checked proofs, offline browser IDE, anonymous judge replay, and day-1 hardware BIST:

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>1. Teach an Unknown Protocol by Example</strong><br/>
      Feed an unseen pulse-coded sensor into Core 0 (<code>la_capture.pasm</code>). Software infers timing windows and compiles a standalone Core 1 responder (<code>45–47</code> words) whose <strong>whole program</strong> (idle qualification, mod-2<sup>16</sup> wraparound, strict silence on invalid inputs, and reply waveform) is checked in Lean 4 and lifted directly onto extracted <code>v0.4</code> RTL (<code>64/64</code> certs) — then host SPI goes idle. Default + holdout seed <code>879826646236892377</code> (&gt; 2<sup>53</sup>): <strong>16/16 valid replies</strong> (<code>≤ 100 / 80 / 40 ps</code> slow/typ/fast SDF error), <strong>42/42 invalid strictly silent</strong>.
      <br/><sub><a href="https://josusanmartin.com/wirelingo/studio/#pulse">Try in Studio →</a> · <a href="docs/demos.md#1-teach-change-refuse-docspulse-teach">docs/demos.md</a></sub>
    </td>
    <td width="50%" valign="top">
      <strong>2. Live Zero-Stall Core Hot-Swap Under Traffic</strong><br/>
      Because each core fetches from its own private <code>256×32</code> SRAM macro rather than a shared bus, the host halts and hot-swaps Core 2 over SPI (UART ↔ 77-word SAE J2716 SENT ↔ 14-word UART; <code>35</code> frames, <code>91</code> words) while Core 0 streams continuous 8N1 UART and Core 1 reads an I²C EEPROM undisturbed: <strong><code>0 ps</code> SCL cadence error</strong> (<code>61 + 11</code> overlapping edges) and <strong><code>≤ 100 / 80 / 40 ps</code> UART error</strong> (vs. <code>10,416 ps</code> budget) across all 3 PVT SDF corners.
      <br/><sub><a href="https://josusanmartin.com/wirelingo/studio/#recorded">Inspect SDF trace →</a> · <a href="docs/demos.md#2-live-core-hot-swap-under-traffic-docssent-fast">docs/demos.md</a></sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>3. Autonomous I²C Capture, Clone &amp; Fault Recovery</strong><br/>
      Core 0 passively records an I²C EEPROM exchange (<code>387</code> FIFO words); the host compiles a standalone <code>67w + 64w</code>-table target into Core 1, disconnects the EEPROM, and drops SPI idle. Core 1 answers all <strong>13/13</strong> 400 kHz transfers and recovers byte-for-byte from <strong>28/28</strong> mid-address and mid-pointer repeated-START/STOP wire interruptions across RTL, functional GL, and all 3 SDF corners.
      <br/><sub><a href="docs/i2c-autonomous/index.html">Offline Inspector</a> · <a href="docs/demos.md#3-autonomous-ic-capture--replay-docsi2c-autonomous">docs/demos.md</a></sub>
    </td>
    <td width="50%" valign="top">
      <strong>4. Timing-Typed OCaml DSL (<code>wlcc</code>) → Lean 4</strong><br/>
      Write readable protocol timing specs (<code>for 8 cycles</code>, <code>@budget frame == 72 cycles</code>) instead of hand-counting delay slots. <code>wlcc</code> allocates registers, rejects unbounded waits and implicit FIFO/LINE stalls with exact rational arithmetic, emits tight <code>2–24</code>-word <code>.pasm</code> (<code>uart_tx</code>, <code>spi_master</code>, <code>ws2812</code>, <code>dshot600</code>), and emits <strong>Lean 4 <code>CERT</code> / <code>PHASE_CERT</code> proofs</strong> (<strong>6/6 <code>ACCEPT</code></strong>, verified at 50 MHz across 3-PVT <code>v0.4</code> SDF).
      <br/><sub><a href="https://josusanmartin.com/wirelingo/studio/#wld">Compile in browser →</a> · <a href="docs/dsl.md">docs/dsl.md</a></sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>5. Clean 50 MHz Physical Margin &amp; Zero-Glitch OD Reset</strong><br/>
      Four surgical <code>v0.4</code> RTL improvements lifted 50 MHz slow-corner setup to <strong><code>+861.6 ps</code></strong> (<code>52.26 MHz</code>) and fast hold to <strong><code>+243.8 ps</code></strong> under a tightened <code>600 ps</code> slew / <code>250 ps</code> setup+hold uncertainty audit — retiring all <code>64</code> manual <code>LATE_CLOCK</code> buffers in favor of stock CTS — while eliminating open-drain async reset HIGH pulses (<strong><code>0/771</code></strong> cases across 3 PVT, vs. <code>1,761 ps</code> in <code>v0.3</code>) and cutting simultaneous <code>UIO[7:0]</code> edge spread to <strong><code>69 / 109 / 160 ps</code></strong>.
      <br/><sub><a href="docs/physical-limits.md">docs/physical-limits.md</a> · <a href="https://josusanmartin.com/wirelingo/">3D GDS ↗</a></sub>
    </td>
    <td width="50%" valign="top">
      <strong>6. Unified Zero-CDN OCaml/JS Browser Studio</strong><br/>
      The <em>real</em> OCaml compiler (<code>wlcc</code>), assembler, <code>v0.4</code> cycle-exact 3-core simulator (<code>0x50453304</code>), and Pulse-Teach synthesizer compiled via <code>js_of_ocaml</code> into a single <code>361 KB</code> offline bundle (<code>file://</code>, zero external requests). Verified bit-for-bit against Python across <strong>95 firmware files / 373 define sets / 95,703 relocated words (0 mismatches)</strong>, with <code>1 ps</code> <code>.vcd</code> export, MicroPython export, and immutable <code>v0.4</code> slow-SDF trace viewers.
      <br/><sub><a href="https://josusanmartin.com/wirelingo/studio/">Open live Studio →</a> · <a href="web/studio/index.html">web/studio/index.html</a></sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>7. Full-Stack Formal Proofs &amp; Hardcaml <code>v0.4</code> Twin</strong><br/>
      <strong>35/35 SymbiYosys tasks</strong> (<code>24</code> prove + <code>11</code> cover across <code>11</code> suites + <code>47</code> mutation checks / <code>45</code> distinct edits), a <strong>100% (9/9 locked <code>src/</code> files) SV→Lean 4 bridge</strong> (<strong>288</strong> audited theorems, <code>0 sorry</code>, <code>32/32</code> extraction SMT + <code>13/13</code> Yosys-vs-Slang frontend equiv = <code>58/58 UNSAT</code>), plus an independent <strong>Hardcaml <code>v0.4</code> RTL twin</strong> proved formally equivalent to shipping <code>src/</code> (<code>10,748/10,748</code> 3-core &amp; <code>7,963/7,963</code> 2-core cells, <code>20/20</code> mutants caught).
      <br/><sub><a href="docs/verification.md">docs/verification.md</a> · <a href="formal/README.md">formal/README.md</a> · <a href="formal/lean/README.md">Lean 4</a></sub>
    </td>
    <td width="50%" valign="top">
      <strong>8. 96 Shipped Firmwares, 3-PVT SDF &amp; Day-1 Bring-Up Kit</strong><br/>
      <code>firmware/</code> ships <strong>96 <code>.pasm</code> programs</strong> (USB LS/FS, 10BASE-T Ethernet on registered <code>UIO5/6</code> at <code>61 ps</code> slow skew, ADIv5.2 ARM SWD, autonomous 3-core bridge, I²C, SPI, UART, CAN, I²S, JTAG, 1-Wire, SENT, DShot, DMX512, WS2812, LIN, MDIO, PMBus, QSFP), verified with <code>99/99</code> vector + <code>99/99</code> per-bit SRAM SDF, <code>1,158/1,158</code> host reset sessions, <code>792/792</code> quad-SPI readback sweeps, and a 6-stage MicroPython <strong>24,576-bit SRAM BIST</strong> kit.
      <br/><sub><a href="firmware/">firmware/</a> · <a href="tools/micropython/README.md">Day-1 BIST Kit</a></sub>
    </td>
  </tr>
</table>

---

## What `v0.4` Solved (Causal Ablation vs. `v0.3`)

Keeping instruction encodings 100% compatible, `v0.4` (`0x50453304`) made four targeted RTL improvements across `src/{project.v,pe_chip.sv,pe_core.sv,pe_line.sv}` ([docs/architecture.md](docs/architecture.md)):

1. **Physical 8-bit `PIN_OE[7:0]`** (retaining full 32-bit `PIN_OUT[31:0]`): trimmed 24 dead `pin_oe[31:8]` flops on output-only/input/virtual pins, removing the `SRAM0 → pin_oe[21..23]` bottleneck.
2. **Same-cycle registered `pad_out[7:0]` / `pad_oe[7:0]` + raw+sync reset clamp (`uio_oe = chip_oe & {8{rst_n && rstn}}`):** zero added pin latency, **`0/771`** open-drain async reset HIGH pulses across 3 PVT (with active FF clear arcs enabled), and `69 / 109 / 160 ps` (fast/typ/slow) simultaneous `UIO[7:0]` edge spread (`21 / 31 / 41 ps` on `UIO5/6`).
3. **Direct `pe_line → pe_core` raw RX funnel + guarded `RXP`/bypass remap:** dropped `line_in_shr` and added clean active-frame truncation + `LINESTAT[21:20]` (`RX_WAIT` / `RX_ABORT`) handshaking while preserving `rprev` across `EN=0`.
4. **Stock OpenROAD CTS (zero manual clock skew):** retired all `64` manually delayed `LATE_CLOCK` registers from `v0.3`.

To isolate RTL impact from the `LibreLane 3.1.0rc1` / PDK `e73adb40` flow upgrade, we ran the prior `rel1` (`0x50453303`) RTL through the exact same 293-file `3.1.0rc1` recipe (differing only in the 4 RTL files, [docs/physical-limits.md §3](docs/physical-limits.md#3-matched-rtl-vs-flow-ablation-v04-vs-rel1)):

| Build (same `rc1` + `e73adb40`, `600 ps` slew, `250 ps` setup+hold unc.) | CTS spacing | Slow setup (`50 MHz`) | Failing endpoints | Fast hold | Slow OD reset HIGH pulse |
|---|---|---:|---:|---:|---:|
| `rel1` (`0x50453303`) on `v0.4` recipe | `240 µm` | Stopped at stage 38 (`32` loads vs `8` limit) | — | — | — |
| `rel1` (`0x50453303`) retuned (`control-120`) | `120 µm` | **`-2,117.3 ps`** (`SRAM0 → pin_oe[21]`) | `222` | `+253.5 ps` | Up to `806 ps` |
| `v0.4` (`0x50453304`) matched `120 µm` ablation *(byte-equal `resolved.json`)* | `120 µm` | **`52.39 MHz` Fmax** (`0` vio) | **`0`** | `+228.5 ps` (native) | **`0`** |
| **`v0.4` (`0x50453304`, shipping `candidate-locked`)** | **`240 µm` (stock)** | **`+861.6 ps`** (`52.26 MHz`) | **`0`** | **`+243.8 ps`** | **`0 / 771` (`0 ps`)** |

The matched `120 µm` pair proves causality: the **`> 3.0 ns`** slow-setup gain and **`0/771`** OD reset cleanliness come directly from the four `v0.4` RTL changes.

---

## Wirelingo Studio — Try the Entire Stack in 30 Seconds

**[Launch Wirelingo Studio](https://josusanmartin.com/wirelingo/studio/)** — or open [`web/studio/index.html`](web/studio/index.html) offline directly via `file://` (zero CDNs, zero external fonts, zero `fetch()` calls). The `js_of_ocaml` bundle ([`web/studio/wirelingo_core.js`](web/studio/wirelingo_core.js), `361 KB`) runs the real OCaml `v0.4` assembler, `wlcc` compiler, 3-core simulator (`0x50453304`, 8-bit `PIN_OE`, `LINESTAT[21:20]`), and Pulse-Teach synthesizer, verified with **`0` mismatches** against Python across `95` firmware files / `373` define sets / `95,703` relocated words plus all `v0.4` runtime guards in CI.

**Four things you can try immediately in the browser:**
1. **Live re-simulation ([Studio IDE](https://josusanmartin.com/wirelingo/studio/)):** Edit the **TX FIFO words** (e.g. `0x48, 0x49, 0x21`) and press **`Ctrl+↵`** (`Cmd+↵` on macOS) — the 3-core logic analyzer updates live and **Core 1 RX** decodes `ASCII "HI!"`.
2. **Break a compile-time timing budget ([`.wld` Compiler](https://josusanmartin.com/wirelingo/studio/#wld)):** Change `for 8 cycles` to `for 9 cycles` in `uart_tx.wld` and watch `wlcc`'s rational `@budget` checker reject the timing violation immediately and fail-closed clear the simulator.
3. **Teach a custom pulse protocol ([Pulse-Teach Lab](https://josusanmartin.com/wirelingo/studio/#pulse)):** Drag any pulse edge or enter a 64-bit seed (`879826646236892377`), test against adversarial near-miss probes, inspect the synthesized Core 1 Bank-1 SRAM words, and click **Open in IDE →**.
4. **Inspect immutable `v0.4` SDF receipts & export artifacts ([Recorded Traces](https://josusanmartin.com/wirelingo/studio/#recorded)):** Inspect archived slow-corner SDF waveforms from shipping netlist `f774452c…`, export a full-resolution `1 ps` `.vcd` for GTKWave/Surfer, or export a MicroPython loader matching your core setup.

---

## Demonstrations on Locked `v0.4` RTL & 3-PVT SDF

All three flagship demos run identically across Python/OCaml models, 3-core `src/` RTL, functional gate-level netlist (`gds/tt_um_josusanmartin_protoemu.v`), and **all 3 corners (`fast`/`typ`/`slow`) of raw extracted `v0.4` OpenSTA SDF** at `48 MHz` (`20.834 ns`, `25/25` cases pass; [docs/demos.md](docs/demos.md)), plus `18/18` delayed `50 MHz` 3-PVT SDF runs covering ADIv5.2 SWD, the 3-core autonomous firewall bridge, and all four `wlcc` DSL protocols:

| # | Demonstration | Clock | Cores / Words | Locked `v0.4` 3-PVT SDF Result | Viewer & Docs |
|---:|---|---:|---:|---|---|
| **1** | **Teach, Change, Refuse (`pulse-teach`)** | `48 MHz` | C0 cap → C1 `47w`/`45w` | **`16/16` valid (`≤ 100/80/40 ps` err), `42/42` silent** *(incl. holdout `879826646236892377`: `8/8` valid, `18/18` silent; hosted TT13 CI byte-exact)* | [docs/pulse-teach/index.html](docs/pulse-teach/index.html) · [Studio `#pulse`](https://josusanmartin.com/wirelingo/studio/#pulse) |
| **2** | **Live Core-2 Hot-Swap (`live-reload`)** | `48 MHz` | 3 cores (`77w` SENT / `14w` UART) | **`0 ps` I²C SCL error** (`61+11` edges), **`≤ 100/80/40 ps` UART error** (`16+3` edges, budget `10,416 ps`), `0` stalls | [live-reload/index.html](docs/sent-fast/live-reload/index.html) · [Studio `#recorded`](https://josusanmartin.com/wirelingo/studio/#recorded) |
| **3** | **Autonomous I²C Clone (`i2c-autonomous`)** | `48 MHz` | C0 cap → C1 `67w + 64w` tbl | **`13/13` 400 kHz transfers + `28/28` mid-byte STOP/Sr recoveries** byte-exact with SPI idle | [docs/i2c-autonomous/index.html](docs/i2c-autonomous/index.html) · [Studio `#recorded`](https://josusanmartin.com/wirelingo/studio/#recorded) |
| **4** | **`wlcc` DSL, SWD Probe & 3-Core Bridge** | `50 MHz` | `2–24w` DSL · `22w` SWD · 3-core | **`18/18` delayed 50 MHz 3-PVT SDF PASS** (`uart_tx`, `spi_master`, `ws2812`, `dshot600`, `swd_probe`, autonomous bridge) | [docs/dsl.md](docs/dsl.md) · [`ocaml/dsl/examples/`](ocaml/dsl/examples/) |
| **5** | **Line-Coder Showcases (USB & 10BASE-T)** | `48 / 50 MHz` | Core 0 + `pe_line` | USB LS/FS concurrent SPI service verified in RTL/GL (`test_usb_concurrent_service`); 10BASE-T PRBS9 on registered **`UIO5/6`**: **`61/51/31 ps`** slow/typ/fast skew (`≤ 10,061 ps`) | [docs/demos.md](docs/demos.md#line-coder-showcases-usb--10base-t) · [docs/info.md](docs/info.md#external-hardware) |

<p align="center">
  <img src="docs/figures/pulse-teach-story.svg" alt="Pulse-Teach capture, synthesis, and strict refusal story on v0.4" width="96%"/>
</p>

<p align="center">
  <img src="docs/figures/live-reload.svg" alt="UART and I2C pin activity continuing uninterrupted during live Core 2 SPI hot-swap on v0.4" width="96%"/>
</p>

<details>
<summary>Autonomous I²C Capture &amp; Replay Diagram (<code>docs/figures/i2c-snapshot.svg</code>)</summary>
<p align="center">
  <img src="docs/figures/i2c-snapshot.svg" alt="Autonomous I2C EEPROM capture and standalone Core 1 target replay" width="96%"/>
</p>
</details>

---

## OCaml Timing-Typed DSL, Hardcaml `v0.4` Twin & 288-Theorem Lean 4 Stack

### 1. Timing-Typed Protocol Compiler (`wlcc`) in OCaml ([docs/dsl.md](docs/dsl.md))

Instead of counting `[delay]` slots and hand-allocating `r0..r3`, **`wlcc`** (`ocaml/dsl/`, `ocaml/bin/wlcc.ml`) compiles high-level timing-typed `.wld` protocol specs to tight `.pasm` (`≤ 256` words), statically verifies `@budget` constraints with exact rational arithmetic (rejecting unbounded waits, implicit FIFO/`LINE` stalls, computed jumps, and fractional-divider phase violations), and emits machine-checked Lean 4 certificates (`wlcc emit-cert --format lean`):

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

All four shipped `.wld` examples ([`uart_tx.wld`](ocaml/dsl/examples/uart_tx.wld) `4w`, [`spi_master.wld`](ocaml/dsl/examples/spi_master.wld) `2w`, [`ws2812.wld`](ocaml/dsl/examples/ws2812.wld) `4w`, [`dshot600.wld`](ocaml/dsl/examples/dshot600.wld) `24w`) pass `dune test`, dual-assembler parity (`wl_asm == tools/pe/asm.py`), live Lean 4 `protocol_cert_check` (**`6/6 ACCEPT`**, `4/4` tampered controls `REJECT`), 3-core RTL, and 50 MHz 3-PVT `v0.4` SDF.

### 2. Independent Hardcaml `v0.4` RTL Twin ([`ocaml/rtl/`](ocaml/rtl/))

An independent Hardcaml implementation of the complete `v0.4` chip (`ocaml/rtl/{project,pe_chip,pe_core,pe_line,pe_imem,pe_hostport,pe_fifos,pe_fifo,pe_cg}.ml`) is formally proved **`EQUIVALENT`** to shipping SystemVerilog `src/` via [`ocaml/formal/equiv_port.py`](ocaml/formal/equiv_port.py) (`ABC &cec` + `equiv_simple` + `dune test` 200k-cycle `pe_line` lockstep):

- **3-core `tapeout` (`0x50453304`):** `11/11` ports, `2,344/2,344` flops, `1,618/1,618` instances, **`10,748/10,748` cells proven (`0` unproven)**, **`10/10` planted mutants caught**.
- **2-core `fallback`:** `11/11` ports, `1,825/1,825` flops, `1,080/1,080` instances, **`7,963/7,963` cells proven (`0` unproven)**, **`10/10` planted mutants caught**.

*(SystemVerilog `src/` remains the shipping tape-out source.)*

### 3. Lean 4 Proofs & 9/9-RTL SV Bridge — 288 Audited Theorems, `0 sorry` ([formal/lean/README.md](formal/lean/README.md))

- **288 public audited theorems** across 21 Lean 4.28.0 theorem modules + 4 machine-extracted RTL modules (`-DwarningAsError=true`, **`0 sorryAx`**): **194** use strictly standard Lean foundations (`{propext, Classical.choice, Quot.sound}`) and **94** use `bv_decide` verified LRAT reflection (`Lean.ofReduceBool`, `Lean.trustCompiler`; CaDiCaL untrusted).
- **100% (`9/9` locked `v0.4` `src/` files) SV→Lean bridge (CI-enforced via `REQUIRE_RTL_BRIDGE_SMT=1`):** extracts `pe_core.sv` (`88×3 = 264` outs, full `2³²` ISA `v0.4`), `pe_chip.sv` (`102` outs, `ID = 0x50453304`, 8-bit `PIN_OE`, registered `pad_out`/`pad_oe`), `project.v` (`19` outs incl. raw+sync reset clamp `rtlTop_rst_clamp_safe`), `pe_imem.sv` (`46` outs, standard-axiom 3-bank isolation), `pe_hostport.sv` (`41` outs across 3 clock domains), `pe_line.sv` (`51` outs + in-Lean `line_k ≤ 32` discharge), and `pe_cg`/`pe_fifo`/`pe_fifos` (`46` outs). Cross-checked **`32/32 UNSAT`** (`659` output vectors against native Yosys `write_smt2` with adversarial `X`, `bitwuzla` + `boolector`) plus **`13/13` dual-frontend equivalence** (`read_verilog -sv` ≡ `read_slang`, `26/26 UNSAT` → **`58/58 UNSAT`** total).
- **Whole-program `pulse_teach`, `uart_tx`, 10 shipped protocols & Pareto frontier:** lifts `64/64` whole-program `pulse_teach` binaries and the standalone 256-byte `uart_tx` 8N1 waveform theorem directly onto unbounded multi-cycle traces of extracted `v0.4` RTL across all legal fractional dividers and all 256 phases, proves **20** mechanized 8×4 `ttihp27a` Pareto-frontier theorems (`Wirelingo/Pareto.lean`), and verifies **86** default certificate negative controls (+ **20** SV→Lean RTL mutant controls).

---

## Architecture, Design Choices & Comparison vs. RP2040 PIO

<p align="center">
  <img src="docs/figures/architecture-8x4.svg" alt="Wirelingo 8x4 Three-Core System Microarchitecture" width="96%"/>
</p>

**Key microarchitectural choices ([docs/architecture.md](docs/architecture.md), [docs/isa.md](docs/isa.md)):**
- **Private `256×32` SRAM macro per core (zero shared instruction bus):** Zero cross-core fetch stalls and live single-core hot-swapping over SPI while sibling cores run at wire speed.
- **Qualified, timeout-bounded `WAIT`:** Waits on level, rise, fall, edge, or differential pair with an optional second-pin qualifier and 16-bit timeout — eliminating busy-wait jitter and preventing wedged state machines on bus faults.
- **Autonomous protocol offload:** Joinable 8/16-word latch FIFOs (`79` ICGs chip-wide), a 1–32-bit retimed hardware CRC tap on shift paths, Core 0's selectable NRZ/NRZI/Manchester + CDR line unit, and `MOV OSR, [r0]` table reads for lookup tables and full SRAM BIST.
- **Zero-host inter-core fabric:** 8 virtual pins (`V0..V7`) and 8 cross-core flags (`F0..F7`) let all 3 cores form deterministic pipelines with host SPI idle.

| Dimension | RP2040 PIO Engine | Wirelingo (`v0.4`, 8×4 3-Core) |
|---|---|---|
| Program space | `32 × 16-bit` shared across 4 SMs | **`256 × 32-bit` private SRAM per core** (`768` words total) |
| `WAIT` primitives | Single pin or IRQ level; no timeout | Level / rise / fall / edge / diff + **2nd-pin qualifier + 16-bit timeout** |
| Registers & ALU | Two 32-bit counters (`X`, `Y`), 5-bit imm | **`4× 16-bit` regs (`R0–R3`), 16-bit ALU, `CMPW`, `TICKS`, `CALL/RET`, table read** |
| Protocol offload | Shift registers (`OSR` / `ISR`) | Shift regs + **1–32-bit HW CRC tap + Core 0 Line Unit (NRZ/NRZI/Manchester/CDR)** |
| Where PIO wins | **133 MHz, 16-bit code density, on-chip DMA** | 50 MHz, 32-bit instructions, external SPI/QSPI host |

Wirelingo is neither faster than PIO nor smaller in code bytes; what changes is **how much of a protocol** — framing, CRCs, arbitration, turnarounds, fault recovery — executes autonomously inside the engine without waking the host.

<details>
<summary>ISA <code>v0.4</code> 32-Bit Instruction Matrix, 24-Pad Pinout &amp; Qualified WAIT Timing Waveforms</summary>

<p align="center">
  <img src="docs/figures/isa-bitfields.svg" alt="Wirelingo 32-bit Fixed-Width Instruction Encoding Matrix" width="96%"/>
</p>

<p align="center">
  <img src="docs/figures/pinout-ttihp27a.svg" alt="Tiny Tapeout 8x4 24-Pad Pinout and Dual-Mode QSPI Multiplexing" width="96%"/>
</p>

<p align="center">
  <img src="docs/figures/wait-timing-waveforms.svg" alt="Cycle-exact timing waveforms: qualified edge WAIT, timeout WAIT, and Quad-SPI snap/commit/cancel" width="96%"/>
</p>
</details>

---

## Physical Layout, 3D GDS & Extracted Signoff

Hardened locally on the pinned Tiny Tapeout `ttihp27a` toolchain (`LibreLane 3.1.0rc1`, IHP Open PDK `e73adb40`, `tt-support-tools` `a329b99e`, `tt-gds-action` `715292c3`) with **zero monkey patches** and **zero manual clock skew**. Four clean 80-stage builds reproduced every path slack identically (`+861.6 / +243.8 ps`); the locked build and portable `/pdk` build matched `107/118` stage views byte-for-byte (`11` timestamp-only), and the hosted CI `custom_gds`, `precheck`, `gl_test`, and `viewer` pipeline verifies the committed `32`-file layout manifest fail-closed. **[Inspect interactively in 3D →](https://josusanmartin.com/wirelingo/)**

<p align="center">
  <img src="docs/figures/die-floorplan-annotated.svg" alt="Wirelingo v0.4 Routed Floorplan and Post-PnR Signoff Scoreboard" width="96%"/>
</p>

**Extracted post-route OpenSTA (`50 MHz`, propagated `clk` & `sck`, `600 ps` slew, `250 ps` setup & hold uncertainty, `5%` derate; [docs/physical-limits.md](docs/physical-limits.md)):**

| Corner (`20.0 ns`) | `clk` Setup (`fmax`) | `clk` Hold | `sck` Setup | `sck` Hold | Slew / Cap / Fanout / Ant | KLayout DRC / LVS |
|---|---:|---:|---:|---:|---:|---|
| `nom_slow_1p08V_125C` | **`+861.595 ps`** (`52.26 MHz`) | `+910.967 ps` | `+2,754.320 ps` | `+1,152.466 ps` | `0 / 0 / 0 / 0` | `0` (`328` rules) / Unique |
| `nom_typ_1p20V_25C` | **`+5,857.607 ps`** (`83.60 MHz`) | `+491.002 ps` | `+3,438.423 ps` | `+623.165 ps` | `0 / 0 / 0 / 0` | `0` (`328` rules) / Unique |
| `nom_fast_1p32V_m40C` | **`+5,865.141 ps`** (`127.75 MHz`) | **`+243.783 ps`** | `+3,866.374 ps` | `+320.128 ps` | `0 / 0 / 0 / 0` | `0` (`328` rules) / Unique |

<details>
<summary>Full Physical Metrics, Drawn-GDS Connectivity, Power &amp; Locked SHA-256 Digests</summary>

- **Die & cells:** `1,724.16 × 710.64 µm` (`1.225 mm²`, 8×4 tiles), `42,981` stdcells (`55.7%` stdcell / `61.1%` total util), `101,424` DEF instances, `2.588 m` wirelength, `333,795` vias, `3,959` clock sinks, `79` ICGs, `10` NDR clock trunks, `0` manual `LATE_CLOCK` buffers.
- **Worst slow setup path:** `SRAM bank 1 A_DOUT[29] → _52066_/D` (shared `PIN_OUT[14]`, `UO6` in single-SPI mode), `+861.595 ps`; all `1,536` FIFO `dlhq` latches retain `≥ 8.803 ns` remaining slow allowance.
- **Independent drawn-GDS connectivity:** Geometry-only `M1–M4`/`Via1–3` and label-independent point probing matched all `42,419` routed nets, `135,282` DEF signal pins, `132` rails, `202,852` stdcell supply labels, and `312` SRAM supply labels (`0` opens/shorts; `9/9` SRAM swap + short/open-via negatives caught).
- **Post-route power (`power.rpt`, vectorless):** `14.02 mW` slow (`48.8 µW` leak) · `17.47 mW` typ (`34.0 µW` leak) · `22.20 mW` fast (`112.3 µW` leak). Functional 50 MHz bridge VCD comparison: `11.59 mW` (`v0.4`) vs. `12.08 mW` (rebuilt `rel1`) / `12.91 mW` (archived `rel1`).
- **Locked `v0.4` artifact digests ([`evidence/v04-signoff-summary.json`](evidence/v04-signoff-summary.json)):**
  - GDS (`gds/tt_um_josusanmartin_protoemu.gds`): `747a797a757e9c4af77595420b54f5bb690d8bd2ba9cd1b0111d86117c3ba1e0` (normalized `572c9d3f…`)
  - LEF (`lef/tt_um_josusanmartin_protoemu.lef`): `8d579a7a1438bfd01d6c4dbc38104c268ccc91cc436c1a0c9f7163b5b07933d5`
  - Netlist (`gds/tt_um_josusanmartin_protoemu.v`): `f774452c498b90a61dd67ebaf09a1db813f0903bccd7c8feb2f1f0884c34f175`
  - Raw SDF archive (`wirelingo-v04-sdf.zip`, `6,892,426 B`): `2f61121779546438db65ccb0ec7a2a9541d793214f7af59801fca2297d8be624`
</details>

---

## Verification Stack & Explicit Boundaries

<p align="center">
  <img src="docs/figures/verification-pyramid.svg" alt="Seven Independent Verification Layers Below an Explicit Unfabricated-Silicon Boundary" width="96%"/>
</p>

| Layer | Result | Scope & Explicit Boundary |
|---|---|---|
| **L1 — RTL, Model & Mutants** | `33/33` top-level SPI tests (RTL & GL), `3,237` pytest checks, random 3-core RTL↔model lockstep, `216/216` mutants killed (`test/mutants.py`), `sigrok` protocol decodes | Digital simulation (Icarus Verilog + cocotb) & Python model (`tools/pe/`) |
| **L2 — Independent OCaml Stack** | `95/95` firmware parity (`373` configs, `95,703` relocated words, `0` mismatches), `wlcc` DSL (`6/6` Lean certs), `v0.4` Hardcaml RTL twin (`10,748` + `7,963` cells, `20/20` mutants), offline `361 KB` Browser Studio | Independent OCaml compiler/simulator/Hardcaml stack (`ocaml/`, `web/studio/`) |
| **L3 — SymbiYosys Formal** | **`35/35`** SBY tasks (`24` prove + `11` cover across `11` suites) + **`47`** formal mutation checks (`45` distinct edits: `20` high-ROI + `27` tier-2) | Proves full-ISA `core_isa`, 3-core `chip_isolation`, `top_wrapper` reset clamp, `line_equiv`, `chip_mmio`, `fifos`, `hostport_ref`, `pe_cg_equiv`; digital CDC abstraction |
| **L4 — Lean 4 + SV→Lean Bridge** | **`288`** audited theorems (`194` std + `94` LRAT, `0 sorry`) across **all `9/9`** locked `src/` files + **`32/32`** extraction SMT (`659` outs) + **`13/13`** Yosys-vs-Slang frontend equiv (`58/58 UNSAT`) | Removes Python extractors & single-parser risk from TCB; 3 vendor SRAM macros remain abstract banks; no analog/pad timing in Lean |
| **L5 — Physical DRC, LVS & Nets** | `0` route DRC, `0` antenna, `0` KLayout DRC (`328` rules), Netgen LVS unique, `10/10` local TT precheck, `42,419/42,419` drawn-GDS nets + `202,852` stdcell / `312` SRAM supply labels | Magic DRC disabled; raw Magic extraction notes `142` overlaps = `50` SRAM `VPWR` macro crossings (no raw Magic-clean claim); static tile-only IR sensitivity |
| **L6 — Extracted STA & 3-PVT SDF** | `+861.6 ps` slow / `+243.8 ps` fast hold (`50 MHz`), `33/33` TT13 GL CI, `99/99` vector + `99/99` per-bit SRAM SDF (+ `100 MHz` overspeed negatives), `771/771` OD reset (`0` HIGH), `1,158/1,158` host reset, `66,072/66,072` CDC trials, `792/792` quad-SPI (`48/48` late controls caught), `25/25` demos, `18/18` 50 MHz SWD/bridge/DSL | Extracted OpenSTA is authoritative for setup/hold; Icarus SDF is delayed functional verification only (Icarus 14 merges multi-bit SRAM `A_DOUT` delays onto bit 0, cross-checked via per-bit SRAM SDF) |

**Explicit operating limits ([docs/physical-limits.md §5](docs/physical-limits.md#5-electrical--interface-operating-boundaries)):**
- **Not fabricated:** No pad capacitance, external comparator, crystal, or silicon measurement exists yet.
- **Clock input slew:** Rated to **`≤ 2.0 ns`** (`+843 ps` slow setup); at `2.5 ns`, three clock-tree slew violations appear.
- **Host SPI / QSPI external flight time:** `50 MHz` STA budgets `2.0 ns` one-way transport (`0.35–3.10 ns` verified STA window); under Tiny Tapeout's illustrative `10 ns` external pad+mux round trip, `48 MHz` SCK misses setup (`-2.829 ns`), `37 MHz` clears (`+0.268 ns`), and **`6 MHz` (`clk/8`)** remains the conservative board default until silicon pads are measured. Hold `CS_n` high for **`≥ 7 clk` cycles** after `rst_n` rises.
- **LINE TX pin preference:** Use registered **`UIO[7:0]`** pairs (`UIO5/6` tested at `61/51/31 ps` slow/typ/fast PRBS9 skew, `0` unintended command pulses); avoid combinational `UO[6:0]` for glitch-free LINE TX (shows unintended narrow LOW pulses on LINE start/release). Preload background `PIN_OUT` to match the final idle level on LINE release.
- **External circuits & FPGA scope:** USB and 10BASE-T TX require external passives/magnetics, and 10BASE-T RX requires an unbuilt external comparator ([docs/info.md](docs/info.md#external-hardware)). Kria KV260 FPGA RTL/host scripts are updated for `v0.4` (`fpga/kv260/`); historical `v0.2`/`v0.3` FPGA bench runs are never claimed as `v0.4` board measurements.

---

## Quick Start, Anonymous Judge Replay & Day-1 Bring-Up Kit

**Prerequisites:** `Python 3.11+`, `make`, `iverilog` (Icarus Verilog ≥ 13, e.g. Tiny Tapeout `13.0-1` or `14`, for Step 3 delayed SDF `-ginterconnect`), `cocotb` + `pytest` (`pip install -r test/requirements.txt pytest`), and `node` (for `gate0_parity.py`). `git` is needed only for the `test_home_paths.py` repository hygiene check in Step 1 (`67/67` with `git`; `66/67` without it) — the judge replay CLI in Steps 2–3 runs directly from the [`v0.4.0`](https://github.com/josusanmartin/wirelingo/releases/tag/v0.4.0) Source ZIP without `git`.

**1. Fast offline sanity (32-file layout manifest, `v0.4` contract, workflows, Studio parity, 33/33 RTL suite):**
```bash
sha256sum --strict -c evidence/v04-release-layout.sha256
PYTHONPATH=tools python3 -m pytest -q test/model/test_v04_contract.py test/model/test_v04_workflows.py test/model/test_home_paths.py test/model/test_tt_bringup_kit.py test/model/test_eth_checked.py
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
make -C test COCOTB_RESULTS_FILE=top.xml && python3 test/check_results.py test/top.xml 33
```

**2. Replay any flagship demo on pinned RTL (works from a full clone, shallow clone, or `v0.4.0` ZIP without `git`):**
```bash
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 --rtl --out /tmp/wl-pulse-rtl
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload-rtl
python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c-rtl
```

**3. Anonymous delayed SDF replay on the hash-checked `v0.4` gate netlist (requires Icarus ≥ 13; no `gh auth` or `git` needed):**
```bash
python3 docs/judge/fetch_pdk_models.py --out /tmp/wl-pdk
python3 docs/judge/fetch_sdf.py --corner slow --out /tmp/wl-slow.sdf   # slow | typ | fast
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --release-artifact gds/ --pdk-root /tmp/wl-pdk \
  --sdf /tmp/wl-slow.sdf --corner slow --out /tmp/wl-pulse-slow
```

**Day-1 Tiny Tapeout Hardware Bring-Up & 24,576-bit SRAM BIST Kit:** Ready for post-fabrication board bring-up, [`tools/micropython/tt_bringup_kit.py`](tools/micropython/tt_bringup_kit.py) ([README](tools/micropython/README.md), `24/24` pytest checks in [`test/model/test_tt_bringup_kit.py`](test/model/test_tt_bringup_kit.py)) runs a 6-stage MicroPython/CPython BIST: (1) Chip ID `0x50453304` & MMIO readback, (2) complementary 24,576-bit (`3×256×32`) cross-bank SRAM pattern test via `MOV OSR, [r0]`, (3) simultaneous 3-core ALU + FIFO execution, (4) hardware IEEE CRC-32 (`0xCBF43926`), (5) cross-core `F0→F1→F2` & `V0..V7` handoff, and (6) opt-in Quad-SPI burst test with guaranteed `try/finally` 1-bit recovery.

---

## Documentation & Repository Map

- **[`docs/info.md`](docs/info.md)** — Tiny Tapeout project datasheet (pinout, SPI host port, external hardware).
- **[`docs/architecture.md`](docs/architecture.md)** — 3-core / 3-bank / FIFO / line-unit / host-SPI architecture and `v0.4` changes.
- **[`docs/isa.md`](docs/isa.md)** — Normative ISA `v0.4` specification, register map, reset/OD and host-port contracts.
- **[`docs/asm.md`](docs/asm.md)** & **[`docs/dsl.md`](docs/dsl.md)** — `.pasm` assembler and timing-typed `.wld` DSL (`wlcc`).
- **[`docs/demos.md`](docs/demos.md)** — Step-by-step reproduction guide for the three demonstrations and line-coder modes.
- **[`docs/verification.md`](docs/verification.md)**, **[`formal/README.md`](formal/README.md)** & **[`formal/lean/README.md`](formal/lean/README.md)** — Full verification stack, SymbiYosys matrix, and 288-theorem Lean 4 / SV bridge.
- **[`docs/physical-limits.md`](docs/physical-limits.md)** — Extracted STA, `v0.4` vs. `rel1` ablation, slew/hold/SPI budgets, reset & LINE skew limits, and IR/Magic audit.
- **[`docs/ai-and-attribution.md`](docs/ai-and-attribution.md)** — AI-use disclosure, authorship, and open-source attributions.

| Directory | Contents |
|---|---|
| [`src/`](src/) | Locked `v0.4` shipping SystemVerilog RTL (`9` synthesis modules + SDC/config) |
| [`gds/`](gds/) & [`lef/`](lef/) | Hardened `ttihp27a` `v0.4` GDS, LEF, and post-route gate-level netlist (`32/32` hash-locked) |
| [`ocaml/`](ocaml/) | OCaml timing-typed DSL (`wlcc`), assembler, cycle sim, `js_of_ocaml` Studio core, Hardcaml `v0.4` RTL & equiv |
| [`formal/`](formal/) | SymbiYosys proofs (`35/35` + `47` checks / `45` edits), netlist equiv, Lean 4 + 9/9-RTL SV bridge (`288` theorems) |
| [`web/studio/`](web/studio/) | Unified zero-CDN Browser Studio (`index.html`, `app.js`, `wirelingo_core.js`, `ttihp27a_evidence.js`) |
| [`firmware/`](firmware/) | `96` shipped `.pasm` protocol programs (USB, 10BASE-T, I²C, SPI, UART, SWD, CAN, I²S, SENT, DShot, WS2812, …) |
| [`tools/`](tools/) | Python reference cycle model (`pe/`), assembler, timing checker, `pulse_teach`, MicroPython Day-1 BIST kit |
| [`docs/judge/`](docs/judge/) | One-command `replay.py` (no `git` needed), anonymous `fetch_sdf.py` & `fetch_pdk_models.py`, `source-manifest.json` |
| [`evidence/`](evidence/) | Locked `v0.4` signoff summary, layout SHA-256 manifest, metrics, and power summary |
| [`fpga/kv260/`](fpga/kv260/) | Xilinx Kria KV260 FPGA build scripts and `v0.4` host harness |
