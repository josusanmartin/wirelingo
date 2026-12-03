"""Tests for flow/sdf_prep.py: combinational INTERCONNECT folding vs preserving
explicit INTERCONNECT delays on sequential, latch, clock-gate, SRAM, and
TIMINGCHECK-bearing instances."""
import importlib.util
import os
import pathlib
import shutil
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SDF_PREP = ROOT / "flow/sdf_prep.py"


def load_sdf_prep():
    spec = importlib.util.spec_from_file_location("sdf_prep", SDF_PREP)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


SAMPLE_NL = """module dut (input clk, input rst_b, input d, input en, input gate, input [7:0] addr,
            output q_comb, output q_ff, output q_lat, output gclk, output [31:0] sram_q);
  wire n_comb, n_clk_ff, n_rst_ff, n_d_lat, n_g_lat, n_clk_icg, n_clk_sram, n_custom;
  sg13cmos5l_buf_2 u_b0 (.A(d), .X(n_comb));
  sg13cmos5l_and2_1 u_comb (.A(n_comb), .B(en), .X(q_comb));
  sg13cmos5l_buf_2 u_b1 (.A(clk), .X(n_clk_ff));
  sg13cmos5l_buf_2 u_b2 (.A(rst_b), .X(n_rst_ff));
  sg13cmos5l_buf_2 u_b3 (.A(d), .X(n_d_lat));
  sg13cmos5l_buf_2 u_b4 (.A(gate), .X(n_g_lat));
  sg13cmos5l_buf_2 u_b5 (.A(clk), .X(n_clk_icg));
  sg13cmos5l_buf_2 u_b6 (.A(clk), .X(n_clk_sram));
  sg13cmos5l_buf_2 u_b7 (.A(clk), .X(n_custom));
  sg13cmos5l_antennanp u_ant (.A(n_comb));
  sg13cmos5l_dfrbpq_1 u_ff (.CLK(n_clk_ff), .RESET_B(n_rst_ff), .D(d), .Q(q_ff));
  sg13cmos5l_dlhq_1 u_lat (.D(n_d_lat), .GATE(n_g_lat), .Q(q_lat));
  sg13cmos5l_lgcp_1 u_icg (.CLK(n_clk_icg), .GATE(en), .GCLK(gclk));
  custom_seq_cell u_custom (.CK(n_custom), .Q(q_comb));
  RM_IHPSG13_1P_256x32_c2_bm_bist \\u_chip.sram (.A_CLK(n_clk_sram), .A_DOUT(sram_q));
endmodule
"""

SAMPLE_SDF = """(DELAYFILE
 (SDFVERSION "3.0")
 (DESIGN "dut")
 (DIVIDER .)
 (TIMESCALE 1ns)
 (CELL
  (CELLTYPE "dut")
  (INSTANCE)
  (DELAY
   (ABSOLUTE
    (INTERCONNECT u_b0.X u_comb.A (0.200:0.200:0.200) (0.300:0.300:0.300))
    (INTERCONNECT u_b0.X u_ant.A (0.100:0.100:0.100) (0.100:0.100:0.100))
    (INTERCONNECT u_b1.X u_ff.CLK (2.000:2.000:2.000) (2.000:2.000:2.000))
    (INTERCONNECT u_b2.X u_ff.RESET_B (1.500:1.500:1.500) (1.500:1.500:1.500))
    (INTERCONNECT u_b3.X u_lat.D (1.200:1.200:1.200) (1.200:1.200:1.200))
    (INTERCONNECT u_b4.X u_lat.GATE (1.700:1.700:1.700) (1.700:1.700:1.700))
    (INTERCONNECT u_b5.X u_icg.CLK (2.300:2.300:2.300) (2.300:2.300:2.300))
    (INTERCONNECT u_b6.X u_chip\\.sram.A_CLK (2.500:2.500:2.500) (2.500:2.500:2.500))
    (INTERCONNECT u_b7.X u_custom.CK (1.100:1.100:1.100) (1.100:1.100:1.100))
   )
  )
 )
 (CELL
  (CELLTYPE "sg13cmos5l_and2_1")
  (INSTANCE u_comb)
  (DELAY (ABSOLUTE (IOPATH A X (0.100:0.100:0.100) (0.150:0.150:0.150))))
 )
 (CELL
  (CELLTYPE "sg13cmos5l_dfrbpq_1")
  (INSTANCE u_ff)
  (DELAY (ABSOLUTE
   (IOPATH CLK Q (0.500:0.500:0.500) (0.500:0.500:0.500))
   (IOPATH RESET_B Q () (0.400:0.400:0.400))
  ))
  (TIMINGCHECK (SETUP (posedge D) (posedge CLK) (0.100:0.100:0.100)))
 )
 (CELL
  (CELLTYPE "sg13cmos5l_dlhq_1")
  (INSTANCE u_lat)
  (DELAY (ABSOLUTE
   (IOPATH D Q (0.300:0.300:0.300) (0.300:0.300:0.300))
   (IOPATH GATE Q (0.400:0.400:0.400) (0.400:0.400:0.400))
  ))
 )
 (CELL
  (CELLTYPE "sg13cmos5l_lgcp_1")
  (INSTANCE u_icg)
  (DELAY (ABSOLUTE (IOPATH CLK GCLK (0.600:0.600:0.600) (0.600:0.600:0.600))))
 )
 (CELL
  (CELLTYPE "custom_seq_cell")
  (INSTANCE u_custom)
  (DELAY (ABSOLUTE (IOPATH CK Q (0.450:0.450:0.450) (0.450:0.450:0.450))))
  (TIMINGCHECK (WIDTH (posedge CK) (0.500:0.500:0.500)))
 )
 (CELL
  (CELLTYPE "RM_IHPSG13_1P_256x32_c2_bm_bist")
  (INSTANCE u_chip\\.sram)
  (DELAY (ABSOLUTE
   (IOPATH A_CLK A_DOUT[0] (3.000:3.000:3.000) (3.000:3.000:3.000))
   (IOPATH A_CLK A_DOUT[1] (3.100:3.100:3.100) (3.100:3.100:3.100))
  ))
 )
)
"""


