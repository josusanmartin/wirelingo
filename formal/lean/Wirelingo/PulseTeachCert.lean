import Wirelingo.DeadlineCert

/-!
# Verified Reply-Pulse Waveform & Timing Synthesizer Checker (`PulseTeachCert`)

Machine-checked Lean 4 soundness proof for the Core 1 autonomous reply-pulse
synthesizer (`tools/pe/pulse_teach.py`).

For ANY learned sensor reply schedule `segments : List PulseSegment` (an arbitrary
sequence of `(level : Bool, width : Nat)` pulses with `1 ≤ width ≤ 65535`),
`pulse_teach.py` compiles each pulse into either:
* **Short form (`1 ≤ width ≤ 256`)**: a single instruction
  `pin REPLY, hi/lo [width - 1]` (cost `1 + (width - 1) = width` ticks).
* **Long form (`257 ≤ width ≤ 65535`)**: three instructions
  `pin REPLY, hi/lo` (1 tick), `ldi rd, width - 3` (1 tick),
  `hold: jmp rd--, hold` (`(width - 3) + 1 = width - 2` ticks; total `width` ticks).
followed by `pin REPLY, lo` at `endPc` returning the reply pin low.

`checkPulseReplyCert` inspects the **raw 32-bit assembled instruction words**
directly (without stripping or modifying the earlier request-recognition prefix),
verifying exact pin index, polarity (`hi`/`lo`), delay slot, loop register &
count, self-loop target, bank bounds, wrap non-interference, pin ownership,
divider legality, and exact fractional-divider floor/ceiling clock bounds.

The kernel-checked theorem `pulse_reply_cert_sound` proves (0 `sorry`, standard
Lean axioms only) that for **every** accepted certificate, across **all** legal
integer/fractional dividers, **all** 256 divider phases `f0 < 256`, and
**arbitrary** concurrent pin writes from other cores under `EnvContract`:
1. The total reply duration `d` satisfies `claimedMinClk ≤ d ≤ claimedMaxClk`.
2. Every individual pulse segment `k` lasts `[tickToClkMin w_k, tickToClkMax w_k]`
   clocks and holds `observedTxPin = level_k` on **every single project clock**
   `cStart < c ≤ cEnd` (glitch-free, exact pin, exact polarity).
3. At `t + d`, `endPc` executes `pin REPLY, lo` cleanly and drives
   `observedTxPin = false` on clock `t + d + 1`.
-/

namespace Wirelingo

/-! ## Pulse Reply Certificate Types & Executable Checker -/

structure PulseSegment where
  level : Bool
  width : Nat
  deriving DecidableEq, Repr

structure PulseReplyCert where
  prog : ProgramImage
  cfg : CoreConfig
  replyPin : Nat
  startPc : Nat
  endPc : Nat
  segments : List PulseSegment
  claimedTotalTicks : Nat
  claimedMinClk : Nat
  claimedMaxClk : Nat
  deriving DecidableEq, Repr

inductive PulseCertError where
  | invalidCoreIdx
  | emptyProgram
  | programTooLarge
  | invalidDivider
  | invalidPinConfig
  | sideSetMustBeDisabled
  | replyPinMismatch
  | replyPinNotOwned
  | emptySegments
  | invalidSegmentWidth (segIdx : Nat)
  | pcOutOfBounds (pc : Nat)
  | wrapInterferes (pc : Nat)
  | wrongPinInstr (segIdx pc : Nat)
  | wrongLdiInstr (segIdx pc : Nat)
  | wrongLoopInstr (segIdx pc : Nat)
  | endPcMismatch (expected actual : Nat)
  | wrongEndPinInstr (pc : Nat)
  | totalTicksMismatch
  | clockBoundTooTight
  deriving DecidableEq, Repr

def segmentsTicks : List PulseSegment → Nat
  | [] => 0
  | s :: ss => s.width + segmentsTicks ss

def segmentStartTicks (segs : List PulseSegment) (k : Nat) : Nat :=
  segmentsTicks (segs.take k)

def segmentEndTicks (segs : List PulseSegment) (k : Nat) : Nat :=
  segmentsTicks (segs.take (k + 1))

theorem segmentsTicks_append (a b : List PulseSegment) :
    segmentsTicks (a ++ b) = segmentsTicks a + segmentsTicks b := by
  induction a with
  | nil => simp [segmentsTicks]
  | cons x xs ih =>
    simp only [List.cons_append, segmentsTicks, ih]
    omega

theorem segmentStartTicks_zero (segs : List PulseSegment) :
    segmentStartTicks segs 0 = 0 := by
  simp [segmentStartTicks, segmentsTicks]

theorem segmentEndTicks_eq_add (segs : List PulseSegment) (k : Nat) (hk : k < segs.length) :
    segmentEndTicks segs k = segmentStartTicks segs k + segs[k].width := by
  induction segs generalizing k with
  | nil => simp at hk
  | cons s ss ih =>
    cases k with
    | zero =>
      simp [segmentStartTicks, segmentEndTicks, segmentsTicks]
    | succ k =>
      simp only [segmentStartTicks, segmentEndTicks, List.take_succ_cons, segmentsTicks,
        List.getElem_cons_succ]
      have hsub := ih k (by simpa using hk)
      unfold segmentStartTicks segmentEndTicks at hsub
      omega

theorem segmentStartTicks_le_total (segs : List PulseSegment) (k : Nat) :
    segmentStartTicks segs k ≤ segmentsTicks segs := by
  induction segs generalizing k with
  | nil => simp [segmentStartTicks, segmentsTicks]
  | cons s ss ih =>
    cases k with
    | zero => simp [segmentStartTicks, segmentsTicks]
    | succ k =>
      simp only [segmentStartTicks, List.take_succ_cons, segmentsTicks]
      have := ih k
      unfold segmentStartTicks at this
      omega

theorem segmentEndTicks_le_total (segs : List PulseSegment) (k : Nat) :
    segmentEndTicks segs k ≤ segmentsTicks segs :=
  segmentStartTicks_le_total segs (k + 1)

def guardPulse {α : Type} (b : Bool) (e : PulseCertError) (k : Except PulseCertError α) :
    Except PulseCertError α :=
  if b then k else .error e

private theorem guardPulse_ok {α : Type} {b : Bool} {e : PulseCertError}
    {k : Except PulseCertError α} {v : α}
    (h : guardPulse b e k = .ok v) : b = true ∧ k = .ok v := by
  unfold guardPulse at h
  cases hb : b with
  | false => rw [hb] at h; cases h
  | true => rw [hb] at h; exact ⟨rfl, h⟩

def checkPulseSegment (prog : ProgramImage) (replyPin segIdx pc : Nat) (seg : PulseSegment) :
    Except PulseCertError Nat :=
  let base := prog.base
  let wantAct := if seg.level then 1 else 0
  guardPulse (decide (1 ≤ seg.width) && decide (seg.width ≤ 65535)) (.invalidSegmentWidth segIdx) <|
  if seg.width ≤ 256 then
    guardPulse (decide (base ≤ pc) && decide (pc + 1 < base + prog.words.length)) (.pcOutOfBounds pc) <|
    guardPulse (pc != prog.wrapTop) (.wrapInterferes pc) <|
    guardPulse (decodeWord (prog.fetch pc) == .pin replyPin wantAct (seg.width - 1)) (.wrongPinInstr segIdx pc) <|
    .ok (pc + 1)
  else
    guardPulse (decide (base ≤ pc) && decide (pc + 3 < base + prog.words.length)) (.pcOutOfBounds pc) <|
    guardPulse (pc != prog.wrapTop) (.wrapInterferes pc) <|
    guardPulse ((pc + 1) != prog.wrapTop) (.wrapInterferes (pc + 1)) <|
    guardPulse ((pc + 2) != prog.wrapTop) (.wrapInterferes (pc + 2)) <|
    guardPulse (decodeWord (prog.fetch pc) == .pin replyPin wantAct 0) (.wrongPinInstr segIdx pc) <|
    match decodeWord (prog.fetch (pc + 1)) with
    | .ldi rd imm sd =>
      guardPulse (imm == seg.width - 3 && sd == 0) (.wrongLdiInstr segIdx (pc + 1)) <|
      guardPulse (decodeWord (prog.fetch (pc + 2)) == .jmp (.regDec rd) (pc + 2) 0)
        (.wrongLoopInstr segIdx (pc + 2)) <|
      .ok (pc + 3)
    | _ => .error (.wrongLdiInstr segIdx (pc + 1))

