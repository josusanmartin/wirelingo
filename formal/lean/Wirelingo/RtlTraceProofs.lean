import Wirelingo.RtlBridge

/-!
# End-to-End Multi-Cycle Silicon RTL Trace Soundness (`Wirelingo.RtlTraceProofs`)

Connects the kernel-verified `bv_decide` LRAT refinement theorems in
`Wirelingo.RtlBridge` (`rtlCore{0,1,2}_refines_bvStep`, `rtlChip_pinOut_bit_exact`,
`rtlChip_pad_matches_pinOut`) to the unmodified `Nat`-based operational semantics
(`Wirelingo.evalCycle`, `Wirelingo.runCycles`, `Wirelingo.observedTxPin`), and
lifts `cert_sound`, `phase_cert_sound`, and `pulse_reply_cert_sound` directly
onto unbounded multi-cycle traces of the **machine-extracted `src/pe_core.sv` +
`src/pe_chip.sv` transition system** (`runRtlChipCycles`) with:
  * Yosys-extracted `rtlCoreStep coreIdx` (`IDX ∈ {0, 1, 2}`, `FIFO_LOG2 = 3`)
  * Yosys-extracted `rtlChipPinStep` (`NCORES = 3, NBANKS = 3`, Core 3 tied off)
  * 1-cycle registered IMEM bank pre-fetch (`fetchedInstr' = prog.fetch out.fetch_addr`)
  * Arbitrary `cfg.fifoDepth` (including shipping `fifoDepth = 8`)
  * Arbitrary concurrent host TX FIFO pushes (`bus_off = 0x10`) and sibling-core pin writes
-/

namespace Wirelingo.RtlBridge

open Wirelingo
open Wirelingo.Rtl

/-! ## Compact `BitVec ↔ Nat` Lemmas -/

