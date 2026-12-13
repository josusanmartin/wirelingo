/*
 * Independent golden ISA v0.3 reference specification for one Wirelingo core
 * (written directly from docs/isa.md §4–6 — deliberately avoiding all internal
 * microarchitectural optimizations of src/pe_core.sv):
 *   - NO shared 64-bit funnel shifter (4 separate explicit IN/OUT shift paths)
 *   - NO retimed 1-cycle-delayed CRC feedback (immediate architectural MSB-first LFSR)
 *   - NO shared CMPW/ALU datapath or wref mux
 *   - NO shared pin-write rotator (explicit per-pin loop b = 0..31 with side-set precedence)
 *   - NO clock-gated ICG config registers (plain synchronous enable flops)
 *   - NO transparent latch FIFOs or circular pointers (pure shift-down reference queues)
 *
 * Proved bit-exact equivalent to src/pe_core.sv (+ pe_fifos + pe_fifo + pe_cg)
 * across ALL 2^32 instruction encodings, ALL 3 core indices (0, 1, 2), and
 * shipping FIFO depth 8 (FIFO_LOG2 = 3) via formal/core_isa.sby.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module core_isa_ref #(
    parameter [1:0] IDX = 2'd0,
    parameter FIFO_LOG2 = 3
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    input  wire        restart,
    input  wire        fifo_clear,

    output reg  [9:0]  fetch_addr,
    input  wire [31:0] instr,

    input  wire [31:0] pins_in,
    input  wire [31:0] pin_out_cur,
    output reg  [31:0] wr_out_en,
    output reg  [31:0] wr_out_val,
    output reg  [31:0] wr_oe_en,
    output reg  [31:0] wr_oe_val,

    input  wire [7:0]  flags,
    output reg  [7:0]  flag_set,
    output reg  [7:0]  flag_clr,

    input  wire        bus_sel,
    input  wire [4:0]  bus_off,
    input  wire        bus_we,
    input  wire [31:0] bus_wdata,
    input  wire        bus_commit,
    input  wire        bus_snap,
    input  wire        bus_cancel,
    output reg  [31:0] bus_rdata,

    input  wire        line_room,
    input  wire        line_ok,
    input  wire [5:0]  line_k,
    input  wire        line_t,
    input  wire [31:0] line_val,
    output reg         line_push,
    output reg  [31:0] line_push_data,
    output reg  [5:0]  line_push_n,
    output reg         line_push_msb,
    output reg  [5:0]  line_in_n,
    output reg         line_take
);
  localparam DEPTH = 1 << FIFO_LOG2;

  // Configuration registers (plain synchronous registers, no pe_cg)
  reg [15:0] div_int;
  reg [7:0]  div_frac;
  reg [4:0]  out_base, set_base, side_base, in_base;
  reg [5:0]  out_count;
  reg [2:0]  set_count, side_count;
  reg        side_opt, side_pindir;
  reg        out_shr, in_shr, autopull, autopush, fjoin;
  reg [4:0]  pull_thresh, push_thresh;
  reg [9:0]  entry, wrap_bottom, wrap_top;
  reg [15:0] crc_poly, crc_poly_hi;
  reg [4:0]  crc_w;
  reg        in_tap, out_tap;

  // Architectural core registers (un-retimed CRC!)
  reg [9:0]  pc, lr;
  reg [15:0] r [0:3];
  reg [31:0] isr, osr, crc;
  reg [5:0]  isr_cnt, osr_cnt;
  reg        z, c, t;
  reg [7:0]  dcnt;
  reg        in_wait, wprev, wevent;
  reg [15:0] cnt, tcnt;
  reg [7:0]  facc;
  reg        halted, fault, stalled, tbl_pend;

  // Plain shift-down reference FIFO queues (index 0 = head, index 1 = head2)
  reg [31:0] tx_q [0:DEPTH-1];
  reg [31:0] rx_q [0:DEPTH-1];
  reg [3:0]  tx_n, rx_n;

  // Host RX FIFO read-ahead reservations (0..2)
  reg [1:0]  res_n, res_v;

  wire [1:0]  res_real = ((res_n >= 2'd1 && res_v[0]) ? 2'd1 : 2'd0)
                       + ((res_n == 2'd2 && res_v[1]) ? 2'd1 : 2'd0);
  wire        fifo_sel = bus_sel && (bus_off == 5'h10);
  wire        rd_real  = !fjoin && (res_real < 2'd2) && (rx_n > {2'd0, res_real});
  wire [31:0] rd_word  = (res_real == 2'd0) ? rx_q[0] : rx_q[1];
  wire        host_push = fifo_sel && bus_we;
  wire        host_pop  = fifo_sel && bus_commit && (res_n != 2'd0) && res_v[0];

  wire [31:0] pull_word  = fjoin ? rx_q[0] : tx_q[0];
  wire        pull_empty = fjoin ? (rx_n == 4'd0) : (tx_n == 4'd0);
  wire        push_block = fjoin || (rx_n == DEPTH[3:0]);

  wire [5:0]  pull_th = (pull_thresh == 5'd0) ? 6'd32 : {1'b0, pull_thresh};
  wire [5:0]  push_th = (push_thresh == 5'd0) ? 6'd32 : {1'b0, push_thresh};
  wire [15:0] status16 = {1'b0, fault, halted, stalled, 1'b0, t, c, z, rx_n, tx_n};

  // Explicit bit-by-bit helpers (no shared shifters/rotators)
  function automatic [31:0] bit_mask(input [5:0] width);
    integer i;
    begin
      bit_mask = 32'd0;
      for (i = 0; i < 32; i = i + 1)
        if (i < width) bit_mask[i] = 1'b1;
    end
  endfunction

  function automatic [31:0] read_pins_from(input [31:0] pins, input [4:0] base);
    integer i;
    reg [4:0] idx;
    begin
      for (i = 0; i < 32; i = i + 1) begin
        idx = base + i[4:0];
        read_pins_from[i] = pins[idx];
      end
    end
  endfunction

  function automatic [31:0] reverse32(input [31:0] v);
    integer i;
    begin
      for (i = 0; i < 32; i = i + 1)
        reverse32[i] = v[31 - i];
    end
  endfunction

  function automatic [31:0] crc_step_imm(
      input [31:0] cur_crc,
      input [4:0]  w_m1,
      input [31:0] poly_full,
      input        din
  );
    reg [31:0] mask, poly_m, shifted;
    reg        fb;
    begin
      mask    = bit_mask({1'b0, w_m1} + 6'd1);
      poly_m  = poly_full & mask;
      fb      = cur_crc[w_m1] ^ din;
      shifted = (cur_crc << 1) & mask;
      crc_step_imm = fb ? (shifted ^ poly_m) : shifted;
    end
  endfunction

  // Combinational single-step ISA evaluation
  reg         n_tx_pop, n_rx_push;
  reg  [31:0] n_rx_data;
  reg  [9:0]  n_pc, n_lr;
  reg  [15:0] n_r [0:3];
  reg  [31:0] n_isr, n_osr, n_crc;
  reg  [5:0]  n_isr_cnt, n_osr_cnt;
  reg         n_z, n_c, n_t;
  reg  [7:0]  n_dcnt;
  reg         n_in_wait, n_wprev, n_wevent;
  reg  [15:0] n_cnt, n_tcnt;
  reg  [7:0]  n_facc;
  reg         n_halted, n_fault, n_stalled, n_tbl_pend;

  // Instruction field decode (docs/isa.md §5)
  wire [4:0]  op = instr[31:27];
  wire [7:0]  sd = instr[26:19];
  wire [18:0] x  = instr[18:0];

  function automatic [31:0] read_src(input [3:0] code);
    begin
      case (code)
        4'd0:  read_src = {16'd0, r[0]};
        4'd1:  read_src = {16'd0, r[1]};
        4'd2:  read_src = {16'd0, r[2]};
        4'd3:  read_src = {16'd0, r[3]};
        4'd4:  read_src = read_pins_from(pins_in, in_base);
        4'd6:  read_src = isr;
        4'd7:  read_src = osr;
        4'd9:  read_src = {21'd0, status16[10:0]};
        4'd10: read_src = {24'd0, flags};
        4'd11: read_src = {22'd0, pc};
        4'd12: read_src = crc;
        4'd14: read_src = {22'd0, lr};
        4'd15: read_src = {16'd0, tcnt};
        default: read_src = 32'd0;
      endcase
    end
  endfunction

  integer b;
  always @(*) begin : isa_step
    reg        active, tick, bank_ok, can_exec, did_complete, did_jump, did_tbl;
    reg [9:0]  pc_seq, target;
    reg [8:0]  fsum;
    reg [2:0]  sc;
    reg [3:0]  dbits;
    reg [7:0]  delay_val;
    reg        side_en;
    reg [3:0]  side_v;
    reg [5:0]  cnt_field, k_in, cnt0, sum_c;
    reg [6:0]  sum7;
    reg [31:0] raw_src, in_bits, new_isr, osr0, out_val, new_osr, mval;
    reg        need_refill, do_autopush, cond_met;
    reg [2:0]  wk;
    reg [4:0]  wi;
    reg        wpin_now, wqual, wtrans, wdiff_now, wev_now, wcond, wto_now;
    reg [15:0] wref_r, wto_r, a_op, b_op, cmp_imm;
    reg [16:0] sum17;
    reg        inst_w_out, inst_w_oe;
    reg [31:0] inst_out_mask, inst_out_val, inst_oe_mask, inst_oe_val;
    reg [4:0]  pidx;
    reg [5:0]  scnt_clamped;
    reg [31:0] cmask;
    reg        host_w, host_pc_w;
    reg [31:0] pins_from_in;
    integer    bi;
    reg [31:0] line_packed;

    // Default: hold state, zero outputs
    n_pc       = pc;
    n_lr       = lr;
    n_r[0]     = r[0];
    n_r[1]     = r[1];
    n_r[2]     = r[2];
    n_r[3]     = r[3];
    n_isr      = isr;
    n_osr      = osr;
    n_crc      = crc;
    n_isr_cnt  = isr_cnt;
    n_osr_cnt  = osr_cnt;
    n_z        = z;
    n_c        = c;
    n_t        = t;
    n_dcnt     = dcnt;
    n_in_wait  = in_wait;
    n_wprev    = wprev;
    n_wevent   = wevent;
    n_cnt      = cnt;
    n_tcnt     = tcnt;
    n_facc     = facc;
    n_halted   = halted;
    n_fault    = fault;
    n_stalled  = stalled;
    n_tbl_pend = 1'b0;

    n_tx_pop   = 1'b0;
    n_rx_push  = 1'b0;
    n_rx_data  = isr;

    wr_out_en  = 32'd0;
    wr_out_val = 32'd0;
    wr_oe_en   = 32'd0;
    wr_oe_val  = 32'd0;
    flag_set   = 8'd0;
    flag_clr   = 8'd0;

    cnt_field  = (x[4:0] == 5'd0) ? 6'd32 : {1'b0, x[4:0]};
    line_push      = 1'b0;
    line_push_data = 32'd0;
    line_push_n    = cnt_field;
    line_push_msb  = !out_shr;
    line_in_n      = cnt_field;
    line_take      = 1'b0;

    // Host read mux (docs/isa.md §6.2; config 0x00..0x06 write-only)
    case (bus_off)
      5'h07: bus_rdata = crc;
      5'h08: bus_rdata = {22'd0, pc};
      5'h09: bus_rdata = {16'd0, status16};
      5'h0A: bus_rdata = {16'd0, r[0]};
      5'h0B: bus_rdata = {16'd0, r[1]};
      5'h0C: bus_rdata = {16'd0, r[2]};
      5'h0D: bus_rdata = {16'd0, r[3]};
      5'h0E: bus_rdata = isr;
      5'h0F: bus_rdata = osr;
      5'h10: bus_rdata = rd_real ? rd_word : 32'd0;
      default: bus_rdata = 32'd0;
    endcase

    host_w    = bus_sel && bus_we;
    host_pc_w = host_w && (bus_off == 5'h08);
    cmask     = bit_mask({1'b0, crc_w} + 6'd1);
    pc_seq    = (pc == wrap_top) ? wrap_bottom : (pc + 10'd1);
    active    = enable && !restart;
    tick      = (cnt == 16'd0);
    bank_ok   = (pc[9:8] == IDX);
    can_exec  = active && tick && !halted && !fault && (dcnt == 8'd0) && bank_ok && !tbl_pend;

    did_complete = 1'b0;
    did_jump     = 1'b0;
    did_tbl      = 1'b0;
    target       = x[9:0];

    inst_w_out    = 1'b0;
    inst_w_oe     = 1'b0;
    inst_out_mask = 32'd0;
    inst_out_val  = 32'd0;
    inst_oe_mask  = 32'd0;
    inst_oe_val   = 32'd0;

    pins_from_in = read_pins_from(pins_in, in_base);
    wk        = x[18:16];
    wi        = x[15:11];
    wpin_now  = pins_in[wi];
    wqual     = !x[6] || (pins_in[x[4:0]] == x[5]);
    wtrans    = (wk == 3'd2) ? (!wprev && wpin_now) :
                (wk == 3'd3) ? (wprev && !wpin_now) : (wprev != wpin_now);
    wref_r    = r[x[15:14]];
    wdiff_now = |((pins_from_in[7:0] ^ wref_r[7:0]) & x[7:0]);
    wev_now   = wevent || ((wk == 3'd7) ? wdiff_now : (wtrans && wqual));

    // Pending table read lands into OSR first (overridden only by restart)
    if (tbl_pend) begin
      n_osr     = instr;
      n_osr_cnt = 6'd0;
    end

    if (restart) begin
      n_isr     = 32'd0;
      n_osr     = 32'd0;
      n_isr_cnt = 6'd0;
      n_osr_cnt = 6'd32;
      n_z       = 1'b0;
      n_c       = 1'b0;
      n_t       = 1'b0;
      n_dcnt    = 8'd0;
      n_in_wait = 1'b0;
      n_wprev   = 1'b0;
      n_wevent  = 1'b0;
      n_cnt     = 16'd0;
      n_facc    = 8'd0;
      n_halted  = 1'b0;
      n_fault   = 1'b0;
      n_stalled = 1'b0;
      n_tcnt    = 16'd0;
    end else if (active) begin
      // Fractional divider & tick counter
      fsum = {1'b0, facc} + {1'b0, div_frac};
      if (tick) begin
        n_cnt  = div_int - 16'd1 + {15'd0, fsum[8]};
        n_facc = fsum[7:0];
        n_tcnt = tcnt + 16'd1;
      end else begin
        n_cnt = cnt - 16'd1;
      end

      // Sticky edge/diff detector runs every active clock while waiting
      if (in_wait) begin
        n_wevent = wev_now;
        n_wprev  = wpin_now;
      end

      if (tick && !halted && !fault) begin
        if (tbl_pend) begin
          // Table-read delivery tick: do not execute or decrement delay
        end else if (dcnt != 8'd0) begin
          n_dcnt = dcnt - 8'd1;
        end else if (!bank_ok) begin
          n_fault   = 1'b1;
          n_halted  = 1'b1;
          n_stalled = 1'b0;
        end else begin
          // Decode & execute one instruction (all 32 opcode values handled)
          did_complete = 1'b1;
          n_in_wait    = 1'b0;

          case (op)
            // 0: JMP, 13: CALL
            5'd0, 5'd13: begin
              case (x[18:15])
                4'd0:  cond_met = (x[14:10] != 5'd1) || !t;
                4'd1:  cond_met = (r[x[11:10]] == 16'd0);
                4'd2:  cond_met = (r[x[11:10]] != 16'd0);
                4'd3:  cond_met = (r[x[11:10]] != 16'd0);
                4'd4:  cond_met = pins_in[x[14:10]];
                4'd5:  cond_met = !pins_in[x[14:10]];
                4'd6:  cond_met = z;
                4'd7:  cond_met = !z;
                4'd8:  cond_met = c;
                4'd9:  cond_met = !c;
                4'd10: cond_met = t;
                4'd11: cond_met = (osr_cnt < pull_th);
                4'd12: cond_met = !pull_empty;
                4'd13: cond_met = push_block;
                4'd14: cond_met = flags[x[12:10]];
                default: cond_met = !flags[x[12:10]];
              endcase
              if (x[18:15] == 4'd3)
                n_r[x[11:10]] = r[x[11:10]] - 16'd1;
              if (cond_met) begin
                did_jump = 1'b1;
                target   = x[9:0];
                if (op == 5'd13) n_lr = pc_seq;
              end
            end

            // 1: WAIT
            5'd1: begin
              case (wk)
                3'd0: wcond = wpin_now && wqual;
                3'd1: wcond = !wpin_now && wqual;
                3'd2, 3'd3, 3'd4: wcond = in_wait && wev_now;
                3'd5: wcond = flags[wi[2:0]] && wqual;
                3'd6: wcond = !flags[wi[2:0]] && wqual;
                default: wcond = in_wait ? wev_now : wdiff_now;
              endcase
              wto_r   = r[x[9:8]];
              wto_now = !wcond && x[10] && (wto_r == 16'd0);
              if (wcond) begin
                if (x[10]) n_t = 1'b0;
                if (wk == 3'd5 && x[7]) flag_clr = 8'd1 << wi[2:0];
              end else if (wto_now) begin
                n_t = 1'b1;
              end else begin
                did_complete = 1'b0;
                n_in_wait    = 1'b1;
                if (!in_wait) begin
                  n_wprev  = wpin_now;
                  n_wevent = 1'b0;
                end
                if (x[10]) n_r[x[9:8]] = wto_r - 16'd1;
              end
            end

            // 2: IN (explicit left & right shifters, no funnel shifter)
            5'd2: begin
              if (IDX == 2'd0 && x[18:15] == 4'd13) begin
                // IN LINE (v0.4: line_val is raw queue, oldest bit at [0]; consume only k_in bits)
                k_in        = line_k;
                line_packed = 32'd0;
                for (bi = 0; bi < 32; bi = bi + 1) begin
                  if (bi < k_in) begin
                    if (in_shr) line_packed[bi] = line_val[bi];
                    else        line_packed[k_in - 6'd1 - bi[5:0]] = line_val[bi];
                  end
                end
                in_bits = line_packed;
                if (in_shr) begin
                  if (k_in >= 6'd32) new_isr = in_bits;
                  else if (k_in == 6'd0) new_isr = isr;
                  else new_isr = (isr >> k_in) | (in_bits << (6'd32 - k_in));
                end else begin
                  if (k_in >= 6'd32) new_isr = in_bits;
                  else new_isr = (isr << k_in) | in_bits;
                end
                sum7        = {1'b0, isr_cnt} + {1'b0, k_in};
                sum_c       = (sum7 > 7'd32) ? 6'd32 : sum7[5:0];
                do_autopush = autopush && (sum_c >= push_th);
                if (!line_ok || (do_autopush && push_block)) begin
                  did_complete = 1'b0;
                end else begin
                  line_take = 1'b1;
                  n_t       = line_t;
                  if (do_autopush) begin
                    n_rx_push = 1'b1;
                    n_rx_data = new_isr;
                    n_isr     = 32'd0;
                    n_isr_cnt = 6'd0;
                  end else begin
                    n_isr     = new_isr;
                    n_isr_cnt = sum_c;
                  end
                  if (in_tap && cnt_field == 6'd1 && k_in == 6'd1)
                    n_crc = crc_step_imm(crc, crc_w, {crc_poly_hi, crc_poly}, in_bits[0]);
                end
              end else begin
                raw_src = read_src(x[18:15]);
                in_bits = raw_src & bit_mask(cnt_field);
                if (in_shr) begin
                  if (cnt_field == 6'd32) new_isr = in_bits;
                  else new_isr = (isr >> cnt_field) | (in_bits << (6'd32 - cnt_field));
                end else begin
                  if (cnt_field == 6'd32) new_isr = in_bits;
                  else new_isr = (isr << cnt_field) | in_bits;
                end
                sum7        = {1'b0, isr_cnt} + {1'b0, cnt_field};
                sum_c       = (sum7 > 7'd32) ? 6'd32 : sum7[5:0];
                do_autopush = autopush && (sum_c >= push_th);
                if (do_autopush && push_block) begin
                  did_complete = 1'b0;
                end else begin
                  if (do_autopush) begin
                    n_rx_push = 1'b1;
                    n_rx_data = new_isr;
                    n_isr     = 32'd0;
                    n_isr_cnt = 6'd0;
                  end else begin
                    n_isr     = new_isr;
                    n_isr_cnt = sum_c;
                  end
                  if (in_tap && cnt_field == 6'd1)
                    n_crc = crc_step_imm(crc, crc_w, {crc_poly_hi, crc_poly}, in_bits[0]);
                end
              end
            end

            // 3: OUT (explicit left & right shifters, no funnel shifter)
            5'd3: begin
              need_refill = autopull && (osr_cnt >= pull_th);
              if ((IDX == 2'd0 && x[18:15] == 4'd13 && !line_room) || (need_refill && pull_empty)) begin
                did_complete = 1'b0;
              end else begin
                osr0 = need_refill ? pull_word : osr;
                cnt0 = need_refill ? 6'd0 : osr_cnt;
                if (out_shr) begin
                  out_val = osr0 & bit_mask(cnt_field);
                  new_osr = (cnt_field == 6'd32) ? 32'd0 : (osr0 >> cnt_field);
                end else begin
                  out_val = (cnt_field == 6'd32) ? osr0 : (osr0 >> (6'd32 - cnt_field));
                  new_osr = (cnt_field == 6'd32) ? 32'd0 : (osr0 << cnt_field);
                end
                sum7      = {1'b0, cnt0} + {1'b0, cnt_field};
                n_tx_pop  = need_refill;
                n_osr     = new_osr;
                n_osr_cnt = (sum7 > 7'd32) ? 6'd32 : sum7[5:0];
                if (out_tap && cnt_field == 6'd1)
                  n_crc = crc_step_imm(crc, crc_w, {crc_poly_hi, crc_poly}, out_val[0]);
                if (IDX == 2'd0 && x[18:15] == 4'd13) begin
                  line_push      = 1'b1;
                  line_push_data = out_val;
                end
                case (x[18:15])
                  4'd0, 4'd1, 4'd2, 4'd3: n_r[x[16:15]] = out_val[15:0];
                  4'd4: begin
                    inst_w_out = 1'b1;
                    for (b = 0; b < 32; b = b + 1)
                      if (b < out_count) begin
                        pidx = out_base + b[4:0];
                        inst_out_mask[pidx] = 1'b1;
                        inst_out_val[pidx]  = out_val[b];
                      end
                  end
                  4'd5: begin
                    inst_w_oe = 1'b1;
                    for (b = 0; b < 32; b = b + 1)
                      if (b < out_count) begin
                        pidx = out_base + b[4:0];
                        inst_oe_mask[pidx] = 1'b1;
                        inst_oe_val[pidx]  = out_val[b];
                      end
                  end
                  4'd6: begin n_isr = out_val; n_isr_cnt = cnt_field; end
                  4'd11: begin did_jump = 1'b1; target = {pc[9:8], out_val[7:0]}; end
                  4'd12: n_crc = out_val & cmask; // OUT CRC overrides same-cycle out_tap feed
                  default: ;
                endcase
              end
            end

            // 4: PUSH
            5'd4: begin
              if (x[18] && isr_cnt < push_th) begin
                // iffull not met: NOP
              end else if (push_block) begin
                if (x[17]) did_complete = 1'b0;
                else begin n_isr = 32'd0; n_isr_cnt = 6'd0; end
              end else begin
                n_rx_push = 1'b1;
                n_rx_data = isr;
                n_isr     = 32'd0;
                n_isr_cnt = 6'd0;
              end
            end

            // 5: PULL
            5'd5: begin
              if (x[18] && osr_cnt < pull_th) begin
                // ifempty not met: NOP
              end else if (pull_empty) begin
                if (x[17]) did_complete = 1'b0;
                else begin n_osr = {16'd0, r[0]}; n_osr_cnt = 6'd0; end
              end else begin
                n_tx_pop  = 1'b1;
                n_osr     = pull_word;
                n_osr_cnt = 6'd0;
              end
            end

            // 6: MOV (incl. mop==3 bank-local table read)
            5'd6: begin
              raw_src = read_src(x[12:9]);
              case (x[14:13])
                2'd1:    mval = ~raw_src;
                2'd2:    mval = reverse32(raw_src);
                default: mval = raw_src;
              endcase
              if (x[14:13] == 2'd3) begin
                did_jump = 1'b1;
                target   = {pc[9:8], mval[7:0]};
                did_tbl  = 1'b1;
              end else case (x[18:15])
                4'd0, 4'd1, 4'd2, 4'd3: n_r[x[16:15]] = mval[15:0];
                4'd4: begin
                  inst_w_out = 1'b1;
                  for (b = 0; b < 32; b = b + 1)
                    if (b < out_count) begin
                      pidx = out_base + b[4:0];
                      inst_out_mask[pidx] = 1'b1;
                      inst_out_val[pidx]  = mval[b];
                    end
                end
                4'd5: begin
                  inst_w_oe = 1'b1;
                  for (b = 0; b < 32; b = b + 1)
                    if (b < out_count) begin
                      pidx = out_base + b[4:0];
                      inst_oe_mask[pidx] = 1'b1;
                      inst_oe_val[pidx]  = mval[b];
                    end
                end
                4'd6:  begin n_isr = mval; n_isr_cnt = 6'd0; end
                4'd7:  begin n_osr = mval; n_osr_cnt = 6'd0; end
                4'd11: begin did_jump = 1'b1; target = {pc[9:8], mval[7:0]}; end
                4'd12: n_crc = mval & cmask;
                4'd14: n_lr  = mval[9:0];
                default: ;
              endcase
            end

            // 7: SET
            5'd7: begin
              scnt_clamped = (set_count > 3'd5) ? 6'd5 : {3'd0, set_count};
              if (!x[18]) begin
                inst_w_out = 1'b1;
                for (b = 0; b < 5; b = b + 1)
                  if (b < scnt_clamped) begin
                    pidx = set_base + b[4:0];
                    inst_out_mask[pidx] = 1'b1;
                    inst_out_val[pidx]  = x[b];
                  end
              end else begin
                inst_w_oe = 1'b1;
                for (b = 0; b < 5; b = b + 1)
                  if (b < scnt_clamped) begin
                    pidx = set_base + b[4:0];
                    inst_oe_mask[pidx] = 1'b1;
                    inst_oe_val[pidx]  = x[b];
                  end
              end
            end

            // 8: LDI (x[18]==0) / CMPW (x[18]==1) — separate from ALU
            5'd8: begin
              if (x[18]) begin
                a_op    = r[x[15:14]];
                cmp_imm = {x[17:16], x[13:0]};
                n_z     = (a_op == cmp_imm);
                n_c     = (a_op < cmp_imm);
              end else begin
                n_r[x[17:16]] = x[15:0];
              end
            end

            // 9: ALU
            5'd9: begin
              a_op = r[x[15:14]];
              b_op = x[13] ? {3'd0, x[12:0]} : r[x[1:0]];
              case (x[18:16])
                3'd0: begin
                  sum17 = {1'b0, a_op} + {1'b0, b_op};
                  n_r[x[15:14]] = sum17[15:0];
                  n_z = (sum17[15:0] == 16'd0);
                  n_c = sum17[16];
                end
                3'd1: begin
                  n_r[x[15:14]] = a_op - b_op;
                  n_z = (a_op == b_op);
                  n_c = (a_op < b_op);
                end
                3'd2: begin
                  n_r[x[15:14]] = a_op & b_op;
                  n_z = ((a_op & b_op) == 16'd0);
                  n_c = 1'b0;
                end
                3'd3: begin
                  n_r[x[15:14]] = a_op | b_op;
                  n_z = ((a_op | b_op) == 16'd0);
                  n_c = 1'b0;
                end
                3'd4: begin
                  n_r[x[15:14]] = a_op ^ b_op;
                  n_z = ((a_op ^ b_op) == 16'd0);
                  n_c = 1'b0;
                end
                3'd5: begin
                  n_r[x[15:14]] = a_op << b_op[3:0];
                  n_z = ((a_op << b_op[3:0]) == 16'd0);
                  n_c = 1'b0;
                end
                3'd6: begin
                  n_r[x[15:14]] = a_op >> b_op[3:0];
                  n_z = ((a_op >> b_op[3:0]) == 16'd0);
                  n_c = 1'b0;
                end
                default: begin // 7: CMP
                  n_z = (a_op == b_op);
                  n_c = (a_op < b_op);
                end
              endcase
            end

            // 10: PIN (lo, hi, tog, in)
            5'd10: begin
              case (x[18:17])
                2'd0: begin
                  inst_w_out = 1'b1; inst_out_mask[x[4:0]] = 1'b1; inst_out_val[x[4:0]] = 1'b0;
                  inst_w_oe  = 1'b1; inst_oe_mask[x[4:0]]  = 1'b1; inst_oe_val[x[4:0]]  = 1'b1;
                end
                2'd1: begin
                  inst_w_out = 1'b1; inst_out_mask[x[4:0]] = 1'b1; inst_out_val[x[4:0]] = 1'b1;
                  inst_w_oe  = 1'b1; inst_oe_mask[x[4:0]]  = 1'b1; inst_oe_val[x[4:0]]  = 1'b1;
                end
                2'd2: begin
                  inst_w_out = 1'b1; inst_out_mask[x[4:0]] = 1'b1; inst_out_val[x[4:0]] = !pin_out_cur[x[4:0]];
                end
                default: begin
                  inst_w_oe  = 1'b1; inst_oe_mask[x[4:0]]  = 1'b1; inst_oe_val[x[4:0]]  = 1'b0;
                end
              endcase
            end

            // 11: FLAG (set, clr, toggle)
            5'd11: begin
              if (x[17] ? flags[x[2:0]] : x[18]) flag_clr = 8'd1 << x[2:0];
              else flag_set = 8'd1 << x[2:0];
            end

            // 12: HALT
            5'd12: begin
              did_complete = 1'b0;
              n_halted     = 1'b1;
            end

            // 14..31: Reserved NOP
            default: ;
          endcase

          n_stalled = !did_complete && (op != 5'd12);

          // Side-set & delay split (side-set fires on EVERY attempt, even stalls/HALT;
          // overrides instruction pin writes on overlapping pins)
          sc        = (side_count > 3'd4) ? 3'd4 : side_count;
          dbits     = 4'd8 - {1'b0, sc} - {3'd0, side_opt};
          delay_val = sd & ((8'd1 << dbits) - 8'd1);
          side_en   = side_opt ? sd[7] : 1'b1;
          side_v    = (sd >> dbits) & ((8'd1 << sc) - 8'd1);

          if (did_complete) n_dcnt = delay_val;

          if (inst_w_out) begin
            wr_out_en  = inst_out_mask;
            wr_out_val = inst_out_val;
          end
          if (inst_w_oe) begin
            wr_oe_en  = inst_oe_mask;
            wr_oe_val = inst_oe_val;
          end
          if (sc != 3'd0 && side_en) begin
            for (b = 0; b < 4; b = b + 1)
              if (b < sc) begin
                pidx = side_base + b[4:0];
                if (!side_pindir) begin
                  wr_out_en[pidx]  = 1'b1;
                  wr_out_val[pidx] = side_v[b];
                end else begin
                  wr_oe_en[pidx]   = 1'b1;
                  wr_oe_val[pidx]  = side_v[b];
                end
              end
          end
        end
      end
    end

    // Fetch address & next PC
    fetch_addr = restart      ? entry :
                 host_pc_w    ? bus_wdata[9:0] :
                 did_complete ? (did_jump ? target : pc_seq) : pc;
    n_tbl_pend = did_complete && did_tbl && !host_pc_w;
    n_pc       = n_tbl_pend ? pc_seq : fetch_addr;

    // Host MMIO writes override core writes in the same cycle
    if (host_w) begin
      case (bus_off)
        5'h08: begin n_dcnt = 8'd0; n_in_wait = 1'b0; end
        5'h0A: n_r[0] = bus_wdata[15:0];
        5'h0B: n_r[1] = bus_wdata[15:0];
        5'h0C: n_r[2] = bus_wdata[15:0];
        5'h0D: n_r[3] = bus_wdata[15:0];
        5'h07: n_crc  = {crc_w[4] ? bus_wdata[31:16] : 16'd0, bus_wdata[15:0]};
        default: ;
      endcase
    end
  end

  // Combinational FIFO next-step control (zero async-reset warnings)
  wire        q_xfer    = fjoin && (tx_n != 4'd0) && (rx_n < DEPTH[3:0]);
  wire        q_tx_push = host_push && (tx_n < DEPTH[3:0]);
  wire        q_tx_pop  = (fjoin ? q_xfer : n_tx_pop) && (tx_n != 4'd0);
  wire        q_rx_push = (fjoin ? q_xfer : n_rx_push) && (rx_n < DEPTH[3:0]);
  wire        q_rx_pop  = (fjoin ? n_tx_pop : host_pop) && (rx_n != 4'd0);
  wire [31:0] q_rx_din  = fjoin ? tx_q[0] : n_rx_data;
  wire [3:0]  q_tx_ap   = q_tx_pop ? (tx_n - 4'd1) : tx_n;
  wire [3:0]  q_rx_ap   = q_rx_pop ? (rx_n - 4'd1) : rx_n;

  // Sequential update (including pure shift-down FIFO queues)
  integer qi;
  always @(posedge clk or negedge rst_n) begin : seq_upd
    if (!rst_n) begin
      div_int     <= 16'd1;
      div_frac    <= 8'd0;
      out_base    <= 5'd0;
      out_count   <= 6'd0;
      set_base    <= 5'd0;
      set_count   <= 3'd0;
      side_base   <= 5'd0;
      side_count  <= 3'd0;
      side_opt    <= 1'b0;
      side_pindir <= 1'b0;
      in_base     <= 5'd0;
      out_shr     <= 1'b0;
      in_shr      <= 1'b0;
      autopull    <= 1'b0;
      autopush    <= 1'b0;
      fjoin       <= 1'b0;
      pull_thresh <= 5'd0;
      push_thresh <= 5'd0;
      entry       <= {IDX, 8'd0};
      wrap_bottom <= 10'd0;
      wrap_top    <= 10'd1023;
      crc_poly    <= 16'd0;
      crc_poly_hi <= 16'd0;
      crc_w       <= 5'd0;
      in_tap      <= 1'b0;
      out_tap     <= 1'b0;

      pc       <= {IDX, 8'd0};
      lr       <= 10'd0;
      r[0]     <= 16'd0;
      r[1]     <= 16'd0;
      r[2]     <= 16'd0;
      r[3]     <= 16'd0;
      isr      <= 32'd0;
      osr      <= 32'd0;
      crc      <= 32'd0;
      isr_cnt  <= 6'd0;
      osr_cnt  <= 6'd32;
      z        <= 1'b0;
      c        <= 1'b0;
      t        <= 1'b0;
      dcnt     <= 8'd0;
      in_wait  <= 1'b0;
      wprev    <= 1'b0;
      wevent   <= 1'b0;
      cnt      <= 16'd0;
      tcnt     <= 16'd0;
      facc     <= 8'd0;
      halted   <= 1'b0;
      fault    <= 1'b0;
      stalled  <= 1'b0;
      tbl_pend <= 1'b0;

      tx_n  <= 4'd0;
      rx_n  <= 4'd0;
      res_n <= 2'd0;
      res_v <= 2'd0;
      for (qi = 0; qi < DEPTH; qi = qi + 1) begin
        tx_q[qi] <= 32'd0;
        rx_q[qi] <= 32'd0;
      end
    end else begin
      // Config registers (plain synchronous writes)
      if (bus_sel && bus_we) begin
        case (bus_off)
          5'h00: {div_int, div_frac} <= bus_wdata[23:0];
          5'h01: {out_base, out_count, set_base, set_count} <=
                   {bus_wdata[4:0], bus_wdata[13:8], bus_wdata[20:16], bus_wdata[26:24]};
          5'h02: {side_base, side_count, side_opt, side_pindir, in_base} <=
                   {bus_wdata[4:0], bus_wdata[10:8], bus_wdata[12], bus_wdata[13], bus_wdata[20:16]};
          5'h03: {out_shr, in_shr, autopull, autopush, fjoin, pull_thresh, push_thresh} <=
                   {bus_wdata[0], bus_wdata[1], bus_wdata[2], bus_wdata[3], bus_wdata[4],
                    bus_wdata[12:8], bus_wdata[20:16]};
          5'h04: entry <= bus_wdata[9:0];
          5'h05: {wrap_bottom, wrap_top} <= {bus_wdata[9:0], bus_wdata[25:16]};
          5'h06: {crc_poly, crc_w, in_tap, out_tap} <=
                   {bus_wdata[15:0], bus_wdata[23], bus_wdata[19:16], bus_wdata[20], bus_wdata[21]};
          5'h11: crc_poly_hi <= bus_wdata[15:0];
          default: ;
        endcase
      end

      // Architectural core state
      pc       <= n_pc;
      lr       <= n_lr;
      r[0]     <= n_r[0];
      r[1]     <= n_r[1];
      r[2]     <= n_r[2];
      r[3]     <= n_r[3];
      isr      <= n_isr;
      osr      <= n_osr;
      crc      <= n_crc;
      isr_cnt  <= n_isr_cnt;
      osr_cnt  <= n_osr_cnt;
      z        <= n_z;
      c        <= n_c;
      t        <= n_t;
      dcnt     <= n_dcnt;
      in_wait  <= n_in_wait;
      wprev    <= n_wprev;
      wevent   <= n_wevent;
      cnt      <= n_cnt;
      tcnt     <= n_tcnt;
      facc     <= n_facc;
      halted   <= n_halted;
      fault    <= n_fault;
      stalled  <= n_stalled;
      tbl_pend <= n_tbl_pend;

      // Host read-ahead reservations
      if (bus_cancel || fifo_clear) begin
        res_n <= 2'd0;
      end else if (fifo_sel && bus_commit && res_n != 2'd0) begin
        res_n <= res_n - 2'd1;
        res_v <= {1'b0, res_v[1]};
      end else if (fifo_sel && bus_snap && res_n != 2'd2) begin
        res_n <= res_n + 2'd1;
        if (res_n == 2'd0) res_v[0] <= rd_real;
        else res_v[1] <= rd_real;
      end

      // Shift-down FIFO queues (full/empty judged on start-of-cycle levels per §5)
      if (fifo_clear) begin
        tx_n <= 4'd0;
        rx_n <= 4'd0;
      end else begin
        if (q_tx_pop) begin
          for (qi = 0; qi < DEPTH - 1; qi = qi + 1)
            tx_q[qi] <= tx_q[qi + 1];
        end
        if (q_tx_push)
          tx_q[q_tx_ap[FIFO_LOG2-1:0]] <= bus_wdata;
        tx_n <= q_tx_ap + {3'd0, q_tx_push};

        if (q_rx_pop) begin
          for (qi = 0; qi < DEPTH - 1; qi = qi + 1)
            rx_q[qi] <= rx_q[qi + 1];
        end
        if (q_rx_push)
          rx_q[q_rx_ap[FIFO_LOG2-1:0]] <= q_rx_din;
        rx_n <= q_rx_ap + {3'd0, q_rx_push};
      end
    end
  end
endmodule
