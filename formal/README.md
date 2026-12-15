# Formal Verification Property Matrix (`v0.4`)

This directory contains two independent formal verification stacks over the exact hardened `v0.4` RTL in [`src/`](../src/):
1. **SymbiYosys (`11` `.sby` suites, `35` tasks + `47` assertion-specific formal mutation checks / `45` distinct edits: `20` in `formal_highroi_mutants.py` + `27` in `formal_tier2_mutants.py`)** — bounded model checking, k-induction, and reachability covers via `yosys` + `slang` + `yices`/`bitwuzla`/`z3`.
2. **Lean 4 (`formal/lean/`)** — machine-checked `bv_decide` LRAT proofs, axiom audits, dual-solver (`bitwuzla` + `boolector`) SV→Lean SMT equivalence across all 9 `v0.4` RTL modules, and Yosys-vs-Slang frontend equivalence (`13/13` modules).

---

## 1. SymbiYosys Property Matrix (`make -C formal`)

| Suite (`.sby`) | Target RTL | Key properties proved | Boundary / assumptions | Reachability / mutants |
|---|---|---|---|---|
| `top_wrapper.sby` | `src/project.v` | `ena` irrelevance; 2-flop `rstn` sync; **raw+sync reset clamp** `uio_oe == chip_oe & {8{rst_n && rstn}}`; quad-SPI MISO mux (`cs_n`/`quad_en` safety) | `pe_chip` blackboxed at wrapper ports; async reset sequence | Non-idle covers + `formal_highroi_mutants.py` (`top_*`) |
| `chip_isolation.sby` | `src/pe_chip.sv`, `src/pe_imem.sv` | 3-core pin ownership isolation; absent Core 3 tied off; physical SRAM bank isolation (`A_WEN`/`A_REN`/`A_ADDR` never collide across running cores); registered `pad_out`/`pad_oe` & OD safety | `pe_core` & `pe_line` abstracted or constrained to bank protocol | Live-reload & pin-ownership covers + `formal_highroi_mutants.py` |
| `chip_mmio.sby` | `src/pe_chip.sv` | Full MMIO read/write equivalence (`ID = 0x50453304`, 8-bit `PIN_OE[7:0]`, `PIN_OUT`, `OD_MASK`, `SYNC_BYPASS`, `FLAGS`, `ENABLE`, `PIN_OWNER`, `LINE_*`) | Reference model `chip_mmio_ref.sv`; stubbed cores/line | Non-trivial MMIO read/write covers + `formal_tier2_mutants.py` |
| `core_isa.sby` | `src/pe_core.sv` | Full `2³²`-word single-cycle ISA equivalence (all opcodes, side-set/delay, ALU, `WAIT`, `CALL`/`RET`, `TBL`, retimed CRC-32, `IN LINE` raw funnel) | Reference `core_isa_ref.sv`; legal `line_k ≤ 32` | Observed-edge & actual-transfer covers + `formal_highroi_mutants.py` |
| `core.sby` | `src/pe_core.sv` | Core state invariants (`osr_cnt ≤ 32`, `isr_cnt ≤ 32`, `res_n ≤ 2`, halt/fault/bank-violation safety, FIFO host-reserve invariants) | Unconstrained instruction stream | Reachable execution covers + `core_mutants.sh` |
| `line_equiv.sby` | `src/pe_line.sv` | Full `pe_line` equivalence vs `line_equiv_ref.sv`: raw oldest-at-bit-0 `in_val`, `pad_mask_d`/`pad_val_d`, guarded `RXP`/bypass remap (`LINESTAT[21:20]`), `rprev` retention across `EN=0` | Uses reference-ready `r_room`/`r_in_ok` (no circular DUT assumption) | Genuine TX/RX transfer & remap covers + `formal_tier2_mutants.py` |
| `line.sby` | `src/pe_line.sv` | Queue-bound invariants (`tcount ≤ 32`, `rcount ≤ 32`, `in_k ≤ 32`), Manchester CDR no-wrap, NRZ reload bounds | Arbitrary line-input waveform | Reachable TX/RX covers |
| `fifos.sby` | `src/pe_fifos.sv`, `src/pe_fifo.sv` | Depths 4 & 8 FIFO pointer/count refinement, start-of-cycle push-while-full drop, `head`/`head2` read-ahead, joined 16-word `FJOIN_TX` ordering | Behavioural latch model for `pe_latch` | Full/empty/simultaneous push+pop covers |
| `hostport_ref.sby` | `src/pe_hostport.sv` | Full pin-level SPI/QSPI host bridge equivalence against `hostport_ref.sv` (1-bit & 4-bit commands, read dummy byte, `CS_n` reset abort, `host_ready` startup) | Synchronized `clk`/`sck` clock-ratio abstraction | 1-bit & quad R/W covers + `hostport_mutants.py` (13/13 CDC mutants) |
| `hostport.sby` | `src/pe_hostport.sv` | Host-port safety properties (no spurious write outside selected valid frame, reset clears outputs) | Single-clock sampled `sck`/`cs_n` | Active transaction covers |
| `pe_cg_equiv.sby` | `src/pe_cg.sv` | Behavioural `pe_cg` clock-gate model matches IHP `sg13cmos5l_lgcp_1` gate-level latch semantics | Functional gate truth table | Equivalence proof |

---

## 2. Lean 4 Verification & SV→Lean Bridge (`formal/lean/`)

Run with `REQUIRE_RTL_BRIDGE_SMT=1 formal/lean/verify.sh` (optional negative controls: `RUN_RTL_BRIDGE_NEG=1`):

- **SV→Lean extraction & dual-solver SMT (`32/32` UNSAT, `bitwuzla` + `boolector`, adversarial `X`):**
  - `check_rtl_bridge_smt.py` (`8/8`): `pe_core` (cores 0, 1, 2) + `pe_chip` pin/pad datapath
  - `check_full_isa_smt.py` (`6/6`, `264/264` outputs): full `2³²`-word `pe_core` (cores 0, 1, 2)
  - `check_periph_bridge_smt.py` (`10/10`, `259/259` outputs): `project.v` reset clamp, `pe_imem`, `pe_chip` full MMIO, `pe_line`, `pe_hostport`
  - `check_fifo_bridge_smt.py` (`8/8`): `pe_cg`, `pe_latch`, `pe_fifo`, `pe_fifos`
- **Dual-frontend equivalence (`check_frontend_equiv.py`):** `13/13` `v0.4` RTL modules proven bit-equivalent between Yosys `read_verilog -sv` and `read_slang` (`26/26` UNSAT).
- **Kernel-checked Lean 4 theorems (`0 sorry`, every public theorem axiom-audited via `audit_axioms.py`):**
  - End-to-end multi-cycle silicon bisimulation (`RtlTraceProofs.lean`, `RtlFifoBridge.lean`, `RtlPulseTeachFull.lean`, `RtlUartTx.lean`) tracking `v0.4`'s 8-bit `PIN_OE` and same-cycle registered `pad_out`/`pad_oe` flops directly onto physical pads.
  - `rtlTop_rst_clamp_safe`, `rtlChipFull_opendrain_safe`, `rtlChip_opendrain_safe` — machine-checked proof that reset clears `pad_out`/`pad_oe` and clamps `uio_oe = 0` on open-drain pins.
  - `wlcc` timing-certificate soundness (`DeadlineCert.lean`, `PulseTeachCert.lean`, `PulseTeachFull.lean`, `check_wlcc_cert.py`).
