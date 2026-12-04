# Mechanized Lean 4 Pareto-Frontier Analysis (`8×4 ttihp27a`)

This document explains the formal Lean 4 design-space model in [`formal/lean/Wirelingo/Pareto.lean`](../formal/lean/Wirelingo/Pareto.lean) (audited by [`formal/lean/ParetoAudit.lean`](../formal/lean/ParetoAudit.lean)) and maps every integer constant in the proof directly to measured physical and static-timing receipts from Wirelingo's frozen `ttihp27a-rel1` layout.

> ### Explicit Scope & Non-Claims
>
> **What is proved:** Within an **explicit, receipt-calibrated physical and architectural feasibility model** (`Feasible8x4` and its pad-uncapped counterpart `Feasible8x4Uncapped`) of the Wirelingo ISA v0.3 core family on Tiny Tapeout `ttihp27a` (IHP SG13CMOS5L 130 nm, 8×4 tiles, `RM_IHPSG13_1P_256x32_c2_bm_bist` private instruction banks), Lean 4.28.0 machine-checks **20 theorems** (`0 sorry`, standard Lean foundations `{propext, Classical.choice, Quot.sound}` only) proving that:
> 1. Shipping `wirelingo_ttihp27a = (3 cores, 3 banks, 50 MHz, singleCycle = true)` is feasible and **strictly Pareto-dominates** all earlier hardened Wirelingo builds (`fo6`, `apbase`, `fallback-8x4`, and Nov 2026 `2c97c15`).
> 2. **No feasible design in `Feasible8x4` strictly Pareto-dominates `wirelingo_ttihp27a`** — and the same undominatedness holds in `Feasible8x4Uncapped`, even if Tiny Tapeout's I/O pads had infinite bandwidth (no `66 MHz` cap).
> 3. The exact Pareto frontier of `Feasible8x4` consists of **precisely two mutually incomparable points**: our frozen shipping single-cycle chip `(3, 3, 50, true)` and an idealized zero-area-overhead pipelined pad-cap point `(3, 3, 66, false)`. Moving off `(3, 3, 50, true)` inside this space is always a strict tradeoff, never a free lunch.
>
> **What is NOT claimed (explicitly outside the model):**
> - **Not global ASIC optimality:** This does **not** prove "no ASIC in the universe can beat Wirelingo." A different microarchitecture (e.g., smaller 16-bit RP2040-PIO-style state machines without 32-bit CRC/ALU/8-deep FIFOs, shared instruction memory without private per-core SRAM banks, or a stripped-down ISA omitting table reads and pin-owner routing) lies **outside** `Feasible8x4`.
> - **Not an unbreakable law of physics for single-cycle Fmax:** The single-cycle timing envelope `f_MHz × 199,313 ≤ 10,000,000` encodes the measured slow-corner critical path (`19.9313 ns`) of frozen `ttihp27a-rel1`. Because placement-to-placement variance is `~1.0 ns` ([`docs/physical.md`](physical.md)), another placement seed or a simplified single-cycle RTL could shift Fmax by ~0.5–2 MHz; conversely, closing `60 MHz` (`16.667 ns`, missed by `-3.976 ns` even on 2-core v0.2 in [`docs/8x4-study.md`](8x4-study.md)) requires pipelining fetch and decode (`singleCycle = false`).
> - **Not a fabricated-silicon measurement:** Nothing has been fabricated yet. The `66 MHz` Tiny Tapeout pad/mux ceiling is explicitly documented as an **unmeasured estimate** (originally SKY130 `sky130_ef_io_gpiov2_pad`, quoted in the competition FAQ for IHP with no silicon behind it; see [`docs/rules-check.md`](rules-check.md)). That is why `Pareto.lean` also proves `ttihp27a_pareto_undominated_uncapped` without relying on `66 MHz`.
> - **Not an evaluation of die-area minimization or excess slack margin:** Within Tiny Tapeout's fixed 8×4 tile allocation, `fo6` (`6×4`, 2 cores) and `fallback-8x4` (`8×4`, 2 cores, `+0.506 ns` slow slack) are strictly dominated on `(cores, sramBanks, effectivePinMHz, singleCycle, hasZeroHostLiveReload)`. If die area were minimized per tile or excess setup slack above 50 MHz were an objective, those points would trade core count for smaller tile area or extra slack.
> - **Future v0.4 silicon tradeoffs outside the frozen v0.3 model:** Post-freeze blind testing ([`docs/blind-test-2.md`](blind-test-2.md)) identified real architectural enhancements for a hypothetical future v0.4 tapeout that are outside this frozen-v0.3 parameterization — specifically: (1) background sticky-edge arming (`EDGE_STICKY`, hit by SDI-12 and PSI5 because an edge `WAIT` cannot stay armed while other instructions run), (2) direct core-to-core FIFO linking (`FIFO_LINK`, avoiding bit-serialization across `V0..V7` for high-throughput multi-core pipelines), and (3) firmware-writable `CRCCTRL` (so one core can alternate between width-1 parity and frame CRC without host intervention, noted across 9 blind-test protocols). Every one of those additions would contend with our `+68.7 ps` slow-corner setup margin and single-horizontal-layer Metal3 routing budget on `8×4`.

