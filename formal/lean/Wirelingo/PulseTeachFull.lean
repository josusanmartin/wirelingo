import Wirelingo.PulseTeachCert

/-!
# Whole-Program `pulse_teach` Recognizer + Reply Soundness (`PulseTeachFull`)

Machine-checked Lean 4 whole-program verification of firmware synthesized by
`tools/pe/pulse_teach.py` (`Exchange.assembly`), covering **both**:
1. The **request-recognition & turnaround-guard prefix**:
   * `base + 0`: `pin REPLY, lo`
   * `base + 1` (`idle`): `wait 0 pin REQUEST`
   * `base + 2`: `ldi r3, quietTicks - 1`
   * `base + 3`: `wait 1 pin REQUEST timeout r3`
   * `base + 4`: `jmp !t, idle`
   * `base + 5`: `wait 1 pin REQUEST`
   * `base + 6`: `mov r0, ticks`
   * For each interval `i ∈ 0 .. m - 1` (`pc = base + 7 + 10 * i`), toggling
     `(prev, curr)` between `(r0, r1)` and waiting on level `(i % 2 == 1)`:
     `ldi r3, hi_i`, `wait lvl pin REQUEST timeout r3`, `mov curr, ticks`,
     `jmp t, idle`, `mov r2, curr`, `sub r2, prev`, `cmp r2, lo_i`,
     `jmp c, idle`, `cmp r2, hi_i + 1`, `jmp !c, idle` (accepting **both**
     short `ALU CMP imm13` and wide `CMPW imm16`).
   * Turnaround guard (`pc = base + 7 + 10 * m`):
     `ldi r3, turnaround - 12`, `wait 1 pin REQUEST timeout r3`, `jmp !t, idle`.
2. The **reply-pulse synthesis tail** (also checked by
   `Wirelingo.checkPulseReplyCert`) followed by `pin REPLY, lo; jmp idle`.

Every theorem is proved strictly on **standard Lean 4 axioms**
(`{propext, Classical.choice, Quot.sound}` — zero `sorryAx`, zero
`Lean.ofReduceBool`).
-/

namespace Wirelingo.PulseTeachFull

/-! ## Raw 32-Bit ISA v0.3 Decoder (Whole `pulse_teach` Subset) -/

inductive FullJmpCond where
  | always
  | notT
  | isT
  | isC
  | notC
  | regDec (r : Fin 4)
  deriving DecidableEq, Repr

inductive FullInstr where
  | pin (p : Nat) (act : Nat) (sd : Nat)
  | ldi (rd : Fin 4) (imm : Nat) (sd : Nat)
  | cmpImm (rd : Fin 4) (imm : Nat) (sd : Nat)
  | subReg (rd rs : Fin 4) (sd : Nat)
  | movTicks (rd : Fin 4) (sd : Nat)
  | movReg (rd rs : Fin 4) (sd : Nat)
  | waitPin (level : Bool) (p : Nat) (toReg : Option (Fin 4)) (sd : Nat)
  | jmp (cond : FullJmpCond) (target : Nat) (sd : Nat)
  | other
  deriving DecidableEq, Repr

private def bits (w lo width : Nat) : Nat :=
  (w / 2 ^ lo) % 2 ^ width

private def toFin4 (n : Nat) : Fin 4 :=
  ⟨n % 4, Nat.mod_lt n (by decide)⟩

/-- Exact raw 32-bit ISA v0.3 decoder matching `src/pe_core.sv` (`docs/isa.md` §5)
for every instruction emitted by `tools/pe/pulse_teach.py`, accepting **both**
short `ALU CMP imm13` (`op = 9`) and wide `CMPW imm16` (`op = 8, x[18] = 1`). -/
def decodeFullWord (w : Nat) : FullInstr :=
  let op := (w / 2 ^ 27) % 32
  let sd := (w / 2 ^ 19) % 256
  let x  := w % 2 ^ 19
  match op with
  | 0 =>
    let cc := (x / 2 ^ 15) % 16
    let sel := (x / 2 ^ 10) % 32
    let target := x % 1024
    match cc with
    | 0 =>
      if sel == 1 then .jmp .notT target sd
      else if sel == 0 then .jmp .always target sd
      else .other
    | 3  => .jmp (.regDec (toFin4 sel)) target sd
    | 8  => .jmp .isC target sd
    | 9  => .jmp .notC target sd
    | 10 => .jmp .isT target sd
    | _  => .other
  | 1 =>
    let wk := bits x 16 3
    let wi := bits x 11 5
    let hasTo := bits x 10 1 == 1
    let toR := toFin4 (bits x 8 2)
    let hasQual := bits x 6 1 == 1
    if !hasQual && (wk == 0 || wk == 1) then
      .waitPin (wk == 0) wi (if hasTo then some toR else none) sd
    else
      .other
  | 6 =>
    let dst := bits x 15 4
    let mop := bits x 13 2
    let src := bits x 9 4
    if mop == 0 && dst < 4 then
      if src == 15 then .movTicks (toFin4 dst) sd
      else if src < 4 then .movReg (toFin4 dst) (toFin4 src) sd
      else .other
    else
      .other
  | 8 =>
    if (x / 2 ^ 18) % 2 == 1 then
      let rd := toFin4 (bits x 14 2)
      let imm := bits x 16 2 * 16384 + bits x 0 14
      .cmpImm rd imm sd
    else
      .ldi (toFin4 (bits x 16 2)) (x % 65536) sd
  | 9 =>
    let aop := bits x 16 3
    let rd := toFin4 (bits x 14 2)
    let isImm := bits x 13 1 == 1
    if aop == 1 && !isImm then
      .subReg rd (toFin4 (bits x 0 2)) sd
    else if aop == 7 && isImm then
      .cmpImm rd (bits x 0 13) sd
    else
      .other
  | 10 =>
    let act := (x / 2 ^ 17) % 4
    let p := x % 32
    .pin p act sd
  | _ => .other

/-! ## Tick-Level Operational Semantics (Matching `src/pe_core.sv`) -/

/-- Single-core tick-level architectural state for `pulse_teach` programs
(`sideCount = 0`, `!sideOpt`, `!sidePindir`, `enable = 1`, `restart = 0`). -/
structure FullState where
  pc : Nat
  r0 : Nat
  r1 : Nat
  r2 : Nat
  r3 : Nat
  tcnt : Nat
  dcnt : Nat
  flagZ : Bool
  flagC : Bool
  flagT : Bool
  replyPin : Bool
  deriving DecidableEq, Repr

def FullState.getReg (s : FullState) (r : Fin 4) : Nat :=
  match r.val with
  | 0 => s.r0
  | 1 => s.r1
  | 2 => s.r2
  | _ => s.r3

