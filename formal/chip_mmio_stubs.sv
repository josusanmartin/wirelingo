/*
 * Symbolic submodule stubs for chip_mmio.sby (src/pe_chip.sv full MMIO &
 * inter-core fabric equivalence). Each leaf module (pe_imem, pe_core, pe_line)
 * is separately verified by core_isa.sby, chip_isolation.sby, and line_equiv.sby;
 * stubbing them with unconstrained $anyseq outputs lets pe_chip's ENTIRE MMIO
 * map, bus_rdata mux, virtual pins V0..V7, flags F0..F7, SYNC_BYPASS, real
 * pe_cg clock-gated config regs, and real negedge-clk rx_n1 sampler be proved
 * cycle-exact by k-induction in seconds.
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

(* blackbox *)
module sym_anyseq #(parameter W = 1) (output wire [W-1:0] y);
endmodule

(* blackbox *)
module sym_gclk_init (output wire init);
endmodule

(* blackbox *)
module sym_gclk_prev #(parameter W = 1) (input wire [W-1:0] d, output wire [W-1:0] q);
endmodule

module pe_imem #(
    parameter BANK_AW = 4,
    parameter NBANKS = 4
) (
    input  wire         clk,
    input  wire [39:0]  fetch_addr,
    input  wire         we,
    input  wire [9:0]   waddr,
    input  wire [31:0]  wdata,
    output wire [127:0] bank_rdata
);
  sym_anyseq #(.W(128)) u_rd (.y(bank_rdata));
endmodule

module pe_core #(
    parameter [1:0] IDX = 2'd0,
    parameter FIFO_LOG2 = 2
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    input  wire        restart,
    input  wire        fifo_clear,
    output wire [9:0]  fetch_addr,
    input  wire [31:0] instr,
    input  wire [31:0] pins_in,
    input  wire [31:0] pin_out_cur,
    output wire [31:0] wr_out_en,
    output wire [31:0] wr_out_val,
    output wire [31:0] wr_oe_en,
    output wire [31:0] wr_oe_val,
    input  wire [7:0]  flags,
    output wire [7:0]  flag_set,
    output wire [7:0]  flag_clr,
    input  wire        bus_sel,
    input  wire [4:0]  bus_off,
    input  wire        bus_we,
    input  wire [31:0] bus_wdata,
    input  wire        bus_commit,
    input  wire        bus_snap,
    input  wire        bus_cancel,
    output wire [31:0] bus_rdata,
    input  wire        line_room,
    input  wire        line_ok,
    input  wire [5:0]  line_k,
    input  wire        line_t,
    input  wire [31:0] line_val,
    output wire        line_push,
    output wire [31:0] line_push_data,
    output wire [5:0]  line_push_n,
    output wire        line_push_msb,
    output wire [5:0]  line_in_n,
    output wire        line_take
);
  sym_anyseq #(.W(10)) u_fa (.y(fetch_addr));
  sym_anyseq #(.W(32)) u_oe1 (.y(wr_out_en));
  sym_anyseq #(.W(32)) u_ov1 (.y(wr_out_val));
  sym_anyseq #(.W(32)) u_oe2 (.y(wr_oe_en));
  sym_anyseq #(.W(32)) u_ov2 (.y(wr_oe_val));
  sym_anyseq #(.W(8))  u_fs (.y(flag_set));
  sym_anyseq #(.W(8))  u_fc (.y(flag_clr));
  sym_anyseq #(.W(32)) u_rd (.y(bus_rdata));
  sym_anyseq #(.W(1))  u_lp (.y(line_push));
  sym_anyseq #(.W(32)) u_ld (.y(line_push_data));
  sym_anyseq #(.W(6))  u_ln (.y(line_push_n));
  sym_anyseq #(.W(1))  u_lm (.y(line_push_msb));
  sym_anyseq #(.W(6))  u_in (.y(line_in_n));
  sym_anyseq #(.W(1))  u_lt (.y(line_take));
endmodule

module pe_line (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        cfg_we, div_we, pins_we,
    input  wire [31:0] wdata,
    input  wire [31:0] bypass_change,
    input  wire        short_history,
    output wire [31:0] r_stat,
    input  wire [31:0] pins_in,
    input  wire        rx_mid,
    output wire [4:0]  rx_pin,
    output wire [31:0] drv_mask,
    output wire [31:0] drv_val,
    output wire [7:0]  pad_mask_d,
    output wire [7:0]  pad_val_d,
    output wire        room,
    input  wire        push,
    input  wire [31:0] push_data,
    input  wire [5:0]  push_n,
    input  wire        push_msb,
    input  wire [5:0]  in_n,
    output wire        in_ok,
    output wire [5:0]  in_k,
    output wire        in_t,
    output wire [31:0] in_val,
    input  wire        take
);
  sym_anyseq #(.W(32)) u_st (.y(r_stat));
  sym_anyseq #(.W(5))  u_rp (.y(rx_pin));
  sym_anyseq #(.W(32)) u_dm (.y(drv_mask));
  sym_anyseq #(.W(32)) u_dv (.y(drv_val));
  sym_anyseq #(.W(8))  u_pm (.y(pad_mask_d));
  wire [7:0] sym_pv;
  sym_anyseq #(.W(8))  u_pv (.y(sym_pv));
  assign pad_val_d = sym_pv & pad_mask_d;
  sym_anyseq #(.W(1))  u_rm (.y(room));
  sym_anyseq #(.W(1))  u_ok (.y(in_ok));
  sym_anyseq #(.W(6))  u_ik (.y(in_k));
  sym_anyseq #(.W(1))  u_it (.y(in_t));
  sym_anyseq #(.W(32)) u_iv (.y(in_val));
endmodule
