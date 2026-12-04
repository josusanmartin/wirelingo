namespace Wirelingo

/-!
# Mechanized Pareto-Frontier Analysis for the 8×4 `ttihp27a` Wirelingo ASIC

This module formalizes an explicit, receipt-grounded physical and architectural
feasibility model (`Feasible8x4` and its pad-uncapped counterpart
`Feasible8x4Uncapped`) for Tiny Tapeout `ttihp27a` (IHP SG13CMOS5L 130 nm,
8×4 tile) and proves exact Pareto-optimality and frontier-characterization
theorems over integer-scaled physical units (`nm`, `µm²`, `0.1 ps`, `MHz`,
permille).

## Epistemic Scope (Read First)
Every theorem here is a mathematical consequence of the explicitly stated
constraints in `Feasible8x4` / `Feasible8x4Uncapped`, calibrated to measured
`ttihp27a-rel1` layout and OpenSTA receipts (`manual/floorplan_data.json`,
`src/config.json`, `evidence/8x4-release-ttihp27a/sta-nonlatch-50mhz.txt`,
`evidence/8x4-release-ttihp27a/sta-nonlatch-48mhz.txt`, `docs/8x4-study.md`,
and `evidence/8x4-release-20261116/trial-harden-20261126/trialB-metrics.json`).
This module does **not** prove global optimality over arbitrary ASIC
microarchitectures, alternative SRAM macro geometries/rotations, stripped-down
ISAs, or fabricated silicon (none has been fabricated yet).
-/

/-! ## 1. Measured Physical & Architectural Constants (Exact `Nat`) -/

/-- 8×4 die width in nm (`1,724.16 µm`, `manual/floorplan_data.json` `"die_w_um"`). -/
def dieWidth8x4Nm : Nat := 1724160

/-- 8×4 die height in nm (`710.64 µm`, `manual/floorplan_data.json` `"die_h_um"`). -/
def dieHeight8x4Nm : Nat := 710640

/-- Historical 6×4 die width in nm (`1,289.28 µm`, `flow/gen_config.py` `TILES["6x4"]`). -/
def dieWidth6x4Nm : Nat := 1289280

/-- Standard-cell placement site width in nm (`0.48 µm`, `flow/gen_config.py` `SITE`). -/
def siteWidthNm : Nat := 480

/-- Standard-cell row height in nm (`3.78 µm`, `flow/gen_config.py` `ROW`). -/
def rowHeightNm : Nat := 3780

/-- Horizontal core margin per edge in nm (`6 × 0.48 µm = 2.88 µm`, `LEFT/RIGHT_MARGIN_MULT = 6`). -/
def coreMarginXNm : Nat := 6 * siteWidthNm

/-- 8×4 core box width in nm (`1,724.16 - 5.76 = 1,718.40 µm`). -/
def coreWidth8x4Nm : Nat := dieWidth8x4Nm - 2 * coreMarginXNm

/-- 6×4 core box width in nm (`1,289.28 - 5.76 = 1,283.52 µm`). -/
def coreWidth6x4Nm : Nat := dieWidth6x4Nm - 2 * coreMarginXNm

/-- Usable bottom-edge `spread` macro row span on 8×4 in nm (`1,715.52 µm`,
`flow/gen_config.py` line 322: `CORE_X1 - 2.88 - 6 * SITE`). -/
def spreadRowWidth8x4Nm : Nat := coreWidth8x4Nm - 6 * siteWidthNm

/-- Measured 8×4 core area in µm² (`design__core__area = 1,208,170`, `trialB-metrics.json`). -/
def coreArea8x4Um2 : Nat := 1208170

/-- Instruction words per `RM_IHPSG13_1P_256x32_c2_bm_bist` macro (`256 × 32-bit`). -/
def wordsPerBank : Nat := 256

/-- SRAM macro width in nm (`416.64 µm`, `manual/floorplan_data.json` `"w_um"`). -/
def macroWidthNm : Nat := 416640

/-- SRAM macro height in nm (`118.78 µm`, `manual/floorplan_data.json` `"h_um"`). -/
def macroHeightNm : Nat := 118780

/-- Horizontal halo per side in nm (`2.0 µm`, `FP_MACRO_HORIZONTAL_HALO` in `src/config.json`). -/
def macroHorizHaloNm : Nat := 2000

/-- Vertical halo per side in nm (`0.48 µm`, `FP_MACRO_VERTICAL_HALO` in `src/config.json`). -/
def macroVertHaloNm : Nat := 480

/-- Single SRAM macro width including horizontal halos on both sides (`420.64 µm`). -/
def macroFootprintWidthNm : Nat := macroWidthNm + 2 * macroHorizHaloNm

/-- Single SRAM macro outline area in µm² (`416.64 × 118.78 ≈ 49,488 µm²`, `docs/8x4-study.md`). -/
def macroAreaUm2 : Nat := 49488

/-- Minimum aggregate open bottom-edge routing/cell channel across `spreadRowWidth8x4Nm` (`100.00 µm`).
Shipping 3-bank `ttihp27a-rel1` leaves `465.60 µm` (`232.32 + 232.80 µm` inter-macro channels in
`manual/floorplan_data.json`); 4-bank `grt4f2`/`grt4f2d58` collapsed to `48.96 µm` (`16.32 µm`/gap)
and failed `DPL-0036` / 1,000-iteration global routing (`docs/8x4-study.md`). -/
def minRoutableBottomChannelNm : Nat := 100000

/-- Shared chip-level v0.3 synthesized stdcell area in µm² (`308,777 - 2 × 111,935 = 84,907 µm²`),
derived verbatim from `docs/8x4-study.md`'s 2-core (`308,777`) and 3-core (`420,712`) v0.3 syntheses. -/
def baseChipSynthUm2 : Nat := 84907

/-- Marginal synthesized stdcell area per v0.3 core (with 8-deep latch FIFOs, 32-bit CRC, tick
counter, and v3 bundle) in µm² (`420,712 - 308,777 = 111,935 µm²`, `docs/8x4-study.md`). -/
def perCoreSynthUm2 : Nat := 111935