def FullState.setReg (s : FullState) (r : Fin 4) (v : Nat) : FullState :=
  let v' := v % 65536
  match r.val with
  | 0 => { s with r0 := v' }
  | 1 => { s with r1 := v' }
  | 2 => { s with r2 := v' }
  | _ => { s with r3 := v' }

private theorem getReg_setReg_self (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).getReg r = v % 65536 := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem getReg_setReg_ne (s : FullState) (r1 r2 : Fin 4) (v : Nat) (h : r1 ≠ r2) :
    (s.setReg r1 v).getReg r2 = s.getReg r2 := by
  rcases r1 with ⟨a, ha⟩
  rcases r2 with ⟨b, hb⟩
  have hab : a ≠ b := fun heq => h (Fin.ext heq)
  match a, ha, b, hb with
  | 0, _, 0, _ | 1, _, 1, _ | 2, _, 2, _ | 3, _, 3, _ => exact absurd rfl hab
  | 0, _, 1, _ | 0, _, 2, _ | 0, _, 3, _
  | 1, _, 0, _ | 1, _, 2, _ | 1, _, 3, _
  | 2, _, 0, _ | 2, _, 1, _ | 2, _, 3, _
  | 3, _, 0, _ | 3, _, 1, _ | 3, _, 2, _ => rfl

private theorem setReg_replyPin (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).replyPin = s.replyPin := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem setReg_pc (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).pc = s.pc := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem setReg_dcnt (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).dcnt = s.dcnt := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem setReg_flagT (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).flagT = s.flagT := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem setReg_flagC (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).flagC = s.flagC := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with
  | 0, _ | 1, _ | 2, _ | 3, _ => rfl

def pcSeq (prog : ProgramImage) (pc : Nat) : Nat :=
  if pc == prog.wrapTop then prog.wrapBottom else (pc + 1) % 1024

/-- Single core-tick step matching `src/pe_core.sv` (`core_isa_ref.sv:350-755`)
with `requestPin` observing `reqNow : Bool` and `replyPin` owned solely by this core. -/
def stepTick (prog : ProgramImage) (reqPin replyPin : Nat)
    (s : FullState) (reqNow : Bool) : FullState :=
  let tNext := (s.tcnt + 1) % 65536
  if s.dcnt ≠ 0 then
    { s with dcnt := s.dcnt - 1, tcnt := tNext }
  else if s.pc / 256 ≠ prog.coreIdx then
    { s with tcnt := tNext }
  else
    let nextSeq := pcSeq prog s.pc
    match decodeFullWord (prog.fetch s.pc) with
    | .pin p act sd =>
      let rp :=
        if p == replyPin then
          match act with
          | 0 => false
          | 1 => true
          | 2 => !s.replyPin
          | _ => s.replyPin
        else s.replyPin
      { s with pc := nextSeq, dcnt := sd % 256, replyPin := rp, tcnt := tNext }
    | .ldi rd imm sd =>
      { (s.setReg rd imm) with pc := nextSeq, dcnt := sd % 256, tcnt := tNext }
    | .cmpImm rd imm sd =>
      let a := s.getReg rd % 65536
      let b := imm % 65536
      { s with pc := nextSeq, dcnt := sd % 256,
               flagZ := decide (a = b), flagC := decide (a < b), tcnt := tNext }
    | .subReg rd rs sd =>
      let a := s.getReg rd % 65536
      let b := s.getReg rs % 65536
      let diff := (a + 65536 - b) % 65536
      let s' := s.setReg rd diff
      { s' with pc := nextSeq, dcnt := sd % 256,
                flagZ := decide (a = b), flagC := decide (a < b), tcnt := tNext }
    | .movTicks rd sd =>
      { (s.setReg rd s.tcnt) with pc := nextSeq, dcnt := sd % 256, tcnt := tNext }
    | .movReg rd rs sd =>
      { (s.setReg rd (s.getReg rs)) with pc := nextSeq, dcnt := sd % 256, tcnt := tNext }
    | .waitPin lvl p toReg sd =>
      if p == reqPin then
        let wcond := (reqNow == lvl)
        match toReg with
        | none =>
          if wcond then
            { s with pc := nextSeq, dcnt := sd % 256, tcnt := tNext }
          else
            { s with tcnt := tNext }
        | some tr =>
          let tv := s.getReg tr % 65536
          if wcond then
            { s with pc := nextSeq, dcnt := sd % 256, flagT := false, tcnt := tNext }
          else if tv == 0 then
            { s with pc := nextSeq, dcnt := sd % 256, flagT := true, tcnt := tNext }
          else
            { (s.setReg tr (tv - 1)) with tcnt := tNext }
      else
        { s with tcnt := tNext }
    | .jmp cond target sd =>
      match cond with
      | .always =>
        { s with pc := target % 1024, dcnt := sd % 256, tcnt := tNext }
      | .notT =>
        { s with pc := if !s.flagT then target % 1024 else nextSeq,
                 dcnt := sd % 256, tcnt := tNext }
      | .isT =>
        { s with pc := if s.flagT then target % 1024 else nextSeq,
                 dcnt := sd % 256, tcnt := tNext }
      | .isC =>
        { s with pc := if s.flagC then target % 1024 else nextSeq,
                 dcnt := sd % 256, tcnt := tNext }
      | .notC =>
        { s with pc := if !s.flagC then target % 1024 else nextSeq,
                 dcnt := sd % 256, tcnt := tNext }
      | .regDec r =>
        let rv := s.getReg r % 65536
        let taken := rv ≠ 0
        let rv' := if rv = 0 then 65535 else rv - 1
        { (s.setReg r rv') with
          pc := if taken then target % 1024 else nextSeq,
          dcnt := sd % 256, tcnt := tNext }
    | .other =>
      { s with tcnt := tNext }

/-- Run `n` core ticks starting from global tick index `t0`, sampling `req (t0 + k)`. -/
def runTicks (prog : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 : Nat) : Nat → FullState → FullState
  | 0, s => s
  | n + 1, s => runTicks prog reqPin replyPin req (t0 + 1) n
      (stepTick prog reqPin replyPin s (req t0))

theorem runTicks_zero (prog : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 : Nat) (s : FullState) :
    runTicks prog reqPin replyPin req t0 0 s = s := rfl

theorem runTicks_succ (prog : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 n : Nat) (s : FullState) :
    runTicks prog reqPin replyPin req t0 (n + 1) s =
      runTicks prog reqPin replyPin req (t0 + 1) n (stepTick prog reqPin replyPin s (req t0)) := rfl

theorem runTicks_add (prog : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 a b : Nat) (s : FullState) :
    runTicks prog reqPin replyPin req t0 (a + b) s =
      runTicks prog reqPin replyPin req (t0 + a) b (runTicks prog reqPin replyPin req t0 a s) := by
  induction a generalizing t0 s with
  | zero => simp [runTicks]
  | succ a ih =>
    rw [Nat.succ_add, runTicks_succ, runTicks_succ, ih]
    have h : t0 + 1 + a = t0 + (a + 1) := by omega
    rw [h]

theorem stepTick_tcnt (prog : ProgramImage) (reqPin replyPin : Nat)
    (s : FullState) (reqNow : Bool) :
    (stepTick prog reqPin replyPin s reqNow).tcnt = (s.tcnt + 1) % 65536 := by
  unfold stepTick
  split
  · rfl
  · split
    · rfl
    · cases decodeFullWord (prog.fetch s.pc) with
      | pin | ldi | cmpImm | subReg | movTicks | movReg | other => rfl
      | waitPin lvl p toReg sd =>
        dsimp only
        split
        · cases toReg with
          | none => dsimp only; split <;> rfl
          | some tr =>
            dsimp only
            split
            · rfl
            · split <;> rfl
        · rfl
      | jmp cond _ _ => cases cond <;> rfl

theorem runTicks_tcnt (prog : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 n : Nat) (s : FullState) (ht : s.tcnt < 65536) :
    (runTicks prog reqPin replyPin req t0 n s).tcnt = (s.tcnt + n) % 65536 := by
  induction n generalizing t0 s with
  | zero => simp [runTicks, Nat.mod_eq_of_lt ht]
  | succ n ih =>
    rw [runTicks_succ, ih (t0 + 1) _ (by rw [stepTick_tcnt]; exact Nat.mod_lt _ (by decide)),
      stepTick_tcnt]
    omega

/-! ## Whole-Program Certificate Structure & Executable Checker -/

structure ReqWindow where
  lo : Nat
  hi : Nat
  deriving DecidableEq, Repr

structure PulseFullCert where
  prog : ProgramImage
  cfg : CoreConfig
  requestPin : Nat
  replyPin : Nat
  quietTicks : Nat
  reqWindows : List ReqWindow
  turnaround : Nat
  replySegs : List PulseSegment
  replyStartPc : Nat
  replyEndPc : Nat
  claimedTotalReplyTicks : Nat
  claimedMinReplyClk : Nat
  claimedMaxReplyClk : Nat
  deriving DecidableEq, Repr

def PulseFullCert.toReplyCert (c : PulseFullCert) : PulseReplyCert :=
  { prog := c.prog
    cfg := c.cfg
    replyPin := c.replyPin
    startPc := c.replyStartPc
    endPc := c.replyEndPc
    segments := c.replySegs
    claimedTotalTicks := c.claimedTotalReplyTicks
    claimedMinClk := c.claimedMinReplyClk
    claimedMaxClk := c.claimedMaxReplyClk }

inductive PulseFullCertError where
  | invalidCoreIdx
  | programTooLarge
  | invalidPinConfig
  | pinsMustDiffer
  | invalidQuietTicks
  | emptyReqWindows
  | evenReqWindows
  | invalidReqWindow (idx : Nat)
  | invalidTurnaround
  | replyStartPcMismatch (expected actual : Nat)
  | programLengthTooShort
  | wrapInterferes (pc : Nat)
  | wrongPrefixInstr (pc : Nat)
  | wrongReturnPinInstr (pc : Nat)
  | wrongReturnJmpInstr (pc : Nat)
  | replyCertFailed (err : PulseCertError)
  deriving DecidableEq, Repr

private def guardF {α : Type} (b : Bool) (e : PulseFullCertError)
    (k : Except PulseFullCertError α) : Except PulseFullCertError α :=
  if b then k else .error e

private theorem guardF_ok {α : Type} {b : Bool} {e : PulseFullCertError}
    {k : Except PulseFullCertError α} {v : α}
    (h : guardF b e k = .ok v) : b = true ∧ k = .ok v := by
  unfold guardF at h
  cases hb : b <;> simp [hb] at h
  exact ⟨rfl, h⟩

def prevRegOf (i : Nat) : Fin 4 :=
  if i % 2 == 0 then ⟨0, by decide⟩ else ⟨1, by decide⟩

def currRegOf (i : Nat) : Fin 4 :=
  if i % 2 == 0 then ⟨1, by decide⟩ else ⟨0, by decide⟩

def r2Fin : Fin 4 := ⟨2, by decide⟩
def r3Fin : Fin 4 := ⟨3, by decide⟩

def wantLevelOf (i : Nat) : Bool :=
  decide (i % 2 = 1)

def waitOffOf (i : Nat) : Nat :=
  if i == 0 then 3 else 10

def startOffOf (i : Nat) : Nat :=
  if i == 0 then 2 else 9

def checkInstrAt (p : ProgramImage) (pc : Nat) (want : FullInstr) :
    Except PulseFullCertError Unit :=
  guardF (pc != p.wrapTop) (.wrapInterferes pc) <|
  guardF (decodeFullWord (p.fetch pc) == want) (.wrongPrefixInstr pc) <|
  .ok ()

def checkReqWindow (p : ProgramImage) (reqPin idlePc idx pc : Nat) (w : ReqWindow) :
    Except PulseFullCertError Unit :=
  let prev := prevRegOf idx
  let curr := currRegOf idx
  let lvl := wantLevelOf idx
  guardF (decide (16 ≤ w.lo) && decide (w.lo ≤ w.hi) && decide (w.hi ≤ 65520))
    (.invalidReqWindow idx) <|
  match checkInstrAt p (pc + 0) (.ldi r3Fin w.hi 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 1) (.waitPin lvl reqPin (some r3Fin) 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 2) (.movTicks curr 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 3) (.jmp .isT idlePc 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 4) (.movReg r2Fin curr 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 5) (.subReg r2Fin prev 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 6) (.cmpImm r2Fin w.lo 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 7) (.jmp .isC idlePc 0) with
  | .error e => .error e
  | .ok () =>
  match checkInstrAt p (pc + 8) (.cmpImm r2Fin (w.hi + 1) 0) with
  | .error e => .error e
  | .ok () =>
  checkInstrAt p (pc + 9) (.jmp .notC idlePc 0)

def checkReqWindows (p : ProgramImage) (reqPin idlePc : Nat) :
    Nat → List ReqWindow → Except PulseFullCertError Unit
  | _, [] => .ok ()
  | idx, w :: ws =>
    match checkReqWindow p reqPin idlePc idx (p.base + 7 + 10 * idx) w with
    | .error e => .error e
    | .ok () => checkReqWindows p reqPin idlePc (idx + 1) ws

def checkReplySegFull (p : ProgramImage) (replyPin _segIdx pc : Nat) (seg : PulseSegment) :
    Except PulseFullCertError Nat :=
  let wantAct := if seg.level then 1 else 0
  if seg.width ≤ 256 then
    guardF (pc != p.wrapTop) (.wrapInterferes pc) <|
    guardF (decodeFullWord (p.fetch pc) == .pin replyPin wantAct (seg.width - 1))
      (.wrongPrefixInstr pc) <|
    .ok (pc + 1)
  else
    guardF (pc != p.wrapTop) (.wrapInterferes pc) <|
    guardF ((pc + 1) != p.wrapTop) (.wrapInterferes (pc + 1)) <|
    guardF ((pc + 2) != p.wrapTop) (.wrapInterferes (pc + 2)) <|
    guardF (decodeFullWord (p.fetch pc) == .pin replyPin wantAct 0) (.wrongPrefixInstr pc) <|
    match decodeFullWord (p.fetch (pc + 1)) with
    | .ldi rd imm sd =>
      guardF (imm == seg.width - 3 && sd == 0) (.wrongPrefixInstr (pc + 1)) <|
      guardF (decodeFullWord (p.fetch (pc + 2)) == .jmp (.regDec rd) (pc + 2) 0)
        (.wrongPrefixInstr (pc + 2)) <|
      .ok (pc + 3)
    | _ => .error (.wrongPrefixInstr (pc + 1))

def checkReplySegsFull (p : ProgramImage) (replyPin : Nat) :
    Nat → Nat → List PulseSegment → Except PulseFullCertError Nat
  | _, pc, [] => .ok pc
  | idx, pc, seg :: rest =>
    match checkReplySegFull p replyPin idx pc seg with
    | .error e => .error e
    | .ok nxt => checkReplySegsFull p replyPin (idx + 1) nxt rest

/-- Complete executable Lean 4 whole-program certificate checker for
`tools/pe/pulse_teach.py` synthesized firmware (entry + idle qualifier +
all `m` request interval matchers + turnaround guard + reply waveform +
return-to-LOW + `jmp idle`). -/
def checkPulseFullCert (cert : PulseFullCert) : Except PulseFullCertError Unit :=
  let p := cert.prog
  let base := p.base
  let idlePc := base + 1
  let m := cert.reqWindows.length
  let turnPc := base + 7 + 10 * m
  let expReplyStart := turnPc + 3
  guardF (decide (p.coreIdx < 4)) .invalidCoreIdx <|
  guardF (decide (p.words.length ≤ 256)) .programTooLarge <|
  guardF (decide (cert.requestPin < 32) && decide (cert.replyPin < 32)) .invalidPinConfig <|
  guardF (cert.requestPin != cert.replyPin) .pinsMustDiffer <|
  guardF (decide (1 ≤ cert.quietTicks) && decide (cert.quietTicks ≤ 65536)) .invalidQuietTicks <|
  guardF (!cert.reqWindows.isEmpty) .emptyReqWindows <|
  guardF (m % 2 == 1) .evenReqWindows <|
  guardF (decide (16 ≤ cert.turnaround) && decide (cert.turnaround ≤ 65535)) .invalidTurnaround <|
  guardF (cert.replyStartPc == expReplyStart) (.replyStartPcMismatch expReplyStart cert.replyStartPc) <|
  guardF (decide (cert.replyEndPc + 2 ≤ base + p.words.length)) .programLengthTooShort <|
  -- Preamble (pc 0..6)
  match checkInstrAt p (base + 0) (.pin cert.replyPin 0 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 1) (.waitPin false cert.requestPin none 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 2) (.ldi r3Fin (cert.quietTicks - 1) 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 3) (.waitPin true cert.requestPin (some r3Fin) 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 4) (.jmp .notT idlePc 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 5) (.waitPin true cert.requestPin none 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (base + 6) (.movTicks ⟨0, by decide⟩ 0) with
  | .error e => .error e | .ok () =>
  -- Request interval matchers (10 words each)
  match checkReqWindows p cert.requestPin idlePc 0 cert.reqWindows with
  | .error e => .error e | .ok () =>
  -- Turnaround guard (3 words)
  match checkInstrAt p (turnPc + 0) (.ldi r3Fin (cert.turnaround - 12) 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (turnPc + 1) (.waitPin true cert.requestPin (some r3Fin) 0) with
  | .error e => .error e | .ok () =>
  match checkInstrAt p (turnPc + 2) (.jmp .notT idlePc 0) with
  | .error e => .error e | .ok () =>
  -- Reply phase (both existing PulseTeachCert checker AND FullInstr consistency)
  match checkPulseReplyCert cert.toReplyCert with
  | .error e => .error (.replyCertFailed e)
  | .ok () =>
  match checkReplySegsFull p cert.replyPin 0 cert.replyStartPc cert.replySegs with
  | .error e => .error e
  | .ok endPc' =>
  guardF (endPc' == cert.replyEndPc) (.wrongReturnPinInstr cert.replyEndPc) <|
  guardF (cert.replyEndPc != p.wrapTop) (.wrapInterferes cert.replyEndPc) <|
  guardF (decodeFullWord (p.fetch cert.replyEndPc) == .pin cert.replyPin 0 0)
    (.wrongReturnPinInstr cert.replyEndPc) <|
  guardF (decodeFullWord (p.fetch (cert.replyEndPc + 1)) == .jmp .always idlePc 0)
    (.wrongReturnJmpInstr (cert.replyEndPc + 1)) <|
  .ok ()

/-! ## Checker Inversion Lemmas -/

private structure ParsedCert (cert : PulseFullCert) : Prop where
  coreIdx_lt : cert.prog.coreIdx < 4
  words_le : cert.prog.words.length ≤ 256
  reqPin_lt : cert.requestPin < 32
  repPin_lt : cert.replyPin < 32
  pins_ne : cert.requestPin ≠ cert.replyPin
  quiet_ge : 1 ≤ cert.quietTicks
  quiet_le : cert.quietTicks ≤ 65536
  req_nonempty : cert.reqWindows.length > 0
  req_odd : cert.reqWindows.length % 2 = 1
  turn_ge : 16 ≤ cert.turnaround
  turn_le : cert.turnaround ≤ 65535
  replyStart_eq : cert.replyStartPc = cert.prog.base + 7 + 10 * cert.reqWindows.length + 3
  end_in_bank : cert.replyEndPc + 2 ≤ cert.prog.base + cert.prog.words.length
  pre0 : checkInstrAt cert.prog (cert.prog.base + 0) (.pin cert.replyPin 0 0) = .ok ()
  pre1 : checkInstrAt cert.prog (cert.prog.base + 1) (.waitPin false cert.requestPin none 0) = .ok ()
  pre2 : checkInstrAt cert.prog (cert.prog.base + 2) (.ldi r3Fin (cert.quietTicks - 1) 0) = .ok ()
  pre3 : checkInstrAt cert.prog (cert.prog.base + 3) (.waitPin true cert.requestPin (some r3Fin) 0) = .ok ()
  pre4 : checkInstrAt cert.prog (cert.prog.base + 4) (.jmp .notT (cert.prog.base + 1) 0) = .ok ()
  pre5 : checkInstrAt cert.prog (cert.prog.base + 5) (.waitPin true cert.requestPin none 0) = .ok ()
  pre6 : checkInstrAt cert.prog (cert.prog.base + 6) (.movTicks ⟨0, by decide⟩ 0) = .ok ()
  req_ok : checkReqWindows cert.prog cert.requestPin (cert.prog.base + 1) 0 cert.reqWindows = .ok ()
  turn0 : checkInstrAt cert.prog (cert.prog.base + 7 + 10 * cert.reqWindows.length + 0)
            (.ldi r3Fin (cert.turnaround - 12) 0) = .ok ()
  turn1 : checkInstrAt cert.prog (cert.prog.base + 7 + 10 * cert.reqWindows.length + 1)
            (.waitPin true cert.requestPin (some r3Fin) 0) = .ok ()
  turn2 : checkInstrAt cert.prog (cert.prog.base + 7 + 10 * cert.reqWindows.length + 2)
            (.jmp .notT (cert.prog.base + 1) 0) = .ok ()
  reply_cert_ok : checkPulseReplyCert cert.toReplyCert = .ok ()
  reply_segs_ok : checkReplySegsFull cert.prog cert.replyPin 0 cert.replyStartPc cert.replySegs = .ok cert.replyEndPc
  end_no_wrap : cert.replyEndPc ≠ cert.prog.wrapTop
  end_pin : decodeFullWord (cert.prog.fetch cert.replyEndPc) = .pin cert.replyPin 0 0
  end_jmp : decodeFullWord (cert.prog.fetch (cert.replyEndPc + 1)) = .jmp .always (cert.prog.base + 1) 0

private theorem checkInstrAt_inv {p : ProgramImage} {pc : Nat} {want : FullInstr}
    (h : checkInstrAt p pc want = .ok ()) :
    pc ≠ p.wrapTop ∧ decodeFullWord (p.fetch pc) = want := by
  unfold checkInstrAt at h
  obtain ⟨hw, h⟩ := guardF_ok h
  obtain ⟨hd, _⟩ := guardF_ok h
  exact ⟨by simpa using hw, by simpa using hd⟩

private theorem parseCert {cert : PulseFullCert} (h : checkPulseFullCert cert = .ok ()) :
    ParsedCert cert := by
  unfold checkPulseFullCert at h
  dsimp only at h
  obtain ⟨h1, h⟩ := guardF_ok h
  obtain ⟨h2, h⟩ := guardF_ok h
  obtain ⟨h3, h⟩ := guardF_ok h
  obtain ⟨h4, h⟩ := guardF_ok h
  obtain ⟨h5, h⟩ := guardF_ok h
  obtain ⟨h6, h⟩ := guardF_ok h
  obtain ⟨h7, h⟩ := guardF_ok h
  obtain ⟨h8, h⟩ := guardF_ok h
  obtain ⟨h9, h⟩ := guardF_ok h
  obtain ⟨h10, h⟩ := guardF_ok h
  split at h; · cases h
  rename_i hp0
  split at h; · cases h
  rename_i hp1
  split at h; · cases h
  rename_i hp2
  split at h; · cases h
  rename_i hp3
  split at h; · cases h
  rename_i hp4
  split at h; · cases h
  rename_i hp5
  split at h; · cases h
  rename_i hp6
  split at h; · cases h
  rename_i hrw
  split at h; · cases h
  rename_i ht0
  split at h; · cases h
  rename_i ht1
  split at h; · cases h
  rename_i ht2
  split at h; · cases h
  rename_i hrc
  split at h; · cases h
  rename_i endPc' hrs
  obtain ⟨heq, h⟩ := guardF_ok h
  obtain ⟨hnw, h⟩ := guardF_ok h
  obtain ⟨hep, h⟩ := guardF_ok h
  obtain ⟨hej, _⟩ := guardF_ok h
  have hne : cert.reqWindows.length > 0 := by
    cases hrwl : cert.reqWindows <;> simp [hrwl] at h6 ⊢
  simp only [Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq] at h1 h2 h3 h4 h5 h7 h8 h9 h10 heq hnw hep hej
  subst heq
  exact {
    coreIdx_lt := h1
    words_le := h2
    reqPin_lt := h3.1
    repPin_lt := h3.2
    pins_ne := h4
    quiet_ge := h5.1
    quiet_le := h5.2
    req_nonempty := hne
    req_odd := h7
    turn_ge := h8.1
    turn_le := h8.2
    replyStart_eq := h9
    end_in_bank := h10
    pre0 := hp0, pre1 := hp1, pre2 := hp2, pre3 := hp3, pre4 := hp4, pre5 := hp5, pre6 := hp6
    req_ok := hrw
    turn0 := ht0, turn1 := ht1, turn2 := ht2
    reply_cert_ok := hrc
    reply_segs_ok := hrs
    end_no_wrap := hnw
    end_pin := hep
    end_jmp := hej
  }

/-- **Theorem 1 (Reply-Certificate Lifting):** Every certificate accepted by
`checkPulseFullCert` yields a valid `PulseReplyCert` accepted by
`Wirelingo.checkPulseReplyCert` (composing directly with `pulse_reply_cert_sound`
across all 256 fractional-divider phases and `rtlFullChip_pulse_reply_cert_sound`
on extracted silicon RTL). -/
theorem pulse_full_reply_cert_valid (cert : PulseFullCert)
    (h : checkPulseFullCert cert = .ok ()) :
    checkPulseReplyCert cert.toReplyCert = .ok () :=
  (parseCert h).reply_cert_ok

private theorem checkReqWindows_get {p : ProgramImage} {reqPin idlePc startIdx : Nat}
    {ws : List ReqWindow} (h : checkReqWindows p reqPin idlePc startIdx ws = .ok ())
    (k : Nat) (hk : k < ws.length) :
    checkReqWindow p reqPin idlePc (startIdx + k) (p.base + 7 + 10 * (startIdx + k)) ws[k] = .ok () := by
  induction ws generalizing startIdx k with
  | nil => simp at hk
  | cons w rest ih =>
    unfold checkReqWindows at h
    split at h; · cases h
    rename_i hw
    cases k with
    | zero => simpa using hw
    | succ k =>
      have hk' : k < rest.length := by simpa using hk
      have hres := ih h k hk'
      have heq : startIdx + 1 + k = startIdx + (k + 1) := by omega
      rw [heq] at hres
      simpa using hres

private theorem checkReplySegsFull_le {p : ProgramImage} {replyPin idx pc endPc : Nat}
    {segs : List PulseSegment}
    (h : checkReplySegsFull p replyPin idx pc segs = .ok endPc) :
    pc ≤ endPc := by
  induction segs generalizing idx pc with
  | nil =>
    simp [checkReplySegsFull] at h; omega
  | cons s rest ih =>
    unfold checkReplySegsFull at h
    split at h; · cases h
    rename_i nxt hseg
    have hrest := ih h
    unfold checkReplySegFull at hseg
    dsimp only at hseg
    split at hseg
    · obtain ⟨_, hseg⟩ := guardF_ok hseg
      obtain ⟨_, hseg⟩ := guardF_ok hseg
      cases hseg; omega
    · obtain ⟨_, hseg⟩ := guardF_ok hseg
      obtain ⟨_, hseg⟩ := guardF_ok hseg
      obtain ⟨_, hseg⟩ := guardF_ok hseg
      obtain ⟨_, hseg⟩ := guardF_ok hseg
      split at hseg
      · obtain ⟨_, hseg⟩ := guardF_ok hseg
        obtain ⟨_, hseg⟩ := guardF_ok hseg
        cases hseg; omega
      · cases hseg

private theorem bank_div_eq {p : ProgramImage} {pc : Nat}
    (hlo : p.base ≤ pc) (hhi : pc < p.base + p.words.length) (hlen : p.words.length ≤ 256) :
    pc / 256 = p.coreIdx := by
  unfold ProgramImage.base at hlo hhi
  omega

private theorem pc_lt_1024 {p : ProgramImage} {pc : Nat}
    (hc : p.coreIdx < 4) (hhi : pc < p.base + p.words.length) (hlen : p.words.length ≤ 256) :
    pc < 1024 := by
  unfold ProgramImage.base at hhi
  omega

private theorem pcSeq_succ {p : ProgramImage} {pc : Nat}
    (hnw : pc ≠ p.wrapTop) (hlt : pc + 1 < 1024) :
    pcSeq p pc = pc + 1 := by
  unfold pcSeq
  have : (pc == p.wrapTop) = false := by simp [hnw]
  rw [this]; simp [Nat.mod_eq_of_lt hlt]

private theorem replyStart_le_end {cert : PulseFullCert} (pc : ParsedCert cert) :
    cert.replyStartPc ≤ cert.replyEndPc :=
  checkReplySegsFull_le pc.reply_segs_ok

private theorem prefix_in_bank {cert : PulseFullCert} (pc : ParsedCert cert) {a : Nat}
    (hlo : cert.prog.base ≤ a) (hhi : a < cert.replyStartPc) :
    a / 256 = cert.prog.coreIdx ∧ a + 1 < 1024 := by
  have hre := replyStart_le_end pc
  have h1 : a < cert.prog.base + cert.prog.words.length := by have := pc.end_in_bank; omega
  have h2 : a + 1 < cert.prog.base + cert.prog.words.length := by have := pc.end_in_bank; omega
  exact ⟨bank_div_eq hlo h1 pc.words_le, pc_lt_1024 pc.coreIdx_lt h2 pc.words_le⟩

/-! ## Universal Strict Silence Across the Entire Recognizer Prefix -/

private theorem checkReqWindow_non_pin {p : ProgramImage} {reqPin idlePc idx pc : Nat}
    {w : ReqWindow} (h : checkReqWindow p reqPin idlePc idx pc w = .ok ())
    {a : Nat} (hlo : pc ≤ a) (hhi : a < pc + 10) :
    ∀ pin act sd, decodeFullWord (p.fetch a) ≠ .pin pin act sd := by
  unfold checkReqWindow at h
  obtain ⟨_, h⟩ := guardF_ok h
  split at h; · cases h
  rename_i c0
  split at h; · cases h
  rename_i c1
  split at h; · cases h
  rename_i c2
  split at h; · cases h
  rename_i c3
  split at h; · cases h
  rename_i c4
  split at h; · cases h
  rename_i c5
  split at h; · cases h
  rename_i c6
  split at h; · cases h
  rename_i c7
  split at h; · cases h
  rename_i c8
  have h0 := (checkInstrAt_inv c0).2
  simp only [Nat.add_zero] at h0
  have h1 := (checkInstrAt_inv c1).2
  have h2 := (checkInstrAt_inv c2).2
  have h3 := (checkInstrAt_inv c3).2
  have h4 := (checkInstrAt_inv c4).2
  have h5 := (checkInstrAt_inv c5).2
  have h6 := (checkInstrAt_inv c6).2
  have h7 := (checkInstrAt_inv c7).2
  have h8 := (checkInstrAt_inv c8).2
  have h9 := (checkInstrAt_inv h).2
  have hcases : a = pc ∨ a = pc + 1 ∨ a = pc + 2 ∨ a = pc + 3 ∨ a = pc + 4 ∨
                a = pc + 5 ∨ a = pc + 6 ∨ a = pc + 7 ∨ a = pc + 8 ∨ a = pc + 9 := by omega
  rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    intro pin act sd
  · simp [h0]
  · simp [h1]
  · simp [h2]
  · simp [h3]
  · simp [h4]
  · simp [h5]
  · simp [h6]
  · simp [h7]
  · simp [h8]
  · simp [h9]

private theorem prefix_instr_silent {cert : PulseFullCert} (pc : ParsedCert cert)
    {a : Nat} (hlo : cert.prog.base ≤ a) (hhi : a < cert.replyStartPc) :
    decodeFullWord (cert.prog.fetch a) = .pin cert.replyPin 0 0 ∨
    (∀ pin act sd, decodeFullWord (cert.prog.fetch a) ≠ .pin pin act sd) := by
  by_cases ha0 : a = cert.prog.base + 0
  · left; rw [ha0]; exact (checkInstrAt_inv pc.pre0).2
  right
  have hrs := pc.replyStart_eq
  by_cases hpre : a < cert.prog.base + 7
  · have hc : a = cert.prog.base + 1 ∨ a = cert.prog.base + 2 ∨ a = cert.prog.base + 3 ∨
              a = cert.prog.base + 4 ∨ a = cert.prog.base + 5 ∨ a = cert.prog.base + 6 := by omega
    rcases hc with rfl | rfl | rfl | rfl | rfl | rfl <;> intro pin act sd
    · simp [(checkInstrAt_inv pc.pre1).2]
    · simp [(checkInstrAt_inv pc.pre2).2]
    · simp [(checkInstrAt_inv pc.pre3).2]
    · simp [(checkInstrAt_inv pc.pre4).2]
    · simp [(checkInstrAt_inv pc.pre5).2]
    · simp [(checkInstrAt_inv pc.pre6).2]
  · by_cases hreq : a < cert.prog.base + 7 + 10 * cert.reqWindows.length
    · let idx := (a - (cert.prog.base + 7)) / 10
      have hidx : idx < cert.reqWindows.length := by omega
      have hw := checkReqWindows_get pc.req_ok idx hidx
      simp only [Nat.zero_add] at hw
      exact checkReqWindow_non_pin hw (by omega) (by omega)
    · have hc : a = cert.prog.base + 7 + 10 * cert.reqWindows.length ∨
                a = cert.prog.base + 7 + 10 * cert.reqWindows.length + 1 ∨
                a = cert.prog.base + 7 + 10 * cert.reqWindows.length + 2 := by omega
      rcases hc with rfl | rfl | rfl <;> intro pin act sd
      · have ht0 := (checkInstrAt_inv pc.turn0).2; simp only [Nat.add_zero] at ht0; simp [ht0]
      · simp [(checkInstrAt_inv pc.turn1).2]
      · simp [(checkInstrAt_inv pc.turn2).2]

/-- **Theorem 2 (Single-Tick Prefix Silence):** For **any** request bit `reqNow`,
executing a tick in the recognizer prefix (`base ≤ s.pc < replyStartPc`) when
`s.replyPin = false` leaves `replyPin = false` (and at `base + 0`, even if
`s.replyPin` started `true`, forces `replyPin = false`). -/
theorem pulse_full_prefix_step_silent (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (s : FullState) (reqNow : Bool)
    (hlo : cert.prog.base ≤ s.pc) (hhi : s.pc < cert.replyStartPc)
    (hsil : s.replyPin = false) :
    (stepTick cert.prog cert.requestPin cert.replyPin s reqNow).replyPin = false := by
  have pc := parseCert hcert
  unfold stepTick
  split
  · exact hsil
  · split
    · exact hsil
    · rcases prefix_instr_silent pc hlo hhi with hpin | hnp
      · simp [hpin]
      · cases hd : decodeFullWord (cert.prog.fetch s.pc) with
        | pin p act sd => exact absurd hd (hnp p act sd)
        | ldi rd imm sd => simpa [setReg_replyPin] using hsil
        | cmpImm => exact hsil
        | subReg rd rs sd => simpa [setReg_replyPin] using hsil
        | movTicks rd sd => simpa [setReg_replyPin] using hsil
        | movReg rd rs sd => simpa [setReg_replyPin] using hsil
        | waitPin lvl p toReg sd =>
          dsimp only
          split
          · cases toReg with
            | none => dsimp only; split <;> exact hsil
            | some tr =>
              dsimp only
              split
              · exact hsil
              · split
                · exact hsil
                · simpa [setReg_replyPin] using hsil
          · exact hsil
        | jmp cond _ _ =>
          cases cond with
          | always | notT | isT | isC | notC => exact hsil
          | regDec r => simpa [setReg_replyPin] using hsil
        | other => exact hsil

/-- **Theorem 3 (Multi-Tick Universal Prefix Silence):** For **any** arbitrary
request waveform `req : Nat → Bool`, as long as execution stays in the recognizer
prefix `[base, replyStartPc)` for ticks `0 .. n - 1`, `replyPin` remains strictly
`false` after all `n` ticks. -/
theorem pulse_full_prefix_silent (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (t0 n : Nat) (s : FullState)
    (hsil : s.replyPin = false)
    (hin : ∀ k < n,
      cert.prog.base ≤ (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).pc ∧
      (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).pc < cert.replyStartPc) :
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 n s).replyPin = false := by
  induction n generalizing t0 s with
  | zero => exact hsil
  | succ n ih =>
    rw [runTicks_succ]
    have h0 := hin 0 (Nat.zero_lt_succ n)
    rw [runTicks_zero] at h0
    apply ih (t0 + 1) _ (pulse_full_prefix_step_silent cert hcert s (req t0) h0.1 h0.2 hsil)
    intro k hk
    simpa [runTicks_succ] using hin (k + 1) (Nat.succ_lt_succ hk)

/-! ## Generic `WAIT` and Delay Execution Helpers -/

private theorem runTicks_delay (p : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 n : Nat) (s : FullState)
    (hdc : s.dcnt = n) (ht : s.tcnt < 65536) :
    runTicks p reqPin replyPin req t0 n s =
      { s with dcnt := 0, tcnt := (s.tcnt + n) % 65536 } ∧
    (∀ k ≤ n, (runTicks p reqPin replyPin req t0 k s).replyPin = s.replyPin) := by
  induction n generalizing t0 s with
  | zero =>
    constructor
    · cases s; simp at hdc; subst hdc
      simp [runTicks, Nat.mod_eq_of_lt ht]
    · intro k hk; have : k = 0 := by omega
      subst this; rfl
  | succ n ih =>
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with dcnt := n, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc]
    have ht' : (s.tcnt + 1) % 65536 < 65536 := Nat.mod_lt _ (by decide)
    have ⟨hend, hpin⟩ := ih (t0 + 1) { s with dcnt := n, tcnt := (s.tcnt + 1) % 65536 } rfl ht'
    constructor
    · rw [runTicks_succ, hstep, hend]
      have hm : ((s.tcnt + 1) % 65536 + n) % 65536 = (s.tcnt + (n + 1)) % 65536 := by omega
      simp [hm]
    · intro k hk
      cases k with
      | zero => rfl
      | succ k =>
        rw [runTicks_succ, hstep]
        exact hpin k (by omega)

/-- Unbounded `wait lvl pin REQUEST` (`toReg = none`): stays put while `req ≠ lvl`,
completes on the first tick `t0 + d` with `req (t0 + d) = lvl`. -/
private theorem runTicks_wait_notimeout (p : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 d : Nat) (s : FullState) (lvl : Bool)
    (hdc : s.dcnt = 0) (hbank : s.pc / 256 = p.coreIdx)
    (hnw : s.pc ≠ p.wrapTop) (hlt : s.pc + 1 < 1024)
    (ht : s.tcnt < 65536)
    (hdec : decodeFullWord (p.fetch s.pc) = .waitPin lvl reqPin none 0)
    (hmiss : ∀ k < d, req (t0 + k) ≠ lvl)
    (hhit : req (t0 + d) = lvl) :
    runTicks p reqPin replyPin req t0 (d + 1) s =
      { s with pc := s.pc + 1, dcnt := 0, tcnt := (s.tcnt + d + 1) % 65536 } ∧
    (∀ k ≤ d + 1, (runTicks p reqPin replyPin req t0 k s).replyPin = s.replyPin) := by
  induction d generalizing t0 s with
  | zero =>
    have hhit' : req t0 = lvl := by simpa using hhit
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with pc := s.pc + 1, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hhit', pcSeq_succ hnw hlt]
    constructor
    · simp [runTicks, hstep]
    · intro k hk
      have hc : k = 0 ∨ k = 1 := by omega
      rcases hc with rfl | rfl <;> simp [runTicks, hstep]
  | succ d ih =>
    have hm0 : req t0 ≠ lvl := by simpa using hmiss 0 (Nat.zero_lt_succ d)
    have hbeq : (req t0 == lvl) = false := by simp [hm0]
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hbeq]
    have ht' : (s.tcnt + 1) % 65536 < 65536 := Nat.mod_lt _ (by decide)
    have ⟨hend, hpin⟩ := ih (t0 + 1) { s with tcnt := (s.tcnt + 1) % 65536 }
      hdc hbank hnw hlt ht' hdec
      (fun k hk => by
        have h1 : t0 + 1 + k = t0 + (k + 1) := by omega
        rw [h1]; exact hmiss (k + 1) (Nat.succ_lt_succ hk))
      (by rwa [show t0 + 1 + d = t0 + (d + 1) from by omega])
    constructor
    · rw [show d + 1 + 1 = (d + 1) + 1 from rfl, runTicks_succ, hstep, hend]
      have hm : ((s.tcnt + 1) % 65536 + d + 1) % 65536 = (s.tcnt + (d + 1) + 1) % 65536 := by omega
      simp [hm]
    · intro k hk
      cases k with
      | zero => rfl
      | succ k =>
        rw [runTicks_succ, hstep]
        exact hpin k (by omega)

/-- Bounded `wait lvl pin REQUEST timeout r3`: edge arrives at `t0 + d` with `d ≤ r3`
(before timeout) → completes at `d + 1` with `flagT = false`. -/
private theorem runTicks_wait_hit (p : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 d r3v : Nat) (s : FullState) (lvl : Bool)
    (hdc : s.dcnt = 0) (hbank : s.pc / 256 = p.coreIdx)
    (hnw : s.pc ≠ p.wrapTop) (hlt : s.pc + 1 < 1024)
    (ht : s.tcnt < 65536) (hr3 : s.r3 = r3v) (hr3_lt : r3v < 65536) (hd_le : d ≤ r3v)
    (hdec : decodeFullWord (p.fetch s.pc) = .waitPin lvl reqPin (some r3Fin) 0)
    (hmiss : ∀ k < d, req (t0 + k) ≠ lvl)
    (hhit : req (t0 + d) = lvl) :
    runTicks p reqPin replyPin req t0 (d + 1) s =
      { s with pc := s.pc + 1, r3 := r3v - d, dcnt := 0, flagT := false,
               tcnt := (s.tcnt + d + 1) % 65536 } ∧
    (∀ k ≤ d + 1, (runTicks p reqPin replyPin req t0 k s).replyPin = s.replyPin) := by
  induction d generalizing t0 r3v s with
  | zero =>
    have hhit' : req t0 = lvl := by simpa using hhit
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with pc := s.pc + 1, dcnt := 0, flagT := false, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hhit', pcSeq_succ hnw hlt]
    constructor
    · cases s; simp only [runTicks, hstep, Nat.sub_zero]; simp at hr3; subst hr3; rfl
    · intro k hk
      have hc : k = 0 ∨ k = 1 := by omega
      rcases hc with rfl | rfl <;> simp [runTicks, hstep]
  | succ d ih =>
    have hm0 : req t0 ≠ lvl := by simpa using hmiss 0 (Nat.zero_lt_succ d)
    have hbeq : (req t0 == lvl) = false := by simp [hm0]
    have hrv_ne : r3v ≠ 0 := by omega
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with r3 := r3v - 1, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hbeq, r3Fin, FullState.getReg, FullState.setReg,
            hr3, Nat.mod_eq_of_lt hr3_lt, hrv_ne,
            Nat.mod_eq_of_lt (show r3v - 1 < 65536 by omega)]
    have ht' : (s.tcnt + 1) % 65536 < 65536 := Nat.mod_lt _ (by decide)
    have ⟨hend, hpin⟩ := ih (t0 + 1) (r3v - 1) { s with r3 := r3v - 1, tcnt := (s.tcnt + 1) % 65536 }
      hdc hbank hnw hlt ht' rfl (by omega) (by omega) hdec
      (fun k hk => by
        have h1 : t0 + 1 + k = t0 + (k + 1) := by omega
        rw [h1]; exact hmiss (k + 1) (Nat.succ_lt_succ hk))
      (by rwa [show t0 + 1 + d = t0 + (d + 1) from by omega])
    constructor
    · rw [show d + 1 + 1 = (d + 1) + 1 from rfl, runTicks_succ, hstep, hend]
      have h1 : r3v - 1 - d = r3v - (d + 1) := by omega
      have h2 : ((s.tcnt + 1) % 65536 + d + 1) % 65536 = (s.tcnt + (d + 1) + 1) % 65536 := by omega
      simp [h1, h2]
    · intro k hk
      cases k with
      | zero => rfl
      | succ k =>
        rw [runTicks_succ, hstep]
        exact hpin k (by omega)

/-- Bounded `wait lvl pin REQUEST timeout r3`: NO edge in `r3 + 1` attempts
`[t0 .. t0 + r3]` → times out at `t0 + r3`, completing after `r3 + 1` ticks
with `flagT = true`. -/
private theorem runTicks_wait_timeout (p : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 r3v : Nat) (s : FullState) (lvl : Bool)
    (hdc : s.dcnt = 0) (hbank : s.pc / 256 = p.coreIdx)
    (hnw : s.pc ≠ p.wrapTop) (hlt : s.pc + 1 < 1024)
    (ht : s.tcnt < 65536) (hr3 : s.r3 = r3v) (hr3_lt : r3v < 65536)
    (hdec : decodeFullWord (p.fetch s.pc) = .waitPin lvl reqPin (some r3Fin) 0)
    (hmiss : ∀ k ≤ r3v, req (t0 + k) ≠ lvl) :
    runTicks p reqPin replyPin req t0 (r3v + 1) s =
      { s with pc := s.pc + 1, r3 := 0, dcnt := 0, flagT := true,
               tcnt := (s.tcnt + r3v + 1) % 65536 } ∧
    (∀ k ≤ r3v + 1, (runTicks p reqPin replyPin req t0 k s).replyPin = s.replyPin) := by
  induction r3v generalizing t0 s with
  | zero =>
    have hm0 : req t0 ≠ lvl := by simpa using hmiss 0 (Nat.le_refl 0)
    have hbeq : (req t0 == lvl) = false := by simp [hm0]
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with pc := s.pc + 1, dcnt := 0, flagT := true, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hbeq, r3Fin, FullState.getReg, hr3, pcSeq_succ hnw hlt]
    constructor
    · cases s; simp only [runTicks, hstep, Nat.add_zero]; simp at hr3; subst hr3; rfl
    · intro k hk
      have hc : k = 0 ∨ k = 1 := by omega
      rcases hc with rfl | rfl <;> simp [runTicks, hstep]
  | succ r3v ih =>
    have hm0 : req t0 ≠ lvl := by simpa using hmiss 0 (Nat.zero_le _)
    have hbeq : (req t0 == lvl) = false := by simp [hm0]
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { s with r3 := r3v, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hbeq, r3Fin, FullState.getReg, FullState.setReg,
            hr3, Nat.mod_eq_of_lt hr3_lt, Nat.mod_eq_of_lt (show r3v < 65536 by omega)]
    have ht' : (s.tcnt + 1) % 65536 < 65536 := Nat.mod_lt _ (by decide)
    have ⟨hend, hpin⟩ := ih (t0 + 1) { s with r3 := r3v, tcnt := (s.tcnt + 1) % 65536 }
      hdc hbank hnw hlt ht' rfl (by omega) hdec
      (fun k hk => by
        have h1 : t0 + 1 + k = t0 + (k + 1) := by omega
        rw [h1]; exact hmiss (k + 1) (Nat.succ_le_succ hk))
    constructor
    · rw [show r3v + 1 + 1 = (r3v + 1) + 1 from rfl, runTicks_succ, hstep, hend]
      have hm : ((s.tcnt + 1) % 65536 + r3v + 1) % 65536 = (s.tcnt + (r3v + 1) + 1) % 65536 := by omega
      simp [hm]
    · intro k hk
      cases k with
      | zero => rfl
      | succ k =>
        rw [runTicks_succ, hstep]
        exact hpin k (by omega)

/-- Self-loop `hold: jmp rd--, hold` (`sd = 0`): executes `n + 1` ticks while
holding `replyPin` constant, finishing at `pc + 1`. -/
private theorem runTicks_self_loop (p : ProgramImage) (reqPin replyPin : Nat)
    (req : Nat → Bool) (t0 n : Nat) (s : FullState) (rd : Fin 4)
    (hdc : s.dcnt = 0) (hbank : s.pc / 256 = p.coreIdx)
    (hnw : s.pc ≠ p.wrapTop) (hlt : s.pc + 1 < 1024)
    (ht : s.tcnt < 65536) (hr : s.getReg rd = n) (hn_lt : n < 65536)
    (hdec : decodeFullWord (p.fetch s.pc) = .jmp (.regDec rd) s.pc 0) :
    runTicks p reqPin replyPin req t0 (n + 1) s =
      { (s.setReg rd 65535) with pc := s.pc + 1, dcnt := 0, tcnt := (s.tcnt + n + 1) % 65536 } ∧
    (∀ k ≤ n + 1, (runTicks p reqPin replyPin req t0 k s).replyPin = s.replyPin) := by
  induction n generalizing t0 s with
  | zero =>
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { (s.setReg rd 65535) with pc := s.pc + 1, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hr, pcSeq_succ hnw hlt]
    constructor
    · simp [runTicks, hstep]
    · intro k hk
      have hc : k = 0 ∨ k = 1 := by omega
      rcases hc with rfl | rfl
      · rfl
      · simp [runTicks, hstep, setReg_replyPin]
  | succ n ih =>
    have hpc_lt : s.pc < 1024 := by omega
    have hstep : stepTick p reqPin replyPin s (req t0) =
        { (s.setReg rd n) with pc := s.pc, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } := by
      simp [stepTick, hdc, hbank, hdec, hr, Nat.mod_eq_of_lt hn_lt, Nat.mod_eq_of_lt hpc_lt]
    have ht' : (s.tcnt + 1) % 65536 < 65536 := Nat.mod_lt _ (by decide)
    have hr' : ({ (s.setReg rd n) with pc := s.pc, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } : FullState).getReg rd = n := by
      have hg : (s.setReg rd n).getReg rd = n % 65536 := getReg_setReg_self s rd n
      rw [Nat.mod_eq_of_lt (by omega)] at hg
      rcases rd with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ => exact hg
    have ⟨hend, hpin⟩ := ih (t0 + 1)
      { (s.setReg rd n) with pc := s.pc, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 }
      rfl hbank hnw hlt ht' hr' (by omega) hdec
    constructor
    · rw [show n + 1 + 1 = (n + 1) + 1 from rfl, runTicks_succ, hstep, hend]
      have hset : ({ (s.setReg rd n) with pc := s.pc, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } : FullState).setReg rd 65535 = { (s.setReg rd 65535) with pc := s.pc, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } := by
        rcases rd with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ => rfl
      rw [hset]
      have htm : ((s.tcnt + 1) % 65536 + n + 1) % 65536 = (s.tcnt + (n + 1) + 1) % 65536 := by omega
      simp [htm]
    · intro k hk
      cases k with
      | zero => rfl
      | succ k =>
        rw [runTicks_succ, hstep]
        have := hpin k (by omega)
        simpa [setReg_replyPin] using this

/-! ## Entry, Idle Qualifier & Glitch Rejection -/

/-- **Theorem 4 (Entry Reset to LOW & Idle):** Starting at `base + 0` (even with
arbitrary initial `replyPin`), one tick drives `replyPin = false` and enters
`idle = base + 1`. -/
theorem pulse_full_entry_to_idle (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (s : FullState) (reqNow : Bool)
    (hpc : s.pc = cert.prog.base) (hdc : s.dcnt = 0) :
    let s1 := stepTick cert.prog cert.requestPin cert.replyPin s reqNow
    s1.pc = cert.prog.base + 1 ∧ s1.dcnt = 0 ∧ s1.replyPin = false ∧
    s1.tcnt = (s.tcnt + 1) % 65536 := by
  have pc := parseCert hcert
  have hlt_rs : cert.prog.base < cert.replyStartPc := by have := pc.replyStart_eq; omega
  have ⟨hbank, h1024⟩ := prefix_in_bank pc (Nat.le_refl _) hlt_rs
  have ⟨hnw, hdec⟩ := checkInstrAt_inv pc.pre0
  simp only [Nat.add_zero] at hnw hdec
  simp [stepTick, hpc, hdc, hbank, hdec, pcSeq_succ hnw h1024]

/-- **Theorem 5 (Idle Qualifier Rejection on Glitch):** Starting at `idle`
(`base + 1`) with `replyPin = false` and `req t0 = false`, if a rising glitch
`req (t0 + 2 + g) = true` occurs at first index `g < quietTicks`, execution
bounces back to `idle` at tick `t0 + 4 + g` with `replyPin = false` on **every**
single tick. -/
theorem pulse_full_idle_glitch_rejects (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (t0 g : Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 1) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false) (_ht : s.tcnt < 65536)
    (hlow0 : req t0 = false)
    (hg_lt : g < cert.quietTicks)
    (hlow_pre : ∀ k < g, req (t0 + 2 + k) = false)
    (hglitch : req (t0 + 2 + g) = true) :
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req t0 (g + 4) s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (∀ k ≤ g + 4, (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).replyPin = false) := by
  have pc := parseCert hcert
  have hrs := pc.replyStart_eq
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 1 < cert.replyStartPc by omega)
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 2 < cert.replyStartPc by omega)
  have ⟨hb3, hl3⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 3 < cert.replyStartPc by omega)
  have ⟨hb4, hl4⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 4 < cert.replyStartPc by omega)
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pc.pre1
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pc.pre2
  have ⟨hnw3, hd3⟩ := checkInstrAt_inv pc.pre3
  have ⟨hnw4, hd4⟩ := checkInstrAt_inv pc.pre4
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req t0) =
      { s with pc := cert.prog.base + 2, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 } := by
    simp [stepTick, hpc, hdc, hb1, hd1, hlow0, pcSeq_succ hnw1 hl1]
  have hq_lt : cert.quietTicks - 1 < 65536 := by have := pc.quiet_le; omega
  let s1 : FullState := { s with pc := cert.prog.base + 2, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 }
  have hs2 : stepTick cert.prog cert.requestPin cert.replyPin s1 (req (t0 + 1)) =
      { s1 with pc := cert.prog.base + 3, r3 := cert.quietTicks - 1, dcnt := 0,
                tcnt := (s1.tcnt + 1) % 65536 } := by
    simp [s1, stepTick, hb2, hd2, r3Fin, FullState.setReg, Nat.mod_eq_of_lt hq_lt, pcSeq_succ hnw2 hl2]
  let s2 : FullState :=
    { s1 with pc := cert.prog.base + 3, r3 := cert.quietTicks - 1, dcnt := 0,
              tcnt := (s1.tcnt + 1) % 65536 }
  have ⟨hw_end, hw_pin⟩ := runTicks_wait_hit cert.prog cert.requestPin cert.replyPin
    req (t0 + 2) g (cert.quietTicks - 1) s2 true rfl hb3 hnw3 hl3
    (Nat.mod_lt _ (by decide)) rfl hq_lt (by omega) hd3
    (fun k hk => by rw [hlow_pre k hk]; decide) hglitch
  let s3 := runTicks cert.prog cert.requestPin cert.replyPin req (t0 + 2) (g + 1) s2
  have hs4 : stepTick cert.prog cert.requestPin cert.replyPin s3 (req (t0 + (2 + (g + 1)))) =
      { s3 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (s3.tcnt + 1) % 65536 } := by
    have hs3_eq : s3 = _ := hw_end
    rw [hs3_eq]
    simp [s2, stepTick, hb4, hd4, Nat.mod_eq_of_lt (show cert.prog.base + 1 < 1024 by omega)]
  have hsplit : g + 4 = 2 + (g + 1) + 1 := by omega
  have hrun2 : runTicks cert.prog cert.requestPin cert.replyPin req t0 2 s = s2 := by
    rw [show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs1, runTicks_succ, hs2, runTicks_zero]
  refine ⟨?_, ?_, ?_, ?_⟩
  · rw [hsplit, runTicks_add, runTicks_add, hrun2]
    rw [runTicks_succ, runTicks_zero, hs4]
  · rw [hsplit, runTicks_add, runTicks_add, hrun2]
    rw [runTicks_succ, runTicks_zero, hs4]
  · rw [hsplit, runTicks_add, runTicks_add, hrun2]
    rw [runTicks_succ, runTicks_zero, hs4]
    simpa [s3, hw_end, s2, s1] using hsil
  · intro k hk
    by_cases hk0 : k = 0
    · subst hk0; exact hsil
    by_cases hk1 : k = 1
    · subst hk1; simp [runTicks, hs1, hsil]
    by_cases hkw : k ≤ g + 3
    · have hk' : k = 2 + (k - 2) := by omega
      rw [hk', runTicks_add, hrun2]
      have := hw_pin (k - 2) (by omega)
      simpa [s2, s1] using this.trans hsil
    · have hk4 : k = g + 4 := by omega
      subst hk4
      rw [hsplit, runTicks_add, runTicks_add, hrun2, runTicks_succ, runTicks_zero, hs4]
      simpa [s3, hw_end, s2, s1] using hsil

/-- **Theorem 6 (Idle Qualifier Acceptance + Rising-Edge Sync):** Starting at
`idle` (`base + 1`) at tick `t0` with `req t0 = false`, if `req` stays `false`
for the entire `quietTicks`-tick qualifier `[t0 + 2 .. t0 + 1 + quietTicks]` and
for `gap` more ticks before rising to `true` at `e0 = t0 + 3 + quietTicks + gap`,
execution reaches `base + 7` (interval 0 entry) at exact tick `e0 + 2` with
`r0 = (s.tcnt + (e0 - t0) + 1) % 65536`, `dcnt = 0`, and `replyPin = false` on
**every** single tick. -/
theorem pulse_full_idle_qualify_accept (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (t0 gap : Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 1) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false) (_ht : s.tcnt < 65536)
    (hlow0 : req t0 = false)
    (hquiet : ∀ k < cert.quietTicks, req (t0 + 2 + k) = false)
    (hgap : ∀ k < gap, req (t0 + 3 + cert.quietTicks + k) = false)
    (hrise : req (t0 + 3 + cert.quietTicks + gap) = true) :
    let dt := 3 + cert.quietTicks + gap + 2
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req t0 dt s
    sf.pc = cert.prog.base + 7 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    sf.r0 = (s.tcnt + (3 + cert.quietTicks + gap) + 1) % 65536 ∧
    sf.tcnt = (s.tcnt + dt) % 65536 ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).replyPin = false) := by
  have pc := parseCert hcert
  have hrs := pc.replyStart_eq
  have hq1 := pc.quiet_ge
  have hq_lt : cert.quietTicks - 1 < 65536 := by have := pc.quiet_le; omega
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 1 < cert.replyStartPc by omega)
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 2 < cert.replyStartPc by omega)
  have ⟨hb3, hl3⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 3 < cert.replyStartPc by omega)
  have ⟨hb4, hl4⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 4 < cert.replyStartPc by omega)
  have ⟨hb5, hl5⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 5 < cert.replyStartPc by omega)
  have ⟨hb6, hl6⟩ := prefix_in_bank pc (by omega) (show cert.prog.base + 6 < cert.replyStartPc by omega)
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pc.pre1
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pc.pre2
  have ⟨hnw3, hd3⟩ := checkInstrAt_inv pc.pre3
  have ⟨hnw4, hd4⟩ := checkInstrAt_inv pc.pre4
  have ⟨hnw5, hd5⟩ := checkInstrAt_inv pc.pre5
  have ⟨hnw6, hd6⟩ := checkInstrAt_inv pc.pre6
  let s1 : FullState := { s with pc := cert.prog.base + 2, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req t0) = s1 := by
    simp [s1, stepTick, hpc, hdc, hb1, hd1, hlow0, pcSeq_succ hnw1 hl1]
  let s2 : FullState := { s1 with pc := cert.prog.base + 3, r3 := cert.quietTicks - 1, dcnt := 0,
                                  tcnt := (s1.tcnt + 1) % 65536 }
  have hs2 : stepTick cert.prog cert.requestPin cert.replyPin s1 (req (t0 + 1)) = s2 := by
    simp [s2, s1, stepTick, hb2, hd2, r3Fin, FullState.setReg, Nat.mod_eq_of_lt hq_lt, pcSeq_succ hnw2 hl2]
  have hrun2 : runTicks cert.prog cert.requestPin cert.replyPin req t0 2 s = s2 := by
    rw [show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs1, runTicks_succ, hs2, runTicks_zero]
  have ⟨hto_end, hto_pin⟩ := runTicks_wait_timeout cert.prog cert.requestPin cert.replyPin
    req (t0 + 2) (cert.quietTicks - 1) s2 true rfl hb3 hnw3 hl3
    (Nat.mod_lt _ (by decide)) rfl hq_lt hd3
    (fun k hk => by rw [hquiet k (by omega)]; decide)
  have hqeq : cert.quietTicks - 1 + 1 = cert.quietTicks := by omega
  let s3 : FullState := { s2 with pc := cert.prog.base + 4, r3 := 0, dcnt := 0, flagT := true,
                                  tcnt := (s2.tcnt + (cert.quietTicks - 1) + 1) % 65536 }
  have hrun3 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (2 + cert.quietTicks) s = s3 := by
    rw [runTicks_add, hrun2, ← hqeq]; exact hto_end
  let s4 : FullState := { s3 with pc := cert.prog.base + 5, dcnt := 0, tcnt := (s3.tcnt + 1) % 65536 }
  have hs4 : stepTick cert.prog cert.requestPin cert.replyPin s3 (req (t0 + (2 + cert.quietTicks))) = s4 := by
    simp [s4, s3, stepTick, hb4, hd4, pcSeq_succ hnw4 hl4]
  have hrun4 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (3 + cert.quietTicks) s = s4 := by
    rw [show 3 + cert.quietTicks = (2 + cert.quietTicks) + 1 from by omega, runTicks_add, hrun3,
        runTicks_succ, hs4, runTicks_zero]
  have ⟨hr_end, hr_pin⟩ := runTicks_wait_notimeout cert.prog cert.requestPin cert.replyPin
    req (t0 + (3 + cert.quietTicks)) gap s4 true rfl hb5 hnw5 hl5
    (Nat.mod_lt _ (by decide)) hd5
    (fun k hk => by
      have he : t0 + (3 + cert.quietTicks) + k = t0 + 3 + cert.quietTicks + k := by omega
      rw [he, hgap k hk]; decide)
    (by have he : t0 + (3 + cert.quietTicks) + gap = t0 + 3 + cert.quietTicks + gap := by omega
        rw [he]; exact hrise)
  let s5 : FullState := { s4 with pc := cert.prog.base + 6, dcnt := 0,
                                  tcnt := (s4.tcnt + gap + 1) % 65536 }
  have hrun5 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (3 + cert.quietTicks + (gap + 1)) s = s5 := by
    rw [runTicks_add, hrun4]; exact hr_end
  let s6 : FullState := { (s5.setReg ⟨0, by decide⟩ s5.tcnt) with pc := cert.prog.base + 7, dcnt := 0, tcnt := (s5.tcnt + 1) % 65536 }
  have hs6 : stepTick cert.prog cert.requestPin cert.replyPin s5
      (req (t0 + (3 + cert.quietTicks + (gap + 1)))) = s6 := by
    simp [s6, s5, stepTick, hb6, hd6, pcSeq_succ hnw6 hl6]
  have hdt : 3 + cert.quietTicks + gap + 2 = (3 + cert.quietTicks + (gap + 1)) + 1 := by omega
  have hrun6 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (3 + cert.quietTicks + gap + 2) s = s6 := by
    rw [hdt, runTicks_add, hrun5, runTicks_succ, hs6, runTicks_zero]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · rw [hrun6]
  · rw [hrun6]
  · rw [hrun6]; simpa [s6, s5, s4, s3, s2, s1, FullState.setReg] using hsil
  · rw [hrun6]; simp only [s6, s5, s4, s3, s2, s1, FullState.setReg]; omega
  · rw [hrun6]; simp only [s6, s5, s4, s3, s2, s1]; omega
  · intro k hk
    by_cases hk0 : k = 0
    · subst hk0; exact hsil
    by_cases hk1 : k = 1
    · subst hk1; simp [runTicks, hs1, s1, hsil]
    by_cases hk2 : k ≤ 2 + cert.quietTicks
    · rw [show k = 2 + (k - 2) from by omega, runTicks_add, hrun2]
      have := hto_pin (k - 2) (by omega)
      simpa [s2, s1] using this.trans hsil
    by_cases hk3 : k ≤ 3 + cert.quietTicks + gap + 1
    · rw [show k = (3 + cert.quietTicks) + (k - (3 + cert.quietTicks)) from by omega,
          runTicks_add, hrun4]
      have := hr_pin (k - (3 + cert.quietTicks)) (by omega)
      simpa [s4, s3, s2, s1] using this.trans hsil
    · have : k = 3 + cert.quietTicks + gap + 2 := by omega
      subst this; rw [hrun6]; simpa [s6, s5, s4, s3, s2, s1, FullState.setReg] using hsil

