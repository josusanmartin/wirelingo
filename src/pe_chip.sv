/*
 * protoemu chip core: 4 cores, IMEM, pins, flags, global registers.
 * Everything except the host SPI slave. Register map: docs/isa.md §6.2.
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

module pe_chip #(
    parameter BANK_AW = 4,
    parameter NCORES = 4,  // cores >= NCORES are tied off
    parameter NBANKS = 4,  // IMEM banks >= NBANKS don't exist
    parameter FIFO_LOG2 = 2  // FIFO depth 2**FIFO_LOG2
) (
    input  wire        clk,
    input  wire        rst_n,

    input  wire [4:0]  ui_in,     // ui[4:0] (ui[7:5] are the host port)
    input  wire [7:0]  uio_in,
    output wire [6:0]  uo_out,    // uo[6:0] (uo[7] is the host port's; uo[6:4] too in quad reads)
    output wire [7:0]  uio_out,
    output wire [7:0]  uio_oe,

    // host bus
    input  wire [15:0] bus_addr,
    input  wire        bus_we,
    input  wire [31:0] bus_wdata,
    input  wire        bus_commit,
    input  wire        bus_snap,     // bus_rdata captured for a read word (precedes its commit)
    input  wire        bus_cancel,   // transaction over: drop snapped, uncommitted reads
    output reg  [31:0] bus_rdata,
    output wire        quad_en       // HOSTCFG.QUAD_EN
);
  // "PE", NBANKS, NCORES, ISA version. Version 4 has eight PIN_OE bits.
  localparam [3:0]  ID_NB = NBANKS, ID_NC = NCORES;
  localparam [31:0] ID_VALUE = {16'h5045, ID_NB, ID_NC, 8'h04};

  // ---------------------------------------------------------------- global state
  reg [3:0]  enable;
  reg        hostcfg;                    // HOSTCFG.QUAD_EN
  assign quad_en = hostcfg;
  reg [7:0]  flags;
  reg [31:0] pin_owner_lo, pin_owner_hi;
  wire [63:0] pin_owner = {pin_owner_hi, pin_owner_lo};
  reg [7:0]  od_mask;
  reg [31:0] pin_out;
  reg [7:0]  pin_oe;
  reg [12:0] sync1, sync2;
  // SYNC_BYPASS (docs/isa.md §2): a pad input whose bit is set is read from
  // the first synchroniser flop, one clock fresher. Safe only for inputs
  // synchronous to our own outputs (MISO answering our SCK).
  reg [12:0] sync_byp;                   // {ui[4:0], uio[7:0]}
  wire [12:0] pad_in = (sync2 & ~sync_byp) | (sync1 & sync_byp);

  // pins as driven: the registers, with the line unit's transmit pins over them
  wire [31:0] line_mask, line_val_o;
  wire [31:0] eff_out = (pin_out & ~line_mask) | (line_val_o & line_mask);
  wire [31:0] pins_in = {eff_out[31:24], 3'd0, pad_in[12:8], 1'b0, eff_out[14:8], pad_in[7:0]};

  // ---------------------------------------------------------------- bus decode
  wire        sel_imem = bus_addr[15:10] == 6'd0;
  wire        sel_core = bus_addr[15:7] == 9'h008;     // 0x0400-0x047F
  wire        sel_glob = bus_addr[15:4] == 12'h080;    // 0x0800-0x080F
  wire [1:0]  core_idx = bus_addr[6:5];
  wire [3:0]  goff = bus_addr[3:0];
  wire        ctrl_w = bus_we && sel_glob && goff == 4'h1;
  // CTRL writes act one cycle late (docs/isa.md §5): restart gates every
  // core's execute stage, so it must come straight from a flop. The data
  // flops need no hold mux: they are only used while ctrl_pend is set.
  reg         ctrl_pend;
  reg  [11:0] ctrl_data;                  // {fclear, restart, enable}
  wire [3:0]  restart = ctrl_pend ? ctrl_data[7:4] : 4'd0;
  wire [3:0]  fclear  = ctrl_pend ? ctrl_data[11:8] : 4'd0;

  // ---------------------------------------------------------------- IMEM
  wire [39:0]  fetch_addr;
  wire [127:0] bank_rdata;

  pe_imem #(.BANK_AW(BANK_AW), .NBANKS(NBANKS)) u_imem (
      .clk(clk),
      .fetch_addr(fetch_addr),
      .we(bus_we && sel_imem),
      .waddr(bus_addr[9:0]),
      .wdata(bus_wdata),
      .bank_rdata(bank_rdata));

  // ---------------------------------------------------------------- cores
  wire [127:0] w_out_en, w_out_val, w_oe_en, w_oe_val, c_rdata;
  wire [31:0]  c_fset, c_fclr;

  genvar c;
  // line unit <-> core 0 (the other cores' line outputs are unused)
  wire        line_room, line_ok, line_t;
  wire [5:0]  line_k;
  wire [31:0] line_val, line_r_stat;
  wire [4:0]  line_rxp;
  wire        line_rx_mid;
  wire [3:0]  lp_push, lp_msb, lp_take;
  wire [127:0] lp_data;
  wire [23:0] lp_n, lp_in_n;

  generate
    for (c = 0; c < 4; c = c + 1) begin : g_core
      if (c < NCORES) begin : g_on
        // instr = bank read data for the bank the core fetched from last cycle
        pe_core #(.IDX(c[1:0]), .FIFO_LOG2(FIFO_LOG2)) u_core (
            .clk(clk),
            .rst_n(rst_n),
            .enable(enable[c]),
            .restart(restart[c]),
            .fifo_clear(fclear[c]),
            .fetch_addr(fetch_addr[10*c +: 10]),
            .instr(bank_rdata[32*c +: 32]),     // its own bank (§3)
            .pins_in(pins_in),
            .pin_out_cur(pin_out),
            .wr_out_en(w_out_en[32*c +: 32]),
            .wr_out_val(w_out_val[32*c +: 32]),
            .wr_oe_en(w_oe_en[32*c +: 32]),
            .wr_oe_val(w_oe_val[32*c +: 32]),
            .flags(flags),
            .flag_set(c_fset[8*c +: 8]),
            .flag_clr(c_fclr[8*c +: 8]),
            .bus_sel(sel_core && core_idx == c),
            .bus_off(bus_addr[4:0]),
            .bus_we(bus_we),
            .bus_wdata(bus_wdata),
            .bus_commit(bus_commit),
            .bus_snap(bus_snap),
            .bus_cancel(bus_cancel),
            .bus_rdata(c_rdata[32*c +: 32]),
            .line_room(c == 0 && line_room),
            .line_ok(c == 0 && line_ok),
            .line_k(c == 0 ? line_k : 6'd0),
            .line_t(c == 0 && line_t),
            .line_val(c == 0 ? line_val : 32'd0),
            .line_push(lp_push[c]),
            .line_push_data(lp_data[32*c +: 32]),
            .line_push_n(lp_n[6*c +: 6]),
            .line_push_msb(lp_msb[c]),
            .line_in_n(lp_in_n[6*c +: 6]),
            .line_take(lp_take[c]));
      end else begin : g_off
        assign fetch_addr[10*c +: 10] = 10'd0;
        assign w_out_en[32*c +: 32] = 32'd0;
        assign w_out_val[32*c +: 32] = 32'd0;
        assign w_oe_en[32*c +: 32] = 32'd0;
        assign w_oe_val[32*c +: 32] = 32'd0;
        assign c_fset[8*c +: 8] = 8'd0;
        assign c_fclr[8*c +: 8] = 8'd0;
        assign c_rdata[32*c +: 32] = 32'd0;
        assign {lp_push[c], lp_msb[c], lp_take[c]} = 3'd0;
        assign lp_data[32*c +: 32] = 32'd0;
        assign lp_n[6*c +: 6] = 6'd0;
        assign lp_in_n[6*c +: 6] = 6'd0;
      end
    end
  endgenerate

  // ---------------------------------------------------------------- line unit (core 0)
  wire [7:0] pad_mask_d, pad_val_d;
  wire [31:0] changed_pad = (bus_we && sel_glob && goff == 4'h4) ?
      {11'd0, sync_byp[12:8] ^ bus_wdata[20:16], 8'd0, sync_byp[7:0] ^ bus_wdata[7:0]} : 32'd0;
  wire short_history;
  pe_line u_line (
      .short_history(short_history),
      .bypass_change(changed_pad),
      .clk(clk), .rst_n(rst_n),
      .cfg_we(bus_we && sel_glob && goff == 4'hC),
      .div_we(bus_we && sel_glob && goff == 4'hD),
      .pins_we(bus_we && sel_glob && goff == 4'hE),
      .wdata(bus_wdata),
      .r_stat(line_r_stat),
      .pins_in(pins_in), .rx_mid(line_rx_mid), .rx_pin(line_rxp), .drv_mask(line_mask), .drv_val(line_val_o),
      .pad_mask_d(pad_mask_d), .pad_val_d(pad_val_d),
      .room(line_room), .push(lp_push[0]), .push_data(lp_data[31:0]), .push_n(lp_n[5:0]),
      .push_msb(lp_msb[0]), .in_n(lp_in_n[5:0]),
      .in_ok(line_ok), .in_k(line_k), .in_t(line_t), .in_val(line_val), .take(lp_take[0]));

  // ---------------------------------------------------------------- pins
  // The line unit's RX pin is also sampled on the falling clock edge, which
  // halves the receiver's timing quantization (10BASE-T edge jitter, §4.7).
  // rx_h2 is that sample half a clock before the pin's sync2 sample: the
  // falling edge before the rising edge where sync1 took it. rx_hq is the
  // same for sync1, used when the pin bypasses a synchroniser stage.
  wire        rx_is_pad = line_rxp[4:3] == 2'b00 || (line_rxp[4:3] == 2'b10 && line_rxp[2:0] <= 3'd4);
  wire [7:0]  ui8 = {3'd0, ui_in};
  wire        rx_pad = line_rxp[4] ? ui8[line_rxp[2:0]] : uio_in[line_rxp[2:0]];
  (* async_reg = "true", keep = 1 *) reg rx_n1, rx_hq, rx_h2;
  always @(negedge clk or negedge rst_n)
    if (!rst_n) rx_n1 <= 1'b0;
    else rx_n1 <= rx_is_pad && rx_pad;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) {rx_h2, rx_hq} <= 2'b00;
    else {rx_h2, rx_hq} <= {rx_hq, rx_n1};
  wire [7:0]  byp_ui = {3'd0, sync_byp[12:8]};
  wire        rx_byp = line_rxp[4] ? byp_ui[line_rxp[2:0]] : sync_byp[{1'b0, line_rxp[2:0]}];
  assign short_history = !rx_is_pad || rx_byp;
  assign line_rx_mid = rx_is_pad ? (rx_byp ? rx_hq : rx_h2) : pins_in[line_rxp];

  reg [31:0] pin_out_n;
  reg [7:0]  pin_oe_n;
  integer p;
  always @(*) begin
    pin_out_n = pin_out;
    pin_oe_n = pin_oe;
    for (p = 0; p < 32; p = p + 1) begin
      if (w_out_en[32*pin_owner[2*p +: 2] + p]) pin_out_n[p] = w_out_val[32*pin_owner[2*p +: 2] + p];
    end
    for (p = 0; p < 8; p = p + 1) begin
      if (w_oe_en[32*pin_owner[2*p +: 2] + p])  pin_oe_n[p]  = w_oe_val[32*pin_owner[2*p +: 2] + p];
    end
  end

  assign uo_out  = eff_out[14:8];
  // Preserve the software-visible state. Resolve host/core priority once.
  wire [31:0] out_d = (bus_we && sel_glob && goff == 4'h9) ? bus_wdata : pin_out_n;
  wire [7:0]  oe_d  = (bus_we && sel_glob && goff == 4'hA) ? bus_wdata[7:0] : pin_oe_n;
  wire [7:0]  od_d  = (bus_we && sel_glob && goff == 4'h7) ? bus_wdata[7:0] : od_mask;

  // Register the resolved command without an extra pin cycle. Reset
  // clears the output flops directly, including with a stopped clock.
  wire [7:0] value_d = (out_d[7:0] & ~pad_mask_d) | pad_val_d;
  wire [7:0] drive_d = oe_d[7:0] | pad_mask_d;
  reg [7:0] pad_oe;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) pad_oe <= 8'd0;
    else pad_oe <= (drive_d & ~od_d) | (~value_d & od_d);
  assign uio_oe = pad_oe;

  reg [7:0] pad_out;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) pad_out <= 8'd0;
    else pad_out <= value_d & ~od_d;
  assign uio_out = pad_out;

  // ---------------------------------------------------------------- flags
  wire [7:0] host_fset = (bus_we && sel_glob && goff == 4'h2) ? bus_wdata[7:0] : 8'd0;
  wire [7:0] host_fclr = (bus_we && sel_glob && goff == 4'h3) ? bus_wdata[7:0] : 8'd0;
  wire [7:0] all_set = c_fset[7:0] | c_fset[15:8] | c_fset[23:16] | c_fset[31:24] | host_fset;
  wire [7:0] all_clr = c_fclr[7:0] | c_fclr[15:8] | c_fclr[23:16] | c_fclr[31:24] | host_fclr;

  // ---------------------------------------------------------------- bus read
  always @(*) begin
    bus_rdata = 32'd0;
    if (sel_core) bus_rdata = c_rdata[32*core_idx +: 32];
    else if (sel_glob) begin
      case (goff)
        4'h0: bus_rdata = ID_VALUE;
        4'h1: bus_rdata = {28'd0, enable};
        4'h2, 4'h3: bus_rdata = {24'd0, flags};
        4'h8: bus_rdata = pins_in;
        4'h9: bus_rdata = pin_out;
        4'hA: bus_rdata = {24'd0, pin_oe};
        4'hF: bus_rdata = line_r_stat;
        default: bus_rdata = 32'd0;
      endcase
    end
  end

  // ---------------------------------------------------------------- config registers
  // host-only writes: clock-gated instead of a hold mux per bit
  // (0x0804 was BANK_OWNER, now SYNC_BYPASS: each core fetches from its own bank, §3)
  wire [3:0] gcfg_gclk;
  genvar gi;
  generate
    for (gi = 0; gi < 4; gi = gi + 1) begin : g_gcfg_cg
      pe_cg u_cg (.clk(clk), .en(bus_we && sel_glob && goff == 4'h4 + gi), .gclk(gcfg_gclk[gi]));
    end
  endgenerate
  always @(posedge gcfg_gclk[0] or negedge rst_n) if (!rst_n) sync_byp <= 13'd0; else sync_byp <= {bus_wdata[20:16], bus_wdata[7:0]};
  always @(posedge gcfg_gclk[1] or negedge rst_n) if (!rst_n) pin_owner_lo <= 32'd0; else pin_owner_lo <= bus_wdata;
  always @(posedge gcfg_gclk[2] or negedge rst_n) if (!rst_n) pin_owner_hi <= 32'd0; else pin_owner_hi <= bus_wdata;
  always @(posedge gcfg_gclk[3] or negedge rst_n) if (!rst_n) od_mask <= 8'd0; else od_mask <= bus_wdata[7:0];

  // ---------------------------------------------------------------- sequential
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      enable <= 4'd0;
      ctrl_pend <= 1'b0;
      ctrl_data <= 12'd0;
      flags <= 8'd0;
      pin_out <= 32'd0;
      pin_oe <= 8'd0;
      hostcfg <= 1'b0;
      sync1 <= 13'd0;
      sync2 <= 13'd0;
    end else begin
      sync1 <= {ui_in, uio_in};
      sync2 <= sync1;
      pin_out <= out_d;
      pin_oe <= oe_d;
      if (bus_we && sel_glob && goff == 4'hB) hostcfg <= bus_wdata[0];
      flags <= (flags & ~all_clr) | all_set;
      ctrl_pend <= ctrl_w;
      ctrl_data <= {bus_wdata[19:16], bus_wdata[11:8], bus_wdata[3:0]};
      if (ctrl_pend) enable <= ctrl_data[3:0];
    end
  end
endmodule