/-- Measured `ttihp27a-rel1` hardened-to-synthesized stdcell expansion ratio × 10,000
(`585,117 / 421,341 ≈ 1.3887`, `trialB-metrics.json` & `trial-harden-20261126/README.md`). -/
def hardenedRatioPer10k : Nat := 13887

/-- Conservative `fo6` hardened-to-synthesized stdcell expansion ratio × 10,000
(`1.2764`, `docs/8x4-study.md`). -/
def conservativeRatioPer10k : Nat := 12764

/-- Modeled hardened standard-cell area in µm² for `cores` v0.3 cores on 8×4. -/
def estStdcellAreaUm2 (cores : Nat) : Nat :=
  ((baseChipSynthUm2 + cores * perCoreSynthUm2) * hardenedRatioPer10k) / 10000

/-- Conservative hardened standard-cell area estimate in µm² using `fo6`'s `1.2764×` ratio. -/
def estStdcellAreaConservativeUm2 (cores : Nat) : Nat :=
  ((baseChipSynthUm2 + cores * perCoreSynthUm2) * conservativeRatioPer10k) / 10000

/-- Modeled total active silicon area (stdcells + SRAM macros) in µm². -/
def estTotalAreaUm2 (cores sramBanks : Nat) : Nat :=
  estStdcellAreaUm2 cores + sramBanks * macroAreaUm2

/-- Conservative total active silicon area (stdcells + SRAM macros) in µm². -/
def estTotalAreaConservativeUm2 (cores sramBanks : Nat) : Nat :=
  estStdcellAreaConservativeUm2 cores + sramBanks * macroAreaUm2

/-- Empirical 8×4 single-horizontal-layer (Metal3) routable total-utilization ceiling in permille
(`650` = `65.0%`). Closed 3-core releases sit at `60.7%` (`ttihp27a-rel1`) and `62.3%` (`2c97c15`);
4-core v0.3 reaches `77.6%` (`72.7%` even at `1.2764×`) and failed P&R even with halved 4-deep
FIFOs (`grt4f2`/`grt4f2d58`). -/
def maxRoutableUtilPermille : Nat := 650

/-- Exact measured `ttihp27a-rel1` standard-cell area in µm² (`trialB-metrics.json`). -/
def measuredRel1StdcellUm2 : Nat := 585117

/-- Exact measured `ttihp27a-rel1` 3-macro outline area in µm² (`trialB-metrics.json`). -/
def measuredRel1MacrosUm2 : Nat := 148465

/-- Measured `ttihp27a-rel1` standard-cell utilization in permille (`55.2%`). -/
def measuredRel1StdcellUtilPermille : Nat := 552

/-- Measured `ttihp27a-rel1` total utilization incl. 3 SRAM macros in permille (`60.7%`). -/
def measuredRel1TotalUtilPermille : Nat := 607

/-- 50.0 MHz clock period in tenths of a picosecond (`20.0000 ns = 200,000 × 0.1 ps`). -/
def period50MHzDeciPs : Nat := 200000

/-- 48.0 MHz receipted OpenSTA clock period in tenths of a picosecond (`20.8320 ns`,
`evidence/8x4-release-ttihp27a/sta-nonlatch-48mhz.txt`). -/
def period48MHzDeciPs : Nat := 208320

/-- Receipted `ttihp27a-rel1` worst non-latch slow-corner setup slack at 50.0 MHz (`+0.0687 ns = +68.7 ps`
at `_52701_/D`, `evidence/8x4-release-ttihp27a/sta-nonlatch-50mhz.txt`). -/
def rel1SlowSlack50MHzDeciPs : Nat := 687

/-- Receipted `ttihp27a-rel1` worst non-latch slow-corner setup slack at 48.0 MHz (`+0.9007 ns = +900.7 ps`
at `_52701_/D`, `evidence/8x4-release-ttihp27a/sta-nonlatch-48mhz.txt`). -/
def rel1SlowSlack48MHzDeciPs : Nat := 9007

/-- Exact measured single-cycle slow-corner critical path delay on `ttihp27a-rel1` in tenths of a
picosecond (`19.9313 ns = 199,313 × 0.1 ps`). Note that `f_MHz * D_0.1ps ≤ 10_000_000` is exact
timing closure (`D × 10⁻¹³ s ≤ 1 / (f × 10⁶ Hz)`). -/
def singleCycleCritPathDeciPs : Nat := period50MHzDeciPs - rel1SlowSlack50MHzDeciPs

/-- Measured placement-to-placement slow-corner setup swing in tenths of a picosecond (`~1.0 ns`,
`docs/physical.md` line 257). -/
def placementNoiseDeciPs : Nat := 10000

/-- Measured slow-corner `A_CLK → A_DOUT` penalty of `512×32` vs `256×32` IHP SRAM macro in tenths
of a picosecond (`+1.25 ns`, `docs/8x4-study.md` line 350). -/
def sram512ExtraDelayDeciPs : Nat := 12500

/-- Published Tiny Tapeout I/O & mux frequency ceiling estimate in MHz (`66 MHz`).
Epistemic note: per `docs/rules-check.md` §1, `66 MHz` is an unmeasured estimate (originally from
SKY130 `sky130_ef_io_gpiov2_pad` and quoted in the competition FAQ for IHP with no silicon yet).
We therefore also prove pad-ceiling-independent theorems (`ttihp27a_pareto_undominated_uncapped`). -/
def ttPadCeilingMHz : Nat := 66

/-! ## 2. Design Points, Derived Objectives & Strict Pareto Dominance -/

/-- A point in the 8×4 protocol-engine architectural design space. -/
structure DesignPoint where
  /-- Number of independent protocol cores. -/
  cores : Nat
  /-- Number of private 256×32 instruction SRAM macros (`imemWords = sramBanks * 256`). -/
  sramBanks : Nat
  /-- Guaranteed integer slow-corner (`nom_slow_1p08V_125C`) STA closure frequency in MHz. -/
  slowFreqMHz : Nat
  /-- `true` = deterministic 1-cycle fetch+execute with zero branch bubbles; `false` = pipelined. -/
  singleCycle : Bool
  deriving DecidableEq, Repr