/-! ## Request Interval Matcher: Exact Accept + 3 Exhaustive Reject Proofs -/

private structure ParsedWin (p : ProgramImage) (reqPin idlePc idx : Nat) (w : ReqWindow) : Prop where
  lo_ge : 16 ≤ w.lo
  lo_le_hi : w.lo ≤ w.hi
  hi_le : w.hi ≤ 65520
  c0 : checkInstrAt p (p.base + 7 + 10 * idx + 0) (.ldi r3Fin w.hi 0) = .ok ()
  c1 : checkInstrAt p (p.base + 7 + 10 * idx + 1) (.waitPin (wantLevelOf idx) reqPin (some r3Fin) 0) = .ok ()
  c2 : checkInstrAt p (p.base + 7 + 10 * idx + 2) (.movTicks (currRegOf idx) 0) = .ok ()
  c3 : checkInstrAt p (p.base + 7 + 10 * idx + 3) (.jmp .isT idlePc 0) = .ok ()
  c4 : checkInstrAt p (p.base + 7 + 10 * idx + 4) (.movReg r2Fin (currRegOf idx) 0) = .ok ()
  c5 : checkInstrAt p (p.base + 7 + 10 * idx + 5) (.subReg r2Fin (prevRegOf idx) 0) = .ok ()
  c6 : checkInstrAt p (p.base + 7 + 10 * idx + 6) (.cmpImm r2Fin w.lo 0) = .ok ()
  c7 : checkInstrAt p (p.base + 7 + 10 * idx + 7) (.jmp .isC idlePc 0) = .ok ()
  c8 : checkInstrAt p (p.base + 7 + 10 * idx + 8) (.cmpImm r2Fin (w.hi + 1) 0) = .ok ()
  c9 : checkInstrAt p (p.base + 7 + 10 * idx + 9) (.jmp .notC idlePc 0) = .ok ()

