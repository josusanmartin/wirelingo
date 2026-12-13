/-
  Bit-exact Lean 4 `bv_decide` LRAT refinement & safety proofs for frozen
  `src/pe_hostport.sv` (SPI / Quad-SPI source-synchronous 3-clock-domain host
  port bridge — ALL 39 async-reset flops + `io_out` + `io_oe` = 41 outputs):
    - `posedge sck` / async `cs_n` high (`phase`, `cnt`, `cmd`, `quad`, `rd`, `inc`, `sh`, `wpar`)
    - `posedge sck` / async `rst_n` low (`a_hold`, `m_hold`, `w_hold`, `a_tog`, `w_tog`, `r_tog`)
    - `negedge sck` / async `cs_n` high (`osh`)
    - `posedge clk` / async `rst_n` low (`host_ready`, 3-stage CDC synchronizers
      `a_s`/`w_s`/`r_s`/`cs_s`, read-ahead buffers `buf0`/`buf1`, bus arbiter)

  Also proves inside Lean 4 (for all `2^N` states and arbitrary out-of-order SCK toggles):
    - `rtlHostport_io_oe_safe`: quad pad drivers `uo[6:4]` active iff
      `host_ready && !cs_n && phase == PH_DATA && rd && quad`
    - `rtlHostport_quad_cmd_gated`: `quad_en = 0` routes every `0x4*` opcode to `PH_IGNORE`
    - `rtlHostport_bus_onehot`: at most one of `{bus_we, bus_snap, bus_commit, bus_cancel}`
      fires per `clk` cycle
    - `rtlHostport_cs_preserves_holds`: deasserting `cs_n = 1` resets SCK parsing
      state while preserving all hold/toggle CDC registers
    - `rtlHostport_outstanding_inv`: inductive preservation of the `ifdef FORMAL`
      assertions from `src/pe_hostport.sv:264-267` (`outstanding ≠ 3` and
      `¬(active && c_rd) → outstanding = 0`).
-/
import Std.Tactic.BVDecide
import Wirelingo.RtlPeriphExtracted

namespace Wirelingo.RtlHostportBridge

open Wirelingo.RtlPeriph

set_option maxRecDepth 16384
set_option maxHeartbeats 1600000

private def b1 (p : Bool) : BitVec 1 := if p then 1#1 else 0#1