/-- Total on-chip instruction memory in 32-bit words (`256` words per bank). -/
def imemWords (p : DesignPoint) : Nat := p.sramBanks * wordsPerBank

/-- Pad-observable clock rate in MHz, capped at Tiny Tapeout's ~66 MHz I/O mux estimate. -/
def effectivePinMHz (p : DesignPoint) : Nat := min p.slowFreqMHz ttPadCeilingMHz

/-- Zero-host-stall live reload capability: at least 2 cores with private SRAM bank isolation so
one core can be halted and reprogrammed over SPI without stalling active protocol cores. -/
def hasZeroHostLiveReload (p : DesignPoint) : Bool :=
  decide (2 ≤ p.cores ∧ p.cores ≤ p.sramBanks)

/-- Numeric embedding of Boolean capability objectives (`false ↦ 0`, `true ↦ 1`). -/
def boolScore (b : Bool) : Nat := if b then 1 else 0

/-- Componentwise `≥` across all five pad-capped objectives:
`(cores, sramBanks, effectivePinMHz, singleCycle, hasZeroHostLiveReload)`.
(`imemWords` is strictly monotone in `sramBanks` via `× 256`.) -/
def paretoGe (a b : DesignPoint) : Prop :=
  b.cores ≤ a.cores ∧
  b.sramBanks ≤ a.sramBanks ∧
  effectivePinMHz b ≤ effectivePinMHz a ∧
  boolScore b.singleCycle ≤ boolScore a.singleCycle ∧
  boolScore (hasZeroHostLiveReload b) ≤ boolScore (hasZeroHostLiveReload a)

/-- Standard strict Pareto dominance (`a ≻ b`): `a ≥ b` on every pad-capped objective coordinate
and strictly `>` on at least one coordinate. -/
def paretoDominates (a b : DesignPoint) : Prop :=
  paretoGe a b ∧
  (b.cores < a.cores ∨
   b.sramBanks < a.sramBanks ∨
   effectivePinMHz b < effectivePinMHz a ∨
   boolScore b.singleCycle < boolScore a.singleCycle ∨
   boolScore (hasZeroHostLiveReload b) < boolScore (hasZeroHostLiveReload a))

/-- Pad-ceiling-independent componentwise `≥`, using raw `slowFreqMHz` instead of `effectivePinMHz`. -/
def paretoGeUncapped (a b : DesignPoint) : Prop :=
  b.cores ≤ a.cores ∧
  b.sramBanks ≤ a.sramBanks ∧
  b.slowFreqMHz ≤ a.slowFreqMHz ∧
  boolScore b.singleCycle ≤ boolScore a.singleCycle ∧
  boolScore (hasZeroHostLiveReload b) ≤ boolScore (hasZeroHostLiveReload a)

/-- Pad-ceiling-independent strict Pareto dominance (`a ≻_uncapped b`). -/
def paretoDominatesUncapped (a b : DesignPoint) : Prop :=
  paretoGeUncapped a b ∧
  (b.cores < a.cores ∨
   b.sramBanks < a.sramBanks ∨
   b.slowFreqMHz < a.slowFreqMHz ∨
   boolScore b.singleCycle < boolScore a.singleCycle ∨
   boolScore (hasZeroHostLiveReload b) < boolScore (hasZeroHostLiveReload a))

/-- A point `p` is Pareto-optimal in feasibility region `F` iff `p ∈ F` and no `q ∈ F`
strictly Pareto-dominates `p`. -/
def isParetoOptimal (F : DesignPoint → Prop) (p : DesignPoint) : Prop :=
  F p ∧ ∀ q, F q → ¬ paretoDominates q p

/-! ## 3. Explicit 8×4 `ttihp27a` Physical & Architectural Feasibility Models -/