def checkPulseSegments (prog : ProgramImage) (replyPin : Nat) :
    Nat → Nat → List PulseSegment → Except PulseCertError Nat
  | _, pc, [] => .ok pc
  | segIdx, pc, seg :: rest =>
    match checkPulseSegment prog replyPin segIdx pc seg with
    | .error e => .error e
    | .ok nextPc => checkPulseSegments prog replyPin (segIdx + 1) nextPc rest

def isPinLoOn (pin : Nat) : DecodedInstr → Bool
  | .pin p 0 _ => p == pin
  | _ => false

/-- Complete executable Lean 4 certificate checker for `pulse_teach` reply-pulse
synthesized firmware. -/
def checkPulseReplyCert (cert : PulseReplyCert) : Except PulseCertError Unit :=
  let p := cert.prog
  let c := cert.cfg
  let base := p.base
  guardPulse (decide (p.coreIdx < 4)) .invalidCoreIdx <|
  guardPulse (!p.words.isEmpty) .emptyProgram <|
  guardPulse (decide (p.words.length ≤ 256)) .programTooLarge <|
  guardPulse (decide (1 ≤ c.divInt) && decide (c.divInt < 65536) && decide (c.divFrac < 256))
    .invalidDivider <|
  guardPulse (decide (cert.replyPin < 32) && decide (c.txPin < 32)) .invalidPinConfig <|
  guardPulse (c.sideCount == 0 && !c.sideOpt && !c.sidePindir) .sideSetMustBeDisabled <|
  guardPulse (c.txPin == cert.replyPin) .replyPinMismatch <|
  guardPulse (ownerAt c.ownerLo c.ownerHi cert.replyPin == p.coreIdx) .replyPinNotOwned <|
  guardPulse (!cert.segments.isEmpty) .emptySegments <|
  match checkPulseSegments p cert.replyPin 0 cert.startPc cert.segments with
  | .error e => .error e
  | .ok finalPc =>
    guardPulse (finalPc == cert.endPc) (.endPcMismatch cert.endPc finalPc) <|
    guardPulse (decide (base ≤ cert.endPc) && decide (cert.endPc < base + p.words.length))
      (.pcOutOfBounds cert.endPc) <|
    guardPulse (isPinLoOn cert.replyPin (decodeWord (p.fetch cert.endPc)))
      (.wrongEndPinInstr cert.endPc) <|
    let total := segmentsTicks cert.segments
    guardPulse (cert.claimedTotalTicks == total) .totalTicksMismatch <|
    let minClk := tickToClkMin c.divInt c.divFrac total
    let maxClk := tickToClkMax c.divInt c.divFrac total
    guardPulse (decide (cert.claimedMinClk ≤ minClk) && decide (maxClk ≤ cert.claimedMaxClk))
      .clockBoundTooTight <|
    .ok ()

/-! ## Single-Instruction Pin & Loop Operational Lemmas -/

private theorem sideEffect_zero_count (cfg : CoreConfig) (sd : Nat) (ex comp : Bool)
    (hsc : cfg.sideCount = 0) :
    sideEffect (coreSideConfig cfg sd) ex comp = ⟨0, 0, 0, 0⟩ := by
  simp [sideEffect, coreSideConfig, sideCount, hsc]

private theorem instrDelay_no_side (cfg : CoreConfig) (i : DecodedInstr)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false) :
    instrDelay cfg i = instrSd i % 256 := by
  simp [instrDelay, coreSideConfig, sideDelay, sideDelayBits, sideCount, hsc, hso]

private theorem ownerWordBit_zero (p : Nat) : ownerWordBit 0 p = false := by
  simp [ownerWordBit]

theorem pin_instr_sets_txPin (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv) (henv : EnvContractStep env)
    (_hidx : prog.coreIdx < 4)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0)
    (hcnt0 : s.divider.cnt = 0) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hbank : s.pc / 256 = prog.coreIdx)
    (level : Bool) (sd : Nat)
    (hdec : decodeWord (prog.fetch s.pc) = .pin cfg.txPin (if level then 1 else 0) sd) :
    ownerWordBit (stepCycle prog cfg s env).pinOut cfg.txPin = level := by
  rcases henv with ⟨hrst, hen, hres, _, _, _, hpout, _, _⟩
  have hmod32 : cfg.txPin % 32 = cfg.txPin := Nat.mod_eq_of_lt htx
  cases level with
  | false =>
    simp only [Bool.false_eq_true, ↓reduceIte] at hdec
    simp only [stepCycle, evalCycle, hrst, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      hres, hen, hcnt0, beq_self_eq_true, hnh, hnf, Bool.not_false, hdc, hbank,
      Bool.true_and, Bool.and_true, hdec, evalInstr, hpout]
    rw [ownerWordBit_ownerWord _ _ _ _ cfg.txPin htx, hown]
    rw [owner_selected_update]
    · simp only [beq_self_eq_true, ↓reduceIte, combineWrites, sideEffect_zero_count cfg _ true true hsc]
      rw [ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_zero]
      rfl
    · simp only [beq_self_eq_true, ↓reduceIte, combineWrites, sideEffect_zero_count cfg _ true true hsc]
      rw [ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_zero]
      simp [hmod32]
  | true =>
    simp only [↓reduceIte] at hdec
    simp only [stepCycle, evalCycle, hrst, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      hres, hen, hcnt0, beq_self_eq_true, hnh, hnf, Bool.not_false, hdc, hbank,
      Bool.true_and, Bool.and_true, hdec, evalInstr, hpout]
    rw [ownerWordBit_ownerWord _ _ _ _ cfg.txPin htx, hown]
    rw [owner_selected_update]
    · simp only [beq_self_eq_true, ↓reduceIte, combineWrites, sideEffect_zero_count cfg _ true true hsc]
      rw [ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_zero]
      simp only [Bool.false_eq_true, ↓reduceIte]
      rw [ownerWordBit_maskWord _ cfg.txPin htx]
      simp [hmod32]
    · simp only [beq_self_eq_true, ↓reduceIte, combineWrites, sideEffect_zero_count cfg _ true true hsc]
      rw [ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_maskWord _ cfg.txPin htx, ownerWordBit_zero]
      simp [hmod32]

theorem no_pin_instr_preserves_txPin (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv) (henv : EnvContractStep env)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0)
    (hcnt0 : s.divider.cnt = 0) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hbank : s.pc / 256 = prog.coreIdx)
    (hcomp : (evalInstr cfg s (decodeWord (prog.fetch s.pc))).complete = true)
    (hmw : (evalInstr cfg s (decodeWord (prog.fetch s.pc))).mainWrites = ⟨0, 0, 0, 0⟩) :
    ownerWordBit (stepCycle prog cfg s env).pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
  rcases henv with ⟨hrst, hen, hres, _, _, _, hpout, _, _⟩
  simp only [stepCycle, evalCycle, hrst, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    hres, hen, hcnt0, beq_self_eq_true, hnh, hnf, Bool.not_false, hdc, hbank,
    Bool.true_and, Bool.and_true, hcomp, hmw, hpout]
  rw [ownerWordBit_ownerWord _ _ _ _ cfg.txPin htx, hown]
  apply owner_no_write_retains
  simp only [beq_self_eq_true, ↓reduceIte, combineWrites, sideEffect_zero_count cfg _ true true hsc]
  rw [ownerWordBit_maskWord _ cfg.txPin htx]
  simp [ownerWordBit_zero]

private theorem readReg_eq_of_fields {s1 s2 : CoreState}
    (h0 : s1.r0 = s2.r0) (h1 : s1.r1 = s2.r1) (h2 : s1.r2 = s2.r2) (h3 : s1.r3 = s2.r3)
    (rd : Fin 4) : readReg s1 rd = readReg s2 rd := by
  rcases rd with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ => exact h0
  | 1, _ => exact h1
  | 2, _ => exact h2
  | 3, _ => exact h3