---

## 1. Exact Receipt-Grounded Constants (`Wirelingo/Pareto.lean`)

All arithmetic in [`formal/lean/Wirelingo/Pareto.lean`](../formal/lean/Wirelingo/Pareto.lean) uses exact natural numbers (`Nat`) scaled to nanometers (`nm`), square micrometers (`µm²`), tenths of a picosecond (`0.1 ps = 10⁻¹³ s`), integer `MHz`, and permille (`0.1%`), with **zero floating-point approximation**.

| Constant in `Pareto.lean` | Exact Value | Physical Meaning | Verbatim Repo Receipt |
|---|---:|---|---|
| `dieWidth8x4Nm` × `dieHeight8x4Nm` | `1,724,160` × `710,640` nm | `1,724.16 × 710.64 µm` 8×4 die | [`manual/floorplan_data.json`](../manual/floorplan_data.json) (`die_w_um`, `die_h_um`) |
| `dieWidth6x4Nm` | `1,289,280` nm | `1,289.28 µm` historical 6×4 die | [`flow/gen_config.py`](../flow/gen_config.py) (`TILES["6x4"]`) |
| `coreWidth8x4Nm` / `spreadRowWidth8x4Nm` | `1,718,400` / `1,715,520` nm | `1,718.40 µm` core box (`6×0.48 µm` L/R margin); `1,715.52 µm` `spread` row | [`src/config.json`](../src/config.json) & [`flow/gen_config.py`](../flow/gen_config.py) |
| `coreArea8x4Um2` | `1,208,170` µm² | 8×4 core area | [`trialB-metrics.json`](../evidence/8x4-release-20261116/trial-harden-20261126/trialB-metrics.json) (`design__core__area`) |
| `macroWidthNm` × `macroHeightNm` | `416,640` × `118,780` nm | Bare `RM_IHPSG13_1P_256x32_c2_bm_bist` macro (`416.64 × 118.78 µm`, `49,488 µm²`, 256×32 words) | [`manual/floorplan_data.json`](../manual/floorplan_data.json) (`macros[0..2]`) |
| `macroHorizHaloNm` / `macroVertHaloNm` | `2,000` / `480` nm | `2.0 µm` horiz halo per side (`420.64 µm` halo-inclusive width), `0.48 µm` vert | [`src/config.json`](../src/config.json) (`FP_MACRO_*_HALO`) |
| `minRoutableBottomChannelNm` | `100,000` nm | `100.00 µm` chosen min aggregate bottom-edge channel (3-bank model spare width = `465.60 µm`, measured inter-macro gap sum = `465.12 µm`; 4-bank model = `48.96 µm`, failed) | [`manual/floorplan_data.json`](../manual/floorplan_data.json) & [`docs/8x4-study.md`](8x4-study.md) (`grt4f2`) |
| `baseChipSynthUm2` / `perCoreSynthUm2` | `84,907` / `111,935` µm² | Shared chip synth (`308,777 - 2×111,935`) + marginal v0.3 core (`420,712 - 308,777`) | [`docs/8x4-study.md`](8x4-study.md) (v0.3 2-core & 3-core synth table) |
| `hardenedRatioPer10k` / `conservativeRatioPer10k` | `13,887` / `12,764` | `1.3887×` (`585,117 / 421,341` on `ttihp27a-rel1`) and `1.2764×` (`fo6`) | [`trialB-metrics.json`](../evidence/8x4-release-20261116/trial-harden-20261126/trialB-metrics.json) & [`docs/8x4-study.md`](8x4-study.md) |
| `measuredRel1StdcellUm2` / `measuredRel1MacrosUm2` | `585,117` / `148,465` µm² | `55.2%` stdcell util / `60.7%` total util on `ttihp27a-rel1` (`38deb232…`) | [`trialB-metrics.json`](../evidence/8x4-release-20261116/trial-harden-20261126/trialB-metrics.json) |
| `maxRoutableUtilPermille` | `650` (`65.0%`) | Single-Metal3 routable total-util ceiling (`rel1` `60.7%`, `2c97c15` `62.3%`, 4-core `77.6%`/`72.7%`) | [`docs/8x4-study.md`](8x4-study.md) & [`trial-harden-20261126/README.md`](../evidence/8x4-release-20261116/trial-harden-20261126/README.md) |
| `rel1SlowSlack50MHzDeciPs` / `rel1SlowSlack48MHzDeciPs` | `687` / `9,007` (× 0.1 ps) | `+0.0687 ns` @ `20.000 ns` (50 MHz) and `+0.9007 ns` @ `20.832 ns` (48 MHz), `_52701_/D` | [`sta-nonlatch-50mhz.txt`](../evidence/8x4-release-ttihp27a/sta-nonlatch-50mhz.txt) & [`sta-nonlatch-48mhz.txt`](../evidence/8x4-release-ttihp27a/sta-nonlatch-48mhz.txt) |
| `singleCycleCritPathDeciPs` | `199,313` (× 0.1 ps) | Exact measured slow-corner critical path `19.9313 ns` (`200,000 - 687 = 208,320 - 9,007`) | Derived identically from both OpenSTA receipts above |
| `placementNoiseDeciPs` / `sram512ExtraDelayDeciPs` | `10,000` / `12,500` (× 0.1 ps) | `~1.0 ns` placement-to-placement noise; `+1.25 ns` slow `A_CLK→A_DOUT` penalty of `512×32` SRAM | [`docs/physical.md`](physical.md) & [`docs/8x4-study.md`](8x4-study.md) §(b) |
| `ttPadCeilingMHz` | `66` MHz | Tiny Tapeout published ~66 MHz I/O & mux frequency estimate (unmeasured on IHP silicon) | [`docs/rules-check.md`](rules-check.md) §1 |

