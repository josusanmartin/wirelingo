import Wirelingo.RtlTraceProofs
import Wirelingo.UartTx

/-!
# Direct Extracted-RTL 256-Byte `uart_tx.pasm` Waveform Theorems (`Wirelingo.RtlUartTx`)

Composes `Wirelingo.uart_tx_waveform_all_256_bytes` (and its cold-reset
non-vacuity reachability witnesses) directly with the Yosys-extracted silicon
RTL bisimulation `Wirelingo.RtlBridge.rtl_runCycles_bisim` to produce
standalone, zero-`hclean`-hypothesis theorems over `src/pe_core.sv` +
`src/pe_chip.sv` (`runRtlChipCycles`, `rtlObservedPad`):

1. **`rtl_uart_tx_waveform_all_256_bytes_any_depth`** (arbitrary
   `fifoDepth : Nat`) and **`rtl_uart_tx_waveform_all_256_bytes_silicon`**
   (shipping silicon `FIFO_LOG2 = 3`, `fifoDepth = 8`):
   for every core `coreIdx ∈ {0, 1, 2}`, every TX pin `txPin < 32`, every byte
   value `b ∈ 0x00..0xFF`, every legal integer/fractional divider
   (`1 ≤ divInt < 65536`, `divFrac < 256`), and every fractional phase
   `f0 < 256`, the machine-extracted silicon RTL emits the exact glitch-free
   10-window 8N1 waveform (`start = 0`, LSB-first `b0..b7`, `stop = 1`) on the
   physical output pad (`uio_out[7:0]` / `uo_out[6:0]`), with every 8-tick bit
   window inside `[L(8), U(8)]` and exact first `stop.enter` at
   `tickClock divInt divFrac f0 72 ∈ [L(72), U(72)]`.
2. **`rtl_uart_tx_start_reachable_direct`** &
   **`rtl_uart_tx_start_reachable_after_idle_stall`**: non-vacuity witnesses
   from cold reset (`osr_cnt = 32`, `pc = coreIdx * 256`) directly on
   `runRtlChipCycles`.
-/

namespace Wirelingo.RtlBridge

open Wirelingo
open Wirelingo.Rtl

private theorem uartTx_all_words_clean :
    (List.range 3).all (fun c =>
      (uartTxWords c ++ [0]).all (fun w =>
        isPhaseSupportedInstr (decodeWord w) && isMovSrcCleanWord w)) = true := by
  decide

private theorem uartTx_all_words_u32 :
    (List.range 3).all (fun c =>
      (uartTxWords c).all (fun w => decide (w < 2 ^ 32))) = true := by
  decide

private theorem uartTx_off_base_not_pull :
    (List.range 3).all (fun c =>
      ((uartTxWords c).drop 1 ++ [0]).all (fun w =>
        match decodeWord w with | .pull _ _ _ => false | _ => true)) = true := by
  decide

/-- Every fetched word of `uartTxProgram coreIdx` (including out-of-range
default `0`, which decodes to `jmp 0`) satisfies `ProgramCleanAt`. -/
theorem rtl_uart_tx_program_clean (coreIdx : Fin 3) (pc : Nat) :
    ProgramCleanAt (uartTxProgram coreIdx.val) pc := by
  have hcMem : coreIdx.val ∈ List.range 3 := List.mem_range.mpr coreIdx.isLt
  have hlist := List.all_eq_true.mp uartTx_all_words_clean coreIdx.val hcMem
  have hmem : (uartTxProgram coreIdx.val).fetch pc ∈ uartTxWords coreIdx.val ++ [0] := by
    unfold ProgramImage.fetch
    dsimp only [uartTxProgram]
    split
    · cases hget : (uartTxWords coreIdx.val)[pc % 256]? with
      | none => simp
      | some w =>
        simp only [Option.getD_some, List.mem_append]
        exact Or.inl (List.mem_of_getElem? hget)
    · simp
  have hboth := List.all_eq_true.mp hlist _ hmem
  exact Bool.and_eq_true _ _ |>.mp hboth

private theorem uniformOwnerWord_lt (c : Nat) : uniformOwnerWord c < 2 ^ 32 := by
  have h : ∀ k : Fin 4, uniformOwnerWord k.val < 2 ^ 32 := by decide
  have hm : uniformOwnerWord c = uniformOwnerWord (c % 4) := by
    unfold uniformOwnerWord; simp
  rw [hm]
  exact h ⟨c % 4, Nat.mod_lt c (by decide)⟩

/-- `uartTxProgram` + `{ uartTxConfig with fifoDepth := depth }` satisfies
`ValidRtlCfg` for every core `coreIdx ∈ {0, 1, 2}` and every `depth : Nat`. -/
theorem rtl_uart_tx_valid_cfg (coreIdx : Fin 3) (txPin divInt divFrac depth : Nat)
    (hp : txPin < 32) (hdi2 : divInt < 65536) (hdf : divFrac < 256) :
    ValidRtlCfg (uartTxProgram coreIdx.val)
      { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := depth } := by
  refine {
    coreLt3 := coreIdx.isLt
    entryLt := by dsimp [uartTxProgram]; omega
    wrapBotLt := by dsimp [uartTxProgram]; omega
    wrapTopLt := by dsimp [uartTxProgram]; omega
    words32 := ?_
    divIntLt := hdi2
    divFracLt := hdf
    outBaseLt := hp
    outCountLe := by dsimp [uartTxConfig]; omega
    sideBaseLt := hp
    sideCountLe := by dsimp [uartTxConfig]; omega
    sidePindirFalse := rfl
    txPinLt := hp
    ownerLoLt := uniformOwnerWord_lt coreIdx.val
    ownerHiLt := uniformOwnerWord_lt coreIdx.val
  }
  intro w hw
  have hcMem : coreIdx.val ∈ List.range 3 := List.mem_range.mpr coreIdx.isLt
  have hlist := List.all_eq_true.mp uartTx_all_words_u32 coreIdx.val hcMem
  exact of_decide_eq_true (List.all_eq_true.mp hlist w hw)

/-- Quiet RTL cycle environment (no host pin write, no sibling writes, line/OD off)
with optional host TX FIFO push schedule `pushAt`. -/
def rtlQuietEnv (pushAt : Nat → Option (BitVec 32)) (t : Nat) : RtlCycleEnv :=
  {
    rstN := true
    enable := true
    restart := false
    hostPush := pushAt t
    hostPoutWrite := false
    hostPoutVal := 0#32
    lineMask := 0#32
    lineVal := 0#32
    linePadMaskD := 0#8
    linePadValD := 0#8
    odMask := 0#8
    otherOutEn := fun _ => 0#32
    otherOutVal := fun _ => 0#32
    pinsIn := 0#32
    flags := 0#8
    isr := 0#32
    isrCnt := 0#6
    z := 0#1
    c := 0#1
    t := 0#1
    inWait := 0#1
    wprev := 0#1
    wevent := 0#1
    lr := 0#10
    tcnt := 0#16
    crc := 0#32
    crcPend := 0#1
    crcFbq := 0#1
    crcWQ := 0#5
    crcPmQ := 0#32
    resN := 0#2
    resV := 0#2
    lineRoom := 1#1
    lineOk := 0#1
    lineK := 0#6
    lineT := 0#1
    lineRxVal := 0#32
  }

