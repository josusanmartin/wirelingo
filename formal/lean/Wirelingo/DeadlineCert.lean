import Wirelingo.PinOwnership

/-!
# Verified Deadline Certificate Checker for Wirelingo Cores

Self-contained operational semantics for the non-WAIT/non-table-read subset of
`src/pe_core.sv` + `src/pe_chip.sv` (reusing `Wirelingo.Divider`,
`Wirelingo.dividerStep`, `Wirelingo.SideSet`, and `Wirelingo.PinOwnership`),
paired with an executable Lean-verified certificate checker (`checkCert`) and
its general soundness theorem (`cert_sound`).

Design notes (trusted boundary):
* Instructions are decoded directly from raw 32-bit assembled words
  (`tools/pe/asm.py` / `docs/isa.md §5`).
* Termination is proved by a strictly decreasing natural-number ranking measure
  checked on every control-flow edge (`evalRank v r' < evalRank u r`), never by
  a vacuous `@loop max` assumption that discards non-terminating paths.
* Unsupported instructions (including `OP_WAIT`, `OP_HALT`, and `M_TBL` table
  reads) and blocking `OP_PULL` inside a certified transaction are explicitly
  rejected by `checkCert`.
* This proves properties of the manual Lean transition relation. Correspondence
  to `src/pe_core.sv` / `src/pe_chip.sv` is validated independently by Python
  cycle-model differential checks and RTL/netlist pin observations, not by
  machine-extracted SystemVerilog refinement.
-/

namespace Wirelingo

/-! ## Clock-Divider Schedule & Exact Floor/Ceiling Clock Bounds -/

/-- Exact clock offset of tick `k` starting from a tick clock (`cnt = 0`) with
initial fractional accumulator `f0 < 256`. -/
def tickClock (divInt divFrac f0 k : Nat) : Nat :=
  k * divInt + (f0 + k * divFrac) / 256

/-- Fractional accumulator at tick `k` starting from `f0 < 256`. -/
def tickPhase (divFrac f0 k : Nat) : Nat :=
  (f0 + k * divFrac) % 256

/-- Exact minimum project clocks for `n` ticks across all legal phases `f0 < 256`. -/
def tickToClkMin (divInt divFrac n : Nat) : Nat :=
  n * divInt + (n * divFrac) / 256

/-- Exact maximum project clocks for `n` ticks across all legal phases `f0 < 256`. -/
def tickToClkMax (divInt divFrac n : Nat) : Nat :=
  n * divInt + (n * divFrac + 255) / 256

theorem tickClock_zero (divInt divFrac f0 : Nat) (hf : f0 < 256) :
    tickClock divInt divFrac f0 0 = 0 := by
  simp [tickClock, Nat.div_eq_of_lt hf]

theorem tickPhase_zero (divFrac f0 : Nat) (hf : f0 < 256) :
    tickPhase divFrac f0 0 = f0 := by
  simp [tickPhase, Nat.mod_eq_of_lt hf]

theorem tickPhase_lt (divFrac f0 k : Nat) :
    tickPhase divFrac f0 k < 256 :=
  Nat.mod_lt _ (by decide)

theorem tickClock_add (divInt divFrac f0 k1 k2 : Nat) :
    tickClock divInt divFrac f0 (k1 + k2) =
      tickClock divInt divFrac f0 k1 +
        tickClock divInt divFrac (tickPhase divFrac f0 k1) k2 := by
  unfold tickClock tickPhase
  have hmul1 : (k1 + k2) * divInt = k1 * divInt + k2 * divInt := Nat.add_mul k1 k2 divInt
  have hmul2 : (k1 + k2) * divFrac = k1 * divFrac + k2 * divFrac := Nat.add_mul k1 k2 divFrac
  rw [hmul1, hmul2]
  have hdiv : (f0 + (k1 * divFrac + k2 * divFrac)) / 256 =
      (f0 + k1 * divFrac) / 256 + ((f0 + k1 * divFrac) % 256 + k2 * divFrac) / 256 := by
    omega
  omega

theorem tickPhase_add (divFrac f0 k1 k2 : Nat) :
    tickPhase divFrac f0 (k1 + k2) =
      tickPhase divFrac (tickPhase divFrac f0 k1) k2 := by
  unfold tickPhase
  have hmul : (k1 + k2) * divFrac = k1 * divFrac + k2 * divFrac := Nat.add_mul k1 k2 divFrac
  rw [hmul]
  omega

theorem tickClock_succ (divInt divFrac f0 k : Nat) :
    tickClock divInt divFrac f0 (k + 1) =
      tickClock divInt divFrac f0 k + divInt +
        (tickPhase divFrac f0 k + divFrac) / 256 := by
  rw [tickClock_add]
  unfold tickClock
  omega

theorem tickClock_strictMono (divInt divFrac f0 k1 k2 : Nat)
    (hd : 1 ≤ divInt) (hlt : k1 < k2) :
    tickClock divInt divFrac f0 k1 < tickClock divInt divFrac f0 k2 := by
  obtain ⟨m, rfl⟩ : ∃ m, k2 = k1 + (m + 1) := ⟨k2 - k1 - 1, by omega⟩
  rw [tickClock_add]
  unfold tickClock
  have : 1 ≤ (m + 1) * divInt := Nat.mul_le_mul (Nat.succ_le_succ (Nat.zero_le m)) hd
  omega

theorem tickClock_mono (divInt divFrac f0 k1 k2 : Nat) (hle : k1 ≤ k2) :
    tickClock divInt divFrac f0 k1 ≤ tickClock divInt divFrac f0 k2 := by
  obtain ⟨m, rfl⟩ : ∃ m, k2 = k1 + m := ⟨k2 - k1, by omega⟩
  rw [tickClock_add]
  omega

theorem tickClock_interval_bounds (divInt divFrac f0 k1 k2 : Nat)
    (hle : k1 ≤ k2) :
    tickToClkMin divInt divFrac (k2 - k1) ≤
      tickClock divInt divFrac f0 k2 - tickClock divInt divFrac f0 k1 ∧
    tickClock divInt divFrac f0 k2 - tickClock divInt divFrac f0 k1 ≤
      tickToClkMax divInt divFrac (k2 - k1) := by
  obtain ⟨n, rfl⟩ : ∃ n, k2 = k1 + n := ⟨k2 - k1, by omega⟩
  rw [tickClock_add]
  have hsub : k1 + n - k1 = n := by omega
  have hsub2 : tickClock divInt divFrac f0 k1 +
      tickClock divInt divFrac (tickPhase divFrac f0 k1) n -
      tickClock divInt divFrac f0 k1 =
      tickClock divInt divFrac (tickPhase divFrac f0 k1) n := by omega
  rw [hsub, hsub2]
  have hf : tickPhase divFrac f0 k1 < 256 := tickPhase_lt divFrac f0 k1
  unfold tickClock tickToClkMin tickToClkMax
  constructor <;> omega

theorem tickClock_bounds_tight_min (divInt divFrac n : Nat) :
    tickClock divInt divFrac 0 n = tickToClkMin divInt divFrac n := by
  simp [tickClock, tickToClkMin]

theorem tickClock_bounds_tight_max (divInt divFrac n : Nat) :
    tickClock divInt divFrac 255 n = tickToClkMax divInt divFrac n := by
  unfold tickClock tickToClkMax
  omega

/-! ## Bitwise Word Construction Linked to `SideSet` and `PinOwnership` -/

/-- Recursive bit-sum over `0 .. n-1` for proving bitwise extraction lemmas. -/
def bitSum (pred : Nat → Bool) : Nat → Nat
  | 0 => 0
  | n + 1 => bitSum pred n + if pred n then 2 ^ n else 0

/-- 32-bit word constructed via `List.range 32 |> foldl`, matching `SideSet.sideWord`
and `PinOwnership.ownerWord`. -/
def maskWord (pred : Nat → Bool) : Nat :=
  ((List.range 32).foldl
    (fun word pin => if pred pin then word + 2 ^ pin else word) 0) % (2 ^ 32)

private theorem foldl_range_bitSum (pred : Nat → Bool) :
    ∀ n acc,
      (List.range n).foldl
        (fun word pin => if pred pin then word + 2 ^ pin else word) acc =
      acc + bitSum pred n
  | 0, acc => by simp [bitSum]
  | n + 1, acc => by
    rw [List.range_succ, List.foldl_append, foldl_range_bitSum pred n acc]
    simp only [List.foldl_cons, List.foldl_nil, bitSum]
    cases pred n <;> simp [Nat.add_assoc]

private theorem bitSum_lt (pred : Nat → Bool) : ∀ n, bitSum pred n < 2 ^ n
  | 0 => by simp [bitSum]
  | n + 1 => by
    have ih := bitSum_lt pred n
    simp only [bitSum, Nat.pow_succ]
    cases pred n <;> simp <;> omega

private theorem bitSum_bit (pred : Nat → Bool) :
    ∀ n p, p < n → ((bitSum pred n / 2 ^ p) % 2 == 1) = pred p
  | 0, _, h => by omega
  | n + 1, p, h => by
    by_cases hpn : p = n
    · subst hpn
      have hlt : bitSum pred p < 2 ^ p := bitSum_lt pred p
      have hpos : 0 < 2 ^ p := Nat.pow_pos (by decide)
      cases hp : pred p with
      | false =>
        simp [bitSum, hp, Nat.div_eq_of_lt hlt]
      | true =>
        have hd : (bitSum pred p + 2 ^ p) / 2 ^ p = 1 := by
          rw [Nat.add_div_right _ hpos, Nat.div_eq_of_lt hlt]
        simp [bitSum, hp, hd]
    · have hlt : p < n := by omega
      have ih := bitSum_bit pred n p hlt
      have hexp : 2 ^ n = 2 ^ p * (2 * 2 ^ (n - p - 1)) := by
        calc 2 ^ n = 2 ^ (p + (1 + (n - p - 1))) := by congr 1; omega
          _ = 2 ^ p * (2 * 2 ^ (n - p - 1)) := by rw [Nat.pow_add, Nat.pow_add, Nat.pow_one]
      have hpos : 0 < 2 ^ p := Nat.pow_pos (by decide)
      cases hn : pred n with
      | false => simpa [bitSum, hn] using ih
      | true =>
        simp only [bitSum, hn, ↓reduceIte]
        rw [hexp, Nat.add_mul_div_left _ _ hpos]
        have hmod : (bitSum pred n / 2 ^ p + 2 * 2 ^ (n - p - 1)) % 2 =
            (bitSum pred n / 2 ^ p) % 2 := by omega
        rw [hmod]
        exact ih

theorem ownerWordBit_maskWord (pred : Nat → Bool) (p : Nat) (hp : p < 32) :
    ownerWordBit (maskWord pred) p = pred p := by
  unfold ownerWordBit maskWord
  rw [foldl_range_bitSum pred 32 0, Nat.zero_add]
  have hlt : bitSum pred 32 < 2 ^ 32 := bitSum_lt pred 32
  rw [Nat.mod_eq_of_lt hlt, Nat.mod_eq_of_lt hlt, Nat.mod_eq_of_lt hp]
  exact bitSum_bit pred 32 p hp

theorem ownerWordBit_sideWord (c : SideConfig) (value : Bool) (p : Nat) (hp : p < 32) :
    ownerWordBit (sideWord c value) p =
      (sideOffset c p < sideCount c &&
        (!value || (c.sd % 256 / 2 ^ (sideDelayBits c + sideOffset c p)) % 2 == 1)) := by
  exact ownerWordBit_maskWord
    (fun pin =>
      let j := sideOffset c pin
      j < sideCount c &&
        (!value || (c.sd % 256 / 2 ^ (sideDelayBits c + j)) % 2 == 1))
    p hp

theorem ownerWordBit_ownerWord (before lo hi : Nat) (w : Fin 4 → SideWrites)
    (p : Nat) (hp : p < 32) :
    ownerWordBit (ownerWord before lo hi w) p =
      ownerBit (ownerWordBit before p) (ownerAt lo hi p) p w := by
  exact ownerWordBit_maskWord
    (fun pin => ownerBit (ownerWordBit before pin) (ownerAt lo hi pin) pin w)
    p hp

/-! ## Raw 32-bit Instruction Decoding & Operational Semantics -/

structure ProgramImage where
  words : List Nat
  coreIdx : Nat
  entry : Nat
  wrapBottom : Nat
  wrapTop : Nat
  deriving DecidableEq, Repr

def ProgramImage.base (p : ProgramImage) : Nat := p.coreIdx * 256

def ProgramImage.fetch (p : ProgramImage) (pc : Nat) : Nat :=
  if pc / 256 == p.coreIdx then p.words[pc % 256]?.getD 0 else 0

def pcSeq (p : ProgramImage) (pc : Nat) : Nat :=
  if pc == p.wrapTop then p.wrapBottom else (pc + 1) % 1024

structure CoreConfig where
  divInt : Nat
  divFrac : Nat
  outBase : Nat
  outCount : Nat
  sideBase : Nat
  sideCount : Nat
  sideOpt : Bool
  sidePindir : Bool
  outShr : Bool
  autopull : Bool
  pullThresh : Nat
  fifoDepth : Nat
  txPin : Nat
  ownerLo : Nat
  ownerHi : Nat
  deriving DecidableEq, Repr

def coreSideConfig (cfg : CoreConfig) (sd : Nat) : SideConfig :=
  ⟨cfg.sideCount, cfg.sideBase, cfg.sideOpt, cfg.sidePindir, sd⟩

inductive JmpCond where
  | always
  | regZero (rd : Fin 4)
  | regNonZero (rd : Fin 4)
  | regDec (rd : Fin 4)
  | unsupported (cond sel : Nat)
  deriving DecidableEq, Repr

inductive DecodedInstr where
  | jmp (cond : JmpCond) (target : Nat) (sd : Nat)
  | inPins (count : Nat) (sd : Nat)
  | outPins (count : Nat) (sd : Nat)
  | outReg (rd : Fin 4) (count : Nat) (sd : Nat)
  | outNull (count : Nat) (sd : Nat)
  | pull (ifempty block : Bool) (sd : Nat)
  | movReg (rd : Fin 4) (mop src : Nat) (sd : Nat)
  | movOsr (mop src : Nat) (sd : Nat)
  | ldi (rd : Fin 4) (imm : Nat) (sd : Nat)
  | alu (aop : Nat) (rd : Fin 4) (useImm : Bool) (immOrRs : Nat) (sd : Nat)
  | pin (pinIdx : Nat) (action : Nat) (sd : Nat)
  | nop (sd : Nat)
  | tableRead (sd : Nat)
  | halt (sd : Nat)
  | wait (sd : Nat)
  | unsupported (op x sd : Nat)
  deriving DecidableEq, Repr

/-- Exact 32-bit instruction decoder matching `src/pe_core.sv` and `tools/pe/isa.py`. -/
def decodeWord (w : Nat) : DecodedInstr :=
  let op := (w / 2 ^ 27) % 32
  let sd := (w / 2 ^ 19) % 256
  let x := w % 2 ^ 19
  match op with
  | 0 => -- OP_JMP
    let cond := (x / 2 ^ 15) % 16
    let sel := (x / 2 ^ 10) % 32
    let tgt := x % 1024
    let rd : Fin 4 := ⟨sel % 4, Nat.mod_lt _ (by decide)⟩
    let jcond := match cond with
      | 0 => if sel == 1 then .unsupported 0 1 else .always
      | 1 => .regZero rd
      | 2 => .regNonZero rd
      | 3 => .regDec rd
      | _ => .unsupported cond sel
    .jmp jcond tgt sd
  | 1 => .wait sd -- OP_WAIT
  | 2 => -- OP_IN
    let src := (x / 2 ^ 15) % 16
    let cntRaw := x % 32
    let n := if cntRaw == 0 then 32 else cntRaw
    if src == 4 then .inPins n sd else .unsupported op x sd
  | 3 => -- OP_OUT
    let dst := (x / 2 ^ 15) % 16
    let cntRaw := x % 32
    let n := if cntRaw == 0 then 32 else cntRaw
    if dst == 4 then .outPins n sd
    else if h : dst < 4 then .outReg ⟨dst, h⟩ n sd
    else if dst == 8 then .outNull n sd
    else .unsupported op x sd
  | 5 => -- OP_PULL
    let ifempty := (x / 2 ^ 18) % 2 == 1
    let block := (x / 2 ^ 17) % 2 == 1
    .pull ifempty block sd
  | 6 => -- OP_MOV
    let dst := (x / 2 ^ 15) % 16
    let mop := (x / 2 ^ 13) % 4
    let src := (x / 2 ^ 9) % 16
    if mop == 3 then .tableRead sd
    else if dst == 8 && mop == 0 && src == 8 then .nop sd
    else if h : dst < 4 then .movReg ⟨dst, h⟩ mop src sd
    else if dst == 7 then .movOsr mop src sd
    else .unsupported op x sd
  | 8 => -- OP_LDI
    if (x / 2 ^ 18) % 2 == 1 then .unsupported op x sd -- CMPW excluded
    else
      let rd : Fin 4 := ⟨(x / 2 ^ 16) % 4, Nat.mod_lt _ (by decide)⟩
      let imm := x % 65536
      .ldi rd imm sd
  | 9 => -- OP_ALU
    let aop := (x / 2 ^ 16) % 8
    let rd : Fin 4 := ⟨(x / 2 ^ 14) % 4, Nat.mod_lt _ (by decide)⟩
    let useImm := (x / 2 ^ 13) % 2 == 1
    let immOrRs := x % 8192
    .alu aop rd useImm immOrRs sd
  | 10 => -- OP_PIN
    let action := (x / 2 ^ 17) % 4
    let pinIdx := x % 32
    .pin pinIdx action sd
  | 12 => .halt sd -- OP_HALT
  | _ => .unsupported op x sd

def instrSd : DecodedInstr → Nat
  | .jmp _ _ sd => sd
  | .inPins _ sd => sd
  | .outPins _ sd => sd
  | .outReg _ _ sd => sd
  | .outNull _ sd => sd
  | .pull _ _ sd => sd
  | .movReg _ _ _ sd => sd
  | .movOsr _ _ sd => sd
  | .ldi _ _ sd => sd
  | .alu _ _ _ _ sd => sd
  | .pin _ _ sd => sd
  | .nop sd => sd
  | .tableRead sd => sd
  | .halt sd => sd
  | .wait sd => sd
  | .unsupported _ _ sd => sd

def instrDelay (cfg : CoreConfig) (i : DecodedInstr) : Nat :=
  sideDelay (coreSideConfig cfg (instrSd i))

structure CoreState where
  pc : Nat
  r0 : Nat
  r1 : Nat
  r2 : Nat
  r3 : Nat
  osr : Nat
  osrCnt : Nat
  txFifo : List Nat
  divider : Divider
  dcnt : Nat
  halted : Bool
  fault : Bool
  stalled : Bool
  pinOut : Nat
  deriving DecidableEq, Repr

def resetCoreState (coreIdx : Nat) : CoreState :=
  ⟨coreIdx * 256, 0, 0, 0, 0, 0, 32, [], ⟨0, 0⟩, 0, false, false, false, 0⟩

def readReg (s : CoreState) (rd : Fin 4) : Nat :=
  match rd.val with
  | 0 => s.r0
  | 1 => s.r1
  | 2 => s.r2
  | _ => s.r3

def writeReg (s : CoreState) (rd : Fin 4) (v : Nat) : CoreState :=
  let v16 := v % 65536
  match rd.val with
  | 0 => { s with r0 := v16 }
  | 1 => { s with r1 := v16 }
  | 2 => { s with r2 := v16 }
  | _ => { s with r3 := v16 }

theorem readReg_writeReg_self (s : CoreState) (rd : Fin 4) (v : Nat) :
    readReg (writeReg s rd v) rd = v % 65536 := by
  rcases rd with ⟨val, hval⟩
  match val, hval with
  | 0, _ => rfl
  | 1, _ => rfl
  | 2, _ => rfl
  | 3, _ => rfl

theorem readReg_writeReg_other (s : CoreState) (rd1 rd2 : Fin 4) (v : Nat)
    (hne : rd1 ≠ rd2) :
    readReg (writeReg s rd1 v) rd2 = readReg s rd2 := by
  rcases rd1 with ⟨v1, hv1⟩
  rcases rd2 with ⟨v2, hv2⟩
  have hne' : v1 ≠ v2 := fun h => hne (Fin.ext h)
  match v1, hv1, v2, hv2 with
  | 0, _, 0, _ => exact absurd rfl hne'
  | 0, _, 1, _ => rfl
  | 0, _, 2, _ => rfl
  | 0, _, 3, _ => rfl
  | 1, _, 0, _ => rfl
  | 1, _, 1, _ => exact absurd rfl hne'
  | 1, _, 2, _ => rfl
  | 1, _, 3, _ => rfl
  | 2, _, 0, _ => rfl
  | 2, _, 1, _ => rfl
  | 2, _, 2, _ => exact absurd rfl hne'
  | 2, _, 3, _ => rfl
  | 3, _, 0, _ => rfl
  | 3, _, 1, _ => rfl
  | 3, _, 2, _ => rfl
  | 3, _, 3, _ => exact absurd rfl hne'

structure CycleEnv where
  rstN : Bool
  enable : Bool
  restart : Bool
  hostPush : Option Nat
  hostPcWrite : Option Nat
  hostCfgWrite : Bool
  hostImemWrite : Bool
  hostPoutWrite : Bool
  hostPoutVal : Nat
  lineMaskTx : Bool
  odMaskTx : Bool
  otherPinWrites : Fin 4 → SideWrites

/-- Explicit per-cycle environment contract `A`.
Guarantees reset/enable continuity, stable image/config, no host POUT override,
and push-pull ownership of `txPin` with line overlay disabled. Notice
`otherPinWrites` and `hostPush` are intentionally unconstrained here. -/
def EnvContractStep (env : CycleEnv) : Prop :=
  env.rstN = true ∧
  env.enable = true ∧
  env.restart = false ∧
  env.hostPcWrite = none ∧
  env.hostCfgWrite = false ∧
  env.hostImemWrite = false ∧
  env.hostPoutWrite = false ∧
  env.lineMaskTx = false ∧
  env.odMaskTx = false

def EnvContract (env : Nat → CycleEnv) : Prop :=
  ∀ t, EnvContractStep (env t)

/-- Post-routing digital TX pin observation (`pe_chip.sv` eff_out / uo_out / uio_out). -/
def observedTxPin (cfg : CoreConfig) (s : CoreState) (env : CycleEnv) : Bool :=
  if env.lineMaskTx || env.odMaskTx then false else ownerWordBit s.pinOut cfg.txPin

def outPinWrites (cfg : CoreConfig) (data : Nat) (en : Bool) : SideWrites :=
  if en then
    let cnt := min cfg.outCount 32
    let m := maskWord (fun p => (p + 32 - cfg.outBase % 32) % 32 < cnt)
    let v := maskWord (fun p =>
      let j := (p + 32 - cfg.outBase % 32) % 32
      j < cnt && (data / 2 ^ j) % 2 == 1)
    ⟨m, v, 0, 0⟩
  else ⟨0, 0, 0, 0⟩

def combineWrites (main side : SideWrites) : SideWrites :=
  let outEn := maskWord (fun p => ownerWordBit main.outEn p || ownerWordBit side.outEn p)
  let outVal := maskWord (fun p =>
    if ownerWordBit side.outEn p then ownerWordBit side.outVal p
    else ownerWordBit main.outVal p)
  ⟨outEn, outVal, 0, 0⟩

structure ExecResult where
  exec : Bool
  complete : Bool
  jumpTarget : Option Nat
  regWrite : Option (Fin 4 × Nat)
  osrWrite : Option (Nat × Nat)
  txPop : Bool
  mainWrites : SideWrites
  setHalted : Bool

def pullThreshold (cfg : CoreConfig) : Nat :=
  if cfg.pullThresh % 32 == 0 then 32 else cfg.pullThresh % 32

def rev32 (v : Nat) : Nat :=
  (List.range 32).foldl
    (fun acc k => if (v / 2 ^ (31 - k)) % 2 == 1 then acc + 2 ^ k else acc) 0

def evalMovSrc (s : CoreState) (mop src : Nat) : Nat :=
  let raw := match src % 16 with
    | 0 => s.r0 % 65536
    | 1 => s.r1 % 65536
    | 2 => s.r2 % 65536
    | 3 => s.r3 % 65536
    | 7 => s.osr % 2 ^ 32
    | _ => 0
  match mop % 4 with
  | 0 => raw
  | 1 => (2 ^ 32 - 1) - (raw % 2 ^ 32)
  | 2 => rev32 raw
  | _ => raw