private theorem hregs_writeReg (s : CoreState)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536)
    (rd : Fin 4) (val : Nat) :
    (writeReg s rd val).r0 < 65536 ∧ (writeReg s rd val).r1 < 65536 ∧
    (writeReg s rd val).r2 < 65536 ∧ (writeReg s rd val).r3 < 65536 := by
  rcases rd with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ => exact ⟨Nat.mod_lt _ (by decide), hregs.2.1, hregs.2.2.1, hregs.2.2.2⟩
  | 1, _ => exact ⟨hregs.1, Nat.mod_lt _ (by decide), hregs.2.2.1, hregs.2.2.2⟩
  | 2, _ => exact ⟨hregs.1, hregs.2.1, Nat.mod_lt _ (by decide), hregs.2.2.2⟩
  | 3, _ => exact ⟨hregs.1, hregs.2.1, hregs.2.2.1, Nat.mod_lt _ (by decide)⟩

/-- Single iteration of a zero-delay self-loop `pc: jmp rd--, pc` (factored out
of the induction so the Lean kernel checks `jmp_regDec_self_loop_run` in O(1)
proof depth). -/
private theorem jmp_regDec_self_loop_step (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false)
    (pc : Nat) (rd : Fin 4)
    (hbank : pc / 256 = prog.coreIdx)
    (hpcLt : pc + 1 < 1024)
    (hwrap : pc ≠ prog.wrapTop)
    (hdec : decodeWord (prog.fetch pc) = .jmp (.regDec rd) pc 0)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv)
    (hpc : s.pc = pc) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536) :
    let d1 := tickClock cfg.divInt cfg.divFrac f0 1
    (∀ c, c ≤ d1 →
      ownerWordBit (runCycles prog cfg s env c).pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin) ∧
    let s1 := runCycles prog cfg s env d1
    s1.pc = (if readReg s rd == 0 then pc + 1 else pc) ∧
    readReg s1 rd = (readReg s rd + 65535) % 65536 ∧
    s1.dcnt = 0 ∧ s1.halted = false ∧ s1.fault = false ∧
    s1.divider = ⟨0, tickPhase cfg.divFrac f0 1⟩ ∧
    s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 := by
  have hdecS : decodeWord (prog.fetch s.pc) = .jmp (.regDec rd) pc 0 := by rw [hpc]; exact hdec
  have hbankS : s.pc / 256 = prog.coreIdx := by rw [hpc]; exact hbank
  have hdel : instrDelay cfg (decodeWord (prog.fetch s.pc)) = 0 := by
    rw [hdecS, instrDelay_no_side cfg _ hsc hso]; rfl
  have hrun := complete_instr_plus_delay prog cfg s env henv hdivInt hdivFrac htx hown hidx
    f0 hdiv hf0 hdc hnh hnf hbankS (by simp [hdecS, evalInstr]) (by simp [hdecS, evalInstr])
  rcases hrun with ⟨_, _, hBet, hEndPc, hEndR0, hEndR1, hEndR2, hEndR3, _, _, hEndDc, hEndH, hEndF, _, hEndDiv, hEndPin⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, _, _, _⟩
  have hpcSeqEq : pcSeq prog s.pc = pc + 1 := by
    unfold pcSeq
    rw [hpc, if_neg (by simp [hwrap])]
    exact Nat.mod_eq_of_lt hpcLt
  have hpcMod : pc % 1024 = pc := Nat.mod_eq_of_lt (by omega)
  have hs1Pc : (stepCycle prog cfg s (env 0)).pc = (if readReg s rd == 0 then pc + 1 else pc) := by
    by_cases hrz : readReg s rd = 0
    · simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS,
        hdecS, evalInstr, hrz, hpcw0, hpcSeqEq]
    · have hnz : (readReg s rd != 0) = true := by simp; omega
      have hzf : (readReg s rd == 0) = false := by simp; omega
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS,
        hdecS, evalInstr, hnz, hzf, hpcw0, hpcMod]
  have hs1Pin : ownerWordBit (stepCycle prog cfg s (env 0)).pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin :=
    no_pin_instr_preserves_txPin prog cfg s (env 0) (henv 0) htx hown hsc hcnt0 hdc hnh hnf hbankS
      (by simp [hdecS, evalInstr]) (by simp [hdecS, evalInstr])
  have hs1Regs : (stepCycle prog cfg s (env 0)).r0 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r1 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r2 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r3 < 65536 := by
    have hw := hregs_writeReg s hregs rd ((readReg s rd + 65535) % 65536)
    simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS,
      hdecS, evalInstr] using hw
  have hs1Rd : readReg (stepCycle prog cfg s (env 0)) rd = (readReg s rd + 65535) % 65536 := by
    have h0 : (stepCycle prog cfg s (env 0)).r0 = (writeReg s rd ((readReg s rd + 65535) % 65536)).r0 := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS, hdecS, evalInstr]
    have h1 : (stepCycle prog cfg s (env 0)).r1 = (writeReg s rd ((readReg s rd + 65535) % 65536)).r1 := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS, hdecS, evalInstr]
    have h2 : (stepCycle prog cfg s (env 0)).r2 = (writeReg s rd ((readReg s rd + 65535) % 65536)).r2 := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS, hdecS, evalInstr]
    have h3 : (stepCycle prog cfg s (env 0)).r3 = (writeReg s rd ((readReg s rd + 65535) % 65536)).r3 := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS, hdecS, evalInstr]
    rw [readReg_eq_of_fields h0 h1 h2 h3 rd, readReg_writeReg_self, Nat.mod_eq_of_lt (Nat.mod_lt _ (by decide))]
  have hclkEq : 1 + instrDelay cfg (decodeWord (prog.fetch s.pc)) = 1 := by rw [hdel]
  rw [hclkEq] at hBet hEndPc hEndR0 hEndR1 hEndR2 hEndR3 hEndDc hEndH hEndF hEndDiv hEndPin
  have hEndRd : readReg (runCycles prog cfg s env (tickClock cfg.divInt cfg.divFrac f0 1)) rd =
      (readReg s rd + 65535) % 65536 := by
    rw [readReg_eq_of_fields hEndR0 hEndR1 hEndR2 hEndR3 rd, hs1Rd]
  refine ⟨?_, hEndPc.trans hs1Pc, hEndRd, hEndDc, hEndH, hEndF, hEndDiv,
    hEndR0.symm ▸ hs1Regs.1, hEndR1.symm ▸ hs1Regs.2.1,
    hEndR2.symm ▸ hs1Regs.2.2.1, hEndR3.symm ▸ hs1Regs.2.2.2⟩
  intro c hc
  by_cases hc0 : c = 0
  · subst hc0; rfl
  · by_cases hclt : c < tickClock cfg.divInt cfg.divFrac f0 1
    · exact (hBet c (by omega) hclt).2.2.trans hs1Pin
    · have hceq : c = tickClock cfg.divInt cfg.divFrac f0 1 := by omega
      subst hceq; exact hEndPin.trans hs1Pin

