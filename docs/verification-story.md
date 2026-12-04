# Verification story

Wirelingo was built by one person with no chip-design background, using AI
agents. So every result needs a check that does not rest on an agent's word. This
page lists the claims, how each is checked, how far the evidence goes, and what
the checks caught. It is a summary of [verification.md](verification.md),
[review.md](review.md) and [claims-audit.md](claims-audit.md).

First written on 2026-11-02 at `af2c097`; rows have been updated since as
they say, last on 2026-11-17. Nothing has been fabricated. FPGA runs are the
v0.2 two-core RTL in FPGA fabric (the 3-core v0.3 RTL that ships has one board
smoke run, 2026-11-10, before the CRC retime), not silicon.

**Evidence levels:** model, RTL simulation, formal, gate level (GL), gate level
with delays (SDF), RTL in FPGA fabric, silicon.

## Claims

| Claim | How it is checked | Evidence level | Limit |
|---|---|---|---|
| RTL matches the spec's model every cycle | Random programs, pins and host traffic on both; state compared every cycle; coverage goals required | RTL simulation | Finite traces. Same agents wrote both. Covers `pe_chip`, not the SPI port ([verification.md](verification.md) §2) |
| FIFOs are correct, including the join | k-induction against reference queues, depths 4 and 8 | Formal | One block. Says nothing about latch timing |
| Host port does the right thing | k-induction against a pin-level reference; 8 of 8 planted bugs killed ([formal-hostport.md](formal-hostport.md)) | Formal | Inside the host timing contract. No metastability or pad timing |
| Core and line unit stay in bounds | Safety invariants with free inputs | Formal | Safety only. Not functional equivalence |
| Tests catch bugs | 34 of 34 mutants killed in the run recorded 2026-10-05, the v2 code at 2 cores ([verification.md](verification.md)) | Mutation: model, RTL, firmware, assembler | Recorded count, not rerun for this page. `test/mutants.py` now defines 419 mutants (87 judged by 3-core tests: the 63 3-core lockstep entries and the 24 top-level entries), run by CI's `mutants` job, which on GitHub killed 367 of 367 at `2c97c15`, `bc8882b` and `00cd1c6`, before 52 more were added (four for I2C timing, 32 in the line unit and host port on 2026-11-26, and 16 substantive 3-core RTL/I2C mutants on 2026-12-02) ([records](../evidence/8x4-release-20261116/README.md)). The list is finite: see the first catch below |
| Netlist equals RTL | The 3-core release build: 10754 of 10754 points, 9 planted bugs caught ([physical.md](physical.md#the-3-core-release-candidate-2026-11-15)); fo6: 7429 points proved by two engines, 5 planted bugs caught ([equivalence.md](equivalence.md)) | Formal, on each netlist | Zero delay. Cell insides are not checked |
| fo6's netlist runs the tests | 29 of 29 top-level tests; SDF subsets at three corners, with an overclocked control that must fail (the 3-core release build, in its rehearsal and in the release run: 34 of 34, [release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate)) | GL, SDF | SDF covers exercised paths. Icarus has no setup or hold checks. On fo6's netlist, the two top-level tests `fault-fixes` added, and its firmware, were not run at gate level, nor `usb_fs_dev` / `usb_ls_dev` with the got_in guard, nor `usb_ls_tx` with its SETUP flush and guard (branch `usb-ls-restage`); on the 3-core release netlist the release run of 2026-11-16 ran all of them with the shipping firmware, apart from `can_rx`, which has no gate-level test |
| fo6: 50 MHz at all three corners; DRC, LVS and antenna clean (archived 2026-11-16 3-core build `2c97c15`: 48 MHz at every corner, 50 MHz typ/fast only; current `ttihp27a` release `158eb9d`: 50.0 MHz at all three corners, `+0.0687 ns` slow setup, `+0.0757 ns` fast hold at 0.25 ns) | STA and `flow/release_check.py`, no waiver ([release-evidence.md](release-evidence.md), [ttihp27a records](../evidence/8x4-release-ttihp27a/README.md)) | Signoff on each routed layout | Models, not silicon. Earlier fo6 had thin margins at 50 MHz (`+0.010 ns` slow setup, `0.095 ns` fast hold); current `ttihp27a` `158eb9d` closes 50 MHz slow (`+0.0687 ns`) and 48 MHz slow (`+0.9007 ns`) |
| USB works against a real host | Linux enumerated and configured it: 32 of 32 attaches, 66,000 of 66,000 descriptor reads (`GET_DESCRIPTOR` control transfers), 188 of 188 resets ([results](../fpga/kv260/README.md#result-against-linux-low-speed-2026-10-30)) | RTL in FPGA fabric | One host and hub, no scope, 3.3 V FPGA pins. Run with `usb_enum` before `fault-fixes`; the current 254-word one has not run there and needs a rerun before this applies to it |
| Data moves over full-speed USB | 350 of 350 round trips equal, over 2 MB, at 17.6 kB/s | RTL in FPGA fabric | Rate is the Python loop's. 5 of 116 attaches stall, cause not proved. Run with `usb_fs_dev` before the got_in guard (141 words); the current 159-word one has not run there and needs a rerun before this applies to it |
| Firmware runs on hardware | Most firmware ran with results equal to the cycle model | v0.2 RTL in FPGA fabric | Far ends are our own models or replayed waveforms. Two-core USB and SWD did not run on FPGA (SWD is verified through 50 MHz slow-corner SDF in `docs/swd-probe/`). `uart_rx`, `i2c_master`, `can_rx` and `usb_enum` ran in their form before `fault-fixes`, `usb_ls_dev` / `usb_fs_dev` in theirs before the got_in guard, and `uart_rx_packed`, `uart_rx_capture` and `uart_rx_capture_peer` in theirs before the start-bit check of 2026-11-26; the changed firmware needs a rerun there |
| Quad host port moves 193 Mbit/s | At a 50 MHz clock (SCK = clk): 193 Mbit/s simulated; 193.6 Mbit/s measured on the FPGA (v0.2 RTL, and again in the v0.3 smoke run) | RTL simulation, RTL in FPGA fabric | No board or pad measurement |
| Protocols work on the wire | Pins-only device models; sigrok decoders where one exists | Model, RTL simulation | Digital only. No electrical compliance |
| Firmware survives wire faults | Seeded glitches, stuck lines, truncation, flips, stretch and jitter on six firmware: 576 cases, 0 needs-reset; 4 not `ok`, all second-frame (`i2c_master`, after the Standard-mode timing of 2026-11-19; 1 at the release); a bus reset at every clock of a full-speed control read ([fault-testing.md](fault-testing.md)) | Model; two of the fixes also as RTL tests (`test_uart_rx_glitch`, `test_i2c_master_bus_fault`), and those two at gate level in the 3-core release run of 2026-11-16 (`i2c_master` in its release version) | A sample, one fault per case. The seeded cases are model only; nothing here ran on the FPGA |
| 14 protocols added with the RTL frozen | Timing checker, pins-only models, sigrok, 16 RTL tests ([post-freeze-protocols.md](post-freeze-protocols.md)) | RTL simulation, GL, SDF at typical, FPGA | SDF at typical 16/16. Slow and fast 16/16 each in supplementary single-case runs of 2026-11-02 (`1e3d0ed`, on `improve-2026-11`, not `main`), outside the release gate, with no verifier report. Two exact assertions got a 1 ns tolerance (`dfdaa27`) |
| 10BASE-T receive meets 802.3's ±13.5 ns edge jitter, at 50 MHz | `test_eth10`, three seeds each; RTL frames with jitter (`test_eth10_rx_jitter`), both at 50 MHz | Model, RTL simulation | 50 MHz closes STA on the 3-core release build at the typical and fast corners only; at 40 MHz, which closes at every corner by inference from the 48 MHz STA (not timed separately), ±12 ns in a one-off model sweep ([guide.md](guide.md#known-limits)). No real network. The receive circuit is unbuilt ([eth10-receiver.md](eth10-receiver.md)) |
| `eth10_match` raises a pin 10 to 11 clocks after a field | Model tests; 5 frames on the FPGA | Model, RTL in FPGA fabric | No RTL simulation. Pad and comparator delays unmeasured. Passed on the third fix ([report 009](../evidence/verifier/009-eth10-match-fix3.report.md)), see below |
| Compared with RP2040 PIO | Reference programs on a PIO model and the cycle model ([pio-comparison.md](pio-comparison.md)) | Model | Simulation only. PIO is faster and smaller |
| Learn unseen pulse-coded protocols by example (`pulse-teach`) | Core 0 `la_capture` captures an unknown request/reply pair; `pe.pulse_teach` compiles Core 1 firmware; verified across 26 trials (8 accepted, 18 rejected) for both default seed `20261126` and holdout seed `879826646236892377` ([docs/pulse-teach.md](pulse-teach.md)) | Model (Python + OCaml/jsoo), RTL, `ttihp27a` slow-corner SDF | Digital simulation at 48 MHz (`20.834 ns`); short sub-instruction glitches can fall between waits, and requests require a quiet gap (`328–528` ticks) |
| Post-freeze unseen framing rule (`BMC-8`) | Fresh-context AI agent authored 141-word 2-core transponder from spec + docs; evaluated against 12 positive + 8 negative suite incl. 50 µs IFG and 30 µs post-glitch recovery ([docs/cold-bmc8/README.md](cold-bmc8/README.md)) | Model, RTL, functional GL, `ttihp27a` slow-corner SDF | Role separation is team-attested (spec/oracle committed after implementation); agent had repo `test/`/`src/` available; 48 MHz digital simulation |
| The chip works | Nothing yet | None | Not fabricated |

## What the checks caught

Each item was written or approved by an agent, then caught by something else.

### Agent claims and process

| What went wrong | Caught by | Reference |
|---|---|---|
| **`eth10_match` had a timing number with no test behind it.** See below | Independent verifier agent, by mutation | [Report 000](../evidence/verifier/000-eth10-match.report.md); commit `af2c097` |
| **The fix then stated a new false number.** See below | The same verifier, on re-attack | [Report 001](../evidence/verifier/001-eth10-match-fix.report.md) |
| **The next fix added an "exact" check that could not fail.** See below | The same verifier, by mutation | [Report 004](../evidence/verifier/004-eth10-match-fix2.report.md) |
| A study's 71-clock host stall budget held for one host and phase only. The verdict's own host survives 59 | The same verifier | [Report 002](../evidence/verifier/002-rmii-study.report.md); branch `rmii-study` at `177af7b` |
| A network stack's 16 us and 24 us software budgets were measured on 300-byte frames and do not hold on long ones | The same verifier | [Report 003](../evidence/verifier/003-eth-stack.report.md); commit `3303b45` |
| A Hardcaml port's doc said all planted bugs were caught, while its `self_check.sh` exited 1. Its equality proof to `src/` held | The same verifier | [Report 006](../evidence/verifier/006-ocaml-port.report.md); commit `1815536` |
| An agent described the FPGA as running "exactly" and "at full speed" before measuring | A second review; then measured | [methodology.md](methodology.md#what-this-caught) |
| Codex's signoff gate demanded timing Tiny Tapeout does not require, so no run could pass | Claude reviewing the review | [methodology.md](methodology.md#what-this-caught) |
| Codex's reset fix was correct but congested routing | About a dozen place-and-route runs | [review.md](review.md) R3 |
| Signoff claims belonged to older RTL | Codex review; receipts now bind results to hashes | [review.md](review.md) R1 |
| A failed mutation command could count as a kill | Codex review | [review.md](review.md) V4 |
| 46 doc findings: 5 wrong, 6 overclaims, 21 stale, 12 unclear, 2 unsupported. "Two independent implementations" was one | Adversarial claims audit | [claims-audit.md](claims-audit.md), `5a33ae1` |
| A USB test ran at +4.2 % bit rate, and our helpers scaled with it | sigrok rejected the bus | [verification.md](verification.md#4-firmware-on-the-model-then-on-the-rtl) |
| A testbench race took a pad value a clock early under SDF | The negative check in `test_spi_master_fast` | [verification.md](verification.md#5-gate-level) |

### Design, firmware and tools

| What went wrong | Caught by | Reference |
|---|---|---|
| Three UART capture receivers (`uart_rx_capture`, `uart_rx_capture_peer`, `uart_rx_packed`) returned wrong bytes with no error flag after a short glitch on the idle line: they did not recheck the start bit | An independent audit by a second model (Codex), 2026-11-25; reproduced on the cycle model before the fix was ported | `test/test_uart_capture_host.py`; [uart-rx-timing.md](uart-rx-timing.md) |
| Two planted host-port bugs (the address not advancing after a committed word; a read committed a step early) were killed by no 3-core RTL simulation test, of 33 in `test.py` and 58 in nine other modules. The formal reference proof catches both; directed tests now do too | Adding 32 mutants to the line unit and host port (2026-11-26) | `test/test_hostport_edges.py`, `test/mutants.py` |
| Assembler `/` lost a clock per bit in bidirectional DShot at 50 MHz. Model and RTL ran the same wrong words | The KV260, reading pins with `la_capture` | `71a0af0`, `eae2e7a` |
| `ws2812` drove a 0 bit for 2 ticks, not 3 | Cycle-model pass of the FPGA run script | `52bfdcb` |
| `can_rx` missed a stuff bit after a CRC ending in five equal bits, about one frame in 30 | The same pass, on a generator frame | `c24ce2f` |
| Two-core USB firmware took its own ACK for the host's | Concurrent RTL service test | `696d10c` |
| Assembler encoded `nop` with an old field layout | Firmware test on the model | `5861f64` |
| Global reset during SPI left the host port mid-command | Codex review, reproduced as a test | [review.md](review.md) R3; `67fc62d`, `6e7a82b` |
| The timing constraints cut every SCK-to-clk path, so crossings were never timed | Codex review | [review.md](review.md) R2 |
| USB firmware accepted a DATA packet with a corrupt PID | Codex review | [review.md](review.md) R4 |
| A CTRL write put address decode ahead of every core: −7.6 ns at the slow corner | STA path review | `eb70fee` |
| The model used a host write one clock early in FIFO join | Lockstep, on a random mid-run write | [verification.md](verification.md#bugs-found-by-this-flow-selection) |
| Two more model bugs in the line unit | Lockstep, only in seed windows outside the regression's | `35a10e7`; [verification.md](verification.md#bugs-found-by-this-flow-selection) |
| A malformed ACK could advance a USB transfer | Later review | [review.md](review.md) follow-up |
| Wire faults: `uart_rx` took a glitch for a start bit, `i2c_master` read a stuck SDA as ACK, `can_rx` sent an error flag for an idle glitch, `usb_enum` missed a bus reset starting in an EOP or a turnaround (then could not be enumerated) | Seeded fault sweep and directed cases; the verifier extended the USB one to 10 ms resets | [fault-testing.md](fault-testing.md); [report 014](../evidence/verifier/014-faults-pulse.report.md); fixed on `fault-fixes`, model and RTL only |

### The `eth10_match` failure, in detail

On 2026-11-02 an independent verifier agent failed the `eth10_match` work.

* Commit `af2c097` claimed a reaction of 10.0-10.9 clocks, 201-218 ns.
* The only timing bound in the test was `max(ns) < 500`.
* The verifier added N `mov r1, r1` instructions before `pin HIT, hi`.
* At N = 9 the firmware reacted in 381-398 ns, about double the claim. All 5 tests
  still passed.
* The range itself was the spread of 8 frames. Over 600 frames it was 200-220 ns (at 50 MHz).
* The "38 us before the frame ends" claim had no assertion.
* Four limits were unstated: silent FIFO loss, threshold wrap, short preambles,
  and no jitter margin at 40 MHz.
* The match decisions themselves were right in every case at 50 MHz.

Reports are numbered by inbox item. Every item and report, FAILs included, is
in [evidence/verifier/](../evidence/verifier/README.md), verbatim apart from
the listed redactions.

**Status of the fixes: passed at `86abad7`, on the third fix.** All of them are
on `main` now (`86abad7` is an ancestor of the release build's commits).

| Commits | Review | Result |
|---|---|---|
| `95ee2bc`, `8ae633f` | [Report 001](../evidence/verifier/001-eth10-match-fix.report.md) | FAIL. All nine findings were addressed, and delay mutations of N ≥ 1 fail at both clocks. But the new range of 38.2-38.6 us was false for frames ending in a 0 bit: 38.184-38.204 us at 50 MHz. The same fault again: a sample's range stated as a bound |
| `84e853c` | [Report 004](../evidence/verifier/004-eth10-match-fix2.report.md) | FAIL. The new "exact" assertion cancelled the rise time out of its own equation, so it passed with the pin 2 us late (N = 100). The doc's ranges held, because the reaction tests guard them |
| `86abad7` | [Report 009](../evidence/verifier/009-eth10-match-fix3.report.md) | PASS. The rise is bounded directly against the sender's geometry; delay mutations N = 1, 3 and 100 fail, the unmodified firmware passes. The verifier counts the fixes for reports [000](../evidence/verifier/000-eth10-match.report.md), [001](../evidence/verifier/001-eth10-match-fix.report.md) and [004](../evidence/verifier/004-eth10-match-fix2.report.md) complete at this commit |

The `eth10_match` numbers on `main` are the ones [report 009](../evidence/verifier/009-eth10-match-fix3.report.md) passed.

## How an agent's claim gets checked

1. The builder commits on a branch and files the commit, its base and numbered
   claims.
2. A separate verifier agent takes it in its own checkout. It is told to assume
   the claims are wrong. It reads code, tests and docs, not the builder's reasoning.
3. It checks each claim against the diff.
4. It reruns the tests itself. A stated pass count is not evidence.
5. It attacks. It breaks the firmware or the input in a throwaway copy, and a test
   must fail. It checks timing numbers against the ISA, and looks for overclaiming.
6. It writes a report whose first line is `VERDICT: PASS` or `VERDICT: FAIL`. FAIL
   means a claim is false, unproved, or a rule was broken.
7. A FAIL goes back to the builder. The fix gets a new inbox item and a new attack.
8. A PASS merges to the integration branch, never directly to `main`.

Limits of this process:

* It started on 2026-11-02. Earlier work had Codex review, mutation tests and the
  claims audit instead.
* The verifier is also an agent. It shares no reasoning with the builder, but may
  share blind spots.
* It cannot rerun the FPGA. [Report 001](../evidence/verifier/001-eth10-match-fix.report.md) could not tell a board log from a model
  transcript, and said so.
* `af2c097` reached `main` before this process existed; its fix commits, which
  report 009 passed, are now on `main` too.
