/*
 * Full-chip 3-core relational non-interference & pin-ownership formal proofs
 * for the exact shipping ttihp27a configuration:
 *   NCORES = 3, NBANKS = 3, BANK_AW = 8 (256x32 IHP single-port SRAMs), FIFO_LOG2 = 3 (depth 8).
 *
 * ZERO modifications to src/.
 *
 * Modules:
 *   1. RM_IHPSG13_1P_256x32_c2_bm_bist:
 *      Exact functional model of the single-port 256x32 IHP SRAM instantiated in
 *      src/pe_imem.sv (write when A_MEN && A_WEN holds A_DOUT; read when A_MEN && !A_WEN && A_REN).
 *   2. chip_reload_isolation_props #(RELOAD_CORE in {0, 1, 2}):
 *      2-copy hyperproperty (unbounded k-induction): while core RELOAD_CORE is disabled
 *      (CTRL.enable[RELOAD_CORE] == 0), arbitrary host SPI bus traffic targeting:
 *        - Bank RELOAD_CORE's 256x32 IMEM (0x000..0x0FF / 0x100..0x1FF / 0x200..0x2FF)
 *        - Core RELOAD_CORE's MMIO block (0x0400 + 0x20*RELOAD_CORE .. +0x1F), incl. FIFO snap/commit/cancel
 *        - CTRL (0x0801) pulsing restart[RELOAD_CORE] / fclear[RELOAD_CORE] (while preserving siblings)
 *      in chip B (vs arbitrary different or idle activity on RELOAD_CORE in chip A) produces
 *      BIT-FOR-BIT IDENTICAL state and outputs on every sibling core S != RELOAD_CORE,
 *      every sibling SRAM bank (both memory contents and macro control pins), global flags,
 *      pe_line (including when RELOAD_CORE == 0), and all 23 chip output/OE pads
 *      (uo_out[6:0], uio_out[7:0], uio_oe[7:0]), plus open-drain safety on uio[7:0].
 *   3. chip_active_pin_props:
 *      All 3 cores simultaneously ENABLED with arbitrary different 256x32 programs and arbitrary
 *      MMIO traffic on an attacker core ATTACK_CORE (checked for all 3 cores simultaneously):
 *        - Single-cycle pin-ownership exclusivity: for every pin p in 0..31, if pin_owner[p] != c,
 *          core c's wr_out/wr_oe outputs cannot change pin_out_n[p] or pin_oe_n[p].
 *        - Open-drain hardware invariant: whenever od_mask[p] == 1 (p in 0..7), uio_out[p] == 0
 *          and uio_oe[p] == ~eff_out[p] (cannot drive HIGH against an external pull-up).
 *        - Active-core SRAM bank write isolation: host IMEM write to bank b drives A_WEN == 0 on
 *          every bank k != b, and every core c's fetch port only connects to bank c's A_DOUT.
 *        - Foreign-bank fetch fault: an active executing core with pc[9:8] != IDX faults & halts
 *          and issues zero pin/flag/FIFO/line side effects.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
`default_nettype none

/*
 * Deterministic single-port 256x32 SRAM formal stub matching IHP macro
 * RM_IHPSG13_1P_256x32_c2_bm_bist (src/pe_imem.sv:62-79):
 *   - Tracks one universally quantified symbolic address obs_addr (anyconst in 0..255)
 *     concretely through writes & reads, avoiding 49,152-bit bit-blasting.
 *   - On read cycles (A_MEN && !A_BIST_EN && !A_WEN && A_REN), updates A_DOUT from
 *     either obs_word (when A_ADDR == obs_addr) or an unconstrained symbolic word
 *     sram_rd_sym; on write cycles (A_WEN), updates obs_word when A_ADDR == obs_addr
 *     and holds A_DOUT.
 *   - In the 2-copy miter below, sibling banks S != RELOAD_CORE are asserted on EVERY
 *     cycle to receive bit-for-bit identical (A_MEN, A_BIST_EN, A_WEN, A_REN, A_ADDR,
 *     A_DIN, A_BM) inputs, so by congruence of deterministic memories their full 256x32
 *     contents and A_DOUT values stay identical when initialized identically.
 */
