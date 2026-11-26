# The 3-core chip on the KV260 against real far ends

How to run the v0.3 3-core RTL (`src/`, `PE_NCORES` 3) in the Kria KV260's fabric
against far ends that are not the Kria itself: a separate Linux PC as the USB host,
a Linux laptop's Ethernet port, and real parts on a breadboard. This page covers the
FPGA apps, the scripts on both sides and the commands in order. Every result these
demos give is evidence of the RTL in FPGA fabric (3.3 V LVCMOS33 pads), not of
silicon and not of the IHP pads or the Tiny Tapeout mux. On the board so far: the
three apps' smoke tests (2026-11-17, results below), against the chip's own fabric
only. The demos on this page, against real far ends, have not run on the board yet;
their tests are model and RTL-simulation tests.

The general KV260 rules hold throughout ([fpga/kv260/README.md](../fpga/kv260/README.md)):
one process on the board at a time; the load is `sudo xmutil unloadapp`, then
`sudo xmutil loadapp X`, then `sudo xmutil listapps`, each read before the next, and
nothing runs unless the table shows X as its one active row; after a failed load, run
nothing ([hardware-day.md](hardware-day.md), step 0). Every PMOD pin is disabled after
a load, and a pin is enabled only by a script that names it.

## The apps

| App | Cores | clk_div | protoemu clock | PMOD drive | For |
|---|---|---|---|---|---|
| `protoemu3c` | 3 | 24 | 50 MHz | 4 mA (kv260.xdc) | board smoke, the parts |
| `protoemu3c48` | 3 | 25 | 48 MHz | 4 mA | USB (the release clock) |
| `protoemu3c12ma` | 3 | 24 | 50 MHz | 12 mA | 10BASE-T TX and RX |

`host/fabric_guard.py` knows the three names (`APP_BUILD`: cores and clk_div;
`APP_DRIVE`: the drive), `build_id.py` records the drive in `build_info.json` as
`pmod_drive` (read back from the staged `kv260.xdc`, where `PMOD_DRIVE` puts it), and
`install.sh` (through `host/app_build.py`) refuses a bitstream whose core count,
clk_div or drive is not its app's. The bitstream itself can't report its drive, so
the app's name is what the board knows of it.

Build (runner1, Vivado) and install, from a clean checkout; each build took 15 to 27
min on 2026-11-17, depending on runner1's load:

    VIVADO_NICE=19 OUT_DIR=out3c48 fpga/kv260/build.sh --cores 3 25
    VIVADO_NICE=19 OUT_DIR=out3c fpga/kv260/build.sh --cores 3 24
    PMOD_DRIVE=12 VIVADO_NICE=19 OUT_DIR=out3c12 fpga/kv260/build.sh --cores 3 24
    export WL_KRIA=ubuntu@<kria-host>
    python3 fpga/kv260/board_smoke.py --app protoemu3c --out-dir out3c          # install, load, smoke
    python3 fpga/kv260/board_smoke.py --app protoemu3c48 --out-dir out3c48
    python3 fpga/kv260/board_smoke.py --app protoemu3c12ma --out-dir out3c12

`board_smoke.py` passes each app's clock to `bringup_kria.py` (its `--mhz` now
defaults to the active app's), and on the 48 MHz app leaves out `v2_demo.py`'s spi
window table: it needs pe_lab's SPI device clock at exactly 8x protoemu's, which only
clk_div 24 gives.

## USB with a separate Linux PC as the host

