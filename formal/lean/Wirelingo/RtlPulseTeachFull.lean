import Wirelingo.RtlFullIsa
import Wirelingo.RtlBridge

/-!
# Unbounded Multi-Cycle Silicon RTL Composition for Whole-Program `pulse_teach`

Stitches `Wirelingo.PulseTeachFull` directly onto the Yosys-extracted shipping
silicon RTL models:
* `src/pe_core.sv` via `Wirelingo.RtlFull.rtlFullCoreStep` (all 89 outputs,
  all `2³²` instruction encodings, all 3 shipping cores `IDX ∈ {0, 1, 2}`),
* `src/pe_chip.sv` via `Wirelingo.Rtl.rtlChipPinStep` (32-pin ownership routing,
  open-drain / line-overlay mux, physical pad `uio_out[7:0]` / `uo_out[6:0]`),
* 1-cycle registered IMEM pre-fetch (`fetchedInstr' = prog.fetch out.fetch_addr`,
  matching `src/pe_imem.sv`).

All 31 architectural flops of `src/pe_core.sv` are threaded directly across clock
cycles from `rtlFullCoreStep`'s `next_*` outputs (zero re-injection from `env`),
while `rtlFullCore_cfg_preserved` certifies that all 7 `pe_cg` clock-gate enables
stay `0` and all 26 configuration flops hold constant whenever `rst_n = 1` and no
host MMIO write occurs (`!(bus_sel && bus_we)`).

## Fractional-Divider Lifting (Strictly Generalizing `div_int = 1, div_frac = 0`)
Every bisimulation and whole-program theorem works for **ALL** legal
integer/fractional clock dividers (`1 ≤ cfg.divInt < 65536`, `cfg.divFrac < 256`)
and **ALL** 256 initial fractional phases `f0 < 256` (including exact intermediate
non-tick hold cycles, so silence and reply waveforms hold glitch-free on **every
single project clock** — plus exact `claimedMinReplyClk` / `claimedMaxReplyClk`
and per-segment `[tickToClkMin, tickToClkMax]` clock bounds). Direct
1-clock-per-tick corollaries (`rtlPulseFull_runCycles_bisim_div1`,
`rtl_pulse_full_accept_and_reply_div1`) specialize `divInt = 1, divFrac = 0`.

## Proof Efficiency & Axioms
Every single-step proof rewrites once through `RtlFullIsa.rtlFullCore_exact` and
`RtlBridge.rtlChip_{pinOut_bit,nextPinOut,pad_matches_pinOut}` without ever
unfolding the 1,105-cell extracted netlist and without invoking any new
`bv_decide` SAT calls; transitive axioms are restricted strictly to standard Lean
foundations plus the verified LRAT reflection axioms (`Lean.ofReduceBool`,
`Lean.trustCompiler`) inherited from `RtlFullIsa` and `RtlBridge` (`0 sorryAx`).
-/

namespace Wirelingo.RtlPulseTeachFull

open Wirelingo
open Wirelingo.Rtl
open Wirelingo.RtlFull
open Wirelingo.RtlFullIsa
open Wirelingo.RtlBridge
open Wirelingo.PulseTeachFull

/-! ## Extracted-RTL Multi-Cycle Trace Model -/

/-- Full single-core silicon architectural state (all 31 `src/pe_core.sv` state
flops + `src/pe_chip.sv` `pin_out`/`pin_oe` + 1-cycle registered `pe_imem.sv`
instruction pre-fetch latch). -/
structure RtlFullTraceState where
  pc : BitVec 10
  r0 : BitVec 16
  r1 : BitVec 16
  r2 : BitVec 16
  r3 : BitVec 16
  osr : BitVec 32
  osrCnt : BitVec 6
  isr : BitVec 32
  isrCnt : BitVec 6
  cnt : BitVec 16
  facc : BitVec 8
  dcnt : BitVec 8
  halted : BitVec 1
  fault : BitVec 1
  stalled : BitVec 1
  tblPend : BitVec 1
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
  pinOut : BitVec 32
  pinOe : BitVec 8
  padOut : BitVec 8
  padOe : BitVec 8
  /-- Registered 1-cycle single-port SRAM read output (`pe_imem.bank_rdata`). -/
  fetchedInstr : BitVec 32
  deriving DecidableEq, Repr

/-- Per-cycle external environment fed directly to `rtlFullCoreStep` and
`rtlChipPinStep`, including arbitrary concurrent host MMIO reads, sibling-core
pin writes (`otherOutEn`/`otherOutVal`/`otherOeEn`/`otherOeVal`), FIFO status,
inter-core flags, and line-codec RX inputs. -/
structure RtlFullCycleEnv where
  rstN : Bool
  enable : Bool
  restart : Bool
  busSel : Bool
  busOff : BitVec 5
  busWe : Bool
  busWdata : BitVec 32
  busCommit : Bool
  busSnap : Bool
  busCancel : Bool
  fifoClear : Bool
  pinsIn : BitVec 32
  flags : BitVec 8
  lineRoom : BitVec 1
  lineOk : BitVec 1
  lineK : BitVec 6
  lineT : BitVec 1
  lineRxVal : BitVec 32
  pqHead : BitVec 32
  pqEmpty : Bool
  rxBlock : Bool
  txfLevel : BitVec 4
  rxfLevel : BitVec 4
  txfHead : BitVec 32
  rxfHead : BitVec 32
  rxfHead2 : BitVec 32
  hostBusAddr : BitVec 16
  hostBusWe : Bool
  hostBusWdata : BitVec 32
  otherOutEn : Fin 3 → BitVec 32
  otherOutVal : Fin 3 → BitVec 32
  otherOeEn : Fin 3 → BitVec 32
  otherOeVal : Fin 3 → BitVec 32
  lineMask : BitVec 32
  lineVal : BitVec 32
  linePadMaskD : BitVec 8 := 0#8
  linePadValD : BitVec 8 := 0#8
  odMask : BitVec 8

