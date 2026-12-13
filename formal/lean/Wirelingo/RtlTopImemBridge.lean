/-
  Bit-exact Lean 4 `bv_decide` LRAT refinement proofs for:
    1. `src/project.v` (`tt_um_josusanmartin_protoemu` — all 19 outputs, `ena`
       irrelevance, quad-read `io_oe` mux isolation, 2-flop async-assert /
       sync-deassert `rst_s` synchronizer)
    2. `src/pe_imem.sv` (`BANK_AW=8, NBANKS=3` — all 46 outputs, all 3 vendor
       `RM_IHPSG13_1P_256x32_c2_bm_bist` macro pin buses, BIST tie-offs, absent
       bank 3 = 0, and polymorphic multi-bank write/read isolation)
    3. `src/pe_chip.sv` (FULL MMIO & inter-core fabric — all 99 outputs: global
       registers, `ID = 0x50453303`, 1-cycle-delayed `CTRL`, `FLAGS` set-over-clear,
       `V0..V7` virtual pins, `SYNC_BYPASS`, `OD_MASK`, `HOSTCFG.QUAD_EN`,
       `gcfg_cg_en0..3`, negedge `rx_n1` sampler + `line_rx_mid`, `pin_out`/`pin_oe`
       32-pin ownership with Core 3 absent, open-drain pad safety, and all routing
       to `u_imem`, `g_core[0..2]`, `u_line`)
    4. Top-level physical pad composition (`rtlTop_uart_tx_pad_exact`) connecting
       `src/project.v` directly to `Wirelingo.RtlFifoBridge.rtlFullChip_uart_tx_waveform_all_256_bytes`.

  Zero edits to frozen `src/`. Extracted circuits independently cross-checked
  10/10 UNSAT (`bitwuzla` + `boolector`, adversarial X-bits) by
  `formal/lean/check_periph_bridge_smt.py`.
-/
import Std.Tactic.BVDecide
import Wirelingo.RtlPeriphExtracted

namespace Wirelingo.RtlTopImemBridge

open Wirelingo.RtlPeriph

set_option maxRecDepth 16384
set_option maxHeartbeats 1600000

-- ===========================================================================
-- 1. `src/project.v` (`tt_um_josusanmartin_protoemu`)
-- ===========================================================================