---

## 2. Why 3 Cores & 3 Private SRAM Banks Is the Exact 8×4 Ceiling

An important distinction preserved explicitly in `Pareto.lean` (and verified by `geom_macro_packing_bounds`, `four_sram_macros_routable_infeasible`, and `cores_le_three_from_area_alone`):

- **Pure 1D bottom-row geometry (`geom_macro_packing_bounds`):**
  - On historical `6×4` (`1,283.52 µm` core width), 4 SRAM macros (`4 × 420.64 = 1,682.56 µm`) **cannot fit at all** (`flow/gen_config.py` refuses 4-bank `spread` on `6×4`).
  - On `8×4` (`1,718.40 µm` core width; `1,715.52 µm` `spread` row), 4 bare macros (`4 × 416.64 = 1,666.56 µm`, vs `420.64 µm` each with horizontal halo) **do** fit geometrically without overlap, as tested in `docs/8x4-study.md` (`grt4f2` / `grt4f2d58`) — **but** they collapse the open bottom-edge channels from **`465.60 µm`** total spare row width in the model (**`465.12 µm`** summed across the two measured inter-macro gaps `232.32 + 232.80 µm` in `manual/floorplan_data.json`) down to **`48.96 µm` total (`16.32 µm` per inter-macro gap, 97.15% bottom-edge blockage)**.
  - Five macros (`5 × 416.64 = 2,083.20 µm`) are strictly geometrically impossible on `8×4` even with zero halo.
