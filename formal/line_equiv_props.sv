/*
 * Full cycle-by-cycle functional equivalence proof of src/pe_line.sv (428 lines)
 * against the independent golden reference line_equiv_ref.sv across ALL modes:
 *   - NRZ, NRZI, Manchester, reserved code=3
 *   - ones-only bit-stuffing (USB) and equal-bit stuffing (CAN)
 *   - USB SE0 + trailing IDLE EOP (endm=1), mark hold (endm=2), release (endm=0), reserved (endm=3)
 *   - differential & single-ended TX/RX
 *   - 2-entry LSB/MSB TX queue (simultaneous head_done + push, pop + push)
 *   - 32-bit RX queue (in_shr=0/1, end_pend priority over clear, start-of-cycle overflow drop)
 *   - 21-bit RTL Manchester CDR vs full 23-bit signed integer CDR
 *   - mid-frame LINECFG/LINEDIV/LINEPINS writes & disable reset (EN=0)
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module line_equiv_props (
    input wire        clk,
    input wire        cfg_we, div_we, pins_we,
    input wire [31:0] wdata,
    input wire [31:0] bypass_change,
    input wire        short_history,
    input wire [31:0] pins_in,
    input wire        rx_mid,
    input wire        push,
    input wire [31:0] push_data,
    input wire [5:0]  push_n,
    input wire        push_msb,
    input wire [5:0]  in_n,
    input wire        take
);
  reg rst_n = 1'b0;
  always @(posedge clk) rst_n <= 1'b1;

  // DUT outputs
  wire [31:0] d_r_stat, d_drv_mask, d_drv_val, d_in_val;
  wire [7:0]  d_pad_mask_d, d_pad_val_d;
  wire [4:0]  d_rx_pin;
  wire [5:0]  d_in_k;
  wire        d_room, d_in_ok, d_in_t;

  // REF outputs
  wire [31:0] r_r_stat, r_drv_mask, r_drv_val, r_in_val;
  wire [7:0]  r_pad_mask_d, r_pad_val_d;
  wire [4:0]  r_rx_pin;
  wire [5:0]  r_in_k;
  wire        r_room, r_in_ok, r_in_t;

  pe_line dut (
      .clk(clk), .rst_n(rst_n),
      .cfg_we(cfg_we), .div_we(div_we), .pins_we(pins_we), .wdata(wdata),
      .bypass_change(bypass_change), .short_history(short_history),
      .r_stat(d_r_stat), .pins_in(pins_in), .rx_mid(rx_mid), .rx_pin(d_rx_pin),
      .drv_mask(d_drv_mask), .drv_val(d_drv_val),
      .pad_mask_d(d_pad_mask_d), .pad_val_d(d_pad_val_d),
      .room(d_room), .push(push), .push_data(push_data), .push_n(push_n), .push_msb(push_msb),
      .in_n(in_n), .in_ok(d_in_ok), .in_k(d_in_k), .in_t(d_in_t),
      .in_val(d_in_val), .take(take)
  );

  line_equiv_ref refm (
      .clk(clk), .rst_n(rst_n),
      .cfg_we(cfg_we), .div_we(div_we), .pins_we(pins_we), .wdata(wdata),
      .bypass_change(bypass_change), .short_history(short_history),
      .r_stat(r_r_stat), .pins_in(pins_in), .rx_mid(rx_mid), .rx_pin(r_rx_pin),
      .drv_mask(r_drv_mask), .drv_val(r_drv_val),
      .pad_mask_d(r_pad_mask_d), .pad_val_d(r_pad_val_d),
      .room(r_room), .push(push), .push_data(push_data), .push_n(push_n), .push_msb(push_msb),
      .in_n(in_n), .in_ok(r_in_ok), .in_k(r_in_k), .in_t(r_in_t),
      .in_val(r_in_val), .take(take)
  );

  // Track previous-cycle pad lookahead to prove pad_mask_d/pad_val_d == next-cycle drv_mask/drv_val[7:0].
  reg       prev_rst = 1'b0;
  reg [7:0] prev_pad_mask_d = 8'd0;
  reg [7:0] prev_pad_val_d  = 8'd0;
  always @(posedge clk) begin
    prev_rst <= rst_n;
    if (!rst_n) begin
      prev_pad_mask_d <= 8'd0;
      prev_pad_val_d  <= 8'd0;
    end else begin
      prev_pad_mask_d <= d_pad_mask_d;
      prev_pad_val_d  <= d_pad_val_d;
    end
  end

  // Core 0 interface contract conditioned strictly on the independent golden
  // reference (r_room / r_in_ok) so a buggy DUT cannot mask itself by dropping
  // readiness on valid push/take cycles.
  always @(*) begin
    assume (!push || r_room);
    assume (!take || r_in_ok);
    assume (push_n >= 6'd1 && push_n <= 6'd32);
    assume (in_n >= 6'd1 && in_n <= 6'd32);
  end

  // Helper: slice of DUT TX queue entry matches normalized REF shift-register entry
  function automatic [31:0] dut_norm_slice(
      input [31:0] data,
      input [5:0]  n,
      input [5:0]  pos,
      input        msb_first
  );
    integer i;
    reg [5:0] rem;
    begin
      rem = n - pos;
      dut_norm_slice = 32'd0;
      for (i = 0; i < 32; i = i + 1) begin
        if (i < rem)
          dut_norm_slice[i] = msb_first ? data[n - 6'd1 - pos - i[5:0]] : data[pos + i[5:0]];
      end
    end
  endfunction

  localparam signed [22:0] Q_LO = -23'sd720720;
  localparam signed [22:0] Q_HI =  23'sd262208;

  integer k;
  always @(*) begin
    if (rst_n) begin
      // 1. ALL 11 observable outputs identical on every cycle
      assert (d_r_stat     == r_r_stat);
      assert (d_rx_pin     == r_rx_pin);
      assert (d_drv_mask   == r_drv_mask);
      assert (d_drv_val    == r_drv_val);
      assert (d_pad_mask_d == r_pad_mask_d);
      assert (d_pad_val_d  == r_pad_val_d);
      assert ((d_pad_val_d & ~d_pad_mask_d) == 8'd0);
      assert (d_room       == r_room);
      assert (d_in_ok      == r_in_ok);
      assert (d_in_k       == r_in_k);
      assert (d_in_t       == r_in_t);
      assert (d_in_val     == r_in_val);
      assert (d_in_k       <= 6'd32);
      // 1-cycle lookahead consistency for v0.4 registered pads
      if (prev_rst) begin
        assert (d_drv_mask[7:0] == prev_pad_mask_d);
        assert ((d_drv_val[7:0] & d_drv_mask[7:0]) == prev_pad_val_d);
      end
      // When disabled, active FSM flags are strictly cleared (inductive invariant)
      if (!dut.en) begin
        assert (!dut.tx_on);
        assert (!dut.rx_on);
        assert (!dut.end_pend);
      end

      // 2. Inductive refinement invariants (distinct TX queue & 23-bit CDR representations)
      assert (dut.cfg == refm.r_cfg);
      assert (dut.div == refm.r_div);
      assert (dut.txp == refm.r_txp);
      assert (dut.rxp == refm.r_rxp);

      // TX queue abstraction relation
      assert (dut.e_cnt == refm.q_cnt);
      assert (dut.e_cnt <= 2'd2);
      if (dut.e_cnt >= 2'd1) begin
        assert (dut.e_n0 >= 6'd1 && dut.e_n0 <= 6'd32);
        assert (dut.e_pos < dut.e_n0);
        assert (refm.q_rem0 == (dut.e_n0 - dut.e_pos));
        assert (refm.q_bits0 == dut_norm_slice(dut.e_data0, dut.e_n0, dut.e_pos, dut.e_msb0));
      end
      if (dut.e_cnt == 2'd2) begin
        assert (dut.e_n1 >= 6'd1 && dut.e_n1 <= 6'd32);
        assert (refm.q_rem1 == dut.e_n1);
        assert (refm.q_bits1 == dut_norm_slice(dut.e_data1, dut.e_n1, 6'd0, dut.e_msb1));
      end

      // TX FSM state lockstep
      assert (dut.tx_on    == refm.s_tx_on);
      assert (dut.eop_idle == refm.s_eop_idle);
      assert (dut.half     == refm.s_half);
      assert (dut.bit_q    == refm.s_bit);
      assert (dut.level    == refm.s_level);
      assert (dut.txn      == refm.s_txn);
      assert (dut.ending   == refm.s_ending);
      assert (dut.tcnt     == refm.s_tcnt);
      assert (dut.tfacc    == refm.s_tfacc);
      assert (dut.trun     == refm.s_trun);
      assert (dut.trunbit  == refm.s_trunbit);
      assert (dut.trunv    == refm.s_trunv);

      // RX queue & zero-padding invariant
      assert (dut.rcount == refm.rx_len);
      assert (dut.rcount <= 6'd32);
      assert (dut.rq     == refm.rx_q);
      for (k = 0; k < 32; k = k + 1) begin
        if (k >= dut.rcount) assert (dut.rq[k] == 1'b0);
      end

      // RX FSM + 21-bit-vs-23-bit Manchester CDR lockstep
      assert (dut.rx_on    == refm.s_rx_on);
      assert (dut.rlast    == refm.s_rlast);
      assert (dut.rprev    == refm.s_rprev);
      assert (dut.end_pend == refm.s_end_pend);
      assert (dut.ovf      == refm.s_ovf);
      assert (dut.rcnt     == refm.s_rcnt);
      assert (dut.mn       == refm.s_mn);
      assert (dut.mn       <= 6'd32);
      assert (refm.s_q23   == $signed({{2{dut.q[20]}}, dut.q}));
      assert (refm.s_q23   >= Q_LO && refm.s_q23 <= Q_HI);
      assert (dut.quiet    == refm.s_quiet);
      assert (dut.rrun     == refm.s_rrun);
      assert (dut.rrunbit  == refm.s_rrunbit);
      assert (dut.rrunv    == refm.s_rrunv);
      assert (dut.guard    == refm.s_guard);
      assert (dut.rx_abort == refm.s_rx_abort);
    end
  end

  // Non-vacuity cover points across every line coding, framing, and v0.4 remap mode
  always @(posedge clk) if (rst_n) begin
    // TX modes
    cover (dut.en && dut.tx_on && dut.code == 2'd0 && !dut.e_msb0 && d_drv_mask != 32'd0); // NRZ LSB
    cover (dut.en && dut.tx_on && dut.code == 2'd0 &&  dut.e_msb0 && d_drv_mask != 32'd0); // NRZ MSB
    cover (dut.en && dut.do_next && dut.code == 2'd1 && dut.k != 3'd0 && dut.trun == dut.k &&  dut.ones); // USB ones stuff
    cover (dut.en && dut.do_next && dut.code == 2'd1 && dut.k != 3'd0 && dut.trun == dut.k && !dut.ones); // CAN equal-bit stuff
    cover (dut.en && dut.tx_on && dut.eop_idle && dut.endm == 2'd1);                       // USB SE0 -> IDLE EOP
    cover (dut.en && dut.tx_on && dut.ending != 4'd0 && dut.endm == 2'd2);                 // mark-hold EOF
    cover (dut.en && dut.tx_on && dut.code == 2'd2 && dut.half && dut.diff);               // Manchester diff TX 2nd half
    cover (dut.en && dut.head_done && push);                                               // simultaneous pop-last + push
    // RX modes
    cover (dut.en && dut.rx_en && dut.code == 2'd0 && take && d_in_ok && !d_in_t && d_in_k >= 6'd2);
    cover (dut.en && dut.rx_en && dut.code == 2'd1 && dut.diff && dut.new_end && !dut.rx && !dut.rxn); // USB SE0 RX end
    cover (dut.en && take && d_in_ok && d_in_t);                                           // IN LINE consumes frame end
    cover (dut.en && dut.rx_en && dut.code == 2'd2 && dut.mn >= 6'd2);                     // Manchester RX tracking
    cover (dut.en && dut.rx_en && dut.code == 2'd2 && dut.rx_on && dut.new_end);           // Manchester RX EOF timeout
    cover (dut.en && dut.new_v && take && d_in_ok);                                        // simultaneous RX bit + take
    cover (dut.en && cfg_we && !wdata[0] && (dut.tx_on || dut.rx_on));                     // disable clears active state
    // v0.4 RX remap, guard, and truncation covers
    cover (dut.en && dut.cut);                                                             // active frame truncated by remap
    cover (dut.en && d_r_stat[21] && dut.rx_abort);                                        // guard + sticky rx_abort after cut
    cover (dut.en && dut.rx_abort && !dut.rx_wait);                                        // sticky rx_abort visible after guard clears
    cover (dut.en && dut.waiting_end);                                                     // guard holds until end_pend drained
  end
endmodule