/-- Exact execution of a zero-delay self-loop `pc: jmp rd--, pc` starting with
`readReg s rd = n` (`n < 65536`). Takes **exact** `n + 1` ticks, terminates at
`pc + 1`, and preserves `ownerWordBit pinOut cfg.txPin` on every single clock! -/
theorem jmp_regDec_self_loop_run (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false)
    (pc : Nat) (rd : Fin 4)
    (hbank : pc / 256 = prog.coreIdx)
    (hpcLt : pc + 1 < 1024)
    (hwrap : pc ≠ prog.wrapTop)
    (hdec : decodeWord (prog.fetch pc) = .jmp (.regDec rd) pc 0) :
    ∀ (n : Nat) (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv),
      n < 65536 →
      s.pc = pc → readReg s rd = n →
      s.divider = ⟨0, f0⟩ → f0 < 256 →
      s.dcnt = 0 → s.halted = false → s.fault = false →
      EnvContract env →
      s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536 →
      let clk := tickClock cfg.divInt cfg.divFrac f0 (n + 1)
      (∀ c, c ≤ clk →
        ownerWordBit (runCycles prog cfg s env c).pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin) ∧
      let sEnd := runCycles prog cfg s env clk
      sEnd.pc = pc + 1 ∧
      sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
      sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 (n + 1)⟩ ∧
      sEnd.r0 < 65536 ∧ sEnd.r1 < 65536 ∧ sEnd.r2 < 65536 ∧ sEnd.r3 < 65536 := by
  intro n
  induction n with
  | zero =>
    intro s f0 env _ hpc hrv hdiv hf0 hdc hnh hnf henv hregs
    have hst := jmp_regDec_self_loop_step prog cfg hidx hdivInt hdivFrac htx hown hsc hso
      pc rd hbank hpcLt hwrap hdec s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
    rcases hst with ⟨hPin, hPc, _, hDc, hH, hF, hDiv, hR0, hR1, hR2, hR3⟩
    have hPc' : (runCycles prog cfg s env (tickClock cfg.divInt cfg.divFrac f0 1)).pc = pc + 1 := by
      simpa [hrv] using hPc
    exact ⟨hPin, hPc', hDc, hH, hF, hDiv, hR0, hR1, hR2, hR3⟩
  | succ n ih =>
    intro s f0 env hnLt hpc hrv hdiv hf0 hdc hnh hnf henv hregs
    have hst := jmp_regDec_self_loop_step prog cfg hidx hdivInt hdivFrac htx hown hsc hso
      pc rd hbank hpcLt hwrap hdec s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
    rcases hst with ⟨hPin1, hPc1, hRd1, hDc1, hH1, hF1, hDiv1, hR0_1, hR1_1, hR2_1, hR3_1⟩
    let d1 := tickClock cfg.divInt cfg.divFrac f0 1
    let f1 := tickPhase cfg.divFrac f0 1
    let s1 := runCycles prog cfg s env d1
    have hPc1' : s1.pc = pc := by simpa [hrv] using hPc1
    have hRd1' : readReg s1 rd = n := by
      change readReg (runCycles prog cfg s env (tickClock cfg.divInt cfg.divFrac f0 1)) rd = n
      rw [hRd1, hrv]; omega
    have hih := ih s1 f1 (fun k => env (d1 + k)) (by omega) hPc1' hRd1' hDiv1
      (tickPhase_lt cfg.divFrac f0 1) hDc1 hH1 hF1 (fun k => henv (d1 + k))
      ⟨hR0_1, hR1_1, hR2_1, hR3_1⟩
    rcases hih with ⟨hihPin, hihPc, hihDc, hihH, hihF, hihDiv, hihR0, hihR1, hihR2, hihR3⟩
    have haddTicks : n + 1 + 1 = 1 + (n + 1) := by omega
    have hclkSplit : tickClock cfg.divInt cfg.divFrac f0 (n + 1 + 1) =
        d1 + tickClock cfg.divInt cfg.divFrac f1 (n + 1) := by
      rw [haddTicks, tickClock_add]
    have hphSplit : tickPhase cfg.divFrac f0 (n + 1 + 1) = tickPhase cfg.divFrac f1 (n + 1) := by
      rw [haddTicks, tickPhase_add]
    have hs1PinEq : ownerWordBit s1.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin :=
      hPin1 d1 (Nat.le_refl d1)
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro c hc
      rw [hclkSplit] at hc
      by_cases hclt : c ≤ d1
      · exact hPin1 c hclt
      · have hrunEq : runCycles prog cfg s env c =
            runCycles prog cfg s1 (fun k => env (d1 + k)) (c - d1) := by
          have h := runCycles_add prog cfg s env d1 (c - d1)
          have hsum : d1 + (c - d1) = c := by omega
          rw [hsum] at h; exact h
        rw [hrunEq, hihPin (c - d1) (by omega), hs1PinEq]
    · rw [hclkSplit, runCycles_add]; exact hihPc
    · rw [hclkSplit, runCycles_add]; exact hihDc
    · rw [hclkSplit, runCycles_add]; exact hihH
    · rw [hclkSplit, runCycles_add]; exact hihF
    · rw [hclkSplit, hphSplit, runCycles_add]; exact hihDiv
    · rw [hclkSplit, runCycles_add]; exact hihR0
    · rw [hclkSplit, runCycles_add]; exact hihR1
    · rw [hclkSplit, runCycles_add]; exact hihR2
    · rw [hclkSplit, runCycles_add]; exact hihR3

/-! ## Short & Long Segment Soundness Theorems -/

