# Verification Architecture (`v0.4`)

<p align="center">
  <img src="figures/verification-pyramid.svg" alt="Wirelingo seven-layer verification stack with explicit unfabricated-silicon boundary" width="96%">
</p>

Wirelingo uses layered, independent verification so no single simulator, language, or proof abstraction is a single point of failure. Every layer below is backed by runnable commands in this repository, with its exact scope and limitations stated explicitly.

---

## 1. Layer-by-Layer Summary

| Layer | Tools / Artifacts | What is verified on `v0.4` (`0x50453304`) | Explicit boundary |
|---|---|---|---|
| **L1 — RTL, Model & Mutants** | Icarus Verilog + cocotb (`test/`), Python cycle model (`tools/pe/`), `sigrok-cli` | `33/33` top-level SPI tests (RTL & GL), random 3-core RTL↔model lockstep (`test_lockstep.py`, `test_line_lockstep.py`), `v0.4` contract & workflow guard suites (`test_v04_{contract,workflows}.py`), curated mutation harness (`test/mutants.py`) | Digital simulation; no analog pad/board models |
| **L2 — Independent OCaml Stack** | `ocaml/` (`asm`, `sim`, `wlcc`, `pulse`, `jsoo`, `rtl` Hardcaml) + `web/studio/wirelingo_core.js` | `95/95` firmware programs match Python bit-for-bit across `373` define sets (`95,703` relocated words, `0` mismatches); `v0.4` runtime contract (`0x50453304`, 8-bit `PIN_OE`, `LINESTAT[21:20]`); `4/4` Pulse-Teach seeds (incl. `>2⁵³` and `2¹²⁸−1`); `9/9` Studio Node test suites; `0` leaked paths/sourcemaps; Hardcaml `ocaml/rtl/` ported to `v0.4` and formally proven equivalent to `src/` via `ocaml/formal/equiv_port.py` | Independent implementation checks assembler, simulator, DSL, Studio logic, and Hardcaml RTL |
| **L3 — SymbiYosys Formal** | `formal/Makefile` (`11` `.sby` suites, `35` tasks: `24` prove + `11` cover, `yices`/`bitwuzla`/`z3`) | `35/35` bounded/k-induction proofs & covers PASS on `v0.4`: full-ISA `core_isa`, 3-core SRAM/pin isolation (`chip_isolation`), `project.v` reset clamp (`top_wrapper`), `pe_line` (`line_equiv` with reference-ready `r_room`/`r_in_ok`), `chip_mmio`, `fifos`, `hostport_ref`, `pe_cg_equiv`; **`47` formal mutation checks (`45` distinct edits: `20` in `formal_highroi_mutants.py` + `27` in `formal_tier2_mutants.py`)** | Formal properties hold under stated reset/clock assumptions in [`formal/README.md`](../formal/README.md); single-clock/digital CDC abstraction |
| **L4 — Lean 4 + SV→Lean Bridge** | `formal/lean/verify.sh` (`Lean 4.28`, `bv_decide` LRAT, `yosys`+`slang`, `bitwuzla`+`boolector`) | All 9 `v0.4` RTL modules extracted via Yosys+Slang, proven bit-exact to Yosys `write_smt2` (`32/32` UNSAT across dual solvers with adversarial `X`), `13/13` Yosys-vs-Slang frontend equiv (`26/26` UNSAT), **`288` audited declarations (`194` std + `94` LRAT, `0 sorry`)**, lifting `wlcc`, UART TX, Pulse-Teach, reset-clamp, and OD-safety proofs directly onto extracted `v0.4` RTL | `bv_decide` relies on Lean's compiled LRAT checker (`Lean.ofReduceBool`, `Lean.trustCompiler`); abstract proofs use standard Lean axioms only |
| **L5 — Physical Connectivity & LVS** | Netgen LVS + KLayout DRC (`328` rules) + drawn-GDS net/rail audit | Netgen LVS unique match (`0` diffs); KLayout `0` errors; drawn `M1–M4`/`Via1–3` geometry and label-independent point probing matched all `42,419` routed nets, `135,282` DEF pins, `132` rails, `202,852` stdcell + `312` SRAM supply labels (`9/9` SRAM swap + short/open negatives caught) | Magic DRC disabled; raw Magic extraction emits `142` overlaps matching the `50` SRAM `VPWR` macro crossings (no raw Magic-clean claim) |
| **L6 — Extracted STA & 3-PVT SDF** | OpenSTA (`50 MHz`, `600 ps` slew, `250 ps` unc, 5% derate), TT precheck, Icarus SDF | Slow setup `+861.6 ps` (`52.3 MHz`), fast hold `+243.8 ps`, SCK `+2,754 / +320 ps`, `10/10` local TT precheck; `33/33` TT Icarus 13 GL CI rehearsal, `99/99` (`33 × 3 PVT`) vector SDF + `99/99` (`33 × 3 PVT`) per-bit SRAM SDF (plus `100 MHz` overspeed negative controls), `771/771` OD reset (`0` HIGH), `1,158/1,158` host reset sessions, `66,072/66,072` digital CDC trials, `792/792` quad-SPI readback (`48/48` late-control errors caught), `25/25` flagship demo cases, `18/18` 50 MHz SWD/bridge/DSL | Extracted STA is authoritative for setup/hold; Icarus 14 vector-SDF merges multi-bit SRAM `A_DOUT` delays (independently cross-checked with per-bit SRAM SDF; treated as delayed functional exercise only) |
| **L7 — FPGA & Unfabricated Silicon** | `fpga/kv260/` 3-core profile | RTL & host scripts updated to `v0.4` (`0x50453304`); physical KV260 board rerun pending. **ASIC is unfabricated** — no physical silicon or demo-board measurement exists yet | Never conflate digital simulation, STA, or historical `v0.2`/`v0.3` FPGA tests with `v0.4` hardware |

