# The post-freeze and blind-test protocols on the release netlist (2026-11-26)

**What this is.** The two cocotb modules for protocols written with the RTL
frozen, run unchanged at gate level on the 3-core release netlist (sha256
`453d0af7…`, the clean harden of the shipping commit `2c97c15`), on runner1
with `flow/gl_module_test.py`. Supplementary evidence: these runs are not
part of the release check.

| Module | Delays | Result | Wall time | Receipt |
|---|---|---|---|---|
| `test_post_freeze` (16 tests: the 14 protocols of the three rounds) | none (functional) | 16 of 16 pass | 7 min 30 s | [test_post_freeze-func.receipt.json](test_post_freeze-func.receipt.json) |
| `test_blind` (17 tests: HD44780 and the ATA PIO subset) | none (functional) | 17 of 17 pass | 20 min 40 s | [test_blind-func.receipt.json](test_blind-func.receipt.json) |
| `test_post_freeze` | SDF, typical corner | 16 of 16 pass | 1 h 57 min 37 s | [test_post_freeze-typ.receipt.json](test_post_freeze-typ.receipt.json) |

**Conditions.**

* Tests and firmware from validation commit `2432c4e` (a clean clone); the
  netlist, SDF and timing reports from the release candidate's run
  directory. Each receipt binds both by sha256.
* 3 cores, 3 banks (`PE_NCORES=3`, `PE_NBANKS=3`, `PE_FIFO_LOG2=3`); five
  tests at a time; Icarus Verilog and cocotb as the receipts' `tools` say.
* **Clock: 20 ns (50 MHz)**, the runner's default, not the 48 MHz release
  clock; tests that start a slower clock keep it. Static timing closes 50 MHz
  at the typical and fast corners only, which is why the SDF run here is the
  typical corner.
* **sigrok's decoders did not run** (`sigrok_cli` is `null` in the receipts:
  runner1 has no sigrok-cli), so in these runs the tests' own pin-level
  checks decide, not the decoders. The decoder checks run in RTL simulation
  where sigrok is installed.

**Not run.** `test_blind` with SDF (started and stopped: about 4 h at this
load); either module with slow- or fast-corner SDF; anything at 48 MHz; no
FPGA and no silicon.

**Files.** One receipt and one log per run; `times.txt` has the start and end
of each. In them the build host's home directory is written as `~`; nothing
else is changed. The per-test simulator logs and result files the receipts
name by sha256 stayed on runner1 and are not kept.

**Command**, per row (`RUN` is the release run directory, `.` a clone at the
validation commit):

    flow/gl_module_test.py run RUN --validation-root . --module test_post_freeze --jobs 5 --out OUT
    flow/gl_module_test.py run RUN --validation-root . --module test_blind --jobs 5 --out OUT
    flow/gl_module_test.py run RUN --validation-root . --module test_post_freeze --sdf-corner typ --jobs 5 --out OUT
