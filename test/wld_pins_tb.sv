// Functional SRAM RTL only. Load one program over the ordinary mode-0 SPI pins.
// Measure UO0 on project-clock falling edges, away from sequential updates.
`timescale 1ns/1ps
module wld_pins_tb;
  reg clk = 0;
  reg rst_n = 0;
  reg [7:0] ui = 8'h80;
  reg [7:0] io = 0;
  wire [7:0] uo, uio_out, uio_oe;
  wire [7:0] uio_in = (uio_out & uio_oe) | (io & ~uio_oe);

  always #10 clk = ~clk;

  `WLD_DUT dut (
    .ui_in(ui), .uo_out(uo), .uio_in(uio_in), .uio_out(uio_out), .uio_oe(uio_oe),
    .ena(1'b1), .clk(clk), .rst_n(rst_n)
  );

  // 50 MHz project clock, 12.5 MHz SCK. Set MOSI two clocks before sampling.
  task spi_write(input [55:0] frame);
    integer i;
    begin
      @(negedge clk);
      ui[7] = 0;
      for (i = 55; i >= 0; i = i - 1) begin
        ui[5] = frame[i];
        repeat (2) @(negedge clk);
        ui[6] = 1;
        repeat (2) @(negedge clk);
        ui[6] = 0;
      end
      repeat (3) @(negedge clk);
      ui[7] = 1;
      repeat (4) @(negedge clk);
    end
  endtask

  // Read PINS, PIN_OUT and PIN_OE consecutively after a virtual-pin
  // program has halted. The command and address precede eight dummy clocks.
  task read_globals;
    reg [127:0] request;
    reg [95:0] reply;
    integer i;
    begin
      request = {8'h03, 16'h0808, 8'h00, 96'd0};
      @(negedge clk);
      ui[7] = 0;
      for (i = 127; i >= 0; i = i - 1) begin
        ui[5] = request[i];
        repeat (2) @(negedge clk);
        ui[6] = 1;
        if (i < 96) reply[i] = uo[7];
        repeat (2) @(negedge clk);
        ui[6] = 0;
      end
      repeat (3) @(negedge clk);
      ui[7] = 1;
      $display("registers %08h %08h %08h", reply[95:64], reply[63:32], reply[31:0]);
    end
  endtask

  reg [55:0] frames [0:511];
  integer n, level, flip, samples, f;
  integer cycle = 0;
  integer first = -1;
  integer pad;
  wire [1:0] state = pad ? {uio_oe[0], uio_out[0]} : {1'b0, uo[0]};
  reg [1:0] prev = 0;
  reg observe = 0;

  always @(negedge clk) begin
    cycle = cycle + 1;
    if (observe) begin
      if (^state === 1'bx)
        $fatal(1, "unknown pin state at cycle %0d", cycle);
      if (state != prev) begin
        if (first < 0) first = cycle;
        $display("edge %0d %0d", cycle, state);
        prev = state;
      end
      if (flip > 0 && first >= 0 && cycle == first + flip)
        io[0] = ~io[0];
    end
  end

  initial begin
    if (!$value$plusargs("n=%d", n) || !$value$plusargs("level=%d", level) ||
        !$value$plusargs("flip=%d", flip) || !$value$plusargs("samples=%d", samples))
      $fatal(1, "missing replay arguments");
    pad = $test$plusargs("uio");
    if (n < 1 || n > 512) $fatal(1, "invalid frame count");
    $readmemh("frames.hex", frames, 0, n - 1);
    io[0] = level[0];
    repeat (12) @(negedge clk);
    rst_n = 1;
    repeat (12) @(negedge clk);
    for (f = 0; f < n; f = f + 1) begin
      // The final frame enables core 0. Include its commit in the observation.
      if (f == n - 1) observe = 1;
      spi_write(frames[f]);
    end
    repeat (samples) @(negedge clk);
    if ($test$plusargs("readback")) read_globals();
    $display("complete");
    $finish;
  end
endmodule
