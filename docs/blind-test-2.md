# Blind protocol test, round 2: the rest of the list

The [first blind test](blind-test.md) drew two protocols from a list of 19
candidates and admitted that the draw could not be shown to be independent.
SENT, a third candidate, was done later ([live-reload.md](live-reload.md)).
Round 2 removes the choice: **all 16 candidates that remained were attempted**,
on the frozen 3-core release chip, in firmware alone.

**Result: 9 fit, 7 are working subsets, none was abandoned.** Each has a page
that says what is covered, what is not and why, and what the project's own
docs failed to say.

**Evidence level: cycle model and RTL simulation at 48 MHz**, against far-end
models written from each protocol's specification. Nothing in round 2 has run
in an FPGA or against a real device, no analog front end exists, and several
specifications were read from secondary sources (each page says which).
The RTL tests also pass at gate level on the release netlist, functionally
([the end of this page](#gate-level)).

## Conditions

* **The list was public first.** The 19 candidates are in `docs/blind-test.md`
  as published on 2026-11-17; round 2 ran on 2026-11-26. The 16 were dealt to
  four agents by position in the sorted list modulo 4.
* **Firmware only.** The agents could add firmware, far-end models, tests and
  a report page. They could not change `src/`, the assembler, the cycle model,
  any tool or any existing test or document. All 71 files they produced are
  new files. A tool or document that fell short was to be reported, not fixed.
* **Fresh agents.** Each started with a written brief and the repository, and
  had not seen its protocols prepared for this chip. As in round 1, "blind"
  means *not prepared for this protocol*: the agents are the same model
  family that built the chip, so this is not a stranger's attempt.
* **A far end written from the specification**, checking timing figures
  against the specification's limits and injecting at least one fault the
  firmware must report (a bad checksum or parity, a timeout, a collision).
* **Verdicts were not to be stretched.** "Fits" means the protocol's digital
  side in the stated role. Where the difficulty of a protocol lives in an
  analog modem or transceiver that the chip cannot contain, the page says so.

## Verdicts

| Candidate | Verdict | Firmware (words) | Cores | Report |
|---|---|---|---|---|
| AS-Interface | Subset: the master's telegram layer behind an external transceiver, which does the pulse modulation | `asi_master` (68) | 1 | [asi](blind2/asi.md) |
| BiSS-C | Fits as point-to-point master, MA up to 8 MHz (not 10); register access not implemented | `biss_c` (47 + 5) | 2 | [biss-c](blind2/biss-c.md) |
| DMX RDM | Subset: controller side, with the discovery response; no responder role | `rdm_ctrl` (148) | 1 | [rdm](blind2/rdm.md) |
| HART | Subset: frame layer and 8O1 characters on one core behind a modem; the cores' own FSK shown on ideal two-level signals only | `hart_master` (172), `hart_fsk_tx` (13), `hart_fsk_rx` (24) | 1, or 3 with FSK | [hart](blind2/hart.md) |
| Hall-sensor SPC | Fits as master, synchronous and ID-selection modes | `spc_master` (89) | 1 | [spc](blind2/spc.md) |
| KNX TP1 | Subset: bit-level node with bus access, arbitration, check octet and ACK timing; no BUSY, repetition or extended frames; the standard itself could not be read | `knx_tp1` (225) | 1 | [knx-tp1](blind2/knx-tp1.md) |
| M-Bus EN 13757-2 | Subset: master link layer; retries left to the host, no slave role | `mbus_master` (142) | 1 | [mbus](blind2/mbus.md) |
| MAX6675 | Fits | `max6675` (19) | 1 | [max6675](blind2/max6675.md) |
| MicroWire EEPROM | Fits as master of a 93LC46B-class part | `microwire_93c` (55) | 1 | [microwire](blind2/microwire.md) |
| Modbus ASCII | Fits in the client role | `modbus_ascii` (164) | 1 | [modbus-ascii](blind2/modbus-ascii.md) |
| PSI5 | Subset, on weak sources: the ECU's receive path at 125 kbit/s; the base standard was not read | `psi5_ecu` (52) | 1 | [psi5](blind2/psi5.md) |
| PROFIBUS DP frame | Subset: FDL master message cycle, 19.2 kbit/s to 1.5 Mbit/s; 3, 6 and 12 Mbit/s are out of reach | `profibus_fdl` (153) | 1 | [profibus](blind2/profibus.md) |
| SDI-12 | Fits as the data recorder | `sdi12_recorder` (92) | 1 | [sdi12](blind2/sdi12.md) |
| Sony SIRC IR | Fits, transmit and receive, 12-, 15- and 20-bit | `sirc` (30 + 54) | 1 each | [sirc](blind2/sirc.md) |
| TM1637 | Fits as host, with key scan | `tm1637` (51) | 1 | [tm1637](blind2/tm1637.md) |
| nRF24 SPI framing | Fits: command set, CE and IRQ; SCK 4.8 MHz, not the part's 10 | `nrf24_spi` (71) | 1 | [nrf24](blind2/nrf24.md) |

Tests: 417 on the cycle model (`test/model/test_blind2_*.py`; one more, a
240 ms conversion wait, runs only on request) and 44 in RTL simulation through
the SPI host port (`test/test_blind2_a.py` to `_d.py`).

**How to read the count.** Nine "fits" does not mean nine hard protocols.
MAX6675, TM1637, MicroWire and the nRF24 framing are small synchronous
interfaces. AS-Interface, HART, PSI5 and M-Bus put their difficulty in an
analog part outside the chip, and their pages say that the digital side is
the easy half. The ones that pressed on the engine are KNX TP1 (225 of 256
words, all eight flags), PROFIBUS (the work between characters sets the top
rate), BiSS-C (two cores, because a stalled instruction cannot toggle a pin)
and Modbus ASCII and RDM (four registers were not enough without tricks).

## What the instruction set lacked

Collected from the 16 reports; each is described with its workaround and cost
on the protocol's page.

| Limit | Met by | Workaround |
|---|---|---|
| Four registers | SPC, RDM, Modbus ASCII | OSR and LR used as storage; the host does part of a check |
| No parity flag | M-Bus, PROFIBUS | The CRC tap at width 1 is a parity register, set up by the host |
| One WAIT at a time; an edge WAIT cannot be armed while other instructions run | SDI-12, PSI5 | Records built after the next start bit; a late frame delays the next trigger |
| A stalled instruction cannot toggle a pin | BiSS-C | A second core makes the clock |
| No bit test, no divide | MicroWire, SPC | A 14-word compare chain; repeated subtraction |
| No instruction reads the shift count | nRF24 | 5 words to pad the last word |
| Work between characters against the bit time | PROFIBUS | None: 3 Mbit/s and above do not fit |

## What the docs did not say

Every page lists its own. The ones met more than once:

* `PIN_OUT` must be written before `OD_MASK`, or an open-drain line pulses
  low (found independently by two agents). `isa.md` §2 states it only by
  implication, and does not give the pads' state after reset.
* No assembler directive and no option of `pe.run` or `pe.export` sets
  CRCCTRL, which the programs that use the CRC tap need (nine of the pages
  mention the tap); the host writes it, and no page
  says that loading a program leaves it alone.
* A delay also follows a jump that is not taken.
* How a far-end model's step relates to the model's `outputs()`, and that
  `ModelHost.pop_all` steps the chip, had to be read from the tools' source.

These are recorded here as found, and the pages under [blind2/](blind2/) are
left as the agents wrote them. The documentation gaps were closed after the
test, not as part of it: [isa.md](isa.md) §2 (the pads after reset, `PIN_OUT`
before `OD_MASK`, the round trip in clocks and what a slower chip clock does
to the input sample point), §4.2 and §4.3 (the delay after a jump that is
not taken; side-set on a stalled instruction), §4.5 (the CRC tap as a parity
register); [asm.md](asm.md) (`assemble_all`, the profile `host.load_program`
checks against, what loading a program does not write);
[first-program.md](first-program.md#5-test-it-against-a-model-of-the-far-end)
(writing a far end: a model step against `outputs()`, the host calls that
step the chip). The tool gap is still open: no assembler directive and no
option of `pe.run` or `pe.export` sets CRCCTRL, so a program that uses the
CRC tap still cannot be run by `pe.run`.

## Gate level

The agents ran nothing at gate level. Afterwards, on 2026-11-26, the four RTL
test modules ran unchanged on the 3-core release netlist with
`flow/gl_module_test.py`: **44 of 44 pass**, functionally (no SDF delays, so
this shows the netlist's logic and not its timing), at the tests' own 48 MHz
clock ([receipts and conditions](../evidence/8x4-release-20261116/blind2-gl-20261126/README.md)).
