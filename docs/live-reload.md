# Reload core 2 while UART and I2C run

In gate-level simulation of the released 8×4 netlist at 48 MHz, the host
loads a 77-word SENT fast-channel receiver into core 2 and later restores its
UART receiver. Both programs receive on `ui[0]`. During both instruction-bank
writes, core 0 keeps transmitting UART on `uo[0]` and core 1 completes an I2C
EEPROM read.

![UART and I2C pin activity during both writes to core 2](figures/live-reload.svg)

Open the [offline trace viewer](sent-fast/live-reload/index.html) from a
local checkout. Choose either write to zoom in, or select an edge to compare
it with its reference. The viewer holds both gate-level captures: the
functional netlist and the netlist with slow-corner SDF delays.

## What the captures show

The host disables core 2 and preserves the other two enables. It writes
core 2's instruction SRAM over SPI, configures the core, then restarts it.
The highlighted intervals mark the instruction writes. Core 0 sends eight
`0x55` bytes with 8N1 framing, which changes the pin at every bit boundary.
Core 1 has the I2C read queued before each write. The test checks each
transaction's address, bytes, ACKs and STOP, then compares its SCL edges
with an earlier control read. Core 1 runs the release's `i2c_master`
program, from `90bdb46` at CLKDIV 60. That image falls short of
Standard-mode: its START hold, and its high times after a stretched clock
([release.md](release.md#firmware-changes-after-the-release)). This page
claims only that its transactions and SCL cadence are undisturbed, not that
they meet UM10204.

| Firmware written to core 2 | Words | Write duration | UART edges inside | SCL edges inside |
|---|---:|---:|---:|---:|
| SENT receiver | 77 | 414.930 µs | 16 | 65 |
| UART receiver | 14 | 78.919 µs | 3 | 12 |

Core 2 receives `U`, SENT word `0x0B183F92`, and `R`. The two EEPROM reads
return `BE EF` and `12 34`. In the functional gate-level simulation all
80 UART edges match their schedule. With slow-corner delays the largest UART
deviation is 80 ps, within the test's 10.416 ns per-edge limit. Both 94-edge
SCL traces match the control in both simulations. The cadence comparisons
measure elapsed time from each signal's first edge. These are digital
simulations at the 48 MHz project clock, not silicon.

[Functional pin capture](sent-fast/live-reload-gates.json) ·
[Slow-corner pin capture](sent-fast/live-reload-slow.json) ·
[SENT assembly](sent-fast/sent_fast_rx.pasm) ·
[Test fixture](sent-fast/live_reload_demo.py).

## Check the stored traces

From the root of this checkout, regenerate and compare the figure and the
viewer's data with the archived pin captures.

```sh
python3 manual/gen_diagrams.py --check
python3 docs/sent-fast/live-reload/build_trace.py --check
```

Both captures come from gate-level simulation of the packaged netlist of the
> **Archived viewer provenance vs. current `ttihp27a` release:** The interactive trace embedded on this page (`docs/sent-fast/live-reload/trace.js`, `80 ps` slow UART error) was recorded on the archived Nov 2026 48 MHz build (`90bdb46`, netlist `453d0af7…`, slow SDF `aa6e788e…`). On the current 50 MHz `ttihp27a` release netlist (`38deb232…`, slow SDF `efb02abe…`), `docs/judge/replay.py` replays the exact same fixture with `280 ps` max UART error (limit `10,416 ps`) and `0 ps` SCL error.

## Reproduce the RTL run

Use Icarus Verilog, GNU Make, and cocotb on PATH. Works from a full clone, a `--depth 1` shallow clone, or a GitHub ZIP archive (via `docs/judge/source-manifest.json`):

```sh
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out live-reload-rtl
```

The RTL run checks zero UART and SCL deviation and writes `reload_trace.json`, XML results, and fixture digests into `live-reload-rtl/`.

## Reproduce the gate-level captures (`ttihp27a` release)

Fetch the five pinned IHP SG13CMOS5L (`89d42ee6`) Verilog models from IHP's public repository (no GitHub sign-in required), then pass the `ttihp27a` `tt_submission` directory/ZIP (`netlist 38deb232…`, normalized GDS `912e91f4…`) and slow-corner SDF (`efb02abe…`):

> **Hosted CI artifact status:** Public GitHub Actions `ttihp27a` run `47189724107` (`GDS_logs` artifact `15788942268`, `tt_submission` artifact `15788702750`) is recorded in `docs/judge/sdf-public.json`; judges signed in with `gh` can download the submission with `gh run download 47189724107 -R josusanmartin/wirelingo -n tt_submission -D wirelingo-submission` and fetch the slow SDF via `python3 docs/judge/fetch_sdf.py --out slow.sdf` (or pass `--archive GDS_logs.zip`).

```sh
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/replay.py --source . --demo live-reload \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --out live-reload-functional
```

Add the hash-checked slow-corner delay file for the timing-annotated replay (`--corner slow` enforces that the SDF matches the slow corner):

```sh
python3 docs/judge/replay.py --source . --demo live-reload \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --corner slow --out live-reload-slow
```

The runner snapshots `SOURCE_REVISION`, verifies every fixture against that revision, checks the netlist and normalized GDS against `evidence/8x4-release-expected.json`, checks all 5 PDK models against `docs/judge/pdk-models.json`, and checks the SDF digest and requested corner against `docs/judge/sdf-public.json` before invoking Icarus. The output directory holds the identity receipts, simulator log, XML test result, and fresh `reload_trace.json`. Choose a new output directory for each run.
