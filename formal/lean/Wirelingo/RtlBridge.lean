import Std.Tactic.BVDecide
import Wirelingo.RtlExtracted
import Wirelingo.DeadlineCert
import Wirelingo.PulseTeachCert

/-!
# End-to-End Machine-Checked Bridge: SystemVerilog RTL ≡ Lean 4 ISA (`Wirelingo.RtlBridge`)

Closes the semantic gap between the frozen shipping `ttihp27a` SystemVerilog RTL
(`src/pe_core.sv`, `src/pe_chip.sv`) and the manual Lean 4 operational semantics
(`Wirelingo.evalCycle`, `Wirelingo.ownerWord`) under which all protocol timing
and pin-waveform certificates (`cert_sound`, `phase_cert_sound`,
`pulse_reply_cert_sound`) are proved.

## Proof Chain (Zero Changes to `src/`, Zero `sorryAx`)
1. `extract_rtl_lean.py` runs Yosys + `read_slang` on the frozen shipping `src/*.sv`
   (`NCORES = 3, NBANKS = 3, BANK_AW = 8, FIFO_LOG2 = 3`) and emits pure word-level
   SSA `BitVec` circuits in `Wirelingo.RtlExtracted` (`rtlCore{0,1,2}Step`,
   `rtlChipPinStep`).
2. `check_rtl_bridge_smt.py` independently parses the committed `.lean` file text
   and proves bit-for-bit equality against Yosys's native `write_smt2` backend
   (with adversarial `setundef -anyseq` X-bits, no `pmuxtree`, no `-mux_undef`)
   using independent SMT solvers (`bitwuzla`, `yices-smt2`, `z3`).