private theorem parseWin {cert : PulseFullCert} (pc : ParsedCert cert)
    (i : Nat) (hi : i < cert.reqWindows.length) :
    ParsedWin cert.prog cert.requestPin (cert.prog.base + 1) i cert.reqWindows[i] := by
  have h := checkReqWindows_get pc.req_ok i hi
  simp only [Nat.zero_add] at h
  unfold checkReqWindow at h
  obtain ⟨hb, h⟩ := guardF_ok h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at hb
  split at h; · cases h
  rename_i c0
  split at h; · cases h
  rename_i c1
  split at h; · cases h
  rename_i c2
  split at h; · cases h
  rename_i c3
  split at h; · cases h
  rename_i c4
  split at h; · cases h
  rename_i c5
  split at h; · cases h
  rename_i c6
  split at h; · cases h
  rename_i c7
  split at h; · cases h
  rename_i c8
  exact ⟨hb.1.1, hb.1.2, hb.2, c0, c1, c2, c3, c4, c5, c6, c7, c8, h⟩

private theorem prev_ne_curr (i : Nat) : prevRegOf i ≠ currRegOf i := by
  unfold prevRegOf currRegOf; split <;> decide

private theorem r2_ne_curr (i : Nat) : r2Fin ≠ currRegOf i := by
  unfold r2Fin currRegOf; split <;> decide

private theorem r3_ne_prev (i : Nat) : r3Fin ≠ prevRegOf i := by
  unfold r3Fin prevRegOf; split <;> decide

private theorem curr_eq_prev_succ (i : Nat) : currRegOf i = prevRegOf (i + 1) := by
  unfold currRegOf prevRegOf
  have : (i + 1) % 2 = if i % 2 = 0 then 1 else 0 := by split <;> omega
  by_cases h : i % 2 = 0 <;> simp [h, this]

private theorem mod_sub_cancel (tbase edge width : Nat) (hw : width < 65536) :
    ((tbase + (edge + width) + 1) % 65536 + 65536 - (tbase + edge + 1) % 65536) % 65536 = width := by
  omega

