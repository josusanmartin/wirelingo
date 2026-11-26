# Trial hardens of the release source on the shuttle's flow versions (2026-11-26)

**What this is.** Two hardens of the shipping commit `2c97c15`, on runner1,
with the versions Tiny Tapeout's flow for this shuttle uses today instead of
the versions the release was signed off with. They answer one question: what
would a re-harden on the newer flow take? **Neither is the release.** The
release is the build recorded in [../README.md](../README.md); nothing here
changes it, and these layouts are scratch, not kept.

| | Release build | Trials |
|---|---|---|
| LibreLane | 3.1.0.dev3 | 3.1.0.dev4 (docker image `sha256:af2405f5…`) |
| tt-support-tools | `d66cf179` (branch `ihp-sg13cmos5l`) | `21568ef7` (`main`, 2026-11-25), `--pdk ihp-sg13cmos5l` |
| PDK | IHP-Open-PDK `2bbec755` | `89d42ee6`, through ciel |
| Source | `2c97c15` | `2c97c15`; trial B adds four keys to `src/config.json` |

## Trial A: the configuration unchanged. Fails.

Stopped after 7 min 30 s at step 36, clock tree synthesis:
`[DPL-0036] Detailed placement failed` on 14 instances
([trialA-error.txt](trialA-error.txt)). The newer flow resolves four settings
differently from the release build: synthesis strategy `DELAY 4` where the
release had `AREA 0`, a `buf_16` clock-tree root where the release had
`buf_8`, a shorter list of clock buffers, and timing violations checked at
every corner. Synthesis came out at 560,926 µm² of cells against the
release's 424,015 µm², and the placement had no room left.

## Trial B: the release's four values written into the configuration. Passes.

[trialB-config.diff](trialB-config.diff) is the whole change: the four values
the release build resolved, stated explicitly. Run time 2 h 49 min (00:41:14
to 03:30:20 UTC), harden exit status 0.

| | Release build | Trial B | Record |
|---|---|---|---|
| Cells after synthesis | 424,015 µm² | 421,341 µm² | |
| Standard cells in the layout | 44,659 | 43,427 | [trialB-metrics.json](trialB-metrics.json) |
| Utilization | 62.3 % | 60.7 % | the same |
| Routed wirelength | 2,823,046 µm | 2,668,937 µm | the same |
| KLayout DRC, LVS, antenna | clean | 0 errors, 0 errors, 0 violating nets | the same |
| Worst hold slack, any corner | +0.105 ns | +0.226 ns | the same |
| Slow corner, worst setup slack without the latches, at 20 ns (50 MHz) | −0.40 ns (13 endpoints fail) | **+0.0687 ns**, none fail | [receipt](trialB-nonlatch-20ns.receipt.json), [report](trialB-nonlatch-20ns.slow.rpt) |
| The same at 20.832 ns (48 MHz) | +0.4304 ns | **+0.9007 ns** | [receipt](trialB-nonlatch-20.832ns.receipt.json), [report](trialB-nonlatch-20.832ns.slow.rpt) |
| Tiny Tapeout precheck (tools `21568ef7`) | 10 of 10 ([records](../official-precheck-20261126/README.md)) | 10 of 10 | [results](trialB-precheck-results.md), [log](trialB-precheck.log) |
| Gate level, functional: `test` (33), `test_pio` (2), `test_eth_service` (2) | pass | 33 of 33, 2 of 2, 2 of 2 | the three `trialB-*-func` receipts and logs |

Both layouts carry the same 142 Magic "illegal overlap" warnings; Magic DRC is
not part of this PDK's signoff in either flow.

The slack figures are `flow/sta_nonlatch.py`'s, the tool the release's own
figure comes from: the run's final STA inputs re-timed in the image the run
used, with the FIFO latches (which borrow time and always report 0) left out.
The gate-level tests are today's `test/` at commit `71b7e26` run with
`flow/gl_module_test.py`, at the runner's 20 ns clock.

## What this shows, and what it does not

* A re-harden on the shuttle's flow versions closes, with four settings
  pinned and no change to the RTL, the SDC or the flow plugin.
* In this one run the timing is better than the release's, and 50 MHz is met
  at the slow corner by 0.07 ns. That margin is one placement's: the
  release's own records show placement-to-placement swings larger than that
  ([docs/physical.md](../../../docs/physical.md)). One run is not a result
  to plan on.
* It is not a release candidate. Not done on trial B: gate level with SDF
  delays at any corner, the netlist-to-RTL equivalence proof, the clock and
  reset checks, a second harden to see whether the build reproduces, a
  build on GitHub. The release check has all of these and trial B has run
  none of them.
* The trial layout's netlist is a different netlist (sha256 `38deb232…`), so
  adopting such a build would be a new release with its own evidence.

In every file here the build host's home directory is written as `~`.
