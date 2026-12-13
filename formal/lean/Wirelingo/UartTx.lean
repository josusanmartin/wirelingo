import Wirelingo.DeadlineCert

/-!
# Formal Timing & Waveform Verification of `firmware/uart_tx.pasm`

Instantiates the Lean-verified deadline certificate checker (`DeadlineCert`) on
the **exact assembled 32-bit instruction words** of `firmware/uart_tx.pasm`:

```
  0: 0x2e3a0000   pull block          side 1 [7]   ; @point stop
  1: 0x44380007   ldi r0, 7           side 0 [7]   ; @point start
  2: 0x18020001   out pins, 1                      ; @point bit
  3: 0x00318002   jmp r0--, bitloop          [6]
```

(relocated by `coreIdx * 256` for any core `coreIdx < 4`).

Proved properties (0 `sorry`, audited against standard Lean axioms only):
1. **Parametric certificate acceptance (`uart_tx_cert_accepted`)** &
   **finite deadline with progress (`uart_tx_frame_deadline`)** across all
   legal integer/fractional dividers (`1 ≤ divInt < 65536`, `divFrac < 256`)
   and all legal divider phases (`f0 < 256`).
2. **Non-vacuity / reachability witnesses (`uart_tx_start_reachable_direct`,
   `uart_tx_start_reachable_after_idle_stall`)** from cold reset under an
   explicitly constructed environment satisfying `EnvContract`, including
   stalled `pull block` driving TX high via side-set before a host push.
3. **Full 10-window 8N1 TX waveform (`uart_tx_waveform_all_256_bytes`)** across
   all 256 byte values (`0x00..0xFF`), all legal dividers, and all legal phases,
   proving the exact TX pin level on **every single project clock** of every
   8-tick bit window (start bit `0`, LSB-first `b0..b7`, stop bit `1` under
   arbitrary next-FIFO supply), with explicit corollaries for consecutive
   identical bits (`0x00`, `0xFF`, `0x0F`).
4. **Finite completion / idle-ready & back-to-back progress**
   (`uart_tx_back_to_back_next_start`, `uart_tx_empty_reaches_idle_ready`).
5. **Exact tightness witnesses** for nominal 115200 baud @ 48 MHz
   (`CLKDIV = 52 + 21/256`): `[416, 417]` clk/bit, `[3749, 3750]` clk/frame,
   `[4166, 4167]` clk/byte+stop.
-/

namespace Wirelingo

/-! ## Exact Assembled Program Image, Config & Certificate -/

/-- Exact unrelocated 32-bit words emitted by `tools/pe/asm.py` on `firmware/uart_tx.pasm`. -/
def uartTxWordsRaw : List Nat :=
  [0x2e3a0000, 0x44380007, 0x18020001, 0x00318002]

/-- Exact assembled `uart_tx.pasm` words relocated to core `coreIdx`'s bank (`coreIdx * 256`). -/
def uartTxWords (coreIdx : Nat) : List Nat :=
  [0x2e3a0000, 0x44380007, 0x18020001, 0x00318002 + coreIdx * 256]

def uartTxProgram (coreIdx : Nat) : ProgramImage :=
  { words := uartTxWords coreIdx
    coreIdx := coreIdx
    entry := coreIdx * 256
    wrapBottom := coreIdx * 256
    wrapTop := coreIdx * 256 + 3 }

/-- 32-bit `PIN_OWNER_LO`/`PIN_OWNER_HI` register assigning all 16 pins in the
half-word to `coreIdx % 4`. -/
def uniformOwnerWord (coreIdx : Nat) : Nat :=
  (List.range 16).foldl (fun acc i => acc + (coreIdx % 4) * 2 ^ (2 * i)) 0

theorem ownerAt_uniformOwnerWord (coreIdx pin : Nat) (hc : coreIdx < 4) (hp : pin < 32) :
    ownerAt (uniformOwnerWord coreIdx) (uniformOwnerWord coreIdx) pin = coreIdx := by
  have hdec : ∀ (c : Fin 4) (p : Fin 32),
      ownerAt (uniformOwnerWord c.val) (uniformOwnerWord c.val) p.val = c.val := by
    decide
  exact hdec ⟨coreIdx, hc⟩ ⟨pin, hp⟩

def uartTxConfig (coreIdx txPin divInt divFrac : Nat) : CoreConfig :=
  { divInt := divInt
    divFrac := divFrac
    outBase := txPin
    outCount := 1
    sideBase := txPin
    sideCount := 1
    sideOpt := true
    sidePindir := false
    outShr := true
    autopull := false
    pullThresh := 0
    fifoDepth := 4
    txPin := txPin
    ownerLo := uniformOwnerWord coreIdx
    ownerHi := uniformOwnerWord coreIdx }

def uartTxStartEv (coreIdx : Nat) : EventSpec :=
  ⟨coreIdx * 256 + 1, .attempt⟩

def uartTxStopEnterEv (coreIdx : Nat) : EventSpec :=
  ⟨coreIdx * 256, .attempt⟩

/-- Explicit decreasing-measure deadline certificate for `uart_tx.pasm` from
`start` (`ldi r0, 7 side 0 [7]`) to `stop.enter` (`pull block side 1 [7]`).
Ranking measure `μ`:
* `pc = base + 1` (`start`): `μ = 17`
* `pc = base + 2` (`out pins, 1`, `r0 ∈ [0, 7]`): `μ = 2 * r0 + 2`
* `pc = base + 3` (`jmp r0--, base + 2 [6]`, `r0 ∈ [0, 7]`): `μ = 2 * r0 + 1`
* `pc = base + 0` (`stop.enter`): `μ = 0` -/
def uartTxCert (coreIdx txPin divInt divFrac : Nat) : DeadlineCert :=
  let base := coreIdx * 256
  { prog := uartTxProgram coreIdx
    cfg := uartTxConfig coreIdx txPin divInt divFrac
    startEv := uartTxStartEv coreIdx
    endEv := uartTxStopEnterEv coreIdx
    startNodeIdx := 0
    claimedMinTicks := 72
    claimedMaxTicks := 72
    claimedMinClk := tickToClkMin divInt divFrac 72
    claimedMaxClk := tickToClkMax divInt divFrac 72
    nodes := [
      -- Node 0: pc = base + 1 (`ldi r0, 7 side 0 [7]`)
      ⟨base + 1, false, 0, true, 0, 0, 0, 17, 0, 72, 0, 72, 1, 1⟩,
      -- Node 1: pc = base + 2 (`out pins, 1`), r0 ∈ [0, 7]
      ⟨base + 2, false, 0, false, 0, 7, 2, 2, 8, 8, 8, 8, 2, 2⟩,
      -- Node 2: pc = base + 3 (`jmp r0--, base + 2 [6]`), r0 ∈ [0, 7]
      ⟨base + 3, false, 0, false, 0, 7, 2, 1, 8, 7, 8, 7, 1, 3⟩,
      -- Node 3: pc = base + 0 (`pull block side 1 [7]`, end)
      ⟨base, true, 0, true, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3⟩
    ] }

/-! ## Word-Decoding & Certificate Acceptance Theorems -/

theorem uart_tx_decode_words (coreIdx : Nat) (hc : coreIdx < 4) :
    let p := uartTxProgram coreIdx
    decodeWord (p.fetch (coreIdx * 256 + 0)) = .pull false true 199 ∧
    decodeWord (p.fetch (coreIdx * 256 + 1)) = .ldi 0 7 135 ∧
    decodeWord (p.fetch (coreIdx * 256 + 2)) = .outPins 1 0 ∧
    decodeWord (p.fetch (coreIdx * 256 + 3)) = .jmp (.regDec 0) (coreIdx * 256 + 2) 6 := by
  have hdec : ∀ c : Fin 4,
      let p := uartTxProgram c.val
      decodeWord (p.fetch (c.val * 256 + 0)) = .pull false true 199 ∧
      decodeWord (p.fetch (c.val * 256 + 1)) = .ldi 0 7 135 ∧
      decodeWord (p.fetch (c.val * 256 + 2)) = .outPins 1 0 ∧
      decodeWord (p.fetch (c.val * 256 + 3)) = .jmp (.regDec 0) (c.val * 256 + 2) 6 := by
    decide
  exact hdec ⟨coreIdx, hc⟩

theorem uart_tx_cert_accepted (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256) :
    checkCert (uartTxCert coreIdx txPin divInt divFrac) = .ok () := by
  have hown : ownerAt (uniformOwnerWord coreIdx) (uniformOwnerWord coreIdx) txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  have hd0 : decodeWord 0x2e3a0000 = .pull false true 199 := by decide
  have hd1 : decodeWord 0x44380007 = .ldi 0 7 135 := by decide
  have hd2 : decodeWord 0x18020001 = .outPins 1 0 := by decide
  have hd3 : decodeWord (0x00318002 + coreIdx * 256) = .jmp (.regDec 0) (coreIdx * 256 + 2) 6 := by
    have h : ∀ c : Fin 4, decodeWord (0x00318002 + c.val * 256) = .jmp (.regDec 0) (c.val * 256 + 2) 6 := by
      decide
    exact h ⟨coreIdx, hc⟩
  have hwords : checkWordsSupported (coreIdx * 256) (uartTxWords coreIdx) 0 = .ok () := by
    simp [checkWordsSupported, uartTxWords, guardCert, hd0, hd1, hd2, hd3, isSupportedInstr]
  have hdec := uart_tx_decode_words coreIdx hc
  have hf0 : decodeWord ((uartTxProgram coreIdx).fetch (coreIdx * 256)) = .pull false true 199 := by
    simpa using hdec.1
  have hf1 : decodeWord ((uartTxProgram coreIdx).fetch (coreIdx * 256 + 1)) = .ldi 0 7 135 := hdec.2.1
  have hf2 : decodeWord ((uartTxProgram coreIdx).fetch (coreIdx * 256 + 2)) = .outPins 1 0 := hdec.2.2.1
  have hf3 : decodeWord ((uartTxProgram coreIdx).fetch (coreIdx * 256 + 3)) = .jmp (.regDec 0) (coreIdx * 256 + 2) 6 := hdec.2.2.2
  have hnodes : checkNodesLoop (uartTxCert coreIdx txPin divInt divFrac) 0
      (uartTxCert coreIdx txPin divInt divFrac).nodes = .ok () := by
    have hpc1 : pcSeq (uartTxProgram coreIdx) (coreIdx * 256 + 1) = coreIdx * 256 + 2 := by
      unfold pcSeq uartTxProgram; dsimp only
      rw [if_neg (by simp)]; omega
    have hpc2 : pcSeq (uartTxProgram coreIdx) (coreIdx * 256 + 2) = coreIdx * 256 + 3 := by
      unfold pcSeq uartTxProgram; dsimp only
      rw [if_neg (by simp)]; omega
    have hpc3 : pcSeq (uartTxProgram coreIdx) (coreIdx * 256 + 3) = coreIdx * 256 := by
      unfold pcSeq uartTxProgram; simp
    have htgt : (coreIdx * 256 + 2) % 1024 = coreIdx * 256 + 2 := Nat.mod_eq_of_lt (by omega)
    have hlt1 : coreIdx * 256 + 1 < coreIdx * 256 + 4 := by omega
    have hlt2 : coreIdx * 256 + 2 < coreIdx * 256 + 4 := by omega
    have hlt3 : coreIdx * 256 + 3 < coreIdx * 256 + 4 := by omega
    have hlt0 : coreIdx * 256 < coreIdx * 256 + 4 := by omega
    have hlen : (uartTxProgram coreIdx).words.length = 4 := rfl
    have hbase : (uartTxProgram coreIdx).base = coreIdx * 256 := rfl
    simp only [uartTxCert, checkNodesLoop, checkNodeAt, seqCert, withNode, checkConstEdge,
      checkShiftEdge, uartTxStopEnterEv, hbase, hlen,
      List.getElem?_cons_zero, List.getElem?_cons_succ,
      hf0, hf1, hf2, hf3, isSupportedInstr, instrDelay, instrSd, coreSideConfig, uartTxConfig,
      sideDelay, sideDelayBits, sideCount, evalRank, evalRemMin, evalRemMax,
      affineLtOn, affineLeOn, hpc1, hpc2, hpc3, htgt, hlt0, hlt1, hlt2, hlt3,
      guardCert]
    simp [Nat.le_add_right]
  unfold checkCert
  have hcfg : checkConfig (uartTxCert coreIdx txPin divInt divFrac) = .ok () := by
    unfold checkConfig
    simp only [uartTxCert, uartTxProgram, uartTxConfig, ProgramImage.base, uartTxWords,
      List.isEmpty_cons, Bool.not_false, List.length_cons, List.length_nil, Nat.zero_add,
      guardCert, hown, beq_self_eq_true, Bool.and_true]
    have h1 : decide (coreIdx < 4) = true := decide_eq_true hc
    have h2 : decide (4 ≤ 256) = true := by decide
    have h3 : decide (coreIdx * 256 ≤ coreIdx * 256) = true := decide_eq_true (Nat.le_refl _)
    have h4 : decide (coreIdx * 256 < coreIdx * 256 + 4) = true := decide_eq_true (by omega)
    have h5 : decide (coreIdx * 256 ≤ coreIdx * 256 + 3) = true := decide_eq_true (by omega)
    have h6 : decide (coreIdx * 256 + 3 < coreIdx * 256 + 4) = true := decide_eq_true (by omega)
    have h7 : decide (1 ≤ divInt) = true := decide_eq_true hdi1
    have h8 : decide (divInt < 65536) = true := decide_eq_true hdi2
    have h9 : decide (divFrac < 256) = true := decide_eq_true hdf
    have h10 : decide (txPin < 32) = true := decide_eq_true hp
    have h11 : decide (1 ≤ 32) = true := by decide
    have h12 : decide (1 ≤ 4) = true := by decide
    simp only [h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, Bool.and_true, ↓reduceIte]
    exact hwords
  rw [hcfg, seqCert, hnodes, seqCert]
  simp [uartTxCert, uartTxConfig, uartTxStartEv, guardCert]