The same breadboard as the Kria's own USB port
([fpga/kv260/README.md](../fpga/kv260/README.md#usb-device-on-the-krias-own-usb-port-hostusb_demopy)):
D+ to J2 silkscreen 1 and D- to silkscreen 3, each through 30-33 ohm (full speed's
driver window is 28-44 ohm; 27 ohm alone is below it), the 1.5 kohm from the cable
side of D- (low speed) or D+ (full speed) to silkscreen 11, the cable now to the PC.
Two differences from the Kria's own port:

* **A GND wire.** The PC and the Kria no longer share a board. Measure which J2 pin is
  GND first (silkscreen 9 or 10 by the Pmod convention, not verified on this board);
  that wire goes in first and comes out last. A wrong pin would tie the PC's ground to
  a supply rail.
* **VBUS stays taped**, as before: the PC's 5 V must never reach a 3.3 V pin.

App: `protoemu3c48`. On the Kria (the operator, over ssh), after the load:

    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/bringup_kria.py
    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/usb_demo.py --dry-run --speed low
    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/usb_demo.py --speed low --external-host --timeout 30
    #   ... the PC's checks ...
    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/usb_demo.py --detach

`--external-host` runs the usual wiring check, soft detach, load, attach and start,
then does not watch the Kria's kernel (which never sees a device on another
computer): the host port stays idle for `--timeout` seconds, then one read of the
chip's own state (address, F_CFG) is printed, and the device is left attached and
running. Exit 0 means the chip says it was configured; the verdict that counts is
the PC's. `--detach` later finds the PMOD pin carrying uio1 (the pulled-up line at
either speed), drives it low and stops core 0: the hub sees a disconnect.