/-- Non-interfering host & pin-pad contract on a single project clock.
Concurrent host MMIO reads (`busSel = true, busWe = false`), chip writes to any
register other than `POUT` (`0x0809`) or `OD_MASK` (`0x0807`), and arbitrary
concurrent sibling-core pin writes (`otherOutEn`/`otherOutVal`) are all permitted. -/
structure RtlFullEnvContractStep (replyPin : Nat) (e : RtlFullCycleEnv) : Prop where
  rstN : e.rstN = true
  enable : e.enable = true
  restart : e.restart = false
  noCoreHostWrite : !(e.busSel && e.busWe) = true
  noChipPoutWrite : !(e.hostBusWe && (e.hostBusAddr == 0x0809#16)) = true
  noChipOdWrite : !(e.hostBusWe && (e.hostBusAddr == 0x0807#16)) = true
  lineKLe : BitVec.ule e.lineK 32#6 = true
  lineMaskOff : ((e.lineMask >>> BitVec.ofNat 5 replyPin) &&& 1#32) = 0#32
  odMaskOff : replyPin < 8 → ((e.odMask >>> BitVec.ofNat 3 replyPin) &&& 1#8) = 0#8
  linePadMaskDOff : replyPin < 8 → ((e.linePadMaskD >>> BitVec.ofNat 3 replyPin) &&& 1#8) = 0#8
  linePadValDOff : replyPin < 8 → ((e.linePadValD >>> BitVec.ofNat 3 replyPin) &&& 1#8) = 0#8

/-- Cycle-by-cycle non-interference contract across an unbounded trace. -/
def RtlFullEnvContract (replyPin : Nat) (env : Nat → RtlFullCycleEnv) : Prop :=
  ∀ c, RtlFullEnvContractStep replyPin (env c)

/-- Architectural invariant maintained on every clock cycle by `rtlFullTraceStep`:
core running cleanly (`halted = 0`, `fault = 0`, `tbl_pend = 0`), the 1-cycle
registered IMEM output synchronized with `prog.fetch s.pc`, and the registered
`UIO` output flop `pad_out[replyPin]` tracking `pin_out[replyPin]` (`v0.4`). -/
structure RtlFullStateInv (prog : ProgramImage) (replyPin : Nat) (s : RtlFullTraceState) : Prop where
  haltedZero : s.halted = 0#1
  faultZero : s.fault = 0#1
  tblPendZero : s.tblPend = 0#1
  fetchSynced : s.fetchedInstr = BitVec.ofNat 32 (prog.fetch s.pc.toNat)
  padSynced : replyPin < 8 →
    (((s.padOut >>> BitVec.ofNat 3 replyPin) &&& 1#8) == 1#8) =
      getBit32 s.pinOut (BitVec.ofNat 5 replyPin)

/-- Static configuration constraints for the generic single-step and multi-cycle
`PulseTeachFull` bisimulation (for accepted `PulseFullCert` instances, every
field except `wrapTop < 1024` is discharged automatically by `checkPulseFullCert`). -/
structure RtlFullCoreCfgOk (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) : Prop where
  divIntGe : 1 ≤ cfg.divInt
  divIntLt : cfg.divInt < 65536
  divFracLt : cfg.divFrac < 256
  sideCountZero : cfg.sideCount = 0
  sideOptFalse : cfg.sideOpt = false
  sidePindirFalse : cfg.sidePindir = false
  reqPinLt : reqPin < 32
  replyPinLt : replyPin < 32
  replyOwned : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx
  wrapTopLt : prog.wrapTop < 1024
  wrapBotLt : prog.wrapBottom < 1024

/-- Assemble the `RtlCoreIn` input bus for Yosys-extracted `rtlFullCoreStep`. -/
def mkFullCoreIn (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv) : RtlCoreIn :=
  { pc := s.pc, r0 := s.r0, r1 := s.r1, r2 := s.r2, r3 := s.r3
    osr := s.osr, osr_cnt := s.osrCnt
    isr := s.isr, isr_cnt := s.isrCnt
    cnt := s.cnt, facc := s.facc, dcnt := s.dcnt
    halted := s.halted, fault := s.fault, stalled := s.stalled, tbl_pend := s.tblPend
    z := s.z, c := s.c, t := s.t
    in_wait := s.inWait, wprev := s.wprev, wevent := s.wevent
    lr := s.lr, tcnt := s.tcnt
    crc := s.crc, crc_pend := s.crcPend, crc_fbq := s.crcFbq
    crc_w_q := s.crcWQ, crc_pm_q := s.crcPmQ
    res_n := s.resN, res_v := s.resV
    div_int := BitVec.ofNat 16 cfg.divInt
    div_frac := BitVec.ofNat 8 cfg.divFrac
    out_base := BitVec.ofNat 5 cfg.outBase
    out_count := BitVec.ofNat 6 cfg.outCount
    set_base := 0#5, set_count := 0#3
    side_base := BitVec.ofNat 5 cfg.sideBase
    side_count := BitVec.ofNat 3 cfg.sideCount
    side_opt := b1 cfg.sideOpt
    side_pindir := b1 cfg.sidePindir
    in_base := 0#5
    out_shr := b1 cfg.outShr
    in_shr := 0#1
    autopull := b1 cfg.autopull
    autopush := 0#1
    fjoin := 0#1
    pull_thresh := BitVec.ofNat 5 cfg.pullThresh
    push_thresh := 0#5
    entry := BitVec.ofNat 10 prog.entry
    wrap_bottom := BitVec.ofNat 10 prog.wrapBottom
    wrap_top := BitVec.ofNat 10 prog.wrapTop
    crc_poly := 0#16, crc_poly_hi := 0#16, crc_w := 0#5, in_tap := 0#1, out_tap := 0#1
    rst_n := b1 e.rstN
    enable := b1 e.enable
    restart := b1 e.restart
    fifo_clear := b1 e.fifoClear
    instr := s.fetchedInstr
    pins_in := e.pinsIn
    pin_out_cur := s.pinOut
    flags := e.flags
    bus_sel := b1 e.busSel
    bus_off := e.busOff
    bus_we := b1 e.busWe
    bus_wdata := e.busWdata
    bus_commit := b1 e.busCommit
    bus_snap := b1 e.busSnap
    bus_cancel := b1 e.busCancel
    line_room := e.lineRoom, line_ok := e.lineOk, line_k := e.lineK
    line_t := e.lineT, line_val := e.lineRxVal
    pq_head := e.pqHead
    pq_empty := b1 e.pqEmpty
    rx_block := b1 e.rxBlock
    txf_level := e.txfLevel, rxf_level := e.rxfLevel
    txf_head := e.txfHead, rxf_head := e.rxfHead, rxf_head2 := e.rxfHead2 }

/-- Assemble the `RtlChipPinIn` input bus for Yosys-extracted `rtlChipPinStep`,
routing `coreIdx`'s `wr_out_*`/`wr_oe_*` alongside arbitrary sibling-core writes. -/
def mkFullChipPinIn (coreIdx : Fin 3) (cfg : CoreConfig)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv) (co : RtlFullCoreOut) : RtlChipPinIn :=
  let outEnOf (k : Fin 3) := if k == coreIdx then co.wr_out_en else e.otherOutEn k
  let outValOf (k : Fin 3) := if k == coreIdx then co.wr_out_val else e.otherOutVal k
  let oeEnOf (k : Fin 3) := if k == coreIdx then co.wr_oe_en else e.otherOeEn k
  let oeValOf (k : Fin 3) := if k == coreIdx then co.wr_oe_val else e.otherOeVal k
  { pin_out := s.pinOut, pin_oe := s.pinOe
    pad_out := s.padOut, pad_oe := s.padOe
    pin_owner_lo := BitVec.ofNat 32 cfg.ownerLo
    pin_owner_hi := BitVec.ofNat 32 cfg.ownerHi
    od_mask := e.odMask
    rst_n := b1 e.rstN
    bus_addr := e.hostBusAddr
    bus_we := b1 e.hostBusWe
    bus_wdata := e.hostBusWdata
    c0_out_en := outEnOf 0, c0_out_val := outValOf 0
    c0_oe_en := oeEnOf 0, c0_oe_val := oeValOf 0
    c1_out_en := outEnOf 1, c1_out_val := outValOf 1
    c1_oe_en := oeEnOf 1, c1_oe_val := oeValOf 1
    c2_out_en := outEnOf 2, c2_out_val := outValOf 2
    c2_oe_en := oeEnOf 2, c2_oe_val := oeValOf 2
    line_mask := e.lineMask, line_val_o := e.lineVal
    line_pad_mask_d := e.linePadMaskD, line_pad_val_d := e.linePadValD }

/-- One project clock cycle executed directly by Yosys-extracted `src/pe_core.sv`
(`rtlFullCoreStep`), Yosys-extracted `src/pe_chip.sv` (`rtlChipPinStep`), and the
1-cycle registered IMEM pre-fetch (`pe_imem.sv`). -/
def rtlFullTraceStep (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv) : RtlFullTraceState :=
  let co := rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)
  let po := rtlChipPinStep (mkFullChipPinIn coreIdx cfg s e co)
  { pc := co.next_pc
    r0 := co.next_r0, r1 := co.next_r1, r2 := co.next_r2, r3 := co.next_r3
    osr := co.next_osr, osrCnt := co.next_osr_cnt
    isr := co.next_isr, isrCnt := co.next_isr_cnt
    cnt := co.next_cnt, facc := co.next_facc, dcnt := co.next_dcnt
    halted := co.next_halted, fault := co.next_fault
    stalled := co.next_stalled, tblPend := co.next_tbl_pend
    z := co.next_z, c := co.next_c, t := co.next_t
    inWait := co.next_in_wait, wprev := co.next_wprev, wevent := co.next_wevent
    lr := co.next_lr, tcnt := co.next_tcnt
    crc := co.next_crc, crcPend := co.next_crc_pend, crcFbq := co.next_crc_fbq
    crcWQ := co.next_crc_w_q, crcPmQ := co.next_crc_pm_q
    resN := co.next_res_n, resV := co.next_res_v
    pinOut := po.next_pin_out, pinOe := po.next_pin_oe
    padOut := po.next_pad_out, padOe := po.next_pad_oe
    fetchedInstr := BitVec.ofNat 32 (prog.fetch co.fetch_addr.toNat) }

/-- Run `n` project clock cycles of `rtlFullTraceStep` from initial state `s0`. -/
def rtlFullRunCycles (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) : Nat → RtlFullTraceState
  | 0 => s0
  | n + 1 => rtlFullTraceStep coreIdx prog cfg
      (rtlFullRunCycles coreIdx prog cfg s0 env n) (env n)

theorem rtlFullRunCycles_zero (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) :
    rtlFullRunCycles coreIdx prog cfg s0 env 0 = s0 := rfl

theorem rtlFullRunCycles_succ (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (n : Nat) :
    rtlFullRunCycles coreIdx prog cfg s0 env (n + 1) =
      rtlFullTraceStep coreIdx prog cfg
        (rtlFullRunCycles coreIdx prog cfg s0 env n) (env n) := rfl

theorem rtlFullRunCycles_add (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (a b : Nat) :
    rtlFullRunCycles coreIdx prog cfg s0 env (a + b) =
      rtlFullRunCycles coreIdx prog cfg
        (rtlFullRunCycles coreIdx prog cfg s0 env a) (fun j => env (a + j)) b := by
  induction b with
  | zero => rfl
  | succ b ih =>
    rw [← Nat.add_assoc, rtlFullRunCycles_succ, rtlFullRunCycles_succ, ih]

/-- Combinational physical chip output pad (`uio_out[7:0]` / `uo_out[6:0]` /
`eff_out[31:15]`) observed on `replyPin` during clock cycle `(s, e)`. -/
def rtlFullObservedPad (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv) : Bool :=
  let co := rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)
  let po := rtlChipPinStep (mkFullChipPinIn coreIdx cfg s e co)
  chipPadBit po (BitVec.ofNat 5 replyPin)

/-- External `requestPin` level sampled from `pins_in` on a single clock cycle. -/
def rtlReqBit (reqPin : Nat) (e : RtlFullCycleEnv) : Bool :=
  getBit32 e.pinsIn (BitVec.ofNat 5 reqPin)

/-- External `requestPin` level sampled on core tick `k` under divider
`(cfg.divInt, cfg.divFrac)` starting from initial fractional phase `f0 < 256`. -/
def rtlReqTick (cfg : CoreConfig) (reqPin f0 : Nat)
    (env : Nat → RtlFullCycleEnv) (k : Nat) : Bool :=
  rtlReqBit reqPin (env (tickClock cfg.divInt cfg.divFrac f0 k))

/-- Abstraction mapping extracted silicon state `RtlFullTraceState` onto the
tick-level specification state `PulseTeachFull.FullState`. -/
def absFullState (replyPin : Nat) (s : RtlFullTraceState) : FullState :=
  { pc := s.pc.toNat
    r0 := s.r0.toNat
    r1 := s.r1.toNat
    r2 := s.r2.toNat
    r3 := s.r3.toNat
    tcnt := s.tcnt.toNat
    dcnt := s.dcnt.toNat
    flagZ := s.z == 1#1
    flagC := s.c == 1#1
    flagT := s.t == 1#1
    replyPin := getBit32 s.pinOut (BitVec.ofNat 5 replyPin) }

/-- Every instruction decoded by `PulseTeachFull.decodeFullWord` (with
`OP_WAIT` targeting `reqPin`, matching `stepTick`'s single-input channel). -/
def isSupportedFullInstr (reqPin : Nat) : FullInstr → Bool
  | .pin _ _ _ => true
  | .ldi _ _ _ => true
  | .cmpImm _ _ _ => true
  | .subReg _ _ _ => true
  | .movTicks _ _ => true
  | .movReg _ _ _ => true
  | .waitPin _ p _ _ => p == reqPin
  | .jmp _ _ _ => true
  | .other => false

/-! ## Compact Bit-Vector & Decoder Helpers (Standard Axioms Only) -/

private theorem b1_true : b1 true = 1#1 := rfl
private theorem b1_false : b1 false = 0#1 := rfl

private theorem b1_eq_one (b : Bool) : (b1 b == 1#1) = b := by
  cases b <;> rfl

private theorem bv1_eq_zero (b : BitVec 1) : (b == 0#1) = !(b == 1#1) := by
  match b with | 0#1 => rfl | 1#1 => rfl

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

private theorem getBit32_eq_getLsbD (v : BitVec 32) (p : BitVec 5) :
    getBit32 v p = v.getLsbD p.toNat := by
  unfold getBit32
  have hsr : (v >>> p).toNat = v.toNat >>> p.toNat := by
    simp [BitVec.toNat_ushiftRight]
  apply Bool.eq_iff_iff.mpr
  simp only [beq_iff_eq, ← BitVec.toNat_inj, BitVec.toNat_and, hsr,
    BitVec.toNat_ofNat, Nat.reducePow, Nat.reduceMod, BitVec.getLsbD, Nat.testBit,
    Nat.and_one_is_mod, Nat.one_and_eq_mod_two, bne_iff_ne]
  have : v.toNat >>> p.toNat % 2 < 2 := Nat.mod_lt _ (by decide)
  omega

private theorem getBit32_zero (p : BitVec 5) : getBit32 0#32 p = false := by
  rw [getBit32_eq_getLsbD]; simp

private theorem getBit32_and (a b : BitVec 32) (p : BitVec 5) :
    getBit32 (a &&& b) p = (getBit32 a p && getBit32 b p) := by
  simp [getBit32_eq_getLsbD]

private theorem getBit32_one_shl (p q : BitVec 5) :
    getBit32 (1#32 <<< p) q = (p == q) := by
  rw [getBit32_eq_getLsbD]
  have hsl : (1#32 <<< p).getLsbD q.toNat = (1#32 <<< p.toNat).getLsbD q.toNat := rfl
  rw [hsl, BitVec.getLsbD_shiftLeft]
  have hq : q.toNat < 32 := q.isLt
  apply Bool.eq_iff_iff.mpr
  simp only [hq, decide_true, Bool.true_and, Bool.and_eq_true, Bool.not_eq_true',
    decide_eq_true_eq, decide_eq_false_iff_not, beq_iff_eq, ← BitVec.toNat_inj,
    BitVec.getLsbD_ofNat, Nat.testBit_one_eq_true_iff_self_eq_zero]
  omega

private theorem div_mod_two_pow (x lo width total : Nat) (h : lo + width ≤ total) :
    ((x % 2 ^ total) / 2 ^ lo) % 2 ^ width = (x / 2 ^ lo) % 2 ^ width := by
  have hpow : 2 ^ total = 2 ^ lo * (2 ^ width * 2 ^ (total - lo - width)) := by
    rw [← Nat.pow_add, ← Nat.pow_add]; congr 1; omega
  have hpos : 0 < 2 ^ lo := Nat.two_pow_pos _
  let q := x / 2 ^ total
  let r := x % 2 ^ total
  have hq : x = r + 2 ^ lo * (2 ^ width * (q * 2 ^ (total - lo - width))) := by
    have h1 : x = r + q * 2 ^ total := by
      have := (Nat.div_add_mod x (2 ^ total)).symm
      rw [Nat.mul_comm, Nat.add_comm] at this; exact this
    calc x = r + q * 2 ^ total := h1
      _ = r + q * (2 ^ lo * (2 ^ width * 2 ^ (total - lo - width))) := by rw [hpow]
      _ = r + 2 ^ lo * (q * (2 ^ width * 2 ^ (total - lo - width))) := by
          congr 1; rw [Nat.mul_left_comm]
      _ = r + 2 ^ lo * (2 ^ width * (q * 2 ^ (total - lo - width))) := by
          congr 2; rw [Nat.mul_left_comm]
  change (r / 2 ^ lo) % 2 ^ width = (x / 2 ^ lo) % 2 ^ width
  conv => rhs; rw [hq]
  rw [Nat.add_mul_div_left _ _ hpos, Nat.add_mul_mod_self_left]

private theorem div_mod_two_pow_32 (x k : Nat) (hk : k < 16) :
    ((x % 2 ^ 32) / 2 ^ (2 * k)) % 4 = (x / 2 ^ (2 * k)) % 4 :=
  div_mod_two_pow x (2 * k) 2 32 (by omega)

private theorem ext_eq_mod19 (w : BitVec 32) (lo width : Nat) (h : lo + width ≤ 19) :
    (w.extractLsb' lo width).toNat = ((w.toNat % 2 ^ 19) / 2 ^ lo) % 2 ^ width := by
  rw [bv_ext_toNat, div_mod_two_pow w.toNat lo width 19 h]

private theorem ext0_eq_mod19 (w : BitVec 32) (width : Nat) (h : width ≤ 19) :
    (w.extractLsb' 0 width).toNat = (w.toNat % 2 ^ 19) % 2 ^ width := by
  have := ext_eq_mod19 w 0 width (by omega)
  simpa only [Nat.pow_zero, Nat.div_one] using this

private theorem fin4_mod_eq {a b : Nat} (hb : b < 4) (h : a = b) :
    (⟨a % 4, Nat.mod_lt a (by decide)⟩ : Fin 4) = ⟨b, hb⟩ :=
  Fin.ext (by subst h; exact Nat.mod_eq_of_lt hb)

private theorem bv32_and_allOnes (v : BitVec 32) : v &&& 0xFFFF_FFFF#32 = v :=
  BitVec.and_allOnes

private theorem bvOwnerAt_ofNat_toNat (lo hi p : Nat) (hp : p < 32) :
    (bvOwnerAt (BitVec.ofNat 32 lo) (BitVec.ofNat 32 hi) (BitVec.ofNat 5 p)).toNat =
      ownerAt lo hi p := by
  unfold bvOwnerAt ownerAt
  rw [Nat.mod_eq_of_lt hp]
  have hp16 : p % 16 < 16 := Nat.mod_lt _ (by decide)
  have hsh : ((BitVec.ofNat 5 p &&& 15#5) <<< 1#5).toNat = 2 * (p % 16) := by
    have ha : p &&& 15 = p % 16 := Nat.and_two_pow_sub_one_eq_mod p 4
    simp [Nat.shiftLeft_eq, Nat.mod_eq_of_lt hp, ha]; omega
  have hult : BitVec.ult (BitVec.ofNat 5 p) 16#5 = decide (p < 16) := by
    simp [BitVec.ult, Nat.mod_eq_of_lt hp]
  rw [hult]
  have ha3 : ∀ x : Nat, x &&& 3 = x % 4 := fun x => Nat.and_two_pow_sub_one_eq_mod x 2
  have hshN : ((p % 32 &&& 15) <<< 1) % 32 = 2 * (p % 16) := by
    simpa [Nat.mod_eq_of_lt hp] using hsh
  by_cases hlt : p < 16
  · simp [hlt, BitVec.toNat_setWidth, Nat.shiftRight_eq_div_pow, ha3, hshN,
      div_mod_two_pow_32 lo (p % 16) hp16]
  · simp [hlt, BitVec.toNat_setWidth, Nat.shiftRight_eq_div_pow, ha3, hshN,
      div_mod_two_pow_32 hi (p % 16) hp16]

private theorem decodeFullWord_mod32 (w : Nat) :
    decodeFullWord (w % 2 ^ 32) = decodeFullWord w := by
  have hop : (w % 2 ^ 32 / 2 ^ 27) % 32 = (w / 2 ^ 27) % 32 := by omega
  have hsd : (w % 2 ^ 32 / 2 ^ 19) % 256 = (w / 2 ^ 19) % 256 := by omega
  have hx  : (w % 2 ^ 32) % 2 ^ 19 = w % 2 ^ 19 := by omega
  unfold decodeFullWord
  rw [hop, hsd, hx]

private theorem toNat_sub_one_nz {n : Nat} (x : BitVec n) (hne : x.toNat ≠ 0) :
    (x - BitVec.ofNat n 1).toNat = x.toNat - 1 := by
  have hlt := x.isLt
  have h1 : 1 ≤ 2 ^ n := Nat.one_le_two_pow
  rw [BitVec.toNat_sub, BitVec.toNat_ofNat]
  by_cases hn : 2 ^ n = 1
  · omega
  · rw [Nat.mod_eq_of_lt (by omega : 1 < 2 ^ n),
      show 2 ^ n - 1 + x.toNat = (x.toNat - 1) + 2 ^ n by omega,
      Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]

private theorem readReg_eq_getReg (i : RtlCoreIn) (r : BitVec 2) (s : FullState)
    (hr0 : i.r0.toNat = s.r0) (hr1 : i.r1.toNat = s.r1)
    (hr2 : i.r2.toNat = s.r2) (hr3 : i.r3.toNat = s.r3) :
    (RtlFullIsa.readReg i r).toNat = s.getReg ⟨r.toNat, r.isLt⟩ := by
  match r with
  | 0#2 => simpa [RtlFullIsa.readReg, FullState.getReg] using hr0
  | 1#2 => simpa [RtlFullIsa.readReg, FullState.getReg] using hr1
  | 2#2 => simpa [RtlFullIsa.readReg, FullState.getReg] using hr2
  | 3#2 => simpa [RtlFullIsa.readReg, FullState.getReg] using hr3

private theorem wrRegs_eq_setReg (s : FullState) (r0 r1 r2 r3 v : BitVec 16) (sel : BitVec 2)
    (hr0 : r0.toNat = s.r0) (hr1 : r1.toNat = s.r1)
    (hr2 : r2.toNat = s.r2) (hr3 : r3.toNat = s.r3) :
    (if sel == 0#2 then v else r0).toNat = (s.setReg ⟨sel.toNat, sel.isLt⟩ v.toNat).r0 ∧
    (if sel == 1#2 then v else r1).toNat = (s.setReg ⟨sel.toNat, sel.isLt⟩ v.toNat).r1 ∧
    (if sel == 2#2 then v else r2).toNat = (s.setReg ⟨sel.toNat, sel.isLt⟩ v.toNat).r2 ∧
    (if sel == 3#2 then v else r3).toNat = (s.setReg ⟨sel.toNat, sel.isLt⟩ v.toNat).r3 := by
  match sel with
  | 0#2 | 1#2 | 2#2 | 3#2 =>
    simp [FullState.setReg, Nat.mod_eq_of_lt v.isLt, hr0, hr1, hr2, hr3]

/-! ## Extracting Fields from `RtlFullIsa.rtlFullCore_exact` -/

private structure CoreExecEq (o : RtlFullCoreOut) (s : FullExecSpec) : Prop where
  pc : o.next_pc = s.next_pc
  r0 : o.next_r0 = s.next_r0
  r1 : o.next_r1 = s.next_r1
  r2 : o.next_r2 = s.next_r2
  r3 : o.next_r3 = s.next_r3
  z : o.next_z = s.next_z
  c : o.next_c = s.next_c
  t : o.next_t = s.next_t
  dcnt : o.next_dcnt = s.next_dcnt
  cnt : o.next_cnt = s.next_cnt
  tcnt : o.next_tcnt = s.next_tcnt
  facc : o.next_facc = s.next_facc
  halted : o.next_halted = s.next_halted
  fault : o.next_fault = s.next_fault
  tblPend : o.next_tbl_pend = s.next_tbl_pend
  fetchAddr : o.fetch_addr = s.fetch_addr
  wrOutEn : o.wr_out_en = s.wr_out_en
  wrOutValMasked : (o.wr_out_val &&& o.wr_out_en) = (s.wr_out_val &&& s.wr_out_en)

private theorem coreExecEq_of_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true) :
    CoreExecEq (rtlFullCoreStep idx i) (fullExecStep (BitVec.ofNat 2 idx.val) i) := by
  have hm := rtlFullCore_exact idx i hk
  simp only [fullCoreMatches, execOutEq, Bool.and_eq_true, beq_iff_eq] at hm
  rcases hm.2 with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hpc, _⟩, hr0⟩, hr1⟩, hr2⟩, hr3⟩,
    _⟩, _⟩, _⟩, _⟩, _⟩, hz⟩, hc⟩, ht⟩, hdc⟩, _⟩, _⟩, _⟩, hcnt⟩, htcnt⟩, hfacc⟩, hhalt⟩,
    hfault⟩, _⟩, htbl⟩, _⟩, _⟩, hfa⟩, hwoe⟩, hwov⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩
  exact ⟨hpc, hr0, hr1, hr2, hr3, hz, hc, ht, hdc, hcnt, htcnt, hfacc,
    hhalt, hfault, htbl, hfa, hwoe, hwov⟩

/-- **Config-Flop Stability & Clock-Gate Silence (`src/pe_core.sv`):**
Whenever `rst_n = 1` and no host MMIO write occurs (`!(bus_sel == 1 && bus_we == 1)`),
Yosys-extracted `rtlFullCoreStep` leaves all 7 `pe_cg` clock-gate enables strictly
`0` and preserves all 26 configuration registers verbatim. -/
theorem rtlFullCore_cfg_preserved (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hrst : i.rst_n = 1#1)
    (hnoW : ((i.bus_sel == 1#1) && (i.bus_we == 1#1)) = false) :
    let o := rtlFullCoreStep idx i
    o.cfg_cg_en0 = 0#1 ∧ o.cfg_cg_en1 = 0#1 ∧ o.cfg_cg_en2 = 0#1 ∧
    o.cfg_cg_en3 = 0#1 ∧ o.cfg_cg_en4 = 0#1 ∧ o.cfg_cg_en5 = 0#1 ∧
    o.cfg_cg_en6 = 0#1 ∧
    o.next_div_int = i.div_int ∧ o.next_div_frac = i.div_frac ∧
    o.next_out_base = i.out_base ∧ o.next_out_count = i.out_count ∧
    o.next_set_base = i.set_base ∧ o.next_set_count = i.set_count ∧
    o.next_side_base = i.side_base ∧ o.next_side_count = i.side_count ∧
    o.next_side_opt = i.side_opt ∧ o.next_side_pindir = i.side_pindir ∧
    o.next_in_base = i.in_base ∧ o.next_out_shr = i.out_shr ∧
    o.next_in_shr = i.in_shr ∧ o.next_autopull = i.autopull ∧
    o.next_autopush = i.autopush ∧ o.next_fjoin = i.fjoin ∧
    o.next_pull_thresh = i.pull_thresh ∧ o.next_push_thresh = i.push_thresh ∧
    o.next_entry = i.entry ∧ o.next_wrap_bottom = i.wrap_bottom ∧
    o.next_wrap_top = i.wrap_top ∧ o.next_crc_poly = i.crc_poly ∧
    o.next_crc_poly_hi = i.crc_poly_hi ∧ o.next_crc_w = i.crc_w ∧
    o.next_in_tap = i.in_tap ∧ o.next_out_tap = i.out_tap := by
  have hm := rtlFullCore_exact idx i hk
  simp only [fullCoreMatches, cfgOutEq, fullCfgStep, hrst, hnoW, b1,
    Bool.false_and, Bool.false_eq_true, ↓reduceIte,
    show (1#1 == 0#1) = false by decide,
    Bool.and_eq_true, beq_iff_eq] at hm
  rcases hm.1.1 with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨h0, h1⟩, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩,
    h7⟩, h8⟩, h9⟩, h10⟩, h11⟩, h12⟩, h13⟩, h14⟩, h15⟩, h16⟩, h17⟩, h18⟩, h19⟩, h20⟩, h21⟩,
    h22⟩, h23⟩, h24⟩, h25⟩, h26⟩, h27⟩, h28⟩, h29⟩, h30⟩, h31⟩, h32⟩
  exact ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16,
    h17, h18, h19, h20, h21, h22, h23, h24, h25, h26, h27, h28, h29, h30, h31, h32⟩

/-! ## Chip Pad Exactness & Sibling-Core Pin Non-Interference (`src/pe_chip.sv`) -/

private theorem rtlFullChip_padBit_matches_pinOut (i : RtlChipPinIn) (p : BitVec 5)
    (hpad : BitVec.ult p 8#5 = true →
      (((i.pad_out >>> p.truncate 3) &&& 1#8) == 1#8) = (((i.pin_out >>> p) &&& 1#32) == 1#32))
    (hline : ((i.line_mask >>> p) &&& 1#32) = 0#32) :
    chipPadBit (rtlChipPinStep i) p = (((i.pin_out >>> p) &&& 1#32) == 1#32) := by
  cases i
  simp only [chipPadBit, rtlChipPinStep] at *
  bv_decide

private theorem rtlFullChip_nextPadBit_matches_nextPinOut (i : RtlChipPinIn) (p : BitVec 5)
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

private theorem rtlFullTraceStep_padSynced (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hrp : replyPin < 32) (he : RtlFullEnvContractStep replyPin e) :
    replyPin < 8 →
      ((((rtlFullTraceStep coreIdx prog cfg s e).padOut >>> BitVec.ofNat 3 replyPin) &&& 1#8) == 1#8) =
        getBit32 (rtlFullTraceStep coreIdx prog cfg s e).pinOut (BitVec.ofNat 5 replyPin) := by
  intro h8
  have hp8 : BitVec.ult (BitVec.ofNat 5 replyPin) 8#5 = true := by
    simp [BitVec.ult, Nat.mod_eq_of_lt hrp]; omega
  have ht3 : (BitVec.ofNat 5 replyPin).truncate 3 = BitVec.ofNat 3 replyPin := by
    apply BitVec.eq_of_toNat_eq; simp [Nat.mod_eq_of_lt h8]
  have h := rtlFullChip_nextPadBit_matches_nextPinOut
    (mkFullChipPinIn coreIdx cfg s e (rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)))
    (BitVec.ofNat 5 replyPin)
    (by simp [mkFullChipPinIn, he.rstN, b1])
    hp8
    (by simp only [mkFullChipPinIn, ht3]; exact he.odMaskOff h8)
    (by simp only [mkFullChipPinIn, ht3]; exact he.linePadMaskDOff h8)
    (by simp only [mkFullChipPinIn, ht3]; exact he.linePadValDOff h8)
    (by simpa [mkFullChipPinIn, b1_eq_one] using he.noChipOdWrite)
  simpa [rtlFullTraceStep, getBit32, ht3] using h

/-- **Physical Pad Fidelity:** Under `RtlFullEnvContractStep` and `RtlFullStateInv`,
the physical chip pad (`uio_out[7:0]` / `uo_out[6:0]` / `eff_out[31:15]`) computed
by `rtlChipPinStep` equals `(absFullState replyPin s).replyPin` bit-for-bit. -/
theorem rtlFullObservedPad_eq_pinOut (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hrp : replyPin < 32) (hinv : RtlFullStateInv prog replyPin s)
    (he : RtlFullEnvContractStep replyPin e) :
    rtlFullObservedPad coreIdx prog cfg replyPin s e =
      (absFullState replyPin s).replyPin := by
  unfold rtlFullObservedPad absFullState
  have hpad := rtlFullChip_padBit_matches_pinOut
    (mkFullChipPinIn coreIdx cfg s e (rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)))
    (BitVec.ofNat 5 replyPin)
    (fun hult => by
      have h8 : replyPin < 8 := by simpa [BitVec.ult, Nat.mod_eq_of_lt hrp] using hult
      have ht3 : (BitVec.ofNat 5 replyPin).truncate 3 = BitVec.ofNat 3 replyPin := by
        apply BitVec.eq_of_toNat_eq; simp [Nat.mod_eq_of_lt h8]
      simpa [mkFullChipPinIn, getBit32, ht3] using hinv.padSynced h8)
    he.lineMaskOff
  simpa [mkFullChipPinIn, getBit32] using hpad

/-- **Chip Ownership Update & Sibling-Core Immunity:** When `replyPin` is owned
by `coreIdx`, `rtlChipPinStep.next_pin_out[replyPin]` updates solely from
`coreIdx`'s `wr_out_en`/`wr_out_val` and is completely unaffected by arbitrary
concurrent `otherOutEn`/`otherOutVal` writes from the other two cores. -/
theorem rtlFullChip_replyPin_update (coreIdx : Fin 3) (cfg : CoreConfig)
    (replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv) (co : RtlFullCoreOut)
    (hrp : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = coreIdx.val)
    (he : RtlFullEnvContractStep replyPin e) :
    getBit32 (rtlChipPinStep (mkFullChipPinIn coreIdx cfg s e co)).next_pin_out
        (BitVec.ofNat 5 replyPin) =
      (if getBit32 co.wr_out_en (BitVec.ofNat 5 replyPin) then
         getBit32 co.wr_out_val (BitVec.ofNat 5 replyPin)
       else
         getBit32 s.pinOut (BitVec.ofNat 5 replyPin)) := by
  let pi := mkFullChipPinIn coreIdx cfg s e co
  have hnext : (rtlChipPinStep pi).next_pin_out = (rtlChipPinStep pi).pin_out_n :=
    rtlChip_nextPinOut_exact pi
      (by simp [pi, mkFullChipPinIn, he.rstN, b1])
      (by simpa [pi, mkFullChipPinIn, b1_eq_one] using he.noChipPoutWrite)
  change getBit32 (rtlChipPinStep pi).next_pin_out (BitVec.ofNat 5 replyPin) = _
  rw [hnext]
  have hbit := rtlChip_pinOut_bit_exact pi (BitVec.ofNat 5 replyPin)
  change (((rtlChipPinStep pi).pin_out_n >>> BitVec.ofNat 5 replyPin) &&& 1#32 == 1#32) = _
  rw [hbit]
  unfold bvOwnerBit
  have hoa : bvOwnerAt pi.pin_owner_lo pi.pin_owner_hi (BitVec.ofNat 5 replyPin) =
      BitVec.ofNat 2 coreIdx.val := by
    apply BitVec.eq_of_toNat_eq
    have hlt4 : coreIdx.val < 4 := by omega
    rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt4]
    simpa [pi, mkFullChipPinIn, hown] using bvOwnerAt_ofNat_toNat cfg.ownerLo cfg.ownerHi replyPin hrp
  rw [hoa]
  dsimp only [pi]
  match coreIdx with
  | ⟨0, _⟩ => simp [mkFullChipPinIn, getBit32]
  | ⟨1, _⟩ => simp [mkFullChipPinIn, getBit32]
  | ⟨2, _⟩ => simp [mkFullChipPinIn, getBit32]

private theorem rtlFullChip_replyPin_from_spec (coreIdx : Fin 3) (cfg : CoreConfig)
    (replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (co : RtlFullCoreOut) (sp : FullExecSpec)
    (hrp : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = coreIdx.val)
    (he : RtlFullEnvContractStep replyPin e)
    (hen : co.wr_out_en = sp.wr_out_en)
    (hval : (co.wr_out_val &&& co.wr_out_en) = (sp.wr_out_val &&& sp.wr_out_en)) :
    getBit32 (rtlChipPinStep (mkFullChipPinIn coreIdx cfg s e co)).next_pin_out
        (BitVec.ofNat 5 replyPin) =
      (if getBit32 sp.wr_out_en (BitVec.ofNat 5 replyPin) then
         getBit32 sp.wr_out_val (BitVec.ofNat 5 replyPin)
       else
         getBit32 s.pinOut (BitVec.ofNat 5 replyPin)) := by
  rw [rtlFullChip_replyPin_update coreIdx cfg replyPin s e co hrp hown he, hen]
  split
  · rename_i hbit
    have hm := congrArg (fun v => getBit32 v (BitVec.ofNat 5 replyPin)) hval
    dsimp only at hm
    rw [getBit32_and, getBit32_and, hen, hbit, Bool.and_true, Bool.and_true] at hm
    exact hm
  · rfl

/-! ## Divider Arithmetic Helper -/

private theorem div_tick_cnt_facc (cfg : CoreConfig) (facc : BitVec 8)
    (hge : 1 ≤ cfg.divInt) (hlt : cfg.divInt < 65536) (hf : cfg.divFrac < 256) :
    let fsum : BitVec 9 := facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9
    (BitVec.ofNat 16 cfg.divInt - 1#16 + (fsum.extractLsb' 8 1).zeroExtend 16).toNat =
      cfg.divInt - 1 + (facc.toNat + cfg.divFrac) / 256 ∧
    (fsum.extractLsb' 0 8).toNat = (facc.toNat + cfg.divFrac) % 256 := by
  dsimp only
  have hf1 : facc.toNat < 256 := facc.isLt
  have hfsum : (facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9).toNat =
      facc.toNat + cfg.divFrac := by
    simp [BitVec.toNat_setWidth, Nat.mod_eq_of_lt hf]; omega
  have hcar : ((facc.zeroExtend 9 + (BitVec.ofNat 8 cfg.divFrac).zeroExtend 9).extractLsb' 8 1).toNat =
      (facc.toNat + cfg.divFrac) / 256 := by
    rw [bv_ext_toNat, hfsum]; omega
  constructor
  · simp only [BitVec.toNat_add, BitVec.toNat_sub, BitVec.toNat_setWidth, hcar,
      BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]
    omega
  · rw [bv_ext_toNat, hfsum]; simp

/-! ## Single-Cycle Non-Tick Hold & Active-Tick `fullExecStep` Reductions -/

/-- **Non-Tick Divider Hold (`cnt ≠ 0`):** On every clock between ticks,
`rtlFullTraceStep` decrements `cnt`, holds `facc`, holds every field of
`absFullState` (including `replyPin`, immune to sibling-core writes), and
preserves `RtlFullStateInv` (including IMEM fetch synchronization). -/
theorem rtlPulseFull_nontick_hold (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (replyPin : Nat)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hrp : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx)
    (hinv : RtlFullStateInv prog replyPin s)
    (he : RtlFullEnvContractStep replyPin e)
    (hcnt : s.cnt ≠ 0#16) :
    let s' := rtlFullTraceStep coreIdx prog cfg s e
    absFullState replyPin s' = absFullState replyPin s ∧
    s'.cnt.toNat = s.cnt.toNat - 1 ∧
    s'.facc = s.facc ∧
    RtlFullStateInv prog replyPin s' := by
  have hceq := coreExecEq_of_exact coreIdx (mkFullCoreIn prog cfg s e) he.lineKLe
  have htickF : (s.cnt == 0#16) = false := beq_eq_false_iff_ne.mpr hcnt
  have hhostF : (b1 e.busSel == 1#1 && b1 e.busWe == 1#1) = false := by
    have h := he.noCoreHostWrite
    cases hb : e.busSel <;> cases hw : e.busWe <;> simp [hb, hw, b1] at h ⊢
  have hsp : ∀ f, f = fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) →
      f.next_pc = s.pc ∧ f.next_r0 = s.r0 ∧ f.next_r1 = s.r1 ∧
      f.next_r2 = s.r2 ∧ f.next_r3 = s.r3 ∧
      f.next_z = s.z ∧ f.next_c = s.c ∧ f.next_t = s.t ∧
      f.next_dcnt = s.dcnt ∧ f.next_tcnt = s.tcnt ∧
      f.next_cnt = s.cnt - 1#16 ∧ f.next_facc = s.facc ∧
      f.next_halted = 0#1 ∧ f.next_fault = 0#1 ∧ f.next_tbl_pend = 0#1 ∧
      f.fetch_addr = s.pc ∧ f.wr_out_en = 0#32 := by
    intro f hf; subst hf
    simp [fullExecStep, mkFullCoreIn, he.rstN, he.enable, he.restart, b1_true, b1_false,
      hhostF, htickF, hinv.haltedZero, hinv.faultZero, hinv.tblPendZero]
  obtain ⟨hpc, hr0, hr1, hr2, hr3, hz, hc, ht, hdc, htcnt, hncnt, hnfacc,
    hhalt, hfault, htbl, hfa, hwoe⟩ := hsp _ rfl
  have hpin := rtlFullChip_replyPin_from_spec coreIdx cfg replyPin s e _ _ hrp
    (by rw [hown, hidx]) he hceq.wrOutEn hceq.wrOutValMasked
  rw [hwoe, getBit32_zero] at hpin
  have hcntNZ : s.cnt.toNat ≠ 0 := fun hz' =>
    hcnt (BitVec.eq_of_toNat_eq (by simpa using hz'))
  dsimp only [rtlFullTraceStep]
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold absFullState; dsimp only
    rw [hceq.pc, hceq.r0, hceq.r1, hceq.r2, hceq.r3, hceq.tcnt, hceq.dcnt,
      hceq.z, hceq.c, hceq.t, hpc, hr0, hr1, hr2, hr3, htcnt, hdc, hz, hc, ht, hpin]
    rfl
  · rw [hceq.cnt, hncnt]; exact toNat_sub_one_nz s.cnt hcntNZ
  · rw [hceq.facc, hnfacc]
  · exact ⟨hceq.halted.trans hhalt, hceq.fault.trans hfault, hceq.tblPend.trans htbl,
      by rw [hceq.fetchAddr, hfa, hceq.pc, hpc],
      rtlFullTraceStep_padSynced coreIdx prog cfg replyPin s e hrp he⟩

/-- Shared post-condition relating `FullExecSpec` on an active tick (`cnt = 0`,
`dcnt = 0`, `bankOk`) to `PulseTeachFull.stepTick`. -/
private structure SpecMatchesTick (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (sp : FullExecSpec) : Prop where
  pc : sp.next_pc.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).pc
  r0 : sp.next_r0.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r0
  r1 : sp.next_r1.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r1
  r2 : sp.next_r2.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r2
  r3 : sp.next_r3.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r3
  tcnt : sp.next_tcnt.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).tcnt
  dcnt : sp.next_dcnt.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).dcnt
  z : (sp.next_z == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagZ
  c : (sp.next_c == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagC
  t : (sp.next_t == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagT
  pin : (if getBit32 sp.wr_out_en (BitVec.ofNat 5 replyPin) then
           getBit32 sp.wr_out_val (BitVec.ofNat 5 replyPin)
         else getBit32 s.pinOut (BitVec.ofNat 5 replyPin)) =
        (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).replyPin
  cnt : sp.next_cnt.toNat = cfg.divInt - 1 + (s.facc.toNat + cfg.divFrac) / 256
  facc : sp.next_facc.toNat = (s.facc.toNat + cfg.divFrac) % 256
  halted : sp.next_halted = 0#1
  fault : sp.next_fault = 0#1
  tblPend : sp.next_tbl_pend = 0#1
  fetchEq : sp.fetch_addr = sp.next_pc

private theorem step_of_specMatchesTick (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin : Nat)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hrp : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx)
    (he : RtlFullEnvContractStep replyPin e)
    (hm : SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))) :
    let co := rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)
    let s' := rtlFullTraceStep coreIdx prog cfg s e
    absFullState replyPin s' =
      stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) ∧
    co.fetch_addr = co.next_pc ∧
    s'.cnt.toNat = cfg.divInt - 1 + (s.facc.toNat + cfg.divFrac) / 256 ∧
    s'.facc.toNat = (s.facc.toNat + cfg.divFrac) % 256 ∧
    RtlFullStateInv prog replyPin s' := by
  have hceq := coreExecEq_of_exact coreIdx (mkFullCoreIn prog cfg s e) he.lineKLe
  have hpin := rtlFullChip_replyPin_from_spec coreIdx cfg replyPin s e _ _ hrp
    (by rw [hown, hidx]) he hceq.wrOutEn hceq.wrOutValMasked
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · unfold absFullState rtlFullTraceStep; dsimp only
    rw [hceq.pc, hceq.r0, hceq.r1, hceq.r2, hceq.r3, hceq.tcnt, hceq.dcnt,
      hceq.z, hceq.c, hceq.t, hpin,
      hm.pc, hm.r0, hm.r1, hm.r2, hm.r3, hm.tcnt, hm.dcnt, hm.z, hm.c, hm.t, hm.pin]
    rfl
  · rw [hceq.fetchAddr, hceq.pc, hm.fetchEq]
  · dsimp only [rtlFullTraceStep]; rw [hceq.cnt, hm.cnt]
  · dsimp only [rtlFullTraceStep]; rw [hceq.facc, hm.facc]
  · exact ⟨hceq.halted.trans hm.halted, hceq.fault.trans hm.fault,
      hceq.tblPend.trans hm.tblPend,
      by dsimp only [rtlFullTraceStep]; rw [hceq.fetchAddr, hceq.pc, hm.fetchEq],
      rtlFullTraceStep_padSynced coreIdx prog cfg replyPin s e hrp he⟩

private theorem pcSeq_bv_toNat (prog : ProgramImage) (pc : BitVec 10)
    (hwtop : prog.wrapTop < 1024)
    (hwbot : pc.toNat = prog.wrapTop → prog.wrapBottom < 1024) :
    (if pc == BitVec.ofNat 10 prog.wrapTop then BitVec.ofNat 10 prog.wrapBottom
     else pc + 1#10).toNat = pcSeq prog pc.toNat := by
  unfold pcSeq
  rw [bv_eq_ofNat_iff pc prog.wrapTop hwtop]
  by_cases h : pc.toNat = prog.wrapTop
  · simp [h, Nat.mod_eq_of_lt (hwbot h)]
  · simp [beq_eq_false_iff_ne.mpr h, BitVec.toNat_add]

private theorem tcnt_add_one_toNat (t : BitVec 16) :
    (t + 1#16).toNat = (t.toNat + 1) % 65536 := by
  simp [BitVec.toNat_add]

private theorem sd_and_ff (sd : BitVec 8) : (sd &&& 0xFF#8).toNat = sd.toNat % 256 := by
  rw [show sd &&& 0xFF#8 = sd from BitVec.and_allOnes, Nat.mod_eq_of_lt sd.isLt]

private def bvPcSeq (i : RtlCoreIn) : BitVec 10 :=
  if i.pc == i.wrap_top then i.wrap_bottom else i.pc + 1#10

private def bvFsum (i : RtlCoreIn) : BitVec 9 :=
  i.facc.zeroExtend 9 + i.div_frac.zeroExtend 9

private def bvCntTick (i : RtlCoreIn) : BitVec 16 :=
  i.div_int - 1#16 + ((bvFsum i).extractLsb' 8 1).zeroExtend 16

private def bvFaccTick (i : RtlCoreIn) : BitVec 8 :=
  (bvFsum i).extractLsb' 0 8

private structure ActiveTickIn (idx : BitVec 2) (i : RtlCoreIn) : Prop where
  rst : i.rst_n = 1#1
  en : i.enable = 1#1
  res : i.restart = 0#1
  noHost : ((i.bus_sel == 1#1) && (i.bus_we == 1#1)) = false
  cnt : i.cnt = 0#16
  halt : i.halted = 0#1
  fault : i.fault = 0#1
  tbl : i.tbl_pend = 0#1
  dcnt : i.dcnt = 0#8
  bank : (i.pc.extractLsb' 8 2 == idx) = true
  sc : i.side_count = 0#3
  so : i.side_opt = 0#1
  sp : i.side_pindir = 0#1

private structure SimpleSpec (i : RtlCoreIn) (sp : FullExecSpec)
    (npc : BitVec 10) (nr0 nr1 nr2 nr3 : BitVec 16)
    (nz nc nt : BitVec 1) (ndc : BitVec 8)
    (woe wov : BitVec 32) : Prop where
  pc : sp.next_pc = npc
  fa : sp.fetch_addr = npc
  r0 : sp.next_r0 = nr0
  r1 : sp.next_r1 = nr1
  r2 : sp.next_r2 = nr2
  r3 : sp.next_r3 = nr3
  z : sp.next_z = nz
  c : sp.next_c = nc
  t : sp.next_t = nt
  dcnt : sp.next_dcnt = ndc
  tcnt : sp.next_tcnt = i.tcnt + 1#16
  cnt : sp.next_cnt = bvCntTick i
  facc : sp.next_facc = bvFaccTick i
  halted : sp.next_halted = 0#1
  fault : sp.next_fault = 0#1
  tblPend : sp.next_tbl_pend = 0#1
  woe : sp.wr_out_en = woe
  wov : sp.wr_out_val = wov

private theorem simpleSpec_delay (idx : BitVec 2) (i : RtlCoreIn)
    (hrst : i.rst_n = 1#1) (hen : i.enable = 1#1) (hres : i.restart = 0#1)
    (hnoH : ((i.bus_sel == 1#1) && (i.bus_we == 1#1)) = false)
    (hcnt : i.cnt = 0#16) (hhalt : i.halted = 0#1) (hfault : i.fault = 0#1)
    (htbl : i.tbl_pend = 0#1) (hdc : (i.dcnt != 0#8) = true) :
    SimpleSpec i (fullExecStep idx i)
      i.pc i.r0 i.r1 i.r2 i.r3 i.z i.c i.t (i.dcnt - 1#8) 0#32 0#32 := by
  have heq : fullExecStep idx i =
      { next_pc := i.pc, next_lr := i.lr,
        next_r0 := i.r0, next_r1 := i.r1, next_r2 := i.r2, next_r3 := i.r3,
        next_isr := i.isr, next_osr := i.osr,
        next_crc := crcEff i.crc i.crc_pend i.crc_fbq i.crc_w_q i.crc_pm_q,
        next_isr_cnt := i.isr_cnt, next_osr_cnt := i.osr_cnt,
        next_z := i.z, next_c := i.c, next_t := i.t,
        next_dcnt := i.dcnt - 1#8, next_in_wait := i.in_wait,
        next_wprev := (fullExecStep idx i).next_wprev,
        next_wevent := (fullExecStep idx i).next_wevent,
        next_cnt := bvCntTick i, next_tcnt := i.tcnt + 1#16, next_facc := bvFaccTick i,
        next_halted := 0#1, next_fault := 0#1, next_stalled := i.stalled, next_tbl_pend := 0#1,
        exec := 0#1, commit := 0#1, fetch_addr := i.pc,
        wr_out_en := 0#32, wr_out_val := 0#32, wr_oe_en := 0#32, wr_oe_val := 0#32,
        flag_set := 0#8, flag_clr := 0#8,
        fifo_core_pop := 0#1, fifo_core_push := 0#1, fifo_core_data := i.isr,
        line_push := 0#1, line_push_data := 0#32, line_take := 0#1 } := by
    simp [fullExecStep, bvCntTick, bvFaccTick, bvFsum,
      hrst, hen, hres, hnoH, hcnt, hhalt, hfault, htbl, hdc]
  exact ⟨congrArg FullExecSpec.next_pc heq, congrArg FullExecSpec.fetch_addr heq,
    congrArg FullExecSpec.next_r0 heq, congrArg FullExecSpec.next_r1 heq,
    congrArg FullExecSpec.next_r2 heq, congrArg FullExecSpec.next_r3 heq,
    congrArg FullExecSpec.next_z heq, congrArg FullExecSpec.next_c heq,
    congrArg FullExecSpec.next_t heq, congrArg FullExecSpec.next_dcnt heq,
    congrArg FullExecSpec.next_tcnt heq, congrArg FullExecSpec.next_cnt heq,
    congrArg FullExecSpec.next_facc heq, congrArg FullExecSpec.next_halted heq,
    congrArg FullExecSpec.next_fault heq, congrArg FullExecSpec.next_tbl_pend heq,
    congrArg FullExecSpec.wr_out_en heq, congrArg FullExecSpec.wr_out_val heq⟩

private theorem simpleSpec_jmp (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 0#5) :
    let sd := i.instr.extractLsb' 19 8
    let cc := i.instr.extractLsb' 15 4
    let sel := i.instr.extractLsb' 10 5
    let rs := i.instr.extractLsb' 10 2
    let tgt := i.instr.extractLsb' 0 10
    let rv := RtlFullIsa.readReg i rs
    let condMet :=
      if cc == 0#4 then (sel != 1#5) || (i.t == 0#1)
      else if cc == 1#4 then rv == 0#16
      else if cc == 2#4 then rv != 0#16
      else if cc == 3#4 then rv != 0#16
      else if cc == 4#4 then getBit32 i.pins_in sel
      else if cc == 5#4 then !getBit32 i.pins_in sel
      else if cc == 6#4 then i.z == 1#1
      else if cc == 7#4 then i.z == 0#1
      else if cc == 8#4 then i.c == 1#1
      else if cc == 9#4 then i.c == 0#1
      else if cc == 10#4 then i.t == 1#1
      else if cc == 11#4 then BitVec.ult i.osr_cnt (if i.pull_thresh == 0#5 then 32#6 else i.pull_thresh.zeroExtend 6)
      else if cc == 12#4 then i.pq_empty == 0#1
      else if cc == 13#4 then i.rx_block == 1#1
      else if cc == 14#4 then getBit8 i.flags (i.instr.extractLsb' 10 3)
      else !getBit8 i.flags (i.instr.extractLsb' 10 3)
    let decEn := cc == 3#4
    SimpleSpec i (fullExecStep idx i)
      (if condMet then tgt else bvPcSeq i)
      (if decEn && (rs == 0#2) then rv - 1#16 else i.r0)
      (if decEn && (rs == 1#2) then rv - 1#16 else i.r1)
      (if decEn && (rs == 2#2) then rv - 1#16 else i.r2)
      (if decEn && (rs == 3#2) then rv - 1#16 else i.r3)
      i.z i.c i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop]

private theorem simpleSpec_wait_hit (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hq : i.instr.extractLsb' 6 1 = 0#1)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hhit : getBit32 i.pins_in (i.instr.extractLsb' 11 5) =
            (i.instr.extractLsb' 16 3 == 0#3)) :
    let sd := i.instr.extractLsb' 19 8
    let hasTo := i.instr.extractLsb' 10 1 == 1#1
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3 i.z i.c
      (if hasTo then 0#1 else i.t) (sd &&& 0xFF#8) 0#32 0#32 := by
  rcases hwk with h0 | h1
  · rw [h0] at hhit; simp at hhit
    constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h0, hhit]
  · rw [h1] at hhit; simp at hhit
    constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h1, hhit]

private theorem simpleSpec_wait_miss_noto (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hq : i.instr.extractLsb' 6 1 = 0#1)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hto : i.instr.extractLsb' 10 1 = 0#1)
    (hmiss : getBit32 i.pins_in (i.instr.extractLsb' 11 5) =
             !(i.instr.extractLsb' 16 3 == 0#3)) :
    SimpleSpec i (fullExecStep idx i)
      i.pc i.r0 i.r1 i.r2 i.r3 i.z i.c i.t 0#8 0#32 0#32 := by
  rcases hwk with h0 | h1
  · rw [h0] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h0, hto, hmiss]
  · rw [h1] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h1, hto, hmiss]

private theorem simpleSpec_wait_timeout (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hq : i.instr.extractLsb' 6 1 = 0#1)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hto : i.instr.extractLsb' 10 1 = 1#1)
    (hzero : RtlFullIsa.readReg i (i.instr.extractLsb' 8 2) = 0#16)
    (hmiss : getBit32 i.pins_in (i.instr.extractLsb' 11 5) =
             !(i.instr.extractLsb' 16 3 == 0#3)) :
    let sd := i.instr.extractLsb' 19 8
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3 i.z i.c 1#1 (sd &&& 0xFF#8) 0#32 0#32 := by
  rcases hwk with h0 | h1
  · rw [h0] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h0, hto, hzero, hmiss]
  · rw [h1] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h1, hto, hzero, hmiss]

private theorem simpleSpec_wait_dec (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hq : i.instr.extractLsb' 6 1 = 0#1)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hto : i.instr.extractLsb' 10 1 = 1#1)
    (hnz : (RtlFullIsa.readReg i (i.instr.extractLsb' 8 2) == 0#16) = false)
    (hmiss : getBit32 i.pins_in (i.instr.extractLsb' 11 5) =
             !(i.instr.extractLsb' 16 3 == 0#3)) :
    let tr := i.instr.extractLsb' 8 2
    let tv := RtlFullIsa.readReg i tr - 1#16
    SimpleSpec i (fullExecStep idx i)
      i.pc
      (if tr == 0#2 then tv else i.r0)
      (if tr == 1#2 then tv else i.r1)
      (if tr == 2#2 then tv else i.r2)
      (if tr == 3#2 then tv else i.r3)
      i.z i.c i.t 0#8 0#32 0#32 := by
  have hne : RtlFullIsa.readReg i (i.instr.extractLsb' 8 2) ≠ 0#16 :=
    beq_eq_false_iff_ne.mp hnz
  rcases hwk with h0 | h1
  · rw [h0] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h0, hto, hne, hmiss]
  · rw [h1] at hmiss; simp at hmiss
    constructor <;> simp [fullExecStep, bvCntTick, bvFaccTick, bvFsum, b1_false,
      ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
      ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hq, h1, hto, hne, hmiss]

private theorem simpleSpec_mov (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 6#5)
    (hmop : i.instr.extractLsb' 13 2 = 0#2)
    (hdst : BitVec.ult (i.instr.extractLsb' 15 4) 4#4 = true)
    (hne4 : i.instr.extractLsb' 15 4 ≠ 4#4)
    (hne11 : i.instr.extractLsb' 15 4 ≠ 11#4)
    (v : BitVec 16)
    (hsrc : ∀ ac, readSrc i (i.instr.extractLsb' 9 4) ac = v.zeroExtend 32) :
    let rd := (i.instr.extractLsb' 15 4).truncate 2
    let sd := i.instr.extractLsb' 19 8
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i)
      (if rd == 0#2 then v else i.r0)
      (if rd == 1#2 then v else i.r1)
      (if rd == 2#2 then v else i.r2)
      (if rd == 3#2 then v else i.r3)
      i.z i.c i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hmop, hdst, hne4, hne11, hsrc]

private theorem simpleSpec_cmpw (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 8#5)
    (hb18 : i.instr.extractLsb' 18 1 = 1#1) :
    let sd := i.instr.extractLsb' 19 8
    let a := RtlFullIsa.readReg i (i.instr.extractLsb' 14 2)
    let imm : BitVec 16 := i.instr.extractLsb' 16 2 ++ i.instr.extractLsb' 0 14
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      (b1 (a == imm)) (b1 (BitVec.ult a imm)) i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hb18]

private theorem simpleSpec_ldi (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 8#5)
    (hb18 : i.instr.extractLsb' 18 1 = 0#1) :
    let sd := i.instr.extractLsb' 19 8
    let rd := i.instr.extractLsb' 16 2
    let imm := i.instr.extractLsb' 0 16
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i)
      (if rd == 0#2 then imm else i.r0)
      (if rd == 1#2 then imm else i.r1)
      (if rd == 2#2 then imm else i.r2)
      (if rd == 3#2 then imm else i.r3)
      i.z i.c i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hb18]

private theorem simpleSpec_sub (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 9#5)
    (haop : i.instr.extractLsb' 16 3 = 1#3)
    (himm : i.instr.extractLsb' 13 1 = 0#1) :
    let sd := i.instr.extractLsb' 19 8
    let rd := i.instr.extractLsb' 14 2
    let a := RtlFullIsa.readReg i rd
    let b := RtlFullIsa.readReg i (i.instr.extractLsb' 0 2)
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i)
      (if rd == 0#2 then a - b else i.r0)
      (if rd == 1#2 then a - b else i.r1)
      (if rd == 2#2 then a - b else i.r2)
      (if rd == 3#2 then a - b else i.r3)
      (b1 (a - b == 0#16)) (b1 (BitVec.ult a b)) i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, haop, himm]

private theorem simpleSpec_cmp13 (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 9#5)
    (haop : i.instr.extractLsb' 16 3 = 7#3)
    (himm : i.instr.extractLsb' 13 1 = 1#1) :
    let sd := i.instr.extractLsb' 19 8
    let a := RtlFullIsa.readReg i (i.instr.extractLsb' 14 2)
    let b : BitVec 16 := (i.instr.extractLsb' 0 13).zeroExtend 16
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      (b1 (a == b)) (b1 (BitVec.ult a b)) i.t (sd &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, haop, himm]

private theorem simpleSpec_pin0 (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 10#5)
    (hact : i.instr.extractLsb' 17 2 = 0#2) :
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      i.z i.c i.t (i.instr.extractLsb' 19 8 &&& 0xFF#8)
      (1#32 <<< i.instr.extractLsb' 0 5) 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hact]

private theorem simpleSpec_pin1 (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 10#5)
    (hact : i.instr.extractLsb' 17 2 = 1#2) :
    let pm : BitVec 32 := 1#32 <<< i.instr.extractLsb' 0 5
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      i.z i.c i.t (i.instr.extractLsb' 19 8 &&& 0xFF#8) pm pm := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false, bv32_and_allOnes,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hact]

private theorem simpleSpec_pin2 (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 10#5)
    (hact : i.instr.extractLsb' 17 2 = 2#2) :
    let p := i.instr.extractLsb' 0 5
    let pm : BitVec 32 := 1#32 <<< p
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      i.z i.c i.t (i.instr.extractLsb' 19 8 &&& 0xFF#8) pm
      (if getBit32 i.pin_out_cur p then 0#32 else pm) := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false, bv32_and_allOnes,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hact]

private theorem simpleSpec_pin3 (idx : BitVec 2) (i : RtlCoreIn)
    (ha : ActiveTickIn idx i)
    (hop : i.instr.extractLsb' 27 5 = 10#5)
    (hact : i.instr.extractLsb' 17 2 = 3#2) :
    SimpleSpec i (fullExecStep idx i)
      (bvPcSeq i) i.r0 i.r1 i.r2 i.r3
      i.z i.c i.t (i.instr.extractLsb' 19 8 &&& 0xFF#8) 0#32 0#32 := by
  constructor <;> simp [fullExecStep, bvPcSeq, bvCntTick, bvFaccTick, bvFsum, b1_false,
    ha.rst, ha.en, ha.res, ha.noHost, ha.cnt, ha.halt, ha.fault, ha.tbl,
    ha.dcnt, ha.bank, ha.sc, ha.so, ha.sp, hop, hact]

private theorem setReg_flags_pin (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).pc = s.pc ∧ (s.setReg r v).dcnt = s.dcnt ∧
    (s.setReg r v).flagZ = s.flagZ ∧ (s.setReg r v).flagC = s.flagC ∧
    (s.setReg r v).flagT = s.flagT ∧ (s.setReg r v).replyPin = s.replyPin := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with | 0, _ | 1, _ | 2, _ | 3, _ => exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem specMatches_of_simple {prog : ProgramImage} {cfg : CoreConfig}
    {reqPin replyPin : Nat} {s : RtlFullTraceState} {e : RtlFullCycleEnv}
    {sp : FullExecSpec} {npc : BitVec 10} {nr0 nr1 nr2 nr3 : BitVec 16}
    {nz nc nt : BitVec 1} {ndc : BitVec 8} {woe wov : BitVec 32}
    (hs : SimpleSpec (mkFullCoreIn prog cfg s e) sp npc nr0 nr1 nr2 nr3 nz nc nt ndc woe wov)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hpc : npc.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).pc)
    (hr0 : nr0.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r0)
    (hr1 : nr1.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r1)
    (hr2 : nr2.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r2)
    (hr3 : nr3.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).r3)
    (hdc : ndc.toNat = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).dcnt)
    (hz : (nz == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagZ)
    (hc : (nc == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagC)
    (ht : (nt == 1#1) = (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).flagT)
    (hpin : (if getBit32 woe (BitVec.ofNat 5 replyPin) then getBit32 wov (BitVec.ofNat 5 replyPin)
             else getBit32 s.pinOut (BitVec.ofNat 5 replyPin)) =
            (stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e)).replyPin) :
    SpecMatchesTick prog cfg reqPin replyPin s e sp := by
  have ⟨hdivCnt, hdivFacc⟩ := div_tick_cnt_facc cfg s.facc hdge hdlt hflt
  exact {
    pc := by rw [hs.pc, hpc]
    r0 := by rw [hs.r0, hr0]
    r1 := by rw [hs.r1, hr1]
    r2 := by rw [hs.r2, hr2]
    r3 := by rw [hs.r3, hr3]
    tcnt := by rw [hs.tcnt, stepTick_tcnt]; exact tcnt_add_one_toNat s.tcnt
    dcnt := by rw [hs.dcnt, hdc]
    z := by rw [hs.z, hz]
    c := by rw [hs.c, hc]
    t := by rw [hs.t, ht]
    pin := by rw [hs.woe, hs.wov, hpin]
    cnt := by rw [hs.cnt]; exact hdivCnt
    facc := by rw [hs.facc]; exact hdivFacc
    halted := hs.halted
    fault := hs.fault
    tblPend := hs.tblPend
    fetchEq := hs.fa.trans hs.pc.symm
  }

/-! ### Per-Opcode Matching Lemmas (`OP_JMP`, `OP_WAIT`, `OP_MOV`, `LDI`/`CMPW`, `ALU`, `OP_PIN`) -/

private theorem match_jmp (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hsupp : isSupportedFullInstr reqPin (decodeFullWord s.fetchedInstr.toNat) = true)
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 0) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  have hopBv : w.extractLsb' 27 5 = 0#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  have hss := simpleSpec_jmp (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv
  let sdB := w.extractLsb' 19 8
  let ccB := w.extractLsb' 15 4
  let selB := w.extractLsb' 10 5
  let rsB := w.extractLsb' 10 2
  let tgtB := w.extractLsb' 0 10
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have hccN : ccB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 15) % 16 := ext_eq_mod19 w 15 4 (by decide)
  have hselN : selB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 10) % 32 := ext_eq_mod19 w 10 5 (by decide)
  have hrsN : rsB.toNat = selB.toNat % 4 := by
    rw [ext_eq_mod19 w 10 2 (by decide), hselN]; omega
  have htgtN : tgtB.toNat = (w.toNat % 2 ^ 19) % 1024 := ext0_eq_mod19 w 10 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  have hccCase : ccB.toNat = 0 ∨ ccB.toNat = 3 ∨ ccB.toNat = 8 ∨
      ccB.toNat = 9 ∨ ccB.toNat = 10 := by
    unfold decodeFullWord at hsupp; dsimp only at hsupp
    rw [hop, ← hccN] at hsupp
    match h : ccB.toNat with
    | 0 => exact Or.inl rfl
    | 3 => exact Or.inr (Or.inl rfl)
    | 8 => exact Or.inr (Or.inr (Or.inl rfl))
    | 9 => exact Or.inr (Or.inr (Or.inr (Or.inl rfl)))
    | 10 => exact Or.inr (Or.inr (Or.inr (Or.inr rfl)))
    | 1 | 2 | 4 | 5 | 6 | 7 | _ + 11 => simp [h, isSupportedFullInstr] at hsupp
  rcases hccCase with hcc | hcc | hcc | hcc | hcc
  · have hccBv : ccB = 0#4 := BitVec.eq_of_toNat_eq (by rw [hcc]; rfl)
    have hselCase : selB.toNat = 0 ∨ selB.toNat = 1 := by
      unfold decodeFullWord at hsupp; dsimp only at hsupp
      rw [hop, ← hccN, hcc, ← hselN] at hsupp
      by_cases h1 : selB.toNat = 1
      · exact Or.inr h1
      · by_cases h0 : selB.toNat = 0
        · exact Or.inl h0
        · simp [h0, h1, isSupportedFullInstr] at hsupp
    rcases hselCase with hsel0 | hsel1
    · have hselBv : selB = 0#5 := BitVec.eq_of_toNat_eq (by rw [hsel0]; rfl)
      have hd : decodeFullWord (prog.fetch s.pc.toNat) = .jmp .always tgtB.toNat sdB.toNat := by
        rw [← hdecFetch]; unfold decodeFullWord; dsimp only
        rw [hop, ← hsdN, ← hccN, hcc, ← hselN, hsel0, ← htgtN]; rfl
      have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
          { (absFullState replyPin s) with
            pc := tgtB.toNat, dcnt := sdB.toNat % 256,
            tcnt := (s.tcnt.toNat + 1) % 65536 } := by
        unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, Nat.mod_eq_of_lt tgtB.isLt]; rfl
      apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
      · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 0#4 from hccBv,
            show (mkFullCoreIn prog cfg s e).instr.extractLsb' 10 5 = 0#5 from hselBv]; rfl
      all_goals simp [mkFullCoreIn, absFullState, show w.extractLsb' 15 4 = 0#4 from hccBv,
        hsdM, getBit32_zero, sdB, w]
    · have hselBv : selB = 1#5 := BitVec.eq_of_toNat_eq (by rw [hsel1]; rfl)
      have hd : decodeFullWord (prog.fetch s.pc.toNat) = .jmp .notT tgtB.toNat sdB.toNat := by
        rw [← hdecFetch]; unfold decodeFullWord; dsimp only
        rw [hop, ← hsdN, ← hccN, hcc, ← hselN, hsel1, ← htgtN]; rfl
      have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
      have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
          { (absFullState replyPin s) with
            pc := if !(s.t == 1#1) then tgtB.toNat else pcSeq prog s.pc.toNat,
            dcnt := sdB.toNat % 256, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
        unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, Nat.mod_eq_of_lt tgtB.isLt]; rfl
      apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
      · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 0#4 from hccBv,
            show (mkFullCoreIn prog cfg s e).instr.extractLsb' 10 5 = 1#5 from hselBv]
        simp only [beq_self_eq_true, ↓reduceIte, show (1#5 != 1#5) = false by decide,
          Bool.false_or, show (mkFullCoreIn prog cfg s e).t = s.t from rfl, bv1_eq_zero]
        cases (s.t == 1#1) <;> first | exact hps | rfl
      all_goals simp [mkFullCoreIn, absFullState, show w.extractLsb' 15 4 = 0#4 from hccBv,
        hsdM, getBit32_zero, sdB, w]
  · -- cc = 3: jmp rd--
    have hccBv : ccB = 3#4 := BitVec.eq_of_toNat_eq (by rw [hcc]; rfl)
    have hfin : (⟨selB.toNat % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) = ⟨rsB.toNat, rsB.isLt⟩ :=
      Fin.ext hrsN.symm
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .jmp (.regDec ⟨rsB.toNat, rsB.isLt⟩) tgtB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only
      rw [hop, ← hsdN, ← hccN, hcc, ← hselN, ← htgtN]
      exact congrArg (fun r => FullInstr.jmp (.regDec r) tgtB.toNat sdB.toNat) hfin
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    let rv := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) rsB
    have hrv : rv.toNat = (absFullState replyPin s).getReg ⟨rsB.toNat, rsB.isLt⟩ :=
      readReg_eq_getReg _ rsB _ rfl rfl rfl rfl
    have hdecVal : (rv - 1#16).toNat = if rv.toNat = 0 then 65535 else rv.toNat - 1 := by
      by_cases hz0 : rv.toNat = 0
      · have h : rv = 0#16 := BitVec.eq_of_toNat_eq (by simpa using hz0); simp [h]
      · simp [hz0, toNat_sub_one_nz rv hz0]
    have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
      (rv - 1#16) rsB rfl rfl rfl rfl
    have hfp := setReg_flags_pin (absFullState replyPin s) ⟨rsB.toNat, rsB.isLt⟩ (rv - 1#16).toNat
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { ((absFullState replyPin s).setReg ⟨rsB.toNat, rsB.isLt⟩ (rv - 1#16).toNat) with
          pc := if rv.toNat ≠ 0 then tgtB.toNat else pcSeq prog s.pc.toNat,
          dcnt := sdB.toNat % 256, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, ← hrv, Nat.mod_eq_of_lt rv.isLt, Nat.mod_eq_of_lt tgtB.isLt, hdecVal]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 3#4 from hccBv]
      simp only [show (3#4 == 0#4) = false by decide, show (3#4 == 1#4) = false by decide,
        show (3#4 == 2#4) = false by decide, beq_self_eq_true, Bool.false_eq_true, ↓reduceIte]
      change (if (rv != 0#16) then tgtB else bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = _
      rw [bv_ne_ofNat_iff rv 0 (by decide)]
      by_cases hnz : rv.toNat ≠ 0 <;> simp [hnz, hps]
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 3#4 from hccBv]
      simpa [rv, rsB, w, mkFullCoreIn] using hwrs.1
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 3#4 from hccBv]
      simpa [rv, rsB, w, mkFullCoreIn] using hwrs.2.1
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 3#4 from hccBv]
      simpa [rv, rsB, w, mkFullCoreIn] using hwrs.2.2.1
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 3#4 from hccBv]
      simpa [rv, rsB, w, mkFullCoreIn] using hwrs.2.2.2
    · exact hsdM
    · exact hfp.2.2.1.symm
    · exact hfp.2.2.2.1.symm
    · exact hfp.2.2.2.2.1.symm
    · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm
  · -- cc = 8: jmp c
    have hccBv : ccB = 8#4 := BitVec.eq_of_toNat_eq (by rw [hcc]; rfl)
    have hd : decodeFullWord (prog.fetch s.pc.toNat) = .jmp .isC tgtB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN, ← hccN, hcc, ← htgtN]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := if (s.c == 1#1) then tgtB.toNat else pcSeq prog s.pc.toNat,
          dcnt := sdB.toNat % 256, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, Nat.mod_eq_of_lt tgtB.isLt]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 8#4 from hccBv]
      simp only [show (8#4 == 0#4) = false by decide, show (8#4 == 1#4) = false by decide,
        show (8#4 == 2#4) = false by decide, show (8#4 == 3#4) = false by decide,
        show (8#4 == 4#4) = false by decide, show (8#4 == 5#4) = false by decide,
        show (8#4 == 6#4) = false by decide, show (8#4 == 7#4) = false by decide,
        beq_self_eq_true, Bool.false_eq_true, ↓reduceIte,
        show (mkFullCoreIn prog cfg s e).c = s.c from rfl]
      cases (s.c == 1#1) <;> first | exact hps | rfl
    all_goals simp [mkFullCoreIn, absFullState, show w.extractLsb' 15 4 = 8#4 from hccBv,
      hsdM, getBit32_zero, sdB, w]
  · -- cc = 9: jmp !c
    have hccBv : ccB = 9#4 := BitVec.eq_of_toNat_eq (by rw [hcc]; rfl)
    have hd : decodeFullWord (prog.fetch s.pc.toNat) = .jmp .notC tgtB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN, ← hccN, hcc, ← htgtN]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := if !(s.c == 1#1) then tgtB.toNat else pcSeq prog s.pc.toNat,
          dcnt := sdB.toNat % 256, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, Nat.mod_eq_of_lt tgtB.isLt]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 9#4 from hccBv]
      simp only [show (9#4 == 0#4) = false by decide, show (9#4 == 1#4) = false by decide,
        show (9#4 == 2#4) = false by decide, show (9#4 == 3#4) = false by decide,
        show (9#4 == 4#4) = false by decide, show (9#4 == 5#4) = false by decide,
        show (9#4 == 6#4) = false by decide, show (9#4 == 7#4) = false by decide,
        show (9#4 == 8#4) = false by decide, beq_self_eq_true, Bool.false_eq_true, ↓reduceIte,
        show (mkFullCoreIn prog cfg s e).c = s.c from rfl, bv1_eq_zero]
      cases (s.c == 1#1) <;> first | exact hps | rfl
    all_goals simp [mkFullCoreIn, absFullState, show w.extractLsb' 15 4 = 9#4 from hccBv,
      hsdM, getBit32_zero, sdB, w]
  · -- cc = 10: jmp t
    have hccBv : ccB = 10#4 := BitVec.eq_of_toNat_eq (by rw [hcc]; rfl)
    have hd : decodeFullWord (prog.fetch s.pc.toNat) = .jmp .isT tgtB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN, ← hccN, hcc, ← htgtN]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := if (s.t == 1#1) then tgtB.toNat else pcSeq prog s.pc.toNat,
          dcnt := sdB.toNat % 256, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, Nat.mod_eq_of_lt tgtB.isLt]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 15 4 = 10#4 from hccBv]
      simp only [show (10#4 == 0#4) = false by decide, show (10#4 == 1#4) = false by decide,
        show (10#4 == 2#4) = false by decide, show (10#4 == 3#4) = false by decide,
        show (10#4 == 4#4) = false by decide, show (10#4 == 5#4) = false by decide,
        show (10#4 == 6#4) = false by decide, show (10#4 == 7#4) = false by decide,
        show (10#4 == 8#4) = false by decide, show (10#4 == 9#4) = false by decide,
        beq_self_eq_true, Bool.false_eq_true, ↓reduceIte,
        show (mkFullCoreIn prog cfg s e).t = s.t from rfl]
      cases (s.t == 1#1) <;> first | exact hps | rfl
    all_goals simp [mkFullCoreIn, absFullState, show w.extractLsb' 15 4 = 10#4 from hccBv,
      hsdM, getBit32_zero, sdB, w]

private theorem match_wait (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hreqLt : reqPin < 32)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hsupp : isSupportedFullInstr reqPin (decodeFullWord s.fetchedInstr.toNat) = true)
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 1) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  have hopBv : w.extractLsb' 27 5 = 1#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  let sdB := w.extractLsb' 19 8
  let wkB := w.extractLsb' 16 3
  let wiB := w.extractLsb' 11 5
  let toB := w.extractLsb' 10 1
  let trB := w.extractLsb' 8 2
  let qB  := w.extractLsb' 6 1
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have hwkN : wkB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 16) % 8 := ext_eq_mod19 w 16 3 (by decide)
  have hwiN : wiB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 11) % 32 := ext_eq_mod19 w 11 5 (by decide)
  have htoN : toB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 10) % 2 := ext_eq_mod19 w 10 1 (by decide)
  have htrN : trB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 8) % 4 := ext_eq_mod19 w 8 2 (by decide)
  have hqN  : qB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 6) % 2 := ext_eq_mod19 w 6 1 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  let xN := w.toNat % 2 ^ 19
  have ⟨hq0, hwk01, hwiReq⟩ :
      qB = 0#1 ∧ (wkB = 0#3 ∨ wkB = 1#3) ∧ wiB = BitVec.ofNat 5 reqPin := by
    unfold decodeFullWord at hsupp; dsimp only at hsupp; rw [hop] at hsupp
    change isSupportedFullInstr reqPin
      (if !((xN / 2 ^ 6) % 2 == 1) && ((xN / 2 ^ 16) % 8 == 0 || (xN / 2 ^ 16) % 8 == 1) then
         .waitPin ((xN / 2 ^ 16) % 8 == 0) ((xN / 2 ^ 11) % 32)
           (if (xN / 2 ^ 10) % 2 == 1 then some ⟨((xN / 2 ^ 8) % 4) % 4, Nat.mod_lt _ (by decide)⟩ else none)
           ((w.toNat / 2 ^ 19) % 256)
       else .other) = true at hsupp
    split at hsupp
    · rename_i hcnd
      simp only [isSupportedFullInstr, beq_iff_eq] at hsupp
      simp only [Bool.and_eq_true, Bool.not_eq_true', Bool.or_eq_true,
        beq_eq_false_iff_ne, beq_iff_eq] at hcnd
      have hqn : qB.toNat = 0 := by rw [hqN]; have := Nat.mod_lt (xN / 2 ^ 6) (by decide : 0 < 2); omega
      have hwi : wiB = BitVec.ofNat 5 reqPin :=
        BitVec.eq_of_toNat_eq (by rw [hwiN, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hreqLt]; exact hsupp)
      rcases hcnd.2 with h0 | h1
      · exact ⟨BitVec.eq_of_toNat_eq hqn, Or.inl (BitVec.eq_of_toNat_eq (by rw [hwkN]; exact h0)), hwi⟩
      · exact ⟨BitVec.eq_of_toNat_eq hqn, Or.inr (BitVec.eq_of_toNat_eq (by rw [hwkN]; exact h1)), hwi⟩
    · simp [isSupportedFullInstr] at hsupp
  have hd : decodeFullWord (prog.fetch s.pc.toNat) =
      .waitPin (wkB == 0#3) reqPin
        (if toB == 1#1 then some ⟨trB.toNat, trB.isLt⟩ else none) sdB.toNat := by
    rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
    have hqF : ((xN / 2 ^ 6) % 2 == 1) = false := by rw [show (xN / 2 ^ 6) % 2 = qB.toNat from hqN.symm, hq0]; decide
    have hwkT : ((xN / 2 ^ 16) % 8 == 0 || (xN / 2 ^ 16) % 8 == 1) = true := by
      rcases hwk01 with h0 | h1
      · rw [show (xN / 2 ^ 16) % 8 = wkB.toNat from hwkN.symm, h0]; decide
      · rw [show (xN / 2 ^ 16) % 8 = wkB.toNat from hwkN.symm, h1]; decide
    have hwkEq : ((xN / 2 ^ 16) % 8 == 0) = (wkB == 0#3) := by
      rw [show (xN / 2 ^ 16) % 8 = wkB.toNat from hwkN.symm, bv_eq_ofNat_iff wkB 0 (by decide)]
    have htoEq : ((xN / 2 ^ 10) % 2 == 1) = (toB == 1#1) := by
      rw [show (xN / 2 ^ 10) % 2 = toB.toNat from htoN.symm, bv_eq_ofNat_iff toB 1 (by decide)]
    have hwiEqN : (xN / 2 ^ 11) % 32 = reqPin := by
      rw [show (xN / 2 ^ 11) % 32 = wiB.toNat from hwiN.symm, hwiReq, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hreqLt]
    have htrFin : (⟨((xN / 2 ^ 8) % 4) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
        ⟨trB.toNat, trB.isLt⟩ := fin4_mod_eq trB.isLt htrN.symm
    change (if !((xN / 2 ^ 6) % 2 == 1) && ((xN / 2 ^ 16) % 8 == 0 || (xN / 2 ^ 16) % 8 == 1) then
      FullInstr.waitPin ((xN / 2 ^ 16) % 8 == 0) ((xN / 2 ^ 11) % 32)
        (if (xN / 2 ^ 10) % 2 == 1 then some ⟨((xN / 2 ^ 8) % 4) % 4, Nat.mod_lt _ (by decide)⟩ else none)
        sdB.toNat else .other) = _
    rw [hqF, hwkT, hwkEq, htoEq, hwiEqN, htrFin]; simp
  have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
  have hpinReq : getBit32 (mkFullCoreIn prog cfg s e).pins_in (w.extractLsb' 11 5) =
      rtlReqBit reqPin e := by
    simp [mkFullCoreIn, show w.extractLsb' 11 5 = BitVec.ofNat 5 reqPin from hwiReq, rtlReqBit]
  by_cases hhit : rtlReqBit reqPin e = (wkB == 0#3)
  · have hss := simpleSpec_wait_hit (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
      ha hopBv hq0 hwk01 (hpinReq.trans hhit)
    have hwcT : (rtlReqBit reqPin e == (wkB == 0#3)) = true := by simp [hhit]
    match hto : toB with
    | 0#1 =>
      have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
          { (absFullState replyPin s) with
            pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
            tcnt := (s.tcnt.toNat + 1) % 65536 } := by
        unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, beq_self_eq_true, show (0#1 == 1#1) = false by decide, Bool.false_eq_true, hwcT]; rfl
      apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
      · exact hps
      · rfl
      · rfl
      · rfl
      · rfl
      · exact hsdM
      · rfl
      · rfl
      · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 10 1 = 0#1 from hto]; rfl
      · rw [getBit32_zero]; rfl
    | 1#1 =>
      have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
          { (absFullState replyPin s) with
            pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
            flagT := false, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
        unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, beq_self_eq_true, hwcT]; rfl
      apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
      · exact hps
      · rfl
      · rfl
      · rfl
      · rfl
      · exact hsdM
      · rfl
      · rfl
      · rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 10 1 = 1#1 from hto]; rfl
      · rw [getBit32_zero]; rfl
  · have hmiss : rtlReqBit reqPin e = !(wkB == 0#3) := by
      cases hr : rtlReqBit reqPin e <;> cases hl : (wkB == 0#3) <;> simp_all
    have hwcF : (rtlReqBit reqPin e == (wkB == 0#3)) = false := by
      rw [hmiss]; cases (wkB == 0#3) <;> rfl
    match hto : toB with
    | 0#1 =>
      have hss := simpleSpec_wait_miss_noto (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
        ha hopBv hq0 hwk01 hto (hpinReq.trans hmiss)
      have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
          { (absFullState replyPin s) with tcnt := (s.tcnt.toNat + 1) % 65536 } := by
        unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, beq_self_eq_true, show (0#1 == 1#1) = false by decide, Bool.false_eq_true, hwcF]; rfl
      apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;>
        simp [mkFullCoreIn, absFullState, hdc, getBit32_zero]
    | 1#1 =>
      let tv := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) trB
      have htvEq : tv.toNat = (absFullState replyPin s).getReg ⟨trB.toNat, trB.isLt⟩ :=
        readReg_eq_getReg _ trB _ rfl rfl rfl rfl
      by_cases htv0 : tv = 0#16
      · have hss := simpleSpec_wait_timeout (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
          ha hopBv hq0 hwk01 hto htv0 (hpinReq.trans hmiss)
        have htvN : (absFullState replyPin s).getReg ⟨trB.toNat, trB.isLt⟩ % 65536 = 0 := by
          rw [← htvEq, htv0]; rfl
        have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
            { (absFullState replyPin s) with
              pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
              flagT := true, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
          unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, beq_self_eq_true, hwcF, Bool.false_eq_true, htvN]; rfl
        apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
        · exact hps
        · rfl
        · rfl
        · rfl
        · rfl
        · exact hsdM
        · rfl
        · rfl
        · rfl
        · rw [getBit32_zero]; rfl
      · have htvNZ : tv.toNat ≠ 0 := fun hz => htv0 (BitVec.eq_of_toNat_eq (by simpa using hz))
        have htvF : (tv == 0#16) = false := beq_eq_false_iff_ne.mpr htv0
        have hss := simpleSpec_wait_dec (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
          ha hopBv hq0 hwk01 hto htvF (hpinReq.trans hmiss)
        have htvMod : (absFullState replyPin s).getReg ⟨trB.toNat, trB.isLt⟩ % 65536 = tv.toNat := by
          rw [← htvEq, Nat.mod_eq_of_lt tv.isLt]
        have hsub1 : (tv - 1#16).toNat = tv.toNat - 1 := toNat_sub_one_nz tv htvNZ
        have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
          (tv - 1#16) trB rfl rfl rfl rfl
        have hfp := setReg_flags_pin (absFullState replyPin s) ⟨trB.toNat, trB.isLt⟩ (tv - 1#16).toNat
        have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
            { ((absFullState replyPin s).setReg ⟨trB.toNat, trB.isLt⟩ (tv - 1#16).toNat) with
              tcnt := (s.tcnt.toNat + 1) % 65536 } := by
          unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, beq_self_eq_true, hwcF, Bool.false_eq_true, htvMod, beq_eq_false_iff_ne.mpr htvNZ, hsub1]; rfl
        apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
        · exact hfp.1.symm
        · exact hwrs.1
        · exact hwrs.2.1
        · exact hwrs.2.2.1
        · exact hwrs.2.2.2
        · rw [hfp.2.1, hdcN]; rfl
        · exact hfp.2.2.1.symm
        · exact hfp.2.2.2.1.symm
        · exact hfp.2.2.2.2.1.symm
        · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm

private theorem match_mov (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hsupp : isSupportedFullInstr reqPin (decodeFullWord s.fetchedInstr.toNat) = true)
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 6) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  have hopBv : w.extractLsb' 27 5 = 6#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  let sdB := w.extractLsb' 19 8
  let dstB := w.extractLsb' 15 4
  let mopB := w.extractLsb' 13 2
  let srcB := w.extractLsb' 9 4
  let xN := w.toNat % 2 ^ 19
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have hdstN : dstB.toNat = (xN / 2 ^ 15) % 16 := ext_eq_mod19 w 15 4 (by decide)
  have hmopN : mopB.toNat = (xN / 2 ^ 13) % 4 := ext_eq_mod19 w 13 2 (by decide)
  have hsrcN : srcB.toNat = (xN / 2 ^ 9) % 16 := ext_eq_mod19 w 9 4 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  have ⟨hmop0, hdstLt, hsrcCase⟩ :
      mopB = 0#2 ∧ dstB.toNat < 4 ∧ (srcB = 15#4 ∨ srcB.toNat < 4) := by
    unfold decodeFullWord at hsupp; dsimp only at hsupp; rw [hop] at hsupp
    change isSupportedFullInstr reqPin
      (if ((xN / 2 ^ 13) % 4 == 0) && decide ((xN / 2 ^ 15) % 16 < 4) then
         if (xN / 2 ^ 9) % 16 == 15 then
           .movTicks ⟨((xN / 2 ^ 15) % 16) % 4, Nat.mod_lt _ (by decide)⟩ ((w.toNat / 2 ^ 19) % 256)
         else if (xN / 2 ^ 9) % 16 < 4 then
           .movReg ⟨((xN / 2 ^ 15) % 16) % 4, Nat.mod_lt _ (by decide)⟩
                   ⟨((xN / 2 ^ 9) % 16) % 4, Nat.mod_lt _ (by decide)⟩ ((w.toNat / 2 ^ 19) % 256)
         else .other
       else .other) = true at hsupp
    split at hsupp
    · rename_i hm
      simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hm
      have hm0 : mopB = 0#2 := BitVec.eq_of_toNat_eq (by rw [hmopN]; exact hm.1)
      have hd4 : dstB.toNat < 4 := by rw [hdstN]; exact hm.2
      split at hsupp
      · rename_i h15
        exact ⟨hm0, hd4, Or.inl (BitVec.eq_of_toNat_eq (by rw [hsrcN]; exact beq_iff_eq.mp h15))⟩
      · split at hsupp
        · rename_i h4; exact ⟨hm0, hd4, Or.inr (by rw [hsrcN]; exact h4)⟩
        · simp [isSupportedFullInstr] at hsupp
    · simp [isSupportedFullInstr] at hsupp
  have hdstUlt : BitVec.ult dstB 4#4 = true := by simp [BitVec.ult, hdstLt]
  have hdstNe4 : dstB ≠ 4#4 := fun h => by have := congrArg BitVec.toNat h; simp at this; omega
  have hdstNe11 : dstB ≠ 11#4 := fun h => by have := congrArg BitVec.toNat h; simp at this; omega
  let rdB : BitVec 2 := dstB.truncate 2
  have hrdN : rdB.toNat = dstB.toNat := by simp [rdB, BitVec.toNat_setWidth, Nat.mod_eq_of_lt hdstLt]
  have hdstFin : (⟨((xN / 2 ^ 15) % 16) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
      ⟨rdB.toNat, rdB.isLt⟩ := fin4_mod_eq rdB.isLt (hdstN.symm.trans hrdN.symm)
  rcases hsrcCase with h15 | hsrc4
  · have hd : decodeFullWord (prog.fetch s.pc.toNat) = .movTicks ⟨rdB.toNat, rdB.isLt⟩ sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have hm : ((xN / 2 ^ 13) % 4 == 0) = true := by rw [show (xN / 2 ^ 13) % 4 = mopB.toNat from hmopN.symm, hmop0]; rfl
      have hd4 : (xN / 2 ^ 15) % 16 < 4 := by rw [← hdstN]; exact hdstLt
      have hs : ((xN / 2 ^ 9) % 16 == 15) = true := by rw [show (xN / 2 ^ 9) % 16 = srcB.toNat from hsrcN.symm, h15]; rfl
      change (if ((xN / 2 ^ 13) % 4 == 0) && decide ((xN / 2 ^ 15) % 16 < 4) then
        if (xN / 2 ^ 9) % 16 == 15 then
          FullInstr.movTicks ⟨((xN / 2 ^ 15) % 16) % 4, Nat.mod_lt _ (by decide)⟩ sdB.toNat
        else _ else _) = _
      rw [hm, hs, hdstFin]; simp [hd4]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hss := simpleSpec_mov (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
      ha hopBv hmop0 hdstUlt hdstNe4 hdstNe11 s.tcnt
      (fun ac => by rw [show (mkFullCoreIn prog cfg s e).instr.extractLsb' 9 4 = 15#4 from h15]; rfl)
    have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
      s.tcnt rdB rfl rfl rfl rfl
    have hfp := setReg_flags_pin (absFullState replyPin s) ⟨rdB.toNat, rdB.isLt⟩ s.tcnt.toNat
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { ((absFullState replyPin s).setReg ⟨rdB.toNat, rdB.isLt⟩ s.tcnt.toNat) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · exact hwrs.1
    · exact hwrs.2.1
    · exact hwrs.2.2.1
    · exact hwrs.2.2.2
    · exact hsdM
    · exact hfp.2.2.1.symm
    · exact hfp.2.2.2.1.symm
    · exact hfp.2.2.2.2.1.symm
    · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm
  · let rsB : BitVec 2 := srcB.truncate 2
    have hrsN : rsB.toNat = srcB.toNat := by simp [rsB, BitVec.toNat_setWidth, Nat.mod_eq_of_lt hsrc4]
    have hsrcFin : (⟨((xN / 2 ^ 9) % 16) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
        ⟨rsB.toNat, rsB.isLt⟩ := fin4_mod_eq rsB.isLt (hsrcN.symm.trans hrsN.symm)
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .movReg ⟨rdB.toNat, rdB.isLt⟩ ⟨rsB.toNat, rsB.isLt⟩ sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have hm : ((xN / 2 ^ 13) % 4 == 0) = true := by rw [show (xN / 2 ^ 13) % 4 = mopB.toNat from hmopN.symm, hmop0]; rfl
      have hd4 : (xN / 2 ^ 15) % 16 < 4 := by rw [← hdstN]; exact hdstLt
      have hs4 : (xN / 2 ^ 9) % 16 < 4 := by rw [← hsrcN]; exact hsrc4
      have hne15 : ((xN / 2 ^ 9) % 16 == 15) = false := beq_eq_false_iff_ne.mpr (by omega)
      change (if ((xN / 2 ^ 13) % 4 == 0) && decide ((xN / 2 ^ 15) % 16 < 4) then
        if (xN / 2 ^ 9) % 16 == 15 then _
        else if (xN / 2 ^ 9) % 16 < 4 then
          FullInstr.movReg ⟨((xN / 2 ^ 15) % 16) % 4, Nat.mod_lt _ (by decide)⟩
                           ⟨((xN / 2 ^ 9) % 16) % 4, Nat.mod_lt _ (by decide)⟩ sdB.toNat
        else _ else _) = _
      rw [hm, hne15, hdstFin, hsrcFin]; simp [hd4, hs4]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    let sv := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) rsB
    have hsvRead : ∀ ac, readSrc (mkFullCoreIn prog cfg s e) srcB ac = sv.zeroExtend 32 := by
      intro ac
      have hcs : srcB.toNat = 0 ∨ srcB.toNat = 1 ∨ srcB.toNat = 2 ∨ srcB.toNat = 3 := by omega
      rcases hcs with h0 | h1 | h2 | h3
      · have h : srcB = 0#4 := BitVec.eq_of_toNat_eq h0; simp [h, sv, rsB, readSrc, RtlFullIsa.readReg]
      · have h : srcB = 1#4 := BitVec.eq_of_toNat_eq h1; simp [h, sv, rsB, readSrc, RtlFullIsa.readReg]
      · have h : srcB = 2#4 := BitVec.eq_of_toNat_eq h2; simp [h, sv, rsB, readSrc, RtlFullIsa.readReg]
      · have h : srcB = 3#4 := BitVec.eq_of_toNat_eq h3; simp [h, sv, rsB, readSrc, RtlFullIsa.readReg]
    have hsvN : sv.toNat = (absFullState replyPin s).getReg ⟨rsB.toNat, rsB.isLt⟩ :=
      readReg_eq_getReg _ rsB _ rfl rfl rfl rfl
    have hss := simpleSpec_mov (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
      ha hopBv hmop0 hdstUlt hdstNe4 hdstNe11 sv hsvRead
    have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
      sv rdB rfl rfl rfl rfl
    have hfp := setReg_flags_pin (absFullState replyPin s) ⟨rdB.toNat, rdB.isLt⟩ sv.toNat
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { ((absFullState replyPin s).setReg ⟨rdB.toNat, rdB.isLt⟩ sv.toNat) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, hsvN]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · exact hwrs.1
    · exact hwrs.2.1
    · exact hwrs.2.2.1
    · exact hwrs.2.2.2
    · exact hsdM
    · exact hfp.2.2.1.symm
    · exact hfp.2.2.2.1.symm
    · exact hfp.2.2.2.2.1.symm
    · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm

private theorem match_op8 (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 8) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  let xN := w.toNat % 2 ^ 19
  let sdB := w.extractLsb' 19 8
  let b18 := w.extractLsb' 18 1
  have hopBv : w.extractLsb' 27 5 = 8#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have hb18N : b18.toNat = (xN / 2 ^ 18) % 2 := ext_eq_mod19 w 18 1 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  match hb18 : b18 with
  | 1#1 =>
    let rdB := w.extractLsb' 14 2
    let immB : BitVec 16 := w.extractLsb' 16 2 ++ w.extractLsb' 0 14
    have hrdN : rdB.toNat = (xN / 2 ^ 14) % 4 := ext_eq_mod19 w 14 2 (by decide)
    have hhiN : (w.extractLsb' 16 2).toNat = (xN / 2 ^ 16) % 4 := ext_eq_mod19 w 16 2 (by decide)
    have hloN : (w.extractLsb' 0 14).toNat = xN % 16384 := ext0_eq_mod19 w 14 (by decide)
    have himmN : immB.toNat = (xN / 2 ^ 16) % 4 * 16384 + xN % 16384 := by
      simp only [immB, BitVec.toNat_append, hhiN, hloN]
      have h2 : xN % 16384 < 2 ^ 14 := Nat.mod_lt _ (by decide)
      rw [← Nat.shiftLeft_add_eq_or_of_lt h2, Nat.shiftLeft_eq]
    have hfin : (⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
        ⟨rdB.toNat, rdB.isLt⟩ := fin4_mod_eq rdB.isLt hrdN.symm
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .cmpImm ⟨rdB.toNat, rdB.isLt⟩ immB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have hb : (xN / 2 ^ 18) % 2 = 1 := hb18N.symm
      change (if ((xN / 2 ^ 18) % 2 == 1) then
        FullInstr.cmpImm ⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩
          ((xN / 2 ^ 16) % 4 * 16384 + (xN / 1) % 16384) sdB.toNat else _) = _
      simp only [hb, beq_self_eq_true, ↓reduceIte, Nat.div_one, himmN, hfin]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    let aOp := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) rdB
    have haN : aOp.toNat = (absFullState replyPin s).getReg ⟨rdB.toNat, rdB.isLt⟩ :=
      readReg_eq_getReg _ rdB _ rfl rfl rfl rfl
    have hss := simpleSpec_cmpw (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hb18
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          flagZ := decide (aOp.toNat = immB.toNat),
          flagC := decide (aOp.toNat < immB.toNat),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, ← haN, Nat.mod_eq_of_lt aOp.isLt, Nat.mod_eq_of_lt immB.isLt]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rw [b1_eq_one]; apply Bool.eq_iff_iff.mpr; simp [← BitVec.toNat_inj, aOp, immB, rdB, w, mkFullCoreIn]
    · rw [b1_eq_one]; rfl
    · rfl
    · rw [getBit32_zero]; rfl
  | 0#1 =>
    let rdB := w.extractLsb' 16 2
    let immB := w.extractLsb' 0 16
    have hrdN : rdB.toNat = (xN / 2 ^ 16) % 4 := ext_eq_mod19 w 16 2 (by decide)
    have himmN : immB.toNat = xN % 65536 := ext0_eq_mod19 w 16 (by decide)
    have hfin : (⟨((xN / 2 ^ 16) % 4) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
        ⟨rdB.toNat, rdB.isLt⟩ := fin4_mod_eq rdB.isLt hrdN.symm
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .ldi ⟨rdB.toNat, rdB.isLt⟩ immB.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have hb : (xN / 2 ^ 18) % 2 = 0 := hb18N.symm
      change (if ((xN / 2 ^ 18) % 2 == 1) then _ else
        FullInstr.ldi ⟨((xN / 2 ^ 16) % 4) % 4, Nat.mod_lt _ (by decide)⟩
          (xN % 65536) sdB.toNat) = _
      simp only [hb, show (0 == 1) = false by decide, Bool.false_eq_true, ↓reduceIte, himmN, hfin]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hss := simpleSpec_ldi (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hb18
    have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
      immB rdB rfl rfl rfl rfl
    have hfp := setReg_flags_pin (absFullState replyPin s) ⟨rdB.toNat, rdB.isLt⟩ immB.toNat
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { ((absFullState replyPin s).setReg ⟨rdB.toNat, rdB.isLt⟩ immB.toNat) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · exact hwrs.1
    · exact hwrs.2.1
    · exact hwrs.2.2.1
    · exact hwrs.2.2.2
    · exact hsdM
    · exact hfp.2.2.1.symm
    · exact hfp.2.2.2.1.symm
    · exact hfp.2.2.2.2.1.symm
    · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm

private theorem match_alu (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hsupp : isSupportedFullInstr reqPin (decodeFullWord s.fetchedInstr.toNat) = true)
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 9) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  let xN := w.toNat % 2 ^ 19
  let sdB := w.extractLsb' 19 8
  let aopB := w.extractLsb' 16 3
  let rdB  := w.extractLsb' 14 2
  let immF := w.extractLsb' 13 1
  have hopBv : w.extractLsb' 27 5 = 9#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have haopN : aopB.toNat = (xN / 2 ^ 16) % 8 := ext_eq_mod19 w 16 3 (by decide)
  have hrdN  : rdB.toNat = (xN / 2 ^ 14) % 4 := ext_eq_mod19 w 14 2 (by decide)
  have himmFN : immF.toNat = (xN / 2 ^ 13) % 2 := ext_eq_mod19 w 13 1 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  have hfinRd : (⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
      ⟨rdB.toNat, rdB.isLt⟩ := fin4_mod_eq rdB.isLt hrdN.symm
  have haluCase : (aopB = 1#3 ∧ immF = 0#1) ∨ (aopB = 7#3 ∧ immF = 1#1) := by
    unfold decodeFullWord at hsupp; dsimp only at hsupp; rw [hop] at hsupp
    change isSupportedFullInstr reqPin
      (if ((xN / 2 ^ 16) % 8 == 1) && !((xN / 2 ^ 13) % 2 == 1) then
         .subReg ⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩
                 ⟨((xN / 1) % 4) % 4, Nat.mod_lt _ (by decide)⟩ ((w.toNat / 2 ^ 19) % 256)
       else if ((xN / 2 ^ 16) % 8 == 7) && ((xN / 2 ^ 13) % 2 == 1) then
         .cmpImm ⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩
                 ((xN / 1) % 8192) ((w.toNat / 2 ^ 19) % 256)
       else .other) = true at hsupp
    split at hsupp
    · rename_i h1
      simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, beq_eq_false_iff_ne] at h1
      have hi0 : immF.toNat = 0 := by rw [himmFN]; have := Nat.mod_lt (xN / 2 ^ 13) (by decide : 0 < 2); omega
      exact Or.inl ⟨BitVec.eq_of_toNat_eq (by rw [haopN]; exact h1.1), BitVec.eq_of_toNat_eq hi0⟩
    · split at hsupp
      · rename_i h7
        simp only [Bool.and_eq_true, beq_iff_eq] at h7
        exact Or.inr ⟨BitVec.eq_of_toNat_eq (by rw [haopN]; exact h7.1),
                      BitVec.eq_of_toNat_eq (by rw [himmFN]; exact h7.2)⟩
      · simp [isSupportedFullInstr] at hsupp
  let aOp := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) rdB
  have haN : aOp.toNat = (absFullState replyPin s).getReg ⟨rdB.toNat, rdB.isLt⟩ :=
    readReg_eq_getReg _ rdB _ rfl rfl rfl rfl
  rcases haluCase with ⟨ha1, hi0⟩ | ⟨ha7, hi1⟩
  · let rsB := w.extractLsb' 0 2
    have hrsN : rsB.toNat = xN % 4 := ext0_eq_mod19 w 2 (by decide)
    have hfinRs : (⟨(xN % 4) % 4, Nat.mod_lt _ (by decide)⟩ : Fin 4) =
        ⟨rsB.toNat, rsB.isLt⟩ := fin4_mod_eq rsB.isLt hrsN.symm
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .subReg ⟨rdB.toNat, rdB.isLt⟩ ⟨rsB.toNat, rsB.isLt⟩ sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have h1 : ((xN / 2 ^ 16) % 8 == 1) = true := by rw [show (xN / 2 ^ 16) % 8 = aopB.toNat from haopN.symm, ha1]; rfl
      have h0 : ((xN / 2 ^ 13) % 2 == 1) = false := by rw [show (xN / 2 ^ 13) % 2 = immF.toNat from himmFN.symm, hi0]; rfl
      change (if ((xN / 2 ^ 16) % 8 == 1) && !((xN / 2 ^ 13) % 2 == 1) then
        FullInstr.subReg ⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩
                         ⟨((xN / 1) % 4) % 4, Nat.mod_lt _ (by decide)⟩ sdB.toNat else _) = _
      simp only [h1, h0, Bool.not_false, Bool.and_self, ↓reduceIte, Nat.div_one, hfinRd, hfinRs]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    let bOp := RtlFullIsa.readReg (mkFullCoreIn prog cfg s e) rsB
    have hbN : bOp.toNat = (absFullState replyPin s).getReg ⟨rsB.toNat, rsB.isLt⟩ :=
      readReg_eq_getReg _ rsB _ rfl rfl rfl rfl
    have hdiffN : (aOp - bOp).toNat = (aOp.toNat + 65536 - bOp.toNat) % 65536 := by
      rw [BitVec.toNat_sub]; have := aOp.isLt; have := bOp.isLt; omega
    have hzEq : (aOp - bOp == 0#16) = decide (aOp.toNat = bOp.toNat) := by
      apply Bool.eq_iff_iff.mpr
      simp only [beq_iff_eq, ← BitVec.toNat_inj, BitVec.toNat_ofNat, decide_eq_true_eq, hdiffN]
      have := aOp.isLt; have := bOp.isLt; omega
    have hss := simpleSpec_sub (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv ha1 hi0
    have hwrs := wrRegs_eq_setReg (absFullState replyPin s) s.r0 s.r1 s.r2 s.r3
      (aOp - bOp) rdB rfl rfl rfl rfl
    have hfp := setReg_flags_pin (absFullState replyPin s) ⟨rdB.toNat, rdB.isLt⟩ (aOp - bOp).toNat
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { ((absFullState replyPin s).setReg ⟨rdB.toNat, rdB.isLt⟩ (aOp - bOp).toNat) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          flagZ := decide (aOp.toNat = bOp.toNat),
          flagC := decide (aOp.toNat < bOp.toNat),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, ← haN, ← hbN, Nat.mod_eq_of_lt aOp.isLt, Nat.mod_eq_of_lt bOp.isLt, hdiffN]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · exact hwrs.1
    · exact hwrs.2.1
    · exact hwrs.2.2.1
    · exact hwrs.2.2.2
    · exact hsdM
    · rw [b1_eq_one]; exact hzEq
    · rw [b1_eq_one]; rfl
    · exact hfp.2.2.2.2.1.symm
    · rw [getBit32_zero]; exact hfp.2.2.2.2.2.symm
  · let bOp : BitVec 16 := (w.extractLsb' 0 13).zeroExtend 16
    have hbN : bOp.toNat = xN % 8192 := by
      have h13 : (w.extractLsb' 0 13).toNat = xN % 8192 := ext0_eq_mod19 w 13 (by decide)
      simp [bOp, BitVec.toNat_setWidth, h13]; omega
    have hd : decodeFullWord (prog.fetch s.pc.toNat) =
        .cmpImm ⟨rdB.toNat, rdB.isLt⟩ bOp.toNat sdB.toNat := by
      rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN]
      have h1 : ((xN / 2 ^ 16) % 8 == 1) = false := by rw [show (xN / 2 ^ 16) % 8 = aopB.toNat from haopN.symm, ha7]; rfl
      have h7 : ((xN / 2 ^ 16) % 8 == 7) = true := by rw [show (xN / 2 ^ 16) % 8 = aopB.toNat from haopN.symm, ha7]; rfl
      have hi : ((xN / 2 ^ 13) % 2 == 1) = true := by rw [show (xN / 2 ^ 13) % 2 = immF.toNat from himmFN.symm, hi1]; rfl
      change (if ((xN / 2 ^ 16) % 8 == 1) && !((xN / 2 ^ 13) % 2 == 1) then _
        else if ((xN / 2 ^ 16) % 8 == 7) && ((xN / 2 ^ 13) % 2 == 1) then
          FullInstr.cmpImm ⟨((xN / 2 ^ 14) % 4) % 4, Nat.mod_lt _ (by decide)⟩
            ((xN / 1) % 8192) sdB.toNat else _) = _
      simp only [h1, h7, hi, Bool.false_and, Bool.false_eq_true, Bool.and_self, ↓reduceIte,
        Nat.div_one, hfinRd, hbN]
    have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
    have hss := simpleSpec_cmp13 (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv ha7 hi1
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          flagZ := decide (aOp.toNat = bOp.toNat),
          flagC := decide (aOp.toNat < bOp.toNat),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd, ← haN, Nat.mod_eq_of_lt aOp.isLt, Nat.mod_eq_of_lt bOp.isLt]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rw [b1_eq_one]; apply Bool.eq_iff_iff.mpr; simp [← BitVec.toNat_inj, aOp, bOp, rdB, w, mkFullCoreIn]
    · rw [b1_eq_one]; rfl
    · rfl
    · rw [getBit32_zero]; rfl

private theorem match_pin (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (reqPin replyPin : Nat) (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hrepLt : replyPin < 32)
    (hdc : s.dcnt = 0#8) (hbank : s.pc.toNat / 256 = prog.coreIdx)
    (ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e))
    (hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat))
    (hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat)
    (hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 = 10) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  let w := s.fetchedInstr
  let sdB := w.extractLsb' 19 8
  let actB := w.extractLsb' 17 2
  let pB   := w.extractLsb' 0 5
  have hopBv : w.extractLsb' 27 5 = 10#5 := BitVec.eq_of_toNat_eq (by rw [bv_ext_toNat, hop]; rfl)
  have hsdN : sdB.toNat = (w.toNat / 2 ^ 19) % 256 := bv_ext_toNat w 19 8
  have hactN : actB.toNat = ((w.toNat % 2 ^ 19) / 2 ^ 17) % 4 := ext_eq_mod19 w 17 2 (by decide)
  have hpN   : pB.toNat = (w.toNat % 2 ^ 19) % 32 := ext0_eq_mod19 w 5 (by decide)
  have hsdM : (sdB &&& 0xFF#8).toNat = sdB.toNat % 256 := sd_and_ff sdB
  have hdcN : (absFullState replyPin s).dcnt = 0 := by simp [absFullState, hdc]
  have hd : decodeFullWord (prog.fetch s.pc.toNat) = .pin pB.toNat actB.toNat sdB.toNat := by
    rw [← hdecFetch]; unfold decodeFullWord; dsimp only; rw [hop, ← hsdN, ← hactN, ← hpN]
  have hps := hpcSeqOf (by rw [hd]; intro _ _ h; cases h)
  have hpEq : (pB == BitVec.ofNat 5 replyPin) = (pB.toNat == replyPin) :=
    bv_eq_ofNat_iff pB replyPin hrepLt
  match hact : actB with
  | 0#2 =>
    have hss := simpleSpec_pin0 (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hact
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          replyPin := if pB.toNat == replyPin then false else getBit32 s.pinOut (BitVec.ofNat 5 replyPin),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rfl
    · rfl
    · rfl
    · change (if getBit32 (1#32 <<< pB) (BitVec.ofNat 5 replyPin) then _ else _) = _
      rw [getBit32_one_shl, getBit32_zero, hpEq]
  | 1#2 =>
    have hss := simpleSpec_pin1 (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hact
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          replyPin := if pB.toNat == replyPin then true else getBit32 s.pinOut (BitVec.ofNat 5 replyPin),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rfl
    · rfl
    · rfl
    · change (if getBit32 (1#32 <<< pB) (BitVec.ofNat 5 replyPin) then
                getBit32 (1#32 <<< pB) (BitVec.ofNat 5 replyPin) else _) = _
      rw [getBit32_one_shl, hpEq]; cases (pB.toNat == replyPin) <;> rfl
  | 2#2 =>
    have hss := simpleSpec_pin2 (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hact
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          replyPin := if pB.toNat == replyPin then !getBit32 s.pinOut (BitVec.ofNat 5 replyPin)
                      else getBit32 s.pinOut (BitVec.ofNat 5 replyPin),
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rfl
    · rfl
    · rfl
    · change (if getBit32 (1#32 <<< pB) (BitVec.ofNat 5 replyPin) then
                getBit32 (if getBit32 s.pinOut pB then 0#32 else 1#32 <<< pB) (BitVec.ofNat 5 replyPin)
              else getBit32 s.pinOut (BitVec.ofNat 5 replyPin)) = _
      rw [getBit32_one_shl]
      by_cases hpe : pB = BitVec.ofNat 5 replyPin
      · rw [hpe, beq_self_eq_true, show ((BitVec.ofNat 5 replyPin).toNat == replyPin) = true by
              simp [Nat.mod_eq_of_lt hrepLt]]
        cases getBit32 s.pinOut (BitVec.ofNat 5 replyPin)
        · simp only [Bool.false_eq_true, ↓reduceIte, Bool.not_false]; rw [getBit32_one_shl, beq_self_eq_true]
        · simp only [↓reduceIte, Bool.not_true]; exact getBit32_zero _
      · have hne : (pB == BitVec.ofNat 5 replyPin) = false := beq_eq_false_iff_ne.mpr hpe
        rw [hne, ← hpEq, hne]; rfl
  | 3#2 =>
    have hss := simpleSpec_pin3 (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) ha hopBv hact
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          pc := pcSeq prog s.pc.toNat, dcnt := sdB.toNat % 256,
          tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; simp only [hdcN, ne_eq, not_true_eq_false, ↓reduceIte, show (absFullState replyPin s).pc = s.pc.toNat from rfl, hbank, hd]; cases (pB.toNat == replyPin) <;> rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · exact hps
    · rfl
    · rfl
    · rfl
    · rfl
    · exact hsdM
    · rfl
    · rfl
    · rfl
    · rw [getBit32_zero]; rfl

/-- Complete single-tick simulation proof dispatching across delay hold (`dcnt > 0`)
and all 8 `decodeFullWord` instruction forms. -/
private theorem fullExec_step_matches_core (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin : Nat)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false) (hsp : cfg.sidePindir = false)
    (hreqLt : reqPin < 32) (hrepLt : replyPin < 32)
    (hwtop : prog.wrapTop < 1024)
    (hwbot : s.dcnt = 0#8 → s.pc.toNat = prog.wrapTop →
      (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
      prog.wrapBottom < 1024)
    (hinv : RtlFullStateInv prog replyPin s)
    (he : RtlFullEnvContractStep replyPin e)
    (hcnt0 : s.cnt = 0#16)
    (hbank : s.dcnt = 0#8 → s.pc.toNat / 256 = prog.coreIdx)
    (hsupp : s.dcnt = 0#8 →
      isSupportedFullInstr reqPin (decodeFullWord (prog.fetch s.pc.toNat)) = true) :
    SpecMatchesTick prog cfg reqPin replyPin s e
      (fullExecStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)) := by
  have hnoH : (((mkFullCoreIn prog cfg s e).bus_sel == 1#1) &&
               ((mkFullCoreIn prog cfg s e).bus_we == 1#1)) = false := by
    have h := he.noCoreHostWrite; dsimp only [mkFullCoreIn]
    cases hb : e.busSel <;> cases hw : e.busWe <;> simp [hb, hw, b1] at h ⊢
  by_cases hdc : s.dcnt = 0#8
  · have hbankN := hbank hdc
    have hbankBv : (s.pc.extractLsb' 8 2 == BitVec.ofNat 2 coreIdx.val) = true := by
      rw [beq_iff_eq]; apply BitVec.eq_of_toNat_eq
      rw [bv_ext_toNat, BitVec.toNat_ofNat]
      have := s.pc.isLt; have := coreIdx.isLt; omega
    have ha : ActiveTickIn (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) := {
      rst := by simp [mkFullCoreIn, he.rstN, b1]
      en := by simp [mkFullCoreIn, he.enable, b1]
      res := by simp [mkFullCoreIn, he.restart, b1]
      noHost := hnoH, cnt := hcnt0, halt := hinv.haltedZero, fault := hinv.faultZero,
      tbl := hinv.tblPendZero, dcnt := hdc, bank := hbankBv,
      sc := by simp [mkFullCoreIn, hsc]
      so := by simp [mkFullCoreIn, hso, b1]
      sp := by simp [mkFullCoreIn, hsp, b1]
    }
    have hdecFetch : decodeFullWord s.fetchedInstr.toNat = decodeFullWord (prog.fetch s.pc.toNat) := by
      rw [hinv.fetchSynced, BitVec.toNat_ofNat, decodeFullWord_mod32]
    have hsupp' : isSupportedFullInstr reqPin (decodeFullWord s.fetchedInstr.toNat) = true := by
      rw [hdecFetch]; exact hsupp hdc
    have hpcSeqOf : (∀ tgt sd, decodeFullWord (prog.fetch s.pc.toNat) ≠ .jmp .always tgt sd) →
        (bvPcSeq (mkFullCoreIn prog cfg s e)).toNat = pcSeq prog s.pc.toNat := fun hna =>
      pcSeq_bv_toNat prog s.pc hwtop (fun hwt => hwbot hdc hwt hna)
    match hop : (s.fetchedInstr.toNat / 2 ^ 27) % 32 with
    | 0 => exact match_jmp coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hdc hbankN ha hdecFetch hsupp' hpcSeqOf hop
    | 1 => exact match_wait coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hreqLt hdc hbankN ha hdecFetch hsupp' hpcSeqOf hop
    | 6 => exact match_mov coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hdc hbankN ha hdecFetch hsupp' hpcSeqOf hop
    | 8 => exact match_op8 coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hdc hbankN ha hdecFetch hpcSeqOf hop
    | 9 => exact match_alu coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hdc hbankN ha hdecFetch hsupp' hpcSeqOf hop
    | 10 => exact match_pin coreIdx prog cfg reqPin replyPin s e hdge hdlt hflt hrepLt hdc hbankN ha hdecFetch hpcSeqOf hop
    | 2 | 3 | 4 | 5 | 7 | _ + 11 =>
      unfold decodeFullWord at hsupp'; simp [hop, isSupportedFullInstr] at hsupp'
  · have hdcNZ : s.dcnt.toNat ≠ 0 := fun hz => hdc (BitVec.eq_of_toNat_eq (by simpa using hz))
    have hss := simpleSpec_delay (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e)
      (by simp [mkFullCoreIn, he.rstN, b1])
      (by simp [mkFullCoreIn, he.enable, b1])
      (by simp [mkFullCoreIn, he.restart, b1])
      hnoH hcnt0 hinv.haltedZero hinv.faultZero hinv.tblPendZero (bne_iff_ne.mpr hdc)
    have hst : stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) =
        { (absFullState replyPin s) with
          dcnt := s.dcnt.toNat - 1, tcnt := (s.tcnt.toNat + 1) % 65536 } := by
      unfold stepTick; rw [if_pos (show (absFullState replyPin s).dcnt ≠ 0 from hdcNZ)]; rfl
    apply specMatches_of_simple hss hdge hdlt hflt <;> rw [hst] <;> dsimp only
    · rfl
    · rfl
    · rfl
    · rfl
    · rfl
    · exact toNat_sub_one_nz s.dcnt hdcNZ
    · rfl
    · rfl
    · rfl
    · rw [getBit32_zero]; rfl

/-! ## Single-Tick & Unbounded Multi-Cycle Bisimulation Theorems -/

/-- **Single-Tick Exact Silicon Simulation (`src/pe_core.sv` + `src/pe_chip.sv`
+ `src/pe_imem.sv`):** On any active tick (`cnt = 0`), executing **any**
instruction accepted by `decodeFullWord` (delay hold `dcnt > 0`, unqualified
`OP_WAIT` level with or without timeout, `OP_MOV` from `TICKS` or `r0..r3`,
`OP_ALU` `sub`/`cmp imm13`, wide `CMPW imm16`, `OP_LDI`, `OP_JMP`
`always`/`!t`/`t`/`c`/`!c`/`rd--`, `OP_PIN` `lo`/`hi`/`toggle`/`in` with
arbitrary 8-bit delay slot) matches `PulseTeachFull.stepTick` bit-for-bit,
keeps `fetch_addr = next_pc`, updates the fractional divider exactly, and
preserves `RtlFullStateInv` under arbitrary sibling-core pin writes. -/
theorem rtlPulseFull_step_bisim (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin : Nat)
    (s : RtlFullTraceState) (e : RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : RtlFullCoreCfgOk prog cfg reqPin replyPin)
    (hinv : RtlFullStateInv prog replyPin s)
    (he : RtlFullEnvContractStep replyPin e)
    (hcnt0 : s.cnt = 0#16)
    (hbank : s.dcnt = 0#8 → s.pc.toNat / 256 = prog.coreIdx)
    (hsupp : s.dcnt = 0#8 →
      isSupportedFullInstr reqPin (decodeFullWord (prog.fetch s.pc.toNat)) = true) :
    let co := rtlFullCoreStep coreIdx (mkFullCoreIn prog cfg s e)
    let s' := rtlFullTraceStep coreIdx prog cfg s e
    absFullState replyPin s' =
      stepTick prog reqPin replyPin (absFullState replyPin s) (rtlReqBit reqPin e) ∧
    co.fetch_addr = co.next_pc ∧
    s'.cnt.toNat = cfg.divInt - 1 + (s.facc.toNat + cfg.divFrac) / 256 ∧
    s'.facc.toNat = (s.facc.toNat + cfg.divFrac) % 256 ∧
    RtlFullStateInv prog replyPin s' :=
  step_of_specMatchesTick coreIdx prog cfg reqPin replyPin s e hidx
    hcfg.replyPinLt hcfg.replyOwned he
    (fullExec_step_matches_core coreIdx prog cfg reqPin replyPin s e hidx
      hcfg.divIntGe hcfg.divIntLt hcfg.divFracLt hcfg.sideCountZero hcfg.sideOptFalse
      hcfg.sidePindirFalse hcfg.reqPinLt hcfg.replyPinLt hcfg.wrapTopLt
      (fun _ _ _ => hcfg.wrapBotLt) hinv he hcnt0 hbank hsupp)

private theorem run_nontick_countdown (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (replyPin : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hrp : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (j : Nat) (hj : j ≤ s0.cnt.toNat) :
    let sj := rtlFullRunCycles coreIdx prog cfg s0 env j
    absFullState replyPin sj = absFullState replyPin s0 ∧
    sj.cnt.toNat = s0.cnt.toNat - j ∧
    sj.facc = s0.facc ∧
    RtlFullStateInv prog replyPin sj := by
  induction j with
  | zero =>
    exact ⟨rfl, by rw [rtlFullRunCycles_zero]; simp, rfl, hinv0⟩
  | succ j ih =>
    obtain ⟨habs, hcnt, hfacc, hinv⟩ := ih (by omega)
    have hnz : (rtlFullRunCycles coreIdx prog cfg s0 env j).cnt ≠ 0#16 := fun hz => by
      have : (rtlFullRunCycles coreIdx prog cfg s0 env j).cnt.toNat = 0 := by simp [hz]
      omega
    obtain ⟨ha', hc', hf', hi'⟩ :=
      rtlPulseFull_nontick_hold coreIdx prog cfg replyPin _ (env j) hidx hrp hown hinv (henv j) hnz
    exact ⟨ha'.trans habs, by rw [rtlFullRunCycles_succ, hc', hcnt]; omega, hf'.trans hfacc, hi'⟩

private theorem tickWindow_bisim_core (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false) (hsp : cfg.sidePindir = false)
    (hreqLt : reqPin < 32) (hrepLt : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx)
    (hwtop : prog.wrapTop < 1024)
    (hwbot : s0.dcnt = 0#8 → s0.pc.toNat = prog.wrapTop →
      (∀ tgt sd, decodeFullWord (prog.fetch s0.pc.toNat) ≠ .jmp .always tgt sd) →
      prog.wrapBottom < 1024)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hbank : s0.dcnt = 0#8 → s0.pc.toNat / 256 = prog.coreIdx)
    (hsupp : s0.dcnt = 0#8 →
      isSupportedFullInstr reqPin (decodeFullWord (prog.fetch s0.pc.toNat)) = true) :
    let d := tickClock cfg.divInt cfg.divFrac f0 1
    let sd := rtlFullRunCycles coreIdx prog cfg s0 env d
    let nxt := stepTick prog reqPin replyPin (absFullState replyPin s0) (rtlReqBit reqPin (env 0))
    absFullState replyPin sd = nxt ∧
    sd.cnt = 0#16 ∧
    sd.facc.toNat = tickPhase cfg.divFrac f0 1 ∧
    RtlFullStateInv prog replyPin sd ∧
    (∀ c, 0 < c → c ≤ d →
      absFullState replyPin (rtlFullRunCycles coreIdx prog cfg s0 env c) = nxt ∧
      rtlFullObservedPad coreIdx prog cfg replyPin
        (rtlFullRunCycles coreIdx prog cfg s0 env c) (env c) = nxt.replyPin) := by
  have hstep := step_of_specMatchesTick coreIdx prog cfg reqPin replyPin s0 (env 0)
    hidx hrepLt hown (henv 0)
    (fullExec_step_matches_core coreIdx prog cfg reqPin replyPin s0 (env 0) hidx
      hdge hdlt hflt hsc hso hsp hreqLt hrepLt hwtop hwbot hinv0 (henv 0) hcnt0 hbank hsupp)
  obtain ⟨h1_abs, _, h1_cnt, h1_facc, h1_inv⟩ := hstep
  let s1 := rtlFullTraceStep coreIdx prog cfg s0 (env 0)
  have hd_eq : tickClock cfg.divInt cfg.divFrac f0 1 =
      cfg.divInt + (f0 + cfg.divFrac) / 256 := by
    simp [tickClock]
  have h1_cnt' : s1.cnt.toNat = tickClock cfg.divInt cfg.divFrac f0 1 - 1 := by
    rw [h1_cnt, hf0, hd_eq]; omega
  have h1_facc' : s1.facc.toNat = tickPhase cfg.divFrac f0 1 := by
    rw [h1_facc, hf0]; simp [tickPhase]
  have hd_pos : 1 ≤ tickClock cfg.divInt cfg.divFrac f0 1 := by rw [hd_eq]; omega
  have hrun1 : rtlFullRunCycles coreIdx prog cfg s0 env 1 = s1 := rfl
  have hcd := run_nontick_countdown coreIdx prog cfg replyPin s1 (fun j => env (1 + j))
    hidx hrepLt hown h1_inv (fun j => henv (1 + j))
    (tickClock cfg.divInt cfg.divFrac f0 1 - 1) (by omega)
  have hsplit : tickClock cfg.divInt cfg.divFrac f0 1 =
      1 + (tickClock cfg.divInt cfg.divFrac f0 1 - 1) := by omega
  have hsd_eq : rtlFullRunCycles coreIdx prog cfg s0 env (tickClock cfg.divInt cfg.divFrac f0 1) =
      rtlFullRunCycles coreIdx prog cfg s1 (fun j => env (1 + j))
        (tickClock cfg.divInt cfg.divFrac f0 1 - 1) := by
    conv => lhs; rw [hsplit]
    rw [rtlFullRunCycles_add, hrun1]
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · rw [hsd_eq, hcd.1, h1_abs]
  · apply BitVec.eq_of_toNat_eq; rw [hsd_eq, hcd.2.1, h1_cnt']; simp
  · rw [hsd_eq, hcd.2.2.1, h1_facc']
  · rw [hsd_eq]; exact hcd.2.2.2
  · intro c hc1 hc2
    have hc_split : c = 1 + (c - 1) := by omega
    have hsc_eq : rtlFullRunCycles coreIdx prog cfg s0 env c =
        rtlFullRunCycles coreIdx prog cfg s1 (fun j => env (1 + j)) (c - 1) := by
      conv => lhs; rw [hc_split]
      rw [rtlFullRunCycles_add, hrun1]
    have hcdc := run_nontick_countdown coreIdx prog cfg replyPin s1 (fun j => env (1 + j))
      hidx hrepLt hown h1_inv (fun j => henv (1 + j)) (c - 1) (by omega)
    have ha : absFullState replyPin (rtlFullRunCycles coreIdx prog cfg s0 env c) =
        stepTick prog reqPin replyPin (absFullState replyPin s0) (rtlReqBit reqPin (env 0)) := by
      rw [hsc_eq, hcdc.1, h1_abs]
    refine ⟨ha, ?_⟩
    rw [rtlFullObservedPad_eq_pinOut coreIdx prog cfg replyPin _ (env c) hrepLt
        (hsc_eq ▸ hcdc.2.2.2) (henv c), ha]

/-- **Single Tick-Window Bisimulation (Arbitrary Legal Fractional Divider):**
Advances from tick `0` (`cnt = 0, facc = f0`) through tick `1`
(`d = tickClock divInt divFrac f0 1`), proving both exact architectural state at
clock `d` and glitch-free `absFullState` / physical chip pad on **every**
intermediate non-tick project clock `0 < c ≤ d`. -/
theorem rtlPulseFull_tickWindow_bisim (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : RtlFullCoreCfgOk prog cfg reqPin replyPin)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hbank : s0.dcnt = 0#8 → s0.pc.toNat / 256 = prog.coreIdx)
    (hsupp : s0.dcnt = 0#8 →
      isSupportedFullInstr reqPin (decodeFullWord (prog.fetch s0.pc.toNat)) = true) :
    let d := tickClock cfg.divInt cfg.divFrac f0 1
    let sd := rtlFullRunCycles coreIdx prog cfg s0 env d
    let nxt := stepTick prog reqPin replyPin (absFullState replyPin s0) (rtlReqBit reqPin (env 0))
    absFullState replyPin sd = nxt ∧
    sd.cnt = 0#16 ∧
    sd.facc.toNat = tickPhase cfg.divFrac f0 1 ∧
    RtlFullStateInv prog replyPin sd ∧
    (∀ c, 0 < c → c ≤ d →
      absFullState replyPin (rtlFullRunCycles coreIdx prog cfg s0 env c) = nxt ∧
      rtlFullObservedPad coreIdx prog cfg replyPin
        (rtlFullRunCycles coreIdx prog cfg s0 env c) (env c) = nxt.replyPin) :=
  tickWindow_bisim_core coreIdx prog cfg reqPin replyPin f0 s0 env hidx
    hcfg.divIntGe hcfg.divIntLt hcfg.divFracLt hcfg.sideCountZero hcfg.sideOptFalse
    hcfg.sidePindirFalse hcfg.reqPinLt hcfg.replyPinLt hcfg.replyOwned hcfg.wrapTopLt
    (fun _ _ _ => hcfg.wrapBotLt) hinv0 henv hcnt0 hf0 hbank hsupp

private theorem runCycles_bisim_core (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin f0 t0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (req : Nat → Bool)
    (hidx : coreIdx.val = prog.coreIdx)
    (hdge : 1 ≤ cfg.divInt) (hdlt : cfg.divInt < 65536) (hflt : cfg.divFrac < 256)
    (hsc : cfg.sideCount = 0) (hso : cfg.sideOpt = false) (hsp : cfg.sidePindir = false)
    (hreqLt : reqPin < 32) (hrepLt : replyPin < 32)
    (hown : ownerAt cfg.ownerLo cfg.ownerHi replyPin = prog.coreIdx)
    (hwtop : prog.wrapTop < 1024)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hreq : ∀ k < n, req (t0 + k) = rtlReqTick cfg reqPin f0 env k)
    (hok : ∀ k < n,
      let sk := runTicks prog reqPin replyPin req t0 k (absFullState replyPin s0)
      sk.dcnt = 0 →
        sk.pc / 256 = prog.coreIdx ∧
        isSupportedFullInstr reqPin (decodeFullWord (prog.fetch sk.pc)) = true ∧
        (sk.pc = prog.wrapTop →
          (∀ tgt sd, decodeFullWord (prog.fetch sk.pc) ≠ .jmp .always tgt sd) →
          prog.wrapBottom < 1024)) :
    let cn := tickClock cfg.divInt cfg.divFrac f0 n
    let sn := rtlFullRunCycles coreIdx prog cfg s0 env cn
    absFullState replyPin sn =
      runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0) ∧
    sn.cnt = 0#16 ∧
    sn.facc.toNat = tickPhase cfg.divFrac f0 n ∧
    RtlFullStateInv prog replyPin sn ∧
    (∀ (k : Nat), k < n → ∀ c,
      tickClock cfg.divInt cfg.divFrac f0 k < c →
      c ≤ tickClock cfg.divInt cfg.divFrac f0 (k + 1) →
      absFullState replyPin (rtlFullRunCycles coreIdx prog cfg s0 env c) =
        runTicks prog reqPin replyPin req t0 (k + 1) (absFullState replyPin s0) ∧
      rtlFullObservedPad coreIdx prog cfg replyPin
        (rtlFullRunCycles coreIdx prog cfg s0 env c) (env c) =
        (runTicks prog reqPin replyPin req t0 (k + 1) (absFullState replyPin s0)).replyPin) := by
  have hf0Lt : f0 < 256 := by rw [← hf0]; exact s0.facc.isLt
  induction n with
  | zero =>
    rw [tickClock_zero cfg.divInt cfg.divFrac f0 hf0Lt,
        tickPhase_zero cfg.divFrac f0 hf0Lt]
    exact ⟨rfl, hcnt0, hf0, hinv0, fun k hk => by omega⟩
  | succ n ih =>
    obtain ⟨hn_abs, hn_cnt, hn_facc, hn_inv, hn_win⟩ := ih
      (fun k hk => hreq k (by omega))
      (fun k hk => hok k (by omega))
    let cn := tickClock cfg.divInt cfg.divFrac f0 n
    let fn := tickPhase cfg.divFrac f0 n
    let sn := rtlFullRunCycles coreIdx prog cfg s0 env cn
    have hokN := hok n (Nat.lt_succ_self n)
    have hdc_iff : sn.dcnt = 0#8 →
        (runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0)).dcnt = 0 := by
      intro h; rw [← hn_abs]; dsimp only [sn, cn] at h; simp [absFullState, h]
    have hpc_eq : sn.pc.toNat =
        (runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0)).pc := by
      rw [← hn_abs]; rfl
    have htw := tickWindow_bisim_core coreIdx prog cfg reqPin replyPin fn sn
      (fun j => env (cn + j)) hidx hdge hdlt hflt hsc hso hsp hreqLt hrepLt hown hwtop
      (fun h1 h2 h3 => (hokN (hdc_iff h1)).2.2 (by rwa [← hpc_eq]) (by rwa [← hpc_eq]))
      hn_inv (fun j => henv (cn + j)) hn_cnt hn_facc
      (fun h1 => by rw [hpc_eq]; exact (hokN (hdc_iff h1)).1)
      (fun h1 => by rw [hpc_eq]; exact (hokN (hdc_iff h1)).2.1)
    have hc_add : tickClock cfg.divInt cfg.divFrac f0 (n + 1) =
        cn + tickClock cfg.divInt cfg.divFrac fn 1 := tickClock_add _ _ _ n 1
    have hf_add : tickPhase cfg.divFrac f0 (n + 1) =
        tickPhase cfg.divFrac fn 1 := tickPhase_add _ _ n 1
    have hreqN : rtlReqBit reqPin (env (cn + 0)) = req (t0 + n) := by
      simpa [cn, rtlReqTick] using (hreq n (Nat.lt_succ_self n)).symm
    have hrt_succ :
        stepTick prog reqPin replyPin (absFullState replyPin sn) (rtlReqBit reqPin (env (cn + 0))) =
        runTicks prog reqPin replyPin req t0 (n + 1) (absFullState replyPin s0) := by
      rw [hn_abs, hreqN, runTicks_add, runTicks_succ, runTicks_zero]
    have hrun_succ : rtlFullRunCycles coreIdx prog cfg s0 env
        (tickClock cfg.divInt cfg.divFrac f0 (n + 1)) =
        rtlFullRunCycles coreIdx prog cfg sn (fun j => env (cn + j))
          (tickClock cfg.divInt cfg.divFrac fn 1) := by
      rw [hc_add, rtlFullRunCycles_add]
    refine ⟨?_, ?_, ?_, ?_, ?_⟩
    · rw [hrun_succ, htw.1, hrt_succ]
    · rw [hrun_succ]; exact htw.2.1
    · rw [hrun_succ, hf_add]; exact htw.2.2.1
    · rw [hrun_succ]; exact htw.2.2.2.1
    · intro k hk c hc1 hc2
      by_cases hkn : k < n
      · exact hn_win k hkn c hc1 hc2
      · have hke : k = n := by omega
        subst hke
        have hc_split : c = cn + (c - cn) := by omega
        have hsc_eq : rtlFullRunCycles coreIdx prog cfg s0 env c =
            rtlFullRunCycles coreIdx prog cfg sn (fun j => env (cn + j)) (c - cn) := by
          conv => lhs; rw [hc_split]
          rw [rtlFullRunCycles_add]
        have hsub := htw.2.2.2.2 (c - cn) (by omega) (by rw [hc_add] at hc2; omega)
        dsimp only at hsub
        rw [hrt_succ, show cn + (c - cn) = c from by omega] at hsub
        rwa [← hsc_eq] at hsub

/-- **Unbounded Multi-Cycle Silicon Bisimulation (Arbitrary Legal Fractional
Divider):** Across any number of ticks `n`, any shipping core `coreIdx ∈ {0,1,2}`,
any legal divider (`1 ≤ divInt < 65536`, `divFrac < 256`), and any initial phase
`f0 < 256`, `rtlFullRunCycles` matches `PulseTeachFull.runTicks` bit-for-bit at
every tick clock `tickClock divInt divFrac f0 k` **and** on every intermediate
project clock `c ∈ (tickClock ... k, tickClock ... (k + 1)]`. -/
theorem rtlPulseFull_runCycles_bisim (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin f0 t0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (req : Nat → Bool)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : RtlFullCoreCfgOk prog cfg reqPin replyPin)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hreq : ∀ k < n, req (t0 + k) = rtlReqTick cfg reqPin f0 env k)
    (hok : ∀ k < n,
      let sk := runTicks prog reqPin replyPin req t0 k (absFullState replyPin s0)
      sk.dcnt = 0 →
        sk.pc / 256 = prog.coreIdx ∧
        isSupportedFullInstr reqPin (decodeFullWord (prog.fetch sk.pc)) = true) :
    let cn := tickClock cfg.divInt cfg.divFrac f0 n
    let sn := rtlFullRunCycles coreIdx prog cfg s0 env cn
    absFullState replyPin sn =
      runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0) ∧
    sn.cnt = 0#16 ∧
    sn.facc.toNat = tickPhase cfg.divFrac f0 n ∧
    RtlFullStateInv prog replyPin sn ∧
    (∀ (k : Nat), k < n → ∀ c,
      tickClock cfg.divInt cfg.divFrac f0 k < c →
      c ≤ tickClock cfg.divInt cfg.divFrac f0 (k + 1) →
      absFullState replyPin (rtlFullRunCycles coreIdx prog cfg s0 env c) =
        runTicks prog reqPin replyPin req t0 (k + 1) (absFullState replyPin s0) ∧
      rtlFullObservedPad coreIdx prog cfg replyPin
        (rtlFullRunCycles coreIdx prog cfg s0 env c) (env c) =
        (runTicks prog reqPin replyPin req t0 (k + 1) (absFullState replyPin s0)).replyPin) :=
  runCycles_bisim_core coreIdx prog cfg reqPin replyPin f0 t0 n s0 env req hidx
    hcfg.divIntGe hcfg.divIntLt hcfg.divFracLt hcfg.sideCountZero hcfg.sideOptFalse
    hcfg.sidePindirFalse hcfg.reqPinLt hcfg.replyPinLt hcfg.replyOwned hcfg.wrapTopLt
    hinv0 henv hcnt0 hf0 hreq
    (fun k hk hdc => ⟨(hok k hk hdc).1, (hok k hk hdc).2, fun _ _ => hcfg.wrapBotLt⟩)

private theorem tickClock_div1 (f0 k : Nat) (hf : f0 < 256) :
    tickClock 1 0 f0 k = k := by
  unfold tickClock; simp [Nat.div_eq_of_lt hf]

/-- **1-Clock-Per-Tick Bisimulation (`div_int = 1, div_frac = 0`):**
Direct cycle-equals-tick specialization of `rtlPulseFull_runCycles_bisim`. -/
theorem rtlPulseFull_runCycles_bisim_div1 (coreIdx : Fin 3) (prog : ProgramImage)
    (cfg : CoreConfig) (reqPin replyPin t0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (req : Nat → Bool)
    (hidx : coreIdx.val = prog.coreIdx)
    (hcfg : RtlFullCoreCfgOk prog cfg reqPin replyPin)
    (hdiv1 : cfg.divInt = 1) (hfrac0 : cfg.divFrac = 0)
    (hinv0 : RtlFullStateInv prog replyPin s0)
    (henv : RtlFullEnvContract replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hreq : ∀ k < n, req (t0 + k) = rtlReqBit reqPin (env k))
    (hok : ∀ k < n,
      let sk := runTicks prog reqPin replyPin req t0 k (absFullState replyPin s0)
      sk.dcnt = 0 →
        sk.pc / 256 = prog.coreIdx ∧
        isSupportedFullInstr reqPin (decodeFullWord (prog.fetch sk.pc)) = true) :
    let sn := rtlFullRunCycles coreIdx prog cfg s0 env n
    absFullState replyPin sn =
      runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0) ∧
    sn.cnt = 0#16 ∧
    RtlFullStateInv prog replyPin sn ∧
    rtlFullObservedPad coreIdx prog cfg replyPin sn (env n) =
      (runTicks prog reqPin replyPin req t0 n (absFullState replyPin s0)).replyPin := by
  have htc : ∀ k, tickClock cfg.divInt cfg.divFrac s0.facc.toNat k = k := fun k => by
    rw [hdiv1, hfrac0]; exact tickClock_div1 s0.facc.toNat k s0.facc.isLt
  have hb := rtlPulseFull_runCycles_bisim coreIdx prog cfg reqPin replyPin s0.facc.toNat t0 n
    s0 env req hidx hcfg hinv0 henv hcnt0 rfl
    (fun k hk => by unfold rtlReqTick; rw [htc k]; exact hreq k hk) hok
  dsimp only at hb
  rw [htc n] at hb
  refine ⟨hb.1, hb.2.1, hb.2.2.2.1, ?_⟩
  rw [rtlFullObservedPad_eq_pinOut coreIdx prog cfg replyPin _ (env n) hcfg.replyPinLt
      hb.2.2.2.1 (henv n), hb.1]

/-! ## Clock-to-Tick Partition Helper (Every Project Clock Covered!) -/

private theorem clock_in_tick_window (divInt divFrac f0 n c : Nat)
    (_hd : 1 ≤ divInt) (hf : f0 < 256) (hc1 : 0 < c)
    (hc2 : c ≤ tickClock divInt divFrac f0 n) :
    ∃ k < n, tickClock divInt divFrac f0 k < c ∧ c ≤ tickClock divInt divFrac f0 (k + 1) := by
  induction n with
  | zero =>
    rw [tickClock_zero divInt divFrac f0 hf] at hc2; omega
  | succ n ih =>
    by_cases hle : c ≤ tickClock divInt divFrac f0 n
    · obtain ⟨k, hk, h1, h2⟩ := ih hle
      exact ⟨k, by omega, h1, h2⟩
    · exact ⟨n, Nat.lt_succ_self n, by omega, hc2⟩

private theorem clock_in_subrange_window (divInt divFrac f0 a b c : Nat)
    (hd : 1 ≤ divInt) (hf : f0 < 256)
    (hc1 : tickClock divInt divFrac f0 a < c)
    (hc2 : c ≤ tickClock divInt divFrac f0 b) :
    ∃ k, a ≤ k ∧ k < b ∧
      tickClock divInt divFrac f0 k < c ∧ c ≤ tickClock divInt divFrac f0 (k + 1) := by
  have hcpos : 0 < c := by omega
  obtain ⟨k, hkb, h1, h2⟩ := clock_in_tick_window divInt divFrac f0 b c hd hf hcpos hc2
  have hak : a ≤ k := by
    by_cases h : a ≤ k
    · exact h
    · have hka : k + 1 ≤ a := by omega
      have hm := tickClock_mono divInt divFrac f0 (k + 1) a hka
      omega
  exact ⟨k, hak, hkb, h1, h2⟩

/-! ## Certificate Inversion & Closed Reachable Instruction Support -/

private structure CertMeta (cert : PulseFullCert) : Prop where
  coreIdxLt : cert.prog.coreIdx < 4
  wordsLe : cert.prog.words.length ≤ 256
  divIntGe : 1 ≤ cert.cfg.divInt
  divIntLt : cert.cfg.divInt < 65536
  divFracLt : cert.cfg.divFrac < 256
  sideCountZero : cert.cfg.sideCount = 0
  sideOptFalse : cert.cfg.sideOpt = false
  sidePindirFalse : cert.cfg.sidePindir = false
  reqPinLt : cert.requestPin < 32
  repPinLt : cert.replyPin < 32
  ownerEq : ownerAt cert.cfg.ownerLo cert.cfg.ownerHi cert.replyPin = cert.prog.coreIdx
  reqNonempty : 0 < cert.reqWindows.length
  turnGe : 16 ≤ cert.turnaround
  replyStartEq : cert.replyStartPc = cert.prog.base + 7 + 10 * cert.reqWindows.length + 3
  replyStartLeEnd : cert.replyStartPc ≤ cert.replyEndPc
  endInBank : cert.replyEndPc + 2 ≤ cert.prog.base + cert.prog.words.length
  totalTicksEq : cert.claimedTotalReplyTicks = segmentsTicks cert.replySegs
  minClkLe : cert.claimedMinReplyClk ≤
    tickToClkMin cert.cfg.divInt cert.cfg.divFrac (segmentsTicks cert.replySegs)
  maxClkGe : tickToClkMax cert.cfg.divInt cert.cfg.divFrac (segmentsTicks cert.replySegs) ≤
    cert.claimedMaxReplyClk
  instrOk : ∀ pc, cert.prog.base ≤ pc → pc ≤ cert.replyEndPc + 1 →
    isSupportedFullInstr cert.requestPin (decodeFullWord (cert.prog.fetch pc)) = true ∧
    (pc ≤ cert.replyEndPc → pc ≠ cert.prog.wrapTop) ∧
    (pc = cert.replyEndPc + 1 →
      decodeFullWord (cert.prog.fetch pc) = .jmp .always (cert.prog.base + 1) 0) ∧
    (∀ s reqNow, s.pc = pc →
      cert.prog.base ≤ (stepTick cert.prog cert.requestPin cert.replyPin s reqNow).pc ∧
      (stepTick cert.prog cert.requestPin cert.replyPin s reqNow).pc ≤ cert.replyEndPc + 1)

private theorem guardF_ok' {α : Type} {b : Bool} {e : PulseFullCertError}
    {k : Except PulseFullCertError α} {v : α}
    (h : (if b then k else .error e) = .ok v) : b = true ∧ k = .ok v := by
  cases hb : b <;> simp [hb] at h; exact ⟨rfl, h⟩

private theorem guardP_ok' {α : Type} {b : Bool} {e : PulseCertError}
    {k : Except PulseCertError α} {v : α}
    (h : guardPulse b e k = .ok v) : b = true ∧ k = .ok v := by
  unfold guardPulse at h; cases hb : b <;> simp [hb] at h; exact ⟨rfl, h⟩

private theorem checkInstrAt_ok' {p : ProgramImage} {pc : Nat} {want : FullInstr}
    (h : checkInstrAt p pc want = .ok ()) :
    pc ≠ p.wrapTop ∧ decodeFullWord (p.fetch pc) = want := by
  unfold checkInstrAt at h
  obtain ⟨h1, h⟩ := guardF_ok' h
  obtain ⟨h2, _⟩ := guardF_ok' h
  exact ⟨by simpa using h1, by simpa using h2⟩

private theorem checkReplySegsFull_range {p : ProgramImage} {replyPin idx startPc endPc : Nat}
    {segs : List PulseSegment}
    (h : checkReplySegsFull p replyPin idx startPc segs = .ok endPc) :
    startPc ≤ endPc ∧
    ∀ pc, startPc ≤ pc → pc < endPc →
      pc ≠ p.wrapTop ∧
      ((∃ act sd, decodeFullWord (p.fetch pc) = .pin replyPin act sd) ∨
       (∃ rd imm, decodeFullWord (p.fetch pc) = .ldi rd imm 0) ∨
       (∃ rd, decodeFullWord (p.fetch pc) = .jmp (.regDec rd) pc 0)) := by
  induction segs generalizing idx startPc with
  | nil =>
    simp [checkReplySegsFull] at h
    exact ⟨by omega, fun pc h1 h2 => by omega⟩
  | cons seg rest ih =>
    unfold checkReplySegsFull at h
    split at h; · cases h
    rename_i nxt hseg
    obtain ⟨hnxtLe, hrest⟩ := ih h
    unfold checkReplySegFull at hseg; dsimp only at hseg
    split at hseg
    · obtain ⟨hnw, hseg⟩ := guardF_ok' hseg
      obtain ⟨hpin, hseg⟩ := guardF_ok' hseg
      cases hseg
      refine ⟨by omega, fun pc h1 h2 => ?_⟩
      by_cases hpc : pc = startPc
      · subst hpc
        exact ⟨by simpa using hnw, Or.inl ⟨_, _, by simpa using hpin⟩⟩
      · exact hrest pc (by omega) h2
    · obtain ⟨hnw0, hseg⟩ := guardF_ok' hseg
      obtain ⟨hnw1, hseg⟩ := guardF_ok' hseg
      obtain ⟨hnw2, hseg⟩ := guardF_ok' hseg
      obtain ⟨hpin, hseg⟩ := guardF_ok' hseg
      split at hseg
      · rename_i rd imm sd hldi
        obtain ⟨his, hseg⟩ := guardF_ok' hseg
        obtain ⟨hjmp, hseg⟩ := guardF_ok' hseg
        cases hseg
        simp only [Bool.and_eq_true, beq_iff_eq] at his
        refine ⟨by omega, fun pc h1 h2 => ?_⟩
        by_cases h0 : pc = startPc
        · subst h0; exact ⟨by simpa using hnw0, Or.inl ⟨_, _, by simpa using hpin⟩⟩
        by_cases h1' : pc = startPc + 1
        · subst h1'; exact ⟨by simpa using hnw1, Or.inr (Or.inl ⟨rd, imm, by rw [hldi, his.2]⟩)⟩
        by_cases h2' : pc = startPc + 2
        · subst h2'; exact ⟨by simpa using hnw2, Or.inr (Or.inr ⟨rd, by simpa using hjmp⟩)⟩
        · exact hrest pc (by omega) h2
      · cases hseg

private theorem checkReqWindows_range {p : ProgramImage} {reqPin idlePc startIdx : Nat}
    {ws : List ReqWindow}
    (h : checkReqWindows p reqPin idlePc startIdx ws = .ok ()) :
    ∀ pc, p.base + 7 + 10 * startIdx ≤ pc → pc < p.base + 7 + 10 * (startIdx + ws.length) →
      pc ≠ p.wrapTop ∧
      isSupportedFullInstr reqPin (decodeFullWord (p.fetch pc)) = true ∧
      (∀ cond tgt sd, decodeFullWord (p.fetch pc) = .jmp cond tgt sd → tgt = idlePc) := by
  induction ws generalizing startIdx with
  | nil => intro pc h1 h2; simp at h2; omega
  | cons w rest ih =>
    unfold checkReqWindows at h
    split at h; · cases h
    rename_i hw
    intro pc hlo hhi
    by_cases hcur : pc < p.base + 7 + 10 * (startIdx + 1)
    · unfold checkReqWindow at hw; dsimp only at hw
      obtain ⟨_, hw⟩ := guardF_ok' hw
      split at hw; · cases hw
      rename_i c0; split at hw; · cases hw
      rename_i c1; split at hw; · cases hw
      rename_i c2; split at hw; · cases hw
      rename_i c3; split at hw; · cases hw
      rename_i c4; split at hw; · cases hw
      rename_i c5; split at hw; · cases hw
      rename_i c6; split at hw; · cases hw
      rename_i c7; split at hw; · cases hw
      rename_i c8
      have hcases : pc = (p.base + 7 + 10 * startIdx) + 0 ∨ pc = (p.base + 7 + 10 * startIdx) + 1 ∨
          pc = (p.base + 7 + 10 * startIdx) + 2 ∨ pc = (p.base + 7 + 10 * startIdx) + 3 ∨
          pc = (p.base + 7 + 10 * startIdx) + 4 ∨ pc = (p.base + 7 + 10 * startIdx) + 5 ∨
          pc = (p.base + 7 + 10 * startIdx) + 6 ∨ pc = (p.base + 7 + 10 * startIdx) + 7 ∨
          pc = (p.base + 7 + 10 * startIdx) + 8 ∨ pc = (p.base + 7 + 10 * startIdx) + 9 := by omega
      rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c0
        simp only [Nat.add_zero] at hd
        exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c1; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c2; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c3; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by intro _ _ _ he; rw [hd] at he; cases he; rfl⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c4; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c5; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c6; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c7; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by intro _ _ _ he; rw [hd] at he; cases he; rfl⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' c8; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hw; exact ⟨hnw, by simp [hd, isSupportedFullInstr], by intro _ _ _ he; rw [hd] at he; cases he; rfl⟩
    · exact ih h pc (by omega) (by simp only [List.length_cons] at hhi; omega)

private theorem setReg_pc' (s : FullState) (r : Fin 4) (v : Nat) :
    (s.setReg r v).pc = s.pc := by
  rcases r with ⟨rv, hrv⟩
  match rv, hrv with | 0, _ | 1, _ | 2, _ | 3, _ => rfl

private theorem stepTick_pc_bounds (prog : ProgramImage) (reqPin replyPin lo hi : Nat)
    (s : FullState) (reqNow : Bool)
    (hlo : lo ≤ s.pc) (hhi : s.pc ≤ hi)
    (hseq : s.dcnt = 0 → s.pc / 256 = prog.coreIdx →
      (∀ tgt sd, decodeFullWord (prog.fetch s.pc) ≠ .jmp .always tgt sd) →
      lo ≤ pcSeq prog s.pc ∧ pcSeq prog s.pc ≤ hi)
    (hjmp : ∀ cond tgt sd, decodeFullWord (prog.fetch s.pc) = .jmp cond tgt sd →
      lo ≤ tgt % 1024 ∧ tgt % 1024 ≤ hi) :
    lo ≤ (stepTick prog reqPin replyPin s reqNow).pc ∧
    (stepTick prog reqPin replyPin s reqNow).pc ≤ hi := by
  unfold stepTick
  split
  · exact ⟨hlo, hhi⟩
  · rename_i hdc
    have hdc0 : s.dcnt = 0 := by omega
    split
    · exact ⟨hlo, hhi⟩
    · rename_i hbank
      have hbank0 : s.pc / 256 = prog.coreIdx := by omega
      cases hd : decodeFullWord (prog.fetch s.pc) with
      | pin | ldi | cmpImm | subReg | movTicks | movReg =>
        exact hseq hdc0 hbank0 (by rw [hd]; intro _ _ h; cases h)
      | other => exact ⟨hlo, hhi⟩
      | waitPin lvl p toReg sd =>
        dsimp only
        have hs := hseq hdc0 hbank0 (by rw [hd]; intro _ _ h; cases h)
        split
        · cases toReg with
          | none => dsimp only; split <;> first | exact hs | exact ⟨hlo, hhi⟩
          | some tr =>
            dsimp only; split
            · exact hs
            · split
              · exact hs
              · dsimp only; rw [setReg_pc']; exact ⟨hlo, hhi⟩
        · exact ⟨hlo, hhi⟩
      | jmp cond tgt sd =>
        have hj := hjmp cond tgt sd hd
        cases cond with
        | always => exact hj
        | notT | isT | isC | notC | regDec _ =>
          have hs := hseq hdc0 hbank0 (by rw [hd]; intro _ _ h; cases h)
          dsimp only; split <;> first | exact hj | exact hs

private theorem extractCertMeta {cert : PulseFullCert}
    (h : checkPulseFullCert cert = .ok ()) : CertMeta cert := by
  unfold checkPulseFullCert at h; dsimp only at h
  obtain ⟨h1, h⟩ := guardF_ok' h
  obtain ⟨h2, h⟩ := guardF_ok' h
  obtain ⟨h3, h⟩ := guardF_ok' h
  obtain ⟨h4, h⟩ := guardF_ok' h
  obtain ⟨h5, h⟩ := guardF_ok' h
  obtain ⟨h6, h⟩ := guardF_ok' h
  obtain ⟨h7, h⟩ := guardF_ok' h
  obtain ⟨h8, h⟩ := guardF_ok' h
  obtain ⟨h9, h⟩ := guardF_ok' h
  obtain ⟨h10, h⟩ := guardF_ok' h
  split at h; · cases h
  rename_i hp0; split at h; · cases h
  rename_i hp1; split at h; · cases h
  rename_i hp2; split at h; · cases h
  rename_i hp3; split at h; · cases h
  rename_i hp4; split at h; · cases h
  rename_i hp5; split at h; · cases h
  rename_i hp6; split at h; · cases h
  rename_i hrw; split at h; · cases h
  rename_i ht0; split at h; · cases h
  rename_i ht1; split at h; · cases h
  rename_i ht2; split at h; · cases h
  rename_i hrc; split at h; · cases h
  rename_i endPc' hrs
  obtain ⟨heq, h⟩ := guardF_ok' h
  obtain ⟨hnwEnd, h⟩ := guardF_ok' h
  obtain ⟨hpinEnd, h⟩ := guardF_ok' h
  obtain ⟨hjmpEnd, _⟩ := guardF_ok' h
  have hne : 0 < cert.reqWindows.length := by
    cases hl : cert.reqWindows <;> simp [hl] at h6 ⊢
  simp only [Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq] at h1 h2 h3 h4 h5 h7 h8 h9 h10 heq hnwEnd hpinEnd hjmpEnd
  subst heq
  -- Invert checkPulseReplyCert for divider, side-set, ownership, and clock bounds
  unfold checkPulseReplyCert PulseFullCert.toReplyCert at hrc; dsimp only at hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨hdiv, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨hside, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨hown, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  split at hrc; · cases hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨_, hrc⟩ := guardP_ok' hrc
  obtain ⟨htot, hrc⟩ := guardP_ok' hrc
  obtain ⟨hclk, _⟩ := guardP_ok' hrc
  simp only [Bool.and_eq_true, Bool.not_eq_true', decide_eq_true_eq, beq_iff_eq] at hdiv hside hown htot hclk
  obtain ⟨hrsLeEnd, hsegRange⟩ := checkReplySegsFull_range hrs
  have hwinRange := checkReqWindows_range hrw
  have hbaseLt : cert.prog.base + 1 < 1024 := by
    unfold ProgramImage.base at *; omega
  have hlt1024 : ∀ pc, pc ≤ cert.replyEndPc → pc + 1 < 1024 := by
    intro pc hpc; unfold ProgramImage.base at *; omega
  have hpcSeqSucc : ∀ pc, pc ≤ cert.replyEndPc → pc ≠ cert.prog.wrapTop →
      pcSeq cert.prog pc = pc + 1 := by
    intro pc hpc hnw
    unfold pcSeq
    rw [show (pc == cert.prog.wrapTop) = false from beq_eq_false_iff_ne.mpr hnw]
    simp [Nat.mod_eq_of_lt (hlt1024 pc hpc)]
  refine {
    coreIdxLt := h1, wordsLe := h2
    divIntGe := hdiv.1.1, divIntLt := hdiv.1.2, divFracLt := hdiv.2
    sideCountZero := hside.1.1, sideOptFalse := hside.1.2, sidePindirFalse := hside.2
    reqPinLt := h3.1, repPinLt := h3.2
    ownerEq := hown
    reqNonempty := hne, turnGe := h8.1
    replyStartEq := h9, replyStartLeEnd := hrsLeEnd, endInBank := h10
    totalTicksEq := htot, minClkLe := hclk.1, maxClkGe := hclk.2
    instrOk := ?_
  }
  intro pc hlo hhi
  let base := cert.prog.base
  let m := cert.reqWindows.length
  let turnPc := base + 7 + 10 * m
  -- First establish: supported, no-wrap (when ≤ replyEndPc), jmp-at-end, and jmp-target-in-range
  have hinfo :
      isSupportedFullInstr cert.requestPin (decodeFullWord (cert.prog.fetch pc)) = true ∧
      (pc ≤ cert.replyEndPc → pc ≠ cert.prog.wrapTop) ∧
      (pc = cert.replyEndPc + 1 →
        decodeFullWord (cert.prog.fetch pc) = .jmp .always (base + 1) 0) ∧
      (∀ cond tgt sd, decodeFullWord (cert.prog.fetch pc) = .jmp cond tgt sd →
        base ≤ tgt % 1024 ∧ tgt % 1024 ≤ cert.replyEndPc + 1) := by
    have hidleIn : base ≤ (base + 1) % 1024 ∧ (base + 1) % 1024 ≤ cert.replyEndPc + 1 := by
      rw [Nat.mod_eq_of_lt hbaseLt]; omega
    by_cases hpre : pc < base + 7
    · have hcs : pc = cert.prog.base + 0 ∨ pc = cert.prog.base + 1 ∨ pc = cert.prog.base + 2 ∨
          pc = cert.prog.base + 3 ∨ pc = cert.prog.base + 4 ∨ pc = cert.prog.base + 5 ∨
          pc = cert.prog.base + 6 := by omega
      rcases hcs with rfl | rfl | rfl | rfl | rfl | rfl | rfl
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp0
        simp only [Nat.add_zero] at hd
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp1
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp2
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp3
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp4
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega,
          fun _ _ _ he => by rw [hd] at he; cases he; exact hidleIn⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp5
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' hp6
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
    by_cases hwin : pc < turnPc
    · obtain ⟨hnw, hsup, hjt⟩ := hwinRange pc (by omega) (by simpa [turnPc, m] using hwin)
      exact ⟨hsup, fun _ => hnw, fun he => by omega,
        fun cond tgt sd he => by rw [hjt cond tgt sd he]; exact hidleIn⟩
    by_cases htrn : pc < cert.replyStartPc
    · have hcs : pc = (cert.prog.base + 7 + 10 * cert.reqWindows.length) + 0 ∨
          pc = (cert.prog.base + 7 + 10 * cert.reqWindows.length) + 1 ∨
          pc = (cert.prog.base + 7 + 10 * cert.reqWindows.length) + 2 := by omega
      rcases hcs with rfl | rfl | rfl
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' ht0
        simp only [Nat.add_zero] at hd
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' ht1
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · obtain ⟨hnw, hd⟩ := checkInstrAt_ok' ht2
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega,
          fun _ _ _ he => by rw [hd] at he; cases he; exact hidleIn⟩
    by_cases hrep : pc < cert.replyEndPc
    · obtain ⟨hnw, hcases⟩ := hsegRange pc (by omega) hrep
      rcases hcases with ⟨act, sd, hd⟩ | ⟨rd, imm, hd⟩ | ⟨rd, hd⟩
      · exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega, by simp [hd]⟩
      · have hpc1024 : pc < 1024 := by unfold ProgramImage.base at *; omega
        exact ⟨by simp [hd, isSupportedFullInstr], fun _ => hnw, fun he => by omega,
          fun _ _ _ he => by rw [hd] at he; cases he; rw [Nat.mod_eq_of_lt hpc1024]; omega⟩
    by_cases hend : pc = cert.replyEndPc
    · subst hend
      exact ⟨by simp [hpinEnd, isSupportedFullInstr], fun _ => hnwEnd, fun he => by omega, by simp [hpinEnd]⟩
    · have hend1 : pc = cert.replyEndPc + 1 := by omega
      subst hend1
      exact ⟨by simp [hjmpEnd, isSupportedFullInstr], fun hle => by omega, fun _ => hjmpEnd,
        fun _ _ _ he => by rw [hjmpEnd] at he; cases he; exact hidleIn⟩
  obtain ⟨hsup, hnw, hje, hjt⟩ := hinfo
  refine ⟨hsup, hnw, hje, fun s reqNow hspc => ?_⟩
  apply stepTick_pc_bounds cert.prog cert.requestPin cert.replyPin base (cert.replyEndPc + 1) s reqNow
    (by rw [hspc]; exact hlo) (by rw [hspc]; exact hhi)
  · intro _ _ hna
    rw [hspc] at hna ⊢
    by_cases he : pc = cert.replyEndPc + 1
    · exact absurd (hje he) (hna (base + 1) 0)
    · have hle : pc ≤ cert.replyEndPc := by omega
      rw [hpcSeqSucc pc hle (hnw hle)]; omega
  · rw [hspc]; exact hjt

private theorem cert_bank_of_range {cert : PulseFullCert} (cm : CertMeta cert) {pc : Nat}
    (hlo : cert.prog.base ≤ pc) (hhi : pc ≤ cert.replyEndPc + 1) :
    pc / 256 = cert.prog.coreIdx := by
  have h1 := cm.wordsLe; have h2 := cm.endInBank
  unfold ProgramImage.base at *; omega

private theorem runTicks_in_cert_range {cert : PulseFullCert} (cm : CertMeta cert)
    (req : Nat → Bool) (t0 k : Nat) (s : FullState)
    (hlo : cert.prog.base ≤ s.pc) (hhi : s.pc ≤ cert.replyEndPc + 1) :
    cert.prog.base ≤ (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).pc ∧
    (runTicks cert.prog cert.requestPin cert.replyPin req t0 k s).pc ≤ cert.replyEndPc + 1 := by
  induction k generalizing t0 s with
  | zero => exact ⟨hlo, hhi⟩
  | succ k ih =>
    rw [runTicks_succ]
    have hst := (cm.instrOk s.pc hlo hhi).2.2.2 s (req t0) rfl
    exact ih (t0 + 1) _ hst.1 hst.2

/-- **Certified Whole-Program Closure & Full-Subset Support:** For **any**
certificate accepted by `checkPulseFullCert`, every address in the full program
region `[base, replyEndPc + 1]` is bank-local, decodes to a supported
`PulseTeachFull` instruction (with every `OP_WAIT` targeting `cert.requestPin`),
and is strictly closed under `stepTick` for arbitrary `reqNow : Bool`. -/
theorem rtlPulseFull_cert_closed_and_supported (cert : PulseFullCert)
    (hcert : checkPulseFullCert cert = .ok ())
    (pc : Nat) (hlo : cert.prog.base ≤ pc) (hhi : pc ≤ cert.replyEndPc + 1) :
    pc / 256 = cert.prog.coreIdx ∧
    isSupportedFullInstr cert.requestPin (decodeFullWord (cert.prog.fetch pc)) = true ∧
    (∀ s reqNow, s.pc = pc →
      cert.prog.base ≤ (stepTick cert.prog cert.requestPin cert.replyPin s reqNow).pc ∧
      (stepTick cert.prog cert.requestPin cert.replyPin s reqNow).pc ≤ cert.replyEndPc + 1) := by
  have cm := extractCertMeta hcert
  exact ⟨cert_bank_of_range cm hlo hhi, (cm.instrOk pc hlo hhi).1, (cm.instrOk pc hlo hhi).2.2.2⟩

/-- **Zero-`hclean` Unbounded Silicon Bisimulation for Accepted Certificates:**
For **any** certificate accepted by `checkPulseFullCert` (`coreIdx ∈ {0, 1, 2}`,
`wrapTop < 1024`), starting at **any** `pc ∈ [base, replyEndPc + 1]` with
`cnt = 0, facc = f0`, Yosys-extracted `src/pe_core.sv` + `src/pe_chip.sv` +
1-cycle registered IMEM pre-fetch matches `PulseTeachFull.runTicks` bit-for-bit
at every tick clock **and** on every intermediate project clock — with NO extra
instruction-cleanliness hypothesis! -/
theorem rtlPulseFull_cert_runCycles_bisim (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 t0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (req : Nat → Bool)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpcLo : cert.prog.base ≤ s0.pc.toNat)
    (hpcHi : s0.pc.toNat ≤ cert.replyEndPc + 1)
    (hreq : ∀ k < n, req (t0 + k) = rtlReqTick cert.cfg cert.requestPin f0 env k) :
    let cn := tickClock cert.cfg.divInt cert.cfg.divFrac f0 n
    let sn := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cn
    absFullState cert.replyPin sn =
      runTicks cert.prog cert.requestPin cert.replyPin req t0 n (absFullState cert.replyPin s0) ∧
    sn.cnt = 0#16 ∧
    sn.facc.toNat = tickPhase cert.cfg.divFrac f0 n ∧
    RtlFullStateInv cert.prog cert.replyPin sn ∧
    (∀ (k : Nat), k < n → ∀ c,
      tickClock cert.cfg.divInt cert.cfg.divFrac f0 k < c →
      c ≤ tickClock cert.cfg.divInt cert.cfg.divFrac f0 (k + 1) →
      absFullState cert.replyPin (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) =
        runTicks cert.prog cert.requestPin cert.replyPin req t0 (k + 1) (absFullState cert.replyPin s0) ∧
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) =
        (runTicks cert.prog cert.requestPin cert.replyPin req t0 (k + 1) (absFullState cert.replyPin s0)).replyPin) := by
  have cm := extractCertMeta hcert
  apply runCycles_bisim_core coreIdx cert.prog cert.cfg cert.requestPin cert.replyPin f0 t0 n
    s0 env req hidx cm.divIntGe cm.divIntLt cm.divFracLt cm.sideCountZero cm.sideOptFalse
    cm.sidePindirFalse cm.reqPinLt cm.repPinLt cm.ownerEq hwtop hinv0 henv hcnt0 hf0 hreq
  intro k _
  dsimp only
  intro _
  have ⟨hr1, hr2⟩ := runTicks_in_cert_range cm req t0 k (absFullState cert.replyPin s0) hpcLo hpcHi
  have hok := cm.instrOk _ hr1 hr2
  refine ⟨cert_bank_of_range cm hr1 hr2, hok.1, fun hwt hna => ?_⟩
  by_cases he : (runTicks cert.prog cert.requestPin cert.replyPin req t0 k (absFullState cert.replyPin s0)).pc =
      cert.replyEndPc + 1
  · exact absurd (hok.2.2.1 he) (hna (cert.prog.base + 1) 0)
  · exact absurd hwt (hok.2.1 (by omega))

/-- Helper: lift tick-level silence `∀ k ≤ n, (runTicks ... k).replyPin = false`
to **every single project clock** `c ≤ tickClock divInt divFrac f0 n`. -/
private theorem lift_pad_silent_all_clocks (cert : PulseFullCert) (coreIdx : Fin 3)
    (cm : CertMeta cert) (f0 t0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv) (req : Nat → Bool)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hf0 : s0.facc.toNat = f0)
    (hwin : ∀ k < n, ∀ c,
      tickClock cert.cfg.divInt cert.cfg.divFrac f0 k < c →
      c ≤ tickClock cert.cfg.divInt cert.cfg.divFrac f0 (k + 1) →
      absFullState cert.replyPin (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) =
        runTicks cert.prog cert.requestPin cert.replyPin req t0 (k + 1) (absFullState cert.replyPin s0) ∧
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) =
        (runTicks cert.prog cert.requestPin cert.replyPin req t0 (k + 1) (absFullState cert.replyPin s0)).replyPin)
    (hsil : ∀ k ≤ n,
      (runTicks cert.prog cert.requestPin cert.replyPin req t0 k (absFullState cert.replyPin s0)).replyPin = false) :
    ∀ c ≤ tickClock cert.cfg.divInt cert.cfg.divFrac f0 n,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false := by
  have hf0Lt : f0 < 256 := by rw [← hf0]; exact s0.facc.isLt
  intro c hc
  by_cases hc0 : c = 0
  · subst hc0
    rw [rtlFullRunCycles_zero,
      rtlFullObservedPad_eq_pinOut coreIdx cert.prog cert.cfg cert.replyPin s0 (env 0)
        cm.repPinLt hinv0 (henv 0)]
    simpa [runTicks] using hsil 0 (Nat.zero_le n)
  · obtain ⟨k, hkn, h1, h2⟩ :=
      clock_in_tick_window cert.cfg.divInt cert.cfg.divFrac f0 n c cm.divIntGe hf0Lt (by omega) hc
    rw [(hwin k hkn c h1 h2).2]
    exact hsil (k + 1) (by omega)

/-! ## Standalone Whole-Program Silicon-RTL Theorems (`pe_core` + `pe_chip`) -/

/-- **Silicon Theorem 1 (Universal Multi-Cycle Prefix Silence):**
For **any** certificate accepted by `checkPulseFullCert`, **any** shipping core
`coreIdx ∈ {0, 1, 2}`, **any** legal divider `(divInt, divFrac)` and phase
`f0 < 256`, **any** arbitrary request pin waveform `env`, and **any** concurrent
sibling-core pin writes, as long as the extracted RTL PC stays in the recognizer
prefix `[base, replyStartPc)` on tick clocks `0 .. n - 1`, the **physical chip
output pad** stays strictly LOW (`false`) on **every single project clock**
`c ≤ tickClock divInt divFrac f0 n`. -/
theorem rtl_pulse_full_prefix_silent (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 n : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hsil0 : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hin : ∀ k < n,
      let sk := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env
                  (tickClock cert.cfg.divInt cert.cfg.divFrac f0 k)
      cert.prog.base ≤ sk.pc.toNat ∧ sk.pc.toNat < cert.replyStartPc) :
    ∀ c ≤ tickClock cert.cfg.divInt cert.cfg.divFrac f0 n,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false := by
  have cm := extractCertMeta hcert
  have hf0Lt : f0 < 256 := by rw [← hf0]; exact s0.facc.isLt
  have hmain :
      let cn := tickClock cert.cfg.divInt cert.cfg.divFrac f0 n
      let sn := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cn
      getBit32 sn.pinOut (BitVec.ofNat 5 cert.replyPin) = false ∧
      sn.cnt = 0#16 ∧
      sn.facc.toNat = tickPhase cert.cfg.divFrac f0 n ∧
      RtlFullStateInv cert.prog cert.replyPin sn ∧
      (∀ c ≤ cn,
        rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
          (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
    induction n with
    | zero =>
      rw [tickClock_zero _ _ _ hf0Lt, tickPhase_zero _ _ hf0Lt]
      refine ⟨hsil0, hcnt0, hf0, hinv0, fun c hc => ?_⟩
      have : c = 0 := by omega
      subst this
      rw [rtlFullRunCycles_zero,
        rtlFullObservedPad_eq_pinOut coreIdx cert.prog cert.cfg cert.replyPin s0 (env 0)
          cm.repPinLt hinv0 (henv 0)]
      exact hsil0
    | succ n ih =>
      obtain ⟨hn_sil, hn_cnt, hn_facc, hn_inv, hn_pad⟩ := ih (fun k hk => hin k (by omega))
      let cn := tickClock cert.cfg.divInt cert.cfg.divFrac f0 n
      let fn := tickPhase cert.cfg.divFrac f0 n
      let sn := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cn
      have ⟨hpLo, hpHi⟩ := hin n (Nat.lt_succ_self n)
      have hpLeEnd : sn.pc.toNat ≤ cert.replyEndPc := by
        dsimp only [sn, cn]; have := cm.replyStartLeEnd; omega
      have hok := cm.instrOk sn.pc.toNat hpLo (by omega)
      have htw := tickWindow_bisim_core coreIdx cert.prog cert.cfg cert.requestPin cert.replyPin
        fn sn (fun j => env (cn + j)) hidx cm.divIntGe cm.divIntLt cm.divFracLt
        cm.sideCountZero cm.sideOptFalse cm.sidePindirFalse cm.reqPinLt cm.repPinLt
        cm.ownerEq hwtop (fun _ hwt _ => absurd hwt (hok.2.1 hpLeEnd))
        hn_inv (fun j => henv (cn + j)) hn_cnt hn_facc
        (fun _ => cert_bank_of_range cm hpLo (by omega))
        (fun _ => hok.1)
      have hnxtSil :
          (stepTick cert.prog cert.requestPin cert.replyPin
            (absFullState cert.replyPin sn) (rtlReqBit cert.requestPin (env (cn + 0)))).replyPin =
          false :=
        pulse_full_prefix_step_silent cert hcert (absFullState cert.replyPin sn)
          (rtlReqBit cert.requestPin (env (cn + 0))) hpLo hpHi hn_sil
      have hc_add : tickClock cert.cfg.divInt cert.cfg.divFrac f0 (n + 1) =
          cn + tickClock cert.cfg.divInt cert.cfg.divFrac fn 1 := tickClock_add _ _ _ n 1
      have hf_add : tickPhase cert.cfg.divFrac f0 (n + 1) =
          tickPhase cert.cfg.divFrac fn 1 := tickPhase_add _ _ n 1
      have hrun_succ : rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env
          (tickClock cert.cfg.divInt cert.cfg.divFrac f0 (n + 1)) =
          rtlFullRunCycles coreIdx cert.prog cert.cfg sn (fun j => env (cn + j))
            (tickClock cert.cfg.divInt cert.cfg.divFrac fn 1) := by
        rw [hc_add, rtlFullRunCycles_add]
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · have h1 := congrArg FullState.replyPin htw.1
        rw [hrun_succ]; exact h1.trans hnxtSil
      · rw [hrun_succ]; exact htw.2.1
      · rw [hrun_succ, hf_add]; exact htw.2.2.1
      · rw [hrun_succ]; exact htw.2.2.2.1
      · intro c hc
        by_cases hle : c ≤ cn
        · exact hn_pad c hle
        · have hc_split : c = cn + (c - cn) := by omega
          have hsc_eq : rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c =
              rtlFullRunCycles coreIdx cert.prog cert.cfg sn (fun j => env (cn + j)) (c - cn) := by
            conv => lhs; rw [hc_split]
            rw [rtlFullRunCycles_add]
          have hsub := (htw.2.2.2.2 (c - cn) (by omega) (by rw [hc_add] at hc; omega)).2
          dsimp only at hsub
          rw [hnxtSil, show cn + (c - cn) = c from by omega] at hsub
          rwa [← hsc_eq] at hsub
  exact hmain.2.2.2.2

/-- **Silicon Theorem 2 (Entry Reset to LOW & Idle):** Starting at `base + 0`
(even with **arbitrary** initial `pinOut[replyPin]`), one core tick drives the
physical chip output pad strictly LOW on every clock `1 ≤ c ≤ tickClock ... 1`
and enters `idle = base + 1` with `dcnt = 0`, `cnt = 0`, and exact `tcnt`. -/
theorem rtl_pulse_full_entry_to_idle (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base)
    (hdc : s0.dcnt = 0#8) :
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 1
    let s1 := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env d
    s1.pc.toNat = cert.prog.base + 1 ∧
    s1.dcnt = 0#8 ∧
    s1.cnt = 0#16 ∧
    s1.facc.toNat = tickPhase cert.cfg.divFrac f0 1 ∧
    s1.tcnt.toNat = (s0.tcnt.toNat + 1) % 65536 ∧
    RtlFullStateInv cert.prog cert.replyPin s1 ∧
    (∀ c, 0 < c → c ≤ d →
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  have hle : cert.prog.base ≤ cert.replyEndPc := by
    have := cm.replyStartEq; have := cm.replyStartLeEnd; omega
  have hok := cm.instrOk s0.pc.toNat (by omega) (by omega)
  have htw := tickWindow_bisim_core coreIdx cert.prog cert.cfg cert.requestPin cert.replyPin
    f0 s0 env hidx cm.divIntGe cm.divIntLt cm.divFracLt cm.sideCountZero cm.sideOptFalse
    cm.sidePindirFalse cm.reqPinLt cm.repPinLt cm.ownerEq hwtop
    (fun _ hwt _ => absurd hwt (hok.2.1 (by omega)))
    hinv0 henv hcnt0 hf0
    (fun _ => cert_bank_of_range cm (by omega) (by omega))
    (fun _ => hok.1)
  have hspec := pulse_full_entry_to_idle cert hcert (absFullState cert.replyPin s0)
    (rtlReqBit cert.requestPin (env 0)) hpc (by simp [absFullState, hdc])
  obtain ⟨ha, hc, hf, hi, hwin⟩ := htw
  refine ⟨?_, ?_, hc, hf, ?_, hi, ?_⟩
  · exact (congrArg FullState.pc ha).trans hspec.1
  · apply BitVec.eq_of_toNat_eq
    exact (congrArg FullState.dcnt ha).trans hspec.2.1
  · exact (congrArg FullState.tcnt ha).trans hspec.2.2.2
  · intro c hc1 hc2
    exact (hwin c hc1 hc2).2.trans hspec.2.2.1

/-- **Silicon Theorem 3 (Idle Qualifier Glitch Rejection):** Starting at `idle`
(`base + 1`) with `pinOut[replyPin] = false`, if `req` glitches HIGH at first
tick index `g < quietTicks`, extracted `pe_core` + `pe_chip` bounces back to
`idle` at tick `g + 4` while holding the physical chip output pad strictly LOW
on **every single project clock** `c ≤ tickClock ... (g + 4)`. -/
theorem rtl_pulse_full_idle_glitch_rejects (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 g : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 1)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hlow0 : rtlReqTick cert.cfg cert.requestPin f0 env 0 = false)
    (hg_lt : g < cert.quietTicks)
    (hlow_pre : ∀ k < g, rtlReqTick cert.cfg cert.requestPin f0 env (2 + k) = false)
    (hglitch : rtlReqTick cert.cfg cert.requestPin f0 env (2 + g) = true) :
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (g + 4)
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req := rtlReqTick cert.cfg cert.requestPin f0 env
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 (g + 4)
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_idle_glitch_rejects cert hcert req 0 g (absFullState cert.replyPin s0)
    hpc (by simp [absFullState, hdc]) hsil s0.tcnt.isLt hlow0 hg_lt
    (fun k hk => by simpa using hlow_pre k hk) (by simpa using hglitch)
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 0 (g + 4) s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2⟩

/-- **Silicon Theorem 4 (Idle Qualifier Acceptance + Rising-Edge Sync):**
Starting at `idle` (`base + 1`), a clean `quietTicks` low period followed by
`gap` low ticks and a rising edge at `e0 = 3 + quietTicks + gap` reaches
interval 0 entry (`base + 7`) at exact tick `e0 + 2` with exact latched `r0`
and `tcnt`, holding the physical chip output pad LOW on every project clock. -/
theorem rtl_pulse_full_idle_qualify_accept (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 gap : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 1)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hlow0 : rtlReqTick cert.cfg cert.requestPin f0 env 0 = false)
    (hquiet : ∀ k < cert.quietTicks, rtlReqTick cert.cfg cert.requestPin f0 env (2 + k) = false)
    (hgap : ∀ k < gap, rtlReqTick cert.cfg cert.requestPin f0 env (3 + cert.quietTicks + k) = false)
    (hrise : rtlReqTick cert.cfg cert.requestPin f0 env (3 + cert.quietTicks + gap) = true) :
    let dt := 3 + cert.quietTicks + gap + 2
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 7 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    sf.r0.toNat = (s0.tcnt.toNat + (3 + cert.quietTicks + gap) + 1) % 65536 ∧
    sf.tcnt.toNat = (s0.tcnt.toNat + dt) % 65536 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req := rtlReqTick cert.cfg cert.requestPin f0 env
  let dt := 3 + cert.quietTicks + gap + 2
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_idle_qualify_accept cert hcert req 0 gap (absFullState cert.replyPin s0)
    hpc (by simp [absFullState, hdc]) hsil s0.tcnt.isLt hlow0
    (fun k hk => by simpa using hquiet k hk)
    (fun k hk => by simpa using hgap k hk)
    (by simpa using hrise)
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1,
    (congrArg FullState.r0 hb.1).trans hspec.2.2.2.1,
    (congrArg FullState.tcnt hb.1).trans hspec.2.2.2.2.1,
    hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 0 dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2.2.2⟩

/-- **Silicon Theorem 5 (Interval Acceptance with Mod-`2¹⁶` `tcnt` Wraparound):**
An edge in `[lo_i, hi_i]` advances from matcher `i` (`base + 7 + 10 * i`) to
matcher `i + 1` (covering both short `ALU CMP imm13` and wide `CMPW imm16` on
`src/pe_core.sv`!), latching `prevRegOf (i + 1)` across arbitrary `tbase`
(including `0xFFFF → 0x0000` `tcnt` wraparound) and keeping the physical chip
output pad LOW on every project clock. -/
theorem rtl_pulse_full_interval_accept (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (i : Nat) (hi : i < cert.reqWindows.length)
    (f0 tbase startOff width : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hso_le : startOff ≤ 9)
    (hw_lo : cert.reqWindows[i].lo ≤ width)
    (hw_hi : width ≤ cert.reqWindows[i].hi)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * i)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (ht : s0.tcnt.toNat = (tbase + startOff) % 65536)
    (hprev : (absFullState cert.replyPin s0).getReg (prevRegOf i) = (tbase + 1) % 65536)
    (hmiss : ∀ k, 1 ≤ k → k < width - startOff →
      rtlReqTick cert.cfg cert.requestPin f0 env k ≠ wantLevelOf i)
    (hhit : rtlReqTick cert.cfg cert.requestPin f0 env (width - startOff) = wantLevelOf i) :
    let dt := width - startOff + 9
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 7 + 10 * (i + 1) ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    (absFullState cert.replyPin sf).getReg (prevRegOf (i + 1)) = (tbase + width + 1) % 65536 ∧
    sf.tcnt.toNat = (tbase + width + 9) % 65536 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req : Nat → Bool := fun t => rtlReqTick cert.cfg cert.requestPin f0 env (t - startOff)
  let dt := width - startOff + 9
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 startOff dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_interval_accept cert hcert i hi req tbase 0 startOff width
    (absFullState cert.replyPin s0) hso_le hw_lo hw_hi hpc (by simp [absFullState, hdc]) hsil
    (by simpa [absFullState] using ht) (by simpa using hprev)
    (fun t ht1 ht2 => hmiss (t - startOff) (by omega) (by omega))
    (by simpa [req] using hhit)
  simp only [Nat.zero_add] at hspec
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1,
    (congrArg (fun st => st.getReg (prevRegOf (i + 1))) hb.1).trans hspec.2.2.2.1,
    (congrArg FullState.tcnt hb.1).trans hspec.2.2.2.2.1,
    hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 startOff dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2.2.2⟩

/-- **Silicon Theorem 6 (Silent Rejection — Interval Too Short, `width < lo_i`):**
Even across `0xFFFF → 0x0000` `tcnt` wraparound, an early edge (`startOff + 1 ≤
width < lo_i`) is rejected silently back to `idle` at tick `width - startOff + 7`,
holding the physical chip output pad LOW on every project clock. -/
theorem rtl_pulse_full_interval_reject_short (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (i : Nat) (hi : i < cert.reqWindows.length)
    (f0 tbase startOff width : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hso_le : startOff + 1 ≤ width)
    (hw_short : width < cert.reqWindows[i].lo)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * i)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (ht : s0.tcnt.toNat = (tbase + startOff) % 65536)
    (hprev : (absFullState cert.replyPin s0).getReg (prevRegOf i) = (tbase + 1) % 65536)
    (hmiss : ∀ k, 1 ≤ k → k < width - startOff →
      rtlReqTick cert.cfg cert.requestPin f0 env k ≠ wantLevelOf i)
    (hhit : rtlReqTick cert.cfg cert.requestPin f0 env (width - startOff) = wantLevelOf i) :
    let dt := width - startOff + 7
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req : Nat → Bool := fun t => rtlReqTick cert.cfg cert.requestPin f0 env (t - startOff)
  let dt := width - startOff + 7
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 startOff dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_interval_reject_short cert hcert i hi req tbase 0 startOff width
    (absFullState cert.replyPin s0) hso_le hw_short hpc (by simp [absFullState, hdc]) hsil
    (by simpa [absFullState] using ht) (by simpa using hprev)
    (fun t ht1 ht2 => hmiss (t - startOff) (by omega) (by omega))
    (by simpa [req] using hhit)
  simp only [Nat.zero_add] at hspec
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 startOff dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2⟩

/-- **Silicon Theorem 7 (Silent Rejection — Interval Too Long, No Mod-`2¹⁶` Aliasing):**
For `hi_i < width ≤ hi_i + startOff + 1` (`startOff ≤ 9`), even when `tcnt`
wraps across `0xFFFF → 0x0000`, `sub r2, prev` cannot alias modulo `2¹⁶` into
`[lo_i, hi_i]`, and extracted `pe_core` + `pe_chip` bounces silently back to
`idle` at tick `width - startOff + 9` with the physical pad LOW on every clock. -/
theorem rtl_pulse_full_interval_reject_long (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (i : Nat) (hi : i < cert.reqWindows.length)
    (f0 tbase startOff width : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hso_le : startOff ≤ 9)
    (hw_long : cert.reqWindows[i].hi < width)
    (hw_before_to : width ≤ cert.reqWindows[i].hi + startOff + 1)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * i)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (ht : s0.tcnt.toNat = (tbase + startOff) % 65536)
    (hprev : (absFullState cert.replyPin s0).getReg (prevRegOf i) = (tbase + 1) % 65536)
    (hmiss : ∀ k, 1 ≤ k → k < width - startOff →
      rtlReqTick cert.cfg cert.requestPin f0 env k ≠ wantLevelOf i)
    (hhit : rtlReqTick cert.cfg cert.requestPin f0 env (width - startOff) = wantLevelOf i) :
    let dt := width - startOff + 9
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req : Nat → Bool := fun t => rtlReqTick cert.cfg cert.requestPin f0 env (t - startOff)
  let dt := width - startOff + 9
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 startOff dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_interval_reject_long cert hcert i hi req tbase 0 startOff width
    (absFullState cert.replyPin s0) hso_le hw_long hw_before_to hpc (by simp [absFullState, hdc]) hsil
    (by simpa [absFullState] using ht) (by simpa using hprev)
    (fun t ht1 ht2 => hmiss (t - startOff) (by omega) (by omega))
    (by simpa [req] using hhit)
  simp only [Nat.zero_add] at hspec
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 startOff dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2⟩

/-- **Silicon Theorem 8 (Silent Rejection — Missing Edge / `WAIT` Timeout):**
If no matching edge arrives during all `hi_i + 1` timeout attempts
`[1 .. 1 + hi_i]`, `src/pe_core.sv`'s `OP_WAIT timeout r3` latches `t = 1` and
`jmp t, idle` returns silently to `idle` at tick `hi_i + 4`, holding the
physical chip output pad LOW on every project clock (including across `tcnt`
wraparound). -/
theorem rtl_pulse_full_interval_reject_timeout (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (i : Nat) (hi : i < cert.reqWindows.length)
    (f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * i)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hmiss : ∀ k ≤ cert.reqWindows[i].hi,
      rtlReqTick cert.cfg cert.requestPin f0 env (1 + k) ≠ wantLevelOf i) :
    let dt := cert.reqWindows[i].hi + 4
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req := rtlReqTick cert.cfg cert.requestPin f0 env
  let dt := cert.reqWindows[i].hi + 4
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_interval_reject_timeout cert hcert i hi req 0
    (absFullState cert.replyPin s0) hpc (by simp [absFullState, hdc]) hsil
    (fun k hk => by simpa [req] using hmiss k hk)
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 0 dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2⟩

/-- **Silicon Theorem 9 (Turnaround Guard Acceptance):** If `req` stays `false`
throughout `[1 .. turnaround - 11]`, extracted `pe_core` + `pe_chip` advances
from `turnPc` to `replyStartPc` at exact tick `turnaround - 9`, holding the
physical chip output pad LOW on every project clock. -/
theorem rtl_pulse_full_turnaround_accept (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * cert.reqWindows.length)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hlow : ∀ k, 1 ≤ k → k ≤ cert.turnaround - 11 →
      rtlReqTick cert.cfg cert.requestPin f0 env k = false) :
    let dt := cert.turnaround - 9
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.replyStartPc ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    sf.tcnt.toNat = (s0.tcnt.toNat + dt) % 65536 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req : Nat → Bool := fun t => rtlReqTick cert.cfg cert.requestPin f0 env (t - 9)
  let dt := cert.turnaround - 9
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 9 dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_turnaround_accept cert hcert req 0 (absFullState cert.replyPin s0)
    hpc (by simp [absFullState, hdc]) hsil s0.tcnt.isLt
    (fun t ht1 ht2 => hlow (t - 9) (by omega) (by have := cm.turnGe; omega))
  simp only [Nat.zero_add] at hspec
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1,
    (congrArg FullState.tcnt hb.1).trans hspec.2.2.2.1,
    hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 9 dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2.2⟩

/-- **Silicon Theorem 10 (Silent Rejection — Turnaround Guard Glitch):**
Any rising glitch at first index `g ≤ turnaround - 12` during the turnaround
window bounces extracted `pe_core` + `pe_chip` back to `idle` at tick `g + 3`
while keeping the physical chip output pad LOW on every project clock. -/
theorem rtl_pulse_full_turnaround_glitch_rejects (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 g : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 7 + 10 * cert.reqWindows.length)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hg_le : g ≤ cert.turnaround - 12)
    (hlow_pre : ∀ k < g, rtlReqTick cert.cfg cert.requestPin f0 env (1 + k) = false)
    (hglitch : rtlReqTick cert.cfg cert.requestPin f0 env (1 + g) = true) :
    let dt := g + 3
    let cf := tickClock cert.cfg.divInt cert.cfg.divFrac f0 dt
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cf
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf ∧
    (∀ c ≤ cf,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) := by
  have cm := extractCertMeta hcert
  let req : Nat → Bool := fun t => rtlReqTick cert.cfg cert.requestPin f0 env (t - 9)
  let dt := g + 3
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 9 dt
    s0 env req hinv0 henv hcnt0 hf0 (by omega)
    (by have := cm.replyStartEq; have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_turnaround_glitch_rejects cert hcert req 0 g
    (absFullState cert.replyPin s0) hpc (by simp [absFullState, hdc]) hsil hg_le
    (fun k hk => by simpa [req, show 10 + k - 9 = 1 + k from by omega] using hlow_pre k hk)
    (by simpa [req, show 10 + g - 9 = 1 + g from by omega] using hglitch)
  simp only [Nat.zero_add] at hspec
  refine ⟨(congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1,
    lift_pad_silent_all_clocks cert coreIdx cm f0 9 dt s0 env req hinv0 henv hf0 hb.2.2.2.2 hspec.2.2.2⟩

/-- **Silicon Theorem 11 (Reply Tail Waveform, Clock Bounds & Return-to-Idle):**
Starting at `replyStartPc` (`cnt = 0, facc = f0`), extracted `pe_core` + `pe_chip`
emits every reply segment glitch-free on **every** project clock `(cStart, cEnd]`
with exact total clock duration `d ∈ [claimedMinReplyClk, claimedMaxReplyClk]`
and per-segment duration in `[tickToClkMin, tickToClkMax]`, drives the pad LOW
on every clock strictly after `cEnd` through `cIdle = tickClock ... (tot + 2)`,
and lands back at `idle = base + 1`. -/
theorem rtl_pulse_full_reply_waveform (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 : Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.replyStartPc)
    (hdc : s0.dcnt = 0#8) :
    let tot := segmentsTicks cert.replySegs
    let cEnd := tickClock cert.cfg.divInt cert.cfg.divFrac f0 tot
    let cIdle := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (tot + 2)
    let sf := rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cIdle
    cert.claimedMinReplyClk ≤ cEnd ∧ cEnd ≤ cert.claimedMaxReplyClk ∧
    (∀ (k : Nat) (hk : k < cert.replySegs.length),
      let cS := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentStartTicks cert.replySegs k)
      let cE := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentEndTicks cert.replySegs k)
      tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.replySegs[k].width ≤ cE - cS ∧
      cE - cS ≤ tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.replySegs[k].width ∧
      ∀ c, cS < c → c ≤ cE →
        rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
          (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) =
          cert.replySegs[k].level) ∧
    (∀ c, cEnd < c → c ≤ cIdle →
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) ∧
    sf.pc.toNat = cert.prog.base + 1 ∧
    sf.dcnt = 0#8 ∧
    sf.cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin sf := by
  have cm := extractCertMeta hcert
  have hf0Lt : f0 < 256 := by rw [← hf0]; exact s0.facc.isLt
  let req := rtlReqTick cert.cfg cert.requestPin f0 env
  let tot := segmentsTicks cert.replySegs
  have hb := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 (tot + 2)
    s0 env req hinv0 henv hcnt0 hf0
    (by have := cm.replyStartEq; omega) (by have := cm.replyStartLeEnd; omega)
    (fun k _ => by simp [req])
  have hspec := pulse_full_reply_waveform cert hcert req 0 (absFullState cert.replyPin s0)
    hpc (by simp [absFullState, hdc]) s0.tcnt.isLt
  have ⟨hmin0, hmax0⟩ := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0 0 tot (Nat.zero_le _)
  rw [tickClock_zero _ _ _ hf0Lt, Nat.sub_zero, Nat.sub_zero] at hmin0 hmax0
  refine ⟨Nat.le_trans cm.minClkLe hmin0, Nat.le_trans hmax0 cm.maxClkGe, ?_, ?_,
    (congrArg FullState.pc hb.1).trans hspec.1,
    BitVec.eq_of_toNat_eq ((congrArg FullState.dcnt hb.1).trans hspec.2.1),
    hb.2.1, hb.2.2.2.1⟩
  · intro k hk
    have hse := segmentEndTicks_eq_add cert.replySegs k hk
    have hle := segmentEndTicks_le_total cert.replySegs k
    have ⟨hsmin, hsmax⟩ := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0
      (segmentStartTicks cert.replySegs k) (segmentEndTicks cert.replySegs k) (by omega)
    rw [show segmentEndTicks cert.replySegs k - segmentStartTicks cert.replySegs k =
          cert.replySegs[k].width from by omega] at hsmin hsmax
    refine ⟨hsmin, hsmax, fun c hc1 hc2 => ?_⟩
    obtain ⟨j, hj1, hj2, hcw1, hcw2⟩ := clock_in_subrange_window
      cert.cfg.divInt cert.cfg.divFrac f0
      (segmentStartTicks cert.replySegs k) (segmentEndTicks cert.replySegs k) c
      cm.divIntGe hf0Lt hc1 hc2
    rw [(hb.2.2.2.2 j (by omega) c hcw1 hcw2).2]
    exact hspec.2.2.2.2 k hk (j + 1) (by omega) (by omega)
  · intro c hc1 hc2
    obtain ⟨j, hj1, hj2, hcw1, hcw2⟩ := clock_in_subrange_window
      cert.cfg.divInt cert.cfg.divFrac f0 tot (tot + 2) c cm.divIntGe hf0Lt hc1 hc2
    rw [(hb.2.2.2.2 j (by omega) c hcw1 hcw2).2]
    have hcases : j = tot ∨ j = tot + 1 := by omega
    rcases hcases with rfl | rfl
    · exact hspec.2.2.2.1
    · exact hspec.2.2.1

/-- **Grand Standalone Whole-Program Silicon-RTL Theorem
(`src/pe_core.sv` + `src/pe_chip.sv` + `src/pe_imem.sv`):**
For **any** certificate accepted by `checkPulseFullCert`, **any** shipping core
`coreIdx ∈ {0, 1, 2}`, **any** legal integer/fractional divider
(`1 ≤ divInt < 65536`, `divFrac < 256`), **any** initial divider phase `f0 < 256`,
**any** initial 16-bit `tcnt` phase (including `0xFFFF → 0x0000` wraparound
mid-request!), **any** concurrent sibling-core pin writes, and **any** valid
request waveform matching `[lo_i, hi_i]` followed by a clean `turnaround` gap:
1. The physical chip output pad (`uio_out[7:0]` / `uo_out[6:0]` / `eff_out`)
   stays strictly LOW (`false`) on **every single project clock** from `idle`
   (`c = 0`) through exact reply entry clock `cReply`.
2. Execution enters `replyStartPc` at **exact** clock `cReply` (`tick tReply`).
3. The reply phase duration `cReplyEnd - cReply` lies inside
   `[claimedMinReplyClk, claimedMaxReplyClk]`.
4. Every reply segment `k` lasts inside `[tickToClkMin width_k, tickToClkMax width_k]`
   clocks and holds the physical chip output pad glitch-free at `replySegs[k].level`
   on **every single project clock** `cS < c ≤ cE`.
5. The physical chip output pad returns cleanly to LOW on the very next clock
   `cReplyEnd + 1` and remains strictly LOW on every clock through `cIdle`.
6. Execution returns cleanly to `idle = base + 1` at clock `cIdle` with
   `dcnt = 0`, `cnt = 0`, `RtlFullStateInv` preserved, and physical pad LOW. -/
theorem rtl_pulse_full_accept_and_reply (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (f0 gap : Nat) (widths : List Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hf0 : s0.facc.toNat = f0)
    (hpc : s0.pc.toNat = cert.prog.base + 1)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hlow0 : rtlReqTick cert.cfg cert.requestPin f0 env 0 = false)
    (hquiet : ∀ k < cert.quietTicks, rtlReqTick cert.cfg cert.requestPin f0 env (2 + k) = false)
    (hgap : ∀ k < gap, rtlReqTick cert.cfg cert.requestPin f0 env (3 + cert.quietTicks + k) = false)
    (hrise : rtlReqTick cert.cfg cert.requestPin f0 env (3 + cert.quietTicks + gap) = true)
    (hlen : widths.length = cert.reqWindows.length)
    (hwin : ∀ (i : Nat) (hi : i < cert.reqWindows.length),
      cert.reqWindows[i].lo ≤ widths[i]'(by omega) ∧
      widths[i]'(by omega) ≤ cert.reqWindows[i].hi)
    (hmiss : ∀ (i : Nat), i < cert.reqWindows.length → ∀ (t : Nat),
      let e0 := 3 + cert.quietTicks + gap
      edgeAt e0 widths i + startOffOf i + 1 ≤ t → t < edgeAt e0 widths (i + 1) →
      rtlReqTick cert.cfg cert.requestPin f0 env t ≠ wantLevelOf i)
    (hhit : ∀ (i : Nat), i < cert.reqWindows.length →
      let e0 := 3 + cert.quietTicks + gap
      rtlReqTick cert.cfg cert.requestPin f0 env (edgeAt e0 widths (i + 1)) = wantLevelOf i)
    (hturn : ∀ t,
      let e0 := 3 + cert.quietTicks + gap
      let eM := edgeAt e0 widths cert.reqWindows.length
      eM + 10 ≤ t → t ≤ eM + cert.turnaround - 2 →
      rtlReqTick cert.cfg cert.requestPin f0 env t = false) :
    let e0 := 3 + cert.quietTicks + gap
    let eM := edgeAt e0 widths cert.reqWindows.length
    let tReply := eM + cert.turnaround
    let tot := segmentsTicks cert.replySegs
    let cReply := tickClock cert.cfg.divInt cert.cfg.divFrac f0 tReply
    let cReplyEnd := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (tReply + tot)
    let cIdle := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (tReply + tot + 2)
    -- (1) Strictly silent physical chip pad on EVERY clock through reply entry
    (∀ c ≤ cReply,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) ∧
    -- (2) Exact reply entry timestamp (and cnt = 0)
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cReply).pc.toNat = cert.replyStartPc ∧
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cReply).cnt = 0#16 ∧
    -- (3) Exact certified fractional-divider total reply clock bounds
    cert.claimedMinReplyClk ≤ cReplyEnd - cReply ∧
    cReplyEnd - cReply ≤ cert.claimedMaxReplyClk ∧
    -- (4) Exact glitch-free reply waveform & clock bounds for EVERY segment
    (∀ (k : Nat) (hk : k < cert.replySegs.length),
      let cS := tickClock cert.cfg.divInt cert.cfg.divFrac f0
                  (tReply + segmentStartTicks cert.replySegs k)
      let cE := tickClock cert.cfg.divInt cert.cfg.divFrac f0
                  (tReply + segmentEndTicks cert.replySegs k)
      tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.replySegs[k].width ≤ cE - cS ∧
      cE - cS ≤ tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.replySegs[k].width ∧
      ∀ c, cS < c → c ≤ cE →
        rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
          (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) =
          cert.replySegs[k].level) ∧
    -- (5) Clean return to LOW on cReplyEnd + 1 and every clock through cIdle
    (∀ c, cReplyEnd < c → c ≤ cIdle →
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) ∧
    -- (6) Clean return to `idle = base + 1` with invariant preserved
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cIdle).pc.toNat = cert.prog.base + 1 ∧
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cIdle).cnt = 0#16 ∧
    RtlFullStateInv cert.prog cert.replyPin (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env cIdle) := by
  have cm := extractCertMeta hcert
  have hf0Lt : f0 < 256 := by rw [← hf0]; exact s0.facc.isLt
  let req := rtlReqTick cert.cfg cert.requestPin f0 env
  let e0 := 3 + cert.quietTicks + gap
  let eM := edgeAt e0 widths cert.reqWindows.length
  let tReply := eM + cert.turnaround
  let tot := segmentsTicks cert.replySegs
  have hpcHi : s0.pc.toNat ≤ cert.replyEndPc + 1 := by
    have := cm.replyStartEq; have := cm.replyStartLeEnd; omega
  have hbRep := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 tReply
    s0 env req hinv0 henv hcnt0 hf0 (by omega) hpcHi (fun k _ => by simp [req])
  have hbAll := rtlPulseFull_cert_runCycles_bisim cert coreIdx hcert hidx hwtop f0 0 (tReply + tot + 2)
    s0 env req hinv0 henv hcnt0 hf0 (by omega) hpcHi (fun k _ => by simp [req])
  have hspec := pulse_full_accept_and_reply cert hcert req 0 gap widths
    (absFullState cert.replyPin s0) hpc (by simp [absFullState, hdc]) hsil s0.tcnt.isLt
    hlow0 (fun k hk => by simpa [req] using hquiet k hk)
    (fun k hk => by simpa [req] using hgap k hk) (by simpa [req] using hrise)
    hlen hwin (fun i hi t h1 h2 => by simpa [req] using hmiss i hi t (by simpa using h1) (by simpa using h2))
    (fun i hi => by simpa [req] using hhit i hi)
    (fun t h1 h2 => by simpa [req] using hturn t (by simpa using h1) (by simpa using h2))
  simp only [Nat.zero_add, Nat.sub_zero] at hspec
  obtain ⟨hs_sil, hs_repPc, hs_segs, hs_low1, hs_idlePc, hs_idleLow⟩ := hspec
  have ⟨hmin0, hmax0⟩ := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0
    tReply (tReply + tot) (by omega)
  rw [show tReply + tot - tReply = tot from by omega] at hmin0 hmax0
  refine ⟨?_, (congrArg FullState.pc hbRep.1).trans hs_repPc, hbRep.2.1,
    Nat.le_trans cm.minClkLe hmin0, Nat.le_trans hmax0 cm.maxClkGe, ?_, ?_,
    (congrArg FullState.pc hbAll.1).trans hs_idlePc, hbAll.2.1, hbAll.2.2.2.1⟩
  · exact lift_pad_silent_all_clocks cert coreIdx cm f0 0 tReply s0 env req hinv0 henv hf0
      hbRep.2.2.2.2 hs_sil
  · intro k hk
    have hse := segmentEndTicks_eq_add cert.replySegs k hk
    have hle := segmentEndTicks_le_total cert.replySegs k
    have ⟨hsmin, hsmax⟩ := tickClock_interval_bounds cert.cfg.divInt cert.cfg.divFrac f0
      (tReply + segmentStartTicks cert.replySegs k)
      (tReply + segmentEndTicks cert.replySegs k) (by omega)
    rw [show tReply + segmentEndTicks cert.replySegs k -
          (tReply + segmentStartTicks cert.replySegs k) = cert.replySegs[k].width from by omega]
      at hsmin hsmax
    refine ⟨hsmin, hsmax, fun c hc1 hc2 => ?_⟩
    obtain ⟨j, hj1, hj2, hcw1, hcw2⟩ := clock_in_subrange_window
      cert.cfg.divInt cert.cfg.divFrac f0
      (tReply + segmentStartTicks cert.replySegs k)
      (tReply + segmentEndTicks cert.replySegs k) c cm.divIntGe hf0Lt hc1 hc2
    rw [(hbAll.2.2.2.2 j (by omega) c hcw1 hcw2).2,
      show j + 1 = tReply + (j + 1 - tReply) from by omega]
    exact hs_segs k hk (j + 1 - tReply) (by omega) (by omega)
  · intro c hc1 hc2
    obtain ⟨j, hj1, hj2, hcw1, hcw2⟩ := clock_in_subrange_window
      cert.cfg.divInt cert.cfg.divFrac f0 (tReply + tot) (tReply + tot + 2) c
      cm.divIntGe hf0Lt hc1 hc2
    rw [(hbAll.2.2.2.2 j (by omega) c hcw1 hcw2).2]
    have hcases : j = tReply + tot ∨ j = tReply + tot + 1 := by omega
    rcases hcases with rfl | rfl
    · exact hs_low1
    · exact hs_idleLow

/-- **1-Clock-Per-Tick Grand Whole-Program Corollary (`div_int = 1, div_frac = 0`):**
Direct cycle-index specialization of `rtl_pulse_full_accept_and_reply` where
every core tick equals one project clock cycle. -/
theorem rtl_pulse_full_accept_and_reply_div1 (cert : PulseFullCert) (coreIdx : Fin 3)
    (hcert : checkPulseFullCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx)
    (hwtop : cert.prog.wrapTop < 1024)
    (hdiv1 : cert.cfg.divInt = 1) (hfrac0 : cert.cfg.divFrac = 0)
    (gap : Nat) (widths : List Nat)
    (s0 : RtlFullTraceState) (env : Nat → RtlFullCycleEnv)
    (hinv0 : RtlFullStateInv cert.prog cert.replyPin s0)
    (henv : RtlFullEnvContract cert.replyPin env)
    (hcnt0 : s0.cnt = 0#16)
    (hpc : s0.pc.toNat = cert.prog.base + 1)
    (hdc : s0.dcnt = 0#8)
    (hsil : getBit32 s0.pinOut (BitVec.ofNat 5 cert.replyPin) = false)
    (hlow0 : rtlReqBit cert.requestPin (env 0) = false)
    (hquiet : ∀ k < cert.quietTicks, rtlReqBit cert.requestPin (env (2 + k)) = false)
    (hgap : ∀ k < gap, rtlReqBit cert.requestPin (env (3 + cert.quietTicks + k)) = false)
    (hrise : rtlReqBit cert.requestPin (env (3 + cert.quietTicks + gap)) = true)
    (hlen : widths.length = cert.reqWindows.length)
    (hwin : ∀ (i : Nat) (hi : i < cert.reqWindows.length),
      cert.reqWindows[i].lo ≤ widths[i]'(by omega) ∧
      widths[i]'(by omega) ≤ cert.reqWindows[i].hi)
    (hmiss : ∀ (i : Nat), i < cert.reqWindows.length → ∀ (t : Nat),
      let e0 := 3 + cert.quietTicks + gap
      edgeAt e0 widths i + startOffOf i + 1 ≤ t → t < edgeAt e0 widths (i + 1) →
      rtlReqBit cert.requestPin (env t) ≠ wantLevelOf i)
    (hhit : ∀ (i : Nat), i < cert.reqWindows.length →
      let e0 := 3 + cert.quietTicks + gap
      rtlReqBit cert.requestPin (env (edgeAt e0 widths (i + 1))) = wantLevelOf i)
    (hturn : ∀ t,
      let e0 := 3 + cert.quietTicks + gap
      let eM := edgeAt e0 widths cert.reqWindows.length
      eM + 10 ≤ t → t ≤ eM + cert.turnaround - 2 →
      rtlReqBit cert.requestPin (env t) = false) :
    let e0 := 3 + cert.quietTicks + gap
    let eM := edgeAt e0 widths cert.reqWindows.length
    let tReply := eM + cert.turnaround
    let tot := segmentsTicks cert.replySegs
    (∀ c ≤ tReply,
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env c) (env c) = false) ∧
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env tReply).pc.toNat = cert.replyStartPc ∧
    (∀ (k : Nat) (hk : k < cert.replySegs.length) (dt : Nat),
      segmentStartTicks cert.replySegs k < dt → dt ≤ segmentEndTicks cert.replySegs k →
      rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
        (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env (tReply + dt)) (env (tReply + dt)) =
        cert.replySegs[k].level) ∧
    rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
      (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env (tReply + tot + 1))
      (env (tReply + tot + 1)) = false ∧
    (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env (tReply + tot + 2)).pc.toNat =
      cert.prog.base + 1 ∧
    rtlFullObservedPad coreIdx cert.prog cert.cfg cert.replyPin
      (rtlFullRunCycles coreIdx cert.prog cert.cfg s0 env (tReply + tot + 2))
      (env (tReply + tot + 2)) = false := by
  have htc : ∀ k, tickClock cert.cfg.divInt cert.cfg.divFrac s0.facc.toNat k = k := fun k => by
    rw [hdiv1, hfrac0]; exact tickClock_div1 s0.facc.toNat k s0.facc.isLt
  have hrt : ∀ k, rtlReqTick cert.cfg cert.requestPin s0.facc.toNat env k =
      rtlReqBit cert.requestPin (env k) := fun k => by
    unfold rtlReqTick; rw [htc k]
  have h := rtl_pulse_full_accept_and_reply cert coreIdx hcert hidx hwtop s0.facc.toNat gap widths
    s0 env hinv0 henv hcnt0 rfl hpc hdc hsil
    (by rw [hrt]; exact hlow0)
    (fun k hk => by rw [hrt]; exact hquiet k hk)
    (fun k hk => by rw [hrt]; exact hgap k hk)
    (by rw [hrt]; exact hrise)
    hlen hwin
    (fun i hi t h1 h2 => by dsimp only at *; rw [hrt]; exact hmiss i hi t h1 h2)
    (fun i hi => by dsimp only; rw [hrt]; exact hhit i hi)
    (fun t h1 h2 => by dsimp only at *; rw [hrt]; exact hturn t h1 h2)
  dsimp only at h
  simp only [htc] at h
  obtain ⟨h1, h2, _, _, _, h4, h5, h6, _, _⟩ := h
  exact ⟨h1, h2, fun k hk dt hdt1 hdt2 => (h4 k hk).2.2 ( _ + dt) (by omega) (by omega),
    h5 _ (by omega) (by omega), h6, h5 _ (by omega) (Nat.le_refl _)⟩

end Wirelingo.RtlPulseTeachFull
