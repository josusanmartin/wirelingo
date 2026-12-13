/*
 * Full MMIO & inter-core fabric equivalence harness for frozen src/pe_chip.sv
 * (shipping parameterization: BANK_AW=8, NCORES=3, NBANKS=3, FIFO_LOG2=3).
 *
 * Uses REAL src/pe_cg.sv latch clock-gaters and REAL negedge-clk rx_n1 sampling
 * under `multiclock on` (2 global steps per clock cycle: clk=0, clk=1, ...).
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module chip_mmio_props (
    input wire        clk,
    input wire        rst_n,
    input wire [4:0]  ui_in,
    input wire [7:0]  uio_in,
    input wire [15:0] bus_addr,
    input wire        bus_we,
    input wire [31:0] bus_wdata,
    input wire        bus_commit,
    input wire        bus_snap,
    input wire        bus_cancel
);
  wire f_init;
  sym_gclk_init u_init (.init(f_init));

  wire        p_clk, p_rst_n, p_bus_we;
  wire [15:0] p_bus_addr;
  wire [31:0] p_bus_wdata;
  sym_gclk_prev #(.W(1))  u_pc  (.d(clk),       .q(p_clk));
  sym_gclk_prev #(.W(1))  u_pr  (.d(rst_n),     .q(p_rst_n));
  sym_gclk_prev #(.W(1))  u_pw  (.d(bus_we),    .q(p_bus_we));
  sym_gclk_prev #(.W(16)) u_pa  (.d(bus_addr),  .q(p_bus_addr));
  sym_gclk_prev #(.W(32)) u_pd  (.d(bus_wdata), .q(p_bus_wdata));

  // Strict 2-phase alternating clock; start in async reset (clk=0, rst_n=0).
  // Synchronous host-bus signals & sync reset deassertion update on clk=0 and
  // hold steady into clk=1 (standard setup contract for low-transparent pe_cg
  // clock-gating latches). External pads ui_in/uio_in remain completely free
  // on BOTH half-cycles to exercise the falling-edge rx_n1 sampler!
  always @(*) begin
    if (f_init) begin
      assume (!clk);
      assume (!rst_n);
    end else begin
      assume (clk == !p_clk);
      if (clk) begin
        assume (bus_we    == p_bus_we);
        assume (bus_addr  == p_bus_addr);
        assume (bus_wdata == p_bus_wdata);
        assume (rst_n     == p_rst_n);
      end
    end
  end

  wire [6:0]  d_uo, r_uo;
  wire [7:0]  d_uio_o, d_uio_e, r_uio_o, r_uio_e;
  wire [31:0] d_rdata, r_rdata;
  wire        d_quad, r_quad;

  pe_chip #(
      .BANK_AW(8),
      .NCORES(3),
      .NBANKS(3),
      .FIFO_LOG2(3)
  ) dut (
      .clk(clk), .rst_n(rst_n),
      .ui_in(ui_in), .uio_in(uio_in),
      .uo_out(d_uo), .uio_out(d_uio_o), .uio_oe(d_uio_e),
      .bus_addr(bus_addr), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .bus_commit(bus_commit), .bus_snap(bus_snap), .bus_cancel(bus_cancel),
      .bus_rdata(d_rdata), .quad_en(d_quad)
  );

  wire [31:0] r_pins_in, r_pin_out, r_changed_pad;
  wire [7:0]  r_pin_oe;
  wire        r_rx_mid, r_short_history, r_imem_we, r_lcfg_we, r_ldiv_we, r_lpins_we;
  wire [3:0]  r_enable, r_restart, r_fclear;
  wire [7:0]  r_flags;
  wire [2:0]  r_core_sel;

  chip_mmio_ref refm (
      .clk(clk), .rst_n(rst_n),
      .ui_in(ui_in), .uio_in(uio_in),
      .bus_addr(bus_addr), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .c0_out_en(dut.w_out_en[31:0]),   .c0_out_val(dut.w_out_val[31:0]),
      .c0_oe_en(dut.w_oe_en[31:0]),     .c0_oe_val(dut.w_oe_val[31:0]),
      .c0_rdata(dut.c_rdata[31:0]),
      .c1_out_en(dut.w_out_en[63:32]),  .c1_out_val(dut.w_out_val[63:32]),
      .c1_oe_en(dut.w_oe_en[63:32]),    .c1_oe_val(dut.w_oe_val[63:32]),
      .c1_rdata(dut.c_rdata[63:32]),
      .c2_out_en(dut.w_out_en[95:64]),  .c2_out_val(dut.w_out_val[95:64]),
      .c2_oe_en(dut.w_oe_en[95:64]),    .c2_oe_val(dut.w_oe_val[95:64]),
      .c2_rdata(dut.c_rdata[95:64]),
      .c0_fset(dut.c_fset[7:0]),        .c0_fclr(dut.c_fclr[7:0]),
      .c1_fset(dut.c_fset[15:8]),       .c1_fclr(dut.c_fclr[15:8]),
      .c2_fset(dut.c_fset[23:16]),      .c2_fclr(dut.c_fclr[23:16]),
      .line_r_stat(dut.line_r_stat),
      .line_mask(dut.line_mask),
      .line_val_o(dut.line_val_o),
      .line_rxp(dut.line_rxp),
      .line_pad_mask_d(dut.pad_mask_d),
      .line_pad_val_d(dut.pad_val_d),
      .uo_out(r_uo), .uio_out(r_uio_o), .uio_oe(r_uio_e),
      .bus_rdata(r_rdata), .quad_en(r_quad),
      .pins_in(r_pins_in), .line_rx_mid(r_rx_mid),
      .changed_pad_o(r_changed_pad), .short_history_o(r_short_history),
      .enable_o(r_enable), .restart_o(r_restart), .fclear_o(r_fclear),
      .flags_o(r_flags), .pin_out_o(r_pin_out), .pin_oe_o(r_pin_oe),
      .imem_we_o(r_imem_we),
      .line_cfg_we_o(r_lcfg_we), .line_div_we_o(r_ldiv_we), .line_pins_we_o(r_lpins_we),
      .core_bus_sel_o(r_core_sel)
  );

  // Check exact equivalence of ALL top-level outputs, ALL internal global regs,
  // ALL pe_cg latch states (for k-induction), ALL core 0..2 inputs, absent Core 3
  // tie-offs, u_imem wiring, and u_line wiring!
  always @(*) begin
    // Top-level outputs
    assert (d_uo    == r_uo);
    assert (d_uio_o == r_uio_o);
    assert (d_uio_e == r_uio_e);
    assert (d_rdata == r_rdata);
    assert (d_quad  == r_quad);

    // Explicit CHIP_ID = 0x50453304, 8-bit PIN_OE readback, and absent Core 3 readback = 0
    if (bus_addr == 16'h0800) assert (d_rdata == 32'h5045_3304);
    if (bus_addr == 16'h080A) assert (d_rdata[31:8] == 24'd0);
    if (bus_addr >= 16'h0460 && bus_addr <= 16'h047F) assert (d_rdata == 32'd0);

    // Global registers & synchronizers
    assert (dut.enable       == r_enable);
    assert (dut.ctrl_pend    == refm.r_ctrl_pend);
    if (dut.ctrl_pend) begin
      assert (dut.ctrl_data == {refm.r_ctrl_fclr, refm.r_ctrl_rst, refm.r_ctrl_en});
    end
    assert (dut.restart      == r_restart);
    assert (dut.fclear       == r_fclear);
    assert (dut.flags        == r_flags);
    assert (dut.sync_byp     == refm.r_sync_byp);
    assert (dut.pin_owner_lo == refm.r_owner_lo);
    assert (dut.pin_owner_hi == refm.r_owner_hi);
    assert (dut.od_mask      == refm.r_od_mask);
    assert (dut.pin_out      == r_pin_out);
    assert (dut.pin_oe       == r_pin_oe);
    assert (dut.pad_out      == refm.r_pad_out);
    assert (dut.pad_oe       == refm.r_pad_oe);
    assert (dut.hostcfg      == refm.r_quad_en);
    assert (dut.sync1        == refm.r_s1);
    assert (dut.sync2        == refm.r_s2);
    assert (dut.rx_n1        == refm.r_rx_neg);
    assert (dut.rx_hq        == refm.r_rx_s1);
    assert (dut.rx_h2        == refm.r_rx_s2);
    assert (dut.pins_in      == r_pins_in);
    assert (dut.line_rx_mid  == r_rx_mid);

    // pe_cg latch invariant (when clk == 0, low-transparent latch tracks en; when clk == 1, held = en)
    assert (dut.g_gcfg_cg[0].u_cg.en_l == (bus_we && bus_addr == 16'h0804));
    assert (dut.g_gcfg_cg[1].u_cg.en_l == (bus_we && bus_addr == 16'h0805));
    assert (dut.g_gcfg_cg[2].u_cg.en_l == (bus_we && bus_addr == 16'h0806));
    assert (dut.g_gcfg_cg[3].u_cg.en_l == (bus_we && bus_addr == 16'h0807));

    // IMEM wiring
    assert (dut.u_imem.we         == r_imem_we);
    assert (dut.u_imem.waddr      == bus_addr[9:0]);
    assert (dut.u_imem.wdata      == bus_wdata);
    assert (dut.u_imem.fetch_addr == dut.fetch_addr);

    // Line unit wiring (Core 0 exclusive)
    assert (dut.u_line.cfg_we        == r_lcfg_we);
    assert (dut.u_line.div_we        == r_ldiv_we);
    assert (dut.u_line.pins_we       == r_lpins_we);
    assert (dut.u_line.wdata         == bus_wdata);
    assert (dut.u_line.bypass_change == r_changed_pad);
    assert (dut.u_line.short_history == r_short_history);
    assert (dut.u_line.pins_in       == r_pins_in);
    assert (dut.u_line.rx_mid        == r_rx_mid);
    assert (dut.u_line.push          == dut.lp_push[0]);
    assert (dut.u_line.push_data     == dut.lp_data[31:0]);
    assert (dut.u_line.push_n        == dut.lp_n[5:0]);
    assert (dut.u_line.push_msb      == dut.lp_msb[0]);
    assert (dut.u_line.in_n          == dut.lp_in_n[5:0]);
    assert (dut.u_line.take          == dut.lp_take[0]);

    // Core 0..2 input wiring (incl. own-bank instruction routing & line isolation)
    assert (dut.g_core[0].g_on.u_core.bus_sel    == r_core_sel[0]);
    assert (dut.g_core[1].g_on.u_core.bus_sel    == r_core_sel[1]);
    assert (dut.g_core[2].g_on.u_core.bus_sel    == r_core_sel[2]);
    assert (dut.g_core[0].g_on.u_core.bus_off    == bus_addr[4:0]);
    assert (dut.g_core[1].g_on.u_core.bus_off    == bus_addr[4:0]);
    assert (dut.g_core[2].g_on.u_core.bus_off    == bus_addr[4:0]);
    assert (dut.g_core[0].g_on.u_core.bus_commit == bus_commit);
    assert (dut.g_core[1].g_on.u_core.bus_commit == bus_commit);
    assert (dut.g_core[2].g_on.u_core.bus_commit == bus_commit);
    assert (dut.g_core[0].g_on.u_core.bus_snap   == bus_snap);
    assert (dut.g_core[1].g_on.u_core.bus_snap   == bus_snap);
    assert (dut.g_core[2].g_on.u_core.bus_snap   == bus_snap);
    assert (dut.g_core[0].g_on.u_core.bus_cancel == bus_cancel);
    assert (dut.g_core[1].g_on.u_core.bus_cancel == bus_cancel);
    assert (dut.g_core[2].g_on.u_core.bus_cancel == bus_cancel);
    assert (dut.g_core[0].g_on.u_core.instr      == dut.bank_rdata[31:0]);
    assert (dut.g_core[1].g_on.u_core.instr      == dut.bank_rdata[63:32]);
    assert (dut.g_core[2].g_on.u_core.instr      == dut.bank_rdata[95:64]);
    assert (dut.g_core[0].g_on.u_core.line_room  == dut.line_room);
    assert (dut.g_core[0].g_on.u_core.line_ok    == dut.line_ok);
    assert (dut.g_core[0].g_on.u_core.line_k     == dut.line_k);
    assert (dut.g_core[0].g_on.u_core.line_t     == dut.line_t);
    assert (dut.g_core[0].g_on.u_core.line_val   == dut.line_val);
    assert (dut.g_core[1].g_on.u_core.line_room  == 1'b0);
    assert (dut.g_core[1].g_on.u_core.line_ok    == 1'b0);
    assert (dut.g_core[1].g_on.u_core.line_k     == 6'd0);
    assert (dut.g_core[1].g_on.u_core.line_t     == 1'b0);
    assert (dut.g_core[1].g_on.u_core.line_val   == 32'd0);
    assert (dut.g_core[2].g_on.u_core.line_room  == 1'b0);
    assert (dut.g_core[2].g_on.u_core.line_ok    == 1'b0);
    assert (dut.g_core[2].g_on.u_core.line_k     == 6'd0);
    assert (dut.g_core[2].g_on.u_core.line_t     == 1'b0);
    assert (dut.g_core[2].g_on.u_core.line_val   == 32'd0);

    // Absent Core 3 tie-offs
    assert (dut.fetch_addr[39:30] == 10'd0);
    assert (dut.w_out_en[127:96]  == 32'd0);
    assert (dut.w_oe_en[127:96]   == 32'd0);
    assert (dut.c_fset[31:24]     == 8'd0);
    assert (dut.c_fclr[31:24]     == 8'd0);
    assert (dut.c_rdata[127:96]   == 32'd0);

    // Open-drain safety on uio[7:0]: never actively drive HIGH when od_mask[i]=1
    assert ((d_uio_o & dut.od_mask) == 8'd0);

    // Non-vacuity cover points
    cover (rst_n && clk && bus_addr == 16'h0800 && d_rdata == 32'h5045_3304);
    cover (rst_n && clk && dut.ctrl_pend && dut.restart != 4'd0 && dut.fclear != 4'd0);
    cover (rst_n && clk && dut.enable == 4'b0111);
    cover (rst_n && clk && dut.flags != 8'd0 && (dut.all_set & dut.all_clr) != 8'd0); // set beats clear
    cover (rst_n && clk && dut.sync_byp != 13'd0 && dut.sync1 != dut.sync2);         // SYNC_BYPASS active
    cover (rst_n && clk && dut.pin_owner_hi != 32'd0 && dut.pins_in[31:24] != 8'd0); // virtual pins V0..V7
    cover (rst_n && clk && dut.od_mask != 8'd0 && (d_uio_e & dut.od_mask) != 8'd0);  // open-drain drive low
    cover (rst_n && clk && d_quad == 1'b1);                                          // HOSTCFG.QUAD_EN
    cover (rst_n && clk && r_rx_mid != dut.pins_in[dut.line_rxp]);                   // half-cycle edge seen!
    cover (rst_n && clk && bus_addr == 16'h0460 && d_rdata == 32'd0);                // absent core 3 slot
    cover (rst_n && clk && r_lcfg_we);                                               // line cfg write
    cover (rst_n && clk && r_imem_we);                                               // imem write
  end
endmodule