/-- Explicit 8×4 physical & architectural feasibility region **without** the 66 MHz pad clock cap. -/
structure Feasible8x4Uncapped (p : DesignPoint) : Prop where
  /-- At least one active protocol core. -/
  nonTrivialCores : 1 ≤ p.cores
  /-- Positive integer MHz slow-corner closure frequency. -/
  nonTrivialFreq : 1 ≤ p.slowFreqMHz
  /-- Stall-free private instruction bank per core (no cross-die `BANK_OWNER` mux; `docs/physical.md`). -/
  privateBankPerCore : p.cores ≤ p.sramBanks
  /-- Exact 1D geometric non-overlap along the 8×4 core width with `FP_MACRO_HORIZONTAL_HALO = 2.0 µm`. -/
  geomMacroFit : p.sramBanks * macroFootprintWidthNm ≤ coreWidth8x4Nm
  /-- Bottom-edge inter-macro routing channel clearance (`≥ 100 µm` aggregate open span across the
  `1,715.52 µm` macro row; 3 banks leave `465.60 µm`, 4 banks collapsed to `48.96 µm` and failed P&R). -/
  routableBottomChannel : p.sramBanks * macroWidthNm + minRoutableBottomChannelNm ≤ spreadRowWidth8x4Nm
  /-- Measured single-horizontal-layer (Metal3) total utilization ceiling (`≤ 65.0%` of `1,208,170 µm²`). -/
  routableAreaBudget : estTotalAreaUm2 p.cores p.sramBanks * 1000 ≤ maxRoutableUtilPermille * coreArea8x4Um2
  /-- Exact measured single-cycle slow-corner timing envelope (`f_MHz × 199,313 ≤ 10,000,000`,
  grounded in `ttihp27a-rel1`'s `+0.0687 ns` slack at `20.0000 ns`). -/
  singleCycleTiming : p.singleCycle = true → p.slowFreqMHz * singleCycleCritPathDeciPs ≤ 10000000

/-- Full 8×4 `ttihp27a` feasibility region adding the Tiny Tapeout `≤ 66 MHz` pad-observable clock cap. -/
structure Feasible8x4 (p : DesignPoint) : Prop extends Feasible8x4Uncapped p where
  /-- Clock rate bounded by Tiny Tapeout's published ~66 MHz pad/mux frequency estimate. -/
  padClockCap : p.slowFreqMHz ≤ ttPadCeilingMHz

/-! ## 4. Shipping Build, Prior Hardened Builds, and Idealized Counterfactuals -/

/-- Shipping `ttihp27a-rel1` 3-core 8×4 silicon (`38deb232…`, `+0.0687 ns` slow @ 50 MHz). -/
def wirelingo_ttihp27a : DesignPoint := ⟨3, 3, 50, true⟩

/-- Historical Oct 2026 6×4 2-core v0.2 build `fo6` (`+0.010 ns` slow @ 50 MHz). -/
def fo6_6x4_2core : DesignPoint := ⟨2, 2, 50, true⟩

/-- Historical Nov 10 2026 8×4 2-core baseline `apbase` (`+0.190 ns` slow @ 48 MHz; missed 50 MHz by `-0.643 ns`). -/
def apbase_8x4_2core : DesignPoint := ⟨2, 2, 48, true⟩

/-- Historical Nov 11 2026 8×4 2-core fallback `aqf-d44l8lcch15` (pre-CRC-retime v0.3, `+0.506 ns` slow @ 50 MHz). -/
def fallback_8x4_2core : DesignPoint := ⟨2, 2, 50, true⟩

/-- Historical Nov 16 2026 8×4 3-core public release `2c97c15` (`+0.4304 ns` slow @ 48 MHz; missed 50 MHz by `-0.4016 ns`). -/
def nov2026_8x4_3core_48mhz : DesignPoint := ⟨3, 3, 48, true⟩

/-- Idealized zero-area-overhead pipelined 3-core design operating at the 66 MHz Tiny Tapeout pad cap. -/
def pipelined_pad_cap : DesignPoint := ⟨3, 3, 66, false⟩

/-- Idealized zero-area-overhead 120 MHz pipelined 3-core design (exceeds 66 MHz pad cap, loses 1-cycle determinism). -/
def pipelined_120mhz : DesignPoint := ⟨3, 3, 120, false⟩

/-! ## 5. Mechanized Theorems (Zero `sorry`, Standard Lean Foundations Only) -/

/-- Strict Pareto dominance is irreflexive. -/
theorem paretoDominates_irrefl (a : DesignPoint) : ¬ paretoDominates a a := by
  intro h
  rcases h with ⟨_, hlt⟩
  omega

/-- Strict Pareto dominance is transitive. -/
theorem paretoDominates_trans (a b c : DesignPoint)
    (hab : paretoDominates a b) (hbc : paretoDominates b c) :
    paretoDominates a c := by
  rcases hab with ⟨⟨h1, h2, h3, h4, h5⟩, hlt1⟩
  rcases hbc with ⟨⟨g1, g2, g3, g4, g5⟩, _⟩
  refine ⟨⟨by omega, by omega, by omega, by omega, by omega⟩, ?_⟩
  rcases hlt1 with hlt | hlt | hlt | hlt | hlt <;> omega

/-- Concrete witness that our shipping `ttihp27a-rel1` design `(3, 3, 50, true)` satisfies every
constraint in `Feasible8x4`. -/
theorem ttihp27a_feasible : Feasible8x4 wirelingo_ttihp27a := by
  refine ⟨⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩, ?_⟩
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · intro _; decide
  · decide

/-- Exact arithmetic consistency check tying the model's constants to the repository's measured
OpenSTA and `trialB-metrics.json` receipts (`+0.0687 ns` @ 50 MHz, `+0.9007 ns` @ 48 MHz,
`55.2%` stdcell util, `60.7%` total util, `768` IMEM words, zero-host live reload). -/
theorem ttihp27a_measured_receipts_consistent :
    period50MHzDeciPs - singleCycleCritPathDeciPs = rel1SlowSlack50MHzDeciPs ∧
    period48MHzDeciPs - singleCycleCritPathDeciPs = rel1SlowSlack48MHzDeciPs ∧
    measuredRel1StdcellUm2 * 1000 / (coreArea8x4Um2 - measuredRel1MacrosUm2) =
      measuredRel1StdcellUtilPermille ∧
    (measuredRel1StdcellUm2 + measuredRel1MacrosUm2) * 1000 / coreArea8x4Um2 =
      measuredRel1TotalUtilPermille ∧
    imemWords wirelingo_ttihp27a = 768 ∧
    hasZeroHostLiveReload wirelingo_ttihp27a = true := by
  decide

/-- Exact 1D bottom-row macro-packing geometry from `manual/floorplan_data.json` and `src/config.json`:
(1) 4 macros cannot fit on historical `6×4`;
(2) 4 macros *do* geometrically fit on `8×4`, but leave only `48.96 µm` total (`16.32 µm`/gap);
(3) 3 macros leave `465.60 µm` (`232.8 µm` average channel);
(4) 5 macros cannot fit on `8×4` even with zero halo. -/
theorem geom_macro_packing_bounds :
    ¬ (4 * macroFootprintWidthNm ≤ coreWidth6x4Nm) ∧
    (4 * macroFootprintWidthNm ≤ coreWidth8x4Nm) ∧
    spreadRowWidth8x4Nm - 4 * macroWidthNm = 48960 ∧
    spreadRowWidth8x4Nm - 3 * macroWidthNm = 465600 ∧
    ¬ (5 * macroWidthNm ≤ coreWidth8x4Nm) := by
  decide

/-- Four 256×32 SRAM banks and four v0.3 cores fail both measured 8×4 Metal3 routability criteria:
(1) 4 bottom-edge macros violate the `≥ 100 µm` open routing-channel bound (leaving only `48.96 µm`);
(2) 4 cores + 4 macros exceed the `65.0%` total utilization ceiling at `ttihp27a-rel1`'s measured
    `1.3887×` ratio (`77.6%`) AND even at `fo6`'s conservative `1.2764×` ratio (`72.7%`). -/
theorem four_sram_macros_routable_infeasible :
    ¬ (4 * macroWidthNm + minRoutableBottomChannelNm ≤ spreadRowWidth8x4Nm) ∧
    ¬ (estTotalAreaUm2 4 4 * 1000 ≤ maxRoutableUtilPermille * coreArea8x4Um2) ∧
    ¬ (estTotalAreaConservativeUm2 4 4 * 1000 ≤ maxRoutableUtilPermille * coreArea8x4Um2) := by
  decide

/-- Every design in `Feasible8x4Uncapped` (and hence `Feasible8x4`) has at most 3 SRAM banks. -/
theorem sram_packing_le_three (p : DesignPoint) (h : Feasible8x4Uncapped p) :
    p.sramBanks ≤ 3 := by
  have hchan := h.routableBottomChannel
  dsimp only [macroWidthNm, minRoutableBottomChannelNm, spreadRowWidth8x4Nm,
    coreWidth8x4Nm, dieWidth8x4Nm, coreMarginXNm, siteWidthNm] at hchan
  omega

/-- Every design in `Feasible8x4Uncapped` (and hence `Feasible8x4`) has at most 3 protocol cores. -/
theorem cores_le_three (p : DesignPoint) (h : Feasible8x4Uncapped p) :
    p.cores ≤ 3 := by
  have hb := sram_packing_le_three p h
  have hc := h.privateBankPerCore
  omega

/-- Independent area-only upper bound on core count: even if the bottom-edge channel constraint
(`routableBottomChannel`) is dropped completely (e.g., by rotating or multi-row stacking SRAM
macros), the measured 8×4 total utilization ceiling (`≤ 65.0%`) alone forces `cores ≤ 3` whenever
each core owns a private bank — under both `ttihp27a-rel1`'s `1.3887×` ratio and `fo6`'s
conservative `1.2764×` ratio. -/
theorem cores_le_three_from_area_alone (cores sramBanks : Nat)
    (hpriv : cores ≤ sramBanks)
    (harea : estTotalAreaUm2 cores sramBanks * 1000 ≤ maxRoutableUtilPermille * coreArea8x4Um2 ∨
      estTotalAreaConservativeUm2 cores sramBanks * 1000 ≤ maxRoutableUtilPermille * coreArea8x4Um2) :
    cores ≤ 3 := by
  rcases harea with h1 | h2
  · dsimp only [estTotalAreaUm2, estStdcellAreaUm2, baseChipSynthUm2, perCoreSynthUm2,
      hardenedRatioPer10k, macroAreaUm2, maxRoutableUtilPermille, coreArea8x4Um2] at h1
    omega
  · dsimp only [estTotalAreaConservativeUm2, estStdcellAreaConservativeUm2, baseChipSynthUm2,
      perCoreSynthUm2, conservativeRatioPer10k, macroAreaUm2, maxRoutableUtilPermille,
      coreArea8x4Um2] at h2
    omega

/-- Every single-cycle design in `Feasible8x4Uncapped` closes slow-corner STA at `≤ 50 MHz`
(derived from `f × 199,313 ≤ 10,000,000`, so `51 MHz` fails by `-323 ps`), and `60 MHz` fails
even more sharply (`60 × 199,313 > 10,000,000`). -/
theorem single_cycle_freq_le_50 (p : DesignPoint) (h : Feasible8x4Uncapped p)
    (hsc : p.singleCycle = true) :
    p.slowFreqMHz ≤ 50 ∧ ¬ (60 * singleCycleCritPathDeciPs ≤ 10000000) := by
  have ht := h.singleCycleTiming hsc
  dsimp only [singleCycleCritPathDeciPs, period50MHzDeciPs, rel1SlowSlack50MHzDeciPs] at ht ⊢
  omega

/-- Replacing the `256×32` SRAM macro with IHP's `512×32` macro (`+1.25 ns` slow `A_CLK → A_DOUT`,
`docs/8x4-study.md` §(b)) pushes the single-cycle critical path to `21.1813 ns`, breaking even
48 MHz full-speed USB slow-corner closure (`48 × 211,813 = 10,167,024 > 10,000,000`). -/
theorem sram_512x32_breaks_usb48 :
    ¬ (48 * (singleCycleCritPathDeciPs + sram512ExtraDelayDeciPs) ≤ 10000000) := by
  decide

