# nRF24 SPI framing (blind test, round 2)

**Verdict: fits**, for what the candidate names: the nRF24L01+ command set as
SPI frames, with the CE pin and the IRQ pin handled beside them. The radio is
the external part and is not modelled. Once the radio chip exists this is an
SPI master with two extra pins: an easy protocol, and the firmware does not
sequence a transmission by itself.

Evidence level: **cycle model and RTL simulation**. Nothing here ran at gate
level, in an FPGA or against a real nRF24L01+.

## What was built

`firmware/nrf24_spi.pasm`: 71 words, one core, no v0.3 instruction. Pins: CSN,
CE, SCK (side-set), MOSI on output pads; MISO, IRQ on input pads. Tick 41.7 ns
(CLKDIV 2 at 48 MHz). One op word per command: the command byte, 0 to 32 data
bytes written or read, and flags: wait for IRQ low first (with a time-out),
pulse CE after, raise CE after, lower CE before. Per op the host pops a status
word (STATUS as shifted out during the command byte, plus "no device" and
"IRQ time-out" bits) and, for a read, the bytes, 4 per word. A transmission is
a burst of op words the host queues: payload with CE pulse, NOP behind an IRQ
wait, STATUS write. They run back to back with no host round trip: from the
IRQ fall to the next CSN fall is 208 ns on the model and 188 ns in the RTL
test (there IRQ falls between two clock edges).

Far end: `test/model/nrf24_device.py`, written from the product
specification: the command table, the register map with reset values, the
three-level FIFOs, IRQ, and Table 22's timing. MISO changes as late as Table 22
allows and shows the complement of the coming bit until then. A stand-in for
the radio (a transmission ends with TX_DS or MAX_RT; a payload can be put in
the RX FIFO) is the far end's own invention and labelled so. Tests:
`test/model/test_blind2_nrf24.py` (14 tests) and `nrf_*` in `test/test_blind2_d.py`
(4 tests, RTL through the SPI host port).

## Timing figures

nRF24L01+ Product Specification v1.0 (Nordic Semiconductor, September 2008),
8.3.2 Table 22 (Cload 5 pF) and 6.1.7, read from the copy at
<https://cdn.sparkfun.com/assets/home_page_posts/2/6/7/3/nRF24L01P.pdf>.
Measured: the smallest value the far end saw at the pads with op words queued
back to back; asserted in the model tests and (in clocks of 20.834 ns) in RTL.

| Figure | Specification | Measured |
|---|---|---|
| Tcl, SCK low | >= 40 ns | 125 ns |
| Tch, SCK high | >= 40 ns | 83 ns |
| Fsck | <= 10 MHz (8 MHz at 10 pF) | 4.8 MHz |
| Tdc, data to SCK setup | >= 2 ns | 125 ns |
| Tdh, SCK to data hold | >= 2 ns | 83 ns |
| Tcc, CSN to SCK setup | >= 2 ns | 250 ns |
| Tcch, SCK to CSN hold | >= 2 ns | 83 ns |
| Tcwh, CSN inactive | >= 50 ns | 583 ns |
| Tcd, SCK to data valid | <= 55 ns (58 at 10 pF) | MISO is read 83 ns after the fall: a far end at 80 ns reads right, one at 90 ns does not |
| Thce, CE high | >= 10 us | 10.83 us |
| Tpece2csn, CE rise to CSN low | >= 4 us | the model test asserts >= 4 us; by instruction count at least 270 ticks (11.2 us, estimate) |

**SCK is not at the device's 10 MHz and cannot be.** The same program at
CLKDIV 1 clocks at 9.6 MHz, inside Table 22 for SCK, but then reads MISO
41.7 ns after the fall, before Tcd; a test shows the wrong data. The SCK low
time has to hold Tcd, the synchroniser's two clocks and the pad delays (not
characterised): about 5 clocks, so 7 clocks per bit (6.9 MHz) is the estimate
of the limit with this instruction count. 4.8 MHz was chosen for margin, not
measured as a maximum.

## Faults the firmware reports

* **IRQ did not fall** within (ITO + 1) x 2.73 ms: the status word says so and
  the command is not sent (checked: no CSN frame appears).
* **No device**: STATUS bit 7 read as 1 (the chip never sets it): a pulled-up
  MISO. With MISO pulled low STATUS reads 0x00 and nothing can tell.
* MAX_RT, TX_FULL and RX_DR are the chip's own bits and reach the host in the
  status word; the firmware does not act on them.

## Not covered

The radio (air protocol, Enhanced ShockBurst, addresses) is the chip's.
The firmware does not know the register map, does not retry, and does not
check that a register write happens in standby (the far end does, from Table
20's note). W_ACK_PAYLOAD and W_TX_PAYLOAD_NOACK are sent like any command
but the far end does not model them. A read longer than the RX FIFO (8 words)
holds the frame with CSN low and SCK low until the host reads; the nRF24's
SPI is static, and a test covers it.

## External parts

The nRF24L01+ itself, its crystal and antenna. Its pins are 3.3 V CMOS. After
reset every pad is 0, so CSN is low until the host writes PIN_OUT: a pull-up
on CSN keeps the radio deselected until then.

## What the docs did not say

* isa.md §5.1 says a MOV to the ISR clears the shift count, and §5.2 that
  `push iffull` looks at that count; no instruction reads the count. Whether
  a last word is partly filled has to be tracked in a register (5 words here).
* The reset state of the output pads (all 0) is in isa.md §2 only by
  implication; for an active-low select that matters. Same finding as round 1.
* How an IN's sample relates in clocks to an earlier pin write: see
  [max6675.md](max6675.md).
* Far-end and RTL test conventions were learned from the files listed there.

## Limits of the instruction set

* A bit is three instructions (OUT with side-set, IN with side-set, the
  loop's `jmp r0--`): 5 ticks with the delay MISO needs. The two-instruction
  wrap loop of `spi_master` cannot count 8 bits inside a subroutine.
* One link register: the byte routine is a leaf, so no cost here.
* No shift-count test: 5 words to left-align the last word of a read.