/-- Finite deadline theorem with progress for `firmware/uart_tx.pasm`, derived
directly from the general Lean-verified certificate checker `cert_sound`. -/
theorem uart_tx_frame_deadline (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (t f0 : Nat)
    (hstart : eventOccurs (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
      (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t)
      (env t) (uartTxStartEv coreIdx) = true)
    (hdiv : (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t).divider = ⟨0, f0⟩)
    (hf0 : f0 < 256)
    (hregs : (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t).r0 < 65536 ∧
             (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t).r1 < 65536 ∧
             (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t).r2 < 65536 ∧
             (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env t).r3 < 65536) :
    ∃ d : Nat,
      tickToClkMin divInt divFrac 72 ≤ d ∧ d ≤ tickToClkMax divInt divFrac 72 ∧
      eventOccurs (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
        (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env (t + d))
        (env (t + d)) (uartTxStopEnterEv coreIdx) = true ∧
      (∀ t', 0 < t' → t' < d →
        eventOccurs (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
          (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s0 env (t + t'))
          (env (t + t')) (uartTxStopEnterEv coreIdx) = false) :=
  cert_sound (uartTxCert coreIdx txPin divInt divFrac)
    (uart_tx_cert_accepted coreIdx txPin divInt divFrac hc hp hdi1 hdi2 hdf)
    s0 env henv t f0 hstart hdiv hf0 hregs

/-! ## Single-Instruction Pin & State Transition Lemmas for `uart_tx.pasm` -/

private theorem uart_tx_pin_update_side (coreIdx txPin divInt divFrac sd : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32) (s : CoreState) (env : CycleEnv)
    (hside : 128 ≤ sd % 256) :
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let ownW := combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg sd) true true)
    let allW : Fin 4 → SideWrites := fun j => if j == ownerSlot coreIdx then ownW else env.otherPinWrites j
    ownerWordBit (ownerWord s.pinOut cfg.ownerLo cfg.ownerHi allW) txPin =
      ((sd % 256 / 64) % 2 == 1) := by
  intro cfg ownW allW
  have hown : ownerAt cfg.ownerLo cfg.ownerHi txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  rw [ownerWordBit_ownerWord _ _ _ _ txPin hp, hown]
  have hoff : sideOffset (coreSideConfig cfg sd) txPin = 0 := by
    unfold sideOffset coreSideConfig cfg uartTxConfig
    dsimp only
    rw [Nat.mod_eq_of_lt hp]
    omega
  have hsc : sideCount (coreSideConfig cfg sd) = 1 := by
    simp [sideCount, coreSideConfig, cfg, uartTxConfig]
  have hdb : sideDelayBits (coreSideConfig cfg sd) = 6 := by
    simp [sideDelayBits, sideCount, coreSideConfig, cfg, uartTxConfig]
  have hse : sideEnabled (coreSideConfig cfg sd) = true := by
    simp [sideEnabled, coreSideConfig, cfg, uartTxConfig, hside]
  have hseEff : sideEffect (coreSideConfig cfg sd) true true =
      ⟨sideWord (coreSideConfig cfg sd) false, sideWord (coreSideConfig cfg sd) true, 0, 0⟩ := by
    unfold sideEffect
    rw [hsc, hse]
    simp [coreSideConfig, cfg, uartTxConfig]
  have hsideEn : ownerWordBit (sideEffect (coreSideConfig cfg sd) true true).outEn txPin = true := by
    rw [hseEff]
    simp [ownerWordBit_sideWord _ false txPin hp, hoff, hsc]
  have henBit : ownerWordBit (allW (ownerSlot coreIdx)).outEn txPin = true := by
    simp only [allW, beq_self_eq_true, ↓reduceIte, ownW, combineWrites]
    rw [ownerWordBit_maskWord _ txPin hp, hsideEn, Bool.or_true]
  rw [owner_selected_update _ _ _ _ henBit]
  simp only [allW, beq_self_eq_true, ↓reduceIte, ownW, combineWrites]
  rw [ownerWordBit_maskWord _ txPin hp, hsideEn, if_pos rfl, hseEff]
  simp only [ownerWordBit_sideWord _ true txPin hp, hoff, hsc, hdb, Nat.add_zero]
  simp [coreSideConfig]

private theorem uart_tx_pin_update_noside_nomain (coreIdx txPin divInt divFrac sd : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32) (s : CoreState) (env : CycleEnv)
    (hside : sd % 256 < 128) :
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let ownW := combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg sd) true true)
    let allW : Fin 4 → SideWrites := fun j => if j == ownerSlot coreIdx then ownW else env.otherPinWrites j
    ownerWordBit (ownerWord s.pinOut cfg.ownerLo cfg.ownerHi allW) txPin =
      ownerWordBit s.pinOut txPin := by
  intro cfg ownW allW
  have hown : ownerAt cfg.ownerLo cfg.ownerHi txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  rw [ownerWordBit_ownerWord _ _ _ _ txPin hp, hown]
  apply owner_no_write_retains
  simp only [allW, beq_self_eq_true, ↓reduceIte, ownW, combineWrites]
  rw [ownerWordBit_maskWord _ txPin hp]
  have hs0 : sideEffect (coreSideConfig cfg sd) true true = ⟨0, 0, 0, 0⟩ :=
    side_optional_disabled (coreSideConfig cfg sd) true true rfl hside
  rw [hs0]
  simp [ownerWordBit]

private theorem uart_tx_pin_update_out1 (coreIdx txPin divInt divFrac data : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32) (s : CoreState) (env : CycleEnv) :
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let ownW := combineWrites (outPinWrites cfg data true) (sideEffect (coreSideConfig cfg 0) true true)
    let allW : Fin 4 → SideWrites := fun j => if j == ownerSlot coreIdx then ownW else env.otherPinWrites j
    ownerWordBit (ownerWord s.pinOut cfg.ownerLo cfg.ownerHi allW) txPin = (data % 2 == 1) := by
  intro cfg ownW allW
  have hown : ownerAt cfg.ownerLo cfg.ownerHi txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  have hs0 : sideEffect (coreSideConfig cfg 0) true true = ⟨0, 0, 0, 0⟩ :=
    side_optional_disabled (coreSideConfig cfg 0) true true rfl (by simp [coreSideConfig])
  rw [ownerWordBit_ownerWord _ _ _ _ txPin hp, hown]
  have hmainEn : ownerWordBit (outPinWrites cfg data true).outEn txPin = true := by
    simp only [outPinWrites, cfg, uartTxConfig, ↓reduceIte]
    rw [ownerWordBit_maskWord _ txPin hp]
    simp [Nat.mod_eq_of_lt hp]
  have henBit : ownerWordBit (allW (ownerSlot coreIdx)).outEn txPin = true := by
    simp only [allW, beq_self_eq_true, ↓reduceIte, ownW, combineWrites]
    rw [ownerWordBit_maskWord _ txPin hp, hmainEn, Bool.true_or]
  rw [owner_selected_update _ _ _ _ henBit]
  simp only [allW, beq_self_eq_true, ↓reduceIte, ownW, combineWrites, hs0]
  rw [ownerWordBit_maskWord _ txPin hp]
  have hz : ownerWordBit 0 txPin = false := by simp [ownerWordBit]
  rw [hz, if_neg (by decide : ¬ false = true)]
  simp only [outPinWrites, cfg, uartTxConfig, ↓reduceIte]
  rw [ownerWordBit_maskWord _ txPin hp]
  simp [Nat.mod_eq_of_lt hp]

/-! ## Stalled Side-Set & Idle-High Theorems -/

/-- Stalled `pull block side 1 [7]` (when TX FIFO is empty) does NOT complete,
retains `pc = base` and `dcnt = 0`, sets `stalled = true`, and STILL drives
`txPin = 1` via stalled side-set across the entire tick interval. -/
theorem uart_tx_stalled_pull_drives_high (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s.pc = coreIdx * 256) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hempty : s.txFifo = []) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let clk1 := tickClock divInt divFrac f0 1
    (evalCycle prog cfg s (env 0)).exec = true ∧
    (evalCycle prog cfg s (env 0)).complete = false ∧
    (∀ t, 0 < t → t ≤ clk1 →
      observedTxPin cfg (runCycles prog cfg s env t) (env t) = true) ∧
    let s1 := runCycles prog cfg s env clk1
    s1.pc = coreIdx * 256 ∧ s1.dcnt = 0 ∧ s1.halted = false ∧ s1.fault = false ∧
    s1.stalled = true ∧ s1.divider = ⟨0, tickPhase divFrac f0 1⟩ := by
  intro prog cfg clk1
  have hdec := (uart_tx_decode_words coreIdx hc).1
  have hdec0 : decodeWord (prog.fetch s.pc) = .pull false true 199 := by
    rw [hpc]; simpa [prog] using hdec
  have hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, hpout0, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hfacc : s.divider.facc = f0 := by rw [hdiv]
  have hbank : s.pc / 256 = prog.coreIdx := by rw [hpc]; simp [prog, uartTxProgram]
  have hcarry : (f0 + divFrac) / 256 ≤ 1 := fractional_carry_bound f0 divFrac hf0 hdf
  have hdivStep : dividerStep cfg.divInt cfg.divFrac s.divider =
      ⟨divInt - 1 + (f0 + divFrac) / 256, (f0 + divFrac) % 256⟩ := by
    rw [fractional_reload cfg.divInt cfg.divFrac s.divider hcnt0, hfacc]
    dsimp only [cfg, uartTxConfig]; congr 1; omega
  have hex0 : (evalCycle prog cfg s (env 0)).exec = true := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank]
  have hcm0 : (evalCycle prog cfg s (env 0)).complete = false := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
      hdec0, evalInstr, hempty]
  let sStep := stepCycle prog cfg s (env 0)
  have hsStepPin : ownerWordBit sStep.pinOut txPin = true := by
    have hside := uart_tx_pin_update_side coreIdx txPin divInt divFrac 199 hc hp s (env 0) (by decide)
    change ownerWordBit (evalCycle prog cfg s (env 0)).nextState.pinOut txPin = true
    unfold evalCycle
    simp only [hrst0, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres0, hen0, hcnt0,
      beq_self_eq_true, hnh, hnf, Bool.and_true, hdc, hbank, hdec0, evalInstr, hempty,
      instrSd, hpout0, Bool.and_false]
    simpa [prog, uartTxProgram] using hside
  have hsStepFields : sStep.pc = coreIdx * 256 ∧ sStep.dcnt = 0 ∧ sStep.halted = false ∧
      sStep.fault = false ∧ sStep.stalled = true ∧
      sStep.divider = ⟨divInt - 1 + (f0 + divFrac) / 256, (f0 + divFrac) % 256⟩ := by
    dsimp only [sStep, stepCycle, evalCycle]
    rw [hdec0]
    simp [prog, uartTxProgram, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, evalInstr, hempty,
      hpcw0, hpc, hdivStep]
  let rem := divInt - 1 + (f0 + divFrac) / 256
  have hcd := non_tick_countdown prog cfg (fun k => env (k + 1)) (fun k => henv (k + 1))
    hp hown hc rem sStep (by rw [hsStepFields.2.2.2.2.2]) (by omega)
  rcases hcd with ⟨hBet, hpcE, _, _, _, _, _, _, hdcE, hhE, hfE, hstE, hdivE, hpinE⟩
  have hclk1Eq : clk1 = 1 + rem := by unfold clk1 tickClock rem; omega
  have hshift : ∀ m, runCycles prog cfg s env (m + 1) =
      runCycles prog cfg sStep (fun k => env (k + 1)) m := by
    intro m
    have h := runCycles_add prog cfg s env 1 m
    rw [Nat.add_comm 1 m] at h
    simpa [runCycles, sStep, Nat.add_comm] using h
  refine ⟨hex0, hcm0, ?_, ?_⟩
  · intro t htPos htLe
    rcases henv t with ⟨_, _, _, _, _, _, _, hlm, hod⟩
    unfold observedTxPin
    rw [hlm, hod, Bool.or_false, if_neg (by decide : ¬ false = true)]
    have ht1 : t = (t - 1) + 1 := by omega
    rw [ht1, hshift (t - 1)]
    by_cases hlt : t - 1 < rem
    · exact (hBet (t - 1) hlt).2.2.trans hsStepPin
    · have heq : t - 1 = rem := by omega
      rw [heq]; exact hpinE.trans hsStepPin
  · dsimp only
    have hclk1' : clk1 = rem + 1 := by omega
    rw [hclk1', hshift rem]
    refine ⟨hpcE.trans hsStepFields.1, hdcE.trans hsStepFields.2.1,
      hhE.trans hsStepFields.2.2.1, hfE.trans hsStepFields.2.2.2.1,
      hstE.trans hsStepFields.2.2.2.2.1, ?_⟩
    rw [hdivE, hsStepFields.2.2.2.2.2]
    simp [tickPhase]

/-- Completed `pull block side 1 [7]` (when TX FIFO has head `w :: _`) drives
`txPin = 1` across all 8 ticks, loads `osr = w % 2^32`, and arrives at
`pc = base + 1` (`start`) with `dcnt = 0` at `tickClock ... 8`. -/
theorem uart_tx_completed_pull_reaches_start (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s : CoreState) (w : Nat) (ws : List Nat) (f0 : Nat)
    (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s.pc = coreIdx * 256) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hfifo : s.txFifo = w :: ws) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let clk8 := tickClock divInt divFrac f0 8
    (∀ t, 0 < t → t ≤ clk8 →
      observedTxPin cfg (runCycles prog cfg s env t) (env t) = true) ∧
    let s8 := runCycles prog cfg s env clk8
    s8.pc = coreIdx * 256 + 1 ∧ s8.osr = w % 2 ^ 32 ∧
    s8.dcnt = 0 ∧ s8.halted = false ∧ s8.fault = false ∧
    s8.divider = ⟨0, tickPhase divFrac f0 8⟩ ∧
    eventOccurs prog cfg s8 (env clk8) (uartTxStartEv coreIdx) = true := by
  intro prog cfg clk8
  have hdec := (uart_tx_decode_words coreIdx hc).1
  have hdec0 : decodeWord (prog.fetch s.pc) = .pull false true 199 := by
    rw [hpc]; simpa [prog] using hdec
  have hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  have hbank : s.pc / 256 = prog.coreIdx := by rw [hpc]; simp [prog, uartTxProgram]
  have hdel : instrDelay cfg (decodeWord (prog.fetch s.pc)) = 7 := by
    rw [hdec0]; simp [instrDelay, instrSd, coreSideConfig, cfg, uartTxConfig, sideDelay, sideDelayBits, sideCount]
  have hrun := complete_instr_plus_delay prog cfg s env henv ⟨hdi1, hdi2⟩ hdf
    hp hown hc f0 hdiv hf0 hdc hnh hnf hbank
    (by simp [hdec0, evalInstr, hfifo]) (by simp [hdec0, evalInstr, hfifo])
  rcases hrun with ⟨_, _, hBet, hpcE, _, _, _, _, hosrE, _, hdcE, hhE, hfE, _, hdivE, hpinE⟩
  rw [hdel] at hBet hpcE hosrE hdcE hhE hfE hdivE hpinE
  change ∀ t, 0 < t → t < clk8 → _ at hBet
  change (runCycles prog cfg s env clk8).pc = _ at hpcE
  change (runCycles prog cfg s env clk8).osr = _ at hosrE
  change (runCycles prog cfg s env clk8).dcnt = 0 at hdcE
  change (runCycles prog cfg s env clk8).halted = false at hhE
  change (runCycles prog cfg s env clk8).fault = false at hfE
  change (runCycles prog cfg s env clk8).divider = ⟨0, tickPhase divFrac f0 8⟩ at hdivE
  change ownerWordBit (runCycles prog cfg s env clk8).pinOut txPin = _ at hpinE
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, hpout0, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  let s1 := stepCycle prog cfg s (env 0)
  have hs1Pin : ownerWordBit s1.pinOut txPin = true := by
    have hside := uart_tx_pin_update_side coreIdx txPin divInt divFrac 199 hc hp s (env 0) (by decide)
    change ownerWordBit (evalCycle prog cfg s (env 0)).nextState.pinOut txPin = true
    unfold evalCycle
    simp only [hrst0, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres0, hen0, hcnt0,
      beq_self_eq_true, hnh, hnf, Bool.and_true, hdc, hbank, hdec0, evalInstr, hfifo,
      instrSd, hpout0]
    simpa [prog, uartTxProgram] using hside
  have hs1Pc : s1.pc = coreIdx * 256 + 1 := by
    have hpcSeq : pcSeq prog s.pc = coreIdx * 256 + 1 := by
      unfold pcSeq
      rw [hpc]
      have hneq : (coreIdx * 256 == prog.wrapTop) = false := by
        simp [prog, uartTxProgram]
      rw [hneq, if_neg (by decide : ¬ false = true)]
      omega
    change (evalCycle prog cfg s (env 0)).nextState.pc = _
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hdec0, evalInstr, hfifo, hpcw0, hpcSeq]
  have hs1Osr : s1.osr = w % 2 ^ 32 := by
    change (evalCycle prog cfg s (env 0)).nextState.osr = _
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hdec0, evalInstr, hfifo]
  constructor
  · intro t htPos htLe
    rcases henv t with ⟨_, _, _, _, _, _, _, hlm, hod⟩
    unfold observedTxPin
    rw [hlm, hod, Bool.or_false, if_neg (by decide : ¬ false = true)]
    by_cases hlt : t < clk8
    · exact (hBet t htPos hlt).2.2.trans hs1Pin
    · have heq : t = clk8 := by omega
      rw [heq]; exact hpinE.trans hs1Pin
  · dsimp only
    have hpc8 : (runCycles prog cfg s env clk8).pc = coreIdx * 256 + 1 := hpcE.trans hs1Pc
    have hosr8 : (runCycles prog cfg s env clk8).osr = w % 2 ^ 32 := hosrE.trans hs1Osr
    have hev8 : eventOccurs prog cfg (runCycles prog cfg s env clk8) (env clk8) (uartTxStartEv coreIdx) = true := by
      rcases henv clk8 with ⟨hrst8, hen8, hres8, _, _, _, _, _, _⟩
      have hcnt8 : (runCycles prog cfg s env clk8).divider.cnt = 0 := by rw [hdivE]
      unfold eventOccurs evalCycle
      rw [hpc8, hcnt8, hhE, hfE, hdcE]
      simp [uartTxStartEv, prog, uartTxProgram, hrst8, hres8, hen8]
      omega
    exact ⟨hpc8, hosr8, hdcE, hhE, hfE, hdivE, hev8⟩