theorem pulse_short_segment_sound (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4) (hlen : prog.words.length ≤ 256)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false)
    (pc width : Nat) (level : Bool)
    (hw1 : 1 ≤ width) (hw2 : width ≤ 256)
    (hlo : prog.base ≤ pc) (hhi : pc + 1 < prog.base + prog.words.length)
    (hwrap : pc ≠ prog.wrapTop)
    (hdec : decodeWord (prog.fetch pc) = .pin cfg.txPin (if level then 1 else 0) (width - 1))
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv)
    (hpc : s.pc = pc) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536) :
    let clk := tickClock cfg.divInt cfg.divFrac f0 width
    (∀ c, 0 < c → c ≤ clk →
      observedTxPin cfg (runCycles prog cfg s env c) (env c) = level) ∧
    let sEnd := runCycles prog cfg s env clk
    sEnd.pc = pc + 1 ∧
    sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
    sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 width⟩ ∧
    sEnd.r0 < 65536 ∧ sEnd.r1 < 65536 ∧ sEnd.r2 < 65536 ∧ sEnd.r3 < 65536 := by
  have hbank : pc / 256 = prog.coreIdx := by unfold ProgramImage.base at hlo hhi; omega
  have hbankS : s.pc / 256 = prog.coreIdx := by rw [hpc]; exact hbank
  have hdecS : decodeWord (prog.fetch s.pc) = .pin cfg.txPin (if level then 1 else 0) (width - 1) := by
    rw [hpc]; exact hdec
  have hdel : instrDelay cfg (decodeWord (prog.fetch s.pc)) = width - 1 := by
    rw [hdecS, instrDelay_no_side cfg _ hsc hso]
    simp only [instrSd]
    exact Nat.mod_eq_of_lt (by omega)
  have hrun := complete_instr_plus_delay prog cfg s env henv hdivInt hdivFrac htx hown hidx
    f0 hdiv hf0 hdc hnh hnf hbankS (by simp [hdecS, evalInstr]) (by simp [hdecS, evalInstr])
  rcases hrun with ⟨_, _, hBet, hEndPc, hEndR0, hEndR1, hEndR2, hEndR3, _, _, hEndDc, hEndH, hEndF, _, hEndDiv, hEndPin⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, _, _, _⟩
  have hpcLt : pc + 1 < 1024 := by unfold ProgramImage.base at hlo hhi; omega
  have hpcSeqEq : pcSeq prog s.pc = pc + 1 := by
    unfold pcSeq
    rw [hpc, if_neg (by simp [hwrap])]
    exact Nat.mod_eq_of_lt hpcLt
  have hs1Pc : (stepCycle prog cfg s (env 0)).pc = pc + 1 := by
    simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS,
      hdecS, evalInstr, hpcw0, hpcSeqEq]
  have hs1Pin : ownerWordBit (stepCycle prog cfg s (env 0)).pinOut cfg.txPin = level :=
    pin_instr_sets_txPin prog cfg s (env 0) (henv 0) hidx htx hown hsc hcnt0 hdc hnh hnf hbankS level (width - 1) hdecS
  have hs1Regs : (stepCycle prog cfg s (env 0)).r0 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r1 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r2 < 65536 ∧
      (stepCycle prog cfg s (env 0)).r3 < 65536 := by
    simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankS,
      hdecS, evalInstr] using hregs
  have hclkEq : 1 + instrDelay cfg (decodeWord (prog.fetch s.pc)) = width := by rw [hdel]; omega
  rw [hclkEq] at hBet hEndPc hEndR0 hEndR1 hEndR2 hEndR3 hEndDc hEndH hEndF hEndDiv hEndPin
  refine ⟨?_, hEndPc.trans hs1Pc, hEndDc, hEndH, hEndF, hEndDiv,
    hEndR0.symm ▸ hs1Regs.1, hEndR1.symm ▸ hs1Regs.2.1,
    hEndR2.symm ▸ hs1Regs.2.2.1, hEndR3.symm ▸ hs1Regs.2.2.2⟩
  intro c hcPos hcLe
  rcases henv c with ⟨_, _, _, _, _, _, _, hlm, hod⟩
  unfold observedTxPin
  simp only [hlm, hod, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
  by_cases hclt : c < tickClock cfg.divInt cfg.divFrac f0 width
  · exact (hBet c hcPos hclt).2.2.trans hs1Pin
  · have hceq : c = tickClock cfg.divInt cfg.divFrac f0 width := by omega
    subst hceq; exact hEndPin.trans hs1Pin

theorem pulse_long_segment_sound (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4) (hlen : prog.words.length ≤ 256)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false)
    (pc width : Nat) (level : Bool) (rd : Fin 4)
    (hw1 : 257 ≤ width) (hw2 : width ≤ 65535)
    (hlo : prog.base ≤ pc) (hhi : pc + 3 < prog.base + prog.words.length)
    (hwrap0 : pc ≠ prog.wrapTop) (hwrap1 : pc + 1 ≠ prog.wrapTop) (hwrap2 : pc + 2 ≠ prog.wrapTop)
    (hdec0 : decodeWord (prog.fetch pc) = .pin cfg.txPin (if level then 1 else 0) 0)
    (hdec1 : decodeWord (prog.fetch (pc + 1)) = .ldi rd (width - 3) 0)
    (hdec2 : decodeWord (prog.fetch (pc + 2)) = .jmp (.regDec rd) (pc + 2) 0)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv)
    (hpc : s.pc = pc) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536) :
    let clk := tickClock cfg.divInt cfg.divFrac f0 width
    (∀ c, 0 < c → c ≤ clk →
      observedTxPin cfg (runCycles prog cfg s env c) (env c) = level) ∧
    let sEnd := runCycles prog cfg s env clk
    sEnd.pc = pc + 3 ∧
    sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
    sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 width⟩ ∧
    sEnd.r0 < 65536 ∧ sEnd.r1 < 65536 ∧ sEnd.r2 < 65536 ∧ sEnd.r3 < 65536 := by
  -- Step 1: `pin REPLY, hi/lo` (1 tick)
  have hseg1 := pulse_short_segment_sound prog cfg hidx hlen hdivInt hdivFrac htx hown hsc hso
    pc 1 level (by omega) (by omega) hlo (by omega) hwrap0 hdec0 s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
  rcases hseg1 with ⟨hPin1, hPc1, hDc1, hH1, hF1, hDiv1, hR0_1, hR1_1, hR2_1, hR3_1⟩
  let d1 := tickClock cfg.divInt cfg.divFrac f0 1
  let f1 := tickPhase cfg.divFrac f0 1
  let s1 := runCycles prog cfg s env d1
  have hd1Pos : 0 < d1 := by
    have := tickClock_strictMono cfg.divInt cfg.divFrac f0 0 1 hdivInt.1 (by omega)
    rw [tickClock_zero _ _ _ hf0] at this; exact this
  have hs1Pin : ownerWordBit s1.pinOut cfg.txPin = level := by
    have hobs := hPin1 d1 hd1Pos (Nat.le_refl d1)
    rcases henv d1 with ⟨_, _, _, _, _, _, _, hlm, hod⟩
    unfold observedTxPin at hobs
    simpa [hlm, hod] using hobs
  -- Step 2: `ldi rd, width - 3` (1 tick)
  have hbank1 : (pc + 1) / 256 = prog.coreIdx := by unfold ProgramImage.base at hlo hhi; omega
  have hbankS1 : s1.pc / 256 = prog.coreIdx := by rw [hPc1]; exact hbank1
  have hdecS1 : decodeWord (prog.fetch s1.pc) = .ldi rd (width - 3) 0 := by rw [hPc1]; exact hdec1
  have hdel1 : instrDelay cfg (decodeWord (prog.fetch s1.pc)) = 0 := by
    rw [hdecS1, instrDelay_no_side cfg _ hsc hso]; rfl
  have hrun2 := complete_instr_plus_delay prog cfg s1 (fun k => env (d1 + k)) (fun k => henv (d1 + k))
    hdivInt hdivFrac htx hown hidx f1 hDiv1 (tickPhase_lt cfg.divFrac f0 1) hDc1 hH1 hF1 hbankS1
    (by simp [hdecS1, evalInstr]) (by simp [hdecS1, evalInstr])
  rcases hrun2 with ⟨_, _, hBet2, hEndPc2, hEndR0_2, hEndR1_2, hEndR2_2, hEndR3_2, _, _, hEndDc2, hEndH2, hEndF2, _, hEndDiv2, hEndPin2⟩
  have hcnt1 : s1.divider.cnt = 0 := by rw [hDiv1]
  have hH1' : s1.halted = false := hH1
  have hF1' : s1.fault = false := hF1
  have hDc1' : s1.dcnt = 0 := hDc1
  rcases henv d1 with ⟨hrst1, hen1, hres1, hpcw1, _, _, _, _, _⟩
  have hpc1Lt : pc + 2 < 1024 := by unfold ProgramImage.base at hlo hhi; omega
  have hpcSeq1 : pcSeq prog s1.pc = pc + 2 := by
    unfold pcSeq
    rw [hPc1, if_neg (by simp [hwrap1])]
    exact Nat.mod_eq_of_lt hpc1Lt
  have hs2StepPc : (stepCycle prog cfg s1 (env d1)).pc = pc + 2 := by
    simp [stepCycle, evalCycle, hrst1, hres1, hen1, hcnt1, hH1', hF1', hDc1', hbankS1,
      hdecS1, evalInstr, hpcw1, hpcSeq1]
  have hs2StepPin : ownerWordBit (stepCycle prog cfg s1 (env d1)).pinOut cfg.txPin = level := by
    have h := no_pin_instr_preserves_txPin prog cfg s1 (env d1) (henv d1) htx hown hsc hcnt1 hDc1' hH1' hF1' hbankS1
      (by simp [hdecS1, evalInstr]) (by simp [hdecS1, evalInstr])
    exact h.trans hs1Pin
  have hs2StepRegs : (stepCycle prog cfg s1 (env d1)).r0 < 65536 ∧
      (stepCycle prog cfg s1 (env d1)).r1 < 65536 ∧
      (stepCycle prog cfg s1 (env d1)).r2 < 65536 ∧
      (stepCycle prog cfg s1 (env d1)).r3 < 65536 := by
    have hw := hregs_writeReg s1 ⟨hR0_1, hR1_1, hR2_1, hR3_1⟩ rd ((width - 3) % 65536)
    simpa [stepCycle, evalCycle, hrst1, hres1, hen1, hcnt1, hH1', hF1', hDc1', hbankS1,
      hdecS1, evalInstr] using hw
  have hs2StepRd : readReg (stepCycle prog cfg s1 (env d1)) rd = width - 3 := by
    have hwr : readReg (stepCycle prog cfg s1 (env d1)) rd = readReg (writeReg s1 rd ((width - 3) % 65536)) rd := by
      rcases rd with ⟨rv, hrvFin⟩
      match rv, hrvFin with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst1, hres1, hen1, hcnt1, hH1', hF1', hDc1', hbankS1,
          hdecS1, evalInstr]
    rw [hwr, readReg_writeReg_self, Nat.mod_eq_of_lt (by omega), Nat.mod_eq_of_lt (by omega)]
  have hclk2Eq : 1 + instrDelay cfg (decodeWord (prog.fetch s1.pc)) = 1 := by rw [hdel1]
  rw [hclk2Eq] at hBet2 hEndPc2 hEndR0_2 hEndR1_2 hEndR2_2 hEndR3_2 hEndDc2 hEndH2 hEndF2 hEndDiv2 hEndPin2
  let d2 := tickClock cfg.divInt cfg.divFrac f1 1
  let f2 := tickPhase cfg.divFrac f1 1
  let s2 := runCycles prog cfg s1 (fun k => env (d1 + k)) d2
  have hs2Rd : readReg s2 rd = width - 3 := by
    have heq : readReg s2 rd = readReg (stepCycle prog cfg s1 (env d1)) rd := by
      rcases rd with ⟨rv, hrvFin⟩
      match rv, hrvFin with
      | 0, _ => exact hEndR0_2
      | 1, _ => exact hEndR1_2
      | 2, _ => exact hEndR2_2
      | 3, _ => exact hEndR3_2
    rw [heq, hs2StepRd]
  have hs2Pin : ownerWordBit s2.pinOut cfg.txPin = level := hEndPin2.trans hs2StepPin
  -- Step 3: `jmp rd--, pc + 2` (`(width - 3) + 1 = width - 2` ticks)
  have hbank2 : (pc + 2) / 256 = prog.coreIdx := by unfold ProgramImage.base at hlo hhi; omega
  have hpc2Lt : (pc + 2) + 1 < 1024 := by unfold ProgramImage.base at hlo hhi; omega
  have hloop := jmp_regDec_self_loop_run prog cfg hidx hdivInt hdivFrac htx hown hsc hso
    (pc + 2) rd hbank2 hpc2Lt hwrap2 hdec2 (width - 3) s2 f2 (fun k => env (d1 + d2 + k))
    (by omega) (hEndPc2.trans hs2StepPc) hs2Rd hEndDiv2 (tickPhase_lt cfg.divFrac f1 1)
    hEndDc2 hEndH2 hEndF2 (fun k => henv (d1 + d2 + k))
    ⟨hEndR0_2.symm ▸ hs2StepRegs.1, hEndR1_2.symm ▸ hs2StepRegs.2.1,
     hEndR2_2.symm ▸ hs2StepRegs.2.2.1, hEndR3_2.symm ▸ hs2StepRegs.2.2.2⟩
  rcases hloop with ⟨hLoopPin, hLoopPc, hLoopDc, hLoopH, hLoopF, hLoopDiv, hLoopR0, hLoopR1, hLoopR2, hLoopR3⟩
  let d3 := tickClock cfg.divInt cfg.divFrac f2 ((width - 3) + 1)
  have hwSplit : width = 1 + (1 + ((width - 3) + 1)) := by omega
  have hclkSplit : tickClock cfg.divInt cfg.divFrac f0 width = d1 + d2 + d3 := by
    conv => lhs; rw [hwSplit]
    rw [tickClock_add, tickClock_add]
    dsimp only [d1, d2, d3, f1, f2]
    omega
  have hphSplit : tickPhase cfg.divFrac f0 width = tickPhase cfg.divFrac f2 ((width - 3) + 1) := by
    conv => lhs; rw [hwSplit]
    rw [tickPhase_add, tickPhase_add]
  have hrunTotal : runCycles prog cfg s env (d1 + d2 + d3) =
      runCycles prog cfg s2 (fun k => env (d1 + d2 + k)) d3 := by
    rw [runCycles_add, runCycles_add]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro c hcPos hcLe
    rw [hclkSplit] at hcLe
    by_cases hc1 : c ≤ d1
    · exact hPin1 c hcPos hc1
    · rcases henv c with ⟨_, _, _, _, _, _, _, hlm, hod⟩
      unfold observedTxPin
      simp only [hlm, hod, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
      by_cases hc2 : c < d1 + d2
      · have hrunEq : runCycles prog cfg s env c =
            runCycles prog cfg s1 (fun k => env (d1 + k)) (c - d1) := by
          have h := runCycles_add prog cfg s env d1 (c - d1)
          have hsum : d1 + (c - d1) = c := by omega
          rw [hsum] at h; exact h
        rw [hrunEq]
        exact (hBet2 (c - d1) (by omega) (by omega)).2.2.trans hs2StepPin
      · have hrunEq : runCycles prog cfg s env c =
            runCycles prog cfg s2 (fun k => env (d1 + d2 + k)) (c - (d1 + d2)) := by
          have h := runCycles_add prog cfg s env (d1 + d2) (c - (d1 + d2))
          have hsum : (d1 + d2) + (c - (d1 + d2)) = c := by omega
          rw [hsum] at h
          rw [h, runCycles_add]
        rw [hrunEq, hLoopPin (c - (d1 + d2)) (by omega), hs2Pin]
  · rw [hclkSplit, hrunTotal]; exact hLoopPc
  · rw [hclkSplit, hrunTotal]; exact hLoopDc
  · rw [hclkSplit, hrunTotal]; exact hLoopH
  · rw [hclkSplit, hrunTotal]; exact hLoopF
  · rw [hclkSplit, hphSplit, hrunTotal]; exact hLoopDiv
  · rw [hclkSplit, hrunTotal]; exact hLoopR0
  · rw [hclkSplit, hrunTotal]; exact hLoopR1
  · rw [hclkSplit, hrunTotal]; exact hLoopR2
  · rw [hclkSplit, hrunTotal]; exact hLoopR3

theorem pulse_segment_checked_sound (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4) (hlen : prog.words.length ≤ 256)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false)
    (segIdx pc nextPc : Nat) (seg : PulseSegment)
    (hchk : checkPulseSegment prog cfg.txPin segIdx pc seg = .ok nextPc)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv)
    (hpc : s.pc = pc) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536) :
    let clk := tickClock cfg.divInt cfg.divFrac f0 seg.width
    (∀ c, 0 < c → c ≤ clk →
      observedTxPin cfg (runCycles prog cfg s env c) (env c) = seg.level) ∧
    let sEnd := runCycles prog cfg s env clk
    sEnd.pc = nextPc ∧
    sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
    sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 seg.width⟩ ∧
    sEnd.r0 < 65536 ∧ sEnd.r1 < 65536 ∧ sEnd.r2 < 65536 ∧ sEnd.r3 < 65536 := by
  unfold checkPulseSegment at hchk
  rcases guardPulse_ok hchk with ⟨hwB, hchk⟩
  simp only [Bool.and_eq_true, decide_eq_true_eq] at hwB
  by_cases hwShort : seg.width ≤ 256
  · rw [if_pos hwShort] at hchk
    rcases guardPulse_ok hchk with ⟨hpcB, hchk⟩
    rcases guardPulse_ok hchk with ⟨hwr, hchk⟩
    rcases guardPulse_ok hchk with ⟨hdecB, hok⟩
    simp only [Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq] at hpcB hwr hdecB
    cases hok
    exact pulse_short_segment_sound prog cfg hidx hlen hdivInt hdivFrac htx hown hsc hso
      pc seg.width seg.level hwB.1 hwShort hpcB.1 hpcB.2 hwr hdecB
      s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
  · rw [if_neg hwShort] at hchk
    have hwGe : 257 ≤ seg.width := by omega
    rcases guardPulse_ok hchk with ⟨hpcB, hchk⟩
    rcases guardPulse_ok hchk with ⟨hwr0, hchk⟩
    rcases guardPulse_ok hchk with ⟨hwr1, hchk⟩
    rcases guardPulse_ok hchk with ⟨hwr2, hchk⟩
    rcases guardPulse_ok hchk with ⟨hdec0B, hchk⟩
    simp only [Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq] at hpcB hwr0 hwr1 hwr2 hdec0B
    cases h1 : decodeWord (prog.fetch (pc + 1)) with
    | ldi rd imm sd =>
      rw [h1] at hchk
      rcases guardPulse_ok hchk with ⟨hldiB, hchk⟩
      rcases guardPulse_ok hchk with ⟨hdec2B, hok⟩
      simp only [Bool.and_eq_true, beq_iff_eq] at hldiB hdec2B
      cases hok
      rw [hldiB.1, hldiB.2] at h1
      exact pulse_long_segment_sound prog cfg hidx hlen hdivInt hdivFrac htx hown hsc hso
        pc seg.width seg.level rd hwGe hwB.2 hpcB.1 hpcB.2 hwr0 hwr1 hwr2
        hdec0B h1 hdec2B s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
    | _ => rw [h1] at hchk; cases hchk