/-- Cold-reset `RtlTraceState` (`osrCnt = 32`, `pc = coreIdx * 256`) synchronized
with `prog.fetch (coreIdx * 256)`. -/
def rtlResetState (prog : ProgramImage) (coreIdx : Fin 3) (initFifo : List (BitVec 32)) :
    RtlTraceState :=
  {
    pc := BitVec.ofNat 10 (coreIdx.val * 256)
    r0 := 0#16, r1 := 0#16, r2 := 0#16, r3 := 0#16
    osr := 0#32, osrCnt := 32#6
    txFifo := initFifo
    cnt := 0#16, facc := 0#8, dcnt := 0#8
    halted := 0#1, fault := 0#1, stalled := 0#1, tblPend := 0#1
    pinOut := 0#32, pinOe := 0#8, padOut := 0#8, padOe := 0#8
    fetchedInstr := BitVec.ofNat 32 (prog.fetch (coreIdx.val * 256))
  }

private theorem rtlQuietEnv_contract (cfg : CoreConfig) (pushAt : Nat → Option (BitVec 32)) :
    RtlEnvContract cfg (rtlQuietEnv pushAt) := by
  intro t
  refine ⟨rfl, rfl, rfl, rfl, ?_, fun _ => ?_, fun _ => ?_, fun _ => ?_⟩
  · simp [rtlQuietEnv]
  · simp [rtlQuietEnv]
  · simp [rtlQuietEnv]
  · simp [rtlQuietEnv]

