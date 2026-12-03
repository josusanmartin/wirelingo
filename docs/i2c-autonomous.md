# Replay captured I2C registers with SPI idle

One core records an I2C controller reading a modeled EEPROM. The host
decodes its address and observed register bytes. It then removes the
model and loads a second core with the captured values as a read-only
snapshot. An independently timed controller addresses the replacement
at 400 kHz while the SPI host stays idle.

![Core 0 captures FIFO records, the loader builds a read-only image, and core 1 replays the bytes at 400 kHz](figures/i2c-snapshot.svg)

Open the [snapshot inspector](i2c-autonomous/index.html) from a local
checkout. Select a recorded transfer and follow its register addresses
into core 1's packed SRAM table. The wraparound read highlights
`FC` through `FF`, then `00` and `01`. The inspector runs offline
and holds both gate-level records, functional and with slow-corner delays.

## From capture to replacement

1. Core 0 runs [`la_capture`](../firmware/la_capture.pasm) and timestamps
   changes on SDA and SCL. The loader drains its FIFO during capture.
2. [The image generator](i2c-autonomous/image.py) decodes complete
   transactions from the FIFO words. It learns bytes observed at a known
   register pointer. Acknowledged pointer writes establish the pointer.
   Other writes can invalidate it. A capture gap or an unresolved pulse
   prevents image generation. So does a capture that does not end with a
   STOP, and a read at a known pointer that does not end with the
   controller's NACK on its last byte. An acknowledged data write can
   change registers or select another bank. The generator discards the earlier
   observations for that target and learns its state from subsequent reads at
   known pointers. If a register changes between reads without an acknowledged
   data write, the generator reports its address. A changing register
   needs a device model to reproduce its behavior.
3. The loader assembles and writes [the target](i2c-autonomous/target.pasm)
   and a 64-word table into core 1's instruction bank. The program uses
   67 instructions, for 131 words total. Each table word
   holds four register values. Firmware uses `MOV OSR, [src]` to fetch
   the appropriate word and shift out the requested byte.
4. The replacement drives open-drain SDA. The controller drives SCL.
   The replacement acknowledges its learned address and an eight-bit
   pointer, and auto-increments that pointer across successive reads.