/-- Under ANY TX FIFO push schedule (empty forever, immediate word, or pushed
mid-stop-bit), once execution reaches `stop.enter` (`pc = base`, `dcnt = 0`),
`observedTxPin = true` holds across every clock of the 8-tick stop window
`(0, tickClock ... 8]`. -/
theorem uart_tx_stop_window_any_fifo (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256) :
    ∀ m s f0 env,
      m ≤ 8 →
      EnvContract env →
      s.pc = coreIdx * 256 → s.dcnt = 0 → s.halted = false → s.fault = false →
      s.divider = ⟨0, f0⟩ → f0 < 256 →
      ∀ t, 0 < t → t ≤ tickClock divInt divFrac f0 m →
        observedTxPin (uartTxConfig coreIdx txPin divInt divFrac)
          (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s env t)
          (env t) = true := by
  intro m
  induction m with
  | zero =>
    intro s f0 env _ _ _ _ _ _ _ hf0 t ht1 ht2
    rw [tickClock_zero _ _ _ hf0] at ht2; omega
  | succ m ih =>
    intro s f0 env hm henv hpc hdc hnh hnf hdiv hf0 t htPos htLe
    cases hfifo : s.txFifo with
    | cons w ws =>
      have hcomp := uart_tx_completed_pull_reaches_start coreIdx txPin divInt divFrac
        hc hp hdi1 hdi2 hdf s w ws f0 env henv hpc hdc hnh hnf hdiv hf0 hfifo
      have hle8 : tickClock divInt divFrac f0 (m + 1) ≤ tickClock divInt divFrac f0 8 :=
        tickClock_mono divInt divFrac f0 (m + 1) 8 hm
      exact hcomp.1 t htPos (Nat.le_trans htLe hle8)
    | nil =>
      have hst := uart_tx_stalled_pull_drives_high coreIdx txPin divInt divFrac
        hc hp hdi1 hdi2 hdf s f0 env henv hpc hdc hnh hnf hdiv hf0 hfifo
      rcases hst with ⟨_, _, hBet1, hpc1, hdc1, hh1, hf1, _, hdiv1⟩
      let clk1 := tickClock divInt divFrac f0 1
      by_cases hle1 : t ≤ clk1
      · exact hBet1 t htPos hle1
      · have hsplit : tickClock divInt divFrac f0 (m + 1) =
            clk1 + tickClock divInt divFrac (tickPhase divFrac f0 1) m := by
          have hm' : m + 1 = 1 + m := Nat.add_comm m 1
          rw [hm', tickClock_add]
        have htShift : runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s env t =
            runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
              (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s env clk1)
              (fun k => env (clk1 + k)) (t - clk1) := by
          have h := runCycles_add (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac) s env clk1 (t - clk1)
          have hsum : clk1 + (t - clk1) = t := by omega
          rw [hsum] at h; exact h
        have henvEq : env (clk1 + (t - clk1)) = env t := by congr 1; omega
        rw [htShift, ← henvEq]
        exact ih _ (tickPhase divFrac f0 1) (fun k => env (clk1 + k)) (by omega)
          (fun k => henv (clk1 + k)) hpc1 hdc1 hh1 hf1 hdiv1 (tickPhase_lt divFrac f0 1)
          (t - clk1) (by omega) (by rw [hsplit] at htLe; omega)

/-! ## Non-Vacuity / Reachability Witnesses from Cold Reset -/

/-- Concrete satisfiable environment witness for `EnvContract`. -/
def quietEnv (pushAt : Nat → Option Nat) : Nat → CycleEnv :=
  fun t =>
    { rstN := true
      enable := true
      restart := false
      hostPush := pushAt t
      hostPcWrite := none
      hostCfgWrite := false
      hostImemWrite := false
      hostPoutWrite := false
      hostPoutVal := 0
      lineMaskTx := false
      odMaskTx := false
      otherPinWrites := fun _ => ⟨0, 0, 0, 0⟩ }

theorem quietEnv_satisfies_contract (pushAt : Nat → Option Nat) :
    EnvContract (quietEnv pushAt) := by
  intro t
  exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

/-- Non-vacuity witness #1: from cold reset with `byteVal` preloaded in TX FIFO,
`uartTxStartEv` is provably reachable at `t_start = tickClock divInt divFrac 0 8`
with `osr = byteVal` and TX held high during the preceding 8 idle ticks. -/
theorem uart_tx_start_reachable_direct (coreIdx txPin divInt divFrac byteVal : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : byteVal < 256) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let sInit := { resetCoreState coreIdx with txFifo := [byteVal] }
    let env := quietEnv (fun _ => none)
    let tStart := tickClock divInt divFrac 0 8
    EnvContract env ∧
    (∀ t, 0 < t → t ≤ tStart → observedTxPin cfg (runCycles prog cfg sInit env t) (env t) = true) ∧
    eventOccurs prog cfg (runCycles prog cfg sInit env tStart) (env tStart) (uartTxStartEv coreIdx) = true ∧
    (runCycles prog cfg sInit env tStart).osr = byteVal := by
  intro prog cfg sInit env tStart
  have hcon := quietEnv_satisfies_contract (fun _ => none)
  have hpull := uart_tx_completed_pull_reaches_start coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf sInit byteVal [] 0 env hcon rfl rfl rfl rfl rfl (by decide) rfl
  refine ⟨hcon, hpull.1, hpull.2.2.2.2.2.2.2, ?_⟩
  have hmod : byteVal % 2 ^ 32 = byteVal := Nat.mod_eq_of_lt (by omega)
  rw [hpull.2.2.1, hmod]

/-- Non-vacuity witness #2: from cold reset with EMPTY TX FIFO (`pinOut = 0`),
stalled `pull block` immediately drives TX high (`1`) via stalled side-set on
clock 0 while the host pushes `byteVal`; then `pull` completes on tick 1 and
`uartTxStartEv` is reached at `t_start = tickClock divInt divFrac 0 9` with
`osr = byteVal` and TX high on every clock `0 < t ≤ t_start`. -/
theorem uart_tx_start_reachable_after_idle_stall (coreIdx txPin divInt divFrac byteVal : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : byteVal < 256) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let sInit := resetCoreState coreIdx
    let env := quietEnv (fun t => if t == 0 then some byteVal else none)
    let tStart := tickClock divInt divFrac 0 9
    EnvContract env ∧
    (evalCycle prog cfg sInit (env 0)).complete = false ∧
    (∀ t, 0 < t → t ≤ tStart → observedTxPin cfg (runCycles prog cfg sInit env t) (env t) = true) ∧
    eventOccurs prog cfg (runCycles prog cfg sInit env tStart) (env tStart) (uartTxStartEv coreIdx) = true ∧
    (runCycles prog cfg sInit env tStart).osr = byteVal := by
  intro prog cfg sInit env tStart
  have hcon := quietEnv_satisfies_contract (fun t => if t == 0 then some byteVal else none)
  have hst := uart_tx_stalled_pull_drives_high coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf sInit 0 env hcon rfl rfl rfl rfl rfl (by decide) rfl
  rcases hst with ⟨_, hcm0, hBet1, hpc1, hdc1, hh1, hf1, _, hdiv1⟩
  -- Prove that after clock 0's host push, txFifo = [byteVal] persists through clk1
  let clk1 := tickClock divInt divFrac 0 1
  have hstepFifo : (stepCycle prog cfg sInit (env 0)).txFifo = [byteVal] := by
    have hmod : byteVal % 2 ^ 32 = byteVal := Nat.mod_eq_of_lt (by omega)
    change (evalCycle prog cfg sInit (env 0)).nextState.txFifo = [byteVal]
    simp [evalCycle, env, quietEnv, sInit, resetCoreState, evalInstr, cfg, uartTxConfig, hmod]
  -- Non-tick clocks (t = 1..clk1-1) have hostPush = none and exec = false, so txFifo stays [byteVal]
  have hfifoPreserve : ∀ (k : Nat) (s : CoreState) (e : Nat → CycleEnv),
      EnvContract e → (∀ j, j < k → (e j).hostPush = none) →
      s.divider.cnt = k → k < 65536 →
      (runCycles prog cfg s e k).txFifo = s.txFifo := by
    intro k
    induction k with
    | zero => intro s e _ _ _ _; rfl
    | succ k ih =>
      intro s e he hnp hcnt hk
      rcases he 0 with ⟨hrst, hen, hres, _, _, _, _, _, _⟩
      have hcz : (s.divider.cnt == 0) = false := by simp [hcnt]
      have hnp0 : (e 0).hostPush = none := hnp 0 (Nat.succ_pos k)
      have hf1 : (stepCycle prog cfg s (e 0)).txFifo = s.txFifo := by
        simp [stepCycle, evalCycle, hrst, hres, hen, hcz, hnp0]
      have hd1 : (stepCycle prog cfg s (e 0)).divider.cnt = k := by
        have hpos := positive_countdown divInt divFrac s.divider (by omega) (by omega)
        simp [stepCycle, evalCycle, cfg, uartTxConfig, hrst, hres, hen, hpos, hcnt]
      have hsh : runCycles prog cfg s e (k + 1) =
          runCycles prog cfg (stepCycle prog cfg s (e 0)) (fun j => e (j + 1)) k := by
        have h := runCycles_add prog cfg s e 1 k
        rw [Nat.add_comm 1 k] at h
        simpa [runCycles, Nat.add_comm] using h
      rw [hsh, ih _ _ (fun j => he (j + 1)) (fun j hj => hnp (j + 1) (by omega)) hd1 (by omega), hf1]
  have hstepDiv : (stepCycle prog cfg sInit (env 0)).divider.cnt = divInt - 1 + divFrac / 256 := by
    have hcarry : (0 + divFrac) / 256 ≤ 1 := fractional_carry_bound 0 divFrac (by decide) hdf
    have hrel := fractional_reload divInt divFrac ⟨0, 0⟩ rfl
    have hdivEq : dividerStep divInt divFrac ⟨0, 0⟩ = ⟨divInt - 1 + divFrac / 256, divFrac % 256⟩ := by
      rw [hrel]
      dsimp only
      congr 1
      · omega
      · simp
    simp [stepCycle, evalCycle, cfg, sInit, env, quietEnv, uartTxConfig, resetCoreState, hdivEq]
  have hclk1Eq : clk1 = 1 + (divInt - 1 + divFrac / 256) := by
    unfold clk1 tickClock; omega
  have hfifo1 : (runCycles prog cfg sInit env clk1).txFifo = [byteVal] := by
    rw [hclk1Eq, runCycles_add]
    have h1 : runCycles prog cfg sInit env 1 = stepCycle prog cfg sInit (env 0) := rfl
    rw [h1]
    have hlt : divInt - 1 + divFrac / 256 < 65536 := by
      have : (0 + divFrac) / 256 ≤ 1 := fractional_carry_bound 0 divFrac (by decide) hdf; omega
    rw [hfifoPreserve _ _ (fun j => env (1 + j)) (fun j => hcon (1 + j))
      (fun j _ => by simp [env, quietEnv]) hstepDiv hlt, hstepFifo]
  have hpull := uart_tx_completed_pull_reaches_start coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf (runCycles prog cfg sInit env clk1) byteVal [] (tickPhase divFrac 0 1)
    (fun k => env (clk1 + k)) (fun k => hcon (clk1 + k))
    hpc1 hdc1 hh1 hf1 hdiv1 (tickPhase_lt divFrac 0 1) hfifo1
  have ht9Split : tStart = clk1 + tickClock divInt divFrac (tickPhase divFrac 0 1) 8 := by
    show tickClock divInt divFrac 0 (1 + 8) = _
    rw [tickClock_add]
  refine ⟨hcon, hcm0, ?_, ?_, ?_⟩
  · intro t htPos htLe
    by_cases hle1 : t ≤ clk1
    · exact hBet1 t htPos hle1
    · have htShift : runCycles prog cfg sInit env t =
          runCycles prog cfg (runCycles prog cfg sInit env clk1) (fun k => env (clk1 + k)) (t - clk1) := by
        have h := runCycles_add prog cfg sInit env clk1 (t - clk1)
        have hsum : clk1 + (t - clk1) = t := by omega
        rw [hsum] at h; exact h
      have henvEq : env (clk1 + (t - clk1)) = env t := by congr 1; omega
      rw [htShift, ← henvEq]
      exact hpull.1 (t - clk1) (by omega) (by rw [ht9Split] at htLe; omega)
  · rw [ht9Split, runCycles_add]
    exact hpull.2.2.2.2.2.2.2
  · rw [ht9Split, runCycles_add, hpull.2.2.1, Nat.mod_eq_of_lt (by omega)]

/-! ## Full 10-Window 8N1 TX Pin-Level Waveform Theorem (All 256 Bytes & All Phases) -/

/-- Expected TX pin level for 8N1 UART frame of byte `b`:
* window `0`: start bit `0` (`false`)
* windows `1..8`: LSB-first data bits `b0..b7` (`((b / 2^(w-1)) % 2 == 1)`)
* window `9`: stop bit `1` (`true`) -/
def uartFrameBit (b : Nat) (w : Fin 10) : Bool :=
  match w.val with
  | 0 => false
  | 9 => true
  | k => ((b / 2 ^ (k - 1)) % 2 == 1)

/-- Start-bit step (`pc = base + 1`, `ldi r0, 7 side 0 [7]`): holds TX = `0` for
all 8 ticks `(0, tickClock ... 8]`, preserves `osr`, sets `r0 = 7`, and lands at
`pc = base + 2` with `dcnt = 0`. -/
private theorem uart_tx_start_bit_window (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s.pc = coreIdx * 256 + 1) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let clk8 := tickClock divInt divFrac f0 8
    (∀ t, 0 < t → t ≤ clk8 →
      observedTxPin cfg (runCycles prog cfg s env t) (env t) = false) ∧
    (∀ t, t < clk8 →
      eventOccurs prog cfg (runCycles prog cfg s env t) (env t) (uartTxStopEnterEv coreIdx) = false) ∧
    let s8 := runCycles prog cfg s env clk8
    s8.pc = coreIdx * 256 + 2 ∧ s8.r0 = 7 ∧ s8.osr = s.osr ∧
    s8.dcnt = 0 ∧ s8.halted = false ∧ s8.fault = false ∧
    s8.divider = ⟨0, tickPhase divFrac f0 8⟩ := by
  intro prog cfg clk8
  have hdec := (uart_tx_decode_words coreIdx hc).2.1
  have hdec1 : decodeWord (prog.fetch s.pc) = .ldi 0 7 135 := by
    rw [hpc]; simpa [prog] using hdec
  have hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  have hbank : s.pc / 256 = prog.coreIdx := by rw [hpc]; simp [prog, uartTxProgram]; omega
  have hdel : instrDelay cfg (decodeWord (prog.fetch s.pc)) = 7 := by
    rw [hdec1]; simp [instrDelay, instrSd, coreSideConfig, cfg, uartTxConfig, sideDelay, sideDelayBits, sideCount]
  have hrun := complete_instr_plus_delay prog cfg s env henv ⟨hdi1, hdi2⟩ hdf
    hp hown hc f0 hdiv hf0 hdc hnh hnf hbank
    (by simp [hdec1, evalInstr]) (by simp [hdec1, evalInstr])
  rcases hrun with ⟨_, _, hBet, hpcE, hr0E, _, _, _, hosrE, _, hdcE, hhE, hfE, _, hdivE, hpinE⟩
  rw [hdel] at hBet hpcE hr0E hosrE hdcE hhE hfE hdivE hpinE
  change ∀ t, 0 < t → t < clk8 → _ at hBet
  change (runCycles prog cfg s env clk8).pc = _ at hpcE
  change (runCycles prog cfg s env clk8).r0 = _ at hr0E
  change (runCycles prog cfg s env clk8).osr = _ at hosrE
  change (runCycles prog cfg s env clk8).dcnt = 0 at hdcE
  change (runCycles prog cfg s env clk8).halted = false at hhE
  change (runCycles prog cfg s env clk8).fault = false at hfE
  change (runCycles prog cfg s env clk8).divider = ⟨0, tickPhase divFrac f0 8⟩ at hdivE
  change ownerWordBit (runCycles prog cfg s env clk8).pinOut txPin = _ at hpinE
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, hpout0, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  let s1 := stepCycle prog cfg s (env 0)
  have hs1Pin : ownerWordBit s1.pinOut txPin = false := by
    have hside := uart_tx_pin_update_side coreIdx txPin divInt divFrac 135 hc hp s (env 0) (by decide)
    change ownerWordBit (evalCycle prog cfg s (env 0)).nextState.pinOut txPin = false
    unfold evalCycle
    simp only [hrst0, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres0, hen0, hcnt0,
      beq_self_eq_true, hnh, hnf, Bool.and_true, hdc, hbank, hdec1, evalInstr, instrSd, hpout0]
    simpa [prog, uartTxProgram] using hside
  have hs1Pc : s1.pc = coreIdx * 256 + 2 := by
    have hpcSeq : pcSeq prog s.pc = coreIdx * 256 + 2 := by
      unfold pcSeq; rw [hpc]
      have hneq : (coreIdx * 256 + 1 == prog.wrapTop) = false := by simp [prog, uartTxProgram]
      rw [hneq, if_neg (by decide : ¬ false = true)]; omega
    change (evalCycle prog cfg s (env 0)).nextState.pc = _
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hdec1, evalInstr, hpcw0, hpcSeq]
  have hs1R0 : s1.r0 = 7 := by
    change (evalCycle prog cfg s (env 0)).nextState.r0 = 7
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hdec1, evalInstr, writeReg]
  have hs1Osr : s1.osr = s.osr := by
    change (evalCycle prog cfg s (env 0)).nextState.osr = s.osr
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hdec1, evalInstr]
  refine ⟨?_, ?_, hpcE.trans hs1Pc, hr0E.trans hs1R0, hosrE.trans hs1Osr, hdcE, hhE, hfE, hdivE⟩
  · intro t htPos htLe
    rcases henv t with ⟨_, _, _, _, _, _, _, hlm, hod⟩
    unfold observedTxPin
    rw [hlm, hod, Bool.or_false, if_neg (by decide : ¬ false = true)]
    by_cases hlt : t < clk8
    · exact (hBet t htPos hlt).2.2.trans hs1Pin
    · have heq : t = clk8 := by omega
      rw [heq]; exact hpinE.trans hs1Pin
  · intro t htLt
    cases t with
    | zero =>
      have hne : (s.pc == coreIdx * 256) = false := by rw [hpc]; simp
      simp [runCycles, eventOccurs, uartTxStopEnterEv, hne]
    | succ t =>
      have hb := hBet (t + 1) (Nat.succ_pos t) htLt
      simp [eventOccurs, uartTxStopEnterEv, hb.1]

