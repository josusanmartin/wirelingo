# Wirelingo Architecture (`v0.4`, 8×4 `ttihp27a`)

<p align="center">
  <img src="figures/architecture-8x4.svg" alt="Wirelingo 8x4 three-core architecture" width="96%">
</p>

## Top-level structure

Wirelingo (`src/project.v` → `src/pe_chip.sv`) instantiates three identical protocol cores (`src/pe_core.sv`) sharing a 32-pin logical space (`P0..P31`), eight inter-core flags (`F0..F7`), one host SPI/QSPI bridge (`src/pe_hostport.sv`), and one hardware line coder (`src/pe_line.sv`, attached to Core 0):

| Block | Module | Shipping 8×4 parameters (`src/pe_config.vh`) |
|---|---|---|
| Top wrapper & reset clamp | `src/project.v` | 2-flop async-assert/sync-release `rstn`, raw+sync reset clamp `uio_oe = chip_oe & {8{rst_n && rstn}}`, quad-SPI MISO mux |
| Chip fabric & registered pads | `src/pe_chip.sv` | `NCORES = 3`, `NBANKS = 3`, chip ID `0x50453304`, 32-bit `PIN_OUT`, 8-bit `PIN_OE[7:0]`, same-cycle registered `pad_out[7:0]` / `pad_oe[7:0]` |
| Protocol execution cores | `src/pe_core.sv` | 3× deterministic 32-bit cores: 16.8 fractional clock divider, `R0..R3` + 16-bit ALU, `OSR`/`ISR` + auto-push/pull, 1–32-bit retimed CRC, `WAIT` (level/edge/masked/timeout), `CALL`/`RET`, table reads, `TICKS` |
| Private instruction SRAMs | `src/pe_imem.sv` | 3× `RM_IHPSG13_1P_256x32_c2_bm_bist` (`768 × 32` bits total); Core *c* fetches exclusively from Bank *c* (`pc[9:8] == c`), allowing live host upload into a halted core while running cores never stall |
| Latch FIFOs | `src/pe_fifos.sv`, `src/pe_fifo.sv`, `src/pe_cg.sv` | 8-word TX + 8-word RX per core (joinable to 16-word TX via `FJOIN_TX`), built from `dlhq` latches + clock-gated write enables (`79` ICGs chip-wide) |
| Shared line unit | `src/pe_line.sv` | NRZ / NRZI / Manchester TX+RX with bit stuffing, mid-bit CDR, raw RX queue consumed by Core 0 funnel, and guarded `RXP`/bypass remaps (`LINESTAT[21:20]`) |
| Host SPI / QSPI bridge | `src/pe_hostport.sv` | Mode 0 1-bit SPI (`ui[7:5]`/`uo[7]`) and optional 4-bit QSPI (`ui[5:2]`/`uo[7:4]`), source-synchronous `SCK` domain with synchronized `CS_n`/word handshakes |

## Why `v0.4` changed four RTL files from `v0.3`

Compared with the earlier `v0.3` (`0x50453303`) implementation, `v0.4` (`0x50453304`) makes four tightly scoped structural improvements across `project.v`, `pe_chip.sv`, `pe_core.sv`, and `pe_line.sv` (instruction encodings remain 100% compatible):

1. **Physical 8-bit `PIN_OE[7:0]`:** Only `uio[7:0]` (`P0..P7`) have physical output enables; `uo[6:0]` are output-only and `P15..P31` are input/virtual. Trimming the 24 dead `pin_oe[31:8]` flops removed the worst `v0.3` critical paths (`SRAM0 → pin_oe[21..23]`) while keeping full 32-bit `PIN_OUT[31:0]`.
2. **Same-cycle registered `pad_out[7:0]` & `pad_oe[7:0]` + reset clamp:** Final open-drain and line-unit output resolution is registered directly into `pad_out` and `pad_oe` on the same clock edge with zero added pin latency, and `project.v` clamps `uio_oe` with `rst_n && rstn`. This eliminates asynchronous reset HIGH pulses on open-drain pins (`0/771` cases across 3 PVT vs `1,761 ps` slow in `v0.3`) and cuts simultaneous `UIO[7:0]` edge spread to `69/109/160 ps` (fast/typ/slow).
3. **Simplified `pe_line` → `pe_core` RX funnel + safe RX remap:** `pe_line` exposes the raw oldest-at-bit-0 receive queue directly to Core 0 (dropping `line_in_shr`), and remapping `RXP` or input-synchronizer bypass cleanly finishes the in-flight sample and flags `LINESTAT[21:20]` (`RX_WAIT`/`RX_ABORT`) rather than glitching mid-frame.
4. **Stock clock tree (zero manual clock skew):** With the shortened SRAM-to-pad critical path, `v0.4` closes 50 MHz with standard OpenROAD CTS (`300 µm` macro clustering, `240 µm` buffer spacing, `root_only` NDR, max 8 loads/branch) and retires `v0.3`'s 64 manually delayed `LATE_CLOCK` registers completely.

## Pinout & die floorplan

<p align="center">
  <img src="figures/pinout-ttihp27a.svg" alt="Wirelingo 8x4 pinout" width="96%">
</p>

<p align="center">
  <img src="figures/die-floorplan-annotated.svg" alt="Wirelingo 8x4 floorplan and signoff summary" width="96%">
</p>

See [`docs/isa.md`](isa.md) for the complete register map and cycle timing, and [`docs/physical-limits.md`](physical-limits.md) for extracted STA, clock/SPI budgets, and electrical boundaries.