---

## 2. Running the Full Verification Stack

```bash
# 1. Exact 32-file hardened layout manifest guard (mirrors .github/workflows/gds.yaml)
sha256sum --strict -c evidence/v04-release-layout.sha256

# 2. Fast Python model, assembler, v0.4 contract, workflow, and hygiene suites
PYTHONPATH=tools python3 -m pytest -q test/model/test_v04_contract.py test/model/test_v04_workflows.py \
  test/model/test_home_paths.py test/model/test_tt_bringup_kit.py test/model/test_eth_checked.py
PYTHONPATH=tools python3 -m pe.mpy_bundle --check

# 3. Independent OCaml/JS Studio parity, full 95-firmware check & Node test suites
python3 ocaml/test/gate0_parity.py --bundle web/studio/wirelingo_core.js
python3 ocaml/test/studio_firmware_check.py
for f in ocaml/test/studio_*.js; do case "$f" in *browser*) continue;; esac; node "$f"; done

# 4. 3-Core RTL top-level (33/33) and random lockstep suites
make -C test COCOTB_RESULTS_FILE=top.xml && python3 test/check_results.py test/top.xml 33
LOCKSTEP_SEEDS=20 LOCKSTEP_CYCLES=500 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \
  make -C test TB=chip COCOTB_RESULTS_FILE=lockstep.xml

# 5. SymbiYosys formal suite (35/35 tasks: 24 prove + 11 cover) & mutation checks (47 checks / 45 distinct edits: 20 + 27)
make -C formal
python3 formal/formal_highroi_mutants.py
python3 formal/formal_tier2_mutants.py

# 6. Lean 4 proofs, axiom audits, dual-solver SV->Lean SMT bridges, and frontend equiv
REQUIRE_RTL_BRIDGE_SMT=1 formal/lean/verify.sh
```

See [`formal/README.md`](../formal/README.md) for the exact per-property formal matrix and [`docs/physical-limits.md`](physical-limits.md) for physical signoff details.
