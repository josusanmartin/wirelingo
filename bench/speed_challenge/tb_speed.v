`default_nettype none
`timescale 1ns / 1ps

/* Top-level speed-challenge testbench: electrically identical to test/tb.v
   (same tt_um_josusanmartin_protoemu DUT, same wired-AND uio bus, same
   TB_EXT_DELAY transport delay on external drivers), with waveform dumping
   opt-in via +DUMP_WAVES so 60k-cell Gate 3 SDF simulations run at full speed. */
module tb ();

  reg [4095:0] dump_file;
  initial begin
    if ($test$plusargs("DUMP_WAVES")) begin
      if (!$value$plusargs("DUMP_FILE=%s", dump_file)) dump_file = "tb.fst";
      $dumpfile(dump_file);
      $dumpvars(0, tb);
    end
    #1;
  end

  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  wire [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;

  reg [7:0] ext_oe;
  reg [7:0] ext_val;
  reg [7:0] pull_up;

`ifdef TB_EXT_DELAY
  reg [7:0] ext_oe_d, ext_val_d;
  always @(ext_oe) ext_oe_d <= #(`TB_EXT_DELAY) ext_oe;
  always @(ext_val) ext_val_d <= #(`TB_EXT_DELAY) ext_val;
`else
  wire [7:0] ext_oe_d = ext_oe, ext_val_d = ext_val;
`endif

  genvar i;
  generate
    for (i = 0; i < 8; i = i + 1) begin : g_bus
      assign uio_in[i] = (uio_oe[i] && ext_oe_d[i]) ? (uio_out[i] & ext_val_d[i]) :
                         uio_oe[i] ? uio_out[i] :
                         ext_oe_d[i] ? ext_val_d[i] : pull_up[i];
    end
  endgenerate

`ifdef USE_POWER_PINS
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  tt_um_josusanmartin_protoemu user_project (
`ifdef USE_POWER_PINS
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in  (ui_in),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (ena),
      .clk    (clk),
      .rst_n  (rst_n)
  );

endmodule
