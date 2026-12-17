# Wirelingo on Kria KV260 (FPGA Emulation Harness)

This directory packages the shipping Wirelingo RTL (`src/`) for pre-silicon emulation on an AMD Kria KV260 FPGA.

> **Status & Scope Boundary (`v0.4`, ID `0x50453304`)**
>
> - The FPGA staging script (`flow/fpga_profile.py`), Vivado build harness (`build.sh`, `build.tcl`, `kv260_top.v`, `pe_spim.v`, `pe_lab.v`), and host drivers (`host/`) are updated to `v0.4` (`0x50453304`, 8-bit physical `PIN_OE`, registered `UIO[7:0]` data+OE, and clean `LINE` RX remap).
> - Earlier `v0.2` and `v0.3` bitstreams ran on physical KV260 hardware (including real host-port bringup, fabric loopback, and Linux USB enumeration). **`v0.4` has been verified in cycle-model and RTL simulation only; physical KV260 board re-measurement of the `v0.4` bitstream is pending.**
> - FPGA emulation exercises RTL behavior in FPGA fabric (inferred BRAM, flip-flop FIFOs, FPGA timing and I/O); it does not substitute for ASIC post-PnR signoff (`evidence/v04-signoff-summary.json`).

## Architecture

`kv260_top.v` instantiates `tt_um_josusanmartin_protoemu` from `src/` after `flow/fpga_profile.py` maps ASIC macros to synthesizable FPGA equivalents without modifying `src/`:
- `RM_IHPSG13_1P_256x32_c2_bm_bist` SRAM macros → inferred FPGA RAM
- Latch-based FIFO storage → flip-flops
- `sg13cmos5l_lgcp_1` ICG cells → clock-enable logic

The Zynq UltraScale+ PS talks to the Tiny Tapeout pin interface through three AXI blocks:

| Block | Base Address | Role |
|---|---|---|
| AXI GPIO (`gpio0` / `gpio1`) | `0xA0000000` / `0xA0010000` | Bit-banged SPI host port (mirrors the TT demo board RP2350), `rst_n`, pad drive/sense, Gray-coded clock counter |
| `pe_spim.v` | `0xA0020000` | Hardware SPI / Quad-SPI master (`host/pe_spim.py`) for full-rate host-port testing (shared 50 MHz or asynchronous 45.93 MHz `mclk`) |
| `pe_lab.v` | `0xA0030000` | Build identity ROM (`RTL revision`, staged-file SHA-256) and on-fabric test stimuli (pattern generator, 400 MHz SPI device, wired-AND I²C loopback) |

## Building & Testing

### Check the staged FPGA RTL locally

```bash
# From the repository root with Python 3 and Icarus Verilog 13
python3 flow/fpga_profile.py --output build/kv260-check --cores 3 --fifo-log2 3
iverilog -g2012 -tnull -Ibuild/kv260-check/src -s tt_um_josusanmartin_protoemu \
  build/kv260-check/src/project.v build/kv260-check/src/*.sv
```

This checks elaboration of the staged three-core tile only. The public tree omits the KV260 wrapper simulation harness. Studio and Workbench run a browser cycle model and do not program the FPGA.

### Vivado Bitstream Build (KV260)

```bash
# Build 3-core v0.4 bitstream at 50 MHz (MMCM divider 24 = 1200/24 MHz):
./fpga/kv260/build.sh --cores 3 24

# Build at 48 MHz (divider 25, for USB-FS):
./fpga/kv260/build.sh --cores 3 25
```

`build.sh` runs `build_id.py` to embed the exact git revision and SHA-256 of staged RTL/fabric sources into `pe_lab`, refusing uncommitted RTL changes unless `ALLOW_DIRTY=1` is set.

### Host Scripts (`host/`)

- `host/bringup_kria.py` checks build identity via `pe_lab` and can read chip ID `0x50453304`. Its CRC-32 step requires `host/crc32_sink.pasm`, which is absent from this package.
- `board_smoke.py` orchestrates installation, loading and tests. The full sequence also requires `host/v2_demo.py`, which is absent here. Do not use this checkout as a complete board smoke kit.
- `host/pe_spim.py` / `host/pe_lab.py` — `ProtoEmu` transport and lab-fabric Python drivers.
- `host/fabric_guard.py` — safety interlock verifying PMOD pin direction before external wiring.