/-- One 8-tick data-bit iteration (`out pins, 1` + `jmp r0--, bitloop [6]`):
drives `txPin := (s.osr % 2 == 1)` across ALL clocks `(0, tickClock ... 8]`,
shifts `osr := s.osr / 2`, decrements `r0`, and transitions to `base + 2` (if
`r0 > 0`) or wraps to `base + 0` (if `r0 = 0`). -/
private theorem uart_tx_data_bit_window (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s : CoreState) (k f0 : Nat) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s.pc = coreIdx * 256 + 2) (hr0 : s.r0 = k) (hk : k ≤ 7)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let clk8 := tickClock divInt divFrac f0 8
    (∀ t, 0 < t → t ≤ clk8 →
      observedTxPin cfg (runCycles prog cfg s env t) (env t) = (s.osr % 2 == 1)) ∧
    (∀ t, t < clk8 →
      eventOccurs prog cfg (runCycles prog cfg s env t) (env t) (uartTxStopEnterEv coreIdx) = false) ∧
    let s8 := runCycles prog cfg s env clk8
    s8.pc = (if k = 0 then coreIdx * 256 else coreIdx * 256 + 2) ∧
    (k > 0 → s8.r0 = k - 1) ∧
    s8.osr = s.osr / 2 ∧
    s8.dcnt = 0 ∧ s8.halted = false ∧ s8.fault = false ∧
    s8.divider = ⟨0, tickPhase divFrac f0 8⟩ := by
  intro prog cfg clk8
  have hdec2 := (uart_tx_decode_words coreIdx hc).2.2.1
  have hdec3 := (uart_tx_decode_words coreIdx hc).2.2.2
  have hdecOut : decodeWord (prog.fetch s.pc) = .outPins 1 0 := by
    rw [hpc]; simpa [prog] using hdec2
  have hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = coreIdx :=
    ownerAt_uniformOwnerWord coreIdx txPin hc hp
  have hbank2 : s.pc / 256 = prog.coreIdx := by rw [hpc]; simp [prog, uartTxProgram]; omega
  have hdelOut : instrDelay cfg (decodeWord (prog.fetch s.pc)) = 0 := by
    rw [hdecOut]; simp [instrDelay, instrSd, coreSideConfig, cfg, uartTxConfig, sideDelay, sideDelayBits, sideCount]
  -- Step 1: `out pins, 1` (1 tick)
  have hrun1 := complete_instr_plus_delay prog cfg s env henv ⟨hdi1, hdi2⟩ hdf
    hp hown hc f0 hdiv hf0 hdc hnh hnf hbank2
    (by simp [hdecOut, evalInstr, cfg, uartTxConfig])
    (by simp [hdecOut, evalInstr, cfg, uartTxConfig])
  rcases hrun1 with ⟨_, _, hBet1, hpc1, hr0_1, _, _, _, hosr1, _, hdc1, hh1, hf1, _, hdiv1, hpin1⟩
  rw [hdelOut] at hBet1 hpc1 hr0_1 hosr1 hdc1 hh1 hf1 hdiv1 hpin1
  let clk1 := tickClock divInt divFrac f0 1
  let f1 := tickPhase divFrac f0 1
  let sMid := runCycles prog cfg s env clk1
  change ∀ t, 0 < t → t < clk1 → _ at hBet1
  change sMid.pc = _ at hpc1
  change sMid.r0 = _ at hr0_1
  change sMid.osr = _ at hosr1
  change sMid.dcnt = 0 at hdc1
  change sMid.halted = false at hh1
  change sMid.fault = false at hf1
  change sMid.divider = ⟨0, f1⟩ at hdiv1
  change ownerWordBit sMid.pinOut txPin = _ at hpin1
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, hpout0, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  let sOut := stepCycle prog cfg s (env 0)
  have hsOutPin : ownerWordBit sOut.pinOut txPin = (s.osr % 2 == 1) := by
    have hout := uart_tx_pin_update_out1 coreIdx txPin divInt divFrac (s.osr % 2) hc hp s (env 0)
    change ownerWordBit (evalCycle prog cfg s (env 0)).nextState.pinOut txPin = _
    unfold evalCycle
    simp only [hrst0, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres0, hen0, hcnt0,
      beq_self_eq_true, hnh, hnf, Bool.and_true, hdc, hbank2, hdecOut, evalInstr,
      cfg, uartTxConfig, Bool.false_and, Nat.pow_one, instrSd, hpout0]
    have hmod2 : (s.osr % 2) % 2 = s.osr % 2 := Nat.mod_mod _ 2
    simpa [prog, uartTxProgram, uartTxConfig, hmod2] using hout
  have hsOutPc : sOut.pc = coreIdx * 256 + 3 := by
    have hpcSeq : pcSeq prog s.pc = coreIdx * 256 + 3 := by
      unfold pcSeq; rw [hpc]
      have hneq : (coreIdx * 256 + 2 == prog.wrapTop) = false := by simp [prog, uartTxProgram]
      rw [hneq, if_neg (by decide : ¬ false = true)]; omega
    change (evalCycle prog cfg s (env 0)).nextState.pc = _
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank2, hdecOut, evalInstr,
      cfg, uartTxConfig, hpcw0, hpcSeq]
  have hsOutR0 : sOut.r0 = k := by
    change (evalCycle prog cfg s (env 0)).nextState.r0 = k
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank2, hdecOut, evalInstr,
      cfg, uartTxConfig, hr0]
  have hsOutOsr : sOut.osr = s.osr / 2 := by
    change (evalCycle prog cfg s (env 0)).nextState.osr = s.osr / 2
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank2, hdecOut, evalInstr,
      cfg, uartTxConfig]
  have hsMidPc : sMid.pc = coreIdx * 256 + 3 := hpc1.trans hsOutPc
  have hsMidR0 : sMid.r0 = k := hr0_1.trans hsOutR0
  have hsMidOsr : sMid.osr = s.osr / 2 := hosr1.trans hsOutOsr
  have hsMidPin : ownerWordBit sMid.pinOut txPin = (s.osr % 2 == 1) := hpin1.trans hsOutPin
  -- Step 2: `jmp r0--, base + 2 [6]` (7 ticks)
  have hdecJmp : decodeWord (prog.fetch sMid.pc) = .jmp (.regDec 0) (coreIdx * 256 + 2) 6 := by
    rw [hsMidPc]; simpa [prog] using hdec3
  have hbank3 : sMid.pc / 256 = prog.coreIdx := by rw [hsMidPc]; simp [prog, uartTxProgram]; omega
  have hdelJmp : instrDelay cfg (decodeWord (prog.fetch sMid.pc)) = 6 := by
    rw [hdecJmp]; simp [instrDelay, instrSd, coreSideConfig, cfg, uartTxConfig, sideDelay, sideDelayBits, sideCount]
  have hrun2 := complete_instr_plus_delay prog cfg sMid (fun j => env (clk1 + j))
    (fun j => henv (clk1 + j)) ⟨hdi1, hdi2⟩ hdf hp hown hc f1 hdiv1 (tickPhase_lt divFrac f0 1)
    hdc1 hh1 hf1 hbank3 (by simp [hdecJmp, evalInstr]) (by simp [hdecJmp, evalInstr])
  rcases hrun2 with ⟨_, _, hBet2, hpc2, hr0_2, _, _, _, hosr2, _, hdc2, hh2, hf2, _, hdiv2, hpin2⟩
  rw [hdelJmp] at hBet2 hpc2 hr0_2 hosr2 hdc2 hh2 hf2 hdiv2 hpin2
  let clk7 := tickClock divInt divFrac f1 7
  change ∀ t, 0 < t → t < clk7 → _ at hBet2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).pc = _ at hpc2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).r0 = _ at hr0_2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).osr = _ at hosr2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).dcnt = 0 at hdc2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).halted = false at hh2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).fault = false at hf2
  change (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).divider = ⟨0, tickPhase divFrac f1 7⟩ at hdiv2
  change ownerWordBit (runCycles prog cfg sMid (fun j => env (clk1 + j)) clk7).pinOut txPin = _ at hpin2
  rcases henv clk1 with ⟨hrst1, hen1, hres1, hpcw1, _, _, hpout1, _, _⟩
  have hcnt1 : sMid.divider.cnt = 0 := by rw [hdiv1]
  let sJmp := stepCycle prog cfg sMid (env clk1)
  have hsJmpPin : ownerWordBit sJmp.pinOut txPin = (s.osr % 2 == 1) := by
    have hns := uart_tx_pin_update_noside_nomain coreIdx txPin divInt divFrac 6 hc hp sMid (env clk1) (by decide)
    change ownerWordBit (evalCycle prog cfg sMid (env clk1)).nextState.pinOut txPin = _
    unfold evalCycle
    simp only [hrst1, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres1, hen1, hcnt1,
      beq_self_eq_true, hh1, hf1, Bool.and_true, hdc1, hbank3, hdecJmp, evalInstr, instrSd, hpout1]
    have hns' : ownerWordBit
        (ownerWord sMid.pinOut cfg.ownerLo cfg.ownerHi
          (fun j => if j == ownerSlot prog.coreIdx
            then combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg 6) true true)
            else (env clk1).otherPinWrites j)) txPin = ownerWordBit sMid.pinOut txPin := by
      simpa [prog, uartTxProgram] using hns
    exact hns'.trans hsMidPin
  have hsJmpPc : sJmp.pc = (if k = 0 then coreIdx * 256 else coreIdx * 256 + 2) := by
    change (evalCycle prog cfg sMid (env clk1)).nextState.pc = _
    have hwrap : pcSeq prog sMid.pc = coreIdx * 256 := by
      simp [pcSeq, prog, uartTxProgram, hsMidPc]
    have hmodTgt : (coreIdx * 256 + 2) % 1024 = coreIdx * 256 + 2 := Nat.mod_eq_of_lt (by omega)
    unfold evalCycle
    simp only [hrst1, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres1, hen1, hcnt1,
      beq_self_eq_true, hh1, hf1, Bool.and_true, hdc1, hbank3, hdecJmp, evalInstr, readReg,
      hsMidR0, hpcw1]
    by_cases hk0 : k = 0
    · simp [hk0, hwrap]
    · simp [hk0, hmodTgt]
  have hsJmpR0 : k > 0 → sJmp.r0 = k - 1 := by
    intro hkpos
    change (evalCycle prog cfg sMid (env clk1)).nextState.r0 = k - 1
    simp [evalCycle, hrst1, hres1, hen1, hcnt1, hh1, hf1, hdc1, hbank3, hdecJmp, evalInstr,
      readReg, writeReg, hsMidR0]
    omega
  have hsJmpOsr : sJmp.osr = s.osr / 2 := by
    change (evalCycle prog cfg sMid (env clk1)).nextState.osr = s.osr / 2
    simp [evalCycle, hrst1, hres1, hen1, hcnt1, hh1, hf1, hdc1, hbank3, hdecJmp, evalInstr, hsMidOsr]
  have hclk8Eq : clk8 = clk1 + tickClock divInt divFrac f1 7 := by
    show tickClock divInt divFrac f0 (1 + 7) = _
    rw [tickClock_add]
  have hph8Eq : tickPhase divFrac f0 8 = tickPhase divFrac f1 7 := by
    show tickPhase divFrac f0 (1 + 7) = _
    rw [tickPhase_add]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t htPos htLe
    rcases henv t with ⟨_, _, _, _, _, _, _, hlm, hod⟩
    unfold observedTxPin
    rw [hlm, hod, Bool.or_false, if_neg (by decide : ¬ false = true)]
    by_cases ht1 : t < clk1
    · exact (hBet1 t htPos ht1).2.2.trans hsOutPin
    · by_cases htEq : t = clk1
      · rw [htEq]; exact hsMidPin
      · have htShift : runCycles prog cfg s env t =
            runCycles prog cfg sMid (fun j => env (clk1 + j)) (t - clk1) := by
          have h := runCycles_add prog cfg s env clk1 (t - clk1)
          have hsum : clk1 + (t - clk1) = t := by omega
          rw [hsum] at h; exact h
        rw [htShift]
        by_cases hlt8 : t < clk8
        · exact (hBet2 (t - clk1) (by omega) (by rw [hclk8Eq] at hlt8; omega)).2.2.trans hsJmpPin
        · have heq : t - clk1 = tickClock divInt divFrac f1 7 := by rw [hclk8Eq] at htLe hlt8; omega
          rw [heq]; exact hpin2.trans hsJmpPin
  · intro t htLt
    by_cases ht0 : t = 0
    · subst ht0
      have hne : (s.pc == coreIdx * 256) = false := by rw [hpc]; simp
      simp [runCycles, eventOccurs, uartTxStopEnterEv, hne]
    · by_cases ht1 : t < clk1
      · have hb := hBet1 t (by omega) ht1
        simp [eventOccurs, uartTxStopEnterEv, hb.1]
      · by_cases htEq : t = clk1
        · subst htEq
          have hne : (sMid.pc == coreIdx * 256) = false := by rw [hsMidPc]; simp
          show eventOccurs prog cfg sMid (env clk1) (uartTxStopEnterEv coreIdx) = false
          simp [eventOccurs, uartTxStopEnterEv, hne]
        · have htShift : runCycles prog cfg s env t =
              runCycles prog cfg sMid (fun j => env (clk1 + j)) (t - clk1) := by
            have h := runCycles_add prog cfg s env clk1 (t - clk1)
            have hsum : clk1 + (t - clk1) = t := by omega
            rw [hsum] at h; exact h
          have henvEq : env (clk1 + (t - clk1)) = env t := by congr 1; omega
          rw [htShift, ← henvEq]
          have hb := hBet2 (t - clk1) (by omega) (by rw [hclk8Eq] at htLt; omega)
          simp [eventOccurs, uartTxStopEnterEv, hb.1]
  · rw [hclk8Eq, runCycles_add]; exact hpc2.trans hsJmpPc
  · intro hkpos; rw [hclk8Eq, runCycles_add]; exact hr0_2.trans (hsJmpR0 hkpos)
  · rw [hclk8Eq, runCycles_add]; exact hosr2.trans hsJmpOsr
  · rw [hclk8Eq, runCycles_add]; exact hdc2
  · rw [hclk8Eq, runCycles_add]; exact hh2
  · rw [hclk8Eq, runCycles_add]; exact hf2
  · rw [hclk8Eq, hph8Eq, runCycles_add]; exact hdiv2

