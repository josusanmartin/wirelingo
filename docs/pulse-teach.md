# Teach a pulse-coded sensor by example

Suppose a sensor answers a pulse train, but you have no description of its
encoding. Record one exchange on two logic-analyzer channels. Wirelingo's
host compiler turns the measured request intervals into comparisons and the
reply intervals into timed output instructions. A core then answers matching
requests with the teaching peer inactive and the SPI host idle.

[Open the offline pulse exchange inspector](pulse-teach/index.html) (or try the
[interactive offline `js_of_ocaml` browser studio](../web/pulse-teach/index.html)
to edit widths, inspect generated assembly, and run live cycle-accurate trials
directly in your browser with zero network access). Select
**Interval 2 too long** to see the replacement leave its output low when an
input misses its timing window by one tick. Select **Valid request after
rejections** to see it answer again. The file picker accepts a recording
from your own run.

## What the chip does

1. Core 0 runs the existing [logic analyzer](../firmware/la_capture.pasm)
   with `IN_BASE=16` and `MASK=3`. The test drives the request on `ui[0]`
   and the teaching peer's reply on `ui[1]`. The host reads raw FIFO words
   over the ordinary SPI port.
2. [The compiler](../tools/pe/pulse_teach.py) receives those words. Edges
   yield the high and low widths of the request, the turnaround from its
   final falling edge, and the reply widths. The generated assembly uses
   the existing WAIT, tick counter, ALU and pin instructions.
3. The host disables the sampler, assigns `uo[0]` to core 1 and loads the
   program in its 256-word bank. From then on core 1 watches `ui[0]` and
   drives the substitute reply on `uo[0]`. The test monitors both SPI
   control lines and the inactive teaching input during each trial.

The seeded fixture teaches two different sensors in succession. The second
lesson replaces the program in the same SRAM bank without resetting the
chip. The timing oracle drives the teaching wires and checks the returned pin edges. The
compiler sees the capture words and the chosen tolerance. Changing the seed
changes the training waveforms and the programs loaded into SRAM.

## Reproduce it or bring a capture

From the repository root, run the demonstration on the pinned public RTL
with Icarus, Make and cocotb as in the [replay setup](live-reload.md).
Pick any integer seed, including one chosen after the firmware was written.

```sh
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 0xb17 \
  --rtl --out pulse-results
PYTHONPATH=tools python3 -m pe.pulse_teach pulse-results/pulse-a.hex > sensor.pasm
```

The seeded lesson saves `pulse-a.hex`, `pulse-b.hex` and `pulse_exchange.json`.
A separate phase test saves `pulse_phases.json`.
Open `pulse_exchange.json` in the inspector to see your waveforms. To assemble the
[archived example capture](pulse-teach/pulse-a.hex) or your own FIFO dump,
substitute its path in the second command. The compiler writes plain
Wirelingo assembly. `--tolerance 2` permits each request interval to vary
by two core ticks in either direction. Capture and replay must use the same
tick period. At 48 MHz each tick is about 20.83 ns.

On a freshly reset three-core configuration, the ordinary host API produces
the register writes below. Send them in order over SPI before presenting the
next request. The pin-level experiment uses the same loading path.

```python
from pathlib import Path
from pe import asm, host
from pe.profile import PKG3

program = asm.assemble(Path("sensor.pasm").read_text())
writes = host.pin_owner_writes({8: 1}, profile=PKG3)  # core 1 owns uo[0]
writes.extend(host.load_program(1, program, profile=PKG3))
writes.extend(host.start_writes(1 << 1))
```

