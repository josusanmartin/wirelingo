import Std.Tactic.BVDecide
import Wirelingo.RtlFullCoreExtracted
import Wirelingo.PulseTeachFull

/-!
# Full ISA v0.3 Machine-Checked SV → Lean 4 Bridge (`Wirelingo.RtlFullIsa`)

Extends the SV → Lean 4 bridge (`Wirelingo.RtlBridge`) to the **ENTIRE**
Wirelingo ISA v0.3 across **ALL `2³²` instruction encodings**, **ALL 14
opcodes (`0..13`) + ALL 18 reserved NOP opcodes (`14..31`)**, **ALL 3 shipping
cores (`IDX ∈ {0, 1, 2}`, `FIFO_LOG2 = 3`)**, and **ALL 89 extracted output
vectors** (all 31 architectural flops, all 26 config flops, all 7 `pe_cg`
clock-gate enables, all 18 primary outputs + `crc_eff`, and all 7 `pe_fifos`
output ports) of frozen `src/pe_core.sv`!

## Independent Golden Specification (Zero Microarchitectural Shortcuts)
`fullIsaStep` is written straight from `docs/isa.md` §4–6 (mirroring
`formal/core_isa_ref.sv`):
* **Immediate un-retimed MSB-first CRC LFSR (`crcStepImm`)**: proved bit-exact
  equivalent to `src/pe_core.sv`'s 1-cycle retimed CRC feedback pipeline
  (`crc_pend`, `crc_fbq`, `crc_w_q`, `crc_pm_q` → `crcEff`) across all 32
  widths (`1..32`), all `2³²` polynomials, same-cycle `CRCCTRL`/`POLY_HI`
  writes, `OUT CRC` / `MOV CRC` overriding `out_tap`, and host MMIO writes!
* **Separate explicit `IN` / `OUT` left & right shifters** (no shared 64-bit
  funnel shifter).
* **Separate `CMPW` (`op = 8, x[18] = 1`) and `ALU` (`op = 9`) paths**.
* **All remaining ISA features beyond `DeadlineCert`:**
  `OP_WAIT` (all 8 kinds, qualifiers, timeouts, flag clear, sticky `wevent`),
  `OP_HALT`, `M_TBL` 2-cycle bank-local table read (`tbl_pend` landing + host
  PC write cancel), `OP_IN` (all 16 sources + `IN LINE` + autopush + `in_tap`),
  `OP_PUSH` (`iffull`, `block`/`noblock`), `OP_OUT` (`OUT LINE`, `OUT PC`,
  `OUT CRC`, `OUT PINDIRS`, `OUT ISR`), `OP_MOV` (all 16 sources incl. `PINS`,
  `STATUS`, `FLAGS`, `PC`, `CRC`, `LR`, `TICKS`, `~`, `::` bit-reverse),
  `OP_SET` (`pins`/`pindirs`, clamped `set_count ≤ 5`), `OP_CALL` / `lr`,
  `OP_FLAG` (`set`/`clr`/`toggle`), `side_pindir`, full host MMIO read/write
  mux (`0x00..0x11`, host write priority), host RX read-ahead reservation state
  (`res_n`, `res_v`), and all 18 reserved NOP opcodes (`14..31`).

## Sole Precondition
* Core 0 (`IDX = 0`): `BitVec.ule i.line_k 32#6 = true` (explicitly discharged
  by `formal/line.sby`: `assert (in_k <= 6'd32)`).
* Cores 1 & 2 (`IDX = 1, 2`): **UNCONDITIONAL** (zero hypotheses!).

## Bonus End-to-End Link to Whole-Program `pulse_teach` (`PulseTeachFull`)
`rtlFullCore_pulse_teach_step_agrees` proves that for **every** instruction
executed by `tools/pe/pulse_teach.py` (`PIN`, `LDI`, `CMP` imm13, **`CMPW`
imm16**, `SUB`, `MOV ticks`, `MOV reg`, `WAIT pin [timeout]`, `JMP`/`!t`/`t`/
`c`/`!c`/`r--`), the Yosys-extracted `src/pe_core.sv` transition matches
`Wirelingo.PulseTeachFull.stepTick` bit-for-bit!

## Axioms
Every `bv_decide` theorem replays a CaDiCaL LRAT UNSAT proof inside Lean 4's
verified LRAT checker (`Lean.ofReduceBool`, `Lean.trustCompiler`); zero `sorryAx`.
-/

namespace Wirelingo.RtlFullIsa

open Wirelingo.Rtl
open Wirelingo.RtlFull

set_option maxRecDepth 16384
set_option maxHeartbeats 4000000

/-! ## Independent Golden ISA v0.3 Reference Functions (`docs/isa.md` §4–6) -/

def b1 (b : Bool) : BitVec 1 := if b then 1#1 else 0#1

def crcMask (w : BitVec 5) : BitVec 32 :=
  0xFFFF_FFFF#32 >>> (31#5 - w)