/-! ## Multi-Segment Sequence & Main Certificate Soundness Theorems -/

theorem pulse_segments_run_sound (prog : ProgramImage) (cfg : CoreConfig)
    (hidx : prog.coreIdx < 4) (hlen : prog.words.length ≤ 256)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536) (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false) :
    ∀ (segs : List PulseSegment) (segIdx pc endPc : Nat)
      (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv),
      checkPulseSegments prog cfg.txPin segIdx pc segs = .ok endPc →
      s.pc = pc → s.divider = ⟨0, f0⟩ → f0 < 256 →
      s.dcnt = 0 → s.halted = false → s.fault = false →
      EnvContract env →
      s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536 →
      let totalClk := tickClock cfg.divInt cfg.divFrac f0 (segmentsTicks segs)
      (∀ (k : Nat) (hk : k < segs.length),
        let cStart := tickClock cfg.divInt cfg.divFrac f0 (segmentStartTicks segs k)
        let cEnd := tickClock cfg.divInt cfg.divFrac f0 (segmentEndTicks segs k)
        ∀ c, cStart < c → c ≤ cEnd →
          observedTxPin cfg (runCycles prog cfg s env c) (env c) = segs[k].level) ∧
      let sEnd := runCycles prog cfg s env totalClk
      sEnd.pc = endPc ∧
      sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
      sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 (segmentsTicks segs)⟩ ∧
      sEnd.r0 < 65536 ∧ sEnd.r1 < 65536 ∧ sEnd.r2 < 65536 ∧ sEnd.r3 < 65536 := by
  intro segs
  induction segs with
  | nil =>
    intro segIdx pc endPc s f0 env hchk hpc hdiv hf0 hdc hnh hnf _ hregs
    simp only [checkPulseSegments, Except.ok.injEq] at hchk
    subst hchk
    have hclk0 : tickClock cfg.divInt cfg.divFrac f0 0 = 0 := tickClock_zero _ _ _ hf0
    have hph0 : tickPhase cfg.divFrac f0 0 = f0 := tickPhase_zero _ _ hf0
    refine ⟨fun k hk => by simp at hk, ?_⟩
    simp [segmentsTicks, hclk0, hph0, runCycles, hpc, hdc, hnh, hnf, hdiv, hregs]
  | cons seg rest ih =>
    intro segIdx pc endPc s f0 env hchk hpc hdiv hf0 hdc hnh hnf henv hregs
    unfold checkPulseSegments at hchk
    cases h1 : checkPulseSegment prog cfg.txPin segIdx pc seg with
    | error e => rw [h1] at hchk; cases hchk
    | ok midPc =>
      rw [h1] at hchk
      have hseg := pulse_segment_checked_sound prog cfg hidx hlen hdivInt hdivFrac htx hown hsc hso
        segIdx pc midPc seg h1 s f0 env hpc hdiv hf0 hdc hnh hnf henv hregs
      rcases hseg with ⟨hPin1, hPc1, hDc1, hH1, hF1, hDiv1, hR0_1, hR1_1, hR2_1, hR3_1⟩
      let d1 := tickClock cfg.divInt cfg.divFrac f0 seg.width
      let f1 := tickPhase cfg.divFrac f0 seg.width
      let s1 := runCycles prog cfg s env d1
      have hih := ih (segIdx + 1) midPc endPc s1 f1 (fun m => env (d1 + m)) hchk
        hPc1 hDiv1 (tickPhase_lt cfg.divFrac f0 seg.width) hDc1 hH1 hF1 (fun m => henv (d1 + m))
        ⟨hR0_1, hR1_1, hR2_1, hR3_1⟩
      rcases hih with ⟨hPinRest, hEndPc, hEndDc, hEndH, hEndF, hEndDiv, hEndR0, hEndR1, hEndR2, hEndR3⟩
      have hclkSplit : tickClock cfg.divInt cfg.divFrac f0 (segmentsTicks (seg :: rest)) =
          d1 + tickClock cfg.divInt cfg.divFrac f1 (segmentsTicks rest) := by
        simp only [segmentsTicks]
        exact tickClock_add cfg.divInt cfg.divFrac f0 seg.width (segmentsTicks rest)
      have hphSplit : tickPhase cfg.divFrac f0 (segmentsTicks (seg :: rest)) =
          tickPhase cfg.divFrac f1 (segmentsTicks rest) := by
        simp only [segmentsTicks]
        exact tickPhase_add cfg.divFrac f0 seg.width (segmentsTicks rest)
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro k hk
        dsimp only
        cases k with
        | zero =>
          intro c hcStart hcEnd
          have hst0 : tickClock cfg.divInt cfg.divFrac f0 (segmentStartTicks (seg :: rest) 0) = 0 := by
            simp [segmentStartTicks, segmentsTicks, tickClock_zero _ _ _ hf0]
          have hed0 : segmentEndTicks (seg :: rest) 0 = seg.width := by
            simp [segmentEndTicks, segmentsTicks]
          rw [hst0] at hcStart
          rw [hed0] at hcEnd
          exact hPin1 c hcStart hcEnd
        | succ k =>
          intro c hcStart hcEnd
          have hstS : tickClock cfg.divInt cfg.divFrac f0 (segmentStartTicks (seg :: rest) (k + 1)) =
              d1 + tickClock cfg.divInt cfg.divFrac f1 (segmentStartTicks rest k) := by
            simp only [segmentStartTicks, List.take_succ_cons, segmentsTicks]
            exact tickClock_add cfg.divInt cfg.divFrac f0 seg.width (segmentsTicks (rest.take k))
          have hedS : tickClock cfg.divInt cfg.divFrac f0 (segmentEndTicks (seg :: rest) (k + 1)) =
              d1 + tickClock cfg.divInt cfg.divFrac f1 (segmentEndTicks rest k) := by
            simp only [segmentEndTicks, List.take_succ_cons, segmentsTicks]
            exact tickClock_add cfg.divInt cfg.divFrac f0 seg.width (segmentsTicks (rest.take (k + 1)))
          rw [hstS] at hcStart
          rw [hedS] at hcEnd
          have hrunEq : runCycles prog cfg s env c =
              runCycles prog cfg s1 (fun m => env (d1 + m)) (c - d1) := by
            have h := runCycles_add prog cfg s env d1 (c - d1)
            have hsum : d1 + (c - d1) = c := by omega
            rw [hsum] at h; exact h
          have henvEq : env (d1 + (c - d1)) = env c := by congr 1; omega
          rw [hrunEq, ← henvEq]
          exact hPinRest k (by simpa using hk) (c - d1) (by omega) (by omega)
      · rw [hclkSplit, runCycles_add]; exact hEndPc
      · rw [hclkSplit, runCycles_add]; exact hEndDc
      · rw [hclkSplit, runCycles_add]; exact hEndH
      · rw [hclkSplit, runCycles_add]; exact hEndF
      · rw [hclkSplit, hphSplit, runCycles_add]; exact hEndDiv
      · rw [hclkSplit, runCycles_add]; exact hEndR0
      · rw [hclkSplit, runCycles_add]; exact hEndR1
      · rw [hclkSplit, runCycles_add]; exact hEndR2
      · rw [hclkSplit, runCycles_add]; exact hEndR3

