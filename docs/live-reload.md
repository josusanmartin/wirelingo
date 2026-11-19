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
python3 docs/figures/live_reload.py --check
python3 docs/sent-fast/live-reload/build_trace.py --check
```

Both captures come from gate-level simulation of the packaged netlist of the
public 48 MHz build, with SHA-256
`453d0af7bea77dd59421b9391c737312aee8c10b9eb024d213f65e1e8e468b08`.
The slow-corner run used the delay file from the same build, with SHA-256
`aa6e788e5a1e393bda772e79fe7dd35e4f01197222dd75a6eb694f814f8ba33e`
after clearing its DATE field. [Public build and precheck](https://github.com/josusanmartin/wirelingo/actions/runs/44134755593).

## Reproduce the RTL run

Use Icarus Verilog, GNU Make and cocotb on PATH. The run uses a clean
checkout of the public revision `90bdb46` for the RTL, host tools and
top-level testbench. Run these commands from the root of the checkout
containing this page.

```sh
(
  set -e
  fixtures="$PWD/docs/sent-fast"
  git clone --no-checkout https://github.com/josusanmartin/wirelingo.git ../wirelingo-48mhz
  git -C ../wirelingo-48mhz switch --detach 90bdb465f4070cb053211245b1f5cebdd4667d8b
  cd ../wirelingo-48mhz/test
  PYTHONPATH="$fixtures" WIRELINGO_DEMO_DELAYED=0 make \
    TB=top SIM=icarus GATES=no FST=-none IMEM=sram \
    PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 PE_CLK_NS=20.834 \
    COCOTB_TEST_MODULES=live_reload_demo \
    COCOTB_TEST_FILTER='\.test_live_reload_with_protocol_traffic$' \
    COCOTB_RESULTS_FILE=live-reload.xml
  python3 check_results.py live-reload.xml 1 test_live_reload_with_protocol_traffic
)
```

The run writes `reload_trace.json` beside the XML in the release checkout's
`test/` directory. The RTL run checks zero UART and SCL deviation. Its
captured pin events and write windows can be compared with the archived
functional record. The newer trace format also stores the zero-error timing
summary explicitly.

## Reproduce the gate-level captures

Use the public Git checkout from the RTL instructions and the same
Icarus, GNU Make and cocotb setup. Download the packaged release and fetch
the five pinned IHP cell and SRAM models. Then run the fixture on the
netlist, which the runner checks against the release hashes.

The downloads come from the public build's GitHub Actions artifacts,
`tt_submission` and `GDS_logs`. Both `gh run download` and
`docs/judge/fetch_sdf.py` need GitHub CLI signed in (`gh auth login`), even
for this public repository. GitHub deletes the artifacts on 2027-02-15 at
17:14 UTC, so save both ZIP files from the run's page before then
(`GDS_logs` is about 570 MB). After that date, pass the saved files:
`--release-artifact` takes the `tt_submission` ZIP or its extracted
directory, and `fetch_sdf.py --archive GDS_logs.zip` reads the delay file
from the saved logs. The PDK models come from IHP's public repository and
need no sign-in.

```sh
(
  set -e
  gh run download 44134755593 --repo josusanmartin/wirelingo \
    --name tt_submission --dir wirelingo-submission
  python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
  python3 docs/judge/replay.py --source ../wirelingo-48mhz --demo live-reload \
    --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
    --out live-reload-functional
)
```

Add the slow-corner delay file for the timing-annotated replay.

```sh
(
  set -e
  python3 docs/judge/fetch_sdf.py --out slow.sdf
  python3 docs/judge/replay.py --source ../wirelingo-48mhz --demo live-reload \
    --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
    --sdf slow.sdf --out live-reload-slow
)
```

With saved inputs, run the replay command directly from a local checkout.
The runner uses the
public revision's release manifest to check the netlist and normalized GDS.
It checks the copied PDK models and optional SDF before invoking Icarus.
The output directory holds the identity receipts, simulator log, XML test
result and fresh `reload_trace.json`. Choose a new output directory for
each run.
