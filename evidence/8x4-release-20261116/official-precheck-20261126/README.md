# The shuttle's own precheck on the release layout (2026-11-26)

**What this is.** Tiny Tapeout's precheck, at the versions its flow for this
shuttle uses today, run by hand on runner1 on the release's `tt_submission`
artifact. It is a local run, not a GitHub job: no GitHub run of this
precheck on this layout exists yet.

**Result.** All ten checks pass, on the `.gds` and on the `.oas`
([gds/results.md](gds/results.md), [oas/results.md](oas/results.md)): KLayout
pin label overlapping drawing, KLayout SG13CMOS5L DRC, KLayout zero area,
KLayout Checks, Pin check, Boundary check, Layer check, Cell name check,
Analog pin check and Verilog syntax check. Each log ends
`Precheck passed for …`.

**Time.** 897 s for the `.gds` and 837 s for the `.oas`, wall clock, on
runner1 while other jobs ran ([times.txt](times.txt)); the DRC run is 870 s of
the first ([gds/results.xml](gds/results.xml)). The precheck of the pinned
tools took 251 to 330 min on GitHub for the same layout
([../README.md](../README.md)). The two are not the same machine, and this
run's KLayout is not the one the action installs (below), so this is not a
measurement of what the new job will take on GitHub.

**Input.** The `tt_submission` artifact of GitHub's GDS run 44134755593
(`main`), downloaded read-only. Its `.oas` is sha256 `b990a29e…`, its `.lef`
`498cd3ef…`, the files [../github/tt-submission.sha256](../github/tt-submission.sha256)
names; its netlist and dates-zeroed GDS are the release identity.

**Versions.**

| Part | This run | The `precheck` job of `gds.yaml` |
|---|---|---|
| tt-support-tools (`precheck/precheck.py`, `tech/`) | `21568ef7dc774bfadfd3ff6793f36f8437d088b2` (`main`, 2026-11-25) | the same, by `tools-ref` |
| PDK | ciel `ihp-sg13`, IHP-Open-PDK `89d42ee6d2fd9b50b86a1aada6fee6673c3e6008` | the same: the version `tt-gds-action/precheck` at `df73a1e` sets for `ihp-sg13cmos5l` |
| KLayout | 0.30.12, from the LibreLane 3.1.0.dev4 docker image | the one `precheck/default.nix` builds (nixpkgs `ffa10e2`); read as 0.30.8 from that nixpkgs commit, not run here |
| Magic | 8.3.677, same image | from the same nix file; this PDK's precheck runs no Magic check |
| Python packages | `precheck/requirements.txt` in a venv | the same file |

runner1 has no nix, so KLayout and Magic came from the docker image through
two wrapper scripts. That is the one known difference from the action.

**Command**, once per file, from a copy of the tools' `precheck/` with the
tools' `tech/` beside it (the pin and boundary checks read
`../tech/ihp-sg13cmos5l/def/tt_block_8x4_pgvdd.def`):

    python precheck.py --gds <dir>/tt_submission/tt_um_josusanmartin_protoemu.gds --tech ihp-sg13cmos5l
    python precheck.py --gds <dir>/tt_submission/tt_um_josusanmartin_protoemu.oas --tech ihp-sg13cmos5l

The second form is what Tiny Tapeout's shuttle repository runs on a
submitted project (read from its public workflow on 2026-11-25); the action
on GitHub runs the first.

**Files.** `gds/` and `oas/`: `precheck.log` (the whole output),
`results.md` and `results.xml` (the precheck's own reports). In the logs and
`results.xml` the build host's home directory is written as `~`; nothing else
is changed. `times.txt`: start and end of each run.

**A first attempt is not recorded here.** It lacked the `tech/` directory, so
the pin and boundary checks could not open the template DEF and reported
failure; the other eight checks passed. The runs above are the repeat with
`tech/` in place.