/-- Shared post-`WAIT`-hit step trace through `cmp r2, lo` (6 ticks after `wait` completes:
`mov curr, ticks`, `jmp t, idle` (not taken), `mov r2, curr`, `sub r2, prev`, `cmp r2, lo`). -/
private theorem interval_after_hit_to_cmp_lo (cert : PulseFullCert) (pc : ParsedCert cert)
    (i : Nat) (hi : i < cert.reqWindows.length)
    (req : Nat → Bool) (tHit tbase edge width : Nat) (s : FullState)
    (hw_lt : width < 65536)
    (hpc : s.pc = cert.prog.base + 7 + 10 * i + 2) (hdc : s.dcnt = 0)
    (hft : s.flagT = false) (hsil : s.replyPin = false)
    (ht : s.tcnt = (tbase + (edge + width) + 1) % 65536)
    (hprev : s.getReg (prevRegOf i) = (tbase + edge + 1) % 65536) :
    let w := cert.reqWindows[i]
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req tHit 5 s
    sf.pc = cert.prog.base + 7 + 10 * i + 7 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    sf.r2 = width ∧ sf.flagC = decide (width < w.lo) ∧
    sf.getReg (currRegOf i) = (tbase + (edge + width) + 1) % 65536 ∧
    sf.tcnt = (tbase + (edge + width) + 6) % 65536 ∧
    (∀ k ≤ 5, (runTicks cert.prog cert.requestPin cert.replyPin req tHit k s).replyPin = false) := by
  have pw := parseWin pc i hi
  have hrs := pc.replyStart_eq
  let pc0 := cert.prog.base + 7 + 10 * i
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show pc0 + 2 < cert.replyStartPc by omega)
  have ⟨hb3, hl3⟩ := prefix_in_bank pc (by omega) (show pc0 + 3 < cert.replyStartPc by omega)
  have ⟨hb4, hl4⟩ := prefix_in_bank pc (by omega) (show pc0 + 4 < cert.replyStartPc by omega)
  have ⟨hb5, hl5⟩ := prefix_in_bank pc (by omega) (show pc0 + 5 < cert.replyStartPc by omega)
  have ⟨hb6, hl6⟩ := prefix_in_bank pc (by omega) (show pc0 + 6 < cert.replyStartPc by omega)
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pw.c2
  have ⟨hnw3, hd3⟩ := checkInstrAt_inv pw.c3
  have ⟨hnw4, hd4⟩ := checkInstrAt_inv pw.c4
  have ⟨hnw5, hd5⟩ := checkInstrAt_inv pw.c5
  have ⟨hnw6, hd6⟩ := checkInstrAt_inv pw.c6
  let s1 := { (s.setReg (currRegOf i) s.tcnt) with pc := pc0 + 3, dcnt := 0, tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req tHit) = s1 := by
    simp [s1, pc0, stepTick, hpc, hdc, hb2, hd2, pcSeq_succ hnw2 hl2]
  have hs1_ft : s1.flagT = false := by simp [s1, setReg_flagT, hft]
  let s2 := { s1 with pc := pc0 + 4, dcnt := 0, tcnt := (s1.tcnt + 1) % 65536 }
  have hs2 : stepTick cert.prog cert.requestPin cert.replyPin s1 (req (tHit + 1)) = s2 := by
    dsimp only [s2]
    rw [stepTick]
    simp [show s1.dcnt = 0 from rfl, show s1.pc = pc0 + 3 from rfl, hs1_ft, pc0, hb3, hd3, pcSeq_succ hnw3 hl3]
  have hs2_curr : s2.getReg (currRegOf i) = (tbase + (edge + width) + 1) % 65536 := by
    have hg : (s.setReg (currRegOf i) s.tcnt).getReg (currRegOf i) = s.tcnt % 65536 :=
      getReg_setReg_self _ _ _
    have : s.tcnt % 65536 = (tbase + (edge + width) + 1) % 65536 := by rw [ht]; omega
    rcases hcr : currRegOf i with ⟨cv, hcv⟩
    rw [hcr] at hg
    match cv, hcv with
    | 0, _ | 1, _ | 2, _ | 3, _ => simp [s2, s1, hcr, FullState.getReg] at hg ⊢; omega
  have hs2_prev : s2.getReg (prevRegOf i) = (tbase + edge + 1) % 65536 := by
    have hg : (s.setReg (currRegOf i) s.tcnt).getReg (prevRegOf i) = s.getReg (prevRegOf i) :=
      getReg_setReg_ne _ _ _ _ (prev_ne_curr i).symm
    rcases hpr : prevRegOf i with ⟨pv, hpv⟩
    rw [hpr] at hg hprev
    match pv, hpv with
    | 0, _ | 1, _ | 2, _ | 3, _ => simp [s2, s1, FullState.getReg] at hg hprev ⊢; omega
  let s3 := { (s2.setReg r2Fin (s2.getReg (currRegOf i))) with pc := pc0 + 5, dcnt := 0, tcnt := (s2.tcnt + 1) % 65536 }
  have hs3 : stepTick cert.prog cert.requestPin cert.replyPin s2 (req (tHit + 2)) = s3 := by
    simp [s3, s2, pc0, stepTick, hb4, hd4, pcSeq_succ hnw4 hl4]
  have hdiff : (s3.getReg r2Fin % 65536 + 65536 - s3.getReg (prevRegOf i) % 65536) % 65536 = width := by
    have hr2 : s3.getReg r2Fin = (tbase + (edge + width) + 1) % 65536 := by
      have : s3.getReg r2Fin = s2.getReg (currRegOf i) % 65536 := rfl
      rw [this, hs2_curr]; omega
    have hpr : s3.getReg (prevRegOf i) = (tbase + edge + 1) % 65536 := by
      have : r2Fin ≠ prevRegOf i := by unfold r2Fin prevRegOf; split <;> decide
      have hg := getReg_setReg_ne s2 r2Fin (prevRegOf i) (s2.getReg (currRegOf i)) this
      rcases hpm : prevRegOf i with ⟨pv, hpv⟩
      rw [hpm] at hg hs2_prev
      match pv, hpv with
      | 0, _ | 1, _ | 2, _ | 3, _ => simp [s3, FullState.getReg] at hg hs2_prev ⊢; omega
    rw [hr2, hpr]
    have := mod_sub_cancel tbase edge width hw_lt
    omega
  let s4 := { (s3.setReg r2Fin width) with pc := pc0 + 6, dcnt := 0, flagZ := decide (s3.getReg r2Fin % 65536 = s3.getReg (prevRegOf i) % 65536), flagC := decide (s3.getReg r2Fin % 65536 < s3.getReg (prevRegOf i) % 65536), tcnt := (s3.tcnt + 1) % 65536 }
  have hs4 : stepTick cert.prog cert.requestPin cert.replyPin s3 (req (tHit + 3)) = s4 := by
    simp [s4, s3, pc0, stepTick, hb5, hd5, pcSeq_succ hnw5 hl5, hdiff]
  have hlo_lt : cert.reqWindows[i].lo < 65536 := by have := pw.lo_le_hi; have := pw.hi_le; omega
  let s5 := { s4 with
              pc := pc0 + 7, dcnt := 0,
              flagZ := decide (width = cert.reqWindows[i].lo),
              flagC := decide (width < cert.reqWindows[i].lo),
              tcnt := (s4.tcnt + 1) % 65536 }
  have hs5 : stepTick cert.prog cert.requestPin cert.replyPin s4 (req (tHit + 4)) = s5 := by
    have hr2 : s4.getReg r2Fin = width := by
      simp [s4, r2Fin, FullState.getReg, FullState.setReg, Nat.mod_eq_of_lt hw_lt]
    simp [s5, s4, pc0, stepTick, hb6, hd6, pcSeq_succ hnw6 hl6, hr2,
          Nat.mod_eq_of_lt hw_lt, Nat.mod_eq_of_lt hlo_lt]
  have hrun : runTicks cert.prog cert.requestPin cert.replyPin req tHit 5 s = s5 := by
    simp [runTicks, hs1, hs2, hs3, hs4, hs5, Nat.add_assoc]
  have hsil1 : s1.replyPin = false := by simp [s1, setReg_replyPin, hsil]
  have hsil3 : s3.replyPin = false := by simp [s3, s2, setReg_replyPin, hsil1]
  have hsil4 : s4.replyPin = false := by simp [s4, setReg_replyPin, hsil3]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · rw [hrun]
  · rw [hrun]
  · rw [hrun]; exact hsil4
  · rw [hrun]; simp [s5, s4, r2Fin, FullState.setReg, Nat.mod_eq_of_lt hw_lt]
  · rw [hrun]
  · rw [hrun]
    have hne := r2_ne_curr i
    have hg1 := getReg_setReg_ne s2 r2Fin (currRegOf i) (s2.getReg (currRegOf i)) hne
    have hg2 := getReg_setReg_ne s3 r2Fin (currRegOf i) width hne
    rcases hcm : currRegOf i with ⟨cv, hcv⟩
    rw [hcm] at hg1 hg2 hs2_curr
    match cv, hcv with
    | 0, _ | 1, _ | 2, _ | 3, _ => simp [s5, s4, s3, hcm, FullState.getReg] at hg1 hg2 hs2_curr ⊢; omega
  · rw [hrun]; simp only [s5, s4, s3, s2, s1]; omega
  · intro k hk
    have hc : k = 0 ∨ k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 := by omega
    rcases hc with rfl | rfl | rfl | rfl | rfl | rfl <;>
      simp [runTicks, hs1, hs2, hs3, hs4, hs5, hsil, hsil1, show s2.replyPin = false from hsil1, hsil3, hsil4, show s5.replyPin = false from hsil4, Nat.add_assoc]

/-- **Theorem 7 (Single Request Interval Acceptance, Modulo-`2¹⁶` Wraparound Safe):**
For any interval `i < m` whose edge arrives at `edge + width` with
`lo_i ≤ width ≤ hi_i`, execution advances from `base + 7 + 10*i` (at tick
`edge + startOff`) to `base + 7 + 10*(i+1)` (at exact tick `edge + width + 9`),
latching `prevRegOf (i + 1) = (tbase + (edge + width) + 1) % 65536` and keeping
`replyPin = false` on **every** tick — even if `tcnt` wraps across `0xFFFF → 0x0000`. -/
theorem pulse_full_interval_accept (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (i : Nat) (hi : i < cert.reqWindows.length)
    (req : Nat → Bool) (tbase edge startOff width : Nat) (s : FullState)
    (hso_le : startOff ≤ 9)
    (hw_lo : cert.reqWindows[i].lo ≤ width)
    (hw_hi : width ≤ cert.reqWindows[i].hi)
    (hpc : s.pc = cert.prog.base + 7 + 10 * i) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false)
    (ht : s.tcnt = (tbase + edge + startOff) % 65536)
    (hprev : s.getReg (prevRegOf i) = (tbase + edge + 1) % 65536)
    (hmiss : ∀ t, edge + startOff + 1 ≤ t → t < edge + width → req t ≠ wantLevelOf i)
    (hhit : req (edge + width) = wantLevelOf i) :
    let dt := width - startOff + 9
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) dt s
    sf.pc = cert.prog.base + 7 + 10 * (i + 1) ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    sf.getReg (prevRegOf (i + 1)) = (tbase + (edge + width) + 1) % 65536 ∧
    sf.tcnt = (tbase + (edge + width) + 9) % 65536 ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) k s).replyPin = false) := by
  have pc := parseCert hcert
  have pw := parseWin pc i hi
  have hrs := pc.replyStart_eq
  let pc0 := cert.prog.base + 7 + 10 * i
  have hlo16 := pw.lo_ge
  have hhi_le := pw.hi_le
  have hw_lt : width < 65536 := by omega
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show pc0 < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show pc0 + 1 < cert.replyStartPc by omega)
  have ⟨hb7, hl7⟩ := prefix_in_bank pc (by omega) (show pc0 + 7 < cert.replyStartPc by omega)
  have ⟨hb8, hl8⟩ := prefix_in_bank pc (by omega) (show pc0 + 8 < cert.replyStartPc by omega)
  have ⟨hb9, hl9⟩ := prefix_in_bank pc (by omega) (show pc0 + 9 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pw.c0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pw.c1
  have ⟨hnw7, hd7⟩ := checkInstrAt_inv pw.c7
  have ⟨hnw8, hd8⟩ := checkInstrAt_inv pw.c8
  have ⟨hnw9, hd9⟩ := checkInstrAt_inv pw.c9
  let s1 : FullState := { s with pc := pc0 + 1, r3 := cert.reqWindows[i].hi, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req (edge + startOff)) = s1 := by
    simp [s1, pc0, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt (show cert.reqWindows[i].hi < 65536 by omega), pcSeq_succ hnw0 hl0]
  let d := width - (startOff + 1)
  have ⟨hw_end, hw_pin⟩ := runTicks_wait_hit cert.prog cert.requestPin cert.replyPin
    req (edge + startOff + 1) d cert.reqWindows[i].hi s1 (wantLevelOf i)
    rfl hb1 hnw1 hl1 (Nat.mod_lt _ (by decide)) rfl (by omega) (by omega) hd1
    (fun k hk => hmiss (edge + startOff + 1 + k) (by omega) (by omega))
    (by rwa [show edge + startOff + 1 + d = edge + width from by omega])
  let s2 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff + 1) (d + 1) s1
  have hs2_prev : s2.getReg (prevRegOf i) = (tbase + edge + 1) % 65536 := by
    rw [show s2 = _ from hw_end]
    rcases hpm : prevRegOf i with ⟨pv, hpv⟩
    have hne : pv ≠ 3 := by
      have := r3_ne_prev i; intro he; apply this; exact Fin.ext (by simp [r3Fin, hpm, he])
    match pv, hpv with
    | 0, _ | 1, _ | 2, _ =>
      simpa [s1, FullState.getReg, hpm] using hprev
    | 3, _ => exact absurd rfl hne
  have hs2_tcnt : s2.tcnt = (tbase + (edge + width) + 1) % 65536 := by
    rw [show s2 = _ from hw_end]; simp only [s1]; omega
  have hmid := interval_after_hit_to_cmp_lo cert pc i hi req (edge + width + 1)
    tbase edge width s2 hw_lt (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end])
    (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end]; exact hsil) hs2_tcnt hs2_prev
  let s7 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + width + 1) 5 s2
  obtain ⟨hs7_pc, hs7_dc, hs7_sil, hs7_r2, hs7_fc, hs7_curr, hs7_tc, hs7_pins⟩ := hmid
  have hfc_false : s7.flagC = false := by rw [hs7_fc]; simp [Nat.not_lt.mpr hw_lo]
  let s8 : FullState := { s7 with pc := pc0 + 8, dcnt := 0, tcnt := (s7.tcnt + 1) % 65536 }
  have hs8 : stepTick cert.prog cert.requestPin cert.replyPin s7 (req (edge + width + 6)) = s8 := by
    have hpc7 : s7.pc = pc0 + 7 := hs7_pc
    have hdc7 : s7.dcnt = 0 := hs7_dc
    dsimp only [s8]; rw [stepTick]
    simp [hdc7, hpc7, hfc_false, pc0, hb7, hd7, pcSeq_succ hnw7 hl7]
  have hhi1_lt : cert.reqWindows[i].hi + 1 < 65536 := by omega
  let s9 : FullState := { s8 with pc := pc0 + 9, dcnt := 0,
                                  flagZ := decide (width = cert.reqWindows[i].hi + 1),
                                  flagC := decide (width < cert.reqWindows[i].hi + 1),
                                  tcnt := (s8.tcnt + 1) % 65536 }
  have hs9 : stepTick cert.prog cert.requestPin cert.replyPin s8 (req (edge + width + 7)) = s9 := by
    dsimp only [s9]; rw [stepTick]
    simp [show s8.dcnt = 0 from rfl, show s8.pc = pc0 + 8 from rfl, show s8.getReg r2Fin = width from hs7_r2,
          pc0, hb8, hd8, Nat.mod_eq_of_lt hw_lt, Nat.mod_eq_of_lt hhi1_lt, pcSeq_succ hnw8 hl8]
  have hfc_true : s9.flagC = true := by simp [s9]; omega
  let s10 : FullState := { s9 with pc := pc0 + 10, dcnt := 0, tcnt := (s9.tcnt + 1) % 65536 }
  have hs10 : stepTick cert.prog cert.requestPin cert.replyPin s9 (req (edge + width + 8)) = s10 := by
    dsimp only [s10]; rw [stepTick]
    simp [show s9.dcnt = 0 from rfl, show s9.pc = pc0 + 9 from rfl, hfc_true, pc0, hb9, hd9, pcSeq_succ hnw9 hl9]
  have hrun_w : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (1 + (d + 1)) s = s2 := by
    rw [show (1 : Nat) + (d + 1) = (d + 1) + 1 from by omega, runTicks_succ, hs1]
  have hteq : edge + startOff + (1 + (d + 1)) = edge + width + 1 := by omega
  have hrun7 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 6) s = s7 := by
    rw [show width - startOff + 6 = (1 + (d + 1)) + 5 from by omega, runTicks_add, hrun_w, hteq]
  have hteq6 : edge + startOff + (width - startOff + 6) = edge + width + 6 := by omega
  have hrun10 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 9) s = s10 := by
    rw [show width - startOff + 9 = (width - startOff + 6) + 3 from by omega, runTicks_add, hrun7, hteq6]
    rw [show (3 : Nat) = 2 + 1 from rfl, runTicks_succ, hs8, show edge + width + 6 + 1 = edge + width + 7 from by omega, show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs9, show edge + width + 7 + 1 = edge + width + 8 from by omega, runTicks_succ, hs10, runTicks_zero]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · rw [hrun10]; simp [s10, pc0]; omega
  · rw [hrun10]
  · rw [hrun10]; exact hs7_sil
  · rw [hrun10, ← curr_eq_prev_succ i]
    have hreg : ∀ (st : FullState) (p1 p2 p3 t1 t2 t3 : Nat) (fz fc : Bool) (r : Fin 4),
        ({ { { st with pc := p1, dcnt := 0, tcnt := t1 } with pc := p2, dcnt := 0, flagZ := fz, flagC := fc, tcnt := t2 } with pc := p3, dcnt := 0, tcnt := t3 } : FullState).getReg r = st.getReg r := by
      intro st _ _ _ _ _ _ _ _ r; rcases r with ⟨rv, hrv⟩; match rv, hrv with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
    exact (hreg s7 _ _ _ _ _ _ _ _ (currRegOf i)).trans hs7_curr
  · rw [hrun10]; change (((s7.tcnt + 1) % 65536 + 1) % 65536 + 1) % 65536 = _; rw [hs7_tc]; omega
  · intro k hk
    by_cases hk0 : k = 0
    · subst hk0; exact hsil
    by_cases hk1 : k ≤ 1 + (d + 1)
    · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
      exact (hw_pin (k - 1) (by omega)).trans hsil
    by_cases hk2 : k ≤ width - startOff + 6
    · rw [show k = (1 + (d + 1)) + (k - (1 + (d + 1))) from by omega, runTicks_add, hrun_w, hteq]
      exact hs7_pins (k - (1 + (d + 1))) (by omega)
    · have hc : k = width - startOff + 7 ∨ k = width - startOff + 8 ∨ k = width - startOff + 9 := by omega
      rcases hc with rfl | rfl | rfl
      · rw [show width - startOff + 7 = (width - startOff + 6) + 1 from by omega,
            runTicks_add, hrun7, hteq6, runTicks_succ, hs8, runTicks_zero]; exact hs7_sil
      · rw [show width - startOff + 8 = (width - startOff + 6) + 2 from by omega,
            runTicks_add, hrun7, hteq6, show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs8, show edge + width + 6 + 1 = edge + width + 7 from by omega, runTicks_succ, hs9, runTicks_zero]; exact hs7_sil
      · rw [hrun10]; exact hs7_sil

/-- **Theorem 8 (Silent Rejection — Interval Too Short, `width < lo_i`):**
If the edge arrives early (`startOff + 1 ≤ width < lo_i`), `cmp r2, lo_i; jmp c, idle`
bounces directly back to `idle` at tick `edge + width + 7` with `replyPin = false`
on **every** single tick. -/
theorem pulse_full_interval_reject_short (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (i : Nat) (hi : i < cert.reqWindows.length)
    (req : Nat → Bool) (tbase edge startOff width : Nat) (s : FullState)
    (hso_le : startOff + 1 ≤ width)
    (hw_short : width < cert.reqWindows[i].lo)
    (hpc : s.pc = cert.prog.base + 7 + 10 * i) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false)
    (ht : s.tcnt = (tbase + edge + startOff) % 65536)
    (hprev : s.getReg (prevRegOf i) = (tbase + edge + 1) % 65536)
    (hmiss : ∀ t, edge + startOff + 1 ≤ t → t < edge + width → req t ≠ wantLevelOf i)
    (hhit : req (edge + width) = wantLevelOf i) :
    let dt := width - startOff + 7
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) dt s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) k s).replyPin = false) := by
  have pc := parseCert hcert
  have pw := parseWin pc i hi
  have hrs := pc.replyStart_eq
  let pc0 := cert.prog.base + 7 + 10 * i
  have hw_lt : width < 65536 := by have := pw.lo_le_hi; have := pw.hi_le; omega
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show pc0 < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show pc0 + 1 < cert.replyStartPc by omega)
  have ⟨hb7, hl7⟩ := prefix_in_bank pc (by omega) (show pc0 + 7 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pw.c0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pw.c1
  have ⟨hnw7, hd7⟩ := checkInstrAt_inv pw.c7
  let s1 : FullState := { s with pc := pc0 + 1, r3 := cert.reqWindows[i].hi, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req (edge + startOff)) = s1 := by
    simp [s1, pc0, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt (show cert.reqWindows[i].hi < 65536 by have := pw.hi_le; omega),
          pcSeq_succ hnw0 hl0]
  let d := width - (startOff + 1)
  have ⟨hw_end, hw_pin⟩ := runTicks_wait_hit cert.prog cert.requestPin cert.replyPin
    req (edge + startOff + 1) d cert.reqWindows[i].hi s1 (wantLevelOf i)
    rfl hb1 hnw1 hl1 (Nat.mod_lt _ (by decide)) rfl (by have := pw.hi_le; omega)
    (by have := pw.lo_le_hi; omega) hd1
    (fun k hk => hmiss (edge + startOff + 1 + k) (by omega) (by omega))
    (by rwa [show edge + startOff + 1 + d = edge + width from by omega])
  let s2 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff + 1) (d + 1) s1
  have hs2_prev : s2.getReg (prevRegOf i) = (tbase + edge + 1) % 65536 := by
    rw [show s2 = _ from hw_end]
    rcases hpm : prevRegOf i with ⟨pv, hpv⟩
    have hne : pv ≠ 3 := by
      have := r3_ne_prev i; intro he; apply this; exact Fin.ext (by simp [r3Fin, hpm, he])
    match pv, hpv with
    | 0, _ | 1, _ | 2, _ => simpa [s1, FullState.getReg, hpm] using hprev
    | 3, _ => exact absurd rfl hne
  have hs2_tcnt : s2.tcnt = (tbase + (edge + width) + 1) % 65536 := by
    rw [show s2 = _ from hw_end]; simp only [s1]; omega
  obtain ⟨hs7_pc, hs7_dc, hs7_sil, _, hs7_fc, _, _, hs7_pins⟩ :=
    interval_after_hit_to_cmp_lo cert pc i hi req (edge + width + 1)
      tbase edge width s2 hw_lt (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end])
      (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end]; exact hsil) hs2_tcnt hs2_prev
  let s7 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + width + 1) 5 s2
  have hfc_true : s7.flagC = true := by rw [hs7_fc]; simp [hw_short]
  let s8 : FullState := { s7 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (s7.tcnt + 1) % 65536 }
  have hs8 : stepTick cert.prog cert.requestPin cert.replyPin s7 (req (edge + width + 6)) = s8 := by
    have hpc7 : s7.pc = pc0 + 7 := hs7_pc
    have hdc7 : s7.dcnt = 0 := hs7_dc
    dsimp only [s8]; rw [stepTick]
    simp [hdc7, hpc7, hfc_true, pc0, hb7, hd7,
          Nat.mod_eq_of_lt (show cert.prog.base + 1 < 1024 by omega)]
  have hrun_w : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (1 + (d + 1)) s = s2 := by
    rw [show (1 : Nat) + (d + 1) = (d + 1) + 1 from by omega, runTicks_succ, hs1]
  have hteq : edge + startOff + (1 + (d + 1)) = edge + width + 1 := by omega
  have hrun7 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 6) s = s7 := by
    rw [show width - startOff + 6 = (1 + (d + 1)) + 5 from by omega, runTicks_add, hrun_w, hteq]
  have hteq6 : edge + startOff + (width - startOff + 6) = edge + width + 6 := by omega
  have hrun8 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 7) s = s8 := by
    rw [show width - startOff + 7 = (width - startOff + 6) + 1 from by omega,
        runTicks_add, hrun7, hteq6, runTicks_succ, hs8, runTicks_zero]
  refine ⟨by rw [hrun8], by rw [hrun8], by rw [hrun8]; exact hs7_sil, ?_⟩
  intro k hk
  by_cases hk0 : k = 0
  · subst hk0; exact hsil
  by_cases hk1 : k ≤ 1 + (d + 1)
  · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
    exact (hw_pin (k - 1) (by omega)).trans hsil
  by_cases hk2 : k ≤ width - startOff + 6
  · rw [show k = (1 + (d + 1)) + (k - (1 + (d + 1))) from by omega, runTicks_add, hrun_w, hteq]
    exact hs7_pins (k - (1 + (d + 1))) (by omega)
  · have : k = width - startOff + 7 := by omega
    subst this; rw [hrun8]; exact hs7_sil