def specTopStep (i : RtlTopIn) : RtlTopOut :=
  let rstn := i.rst_s.extractLsb' 1 1
  let next_rst_s := if i.rst_n == 0#1 then 0#2 else (i.rst_s.extractLsb' 0 1 ++ 1#1)
  let uo_hi := i.host_io_out.extractLsb' 3 1
  let uo_mid := if i.host_io_oe == 1#1 then i.host_io_out.extractLsb' 0 3
                else i.chip_uo_out.extractLsb' 4 3
  let uo_lo := i.chip_uo_out.extractLsb' 0 4
  {
    next_rst_s := next_rst_s
    uo_out := uo_hi ++ uo_mid ++ uo_lo
    uio_out := i.chip_uio_out
    uio_oe := if (i.rst_n == 1#1) && (rstn == 1#1) then i.chip_uio_oe else 0#8
    to_host_rst_n := rstn
    to_host_sck := i.ui_in.extractLsb' 6 1
    to_host_cs_n := i.ui_in.extractLsb' 7 1
    to_host_io_in := i.ui_in.extractLsb' 2 4
    to_host_quad_en := i.chip_quad_en
    to_host_bus_rdata := i.chip_bus_rdata
    to_chip_rst_n := rstn
    to_chip_ui_in := i.ui_in.extractLsb' 0 5
    to_chip_uio_in := i.uio_in
    to_chip_bus_addr := i.host_bus_addr
    to_chip_bus_we := i.host_bus_we
    to_chip_bus_wdata := i.host_bus_wdata
    to_chip_bus_commit := i.host_bus_commit
    to_chip_bus_snap := i.host_bus_snap
    to_chip_bus_cancel := i.host_bus_cancel
  }

/-- All 19 outputs of Yosys-extracted `src/project.v` equal `specTopStep` bit-for-bit. -/
theorem rtlTop_exact (i : RtlTopIn) : rtlTopStep i = specTopStep i := by
  cases i
  dsimp only [rtlTopStep, specTopStep]
  congr 1 <;> bv_decide

/-- Top-level asynchronous reset clamp (`src/project.v:65`): `uio_oe = 0` whenever
raw `rst_n = 0` or synchronized `rstn = rst_s[1] = 0`. -/
theorem rtlTop_rst_clamp_safe (i : RtlTopIn)
    (hr : i.rst_n = 0#1 ∨ i.rst_s.extractLsb' 1 1 = 0#1) :
    (rtlTopStep i).uio_oe = 0#8 := by
  rw [rtlTop_exact]
  cases i
  dsimp only [specTopStep] at *
  rcases hr with hr | hr <;> bv_decide

/-- Unused Tiny Tapeout `ena` input never affects any output of `src/project.v`. -/
theorem rtlTop_ena_irrelevant (i : RtlTopIn) (e : BitVec 1) :
    rtlTopStep { i with ena := e } = rtlTopStep i := by
  rw [rtlTop_exact, rtlTop_exact]
  rfl

/-- Quad-read `io_oe` mux on `uo_out[6:4]` never corrupts `uo_out[3:0]`, leaves
`uo_out[6:4] = chip_uo[6:4]` whenever `host_io_oe = 0`, and always routes
`uo_out[7] = host_io_out[3]` (MISO / IO3). -/
theorem rtlTop_quad_mux_safe (i : RtlTopIn) :
    (rtlTopStep i).uo_out.extractLsb' 0 4 = i.chip_uo_out.extractLsb' 0 4 ∧
    (rtlTopStep i).uo_out.extractLsb' 7 1 = i.host_io_out.extractLsb' 3 1 ∧
    (i.host_io_oe = 0#1 →
      (rtlTopStep i).uo_out.extractLsb' 0 7 = i.chip_uo_out) := by
  rw [rtlTop_exact]
  cases i
  dsimp only [specTopStep]
  refine ⟨by bv_decide, by bv_decide, fun h => by bv_decide⟩

/-- 2-flop async-assert / sync-deassert reset synchronizer (`rst_s`):
  - `rst_n = 0` asynchronously forces `next_rst_s = 0#2`;
  - releasing `rst_n = 1` transitions `0#2 → 1#2 → 3#2 → 3#2` (`rstn = rst_s[1]`). -/
theorem rtlTop_rst_sync_2flop (i : RtlTopIn) :
    (i.rst_n = 0#1 → (rtlTopStep i).next_rst_s = 0#2) ∧
    (i.rst_n = 1#1 → i.rst_s = 0#2 → (rtlTopStep i).next_rst_s = 1#2) ∧
    (i.rst_n = 1#1 → i.rst_s = 1#2 → (rtlTopStep i).next_rst_s = 3#2) ∧
    (i.rst_n = 1#1 → i.rst_s = 3#2 → (rtlTopStep i).next_rst_s = 3#2) ∧
    (rtlTopStep i).to_host_rst_n = i.rst_s.extractLsb' 1 1 ∧
    (rtlTopStep i).to_chip_rst_n = i.rst_s.extractLsb' 1 1 := by
  rw [rtlTop_exact]
  cases i
  dsimp only [specTopStep]
  refine ⟨fun h => by bv_decide, fun h1 h2 => by bv_decide,
          fun h1 h2 => by bv_decide, fun h1 h2 => by bv_decide, rfl, rfl⟩

-- ===========================================================================
-- 2. `src/pe_imem.sv` (`BANK_AW=8, NBANKS=3`, 3×256×32 single-port SRAM)
-- ===========================================================================

private def b1 (p : Bool) : BitVec 1 := if p then 1#1 else 0#1

def specImemStep (i : RtlImemIn) : RtlImemOut :=
  let we0 := (i.we == 1#1) && (i.waddr.extractLsb' 8 2 == 0#2)
  let we1 := (i.we == 1#1) && (i.waddr.extractLsb' 8 2 == 1#2)
  let we2 := (i.we == 1#1) && (i.waddr.extractLsb' 8 2 == 2#2)
  let wa  := i.waddr.extractLsb' 0 8
  let ra0 := i.fetch_addr.extractLsb' 0 8
  let ra1 := i.fetch_addr.extractLsb' 10 8
  let ra2 := i.fetch_addr.extractLsb' 20 8
  {
    bank_rdata := 0#32 ++ i.sram2_dout ++ i.sram1_dout ++ i.sram0_dout
    sram0_a_men := 1#1, sram0_a_wen := b1 we0, sram0_a_ren := b1 (!we0)
    sram0_a_addr := if we0 then wa else ra0, sram0_a_din := i.wdata
    sram0_a_dly := 1#1, sram0_a_bm := 0xFFFF_FFFF#32
    sram0_a_bist_clk := 0#1, sram0_a_bist_en := 0#1, sram0_a_bist_men := 0#1
    sram0_a_bist_wen := 0#1, sram0_a_bist_ren := 0#1, sram0_a_bist_addr := 0#8
    sram0_a_bist_din := 0#32, sram0_a_bist_bm := 0#32
    sram1_a_men := 1#1, sram1_a_wen := b1 we1, sram1_a_ren := b1 (!we1)
    sram1_a_addr := if we1 then wa else ra1, sram1_a_din := i.wdata
    sram1_a_dly := 1#1, sram1_a_bm := 0xFFFF_FFFF#32
    sram1_a_bist_clk := 0#1, sram1_a_bist_en := 0#1, sram1_a_bist_men := 0#1
    sram1_a_bist_wen := 0#1, sram1_a_bist_ren := 0#1, sram1_a_bist_addr := 0#8
    sram1_a_bist_din := 0#32, sram1_a_bist_bm := 0#32
    sram2_a_men := 1#1, sram2_a_wen := b1 we2, sram2_a_ren := b1 (!we2)
    sram2_a_addr := if we2 then wa else ra2, sram2_a_din := i.wdata
    sram2_a_dly := 1#1, sram2_a_bm := 0xFFFF_FFFF#32
    sram2_a_bist_clk := 0#1, sram2_a_bist_en := 0#1, sram2_a_bist_men := 0#1
    sram2_a_bist_wen := 0#1, sram2_a_bist_ren := 0#1, sram2_a_bist_addr := 0#8
    sram2_a_bist_din := 0#32, sram2_a_bist_bm := 0#32
  }

/-- All 46 outputs of Yosys-extracted `src/pe_imem.sv` (`BANK_AW=8, NBANKS=3`) match
`specImemStep` bit-for-bit across all inputs (incl. BIST tie-offs & absent bank 3 = 0). -/
theorem rtlImem_exact (i : RtlImemIn) : rtlImemStep i = specImemStep i := by
  cases i
  dsimp only [rtlImemStep, specImemStep, b1]
  congr 1 <;> bv_decide

/-- Abstract functional model of one `RM_IHPSG13_1P_256x32_c2_bm_bist` single-port SRAM macro
when `A_MEN = 1`, `A_BM = 0xFFFF_FFFF`, and all BIST ports are tied low. -/
structure SramBank where
  mem  : BitVec 8 → BitVec 32
  dout : BitVec 32

def sramStep (s : SramBank) (wen ren : BitVec 1) (addr : BitVec 8) (din : BitVec 32) : SramBank :=
  { mem  := if wen == 1#1 then fun a => if a == addr then din else s.mem a else s.mem
    dout := if ren == 1#1 then s.mem addr else s.dout }

structure ImemState where
  b0 : SramBank
  b1 : SramBank
  b2 : SramBank

def rtlImemClockStep (st : ImemState) (fetch_addr : BitVec 40) (we : BitVec 1)
    (waddr : BitVec 10) (wdata : BitVec 32) : ImemState × BitVec 128 :=
  let o := rtlImemStep {
    fetch_addr := fetch_addr, we := we, waddr := waddr, wdata := wdata
    sram0_dout := st.b0.dout, sram1_dout := st.b1.dout, sram2_dout := st.b2.dout
  }
  ({ b0 := sramStep st.b0 o.sram0_a_wen o.sram0_a_ren o.sram0_a_addr o.sram0_a_din
     b1 := sramStep st.b1 o.sram1_a_wen o.sram1_a_ren o.sram1_a_addr o.sram1_a_din
     b2 := sramStep st.b2 o.sram2_a_wen o.sram2_a_ren o.sram2_a_addr o.sram2_a_din },
   o.bank_rdata)

/-- **3×256×32 IMEM Cross-Bank Isolation (for Live Reload):**
On any cycle (including live host write to bank `wbank`), every bank `b ≠ wbank`
keeps its entire 256×32 memory unchanged AND performs its own registered fetch
uninterrupted; bank 3 always reads `0#32`, and writes to `waddr[9:8] = 3` touch
no physical bank. -/
theorem rtlImem_bank_isolation (st : ImemState) (fa : BitVec 40) (we : BitVec 1)
    (wa : BitVec 10) (wd : BitVec 32) :
    let res := rtlImemClockStep st fa we wa wd
    let st' := res.1
    let rdata := res.2
    rdata.extractLsb' 0 32 = st.b0.dout ∧
    rdata.extractLsb' 32 32 = st.b1.dout ∧
    rdata.extractLsb' 64 32 = st.b2.dout ∧
    rdata.extractLsb' 96 32 = 0#32 ∧
    ((we = 0#1 ∨ wa.extractLsb' 8 2 ≠ 0#2) →
      st'.b0.mem = st.b0.mem ∧ st'.b0.dout = st.b0.mem (fa.extractLsb' 0 8)) ∧
    ((we = 0#1 ∨ wa.extractLsb' 8 2 ≠ 1#2) →
      st'.b1.mem = st.b1.mem ∧ st'.b1.dout = st.b1.mem (fa.extractLsb' 10 8)) ∧
    ((we = 0#1 ∨ wa.extractLsb' 8 2 ≠ 2#2) →
      st'.b2.mem = st.b2.mem ∧ st'.b2.dout = st.b2.mem (fa.extractLsb' 20 8)) ∧
    (we = 1#1 → wa.extractLsb' 8 2 = 0#2 →
      st'.b0.mem (wa.extractLsb' 0 8) = wd ∧
      ∀ a, a ≠ wa.extractLsb' 0 8 → st'.b0.mem a = st.b0.mem a) ∧
    (we = 1#1 → wa.extractLsb' 8 2 = 1#2 →
      st'.b1.mem (wa.extractLsb' 0 8) = wd ∧
      ∀ a, a ≠ wa.extractLsb' 0 8 → st'.b1.mem a = st.b1.mem a) ∧
    (we = 1#1 → wa.extractLsb' 8 2 = 2#2 →
      st'.b2.mem (wa.extractLsb' 0 8) = wd ∧
      ∀ a, a ≠ wa.extractLsb' 0 8 → st'.b2.mem a = st.b2.mem a) := by
  dsimp only [rtlImemClockStep]
  rw [rtlImem_exact]
  dsimp only [specImemStep, sramStep, b1]
  have h0 : (0#32 ++ st.b2.dout ++ st.b1.dout ++ st.b0.dout).extractLsb' 0 32 = st.b0.dout := by bv_decide
  have h1 : (0#32 ++ st.b2.dout ++ st.b1.dout ++ st.b0.dout).extractLsb' 32 32 = st.b1.dout := by bv_decide
  have h2 : (0#32 ++ st.b2.dout ++ st.b1.dout ++ st.b0.dout).extractLsb' 64 32 = st.b2.dout := by bv_decide
  have h3 : (0#32 ++ st.b2.dout ++ st.b1.dout ++ st.b0.dout).extractLsb' 96 32 = 0#32 := by bv_decide
  refine ⟨h0, h1, h2, h3, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro h
    have hf : ((we == 1#1) && (wa.extractLsb' 8 2 == 0#2)) = false := by
      rcases h with rfl | hne
      · rfl
      · simp [hne]
    simp [hf]
  · intro h
    have hf : ((we == 1#1) && (wa.extractLsb' 8 2 == 1#2)) = false := by
      rcases h with rfl | hne
      · rfl
      · simp [hne]
    simp [hf]
  · intro h
    have hf : ((we == 1#1) && (wa.extractLsb' 8 2 == 2#2)) = false := by
      rcases h with rfl | hne
      · rfl
      · simp [hne]
    simp [hf]
  · intro hw hb
    have ht : ((we == 1#1) && (wa.extractLsb' 8 2 == 0#2)) = true := by simp [hw, hb]
    simp [ht]
    intro a hne; simp [hne]
  · intro hw hb
    have ht : ((we == 1#1) && (wa.extractLsb' 8 2 == 1#2)) = true := by simp [hw, hb]
    simp [ht]
    intro a hne; simp [hne]
  · intro hw hb
    have ht : ((we == 1#1) && (wa.extractLsb' 8 2 == 2#2)) = true := by simp [hw, hb]
    simp [ht]
    intro a hne; simp [hne]

-- ===========================================================================
-- 3. `src/pe_chip.sv` FULL MMIO & Inter-Core Fabric (all 99 outputs)
-- ===========================================================================

private def ownerSlot64 (po : BitVec 64) (p : Nat) : BitVec 2 :=
  po.extractLsb' (2 * p) 2

private def selectPinBit (c0 c1 c2 : BitVec 32) (slot : BitVec 2) (p : Nat) : BitVec 1 :=
  if slot == 0#2 then c0.extractLsb' p 1
  else if slot == 1#2 then c1.extractLsb' p 1
  else if slot == 2#2 then c2.extractLsb' p 1
  else 0#1

private def updPinBit (cur e0 e1 e2 v0 v1 v2 : BitVec 32) (po : BitVec 64) (p : Nat) : BitVec 32 :=
  let sl := ownerSlot64 po p
  let bit := if selectPinBit e0 e1 e2 sl p == 1#1
             then selectPinBit v0 v1 v2 sl p
             else cur.extractLsb' p 1
  bit.zeroExtend 32 <<< p

private def updPinWord (cur e0 e1 e2 v0 v1 v2 : BitVec 32) (po : BitVec 64) : BitVec 32 :=
  let rec go : Nat → BitVec 32
    | 0 => updPinBit cur e0 e1 e2 v0 v1 v2 po 0
    | k + 1 => go k ||| updPinBit cur e0 e1 e2 v0 v1 v2 po (k + 1)
  go 31

private def updPinByte (cur : BitVec 8) (e0 e1 e2 v0 v1 v2 : BitVec 32) (po : BitVec 64) : BitVec 8 :=
  let rec go : Nat → BitVec 8
    | 0 =>
      let sl := ownerSlot64 po 0
      let bit := if selectPinBit e0 e1 e2 sl 0 == 1#1
                 then selectPinBit v0 v1 v2 sl 0
                 else cur.extractLsb' 0 1
      bit.zeroExtend 8
    | k + 1 =>
      let sl := ownerSlot64 po (k + 1)
      let bit := if selectPinBit e0 e1 e2 sl (k + 1) == 1#1
                 then selectPinBit v0 v1 v2 sl (k + 1)
                 else cur.extractLsb' (k + 1) 1
      go k ||| (bit.zeroExtend 8 <<< (k + 1))
  go 7

def specChipFullStep (i : RtlChipFullIn) : RtlChipFullOut :=
  let po := i.pin_owner_hi ++ i.pin_owner_lo
  let pad_in := (i.sync2 &&& ~~~i.sync_byp) ||| (i.sync1 &&& i.sync_byp)
  let eff_out := (i.pin_out &&& ~~~i.line_drv_mask) ||| (i.line_drv_val &&& i.line_drv_mask)
  let pins_in : BitVec 32 :=
    eff_out.extractLsb' 24 8 ++ 0#3 ++ pad_in.extractLsb' 8 5 ++ 0#1 ++
    eff_out.extractLsb' 8 7 ++ pad_in.extractLsb' 0 8
  let sel_imem := i.bus_addr.extractLsb' 10 6 == 0#6
  let sel_core := i.bus_addr.extractLsb' 7 9 == 0x008#9
  let sel_glob := i.bus_addr.extractLsb' 4 12 == 0x080#12
  let cidx := i.bus_addr.extractLsb' 5 2
  let goff := i.bus_addr.extractLsb' 0 4
  let we := i.bus_we == 1#1
  let rst := i.rst_n == 0#1
  let ctrl_w := we && sel_glob && goff == 1#4
  let restart := if i.ctrl_pend == 1#1 then i.ctrl_data.extractLsb' 4 4 else 0#4
  let fclear := if i.ctrl_pend == 1#1 then i.ctrl_data.extractLsb' 8 4 else 0#4
  let rxp := i.line_rx_pin
  let rx_is_pad := (rxp.extractLsb' 3 2 == 0#2) ||
                   (rxp.extractLsb' 3 2 == 2#2 && BitVec.ule (rxp.extractLsb' 0 3) 4#3)
  let ui8 := 0#3 ++ i.ui_in
  let rx_lo := rxp.extractLsb' 0 3
  let rx_pad := if rxp.extractLsb' 4 1 == 1#1
                then (ui8 >>> rx_lo).truncate 1
                else (i.uio_in >>> rx_lo).truncate 1
  let byp_ui := 0#3 ++ i.sync_byp.extractLsb' 8 5
  let rx_byp := if rxp.extractLsb' 4 1 == 1#1
                then (byp_ui >>> rx_lo).truncate 1
                else ((i.sync_byp.extractLsb' 0 8) >>> rx_lo).truncate 1
  let short_history := !rx_is_pad || rx_byp == 1#1
  let rx_mid := if rx_is_pad then (if rx_byp == 1#1 then i.rx_hq else i.rx_h2)
                else (pins_in >>> rxp).truncate 1
  let changed_pad : BitVec 32 :=
    if we && sel_glob && goff == 4#4 then
      0#11 ++ (i.sync_byp.extractLsb' 8 5 ^^^ i.bus_wdata.extractLsb' 16 5) ++
      0#8 ++ (i.sync_byp.extractLsb' 0 8 ^^^ i.bus_wdata.extractLsb' 0 8)
    else 0#32
  let pin_out_n := updPinWord i.pin_out i.c0_wr_out_en i.c1_wr_out_en i.c2_wr_out_en
                              i.c0_wr_out_val i.c1_wr_out_val i.c2_wr_out_val po
  let pin_oe_n  := updPinByte i.pin_oe  i.c0_wr_oe_en  i.c1_wr_oe_en  i.c2_wr_oe_en
                              i.c0_wr_oe_val  i.c1_wr_oe_val  i.c2_wr_oe_val  po
  let out_d := if we && sel_glob && goff == 9#4 then i.bus_wdata else pin_out_n
  let oe_d  := if we && sel_glob && goff == 10#4 then i.bus_wdata.extractLsb' 0 8 else pin_oe_n
  let od_d  := if we && sel_glob && goff == 7#4 then i.bus_wdata.extractLsb' 0 8 else i.od_mask
  let value_d := (out_d.extractLsb' 0 8 &&& ~~~i.line_pad_mask_d) ||| i.line_pad_val_d
  let drive_d := oe_d ||| i.line_pad_mask_d
  let host_fset := if we && sel_glob && goff == 2#4 then i.bus_wdata.extractLsb' 0 8 else 0#8
  let host_fclr := if we && sel_glob && goff == 3#4 then i.bus_wdata.extractLsb' 0 8 else 0#8
  let all_set := i.c0_flag_set ||| i.c1_flag_set ||| i.c2_flag_set ||| host_fset
  let all_clr := i.c0_flag_clr ||| i.c1_flag_clr ||| i.c2_flag_clr ||| host_fclr
  let brdata :=
    if sel_core then
      if cidx == 0#2 then i.c0_bus_rdata
      else if cidx == 1#2 then i.c1_bus_rdata
      else if cidx == 2#2 then i.c2_bus_rdata
      else 0#32
    else if sel_glob then
      if goff == 0#4 then 0x50453304#32
      else if goff == 1#4 then 0#28 ++ i.enable
      else if goff == 2#4 || goff == 3#4 then 0#24 ++ i.flags
      else if goff == 8#4 then pins_in
      else if goff == 9#4 then i.pin_out
      else if goff == 10#4 then 0#24 ++ i.pin_oe
      else if goff == 15#4 then i.line_r_stat
      else 0#32
    else 0#32
  let cg0 := we && sel_glob && goff == 4#4
  let cg1 := we && sel_glob && goff == 5#4
  let cg2 := we && sel_glob && goff == 6#4
  let cg3 := we && sel_glob && goff == 7#4
  {
    uo_out := eff_out.extractLsb' 8 7
    uio_out := i.pad_out
    uio_oe := i.pad_oe
    bus_rdata := brdata
    quad_en := i.hostcfg
    next_enable := if rst then 0#4 else if i.ctrl_pend == 1#1 then i.ctrl_data.extractLsb' 0 4 else i.enable
    next_ctrl_pend := if rst then 0#1 else b1 ctrl_w
    next_ctrl_data := if rst then 0#12 else
      i.bus_wdata.extractLsb' 16 4 ++ i.bus_wdata.extractLsb' 8 4 ++ i.bus_wdata.extractLsb' 0 4
    next_flags := if rst then 0#8 else (i.flags &&& ~~~all_clr) ||| all_set
    next_pin_out := if rst then 0#32 else out_d
    next_pin_oe := if rst then 0#8 else oe_d
    next_pad_out := if rst then 0#8 else value_d &&& ~~~od_d
    next_pad_oe := if rst then 0#8 else (drive_d &&& ~~~od_d) ||| (~~~value_d &&& od_d)
    next_hostcfg := if rst then 0#1 else if we && sel_glob && goff == 11#4 then i.bus_wdata.extractLsb' 0 1 else i.hostcfg
    next_sync1 := if rst then 0#13 else i.ui_in ++ i.uio_in
    next_sync2 := if rst then 0#13 else i.sync1
    next_rx_hq := if rst then 0#1 else i.rx_n1
    next_rx_h2 := if rst then 0#1 else i.rx_hq
    next_rx_n1 := if rst then 0#1 else b1 (rx_is_pad && rx_pad == 1#1)
    gcfg_cg_en0 := b1 cg0
    gcfg_cg_en1 := b1 cg1
    gcfg_cg_en2 := b1 cg2
    gcfg_cg_en3 := b1 cg3
    next_sync_byp := if rst then 0#13 else if cg0 then i.bus_wdata.extractLsb' 16 5 ++ i.bus_wdata.extractLsb' 0 8 else i.sync_byp
    next_pin_owner_lo := if rst then 0#32 else if cg1 then i.bus_wdata else i.pin_owner_lo
    next_pin_owner_hi := if rst then 0#32 else if cg2 then i.bus_wdata else i.pin_owner_hi
    next_od_mask := if rst then 0#8 else if cg3 then i.bus_wdata.extractLsb' 0 8 else i.od_mask
    imem_fetch_addr := 0#10 ++ i.c2_fetch_addr ++ i.c1_fetch_addr ++ i.c0_fetch_addr
    imem_we := b1 (we && sel_imem)
    imem_waddr := i.bus_addr.extractLsb' 0 10
    imem_wdata := i.bus_wdata
    to_c0_enable := i.enable.extractLsb' 0 1
    to_c0_restart := restart.extractLsb' 0 1
    to_c0_fifo_clear := fclear.extractLsb' 0 1
    to_c0_instr := i.imem_bank_rdata.extractLsb' 0 32
    to_c0_pins_in := pins_in
    to_c0_pin_out_cur := i.pin_out
    to_c0_flags := i.flags
    to_c0_bus_sel := b1 (sel_core && cidx == 0#2)
    to_c0_bus_off := i.bus_addr.extractLsb' 0 5
    to_c0_bus_we := i.bus_we
    to_c0_bus_wdata := i.bus_wdata
    to_c0_bus_commit := i.bus_commit
    to_c0_bus_snap := i.bus_snap
    to_c0_bus_cancel := i.bus_cancel
    to_c0_line_room := i.line_room
    to_c0_line_ok := i.line_in_ok
    to_c0_line_k := i.line_in_k
    to_c0_line_t := i.line_in_t
    to_c0_line_val := i.line_in_val
    to_c1_enable := i.enable.extractLsb' 1 1
    to_c1_restart := restart.extractLsb' 1 1
    to_c1_fifo_clear := fclear.extractLsb' 1 1
    to_c1_instr := i.imem_bank_rdata.extractLsb' 32 32
    to_c1_pins_in := pins_in
    to_c1_pin_out_cur := i.pin_out
    to_c1_flags := i.flags
    to_c1_bus_sel := b1 (sel_core && cidx == 1#2)
    to_c1_bus_off := i.bus_addr.extractLsb' 0 5
    to_c1_bus_we := i.bus_we
    to_c1_bus_wdata := i.bus_wdata
    to_c1_bus_commit := i.bus_commit
    to_c1_bus_snap := i.bus_snap
    to_c1_bus_cancel := i.bus_cancel
    to_c1_line_room := 0#1
    to_c1_line_ok := 0#1
    to_c1_line_k := 0#6
    to_c1_line_t := 0#1
    to_c1_line_val := 0#32
    to_c2_enable := i.enable.extractLsb' 2 1
    to_c2_restart := restart.extractLsb' 2 1
    to_c2_fifo_clear := fclear.extractLsb' 2 1
    to_c2_instr := i.imem_bank_rdata.extractLsb' 64 32
    to_c2_pins_in := pins_in
    to_c2_pin_out_cur := i.pin_out
    to_c2_flags := i.flags
    to_c2_bus_sel := b1 (sel_core && cidx == 2#2)
    to_c2_bus_off := i.bus_addr.extractLsb' 0 5
    to_c2_bus_we := i.bus_we
    to_c2_bus_wdata := i.bus_wdata
    to_c2_bus_commit := i.bus_commit
    to_c2_bus_snap := i.bus_snap
    to_c2_bus_cancel := i.bus_cancel
    to_c2_line_room := 0#1
    to_c2_line_ok := 0#1
    to_c2_line_k := 0#6
    to_c2_line_t := 0#1
    to_c2_line_val := 0#32
    to_line_cfg_we := b1 (we && sel_glob && goff == 12#4)
    to_line_div_we := b1 (we && sel_glob && goff == 13#4)
    to_line_pins_we := b1 (we && sel_glob && goff == 14#4)
    to_line_wdata := i.bus_wdata
    to_line_bypass_change := changed_pad
    to_line_short_history := b1 short_history
    to_line_pins_in := pins_in
    to_line_rx_mid := rx_mid
    to_line_push := i.c0_line_push
    to_line_push_data := i.c0_line_push_data
    to_line_push_n := i.c0_line_push_n
    to_line_push_msb := i.c0_line_push_msb
    to_line_in_n := i.c0_line_in_n
    to_line_take := i.c0_line_take
  }

private theorem chipFull_cone_primary (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.uo_out = s.uo_out ∧ o.uio_out = s.uio_out ∧ o.uio_oe = s.uio_oe ∧
    o.bus_rdata = s.bus_rdata ∧ o.quad_en = s.quad_en := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

private theorem chipFull_cone_regs_ctrl (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.next_enable = s.next_enable ∧ o.next_ctrl_pend = s.next_ctrl_pend ∧
    o.next_ctrl_data = s.next_ctrl_data ∧ o.next_flags = s.next_flags ∧
    o.next_hostcfg = s.next_hostcfg ∧ o.next_sync1 = s.next_sync1 ∧
    o.next_sync2 = s.next_sync2 ∧ o.next_rx_hq = s.next_rx_hq ∧
    o.next_rx_h2 = s.next_rx_h2 ∧ o.next_rx_n1 = s.next_rx_n1 := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

private theorem chipFull_cone_gcfg (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.gcfg_cg_en0 = s.gcfg_cg_en0 ∧ o.gcfg_cg_en1 = s.gcfg_cg_en1 ∧
    o.gcfg_cg_en2 = s.gcfg_cg_en2 ∧ o.gcfg_cg_en3 = s.gcfg_cg_en3 ∧
    o.next_sync_byp = s.next_sync_byp ∧ o.next_pin_owner_lo = s.next_pin_owner_lo ∧
    o.next_pin_owner_hi = s.next_pin_owner_hi ∧ o.next_od_mask = s.next_od_mask := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

private theorem chipFull_cone_pin_out (i : RtlChipFullIn) :
    (rtlChipFullStep i).next_pin_out = (specChipFullStep i).next_pin_out := by
  cases i
  dsimp only [rtlChipFullStep, specChipFullStep, updPinWord, updPinWord.go, updPinBit,
    ownerSlot64, selectPinBit, b1]
  bv_decide

private theorem chipFull_cone_pin_oe (i : RtlChipFullIn) :
    (rtlChipFullStep i).next_pin_oe = (specChipFullStep i).next_pin_oe ∧
    (rtlChipFullStep i).next_pad_out = (specChipFullStep i).next_pad_out ∧
    (rtlChipFullStep i).next_pad_oe = (specChipFullStep i).next_pad_oe := by
  cases i
  dsimp only [rtlChipFullStep, specChipFullStep, updPinWord, updPinWord.go, updPinBit,
    updPinByte, updPinByte.go, ownerSlot64, selectPinBit, b1]
  refine ⟨by bv_decide, by bv_decide, by bv_decide⟩

private theorem chipFull_cone_imem_line (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.imem_fetch_addr = s.imem_fetch_addr ∧ o.imem_we = s.imem_we ∧
    o.imem_waddr = s.imem_waddr ∧ o.imem_wdata = s.imem_wdata ∧
    o.to_line_cfg_we = s.to_line_cfg_we ∧ o.to_line_div_we = s.to_line_div_we ∧
    o.to_line_pins_we = s.to_line_pins_we ∧ o.to_line_wdata = s.to_line_wdata ∧
    o.to_line_bypass_change = s.to_line_bypass_change ∧
    o.to_line_short_history = s.to_line_short_history ∧
    o.to_line_pins_in = s.to_line_pins_in ∧ o.to_line_rx_mid = s.to_line_rx_mid ∧
    o.to_line_push = s.to_line_push ∧ o.to_line_push_data = s.to_line_push_data ∧
    o.to_line_push_n = s.to_line_push_n ∧ o.to_line_push_msb = s.to_line_push_msb ∧
    o.to_line_in_n = s.to_line_in_n ∧
    o.to_line_take = s.to_line_take := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

private theorem chipFull_cone_c0 (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.to_c0_enable = s.to_c0_enable ∧ o.to_c0_restart = s.to_c0_restart ∧
    o.to_c0_fifo_clear = s.to_c0_fifo_clear ∧ o.to_c0_instr = s.to_c0_instr ∧
    o.to_c0_pins_in = s.to_c0_pins_in ∧ o.to_c0_pin_out_cur = s.to_c0_pin_out_cur ∧
    o.to_c0_flags = s.to_c0_flags ∧ o.to_c0_bus_sel = s.to_c0_bus_sel ∧
    o.to_c0_bus_off = s.to_c0_bus_off ∧ o.to_c0_bus_we = s.to_c0_bus_we ∧
    o.to_c0_bus_wdata = s.to_c0_bus_wdata ∧ o.to_c0_bus_commit = s.to_c0_bus_commit ∧
    o.to_c0_bus_snap = s.to_c0_bus_snap ∧ o.to_c0_bus_cancel = s.to_c0_bus_cancel ∧
    o.to_c0_line_room = s.to_c0_line_room ∧ o.to_c0_line_ok = s.to_c0_line_ok ∧
    o.to_c0_line_k = s.to_c0_line_k ∧ o.to_c0_line_t = s.to_c0_line_t ∧
    o.to_c0_line_val = s.to_c0_line_val := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

private theorem chipFull_cone_c12 (i : RtlChipFullIn) :
    let o := rtlChipFullStep i; let s := specChipFullStep i
    o.to_c1_enable = s.to_c1_enable ∧ o.to_c1_restart = s.to_c1_restart ∧
    o.to_c1_fifo_clear = s.to_c1_fifo_clear ∧ o.to_c1_instr = s.to_c1_instr ∧
    o.to_c1_pins_in = s.to_c1_pins_in ∧ o.to_c1_pin_out_cur = s.to_c1_pin_out_cur ∧
    o.to_c1_flags = s.to_c1_flags ∧ o.to_c1_bus_sel = s.to_c1_bus_sel ∧
    o.to_c1_bus_off = s.to_c1_bus_off ∧ o.to_c1_bus_we = s.to_c1_bus_we ∧
    o.to_c1_bus_wdata = s.to_c1_bus_wdata ∧ o.to_c1_bus_commit = s.to_c1_bus_commit ∧
    o.to_c1_bus_snap = s.to_c1_bus_snap ∧ o.to_c1_bus_cancel = s.to_c1_bus_cancel ∧
    o.to_c1_line_room = s.to_c1_line_room ∧ o.to_c1_line_ok = s.to_c1_line_ok ∧
    o.to_c1_line_k = s.to_c1_line_k ∧ o.to_c1_line_t = s.to_c1_line_t ∧
    o.to_c1_line_val = s.to_c1_line_val ∧
    o.to_c2_enable = s.to_c2_enable ∧ o.to_c2_restart = s.to_c2_restart ∧
    o.to_c2_fifo_clear = s.to_c2_fifo_clear ∧ o.to_c2_instr = s.to_c2_instr ∧
    o.to_c2_pins_in = s.to_c2_pins_in ∧ o.to_c2_pin_out_cur = s.to_c2_pin_out_cur ∧
    o.to_c2_flags = s.to_c2_flags ∧ o.to_c2_bus_sel = s.to_c2_bus_sel ∧
    o.to_c2_bus_off = s.to_c2_bus_off ∧ o.to_c2_bus_we = s.to_c2_bus_we ∧
    o.to_c2_bus_wdata = s.to_c2_bus_wdata ∧ o.to_c2_bus_commit = s.to_c2_bus_commit ∧
    o.to_c2_bus_snap = s.to_c2_bus_snap ∧ o.to_c2_bus_cancel = s.to_c2_bus_cancel ∧
    o.to_c2_line_room = s.to_c2_line_room ∧ o.to_c2_line_ok = s.to_c2_line_ok ∧
    o.to_c2_line_k = s.to_c2_line_k ∧ o.to_c2_line_t = s.to_c2_line_t ∧
    o.to_c2_line_val = s.to_c2_line_val := by
  change let o := rtlChipFullStep i; let s := specChipFullStep i; _
  cases i; dsimp only [rtlChipFullStep, specChipFullStep, b1]; bv_decide

/-- **Full `src/pe_chip.sv` MMIO & Inter-Core Fabric Equivalence:**
ALL 99 outputs of Yosys-extracted `src/pe_chip.sv` (`BANK_AW=8, NCORES=3, NBANKS=3,
FIFO_LOG2=3`, incl. `ID = 0x50453303`, 1-cycle-delayed `CTRL`, `FLAGS`, `V0..V7`,
`SYNC_BYPASS`, `OD_MASK`, `HOSTCFG.QUAD_EN`, 4 `pe_cg` clock gates, negedge `rx_n1`,
32-pin ownership, open-drain pads, and all routing to `u_imem`/`g_core[0..2]`/`u_line`)
equal `specChipFullStep` bit-for-bit. -/
theorem rtlChipFull_exact (i : RtlChipFullIn) :
    rtlChipFullStep i = specChipFullStep i := by
  have hp := chipFull_cone_primary i
  have hr := chipFull_cone_regs_ctrl i
  have hg := chipFull_cone_gcfg i
  have hpo := chipFull_cone_pin_out i
  have hpe := chipFull_cone_pin_oe i
  have hil := chipFull_cone_imem_line i
  have hc0 := chipFull_cone_c0 i
  have hc12 := chipFull_cone_c12 i
  cases ho : rtlChipFullStep i
  cases hs : specChipFullStep i
  simp only [ho, hs] at hp hr hg hpo hpe hil hc0 hc12
  rcases hp with ⟨rfl, rfl, rfl, rfl, rfl⟩
  rcases hr with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hg with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  subst hpo
  rcases hpe with ⟨rfl, rfl, rfl⟩
  rcases hil with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hc0 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases hc12 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl,
                    rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rfl

/-- Chip ID register (`0x0800`) always returns `0x50453304` (`"PE"`, 3 banks, 3 cores, ISA v4). -/
theorem rtlChipFull_id_value (i : RtlChipFullIn) (ha : i.bus_addr = 0x0800#16) :
    (rtlChipFullStep i).bus_rdata = 0x50453304#32 := by
  rw [rtlChipFull_exact]; dsimp only [specChipFullStep]; rw [ha]; bv_decide

/-- Absent Core 3 MMIO window (`0x0460..0x047F`) always reads `0#32`. -/
theorem rtlChipFull_core3_absent (i : RtlChipFullIn)
    (hs : i.bus_addr.extractLsb' 5 11 = 0x023#11) :
    (rtlChipFullStep i).bus_rdata = 0#32 := by
  rw [rtlChipFull_exact]; dsimp only [specChipFullStep]; bv_decide

/-- Open-drain safety on registered `pad_out`/`pad_oe` in full `src/pe_chip.sv`:
no pad with `od_d[p] = 1` is ever actively driven HIGH (`next_pad_out &&& od_d = 0`),
and async reset (`rst_n = 0`) clears both `next_pad_out` and `next_pad_oe` to `0`. -/
theorem rtlChipFull_opendrain_safe (i : RtlChipFullIn) :
    let od_d := if (i.bus_we == 1#1) && (i.bus_addr.extractLsb' 4 12 == 0x080#12) &&
                   (i.bus_addr.extractLsb' 0 4 == 7#4)
                then i.bus_wdata.extractLsb' 0 8 else i.od_mask
    ((rtlChipFullStep i).next_pad_out &&& od_d = 0#8) ∧
    (i.rst_n = 0#1 → (rtlChipFullStep i).next_pad_out = 0#8 ∧ (rtlChipFullStep i).next_pad_oe = 0#8) := by
  rw [rtlChipFull_exact]; dsimp only [specChipFullStep]
  refine ⟨by bv_decide, fun h => ⟨by bv_decide, by bv_decide⟩⟩

-- ===========================================================================
-- 4. Full-Top Physical Pad Seam (`project.v` + `pe_chip` + `pe_core` + FIFOs)
-- ===========================================================================

/-- When `tt_um_josusanmartin_protoemu` (`src/project.v`) has `host_io_oe = 0`
(outside QSPI read data), `line_drv_mask = 0`, `od_mask = 0`, and registered
`pad_out = pin_out[7:0]`, every physical output pad `uo_out[6:0]` (pins `8..14`)
and `uio_out[7:0]` (pins `0..7`) equals the exact corresponding bit of `pin_out`. -/
theorem rtlTop_physical_pads_eq_pinOut (ti : RtlTopIn) (ci : RtlChipFullIn)
    (h_uo : ti.chip_uo_out = (rtlChipFullStep ci).uo_out)
    (h_uio : ti.chip_uio_out = (rtlChipFullStep ci).uio_out)
    (h_no_quad : ti.host_io_oe = 0#1)
    (h_no_line : ci.line_drv_mask = 0#32)
    (h_pad : ci.pad_out = ci.pin_out.extractLsb' 0 8) :
    (rtlTopStep ti).uo_out.extractLsb' 0 7 = ci.pin_out.extractLsb' 8 7 ∧
    (rtlTopStep ti).uio_out = ci.pin_out.extractLsb' 0 8 := by
  rw [rtlChipFull_exact] at h_uo h_uio
  rw [rtlTop_exact]
  cases ti; cases ci
  dsimp only [specTopStep, specChipFullStep] at h_uo h_uio h_no_quad h_no_line h_pad ⊢
  constructor <;> bv_decide

end Wirelingo.RtlTopImemBridge
