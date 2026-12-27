# Physical Implementation, Timing & Electrical Limits (`v0.4`)

This document is the single authoritative record of Wirelingo `v0.4` (`0x50453304`) physical signoff, electrical margins, and measured boundaries on the pinned Tiny Tapeout `ttihp27a` flow. Machine-readable receipts live in [`evidence/v04-signoff-summary.json`](../evidence/v04-signoff-summary.json), [`evidence/v04-metrics.json`](../evidence/v04-metrics.json), [`evidence/v04-power-summary.json`](../evidence/v04-power-summary.json), and [`evidence/v04-release-layout.sha256`](../evidence/v04-release-layout.sha256).

> **Epistemic boundary:** Wirelingo has **not been fabricated**. Every number below is extracted OpenSTA, physical DRC/LVS/connectivity, static tile-level IR analysis, or Icarus Verilog digital SDF simulation — never silicon or board measurement.

---

## 1. Pinned Toolchain & Reproducible Artifacts

| Item | Exact pin / digest |
|---|---|
| Shuttle / PDK | Tiny Tapeout `ttihp27a` · `ihp-sg13cmos5l` (`IHP-Open-PDK` `e73adb4045731ddec21634146d536380057f6a26`) |
| Hardening tool | `LibreLane 3.1.0rc1` (`tt-gds-action` `715292c3`, `tt-support-tools` `a329b99e`), zero monkey patches |
| Submission packaging | The current workflows use the `ttihp27a` actions at `cb8b4224`. The custom GDS, precheck, docs and viewer action files are unchanged from `715292c3`. The original hardening toolchain above produced the released layout. |
| GDS (`gds/tt_um_josusanmartin_protoemu.gds`) | SHA-256 `747a797a…` · normalized (zeroed BGNLIB/BGNSTR timestamps) `572c9d3f…` |
| LEF (`lef/tt_um_josusanmartin_protoemu.lef`) | SHA-256 `8d579a7a…` |
| Gate netlist (`gds/tt_um_josusanmartin_protoemu.v`) | SHA-256 `f774452c…` |
| Reproducibility | 4 clean 80-stage local hardens reproduced every path slack identically (`+861.6 / +243.8 ps`); locked build vs portable `/pdk` build matched `107/118` stage views byte-for-byte (`11` timestamp-only) |
| Layout statistics | `1,724.16 × 710.64 µm` (8×4 tiles), `42,981` stdcells (`55.7%` stdcell / `61.1%` total util), `101,424` DEF instances, `2.588 m` wirelength, `333,795` vias, `3,959` clock sinks, `79` ICGs, `10` NDR clock trunks, `0` manual `LATE_CLOCK` buffers |

---

## 2. Extracted Static Timing Analysis (`50 MHz`)

All signoff numbers use post-route extracted nominal RC (`OpenROAD.RCX` + `OpenSTA`), **propagated** `clk` (`20.0 ns`) and `sck` (`20.0 ns`), `600 ps` input slew on both clocks, **`250 ps` setup and hold uncertainty**, and **5% timing derate** (`src/protoemu.sdc`):

| Corner | `clk` non-latch setup slack (`fmax`) | `clk` hold slack | `sck` setup slack | `sck` hold slack | Slew / Cap / Fanout / Antenna vio |
|---|---:|---:|---:|---:|---:|
| `nom_slow_1p08V_125C` | **`+861.595 ps`** (`52.26 MHz`) | `+910.967 ps` | `+2,754.320 ps` | `+1,152.466 ps` | `0 / 0 / 0 / 0` |
| `nom_typ_1p20V_25C` | **`+5,857.607 ps`** (`83.60 MHz`) | `+491.002 ps` | `+3,438.423 ps` | `+623.165 ps` | `0 / 0 / 0 / 0` |
| `nom_fast_1p32V_m40C` | **`+5,865.141 ps`** (`127.75 MHz`) | **`+243.783 ps`** | `+3,866.374 ps` | `+320.128 ps` | `0 / 0 / 0 / 0` |

The [raw LibreLane metrics](../evidence/v04-metrics.json) report `timing__setup__ws = 0` in all three nominal corners. They include the FIFO latch endpoints. A latch that borrows time reports zero setup slack. Its remaining borrowing allowance is given below. The table uses the [per-clock timing summary](../evidence/v04-signoff-summary.json) for non-latch setup. OpenSTA computes `fmax` separately from its minimum-period report for each clock. Use the 50 MHz constraints and interface budgets when designing a system.

