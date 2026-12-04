# Verification

protoemu is verified at four levels. Each one catches a different class of
bug, and the lower levels make the higher ones cheap.

```
        spec (docs/isa.md) ── normative
          │
   ┌──────┴──────────────┐
   │ golden model        │  tools/pe/sim.py: cycle-accurate, pure Python
   │ assembler           │  tools/pe/asm.py (+ round-trip self-test)
   └──────┬──────────────┘
          │ lockstep: architectural state, every cycle
   ┌──────┴──────────────┐
   │ RTL (pe_chip)       │  formal safety proofs on the pieces (SymbiYosys)
   └──────┬──────────────┘
          │ firmware + device models: model first, key cases through the SPI port
   ┌──────┴──────────────┐
   │ top level / GL      │  cocotb device models (UART, SPI, I2C EEPROM, USB host)
   └─────────────────────┘
```

## At a glance: how it is verified

This table and the paragraph after it were the README's.

| Method | What it checks | Level | Evidence |
|---|---|---|---|
| Two implementations, compared every cycle | A Python cycle model and the RTL on random programs, pins and host traffic, with required coverage goals | RTL simulation | [docs/verification.md](verification.md) |
| A third implementation | A Hardcaml and OCaml port whose generated Verilog is proved equal to `src/`: to the current RTL, after the CRC retime, at 3 cores (the 8x4 release build; 10763 of 10763 points) and at 2 (7978), in the independent verifier's rerun of 2026-11-12; its full parity gates ran on v0.3 before the retime | Formal, simulation | [evidence/hardcaml-equiv-20261112](../evidence/hardcaml-equiv-20261112/README.md), [docs/hardcaml-port.md](hardcaml-port.md) |
| Formal proofs | FIFOs (with join), the host port against a pin-level reference, core invariants, line-unit bounds | Formal | [docs/verification.md](verification.md), [docs/formal-hostport.md](formal-hostport.md) |
| Mutation testing | 34 of 34 mutants killed in the run recorded on 2026-10-05 (the v2 code, 2 cores). `test/mutants.py` now defines 403 mutants (59 of them judged by 3-core tests: the 38 3-core lockstep entries and the 21 top-level entries; the others by model, flow or 2-core RTL tests), which CI's `mutants` job runs: on GitHub it killed 367 of 367 at `2c97c15`, `bc8882b` and `00cd1c6`, before 36 more were added (four for I2C timing, and 32 in the line unit and the host port on 2026-11-26; those 32 and the four older line-unit entries were killed, 36 of 36, in a run on runner1: [log](../evidence/8x4-release-20261116/mutants-line-hostport-20261126.txt)) (and 366 of 367 at `a84401f`, whose survivor led to a test fix before the shipping commit; [records](../evidence/8x4-release-20261116/README.md)) | Model, RTL | [docs/verification.md](verification.md), `test/mutants.py` |
| Netlist equivalence | The 3-core release build's netlist equals the v0.3 RTL: 10754 of 10754 points, 9 of 9 planted netlist bugs caught; historically fo6's equals the v0.2 RTL: 7429 of 7429 points, two engines, 5 of 5 caught | Formal, on the netlist | [docs/physical.md](physical.md#the-3-core-release-candidate-2026-11-15), [docs/equivalence.md](equivalence.md) |
| Gate-level simulation | The release build, in its rehearsal and in the release run: the 30 top-level tests of that day, 30 of 30 (`test/test.py` has 33 now; the 3 added since have no committed gate-level record), plus the compiled-PIO and Ethernet-capture modules; SDF delays at typ, slow and fast, with an overclocked control that must fail. Historically all 29 on fo6's netlist | Gate level | [docs/release-evidence.md](release-evidence.md) |
| Outside oracles | sigrok's protocol decoders; Linux's USB and network stacks on the FPGA build of the v0.2 RTL | RTL simulation, FPGA | [docs/post-freeze-protocols.md](post-freeze-protocols.md), [fpga/kv260](../fpga/kv260/README.md) |
| Fault injection | Seeded wire faults: six real failures found, four fixed | Model, RTL | [docs/fault-testing.md](fault-testing.md) |
| Blind test | Two protocols drawn by a rule, chip and tools frozen | Model, RTL | [docs/blind-test.md](blind-test.md) |
| Independent verifier agent | Reruns and attacks the claims of each item sent to it: reports 000-078b, 52 PASS and 31 FAIL, kept verbatim apart from listed redactions | Review | [evidence/verifier](../evidence/verifier/README.md) |
| Lean proofs | Manual proofs and finite comparisons against the RTL, each with its stated scope | Formal | [docs/lean-verification.md](lean-verification.md) |

What is proven at each level, and what is still open:
[docs/status.md](status.md) and
[docs/verification-story.md](verification-story.md). Raw records are in
[evidence/](../evidence/README.md). The release receipts' archives
(`wirelingo-release-evidence-7685aba-fo6.tar.gz`, sha256 `868c5d3a…`, and the
3-core release's, sha256 `1ff19b7d…`) are not in git and not yet published:
the repository has no GitHub release yet.

### Verification in one paragraph

A cycle-accurate Python model and the RTL run constrained-random programs,
pin stimulus and host traffic side by side, compared every cycle (registers,
WAIT trackers, FIFO levels and heads, pins, flags, bus reads), in the 3-core
submission configuration, a 2-core build and the 4-core flop build. SymbiYosys proves the FIFO pair (with
join) against reference queues at depths 4 and 8, SPI-slave bus safety, the
host port against a pin-level reference model of its protocol (under the
host timing contract), core safety invariants and line-unit bounds.
Firmware is developed against device models on the model, and the key cases
repeat on the RTL through the SPI port. The
3-core candidate's rehearsal netlist, like fo6's before it, passes the main
top-level suites at gate level (functional), and directed subsets with SDF
delays at all three corners, and each is formally equivalent to its RTL
([docs/physical.md](physical.md#the-3-core-release-candidate-2026-11-15),
[docs/equivalence.md](equivalence.md)).
Deliberately injected bugs are caught. Details, limits and
the bugs this found: [docs/verification.md](verification.md).

```
python3 -m venv .venv && .venv/bin/pip install -r test/requirements.txt
export PATH=$HOME/tools/oss-cad-suite/bin:$PWD/.venv/bin:$PATH   # iverilog, yosys, sby
cd test && make                                                  # top level through the SPI port
LOCKSTEP_SEEDS=200 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 make TB=chip   # current target
LOCKSTEP_SEEDS=200 PE_NCORES=2 PE_NBANKS=2 PE_FIFO_LOG2=3 make TB=chip SIM_BUILD=sim_build/lockstep2   # 2-core build
cd .. && PYTHONPATH=tools .venv/bin/python -m pytest test/model --ignore=test/model/test_swd.py  # firmware on the model
make -C formal                                                   # proofs
```

## 1. A single normative spec, two implementations

`docs/isa.md` defines every instruction and every cycle-level interaction:

* what happens when the host writes a register while the core writes it;
* FIFO full/empty evaluated at start of cycle;
* how WAIT edge trackers behave between ticks;
* ...and similar edge cases.

The Python model (`sim.py`) and the RTL were written separately from it
(by the same agents, so a shared misreading of the spec passes both; the
device models and sigrok decoders below are the check on that). A
disagreement is resolved by the spec, never by making one implementation copy
the other.

## 2. Constrained-random lockstep (`test/test_lockstep.py`)

The RTL `pe_chip` and the model run side by side in cocotb:

* **Programs:** random, from `tools/pe/randprog.py`. That means weighted
  opcodes, jump targets mostly inside owned banks, occasional fully random
  words (reserved encodings must behave as specified), small delays, and
  timeouts so programs keep moving. Some jump targets deliberately cross into
  unowned banks, to exercise faults.
* **Configuration:** random clock dividers, pin maps, shift and threshold
  settings, pin ownership, open-drain masks, synchroniser bypass masks (also
  rewritten mid-run, so the switch between one and two flops is covered) and
  CRC polynomials.
* **Stimulus:** random pin toggling at several rates, plus random host bus
  traffic every cycle:
  * FIFO pushes and pops;
  * flag set/clear;
  * register and PC overrides;
  * restarts and FIFO clears;
  * configuration and pin-override writes.
* **Checking**, every cycle, for every core: PC, R0–R3, ISR/OSR and their
  counts, Z/C/T, delay counter, divider state, WAIT state (in-progress bit,
  edge tracker `prev`/`event`), halted/fault/stalled, CRC, FIFO levels, the
  word at the head of each FIFO (so every entry is compared as it reaches the
  head) and the FIFO read-snapshot bit; plus pin registers, global flags, pad
  outputs, and the bus read data for a random address. Configuration registers
  are write-only and their internal RTL values are compared directly each
  cycle, including pin and shift settings. FIFO entries behind the head are
  checked as they reach it; read reservations and the full line state are also
  compared. Finite traces establish agreement for the exercised stimuli.

The first mismatch stops the run with a register diff, recent bus traffic and
the disassembly of every core's current instruction. Coverage counters (per
opcode: attempted, completed, stalled) are printed. The regression runs on the
8x4 target (3 cores, 3 SRAM banks, 8-deep FIFOs), a 2-core SRAM build,
and the full 4-core flop build.

**CALL / RET**: random programs contain CALLs (conditions and targets as
JMP), RETs, and MOVs to and from LR, with coverage goals for a taken CALL, a
RET and a write to LR; LR is compared every cycle. `test_call_ret` (directed)
adds nesting through a saved LR, a CALL on the wrap's last word (it links to
the wrap bottom), side-set and delays on CALL/RET, a fractional divider, and
host restarts and PC writes.

**WAIT kind 7** (`wait pins != rN mask m`) is a quarter of the random WAITs,
with coverage goals for completing on the first attempt, while in progress and
by timeout; `test_wait_diff` (directed, compared every cycle) adds slow and
fractional dividers, single-clock pin pulses caught between ticks, host PC
writes and restarts landing mid-WAIT.

**The line unit** (§4.7) is in the lockstep too: random LINECFG/LINEDIV/
LINEPINS (pins chosen so its TX often loops back to its RX), random IN/OUT LINE
on core 0, and its whole state compared every cycle. The submission-config run
must reach its coverage goals as well: bits sent and received, stuff bits both
ways, Manchester halves, frame ends, full and partial IN LINE, RX overflow.

**Mutation checks.** A deliberate bug in the model or the RTL must make a test
fail. Recorded cases: an ALU mutation (lockstep, ~1K cycles), a CRC-tap
mutation (~3.9K cycles; it showed CRC width 5 was rare, so a directed test was
added), an unregistered CTRL write in the model (lockstep, immediately), and
removing the FIFO read-snapshot gate in the RTL (`test_fifo_read_race`, word
lost when pushed 210 clocks into the read).

## 3. Formal proofs (`formal/`, SymbiYosys)

* **`pe_fifos`** (both FIFOs and the FJOIN_TX join) against reference queues
  for all input sequences, by k-induction, at depths 4 and 8, including the
  clock-gated latch storage and its staging register (multiclock mode). Unjoined: two independent queues.
  Joined: one queue in order across RXF then TXF, with the stage levels the
  spec defines. Covers reach 2·D words buffered, with a push and a pop in the
  same cycle.
* **`pe_hostport`**, with SCK, CS_n, the IO lines and the clock relationship
  unconstrained (multiclock): at most one bus operation per cycle; at most two
  read words outstanding; a snapshot only with room, a commit only of a word
  that was snapped, a cancel clears them; uo[6:4] taken only inside a
  transaction. Covers reach a write, a commit with two outstanding, a cancel.
  Data integrity at speed is checked by `test_host_port_fast` and
  `test_spi_port_timing`.
* **`pe_hostport` against a reference model** of the §6.1 protocol decoded
  from the pins, under the host timing contract, with reset reasserted at
  any step (k-induction, [formal-hostport.md](formal-hostport.md)): every
  write goes to the right address (incrementing or fixed) with the host's
  data, once and in order; each word read out equals its own snapshot of the
  right address; a word is committed only after its last bit was clocked out;
  a read is cancelled once, after CS_n rises; a word cut by CS_n is neither
  written nor committed; after reset nothing happens until a legally re-armed
  transaction, which then works; the clock-domain crossings keep their
  margins. Covers reach each case; planted RTL bugs are caught
  (`make -C formal hostport_mutants`).
* **`pe_core`**, with a completely unconstrained instruction stream, pins,
  flags and host, at core indices 0, 1 and 2 and FIFO depths 4 and 8
  (`make -C formal` includes all six configurations):
  * no side effects (pins, flags, FIFOs) unless executing on a tick;
  * none while disabled or restarting;
  * the line-unit handshake uses room/valid, and disabled, restarting or
    nonzero-index cores never push or consume line data (the harness
    discharges these assumptions of the separate line-unit proof);
  * halted/fault are sticky until restart;
  * the PC changes only on a completed instruction, a restart or a host write;
  * a disabled core's state is frozen;
  * LR changes only on a completed instruction, and a taken CALL leaves it
    equal to the PC the core would have gone to without the jump;
  * shift counts never exceed 32.
* **`pe_line`**, with every input free except core 0's contract (pushes only
  with room, takes only what `IN LINE` may, counts 1–32), including LINECFG,
  LINEDIV and LINEPINS rewritten at any time: TX queue ≤ 2 entries, RX queue
  ≤ 32 bits, and the Manchester receiver's phase stays in [−720720, 262208]
  for any period up to 4095, with every 21-bit operation equal to the same
  computation at 23 bits (it never wraps). Tightening either bound breaks the
  induction. For any legal RX period (P ≥ 4) the NRZ/NRZI sample counter's
  load after a transition (P/2 − 1, or P/2 − 2 with the half-cycle sample
  point) doesn't wrap.