def evalAlu (s : CoreState) (aop : Nat) (rd : Fin 4) (useImm : Bool) (immOrRs : Nat) : Nat :=
  let a := readReg s rd % 65536
  let b := if useImm then immOrRs % 65536
           else readReg s ⟨immOrRs % 4, Nat.mod_lt _ (by decide)⟩ % 65536
  match aop % 8 with
  | 0 => (a + b) % 65536
  | 1 => (a + 65536 - b) % 65536
  | 2 => (a &&& b) % 65536
  | 3 => (a ||| b) % 65536
  | 4 => (a ^^^ b) % 65536
  | 5 => (a * 2 ^ (b % 16)) % 65536
  | 6 => (a / 2 ^ (b % 16)) % 65536
  | _ => (a + 65536 - b) % 65536

def evalInstr (cfg : CoreConfig) (s : CoreState) (instr : DecodedInstr) : ExecResult :=
  match instr with
  | .jmp cond target _ =>
    match cond with
    | .always => ⟨true, true, some target, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    | .regZero rd =>
      let ok := readReg s rd == 0
      ⟨true, true, if ok then some target else none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    | .regNonZero rd =>
      let ok := readReg s rd != 0
      ⟨true, true, if ok then some target else none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    | .regDec rd =>
      let rv := readReg s rd
      let ok := rv != 0
      let nv := (rv + 65535) % 65536
      ⟨true, true, if ok then some target else none, some (rd, nv), none, false, ⟨0, 0, 0, 0⟩, false⟩
    | .unsupported _ _ => ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .inPins _ _ =>
    -- Conservatively modeled as potentially stalling (RXF autopush fullness is outside CoreState).
    ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .outPins n _ =>
    let refill := cfg.autopull && decide (pullThreshold cfg ≤ s.osrCnt)
    if refill && s.txFifo.isEmpty then
      ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    else
      let osr0 := if refill then s.txFifo.headD 0 else s.osr
      let cnt0 := if refill then 0 else s.osrCnt
      let data := if cfg.outShr then osr0 % (2 ^ n) else (osr0 % 2 ^ 32) / (2 ^ (32 - n))
      let nextOsr := if n == 32 then 0
        else if cfg.outShr then osr0 / (2 ^ n)
        else (osr0 * (2 ^ n)) % 2 ^ 32
      let nextCnt := min 32 (cnt0 + n)
      ⟨true, true, none, none, some (nextOsr, nextCnt), refill, outPinWrites cfg data true, false⟩
  | .outReg rd n _ =>
    let refill := cfg.autopull && decide (pullThreshold cfg ≤ s.osrCnt)
    if refill && s.txFifo.isEmpty then
      ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    else
      let osr0 := if refill then s.txFifo.headD 0 else s.osr
      let cnt0 := if refill then 0 else s.osrCnt
      let data := if cfg.outShr then osr0 % (2 ^ n) else (osr0 % 2 ^ 32) / (2 ^ (32 - n))
      let nextOsr := if n == 32 then 0
        else if cfg.outShr then osr0 / (2 ^ n)
        else (osr0 * (2 ^ n)) % 2 ^ 32
      let nextCnt := min 32 (cnt0 + n)
      ⟨true, true, none, some (rd, data % 65536), some (nextOsr, nextCnt), refill, ⟨0, 0, 0, 0⟩, false⟩
  | .outNull n _ =>
    let refill := cfg.autopull && decide (pullThreshold cfg ≤ s.osrCnt)
    if refill && s.txFifo.isEmpty then
      ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    else
      let osr0 := if refill then s.txFifo.headD 0 else s.osr
      let cnt0 := if refill then 0 else s.osrCnt
      let nextOsr := if n == 32 then 0
        else if cfg.outShr then osr0 / (2 ^ n)
        else (osr0 * (2 ^ n)) % 2 ^ 32
      let nextCnt := min 32 (cnt0 + n)
      ⟨true, true, none, none, some (nextOsr, nextCnt), refill, ⟨0, 0, 0, 0⟩, false⟩
  | .pull ifempty block _ =>
    if ifempty && s.osrCnt < pullThreshold cfg then
      ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    else
      match s.txFifo with
      | [] =>
        if block then ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
        else ⟨true, true, none, none, some (s.r0 % 65536, 0), false, ⟨0, 0, 0, 0⟩, false⟩
      | w :: _ =>
        ⟨true, true, none, none, some (w % 2 ^ 32, 0), true, ⟨0, 0, 0, 0⟩, false⟩
  | .movReg rd mop src _ =>
    let val := evalMovSrc s mop src % 65536
    ⟨true, true, none, some (rd, val), none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .movOsr mop src _ =>
    let val := evalMovSrc s mop src % 2 ^ 32
    ⟨true, true, none, none, some (val, 0), false, ⟨0, 0, 0, 0⟩, false⟩
  | .ldi rd imm _ =>
    ⟨true, true, none, some (rd, imm % 65536), none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .alu aop rd useImm immOrRs _ =>
    if aop % 8 == 7 then
      ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    else
      let res := evalAlu s aop rd useImm immOrRs
      ⟨true, true, none, some (rd, res), none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .pin pinIdx action _ =>
    let p := pinIdx % 32
    let m := maskWord (fun k => k == p)
    let mw : SideWrites :=
      match action % 4 with
      | 0 => ⟨m, 0, 0, 0⟩
      | 1 => ⟨m, m, 0, 0⟩
      | 2 => ⟨m, if ownerWordBit s.pinOut p then 0 else m, 0, 0⟩
      | _ => ⟨0, 0, 0, 0⟩
    ⟨true, true, none, none, none, false, mw, false⟩
  | .nop _ =>
    ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .halt _ =>
    ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, true⟩
  | .wait _ =>
    ⟨true, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .tableRead _ =>
    ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
  | .unsupported _ _ _ =>
    ⟨true, true, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩

structure CycleStep where
  exec : Bool
  complete : Bool
  nextState : CoreState

/-- Exact one-clock step of the core + chip TX pin ownership register. -/
def evalCycle (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv) : CycleStep :=
  if !env.rstN then
    ⟨false, false, resetCoreState prog.coreIdx⟩
  else if env.restart then
    let afterPush := match env.hostPush with
      | some w => if s.txFifo.length < cfg.fifoDepth then s.txFifo ++ [w % 2 ^ 32] else s.txFifo
      | none => s.txFifo
    let baseS := resetCoreState prog.coreIdx
    ⟨false, false, { baseS with
      pc := prog.entry
      r0 := s.r0, r1 := s.r1, r2 := s.r2, r3 := s.r3
      txFifo := afterPush
      pinOut := if env.hostPoutWrite then env.hostPoutVal % 2 ^ 32 else s.pinOut }⟩
  else
    let active := env.enable
    let tick := s.divider.cnt == 0
    let eligible := active && tick && !s.halted && !s.fault
    let bankOk := s.pc / 256 == prog.coreIdx
    let attempt := eligible && s.dcnt == 0
    let exec := attempt && bankOk
    let instr := decodeWord (prog.fetch s.pc)
    let res := if exec then evalInstr cfg s instr
               else ⟨false, false, none, none, none, false, ⟨0, 0, 0, 0⟩, false⟩
    let sideW := sideEffect (coreSideConfig cfg (instrSd instr)) exec res.complete
    let mainW := if exec && res.complete then res.mainWrites else ⟨0, 0, 0, 0⟩
    let ownW := combineWrites mainW sideW
    let allWrites : Fin 4 → SideWrites := fun j =>
      if j == ownerSlot prog.coreIdx then ownW else env.otherPinWrites j
    let nextPinOut := if env.hostPoutWrite then env.hostPoutVal % 2 ^ 32
                      else ownerWord s.pinOut cfg.ownerLo cfg.ownerHi allWrites
    let nextDivider := if active then dividerStep cfg.divInt cfg.divFrac s.divider else s.divider
    let badBank := attempt && !bankOk
    let commit := exec && res.complete
    let nextPc0 := if commit then
        match res.jumpTarget with
        | some tgt => tgt % 1024
        | none => pcSeq prog s.pc
      else s.pc
    let nextPc := match env.hostPcWrite with
      | some hp => hp % 1024
      | none => nextPc0
    let nextDcnt0 := if eligible then
        if s.dcnt != 0 then s.dcnt - 1
        else if commit then instrDelay cfg instr
        else s.dcnt
      else s.dcnt
    let nextDcnt := if env.hostPcWrite.isSome then 0 else nextDcnt0
    let sReg := match res.regWrite with
      | some (rd, v) => if exec then writeReg s rd v else s
      | none => s
    let (nextOsr, nextOsrCnt) := match res.osrWrite with
      | some (o, c) => if exec then (o, c) else (s.osr, s.osrCnt)
      | none => (s.osr, s.osrCnt)
    let doPop := exec && res.txPop
    let afterPop := if doPop then s.txFifo.tail else s.txFifo
    let nextFifo := match env.hostPush with
      | some w => if s.txFifo.length < cfg.fifoDepth then afterPop ++ [w % 2 ^ 32] else afterPop
      | none => afterPop
    let nextHalted := s.halted || badBank || (exec && res.setHalted)
    let nextFault := s.fault || badBank
    let nextStalled := if badBank then false
      else if exec then !res.complete && !res.setHalted
      else s.stalled
    ⟨exec, commit, {
      pc := nextPc
      r0 := sReg.r0
      r1 := sReg.r1
      r2 := sReg.r2
      r3 := sReg.r3
      osr := nextOsr
      osrCnt := nextOsrCnt
      txFifo := nextFifo
      divider := nextDivider
      dcnt := nextDcnt
      halted := nextHalted
      fault := nextFault
      stalled := nextStalled
      pinOut := nextPinOut }⟩

def stepCycle (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv) : CoreState :=
  (evalCycle prog cfg s env).nextState

def runCycles (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : Nat → CycleEnv) : Nat → CoreState
  | 0 => s
  | n + 1 => stepCycle prog cfg (runCycles prog cfg s env n) (env n)

theorem runCycles_zero (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : Nat → CycleEnv) :
    runCycles prog cfg s env 0 = s := rfl

theorem runCycles_succ (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : Nat → CycleEnv) (n : Nat) :
    runCycles prog cfg s env (n + 1) =
      stepCycle prog cfg (runCycles prog cfg s env n) (env n) := rfl

theorem runCycles_add (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : Nat → CycleEnv) (a b : Nat) :
    runCycles prog cfg s env (a + b) =
      runCycles prog cfg (runCycles prog cfg s env a) (fun k => env (a + k)) b := by
  induction b with
  | zero => simp [runCycles]
  | succ b ih =>
    rw [Nat.add_succ, runCycles_succ, runCycles_succ, ih]

/-! ## Decoded Execution Events -/

inductive ExecEventKind where
  | attempt
  | complete
  deriving DecidableEq, Repr

structure EventSpec where
  pc : Nat
  kind : ExecEventKind
  deriving DecidableEq, Repr

def eventOccurs (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv) (ev : EventSpec) : Bool :=
  let st := evalCycle prog cfg s env
  s.pc == ev.pc &&
  match ev.kind with
  | .attempt => st.exec
  | .complete => st.complete

/-! ## Pin-Ownership & Non-Tick / Delay Compression Lemmas -/

theorem non_tick_step_preserves (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv)
    (henv : EnvContractStep env)
    (hcnt : 0 < s.divider.cnt) (hcntB : s.divider.cnt < 65536)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (_hidx : prog.coreIdx < 4) :
    let st := evalCycle prog cfg s env
    st.exec = false ∧
    st.complete = false ∧
    st.nextState.pc = s.pc ∧
    st.nextState.r0 = s.r0 ∧
    st.nextState.r1 = s.r1 ∧
    st.nextState.r2 = s.r2 ∧
    st.nextState.r3 = s.r3 ∧
    st.nextState.osr = s.osr ∧
    st.nextState.osrCnt = s.osrCnt ∧
    st.nextState.dcnt = s.dcnt ∧
    st.nextState.halted = s.halted ∧
    st.nextState.fault = s.fault ∧
    st.nextState.stalled = s.stalled ∧
    st.nextState.divider = ⟨s.divider.cnt - 1, s.divider.facc⟩ ∧
    ownerWordBit st.nextState.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
  rcases henv with ⟨hrst, hen, hres, hpcw, _, _, hpout, _, _⟩
  have hcz : (s.divider.cnt == 0) = false := by simp; omega
  have hdiv : dividerStep cfg.divInt cfg.divFrac s.divider =
      ⟨s.divider.cnt - 1, s.divider.facc⟩ :=
    positive_countdown cfg.divInt cfg.divFrac s.divider hcnt hcntB
  have hpin : ownerWordBit
      (ownerWord s.pinOut cfg.ownerLo cfg.ownerHi
        (fun j => if j = ownerSlot prog.coreIdx
          then combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg (instrSd (decodeWord (prog.fetch s.pc)))) false false)
          else env.otherPinWrites j))
      cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
    rw [ownerWordBit_ownerWord _ _ _ _ cfg.txPin htx, hown]
    apply owner_no_write_retains
    simp only [↓reduceIte, combineWrites, side_no_execution]
    rw [ownerWordBit_maskWord _ cfg.txPin htx]
    simp [ownerWordBit]
  simp [evalCycle, hrst, hres, hen, hcz, hpcw, hpout, hdiv, hpin]

theorem non_tick_countdown (prog : ProgramImage) (cfg : CoreConfig)
    (env : Nat → CycleEnv)
    (henv : EnvContract env)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hidx : prog.coreIdx < 4) :
    ∀ k s, s.divider.cnt = k → k < 65536 →
      (∀ j, j < k →
        let sj := runCycles prog cfg s env j
        (evalCycle prog cfg sj (env j)).exec = false ∧
        (evalCycle prog cfg sj (env j)).complete = false ∧
        ownerWordBit sj.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin) ∧
      let sk := runCycles prog cfg s env k
      sk.pc = s.pc ∧
      sk.r0 = s.r0 ∧ sk.r1 = s.r1 ∧ sk.r2 = s.r2 ∧ sk.r3 = s.r3 ∧
      sk.osr = s.osr ∧ sk.osrCnt = s.osrCnt ∧
      sk.dcnt = s.dcnt ∧ sk.halted = s.halted ∧ sk.fault = s.fault ∧
      sk.stalled = s.stalled ∧
      sk.divider = ⟨0, s.divider.facc⟩ ∧
      ownerWordBit sk.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
  intro k
  induction k generalizing env with
  | zero =>
    intro s hcnt _
    refine ⟨fun j hj => by omega, ?_⟩
    rcases s with ⟨pc, r0, r1, r2, r3, osr, osrCnt, txFifo, ⟨c, f⟩, dcnt, halted, fault, stalled, pinOut⟩
    simp only at hcnt
    subst hcnt
    simp [runCycles]
  | succ k ih =>
    intro s hcnt hklt
    have hpos : 0 < s.divider.cnt := by omega
    have hlt : s.divider.cnt < 65536 := by omega
    have h1 := non_tick_step_preserves prog cfg s (env 0) (henv 0) hpos hlt htx hown hidx
    rcases h1 with ⟨hex0, hcm0, hpc1, hr0, hr1, hr2, hr3, hosr1, hoc1, hd1, hh1, hf1, hst1, hdiv1, hpin1⟩
    let s1 := stepCycle prog cfg s (env 0)
    have hs1_cnt : s1.divider.cnt = k := by
      show (evalCycle prog cfg s (env 0)).nextState.divider.cnt = k
      simp [hdiv1, hcnt]
    have hs1_facc : s1.divider.facc = s.divider.facc := by
      show (evalCycle prog cfg s (env 0)).nextState.divider.facc = s.divider.facc
      rw [hdiv1]
    have hih := ih (fun t => env (t + 1)) (fun t => henv (t + 1)) s1 hs1_cnt (by omega)
    rcases hih with ⟨hbetween, hpcK, hr0K, hr1K, hr2K, hr3K, hosrK, hocK, hdK, hhK, hfK, hstK, hdivK, hpinK⟩
    have hshift : ∀ m, runCycles prog cfg s env (m + 1) =
        runCycles prog cfg s1 (fun t => env (t + 1)) m := by
      intro m
      have h := runCycles_add prog cfg s env 1 m
      have hm : 1 + m = m + 1 := Nat.add_comm 1 m
      rw [hm] at h
      simpa [runCycles, stepCycle, Nat.add_comm] using h
    constructor
    · intro j hj
      cases j with
      | zero =>
        exact ⟨hex0, hcm0, rfl⟩
      | succ j =>
        rw [hshift j]
        have hstep := hbetween j (by omega)
        rcases hstep with ⟨hexj, hcmj, hpinj⟩
        exact ⟨hexj, hcmj, hpinj.trans hpin1⟩
    · rw [hshift k]
      exact ⟨hpcK.trans hpc1, hr0K.trans hr0, hr1K.trans hr1, hr2K.trans hr2, hr3K.trans hr3,
        hosrK.trans hosr1, hocK.trans hoc1, hdK.trans hd1, hhK.trans hh1, hfK.trans hf1,
        hstK.trans hst1, by rw [hdivK, hs1_facc], hpinK.trans hpin1⟩

theorem delay_tick_step_preserves (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : CycleEnv)
    (henv : EnvContractStep env)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536)
    (hdivFrac : cfg.divFrac < 256)
    (hcnt0 : s.divider.cnt = 0) (hf0 : s.divider.facc < 256)
    (hdpos : 0 < s.dcnt) (hnh : s.halted = false) (hnf : s.fault = false)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (_hidx : prog.coreIdx < 4) :
    let st := evalCycle prog cfg s env
    st.exec = false ∧
    st.complete = false ∧
    st.nextState.pc = s.pc ∧
    st.nextState.r0 = s.r0 ∧ st.nextState.r1 = s.r1 ∧
    st.nextState.r2 = s.r2 ∧ st.nextState.r3 = s.r3 ∧
    st.nextState.osr = s.osr ∧ st.nextState.osrCnt = s.osrCnt ∧
    st.nextState.dcnt = s.dcnt - 1 ∧
    st.nextState.halted = false ∧
    st.nextState.fault = false ∧
    st.nextState.stalled = s.stalled ∧
    st.nextState.divider =
      ⟨cfg.divInt - 1 + (s.divider.facc + cfg.divFrac) / 256,
       (s.divider.facc + cfg.divFrac) % 256⟩ ∧
    ownerWordBit st.nextState.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
  rcases henv with ⟨hrst, hen, hres, hpcw, _, _, hpout, _, _⟩
  have hdz : (s.dcnt == 0) = false := by simp; omega
  have hdnz : (s.dcnt != 0) = true := by simp; omega
  have hcarry : (s.divider.facc + cfg.divFrac) / 256 ≤ 1 :=
    fractional_carry_bound s.divider.facc cfg.divFrac hf0 hdivFrac
  have hdiv : dividerStep cfg.divInt cfg.divFrac s.divider =
      ⟨cfg.divInt - 1 + (s.divider.facc + cfg.divFrac) / 256,
       (s.divider.facc + cfg.divFrac) % 256⟩ := by
    rw [fractional_reload cfg.divInt cfg.divFrac s.divider hcnt0]
    congr 1
    omega
  have hpin : ownerWordBit
      (ownerWord s.pinOut cfg.ownerLo cfg.ownerHi
        (fun j => if j = ownerSlot prog.coreIdx
          then combineWrites ⟨0, 0, 0, 0⟩ (sideEffect (coreSideConfig cfg (instrSd (decodeWord (prog.fetch s.pc)))) false false)
          else env.otherPinWrites j))
      cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
    rw [ownerWordBit_ownerWord _ _ _ _ cfg.txPin htx, hown]
    apply owner_no_write_retains
    simp only [↓reduceIte, combineWrites, side_no_execution]
    rw [ownerWordBit_maskWord _ cfg.txPin htx]
    simp [ownerWordBit]
  simp [evalCycle, hrst, hres, hen, hcnt0, hnh, hnf, hdz, hdnz, hpcw, hpout, hdiv, hpin]

/-- Advance through `d` delay ticks (`s.dcnt = d`, starting on a tick with
phase `f0 < 256`). Across all `tickClock divInt divFrac f0 d` clocks, no
instruction executes (`exec = false`), architectural state & TX pin are frozen,
and at clock `tickClock divInt divFrac f0 d` we reach `dcnt = 0` on a tick with
phase `tickPhase divFrac f0 d`. -/
theorem delay_ticks_run (prog : ProgramImage) (cfg : CoreConfig)
    (env : Nat → CycleEnv)
    (henv : EnvContract env)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536)
    (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hidx : prog.coreIdx < 4) :
    ∀ d s f0,
      s.dcnt = d → s.divider = ⟨0, f0⟩ → f0 < 256 →
      s.halted = false → s.fault = false →
      let clk := tickClock cfg.divInt cfg.divFrac f0 d
      (∀ t, t < clk →
        let st := runCycles prog cfg s env t
        (evalCycle prog cfg st (env t)).exec = false ∧
        (evalCycle prog cfg st (env t)).complete = false ∧
        ownerWordBit st.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin) ∧
      let sEnd := runCycles prog cfg s env clk
      sEnd.pc = s.pc ∧
      sEnd.r0 = s.r0 ∧ sEnd.r1 = s.r1 ∧ sEnd.r2 = s.r2 ∧ sEnd.r3 = s.r3 ∧
      sEnd.osr = s.osr ∧ sEnd.osrCnt = s.osrCnt ∧
      sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
      sEnd.stalled = s.stalled ∧
      sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 d⟩ ∧
      ownerWordBit sEnd.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
  intro d
  induction d generalizing env with
  | zero =>
    intro s f0 hdc hdiv hf0 hnh hnf
    have hclk : tickClock cfg.divInt cfg.divFrac f0 0 = 0 := tickClock_zero _ _ _ hf0
    have hph : tickPhase cfg.divFrac f0 0 = f0 := tickPhase_zero _ _ hf0
    refine ⟨fun t ht => by rw [hclk] at ht; omega, ?_⟩
    simp [hclk, hph, runCycles, hdc, hnh, hnf, hdiv]
  | succ d ih =>
    intro s f0 hdc hdiv hf0 hnh hnf
    have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
    have hfacc : s.divider.facc = f0 := by rw [hdiv]
    have hstep0 := delay_tick_step_preserves prog cfg s (env 0) (henv 0) hdivInt hdivFrac
      hcnt0 (by omega) (by omega) hnh hnf htx hown hidx
    rcases hstep0 with ⟨hex0, hcm0, hpc1, hr0_1, hr1_1, hr2_1, hr3_1, hosr1, hoc1, hdc1, hh1, hf1, hst1, hdiv1, hpin1⟩
    let s1 := stepCycle prog cfg s (env 0)
    let rem := cfg.divInt - 1 + (f0 + cfg.divFrac) / 256
    have hcarry : (f0 + cfg.divFrac) / 256 ≤ 1 := fractional_carry_bound f0 cfg.divFrac hf0 hdivFrac
    have hremLt : rem < 65536 := by omega
    have hs1_div : s1.divider = ⟨rem, (f0 + cfg.divFrac) % 256⟩ := by
      show (evalCycle prog cfg s (env 0)).nextState.divider = _
      rw [hdiv1, hfacc]
    have hcd := non_tick_countdown prog cfg (fun t => env (t + 1)) (fun t => henv (t + 1))
      htx hown hidx rem s1 (by rw [hs1_div]) hremLt
    rcases hcd with ⟨hcdBet, hpc2, hr0_2, hr1_2, hr2_2, hr3_2, hosr2, hoc2, hdc2, hh2, hf2, hst2, hdiv2, hpin2⟩
    let step1Clk := 1 + rem
    have hstep1Eq : step1Clk = cfg.divInt + (f0 + cfg.divFrac) / 256 := by omega
    let sTick := runCycles prog cfg s env step1Clk
    have hsTickEq : sTick = runCycles prog cfg s1 (fun t => env (t + 1)) rem := by
      show runCycles prog cfg s env (1 + rem) = _
      rw [runCycles_add]
      simp [runCycles, s1, Nat.add_comm]
    let f1 := (f0 + cfg.divFrac) % 256
    have hf1lt : f1 < 256 := Nat.mod_lt _ (by decide)
    have hTickDiv : sTick.divider = ⟨0, f1⟩ := by
      rw [hsTickEq, hdiv2, hs1_div]
    have hTickDc : sTick.dcnt = d := by
      rw [hsTickEq, hdc2]
      show (evalCycle prog cfg s (env 0)).nextState.dcnt = d
      rw [hdc1]; omega
    have hTickH : sTick.halted = false := by rw [hsTickEq, hh2]; exact hh1
    have hTickF : sTick.fault = false := by rw [hsTickEq, hf2]; exact hf1
    have hih := ih (fun t => env (step1Clk + t)) (fun t => henv (step1Clk + t))
      sTick f1 hTickDc hTickDiv hf1lt hTickH hTickF
    rcases hih with ⟨hihBet, hpcE, hr0E, hr1E, hr2E, hr3E, hosrE, hocE, hdcE, hhE, hfE, hstE, hdivE, hpinE⟩
    have hclkSplit : tickClock cfg.divInt cfg.divFrac f0 (d + 1) =
        step1Clk + tickClock cfg.divInt cfg.divFrac f1 d := by
      have h1 : d + 1 = 1 + d := Nat.add_comm d 1
      rw [h1, tickClock_add]
      have hc1 : tickClock cfg.divInt cfg.divFrac f0 1 = step1Clk := by
        unfold tickClock
        omega
      have hp1 : tickPhase cfg.divFrac f0 1 = f1 := by
        unfold tickPhase f1
        simp
      rw [hc1, hp1]
    have hphSplit : tickPhase cfg.divFrac f0 (d + 1) = tickPhase cfg.divFrac f1 d := by
      have h1 : d + 1 = 1 + d := Nat.add_comm d 1
      rw [h1, tickPhase_add]
      have hp1 : tickPhase cfg.divFrac f0 1 = f1 := by
        unfold tickPhase f1
        simp
      rw [hp1]
    have hpinTick : ownerWordBit sTick.pinOut cfg.txPin = ownerWordBit s.pinOut cfg.txPin := by
      rw [hsTickEq, hpin2]; exact hpin1
    constructor
    · intro t ht
      rw [hclkSplit] at ht
      by_cases ht0 : t = 0
      · subst ht0
        exact ⟨hex0, hcm0, rfl⟩
      · by_cases ht1 : t < step1Clk
        · have htShift : runCycles prog cfg s env t =
              runCycles prog cfg s1 (fun k => env (k + 1)) (t - 1) := by
            have h := runCycles_add prog cfg s env 1 (t - 1)
            have htEq : 1 + (t - 1) = t := by omega
            rw [htEq] at h
            simpa [runCycles, s1, Nat.add_comm] using h
          have hsub := hcdBet (t - 1) (by omega)
          rcases hsub with ⟨hexj, hcmj, hpinj⟩
          have henvEq : env (t - 1 + 1) = env t := by congr 1; omega
          rw [htShift, ← henvEq]
          exact ⟨hexj, hcmj, hpinj.trans hpin1⟩
        · have htShift : runCycles prog cfg s env t =
              runCycles prog cfg sTick (fun k => env (step1Clk + k)) (t - step1Clk) := by
            have h := runCycles_add prog cfg s env step1Clk (t - step1Clk)
            have htEq : step1Clk + (t - step1Clk) = t := by omega
            rw [htEq] at h
            exact h
          have hsub := hihBet (t - step1Clk) (by omega)
          rcases hsub with ⟨hexj, hcmj, hpinj⟩
          have henvEq : env (step1Clk + (t - step1Clk)) = env t := by congr 1; omega
          rw [htShift, ← henvEq]
          exact ⟨hexj, hcmj, hpinj.trans hpinTick⟩
    · rw [hclkSplit, hphSplit, runCycles_add]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, hdcE, hhE, hfE, ?_, hdivE, ?_⟩
      · exact hpcE.trans (by rw [hsTickEq, hpc2]; exact hpc1)
      · exact hr0E.trans (by rw [hsTickEq, hr0_2]; exact hr0_1)
      · exact hr1E.trans (by rw [hsTickEq, hr1_2]; exact hr1_1)
      · exact hr2E.trans (by rw [hsTickEq, hr2_2]; exact hr2_1)
      · exact hr3E.trans (by rw [hsTickEq, hr3_2]; exact hr3_1)
      · exact hosrE.trans (by rw [hsTickEq, hosr2]; exact hosr1)
      · exact hocE.trans (by rw [hsTickEq, hoc2]; exact hoc1)
      · exact hstE.trans (by rw [hsTickEq, hst2]; exact hst1)
      · exact hpinE.trans hpinTick