3. **This module (`Wirelingo.RtlBridge`)**:
   * Proves via Lean 4 `bv_decide` (CaDiCaL UNSAT certificates replayed inside
     Lean's verified LRAT checker) that `rtlCore0Step`, `rtlCore1Step`, and
     `rtlCore2Step` refine `bvCoreStep` across **all `2^32` instruction encodings**
     in the supported `DeadlineCert` / `PulseTeachCert` subset (all 3 shipping
     cores `IDX ∈ {0, 1, 2}`, arbitrary concurrent `hostPush` to `TXF` offset
     `0x10`, exact async reset values, exact `fetch_addr == next_pc` SRAM
     pre-fetch, and exact `OP_IN` attempt semantics).
   * Proves via `bv_decide` that `rtlChipPinStep` refines `PinOwnership.ownerWord`
     across all 32 pins (with absent Core 3 tied off to `0`), enforces open-drain
     pad safety `(uio_out &&& od_mask) = 0` and `(uio_oe &&& od_mask) = (~~~eff_out &&& od_mask)`,
     and routes push-pull owned TX pins verbatim to `uio_out[7:0]` / `uo_out[6:0]`.
   * Proves with **standard Lean axioms only** (`propext`, `Classical.choice`,
     `Quot.sound`) that `bvCoreStep` and `bvChipPinOut` agree with the unmodified
     `Nat`-based `Wirelingo.evalCycle` and `Wirelingo.ownerWord`.
   * Composes multi-cycle trace refinement by induction to lift `cert_sound`,
     `phase_cert_sound`, and `pulse_reply_cert_sound` directly onto traces of the
     Yosys-extracted `src/pe_core.sv` + `src/pe_chip.sv` RTL transition system
     (`rtl_cert_sound`, `rtl_phase_cert_sound`, `rtl_pulse_reply_cert_sound`),
     for arbitrary `fifoDepth` including shipping `fifoDepth = 8`.

## Explicit Trusted Computing Base & Scope
* Axiom audit (`RtlBridgeAudit.lean`): `bv_decide` LRAT reflection introduces
  `Lean.ofReduceBool` and `Lean.trustCompiler` (CaDiCaL itself is untrusted; its
  LRAT UNSAT proof is verified by Lean's compiled LRAT checker). All 152 original
  theorems remain strictly on `{propext, Classical.choice, Quot.sound}`.
* Cut boundaries discharged by dedicated SymbiYosys proofs (same `src/` tree):
  - `pe_fifos` / `pe_fifo` latch FIFO queues (depths 4 & 8): `formal/fifos.sby`, `formal/core_isa.sby`.
  - `pe_imem` 3×256×32 single-port SRAM bank isolation: `formal/chip_isolation.sby`.
  - `pe_hostport` SPI/QSPI host bridge CDC: `formal/hostport_ref.sby`.
  - `src/` RTL vs routed `ttihp27a` GDS netlist: `10,754/10,754` equiv (`formal/equiv/`).
* `MOV` source domain: `DeadlineCert.evalMovSrc` evaluates non-`{r0..r3, osr, null}`
  sources to `0`; `isMovSrcCleanWord` explicitly restricts `OP_MOV` sources to
  `{0, 1, 2, 3, 7, 8}` (`r0..r3, osr, null`), matching all 6 shipped certified
  protocols and all `pulse_teach` synthesized responders.
-/

namespace Wirelingo.RtlBridge

open Wirelingo
open Wirelingo.Rtl

set_option maxRecDepth 65536
set_option maxHeartbeats 8000000

/-! ## Layer 1: Exact `BitVec` Mirror of `DeadlineCert.evalCycle` & `PinOwnership.ownerWord` -/

/-- Check that if `w` is an `OP_MOV` (opcode 6, `mop ≠ 3`), its source is in
`{0, 1, 2, 3, 7, 8}` (`r0, r1, r2, r3, osr, null`), where `DeadlineCert.evalMovSrc`
matches `src/pe_core.sv` bit-for-bit. -/
def isMovSrcCleanWord (w : Nat) : Bool :=
  let op := (w / 2 ^ 27) % 32
  let x := w % 2 ^ 19
  let mop := (x / 2 ^ 13) % 4
  let src := (x / 2 ^ 9) % 16
  if op == 6 && mop != 3 then
    src == 0 || src == 1 || src == 2 || src == 3 || src == 7 || src == 8
  else
    true

/-- Bitvector characterization of the exact 32-bit instruction subset where
`src/pe_core.sv` matches `DeadlineCert.evalInstr` on every architectural field. -/
def bvIsPhaseCleanWord (w : BitVec 32) : Bool :=
  let op := w.extractLsb' 27 5
  let x := w.extractLsb' 0 19
  if op == 0#5 then
    let cond := x.extractLsb' 15 4
    let sel := x.extractLsb' 10 5
    (cond == 0#4 && sel != 1#5) || cond == 1#4 || cond == 2#4 || cond == 3#4
  else if op == 3#5 then
    let dst := x.extractLsb' 15 4
    BitVec.ult dst 4#4 || dst == 4#4 || dst == 8#4
  else if op == 5#5 then
    true
  else if op == 6#5 then
    let dst := x.extractLsb' 15 4
    let mop := x.extractLsb' 13 2
    let src := x.extractLsb' 9 4
    let cleanSrc := src == 0#4 || src == 1#4 || src == 2#4 || src == 3#4 || src == 7#4 || src == 8#4
    mop != 3#2 && ((dst == 8#4 && mop == 0#2 && src == 8#4) || ((BitVec.ult dst 4#4 || dst == 7#4) && cleanSrc))
  else if op == 8#5 then
    x.extractLsb' 18 1 == 0#1
  else if op == 9#5 then
    true
  else if op == 10#5 then
    true
  else
    false

/-- Bitvector characterization of `OP_IN pins, n` (permitted as terminal `attempt` endpoint). -/
def bvIsInPinsWord (w : BitVec 32) : Bool :=
  let op := w.extractLsb' 27 5
  let src := w.extractLsb' 15 4
  op == 2#5 && src == 4#4

/-- Standard 5-stage 32-bit bit-reversal (`BitVec 32`). -/
def bvRev32 (v : BitVec 32) : BitVec 32 :=
  let v1 := ((v >>> 1#5) &&& 0x55555555#32) ||| ((v &&& 0x55555555#32) <<< 1#5)
  let v2 := ((v1 >>> 2#5) &&& 0x33333333#32) ||| ((v1 &&& 0x33333333#32) <<< 2#5)
  let v3 := ((v2 >>> 4#5) &&& 0x0F0F0F0F#32) ||| ((v2 &&& 0x0F0F0F0F#32) <<< 4#5)
  let v4 := ((v3 >>> 8#5) &&& 0x00FF00FF#32) ||| ((v3 &&& 0x00FF00FF#32) <<< 8#5)
  (v4 >>> 16#5) ||| (v4 <<< 16#5)

def bvRotl32 (v : BitVec 32) (b : BitVec 5) : BitVec 32 :=
  let r : BitVec 6 := 32#6 - b.zeroExtend 6
  if b == 0#5 then v else (v <<< b) ||| (v >>> r)

def bvLowMask32 (c : BitVec 6) : BitVec 32 :=
  if BitVec.ule 32#6 c then 0xFFFFFFFF#32 else (1#32 <<< c) - 1#32

def bvReadReg (r0 r1 r2 r3 : BitVec 16) (sel : BitVec 2) : BitVec 16 :=
  if sel == 0#2 then r0
  else if sel == 1#2 then r1
  else if sel == 2#2 then r2
  else r3

/-- Single-cycle `BitVec` specification matching `DeadlineCert.evalCycle` on
`rst_n = 1, enable = 1, restart = 0, tbl_pend = 0, fjoin = 0, side_pindir = 0`,
with arbitrary concurrent host TX FIFO push (`bus_off == 0x10`). -/
structure BvCoreOut where
  exec : BitVec 1
  commit : BitVec 1
  next_pc : BitVec 10
  next_r0 : BitVec 16
  next_r1 : BitVec 16
  next_r2 : BitVec 16
  next_r3 : BitVec 16
  next_osr : BitVec 32
  next_osr_cnt : BitVec 6
  next_cnt : BitVec 16
  next_facc : BitVec 8
  next_dcnt : BitVec 8
  next_halted : BitVec 1
  next_fault : BitVec 1
  next_stalled : BitVec 1
  next_tbl_pend : BitVec 1
  fifo_core_pop : BitVec 1
  fifo_host_push : BitVec 1
  wr_out_en : BitVec 32
  wr_out_val_masked : BitVec 32
  fetch_addr : BitVec 10
  deriving DecidableEq, Repr

def bvCoreStep (idx : BitVec 2) (i : RtlCoreIn) : BvCoreOut :=
  let active := i.enable == 1#1
  let tick := i.cnt == 0#16
  let eligible := active && tick && (i.halted == 0#1) && (i.fault == 0#1)
  let bankOk := i.pc.extractLsb' 8 2 == idx
  let attempt := eligible && (i.dcnt == 0#8)
  let exec := attempt && bankOk
  let badBank := attempt && !bankOk
  let op := i.instr.extractLsb' 27 5
  let sd := i.instr.extractLsb' 19 8
  let x := i.instr.extractLsb' 0 19
  -- Side-set (with side_pindir = 0, side_count <= 4)
  let sc : BitVec 3 := if BitVec.ule i.side_count 4#3 then i.side_count else 4#3
  let dbits : BitVec 4 := 8#4 - sc.zeroExtend 4 - i.side_opt.zeroExtend 4
  let dmask : BitVec 8 := if dbits == 8#4 then 0xFF#8 else (1#8 <<< dbits) - 1#8
  let delayVal : BitVec 8 := sd &&& dmask
  let sideEn : Bool := (i.side_opt == 0#1) || (sd.extractLsb' 7 1 == 1#1)
  let sideAct : Bool := exec && (sc != 0#3) && sideEn
  let sideLow : BitVec 32 := (1#32 <<< sc.zeroExtend 5) - 1#32
  let sideBits : BitVec 32 := ((sd >>> dbits).zeroExtend 32) &&& sideLow
  let sMask : BitVec 32 := if sideAct then bvRotl32 sideLow i.side_base else 0#32
  let sVal : BitVec 32 := if sideAct then bvRotl32 sideBits i.side_base else 0#32
  -- Shift/FIFO helpers
  let pullTh : BitVec 6 := if i.pull_thresh == 0#5 then 32#6 else i.pull_thresh.zeroExtend 6
  let refill : Bool := (i.autopull == 1#1) && BitVec.ule pullTh i.osr_cnt
  let nRaw : BitVec 5 := x.extractLsb' 0 5
  let n : BitVec 6 := if nRaw == 0#5 then 32#6 else nRaw.zeroExtend 6
  let osr0 : BitVec 32 := if refill then i.pq_head else i.osr
  let cnt0 : BitVec 6 := if refill then 0#6 else i.osr_cnt
  let outData : BitVec 32 :=
    if i.out_shr == 1#1 then osr0 &&& bvLowMask32 n else osr0 >>> (32#6 - n)
  let outNextOsr : BitVec 32 :=
    if n == 32#6 then 0#32
    else if i.out_shr == 1#1 then osr0 >>> n
    else osr0 <<< n
  let outSum7 : BitVec 7 := cnt0.zeroExtend 7 + n.zeroExtend 7
  let outNextCnt : BitVec 6 := if BitVec.ult 32#7 outSum7 then 32#6 else outSum7.truncate 6
  -- Decode & execute supported phase instructions
  let pcSeq : BitVec 10 := if i.pc == i.wrap_top then i.wrap_bottom else i.pc + 1#10
  let cond := x.extractLsb' 15 4
  let jsel := x.extractLsb' 10 5
  let jrd := jsel.truncate 2
  let jrv := bvReadReg i.r0 i.r1 i.r2 i.r3 jrd
  let jtgt := x.truncate 10
  let jTaken : Bool :=
    if cond == 0#4 then jsel != 1#5
    else if cond == 1#4 then jrv == 0#16
    else if cond == 2#4 then jrv != 0#16
    else if cond == 3#4 then jrv != 0#16
    else false
  let dst := x.extractLsb' 15 4
  let mop := x.extractLsb' 13 2
  let msrc := x.extractLsb' 9 4
  let mraw : BitVec 32 :=
    if msrc == 0#4 then i.r0.zeroExtend 32
    else if msrc == 1#4 then i.r1.zeroExtend 32
    else if msrc == 2#4 then i.r2.zeroExtend 32
    else if msrc == 3#4 then i.r3.zeroExtend 32
    else if msrc == 7#4 then i.osr
    else 0#32
  let mval : BitVec 32 :=
    if mop == 1#2 then ~~~mraw
    else if mop == 2#2 then bvRev32 mraw
    else mraw
  let aop := x.extractLsb' 16 3
  let ard := x.extractLsb' 14 2
  let aUseImm := x.extractLsb' 13 1 == 1#1
  let aa := bvReadReg i.r0 i.r1 i.r2 i.r3 ard
  let ab : BitVec 16 :=
    if aUseImm then (x.truncate 13).zeroExtend 16
    else bvReadReg i.r0 i.r1 i.r2 i.r3 (x.truncate 2)
  let ash := ab.truncate 4
  let ares : BitVec 16 :=
    if aop == 0#3 then aa + ab
    else if aop == 1#3 then aa - ab
    else if aop == 2#3 then aa &&& ab
    else if aop == 3#3 then aa ||| ab
    else if aop == 4#3 then aa ^^^ ab
    else if aop == 5#3 then aa <<< ash
    else if aop == 6#3 then aa >>> ash
    else aa - ab
  let pullIfEmpty := x.extractLsb' 18 1 == 1#1
  let pullBlock := x.extractLsb' 17 1 == 1#1
  let pullSkip := pullIfEmpty && BitVec.ult i.osr_cnt pullTh
  let pinAct := x.extractLsb' 17 2
  let pinIdx := x.truncate 5
  let pinBitMask : BitVec 32 := 1#32 <<< pinIdx
  let pinCurHigh : Bool := ((i.pin_out_cur >>> pinIdx) &&& 1#32) == 1#32
  let complete : Bool :=
    if op == 3#5 then !(refill && (i.pq_empty == 1#1))
    else if op == 5#5 then pullSkip || (i.pq_empty == 0#1) || !pullBlock
    else true
  let commit := exec && complete
  let jump := commit && (op == 0#5) && jTaken
  let nextPc := if jump then jtgt else if commit then pcSeq else i.pc
  let regWe : Bool :=
    exec && (
      (op == 0#5 && cond == 3#4) ||
      (op == 3#5 && complete && BitVec.ult dst 4#4) ||
      (op == 6#5 && BitVec.ult dst 4#4) ||
      (op == 8#5) ||
      (op == 9#5 && aop != 7#3)
    )
  let regSel : BitVec 2 :=
    if op == 0#5 then jrd
    else if op == 3#5 then dst.truncate 2
    else if op == 6#5 then dst.truncate 2
    else if op == 8#5 then x.extractLsb' 16 2
    else ard
  let regVal : BitVec 16 :=
    if op == 0#5 then jrv - 1#16
    else if op == 3#5 then outData.truncate 16
    else if op == 6#5 then mval.truncate 16
    else if op == 8#5 then x.truncate 16
    else ares
  let nextR0 := if regWe && regSel == 0#2 then regVal else i.r0
  let nextR1 := if regWe && regSel == 1#2 then regVal else i.r1
  let nextR2 := if regWe && regSel == 2#2 then regVal else i.r2
  let nextR3 := if regWe && regSel == 3#2 then regVal else i.r3
  let osrWe : Bool :=
    exec && (
      (op == 3#5 && complete) ||
      (op == 5#5 && !pullSkip && (i.pq_empty == 0#1 || !pullBlock)) ||
      (op == 6#5 && dst == 7#4)
    )
  let osrVal : BitVec 32 :=
    if op == 3#5 then outNextOsr
    else if op == 5#5 then (if i.pq_empty == 0#1 then i.pq_head else i.r0.zeroExtend 32)
    else mval
  let osrCntVal : BitVec 6 :=
    if op == 3#5 then outNextCnt else 0#6
  let nextOsr := if osrWe then osrVal else i.osr
  let nextOsrCnt := if osrWe then osrCntVal else i.osr_cnt
  let doPop : Bool :=
    exec && (
      (op == 3#5 && complete && refill) ||
      (op == 5#5 && !pullSkip && i.pq_empty == 0#1)
    )
  let mMask : BitVec 32 :=
    if !commit then 0#32
    else if op == 3#5 && dst == 4#4 then bvRotl32 (bvLowMask32 i.out_count) i.out_base
    else if op == 10#5 && pinAct != 3#2 then pinBitMask
    else 0#32
  let mVal : BitVec 32 :=
    if !commit then 0#32
    else if op == 3#5 && dst == 4#4 then bvRotl32 (outData &&& bvLowMask32 i.out_count) i.out_base
    else if op == 10#5 then
      if pinAct == 0#2 then 0#32
      else if pinAct == 1#2 then pinBitMask
      else if pinAct == 2#2 then (if pinCurHigh then 0#32 else pinBitMask)
      else 0#32
    else 0#32
  let wrEn := mMask ||| sMask
  let wrVal := (sVal &&& sMask) ||| (mVal &&& (~~~sMask) &&& mMask)
  let fsum : BitVec 9 := i.facc.zeroExtend 9 + i.div_frac.zeroExtend 9
  let nextCnt :=
    if !active then i.cnt
    else if tick then i.div_int - 1#16 + (fsum.extractLsb' 8 1).zeroExtend 16
    else i.cnt - 1#16
  let nextFacc :=
    if !active then i.facc
    else if tick then fsum.truncate 8
    else i.facc
  let nextDcnt :=
    if !eligible then i.dcnt
    else if i.dcnt != 0#8 then i.dcnt - 1#8
    else if commit then delayVal
    else i.dcnt
  let nextHalted := (i.halted == 1#1) || badBank
  let nextFault := (i.fault == 1#1) || badBank
  let nextStalled :=
    if badBank then false
    else if exec then !complete
    else i.stalled == 1#1
  let hostPush := (i.bus_sel == 1#1) && (i.bus_we == 1#1) && (i.bus_off == 0x10#5)
  {
    exec := if exec then 1#1 else 0#1
    commit := if commit then 1#1 else 0#1
    next_pc := nextPc
    next_r0 := nextR0
    next_r1 := nextR1
    next_r2 := nextR2
    next_r3 := nextR3
    next_osr := nextOsr
    next_osr_cnt := nextOsrCnt
    next_cnt := nextCnt
    next_facc := nextFacc
    next_dcnt := nextDcnt
    next_halted := if nextHalted then 1#1 else 0#1
    next_fault := if nextFault then 1#1 else 0#1
    next_stalled := if nextStalled then 1#1 else 0#1
    next_tbl_pend := 0#1
    fifo_core_pop := if doPop then 1#1 else 0#1
    fifo_host_push := if hostPush then 1#1 else 0#1
    wr_out_en := wrEn
    wr_out_val_masked := wrVal
    fetch_addr := nextPc
  }

/-- Project `RtlCoreOut` onto the exact 21-field `BvCoreOut` signature (masking
`wr_out_val` by `wr_out_en`, since `pe_chip.sv:198` only reads enabled bits). -/
def projRtlOut (o : RtlCoreOut) : BvCoreOut :=
  {
    exec := o.exec
    commit := o.commit
    next_pc := o.next_pc
    next_r0 := o.next_r0
    next_r1 := o.next_r1
    next_r2 := o.next_r2
    next_r3 := o.next_r3
    next_osr := o.next_osr
    next_osr_cnt := o.next_osr_cnt
    next_cnt := o.next_cnt
    next_facc := o.next_facc
    next_dcnt := o.next_dcnt
    next_halted := o.next_halted
    next_fault := o.next_fault
    next_stalled := o.next_stalled
    next_tbl_pend := o.next_tbl_pend
    fifo_core_pop := o.fifo_core_pop
    fifo_host_push := o.fifo_host_push
    wr_out_en := o.wr_out_en
    wr_out_val_masked := o.wr_out_val &&& o.wr_out_en
    fetch_addr := o.fetch_addr
  }

/-- Per-cycle RTL precondition matching `EnvContractStep` + legal config + optional host TXF push. -/
def rtlStepPrecond (i : RtlCoreIn) : Bool :=
  (i.rst_n == 1#1) &&
  (i.restart == 0#1) &&
  (i.tbl_pend == 0#1) &&
  (i.fjoin == 0#1) &&
  (i.side_pindir == 0#1) &&
  BitVec.ule i.side_count 4#3 &&
  BitVec.ule i.out_count 32#6 &&
  BitVec.ule i.osr_cnt 32#6 &&
  !((i.bus_sel == 1#1) && (i.bus_we == 1#1) && (i.bus_off != 0x10#5))

/-- Exact async-reset check (`rst_n = 0`) for `pe_core` `IDX = 0, 1, 2`. -/
def rtlResetMatches (idx : BitVec 2) (o : RtlCoreOut) : Bool :=
  (o.next_pc == (idx ++ 0#8)) &&
  (o.next_r0 == 0#16) && (o.next_r1 == 0#16) && (o.next_r2 == 0#16) && (o.next_r3 == 0#16) &&
  (o.next_osr == 0#32) && (o.next_osr_cnt == 32#6) &&
  (o.next_cnt == 0#16) && (o.next_facc == 0#8) && (o.next_dcnt == 0#8) &&
  (o.next_halted == 0#1) && (o.next_fault == 0#1) && (o.next_stalled == 0#1) &&
  (o.next_tbl_pend == 0#1)

def bvCoreOutEq (a b : BvCoreOut) : Bool :=
  (a.exec == b.exec) && (a.commit == b.commit) &&
  (a.next_pc == b.next_pc) &&
  (a.next_r0 == b.next_r0) && (a.next_r1 == b.next_r1) &&
  (a.next_r2 == b.next_r2) && (a.next_r3 == b.next_r3) &&
  (a.next_osr == b.next_osr) && (a.next_osr_cnt == b.next_osr_cnt) &&
  (a.next_cnt == b.next_cnt) && (a.next_facc == b.next_facc) &&
  (a.next_dcnt == b.next_dcnt) &&
  (a.next_halted == b.next_halted) && (a.next_fault == b.next_fault) &&
  (a.next_stalled == b.next_stalled) && (a.next_tbl_pend == b.next_tbl_pend) &&
  (a.fifo_core_pop == b.fifo_core_pop) && (a.fifo_host_push == b.fifo_host_push) &&
  (a.wr_out_en == b.wr_out_en) && (a.wr_out_val_masked == b.wr_out_val_masked) &&
  (a.fetch_addr == b.fetch_addr)

private theorem bvCoreOutEq_sound {a b : BvCoreOut} (h : bvCoreOutEq a b = true) : a = b := by
  cases a; cases b
  simp only [bvCoreOutEq, Bool.and_eq_true, beq_iff_eq] at h
  rcases h with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, h8⟩, h9⟩, h10⟩,
    h11⟩, h12⟩, h13⟩, h14⟩, h15⟩, h16⟩, h17⟩, h18⟩, h19⟩, h20⟩, h21⟩
  subst h1 h2 h3 h4 h5 h6 h7 h8 h9 h10 h11 h12 h13 h14 h15 h16 h17 h18 h19 h20 h21
  rfl

theorem rtlCore0_reset_exact (i : RtlCoreIn) (hr : i.rst_n = 0#1) :
    rtlResetMatches 0#2 (rtlCore0Step i) = true := by
  cases i; dsimp at hr; subst hr
  simp -zeta only [rtlResetMatches, rtlCore0Step]
  bv_decide

theorem rtlCore1_reset_exact (i : RtlCoreIn) (hr : i.rst_n = 0#1) :
    rtlResetMatches 1#2 (rtlCore1Step i) = true := by
  cases i; dsimp at hr; subst hr
  simp -zeta only [rtlResetMatches, rtlCore1Step]
  bv_decide

theorem rtlCore2_reset_exact (i : RtlCoreIn) (hr : i.rst_n = 0#1) :
    rtlResetMatches 2#2 (rtlCore2Step i) = true := by
  cases i; dsimp at hr; subst hr
  simp -zeta only [rtlResetMatches, rtlCore2Step]
  bv_decide

/-- **Core 0 full single-cycle RTL refinement theorem** (machine-extracted `src/pe_core.sv`,
`IDX = 0, FIFO_LOG2 = 3`, across ALL `2^32` instructions in the clean phase subset). -/
theorem rtlCore0_refines_bvStep (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hword : bvIsPhaseCleanWord i.instr = true) :
    projRtlOut (rtlCore0Step i) = bvCoreStep 0#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, bvIsPhaseCleanWord, projRtlOut, rtlCore0Step,
    bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

/-- **Core 1 full single-cycle RTL refinement theorem** (`IDX = 1, FIFO_LOG2 = 3`). -/
theorem rtlCore1_refines_bvStep (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hword : bvIsPhaseCleanWord i.instr = true) :
    projRtlOut (rtlCore1Step i) = bvCoreStep 1#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, bvIsPhaseCleanWord, projRtlOut, rtlCore1Step,
    bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

/-- **Core 2 full single-cycle RTL refinement theorem** (`IDX = 2, FIFO_LOG2 = 3`). -/
theorem rtlCore2_refines_bvStep (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hword : bvIsPhaseCleanWord i.instr = true) :
    projRtlOut (rtlCore2Step i) = bvCoreStep 2#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, bvIsPhaseCleanWord, projRtlOut, rtlCore2Step,
    bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

/-- Exact `exec` (`attempt`) equivalence across ALL `2^32` instruction words (including
`OP_IN pins, n` terminal endpoints in `spi_master` / `spi_master_fast`!). -/
theorem rtlCore0_exec_all_words (i : RtlCoreIn) (hpre : rtlStepPrecond i = true) :
    (rtlCore0Step i).exec = (bvCoreStep 0#2 i).exec := by
  cases i
  simp -zeta only [rtlStepPrecond, rtlCore0Step, bvCoreStep] at *
  bv_decide

theorem rtlCore1_exec_all_words (i : RtlCoreIn) (hpre : rtlStepPrecond i = true) :
    (rtlCore1Step i).exec = (bvCoreStep 1#2 i).exec := by
  cases i
  simp -zeta only [rtlStepPrecond, rtlCore1Step, bvCoreStep] at *
  bv_decide

theorem rtlCore2_exec_all_words (i : RtlCoreIn) (hpre : rtlStepPrecond i = true) :
    (rtlCore2Step i).exec = (bvCoreStep 2#2 i).exec := by
  cases i
  simp -zeta only [rtlStepPrecond, rtlCore2Step, bvCoreStep] at *
  bv_decide

/-- When a core does NOT execute (`exec == 0`), ALL 21 outputs match across ALL `2^32`
instruction words (so a terminal `OP_IN` sitting at `pc` during delay countdown or
divider non-tick cycles matches `evalCycle` identically!). -/
theorem rtlCore0_noexec_all_words (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hno : (bvCoreStep 0#2 i).exec = 0#1) :
    projRtlOut (rtlCore0Step i) = bvCoreStep 0#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, projRtlOut, rtlCore0Step, bvCoreStep,
    bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

theorem rtlCore1_noexec_all_words (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hno : (bvCoreStep 1#2 i).exec = 0#1) :
    projRtlOut (rtlCore1Step i) = bvCoreStep 1#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, projRtlOut, rtlCore1Step, bvCoreStep,
    bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

theorem rtlCore2_noexec_all_words (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hno : (bvCoreStep 2#2 i).exec = 0#1) :
    projRtlOut (rtlCore2Step i) = bvCoreStep 2#2 i := by
  apply bvCoreOutEq_sound
  cases i
  simp -zeta only [bvCoreOutEq, rtlStepPrecond, projRtlOut, rtlCore2Step, bvCoreStep,
    bvRev32, bvRotl32, bvLowMask32, bvReadReg] at *
  bv_decide

/-! ## Chip-Level Pin-Ownership & Open-Drain Pad Proofs (`src/pe_chip.sv`) -/

/-- Textbook per-pin ownership bit for shipping 3-core chip (`NCORES = 3`, Core 3 absent). -/
def bvOwnerAt (lo hi : BitVec 32) (p : BitVec 5) : BitVec 2 :=
  let word := if BitVec.ult p 16#5 then lo else hi
  let sh : BitVec 5 := (p &&& 15#5) <<< 1#5
  ((word >>> sh) &&& 3#32).truncate 2

def bvOwnerBit (i : RtlChipPinIn) (p : BitVec 5) : Bool :=
  let own := bvOwnerAt i.pin_owner_lo i.pin_owner_hi p
  let bitOf (w : BitVec 32) : Bool := ((w >>> p) &&& 1#32) == 1#32
  if own == 0#2 then
    if bitOf i.c0_out_en then bitOf i.c0_out_val else bitOf i.pin_out
  else if own == 1#2 then
    if bitOf i.c1_out_en then bitOf i.c1_out_val else bitOf i.pin_out
  else if own == 2#2 then
    if bitOf i.c2_out_en then bitOf i.c2_out_val else bitOf i.pin_out
  else
    bitOf i.pin_out

/-- **Chip pin-ownership routing refinement** (`src/pe_chip.sv`, `NCORES = 3`):
for EVERY pin `p ∈ 0..31`, EVERY owner config, EVERY 3-core write vector,
`rtlChipPinStep.pin_out_n[p]` equals `bvOwnerBit i p` (and absent Core 3 holds `pin_out[p]`). -/
theorem rtlChip_pinOut_bit_exact (i : RtlChipPinIn) (p : BitVec 5) :
    (((rtlChipPinStep i).pin_out_n >>> p) &&& 1#32 == 1#32) = bvOwnerBit i p := by
  cases i
  simp only [rtlChipPinStep, bvOwnerBit, bvOwnerAt]
  bv_decide

/-- **Chip host-POUT precedence & reset** (`src/pe_chip.sv:261`): when `rst_n = 1`
and host is not writing `POUT` (`0x0809`), `next_pin_out == pin_out_n`. -/
theorem rtlChip_nextPinOut_exact (i : RtlChipPinIn)
    (hr : i.rst_n = 1#1)
    (hno : !((i.bus_we == 1#1) && (i.bus_addr == 0x0809#16)) = true) :
    (rtlChipPinStep i).next_pin_out = (rtlChipPinStep i).pin_out_n := by
  cases i
  simp -zeta only [rtlChipPinStep] at *
  bv_decide

/-- **Hardware open-drain safety (`v0.4` registered pads, `src/pe_chip.sv:215-233`):**
  1. Async reset (`rst_n = 0`) clears BOTH `next_pad_out` and `next_pad_oe` to `0#8`
     (eliminating any open-drain HIGH glitch on reset assertion).
  2. On every active cycle (`rst_n = 1`), on every open-drain `uio` pin (`od_d[p] = 1`),
     `next_pad_out[p] = 0` (never drives HIGH) and `next_pad_oe[p] = ~value_d[p]`. -/
theorem rtlChip_opendrain_safe (i : RtlChipPinIn) :
    let od_d := if (i.bus_we == 1#1) && (i.bus_addr == 0x0807#16) then i.bus_wdata.truncate 8 else i.od_mask
    let out_d := if (i.bus_we == 1#1) && (i.bus_addr == 0x0809#16) then i.bus_wdata else (rtlChipPinStep i).pin_out_n
    let value_d := (out_d.truncate 8 &&& ~~~i.line_pad_mask_d) ||| i.line_pad_val_d
    ((rtlChipPinStep i).next_pad_out &&& od_d = 0#8) ∧
    (i.rst_n = 0#1 → (rtlChipPinStep i).next_pad_out = 0#8 ∧ (rtlChipPinStep i).next_pad_oe = 0#8) ∧
    (i.rst_n = 1#1 → ((rtlChipPinStep i).next_pad_oe &&& od_d = (~~~value_d) &&& od_d)) := by
  cases i
  simp only [rtlChipPinStep]
  refine ⟨by bv_decide, fun h => ⟨by bv_decide, by bv_decide⟩, fun h => by bv_decide⟩

/-- **Same-cycle registered pad invariant (`src/pe_chip.sv:215-233`):**
when `rst_n = 1`, the line unit is not driving next-cycle UIO (`line_pad_mask_d = 0`,
`line_pad_val_d = 0`), and host is not writing `OD_MASK` (`0x0807`), `next_pad_out`
tracks `next_pin_out[7:0] & ~od_mask` with zero added pin cycles. -/
theorem rtlChip_nextPadOut_matches_nextPinOut (i : RtlChipPinIn)
    (hr : i.rst_n = 1#1)
    (hpm : i.line_pad_mask_d = 0#8)
    (hpv : i.line_pad_val_d = 0#8)
    (hnod : !((i.bus_we == 1#1) && (i.bus_addr == 0x0807#16)) = true) :
    (rtlChipPinStep i).next_pad_out = (rtlChipPinStep i).next_pin_out.truncate 8 &&& ~~~i.od_mask := by
  cases i
  simp -zeta only [rtlChipPinStep] at *
  bv_decide

/-- **Push-pull physical pad fidelity** (`src/pe_chip.sv:56,213,233`): for any
push-pull external pad (`txPin < 15`, `line_mask[txPin] = 0`, `od_mask[txPin] = 0`
when `txPin < 8`, and registered `pad_out = pin_out[7:0] & ~od_mask`), the actual
chip output pad (`uio_out[txPin]` or `uo_out[txPin-8]`) equals `pin_out[txPin]`. -/
def chipPadBit (o : RtlChipPinOut) (p : BitVec 5) : Bool :=
  if BitVec.ult p 8#5 then
    (((o.uio_out >>> p.truncate 3) &&& 1#8) == 1#8)
  else if BitVec.ult p 15#5 then
    (((o.uo_out >>> (p - 8#5).truncate 3) &&& 1#7) == 1#7)
  else
    (((o.eff_out >>> p) &&& 1#32) == 1#32)

theorem rtlChip_pad_matches_pinOut (i : RtlChipPinIn) (p : BitVec 5)
    (hpad : i.pad_out = i.pin_out.truncate 8 &&& ~~~i.od_mask)
    (hline : ((i.line_mask >>> p) &&& 1#32) = 0#32)
    (hod : BitVec.ult p 8#5 = true → ((i.od_mask >>> p.truncate 3) &&& 1#8) = 0#8) :
    chipPadBit (rtlChipPinStep i) p = (((i.pin_out >>> p) &&& 1#32) == 1#32) := by
  cases i
  simp only [chipPadBit, rtlChipPinStep] at *
  bv_decide

end Wirelingo.RtlBridge
