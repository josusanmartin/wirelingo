# Blind test, round 2: MicroWire EEPROM (93Cxx)

**Verdict: fits.** READ (single and sequential), EWEN, EWDS, ERASE, WRITE, ERAL
and WRAL with the ready/busy poll, as master of a 93LC46B-class part, on one
core. Evidence level: **cycle model and RTL simulation** at 48 MHz. Nothing here
ran at gate level, in an FPGA or against a real EEPROM. Conditions and the
candidate list: [blind-test.md](../blind-test.md).

## What was built

| | |
|---|---|
| Firmware | [microwire_93c.pasm](../../firmware/microwire_93c.pasm), 55 words, one core, v0.3 (`jmp !t`) |
| Pins | CS and DI on outputs, CLK on the side-set pin, DO on an input with a pull-up |
| Tick | 250 ns (CLKDIV 12 at 48 MHz, exact); CLK 1 MHz |
| Host | one TX word per instruction (start bit, opcode, address, data from bit 31 down); one RX word per result |
| Far end | [microwire_device.py](../../test/model/microwire_device.py): checks every input time, drives DO at the table's maximum delay |
| Tests | [test_blind2_microwire.py](../../test/model/test_blind2_microwire.py) (model, 17), `mw_*` in [test_blind2_a.py](../../test/test_blind2_a.py) (RTL through SPI, 3) |

The firmware decodes the opcode itself, so the host cannot leave the poll out.
It reports three things instead of accepting them: NODUMMY (a READ whose dummy
zero bit was missing: no device), NOBUSY (DO already high at the first look
after a programming instruction: no cycle started, the part is write-disabled
or absent) and TIMEOUT (DO never went high in 20 ms).

## Timing figures

Source: Microchip, "93AA46A/B/C, 93LC46A/B/C, 93C46A/B/C 1-Kbit Microwire
Compatible Serial EEPROM", DS20001749L, Table 1-2, the column for
2.5 V <= VCC < 4.5 V (3.3 V pads). Measured: the smallest value the far end saw
at the pads, the same on the model (`test_smallest_figures_seen_at_the_pads`)
and on the RTL (`mw_write_read_figures`, in whole 48 MHz clocks).

| Figure | Data sheet (ns) | Measured (ns) |
|---|---|---|
| CLK period (FCLK <= 2 MHz) | >= 500 | 1000 |
| TCKH / TCKL | >= 250 / >= 200 | 500 / 500 |
| TCSS | >= 100 | 750 |
| TCSH | >= 0 | 250 |
| TCSL | >= 250 | 500 |
| TDIS / TDIH | >= 100 / >= 100 | 500 / 500 |
| TPD (DO valid after CLK rises) | <= 250 | sampled at 458: a 458 ns device reads right, 459 ns does not (model); 440 and 480 on the RTL |
| TSV (status valid after CS rises) | <= 300 | first look at 1208 (model: 1208 right, 1209 not) |
| TWC | <= 6 ms | followed to a 6 ms cycle; gives up at 20.0 ms |

1 MHz also meets a second vendor's 2.7 V column (Atmel AT93C46D, Atmel-5193H,
Table 4-3: 1 MHz, 250 ns high and low).

## Not covered

* ERAL and WRAL are functional only: the data sheet specifies them for
  VCC >= 4.5 V, which 3.3 V pads cannot supply.
* The ORG pin of the C parts (a board strap), and the 93C parts whose cycle
  starts on a CLK edge instead of CS falling (the firmware lowers CS anyway).
* Larger family members (93x56 to 93x86) should work with other ABITS values;
  only the 6-bit and 7-bit address forms were run.
* What a write-disabled part does with DO is not in the data sheet; the far end
  leaves it high-Z (its header lists this and two more such choices).

## External parts

A pull-up on DO. A 3.3 V supply for the EEPROM; nothing else.

## What the docs did not say

* How a far end and an RTL test are written is in no doc. Learned by reading
  `test/test_blind.py`, `test/test_post_freeze.py`, `test/test.py` and
  `test/model/test_hd44780.py` (round 1 noted the same).
* `ModelHost()` builds 4 cores and 4 banks; the release chip is
  `ModelHost(ncores=3, nbanks=3)`. Found in `tools/pe/modelhost.py` and
  `tools/pe/run.py` (tool source, read).
* The cocotb harness runs at 50 MHz unless told; 48 MHz is
  `T.setup(dut, clock_ns=20.834)`, found in `test/test_eth10_48.py`.
* asm.md does not say whether a `.define` may use a symbol the host supplies
  (`.define HDR 3 + ABITS`). It may: found by trying.
* isa.md says a register takes the low 16 bits of a source; that the top bits
  of a FIFO word are reached with `mov r0, ::osr` follows from it but is
  nowhere shown. Found by reading §5.1 and §5.2.

## Limits of the instruction set

* No bit test: telling seven instructions apart is a compare chain, 14 words.
* A WAIT's budget is 16 bits of ticks, 16.4 ms at this tick; the 20 ms
  time-out is an outer loop of 4 words.
* The read sample point is fixed by the 2-clock synchroniser: 2 ticks less 2
  clocks after the clock edge. `SYNC_BYPASS` would move it one clock; not used.
* My own error: I predicted the sample at 437 ns (21 clocks) by counting; the
  far end's sweep put it at 458 (22 clocks). The header has the measured one.

## Sources and how they were read

The data sheets were fetched and read by a research helper (a second instance
of the same model, given the questions and not the firmware). The figures
above are its extracts, with table and page; they were not re-checked against
the PDF by the author of the firmware.

## Results

At the commit that added this section: the four round-2 model files together,
114 passed (this protocol's share is in the table above); `test_blind2_a` on
the RTL through the SPI port, `TESTS=9 PASS=9 FAIL=0`, 15.8 ms of simulated
time in all. The whole model suite was not run for this work, and no mutation
run was made: that the tests catch a wrong firmware rests on the far end's
"teeth" tests named above, not on mutants.