private theorem ownerWordBit_of_bv (w : BitVec 32) (p : Nat) (hp : p < 32) :
    ownerWordBit w.toNat p = (((w >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) := by
  unfold ownerWordBit
  rw [Nat.mod_eq_of_lt w.isLt, Nat.mod_eq_of_lt hp]
  apply Bool.eq_iff_iff.mpr
  simp only [beq_iff_eq, ← BitVec.toNat_inj]
  simp [Nat.shiftRight_eq_div_pow, Nat.and_one_is_mod, Nat.mod_eq_of_lt hp]

private theorem bv32_toNat_eq_of_ownerWordBit (a : BitVec 32) (b : Nat) (hb : b < 2 ^ 32)
    (h : ∀ p < 32, ownerWordBit a.toNat p = ownerWordBit b p) :
    a.toNat = b := by
  have heq : a = BitVec.ofNat 32 b := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    have hbit := h i hi
    unfold ownerWordBit at hbit
    rw [Nat.mod_eq_of_lt a.isLt, Nat.mod_eq_of_lt hb, Nat.mod_eq_of_lt hi] at hbit
    simp only [BitVec.getLsbD, Nat.testBit, Nat.shiftRight_eq_div_pow, Nat.one_and_eq_mod_two,
      BitVec.toNat_ofNat, Nat.mod_eq_of_lt hb]
    have hlt1 : a.toNat / 2 ^ i % 2 < 2 := Nat.mod_lt _ (by decide)
    have hlt2 : b / 2 ^ i % 2 < 2 := Nat.mod_lt _ (by decide)
    have h1 : (a.toNat / 2 ^ i % 2 != 0) = (a.toNat / 2 ^ i % 2 == 1) := by
      revert hlt1; generalize a.toNat / 2 ^ i % 2 = x; intro hx
      match x, hx with | 0, _ => rfl | 1, _ => rfl
    have h2 : (b / 2 ^ i % 2 != 0) = (b / 2 ^ i % 2 == 1) := by
      revert hlt2; generalize b / 2 ^ i % 2 = x; intro hx
      match x, hx with | 0, _ => rfl | 1, _ => rfl
    rw [h1, h2, hbit]
  simpa [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hb] using congrArg BitVec.toNat heq

private theorem rev32_eq_maskWord (v : Nat) :
    rev32 v = maskWord (fun k => (v / 2 ^ (31 - k)) % 2 == 1) := by
  unfold rev32 maskWord
  have hstep : ∀ n acc,
      (List.range n).foldl
        (fun a k => if (v / 2 ^ (31 - k)) % 2 == 1 then a + 2 ^ k else a) acc < acc + 2 ^ n := by
    intro n
    induction n with
    | zero => intro acc; simp
    | succ n ih =>
      intro acc
      rw [List.range_succ, List.foldl_append]
      simp only [List.foldl_cons, List.foldl_nil, Nat.pow_succ]
      have := ih acc
      split <;> omega
  have hlt : (List.range 32).foldl
      (fun acc k => if (v / 2 ^ (31 - k)) % 2 == 1 then acc + 2 ^ k else acc) 0 < 2 ^ 32 := by
    simpa using hstep 32 0
  rw [Nat.mod_eq_of_lt hlt]

private theorem bvRev32_bit (v : BitVec 32) (p : BitVec 5) :
    (((bvRev32 v >>> p) &&& 1#32) == 1#32) = (((v >>> (31#5 - p)) &&& 1#32) == 1#32) := by
  unfold bvRev32; bv_decide

private theorem bvRev32_toNat (v : BitVec 32) : (bvRev32 v).toNat = rev32 v.toNat := by
  let f : Nat → Bool := fun k => (v.toNat / 2 ^ (31 - k)) % 2 == 1
  rw [rev32_eq_maskWord]
  have hlt : maskWord f < 2 ^ 32 := Nat.mod_lt _ (by decide)
  apply bv32_toNat_eq_of_ownerWordBit (bvRev32 v) (maskWord f) hlt
  intro p hp
  rw [ownerWordBit_of_bv _ p hp, bvRev32_bit v (BitVec.ofNat 5 p), ownerWordBit_maskWord f p hp]
  have hof : BitVec.ofNat 5 (31 - p) = 31#5 - BitVec.ofNat 5 p := by
    apply BitVec.eq_of_toNat_eq
    simp [Nat.mod_eq_of_lt hp]; omega
  rw [← hof, ← ownerWordBit_of_bv v (31 - p) (by omega)]
  unfold ownerWordBit
  simp only [f, Nat.mod_eq_of_lt v.isLt, Nat.mod_eq_of_lt (show 31 - p < 32 by omega)]

private theorem bvRotl32_bit (v : BitVec 32) (b p : BitVec 5) :
    (((bvRotl32 v b >>> p) &&& 1#32) == 1#32) = (((v >>> (p - b)) &&& 1#32) == 1#32) := by
  unfold bvRotl32; bv_decide

private theorem bvLowMask32_bit (c : BitVec 6) (p : BitVec 5) :
    (((bvLowMask32 c >>> p) &&& 1#32) == 1#32) = BitVec.ult (p.zeroExtend 6) c := by
  unfold bvLowMask32; bv_decide

private theorem bvSideLow_bit (sc : BitVec 3) (hsc : BitVec.ule sc 4#3 = true) (j : BitVec 5) :
    ((((1#32 <<< sc.zeroExtend 5) - 1#32) >>> j &&& 1#32) == 1#32) =
      BitVec.ult j (sc.zeroExtend 5) := by
  bv_decide

private theorem bvSideBits_bit (sd : BitVec 8) (sc : BitVec 3) (sopt : BitVec 1)
    (hsc : BitVec.ule sc 4#3 = true) (j : BitVec 5) :
    let dbits : BitVec 4 := 8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4
    let sideLow : BitVec 32 := (1#32 <<< sc.zeroExtend 5) - 1#32
    let sideBits : BitVec 32 := ((sd >>> dbits).zeroExtend 32) &&& sideLow
    (((sideBits >>> j) &&& 1#32) == 1#32) =
      (BitVec.ult j (sc.zeroExtend 5) &&
        (((sd >>> (dbits.zeroExtend 5 + j)) &&& 1#8) == 1#8)) := by
  bv_decide

private theorem bvSideDelay_toNat (sd : BitVec 8) (sc : BitVec 3) (sopt : BitVec 1)
    (hsc : BitVec.ule sc 4#3 = true) :
    let dbits : BitVec 4 := 8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4
    let dmask : BitVec 8 := if dbits == 8#4 then 0xFF#8 else (1#8 <<< dbits) - 1#8
    (sd &&& dmask).toNat = sd.toNat % (2 ^ (8 - sc.toNat - sopt.toNat)) := by
  have hscN : sc.toNat ≤ 4 := by simpa [BitVec.ule] using hsc
  have hsoN : sopt.toNat ≤ 1 := by have := sopt.isLt; omega
  have hdb : (8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4).toNat = 8 - sc.toNat - sopt.toNat := by
    simp [BitVec.toNat_setWidth]; omega
  dsimp only
  split
  · rename_i h8
    have hd8 : 8 - sc.toNat - sopt.toNat = 8 := by
      have : (8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4).toNat = 8 := by
        simpa using congrArg BitVec.toNat (beq_iff_eq.mp h8)
      omega
    rw [hd8, Nat.mod_eq_of_lt sd.isLt]
    have : sd &&& 0xFF#8 = sd := by bv_decide
    rw [this]
  · rename_i hne
    have hlt8 : 8 - sc.toNat - sopt.toNat < 8 := by
      have : (8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4).toNat ≠ 8 := fun he =>
        hne (beq_iff_eq.mpr (BitVec.eq_of_toNat_eq (by simpa using he)))
      omega
    have hp2 : 2 ^ (8 - sc.toNat - sopt.toNat) < 256 :=
      Nat.pow_lt_pow_right (by decide) hlt8
    have hp1 : 1 ≤ 2 ^ (8 - sc.toNat - sopt.toNat) := Nat.one_le_two_pow
    have hm : ((1#8 <<< (8#4 - sc.zeroExtend 4 - sopt.zeroExtend 4)) - 1#8).toNat =
        2 ^ (8 - sc.toNat - sopt.toNat) - 1 := by
      simp [Nat.shiftLeft_eq, hdb, Nat.mod_eq_of_lt hp2]; omega
    rw [BitVec.toNat_and, hm, Nat.and_two_pow_sub_one_eq_mod]

private theorem bvOwnerAt_toNat (lo hi : BitVec 32) (p : Nat) (hp : p < 32) :
    (bvOwnerAt lo hi (BitVec.ofNat 5 p)).toNat = ownerAt lo.toNat hi.toNat p := by
  unfold bvOwnerAt ownerAt
  rw [Nat.mod_eq_of_lt hp]
  have hsh : ((BitVec.ofNat 5 p &&& 15#5) <<< 1#5).toNat = 2 * (p % 16) := by
    have hlt : p % 16 < 16 := Nat.mod_lt _ (by decide)
    have ha : p &&& 15 = p % 16 := Nat.and_two_pow_sub_one_eq_mod p 4
    simp [Nat.shiftLeft_eq, Nat.mod_eq_of_lt hp, ha]; omega
  have hult : BitVec.ult (BitVec.ofNat 5 p) 16#5 = decide (p < 16) := by
    simp [BitVec.ult, Nat.mod_eq_of_lt hp]
  rw [hult]
  have ha3 : ∀ x : Nat, x &&& 3 = x % 4 := fun x => Nat.and_two_pow_sub_one_eq_mod x 2
  have hshN : ((p % 32 &&& 15) <<< 1) % 32 = 2 * (p % 16) := by
    simpa [Nat.mod_eq_of_lt hp] using hsh
  by_cases hlt : p < 16
  · simp [hlt, BitVec.toNat_setWidth, Nat.shiftRight_eq_div_pow, ha3, hshN]
  · simp [hlt, BitVec.toNat_setWidth, Nat.shiftRight_eq_div_pow, ha3, hshN]

private theorem sub_bv5_toNat (p b : Nat) (hp : p < 32) (hb : b < 32) :
    (BitVec.ofNat 5 p - BitVec.ofNat 5 b).toNat = (p + 32 - b) % 32 := by
  simp [Nat.mod_eq_of_lt hp, Nat.mod_eq_of_lt hb]; omega

private theorem bv_ext_toNat (w : BitVec n) (s m : Nat) :
    (w.extractLsb' s m).toNat = (w.toNat / 2 ^ s) % 2 ^ m := by
  rw [BitVec.extractLsb'_toNat, Nat.shiftRight_eq_div_pow]

private theorem bv_eq_ofNat_iff {n : Nat} (x : BitVec n) (k : Nat) (hk : k < 2 ^ n) :
    (x == BitVec.ofNat n k) = (x.toNat == k) := by
  apply Bool.eq_iff_iff.mpr
  simp [← BitVec.toNat_inj, Nat.mod_eq_of_lt hk]

private theorem bv_ne_ofNat_iff {n : Nat} (x : BitVec n) (k : Nat) (hk : k < 2 ^ n) :
    (x != BitVec.ofNat n k) = (x.toNat != k) := by
  simp [bne, bv_eq_ofNat_iff x k hk]

private theorem bv_ult_ofNat_iff {n : Nat} (x : BitVec n) (k : Nat) (hk : k < 2 ^ n) :
    BitVec.ult x (BitVec.ofNat n k) = decide (x.toNat < k) := by
  simp [BitVec.ult, Nat.mod_eq_of_lt hk]

private theorem bvIsPhaseClean_of_decode (w : BitVec 32)
    (hsupp : isPhaseSupportedInstr (decodeWord w.toNat) = true)
    (hclean : isMovSrcCleanWord w.toNat = true) :
    bvIsPhaseCleanWord w = true := by
  unfold bvIsPhaseCleanWord
  have h1 : (w.extractLsb' 27 5).toNat = (w.toNat / 2 ^ 27) % 32 := bv_ext_toNat w 27 5
  have h2 : (w.extractLsb' 0 19).toNat = w.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat]; simp
  have hcond : ((w.extractLsb' 0 19).extractLsb' 15 4).toNat = ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 := by
    rw [bv_ext_toNat, h2]
  have hsel : ((w.extractLsb' 0 19).extractLsb' 10 5).toNat = ((w.toNat % 2 ^ 19) / 2 ^ 10) % 32 := by
    rw [bv_ext_toNat, h2]
  have hmop : ((w.extractLsb' 0 19).extractLsb' 13 2).toNat = ((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 := by
    rw [bv_ext_toNat, h2]
  have hsrc : ((w.extractLsb' 0 19).extractLsb' 9 4).toNat = ((w.toNat % 2 ^ 19) / 2 ^ 9) % 16 := by
    rw [bv_ext_toNat, h2]
  have hb18 : ((w.extractLsb' 0 19).extractLsb' 18 1).toNat = ((w.toNat % 2 ^ 19) / 2 ^ 18) % 2 := by
    rw [bv_ext_toNat, h2]
  let opB := w.extractLsb' 27 5
  let f15B := (w.extractLsb' 0 19).extractLsb' 15 4
  let f10B := (w.extractLsb' 0 19).extractLsb' 10 5
  let f13B := (w.extractLsb' 0 19).extractLsb' 13 2
  let f9B := (w.extractLsb' 0 19).extractLsb' 9 4
  let f18B := (w.extractLsb' 0 19).extractLsb' 18 1
  change (let op := opB; let x := w.extractLsb' 0 19; _) = true
  dsimp only
  simp only [
    bv_eq_ofNat_iff opB 0 (by decide), bv_eq_ofNat_iff opB 3 (by decide),
    bv_eq_ofNat_iff opB 5 (by decide), bv_eq_ofNat_iff opB 6 (by decide),
    bv_eq_ofNat_iff opB 8 (by decide), bv_eq_ofNat_iff opB 9 (by decide),
    bv_eq_ofNat_iff opB 10 (by decide),
    bv_eq_ofNat_iff f15B 0 (by decide), bv_eq_ofNat_iff f15B 1 (by decide),
    bv_eq_ofNat_iff f15B 2 (by decide), bv_eq_ofNat_iff f15B 3 (by decide),
    bv_eq_ofNat_iff f15B 4 (by decide), bv_eq_ofNat_iff f15B 7 (by decide),
    bv_eq_ofNat_iff f15B 8 (by decide),
    bv_ult_ofNat_iff f15B 4 (by decide),
    bv_ne_ofNat_iff f10B 1 (by decide),
    bv_eq_ofNat_iff f13B 0 (by decide), bv_ne_ofNat_iff f13B 3 (by decide),
    bv_eq_ofNat_iff f9B 0 (by decide), bv_eq_ofNat_iff f9B 1 (by decide),
    bv_eq_ofNat_iff f9B 2 (by decide), bv_eq_ofNat_iff f9B 3 (by decide),
    bv_eq_ofNat_iff f9B 7 (by decide), bv_eq_ofNat_iff f9B 8 (by decide),
    bv_eq_ofNat_iff f18B 0 (by decide),
    opB, f15B, f10B, f13B, f9B, f18B,
    h1, hcond, hsel, hmop, hsrc, hb18]
  unfold decodeWord isPhaseSupportedInstr at hsupp
  unfold isMovSrcCleanWord at hclean
  dsimp only at hsupp hclean
  have hf18 : ((w.toNat % 2 ^ 19) / 2 ^ 18) % 2 < 2 := Nat.mod_lt _ (by decide)
  match hop : (w.toNat / 2 ^ 27) % 32 with
  | 0 =>
    simp only [hop, beq_self_eq_true, ↓reduceIte] at hsupp ⊢
    match hf15 : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 with
    | 0 =>
      simp only [hf15] at hsupp ⊢
      by_cases h : ((w.toNat % 2 ^ 19) / 2 ^ 10) % 32 = 1 <;> simp_all
    | 1 | 2 | 3 => simp
    | _ + 4 => simp [hf15] at hsupp
  | 3 =>
    simp only [hop] at hsupp ⊢
    by_cases h4 : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 4
    · simp [h4]
    · by_cases hl : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 < 4
      · simp [hl]
      · by_cases h8 : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 8
        · simp [h8]
        · simp [h4, hl, h8] at hsupp
  | 5 => rfl
  | 6 =>
    simp only [hop] at hsupp hclean ⊢
    by_cases h3 : ((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 = 3
    · simp [h3] at hsupp
    · have hne3 : (((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 != 3) = true := bne_iff_ne.mpr h3
      simp only [show (6 == 0) = false by decide, show (6 == 3) = false by decide,
        show (6 == 5) = false by decide, show (6 == 6) = true by decide,
        Bool.false_eq_true, ↓reduceIte, hne3, Bool.true_and]
      by_cases hnop : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 8 ∧
          ((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 = 0 ∧ ((w.toNat % 2 ^ 19) / 2 ^ 9) % 16 = 8
      · simp [hnop.1, hnop.2.1, hnop.2.2]
      · simp only [show (6 == 6) = true by decide, hne3, Bool.and_self, ↓reduceIte] at hclean
        simp only [hclean, Bool.and_true]
        by_cases hl : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 < 4
        · simp [hl]
        · by_cases h7 : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 7
          · simp [h7]
          · have hnb : (((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 == 8 &&
                ((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 == 0 &&
                ((w.toNat % 2 ^ 19) / 2 ^ 9) % 16 == 8) = false := by
              by_cases a : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 8 <;>
              by_cases b : ((w.toNat % 2 ^ 19) / 2 ^ 13) % 4 = 0 <;>
              by_cases c : ((w.toNat % 2 ^ 19) / 2 ^ 9) % 16 = 8 <;> simp_all
            simp [h3, hnb, hl, h7] at hsupp
  | 8 =>
    simp only [hop] at hsupp ⊢
    by_cases h1 : ((w.toNat % 2 ^ 19) / 2 ^ 18) % 2 = 1
    · simp [h1] at hsupp
    · have h0 : ((w.toNat % 2 ^ 19) / 2 ^ 18) % 2 = 0 := by omega
      simp [h0]
  | 9 => rfl
  | 10 => rfl
  | 1 | 4 | 7 | 11 | 12 | _ + 13 => simp [hop] at hsupp
  | 2 =>
    simp only [hop] at hsupp
    by_cases h4 : ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 4 <;> simp [h4] at hsupp

/-! ## Machine-Extracted Silicon RTL Trace Model (`runRtlChipCycles`) -/

/-- Runtime state of the shipping `ttihp27a` core + registered IMEM fetch latch +
TX FIFO (at arbitrary `cfg.fifoDepth`, including shipping `8`) + chip `pin_out`. -/
structure RtlTraceState where
  pc : BitVec 10
  r0 : BitVec 16
  r1 : BitVec 16
  r2 : BitVec 16
  r3 : BitVec 16
  osr : BitVec 32
  osrCnt : BitVec 6
  txFifo : List (BitVec 32)
  cnt : BitVec 16
  facc : BitVec 8
  dcnt : BitVec 8
  halted : BitVec 1
  fault : BitVec 1
  stalled : BitVec 1
  tblPend : BitVec 1
  pinOut : BitVec 32
  pinOe : BitVec 8
  padOut : BitVec 8
  padOe : BitVec 8
  /-- Registered 1-cycle single-port SRAM read output (`pe_imem.bank_rdata[32*c +: 32]`). -/
  fetchedInstr : BitVec 32
  deriving DecidableEq, Repr

/-- Per-cycle external environment fed directly to `rtlCoreStep` and `rtlChipPinStep`. -/
structure RtlCycleEnv where
  rstN : Bool
  enable : Bool
  restart : Bool
  hostPush : Option (BitVec 32)
  hostPoutWrite : Bool
  hostPoutVal : BitVec 32
  otherOutEn : Fin 3 → BitVec 32
  otherOutVal : Fin 3 → BitVec 32
  lineMask : BitVec 32
  lineVal : BitVec 32
  linePadMaskD : BitVec 8 := 0#8
  linePadValD : BitVec 8 := 0#8
  odMask : BitVec 8
  pinsIn : BitVec 32
  flags : BitVec 8
  isr : BitVec 32
  isrCnt : BitVec 6
  z : BitVec 1
  c : BitVec 1
  t : BitVec 1
  inWait : BitVec 1
  wprev : BitVec 1
  wevent : BitVec 1
  lr : BitVec 10
  tcnt : BitVec 16
  crc : BitVec 32
  crcPend : BitVec 1
  crcFbq : BitVec 1
  crcWQ : BitVec 5
  crcPmQ : BitVec 32
  resN : BitVec 2
  resV : BitVec 2
  lineRoom : BitVec 1
  lineOk : BitVec 1
  lineK : BitVec 6
  lineT : BitVec 1
  lineRxVal : BitVec 32

/-- Well-formedness of `ProgramImage` + `CoreConfig` on the shipping 3-core chip (`coreIdx < 3`). -/
structure ValidRtlCfg (prog : ProgramImage) (cfg : CoreConfig) : Prop where
  coreLt3 : prog.coreIdx < 3
  entryLt : prog.entry < 1024
  wrapBotLt : prog.wrapBottom < 1024
  wrapTopLt : prog.wrapTop < 1024
  words32 : ∀ w ∈ prog.words, w < 2 ^ 32
  divIntLt : cfg.divInt < 65536
  divFracLt : cfg.divFrac < 256
  outBaseLt : cfg.outBase < 32
  outCountLe : cfg.outCount ≤ 32
  sideBaseLt : cfg.sideBase < 32
  sideCountLe : cfg.sideCount ≤ 4
  sidePindirFalse : cfg.sidePindir = false
  txPinLt : cfg.txPin < 32
  ownerLoLt : cfg.ownerLo < 2 ^ 32
  ownerHiLt : cfg.ownerHi < 2 ^ 32

/-- Clean supported instruction predicate at `pc` (`isPhaseSupportedInstr ∧ isMovSrcCleanWord`). -/
def ProgramCleanAt (prog : ProgramImage) (pc : Nat) : Prop :=
  isPhaseSupportedInstr (decodeWord (prog.fetch pc)) = true ∧
  isMovSrcCleanWord (prog.fetch pc) = true

/-- Environment contract for the machine-extracted RTL trace. -/
structure RtlEnvContractStep (cfg : CoreConfig) (e : RtlCycleEnv) : Prop where
  rstN : e.rstN = true
  enable : e.enable = true
  restart : e.restart = false
  hostPoutWrite : e.hostPoutWrite = false
  lineMaskTxOff : ((e.lineMask >>> BitVec.ofNat 5 cfg.txPin) &&& 1#32) = 0#32
  odMaskTxOff : cfg.txPin < 8 → ((e.odMask >>> BitVec.ofNat 3 cfg.txPin) &&& 1#8) = 0#8
  linePadMaskDTxOff : cfg.txPin < 8 → ((e.linePadMaskD >>> BitVec.ofNat 3 cfg.txPin) &&& 1#8) = 0#8
  linePadValDTxOff : cfg.txPin < 8 → ((e.linePadValD >>> BitVec.ofNat 3 cfg.txPin) &&& 1#8) = 0#8

def RtlEnvContract (cfg : CoreConfig) (env : Nat → RtlCycleEnv) : Prop :=
  ∀ t, RtlEnvContractStep cfg (env t)

def mkCoreIn (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) : RtlCoreIn :=
  let (bsel, bwe, boff, bwdata) := match e.hostPush with
    | some w => (1#1, 1#1, 0x10#5, w)
    | none => (0#1, 0#1, 0#5, 0#32)
  {
    pc := s.pc, r0 := s.r0, r1 := s.r1, r2 := s.r2, r3 := s.r3
    osr := s.osr, osr_cnt := s.osrCnt
    isr := e.isr, isr_cnt := e.isrCnt
    cnt := s.cnt, facc := s.facc, dcnt := s.dcnt
    halted := s.halted, fault := s.fault, stalled := s.stalled, tbl_pend := s.tblPend
    z := e.z, c := e.c, t := e.t, in_wait := e.inWait, wprev := e.wprev, wevent := e.wevent
    lr := e.lr, tcnt := e.tcnt
    crc := e.crc, crc_pend := e.crcPend, crc_fbq := e.crcFbq, crc_w_q := e.crcWQ, crc_pm_q := e.crcPmQ
    res_n := e.resN, res_v := e.resV
    div_int := BitVec.ofNat 16 cfg.divInt
    div_frac := BitVec.ofNat 8 cfg.divFrac
    out_base := BitVec.ofNat 5 cfg.outBase
    out_count := BitVec.ofNat 6 cfg.outCount
    set_base := 0#5, set_count := 0#3
    side_base := BitVec.ofNat 5 cfg.sideBase
    side_count := BitVec.ofNat 3 cfg.sideCount
    side_opt := if cfg.sideOpt then 1#1 else 0#1
    side_pindir := if cfg.sidePindir then 1#1 else 0#1
    in_base := 0#5
    out_shr := if cfg.outShr then 1#1 else 0#1
    in_shr := 0#1
    autopull := if cfg.autopull then 1#1 else 0#1
    autopush := 0#1
    fjoin := 0#1
    pull_thresh := BitVec.ofNat 5 cfg.pullThresh
    push_thresh := 0#5
    entry := BitVec.ofNat 10 prog.entry
    wrap_bottom := BitVec.ofNat 10 prog.wrapBottom
    wrap_top := BitVec.ofNat 10 prog.wrapTop
    crc_poly := 0#16, crc_poly_hi := 0#16, crc_w := 0#5, in_tap := 0#1, out_tap := 0#1
    rst_n := if e.rstN then 1#1 else 0#1
    enable := if e.enable then 1#1 else 0#1
    restart := if e.restart then 1#1 else 0#1
    fifo_clear := 0#1
    instr := s.fetchedInstr
    pins_in := e.pinsIn
    pin_out_cur := s.pinOut
    flags := e.flags
    bus_sel := bsel, bus_off := boff, bus_we := bwe, bus_wdata := bwdata
    bus_commit := 0#1, bus_snap := 0#1, bus_cancel := 0#1
    line_room := e.lineRoom, line_ok := e.lineOk, line_k := e.lineK, line_t := e.lineT, line_val := e.lineRxVal
    pq_head := s.txFifo.headD 0#32
    pq_empty := if s.txFifo.isEmpty then 1#1 else 0#1
    rx_block := 0#1
    txf_level := BitVec.ofNat 4 s.txFifo.length
    rxf_level := 0#4
    txf_head := s.txFifo.headD 0#32
    rxf_head := 0#32
    rxf_head2 := 0#32
  }

def mkChipPinIn (coreIdx : Fin 3) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) (co : RtlCoreOut) : RtlChipPinIn :=
  let enOf (k : Fin 3) := if k == coreIdx then co.wr_out_en else e.otherOutEn k
  let valOf (k : Fin 3) := if k == coreIdx then co.wr_out_val else e.otherOutVal k
  {
    pin_out := s.pinOut, pin_oe := s.pinOe
    pad_out := s.padOut, pad_oe := s.padOe
    pin_owner_lo := BitVec.ofNat 32 cfg.ownerLo
    pin_owner_hi := BitVec.ofNat 32 cfg.ownerHi
    od_mask := e.odMask
    rst_n := if e.rstN then 1#1 else 0#1
    bus_addr := if e.hostPoutWrite then 0x0809#16 else 0x0800#16
    bus_we := if e.hostPoutWrite then 1#1 else 0#1
    bus_wdata := e.hostPoutVal
    c0_out_en := enOf 0, c0_out_val := valOf 0, c0_oe_en := 0#32, c0_oe_val := 0#32
    c1_out_en := enOf 1, c1_out_val := valOf 1, c1_oe_en := 0#32, c1_oe_val := 0#32
    c2_out_en := enOf 2, c2_out_val := valOf 2, c2_oe_en := 0#32, c2_oe_val := 0#32
    line_mask := e.lineMask, line_val_o := e.lineVal
    line_pad_mask_d := e.linePadMaskD, line_pad_val_d := e.linePadValD
  }

/-- One clock cycle executed directly by Yosys-extracted `src/pe_core.sv` (`rtlCoreStep`)
and `src/pe_chip.sv` (`rtlChipPinStep`), plus registered 1-cycle IMEM bank fetch and
start-of-cycle-judged TX FIFO queue (`formal/fifos.sby`, depth `cfg.fifoDepth`). -/
def stepRtlChip (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) : RtlTraceState :=
  let co := rtlCoreStep coreIdx (mkCoreIn prog cfg s e)
  let po := rtlChipPinStep (mkChipPinIn coreIdx cfg s e co)
  let afterPop := if co.fifo_core_pop == 1#1 then s.txFifo.tail else s.txFifo
  let nextFifo :=
    if !e.rstN then []
    else match e.hostPush with
      | some w => if s.txFifo.length < cfg.fifoDepth then afterPop ++ [w] else afterPop
      | none => afterPop
  {
    pc := co.next_pc
    r0 := co.next_r0, r1 := co.next_r1, r2 := co.next_r2, r3 := co.next_r3
    osr := co.next_osr, osrCnt := co.next_osr_cnt
    txFifo := nextFifo
    cnt := co.next_cnt, facc := co.next_facc, dcnt := co.next_dcnt
    halted := co.next_halted, fault := co.next_fault, stalled := co.next_stalled
    tblPend := co.next_tbl_pend
    pinOut := po.next_pin_out, pinOe := po.next_pin_oe
    padOut := po.next_pad_out, padOe := po.next_pad_oe
    fetchedInstr := BitVec.ofNat 32 (prog.fetch co.fetch_addr.toNat)
  }

def runRtlChipCycles (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlTraceState) (env : Nat → RtlCycleEnv) : Nat → RtlTraceState
  | 0 => s0
  | n + 1 => stepRtlChip coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env n) (env n)

def rtlEventOccurs (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) (ev : EventSpec) : Bool :=
  let co := rtlCoreStep coreIdx (mkCoreIn prog cfg s e)
  s.pc.toNat == ev.pc &&
  match ev.kind with
  | .attempt => co.exec == 1#1
  | .complete => co.commit == 1#1

def rtlObservedPad (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) : Bool :=
  let co := rtlCoreStep coreIdx (mkCoreIn prog cfg s e)
  let po := rtlChipPinStep (mkChipPinIn coreIdx cfg s e co)
  chipPadBit po (BitVec.ofNat 5 cfg.txPin)

def absState (s : RtlTraceState) : CoreState :=
  {
    pc := s.pc.toNat
    r0 := s.r0.toNat, r1 := s.r1.toNat, r2 := s.r2.toNat, r3 := s.r3.toNat
    osr := s.osr.toNat, osrCnt := s.osrCnt.toNat
    txFifo := s.txFifo.map BitVec.toNat
    divider := ⟨s.cnt.toNat, s.facc.toNat⟩
    dcnt := s.dcnt.toNat
    halted := s.halted == 1#1
    fault := s.fault == 1#1
    stalled := s.stalled == 1#1
    pinOut := s.pinOut.toNat
  }

def absEnv (cfg : CoreConfig) (e : RtlCycleEnv) : CycleEnv :=
  {
    rstN := e.rstN, enable := e.enable, restart := e.restart
    hostPush := e.hostPush.map BitVec.toNat
    hostPcWrite := none, hostCfgWrite := false, hostImemWrite := false
    hostPoutWrite := e.hostPoutWrite, hostPoutVal := e.hostPoutVal.toNat
    lineMaskTx := ((e.lineMask >>> BitVec.ofNat 5 cfg.txPin) &&& 1#32) == 1#32
    odMaskTx := if cfg.txPin < 8 then ((e.odMask >>> BitVec.ofNat 3 cfg.txPin) &&& 1#8) == 1#8 else false
    otherPinWrites := fun j =>
      if hj : j.val < 3 then
        ⟨(e.otherOutEn ⟨j.val, hj⟩).toNat, (e.otherOutVal ⟨j.val, hj⟩).toNat, 0, 0⟩
      else ⟨0, 0, 0, 0⟩
  }

/-- Architectural invariant maintained across every clock cycle by `stepRtlChip`. -/
structure RtlStateInv (prog : ProgramImage) (s : RtlTraceState) : Prop where
  osrCntLe : s.osrCnt.toNat ≤ 32
  tblPendZero : s.tblPend = 0#1
  fetchSynced : s.fetchedInstr = BitVec.ofNat 32 (prog.fetch s.pc.toNat)

theorem absEnv_satisfies_contract (cfg : CoreConfig) (e : RtlCycleEnv)
    (he : RtlEnvContractStep cfg e) :
    EnvContractStep (absEnv cfg e) := by
  refine ⟨he.rstN, he.enable, he.restart, rfl, rfl, rfl, he.hostPoutWrite, ?_, ?_⟩
  · simp only [absEnv, he.lineMaskTxOff]; rfl
  · simp only [absEnv]
    split
    · rename_i h8; simp only [he.odMaskTxOff h8]; rfl
    · rfl

/-- Per-pin registered pad invariant (`v0.4` `src/pe_chip.sv:229-233`):
for an active push-pull `UIO` pin (`txPin < 8`), the registered `pad_out[txPin]`
flop tracks `pin_out[txPin]` with zero added pin latency. -/
def padBitSynced (txPin : Nat) (s : RtlTraceState) : Prop :=
  txPin < 8 →
    (((s.padOut >>> BitVec.ofNat 3 txPin) &&& 1#8) == 1#8) =
      (((s.pinOut >>> BitVec.ofNat 5 txPin) &&& 1#32) == 1#32)

private theorem rtlChip_padBit_matches_pinOut (i : RtlChipPinIn) (p : BitVec 5)
    (hpad : BitVec.ult p 8#5 = true →
      (((i.pad_out >>> p.truncate 3) &&& 1#8) == 1#8) = (((i.pin_out >>> p) &&& 1#32) == 1#32))
    (hline : ((i.line_mask >>> p) &&& 1#32) = 0#32) :
    chipPadBit (rtlChipPinStep i) p = (((i.pin_out >>> p) &&& 1#32) == 1#32) := by
  cases i
  simp only [chipPadBit, rtlChipPinStep] at *
  bv_decide

private theorem rtlChip_nextPadBit_matches_nextPinOut (i : RtlChipPinIn) (p : BitVec 5)
    (hr : i.rst_n = 1#1)
    (hp8 : BitVec.ult p 8#5 = true)
    (hod : ((i.od_mask >>> p.truncate 3) &&& 1#8) = 0#8)
    (hpm : ((i.line_pad_mask_d >>> p.truncate 3) &&& 1#8) = 0#8)
    (hpv : ((i.line_pad_val_d >>> p.truncate 3) &&& 1#8) = 0#8)
    (hnod : !((i.bus_we == 1#1) && (i.bus_addr == 0x0807#16)) = true) :
    ((((rtlChipPinStep i).next_pad_out >>> p.truncate 3) &&& 1#8) == 1#8) =
      ((((rtlChipPinStep i).next_pin_out >>> p) &&& 1#32) == 1#32) := by
  cases i
  simp -zeta only [rtlChipPinStep] at *
  bv_decide

theorem stepRtlChip_padBitSynced (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (htx : cfg.txPin < 32) (he : RtlEnvContractStep cfg e) :
    padBitSynced cfg.txPin (stepRtlChip coreIdx prog cfg s e) := by
  intro h8
  have hp8 : BitVec.ult (BitVec.ofNat 5 cfg.txPin) 8#5 = true := by
    simp [BitVec.ult, Nat.mod_eq_of_lt htx]; omega
  have ht3 : (BitVec.ofNat 5 cfg.txPin).truncate 3 = BitVec.ofNat 3 cfg.txPin := by
    apply BitVec.eq_of_toNat_eq; simp [Nat.mod_eq_of_lt h8]
  have h := rtlChip_nextPadBit_matches_nextPinOut
    (mkChipPinIn coreIdx cfg s e (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)))
    (BitVec.ofNat 5 cfg.txPin)
    (by simp [mkChipPinIn, he.rstN])
    hp8
    (by simp only [mkChipPinIn, ht3]; exact he.odMaskTxOff h8)
    (by simp only [mkChipPinIn, ht3]; exact he.linePadMaskDTxOff h8)
    (by simp only [mkChipPinIn, ht3]; exact he.linePadValDTxOff h8)
    (by simp [mkChipPinIn, he.hostPoutWrite])
  simpa [stepRtlChip, ht3] using h

theorem runRtlChipCycles_pos_padBitSynced (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlTraceState) (env : Nat → RtlCycleEnv)
    (htx : cfg.txPin < 32) (henv : RtlEnvContract cfg env) (n : Nat) (hn : 0 < n) :
    padBitSynced cfg.txPin (runRtlChipCycles coreIdx prog cfg s0 env n) := by
  cases n with
  | zero => omega
  | succ k => exact stepRtlChip_padBitSynced coreIdx prog cfg _ (env k) htx (henv k)

theorem rtlObservedPad_eq_observedTxPin (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (htx : cfg.txPin < 32) (hpad : padBitSynced cfg.txPin s) (he : RtlEnvContractStep cfg e) :
    rtlObservedPad coreIdx prog cfg s e = observedTxPin cfg (absState s) (absEnv cfg e) := by
  have hpad' := rtlChip_padBit_matches_pinOut
    (mkChipPinIn coreIdx cfg s e (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)))
    (BitVec.ofNat 5 cfg.txPin)
    (fun hult => by
      have h8 : cfg.txPin < 8 := by simpa [BitVec.ult, Nat.mod_eq_of_lt htx] using hult
      have ht3 : (BitVec.ofNat 5 cfg.txPin).truncate 3 = BitVec.ofNat 3 cfg.txPin := by
        apply BitVec.eq_of_toNat_eq
        simp [Nat.mod_eq_of_lt h8]
      simpa [mkChipPinIn, ht3] using hpad h8)
    he.lineMaskTxOff
  unfold rtlObservedPad observedTxPin
  rw [hpad']
  have hlm : (absEnv cfg e).lineMaskTx = false := by simp only [absEnv, he.lineMaskTxOff]; rfl
  have hom : (absEnv cfg e).odMaskTx = false := by
    simp only [absEnv]; split
    · rename_i h8; simp only [he.odMaskTxOff h8]; rfl
    · rfl
  rw [hlm, hom]
  simpa [absState] using (ownerWordBit_of_bv s.pinOut cfg.txPin htx).symm

/-! ## Unified Core Dispatch & Chip Pin-Ownership Equivalence -/

private theorem rtlCoreStep_refines_bv (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true) (hword : bvIsPhaseCleanWord i.instr = true) :
    projRtlOut (rtlCoreStep coreIdx i) = bvCoreStep (BitVec.ofNat 2 coreIdx.val) i := by
  match coreIdx with
  | ⟨0, _⟩ => exact rtlCore0_refines_bvStep i hpre hword
  | ⟨1, _⟩ => exact rtlCore1_refines_bvStep i hpre hword
  | ⟨2, _⟩ => exact rtlCore2_refines_bvStep i hpre hword

private theorem rtlCoreStep_exec_all (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true) :
    (rtlCoreStep coreIdx i).exec = (bvCoreStep (BitVec.ofNat 2 coreIdx.val) i).exec := by
  match coreIdx with
  | ⟨0, _⟩ => exact rtlCore0_exec_all_words i hpre
  | ⟨1, _⟩ => exact rtlCore1_exec_all_words i hpre
  | ⟨2, _⟩ => exact rtlCore2_exec_all_words i hpre

private theorem rtlCoreStep_noexec_all (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hno : (bvCoreStep (BitVec.ofNat 2 coreIdx.val) i).exec = 0#1) :
    projRtlOut (rtlCoreStep coreIdx i) = bvCoreStep (BitVec.ofNat 2 coreIdx.val) i := by
  match coreIdx with
  | ⟨0, _⟩ => exact rtlCore0_noexec_all_words i hpre hno
  | ⟨1, _⟩ => exact rtlCore1_noexec_all_words i hpre hno
  | ⟨2, _⟩ => exact rtlCore2_noexec_all_words i hpre hno

private theorem mkCoreIn_precond (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e) :
    rtlStepPrecond (mkCoreIn prog cfg s e) = true := by
  unfold rtlStepPrecond mkCoreIn
  have hs : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have ho : BitVec.ule (BitVec.ofNat 6 cfg.outCount) 32#6 = true := by
    simp [BitVec.ule]; have := hcfg.outCountLe; omega
  have hc : BitVec.ule s.osrCnt 32#6 = true := by
    simp [BitVec.ule]; exact hinv.osrCntLe
  cases e.hostPush <;>
    simp [he.rstN, he.restart, hinv.tblPendZero, hcfg.sidePindirFalse, hs, ho, hc]

private theorem fetch_lt_2_32 (prog : ProgramImage) (hw : ∀ w ∈ prog.words, w < 2 ^ 32) (pc : Nat) :
    prog.fetch pc < 2 ^ 32 := by
  unfold ProgramImage.fetch
  split
  · cases hget : prog.words[pc % 256]? with
    | none => decide
    | some w => exact hw w (List.mem_of_getElem? hget)
  · decide

private theorem bvChipPin_eq_ownerWord (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) (co : RtlCoreOut)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : ValidRtlCfg prog cfg) (he : RtlEnvContractStep cfg e)
    (ownW : SideWrites)
    (hEn : ∀ p < 32, ownerWordBit co.wr_out_en.toNat p = ownerWordBit ownW.outEn p)
    (hVal : ∀ p < 32, ownerWordBit co.wr_out_en.toNat p = true →
      ownerWordBit co.wr_out_val.toNat p = ownerWordBit ownW.outVal p) :
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co)).next_pin_out.toNat =
      ownerWord s.pinOut.toNat cfg.ownerLo cfg.ownerHi
        (fun j => if j == ownerSlot prog.coreIdx then ownW else (absEnv cfg e).otherPinWrites j) := by
  let pi := mkChipPinIn coreIdx cfg s e co
  have hnext : (rtlChipPinStep pi).next_pin_out = (rtlChipPinStep pi).pin_out_n :=
    rtlChip_nextPinOut_exact pi (by simp [pi, mkChipPinIn, he.rstN])
      (by simp [pi, mkChipPinIn, he.hostPoutWrite])
  rw [hnext]
  let wf : Fin 4 → SideWrites := fun j =>
    if j == ownerSlot prog.coreIdx then ownW else (absEnv cfg e).otherPinWrites j
  have hltOw : ownerWord s.pinOut.toNat cfg.ownerLo cfg.ownerHi wf < 2 ^ 32 :=
    Nat.mod_lt _ (by decide)
  apply bv32_toNat_eq_of_ownerWordBit _ (ownerWord s.pinOut.toNat cfg.ownerLo cfg.ownerHi wf) hltOw
  intro p hp
  rw [ownerWordBit_of_bv _ p hp, rtlChip_pinOut_bit_exact pi (BitVec.ofNat 5 p),
    ownerWordBit_ownerWord s.pinOut.toNat cfg.ownerLo cfg.ownerHi wf p hp]
  dsimp only [wf]
  unfold bvOwnerBit ownerBit
  dsimp only
  have hoa : (bvOwnerAt pi.pin_owner_lo pi.pin_owner_hi (BitVec.ofNat 5 p)).toNat =
      ownerAt cfg.ownerLo cfg.ownerHi p := by
    have := bvOwnerAt_toNat (BitVec.ofNat 32 cfg.ownerLo) (BitVec.ofNat 32 cfg.ownerHi) p hp
    simpa [pi, mkChipPinIn, Nat.mod_eq_of_lt hcfg.ownerLoLt, Nat.mod_eq_of_lt hcfg.ownerHiLt] using this
  have hlt4 : ownerAt cfg.ownerLo cfg.ownerHi p < 4 := Nat.mod_lt _ (by decide)
  have hslot : ownerSlot (ownerAt cfg.ownerLo cfg.ownerHi p) = ⟨ownerAt cfg.ownerLo cfg.ownerHi p, hlt4⟩ := by
    unfold ownerSlot; simp [Nat.mod_eq_of_lt hlt4]
  have hcslot : ownerSlot prog.coreIdx = ⟨coreIdx.val, by omega⟩ := by
    unfold ownerSlot; simp [← hidx, Nat.mod_eq_of_lt (show coreIdx.val < 4 by omega)]
  have hb0 := bv_eq_ofNat_iff (bvOwnerAt pi.pin_owner_lo pi.pin_owner_hi (BitVec.ofNat 5 p)) 0 (by decide)
  have hb1 := bv_eq_ofNat_iff (bvOwnerAt pi.pin_owner_lo pi.pin_owner_hi (BitVec.ofNat 5 p)) 1 (by decide)
  have hb2 := bv_eq_ofNat_iff (bvOwnerAt pi.pin_owner_lo pi.pin_owner_hi (BitVec.ofNat 5 p)) 2 (by decide)
  rw [hb0, hb1, hb2, hoa, hslot, hcslot]
  have hstepK : ∀ (k : Fin 3),
      (if ownerWordBit (if k == coreIdx then co.wr_out_en else e.otherOutEn k).toNat p
       then ownerWordBit (if k == coreIdx then co.wr_out_val else e.otherOutVal k).toNat p
       else ownerWordBit s.pinOut.toNat p) =
      (if ownerWordBit (if (⟨k.val, by omega⟩ : Fin 4) == ⟨coreIdx.val, by omega⟩ then ownW
          else (absEnv cfg e).otherPinWrites ⟨k.val, by omega⟩).outEn p
       then ownerWordBit (if (⟨k.val, by omega⟩ : Fin 4) == ⟨coreIdx.val, by omega⟩ then ownW
          else (absEnv cfg e).otherPinWrites ⟨k.val, by omega⟩).outVal p
       else ownerWordBit s.pinOut.toNat p) := by
    intro k
    by_cases hk : k = coreIdx
    · subst hk; simp only [beq_self_eq_true, ↓reduceIte, hEn p hp]
      split
      · rename_i he'; exact hVal p hp (by rw [hEn p hp]; exact he')
      · rfl
    · have hne4 : (⟨k.val, by omega⟩ : Fin 4) ≠ ⟨coreIdx.val, by omega⟩ := fun h =>
        hk (Fin.ext (congrArg (Fin.val (n := 4)) h))
      simp [beq_eq_false_iff_ne.mpr hk, beq_eq_false_iff_ne.mpr hne4, absEnv, k.isLt]
  clear hslot hcslot hoa hb0 hb1 hb2
  have ho_cases : ownerAt cfg.ownerLo cfg.ownerHi p = 0 ∨ ownerAt cfg.ownerLo cfg.ownerHi p = 1 ∨
      ownerAt cfg.ownerLo cfg.ownerHi p = 2 ∨ ownerAt cfg.ownerLo cfg.ownerHi p = 3 := by omega
  rcases ho_cases with ho | ho | ho | ho
  · simp only [ho]
    dsimp only [pi, mkChipPinIn]
    simp only [beq_self_eq_true, ↓reduceIte, ← ownerWordBit_of_bv _ p hp]
    exact hstepK 0
  · simp only [ho]
    dsimp only [pi, mkChipPinIn]
    simp only [show (1 == 0) = false by decide, beq_self_eq_true, Bool.false_eq_true, ↓reduceIte,
      ← ownerWordBit_of_bv _ p hp]
    exact hstepK 1
  · simp only [ho]
    dsimp only [pi, mkChipPinIn]
    simp only [show (2 == 0) = false by decide, show (2 == 1) = false by decide,
      beq_self_eq_true, Bool.false_eq_true, ↓reduceIte, ← ownerWordBit_of_bv _ p hp]
    exact hstepK 2
  · simp only [ho]
    have hne4 : (⟨3, by decide⟩ : Fin 4) ≠ ⟨coreIdx.val, by omega⟩ := fun h => by
      have := congrArg (Fin.val (n := 4)) h; dsimp at this; omega
    dsimp only [pi, mkChipPinIn]
    simp only [show (3 == 0) = false by decide, show (3 == 1) = false by decide,
      show (3 == 2) = false by decide, Bool.false_eq_true, ↓reduceIte,
      beq_eq_false_iff_ne.mpr hne4, absEnv, show ¬ (3 < 3) by decide,
      ← ownerWordBit_of_bv _ p hp]
    simp [ownerWordBit]

/-! ## Modular `bvCoreStep ↔ evalCycle` Equivalence Helpers -/

private theorem bv_flag1_eq (b : BitVec 1) : (b == 0#1) = !(b == 1#1) := by
  match b with | 0#1 => rfl | 1#1 => rfl

private theorem bv_div_eq (cfg : CoreConfig) (s : RtlTraceState)
    (hdi : cfg.divInt < 65536) (hdf : cfg.divFrac < 256) :
    let fsum : BitVec 9 := s.facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9
    let nCnt := if s.cnt == 0#16 then BitVec.ofNat 16 cfg.divInt - 1#16 + (fsum.extractLsb' 8 1).zeroExtend 16 else s.cnt - 1#16
    let nFacc := if s.cnt == 0#16 then fsum.truncate 8 else s.facc
    Divider.mk nCnt.toNat nFacc.toNat = dividerStep cfg.divInt cfg.divFrac ⟨s.cnt.toNat, s.facc.toNat⟩ := by
  unfold dividerStep
  have hcnt : (s.cnt == 0#16) = (s.cnt.toNat == 0) := bv_eq_ofNat_iff s.cnt 0 (by decide)
  dsimp only; rw [hcnt]
  by_cases ht : s.cnt.toNat = 0
  · simp only [ht, beq_self_eq_true, ↓reduceIte]
    have hf1 := s.facc.isLt
    have hfsum : (s.facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9).toNat =
        s.facc.toNat + cfg.divFrac := by
      simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt hdf]; omega
    have hcar : ((s.facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9).extractLsb' 8 1).toNat =
        (s.facc.toNat + cfg.divFrac) / 256 := by
      rw [bv_ext_toNat, hfsum]; omega
    congr 1
    · simp only [BitVec.toNat_add, BitVec.toNat_sub, BitVec.toNat_setWidth, hcar,
        BitVec.toNat_ofNat, Nat.mod_eq_of_lt hdi]
      omega
    · simp [BitVec.toNat_setWidth, hfsum]
  · simp only [beq_eq_false_iff_ne.mpr ht, Bool.false_eq_true, ↓reduceIte, Divider.mk.injEq, and_true]
    simp [BitVec.toNat_sub]; have := s.cnt.isLt; omega

private theorem bv_fifo_map (q : List (BitVec 32)) (depth : Nat) (hp : Option (BitVec 32)) (pop : Bool) :
    (match hp with
     | some w => if q.length < depth then (if pop then q.tail else q) ++ [w] else (if pop then q.tail else q)
     | none => if pop then q.tail else q).map BitVec.toNat =
    match hp.map BitVec.toNat with
    | some w => if (q.map BitVec.toNat).length < depth then
        (if pop then (q.map BitVec.toNat).tail else q.map BitVec.toNat) ++ [w % 2 ^ 32]
      else (if pop then (q.map BitVec.toNat).tail else q.map BitVec.toNat)
    | none => if pop then (q.map BitVec.toNat).tail else q.map BitVec.toNat := by
  have htl : (if pop then q.tail else q).map BitVec.toNat =
      if pop then (q.map BitVec.toNat).tail else q.map BitVec.toNat := by
    cases pop <;> cases q <;> rfl
  cases hp with
  | none => simpa using htl
  | some w =>
    simp only [Option.map_some, List.length_map, Nat.mod_eq_of_lt w.isLt]
    split <;> simp [List.map_append, htl]

private theorem bvSide_bits_eq (cfg : CoreConfig) (sd : BitVec 8) (exec : Bool)
    (hsb : cfg.sideBase < 32) (hsc : cfg.sideCount ≤ 4) (hsp : cfg.sidePindir = false) :
    let sc : BitVec 3 := if BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 then BitVec.ofNat 3 cfg.sideCount else 4#3
    let dbits : BitVec 4 := 8#4 - sc.zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
    let sideEn : Bool := ((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (sd.extractLsb' 7 1 == 1#1)
    let sideAct : Bool := exec && (sc != 0#3) && sideEn
    let sideLow : BitVec 32 := (1#32 <<< sc.zeroExtend 5) - 1#32
    let sideBits : BitVec 32 := ((sd >>> dbits).zeroExtend 32) &&& sideLow
    let sMask : BitVec 32 := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
    let sVal : BitVec 32 := if sideAct then bvRotl32 sideBits (BitVec.ofNat 5 cfg.sideBase) else 0#32
    (∀ p < 32, ownerWordBit sMask.toNat p = ownerWordBit (sideEffect (coreSideConfig cfg sd.toNat) exec true).outEn p) ∧
    (∀ p < 32, ownerWordBit sVal.toNat p = ownerWordBit (sideEffect (coreSideConfig cfg sd.toNat) exec true).outVal p) := by
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; omega
  have hsc_lt8 : cfg.sideCount < 8 := by omega
  have hsc_nat : sideCount (coreSideConfig cfg sd.toNat) = cfg.sideCount := by
    unfold sideCount coreSideConfig; simp [Nat.mod_eq_of_lt hsc_lt8, Nat.min_eq_left hsc]
  have hsc_nz : (BitVec.ofNat 3 cfg.sideCount != 0#3) = (cfg.sideCount != 0) := by
    rw [bv_ne_ofNat_iff _ 0 (by decide)]; simp [Nat.mod_eq_of_lt hsc_lt8]
  have hse_eq : (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (sd.extractLsb' 7 1 == 1#1)) =
      sideEnabled (coreSideConfig cfg sd.toNat) := by
    unfold sideEnabled coreSideConfig; rw [Nat.mod_eq_of_lt sd.isLt]
    cases cfg.sideOpt
    · simp
    · simp only [Bool.not_true, ↓reduceIte]
      have h10 : (1#1 == 0#1) = false := by decide
      have he1 : (sd.extractLsb' 7 1 == 1#1) = ((sd.extractLsb' 7 1).toNat == 1) :=
        bv_eq_ofNat_iff (sd.extractLsb' 7 1) 1 (by decide)
      rw [h10, Bool.false_or, Bool.false_or, he1, bv_ext_toNat]
      have := sd.isLt; apply Bool.eq_iff_iff.mpr; simp; omega
  have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by
    cases cfg.sideOpt <;> rfl
  constructor <;> intro p hp <;>
    simp only [hsc_le, ↓reduceIte, hsc_nz, hse_eq] <;>
    unfold sideEffect <;> rw [hsc_nat]
  · by_cases ha : (exec && (cfg.sideCount != 0) && sideEnabled (coreSideConfig cfg sd.toNat)) = true
    · rw [ha]
      simp only [↓reduceIte, coreSideConfig, hsp, Bool.false_eq_true]
      rw [ownerWordBit_of_bv _ p hp, bvRotl32_bit, bvSideLow_bit _ hsc_le, ownerWordBit_sideWord _ false p hp]
      simp [sideCount, sideOffset, Nat.mod_eq_of_lt hsb, Nat.mod_eq_of_lt hsc_lt8,
        Nat.min_eq_left hsc, BitVec.ult, sub_bv5_toNat p cfg.sideBase hp hsb,
        BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.sideCount < 32 by omega)]
    · simp [ha, ownerWordBit]
  · by_cases ha : (exec && (cfg.sideCount != 0) && sideEnabled (coreSideConfig cfg sd.toNat)) = true
    · rw [ha]
      simp only [↓reduceIte, coreSideConfig, hsp, Bool.false_eq_true]
      rw [ownerWordBit_of_bv _ p hp, bvRotl32_bit, bvSideBits_bit sd _ _ hsc_le, ownerWordBit_sideWord _ true p hp]
      simp only [Bool.not_true, Bool.false_or, sideCount, sideDelayBits, sideOffset,
        Nat.mod_eq_of_lt hsb, Nat.mod_eq_of_lt sd.isLt, Nat.mod_eq_of_lt hsc_lt8, Nat.min_eq_left hsc,
        BitVec.ult, sub_bv5_toNat p cfg.sideBase hp hsb, BitVec.toNat_setWidth,
        BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show cfg.sideCount < 32 by omega)]
      by_cases hj : (p + 32 - cfg.sideBase) % 32 < cfg.sideCount
      · simp only [hj, decide_true, Bool.true_and]
        have hso_le : cfg.sideOpt.toNat ≤ 1 := by cases cfg.sideOpt <;> decide
        have hdb : (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 -
            (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4).toNat =
            8 - cfg.sideCount - cfg.sideOpt.toNat := by
          simp [BitVec.toNat_setWidth, hso, Nat.mod_eq_of_lt hsc_lt8]; omega
        have hadd : ((8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 -
            (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4).zeroExtend 5 +
            (BitVec.ofNat 5 p - BitVec.ofNat 5 cfg.sideBase)).toNat =
            8 - cfg.sideCount - cfg.sideOpt.toNat + (p + 32 - cfg.sideBase) % 32 := by
          rw [BitVec.toNat_add, BitVec.toNat_setWidth, hdb, sub_bv5_toNat p cfg.sideBase hp hsb]
          omega
        apply Bool.eq_iff_iff.mpr; simp only [beq_iff_eq, ← BitVec.toNat_inj]
        simp [Nat.shiftRight_eq_div_pow, Nat.and_one_is_mod, hadd]
      · simp [hj]
    · simp [ha, ownerWordBit]

private theorem bv_combineWrites_eq (mMask mVal sMask sVal : BitVec 32)
    (mainW sideW : SideWrites)
    (hmE : ∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mainW.outEn p)
    (hmV : ∀ p < 32, ownerWordBit mMask.toNat p = true →
      ownerWordBit mVal.toNat p = ownerWordBit mainW.outVal p)
    (hsE : ∀ p < 32, ownerWordBit sMask.toNat p = ownerWordBit sideW.outEn p)
    (hsV : ∀ p < 32, ownerWordBit sVal.toNat p = ownerWordBit sideW.outVal p) :
    (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p =
      ownerWordBit (combineWrites mainW sideW).outEn p) ∧
    (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
      ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
        ownerWordBit (combineWrites mainW sideW).outVal p) := by
  constructor
  · intro p hp
    unfold combineWrites; simp only [ownerWordBit_maskWord _ p hp]
    rw [ownerWordBit_of_bv _ p hp, ← hmE p hp, ← hsE p hp,
      ownerWordBit_of_bv mMask p hp, ownerWordBit_of_bv sMask p hp]
    generalize BitVec.ofNat 5 p = pb; bv_decide
  · intro p hp hen
    unfold combineWrites; simp only [ownerWordBit_maskWord _ p hp]
    rw [ownerWordBit_of_bv _ p hp]
    have hbit : (((((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)) >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) =
        if (((sMask >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) then
          (((sVal >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32)
        else
          ((((mMask >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) &&
           (((mVal >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32)) := by
      generalize BitVec.ofNat 5 p = pb; bv_decide
    rw [hbit, ← ownerWordBit_of_bv sMask p hp, ← ownerWordBit_of_bv sVal p hp,
      ← ownerWordBit_of_bv mMask p hp, ← ownerWordBit_of_bv mVal p hp, hsE p hp]
    by_cases hs : ownerWordBit sideW.outEn p = true
    · simp [hs, hsV p hp]
    · simp only [hs, Bool.false_eq_true, ↓reduceIte]
      have hor : ownerWordBit (mMask ||| sMask).toNat p =
          (ownerWordBit mMask.toNat p || ownerWordBit sMask.toNat p) := by
        rw [ownerWordBit_of_bv _ p hp, ownerWordBit_of_bv mMask p hp, ownerWordBit_of_bv sMask p hp]
        generalize BitVec.ofNat 5 p = pb; bv_decide
      rw [hor, hsE p hp, Bool.eq_false_iff.mpr hs, Bool.or_false] at hen
      rw [hen, Bool.true_and]; exact hmV p hp hen

private theorem bv_out_data_eq (osr0 : BitVec 32) (n : Nat) (hn1 : 1 ≤ n) (hn32 : n ≤ 32) (outShr : Bool) :
    ((if outShr then osr0 &&& bvLowMask32 (BitVec.ofNat 6 n) else osr0 >>> (32#6 - BitVec.ofNat 6 n))).toNat =
      if outShr then osr0.toNat % 2 ^ n else (osr0.toNat % 2 ^ 32) / 2 ^ (32 - n) := by
  rw [Nat.mod_eq_of_lt osr0.isLt]
  cases outShr
  · have hsub : (32#6 - BitVec.ofNat 6 n).toNat = 32 - n := by simp; omega
    simp [Nat.shiftRight_eq_div_pow, hsub]
  · simp only [↓reduceIte, BitVec.toNat_and]
    unfold bvLowMask32
    by_cases h32 : n = 32
    · subst h32
      have hle : BitVec.ule 32#6 (BitVec.ofNat 6 32) = true := by decide
      rw [if_pos hle]
      exact Nat.and_two_pow_sub_one_eq_mod osr0.toNat 32
    · have hlt : n < 32 := by omega
      have hule : BitVec.ule 32#6 (BitVec.ofNat 6 n) = false := by simp [BitVec.ule]; omega
      have hp : 2 ^ n < 2 ^ 32 := Nat.pow_lt_pow_right (by decide) hlt
      have hp1 : 1 ≤ 2 ^ n := Nat.one_le_two_pow
      have hm : ((1#32 <<< BitVec.ofNat 6 n) - 1#32).toNat = 2 ^ n - 1 := by
        simp [Nat.shiftLeft_eq, Nat.mod_eq_of_lt (show n < 64 by omega), Nat.mod_eq_of_lt hp]; omega
      rw [if_neg (by simp [hule]), hm, Nat.and_two_pow_sub_one_eq_mod]

private theorem bv_out_nextOsr_eq (osr0 : BitVec 32) (n : Nat) (hn32 : n ≤ 32) (outShr : Bool) :
    ((if BitVec.ofNat 6 n == 32#6 then 0#32
      else if outShr then osr0 >>> BitVec.ofNat 6 n
      else osr0 <<< BitVec.ofNat 6 n)).toNat =
      if n == 32 then 0
      else if outShr then osr0.toNat / 2 ^ n
      else (osr0.toNat * 2 ^ n) % 2 ^ 32 := by
  rw [bv_eq_ofNat_iff _ 32 (by decide), BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show n < 64 by omega)]
  by_cases h32 : n = 32
  · simp [h32]
  · simp only [beq_eq_false_iff_ne.mpr h32, Bool.false_eq_true, ↓reduceIte]
    cases outShr <;> simp [Nat.shiftLeft_eq, Nat.shiftRight_eq_div_pow, Nat.mod_eq_of_lt (show n < 64 by omega)]

private theorem bv_out_nextCnt_eq (cnt0 : BitVec 6) (hcnt : cnt0.toNat ≤ 32) (n : Nat) (hn32 : n ≤ 32) :
    let sum7 : BitVec 7 := cnt0.zeroExtend 7 + (BitVec.ofNat 6 n).zeroExtend 7
    (if BitVec.ult 32#7 sum7 then 32#6 else sum7.truncate 6).toNat = min 32 (cnt0.toNat + n) := by
  have hs : (cnt0.zeroExtend 7 + (BitVec.ofNat 6 n).zeroExtend 7).toNat = cnt0.toNat + n := by
    simp [BitVec.toNat_setWidth]; omega
  dsimp only
  by_cases hgt : 32 < cnt0.toNat + n
  · have hu : BitVec.ult 32#7 (cnt0.zeroExtend 7 + (BitVec.ofNat 6 n).zeroExtend 7) = true := by
      simp [BitVec.ult, hs, hgt]
    simp [hu]; omega
  · have hu : BitVec.ult 32#7 (cnt0.zeroExtend 7 + (BitVec.ofNat 6 n).zeroExtend 7) = false := by
      simp [BitVec.ult, hs, hgt]
    simp [hu, BitVec.toNat_setWidth, hs]; omega

private theorem bv_regWrite_eq (s : RtlTraceState) (rd : Nat) (hrd : rd < 4) (v : BitVec 16) :
    (if BitVec.ofNat 2 rd == 0#2 then v else s.r0).toNat = (writeReg (absState s) ⟨rd, hrd⟩ v.toNat).r0 ∧
    (if BitVec.ofNat 2 rd == 1#2 then v else s.r1).toNat = (writeReg (absState s) ⟨rd, hrd⟩ v.toNat).r1 ∧
    (if BitVec.ofNat 2 rd == 2#2 then v else s.r2).toNat = (writeReg (absState s) ⟨rd, hrd⟩ v.toNat).r2 ∧
    (if BitVec.ofNat 2 rd == 3#2 then v else s.r3).toNat = (writeReg (absState s) ⟨rd, hrd⟩ v.toNat).r3 := by
  match rd, hrd with
  | 0, _ => simp [writeReg, absState, Nat.mod_eq_of_lt v.isLt]
  | 1, _ => simp [writeReg, absState, Nat.mod_eq_of_lt v.isLt]
  | 2, _ => simp [writeReg, absState, Nat.mod_eq_of_lt v.isLt]
  | 3, _ => simp [writeReg, absState, Nat.mod_eq_of_lt v.isLt]

private theorem bvReadReg_toNat (s : RtlTraceState) (sel : BitVec 2) :
    (bvReadReg s.r0 s.r1 s.r2 s.r3 sel).toNat = readReg (absState s) ⟨sel.toNat, sel.isLt⟩ := by
  match sel with
  | 0#2 => rfl | 1#2 => rfl | 2#2 => rfl | 3#2 => rfl

private theorem bvOutPin_bits_eq (cfg : CoreConfig) (data : BitVec 32)
    (hob : cfg.outBase < 32) (hoc : cfg.outCount ≤ 32) :
    (∀ p < 32, ownerWordBit (bvRotl32 (bvLowMask32 (BitVec.ofNat 6 cfg.outCount)) (BitVec.ofNat 5 cfg.outBase)).toNat p =
      ownerWordBit (outPinWrites cfg data.toNat true).outEn p) ∧
    (∀ p < 32, ownerWordBit (bvRotl32 (data &&& bvLowMask32 (BitVec.ofNat 6 cfg.outCount)) (BitVec.ofNat 5 cfg.outBase)).toNat p =
      ownerWordBit (outPinWrites cfg data.toNat true).outVal p) := by
  constructor <;> intro p hp
  · rw [ownerWordBit_of_bv _ p hp, bvRotl32_bit, bvLowMask32_bit]
    unfold outPinWrites; simp only [↓reduceIte, ownerWordBit_maskWord _ p hp]
    have hm64 : (p + 32 - cfg.outBase) % 32 % 64 = (p + 32 - cfg.outBase) % 32 :=
      Nat.mod_eq_of_lt (by omega)
    simp [BitVec.ult, BitVec.toNat_setWidth, sub_bv5_toNat p cfg.outBase hp hob, hm64,
      Nat.mod_eq_of_lt hob, Nat.mod_eq_of_lt (show cfg.outCount < 64 by omega), Nat.min_eq_left hoc]
  · rw [ownerWordBit_of_bv _ p hp, bvRotl32_bit]
    have hand : ((((data &&& bvLowMask32 (BitVec.ofNat 6 cfg.outCount)) >>> (BitVec.ofNat 5 p - BitVec.ofNat 5 cfg.outBase)) &&& 1#32) == 1#32) =
        ((((bvLowMask32 (BitVec.ofNat 6 cfg.outCount) >>> (BitVec.ofNat 5 p - BitVec.ofNat 5 cfg.outBase)) &&& 1#32) == 1#32) &&
         (((data >>> (BitVec.ofNat 5 p - BitVec.ofNat 5 cfg.outBase)) &&& 1#32) == 1#32)) := by bv_decide
    rw [hand, bvLowMask32_bit]
    unfold outPinWrites; simp only [↓reduceIte, ownerWordBit_maskWord _ p hp]
    have hj := sub_bv5_toNat p cfg.outBase hp hob
    congr 1
    · have hm64 : (p + 32 - cfg.outBase) % 32 % 64 = (p + 32 - cfg.outBase) % 32 :=
        Nat.mod_eq_of_lt (by omega)
      simp [BitVec.ult, BitVec.toNat_setWidth, hj, hm64, Nat.mod_eq_of_lt hob,
        Nat.mod_eq_of_lt (show cfg.outCount < 64 by omega), Nat.min_eq_left hoc]
    · have hof : BitVec.ofNat 5 ((p + 32 - cfg.outBase) % 32) = BitVec.ofNat 5 p - BitVec.ofNat 5 cfg.outBase :=
        BitVec.eq_of_toNat_eq (by rw [hj, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
      rw [← hof, ← ownerWordBit_of_bv data _ (Nat.mod_lt _ (by decide))]
      unfold ownerWordBit
      rw [Nat.mod_eq_of_lt data.isLt, Nat.mod_eq_of_lt hob, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))]

private theorem bv1_eq_true (b : Bool) : ((if b then 1#1 else 0#1) == 1#1) = b := by
  cases b <;> rfl

private theorem bvCore_common_flags (coreIdx : Fin 3) (prog : ProgramImage) (s : RtlTraceState)
    (hidx : coreIdx.val = prog.coreIdx) :
    (s.cnt == 0#16) = (s.cnt.toNat == 0) ∧
    (s.dcnt == 0#8) = (s.dcnt.toNat == 0) ∧
    (s.halted == 0#1) = !(s.halted == 1#1) ∧
    (s.fault == 0#1) = !(s.fault == 1#1) ∧
    (s.pc.extractLsb' 8 2 == BitVec.ofNat 2 coreIdx.val) = (s.pc.toNat / 256 == prog.coreIdx) := by
  refine ⟨bv_eq_ofNat_iff _ 0 (by decide), bv_eq_ofNat_iff _ 0 (by decide),
    bv_flag1_eq s.halted, bv_flag1_eq s.fault, ?_⟩
  rw [bv_eq_ofNat_iff _ coreIdx.val (by omega), bv_ext_toNat, ← hidx]
  have hlt := s.pc.isLt
  have : s.pc.toNat / 2 ^ 8 % 2 ^ 2 = s.pc.toNat / 256 := by omega
  rw [this]

/-! ## Core Single-Cycle & Multi-Cycle Bisimulation Theorems -/

/-- Exact `exec` (`attempt`) equivalence across **all `2^32` instruction words**
(including `OP_IN pins, n` terminal endpoints in `spi_master` / `spi_master_fast`). -/
theorem rtl_exec_eq_evalCycle_exec (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e) :
    ((rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).exec == 1#1) =
      (evalCycle prog cfg (absState s) (absEnv cfg e)).exec := by
  rw [rtlCoreStep_exec_all coreIdx _ (mkCoreIn_precond prog cfg s e hcfg hinv he)]
  rcases bvCore_common_flags coreIdx prog s hidx with ⟨h1, h2, h3, h4, h5⟩
  unfold bvCoreStep evalCycle mkCoreIn absState absEnv
  simp only [he.rstN, he.enable, he.restart, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    beq_self_eq_true, Bool.true_and, h1, h2, h3, h4, h5, bv1_eq_true]

/-- Exact single-cycle bisimulation whenever `exec = false` across **all `2^32` words**. -/
theorem rtl_noexec_step_eq (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hno : (evalCycle prog cfg (absState s) (absEnv cfg e)).exec = false) :
    let co := rtlCoreStep coreIdx (mkCoreIn prog cfg s e)
    (co.exec == 1#1) = false ∧
    (co.commit == 1#1) = false ∧
    absState (stepRtlChip coreIdx prog cfg s e) = stepCycle prog cfg (absState s) (absEnv cfg e) ∧
    RtlStateInv prog (stepRtlChip coreIdx prog cfg s e) := by
  have hpre := mkCoreIn_precond prog cfg s e hcfg hinv he
  have hex := rtl_exec_eq_evalCycle_exec coreIdx prog cfg s e hidx hcfg hinv he
  rw [hno] at hex
  have hex0 : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).exec = 0#1 := by
    cases h : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).exec with
    | ofFin x =>
      have : x.val < 2 := x.isLt
      have hne : (BitVec.ofFin x == 1#1) = false := by rwa [h] at hex
      match hv : x.val with
      | 0 => exact BitVec.eq_of_toNat_eq (by simp [hv])
      | 1 =>
        have : BitVec.ofFin x = 1#1 := BitVec.eq_of_toNat_eq (by simp [hv])
        simp [this] at hne
      | _ + 2 => omega
  have hbv0 : (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).exec = 0#1 := by
    rw [← rtlCoreStep_exec_all coreIdx _ hpre]; exact hex0
  have href := rtlCoreStep_noexec_all coreIdx _ hpre hbv0
  dsimp only [projRtlOut] at href
  have hwr_en : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).wr_out_en :=
    congrArg BvCoreOut.wr_out_en href
  have hcom_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).commit =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).commit :=
    congrArg BvCoreOut.commit href
  have hnpc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_pc =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_pc :=
    congrArg BvCoreOut.next_pc href
  have hnr0_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r0 =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r0 :=
    congrArg BvCoreOut.next_r0 href
  have hnr1_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r1 =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r1 :=
    congrArg BvCoreOut.next_r1 href
  have hnr2_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r2 =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r2 :=
    congrArg BvCoreOut.next_r2 href
  have hnr3_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r3 =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r3 :=
    congrArg BvCoreOut.next_r3 href
  have hnosr_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_osr =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_osr :=
    congrArg BvCoreOut.next_osr href
  have hnosrc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_osr_cnt =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_osr_cnt :=
    congrArg BvCoreOut.next_osr_cnt href
  have hncnt_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_cnt =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_cnt :=
    congrArg BvCoreOut.next_cnt href
  have hnfacc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_facc =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_facc :=
    congrArg BvCoreOut.next_facc href
  have hndcnt_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_dcnt =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_dcnt :=
    congrArg BvCoreOut.next_dcnt href
  have hnhal_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_halted =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_halted :=
    congrArg BvCoreOut.next_halted href
  have hnfl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_fault =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_fault :=
    congrArg BvCoreOut.next_fault href
  have hnstl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_stalled =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_stalled :=
    congrArg BvCoreOut.next_stalled href
  have hntbl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_tbl_pend =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_tbl_pend :=
    congrArg BvCoreOut.next_tbl_pend href
  have hpop_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).fifo_core_pop =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).fifo_core_pop :=
    congrArg BvCoreOut.fifo_core_pop href
  have hfa_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).fetch_addr =
      (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).fetch_addr :=
    congrArg BvCoreOut.fetch_addr href
  rcases bvCore_common_flags coreIdx prog s hidx with ⟨h1, h2, h3, h4, h5⟩
  have hne_nat : ((s.cnt.toNat == 0) && !(s.halted == 1#1) && !(s.fault == 1#1) &&
      (s.dcnt.toNat == 0) && (s.pc.toNat / 256 == prog.coreIdx)) = false := by
    unfold evalCycle absState absEnv at hno
    simpa [he.rstN, he.enable, he.restart] using hno
  have hoen : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en = 0#32 := by
    rw [hwr_en]; unfold bvCoreStep mkCoreIn
    simp only [he.enable, beq_self_eq_true, Bool.true_and, ↓reduceIte, h1, h2, h3, h4, h5,
      hne_nat, Bool.false_and, Bool.false_eq_true, Bool.not_false]
    rfl
  have hpo : (rtlChipPinStep (mkChipPinIn coreIdx cfg s e (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)))).next_pin_out.toNat =
      ownerWord s.pinOut.toNat cfg.ownerLo cfg.ownerHi
        (fun j => if j == ownerSlot prog.coreIdx then
          combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg (instrSd (decodeWord (prog.fetch s.pc.toNat)))) false false)
        else (absEnv cfg e).otherPinWrites j) := by
    apply bvChipPin_eq_ownerWord coreIdx prog cfg s e _ hidx hcfg he
    · intro p hp
      rw [hoen]
      have hm0 : maskWord (fun _ => false) = 0 := by decide
      unfold combineWrites sideEffect
      simp only [Bool.false_and, Bool.false_eq_true, ↓reduceIte, ownerWordBit_maskWord _ p hp]
      simp [ownerWordBit]
    · intro p hp h; rw [hoen] at h; simp [ownerWordBit] at h
  have hdiv := bv_div_eq cfg s hcfg.divIntLt hcfg.divFracLt
  dsimp only at hdiv
  refine ⟨hex, ?_, ?_, ?_⟩
  · rw [hcom_f]; unfold bvCoreStep mkCoreIn
    simp only [he.enable, beq_self_eq_true, Bool.true_and, ↓reduceIte, h1, h2, h3, h4, h5,
      hne_nat, Bool.false_and, Bool.false_eq_true]; rfl
  · unfold absState stepRtlChip stepCycle evalCycle
    simp only [he.rstN, he.enable, he.restart, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      absEnv, hpo,
      hnpc_f, hnr0_f, hnr1_f, hnr2_f, hnr3_f, hnosr_f, hnosrc_f, hncnt_f, hnfacc_f,
      hndcnt_f, hnhal_f, hnfl_f, hnstl_f, hpop_f]
    unfold bvCoreStep mkCoreIn
    simp only [he.enable, he.hostPoutWrite, beq_self_eq_true, Bool.true_and, ↓reduceIte,
      h1, h2, h3, h4, h5, hne_nat, Bool.false_and, Bool.false_eq_true, Bool.or_false,
      bv1_eq_true, show (0#1 == 1#1) = false by decide, Option.isSome_none,
      CoreState.mk.injEq, true_and, and_true]
    refine ⟨bv_fifo_map s.txFifo cfg.fifoDepth e.hostPush false, ?_, ?_⟩
    · simpa [h1] using hdiv
    · rw [bv_ne_ofNat_iff s.dcnt 0 (by decide)]
      cases ((s.cnt.toNat == 0) && !(s.halted == 1#1) && !(s.fault == 1#1))
      · rfl
      · by_cases hd : s.dcnt.toNat = 0
        · simp [hd]
        · simp only [bne_iff_ne, ne_eq, hd, not_false_eq_true, Bool.not_true,
            Bool.false_eq_true, ↓reduceIte, BitVec.toNat_sub, BitVec.toNat_ofNat]
          have := s.dcnt.isLt; omega
  · refine ⟨?_, ?_, ?_⟩
    · dsimp only [stepRtlChip]; rw [hnosrc_f]; unfold bvCoreStep mkCoreIn
      simp only [he.enable, beq_self_eq_true, Bool.true_and, ↓reduceIte, h1, h2, h3, h4, h5,
        hne_nat, Bool.false_and, Bool.false_eq_true]
      exact hinv.osrCntLe
    · dsimp only [stepRtlChip]; rw [hntbl_f]; rfl
    · dsimp only [stepRtlChip]; rw [hfa_f, hnpc_f]; rfl

private def BvExecGoal (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) : Prop :=
  let bo := bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)
  let instr := decodeWord (prog.fetch s.pc.toNat)
  let res := evalInstr cfg (absState s) instr
  let sReg := match res.regWrite with | some (rd, v) => writeReg (absState s) rd v | none => absState s
  let (nOsr, nOsrC) := match res.osrWrite with | some (o, c) => (o, c) | none => (s.osr.toNat, s.osrCnt.toNat)
  let sideW := sideEffect (coreSideConfig cfg (instrSd instr)) true res.complete
  let mainW := if res.complete then res.mainWrites else ⟨0, 0, 0, 0⟩
  let ownW := combineWrites mainW sideW
  (bo.exec == 1#1) = true ∧
  (bo.commit == 1#1) = res.complete ∧
  bo.next_pc.toNat = (if res.complete then (match res.jumpTarget with | some t => t % 1024 | none => pcSeq prog s.pc.toNat) else s.pc.toNat) ∧
  bo.next_r0.toNat = sReg.r0 ∧ bo.next_r1.toNat = sReg.r1 ∧
  bo.next_r2.toNat = sReg.r2 ∧ bo.next_r3.toNat = sReg.r3 ∧
  bo.next_osr.toNat = nOsr ∧ bo.next_osr_cnt.toNat = nOsrC ∧ bo.next_osr_cnt.toNat ≤ 32 ∧
  (bo.fifo_core_pop == 1#1) = res.txPop ∧
  bo.next_dcnt.toNat = (if res.complete then instrDelay cfg instr else 0) ∧
  (bo.next_halted == 1#1) = res.setHalted ∧
  (bo.next_fault == 1#1) = false ∧
  (bo.next_stalled == 1#1) = (!res.complete && !res.setHalted) ∧
  (∀ p < 32, ownerWordBit bo.wr_out_en.toNat p = ownerWordBit ownW.outEn p) ∧
  (∀ p < 32, ownerWordBit bo.wr_out_en.toNat p = true →
    ownerWordBit bo.wr_out_val_masked.toNat p = ownerWordBit ownW.outVal p)

set_option maxHeartbeats 800000 in
private theorem bv_exec_op0 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 0) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  simp only [hop] at hsupp
  have hc_n : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 15 4).toNat = ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16 := by
    rw [bv_ext_toNat, hx_eq_n]
  have hs_n : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).toNat = ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32 := by
    rw [bv_ext_toNat, hx_eq_n]
  have ht_n : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 10).toNat = (prog.fetch s.pc.toNat % 2 ^ 19) % 1024 := by
    rw [BitVec.toNat_setWidth, hx_eq_n]
  have hrd_n : ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2).toNat =
      (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4 := by
    rw [BitVec.toNat_setWidth, hs_n]
  have hrv_eq : (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2)).toNat =
      readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ := by
    rw [bvReadReg_toNat]; congr 1; exact Fin.ext hrd_n
  rw [show ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 15 4 =
      BitVec.ofNat 4 (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16) from
      BitVec.eq_of_toNat_eq (by rw [hc_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  match hcv : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16 with
  | 0 =>
    have hsne : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32 ≠ 1 := by
      intro h; simp [hcv, h, isPhaseSupportedInstr] at hsupp
    have hsb : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5 != 1#5) = true := by
      rw [bv_ne_ofNat_iff _ 1 (by decide), hs_n]; exact bne_iff_ne.mpr hsne
    have ht_n' : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19 |>.truncate 10).toNat =
        (prog.fetch s.pc.toNat % 2 ^ 19) % 1024 := ht_n
    have hz := hzero_comb true
    simp only [beq_eq_false_iff_ne.mpr hsne, hsb, evalInstr, instrDelay, instrSd, hdelay, absState,
      show (BitVec.ofNat 5 0 == 0#5) = true by decide,
      show (BitVec.ofNat 5 0 == 3#5) = false by decide, show (BitVec.ofNat 5 0 == 5#5) = false by decide,
      show (BitVec.ofNat 5 0 == 6#5) = false by decide, show (BitVec.ofNat 5 0 == 8#5) = false by decide,
      show (BitVec.ofNat 5 0 == 9#5) = false by decide, show (BitVec.ofNat 5 0 == 10#5) = false by decide,
      show (BitVec.ofNat 4 0 == 0#4) = true by decide,
      show (BitVec.ofNat 4 0 == 3#4) = false by decide,
      Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_eq_true,
      Bool.not_true, ↓reduceIte, ht_n', Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 1024 by decide)),
      hinv.osrCntLe, true_and]
    exact ⟨hz.1, hz.2⟩
  | 1 =>
    have hze : (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2) == 0#16) =
        (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ == 0) := by
      rw [bv_eq_ofNat_iff _ 0 (by decide)]; exact congrArg (· == 0) hrv_eq
    have ht_n' : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 10).toNat =
        (prog.fetch s.pc.toNat % 2 ^ 19) % 1024 := ht_n
    have hz := hzero_comb true
    simp only [evalInstr, instrDelay, instrSd, hze, hdelay, absState,
      show (BitVec.ofNat 5 0 == 0#5) = true by decide,
      show (BitVec.ofNat 5 0 == 3#5) = false by decide, show (BitVec.ofNat 5 0 == 5#5) = false by decide,
      show (BitVec.ofNat 5 0 == 6#5) = false by decide, show (BitVec.ofNat 5 0 == 8#5) = false by decide,
      show (BitVec.ofNat 5 0 == 9#5) = false by decide, show (BitVec.ofNat 5 0 == 10#5) = false by decide,
      show (BitVec.ofNat 4 1 == 0#4) = false by decide, show (BitVec.ofNat 4 1 == 1#4) = true by decide,
      show (BitVec.ofNat 4 1 == 3#4) = false by decide,
      Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_eq_true,
      Bool.not_true, ↓reduceIte, hinv.osrCntLe, true_and]
    refine ⟨?_, hz.1, hz.2⟩
    by_cases hcz : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ == 0) = true
    · simp only [absState] at hcz; simp only [hcz, ↓reduceIte, ht_n',
        Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 1024 by decide))]
    · have hcf : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ == 0) = false :=
        Bool.eq_false_iff.mpr hcz
      simp only [absState] at hcf; simp only [hcf, Bool.false_eq_true, ↓reduceIte]; exact hpcseq
  | 2 =>
    have hnz : (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2) != 0#16) =
        (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) := by
      rw [bv_ne_ofNat_iff _ 0 (by decide)]; exact congrArg (· != 0) hrv_eq
    have ht_n' : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 10).toNat =
        (prog.fetch s.pc.toNat % 2 ^ 19) % 1024 := ht_n
    have hz := hzero_comb true
    simp only [evalInstr, instrDelay, instrSd, hnz, hdelay, absState,
      show (BitVec.ofNat 5 0 == 0#5) = true by decide,
      show (BitVec.ofNat 5 0 == 3#5) = false by decide, show (BitVec.ofNat 5 0 == 5#5) = false by decide,
      show (BitVec.ofNat 5 0 == 6#5) = false by decide, show (BitVec.ofNat 5 0 == 8#5) = false by decide,
      show (BitVec.ofNat 5 0 == 9#5) = false by decide, show (BitVec.ofNat 5 0 == 10#5) = false by decide,
      show (BitVec.ofNat 4 2 == 0#4) = false by decide, show (BitVec.ofNat 4 2 == 1#4) = false by decide,
      show (BitVec.ofNat 4 2 == 2#4) = true by decide, show (BitVec.ofNat 4 2 == 3#4) = false by decide,
      Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_eq_true,
      Bool.not_true, ↓reduceIte, hinv.osrCntLe, true_and]
    refine ⟨?_, hz.1, hz.2⟩
    by_cases hcz : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) = true
    · simp only [absState] at hcz; simp only [hcz, ↓reduceIte, ht_n',
        Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 1024 by decide))]
    · have hcf : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) = false :=
        Bool.eq_false_iff.mpr hcz
      simp only [absState] at hcf; simp only [hcf, Bool.false_eq_true, ↓reduceIte]; exact hpcseq
  | 3 =>
    have hnz : (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2) != 0#16) =
        (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) := by
      rw [bv_ne_ofNat_iff _ 0 (by decide)]; exact congrArg (· != 0) hrv_eq
    have ht_n' : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 10).toNat =
        (prog.fetch s.pc.toNat % 2 ^ 19) % 1024 := ht_n
    have hdec : (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2) - 1#16).toNat =
        (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ + 65535) % 65536 := by
      rw [← hrv_eq, BitVec.toNat_sub, BitVec.toNat_ofNat]
      have := (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2)).isLt; omega
    have hrb := bv_regWrite_eq s ((((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4)
      (Nat.mod_lt _ (by decide)) (bvReadReg s.r0 s.r1 s.r2 s.r3 ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2) - 1#16)
    rw [hdec] at hrb
    have hrd_bv : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 10 5).truncate 2 =
        BitVec.ofNat 2 ((((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4) :=
      BitVec.eq_of_toNat_eq (by rw [hrd_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
    have hz := hzero_comb true
    simp only [evalInstr, instrDelay, instrSd, hnz, hdelay,
      show (BitVec.ofNat 5 0 == 0#5) = true by decide,
      show (BitVec.ofNat 5 0 == 3#5) = false by decide, show (BitVec.ofNat 5 0 == 5#5) = false by decide,
      show (BitVec.ofNat 5 0 == 6#5) = false by decide, show (BitVec.ofNat 5 0 == 8#5) = false by decide,
      show (BitVec.ofNat 5 0 == 9#5) = false by decide, show (BitVec.ofNat 5 0 == 10#5) = false by decide,
      show (BitVec.ofNat 4 3 == 0#4) = false by decide, show (BitVec.ofNat 4 3 == 1#4) = false by decide,
      show (BitVec.ofNat 4 3 == 2#4) = false by decide, show (BitVec.ofNat 4 3 == 3#4) = true by decide,
      Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_eq_true,
      Bool.not_true, ↓reduceIte, hinv.osrCntLe, true_and]
    refine ⟨?_, ?_, ?_, ?_, ?_, hz.1, hz.2⟩
    · by_cases hcz : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) = true
      · simp only [hcz, ↓reduceIte, ht_n',
          Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 1024 by decide))]
      · have hcf : (readReg (absState s) ⟨(((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 10) % 32) % 4, Nat.mod_lt _ (by decide)⟩ != 0) = false :=
          Bool.eq_false_iff.mpr hcz
        simp only [hcf, Bool.false_eq_true, ↓reduceIte]; exact hpcseq
    · rw [hrd_bv] at hrb ⊢; exact hrb.1
    · rw [hrd_bv] at hrb ⊢; exact hrb.2.1
    · rw [hrd_bv] at hrb ⊢; exact hrb.2.2.1
    · rw [hrd_bv] at hrb ⊢; exact hrb.2.2.2
  | _ + 4 => simp [hcv, isPhaseSupportedInstr] at hsupp

set_option maxHeartbeats 800000 in
private theorem bv_exec_op3 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 3) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  simp only [hop] at hsupp
  let dN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16
  let cR := (prog.fetch s.pc.toNat % 2 ^ 19) % 32
  let nN := if cR == 0 then 32 else cR
  have hn1 : 1 ≤ nN := by
    dsimp only [nN]; by_cases h0 : cR = 0 <;> simp [h0] <;> omega
  have hn32 : nN ≤ 32 := by
    dsimp only [nN]; have := Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 32 by decide); split <;> omega
  have hd_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 15 4 = BitVec.ofNat 4 dN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
  have hcr_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 0 5 = BitVec.ofNat 5 cR :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))]; simp)
  have hn_bv : (if BitVec.ofNat 5 cR == 0#5 then 32#6 else (BitVec.ofNat 5 cR).zeroExtend 6) = BitVec.ofNat 6 nN := by
    dsimp [nN]; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat,
      Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide) : cR < 32)]
    split
    · rfl
    · apply BitVec.eq_of_toNat_eq
      have : cR < 32 := Nat.mod_lt _ (by decide)
      simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt this, Nat.mod_eq_of_lt (show cR < 64 by omega)]
  have hule : BitVec.ule (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
        else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6) s.osrCnt =
      decide (pullThreshold cfg ≤ s.osrCnt.toNat) := by
    rw [BitVec.ule, hpth]
  have hempL : s.txFifo.isEmpty = (s.txFifo.map BitVec.toNat).isEmpty := by
    cases s.txFifo <;> rfl
  have hhd : (s.txFifo.headD 0#32).toNat = (s.txFifo.map BitVec.toNat).headD 0 := by
    cases s.txFifo <;> rfl
  let refB := cfg.autopull && decide (pullThreshold cfg ≤ s.osrCnt.toNat)
  let osr0 := if refB then s.txFifo.headD 0#32 else s.osr
  let cnt0 := if refB then 0#6 else s.osrCnt
  have hosr0 : osr0.toNat = if refB then (s.txFifo.map BitVec.toNat).headD 0 else s.osr.toNat := by
    dsimp only [osr0]; by_cases hr : refB = true <;> cases s.txFifo <;> simp [hr]
  have hcnt0_eq : cnt0.toNat = if refB then 0 else s.osrCnt.toNat := by
    dsimp only [cnt0]; by_cases hr : refB = true <;> simp [hr]
  have hcnt0_le : cnt0.toNat ≤ 32 := by
    dsimp only [cnt0]; by_cases hr : refB = true <;> simp [hr, hinv.osrCntLe]
  have hd_cases : dN = 4 ∨ dN < 4 ∨ dN = 8 := by
    by_cases a : dN = 4
    · exact Or.inl a
    · by_cases b : dN < 4
      · exact Or.inr (Or.inl b)
      · by_cases c : dN = 8
        · exact Or.inr (Or.inr c)
        · simp [dN, a, b, c, isPhaseSupportedInstr] at hsupp
  rw [hd_bv, hcr_bv, hn_bv]
  simp only [hule, hempL, absState]
  by_cases hst : (refB && (s.txFifo.map BitVec.toNat).isEmpty) = true
  · have hz := hzero_comb false
    rcases hd_cases with h4 | hl | h8
    · simp only [dN, h4, beq_self_eq_true, ↓reduceIte, evalInstr, refB, hst, Bool.not_true,
        Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.or_false, Bool.not_false,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,

        instrSd]
      exact (by repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro))
    · have hne4 : dN ≠ 4 := by omega
      simp only [dN, beq_eq_false_iff_ne.mpr hne4, hl, ↓reduceIte, evalInstr, refB, hst, Bool.not_true,
        Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.or_false, Bool.not_false,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide, show (BitVec.ofNat 5 3 == 3#5) = true by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,

        instrSd]
      exact (by repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro))
    · simp only [dN, h8, show (8 == 4) = false by decide, show ¬ (8 < 4) by decide,
        beq_self_eq_true, ↓reduceIte, evalInstr, refB, hst, Bool.not_true,
        Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.or_false, Bool.not_false,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,

        instrSd]
      exact (by repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro))
  · have hstF : (refB && (s.txFifo.map BitVec.toNat).isEmpty) = false := Bool.eq_false_iff.mpr hst
    have hod := bv_out_data_eq osr0 nN hn1 hn32 cfg.outShr
    have hoo := bv_out_nextOsr_eq osr0 nN hn32 cfg.outShr
    have hoc := bv_out_nextCnt_eq cnt0 hcnt0_le nN hn32
    have hoc_le : min 32 (cnt0.toNat + nN) ≤ 32 := by omega
    rcases hd_cases with h4 | hl | h8
    · have hpins := bvOutPin_bits_eq cfg
        (if cfg.outShr then osr0 &&& bvLowMask32 (BitVec.ofNat 6 nN) else osr0 >>> (32#6 - BitVec.ofNat 6 nN))
        hcfg.outBaseLt hcfg.outCountLe
      have hc := hside_comb _ _ _ true hpins.1 (fun p hp _ => hpins.2 p hp)
      simp only [dN, h4, beq_self_eq_true, ↓reduceIte, evalInstr, refB, hstF, Bool.not_false,
        Bool.false_eq_true, Bool.true_and, Bool.and_true, Bool.false_and, Bool.or_false,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,

        show BitVec.ult (BitVec.ofNat 4 4) 4#4 = false by decide,
        instrDelay, instrSd, hdelay, hpcseq, ← hosr0, ← hcnt0_eq, ← hod, hoo, hoc, hoc_le,

        cR, nN, osr0, cnt0, Bool.not_true] at hc ⊢
      repeat' (first | exact True.intro | rfl | exact hoc_le | exact hc.1 | exact hc.2 | apply And.intro)
    · have hne4 : dN ≠ 4 := by omega
      have hult : BitVec.ult (BitVec.ofNat 4 dN) 4#4 = true := by simp [BitVec.ult]; omega
      have hne4b : (BitVec.ofNat 4 dN == 4#4) = false := by
        rw [bv_eq_ofNat_iff _ 4 (by decide), BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show dN < 16 by omega)]
        exact beq_eq_false_iff_ne.mpr hne4
      have htr : (BitVec.ofNat 4 dN).truncate 2 = BitVec.ofNat 2 dN :=
        BitVec.eq_of_toNat_eq (by simp [Nat.mod_eq_of_lt hl])
      let od := if cfg.outShr then osr0 &&& bvLowMask32 (BitVec.ofNat 6 nN) else osr0 >>> (32#6 - BitVec.ofNat 6 nN)
      have hrb := bv_regWrite_eq s dN hl (od.truncate 16)
      have htr_od : (od.truncate 16).toNat = od.toNat % 65536 := BitVec.toNat_setWidth 16 od
      rw [htr_od] at hrb
      have hz := hzero_comb true
      simp only [dN, beq_eq_false_iff_ne.mpr hne4, hl, hult, hne4b, htr, ↓reduceIte, ↓reduceDIte,
        evalInstr, absState, refB, hstF, Bool.not_false, Bool.false_eq_true, Bool.true_and, Bool.and_true,
        Bool.false_and, Bool.or_false, Bool.false_or,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide, show (BitVec.ofNat 5 3 == 3#5) = true by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,
        show (BitVec.ofNat 5 3 == 10#5) = false by decide,
        instrDelay, instrSd, hdelay, hpcseq, ← hosr0, ← hcnt0_eq, ← hod, hoo, hoc,
        cR, nN, osr0, cnt0, od, Bool.not_true] at hrb ⊢
      repeat' (first | exact True.intro | rfl | exact hrb.1 | exact hrb.2.1 | exact hrb.2.2.1 | exact hrb.2.2.2 | exact hoc_le | exact hz.1 | exact hz.2 | apply And.intro)
    · have hz := hzero_comb true
      simp only [dN, h8, show (8 == 4) = false by decide, show ¬ (8 < 4) by decide,
        beq_self_eq_true, ↓reduceIte, evalInstr, refB, hstF, Bool.not_false, Bool.false_eq_true,
        Bool.true_and, Bool.and_true, Bool.false_and, Bool.or_false,
        show (BitVec.ofNat 5 3 == 0#5) = false by decide,
        show (BitVec.ofNat 5 3 == 5#5) = false by decide, show (BitVec.ofNat 5 3 == 6#5) = false by decide,
        show (BitVec.ofNat 5 3 == 8#5) = false by decide, show (BitVec.ofNat 5 3 == 9#5) = false by decide,
        show (BitVec.ofNat 5 3 == 10#5) = false by decide,
        show BitVec.ult (BitVec.ofNat 4 8) 4#4 = false by decide,
        show (BitVec.ofNat 4 8 == 4#4) = false by decide,
        instrDelay, instrSd, hdelay, hpcseq, ← hosr0, ← hcnt0_eq, hoo, hoc,
        cR, nN, osr0, cnt0, Bool.not_true]
      repeat' (first | exact True.intro | rfl | exact hoc_le | exact hz.1 | exact hz.2 | apply And.intro)

set_option maxHeartbeats 800000 in
private theorem bv_exec_op5 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 5) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  have hife : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 18 1 == 1#1) = (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) % 2 == 1) := by
    rw [bv_eq_ofNat_iff _ 1 (by decide), bv_ext_toNat, hx_eq_n]
  have hblk : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 17 1 == 1#1) = (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 17) % 2 == 1) := by
    rw [bv_eq_ofNat_iff _ 1 (by decide), bv_ext_toNat, hx_eq_n]
  have hlt : BitVec.ult s.osrCnt (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6) = decide (s.osrCnt.toNat < pullThreshold cfg) := by
    rw [BitVec.ult, hpth]
  have hzT := hzero_comb true; have hzF := hzero_comb false
  have hr0_ext : (s.r0.zeroExtend 32).toNat = s.r0.toNat := by
    rw [BitVec.toNat_setWidth, Nat.mod_eq_of_lt (by have := s.r0.isLt; omega)]
  cases hq : s.txFifo with
  | nil =>
    simp only [evalInstr, absState, hq, List.map_nil, List.isEmpty_nil, hife, hblk, hlt,
      instrDelay, instrSd,
      show (BitVec.ofNat 5 5 == 0#5) = false by decide, show (BitVec.ofNat 5 5 == 3#5) = false by decide,
      show (BitVec.ofNat 5 5 == 5#5) = true by decide, show (BitVec.ofNat 5 5 == 6#5) = false by decide,
      show (BitVec.ofNat 5 5 == 8#5) = false by decide, show (BitVec.ofNat 5 5 == 9#5) = false by decide,
      show (BitVec.ofNat 5 5 == 10#5) = false by decide,


      Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_or,
      Bool.false_eq_true, ↓reduceIte]
    cases h1 : (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) % 2 == 1 && decide (s.osrCnt.toNat < pullThreshold cfg)) <;>
    cases h2 : (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 17) % 2 == 1) <;>
      (simp only [Bool.not_true, Bool.not_false, Bool.false_eq_true, Bool.false_and,
        Bool.and_false, Bool.and_true, Bool.or_false, Bool.or_true,
        show (1#1 == 0#1) = false by decide,
        ↓reduceIte, hdelay, hpcseq, hr0_ext, Nat.mod_eq_of_lt s.r0.isLt,
        show (BitVec.ofNat 6 0).toNat = 0 from rfl, show 0 ≤ 32 by decide, hinv.osrCntLe,
        true_and];
       repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hzT.1 | exact hzT.2 | exact hzF.1 | exact hzF.2 | apply And.intro))
  | cons hd tl =>
    simp only [evalInstr, absState, hq, List.map_cons, List.isEmpty_cons, List.headD_cons, hife, hblk, hlt,
      hdelay, hpcseq, instrDelay, instrSd,
      show (BitVec.ofNat 5 5 == 0#5) = false by decide, show (BitVec.ofNat 5 5 == 3#5) = false by decide,
      show (BitVec.ofNat 5 5 == 5#5) = true by decide, show (BitVec.ofNat 5 5 == 6#5) = false by decide,
      show (BitVec.ofNat 5 5 == 8#5) = false by decide, show (BitVec.ofNat 5 5 == 9#5) = false by decide,
      show (BitVec.ofNat 5 5 == 10#5) = false by decide,


      show (0#1 == 0#1) = true by decide,
      Bool.true_and, Bool.and_true, Bool.false_and, Bool.and_false, Bool.or_false, Bool.false_or,
      Bool.true_or, Bool.or_true, Bool.false_eq_true, ↓reduceIte]
    cases h1 : (((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) % 2 == 1 && decide (s.osrCnt.toNat < pullThreshold cfg)) <;>
      (simp only [Bool.not_true, Bool.not_false, Bool.false_eq_true,
        Bool.and_true,
        ↓reduceIte, Nat.mod_eq_of_lt hd.isLt, show (BitVec.ofNat 6 0).toNat = 0 from rfl,
        show 0 ≤ 32 by decide, hinv.osrCntLe, true_and];
       repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hzT.1 | exact hzT.2 | apply And.intro))

set_option maxHeartbeats 800000 in
private theorem bv_exec_op6 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 6) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  simp only [hop] at hsupp
  let dN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16
  let mN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 13) % 4
  let sN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 9) % 16
  have hd_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 15 4 = BitVec.ofNat 4 dN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
  have hm_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 13 2 = BitVec.ofNat 2 mN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
  have hs_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 9 4 = BitVec.ofNat 4 sN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
  have hm_ne3 : mN ≠ 3 := fun h => by simp [mN, h, isPhaseSupportedInstr] at hsupp
  let mraw : BitVec 32 :=
    if BitVec.ofNat 4 sN == 0#4 then s.r0.zeroExtend 32
    else if BitVec.ofNat 4 sN == 1#4 then s.r1.zeroExtend 32
    else if BitVec.ofNat 4 sN == 2#4 then s.r2.zeroExtend 32
    else if BitVec.ofNat 4 sN == 3#4 then s.r3.zeroExtend 32
    else if BitVec.ofNat 4 sN == 7#4 then s.osr
    else 0#32
  have hmv : (if BitVec.ofNat 2 mN == 1#2 then ~~~mraw else if BitVec.ofNat 2 mN == 2#2 then bvRev32 mraw else mraw).toNat =
      evalMovSrc (absState s) mN sN := by
    have hraw : mraw.toNat = match sN % 16 with
        | 0 => s.r0.toNat % 65536 | 1 => s.r1.toNat % 65536
        | 2 => s.r2.toNat % 65536 | 3 => s.r3.toNat % 65536
        | 7 => s.osr.toNat % 2 ^ 32 | _ => 0 := by
      have hlt16 : sN < 16 := Nat.mod_lt _ (by decide)
      rw [Nat.mod_eq_of_lt hlt16]; dsimp only [mraw]
      revert hlt16; generalize sN = k; intro hk
      match k, hk with
      | 0, _ => simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt s.r0.isLt, Nat.mod_eq_of_lt (show s.r0.toNat < 2 ^ 32 by have := s.r0.isLt; omega)]
      | 1, _ => simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt s.r1.isLt, Nat.mod_eq_of_lt (show s.r1.toNat < 2 ^ 32 by have := s.r1.isLt; omega)]
      | 2, _ => simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt s.r2.isLt, Nat.mod_eq_of_lt (show s.r2.toNat < 2 ^ 32 by have := s.r2.isLt; omega)]
      | 3, _ => simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt s.r3.isLt, Nat.mod_eq_of_lt (show s.r3.toNat < 2 ^ 32 by have := s.r3.isLt; omega)]
      | 7, _ => simp [Nat.mod_eq_of_lt s.osr.isLt]
      | 4, _ | 5, _ | 6, _ | 8, _ | 9, _ | 10, _ | 11, _ | 12, _ | 13, _ | 14, _ | 15, _ => rfl
      | _ + 16, h => omega
    unfold evalMovSrc absState; dsimp only
    have hlt4 : mN < 4 := Nat.mod_lt _ (by decide)
    rw [Nat.mod_eq_of_lt hlt4]
    have hmc : mN = 0 ∨ mN = 1 ∨ mN = 2 ∨ mN = 3 := by omega
    rcases hmc with hm | hm | hm | hm
    · simp only [hm, show (BitVec.ofNat 2 0 == 1#2) = false by decide,
        show (BitVec.ofNat 2 0 == 2#2) = false by decide, Bool.false_eq_true, ↓reduceIte]
      exact hraw
    · simp only [hm, show (BitVec.ofNat 2 1 == 1#2) = true by decide, ↓reduceIte]
      rw [BitVec.toNat_not]
      exact congrArg (2 ^ 32 - 1 - ·) ((Nat.mod_eq_of_lt mraw.isLt).symm.trans (congrArg (· % 2 ^ 32) hraw))
    · simp only [hm, show (BitVec.ofNat 2 2 == 1#2) = false by decide,
        show (BitVec.ofNat 2 2 == 2#2) = true by decide, Bool.false_eq_true, ↓reduceIte]
      rw [bvRev32_toNat]; exact congrArg rev32 hraw
    · simp only [hm, show (BitVec.ofNat 2 3 == 1#2) = false by decide,
        show (BitVec.ofNat 2 3 == 2#2) = false by decide, Bool.false_eq_true, ↓reduceIte]
      exact hraw
  have hz := hzero_comb true
  rw [hd_bv, hm_bv, hs_bv]
  by_cases hnop : dN = 8 ∧ mN = 0 ∧ sN = 8
  · simp only [dN, mN, sN, hnop.1, hnop.2.1, hnop.2.2, beq_self_eq_true,
      show (0 == 3) = false by decide, show BitVec.ult (BitVec.ofNat 4 8) 4#4 = false by decide,
      show (BitVec.ofNat 4 8 == 7#4) = false by decide,
      show (BitVec.ofNat 5 6 == 0#5) = false by decide, show (BitVec.ofNat 5 6 == 3#5) = false by decide,
      show (BitVec.ofNat 5 6 == 5#5) = false by decide,
      show (BitVec.ofNat 5 6 == 8#5) = false by decide, show (BitVec.ofNat 5 6 == 9#5) = false by decide,
      show (BitVec.ofNat 5 6 == 10#5) = false by decide,
      Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.or_false,
      Bool.not_true, ↓reduceIte, evalInstr, absState, instrDelay, instrSd, hdelay, hpcseq]
    repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro)
  · have hnb : (dN == 8 && mN == 0 && sN == 8) = false := by
      by_cases a : dN = 8 <;> by_cases b : mN = 0 <;> by_cases c : sN = 8 <;> simp_all
    by_cases hl : dN < 4
    · have hult : BitVec.ult (BitVec.ofNat 4 dN) 4#4 = true := by simp [BitVec.ult]; omega
      have hne7 : (BitVec.ofNat 4 dN == 7#4) = false := by
        rw [bv_eq_ofNat_iff _ 7 (by decide), BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show dN < 16 by omega)]
        exact beq_eq_false_iff_ne.mpr (by omega)
      have htr : (BitVec.ofNat 4 dN).truncate 2 = BitVec.ofNat 2 dN :=
        BitVec.eq_of_toNat_eq (by simp [Nat.mod_eq_of_lt hl])
      let mv := if BitVec.ofNat 2 mN == 1#2 then ~~~mraw else if BitVec.ofNat 2 mN == 2#2 then bvRev32 mraw else mraw
      have hrb := bv_regWrite_eq s dN hl (mv.truncate 16)
      rw [BitVec.toNat_setWidth 16 mv, hmv] at hrb
      simp only [dN, mN, sN, beq_eq_false_iff_ne.mpr hm_ne3, hnb, hl, hult, hne7, htr, ↓reduceIte,
        evalInstr, instrDelay, instrSd, hdelay, hpcseq, Bool.false_eq_true, Bool.true_and,
        Bool.false_and, Bool.or_false, Bool.false_or, Bool.not_true,
        show (BitVec.ofNat 5 6 == 0#5) = false by decide, show (BitVec.ofNat 5 6 == 3#5) = false by decide,
        show (BitVec.ofNat 5 6 == 5#5) = false by decide, show (BitVec.ofNat 5 6 == 6#5) = true by decide,
        show (BitVec.ofNat 5 6 == 8#5) = false by decide, show (BitVec.ofNat 5 6 == 9#5) = false by decide,
        show (BitVec.ofNat 5 6 == 10#5) = false by decide, mv, mraw] at hrb ⊢
      repeat' (first | exact True.intro | rfl | exact hrb.1 | exact hrb.2.1 | exact hrb.2.2.1 | exact hrb.2.2.2 | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro)
    · have h7 : dN = 7 := by
        by_cases h : dN = 7
        · exact h
        · simp [dN, mN, sN, hm_ne3, hnb, hl, h, isPhaseSupportedInstr] at hsupp
      have hmv_lt : evalMovSrc (absState s) mN sN < 2 ^ 32 := by rw [← hmv]; exact BitVec.isLt _
      simp only [dN, mN, sN, beq_eq_false_iff_ne.mpr hm_ne3, h7,
        show (7 == 8) = false by decide, show ¬ (7 < 4) by decide, beq_self_eq_true, ↓reduceDIte,
        show BitVec.ult (BitVec.ofNat 4 7) 4#4 = false by decide,

        show (BitVec.ofNat 5 6 == 0#5) = false by decide, show (BitVec.ofNat 5 6 == 3#5) = false by decide,
        show (BitVec.ofNat 5 6 == 5#5) = false by decide,
        show (BitVec.ofNat 5 6 == 8#5) = false by decide, show (BitVec.ofNat 5 6 == 9#5) = false by decide,
        show (BitVec.ofNat 5 6 == 10#5) = false by decide,
        Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.or_false, Bool.false_or,
        Bool.not_true, ↓reduceIte, evalInstr, instrDelay, instrSd, hdelay, hpcseq,
        hmv, Nat.mod_eq_of_lt hmv_lt, mraw, show (BitVec.ofNat 6 0).toNat = 0 from rfl,
        show 0 ≤ 32 by decide]
      simp only [absState]
      repeat' (first | exact True.intro | rfl | exact hz.1 | exact hz.2 | apply And.intro)

set_option maxHeartbeats 800000 in
private theorem bv_exec_op8 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 8) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  simp only [hop] at hsupp
  have hb18 : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) % 2 = 0 := by
    have := Nat.mod_lt ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) (show 0 < 2 by decide)
    by_cases h1 : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 18) % 2 = 1
    · simp [h1, isPhaseSupportedInstr] at hsupp
    · omega
  let rN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 16) % 4
  have hr_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 16 2 = BitVec.ofNat 2 rN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])
  have hi_n : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 16).toNat = (prog.fetch s.pc.toNat % 2 ^ 19) % 65536 := by
    rw [BitVec.toNat_setWidth, hx_eq_n]
  have hrb := bv_regWrite_eq s rN (Nat.mod_lt _ (by decide)) (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 16)
  rw [hi_n] at hrb
  have hz := hzero_comb true
  rw [hr_bv]
  simp only [hb18, show (0 == 1) = false by decide, Bool.false_eq_true, ↓reduceIte,
    evalInstr, instrDelay, instrSd, hdelay, hpcseq, Bool.true_and, Bool.false_and,
    Bool.or_false, Bool.false_or, Bool.not_true,
    show (BitVec.ofNat 5 8 == 0#5) = false by decide, show (BitVec.ofNat 5 8 == 3#5) = false by decide,
    show (BitVec.ofNat 5 8 == 5#5) = false by decide, show (BitVec.ofNat 5 8 == 6#5) = false by decide,
    show (BitVec.ofNat 5 8 == 8#5) = true by decide, show (BitVec.ofNat 5 8 == 9#5) = false by decide,
    show (BitVec.ofNat 5 8 == 10#5) = false by decide,
    Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide) : (prog.fetch s.pc.toNat % 2 ^ 19) % 65536 < 65536)]
  repeat' (first | exact True.intro | rfl | exact hrb.1 | exact hrb.2.1 | exact hrb.2.2.1 | exact hrb.2.2.2 | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro)

private theorem bv_sub16 (aa ab : BitVec 16) : (aa - ab).toNat = (aa.toNat + 65536 - ab.toNat) % 65536 := by
  have hA := aa.isLt; have hB := ab.isLt; rw [BitVec.toNat_sub]; omega

private theorem bv_and16 (aa ab : BitVec 16) : (aa &&& ab).toNat = (aa.toNat &&& ab.toNat) % 65536 := by
  have h := (aa &&& ab).isLt; rw [BitVec.toNat_and] at h ⊢; exact (Nat.mod_eq_of_lt h).symm

private theorem bv_or16 (aa ab : BitVec 16) : (aa ||| ab).toNat = (aa.toNat ||| ab.toNat) % 65536 := by
  have h := (aa ||| ab).isLt; rw [BitVec.toNat_or] at h ⊢; exact (Nat.mod_eq_of_lt h).symm

private theorem bv_xor16 (aa ab : BitVec 16) : (aa ^^^ ab).toNat = (aa.toNat ^^^ ab.toNat) % 65536 := by
  have h := (aa ^^^ ab).isLt; rw [BitVec.toNat_xor] at h ⊢; exact (Nat.mod_eq_of_lt h).symm

private theorem bv_shl16 (aa ab : BitVec 16) : (aa <<< ab.truncate 4).toNat = (aa.toNat * 2 ^ (ab.toNat % 16)) % 65536 := by
  simp [Nat.shiftLeft_eq, BitVec.toNat_setWidth]

private theorem bv_shr16 (aa ab : BitVec 16) : (aa >>> ab.truncate 4).toNat = (aa.toNat / 2 ^ (ab.toNat % 16)) % 65536 := by
  have h : aa.toNat / 2 ^ (ab.toNat % 16) < 65536 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) aa.isLt
  simp [Nat.shiftRight_eq_div_pow, BitVec.toNat_setWidth, Nat.mod_eq_of_lt h]

private theorem bv_evalAlu_eq (s : CoreState) (k : Nat) (hk : k < 8)
    (rd : Fin 4) (uI : Bool) (immN : Nat) (aa ab : BitVec 16)
    (haa : aa.toNat = readReg s rd)
    (hab : ab.toNat = if uI then immN % 65536 else readReg s ⟨immN % 4, Nat.mod_lt _ (by decide)⟩ % 65536) :
    (if BitVec.ofNat 3 k == 0#3 then aa + ab
     else if BitVec.ofNat 3 k == 1#3 then aa - ab
     else if BitVec.ofNat 3 k == 2#3 then aa &&& ab
     else if BitVec.ofNat 3 k == 3#3 then aa ||| ab
     else if BitVec.ofNat 3 k == 4#3 then aa ^^^ ab
     else if BitVec.ofNat 3 k == 5#3 then aa <<< ab.truncate 4
     else if BitVec.ofNat 3 k == 6#3 then aa >>> ab.truncate 4
     else aa - ab).toNat = evalAlu s k rd uI immN := by
  unfold evalAlu; dsimp only
  rw [Nat.mod_eq_of_lt hk, ← haa, ← hab]
  have hA : aa.toNat % 65536 = aa.toNat := Nat.mod_eq_of_lt aa.isLt
  rw [hA]
  have heq : ∀ n < 8,
      (if BitVec.ofNat 3 n == 0#3 then aa + ab
       else if BitVec.ofNat 3 n == 1#3 then aa - ab
       else if BitVec.ofNat 3 n == 2#3 then aa &&& ab
       else if BitVec.ofNat 3 n == 3#3 then aa ||| ab
       else if BitVec.ofNat 3 n == 4#3 then aa ^^^ ab
       else if BitVec.ofNat 3 n == 5#3 then aa <<< ab.truncate 4
       else if BitVec.ofNat 3 n == 6#3 then aa >>> ab.truncate 4
       else aa - ab).toNat =
      (if n == 0 then (aa.toNat + ab.toNat) % 65536
       else if n == 1 then (aa.toNat + 65536 - ab.toNat) % 65536
       else if n == 2 then (aa.toNat &&& ab.toNat) % 65536
       else if n == 3 then (aa.toNat ||| ab.toNat) % 65536
       else if n == 4 then (aa.toNat ^^^ ab.toNat) % 65536
       else if n == 5 then (aa.toNat * 2 ^ (ab.toNat % 16)) % 65536
       else if n == 6 then (aa.toNat / 2 ^ (ab.toNat % 16)) % 65536
       else (aa.toNat + 65536 - ab.toNat) % 65536) := by
    intro n hn
    by_cases h0 : n = 0; · subst h0; exact BitVec.toNat_add aa ab
    by_cases h1 : n = 1
    · subst h1
      simp only [show (1 == 0) = false by decide, show (1 == 1) = true by decide,
        show (1#3 == 0#3) = false by decide, show (1#3 == 1#3) = true by decide,
        Bool.false_eq_true, ↓reduceIte]
      exact bv_sub16 aa ab
    by_cases h2 : n = 2; · subst h2; exact bv_and16 aa ab
    by_cases h3 : n = 3; · subst h3; exact bv_or16 aa ab
    by_cases h4 : n = 4; · subst h4; exact bv_xor16 aa ab
    by_cases h5 : n = 5; · subst h5; exact bv_shl16 aa ab
    by_cases h6 : n = 6; · subst h6; exact bv_shr16 aa ab
    have h7 : n = 7 := by omega
    subst h7
    simp only [show (7 == 0) = false by decide, show (7 == 1) = false by decide,
      show (7 == 2) = false by decide, show (7 == 3) = false by decide,
      show (7 == 4) = false by decide, show (7 == 5) = false by decide,
      show (7 == 6) = false by decide, show (7#3 == 0#3) = false by decide,
      show (7#3 == 1#3) = false by decide, show (7#3 == 2#3) = false by decide,
      show (7#3 == 3#3) = false by decide, show (7#3 == 4#3) = false by decide,
      show (7#3 == 5#3) = false by decide, show (7#3 == 6#3) = false by decide,
      Bool.false_eq_true, ↓reduceIte]
    exact bv_sub16 aa ab
  rw [heq k hk]
  rcases (show k = 0 ∨ k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 by omega) with
    rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> rfl

set_option maxHeartbeats 800000 in
private theorem bv_exec_op9 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 9) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  let aopN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 16) % 8
  let rdN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 14) % 4
  let uI := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 13) % 2 == 1
  let immN := (prog.fetch s.pc.toNat % 2 ^ 19) % 8192
  have haop_lt : aopN < 8 := Nat.mod_lt _ (by decide)
  have hrd_lt : rdN < 4 := Nat.mod_lt _ (by decide)
  have haop_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 16 3 = BitVec.ofNat 3 aopN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt haop_lt])
  have hrd_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 14 2 = BitVec.ofNat 2 rdN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hrd_lt])
  have hui_eq : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 13 1 == 1#1) = uI := by
    rw [bv_eq_ofNat_iff _ 1 (by decide), bv_ext_toNat, hx_eq_n]
  have himm_n : ((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 13).zeroExtend 16).toNat = immN := by
    rw [BitVec.toNat_setWidth, BitVec.toNat_setWidth, hx_eq_n]
    have : immN < 8192 := Nat.mod_lt _ (by decide)
    exact Nat.mod_eq_of_lt (by omega)
  have hrs_n : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 2).toNat = immN % 4 := by
    rw [BitVec.toNat_setWidth, hx_eq_n]; dsimp [immN]; omega
  let aa := bvReadReg s.r0 s.r1 s.r2 s.r3 (BitVec.ofNat 2 rdN)
  let ab := if uI then (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 13).zeroExtend 16
            else bvReadReg s.r0 s.r1 s.r2 s.r3 (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 2)
  have haa : aa.toNat = readReg (absState s) ⟨rdN, hrd_lt⟩ := by
    rw [bvReadReg_toNat]; congr 1; apply Fin.ext; simp [Nat.mod_eq_of_lt hrd_lt]
  have hab : ab.toNat = if uI then immN % 65536 else readReg (absState s) ⟨immN % 4, Nat.mod_lt _ (by decide)⟩ % 65536 := by
    dsimp only [ab]
    by_cases hu : uI = true
    · simp [hu, himm_n, Nat.mod_eq_of_lt (show immN < 65536 by have := Nat.mod_lt (prog.fetch s.pc.toNat % 2 ^ 19) (show 0 < 8192 by decide); omega)]
    · have huF : uI = false := Bool.eq_false_iff.mpr hu
      simp only [huF, Bool.false_eq_true, ↓reduceIte, bvReadReg_toNat]
      have heq : (⟨(((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 2).toNat, BitVec.isLt _⟩ : Fin 4) =
          ⟨immN % 4, Nat.mod_lt _ (by decide)⟩ := Fin.ext hrs_n
      rw [heq, Nat.mod_eq_of_lt (show readReg (absState s) _ < 65536 by
        rw [← heq, ← bvReadReg_toNat]; exact BitVec.isLt _)]
  let ares : BitVec 16 :=
    if BitVec.ofNat 3 aopN == 0#3 then aa + ab
    else if BitVec.ofNat 3 aopN == 1#3 then aa - ab
    else if BitVec.ofNat 3 aopN == 2#3 then aa &&& ab
    else if BitVec.ofNat 3 aopN == 3#3 then aa ||| ab
    else if BitVec.ofNat 3 aopN == 4#3 then aa ^^^ ab
    else if BitVec.ofNat 3 aopN == 5#3 then aa <<< ab.truncate 4
    else if BitVec.ofNat 3 aopN == 6#3 then aa >>> ab.truncate 4
    else aa - ab
  have hares : ares.toNat = evalAlu (absState s) aopN ⟨rdN, hrd_lt⟩ uI immN :=
    bv_evalAlu_eq (absState s) aopN haop_lt ⟨rdN, hrd_lt⟩ uI immN aa ab haa hab
  have hz := hzero_comb true
  rw [haop_bv, hrd_bv, hui_eq]
  by_cases h7 : aopN = 7
  · simp only [aopN, h7, show (7 % 8 == 7) = true by decide,
      show (BitVec.ofNat 3 7 != 7#3) = false by decide,
      show (BitVec.ofNat 5 9 == 0#5) = false by decide, show (BitVec.ofNat 5 9 == 3#5) = false by decide,
      show (BitVec.ofNat 5 9 == 5#5) = false by decide, show (BitVec.ofNat 5 9 == 6#5) = false by decide,
      show (BitVec.ofNat 5 9 == 8#5) = false by decide, show (BitVec.ofNat 5 9 == 9#5) = true by decide,
      show (BitVec.ofNat 5 9 == 10#5) = false by decide,
      Bool.false_eq_true, Bool.and_true, Bool.false_and, Bool.and_false,
      Bool.or_false, Bool.not_true, ↓reduceIte,
      evalInstr, absState, instrDelay, instrSd, hdelay, hpcseq]
    repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro)
  · have hne7b : (BitVec.ofNat 3 aopN != 7#3) = true := by
      rw [bv_ne_ofNat_iff _ 7 (by decide), BitVec.toNat_ofNat, Nat.mod_eq_of_lt haop_lt]
      exact bne_iff_ne.mpr h7
    have hne7n : (aopN % 8 == 7) = false := by rw [Nat.mod_eq_of_lt haop_lt]; exact beq_eq_false_iff_ne.mpr h7
    have hrb := bv_regWrite_eq s rdN hrd_lt ares
    rw [hares] at hrb
    simp only [aopN, rdN, uI, immN, hne7b, hne7n, Bool.false_eq_true, ↓reduceIte,
      evalInstr, instrDelay, instrSd, hdelay, hpcseq, Bool.true_and, Bool.and_true,
      Bool.false_and, Bool.or_false, Bool.or_true, Bool.not_true,
      show (BitVec.ofNat 5 9 == 0#5) = false by decide, show (BitVec.ofNat 5 9 == 3#5) = false by decide,
      show (BitVec.ofNat 5 9 == 5#5) = false by decide, show (BitVec.ofNat 5 9 == 6#5) = false by decide,
      show (BitVec.ofNat 5 9 == 8#5) = false by decide, show (BitVec.ofNat 5 9 == 9#5) = true by decide,
      show (BitVec.ofNat 5 9 == 10#5) = false by decide, ares, aa, ab] at hrb ⊢
    repeat' (first | exact True.intro | rfl | exact hrb.1 | exact hrb.2.1 | exact hrb.2.2.1 | exact hrb.2.2.2 | exact hinv.osrCntLe | exact hz.1 | exact hz.2 | apply And.intro)

set_option maxHeartbeats 800000 in
private theorem bv_exec_op10 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat)
    (hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 = 10) :
    BvExecGoal coreIdx prog cfg s e := by
  unfold BvExecGoal
  have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
  have hw_nat : (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).toNat = prog.fetch s.pc.toNat := by
    simp [Nat.mod_eq_of_lt hw_lt]
  have hsc_le : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    simp [BitVec.ule]; have := hcfg.sideCountLe; omega
  have hside := bvSide_bits_eq cfg ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) true hcfg.sideBaseLt hcfg.sideCountLe hcfg.sidePindirFalse
  have hsd_nat : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).toNat = (prog.fetch s.pc.toNat / 2 ^ 19) % 256 := by
    rw [bv_ext_toNat, hw_nat]
  have hdelay : (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) &&&
      (if (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4) == 8#4
       then 0xFF#8
       else (1#8 <<< (8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4)) - 1#8)).toNat =
      sideDelay (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) := by
    have h := bvSideDelay_toNat ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) (BitVec.ofNat 3 cfg.sideCount)
      (if cfg.sideOpt then 1#1 else 0#1) hsc_le
    unfold sideDelay sideDelayBits sideCount coreSideConfig
    have hso : (if cfg.sideOpt then 1#1 else 0#1).toNat = cfg.sideOpt.toNat := by cases cfg.sideOpt <;> rfl
    have hlt8 : cfg.sideCount < 8 := by have := hcfg.sideCountLe; omega
    simpa [hsd_nat, hso, Nat.mod_eq_of_lt hlt8, Nat.min_eq_left hcfg.sideCountLe,
      Nat.mod_eq_of_lt (Nat.mod_lt (prog.fetch s.pc.toNat / 2 ^ 19) (show 0 < 256 by decide))] using h
  have hpcseq : (if s.pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
      else s.pc + 1#10).toNat = pcSeq prog s.pc.toNat := by
    unfold pcSeq; rw [bv_eq_ofNat_iff _ _ hcfg.wrapTopLt]
    split <;> simp [Nat.mod_eq_of_lt hcfg.wrapBotLt]
  have hpth : (if BitVec.ofNat 5 cfg.pullThresh == 0#5 then 32#6
      else (BitVec.ofNat 5 cfg.pullThresh).zeroExtend 6).toNat = pullThreshold cfg := by
    unfold pullThreshold; rw [bv_eq_ofNat_iff _ 0 (by decide), BitVec.toNat_ofNat]
    by_cases h0 : cfg.pullThresh % 32 = 0
    · simp [h0]
    · have : cfg.pullThresh % 32 < 32 := Nat.mod_lt _ (by decide)
      simp [h0, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show cfg.pullThresh % 32 < 64 by omega)]
  have hside_comb : ∀ (mMask mVal : BitVec 32) (mw : SideWrites) (comp : Bool),
      (∀ p < 32, ownerWordBit mMask.toNat p = ownerWordBit mw.outEn p) →
      (∀ p < 32, ownerWordBit mMask.toNat p = true → ownerWordBit mVal.toNat p = ownerWordBit mw.outVal p) →
      let sideLow : BitVec 32 := (1#32 <<< (BitVec.ofNat 3 cfg.sideCount).zeroExtend 5) - 1#32
      let dbits : BitVec 4 := 8#4 - (BitVec.ofNat 3 cfg.sideCount).zeroExtend 4 - (if cfg.sideOpt then 1#1 else 0#1).zeroExtend 4
      let sideAct : Bool := (BitVec.ofNat 3 cfg.sideCount != 0#3) &&
        (((if cfg.sideOpt then 1#1 else 0#1) == 0#1) || (((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8).extractLsb' 7 1 == 1#1))
      let sMask := if sideAct then bvRotl32 sideLow (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sVal := if sideAct then bvRotl32 (((((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 19 8) >>> dbits).zeroExtend 32) &&& sideLow) (BitVec.ofNat 5 cfg.sideBase) else 0#32
      let sw := sideEffect (coreSideConfig cfg ((prog.fetch s.pc.toNat / 2 ^ 19) % 256)) true comp
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = ownerWordBit (combineWrites mw sw).outEn p) ∧
      (∀ p < 32, ownerWordBit (mMask ||| sMask).toNat p = true →
        ownerWordBit ((sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)).toNat p =
          ownerWordBit (combineWrites mw sw).outVal p) := by
    intro mMask mVal mw comp hmE hmV
    dsimp only; rw [side_completion_independent _ true comp true]
    exact bv_combineWrites_eq mMask mVal _ _ mw _ hmE hmV
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.1 p hp)
      (fun p hp => by simpa [hsc_le, hsd_nat] using hside.2 p hp)
  have hzE : ∀ p < 32, ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outEn p := fun _ _ => rfl
  have hzV : ∀ p < 32, ownerWordBit (0#32).toNat p = true → ownerWordBit (0#32).toNat p = ownerWordBit (⟨0, 0, 0, 0⟩ : SideWrites).outVal p := fun _ _ _ => rfl
  have hzero_comb := fun (c : Bool) => hside_comb 0#32 0#32 ⟨0, 0, 0, 0⟩ c hzE hzV
  rcases hclean with ⟨hsupp, hmovc⟩
  dsimp only [bvCoreStep, mkCoreIn]
  rw [hinv.fetchSynced]
  change _
  have hop_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5).toNat = (prog.fetch s.pc.toNat / 2 ^ 27) % 32 := by
    rw [bv_ext_toNat, hw_nat]
  have hx_eq_n : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).toNat = prog.fetch s.pc.toNat % 2 ^ 19 := by
    rw [bv_ext_toNat, hw_nat]; simp
  simp only [he.enable, hcnt0, hhal0, hflt0, hdcnt0, hbk, hsc_le, beq_self_eq_true,
    Bool.true_and, Bool.and_true, Bool.not_true,
    Bool.or_false, ↓reduceIte, bv1_eq_true, show (0#8 != 0#8) = false by decide,
    Bool.false_eq_true, show (0#1 == 1#1) = false by decide]
  unfold decodeWord at hsupp ⊢
  dsimp only at hsupp ⊢
  rw [show (BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 27 5 =
      BitVec.ofNat 5 ((prog.fetch s.pc.toNat / 2 ^ 27) % 32) from
      BitVec.eq_of_toNat_eq (by rw [hop_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))])]
  rw [hop]
  let actN := ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 17) % 4
  let pidN := (prog.fetch s.pc.toNat % 2 ^ 19) % 32
  have hact_lt : actN < 4 := Nat.mod_lt _ (by decide)
  have hpid_lt : pidN < 32 := Nat.mod_lt _ (by decide)
  have hact_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).extractLsb' 17 2 = BitVec.ofNat 2 actN :=
    BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hact_lt])
  have hpid_bv : ((BitVec.ofNat 32 (prog.fetch s.pc.toNat)).extractLsb' 0 19).truncate 5 = BitVec.ofNat 5 pidN :=
    BitVec.eq_of_toNat_eq (by rw [BitVec.toNat_setWidth, hx_eq_n, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hpid_lt])
  have hbm : ∀ p < 32, ownerWordBit (1#32 <<< BitVec.ofNat 5 pidN).toNat p = (p == pidN) := by
    intro p hp; rw [ownerWordBit_of_bv _ p hp]
    have h1 : ((((1#32 <<< BitVec.ofNat 5 pidN) >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) =
        (BitVec.ofNat 5 p == BitVec.ofNat 5 pidN) := by
      generalize BitVec.ofNat 5 pidN = a; generalize BitVec.ofNat 5 p = b; bv_decide
    rw [h1, bv_eq_ofNat_iff _ pidN hpid_lt, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hp]
  let pinMw : Nat → SideWrites := fun a =>
    match a with
    | 0 => ⟨maskWord (fun k => k == pidN), 0, 0, 0⟩
    | 1 => ⟨maskWord (fun k => k == pidN), maskWord (fun k => k == pidN), 0, 0⟩
    | 2 => ⟨maskWord (fun k => k == pidN), if ownerWordBit s.pinOut.toNat pidN then 0 else maskWord (fun k => k == pidN), 0, 0⟩
    | _ => ⟨0, 0, 0, 0⟩
  have hc := hside_comb
    (if BitVec.ofNat 2 actN != 3#2 then 1#32 <<< BitVec.ofNat 5 pidN else 0#32)
    (if BitVec.ofNat 2 actN == 0#2 then 0#32
     else if BitVec.ofNat 2 actN == 1#2 then 1#32 <<< BitVec.ofNat 5 pidN
     else if BitVec.ofNat 2 actN == 2#2 then
       (if ((s.pinOut >>> BitVec.ofNat 5 pidN) &&& 1#32) == 1#32 then 0#32 else 1#32 <<< BitVec.ofNat 5 pidN)
     else 0#32)
    (pinMw actN) true
    (fun p hp => by
      have hac : actN = 0 ∨ actN = 1 ∨ actN = 2 ∨ actN = 3 := by omega
      rcases hac with ha | ha | ha | ha <;> simp only [ha, pinMw]
      · simpa [ownerWordBit_maskWord _ p hp] using hbm p hp
      · simpa [ownerWordBit_maskWord _ p hp] using hbm p hp
      · simpa [ownerWordBit_maskWord _ p hp] using hbm p hp
      · rfl)
    (fun p hp _ => by
      rw [← ownerWordBit_of_bv s.pinOut pidN hpid_lt]
      have hac : actN = 0 ∨ actN = 1 ∨ actN = 2 ∨ actN = 3 := by omega
      rcases hac with ha | ha | ha | ha <;> simp only [ha, pinMw]
      · rfl
      · simpa [ownerWordBit_maskWord _ p hp] using hbm p hp
      · cases ownerWordBit s.pinOut.toNat pidN
        · simp only [Bool.false_eq_true, ↓reduceIte, ownerWordBit_maskWord _ p hp]; exact hbm p hp
        · simp only [↓reduceIte]; rfl
      · rfl)
  have hpid_mod : (prog.fetch s.pc.toNat % 2 ^ 19) % 32 % 32 = pidN := Nat.mod_eq_of_lt hpid_lt
  have hact_mod : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 17) % 4 % 4 = actN := Nat.mod_eq_of_lt hact_lt
  dsimp only [pinMw] at hc
  rw [hact_bv, hpid_bv]
  simp only [evalInstr, absState, hpid_mod, hact_mod,
    instrDelay, instrSd, hdelay, hpcseq, Bool.true_and, Bool.false_and, Bool.or_false,
    Bool.false_eq_true, Bool.not_true, ↓reduceIte,
    show (BitVec.ofNat 5 10 == 0#5) = false by decide, show (BitVec.ofNat 5 10 == 3#5) = false by decide,
    show (BitVec.ofNat 5 10 == 5#5) = false by decide, show (BitVec.ofNat 5 10 == 6#5) = false by decide,
    show (BitVec.ofNat 5 10 == 8#5) = false by decide, show (BitVec.ofNat 5 10 == 9#5) = false by decide,
    show (BitVec.ofNat 5 10 == 10#5) = true by decide]
  have hac : actN = 0 ∨ actN = 1 ∨ actN = 2 ∨ actN = 3 := by omega
  rcases hac with ha | ha | ha | ha <;> simp only [ha] at hc ⊢ <;>
    repeat' (first | exact True.intro | rfl | exact hinv.osrCntLe | exact hc.1 | exact hc.2 | apply And.intro)

/-- Core `bvCoreStep ↔ evalInstr` agreement when executing a clean supported word. -/
private theorem bv_exec_fields_eq (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hcnt0 : s.cnt = 0#16) (hhal0 : s.halted = 0#1) (hflt0 : s.fault = 0#1)
    (hdcnt0 : s.dcnt = 0#8) (hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val)
    (hclean : ProgramCleanAt prog s.pc.toNat) :
    let bo := bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)
    let instr := decodeWord (prog.fetch s.pc.toNat)
    let res := evalInstr cfg (absState s) instr
    let sReg := match res.regWrite with | some (rd, v) => writeReg (absState s) rd v | none => absState s
    let (nOsr, nOsrC) := match res.osrWrite with | some (o, c) => (o, c) | none => (s.osr.toNat, s.osrCnt.toNat)
    let sideW := sideEffect (coreSideConfig cfg (instrSd instr)) true res.complete
    let mainW := if res.complete then res.mainWrites else ⟨0, 0, 0, 0⟩
    let ownW := combineWrites mainW sideW
    (bo.exec == 1#1) = true ∧
    (bo.commit == 1#1) = res.complete ∧
    bo.next_pc.toNat = (if res.complete then (match res.jumpTarget with | some t => t % 1024 | none => pcSeq prog s.pc.toNat) else s.pc.toNat) ∧
    bo.next_r0.toNat = sReg.r0 ∧ bo.next_r1.toNat = sReg.r1 ∧
    bo.next_r2.toNat = sReg.r2 ∧ bo.next_r3.toNat = sReg.r3 ∧
    bo.next_osr.toNat = nOsr ∧ bo.next_osr_cnt.toNat = nOsrC ∧ bo.next_osr_cnt.toNat ≤ 32 ∧
    (bo.fifo_core_pop == 1#1) = res.txPop ∧
    bo.next_dcnt.toNat = (if res.complete then instrDelay cfg instr else 0) ∧
    (bo.next_halted == 1#1) = res.setHalted ∧
    (bo.next_fault == 1#1) = false ∧
    (bo.next_stalled == 1#1) = (!res.complete && !res.setHalted) ∧
    (∀ p < 32, ownerWordBit bo.wr_out_en.toNat p = ownerWordBit ownW.outEn p) ∧
    (∀ p < 32, ownerWordBit bo.wr_out_en.toNat p = true →
      ownerWordBit bo.wr_out_val_masked.toNat p = ownerWordBit ownW.outVal p) := by
  change BvExecGoal coreIdx prog cfg s e
  have hsupp := hclean.1
  unfold decodeWord at hsupp; dsimp only at hsupp
  match hop : (prog.fetch s.pc.toNat / 2 ^ 27) % 32 with
  | 0 => exact bv_exec_op0 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 3 => exact bv_exec_op3 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 5 => exact bv_exec_op5 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 6 => exact bv_exec_op6 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 8 => exact bv_exec_op8 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 9 => exact bv_exec_op9 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 10 => exact bv_exec_op10 coreIdx prog cfg s e hcfg hinv he hcnt0 hhal0 hflt0 hdcnt0 hbk hclean hop
  | 1 | 4 | 7 | 11 | 12 | _ + 13 => simp [hop, isPhaseSupportedInstr] at hsupp
  | 2 => by_cases h4 : ((prog.fetch s.pc.toNat % 2 ^ 19) / 2 ^ 15) % 16 = 4 <;>
          simp [hop, h4, isPhaseSupportedInstr] at hsupp

/-- **Master Single-Cycle Silicon Bisimulation Theorem**: on any clean supported
instruction (`isPhaseSupportedInstr ∧ isMovSrcCleanWord`), the machine-extracted
`src/pe_core.sv` (`rtlCoreStep`) + `src/pe_chip.sv` (`rtlChipPinStep`) transition
matches `Wirelingo.evalCycle` on every architectural register, event wire, and
output pin, and preserves `RtlStateInv` (including 1-cycle registered SRAM pre-fetch). -/
theorem rtl_step_bisim (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hclean : ProgramCleanAt prog s.pc.toNat) :
    let co := rtlCoreStep coreIdx (mkCoreIn prog cfg s e)
    let st := evalCycle prog cfg (absState s) (absEnv cfg e)
    (co.exec == 1#1) = st.exec ∧
    (co.commit == 1#1) = st.complete ∧
    absState (stepRtlChip coreIdx prog cfg s e) = st.nextState ∧
    RtlStateInv prog (stepRtlChip coreIdx prog cfg s e) := by
  by_cases hex : (evalCycle prog cfg (absState s) (absEnv cfg e)).exec = false
  · rcases rtl_noexec_step_eq coreIdx prog cfg s e hidx hcfg hinv he hex with ⟨ha, hb, hc, hd⟩
    have hcomF : (evalCycle prog cfg (absState s) (absEnv cfg e)).complete = false := by
      unfold evalCycle at hex ⊢
      dsimp only [absEnv] at hex ⊢
      rw [he.rstN, he.enable, he.restart] at hex ⊢
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hex ⊢
      rw [hex]; rfl
    exact ⟨by rw [hex]; exact ha, by rw [hcomF]; exact hb, hc, hd⟩
  · have hexT : (evalCycle prog cfg (absState s) (absEnv cfg e)).exec = true := by
      cases h : (evalCycle prog cfg (absState s) (absEnv cfg e)).exec <;> simp_all
    have hw_lt : prog.fetch s.pc.toNat < 2 ^ 32 := fetch_lt_2_32 prog hcfg.words32 s.pc.toNat
    have hbv_clean : bvIsPhaseCleanWord (mkCoreIn prog cfg s e).instr = true := by
      simp only [mkCoreIn, hinv.fetchSynced]
      apply bvIsPhaseClean_of_decode
      · simpa [Nat.mod_eq_of_lt hw_lt] using hclean.1
      · simpa [Nat.mod_eq_of_lt hw_lt] using hclean.2
    have href := rtlCoreStep_refines_bv coreIdx (mkCoreIn prog cfg s e)
      (mkCoreIn_precond prog cfg s e hcfg hinv he) hbv_clean
    dsimp only [projRtlOut] at href
    have hex_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).exec =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).exec :=
      congrArg BvCoreOut.exec href
    have hcom_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).commit =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).commit :=
      congrArg BvCoreOut.commit href
    have hnpc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_pc =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_pc :=
      congrArg BvCoreOut.next_pc href
    have hnr0_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r0 =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r0 :=
      congrArg BvCoreOut.next_r0 href
    have hnr1_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r1 =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r1 :=
      congrArg BvCoreOut.next_r1 href
    have hnr2_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r2 =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r2 :=
      congrArg BvCoreOut.next_r2 href
    have hnr3_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_r3 =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_r3 :=
      congrArg BvCoreOut.next_r3 href
    have hnosr_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_osr =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_osr :=
      congrArg BvCoreOut.next_osr href
    have hnosrc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_osr_cnt =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_osr_cnt :=
      congrArg BvCoreOut.next_osr_cnt href
    have hncnt_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_cnt =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_cnt :=
      congrArg BvCoreOut.next_cnt href
    have hnfacc_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_facc =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_facc :=
      congrArg BvCoreOut.next_facc href
    have hndcnt_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_dcnt =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_dcnt :=
      congrArg BvCoreOut.next_dcnt href
    have hnhal_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_halted =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_halted :=
      congrArg BvCoreOut.next_halted href
    have hnfl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_fault =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_fault :=
      congrArg BvCoreOut.next_fault href
    have hnstl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_stalled =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_stalled :=
      congrArg BvCoreOut.next_stalled href
    have hntbl_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).next_tbl_pend =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).next_tbl_pend :=
      congrArg BvCoreOut.next_tbl_pend href
    have hpop_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).fifo_core_pop =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).fifo_core_pop :=
      congrArg BvCoreOut.fifo_core_pop href
    have hoen_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).wr_out_en :=
      congrArg BvCoreOut.wr_out_en href
    have hoval_f : ((rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_val &&&
        (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en) =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).wr_out_val_masked :=
      congrArg BvCoreOut.wr_out_val_masked href
    have hfa_f : (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).fetch_addr =
        (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg s e)).fetch_addr :=
      congrArg BvCoreOut.fetch_addr href
    have hfl : s.cnt.toNat = 0 ∧ s.halted = 0#1 ∧ s.fault = 0#1 ∧ s.dcnt.toNat = 0 ∧
        s.pc.toNat / 256 = prog.coreIdx := by
      unfold evalCycle absState absEnv at hexT
      simp only [he.rstN, he.enable, he.restart, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
        Bool.true_and, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hexT
      rcases hexT with ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩
      have h0 : ∀ b : BitVec 1, (b == 1#1) = false → b = 0#1 := fun b hb => by
        match b with | 0#1 => rfl | 1#1 => contradiction
      exact ⟨h1, h0 _ h2, h0 _ h3, h4, h5⟩
    have hcnt0 : s.cnt = 0#16 := BitVec.eq_of_toNat_eq (by simpa using hfl.1)
    have hdcnt0 : s.dcnt = 0#8 := BitVec.eq_of_toNat_eq (by simpa using hfl.2.2.2.1)
    have hbk : s.pc.extractLsb' 8 2 = BitVec.ofNat 2 coreIdx.val := by
      apply BitVec.eq_of_toNat_eq
      rw [bv_ext_toNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show coreIdx.val < 4 by omega)]
      have := s.pc.isLt; omega
    have hf := bv_exec_fields_eq coreIdx prog cfg s e hcfg hinv he
      hcnt0 hfl.2.1 hfl.2.2.1 hdcnt0 hbk hclean
    rcases hf with ⟨hexB, hcomB, hpcB, hr0B, hr1B, hr2B, hr3B, hosrB, hosrcB, hosrcLe,
      hpopB, hdcntB, hhalB, hfltB, hstlB, hoenB, hovalB⟩
    have hdiv := bv_div_eq cfg s hcfg.divIntLt hcfg.divFracLt
    dsimp only at hdiv
    have hpo := bvChipPin_eq_ownerWord coreIdx prog cfg s e
      (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)) hidx hcfg he
      (combineWrites (if (evalInstr cfg (absState s) (decodeWord (prog.fetch s.pc.toNat))).complete
        then (evalInstr cfg (absState s) (decodeWord (prog.fetch s.pc.toNat))).mainWrites else ⟨0, 0, 0, 0⟩)
        (sideEffect (coreSideConfig cfg (instrSd (decodeWord (prog.fetch s.pc.toNat)))) true
          (evalInstr cfg (absState s) (decodeWord (prog.fetch s.pc.toNat))).complete))
      (fun p hp => by rw [hoen_f]; exact hoenB p hp)
      (fun p hp hen => by
        have hvm : ownerWordBit (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_val.toNat p =
            ownerWordBit ((rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_val &&&
              (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en).toNat p := by
          rw [ownerWordBit_of_bv _ p hp, ownerWordBit_of_bv _ p hp]
          rw [ownerWordBit_of_bv _ p hp] at hen
          generalize (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_val = v
          generalize (rtlCoreStep coreIdx (mkCoreIn prog cfg s e)).wr_out_en = m at hen ⊢
          generalize BitVec.ofNat 5 p = pb at hen ⊢
          bv_decide
        rw [hvm, hoval_f]
        apply hovalB p hp
        rwa [← hoen_f])
    have hev_unfold : (evalCycle prog cfg (absState s) (absEnv cfg e)).exec = true := hexT
    have hexCond : (e.enable && (absState s).divider.cnt == 0 && !(absState s).halted &&
        !(absState s).fault && (absState s).dcnt == 0 && (absState s).pc / 256 == prog.coreIdx) = true := by
      simp [absState, he.enable, hfl.1, hfl.2.1, hfl.2.2.1, hfl.2.2.2.1, hfl.2.2.2.2]
    have hflCond : (e.enable && (absState s).divider.cnt == 0 && !(absState s).halted &&
        !(absState s).fault && (absState s).dcnt == 0 && !((absState s).pc / 256 == prog.coreIdx)) = false := by
      simp [absState, he.enable, hfl.1, hfl.2.1, hfl.2.2.1, hfl.2.2.2.1, hfl.2.2.2.2]
    refine ⟨?_, ?_, ?_, ?_⟩
    · rw [hev_unfold, hex_f]; exact hexB
    · unfold evalCycle
      simp only [absEnv, he.rstN, he.restart, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
        hexCond, Bool.true_and]
      rw [hcom_f]; exact hcomB
    · unfold stepRtlChip evalCycle
      dsimp only [absEnv]
      simp only [he.rstN, he.restart, he.hostPoutWrite, Bool.not_true, Bool.false_eq_true,
        ↓reduceIte, hexCond, hflCond, Bool.true_and, Option.isSome_none,
        hnpc_f, hnr0_f, hnr1_f, hnr2_f, hnr3_f, hnosr_f, hnosrc_f, hncnt_f, hnfacc_f,
        hndcnt_f, hnhal_f, hnfl_f, hnstl_f, hpop_f]
      simp only [absState, CoreState.mk.injEq] at hpcB hr0B hr1B hr2B hr3B hosrB hosrcB hdcntB hhalB hfltB hstlB ⊢
      have hff := bv_fifo_map s.txFifo cfg.fifoDepth e.hostPush
        (evalInstr cfg (absState s) (decodeWord (prog.fetch s.pc.toNat))).txPop
      rw [hpopB]
      refine ⟨hpcB, hr0B, hr1B, hr2B, hr3B, hosrB, hosrcB, hff, ?_, ?_,
        by rw [hhalB]; simp [hfl.2.1], by rw [hfltB]; simp [hfl.2.2.1], hstlB, hpo⟩
      · simpa [bvCoreStep, mkCoreIn, he.enable, hcnt0] using hdiv
      · rw [hdcntB]
        simp only [he.enable, hfl.1, hfl.2.1, hfl.2.2.1, hfl.2.2.2.1, beq_self_eq_true,
          show (0#1 == 1#1) = false by decide, show (0 != 0) = false by decide,
          Bool.not_false, Bool.true_and, Bool.false_eq_true, ↓reduceIte]
    · refine ⟨?_, ?_, ?_⟩
      · dsimp only [stepRtlChip]; rw [hnosrc_f]; exact hosrcLe
      · dsimp only [stepRtlChip]; rw [hntbl_f]; rfl
      · dsimp only [stepRtlChip]; rw [hfa_f, hnpc_f]; rfl

theorem rtl_runCycles_bisim (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlTraceState) (env : Nat → RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : ValidRtlCfg prog cfg) (hinv0 : RtlStateInv prog s0)
    (henv : RtlEnvContract cfg env)
    (n : Nat)
    (hclean : ∀ k < n,
      (evalCycle prog cfg (runCycles prog cfg (absState s0) (fun t => absEnv cfg (env t)) k)
        (absEnv cfg (env k))).exec = true →
      ProgramCleanAt prog (runCycles prog cfg (absState s0) (fun t => absEnv cfg (env t)) k).pc) :
    absState (runRtlChipCycles coreIdx prog cfg s0 env n) =
      runCycles prog cfg (absState s0) (fun t => absEnv cfg (env t)) n ∧
    RtlStateInv prog (runRtlChipCycles coreIdx prog cfg s0 env n) := by
  induction n with
  | zero => exact ⟨rfl, hinv0⟩
  | succ k ih =>
    rcases ih (fun j hj => hclean j (Nat.lt_succ_of_lt hj)) with ⟨habs, hinvk⟩
    simp only [runRtlChipCycles, runCycles]
    by_cases hex : (evalCycle prog cfg
        (runCycles prog cfg (absState s0) (fun t => absEnv cfg (env t)) k)
        (absEnv cfg (env k))).exec = true
    · have hc := hclean k (Nat.lt_succ_self k) hex
      rw [← habs] at hc
      have hstep := rtl_step_bisim coreIdx prog cfg _ (env k) hidx hcfg hinvk (henv k) hc
      exact ⟨by rw [hstep.2.2.1, habs]; rfl, hstep.2.2.2⟩
    · have hexF : (evalCycle prog cfg (absState (runRtlChipCycles coreIdx prog cfg s0 env k))
          (absEnv cfg (env k))).exec = false := by
        rw [habs]; exact Bool.eq_false_iff.mpr hex
      have hstep := rtl_noexec_step_eq coreIdx prog cfg _ (env k) hidx hcfg hinvk (henv k) hexF
      exact ⟨by rw [hstep.2.2.1, habs], hstep.2.2.2⟩

/-! ## End-to-End Silicon Certificate Soundness Theorems -/

private theorem checkPulseReplyCert_totalTicks (cert : PulseReplyCert)
    (hcert : checkPulseReplyCert cert = .ok ()) :
    segmentsTicks cert.segments = cert.claimedTotalTicks := by
  have hgp : ∀ {b : Bool} {err : PulseCertError} {k : Except PulseCertError Unit},
      guardPulse b err k = .ok () → b = true ∧ k = .ok () := by
    intro b err k h; cases b <;> simp [guardPulse] at h ⊢; exact h
  unfold checkPulseReplyCert at hcert
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  cases hseg : checkPulseSegments cert.prog cert.replyPin 0 cert.startPc cert.segments with
  | error e => simp [hseg] at hcert
  | ok fpc =>
    simp only [hseg] at hcert
    rcases hgp hcert with ⟨_, hcert⟩
    rcases hgp hcert with ⟨_, hcert⟩
    rcases hgp hcert with ⟨_, hcert⟩
    rcases hgp hcert with ⟨htot, _⟩
    exact (beq_iff_eq.mp htot).symm

/-- **End-to-End Silicon RTL `cert_sound`** (`uart_tx.pasm` & all `checkCert` certificates,
shipping cores `0, 1, 2`, arbitrary `fifoDepth` including shipping `8`). -/
theorem rtl_cert_sound (cert : DeadlineCert) (coreIdx : Fin 3)
    (hcert : checkCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hcfg : ValidRtlCfg cert.prog cert.cfg)
    (hwordsClean : ∀ pc, ProgramCleanAt cert.prog pc)
    (s0 : RtlTraceState) (hinv0 : RtlStateInv cert.prog s0)
    (env : Nat → RtlCycleEnv) (henv : RtlEnvContract cert.cfg env)
    (t f0 : Nat)
    (hstart : rtlEventOccurs coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t) (env t) cert.startEv = true)
    (hcnt : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).cnt = 0#16)
    (hfacc : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).facc.toNat = f0) :
    ∃ d : Nat,
      cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
      rtlEventOccurs coreIdx cert.prog cert.cfg
        (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)) (env (t + d)) cert.endEv = true ∧
      (∀ t', 0 < t' → t' < d →
        rtlEventOccurs coreIdx cert.prog cert.cfg
          (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + t')) (env (t + t')) cert.endEv = false) := by
  have hall := fun n => rtl_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hcfg hinv0 henv n
    (fun _ _ _ => hwordsClean _)
  have hev : ∀ n ev,
      rtlEventOccurs coreIdx cert.prog cert.cfg
        (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env n) (env n) ev =
      eventOccurs cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState s0) (fun k => absEnv cert.cfg (env k)) n)
        (absEnv cert.cfg (env n)) ev := by
    intro n ev
    have ⟨habs, hinv⟩ := hall n
    have hb := rtl_step_bisim coreIdx cert.prog cert.cfg _ (env n) hidx hcfg hinv (henv n) (hwordsClean _)
    unfold rtlEventOccurs eventOccurs; rw [← habs]
    cases ev.kind <;> simp [absState, hb.1, hb.2.1]
  have hregs' :
      (runCycles cert.prog cert.cfg (absState s0) (fun k => absEnv cert.cfg (env k)) t).r0 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) (fun k => absEnv cert.cfg (env k)) t).r1 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) (fun k => absEnv cert.cfg (env k)) t).r2 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) (fun k => absEnv cert.cfg (env k)) t).r3 < 65536 := by
    rw [← (hall t).1]; exact ⟨BitVec.isLt _, BitVec.isLt _, BitVec.isLt _, BitVec.isLt _⟩
  obtain ⟨d, hmin, hmax, hend, hfirst⟩ :=
    cert_sound cert hcert (absState s0) (fun k => absEnv cert.cfg (env k))
      (fun k => absEnv_satisfies_contract cert.cfg (env k) (henv k))
      t f0 (by rwa [← hev t cert.startEv])
      (by rw [← (hall t).1]; simp [absState, hcnt, hfacc])
      (by rw [← hfacc]; exact BitVec.isLt _) hregs'
  exact ⟨d, hmin, hmax, by rwa [hev (t + d) cert.endEv],
    fun t' h1 h2 => by rw [hev (t + t') cert.endEv]; exact hfirst t' h1 h2⟩

/-- **End-to-End Silicon RTL `phase_cert_sound`** (`dshot600`, `i2s_tx`, `ws2812`,
`spi_master`, `spi_master_fast`, and `pulse_teach` `PHASE_CERT`s — including terminal
`OP_IN pins, n` `.attempt` endpoints, shipping cores `0, 1, 2`, arbitrary `fifoDepth`). -/
theorem rtl_phase_cert_sound (cert : DeadlineCert) (coreIdx : Fin 3)
    (hcert : checkPhaseCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hcfg : ValidRtlCfg cert.prog cert.cfg)
    (s0 : RtlTraceState) (hinv0 : RtlStateInv cert.prog s0)
    (env : Nat → RtlCycleEnv) (henv : RtlEnvContract cert.cfg env)
    (t f0 : Nat)
    (hcleanBefore : ∀ k < t,
      (evalCycle cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k)
        (absEnv cert.cfg (env k))).exec = true →
      ProgramCleanAt cert.prog
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k).pc)
    (hcleanStart : cert.startEv.kind = .complete →
      ProgramCleanAt cert.prog (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).pc.toNat)
    (hcleanPhase : ∀ k, t ≤ k →
      (∀ t', 0 < t' → t' ≤ k - t →
        eventOccurs cert.prog cert.cfg
          (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) (t + t'))
          (absEnv cert.cfg (env (t + t'))) cert.endEv = false) →
      (evalCycle cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k)
        (absEnv cert.cfg (env k))).exec = true →
      ProgramCleanAt cert.prog
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k).pc)
    (hcleanEnd : cert.endEv.kind = .complete → ProgramCleanAt cert.prog cert.endEv.pc)
    (hstart : rtlEventOccurs coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t) (env t) cert.startEv = true)
    (hcnt : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).cnt = 0#16)
    (hfacc : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).facc.toNat = f0) :
    ∃ d : Nat,
      cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
      rtlEventOccurs coreIdx cert.prog cert.cfg
        (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)) (env (t + d)) cert.endEv = true ∧
      (∀ t', 0 < t' → t' < d →
        rtlEventOccurs coreIdx cert.prog cert.cfg
          (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + t')) (env (t + t')) cert.endEv = false) := by
  let aenv := fun j => absEnv cert.cfg (env j)
  have ht := rtl_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hcfg hinv0 henv t hcleanBefore
  have hstart' : eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg (absState s0) aenv t)
      (aenv t) cert.startEv = true := by
    unfold rtlEventOccurs at hstart; unfold eventOccurs; rw [← ht.1]
    cases hk : cert.startEv.kind with
    | attempt =>
      rw [hk] at hstart
      have hex := rtl_exec_eq_evalCycle_exec coreIdx cert.prog cert.cfg _ (env t) hidx hcfg ht.2 (henv t)
      simpa [absState, aenv, hex] using hstart
    | complete =>
      rw [hk] at hstart
      have hb := rtl_step_bisim coreIdx cert.prog cert.cfg _ (env t) hidx hcfg ht.2 (henv t) (hcleanStart hk)
      simpa [absState, aenv, hb.2.1] using hstart
  have hregs' :
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r0 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r1 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r2 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r3 < 65536 := by
    rw [← ht.1]; exact ⟨BitVec.isLt _, BitVec.isLt _, BitVec.isLt _, BitVec.isLt _⟩
  obtain ⟨d, hmin, hmax, hend, hfirst⟩ :=
    phase_cert_sound cert hcert (absState s0) aenv
      (fun k => absEnv_satisfies_contract cert.cfg (env k) (henv k))
      t f0 hstart' (by rw [← ht.1]; simp [absState, hcnt, hfacc])
      (by rw [← hfacc]; exact BitVec.isLt _) hregs'
  have hble : ∀ n ≤ t + d,
      absState (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env n) =
        runCycles cert.prog cert.cfg (absState s0) aenv n ∧
      RtlStateInv cert.prog (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env n) := fun n hn =>
    rtl_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hcfg hinv0 henv n (fun k hk hexk =>
      if hlt : k < t then hcleanBefore k hlt hexk
      else hcleanPhase k (by omega) (fun t' h1 h2 => hfirst t' h1 (by omega)) hexk)
  refine ⟨d, hmin, hmax, ?_, ?_⟩
  · have ⟨habs, hinv⟩ := hble (t + d) (Nat.le_refl _)
    unfold rtlEventOccurs; unfold eventOccurs at hend; rw [← habs] at hend
    cases hk : cert.endEv.kind with
    | attempt =>
      rw [hk] at hend
      have hex := rtl_exec_eq_evalCycle_exec coreIdx cert.prog cert.cfg _ (env (t + d)) hidx hcfg hinv (henv (t + d))
      simpa [absState, aenv, hex] using hend
    | complete =>
      rw [hk] at hend
      have hpc : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)).pc.toNat = cert.endEv.pc := by
        simp only [Bool.and_eq_true, beq_iff_eq, absState] at hend; exact hend.1
      have hc := hcleanEnd hk; rw [← hpc] at hc
      have hb := rtl_step_bisim coreIdx cert.prog cert.cfg _ (env (t + d)) hidx hcfg hinv (henv (t + d)) hc
      simpa [absState, aenv, hb.2.1] using hend
  · intro t' h1 h2
    have ⟨habs, hinv⟩ := hble (t + t') (by omega)
    have hf := hfirst t' h1 h2
    unfold rtlEventOccurs; unfold eventOccurs at hf; rw [← habs] at hf
    cases hk : cert.endEv.kind with
    | attempt =>
      rw [hk] at hf
      have hex := rtl_exec_eq_evalCycle_exec coreIdx cert.prog cert.cfg _ (env (t + t')) hidx hcfg hinv (henv (t + t'))
      simpa [absState, aenv, hex] using hf
    | complete =>
      rw [hk] at hf
      by_cases hpc : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + t')).pc.toNat = cert.endEv.pc
      · have hc := hcleanEnd hk; rw [← hpc] at hc
        have hb := rtl_step_bisim coreIdx cert.prog cert.cfg _ (env (t + t')) hidx hcfg hinv (henv (t + t')) hc
        simpa [absState, aenv, hb.2.1] using hf
      · simp [beq_eq_false_iff_ne.mpr hpc]

/-- **End-to-End Silicon RTL `pulse_reply_cert_sound`** (arbitrary 64-bit `pulse_teach` seeds!):
lifts full glitch-free segment waveform proofs directly onto the **physical output pad**
(`uio_out[7:0]` / `uo_out[6:0]`) computed by `rtlCoreStep` + `rtlChipPinStep`. -/
theorem rtl_pulse_reply_cert_sound (cert : PulseReplyCert) (coreIdx : Fin 3)
    (hcert : checkPulseReplyCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hcfg : ValidRtlCfg cert.prog cert.cfg)
    (s0 : RtlTraceState) (hinv0 : RtlStateInv cert.prog s0)
    (env : Nat → RtlCycleEnv) (henv : RtlEnvContract cert.cfg env)
    (t f0 : Nat)
    (hclean : ∀ k ≤ t + tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks,
      (evalCycle cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k)
        (absEnv cert.cfg (env k))).exec = true →
      ProgramCleanAt cert.prog
        (runCycles cert.prog cert.cfg (absState s0) (fun j => absEnv cert.cfg (env j)) k).pc)
    (hstart : rtlEventOccurs coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t) (env t)
      ⟨cert.startPc, .attempt⟩ = true)
    (hcnt : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).cnt = 0#16)
    (hfacc : (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env t).facc.toNat = f0) :
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
    cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
    (∀ (k : Nat) (hk : k < cert.segments.length),
      let cStart := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentStartTicks cert.segments k)
      let cEnd := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentEndTicks cert.segments k)
      tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ≤ cEnd - cStart ∧
      cEnd - cStart ≤ tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ∧
      ∀ c, cStart < c → c ≤ cEnd →
        rtlObservedPad coreIdx cert.prog cert.cfg
          (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + c)) (env (t + c)) =
          cert.segments[k].level) ∧
    rtlEventOccurs coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)) (env (t + d))
      ⟨cert.endPc, .complete⟩ = true ∧
    rtlObservedPad coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env (t + d + 1)) (env (t + d + 1)) = false := by
  let aenv := fun j => absEnv cert.cfg (env j)
  let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
  have hbisim : ∀ n ≤ t + d + 1,
      absState (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env n) =
        runCycles cert.prog cert.cfg (absState s0) aenv n ∧
      RtlStateInv cert.prog (runRtlChipCycles coreIdx cert.prog cert.cfg s0 env n) := fun n hn =>
    rtl_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hcfg hinv0 henv n
      (fun k hk => hclean k (by omega))
  have ht := hbisim t (by omega)
  have hstart' : eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg (absState s0) aenv t)
      (aenv t) ⟨cert.startPc, .attempt⟩ = true := by
    unfold rtlEventOccurs at hstart; unfold eventOccurs; rw [← ht.1]
    have hex := rtl_exec_eq_evalCycle_exec coreIdx cert.prog cert.cfg _ (env t) hidx hcfg ht.2 (henv t)
    simpa [absState, aenv, hex] using hstart
  have hregs' :
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r0 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r1 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r2 < 65536 ∧
      (runCycles cert.prog cert.cfg (absState s0) aenv t).r3 < 65536 := by
    rw [← ht.1]; exact ⟨BitVec.isLt _, BitVec.isLt _, BitVec.isLt _, BitVec.isLt _⟩
  rcases pulse_reply_cert_sound cert hcert (absState s0) aenv
      (fun k => absEnv_satisfies_contract cert.cfg (env k) (henv k))
      t f0 hstart' (by rw [← ht.1]; simp [absState, hcnt, hfacc])
      (by rw [← hfacc]; exact BitVec.isLt _) hregs' with ⟨hmin, hmax, hsegs, hend, hlow⟩
  have htot := checkPulseReplyCert_totalTicks cert hcert
  refine ⟨hmin, hmax, ?_, ?_, ?_⟩
  · intro k hk
    rcases hsegs k hk with ⟨hsmin, hsmax, hpin⟩
    refine ⟨hsmin, hsmax, fun c hc1 hc2 => ?_⟩
    have hc_le : c ≤ d := Nat.le_trans hc2
      (tickClock_mono _ _ _ _ _ (htot ▸ segmentEndTicks_le_total cert.segments k))
    have hbc := hbisim (t + c) (by omega)
    have hpcPos : 0 < t + c := by omega
    rw [rtlObservedPad_eq_observedTxPin coreIdx cert.prog cert.cfg _ (env (t + c)) hcfg.txPinLt
        (runRtlChipCycles_pos_padBitSynced coreIdx cert.prog cert.cfg s0 env hcfg.txPinLt henv (t + c) hpcPos)
        (henv (t + c)),
      hbc.1]
    exact hpin c hc1 hc2
  · have hbd := hbisim (t + d) (by omega)
    have hexD : (evalCycle cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState s0) aenv (t + d)) (aenv (t + d))).exec = true := by
      unfold eventOccurs at hend
      have hcom := (Bool.and_eq_true _ _ |>.mp hend).2
      have heD := henv (t + tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks)
      unfold evalCycle at hcom ⊢
      dsimp only [aenv, absEnv, d] at hcom ⊢
      rw [heD.rstN, heD.enable, heD.restart] at hcom ⊢
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hcom ⊢
      exact (Bool.and_eq_true _ _ |>.mp hcom).1
    have hcD := hclean (t + d) (Nat.le_refl _) hexD
    rw [← hbd.1] at hcD
    have hb := rtl_step_bisim coreIdx cert.prog cert.cfg _ (env (t + d)) hidx hcfg hbd.2 (henv (t + d)) hcD
    unfold rtlEventOccurs; unfold eventOccurs at hend
    rw [← hbd.1] at hend
    dsimp only [absState, aenv] at hend ⊢
    rw [hb.2.1]
    exact hend
  · have hbd1 := hbisim (t + d + 1) (Nat.le_refl _)
    rw [rtlObservedPad_eq_observedTxPin coreIdx cert.prog cert.cfg _ (env (t + d + 1)) hcfg.txPinLt
        (runRtlChipCycles_pos_padBitSynced coreIdx cert.prog cert.cfg s0 env hcfg.txPinLt henv (t + d + 1) (by omega))
        (henv (t + d + 1)),
      hbd1.1]
    exact hlow

end Wirelingo.RtlBridge
