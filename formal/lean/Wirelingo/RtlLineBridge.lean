/-
  Bit-exact Lean 4 `bv_decide` LRAT refinement & inductive safety proofs for
  frozen `src/pe_line.sv` (Core 0 selectable line unit — NRZ, NRZI, Manchester,
  bit stuffing, USB SE0+IDLE EOP, fractional TX divider, 2-entry TX queue,
  32-bit RX shift queue, and 21-bit signed Manchester CDR loop — ALL 38 flops
  + 9 combinational outputs = 47 outputs).

  Also discharges INSIDE Lean 4:
    - `rtlLine_in_k_le_32`: `rcount ≤ 32 → in_n ≤ 32 → in_k ≤ 32`
    - `rtlLine_queue_bounds_inv`: inductive preservation of `e_cnt ≤ 2`,
      `rcount ≤ 32`, `mn ≤ 32` across reset, `cfg_we && !wdata[0]`, and enabled steps
    - `rtlLine_manch_cdr_nowrap`: the exact 21-bit vs 23-bit signed Manchester
      CDR no-wrap assertions from `src/pe_line.sv:407-421` (`Q_LO = -720720 ≤ q ≤ 262208 = Q_HI`
      for all `P ≤ 4095`, even under mid-frame `LINEDIV` changes!)
    - `rtlLine_nrz_rload_lt_half_p`: for all `P ≥ 4`, `r_load < P / 2` (`src/pe_line.sv:424`)
    - `rtlCore0_with_line_unconditional`: composes `rtlLine_in_k_le_32` directly
      with `Wirelingo.RtlFullIsa.rtlFullCore0_exact`, eliminating Core 0's sole
      external `line_k ≤ 32` assumption inside Lean 4!
-/
import Std.Tactic.BVDecide
import Wirelingo.RtlPeriphExtracted
import Wirelingo.RtlFullIsa

namespace Wirelingo.RtlLineBridge

open Wirelingo.RtlPeriph

set_option maxRecDepth 16384
set_option maxHeartbeats 1600000

private def b1 (p : Bool) : BitVec 1 := if p then 1#1 else 0#1