def test_sdf_prep_folds_only_combinational_and_preserves_stateful_interconnects(tmp_path):
    mod = load_sdf_prep()
    nl_in = tmp_path / "in.nl.v"
    sdf_in = tmp_path / "in.sdf"
    nl_out = tmp_path / "out.nl.v"
    sdf_out = tmp_path / "out.sdf"
    nl_in.write_text(SAMPLE_NL)
    sdf_in.write_text(SAMPLE_SDF)
    mod.main(str(nl_in), str(sdf_in), str(nl_out), str(sdf_out))
    text = sdf_out.read_text()

    # Combinational cell INTERCONNECT is folded (0.300 max wire added to 0.100/0.150 -> 0.400/0.450).
    assert "u_comb.A" not in text
    assert "(IOPATH A X (0.400:0.400:0.400) (0.450:0.450:0.450))" in text
    # Antenna diode INTERCONNECT is dropped.
    assert "u_ant.A" not in text
    # Sequential, latch, ICG, SRAM, and TIMINGCHECK-bearing cells NEVER fold INTERCONNECT into IOPATH.
    for kept in (
        "(INTERCONNECT u_b1.X u_ff.CLK (2.000:2.000:2.000) (2.000:2.000:2.000))",
        "(INTERCONNECT u_b2.X u_ff.RESET_B (1.500:1.500:1.500) (1.500:1.500:1.500))",
        "(INTERCONNECT u_b3.X u_lat.D (1.200:1.200:1.200) (1.200:1.200:1.200))",
        "(INTERCONNECT u_b4.X u_lat.GATE (1.700:1.700:1.700) (1.700:1.700:1.700))",
        "(INTERCONNECT u_b5.X u_icg.CLK (2.300:2.300:2.300) (2.300:2.300:2.300))",
        "(INTERCONNECT u_b6.X esc_u_chip_sram.A_CLK (2.500:2.500:2.500) (2.500:2.500:2.500))",
        "(INTERCONNECT u_b7.X u_custom.CK (1.100:1.100:1.100) (1.100:1.100:1.100))",
    ):
        assert kept in text, kept
    # Their IOPATHs remain uninflated by wire delay (and SRAM per-bit IOPATHs merge cleanly).
    assert "(IOPATH CLK Q (0.500:0.500:0.500) (0.500:0.500:0.500))" in text
    assert "(IOPATH RESET_B Q () (0.400:0.400:0.400))" in text
    assert "(IOPATH D Q (0.300:0.300:0.300) (0.300:0.300:0.300))" in text
    assert "(IOPATH GATE Q (0.400:0.400:0.400) (0.400:0.400:0.400))" in text
    assert "(IOPATH CLK GCLK (0.600:0.600:0.600) (0.600:0.600:0.600))" in text
    assert "(IOPATH CK Q (0.450:0.450:0.450) (0.450:0.450:0.450))" in text
    assert "(IOPATH A_CLK A_DOUT (3.100:3.100:3.100) (3.100:3.100:3.100))" in text
    assert "(TIMINGCHECK" not in text