/-- **Theorem 9 (Silent Rejection — Interval Too Long, No 16-Bit Aliasing):**
Because `checkPulseFullCert` enforces `hi_i ≤ 65520` and `startOff ≤ 9`, any edge
arriving after `hi_i` but before the `WAIT` timeout (`hi_i < width ≤ hi_i + startOff + 1`)
satisfies `width ≤ 65530 < 65536` — so `sub r2, prev` **cannot** wrap modulo `2¹⁶`
into `[lo_i, hi_i]`, and `cmp r2, hi_i + 1; jmp !c, idle` bounces directly back to
`idle` at tick `edge + width + 9` with `replyPin = false` on **every** tick. -/
theorem pulse_full_interval_reject_long (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (i : Nat) (hi : i < cert.reqWindows.length)
    (req : Nat → Bool) (tbase edge startOff width : Nat) (s : FullState)
    (hso_le : startOff ≤ 9)
    (hw_long : cert.reqWindows[i].hi < width)
    (hw_before_to : width ≤ cert.reqWindows[i].hi + startOff + 1)
    (hpc : s.pc = cert.prog.base + 7 + 10 * i) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false)
    (ht : s.tcnt = (tbase + edge + startOff) % 65536)
    (hprev : s.getReg (prevRegOf i) = (tbase + edge + 1) % 65536)
    (hmiss : ∀ t, edge + startOff + 1 ≤ t → t < edge + width → req t ≠ wantLevelOf i)
    (hhit : req (edge + width) = wantLevelOf i) :
    let dt := width - startOff + 9
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) dt s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) k s).replyPin = false) := by
  have pc := parseCert hcert
  have pw := parseWin pc i hi
  have hrs := pc.replyStart_eq
  let pc0 := cert.prog.base + 7 + 10 * i
  have hlo16 := pw.lo_ge
  have hlo_hi := pw.lo_le_hi
  have hhi_le := pw.hi_le
  -- Crucial anti-aliasing bound: hi ≤ 65520 and startOff ≤ 9 imply width ≤ 65530 < 65536!
  have hw_lt : width < 65536 := by omega
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show pc0 < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show pc0 + 1 < cert.replyStartPc by omega)
  have ⟨hb7, hl7⟩ := prefix_in_bank pc (by omega) (show pc0 + 7 < cert.replyStartPc by omega)
  have ⟨hb8, hl8⟩ := prefix_in_bank pc (by omega) (show pc0 + 8 < cert.replyStartPc by omega)
  have ⟨hb9, hl9⟩ := prefix_in_bank pc (by omega) (show pc0 + 9 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pw.c0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pw.c1
  have ⟨hnw7, hd7⟩ := checkInstrAt_inv pw.c7
  have ⟨hnw8, hd8⟩ := checkInstrAt_inv pw.c8
  have ⟨hnw9, hd9⟩ := checkInstrAt_inv pw.c9
  let s1 : FullState := { s with pc := pc0 + 1, r3 := cert.reqWindows[i].hi, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req (edge + startOff)) = s1 := by
    simp [s1, pc0, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt (show cert.reqWindows[i].hi < 65536 by omega), pcSeq_succ hnw0 hl0]
  let d := width - (startOff + 1)
  have ⟨hw_end, hw_pin⟩ := runTicks_wait_hit cert.prog cert.requestPin cert.replyPin
    req (edge + startOff + 1) d cert.reqWindows[i].hi s1 (wantLevelOf i)
    rfl hb1 hnw1 hl1 (Nat.mod_lt _ (by decide)) rfl (by omega) (by omega) hd1
    (fun k hk => hmiss (edge + startOff + 1 + k) (by omega) (by omega))
    (by rwa [show edge + startOff + 1 + d = edge + width from by omega])
  let s2 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff + 1) (d + 1) s1
  have hs2_prev : s2.getReg (prevRegOf i) = (tbase + edge + 1) % 65536 := by
    rw [show s2 = _ from hw_end]
    rcases hpm : prevRegOf i with ⟨pv, hpv⟩
    have hne : pv ≠ 3 := by
      have := r3_ne_prev i; intro he; apply this; exact Fin.ext (by simp [r3Fin, hpm, he])
    match pv, hpv with
    | 0, _ | 1, _ | 2, _ => simpa [s1, FullState.getReg, hpm] using hprev
    | 3, _ => exact absurd rfl hne
  have hs2_tcnt : s2.tcnt = (tbase + (edge + width) + 1) % 65536 := by
    rw [show s2 = _ from hw_end]; simp only [s1]; omega
  obtain ⟨hs7_pc, hs7_dc, hs7_sil, hs7_r2, hs7_fc, _, _, hs7_pins⟩ :=
    interval_after_hit_to_cmp_lo cert pc i hi req (edge + width + 1)
      tbase edge width s2 hw_lt (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end])
      (by rw [show s2 = _ from hw_end]) (by rw [show s2 = _ from hw_end]; exact hsil) hs2_tcnt hs2_prev
  let s7 := runTicks cert.prog cert.requestPin cert.replyPin req (edge + width + 1) 5 s2
  have hfc_false : s7.flagC = false := by rw [hs7_fc]; simp; omega
  let s8 : FullState := { s7 with pc := pc0 + 8, dcnt := 0, tcnt := (s7.tcnt + 1) % 65536 }
  have hs8 : stepTick cert.prog cert.requestPin cert.replyPin s7 (req (edge + width + 6)) = s8 := by
    have hpc7 : s7.pc = pc0 + 7 := hs7_pc
    have hdc7 : s7.dcnt = 0 := hs7_dc
    dsimp only [s8]; rw [stepTick]
    simp [hdc7, hpc7, hfc_false, pc0, hb7, hd7, pcSeq_succ hnw7 hl7]
  have hhi1_lt : cert.reqWindows[i].hi + 1 < 65536 := by omega
  let s9 : FullState := { s8 with pc := pc0 + 9, dcnt := 0,
                                  flagZ := decide (width = cert.reqWindows[i].hi + 1),
                                  flagC := decide (width < cert.reqWindows[i].hi + 1),
                                  tcnt := (s8.tcnt + 1) % 65536 }
  have hs9 : stepTick cert.prog cert.requestPin cert.replyPin s8 (req (edge + width + 7)) = s9 := by
    dsimp only [s9]; rw [stepTick]
    simp [show s8.dcnt = 0 from rfl, show s8.pc = pc0 + 8 from rfl, show s8.getReg r2Fin = width from hs7_r2,
          pc0, hb8, hd8, Nat.mod_eq_of_lt hw_lt, Nat.mod_eq_of_lt hhi1_lt, pcSeq_succ hnw8 hl8]
  have hfc2_false : s9.flagC = false := by simp [s9]; omega
  let s10 : FullState := { s9 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (s9.tcnt + 1) % 65536 }
  have hs10 : stepTick cert.prog cert.requestPin cert.replyPin s9 (req (edge + width + 8)) = s10 := by
    dsimp only [s10]; rw [stepTick]
    simp [show s9.dcnt = 0 from rfl, show s9.pc = pc0 + 9 from rfl, hfc2_false, pc0, hb9, hd9,
          Nat.mod_eq_of_lt (show cert.prog.base + 1 < 1024 by omega)]
  have hrun_w : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (1 + (d + 1)) s = s2 := by
    rw [show (1 : Nat) + (d + 1) = (d + 1) + 1 from by omega, runTicks_succ, hs1]
  have hteq : edge + startOff + (1 + (d + 1)) = edge + width + 1 := by omega
  have hrun7 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 6) s = s7 := by
    rw [show width - startOff + 6 = (1 + (d + 1)) + 5 from by omega, runTicks_add, hrun_w, hteq]
  have hteq6 : edge + startOff + (width - startOff + 6) = edge + width + 6 := by omega
  have hrun10 : runTicks cert.prog cert.requestPin cert.replyPin req (edge + startOff) (width - startOff + 9) s = s10 := by
    rw [show width - startOff + 9 = (width - startOff + 6) + 3 from by omega, runTicks_add, hrun7, hteq6]
    rw [show (3 : Nat) = 2 + 1 from rfl, runTicks_succ, hs8, show edge + width + 6 + 1 = edge + width + 7 from by omega, show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs9, show edge + width + 7 + 1 = edge + width + 8 from by omega, runTicks_succ, hs10, runTicks_zero]
  refine ⟨by rw [hrun10], by rw [hrun10], by rw [hrun10]; exact hs7_sil, ?_⟩
  intro k hk
  by_cases hk0 : k = 0
  · subst hk0; exact hsil
  by_cases hk1 : k ≤ 1 + (d + 1)
  · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
    exact (hw_pin (k - 1) (by omega)).trans hsil
  by_cases hk2 : k ≤ width - startOff + 6
  · rw [show k = (1 + (d + 1)) + (k - (1 + (d + 1))) from by omega, runTicks_add, hrun_w, hteq]
    exact hs7_pins (k - (1 + (d + 1))) (by omega)
  · have hc : k = width - startOff + 7 ∨ k = width - startOff + 8 ∨ k = width - startOff + 9 := by omega
    rcases hc with rfl | rfl | rfl
    · rw [show width - startOff + 7 = (width - startOff + 6) + 1 from by omega,
          runTicks_add, hrun7, hteq6, runTicks_succ, hs8, runTicks_zero]; exact hs7_sil
    · rw [show width - startOff + 8 = (width - startOff + 6) + 2 from by omega,
          runTicks_add, hrun7, hteq6, show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs8, show edge + width + 6 + 1 = edge + width + 7 from by omega, runTicks_succ, hs9, runTicks_zero]; exact hs7_sil
    · rw [hrun10]; exact hs7_sil

/-- **Theorem 10 (Silent Rejection — Missing Edge / Timeout):**
If no edge occurs during all `hi_i + 1` timeout attempts `[t0 + 1 .. t0 + 1 + hi_i]`,
`wait` times out with `t = true` and `jmp t, idle` bounces directly back to `idle`
after `hi_i + 4` ticks with `replyPin = false` on **every** tick. -/
theorem pulse_full_interval_reject_timeout (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (i : Nat) (hi : i < cert.reqWindows.length)
    (req : Nat → Bool) (t0 : Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 7 + 10 * i) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false)
    (hmiss : ∀ k ≤ cert.reqWindows[i].hi, req (t0 + 1 + k) ≠ wantLevelOf i) :
    let dt := cert.reqWindows[i].hi + 4
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req t0 dt s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).replyPin = false) := by
  have pc := parseCert hcert
  have pw := parseWin pc i hi
  have hrs := pc.replyStart_eq
  let pc0 := cert.prog.base + 7 + 10 * i
  have hhi_lt : cert.reqWindows[i].hi < 65536 := by have := pw.hi_le; omega
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show pc0 < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show pc0 + 1 < cert.replyStartPc by omega)
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show pc0 + 2 < cert.replyStartPc by omega)
  have ⟨hb3, hl3⟩ := prefix_in_bank pc (by omega) (show pc0 + 3 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pw.c0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pw.c1
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pw.c2
  have ⟨hnw3, hd3⟩ := checkInstrAt_inv pw.c3
  let s1 : FullState := { s with pc := pc0 + 1, r3 := cert.reqWindows[i].hi, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req t0) = s1 := by
    simp [s1, pc0, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt hhi_lt, pcSeq_succ hnw0 hl0]
  have ⟨hto_end, hto_pin⟩ := runTicks_wait_timeout cert.prog cert.requestPin cert.replyPin
    req (t0 + 1) cert.reqWindows[i].hi s1 (wantLevelOf i)
    rfl hb1 hnw1 hl1 (Nat.mod_lt _ (by decide)) rfl hhi_lt hd1 hmiss
  let s2 : FullState := { s1 with pc := pc0 + 2, r3 := 0, dcnt := 0, flagT := true,
                                  tcnt := (s1.tcnt + cert.reqWindows[i].hi + 1) % 65536 }
  let s3 : FullState := { (s2.setReg (currRegOf i) s2.tcnt) with pc := pc0 + 3, dcnt := 0, tcnt := (s2.tcnt + 1) % 65536 }
  have hs3 : stepTick cert.prog cert.requestPin cert.replyPin s2
      (req (t0 + (1 + (cert.reqWindows[i].hi + 1)))) = s3 := by
    simp [s3, s2, pc0, stepTick, hb2, hd2, pcSeq_succ hnw2 hl2]
  have hs3_ft : s3.flagT = true := by simp [s3, s2, setReg_flagT]
  let s4 : FullState := { s3 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (s3.tcnt + 1) % 65536 }
  have hs4 : stepTick cert.prog cert.requestPin cert.replyPin s3
      (req (t0 + (1 + (cert.reqWindows[i].hi + 1)) + 1)) = s4 := by
    dsimp only [s4]; rw [stepTick]
    simp [show s3.dcnt = 0 from rfl, show s3.pc = pc0 + 3 from rfl, hs3_ft, pc0, hb3, hd3,
          Nat.mod_eq_of_lt (show cert.prog.base + 1 < 1024 by omega)]
  have hrun2 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (1 + (cert.reqWindows[i].hi + 1)) s = s2 := by
    rw [show (1 : Nat) + (cert.reqWindows[i].hi + 1) = (cert.reqWindows[i].hi + 1) + 1 from by omega, runTicks_succ, hs1]; exact hto_end
  have hsil3 : s3.replyPin = false := by simp [s3, s2, s1, setReg_replyPin, hsil]
  have hrun4 : runTicks cert.prog cert.requestPin cert.replyPin req t0 (cert.reqWindows[i].hi + 4) s = s4 := by
    rw [show cert.reqWindows[i].hi + 4 = (1 + (cert.reqWindows[i].hi + 1)) + 2 from by omega,
        runTicks_add, hrun2, runTicks_succ, hs3, runTicks_succ, hs4, runTicks_zero]
  refine ⟨by rw [hrun4], by rw [hrun4], by rw [hrun4]; exact hsil3, ?_⟩
  intro k hk
  by_cases hk0 : k = 0
  · subst hk0; exact hsil
  by_cases hk1 : k ≤ 1 + (cert.reqWindows[i].hi + 1)
  · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
    exact (hto_pin (k - 1) (by omega)).trans hsil
  by_cases hk2 : k = cert.reqWindows[i].hi + 3
  · rw [hk2, show cert.reqWindows[i].hi + 3 = (1 + (cert.reqWindows[i].hi + 1)) + 1 from by omega,
        runTicks_add, hrun2, runTicks_succ, hs3, runTicks_zero]; exact hsil3
  · have : k = cert.reqWindows[i].hi + 4 := by omega
    subst this; rw [hrun4]; exact hsil3

/-! ## Turnaround Guard: Exact Accept & Glitch Rejection -/

/-- **Theorem 11 (Turnaround Guard Acceptance):** Starting at `turnPc` (`edge_m + 9`),
if `req` stays `false` throughout `[edge_m + 10 .. edge_m + turnaround - 2]`, execution
arrives at `replyStartPc` at **exact** tick `edge_m + turnaround` with `replyPin = false`
on **every** single tick. -/
theorem pulse_full_turnaround_accept (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (edgeM : Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 7 + 10 * cert.reqWindows.length)
    (hdc : s.dcnt = 0) (hsil : s.replyPin = false) (_ht : s.tcnt < 65536)
    (hlow : ∀ t, edgeM + 10 ≤ t → t ≤ edgeM + cert.turnaround - 2 → req t = false) :
    let dt := cert.turnaround - 9
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) dt s
    sf.pc = cert.replyStartPc ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    sf.tcnt = (s.tcnt + dt) % 65536 ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) k s).replyPin = false) := by
  have pc := parseCert hcert
  have hrs := pc.replyStart_eq
  have htge := pc.turn_ge
  have htle := pc.turn_le
  let tp := cert.prog.base + 7 + 10 * cert.reqWindows.length
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show tp < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show tp + 1 < cert.replyStartPc by omega)
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show tp + 2 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pc.turn0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pc.turn1
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pc.turn2
  let s1 : FullState := { s with pc := tp + 1, r3 := cert.turnaround - 12, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req (edgeM + 9)) = s1 := by
    simp [s1, tp, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt (show cert.turnaround - 12 < 65536 by omega), pcSeq_succ hnw0 hl0]
  have ⟨hto_end, hto_pin⟩ := runTicks_wait_timeout cert.prog cert.requestPin cert.replyPin
    req (edgeM + 10) (cert.turnaround - 12) s1 true rfl hb1 hnw1 hl1
    (Nat.mod_lt _ (by decide)) rfl (by omega) hd1
    (fun k hk => by rw [hlow (edgeM + 10 + k) (by omega) (by omega)]; decide)
  let s2 : FullState := { s1 with pc := tp + 2, r3 := 0, dcnt := 0, flagT := true,
                                  tcnt := (s1.tcnt + (cert.turnaround - 12) + 1) % 65536 }
  let s3 : FullState := { s2 with pc := tp + 3, dcnt := 0, tcnt := (s2.tcnt + 1) % 65536 }
  have hs3 : stepTick cert.prog cert.requestPin cert.replyPin s2
      (req (edgeM + 9 + (cert.turnaround - 10))) = s3 := by
    simp [s3, s2, tp, stepTick, hb2, hd2, pcSeq_succ hnw2 hl2]
  have hrun2 : runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) (cert.turnaround - 10) s = s2 := by
    rw [show cert.turnaround - 10 = (cert.turnaround - 12 + 1) + 1 from by omega,
        runTicks_succ, hs1]
    exact hto_end
  have hrun3 : runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) (cert.turnaround - 9) s = s3 := by
    rw [show cert.turnaround - 9 = (cert.turnaround - 10) + 1 from by omega,
        runTicks_add, hrun2, runTicks_succ, hs3, runTicks_zero]
  refine ⟨by rw [hrun3]; simp [s3, tp, hrs], by rw [hrun3], by rw [hrun3]; exact hsil, ?_, ?_⟩
  · rw [hrun3]; simp only [s3, s2, s1]; omega
  · intro k hk
    by_cases hk0 : k = 0
    · subst hk0; exact hsil
    by_cases hk1 : k ≤ cert.turnaround - 10
    · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
      exact (hto_pin (k - 1) (by omega)).trans hsil
    · have : k = cert.turnaround - 9 := by omega
      subst this; rw [hrun3]; exact hsil

