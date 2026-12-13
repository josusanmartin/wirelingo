/*
 * Independent golden reference model of src/pe_chip.sv MMIO register file,
 * address decoder, cross-core flags F0..F7, pin ownership / open-drain / virtual
 * pins V0..V7, SYNC_BYPASS 2-flop input sync, and falling-edge rx_mid sampler
 * for the shipping 8x4 chip (BANK_AW=8, NCORES=3, NBANKS=3, FIFO_LOG2=3,
 * CHIP_ID=0x50453303). Uses direct synchronous enables (no clock-gating latches).
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module chip_mmio_ref (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [4:0]  ui_in,
    input  wire [7:0]  uio_in,
    input  wire [15:0] bus_addr,
    input  wire        bus_we,
    input  wire [31:0] bus_wdata,
    // Shared symbolic outputs from cores 0..2 and line unit
    input  wire [31:0] c0_out_en, c0_out_val, c0_oe_en, c0_oe_val, c0_rdata,
    input  wire [31:0] c1_out_en, c1_out_val, c1_oe_en, c1_oe_val, c1_rdata,
    input  wire [31:0] c2_out_en, c2_out_val, c2_oe_en, c2_oe_val, c2_rdata,
    input  wire [7:0]  c0_fset, c0_fclr, c1_fset, c1_fclr, c2_fset, c2_fclr,
    input  wire [31:0] line_r_stat, line_mask, line_val_o,
    input  wire [4:0]  line_rxp,
    input  wire [7:0]  line_pad_mask_d, line_pad_val_d,
    // Reference outputs
    output wire [6:0]  uo_out,
    output wire [7:0]  uio_out,
    output wire [7:0]  uio_oe,
    output reg  [31:0] bus_rdata,
    output wire        quad_en,
    output wire [31:0] pins_in,
    output wire        line_rx_mid,
    output wire [31:0] changed_pad_o,
    output wire        short_history_o,
    output wire [3:0]  enable_o,
    output wire [3:0]  restart_o,
    output wire [3:0]  fclear_o,
    output wire [7:0]  flags_o,
    output wire [31:0] pin_out_o,
    output wire [7:0]  pin_oe_o,
    output wire        imem_we_o,
    output wire        line_cfg_we_o,
    output wire        line_div_we_o,
    output wire        line_pins_we_o,
    output wire [2:0]  core_bus_sel_o
);
  localparam [31:0] SHIPPING_CHIP_ID = 32'h5045_3304;

  // Global registers (all direct synchronous DFFs with async active-low reset)
  reg [3:0]  r_enable;
  reg        r_ctrl_pend;
  reg [3:0]  r_ctrl_en, r_ctrl_rst, r_ctrl_fclr;
  reg        r_quad_en;
  reg [7:0]  r_flags;
  reg [12:0] r_sync_byp;
  reg [31:0] r_owner_lo, r_owner_hi;
  reg [7:0]  r_od_mask;
  reg [31:0] r_pin_out;
  reg [7:0]  r_pin_oe;
  reg [7:0]  r_pad_out, r_pad_oe;
  reg [12:0] r_s1, r_s2;
  reg        r_rx_neg, r_rx_s1, r_rx_s2;

  // Explicit address range checks (docs/isa.md §6.2)
  wire is_imem  = (bus_addr <= 16'h03FF);
  wire is_core0 = (bus_addr >= 16'h0400 && bus_addr <= 16'h041F);
  wire is_core1 = (bus_addr >= 16'h0420 && bus_addr <= 16'h043F);
  wire is_core2 = (bus_addr >= 16'h0440 && bus_addr <= 16'h045F);
  // 0x0460..0x047F is absent Core 3 (reads 0, writes ignored)

  assign imem_we_o      = bus_we && is_imem;
  assign core_bus_sel_o = {is_core2, is_core1, is_core0};
  assign line_cfg_we_o  = bus_we && (bus_addr == 16'h080C);
  assign line_div_we_o  = bus_we && (bus_addr == 16'h080D);
  assign line_pins_we_o = bus_we && (bus_addr == 16'h080E);

  assign quad_en   = r_quad_en;
  assign enable_o  = r_enable;
  assign restart_o = r_ctrl_pend ? r_ctrl_rst  : 4'd0;
  assign fclear_o  = r_ctrl_pend ? r_ctrl_fclr : 4'd0;
  assign flags_o   = r_flags;
  assign pin_out_o = r_pin_out;
  assign pin_oe_o  = r_pin_oe;

  // Per-pin input synchronization + SYNC_BYPASS
  reg [12:0] pad_in;
  integer s;
  always @(*) begin
    for (s = 0; s < 13; s = s + 1)
      pad_in[s] = r_sync_byp[s] ? r_s1[s] : r_s2[s];
  end

  // Line unit TX override over registered pin_out
  reg [31:0] eff_out;
  integer i_eff;
  always @(*) begin
    for (i_eff = 0; i_eff < 32; i_eff = i_eff + 1)
      eff_out[i_eff] = line_mask[i_eff] ? line_val_o[i_eff] : r_pin_out[i_eff];
  end

  // 32-bit unified pin space (docs/isa.md §2):
  //   [7:0]   = uio_in (synced / bypassed)
  //   [14:8]  = uo_out loopback (eff_out[14:8])
  //   [15]    = 0 (host port uo[7])
  //   [20:16] = ui_in[4:0] (synced / bypassed)
  //   [23:21] = 0 (host port ui[7:5])
  //   [31:24] = virtual inter-core pins V0..V7 (eff_out[31:24])
  assign pins_in = {eff_out[31:24], 3'b000, pad_in[12:8], 1'b0, eff_out[14:8], pad_in[7:0]};

  // Pad outputs (v0.4 registered uio_out / uio_oe)
  assign uo_out  = eff_out[14:8];
  assign uio_out = r_pad_out;
  assign uio_oe  = r_pad_oe;

  // Falling-edge line RX mid-cycle sampler (pads: 0..7 uio_in, 16..20 ui_in)
  wire is_uio_pad = (line_rxp <= 5'd7);
  wire is_ui_pad  = (line_rxp >= 5'd16 && line_rxp <= 5'd20);
  wire rx_pad_val = is_uio_pad ? uio_in[line_rxp[2:0]] :
                    is_ui_pad  ? ui_in[line_rxp - 5'd16] : 1'b0;
  wire rx_pad_byp = is_uio_pad ? r_sync_byp[line_rxp[2:0]] :
                    is_ui_pad  ? r_sync_byp[5'd8 + (line_rxp - 5'd16)] : 1'b0;
  assign short_history_o = !(is_uio_pad || is_ui_pad) || rx_pad_byp;
  assign changed_pad_o   = (bus_we && bus_addr == 16'h0804)
      ? {11'd0, r_sync_byp[12:8] ^ bus_wdata[20:16], 8'd0, r_sync_byp[7:0] ^ bus_wdata[7:0]}
      : 32'd0;
  assign line_rx_mid = (is_uio_pad || is_ui_pad) ? (rx_pad_byp ? r_rx_s1 : r_rx_s2) : pins_in[line_rxp];

  // Global & core readback mux
  always @(*) begin
    if (is_core0)      bus_rdata = c0_rdata;
    else if (is_core1) bus_rdata = c1_rdata;
    else if (is_core2) bus_rdata = c2_rdata;
    else begin
      case (bus_addr)
        16'h0800: bus_rdata = SHIPPING_CHIP_ID;
        16'h0801: bus_rdata = {28'd0, r_enable};
        16'h0802: bus_rdata = {24'd0, r_flags};
        16'h0803: bus_rdata = {24'd0, r_flags};
        16'h0808: bus_rdata = pins_in;
        16'h0809: bus_rdata = r_pin_out;
        16'h080A: bus_rdata = {24'd0, r_pin_oe};
        16'h080F: bus_rdata = line_r_stat;
        default:  bus_rdata = 32'd0;
      endcase
    end
  end

  // Per-pin owner resolution (slot 3 = absent core -> no core can write)
  function automatic [1:0] owner_of(input [4:0] pin);
    if (pin < 5'd16) owner_of = r_owner_lo[2*pin[3:0] +: 2];
    else             owner_of = r_owner_hi[2*pin[3:0] +: 2];
  endfunction

  reg [31:0] next_pin_out;
  reg [7:0]  next_pin_oe;
  reg [1:0]  ow;
  integer i_own;
  always @(*) begin
    next_pin_out = r_pin_out;
    next_pin_oe  = r_pin_oe;
    for (i_own = 0; i_own < 32; i_own = i_own + 1) begin
      ow = owner_of(i_own[4:0]);
      case (ow)
        2'd0: begin
          if (c0_out_en[i_own]) next_pin_out[i_own] = c0_out_val[i_own];
          if (i_own < 8 && c0_oe_en[i_own]) next_pin_oe[i_own] = c0_oe_val[i_own];
        end
        2'd1: begin
          if (c1_out_en[i_own]) next_pin_out[i_own] = c1_out_val[i_own];
          if (i_own < 8 && c1_oe_en[i_own]) next_pin_oe[i_own] = c1_oe_val[i_own];
        end
        2'd2: begin
          if (c2_out_en[i_own]) next_pin_out[i_own] = c2_out_val[i_own];
          if (i_own < 8 && c2_oe_en[i_own]) next_pin_oe[i_own] = c2_oe_val[i_own];
        end
        default: ; // Core 3 absent
      endcase
    end
    if (bus_we && bus_addr == 16'h0809) next_pin_out = bus_wdata;
    if (bus_we && bus_addr == 16'h080A) next_pin_oe  = bus_wdata[7:0];
  end

  wire [7:0] next_od_mask = (bus_we && bus_addr == 16'h0807) ? bus_wdata[7:0] : r_od_mask;
  reg [7:0] next_pad_out, next_pad_oe;
  reg       pv, pe;
  integer   i_pad;
  always @(*) begin
    for (i_pad = 0; i_pad < 8; i_pad = i_pad + 1) begin
      pv = line_pad_mask_d[i_pad] ? line_pad_val_d[i_pad] : next_pin_out[i_pad];
      pe = line_pad_mask_d[i_pad] ? 1'b1                  : next_pin_oe[i_pad];
      if (next_od_mask[i_pad]) begin
        next_pad_out[i_pad] = 1'b0;
        next_pad_oe[i_pad]  = ~pv;
      end else begin
        next_pad_out[i_pad] = pv;
        next_pad_oe[i_pad]  = pe;
      end
    end
  end

  // Flags: per-bit simultaneous set overrides clear
  wire [7:0] fset_all = c0_fset | c1_fset | c2_fset | ((bus_we && bus_addr == 16'h0802) ? bus_wdata[7:0] : 8'd0);
  wire [7:0] fclr_all = c0_fclr | c1_fclr | c2_fclr | ((bus_we && bus_addr == 16'h0803) ? bus_wdata[7:0] : 8'd0);
  reg [7:0] next_flags;
  integer i_fl;
  always @(*) begin
    for (i_fl = 0; i_fl < 8; i_fl = i_fl + 1)
      next_flags[i_fl] = fset_all[i_fl] ? 1'b1 : (fclr_all[i_fl] ? 1'b0 : r_flags[i_fl]);
  end

  always @(negedge clk or negedge rst_n) begin
    if (!rst_n) r_rx_neg <= 1'b0;
    else        r_rx_neg <= rx_pad_val;
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_enable    <= 4'd0;
      r_ctrl_pend <= 1'b0;
      r_ctrl_en   <= 4'd0;
      r_ctrl_rst  <= 4'd0;
      r_ctrl_fclr <= 4'd0;
      r_quad_en   <= 1'b0;
      r_flags     <= 8'd0;
      r_sync_byp  <= 13'd0;
      r_owner_lo  <= 32'd0;
      r_owner_hi  <= 32'd0;
      r_od_mask   <= 8'd0;
      r_pin_out   <= 32'd0;
      r_pin_oe    <= 8'd0;
      r_pad_out   <= 8'd0;
      r_pad_oe    <= 8'd0;
      r_s1        <= 13'd0;
      r_s2        <= 13'd0;
      r_rx_s1     <= 1'b0;
      r_rx_s2     <= 1'b0;
    end else begin
      r_s1    <= {ui_in, uio_in};
      r_s2    <= r_s1;
      r_rx_s1 <= r_rx_neg;
      r_rx_s2 <= r_rx_s1;

      r_pin_out <= next_pin_out;
      r_pin_oe  <= next_pin_oe;
      r_pad_out <= next_pad_out;
      r_pad_oe  <= next_pad_oe;
      r_flags   <= next_flags;

      if (bus_we && bus_addr == 16'h0804) r_sync_byp <= {bus_wdata[20:16], bus_wdata[7:0]};
      if (bus_we && bus_addr == 16'h0805) r_owner_lo <= bus_wdata;
      if (bus_we && bus_addr == 16'h0806) r_owner_hi <= bus_wdata;
      if (bus_we && bus_addr == 16'h0807) r_od_mask  <= bus_wdata[7:0];
      if (bus_we && bus_addr == 16'h080B) r_quad_en  <= bus_wdata[0];

      r_ctrl_pend <= (bus_we && bus_addr == 16'h0801);
      r_ctrl_en   <= bus_wdata[3:0];
      r_ctrl_rst  <= bus_wdata[11:8];
      r_ctrl_fclr <= bus_wdata[19:16];
      if (r_ctrl_pend) r_enable <= r_ctrl_en;
    end
  end
endmodule