/-- Multi-bit loop induction: starting at `pc = base + 2, r0 = k` (`k ≤ 7`),
runs `k + 1` consecutive 8-tick data-bit windows (total `8 * (k + 1)` ticks),
holding bit `j` (`(s.osr / 2^j) % 2 == 1`) throughout window `j`, never hitting
`stop.enter` early, and landing at `pc = base + 0, dcnt = 0` at tick `8 * (k + 1)`. -/
private theorem uart_tx_bitloop_run (coreIdx txPin divInt divFrac : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256) :
    ∀ k s f0 env,
      k ≤ 7 → EnvContract env →
      s.pc = coreIdx * 256 + 2 → s.r0 = k → s.dcnt = 0 →
      s.halted = false → s.fault = false →
      s.divider = ⟨0, f0⟩ → f0 < 256 →
      let prog := uartTxProgram coreIdx
      let cfg := uartTxConfig coreIdx txPin divInt divFrac
      let clkTot := tickClock divInt divFrac f0 (8 * (k + 1))
      (∀ j, j ≤ k → ∀ t,
        tickClock divInt divFrac f0 (8 * j) < t →
        t ≤ tickClock divInt divFrac f0 (8 * (j + 1)) →
        observedTxPin cfg (runCycles prog cfg s env t) (env t) = ((s.osr / 2 ^ j) % 2 == 1)) ∧
      (∀ t, t < clkTot →
        eventOccurs prog cfg (runCycles prog cfg s env t) (env t) (uartTxStopEnterEv coreIdx) = false) ∧
      let sEnd := runCycles prog cfg s env clkTot
      sEnd.pc = coreIdx * 256 ∧ sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
      sEnd.divider = ⟨0, tickPhase divFrac f0 (8 * (k + 1))⟩ := by
  intro k
  induction k with
  | zero =>
    intro s f0 env hk henv hpc hr0 hdc hnh hnf hdiv hf0
    have hstep := uart_tx_data_bit_window coreIdx txPin divInt divFrac
      hc hp hdi1 hdi2 hdf s 0 f0 env henv hpc hr0 hk hdc hnh hnf hdiv hf0
    rcases hstep with ⟨hPin, hNoStop, hpcE, _, _, hdcE, hhE, hfE, hdivE⟩
    refine ⟨?_, hNoStop, by simpa using hpcE, hdcE, hhE, hfE, hdivE⟩
    intro j hj t ht1 ht2
    have hj0 : j = 0 := by omega
    subst hj0
    rw [Nat.mul_zero, tickClock_zero _ _ _ hf0] at ht1
    simpa using hPin t ht1 ht2
  | succ k ih =>
    intro s f0 env hk henv hpc hr0 hdc hnh hnf hdiv hf0
    have hstep := uart_tx_data_bit_window coreIdx txPin divInt divFrac
      hc hp hdi1 hdi2 hdf s (k + 1) f0 env henv hpc hr0 hk hdc hnh hnf hdiv hf0
    rcases hstep with ⟨hPin0, hNoStop0, hpc1, hr0_1, hosr1, hdc1, hh1, hf1, hdiv1⟩
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let clk8 := tickClock divInt divFrac f0 8
    let f1 := tickPhase divFrac f0 8
    let s8 := runCycles prog cfg s env clk8
    have hs8Pc : s8.pc = coreIdx * 256 + 2 := by simpa using hpc1
    have hs8R0 : s8.r0 = k := hr0_1 (Nat.succ_pos k)
    have hih := ih s8 f1 (fun m => env (clk8 + m)) (by omega) (fun m => henv (clk8 + m))
      hs8Pc hs8R0 hdc1 hh1 hf1 hdiv1 (tickPhase_lt divFrac f0 8)
    rcases hih with ⟨hPinRest, hNoStopRest, hpcE, hdcE, hhE, hfE, hdivE⟩
    have htotSplit : tickClock divInt divFrac f0 (8 * (k + 1 + 1)) =
        clk8 + tickClock divInt divFrac f1 (8 * (k + 1)) := by
      have hm : 8 * (k + 1 + 1) = 8 + 8 * (k + 1) := by omega
      rw [hm, tickClock_add]
    have hphSplit : tickPhase divFrac f0 (8 * (k + 1 + 1)) =
        tickPhase divFrac f1 (8 * (k + 1)) := by
      have hm : 8 * (k + 1 + 1) = 8 + 8 * (k + 1) := by omega
      rw [hm, tickPhase_add]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro j hj t ht1 ht2
      cases j with
      | zero =>
        rw [Nat.mul_zero, tickClock_zero _ _ _ hf0] at ht1
        simpa using hPin0 t ht1 ht2
      | succ j =>
        have hloSplit : tickClock divInt divFrac f0 (8 * (j + 1)) =
            clk8 + tickClock divInt divFrac f1 (8 * j) := by
          have hm : 8 * (j + 1) = 8 + 8 * j := by omega
          rw [hm, tickClock_add]
        have hhiSplit : tickClock divInt divFrac f0 (8 * (j + 1 + 1)) =
            clk8 + tickClock divInt divFrac f1 (8 * (j + 1)) := by
          have hm : 8 * (j + 1 + 1) = 8 + 8 * (j + 1) := by omega
          rw [hm, tickClock_add]
        rw [hloSplit] at ht1
        rw [hhiSplit] at ht2
        have htShift : runCycles prog cfg s env t =
            runCycles prog cfg s8 (fun m => env (clk8 + m)) (t - clk8) := by
          have h := runCycles_add prog cfg s env clk8 (t - clk8)
          have hsum : clk8 + (t - clk8) = t := by omega
          rw [hsum] at h; exact h
        have henvEq : env (clk8 + (t - clk8)) = env t := by congr 1; omega
        rw [htShift, ← henvEq]
        have hbit := hPinRest j (by omega) (t - clk8) (by omega) (by omega)
        have hdivPow : s8.osr / 2 ^ j = s.osr / 2 ^ (j + 1) := by
          rw [hosr1, Nat.div_div_eq_div_mul, Nat.pow_succ, Nat.mul_comm]
        rwa [hdivPow] at hbit
    · intro t htLt
      by_cases ht1 : t < clk8
      · exact hNoStop0 t ht1
      · have htShift : runCycles prog cfg s env t =
            runCycles prog cfg s8 (fun m => env (clk8 + m)) (t - clk8) := by
          have h := runCycles_add prog cfg s env clk8 (t - clk8)
          have hsum : clk8 + (t - clk8) = t := by omega
          rw [hsum] at h; exact h
        have henvEq : env (clk8 + (t - clk8)) = env t := by congr 1; omega
        rw [htShift, ← henvEq]
        exact hNoStopRest (t - clk8) (by rw [htotSplit] at htLt; omega)
    · rw [htotSplit, runCycles_add]; exact hpcE
    · rw [htotSplit, runCycles_add]; exact hdcE
    · rw [htotSplit, runCycles_add]; exact hhE
    · rw [htotSplit, runCycles_add]; exact hfE
    · rw [htotSplit, hphSplit, runCycles_add]; exact hdivE