- **Two independent physical limits exclude 4 cores / 4 banks in `Feasible8x4`:**
  1. **Bottom-edge routing channel clearance (`routableBottomChannel`):** Requiring `≥ 100 µm` aggregate open bottom-edge channel across `1,715.52 µm` rules out 4 bottom-edge macros (`48.96 µm < 100 µm`), reflecting `grt4f2` (failed detailed placement `DPL-0036` after 6,478 repair buffers) and `grt4f2d58` (failed to converge after 107 min and 1,000 extra global-routing overflow iterations on single-horizontal-layer Metal3).
  2. **Measured total area utilization (`cores_le_three_from_area_alone`):** Even if `routableBottomChannel` is dropped completely (e.g., rotating or multi-row stacking macros), 4 v0.3 cores + 4 SRAM banks require **`937,638 µm²` (`77.6%` total util)** at `ttihp27a-rel1`'s measured `1.3887×` ratio — and **`877,822 µm²` (`72.7%` total util)** even at `fo6`'s conservative `1.2764×` ratio — both exceeding the `65.0%` Metal3 routability ceiling (`ttihp27a-rel1` closed at `60.7%`; Nov `2c97c15` closed at `62.3%`).
- **Why `256×32` beats `512×32` (`sram_512x32_breaks_usb48`):** IHP's `512×32` macro adds `+1.25 ns` slow-corner `A_CLK → A_DOUT` directly onto the `19.9313 ns` critical path, pushing it to `21.1813 ns` (`47.2 MHz` max), breaking even `48 MHz` USB Full-Speed (`48 × 211,813 = 10,167,024 > 10,000,000`).

---

## 3. Design-Space Comparison & Exact 2-Point Pareto Frontier

Each design point `p = (cores, sramBanks, slowFreqMHz, singleCycle)` is evaluated on five maximized coordinates:
1. `cores` — concurrent autonomous protocol engines
2. `sramBanks` (equivalently `imemWords = 256 × sramBanks`) — total private instruction capacity
3. `effectivePinMHz = min(slowFreqMHz, 66)` (and uncapped `slowFreqMHz` in `paretoDominatesUncapped`) — slow-corner guaranteed clock rate
4. `singleCycle` (`false < true`) — deterministic 1-cycle fetch+execute with zero branch bubbles
5. `hasZeroHostLiveReload = (cores ≥ 2 ∧ cores ≤ sramBanks)` — stall-free live reprogramming of one core while peer cores keep running