private theorem absEnv_rtlQuietEnv (cfg : CoreConfig) (pushAt : Nat → Option (BitVec 32)) (t : Nat) :
    absEnv cfg (rtlQuietEnv pushAt t) = quietEnv (fun k => (pushAt k).map BitVec.toNat) t := by
  unfold absEnv rtlQuietEnv quietEnv
  dsimp only
  have hlm : (((0#32 >>> BitVec.ofNat 5 cfg.txPin) &&& 1#32) == 1#32) = false := by simp
  have hom : (if cfg.txPin < 8 then (((0#8 >>> BitVec.ofNat 3 cfg.txPin) &&& 1#8) == 1#8) else false) = false := by
    split <;> simp
  rw [hlm, hom]
  congr 1
  funext j
  split <;> rfl

private theorem rtlResetState_inv (prog : ProgramImage) (coreIdx : Fin 3)
    (initFifo : List (BitVec 32)) :
    RtlStateInv prog (rtlResetState prog coreIdx initFifo) := by
  have hlt : coreIdx.val * 256 < 1024 := by omega
  refine ⟨by simp [rtlResetState], rfl, ?_⟩
  simp [rtlResetState, Nat.mod_eq_of_lt hlt]

private theorem absState_rtlResetState (prog : ProgramImage) (coreIdx : Fin 3)
    (initFifo : List (BitVec 32)) :
    absState (rtlResetState prog coreIdx initFifo) =
      { resetCoreState coreIdx.val with txFifo := initFifo.map BitVec.toNat } := by
  have hlt : coreIdx.val * 256 < 1024 := by omega
  simp [absState, rtlResetState, resetCoreState, Nat.mod_eq_of_lt hlt]

private theorem bv1_eq_zero_of_beq_one_false (x : BitVec 1) (h : (x == 1#1) = false) :
    x = 0#1 := by
  rcases x with ⟨⟨xv, hxv⟩⟩
  match xv, hxv with
  | 0, _ => rfl
  | 1, _ => simp at h

private theorem uartTx_no_pull_off_base (coreIdx : Fin 3) (pc : Nat)
    (hne : pc ≠ coreIdx.val * 256) :
    (match decodeWord ((uartTxProgram coreIdx.val).fetch pc) with
     | .pull _ _ _ => false
     | _ => true) = true := by
  have hcMem : coreIdx.val ∈ List.range 3 := List.mem_range.mpr coreIdx.isLt
  have hlist := List.all_eq_true.mp uartTx_off_base_not_pull coreIdx.val hcMem
  have hmem : (uartTxProgram coreIdx.val).fetch pc ∈ (uartTxWords coreIdx.val).drop 1 ++ [0] := by
    unfold ProgramImage.fetch
    dsimp only [uartTxProgram]
    split
    · rename_i hbank
      have hdiv : pc / 256 = coreIdx.val := beq_iff_eq.mp hbank
      have hpos : pc % 256 ≥ 1 := by omega
      cases hget : (uartTxWords coreIdx.val)[pc % 256]? with
      | none => simp
      | some w =>
        simp only [Option.getD_some, List.mem_append]
        left
        have hdrop : ((uartTxWords coreIdx.val).drop 1)[pc % 256 - 1]? = some w := by
          rw [List.getElem?_drop]
          have hsum : 1 + (pc % 256 - 1) = pc % 256 := by omega
          rw [hsum]; exact hget
        exact List.mem_of_getElem? hdrop
    · simp
  exact List.all_eq_true.mp hlist _ hmem

/-- `evalInstr` ignores `cfg.fifoDepth` and `s.txFifo` whenever `autopull = false`
and either the instruction is not `pull` or `txFifo.head?` matches. -/
private theorem evalInstr_indep_fifo (cfg : CoreConfig) (depth : Nat)
    (hap : cfg.autopull = false) (s1 : CoreState) (q2 : List Nat) (ins : DecodedInstr)
    (hpull : (match ins with | .pull _ _ _ => false | _ => true) = true ∨
             s1.txFifo.head? = q2.head?) :
    evalInstr { cfg with fifoDepth := depth } { s1 with txFifo := q2 } ins =
      evalInstr cfg s1 ins := by
  cases ins with
  | pull ife blk sd =>
    rcases hpull with hfalse | hhd
    · simp at hfalse
    · unfold evalInstr
      cases h1 : s1.txFifo <;> cases h2 : q2 <;> simp_all [pullThreshold]
  | outPins cnt sd =>
    unfold evalInstr
    simp only [hap, Bool.false_and, Bool.false_eq_true, ↓reduceIte, outPinWrites]
  | outReg rd cnt sd =>
    unfold evalInstr
    simp only [hap, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
  | outNull cnt sd =>
    unfold evalInstr
    simp only [hap, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
  | jmp _ _ _ | inPins _ _ | movReg _ _ _ _ | movOsr _ _ _
  | ldi _ _ _ | alu _ _ _ _ _ | pin _ _ _ | nop _ | tableRead _ | halt _ | wait _
  | unsupported _ _ _ => rfl

/-- One-step equality of all non-`txFifo` fields between `cfg` and
`{ cfg with fifoDepth := depth }`. -/
private theorem evalCycle_indep_fifoDepth (prog : ProgramImage) (cfg : CoreConfig)
    (depth : Nat) (hap : cfg.autopull = false)
    (s1 : CoreState) (q2 : List Nat) (e : CycleEnv)
    (hpull : (evalCycle prog cfg s1 e).exec = false ∨
             (match decodeWord (prog.fetch s1.pc) with | .pull _ _ _ => false | _ => true) = true ∨
             s1.txFifo.head? = q2.head?) :
    let cfgD := { cfg with fifoDepth := depth }
    let s2 := { s1 with txFifo := q2 }
    (evalCycle prog cfgD s2 e).nextState =
      { (evalCycle prog cfg s1 e).nextState with
        txFifo := (evalCycle prog cfgD s2 e).nextState.txFifo } := by
  intro cfgD s2
  unfold evalCycle
  split
  · rfl
  · split
    · rfl
    · rename_i hr hres
      dsimp only [s2, cfgD]
      have hsc : coreSideConfig { cfg with fifoDepth := depth } = coreSideConfig cfg := rfl
      by_cases hex : (e.enable && s1.divider.cnt == 0 && !s1.halted && !s1.fault &&
          s1.dcnt == 0 && s1.pc / 256 == prog.coreIdx) = true
      · have hp : (match decodeWord (prog.fetch s1.pc) with | .pull _ _ _ => false | _ => true) = true ∨
            s1.txFifo.head? = q2.head? := by
          rcases hpull with hnex | hnp | hhd
          · unfold evalCycle at hnex
            rw [if_neg hr, if_neg hres] at hnex
            simp only [hex] at hnex
            cases hnex
          · exact Or.inl hnp
          · exact Or.inr hhd
        have hei := evalInstr_indep_fifo cfg depth hap s1 q2 (decodeWord (prog.fetch s1.pc)) hp
        have hid : instrDelay { cfg with fifoDepth := depth } (decodeWord (prog.fetch s1.pc)) =
            instrDelay cfg (decodeWord (prog.fetch s1.pc)) := rfl
        have hwr0 : ∀ rd v, (writeReg { s1 with txFifo := q2 } rd v).r0 = (writeReg s1 rd v).r0 := fun ⟨r, hr⟩ v => by
          unfold writeReg; match r, hr with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
        have hwr1 : ∀ rd v, (writeReg { s1 with txFifo := q2 } rd v).r1 = (writeReg s1 rd v).r1 := fun ⟨r, hr⟩ v => by
          unfold writeReg; match r, hr with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
        have hwr2 : ∀ rd v, (writeReg { s1 with txFifo := q2 } rd v).r2 = (writeReg s1 rd v).r2 := fun ⟨r, hr⟩ v => by
          unfold writeReg; match r, hr with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
        have hwr3 : ∀ rd v, (writeReg { s1 with txFifo := q2 } rd v).r3 = (writeReg s1 rd v).r3 := fun ⟨r, hr⟩ v => by
          unfold writeReg; match r, hr with | 0, _ | 1, _ | 2, _ | 3, _ => rfl
        simp only [hei, hsc, hid, hex, ↓reduceIte]
        cases (evalInstr cfg s1 (decodeWord (prog.fetch s1.pc))).regWrite with
        | none => rfl
        | some p => rcases p with ⟨rd, v⟩; simp only [hwr0, hwr1, hwr2, hwr3]
      · have hxf : (e.enable && s1.divider.cnt == 0 && !s1.halted && !s1.fault &&
            s1.dcnt == 0 && s1.pc / 256 == prog.coreIdx) = false :=
          Bool.eq_false_iff.mpr hex
        simp only [hsc, hxf, Bool.false_eq_true, ↓reduceIte, Bool.false_and]

private theorem runCycles_eq_mod_fifo (prog : ProgramImage) (cfg : CoreConfig)
    (depth : Nat) (hap : cfg.autopull = false)
    (s : CoreState) (e : Nat → CycleEnv) (n : Nat)
    (hstep : ∀ k < n,
      (evalCycle prog cfg (runCycles prog cfg s e k) (e k)).exec = false ∨
      (match decodeWord (prog.fetch (runCycles prog cfg s e k).pc) with
       | .pull _ _ _ => false | _ => true) = true ∨
      k = 0) :
    let cfgD := { cfg with fifoDepth := depth }
    runCycles prog cfgD s e n =
      { runCycles prog cfg s e n with txFifo := (runCycles prog cfgD s e n).txFifo } := by
  intro cfgD
  induction n with
  | zero => rfl
  | succ k ih =>
    have ihk := ih (fun j hj => hstep j (Nat.lt_succ_of_lt hj))
    have hk := hstep k (Nat.lt_succ_self k)
    have hp : (evalCycle prog cfg (runCycles prog cfg s e k) (e k)).exec = false ∨
        (match decodeWord (prog.fetch (runCycles prog cfg s e k).pc) with
         | .pull _ _ _ => false | _ => true) = true ∨
        (runCycles prog cfg s e k).txFifo.head? = (runCycles prog cfgD s e k).txFifo.head? := by
      rcases hk with h1 | h2 | rfl
      · exact Or.inl h1
      · exact Or.inr (Or.inl h2)
      · exact Or.inr (Or.inr rfl)
    have h1 := evalCycle_indep_fifoDepth prog cfg depth hap
      (runCycles prog cfg s e k) (runCycles prog cfgD s e k).txFifo (e k) hp
    have hstepEq : stepCycle prog cfgD (runCycles prog cfgD s e k) (e k) =
        stepCycle prog cfgD
          { runCycles prog cfg s e k with txFifo := (runCycles prog cfgD s e k).txFifo } (e k) :=
      congrArg (fun st => stepCycle prog cfgD st (e k)) ihk
    change stepCycle prog cfgD (runCycles prog cfgD s e k) (e k) =
      { stepCycle prog cfg (runCycles prog cfg s e k) (e k) with
        txFifo := (stepCycle prog cfgD (runCycles prog cfgD s e k) (e k)).txFifo }
    rw [hstepEq]
    exact h1

/-- While `divider.cnt = m > 0`, `evalCycle` sets `exec = false` for the next `m` clocks. -/
private theorem countdown_no_exec (prog : ProgramImage) (cfg : CoreConfig) :
    ∀ (m : Nat) (s : CoreState) (e : Nat → CycleEnv),
      EnvContract e → s.divider.cnt = m → m < 65536 →
      ∀ k < m, (evalCycle prog cfg (runCycles prog cfg s e k) (e k)).exec = false := by
  intro m
  induction m with
  | zero => intro _ _ _ _ _ k hk; omega
  | succ m ih =>
    intro s e he hcnt hm k hk
    rcases he 0 with ⟨hr0, hen0, hres0, _, _, _, _, _, _⟩
    cases k with
    | zero =>
      unfold runCycles evalCycle
      simp [hr0, hres0, hcnt]
    | succ k =>
      have hpos := positive_countdown cfg.divInt cfg.divFrac s.divider (by omega) (by omega)
      have hd1 : (stepCycle prog cfg s (e 0)).divider.cnt = m := by
        change (evalCycle prog cfg s (e 0)).nextState.divider.cnt = m
        unfold evalCycle
        simp [hr0, hres0, hen0, hpos, hcnt]
      have hsh : runCycles prog cfg s e (k + 1) =
          runCycles prog cfg (stepCycle prog cfg s (e 0)) (fun j => e (j + 1)) k := by
        have h := runCycles_add prog cfg s e 1 k
        rw [Nat.add_comm 1 k] at h
        simpa [runCycles, Nat.add_comm] using h
      rw [hsh]
      exact ih _ (fun j => e (j + 1)) (fun j => he (j + 1)) hd1 (by omega) k (by omega)

/-- Stop-bit window (8 ticks at `pc = base`, `pull block side 1 [7]`) holds
`observedTxPin = true` for ANY `fifoDepth` and ANY host FIFO refill schedule,
proven by lifting `uart_tx_stalled_pull_drives_high` and
`uart_tx_completed_pull_reaches_start` via `runCycles_eq_mod_fifo`. -/
private theorem uart_tx_stop_window_any_depth (coreIdx : Fin 3) (txPin divInt divFrac depth : Nat)
    (hp : txPin < 32) (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (s : CoreState) (f0 : Nat) (env : Nat → CycleEnv) (henv : EnvContract env)
    (hpc : s.pc = coreIdx.val * 256) (hdc : s.dcnt = 0)
    (hnh : s.halted = false) (hnf : s.fault = false)
    (hdiv : s.divider = ⟨0, f0⟩) (hf0 : f0 < 256) :
    let prog := uartTxProgram coreIdx.val
    let cfgD := { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := depth }
    ∀ t, 0 < t → t ≤ tickClock divInt divFrac f0 8 →
      observedTxPin cfgD (runCycles prog cfgD s env t) (env t) = true := by
  intro prog cfgD
  let cfg4 := uartTxConfig coreIdx.val txPin divInt divFrac
  suffices hgen : ∀ (m : Nat) (st : CoreState) (fm : Nat) (e : Nat → CycleEnv),
      m ≤ 8 → EnvContract e →
      st.pc = coreIdx.val * 256 → st.dcnt = 0 →
      st.halted = false → st.fault = false →
      st.divider = ⟨0, fm⟩ → fm < 256 →
      ∀ t, 0 < t → t ≤ tickClock divInt divFrac fm m →
        observedTxPin cfgD (runCycles prog cfgD st e t) (e t) = true by
    exact hgen 8 s f0 env (Nat.le_refl 8) henv hpc hdc hnh hnf hdiv hf0
  intro m
  induction m with
  | zero =>
    intro st fm e _ _ _ _ _ _ _ hfm t ht1 ht2
    rw [tickClock_zero _ _ _ hfm] at ht2; omega
  | succ m ih =>
    intro st fm e hm he hpc' hdc' hnh' hnf' hdiv' hfm t ht1 ht2
    cases hfq : st.txFifo with
    | nil =>
      let clk1 := tickClock divInt divFrac fm 1
      have hst := uart_tx_stalled_pull_drives_high coreIdx.val txPin divInt divFrac
        (by omega) hp hdi1 hdi2 hdf st fm e he hpc' hdc' hnh' hnf' hdiv' hfm hfq
      rcases hst with ⟨_, _, hBet, hpc1, hdc1, hh1, hf1, _, hdiv1⟩
      have hcarry : (fm + divFrac) / 256 ≤ 1 := fractional_carry_bound fm divFrac hfm hdf
      have hrel := fractional_reload divInt divFrac st.divider (by rw [hdiv'])
      have hcnt1 : (stepCycle prog cfg4 st (e 0)).divider.cnt = divInt - 1 + (fm + divFrac) / 256 := by
        rcases he 0 with ⟨hr0, hen0, hres0, _, _, _, _, _, _⟩
        change (evalCycle prog cfg4 st (e 0)).nextState.divider.cnt = _
        unfold evalCycle
        simp only [hr0, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hres0, hen0]
        change (dividerStep divInt divFrac st.divider).cnt = _
        rw [hrel]; simp [hdiv']; omega
      have hclk1 : clk1 = 1 + (divInt - 1 + (fm + divFrac) / 256) := by
        unfold clk1 tickClock; omega
      have hmod1 : ∀ n ≤ clk1,
          runCycles prog cfgD st e n =
            { runCycles prog cfg4 st e n with txFifo := (runCycles prog cfgD st e n).txFifo } := by
        intro n hn
        apply runCycles_eq_mod_fifo prog cfg4 depth rfl st e n
        intro k hk
        cases k with
        | zero => exact Or.inr (Or.inr rfl)
        | succ j =>
          left
          have hsh : runCycles prog cfg4 st e (j + 1) =
              runCycles prog cfg4 (stepCycle prog cfg4 st (e 0)) (fun i => e (i + 1)) j := by
            have h := runCycles_add prog cfg4 st e 1 j
            rw [Nat.add_comm 1 j] at h
            simpa [runCycles, Nat.add_comm] using h
          rw [hsh]
          exact countdown_no_exec prog cfg4 (divInt - 1 + (fm + divFrac) / 256)
            _ (fun i => e (i + 1)) (fun i => he (i + 1)) hcnt1 (by omega) j (by omega)
      by_cases hle : t ≤ clk1
      · have hob : observedTxPin cfgD (runCycles prog cfgD st e t) (e t) =
            observedTxPin cfg4 (runCycles prog cfg4 st e t) (e t) := by
          rw [hmod1 t hle]; rfl
        rw [hob]; exact hBet t ht1 hle
      · have hsplit : tickClock divInt divFrac fm (m + 1) =
            clk1 + tickClock divInt divFrac (tickPhase divFrac fm 1) m := by
          have : m + 1 = 1 + m := by omega
          rw [this, tickClock_add]
        have hshift : runCycles prog cfgD st e t =
            runCycles prog cfgD (runCycles prog cfgD st e clk1) (fun j => e (clk1 + j)) (t - clk1) := by
          have h := runCycles_add prog cfgD st e clk1 (t - clk1)
          have hsum : clk1 + (t - clk1) = t := by omega
          rw [hsum] at h; exact h
        have heEq : e (clk1 + (t - clk1)) = e t := by congr 1; omega
        have hmC := hmod1 clk1 (Nat.le_refl _)
        rw [hshift, ← heEq]
        exact ih _ (tickPhase divFrac fm 1) (fun j => e (clk1 + j)) (by omega)
          (fun j => he (clk1 + j)) (by rw [hmC]; exact hpc1) (by rw [hmC]; exact hdc1)
          (by rw [hmC]; exact hh1) (by rw [hmC]; exact hf1) (by rw [hmC]; exact hdiv1)
          (tickPhase_lt divFrac fm 1) (t - clk1) (by omega) (by rw [hsplit] at ht2; omega)
    | cons hd tl =>
      let clk8 := tickClock divInt divFrac fm 8
      have hcmp := uart_tx_completed_pull_reaches_start coreIdx.val txPin divInt divFrac
        (by omega) hp hdi1 hdi2 hdf st hd tl fm e he hpc' hdc' hnh' hnf' hdiv' hfm hfq
      have hown : ownerAt cfg4.ownerLo cfg4.ownerHi cfg4.txPin = coreIdx.val :=
        ownerAt_uniformOwnerWord coreIdx.val txPin (by omega) hp
      have hbank : st.pc / 256 = prog.coreIdx := by rw [hpc']; simp [prog, uartTxProgram]
      have hdec0 : decodeWord (prog.fetch st.pc) = .pull false true 199 := by
        rw [hpc']; simpa [prog] using (uart_tx_decode_words coreIdx.val (by omega)).1
      have hdel : instrDelay cfg4 (decodeWord (prog.fetch st.pc)) = 7 := by
        rw [hdec0]
        simp [instrDelay, instrSd, coreSideConfig, cfg4, uartTxConfig, sideDelay, sideDelayBits, sideCount]
      have hrun := complete_instr_plus_delay prog cfg4 st e he ⟨hdi1, hdi2⟩ hdf
        hp hown (by omega) fm hdiv' hfm hdc' hnh' hnf' hbank
        (by simp [hdec0, evalInstr, hfq]) (by simp [hdec0, evalInstr, hfq])
      rcases hrun with ⟨_, _, hNoEx, _, _, _, _, _, _, _, _, _, _, _, _, _⟩
      rw [hdel] at hNoEx
      have hle8 : t ≤ clk8 :=
        Nat.le_trans ht2 (tickClock_mono divInt divFrac fm (m + 1) 8 hm)
      have hmodT : runCycles prog cfgD st e t =
          { runCycles prog cfg4 st e t with txFifo := (runCycles prog cfgD st e t).txFifo } := by
        apply runCycles_eq_mod_fifo prog cfg4 depth rfl st e t
        intro k hk
        cases k with
        | zero => exact Or.inr (Or.inr rfl)
        | succ j =>
          have hlt8 : j + 1 < tickClock divInt divFrac fm (7 + 1) := by
            show j + 1 < clk8; omega
          exact Or.inl (hNoEx (j + 1) (Nat.succ_pos j) hlt8).1
      have hob : observedTxPin cfgD (runCycles prog cfgD st e t) (e t) =
          observedTxPin cfg4 (runCycles prog cfg4 st e t) (e t) := by
        rw [hmodT]; rfl
      rw [hob]; exact hcmp.1 t ht1 hle8

/-- **Standalone Extracted-RTL 256-Byte 8N1 UART TX Waveform Theorem (Arbitrary
`fifoDepth`, including shipping silicon `fifoDepth = 8`)**:
Composes `UartTx.uart_tx_waveform_all_256_bytes` with `rtl_runCycles_bisim` and
`rtlObservedPad_eq_observedTxPin` directly on `src/pe_core.sv` + `src/pe_chip.sv`
(`runRtlChipCycles`, zero `hclean` hypothesis). -/
theorem rtl_uart_tx_waveform_all_256_bytes_any_depth
    (coreIdx : Fin 3) (txPin divInt divFrac depth b f0 : Nat)
    (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : b < 256) (hf0 : f0 < 256)
    (s0 : RtlTraceState) (hinv0 : RtlStateInv (uartTxProgram coreIdx.val) s0)
    (env : Nat → RtlCycleEnv)
    (henv : RtlEnvContract
      { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := depth } env)
    (hpc : s0.pc.toNat = coreIdx.val * 256 + 1) (hdc : s0.dcnt = 0#8)
    (hnh : s0.halted = 0#1) (hnf : s0.fault = 0#1)
    (hcnt : s0.cnt = 0#16) (hfacc : s0.facc.toNat = f0)
    (hosr : s0.osr.toNat % 256 = b) :
    let prog := uartTxProgram coreIdx.val
    let cfg := { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := depth }
    -- (1) Exact physical pad level (`uio_out[7:0]` / `uo_out[6:0]`) on every clock of all 10 8-tick windows
    (∀ (w : Fin 10) (t : Nat),
      tickClock divInt divFrac f0 (8 * w.val) < t →
      t ≤ tickClock divInt divFrac f0 (8 * (w.val + 1)) →
      rtlObservedPad coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env t) (env t) =
        uartFrameBit b w) ∧
    -- (2) Exact finite clock width [L(8), U(8)] for every bit window
    (∀ w : Fin 10,
      tickToClkMin divInt divFrac 8 ≤
        tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ∧
      tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ≤
        tickToClkMax divInt divFrac 8) ∧
    -- (3) Exact first occurrence of stop.enter within [L(72), U(72)] on extracted silicon RTL
    let dStop := tickClock divInt divFrac f0 72
    tickToClkMin divInt divFrac 72 ≤ dStop ∧ dStop ≤ tickToClkMax divInt divFrac 72 ∧
    rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env dStop) (env dStop)
      (uartTxStopEnterEv coreIdx.val) = true ∧
    (∀ t, t < dStop →
      rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env t) (env t)
        (uartTxStopEnterEv coreIdx.val) = false) ∧
    let sStop := runRtlChipCycles coreIdx prog cfg s0 env dStop
    sStop.pc.toNat = coreIdx.val * 256 ∧ sStop.dcnt = 0#8 ∧
    sStop.halted = 0#1 ∧ sStop.fault = 0#1 ∧
    sStop.cnt = 0#16 ∧ sStop.facc.toNat = tickPhase divFrac f0 72 := by
  intro prog cfg
  let cfg4 := uartTxConfig coreIdx.val txPin divInt divFrac
  let aenv := fun t => absEnv cfg (env t)
  have haenv_con : EnvContract aenv := fun t => absEnv_satisfies_contract cfg (env t) (henv t)
  have hcfg : ValidRtlCfg prog cfg := rtl_uart_tx_valid_cfg coreIdx txPin divInt divFrac depth hp hdi2 hdf
  have hbisim : ∀ n,
      absState (runRtlChipCycles coreIdx prog cfg s0 env n) =
        runCycles prog cfg (absState s0) aenv n ∧
      RtlStateInv prog (runRtlChipCycles coreIdx prog cfg s0 env n) := fun n =>
    rtl_runCycles_bisim coreIdx prog cfg s0 env rfl hcfg hinv0 henv n
      (fun _ _ _ => rtl_uart_tx_program_clean coreIdx _)
  have hwf := uart_tx_waveform_all_256_bytes coreIdx.val txPin divInt divFrac b f0
    (by omega) hp hdi1 hdi2 hdf hb hf0 (absState s0) aenv haenv_con
    hpc (by simp [absState, hdc]) (by simp [absState, hnh]) (by simp [absState, hnf])
    (by simp [absState, hcnt, hfacc]) hosr
  rcases hwf with ⟨hpad4, hwin, hmin72, hmax72, _, hnostop4, hspc4, hsdc4, hsh4, hsf4, hsdiv4⟩
  let dStop := tickClock divInt divFrac f0 72
  have hmod : ∀ n ≤ dStop,
      runCycles prog cfg (absState s0) aenv n =
        { runCycles prog cfg4 (absState s0) aenv n with
          txFifo := (runCycles prog cfg (absState s0) aenv n).txFifo } := by
    intro n hn
    apply runCycles_eq_mod_fifo prog cfg4 depth rfl (absState s0) aenv n
    intro k hk
    have hns := hnostop4 k (by omega)
    unfold eventOccurs uartTxStopEnterEv at hns
    simp only [Bool.and_eq_false_iff, beq_eq_false_iff_ne] at hns
    rcases hns with hpcne | hexF
    · exact Or.inr (Or.inl (uartTx_no_pull_off_base coreIdx _ hpcne))
    · exact Or.inl hexF
  have hmodD := hmod dStop (Nat.le_refl _)
  have hsD_pc : (runCycles prog cfg (absState s0) aenv dStop).pc = coreIdx.val * 256 := by
    rw [hmodD]; exact hspc4
  have hsD_dc : (runCycles prog cfg (absState s0) aenv dStop).dcnt = 0 := by
    rw [hmodD]; exact hsdc4
  have hsD_h : (runCycles prog cfg (absState s0) aenv dStop).halted = false := by
    rw [hmodD]; exact hsh4
  have hsD_f : (runCycles prog cfg (absState s0) aenv dStop).fault = false := by
    rw [hmodD]; exact hsf4
  have hsD_div : (runCycles prog cfg (absState s0) aenv dStop).divider = ⟨0, tickPhase divFrac f0 72⟩ := by
    rw [hmodD]; exact hsdiv4
  refine ⟨?_, hwin, hmin72, hmax72, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro w t ht1 ht2
    rw [rtlObservedPad_eq_observedTxPin coreIdx prog cfg _ (env t) hp
        (runRtlChipCycles_pos_padBitSynced coreIdx prog cfg s0 env hp henv t (by omega))
        (henv t), (hbisim t).1]
    by_cases hw9 : w.val < 9
    · have htLe : t ≤ dStop :=
        Nat.le_trans ht2 (tickClock_mono divInt divFrac f0 (8 * (w.val + 1)) 72 (by omega))
      have hob : observedTxPin cfg (runCycles prog cfg (absState s0) aenv t) (aenv t) =
          observedTxPin cfg4 (runCycles prog cfg4 (absState s0) aenv t) (aenv t) := by
        rw [hmod t htLe]; rfl
      rw [hob]; exact hpad4 w t ht1 ht2
    · have hwEq : w.val = 9 := by omega
      have hlo : tickClock divInt divFrac f0 (8 * w.val) = dStop := by rw [hwEq]
      have hhi : tickClock divInt divFrac f0 (8 * (w.val + 1)) =
          dStop + tickClock divInt divFrac (tickPhase divFrac f0 72) 8 := by
        rw [hwEq]; show tickClock divInt divFrac f0 (72 + 8) = _; rw [tickClock_add]
      rw [hlo] at ht1; rw [hhi] at ht2
      have hshift : runCycles prog cfg (absState s0) aenv t =
          runCycles prog cfg (runCycles prog cfg (absState s0) aenv dStop)
            (fun j => aenv (dStop + j)) (t - dStop) := by
        have h := runCycles_add prog cfg (absState s0) aenv dStop (t - dStop)
        have hsum : dStop + (t - dStop) = t := by omega
        rw [hsum] at h; exact h
      have heEq : absEnv cfg (env (dStop + (t - dStop))) = absEnv cfg (env t) := by
        congr 2; omega
      rw [hshift, ← heEq]
      have hfb : uartFrameBit b w = true := by unfold uartFrameBit; rw [hwEq]
      rw [hfb]
      exact uart_tx_stop_window_any_depth coreIdx txPin divInt divFrac depth hp hdi1 hdi2 hdf
        _ (tickPhase divFrac f0 72) (fun j => aenv (dStop + j)) (fun j => haenv_con (dStop + j))
        hsD_pc hsD_dc hsD_h hsD_f hsD_div (tickPhase_lt divFrac f0 72) (t - dStop) (by omega) (by omega)
  · have hbD := hbisim dStop
    unfold rtlEventOccurs uartTxStopEnterEv
    dsimp only
    have hex := rtl_exec_eq_evalCycle_exec coreIdx prog cfg _ (env dStop) rfl hcfg hbD.2 (henv dStop)
    rw [hex, hbD.1]
    have hpcR : (runRtlChipCycles coreIdx prog cfg s0 env dStop).pc.toNat = coreIdx.val * 256 :=
      (congrArg CoreState.pc hbD.1).trans hsD_pc
    have hbank : coreIdx.val * 256 / 256 = prog.coreIdx := by simp [prog, uartTxProgram]
    have hstD := henv dStop
    change ((runRtlChipCycles coreIdx prog cfg s0 env dStop).pc.toNat == coreIdx.val * 256 &&
      (evalCycle prog cfg (runCycles prog cfg (absState s0) aenv dStop) (aenv dStop)).exec) = true
    rw [hpcR]
    unfold evalCycle
    rw [hsD_pc, hsD_dc, hsD_h, hsD_f, hsD_div, hbank]
    simp [aenv, absEnv, hstD.rstN, hstD.enable, hstD.restart]
  · intro t ht
    have hbt := hbisim t
    have hnt := hnostop4 t ht
    have hm := hmod t (by omega)
    unfold rtlEventOccurs uartTxStopEnterEv
    dsimp only
    have hex := rtl_exec_eq_evalCycle_exec coreIdx prog cfg _ (env t) rfl hcfg hbt.2 (henv t)
    rw [hex, hbt.1]
    have hpcR : (runRtlChipCycles coreIdx prog cfg s0 env t).pc.toNat =
        (runCycles prog cfg4 (absState s0) aenv t).pc := by
      have h1 : (runRtlChipCycles coreIdx prog cfg s0 env t).pc.toNat =
          (runCycles prog cfg (absState s0) aenv t).pc := congrArg CoreState.pc hbt.1
      rw [hm] at h1; exact h1
    have hstT := henv t
    have hexEq : (evalCycle prog cfg (runCycles prog cfg (absState s0) aenv t) (aenv t)).exec =
        (evalCycle prog cfg4 (runCycles prog cfg4 (absState s0) aenv t) (aenv t)).exec := by
      rw [hm]; unfold evalCycle
      simp only [aenv, absEnv, hstT.rstN, hstT.restart, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    change ((runRtlChipCycles coreIdx prog cfg s0 env t).pc.toNat == coreIdx.val * 256 &&
      (evalCycle prog cfg (runCycles prog cfg (absState s0) aenv t) (aenv t)).exec) = false
    rw [hpcR, hexEq]
    simpa [eventOccurs, uartTxStopEnterEv] using hnt
  · exact (congrArg CoreState.pc (hbisim dStop).1).trans hsD_pc
  · exact BitVec.eq_of_toNat_eq ((congrArg CoreState.dcnt (hbisim dStop).1).trans hsD_dc)
  · exact bv1_eq_zero_of_beq_one_false _ ((congrArg CoreState.halted (hbisim dStop).1).trans hsD_h)
  · exact bv1_eq_zero_of_beq_one_false _ ((congrArg CoreState.fault (hbisim dStop).1).trans hsD_f)
  · exact BitVec.eq_of_toNat_eq
      (congrArg Divider.cnt ((congrArg CoreState.divider (hbisim dStop).1).trans hsD_div))
  · exact congrArg Divider.facc ((congrArg CoreState.divider (hbisim dStop).1).trans hsD_div)

/-- Specialization of `rtl_uart_tx_waveform_all_256_bytes_any_depth` to the
shipping 8×4 silicon TX FIFO depth (`FIFO_LOG2 = 3`, `fifoDepth = 8`). -/
theorem rtl_uart_tx_waveform_all_256_bytes_silicon
    (coreIdx : Fin 3) (txPin divInt divFrac b f0 : Nat)
    (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : b < 256) (hf0 : f0 < 256)
    (s0 : RtlTraceState) (hinv0 : RtlStateInv (uartTxProgram coreIdx.val) s0)
    (env : Nat → RtlCycleEnv)
    (henv : RtlEnvContract
      { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := 8 } env)
    (hpc : s0.pc.toNat = coreIdx.val * 256 + 1) (hdc : s0.dcnt = 0#8)
    (hnh : s0.halted = 0#1) (hnf : s0.fault = 0#1)
    (hcnt : s0.cnt = 0#16) (hfacc : s0.facc.toNat = f0)
    (hosr : s0.osr.toNat % 256 = b) :
    let prog := uartTxProgram coreIdx.val
    let cfg := { uartTxConfig coreIdx.val txPin divInt divFrac with fifoDepth := 8 }
    (∀ (w : Fin 10) (t : Nat),
      tickClock divInt divFrac f0 (8 * w.val) < t →
      t ≤ tickClock divInt divFrac f0 (8 * (w.val + 1)) →
      rtlObservedPad coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env t) (env t) =
        uartFrameBit b w) ∧
    (∀ w : Fin 10,
      tickToClkMin divInt divFrac 8 ≤
        tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ∧
      tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ≤
        tickToClkMax divInt divFrac 8) ∧
    let dStop := tickClock divInt divFrac f0 72
    tickToClkMin divInt divFrac 72 ≤ dStop ∧ dStop ≤ tickToClkMax divInt divFrac 72 ∧
    rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env dStop) (env dStop)
      (uartTxStopEnterEv coreIdx.val) = true ∧
    (∀ t, t < dStop →
      rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg s0 env t) (env t)
        (uartTxStopEnterEv coreIdx.val) = false) ∧
    let sStop := runRtlChipCycles coreIdx prog cfg s0 env dStop
    sStop.pc.toNat = coreIdx.val * 256 ∧ sStop.dcnt = 0#8 ∧
    sStop.halted = 0#1 ∧ sStop.fault = 0#1 ∧
    sStop.cnt = 0#16 ∧ sStop.facc.toNat = tickPhase divFrac f0 72 :=
  rtl_uart_tx_waveform_all_256_bytes_any_depth coreIdx txPin divInt divFrac 8 b f0
    hp hdi1 hdi2 hdf hb hf0 s0 hinv0 env henv hpc hdc hnh hnf hcnt hfacc hosr

/-- Non-vacuity witness #1 directly on extracted silicon RTL (`runRtlChipCycles`):
from cold reset (`osrCnt = 32`) with `byteVal` preloaded in TX FIFO, `uartTxStartEv`
is reached at `tStart = tickClock divInt divFrac 0 8` with `osr = byteVal` and
physical pad held high on every preceding clock `0 < t ≤ tStart`. -/
theorem rtl_uart_tx_start_reachable_direct
    (coreIdx : Fin 3) (txPin divInt divFrac byteVal : Nat)
    (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : byteVal < 256) :
    let prog := uartTxProgram coreIdx.val
    let cfg := uartTxConfig coreIdx.val txPin divInt divFrac
    let sInit := rtlResetState prog coreIdx [BitVec.ofNat 32 byteVal]
    let env := rtlQuietEnv (fun _ => none)
    let tStart := tickClock divInt divFrac 0 8
    RtlEnvContract cfg env ∧
    RtlStateInv prog sInit ∧
    (∀ t, 0 < t → t ≤ tStart →
      rtlObservedPad coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg sInit env t) (env t) = true) ∧
    rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg sInit env tStart) (env tStart)
      (uartTxStartEv coreIdx.val) = true ∧
    (runRtlChipCycles coreIdx prog cfg sInit env tStart).osr.toNat = byteVal := by
  intro prog cfg sInit env tStart
  have hcon := rtlQuietEnv_contract cfg (fun _ => none)
  have hinv := rtlResetState_inv prog coreIdx [BitVec.ofNat 32 byteVal]
  have hcfg : ValidRtlCfg prog cfg :=
    rtl_uart_tx_valid_cfg coreIdx txPin divInt divFrac 4 hp hdi2 hdf
  have habs0 : absState sInit = { resetCoreState coreIdx.val with txFifo := [byteVal] } := by
    rw [absState_rtlResetState]
    simp [Nat.mod_eq_of_lt (show byteVal < 2 ^ 32 by omega)]
  have haenv : (fun k => absEnv cfg (env k)) = quietEnv (fun _ => none) := by
    funext k; exact absEnv_rtlQuietEnv cfg (fun _ => none) k
  have hbisim : ∀ n,
      absState (runRtlChipCycles coreIdx prog cfg sInit env n) =
        runCycles prog cfg { resetCoreState coreIdx.val with txFifo := [byteVal] }
          (quietEnv (fun _ => none)) n ∧
      RtlStateInv prog (runRtlChipCycles coreIdx prog cfg sInit env n) := fun n => by
    have h := rtl_runCycles_bisim coreIdx prog cfg sInit env rfl hcfg hinv hcon n
      (fun _ _ _ => rtl_uart_tx_program_clean coreIdx _)
    rw [habs0, haenv] at h; exact h
  have hreach := uart_tx_start_reachable_direct coreIdx.val txPin divInt divFrac byteVal
    (by omega) hp hdi1 hdi2 hdf hb
  rcases hreach with ⟨_, hpin, hev, hosr⟩
  refine ⟨hcon, hinv, ?_, ?_, ?_⟩
  · intro t ht1 ht2
    rw [rtlObservedPad_eq_observedTxPin coreIdx prog cfg _ (env t) hp
        (runRtlChipCycles_pos_padBitSynced coreIdx prog cfg sInit env hp hcon t ht1)
        (hcon t), (hbisim t).1,
      absEnv_rtlQuietEnv]
    exact hpin t ht1 ht2
  · have hbS := hbisim tStart
    unfold rtlEventOccurs uartTxStartEv
    dsimp only
    have hex := rtl_exec_eq_evalCycle_exec coreIdx prog cfg _ (env tStart) rfl hcfg hbS.2 (hcon tStart)
    rw [hex, hbS.1, absEnv_rtlQuietEnv]
    have hpcEq : (runRtlChipCycles coreIdx prog cfg sInit env tStart).pc.toNat =
        (runCycles prog cfg { resetCoreState coreIdx.val with txFifo := [byteVal] }
          (quietEnv (fun _ => none)) tStart).pc := congrArg CoreState.pc hbS.1
    rw [hpcEq]
    simpa [eventOccurs, uartTxStartEv] using hev
  · exact (congrArg CoreState.osr (hbisim tStart).1).trans hosr

/-- Non-vacuity witness #2 directly on extracted silicon RTL (`runRtlChipCycles`):
from cold reset (`osrCnt = 32`) with EMPTY TX FIFO, stalled `pull block` drives
the physical TX pad high while host pushes `byteVal` on clock 0, completing on
tick 1 and reaching `uartTxStartEv` at `tickClock divInt divFrac 0 9` with
`osr = byteVal`. -/
theorem rtl_uart_tx_start_reachable_after_idle_stall
    (coreIdx : Fin 3) (txPin divInt divFrac byteVal : Nat)
    (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : byteVal < 256) :
    let prog := uartTxProgram coreIdx.val
    let cfg := uartTxConfig coreIdx.val txPin divInt divFrac
    let sInit := rtlResetState prog coreIdx []
    let pushFn : Nat → Option (BitVec 32) := fun t => if t == 0 then some (BitVec.ofNat 32 byteVal) else none
    let env := rtlQuietEnv pushFn
    let tStart := tickClock divInt divFrac 0 9
    RtlEnvContract cfg env ∧
    RtlStateInv prog sInit ∧
    (∀ t, 0 < t → t ≤ tStart →
      rtlObservedPad coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg sInit env t) (env t) = true) ∧
    rtlEventOccurs coreIdx prog cfg (runRtlChipCycles coreIdx prog cfg sInit env tStart) (env tStart)
      (uartTxStartEv coreIdx.val) = true ∧
    (runRtlChipCycles coreIdx prog cfg sInit env tStart).osr.toNat = byteVal := by
  intro prog cfg sInit pushFn env tStart
  have hcon := rtlQuietEnv_contract cfg pushFn
  have hinv := rtlResetState_inv prog coreIdx []
  have hcfg : ValidRtlCfg prog cfg :=
    rtl_uart_tx_valid_cfg coreIdx txPin divInt divFrac 4 hp hdi2 hdf
  have habs0 : absState sInit = resetCoreState coreIdx.val := by
    rw [absState_rtlResetState]; rfl
  have hpmap : (fun k => (pushFn k).map BitVec.toNat) =
      (fun k => if k == 0 then some byteVal else none) := by
    funext k; dsimp only [pushFn]
    split <;> simp [Nat.mod_eq_of_lt (show byteVal < 2 ^ 32 by omega)]
  have haenv : (fun k => absEnv cfg (env k)) =
      quietEnv (fun k => if k == 0 then some byteVal else none) := by
    funext k; rw [absEnv_rtlQuietEnv, hpmap]
  have hbisim : ∀ n,
      absState (runRtlChipCycles coreIdx prog cfg sInit env n) =
        runCycles prog cfg (resetCoreState coreIdx.val)
          (quietEnv (fun k => if k == 0 then some byteVal else none)) n ∧
      RtlStateInv prog (runRtlChipCycles coreIdx prog cfg sInit env n) := fun n => by
    have h := rtl_runCycles_bisim coreIdx prog cfg sInit env rfl hcfg hinv hcon n
      (fun _ _ _ => rtl_uart_tx_program_clean coreIdx _)
    rw [habs0, haenv] at h; exact h
  have hreach := uart_tx_start_reachable_after_idle_stall coreIdx.val txPin divInt divFrac byteVal
    (by omega) hp hdi1 hdi2 hdf hb
  rcases hreach with ⟨_, _, hpin, hev, hosr⟩
  refine ⟨hcon, hinv, ?_, ?_, ?_⟩
  · intro t ht1 ht2
    rw [rtlObservedPad_eq_observedTxPin coreIdx prog cfg _ (env t) hp
        (runRtlChipCycles_pos_padBitSynced coreIdx prog cfg sInit env hp hcon t ht1)
        (hcon t), (hbisim t).1,
      absEnv_rtlQuietEnv, hpmap]
    exact hpin t ht1 ht2
  · have hbS := hbisim tStart
    unfold rtlEventOccurs uartTxStartEv
    dsimp only
    have hex := rtl_exec_eq_evalCycle_exec coreIdx prog cfg _ (env tStart) rfl hcfg hbS.2 (hcon tStart)
    rw [hex, hbS.1, absEnv_rtlQuietEnv, hpmap]
    have hpcEq : (runRtlChipCycles coreIdx prog cfg sInit env tStart).pc.toNat =
        (runCycles prog cfg (resetCoreState coreIdx.val)
          (quietEnv (fun k => if k == 0 then some byteVal else none)) tStart).pc :=
      congrArg CoreState.pc hbS.1
    rw [hpcEq]
    simpa [eventOccurs, uartTxStartEv] using hev
  · exact (congrArg CoreState.osr (hbisim tStart).1).trans hosr

end Wirelingo.RtlBridge
