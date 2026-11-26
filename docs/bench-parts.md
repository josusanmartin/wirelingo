# Real parts on the KV260: SPI flash, I2C EEPROM, DS18B20 (`bench_parts.py`)

Three datasheet parts on one breadboard on PMOD J2, each driven by the chip's
RTL in the KV260's FPGA fabric (a 3-core v0.3 app; not silicon, not the IHP
pads): a Winbond W25Q32JV / W25Q64JV SPI NOR flash, a Microchip 24LC256 I2C
EEPROM and a Maxim DS18B20 1-Wire thermometer. The script is
`fpga/kv260/host/bench_parts.py`; its runner, `fpga/kv260/host/bench_run.py`,
keeps `hw_day.py`'s rules.

**Evidence level so far: model only.** Each step has run end to end on the
cycle model of the 3-core chip, with kv260_top's PMOD routing and model far
ends written from the datasheets (`tools/pe/parts.py`), at 50 and 48 MHz
(`test/model/test_bench_parts.py`). Nothing here has run on the board or
against the real parts.

## Rules the runner keeps

* The active app is checked by `fabric_guard` before anything maps the fabric:
  `protoemu3c` or `protoemu3c48` (the 4 mA apps), with the fabric's clk_div the
  app's. The firmware dividers follow the app's clock. `protoemu3c12ma` (12 mA,
  the 10BASE-T app) is refused: a wiring slip on this breadboard costs several
  times the current at 12 mA.
* No PMOD pin is enabled before the step's phrase (`wired flash`, the EEPROM overwrite range,
  `wired onewire`): typed at the prompt, or passed with `--confirm` by the
  operator only after the author has said the bench matches `show`.
* A step enables only its own part's pins; anything else turns every pin off.
  Every exit (end, error, SIGINT, SIGTERM, SIGHUP) turns every PMOD pin off and
  stops the cores. SIGKILL can't be caught: `bench_parts.py off`.
* One process: its own lock (`/var/tmp/bench3c.lock`), and a refusal while any
  other board script runs (`hw_day.py` refuses while a bench script runs, too).
* Wire with every pin off (`pmod_state.py` shows `PMOD0 00000000 PMOD1 00000000`).

## Parts (3.3 V only)

| Part | Supply | Do not use |
|---|---|---|
| W25Q32JV / W25Q64JV (or ...FV), DIP-8 or SOIC-8 on a breakout | 2.7-3.6 V | a W25Q..FW (1.8 V); a module with a regulator or level shifter |
| 24LC256 / 24AA256, DIP-8 (or an AT24C256 module at 3.3 V) | 2.5-5.5 V | a module whose pull-ups go to an on-board 5 V |
| DS18B20, TO-92 (or the 3-pin module with its 4.7 kohm), VDD wired | 3.0-5.5 V | parasitic power |

Each part runs from J2's 3.3 V (silkscreen 11/12) with a 100 nF at the part.
Measure J2 silkscreen 9 = GND with the meter before the first wire.

## Wiring (all three at once; silkscreen numbers)

| J2 | pmod | Chip pin | Part pin | Extra |
|---|---|---|---|---|
| 1 | 0 | uio2 SCK (out) | W25Q pin 6 CLK | - |
| 3 | 1 | uio3 MOSI (out) | W25Q pin 5 DI/IO0 | - |
| 5 | 2 | uio4 MISO (in) | W25Q pin 2 DO/IO1 | - |
| 7 | 3 | uio5 /CS (out) | W25Q pin 1 /CS | 10 kohm to 3.3 V |
| 2 | 4 | uio0 SDA (open drain) | 24LC256 pin 5 SDA | 4.7 kohm to 3.3 V |
| 4 | 5 | uio1 SCL (open drain) | 24LC256 pin 6 SCL | 4.7 kohm to 3.3 V |
| 6 | 6 | uio6 DQ (open drain) | DS18B20 middle pin DQ | 4.7 kohm to 3.3 V |
| 8 | 7 | none | nothing | never enabled |
| 11/12 | - | 3.3 V | W25Q pins 8, 3 (/WP), 7 (/HOLD); 24LC256 pin 8; DS18B20 VDD (right pin, flat face toward you) | 100 nF at each part |
| 9/10 | - | GND | W25Q pin 4; 24LC256 pins 1-4 and 7 (WP: writes allowed); DS18B20 left pin | - |

The 24LC256 with A2..A0 = 000 answers 0x50. Check the pin numbers on each
part's datasheet.

## Commands

The operator, after the three-command load of `protoemu3c` (`protoemu3c48`
works too, at 48 MHz; `protoemu3c12ma` is refused), one command at a time:

```
ssh "$WL_KRIA" sudo python3 protoemu3c/fpga/kv260/host/pmod_state.py
ssh "$WL_KRIA" sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py show flash
ssh "$WL_KRIA" sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run flash --confirm 'wired flash' --save flash.json
ssh "$WL_KRIA" 'sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run eeprom --confirm "wired eeprom overwrite 0x0100-0x01bf" --save eeprom.json'
ssh "$WL_KRIA" sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run onewire --confirm 'wired onewire' --save onewire.json
ssh "$WL_KRIA" sudo python3 protoemu3c/fpga/kv260/host/pmod_state.py
```