| Design Point | `(cores, banks, MHz, 1-cyc)` | `IMEM` | `effPinMHz` | Live Reload | Status in `Feasible8x4` | Lean Theorem Witness |
|---|---:|---:|---:|:---:|---|---|
| **`wirelingo_ttihp27a`** (`rel1`, `38deb232…`) | `(3, 3, 50, true)` | `768 w` | `50 MHz` | Yes | **Pareto-Optimal (Frontier #1)** | `ttihp27a_feasible`, `ttihp27a_pareto_undominated`, `ttihp27a_pareto_undominated_uncapped` |
| `pipelined_pad_cap` (idealized 0-area-cost) | `(3, 3, 66, false)` | `768 w` | `66 MHz` | Yes | **Pareto-Optimal (Frontier #2)** | `pipelined_pad_cap_feasible`, `pareto_frontier_characterization` |
| `nov2026_8x4_3core_48mhz` (`2c97c15`) | `(3, 3, 48, true)` | `768 w` | `48 MHz` | Yes | Strictly dominated by `rel1` (`50 > 48`) | `ttihp27a_strictly_dominates_prior_builds` |
| `fallback_8x4_2core` (`aqf-d44l8lcch15`) | `(2, 2, 50, true)` | `512 w` | `50 MHz` | Yes | Strictly dominated by `rel1` (`3 > 2`) | `ttihp27a_strictly_dominates_prior_builds` |
| `fo6_6x4_2core` (`fo6`, Oct 2026 v0.2) | `(2, 2, 50, true)` | `512 w` | `50 MHz` | Yes | Strictly dominated by `rel1` (`3 > 2`) | `ttihp27a_strictly_dominates_prior_builds` |
| `apbase_8x4_2core` (`apbase`, Nov 10) | `(2, 2, 48, true)` | `512 w` | `48 MHz` | Yes | Strictly dominated by `rel1` (`3 > 2`, `50 > 48`) | `ttihp27a_strictly_dominates_prior_builds` |
| `pipelined_120mhz` (idealized 120 MHz) | `(3, 3, 120, false)` | `768 w` | `66 MHz` | Yes | Incomparable to `rel1`; capped at `66 MHz` | `pipelined_120mhz_tradeoff_not_dominating` |
| 4-core / 4-bank (`grt4f2`, `grt4f2d58`) | `(4, 4, *, *)` | `1024 w` | — | — | **Infeasible** (`48.96 µm` channel; `77.6%`/`72.7%` area) | `four_sram_macros_routable_infeasible`, `cores_le_three_from_area_alone` |

**Why `wirelingo_ttihp27a` chooses Frontier Point #1 `(3, 3, 50, true)` over Frontier Point #2 `(3, 3, 66, false)`:**
- **`clock_covers_usb48_and_eth50`:** Closing `50 MHz` at the slow corner covers both `48 MHz` (exact `4×` USB Full-Speed and `32×` USB Low-Speed, with `+0.9007 ns` slow margin) and `50 MHz` (exact `5×` 10BASE-T and `1×` RMII, with `+0.0687 ns` slow margin), whereas Nov 2026's `48 MHz` build could not close `50 MHz`. (Each mode selects its own project clock; simultaneous USB-FS and line-unit 10BASE-T on one clock would require `60 MHz`.)
- **Zero-bubble bit-banging determinism:** Single-cycle execution means every non-stalling instruction takes an exact, hazard-free `1 + delay` ticks (blocking `PULL`/`PUSH`, automatic FIFO refill/push, `LINE` input, and `WAIT` instructions stall only on explicit external FIFO/pin conditions) — enabling our exact Lean 4 deadline and waveform certificates ([`Wirelingo/DeadlineCert.lean`](../formal/lean/Wirelingo/DeadlineCert.lean), [`Wirelingo/PulseTeachCert.lean`](../formal/lean/Wirelingo/PulseTeachCert.lean)) and our timing-typed OCaml DSL compiler [`wlcc`](dsl.md) without branch-delay slots or pipeline-flush jitter.
- **Pipelining gains at most `+16 MHz` under the Tiny Tapeout pad cap** (`50 → 66 MHz`, and `120 MHz` gains zero extra observable pin rate above `66 MHz`), while paying area/routing overhead on an already `60.7%`-utilized single-Metal3 die.

---

## 4. Complete Audited Theorem Inventory (`Wirelingo/Pareto.lean` — 20 Theorems)

| # | Theorem | What It Proves |
|---:|---|---|
| 1 | `paretoDominates_irrefl` | Strict Pareto dominance is irreflexive (`¬ (a ≻ a)`). |
| 2 | `paretoDominates_trans` | Strict Pareto dominance is transitive (`a ≻ b → b ≻ c → a ≻ c`). |
| 3 | `ttihp27a_feasible` | Shipping `wirelingo_ttihp27a = (3, 3, 50, true)` satisfies all 8 constraints of `Feasible8x4`. |
| 4 | `ttihp27a_measured_receipts_consistent` | Exact arithmetic match to `+0.0687 ns` (50 MHz), `+0.9007 ns` (48 MHz), `55.2%` stdcell util, `60.7%` total util, `768` IMEM words, and live-reload. |
| 5 | `geom_macro_packing_bounds` | Exact 1D geometry: 4 macros impossible on `6×4`; 4 macros fit on `8×4` with only `48.96 µm` total (`16.32 µm`/gap) vs `465.60 µm` for 3; 5 macros impossible on `8×4` even with 0 halo. |
| 6 | `four_sram_macros_routable_infeasible` | 4 macros / 4 cores fail both the `≥ 100 µm` bottom-edge channel budget and the `≤ 65.0%` utilization ceiling (at both `1.3887×` and conservative `1.2764×`). |
| 7 | `sram_packing_le_three` | Every design in `Feasible8x4Uncapped` (and `Feasible8x4`) satisfies `sramBanks ≤ 3`. |
| 8 | `cores_le_three` | Every design in `Feasible8x4Uncapped` (and `Feasible8x4`) satisfies `cores ≤ 3`. |
| 9 | `cores_le_three_from_area_alone` | Even dropping the bottom-edge channel constraint completely, the `≤ 65.0%` utilization ceiling alone forces `cores ≤ 3` (under both `1.3887×` and `1.2764×`). |
| 10 | `single_cycle_freq_le_50` | Every single-cycle design in `Feasible8x4Uncapped` satisfies `slowFreqMHz ≤ 50`, and `60 MHz` fails the measured slow-corner envelope. |
| 11 | `sram_512x32_breaks_usb48` | Adding `512×32` SRAM's `+1.25 ns` slow `A_CLK→A_DOUT` penalty breaks `48 MHz` USB Full-Speed (`48 × 211,813 > 10,000,000`). |
| 12 | `prior_builds_feasible` | All 4 earlier hardened builds (`fo6`, `apbase`, `fallback-8x4`, Nov 2026 `2c97c15`) lie in `Feasible8x4`. |
| 13 | `ttihp27a_strictly_dominates_prior_builds` | `wirelingo_ttihp27a` strictly Pareto-dominates all 4 earlier hardened builds. |
| 14 | `ttihp27a_pareto_undominated` | **Headline theorem:** no `p ∈ Feasible8x4` strictly Pareto-dominates `wirelingo_ttihp27a`. |
| 15 | `ttihp27a_pareto_undominated_uncapped` | **Pad-ceiling-independent theorem:** even with no `66 MHz` pad cap, no `p ∈ Feasible8x4Uncapped` strictly dominates `wirelingo_ttihp27a`. |
| 16 | `pipelined_120mhz_tradeoff_not_dominating` | Idealized `120 MHz` pipelined design is feasible in `Feasible8x4Uncapped`, strictly incomparable to `wirelingo_ttihp27a` in both models, and capped at `66 MHz` effective pin rate. |
| 17 | `clock_covers_usb48_and_eth50` | `50 MHz` covers `48 MHz` (`4×12` USB-FS, `32×1.5` USB-LS) and `50 MHz` (`5×10` 10BASE-T, `1×50` RMII), while Nov `48 MHz` did not cover `50 MHz`. |
| 18 | `pipelined_pad_cap_feasible` | Optimistic zero-area-overhead `(3, 3, 66, false)` lies in `Feasible8x4`. |
| 19 | `pareto_frontier_characterization` | Exact `↔` classification: `isParetoOptimal Feasible8x4 p ↔ (p = wirelingo_ttihp27a ∨ p = pipelined_pad_cap)`, with mutual incomparability. |
| 20 | `pareto_frontier_externally_stable` | External stability: every `p ∈ Feasible8x4` is either on the 2-point frontier or strictly dominated by the frontier point matching its execution mode. |

---

## 5. How to Reproduce

From the repository root (requires Lean 4.28.0 / Lake via [`formal/lean/lean-toolchain`](../formal/lean/lean-toolchain)):

```sh
# Full Lean 4 verification suite (all 11 modules, 152 theorems, -DwarningAsError=true, axiom audits, checks & negative controls):
bash formal/lean/verify.sh

# Or build and audit Wirelingo/Pareto.lean alone (~3 seconds):
(cd formal/lean && lake build Wirelingo.Pareto && python3 audit_axioms.py --source Wirelingo/Pareto.lean --audit ParetoAudit.lean)
```