The two line-handshake mutants in `formal/core_mutants.sh` remove the
execution gate from a push or a take; the core-0 depth-8 task must reject
each with a formal counterexample.

These are safety properties of the pieces. Functional equivalence of the
whole core is covered by lockstep, not by formal.

## 4. Firmware on the model, then on the RTL

`tools/pe/modelhost.py` runs firmware on the model with pin-level device
models, about 100× faster than RTL simulation. The model is lockstep-checked
against the RTL on tested traces; model-only results remain model evidence.
How to write a far-end model for it (what a model step is against
`chip.outputs()`, and which host calls step the chip) is in
[first-program.md](first-program.md#5-test-it-against-a-model-of-the-far-end).
The key cases are repeated on
the RTL through the **real SPI host port** (`test/test.py`).

**On the RTL, through the SPI port** (also run at gate level):

* UART TX/RX; SPI master, also at 4 clocks per SCK with MISO in
  `SYNC_BYPASS` (`test_spi_master_fast`: correct with the bypass, one bit late
  without it); I2C master against an EEPROM model with clock stretching, NACKs
  and repeated STARTs.
* USB low-speed device: SETUP + DATA0 → ACK and a good record; an IN to
  another address gets no answer; IN → NAK; IN → the staged DATA1, each within
  the 7.5-bit turnaround.
* 10BASE-T TX: a 64-byte frame from one 16-word burst into the joined FIFO,
  decoded from the waveform (Manchester cells, preamble/SFD, FCS, TP_IDL).
* The FIFO read race: a word pushed anywhere during a read of an empty RXF
  must be read exactly once.
* SPI reset with CS low at command, address and data phases, SCK stopped during
  reset, and read-ahead state discarded; skewed duty cycles at fast rates.
* 10BASE-T RX: comparator-pad jitter and full 64..1518-byte frames with FCS,
  96-bit inter-frame gaps, concurrent quad draining, bounded 4-us stalls,
  deliberate overflow and explicit queue/firmware recovery.
* USB: both variants enumerate through concurrent SPI service at a quantized
  48 MHz, reject an invalid PID, retry lost ACKs, abort a transfer on SETUP,
  and restore address zero after bus reset. These are in the main suite,
  which passes on run fo6's netlist at gate level (25/25).

**Additional model coverage (beyond the RTL cases above):**

The separate `test_eth_service` suite executes the MicroPython finite RX
capture through real quad SPI, with independent 64/1518-byte input waveforms,
jitter, bad FCS and overflow. Its two tests also pass at gate level on run
fo6's final netlist (functional, no SDF). `test_eth10_board.py` checks bounded
records, independent FCS, preamble/padding and failure cleanup; its board API
tests use fakes. The proposed [receiver circuit](eth10-receiver.md) is unbuilt.
The final GL runner requires the main, compiled-PIO and receive-service suites;
checkpoint tests do not satisfy final physical release.

* USB: packets at ±2.5 % bit rate (the spec requires ±1.5 %) with every
  payload length; tokens to other addresses/endpoints or with a bad CRC5
  ignored; a bad DATA packet gives a bad record and the retry parses; a
  half-staged packet is NAKed; **enumeration** (`test_usb_enum.py`) by a
  cycle-level host (`tools/pe/usbhost.py`) while "device software" services
  the chip between transactions, also with random 100–3000-cycle stalls;
  the address filter follows SET_ADDRESS; a lost ACK makes the software
  re-stage the same packet with the same toggle.
* Line unit: USB-style (NRZI, stuffing, SE0 end; the waveform also decoded
  by the USB reference), Manchester and CAN-style (NRZ stuffing) loopbacks.
* USB full speed (`usb_fs_dev`, 48 MHz, 4 clocks per bit): ±9.25 ns edge
  jitter at ±500/±2500 ppm, and 28 ns of duty-cycle distortion between
  consecutive edges at 0/±2500 ppm (`test_fs_rx_duty_cycle_margin`, which
  needs the half-cycle NRZI sample point; the RTL test `test_usb_fs_device`
  checks the same 28 ns case: 24/24 packets, against 11/24 on g4).
* USB on one core (`usb_ls_dev`, line unit): enumeration with fixed and random
  service stalls, the address filter, the lost ACK, the same tests as the
  two-core firmware.
* 10BASE-T RX (`eth10_rx`, line unit): `eth10_tx` on core 1 to `eth10_rx` on
  core 0 at 40 MHz; an external sender at 50 MHz with random phase, 100 ppm
  offset and 802.3's ±13.5 ns of jitter, uniform and with every edge at
  ±13.5 ns (±200 ppm); the pad is sampled at both clock edges. A one-off model sweep
when the loop was added (commit 19707ef, not a regression test): 30/30
  frames at ±15 ns, 9/30 at ±18 ns. `test_line_rx_jitter` (lockstep) runs a
  jittered frame through the RTL and the model, compared every cycle, through
  the receiver's lock.
* UART: 64 back-to-back bytes from a sender at ±3 % with the fractional
  115200-baud divider; the on-chip TX→RX pair over a virtual pin.
* I2C: SCL held low at every one of the 19 releases (and before START) times
  out, replies 0x100 and recovers; the SCL waveform is 4 ticks low and
  5 high. Both presets meet UM10204's minima at exactly 48 MHz, also after
  a stretched clock released at any phase (`test_i2c_presets.py`).
* 10BASE-T: a 1518-byte frame streamed through the host port; link pulses
  100 ns wide, 16 ms apart.
* CAN 2.0A: a transmitter model at ±1 % bit rate, a corrupted frame (no ACK),
  a stuff error (status 2, error flag, the next frame received), an on-chip
  TX→RX loopback between two cores on a wired-AND bus, and arbitration loss
  against a higher-priority node.
* SWD (ARM DP model), JTAG (IEEE 1149.1 TAP), 1-Wire (slave model), PS/2
  (host model checking parity), WS2812 (datasheet timing windows), and the I2C
  sniffer running beside the I2C master.
* The CRC tap against the USB reference CRCs (fields and residues).
* CALL / RET (`test_call.py`): linking, conditional calls (LR untouched when
  not taken), nesting through a register, a CALL at the wrap top, LR across a
  restart. `i2c_device` with its three subroutines runs the whole reverse
  engineering flow; its response-time test keeps its bounds (a written byte's
  ACK moved from 4 to 5 clocks after the SCL fall, the rest is unchanged).
* WAIT kind 7 (`test_wait_diff.py`): the mask and IN_BASE, completion on
  the first attempt, a one-clock pulse between ticks, the timeout as a tick
  counter. The logic-analyzer capture (`test_reverse_engineering.py`):
  160 random edges timestamped with one constant offset, edges 1–6 ticks apart
  on two channels never lost, the 7-tick square-wave bound, idle records and
  the gap word.
* SPI master against a device model whose answer delay is swept
  (`test_spi_fast.py`): clocks per SCK and the delay budget for each firmware,
  divider and bypass setting.
* Host software: the demo-board MicroPython driver runs unmodified against the
  model through a Python model of the SPI port (UART output, a 10BASE-T frame).

* Wire faults on existing firmware ([fault-testing.md](fault-testing.md)):
  seeded glitches, stuck lines, truncated frames, bit flips, clock stretch and
  edge jitter against `uart_rx`, `i2c_master`, `can_rx`, `usb_enum`, `eth10_rx`
  and `eth10_match` (`test_faults.py`), six findings. Four are fixed in the
  firmware on `fault-fixes` (`uart_rx` start glitch, `i2c_master` SDA read-back,
  `can_rx` SOF check, `usb_enum` reset anywhere), with RTL tests
  `test_uart_rx_glitch` and `test_i2c_master_bus_fault`; those four firmware
  have not run on the KV260 since, and its results are for the earlier ones.
* Pulse timestamps ([pps-capture.md](pps-capture.md)): `test_pps.py` on the
  model, `test/test_pps.py` on the RTL.

**Independent protocol oracle (sigrok).** The firmware and the device models
above come from the same hands, so a shared misreading of a protocol would
pass both. `test/test_sigrok.py` re-runs test.py's UART TX and RX, SPI master,
I2C master, both USB device tests and autonomous USB enumeration at low and
full speed unchanged (their own assertions included)
while recording the pads, then decodes the recording with sigrok-cli's
protocol decoders (libsigrokdecode: third-party code sharing nothing with our
models, `tools/pe/sigrok.py`). The decode must equal the data the test meant
to move, with no decoder warnings, and in every test the host port (SPI mode
0: CS_n ui7, SCK ui6, MOSI ui5, MISO uo7) must decode byte for byte to what
test.py's master sent and sampled. `test/model/test_sigrok_can.py` does the
same for the CAN firmware on the cycle model (`ModelRecorder` records the
model's pins) with sigrok's CAN decoder.

```
make -C test COCOTB_TEST_MODULES=test_sigrok                         # 8 tests
PYTHONPATH=tools python -m pytest test/model/test_sigrok_can.py      # 2 tests, ~5 s
```

sigrok-cli comes from `sudo apt install sigrok-cli`, or `flow/install_sigrok.sh`
(no root: unpacks the Ubuntu packages, ~1 MB, under `~/tools/sigrok`; tested
on Ubuntu 22.04 with sigrok-cli 0.7.2 and libsigrokdecode 0.5.3), or
`SIGROK_CLI=<path>`. Without it every sigrok test is skipped and the log says
how to install it. `SIGROK_KEEP=<dir>` keeps each test's VCD and sigrok
output. What sigrok disagreed with:

* `test_usb_ls_device` clocked the chip at 50 MHz with 32 clocks per bit:
  1.5625 Mbit/s, +4.2 %, outside low speed's ±1.5 %. Our USB helpers scaled
  the same way, so nothing had noticed; sigrok's `usb_signalling` rejected the
  bus. A test bug (the firmware is right at 48 MHz); the test now runs at
  48 MHz as its docstring said.
* CAN identifiers 0x7F0 and 0x7FF (test_can.py's all-ones corner cases):
  sigrok warns "Identifier bits 10..4 must not be all recessive", Bosch CAN
  2.0's reserved range. The firmware treats them as any identifier, which is
  what a receiver should do; the test vectors are deliberate, so that one
  warning is expected for those frames and no other.
* Decoder limits, not disagreements: libsigrokdecode 0.5.3's CAN decoder
  never checks the CRC (`is_valid_crc()` is a TODO returning true), so the
  test compares the CRC field sigrok read with the CRC of the fields sigrok
  decoded (the corrupted frame fails that and is not ACKed). The decoder also
  needs the bus idle at the start of the capture: recorded from reset (ui0
  low while the program loads) it misdecoded the first frames, so the capture
  starts after setup.

**What these runs don't show.** Most top-level tests run at 50 MHz; the
concurrent USB service and generated UART loopback run at 48 MHz (rounded
to 20.834 ns by the simulator). Protocol timing is checked against behavioural
device models. USB uses 32 clocks per bit at 48 MHz; 10BASE-T TX uses four at
40 MHz, while RX tests use 50 MHz (the firmware-only `eth10_48_*` programs run
at 48 MHz, in their own module, `test_eth10_48`). Nothing here establishes board performance:
nothing here checks analog levels, USB or Ethernet electrical compliance, or
the CAN error-confinement state machine (the CAN programs send and receive
frames; they are not a full controller).

### What runs on it

The firmware table, each program's limits and exact evidence; it was the README's.

Each program talks to an independent device model that sees only the pins.
"RTL" = loaded and exercised through the real SPI host port on the RTL; the
main suite (`test/test.py`) also passes on fo6's signed-off gate-level
netlist and, the 30 tests of that day, on the 3-core candidate's rehearsal
netlist (functional). "GL" = the post-freeze module (`test_post_freeze`, 16 tests)
passes on fo6's netlist too (functional, 2026-10-14). With SDF delays at the typical
corner all 16 pass: 14 in the first run; `pf_dmx512` and `pf_wiegand`
failed only on exact-equality timing assertions (pad rise and fall delays
differ by 50–170 ps) and pass after a 1 ns tolerance (commit dfdaa27):
[docs/post-freeze-protocols.md](post-freeze-protocols.md).
The host-workflow modules (`test_usb_uart_rtl`, `test_spi_packed_host`, `test_spi_preloaded_host`, `test_uart_capture_host`) pass on the RTL and, functionally, on fo6's gate-level netlist ([release evidence](release-evidence.md)). The gate-level run of `test_uart_capture_host` (2026-11-02) was its one test of that day, with `uart_rx_capture` as it was before the start-bit check of 2026-11-26; the test added with that check, `test_uart_capture_false_starts`, has run in RTL simulation only.
"Model" = on the cycle-accurate model, which is lockstep-checked against the RTL. "KV260" =
the v0.2 two-core RTL built for the Kria KV260 FPGA, against the other core or the FPGA's
pattern generator ([fpga/kv260](../fpga/kv260/README.md)); the 3-core v0.3 RTL that
ships has one board smoke run (2026-11-10), made before the CRC retime.

| Firmware | What it does | Limits | Verified on |
|---|---|---|---|
| `uart_tx`, `uart_rx` | 8N1, 8 ticks per bit (fractional divider) | RX tolerates a ±3 % sender, back to back; F0 on a framing error; RX drops a start bit that is high again at mid-bit (a glitch) | RTL; ±3 % and back-to-back on the model. The mid-bit check, added by `fault-fixes`, is verified on the model and in RTL simulation only (`test_uart_rx_glitch`); fo6's gate-level receipts and the KV260 runs (loopback and real PMOD pins) used `uart_rx` from before it; the 3-core release run's functional gate-level suite (2026-11-16) ran the current one, `test_uart_rx_glitch` included, and the KV260 has not been rerun |
| `spi_master` | mode 0, MSB first, 8-bit frames, f_SCK = f_tick / 4 | chip select by the host or a wrapper | RTL; KV260 against pe_lab's SPI device (DELAY sweeps at CLKDIV 1-3) |
| `spi_master_modes` | modes 0-3 (CPOL by a define, CPHA by program block), MSB first, 8-bit full-duplex frames, compact and unrolled forms | chip select by the host or a wrapper; in mode 3 at CLKDIV 3 MISO is read 4 clocks after the launching fall: on the KV260 a MISO delay up to 77.5 ns was read right and a longer one 1 bit late; no RTL test | model, an independent peer sampling SCK edges: every mode at dividers 3 and 4 and two MISO delays, TX starvation, RX backpressure, a reload in another mode (`test_spi_modes`, `test_spi_modes_timing`); KV260: modes 0 and 3 against pe_lab's SPI device (DELAY sweeps), all four modes captured by `la_capture` ([fpga/kv260](../fpga/kv260/README.md)) |
| `spi_master_fast` (v2) | the same at 4 clocks per SCK (12.5 MHz at 50 MHz): MISO's pad in `SYNC_BYPASS` (one synchroniser flop), sampled at the SCK rise | the device must answer within 2 clocks of SCK falling, pad and board delays included | RTL against a device model; delay sweep on the model; KV260 (DELAY table with and without the bypass) |
| `i2c_master` | open drain, clock stretching, repeated START; **every SCL release times out** (F1, reply 0x100, bus released); **SDA read back** where it is released (a low read-back: F1, reply 0x200) | 4 + 5 ticks per data bit with the Standard-mode defaults, each high phase timed from the WAIT that sees SCL high; presets: 87.43 kHz (CLKDIV 61) and 355.56 kHz (CLKDIV 15, 5 + 4 ticks) at 48 MHz ([guide.md](guide.md#i2c-controller-presets-at-48-mhz)) | RTL; stuck-SCL in every phase and stuck-SDA on the model; stuck SDA on the RTL. Both presets' UM10204 minima at 48 MHz: on the model, with ideal edges and from every release phase of a stretched clock (`test_i2c_presets.py`), and in RTL simulation (`test_i2c_master_100khz`, `test_i2c_master_400khz`). The SDA read-back, added by `fault-fixes`, is verified on the model and in RTL simulation (`test_i2c_master_bus_fault`); fo6's gate-level receipts and the KV260 runs (against `i2c_device`, beside `i2c_sniff`) used the firmware from before it. The 3-core release run's functional gate-level suite (2026-11-16) ran the release's version, `test_i2c_master_bus_fault` included; that version's Standard-mode timing fell short ([release.md](release.md#firmware-changes-after-the-release)), and the current timing has no gate-level record yet. The KV260 has not been rerun |
| `usb_ls_rx` + `usb_ls_tx` (2 cores) | low-speed device: NRZI, stuffing, CRC16 check via the CRC tap, **token filter** (address, endpoint, CRC5), ACK/NAK within the turnaround, framed DATA records (good or bad), staged IN data | vendor endpoint 0; host software handles requests/toggles | Concurrent RTL service: descriptors, address changes, lost ACK, malformed packets, duplicate OUT and reset; ±2.5 % bit rate on the model |
| `usb_ls_dev` (**1 core**, line unit) | the same device on one core: the line unit does NRZI, stuffing, bit timing and the EOP; the core decodes packets, filters tokens, checks CRC16 bit by bit through the CRC tap, answers | same host protocol (pe.usbdev) | Same concurrent RTL service/error/reset cases; model enumeration and lockstep line unit; KV260: enumeration against a replayed host, every pad edge equal to the model's (the 129-word firmware before the got_in guard; not re-measured on the board with the 130-word one yet) |
| `usb_fs_dev` (**1 core**, line unit) | **full-speed USB (12 Mbit/s)** at 48 MHz, 4 clocks per bit: the line unit does NRZI, stuffing and clock recovery; the core does PID, CRC16, address filtering and the handshakes within the bus turnaround ([docs/usb-full-speed.md](usb-full-speed.md)) | exactly 48 MHz; packets up to 16 (OUT) / 24 (IN) bytes from the FIFOs, 64 with the host streaming over quad SPI; receive jitter tolerance about 31 ns edge to edge, 12 ns past the spec's 18.5 (g4: about 21 ns) | RTL and gate-level (fo6's signed-off netlist): SETUP/DATA0, ACK at 10.5 clocks (spec 8–26; g4 11.5), NAK, staged DATA1, bad CRC/PID/stuffing ignored; enumeration on the model; KV260 at 48 MHz against a replayed host, every pad edge equal to the model's. The gate-level and KV260 runs used the 141-word firmware before the got_in guard and have not been re-run with the 142-word one; with it the RTL's staged DATA1 comes one clock later (15.9 clocks, [docs/usb-full-speed.md](usb-full-speed.md)). Since branch `usb-config-prestage` (159 words) the firmware answers SET_CONFIGURATION's status stage itself; model and RTL simulation only. The 3-core 8x4 release rehearsal re-ran `test_usb_fs_device` at gate level, functional and with SDF at 20.834 ns at typ, slow and fast, on the 8x4 netlist with the firmware of `77c3936` ([record](../evidence/8x4-release-candidate-20261115/rt10s5-pre/gl-sdf-counts.txt)) |
| `usb_enum` (**1 core**, line unit) | **autonomous USB enumeration**, low or full speed ([docs/usb-enumeration.md](usb-enumeration.md)): descriptors in instruction memory, standard requests, DATA toggles, lost-ACK retries, SET_ADDRESS after its status stage, bus reset, STALL for the rest; the host only loads it | endpoint 0 only; 254 of 256 words; full speed at exactly 48 MHz | The current configuration-rejection fix is model-tested at both speeds and both core counts. Earlier versions have model/RTL and sigrok coverage with the host port idle. The 253-word program from `fault-fixes`, which sees a bus reset starting at any clock of a control read, is verified on the model (that sweep) and in RTL simulation only. The gate-level receipts (SDF, both speeds) and the KV260 runs at 48 MHz, both speeds, against a host replayed by pe_lab's pattern generator and against Linux, used the 246-word firmware from before it: the current 254-word one needs a rerun on the KV260 before those results apply to it. The 3-core 8x4 release rehearsal re-ran the autonomous enumeration at both speeds at gate level, functional and with SDF at 20.834 ns at typ, slow and fast, on the 8x4 netlist with the firmware of `77c3936` ([record](../evidence/8x4-release-candidate-20261115/rt10s5-pre/gl-sdf-counts.txt)), and the release run of the shipping commit `2c97c15` ran them again with the current 254-word firmware, the same way ([records](../evidence/8x4-release-20261116/README.md)); the KV260 rerun is still open |
| `usb_enum_ep1` (**1 core**, line unit, v0.3) | `usb_enum` plus a vendor **interrupt IN endpoint 1** reporting two bytes of pin state; fits core 0's bank with v0.3's table read, CMPW, `jmp !t` and `flag tog` ([docs/usb-enumeration.md](usb-enumeration.md)) | 256 of 256 words; a retry after a lost ACK resends the first report, with its toggle, until the host ACKs it; exactly 48 MHz | model at both speeds (`test_usb_enum_ep1`, `test_usb_config_reject`); RTL simulation at both speeds, in both core geometries (`test_usb_autonomous_ep1_fs`, `test_usb_autonomous_ep1_ls`). Gate level: the release run's functional suite (2026-11-16) ran the earlier version, which sampled the pins again on each retry, at full speed only. Not run on the KV260 |
| `eth10_rx` (core 0) | **10BASE-T RX** through the line unit: Manchester clock recovery, frames with preamble/SFD to the host (24 bits per FIFO word + a bit-count trailer) | 802.3's ±13.5 ns edge jitter at 50 MHz (see below; the release clock is 48 MHz; 50 MHz closes STA at the typical and fast corners, not the slow one) | RTL: 64/128/1518-byte frames, jitter, quad-SPI draining, overflow/recovery; model: TX→RX and external sender; KV260: generator frames (sync and 45.93 MHz clock) and from eth10_tx |
| `eth10_tx` | **10BASE-T TX** at 40 MHz (4 clocks per bit): Manchester on a TD+/TD− pair, preamble/SFD in-core, TP_IDL, 16 ms link pulses | up to 1518-byte frames (64 bytes fit the FIFOs; longer ones stream through the host port) | RTL (64-byte frame, FCS decoded); streaming bound and link pulses on the model; KV260 at 50 MHz (CLKDIV 1.25), sampled every clock |
| `eth10_tx_cs` | `eth10_tx` plus **carrier sense**: holds a frame until RXP has been quiet for 96 bit times, decided on the core, so the chip doesn't transmit into an arriving frame ([docs/eth10-network.md](eth10-network.md)) | half duplex, no collision handling | model; RTL; gate level (fo6, functional) |
| `eth10_tx_fcs` (v0.3) | `eth10_tx` with the **802.3 FCS appended in the engine** by the 32-bit CRC tap: the host gives DA to payload | 40 MHz at CLKDIV 1 or 50 MHz at CLKDIV 1.25 | model (the wire equals `eth10_tx`'s with the host's FCS); RTL with `eth10_rx_fcs`, core 1 to core 0 over virtual pins at 50 MHz (`test_eth10_fcs_in_engine_loopback`); the 3-core rehearsal netlist, functional |
| `eth10_rx_fcs` (core 0, v0.3) | `eth10_rx` that finds the SFD itself, queues DA to FCS and reports **FCS good or bad** in the trailer, checked in the engine by the 32-bit CRC tap | needs 50 MHz (at 40 MHz the preamble could fill the queue), which the candidate closes at the typical and fast corners only | model (external sender with jitter and frequency offset, good frames and one-bit flips; core 1 as sender); RTL and the 3-core netlist as `eth10_tx_fcs` |
| `eth10_48_tx`, `eth10_48_tx_fcs` (any core, no line unit) | **10BASE-T TX at 48 MHz in firmware** ([docs/eth10-48.md](eth10-48.md)): Manchester with half bits of 2 or 3 clocks (24 clocks per five bits), TP_IDL, link pulses. `eth10_48_tx` (66 words) takes preamble, SFD and FCS from the host; `eth10_48_tx_fcs` (180 words) makes preamble and SFD itself and appends the FCS from the 32-bit CRC tap | exactly 48 MHz, CLKDIV 1; every edge within ±8.33 ns of its ideal time, so the schedule alone is outside the ±11 ns transmit-jitter figure a conformance test applies (arithmetic, with no driver or cable in it); stalls mid-bit if its FIFO runs dry | model; RTL simulation (`test_tx_schedule_rtl`; `eth10_48_tx_fcs` also in `test_loopback_rtl` and, beside full-speed `usb_enum`, in `test_usb_and_ethernet_rtl`). No gate-level or FPGA run |
| `eth10_48_rx` (any core, no line unit) | **10BASE-T RX at 48 MHz in firmware**: re-timed on every mid-bit edge, any frame length, FCS checked in the engine by the 32-bit CRC tap; `eth10_rx_fcs`'s record format with the data words complemented (`pe.eth48.decode_records`) | exactly 48 MHz; every frame only up to ±6 ns of edge jitter, where 802.3 asks a receiver for ±13.5 ns (0 of 30 frames at ±13.5 ns on the model); needs a comparator in front of its pin, which is unbuilt; no buffer but the 8-word RX FIFO | model (cores 0, 1 and 2; 64 to 1518 bytes at ±100 ppm; the jitter sweep, fixed seeds); RTL simulation (`test_loopback_rtl` from core 2 over virtual pins; `test_usb_and_ethernet_rtl` from ui0 with ±5 ns jitter, beside full-speed `usb_enum`). No gate-level or FPGA run |
| `eth10_48_echo_rx` + `eth10_48_echo_tx` (2 cores, no line unit) | **10BASE-T request and reply at 48 MHz with no host**: receive of one 64-byte frame type with the sampling phase chosen from the preamble, then a fixed 64-byte reply carrying one field of the request, FCS from the CRC tap | one request format, 64-byte frames only (nothing re-times the samples after the preamble); every request answered at ±4 ns of edge jitter, 12 of 36 at 802.3's ±13.5 ns; 256 and 246 words | model only (`test_eth10_48_echo.py`) |
| `pps_capture` | **pulse timestamps**: a free-running 48-bit count of chip clocks stamped at each edge of one input; `pe.pps` reports interval and drift against the chip's own clock ([docs/pps-capture.md](pps-capture.md)) | no UTC, local clock only; 3 ticks in 65536 are blind, and the record says so; the FIFO holds 4 edges between host reads | model; RTL (70000-clock train, one 1 s interval) |
| `eth10_match` | **10BASE-T cut-through match**: EtherType, then a 16-bit field against a threshold; a pin rises 200-220 ns at 50 MHz (250-275 ns at 40 MHz) after the field's last mid-bit edge, about 38 us before a 64-byte frame ends ([docs/eth10-cut-through.md](eth10-cut-through.md)) | decides before the FCS; one field, one threshold | model; KV260 (generator frames) |
| `eth10_reply` (**1 core**, line unit) | **10BASE-T match, then answer** with no host: `eth10_match`'s compare, then after the frame and 96 quiet bit times a fixed 64-byte reply frame (built into the program, FCS computed on the PC) through the line unit; the first edge comes 0-1 clock after the 96-bit gap from the far end's last edge ([docs/eth10-reaction.md](eth10-reaction.md)) | fixed reply; no link pulses; no collision handling; it decides before the FCS, so a corrupted frame can be answered | model; RTL |
| `can_tx`, `can_rx` | CAN 2.0A: stuffing, CRC15 via the CRC tap, arbitration, ACK; RX edge resync, stuff errors detected (error flag sent); RX confirms the SOF at its sample point (an idle-bus glitch is ignored) | frames, not a full controller (no error counters or bus-off, no form check) | model, incl. a TX→RX link between the two cores; sigrok `can`. The SOF confirmation, added by `fault-fixes`, is verified on the model only; the KV260 runs (both cores on a wired-AND line; generator frames and pre-timed nodes) used `can_rx` from before it, not rerun there since |
| `swd_probe` | ARM SWD engine: request parity, ACK, DPIDR, AP/DP access ([swd-probe/README.md](swd-probe/README.md)) | | model, 50 MHz RTL, GL & slow SDF |
| `jtag` | IEEE 1149.1 shift engine (IDCODE via Shift-DR) | | model; KV260 (pre-timed TAP: IDCODE, BYPASS); sigrok `jtag` |
| `onewire` | 1-Wire master: reset/presence via WAIT timeout, READ ROM | | model; KV260 (pre-timed slave); sigrok `onewire_network` |
| `ps2_device` | PS/2 device, odd parity from the CRC tap | | model; KV260 (incl. a host inhibit before a frame) |
| `ws2812` | NeoPixel driver, datasheet timing windows | | model; KV260 |
| `i2c_sniff` | passive I2C monitor (START/STOP/bytes), beside the master on the other core | | model; KV260 (generator bus at 0.1-1 MHz; beside i2c_master) |
| `la_capture` + `i2c_device` (2 cores) | **reverse engineering** ([docs/reverse-engineering.md](reverse-engineering.md)): an 8-channel logic analyzer (timestamped change records; `pe.la` makes a VCD, an I2C transcript and the device's register image), then an I2C target at the decoded address whose registers are host software: a clone of the captured EEPROM, or a man in the middle | capture (v2, WAIT kind 7): timestamps to the tick, a record per ≥ 7 ticks, sustained rate bounded by the host's draining (1-bit SPI at 25 MHz: 625 k edges/s; quad, 32-word bursts: 5.6 M); device: every read byte is a host round trip under clock stretching | RTL: capture → decode → clone → man in the middle through the SPI port, rate sweep; capture timing and device response on the model; KV260 (capture and `i2c_device`) |
| `dmx512_tx` (post-freeze) | **DMX512** (E1.11) lighting: BREAK 176 us, MAB 12 us, up to 513 slots at 250 kbit/s streamed from the FIFO, short packets padded to the 1204 us minimum | transmit only; the host refreshes within 1 s | RTL (timing at 50 MHz: every edge on the 4 us grid; full universes); GL (with SDF typ: BREAK 0.17 ns short of the exact 176 us asserted); sigrok `dmx512`; KV260 |
| `lin_commander` + `lin_responder` (post-freeze, 2 cores) | **LIN** 2.x: break/sync/PID (parity computed in firmware), publish or subscribe, classic/enhanced checksums; the responder measures the bit rate on every sync field | no schedule table, sleep or bit-error check | RTL (both on one bus), GL; model: commander +-10 %, responder clock +-14 %, response within 0.44 % of the commander; sigrok `lin`; KV260 |
| `nec_tx` + `nec_rx` (post-freeze) | **NEC infrared**: 38 kHz carrier generated in firmware, frames/extended/repeat codes 108 ms apart; receiver decodes a receiver module's output | NEC only | RTL (TX -> receiver-module model -> RX), GL; model: +-10 % senders, +-200 us burst distortion; sigrok `ir_nec` on the carrier and the module output; KV260 |
| `i2s_tx` (post-freeze) | **I2S** 16-bit stereo; on underrun the clocks keep running and the frame is silence | transmit only, no MCLK | RTL, GL; sigrok `i2s`; KV260 |
| `wiegand_tx` + `wiegand_rx` (post-freeze) | **Wiegand** card-reader interface: parity computed (TX) and checked (RX, 26/34-bit) with the CRC tap; RX catches both lines with one WAIT | TX <= 32 data bits | RTL (TX -> RX), GL (with SDF typ: pulses 0.05-0.08 ns short of the exact 50 us asserted); model: 20-100 us pulses, 0.2-5 ms intervals, glitches; sigrok `wiegand`; KV260 |
| `dshot600`, `dshot_bidir` (post-freeze) | **DShot600** ESC protocol, checksum in firmware, last value repeated; **bidirectional**: the ESC's GCR telemetry received on the same wire at 750 kbit/s, every edge timed | telemetry GCR decoded by the host | RTL, GL; model: edges exact at 48 MHz, +-1 clock at 50 MHz; telemetry with ESC clock +-15 %; sigrok `pwm` (no DShot decoder exists); KV260 |
| `dali_ctrl` (post-freeze, round 2) | **DALI** (IEC 62386) controller: Manchester forward frames, backward frames decoded against the standard's timing tables, collisions flagged | controller only | RTL, GL; sigrok `dali`; KV260 |
| `modbus_rtu` (post-freeze, round 2) | **Modbus RTU** client: CRC-16 through the CRC tap, even/odd parity, 3.5-character framing, RS-485 driver enable | client only | RTL, GL; sigrok `modbus`; KV260 |
| `midi_rx`, `midi_tx` (post-freeze, round 2) | **MIDI**: parser with running status and real-time bytes anywhere; transmitter with running status | a full port uses both cores | RTL, GL; sigrok `midi`; KV260 |
| `quad_enc` (post-freeze, round 2) | **quadrature encoder** counter, 20 words | exact to a step every 14 (forward) / 15 (back) clocks; faster steps flagged | RTL, GL; sigrok `graycode`; KV260 |
| `cec` (post-freeze, round 3) | **HDMI-CEC**: open-drain multi-master, arbitration loss turns the sender into a listener within the bit, ACKs | one logical address; host resubmits | RTL, GL; sigrok `cec`; KV260 |
| `iso7816` + `iso7816_clk` (post-freeze, round 3, 2 cores) | **ISO 7816-3 T=0** reader: ATR conventions, parity, error signalling and repetition both ways; card clock on the second core | no PPS/T=1; WT fixed by define | RTL, GL; sigrok `uart`; KV260 |
| `smbus_host` (post-freeze, round 3) | **SMBus** host, all protocols, PEC (CRC-8) over sent and received bytes, 25 ms clock-low timeout | host side only | RTL, GL; sigrok `i2c` + PEC; KV260 |
| `rc5_tx`, `rc5_rx` (post-freeze, round 3) | **RC-5** infrared: 36 kHz carrier under bi-phase, toggle bit; receiver tolerates a remote ±10 % | no RC-6 | RTL, GL; sigrok `ir_rc5`; KV260 |
| `mdio_master` + `mdio_phy` (bench, 2 cores) | **MDIO** (IEEE 802.3 Clause 22): read and write frames, 32-bit preamble, MDIO released and handed back at the turnaround; a PHY stand-in with 32 registers in a jump table, 3 of them live ([docs/bench-firmware.md](bench-firmware.md)) | MDC exactly 400 ns at 50 MHz, no margin to the minimum; the stand-in needs more than 40 ns of STA hold (802.3: 10) and MDC >= 360 ns, and an abandoned frame costs the next one; not a PHY, no line side | RTL (no bus contention, both firmwares on one wire); model: PHY delay 0-340 ns, 200 random frames; sigrok `mdio` |
| `i2c_device` + `pe.qsfpdev` (bench) | **QSFP-style stand-in**, not a compliant module: an SFF-8636-style map with page select: identifier, vendor name, temperature, supply, thresholds, check codes ([docs/bench-firmware.md](bench-firmware.md)) | listed fields only, the rest read 0; no module pins; SCL held for the host's latency + 23 clocks | RTL through the SPI port; model: roll-over, unsupported pages, 500 us hold limit; sigrok `i2c` |
| `smbus_host` + `pe.pmbus` (bench) | **PMBus** reads with PEC: temperature and voltage, LINEAR11 and LINEAR16 decoded exactly; a value that fails its PEC is refused ([docs/bench-firmware.md](bench-firmware.md)) | reads only; no PAGE, no DIRECT format | RTL; model: all 24 single-bit flips rejected, all 65536 LINEAR11 words; sigrok `i2c` + PEC |

Under injected wire faults six of these programs were swept on the model, and
six failures were found and four fixed ([docs/fault-testing.md](fault-testing.md)).
Two protocols added by an agent not prepared for them, `hd44780_4bit` and
`ata_pio`, are in [docs/blind-test.md](blind-test.md) (model and RTL
simulation).

10BASE-T RX (`eth10_rx`, with the line unit) decodes frames from an external
sender with 802.3's ±13.5 ns of edge jitter at 50 MHz (the release clock is 48 MHz; 50 MHz closes STA at the typical and fast corners, not the slow one) and ±200 ppm, including
the worst case where every edge sits at ±13.5 ns (`test_eth10`, three seeds
each; a one-off model sweep when the loop was added, commit 19707ef, gave
30/30 frames at ±15 ns and 9/30 at ±18 ns, and is not a regression test).
The unit samples the RX pin at both clock edges and tracks the sender's
phase with a digital loop (docs/isa.md §4.7).
The first version measured each edge against the previous one at one sample
per clock and managed ±5 ns.

### Additional firmware and host workflows

These optional workloads use the existing RTL. Each guide supplies its loading
contract, pin/flag allocation and reproduction commands. Choose a complete
workload before loading; the resource allocations are not interchangeable.
Evidence below applies to the named cases and configurations.

| Workload | Use | Evidence and limits |
|---|---|---|
| [Packed SPI and one-shot preload](spi-packed-host.md) | Pack FIFO words; preload a 1–32-byte mode-0 transfer, then drain and rearm through the host | Model tests and documented serialized-host RTL cases; KV260 (all four modes, queued and host-fed messages); one-shot mode is core 0 only; demo-board helpers in `bringup.py`, model-tested only |
| [Declared UART capture](uart-capture-host.md) | Capture 1–32 bytes with framing status and a partial final word | Model tests and a serialized-host RTL regression with paid drain/rearm; KV260 (lengths, ±3 % baud, framing errors, two cores at once). The KV260 and gate-level runs used the images from before the start-bit check of 2026-11-26; the current `uart_rx_capture`, `uart_rx_capture_peer` and `uart_rx_packed`, which drop a low pulse shorter than half a bit, are verified on the model and in RTL simulation only (`test_uart_false_start.py`, `test_uart_capture_false_starts`). Length must be known before arming; `bringup.uart_capture()` for the demo board, model-tested only |
| [USB plus UART peer capture](usb-uart-coexist.md) | Enumerate on core 0 while core 1 captures UART to its host FIFO | Two finite model cases; this mode does not forward the captured bytes through USB |
| [One-byte USB/UART mailbox](usb-uart-byte.md) | Return one retained UART byte through a vendor USB EP0 request | Finite low-speed model test; one pins-only scenario also RTL-tested (5 frames with a bad STOP, retry, STALL when empty), identical to the model; READY admits each frame and the USB host supplies polling/ACK service; `bringup.usb_uart()` loads it from the demo board with RX on uio6, model-tested only |
| [Four-byte USB/UART mailbox](usb-uart-batch4.md) | Retain four UART bytes through USB retries before admitting the next group | Finite low-speed model test with a measured publication deadline; UART pauses until ACK, sustained forwarding unmeasured |
| [Overlapping UART/USB reports](usb-uart-overlap4.md) | Receive the next four UART bytes while USB retains the current report | Model: 109,050–121,059 baud at every START phase; 115,200-baud line rate kept when the host releases each report within 346 µs of its last STOP (tested over 12–26 reports); slower hosts throttle via READY without loss. RTL-tested on one pins-only scenario (6 reports, bad STOP, READY holds, retry, STALL when empty), identical to the model clock for clock; `bringup.usb_uart()` loads it from the demo board with RX on uio6, model-tested only |
| [Sparse UART/USB reports](usb-uart-envelope3.md) | Send 1–3 UART bytes per four-byte report, sealing partial groups after an idle timer | Finite model scenario; RTL-tested on one pins-only scenario (4 reports incl. timer-sealed partials, bad STOP, READY hold, retry, STALL when empty), identical to the model clock for clock; `bringup.usb_uart()` loads it from the demo board with RX on uio6, model-tested only |

The [current Lean guide](lean-verification.md) documents manual proofs and
finite comparisons against actual RTL, including normally fetched pin ownership,
RX autopush and UART IN1/partial PUSH. Each check names its assumptions and scope;
these results do not establish universal equivalence of the whole chip.

## 5. Gate level

The hardened netlist (`final/nl`, as Tiny Tapeout's CI uses for IHP) must run the
top-level cocotb suites (`test.py`, `test_pio.py`, `test_eth_service.py`) with
the PDK cell and SRAM models (`flow/gl_test.sh <run>`, fresh build and result
directories per run). The models are functional and no SDF is annotated, so
this checks the mapped logic, not delays; timing is STA's job. Besides
setup/hold, every STA corner reports the SCK↔clk crossings against their
one-period bound and the clock-gating, pulse-width and recovery/removal checks
(`src/timing_checks.tcl`).

**Formal equivalence** (`formal/equiv/equiv_check.sh <run>`,
[equivalence.md](equivalence.md)). Gate-level simulation covers only what the
tests exercise; this covers every input and state. The final netlist,
with the PDK's cell models, is proved equivalent to the RTL as synthesised.
All 1647 flops, 1024 latches, 54 clock gates and both SRAMs correspond one to
one with the RTL's: by name, by simulation-proposed pairs (each proved), or,
for the host port's `phase`, through its logged one-hot re-encoding. Each
flop's next state, clock and reset, the inputs of each latch, clock gate and
SRAM, and the outputs are proved equal: 7429 points, by ABC `&cec` and by
yosys `equiv_simple`. Six RTL flops with no netlist flop are proved
unobservable. Run fo6 and t48ba both pass, and five planted netlist bugs are
each caught. It is zero-delay and functional: timing stays with STA and SDF
simulation. The latch, clock-gate and SRAM cells are the same black boxes on
both sides.

**With delays** (`flow/gl_sdf_test.sh <run>`): the same netlist back-annotated
with the run's extracted SDF (Icarus; `flow/sdf_prep.py` works around its SDF
reader), five top-level tests at typ, slow and fast at 50 MHz must pass, and
`test_fetch_to_pin` at slow/100 MHz must fail, which shows the delays are in
effect. Run fo6 passes all of it (release receipts,
[release-evidence.md](release-evidence.md)). Historically g4 and v2c passed
the older set (typ/50 MHz, slow/43.5 MHz, control at slow/80 MHz). This checks that the exercised
transitions meet the clock with real cell, wire, clock-tree and SRAM delays.
It does not check setup/hold windows (Icarus has no timing checks), and it
covers only the paths the tests sensitize. g4's slow corner also passes the
five tests at 50 MHz, although STA says −2.88 ns, because no test reaches
STA's worst path. Details and limits:
[physical.md](physical.md#timing-annotated-gate-level-sdf).

The v2 features have their own set (`flow/gl_sdf_test.sh <run> v2`): the
fast SPI master with MISO in `SYNC_BYPASS` (test_spi_master_fast), WAIT kind 7
at 1-tick resolution (test_la_capture_ticks, new: decoded edges and pulses
must equal the cycle model's), CALL/RET (test_call_ret, new: side-set edges,
pushed links and registers must equal the model's) at 20 ns, and the
full-speed USB device with the half-cycle NRZI sample point
(test_usb_fs_device) at 48 MHz (20.834 ns), each at typ, slow and fast. Run
fo6 passes all of it (test_usb_fs_device with `usb_fs_dev` before the got_in
guard of 2026-11-04; not re-run on fo6's netlist with it; the 3-core release
run ran the current one with SDF at each corner), and the release adds the autonomous USB enumeration
tests (low and full speed) with SDF at all three corners (receipts for
software `5457d8e`, with the 246-word `usb_enum` before `fault-fixes`; the
current 254-word one ran at gate level, functional and with SDF at each
corner, in the 3-core release run of 2026-11-16). Historically v2c
passed the older version of this set (typ 20 ns, slow 23 ns, and full-speed
USB at slow/48 MHz, which its STA didn't meet). `v2long` runs the full-length
test_la_capture_rate and test_reverse_engineering (v2c: pass at typ and slow, ~50 minutes each). Under SDF the
external uio devices drive 4 ns after the clock edge, STA's input delay:
driven at the edge, a pad synchronizer whose clock arrives 0.85 ns late
took the value a clock early, which first failed test_spi_master_fast's
negative check (a testbench race, not the chip; physical.md has the
numbers). Kind 7 on fractional dividers, restarts mid-WAIT or mid-CALL, and
the bypass on other pins stay with RTL lockstep, which can't run on the
netlist.

## v2 regression (2026-10-05, RTL not yet hardened)

On branch `v2` with the RTL as committed (kind 7's reference on bits [15:14]):

* model suite: 251 passed;
* top-level cocotb: `test.py` 20/20, `test_pio.py` 2/2, `test_eth_service.py` 2/2;
* lockstep, the submission configuration of that time (`LOCKSTEP_SEEDS=60`, 2 cores, 2 SRAM banks,
  8-deep FIFOs): 6/6, every coverage goal reached; 4-core flop build
  (`LOCKSTEP_GOALS=core`, 60 seeds × 1000 cycles): 6/6; plus 400 seeds × 1000
  cycles in four other seed windows (tapeout) and 200 in two (4-core), all
  passing. Two earlier windows found the two golden-model bugs in the table
  below; the regression's own windows had not reached them;
* formal: all seven jobs pass (fifos 4/8 + cover, hostport + cover, core, line);
* mutation runner: 34 of 34 mutants killed (17 of them new for the v2 features).

Gate level and STA: run v2c's netlist passes all 24 top-level tests (functional
GL) and signoff STA at every corner ([physical.md](physical.md)). The historical
6x4 candidate, run fo6, passes 29/29 and meets 50 MHz at every corner (§5);
the 3-core 8x4 release candidate is in
[physical.md](physical.md#the-3-core-release-candidate-2026-11-15).

## Bugs found by this flow (selection)

| Where | Bug | Caught by |
|-------|-----|-----------|
| assembler | `nop` encoded with the pre-32-bit field layout (`mov r0, ~r0`) | firmware test on the model (USB RX bit count off) |
| USB RX firmware | edge missed after a mid-cell decision with a 1.5 %-fast host | ±ppm model test; fixed by moving the decision point |
| USB RX firmware | response flags raised after the (possibly blocking) FIFO push | trace review; flags now precede pushes |
| test harness | EEPROM model lost bus updates (cocotb deferred writes) | I2C test; drivers now shadowed in Python |
| flow | LibreLane passes `-threads None` to OpenROAD | investigation of slow runs |
| USB RX firmware | autopushed words of skipped packets (our own IN responses) leaked into the FIFO | enumeration test (host software desync) |
| USB RX firmware | a 12-byte packet plus its token overflowed the 4-word FIFO | enumeration test; now only DATA payloads are pushed, without SYNC/PID |
| golden model | FIFO join: the TXF→RXF move used the join bit after a same-cycle host SHIFTCTRL write (the RTL uses the old value, as §5 says) | lockstep (random FJOIN_TX), first seed with a mid-run SHIFTCTRL write |
| RTL timing | a CTRL write decoded `restart` combinationally, putting the host address decode in front of every core's execute stage (−7.6 ns at the slow corner) | post-route STA path review; CTRL is now registered (lockstep confirms the model and RTL agree on the new timing; an unregistered-CTRL model mutant fails at once) |
| test harness | gate-level test used the powered netlist and connected VPWR/VGND; TT simulates `final/nl` for IHP and the cell models need `sg13cmos5l_udp.v` | first GL run |
| test harness | driver test traced only `ModelHost.step`, missing the clocks of the host's own bus cycles (a 1-tick gap breaks Manchester decoding) | 10BASE-T driver test; trace now hooks `Chip.step` |
| UART RX firmware | back-to-back bytes: the program returned to its start-bit edge WAIT exactly at the end of the stop bit, and with a fractional divider the next start edge could fall on that tick and be missed; also too little margin for a 3 %-fast sender | the board bring-up loopback (driver on the model); now a level WAIT, the byte pushed during the stop bit, and test_uart (±3 %, back to back) |
| USB RX firmware (two-core) | the device's own ACK of SETUP/OUT data, heard by the RX core, set F_GOTACK; host software fast enough to stage the first IN chunk before that ACK ended saw the chunk as acknowledged, and a lost host ACK skipped a chunk | concurrent RTL service test, once the service loop got faster; the TX core now sets F_SENT when it sends DATA and only an ACK after it counts |
| golden model (v2) | the line unit's falling-edge RX sample was chosen with a `SYNC_BYPASS` value written in the same cycle (the RTL uses it from the next cycle) | lockstep, a seed window outside the regression's (`LOCKSTEP_SEED0=5000`): Manchester phase off by one sample after a mid-frame bypass write |
| golden model | the stuffing run bit was "none" at a frame start where the RTL keeps the last bit and clears a valid flag; switching STUFF_ONES off mid-frame crashed the model | lockstep, seed window 9000 (TypeError); run bits and flags are now compared every cycle |
| MicroPython driver (v2) | its image check ignored CALL (opcode 13), so a CALL out of the core's bank loaded and faulted at run time | review; `test_board_load_validates_before_any_bus_write` has a CALL case and a mutant |
| WS2812 firmware | a 0 bit was 2 ticks high, not the header's 3: 240-260 ns at 50 MHz, outside WS2812B's T0H window | the KV260 run script's model pass at 50 MHz, before the board; `test_ws2812_bit_timing_is_the_documented_one` |
| CAN RX firmware | a stuff bit after a CRC ending in five equal bits was not skipped, so the ACK came a bit early (about one random frame in 31; the model tests' frames avoided it) | the KV260 run script's model pass on a generator frame, before the board; three tests in `test_can.py` |
| assembler | `/` truncated each half of a split delay, so bidirectional DShot ran a clock short per level at 50 MHz | the KV260 board (pins captured by `la_capture`), then the cycle model; `/` is now integer division |

### Additional firmware in the RTL regression

The test workflow runs `test_blind`, `test_rmii_rtl`, `test_eth_stack_rtl`
and `test_eth_reply_rtl` on the 3-core SRAM build. Each module gets a separate
results file and `check_results.py` requires every declared case to pass.
These were previously manual suites. This is functional simulation through
the host port and pins; sigrok checks still require a separate installation.