The snapshot returns `FF` at unseen addresses in the register map,
rejects attempts to write data, and ignores other I2C target addresses.
The image accepts ordinary seven-bit target addresses (`0x08` through
`0x77`). An acknowledged reserved address, including a ten-bit address
header or a general call, stops learning. Otherwise a ten-bit address byte
could be mistaken for a register pointer. [NXP UM10204, §§3.1.11–12](https://www.nxp.com/docs/en/user-guide/UM10204.pdf).

When both lines change in one FIFO record, the decoder assumes normal I²C
ordering, with data established during SCL low. A pulse that starts and ends
between samples can leave no record. The wire timing and capture bandwidth
must support that assumption for a new device.

The [host-serviced replay](reverse-engineering.md) supports mutable state and
serves each byte over SPI under clock stretching.

## What the replay checked

The RTL simulation and both gate-level simulations of the packaged netlist,
functional and with the hash-checked slow-corner SDF, learned the same
12 register values at address `0x52` from 387 capture records each. The replay covered nine controller operations
and 13 transfers. It checked ordinary and wraparound reads, `FF` at
unseen registers, NACK on data writes and on a different target address,
and successful reads afterward. The fixture monitored SPI idle and
checked that the replacement never drove SCL.

The replay's controller is the testbench's, not Wirelingo's. At 400 kHz the
functional gate-level capture measured 1.400 µs SCL low, 1.100 µs SCL high,
and a minimum SDA setup of 800 ns. The greatest observed time
from SCL falling to an SDA change during the low phase was 700 ns.
The slow-corner run matched these numbers. The fixture checks the digital
Fast-mode limits for these measurements along with START, STOP and
bus-free intervals. In RTL controls, changing one table byte corrupted
replay data, and forcing the target to drive SCL tripped the monitor.
[NXP I2C specification, Table 11](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=44).

[Functional record](i2c-autonomous/functional.json) ·
[Slow-corner record](i2c-autonomous/slow.json) ·
[FIFO words used to learn the image](i2c-autonomous/capture.hex).

## Recover an interrupted read

If a controller abandons an address or pointer byte, the target watches SDA
while SCL is high and discards the partial byte at the bus boundary. The previous
pointer stays active until all eight bits of a new pointer are received.

The [recovery fixture](i2c-autonomous/replay_demo.py) loads the archived
snapshot, sets its pointer to `0x12`, and interrupts each possible prefix
of one through seven bits of an address or a new pointer. It terminates
each prefix with either a repeated START or a STOP followed by a fresh
START. The next read must return `0x71` from the saved pointer, without
another pointer write or a retry.

The fixture decodes the resolved pins to count the clocks before the
boundary, check the read-address ACK and distinguish the returned byte
from the controller's final NACK. It monitors SPI idle and checks that
the target releases SCL. Select a field, prefix length and boundary in the
[offline inspector](i2c-autonomous/index.html) to see one of the 28 cases.
The [digital recovery record](i2c-autonomous/recovery.json) covers the
received address and pointer. Interruptions during target-driven read data
or ACK and operation on a physical bus were outside this experiment.

## Reproduce

Works from a full clone, a `--depth 1` shallow clone, or a GitHub ZIP archive
(via `docs/judge/source-manifest.json`), with Icarus Verilog, GNU Make, and cocotb on PATH:

```sh
python3 docs/judge/replay.py --source . --demo i2c-autonomous \
  --rtl --out i2c-autonomous-results
PYTHONPATH=tools python3 docs/i2c-autonomous/image.py \
  i2c-autonomous-results/i2c_snapshot_capture.hex --out captured-target.pasm
```

For gate-level simulation on the current `ttihp27a` release netlist (`38deb232…`),
use the hash-checked
[release artifact and PDK models](live-reload.md#reproduce-the-gate-level-captures-ttihp27a-release)
(hosted GitHub Actions `ttihp27a` artifact IDs are pending first public CI run;
supply local verified shuttle artifacts until published). Omit `--sdf slow.sdf`
for a functional run.

```sh
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/replay.py --source . --demo i2c-autonomous \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --corner slow --out i2c-autonomous-slow
```

*(Note: the static archived inspector trace in `docs/i2c-autonomous/trace.js` and
`recovery.json` preserves the earlier Nov 2026 `90bdb46` / `453d0af7…` capture;
the current `ttihp27a` `38deb232…` slow-SDF replay reproduces all 12 captured
registers, 13 fast-mode transfers, and 28/28 interrupted-read recoveries.)*

The runner retains the raw FIFO words, decoded replay transfers and
digital timing measurements. [Pin-level test](i2c-autonomous/replay_demo.py).

The functional and slow-corner FIFO captures match the archived words
byte for byte. The RTL run measured one project tick less between its
initial idle sample and the first change. The subsequent edge spacing,
decoded registers, and generated loader bytes match.

Regenerate the figure with `python3 docs/figures/i2c_snapshot.py`.
Check or regenerate the inspector data from the raw capture, assembled
program and replay records.

```sh
PYTHONPATH=tools python3 docs/i2c-autonomous/build_trace.py --check
```

Omit `--check` to write the generated data.

## Prepare a demo-board image

Supply capture FIFO words for SDA on `uio[0]` and SCL on `uio[1]`.
This command assembles the snapshot and generates a MicroPython module
with the SRAM and register writes checked for core 1's fixed bank.

```sh
PYTHONPATH=tools python3 docs/i2c-autonomous/image.py \
  docs/i2c-autonomous/capture.hex --format micropython --out snapshot_fw.py
```

Copy `snapshot_fw.py` and the bring-up files from `tools/micropython/`
in the public `90bdb46` checkout to the demo board. Use a dedicated,
freshly reset release chip with pull-ups on SDA and SCL. Keep the I2C controller idle while
loading. The module checks the chip ID and bank geometry before it stops
all cores, configures the pads for open drain, and starts core 1.

```python
import bringup
from snapshot_fw import load_snapshot

pe = bringup.setup(clock_hz=48_000_000)
load_snapshot(pe)
```

The pin-level fixture sends this module's writes through the existing
MicroPython driver's SPI serialization and verifies the replacement's
replies. It reloads the target with register bytes `00 00 03 FF` packed
into one table word and reads those bytes back over I2C. The fixture uses the board driver pinned to `90bdb46`, which interprets that word as an out-of-bank jump in its general loader. The current general exporter and board driver pass the table offsets explicitly. [Loader regressions](../test/model/test_board_load_tables.py).
The fixture models digital pull-ups. Board electrical timing and
interoperability remain open.