/-- Advance one completed instruction execution plus its `delay` ticks (`1 + delay`
ticks total) starting from a tick with `cnt = 0, dcnt = 0`. -/
theorem complete_instr_plus_delay (prog : ProgramImage) (cfg : CoreConfig)
    (s : CoreState) (env : Nat → CycleEnv)
    (henv : EnvContract env)
    (hdivInt : 1 ≤ cfg.divInt ∧ cfg.divInt < 65536)
    (hdivFrac : cfg.divFrac < 256)
    (htx : cfg.txPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi cfg.txPin = prog.coreIdx)
    (hidx : prog.coreIdx < 4)
    (f0 : Nat) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hdc : s.dcnt = 0) (hnh : s.halted = false) (hnf : s.fault = false)
    (hbank : s.pc / 256 = prog.coreIdx)
    (hcomp : (evalInstr cfg s (decodeWord (prog.fetch s.pc))).complete = true)
    (hnhalt : (evalInstr cfg s (decodeWord (prog.fetch s.pc))).setHalted = false) :
    let delay := instrDelay cfg (decodeWord (prog.fetch s.pc))
    let totalClk := tickClock cfg.divInt cfg.divFrac f0 (1 + delay)
    let s1 := stepCycle prog cfg s (env 0)
    (evalCycle prog cfg s (env 0)).exec = true ∧
    (evalCycle prog cfg s (env 0)).complete = true ∧
    (∀ t, 0 < t → t < totalClk →
      let st := runCycles prog cfg s env t
      (evalCycle prog cfg st (env t)).exec = false ∧
      (evalCycle prog cfg st (env t)).complete = false ∧
      ownerWordBit st.pinOut cfg.txPin = ownerWordBit s1.pinOut cfg.txPin) ∧
    let sEnd := runCycles prog cfg s env totalClk
    sEnd.pc = s1.pc ∧
    sEnd.r0 = s1.r0 ∧ sEnd.r1 = s1.r1 ∧ sEnd.r2 = s1.r2 ∧ sEnd.r3 = s1.r3 ∧
    sEnd.osr = s1.osr ∧ sEnd.osrCnt = s1.osrCnt ∧
    sEnd.dcnt = 0 ∧ sEnd.halted = false ∧ sEnd.fault = false ∧
    sEnd.stalled = false ∧
    sEnd.divider = ⟨0, tickPhase cfg.divFrac f0 (1 + delay)⟩ ∧
    ownerWordBit sEnd.pinOut cfg.txPin = ownerWordBit s1.pinOut cfg.txPin := by
  intro delay totalClk s1
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, hpout0, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hfacc : s.divider.facc = f0 := by rw [hdiv]
  have hcarry : (f0 + cfg.divFrac) / 256 ≤ 1 := fractional_carry_bound f0 cfg.divFrac hf0 hdivFrac
  have hdivStep : dividerStep cfg.divInt cfg.divFrac s.divider =
      ⟨cfg.divInt - 1 + (f0 + cfg.divFrac) / 256, (f0 + cfg.divFrac) % 256⟩ := by
    rw [fractional_reload cfg.divInt cfg.divFrac s.divider hcnt0, hfacc]
    congr 1
    omega
  have hex0 : (evalCycle prog cfg s (env 0)).exec = true := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank]
  have hcm0 : (evalCycle prog cfg s (env 0)).complete = true := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hcomp]
  have hs1_div : s1.divider = ⟨cfg.divInt - 1 + (f0 + cfg.divFrac) / 256, (f0 + cfg.divFrac) % 256⟩ := by
    show (evalCycle prog cfg s (env 0)).nextState.divider = _
    simp [evalCycle, hrst0, hres0, hen0, hdivStep]
  have hs1_dc : s1.dcnt = delay := by
    show (evalCycle prog cfg s (env 0)).nextState.dcnt = delay
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hcomp, hpcw0, delay]
  have hs1_h : s1.halted = false := by
    show (evalCycle prog cfg s (env 0)).nextState.halted = false
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hnhalt]
  have hs1_f : s1.fault = false := by
    show (evalCycle prog cfg s (env 0)).nextState.fault = false
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank]
  have hs1_st : s1.stalled = false := by
    show (evalCycle prog cfg s (env 0)).nextState.stalled = false
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hcomp]
  let rem := cfg.divInt - 1 + (f0 + cfg.divFrac) / 256
  have hremLt : rem < 65536 := by omega
  have hcd := non_tick_countdown prog cfg (fun t => env (t + 1)) (fun t => henv (t + 1))
    htx hown hidx rem s1 (by rw [hs1_div]) hremLt
  rcases hcd with ⟨hcdBet, hpc2, hr0_2, hr1_2, hr2_2, hr3_2, hosr2, hoc2, hdc2, hh2, hf2, hst2, hdiv2, hpin2⟩
  let step1Clk := 1 + rem
  let sTick := runCycles prog cfg s env step1Clk
  have hsTickEq : sTick = runCycles prog cfg s1 (fun t => env (t + 1)) rem := by
    show runCycles prog cfg s env (1 + rem) = _
    rw [runCycles_add]
    simp [runCycles, s1, Nat.add_comm]
  let f1 := (f0 + cfg.divFrac) % 256
  have hf1lt : f1 < 256 := Nat.mod_lt _ (by decide)
  have hTickDiv : sTick.divider = ⟨0, f1⟩ := by rw [hsTickEq, hdiv2, hs1_div]
  have hTickDc : sTick.dcnt = delay := by rw [hsTickEq, hdc2, hs1_dc]
  have hTickH : sTick.halted = false := by rw [hsTickEq, hh2, hs1_h]
  have hTickF : sTick.fault = false := by rw [hsTickEq, hf2, hs1_f]
  have hTickSt : sTick.stalled = false := by rw [hsTickEq, hst2, hs1_st]
  have hTickPin : ownerWordBit sTick.pinOut cfg.txPin = ownerWordBit s1.pinOut cfg.txPin := by
    rw [hsTickEq, hpin2]
  have hdel := delay_ticks_run prog cfg (fun t => env (step1Clk + t)) (fun t => henv (step1Clk + t))
    hdivInt hdivFrac htx hown hidx delay sTick f1 hTickDc hTickDiv hf1lt hTickH hTickF
  rcases hdel with ⟨hdelBet, hpcE, hr0E, hr1E, hr2E, hr3E, hosrE, hocE, hdcE, hhE, hfE, hstE, hdivE, hpinE⟩
  have hclkSplit : totalClk = step1Clk + tickClock cfg.divInt cfg.divFrac f1 delay := by
    show tickClock cfg.divInt cfg.divFrac f0 (1 + delay) = _
    rw [tickClock_add]
    have hc1 : tickClock cfg.divInt cfg.divFrac f0 1 = step1Clk := by
      unfold tickClock step1Clk rem
      omega
    have hp1 : tickPhase cfg.divFrac f0 1 = f1 := by simp [tickPhase, f1]
    rw [hc1, hp1]
  have hphSplit : tickPhase cfg.divFrac f0 (1 + delay) = tickPhase cfg.divFrac f1 delay := by
    rw [tickPhase_add]
    have hp1 : tickPhase cfg.divFrac f0 1 = f1 := by simp [tickPhase, f1]
    rw [hp1]
  refine ⟨hex0, hcm0, ?_, ?_⟩
  · intro t htpos htlt
    rw [hclkSplit] at htlt
    by_cases ht1 : t < step1Clk
    · have htShift : runCycles prog cfg s env t =
          runCycles prog cfg s1 (fun k => env (k + 1)) (t - 1) := by
        have h := runCycles_add prog cfg s env 1 (t - 1)
        have htEq : 1 + (t - 1) = t := by omega
        rw [htEq] at h
        simpa [runCycles, s1, Nat.add_comm] using h
      have hsub := hcdBet (t - 1) (by omega)
      rcases hsub with ⟨hexj, hcmj, hpinj⟩
      have henvEq : env (t - 1 + 1) = env t := by congr 1; omega
      rw [htShift, ← henvEq]
      exact ⟨hexj, hcmj, hpinj⟩
    · have htShift : runCycles prog cfg s env t =
          runCycles prog cfg sTick (fun k => env (step1Clk + k)) (t - step1Clk) := by
        have h := runCycles_add prog cfg s env step1Clk (t - step1Clk)
        have htEq : step1Clk + (t - step1Clk) = t := by omega
        rw [htEq] at h
        exact h
      have hsub := hdelBet (t - step1Clk) (by omega)
      rcases hsub with ⟨hexj, hcmj, hpinj⟩
      have henvEq : env (step1Clk + (t - step1Clk)) = env t := by congr 1; omega
      rw [htShift, ← henvEq]
      exact ⟨hexj, hcmj, hpinj.trans hTickPin⟩
  · dsimp only
    rw [hclkSplit, hphSplit, runCycles_add]
    exact ⟨hpcE.trans (by rw [hsTickEq, hpc2]),
      hr0E.trans (by rw [hsTickEq, hr0_2]),
      hr1E.trans (by rw [hsTickEq, hr1_2]),
      hr2E.trans (by rw [hsTickEq, hr2_2]),
      hr3E.trans (by rw [hsTickEq, hr3_2]),
      hosrE.trans (by rw [hsTickEq, hosr2]),
      hocE.trans (by rw [hsTickEq, hoc2]),
      hdcE, hhE, hfE, hstE.trans hTickSt, hdivE, hpinE.trans hTickPin⟩

/-! ## General Verified Certificate Checker (`DeadlineCert` / `checkCert`) -/

/-- One abstract control-flow node in a deadline certificate with an explicit
affine decreasing ranking measure `μ(r) = rankSlope * r + rankConst` and
exact affine remaining-tick bounds `remMin(r) .. remMax(r)`. -/
structure CertNode where
  pc : Nat
  isEnd : Bool
  loopReg : Fin 4
  regUnconstrained : Bool
  regLo : Nat
  regHi : Nat
  rankSlope : Nat
  rankConst : Nat
  remMinSlope : Nat
  remMinConst : Nat
  remMaxSlope : Nat
  remMaxConst : Nat
  nextTaken : Nat
  nextFallthrough : Nat
  deriving DecidableEq, Repr

def evalRank (u : CertNode) (r : Nat) : Nat :=
  u.rankSlope * r + u.rankConst

def evalRemMin (u : CertNode) (r : Nat) : Nat :=
  u.remMinSlope * r + u.remMinConst

def evalRemMax (u : CertNode) (r : Nat) : Nat :=
  u.remMaxSlope * r + u.remMaxConst

structure DeadlineCert where
  prog : ProgramImage
  cfg : CoreConfig
  startEv : EventSpec
  endEv : EventSpec
  startNodeIdx : Nat
  claimedMinTicks : Nat
  claimedMaxTicks : Nat
  claimedMinClk : Nat
  claimedMaxClk : Nat
  nodes : List CertNode
  deriving DecidableEq, Repr

inductive CertError where
  | invalidCoreIdx
  | emptyProgram
  | programTooLarge
  | invalidEntry
  | invalidWrap
  | invalidDivider
  | invalidPinConfig
  | txPinNotOwned
  | unsupportedConfig
  | unsupportedInstruction (pc : Nat)
  | invalidStartNode
  | invalidEndNode (nodeIdx : Nat)
  | invalidTargetNode (nodeIdx targetIdx : Nat)
  | pcOutOfBankOrBounds (nodeIdx : Nat)
  | endPcMismatch (nodeIdx : Nat)
  | nonEndAtEndPc (nodeIdx : Nat)
  | invalidRegRange (nodeIdx : Nat)
  | unconstrainedSlopeNonZero (nodeIdx : Nat)
  | regMismatch (nodeIdx : Nat)
  | invariantNotPreserved (nodeIdx : Nat)
  | targetPcMismatch (nodeIdx : Nat)
  | measureNotDecreasing (nodeIdx : Nat)
  | tickBoundMismatch (nodeIdx : Nat)
  | blockingInstrInsideTx (nodeIdx : Nat)
  | startTickBoundMismatch
  | clockBoundTooTight
  deriving DecidableEq, Repr

def isSupportedInstr : DecodedInstr → Bool
  | .jmp (.unsupported _ _) _ _ => false
  | .jmp _ _ _ => true
  | .inPins _ _ => false
  | .outPins _ _ => true
  | .outReg _ _ _ => false
  | .outNull _ _ => false
  | .pull _ _ _ => true
  | .movReg _ _ _ _ => false
  | .movOsr _ _ _ => false
  | .ldi _ _ _ => true
  | .alu _ _ _ _ _ => false
  | .pin _ _ _ => false
  | .nop _ => true
  | .tableRead _ => false
  | .halt _ => false
  | .wait _ => false
  | .unsupported _ _ _ => false

/-- Check affine inequality `a1 * r + b1 ≤ a2 * r + b2` on `[lo, hi]` by endpoints. -/
def affineLeOn (a1 b1 a2 b2 lo hi : Nat) : Bool :=
  decide (a1 * lo + b1 ≤ a2 * lo + b2) && decide (a1 * hi + b1 ≤ a2 * hi + b2)

/-- Check strict affine inequality `a1 * r + b1 < a2 * r + b2` on `[lo, hi]` by endpoints. -/
def affineLtOn (a1 b1 a2 b2 lo hi : Nat) : Bool :=
  decide (a1 * lo + b1 < a2 * lo + b2) && decide (a1 * hi + b1 < a2 * hi + b2)

theorem affineLeOn_sound (a1 b1 a2 b2 lo hi r : Nat)
    (hchk : affineLeOn a1 b1 a2 b2 lo hi = true)
    (hlo : lo ≤ r) (hhi : r ≤ hi) :
    a1 * r + b1 ≤ a2 * r + b2 := by
  simp only [affineLeOn, Bool.and_eq_true, decide_eq_true_eq] at hchk
  rcases hchk with ⟨hL, hH⟩
  by_cases hD : hi = lo
  · have hr : r = lo := by omega
    rw [hr]; exact hL
  · have hDpos : 0 < hi - lo := by omega
    let D := hi - lo
    let d := r - lo
    have hmulL : (D - d) * (a1 * lo + b1) ≤ (D - d) * (a2 * lo + b2) :=
      Nat.mul_le_mul_left (D - d) hL
    have hmulH : d * (a1 * hi + b1) ≤ d * (a2 * hi + b2) :=
      Nat.mul_le_mul_left d hH
    have hsum : (D - d) * (a1 * lo + b1) + d * (a1 * hi + b1) ≤
        (D - d) * (a2 * lo + b2) + d * (a2 * hi + b2) :=
      Nat.add_le_add hmulL hmulH
    have hcomb : ∀ a b, (D - d) * (a * lo + b) + d * (a * hi + b) = D * (a * r + b) := by
      intro a b
      have hdle : d ≤ D := by omega
      have hhiEq : hi = lo + D := by omega
      have hrEq : r = lo + d := by omega
      rw [hhiEq, hrEq]
      calc (D - d) * (a * lo + b) + d * (a * (lo + D) + b)
          = (D - d) * (a * lo + b) + (d * (a * lo + b) + d * (a * D)) := by
            rw [Nat.mul_add a lo D, Nat.add_right_comm, Nat.mul_add d]
        _ = ((D - d) + d) * (a * lo + b) + d * (a * D) := by
            rw [← Nat.add_assoc, ← Nat.add_mul]
        _ = D * (a * lo + b) + D * (a * d) := by
            have : D - d + d = D := Nat.sub_add_cancel hdle
            rw [this]
            have : d * (a * D) = D * (a * d) := by
              rw [Nat.mul_left_comm d a D, Nat.mul_comm d D, Nat.mul_left_comm a D d]
            rw [this]
        _ = D * (a * (lo + d) + b) := by
            rw [← Nat.mul_add, Nat.mul_add a lo d, Nat.add_right_comm]
    rw [hcomb a1 b1, hcomb a2 b2] at hsum
    exact Nat.le_of_mul_le_mul_left hsum hDpos

theorem affineLtOn_sound (a1 b1 a2 b2 lo hi r : Nat)
    (hchk : affineLtOn a1 b1 a2 b2 lo hi = true)
    (hlo : lo ≤ r) (hhi : r ≤ hi) :
    a1 * r + b1 < a2 * r + b2 := by
  simp only [affineLtOn, Bool.and_eq_true, decide_eq_true_eq] at hchk
  have hle : affineLeOn a1 (b1 + 1) a2 b2 lo hi = true := by
    simp only [affineLeOn, Bool.and_eq_true, decide_eq_true_eq]
    omega
  have := affineLeOn_sound a1 (b1 + 1) a2 b2 lo hi r hle hlo hhi
  omega

def guardCert (b : Bool) (e : CertError) (k : Except CertError Unit) : Except CertError Unit :=
  if b then k else .error e

def seqCert (a b : Except CertError Unit) : Except CertError Unit :=
  match a with
  | .ok () => b
  | .error e => .error e

def withNode (nodes : List CertNode) (idx t : Nat) (k : CertNode → Except CertError Unit) :
    Except CertError Unit :=
  match nodes[t]? with
  | some v => k v
  | none => .error (.invalidTargetNode idx t)

private theorem guardCert_ok {b : Bool} {e : CertError} {k : Except CertError Unit}
    (h : guardCert b e k = .ok ()) : b = true ∧ k = .ok () := by
  unfold guardCert at h
  cases hb : b with
  | false => rw [hb] at h; cases h
  | true => rw [hb] at h; exact ⟨rfl, h⟩

private theorem seqCert_ok {a b : Except CertError Unit}
    (h : seqCert a b = .ok ()) : a = .ok () ∧ b = .ok () := by
  unfold seqCert at h
  cases ha : a with
  | error e => rw [ha] at h; cases h
  | ok u =>
    cases u
    rw [ha] at h; exact ⟨rfl, h⟩

private theorem withNode_ok {nodes : List CertNode} {idx t : Nat}
    {k : CertNode → Except CertError Unit}
    (h : withNode nodes idx t k = .ok ()) :
    ∃ v, nodes[t]? = some v ∧ k v = .ok () := by
  unfold withNode at h
  cases hv : nodes[t]? with
  | none => rw [hv] at h; cases h
  | some v => rw [hv] at h; exact ⟨v, rfl, h⟩

/-- Check a single transition edge where post-register is `r' = r - dec` for all
`r ∈ [rLo, rHi]` (with `dec ≤ rLo`). -/
def checkShiftEdge (idx : Nat) (u v : CertNode) (cost dec rLo rHi : Nat) :
    Except CertError Unit :=
  let lo' := rLo - dec
  let hi' := rHi - dec
  guardCert (v.regUnconstrained || (!u.regUnconstrained && u.loopReg == v.loopReg)) (.regMismatch idx) <|
  guardCert (v.regUnconstrained || (decide (v.regLo ≤ lo') && decide (hi' ≤ v.regHi))) (.invariantNotPreserved idx) <|
  guardCert (affineLtOn v.rankSlope v.rankConst u.rankSlope (u.rankSlope * dec + u.rankConst) lo' hi')
    (.measureNotDecreasing idx) <|
  guardCert (affineLeOn u.remMinSlope (u.remMinSlope * dec + u.remMinConst)
      v.remMinSlope (cost + v.remMinConst) lo' hi')
    (.tickBoundMismatch idx) <|
  guardCert (affineLeOn v.remMaxSlope (cost + v.remMaxConst)
      u.remMaxSlope (u.remMaxSlope * dec + u.remMaxConst) lo' hi')
    (.tickBoundMismatch idx) <|
  .ok ()

/-- Check a transition edge that assigns a known constant value `newVal` to register `rd`. -/
def checkConstEdge (idx : Nat) (u v : CertNode) (rd : Fin 4) (cost newVal rLo rHi : Nat) :
    Except CertError Unit :=
  let rTarget := evalRank v newVal
  let remMinTarget := cost + evalRemMin v newVal
  let remMaxTarget := cost + evalRemMax v newVal
  guardCert (v.regUnconstrained || v.loopReg == rd) (.regMismatch idx) <|
  guardCert (v.regUnconstrained || (decide (v.regLo ≤ newVal) && decide (newVal ≤ v.regHi)))
    (.invariantNotPreserved idx) <|
  guardCert (affineLtOn 0 rTarget u.rankSlope u.rankConst rLo rHi) (.measureNotDecreasing idx) <|
  guardCert (affineLeOn u.remMinSlope u.remMinConst 0 remMinTarget rLo rHi) (.tickBoundMismatch idx) <|
  guardCert (affineLeOn 0 remMaxTarget u.remMaxSlope u.remMaxConst rLo rHi) (.tickBoundMismatch idx) <|
  .ok ()

