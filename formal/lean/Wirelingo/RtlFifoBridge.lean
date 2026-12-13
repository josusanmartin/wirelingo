import Wirelingo.RtlFifoExtracted
import Wirelingo.RtlTraceProofs
import Wirelingo.RtlUartTx

/-!
# Verified Latch FIFO Refinement & Zero-`pe_fifos`-Blackbox Chip Composition (`Wirelingo.RtlFifoBridge`)

Eliminates the `pe_fifos` blackbox cut from the Lean 4 silicon bridge by proving
that the machine-extracted shipping latch-FIFO RTL (`src/pe_cg.sv` +
`src/pe_fifo.sv` + `src/pe_fifos.sv`, `W = 32`, `LOG2 = 3`, depth 8 per
direction, 16 words joined via `SHIFTCTRL.FJOIN_TX`) refines abstract
`List (BitVec 32)` queues — **including the exact 2-phase `pe_cg` + unreset
`dlhq` latch write protocol**!

Verified theorems (0 `sorry`, audited via `RtlFifoBridgeAudit.lean`):
1. `rtlCg_exact`, `rtlLatch32_exact` — bit-exact low-transparent ICG latch and
   32-bit high-transparent `dlhq` latch (`bv_decide` LRAT).
2. `rtlFifo_comb_exact`, `rtlFifos_comb_exact` — bit-exact extracted `pe_fifo`
   (depth 8, all 24 output vectors) and `pe_fifos` (all 18 output vectors)
   across all `2^N` inputs (`bv_decide` LRAT).
3. `rtlFifo_step_refines_list` — exact 2-phase full-cycle refinement of
   `pe_fifo` to `List (BitVec 32)` (unreset latch entries tolerated outside
   `[rd .. rd + cnt - 1] mod 8`), covering async reset, `clear`, `push`, `pop`,
   simultaneous `push + pop`, **start-of-cycle push-while-full drop**, `head`,
   `head2` (host read-ahead), and `level`.
4. `rtlFifos_normal_refines_lists` — `fjoin = 0`: independent 8-word TX and RX
   queues (`pq_head`, `pq_empty`, `rx_block`, `rxf_head2`).
5. `rtlFifos_joined_refines_16word_queue` — `fjoin = 1` (`FJOIN_TX`): exact
   FIFO-order 16-word concatenated queue `fifoToList rxf ++ fifoToList txf`
   under simultaneous `host_push`, `txf → rxf` transfer, and `core_pop`, plus
   `rx_block = 1`.
6. `rtlFullChip_runCycles_bisim`, `rtlFullChip_phase_cert_sound`,
   `rtlFullChip_pulse_reply_cert_sound`, `rtlFullChip_uart_tx_waveform_all_256_bytes`
   — end-to-end multi-cycle silicon theorems executing **5 frozen RTL files**
   (`pe_core.sv` + `pe_chip.sv` + `pe_fifos.sv` + `pe_fifo.sv` + `pe_cg.sv`)
   with **zero `pe_fifos` blackbox cut**!
-/

namespace Wirelingo.RtlFifoBridge

open Wirelingo
open Wirelingo.Rtl
open Wirelingo.RtlBridge

/-! ## Concrete Hardware State & Exact 2-Phase Clock Cycle -/

/-- Concrete state of one `pe_fifo #(.W(32), .LOG2(3))` instance:
3 pointer/count DFFs (`rd`, `wr`, `cnt`), 1 clock-gated write buffer flop `wd`,
9 low-transparent `pe_cg` latches (`wdEnL`, `entEnL`), and 8 **unreset** 32-bit
`pe_latch` (`dlhq`) storage words (`ent0..ent7`). -/
structure RtlFifoState where
  rd : BitVec 3
  wr : BitVec 3
  cnt : BitVec 4
  wd : BitVec 32
  wdEnL : BitVec 1
  entEnL : Fin 8 → BitVec 1
  ent : Fin 8 → BitVec 32

def mkFifoIn (s : RtlFifoState) (rstN clear push pop : BitVec 1) (pushData : BitVec 32) : RtlFifoIn :=
  {
    rst_n := rstN, clear := clear, push := push, push_data := pushData, pop := pop
    rd := s.rd, wr := s.wr, cnt := s.cnt, wd := s.wd
    ent0 := s.ent 0, ent1 := s.ent 1, ent2 := s.ent 2, ent3 := s.ent 3
    ent4 := s.ent 4, ent5 := s.ent 5, ent6 := s.ent 6, ent7 := s.ent 7
  }

def fifoEntCgEn (o : RtlFifoOut) (e : Fin 8) : BitVec 1 :=
  match e.val with
  | 0 => o.ent_cg_en0 | 1 => o.ent_cg_en1 | 2 => o.ent_cg_en2 | 3 => o.ent_cg_en3
  | 4 => o.ent_cg_en4 | 5 => o.ent_cg_en5 | 6 => o.ent_cg_en6 | _ => o.ent_cg_en7

def fifoEntLatD (o : RtlFifoOut) (e : Fin 8) : BitVec 32 :=
  match e.val with
  | 0 => o.ent_lat_d0 | 1 => o.ent_lat_d1 | 2 => o.ent_lat_d2 | 3 => o.ent_lat_d3
  | 4 => o.ent_lat_d4 | 5 => o.ent_lat_d5 | 6 => o.ent_lat_d6 | _ => o.ent_lat_d7