def specHostportStep (i : RtlHostportIn) : RtlHostportOut :=
  let phCmd : BitVec 3 := 0#3
  let phAddr : BitVec 3 := 1#3
  let phDummy : BitVec 3 := 2#3
  let phData : BitVec 3 := 3#3
  let phIgnore : BitVec 3 := 4#3

  let io3 := i.io_in.extractLsb' 3 1
  let sh_n1 := i.sh.extractLsb' 0 31 ++ io3
  let sh_n4 := i.sh.extractLsb' 0 28 ++ i.io_in
  let sh_n := if i.quad == 1#1 then sh_n4 else sh_n1
  let cmd_n := i.cmd.extractLsb' 0 7 ++ io3
  let chi := cmd_n.extractLsb' 4 4
  let clo := cmd_n.extractLsb' 0 4
  let cmd_ok := (chi == 0#4 || (chi == 4#4 && i.quad_en == 1#1)) &&
                (clo == 0x2#4 || clo == 0xA#4 || clo == 0x3#4 || clo == 0xB#4)
  let addr_len : BitVec 6 := if i.quad == 1#1 then 3#6 else 15#6
  let word_len : BitVec 6 := if i.quad == 1#1 then 7#6 else 31#6

  let cs := i.cs_n == 1#1
  let rst := i.rst_n == 0#1
  let isCmd := i.phase == phCmd
  let isAddr := i.phase == phAddr
  let isDummy := i.phase == phDummy
  let isData := i.phase == phData
  let cmdEnd := isCmd && i.cnt == 7#6
  let addrEnd := isAddr && i.cnt == addr_len
  let dummyEnd := isDummy && i.cnt == 7#6
  let dataEnd := isData && i.cnt == word_len

  let n_phase :=
    if cs then phCmd
    else if cmdEnd then (if cmd_ok then phAddr else phIgnore)
    else if addrEnd then (if i.rd == 1#1 then phDummy else phData)
    else if dummyEnd then phData
    else i.phase
  let n_cnt :=
    if cs then 0#6
    else if cmdEnd || addrEnd || dummyEnd || dataEnd then 0#6
    else i.cnt + 1#6
  let n_cmd := if cs then 0#8 else if isCmd then cmd_n else i.cmd
  let n_quad := if cs then 0#1 else if cmdEnd then cmd_n.extractLsb' 6 1 else i.quad
  let n_rd := if cs then 0#1 else if cmdEnd then cmd_n.extractLsb' 0 1 else i.rd
  let n_inc := if cs then 0#1 else if cmdEnd then b1 (cmd_n.extractLsb' 3 1 == 0#1) else i.inc
  let n_sh := if cs then 0#32 else if isAddr || isData then sh_n else i.sh
  let n_wpar := if cs then 0#1 else if dataEnd then b1 (i.wpar == 0#1) else i.wpar

  let n_a_hold := if rst then 0#16 else if !cs && addrEnd then sh_n.extractLsb' 0 16 else i.a_hold
  let n_m_hold := if rst then 0#2 else if !cs && addrEnd then i.rd ++ i.inc else i.m_hold
  let n_w_hold := if rst then 0#32 else if !cs && dataEnd && i.rd == 0#1 then sh_n else i.w_hold
  let n_a_tog := if rst then 0#1 else if !cs && addrEnd then b1 (i.a_tog == 0#1) else i.a_tog
  let n_w_tog := if rst then 0#1 else if !cs && dataEnd && i.rd == 0#1 then b1 (i.w_tog == 0#1) else i.w_tog
  let n_r_tog := if rst then 0#1 else if !cs && dataEnd && i.rd == 1#1 then b1 (i.r_tog == 0#1) else i.r_tog

  let osh_load := if i.wpar == 1#1 then i.buf1 else i.buf0
  let osh_sh := if i.quad == 1#1 then i.osh.extractLsb' 0 28 ++ 0#4 else i.osh.extractLsb' 0 31 ++ 0#1
  let n_osh :=
    if cs then 0#32
    else if isData && i.rd == 1#1 then (if i.cnt == 0#6 then osh_load else osh_sh)
    else i.osh

  let io_out :=
    if isData && i.rd == 1#1 then
      if i.quad == 1#1 then i.osh.extractLsb' 28 4
      else i.osh.extractLsb' 31 1 ++ 0#3
    else 0#4
  let io_oe := b1 (i.host_ready == 1#1 && !cs && isData && i.rd == 1#1 && i.quad == 1#1)

  -- clk domain
  let hr := i.host_ready == 1#1
  let a_ev := hr && (i.a_s.extractLsb' 2 1 != i.a_s.extractLsb' 1 1)
  let w_ev := hr && (i.w_s.extractLsb' 2 1 != i.w_s.extractLsb' 1 1)
  let r_ev := hr && (i.r_s.extractLsb' 2 1 != i.r_s.extractLsb' 1 1)

  let nc := i.need_commit == 1#1
  let wp := i.w_pend == 1#1
  let ap := i.a_pend == 1#1
  let act := i.active == 1#1
  let cs2 := i.cs_s.extractLsb' 2 1 == 1#1
  let crd := i.c_rd == 1#1
  let ns := i.need_snap == 1#1
  let bsnap := i.bus_snap == 1#1
  let inc16 : BitVec 16 := 0#15 ++ i.c_inc

  let br0 := nc && i.outstanding == 0#2
  let br1 := nc && i.outstanding != 0#2
  let br2 := !nc && wp
  let br3 := !nc && !wp && (ap || cs2) && act
  let br4 := !nc && !wp && !((ap || cs2) && act) && ap
  let br5 := !nc && !wp && !((ap || cs2) && act) && !ap &&
             ns && !bsnap && i.outstanding != 2#2 && crd && act

  let n_host_ready := if rst then 0#1 else if i.cs_s == 7#3 then 1#1 else i.host_ready
  let n_a_s := if rst then 0#3 else i.a_s.extractLsb' 0 2 ++ i.a_tog
  let n_w_s := if rst then 0#3 else i.w_s.extractLsb' 0 2 ++ i.w_tog
  let n_r_s := if rst then 0#3 else i.r_s.extractLsb' 0 2 ++ i.r_tog
  let n_cs_s := if rst then 0#3 else i.cs_s.extractLsb' 0 2 ++ i.cs_n

  let n_buf0 := if rst then 0#32 else if bsnap && i.fill == 0#1 then i.bus_rdata else i.buf0
  let n_buf1 := if rst then 0#32 else if bsnap && i.fill == 1#1 then i.bus_rdata else i.buf1
  let fill_mid := if bsnap then b1 (i.fill == 0#1) else i.fill
  let n_fill := if rst then 0#1 else if br4 then 0#1 else fill_mid

  let ap_mid := if a_ev then 1#1 else i.a_pend
  let wp_mid := if w_ev then 1#1 else i.w_pend
  let nc_mid := if r_ev then 1#1 else i.need_commit
  let n_a_pend := if rst then 0#1 else if br4 then 0#1 else ap_mid
  let n_w_pend := if rst then 0#1 else if br2 then 0#1 else wp_mid
  let n_need_commit := if rst then 0#1 else if br0 || br1 then 0#1 else nc_mid

  let n_active := if rst then 0#1 else if br3 then 0#1 else if br4 then 1#1 else i.active
  let n_c_rd := if rst then 0#1 else if br4 then i.m_hold.extractLsb' 1 1 else i.c_rd
  let n_c_inc := if rst then 0#1 else if br4 then i.m_hold.extractLsb' 0 1 else i.c_inc
  let n_snap_addr :=
    if rst then 0#16
    else if br2 || br5 then i.snap_addr + inc16
    else if br4 then i.a_hold
    else i.snap_addr
  let n_com_addr :=
    if rst then 0#16
    else if br1 then i.com_addr + inc16
    else if br4 then i.a_hold
    else i.com_addr
  let n_outstanding :=
    if rst then 0#2
    else if br1 then i.outstanding - 1#2
    else if br3 then 0#2
    else if br5 then i.outstanding + 1#2
    else i.outstanding
  let n_need_snap :=
    if rst then 0#1
    else if br1 then 1#1
    else if br3 then 0#1
    else if br4 then i.m_hold.extractLsb' 1 1
    else if br5 then b1 (i.outstanding == 0#2)
    else i.need_snap
  let n_bus_addr :=
    if rst then 0#16
    else if br1 then i.com_addr
    else if br2 || br5 then i.snap_addr
    else i.bus_addr
  let n_bus_we := if rst then 0#1 else b1 br2
  let n_bus_wdata := if rst then 0#32 else if br2 then i.w_hold else i.bus_wdata
  let n_bus_snap := if rst then 0#1 else b1 br5
  let n_bus_commit := if rst then 0#1 else b1 br1
  let n_bus_cancel := if rst then 0#1 else b1 (br3 && crd)
  {
    io_out := io_out, io_oe := io_oe
    next_phase := n_phase, next_cnt := n_cnt, next_cmd := n_cmd
    next_quad := n_quad, next_rd := n_rd, next_inc := n_inc
    next_sh := n_sh, next_wpar := n_wpar
    next_a_hold := n_a_hold, next_m_hold := n_m_hold, next_w_hold := n_w_hold
    next_a_tog := n_a_tog, next_w_tog := n_w_tog, next_r_tog := n_r_tog
    next_osh := n_osh
    next_host_ready := n_host_ready
    next_a_s := n_a_s, next_w_s := n_w_s, next_r_s := n_r_s, next_cs_s := n_cs_s
    next_active := n_active, next_c_rd := n_c_rd, next_c_inc := n_c_inc
    next_snap_addr := n_snap_addr, next_com_addr := n_com_addr
    next_outstanding := n_outstanding, next_fill := n_fill
    next_a_pend := n_a_pend, next_w_pend := n_w_pend
    next_need_commit := n_need_commit, next_need_snap := n_need_snap
    next_bus_addr := n_bus_addr, next_bus_we := n_bus_we, next_bus_wdata := n_bus_wdata
    next_bus_snap := n_bus_snap, next_bus_commit := n_bus_commit, next_bus_cancel := n_bus_cancel
    next_buf0 := n_buf0, next_buf1 := n_buf1
  }

/-- Combinational SPI/QSPI pad outputs (`io_out`, `io_oe`) exactness. -/
theorem rtlHostport_comb_exact (i : RtlHostportIn) :
    (rtlHostportStep i).io_out = (specHostportStep i).io_out ∧
    (rtlHostportStep i).io_oe = (specHostportStep i).io_oe := by
  change let o := rtlHostportStep i; let s := specHostportStep i; _
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

/-- Exactness of all 8 `posedge sck` / async `cs_n`-high parsing registers. -/
theorem rtlHostport_sck_rise_cs_exact (i : RtlHostportIn) :
    let o := rtlHostportStep i; let s := specHostportStep i
    o.next_phase = s.next_phase ∧ o.next_cnt = s.next_cnt ∧ o.next_cmd = s.next_cmd ∧
    o.next_quad = s.next_quad ∧ o.next_rd = s.next_rd ∧ o.next_inc = s.next_inc ∧
    o.next_sh = s.next_sh ∧ o.next_wpar = s.next_wpar := by
  change let o := rtlHostportStep i; let s := specHostportStep i; _
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

/-- Exactness of all 6 `posedge sck` / async `rst_n`-low CDC hold/toggle registers. -/
theorem rtlHostport_sck_rise_rst_exact (i : RtlHostportIn) :
    let o := rtlHostportStep i; let s := specHostportStep i
    o.next_a_hold = s.next_a_hold ∧ o.next_m_hold = s.next_m_hold ∧
    o.next_w_hold = s.next_w_hold ∧ o.next_a_tog = s.next_a_tog ∧
    o.next_w_tog = s.next_w_tog ∧ o.next_r_tog = s.next_r_tog := by
  change let o := rtlHostportStep i; let s := specHostportStep i; _
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

/-- Exactness of `negedge sck` / async `cs_n`-high output shift register `osh`. -/
theorem rtlHostport_sck_fall_exact (i : RtlHostportIn) :
    (rtlHostportStep i).next_osh = (specHostportStep i).next_osh := by
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

private theorem hostport_clk_sync_exact (i : RtlHostportIn) :
    let o := rtlHostportStep i; let s := specHostportStep i
    o.next_host_ready = s.next_host_ready ∧ o.next_a_s = s.next_a_s ∧
    o.next_w_s = s.next_w_s ∧ o.next_r_s = s.next_r_s ∧ o.next_cs_s = s.next_cs_s ∧
    o.next_buf0 = s.next_buf0 ∧ o.next_buf1 = s.next_buf1 ∧ o.next_fill = s.next_fill := by
  change let o := rtlHostportStep i; let s := specHostportStep i; _
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

private theorem hostport_clk_arb_exact (i : RtlHostportIn) :
    let o := rtlHostportStep i; let s := specHostportStep i
    o.next_active = s.next_active ∧ o.next_c_rd = s.next_c_rd ∧ o.next_c_inc = s.next_c_inc ∧
    o.next_snap_addr = s.next_snap_addr ∧ o.next_com_addr = s.next_com_addr ∧
    o.next_outstanding = s.next_outstanding ∧ o.next_a_pend = s.next_a_pend ∧
    o.next_w_pend = s.next_w_pend ∧ o.next_need_commit = s.next_need_commit ∧
    o.next_need_snap = s.next_need_snap ∧ o.next_bus_addr = s.next_bus_addr ∧
    o.next_bus_we = s.next_bus_we ∧ o.next_bus_wdata = s.next_bus_wdata ∧
    o.next_bus_snap = s.next_bus_snap ∧ o.next_bus_commit = s.next_bus_commit ∧
    o.next_bus_cancel = s.next_bus_cancel := by
  change let o := rtlHostportStep i; let s := specHostportStep i; _
  cases i; dsimp only [rtlHostportStep, specHostportStep, b1]; bv_decide

/-- **Complete `src/pe_hostport.sv` Refinement:** ALL 41 outputs (39 flops across
`posedge sck`, `negedge sck`, `posedge clk` + `io_out` + `io_oe`) equal
`specHostportStep` bit-for-bit across all inputs. -/
theorem rtlHostport_exact (i : RtlHostportIn) :
    rtlHostportStep i = specHostportStep i := by
  have hc := rtlHostport_comb_exact i
  have h1 := rtlHostport_sck_rise_cs_exact i
  have h2 := rtlHostport_sck_rise_rst_exact i
  have h3 := rtlHostport_sck_fall_exact i
  have h4 := hostport_clk_sync_exact i
  have h5 := hostport_clk_arb_exact i
  cases ho : rtlHostportStep i
  cases hs : specHostportStep i
  simp only [ho, hs] at hc h1 h2 h3 h4 h5
  rcases hc with ⟨rfl, rfl⟩
  rcases h1 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases h2 with ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  subst h3
  rcases h4 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rcases h5 with ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  rfl

/-- Quad pad output-enable `io_oe` drives `uo[6:4]` iff post-reset `CS_n` high was
seen (`host_ready = 1`), transaction is selected (`cs_n = 0`), and SCK FSM is in
quad read data (`phase = 3, rd = 1, quad = 1`). -/
theorem rtlHostport_io_oe_safe (i : RtlHostportIn) :
    (rtlHostportStep i).io_oe = 1#1 ↔
      (i.host_ready = 1#1 ∧ i.cs_n = 0#1 ∧ i.phase = 3#3 ∧ i.rd = 1#1 ∧ i.quad = 1#1) := by
  rw [rtlHostport_exact]
  cases i; dsimp only [specHostportStep, b1]; bv_decide

/-- With `HOSTCFG.QUAD_EN = 0`, every `0x4*` quad opcode transitions to `PH_IGNORE` (`4#3`). -/
theorem rtlHostport_quad_cmd_gated (i : RtlHostportIn)
    (hcs : i.cs_n = 0#1) (hqe : i.quad_en = 0#1)
    (hph : i.phase = 0#3) (hcnt : i.cnt = 7#6)
    (hhi : (i.cmd.extractLsb' 0 7 ++ i.io_in.extractLsb' 3 1).extractLsb' 4 4 = 4#4) :
    (rtlHostportStep i).next_phase = 4#3 := by
  rw [rtlHostport_exact]
  cases i; dsimp only [specHostportStep, b1] at *; bv_decide

/-- At most ONE bus strobe (`bus_we`, `bus_snap`, `bus_commit`, `bus_cancel`) is
asserted on any `clk` cycle, unconditionally across all `2^N` states. -/
theorem rtlHostport_bus_onehot (i : RtlHostportIn) :
    let o := rtlHostportStep i
    BitVec.ule (o.next_bus_we.zeroExtend 3 + o.next_bus_snap.zeroExtend 3 +
                o.next_bus_commit.zeroExtend 3 + o.next_bus_cancel.zeroExtend 3) 1#3 = true := by
  rw [rtlHostport_exact]
  cases i; dsimp only [specHostportStep, b1]; bv_decide

/-- Deasserting `cs_n = 1` resets SCK parsing state to `PH_CMD` while preserving all
CDC hold registers and toggle bits whenever `rst_n = 1`. -/
theorem rtlHostport_cs_preserves_holds (i : RtlHostportIn)
    (hr : i.rst_n = 1#1) (hcs : i.cs_n = 1#1) :
    let o := rtlHostportStep i
    o.next_phase = 0#3 ∧ o.next_cnt = 0#6 ∧ o.next_osh = 0#32 ∧ o.io_oe = 0#1 ∧
    o.next_a_hold = i.a_hold ∧ o.next_m_hold = i.m_hold ∧ o.next_w_hold = i.w_hold ∧
    o.next_a_tog = i.a_tog ∧ o.next_w_tog = i.w_tog ∧ o.next_r_tog = i.r_tog := by
  rw [rtlHostport_exact]
  cases i; dsimp only [specHostportStep, b1] at *; bv_decide

/-- **Inductive `outstanding` Safety Invariant** (machine-checking the `ifdef FORMAL`
assertions of `src/pe_hostport.sv:264-267` inside Lean 4):
  - `outstanding ≠ 3` (always in `0..2`), and
  - outside an active read (`¬(active = 1 ∧ c_rd = 1)`), `outstanding = 0`.
Preserved across reset and every `clk` cycle under arbitrary out-of-order SCK toggles. -/
theorem rtlHostport_outstanding_inv (i : RtlHostportIn)
    (hinv1 : i.outstanding ≠ 3#2)
    (hinv2 : ¬(i.active = 1#1 ∧ i.c_rd = 1#1) → i.outstanding = 0#2) :
    let o := rtlHostportStep i
    o.next_outstanding ≠ 3#2 ∧
    (¬(o.next_active = 1#1 ∧ o.next_c_rd = 1#1) → o.next_outstanding = 0#2) := by
  rw [rtlHostport_exact]
  cases i; dsimp only [specHostportStep, b1] at *; bv_decide

end Wirelingo.RtlHostportBridge
