# Evidence

Raw records the docs cite, kept in the repository so that a reader can check
them. Each folder has a README with what it holds, its evidence level, its
source and the redactions made before it was committed.

| Folder | What | Level |
|---|---|---|
| [astra-review/](astra-review/README.md) | Review fixes, before/after regressions, formal properties and mutants, assembler parity and final model/RTL runs | Cycle model, RTL simulation and formal; no physical signoff |
| [verifier/](verifier/README.md) | The independent verifier's items and reports, 000-078b, 52 PASS and 31 FAIL, verbatim apart from the listed redactions | Review records |
| [kv260-usb-20261030/](kv260-usb-20261030/README.md) | Kernel and step logs of Linux enumerating `usb_enum` (246 words, before `fault-fixes`) at low and full speed | RTL in FPGA fabric |
| [fabric-ping-20261103/](fabric-ping-20261103/README.md) | Board run of the ARP/ping/UDP stack through the KV260 build, one 64-byte frame at a time, no cable. Verified ([report 037](verifier/037-fabric-ping-fix3.report.md), after FAILs 029, 031 and 034) | RTL in FPGA fabric |
| [kv260-usbfs-zlp-20261103/](kv260-usbfs-zlp-20261103/README.md) | Logs of the full-speed data device's zero-length transfers and 200-attach runs, before and after the `usbfs-zlp` software fixes, with the `SET_CONFIGURATION` stall still open | RTL in FPGA fabric (KV260, protoemu48 `60b0692`) |
| [model-usb-fs-enum-sweep-20261104/](model-usb-fs-enum-sweep-20261104/README.md) | Output of `test/model/usb_fs_enum_sweep.py` at three commits of the device software: 40 enumerations at each of five SPI timings | Cycle model |
| [model-usb-guard-20261104/](model-usb-guard-20261104/README.md) | The `got_in` guard in `usb_fs_dev` and `usb_ls_dev` before (`c5ee980`) and after (`ac382d2`): `pe.timing` turnarounds, the RTL test module's log, the replay comparison. Verified by verifier report 046, after FAILs 044 and 045 | Cycle model and RTL simulation |
| [ocaml-parity-20261104/](ocaml-parity-20261104/README.md) | `summary.txt` and `rc.txt` of `ocaml/scripts/evidence.sh` at a167455 (base 8c9599c): the Hardcaml and OCaml port's every gate, all passed. The v0.2 port's numbers | Simulation and formal (not gate level, board or silicon) |
| [ocaml-parity-20261111/](ocaml-parity-20261111/README.md) | `summary.txt` and `rc.txt` of `ocaml/scripts/evidence.sh` at 0f98335 (base `next-8x4` 25214f2): the port at v0.3, proved equal to `src/` at 3 and 2 cores, with two steps' failures explained; and reruns at 856194f (one model test file) and 567bff6 (the whole model gate, `self_check.sh` and the two fixed ID suites), all passing. The numbers of [docs/hardcaml-port.md](../docs/hardcaml-port.md) | Simulation and formal (not gate level, board or silicon) |
| [hardcaml-equiv-20261112/](hardcaml-equiv-20261112/README.md) | The independent verifier's rerun of the Hardcaml port's equivalence with `src/` after the CRC retime, at 3 and 2 cores: figures and a summary of its report (item 088, not in this repository) | Formal (not gate level, board or silicon) |
| [hardcaml-synth-20261117/](hardcaml-synth-20261117/README.md) | The Hardcaml port at the shipping commit `2c97c15`: builder BI's equivalence rerun (EQUIVALENT, 10763 of 10763 points, 10 of 10 planted bugs caught; generated Verilog `4f40aacf…`) and its synthesis through the release flow's `Yosys.Synthesis` step against `src/`'s: a different netlist (`bb1569ac…` against the release's `268dd8b4…`, 31343 cells against 30948, the same flops, latches, clock gates and SRAMs), so the chip stays built from `src/` | Formal; synthesis only (not placement, timing, gate level, board or silicon) |
| [hardcaml-ttihp27a-20261204/](hardcaml-ttihp27a-20261204/README.md) | Fresh post-retime Hardcaml & OCaml parity refresh on the frozen `ttihp27a` tree (`f64e1f74`, `src/` tree `854166a2…`): `dune build && dune test` PASS, bit-identical `wirelingo_hc.v` (`4f40aacf…`), `asm_parity.py --fuzz 5000` (6,534 cases, 343,528 bytes, 0 disagree), `host_parity.py` (200,000 disasm words, 1,393 exports, 0 bad), `run_parity.py` (8 firmware, 3,714 lines, 0 disagree), `line_cyclesim` (2,000,000 cycles agree), and 6/6 cocotb smoke tests on Hardcaml-generated 3-core Verilog | Simulation and OCaml/Python parity (not gate level, FPGA or silicon) |
| [model-usb-ls-restage-20261104/](model-usb-ls-restage-20261104/README.md) | Per-access tables of the low-speed two-core re-stage and of a stage abandoned by a new SETUP at both speeds, before and after the `usb_ls_tx` flush and guard and `pe.usbdev`'s checks on every stage; turnaround runs; the scripts. Verified by verifier report 047 | Cycle model |
| [8x4-search-20261111/](8x4-search-20261111/README.md) | Per-run records of the 8x4 place-and-route settings searches (backlog AQ): harden summaries, STA summaries, worst endpoints at 20 ns, fresh STA at 20.832 ns, the queue and table scripts | Harden and static timing (not gate level or silicon) |
| [8x4-search-20261114/](8x4-search-20261114/README.md) | The 3-core 8x4 candidate aqp-rt10 that the submission preset reproduces (`rt10-8x4`): spec, generated config, plugin sha256, harden and STA summaries, exact setup slack per endpoint family at 20.832 and 20 ns, the STA script | Harden and static timing (not gate level or silicon) |
| [8x4-release-candidate-20261115/](8x4-release-candidate-20261115/README.md) | The 3-core candidate's clean reproductions (rt10s, rt10s4 at 4 CPUs and 16 GB, rt10s5-pre through the clean-tree path), its normalized GDS, the density-48 perturbation, and the release rehearsal's receipts summary: GL and SDF case counts, non-latch STA, equivalence, the release check | Harden, STA, gate level with and without SDF, precheck, formal equivalence (not FPGA or silicon) |
| [8x4-release-20261116/](8x4-release-20261116/README.md) | The 3-core release. `release-run/`: the release run of the shipping commit `2c97c15` (a clean harden, then `flow/release_evidence.py` and the equivalence check): `RELEASE PASSED (SDF profile v2, slow target 48 MHz)`, the identity (netlist, dates-zeroed GDS, late clock) matching the expected one, the archive's summary with each receipt and its case counts, the non-latch STA receipt, `EQUIVALENT` with 9 of 9 mutants caught, the harden's clean-tree and signoff lines. `github/`: the runs of `a84401f`, `2c97c15`, `bc8882b` and `00cd1c6` on a test branch of the public repository and on `main`, with each green GDS build's hash comparison (all match the expected identity), the two `main` attempts cancelled at GitHub's 6 h limit, the split workflow's three jobs, the precheck, gate-level, test, formal and mutation results with their times, the precheck's time against the limit, the sha256 of the `.oas`, `.lef`, netlist and GDS in six `tt_submission` artifacts, and the mutant that survived at `a84401f` and its fix | Release run (runner1): harden, STA, gate level with and without SDF, precheck, formal equivalence. GitHub's hosted runners, read from the public run logs: harden, RTL simulation, gate level, precheck, cycle model, formal (not FPGA or silicon) |
| [8x4-release-ttihp27a/](8x4-release-ttihp27a/README.md) | The 3-core 8×4 `ttihp27a` release (frozen shipping commit `158eb9d`, LibreLane 3.1.0.dev4, IHP-Open-PDK `89d42ee6`, tt-support-tools `21568ef7`, zero timing waivers): triple bit-exact reproducibility (`cand1 == rel1 == rel2`, netlist `38deb232…`, dates-zeroed GDS `912e91f4…`, `.oas` `04348d64…`, `.lef` `113ffcf8…`, `64 registers 21 branches`), 50 MHz (`+0.0687 ns`) and 48 MHz (`+0.9007 ns`) receipted non-latch STA, `0.25 ns` hold-uncertainty audit (`+0.0757 ns` fast), `10/10` official `ttihp27a` precheck, routed-netlist formal equivalence (`10,754/10,754`, `9/9` mutants caught), `83/83` extended functional GL with native `sigrok-cli`, and full `flow/release_evidence.py` verdict | Release qualification (`ttihp27a` local shuttle flow): harden, STA, hold audit, gate level with and without SDF, official precheck, formal equivalence (not FPGA or silicon) |
| [gds-split-20261116/](gds-split-20261116/README.md) | The split GDS workflow's LibreLane resume checked on copies of the release run: `prove.sh` as run, the hash comparison (netlist `453d0af7…`, dates-zeroed GDS `357ea15b…`, both matching) and the differences from the one-job run's final views (dates, one number's notation) | Harden (runner1), not GitHub |

[8x4-release-expected.json](8x4-release-expected.json) is the identity the 3-core
8x4 release build must reproduce: the final netlist's sha256, the GDS digest with
its dates zeroed, the late-clock register count, the non-latch slack floor and the
slow-corner rate, each with the record it comes from. `flow/release_expected.py`
(GitHub's gds job, after the GDS build) and `flow/release_check.py --expect`
compare a run with it ([docs/release-evidence.md](../docs/release-evidence.md#the-3-core-8x4-release-candidate)).

[history-map.txt](history-map.txt) maps each commit hash of the history before its
rewrite for publication, which the records here cite, to its hash in this repository.

Not in git: the release receipts' archives.
`wirelingo-release-evidence-2c97c15-aqp-rel-2c97c15.tar.gz` (72,314,042 bytes,
sha256 `1ff19b7d7d673aeb37c88d941d13ae01750274f2cc838fbdb9283ef2e8bedb8b`,
568 payload files) holds every hashed input and result of the 3-core 8x4
release ([8x4-release-20261116/](8x4-release-20261116/README.md)), and
`wirelingo-release-evidence-7685aba-fo6.tar.gz` (55,515,939 bytes, sha256
`868c5d3ab8010cac27040617a869377076df6067e9fa1f28203ba5cf357409bf`) those of
the earlier fo6 release gate with software `5457d8e`
([docs/release-evidence.md](../docs/release-evidence.md)). Neither is
published yet: the repository has no GitHub release yet (`gh api repos/josusanmartin/wirelingo/releases`, 2026-11-17).

Redactions, in every folder: tailnet hostnames (`*.ts.net`) and addresses
(100.64.0.0/10), private LAN addresses (192.168.x.x), email addresses, the
build machine's provider hostname, and anything that looks like a credential
or key were searched for and would be replaced by a bracketed `[... redacted]`
note. What was found and replaced is listed in each folder's README: six
replacements in the USB kernel logs, and 17 in verifier files 030-038 (none
in 039-041, 2 in 042-050, and 63 in 051-078b), which were also searched for the Kria's tailnet label, the local
user's home directory, MAC addresses and Wi-Fi network names. Apart from
these, on 2026-11-15 and 2026-11-16 the strings that identify other entries to the competition
were replaced in verifier records 024 and 026: 54 replacements on 31 lines of
4 files, listed in that folder's README, and not a privacy redaction. The READMEs of
`kv260-usbfs-zlp-20261103/` and `model-usb-fs-enum-sweep-20261104/` have no
redaction section: a search of both for all of these classes on 2026-11-04
found only `/home/ubuntu` paths on the Kria, and nothing was replaced. Runner
names such as `runner1` and paths under `~/protoemu-flow` are kept.