def checkWordsSupported (base : Nat) : List Nat → Nat → Except CertError Unit
  | [], _ => .ok ()
  | w :: ws, off =>
    guardCert (isSupportedInstr (decodeWord w)) (.unsupportedInstruction (base + off)) <|
    checkWordsSupported base ws (off + 1)

def checkConfig (cert : DeadlineCert) : Except CertError Unit :=
  let p := cert.prog
  let c := cert.cfg
  let base := p.base
  guardCert (decide (p.coreIdx < 4)) .invalidCoreIdx <|
  guardCert (!p.words.isEmpty) .emptyProgram <|
  guardCert (decide (p.words.length ≤ 256)) .programTooLarge <|
  guardCert (decide (base ≤ p.entry) && decide (p.entry < base + p.words.length)) .invalidEntry <|
  guardCert (decide (base ≤ p.wrapBottom) && decide (p.wrapBottom ≤ p.wrapTop) &&
      decide (p.wrapTop < base + p.words.length)) .invalidWrap <|
  guardCert (decide (1 ≤ c.divInt) && decide (c.divInt < 65536) && decide (c.divFrac < 256))
    .invalidDivider <|
  guardCert (decide (c.outBase < 32) && decide (c.outCount ≤ 32) &&
      decide (c.sideBase < 32) && decide (c.sideCount ≤ 4) && decide (c.txPin < 32))
    .invalidPinConfig <|
  guardCert (ownerAt c.ownerLo c.ownerHi c.txPin == p.coreIdx) .txPinNotOwned <|
  guardCert (!c.autopull && !c.sidePindir) .unsupportedConfig <|
  checkWordsSupported base p.words 0

def checkNodeAt (cert : DeadlineCert) (idx : Nat) (u : CertNode) : Except CertError Unit :=
  let p := cert.prog
  let c := cert.cfg
  let base := p.base
  let instr := decodeWord (p.fetch u.pc)
  guardCert (decide (base ≤ u.pc) && decide (u.pc < base + p.words.length))
    (.pcOutOfBankOrBounds idx) <|
  guardCert (if u.regUnconstrained
      then u.rankSlope == 0 && u.remMinSlope == 0 && u.remMaxSlope == 0
      else decide (u.regLo ≤ u.regHi) && decide (u.regHi < 65536))
    (if u.regUnconstrained then .unconstrainedSlopeNonZero idx else .invalidRegRange idx) <|
  guardCert (isSupportedInstr instr) (.unsupportedInstruction u.pc) <|
  if u.isEnd then
    guardCert (u.pc == cert.endEv.pc) (.endPcMismatch idx) <|
    guardCert (u.remMinSlope == 0 && u.remMinConst == 0 &&
        u.remMaxSlope == 0 && u.remMaxConst == 0) (.invalidEndNode idx) <|
    if cert.endEv.kind == .complete then
      match instr with
      | .pull _ true _ => .error (.blockingInstrInsideTx idx)
      | _ => .ok ()
    else .ok ()
  else
    guardCert (u.pc != cert.endEv.pc) (.nonEndAtEndPc idx) <|
    let cost := 1 + instrDelay c instr
    let rLo := if u.regUnconstrained then 0 else u.regLo
    let rHi := if u.regUnconstrained then 65535 else u.regHi
    match instr with
    | .ldi rd imm _ =>
      withNode cert.nodes idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        if rd == v.loopReg then
          checkConstEdge idx u v rd cost (imm % 65536) rLo rHi
        else
          checkShiftEdge idx u v cost 0 rLo rHi
    | .outPins _ _ | .nop _ =>
      withNode cert.nodes idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .pull _ block _ =>
      guardCert (!block) (.blockingInstrInsideTx idx) <|
      withNode cert.nodes idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .jmp .always target _ =>
      withNode cert.nodes idx u.nextTaken fun v =>
        guardCert (v.pc == target % 1024) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .jmp (.regDec rd) target _ =>
      guardCert (!u.regUnconstrained && u.loopReg == rd) (.regMismatch idx) <|
      seqCert
        (if 0 < u.regHi then
          withNode cert.nodes idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vt cost 1 (max u.regLo 1) u.regHi
        else .ok ())
        (if u.regLo == 0 then
          withNode cert.nodes idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkConstEdge idx u vf rd cost 65535 0 0
        else .ok ())
    | .jmp (.regNonZero rd) target _ =>
      guardCert (!u.regUnconstrained && u.loopReg == rd) (.regMismatch idx) <|
      seqCert
        (if 0 < u.regHi then
          withNode cert.nodes idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vt cost 0 (max u.regLo 1) u.regHi
        else .ok ())
        (if u.regLo == 0 then
          withNode cert.nodes idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkConstEdge idx u vf rd cost 0 0 0
        else .ok ())
    | .jmp (.regZero rd) target _ =>
      guardCert (!u.regUnconstrained && u.loopReg == rd) (.regMismatch idx) <|
      seqCert
        (if u.regLo == 0 then
          withNode cert.nodes idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkConstEdge idx u vt rd cost 0 0 0
        else .ok ())
        (if 0 < u.regHi then
          withNode cert.nodes idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vf cost 0 (max u.regLo 1) u.regHi
        else .ok ())
    | _ => .error (.unsupportedInstruction u.pc)

def checkNodesLoop (cert : DeadlineCert) : Nat → List CertNode → Except CertError Unit
  | _, [] => .ok ()
  | idx, u :: us => seqCert (checkNodeAt cert idx u) (checkNodesLoop cert (idx + 1) us)

/-- Complete executable Lean certificate checker. -/
def checkCert (cert : DeadlineCert) : Except CertError Unit :=
  seqCert (checkConfig cert) <|
  seqCert (checkNodesLoop cert 0 cert.nodes) <|
  match cert.nodes[cert.startNodeIdx]? with
  | none => .error .invalidStartNode
  | some startNode =>
    guardCert (!startNode.isEnd && startNode.pc == cert.startEv.pc && startNode.regUnconstrained)
      .invalidStartNode <|
    guardCert (decide (cert.claimedMinTicks ≤ startNode.remMinConst) &&
        decide (startNode.remMaxConst ≤ cert.claimedMaxTicks))
      .startTickBoundMismatch <|
    let minClk := tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.claimedMinTicks
    let maxClk := tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.claimedMaxTicks
    guardCert (decide (cert.claimedMinClk ≤ minClk) && decide (maxClk ≤ cert.claimedMaxClk))
      .clockBoundTooTight <|
    .ok ()

/-! ## Soundness Proof of `checkCert` -/

private theorem checkNodesLoop_get (cert : DeadlineCert) :
    ∀ nodes offset idx u,
      checkNodesLoop cert offset nodes = .ok () →
      nodes[idx]? = some u →
      checkNodeAt cert (offset + idx) u = .ok ()
  | [], _, _, _, _, hget => by simp at hget
  | n :: ns, offset, 0, u, hchk, hget => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at hget
    subst hget
    exact (seqCert_ok hchk).1
  | n :: ns, offset, idx + 1, u, hchk, hget => by
    simp only [List.getElem?_cons_succ] at hget
    have ih := checkNodesLoop_get cert ns (offset + 1) idx u (seqCert_ok hchk).2 hget
    have hidx : offset + 1 + idx = offset + (idx + 1) := by omega
    rwa [hidx] at ih

/-- Concrete state satisfies abstract node invariant. -/
def nodeSatisfies (u : CertNode) (s : CoreState) : Prop :=
  s.pc = u.pc ∧
  s.dcnt = 0 ∧
  s.halted = false ∧
  s.fault = false ∧
  readReg s u.loopReg < 65536 ∧
  (u.regUnconstrained = false → u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi)