/-- All four historical hardened Wirelingo builds (`fo6`, `apbase`, `fallback-8x4`, and Nov 2026
`2c97c15`) lie inside `Feasible8x4`, confirming non-vacuity of the design space. -/
theorem prior_builds_feasible :
    Feasible8x4 fo6_6x4_2core ∧
    Feasible8x4 apbase_8x4_2core ∧
    Feasible8x4 fallback_8x4_2core ∧
    Feasible8x4 nov2026_8x4_3core_48mhz := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · refine ⟨⟨by decide, by decide, by decide, by decide, by decide, by decide,
      fun _ => by decide⟩, by decide⟩
  · refine ⟨⟨by decide, by decide, by decide, by decide, by decide, by decide,
      fun _ => by decide⟩, by decide⟩
  · refine ⟨⟨by decide, by decide, by decide, by decide, by decide, by decide,
      fun _ => by decide⟩, by decide⟩
  · refine ⟨⟨by decide, by decide, by decide, by decide, by decide, by decide,
      fun _ => by decide⟩, by decide⟩

/-- Shipping `wirelingo_ttihp27a` `(3, 3, 50, true)` strictly Pareto-dominates all earlier hardened
Wirelingo builds (`fo6` 6×4 2-core, `apbase` 8×4 2-core 48 MHz, `fallback-8x4` 2-core 50 MHz, and
Nov 2026 `2c97c15` 8×4 3-core 48 MHz). -/
theorem ttihp27a_strictly_dominates_prior_builds :
    paretoDominates wirelingo_ttihp27a fo6_6x4_2core ∧
    paretoDominates wirelingo_ttihp27a apbase_8x4_2core ∧
    paretoDominates wirelingo_ttihp27a fallback_8x4_2core ∧
    paretoDominates wirelingo_ttihp27a nov2026_8x4_3core_48mhz := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · exact ⟨⟨by decide, by decide, by decide, by decide, by decide⟩, Or.inl (by decide)⟩
  · exact ⟨⟨by decide, by decide, by decide, by decide, by decide⟩, Or.inl (by decide)⟩
  · exact ⟨⟨by decide, by decide, by decide, by decide, by decide⟩, Or.inl (by decide)⟩
  · exact ⟨⟨by decide, by decide, by decide, by decide, by decide⟩,
      Or.inr (Or.inr (Or.inl (by decide)))⟩