/-- **Full 8N1 UART TX Waveform & Deadline Theorem (all 256 bytes, all legal
dividers, all legal initial divider phases, arbitrary other-core writes, and
arbitrary host TX FIFO refill schedules):**
Starting at `start` (`pc = base + 1, dcnt = 0`) with `s0.osr % 256 = b < 256`:
1. On **every project clock** of every one of the 10 8-tick windows
   (`start` = `0`, LSB-first `b0..b7`, `stop` = `1`), `observedTxPin` equals
   `uartFrameBit b w` (no glitches, no spurious transitions across consecutive
   identical bits).
2. Every 8-tick bit window has exact finite clock duration in `[L(8), U(8)]`.
3. `stop.enter` occurs for the FIRST time at exact clock
   `d = tickClock divInt divFrac f0 72` with `L(72) ≤ d ≤ U(72)`, arriving at
   `pc = base, dcnt = 0, halted = false, fault = false`. -/
theorem uart_tx_waveform_all_256_bytes (coreIdx txPin divInt divFrac b f0 : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (_hb : b < 256) (hf0 : f0 < 256)
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s0.pc = coreIdx * 256 + 1) (hdc : s0.dcnt = 0)
    (hnh : s0.halted = false) (hnf : s0.fault = false)
    (hdiv : s0.divider = ⟨0, f0⟩) (hosr : s0.osr % 256 = b) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    -- (1) Exact TX pin level across every clock of all 10 8-tick windows
    (∀ (w : Fin 10) (t : Nat),
      tickClock divInt divFrac f0 (8 * w.val) < t →
      t ≤ tickClock divInt divFrac f0 (8 * (w.val + 1)) →
      observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = uartFrameBit b w) ∧
    -- (2) Exact finite clock width [L(8), U(8)] for every bit window
    (∀ w : Fin 10,
      tickToClkMin divInt divFrac 8 ≤
        tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ∧
      tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ≤
        tickToClkMax divInt divFrac 8) ∧
    -- (3) Exact first occurrence of stop.enter within [L(72), U(72)]
    let dStop := tickClock divInt divFrac f0 72
    tickToClkMin divInt divFrac 72 ≤ dStop ∧ dStop ≤ tickToClkMax divInt divFrac 72 ∧
    eventOccurs prog cfg (runCycles prog cfg s0 env dStop) (env dStop) (uartTxStopEnterEv coreIdx) = true ∧
    (∀ t, t < dStop →
      eventOccurs prog cfg (runCycles prog cfg s0 env t) (env t) (uartTxStopEnterEv coreIdx) = false) ∧
    let sStop := runCycles prog cfg s0 env dStop
    sStop.pc = coreIdx * 256 ∧ sStop.dcnt = 0 ∧ sStop.halted = false ∧ sStop.fault = false ∧
    sStop.divider = ⟨0, tickPhase divFrac f0 72⟩ := by
  intro prog cfg
  have hst := uart_tx_start_bit_window coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf s0 f0 env henv hpc hdc hnh hnf hdiv hf0
  rcases hst with ⟨hPinStart, hNoStopStart, hpc8, hr0_8, hosr8, hdc8, hh8, hf8, hdiv8⟩
  let clk8 := tickClock divInt divFrac f0 8
  let f8 := tickPhase divFrac f0 8
  let s8 := runCycles prog cfg s0 env clk8
  have hloop := uart_tx_bitloop_run coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf 7 s8 f8 (fun m => env (clk8 + m)) (Nat.le_refl 7)
    (fun m => henv (clk8 + m)) hpc8 hr0_8 hdc8 hh8 hf8 hdiv8 (tickPhase_lt divFrac f0 8)
  rcases hloop with ⟨hPinData, hNoStopData, hpc72, hdc72, hh72, hf72, hdiv72⟩
  have h72Split : tickClock divInt divFrac f0 72 =
      clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) := by
    show tickClock divInt divFrac f0 (8 + 64) = _
    rw [tickClock_add]
  have hph72Split : tickPhase divFrac f0 72 = tickPhase divFrac f8 (8 * (7 + 1)) := by
    show tickPhase divFrac f0 (8 + 64) = _
    rw [tickPhase_add]
  let dStop := tickClock divInt divFrac f0 72
  let sStop := runCycles prog cfg s0 env dStop
  have hsStopPc : sStop.pc = coreIdx * 256 := by
    show (runCycles prog cfg s0 env dStop).pc = _
    rw [show dStop = clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) from h72Split, runCycles_add]
    exact hpc72
  have hsStopDc : sStop.dcnt = 0 := by
    show (runCycles prog cfg s0 env dStop).dcnt = 0
    rw [show dStop = clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) from h72Split, runCycles_add]
    exact hdc72
  have hsStopH : sStop.halted = false := by
    show (runCycles prog cfg s0 env dStop).halted = false
    rw [show dStop = clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) from h72Split, runCycles_add]
    exact hh72
  have hsStopF : sStop.fault = false := by
    show (runCycles prog cfg s0 env dStop).fault = false
    rw [show dStop = clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) from h72Split, runCycles_add]
    exact hf72
  have hsStopDiv : sStop.divider = ⟨0, tickPhase divFrac f0 72⟩ := by
    show (runCycles prog cfg s0 env dStop).divider = _
    rw [show dStop = clk8 + tickClock divInt divFrac f8 (8 * (7 + 1)) from h72Split, hph72Split, runCycles_add]
    exact hdiv72
  have hStopWindow := uart_tx_stop_window_any_fifo coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf 8 sStop (tickPhase divFrac f0 72) (fun m => env (dStop + m))
    (Nat.le_refl 8) (fun m => henv (dStop + m)) hsStopPc hsStopDc hsStopH hsStopF
    hsStopDiv (tickPhase_lt divFrac f0 72)
  have hbd72 := tickClock_interval_bounds divInt divFrac f0 0 72 (by omega)
  rw [tickClock_zero _ _ _ hf0, Nat.sub_zero, Nat.sub_zero] at hbd72
  have hevStop : eventOccurs prog cfg sStop (env dStop) (uartTxStopEnterEv coreIdx) = true := by
    rcases henv dStop with ⟨hrstD, henD, hresD, _, _, _, _, _, _⟩
    have hcntD : sStop.divider.cnt = 0 := by rw [hsStopDiv]
    simp [eventOccurs, uartTxStopEnterEv, evalCycle, prog, uartTxProgram, hsStopPc,
      hrstD, hresD, henD, hcntD, hsStopH, hsStopF, hsStopDc]
  -- Helper: bits 0..7 of s0.osr match bits 0..7 of b = s0.osr % 256
  have hbitEq : ∀ j, j ≤ 7 → (s0.osr / 2 ^ j) % 2 = (b / 2 ^ j) % 2 := by
    intro j hj
    rw [← hosr]
    have h256 : 256 = 2 ^ j * (2 * 2 ^ (7 - j)) := by
      calc 256 = 2 ^ 8 := by decide
        _ = 2 ^ (j + (1 + (7 - j))) := by congr 1; omega
        _ = 2 ^ j * (2 * 2 ^ (7 - j)) := by rw [Nat.pow_add, Nat.pow_add, Nat.pow_one]
    have hpos : 0 < 2 ^ j := Nat.pow_pos (by decide)
    have hq : s0.osr = s0.osr % 256 + 2 ^ j * (2 * (2 ^ (7 - j) * (s0.osr / 256))) := by
      calc s0.osr = 256 * (s0.osr / 256) + s0.osr % 256 := (Nat.div_add_mod s0.osr 256).symm
        _ = s0.osr % 256 + 256 * (s0.osr / 256) := Nat.add_comm _ _
        _ = s0.osr % 256 + (2 ^ j * (2 * 2 ^ (7 - j))) * (s0.osr / 256) := by rw [h256]
        _ = s0.osr % 256 + 2 ^ j * (2 * (2 ^ (7 - j) * (s0.osr / 256))) := by
          rw [Nat.mul_assoc, Nat.mul_assoc]
    have hdivEq : s0.osr / 2 ^ j = (s0.osr % 256) / 2 ^ j + 2 * (2 ^ (7 - j) * (s0.osr / 256)) := by
      calc s0.osr / 2 ^ j
          = (s0.osr % 256 + 2 ^ j * (2 * (2 ^ (7 - j) * (s0.osr / 256)))) / 2 ^ j := by rw [← hq]
        _ = (s0.osr % 256) / 2 ^ j + 2 * (2 ^ (7 - j) * (s0.osr / 256)) := Nat.add_mul_div_left _ _ hpos
    rw [hdivEq]
    omega
  refine ⟨?_, ?_, hbd72.1, hbd72.2, hevStop, ?_, hsStopPc, hsStopDc, hsStopH, hsStopF, hsStopDiv⟩
  · intro w t ht1 ht2
    rcases w with ⟨wv, hwv⟩
    by_cases hw0 : wv = 0
    · subst hw0
      rw [Nat.mul_zero, tickClock_zero _ _ _ hf0] at ht1
      simpa [uartFrameBit] using hPinStart t ht1 ht2
    · by_cases hw9 : wv = 9
      · subst hw9
        have h80Split : tickClock divInt divFrac f0 80 =
            dStop + tickClock divInt divFrac (tickPhase divFrac f0 72) 8 := by
          show tickClock divInt divFrac f0 (72 + 8) = _
          rw [tickClock_add]
        have ht1' : dStop < t := ht1
        have ht2' : t ≤ dStop + tickClock divInt divFrac (tickPhase divFrac f0 72) 8 := by
          simpa [h80Split] using ht2
        have htShift : runCycles prog cfg s0 env t =
            runCycles prog cfg sStop (fun m => env (dStop + m)) (t - dStop) := by
          have h := runCycles_add prog cfg s0 env dStop (t - dStop)
          have hsum : dStop + (t - dStop) = t := by omega
          rw [hsum] at h; exact h
        have henvEq : env (dStop + (t - dStop)) = env t := by congr 1; omega
        rw [htShift, ← henvEq]
        have hres := hStopWindow (t - dStop) (by omega) (by omega)
        simpa [uartFrameBit] using hres
      · let j := wv - 1
        have hjLe : j ≤ 7 := by omega
        have hloSplit : tickClock divInt divFrac f0 (8 * wv) =
            clk8 + tickClock divInt divFrac f8 (8 * j) := by
          have hm : 8 * wv = 8 + 8 * j := by omega
          rw [hm, tickClock_add]
        have hhiSplit : tickClock divInt divFrac f0 (8 * (wv + 1)) =
            clk8 + tickClock divInt divFrac f8 (8 * (j + 1)) := by
          have hm : 8 * (wv + 1) = 8 + 8 * (j + 1) := by omega
          rw [hm, tickClock_add]
        rw [hloSplit] at ht1
        rw [hhiSplit] at ht2
        have htShift : runCycles prog cfg s0 env t =
            runCycles prog cfg s8 (fun m => env (clk8 + m)) (t - clk8) := by
          have h := runCycles_add prog cfg s0 env clk8 (t - clk8)
          have hsum : clk8 + (t - clk8) = t := by omega
          rw [hsum] at h; exact h
        have henvEq : env (clk8 + (t - clk8)) = env t := by congr 1; omega
        rw [htShift, ← henvEq]
        have hres := hPinData j hjLe (t - clk8) (by omega) (by omega)
        rw [hosr8, hbitEq j hjLe] at hres
        have hfb : uartFrameBit b ⟨wv, hwv⟩ = ((b / 2 ^ (wv - 1)) % 2 == 1) := by
          unfold uartFrameBit
          dsimp only
          match wv, hwv, hw0, hw9 with
          | 0, _, h, _ => exact absurd rfl h
          | 9, _, _, h => exact absurd rfl h
          | 1, _, _, _ | 2, _, _, _ | 3, _, _, _ | 4, _, _, _
          | 5, _, _, _ | 6, _, _, _ | 7, _, _, _ | 8, _, _, _ => rfl
        rw [hfb]
        exact hres
  · intro w
    have hbd := tickClock_interval_bounds divInt divFrac f0 (8 * w.val) (8 * (w.val + 1)) (by omega)
    have hsub : 8 * (w.val + 1) - 8 * w.val = 8 := by omega
    rwa [hsub] at hbd
  · intro t htLt
    by_cases ht1 : t < clk8
    · exact hNoStopStart t ht1
    · have htShift : runCycles prog cfg s0 env t =
          runCycles prog cfg s8 (fun m => env (clk8 + m)) (t - clk8) := by
        have h := runCycles_add prog cfg s0 env clk8 (t - clk8)
        have hsum : clk8 + (t - clk8) = t := by omega
        rw [hsum] at h; exact h
      have henvEq : env (clk8 + (t - clk8)) = env t := by congr 1; omega
      rw [htShift, ← henvEq]
      exact hNoStopData (t - clk8) (by rw [h72Split] at htLt; omega)