- **Worst slow setup path:** `SRAM bank 1 A_DOUT[29] → _52066_/D` (architecturally shared `PIN_OUT[14]`, `UO6` in single-SPI mode, `pe_chip.sv:114,213`), `+861.595 ps` slack (`0` setup violations across all `2,428 + 141` data endpoints).
- **Worst fast hold path:** `+243.783 ps` (`0` endpoints below `200 ps`).
- **FIFO latch time-borrowing:** All `1,536` `dlhq` latches retain `≥ 8.803 ns` of remaining slow-corner latch allowance (`used_max = 0.917 ns`).
- **Clock-input slew boundary:** At `2.0 ns` external clock input slew, slow setup remains `+843 ps`. At `2.5 ns` input slew, three clock-tree slew violations appear — **do not rate above `2.0 ns` input slew**.
- **Exploratory global wire R/C sensitivity:** Across 12 exploratory `±10%` global wire R/C STA perturbations (not characterized foundry corners), worst `clk` setup stays `+358.1 ps` and worst fast hold stays `+229.0 ps`.
- **Upstream LibreLane `3.1.0rc1` reporting typo:** In the pinned image's `librelane/scripts/openroad/sta/corner.tcl` (`a581f3f8:378–379`), `is_virtual` is printed where `is_propagated` is intended, causing raw `63-*/nom_*/clock.rpt` to display `Virtual: yes, Propagated: no`. All three `unpropagated.rpt` files are **0 bytes**, and direct OpenSTA object queries on the extracted netlist confirm `is_virtual = 0, is_propagated = 1` with real clock-tree insertion delays for both `clk` and `sck`. Raw upstream reports are left unmodified.

---

## 3. Matched RTL vs. Flow Ablation (`v0.4` vs. `rel1`)

To separate the `v0.4` RTL changes from the LibreLane `3.1.0rc1` flow upgrade, the prior `rel1` (`0x50453303`) RTL was run through the identical 293-file `v0.4` `3.1.0rc1` recipe (differing only in the four RTL files):

| Build (same `rc1` + `e73adb40` + `600 ps` / `250 ps` audit) | CTS spacing | Slow setup (`50 MHz`) | Failing slow endpoints | Fast hold | Slow OD reset HIGH pulse |
|---|---|---:|---:|---:|---:|
| `rel1` (`0x50453303`) on `v0.4` recipe | `240 µm` | Stopped at stage 38 (`clknet_0_ui_in[6]` = 32 loads > 8 limit) | — | — | — |
| `rel1` (`0x50453303`) retuned (`control-120`) | `120 µm` | **`-2,117.3 ps`** (`SRAM0 A_DOUT[1] → pin_oe[21]`; `-2,110.7 ps` native) | `222` (incl. all 32 `pin_oe` + 32 `pin_out`) | `+253.5 ps` | Up to `806 ps` |
| `v0.4` (`0x50453304`) matched `120 µm` ablation | `120 µm` | **`52.39 MHz` Fmax** (`0` violations; byte-equal `resolved.json` `0d13333c`) | **`0`** | **`+228.5 ps`** (native) | **`0`** |
| **`v0.4` (`0x50453304`, shipping `candidate-locked`)** | **`240 µm` (stock)** | **`+861.6 ps`** (`SRAM1 A_DOUT[29] → PIN_OUT[14]`) | **`0`** | **`+243.8 ps`** | **`0 / 771` cases (`0 ps`)** |

The matched `120 µm` pair (byte-identical `resolved.json` `0d13333c`, differing only in the four RTL files) closes causality: the `> 3.0 ns` slow setup gain and zero OD reset glitch come directly from the four `v0.4` RTL changes rather than from upgrading to LibreLane `3.1.0rc1`.

---

## 4. Physical Signoff, Connectivity, Power & IR Sensitivity

- **DRC / LVS / TT Precheck:** `0` OpenROAD routing DRC, `0` antenna violations, `0` KLayout DRC errors across all `328` reported SG13CMOS5L rules, Netgen LVS **unique match**, and **10/10** local Tiny Tapeout precheck groups pass (`SG13CMOS5L DRC`, zero-area, pin, Verilog, manifest).
- **Magic extraction note:** Magic DRC is disabled (KLayout is the TT SG13CMOS5L signoff checker). Raw Magic extraction emits `142` overlap fragments whose polygon union equals the `50` SRAM `VPWR` / Metal4 LEF-abstraction crossings (`18/17/15` across the three banks, aligned to same-net `VDD!`/`VDDARRAY!` pins, with `≥ 260 nm` lateral clearance and zero Metal4/Via3 in the actual SRAM macro GDS bridge). **No raw Magic-clean claim is made.**
- **Independent drawn-GDS connectivity:** Geometry-only `M1–M4`/`Via1–3` and label-independent point-probing checks matched all `42,419` routed signal/clock nets, `135,282` DEF signal pins, `132` power rails, `202,852` standard-cell supply labels, and `312` SRAM supply labels (`0` opens/shorts; `9/9` deliberate SRAM pin swaps and short/open-via negative controls caught).
- **Post-route power (`63-openroad-stapostpnr/*/power.rpt`, vectorless):**
  - Slow: `14.02 mW` (`48.8 µW` leakage) · Typ: `17.47 mW` (`34.0 µW` leakage) · Fast: `22.20 mW` (`112.3 µW` leakage).
  - *Functional VCD comparison (50 MHz bridge traffic, 9,000 cycles, 127 pin edges, 27,000 enabled reads; zero-delay functional VCD, no hazard power or hardware claim):* `11.59 mW` (`v0.4`) vs `12.08 mW` (rebuilt `rel1`) / `12.91 mW` (archive `rel1`).