To run the packaged `ttihp27a` release netlist (`38deb232…`), fetch the pinned
IHP `89d42ee6` PDK models and supply the release archive and slow-corner SDF as
described in the [gate-level setup](live-reload.md#reproduce-the-gate-level-captures-ttihp27a-release)
(works from a full clone, a `--depth 1` shallow clone, or a GitHub ZIP via `docs/judge/source-manifest.json`).

```sh
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --corner slow --out pulse-slow
```

## What the default seed exercises

At seed `20261126` the captured intervals below are in core ticks. A list
starts with a high pulse and alternates high and low. Turnaround runs from
the last falling request edge to the rising reply edge.

| Sensor | Request | Turnaround | Reply | Bank use |
|---|---|---:|---|---:|
| A | 37, 54, 31 | 68 | 49, 39, 288 | 47/256 words |
| B | 75, 60, 39 | 63 | 33, 60, 82 | 45/256 words |

Each image gets 13 trials. The four accepted requests cover the exact
pattern, both inclusive tolerance limits and a final valid request after
rejection. The nine quiet trials cover the other sensor's request, a
truncated request, an extra pulse during turnaround and a three-tick error
in either direction in each of the three intervals.
The oracle counts all reply edges, checks every output width to within
half a clock and allows up to four clocks for the synchronized input and
digital output path in the measured turnaround.
[Pin-level experiment](pulse-teach/pulse_demo.py).

On the public three-core RTL and the functional release netlist the default
recordings matched byte for byte. With slow-corner delays the exact requests
produced first rising edges 70.85 and 65.85 ticks after the request, versus
the taught 68 and 63 ticks. The largest absolute reply width error on those
two requests was 80 ps. The fixture rejected two deliberately broken
responders, one that widened the lower acceptance boundary and one that
lengthened a reply pulse by one tick. The inspector opens with the
[recorded slow-corner run](pulse-teach/record.js) (archived 2026-11-16 netlist `453d0af7…`, `80 ps` max reply-width error on the two exact requests).

### Holdout seed `879826646236892377` (`ttihp27a-rel1`)

On 26 November 2026 (team-reported selection date, bound to the earlier 3-core release candidate), an AI reviewer agent picked holdout seed `879826646236892377` (which exceeds JavaScript's exact `2^53` integer range, testing lossless string transport in the offline Studio). Replayed on the frozen December `ttihp27a-rel1` release through `docs/judge/replay.py --demo pulse-teach --seed 879826646236892377` at `20.834 ns` (`48 MHz`):

- **Sensors generated:** A (`request [37, 64, 42]`, turnaround `83`, `reply [35, 47, 307]`, `47/256` words) and B (`request [81, 44, 47]`, turnaround `57`, `reply [43, 41, 66]`, `45/256` words).
- **Frozen 3-core RTL:** 8/8 valid replies (`0 ps` max reply-width error) and 18/18 rejected inputs strictly LOW (12 near-miss width errors ±3 ticks + 2 other-sensor + 2 truncated + 2 extra-pulse). Receipt: [evidence/8x4-release-ttihp27a/pulse-teach-holdout/rtl/](../evidence/8x4-release-ttihp27a/pulse-teach-holdout/rtl/pulse_exchange.json).
- **Authenticated `ttihp27a-rel1` slow-corner SDF (`nom_slow_1p08V_125C`, netlist `38deb232…`):** 8/8 valid replies (**`280 ps`** max reply-width error across all 8 valid trials, `< 2.7%` of the `10,416 ps` half-clock budget) and 18/18 rejected inputs strictly LOW. Receipt: [evidence/8x4-release-ttihp27a/pulse-teach-holdout/slow-sdf/](../evidence/8x4-release-ttihp27a/pulse-teach-holdout/slow-sdf/pulse_exchange.json).

### Edges between clock ticks

The second pin test uses a fixed lesson and changes the phase of each
request edge within a project clock. It uses eight staggered patterns
formed from offsets of 2,604, 7,812, 13,021 and 18,229 ps after a falling
clock edge. For each pattern it sends a valid request after a truncated
prefix and measures the low interval between them on the input pin.
The observed gap is 276 ticks. In 24 separate trials one request interval
is lengthened or shortened by five ticks. The output must stay low.
`pulse_phases.json` records the presented widths, actual edge phases,
observed output transitions and observation end for all 32 trials.
Input-pad metastability, analog slew and operation with an attached sensor
remain unmeasured.

## Capture and timing envelope

Provide one complete, externally delimited exchange, with both wires
initially and finally low and the reply starting after the request ends.
The caller identifies the two channels and the exchange boundary. A silent
trailing portion cannot establish that a disconnected recording captured
the whole reply. Pulse widths encode a fixed request and a fixed answer.
A sensor with state, variable payloads or checksums needs corresponding
firmware logic.

After each FIFO record, even an idle heartbeat, the capture program takes
seven ticks to start its next WAIT. A change present as WAIT starts may have
happened during rearm. A change recorded with the counter at zero may have
arrived on the timeout tick or on the next tick when the firmware sampled
the pins. The compiler refuses both ambiguous cases, marked FIFO gaps and
unresolved pulses. A pulse that begins and ends between samples can leave
no record. The caller must establish that both wires change slowly enough
for the capture firmware. During recognition, input transitions must also be separated by
at least 16 ticks. Short glitches can fall between instructions. Each
accepted request window must fit within 16–65,520 ticks.
Turnaround spans 16–65,535 ticks. A reply interval above 256 ticks uses a
counted loop. Images exceeding 256 words are refused.

Between requests, keep the request wire low for
`exchange.request_gap_ticks(tolerance)` ticks measured from its last
falling edge. This conservative spacing works whether the previous
request was complete, rejected, or truncated. For the two default examples
it is 528 ticks for A and 328 ticks for B. If you already observed the last
falling edge of a complete reply, `exchange.quiet_ticks(tolerance) + 12`
further idle ticks suffice.

The longer bound includes whichever takes more time, a missing request
edge timing out or a complete turnaround and reply. It also allows for
the firmware to qualify the low interval and resume waiting for a rising
edge. An overlong low interval can separate two frames. A matching pulse
train after that interval can legitimately elicit a reply. During
turnaround the firmware checks the synchronized request input through
two core ticks before its programmed reply. After that it sends the
whole reply even if the input changes.

These limits describe digital firmware behavior. Electrical pad delay and
operation with a physical sensor remain unmeasured.
