// Formal harness: pe_core with every input unconstrained (properties live in pe_core).
`default_nettype none
module core_props #(
    parameter [1:0] IDX = 2'd1,
    parameter FIFO_LOG2 = 2          // core.sby covers each active core at depths 4 and 8
) (
    input wire        clk,
    input wire        enable, restart, fifo_clear,
    input wire [31:0] instr,
    input wire [31:0] pins_in, pin_out_cur,
    input wire [7:0]  flags,
    input wire        bus_sel, bus_we, bus_commit, bus_snap, bus_cancel,
    input wire        line_room, line_ok, line_t,
    input wire [5:0]  line_k,
    input wire [31:0] line_val,
    input wire [4:0]  bus_off,
    input wire [31:0] bus_wdata
);
  reg rst_n = 1'b0;
  always @(posedge clk) rst_n <= 1'b1;
  wire [9:0]  fetch_addr;
  wire [31:0] wr_out_en, wr_out_val, wr_oe_en, wr_oe_val, bus_rdata;
  wire [7:0]  flag_set, flag_clr;
  wire line_push, line_take;
  wire [5:0] line_push_n, line_in_n;
  // Discharge all four handshake assumptions used by line_props.sv at the core
  // boundary (room, ok, push_n in 1..32, in_n in 1..32). Inactive cores must
  // not consume or queue line data.
  always @(*) if (rst_n) begin
    assert (!line_push || line_room);
    assert (!line_take || line_ok);
    assert (line_push_n >= 6'd1 && line_push_n <= 6'd32);
    assert (line_in_n >= 6'd1 && line_in_n <= 6'd32);
    if (!enable || restart || IDX != 0) assert (!line_push && !line_take);
  end
  always @(*) begin
    cover (rst_n && enable && wr_out_en != 32'd0);
    cover (rst_n && bus_sel && bus_off == 5'h10 && bus_commit);
    if (IDX == 2'd0) begin
      cover (rst_n && line_push);
      cover (rst_n && line_take);
    end
  end
  pe_core #(.IDX(IDX), .FIFO_LOG2(FIFO_LOG2)) dut (
      .clk(clk), .rst_n(rst_n), .enable(enable), .restart(restart), .fifo_clear(fifo_clear),
      .fetch_addr(fetch_addr), .instr(instr),
      .pins_in(pins_in), .pin_out_cur(pin_out_cur),
      .wr_out_en(wr_out_en), .wr_out_val(wr_out_val), .wr_oe_en(wr_oe_en), .wr_oe_val(wr_oe_val),
      .flags(flags), .flag_set(flag_set), .flag_clr(flag_clr),
      .bus_sel(bus_sel), .bus_off(bus_off), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .bus_commit(bus_commit), .bus_snap(bus_snap), .bus_cancel(bus_cancel), .bus_rdata(bus_rdata),
      .line_room(line_room), .line_ok(line_ok), .line_k(line_k), .line_t(line_t), .line_val(line_val),
      .line_push(line_push), .line_push_data(), .line_push_n(line_push_n), .line_push_msb(),
      .line_in_n(line_in_n), .line_in_shr(), .line_take(line_take));
endmodule
