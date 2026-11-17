# The Hardcaml port through the release flow's synthesis, and its equivalence rerun (2026-11-17)

Two checks of the Hardcaml description (`ocaml/rtl/`) against the Verilog the
chip is built from (`src/`), both at the shipping commit `S` = `2c97c15`, both
run by builder BI on runner1 on 2026-11-17. The figures were reported by BI;
builder BM (who wrote this file) read the kept outputs on runner1, copied
them here and rehashed the files named below.

* **Equivalence.** The Hardcaml port's generated Verilog for the 3-core
  build, `wirelingo_hc.v`, is formally equivalent to `src/`.
* **Synthesis.** Synthesized through the release flow, the same generated
  Verilog does **not** give the release netlist. Building the chip from the
  Hardcaml Verilog would be a new chip, with its own harden, timing and
  receipts. The chip is built from `src/`.

Evidence level: formal (yosys `equiv_simple` and ABC `&cec`) for the first;
synthesis only (LibreLane's `Yosys.Synthesis` step, no placement, routing,
timing or gate-level simulation) for the second. Not FPGA or silicon.

## Equivalence rerun

`ocaml/formal/equiv_port.sh --mutants` (build `tapeout`, the 3-core
configuration, which is only a configuration name: nothing has been taped
out), after `cd ocaml && dune build`, in a clean clone of `S`. Its output is
`equiv.out` (its bracketed clock is runner1's local time, UTC+1; the run went
from 16:14:54 to 16:18:52 UTC).

| Check | Result |
|---|---|
| generated Verilog sha256 | `4f40aacf9b50895b7e7d11088a79a9c74df9ab4fd0073fbf73b35e722d87b4c2` |
| module ports | 11 modules, all equal |
| flops matched | 2349 of 2349 |
| instances matched (latches, clock gates, SRAMs) | 1618 of 1618 |
| compared points | 10763 of 10763 proven by `equiv_simple` |
| ABC `&cec` | equivalent, `src/`'s `x` values free |
| planted bugs caught | 10 of 10 |
| verdict | `EQUIVALENT`, 238.4 s |

These are the figures of [hardcaml-equiv-20261112/](../hardcaml-equiv-20261112/README.md),
the verifier's run after the CRC retime. The sha256 `26af0b59…` in
[docs/hardcaml-port.md](../../docs/hardcaml-port.md)'s full parity run is of the
generated Verilog before that retime.

## Synthesis comparison

`syn.sh CHECKOUT` runs the release flow's preparation and then LibreLane up to
synthesis only: `flow/gen_config.py --preset submission --banks 3`,
`tt/tt_tool.py --create-user-config --ihp`, then `python -m librelane
--dockerized … --to Yosys.Synthesis src/config_merged.json`, in the release
image (`ghcr.io/librelane/librelane:3.1.0.dev3`, which resolved to
`sha256:d109140b8f17fc54f4fca998beb8124f4949404ec52e339eebd2250854a18b5a`,
first line of each `.out` file), with `PYTHONPATH`,
`LIBRELANE_IMAGE_OVERRIDE`, `STOP` and `FIFO_LOG2` unset as in the release run.
It ran on two copies of `S`:

* `src-syn`: `S` unchanged (`src-syn.out`; `git status` lists only the log);
* `hc-syn`: `S` with `src/wirelingo_hc.v` (the file above) added and
  `info.yaml`'s `source_files` changed to `wirelingo_hc.v` and `pe_cg.sv`
  (`hc-info-yaml.diff`). `pe_cg.sv` (the clock gates and latches) stays
  Verilog on both sides, as in the port.

| | `src/` | Hardcaml |
|---|---|---|
| synthesis netlist sha256 | `268dd8b4313c5bf2a1f73f43f97bf0531f10b450ac99687c4855159cc98dcf0c` | `bb1569ac95c706c7697109d5452085f501a9b446c27eb0a8d86228dd0e4bef8d` |
| cells (`src-stat.rpt`, `hc-stat.rpt`) | 30948 | 31343 (+395, +1.3 %) |
| flops `dfrbpq_1` | 2346 | 2346 |
| latches `dlhq_1` | 1536 | 1536 |
| clock gates `lgcp_1` | 79 | 79 |
| SRAM macros | 3 | 3 |
| standard-cell area reported by synthesis | 424015 µm² | 429897 µm² (+1.4 %) |

The `src/` netlist is byte-identical to the release run's own step-06
synthesis output: BM hashed
`06-yosys-synthesis/tt_um_josusanmartin_protoemu.nl.v` of the release run
`aqp-rel-2c97c15` on runner1 and got `268dd8b4…` too. So the synthesis step
here reproduces the release build's, and the Hardcaml netlist differs from it.

What differs, as BI reported it:

* **Structure.** The sequential cells and macros are the same in number; the
  combinational logic is not (the per-type counts in the two `.rpt` files).
  BI's reading is that Hardcaml writes fixed Verilog forms (mux chains,
  explicit barrel shifts) that ABC maps differently. A diagnostic run of BI's
  (generic gates with yosys, hierarchy kept; not the release flow) shows the
  difference spread across modules rather than in one: each core 112 to 545
  cells more, `pe_line` 3523 against 3711, `pe_chip` 1856 against 2176,
  `pe_fifo` 1047 against 1114, `pe_hostport` 730 against 713.
* **Names.** Instance and net names differ (Hardcaml flattens generate blocks
  into names such as `u_core_0`). The release flow's late-clock step picks
  flops by the names of their output nets, and those names are absent from
  the Hardcaml netlist, so the flow as configured would not select the same
  flops for it.

BI found no small change to the generator that would make the two netlists
equal. Since the chip's timing margin belongs to its placement (a moved
placement misses 48 MHz at the slow corner; docs/physical.md), a different
netlist could not reuse the release's receipts.

## Files

| File | What |
|---|---|
| `equiv.out` | `equiv_port.sh`'s output: per-step log, mutants, the summary block and the verdict |
| `syn.sh` | the synthesis-only script, as run |
| `src-syn.out`, `hc-syn.out` | `syn.sh`'s console output for each copy: image digest, config generation, `git status`, start, end, exit status |
| `hc-info-yaml.diff` | the only tracked change in the Hardcaml copy |
| `src-stat.rpt`, `hc-stat.rpt` | LibreLane's synthesis statistics (`reports/stat.rpt`) for each |

Not copied: the two netlists (about 10 MB each; their sha256 are above) and
the synthesis logs. They stay in BI's work directory on runner1.

Redactions: runner1's home directory in the two `.out` files is written `~`.
No host name other than runner1, address or email appears.
