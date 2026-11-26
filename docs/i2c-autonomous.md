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
   controller's NACK on its last byte. If a register returns two different
   values with no accepted write to that target in between, the generator
   stops and names the register: a register that changes by itself needs a
   device model, not a snapshot. After an accepted write the later value is
   kept. (`test/model/test_i2c_snapshot_image.py`)
3. The loader assembles and writes [the target](i2c-autonomous/target.pasm)
   and a 64-word table into core 1's instruction bank. The program uses
   76 instructions, for 140 words total. Each table word
   holds four register values. Firmware uses `MOV OSR, [src]` to fetch
   the appropriate word and shift out the requested byte.
4. The replacement drives open-drain SDA. The controller drives SCL.
   The replacement acknowledges its learned address and an eight-bit
   pointer, and auto-increments that pointer across successive reads.

The snapshot returns `FF` at unseen addresses in the register map,
rejects attempts to write data, and ignores other I2C target addresses.
The [host-serviced replay](reverse-engineering.md) supports mutable state and
serves each byte over SPI under clock stretching.

**Known limit: a transfer abandoned inside a byte.** The target looks for
START and STOP only on the first bit after a byte it acknowledged, which is
where a repeated START or a STOP belongs in a well-formed transfer. While it
receives the address byte, and the rest of the pointer byte, it only counts
clock pulses. If a controller gives up there, with a STOP or with a repeated
START, the target takes the first bits of the next transfer as the rest of
the old byte. On the cycle model (three cores, the target at `0x52`, every
prefix of 1 to 7 address bits): the next transfer to the right address was not
acknowledged, after some STOP-ended prefixes the one after it was not either,
and the third was always served correctly. One case is worse than a NACK:
seven address bits and the restarted address's first bit can spell the
target's read address, which it then acknowledges on the wrong clock, and
that transfer returns no data. A controller that
restarts interrupted transfers must therefore retry twice, and the I2C
specification asks more of a target: bus logic resets on every START
([UM10204](https://www.nxp.com/docs/en/user-guide/UM10204.pdf), section
3.1.10). The cure is to watch SDA during every high phase; it is not in
this program, whose gate-level records are of the image as it is.
Evidence: cycle model only,
the `test_known_limit_*` cases of `test/model/test_i2c_snapshot_image.py`;
the replay below never abandons a transfer.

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

## Reproduce

Use the public checkout at `90bdb46` from the
[live-reload RTL instructions](live-reload.md#reproduce-the-rtl-run).
The RTL replay runs with Icarus, GNU Make and cocotb on PATH.

```sh
python3 docs/judge/replay.py --source ../wirelingo-48mhz --demo i2c-autonomous \
  --rtl --out i2c-autonomous-results
PYTHONPATH=tools python3 docs/i2c-autonomous/image.py \
  i2c-autonomous-results/i2c_snapshot_capture.hex --out captured-target.pasm
```

For gate-level simulation, use the hash-checked
[release artifact and PDK models](live-reload.md#reproduce-the-gate-level-captures),
which need GitHub CLI signed in until 2027-02-15 and saved files after it.
Omit `--sdf slow.sdf` and choose a new output directory for a functional run.

```sh
python3 docs/judge/replay.py --source ../wirelingo-48mhz --demo i2c-autonomous \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf slow.sdf --out i2c-autonomous-slow
```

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
into one table word and reads those bytes back over I2C. The generic
MicroPython loader interprets that word as a jump outside the bank.
The fixture models digital pull-ups. Board electrical timing and
interoperability remain open.