/-- **Headline Pareto-Frontier Theorem (Pad-Capped Model):**
No feasible design point in `Feasible8x4` strictly Pareto-dominates `wirelingo_ttihp27a`. -/
theorem ttihp27a_pareto_undominated (p : DesignPoint) (h : Feasible8x4 p) :
    ¬ paretoDominates p wirelingo_ttihp27a := by
  intro hdom
  have hb : p.sramBanks ≤ 3 := sram_packing_le_three p h.toFeasible8x4Uncapped
  have hc : p.cores ≤ 3 := cores_le_three p h.toFeasible8x4Uncapped
  rcases hdom with ⟨⟨hgeC, hgeB, hgeF, hgeSC, _⟩, hlt⟩
  have hsc : p.singleCycle = true := by
    cases hps : p.singleCycle with
    | false =>
      simp [wirelingo_ttihp27a, boolScore, hps] at hgeSC
    | true => rfl
  have hf50 : p.slowFreqMHz ≤ 50 := (single_cycle_freq_le_50 p h.toFeasible8x4Uncapped hsc).1
  have hlr : boolScore (hasZeroHostLiveReload p) ≤ 1 := by
    cases hasZeroHostLiveReload p <;> decide
  have heff : effectivePinMHz p ≤ 50 := by
    dsimp only [effectivePinMHz, ttPadCeilingMHz]
    omega
  dsimp only [wirelingo_ttihp27a] at hgeC hgeB hgeF hgeSC hlt
  have heffW : effectivePinMHz ⟨3, 3, 50, true⟩ = 50 := by decide
  have hscW : boolScore true = 1 := rfl
  have hlrW : boolScore (hasZeroHostLiveReload ⟨3, 3, 50, true⟩) = 1 := by decide
  have hscP : boolScore p.singleCycle = 1 := by simp [hsc, boolScore]
  rw [heffW, hscW, hlrW, hscP] at hlt
  omega

/-- **Pad-Ceiling-Independent Pareto Theorem:**
Even if Tiny Tapeout's I/O pads had *infinite* bandwidth (removing the `66 MHz` pad cap completely),
no feasible design in `Feasible8x4Uncapped` strictly Pareto-dominates `wirelingo_ttihp27a`.
Any clock `> 50 MHz` must abandon `singleCycle = true`, creating a strict tradeoff rather than
dominance. -/
theorem ttihp27a_pareto_undominated_uncapped (p : DesignPoint) (h : Feasible8x4Uncapped p) :
    ¬ paretoDominatesUncapped p wirelingo_ttihp27a := by
  intro hdom
  have hb : p.sramBanks ≤ 3 := sram_packing_le_three p h
  have hc : p.cores ≤ 3 := cores_le_three p h
  rcases hdom with ⟨⟨hgeC, hgeB, hgeF, hgeSC, _⟩, hlt⟩
  have hsc : p.singleCycle = true := by
    cases hps : p.singleCycle with
    | false =>
      simp [wirelingo_ttihp27a, boolScore, hps] at hgeSC
    | true => rfl
  have hf50 : p.slowFreqMHz ≤ 50 := (single_cycle_freq_le_50 p h hsc).1
  have hlr : boolScore (hasZeroHostLiveReload p) ≤ 1 := by
    cases hasZeroHostLiveReload p <;> decide
  dsimp only [wirelingo_ttihp27a] at hgeC hgeB hgeF hgeSC hlt
  have hscW : boolScore true = 1 := rfl
  have hlrW : boolScore (hasZeroHostLiveReload ⟨3, 3, 50, true⟩) = 1 := by decide
  have hscP : boolScore p.singleCycle = 1 := by simp [hsc, boolScore]
  rw [hscW, hlrW, hscP] at hlt
  omega

/-- Even an idealized zero-area-overhead 120 MHz pipelined 3-core design fails to dominate
`wirelingo_ttihp27a` (in BOTH the pad-capped and uncapped models), is strictly incomparable to
`wirelingo_ttihp27a` in both models (a genuine tradeoff), and gains zero extra pad-observable
bandwidth beyond `pipelined_pad_cap` (`66 MHz`). -/
theorem pipelined_120mhz_tradeoff_not_dominating :
    Feasible8x4Uncapped pipelined_120mhz ∧
    ¬ paretoDominates pipelined_120mhz wirelingo_ttihp27a ∧
    ¬ paretoDominatesUncapped pipelined_120mhz wirelingo_ttihp27a ∧
    ¬ paretoDominates wirelingo_ttihp27a pipelined_120mhz ∧
    ¬ paretoDominatesUncapped wirelingo_ttihp27a pipelined_120mhz ∧
    effectivePinMHz pipelined_120mhz = effectivePinMHz pipelined_pad_cap := by
  refine ⟨?_, ?_, ?_, ?_, ?_, by decide⟩
  · refine ⟨by decide, by decide, by decide, by decide, by decide, by decide, ?_⟩
    intro h; cases h
  · intro ⟨⟨_, _, _, hsc, _⟩, _⟩
    simp [pipelined_120mhz, wirelingo_ttihp27a, boolScore] at hsc
  · intro ⟨⟨_, _, _, hsc, _⟩, _⟩
    simp [pipelined_120mhz, wirelingo_ttihp27a, boolScore] at hsc
  · intro ⟨⟨_, _, hf, _, _⟩, _⟩
    simp [pipelined_120mhz, wirelingo_ttihp27a, effectivePinMHz, ttPadCeilingMHz] at hf
  · intro ⟨⟨_, _, hf, _, _⟩, _⟩
    simp [pipelined_120mhz, wirelingo_ttihp27a] at hf

