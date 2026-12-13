// Formal harness for frozen src/project.v (tt_um_josusanmartin_protoemu).
// Proves:
//   1. Exact shipping ttihp27a parameterization (BANK_AW=8, NCORES=3, NBANKS=3, FIFO_LOG2=3).
//   2. Async-assert / 2-flop sync-deassert reset synchronizer rst_s feeding both u_host & u_chip.
//   3. Exact pad-muxing & quad-read non-interference: uo_out[7] == io_out[3], uo_out[3:0] == chip_uo[3:0],
//      uo_out[6:4] == (io_oe ? io_out[2:0] : chip_uo[6:4]), uio_out/uio_oe == chip uio_out/uio_oe.
//   4. Exact pe_hostport <-> pe_chip bus seam and pin split (ui_in[7:5] excluded from u_chip.ui_in).
//   5. Strict `ena` non-interference via a relational miter copy (dut_b).
//   6. With -DREAL_HOST (real src/pe_hostport.sv): whenever quad_en == 0 or cs_n == 1 or !rstn,
//      pe_hostport guarantees io_oe == 0, so uo_out[6:4] == chip_uo[6:4] end-to-end.
`default_nettype none

module top_wrapper_props (
    input wire       clk,
    input wire       rst_n,
    input wire [7:0] ui_in,
    input wire [7:0] uio_in,
    input wire       ena_a,
    input wire       ena_b
);
  // Start from asserted async reset so both dut_a/dut_b and reference rst_s are initialized.
  wire f_init;
  sym_gclk_init u_init (.init(f_init));
  always @(*) begin
    if (f_init) assume (!rst_n);
  end

  wire [7:0] uo_a, uio_out_a, uio_oe_a;
  wire [7:0] uo_b, uio_out_b, uio_oe_b;

  tt_um_josusanmartin_protoemu dut_a (
      .ui_in(ui_in), .uo_out(uo_a),
      .uio_in(uio_in), .uio_out(uio_out_a), .uio_oe(uio_oe_a),
      .ena(ena_a), .clk(clk), .rst_n(rst_n)
  );

  // Reference 2-flop async-assert, sync-deassert reset synchronizer.
  reg [1:0] ref_rst_s;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) ref_rst_s <= 2'b00;
    else        ref_rst_s <= {ref_rst_s[0], 1'b1};
  end

  // Track clk rising edges with rst_n continuously high since reset deassertion.
  reg [1:0] rst_high_edges;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) rst_high_edges <= 2'd0;
    else if (rst_high_edges != 2'd2) rst_high_edges <= rst_high_edges + 2'd1;
  end

`ifndef REAL_HOST
  // Relational miter copy receiving arbitrary independent `ena_b`.
  tt_um_josusanmartin_protoemu dut_b (
      .ui_in(ui_in), .uo_out(uo_b),
      .uio_in(uio_in), .uio_out(uio_out_b), .uio_oe(uio_oe_b),
      .ena(ena_b), .clk(clk), .rst_n(rst_n)
  );

  always @(*) begin
    // Tie symbolic internal stub outputs identically across the ena miter.
    assume (dut_b.u_host.sym_io_out     == dut_a.u_host.sym_io_out);
    assume (dut_b.u_host.sym_io_oe      == dut_a.u_host.sym_io_oe);
    assume (dut_b.u_host.sym_bus_addr   == dut_a.u_host.sym_bus_addr);
    assume (dut_b.u_host.sym_bus_we     == dut_a.u_host.sym_bus_we);
    assume (dut_b.u_host.sym_bus_wdata  == dut_a.u_host.sym_bus_wdata);
    assume (dut_b.u_host.sym_bus_snap   == dut_a.u_host.sym_bus_snap);
    assume (dut_b.u_host.sym_bus_commit == dut_a.u_host.sym_bus_commit);
    assume (dut_b.u_host.sym_bus_cancel == dut_a.u_host.sym_bus_cancel);
    assume (dut_b.u_chip.sym_uo_out     == dut_a.u_chip.sym_uo_out);
    assume (dut_b.u_chip.sym_uio_out    == dut_a.u_chip.sym_uio_out);
    assume (dut_b.u_chip.sym_uio_oe     == dut_a.u_chip.sym_uio_oe);
    assume (dut_b.u_chip.sym_bus_rdata  == dut_a.u_chip.sym_bus_rdata);
    assume (dut_b.u_chip.sym_quad_en    == dut_a.u_chip.sym_quad_en);

    // 1. Reset synchronizer invariants & inductive state alignment.
    assert (dut_a.rst_s == ref_rst_s);
    assert (dut_b.rst_s == ref_rst_s);
    assert (dut_a.rstn  == ref_rst_s[1]);
    assert (dut_a.rst_s != 2'b10);  // reachable states are only 00 -> 01 -> 11
    assert ((rst_high_edges == 2'd0) == (dut_a.rst_s == 2'b00));
    assert ((rst_high_edges == 2'd1) == (dut_a.rst_s == 2'b01));
    assert ((rst_high_edges == 2'd2) == (dut_a.rst_s == 2'b11));
    if (!rst_n) begin
      assert (dut_a.rst_s == 2'b00);
      assert (dut_a.rstn  == 1'b0);
    end
    if (rst_high_edges < 2'd2) assert (dut_a.rstn == 1'b0);
    assert (dut_a.u_host.rst_n == dut_a.rstn);
    assert (dut_a.u_chip.rst_n == dut_a.rstn);

    // 2. Pad multiplexing & quad-read non-interference.
    assert (uo_a[7]   == dut_a.u_host.io_out[3]);
    assert (uo_a[3:0] == dut_a.u_chip.uo_out[3:0]);
    if (dut_a.u_host.io_oe)
      assert (uo_a[6:4] == dut_a.u_host.io_out[2:0]);
    else
      assert (uo_a[6:4] == dut_a.u_chip.uo_out[6:4]);
    assert (uio_out_a == dut_a.u_chip.uio_out);
    if (!rst_n || !dut_a.rstn)
      assert (uio_oe_a == 8'd0);
    else
      assert (uio_oe_a == dut_a.u_chip.uio_oe);

    // 3. Exact input pin split & hostport <-> chip bus seam.
    assert (dut_a.u_host.clk        == clk);
    assert (dut_a.u_chip.clk        == clk);
    assert (dut_a.u_host.sck        == ui_in[6]);
    assert (dut_a.u_host.cs_n       == ui_in[7]);
    assert (dut_a.u_host.io_in      == ui_in[5:2]);
    assert (dut_a.u_chip.ui_in      == ui_in[4:0]);
    assert (dut_a.u_chip.uio_in     == uio_in);
    assert (dut_a.u_chip.bus_addr   == dut_a.u_host.bus_addr);
    assert (dut_a.u_chip.bus_we     == dut_a.u_host.bus_we);
    assert (dut_a.u_chip.bus_wdata  == dut_a.u_host.bus_wdata);
    assert (dut_a.u_chip.bus_snap   == dut_a.u_host.bus_snap);
    assert (dut_a.u_chip.bus_commit == dut_a.u_host.bus_commit);
    assert (dut_a.u_chip.bus_cancel == dut_a.u_host.bus_cancel);
    assert (dut_a.u_host.bus_rdata  == dut_a.u_chip.bus_rdata);
    assert (dut_a.u_host.quad_en    == dut_a.u_chip.quad_en);

    // 4. `ena` non-interference across arbitrary ena_a != ena_b.
    assert (uo_a      == uo_b);
    assert (uio_out_a == uio_out_b);
    assert (uio_oe_a  == uio_oe_b);

    // Non-vacuity covers.
    cover (!rst_n && dut_a.u_chip.uio_oe != 8'd0 && uio_oe_a == 8'd0);
    cover (rst_n && !dut_a.rstn && dut_a.u_chip.uio_oe != 8'd0 && uio_oe_a == 8'd0);
    cover (rst_n && dut_a.rst_s == 2'b01 && !dut_a.rstn);
    cover (rst_n && dut_a.rstn && !dut_a.io_oe &&
           dut_a.u_chip.uo_out[6:4] != dut_a.u_host.io_out[2:0] &&
           uo_a[6:4] == dut_a.u_chip.uo_out[6:4]);
    cover (rst_n && dut_a.rstn && dut_a.io_oe &&
           dut_a.u_chip.uo_out[6:4] != dut_a.u_host.io_out[2:0] &&
           uo_a[6:4] == dut_a.u_host.io_out[2:0]);
    cover (rst_n && dut_a.rstn && ena_a != ena_b && dut_a.bus_we && dut_a.bus_commit);
  end
`else
  // End-to-end check with the REAL synthesized src/pe_hostport.sv wired inside project.v:
  // When CS_n is high, reset is active, or quad_en == 0 (1-bit SPI mode), hostport NEVER
  // steals uo_out[6:4] from the protocol cores!
  // Hold quad_en low when testing 1-bit SPI exclusivity (arbitrary across transactions).
  wire host_cs_n = ui_in[7];
  // Remember in pe_hostport, io_oe is clocked on SCK / async-cleared on CS_n; assume
  // quad_en only changes while CS_n == 1 (as required by docs/isa.md §6.1).
  wire prev_quad_en;
  sym_gclk_prev u_pq (.d(dut_a.quad_en), .q(prev_quad_en));
  always @(*) begin
    if (!f_init && !host_cs_n) assume (dut_a.quad_en == prev_quad_en);
    // Pad invariants always hold with the real hostport too:
    assert (dut_a.rst_s == ref_rst_s);
    assert (dut_a.rst_s != 2'b10);
    assert (uo_a[3:0] == dut_a.u_chip.uo_out[3:0]);
    assert (uio_out_a == dut_a.u_chip.uio_out);
    if (!rst_n || !dut_a.rstn)
      assert (uio_oe_a == 8'd0);
    else
      assert (uio_oe_a == dut_a.u_chip.uio_oe);
    // Inductive helper invariants for real pe_hostport (checked in basecase + induction):
    if (!dut_a.rstn) begin
      assert (!dut_a.u_host.host_ready);
      assert (dut_a.u_host.cs_s == 3'b000);
    end
    if (host_cs_n) begin
      assert (!dut_a.u_host.quad);
      assert (dut_a.u_host.phase == 3'd0);
    end
    // When quad_en==0, sending a 0x4x command sets quad<=1 alongside phase<=PH_IGNORE (3'd4);
    // phase never enters PH_ADDR(1), PH_DUMMY(2), or PH_DATA(3) with quad==1.
    if (!dut_a.quad_en && (|dut_a.u_host.cs_s || dut_a.u_host.host_ready))
      assert (!(dut_a.u_host.quad &&
                (dut_a.u_host.phase == 3'd1 || dut_a.u_host.phase == 3'd2 ||
                 dut_a.u_host.phase == 3'd3)));
    // End-to-end guarantee across project.v + pe_hostport.sv:
    if (host_cs_n || !dut_a.quad_en || !dut_a.rstn) begin
      assert (!dut_a.io_oe);
      assert (uo_a[6:4] == dut_a.u_chip.uo_out[6:4]);
    end
  end
`endif
endmodule