On the PC (the author), Linux, from a clone of the repository or with the two files
copied (`usb_pc.py` and `usb_stress.py` use only Python's standard library):

    sudo dmesg -w | tee pc-dmesg.txt                          # a second terminal, before the attach
    sudo python3 fpga/kv260/host/usb_pc.py check --wait 30     # speed, bConfigurationValue, port path
    sudo lsusb -v -d 1209:5634 | tee pc-lsusb-v.txt
    lsusb -t | tee pc-lsusb-t.txt
    sudo python3 fpga/kv260/host/usb_stress.py 10000 50 | tee pc-stress.txt

`check` prints the device's port path: on a root port, or behind how many hubs. A
full- or low-speed device behind a high-speed hub goes through its transaction
translator, as on the Kria's own port; a root port with no hub between is the more
informative case for the SET_CONFIGURATION question (docs/usb-enumeration.md).
Low speed first, then full speed: the 1.5 kohm moves to D+, then `--speed full`.
Before moving it, turn every PMOD pin off, since `--detach` leaves the pulled-up
line's pin enabled and driven low:

    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/bench_parts.py off      # works on any of our apps
    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/pmod_state.py          # PMOD0/1 = 00000000

With the pins off, the pulled-up line floats high through the 1.5 kohm, so the PC
may see a device attach that never answers (`error -71`, `unable to enumerate`)
until the next run: expected, not a failure. Some `error -71` lines while the app
loads or before the core starts are the same pull-up attaching a silent device.

**Endpoint 1** (`firmware/usb_enum_ep1.pasm`, v0.3 only: an interrupt IN endpoint
of 2 bytes, `[0]` = P16..P23, so ui[4:0] in bits 4..0, `[1]` = V0..V7):

    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/usb_demo.py --firmware ep1 --speed full --external-host --ep1-walk 3
    sudo python3 fpga/kv260/host/usb_pc.py ep1 --seconds 40 --expect 00,01,02,04,08,10,1f,15,0a,00     # the PC, at once

The Kria steps ui[4:0] through those ten values, 3 s each, from the PS GPIO (no
host-port access after the start); the PC reads endpoint 0x81 and must see them in
that order. The PC side claims interface 0 through usbfs; no driver binds (vendor
class).

**Data round trips** (`firmware/usb_fs_dev.pasm` with the device software on the SPI
port, full speed):

    ssh "$WL_KRIA" sudo python3 protoemu3c48/fpga/kv260/host/usb_fs_data_demo.py --serve 600 --timeout 20
    sudo python3 fpga/kv260/host/usb_pc.py data --sizes 8,64,256,1024,4096 --rounds 20       # the PC

`--serve` attaches and answers over the SPI port with no client of its own and no
sysfs read: configured means the device software answered SET_CONFIGURATION 1 since
the latest bus reset. From then on it serves for the given seconds, printing request
counts every 10 s, then detaches. The PC's client sends the same requests, seed and
output lines as the Kria-side client the earlier board runs used (a test holds them
equal); its throughput figure is the Kria's Python service loop, not the chip.

**A packet capture on the PC** (usbmon's text format; `0u` is every bus), started
before the attach and stopped after the last check:

    sudo modprobe usbmon
    sudo cat /sys/kernel/debug/usb/usbmon/0u > pc-usbmon.txt

It shows the enumeration's control transfers and the endpoint-1 reports as the
PC's host controller saw them. The raw file also holds every other device on the
PC (a keyboard's reports among them), so it is never published as it is.

A logic analyzer on D+/D- (its ground on the same GND) shows the wire itself: low
speed with a 24 MS/s one, full speed needs 100 MS/s or more. Decoded with sigrok
(`dp` and `dm` are the analyzer's channel names; `signalling=full-speed` at full
speed):

    sigrok-cli -i usb-low.sr -P usb_signalling:dp=D0:dm=D1:signalling=low-speed,usb_packet -A usb_packet > pc-la-low.txt

**Evidence.** `host/bench_collect.py usb DIR --app protoemu3c48` writes
`evidence/kv260-3core-usb-<date>/` from the session's files: the Kria's logs, the
PC's kernel log cut to the device's port, the usbmon text cut to the device's own
transfers, `lsusb -v -d 1209:5634`, the check, endpoint, data and stress logs and
the PC's kernel release, with host names, addresses and serial numbers removed
([the checklist](hardware-day.md#demo-1-usb-device-a-separate-linux-pc-as-the-host-usb)
has every command with its file name). Neither capture step has been run: the
collector is tested on files written in these formats, not on a real PC's.

## 10BASE-T with a Linux laptop

App: `protoemu3c12ma` (12 mA PMOD pins). Script: `host/bench_eth.py` on the Kria,
`host/eth_laptop.py` on the laptop (one file, standard library only). The chip side
of the cable goes **only** to the laptop's port (or its USB-Ethernet adapter), on one
short patch cable: never a switch, router, wall socket or PoE injector (48 V).

**Wiring, transmit** (an RJ45 breakout with integrated 10/100 magnetics; its
datasheet gives which chip-side pins reach which cable pins):

| J2 | Chip pin | Through | Breakout, chip side |
|---|---|---|---|
| 1 | uo0, TD+ | 220 ohm (a second in parallel if there is no link), then 100 nF | + of the channel to cable pins 3/6 |
| 3 | uo1, TD- | the same | - of that channel |
| - | - | - | that channel's centre tap: unconnected |

A laptop in MDI mode listens on cable pins 3/6, so no crossover is needed. Drive
levels through 220 ohm are marginal for a receiver's squelch, 110 ohm clears it
(estimates: docs/hardware-day.md's drive table).

**Wiring, receive** (resistor-only, low confidence): ui0 is J2 silkscreen 7 (pmod 3).
The channel to cable pins 1/2: RX- to GND (J2 9, measured), RX+ through 1 kohm to the
pad node, the node 1 kohm to 3.3 V (J2 11) and 1 kohm to GND, 110 ohm (2 x 220 ohm)
across RX+/RX-, centre tap unconnected (docs/hardware-day.md's `rx` divider, behind
the breakout's own magnetics). Its weak points are stated there: the idle pad sits
above the usual VIL and a high below the usual VIH.

On the laptop first (prints the commands; runs nothing):

    python3 fpga/kv260/host/eth_laptop.py recipe --iface enx...

They take the interface out of NetworkManager (no DHCP, mDNS or hostname on this
link), bring it up, record `ethtool` and its counters before and after, and run
`tcpdump` with a filter on the two demo MACs only.

Both steps run on `host/bench_run.py`, the runner `bench_parts.py` uses: the step
prints its wiring and takes its phrase before any pin is enabled, enables only its
own pins, and turns every PMOD pin off on every exit. The phrase is typed at the
prompt (`ssh -t`), or passed with `--confirm` by the operator only on the
author's word that the bench matches `show`; eth-rx needs eth-tx PASSed first.

Transmit (phrase `not poe wired eth-tx`; only silkscreen 1 and 3):

    ssh "$WL_KRIA" sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py show eth-tx
    ssh "$WL_KRIA" sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-tx --frames 600 --seconds 120 --confirm "not poe wired eth-tx" --save tx.json

`firmware/eth10_tx_fcs.pasm` on core 0: link pulses, then 600 broadcasts of 60 bytes
from 02:57:4c:00:00:02, ethertype 0x88B5, the payload `WIRELINGO 3C ETH nnnn`; the
chip appends each FCS from its 32-bit CRC tap. On the laptop, after the capture:

    python3 fpga/kv260/host/eth_laptop.py check eth-capture.pcap --expect 600

Pass: link at 10 Mbit/s half duplex (the chip sends normal link pulses only, so the
laptop finds it by parallel detection), at least 99 % of the 600 frames with the
right payload, no rise in the NIC's error counters, and with `rx-fcs on` every FCS
equal to zlib's.

Receive (the resistor-only attempt, phrase `not poe pin risk accepted wired eth-rx`;
if it fails, the result is send-only). The Kria first, then the laptop's sender within
`--start-wait` seconds (the sender needs the chip's link pulses for carrier):

    ssh "$WL_KRIA" sudo python3 protoemu3c12ma/fpga/kv260/host/bench_eth.py run eth-rx --rounds 30 --start-wait 30 --confirm "not poe pin risk accepted wired eth-rx" --save rx.json
    sudo python3 fpga/kv260/host/eth_laptop.py send --iface enx... --seconds 120 --gap-us 1000    # laptop
    python3 fpga/kv260/host/eth_laptop.py compare rx.json eth-capture.pcap                          # laptop, rx.json copied over

`send` refuses a wireless interface, one with an IPv4 or IPv6 default route, an IPv4
address or a global IPv6 address, one with no carrier, and one whose link speed
isn't 10 Mbit/s (the chip's link pulses give carrier at 10 Mbit/s; anything else
on the cable is not the chip). Each check refuses when it can't tell; so a laptop
with IPv6 disabled, which has no `/proc/net/ipv6_route`, is refused too. Its frames are 62
bytes before the FCS, 66 on the wire: whole 24-bit receive words, none of them zero,
because the Kria's blind burst reads an empty FIFO as 0. `eth-rx` keeps the laptop's
link with core 1's link pulses, runs `firmware/eth10_rx_fcs.pasm` on core 0 (the FCS
checked in the engine; 50 MHz only) and takes one quad burst of its RX FIFO a round,
in the fabric, with no Python in the loop. Pass: at least 10 frames with a good FCS
equal, byte for byte, to frames in the laptop's capture.

For publishing: `host/bench_collect.py eth DIR` writes `evidence/kv260-3core-eth-<date>/`
from the session's files ([the checklist](hardware-day.md#demo-5-10base-t-with-a-laptop-eth)
names them): the Kria's logs and records, the laptop's `ethtool` output, counters
and check, and its capture cut to frames between the two demo MACs (or from one to
broadcast) with ethertype 0x88B5. `eth_laptop.py filter in.pcap out.pcap` is the
looser cut by hand: frames to or from a demo MAC.

## Real parts

The SPI flash, I2C EEPROM and 1-Wire sensor steps are `host/bench_parts.py`, on
the same runner (`host/bench_run.py`) and rules, app `protoemu3c`:
[bench-parts.md](bench-parts.md) has the wiring, commands and pass criteria, and
`host/bench_collect.py` writes one evidence folder per part.

## The other board demos at 3 cores

Their `--model` paths ran unmodified with the cycle model at 3 cores and 3 banks
(`host/model_cores.py`, which sets the model's defaults and checks its ID, 0x50453303):
see the results below. On the board they need no change for 3 cores: they read the
chip's geometry from its ID, and the guard accepts any of our apps; `legacy_demo.py`
needs a 50 MHz app, `usb_replay_demo.py` a 48 MHz one.

    python3 fpga/kv260/host/model_cores.py 3 postfreeze_demo.py --model

The wrapper accepts the reviewed entries in the model results table below.
Each requires one model selector. The Ethernet entry is limited to
`--backend fpga-model --probe`, which uses an in-memory wire and opens no TAP.
The wrapper refuses hardware options such as Ethernet measurement.

## Results

### The three bitstreams (2026-11-17, Vivado 2026.1 on runner1, `nice -n 19`)

RTL revision `1ea5cb7` (the CRC retime included), clean; one Vivado job at a time.
Timing met in all three, 0 critical warnings in `vivado.log`. The PMOD pins' DRIVE
read back from each routed checkpoint (`get_property DRIVE` on the 8 `pmod[*]`
ports, with [reports/drive_readback.tcl](../fpga/kv260/reports/drive_readback.tcl);
each build's output is its report directory's `drive_readback.txt`; the first
readback's output was not kept, so it was rerun on the same checkpoints, no rebuild):
4, 4 and 12 mA, SLOW, LVCMOS33, as each `build_info.json` records.

| App | Built from | Digest | Drive | Design WNS / WHS (ns) | Worst path | LUTs / FFs | sha256 of `protoemu.bit.bin` |
|---|---|---|---|---|---|---|---|
| `protoemu3c48` (clk_div 25) | 1658d7a | 63ce1510 | 4 mA | +0.529 / +0.012 | SPI device clock (400 MHz) internal; its crossings are cut at this clock | 13605 / 7211 | `37284f02c2cff8abd295e6ad017c5b8a90dac0036f84ac75645a6e64f3905035` |
| `protoemu3c` (clk_div 24) | 0dc5765 | 63ce1510 | 4 mA | +0.050 / +0.018 | SPI device -> protoemu clock (2.5 ns budget) | 13608 / 7211 | `a7c0ede7a0a603c172c1e8efd3e57645f3e5fd1918b78b3d5fa293bb76706dbf` |
| `protoemu3c12ma` (clk_div 24) | 260ddb1 | d33ded58 | 12 mA | +0.148 / +0.017 | protoemu clock -> SPI device (2.5 ns budget) | 13596 / 7211 | `8d9c3a1f7eecfd4f6df7564c031338585c18bd3392aeaad027fa8156affb8a8d` |

"Built from" is the commit each `build_info.json` records (and pe_lab reads back).
The three were commits of the development branch the bitstreams were built on, before
its changes were replayed onto this history, so those ids are not commits here; the
same changes are here under their titles ("fpga/kv260: app names for the 3-core
48 MHz and 12 mA builds", "10BASE-T with a laptop on 3 cores", "bench_eth.py's steps
on bench_run.py"). The commits differ only in host software, tests and docs, not in any RTL input, so
the three carry one RTL revision; the digest covers the staged RTL and fabric
sources (the 12 mA build's staged `kv260.xdc` has the DRIVE line, hence its own
digest). `protoemu3c`'s +0.050 ns is below the v0.3 builds recorded in
fpga/kv260/README.md (+0.133, +0.202 and +0.276 ns, on the same class of 2.5 ns
crossing, which moves by a few hundred ps between placements). It is met, and the
path is pe_lab's SPI device (the v2 spi demo's test fixture), not the chip. Reports, build host
and paths redacted: [v03-20261117-3c48](../fpga/kv260/reports/v03-20261117-3c48/),
[v03-20261117-3c](../fpga/kv260/reports/v03-20261117-3c/),
[v03-20261117-3c12ma](../fpga/kv260/reports/v03-20261117-3c12ma/). The bitstreams stay
on the build host (`~/protoemu-flow/bl-fpga-3core/fpga-{3c48,3c,3c12ma}/build/out/`)
and in the builder's untracked output directories; install with the commands above.

### Board smoke tests of the three apps (2026-11-17; RTL in FPGA fabric)

`board_smoke.py --app X --out-dir fpga/kv260/out-bl/<d>` for each app in turn
(phases install, load, smoke), 19:50-19:55 UTC: **ALL PASS, exit 0, on all
three.** The records are verbatim:
[v03-20261117-3c/board_smoke.log](../fpga/kv260/reports/v03-20261117-3c/board_smoke.log),
[v03-20261117-3c48/board_smoke.log](../fpga/kv260/reports/v03-20261117-3c48/board_smoke.log),
[v03-20261117-3c12ma/board_smoke.log](../fpga/kv260/reports/v03-20261117-3c12ma/board_smoke.log).
Each installed the bitstream with the sha256 above, RTL revision `1ea5cb7` (the
`src/` of main, CRC retime included), and checked it against the checkout's.

| App | Clock measured (bring-up) | ID | Quad host port, SCK = clk (4096 words; 64-word write) | v2 demos |
|---|---|---|---|---|
| `protoemu3c` | 49.9981 MHz | 0x50453303 | 199.9 Mbit/s; 193.6 Mbit/s | call, la, spi, i2c |
| `protoemu3c48` | 48.0006 MHz | 0x50453303 | 191.9 Mbit/s; 185.8 Mbit/s | call, la, i2c |
| `protoemu3c12ma` | 49.9995 MHz | 0x50453303 | 199.9 Mbit/s; 193.6 Mbit/s | call, la, spi, i2c |

What ran, from the logs, on each:
* the load: `unloadapp` (Ok), `loadapp` (`Loaded with slot_handle 0`), `listapps`
  with the app as the one active row; PMOD0 and PMOD1 `00000000` before and after;
* bring-up: the identity against `expected_build.json`; the clock; ID
  `0x50453303` (v0.3, 3 cores, 3 banks); register rounds on all three cores;
  pins; the UART ring 0 -> 1 -> 2 -> 0; uart_tx_pin and uart_rx_pin; quad;
  CRC32 on all three cores at once (`0xDBA5645A`, `0x4F54EE58`, `0x981ADEAB`,
  each the zlib-checked value, as on 2026-11-10): the retimed CRC step in fabric;
* spim_test: the 12 configurations of the fabric SPI master, on protoemu's clock
  and the 45.93 MHz alternate one (183.6 Mbit/s quad there);
* v2_demo: call (registers equal the model's), la (synchronous, and asynchronous
  from the alternate clock: 240 of 240 edges, including at 48 MHz, where it needs
  the alternate-clock ratio of that build), spi (pe_lab's SPI device; 50 MHz apps
  only, by design), i2c (the chip's i2c_master against its own i2c_device on
  another core, in the fabric: not a real part).

What these are not: no PMOD pin was enabled, so nothing reached a real far end;
the 12 mA build was smoke-tested, its drive was not exercised. The PC, laptop and
parts demos above are still to run. The protocol results in the README's tables
remain the v0.2 RTL's.

### KV260 RTL simulation at 3 cores (2026-11-17, runner1)

`make -C fpga/kv260/sim KV260_CORES=3` (kv260_top, pe_spim, pe_lab and the staged
3-core `src/`, cocotb and Icarus) at the development branch's commit 0dc5765 (as
above), which includes
the host changes here (`usb_demo.py`, `v2_demo.py`'s alternate-clock ratio,
`bringup_kria.py`): TESTS=5 PASS=5 FAIL=0 (test_bringup_steps, test_spim, test_lab,
test_usb_demo, test_usb_demo_wiring), 1488 s on a loaded runner1. The runs recorded
in fpga/kv260/README.md (5 of 5 at 6269400 and 05c58f6) predate the CRC retime.

### The other demos on the cycle model at 3 cores (2026-11-17, runner1)

Each `--model` path unmodified through `model_cores.py 3` (ID 0x50453303), at the
development branch's commit ddc3f09 (here: "model_cores.py runs a demo's --model path
at the builds' core count"; the wrapper has since been narrowed to these commands):

| Demo | Runs | Result | Wall time |
|---|---|---|---|
| `postfreeze_demo.py --model` | 16 | ALL PASS | 371 s |
| `postfreeze2_demo.py --model` | 25 | ALL PASS | 727 s |
| `postfreeze3_demo.py --model` | 31 | ALL PASS | 905 s |
| `spi_uart_demo.py --model` | 11 | ALL PASS | 441 s |
| `legacy_demo.py --model` | 14 | ALL PASS | 574 s |
| `usb_replay_demo.py --model` | 16 scenarios (low and full speed) | ALL PASS | 1550 s |
| `eth_tap.py --backend fpga-model --probe` (the fabric ping's probe) | 1 | probe PASS | 12 s |

Wall times are on a shared, loaded runner1 (seven runs at once, `nice 19`). This is
model evidence: the demos' own `--model` paths, which their board runs on the 2-core
builds were compared against; nothing here ran in fabric.