private def rev32 (v : BitVec 32) : BitVec 32 :=
  let rec go : Nat → BitVec 32
    | 0 => (v.extractLsb' 31 1).zeroExtend 32
    | m + 1 => go m ||| ((v.extractLsb' (31 - (m + 1)) 1).zeroExtend 32 <<< (m + 1))
  go 31

private def lowmask32 (n : BitVec 6) : BitVec 32 :=
  if BitVec.ule 32#6 n then 0xFFFF_FFFF#32 else (1#32 <<< n) - 1#32

private def getBit32 (v : BitVec 32) (idx : BitVec 5) : Bool :=
  ((v >>> idx).truncate 1) == 1#1

-- Flat scalar helper for `pe_line.sv`'s `deliver(bit_in)` task (no tuple returns
-- from `if` so `bv_decide` stays purely bit-blasted!).
private def delivIsStuff (k rrun : BitVec 3) : Bool :=
  (k != 0#3) && (rrun == k)

private def delivStuffBad (ones bitIn rrunbit : Bool) : Bool :=
  bitIn != (if ones then false else !rrunbit)

private def delivRrun (k rrun : BitVec 3) (ones bitIn rrunbit rrunv : Bool) : BitVec 3 :=
  if delivIsStuff k rrun then
    if delivStuffBad ones bitIn rrunbit then rrun
    else if ones then 0#3
    else 1#3
  else if ones then
    if bitIn then (if rrun == 7#3 then 7#3 else rrun + 1#3) else 0#3
  else
    if rrunv && (bitIn == rrunbit) then (if rrun == 7#3 then 7#3 else rrun + 1#3) else 1#3

private def delivRrunbit (k rrun : BitVec 3) (ones bitIn rrunbit : Bool) : Bool :=
  if delivIsStuff k rrun then
    if delivStuffBad ones bitIn rrunbit then rrunbit
    else if ones then rrunbit
    else bitIn
  else if ones then rrunbit
  else bitIn

private def delivRrunv (k rrun : BitVec 3) (ones bitIn rrunbit rrunv : Bool) : Bool :=
  if delivIsStuff k rrun then
    if delivStuffBad ones bitIn rrunbit then rrunv
    else if ones then rrunv
    else true
  else if ones then rrunv
  else true

private def delivRxOn (k rrun : BitVec 3) (ones bitIn rrunbit : Bool) : Bool :=
  !(delivIsStuff k rrun && delivStuffBad ones bitIn rrunbit)

private def delivNewV (k rrun : BitVec 3) : Bool :=
  !delivIsStuff k rrun

private def delivNewEnd (k rrun : BitVec 3) (ones bitIn rrunbit : Bool) : Bool :=
  delivIsStuff k rrun && delivStuffBad ones bitIn rrunbit

def specLineStep (i : RtlLineIn) : RtlLineOut :=
  let en := i.cfg.extractLsb' 0 1 == 1#1
  let code := i.cfg.extractLsb' 1 2
  let k := i.cfg.extractLsb' 3 3
  let ones := i.cfg.extractLsb' 6 1 == 1#1
  let diff := i.cfg.extractLsb' 7 1 == 1#1
  let endm := i.cfg.extractLsb' 8 2
  let endb := i.cfg.extractLsb' 10 3
  let idle := i.cfg.extractLsb' 13 1 == 1#1
  let rx_en := i.cfg.extractLsb' 14 1 == 1#1
  let nrzi := code == 1#2
  let manch := code == 2#2
  let spb : BitVec 4 := if manch then 2#4 else 1#4
  let p := i.div.extractLsb' 16 16

  -- Core 0 view
  let room := en && (i.e_cnt != 2#2)
  let in_ok := en && (BitVec.ule i.in_n i.rcount || i.end_pend == 1#1)
  let in_k : BitVec 6 :=
    if !en then 0#6
    else if BitVec.ule i.in_n i.rcount then i.in_n
    else if i.end_pend == 1#1 then i.rcount
    else 0#6
  let in_t := en && !(BitVec.ule i.in_n i.rcount) && (i.end_pend == 1#1)
  let in_val := i.rq

  -- Pins
  let txn_pin := i.txp + 1#5
  let driving := en && (i.tx_on == 1#1)
  let drv_mask :=
    if !driving then 0#32
    else (1#32 <<< i.txp) ||| (if diff then (1#32 <<< txn_pin) else 0#32)
  let drv_val :=
    if !driving then 0#32
    else ((0#31 ++ i.level) <<< i.txp) |||
         (if diff then ((0#31 ++ i.txn) <<< txn_pin) else 0#32)

  -- TX combinational
  let head_idx := if i.e_msb0 == 1#1 then i.e_n0 - 1#6 - i.e_pos else i.e_pos
  let head_bit := getBit32 i.e_data0 (head_idx.extractLsb' 0 5)
  let fs : BitVec 9 := (0#1 ++ i.tfacc) + (0#1 ++ i.div.extractLsb' 0 8)
  let tload : BitVec 16 := (0#8 ++ i.div.extractLsb' 8 8) - 1#16 + (0#15 ++ fs.extractLsb' 8 1)

  let txOn0 := i.tx_on == 1#1
  let startTx := en && !txOn0 && (i.e_cnt != 0#2)
  let waitTick := en && txOn0 && (i.tcnt != 0#16)
  let expTick := en && txOn0 && (i.tcnt == 0#16)
  let endActive := expTick && (i.ending != 0#4)
  let eopTrans := endActive && (i.ending == 1#4) && (endm == 1#2) && (i.eop_idle == 0#1)
  let endDone := endActive && (i.ending == 1#4) && !((endm == 1#2) && (i.eop_idle == 0#1))
  let manchHalf := expTick && (i.ending == 0#4) && manch && (i.half == 0#1)
  let doNext := startTx || (expTick && (i.ending == 0#4) && !(manch && (i.half == 0#1)))

  let trun_pre := if startTx then 0#3 else i.trun
  let trunbit_pre := i.trunbit == 1#1
  let trunv_pre := if startTx then false else (i.trunv == 1#1)
  let level_pre := if startTx then idle else if eopTrans then idle else if manchHalf then (i.bit_q == 1#1) else (i.level == 1#1)
  let txn_pre := if startTx then !idle else if eopTrans then !idle else if manchHalf then (i.bit_q == 0#1) else (i.txn == 1#1)
  let tx_on_pre := if startTx then true else if endDone then false else txOn0
  let eop_pre := if startTx then false else if eopTrans then true else (i.eop_idle == 1#1)
  let half_pre := if manchHalf then true else (i.half == 1#1)
  let ending_pre :=
    if startTx then 0#4
    else if eopTrans then spb
    else if endActive then i.ending - 1#4
    else i.ending
  let n_tfacc := if startTx || expTick then fs.extractLsb' 0 8 else i.tfacc
  let n_tcnt := if startTx || expTick then tload else if waitTick then i.tcnt - 1#16 else i.tcnt

  let txStuff := doNext && (k != 0#3) && (trun_pre == k)
  let txData := doNext && !((k != 0#3) && (trun_pre == k)) && (i.e_cnt != 0#2)
  let txRel := doNext && !((k != 0#3) && (trun_pre == k)) && (i.e_cnt == 0#2) && ((endb == 0#3) || (endm == 0#2))
  let txEnd := doNext && !((k != 0#3) && (trun_pre == k)) && (i.e_cnt == 0#2) && !((endb == 0#3) || (endm == 0#2))
  let got := txStuff || txData
  let pop := txData
  let b := if txStuff then (if ones then false else !trunbit_pre) else if txData then head_bit else false

  let n_trun :=
    if txStuff then (if ones then 0#3 else 1#3)
    else if txData then
      if ones then (if b then (if trun_pre == 7#3 then 7#3 else trun_pre + 1#3) else 0#3)
      else (if trunv_pre && (b == trunbit_pre) then (if trun_pre == 7#3 then 7#3 else trun_pre + 1#3) else 1#3)
    else trun_pre
  let n_trunbit :=
    if txStuff then (if ones then trunbit_pre else b)
    else if txData then (if ones then trunbit_pre else b)
    else trunbit_pre
  let n_trunv :=
    if txStuff then (if ones then trunv_pre else true)
    else if txData then (if ones then trunv_pre else true)
    else trunv_pre
  let n_tx_on := if txRel then false else tx_on_pre
  let n_ending := if txEnd then (0#1 ++ endb) * spb else ending_pre
  let n_bit := if got then b else (i.bit_q == 1#1)
  let n_half := if got && !nrzi && manch then false else half_pre
  let level_end :=
    if txEnd && (endm == 1#2) then false
    else if txEnd && (endm == 2#2) then true
    else level_pre
  let n_level :=
    if got then
      if nrzi then (if !b then !level_end else level_end)
      else if manch then !b
      else b
    else level_end
  let n_txn :=
    if got then !n_level
    else if txEnd && (endm == 1#2 || endm == 2#2) then false
    else txn_pre

  -- RX combinational
  let rx := getBit32 i.pins_in i.rxp
  let rxn_pin := i.rxp + 1#5
  let rxn := getBit32 i.pins_in rxn_pin
  let rprevB := i.rprev == 1#1
  let rxmidB := i.rx_mid == 1#1
  let trans := rx != rprevB
  let remap :=
    ((i.pins_we == 1#1) && (i.wdata.extractLsb' 8 5 != i.rxp)) ||
    getBit32 i.bypass_change i.rxp ||
    (diff && !manch && getBit32 i.bypass_change rxn_pin)
  let rx_wait := i.guard != 0#2
  let p12 := p.extractLsb' 0 12
  let m_bit : BitVec 21 := 0#2 ++ p12 ++ 0#7
  let m_win : BitVec 21 := 0#4 ++ p12 ++ 0#5
  let m_wide : BitVec 21 := (0#4 ++ p12 ++ 0#5) + (0#5 ++ p12 ++ 0#4)
  let m_end : BitVec 21 := 0#3 ++ p12 ++ 0#6
  let edge1 := rxmidB != rprevB
  let edge2 := rx != rxmidB
  let m_age : BitVec 21 := if edge1 then 96#21 else 32#21
  let m_q : BitVec 21 := i.q + 128#21
  let m_e : BitVec 21 := m_q - m_age
  let m_thr : BitVec 21 := 0#21 - (if BitVec.ult i.mn 32#6 then m_wide else m_win)
  let m_in := (edge1 || edge2) && BitVec.sle m_thr m_e
  let r_load : BitVec 16 := (0#1 ++ p.extractLsb' 1 15) - (if edge1 then 2#16 else 1#16)
  let m_g : BitVec 3 :=
    if BitVec.ult i.mn 6#6 then 1#3
    else if BitVec.ult i.mn 12#6 then 2#3
    else if BitVec.ult i.mn 18#6 then 3#3
    else if BitVec.ult i.mn 24#6 then 4#3
    else 5#3
  let m_r : BitVec 21 := BitVec.sshiftRight' (m_e + (1#21 <<< (m_g - 1#3))) m_g

  let rxActive := en && rx_en && !rx_wait
  let rxOn0 := i.rx_on == 1#1
  let rxStartM := rxActive && !rxOn0 && trans && manch
  let rxStartN := rxActive && !rxOn0 && trans && !manch
  let rxMIn := rxActive && rxOn0 && manch && m_in
  let rxMEnd := rxActive && rxOn0 && manch && !m_in && BitVec.sle m_end m_q
  let rxMWait := rxActive && rxOn0 && manch && !m_in && !BitVec.sle m_end m_q
  let rxNTrans := rxActive && rxOn0 && !manch && trans
  let rxNSamp := rxActive && rxOn0 && !manch && !trans && (i.rcnt == 0#16)
  let rxNDec := rxActive && rxOn0 && !manch && !trans && (i.rcnt != 0#16)
  let rxNSe0 := rxNSamp && diff && !rx && !rxn
  let q_inc : BitVec 4 := if i.quiet == 15#4 then 15#4 else i.quiet + 1#4
  let q_lim : BitVec 4 := if k != 0#3 then (0#1 ++ k) + 2#4 else 8#4
  let rxNQuiet := rxNSamp && !rxNSe0 && BitVec.ule q_lim q_inc
  let rxNDeliv := rxNSamp && !rxNSe0 && !BitVec.ule q_lim q_inc
  let nrzBit := if nrzi then (rx == (i.rlast == 1#1)) else rx

  let d_rrun := if rxStartM then 0#3 else i.rrun
  let d_rrunbit := i.rrunbit == 1#1
  let d_rrunv := if rxStartM then false else (i.rrunv == 1#1)
  let d_bit := if rxNDeliv then nrzBit else rx
  let doDeliv := rxStartM || rxMIn || rxNDeliv

  let n_rx_on :=
    if rxStartN then true
    else if rxMEnd || rxNSe0 || rxNQuiet then false
    else if doDeliv then delivRxOn k d_rrun ones d_bit d_rrunbit
    else rxOn0
  let n_rlast := if rxStartN then rprevB else if rxNDeliv then rx else (i.rlast == 1#1)
  let n_rcnt :=
    if rxStartN || rxNTrans then r_load
    else if rxNSamp then p - 1#16
    else if rxNDec then i.rcnt - 1#16
    else i.rcnt
  let n_q :=
    if rxStartM then m_age - m_bit
    else if rxMIn then m_q - m_bit - m_r
    else if rxMWait then m_q
    else i.q
  let n_mn :=
    if rxStartM then 0#6
    else if rxMIn then (if i.mn == 32#6 then 32#6 else i.mn + 1#6)
    else i.mn
  let n_quiet :=
    if rxStartM || rxStartN || rxNTrans then 0#4
    else if rxNSamp && !rxNSe0 then q_inc
    else i.quiet
  let n_rrun :=
    if rxStartN then 0#3
    else if doDeliv then delivRrun k d_rrun ones d_bit d_rrunbit d_rrunv
    else i.rrun
  let n_rrunbit :=
    if doDeliv then delivRrunbit k d_rrun ones d_bit d_rrunbit
    else (i.rrunbit == 1#1)
  let n_rrunv :=
    if rxStartN then false
    else if doDeliv then delivRrunv k d_rrun ones d_bit d_rrunbit d_rrunv
    else (i.rrunv == 1#1)
  let new_v := doDeliv && delivNewV k d_rrun
  let new_b := if doDeliv && delivNewV k d_rrun then d_bit else false
  let new_end := rxMEnd || rxNSe0 || rxNQuiet ||
                 (doDeliv && delivNewEnd k d_rrun ones d_bit d_rrunbit)

  -- Next-cycle physical pad lookahead (`src/pe_line.sv:326-333`)
  let pos_d := if i.pins_we == 1#1 then i.wdata.extractLsb' 0 5 else i.txp
  let neg_d := pos_d + 1#5
  let pair_d := if i.cfg_we == 1#1 then (i.wdata.extractLsb' 7 1 == 1#1) else diff
  let driving_d := (if i.cfg_we == 1#1 then (i.wdata.extractLsb' 0 1 == 1#1) else en) && n_tx_on
  let plus_d : BitVec 8 := if driving_d then (1#8 <<< pos_d) else 0#8
  let minus_d : BitVec 8 := if driving_d && pair_d then (1#8 <<< neg_d) else 0#8
  let pad_mask_d := plus_d ||| minus_d
  let pad_val_d := (if n_level then plus_d else 0#8) ||| (if n_txn then minus_d else 0#8)

  -- Registers
  let rst := i.rst_n == 0#1
  let clr := (i.cfg_we == 1#1) && (i.wdata.extractLsb' 0 1 == 0#1)
  let zeroState := rst || clr
  let taken := if (i.take == 1#1) && in_ok then in_k else 0#6
  let rq_shift := i.rq >>> taken
  let rcount1 := i.rcount - taken
  let head_done := pop && (i.e_pos + 1#6 == i.e_n0)
  let e_cnt1 := i.e_cnt - (0#1 ++ b1 head_done)
  let pushB := i.push == 1#1
  let push0 := pushB && (e_cnt1 == 0#2)
  let push1 := pushB && (e_cnt1 != 0#2)
  let rxPush := new_v && BitVec.ult i.rcount 32#6
  let rxOvf := new_v && BitVec.ule 32#6 i.rcount
  let waiting_end := rx_wait && (i.end_pend == 1#1) && !((i.take == 1#1) && in_ok && in_t)
  let cut := remap && n_rx_on
  {
    r_stat := 0#10 ++ b1 (en && rx_wait) ++ i.rx_abort ++ i.ovf ++ i.end_pend ++ i.rx_on ++ i.tx_on ++ 0#2 ++ i.rcount ++ 0#6 ++ i.e_cnt
    rx_pin := i.rxp
    drv_mask := drv_mask
    drv_val := drv_val
    pad_mask_d := pad_mask_d
    pad_val_d := pad_val_d
    room := b1 room
    in_ok := b1 in_ok
    in_k := in_k
    in_t := b1 in_t
    in_val := in_val
    next_cfg := if rst then 0#15 else if i.cfg_we == 1#1 then i.wdata.extractLsb' 0 15 else i.cfg
    next_div := if rst then 0#32 else if i.div_we == 1#1 then i.wdata else i.div
    next_txp := if rst then 0#5 else if i.pins_we == 1#1 then i.wdata.extractLsb' 0 5 else i.txp
    next_rxp := if rst then 0#5 else if i.pins_we == 1#1 then i.wdata.extractLsb' 8 5 else i.rxp
    next_e_data0 := if zeroState then 0#32 else if !en then i.e_data0 else if push0 then i.push_data else if head_done then i.e_data1 else i.e_data0
    next_e_data1 := if zeroState then 0#32 else if !en then i.e_data1 else if push1 then i.push_data else i.e_data1
    next_e_n0 := if zeroState then 0#6 else if !en then i.e_n0 else if push0 then i.push_n else if head_done then i.e_n1 else i.e_n0
    next_e_n1 := if zeroState then 0#6 else if !en then i.e_n1 else if push1 then i.push_n else i.e_n1
    next_e_pos := if zeroState then 0#6 else if !en then i.e_pos else if push0 || head_done then 0#6 else if pop then i.e_pos + 1#6 else i.e_pos
    next_e_msb0 := if zeroState then 0#1 else if !en then i.e_msb0 else if push0 then i.push_msb else if head_done then i.e_msb1 else i.e_msb0
    next_e_msb1 := if zeroState then 0#1 else if !en then i.e_msb1 else if push1 then i.push_msb else i.e_msb1
    next_e_cnt := if zeroState then 0#2 else if !en then i.e_cnt else e_cnt1 + (0#1 ++ i.push)
    next_tx_on := if zeroState then 0#1 else if !en then i.tx_on else b1 n_tx_on
    next_eop_idle := if zeroState then 0#1 else if !en then i.eop_idle else b1 eop_pre
    next_half := if zeroState then 0#1 else if !en then i.half else b1 n_half
    next_bit_q := if zeroState then 0#1 else if !en then i.bit_q else b1 n_bit
    next_level := if zeroState then 0#1 else if !en then i.level else b1 n_level
    next_txn := if zeroState then 0#1 else if !en then i.txn else b1 n_txn
    next_ending := if zeroState then 0#4 else if !en then i.ending else n_ending
    next_tcnt := if zeroState then 0#16 else if !en then i.tcnt else n_tcnt
    next_tfacc := if zeroState then 0#8 else if !en then i.tfacc else n_tfacc
    next_trun := if zeroState then 0#3 else if !en then i.trun else n_trun
    next_trunbit := if zeroState then 0#1 else if !en then i.trunbit else b1 n_trunbit
    next_trunv := if zeroState then 0#1 else if !en then i.trunv else b1 n_trunv
    next_rq := if zeroState then 0#32 else if !en then i.rq else if rxPush then (rq_shift ||| ((0#31 ++ b1 new_b) <<< rcount1)) else rq_shift
    next_rcount := if zeroState then 0#6 else if !en then i.rcount else if rxPush then rcount1 + 1#6 else rcount1
    next_rx_on := if zeroState then 0#1 else if !en then i.rx_on else b1 (n_rx_on && !remap)
    next_rlast := if zeroState then 0#1 else if !en then i.rlast else b1 n_rlast
    next_rprev := if rst then 0#1 else b1 rx
    next_end_pend := if zeroState then 0#1 else if !en then i.end_pend else if new_end || cut then 1#1 else if (i.take == 1#1) && in_ok && in_t then 0#1 else i.end_pend
    next_ovf := if zeroState then 0#1 else if !en then i.ovf else if rxOvf then 1#1 else i.ovf
    next_rcnt := if zeroState then 0#16 else if !en then i.rcnt else n_rcnt
    next_q := if zeroState then 0#21 else if !en then i.q else n_q
    next_mn := if zeroState then 0#6 else if !en then i.mn else n_mn
    next_quiet := if zeroState then 0#4 else if !en then i.quiet else n_quiet
    next_rrun := if zeroState then 0#3 else if !en then i.rrun else n_rrun
    next_rrunbit := if zeroState then 0#1 else if !en then i.rrunbit else b1 n_rrunbit
    next_rrunv := if zeroState then 0#1 else if !en then i.rrunv else b1 n_rrunv
    next_guard :=
      if rst then 3#2
      else if remap then 2#2
      else if i.guard == 3#2 then 2#2
      else 0#1 ++ b1 (((i.guard.extractLsb' 1 1 == 1#1) && (i.short_history == 0#1)) || waiting_end)
    next_rx_abort := if zeroState then 0#1 else if cut then 1#1 else i.rx_abort
  }

/-- All 11 combinational outputs of `src/pe_line.sv` (`r_stat`, `rx_pin`, `drv_mask`,
`drv_val`, `pad_mask_d`, `pad_val_d`, `room`, `in_ok`, `in_k`, `in_t`, `in_val`) match `specLineStep`. -/
theorem rtlLine_comb_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.r_stat = s.r_stat ∧ o.rx_pin = s.rx_pin ∧ o.drv_mask = s.drv_mask ∧
    o.drv_val = s.drv_val ∧ o.pad_mask_d = s.pad_mask_d ∧ o.pad_val_d = s.pad_val_d ∧
    o.room = s.room ∧ o.in_ok = s.in_ok ∧
    o.in_k = s.in_k ∧ o.in_t = s.in_t ∧ o.in_val = s.in_val := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i
  dsimp only [rtlLineStep, specLineStep, b1, lowmask32, rev32, rev32.go, getBit32]
  bv_decide

/-- All 4 config registers of `src/pe_line.sv` (`cfg`, `div`, `txp`, `rxp`) match `specLineStep`. -/
theorem rtlLine_cfg_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.next_cfg = s.next_cfg ∧ o.next_div = s.next_div ∧
    o.next_txp = s.next_txp ∧ o.next_rxp = s.next_rxp := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i; dsimp only [rtlLineStep, specLineStep, b1]; bv_decide

private theorem line_tx_ctrl_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.next_tx_on = s.next_tx_on ∧ o.next_eop_idle = s.next_eop_idle ∧
    o.next_half = s.next_half ∧ o.next_bit_q = s.next_bit_q ∧
    o.next_level = s.next_level ∧ o.next_txn = s.next_txn ∧
    o.next_ending = s.next_ending ∧ o.next_tcnt = s.next_tcnt ∧
    o.next_tfacc = s.next_tfacc ∧ o.next_trun = s.next_trun ∧
    o.next_trunbit = s.next_trunbit ∧ o.next_trunv = s.next_trunv := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i; dsimp only [rtlLineStep, specLineStep, b1, getBit32]; bv_decide

private theorem line_tx_queue_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.next_e_data0 = s.next_e_data0 ∧ o.next_e_data1 = s.next_e_data1 ∧
    o.next_e_n0 = s.next_e_n0 ∧ o.next_e_n1 = s.next_e_n1 ∧
    o.next_e_pos = s.next_e_pos ∧ o.next_e_msb0 = s.next_e_msb0 ∧
    o.next_e_msb1 = s.next_e_msb1 ∧ o.next_e_cnt = s.next_e_cnt := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i; dsimp only [rtlLineStep, specLineStep, b1, getBit32]; bv_decide

private theorem line_rx_ctrl_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.next_rx_on = s.next_rx_on ∧ o.next_rlast = s.next_rlast ∧
    o.next_rprev = s.next_rprev ∧ o.next_end_pend = s.next_end_pend ∧
    o.next_ovf = s.next_ovf ∧ o.next_rcnt = s.next_rcnt ∧
    o.next_mn = s.next_mn ∧ o.next_quiet = s.next_quiet ∧
    o.next_rrun = s.next_rrun ∧ o.next_rrunbit = s.next_rrunbit ∧
    o.next_rrunv = s.next_rrunv ∧
    o.next_guard = s.next_guard ∧ o.next_rx_abort = s.next_rx_abort := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i
  dsimp only [rtlLineStep, specLineStep, b1, getBit32,
    delivIsStuff, delivStuffBad, delivRrun, delivRrunbit, delivRrunv,
    delivRxOn, delivNewV, delivNewEnd]
  bv_decide

private theorem line_rx_q_exact (i : RtlLineIn) :
    let o := rtlLineStep i; let s := specLineStep i
    o.next_q = s.next_q ∧ o.next_rcount = s.next_rcount ∧ o.next_rq = s.next_rq := by
  change let o := rtlLineStep i; let s := specLineStep i; _
  cases i
  dsimp only [rtlLineStep, specLineStep, b1, getBit32,
    delivIsStuff, delivStuffBad, delivRrun, delivRrunbit, delivRrunv,
    delivRxOn, delivNewV, delivNewEnd]
  bv_decide

/-- **Complete `src/pe_line.sv` Functional Equivalence:** ALL 51 outputs (40 flops
+ 11 combinational outputs across NRZ, NRZI, Manchester, bit-stuffing, USB EOP,
RX remap guard/`RX_ABORT`, pad lookahead, and 21-bit signed CDR) match `specLineStep` bit-for-bit. -/
theorem rtlLine_exact (i : RtlLineIn) : rtlLineStep i = specLineStep i := by
  have hc := rtlLine_comb_exact i
  have hg := rtlLine_cfg_exact i
  have ht1 := line_tx_ctrl_exact i
  have ht2 := line_tx_queue_exact i
  have hr1 := line_rx_ctrl_exact i
  have hr2 := line_rx_q_exact i
  cases ho : rtlLineStep i
  cases hs : specLineStep i
  simp only [ho, hs] at hc hg ht1 ht2 hr1 hr2
  rcases hc with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hg with ⟨rfl, rfl, rfl, rfl⟩
  rcases ht1 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases ht2 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hr1 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hr2 with ⟨rfl, rfl, rfl⟩
  rfl

/-- **`in_k ≤ 32` combinational bound** (discharging `pe_core` Core 0's `line_k ≤ 32`
hypothesis directly inside Lean 4 — unconditional on `in_n` since `rcount ≥ in_n`
already implies `in_n ≤ rcount ≤ 32`!). -/
theorem rtlLine_in_k_le_32 (i : RtlLineIn) (hrc : BitVec.ule i.rcount 32#6 = true) :
    BitVec.ule (rtlLineStep i).in_k 32#6 = true := by
  rw [rtlLine_exact]
  cases i; dsimp only [specLineStep] at *; bv_decide

/-- **Inductive Queue Bounds (`e_cnt ≤ 2`, `rcount ≤ 32`, `mn ≤ 32`):**
Matches `src/pe_line.sv:414-416` (`formal/line.sby`), under Core 0's push contract
(`push = 1 → room = 1`). Note `rcount ≤ 32` and `mn ≤ 32` hold **unconditionally**
without any `in_n` or `take` assumption! -/
theorem rtlLine_queue_bounds_inv (i : RtlLineIn)
    (he : BitVec.ule i.e_cnt 2#2 = true)
    (hr : BitVec.ule i.rcount 32#6 = true)
    (hm : BitVec.ule i.mn 32#6 = true)
    (hpush : i.push = 1#1 → (rtlLineStep i).room = 1#1) :
    let o := rtlLineStep i
    BitVec.ule o.next_e_cnt 2#2 = true ∧
    BitVec.ule o.next_rcount 32#6 = true ∧
    BitVec.ule o.next_mn 32#6 = true := by
  rw [rtlLine_exact] at hpush ⊢
  cases i
  dsimp only [specLineStep, b1, getBit32,
    delivIsStuff, delivStuffBad, delivRrun, delivRrunbit, delivRrunv,
    delivRxOn, delivNewV, delivNewEnd] at *
  bv_decide

/-- **21-bit Signed Manchester CDR No-Wrap & Bounds Invariant (`src/pe_line.sv:407-421`):**
For every legal `q ∈ [-720720, +262208]` and any `P[11:0] ≤ 4095` (even under mid-frame
`LINEDIV` changes!), the 21-bit signed arithmetic `m_q`, `m_e`, `m_r`, and `next_q`
**never wraps** (matches exact 23-bit signed arithmetic bit-for-bit) and preserves
`next_q ∈ [-720720, +262208]`. -/
theorem rtlLine_manch_cdr_nowrap (i : RtlLineIn)
    (hqlo : BitVec.sle (BitVec.ofInt 23 (-720720)) (i.q.signExtend 23) = true)
    (hqhi : BitVec.sle (i.q.signExtend 23) (BitVec.ofInt 23 262208) = true) :
    let o := rtlLineStep i
    let rx := getBit32 i.pins_in i.rxp
    let edge1 := (i.rx_mid == 1#1) != (i.rprev == 1#1)
    let edge2 := rx != (i.rx_mid == 1#1)
    let p12 := i.div.extractLsb' 16 12
    let m_win : BitVec 21 := 0#4 ++ p12 ++ 0#5
    let m_wide : BitVec 21 := (0#4 ++ p12 ++ 0#5) + (0#5 ++ p12 ++ 0#4)
    let m_age : BitVec 21 := if edge1 then 96#21 else 32#21
    let m_q : BitVec 21 := i.q + 128#21
    let m_e : BitVec 21 := m_q - m_age
    let m_g : BitVec 3 :=
      if BitVec.ult i.mn 6#6 then 1#3
      else if BitVec.ult i.mn 12#6 then 2#3
      else if BitVec.ult i.mn 18#6 then 3#3
      else if BitVec.ult i.mn 24#6 then 4#3
      else 5#3
    let m_r : BitVec 21 := BitVec.sshiftRight' (m_e + (1#21 <<< (m_g - 1#3))) m_g
    let m_in := (edge1 || edge2) && BitVec.sle (0#21 - (if BitVec.ult i.mn 32#6 then m_wide else m_win)) m_e
    let w_q : BitVec 23 := i.q.signExtend 23 + 128#23
    let w_e : BitVec 23 := w_q - m_age.signExtend 23
    let w_r : BitVec 23 := BitVec.sshiftRight' (w_e + (1#23 <<< (m_g - 1#3))) m_g
    m_q.signExtend 23 = w_q ∧
    m_e.signExtend 23 = w_e ∧
    (m_in = true → m_r.signExtend 23 = w_r) ∧
    BitVec.sle (BitVec.ofInt 23 (-720720)) (o.next_q.signExtend 23) = true ∧
    BitVec.sle (o.next_q.signExtend 23) (BitVec.ofInt 23 262208) = true := by
  rw [rtlLine_exact]
  cases i
  dsimp only [specLineStep, b1, getBit32] at *
  bv_decide

/-- **NRZ/NRZI Post-Transition Sample Counter No-Wrap (`src/pe_line.sv:424`):**
For any legal RX period `P ≥ 4`, `r_load = (P >> 1) - (edge1 ? 2 : 1) < P >> 1`. -/
theorem rtlLine_nrz_rload_lt_half_p (p : BitVec 16) (edge1 : Bool)
    (hp : BitVec.ule 4#16 p = true) :
    let halfP : BitVec 16 := 0#1 ++ p.extractLsb' 1 15
    let r_load : BitVec 16 := halfP - (if edge1 then 2#16 else 1#16)
    BitVec.ult r_load halfP = true := by
  dsimp only; bv_decide

/-- **Unconditional Full-ISA Core 0 Theorem (with `pe_line` wired in):**
Composes `rtlLine_in_k_le_32` directly with `Wirelingo.RtlFullIsa.rtlFullCore0_exact`,
discharging Core 0's sole `line_k ≤ 32` assumption inside Lean 4 whenever the wired
`pe_line` satisfies its inductive `rcount ≤ 32` invariant (starting from `rcount = 0` at reset). -/
theorem rtlCore0_with_line_unconditional (ci : Wirelingo.Rtl.RtlCoreIn) (li : RtlLineIn)
    (hwired : ci.line_k = (rtlLineStep li).in_k)
    (hrc : BitVec.ule li.rcount 32#6 = true) :
    Wirelingo.RtlFullIsa.fullCoreMatches 0#2 (Wirelingo.RtlFull.rtlFullCore0Step ci) ci = true := by
  apply Wirelingo.RtlFullIsa.rtlFullCore0_exact ci
  rw [hwired]
  exact rtlLine_in_k_le_32 li hrc

end Wirelingo.RtlLineBridge