private theorem checkShiftEdge_sound (idx : Nat) (u v : CertNode) (cost dec rLo rHi r : Nat)
    (hchk : checkShiftEdge idx u v cost dec rLo rHi = .ok ())
    (hdec : dec ≤ rLo) (hlo : rLo ≤ r) (hhi : r ≤ rHi) :
    (v.regUnconstrained = false →
      u.regUnconstrained = false ∧ u.loopReg = v.loopReg ∧
      v.regLo ≤ r - dec ∧ r - dec ≤ v.regHi) ∧
    evalRank v (r - dec) < evalRank u r ∧
    evalRemMin u r ≤ cost + evalRemMin v (r - dec) ∧
    cost + evalRemMax v (r - dec) ≤ evalRemMax u r := by
  unfold checkShiftEdge at hchk
  rcases guardCert_ok hchk with ⟨h1, hchk⟩
  rcases guardCert_ok hchk with ⟨h2, hchk⟩
  rcases guardCert_ok hchk with ⟨hlt, hchk⟩
  rcases guardCert_ok hchk with ⟨hmin, hchk⟩
  rcases guardCert_ok hchk with ⟨hmax, _⟩
  have hreg : v.regUnconstrained = false →
      u.regUnconstrained = false ∧ u.loopReg = v.loopReg ∧
      v.regLo ≤ r - dec ∧ r - dec ≤ v.regHi := by
    intro hvu
    rw [hvu] at h1 h2
    simp only [Bool.false_or, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at h1 h2
    exact ⟨h1.1, h1.2, by omega, by omega⟩
  have h1' := affineLtOn_sound _ _ _ _ _ _ (r - dec) hlt (by omega) (by omega)
  have h2' := affineLeOn_sound _ _ _ _ _ _ (r - dec) hmin (by omega) (by omega)
  have h3' := affineLeOn_sound _ _ _ _ _ _ (r - dec) hmax (by omega) (by omega)
  have hrEq : (r - dec) + dec = r := by omega
  have hm1 : u.rankSlope * (r - dec) + (u.rankSlope * dec + u.rankConst) = u.rankSlope * r + u.rankConst := by
    rw [← Nat.add_assoc, ← Nat.mul_add, hrEq]
  have hm2 : u.remMinSlope * (r - dec) + (u.remMinSlope * dec + u.remMinConst) = u.remMinSlope * r + u.remMinConst := by
    rw [← Nat.add_assoc, ← Nat.mul_add, hrEq]
  have hm3 : u.remMaxSlope * (r - dec) + (u.remMaxSlope * dec + u.remMaxConst) = u.remMaxSlope * r + u.remMaxConst := by
    rw [← Nat.add_assoc, ← Nat.mul_add, hrEq]
  unfold evalRank evalRemMin evalRemMax
  refine ⟨hreg, ?_, ?_, ?_⟩ <;> omega

private theorem checkConstEdge_sound (idx : Nat) (u v : CertNode) (rd : Fin 4)
    (cost newVal rLo rHi r : Nat)
    (hchk : checkConstEdge idx u v rd cost newVal rLo rHi = .ok ())
    (hlo : rLo ≤ r) (hhi : r ≤ rHi) :
    (v.regUnconstrained = false → v.loopReg = rd ∧ v.regLo ≤ newVal ∧ newVal ≤ v.regHi) ∧
    evalRank v newVal < evalRank u r ∧
    evalRemMin u r ≤ cost + evalRemMin v newVal ∧
    cost + evalRemMax v newVal ≤ evalRemMax u r := by
  unfold checkConstEdge at hchk
  rcases guardCert_ok hchk with ⟨h1, hchk⟩
  rcases guardCert_ok hchk with ⟨h2, hchk⟩
  rcases guardCert_ok hchk with ⟨hlt, hchk⟩
  rcases guardCert_ok hchk with ⟨hmin, hchk⟩
  rcases guardCert_ok hchk with ⟨hmax, _⟩
  have hreg : v.regUnconstrained = false → v.loopReg = rd ∧ v.regLo ≤ newVal ∧ newVal ≤ v.regHi := by
    intro hvu
    rw [hvu] at h1 h2
    simp only [Bool.false_or, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at h1 h2
    exact ⟨h1, h2.1, h2.2⟩
  have h1' := affineLtOn_sound _ _ _ _ _ _ r hlt hlo hhi
  have h2' := affineLeOn_sound _ _ _ _ _ _ r hmin hlo hhi
  have h3' := affineLeOn_sound _ _ _ _ _ _ r hmax hlo hhi
  unfold evalRank evalRemMin evalRemMax at *
  refine ⟨hreg, ?_, ?_, ?_⟩ <;> omega

private theorem checkConfig_sound (cert : DeadlineCert) (h : checkConfig cert = .ok ()) :
    cert.prog.coreIdx < 4 ∧
    0 < cert.prog.words.length ∧ cert.prog.words.length ≤ 256 ∧
    1 ≤ cert.cfg.divInt ∧ cert.cfg.divInt < 65536 ∧ cert.cfg.divFrac < 256 ∧
    cert.cfg.txPin < 32 ∧
    ownerAt cert.cfg.ownerLo cert.cfg.ownerHi cert.cfg.txPin = cert.prog.coreIdx ∧
    cert.cfg.autopull = false ∧ cert.cfg.sidePindir = false := by
  unfold checkConfig at h
  rcases guardCert_ok h with ⟨h1, h⟩
  rcases guardCert_ok h with ⟨h2, h⟩
  rcases guardCert_ok h with ⟨h3, h⟩
  rcases guardCert_ok h with ⟨_, h⟩
  rcases guardCert_ok h with ⟨_, h⟩
  rcases guardCert_ok h with ⟨h6, h⟩
  rcases guardCert_ok h with ⟨h7, h⟩
  rcases guardCert_ok h with ⟨h8, h⟩
  rcases guardCert_ok h with ⟨h9, _⟩
  simp only [decide_eq_true_eq, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at h1 h2 h3 h6 h7 h8 h9
  have hne : 0 < cert.prog.words.length := by
    cases hw : cert.prog.words with
    | nil => simp [hw] at h2
    | cons _ _ => simp
  exact ⟨h1, hne, h3, h6.1.1, h6.1.2, h6.2, h7.2, h8, h9.1, h9.2⟩

private theorem pc_in_bank (coreIdx wordsLen pc : Nat)
    (hlen : wordsLen ≤ 256)
    (hlo : coreIdx * 256 ≤ pc) (hhi : pc < coreIdx * 256 + wordsLen) :
    pc / 256 = coreIdx := by
  omega

private theorem checkNodeAt_unconstrained_slopes (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkNodeAt cert idx u = .ok ()) (huc : u.regUnconstrained = true) :
    u.rankSlope = 0 ∧ u.remMinSlope = 0 ∧ u.remMaxSlope = 0 := by
  unfold checkNodeAt at hnode
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨h2, _⟩
  rw [huc] at h2
  simp only [↓reduceIte, Bool.and_eq_true, beq_iff_eq] at h2
  exact ⟨h2.1.1, h2.1.2, h2.2⟩

private theorem checkNodeAt_end_props (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkNodeAt cert idx u = .ok ()) (hend : u.isEnd = true) :
    cert.prog.base ≤ u.pc ∧ u.pc < cert.prog.base + cert.prog.words.length ∧
    u.pc = cert.endEv.pc ∧
    u.remMinSlope = 0 ∧ u.remMinConst = 0 ∧ u.remMaxSlope = 0 ∧ u.remMaxConst = 0 ∧
    isSupportedInstr (decodeWord (cert.prog.fetch u.pc)) = true ∧
    (cert.endEv.kind = .complete →
      match decodeWord (cert.prog.fetch u.pc) with
      | .pull _ true _ => False
      | _ => True) := by
  unfold checkNodeAt at hnode
  rcases guardCert_ok hnode with ⟨hbnd, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨hsupp, hnode⟩
  rw [hend] at hnode
  simp only [↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨hepc, hnode⟩
  rcases guardCert_ok hnode with ⟨hrem, hnode⟩
  simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hbnd hepc hrem
  have hcompOk : cert.endEv.kind = .complete →
      match decodeWord (cert.prog.fetch u.pc) with
      | .pull _ true _ => False
      | _ => True := by
    intro hk
    rw [hk] at hnode
    simp only [beq_self_eq_true, ↓reduceIte] at hnode
    cases hw : decodeWord (cert.prog.fetch u.pc) with
    | pull ife blk sd =>
      cases blk with
      | false => trivial
      | true => rw [hw] at hnode; cases hnode
    | _ => trivial
  exact ⟨hbnd.1, hbnd.2, hepc, hrem.1.1.1, hrem.1.1.2, hrem.1.2, hrem.2, hsupp, hcompOk⟩

private theorem checkNodeAt_nonEnd_ne (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkNodeAt cert idx u = .ok ()) (hnend : u.isEnd = false) :
    (u.pc == cert.endEv.pc) = false := by
  unfold checkNodeAt at hnode
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rw [hnend] at hnode
  simp only [Bool.false_eq_true, ↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨hne, _⟩
  simpa [bne] using hne

/-- Single-step soundness for any non-end certified node. -/
private theorem cert_step_non_end (cert : DeadlineCert)
    (hcfg : checkConfig cert = .ok ())
    (hnodes : checkNodesLoop cert 0 cert.nodes = .ok ())
    (idx : Nat) (u : CertNode)
    (huGet : cert.nodes[idx]? = some u)
    (hnend : u.isEnd = false)
    (s : CoreState) (hsat : nodeSatisfies u s)
    (f0 : Nat) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (env : Nat → CycleEnv) (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536) :
    ∃ (vIdx : Nat) (v : CertNode) (cost : Nat),
      cert.nodes[vIdx]? = some v ∧
      0 < cost ∧
      let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
      (∀ t, t < d1 →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
      let s1 := runCycles cert.prog cert.cfg s env d1
      nodeSatisfies v s1 ∧
      s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
      s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
      evalRank v (readReg s1 v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v (readReg s1 v.loopReg) ∧
      cost + evalRemMax v (readReg s1 v.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
  have hnode : checkNodeAt cert idx u = .ok () := by
    simpa using checkNodesLoop_get cert cert.nodes 0 idx u hnodes huGet
  rcases checkConfig_sound cert hcfg with
    ⟨hcIdx, hneW, hleW, hd1, hd2, hdf, htx, hown, hap, _⟩
  rcases hsat with ⟨hpc, hdc, hnh, hnf, hregLt, hregBnd⟩
  unfold checkNodeAt at hnode
  rcases guardCert_ok hnode with ⟨hbounds, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨hsupp, hnode⟩
  rw [hnend] at hnode
  simp only [Bool.false_eq_true, ↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨hneEnd, hnode⟩
  simp only [Bool.and_eq_true, decide_eq_true_eq, ProgramImage.base] at hbounds
  have hbankU : u.pc / 256 = cert.prog.coreIdx :=
    pc_in_bank cert.prog.coreIdx cert.prog.words.length u.pc hleW hbounds.1 hbounds.2
  have hbank : s.pc / 256 = cert.prog.coreIdx := by rw [hpc]; exact hbankU
  have hpcNeEnd : (s.pc == cert.endEv.pc) = false := by
    rw [hpc]; simpa [bne] using hneEnd
  -- Helper: evaluate target node affine functions when register is preserved/shifted
  have eval_shift_target : ∀ (vIdx : Nat) (v : CertNode) (dec rLo rHi : Nat) (sStep : CoreState),
      cert.nodes[vIdx]? = some v →
      checkShiftEdge idx u v (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) dec rLo rHi = .ok () →
      dec ≤ rLo → rLo ≤ readReg s u.loopReg → readReg s u.loopReg ≤ rHi →
      (v.regUnconstrained = false → readReg sStep v.loopReg = readReg s u.loopReg - dec) →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) ∧
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤
        (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMin v (readReg sStep v.loopReg) ∧
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤
        evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v dec rLo rHi sStep hvGet hse hdec hlo hhi hregEq
    have hsound := checkShiftEdge_sound idx u v _ dec rLo rHi (readReg s u.loopReg) hse hdec hlo hhi
    have hvNode : checkNodeAt cert vIdx v = .ok () := by
      simpa using checkNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
    cases hvu : v.regUnconstrained with
    | false =>
      have heq := hregEq hvu
      have hinv := hsound.1 hvu
      rw [heq]
      exact ⟨fun _ => ⟨hinv.2.2.1, hinv.2.2.2⟩, hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
    | true =>
      have hsl := checkNodeAt_unconstrained_slopes cert vIdx v hvNode hvu
      have hr1 : evalRank v (readReg sStep v.loopReg) = evalRank v (readReg s u.loopReg - dec) := by
        simp [evalRank, hsl.1]
      have hr2 : evalRemMin v (readReg sStep v.loopReg) = evalRemMin v (readReg s u.loopReg - dec) := by
        simp [evalRemMin, hsl.2.1]
      have hr3 : evalRemMax v (readReg sStep v.loopReg) = evalRemMax v (readReg s u.loopReg - dec) := by
        simp [evalRemMax, hsl.2.2]
      rw [hr1, hr2, hr3]
      exact ⟨(fun h => by cases h), hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
  -- Helper: evaluate target node affine functions when register `rd` receives constant `newVal`
  have eval_const_target : ∀ (vIdx : Nat) (v : CertNode) (rd : Fin 4) (newVal rLo rHi : Nat) (sStep : CoreState),
      cert.nodes[vIdx]? = some v →
      checkConstEdge idx u v rd (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) newVal rLo rHi = .ok () →
      rLo ≤ readReg s u.loopReg → readReg s u.loopReg ≤ rHi →
      readReg sStep rd = newVal →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) ∧
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤
        (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMin v (readReg sStep v.loopReg) ∧
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤
        evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v rd newVal rLo rHi sStep hvGet hce hlo hhi hrdEq
    have hsound := checkConstEdge_sound idx u v rd _ newVal rLo rHi (readReg s u.loopReg) hce hlo hhi
    have hvNode : checkNodeAt cert vIdx v = .ok () := by
      simpa using checkNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
    cases hvu : v.regUnconstrained with
    | false =>
      have hinv := hsound.1 hvu
      have hreadV : readReg sStep v.loopReg = newVal := by rw [hinv.1, hrdEq]
      rw [hreadV]
      exact ⟨fun _ => ⟨hinv.2.1, hinv.2.2⟩, hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
    | true =>
      have hsl := checkNodeAt_unconstrained_slopes cert vIdx v hvNode hvu
      have hr1 : evalRank v (readReg sStep v.loopReg) = evalRank v newVal := by
        simp [evalRank, hsl.1]
      have hr2 : evalRemMin v (readReg sStep v.loopReg) = evalRemMin v newVal := by
        simp [evalRemMin, hsl.2.1]
      have hr3 : evalRemMax v (readReg sStep v.loopReg) = evalRemMax v newVal := by
        simp [evalRemMax, hsl.2.2]
      rw [hr1, hr2, hr3]
      exact ⟨(fun h => by cases h), hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
  have finish : ∀ (vIdx : Nat) (v : CertNode),
      cert.nodes[vIdx]? = some v →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).setHalted = false →
      let sStep := stepCycle cert.prog cert.cfg s (env 0)
      sStep.pc = v.pc →
      sStep.r0 < 65536 ∧ sStep.r1 < 65536 ∧ sStep.r2 < 65536 ∧ sStep.r3 < 65536 →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) →
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) →
      evalRemMin u (readReg s u.loopReg) ≤ (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))) + evalRemMin v (readReg sStep v.loopReg) →
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤ evalRemMax u (readReg s u.loopReg) →
      ∃ (vIdx' : Nat) (v' : CertNode) (cost : Nat),
        cert.nodes[vIdx']? = some v' ∧
        0 < cost ∧
        let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
        (∀ t, t < d1 →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
        let s1 := runCycles cert.prog cert.cfg s env d1
        nodeSatisfies v' s1 ∧
        s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
        s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
        evalRank v' (readReg s1 v'.loopReg) < evalRank u (readReg s u.loopReg) ∧
        evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v' (readReg s1 v'.loopReg) ∧
        cost + evalRemMax v' (readReg s1 v'.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v hvGet hcomp hnhalt sStep hvPc hvRegs hvInv hvRank hvMin hvMax
    let cost := 1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))
    have hrun := complete_instr_plus_delay cert.prog cert.cfg s env henv ⟨hd1, hd2⟩ hdf
      htx hown hcIdx f0 hdiv hf0 hdc hnh hnf hbank hcomp hnhalt
    rcases hrun with ⟨_, _, hBet, hEndPc, hEndR0, hEndR1, hEndR2, hEndR3, _, _, hEndDc, hEndH, hEndF, _, hEndDiv, _⟩
    let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
    let s1 := runCycles cert.prog cert.cfg s env d1
    have hreadEq : ∀ rd, readReg s1 rd = readReg sStep rd := by
      intro rd
      rcases rd with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hEndR0
      | 1, _ => exact hEndR1
      | 2, _ => exact hEndR2
      | 3, _ => exact hEndR3
    have hregEndLt : readReg s1 v.loopReg < 65536 := by
      rw [hreadEq]
      rcases v.loopReg with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hvRegs.1
      | 1, _ => exact hvRegs.2.1
      | 2, _ => exact hvRegs.2.2.1
      | 3, _ => exact hvRegs.2.2.2
    refine ⟨vIdx, v, cost, hvGet, (by omega), ?_, ?_, hEndDiv,
      hEndR0.symm ▸ hvRegs.1, hEndR1.symm ▸ hvRegs.2.1,
      hEndR2.symm ▸ hvRegs.2.2.1, hEndR3.symm ▸ hvRegs.2.2.2,
      by rw [hreadEq]; exact hvRank,
      by rw [hreadEq]; exact hvMin,
      by rw [hreadEq]; exact hvMax⟩
    · intro t ht
      cases t with
      | zero => simp [runCycles, eventOccurs, hpcNeEnd]
      | succ t =>
        have hb := hBet (t + 1) (Nat.succ_pos t) ht
        rcases hb with ⟨hexF, hcmF, _⟩
        unfold eventOccurs
        cases cert.endEv.kind <;> simp [hexF, hcmF]
    · exact ⟨hEndPc.trans hvPc, hEndDc, hEndH, hEndF, hregEndLt,
        by rw [hreadEq]; exact hvInv⟩
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, _, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hregsWrite : ∀ rd val,
      (writeReg s rd val).r0 < 65536 ∧ (writeReg s rd val).r1 < 65536 ∧
      (writeReg s rd val).r2 < 65536 ∧ (writeReg s rd val).r3 < 65536 := by
    intro rd val
    rcases rd with ⟨rv, hrv⟩
    match rv, hrv with
    | 0, _ => exact ⟨Nat.mod_lt _ (by decide), hregs.2.1, hregs.2.2.1, hregs.2.2.2⟩
    | 1, _ => exact ⟨hregs.1, Nat.mod_lt _ (by decide), hregs.2.2.1, hregs.2.2.2⟩
    | 2, _ => exact ⟨hregs.1, hregs.2.1, Nat.mod_lt _ (by decide), hregs.2.2.2⟩
    | 3, _ => exact ⟨hregs.1, hregs.2.1, hregs.2.2.1, Nat.mod_lt _ (by decide)⟩
  have hrBounds : (if u.regUnconstrained = true then 0 else u.regLo) ≤ readReg s u.loopReg ∧
      readReg s u.loopReg ≤ (if u.regUnconstrained = true then 65535 else u.regHi) := by
    cases huc : u.regUnconstrained with
    | true => simp; omega
    | false => simp [hregBnd huc]
  generalize hinstr : decodeWord (cert.prog.fetch u.pc) = instr at hnode hsupp eval_shift_target eval_const_target
  have hinstrS : decodeWord (cert.prog.fetch s.pc) = instr := by rw [hpc]; exact hinstr
  cases instr with
  | ldi rd imm sd =>
    rcases withNode_ok hnode with ⟨v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
        hpc, hinstr, evalInstr, hpcw0, hpcTeq]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' =
        readReg (writeReg s rd (imm % 65536)) rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      have hw := hregsWrite rd (imm % 65536)
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hinstrS, evalInstr] using hw
    by_cases hrd : rd = v.loopReg
    · simp only [hrd, beq_self_eq_true, ↓reduceIte] at hnode
      have hnode' : checkConstEdge idx u v rd (1 + instrDelay cert.cfg (DecodedInstr.ldi rd imm sd))
          (imm % 65536) (if u.regUnconstrained = true then 0 else u.regLo)
          (if u.regUnconstrained = true then 65535 else u.regHi) = .ok () := by
        simpa [hrd] using hnode
      have hev := eval_const_target u.nextTaken v rd (imm % 65536) _ _
        (stepCycle cert.prog cert.cfg s (env 0)) hv hnode' hrBounds.1 hrBounds.2
        (by simp [hstepRegs, readReg_writeReg_self])
      exact finish u.nextTaken v hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    · have hbne : (rd == v.loopReg) = false := beq_false_of_ne hrd
      simp only [hbne, Bool.false_eq_true, ↓reduceIte] at hnode
      have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
      have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
        hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
          intro hvu
          rw [hstepRegs, readReg_writeReg_other s rd v.loopReg _ hrd, (hse.1 hvu).2.1]
          omega)
      exact finish u.nextTaken v hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | outPins n sd =>
    rcases withNode_ok hnode with ⟨v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
        hpc, hinstr, evalInstr, hap, hpcw0, hpcTeq]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr, hap]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hinstrS, evalInstr, hap] using hregs
    have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
    have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
      hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
        intro hvu; rw [hstepRegs, (hse.1 hvu).2.1]; omega)
    exact finish u.nextTaken v hv (by simp [hinstrS, evalInstr, hap]) (by simp [hinstrS, evalInstr, hap])
      hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | nop sd =>
    rcases withNode_ok hnode with ⟨v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
        hpc, hinstr, evalInstr, hpcw0, hpcTeq]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hinstrS, evalInstr] using hregs
    have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
    have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
      hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
        intro hvu; rw [hstepRegs, (hse.1 hvu).2.1]; omega)
    exact finish u.nextTaken v hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
      hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | pull ife blk sd =>
    rcases guardCert_ok hnode with ⟨hnb, hnode⟩
    have hblkF : blk = false := by simpa using hnb
    subst hblkF
    rcases withNode_ok hnode with ⟨v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hcomp : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
      simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp)
    have hnhalt : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).setHalted = false := by
      simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp)
    have hjNone : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).jumpTarget = none := by
      simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp)
    have hrNone : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).regWrite = none := by
      simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp)
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hcomp, hjNone, hpcw0, hpcTeq]
      rw [hpc]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hrNone]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hrNone] using hregs
    have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
    have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
      hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
        intro hvu; rw [hstepRegs, (hse.1 hvu).2.1]; omega)
    exact finish u.nextTaken v hv hcomp hnhalt
      hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | jmp jcond target sd =>
    cases jcond with
    | unsupported c sel => simp [isSupportedInstr] at hsupp
    | always =>
      rcases withNode_ok hnode with ⟨v, hv, hnode⟩
      rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
      have hpcTeq : v.pc = target % 1024 := by simpa [beq_iff_eq] using hpcT
      have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
        simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr, hpcw0, hpcTeq]
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
      have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
        hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
          intro hvu; rw [hstepRegs, (hse.1 hvu).2.1]; omega)
      exact finish u.nextTaken v hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regDec rd =>
      rcases guardCert_ok hnode with ⟨hrm, hnode⟩
      simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hrm
      rcases hrm with ⟨hucF, hlrEq⟩
      rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
      have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' =
          readReg (writeReg s rd ((readReg s rd + 65535) % 65536)) rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        have hw := hregsWrite rd ((readReg s rd + 65535) % 65536)
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hw
      by_cases hrz : readReg s u.loopReg = 0
      · have hlo0 : u.regLo = 0 := by omega
        rw [hlo0] at hBrF
        simp only [beq_self_eq_true, ↓reduceIte] at hBrF
        rcases withNode_ok hBrF with ⟨vf, hvf, hBrF⟩
        rcases guardCert_ok hBrF with ⟨hvfPc, hce⟩
        have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
        have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
            hpc, hinstr, evalInstr, hrzRd, hpcw0, hvfPcEq]
        have hev := eval_const_target u.nextFallthrough vf rd 65535 0 0
          (stepCycle cert.prog cert.cfg s (env 0)) hvf hce (by omega) (by omega)
          (by rw [hstepRegs, readReg_writeReg_self, hrzRd])
        exact finish u.nextFallthrough vf hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · have hhiPos : 0 < u.regHi := by omega
        rw [if_pos hhiPos] at hBrT
        rcases withNode_ok hBrT with ⟨vt, hvt, hBrT⟩
        rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
        have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
        have hnzRd : (readReg s rd != 0) = true := by rw [← hlrEq]; simp; omega
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr, hnzRd, hpcw0, hvtPcEq]
        have hseS := checkShiftEdge_sound idx u vt _ 1 (max u.regLo 1) u.regHi (readReg s u.loopReg)
          hse (by omega) (by omega) hrb.2
        have hev := eval_shift_target u.nextTaken vt 1 (max u.regLo 1) u.regHi
          (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (by omega) (by omega) hrb.2 (by
            intro hvu
            have hvtLr : u.loopReg = vt.loopReg := (hseS.1 hvu).2.1
            rw [hstepRegs, ← hvtLr, hlrEq, readReg_writeReg_self]
            have hlt : readReg s rd < 65536 := by rw [← hlrEq]; exact hregLt
            have hpos' : 0 < readReg s rd := by rw [← hlrEq]; omega
            omega)
        exact finish u.nextTaken vt hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regNonZero rd =>
      rcases guardCert_ok hnode with ⟨hrm, hnode⟩
      simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hrm
      rcases hrm with ⟨hucF, hlrEq⟩
      rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
      have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      by_cases hrz : readReg s u.loopReg = 0
      · have hlo0 : u.regLo = 0 := by omega
        rw [hlo0] at hBrF
        simp only [beq_self_eq_true, ↓reduceIte] at hBrF
        rcases withNode_ok hBrF with ⟨vf, hvf, hBrF⟩
        rcases guardCert_ok hBrF with ⟨hvfPc, hce⟩
        have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
        have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
            hpc, hinstr, evalInstr, hrzRd, hpcw0, hvfPcEq]
        have hev := eval_const_target u.nextFallthrough vf rd 0 0 0
          (stepCycle cert.prog cert.cfg s (env 0)) hvf hce (by omega) (by omega)
          (by rw [hstepRegs, hrzRd])
        exact finish u.nextFallthrough vf hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · have hhiPos : 0 < u.regHi := by omega
        rw [if_pos hhiPos] at hBrT
        rcases withNode_ok hBrT with ⟨vt, hvt, hBrT⟩
        rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
        have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
        have hnzRd : (readReg s rd != 0) = true := by rw [← hlrEq]; simp; omega
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr, hnzRd, hpcw0, hvtPcEq]
        have hseS := checkShiftEdge_sound idx u vt _ 0 (max u.regLo 1) u.regHi (readReg s u.loopReg)
          hse (Nat.zero_le _) (by omega) hrb.2
        have hev := eval_shift_target u.nextTaken vt 0 (max u.regLo 1) u.regHi
          (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (Nat.zero_le _) (by omega) hrb.2 (by
            intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
        exact finish u.nextTaken vt hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regZero rd =>
      rcases guardCert_ok hnode with ⟨hrm, hnode⟩
      simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hrm
      rcases hrm with ⟨hucF, hlrEq⟩
      rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
      have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      by_cases hrz : readReg s u.loopReg = 0
      · have hlo0 : u.regLo = 0 := by omega
        rw [hlo0] at hBrT
        simp only [beq_self_eq_true, ↓reduceIte] at hBrT
        rcases withNode_ok hBrT with ⟨vt, hvt, hBrT⟩
        rcases guardCert_ok hBrT with ⟨hvtPc, hce⟩
        have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
        have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr, hrzRd, hpcw0, hvtPcEq]
        have hev := eval_const_target u.nextTaken vt rd 0 0 0
          (stepCycle cert.prog cert.cfg s (env 0)) hvt hce (by omega) (by omega)
          (by rw [hstepRegs, hrzRd])
        exact finish u.nextTaken vt hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · have hhiPos : 0 < u.regHi := by omega
        rw [if_pos hhiPos] at hBrF
        rcases withNode_ok hBrF with ⟨vf, hvf, hBrF⟩
        rcases guardCert_ok hBrF with ⟨hvfPc, hse⟩
        have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
        have hnzRd : (readReg s rd == 0) = false := by rw [← hlrEq]; simp; omega
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
            hpc, hinstr, evalInstr, hnzRd, hpcw0, hvfPcEq]
        have hseS := checkShiftEdge_sound idx u vf _ 0 (max u.regLo 1) u.regHi (readReg s u.loopReg)
          hse (Nat.zero_le _) (by omega) hrb.2
        have hev := eval_shift_target u.nextFallthrough vf 0 (max u.regLo 1) u.regHi
          (stepCycle cert.prog cert.cfg s (env 0)) hvf hse (Nat.zero_le _) (by omega) hrb.2 (by
            intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
        exact finish u.nextFallthrough vf hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | inPins _ _ => simp [isSupportedInstr] at hsupp
  | outReg _ _ _ => simp [isSupportedInstr] at hsupp
  | outNull _ _ => simp [isSupportedInstr] at hsupp
  | movReg _ _ _ _ => simp [isSupportedInstr] at hsupp
  | movOsr _ _ _ => simp [isSupportedInstr] at hsupp
  | alu _ _ _ _ _ => simp [isSupportedInstr] at hsupp
  | pin _ _ _ => simp [isSupportedInstr] at hsupp
  | tableRead sd => simp [isSupportedInstr] at hsupp
  | halt sd => simp [isSupportedInstr] at hsupp
  | wait sd => simp [isSupportedInstr] at hsupp
  | unsupported op x sd => simp [isSupportedInstr] at hsupp

private theorem cert_end_occurs_now (cert : DeadlineCert)
    (hcfg : checkConfig cert = .ok ())
    (hnodes : checkNodesLoop cert 0 cert.nodes = .ok ())
    (idx : Nat) (u : CertNode) (huGet : cert.nodes[idx]? = some u)
    (hend : u.isEnd = true) (s : CoreState) (hsat : nodeSatisfies u s)
    (f0 : Nat) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (env : Nat → CycleEnv) (henv : EnvContract env) :
    ∃ T : Nat,
      evalRemMin u (readReg s u.loopReg) ≤ T ∧
      T ≤ evalRemMax u (readReg s u.loopReg) ∧
      let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
      eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env d) (env d) cert.endEv = true ∧
      (∀ t, 0 < t → t < d →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) := by
  have hnode : checkNodeAt cert idx u = .ok () := by
    simpa using checkNodesLoop_get cert cert.nodes 0 idx u hnodes huGet
  have hep := checkNodeAt_end_props cert idx u hnode hend
  rcases checkConfig_sound cert hcfg with ⟨_, _, hleW, _, _, _, _, _, hap, _⟩
  rcases hsat with ⟨hpc, hdc, hnh, hnf, _, _⟩
  rcases henv 0 with ⟨hrst0, hen0, hres0, _, _, _, _, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hbank : s.pc / 256 = cert.prog.coreIdx := by
    rw [hpc]; exact pc_in_bank cert.prog.coreIdx cert.prog.words.length u.pc hleW hep.1 hep.2.1
  have hex0 : (evalCycle cert.prog cert.cfg s (env 0)).exec = true := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank]
  have hev0 : eventOccurs cert.prog cert.cfg s (env 0) cert.endEv = true := by
    unfold eventOccurs
    rw [hpc, hep.2.2.1, beq_self_eq_true, Bool.true_and]
    cases hk : cert.endEv.kind with
    | attempt => exact hex0
    | complete =>
      have hnb := hep.2.2.2.2.2.2.2.2 hk
      have hsup := hep.2.2.2.2.2.2.2.1
      have hcm : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
        rw [hpc]
        cases hw : decodeWord (cert.prog.fetch u.pc) with
        | jmp jc tgt sd => cases jc <;> simp [evalInstr]
        | outPins n sd => simp [evalInstr, hap]
        | pull ife blk sd =>
          cases blk with
          | true => rw [hw] at hnb; exact False.elim hnb
          | false => simp only [evalInstr]; cases s.txFifo <;> (split <;> simp)
        | ldi rd imm sd => simp [evalInstr]
        | nop sd => simp [evalInstr]
        | inPins _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | outReg _ _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | outNull _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | movReg _ _ _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | movOsr _ _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | alu _ _ _ _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | pin _ _ _ => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | tableRead sd => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | halt sd => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | wait sd => rw [hw] at hsup; simp [isSupportedInstr] at hsup
        | unsupported op x sd => rw [hw] at hsup; simp [isSupportedInstr] at hsup
      simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hcm]
  refine ⟨0, ?_, ?_, ?_, ?_⟩
  · simp [evalRemMin, hep.2.2.2.1, hep.2.2.2.2.1]
  · simp [evalRemMax, hep.2.2.2.2.2.1, hep.2.2.2.2.2.2.1]
  · simpa [tickClock_zero _ _ _ hf0, runCycles] using hev0
  · intro t ht1 ht2; rw [tickClock_zero _ _ _ hf0] at ht2; omega

/-- Main inductive progress theorem proved by strong induction on the explicit
decreasing ranking measure `m = evalRank u (readReg s u.loopReg)`. -/
private theorem cert_progress_from_node (cert : DeadlineCert)
    (hcfg : checkConfig cert = .ok ())
    (hnodes : checkNodesLoop cert 0 cert.nodes = .ok ()) :
    ∀ (m idx : Nat) (u : CertNode) (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv),
      cert.nodes[idx]? = some u →
      nodeSatisfies u s →
      s.divider = ⟨0, f0⟩ → f0 < 256 →
      EnvContract env →
      s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536 →
      evalRank u (readReg s u.loopReg) ≤ m →
      ∃ T : Nat,
        evalRemMin u (readReg s u.loopReg) ≤ T ∧
        T ≤ evalRemMax u (readReg s u.loopReg) ∧
        let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env d) (env d) cert.endEv = true ∧
        (∀ t, 0 < t → t < d →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) := by
  intro m
  induction m with
  | zero =>
    intro idx u s f0 env huGet hsat hdiv hf0 henv hregs hrank
    cases hend : u.isEnd with
    | true => exact cert_end_occurs_now cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv
    | false =>
      have hstep := cert_step_non_end cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv hregs
      rcases hstep with ⟨_, _, _, _, _, _, _, _, _, _, _, _, hlt, _, _⟩
      omega
  | succ m ih =>
    intro idx u s f0 env huGet hsat hdiv hf0 henv hregs hrank
    cases hend : u.isEnd with
    | true => exact cert_end_occurs_now cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv
    | false =>
      have hstep := cert_step_non_end cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv hregs
      rcases hstep with ⟨vIdx, v, cost, hvGet, _, hNoEnd1, hvSat, hvDiv, hvR0, hvR1, hvR2, hvR3, hRankLt, hRemMin, hRemMax⟩
      let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
      let f1 := tickPhase cert.cfg.divFrac f0 cost
      let s1 := runCycles cert.prog cert.cfg s env d1
      have hRankLe : evalRank v (readReg s1 v.loopReg) ≤ m := by
        change evalRank v (readReg (runCycles cert.prog cert.cfg s env (tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost)) v.loopReg) ≤ m
        omega
      have hih := ih vIdx v s1 f1 (fun k => env (d1 + k)) hvGet hvSat hvDiv
        (tickPhase_lt cert.cfg.divFrac f0 cost) (fun k => henv (d1 + k))
        ⟨hvR0, hvR1, hvR2, hvR3⟩ hRankLe
      rcases hih with ⟨T2, hT2Min, hT2Max, hEnd2, hNoEnd2⟩
      have hMinTot : evalRemMin u (readReg s u.loopReg) ≤ cost + T2 := by
        dsimp only [s1, d1] at hT2Min; omega
      have hMaxTot : cost + T2 ≤ evalRemMax u (readReg s u.loopReg) := by
        dsimp only [s1, d1] at hT2Max; omega
      refine ⟨cost + T2, hMinTot, hMaxTot, ?_, ?_⟩
      · dsimp only
        rw [tickClock_add, runCycles_add]
        exact hEnd2
      · intro t htPos htLt
        rw [tickClock_add] at htLt
        by_cases ht1 : t < d1
        · exact hNoEnd1 t ht1
        · by_cases htEq : t = d1
          · subst htEq
            have hd2Pos : 0 < tickClock cert.cfg.divInt cert.cfg.divFrac f1 T2 := by
              dsimp only [d1, f1] at htLt ⊢; omega
            cases hvEnd : v.isEnd with
            | true =>
              have hvNode : checkNodeAt cert vIdx v = .ok () := by
                simpa using checkNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
              have hep := checkNodeAt_end_props cert vIdx v hvNode hvEnd
              have hT2Zero : T2 = 0 := by
                simp only [evalRemMax, hep.2.2.2.2.2.1, hep.2.2.2.2.2.2.1] at hT2Max; omega
              rw [hT2Zero, tickClock_zero _ _ _ (tickPhase_lt _ _ _)] at hd2Pos
              omega
            | false =>
              have hvNode : checkNodeAt cert vIdx v = .ok () := by
                simpa using checkNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
              have hvNeEnd := checkNodeAt_nonEnd_ne cert vIdx v hvNode hvEnd
              unfold eventOccurs
              rw [hvSat.1, hvNeEnd, Bool.false_and]
          · have hsub : 0 < t - d1 ∧ t - d1 < tickClock cert.cfg.divInt cert.cfg.divFrac f1 T2 := by
              dsimp only [d1, f1] at ht1 htEq htLt ⊢; omega
            have hrun : runCycles cert.prog cert.cfg s env t =
                runCycles cert.prog cert.cfg s1 (fun k => env (d1 + k)) (t - d1) := by
              have h := runCycles_add cert.prog cert.cfg s env d1 (t - d1)
              have htSum : d1 + (t - d1) = t := by omega
              rw [htSum] at h; exact h
            have henvEq : env (d1 + (t - d1)) = env t := by congr 1; omega
            rw [hrun, ← henvEq]
            exact hNoEnd2 (t - d1) hsub.1 hsub.2

