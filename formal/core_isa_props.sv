/*
 * Full single-cycle ISA v0.3 equivalence harness:
 *   src/pe_core.sv (+ pe_fifos + pe_fifo + pe_cg)  ===  core_isa_ref.sv
 *
 * Unbounded k-induction across ALL 2^32 instruction encodings, ALL 14 opcodes
 * + all 18 reserved NOP opcodes, ALL shift directions & counts (1..32), ALL
 * 16 JMP/CALL conditions, ALL 8 WAIT kinds + qualifiers + timeouts, ALL ALU
 * ops + CMP + CMPW, ALL MOV modes + 2-cycle table reads, ALL side-set/delay
 * splits, retimed vs un-retimed 1..32-bit CRC taps, fractional divider phases,
 * bank-fault halts, latch FIFO queues vs shift-down queues, host RX reservation
 * read-ahead, and host MMIO write priority.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module core_isa_props #(
    parameter [1:0] IDX = 2'd0,
    parameter FIFO_LOG2 = 3
) (
    input  wire        gclk,
    input  wire        enable_i, restart_i, fifo_clear_i,
    input  wire [31:0] instr_i,
    input  wire [31:0] pins_in_i, pin_out_cur_i,
    input  wire [7:0]  flags_i,
    input  wire        bus_sel_i, bus_we_i, bus_commit_i, bus_snap_i, bus_cancel_i,
    input  wire [4:0]  bus_off_i,
    input  wire [31:0] bus_wdata_i,
    input  wire        line_room_i, line_ok_i, line_t_i,
    input  wire [5:0]  line_k_i,
    input  wire [31:0] line_val_i
);
  localparam DEPTH = 1 << FIFO_LOG2;

  // Alternating synchronous clock (clk=0 low phase -> clk=1 high phase).
  // All inputs update strictly on clk==1 (falling edge of clk) so they satisfy
  // synchronous setup/hold across pe_cg transparent-low ICG latches and pe_fifo
  // transparent-high data latches.
  reg        clk   = 1'b0;
  reg [1:0]  rst_c = 2'd0;
  wire       rst_n = rst_c[1];

  reg        enable = 1'b0, restart = 1'b0, fifo_clear = 1'b0;
  reg [31:0] instr = 32'd0, pins_in = 32'd0, pin_out_cur = 32'd0;
  reg [7:0]  flags = 8'd0;
  reg        bus_sel = 1'b0, bus_we = 1'b0, bus_commit = 1'b0, bus_snap = 1'b0, bus_cancel = 1'b0;
  reg [4:0]  bus_off = 5'd0;
  reg [31:0] bus_wdata = 32'd0;
  reg        line_room = 1'b0, line_ok = 1'b0, line_t = 1'b0;
  reg [5:0]  line_k = 6'd1;
  reg [31:0] line_val = 32'd0;

  // pe_line handshake contract (discharged by formal/line.sby): line_k in 0..32 when line_ok.
  wire [5:0] line_k_valid = (line_k_i > 6'd32) ? 6'd32 : line_k_i;

  always @(posedge gclk) begin
    clk <= !clk;
    if (rst_c != 2'd2) rst_c <= rst_c + 2'd1;
    if (clk) begin
      enable      <= enable_i;
      restart     <= restart_i;
      fifo_clear  <= fifo_clear_i;
      instr       <= instr_i;
      pins_in     <= pins_in_i;
      pin_out_cur <= pin_out_cur_i;
      flags       <= flags_i;
      bus_sel     <= bus_sel_i;
      bus_we      <= bus_we_i;
      bus_commit  <= bus_commit_i;
      bus_snap    <= bus_snap_i;
      bus_cancel  <= bus_cancel_i;
      bus_off     <= bus_off_i;
      bus_wdata   <= bus_wdata_i;
      line_room   <= line_room_i;
      line_ok     <= line_ok_i;
      line_t      <= line_t_i;
      line_k      <= line_k_valid;
      line_val    <= line_val_i;
    end
  end

  // Keep line_k in [0..32] even in induction's arbitrary pre-state.
  always @(*) assume (line_k <= 6'd32);

  // DUT: exact frozen shipping src/pe_core.sv (+ pe_fifos + pe_fifo + pe_cg)
  wire [9:0]  d_fetch;
  wire [31:0] d_out_en, d_out_val, d_oe_en, d_oe_val, d_rdata, d_lp_data;
  wire [7:0]  d_fset, d_fclr;
  wire        d_lp, d_lp_msb, d_lt;
  wire [5:0]  d_lp_n, d_li_n;

  pe_core #(.IDX(IDX), .FIFO_LOG2(FIFO_LOG2)) dut (
      .clk(clk), .rst_n(rst_n), .enable(enable), .restart(restart), .fifo_clear(fifo_clear),
      .fetch_addr(d_fetch), .instr(instr),
      .pins_in(pins_in), .pin_out_cur(pin_out_cur),
      .wr_out_en(d_out_en), .wr_out_val(d_out_val), .wr_oe_en(d_oe_en), .wr_oe_val(d_oe_val),
      .flags(flags), .flag_set(d_fset), .flag_clr(d_fclr),
      .bus_sel(bus_sel), .bus_off(bus_off), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .bus_commit(bus_commit), .bus_snap(bus_snap), .bus_cancel(bus_cancel), .bus_rdata(d_rdata),
      .line_room(line_room), .line_ok(line_ok), .line_k(line_k), .line_t(line_t), .line_val(line_val),
      .line_push(d_lp), .line_push_data(d_lp_data), .line_push_n(d_lp_n), .line_push_msb(d_lp_msb),
      .line_in_n(d_li_n), .line_take(d_lt)
  );

  // Golden ISA v0.4 reference model
  wire [9:0]  r_fetch;
  wire [31:0] r_out_en, r_out_val, r_oe_en, r_oe_val, r_rdata, r_lp_data;
  wire [7:0]  r_fset, r_fclr;
  wire        r_lp, r_lp_msb, r_lt;
  wire [5:0]  r_lp_n, r_li_n;

  core_isa_ref #(.IDX(IDX), .FIFO_LOG2(FIFO_LOG2)) ref_m (
      .clk(clk), .rst_n(rst_n), .enable(enable), .restart(restart), .fifo_clear(fifo_clear),
      .fetch_addr(r_fetch), .instr(instr),
      .pins_in(pins_in), .pin_out_cur(pin_out_cur),
      .wr_out_en(r_out_en), .wr_out_val(r_out_val), .wr_oe_en(r_oe_en), .wr_oe_val(r_oe_val),
      .flags(flags), .flag_set(r_fset), .flag_clr(r_fclr),
      .bus_sel(bus_sel), .bus_off(bus_off), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .bus_commit(bus_commit), .bus_snap(bus_snap), .bus_cancel(bus_cancel), .bus_rdata(r_rdata),
      .line_room(line_room), .line_ok(line_ok), .line_k(line_k), .line_t(line_t), .line_val(line_val),
      .line_push(r_lp), .line_push_data(r_lp_data), .line_push_n(r_lp_n), .line_push_msb(r_lp_msb),
      .line_in_n(r_li_n), .line_take(r_lt)
  );

  // Prove EVERY primary output & EVERY architectural register matches on EVERY cycle!
  integer s;
  always @(*) begin
    if (rst_n) begin
      // 1. Primary outputs (pin values checked on all enabled bits, as pe_chip masks by wr_*_en)
      assert (d_fetch  == r_fetch);
      assert (d_out_en == r_out_en);
      assert ((d_out_val & d_out_en) == (r_out_val & r_out_en));
      assert (d_oe_en  == r_oe_en);
      assert ((d_oe_val & d_oe_en)   == (r_oe_val & r_oe_en));
      assert (d_fset   == r_fset);
      assert (d_fclr   == r_fclr);
      assert (d_rdata  == r_rdata);
      assert (d_lp     == r_lp);
      if (d_lp) assert (d_lp_data == r_lp_data);
      assert (d_lp_n   == r_lp_n);
      assert (d_lp_msb == r_lp_msb);
      assert (d_li_n   == r_li_n);
      assert (d_lt     == r_lt);

      // 2. Configuration registers (pe_cg clock-gated DUT vs plain sync enable ref)
      assert (dut.div_int     == ref_m.div_int);
      assert (dut.div_frac    == ref_m.div_frac);
      assert (dut.out_base    == ref_m.out_base);
      assert (dut.out_count   == ref_m.out_count);
      assert (dut.set_base    == ref_m.set_base);
      assert (dut.set_count   == ref_m.set_count);
      assert (dut.side_base   == ref_m.side_base);
      assert (dut.side_count  == ref_m.side_count);
      assert (dut.side_opt    == ref_m.side_opt);
      assert (dut.side_pindir == ref_m.side_pindir);
      assert (dut.in_base     == ref_m.in_base);
      assert (dut.out_shr     == ref_m.out_shr);
      assert (dut.in_shr      == ref_m.in_shr);
      assert (dut.autopull    == ref_m.autopull);
      assert (dut.autopush    == ref_m.autopush);
      assert (dut.fjoin       == ref_m.fjoin);
      assert (dut.pull_thresh == ref_m.pull_thresh);
      assert (dut.push_thresh == ref_m.push_thresh);
      assert (dut.entry       == ref_m.entry);
      assert (dut.wrap_bottom == ref_m.wrap_bottom);
      assert (dut.wrap_top    == ref_m.wrap_top);
      assert (dut.crc_poly    == ref_m.crc_poly);
      assert (dut.crc_poly_hi == ref_m.crc_poly_hi);
      assert (dut.crc_w       == ref_m.crc_w);
      assert (dut.in_tap      == ref_m.in_tap);
      assert (dut.out_tap     == ref_m.out_tap);

      // 3. Architectural core state (including retimed dut.crc_eff === immediate ref_m.crc!)
      assert (dut.pc       == ref_m.pc);
      assert (dut.lr       == ref_m.lr);
      assert (dut.r0       == ref_m.r[0]);
      assert (dut.r1       == ref_m.r[1]);
      assert (dut.r2       == ref_m.r[2]);
      assert (dut.r3       == ref_m.r[3]);
      assert (dut.isr      == ref_m.isr);
      assert (dut.osr      == ref_m.osr);
      assert (dut.isr_cnt  == ref_m.isr_cnt);
      assert (dut.osr_cnt  == ref_m.osr_cnt);
      assert (dut.crc_eff  == ref_m.crc);
      assert (dut.z        == ref_m.z);
      assert (dut.c        == ref_m.c);
      assert (dut.t        == ref_m.t);
      assert (dut.dcnt     == ref_m.dcnt);
      assert (dut.in_wait  == ref_m.in_wait);
      assert (dut.wprev    == ref_m.wprev);
      assert (dut.wevent   == ref_m.wevent);
      assert (dut.cnt      == ref_m.cnt);
      assert (dut.tcnt     == ref_m.tcnt);
      assert (dut.facc     == ref_m.facc);
      assert (dut.halted   == ref_m.halted);
      assert (dut.fault    == ref_m.fault);
      assert (dut.stalled  == ref_m.stalled);
      assert (dut.tbl_pend == ref_m.tbl_pend);

      // 4. Host RX read-ahead reservation state & bounds
      assert (dut.res_n <= 2'd2);
      assert (dut.res_n == ref_m.res_n);
      assert (dut.res_v == ref_m.res_v);
      assert (dut.isr_cnt <= 6'd32);
      assert (dut.osr_cnt <= 6'd32);

      // 5. FIFO levels, circular pointer invariant & every valid queued word
      //    (latch circular buffer === independent shift-down queue)
      assert (dut.u_fifos.txf.cnt <= DEPTH[FIFO_LOG2:0]);
      assert (dut.u_fifos.txf.cnt[FIFO_LOG2-1:0] == (dut.u_fifos.txf.wr - dut.u_fifos.txf.rd));
      assert (dut.u_fifos.rxf.cnt <= DEPTH[FIFO_LOG2:0]);
      assert (dut.u_fifos.rxf.cnt[FIFO_LOG2-1:0] == (dut.u_fifos.rxf.wr - dut.u_fifos.rxf.rd));
      assert (dut.txf_level == ref_m.tx_n);
      assert (dut.rxf_level == ref_m.rx_n);
      for (s = 0; s < DEPTH; s = s + 1) begin
        if (s < ref_m.tx_n)
          assert (dut.u_fifos.txf.ent[(dut.u_fifos.txf.rd + s[FIFO_LOG2-1:0]) & (DEPTH - 1)] == ref_m.tx_q[s]);
        if (s < ref_m.rx_n)
          assert (dut.u_fifos.rxf.ent[(dut.u_fifos.rxf.rd + s[FIFO_LOG2-1:0]) & (DEPTH - 1)] == ref_m.rx_q[s]);
      end

      // 6. Auxiliary ICG/latch invariants at clk==1 (inductive for pe_cg & pe_fifo latches)
      //    When clk==0, each pe_cg's en_l equals its live en input (transparent).
      if (clk) begin
        assert (dut.g_cfg_cg[0].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd0));
        assert (dut.g_cfg_cg[1].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd1));
        assert (dut.g_cfg_cg[2].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd2));
        assert (dut.g_cfg_cg[3].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd3));
        assert (dut.g_cfg_cg[4].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd4));
        assert (dut.g_cfg_cg[5].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd5));
        assert (dut.g_cfg_cg[6].u_cg.en_l == (bus_sel && bus_we && bus_off == 5'd6));
      end
    end
  end

  // Non-vacuity covers exercising EVERY opcode family & corner feature on Core 0.
  // Evaluated at the active rising clock edge (rst_n && !clk at posedge gclk) and
  // gated on dut.commit / genuine observed edge / actual non-zero transfer so stalls
  // or zero-width no-ops cannot vacuously satisfy any witness.
  always @(posedge gclk) if (rst_n && !clk && dut.exec) begin
    cover (dut.commit && instr[31:27] == 5'd0 && dut.jump && (dut.jump_target != dut.pc_seq)); // JMP taken (non-seq)
    cover (dut.commit && instr[31:27] == 5'd0 && instr[18:15] == 4'd3 && dut.jump && (dut.jr != 16'd0)); // JMP r--
    cover (dut.commit && instr[31:27] == 5'd1 && dut.in_wait && dut.w_timeout && dut.t_we && dut.t_nv); // WAIT timeout after wait
    cover (dut.commit && instr[31:27] == 5'd1 && dut.in_wait && dut.wbase &&
           (dut.wkind == 3'd2 || dut.wkind == 3'd3 || dut.wkind == 3'd4));                    // WAIT observed pin edge
    cover (dut.commit && instr[31:27] == 5'd2 && dut.in_autopush && dut.core_rxpush &&
           (dut.core_rxdata != 32'd0));                                                       // IN autopush (non-stalled transfer)
    cover (dut.commit && instr[31:27] == 5'd2 && d_lt && (line_k != 6'd0) && (line_val != 32'd0)); // IN LINE (actual transfer)
    cover (dut.commit && instr[31:27] == 5'd3 && dut.out_refill && dut.core_txpop &&
           (dut.pq_head != 32'd0));                                                           // OUT autopull (non-stalled transfer)
    cover (dut.commit && instr[31:27] == 5'd3 && d_lp && (d_lp_data != 32'd0));               // OUT LINE (actual transfer)
    cover (dut.commit && instr[31:27] == 5'd4 && dut.core_rxpush && (dut.core_rxdata != 32'd0)); // PUSH (actual transfer)
    cover (dut.commit && instr[31:27] == 5'd5 && dut.core_txpop && (dut.pq_head != 32'd0));   // PULL (actual transfer)
    cover (dut.commit && instr[31:27] == 5'd6 && instr[14:13] == 2'd2 &&
           (dut.mov_val != dut.src_val) && (dut.reg_we || dut.isr_we || dut.osr_we || dut.pw_out)); // MOV bit-reverse
    cover (dut.tbl_issue);                                                                    // MOV table read (non-cancelled)
    cover (dut.commit && instr[31:27] == 5'd7 && ((d_out_en != 32'd0) || (d_oe_en != 32'd0))); // SET (non-zero width)
    cover (dut.commit && instr[31:27] == 5'd8 && !instr[18] && dut.reg_we && (dut.reg_val != 16'd0)); // LDI
    cover (dut.commit && instr[31:27] == 5'd8 && instr[18] && dut.z_we &&
           (dut.alu_a != 16'd0) && (dut.alu_s != 16'd0));                                     // CMPW
    cover (dut.commit && instr[31:27] == 5'd9 && dut.reg_we && (dut.reg_val != 16'd0));       // ALU
    cover (dut.commit && instr[31:27] == 5'd10 && instr[18:17] == 2'd2 &&
           (d_out_en != 32'd0) && (((d_out_val ^ pin_out_cur) & d_out_en) != 32'd0));         // PIN toggle (real flip)
    cover (dut.commit && instr[31:27] == 5'd11 && instr[17] && ((d_fset != 8'd0) || (d_fclr != 8'd0))); // FLAG toggle
    cover (instr[31:27] == 5'd12 && !dut.complete);                                           // HALT
    cover (dut.commit && instr[31:27] == 5'd13 && dut.jump && dut.lr_we && (dut.jump_target != dut.pc_seq)); // CALL taken
    cover (dut.commit && instr[31:27] >= 5'd14);                                              // Reserved NOP
    cover (dut.commit && dut.crc_feed && dut.crc_pend && (dut.crc_poly_m != 32'd0));          // Back-to-back retimed CRC feeds!
    cover (dut.commit && dut.side_act && dut.pw_out && !dut.side_pindir &&
           ((dut.s_mask & dut.m_out) != 32'd0) &&
           (((dut.side_val ^ dut.pw_val_out) & dut.s_mask & dut.m_out) != 32'd0));            // Real same-pin side-set collision
    cover (dut.commit && dut.host_w && bus_off == 5'h0A && dut.reg_we && dut.reg_sel == 2'd0 &&
           (bus_wdata[15:0] != dut.reg_val));                                                 // Host write beats differing core write
  end
  always @(posedge gclk) if (rst_n && !clk) begin
    cover (dut.tbl_pend && !restart && !dut.host_pc_w && (instr != 32'd0));                   // Table-read non-zero word delivery
    cover (dut.fault && dut.halted);                                                          // Foreign-bank fetch fault
  end
endmodule
