# Hardcaml Post-Retime Parity Refresh on Frozen `ttihp27a` (2026-12-04)

Fresh post-retime parity verification of the OCaml / Hardcaml port (`ocaml/`) against
the frozen 3-core 8×4 `ttihp27a` tree (public tapeout anchor `55a7710fe7cb61201b8356ec50e93a1dc86073b2`,
frozen `src/` tree `854166a298085374f38f354806a11ab706dabdb4`, `src/` unmodified).

Evidence level: clean OCaml/Hardcaml build, Cyclesim expect tests, assembler/host/cycle-model
parity gates, and RTL-level cocotb simulation on the Hardcaml-generated 3-core Verilog
(`wirelingo_hc.v`). Not gate-level, FPGA, or silicon; the hardened chip remains built from `src/`.

## Toolchain (`protoemu-ocaml-ci:24.04`)

- **OCaml:** `5.3.0`
- **dune:** `3.25.0`
- **Icarus Verilog:** `12.0 (stable)`
- **cocotb:** `2.0.1` (Python `3.12.3`)

## Generated RTL Digests (`gen_rtl.exe`)

| Output file | Configuration | SHA-256 |
|---|---|---|
| `tapeout/wirelingo_hc.v` | 3-core 8×4 (`PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3`) | `4f40aacf9b50895b7e7d11088a79a9c74df9ab4fd0073fbf73b35e722d87b4c2` |
| `fallback/wirelingo_hc.v` | 2-core (`PE_NCORES=2 PE_NBANKS=2`) | `9919d2245249fd5c9b26b5fe17219074f547a1ecb4b4c29c0274808c6edec3d6` |
| `tapeout/pe_chip_impl.v` | 3-core lockstep `pe_chip` | `746eac3fa0420a678ac0ec7e2e34c552f18a1ae8d5f7a5f014ccb321a896b9cd` |

`tapeout/wirelingo_hc.v` is **bit-exact identical** (`4f40aacf…`) to the post-retime Verilog
formally proved equivalent to `src/` in [hardcaml-synth-20261117/](../hardcaml-synth-20261117/README.md)
(`10,763 / 10,763` points proven, `10 / 10` planted mutants caught).

## Gate Results

| Gate | Command | Result |
|---|---|---|
| Clean build & Hardcaml tests | `cd ocaml && dune build -j 8 && dune test -j 8` | **PASS** (all Hardcaml waveform expect tests + `line_cyclesim`: `200,000` cycles agree, `pushes=1485`, `takes=5832`, `frame_ends_seen=3395`) |
| Assembler parity (`wl_asm` vs `tools/pe/asm.py`) | `python3 test/asm_parity.py --fuzz 5000` | **PASS (`PARITY`, 0 disagree)**: 93 firmware files (`swd_probe` excluded); `firmware` ok=483 / err=579; `directed` ok=232 / err=237 / crash=3; `fuzz` ok=931 / err=4069; **6,534 total cases**, **343,528 `--bin` bytes** compared |
| Host-tool & disassembler parity (`wl_export` vs `pe.export` / `host.py` / `isa.disasm`) | `python3 test/host_parity.py` | **PASS (`bad=0`)**: 93 firmware + 2 v0.3 files; `export=1393`, `export_err=567`, `writes=244`, `listing=245`, `cli=21`, `cli_err=62`, `overrides=34`, `overrides_err=72`; **`200,000` `isa.disasm` words agree** |
| Cycle-model runner parity (`wl_run` vs `pe.modelhost`) | `python3 test/run_parity.py` | **PASS (`0 disagree`)**: **8 / 8** firmware runs (`uart_tx` 24, `ws2812` 97, `spi_master` 35, `dmx512_tx` 8, `eth10_tx` 4, `i2s_tx` 2000, `dshot600` 353, `nec_tx` 1193), **3,714 pin-change lines** compared |
| Hardcaml `pe_line` Cyclesim stress | `_build/default/test/line_cyclesim.exe 2000000 7` | **PASS**: **`2,000,000` cycles agree** (`seed 7`, `pushes=17411`, `takes=58835`, `frame_ends_seen=30595`) |
| Hardcaml-generated Verilog cocotb smoke (`wirelingo_hc.v` + `pe_cg.sv`) | `make -C test SIM=icarus TB=top IMEM=sram PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 SRC_DIR=<gen>/tapeout PROJECT_SOURCES="wirelingo_hc.v pe_cg.sv" COCOTB_TEST_MODULES=test COCOTB_TESTCASE=test_id,test_uart_tx,test_spi_master,test_host_port_fast,test_fetch_to_pin,test_call_ret` | **PASS (`6 / 6`, `0` fail, `0` skip, `14.04 s`)**: `test_id`, `test_uart_tx`, `test_spi_master`, `test_call_ret`, `test_fetch_to_pin`, `test_host_port_fast` (`quad write: 193 Mbit/s at SCK = clk (50 MHz)`) |

## Redactions

Run executed in an isolated container scratch copy (`/tmp/hc_work`) with the repository mounted
read-only; no local home-directory paths, hostnames, or credentials appear in this record.