/-- General Soundness Theorem for the Lean-Verified Deadline Certificate Checker:
For every loaded image, configuration, environment contract `A`, and certificate
accepted by `checkCert`, whenever `startEv` occurs at clock `t` (from a legal
divider phase `f0 < 256` and valid 16-bit registers), `endEv` provably occurs
and its FIRST occurrence is at `t + d` with `claimedMinClk ≤ d ≤ claimedMaxClk`. -/
theorem cert_sound (cert : DeadlineCert)
    (hcert : checkCert cert = .ok ())
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (t f0 : Nat)
    (hstart : eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env t) (env t) cert.startEv = true)
    (hdiv : (runCycles cert.prog cert.cfg s0 env t).divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hregs : (runCycles cert.prog cert.cfg s0 env t).r0 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r1 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r2 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r3 < 65536) :
    ∃ d : Nat,
      cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
      eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env (t + d)) (env (t + d)) cert.endEv = true ∧
      (∀ t', 0 < t' → t' < d →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env (t + t')) (env (t + t')) cert.endEv = false) := by
  unfold checkCert at hcert
  rcases seqCert_ok hcert with ⟨hcfg, hcert⟩
  rcases seqCert_ok hcert with ⟨hnodes, hcert⟩
  cases hst : cert.nodes[cert.startNodeIdx]? with
  | none => rw [hst] at hcert; cases hcert
  | some uStart =>
    rw [hst] at hcert
    rcases guardCert_ok hcert with ⟨hstOk, hcert⟩
    rcases guardCert_ok hcert with ⟨htkOk, hcert⟩
    rcases guardCert_ok hcert with ⟨hclkOk, _⟩
    simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at hstOk htkOk hclkOk
    rcases hstOk with ⟨⟨_, huPc⟩, huUnc⟩
    let st := runCycles cert.prog cert.cfg s0 env t
    have hstNode : checkNodeAt cert cert.startNodeIdx uStart = .ok () := by
      simpa using checkNodesLoop_get cert cert.nodes 0 cert.startNodeIdx uStart hnodes hst
    have hstSlopes := checkNodeAt_unconstrained_slopes cert cert.startNodeIdx uStart hstNode huUnc
    have hstPc : st.pc = cert.startEv.pc := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true, beq_iff_eq] at hstart
      exact hstart.1
    have hstExec : (evalCycle cert.prog cert.cfg st (env t)).exec = true := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true] at hstart
      cases hk : cert.startEv.kind with
      | attempt => simpa [hk] using hstart.2
      | complete =>
        have hcm : (evalCycle cert.prog cert.cfg st (env t)).complete = true := by
          simpa [hk] using hstart.2
        rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
        unfold evalCycle at hcm ⊢
        simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT] at hcm ⊢
        exact ((Bool.and_eq_true _ _).mp hcm).1
    have hstCore : st.dcnt = 0 ∧ st.halted = false ∧ st.fault = false := by
      rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
      unfold evalCycle at hstExec
      simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT, henT,
        Bool.true_and, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hstExec
      exact ⟨hstExec.1.2, hstExec.1.1.1.2, hstExec.1.1.2⟩
    have hregLt : readReg st uStart.loopReg < 65536 := by
      rcases uStart.loopReg with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hregs.1
      | 1, _ => exact hregs.2.1
      | 2, _ => exact hregs.2.2.1
      | 3, _ => exact hregs.2.2.2
    have hsat : nodeSatisfies uStart st :=
      ⟨hstPc.trans huPc.symm, hstCore.1, hstCore.2.1, hstCore.2.2, hregLt,
        fun h => by rw [huUnc] at h; cases h⟩
    have hprog := cert_progress_from_node cert hcfg hnodes
      (evalRank uStart (readReg st uStart.loopReg)) cert.startNodeIdx uStart st f0
      (fun k => env (t + k)) hst hsat hdiv hf0 (fun k => henv (t + k)) hregs (Nat.le_refl _)
    rcases hprog with ⟨T, hTMin, hTMax, hEnd, hNoEnd⟩
    have hTMin' : cert.claimedMinTicks ≤ T := by
      simp only [evalRemMin, hstSlopes.2.1, Nat.zero_mul, Nat.zero_add] at hTMin
      omega
    have hTMax' : T ≤ cert.claimedMaxTicks := by
      simp only [evalRemMax, hstSlopes.2.2, Nat.zero_mul, Nat.zero_add] at hTMax
      omega
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
    have hbd := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0 0 T (Nat.zero_le T)
    rw [tickClock_zero _ _ _ hf0, Nat.sub_zero, Nat.sub_zero] at hbd
    have hmonoMin : tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.claimedMinTicks ≤
        tickToClkMin cert.cfg.divInt cert.cfg.divFrac T := by
      unfold tickToClkMin
      have h1 : cert.claimedMinTicks * cert.cfg.divInt ≤ T * cert.cfg.divInt :=
        Nat.mul_le_mul_right _ hTMin'
      have h2 : cert.claimedMinTicks * cert.cfg.divFrac ≤ T * cert.cfg.divFrac :=
        Nat.mul_le_mul_right _ hTMin'
      have h3 : cert.claimedMinTicks * cert.cfg.divFrac / 256 ≤ T * cert.cfg.divFrac / 256 :=
        Nat.div_le_div_right h2
      omega
    have hmonoMax : tickToClkMax cert.cfg.divInt cert.cfg.divFrac T ≤
        tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.claimedMaxTicks := by
      unfold tickToClkMax
      have h1 : T * cert.cfg.divInt ≤ cert.claimedMaxTicks * cert.cfg.divInt :=
        Nat.mul_le_mul_right _ hTMax'
      have h2 : T * cert.cfg.divFrac + 255 ≤ cert.claimedMaxTicks * cert.cfg.divFrac + 255 := by
        have := Nat.mul_le_mul_right cert.cfg.divFrac hTMax'; omega
      have h3 : (T * cert.cfg.divFrac + 255) / 256 ≤ (cert.claimedMaxTicks * cert.cfg.divFrac + 255) / 256 :=
        Nat.div_le_div_right h2
      omega
    refine ⟨d, by omega, by omega, ?_, ?_⟩
    · rw [runCycles_add]; exact hEnd
    · intro t' ht1 ht2
      rw [runCycles_add]; exact hNoEnd t' ht1 ht2

/-! ## Multi-Protocol & Sub-Phase Certificate Checker (`checkPhaseCert` / `phase_cert_sound`)

Generalizes `checkCert` cleanly while keeping `checkCert` and `cert_sound` 100%
backwards-compatible:
* Sub-phase certification: only nodes in `cert.nodes` must belong to the
  deterministic non-WAIT subset (allowing full `pulse_teach` images whose
  request-recognition prefix uses `OP_WAIT`/`CMPW` to be certified on their
  reply phase without stripping or altering any instruction word).
* Additional deterministic opcodes: `OP_PIN`, `OP_ALU`, non-table/non-PC
  `OP_MOV` (`r0..r3`/`osr`), `OP_OUT` to `r0..r3`/`null`, data-dependent
  `jmp !rd` / `jmp rd` branches, safe `autopull` on `startEv.complete`, and
  safe `OP_IN` at an `.attempt` end event (e.g., `dshot600`, `i2s_tx`,
  `ws2812`, `spi_master`, `spi_master_fast`).
* Periodic / self-loop deadlines (`startEv.pc = endEv.pc`): `startNode` may
  reside at `endEv.pc` while every outgoing edge targets `t ≠ startNodeIdx`
  and every non-start, non-end node has `pc ≠ endEv.pc`.
-/

def isPhaseSupportedInstr : DecodedInstr → Bool
  | .jmp (.unsupported _ _) _ _ => false
  | .jmp _ _ _ => true
  | .inPins _ _ => false
  | .outPins _ _ => true
  | .outReg _ _ _ => true
  | .outNull _ _ => true
  | .pull _ _ _ => true
  | .movReg _ _ _ _ => true
  | .movOsr _ _ _ => true
  | .ldi _ _ _ => true
  | .alu _ _ _ _ _ => true
  | .pin _ _ _ => true
  | .nop _ => true
  | .tableRead _ => false
  | .halt _ => false
  | .wait _ => false
  | .unsupported _ _ _ => false

def isInPins : DecodedInstr → Bool
  | .inPins _ _ => true
  | _ => false

def withPhaseNode (cert : DeadlineCert) (idx t : Nat) (k : CertNode → Except CertError Unit) :
    Except CertError Unit :=
  guardCert (t != cert.startNodeIdx) (.invalidTargetNode idx t) <|
  withNode cert.nodes idx t k

private theorem withPhaseNode_ok {cert : DeadlineCert} {idx t : Nat}
    {k : CertNode → Except CertError Unit}
    (h : withPhaseNode cert idx t k = .ok ()) :
    t ≠ cert.startNodeIdx ∧ ∃ v, cert.nodes[t]? = some v ∧ k v = .ok () := by
  unfold withPhaseNode at h
  rcases guardCert_ok h with ⟨hne, h⟩
  rcases withNode_ok h with ⟨v, hv, hk⟩
  exact ⟨by simpa [bne] using hne, v, hv, hk⟩

def checkPhaseConfig (cert : DeadlineCert) : Except CertError Unit :=
  let p := cert.prog
  let c := cert.cfg
  let base := p.base
  guardCert (decide (p.coreIdx < 4)) .invalidCoreIdx <|
  guardCert (!p.words.isEmpty) .emptyProgram <|
  guardCert (decide (p.words.length ≤ 256)) .programTooLarge <|
  guardCert (decide (base ≤ p.entry) && decide (p.entry < base + p.words.length)) .invalidEntry <|
  guardCert (decide (base ≤ p.wrapBottom) && decide (p.wrapBottom ≤ p.wrapTop) &&
      decide (p.wrapTop < base + p.words.length)) .invalidWrap <|
  guardCert (decide (1 ≤ c.divInt) && decide (c.divInt < 65536) && decide (c.divFrac < 256))
    .invalidDivider <|
  guardCert (decide (c.outBase < 32) && decide (c.outCount ≤ 32) &&
      decide (c.sideBase < 32) && decide (c.sideCount ≤ 4) && decide (c.txPin < 32))
    .invalidPinConfig <|
  guardCert (ownerAt c.ownerLo c.ownerHi c.txPin == p.coreIdx) .txPinNotOwned <|
  guardCert (!c.sidePindir) .unsupportedConfig <|
  .ok ()

