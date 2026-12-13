/*
 * Independent golden reference model of pe_line (docs/isa.md §4.7 / tools/pe/line.py).
 *
 * Uses intentionally distinct internal data representations from src/pe_line.sv:
 *   - TX queue entries are normalized on push into send-order shift registers
 *     (oldest unsent bit at [0], zero-padded above `rem`), shifted right by 1
 *     on each popped bit (mirroring Python `head.pop(0)`).
 *   - RX `in_val` packs bits via explicit indexed loops instead of rev32/lowmask.
 *   - Manchester CDR runs in full 23-bit signed integer arithmetic using explicit
 *     multipliers (`128*p12`, `48*p12`, `32*p12`, `64*p12`) and division-based
 *     loop gain `min(5, 1 + n / 6)`.
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module line_equiv_ref (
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
    output reg  [7:0]  pad_mask_d,
    output reg  [7:0]  pad_val_d,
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
  localparam [1:0] CODE_NRZI  = 2'd1;
  localparam [1:0] CODE_MANCH = 2'd2;

  // Configuration registers (write-only from host)
  reg [14:0] r_cfg;
  reg [31:0] r_div;
  reg [4:0]  r_txp, r_rxp;

  wire       f_en         = r_cfg[0];
  wire [1:0] f_code       = r_cfg[2:1];
  wire [2:0] f_stuff_k    = r_cfg[5:3];
  wire       f_stuff_ones = r_cfg[6];
  wire       f_diff       = r_cfg[7];
  wire [1:0] f_end        = r_cfg[9:8];
  wire [2:0] f_end_bits   = r_cfg[12:10];
  wire       f_idle       = r_cfg[13];
  wire       f_rx_en      = r_cfg[14];
  wire [3:0] sym_per_bit  = (f_code == CODE_MANCH) ? 4'd2 : 4'd1;
  wire [15:0] rx_period   = r_div[31:16];

  // Normalized TX queue (two send-order shift registers, oldest bit at [0])
  reg [31:0] q_bits0, q_bits1;
  reg [5:0]  q_rem0, q_rem1;
  reg [1:0]  q_cnt;

  // TX FSM state
  reg        s_tx_on, s_eop_idle, s_half, s_bit, s_level, s_txn;
  reg [3:0]  s_ending;
  reg [15:0] s_tcnt;
  reg [7:0]  s_tfacc;
  reg [2:0]  s_trun;
  reg        s_trunbit, s_trunv;

  // RX queue & FSM state (23-bit signed Manchester phase accumulator)
  reg [31:0] rx_q;
  reg [5:0]  rx_len;
  reg        s_rx_on, s_rlast, s_rprev, s_end_pend, s_ovf;
  reg [15:0] s_rcnt;
  reg signed [22:0] s_q23;
  reg [5:0]  s_mn;
  reg [3:0]  s_quiet;
  reg [2:0]  s_rrun;
  reg        s_rrunbit, s_rrunv;
  reg [1:0]  s_guard;
  reg        s_rx_abort;

  // Normalize pushed entry into send-order (bit 0 = first bit sent)
  function automatic [31:0] normalize_entry(
      input [31:0] data,
      input [5:0]  n,
      input        msb_first
  );
    integer i;
    begin
      normalize_entry = 32'd0;
      for (i = 0; i < 32; i = i + 1) begin
        if (i < n) begin
          normalize_entry[i] = msb_first ? data[n - 6'd1 - i[5:0]] : data[i];
        end
      end
    end
  endfunction

  // Combinational outputs (start-of-cycle view, tools/pe/line.py)
  assign rx_pin = r_rxp;
  assign room   = f_en && (q_cnt < 2'd2);

  assign in_ok  = f_en && ((rx_len >= in_n) || s_end_pend);
  assign in_k   = !f_en ? 6'd0 : (rx_len >= in_n) ? in_n : s_end_pend ? rx_len : 6'd0;
  assign in_t   = f_en && (rx_len < in_n) && s_end_pend;

  assign in_val = rx_q;

  integer pi;
  reg [31:0] dmask, dval;
  wire [4:0] txp_neg = r_txp + 5'd1;
  always @(*) begin
    dmask = 32'd0;
    dval  = 32'd0;
    if (f_en && s_tx_on) begin
      dmask[r_txp] = 1'b1;
      dval[r_txp]  = s_level;
      if (f_diff) begin
        dmask[txp_neg] = 1'b1;
        dval[txp_neg]  = s_txn;
      end
    end
  end
  assign drv_mask = dmask;
  assign drv_val  = dval;

  wire is_rx_wait = (s_guard != 2'd0);
  assign r_stat = {10'd0, f_en && is_rx_wait, s_rx_abort, s_ovf, s_end_pend, s_rx_on, s_tx_on, 2'd0, rx_len, 6'd0, q_cnt};

  // Next-state step mirroring Line.step + Line.commit in tools/pe/line.py
  reg [31:0] n_q_bits0, n_q_bits1;
  reg [5:0]  n_q_rem0, n_q_rem1;
  reg [1:0]  n_q_cnt;
  reg        n_tx_on, n_eop_idle, n_half, n_bit, n_level, n_txn;
  reg [3:0]  n_ending;
  reg [15:0] n_tcnt;
  reg [7:0]  n_tfacc;
  reg [2:0]  n_trun;
  reg        n_trunbit, n_trunv;

  reg [31:0] n_rx_q;
  reg [5:0]  n_rx_len;
  reg        n_rx_on, n_rlast, n_rprev, n_end_pend, n_ovf;
  reg [15:0] n_rcnt;
  reg signed [22:0] n_q23;
  reg [5:0]  n_mn;
  reg [3:0]  n_quiet;
  reg [2:0]  n_rrun;
  reg        n_rrunbit, n_rrunv;

  task automatic tx_reload;
    reg [8:0] acc_sum;
    begin
      acc_sum = {1'b0, n_tfacc} + {1'b0, r_div[7:0]};
      n_tfacc = acc_sum[7:0];
      n_tcnt  = {8'd0, r_div[15:8]} - 16'd1 + {15'd0, acc_sum[8]};
    end
  endtask

  task automatic tx_next_bit;
    reg have_bit;
    reg bval;
    begin
      have_bit = 1'b0;
      bval     = 1'b0;
      if (f_stuff_k != 3'd0 && n_trun == f_stuff_k) begin
        bval     = f_stuff_ones ? 1'b0 : ~n_trunbit;
        have_bit = 1'b1;
        if (f_stuff_ones) begin
          n_trun = 3'd0;
        end else begin
          n_trun    = 3'd1;
          n_trunbit = bval;
          n_trunv   = 1'b1;
        end
      end else if (n_q_cnt != 2'd0) begin
        bval     = n_q_bits0[0];
        have_bit = 1'b1;
        if (n_q_rem0 == 6'd1) begin
          n_q_bits0 = n_q_bits1;
          n_q_rem0  = n_q_rem1;
          n_q_cnt   = n_q_cnt - 2'd1;
        end else begin
          n_q_bits0 = {1'b0, n_q_bits0[31:1]};
          n_q_rem0  = n_q_rem0 - 6'd1;
        end
        if (f_stuff_ones) begin
          if (bval) n_trun = (n_trun < 3'd7) ? (n_trun + 3'd1) : 3'd7;
          else      n_trun = 3'd0;
        end else begin
          if (n_trunv && bval == n_trunbit)
            n_trun = (n_trun < 3'd7) ? (n_trun + 3'd1) : 3'd7;
          else
            n_trun = 3'd1;
          n_trunbit = bval;
          n_trunv   = 1'b1;
        end
      end else begin
        if (f_end_bits == 3'd0 || f_end == 2'd0) begin
          n_tx_on = 1'b0;
        end else begin
          n_ending = (f_code == CODE_MANCH) ? {f_end_bits, 1'b0} : {1'b0, f_end_bits};
          case (f_end)
            2'd1: begin n_level = 1'b0; n_txn = 1'b0; end
            2'd2: begin n_level = 1'b1; n_txn = 1'b0; end
            default: ;
          endcase
        end
      end
      if (have_bit) begin
        n_bit = bval;
        case (f_code)
          CODE_NRZI:  if (!bval) n_level = ~n_level;
          CODE_MANCH: begin n_half = 1'b0; n_level = ~bval; end
          default:    n_level = bval;
        endcase
        n_txn = ~n_level;
      end
    end
  endtask

  reg got_rx, got_rx_bit, got_end, got_cut;
  task automatic rx_deliver(input bval);
    reg expect_b;
    begin
      if (f_stuff_k != 3'd0 && n_rrun == f_stuff_k) begin
        expect_b = f_stuff_ones ? 1'b0 : ~n_rrunbit;
        if (bval != expect_b) begin
          n_rx_on = 1'b0;
          got_end = 1'b1;
        end else if (f_stuff_ones) begin
          n_rrun = 3'd0;
        end else begin
          n_rrun    = 3'd1;
          n_rrunbit = bval;
          n_rrunv   = 1'b1;
        end
      end else begin
        if (f_stuff_ones) begin
          if (bval) n_rrun = (n_rrun < 3'd7) ? (n_rrun + 3'd1) : 3'd7;
          else      n_rrun = 3'd0;
        end else begin
          if (n_rrunv && bval == n_rrunbit)
            n_rrun = (n_rrun < 3'd7) ? (n_rrun + 3'd1) : 3'd7;
          else
            n_rrun = 3'd1;
          n_rrunbit = bval;
          n_rrunv   = 1'b1;
        end
        got_rx     = 1'b1;
        got_rx_bit = bval;
      end
    end
  endtask

  wire rx_cur  = pins_in[r_rxp];
  wire [4:0] rx_neg_pin = r_rxp + 5'd1;
  wire rx_neg  = pins_in[rx_neg_pin];
  wire is_remap = (pins_we && (wdata[12:8] != r_rxp))
                || bypass_change[r_rxp]
                || (f_diff && (f_code != CODE_MANCH) && bypass_change[rx_neg_pin]);
  wire is_waiting_end = is_rx_wait && s_end_pend && !(take && in_ok && in_t);
  wire [1:0] next_guard = is_remap ? 2'd2
                        : (s_guard == 2'd3) ? 2'd2
                        : (((s_guard[1] && !short_history) || is_waiting_end) ? 2'd1 : 2'd0);
  wire has_e1  = (rx_mid != s_rprev);
  wire has_e2  = (rx_cur != rx_mid);
  wire has_age = has_e1 || has_e2;
  wire signed [22:0] p12_s   = $signed({11'd0, rx_period[11:0]});
  wire signed [22:0] bit_u   = p12_s * 23'sd128;
  wire signed [22:0] win_u   = (s_mn < 6'd32) ? (p12_s * 23'sd48) : (p12_s * 23'sd32);
  wire signed [22:0] end_u   = p12_s * 23'sd64;
  wire signed [22:0] age_u   = has_e1 ? 23'sd96 : 23'sd32;
  wire signed [22:0] q_plus  = s_q23 + 23'sd128;
  wire signed [22:0] err_u   = q_plus - age_u;
  wire [5:0] gain_div = s_mn / 6'd6;
  wire [2:0] gain_s = (gain_div >= 6'd4) ? 3'd5 : (3'd1 + gain_div[2:0]);
  wire signed [22:0] corr_u  = (err_u + (23'sd1 <<< (gain_s - 3'd1))) >>> gain_s;
  wire [3:0] quiet_lim = (f_stuff_k != 3'd0) ? ({1'b0, f_stuff_k} + 4'd2) : 4'd8;
  wire [5:0] consumed  = (take && in_ok) ? in_k : 6'd0;
  wire [31:0] norm_push = normalize_entry(push_data, push_n, push_msb);

  always @(*) begin
    n_q_bits0  = q_bits0;   n_q_bits1  = q_bits1;
    n_q_rem0   = q_rem0;    n_q_rem1   = q_rem1;
    n_q_cnt    = q_cnt;
    n_tx_on    = s_tx_on;   n_eop_idle = s_eop_idle;
    n_half     = s_half;    n_bit      = s_bit;
    n_level    = s_level;   n_txn      = s_txn;
    n_ending   = s_ending;  n_tcnt     = s_tcnt;
    n_tfacc    = s_tfacc;   n_trun     = s_trun;
    n_trunbit  = s_trunbit; n_trunv    = s_trunv;

    n_rx_q     = rx_q;      n_rx_len   = rx_len;
    n_rx_on    = s_rx_on;   n_rlast    = s_rlast;
    n_rprev    = s_rprev;   n_end_pend = s_end_pend;
    n_ovf      = s_ovf;     n_rcnt     = s_rcnt;
    n_q23      = s_q23;     n_mn       = s_mn;
    n_quiet    = s_quiet;   n_rrun     = s_rrun;
    n_rrunbit  = s_rrunbit; n_rrunv    = s_rrunv;

    got_rx     = 1'b0;
    got_rx_bit = 1'b0;
    got_end    = 1'b0;
    got_cut    = 1'b0;

    if (f_en) begin
      // _tx_step
      if (!s_tx_on) begin
        if (q_cnt != 2'd0) begin
          n_tx_on    = 1'b1;
          n_level    = f_idle;
          n_txn      = ~f_idle;
          n_trun     = 3'd0;
          n_trunv    = 1'b0;
          n_ending   = 4'd0;
          n_eop_idle = 1'b0;
          tx_reload();
          tx_next_bit();
        end
      end else if (s_tcnt != 16'd0) begin
        n_tcnt = s_tcnt - 16'd1;
      end else begin
        tx_reload();
        if (s_ending != 4'd0) begin
          n_ending = s_ending - 4'd1;
          if (n_ending == 4'd0) begin
            if (f_end == 2'd1 && !s_eop_idle) begin
              n_eop_idle = 1'b1;
              n_ending   = sym_per_bit;
              n_level    = f_idle;
              n_txn      = ~f_idle;
            end else begin
              n_tx_on = 1'b0;
            end
          end
        end else if (f_code == CODE_MANCH && !s_half) begin
          n_half  = 1'b1;
          n_level = s_bit;
          n_txn   = ~s_bit;
        end else begin
          tx_next_bit();
        end
      end

      // _rx_step
      if (f_rx_en && !is_rx_wait) begin
        if (!s_rx_on) begin
          if (rx_cur != s_rprev) begin
            n_rx_on = 1'b1;
            n_rrun  = 3'd0;
            n_rrunv = 1'b0;
            n_quiet = 4'd0;
            if (f_code == CODE_MANCH) begin
              n_q23 = age_u - bit_u;
              n_mn  = 6'd0;
              rx_deliver(rx_cur);
            end else begin
              n_rlast = s_rprev;
              n_rcnt  = (rx_period >> 1) - 16'd1 - {15'd0, has_e1};
            end
          end
        end else if (f_code == CODE_MANCH) begin
          if (has_age && (err_u >= -win_u)) begin
            n_q23 = q_plus - bit_u - corr_u;
            n_mn  = (s_mn < 6'd32) ? (s_mn + 6'd1) : 6'd32;
            rx_deliver(rx_cur);
          end else if (q_plus >= end_u) begin
            n_rx_on = 1'b0;
            got_end = 1'b1;
          end else begin
            n_q23 = q_plus;
          end
        end else begin
          if (rx_cur != s_rprev) begin
            n_rcnt  = (rx_period >> 1) - 16'd1 - {15'd0, has_e1};
            n_quiet = 4'd0;
          end else if (s_rcnt == 16'd0) begin
            n_rcnt = rx_period - 16'd1;
            if (f_diff && !rx_cur && !rx_neg) begin
              n_rx_on = 1'b0;
              got_end = 1'b1;
            end else begin
              n_quiet = (s_quiet < 4'd15) ? (s_quiet + 4'd1) : 4'd15;
              if (n_quiet >= quiet_lim) begin
                n_rx_on = 1'b0;
                got_end = 1'b1;
              end else begin
                n_rlast = rx_cur;
                rx_deliver((f_code == CODE_NRZI) ? (rx_cur == s_rlast) : rx_cur);
              end
            end
          end else begin
            n_rcnt = s_rcnt - 16'd1;
          end
        end
      end
      if (is_remap && n_rx_on) begin
        got_cut = 1'b1;
        got_end = 1'b1;
      end
      if (is_remap) n_rx_on = 1'b0;

      // commit
      n_rx_q   = rx_q >> consumed;
      n_rx_len = rx_len - consumed;
      if (take && in_ok && in_t) n_end_pend = 1'b0;
      if (got_rx) begin
        if (rx_len < 6'd32) begin
          n_rx_q[n_rx_len[4:0]] = got_rx_bit;
          n_rx_len              = n_rx_len + 6'd1;
        end else begin
          n_ovf = 1'b1;
        end
      end
      if (got_end) n_end_pend = 1'b1;

      if (push) begin
        if (n_q_cnt == 2'd0) begin
          n_q_bits0 = norm_push;
          n_q_rem0  = push_n;
        end else begin
          n_q_bits1 = norm_push;
          n_q_rem1  = push_n;
        end
        n_q_cnt = n_q_cnt + 2'd1;
      end
    end
  end

  // Next-cycle physical pad override lookahead (v0.4 registered pads)
  wire [4:0] ref_pos_d  = pins_we ? wdata[4:0] : r_txp;
  wire [4:0] ref_neg_d  = ref_pos_d + 5'd1;
  wire       ref_pair_d = cfg_we ? wdata[7] : f_diff;
  wire       ref_drv_d  = (cfg_we ? wdata[0] : f_en) && n_tx_on;
  always @(*) begin
    pad_mask_d = 8'd0;
    pad_val_d  = 8'd0;
    if (ref_drv_d) begin
      if (ref_pos_d < 5'd8) begin
        pad_mask_d[ref_pos_d[2:0]] = 1'b1;
        pad_val_d[ref_pos_d[2:0]]  = n_level;
      end
      if (ref_pair_d && ref_neg_d < 5'd8) begin
        pad_mask_d[ref_neg_d[2:0]] = 1'b1;
        pad_val_d[ref_neg_d[2:0]]  = n_txn;
      end
    end
  end

  // Registers
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_cfg <= 15'd0;
      r_div <= 32'd0;
      r_txp <= 5'd0;
      r_rxp <= 5'd0;
    end else begin
      if (cfg_we)  r_cfg <= wdata[14:0];
      if (div_we)  r_div <= wdata;
      if (pins_we) begin
        r_txp <= wdata[4:0];
        r_rxp <= wdata[12:8];
      end
    end
  end

  // rprev, guard, and rx_abort persistence across EN=0
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s_rprev    <= 1'b0;
      s_guard    <= 2'b11;
      s_rx_abort <= 1'b0;
    end else begin
      s_rprev <= rx_cur;
      s_guard <= next_guard;
      if (cfg_we && !wdata[0]) s_rx_abort <= 1'b0;
      else if (got_cut)        s_rx_abort <= 1'b1;
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_bits0    <= 32'd0; q_bits1    <= 32'd0;
      q_rem0     <= 6'd0;  q_rem1     <= 6'd0;
      q_cnt      <= 2'd0;
      s_tx_on    <= 1'b0;  s_eop_idle <= 1'b0;
      s_half     <= 1'b0;  s_bit      <= 1'b0;
      s_level    <= 1'b0;  s_txn      <= 1'b0;
      s_ending   <= 4'd0;  s_tcnt     <= 16'd0;
      s_tfacc    <= 8'd0;  s_trun     <= 3'd0;
      s_trunbit  <= 1'b0;  s_trunv    <= 1'b0;
      rx_q       <= 32'd0; rx_len     <= 6'd0;
      s_rx_on    <= 1'b0;  s_rlast    <= 1'b0;
      s_end_pend <= 1'b0;
      s_ovf      <= 1'b0;  s_rcnt     <= 16'd0;
      s_q23      <= 23'sd0; s_mn      <= 6'd0;
      s_quiet    <= 4'd0;  s_rrun     <= 3'd0;
      s_rrunbit  <= 1'b0;  s_rrunv    <= 1'b0;
    end else if (cfg_we && !wdata[0]) begin
      q_bits0    <= 32'd0; q_bits1    <= 32'd0;
      q_rem0     <= 6'd0;  q_rem1     <= 6'd0;
      q_cnt      <= 2'd0;
      s_tx_on    <= 1'b0;  s_eop_idle <= 1'b0;
      s_half     <= 1'b0;  s_bit      <= 1'b0;
      s_level    <= 1'b0;  s_txn      <= 1'b0;
      s_ending   <= 4'd0;  s_tcnt     <= 16'd0;
      s_tfacc    <= 8'd0;  s_trun     <= 3'd0;
      s_trunbit  <= 1'b0;  s_trunv    <= 1'b0;
      rx_q       <= 32'd0; rx_len     <= 6'd0;
      s_rx_on    <= 1'b0;  s_rlast    <= 1'b0;
      s_end_pend <= 1'b0;
      s_ovf      <= 1'b0;  s_rcnt     <= 16'd0;
      s_q23      <= 23'sd0; s_mn      <= 6'd0;
      s_quiet    <= 4'd0;  s_rrun     <= 3'd0;
      s_rrunbit  <= 1'b0;  s_rrunv    <= 1'b0;
    end else if (f_en) begin
      q_bits0    <= n_q_bits0;  q_bits1    <= n_q_bits1;
      q_rem0     <= n_q_rem0;   q_rem1     <= n_q_rem1;
      q_cnt      <= n_q_cnt;
      s_tx_on    <= n_tx_on;    s_eop_idle <= n_eop_idle;
      s_half     <= n_half;     s_bit      <= n_bit;
      s_level    <= n_level;    s_txn      <= n_txn;
      s_ending   <= n_ending;   s_tcnt     <= n_tcnt;
      s_tfacc    <= n_tfacc;    s_trun     <= n_trun;
      s_trunbit  <= n_trunbit;  s_trunv    <= n_trunv;
      rx_q       <= n_rx_q;     rx_len     <= n_rx_len;
      s_rx_on    <= n_rx_on;    s_rlast    <= n_rlast;
      s_end_pend <= n_end_pend;
      s_ovf      <= n_ovf;      s_rcnt     <= n_rcnt;
      s_q23      <= n_q23;      s_mn       <= n_mn;
      s_quiet    <= n_quiet;    s_rrun     <= n_rrun;
      s_rrunbit  <= n_rrunbit;  s_rrunv    <= n_rrunv;
    end
  end
endmodule