def test_sdf_prep_preserves_flop_clock_arrival_in_icarus(tmp_path):
    """End-to-end Icarus Verilog check: delayed u_ff.CLK via INTERCONNECT samples
    D at the delayed clock arrival (12.1 ns), not at the undelayed clock edge (10 ns)."""
    iverilog = shutil.which("iverilog") or os.path.expanduser("~/tools/oss-cad-suite/bin/iverilog")
    vvp = shutil.which("vvp") or os.path.expanduser("~/tools/oss-cad-suite/bin/vvp")
    pdk_root = os.environ.get("PDK_ROOT", os.path.expanduser("~/ttpdk"))
    stdcell = pathlib.Path(pdk_root) / "ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v"
    udp = pathlib.Path(pdk_root) / "ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_udp.v"
    if not (pathlib.Path(iverilog).exists() and stdcell.is_file() and udp.is_file()):
        pytest.skip("iverilog or IHP PDK verilog models not available")

    nl = """module dut (input clk, input rst_b, input d, output q);
  wire n_clk;
  sg13cmos5l_buf_2 u_buf (.A(clk), .X(n_clk));
  sg13cmos5l_dfrbpq_1 u_ff (.CLK(n_clk), .RESET_B(rst_b), .D(d), .Q(q));
endmodule
"""
    sdf = """(DELAYFILE
 (SDFVERSION "3.0")
 (DESIGN "dut")
 (DIVIDER .)
 (TIMESCALE 1ns)
 (CELL
  (CELLTYPE "dut")
  (INSTANCE)
  (DELAY (ABSOLUTE
   (INTERCONNECT u_buf.X u_ff.CLK (2.000:2.000:2.000) (2.000:2.000:2.000))
  ))
 )
 (CELL
  (CELLTYPE "sg13cmos5l_buf_2")
  (INSTANCE u_buf)
  (DELAY (ABSOLUTE (IOPATH A X (0.100:0.100:0.100) (0.100:0.100:0.100))))
 )
 (CELL
  (CELLTYPE "sg13cmos5l_dfrbpq_1")
  (INSTANCE u_ff)
  (DELAY (ABSOLUTE (IOPATH CLK Q (0.500:0.500:0.500) (0.500:0.500:0.500))))
 )
)
"""
    tb = f"""`timescale 1ns/1ps
module tb;
  reg clk = 0, rst_b = 0, d = 0;
  wire q;
  dut u_dut(.clk(clk), .rst_b(rst_b), .d(d), .q(q));
  initial $sdf_annotate("{tmp_path / 'out.sdf'}", u_dut);
  initial begin
    #2 rst_b = 1;
    #5 d = 1;       // t=7ns
    #3 clk = 1;     // t=10ns; delayed u_ff.CLK rises at 12.1ns
    #1 d = 0;       // t=11ns (before delayed clock arrival at 12.1ns!)
    #5;             // t=16ns: q must have captured d=0, NOT d=1
    $display("FINAL_Q=%b", q);
    if (q !== 1'b0) $fatal(1, "flop sampled undelayed clock!");
    $finish;
  end
endmodule
"""
    nl_in, sdf_in = tmp_path / "in.v", tmp_path / "in.sdf"
    nl_out, sdf_out = tmp_path / "out.v", tmp_path / "out.sdf"
    nl_in.write_text(nl)
    sdf_in.write_text(sdf)
    (tmp_path / "tb.v").write_text(tb)
    load_sdf_prep().main(str(nl_in), str(sdf_in), str(nl_out), str(sdf_out))

    sim_vvp = tmp_path / "sim.vvp"
    r1 = subprocess.run([iverilog, "-g2012", "-gspecify", "-ginterconnect", "-T", "typ",
                         "-DSIM", "-DGL_TEST", str(udp), str(stdcell), str(nl_out), str(tmp_path / "tb.v"),
                         "-o", str(sim_vvp)], capture_output=True, text=True)
    assert r1.returncode == 0, r1.stderr
    r2 = subprocess.run([vvp, str(sim_vvp)], capture_output=True, text=True)
    assert r2.returncode == 0, r2.stdout + r2.stderr
    assert "SDF ERROR" not in r2.stdout + r2.stderr
    assert "VPI error" not in r2.stdout + r2.stderr
    assert "FINAL_Q=0" in r2.stdout