/-- **Theorem 12 (Silent Rejection — Turnaround Guard Glitch):**
Any rising glitch `req (edgeM + 10 + g) = true` at first index
`g ≤ turnaround - 12` (i.e. inside `[edgeM + 10 .. edgeM + turnaround - 2]`)
bounces directly back to `idle` at tick `edgeM + 12 + g` with `replyPin = false`
on **every** single tick. -/
theorem pulse_full_turnaround_glitch_rejects (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (edgeM g : Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 7 + 10 * cert.reqWindows.length)
    (hdc : s.dcnt = 0) (hsil : s.replyPin = false)
    (hg_le : g ≤ cert.turnaround - 12)
    (hlow_pre : ∀ k < g, req (edgeM + 10 + k) = false)
    (hglitch : req (edgeM + 10 + g) = true) :
    let dt := g + 3
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) dt s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) k s).replyPin = false) := by
  have pc := parseCert hcert
  have hrs := pc.replyStart_eq
  have htge := pc.turn_ge
  have htle := pc.turn_le
  let tp := cert.prog.base + 7 + 10 * cert.reqWindows.length
  have ⟨hb0, hl0⟩ := prefix_in_bank pc (by omega) (show tp < cert.replyStartPc by omega)
  have ⟨hb1, hl1⟩ := prefix_in_bank pc (by omega) (show tp + 1 < cert.replyStartPc by omega)
  have ⟨hb2, hl2⟩ := prefix_in_bank pc (by omega) (show tp + 2 < cert.replyStartPc by omega)
  have ⟨hnw0, hd0⟩ := checkInstrAt_inv pc.turn0
  simp only [Nat.add_zero] at hnw0 hd0
  have ⟨hnw1, hd1⟩ := checkInstrAt_inv pc.turn1
  have ⟨hnw2, hd2⟩ := checkInstrAt_inv pc.turn2
  let s1 : FullState := { s with pc := tp + 1, r3 := cert.turnaround - 12, dcnt := 0,
                                 tcnt := (s.tcnt + 1) % 65536 }
  have hs1 : stepTick cert.prog cert.requestPin cert.replyPin s (req (edgeM + 9)) = s1 := by
    simp [s1, tp, stepTick, hpc, hdc, hb0, hd0, r3Fin, FullState.setReg,
          Nat.mod_eq_of_lt (show cert.turnaround - 12 < 65536 by omega), pcSeq_succ hnw0 hl0]
  have ⟨hw_end, hw_pin⟩ := runTicks_wait_hit cert.prog cert.requestPin cert.replyPin
    req (edgeM + 10) g (cert.turnaround - 12) s1 true rfl hb1 hnw1 hl1
    (Nat.mod_lt _ (by decide)) rfl (by omega) hg_le hd1
    (fun k hk => by rw [hlow_pre k hk]; decide) hglitch
  let s2 : FullState := { s1 with pc := tp + 2, r3 := cert.turnaround - 12 - g, dcnt := 0,
                                  flagT := false, tcnt := (s1.tcnt + g + 1) % 65536 }
  let s3 : FullState := { s2 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (s2.tcnt + 1) % 65536 }
  have hs3 : stepTick cert.prog cert.requestPin cert.replyPin s2
      (req (edgeM + 9 + (1 + (g + 1)))) = s3 := by
    simp [s3, s2, tp, stepTick, hb2, hd2,
          Nat.mod_eq_of_lt (show cert.prog.base + 1 < 1024 by omega)]
  have hrun2 : runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) (1 + (g + 1)) s = s2 := by
    rw [show (1 : Nat) + (g + 1) = (g + 1) + 1 from by omega, runTicks_succ, hs1]; exact hw_end
  have hrun3 : runTicks cert.prog cert.requestPin cert.replyPin req (edgeM + 9) (g + 3) s = s3 := by
    rw [show g + 3 = (1 + (g + 1)) + 1 from by omega, runTicks_add, hrun2,
        runTicks_succ, hs3, runTicks_zero]
  refine ⟨by rw [hrun3], by rw [hrun3], by rw [hrun3]; exact hsil, ?_⟩
  intro k hk
  by_cases hk0 : k = 0
  · subst hk0; exact hsil
  by_cases hk1 : k ≤ 1 + (g + 1)
  · rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
    exact (hw_pin (k - 1) (by omega)).trans hsil
  · have : k = g + 3 := by omega
    subst this; rw [hrun3]; exact hsil

/-! ## Reply Tail Waveform + Clean Return to `idle` -/

private theorem checkPulseSegments_widths {p : ProgramImage} {replyPin idx pc endPc : Nat}
    {segs : List PulseSegment}
    (h : checkPulseSegments p replyPin idx pc segs = .ok endPc) :
    ∀ s ∈ segs, 1 ≤ s.width ∧ s.width ≤ 65535 := by
  induction segs generalizing idx pc with
  | nil => intro s hs; cases hs
  | cons x xs ih =>
    unfold checkPulseSegments at h
    split at h; · cases h
    rename_i nxt hx
    unfold checkPulseSegment at hx
    dsimp only at hx
    unfold guardPulse at hx
    split at hx
    · rename_i hwb
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hwb
      intro s hs
      cases hs with
      | head => exact hwb
      | tail _ hmem => exact ih h s hmem
    · cases hx

private theorem run_reply_seg_full (p : ProgramImage) (reqPin replyPin segIdx pc nxt : Nat)
    (seg : PulseSegment) (req : Nat → Bool) (t0 : Nat) (s : FullState)
    (hcore : p.coreIdx < 4) (hlen : p.words.length ≤ 256)
    (hw1 : 1 ≤ seg.width) (hw2 : seg.width ≤ 65535)
    (hlo : p.base ≤ pc) (hhi : nxt < p.base + p.words.length)
    (hpc : s.pc = pc) (hdc : s.dcnt = 0) (_ht : s.tcnt < 65536)
    (hchk : checkReplySegFull p replyPin segIdx pc seg = .ok nxt) :
    let sf := runTicks p reqPin replyPin req t0 seg.width s
    sf.pc = nxt ∧ sf.dcnt = 0 ∧ sf.replyPin = seg.level ∧
    sf.tcnt = (s.tcnt + seg.width) % 65536 ∧
    (∀ k, 1 ≤ k → k ≤ seg.width →
      (runTicks p reqPin replyPin req t0 k s).replyPin = seg.level) := by
  unfold checkReplySegFull at hchk
  dsimp only at hchk
  split at hchk
  · rename_i hshort
    obtain ⟨hnw, hchk⟩ := guardF_ok hchk
    obtain ⟨hdec, hchk⟩ := guardF_ok hchk
    cases hchk
    simp only [bne_iff_ne, beq_iff_eq] at hnw hdec
    have hbank := bank_div_eq hlo (by omega) hlen
    have h1024 := pc_lt_1024 hcore hhi hlen
    have hsd : (seg.width - 1) % 256 = seg.width - 1 := Nat.mod_eq_of_lt (by omega)
    have hpin_lvl : (match (if seg.level then 1 else 0) with
                     | 0 => false | 1 => true | 2 => !s.replyPin | _ => s.replyPin) = seg.level := by
      cases seg.level <;> rfl
    let s1 : FullState := { s with pc := pc + 1, dcnt := seg.width - 1, replyPin := seg.level,
                                   tcnt := (s.tcnt + 1) % 65536 }
    have hs1 : stepTick p reqPin replyPin s (req t0) = s1 := by
      simp [s1, stepTick, hpc, hdc, hbank, hdec, pcSeq_succ hnw h1024, hsd, hpin_lvl]
    have ⟨hd_end, hd_pin⟩ := runTicks_delay p reqPin replyPin req (t0 + 1) (seg.width - 1) s1
      rfl (Nat.mod_lt _ (by decide))
    have hrun : runTicks p reqPin replyPin req t0 seg.width s =
        { s1 with dcnt := 0, tcnt := (s1.tcnt + (seg.width - 1)) % 65536 } := by
      rw [show seg.width = (seg.width - 1) + 1 from by omega, runTicks_succ, hs1]
      exact hd_end
    refine ⟨by rw [hrun], by rw [hrun], by rw [hrun], by rw [hrun]; simp only [s1]; omega, ?_⟩
    intro k hk1 hk2
    rw [show k = (k - 1) + 1 from by omega, runTicks_succ, hs1]
    exact hd_pin (k - 1) (by omega)
  · rename_i hlong
    obtain ⟨hnw0, hchk⟩ := guardF_ok hchk
    obtain ⟨hnw1, hchk⟩ := guardF_ok hchk
    obtain ⟨hnw2, hchk⟩ := guardF_ok hchk
    obtain ⟨hd0, hchk⟩ := guardF_ok hchk
    split at hchk
    · rename_i rd imm sd hdec1
      obtain ⟨himm, hchk⟩ := guardF_ok hchk
      obtain ⟨hd2, hchk⟩ := guardF_ok hchk
      cases hchk
      simp only [Bool.and_eq_true, bne_iff_ne, beq_iff_eq] at hnw0 hnw1 hnw2 hd0 himm hd2
      obtain ⟨rfl, rfl⟩ := himm
      have hb0 : pc / 256 = p.coreIdx := bank_div_eq hlo (by omega) hlen
      have hb1 : (pc + 1) / 256 = p.coreIdx := bank_div_eq (by omega) (by omega) hlen
      have hb2 : (pc + 2) / 256 = p.coreIdx := bank_div_eq (by omega) (by omega) hlen
      have hl0 : pc + 1 < 1024 := pc_lt_1024 hcore (by omega) hlen
      have hl1 : pc + 1 + 1 < 1024 := pc_lt_1024 hcore (by omega) hlen
      have hl2 : pc + 2 + 1 < 1024 := pc_lt_1024 hcore (by omega) hlen
      have hpin_lvl : (match (if seg.level then 1 else 0) with
                       | 0 => false | 1 => true | 2 => !s.replyPin | _ => s.replyPin) = seg.level := by
        cases seg.level <;> rfl
      let s1 : FullState := { s with pc := pc + 1, dcnt := 0, replyPin := seg.level,
                                     tcnt := (s.tcnt + 1) % 65536 }
      have hs1 : stepTick p reqPin replyPin s (req t0) = s1 := by
        simp [s1, stepTick, hpc, hdc, hb0, hd0, pcSeq_succ hnw0 hl0, hpin_lvl]
      let s2 : FullState := { (s1.setReg rd (seg.width - 3)) with pc := pc + 2, dcnt := 0, tcnt := (s1.tcnt + 1) % 65536 }
      have hs2 : stepTick p reqPin replyPin s1 (req (t0 + 1)) = s2 := by
        dsimp only [s2]; rw [stepTick]
        simp [show s1.dcnt = 0 from rfl, show s1.pc = pc + 1 from rfl, hb1, hdec1, pcSeq_succ hnw1 hl1]
      have hs2_rd : s2.getReg rd = seg.width - 3 := by
        have hgr : ∀ (st : FullState) (p' t' : Nat) (r : Fin 4),
            ({ st with pc := p', dcnt := 0, tcnt := t' } : FullState).getReg r = st.getReg r := by
          intro st _ _ r; rcases r with ⟨rv, hrv⟩; match rv, hrv with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
        rw [show s2.getReg rd = (s1.setReg rd (seg.width - 3)).getReg rd from hgr _ _ _ rd,
            getReg_setReg_self, Nat.mod_eq_of_lt (by omega)]
      have hs2_rp : s2.replyPin = seg.level := by simp [s2, s1, setReg_replyPin]
      have ⟨hl_end, hl_pin⟩ := runTicks_self_loop p reqPin replyPin req (t0 + 2)
        (seg.width - 3) s2 rd rfl hb2 hnw2 hl2 (Nat.mod_lt _ (by decide)) hs2_rd (by omega) hd2
      have hrun2 : runTicks p reqPin replyPin req t0 2 s = s2 := by
        rw [show (2 : Nat) = 1 + 1 from rfl, runTicks_succ, hs1, runTicks_succ, hs2, runTicks_zero]
      have hrun : runTicks p reqPin replyPin req t0 seg.width s = { (s2.setReg rd 65535) with pc := pc + 3, dcnt := 0, tcnt := (s2.tcnt + (seg.width - 3) + 1) % 65536 } := by
        conv => lhs; rw [show seg.width = 2 + (seg.width - 3 + 1) from by omega]
        rw [runTicks_add, hrun2]
        exact hl_end
      refine ⟨by rw [hrun], by rw [hrun], by rw [hrun]; simp [setReg_replyPin, hs2_rp],
              by rw [hrun]; simp only [s2, s1]; omega, ?_⟩
      intro k hk1 hk2
      by_cases hke1 : k = 1
      · subst hke1; simp [runTicks, hs1, s1]
      · rw [show k = 2 + (k - 2) from by omega, runTicks_add, hrun2]
        exact (hl_pin (k - 2) (by omega)).trans hs2_rp
    · cases hchk

private theorem run_reply_segs_full (p : ProgramImage) (reqPin replyPin idx pc endPc : Nat)
    (segs : List PulseSegment) (req : Nat → Bool) (t0 : Nat) (s : FullState)
    (hcore : p.coreIdx < 4) (hlen : p.words.length ≤ 256)
    (hw : ∀ seg ∈ segs, 1 ≤ seg.width ∧ seg.width ≤ 65535)
    (hlo : p.base ≤ pc) (hhi : endPc < p.base + p.words.length)
    (hpc : s.pc = pc) (hdc : s.dcnt = 0) (ht : s.tcnt < 65536)
    (hchk : checkReplySegsFull p replyPin idx pc segs = .ok endPc) :
    let tot := segmentsTicks segs
    let sf := runTicks p reqPin replyPin req t0 tot s
    sf.pc = endPc ∧ sf.dcnt = 0 ∧ sf.tcnt = (s.tcnt + tot) % 65536 ∧
    (∀ (k : Nat) (hk : k < segs.length) (dt : Nat),
      segmentStartTicks segs k < dt → dt ≤ segmentEndTicks segs k →
      (runTicks p reqPin replyPin req t0 dt s).replyPin = segs[k].level) := by
  induction segs generalizing idx pc t0 s with
  | nil =>
    simp [checkReplySegsFull] at hchk
    refine ⟨by simp [segmentsTicks, runTicks, hpc, hchk],
            by simp [segmentsTicks, runTicks, hdc],
            by simp [segmentsTicks, runTicks, Nat.mod_eq_of_lt ht],
            fun k hk => by simp at hk⟩
  | cons seg rest ih =>
    unfold checkReplySegsFull at hchk
    split at hchk; · cases hchk
    rename_i nxt hseg
    have hle_end := checkReplySegsFull_le hchk
    have ⟨hsw1, hsw2⟩ := hw seg (.head _)
    have hnxt_ge : pc ≤ nxt := by
      unfold checkReplySegFull at hseg
      dsimp only at hseg
      split at hseg
      · obtain ⟨_, hseg⟩ := guardF_ok hseg; obtain ⟨_, hseg⟩ := guardF_ok hseg; cases hseg; omega
      · obtain ⟨_, hseg⟩ := guardF_ok hseg; obtain ⟨_, hseg⟩ := guardF_ok hseg
        obtain ⟨_, hseg⟩ := guardF_ok hseg; obtain ⟨_, hseg⟩ := guardF_ok hseg
        split at hseg
        · obtain ⟨_, hseg⟩ := guardF_ok hseg; obtain ⟨_, hseg⟩ := guardF_ok hseg; cases hseg; omega
        · cases hseg
    obtain ⟨h1_pc, h1_dc, _, h1_tc, h1_pins⟩ :=
      run_reply_seg_full p reqPin replyPin idx pc nxt seg req t0 s hcore hlen hsw1 hsw2
        hlo (by omega) hpc hdc ht hseg
    let s1 := runTicks p reqPin replyPin req t0 seg.width s
    obtain ⟨h2_pc, h2_dc, h2_tc, h2_pins⟩ :=
      ih (idx + 1) nxt (t0 + seg.width) s1 (fun x hx => hw x (.tail _ hx))
        (by omega) h1_pc h1_dc (by rw [h1_tc]; exact Nat.mod_lt _ (by decide)) hchk
    have htot : segmentsTicks (seg :: rest) = seg.width + segmentsTicks rest := rfl
    refine ⟨?_, ?_, ?_, ?_⟩
    · rw [htot, runTicks_add]; exact h2_pc
    · rw [htot, runTicks_add]; exact h2_dc
    · rw [htot, runTicks_add, h2_tc, h1_tc]; omega
    · intro k hk dt hdt1 hdt2
      cases k with
      | zero =>
        simp only [segmentStartTicks, segmentEndTicks, List.take_zero, List.take_succ_cons,
                   segmentsTicks, Nat.add_zero] at hdt1 hdt2
        exact h1_pins dt (by omega) hdt2
      | succ k =>
        simp only [segmentStartTicks, segmentEndTicks, List.take_succ_cons, segmentsTicks] at hdt1 hdt2
        have hk' : k < rest.length := by simpa using hk
        rw [show dt = seg.width + (dt - seg.width) from by omega, runTicks_add]
        exact h2_pins k hk' (dt - seg.width) (by unfold segmentStartTicks; omega)
          (by unfold segmentEndTicks; omega)