- **Static tile-only DC IR sensitivity (`17.47 mW` vectorless load — NOT package or full-chip signoff):**
  - Stock implicit supply: `0.255 mV` (`VDD`) / `0.287 mV` (`GND`)
  - Explicit dual-edge sources per M4 rail: `0.953 mV` / `0.950 mV`
  - One-sided M4 rail feed: `3.94 mV` / `3.88 mV`

---

## 5. Electrical & Interface Operating Boundaries

### Host SPI / QSPI external flight-time budget (`docs/isa.md §6.1`)
- The `50 MHz` STA constraint (`src/protoemu.sdc`) assumes **`2.0 ns` one-way transport (`4.0 ns` round trip)** and `1.0 ns` skew. At `0 ns` external flight, fast-corner output hold misses by `448 ps`; at `3.5 ns` one-way, slow output setup misses by `246 ps` (verified STA window `0.35–3.10 ns` one-way meets `>200 / >500 ps` goals).
- On extracted slow nominal RC (`600 ps` slew, `250 ps` uncertainty, 5% derate), worst MISO (`uo[4]`) launches at `10.000 ns` and arrives at `11.996 ns` (`≤ 2.00 ns` conservative provisional tile delay).
- Under Tiny Tapeout's illustrative `10 ns` external pad+mux round trip:
  - `48 MHz` SCK fails slow output setup (`-2.829 ns`); `38 MHz` misses (`-0.088 ns`); `37 MHz` clears (`+0.268 ns`).
  - At `24 MHz` SCK (`48 MHz` `clk`), `17.58 ns` is the **shifted read-data budget only** — total `SCK`-domain output setup (including `CS_n` quad-mux select `ui[7] → uo[4]`) has `+5.351 ns` margin (`~15.35 ns` aggregate limit), and the separate conservative `clk → sck` shared-pin budget has `+2.434 ns`. Keep `6 MHz` (`clk/8`) as the conservative board default until silicon pad delays are measured.
- **Host reset startup contract:** After `rst_n` release with `CS_n` high, `rst_s` fills on rising edges `1–2`, `cs_s` on `3–5`, and `host_ready` asserts after edge `6` (measured latest `host_ready` = `120.244 ns` typ at `50 MHz` in gate simulation; `1,158/1,158` timed reset/SPI sessions passed). External hosts must hold `CS_n` high for **at least 7 `clk` cycles** after `rst_n` rises.

### Open-drain reset safety & output skew
- **Async reset OD safety:** Across `771/771` timed gate sweeps (`257` release phases × 3 PVT, active FF async-clear delays enabled), `0` unintended HIGH pulses occur on open-drain `UIO[7:0]`, with max release `276 / 416 / 646 ps` (fast/typ/slow).
- **Simultaneous `SET` edge spread (`50 MHz`, 3-PVT per-bit SDF, `46,080/46,080` edges):**
  - Registered `UIO[7:0]`: **`69 / 109 / 160 ps`** (`UIO5/6`: **`21 / 31 / 41 ps`**)
  - Combinational `UO[6:0]`: `982 / 1,523 / 2,462 ps` · All 15 outputs combined: `1,826 / 2,826 / 4,537 ps`
- **LINE unit pin preference & release skew (`docs/isa.md §4.7`):**
  - **Prefer registered `UIO[7:0]` pairs** for LINE TX (`0` unintended command pulses across all UIO mappings; `UIO5/6` 50 MHz PRBS9 skew `61 / 51 / 31 ps` slow/typ/fast, max pulse width `≤ 10,061 ps` — a tested good pair, not claimed globally optimal). Legacy `UO0/1` (`pin 8`) fails the digital skew target at slow/typ (`11,773 / 11,173 ps`) and combinational `UO[6:0]` shows `18` unintended LOW command pulses (up to `2,180 ps` slow / `1,390 ps` typ) on LINE TX start/release; avoid `UO` for glitch-free LINE TX.
  - Releasing a high LINE pin onto background `PIN_OUT = 0` exhibits `85 / 125 / 194 ps` (fast/typ/slow) simulated DATA-before-OE command skew (`48/48` cases); preloading background `PIN_OUT` to match the final idle level eliminates it in `48/48` complementary cases.
- **Icarus SDF note:** Icarus Verilog 14 applies bit-0's delay edge direction to all 32 bits of an SRAM `A_DOUT` bus transition (verified experimentally on `293/439` transitions). Treat 3-corner SDF runs as **delayed functional verification only**; per-path extracted OpenSTA is authoritative for setup/hold timing.