Options: `--spi-div N` (flash: protoemu clocks per SPI tick, at least 3; the
default f_clk / 4 MHz gives SCK about 1 MHz), `--sectors`, `--rate` (the EEPROM
step's `i2c_master` preset: 100, Standard-mode, the default, or 400, Fast-mode;
the name of the mode, not the SCL rate), `--pages` (1-508), `--conversions`, `--interval` (seconds between
conversions, default 1, time to hold the sensor). `bench_parts.py off` turns
every PMOD pin off. On any machine, no board: `python3
fpga/kv260/host/bench_parts.py run flash --model [--mhz 48] --sectors 1`.

## What each step does, and its pass

**flash** (`firmware/spi_master_modes.pasm`, mode 0, /CS held by the host through
PIN_OUT): JEDEC ID (0x9F) must be `EF 40 16`, `EF 40 17` or `EF 40 18`; SFDP (0x5A
at 0) must start `53 46 44 50`; then for each of three 4 kB test sectors at
0x100000, 0x101000, 0x102000: write enable (WEL checked), sector erase (0x20),
status polling until WIP clears, 512 of 512 bytes read 0xFF, write enable, page
program (0x02) of 256 seeded bytes, polling, read (0x03): 256 of 256 equal and
the next page still 0xFF. The test sectors keep the pattern afterwards.

**eeprom** (`firmware/i2c_master.pasm`, the preset `pe.i2c_controller` assembles;
SCL in the table below): ACK at 0x50, NACK at 0x51; for three
64-byte pages from word address 0x0100: a page write (two address bytes, 67 of
67 bytes ACKed), ACK polling until the write cycle ends (at most 50 ms; 5 ms is
the datasheet's), a sequential read of the page from a random address (64 of
64 equal) and three single-byte random reads (3 of 3). Any reply with bit 8
(clock-stretch timeout) or bit 9 (bus fault) fails the step.

Use a scratch EEPROM. The default run overwrites `0x0100-0x01bf` and leaves
the test data in place. If you change `--pages`, the runner asks for a phrase
that names the new inclusive range. A page count that would pass the part's
last byte (`0x7fff`), or a `--rate` that is not a preset, is refused before
the rig is opened.

The step takes its SCL rate from the firmware's own ticks per bit (9 in both
presets: 4 + 5 and 5 + 4) and loads the smallest whole divider that keeps
[guide.md's rule](guide.md#i2c-controller-presets-at-48-mhz) at the app's clock:
after a stretched clock, tHIGH, tSU;STA and tSU;STO beat their UM10204 minimum
plus the mode's largest rise time by at least 50 ns. A whole divider makes every
SCL period a fixed number of clocks, so the rate the step prints and saves is
exact for the nominal clock.

| App clock | `--rate 100`: CLKDIV, SCL, closest margin | `--rate 400`: CLKDIV, SCL, closest margin |
|---|---|---|
| 48 MHz (`protoemu3c48`) | 61, 87.43 kHz, 125 ns | 15, 355.56 kHz, 79 ns |
| 50 MHz (`protoemu3c`) | 63, 88.18 kHz, 80 ns | 16, 347.22 kHz, 100 ns |

At 48 MHz these are the release's presets. At 50 MHz the presets' dividers
loaded unchanged (61, 15) would miss the rule (tHIGH after a stretch: 80 ns
short of minimum plus rise at Standard-mode, 40 ns over at Fast-mode), so the
step does not use them. Evidence: cycle model
(`test/model/test_bench_parts.py` measures the rate on the pads and the
stretched intervals at 50 MHz); digital only, so rise and fall times on the
breadboard are not in it.

**onewire** (`firmware/onewire.pasm`, 1 us ticks): presence; READ ROM (0x33):
family 0x28, CRC-8 good; ten times: SKIP ROM + CONVERT T (0xCC 0x44), read slots
until the sensor returns 1 (externally powered: 0 while converting; 1 s limit),
SKIP ROM + READ SCRATCHPAD (0xCC 0xBE): 9 bytes, CRC-8 good, temperature =
int16 / 16 C, not 85.0 C (the power-on value) and between -20 and 70 C. The
author holds the sensor during a run: the temperature should rise.

Each run prints its lines, PASS or FAIL, and with `--save` writes the result as
JSON (IDs, the bytes read back, timings, CRCs, temperatures with their times,
the build identity and the clock; the flash and EEPROM records also carry the
seed of the bytes they wrote, so a reader can regenerate them and compare).
Evidence for a board run: one folder per part,
`evidence/kv260-3core-{flash,eeprom,onewire}-<date>/`, written by
`fpga/kv260/host/bench_collect.py` from the step's log, its `--save` record,
`pmod_state.py` before and after and the part's marking, with a README giving
the app, the RTL revision, the bitstream's build and sha256, and each file's
sha256. [The checklist](hardware-day.md#the-3-core-bench-session-a-checklist)
has each command with the file it writes.