private theorem checkPhaseConfig_sound (cert : DeadlineCert) (h : checkPhaseConfig cert = .ok ()) :
    cert.prog.coreIdx < 4 ∧
    0 < cert.prog.words.length ∧ cert.prog.words.length ≤ 256 ∧
    1 ≤ cert.cfg.divInt ∧ cert.cfg.divInt < 65536 ∧ cert.cfg.divFrac < 256 ∧
    cert.cfg.txPin < 32 ∧
    ownerAt cert.cfg.ownerLo cert.cfg.ownerHi cert.cfg.txPin = cert.prog.coreIdx ∧
    cert.cfg.sidePindir = false := by
  unfold checkPhaseConfig at h
  rcases guardCert_ok h with ⟨h1, h⟩
  rcases guardCert_ok h with ⟨h2, h⟩
  rcases guardCert_ok h with ⟨h3, h⟩
  rcases guardCert_ok h with ⟨_, h⟩
  rcases guardCert_ok h with ⟨_, h⟩
  rcases guardCert_ok h with ⟨h6, h⟩
  rcases guardCert_ok h with ⟨h7, h⟩
  rcases guardCert_ok h with ⟨h8, h⟩
  rcases guardCert_ok h with ⟨h9, _⟩
  simp only [decide_eq_true_eq, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at h1 h2 h3 h6 h7 h8 h9
  have hne : 0 < cert.prog.words.length := by
    cases hw : cert.prog.words with
    | nil => simp [hw] at h2
    | cons _ _ => simp
  exact ⟨h1, hne, h3, h6.1.1, h6.1.2, h6.2, h7.2, h8, h9⟩

def checkPhaseNodeAt (cert : DeadlineCert) (idx : Nat) (u : CertNode) : Except CertError Unit :=
  let p := cert.prog
  let c := cert.cfg
  let base := p.base
  let instr := decodeWord (p.fetch u.pc)
  guardCert (decide (base ≤ u.pc) && decide (u.pc < base + p.words.length))
    (.pcOutOfBankOrBounds idx) <|
  guardCert (if u.regUnconstrained
      then u.rankSlope == 0 && u.remMinSlope == 0 && u.remMaxSlope == 0
      else decide (u.regLo ≤ u.regHi) && decide (u.regHi < 65536))
    (if u.regUnconstrained then .unconstrainedSlopeNonZero idx else .invalidRegRange idx) <|
  if u.isEnd then
    guardCert (isPhaseSupportedInstr instr || (cert.endEv.kind == .attempt && isInPins instr))
      (.unsupportedInstruction u.pc) <|
    guardCert (u.pc == cert.endEv.pc) (.endPcMismatch idx) <|
    guardCert (u.remMinSlope == 0 && u.remMinConst == 0 &&
        u.remMaxSlope == 0 && u.remMaxConst == 0) (.invalidEndNode idx) <|
    if cert.endEv.kind == .complete then
      match instr with
      | .pull _ true _ => .error (.blockingInstrInsideTx idx)
      | .outPins _ _ | .outReg _ _ _ | .outNull _ _ =>
        if c.autopull then .error (.blockingInstrInsideTx idx) else .ok ()
      | _ => .ok ()
    else .ok ()
  else
    guardCert (isPhaseSupportedInstr instr) (.unsupportedInstruction u.pc) <|
    guardCert (idx == cert.startNodeIdx || u.pc != cert.endEv.pc) (.nonEndAtEndPc idx) <|
    let cost := 1 + instrDelay c instr
    let rLo := if u.regUnconstrained then 0 else u.regLo
    let rHi := if u.regUnconstrained then 65535 else u.regHi
    let outOk := !c.autopull || (idx == cert.startNodeIdx && cert.startEv.kind == .complete)
    match instr with
    | .ldi rd imm _ =>
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        if rd == v.loopReg then
          checkConstEdge idx u v rd cost (imm % 65536) rLo rHi
        else
          checkShiftEdge idx u v cost 0 rLo rHi
    | .outPins _ _ | .outNull _ _ =>
      guardCert outOk (.blockingInstrInsideTx idx) <|
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .outReg rd _ _ =>
      guardCert outOk (.blockingInstrInsideTx idx) <|
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        guardCert (v.regUnconstrained || rd != v.loopReg) (.regMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .movReg rd _ _ _ =>
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        guardCert (v.regUnconstrained || rd != v.loopReg) (.regMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .alu aop rd _ _ _ =>
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        guardCert (aop % 8 == 7 || v.regUnconstrained || rd != v.loopReg) (.regMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .movOsr _ _ _ | .pin _ _ _ | .nop _ =>
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .pull _ block _ =>
      guardCert (!block) (.blockingInstrInsideTx idx) <|
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .jmp .always target _ =>
      withPhaseNode cert idx u.nextTaken fun v =>
        guardCert (v.pc == target % 1024) (.targetPcMismatch idx) <|
        checkShiftEdge idx u v cost 0 rLo rHi
    | .jmp (.regDec rd) target _ =>
      guardCert (!u.regUnconstrained && u.loopReg == rd) (.regMismatch idx) <|
      seqCert
        (if 0 < u.regHi then
          withPhaseNode cert idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vt cost 1 (max u.regLo 1) u.regHi
        else .ok ())
        (if u.regLo == 0 then
          withPhaseNode cert idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkConstEdge idx u vf rd cost 65535 0 0
        else .ok ())
    | .jmp (.regNonZero rd) target _ =>
      if !u.regUnconstrained && u.loopReg == rd then
        seqCert
          (if 0 < u.regHi then
            withPhaseNode cert idx u.nextTaken fun vt =>
              guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
              checkShiftEdge idx u vt cost 0 (max u.regLo 1) u.regHi
          else .ok ())
          (if u.regLo == 0 then
            withPhaseNode cert idx u.nextFallthrough fun vf =>
              guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
              checkConstEdge idx u vf rd cost 0 0 0
          else .ok ())
      else
        seqCert
          (withPhaseNode cert idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vt cost 0 rLo rHi)
          (withPhaseNode cert idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vf cost 0 rLo rHi)
    | .jmp (.regZero rd) target _ =>
      if !u.regUnconstrained && u.loopReg == rd then
        seqCert
          (if u.regLo == 0 then
            withPhaseNode cert idx u.nextTaken fun vt =>
              guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
              checkConstEdge idx u vt rd cost 0 0 0
          else .ok ())
          (if 0 < u.regHi then
            withPhaseNode cert idx u.nextFallthrough fun vf =>
              guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
              checkShiftEdge idx u vf cost 0 (max u.regLo 1) u.regHi
          else .ok ())
      else
        seqCert
          (withPhaseNode cert idx u.nextTaken fun vt =>
            guardCert (vt.pc == target % 1024) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vt cost 0 rLo rHi)
          (withPhaseNode cert idx u.nextFallthrough fun vf =>
            guardCert (vf.pc == pcSeq p u.pc) (.targetPcMismatch idx) <|
            checkShiftEdge idx u vf cost 0 rLo rHi)
    | _ => .error (.unsupportedInstruction u.pc)

def checkPhaseNodesLoop (cert : DeadlineCert) : Nat → List CertNode → Except CertError Unit
  | _, [] => .ok ()
  | idx, u :: us => seqCert (checkPhaseNodeAt cert idx u) (checkPhaseNodesLoop cert (idx + 1) us)

/-- Complete executable multi-protocol & sub-phase certificate checker. -/
def checkPhaseCert (cert : DeadlineCert) : Except CertError Unit :=
  seqCert (checkPhaseConfig cert) <|
  seqCert (checkPhaseNodesLoop cert 0 cert.nodes) <|
  match cert.nodes[cert.startNodeIdx]? with
  | none => .error .invalidStartNode
  | some startNode =>
    guardCert (!startNode.isEnd && startNode.pc == cert.startEv.pc && startNode.regUnconstrained)
      .invalidStartNode <|
    guardCert (decide (cert.claimedMinTicks ≤ startNode.remMinConst) &&
        decide (startNode.remMaxConst ≤ cert.claimedMaxTicks))
      .startTickBoundMismatch <|
    let minClk := tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.claimedMinTicks
    let maxClk := tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.claimedMaxTicks
    guardCert (decide (cert.claimedMinClk ≤ minClk) && decide (maxClk ≤ cert.claimedMaxClk))
      .clockBoundTooTight <|
    .ok ()

private theorem checkPhaseNodesLoop_get (cert : DeadlineCert) :
    ∀ nodes offset idx u,
      checkPhaseNodesLoop cert offset nodes = .ok () →
      nodes[idx]? = some u →
      checkPhaseNodeAt cert (offset + idx) u = .ok ()
  | [], _, _, _, _, hget => by simp at hget
  | _ :: _, offset, 0, u, hchk, hget => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at hget
    subst hget
    exact (seqCert_ok hchk).1
  | _ :: ns, offset, idx + 1, u, hchk, hget => by
    simp only [List.getElem?_cons_succ] at hget
    have ih := checkPhaseNodesLoop_get cert ns (offset + 1) idx u (seqCert_ok hchk).2 hget
    have hidx : offset + 1 + idx = offset + (idx + 1) := by omega
    rwa [hidx] at ih

private theorem checkPhaseNodeAt_unconstrained_slopes (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkPhaseNodeAt cert idx u = .ok ()) (huc : u.regUnconstrained = true) :
    u.rankSlope = 0 ∧ u.remMinSlope = 0 ∧ u.remMaxSlope = 0 := by
  unfold checkPhaseNodeAt at hnode
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨h2, _⟩
  rw [huc] at h2
  simp only [↓reduceIte, Bool.and_eq_true, beq_iff_eq] at h2
  exact ⟨h2.1.1, h2.1.2, h2.2⟩

private theorem checkPhaseNodeAt_end_props (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkPhaseNodeAt cert idx u = .ok ()) (hend : u.isEnd = true) :
    cert.prog.base ≤ u.pc ∧ u.pc < cert.prog.base + cert.prog.words.length ∧
    u.pc = cert.endEv.pc ∧
    u.remMinSlope = 0 ∧ u.remMinConst = 0 ∧ u.remMaxSlope = 0 ∧ u.remMaxConst = 0 ∧
    (isPhaseSupportedInstr (decodeWord (cert.prog.fetch u.pc)) = true ∨
      (cert.endEv.kind = .attempt ∧ isInPins (decodeWord (cert.prog.fetch u.pc)) = true)) ∧
    (cert.endEv.kind = .complete →
      match decodeWord (cert.prog.fetch u.pc) with
      | .pull _ true _ => False
      | .outPins _ _ | .outReg _ _ _ | .outNull _ _ => cert.cfg.autopull = false
      | _ => True) := by
  unfold checkPhaseNodeAt at hnode
  rcases guardCert_ok hnode with ⟨hbnd, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rw [hend] at hnode
  simp only [↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨hsupp, hnode⟩
  rcases guardCert_ok hnode with ⟨hepc, hnode⟩
  rcases guardCert_ok hnode with ⟨hrem, hnode⟩
  simp only [Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq] at hbnd hsupp hepc hrem
  have hcompOk : cert.endEv.kind = .complete →
      match decodeWord (cert.prog.fetch u.pc) with
      | .pull _ true _ => False
      | .outPins _ _ | .outReg _ _ _ | .outNull _ _ => cert.cfg.autopull = false
      | _ => True := by
    intro hk
    rw [hk] at hnode
    simp only [beq_self_eq_true, ↓reduceIte] at hnode
    cases hw : decodeWord (cert.prog.fetch u.pc) with
    | pull ife blk sd =>
      cases blk with
      | false => trivial
      | true => rw [hw] at hnode; cases hnode
    | outPins n sd =>
      rw [hw] at hnode
      cases hap : cert.cfg.autopull with
      | false => rfl
      | true => rw [hap] at hnode; simp at hnode
    | outReg rd n sd =>
      rw [hw] at hnode
      cases hap : cert.cfg.autopull with
      | false => rfl
      | true => rw [hap] at hnode; simp at hnode
    | outNull n sd =>
      rw [hw] at hnode
      cases hap : cert.cfg.autopull with
      | false => rfl
      | true => rw [hap] at hnode; simp at hnode
    | _ => trivial
  exact ⟨hbnd.1, hbnd.2, hepc, hrem.1.1.1, hrem.1.1.2, hrem.1.2, hrem.2, hsupp, hcompOk⟩

private theorem checkPhaseNodeAt_nonEnd_ne (cert : DeadlineCert) (idx : Nat) (u : CertNode)
    (hnode : checkPhaseNodeAt cert idx u = .ok ()) (hnend : u.isEnd = false)
    (hnotStart : idx ≠ cert.startNodeIdx) :
    (u.pc == cert.endEv.pc) = false := by
  unfold checkPhaseNodeAt at hnode
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rw [hnend] at hnode
  simp only [Bool.false_eq_true, ↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rcases guardCert_ok hnode with ⟨hne, _⟩
  simp only [Bool.or_eq_true, beq_iff_eq, bne_iff_ne] at hne
  rcases hne with heq | hpcNe
  · exact absurd heq hnotStart
  · exact beq_false_of_ne hpcNe

private theorem phase_step_non_end (cert : DeadlineCert)
    (hcfg : checkPhaseConfig cert = .ok ())
    (hnodes : checkPhaseNodesLoop cert 0 cert.nodes = .ok ())
    (idx : Nat) (u : CertNode)
    (huGet : cert.nodes[idx]? = some u)
    (hnend : u.isEnd = false)
    (s : CoreState) (hsat : nodeSatisfies u s)
    (f0 : Nat) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (env : Nat → CycleEnv) (henv : EnvContract env)
    (hregs : s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536)
    (hstartComp : idx = cert.startNodeIdx → cert.startEv.kind = .complete →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true) :
    ∃ (vIdx : Nat) (v : CertNode) (cost : Nat),
      vIdx ≠ cert.startNodeIdx ∧
      cert.nodes[vIdx]? = some v ∧
      0 < cost ∧
      let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
      (∀ t, 0 < t → t < d1 →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
      let s1 := runCycles cert.prog cert.cfg s env d1
      nodeSatisfies v s1 ∧
      s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
      s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
      evalRank v (readReg s1 v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v (readReg s1 v.loopReg) ∧
      cost + evalRemMax v (readReg s1 v.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
  have hnode : checkPhaseNodeAt cert idx u = .ok () := by
    simpa using checkPhaseNodesLoop_get cert cert.nodes 0 idx u hnodes huGet
  rcases checkPhaseConfig_sound cert hcfg with
    ⟨hcIdx, hneW, hleW, hd1, hd2, hdf, htx, hown, _⟩
  rcases hsat with ⟨hpc, hdc, hnh, hnf, hregLt, hregBnd⟩
  unfold checkPhaseNodeAt at hnode
  rcases guardCert_ok hnode with ⟨hbounds, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  rw [hnend] at hnode
  simp only [Bool.false_eq_true, ↓reduceIte] at hnode
  rcases guardCert_ok hnode with ⟨hsupp, hnode⟩
  rcases guardCert_ok hnode with ⟨_, hnode⟩
  simp only [Bool.and_eq_true, decide_eq_true_eq, ProgramImage.base] at hbounds
  have hbankU : u.pc / 256 = cert.prog.coreIdx :=
    pc_in_bank cert.prog.coreIdx cert.prog.words.length u.pc hleW hbounds.1 hbounds.2
  have hbank : s.pc / 256 = cert.prog.coreIdx := by rw [hpc]; exact hbankU
  have eval_shift_target : ∀ (vIdx : Nat) (v : CertNode) (dec rLo rHi : Nat) (sStep : CoreState),
      cert.nodes[vIdx]? = some v →
      checkShiftEdge idx u v (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) dec rLo rHi = .ok () →
      dec ≤ rLo → rLo ≤ readReg s u.loopReg → readReg s u.loopReg ≤ rHi →
      (v.regUnconstrained = false → readReg sStep v.loopReg = readReg s u.loopReg - dec) →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) ∧
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤
        (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMin v (readReg sStep v.loopReg) ∧
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤
        evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v dec rLo rHi sStep hvGet hse hdec hlo hhi hregEq
    have hsound := checkShiftEdge_sound idx u v _ dec rLo rHi (readReg s u.loopReg) hse hdec hlo hhi
    have hvNode : checkPhaseNodeAt cert vIdx v = .ok () := by
      simpa using checkPhaseNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
    cases hvu : v.regUnconstrained with
    | false =>
      have heq := hregEq hvu
      have hinv := hsound.1 hvu
      rw [heq]
      exact ⟨fun _ => ⟨hinv.2.2.1, hinv.2.2.2⟩, hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
    | true =>
      have hsl := checkPhaseNodeAt_unconstrained_slopes cert vIdx v hvNode hvu
      have hr1 : evalRank v (readReg sStep v.loopReg) = evalRank v (readReg s u.loopReg - dec) := by
        simp [evalRank, hsl.1]
      have hr2 : evalRemMin v (readReg sStep v.loopReg) = evalRemMin v (readReg s u.loopReg - dec) := by
        simp [evalRemMin, hsl.2.1]
      have hr3 : evalRemMax v (readReg sStep v.loopReg) = evalRemMax v (readReg s u.loopReg - dec) := by
        simp [evalRemMax, hsl.2.2]
      rw [hr1, hr2, hr3]
      exact ⟨(fun h => by cases h), hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
  have eval_const_target : ∀ (vIdx : Nat) (v : CertNode) (rd : Fin 4) (newVal rLo rHi : Nat) (sStep : CoreState),
      cert.nodes[vIdx]? = some v →
      checkConstEdge idx u v rd (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) newVal rLo rHi = .ok () →
      rLo ≤ readReg s u.loopReg → readReg s u.loopReg ≤ rHi →
      readReg sStep rd = newVal →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) ∧
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) ∧
      evalRemMin u (readReg s u.loopReg) ≤
        (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMin v (readReg sStep v.loopReg) ∧
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤
        evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v rd newVal rLo rHi sStep hvGet hce hlo hhi hrdEq
    have hsound := checkConstEdge_sound idx u v rd _ newVal rLo rHi (readReg s u.loopReg) hce hlo hhi
    have hvNode : checkPhaseNodeAt cert vIdx v = .ok () := by
      simpa using checkPhaseNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
    cases hvu : v.regUnconstrained with
    | false =>
      have hinv := hsound.1 hvu
      have hreadV : readReg sStep v.loopReg = newVal := by rw [hinv.1, hrdEq]
      rw [hreadV]
      exact ⟨fun _ => ⟨hinv.2.1, hinv.2.2⟩, hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
    | true =>
      have hsl := checkPhaseNodeAt_unconstrained_slopes cert vIdx v hvNode hvu
      have hr1 : evalRank v (readReg sStep v.loopReg) = evalRank v newVal := by
        simp [evalRank, hsl.1]
      have hr2 : evalRemMin v (readReg sStep v.loopReg) = evalRemMin v newVal := by
        simp [evalRemMin, hsl.2.1]
      have hr3 : evalRemMax v (readReg sStep v.loopReg) = evalRemMax v newVal := by
        simp [evalRemMax, hsl.2.2]
      rw [hr1, hr2, hr3]
      exact ⟨(fun h => by cases h), hsound.2.1, hsound.2.2.1, hsound.2.2.2⟩
  have finish : ∀ (vIdx : Nat) (v : CertNode),
      vIdx ≠ cert.startNodeIdx →
      cert.nodes[vIdx]? = some v →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).setHalted = false →
      let sStep := stepCycle cert.prog cert.cfg s (env 0)
      sStep.pc = v.pc →
      sStep.r0 < 65536 ∧ sStep.r1 < 65536 ∧ sStep.r2 < 65536 ∧ sStep.r3 < 65536 →
      (v.regUnconstrained = false → v.regLo ≤ readReg sStep v.loopReg ∧ readReg sStep v.loopReg ≤ v.regHi) →
      evalRank v (readReg sStep v.loopReg) < evalRank u (readReg s u.loopReg) →
      evalRemMin u (readReg s u.loopReg) ≤ (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))) + evalRemMin v (readReg sStep v.loopReg) →
      (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))) + evalRemMax v (readReg sStep v.loopReg) ≤ evalRemMax u (readReg s u.loopReg) →
      ∃ (vIdx' : Nat) (v' : CertNode) (cost : Nat),
        vIdx' ≠ cert.startNodeIdx ∧
        cert.nodes[vIdx']? = some v' ∧
        0 < cost ∧
        let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
        (∀ t, 0 < t → t < d1 →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
        let s1 := runCycles cert.prog cert.cfg s env d1
        nodeSatisfies v' s1 ∧
        s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
        s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
        evalRank v' (readReg s1 v'.loopReg) < evalRank u (readReg s u.loopReg) ∧
        evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v' (readReg s1 v'.loopReg) ∧
        cost + evalRemMax v' (readReg s1 v'.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v hvNotStart hvGet hcomp hnhalt sStep hvPc hvRegs hvInv hvRank hvMin hvMax
    let cost := 1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch s.pc))
    have hrun := complete_instr_plus_delay cert.prog cert.cfg s env henv ⟨hd1, hd2⟩ hdf
      htx hown hcIdx f0 hdiv hf0 hdc hnh hnf hbank hcomp hnhalt
    rcases hrun with ⟨_, _, hBet, hEndPc, hEndR0, hEndR1, hEndR2, hEndR3, _, _, hEndDc, hEndH, hEndF, _, hEndDiv, _⟩
    let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
    let s1 := runCycles cert.prog cert.cfg s env d1
    have hreadEq : ∀ rd, readReg s1 rd = readReg sStep rd := by
      intro rd
      rcases rd with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hEndR0
      | 1, _ => exact hEndR1
      | 2, _ => exact hEndR2
      | 3, _ => exact hEndR3
    have hregEndLt : readReg s1 v.loopReg < 65536 := by
      rw [hreadEq]
      rcases v.loopReg with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hvRegs.1
      | 1, _ => exact hvRegs.2.1
      | 2, _ => exact hvRegs.2.2.1
      | 3, _ => exact hvRegs.2.2.2
    refine ⟨vIdx, v, cost, hvNotStart, hvGet, (by omega), ?_, ?_, hEndDiv,
      hEndR0.symm ▸ hvRegs.1, hEndR1.symm ▸ hvRegs.2.1,
      hEndR2.symm ▸ hvRegs.2.2.1, hEndR3.symm ▸ hvRegs.2.2.2,
      by rw [hreadEq]; exact hvRank,
      by rw [hreadEq]; exact hvMin,
      by rw [hreadEq]; exact hvMax⟩
    · intro t htPos htLt
      have hb := hBet t htPos htLt
      rcases hb with ⟨hexF, hcmF, _⟩
      unfold eventOccurs
      cases cert.endEv.kind <;> simp [hexF, hcmF]
    · exact ⟨hEndPc.trans hvPc, hEndDc, hEndH, hEndF, hregEndLt,
        by rw [hreadEq]; exact hvInv⟩
  rcases henv 0 with ⟨hrst0, hen0, hres0, hpcw0, _, _, _, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hregsWrite : ∀ rd val,
      (writeReg s rd val).r0 < 65536 ∧ (writeReg s rd val).r1 < 65536 ∧
      (writeReg s rd val).r2 < 65536 ∧ (writeReg s rd val).r3 < 65536 := by
    intro rd val
    rcases rd with ⟨rv, hrv⟩
    match rv, hrv with
    | 0, _ => exact ⟨Nat.mod_lt _ (by decide), hregs.2.1, hregs.2.2.1, hregs.2.2.2⟩
    | 1, _ => exact ⟨hregs.1, Nat.mod_lt _ (by decide), hregs.2.2.1, hregs.2.2.2⟩
    | 2, _ => exact ⟨hregs.1, hregs.2.1, Nat.mod_lt _ (by decide), hregs.2.2.2⟩
    | 3, _ => exact ⟨hregs.1, hregs.2.1, hregs.2.2.1, Nat.mod_lt _ (by decide)⟩
  have hrBounds : (if u.regUnconstrained = true then 0 else u.regLo) ≤ readReg s u.loopReg ∧
      readReg s u.loopReg ≤ (if u.regUnconstrained = true then 65535 else u.regHi) := by
    cases huc : u.regUnconstrained with
    | true => simp; omega
    | false => simp [hregBnd huc]
  -- Helper: any instruction that completes, does not halt, does not jump, and writes no GPR
  have step_no_reg : ∀ (vIdx : Nat) (v : CertNode),
      vIdx ≠ cert.startNodeIdx →
      cert.nodes[vIdx]? = some v →
      v.pc = pcSeq cert.prog u.pc →
      checkShiftEdge idx u v (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) 0
        (if u.regUnconstrained = true then 0 else u.regLo)
        (if u.regUnconstrained = true then 65535 else u.regHi) = .ok () →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).setHalted = false →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).jumpTarget = none →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).regWrite = none →
      ∃ (vIdx' : Nat) (v' : CertNode) (cost : Nat),
        vIdx' ≠ cert.startNodeIdx ∧
        cert.nodes[vIdx']? = some v' ∧
        0 < cost ∧
        let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
        (∀ t, 0 < t → t < d1 →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
        let s1 := runCycles cert.prog cert.cfg s env d1
        nodeSatisfies v' s1 ∧
        s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
        s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
        evalRank v' (readReg s1 v'.loopReg) < evalRank u (readReg s u.loopReg) ∧
        evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v' (readReg s1 v'.loopReg) ∧
        cost + evalRemMax v' (readReg s1 v'.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v hvNS hv hpcTeq hse hcomp hnhalt hjNone hrNone
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hcomp, hjNone, hpcw0, hpcTeq]
      rw [hpc]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hrNone]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hrNone] using hregs
    have hseS := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hse (Nat.zero_le _) hrBounds.1 hrBounds.2
    have hev := eval_shift_target vIdx v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
      hv hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
        intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
    exact finish vIdx v hvNS hv hcomp hnhalt hstepPc hstepRegsLt hev.1 hev.2.1
      (by rw [hpc]; exact hev.2.2.1) (by rw [hpc]; exact hev.2.2.2)
  -- Helper: any instruction that completes, does not halt, does not jump, and writes a single GPR `rd`
  -- distinct from `v.loopReg` (or `v.regUnconstrained = true`)
  have step_other_reg : ∀ (vIdx : Nat) (v : CertNode) (rd : Fin 4) (val : Nat),
      vIdx ≠ cert.startNodeIdx →
      cert.nodes[vIdx]? = some v →
      v.pc = pcSeq cert.prog u.pc →
      (v.regUnconstrained || rd != v.loopReg) = true →
      checkShiftEdge idx u v (1 + instrDelay cert.cfg (decodeWord (cert.prog.fetch u.pc))) 0
        (if u.regUnconstrained = true then 0 else u.regLo)
        (if u.regUnconstrained = true then 65535 else u.regHi) = .ok () →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).setHalted = false →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).jumpTarget = none →
      (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).regWrite = some (rd, val) →
      ∃ (vIdx' : Nat) (v' : CertNode) (cost : Nat),
        vIdx' ≠ cert.startNodeIdx ∧
        cert.nodes[vIdx']? = some v' ∧
        0 < cost ∧
        let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
        (∀ t, 0 < t → t < d1 →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) ∧
        let s1 := runCycles cert.prog cert.cfg s env d1
        nodeSatisfies v' s1 ∧
        s1.divider = ⟨0, tickPhase cert.cfg.divFrac f0 cost⟩ ∧
        s1.r0 < 65536 ∧ s1.r1 < 65536 ∧ s1.r2 < 65536 ∧ s1.r3 < 65536 ∧
        evalRank v' (readReg s1 v'.loopReg) < evalRank u (readReg s u.loopReg) ∧
        evalRemMin u (readReg s u.loopReg) ≤ cost + evalRemMin v' (readReg s1 v'.loopReg) ∧
        cost + evalRemMax v' (readReg s1 v'.loopReg) ≤ evalRemMax u (readReg s u.loopReg) := by
    intro vIdx v rd val hvNS hv hpcTeq hrm hse hcomp hnhalt hjNone hrSome
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hcomp, hjNone, hpcw0, hpcTeq]
      rw [hpc]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' =
        readReg (writeReg s rd val) rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hrSome]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      have hw := hregsWrite rd val
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hrSome] using hw
    have hseS := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hse (Nat.zero_le _) hrBounds.1 hrBounds.2
    have hev := eval_shift_target vIdx v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
      hv hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
        intro hvu
        rw [hvu, Bool.false_or, bne_iff_ne] at hrm
        rw [hstepRegs, readReg_writeReg_other s rd v.loopReg val hrm, (hseS.1 hvu).2.1]
        omega)
    exact finish vIdx v hvNS hv hcomp hnhalt hstepPc hstepRegsLt hev.1 hev.2.1
      (by rw [hpc]; exact hev.2.2.1) (by rw [hpc]; exact hev.2.2.2)
  generalize hinstr : decodeWord (cert.prog.fetch u.pc) = instr at hnode hsupp eval_shift_target eval_const_target step_no_reg step_other_reg
  have hinstrS : decodeWord (cert.prog.fetch s.pc) = instr := by rw [hpc]; exact hinstr
  cases instr with
  | ldi rd imm sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
      simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
        hpc, hinstr, evalInstr, hpcw0, hpcTeq]
    have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' =
        readReg (writeReg s rd (imm % 65536)) rd' := by
      intro rd'
      rcases rd' with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ | 1, _ | 2, _ | 3, _ =>
        simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr]
    have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
        (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
      have hw := hregsWrite rd (imm % 65536)
      simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
        hinstrS, evalInstr] using hw
    by_cases hrd : rd = v.loopReg
    · simp only [hrd, beq_self_eq_true, ↓reduceIte] at hnode
      have hnode' : checkConstEdge idx u v rd (1 + instrDelay cert.cfg (DecodedInstr.ldi rd imm sd))
          (imm % 65536) (if u.regUnconstrained = true then 0 else u.regLo)
          (if u.regUnconstrained = true then 65535 else u.regHi) = .ok () := by
        simpa [hrd] using hnode
      have hev := eval_const_target u.nextTaken v rd (imm % 65536) _ _
        (stepCycle cert.prog cert.cfg s (env 0)) hv hnode' hrBounds.1 hrBounds.2
        (by simp [hstepRegs, readReg_writeReg_self])
      exact finish u.nextTaken v hvNS hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    · have hbne : (rd == v.loopReg) = false := beq_false_of_ne hrd
      simp only [hbne, Bool.false_eq_true, ↓reduceIte] at hnode
      have hse := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hnode (Nat.zero_le _) hrBounds.1 hrBounds.2
      have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
        hv hnode (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
          intro hvu
          rw [hstepRegs, readReg_writeReg_other s rd v.loopReg _ hrd, (hse.1 hvu).2.1]
          omega)
      exact finish u.nextTaken v hvNS hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | outPins n sd =>
    rcases guardCert_ok hnode with ⟨houtOk, hnode⟩
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hcomp : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
      simp only [Bool.or_eq_true, Bool.not_eq_true', Bool.and_eq_true, beq_iff_eq] at houtOk
      rcases houtOk with hapF | ⟨hidxS, hkindC⟩
      · simp [hinstrS, evalInstr, hapF]
      · exact hstartComp hidxS hkindC
    have hnoStall : ((cert.cfg.autopull && decide (pullThreshold cert.cfg ≤ s.osrCnt)) && s.txFifo.isEmpty) = false := by
      rw [hinstrS] at hcomp
      unfold evalInstr at hcomp
      dsimp only at hcomp
      split at hcomp
      · simp at hcomp
      · next h => exact Bool.eq_false_iff.mpr h
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse hcomp
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall])
  | outNull n sd =>
    rcases guardCert_ok hnode with ⟨houtOk, hnode⟩
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hcomp : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
      simp only [Bool.or_eq_true, Bool.not_eq_true', Bool.and_eq_true, beq_iff_eq] at houtOk
      rcases houtOk with hapF | ⟨hidxS, hkindC⟩
      · simp [hinstrS, evalInstr, hapF]
      · exact hstartComp hidxS hkindC
    have hnoStall : ((cert.cfg.autopull && decide (pullThreshold cert.cfg ≤ s.osrCnt)) && s.txFifo.isEmpty) = false := by
      rw [hinstrS] at hcomp
      unfold evalInstr at hcomp
      dsimp only at hcomp
      split at hcomp
      · simp at hcomp
      · next h => exact Bool.eq_false_iff.mpr h
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse hcomp
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall])
  | outReg rd n sd =>
    rcases guardCert_ok hnode with ⟨houtOk, hnode⟩
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    rcases guardCert_ok hnode with ⟨hrm, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    have hcomp : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
      simp only [Bool.or_eq_true, Bool.not_eq_true', Bool.and_eq_true, beq_iff_eq] at houtOk
      rcases houtOk with hapF | ⟨hidxS, hkindC⟩
      · simp [hinstrS, evalInstr, hapF]
      · exact hstartComp hidxS hkindC
    have hnoStall : ((cert.cfg.autopull && decide (pullThreshold cert.cfg ≤ s.osrCnt)) && s.txFifo.isEmpty) = false := by
      rw [hinstrS] at hcomp
      unfold evalInstr at hcomp
      dsimp only at hcomp
      split at hcomp
      · simp at hcomp
      · next h => exact Bool.eq_false_iff.mpr h
    let refill := cert.cfg.autopull && decide (pullThreshold cert.cfg ≤ s.osrCnt)
    let osr0 := if refill then s.txFifo.headD 0 else s.osr
    let data := if cert.cfg.outShr then osr0 % (2 ^ n) else (osr0 % 2 ^ 32) / (2 ^ (32 - n))
    exact step_other_reg u.nextTaken v rd (data % 65536) hvNS hv hpcTeq hrm hse hcomp
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall])
      (by simp [hinstrS, evalInstr, hnoStall, refill, osr0, data])
  | movReg rd mop src sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    rcases guardCert_ok hnode with ⟨hrm, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    exact step_other_reg u.nextTaken v rd (evalMovSrc s mop src % 65536) hvNS hv hpcTeq hrm hse
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
  | alu aop rd useImm immOrRs sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hnode⟩
    rcases guardCert_ok hnode with ⟨hrm, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    by_cases hcmp : aop % 8 == 7
    · exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse
        (by simp [hinstrS, evalInstr, hcmp])
        (by simp [hinstrS, evalInstr, hcmp])
        (by simp [hinstrS, evalInstr, hcmp])
        (by simp [hinstrS, evalInstr, hcmp])
    · have hcmpF : (aop % 8 == 7) = false := Bool.eq_false_iff.mpr hcmp
      rw [hcmpF, Bool.false_or] at hrm
      exact step_other_reg u.nextTaken v rd (evalAlu s aop rd useImm immOrRs) hvNS hv hpcTeq hrm hse
        (by simp [hinstrS, evalInstr, hcmpF])
        (by simp [hinstrS, evalInstr, hcmpF])
        (by simp [hinstrS, evalInstr, hcmpF])
        (by simp [hinstrS, evalInstr, hcmpF])
  | movOsr mop src sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
  | pin pinIdx action sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
  | nop sd =>
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
      (by simp [hinstrS, evalInstr])
  | pull ife blk sd =>
    rcases guardCert_ok hnode with ⟨hnb, hnode⟩
    have hblkF : blk = false := by simpa using hnb
    subst hblkF
    rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
    rcases guardCert_ok hnode with ⟨hpcT, hse⟩
    have hpcTeq : v.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hpcT
    exact step_no_reg u.nextTaken v hvNS hv hpcTeq hse
      (by simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp))
      (by simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp))
      (by simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp))
      (by simp only [hinstrS, evalInstr]; cases s.txFifo <;> (split <;> simp))
  | jmp jcond target sd =>
    cases jcond with
    | unsupported c sel => simp [isPhaseSupportedInstr] at hsupp
    | always =>
      rcases withPhaseNode_ok hnode with ⟨hvNS, v, hv, hnode⟩
      rcases guardCert_ok hnode with ⟨hpcT, hse⟩
      have hpcTeq : v.pc = target % 1024 := by simpa [beq_iff_eq] using hpcT
      have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = v.pc := by
        simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr, hpcw0, hpcTeq]
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      have hseS := checkShiftEdge_sound idx u v _ 0 _ _ (readReg s u.loopReg) hse (Nat.zero_le _) hrBounds.1 hrBounds.2
      have hev := eval_shift_target u.nextTaken v 0 _ _ (stepCycle cert.prog cert.cfg s (env 0))
        hv hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
          intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
      exact finish u.nextTaken v hvNS hv (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
        hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regDec rd =>
      rcases guardCert_ok hnode with ⟨hrm, hnode⟩
      simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hrm
      rcases hrm with ⟨hucF, hlrEq⟩
      rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
      have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' =
          readReg (writeReg s rd ((readReg s rd + 65535) % 65536)) rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        have hw := hregsWrite rd ((readReg s rd + 65535) % 65536)
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hw
      by_cases hrz : readReg s u.loopReg = 0
      · have hlo0 : u.regLo = 0 := by omega
        rw [hlo0] at hBrF
        simp only [beq_self_eq_true, ↓reduceIte] at hBrF
        rcases withPhaseNode_ok hBrF with ⟨hvfNS, vf, hvf, hBrF⟩
        rcases guardCert_ok hBrF with ⟨hvfPc, hce⟩
        have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
        have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
            hpc, hinstr, evalInstr, hrzRd, hpcw0, hvfPcEq]
        have hev := eval_const_target u.nextFallthrough vf rd 65535 0 0
          (stepCycle cert.prog cert.cfg s (env 0)) hvf hce (by omega) (by omega)
          (by rw [hstepRegs, readReg_writeReg_self, hrzRd])
        exact finish u.nextFallthrough vf hvfNS hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · have hhiPos : 0 < u.regHi := by omega
        rw [if_pos hhiPos] at hBrT
        rcases withPhaseNode_ok hBrT with ⟨hvtNS, vt, hvt, hBrT⟩
        rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
        have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
        have hnzRd : (readReg s rd != 0) = true := by rw [← hlrEq]; simp; omega
        have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
          simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr, hnzRd, hpcw0, hvtPcEq]
        have hseS := checkShiftEdge_sound idx u vt _ 1 (max u.regLo 1) u.regHi (readReg s u.loopReg)
          hse (by omega) (by omega) hrb.2
        have hev := eval_shift_target u.nextTaken vt 1 (max u.regLo 1) u.regHi
          (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (by omega) (by omega) hrb.2 (by
            intro hvu
            have hvtLr : u.loopReg = vt.loopReg := (hseS.1 hvu).2.1
            rw [hstepRegs, ← hvtLr, hlrEq, readReg_writeReg_self]
            have hlt : readReg s rd < 65536 := by rw [← hlrEq]; exact hregLt
            have hpos' : 0 < readReg s rd := by rw [← hlrEq]; omega
            omega)
        exact finish u.nextTaken vt hvtNS hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
          hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regNonZero rd =>
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      dsimp only at hnode
      by_cases hmatch : (!u.regUnconstrained && u.loopReg == rd) = true
      · rw [if_pos hmatch] at hnode
        simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hmatch
        rcases hmatch with ⟨hucF, hlrEq⟩
        rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
        have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
        by_cases hrz : readReg s u.loopReg = 0
        · have hlo0 : u.regLo = 0 := by omega
          rw [hlo0] at hBrF
          simp only [beq_self_eq_true, ↓reduceIte] at hBrF
          rcases withPhaseNode_ok hBrF with ⟨hvfNS, vf, hvf, hBrF⟩
          rcases guardCert_ok hBrF with ⟨hvfPc, hce⟩
          have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
          have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
              hpc, hinstr, evalInstr, hrzRd, hpcw0, hvfPcEq]
          have hev := eval_const_target u.nextFallthrough vf rd 0 0 0
            (stepCycle cert.prog cert.cfg s (env 0)) hvf hce (by omega) (by omega)
            (by rw [hstepRegs, hrzRd])
          exact finish u.nextFallthrough vf hvfNS hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
        · have hhiPos : 0 < u.regHi := by omega
          rw [if_pos hhiPos] at hBrT
          rcases withPhaseNode_ok hBrT with ⟨hvtNS, vt, hvt, hBrT⟩
          rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
          have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
          have hnzRd : (readReg s rd != 0) = true := by rw [← hlrEq]; simp; omega
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
              hinstrS, evalInstr, hnzRd, hpcw0, hvtPcEq]
          have hseS := checkShiftEdge_sound idx u vt _ 0 (max u.regLo 1) u.regHi (readReg s u.loopReg)
            hse (Nat.zero_le _) (by omega) hrb.2
          have hev := eval_shift_target u.nextTaken vt 0 (max u.regLo 1) u.regHi
            (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (Nat.zero_le _) (by omega) hrb.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextTaken vt hvtNS hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · rw [if_neg hmatch] at hnode
        rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
        by_cases hrz : readReg s rd = 0
        · rcases withPhaseNode_ok hBrF with ⟨hvfNS, vf, hvf, hBrF⟩
          rcases guardCert_ok hBrF with ⟨hvfPc, hse⟩
          have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
              hpc, hinstr, evalInstr, hrz, hpcw0, hvfPcEq]
          have hseS := checkShiftEdge_sound idx u vf _ 0 _ _ (readReg s u.loopReg)
            hse (Nat.zero_le _) hrBounds.1 hrBounds.2
          have hev := eval_shift_target u.nextFallthrough vf 0 _ _
            (stepCycle cert.prog cert.cfg s (env 0)) hvf hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextFallthrough vf hvfNS hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
        · rcases withPhaseNode_ok hBrT with ⟨hvtNS, vt, hvt, hBrT⟩
          rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
          have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
          have hnzRd : (readReg s rd != 0) = true := by simp; omega
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
              hinstrS, evalInstr, hnzRd, hpcw0, hvtPcEq]
          have hseS := checkShiftEdge_sound idx u vt _ 0 _ _ (readReg s u.loopReg)
            hse (Nat.zero_le _) hrBounds.1 hrBounds.2
          have hev := eval_shift_target u.nextTaken vt 0 _ _
            (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextTaken vt hvtNS hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
    | regZero rd =>
      have hstepRegs : ∀ rd', readReg (stepCycle cert.prog cert.cfg s (env 0)) rd' = readReg s rd' := by
        intro rd'
        rcases rd' with ⟨rv, hrv⟩
        match rv, hrv with
        | 0, _ | 1, _ | 2, _ | 3, _ =>
          simp [stepCycle, evalCycle, readReg, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
            hinstrS, evalInstr]
      have hstepRegsLt : (stepCycle cert.prog cert.cfg s (env 0)).r0 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r1 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r2 < 65536 ∧
          (stepCycle cert.prog cert.cfg s (env 0)).r3 < 65536 := by
        simpa [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
          hinstrS, evalInstr] using hregs
      dsimp only at hnode
      by_cases hmatch : (!u.regUnconstrained && u.loopReg == rd) = true
      · rw [if_pos hmatch] at hnode
        simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at hmatch
        rcases hmatch with ⟨hucF, hlrEq⟩
        rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
        have hrb : u.regLo ≤ readReg s u.loopReg ∧ readReg s u.loopReg ≤ u.regHi := hregBnd hucF
        by_cases hrz : readReg s u.loopReg = 0
        · have hlo0 : u.regLo = 0 := by omega
          rw [hlo0] at hBrT
          simp only [beq_self_eq_true, ↓reduceIte] at hBrT
          rcases withPhaseNode_ok hBrT with ⟨hvtNS, vt, hvt, hBrT⟩
          rcases guardCert_ok hBrT with ⟨hvtPc, hce⟩
          have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
          have hrzRd : readReg s rd = 0 := by rw [← hlrEq]; exact hrz
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
              hinstrS, evalInstr, hrzRd, hpcw0, hvtPcEq]
          have hev := eval_const_target u.nextTaken vt rd 0 0 0
            (stepCycle cert.prog cert.cfg s (env 0)) hvt hce (by omega) (by omega)
            (by rw [hstepRegs, hrzRd])
          exact finish u.nextTaken vt hvtNS hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
        · have hhiPos : 0 < u.regHi := by omega
          rw [if_pos hhiPos] at hBrF
          rcases withPhaseNode_ok hBrF with ⟨hvfNS, vf, hvf, hBrF⟩
          rcases guardCert_ok hBrF with ⟨hvfPc, hse⟩
          have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
          have hnzRd : (readReg s rd == 0) = false := by rw [← hlrEq]; simp; omega
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
              hpc, hinstr, evalInstr, hnzRd, hpcw0, hvfPcEq]
          have hseS := checkShiftEdge_sound idx u vf _ 0 (max u.regLo 1) u.regHi (readReg s u.loopReg)
            hse (Nat.zero_le _) (by omega) hrb.2
          have hev := eval_shift_target u.nextFallthrough vf 0 (max u.regLo 1) u.regHi
            (stepCycle cert.prog cert.cfg s (env 0)) hvf hse (Nat.zero_le _) (by omega) hrb.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextFallthrough vf hvfNS hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
      · rw [if_neg hmatch] at hnode
        rcases seqCert_ok hnode with ⟨hBrT, hBrF⟩
        by_cases hrz : readReg s rd = 0
        · rcases withPhaseNode_ok hBrT with ⟨hvtNS, vt, hvt, hBrT⟩
          rcases guardCert_ok hBrT with ⟨hvtPc, hse⟩
          have hvtPcEq : vt.pc = target % 1024 := by simpa [beq_iff_eq] using hvtPc
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vt.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank,
              hinstrS, evalInstr, hrz, hpcw0, hvtPcEq]
          have hseS := checkShiftEdge_sound idx u vt _ 0 _ _ (readReg s u.loopReg)
            hse (Nat.zero_le _) hrBounds.1 hrBounds.2
          have hev := eval_shift_target u.nextTaken vt 0 _ _
            (stepCycle cert.prog cert.cfg s (env 0)) hvt hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextTaken vt hvtNS hvt (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
        · rcases withPhaseNode_ok hBrF with ⟨hvfNS, vf, hvf, hBrF⟩
          rcases guardCert_ok hBrF with ⟨hvfPc, hse⟩
          have hvfPcEq : vf.pc = pcSeq cert.prog u.pc := by simpa [beq_iff_eq] using hvfPc
          have hnzRd : (readReg s rd == 0) = false := by simp; omega
          have hstepPc : (stepCycle cert.prog cert.cfg s (env 0)).pc = vf.pc := by
            simp [stepCycle, evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbankU,
              hpc, hinstr, evalInstr, hnzRd, hpcw0, hvfPcEq]
          have hseS := checkShiftEdge_sound idx u vf _ 0 _ _ (readReg s u.loopReg)
            hse (Nat.zero_le _) hrBounds.1 hrBounds.2
          have hev := eval_shift_target u.nextFallthrough vf 0 _ _
            (stepCycle cert.prog cert.cfg s (env 0)) hvf hse (Nat.zero_le _) hrBounds.1 hrBounds.2 (by
              intro hvu; rw [hstepRegs, (hseS.1 hvu).2.1]; omega)
          exact finish u.nextFallthrough vf hvfNS hvf (by simp [hinstrS, evalInstr]) (by simp [hinstrS, evalInstr])
            hstepPc hstepRegsLt hev.1 hev.2.1 (by rw [hinstrS]; exact hev.2.2.1) (by rw [hinstrS]; exact hev.2.2.2)
  | inPins _ _ => simp [isPhaseSupportedInstr] at hsupp
  | tableRead _ => simp [isPhaseSupportedInstr] at hsupp
  | halt _ => simp [isPhaseSupportedInstr] at hsupp
  | wait _ => simp [isPhaseSupportedInstr] at hsupp
  | unsupported _ _ _ => simp [isPhaseSupportedInstr] at hsupp

private theorem phase_end_occurs_now (cert : DeadlineCert)
    (hcfg : checkPhaseConfig cert = .ok ())
    (hnodes : checkPhaseNodesLoop cert 0 cert.nodes = .ok ())
    (idx : Nat) (u : CertNode) (huGet : cert.nodes[idx]? = some u)
    (hend : u.isEnd = true) (s : CoreState) (hsat : nodeSatisfies u s)
    (f0 : Nat) (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (env : Nat → CycleEnv) (henv : EnvContract env) :
    ∃ T : Nat,
      evalRemMin u (readReg s u.loopReg) ≤ T ∧
      T ≤ evalRemMax u (readReg s u.loopReg) ∧
      let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
      eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env d) (env d) cert.endEv = true ∧
      (∀ t, 0 < t → t < d →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) := by
  have hnode : checkPhaseNodeAt cert idx u = .ok () := by
    simpa using checkPhaseNodesLoop_get cert cert.nodes 0 idx u hnodes huGet
  have hep := checkPhaseNodeAt_end_props cert idx u hnode hend
  rcases checkPhaseConfig_sound cert hcfg with ⟨_, _, hleW, _, _, _, _, _, _⟩
  rcases hsat with ⟨hpc, hdc, hnh, hnf, _, _⟩
  rcases henv 0 with ⟨hrst0, hen0, hres0, _, _, _, _, _, _⟩
  have hcnt0 : s.divider.cnt = 0 := by rw [hdiv]
  have hbank : s.pc / 256 = cert.prog.coreIdx := by
    rw [hpc]; exact pc_in_bank cert.prog.coreIdx cert.prog.words.length u.pc hleW hep.1 hep.2.1
  have hex0 : (evalCycle cert.prog cert.cfg s (env 0)).exec = true := by
    simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank]
  have hev0 : eventOccurs cert.prog cert.cfg s (env 0) cert.endEv = true := by
    unfold eventOccurs
    rw [hpc, hep.2.2.1, beq_self_eq_true, Bool.true_and]
    cases hk : cert.endEv.kind with
    | attempt => exact hex0
    | complete =>
      have hnb := hep.2.2.2.2.2.2.2.2 hk
      have hsupOr := hep.2.2.2.2.2.2.2.1
      have hsup : isPhaseSupportedInstr (decodeWord (cert.prog.fetch u.pc)) = true := by
        rcases hsupOr with h | ⟨hka, _⟩
        · exact h
        · rw [hk] at hka; cases hka
      have hcm : (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true := by
        rw [hpc]
        cases hw : decodeWord (cert.prog.fetch u.pc) with
        | jmp jc tgt sd => cases jc <;> simp [evalInstr]
        | outPins n sd => rw [hw] at hnb; simp [evalInstr, hnb]
        | outReg rd n sd => rw [hw] at hnb; simp [evalInstr, hnb]
        | outNull n sd => rw [hw] at hnb; simp [evalInstr, hnb]
        | pull ife blk sd =>
          cases blk with
          | true => rw [hw] at hnb; exact False.elim hnb
          | false => simp only [evalInstr]; cases s.txFifo <;> (split <;> simp)
        | movReg rd mop src sd => simp [evalInstr]
        | movOsr mop src sd => simp [evalInstr]
        | ldi rd imm sd => simp [evalInstr]
        | alu aop rd useImm immOrRs sd =>
          simp only [evalInstr]; split <;> rfl
        | pin pinIdx action sd => simp [evalInstr]
        | nop sd => simp [evalInstr]
        | inPins _ _ => rw [hw] at hsup; simp [isPhaseSupportedInstr] at hsup
        | tableRead _ => rw [hw] at hsup; simp [isPhaseSupportedInstr] at hsup
        | halt _ => rw [hw] at hsup; simp [isPhaseSupportedInstr] at hsup
        | wait _ => rw [hw] at hsup; simp [isPhaseSupportedInstr] at hsup
        | unsupported _ _ _ => rw [hw] at hsup; simp [isPhaseSupportedInstr] at hsup
      simp [evalCycle, hrst0, hres0, hen0, hcnt0, hnh, hnf, hdc, hbank, hcm]
  refine ⟨0, ?_, ?_, ?_, ?_⟩
  · simp [evalRemMin, hep.2.2.2.1, hep.2.2.2.2.1]
  · simp [evalRemMax, hep.2.2.2.2.2.1, hep.2.2.2.2.2.2.1]
  · simpa [tickClock_zero _ _ _ hf0, runCycles] using hev0
  · intro t ht1 ht2; rw [tickClock_zero _ _ _ hf0] at ht2; omega

private theorem phase_progress_from_node (cert : DeadlineCert)
    (hcfg : checkPhaseConfig cert = .ok ())
    (hnodes : checkPhaseNodesLoop cert 0 cert.nodes = .ok ()) :
    ∀ (m idx : Nat) (u : CertNode) (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv),
      cert.nodes[idx]? = some u →
      nodeSatisfies u s →
      s.divider = ⟨0, f0⟩ → f0 < 256 →
      EnvContract env →
      s.r0 < 65536 ∧ s.r1 < 65536 ∧ s.r2 < 65536 ∧ s.r3 < 65536 →
      (idx = cert.startNodeIdx → cert.startEv.kind = .complete →
        (evalInstr cert.cfg s (decodeWord (cert.prog.fetch s.pc))).complete = true) →
      evalRank u (readReg s u.loopReg) ≤ m →
      ∃ T : Nat,
        evalRemMin u (readReg s u.loopReg) ≤ T ∧
        T ≤ evalRemMax u (readReg s u.loopReg) ∧
        let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env d) (env d) cert.endEv = true ∧
        (∀ t, 0 < t → t < d →
          eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s env t) (env t) cert.endEv = false) := by
  intro m
  induction m with
  | zero =>
    intro idx u s f0 env huGet hsat hdiv hf0 henv hregs hsc hrank
    cases hend : u.isEnd with
    | true => exact phase_end_occurs_now cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv
    | false =>
      have hstep := phase_step_non_end cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv hregs hsc
      rcases hstep with ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, hlt, _, _⟩
      omega
  | succ m ih =>
    intro idx u s f0 env huGet hsat hdiv hf0 henv hregs hsc hrank
    cases hend : u.isEnd with
    | true => exact phase_end_occurs_now cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv
    | false =>
      have hstep := phase_step_non_end cert hcfg hnodes idx u huGet hend s hsat f0 hdiv hf0 env henv hregs hsc
      rcases hstep with ⟨vIdx, v, cost, hvNotStart, hvGet, _, hNoEnd1, hvSat, hvDiv, hvR0, hvR1, hvR2, hvR3, hRankLt, hRemMin, hRemMax⟩
      let d1 := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost
      let f1 := tickPhase cert.cfg.divFrac f0 cost
      let s1 := runCycles cert.prog cert.cfg s env d1
      have hRankLe : evalRank v (readReg s1 v.loopReg) ≤ m := by
        change evalRank v (readReg (runCycles cert.prog cert.cfg s env (tickClock cert.cfg.divInt cert.cfg.divFrac f0 cost)) v.loopReg) ≤ m
        omega
      have hih := ih vIdx v s1 f1 (fun k => env (d1 + k)) hvGet hvSat hvDiv
        (tickPhase_lt cert.cfg.divFrac f0 cost) (fun k => henv (d1 + k))
        ⟨hvR0, hvR1, hvR2, hvR3⟩ (fun h => absurd h hvNotStart) hRankLe
      rcases hih with ⟨T2, hT2Min, hT2Max, hEnd2, hNoEnd2⟩
      have hMinTot : evalRemMin u (readReg s u.loopReg) ≤ cost + T2 := by
        dsimp only [s1, d1] at hT2Min; omega
      have hMaxTot : cost + T2 ≤ evalRemMax u (readReg s u.loopReg) := by
        dsimp only [s1, d1] at hT2Max; omega
      refine ⟨cost + T2, hMinTot, hMaxTot, ?_, ?_⟩
      · dsimp only
        rw [tickClock_add, runCycles_add]
        exact hEnd2
      · intro t htPos htLt
        rw [tickClock_add] at htLt
        by_cases ht1 : t < d1
        · exact hNoEnd1 t htPos ht1
        · by_cases htEq : t = d1
          · subst htEq
            have hd2Pos : 0 < tickClock cert.cfg.divInt cert.cfg.divFrac f1 T2 := by
              dsimp only [d1, f1] at htLt ⊢; omega
            cases hvEnd : v.isEnd with
            | true =>
              have hvNode : checkPhaseNodeAt cert vIdx v = .ok () := by
                simpa using checkPhaseNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
              have hep := checkPhaseNodeAt_end_props cert vIdx v hvNode hvEnd
              have hT2Zero : T2 = 0 := by
                simp only [evalRemMax, hep.2.2.2.2.2.1, hep.2.2.2.2.2.2.1] at hT2Max; omega
              rw [hT2Zero, tickClock_zero _ _ _ (tickPhase_lt _ _ _)] at hd2Pos
              omega
            | false =>
              have hvNode : checkPhaseNodeAt cert vIdx v = .ok () := by
                simpa using checkPhaseNodesLoop_get cert cert.nodes 0 vIdx v hnodes hvGet
              have hvNeEnd := checkPhaseNodeAt_nonEnd_ne cert vIdx v hvNode hvEnd hvNotStart
              unfold eventOccurs
              rw [hvSat.1, hvNeEnd, Bool.false_and]
          · have hsub : 0 < t - d1 ∧ t - d1 < tickClock cert.cfg.divInt cert.cfg.divFrac f1 T2 := by
              dsimp only [d1, f1] at ht1 htEq htLt ⊢; omega
            have hrun : runCycles cert.prog cert.cfg s env t =
                runCycles cert.prog cert.cfg s1 (fun k => env (d1 + k)) (t - d1) := by
              have h := runCycles_add cert.prog cert.cfg s env d1 (t - d1)
              have htSum : d1 + (t - d1) = t := by omega
              rw [htSum] at h; exact h
            have henvEq : env (d1 + (t - d1)) = env t := by congr 1; omega
            rw [hrun, ← henvEq]
            exact hNoEnd2 (t - d1) hsub.1 hsub.2