/-- **Theorem 13 (Reply Tail Waveform + Return-to-LOW + `jmp idle`):**
Starting at `replyStartPc`, the reply phase emits the exact glitch-free waveform
for every segment `k`, returns `replyPin` to `false` on `totalReplyTicks + 1`,
and lands back at `idle = base + 1` on `totalReplyTicks + 2` with `replyPin = false`. -/
theorem pulse_full_reply_waveform (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (tReply : Nat) (s : FullState)
    (hpc : s.pc = cert.replyStartPc) (hdc : s.dcnt = 0) (ht : s.tcnt < 65536) :
    let tot := segmentsTicks cert.replySegs
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req tReply (tot + 2) s
    sf.pc = cert.prog.base + 1 ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    (runTicks cert.prog cert.requestPin cert.replyPin req tReply (tot + 1) s).replyPin = false ∧
    (∀ (k : Nat) (hk : k < cert.replySegs.length) (dt : Nat),
      segmentStartTicks cert.replySegs k < dt → dt ≤ segmentEndTicks cert.replySegs k →
      (runTicks cert.prog cert.requestPin cert.replyPin req tReply dt s).replyPin =
        cert.replySegs[k].level) := by
  have pc := parseCert hcert
  have hrc := pc.reply_cert_ok
  unfold checkPulseReplyCert PulseFullCert.toReplyCert at hrc
  dsimp only at hrc
  have hgu : ∀ {α : Type} {b : Bool} {e : PulseCertError} {k : Except PulseCertError α} {v : α},
      guardPulse b e k = .ok v → k = .ok v := by
    intro α b e k v h; unfold guardPulse at h; split at h; exact h; cases h
  have hrc := hgu (hgu (hgu (hgu (hgu (hgu (hgu (hgu (hgu hrc))))))))
  have hw : ∀ seg ∈ cert.replySegs, 1 ≤ seg.width ∧ seg.width ≤ 65535 := by
    split at hrc; · cases hrc
    rename_i hcs; exact checkPulseSegments_widths hcs
  have hrs_ge : cert.prog.base ≤ cert.replyStartPc := by have := pc.replyStart_eq; omega
  have hend_lt : cert.replyEndPc < cert.prog.base + cert.prog.words.length := by
    have := pc.end_in_bank; omega
  obtain ⟨he_pc, he_dc, _, he_pins⟩ :=
    run_reply_segs_full cert.prog cert.requestPin cert.replyPin 0 cert.replyStartPc cert.replyEndPc
      cert.replySegs req tReply s pc.coreIdx_lt pc.words_le hw hrs_ge hend_lt hpc hdc ht pc.reply_segs_ok
  let tot := segmentsTicks cert.replySegs
  let se := runTicks cert.prog cert.requestPin cert.replyPin req tReply tot s
  have hre_ge : cert.prog.base ≤ cert.replyEndPc :=
    Nat.le_trans hrs_ge (replyStart_le_end pc)
  have hbe := bank_div_eq hre_ge hend_lt pc.words_le
  have hbe1 : (cert.replyEndPc + 1) / 256 = cert.prog.coreIdx :=
    bank_div_eq (by omega) (by have := pc.end_in_bank; omega) pc.words_le
  have hle1 : cert.replyEndPc + 1 < 1024 := pc_lt_1024 pc.coreIdx_lt (by have := pc.end_in_bank; omega) pc.words_le
  let se1 : FullState := { se with pc := cert.replyEndPc + 1, dcnt := 0, replyPin := false,
                                   tcnt := (se.tcnt + 1) % 65536 }
  have hse1 : stepTick cert.prog cert.requestPin cert.replyPin se (req (tReply + tot)) = se1 := by
    have hpce : se.pc = cert.replyEndPc := he_pc
    have hdce : se.dcnt = 0 := he_dc
    dsimp only [se1]; rw [stepTick]
    simp [hdce, hpce, hbe, pc.end_pin, pcSeq_succ pc.end_no_wrap hle1]
  have hidle_lt : cert.prog.base + 1 < 1024 :=
    pc_lt_1024 pc.coreIdx_lt (by have := pc.replyStart_eq; have := replyStart_le_end pc; have := pc.end_in_bank; omega) pc.words_le
  let se2 : FullState := { se1 with pc := cert.prog.base + 1, dcnt := 0, tcnt := (se1.tcnt + 1) % 65536 }
  have hse2 : stepTick cert.prog cert.requestPin cert.replyPin se1 (req (tReply + (tot + 1))) = se2 := by
    dsimp only [se2]; rw [stepTick]
    simp [show se1.dcnt = 0 from rfl, show se1.pc = cert.replyEndPc + 1 from rfl,
          hbe1, pc.end_jmp, Nat.mod_eq_of_lt hidle_lt]
  have hr1 : runTicks cert.prog cert.requestPin cert.replyPin req tReply (tot + 1) s = se1 := by
    rw [runTicks_add, runTicks_succ, hse1, runTicks_zero]
  have hr2 : runTicks cert.prog cert.requestPin cert.replyPin req tReply (tot + 2) s = se2 := by
    rw [show tot + 2 = (tot + 1) + 1 from rfl, runTicks_add, hr1, runTicks_succ, hse2, runTicks_zero]
  exact ⟨by rw [hr2], by rw [hr2], by rw [hr2], by rw [hr1], he_pins⟩

/-! ## Multi-Interval Induction & Grand Whole-Program Acceptance Theorem -/

/-- Cumulative edge timestamps `edgeAt e0 widths k = e0 + ∑_{j < k} widths[j]`. -/
def edgeAt (e0 : Nat) (widths : List Nat) (k : Nat) : Nat :=
  e0 + (widths.take k).foldl (· + ·) 0

private theorem foldl_add_init (xs : List Nat) (a : Nat) :
    xs.foldl (· + ·) a = a + xs.foldl (· + ·) 0 := by
  induction xs generalizing a with
  | nil => simp
  | cons x xs ih =>
    simp only [List.foldl_cons, Nat.zero_add]
    rw [ih (a + x), ih x]; omega

theorem edgeAt_zero (e0 : Nat) (widths : List Nat) : edgeAt e0 widths 0 = e0 := by
  simp [edgeAt]

theorem edgeAt_succ (e0 : Nat) (widths : List Nat) (k : Nat) (hk : k < widths.length) :
    edgeAt e0 widths (k + 1) = edgeAt e0 widths k + widths[k] := by
  unfold edgeAt
  rw [List.take_succ_eq_append_getElem hk, List.foldl_append]
  simp only [List.foldl_cons, List.foldl_nil]
  omega

private theorem run_intervals_accept (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (tbase e0 : Nat) (widths : List Nat)
    (hlen : widths.length = cert.reqWindows.length)
    (hwin : ∀ (i : Nat) (hi : i < cert.reqWindows.length),
      cert.reqWindows[i].lo ≤ widths[i]'(by omega) ∧
      widths[i]'(by omega) ≤ cert.reqWindows[i].hi)
    (hmiss : ∀ (i : Nat), i < cert.reqWindows.length → ∀ (t : Nat),
      edgeAt e0 widths i + startOffOf i + 1 ≤ t → t < edgeAt e0 widths (i + 1) →
      req t ≠ wantLevelOf i)
    (hhit : ∀ (i : Nat), i < cert.reqWindows.length →
      req (edgeAt e0 widths (i + 1)) = wantLevelOf i)
    (n : Nat) (hn : n ≤ cert.reqWindows.length)
    (s0 : FullState)
    (hpc0 : s0.pc = cert.prog.base + 7) (hdc0 : s0.dcnt = 0)
    (hsil0 : s0.replyPin = false)
    (ht0 : s0.tcnt = (tbase + e0 + 2) % 65536)
    (hr0 : s0.r0 = (tbase + e0 + 1) % 65536) :
    let dt := edgeAt e0 widths n + startOffOf n - (e0 + 2)
    let sf := runTicks cert.prog cert.requestPin cert.replyPin req (e0 + 2) dt s0
    sf.pc = cert.prog.base + 7 + 10 * n ∧ sf.dcnt = 0 ∧ sf.replyPin = false ∧
    sf.getReg (prevRegOf n) = (tbase + edgeAt e0 widths n + 1) % 65536 ∧
    sf.tcnt = (tbase + edgeAt e0 widths n + startOffOf n) % 65536 ∧
    (∀ k ≤ dt, (runTicks cert.prog cert.requestPin cert.replyPin req (e0 + 2) k s0).replyPin = false) := by
  have pc := parseCert hcert
  induction n with
  | zero =>
    have hdt : edgeAt e0 widths 0 + startOffOf 0 - (e0 + 2) = 0 := by
      simp [edgeAt_zero, startOffOf]
    dsimp only
    rw [hdt, runTicks_zero, edgeAt_zero]
    simp only [Nat.mul_zero, Nat.add_zero, startOffOf, beq_self_eq_true, ↓reduceIte, prevRegOf, FullState.getReg]
    refine ⟨hpc0, hdc0, hsil0, hr0, ht0, fun k hk => ?_⟩
    have : k = 0 := by omega
    subst this; exact hsil0
  | succ n ih =>
    have hn_lt : n < cert.reqWindows.length := by omega
    obtain ⟨h_pc, h_dc, h_sil, h_prev, h_tc, h_pins⟩ := ih (by omega)
    let dt1 := edgeAt e0 widths n + startOffOf n - (e0 + 2)
    let sn := runTicks cert.prog cert.requestPin cert.replyPin req (e0 + 2) dt1 s0
    have he_ge : e0 ≤ edgeAt e0 widths n := by unfold edgeAt; omega
    have hso_ge : 2 ≤ startOffOf n := by unfold startOffOf; split <;> omega
    have hso_le : startOffOf n ≤ 9 := by unfold startOffOf; split <;> omega
    have ht_eq : e0 + 2 + dt1 = edgeAt e0 widths n + startOffOf n := by omega
    have ⟨hwl, hwh⟩ := hwin n hn_lt
    have he_succ := edgeAt_succ e0 widths n (by omega)
    have hpw := parseWin pc n hn_lt
    have hw_ge16 : 16 ≤ widths[n]'(by omega) := by have := hpw.lo_ge; omega
    obtain ⟨h2_pc, h2_dc, h2_sil, h2_prev, h2_tc, h2_pins⟩ :=
      pulse_full_interval_accept cert hcert n hn_lt req tbase (edgeAt e0 widths n)
        (startOffOf n) (widths[n]'(by omega)) sn hso_le hwl hwh h_pc h_dc h_sil h_tc h_prev
        (fun t ht1 ht2 => hmiss n hn_lt t ht1 (by omega))
        (by rw [← he_succ]; exact hhit n hn_lt)
    have hso_succ : startOffOf (n + 1) = 9 := rfl
    have hdt_eq : edgeAt e0 widths (n + 1) + startOffOf (n + 1) - (e0 + 2) =
                  dt1 + (widths[n]'(by omega) - startOffOf n + 9) := by
      rw [he_succ, hso_succ]; omega
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
    · rw [hdt_eq, runTicks_add, ht_eq]; exact h2_pc
    · rw [hdt_eq, runTicks_add, ht_eq]; exact h2_dc
    · rw [hdt_eq, runTicks_add, ht_eq]; exact h2_sil
    · rw [hdt_eq, runTicks_add, ht_eq, he_succ]; exact h2_prev
    · rw [hdt_eq, runTicks_add, ht_eq, he_succ, hso_succ]; exact h2_tc
    · intro k hk
      by_cases hk1 : k ≤ dt1
      · exact h_pins k hk1
      · rw [show k = dt1 + (k - dt1) from by omega, runTicks_add, ht_eq]
        exact h2_pins (k - dt1) (by omega)

/-- **Theorem 14 (Grand Whole-Program `pulse_teach` Acceptance, Silence & Reply):**
For **any** certificate accepted by `checkPulseFullCert`, **any** initial 16-bit
`tcnt` phase (including wraparound across `0xFFFF → 0x0000` mid-request!), and
**any** request waveform starting after `quietTicks` low ticks whose `m` interval
widths satisfy `lo_i ≤ widths[i] ≤ hi_i` followed by a clean `turnaround` gap:
1. `replyPin` stays strictly `false` on **every single tick** from `idle` (`t0`)
   through reply entry (`edgeM + turnaround`).
2. Execution enters `replyStartPc` at **exact** tick `edgeM + turnaround`.
3. Every reply segment `k` holds `replyPin = replySegs[k].level` glitch-free on
   every tick `segmentStartTicks k < dt ≤ segmentEndTicks k`.
4. `replyPin` returns to `false` at `edgeM + turnaround + totalReplyTicks + 1`.
5. Execution returns cleanly to `idle = base + 1` at
   `edgeM + turnaround + totalReplyTicks + 2` with `replyPin = false`. -/
theorem pulse_full_accept_and_reply (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (req : Nat → Bool) (t0 gap : Nat) (widths : List Nat) (s : FullState)
    (hpc : s.pc = cert.prog.base + 1) (hdc : s.dcnt = 0)
    (hsil : s.replyPin = false) (_ht : s.tcnt < 65536)
    (hlow0 : req t0 = false)
    (hquiet : ∀ k < cert.quietTicks, req (t0 + 2 + k) = false)
    (hgap : ∀ k < gap, req (t0 + 3 + cert.quietTicks + k) = false)
    (hrise : req (t0 + 3 + cert.quietTicks + gap) = true)
    (hlen : widths.length = cert.reqWindows.length)
    (hwin : ∀ (i : Nat) (hi : i < cert.reqWindows.length),
      cert.reqWindows[i].lo ≤ widths[i]'(by omega) ∧
      widths[i]'(by omega) ≤ cert.reqWindows[i].hi)
    (hmiss : ∀ (i : Nat), i < cert.reqWindows.length → ∀ (t : Nat),
      let e0 := t0 + 3 + cert.quietTicks + gap
      edgeAt e0 widths i + startOffOf i + 1 ≤ t → t < edgeAt e0 widths (i + 1) →
      req t ≠ wantLevelOf i)
    (hhit : ∀ (i : Nat), i < cert.reqWindows.length →
      let e0 := t0 + 3 + cert.quietTicks + gap
      req (edgeAt e0 widths (i + 1)) = wantLevelOf i)
    (hturn : ∀ t,
      let e0 := t0 + 3 + cert.quietTicks + gap
      let eM := edgeAt e0 widths cert.reqWindows.length
      eM + 10 ≤ t → t ≤ eM + cert.turnaround - 2 → req t = false) :
    let e0 := t0 + 3 + cert.quietTicks + gap
    let eM := edgeAt e0 widths cert.reqWindows.length
    let tReply := eM + cert.turnaround
    let tot := segmentsTicks cert.replySegs
    -- (1) Strictly silent on every tick through reply entry
    (∀ k ≤ tReply - t0,
      (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).replyPin = false) ∧
    -- (2) Exact reply entry timestamp
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0) s).pc =
      cert.replyStartPc ∧
    -- (3) Exact glitch-free reply waveform for every segment
    (∀ (k : Nat) (hk : k < cert.replySegs.length) (dt : Nat),
      segmentStartTicks cert.replySegs k < dt → dt ≤ segmentEndTicks cert.replySegs k →
      (runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0 + dt) s).replyPin =
        cert.replySegs[k].level) ∧
    -- (4) Clean return to LOW after final reply segment
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0 + tot + 1) s).replyPin =
      false ∧
    -- (5) Clean return to `idle` with `replyPin = false`
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0 + tot + 2) s).pc =
      cert.prog.base + 1 ∧
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0 + tot + 2) s).replyPin =
      false := by
  have pc := parseCert hcert
  let e0 := t0 + 3 + cert.quietTicks + gap
  let eM := edgeAt e0 widths cert.reqWindows.length
  let tReply := eM + cert.turnaround
  let tot := segmentsTicks cert.replySegs
  let dtIdle := 3 + cert.quietTicks + gap + 2
  obtain ⟨hi_pc, hi_dc, hi_sil, hi_r0, hi_tc, hi_pins⟩ :=
    pulse_full_idle_qualify_accept cert hcert req t0 gap s hpc hdc hsil _ht hlow0 hquiet hgap hrise
  let sIdle := runTicks cert.prog cert.requestPin cert.replyPin req t0 dtIdle s
  let tbase := (s.tcnt + 65536 - t0 % 65536) % 65536
  have ht_idle : sIdle.tcnt = (tbase + e0 + 2) % 65536 := by
    rw [hi_tc]; dsimp only [tbase, e0, dtIdle]; omega
  have hr_idle : sIdle.r0 = (tbase + e0 + 1) % 65536 := by
    rw [hi_r0]; dsimp only [tbase, e0]; omega
  let m := cert.reqWindows.length
  have hm_pos : m > 0 := pc.req_nonempty
  have hso_m : startOffOf m = 9 := by
    unfold startOffOf
    have hm_ne : m ≠ 0 := by omega
    simp [hm_ne]
  let dtInt := eM + 9 - (e0 + 2)
  have hrunInt := run_intervals_accept cert hcert req tbase e0 widths hlen hwin hmiss hhit
    m (Nat.le_refl _) sIdle hi_pc hi_dc hi_sil ht_idle hr_idle
  simp only [hso_m] at hrunInt
  obtain ⟨hm_pc, hm_dc, hm_sil, _, hm_tc, hm_pins⟩ := hrunInt
  let sM := runTicks cert.prog cert.requestPin cert.replyPin req (e0 + 2) dtInt sIdle
  have heM_ge : e0 ≤ eM := by unfold eM edgeAt; omega
  have hte0 : t0 + dtIdle = e0 + 2 := by dsimp only [dtIdle, e0]; omega
  have hrunM : runTicks cert.prog cert.requestPin cert.replyPin req t0 (dtIdle + dtInt) s = sM := by
    rw [runTicks_add, hte0]
  have ht_turn : t0 + (dtIdle + dtInt) = eM + 9 := by dsimp only [dtIdle, dtInt, e0]; omega
  obtain ⟨ht_pc, ht_dc, ht_sil, ht_tc, ht_pins⟩ :=
    pulse_full_turnaround_accept cert hcert req eM sM hm_pc hm_dc hm_sil
      (by rw [hm_tc]; exact Nat.mod_lt _ (by decide)) hturn
  let dtTurn := cert.turnaround - 9
  have hdt_tot : tReply - t0 = dtIdle + dtInt + dtTurn := by
    have := pc.turn_ge; dsimp only [tReply, dtIdle, dtInt, dtTurn, e0]; omega
  let sRep := runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0) s
  have hsRep_eq : sRep = runTicks cert.prog cert.requestPin cert.replyPin req (eM + 9) dtTurn sM := by
    dsimp only [sRep]; rw [hdt_tot, runTicks_add, hrunM, ht_turn]
  have ht_rep_eq : t0 + (tReply - t0) = tReply := by
    have := pc.turn_ge; dsimp only [tReply, e0]; omega
  obtain ⟨hr_pc, _, hr_sil, hr_low, hr_pins⟩ :=
    pulse_full_reply_waveform cert hcert req tReply sRep
      (by rw [hsRep_eq]; exact ht_pc) (by rw [hsRep_eq]; exact ht_dc)
      (by rw [hsRep_eq, ht_tc]; exact Nat.mod_lt _ (by decide))
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro k hk
    by_cases hk1 : k ≤ dtIdle
    · exact hi_pins k hk1
    by_cases hk2 : k ≤ dtIdle + dtInt
    · rw [show k = dtIdle + (k - dtIdle) from by omega, runTicks_add, hte0]
      exact hm_pins (k - dtIdle) (show k - dtIdle ≤ dtInt by omega)
    · rw [show k = (dtIdle + dtInt) + (k - (dtIdle + dtInt)) from by omega,
          runTicks_add, hrunM, ht_turn]
      exact ht_pins (k - (dtIdle + dtInt)) (show k - (dtIdle + dtInt) ≤ dtTurn by
        have : k ≤ dtIdle + dtInt + dtTurn := by rwa [← hdt_tot]
        omega)
  · rw [show runTicks cert.prog cert.requestPin cert.replyPin req t0 (tReply - t0) s = sRep from rfl,
        hsRep_eq]; exact ht_pc
  · intro k hk dt hdt1 hdt2
    rw [runTicks_add, ht_rep_eq]
    exact hr_pins k hk dt hdt1 hdt2
  · rw [show tReply - t0 + tot + 1 = (tReply - t0) + (tot + 1) from by omega,
        runTicks_add, ht_rep_eq]
    exact hr_low
  · rw [show tReply - t0 + tot + 2 = (tReply - t0) + (tot + 2) from by omega,
        runTicks_add, ht_rep_eq]
    exact hr_pc
  · rw [show tReply - t0 + tot + 2 = (tReply - t0) + (tot + 2) from by omega,
        runTicks_add, ht_rep_eq]
    exact hr_sil

end Wirelingo.PulseTeachFull
