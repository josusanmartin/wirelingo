# Build a protocol on Wirelingo

Use this file as a field guide or give it to a coding agent with a checkout of
https://github.com/josusanmartin/wirelingo. No service, special agent plugin,
board or network connection is required once the checkout and Python test
dependencies are available. The v0.4.1 release includes this guide, Signal Lab
and all ten examples. They use the v0.4 instruction set. The reference RTL
and firmware are unchanged from v0.4.0, commit
`8458cc535c8a49440900c176a89f03ba683f8f88`.

## First experiment in five minutes

Open https://josusanmartin.com/wirelingo/lab/build.html#uart_tx and select UART.
The four-word program sends eight data bits, least significant bit first.
The stop bit is also the idle state. A blocking pull holds it high until the
next byte arrives. Inspect the clock budget before editing.

Run from the repository root on Linux or macOS with Python 3.11 or later.

```sh
python3 -m venv .venv
. .venv/bin/activate
python3 -m pip install pytest==8.4.2
python3 web/lab/check.py uart_tx
PYTHONPATH=tools python3 -m pe.timing firmware/uart_tx.pasm
```

The cycle model sends 37 bytes from Core 0 to Core 1 over virtual pin V0.
No physical pin is used. Each data bit takes eight ticks, one for OUT and
seven for the jump with a six-tick delay. The fractional divider at 48 MHz
gives 416 or 417 chip clocks per bit.

In the workbench change the last jump delay from `[6]` to `[2]`. Assemble.
The program still occupies four words. Save the edit as `./uart_tx.pasm` at
the repo root, outside firmware/. Now run the two commands below. Both should
fail. The first sees a timing violation and the second sees different bytes.

```sh
PYTHONPATH=tools python3 -m pe.timing ./uart_tx.pasm
python3 web/lab/check.py uart_tx ./uart_tx.pasm
```

Restore the delay and rerun. The checker copies tools, firmware and model
tests to a temporary directory and substitutes only the requested file.
A passing selected test covers that scenario. For a new protocol, write a
new independent peer and test its actual contract.

## Choose a starting point

| Behavior to learn | Program | First test to extend |
| --- | --- | --- |
| Deterministic output and FIFO stalls | uart_tx | test_uart.py |
| Two-phase synchronous exchange | spi_master | test_spi_fast.py |
| Passive sampling and repeated START | i2c_sniff | test_i2c_sniff.py |
| Release an open-drain wire | onewire | test_onewire.py |
| Keep clocks running on underrun | i2s_tx | test_i2s.py |
| Encode a bit by pulse width | ws2812 | test_ws2812.py |
| Compute a check nibble | dshot600 | test_dshot.py |
| Reject a stuffing fault | can_rx | test_can.py |
| Speculative fixed-offset match | rmii_match | test_rmii.py |
| Retain a report until ACK | usb_enum_ep1 | test_usb_enum_ep1.py |

The programs live under firmware/ with a .pasm extension. Tests live under
test/model/. Run `python3 web/lab/check.py all` for the selected checks.
The registry in web/lab/examples.py supplies the exact defines, test names
and pin maps. Some reference tests use the model's default bank count.
Use the explicit three-bank configuration below for new v0.4 work.

## Give your agent this task

Copy this section and fill in the choices before implementation.

> Implement [protocol and revision] as a [controller, peripheral or passive
> listener]. Target [project clock, wire rate, tolerances]. Use [pins, idle
> levels, pull-ups, external interface] and [allowed cores and LINE use].
> Accept [valid example bytes and timing]. Reject [malformed example and
> required response]. Retain [state] across [event]. Reset it only on [event].
> The host may [load only, stream words at a specified bound, or intervene].
> Deliver a firmware file, a loader, a pin-level peer, positive and negative
> tests, a timing budget and one reproducible trace. Keep the released RTL
> and layout inputs unchanged for this firmware exercise. Report assumptions,
> the first failing clock for any counterexample and the limits of the evidence.

### 1. Budget first

Use docs/isa.md for machine semantics and docs/asm.md for assembly syntax.
At 50 MHz, 10 Mb/s allows five clocks per bit. At 100 Mb/s a serial bit
would last half a clock. The RMII example works because an external PHY
presents two bits together every 20 ns. USB uses a separate 48 MHz setting.
For each path, account for input sampling, FIFO stalls, branch delays,
fractional-divider phase and output registration. Include the timeout path.
If a decision needs the FCS, wait for it. An early match can be speculative.

### 2. Assign resources

- Use three 256×32 banks, eight FIFO words per direction before joining,
  and one shared LINE engine. Include constants and tables in the word budget.
- P0–P7 are bidirectional UIO. P8–P14 are output-only UO. P16–P20 are
  external UI inputs. P24–P31 are internal virtual wires. Avoid reserved
  pins P15 and P21–P23. Only the low eight PIN_OE bits control pad enables.
- Assign a single owner per driven pin. For open drain, set the idle latch
  and open-drain mask before enabling drive. Test reset, handover and release.
  Model external pull-ups and any required PHY or transceiver explicitly.
- Specify word order, byte order, FIFO backpressure and loss behavior.
  Count host writes and reads after start. Show the exact interval of autonomy.

### 3. Load and run a minimal model

Save this Python snippet at the repository root and run with PYTHONPATH=tools.
It deliberately connects two cores through an internal wire.

```python
from pathlib import Path
from pe import asm, host
from pe.modelhost import ModelHost
from pe.profile import PKG3

fw = Path("firmware")
tx = asm.assemble((fw / "uart_tx.pasm").read_text())
rx = asm.assemble((fw / "uart_rx.pasm").read_text(), {"RX": 24})
div = host.clkdiv_for(48_000_000, 8 * 115_200)
m = ModelHost(ncores=3, nbanks=3, fifo_depth=8)
m.apply(host.load_program(0, tx, profile=PKG3, out_pins=(24, 1),
                          side_pins=24, clkdiv=div))
m.apply(host.load_program(1, rx, profile=PKG3, in_pins=24, clkdiv=div))
m.start(0b011)
m.push(0, 0xA5)
m.step(6000)
received = m.pop_all(1)
assert received == [0xA5], received
print(received)
```

For custom code, assemble the edited text with its defines, then use
host.load_program with the correct core and pin mapping. The browser's
downloaded hex contains base-zero words only. Loading another core needs
relocation and configuration. Follow tools/pe/host.py and docs/isa.md.
For USB use tools/pe/usbenum.py to configure the CRC, LINE and tables.

### 4. Make it falsifiable

Write a receiver or driver that sees the pins and decodes independently.
Use a separately derived checksum. Sweep phase and legal rates, then try
one out-of-budget rate. Test a one-bit corruption, a truncated message,
an empty and full FIFO, reset mid-frame, back-to-back frames and recovery.
For every rejection, check silence or the specified error and the next valid
transaction. Include at least one deliberate mutation that the test catches.

For assembly timing contracts see firmware/uart_tx.pasm. For timing-typed
source see docs/dsl.md. Bound waits where a deadline depends on them.
A proof about instruction counts assumes its documented stall conditions.
Keep model, top-level RTL, delayed gate simulation and physical measurements
separate. The lab's Ethernet test in web/lab/src/eth_capture.py demonstrates
the step from a Python reference to top-level RTL through the SPI loader.

### 5. Return a reproducible result

Provide the clock, program size, defines, pin map, first and last input edges,
output deadline and measured margin. Include the exact commands, seed or fixed
vectors, trace location, passing checks, expected failures and untested cases.
Link the firmware and its peer test. Say where the device needs external
electronics and what the host must do between transactions.