/-- General Soundness Theorem for the Multi-Protocol & Sub-Phase Certificate Checker
`checkPhaseCert`: for every image, configuration, environment contract `EnvContract`,
and certificate accepted by `checkPhaseCert`, whenever `startEv` occurs at clock `t`
(from any legal divider phase `f0 < 256` and valid 16-bit registers), `endEv` provably
occurs and its FIRST occurrence strictly after `t` is at `t + d` with
`claimedMinClk ≤ d ≤ claimedMaxClk`. Supports periodic deadlines (`startEv = endEv`),
sub-phase certification inside full images (`pulse_teach`), data-dependent branches
(`dshot600`, `ws2812`), and safe `autopull` / `inPins` endpoints (`ws2812`, `spi_master`). -/
theorem phase_cert_sound (cert : DeadlineCert)
    (hcert : checkPhaseCert cert = .ok ())
    (s0 : CoreState) (env : Nat → CycleEnv) (henv : EnvContract env)
    (t f0 : Nat)
    (hstart : eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env t) (env t) cert.startEv = true)
    (hdiv : (runCycles cert.prog cert.cfg s0 env t).divider = ⟨0, f0⟩) (hf0 : f0 < 256)
    (hregs : (runCycles cert.prog cert.cfg s0 env t).r0 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r1 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r2 < 65536 ∧
             (runCycles cert.prog cert.cfg s0 env t).r3 < 65536) :
    ∃ d : Nat,
      cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
      eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env (t + d)) (env (t + d)) cert.endEv = true ∧
      (∀ t', 0 < t' → t' < d →
        eventOccurs cert.prog cert.cfg (runCycles cert.prog cert.cfg s0 env (t + t')) (env (t + t')) cert.endEv = false) := by
  unfold checkPhaseCert at hcert
  rcases seqCert_ok hcert with ⟨hcfg, hcert⟩
  rcases seqCert_ok hcert with ⟨hnodes, hcert⟩
  cases hst : cert.nodes[cert.startNodeIdx]? with
  | none => rw [hst] at hcert; cases hcert
  | some uStart =>
    rw [hst] at hcert
    rcases guardCert_ok hcert with ⟨hstOk, hcert⟩
    rcases guardCert_ok hcert with ⟨htkOk, hcert⟩
    rcases guardCert_ok hcert with ⟨hclkOk, _⟩
    simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at hstOk htkOk hclkOk
    rcases hstOk with ⟨⟨_, huPc⟩, huUnc⟩
    let st := runCycles cert.prog cert.cfg s0 env t
    have hstNode : checkPhaseNodeAt cert cert.startNodeIdx uStart = .ok () := by
      simpa using checkPhaseNodesLoop_get cert cert.nodes 0 cert.startNodeIdx uStart hnodes hst
    have hstSlopes := checkPhaseNodeAt_unconstrained_slopes cert cert.startNodeIdx uStart hstNode huUnc
    have hstPc : st.pc = cert.startEv.pc := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true, beq_iff_eq] at hstart
      exact hstart.1
    have hstExec : (evalCycle cert.prog cert.cfg st (env t)).exec = true := by
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true] at hstart
      cases hk : cert.startEv.kind with
      | attempt => simpa [hk] using hstart.2
      | complete =>
        have hcm : (evalCycle cert.prog cert.cfg st (env t)).complete = true := by
          simpa [hk] using hstart.2
        rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
        unfold evalCycle at hcm ⊢
        simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT] at hcm ⊢
        exact ((Bool.and_eq_true _ _).mp hcm).1
    have hstCore : st.dcnt = 0 ∧ st.halted = false ∧ st.fault = false := by
      rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
      unfold evalCycle at hstExec
      simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT, henT,
        Bool.true_and, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hstExec
      exact ⟨hstExec.1.2, hstExec.1.1.1.2, hstExec.1.1.2⟩
    have hstComp : cert.startEv.kind = .complete →
        (evalInstr cert.cfg st (decodeWord (cert.prog.fetch st.pc))).complete = true := by
      intro hk
      unfold eventOccurs at hstart
      simp only [Bool.and_eq_true, hk] at hstart
      have hcm := hstart.2
      rcases henv t with ⟨hrstT, henT, hresT, _, _, _, _, _, _⟩
      unfold evalCycle at hcm hstExec
      simp only [hrstT, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hresT] at hcm hstExec
      have hcm2 := ((Bool.and_eq_true _ _).mp hcm).2
      dsimp only [st] at hstExec
      simp only [hstExec, ↓reduceIte] at hcm2
      exact hcm2
    have hregLt : readReg st uStart.loopReg < 65536 := by
      rcases uStart.loopReg with ⟨rv, hrv⟩
      match rv, hrv with
      | 0, _ => exact hregs.1
      | 1, _ => exact hregs.2.1
      | 2, _ => exact hregs.2.2.1
      | 3, _ => exact hregs.2.2.2
    have hsat : nodeSatisfies uStart st :=
      ⟨hstPc.trans huPc.symm, hstCore.1, hstCore.2.1, hstCore.2.2, hregLt,
        fun h => by rw [huUnc] at h; cases h⟩
    have hprog := phase_progress_from_node cert hcfg hnodes
      (evalRank uStart (readReg st uStart.loopReg)) cert.startNodeIdx uStart st f0
      (fun k => env (t + k)) hst hsat hdiv hf0 (fun k => henv (t + k)) hregs
      (fun _ hk => hstComp hk) (Nat.le_refl _)
    rcases hprog with ⟨T, hTMin, hTMax, hEnd, hNoEnd⟩
    have hTMin' : cert.claimedMinTicks ≤ T := by
      simp only [evalRemMin, hstSlopes.2.1, Nat.zero_mul, Nat.zero_add] at hTMin
      omega
    have hTMax' : T ≤ cert.claimedMaxTicks := by
      simp only [evalRemMax, hstSlopes.2.2, Nat.zero_mul, Nat.zero_add] at hTMax
      omega
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 T
    have hbd := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0 0 T (Nat.zero_le T)
    rw [tickClock_zero _ _ _ hf0, Nat.sub_zero, Nat.sub_zero] at hbd
    have hmonoMin : tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.claimedMinTicks ≤
        tickToClkMin cert.cfg.divInt cert.cfg.divFrac T := by
      unfold tickToClkMin
      have h1 : cert.claimedMinTicks * cert.cfg.divInt ≤ T * cert.cfg.divInt :=
        Nat.mul_le_mul_right _ hTMin'
      have h2 : cert.claimedMinTicks * cert.cfg.divFrac ≤ T * cert.cfg.divFrac :=
        Nat.mul_le_mul_right _ hTMin'
      have h3 : cert.claimedMinTicks * cert.cfg.divFrac / 256 ≤ T * cert.cfg.divFrac / 256 :=
        Nat.div_le_div_right h2
      omega
    have hmonoMax : tickToClkMax cert.cfg.divInt cert.cfg.divFrac T ≤
        tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.claimedMaxTicks := by
      unfold tickToClkMax
      have h1 : T * cert.cfg.divInt ≤ cert.claimedMaxTicks * cert.cfg.divInt :=
        Nat.mul_le_mul_right _ hTMax'
      have h2 : T * cert.cfg.divFrac + 255 ≤ cert.claimedMaxTicks * cert.cfg.divFrac + 255 := by
        have := Nat.mul_le_mul_right cert.cfg.divFrac hTMax'; omega
      have h3 : (T * cert.cfg.divFrac + 255) / 256 ≤ (cert.claimedMaxTicks * cert.cfg.divFrac + 255) / 256 :=
        Nat.div_le_div_right h2
      omega
    refine ⟨d, by omega, by omega, ?_, ?_⟩
    · rw [runCycles_add]; exact hEnd
    · intro t' ht1 ht2
      rw [runCycles_add]; exact hNoEnd t' ht1 ht2

end Wirelingo