/-- Shipping `50 MHz` slow-corner closure covers both `48 MHz` (exact 4× USB Full-Speed and 32×
USB Low-Speed) and `50 MHz` (exact 5× 10BASE-T and 1× RMII), whereas Nov 2026's 48 MHz release
could not close 50 MHz at the slow corner. (Each mode uses its own project clock; running USB-FS
and line-unit 10BASE-T simultaneously on one clock would require 60 MHz.) -/
theorem clock_covers_usb48_and_eth50 :
    48 ≤ wirelingo_ttihp27a.slowFreqMHz ∧
    50 ≤ wirelingo_ttihp27a.slowFreqMHz ∧
    48 = 4 * 12 ∧
    48000 = 32 * 1500 ∧
    50 = 5 * 10 ∧
    50 = 1 * 50 ∧
    ¬ (50 ≤ nov2026_8x4_3core_48mhz.slowFreqMHz) := by
  decide

/-- Concrete feasibility witness for the optimistic zero-area-overhead pipelined pad-cap point
`(3, 3, 66, false)`. -/
theorem pipelined_pad_cap_feasible : Feasible8x4 pipelined_pad_cap := by
  refine ⟨⟨by decide, by decide, by decide, by decide, by decide, by decide, ?_⟩, by decide⟩
  intro h; cases h

/-- **Exact 2-Point Pareto-Frontier Characterization:**
A design point `p` is Pareto-optimal in `Feasible8x4` **if and only if** `p` is either our frozen
shipping single-cycle point `wirelingo_ttihp27a = (3, 3, 50, true)` or the idealized pipelined
pad-cap point `pipelined_pad_cap = (3, 3, 66, false)`. Moreover, the two frontier points are
distinct and mutually incomparable. -/
theorem pareto_frontier_characterization (p : DesignPoint) :
    (isParetoOptimal Feasible8x4 p ↔ (p = wirelingo_ttihp27a ∨ p = pipelined_pad_cap)) ∧
    wirelingo_ttihp27a ≠ pipelined_pad_cap ∧
    ¬ paretoDominates wirelingo_ttihp27a pipelined_pad_cap ∧
    ¬ paretoDominates pipelined_pad_cap wirelingo_ttihp27a := by
  refine ⟨⟨?_, ?_⟩, by decide, ?_, ?_⟩
  · intro ⟨hp, hundom⟩
    have hb : p.sramBanks ≤ 3 := sram_packing_le_three p hp.toFeasible8x4Uncapped
    have hc : p.cores ≤ 3 := cores_le_three p hp.toFeasible8x4Uncapped
    have hcap : p.slowFreqMHz ≤ 66 := hp.padClockCap
    have hlrP : boolScore (hasZeroHostLiveReload p) ≤ 1 := by
      cases hasZeroHostLiveReload p <;> decide
    cases hsc : p.singleCycle with
    | true =>
      have hf50 : p.slowFreqMHz ≤ 50 :=
        (single_cycle_freq_le_50 p hp.toFeasible8x4Uncapped hsc).1
      by_cases heq : p = wirelingo_ttihp27a
      · exact Or.inl heq
      · exfalso
        apply hundom wirelingo_ttihp27a ttihp27a_feasible
        refine ⟨⟨?_, ?_, ?_, ?_, ?_⟩, ?_⟩
        · exact hc
        · exact hb
        · dsimp only [wirelingo_ttihp27a, effectivePinMHz, ttPadCeilingMHz]
          omega
        · simp [wirelingo_ttihp27a, hsc, boolScore]
        · have hlrW : boolScore (hasZeroHostLiveReload wirelingo_ttihp27a) = 1 := by decide
          omega
        · cases p with
          | mk c b f sc =>
            dsimp only at hb hc hf50 hsc heq
            subst hsc
            dsimp only [wirelingo_ttihp27a, effectivePinMHz, ttPadCeilingMHz]
            by_cases h1 : c < 3
            · exact Or.inl h1
            · by_cases h2 : b < 3
              · exact Or.inr (Or.inl h2)
              · by_cases h3 : f < 50
                · exact Or.inr (Or.inr (Or.inl (by omega)))
                · exfalso
                  apply heq
                  have hc3 : c = 3 := by omega
                  have hb3 : b = 3 := by omega
                  have hf50' : f = 50 := by omega
                  subst hc3; subst hb3; subst hf50'; rfl
    | false =>
      by_cases heq : p = pipelined_pad_cap
      · exact Or.inr heq
      · exfalso
        apply hundom pipelined_pad_cap pipelined_pad_cap_feasible
        refine ⟨⟨?_, ?_, ?_, ?_, ?_⟩, ?_⟩
        · exact hc
        · exact hb
        · dsimp only [pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz]
          omega
        · simp [pipelined_pad_cap, hsc, boolScore]
        · have hlrCap : boolScore (hasZeroHostLiveReload pipelined_pad_cap) = 1 := by decide
          omega
        · cases p with
          | mk c b f sc =>
            dsimp only at hb hc hcap hsc heq
            subst hsc
            dsimp only [pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz]
            by_cases h1 : c < 3
            · exact Or.inl h1
            · by_cases h2 : b < 3
              · exact Or.inr (Or.inl h2)
              · by_cases h3 : f < 66
                · exact Or.inr (Or.inr (Or.inl (by omega)))
                · exfalso
                  apply heq
                  have hc3 : c = 3 := by omega
                  have hb3 : b = 3 := by omega
                  have hf66 : f = 66 := by omega
                  subst hc3; subst hb3; subst hf66; rfl
  · intro hor
    rcases hor with rfl | rfl
    · exact ⟨ttihp27a_feasible, ttihp27a_pareto_undominated⟩
    · refine ⟨pipelined_pad_cap_feasible, ?_⟩
      intro q hq hdom
      have hb : q.sramBanks ≤ 3 := sram_packing_le_three q hq.toFeasible8x4Uncapped
      have hc : q.cores ≤ 3 := cores_le_three q hq.toFeasible8x4Uncapped
      have hcap : q.slowFreqMHz ≤ 66 := hq.padClockCap
      rcases hdom with ⟨⟨hgeC, hgeB, hgeF, _, _⟩, hlt⟩
      have hq66 : 66 ≤ q.slowFreqMHz := by
        dsimp only [pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz] at hgeF
        omega
      have hqsc : q.singleCycle = false := by
        cases hqs : q.singleCycle with
        | false => rfl
        | true =>
          have h50 := (single_cycle_freq_le_50 q hq.toFeasible8x4Uncapped hqs).1
          omega
      have hlrQ : boolScore (hasZeroHostLiveReload q) ≤ 1 := by
        cases hasZeroHostLiveReload q <;> decide
      have heffQ : effectivePinMHz q = 66 := by
        dsimp only [effectivePinMHz, ttPadCeilingMHz]
        omega
      dsimp only [pipelined_pad_cap] at hlt
      have heffCap : effectivePinMHz ⟨3, 3, 66, false⟩ = 66 := by decide
      have hscCap : boolScore false = 0 := rfl
      have hscQ : boolScore q.singleCycle = 0 := by simp [hqsc, boolScore]
      have hlrCap : boolScore (hasZeroHostLiveReload ⟨3, 3, 66, false⟩) = 1 := by decide
      rw [heffQ, heffCap, hscCap, hscQ, hlrCap] at hlt
      omega
  · intro ⟨⟨_, _, hf, _, _⟩, _⟩
    simp [wirelingo_ttihp27a, pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz] at hf
  · intro ⟨⟨_, _, _, hsc, _⟩, _⟩
    simp [wirelingo_ttihp27a, pipelined_pad_cap, boolScore] at hsc