/-! ## Consecutive Identical Bits (No Interior Transition) Corollaries -/

/-- Whenever a byte has constant expected TX level across windows `wLo..wHi`,
`observedTxPin` holds that exact level on EVERY single clock across the merged
multi-bit interval `(tickClock ... (8*wLo), tickClock ... (8*(wHi+1))]` with no
interior transition. Explicitly instantiated below for `0x00`, `0xFF`, and `0x0F`. -/
theorem uart_tx_no_interior_transition_special_bytes (coreIdx txPin divInt divFrac f0 : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256) (hf0 : f0 < 256)
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s0.pc = coreIdx * 256 + 1) (hdc : s0.dcnt = 0)
    (hnh : s0.halted = false) (hnf : s0.fault = false) (hdiv : s0.divider = ⟨0, f0⟩) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    -- 0x00: start bit + 8 zero data bits = 72 consecutive ticks held at 0, then stop bit = 1
    (s0.osr % 256 = 0x00 →
      (∀ t, 0 < t → t ≤ tickClock divInt divFrac f0 72 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = false) ∧
      (∀ t, tickClock divInt divFrac f0 72 < t → t ≤ tickClock divInt divFrac f0 80 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = true)) ∧
    -- 0xFF: start bit = 0, then 8 one data bits + stop bit = 72 consecutive ticks held at 1
    (s0.osr % 256 = 0xFF →
      (∀ t, 0 < t → t ≤ tickClock divInt divFrac f0 8 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = false) ∧
      (∀ t, tickClock divInt divFrac f0 8 < t → t ≤ tickClock divInt divFrac f0 80 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = true)) ∧
    -- 0x0F: 4 consecutive 1-bits (32 ticks constant at 1) followed by 4 consecutive 0-bits (32 ticks constant at 0)
    (s0.osr % 256 = 0x0F →
      (∀ t, tickClock divInt divFrac f0 8 < t → t ≤ tickClock divInt divFrac f0 40 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = true) ∧
      (∀ t, tickClock divInt divFrac f0 40 < t → t ≤ tickClock divInt divFrac f0 72 →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = false)) := by
  intro prog cfg
  -- Helper: locate any clock t ∈ (tickClock (8*lo), tickClock (8*hi)] in a single window w ∈ [lo, hi)
  have locate : ∀ (lo hi t : Nat), lo < hi →
      tickClock divInt divFrac f0 (8 * lo) < t →
      t ≤ tickClock divInt divFrac f0 (8 * hi) →
      ∃ w : Nat, lo ≤ w ∧ w < hi ∧
        tickClock divInt divFrac f0 (8 * w) < t ∧
        t ≤ tickClock divInt divFrac f0 (8 * (w + 1)) := by
    intro lo hi
    induction hi with
    | zero => intro t h; omega
    | succ hi ih =>
      intro t hlt h1 h2
      by_cases hle : t ≤ tickClock divInt divFrac f0 (8 * hi)
      · by_cases hlo : lo < hi
        · rcases ih t hlo h1 hle with ⟨w, hw1, hw2, ht1, ht2⟩
          exact ⟨w, hw1, by omega, ht1, ht2⟩
        · have heq : hi = lo := by omega
          rw [heq] at hle; omega
      · exact ⟨hi, by omega, by omega, by omega, h2⟩
  refine ⟨?_, ?_, ?_⟩
  · intro h00
    have hwf := (uart_tx_waveform_all_256_bytes coreIdx txPin divInt divFrac 0x00 f0
      hc hp hdi1 hdi2 hdf (by decide) hf0 s0 env henv hpc hdc hnh hnf hdiv h00).1
    refine ⟨?_, ?_⟩
    · intro t ht1 ht2
      have ht1' : tickClock divInt divFrac f0 (8 * 0) < t := by
        simpa [tickClock_zero _ _ _ hf0] using ht1
      rcases locate 0 9 t (by decide) ht1' ht2 with ⟨w, _, hwLt, hw1, hw2⟩
      have hres := hwf ⟨w, by omega⟩ t hw1 hw2
      have hbit : uartFrameBit 0x00 ⟨w, by omega⟩ = false := by
        have hd : ∀ x : Fin 10, x.val < 9 → uartFrameBit 0x00 x = false := by decide
        exact hd ⟨w, by omega⟩ hwLt
      rwa [hbit] at hres
    · intro t ht1 ht2
      simpa [uartFrameBit] using hwf ⟨9, by decide⟩ t ht1 ht2
  · intro hff
    have hwf := (uart_tx_waveform_all_256_bytes coreIdx txPin divInt divFrac 0xFF f0
      hc hp hdi1 hdi2 hdf (by decide) hf0 s0 env henv hpc hdc hnh hnf hdiv hff).1
    refine ⟨?_, ?_⟩
    · intro t ht1 ht2
      have ht1' : tickClock divInt divFrac f0 (8 * 0) < t := by
        simpa [tickClock_zero _ _ _ hf0] using ht1
      simpa [uartFrameBit] using hwf ⟨0, by decide⟩ t ht1' ht2
    · intro t ht1 ht2
      rcases locate 1 10 t (by decide) ht1 ht2 with ⟨w, hwGe, hwLt, hw1, hw2⟩
      have hres := hwf ⟨w, hwLt⟩ t hw1 hw2
      have hbit : uartFrameBit 0xFF ⟨w, hwLt⟩ = true := by
        have hd : ∀ x : Fin 10, 1 ≤ x.val → uartFrameBit 0xFF x = true := by decide
        exact hd ⟨w, hwLt⟩ hwGe
      rwa [hbit] at hres
  · intro h0f
    have hwf := (uart_tx_waveform_all_256_bytes coreIdx txPin divInt divFrac 0x0F f0
      hc hp hdi1 hdi2 hdf (by decide) hf0 s0 env henv hpc hdc hnh hnf hdiv h0f).1
    refine ⟨?_, ?_⟩
    · intro t ht1 ht2
      rcases locate 1 5 t (by decide) ht1 ht2 with ⟨w, hwGe, hwLt, hw1, hw2⟩
      have hres := hwf ⟨w, by omega⟩ t hw1 hw2
      have hbit : uartFrameBit 0x0F ⟨w, by omega⟩ = true := by
        have hd : ∀ x : Fin 10, 1 ≤ x.val → x.val < 5 → uartFrameBit 0x0F x = true := by decide
        exact hd ⟨w, by omega⟩ hwGe hwLt
      rwa [hbit] at hres
    · intro t ht1 ht2
      rcases locate 5 9 t (by decide) ht1 ht2 with ⟨w, hwGe, hwLt, hw1, hw2⟩
      have hres := hwf ⟨w, by omega⟩ t hw1 hw2
      have hbit : uartFrameBit 0x0F ⟨w, by omega⟩ = false := by
        have hd : ∀ x : Fin 10, 5 ≤ x.val → x.val < 9 → uartFrameBit 0x0F x = false := by decide
        exact hd ⟨w, by omega⟩ hwGe hwLt
      rwa [hbit] at hres

/-! ## Finite Completion: Back-to-Back Next Start & Empty Idle-Ready Progress -/

/-- Back-to-back completion: if a next word `nextWord :: _` is present in TX FIFO
when `stop.enter` is reached at tick 72, the stop bit completes in exactly 8
ticks and the next byte's `start` event occurs at exact clock `tickClock ... 80`
within `[L(80), U(80)]` with `osr = nextWord % 2^32`. -/
theorem uart_tx_back_to_back_next_start (coreIdx txPin divInt divFrac b f0 nextWord : Nat)
    (rest : List Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : b < 256) (hf0 : f0 < 256)
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s0.pc = coreIdx * 256 + 1) (hdc : s0.dcnt = 0)
    (hnh : s0.halted = false) (hnf : s0.fault = false)
    (hdiv : s0.divider = ⟨0, f0⟩) (hosr : s0.osr % 256 = b)
    (hfifo72 : (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
      s0 env (tickClock divInt divFrac f0 72)).txFifo = nextWord :: rest) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    let dNext := tickClock divInt divFrac f0 80
    tickToClkMin divInt divFrac 80 ≤ dNext ∧ dNext ≤ tickToClkMax divInt divFrac 80 ∧
    eventOccurs prog cfg (runCycles prog cfg s0 env dNext) (env dNext) (uartTxStartEv coreIdx) = true ∧
    (runCycles prog cfg s0 env dNext).osr = nextWord % 2 ^ 32 := by
  intro prog cfg dNext
  have hwf := uart_tx_waveform_all_256_bytes coreIdx txPin divInt divFrac b f0
    hc hp hdi1 hdi2 hdf hb hf0 s0 env henv hpc hdc hnh hnf hdiv hosr
  rcases hwf.2.2 with ⟨_, _, _, _, hpc72, hdc72, hh72, hf72, hdiv72⟩
  let dStop := tickClock divInt divFrac f0 72
  let sStop := runCycles prog cfg s0 env dStop
  have hpull := uart_tx_completed_pull_reaches_start coreIdx txPin divInt divFrac
    hc hp hdi1 hdi2 hdf sStop nextWord rest (tickPhase divFrac f0 72)
    (fun m => env (dStop + m)) (fun m => henv (dStop + m))
    hpc72 hdc72 hh72 hf72 hdiv72 (tickPhase_lt divFrac f0 72) hfifo72
  have h80Split : dNext = dStop + tickClock divInt divFrac (tickPhase divFrac f0 72) 8 := by
    show tickClock divInt divFrac f0 (72 + 8) = _
    rw [tickClock_add]
  have hbd80 := tickClock_interval_bounds divInt divFrac f0 0 80 (by omega)
  rw [tickClock_zero _ _ _ hf0, Nat.sub_zero, Nat.sub_zero] at hbd80
  refine ⟨hbd80.1, hbd80.2, ?_, ?_⟩
  · rw [h80Split, runCycles_add]; exact hpull.2.2.2.2.2.2.2
  · rw [h80Split, runCycles_add]; exact hpull.2.2.1