/-- Architectural CRC abstraction function mapping `src/pe_core.sv`'s 1-cycle
retimed pipeline registers `(crc, crc_pend, crc_fbq, crc_w_q, crc_pm_q)` to the
un-retimed ISA v0.3 CRC value (`docs/isa.md` §4.5). -/
def crcEff (crc : BitVec 32) (pend fbq : BitVec 1) (wq : BitVec 5) (pmq : BitVec 32) : BitVec 32 :=
  let maskq := crcMask wq
  if pend == 1#1 then
    (((crc <<< 1) &&& maskq) ^^^ (if fbq == 1#1 then pmq else 0#32))
  else
    crc

/-- Immediate un-retimed MSB-first CRC LFSR step (width `w + 1 ∈ 1..32`). -/
def crcStepImm (cur : BitVec 32) (w : BitVec 5) (polyFull : BitVec 32) (din : BitVec 1) : BitVec 32 :=
  let mask := crcMask w
  let polyM := polyFull &&& mask
  let msb : BitVec 1 := (cur >>> w).truncate 1
  let fb : BitVec 1 := msb ^^^ din
  let shifted := (cur <<< 1) &&& mask
  if fb == 1#1 then shifted ^^^ polyM else shifted

def bitMask32 (w : BitVec 6) : BitVec 32 :=
  if w == 0#6 then 0#32
  else if BitVec.ule 32#6 w then 0xFFFF_FFFF#32
  else (1#32 <<< w.truncate 5) - 1#32

def rotRight32 (v : BitVec 32) (sh : BitVec 5) : BitVec 32 :=
  (v >>> sh) ||| (v <<< (0#5 - sh))

def rotLeft32 (v : BitVec 32) (sh : BitVec 5) : BitVec 32 :=
  (v <<< sh) ||| (v >>> (0#5 - sh))

/-- Exact 32-bit bit-reversal (`MOV ::`). -/
def reverse32 (v : BitVec 32) : BitVec 32 :=
  let v1 := ((v >>> 1) &&& 0x5555_5555#32) ||| ((v &&& 0x5555_5555#32) <<< 1)
  let v2 := ((v1 >>> 2) &&& 0x3333_3333#32) ||| ((v1 &&& 0x3333_3333#32) <<< 2)
  let v3 := ((v2 >>> 4) &&& 0x0F0F_0F0F#32) ||| ((v2 &&& 0x0F0F_0F0F#32) <<< 4)
  let v4 := ((v3 >>> 8) &&& 0x00FF_00FF#32) ||| ((v3 &&& 0x00FF_00FF#32) <<< 8)
  (v4 >>> 16) ||| (v4 <<< 16)

def getBit32 (v : BitVec 32) (idx : BitVec 5) : Bool :=
  ((v >>> idx) &&& 1#32) == 1#32

def getBit8 (v : BitVec 8) (idx : BitVec 3) : Bool :=
  ((v >>> idx) &&& 1#8) == 1#8

def readReg (i : RtlCoreIn) (r : BitVec 2) : BitVec 16 :=
  if r == 0#2 then i.r0
  else if r == 1#2 then i.r1
  else if r == 2#2 then i.r2
  else i.r3

def status16 (i : RtlCoreIn) : BitVec 16 :=
  0#1 ++ i.fault ++ i.halted ++ i.stalled ++ 0#1 ++ i.t ++ i.c ++ i.z ++ i.rxf_level ++ i.txf_level

def readSrc (i : RtlCoreIn) (code : BitVec 4) (archCrc : BitVec 32) : BitVec 32 :=
  if code == 0#4 then i.r0.zeroExtend 32
  else if code == 1#4 then i.r1.zeroExtend 32
  else if code == 2#4 then i.r2.zeroExtend 32
  else if code == 3#4 then i.r3.zeroExtend 32
  else if code == 4#4 then rotRight32 i.pins_in i.in_base
  else if code == 6#4 then i.isr
  else if code == 7#4 then i.osr
  else if code == 9#4 then ((status16 i).extractLsb' 0 11).zeroExtend 32
  else if code == 10#4 then i.flags.zeroExtend 32
  else if code == 11#4 then i.pc.zeroExtend 32
  else if code == 12#4 then archCrc
  else if code == 14#4 then i.lr.zeroExtend 32
  else if code == 15#4 then i.tcnt.zeroExtend 32
  else 0#32

/-- Independent golden configuration next-state outputs (all 7 `pe_cg` enables + all 26 config flops). -/
structure FullCfgSpec where
  cg_en0 : BitVec 1
  cg_en1 : BitVec 1
  cg_en2 : BitVec 1
  cg_en3 : BitVec 1
  cg_en4 : BitVec 1
  cg_en5 : BitVec 1
  cg_en6 : BitVec 1
  div_int : BitVec 16
  div_frac : BitVec 8
  out_base : BitVec 5
  out_count : BitVec 6
  set_base : BitVec 5
  set_count : BitVec 3
  side_base : BitVec 5
  side_count : BitVec 3
  side_opt : BitVec 1
  side_pindir : BitVec 1
  in_base : BitVec 5
  out_shr : BitVec 1
  in_shr : BitVec 1
  autopull : BitVec 1
  autopush : BitVec 1
  fjoin : BitVec 1
  pull_thresh : BitVec 5
  push_thresh : BitVec 5
  entry : BitVec 10
  wrap_bottom : BitVec 10
  wrap_top : BitVec 10
  crc_poly : BitVec 16
  crc_poly_hi : BitVec 16
  crc_w : BitVec 5
  in_tap : BitVec 1
  out_tap : BitVec 1
  deriving DecidableEq, Repr

def fullCfgStep (idx : BitVec 2) (i : RtlCoreIn) : FullCfgSpec :=
  let hw := (i.bus_sel == 1#1) && (i.bus_we == 1#1)
  let en0 := hw && (i.bus_off == 0x00#5)
  let en1 := hw && (i.bus_off == 0x01#5)
  let en2 := hw && (i.bus_off == 0x02#5)
  let en3 := hw && (i.bus_off == 0x03#5)
  let en4 := hw && (i.bus_off == 0x04#5)
  let en5 := hw && (i.bus_off == 0x05#5)
  let en6 := hw && (i.bus_off == 0x06#5)
  let en11 := hw && (i.bus_off == 0x11#5)
  let rst := i.rst_n == 0#1
  let wd := i.bus_wdata
  { cg_en0 := b1 en0, cg_en1 := b1 en1, cg_en2 := b1 en2, cg_en3 := b1 en3,
    cg_en4 := b1 en4, cg_en5 := b1 en5, cg_en6 := b1 en6,
    div_int := if rst then 1#16 else if en0 then wd.extractLsb' 8 16 else i.div_int,
    div_frac := if rst then 0#8 else if en0 then wd.extractLsb' 0 8 else i.div_frac,
    out_base := if rst then 0#5 else if en1 then wd.extractLsb' 0 5 else i.out_base,
    out_count := if rst then 0#6 else if en1 then wd.extractLsb' 8 6 else i.out_count,
    set_base := if rst then 0#5 else if en1 then wd.extractLsb' 16 5 else i.set_base,
    set_count := if rst then 0#3 else if en1 then wd.extractLsb' 24 3 else i.set_count,
    side_base := if rst then 0#5 else if en2 then wd.extractLsb' 0 5 else i.side_base,
    side_count := if rst then 0#3 else if en2 then wd.extractLsb' 8 3 else i.side_count,
    side_opt := if rst then 0#1 else if en2 then wd.extractLsb' 12 1 else i.side_opt,
    side_pindir := if rst then 0#1 else if en2 then wd.extractLsb' 13 1 else i.side_pindir,
    in_base := if rst then 0#5 else if en2 then wd.extractLsb' 16 5 else i.in_base,
    out_shr := if rst then 0#1 else if en3 then wd.extractLsb' 0 1 else i.out_shr,
    in_shr := if rst then 0#1 else if en3 then wd.extractLsb' 1 1 else i.in_shr,
    autopull := if rst then 0#1 else if en3 then wd.extractLsb' 2 1 else i.autopull,
    autopush := if rst then 0#1 else if en3 then wd.extractLsb' 3 1 else i.autopush,
    fjoin := if rst then 0#1 else if en3 then wd.extractLsb' 4 1 else i.fjoin,
    pull_thresh := if rst then 0#5 else if en3 then wd.extractLsb' 8 5 else i.pull_thresh,
    push_thresh := if rst then 0#5 else if en3 then wd.extractLsb' 16 5 else i.push_thresh,
    entry := if rst then idx ++ 0#8 else if en4 then wd.extractLsb' 0 10 else i.entry,
    wrap_bottom := if rst then 0#10 else if en5 then wd.extractLsb' 0 10 else i.wrap_bottom,
    wrap_top := if rst then 1023#10 else if en5 then wd.extractLsb' 16 10 else i.wrap_top,
    crc_poly := if rst then 0#16 else if en6 then wd.extractLsb' 0 16 else i.crc_poly,
    crc_poly_hi := if rst then 0#16 else if en11 then wd.extractLsb' 0 16 else i.crc_poly_hi,
    crc_w := if rst then 0#5 else if en6 then wd.extractLsb' 23 1 ++ wd.extractLsb' 16 4 else i.crc_w,
    in_tap := if rst then 0#1 else if en6 then wd.extractLsb' 20 1 else i.in_tap,
    out_tap := if rst then 0#1 else if en6 then wd.extractLsb' 21 1 else i.out_tap }

def cfgOutEq (o : RtlFullCoreOut) (s : FullCfgSpec) : Bool :=
  (o.cfg_cg_en0 == s.cg_en0) && (o.cfg_cg_en1 == s.cg_en1) &&
  (o.cfg_cg_en2 == s.cg_en2) && (o.cfg_cg_en3 == s.cg_en3) &&
  (o.cfg_cg_en4 == s.cg_en4) && (o.cfg_cg_en5 == s.cg_en5) &&
  (o.cfg_cg_en6 == s.cg_en6) &&
  (o.next_div_int == s.div_int) && (o.next_div_frac == s.div_frac) &&
  (o.next_out_base == s.out_base) && (o.next_out_count == s.out_count) &&
  (o.next_set_base == s.set_base) && (o.next_set_count == s.set_count) &&
  (o.next_side_base == s.side_base) && (o.next_side_count == s.side_count) &&
  (o.next_side_opt == s.side_opt) && (o.next_side_pindir == s.side_pindir) &&
  (o.next_in_base == s.in_base) && (o.next_out_shr == s.out_shr) &&
  (o.next_in_shr == s.in_shr) && (o.next_autopull == s.autopull) &&
  (o.next_autopush == s.autopush) && (o.next_fjoin == s.fjoin) &&
  (o.next_pull_thresh == s.pull_thresh) && (o.next_push_thresh == s.push_thresh) &&
  (o.next_entry == s.entry) && (o.next_wrap_bottom == s.wrap_bottom) &&
  (o.next_wrap_top == s.wrap_top) && (o.next_crc_poly == s.crc_poly) &&
  (o.next_crc_poly_hi == s.crc_poly_hi) && (o.next_crc_w == s.crc_w) &&
  (o.next_in_tap == s.in_tap) && (o.next_out_tap == s.out_tap)

/-- Host MMIO readback + RX FIFO read-ahead reservation + host FIFO port spec. -/
structure FullBusSpec where
  crc_eff : BitVec 32
  bus_rdata : BitVec 32
  next_res_n : BitVec 2
  next_res_v : BitVec 2
  fifo_host_push : BitVec 1
  fifo_host_data : BitVec 32
  fifo_host_pop : BitVec 1
  fifo_clear_o : BitVec 1
  line_push_n : BitVec 6
  line_push_msb : BitVec 1
  line_in_n : BitVec 6
  deriving DecidableEq, Repr

def fullBusStep (i : RtlCoreIn) : FullBusSpec :=
  let archCrc := crcEff i.crc i.crc_pend i.crc_fbq i.crc_w_q i.crc_pm_q
  let fifoSel := (i.bus_sel == 1#1) && (i.bus_off == 0x10#5)
  let rv0 := i.res_v.extractLsb' 0 1 == 1#1
  let rv1 := i.res_v.extractLsb' 1 1 == 1#1
  let r0c : BitVec 2 := if (i.res_n != 0#2) && rv0 then 1#2 else 0#2
  let r1c : BitVec 2 := if (i.res_n == 2#2) && rv1 then 1#2 else 0#2
  let resReal : BitVec 2 := r0c + r1c
  let rdReal := (i.fjoin == 0#1) && (resReal != 2#2) && BitVec.ult (resReal.zeroExtend 4) i.rxf_level
  let rdWord := if resReal == 0#2 then i.rxf_head else i.rxf_head2
  let rdata :=
    if i.bus_off == 0x07#5 then archCrc
    else if i.bus_off == 0x08#5 then i.pc.zeroExtend 32
    else if i.bus_off == 0x09#5 then (status16 i).zeroExtend 32
    else if i.bus_off == 0x0A#5 then i.r0.zeroExtend 32
    else if i.bus_off == 0x0B#5 then i.r1.zeroExtend 32
    else if i.bus_off == 0x0C#5 then i.r2.zeroExtend 32
    else if i.bus_off == 0x0D#5 then i.r3.zeroExtend 32
    else if i.bus_off == 0x0E#5 then i.isr
    else if i.bus_off == 0x0F#5 then i.osr
    else if i.bus_off == 0x10#5 then (if rdReal then rdWord else 0#32)
    else 0#32
  let nrn : BitVec 2 :=
    if i.rst_n == 0#1 then 0#2
    else if (i.bus_cancel == 1#1) || (i.fifo_clear == 1#1) then 0#2
    else if fifoSel && (i.bus_commit == 1#1) && (i.res_n != 0#2) then i.res_n - 1#2
    else if fifoSel && (i.bus_snap == 1#1) && (i.res_n != 2#2) then i.res_n + 1#2
    else i.res_n
  let nrv : BitVec 2 :=
    if i.rst_n == 0#1 then 0#2
    else if (i.bus_cancel == 1#1) || (i.fifo_clear == 1#1) then i.res_v
    else if fifoSel && (i.bus_commit == 1#1) && (i.res_n != 0#2) then
      0#1 ++ i.res_v.extractLsb' 1 1
    else if fifoSel && (i.bus_snap == 1#1) && (i.res_n != 2#2) then
      if i.res_n == 0#2 then i.res_v.extractLsb' 1 1 ++ b1 rdReal
      else b1 rdReal ++ i.res_v.extractLsb' 0 1
    else i.res_v
  let cntRaw := i.instr.extractLsb' 0 5
  let cntField : BitVec 6 := if cntRaw == 0#5 then 32#6 else cntRaw.zeroExtend 6
  { crc_eff := archCrc,
    bus_rdata := rdata,
    next_res_n := nrn,
    next_res_v := nrv,
    fifo_host_push := b1 (fifoSel && (i.bus_we == 1#1)),
    fifo_host_data := i.bus_wdata,
    fifo_host_pop := b1 (fifoSel && (i.bus_commit == 1#1) && (i.res_n != 0#2) && rv0),
    fifo_clear_o := i.fifo_clear,
    line_push_n := cntField,
    line_push_msb := b1 (i.out_shr == 0#1),
    line_in_n := cntField }

def busOutEq (o : RtlFullCoreOut) (s : FullBusSpec) : Bool :=
  (o.crc_eff == s.crc_eff) &&
  (o.bus_rdata == s.bus_rdata) &&
  (o.next_res_n == s.next_res_n) &&
  (o.next_res_v == s.next_res_v) &&
  (o.fifo_host_push == s.fifo_host_push) &&
  (o.fifo_host_data == s.fifo_host_data) &&
  (o.fifo_host_pop == s.fifo_host_pop) &&
  (o.fifo_clear_o == s.fifo_clear_o) &&
  (o.line_push_n == s.line_push_n) &&
  (o.line_push_msb == s.line_push_msb) &&
  (o.line_in_n == s.line_in_n)

/-- Complete architectural core state & execution output specification (using
**immediate un-retimed** `next_crc`). -/
structure FullExecSpec where
  next_pc : BitVec 10
  next_lr : BitVec 10
  next_r0 : BitVec 16
  next_r1 : BitVec 16
  next_r2 : BitVec 16
  next_r3 : BitVec 16
  next_isr : BitVec 32
  next_osr : BitVec 32
  next_crc : BitVec 32
  next_isr_cnt : BitVec 6
  next_osr_cnt : BitVec 6
  next_z : BitVec 1
  next_c : BitVec 1
  next_t : BitVec 1
  next_dcnt : BitVec 8
  next_in_wait : BitVec 1
  next_wprev : BitVec 1
  next_wevent : BitVec 1
  next_cnt : BitVec 16
  next_tcnt : BitVec 16
  next_facc : BitVec 8
  next_halted : BitVec 1
  next_fault : BitVec 1
  next_stalled : BitVec 1
  next_tbl_pend : BitVec 1
  exec : BitVec 1
  commit : BitVec 1
  fetch_addr : BitVec 10
  wr_out_en : BitVec 32
  wr_out_val : BitVec 32
  wr_oe_en : BitVec 32
  wr_oe_val : BitVec 32
  flag_set : BitVec 8
  flag_clr : BitVec 8
  fifo_core_pop : BitVec 1
  fifo_core_push : BitVec 1
  fifo_core_data : BitVec 32
  line_push : BitVec 1
  line_push_data : BitVec 32
  line_take : BitVec 1
  deriving DecidableEq, Repr

def canExecOf (idx : BitVec 2) (i : RtlCoreIn) : Bool :=
  (i.enable == 1#1) && (i.restart == 0#1) && (i.cnt == 0#16) &&
  (i.halted == 0#1) && (i.fault == 0#1) && (i.dcnt == 0#8) &&
  (i.pc.extractLsb' 8 2 == idx) && (i.tbl_pend == 0#1)

def fullExecStep (idx : BitVec 2) (i : RtlCoreIn) : FullExecSpec :=
  let archCrc := crcEff i.crc i.crc_pend i.crc_fbq i.crc_w_q i.crc_pm_q
  let hostW := (i.bus_sel == 1#1) && (i.bus_we == 1#1)
  let hostPcW := hostW && (i.bus_off == 0x08#5)
  let hostCrcW := hostW && (i.bus_off == 0x07#5)
  let op := i.instr.extractLsb' 27 5
  let sd := i.instr.extractLsb' 19 8
  let x := i.instr.extractLsb' 0 19
  let cntRaw := x.extractLsb' 0 5
  let cntField : BitVec 6 := if cntRaw == 0#5 then 32#6 else cntRaw.zeroExtend 6
  let pullTh : BitVec 6 := if i.pull_thresh == 0#5 then 32#6 else i.pull_thresh.zeroExtend 6
  let pushTh : BitVec 6 := if i.push_thresh == 0#5 then 32#6 else i.push_thresh.zeroExtend 6
  let cmask := crcMask i.crc_w
  let polyFull : BitVec 32 := i.crc_poly_hi ++ i.crc_poly
  let pcSeq : BitVec 10 := if i.pc == i.wrap_top then i.wrap_bottom else i.pc + 1#10
  let active := (i.enable == 1#1) && (i.restart == 0#1)
  let tick := i.cnt == 0#16
  let bankOk := i.pc.extractLsb' 8 2 == idx
  -- Wait edge/diff detector
  let pinsFromIn := rotRight32 i.pins_in i.in_base
  let wk := x.extractLsb' 16 3
  let wi := x.extractLsb' 11 5
  let wpinNow := getBit32 i.pins_in wi
  let wqual := (x.extractLsb' 6 1 == 0#1) ||
               (getBit32 i.pins_in (x.extractLsb' 0 5) == (x.extractLsb' 5 1 == 1#1))
  let wprevB := i.wprev == 1#1
  let wtrans :=
    if wk == 2#3 then !wprevB && wpinNow
    else if wk == 3#3 then wprevB && !wpinNow
    else wprevB != wpinNow
  let wrefR := readReg i (x.extractLsb' 14 2)
  let wdiffNow := (((pinsFromIn.extractLsb' 0 8) ^^^ (wrefR.extractLsb' 0 8)) &&&
                   (x.extractLsb' 0 8)) != 0#8
  let wevNow := (i.wevent == 1#1) || (if wk == 7#3 then wdiffNow else (wtrans && wqual))
  -- Side-set / delay split (fires on every `canExec` attempt!)
  let sc : BitVec 3 := if BitVec.ult 4#3 i.side_count then 4#3 else i.side_count
  let dbits : BitVec 4 := 8#4 - sc.zeroExtend 4 - i.side_opt.zeroExtend 4
  let delayMask : BitVec 8 :=
    if dbits == 8#4 then 0xFF#8 else (1#8 <<< dbits.truncate 3) - 1#8
  let delayVal : BitVec 8 := sd &&& delayMask
  let sideEn : Bool := if i.side_opt == 1#1 then sd.extractLsb' 7 1 == 1#1 else true
  let sideMask4 : BitVec 4 := (1#4 <<< sc.truncate 2) - 1#4
  let sideV : BitVec 4 :=
    if sc == 4#3 then (sd >>> dbits.truncate 3).truncate 4
    else ((sd >>> dbits.truncate 3).truncate 4) &&& sideMask4
  let sidePinMask : BitVec 32 :=
    if (sc != 0#3) && sideEn then
      let rawM : BitVec 32 := if sc == 4#3 then 0xF#32 else sideMask4.zeroExtend 32
      rotLeft32 rawM i.side_base
    else 0#32
  let sidePinVal : BitVec 32 :=
    if (sc != 0#3) && sideEn then rotLeft32 (sideV.zeroExtend 32) i.side_base else 0#32
  -- Defaults after tbl_pend landing
  let osrBase := if i.tbl_pend == 1#1 then i.instr else i.osr
  let osrCntBase := if i.tbl_pend == 1#1 then 0#6 else i.osr_cnt
  -- Host CRC / register write helper
  let applyHost (sp : FullExecSpec) : FullExecSpec :=
    let r0' := if hostW && (i.bus_off == 0x0A#5) then i.bus_wdata.extractLsb' 0 16 else sp.next_r0
    let r1' := if hostW && (i.bus_off == 0x0B#5) then i.bus_wdata.extractLsb' 0 16 else sp.next_r1
    let r2' := if hostW && (i.bus_off == 0x0C#5) then i.bus_wdata.extractLsb' 0 16 else sp.next_r2
    let r3' := if hostW && (i.bus_off == 0x0D#5) then i.bus_wdata.extractLsb' 0 16 else sp.next_r3
    let crc' := if hostCrcW then
                  (if i.crc_w.extractLsb' 4 1 == 1#1 then i.bus_wdata.extractLsb' 16 16 else 0#16) ++
                  i.bus_wdata.extractLsb' 0 16
                else sp.next_crc
    let dcnt' := if hostPcW then 0#8 else sp.next_dcnt
    let iw' := if hostPcW then 0#1 else sp.next_in_wait
    { sp with next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3',
              next_crc := crc', next_dcnt := dcnt', next_in_wait := iw' }
  let applyReset (sp : FullExecSpec) : FullExecSpec :=
    if i.rst_n == 0#1 then
      { sp with
        next_pc := idx ++ 0#8, next_lr := 0#10,
        next_r0 := 0#16, next_r1 := 0#16, next_r2 := 0#16, next_r3 := 0#16,
        next_isr := 0#32, next_osr := 0#32, next_crc := 0#32,
        next_isr_cnt := 0#6, next_osr_cnt := 32#6,
        next_z := 0#1, next_c := 0#1, next_t := 0#1,
        next_dcnt := 0#8, next_in_wait := 0#1, next_wprev := 0#1, next_wevent := 0#1,
        next_cnt := 0#16, next_tcnt := 0#16, next_facc := 0#8,
        next_halted := 0#1, next_fault := 0#1, next_stalled := 0#1, next_tbl_pend := 0#1 }
    else sp
  -- Helper: divider update when active
  let fsum : BitVec 9 := i.facc.zeroExtend 9 + i.div_frac.zeroExtend 9
  let cntAct := if tick then i.div_int - 1#16 + (fsum.extractLsb' 8 1).zeroExtend 16 else i.cnt - 1#16
  let faccAct := if tick then fsum.extractLsb' 0 8 else i.facc
  let tcntAct := if tick then i.tcnt + 1#16 else i.tcnt
  let wprevAct := if i.in_wait == 1#1 then b1 wpinNow else i.wprev
  let wevAct := if i.in_wait == 1#1 then b1 wevNow else i.wevent
  let outMaskRot := rotLeft32 (bitMask32 i.out_count) i.out_base
  let wrR0 (en : Bool) (sel : BitVec 2) (v : BitVec 16) : BitVec 16 := if en && (sel == 0#2) then v else i.r0
  let wrR1 (en : Bool) (sel : BitVec 2) (v : BitVec 16) : BitVec 16 := if en && (sel == 1#2) then v else i.r1
  let wrR2 (en : Bool) (sel : BitVec 2) (v : BitVec 16) : BitVec 16 := if en && (sel == 2#2) then v else i.r2
  let wrR3 (en : Bool) (sel : BitVec 2) (v : BitVec 16) : BitVec 16 := if en && (sel == 3#2) then v else i.r3
  let baseHold : FullExecSpec :=
    { next_pc := if hostPcW then i.bus_wdata.extractLsb' 0 10 else i.pc,
      next_lr := i.lr,
      next_r0 := i.r0, next_r1 := i.r1, next_r2 := i.r2, next_r3 := i.r3,
      next_isr := i.isr, next_osr := osrBase, next_crc := archCrc,
      next_isr_cnt := i.isr_cnt, next_osr_cnt := osrCntBase,
      next_z := i.z, next_c := i.c, next_t := i.t,
      next_dcnt := i.dcnt, next_in_wait := i.in_wait, next_wprev := i.wprev, next_wevent := i.wevent,
      next_cnt := i.cnt, next_tcnt := i.tcnt, next_facc := i.facc,
      next_halted := i.halted, next_fault := i.fault, next_stalled := i.stalled, next_tbl_pend := 0#1,
      exec := 0#1, commit := 0#1,
      fetch_addr := if hostPcW then i.bus_wdata.extractLsb' 0 10 else i.pc,
      wr_out_en := 0#32, wr_out_val := 0#32, wr_oe_en := 0#32, wr_oe_val := 0#32,
      flag_set := 0#8, flag_clr := 0#8,
      fifo_core_pop := 0#1, fifo_core_push := 0#1, fifo_core_data := i.isr,
      line_push := 0#1, line_push_data := 0#32, line_take := 0#1 }
  let preHost : FullExecSpec :=
    if i.restart == 1#1 then
      { baseHold with
        next_pc := i.entry, fetch_addr := i.entry,
        next_isr := 0#32, next_osr := 0#32,
        next_isr_cnt := 0#6, next_osr_cnt := 32#6,
        next_z := 0#1, next_c := 0#1, next_t := 0#1,
        next_dcnt := 0#8, next_in_wait := 0#1, next_wprev := 0#1, next_wevent := 0#1,
        next_cnt := 0#16, next_tcnt := 0#16, next_facc := 0#8,
        next_halted := 0#1, next_fault := 0#1, next_stalled := 0#1 }
    else if !active then
      baseHold
    else if !(tick && (i.halted == 0#1) && (i.fault == 0#1)) then
      { baseHold with
        next_cnt := cntAct, next_facc := faccAct, next_tcnt := tcntAct,
        next_wprev := wprevAct, next_wevent := wevAct }
    else if i.tbl_pend == 1#1 then
      { baseHold with
        next_cnt := cntAct, next_facc := faccAct, next_tcnt := tcntAct,
        next_wprev := wprevAct, next_wevent := wevAct }
    else if i.dcnt != 0#8 then
      { baseHold with
        next_cnt := cntAct, next_facc := faccAct, next_tcnt := tcntAct,
        next_wprev := wprevAct, next_wevent := wevAct,
        next_dcnt := i.dcnt - 1#8 }
    else if !bankOk then
      { baseHold with
        next_cnt := cntAct, next_facc := faccAct, next_tcnt := tcntAct,
        next_wprev := wprevAct, next_wevent := wevAct,
        next_fault := 1#1, next_halted := 1#1, next_stalled := 0#1 }
    else
      -- canExec == true: decode & execute all 32 opcodes (0..13 + 14..31 reserved NOP)
      let actBase : FullExecSpec :=
        { baseHold with
          next_cnt := cntAct, next_facc := faccAct, next_tcnt := tcntAct,
          next_wprev := wprevAct, next_wevent := wevAct,
          next_in_wait := 0#1, exec := 1#1 }
      -- Finalize helper: apply side-set precedence, delay, stalled, fetch_addr, tbl_pend, next_pc
      let fin (comp jump didTbl : Bool) (tgt : BitVec 10)
              (ioM ioV ieM ieV : BitVec 32) (sp : FullExecSpec) : FullExecSpec :=
        let oeOut := if i.side_pindir == 0#1 then ioM ||| sidePinMask else ioM
        let ovOut := if i.side_pindir == 0#1 then (ioV &&& (~~~sidePinMask)) ||| (sidePinVal &&& sidePinMask) else ioV
        let oeDir := if i.side_pindir == 1#1 then ieM ||| sidePinMask else ieM
        let ovDir := if i.side_pindir == 1#1 then (ieV &&& (~~~sidePinMask)) ||| (sidePinVal &&& sidePinMask) else ieV
        let faddr := if hostPcW then i.bus_wdata.extractLsb' 0 10
                     else if comp then (if jump then tgt else pcSeq) else i.pc
        let tblP := comp && didTbl && !hostPcW
        { sp with
          commit := b1 comp,
          next_stalled := b1 (!comp && (op != 12#5)),
          next_dcnt := if comp then delayVal else i.dcnt,
          wr_out_en := oeOut, wr_out_val := ovOut,
          wr_oe_en := oeDir, wr_oe_val := ovDir,
          fetch_addr := faddr,
          next_tbl_pend := b1 tblP,
          next_pc := if tblP then pcSeq else faddr }
      if (op == 0#5) || (op == 13#5) then
        -- 0: JMP, 13: CALL
        let cc := x.extractLsb' 15 4
        let rs := x.extractLsb' 10 2
        let rv := readReg i rs
        let condMet :=
          if cc == 0#4 then (x.extractLsb' 10 5 != 1#5) || (i.t == 0#1)
          else if cc == 1#4 then rv == 0#16
          else if cc == 2#4 then rv != 0#16
          else if cc == 3#4 then rv != 0#16
          else if cc == 4#4 then getBit32 i.pins_in (x.extractLsb' 10 5)
          else if cc == 5#4 then !getBit32 i.pins_in (x.extractLsb' 10 5)
          else if cc == 6#4 then i.z == 1#1
          else if cc == 7#4 then i.z == 0#1
          else if cc == 8#4 then i.c == 1#1
          else if cc == 9#4 then i.c == 0#1
          else if cc == 10#4 then i.t == 1#1
          else if cc == 11#4 then BitVec.ult i.osr_cnt pullTh
          else if cc == 12#4 then i.pq_empty == 0#1
          else if cc == 13#4 then i.rx_block == 1#1
          else if cc == 14#4 then getBit8 i.flags (x.extractLsb' 10 3)
          else !getBit8 i.flags (x.extractLsb' 10 3)
        let decEn := cc == 3#4
        let r0' := wrR0 decEn rs (rv - 1#16)
        let r1' := wrR1 decEn rs (rv - 1#16)
        let r2' := wrR2 decEn rs (rv - 1#16)
        let r3' := wrR3 decEn rs (rv - 1#16)
        let lr' := if condMet && (op == 13#5) then pcSeq else i.lr
        fin true condMet false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
          { actBase with next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3', next_lr := lr' }
      else if op == 1#5 then
        -- 1: WAIT
        let wcond :=
          if wk == 0#3 then wpinNow && wqual
          else if wk == 1#3 then !wpinNow && wqual
          else if (wk == 2#3) || (wk == 3#3) || (wk == 4#3) then (i.in_wait == 1#1) && wevNow
          else if wk == 5#3 then getBit8 i.flags (wi.extractLsb' 0 3) && wqual
          else if wk == 6#3 then !getBit8 i.flags (wi.extractLsb' 0 3) && wqual
          else if i.in_wait == 1#1 then wevNow else wdiffNow
        let hasTo := x.extractLsb' 10 1 == 1#1
        let tr := x.extractLsb' 8 2
        let wtoR := readReg i tr
        let wtoNow := !wcond && hasTo && (wtoR == 0#16)
        if wcond then
          let nt := if hasTo then 0#1 else i.t
          let fclr : BitVec 8 := if (wk == 5#3) && (x.extractLsb' 7 1 == 1#1) then (1#8 <<< wi.extractLsb' 0 3) else 0#8
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with next_t := nt, flag_clr := fclr }
        else if wtoNow then
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with next_t := 1#1 }
        else
          let r0' := wrR0 hasTo tr (wtoR - 1#16)
          let r1' := wrR1 hasTo tr (wtoR - 1#16)
          let r2' := wrR2 hasTo tr (wtoR - 1#16)
          let r3' := wrR3 hasTo tr (wtoR - 1#16)
          let wp' := if i.in_wait == 0#1 then b1 wpinNow else wprevAct
          let we' := if i.in_wait == 0#1 then 0#1 else wevAct
          fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with next_in_wait := 1#1, next_wprev := wp', next_wevent := we',
                           next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3' }
      else if op == 2#5 then
        -- 2: IN (explicit left & right shifters, incl. Core 0 `IN LINE` + autopush + `in_tap`)
        let src := x.extractLsb' 15 4
        if (idx == 0#2) && (src == 13#4) then
          let kIn := i.line_k
          let inBits := i.line_val
          let newIsr :=
            if i.in_shr == 1#1 then
              let masked := inBits &&& bitMask32 kIn
              if BitVec.ule 32#6 kIn then inBits
              else if kIn == 0#6 then i.isr
              else (i.isr >>> kIn.truncate 5) ||| (masked <<< (32#6 - kIn).truncate 5)
            else
              let revIn := reverse32 inBits
              if BitVec.ule 32#6 kIn then revIn
              else if kIn == 0#6 then i.isr
              else (i.isr <<< kIn.truncate 5) ||| (revIn >>> (32#6 - kIn).truncate 5)
          let sum7 : BitVec 7 := i.isr_cnt.zeroExtend 7 + kIn.zeroExtend 7
          let sumC : BitVec 6 := if BitVec.ult 32#7 sum7 then 32#6 else sum7.truncate 6
          let doAp := (i.autopush == 1#1) && BitVec.ule pushTh sumC
          if (i.line_ok == 0#1) || (doAp && (i.rx_block == 1#1)) then
            fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
          else
            let crc' := if (i.in_tap == 1#1) && (cntField == 1#6) && (kIn == 1#6)
                        then crcStepImm archCrc i.crc_w polyFull (inBits.truncate 1)
                        else archCrc
            fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
              { actBase with
                line_take := 1#1, next_t := i.line_t,
                fifo_core_push := b1 doAp, fifo_core_data := newIsr,
                next_isr := if doAp then 0#32 else newIsr,
                next_isr_cnt := if doAp then 0#6 else sumC,
                next_crc := crc' }
        else
          let rawSrc := readSrc i src archCrc
          let inBits := rawSrc &&& bitMask32 cntField
          let newIsr :=
            if i.in_shr == 1#1 then
              if cntField == 32#6 then inBits
              else (i.isr >>> cntField.truncate 5) ||| (inBits <<< (32#6 - cntField).truncate 5)
            else
              if cntField == 32#6 then inBits
              else (i.isr <<< cntField.truncate 5) ||| inBits
          let sum7 : BitVec 7 := i.isr_cnt.zeroExtend 7 + cntField.zeroExtend 7
          let sumC : BitVec 6 := if BitVec.ult 32#7 sum7 then 32#6 else sum7.truncate 6
          let doAp := (i.autopush == 1#1) && BitVec.ule pushTh sumC
          if doAp && (i.rx_block == 1#1) then
            fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
          else
            let crc' := if (i.in_tap == 1#1) && (cntField == 1#6)
                        then crcStepImm archCrc i.crc_w polyFull (inBits.truncate 1)
                        else archCrc
            fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
              { actBase with
                fifo_core_push := b1 doAp, fifo_core_data := newIsr,
                next_isr := if doAp then 0#32 else newIsr,
                next_isr_cnt := if doAp then 0#6 else sumC,
                next_crc := crc' }
      else if op == 3#5 then
        -- 3: OUT (explicit left & right shifters, autopull, `OUT LINE`, `OUT PC`, `OUT CRC` > `out_tap`)
        let dst := x.extractLsb' 15 4
        let needRefill := (i.autopull == 1#1) && BitVec.ule pullTh i.osr_cnt
        let isLine := (idx == 0#2) && (dst == 13#4)
        if (isLine && (i.line_room == 0#1)) || (needRefill && (i.pq_empty == 1#1)) then
          fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
        else
          let osr0 := if needRefill then i.pq_head else i.osr
          let cnt0 := if needRefill then 0#6 else i.osr_cnt
          let outVal : BitVec 32 :=
            if i.out_shr == 1#1 then osr0 &&& bitMask32 cntField
            else if cntField == 32#6 then osr0 else osr0 >>> (32#6 - cntField).truncate 5
          let newOsr : BitVec 32 :=
            if cntField == 32#6 then 0#32
            else if i.out_shr == 1#1 then osr0 >>> cntField.truncate 5
            else osr0 <<< cntField.truncate 5
          let sum7 : BitVec 7 := cnt0.zeroExtend 7 + cntField.zeroExtend 7
          let newOsrCnt : BitVec 6 := if BitVec.ult 32#7 sum7 then 32#6 else sum7.truncate 6
          let crcFed := if (i.out_tap == 1#1) && (cntField == 1#6)
                        then crcStepImm archCrc i.crc_w polyFull (outVal.truncate 1)
                        else archCrc
          let crc' := if dst == 12#4 then outVal &&& cmask else crcFed
          let dstIsR := BitVec.ult dst 4#4
          let r0' := wrR0 dstIsR (dst.truncate 2) (outVal.truncate 16)
          let r1' := wrR1 dstIsR (dst.truncate 2) (outVal.truncate 16)
          let r2' := wrR2 dstIsR (dst.truncate 2) (outVal.truncate 16)
          let r3' := wrR3 dstIsR (dst.truncate 2) (outVal.truncate 16)
          let ioM := if dst == 4#4 then outMaskRot else 0#32
          let ioV := if dst == 4#4 then rotLeft32 outVal i.out_base else 0#32
          let ieM := if dst == 5#4 then outMaskRot else 0#32
          let ieV := if dst == 5#4 then rotLeft32 outVal i.out_base else 0#32
          let isr' := if dst == 6#4 then outVal else i.isr
          let isrC' := if dst == 6#4 then cntField else i.isr_cnt
          let didJmp := dst == 11#4
          let tgt := if didJmp then i.pc.extractLsb' 8 2 ++ outVal.extractLsb' 0 8 else x.extractLsb' 0 10
          fin true didJmp false tgt ioM ioV ieM ieV
            { actBase with
              fifo_core_pop := b1 needRefill,
              next_osr := newOsr, next_osr_cnt := newOsrCnt,
              next_crc := crc',
              next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3',
              next_isr := isr', next_isr_cnt := isrC',
              line_push := b1 isLine, line_push_data := if isLine then outVal else 0#32 }
      else if op == 4#5 then
        -- 4: PUSH
        let iffull := x.extractLsb' 18 1 == 1#1
        let blk := x.extractLsb' 17 1 == 1#1
        if iffull && BitVec.ult i.isr_cnt pushTh then
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
        else if i.rx_block == 1#1 then
          if blk then
            fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
          else
            fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
              { actBase with next_isr := 0#32, next_isr_cnt := 0#6 }
        else
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with fifo_core_push := 1#1, fifo_core_data := i.isr,
                           next_isr := 0#32, next_isr_cnt := 0#6 }
      else if op == 5#5 then
        -- 5: PULL
        let ifempty := x.extractLsb' 18 1 == 1#1
        let blk := x.extractLsb' 17 1 == 1#1
        if ifempty && BitVec.ult i.osr_cnt pullTh then
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
        else if i.pq_empty == 1#1 then
          if blk then
            fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
          else
            fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
              { actBase with next_osr := i.r0.zeroExtend 32, next_osr_cnt := 0#6 }
        else
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with fifo_core_pop := 1#1, next_osr := i.pq_head, next_osr_cnt := 0#6 }
      else if op == 6#5 then
        -- 6: MOV (incl. ~, :: bit-reverse, and `mop == 3` 2-cycle bank-local `M_TBL` table read!)
        let dst := x.extractLsb' 15 4
        let mop := x.extractLsb' 13 2
        let src := x.extractLsb' 9 4
        let rawSrc := readSrc i src archCrc
        let mval :=
          if mop == 1#2 then ~~~rawSrc
          else if mop == 2#2 then reverse32 rawSrc
          else rawSrc
        if mop == 3#2 then
          fin true true true (i.pc.extractLsb' 8 2 ++ mval.extractLsb' 0 8) 0#32 0#32 0#32 0#32 actBase
        else
          let dstIsR := BitVec.ult dst 4#4
          let r0' := wrR0 dstIsR (dst.truncate 2) (mval.truncate 16)
          let r1' := wrR1 dstIsR (dst.truncate 2) (mval.truncate 16)
          let r2' := wrR2 dstIsR (dst.truncate 2) (mval.truncate 16)
          let r3' := wrR3 dstIsR (dst.truncate 2) (mval.truncate 16)
          let ioM := if dst == 4#4 then outMaskRot else 0#32
          let ioV := if dst == 4#4 then rotLeft32 mval i.out_base else 0#32
          let ieM := if dst == 5#4 then outMaskRot else 0#32
          let ieV := if dst == 5#4 then rotLeft32 mval i.out_base else 0#32
          let isr' := if dst == 6#4 then mval else i.isr
          let isrC' := if dst == 6#4 then 0#6 else i.isr_cnt
          let osr' := if dst == 7#4 then mval else i.osr
          let osrC' := if dst == 7#4 then 0#6 else i.osr_cnt
          let didJmp := dst == 11#4
          let tgt := if didJmp then i.pc.extractLsb' 8 2 ++ mval.extractLsb' 0 8 else x.extractLsb' 0 10
          let crc' := if dst == 12#4 then mval &&& cmask else archCrc
          let lr' := if dst == 14#4 then mval.extractLsb' 0 10 else i.lr
          fin true didJmp false tgt ioM ioV ieM ieV
            { actBase with next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3',
                           next_isr := isr', next_isr_cnt := isrC',
                           next_osr := osr', next_osr_cnt := osrC',
                           next_crc := crc', next_lr := lr' }
      else if op == 7#5 then
        -- 7: SET (pins / pindirs, clamped set_count ≤ 5)
        let scClamped : BitVec 6 := if BitVec.ult 5#3 i.set_count then 5#6 else i.set_count.zeroExtend 6
        let sm := rotLeft32 (bitMask32 scClamped) i.set_base
        let sv := rotLeft32 ((x.extractLsb' 0 5).zeroExtend 32) i.set_base
        if x.extractLsb' 18 1 == 0#1 then
          fin true false false (x.extractLsb' 0 10) sm sv 0#32 0#32 actBase
        else
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 sm sv actBase
      else if op == 8#5 then
        -- 8: LDI (x[18]=0) / CMPW (x[18]=1, 16-bit immediate compare)
        if x.extractLsb' 18 1 == 1#1 then
          let aOp := readReg i (x.extractLsb' 14 2)
          let cmpImm : BitVec 16 := x.extractLsb' 16 2 ++ x.extractLsb' 0 14
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with next_z := b1 (aOp == cmpImm), next_c := b1 (BitVec.ult aOp cmpImm) }
        else
          let r0' := wrR0 true (x.extractLsb' 16 2) (x.extractLsb' 0 16)
          let r1' := wrR1 true (x.extractLsb' 16 2) (x.extractLsb' 0 16)
          let r2' := wrR2 true (x.extractLsb' 16 2) (x.extractLsb' 0 16)
          let r3' := wrR3 true (x.extractLsb' 16 2) (x.extractLsb' 0 16)
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
            { actBase with next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3' }
      else if op == 9#5 then
        -- 9: ALU (ADD, SUB, AND, OR, XOR, SHL, SHR, CMP; reg or imm13)
        let aop := x.extractLsb' 16 3
        let rd := x.extractLsb' 14 2
        let aOp := readReg i rd
        let bOp : BitVec 16 := if x.extractLsb' 13 1 == 1#1 then (x.extractLsb' 0 13).zeroExtend 16
                               else readReg i (x.extractLsb' 0 2)
        let sh := bOp.extractLsb' 0 4
        let sum17 : BitVec 17 := aOp.zeroExtend 17 + bOp.zeroExtend 17
        let res : BitVec 16 :=
          if aop == 0#3 then sum17.truncate 16
          else if aop == 1#3 then aOp - bOp
          else if aop == 2#3 then aOp &&& bOp
          else if aop == 3#3 then aOp ||| bOp
          else if aop == 4#3 then aOp ^^^ bOp
          else if aop == 5#3 then aOp <<< sh
          else if aop == 6#3 then aOp >>> sh
          else aOp
        let nz : Bool :=
          if aop == 7#3 then aOp == bOp else res == 0#16
        let nc : Bool :=
          if aop == 0#3 then sum17.extractLsb' 16 1 == 1#1
          else if (aop == 1#3) || (aop == 7#3) then BitVec.ult aOp bOp
          else false
        let wr : Bool := aop != 7#3
        let r0' := wrR0 wr rd res
        let r1' := wrR1 wr rd res
        let r2' := wrR2 wr rd res
        let r3' := wrR3 wr rd res
        fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
          { actBase with next_r0 := r0', next_r1 := r1', next_r2 := r2', next_r3 := r3',
                         next_z := b1 nz, next_c := b1 nc }
      else if op == 10#5 then
        -- 10: PIN (lo, hi, toggle, in)
        let act := x.extractLsb' 17 2
        let p := x.extractLsb' 0 5
        let pm : BitVec 32 := 1#32 <<< p
        if act == 0#2 then
          fin true false false (x.extractLsb' 0 10) pm 0#32 pm pm actBase
        else if act == 1#2 then
          fin true false false (x.extractLsb' 0 10) pm pm pm pm actBase
        else if act == 2#2 then
          let tv : BitVec 32 := if getBit32 i.pin_out_cur p then 0#32 else pm
          fin true false false (x.extractLsb' 0 10) pm tv 0#32 0#32 actBase
        else
          fin true false false (x.extractLsb' 0 10) 0#32 0#32 pm 0#32 actBase
      else if op == 11#5 then
        -- 11: FLAG (set, clr, toggle)
        let fi := x.extractLsb' 0 3
        let fm : BitVec 8 := 1#8 <<< fi
        let doClr := if x.extractLsb' 17 1 == 1#1 then getBit8 i.flags fi else x.extractLsb' 18 1 == 1#1
        fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
          { actBase with flag_set := if doClr then 0#8 else fm,
                         flag_clr := if doClr then fm else 0#8 }
      else if op == 12#5 then
        -- 12: HALT
        fin false false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32
          { actBase with next_halted := 1#1 }
      else
        -- 14..31: Reserved NOP
        fin true false false (x.extractLsb' 0 10) 0#32 0#32 0#32 0#32 actBase
  applyReset (applyHost preHost)

/-- Exact comparison across ALL architectural state registers, primary outputs,
FIFO handshake outputs, AND the 1-cycle retimed CRC feedback pipeline! -/
def execOutEq (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_pc == s.next_pc) &&
  (o.next_lr == s.next_lr) &&
  (o.next_r0 == s.next_r0) &&
  (o.next_r1 == s.next_r1) &&
  (o.next_r2 == s.next_r2) &&
  (o.next_r3 == s.next_r3) &&
  (o.next_isr == s.next_isr) &&
  (o.next_osr == s.next_osr) &&
  (crcEff o.next_crc o.next_crc_pend o.next_crc_fbq o.next_crc_w_q o.next_crc_pm_q == s.next_crc) &&
  (o.next_isr_cnt == s.next_isr_cnt) &&
  (o.next_osr_cnt == s.next_osr_cnt) &&
  (o.next_z == s.next_z) &&
  (o.next_c == s.next_c) &&
  (o.next_t == s.next_t) &&
  (o.next_dcnt == s.next_dcnt) &&
  (o.next_in_wait == s.next_in_wait) &&
  (o.next_wprev == s.next_wprev) &&
  (o.next_wevent == s.next_wevent) &&
  (o.next_cnt == s.next_cnt) &&
  (o.next_tcnt == s.next_tcnt) &&
  (o.next_facc == s.next_facc) &&
  (o.next_halted == s.next_halted) &&
  (o.next_fault == s.next_fault) &&
  (o.next_stalled == s.next_stalled) &&
  (o.next_tbl_pend == s.next_tbl_pend) &&
  (o.exec == s.exec) &&
  (o.commit == s.commit) &&
  (o.fetch_addr == s.fetch_addr) &&
  (o.wr_out_en == s.wr_out_en) &&
  ((o.wr_out_val &&& o.wr_out_en) == (s.wr_out_val &&& s.wr_out_en)) &&
  (o.wr_oe_en == s.wr_oe_en) &&
  ((o.wr_oe_val &&& o.wr_oe_en) == (s.wr_oe_val &&& s.wr_oe_en)) &&
  (o.flag_set == s.flag_set) &&
  (o.flag_clr == s.flag_clr) &&
  (o.fifo_core_pop == s.fifo_core_pop) &&
  (o.fifo_core_push == s.fifo_core_push) &&
  (if s.fifo_core_push == 1#1 then o.fifo_core_data == s.fifo_core_data else true) &&
  (o.line_push == s.line_push) &&
  (if s.line_push == 1#1 then o.line_push_data == s.line_push_data else true) &&
  (o.line_take == s.line_take)

def fullCoreMatches (idx : BitVec 2) (o : RtlFullCoreOut) (i : RtlCoreIn) : Bool :=
  cfgOutEq o (fullCfgStep idx i) &&
  busOutEq o (fullBusStep i) &&
  execOutEq o (fullExecStep idx i)

/-! ## Cone-Decomposed `bv_decide` LRAT Discharge (All `2³²` Encodings Per Cone) -/

def execEqCtrl (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_pc == s.next_pc) && (o.next_lr == s.next_lr) &&
  (o.fetch_addr == s.fetch_addr) && (o.exec == s.exec) && (o.commit == s.commit) &&
  (o.next_tbl_pend == s.next_tbl_pend) && (o.next_halted == s.next_halted) &&
  (o.next_fault == s.next_fault) && (o.next_stalled == s.next_stalled) &&
  (o.next_dcnt == s.next_dcnt)

def execEqRegs (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_r0 == s.next_r0) && (o.next_r1 == s.next_r1) &&
  (o.next_r2 == s.next_r2) && (o.next_r3 == s.next_r3)

def execEqIsr (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_isr == s.next_isr) && (o.next_isr_cnt == s.next_isr_cnt) &&
  (o.fifo_core_push == s.fifo_core_push) &&
  (if s.fifo_core_push == 1#1 then o.fifo_core_data == s.fifo_core_data else true)

def execEqOsr (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_osr == s.next_osr) && (o.next_osr_cnt == s.next_osr_cnt) &&
  (o.fifo_core_pop == s.fifo_core_pop)

def execEqCrc (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  crcEff o.next_crc o.next_crc_pend o.next_crc_fbq o.next_crc_w_q o.next_crc_pm_q == s.next_crc

def execEqFlags (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.next_z == s.next_z) && (o.next_c == s.next_c) && (o.next_t == s.next_t) &&
  (o.next_in_wait == s.next_in_wait) && (o.next_wprev == s.next_wprev) &&
  (o.next_wevent == s.next_wevent) && (o.next_cnt == s.next_cnt) &&
  (o.next_tcnt == s.next_tcnt) && (o.next_facc == s.next_facc) &&
  (o.flag_set == s.flag_set) && (o.flag_clr == s.flag_clr)

def execEqPinsOut (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.wr_out_en == s.wr_out_en) &&
  ((o.wr_out_val &&& o.wr_out_en) == (s.wr_out_val &&& s.wr_out_en))

def execEqPinsOe (o : RtlFullCoreOut) (s : FullExecSpec) : Bool :=
  (o.wr_oe_en == s.wr_oe_en) &&
  ((o.wr_oe_val &&& o.wr_oe_en) == (s.wr_oe_val &&& s.wr_oe_en)) &&
  (o.line_push == s.line_push) &&
  (if s.line_push == 1#1 then o.line_push_data == s.line_push_data else true) &&
  (o.line_take == s.line_take)

private theorem execOutEq_of_cones {o : RtlFullCoreOut} {s : FullExecSpec}
    (h1 : execEqCtrl o s = true) (h2 : execEqRegs o s = true)
    (h3 : execEqIsr o s = true) (h4 : execEqOsr o s = true)
    (h5 : execEqCrc o s = true) (h6 : execEqFlags o s = true)
    (h7 : execEqPinsOut o s = true) (h8 : execEqPinsOe o s = true) :
    execOutEq o s = true := by
  simp only [execEqCtrl, execEqRegs, execEqIsr, execEqOsr, execEqCrc,
    execEqFlags, execEqPinsOut, execEqPinsOe, execOutEq, Bool.and_eq_true] at *
  rcases h1 with ⟨⟨⟨⟨⟨⟨⟨⟨⟨hpc, hlr⟩, hfa⟩, hex⟩, hcom⟩, htbl⟩, hhalt⟩, hflt⟩, hst⟩, hdc⟩
  rcases h2 with ⟨⟨⟨hr0, hr1⟩, hr2⟩, hr3⟩
  rcases h3 with ⟨⟨⟨hisr, hisrc⟩, hfpush⟩, hfdat⟩
  rcases h4 with ⟨⟨hosr, hosrc⟩, hfpop⟩
  rcases h6 with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hz, hc⟩, ht⟩, hiw⟩, hwp⟩, hwe⟩, hcnt⟩, htcnt⟩, hfacc⟩, hfs⟩, hfc⟩
  rcases h7 with ⟨hwoe, hwov⟩
  rcases h8 with ⟨⟨⟨⟨hwee, hwev⟩, hlp⟩, hlpd⟩, hlt⟩
  exact ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hpc, hlr⟩, hr0⟩, hr1⟩, hr2⟩, hr3⟩,
    hisr⟩, hosr⟩, h5⟩, hisrc⟩, hosrc⟩, hz⟩, hc⟩, ht⟩, hdc⟩, hiw⟩, hwp⟩, hwe⟩,
    hcnt⟩, htcnt⟩, hfacc⟩, hhalt⟩, hflt⟩, hst⟩, htbl⟩, hex⟩, hcom⟩, hfa⟩,
    hwoe⟩, hwov⟩, hwee⟩, hwev⟩, hfs⟩, hfc⟩, hfpop⟩, hfpush⟩, hfdat⟩, hlp⟩, hlpd⟩, hlt⟩

-- Core 0 (IDX = 0) — ALL 2^32 encodings per cone!
private theorem c0_cfg (i : RtlCoreIn) : cfgOutEq (rtlFullCore0Step i) (fullCfgStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullCfgStep 0#2 i; cfgOutEq o s) = true; cases i; simp -zeta only [cfgOutEq, fullCfgStep, b1]; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_bus (i : RtlCoreIn) : busOutEq (rtlFullCore0Step i) (fullBusStep i) = true := by change (let o := rtlFullCore0Step i; let s := fullBusStep i; busOutEq o s) = true; cases i; simp -zeta only [busOutEq, fullBusStep, crcEff, crcMask, status16, b1]; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_ctrl (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) : execEqCtrl (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqCtrl o s) = true; cases i; simp -zeta only [execEqCtrl, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_regs (i : RtlCoreIn) : execEqRegs (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqRegs o s) = true; cases i; simp -zeta only [execEqRegs, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_isr (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) : execEqIsr (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqIsr o s) = true; cases i; simp -zeta only [execEqIsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_osr (i : RtlCoreIn) : execEqOsr (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqOsr o s) = true; cases i; simp -zeta only [execEqOsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_crc (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) : execEqCrc (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqCrc o s) = true; cases i; simp -zeta only [execEqCrc, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_flags (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) : execEqFlags (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqFlags o s) = true; cases i; simp -zeta only [execEqFlags, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_pout (i : RtlCoreIn) : execEqPinsOut (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqPinsOut o s) = true; cases i; simp -zeta only [execEqPinsOut, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })
private theorem c0_poe (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) : execEqPinsOe (rtlFullCore0Step i) (fullExecStep 0#2 i) = true := by change (let o := rtlFullCore0Step i; let s := fullExecStep 0#2 i; execEqPinsOe o s) = true; cases i; simp -zeta only [execEqPinsOe, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore0Step]; bv_decide (config := { timeout := 120 })

-- Core 1 (IDX = 1) — ALL 2^32 encodings per cone!
private theorem c1_cfg (i : RtlCoreIn) : cfgOutEq (rtlFullCore1Step i) (fullCfgStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullCfgStep 1#2 i; cfgOutEq o s) = true; cases i; simp -zeta only [cfgOutEq, fullCfgStep, b1]; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_bus (i : RtlCoreIn) : busOutEq (rtlFullCore1Step i) (fullBusStep i) = true := by change (let o := rtlFullCore1Step i; let s := fullBusStep i; busOutEq o s) = true; cases i; simp -zeta only [busOutEq, fullBusStep, crcEff, crcMask, status16, b1]; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_ctrl (i : RtlCoreIn) : execEqCtrl (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqCtrl o s) = true; cases i; simp -zeta only [execEqCtrl, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_regs (i : RtlCoreIn) : execEqRegs (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqRegs o s) = true; cases i; simp -zeta only [execEqRegs, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_isr (i : RtlCoreIn) : execEqIsr (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqIsr o s) = true; cases i; simp -zeta only [execEqIsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_osr (i : RtlCoreIn) : execEqOsr (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqOsr o s) = true; cases i; simp -zeta only [execEqOsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_crc (i : RtlCoreIn) : execEqCrc (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqCrc o s) = true; cases i; simp -zeta only [execEqCrc, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_flags (i : RtlCoreIn) : execEqFlags (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqFlags o s) = true; cases i; simp -zeta only [execEqFlags, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_pout (i : RtlCoreIn) : execEqPinsOut (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqPinsOut o s) = true; cases i; simp -zeta only [execEqPinsOut, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })
private theorem c1_poe (i : RtlCoreIn) : execEqPinsOe (rtlFullCore1Step i) (fullExecStep 1#2 i) = true := by change (let o := rtlFullCore1Step i; let s := fullExecStep 1#2 i; execEqPinsOe o s) = true; cases i; simp -zeta only [execEqPinsOe, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore1Step]; bv_decide (config := { timeout := 120 })

-- Core 2 (IDX = 2) — ALL 2^32 encodings per cone!
private theorem c2_cfg (i : RtlCoreIn) : cfgOutEq (rtlFullCore2Step i) (fullCfgStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullCfgStep 2#2 i; cfgOutEq o s) = true; cases i; simp -zeta only [cfgOutEq, fullCfgStep, b1]; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_bus (i : RtlCoreIn) : busOutEq (rtlFullCore2Step i) (fullBusStep i) = true := by change (let o := rtlFullCore2Step i; let s := fullBusStep i; busOutEq o s) = true; cases i; simp -zeta only [busOutEq, fullBusStep, crcEff, crcMask, status16, b1]; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_ctrl (i : RtlCoreIn) : execEqCtrl (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqCtrl o s) = true; cases i; simp -zeta only [execEqCtrl, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_regs (i : RtlCoreIn) : execEqRegs (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqRegs o s) = true; cases i; simp -zeta only [execEqRegs, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_isr (i : RtlCoreIn) : execEqIsr (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqIsr o s) = true; cases i; simp -zeta only [execEqIsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_osr (i : RtlCoreIn) : execEqOsr (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqOsr o s) = true; cases i; simp -zeta only [execEqOsr, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_crc (i : RtlCoreIn) : execEqCrc (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqCrc o s) = true; cases i; simp -zeta only [execEqCrc, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_flags (i : RtlCoreIn) : execEqFlags (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqFlags o s) = true; cases i; simp -zeta only [execEqFlags, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_pout (i : RtlCoreIn) : execEqPinsOut (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqPinsOut o s) = true; cases i; simp -zeta only [execEqPinsOut, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })
private theorem c2_poe (i : RtlCoreIn) : execEqPinsOe (rtlFullCore2Step i) (fullExecStep 2#2 i) = true := by change (let o := rtlFullCore2Step i; let s := fullExecStep 2#2 i; execEqPinsOe o s) = true; cases i; simp -zeta only [execEqPinsOe, fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; dsimp only [rtlFullCore2Step]; bv_decide (config := { timeout := 120 })

/-! ## Top-Level Full-ISA v0.3 Equivalence Theorems -/

/-- **Core 0 (`IDX = 0`, incl. `IN LINE` / `OUT LINE`) full ISA v0.3 equivalence**
across ALL `2³²` instruction encodings and ALL 89 extracted outputs of frozen
`src/pe_core.sv` (sole hypothesis `line_k ≤ 32`, discharged by `formal/line.sby`). -/
theorem rtlFullCore0_exact (i : RtlCoreIn) (hk : BitVec.ule i.line_k 32#6 = true) :
    fullCoreMatches 0#2 (rtlFullCore0Step i) i = true := by
  simp only [fullCoreMatches, Bool.and_eq_true]
  exact ⟨⟨c0_cfg i, c0_bus i⟩,
    execOutEq_of_cones (c0_ctrl i hk) (c0_regs i) (c0_isr i hk) (c0_osr i)
      (c0_crc i hk) (c0_flags i hk) (c0_pout i) (c0_poe i hk)⟩

/-- **Core 1 (`IDX = 1`) unconditional full ISA v0.3 equivalence** across ALL `2³²`
instruction encodings and ALL 89 extracted outputs of frozen `src/pe_core.sv`. -/
theorem rtlFullCore1_exact (i : RtlCoreIn) :
    fullCoreMatches 1#2 (rtlFullCore1Step i) i = true := by
  simp only [fullCoreMatches, Bool.and_eq_true]
  exact ⟨⟨c1_cfg i, c1_bus i⟩,
    execOutEq_of_cones (c1_ctrl i) (c1_regs i) (c1_isr i) (c1_osr i)
      (c1_crc i) (c1_flags i) (c1_pout i) (c1_poe i)⟩

/-- **Core 2 (`IDX = 2`) unconditional full ISA v0.3 equivalence** across ALL `2³²`
instruction encodings and ALL 89 extracted outputs of frozen `src/pe_core.sv`. -/
theorem rtlFullCore2_exact (i : RtlCoreIn) :
    fullCoreMatches 2#2 (rtlFullCore2Step i) i = true := by
  simp only [fullCoreMatches, Bool.and_eq_true]
  exact ⟨⟨c2_cfg i, c2_bus i⟩,
    execOutEq_of_cones (c2_ctrl i) (c2_regs i) (c2_isr i) (c2_osr i)
      (c2_crc i) (c2_flags i) (c2_pout i) (c2_poe i)⟩

/-- **Unified 3-Core Full ISA v0.3 Equivalence Theorem:** For every shipping core
`idx ∈ {0, 1, 2}`, every possible input state, and every one of the `2³²` 32-bit
instruction words (all 14 opcodes + all 18 reserved NOPs), Yosys-extracted
`src/pe_core.sv` matches the independent golden ISA v0.3 specification bit-for-bit
across all 89 outputs (57 state/config flops, 7 `pe_cg` enables, 18 primary outputs
+ `crc_eff`, 7 FIFO ports). -/
theorem rtlFullCore_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true) :
    fullCoreMatches (BitVec.ofNat 2 idx.val) (rtlFullCoreStep idx i) i = true := by
  rcases idx with ⟨v, hv⟩
  match v, hv with
  | 0, _ => exact rtlFullCore0_exact i hk
  | 1, _ => exact rtlFullCore1_exact i
  | 2, _ => exact rtlFullCore2_exact i

private theorem execOutEq_fields {o : RtlFullCoreOut} {s : FullExecSpec}
    (h : execOutEq o s = true) :
    o.next_pc = s.next_pc ∧ o.next_r0 = s.next_r0 ∧ o.next_r1 = s.next_r1 ∧
    o.next_r2 = s.next_r2 ∧ o.next_r3 = s.next_r3 ∧
    o.next_osr = s.next_osr ∧
    crcEff o.next_crc o.next_crc_pend o.next_crc_fbq o.next_crc_w_q o.next_crc_pm_q = s.next_crc ∧
    o.next_osr_cnt = s.next_osr_cnt ∧
    o.next_z = s.next_z ∧ o.next_c = s.next_c ∧ o.next_t = s.next_t ∧
    o.next_tcnt = s.next_tcnt ∧
    o.next_halted = s.next_halted ∧ o.next_stalled = s.next_stalled ∧
    o.next_tbl_pend = s.next_tbl_pend ∧
    o.exec = s.exec ∧ o.commit = s.commit ∧
    o.wr_out_en = s.wr_out_en ∧ o.wr_oe_en = s.wr_oe_en ∧
    o.flag_set = s.flag_set ∧ o.flag_clr = s.flag_clr := by
  simp only [execOutEq, Bool.and_eq_true, beq_iff_eq] at h
  rcases h with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hpc, _hlr⟩, hr0⟩, hr1⟩, hr2⟩, hr3⟩,
    _hisr⟩, hosr⟩, hcrc⟩, _hisrc⟩, hosrc⟩, hz⟩, hc⟩, ht⟩, _hdc⟩, _hiw⟩, _hwp⟩, _hwe⟩,
    _hcnt⟩, htcnt⟩, _hfacc⟩, hhalt⟩, _hfault⟩, hstall⟩, htbl⟩, hex⟩, hcom⟩, _hfa⟩,
    hwoe⟩, _hwov⟩, hwee⟩, _hwev⟩, hfs⟩, hfc⟩, _hfpop⟩, _hfpush⟩, _hfdat⟩, _hlp⟩, _hlpd⟩, _hlt⟩
  exact ⟨hpc, hr0, hr1, hr2, hr3, hosr, hcrc, hosrc, hz, hc, ht, htcnt,
         hhalt, hstall, htbl, hex, hcom, hwoe, hwee, hfs, hfc⟩

private theorem busOutEq_fields {o : RtlFullCoreOut} {s : FullBusSpec}
    (h : busOutEq o s = true) :
    o.crc_eff = s.crc_eff ∧ o.bus_rdata = s.bus_rdata ∧ o.next_res_n = s.next_res_n := by
  simp only [busOutEq, Bool.and_eq_true, beq_iff_eq] at h
  rcases h with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hce, hbr⟩, hrn⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩
  exact ⟨hce, hbr, hrn⟩

private theorem fullMatches_bus {idx : BitVec 2} {o : RtlFullCoreOut} {i : RtlCoreIn}
    (h : fullCoreMatches idx o i = true) : busOutEq o (fullBusStep i) = true := by
  simp only [fullCoreMatches, Bool.and_eq_true] at h; exact h.1.2

private theorem fullMatches_exec {idx : BitVec 2} {o : RtlFullCoreOut} {i : RtlCoreIn}
    (h : fullCoreMatches idx o i = true) : execOutEq o (fullExecStep idx i) = true := by
  simp only [fullCoreMatches, Bool.and_eq_true] at h; exact h.2

/-- **Standalone 1-Cycle Retimed CRC Equivalence Corollary:** Across all 3 shipping
cores, all 32 CRC widths (`1..32`), all `2³²` polynomials, same-cycle `CRCCTRL` /
`POLY_HI` writes, `OUT CRC` / `MOV CRC` overriding `out_tap`, and host MMIO writes,
`src/pe_core.sv`'s retimed feedback registers realize the immediate un-retimed
MSB-first LFSR bit-for-bit on every cycle. -/
theorem rtlFullCore_retimed_crc_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true) :
    let o := rtlFullCoreStep idx i
    o.crc_eff = crcEff i.crc i.crc_pend i.crc_fbq i.crc_w_q i.crc_pm_q ∧
    crcEff o.next_crc o.next_crc_pend o.next_crc_fbq o.next_crc_w_q o.next_crc_pm_q =
      (fullExecStep (BitVec.ofNat 2 idx.val) i).next_crc := by
  have hm := rtlFullCore_exact idx i hk
  exact ⟨(busOutEq_fields (fullMatches_bus hm)).1,
         (execOutEq_fields (fullMatches_exec hm)).2.2.2.2.2.2.1⟩

/-- **Host RX Read-Ahead Reservation Bound Invariant (`res_n ≤ 2`):**
Preserved unconditionally by extracted `src/pe_core.sv` across all 3 cores and
every possible combination of `rst_n`, `bus_cancel`, `fifo_clear`, `bus_snap`,
and `bus_commit`. -/
theorem rtlFullCore_res_n_inv (idx : Fin 3) (i : RtlCoreIn)
    (hres : BitVec.ule i.res_n 2#2 = true) :
    BitVec.ule (rtlFullCoreStep idx i).next_res_n 2#2 = true := by
  have hbus : busOutEq (rtlFullCoreStep idx i) (fullBusStep i) = true := by
    rcases idx with ⟨v, hv⟩
    match v, hv with
    | 0, _ => exact c0_bus i
    | 1, _ => exact c1_bus i
    | 2, _ => exact c2_bus i
  rw [(busOutEq_fields hbus).2.2]; clear hbus
  cases i; simp -zeta only [fullBusStep, crcEff, crcMask, status16, b1] at *; bv_decide (config := { timeout := 120 })

/-- **Bank-Local `M_TBL` Table-Read Invariant:** On any cycle where `tbl_pend = 1`
and `rst_n = 1`, `src/pe_core.sv` never executes or commits (`exec = 0, commit = 0`)
and (unless `restart = 1`) loads the fetched SRAM word `instr` directly into `osr`
with `osr_cnt = 0`. -/
theorem rtlFullCore_tbl_pend_landing (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hr : i.rst_n = 1#1) (htp : i.tbl_pend = 1#1) (hnr : i.restart = 0#1) :
    let o := rtlFullCoreStep idx i
    o.exec = 0#1 ∧ o.commit = 0#1 ∧ o.next_osr = i.instr ∧ o.next_osr_cnt = 0#6 ∧
    o.next_tbl_pend = 0#1 := by
  have hf := execOutEq_fields (fullMatches_exec (rtlFullCore_exact idx i hk))
  dsimp only
  rw [hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1]
  clear hf
  rcases idx with ⟨v, hv⟩
  match v, hv with
  | 0, _ | 1, _ | 2, _ =>
    cases i; simp -zeta only [fullExecStep, crcEff, crcMask, crcStepImm, bitMask32, rotRight32,
      rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; bv_decide (config := { timeout := 120 })

/-- **Non-Executing Side-Effect Isolation:** Whenever `canExec = false`, `src/pe_core.sv`
emits strictly zero pin-output writes, zero pin-direction writes, zero flag sets,
and zero flag clears across all 3 cores. -/
theorem rtlFullCore_no_side_effects_when_idle (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hno : canExecOf (BitVec.ofNat 2 idx.val) i = false) :
    let o := rtlFullCoreStep idx i
    o.exec = 0#1 ∧ o.wr_out_en = 0#32 ∧ o.wr_oe_en = 0#32 ∧
    o.flag_set = 0#8 ∧ o.flag_clr = 0#8 := by
  have hf := execOutEq_fields (fullMatches_exec (rtlFullCore_exact idx i hk))
  dsimp only
  rw [hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2]
  clear hf
  rcases idx with ⟨v, hv⟩
  match v, hv with
  | 0, _ | 1, _ | 2, _ =>
    cases i; simp -zeta only [fullExecStep, canExecOf, crcEff, crcMask, crcStepImm, bitMask32,
      rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; bv_decide (config := { timeout := 120 })

/-- **`OP_HALT` Latching & Non-Stall Guarantee:** On an active tick executing
`OP_HALT` (`op = 12`, `rst_n = 1`), `src/pe_core.sv` sets `halted = 1`, clears
`stalled = 0`, and does not commit (`commit = 0`). -/
theorem rtlFullCore_halt_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hr : i.rst_n = 1#1) (hex : canExecOf (BitVec.ofNat 2 idx.val) i = true)
    (hop : i.instr.extractLsb' 27 5 = 12#5) :
    let o := rtlFullCoreStep idx i
    o.commit = 0#1 ∧ o.next_halted = 1#1 ∧ o.next_stalled = 0#1 := by
  have hf := execOutEq_fields (fullMatches_exec (rtlFullCore_exact idx i hk))
  dsimp only
  rw [hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.1,
      hf.2.2.2.2.2.2.2.2.2.2.2.2.2.1]
  clear hf
  rcases idx with ⟨v, hv⟩
  match v, hv with
  | 0, _ | 1, _ | 2, _ =>
    cases i; simp -zeta only [fullExecStep, canExecOf, crcEff, crcMask, crcStepImm, bitMask32,
      rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; bv_decide (config := { timeout := 120 })

/-- **Tier 3a × Tier 3b End-to-End Link (`CMPW` imm16 exact semantics on silicon RTL):**
On an active tick executing wide compare `OP_CMPW` (`op = 8, x[18] = 1`, `rst_n = 1`,
no host writes), Yosys-extracted `src/pe_core.sv` computes exact unsigned 16-bit
`z = (r[rd] == imm16)` and `c = (r[rd] < imm16)` without modifying `r0..r3` —
matching `Wirelingo.PulseTeachFull.stepTick` bit-for-bit! -/
theorem rtlFullCore_cmpw_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hr : i.rst_n = 1#1) (hex : canExecOf (BitVec.ofNat 2 idx.val) i = true)
    (hnh : (i.bus_sel == 1#1 && i.bus_we == 1#1) = false)
    (hop : i.instr.extractLsb' 27 5 = 8#5)
    (hw : i.instr.extractLsb' 18 1 = 1#1) :
    let o := rtlFullCoreStep idx i
    let a := readReg i (i.instr.extractLsb' 14 2)
    let imm : BitVec 16 := i.instr.extractLsb' 16 2 ++ i.instr.extractLsb' 0 14
    o.next_z = b1 (a == imm) ∧ o.next_c = b1 (BitVec.ult a imm) ∧
    o.next_r0 = i.r0 ∧ o.next_r1 = i.r1 ∧ o.next_r2 = i.r2 ∧ o.next_r3 = i.r3 := by
  have hf := execOutEq_fields (fullMatches_exec (rtlFullCore_exact idx i hk))
  dsimp only
  rw [hf.2.2.2.2.2.2.2.2.1, hf.2.2.2.2.2.2.2.2.2.1,
      hf.2.1, hf.2.2.1, hf.2.2.2.1, hf.2.2.2.2.1]
  clear hf
  rcases idx with ⟨v, hv⟩
  match v, hv with
  | 0, _ | 1, _ | 2, _ =>
    cases i; simp -zeta only [fullExecStep, canExecOf, crcEff, crcMask, crcStepImm, bitMask32,
      rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *; bv_decide (config := { timeout := 120 })

private theorem fullExec_wait_level_timeout_bool (idx : BitVec 2) (i : RtlCoreIn)
    (hr : i.rst_n = 1#1) (hex : canExecOf idx i = true)
    (hnh : (i.bus_sel == 1#1 && i.bus_we == 1#1) = false)
    (hns : i.side_count = 0#3)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hto : i.instr.extractLsb' 10 1 = 1#1)
    (htr : i.instr.extractLsb' 8 2 = 3#2)
    (hnq : i.instr.extractLsb' 6 1 = 0#1) :
    let o := fullExecStep idx i
    let lvl := i.instr.extractLsb' 16 3 == 0#3
    let reqNow := getBit32 i.pins_in (i.instr.extractLsb' 11 5)
    let pcSeq := if i.pc == i.wrap_top then i.wrap_bottom else i.pc + 1#10
    ((o.wr_out_en == 0#32) && (o.next_tcnt == i.tcnt + 1#16) &&
     (o.next_pc == (if (reqNow == lvl) || (i.r3 == 0#16) then pcSeq else i.pc)) &&
     (o.next_t == (if reqNow == lvl then 0#1 else if i.r3 == 0#16 then 1#1 else i.t)) &&
     (o.next_r3 == (if reqNow == lvl then i.r3 else if i.r3 == 0#16 then 0#16 else i.r3 - 1#16))) = true := by
  cases i
  simp -zeta only [fullExecStep, canExecOf, crcEff, crcMask, crcStepImm, bitMask32,
    rotRight32, rotLeft32, reverse32, getBit32, getBit8, readReg, status16, readSrc, b1] at *
  bv_decide

/-- **Tier 3a × Tier 3b End-to-End Link (`OP_WAIT` level + timeout on silicon RTL):**
On an active tick executing an unqualified level wait `wait lvl pin p timeout r3`
(the exact instruction used in `tools/pe/pulse_teach.py`'s idle qualifier,
request interval matchers, and turnaround guard), Yosys-extracted `src/pe_core.sv`
matches `Wirelingo.PulseTeachFull.stepTick` bit-for-bit on `next_pc`, `next_r3`,
`next_t`, `next_tcnt`, and `wr_out_en = 0`. -/
theorem rtlFullCore_wait_level_timeout_exact (idx : Fin 3) (i : RtlCoreIn)
    (hk : BitVec.ule i.line_k 32#6 = true)
    (hr : i.rst_n = 1#1) (hex : canExecOf (BitVec.ofNat 2 idx.val) i = true)
    (hnh : (i.bus_sel == 1#1 && i.bus_we == 1#1) = false)
    (hns : i.side_count = 0#3)
    (hop : i.instr.extractLsb' 27 5 = 1#5)
    (hwk : i.instr.extractLsb' 16 3 = 0#3 ∨ i.instr.extractLsb' 16 3 = 1#3)
    (hto : i.instr.extractLsb' 10 1 = 1#1)
    (htr : i.instr.extractLsb' 8 2 = 3#2)
    (hnq : i.instr.extractLsb' 6 1 = 0#1) :
    let o := rtlFullCoreStep idx i
    let lvl := i.instr.extractLsb' 16 3 == 0#3
    let reqNow := getBit32 i.pins_in (i.instr.extractLsb' 11 5)
    let pcSeq := if i.pc == i.wrap_top then i.wrap_bottom else i.pc + 1#10
    o.wr_out_en = 0#32 ∧ o.next_tcnt = i.tcnt + 1#16 ∧
    o.next_pc = (if (reqNow == lvl) || (i.r3 == 0#16) then pcSeq else i.pc) ∧
    o.next_t = (if reqNow == lvl then 0#1 else if i.r3 == 0#16 then 1#1 else i.t) ∧
    o.next_r3 = (if reqNow == lvl then i.r3 else if i.r3 == 0#16 then 0#16 else i.r3 - 1#16) := by
  have hf := execOutEq_fields (fullMatches_exec (rtlFullCore_exact idx i hk))
  have hb := fullExec_wait_level_timeout_bool (BitVec.ofNat 2 idx.val) i hr hex hnh hns hop hwk hto htr hnq
  dsimp only at hb ⊢
  simp only [Bool.and_eq_true] at hb
  rcases hb with ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩
  exact ⟨hf.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1.trans (eq_of_beq h1),
         hf.2.2.2.2.2.2.2.2.2.2.2.1.trans (eq_of_beq h2),
         hf.1.trans (eq_of_beq h3),
         hf.2.2.2.2.2.2.2.2.2.2.1.trans (eq_of_beq h4),
         hf.2.2.2.2.1.trans (eq_of_beq h5)⟩

end Wirelingo.RtlFullIsa