/-- **External Stability of the 2-Point Frontier:**
Every feasible point in `Feasible8x4` is either on the 2-point frontier
`{wirelingo_ttihp27a, pipelined_pad_cap}` or strictly Pareto-dominated by the frontier point
matching its execution mode (`wirelingo_ttihp27a` for single-cycle, `pipelined_pad_cap` for
pipelined). -/
theorem pareto_frontier_externally_stable (p : DesignPoint) (h : Feasible8x4 p) :
    p = wirelingo_ttihp27a ∨
    p = pipelined_pad_cap ∨
    paretoDominates wirelingo_ttihp27a p ∨
    paretoDominates pipelined_pad_cap p := by
  have hb : p.sramBanks ≤ 3 := sram_packing_le_three p h.toFeasible8x4Uncapped
  have hc : p.cores ≤ 3 := cores_le_three p h.toFeasible8x4Uncapped
  have hcap : p.slowFreqMHz ≤ 66 := h.padClockCap
  have hlrP : boolScore (hasZeroHostLiveReload p) ≤ 1 := by
    cases hasZeroHostLiveReload p <;> decide
  cases hsc : p.singleCycle with
  | true =>
    have hf50 : p.slowFreqMHz ≤ 50 := (single_cycle_freq_le_50 p h.toFeasible8x4Uncapped hsc).1
    by_cases heq : p = wirelingo_ttihp27a
    · exact Or.inl heq
    · refine Or.inr (Or.inr (Or.inl ?_))
      refine ⟨⟨hc, hb, ?_, ?_, ?_⟩, ?_⟩
      · dsimp only [wirelingo_ttihp27a, effectivePinMHz, ttPadCeilingMHz]; omega
      · simp [wirelingo_ttihp27a, hsc, boolScore]
      · have hlrW : boolScore (hasZeroHostLiveReload wirelingo_ttihp27a) = 1 := by decide
        omega
      · cases p with
        | mk c b f sc =>
          dsimp only at hb hc hf50 hsc heq
          subst hsc
          dsimp only [wirelingo_ttihp27a, effectivePinMHz, ttPadCeilingMHz]
          by_cases h1 : c < 3
          · exact Or.inl h1
          · by_cases h2 : b < 3
            · exact Or.inr (Or.inl h2)
            · by_cases h3 : f < 50
              · exact Or.inr (Or.inr (Or.inl (by omega)))
              · exfalso; apply heq
                have hc3 : c = 3 := by omega
                have hb3 : b = 3 := by omega
                have hf50' : f = 50 := by omega
                subst hc3; subst hb3; subst hf50'; rfl
  | false =>
    by_cases heq : p = pipelined_pad_cap
    · exact Or.inr (Or.inl heq)
    · refine Or.inr (Or.inr (Or.inr ?_))
      refine ⟨⟨hc, hb, ?_, ?_, ?_⟩, ?_⟩
      · dsimp only [pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz]; omega
      · simp [pipelined_pad_cap, hsc, boolScore]
      · have hlrCap : boolScore (hasZeroHostLiveReload pipelined_pad_cap) = 1 := by decide
        omega
      · cases p with
        | mk c b f sc =>
          dsimp only at hb hc hcap hsc heq
          subst hsc
          dsimp only [pipelined_pad_cap, effectivePinMHz, ttPadCeilingMHz]
          by_cases h1 : c < 3
          · exact Or.inl h1
          · by_cases h2 : b < 3
            · exact Or.inr (Or.inl h2)
            · by_cases h3 : f < 66
              · exact Or.inr (Or.inr (Or.inl (by omega)))
              · exfalso; apply heq
                have hc3 : c = 3 := by omega
                have hb3 : b = 3 := by omega
                have hf66 : f = 66 := by omega
                subst hc3; subst hb3; subst hf66; rfl

end Wirelingo