/-- Idle-ready completion: if TX FIFO is empty at `stop.enter` (tick 72) and no
subsequent host push occurs, the core enters the live idle-ready state at tick
72 (`pc = base, dcnt = 0, stalled = true, halted = false, fault = false`) and
holds `observedTxPin = true` across all `k` subsequent idle ticks (`∀ k ≥ 1`). -/
theorem uart_tx_empty_reaches_idle_ready (coreIdx txPin divInt divFrac b f0 : Nat)
    (hc : coreIdx < 4) (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : b < 256) (hf0 : f0 < 256)
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s0.pc = coreIdx * 256 + 1) (hdc : s0.dcnt = 0)
    (hnh : s0.halted = false) (hnf : s0.fault = false)
    (hdiv : s0.divider = ⟨0, f0⟩) (hosr : s0.osr % 256 = b)
    (hempty72 : (runCycles (uartTxProgram coreIdx) (uartTxConfig coreIdx txPin divInt divFrac)
      s0 env (tickClock divInt divFrac f0 72)).txFifo = [])
    (hnoPush : ∀ t, tickClock divInt divFrac f0 72 ≤ t → (env t).hostPush = none) :
    let prog := uartTxProgram coreIdx
    let cfg := uartTxConfig coreIdx txPin divInt divFrac
    ∀ k : Nat, 1 ≤ k →
      let tEnd := tickClock divInt divFrac f0 (72 + k)
      (∀ t, tickClock divInt divFrac f0 72 < t → t ≤ tEnd →
        observedTxPin cfg (runCycles prog cfg s0 env t) (env t) = true) ∧
      let sEnd := runCycles prog cfg s0 env tEnd
      sEnd.pc = coreIdx * 256 ∧ sEnd.dcnt = 0 ∧ sEnd.stalled = true ∧
      sEnd.halted = false ∧ sEnd.fault = false := by
  intro prog cfg
  have hwf := uart_tx_waveform_all_256_bytes coreIdx txPin divInt divFrac b f0
    hc hp hdi1 hdi2 hdf hb hf0 s0 env henv hpc hdc hnh hnf hdiv hosr
  rcases hwf.2.2 with ⟨_, _, _, _, hpc72, hdc72, hh72, hf72, hdiv72⟩
  -- Auxiliary lemma: empty TX FIFO stays empty when hostPush = none across any stalled pull tick
  have stalled_empty_preserves : ∀ (s : CoreState) (f : Nat) (e : Nat → CycleEnv),
      EnvContract e → (∀ t, (e t).hostPush = none) →
      s.pc = coreIdx * 256 → s.dcnt = 0 → s.halted = false → s.fault = false →
      s.divider = ⟨0, f⟩ → f < 256 → s.txFifo = [] →
      (runCycles prog cfg s e (tickClock divInt divFrac f 1)).txFifo = [] := by
    intro s f e he hnp hpcs hdcs hnhs hnfs hdivs hf hem
    -- Prove by direct induction on countdown
    have hdec := (uart_tx_decode_words coreIdx hc).1
    have hdec0 : decodeWord (prog.fetch s.pc) = .pull false true 199 := by
      rw [hpcs]; simpa [prog] using hdec
    have hbank : s.pc / 256 = coreIdx := by rw [hpcs]; omega
    rcases he 0 with ⟨hrst0, hen0, hres0, _, _, _, _, _, _⟩
    have hcnt0 : s.divider.cnt = 0 := by rw [hdivs]
    have hstepF : (stepCycle prog cfg s (e 0)).txFifo = [] := by
      simp [stepCycle, evalCycle, prog, uartTxProgram, hrst0, hres0, hen0, hcnt0, hnhs, hnfs,
        hdcs, hbank, evalInstr, hem, hnp 0]
    have hcarry : (f + divFrac) / 256 ≤ 1 := fractional_carry_bound f divFrac hf hdf
    have hstepDiv : (stepCycle prog cfg s (e 0)).divider.cnt = divInt - 1 + (f + divFrac) / 256 := by
      have hrel := fractional_reload divInt divFrac s.divider hcnt0
      have hfacc : s.divider.facc = f := by rw [hdivs]
      have hdivEq : dividerStep divInt divFrac s.divider = ⟨divInt - 1 + (f + divFrac) / 256, (f + divFrac) % 256⟩ := by
        rw [hrel, hfacc]; congr 1; omega
      simp [stepCycle, evalCycle, cfg, uartTxConfig, hrst0, hres0, hen0, hdivEq]
    have hkeep : ∀ (n : Nat) (sn : CoreState) (en : Nat → CycleEnv),
        EnvContract en → (∀ j, (en j).hostPush = none) →
        sn.divider.cnt = n → n < 65536 → sn.txFifo = [] →
        (runCycles prog cfg sn en n).txFifo = [] := by
      intro n
      induction n with
      | zero => intro sn en _ _ _ _ hemn; exact hemn
      | succ n ihn =>
        intro sn en hen' hnp' hcn hlt hemn
        rcases hen' 0 with ⟨hr, he_, hre, _, _, _, _, _, _⟩
        have hcz : (sn.divider.cnt == 0) = false := by simp [hcn]
        have hf1 : (stepCycle prog cfg sn (en 0)).txFifo = [] := by
          simp [stepCycle, evalCycle, hr, hre, he_, hcz, hemn, hnp' 0]
        have hd1 : (stepCycle prog cfg sn (en 0)).divider.cnt = n := by
          have hpos := positive_countdown divInt divFrac sn.divider (by omega) (by omega)
          simp [stepCycle, evalCycle, cfg, uartTxConfig, hr, hre, he_, hpos, hcn]
        have hsh : runCycles prog cfg sn en (n + 1) =
            runCycles prog cfg (stepCycle prog cfg sn (en 0)) (fun j => en (j + 1)) n := by
          have h := runCycles_add prog cfg sn en 1 n
          rw [Nat.add_comm 1 n] at h
          simpa [runCycles, Nat.add_comm] using h
        rw [hsh]
        exact ihn _ _ (fun j => hen' (j + 1)) (fun j => hnp' (j + 1)) hd1 (by omega) hf1
    have hclk1 : tickClock divInt divFrac f 1 = 1 + (divInt - 1 + (f + divFrac) / 256) := by
      unfold tickClock; omega
    rw [hclk1, runCycles_add]
    exact hkeep _ _ (fun j => e (1 + j)) (fun j => he (1 + j)) (fun j => hnp (1 + j))
      hstepDiv (by omega) hstepF
  -- Induct on k ≥ 1 starting from tick 72
  have hiter : ∀ (m : Nat) (s : CoreState) (f : Nat) (e : Nat → CycleEnv),
      EnvContract e → (∀ t, (e t).hostPush = none) →
      s.pc = coreIdx * 256 → s.dcnt = 0 → s.halted = false → s.fault = false →
      s.divider = ⟨0, f⟩ → f < 256 → s.txFifo = [] →
      (∀ t, 0 < t → t ≤ tickClock divInt divFrac f (m + 1) →
        observedTxPin cfg (runCycles prog cfg s e t) (e t) = true) ∧
      let sE := runCycles prog cfg s e (tickClock divInt divFrac f (m + 1))
      sE.pc = coreIdx * 256 ∧ sE.dcnt = 0 ∧ sE.stalled = true ∧
      sE.halted = false ∧ sE.fault = false ∧
      sE.divider = ⟨0, tickPhase divFrac f (m + 1)⟩ ∧ sE.txFifo = [] := by
    intro m
    induction m with
    | zero =>
      intro s f e he hnp hpcs hdcs hnhs hnfs hdivs hf hem
      have hst := uart_tx_stalled_pull_drives_high coreIdx txPin divInt divFrac
        hc hp hdi1 hdi2 hdf s f e he hpcs hdcs hnhs hnfs hdivs hf hem
      have hfe := stalled_empty_preserves s f e he hnp hpcs hdcs hnhs hnfs hdivs hf hem
      exact ⟨hst.2.2.1, hst.2.2.2.1, hst.2.2.2.2.1, hst.2.2.2.2.2.2.2.1,
        hst.2.2.2.2.2.1, hst.2.2.2.2.2.2.1, hst.2.2.2.2.2.2.2.2, hfe⟩
    | succ m ihm =>
      intro s f e he hnp hpcs hdcs hnhs hnfs hdivs hf hem
      have hst := uart_tx_stalled_pull_drives_high coreIdx txPin divInt divFrac
        hc hp hdi1 hdi2 hdf s f e he hpcs hdcs hnhs hnfs hdivs hf hem
      have hfe := stalled_empty_preserves s f e he hnp hpcs hdcs hnhs hnfs hdivs hf hem
      let c1 := tickClock divInt divFrac f 1
      let f1 := tickPhase divFrac f 1
      let s1 := runCycles prog cfg s e c1
      have hrest := ihm s1 f1 (fun j => e (c1 + j)) (fun j => he (c1 + j))
        (fun j => hnp (c1 + j)) hst.2.2.2.1 hst.2.2.2.2.1 hst.2.2.2.2.2.1
        hst.2.2.2.2.2.2.1 hst.2.2.2.2.2.2.2.2 (tickPhase_lt divFrac f 1) hfe
      have hsplit : tickClock divInt divFrac f (m + 1 + 1) =
          c1 + tickClock divInt divFrac f1 (m + 1) := by
        have hm : m + 1 + 1 = 1 + (m + 1) := by omega
        rw [hm, tickClock_add]
      have hphSplit : tickPhase divFrac f (m + 1 + 1) = tickPhase divFrac f1 (m + 1) := by
        have hm : m + 1 + 1 = 1 + (m + 1) := by omega
        rw [hm, tickPhase_add]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro t ht1 ht2
        by_cases hle1 : t ≤ c1
        · exact hst.2.2.1 t ht1 hle1
        · have htShift : runCycles prog cfg s e t =
              runCycles prog cfg s1 (fun j => e (c1 + j)) (t - c1) := by
            have h := runCycles_add prog cfg s e c1 (t - c1)
            have hsum : c1 + (t - c1) = t := by omega
            rw [hsum] at h; exact h
          have henvEq : e (c1 + (t - c1)) = e t := by congr 1; omega
          rw [htShift, ← henvEq]
          exact hrest.1 (t - c1) (by omega) (by rw [hsplit] at ht2; omega)
      · rw [hsplit, runCycles_add]; exact hrest.2.1
      · rw [hsplit, runCycles_add]; exact hrest.2.2.1
      · rw [hsplit, runCycles_add]; exact hrest.2.2.2.1
      · rw [hsplit, runCycles_add]; exact hrest.2.2.2.2.1
      · rw [hsplit, runCycles_add]; exact hrest.2.2.2.2.2.1
      · rw [hsplit, hphSplit, runCycles_add]; exact hrest.2.2.2.2.2.2.1
      · rw [hsplit, runCycles_add]; exact hrest.2.2.2.2.2.2.2
  intro k hk
  obtain ⟨m, rfl⟩ : ∃ m, k = m + 1 := ⟨k - 1, by omega⟩
  let dStop := tickClock divInt divFrac f0 72
  let sStop := runCycles prog cfg s0 env dStop
  have hres := hiter m sStop (tickPhase divFrac f0 72) (fun j => env (dStop + j))
    (fun j => henv (dStop + j)) (fun j => hnoPush (dStop + j) (by omega))
    hpc72 hdc72 hh72 hf72 hdiv72 (tickPhase_lt divFrac f0 72) hempty72
  have hsplit : tickClock divInt divFrac f0 (72 + (m + 1)) =
      dStop + tickClock divInt divFrac (tickPhase divFrac f0 72) (m + 1) := by
    rw [tickClock_add]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t ht1 ht2
    have htShift : runCycles prog cfg s0 env t =
        runCycles prog cfg sStop (fun j => env (dStop + j)) (t - dStop) := by
      have h := runCycles_add prog cfg s0 env dStop (t - dStop)
      have hsum : dStop + (t - dStop) = t := by omega
      rw [hsum] at h; exact h
    have henvEq : env (dStop + (t - dStop)) = env t := by congr 1; omega
    rw [htShift, ← henvEq]
    exact hres.1 (t - dStop) (by omega) (by rw [hsplit] at ht2; omega)
  · rw [hsplit, runCycles_add]; exact hres.2.1
  · rw [hsplit, runCycles_add]; exact hres.2.2.1
  · rw [hsplit, runCycles_add]; exact hres.2.2.2.1
  · rw [hsplit, runCycles_add]; exact hres.2.2.2.2.1
  · rw [hsplit, runCycles_add]; exact hres.2.2.2.2.2.1

/-! ## Nominal 115200-Baud @ 48 MHz (`CLKDIV = 52 + 21/256`) Tightness Witnesses -/

/-- Exact tight clock bounds for `firmware/uart_tx.pasm`'s nominal divider
`CLKDIV = 52 + 21/256` (`52.083` → 115200 baud at 48 MHz):
* Every 8-tick bit window: `[416, 417]` clocks (attained at `f0 = 0` and `f0 = 255`)
* Frame `start → stop.enter` (72 ticks): `[3749, 3750]` clocks (attained at `f0 = 0` and `f0 = 255`)
* Byte + stop `start → next start` (80 ticks): `[4166, 4167]` clocks (attained at `f0 = 0` and `f0 = 255`) -/
theorem uart_tx_nominal_115200_tight_bounds :
    tickToClkMin 52 21 8 = 416 ∧ tickToClkMax 52 21 8 = 417 ∧
    tickClock 52 21 0 8 = 416 ∧ tickClock 52 21 255 8 = 417 ∧
    tickToClkMin 52 21 72 = 3749 ∧ tickToClkMax 52 21 72 = 3750 ∧
    tickClock 52 21 0 72 = 3749 ∧ tickClock 52 21 255 72 = 3750 ∧
    tickToClkMin 52 21 80 = 4166 ∧ tickToClkMax 52 21 80 = 4167 ∧
    tickClock 52 21 0 80 = 4166 ∧ tickClock 52 21 255 80 = 4167 := by
  decide

end Wirelingo