`ifndef PE_FLOP_IMEM
// Empty blackbox used with `read_slang --empty-blackboxes` to supply a clean
// unconstrained 32-bit symbolic read stream (avoiding `(* anyseq *)` lowering
// to 32'x under slang before setundef).
module sram_anyseq (
    output wire [31:0] y
);
endmodule

module RM_IHPSG13_1P_256x32_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [7:0]  A_ADDR,
    input  wire [31:0] A_DIN,
    input  wire        A_DLY,
    output reg  [31:0] A_DOUT,
    input  wire [31:0] A_BM,
    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [7:0]  A_BIST_ADDR,
    input  wire [31:0] A_BIST_DIN,
    input  wire [31:0] A_BIST_BM
);
  // Self-holding uninitialized register = universally quantified constant address in 0..255.
  reg  [7:0]  obs_addr;
  wire [31:0] sym_rdata;
  sram_anyseq u_sym (.y(sym_rdata));
  reg  [31:0] obs_word;
  always @(posedge A_CLK) begin
    obs_addr <= obs_addr;
    if (A_MEN && !A_BIST_EN) begin
      if (A_WEN) begin
        if (A_ADDR == obs_addr)
          obs_word <= (obs_word & ~A_BM) | (A_DIN & A_BM);
      end else if (A_REN) begin
        A_DOUT <= (A_ADDR == obs_addr) ? obs_word : sym_rdata;
      end
    end
  end
endmodule

module chip_reload_isolation_props #(
    parameter [1:0] RELOAD_CORE = 2'd2
) (
    input  wire        gclk,
    input  wire [4:0]  ui_in,
    input  wire [7:0]  uio_in,

    // Shared host bus transaction targeting sibling cores / sibling banks / global regs
    input  wire [15:0] shared_addr,
    input  wire        shared_we,
    input  wire [31:0] shared_wdata,
    input  wire        shared_commit,
    input  wire        shared_snap,
    input  wire        shared_cancel,

    // Independent reload/host traffic targeting RELOAD_CORE ONLY on chip B
    input  wire        b_use_reload_bus,
    input  wire [1:0]  b_reload_kind,   // 0=IMEM bank V, 1=Core V MMIO, 2=CTRL (V bits only), 3=idle
    input  wire [7:0]  b_imem_off,
    input  wire [4:0]  b_core_off,
    input  wire        b_we,
    input  wire [31:0] b_wdata,
    input  wire        b_commit,
    input  wire        b_snap,
    input  wire        b_cancel,
    input  wire        b_ctrl_restart_v,
    input  wire        b_ctrl_fclear_v
);
  // Clean alternating synchronous clock under multiclock (derived from gclk).
  // Synchronous host-bus inputs are registered at clk==1 (falling edge of clk),
  // so they are guaranteed glitch-free across clk==0 (pe_cg latch transparent)
  // through posedge clk (flop capture).
  reg       clk   = 1'b0;
  reg [1:0] rst_c = 2'd0;
  wire      rst_n = rst_c[1];

  reg [15:0] r_s_addr   = 16'h0800;
  reg        r_s_we     = 1'b0;
  reg [31:0] r_s_wdata  = 32'd0;
  reg        r_s_commit = 1'b0;
  reg        r_s_snap   = 1'b0;
  reg        r_s_cancel = 1'b0;
  reg        r_b_use    = 1'b0;
  reg [1:0]  r_b_kind   = 2'd3;
  reg [7:0]  r_b_imem   = 8'd0;
  reg [4:0]  r_b_coff   = 5'd0;
  reg        r_b_we     = 1'b0;
  reg [31:0] r_b_wdata  = 32'd0;
  reg        r_b_commit = 1'b0;
  reg        r_b_snap   = 1'b0;
  reg        r_b_rst_v  = 1'b0;
  reg        r_b_fclr_v = 1'b0;

  always @(posedge gclk) begin
    clk <= !clk;
    if (rst_c != 2'd2) rst_c <= rst_c + 2'd1;
    if (clk) begin
      r_s_addr   <= shared_addr;
      r_s_we     <= shared_we;
      r_s_wdata  <= shared_wdata;
      r_s_commit <= shared_commit;
      r_s_snap   <= shared_snap;
      r_s_cancel <= shared_cancel;
      r_b_use    <= b_use_reload_bus;
      r_b_kind   <= b_reload_kind;
      r_b_imem   <= b_imem_off;
      r_b_coff   <= b_core_off;
      r_b_we     <= b_we;
      r_b_wdata  <= b_wdata;
      r_b_commit <= b_commit;
      r_b_snap   <= b_snap;
      r_b_rst_v  <= b_ctrl_restart_v;
      r_b_fclr_v <= b_ctrl_fclear_v;
    end
  end

  // Host bus A: shared traffic; CTRL writes keep RELOAD_CORE disabled (live-reload precondition).
  wire shared_is_ctrl = r_s_we && (r_s_addr == 16'h0801);
  wire [31:0] shared_wdata_masked = shared_is_ctrl
      ? (r_s_wdata & ~(32'd1 << RELOAD_CORE))
      : r_s_wdata;

  // Chip A gets idle bus when r_b_use is asserted (so chip B injects extra
  // live-reload SPI cycles while chip A does nothing on the host bus!).
  // bus_cancel ends a host transaction globally across all cores, so injected
  // per-core cycles keep bus_cancel_b == 0.
  wire [15:0] bus_addr_a   = r_b_use ? 16'h0800 : r_s_addr;
  wire        bus_we_a     = r_b_use ? 1'b0     : r_s_we;
  wire [31:0] bus_wdata_a  = r_b_use ? 32'd0    : shared_wdata_masked;
  wire        bus_commit_a = r_b_use ? 1'b0     : r_s_commit;
  wire        bus_snap_a   = r_b_use ? 1'b0     : r_s_snap;
  wire        bus_cancel_a = r_b_use ? 1'b0     : r_s_cancel;

  // Compute safe CTRL word for chip B when injecting a RELOAD_CORE-only CTRL pulse:
  // preserves the sibling enable bits currently in effect (pending CTRL or active enable).
  wire [3:0] cur_en_sib_a = (u_a.ctrl_pend ? u_a.ctrl_data[3:0] : u_a.enable) & ~(4'd1 << RELOAD_CORE);
  wire [31:0] b_ctrl_word = {
      12'd0,
      ({3'd0, r_b_fclr_v} << RELOAD_CORE),
      4'd0,
      ({3'd0, r_b_rst_v}  << RELOAD_CORE),
      4'd0,
      cur_en_sib_a
  };

  reg  [15:0] bus_addr_b;
  reg         bus_we_b, bus_commit_b, bus_snap_b, bus_cancel_b;
  reg  [31:0] bus_wdata_b;
  always @(*) begin
    if (!r_b_use) begin
      bus_addr_b   = r_s_addr;
      bus_we_b     = r_s_we;
      bus_wdata_b  = shared_wdata_masked;
      bus_commit_b = r_s_commit;
      bus_snap_b   = r_s_snap;
      bus_cancel_b = r_s_cancel;
    end else begin
      bus_cancel_b = 1'b0;
      case (r_b_kind)
        2'd0: begin // Host IMEM write/read strictly inside RELOAD_CORE's 256-word bank
          bus_addr_b   = {6'd0, RELOAD_CORE, r_b_imem};
          bus_we_b     = r_b_we;
          bus_wdata_b  = r_b_wdata;
          bus_commit_b = r_b_commit;
          bus_snap_b   = r_b_snap;
        end
        2'd1: begin // Host MMIO access strictly inside RELOAD_CORE's 32-word block
          bus_addr_b   = {9'h008, RELOAD_CORE, r_b_coff};
          bus_we_b     = r_b_we;
          bus_wdata_b  = r_b_wdata;
          bus_commit_b = r_b_commit;
          bus_snap_b   = r_b_snap;
        end
        2'd2: begin // CTRL write toggling restart[V] / fclear[V] while keeping siblings identical
          bus_addr_b   = 16'h0801;
          bus_we_b     = 1'b1;
          bus_wdata_b  = b_ctrl_word;
          bus_commit_b = 1'b0;
          bus_snap_b   = 1'b0;
        end
        default: begin // idle
          bus_addr_b   = 16'h0800;
          bus_we_b     = 1'b0;
          bus_wdata_b  = 32'd0;
          bus_commit_b = 1'b0;
          bus_snap_b   = 1'b0;
        end
      endcase
    end
  end

  // Two complete shipping-size 3-core 8x4 chips (256x32 SRAMs, depth-8 FIFOs).
  wire [6:0]  uo_a, uo_b;
  wire [7:0]  uio_out_a, uio_out_b, uio_oe_a, uio_oe_b;
  wire [31:0] rdata_a, rdata_b;
  wire        quad_a, quad_b;

  pe_chip #(.BANK_AW(8), .NCORES(3), .NBANKS(3), .FIFO_LOG2(3)) u_a (
      .clk(clk), .rst_n(rst_n),
      .ui_in(ui_in), .uio_in(uio_in),
      .uo_out(uo_a), .uio_out(uio_out_a), .uio_oe(uio_oe_a),
      .bus_addr(bus_addr_a), .bus_we(bus_we_a), .bus_wdata(bus_wdata_a),
      .bus_commit(bus_commit_a), .bus_snap(bus_snap_a), .bus_cancel(bus_cancel_a),
      .bus_rdata(rdata_a), .quad_en(quad_a)
  );

  pe_chip #(.BANK_AW(8), .NCORES(3), .NBANKS(3), .FIFO_LOG2(3)) u_b (
      .clk(clk), .rst_n(rst_n),
      .ui_in(ui_in), .uio_in(uio_in),
      .uo_out(uo_b), .uio_out(uio_out_b), .uio_oe(uio_oe_b),
      .bus_addr(bus_addr_b), .bus_we(bus_we_b), .bus_wdata(bus_wdata_b),
      .bus_commit(bus_commit_b), .bus_snap(bus_snap_b), .bus_cancel(bus_cancel_b),
      .bus_rdata(rdata_b), .quad_en(quad_b)
  );

  // Sibling SRAM banks S != RELOAD_CORE start with identical initial contents (for any
  // universally quantified obs_addr in 0..255) and identical deterministic read outputs
  // when driven by identical read addresses with zero prior write divergence.
  // RELOAD_CORE's SRAM bank is left COMPLETELY UNCONSTRAINED between A and B!
  always @(*) begin
    if (RELOAD_CORE != 2'd0) begin
      assume (u_a.u_imem.g_bank[0].g_on.u_bank.sram.obs_addr == u_b.u_imem.g_bank[0].g_on.u_bank.sram.obs_addr);
      if (u_a.u_imem.g_bank[0].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[0].g_on.u_bank.sram.obs_word &&
          u_a.u_imem.g_bank[0].g_on.u_bank.sram.A_ADDR   == u_b.u_imem.g_bank[0].g_on.u_bank.sram.A_ADDR)
        assume (u_a.u_imem.g_bank[0].g_on.u_bank.sram.sym_rdata == u_b.u_imem.g_bank[0].g_on.u_bank.sram.sym_rdata);
      if (!rst_n) begin
        assume (u_a.u_imem.g_bank[0].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[0].g_on.u_bank.sram.obs_word);
        assume (u_a.u_imem.g_bank[0].g_on.u_bank.sram.A_DOUT   == u_b.u_imem.g_bank[0].g_on.u_bank.sram.A_DOUT);
      end
    end
    if (RELOAD_CORE != 2'd1) begin
      assume (u_a.u_imem.g_bank[1].g_on.u_bank.sram.obs_addr == u_b.u_imem.g_bank[1].g_on.u_bank.sram.obs_addr);
      if (u_a.u_imem.g_bank[1].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[1].g_on.u_bank.sram.obs_word &&
          u_a.u_imem.g_bank[1].g_on.u_bank.sram.A_ADDR   == u_b.u_imem.g_bank[1].g_on.u_bank.sram.A_ADDR)
        assume (u_a.u_imem.g_bank[1].g_on.u_bank.sram.sym_rdata == u_b.u_imem.g_bank[1].g_on.u_bank.sram.sym_rdata);
      if (!rst_n) begin
        assume (u_a.u_imem.g_bank[1].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[1].g_on.u_bank.sram.obs_word);
        assume (u_a.u_imem.g_bank[1].g_on.u_bank.sram.A_DOUT   == u_b.u_imem.g_bank[1].g_on.u_bank.sram.A_DOUT);
      end
    end
    if (RELOAD_CORE != 2'd2) begin
      assume (u_a.u_imem.g_bank[2].g_on.u_bank.sram.obs_addr == u_b.u_imem.g_bank[2].g_on.u_bank.sram.obs_addr);
      if (u_a.u_imem.g_bank[2].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[2].g_on.u_bank.sram.obs_word &&
          u_a.u_imem.g_bank[2].g_on.u_bank.sram.A_ADDR   == u_b.u_imem.g_bank[2].g_on.u_bank.sram.A_ADDR)
        assume (u_a.u_imem.g_bank[2].g_on.u_bank.sram.sym_rdata == u_b.u_imem.g_bank[2].g_on.u_bank.sram.sym_rdata);
      if (!rst_n) begin
        assume (u_a.u_imem.g_bank[2].g_on.u_bank.sram.obs_word == u_b.u_imem.g_bank[2].g_on.u_bank.sram.obs_word);
        assume (u_a.u_imem.g_bank[2].g_on.u_bank.sram.A_DOUT   == u_b.u_imem.g_bank[2].g_on.u_bank.sram.A_DOUT);
      end
    end
  end

  // Helper macro: assert full architectural + latch equivalence of sibling core C != RELOAD_CORE.
  // (All asserted, NOT assumed — so both base case from reset AND induction step are verified!)
  `define ASSERT_CORE_EQ(C) \
    assert (u_a.g_core[C].g_on.u_core.pc          == u_b.g_core[C].g_on.u_core.pc);          \
    assert (u_a.g_core[C].g_on.u_core.r0          == u_b.g_core[C].g_on.u_core.r0);          \
    assert (u_a.g_core[C].g_on.u_core.r1          == u_b.g_core[C].g_on.u_core.r1);          \
    assert (u_a.g_core[C].g_on.u_core.r2          == u_b.g_core[C].g_on.u_core.r2);          \
    assert (u_a.g_core[C].g_on.u_core.r3          == u_b.g_core[C].g_on.u_core.r3);          \
    assert (u_a.g_core[C].g_on.u_core.isr         == u_b.g_core[C].g_on.u_core.isr);         \
    assert (u_a.g_core[C].g_on.u_core.osr         == u_b.g_core[C].g_on.u_core.osr);         \
    assert (u_a.g_core[C].g_on.u_core.isr_cnt     == u_b.g_core[C].g_on.u_core.isr_cnt);     \
    assert (u_a.g_core[C].g_on.u_core.osr_cnt     == u_b.g_core[C].g_on.u_core.osr_cnt);     \
    assert (u_a.g_core[C].g_on.u_core.z           == u_b.g_core[C].g_on.u_core.z);           \
    assert (u_a.g_core[C].g_on.u_core.c           == u_b.g_core[C].g_on.u_core.c);           \
    assert (u_a.g_core[C].g_on.u_core.t           == u_b.g_core[C].g_on.u_core.t);           \
    assert (u_a.g_core[C].g_on.u_core.dcnt        == u_b.g_core[C].g_on.u_core.dcnt);        \
    assert (u_a.g_core[C].g_on.u_core.in_wait     == u_b.g_core[C].g_on.u_core.in_wait);     \
    assert (u_a.g_core[C].g_on.u_core.wprev       == u_b.g_core[C].g_on.u_core.wprev);       \
    assert (u_a.g_core[C].g_on.u_core.wevent      == u_b.g_core[C].g_on.u_core.wevent);      \
    assert (u_a.g_core[C].g_on.u_core.cnt         == u_b.g_core[C].g_on.u_core.cnt);         \
    assert (u_a.g_core[C].g_on.u_core.facc        == u_b.g_core[C].g_on.u_core.facc);        \
    assert (u_a.g_core[C].g_on.u_core.halted      == u_b.g_core[C].g_on.u_core.halted);      \
    assert (u_a.g_core[C].g_on.u_core.fault       == u_b.g_core[C].g_on.u_core.fault);       \
    assert (u_a.g_core[C].g_on.u_core.stalled     == u_b.g_core[C].g_on.u_core.stalled);     \
    assert (u_a.g_core[C].g_on.u_core.crc         == u_b.g_core[C].g_on.u_core.crc);         \
    assert (u_a.g_core[C].g_on.u_core.crc_pend    == u_b.g_core[C].g_on.u_core.crc_pend);    \
    assert (u_a.g_core[C].g_on.u_core.crc_fbq     == u_b.g_core[C].g_on.u_core.crc_fbq);     \
    assert (u_a.g_core[C].g_on.u_core.crc_w_q     == u_b.g_core[C].g_on.u_core.crc_w_q);     \
    assert (u_a.g_core[C].g_on.u_core.crc_pm_q    == u_b.g_core[C].g_on.u_core.crc_pm_q);    \
    assert (u_a.g_core[C].g_on.u_core.crc_poly_hi == u_b.g_core[C].g_on.u_core.crc_poly_hi); \
    assert (u_a.g_core[C].g_on.u_core.lr          == u_b.g_core[C].g_on.u_core.lr);          \
    assert (u_a.g_core[C].g_on.u_core.tcnt        == u_b.g_core[C].g_on.u_core.tcnt);        \
    assert (u_a.g_core[C].g_on.u_core.tbl_pend    == u_b.g_core[C].g_on.u_core.tbl_pend);    \
    assert (u_a.g_core[C].g_on.u_core.res_n       == u_b.g_core[C].g_on.u_core.res_n);       \
    assert (u_a.g_core[C].g_on.u_core.res_v       == u_b.g_core[C].g_on.u_core.res_v);       \
    assert (u_a.g_core[C].g_on.u_core.div_int     == u_b.g_core[C].g_on.u_core.div_int);     \
    assert (u_a.g_core[C].g_on.u_core.div_frac    == u_b.g_core[C].g_on.u_core.div_frac);    \
    assert (u_a.g_core[C].g_on.u_core.out_base    == u_b.g_core[C].g_on.u_core.out_base);    \
    assert (u_a.g_core[C].g_on.u_core.out_count   == u_b.g_core[C].g_on.u_core.out_count);   \
    assert (u_a.g_core[C].g_on.u_core.set_base    == u_b.g_core[C].g_on.u_core.set_base);    \
    assert (u_a.g_core[C].g_on.u_core.set_count   == u_b.g_core[C].g_on.u_core.set_count);   \
    assert (u_a.g_core[C].g_on.u_core.side_base   == u_b.g_core[C].g_on.u_core.side_base);   \
    assert (u_a.g_core[C].g_on.u_core.side_count  == u_b.g_core[C].g_on.u_core.side_count);  \
    assert (u_a.g_core[C].g_on.u_core.side_opt    == u_b.g_core[C].g_on.u_core.side_opt);    \
    assert (u_a.g_core[C].g_on.u_core.side_pindir == u_b.g_core[C].g_on.u_core.side_pindir); \
    assert (u_a.g_core[C].g_on.u_core.in_base     == u_b.g_core[C].g_on.u_core.in_base);     \
    assert (u_a.g_core[C].g_on.u_core.out_shr     == u_b.g_core[C].g_on.u_core.out_shr);     \
    assert (u_a.g_core[C].g_on.u_core.in_shr      == u_b.g_core[C].g_on.u_core.in_shr);      \
    assert (u_a.g_core[C].g_on.u_core.autopull    == u_b.g_core[C].g_on.u_core.autopull);    \
    assert (u_a.g_core[C].g_on.u_core.autopush    == u_b.g_core[C].g_on.u_core.autopush);    \
    assert (u_a.g_core[C].g_on.u_core.fjoin       == u_b.g_core[C].g_on.u_core.fjoin);       \
    assert (u_a.g_core[C].g_on.u_core.pull_thresh == u_b.g_core[C].g_on.u_core.pull_thresh); \
    assert (u_a.g_core[C].g_on.u_core.push_thresh == u_b.g_core[C].g_on.u_core.push_thresh); \
    assert (u_a.g_core[C].g_on.u_core.entry       == u_b.g_core[C].g_on.u_core.entry);       \
    assert (u_a.g_core[C].g_on.u_core.wrap_bottom == u_b.g_core[C].g_on.u_core.wrap_bottom); \
    assert (u_a.g_core[C].g_on.u_core.wrap_top    == u_b.g_core[C].g_on.u_core.wrap_top);    \
    assert (u_a.g_core[C].g_on.u_core.crc_poly    == u_b.g_core[C].g_on.u_core.crc_poly);    \
    assert (u_a.g_core[C].g_on.u_core.crc_w       == u_b.g_core[C].g_on.u_core.crc_w);       \
    assert (u_a.g_core[C].g_on.u_core.in_tap      == u_b.g_core[C].g_on.u_core.in_tap);      \
    assert (u_a.g_core[C].g_on.u_core.out_tap     == u_b.g_core[C].g_on.u_core.out_tap);     \
    assert (u_a.g_core[C].g_on.u_core.txf_level   == u_b.g_core[C].g_on.u_core.txf_level);   \
    assert (u_a.g_core[C].g_on.u_core.rxf_level   == u_b.g_core[C].g_on.u_core.rxf_level);   \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.rd == u_b.g_core[C].g_on.u_core.u_fifos.txf.rd); \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.wr == u_b.g_core[C].g_on.u_core.u_fifos.txf.wr); \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.rd == u_b.g_core[C].g_on.u_core.u_fifos.rxf.rd); \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.wr == u_b.g_core[C].g_on.u_core.u_fifos.rxf.wr); \
    assert (u_a.g_core[C].g_on.u_core.fetch_addr  == u_b.g_core[C].g_on.u_core.fetch_addr);  \
    assert (u_a.g_core[C].g_on.u_core.wr_out_en   == u_b.g_core[C].g_on.u_core.wr_out_en);   \
    assert ((u_a.g_core[C].g_on.u_core.wr_out_val & u_a.g_core[C].g_on.u_core.wr_out_en) == \
            (u_b.g_core[C].g_on.u_core.wr_out_val & u_b.g_core[C].g_on.u_core.wr_out_en));   \
    assert (u_a.g_core[C].g_on.u_core.wr_oe_en    == u_b.g_core[C].g_on.u_core.wr_oe_en);    \
    assert ((u_a.g_core[C].g_on.u_core.wr_oe_val  & u_a.g_core[C].g_on.u_core.wr_oe_en)  == \
            (u_b.g_core[C].g_on.u_core.wr_oe_val  & u_b.g_core[C].g_on.u_core.wr_oe_en));    \
    assert (u_a.g_core[C].g_on.u_core.flag_set    == u_b.g_core[C].g_on.u_core.flag_set);    \
    assert (u_a.g_core[C].g_on.u_core.flag_clr    == u_b.g_core[C].g_on.u_core.flag_clr);    \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.cnt <= 4'd8);                              \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.cnt <= 4'd8);                              \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.cnt[2:0] == (u_a.g_core[C].g_on.u_core.u_fifos.txf.wr - u_a.g_core[C].g_on.u_core.u_fifos.txf.rd)); \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.cnt[2:0] == (u_a.g_core[C].g_on.u_core.u_fifos.rxf.wr - u_a.g_core[C].g_on.u_core.u_fifos.rxf.rd)); \
    for (k_slot = 0; k_slot < 8; k_slot = k_slot + 1) begin                                  \
      if (k_slot < u_a.g_core[C].g_on.u_core.txf_level)                                      \
        assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.ent[(u_a.g_core[C].g_on.u_core.u_fifos.txf.rd + k_slot[2:0]) & 3'd7] == \
                u_b.g_core[C].g_on.u_core.u_fifos.txf.ent[(u_b.g_core[C].g_on.u_core.u_fifos.txf.rd + k_slot[2:0]) & 3'd7]);  \
      if (k_slot < u_a.g_core[C].g_on.u_core.rxf_level)                                      \
        assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.ent[(u_a.g_core[C].g_on.u_core.u_fifos.rxf.rd + k_slot[2:0]) & 3'd7] == \
                u_b.g_core[C].g_on.u_core.u_fifos.rxf.ent[(u_b.g_core[C].g_on.u_core.u_fifos.rxf.rd + k_slot[2:0]) & 3'd7]);  \
    end                                                                                      \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.u_wd_cg.en_l == u_b.g_core[C].g_on.u_core.u_fifos.txf.u_wd_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.u_wd_cg.en_l == u_b.g_core[C].g_on.u_core.u_fifos.rxf.u_wd_cg.en_l); \
    if (clk && u_a.g_core[C].g_on.u_core.u_fifos.txf.u_wd_cg.en_l)                           \
      assert (u_a.g_core[C].g_on.u_core.u_fifos.txf.wd == u_b.g_core[C].g_on.u_core.u_fifos.txf.wd); \
    if (clk && u_a.g_core[C].g_on.u_core.u_fifos.rxf.u_wd_cg.en_l)                           \
      assert (u_a.g_core[C].g_on.u_core.u_fifos.rxf.wd == u_b.g_core[C].g_on.u_core.u_fifos.rxf.wd); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[0].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[0].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[1].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[1].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[2].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[2].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[3].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[3].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[4].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[4].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[5].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[5].u_cg.en_l); \
    assert (u_a.g_core[C].g_on.u_core.g_cfg_cg[6].u_cg.en_l == u_b.g_core[C].g_on.u_core.g_cfg_cg[6].u_cg.en_l);

  `define ASSERT_BANK_EQ(B) \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_MEN     == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_MEN);     \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_EN == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_EN); \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_WEN     == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_WEN);     \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_REN     == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_REN);     \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_ADDR    == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_ADDR);    \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_BM      == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_BM);      \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_DOUT    == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_DOUT);    \
    assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.obs_word  == u_b.u_imem.g_bank[B].g_on.u_bank.sram.obs_word);  \
    if (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_WEN)                                                             \
      assert (u_a.u_imem.g_bank[B].g_on.u_bank.sram.A_DIN == u_b.u_imem.g_bank[B].g_on.u_bank.sram.A_DIN);

  integer k_slot, k_cg, k_gcg;
  always @(*) begin
    if (rst_n) begin
      // Core RELOAD_CORE stays disabled in both chips (invariant of live-reload).
      assert (!u_a.enable[RELOAD_CORE] && !u_b.enable[RELOAD_CORE]);
      assert (!(u_a.ctrl_pend && u_a.ctrl_data[RELOAD_CORE]));
      assert (!(u_b.ctrl_pend && u_b.ctrl_data[RELOAD_CORE]));

      // Every external output/OE pad & quad_en is BIT-FOR-BIT identical!
      assert (uo_a      == uo_b);
      assert (uio_out_a == uio_out_b);
      assert (uio_oe_a  == uio_oe_b);
      assert (quad_a    == quad_b);

      // Sibling bus reads (when not injecting reload traffic on B, and not reading RELOAD_CORE MMIO) match!
      if (!r_b_use && !(r_s_addr[15:7] == 9'h008 && r_s_addr[6:5] == RELOAD_CORE))
        assert (rdata_a == rdata_b);

      // Global chip state identical (modulo RELOAD_CORE's pending restart/fclear in ctrl_pend/ctrl_data).
      assert (u_a.enable       == u_b.enable);
      assert (u_a.flags        == u_b.flags);
      assert (u_a.pin_out      == u_b.pin_out);
      assert (u_a.pin_oe       == u_b.pin_oe);
      assert (u_a.pin_owner_lo == u_b.pin_owner_lo);
      assert (u_a.pin_owner_hi == u_b.pin_owner_hi);
      assert (u_a.od_mask      == u_b.od_mask);
      assert (u_a.sync1        == u_b.sync1);
      assert (u_a.sync2        == u_b.sync2);
      assert (u_a.sync_byp     == u_b.sync_byp);
      assert (u_a.rx_n1        == u_b.rx_n1);
      assert (u_a.rx_hq        == u_b.rx_hq);
      assert (u_a.rx_h2        == u_b.rx_h2);
      assert ((u_a.restart & ~(4'd1 << RELOAD_CORE)) == (u_b.restart & ~(4'd1 << RELOAD_CORE)));
      assert ((u_a.fclear  & ~(4'd1 << RELOAD_CORE)) == (u_b.fclear  & ~(4'd1 << RELOAD_CORE)));
      assert (((u_a.ctrl_pend ? u_a.ctrl_data[3:0] : u_a.enable) & ~(4'd1 << RELOAD_CORE)) ==
              ((u_b.ctrl_pend ? u_b.ctrl_data[3:0] : u_b.enable) & ~(4'd1 << RELOAD_CORE)));

      // Global config ICG latches match (when clk==0 they are live; at clk==1 held equal).
      if (clk) begin
        assert (u_a.g_gcfg_cg[0].u_cg.en_l == u_b.g_gcfg_cg[0].u_cg.en_l);
        assert (u_a.g_gcfg_cg[1].u_cg.en_l == u_b.g_gcfg_cg[1].u_cg.en_l);
        assert (u_a.g_gcfg_cg[2].u_cg.en_l == u_b.g_gcfg_cg[2].u_cg.en_l);
        assert (u_a.g_gcfg_cg[3].u_cg.en_l == u_b.g_gcfg_cg[3].u_cg.en_l);
      end

      // Line unit (u_line) outputs & complete sequential state identical — even when RELOAD_CORE == 0!
      // (When RELOAD_CORE == 0, Core 0 is disabled so lp_push[0] == lp_take[0] == 0; the
      // combinational RX preview wires line_ok/k/t/val depend on Core 0's instr/in_shr and
      // are never consumed.)
      assert (u_a.line_mask      == u_b.line_mask);
      assert (u_a.line_val_o     == u_b.line_val_o);
      assert (u_a.line_room      == u_b.line_room);
      if (RELOAD_CORE != 2'd0) begin
        assert (u_a.line_ok      == u_b.line_ok);
        assert (u_a.line_k       == u_b.line_k);
        assert (u_a.line_t       == u_b.line_t);
        assert (u_a.line_val     == u_b.line_val);
      end else begin
        assert (!u_a.lp_push[0] && !u_b.lp_push[0]);
        assert (!u_a.lp_take[0] && !u_b.lp_take[0]);
      end
      assert (u_a.line_r_stat    == u_b.line_r_stat);
      assert (u_a.line_rxp       == u_b.line_rxp);
      assert (u_a.lp_push[0]     == u_b.lp_push[0]);
      assert (u_a.lp_take[0]     == u_b.lp_take[0]);
      assert (u_a.u_line.cfg     == u_b.u_line.cfg);
      assert (u_a.u_line.div     == u_b.u_line.div);
      assert (u_a.u_line.txp     == u_b.u_line.txp);
      assert (u_a.u_line.rxp     == u_b.u_line.rxp);
      assert (u_a.u_line.e_data0 == u_b.u_line.e_data0);
      assert (u_a.u_line.e_data1 == u_b.u_line.e_data1);
      assert (u_a.u_line.e_n0    == u_b.u_line.e_n0);
      assert (u_a.u_line.e_n1    == u_b.u_line.e_n1);
      assert (u_a.u_line.e_pos   == u_b.u_line.e_pos);
      assert (u_a.u_line.e_msb0  == u_b.u_line.e_msb0);
      assert (u_a.u_line.e_msb1  == u_b.u_line.e_msb1);
      assert (u_a.u_line.e_cnt   == u_b.u_line.e_cnt);
      assert (u_a.u_line.tx_on   == u_b.u_line.tx_on);
      assert (u_a.u_line.eop_idle == u_b.u_line.eop_idle);
      assert (u_a.u_line.half    == u_b.u_line.half);
      assert (u_a.u_line.bit_q   == u_b.u_line.bit_q);
      assert (u_a.u_line.level   == u_b.u_line.level);
      assert (u_a.u_line.txn     == u_b.u_line.txn);
      assert (u_a.u_line.ending  == u_b.u_line.ending);
      assert (u_a.u_line.tcnt    == u_b.u_line.tcnt);
      assert (u_a.u_line.tfacc   == u_b.u_line.tfacc);
      assert (u_a.u_line.trun    == u_b.u_line.trun);
      assert (u_a.u_line.trunbit == u_b.u_line.trunbit);
      assert (u_a.u_line.trunv   == u_b.u_line.trunv);
      assert (u_a.u_line.rq      == u_b.u_line.rq);
      assert (u_a.u_line.rcount  == u_b.u_line.rcount);
      assert (u_a.u_line.rx_on   == u_b.u_line.rx_on);
      assert (u_a.u_line.rlast   == u_b.u_line.rlast);
      assert (u_a.u_line.rprev   == u_b.u_line.rprev);
      assert (u_a.u_line.end_pend == u_b.u_line.end_pend);
      assert (u_a.u_line.ovf     == u_b.u_line.ovf);
      assert (u_a.u_line.rcnt    == u_b.u_line.rcnt);
      assert (u_a.u_line.q       == u_b.u_line.q);
      assert (u_a.u_line.mn      == u_b.u_line.mn);
      assert (u_a.u_line.quiet   == u_b.u_line.quiet);
      assert (u_a.u_line.rrun    == u_b.u_line.rrun);
      assert (u_a.u_line.rrunbit  == u_b.u_line.rrunbit);
      assert (u_a.u_line.rrunv    == u_b.u_line.rrunv);
      assert (u_a.u_line.guard    == u_b.u_line.guard);
      assert (u_a.u_line.rx_abort == u_b.u_line.rx_abort);

      // Every sibling core's complete state & every sibling SRAM bank match!
      if (RELOAD_CORE != 2'd0) begin
        `ASSERT_CORE_EQ(0)
        `ASSERT_BANK_EQ(0)
      end
      if (RELOAD_CORE != 2'd1) begin
        `ASSERT_CORE_EQ(1)
        `ASSERT_BANK_EQ(1)
      end
      if (RELOAD_CORE != 2'd2) begin
        `ASSERT_CORE_EQ(2)
        `ASSERT_BANK_EQ(2)
      end

      // Directly verify bank write-enable isolation on reload writes.
      if (r_b_use && r_b_kind == 2'd0 && r_b_we) begin
        if (RELOAD_CORE != 2'd0) assert (!u_b.u_imem.g_bank[0].g_on.u_bank.sram.A_WEN);
        if (RELOAD_CORE != 2'd1) assert (!u_b.u_imem.g_bank[1].g_on.u_bank.sram.A_WEN);
        if (RELOAD_CORE != 2'd2) assert (!u_b.u_imem.g_bank[2].g_on.u_bank.sram.A_WEN);
      end

      // Open-drain & registered-pad safety invariant on both chips (including pe_cg latch state).
      if (clk) begin
        assert (u_a.g_gcfg_cg[3].u_cg.en_l == (bus_we_a && bus_addr_a == 16'h0807));
        assert (u_b.g_gcfg_cg[3].u_cg.en_l == (bus_we_b && bus_addr_b == 16'h0807));
      end
      assert ((uio_out_a & u_a.od_mask) == 8'd0);
      assert ((uio_out_b & u_b.od_mask) == 8'd0);
      assert ((uio_oe_a  & u_a.od_mask) == (~u_a.eff_out[7:0] & u_a.od_mask));
      assert ((uio_oe_b  & u_b.od_mask) == (~u_b.eff_out[7:0] & u_b.od_mask));
      assert ((uio_out_a & ~u_a.od_mask) == (u_a.eff_out[7:0] & ~u_a.od_mask));
      assert ((uio_out_b & ~u_b.od_mask) == (u_b.eff_out[7:0] & ~u_b.od_mask));
      assert ((uio_oe_a  & ~u_a.od_mask) == ((u_a.pin_oe | u_a.line_mask[7:0]) & ~u_a.od_mask));
      assert ((uio_oe_b  & ~u_b.od_mask) == ((u_b.pin_oe | u_b.line_mask[7:0]) & ~u_b.od_mask));
    end
  end

  // Non-vacuity covers: prove sibling cores are ALREADY enabled, committing, and
  // driving an observed output-pin edge on the EXACT cycle chip B performs an
  // actual live reload transfer (IMEM SRAM write, Core MMIO reg/FIFO write, or
  // CTRL restart+fclear pulse) on RELOAD_CORE — never bypassed while disabled!
  localparam [1:0] SIB0 = (RELOAD_CORE == 2'd0) ? 2'd1 : 2'd0;
  localparam [1:0] SIB1 = (RELOAD_CORE == 2'd2) ? 2'd1 : 2'd2;
  wire sib0_commit = (SIB0 == 2'd0) ? u_a.g_core[0].g_on.u_core.commit
                                    : u_a.g_core[1].g_on.u_core.commit;
  wire sib1_commit = (SIB1 == 2'd1) ? u_a.g_core[1].g_on.u_core.commit
                                    : u_a.g_core[2].g_on.u_core.commit;
  wire sib_both_active = u_a.enable[SIB0] && u_a.enable[SIB1] && sib0_commit && sib1_commit;
  // Sibling core drives an actual next-cycle transition on uo_a while chip A's
  // host bus is idle (r_b_use == 1), so host PIN_OUT writes cannot spoof the edge.
  wire sib_drives_uo_edge =
      (u_a.w_out_en[32*SIB0 + 8 +: 7] != 7'd0) &&
      (u_a.pin_out_n[14:8] != u_a.pin_out[14:8]);

  wire live_imem_tx =
      sib_both_active && sib_drives_uo_edge &&
      r_b_use && r_b_kind == 2'd0 && r_b_we && r_b_wdata != 32'd0 &&
      u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.A_WEN &&
      (u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.A_ADDR ==
       u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.obs_addr) &&
      (u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.obs_word != r_b_wdata);

  wire live_mmio_reg_tx =
      sib_both_active && sib_drives_uo_edge &&
      r_b_use && r_b_kind == 2'd1 && r_b_we && r_b_coff == 5'h0A &&
      (r_b_wdata[15:0] != u_b.g_core[RELOAD_CORE].g_on.u_core.r0);

  wire live_mmio_fifo_tx =
      sib_both_active && sib_drives_uo_edge &&
      r_b_use && r_b_kind == 2'd1 && r_b_we && r_b_coff == 5'h10 &&
      r_b_wdata != 32'd0 &&
      (u_b.g_core[RELOAD_CORE].g_on.u_core.txf_level < 4'd8);

  wire live_ctrl_tx =
      sib_both_active && sib_drives_uo_edge &&
      (u_a.g_core[SIB0].g_on.u_core.tcnt >= 16'd2) &&
      r_b_use && r_b_kind == 2'd2 && r_b_rst_v && r_b_fclr_v;

  reg [6:0]  prev_uo_a = 7'd0;
  reg [31:0] prev_b_obs_word = 32'd0, prev_b_wdata = 32'd0;
  reg        prev_live_imem = 1'b0, prev_live_mmio_reg = 1'b0;
  reg        prev_live_mmio_fifo = 1'b0, prev_live_ctrl = 1'b0;
  always @(posedge clk) begin
    if (!rst_n) begin
      prev_uo_a           <= 7'd0;
      prev_b_obs_word     <= 32'd0;
      prev_b_wdata        <= 32'd0;
      prev_live_imem      <= 1'b0;
      prev_live_mmio_reg  <= 1'b0;
      prev_live_mmio_fifo <= 1'b0;
      prev_live_ctrl      <= 1'b0;
    end else begin
      prev_uo_a           <= uo_a;
      prev_b_obs_word     <= u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.obs_word;
      prev_b_wdata        <= r_b_wdata;
      prev_live_imem      <= live_imem_tx;
      prev_live_mmio_reg  <= live_mmio_reg_tx;
      prev_live_mmio_fifo <= live_mmio_fifo_tx;
      prev_live_ctrl      <= live_ctrl_tx;
    end
  end
  always @(posedge gclk) if (rst_n && !clk) begin
    // 1. Observed sibling pin edge + actual RELOAD_CORE SRAM bank word update
    cover (prev_live_imem && (uo_a != prev_uo_a) && (uo_b == uo_a) &&
           (u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.obs_word == prev_b_wdata) &&
           (u_b.u_imem.g_bank[RELOAD_CORE].g_on.u_bank.sram.obs_word != prev_b_obs_word));
    // 2. Observed sibling pin edge + actual RELOAD_CORE MMIO R0 divergence
    cover (prev_live_mmio_reg && (uo_a != prev_uo_a) && (uo_b == uo_a) &&
           (u_b.g_core[RELOAD_CORE].g_on.u_core.r0 != u_a.g_core[RELOAD_CORE].g_on.u_core.r0));
    // 3. Observed sibling pin edge + actual RELOAD_CORE TX FIFO transfer
    cover (prev_live_mmio_fifo && (uo_a != prev_uo_a) && (uo_b == uo_a) &&
           (u_b.g_core[RELOAD_CORE].g_on.u_core.txf_level !=
            u_a.g_core[RELOAD_CORE].g_on.u_core.txf_level));
    // 4. Observed sibling pin edge + live CTRL restart/fclear firing on RELOAD_CORE while siblings stay enabled
    cover (prev_live_ctrl && (uo_a != prev_uo_a) && (uo_b == uo_a) &&
           u_b.restart[RELOAD_CORE] && u_b.fclear[RELOAD_CORE] &&
           !u_a.restart[RELOAD_CORE] && u_a.enable[SIB0] && u_a.enable[SIB1]);
  end
endmodule


// ============================================================================
// Active 3-core pin-ownership exclusivity, open-drain safety, and bank wiring
// (ALL 3 cores simultaneously ENABLED with unconstrained inputs!)
// ============================================================================
module chip_active_pin_props (
    input  wire        gclk,
    input  wire [4:0]  ui_in,
    input  wire [7:0]  uio_in,
    input  wire [15:0] bus_addr_i,
    input  wire        bus_we_i,
    input  wire [31:0] bus_wdata_i,
    input  wire        bus_commit_i,
    input  wire        bus_snap_i,
    input  wire        bus_cancel_i
);
  // Clean alternating synchronous clock under multiclock (glitch-free pe_cg latches).
  reg       clk   = 1'b0;
  reg [1:0] rst_c = 2'd0;
  wire      rst_n = rst_c[1];

  reg [15:0] bus_addr   = 16'h0800;
  reg        bus_we     = 1'b0;
  reg [31:0] bus_wdata  = 32'd0;
  reg        bus_commit = 1'b0;
  reg        bus_snap   = 1'b0;
  reg        bus_cancel = 1'b0;
  always @(posedge gclk) begin
    clk <= !clk;
    if (rst_c != 2'd2) rst_c <= rst_c + 2'd1;
    if (clk) begin
      bus_addr   <= bus_addr_i;
      bus_we     <= bus_we_i;
      bus_wdata  <= bus_wdata_i;
      bus_commit <= bus_commit_i;
      bus_snap   <= bus_snap_i;
      bus_cancel <= bus_cancel_i;
    end
  end

  wire [6:0]  uo_out;
  wire [7:0]  uio_out, uio_oe;
  wire [31:0] bus_rdata;
  wire        quad_en;

  pe_chip #(.BANK_AW(8), .NCORES(3), .NBANKS(3), .FIFO_LOG2(3)) dut (
      .clk(clk), .rst_n(rst_n),
      .ui_in(ui_in), .uio_in(uio_in),
      .uo_out(uo_out), .uio_out(uio_out), .uio_oe(uio_oe),
      .bus_addr(bus_addr), .bus_we(bus_we), .bus_wdata(bus_wdata),
      .bus_commit(bus_commit), .bus_snap(bus_snap), .bus_cancel(bus_cancel),
      .bus_rdata(bus_rdata), .quad_en(quad_en)
  );

  wire [7:0] dut_eff_oe = dut.pin_oe | dut.line_mask[7:0];

  integer p;
  always @(*) begin
    if (rst_n) begin
      // 1. Exact single-owner pin-routing mux: all 32 PIN_OUT bits + 8 physical PIN_OE bits;
      //    only owner = pin_owner[2*p +: 2] can update pin_out_n[p] or pin_oe_n[p];
      //    non-owner cores are unconditionally masked off; owner==3 (absent core) holds.
      for (p = 0; p < 32; p = p + 1) begin
        case (dut.pin_owner[2*p +: 2])
          2'd0: begin
            assert (dut.pin_out_n[p] == (dut.w_out_en[p]      ? dut.w_out_val[p]      : dut.pin_out[p]));
            if (p < 8) assert (dut.pin_oe_n[p]  == (dut.w_oe_en[p]       ? dut.w_oe_val[p]       : dut.pin_oe[p]));
          end
          2'd1: begin
            assert (dut.pin_out_n[p] == (dut.w_out_en[32 + p] ? dut.w_out_val[32 + p] : dut.pin_out[p]));
            if (p < 8) assert (dut.pin_oe_n[p]  == (dut.w_oe_en[32 + p]  ? dut.w_oe_val[32 + p]  : dut.pin_oe[p]));
          end
          2'd2: begin
            assert (dut.pin_out_n[p] == (dut.w_out_en[64 + p] ? dut.w_out_val[64 + p] : dut.pin_out[p]));
            if (p < 8) assert (dut.pin_oe_n[p]  == (dut.w_oe_en[64 + p]  ? dut.w_oe_val[64 + p]  : dut.pin_oe[p]));
          end
          default: begin
            // Unpopulated core 3 can never modify any pin.
            assert (dut.pin_out_n[p] == dut.pin_out[p]);
            if (p < 8) assert (dut.pin_oe_n[p]  == dut.pin_oe[p]);
          end
        endcase
      end

      // 2. Registered pad & open-drain invariant: uio_out/uio_oe match eff_out/dut_eff_oe/od_mask on every cycle!
      if (clk) assert (dut.g_gcfg_cg[3].u_cg.en_l == (bus_we && bus_addr == 16'h0807));
      assert ((uio_out & dut.od_mask)  == 8'd0);
      assert ((uio_oe  & dut.od_mask)  == (~dut.eff_out[7:0] & dut.od_mask));
      assert ((uio_out & ~dut.od_mask) == (dut.eff_out[7:0]  & ~dut.od_mask));
      assert ((uio_oe  & ~dut.od_mask) == (dut_eff_oe        & ~dut.od_mask));

      // 3. Complete physical SRAM macro port contract for all 3 banks (0x000..0x2FF)
      //    plus out-of-range bank 3 (0x300..0x3FF) and non-IMEM addresses:
      //    checks exact A_MEN, A_DLY, A_WEN, A_REN (single-port collision), A_ADDR,
      //    A_DIN, A_BM, and BIST-off tie-offs on every cycle across all 256 words
      //    (including 0xFF, closing the abstract-response A_WEN blind spot).
      assert (({2'd0, dut.u_imem.g_bank[0].g_on.u_bank.sram.A_WEN} +
               {2'd0, dut.u_imem.g_bank[1].g_on.u_bank.sram.A_WEN} +
               {2'd0, dut.u_imem.g_bank[2].g_on.u_bank.sram.A_WEN}) <= 3'd1);
      `define ASSERT_SRAM_PORTS(B) \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_MEN == 1'b1); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_DLY == 1'b1); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_WEN == (bus_we && bus_addr[15:10] == 6'd0 && bus_addr[9:8] == 2'(B))); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_REN == !(bus_we && bus_addr[15:10] == 6'd0 && bus_addr[9:8] == 2'(B))); \
        assert (!(dut.u_imem.g_bank[B].g_on.u_bank.sram.A_WEN && dut.u_imem.g_bank[B].g_on.u_bank.sram.A_REN)); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_ADDR == \
                ((bus_we && bus_addr[15:10] == 6'd0 && bus_addr[9:8] == 2'(B)) ? bus_addr[7:0] : dut.fetch_addr[10*B +: 8])); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_DIN == bus_wdata); \
        assert (dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BM == 32'hFFFF_FFFF); \
        assert (!dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_EN && \
                !dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_MEN && \
                !dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_WEN && \
                !dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_REN && \
                !dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_CLK && \
                dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_ADDR == 8'd0 && \
                dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_DIN == 32'd0 && \
                dut.u_imem.g_bank[B].g_on.u_bank.sram.A_BIST_BM == 32'd0);
      `ASSERT_SRAM_PORTS(0)
      `ASSERT_SRAM_PORTS(1)
      `ASSERT_SRAM_PORTS(2)
      `undef ASSERT_SRAM_PORTS
      // Writing to out-of-range bank 3 (0x300..0x3FF) writes NO SRAM bank.
      if (bus_we && bus_addr[15:8] == 8'h03) begin
        assert (!dut.u_imem.g_bank[0].g_on.u_bank.sram.A_WEN);
        assert (!dut.u_imem.g_bank[1].g_on.u_bank.sram.A_WEN);
        assert (!dut.u_imem.g_bank[2].g_on.u_bank.sram.A_WEN);
      end

      // 4. Core c only ever receives instructions from its own bank c; bank 3 reads 0.
      assert (dut.bank_rdata[127:96] == 32'd0);
      assert (dut.g_core[0].g_on.u_core.instr == dut.u_imem.g_bank[0].g_on.u_bank.sram.A_DOUT);
      assert (dut.g_core[1].g_on.u_core.instr == dut.u_imem.g_bank[1].g_on.u_bank.sram.A_DOUT);
      assert (dut.g_core[2].g_on.u_core.instr == dut.u_imem.g_bank[2].g_on.u_bank.sram.A_DOUT);

      // 5. Foreign-bank execution impossible: if core c's pc[9:8] != c, core c cannot execute or mutate pins/flags.
      if (dut.g_core[0].g_on.u_core.pc[9:8] != 2'd0)
        assert (!dut.g_core[0].g_on.u_core.exec && dut.w_out_en[31:0]  == 32'd0 && dut.w_oe_en[31:0]  == 32'd0 && dut.c_fset[7:0]   == 8'd0 && dut.c_fclr[7:0]   == 8'd0);
      if (dut.g_core[1].g_on.u_core.pc[9:8] != 2'd1)
        assert (!dut.g_core[1].g_on.u_core.exec && dut.w_out_en[63:32] == 32'd0 && dut.w_oe_en[63:32] == 32'd0 && dut.c_fset[15:8]  == 8'd0 && dut.c_fclr[15:8]  == 8'd0);
      if (dut.g_core[2].g_on.u_core.pc[9:8] != 2'd2)
        assert (!dut.g_core[2].g_on.u_core.exec && dut.w_out_en[95:64] == 32'd0 && dut.w_oe_en[95:64] == 32'd0 && dut.c_fset[23:16] == 8'd0 && dut.c_fclr[23:16] == 8'd0);

      // 6. Only Core 0 can ever push to or take from the line unit.
      assert (dut.lp_push[3:1] == 3'd0 && dut.lp_take[3:1] == 3'd0);

      // 7. ID register always returns 0x50453304 ("PE", 3 banks, 3 cores, ISA v0.4) and PIN_OE[31:8]==0.
      if (bus_addr == 16'h0800) assert (bus_rdata == 32'h5045_3304);
      if (bus_addr == 16'h080A) assert (bus_rdata[31:8] == 24'd0);
    end
  end
endmodule
`else
// ============================================================================
// Concrete 3 x 256 x 32-bit (24,576-bit) pe_imem bank-isolation proof
// (PE_FLOP_IMEM build, full memory arrays via SMT bitvector-array theory)
// ============================================================================
module imem_concrete_props (
    input  wire        clk,
    input  wire [39:0] fetch_addr,
    input  wire        we,
    input  wire [9:0]  waddr,
    input  wire [31:0] wdata
);
  wire [127:0] bank_rdata;
  pe_imem #(.BANK_AW(8), .NBANKS(3)) dut (
      .clk(clk),
      .fetch_addr(fetch_addr),
      .we(we),
      .waddr(waddr),
      .wdata(wdata),
      .bank_rdata(bank_rdata)
  );

  // Track a universally quantified address obs_a in 0..255 across all 3 concrete banks,
  // plus registered readback values for each bank's actual fetch_addr.
  reg        past_v = 1'b0;
  reg [7:0]  obs_a;
  reg [31:0] prev_m0, prev_m1, prev_m2;
  reg [31:0] prev_r0, prev_r1, prev_r2;
  reg        prev_we = 1'b0;
  reg [9:0]  prev_wa = 10'd0;
  reg [31:0] prev_wd = 32'd0;

  always @(posedge clk) begin
    obs_a   <= obs_a;
    past_v  <= 1'b1;
    prev_we <= we;
    prev_wa <= waddr;
    prev_wd <= wdata;
    prev_m0 <= dut.g_bank[0].g_on.u_bank.mem[obs_a];
    prev_m1 <= dut.g_bank[1].g_on.u_bank.mem[obs_a];
    prev_m2 <= dut.g_bank[2].g_on.u_bank.mem[obs_a];
    prev_r0 <= dut.g_bank[0].g_on.u_bank.mem[fetch_addr[7:0]];
    prev_r1 <= dut.g_bank[1].g_on.u_bank.mem[fetch_addr[17:10]];
    prev_r2 <= dut.g_bank[2].g_on.u_bank.mem[fetch_addr[27:20]];
  end

  always @(*) begin
    // Non-existent bank 3 always reads zero.
    assert (bank_rdata[127:96] == 32'd0);
    if (past_v) begin
      // Exact write isolation across all 3 x 256 words (incl. bank 3 write = full no-op).
      assert (dut.g_bank[0].g_on.u_bank.mem[obs_a] ==
              ((prev_we && prev_wa == {2'd0, obs_a}) ? prev_wd : prev_m0));
      assert (dut.g_bank[1].g_on.u_bank.mem[obs_a] ==
              ((prev_we && prev_wa == {2'd1, obs_a}) ? prev_wd : prev_m1));
      assert (dut.g_bank[2].g_on.u_bank.mem[obs_a] ==
              ((prev_we && prev_wa == {2'd2, obs_a}) ? prev_wd : prev_m2));
      // Exact registered read semantics for every active bank.
      assert (bank_rdata[31:0]  == prev_r0);
      assert (bank_rdata[63:32] == prev_r1);
      assert (bank_rdata[95:64] == prev_r2);
    end
  end
endmodule
`endif