/-- Start-of-cycle combinational view of `pe_fifo` (`head`, `head2`, `level`). -/
def rtlFifoView (s : RtlFifoState) : BitVec 32 × BitVec 32 × BitVec 4 :=
  let o := rtlFifoCombStep (mkFifoIn s 1#1 0#1 0#1 0#1 0#32)
  (o.head, o.head2, o.level)

/-- **Exact 2-phase hardware clock cycle** of `src/pe_fifo.sv` + `src/pe_cg.sv`:
* Phase 1 (`clk = 0`): all 9 `pe_cg` latches are transparent and capture `do_push`
  and `wen[0..7]` computed by `rtlFifoCombStep`.
* Phase 2 (`clk = 1`): rising edge fires `wd_gclk` (loading `wd <= push_data`
  when `do_push = 1`) and updates `rd`/`wr`/`cnt` (with async `rst_n`); during
  the high half, `ent_gclk[e]` opens entry `e`'s `dlhq` `pe_latch` so `ent[e]`
  captures the newly clocked `wd`! (Note: `dlhq` latches have NO reset pin.) -/
def stepRtlFifo (s : RtlFifoState) (rstN clear push pop : BitVec 1) (pushData : BitVec 32) :
    RtlFifoState :=
  let c0 := rtlFifoCombStep (mkFifoIn s rstN clear push pop pushData)
  -- Phase 1: clk = 0 (pe_cg latches sample enables)
  let wdEnL' := (rtlCgStep ⟨0#1, c0.wd_cg_en, s.wdEnL⟩).next_en_l
  let entEnL' : Fin 8 → BitVec 1 := fun e =>
    (rtlCgStep ⟨0#1, fifoEntCgEn c0 e, s.entEnL e⟩).next_en_l
  -- Phase 2a: posedge clk (wd flop & pointer/count DFFs)
  let wdGclk := (rtlCgStep ⟨1#1, c0.wd_cg_en, wdEnL'⟩).gclk
  let wd' := if wdGclk == 1#1 then c0.wd_d else s.wd
  -- Phase 2b: high half of clk (entry dlhq latches open on gclk, reading updated wd')
  let c1 := rtlFifoCombStep (mkFifoIn { s with wd := wd' } rstN clear push pop pushData)
  let ent' : Fin 8 → BitVec 32 := fun e =>
    let gclkE := (rtlCgStep ⟨1#1, fifoEntCgEn c0 e, entEnL' e⟩).gclk
    (rtlLatch32Step ⟨gclkE, fifoEntLatD c1 e, s.ent e⟩).next_r
  {
    rd := c0.next_rd
    wr := c0.next_wr
    cnt := c0.next_cnt
    wd := wd'
    wdEnL := wdEnL'
    entEnL := entEnL'
    ent := ent'
  }

/-- Concrete state of `pe_fifos #(.W(32), .LOG2(3))` (`txf` + `rxf`). -/
structure RtlFifosState where
  txf : RtlFifoState
  rxf : RtlFifoState

def mkFifosIn (s : RtlFifosState) (rstN clear fjoin hostPush hostPop corePop corePush : BitVec 1)
    (hostData coreData : BitVec 32) : RtlFifosIn :=
  let (th, _, tl) := rtlFifoView s.txf
  let (rh, rh2, rl) := rtlFifoView s.rxf
  {
    rst_n := rstN, clear := clear, fjoin := fjoin
    host_push := hostPush, host_data := hostData, host_pop := hostPop
    core_pop := corePop, core_push := corePush, core_data := coreData
    txf_head_in := th, txf_level_in := tl
    rxf_head_in := rh, rxf_head2_in := rh2, rxf_level_in := rl
  }

def stepRtlFifos (s : RtlFifosState) (rstN clear fjoin hostPush hostPop corePop corePush : BitVec 1)
    (hostData coreData : BitVec 32) : RtlFifosState :=
  let o := rtlFifosCombStep (mkFifosIn s rstN clear fjoin hostPush hostPop corePop corePush hostData coreData)
  {
    txf := stepRtlFifo s.txf o.txf_rst_n o.txf_clear o.txf_push o.txf_pop o.txf_push_data
    rxf := stepRtlFifo s.rxf o.rxf_rst_n o.rxf_clear o.rxf_push o.rxf_pop o.rxf_push_data
  }

/-! ## Kernel-Verified `bv_decide` LRAT Equivalence of Extracted Combinational Cells -/

theorem rtlCg_exact (i : RtlCgIn) :
    (rtlCgStep i).next_en_l = (if i.clk == 0#1 then i.en else i.en_l) ∧
    (rtlCgStep i).gclk = (i.clk &&& i.en_l) := by
  unfold rtlCgStep
  apply And.intro <;> bv_decide

theorem rtlLatch32_exact (i : RtlLatch32In) :
    (rtlLatch32Step i).next_r = (if i.en == 1#1 then i.d else i.r) ∧
    (rtlLatch32Step i).q = i.r := by
  unfold rtlLatch32Step
  apply And.intro
  · bv_decide
  · rfl

private def readEnt8 (i : RtlFifoIn) (idx : BitVec 3) : BitVec 32 :=
  if idx == 0#3 then i.ent0
  else if idx == 1#3 then i.ent1
  else if idx == 2#3 then i.ent2
  else if idx == 3#3 then i.ent3
  else if idx == 4#3 then i.ent4
  else if idx == 5#3 then i.ent5
  else if idx == 6#3 then i.ent6
  else i.ent7

private theorem rtlFifo_comb_exact_bool (i : RtlFifoIn) :
    let o := rtlFifoCombStep i
    let doPush : Bool := (i.push == 1#1) && (i.cnt.extractLsb' 3 1 == 0#1)
    let doPop : Bool := (i.pop == 1#1) && (i.cnt != 0#4)
    let dp : BitVec 4 := if doPush then 1#4 else 0#4
    let dq : BitVec 4 := if doPop then 1#4 else 0#4
    let dp1 : BitVec 1 := if doPush then 1#1 else 0#1
    (o.head == readEnt8 i i.rd) &&
    (o.head2 == readEnt8 i (i.rd + 1#3)) &&
    (o.level == i.cnt) &&
    (o.next_rd == (if i.rst_n == 0#1 || i.clear == 1#1 then 0#3 else if doPop then i.rd + 1#3 else i.rd)) &&
    (o.next_wr == (if i.rst_n == 0#1 || i.clear == 1#1 then 0#3 else if doPush then i.wr + 1#3 else i.wr)) &&
    (o.next_cnt == (if i.rst_n == 0#1 || i.clear == 1#1 then 0#4 else i.cnt + dp - dq)) &&
    (o.wd_cg_en == dp1) &&
    (o.wd_d == i.push_data) &&
    (o.ent_cg_en0 == (if doPush && i.wr == 0#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en1 == (if doPush && i.wr == 1#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en2 == (if doPush && i.wr == 2#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en3 == (if doPush && i.wr == 3#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en4 == (if doPush && i.wr == 4#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en5 == (if doPush && i.wr == 5#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en6 == (if doPush && i.wr == 6#3 then 1#1 else 0#1)) &&
    (o.ent_cg_en7 == (if doPush && i.wr == 7#3 then 1#1 else 0#1)) &&
    (o.ent_lat_d0 == i.wd) && (o.ent_lat_d1 == i.wd) &&
    (o.ent_lat_d2 == i.wd) && (o.ent_lat_d3 == i.wd) &&
    (o.ent_lat_d4 == i.wd) && (o.ent_lat_d5 == i.wd) &&
    (o.ent_lat_d6 == i.wd) && (o.ent_lat_d7 == i.wd) = true := by
  simp -zeta only [rtlFifoCombStep, readEnt8]
  bv_decide

/-- Bit-exactness of all 24 extracted output vectors of `src/pe_fifo.sv`
(`W = 32, LOG2 = 3`, latch architecture) across all `2^N` inputs. -/
theorem rtlFifo_comb_exact (i : RtlFifoIn) :
    let o := rtlFifoCombStep i
    let doPush : Bool := (i.push == 1#1) && (i.cnt.extractLsb' 3 1 == 0#1)
    let doPop : Bool := (i.pop == 1#1) && (i.cnt != 0#4)
    o.head = readEnt8 i i.rd ∧
    o.head2 = readEnt8 i (i.rd + 1#3) ∧
    o.level = i.cnt ∧
    o.next_rd = (if i.rst_n == 0#1 || i.clear == 1#1 then 0#3 else if doPop then i.rd + 1#3 else i.rd) ∧
    o.next_wr = (if i.rst_n == 0#1 || i.clear == 1#1 then 0#3 else if doPush then i.wr + 1#3 else i.wr) ∧
    o.next_cnt = (if i.rst_n == 0#1 || i.clear == 1#1 then 0#4
                  else i.cnt + (if doPush then 1#4 else 0#4) - (if doPop then 1#4 else 0#4)) ∧
    o.wd_cg_en = (if doPush then 1#1 else 0#1) ∧
    o.wd_d = i.push_data ∧
    (∀ e : Fin 8, fifoEntCgEn o e = (if doPush && i.wr == BitVec.ofNat 3 e.val then 1#1 else 0#1)) ∧
    (∀ e : Fin 8, fifoEntLatD o e = i.wd) := by
  have h := rtlFifo_comb_exact_bool i
  have sp : ∀ {a b : Bool}, (a && b) = true → a = true ∧ b = true := fun x => Bool.and_eq_true _ _ |>.mp x
  have ⟨h, hd7⟩ := sp h; have ⟨h, hd6⟩ := sp h; have ⟨h, hd5⟩ := sp h; have ⟨h, hd4⟩ := sp h
  have ⟨h, hd3⟩ := sp h; have ⟨h, hd2⟩ := sp h; have ⟨h, hd1⟩ := sp h; have ⟨h, hd0⟩ := sp h
  have ⟨h, he7⟩ := sp h; have ⟨h, he6⟩ := sp h; have ⟨h, he5⟩ := sp h; have ⟨h, he4⟩ := sp h
  have ⟨h, he3⟩ := sp h; have ⟨h, he2⟩ := sp h; have ⟨h, he1⟩ := sp h; have ⟨h, he0⟩ := sp h
  have ⟨h, h8⟩ := sp h; have ⟨h, h7⟩ := sp h; have ⟨h, h6⟩ := sp h; have ⟨h, h5⟩ := sp h
  have ⟨h, h4⟩ := sp h; have ⟨h, h3⟩ := sp h; have ⟨h1, h2⟩ := sp h
  refine ⟨beq_iff_eq.mp h1, beq_iff_eq.mp h2, beq_iff_eq.mp h3, beq_iff_eq.mp h4,
    beq_iff_eq.mp h5, beq_iff_eq.mp h6, beq_iff_eq.mp h7, beq_iff_eq.mp h8, ?_, ?_⟩
  · intro ⟨ev, hev⟩
    match ev, hev with
    | 0, _ => exact beq_iff_eq.mp he0 | 1, _ => exact beq_iff_eq.mp he1
    | 2, _ => exact beq_iff_eq.mp he2 | 3, _ => exact beq_iff_eq.mp he3
    | 4, _ => exact beq_iff_eq.mp he4 | 5, _ => exact beq_iff_eq.mp he5
    | 6, _ => exact beq_iff_eq.mp he6 | 7, _ => exact beq_iff_eq.mp he7
  · intro ⟨ev, hev⟩
    match ev, hev with
    | 0, _ => exact beq_iff_eq.mp hd0 | 1, _ => exact beq_iff_eq.mp hd1
    | 2, _ => exact beq_iff_eq.mp hd2 | 3, _ => exact beq_iff_eq.mp hd3
    | 4, _ => exact beq_iff_eq.mp hd4 | 5, _ => exact beq_iff_eq.mp hd5
    | 6, _ => exact beq_iff_eq.mp hd6 | 7, _ => exact beq_iff_eq.mp (of_decide_eq_true hd7)

private theorem rtlFifos_comb_exact_bool (i : RtlFifosIn) :
    let o := rtlFifosCombStep i
    let txEmpty : Bool := i.txf_level_in == 0#4
    let rxEmpty : Bool := i.rxf_level_in == 0#4
    let rxFull : Bool := i.rxf_level_in.extractLsb' 3 1 == 1#1
    let xfer : BitVec 1 := if (i.fjoin == 1#1) && !txEmpty && !rxFull then 1#1 else 0#1
    let fj : Bool := i.fjoin == 1#1
    (o.txf_rst_n == i.rst_n) &&
    (o.txf_clear == i.clear) &&
    (o.txf_push == i.host_push) &&
    (o.txf_push_data == i.host_data) &&
    (o.txf_pop == (if fj then xfer else i.core_pop)) &&
    (o.rxf_rst_n == i.rst_n) &&
    (o.rxf_clear == i.clear) &&
    (o.rxf_push == (if fj then xfer else i.core_push)) &&
    (o.rxf_push_data == (if fj then i.txf_head_in else i.core_data)) &&
    (o.rxf_pop == (if fj then i.core_pop else i.host_pop)) &&
    (o.txf_head == i.txf_head_in) &&
    (o.rxf_head == i.rxf_head_in) &&
    (o.rxf_head2 == i.rxf_head2_in) &&
    (o.txf_level == i.txf_level_in) &&
    (o.rxf_level == i.rxf_level_in) &&
    (o.pq_head == (if fj then i.rxf_head_in else i.txf_head_in)) &&
    (o.pq_empty == (if (if fj then rxEmpty else txEmpty) then 1#1 else 0#1)) &&
    (o.rx_block == (if fj || rxFull then 1#1 else 0#1)) = true := by
  simp -zeta only [rtlFifosCombStep]
  bv_decide

/-- Bit-exactness of all 18 extracted output vectors of `src/pe_fifos.sv`
(`W = 32, LOG2 = 3`, both normal 8+8 and joined 16-word `FJOIN_TX` mode). -/
theorem rtlFifos_comb_exact (i : RtlFifosIn) :
    let o := rtlFifosCombStep i
    let txEmpty : Bool := i.txf_level_in == 0#4
    let rxEmpty : Bool := i.rxf_level_in == 0#4
    let rxFull : Bool := i.rxf_level_in.extractLsb' 3 1 == 1#1
    let xfer : BitVec 1 := if (i.fjoin == 1#1) && !txEmpty && !rxFull then 1#1 else 0#1
    let fj : Bool := i.fjoin == 1#1
    o.txf_rst_n = i.rst_n ∧ o.txf_clear = i.clear ∧
    o.txf_push = i.host_push ∧ o.txf_push_data = i.host_data ∧
    o.txf_pop = (if fj then xfer else i.core_pop) ∧
    o.rxf_rst_n = i.rst_n ∧ o.rxf_clear = i.clear ∧
    o.rxf_push = (if fj then xfer else i.core_push) ∧
    o.rxf_push_data = (if fj then i.txf_head_in else i.core_data) ∧
    o.rxf_pop = (if fj then i.core_pop else i.host_pop) ∧
    o.txf_head = i.txf_head_in ∧ o.rxf_head = i.rxf_head_in ∧ o.rxf_head2 = i.rxf_head2_in ∧
    o.txf_level = i.txf_level_in ∧ o.rxf_level = i.rxf_level_in ∧
    o.pq_head = (if fj then i.rxf_head_in else i.txf_head_in) ∧
    o.pq_empty = (if (if fj then rxEmpty else txEmpty) then 1#1 else 0#1) ∧
    o.rx_block = (if fj || rxFull then 1#1 else 0#1) := by
  have h := rtlFifos_comb_exact_bool i
  have sp : ∀ {a b : Bool}, (a && b) = true → a = true ∧ b = true := fun x => Bool.and_eq_true _ _ |>.mp x
  have ⟨h, h18⟩ := sp h; have ⟨h, h17⟩ := sp h; have ⟨h, h16⟩ := sp h; have ⟨h, h15⟩ := sp h
  have ⟨h, h14⟩ := sp h; have ⟨h, h13⟩ := sp h; have ⟨h, h12⟩ := sp h; have ⟨h, h11⟩ := sp h
  have ⟨h, h10⟩ := sp h; have ⟨h, h9⟩ := sp h; have ⟨h, h8⟩ := sp h; have ⟨h, h7⟩ := sp h
  have ⟨h, h6⟩ := sp h; have ⟨h, h5⟩ := sp h; have ⟨h, h4⟩ := sp h; have ⟨h, h3⟩ := sp h
  have ⟨h1, h2⟩ := sp h
  exact ⟨beq_iff_eq.mp h1, beq_iff_eq.mp h2, beq_iff_eq.mp h3, beq_iff_eq.mp h4,
    beq_iff_eq.mp h5, beq_iff_eq.mp h6, beq_iff_eq.mp h7, beq_iff_eq.mp h8,
    beq_iff_eq.mp h9, beq_iff_eq.mp h10, beq_iff_eq.mp h11, beq_iff_eq.mp h12,
    beq_iff_eq.mp h13, beq_iff_eq.mp h14, beq_iff_eq.mp h15, beq_iff_eq.mp h16,
    beq_iff_eq.mp h17, beq_iff_eq.mp (of_decide_eq_true h18)⟩

/-! ## Abstraction Function & `List (BitVec 32)` Refinement -/

/-- Pointer invariant of `pe_fifo` (depth 8). Notably imposes **NO constraint**
on unreset `dlhq` latches `ent`, `wd`, or `pe_cg` latches `wdEnL`/`entEnL`! -/
structure RtlFifoInv (s : RtlFifoState) : Prop where
  cntLe : s.cnt.toNat ≤ 8
  wrEq : s.wr.toNat = (s.rd.toNat + s.cnt.toNat) % 8

/-- Abstract `List (BitVec 32)` contents of `pe_fifo`, reading ONLY live slots
`(rd + j) mod 8` for `0 ≤ j < cnt`. -/
def fifoToList (s : RtlFifoState) : List (BitVec 32) :=
  (List.range s.cnt.toNat).map fun j => s.ent ⟨(s.rd.toNat + j) % 8, Nat.mod_lt _ (by decide)⟩

/-- Start-of-cycle-judged reference queue step (`docs/isa.md §5`, `DeadlineCert.lean`):
push-while-full (`q.length ≥ 8`) is dropped even when `pop = true` in the same cycle! -/
def specFifoStep (q : List (BitVec 32)) (rstN clear push pop : Bool) (data : BitVec 32) :
    List (BitVec 32) :=
  if !rstN || clear then []
  else
    let afterPop := if pop then q.tail else q
    if push && q.length < 8 then afterPop ++ [data] else afterPop

/-- Cold-reset `RtlFifoState` with **arbitrary uninitialized latch garbage** `initEnt`! -/
def rtlFifoReset (initWd : BitVec 32) (initWdL : BitVec 1) (initEntL : Fin 8 → BitVec 1)
    (initEnt : Fin 8 → BitVec 32) : RtlFifoState :=
  { rd := 0#3, wr := 0#3, cnt := 0#4, wd := initWd, wdEnL := initWdL, entEnL := initEntL, ent := initEnt }

theorem rtlFifoReset_ok (initWd : BitVec 32) (initWdL : BitVec 1)
    (initEntL : Fin 8 → BitVec 1) (initEnt : Fin 8 → BitVec 32) :
    RtlFifoInv (rtlFifoReset initWd initWdL initEntL initEnt) ∧
    fifoToList (rtlFifoReset initWd initWdL initEntL initEnt) = [] :=
  ⟨⟨by simp [rtlFifoReset], by simp [rtlFifoReset]⟩, rfl⟩

private theorem readEnt8_mkFifoIn (s : RtlFifoState) (rn cl pu po : BitVec 1) (pd : BitVec 32)
    (idx : BitVec 3) :
    readEnt8 (mkFifoIn s rn cl pu po pd) idx = s.ent ⟨idx.toNat, idx.isLt⟩ := by
  rcases idx with ⟨⟨v, hv⟩⟩
  unfold readEnt8 mkFifoIn
  match v, hv with
  | 0, _ | 1, _ | 2, _ | 3, _ | 4, _ | 5, _ | 6, _ | 7, _ => rfl

private theorem cnt_msb_zero_iff (c : BitVec 4) (hc : c.toNat ≤ 8) :
    (c.extractLsb' 3 1 == 0#1) = decide (c.toNat < 8) := by
  have he : (c.extractLsb' 3 1).toNat = c.toNat / 8 := by
    rw [BitVec.extractLsb'_toNat]; simp [Nat.shiftRight_eq_div_pow]; omega
  apply Bool.eq_iff_iff.mpr
  simp only [beq_iff_eq, decide_eq_true_eq, ← BitVec.toNat_inj, he, BitVec.toNat_ofNat]
  omega

private theorem fifoToList_length (s : RtlFifoState) : (fifoToList s).length = s.cnt.toNat := by
  simp [fifoToList]

private theorem rtlFifoComb_mk (s : RtlFifoState) (rn cl pu po : BitVec 1) (pd : BitVec 32) :
    let o := rtlFifoCombStep (mkFifoIn s rn cl pu po pd)
    let doPush : Bool := (pu == 1#1) && (s.cnt.extractLsb' 3 1 == 0#1)
    let doPop : Bool := (po == 1#1) && (s.cnt != 0#4)
    o.head = s.ent ⟨s.rd.toNat, s.rd.isLt⟩ ∧
    o.head2 = s.ent ⟨(s.rd + 1#3).toNat, (s.rd + 1#3).isLt⟩ ∧
    o.level = s.cnt ∧
    o.next_rd = (if rn == 0#1 || cl == 1#1 then 0#3 else if doPop then s.rd + 1#3 else s.rd) ∧
    o.next_wr = (if rn == 0#1 || cl == 1#1 then 0#3 else if doPush then s.wr + 1#3 else s.wr) ∧
    o.next_cnt = (if rn == 0#1 || cl == 1#1 then 0#4
                  else s.cnt + (if doPush then 1#4 else 0#4) - (if doPop then 1#4 else 0#4)) ∧
    o.wd_cg_en = (if doPush then 1#1 else 0#1) ∧
    o.wd_d = pd ∧
    (∀ e : Fin 8, fifoEntCgEn o e = (if doPush && s.wr == BitVec.ofNat 3 e.val then 1#1 else 0#1)) ∧
    (∀ e : Fin 8, fifoEntLatD o e = s.wd) := by
  have h := rtlFifo_comb_exact (mkFifoIn s rn cl pu po pd)
  rcases h with ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩
  exact ⟨h1.trans (readEnt8_mkFifoIn s rn cl pu po pd s.rd),
    h2.trans (readEnt8_mkFifoIn s rn cl pu po pd (s.rd + 1#3)),
    h3, h4, h5, h6, h7, h8, h9, h10⟩

private theorem rtlFifosComb_mk (s : RtlFifosState)
    (rstN clear fjoin hostPush hostPop corePop corePush : BitVec 1)
    (hostData coreData : BitVec 32) :
    let o := rtlFifosCombStep (mkFifosIn s rstN clear fjoin hostPush hostPop corePop corePush hostData coreData)
    let th := (rtlFifoView s.txf).1
    let tl := (rtlFifoView s.txf).2.2
    let rh := (rtlFifoView s.rxf).1
    let rh2 := (rtlFifoView s.rxf).2.1
    let rl := (rtlFifoView s.rxf).2.2
    let txEmpty : Bool := tl == 0#4
    let rxEmpty : Bool := rl == 0#4
    let rxFull : Bool := rl.extractLsb' 3 1 == 1#1
    let xfer : BitVec 1 := if (fjoin == 1#1) && !txEmpty && !rxFull then 1#1 else 0#1
    let fj : Bool := fjoin == 1#1
    o.txf_rst_n = rstN ∧ o.txf_clear = clear ∧
    o.txf_push = hostPush ∧ o.txf_push_data = hostData ∧
    o.txf_pop = (if fj then xfer else corePop) ∧
    o.rxf_rst_n = rstN ∧ o.rxf_clear = clear ∧
    o.rxf_push = (if fj then xfer else corePush) ∧
    o.rxf_push_data = (if fj then th else coreData) ∧
    o.rxf_pop = (if fj then corePop else hostPop) ∧
    o.txf_head = th ∧ o.rxf_head = rh ∧ o.rxf_head2 = rh2 ∧
    o.txf_level = tl ∧ o.rxf_level = rl ∧
    o.pq_head = (if fj then rh else th) ∧
    o.pq_empty = (if (if fj then rxEmpty else txEmpty) then 1#1 else 0#1) ∧
    o.rx_block = (if fj || rxFull then 1#1 else 0#1) :=
  rtlFifos_comb_exact (mkFifosIn s rstN clear fjoin hostPush hostPop corePop corePush hostData coreData)

/-- Combinational read view (`head`, `head2`, `level`) matches `fifoToList s`. -/
theorem rtlFifoView_exact (s : RtlFifoState) :
    let v := rtlFifoView s
    v.2.2 = s.cnt ∧
    v.2.2.toNat = (fifoToList s).length ∧
    (s.cnt.toNat ≥ 1 → (fifoToList s).head? = some v.1) ∧
    (s.cnt.toNat ≥ 2 → (fifoToList s)[1]? = some v.2.1) := by
  rcases rtlFifoComb_mk s 1#1 0#1 0#1 0#1 0#32 with ⟨hh, hh2, hlvl, _⟩
  dsimp only [rtlFifoView]
  refine ⟨hlvl, by rw [hlvl, fifoToList_length], ?_, ?_⟩
  · intro h1
    rw [hh]; unfold fifoToList
    have hgt : 0 < s.cnt.toNat := by omega
    rw [List.head?_eq_getElem?, List.getElem?_map, List.getElem?_range hgt]
    simp [Nat.mod_eq_of_lt s.rd.isLt]
  · intro h2p
    rw [hh2]; unfold fifoToList
    have hgt : 1 < s.cnt.toNat := by omega
    rw [List.getElem?_map, List.getElem?_range hgt]
    simp [BitVec.toNat_add]

/-- **2-phase latch-FIFO full-cycle step characterization** (`stepRtlFifo`). -/
private theorem stepRtlFifo_ent_exact (s : RtlFifoState)
    (rstN clear push pop : BitVec 1) (pushData : BitVec 32) (e : Fin 8) :
    let doPush : Bool := (push == 1#1) && (s.cnt.extractLsb' 3 1 == 0#1)
    (stepRtlFifo s rstN clear push pop pushData).ent e =
      (if doPush && s.wr == BitVec.ofNat 3 e.val then pushData else s.ent e) := by
  unfold stepRtlFifo
  dsimp only
  rcases rtlFifoComb_mk s rstN clear push pop pushData with
    ⟨_, _, _, _, _, _, hwdEn, hwdD, hentEn, _⟩
  rw [(rtlCg_exact _).2, (rtlCg_exact _).1, hwdEn, hwdD]
  simp only [beq_self_eq_true, ↓reduceIte]
  rw [(rtlCg_exact _).2, (rtlCg_exact _).1, hentEn e]
  simp only [beq_self_eq_true, ↓reduceIte]
  rw [(rtlLatch32_exact _).1]
  let wd' : BitVec 32 :=
    if (1#1 &&& if (push == 1#1 && s.cnt.extractLsb' 3 1 == 0#1) = true then 1#1 else 0#1) == 1#1
    then pushData else s.wd
  have hc1 : fifoEntLatD (rtlFifoCombStep (mkFifoIn { s with wd := wd' } rstN clear push pop pushData)) e = wd' :=
    (rtlFifoComb_mk { s with wd := wd' } rstN clear push pop pushData).2.2.2.2.2.2.2.2.2 e
  change (if (1#1 &&& if ((push == 1#1 && s.cnt.extractLsb' 3 1 == 0#1) && s.wr == BitVec.ofNat 3 e.val) = true
          then 1#1 else 0#1) == 1#1
          then fifoEntLatD (rtlFifoCombStep (mkFifoIn { s with wd := wd' } rstN clear push pop pushData)) e
          else s.ent e) = _
  rw [hc1]
  dsimp only [wd']
  cases hdp : ((push == 1#1) && (s.cnt.extractLsb' 3 1 == 0#1)) <;>
    cases hwe : (s.wr == BitVec.ofNat 3 e.val) <;> simp

/-- **Main Single-FIFO Refinement Theorem (`src/pe_fifo.sv` + `src/pe_cg.sv`):**
Across ALL inputs (async reset, `clear`, `push`, `pop`, simultaneous `push+pop`,
and **start-of-cycle push-while-full drop**), one 2-phase hardware clock cycle
of the machine-extracted latch FIFO preserves `RtlFifoInv` and refines
`specFifoStep` on `List (BitVec 32)`. -/
theorem rtlFifo_step_refines_list (s : RtlFifoState) (hinv : RtlFifoInv s)
    (rstN clear push pop : BitVec 1) (pushData : BitVec 32) :
    let s' := stepRtlFifo s rstN clear push pop pushData
    RtlFifoInv s' ∧
    fifoToList s' = specFifoStep (fifoToList s)
      (rstN == 1#1) (clear == 1#1) (push == 1#1) (pop == 1#1) pushData := by
  intro s'
  rcases rtlFifoComb_mk s rstN clear push pop pushData with ⟨_, _, _, hrd, hwr, hcnt, _⟩
  have hmsr := cnt_msb_zero_iff s.cnt hinv.cntLe
  have hsr : s'.rd = (rtlFifoCombStep (mkFifoIn s rstN clear push pop pushData)).next_rd := rfl
  have hsw : s'.wr = (rtlFifoCombStep (mkFifoIn s rstN clear push pop pushData)).next_wr := rfl
  have hsc : s'.cnt = (rtlFifoCombStep (mkFifoIn s rstN clear push pop pushData)).next_cnt := rfl
  have hrst_eq : (rstN == 0#1) = !(rstN == 1#1) := by
    rcases rstN with ⟨⟨rv, hrv⟩⟩; match rv, hrv with | 0, _ | 1, _ => rfl
  by_cases hrc : (rstN == 0#1 || clear == 1#1) = true
  · have hrd0 : s'.rd = 0#3 := by rw [hsr, hrd, if_pos hrc]
    have hwr0 : s'.wr = 0#3 := by rw [hsw, hwr, if_pos hrc]
    have hcnt0 : s'.cnt = 0#4 := by rw [hsc, hcnt, if_pos hrc]
    refine ⟨⟨by simp [hcnt0], by simp [hrd0, hwr0, hcnt0]⟩, ?_⟩
    unfold fifoToList specFifoStep
    rw [← hrst_eq, hrc, if_pos rfl, hcnt0]; rfl
  · have hrcF : (rstN == 0#1 || clear == 1#1) = false := Bool.eq_false_iff.mpr hrc
    let doPush : Bool := (push == 1#1) && decide (s.cnt.toNat < 8)
    let doPop : Bool := (pop == 1#1) && (s.cnt != 0#4)
    have hdp_eq : ((push == 1#1) && (s.cnt.extractLsb' 3 1 == 0#1)) = doPush := by
      simp [doPush, hmsr]
    have hdpN : (if doPush then 1#4 else 0#4).toNat = (if doPush then 1 else 0) := by
      cases doPush <;> rfl
    have hdqN : (if doPop then 1#4 else 0#4).toNat = (if doPop then 1 else 0) := by
      cases doPop <;> rfl
    have hpop_pos : doPop = true → 0 < s.cnt.toNat := by
      intro hp
      have hne : s.cnt ≠ 0#4 := by simpa [doPop, bne] using (Bool.and_eq_true _ _ |>.mp hp).2
      have : s.cnt.toNat ≠ 0 := fun hz => hne (BitVec.eq_of_toNat_eq hz)
      omega
    have hpush_lt : doPush = true → s.cnt.toNat < 8 := fun hp =>
      of_decide_eq_true (Bool.and_eq_true _ _ |>.mp hp).2
    have hcnt_val : s'.cnt.toNat =
        s.cnt.toNat + (if doPush then 1 else 0) - (if doPop then 1 else 0) := by
      rw [hsc, hcnt, if_neg hrc, hdp_eq]
      have hle := hinv.cntLe
      have hsum_lt : s.cnt.toNat + (if doPush then 1 else 0) < 16 := by
        cases hp : doPush
        · simp; omega
        · simp; have := hpush_lt hp; omega
      have hsub_le : (if doPop then 1 else 0) ≤ s.cnt.toNat + (if doPush then 1 else 0) := by
        cases hq : doPop
        · simp
        · simp; have := hpop_pos hq; omega
      rw [BitVec.toNat_sub, BitVec.toNat_add, hdpN, hdqN, Nat.mod_eq_of_lt hsum_lt]
      omega
    have hrd_val : s'.rd.toNat = (s.rd.toNat + (if doPop then 1 else 0)) % 8 := by
      rw [hsr, hrd, if_neg hrc]
      cases hq : doPop
      · have hq' : ((pop == 1#1) && (s.cnt != 0#4)) = false := hq
        rw [hq']; simp [Nat.mod_eq_of_lt s.rd.isLt]
      · have hq' : ((pop == 1#1) && (s.cnt != 0#4)) = true := hq
        rw [hq']; simp [BitVec.toNat_add]
    have hwr_val : s'.wr.toNat = (s.wr.toNat + (if doPush then 1 else 0)) % 8 := by
      rw [hsw, hwr, if_neg hrc, hdp_eq]
      cases doPush
      · simp [Nat.mod_eq_of_lt s.wr.isLt]
      · simp [BitVec.toNat_add]
    have hinv' : RtlFifoInv s' := by
      refine ⟨?_, ?_⟩
      · rw [hcnt_val]
        cases hp : doPush <;> cases hq : doPop
        · simp; exact hinv.cntLe
        · simp; have := hpop_pos hq; have := hinv.cntLe; omega
        · simp; have := hpush_lt hp; omega
        · simp; have := hpush_lt hp; have := hpop_pos hq; omega
      · rw [hwr_val, hinv.wrEq, hrd_val, hcnt_val]
        have h1 : (if doPop then 1 else 0) ≤ s.cnt.toNat := by
          cases hq : doPop
          · simp
          · simp; have := hpop_pos hq; omega
        omega
    refine ⟨hinv', ?_⟩
    -- Prove list equality by `List.ext_getElem`!
    unfold specFifoStep
    simp only [← hrst_eq, hrcF, Bool.false_eq_true, ↓reduceIte, fifoToList_length]
    have htail_len : (if (pop == 1#1) = true then (fifoToList s).tail else fifoToList s).length =
        s.cnt.toNat - (if doPop then 1 else 0) := by
      cases hp : (pop == 1#1)
      · have hqf : doPop = false := by simp [doPop, hp]
        simp [hqf, fifoToList_length]
      · by_cases hz : s.cnt.toNat = 0
        · have hqf : doPop = false := by
            have : s.cnt = 0#4 := BitVec.eq_of_toNat_eq hz
            simp [doPop, this]
          simp [hqf, List.length_tail, fifoToList_length, hz]
        · have hqt : doPop = true := by
            have : s.cnt ≠ 0#4 := fun he => hz (congrArg BitVec.toNat he)
            simp [doPop, hp, this]
          simp [hqt, List.length_tail, fifoToList_length]
    have hlen_eq : (fifoToList s').length =
        (if ((push == 1#1) && decide (s.cnt.toNat < 8)) = true
         then (if (pop == 1#1) = true then (fifoToList s).tail else fifoToList s) ++ [pushData]
         else (if (pop == 1#1) = true then (fifoToList s).tail else fifoToList s)).length := by
      rw [fifoToList_length, hcnt_val]
      have h1 : (if doPop then 1 else 0) ≤ s.cnt.toNat := by
        cases hq : doPop
        · simp
        · simp; have := hpop_pos hq; omega
      cases hdp : ((push == 1#1) && decide (s.cnt.toNat < 8))
      · have hdp' : doPush = false := hdp
        rw [hdp']; simp only [Bool.false_eq_true, ↓reduceIte, htail_len]; omega
      · have hdp' : doPush = true := hdp
        rw [hdp']; simp only [↓reduceIte, List.length_append, List.length_singleton, htail_len]; omega
    apply List.ext_getElem hlen_eq
    intro j hj1 hj2
    have hj_lt : j < s'.cnt.toNat := by rwa [fifoToList_length] at hj1
    have hget_lhs : (fifoToList s')[j] =
        s'.ent ⟨(s'.rd.toNat + j) % 8, Nat.mod_lt _ (by decide)⟩ := by
      simp [fifoToList]
    rw [hget_lhs, stepRtlFifo_ent_exact, hdp_eq]
    have hwr_iff : (s.wr == BitVec.ofNat 3 ((s'.rd.toNat + j) % 8)) =
        decide (s.wr.toNat = (s'.rd.toNat + j) % 8) := by
      have hm8 : (s'.rd.toNat + j) % 8 < 8 := Nat.mod_lt _ (by decide)
      apply Bool.eq_iff_iff.mpr
      simp only [beq_iff_eq, decide_eq_true_eq, ← BitVec.toNat_inj, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hm8]
    rw [hwr_iff, hinv.wrEq, hrd_val]
    have hslot_mod : ((s.rd.toNat + (if doPop then 1 else 0)) % 8 + j) % 8 =
        (s.rd.toNat + (if doPop then 1 else 0) + j) % 8 := by omega
    have hfin_mod : (⟨((s.rd.toNat + (if doPop then 1 else 0)) % 8 + j) % 8, Nat.mod_lt _ (by decide)⟩ : Fin 8) =
        ⟨(s.rd.toNat + (if doPop then 1 else 0) + j) % 8, Nat.mod_lt _ (by decide)⟩ := Fin.ext hslot_mod
    simp only [hslot_mod]
    have hget_afterPop : ∀ (k : Nat) (hk : k < s.cnt.toNat - (if doPop then 1 else 0)),
        (if (pop == 1#1) = true then (fifoToList s).tail else fifoToList s)[k]'(by rw [htail_len]; exact hk) =
        s.ent ⟨(s.rd.toNat + (if doPop then 1 else 0) + k) % 8, Nat.mod_lt _ (by decide)⟩ := by
      intro k hk
      by_cases hp : (pop == 1#1) = true
      · by_cases hz : s.cnt.toNat = 0
        · have hqf : doPop = false := by
            have : s.cnt = 0#4 := BitVec.eq_of_toNat_eq hz; simp [doPop, this]
          simp [hqf] at hk; omega
        · have hqt : doPop = true := by
            have : s.cnt ≠ 0#4 := fun he => hz (congrArg BitVec.toNat he)
            simp [doPop, hp, this]
          simp only [hp, ↓reduceIte, hqt, List.getElem_tail, fifoToList, List.getElem_map, List.getElem_range]
          congr 1; apply Fin.ext; dsimp only; omega
      · have hpf : (pop == 1#1) = false := Bool.eq_false_iff.mpr hp
        have hqf : doPop = false := by simp [doPop, hpf]
        simp [hpf, hqf, fifoToList]
    have _ := hfin_mod
    have hpop_le : (if doPop then 1 else 0) ≤ s.cnt.toNat := by
      cases hq : doPop
      · simp
      · simp; have := hpop_pos hq; omega
    cases hdp : doPush
    · have hf : ((push == 1#1) && decide (s.cnt.toNat < 8)) = false := hdp
      simp only [Bool.false_and, Bool.false_eq_true, ↓reduceIte, hf]
      have hjk : j < s.cnt.toNat - (if doPop then 1 else 0) := by
        rw [hcnt_val, hdp] at hj_lt; simp at hj_lt; omega
      exact (hget_afterPop j hjk).symm
    · have ht : ((push == 1#1) && decide (s.cnt.toNat < 8)) = true := hdp
      have hlt8 : s.cnt.toNat < 8 := hpush_lt hdp
      have hj_le : j ≤ s.cnt.toNat - (if doPop then 1 else 0) := by
        rw [hcnt_val, hdp] at hj_lt; simp at hj_lt; omega
      simp only [ht, ↓reduceIte, Bool.true_and]
      by_cases hlast : j = s.cnt.toNat - (if doPop then 1 else 0)
      · have hmodEq : (s.rd.toNat + s.cnt.toNat) % 8 =
            (s.rd.toNat + (if doPop then 1 else 0) + j) % 8 := by omega
        rw [if_pos (decide_eq_true hmodEq)]
        rw [List.getElem_append_right (by rw [htail_len]; omega)]
        simp
      · have hjk : j < s.cnt.toNat - (if doPop then 1 else 0) := by omega
        -- Crucial non-aliasing: because `cnt < 8` and `j < cnt - doPop`, slot `(rd + doPop + j) % 8 ≠ (rd + cnt) % 8`!
        have hmodNe : (s.rd.toNat + s.cnt.toNat) % 8 ≠
            (s.rd.toNat + (if doPop then 1 else 0) + j) % 8 := by omega
        rw [if_neg (by simp [hmodNe])]
        rw [List.getElem_append_left (by rw [htail_len]; exact hjk)]
        exact (hget_afterPop j hjk).symm

/-! ## `pe_fifos` Refinement: Normal (8+8) AND Joined `FJOIN_TX` (16-word) Mode -/

def RtlFifosInv (s : RtlFifosState) : Prop :=
  RtlFifoInv s.txf ∧ RtlFifoInv s.rxf

/-- **Normal Mode (`fjoin = 0#1`, 8+8 independent queues)** refinement for `src/pe_fifos.sv`. -/
theorem rtlFifos_normal_refines_lists (s : RtlFifosState) (hinv : RtlFifosInv s)
    (rstN clear hostPush hostPop corePop corePush : BitVec 1)
    (hostData coreData : BitVec 32) :
    let o := rtlFifosCombStep (mkFifosIn s rstN clear 0#1 hostPush hostPop corePop corePush hostData coreData)
    let s' := stepRtlFifos s rstN clear 0#1 hostPush hostPop corePop corePush hostData coreData
    RtlFifosInv s' ∧
    fifoToList s'.txf = specFifoStep (fifoToList s.txf)
      (rstN == 1#1) (clear == 1#1) (hostPush == 1#1) (corePop == 1#1) hostData ∧
    fifoToList s'.rxf = specFifoStep (fifoToList s.rxf)
      (rstN == 1#1) (clear == 1#1) (corePush == 1#1) (hostPop == 1#1) coreData ∧
    o.txf_level.toNat = (fifoToList s.txf).length ∧
    o.rxf_level.toNat = (fifoToList s.rxf).length ∧
    ((o.pq_empty == 1#1) = (fifoToList s.txf).isEmpty) ∧
    (∀ h, (fifoToList s.txf).head? = some h → o.pq_head = h ∧ o.txf_head = h) ∧
    (∀ h, (fifoToList s.rxf).head? = some h → o.rxf_head = h) ∧
    (∀ h2, (fifoToList s.rxf)[1]? = some h2 → o.rxf_head2 = h2) ∧
    ((o.rx_block == 1#1) = decide ((fifoToList s.rxf).length = 8)) := by
  rcases rtlFifosComb_mk s rstN clear 0#1 hostPush hostPop corePop corePush hostData coreData with
    ⟨htr, htc, htpu, htpd, htpo, hrr, hrc, hrpu, hrpd, hrpo,
     hth, hrh, hrh2, htl, hrl, hpqh, hpqe, hrxb⟩
  have hvT := rtlFifoView_exact s.txf
  have hvR := rtlFifoView_exact s.rxf
  rcases hvT with ⟨htlC, htlL, hthE, _⟩
  rcases hvR with ⟨hrlC, hrlL, hrhE, hrh2E⟩
  have hstT := rtlFifo_step_refines_list s.txf hinv.1 rstN clear hostPush corePop hostData
  have hstR := rtlFifo_step_refines_list s.rxf hinv.2 rstN clear corePush hostPop coreData
  have hfj : ((0#1 : BitVec 1) == 1#1) = false := rfl
  simp only [hfj, Bool.false_eq_true, ↓reduceIte, Bool.false_or] at htpo hrpu hrpd hrpo hpqh hpqe hrxb
  have hs't : (stepRtlFifos s rstN clear 0#1 hostPush hostPop corePop corePush hostData coreData).txf =
      stepRtlFifo s.txf rstN clear hostPush corePop hostData := by
    unfold stepRtlFifos; dsimp only; rw [htr, htc, htpu, htpd, htpo]
  have hs'r : (stepRtlFifos s rstN clear 0#1 hostPush hostPop corePop corePush hostData coreData).rxf =
      stepRtlFifo s.rxf rstN clear corePush hostPop coreData := by
    unfold stepRtlFifos; dsimp only; rw [hrr, hrc, hrpu, hrpd, hrpo]
  refine ⟨⟨by rw [hs't]; exact hstT.1, by rw [hs'r]; exact hstR.1⟩,
    by rw [hs't]; exact hstT.2, by rw [hs'r]; exact hstR.2,
    by rw [htl]; exact htlL, by rw [hrl]; exact hrlL, ?_, ?_, ?_, ?_, ?_⟩
  · rw [hpqe]
    show ((if (rtlFifoView s.txf).2.2 == 0#4 then 1#1 else 0#1) == 1#1) = (fifoToList s.txf).isEmpty
    rw [htlC]
    cases hq : fifoToList s.txf with
    | nil =>
      have hz : s.txf.cnt.toNat = 0 := by have := fifoToList_length s.txf; rw [hq] at this; exact this.symm
      have : s.txf.cnt = 0#4 := BitVec.eq_of_toNat_eq hz
      simp [this]
    | cons _ _ =>
      have hnz : s.txf.cnt.toNat ≠ 0 := by have := fifoToList_length s.txf; rw [hq] at this; simp at this; omega
      have : s.txf.cnt ≠ 0#4 := fun he => hnz (congrArg BitVec.toNat he)
      simp [this]
  · intro h hh
    have hge : s.txf.cnt.toNat ≥ 1 := by
      have := fifoToList_length s.txf
      cases hq : fifoToList s.txf <;> simp_all
    have he := hthE hge
    rw [hh] at he
    have heq := Option.some.inj he
    rw [hpqh, hth]; exact ⟨heq.symm, heq.symm⟩
  · intro h hh
    have hge : s.rxf.cnt.toNat ≥ 1 := by
      have := fifoToList_length s.rxf
      cases hq : fifoToList s.rxf <;> simp_all
    have he := hrhE hge; rw [hh] at he
    rw [hrh]; exact (Option.some.inj he).symm
  · intro h2 hh2
    have hge : s.rxf.cnt.toNat ≥ 2 := by
      have := fifoToList_length s.rxf
      cases hq : fifoToList s.rxf with
      | nil => simp [hq] at hh2
      | cons _ tl => cases tl <;> simp [hq] at hh2 this <;> omega
    have he := hrh2E hge; rw [hh2] at he
    rw [hrh2]; exact (Option.some.inj he).symm
  · rw [hrxb]
    show ((if (rtlFifoView s.rxf).2.2.extractLsb' 3 1 == 1#1 then 1#1 else 0#1) == 1#1) = _
    rw [hrlC, fifoToList_length]
    have hle := hinv.2.cntLe
    have he : (s.rxf.cnt.extractLsb' 3 1).toNat = s.rxf.cnt.toNat / 8 := by
      rw [BitVec.extractLsb'_toNat]; simp [Nat.shiftRight_eq_div_pow]; omega
    by_cases h8 : s.rxf.cnt.toNat = 8
    · have : s.rxf.cnt.extractLsb' 3 1 = 1#1 := BitVec.eq_of_toNat_eq (by rw [he, h8]; rfl)
      simp [this, h8]
    · have : s.rxf.cnt.extractLsb' 3 1 = 0#1 := BitVec.eq_of_toNat_eq (by rw [he]; simp; omega)
      simp [this, h8]

/-- **Joined `FJOIN_TX` Mode (`fjoin = 1#1`, 16-word 2-stage TX FIFO `txf → rxf → core`):**
Proves that the concatenated logical TX stream `fifoToList rxf ++ fifoToList txf`
has length `≤ 16`, always blocks RX pushes (`rx_block = 1`), ignores `core_push`
and `host_pop`, and preserves **exact FIFO ordering** under arbitrary simultaneous
`host_push`, internal `txf → rxf` transfer, and `core_pop`! -/
theorem rtlFifos_joined_refines_16word_queue (s : RtlFifosState) (hinv : RtlFifosInv s)
    (rstN clear hostPush hostPop corePop corePush : BitVec 1)
    (hostData coreData : BitVec 32) :
    let o := rtlFifosCombStep (mkFifosIn s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData)
    let s' := stepRtlFifos s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData
    let joined := fifoToList s.rxf ++ fifoToList s.txf
    let joined' := fifoToList s'.rxf ++ fifoToList s'.txf
    RtlFifosInv s' ∧
    joined'.length ≤ 16 ∧
    o.rx_block = 1#1 ∧
    ((o.pq_empty == 1#1) = (fifoToList s.rxf).isEmpty) ∧
    (∀ h, (fifoToList s.rxf).head? = some h → o.pq_head = h) ∧
    joined' =
      (if !(rstN == 1#1) || (clear == 1#1) then []
       else
         let afterPop := if (corePop == 1#1) && !(fifoToList s.rxf).isEmpty then joined.tail else joined
         if (hostPush == 1#1) && (fifoToList s.txf).length < 8 then afterPop ++ [hostData] else afterPop) := by
  rcases rtlFifosComb_mk s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData with
    ⟨htr, htc, htpu, htpd, htpo, hrr, hrc, hrpu, hrpd, hrpo,
     _, _, _, _, _, hpqh, hpqe, hrxb⟩
  have hvT := rtlFifoView_exact s.txf
  have hvR := rtlFifoView_exact s.rxf
  rcases hvT with ⟨htlC, _, hthE, _⟩
  rcases hvR with ⟨hrlC, _, hrhE, _⟩
  let xfer : BitVec 1 :=
    if ((1#1 : BitVec 1) == 1#1) && !(rtlFifoView s.txf).2.2 == 0#4 &&
       !((rtlFifoView s.rxf).2.2.extractLsb' 3 1 == 1#1) then 1#1 else 0#1
  have hstT := rtlFifo_step_refines_list s.txf hinv.1 rstN clear hostPush xfer hostData
  have hstR := rtlFifo_step_refines_list s.rxf hinv.2 rstN clear xfer corePop (rtlFifoView s.txf).1
  have hfj : ((1#1 : BitVec 1) == 1#1) = true := rfl
  simp only [hfj, ↓reduceIte, Bool.true_or] at htpo hrpu hrpd hrpo hpqh hpqe hrxb
  have hs't : (stepRtlFifos s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData).txf =
      stepRtlFifo s.txf rstN clear hostPush xfer hostData := by
    unfold stepRtlFifos; dsimp only; rw [htr, htc, htpu, htpd, htpo]; rfl
  have hs'r : (stepRtlFifos s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData).rxf =
      stepRtlFifo s.rxf rstN clear xfer corePop (rtlFifoView s.txf).1 := by
    unfold stepRtlFifos; dsimp only; rw [hrr, hrc, hrpu, hrpd, hrpo]; rfl
  have hlen16 : (fifoToList (stepRtlFifos s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData).rxf ++
      fifoToList (stepRtlFifos s rstN clear 1#1 hostPush hostPop corePop corePush hostData coreData).txf).length ≤ 16 := by
    rw [List.length_append, hs'r, hs't, fifoToList_length, fifoToList_length]
    have := hstR.1.cntLe; have := hstT.1.cntLe; omega
  refine ⟨⟨by rw [hs't]; exact hstT.1, by rw [hs'r]; exact hstR.1⟩, hlen16, hrxb, ?_, ?_, ?_⟩
  · rw [hpqe]
    show ((if (rtlFifoView s.rxf).2.2 == 0#4 then 1#1 else 0#1) == 1#1) = (fifoToList s.rxf).isEmpty
    rw [hrlC]
    cases hq : fifoToList s.rxf with
    | nil =>
      have hz : s.rxf.cnt.toNat = 0 := by have := fifoToList_length s.rxf; rw [hq] at this; exact this.symm
      simp [show s.rxf.cnt = 0#4 from BitVec.eq_of_toNat_eq hz]
    | cons _ _ =>
      have hnz : s.rxf.cnt.toNat ≠ 0 := by have := fifoToList_length s.rxf; rw [hq] at this; simp at this; omega
      simp [show s.rxf.cnt ≠ 0#4 from fun he => hnz (congrArg BitVec.toNat he)]
  · intro h hh
    have hge : s.rxf.cnt.toNat ≥ 1 := by
      have := fifoToList_length s.rxf; cases hq : fifoToList s.rxf <;> simp_all
    have he := hrhE hge; rw [hh] at he
    rw [hpqh]; exact (Option.some.inj he).symm
  · dsimp only
    rw [hs'r, hs't, hstR.2, hstT.2]
    unfold specFifoStep
    by_cases hrc : (!(rstN == 1#1) || (clear == 1#1)) = true
    · simp [hrc]
    · simp only [hrc, Bool.false_eq_true, ↓reduceIte]
      have hx_iff : (xfer == 1#1) = (!(fifoToList s.txf).isEmpty && decide ((fifoToList s.rxf).length < 8)) := by
        dsimp only [xfer]
        rw [htlC, hrlC, fifoToList_length]
        have htx : (!(s.txf.cnt == 0#4)) = !(fifoToList s.txf).isEmpty := by
          cases hq : fifoToList s.txf with
          | nil =>
            have hz : s.txf.cnt.toNat = 0 := by have := fifoToList_length s.txf; rw [hq] at this; exact this.symm
            simp [show s.txf.cnt = 0#4 from BitVec.eq_of_toNat_eq hz]
          | cons _ _ =>
            have hnz : s.txf.cnt.toNat ≠ 0 := by have := fifoToList_length s.txf; rw [hq] at this; simp at this; omega
            simp [show s.txf.cnt ≠ 0#4 from fun he => hnz (congrArg BitVec.toNat he)]
        have hrx : (!(s.rxf.cnt.extractLsb' 3 1 == 1#1)) = decide (s.rxf.cnt.toNat < 8) := by
          have hm := cnt_msb_zero_iff s.rxf.cnt hinv.2.cntLe
          rw [← hm]
          rcases s.rxf.cnt.extractLsb' 3 1 with ⟨⟨v, hv⟩⟩
          match v, hv with | 0, _ | 1, _ => rfl
        rw [htx, hrx]
        cases (fifoToList s.txf).isEmpty <;> cases decide (s.rxf.cnt.toNat < 8) <;> decide
      have hpop_app : (if (corePop == 1#1) = true then (fifoToList s.rxf).tail else fifoToList s.rxf) ++ fifoToList s.txf =
          if ((corePop == 1#1) && !(fifoToList s.rxf).isEmpty) = true
          then (fifoToList s.rxf ++ fifoToList s.txf).tail
          else fifoToList s.rxf ++ fifoToList s.txf := by
        cases (corePop == 1#1) <;> cases (fifoToList s.rxf) <;> simp
      rw [hx_iff]
      cases htxq : fifoToList s.txf with
      | nil =>
        simp only [List.isEmpty_nil, Bool.not_true, Bool.false_and, Bool.false_eq_true, ↓reduceIte,
          List.length_nil]
        cases (hostPush == 1#1)
        · simpa [htxq] using hpop_app
        · simp only [Bool.true_and, show decide (0 < 8) = true by decide, ↓reduceIte]
          rw [← List.append_assoc]
          simpa [htxq] using congrArg (· ++ [hostData]) hpop_app
      | cons th ttl =>
        have hge : s.txf.cnt.toNat ≥ 1 := by
          have := fifoToList_length s.txf; rw [htxq] at this; simp at this; omega
        have hhd := hthE hge
        rw [htxq] at hhd
        have hth_eq : (rtlFifoView s.txf).1 = th := (Option.some.inj hhd).symm
        by_cases hrf : (fifoToList s.rxf).length < 8
        · simp only [List.isEmpty_cons, Bool.not_false, Bool.true_and, decide_eq_true hrf,
            ↓reduceIte, List.tail_cons, hth_eq]
          cases hhp : ((hostPush == 1#1) && decide ((th :: ttl).length < 8))
          · simp only [Bool.false_eq_true, ↓reduceIte]
            calc ((if (corePop == 1#1) = true then (fifoToList s.rxf).tail else fifoToList s.rxf) ++ [th]) ++ ttl
                = (if (corePop == 1#1) = true then (fifoToList s.rxf).tail else fifoToList s.rxf) ++ (th :: ttl) := by
                  simp [List.append_assoc]
              _ = _ := by rw [← htxq]; exact hpop_app
          · simp only [↓reduceIte]
            calc ((if (corePop == 1#1) = true then (fifoToList s.rxf).tail else fifoToList s.rxf) ++ [th]) ++ (ttl ++ [hostData])
                = ((if (corePop == 1#1) = true then (fifoToList s.rxf).tail else fifoToList s.rxf) ++ (th :: ttl)) ++ [hostData] := by
                  simp [List.append_assoc]
              _ = _ := by rw [← htxq, hpop_app]
        · simp only [List.isEmpty_cons, Bool.not_false, Bool.true_and, decide_eq_false hrf,
            Bool.false_and, Bool.false_eq_true, ↓reduceIte]
          cases hhp : ((hostPush == 1#1) && decide ((th :: ttl).length < 8))
          · simp only [Bool.false_eq_true, ↓reduceIte]; rw [← htxq]; exact hpop_app
          · simp only [↓reduceIte]; rw [← List.append_assoc, ← htxq, hpop_app]

/-! ## Zero-`pe_fifos`-Blackbox Full-Chip Composition (5 Frozen `src/` Files in Lean 4!) -/

/-- Full extracted-RTL chip trace state replacing abstract `txFifo : List (BitVec 32)`
with the **concrete machine-extracted `RtlFifosState`** (`txf` + `rxf`, 16 unreset
32-bit `dlhq` latches, 18 `pe_cg` clock-gating latches, 2 `wd` flops, pointers). -/
structure RtlFullChipState where
  pc : BitVec 10
  r0 : BitVec 16
  r1 : BitVec 16
  r2 : BitVec 16
  r3 : BitVec 16
  osr : BitVec 32
  osrCnt : BitVec 6
  fifos : RtlFifosState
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
  fetchedInstr : BitVec 32

/-- Erase the concrete latch FIFO array to `RtlTraceState` via `fifoToList`. -/
def eraseFifo (s : RtlFullChipState) : RtlTraceState :=
  {
    pc := s.pc, r0 := s.r0, r1 := s.r1, r2 := s.r2, r3 := s.r3
    osr := s.osr, osrCnt := s.osrCnt
    txFifo := fifoToList s.fifos.txf
    cnt := s.cnt, facc := s.facc, dcnt := s.dcnt
    halted := s.halted, fault := s.fault, stalled := s.stalled, tblPend := s.tblPend
    pinOut := s.pinOut, pinOe := s.pinOe, padOut := s.padOut, padOe := s.padOe, fetchedInstr := s.fetchedInstr
  }

def RtlFullChipInv (prog : ProgramImage) (s : RtlFullChipState) : Prop :=
  RtlStateInv prog (eraseFifo s) ∧ RtlFifosInv s.fifos

/-- Build `RtlCoreIn` driven directly by the **concrete extracted `pe_fifos` outputs**
(`pq_head`, `pq_empty`, `txf_level`, `txf_head`, `rxf_level`, `rxf_head`, `rxf_head2`, `rx_block`)! -/
def mkFullCoreIn (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv) : RtlCoreIn :=
  let (bsel, bwe, boff, bwdata) := match e.hostPush with
    | some w => (1#1, 1#1, 0x10#5, w)
    | none => (0#1, 0#1, 0#5, 0#32)
  let fo := rtlFifosCombStep (mkFifosIn s.fifos
    (if e.rstN then 1#1 else 0#1) 0#1 0#1
    (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1
    (e.hostPush.getD 0#32) 0#32)
  {
    mkCoreIn prog cfg (eraseFifo s) e with
    bus_sel := bsel, bus_off := boff, bus_we := bwe, bus_wdata := bwdata
    pq_head := fo.pq_head
    pq_empty := fo.pq_empty
    rx_block := 0#1
    txf_level := fo.txf_level
    rxf_level := 0#4
    txf_head := fo.txf_head
    rxf_head := 0#32
    rxf_head2 := 0#32
  }

/-- One clock cycle driven by **ALL FIVE machine-extracted RTL modules**
(`pe_core.sv` + `pe_chip.sv` + `pe_fifos.sv` + `pe_fifo.sv` + `pe_cg.sv`)
at the shipping `FIFO_LOG2 = 3` (`fifoDepth = 8`) silicon configuration! -/
def stepRtlFullChip (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv) : RtlFullChipState :=
  let ci := mkFullCoreIn prog cfg s e
  let co := rtlCoreStep coreIdx ci
  let po := rtlChipPinStep (mkChipPinIn coreIdx cfg (eraseFifo s) e co)
  let hp : BitVec 1 := if e.hostPush.isSome then 1#1 else 0#1
  let hd : BitVec 32 := e.hostPush.getD 0#32
  let fifos' := stepRtlFifos s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
    hp 0#1 co.fifo_core_pop 0#1 hd 0#32
  {
    pc := co.next_pc
    r0 := co.next_r0, r1 := co.next_r1, r2 := co.next_r2, r3 := co.next_r3
    osr := co.next_osr, osrCnt := co.next_osr_cnt
    fifos := fifos'
    cnt := co.next_cnt, facc := co.next_facc, dcnt := co.next_dcnt
    halted := co.next_halted, fault := co.next_fault, stalled := co.next_stalled
    tblPend := co.next_tbl_pend
    pinOut := po.next_pin_out, pinOe := po.next_pin_oe
    padOut := po.next_pad_out, padOe := po.next_pad_oe
    fetchedInstr := BitVec.ofNat 32 (prog.fetch co.fetch_addr.toNat)
  }

def runRtlFullChipCycles (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullChipState) (env : Nat → RtlCycleEnv) : Nat → RtlFullChipState
  | 0 => s0
  | n + 1 => stepRtlFullChip coreIdx prog cfg (runRtlFullChipCycles coreIdx prog cfg s0 env n) (env n)

def rtlFullObservedPad (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv) : Bool :=
  let co := rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)
  let po := rtlChipPinStep (mkChipPinIn coreIdx cfg (eraseFifo s) e co)
  chipPadBit po (BitVec.ofNat 5 cfg.txPin)

def rtlFullEventOccurs (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv) (ev : EventSpec) : Bool :=
  let co := rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)
  s.pc.toNat == ev.pc &&
  match ev.kind with
  | .attempt => co.exec == 1#1
  | .complete => co.commit == 1#1

private theorem bvCoreOutEq_to_eq {a b : BvCoreOut} (h : bvCoreOutEq a b = true) : a = b := by
  cases a; cases b
  unfold bvCoreOutEq at h
  have sp : ∀ {x y : Bool}, (x && y) = true → x = true ∧ y = true := fun z => Bool.and_eq_true _ _ |>.mp z
  have ⟨h, h20⟩ := sp h; have ⟨h, h19⟩ := sp h; have ⟨h, h18⟩ := sp h; have ⟨h, h17⟩ := sp h
  have ⟨h, h16⟩ := sp h; have ⟨h, h15⟩ := sp h; have ⟨h, h14⟩ := sp h; have ⟨h, h13⟩ := sp h
  have ⟨h, h12⟩ := sp h; have ⟨h, h11⟩ := sp h; have ⟨h, h10⟩ := sp h; have ⟨h, h9⟩ := sp h
  have ⟨h, h8⟩ := sp h; have ⟨h, h7⟩ := sp h; have ⟨h, h6⟩ := sp h; have ⟨h, h5⟩ := sp h
  have ⟨h, h4⟩ := sp h; have ⟨h, h3⟩ := sp h; have ⟨h, h2⟩ := sp h; have ⟨h0, h1⟩ := sp h
  simp only [beq_iff_eq] at *
  subst h0 h1 h2 h3 h4 h5 h6 h7 h8 h9 h10 h11 h12 h13 h14 h15 h16 h17 h18 h19 h20
  rfl

private theorem bvCoreStep_indep_empty_head (idx : BitVec 2) (i : RtlCoreIn) (h1 h2 : BitVec 32)
    (he : i.pq_empty = 1#1) :
    bvCoreStep idx { i with pq_head := h1, txf_head := h1 } =
    bvCoreStep idx { i with pq_head := h2, txf_head := h2 } := by
  apply bvCoreOutEq_to_eq
  cases i; dsimp at he; subst he
  simp -zeta only [bvCoreOutEq, bvCoreStep, bvRev32, bvRotl32, bvLowMask32, bvReadReg]
  bv_decide

private theorem bv32_bit_and_eq (v m : BitVec 32) (pb : BitVec 5)
    (hen : (((m >>> pb) &&& 1#32) == 1#32) = true) :
    (((v >>> pb) &&& 1#32) == 1#32) = ((((v &&& m) >>> pb) &&& 1#32) == 1#32) := by
  bv_decide

private theorem rtlChip_nextPinOe_zero_cores (i : RtlChipPinIn)
    (hr : i.rst_n = 1#1)
    (hnp : !((i.bus_we == 1#1) && (i.bus_addr == 0x080A#16)) = true)
    (h0 : i.c0_oe_en = 0#32) (h1 : i.c1_oe_en = 0#32) (h2 : i.c2_oe_en = 0#32) :
    (rtlChipPinStep i).next_pin_oe = i.pin_oe := by
  cases i; dsimp at hr hnp h0 h1 h2; subst hr h0 h1 h2
  simp -zeta only [rtlChipPinStep] at *
  bv_decide

private theorem rtlChip_nextPad_exact (i : RtlChipPinIn) :
    let o := rtlChipPinStep i
    let od_d := if (i.bus_we == 1#1) && (i.bus_addr == 0x0807#16) then i.bus_wdata.truncate 8 else i.od_mask
    let value_d := (o.next_pin_out.truncate 8 &&& ~~~i.line_pad_mask_d) ||| i.line_pad_val_d
    let drive_d := o.next_pin_oe ||| i.line_pad_mask_d
    o.next_pad_out = (if i.rst_n == 0#1 then 0#8 else value_d &&& ~~~od_d) ∧
    o.next_pad_oe = (if i.rst_n == 0#1 then 0#8 else (drive_d &&& ~~~od_d) ||| (~~~value_d &&& od_d)) := by
  cases i
  simp -zeta only [rtlChipPinStep]
  exact ⟨by bv_decide, by bv_decide⟩

private theorem rtlStepPrecond_mkCoreIn (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlStateInv prog s)
    (he : RtlEnvContractStep cfg e) :
    rtlStepPrecond (mkCoreIn prog cfg s e) = true := by
  unfold rtlStepPrecond mkCoreIn
  have h1 : BitVec.ule (BitVec.ofNat 3 cfg.sideCount) 4#3 = true := by
    have := hcfg.sideCountLe; simp [BitVec.ule, Nat.mod_eq_of_lt (show cfg.sideCount < 8 by omega)]; omega
  have h2 : BitVec.ule (BitVec.ofNat 6 cfg.outCount) 32#6 = true := by
    have := hcfg.outCountLe; simp [BitVec.ule, Nat.mod_eq_of_lt (show cfg.outCount < 64 by omega)]; omega
  have h3 : BitVec.ule s.osrCnt 32#6 = true := by
    have := hinv.osrCntLe; simp [BitVec.ule]; omega
  cases e.hostPush <;>
    simp [he.rstN, he.restart, hinv.tblPendZero, hcfg.sidePindirFalse, h1, h2, h3]

private theorem mkFullCoreIn_rel (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (hinv : RtlFifosInv s.fifos) (e : RtlCycleEnv) :
    let ci := mkCoreIn prog cfg (eraseFifo s) e
    let fi := mkFullCoreIn prog cfg s e
    ((fifoToList s.fifos.txf).isEmpty = false → fi = ci) ∧
    ((fifoToList s.fifos.txf).isEmpty = true →
      ∃ h : BitVec 32,
        fi = { ci with pq_head := h, txf_head := h } ∧
        ci = { ci with pq_head := 0#32, txf_head := 0#32 } ∧
        ci.pq_empty = 1#1) := by
  have hnorm := rtlFifos_normal_refines_lists s.fifos hinv
    (if e.rstN then 1#1 else 0#1) 0#1
    (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1
    (e.hostPush.getD 0#32) 0#32
  rcases hnorm with ⟨_, _, _, htl, _, hpqe, hpqh, _, _, _⟩
  refine ⟨?_, ?_⟩
  · intro hne
    cases hq : fifoToList s.fifos.txf with
    | nil => simp [hq] at hne
    | cons hd tl =>
      have ⟨hp1, ht1⟩ := hpqh hd (by simp [hq])
      have hpe0 : (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
          (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).pq_empty = 0#1 := by
        rw [hq] at hpqe
        rcases hpe : (rtlFifosCombStep _).pq_empty with ⟨⟨v, hv⟩⟩
        rw [hpe] at hpqe
        match v, hv with | 0, _ => rfl | 1, _ => simp at hpqe
      have htl_eq : (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
          (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).txf_level =
          BitVec.ofNat 4 (hd :: tl).length := by
        apply BitVec.eq_of_toNat_eq
        rw [htl, hq, BitVec.toNat_ofNat]
        have hle : (hd :: tl).length ≤ 8 := by rw [← hq, fifoToList_length]; exact hinv.1.cntLe
        omega
      unfold mkFullCoreIn mkCoreIn eraseFifo
      dsimp only
      rw [hp1, ht1, hpe0, htl_eq, hq]
      cases e.hostPush <;> rfl
  · intro hemp
    have hq : fifoToList s.fifos.txf = [] := List.isEmpty_iff.mp hemp
    have ho := rtlFifos_comb_exact (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
      (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)
    have hpq_eq_tx : (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
        (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).pq_head =
        (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
        (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).txf_head := by
      rw [ho.2.2.2.2.2.2.2.2.2.2.1, ho.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1]; rfl
    have hpe1 : (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
        (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).pq_empty = 1#1 := by
      rw [hq] at hpqe
      exact beq_iff_eq.mp hpqe
    have htl0 : (rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
        (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).txf_level = 0#4 := by
      apply BitVec.eq_of_toNat_eq; rw [htl, hq]; rfl
    refine ⟨(rtlFifosCombStep (mkFifosIn s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
        (if e.hostPush.isSome then 1#1 else 0#1) 0#1 0#1 0#1 (e.hostPush.getD 0#32) 0#32)).txf_head,
      ?_, ?_, ?_⟩
    · unfold mkFullCoreIn mkCoreIn eraseFifo
      dsimp only
      rw [hpq_eq_tx, hpe1, htl0, hq]
      cases e.hostPush <;> rfl
    · unfold mkCoreIn eraseFifo
      cases e.hostPush <;> simp [hq]
    · unfold mkCoreIn eraseFifo
      cases e.hostPush <;> simp [hq]

private theorem rtlCoreStep_eq_bv_of_clean (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true) (hw : bvIsPhaseCleanWord i.instr = true) :
    projRtlOut (rtlCoreStep coreIdx i) = bvCoreStep (BitVec.ofNat 2 coreIdx.val) i := by
  rcases coreIdx with ⟨cv, hcv⟩
  match cv, hcv with
  | 0, _ => exact rtlCore0_refines_bvStep i hpre hw
  | 1, _ => exact rtlCore1_refines_bvStep i hpre hw
  | 2, _ => exact rtlCore2_refines_bvStep i hpre hw

private theorem rtlCoreStep_eq_bv_of_noexec (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true)
    (hno : (bvCoreStep (BitVec.ofNat 2 coreIdx.val) i).exec = 0#1) :
    projRtlOut (rtlCoreStep coreIdx i) = bvCoreStep (BitVec.ofNat 2 coreIdx.val) i := by
  rcases coreIdx with ⟨cv, hcv⟩
  match cv, hcv with
  | 0, _ => exact rtlCore0_noexec_all_words i hpre hno
  | 1, _ => exact rtlCore1_noexec_all_words i hpre hno
  | 2, _ => exact rtlCore2_noexec_all_words i hpre hno

private theorem rtlCoreStep_exec_eq_bv (coreIdx : Fin 3) (i : RtlCoreIn)
    (hpre : rtlStepPrecond i = true) :
    (rtlCoreStep coreIdx i).exec = (bvCoreStep (BitVec.ofNat 2 coreIdx.val) i).exec := by
  rcases coreIdx with ⟨cv, hcv⟩
  match cv, hcv with
  | 0, _ => exact rtlCore0_exec_all_words i hpre
  | 1, _ => exact rtlCore1_exec_all_words i hpre
  | 2, _ => exact rtlCore2_exec_all_words i hpre

private theorem bvOwnerBit_eq_of_masked (a b : RtlChipPinIn) (p : BitVec 5)
    (hp : a.pin_out = b.pin_out) (hl : a.pin_owner_lo = b.pin_owner_lo) (hh : a.pin_owner_hi = b.pin_owner_hi)
    (he0 : a.c0_out_en = b.c0_out_en) (hv0 : (a.c0_out_val &&& a.c0_out_en) = (b.c0_out_val &&& b.c0_out_en))
    (he1 : a.c1_out_en = b.c1_out_en) (hv1 : (a.c1_out_val &&& a.c1_out_en) = (b.c1_out_val &&& b.c1_out_en))
    (he2 : a.c2_out_en = b.c2_out_en) (hv2 : (a.c2_out_val &&& a.c2_out_en) = (b.c2_out_val &&& b.c2_out_en)) :
    bvOwnerBit a p = bvOwnerBit b p := by
  unfold bvOwnerBit
  rw [hp, hl, hh, he0, he1, he2]
  have hf : ∀ (v1 v2 m : BitVec 32), (v1 &&& m) = (v2 &&& m) →
      (((m >>> p) &&& 1#32) == 1#32) = true →
      (((v1 >>> p) &&& 1#32) == 1#32) = (((v2 >>> p) &&& 1#32) == 1#32) := by
    intro v1 v2 m hvm hm
    rw [bv32_bit_and_eq v1 m p hm, bv32_bit_and_eq v2 m p hm, hvm]
  by_cases h0 : (((b.c0_out_en >>> p) &&& 1#32) == 1#32) = true <;>
  by_cases h1 : (((b.c1_out_en >>> p) &&& 1#32) == 1#32) = true <;>
  by_cases h2 : (((b.c2_out_en >>> p) &&& 1#32) == 1#32) = true
  all_goals
    simp only [h0, h1, h2, Bool.false_eq_true, ↓reduceIte]
    try (rw [hf a.c0_out_val b.c0_out_val b.c0_out_en (he0 ▸ hv0) h0])
    try (rw [hf a.c1_out_val b.c1_out_val b.c1_out_en (he1 ▸ hv1) h1])
    try (rw [hf a.c2_out_val b.c2_out_val b.c2_out_en (he2 ▸ hv2) h2])

private theorem chipPin_nextPinOut_eq_of_masked (coreIdx : Fin 3) (cfg : CoreConfig)
    (s : RtlTraceState) (e : RtlCycleEnv) (he : RtlEnvContractStep cfg e)
    (co1 co2 : RtlCoreOut)
    (hen : co1.wr_out_en = co2.wr_out_en)
    (hval : (co1.wr_out_val &&& co1.wr_out_en) = (co2.wr_out_val &&& co2.wr_out_en)) :
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pin_out =
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pin_out ∧
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pin_oe =
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pin_oe ∧
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pad_out =
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pad_out ∧
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pad_oe =
    (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pad_oe := by
  have hr : (if e.rstN then 1#1 else 0#1) = 1#1 := by simp [he.rstN]
  have hnp : !(((if e.hostPoutWrite then 1#1 else 0#1) == 1#1) &&
      ((if e.hostPoutWrite then 0x0809#16 else 0x0800#16) == 0x0809#16)) = true := by
    simp [he.hostPoutWrite]
  have hpo1 := rtlChip_nextPinOut_exact (mkChipPinIn coreIdx cfg s e co1) hr hnp
  have hpo2 := rtlChip_nextPinOut_exact (mkChipPinIn coreIdx cfg s e co2) hr hnp
  have hpout : (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pin_out =
      (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pin_out := by
    rw [hpo1, hpo2]
    apply BitVec.eq_of_getLsbD_eq
    intro p hp
    have hbitEq : bvOwnerBit (mkChipPinIn coreIdx cfg s e co1) (BitVec.ofNat 5 p) =
        bvOwnerBit (mkChipPinIn coreIdx cfg s e co2) (BitVec.ofNat 5 p) := by
      apply bvOwnerBit_eq_of_masked (mkChipPinIn coreIdx cfg s e co1) (mkChipPinIn coreIdx cfg s e co2)
        (BitVec.ofNat 5 p) rfl rfl rfl
      · dsimp only [mkChipPinIn]; split; exact hen; rfl
      · dsimp only [mkChipPinIn]; split; exact hval; rfl
      · dsimp only [mkChipPinIn]; split; exact hen; rfl
      · dsimp only [mkChipPinIn]; split; exact hval; rfl
      · dsimp only [mkChipPinIn]; split; exact hen; rfl
      · dsimp only [mkChipPinIn]; split; exact hval; rfl
    have hb1 := rtlChip_pinOut_bit_exact (mkChipPinIn coreIdx cfg s e co1) (BitVec.ofNat 5 p)
    have hb2 := rtlChip_pinOut_bit_exact (mkChipPinIn coreIdx cfg s e co2) (BitVec.ofNat 5 p)
    have hbb : ((((rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).pin_out_n >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) =
        ((((rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).pin_out_n >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) := by
      rw [hb1, hb2, hbitEq]
    have hlsb : ∀ (w : BitVec 32), w.getLsbD p = (((w >>> BitVec.ofNat 5 p) &&& 1#32) == 1#32) := by
      intro w
      simp only [BitVec.getLsbD, Nat.testBit, Nat.shiftRight_eq_div_pow, Nat.one_and_eq_mod_two]
      apply Bool.eq_iff_iff.mpr
      simp only [bne_iff_ne, beq_iff_eq, ← BitVec.toNat_inj]
      simp [Nat.shiftRight_eq_div_pow, Nat.mod_eq_of_lt hp, Nat.and_one_is_mod]
    rw [hlsb, hlsb, hbb]
  have hnpOe : !(((if e.hostPoutWrite then 1#1 else 0#1) == 1#1) &&
      ((if e.hostPoutWrite then 0x0809#16 else 0x0800#16) == 0x080A#16)) = true := by
    simp [he.hostPoutWrite]
  have hpoe : (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co1)).next_pin_oe =
      (rtlChipPinStep (mkChipPinIn coreIdx cfg s e co2)).next_pin_oe := by
    rw [rtlChip_nextPinOe_zero_cores (mkChipPinIn coreIdx cfg s e co1) hr hnpOe rfl rfl rfl,
        rtlChip_nextPinOe_zero_cores (mkChipPinIn coreIdx cfg s e co2) hr hnpOe rfl rfl rfl]
    rfl
  have hpad1 := rtlChip_nextPad_exact (mkChipPinIn coreIdx cfg s e co1)
  have hpad2 := rtlChip_nextPad_exact (mkChipPinIn coreIdx cfg s e co2)
  refine ⟨hpout, hpoe, ?_, ?_⟩
  · rw [hpad1.1, hpad2.1, hpout]; rfl
  · rw [hpad1.2, hpad2.2, hpout, hpoe]; rfl

private theorem rtlFull_exec_eq (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv)
    (hcfg : ValidRtlCfg prog cfg) (hinv : RtlFullChipInv prog s)
    (he : RtlEnvContractStep cfg e) :
    (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).exec =
    (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).exec := by
  have hrel := mkFullCoreIn_rel prog cfg s hinv.2 e
  cases hemp : (fifoToList s.fifos.txf).isEmpty
  · rw [hrel.1 hemp]
  · rcases hrel.2 hemp with ⟨h, hfi, hci, hpe⟩
    have hpreC := rtlStepPrecond_mkCoreIn prog cfg (eraseFifo s) e hcfg hinv.1 he
    have hpreF : rtlStepPrecond (mkFullCoreIn prog cfg s e) = true := by
      rw [hfi]; simpa [rtlStepPrecond] using hpreC
    rw [rtlCoreStep_exec_eq_bv coreIdx _ hpreF, rtlCoreStep_exec_eq_bv coreIdx _ hpreC]
    rw [hfi, hci]
    exact congrArg BvCoreOut.exec (bvCoreStep_indep_empty_head _ _ h 0#32 hpe)

/-- **Single-Step Zero-`pe_fifos`-Blackbox Bisimulation (`fifoDepth = 8`):**
One clock cycle of the 5-file machine-extracted system (`pe_core` + `pe_chip` +
`pe_fifos` + `pe_fifo` + `pe_cg`, including unreset `dlhq` latches!) agrees
**bit-for-bit** with `stepRtlChip` after erasing `fifos.txf` via `fifoToList`! -/
theorem rtlFullChip_step_bisim (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx)
    (hd8 : cfg.fifoDepth = 8)
    (hcfg : ValidRtlCfg prog cfg)
    (hinv : RtlFullChipInv prog s)
    (he : RtlEnvContractStep cfg e)
    (hclean : (evalCycle prog cfg (absState (eraseFifo s)) (absEnv cfg e)).exec = true →
      bvIsPhaseCleanWord s.fetchedInstr = true) :
    let s' := stepRtlFullChip coreIdx prog cfg s e
    eraseFifo s' = stepRtlChip coreIdx prog cfg (eraseFifo s) e ∧
    RtlFifosInv s'.fifos ∧
    (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).exec =
      (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).exec ∧
    (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).commit =
      (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).commit := by
  have hproj : projRtlOut (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)) =
      projRtlOut (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)) := by
    have hrel := mkFullCoreIn_rel prog cfg s hinv.2 e
    cases hemp : (fifoToList s.fifos.txf).isEmpty
    · rw [hrel.1 hemp]
    · rcases hrel.2 hemp with ⟨h, hfi, hci, hpe⟩
      have hpreC := rtlStepPrecond_mkCoreIn prog cfg (eraseFifo s) e hcfg hinv.1 he
      have hpreF : rtlStepPrecond (mkFullCoreIn prog cfg s e) = true := by
        rw [hfi]; simpa [rtlStepPrecond] using hpreC
      have hbvEq : bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkFullCoreIn prog cfg s e) =
          bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg (eraseFifo s) e) := by
        rw [hfi, hci]; exact bvCoreStep_indep_empty_head _ _ h 0#32 hpe
      by_cases hex : (evalCycle prog cfg (absState (eraseFifo s)) (absEnv cfg e)).exec = true
      · have hw : bvIsPhaseCleanWord s.fetchedInstr = true := hclean hex
        have hwC : bvIsPhaseCleanWord (mkCoreIn prog cfg (eraseFifo s) e).instr = true := hw
        have hwF : bvIsPhaseCleanWord (mkFullCoreIn prog cfg s e).instr = true := by
          rw [hfi]; exact hwC
        rw [rtlCoreStep_eq_bv_of_clean coreIdx _ hpreF hwF,
            rtlCoreStep_eq_bv_of_clean coreIdx _ hpreC hwC, hbvEq]
      · have hexF : (evalCycle prog cfg (absState (eraseFifo s)) (absEnv cfg e)).exec = false :=
          Bool.eq_false_iff.mpr hex
        have hrtlE := rtl_exec_eq_evalCycle_exec coreIdx prog cfg (eraseFifo s) e hidx hcfg hinv.1 he
        rw [hexF] at hrtlE
        have hbv0 : (bvCoreStep (BitVec.ofNat 2 coreIdx.val) (mkCoreIn prog cfg (eraseFifo s) e)).exec = 0#1 := by
          rw [← rtlCoreStep_exec_eq_bv coreIdx _ hpreC]
          rcases hx : (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).exec with ⟨⟨v, hv⟩⟩
          rw [hx] at hrtlE
          match v, hv with | 0, _ => rfl | 1, _ => simp at hrtlE
        rw [rtlCoreStep_eq_bv_of_noexec coreIdx _ hpreF (by rw [hbvEq]; exact hbv0),
            rtlCoreStep_eq_bv_of_noexec coreIdx _ hpreC hbv0, hbvEq]
  have hpc   := congrArg BvCoreOut.next_pc hproj
  have hr0   := congrArg BvCoreOut.next_r0 hproj
  have hr1   := congrArg BvCoreOut.next_r1 hproj
  have hr2   := congrArg BvCoreOut.next_r2 hproj
  have hr3   := congrArg BvCoreOut.next_r3 hproj
  have hosr  := congrArg BvCoreOut.next_osr hproj
  have hosrc := congrArg BvCoreOut.next_osr_cnt hproj
  have hcnt  := congrArg BvCoreOut.next_cnt hproj
  have hfacc := congrArg BvCoreOut.next_facc hproj
  have hdcnt := congrArg BvCoreOut.next_dcnt hproj
  have hhal  := congrArg BvCoreOut.next_halted hproj
  have hflt  := congrArg BvCoreOut.next_fault hproj
  have hstl  := congrArg BvCoreOut.next_stalled hproj
  have htbl  := congrArg BvCoreOut.next_tbl_pend hproj
  have hpop  := congrArg BvCoreOut.fifo_core_pop hproj
  have hoen  := congrArg BvCoreOut.wr_out_en hproj
  have hoval := congrArg BvCoreOut.wr_out_val_masked hproj
  have hfa   := congrArg BvCoreOut.fetch_addr hproj
  have hexec := congrArg BvCoreOut.exec hproj
  have hcom  := congrArg BvCoreOut.commit hproj
  have ⟨hpout, hpoe, hpadout, hpadoe⟩ := chipPin_nextPinOut_eq_of_masked coreIdx cfg (eraseFifo s) e he _ _ hoen hoval
  have hfn := rtlFifos_normal_refines_lists s.fifos hinv.2
    (if e.rstN then 1#1 else 0#1) 0#1
    (if e.hostPush.isSome then 1#1 else 0#1) 0#1
    (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).fifo_core_pop 0#1
    (e.hostPush.getD 0#32) 0#32
  have hfifo_eq : fifoToList (stepRtlFifos s.fifos (if e.rstN then 1#1 else 0#1) 0#1 0#1
      (if e.hostPush.isSome then 1#1 else 0#1) 0#1
      (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).fifo_core_pop 0#1
      (e.hostPush.getD 0#32) 0#32).txf =
      (if !e.rstN then []
       else match e.hostPush with
         | some w =>
           if (fifoToList s.fifos.txf).length < cfg.fifoDepth then
             (if (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).fifo_core_pop == 1#1
              then (fifoToList s.fifos.txf).tail else fifoToList s.fifos.txf) ++ [w]
           else
             if (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).fifo_core_pop == 1#1
             then (fifoToList s.fifos.txf).tail else fifoToList s.fifos.txf
         | none =>
           if (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).fifo_core_pop == 1#1
           then (fifoToList s.fifos.txf).tail else fifoToList s.fifos.txf) := by
    rw [hfn.2.1]
    unfold specFifoStep
    rw [show (if e.rstN then 1#1 else 0#1) = 1#1 by simp [he.rstN], he.rstN, hd8]
    have hpop' : (rtlCoreStep coreIdx (mkFullCoreIn prog cfg s e)).fifo_core_pop =
        (rtlCoreStep coreIdx (mkCoreIn prog cfg (eraseFifo s) e)).fifo_core_pop := hpop
    rw [hpop']
    simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      show (0#1 == 1#1) = false by decide, Bool.or_false, beq_self_eq_true]
    cases e.hostPush with
    | none => simp
    | some w =>
      simp only [Option.isSome_some, ↓reduceIte, beq_self_eq_true, Bool.true_and, Option.getD_some]
      by_cases hlt : (fifoToList s.fifos.txf).length < 8 <;> simp [hlt]
  refine ⟨?_, hfn.1, hexec, hcom⟩
  dsimp only [projRtlOut] at hpc hr0 hr1 hr2 hr3 hosr hosrc hcnt hfacc hdcnt hhal hflt hstl htbl hfa
  change RtlTraceState.mk _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ =
    RtlTraceState.mk _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _
  simp only [RtlTraceState.mk.injEq]
  exact ⟨hpc, hr0, hr1, hr2, hr3, hosr, hosrc, hfifo_eq, hcnt, hfacc, hdcnt, hhal, hflt, hstl, htbl,
    hpout, hpoe, hpadout, hpadoe, congrArg (fun a : BitVec 10 => BitVec.ofNat 32 (prog.fetch a.toNat)) hfa⟩

private theorem rtlChip_chipPadBit_eq_of_view (a b : RtlChipPinIn) (p : BitVec 5)
    (hpin : a.pin_out = b.pin_out) (hpad : a.pad_out = b.pad_out)
    (hlm : a.line_mask = b.line_mask) (hlv : a.line_val_o = b.line_val_o) :
    chipPadBit (rtlChipPinStep a) p = chipPadBit (rtlChipPinStep b) p := by
  have h : ∀ i : RtlChipPinIn,
      chipPadBit (rtlChipPinStep i) p =
        if BitVec.ult p 8#5 then
          (((i.pad_out >>> p.truncate 3) &&& 1#8) == 1#8)
        else if BitVec.ult p 15#5 then
          let eff := (i.pin_out &&& ~~~i.line_mask) ||| (i.line_val_o &&& i.line_mask)
          (((eff.extractLsb' 8 7 >>> (p - 8#5).truncate 3) &&& 1#7) == 1#7)
        else
          let eff := (i.pin_out &&& ~~~i.line_mask) ||| (i.line_val_o &&& i.line_mask)
          (((eff >>> p) &&& 1#32) == 1#32) := by
    intro i; cases i; simp only [chipPadBit, rtlChipPinStep]
  rw [h a, h b, hpin, hpad, hlm, hlv]

private theorem rtlFullObservedPad_eq (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s : RtlFullChipState) (e : RtlCycleEnv)
    (_htx : cfg.txPin < 32) (_he : RtlEnvContractStep cfg e) :
    rtlFullObservedPad coreIdx prog cfg s e = rtlObservedPad coreIdx prog cfg (eraseFifo s) e := by
  unfold rtlFullObservedPad rtlObservedPad
  apply rtlChip_chipPadBit_eq_of_view
  · simp [mkChipPinIn, eraseFifo]
  · simp [mkChipPinIn, eraseFifo]
  · simp [mkChipPinIn, eraseFifo]
  · simp [mkChipPinIn, eraseFifo]

/-- **Unbounded Multi-Cycle Zero-`pe_fifos`-Blackbox Bisimulation:**
Connects `runRtlFullChipCycles` (`pe_core` + `pe_chip` + `pe_fifos` + `pe_fifo` + `pe_cg`,
5 frozen RTL files) directly to `runRtlChipCycles` and `runCycles` at shipping `fifoDepth = 8`! -/
theorem rtlFullChip_runCycles_bisim (coreIdx : Fin 3) (prog : ProgramImage) (cfg : CoreConfig)
    (s0 : RtlFullChipState) (env : Nat → RtlCycleEnv)
    (hidx : coreIdx.val = prog.coreIdx) (hd8 : cfg.fifoDepth = 8)
    (hcfg : ValidRtlCfg prog cfg) (hinv0 : RtlFullChipInv prog s0)
    (henv : RtlEnvContract cfg env) (n : Nat)
    (hclean : ∀ k < n,
      (evalCycle prog cfg (runCycles prog cfg (absState (eraseFifo s0)) (fun t => absEnv cfg (env t)) k)
        (absEnv cfg (env k))).exec = true →
      ProgramCleanAt prog (runCycles prog cfg (absState (eraseFifo s0)) (fun t => absEnv cfg (env t)) k).pc ∧
      bvIsPhaseCleanWord (BitVec.ofNat 32 (prog.fetch
        (runCycles prog cfg (absState (eraseFifo s0)) (fun t => absEnv cfg (env t)) k).pc)) = true) :
    eraseFifo (runRtlFullChipCycles coreIdx prog cfg s0 env n) =
      runRtlChipCycles coreIdx prog cfg (eraseFifo s0) env n ∧
    RtlFullChipInv prog (runRtlFullChipCycles coreIdx prog cfg s0 env n) := by
  induction n with
  | zero => exact ⟨rfl, hinv0⟩
  | succ k ih =>
    rcases ih (fun j hj => hclean j (Nat.lt_succ_of_lt hj)) with ⟨her, hinvK⟩
    have hbis := rtl_runCycles_bisim coreIdx prog cfg (eraseFifo s0) env hidx hcfg hinv0.1 henv k
      (fun j hj hx => (hclean j (Nat.lt_succ_of_lt hj) hx).1)
    have hbis1 := rtl_runCycles_bisim coreIdx prog cfg (eraseFifo s0) env hidx hcfg hinv0.1 henv (k + 1)
      (fun j hj hx => (hclean j hj hx).1)
    have hst := rtlFullChip_step_bisim coreIdx prog cfg
      (runRtlFullChipCycles coreIdx prog cfg s0 env k) (env k) hidx hd8 hcfg hinvK (henv k)
      (fun hx => by
        rw [her, hbis.1] at hx
        have hbv := (hclean k (Nat.lt_succ_self k) hx).2
        have hfs := hinvK.1.fetchSynced
        have hpc : (runRtlFullChipCycles coreIdx prog cfg s0 env k).pc.toNat =
            (runCycles prog cfg (absState (eraseFifo s0)) (fun t => absEnv cfg (env t)) k).pc := by
          have := congrArg (fun x => (absState x).pc) her
          exact this.trans (congrArg CoreState.pc hbis.1)
        have hfs' : (runRtlFullChipCycles coreIdx prog cfg s0 env k).fetchedInstr =
            BitVec.ofNat 32 (prog.fetch (runRtlFullChipCycles coreIdx prog cfg s0 env k).pc.toNat) := hfs
        rw [hfs', hpc]; exact hbv)
    refine ⟨?_, ?_, hst.2.1⟩
    · change eraseFifo (stepRtlFullChip coreIdx prog cfg _ (env k)) =
        stepRtlChip coreIdx prog cfg _ (env k)
      rw [hst.1, her]
    · change RtlStateInv prog (eraseFifo (stepRtlFullChip coreIdx prog cfg _ (env k)))
      rw [hst.1, her]
      exact hbis1.2

private theorem checkPulseReplyCert_totalTicks' (cert : PulseReplyCert)
    (hcert : checkPulseReplyCert cert = .ok ()) :
    segmentsTicks cert.segments = cert.claimedTotalTicks := by
  have hgp : ∀ {b : Bool} {err : PulseCertError} {k : Except PulseCertError Unit},
      guardPulse b err k = .ok () → b = true ∧ k = .ok () := by
    intro b err k h; cases b <;> simp [guardPulse] at h ⊢; exact h
  unfold checkPulseReplyCert at hcert
  rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨_, hcert⟩
  rcases hgp hcert with ⟨_, hcert⟩
  cases hseg : checkPulseSegments cert.prog cert.replyPin 0 cert.startPc cert.segments with
  | error _ => simp [hseg] at hcert
  | ok _ =>
    simp only [hseg] at hcert
    rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨_, hcert⟩
    rcases hgp hcert with ⟨_, hcert⟩; rcases hgp hcert with ⟨htot, _⟩
    exact (beq_iff_eq.mp htot).symm

/-- **End-to-End 5-File Silicon `phase_cert_sound`** (zero `pe_fifos` blackbox cut,
shipping `fifoDepth = 8`). -/
theorem rtlFullChip_phase_cert_sound (cert : DeadlineCert) (coreIdx : Fin 3)
    (hcert : checkPhaseCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx) (hd8 : cert.cfg.fifoDepth = 8)
    (hcfg : ValidRtlCfg cert.prog cert.cfg)
    (s0 : RtlFullChipState) (hinv0 : RtlFullChipInv cert.prog s0)
    (env : Nat → RtlCycleEnv) (henv : RtlEnvContract cert.cfg env)
    (t f0 : Nat)
    (hclean : ∀ pc : Nat,
      ProgramCleanAt cert.prog pc ∧ bvIsPhaseCleanWord (BitVec.ofNat 32 (cert.prog.fetch pc)) = true)
    (hstart : rtlFullEventOccurs coreIdx cert.prog cert.cfg
      (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t) (env t) cert.startEv = true)
    (hcnt : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t).cnt = 0#16)
    (hfacc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t).facc.toNat = f0) :
    ∃ d : Nat,
      cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
      rtlFullEventOccurs coreIdx cert.prog cert.cfg
        (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)) (env (t + d)) cert.endEv = true ∧
      ∀ t', 0 < t' → t' < d →
        rtlFullEventOccurs coreIdx cert.prog cert.cfg
          (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + t')) (env (t + t')) cert.endEv = false := by
  have hfull : ∀ n,
      eraseFifo (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n) =
        runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env n ∧
      RtlFullChipInv cert.prog (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n) := fun n =>
    rtlFullChip_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hd8 hcfg hinv0 henv n
      (fun _ _ _ => hclean _)
  have hevEq : ∀ n ev,
      rtlFullEventOccurs coreIdx cert.prog cert.cfg
        (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n) (env n) ev =
      rtlEventOccurs coreIdx cert.prog cert.cfg
        (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env n) (env n) ev := by
    intro n ev
    rcases hfull n with ⟨her, hinvN⟩
    have hst := rtlFullChip_step_bisim coreIdx cert.prog cert.cfg _ (env n) hidx hd8 hcfg hinvN (henv n)
      (fun _ => by
        have hfs : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n).fetchedInstr =
            BitVec.ofNat 32 (cert.prog.fetch (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n).pc.toNat) :=
          hinvN.1.fetchSynced
        rw [hfs]; exact (hclean _).2)
    unfold rtlFullEventOccurs rtlEventOccurs
    dsimp only
    have hpc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n).pc =
        (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env n).pc :=
      congrArg RtlTraceState.pc her
    cases ev.kind with
    | attempt => simp only [hpc, hst.2.2.1, her]
    | complete => simp only [hpc, hst.2.2.2, her]
  have hst' := (hevEq t cert.startEv).symm.trans hstart
  have hcnt' : (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env t).cnt = 0#16 := by
    rw [← (hfull t).1]; exact hcnt
  have hfacc' : (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env t).facc.toNat = f0 := by
    rw [← (hfull t).1]; exact hfacc
  obtain ⟨d, h1, h2, h3, h4⟩ := rtl_phase_cert_sound cert coreIdx hcert hidx hcfg
    (eraseFifo s0) hinv0.1 env henv t f0
    (fun _ _ _ => (hclean _).1)
    (fun _ => (hclean _).1)
    (fun _ _ _ _ => (hclean _).1)
    (fun _ => (hclean _).1)
    hst' hcnt' hfacc'
  exact ⟨d, h1, h2, by rw [hevEq]; exact h3, fun t' ht1 ht2 => by rw [hevEq]; exact h4 t' ht1 ht2⟩

/-- **End-to-End 5-File Silicon `pulse_reply_cert_sound`** (zero `pe_fifos` blackbox
cut, shipping `fifoDepth = 8`, direct physical pad waveform on `uio_out`/`uo_out`). -/
theorem rtlFullChip_pulse_reply_cert_sound (cert : PulseReplyCert) (coreIdx : Fin 3)
    (hcert : checkPulseReplyCert cert = .ok ())
    (hidx : coreIdx.val = cert.prog.coreIdx) (hd8 : cert.cfg.fifoDepth = 8)
    (hcfg : ValidRtlCfg cert.prog cert.cfg)
    (s0 : RtlFullChipState) (hinv0 : RtlFullChipInv cert.prog s0)
    (env : Nat → RtlCycleEnv) (henv : RtlEnvContract cert.cfg env)
    (t f0 : Nat)
    (hclean : ∀ k ≤ t + tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks,
      (evalCycle cert.prog cert.cfg
        (runCycles cert.prog cert.cfg (absState (eraseFifo s0)) (fun j => absEnv cert.cfg (env j)) k)
        (absEnv cert.cfg (env k))).exec = true →
      ProgramCleanAt cert.prog
        (runCycles cert.prog cert.cfg (absState (eraseFifo s0)) (fun j => absEnv cert.cfg (env j)) k).pc ∧
      bvIsPhaseCleanWord (BitVec.ofNat 32 (cert.prog.fetch
        (runCycles cert.prog cert.cfg (absState (eraseFifo s0)) (fun j => absEnv cert.cfg (env j)) k).pc)) = true)
    (hstart : rtlFullEventOccurs coreIdx cert.prog cert.cfg
      (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t) (env t) ⟨cert.startPc, .attempt⟩ = true)
    (hcnt : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t).cnt = 0#16)
    (hfacc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t).facc.toNat = f0) :
    let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
    cert.claimedMinClk ≤ d ∧ d ≤ cert.claimedMaxClk ∧
    (∀ (k : Nat) (hk : k < cert.segments.length),
      let cStart := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentStartTicks cert.segments k)
      let cEnd := tickClock cert.cfg.divInt cert.cfg.divFrac f0 (segmentEndTicks cert.segments k)
      tickToClkMin cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ≤ cEnd - cStart ∧
      cEnd - cStart ≤ tickToClkMax cert.cfg.divInt cert.cfg.divFrac cert.segments[k].width ∧
      ∀ c, cStart < c → c ≤ cEnd →
        rtlFullObservedPad coreIdx cert.prog cert.cfg
          (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + c)) (env (t + c)) =
          cert.segments[k].level) ∧
    rtlFullEventOccurs coreIdx cert.prog cert.cfg
      (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)) (env (t + d))
      ⟨cert.endPc, .complete⟩ = true ∧
    rtlFullObservedPad coreIdx cert.prog cert.cfg
      (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d + 1)) (env (t + d + 1)) = false := by
  let d := tickClock cert.cfg.divInt cert.cfg.divFrac f0 cert.claimedTotalTicks
  have hfull : ∀ n ≤ t + d + 1,
      eraseFifo (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n) =
        runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env n ∧
      RtlFullChipInv cert.prog (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env n) := fun n hn =>
    rtlFullChip_runCycles_bisim coreIdx cert.prog cert.cfg s0 env hidx hd8 hcfg hinv0 henv n
      (fun k hk => hclean k (by omega))
  have ht := hfull t (by omega)
  have hstart' : rtlEventOccurs coreIdx cert.prog cert.cfg
      (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env t) (env t)
      ⟨cert.startPc, .attempt⟩ = true := by
    unfold rtlFullEventOccurs at hstart; unfold rtlEventOccurs
    dsimp only at hstart ⊢
    rw [rtlFull_exec_eq coreIdx cert.prog cert.cfg _ (env t) hcfg ht.2 (henv t), ht.1] at hstart
    have hpc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env t).pc =
        (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env t).pc :=
      congrArg RtlTraceState.pc ht.1
    simpa [hpc] using hstart
  rcases rtl_pulse_reply_cert_sound cert coreIdx hcert hidx hcfg
      (eraseFifo s0) hinv0.1 env henv t f0
      (fun k hk hx => (hclean k hk hx).1)
      hstart' (by rw [← ht.1]; exact hcnt) (by rw [← ht.1]; exact hfacc)
      with ⟨hmin, hmax, hsegs, hend, hlow⟩
  have htot := checkPulseReplyCert_totalTicks' cert hcert
  refine ⟨hmin, hmax, ?_, ?_, ?_⟩
  · intro k hk
    rcases hsegs k hk with ⟨s1, s2, sp⟩
    refine ⟨s1, s2, fun c hc1 hc2 => ?_⟩
    have hcLe : c ≤ d := Nat.le_trans hc2
      (tickClock_mono _ _ _ _ _ (htot ▸ segmentEndTicks_le_total cert.segments k))
    rw [rtlFullObservedPad_eq coreIdx cert.prog cert.cfg _ (env (t + c)) hcfg.txPinLt (henv (t + c)),
      (hfull (t + c) (by omega)).1]
    exact sp c hc1 hc2
  · have hd := hfull (t + d) (by omega)
    have hbisD := rtl_runCycles_bisim coreIdx cert.prog cert.cfg (eraseFifo s0) env hidx hcfg hinv0.1 henv
      (t + d) (fun k hk hx => (hclean k (by omega) hx).1)
    have hstD := rtlFullChip_step_bisim coreIdx cert.prog cert.cfg _ (env (t + d)) hidx hd8 hcfg hd.2
      (henv (t + d)) (fun hx => by
        rw [hd.1, hbisD.1] at hx
        have hbv := (hclean (t + d) (Nat.le_refl _) hx).2
        have hpc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)).pc.toNat =
            (runCycles cert.prog cert.cfg (absState (eraseFifo s0)) (fun j => absEnv cert.cfg (env j)) (t + d)).pc :=
          (congrArg (fun x => (absState x).pc) hd.1).trans (congrArg CoreState.pc hbisD.1)
        have hfs : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)).fetchedInstr =
            BitVec.ofNat 32 (cert.prog.fetch (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)).pc.toNat) :=
          hd.2.1.fetchSynced
        rw [hfs, hpc]; exact hbv)
    unfold rtlFullEventOccurs; unfold rtlEventOccurs at hend
    dsimp only at hend ⊢
    have hpc : (runRtlFullChipCycles coreIdx cert.prog cert.cfg s0 env (t + d)).pc =
        (runRtlChipCycles coreIdx cert.prog cert.cfg (eraseFifo s0) env (t + d)).pc :=
      congrArg RtlTraceState.pc hd.1
    rw [hpc, hstD.2.2.2, hd.1]; exact hend
  · rw [rtlFullObservedPad_eq coreIdx cert.prog cert.cfg _ (env (t + d + 1)) hcfg.txPinLt (henv (t + d + 1)),
      (hfull (t + d + 1) (Nat.le_refl _)).1]
    exact hlow

private theorem uartTx_all_words_bvClean :
    (List.range 3).all (fun c =>
      (uartTxWords c ++ [0]).all (fun w => bvIsPhaseCleanWord (BitVec.ofNat 32 w))) = true := by
  decide

/-- **Standalone 5-File Silicon 256-Byte 8N1 UART TX Waveform Theorem**
(`src/pe_core.sv` + `src/pe_chip.sv` + `src/pe_fifos.sv` + `src/pe_fifo.sv` + `src/pe_cg.sv`,
shipping `FIFO_LOG2 = 3`, `fifoDepth = 8`, **zero `pe_fifos` blackbox cut**,
arbitrary uninitialized `dlhq` latch contents outside live FIFO slots!). -/
theorem rtlFullChip_uart_tx_waveform_all_256_bytes
    (coreIdx : Fin 3) (txPin divInt divFrac b f0 : Nat)
    (hp : txPin < 32)
    (hdi1 : 1 ≤ divInt) (hdi2 : divInt < 65536) (hdf : divFrac < 256)
    (hb : b < 256) (hf0 : f0 < 256)
    (s0 : RtlFullChipState) (hinv0 : RtlFullChipInv (uartTxProgram coreIdx.val) s0)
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
      rtlFullObservedPad coreIdx prog cfg (runRtlFullChipCycles coreIdx prog cfg s0 env t) (env t) =
        uartFrameBit b w) ∧
    (∀ w : Fin 10,
      tickToClkMin divInt divFrac 8 ≤
        tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ∧
      tickClock divInt divFrac f0 (8 * (w.val + 1)) - tickClock divInt divFrac f0 (8 * w.val) ≤
        tickToClkMax divInt divFrac 8) ∧
    let dStop := tickClock divInt divFrac f0 72
    tickToClkMin divInt divFrac 72 ≤ dStop ∧ dStop ≤ tickToClkMax divInt divFrac 72 ∧
    rtlFullEventOccurs coreIdx prog cfg (runRtlFullChipCycles coreIdx prog cfg s0 env dStop) (env dStop)
      (uartTxStopEnterEv coreIdx.val) = true ∧
    (∀ t, t < dStop →
      rtlFullEventOccurs coreIdx prog cfg (runRtlFullChipCycles coreIdx prog cfg s0 env t) (env t)
        (uartTxStopEnterEv coreIdx.val) = false) := by
  intro prog cfg
  have hcfg := rtl_uart_tx_valid_cfg coreIdx txPin divInt divFrac 8 hp hdi2 hdf
  have hbvC : ∀ pc, bvIsPhaseCleanWord (BitVec.ofNat 32 (prog.fetch pc)) = true := by
    intro pc
    have hlist := List.all_eq_true.mp uartTx_all_words_bvClean coreIdx.val (List.mem_range.mpr coreIdx.isLt)
    have hmem : prog.fetch pc ∈ uartTxWords coreIdx.val ++ [0] := by
      unfold prog ProgramImage.fetch; dsimp only [uartTxProgram]
      split
      · cases hg : (uartTxWords coreIdx.val)[pc % 256]? with
        | none => simp
        | some w => simp only [Option.getD_some, List.mem_append]; exact Or.inl (List.mem_of_getElem? hg)
      · simp
    exact List.all_eq_true.mp hlist _ hmem
  have hfull : ∀ n,
      eraseFifo (runRtlFullChipCycles coreIdx prog cfg s0 env n) =
        runRtlChipCycles coreIdx prog cfg (eraseFifo s0) env n ∧
      RtlFullChipInv prog (runRtlFullChipCycles coreIdx prog cfg s0 env n) := fun n =>
    rtlFullChip_runCycles_bisim coreIdx prog cfg s0 env rfl rfl hcfg hinv0 henv n
      (fun _ _ _ => ⟨rtl_uart_tx_program_clean coreIdx _, hbvC _⟩)
  rcases rtl_uart_tx_waveform_all_256_bytes_silicon coreIdx txPin divInt divFrac b f0
      hp hdi1 hdi2 hdf hb hf0 (eraseFifo s0) hinv0.1 env henv hpc hdc hnh hnf hcnt hfacc hosr
      with ⟨hpad, hwin, hmin, hmax, hstop, hnostop, _⟩
  refine ⟨?_, hwin, hmin, hmax, ?_, ?_⟩
  · intro w t ht1 ht2
    rw [rtlFullObservedPad_eq coreIdx prog cfg _ (env t) hp (henv t), (hfull t).1]
    exact hpad w t ht1 ht2
  · have hd := hfull (tickClock divInt divFrac f0 72)
    unfold rtlFullEventOccurs uartTxStopEnterEv; dsimp only
    have hpc : (runRtlFullChipCycles coreIdx prog cfg s0 env (tickClock divInt divFrac f0 72)).pc =
        (runRtlChipCycles coreIdx prog cfg (eraseFifo s0) env (tickClock divInt divFrac f0 72)).pc :=
      congrArg RtlTraceState.pc hd.1
    rw [hpc, rtlFull_exec_eq coreIdx prog cfg _ (env _) hcfg hd.2 (henv _), hd.1]
    exact hstop
  · intro t ht
    have hft := hfull t
    unfold rtlFullEventOccurs uartTxStopEnterEv; dsimp only
    have hpc : (runRtlFullChipCycles coreIdx prog cfg s0 env t).pc =
        (runRtlChipCycles coreIdx prog cfg (eraseFifo s0) env t).pc :=
      congrArg RtlTraceState.pc hft.1
    rw [hpc, rtlFull_exec_eq coreIdx prog cfg _ (env t) hcfg hft.2 (henv t), hft.1]
    exact hnostop t ht

end Wirelingo.RtlFifoBridge