/-- **Main Soundness Theorem for `pulse_teach` Synthesized Reply-Pulse Firmware:**
For EVERY certificate accepted by `checkPulseReplyCert`, across ALL legal integer
and fractional dividers, ALL 256 divider phases `f0 < 256`, and ANY concurrent pin
writes from other cores under `EnvContract`:
1. The total reply span `d = tickClock divInt divFrac f0 claimedTotalTicks` lies
   within `[claimedMinClk, claimedMaxClk]`.
2. Every individual pulse segment `k` has clock duration in
   `[tickToClkMin width_k, tickToClkMax width_k]` AND holds `observedTxPin = level_k`
   on **every single project clock** `cStart < c ≤ cEnd` (glitch-free, exact pin,
   exact polarity).
3. At `t + d`, `endPc` executes `pin REPLY, lo` cleanly (`complete = true`) and
   drives `observedTxPin = false` on clock `t + d + 1`. -/
theorem pulse_reply_cert_sound (cert : PulseReplyCert)
    (hcert : checkPulseReplyCert cert = .ok ())
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (t f0 : Nat)
    (hstart : eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env t) (env t)
      ⟨cert.startPc, .attempt⟩ = true)
    (hdiv : (runCycles cert.prog cert.cfg s0 env t).divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hregs : (runCycles cert.prog cert.cfg s0 env t).r0 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r1 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r2 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r3 < 65536) :
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
    cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
    (∀ (k : Nat) (hk : k < cert.segments.length),
      let cStart := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentStartTicks cert.segments k)
      let cEnd := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentEndTicks cert.segments k)
      tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ≤ cEnd - cStart ∧
      cEnd - cStart ≤ tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ∧
      ∀ c, cStart < c → c ≤ cEnd →
        observedTxPin cert.cfg (runCycles cert.prog cert.cfg s0 env (t + c)) (env (t + c)) =
          cert.segments[k].level) ∧
    eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env (t + d)) (env (t + d))
      ⟨cert.endPc, .complete⟩ = true ∧
    observedTxPin cert.cfg (runCycles cert.prog cert.cfg s0 env (t + d + 1)) (env (t + d + 1)) = false := by
  unfold checkPulseReplyCert at hcert
  rcases guardPulse_ok hcert with ⟨hidx, hcert⟩
  rcases guardPulse_ok hcert with ⟨_, hcert⟩
  rcases guardPulse_ok hcert with ⟨hlen, hcert⟩
  rcases guardPulse_ok hcert with ⟨hdivB, hcert⟩
  rcases guardPulse_ok hcert with ⟨hpinB, hcert⟩
  rcases guardPulse_ok hcert with ⟨hssB, hcert⟩
  rcases guardPulse_ok hcert with ⟨htxEq, hcert⟩
  rcases guardPulse_ok hcert with ⟨hownR, hcert⟩
  rcases guardPulse_ok hcert with ⟨_, hcert⟩
  simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, Bool.not_eq_true'] at hidx hlen hdivB hpinB hssB htxEq hownR
  have hown : ownerAt cert.cfg.ownerLo cert.cfg.ownerHi cert.cfg.txPin = cert.prog.coreIdx := by
    rw [htxEq]; exact hownR
  cases hsegs : checkPulseSegments cert.prog cert.replyPin 0 cert.startPc cert.segments with
  | error e => rw [hsegs] at hcert; cases hcert
  | ok finalPc =>
    rw [hsegs] at hcert
    rcases guardPulse_ok hcert with ⟨hfinEq, hcert⟩
    rcases guardPulse_ok hcert with ⟨hendBnd, hcert⟩
    rcases guardPulse_ok hcert with ⟨hendPin, hcert⟩
    rcases guardPulse_ok hcert with ⟨htotEq, hcert⟩
    rcases guardPulse_ok hcert with ⟨hclkBnd, _⟩
    simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hfinEq hendBnd htotEq hclkBnd
    let st := runCycles cert.prog cert.cfg s0 env t
    have hstPc : st.pc = cert.startPc := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true, beq_iff_eq] at hstart
      exact hstart.1
    have hstExec : (evalCycle cert.prog cert.cfg st (env t)).exec = true := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true] at hstart
      exact hstart.2
    have hstCore : st.dcnt = 0 ∧ st.halted = false ∧ st.fault = false := by
      rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
      unfold evalCycle at hstExec
      simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT, henT,
        Bool.true_and, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hstExec
      exact ⟨hstExec.1.2, hstExec.1.1.1.2, hstExec.1.1.2⟩
    rw [← htxEq] at hsegs
    have hrun := pulse_segments_run_sound cert.prog cert.cfg hidx hlen hdivB.1 hdivB.2 hpinB.2 hown
      hssB.1.1 hssB.1.2 cert.segments 0 cert.startPc finalPc st f0 (fun m => env (t + m))
      hsegs hstPc hdiv hf0 hstCore.1 hstCore.2.1 hstCore.2.2 (fun m => henv (t + m)) hregs
    rcases hrun with ⟨hSegPins, hEndPc, hEndDc, hEndH, hEndF, hEndDiv, _, _, _, _⟩
    dsimp only
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
    have hdEq : d = tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentsTicks cert.segments) := by
      show tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks = _
      rw [htotEq]
    have htotBnd := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0 0 (segmentsTicks cert.segments) (Nat.zero_le _)
    rw [tickClock_zero _ _ _ hf0, Nat.sub_zero, Nat.sub_zero] at htotBnd
    have hendDec : ∃ sd, decodeWord (cert.prog.fetch cert.endPc) = .pin cert.cfg.txPin 0 sd := by
      cases hw : decodeWord (cert.prog.fetch cert.endPc) with
      | pin p act sd =>
        rw [hw] at hendPin
        cases act with
        | zero =>
          simp only [isPinLoOn, beq_iff_eq] at hendPin
          exact ⟨sd, by rw [htxEq, hendPin]⟩
        | succ _ => simp [isPinLoOn] at hendPin
      | _ => rw [hw] at hendPin; simp [isPinLoOn] at hendPin
    rcases hendDec with ⟨endSd, hendDecEq⟩
    let sEnd := runCycles cert.prog cert.cfg s0 env (t + d)
    have hsEndEq : sEnd = runCycles cert.prog cert.cfg st (fun m => env (t + m))
        (tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentsTicks cert.segments)) := by
      show runCycles cert.prog cert.cfg s0 env (t + d) = _
      rw [hdEq, runCycles_add]
    have hsEndPc : sEnd.pc = cert.endPc := by rw [hsEndEq, hEndPc, hfinEq]
    have hsEndDc : sEnd.dcnt = 0 := by rw [hsEndEq]; exact hEndDc
    have hsEndH : sEnd.halted = false := by rw [hsEndEq]; exact hEndH
    have hsEndF : sEnd.fault = false := by rw [hsEndEq]; exact hEndF
    have hsEndCnt : sEnd.divider.cnt = 0 := by rw [hsEndEq, hEndDiv]
    have hsEndBank : sEnd.pc / 256 = cert.prog.coreIdx := by
      rw [hsEndPc]; unfold ProgramImage.base at hendBnd; omega
    have hsEndDec : decodeWord (cert.prog.fetch sEnd.pc) = .pin cert.cfg.txPin 0 endSd := by
      rw [hsEndPc]; exact hendDecEq
    refine ⟨by omega, by omega, ?_, ?_, ?_⟩
    · intro k hk
      have hendTickEq : segmentEndTicks cert.segments k =
          segmentStartTicks cert.segments k + cert.segments[k].width :=
        segmentEndTicks_eq_add cert.segments k hk
      have hleK : segmentStartTicks cert.segments k ≤ segmentEndTicks cert.segments k := by omega
      have hkb := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0
        (segmentStartTicks cert.segments k) (segmentEndTicks cert.segments k) hleK
      have hdiffK : segmentEndTicks cert.segments k - segmentStartTicks cert.segments k = cert.segments[k].width := by omega
      rw [hdiffK] at hkb
      refine ⟨hkb.1, hkb.2, ?_⟩
      intro c hcStart hcEnd
      rw [runCycles_add]
      exact hSegPins k hk c hcStart hcEnd
    · rcases henv (t + d) with ⟨hrstE, henE, hresE, _, _, _, _, _, _⟩
      unfold eventOccurs
      show (sEnd.pc == cert.endPc && (evalCycle cert.prog cert.cfg sEnd (env (t + d))).complete) = true
      have hpcEqB : (sEnd.pc == cert.endPc) = true := by simp [hsEndPc]
      rw [hpcEqB, Bool.true_and]
      simp [evalCycle, hrstE, hresE, henE, hsEndCnt, hsEndH, hsEndF, hsEndDc,
        hsEndBank, hsEndDec, evalInstr]
    · have hnextEq : runCycles cert.prog cert.cfg s0 env (t + d + 1) =
          stepCycle cert.prog cert.cfg sEnd (env (t + d)) := rfl
      show observedTxPin cert.cfg (runCycles cert.prog cert.cfg s0 env (t + d + 1)) (env (t + d + 1)) = false
      rw [hnextEq]
      rcases henv (t + d + 1) with ⟨_, _, _, _, _, _, _, hlm, hod⟩
      unfold observedTxPin
      simp only [hlm, hod, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
      exact pin_instr_sets_txPin cert.prog cert.cfg sEnd (env (t + d)) (henv (t + d))
        hidx hpinB.2 hown hssB.1.1 hsEndCnt hsEndDc hsEndH hsEndF hsEndBank false endSd hsEndDec

end Wirelingo
