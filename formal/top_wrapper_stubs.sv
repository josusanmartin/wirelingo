// Symbolic verification stubs for tt_um_josusanmartin_protoemu (src/project.v).
// Preserves exact module port lists and checks shipping ttihp27a default parameters
// without modifying src/project.v.
`default_nettype none

(* blackbox *)
module sym_anyseq #(parameter integer W = 1) (output wire [W-1:0] y);
endmodule

(* blackbox *)
module sym_gclk_init (output wire init);
endmodule

(* blackbox *)
module sym_gclk_prev (input wire d, output wire q);
endmodule

`ifndef REAL_HOST
module pe_hostport (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        sck,
    input  wire        cs_n,
    input  wire [3:0]  io_in,
    output wire [3:0]  io_out,
    output wire        io_oe,
    input  wire        quad_en,
    output wire [15:0] bus_addr,
    output wire        bus_we,
    output wire [31:0] bus_wdata,
    output wire        bus_snap,
    output wire        bus_commit,
    output wire        bus_cancel,
    input  wire [31:0] bus_rdata
);
  wire [3:0]  sym_io_out;     sym_anyseq #(.W(4))  u_s0 (.y(sym_io_out));
  wire        sym_io_oe;      sym_anyseq #(.W(1))  u_s1 (.y(sym_io_oe));
  wire [15:0] sym_bus_addr;   sym_anyseq #(.W(16)) u_s2 (.y(sym_bus_addr));
  wire        sym_bus_we;     sym_anyseq #(.W(1))  u_s3 (.y(sym_bus_we));
  wire [31:0] sym_bus_wdata;  sym_anyseq #(.W(32)) u_s4 (.y(sym_bus_wdata));
  wire        sym_bus_snap;   sym_anyseq #(.W(1))  u_s5 (.y(sym_bus_snap));
  wire        sym_bus_commit; sym_anyseq #(.W(1))  u_s6 (.y(sym_bus_commit));
  wire        sym_bus_cancel; sym_anyseq #(.W(1))  u_s7 (.y(sym_bus_cancel));

  assign io_out     = sym_io_out;
  assign io_oe      = sym_io_oe;
  assign bus_addr   = sym_bus_addr;
  assign bus_we     = sym_bus_we;
  assign bus_wdata  = sym_bus_wdata;
  assign bus_snap   = sym_bus_snap;
  assign bus_commit = sym_bus_commit;
  assign bus_cancel = sym_bus_cancel;

  wire _unused = &{clk, rst_n, sck, cs_n, io_in, quad_en, bus_rdata, 1'b0};
endmodule
`endif

module pe_chip #(
    parameter integer BANK_AW   = 4,
    parameter integer NCORES    = 4,
    parameter integer NBANKS    = 4,
    parameter integer FIFO_LOG2 = 2
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [4:0]  ui_in,
    input  wire [7:0]  uio_in,
    output wire [6:0]  uo_out,
    output wire [7:0]  uio_out,
    output wire [7:0]  uio_oe,
    input  wire [15:0] bus_addr,
    input  wire        bus_we,
    input  wire [31:0] bus_wdata,
    input  wire        bus_commit,
    input  wire        bus_snap,
    input  wire        bus_cancel,
    output wire [31:0] bus_rdata,
    output wire        quad_en
);
  // Assert exact shipping ttihp27a tape-out geometry parameters.
  always @(*) begin
    assert (BANK_AW   == 8);
    assert (NCORES    == 3);
    assert (NBANKS    == 3);
    assert (FIFO_LOG2 == 3);
  end

  wire [6:0]  sym_uo_out;    sym_anyseq #(.W(7))  u_c0 (.y(sym_uo_out));
  wire [7:0]  sym_uio_out;   sym_anyseq #(.W(8))  u_c1 (.y(sym_uio_out));
  wire [7:0]  sym_uio_oe;    sym_anyseq #(.W(8))  u_c2 (.y(sym_uio_oe));
  wire [31:0] sym_bus_rdata; sym_anyseq #(.W(32)) u_c3 (.y(sym_bus_rdata));
  wire        sym_quad_en;   sym_anyseq #(.W(1))  u_c4 (.y(sym_quad_en));

  assign uo_out    = sym_uo_out;
  assign uio_out   = sym_uio_out;
  assign uio_oe    = sym_uio_oe;
  assign bus_rdata = sym_bus_rdata;
  assign quad_en   = sym_quad_en;

  wire _unused = &{clk, rst_n, ui_in, uio_in, bus_addr, bus_we, bus_wdata,
                   bus_commit, bus_snap, bus_cancel, 1'b0};
endmodule
