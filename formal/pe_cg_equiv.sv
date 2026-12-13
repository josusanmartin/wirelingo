// Formal equivalence between src/pe_cg.sv's behavioral branch (used in RTL
// simulation and SymbiYosys proofs) and its SCL_sg13cmos5l_stdcell PDK branch
// (instantiating sg13cmos5l_lgcp_1 and sg13cmos5l_dlhq_1, which netlist
// equivalence blackboxes).
//
// The PDK cell models below reproduce the exact functional bodies of
// sg13cmos5l_dlhq_1 and sg13cmos5l_lgcp_1 from sg13cmos5l_stdcell.v +
// ihp_latch from sg13cmos5l_udp.v (with no timing-check notifier toggle).
`default_nettype none

module ihp_latch_synth (
    output reg  q,
    input  wire clk,
    input  wire d
);
  always @(*) if (clk) q = d;
endmodule

module sg13cmos5l_dlhq_1 (
    output wire Q,
    input  wire D,
    input  wire GATE
);
  wire int_fwire_IQ;
  ihp_latch_synth u_lat (.q(int_fwire_IQ), .clk(GATE), .d(D));
  assign Q = int_fwire_IQ;
endmodule

module sg13cmos5l_lgcp_1 (
    output wire GCLK,
    input  wire CLK,
    input  wire GATE
);
  wire int_fwire_clk, int_fwire_int_GATE;
  assign int_fwire_clk = ~CLK;
  ihp_latch_synth u_lat (.q(int_fwire_int_GATE), .clk(int_fwire_clk), .d(GATE));
  assign GCLK = CLK & int_fwire_int_GATE;
endmodule

module pe_cg_equiv (
    input  wire       clk,
    input  wire       en,
    input  wire       lat_en,
    input  wire [7:0] d
);
  // Start with one transparent step so the resetless latches initialize to the
  // same known value (as in pe_fifo: entries are written before being read,
  // and clk starts low before its first rising edge).
  reg init = 1'b1;
  always @($global_clock) init <= 1'b0;
  always @(*) if (init) assume (!clk && lat_en);

  wire gclk_beh, gclk_pdk;
  wire [7:0] q_beh, q_pdk;

  beh_pe_cg u_cg_beh (.clk(clk), .en(en), .gclk(gclk_beh));
  pdk_pe_cg u_cg_pdk (.clk(clk), .en(en), .gclk(gclk_pdk));

  beh_pe_latch #(.W(8)) u_lat_beh (.en(lat_en), .d(d), .q(q_beh));
  pdk_pe_latch #(.W(8)) u_lat_pdk (.en(lat_en), .d(d), .q(q_pdk));

  always @(*) begin
    assert (gclk_beh == gclk_pdk);
    assert (q_beh == q_pdk);
    cover (!init && gclk_beh && gclk_pdk);
    cover (!init && clk && !gclk_beh);                 // gated-off clock pulse
    cover (!init && !lat_en && q_beh != d);            // latch holds prior value
  end
endmodule
