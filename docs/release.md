# The release build

What was built, how far it is checked, and what is historical. This page holds
the release and physical-design sections that were the README's; the README
keeps a short version. Every result names its evidence level: STA (static
timing), gate level (functional or with SDF delays), Tiny Tapeout's precheck,
formal equivalence. None of it is silicon: the chip has not been fabricated,
and nothing through its real pads has been measured. FPGA is not silicon.

The procedure and every receipt: [release-evidence.md](release-evidence.md).
The settings, searches and timing work behind the layout:
[physical.md](physical.md).

## Status

**Current `ttihp27a` release build (2026-12-02/03):** 8×4 tiles, three cores, three 256-word instruction SRAM banks and 8-word FIFOs, implementing ISA v0.3, closing **50.0 MHz across all three corners** (`nom_slow_1p08V_125C`, `nom_typ_1p20V_25C`, `nom_fast_1p32V_m40C`) on the official shuttle flow (`LibreLane 3.1.0.dev4`, `IHP-Open-PDK 89d42ee6`, `tt-support-tools 21568ef7`, zero waivers). Twin clean hardens on the exact frozen shipping commit `S = 158eb9d` (`rel1`, `rel2`, tree `c87d067d`) — plus `cand1` on an earlier clean tree differing only under `` `ifdef FORMAL `` guards — reproduce bit-exact identical final netlists (`38deb232…`), dates-zeroed GDS (`912e91f4…`), `.oas` (`04348d64…`), `.lef` (`113ffcf8…`), `late_clock` (`64 registers, 21 branches`), and date-zeroed slow/typ/fast SDFs. Worst non-latch slow setup slack is **`+0.0687 ns`** at 50.0 MHz (`+0.9007 ns` at 48.0 MHz), fast hold stays **`+0.0757 ns`** even under a 2.5× tightened `0.25 ns` hold-uncertainty audit, official precheck passes **10/10**, formal netlist equivalence proves **10,754/10,754** points (`9/9` planted netlist mutants caught), extended functional GL passes **83/83** tests with native `sigrok-cli` decoders, and the full 9-receipt release qualification returns **`RELEASE PASSED (SDF profile v2, slow target 50 MHz)`** ([records](../evidence/8x4-release-ttihp27a/README.md)). Nothing has been fabricated.

![The 8x4 ttihp27a layout](8x4-layout-ttihp27a.png)

*The 3-core 8×4 `ttihp27a` release layout (`ttihp27a-cand1`/`rel1`/`rel2`, netlist `38deb232…`, dates-zeroed GDS `912e91f4…`). Three `RM_IHPSG13_1P_256x32` SRAM macros sit along the bottom edge (Banks 0, 2, 1); all 43 Tiny Tapeout spine pins sit along the top-left edge (`x = 29.8–191.0 µm`).*

**Prior `3.1.0.dev3` release build (2026-11-16, archived):** Earlier 48 MHz build on `LibreLane 3.1.0.dev3` / PDK `2bbec755` (`2c97c15`, netlist `453d0af7…`, GDS `357ea15b…`, [records](../evidence/8x4-release-20261116/README.md)). The archived Nov 2026 48 MHz section and earlier 6×4 `fo6` (v0.2) records below remain preserved verbatim for historical provenance.

## Physical status: the 3-core 8x4 release build

*(Historical 2026-11-16 archived `3.1.0.dev3` / 48 MHz record; superseded by the 50.0 MHz `ttihp27a` release build summarized above.)*

Evidence levels: static timing (STA), gate-level simulation (functional and
with SDF delays), Tiny Tapeout's precheck, and formal equivalence under the
checker's model. None of it is silicon, and FPGA is not silicon. Details and
records: [docs/physical.md](physical.md#the-3-core-release-candidate-2026-11-15),
[docs/release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate).

* **Signoff passes:** 0 routing DRC, 0 KLayout DRC, LVS clean, 0 antenna
  violations, no slew or capacitance violation at any corner.
* **Clock: 48 MHz.** At 20.832 ns the worst non-latch setup slack is
  +0.4304 ns at the slow corner (flop `_53246_/D`), +3.3180 ns typical and
  +3.9191 ns fast; hold is at least +0.105 ns. The FIFO latches show slack 0
  because they borrow time, within limits. At 20 ns (50 MHz) the slow corner
  misses by 0.4016 ns, so 50 MHz is not claimed. Full-speed USB needs
  exactly 48 MHz.
* **Reproducible, but placement-specific.** Four hardens of the same inputs,
  among them a clean checkout confined to 4 CPUs and 16 GB (240 min), give
  the same netlist (sha256 `453d0af7…`; the GDS with dates zeroed,
  `357ea15b…`, recorded for three of them). A run with a moved placement
  (density 48) misses 48 MHz at the slow corner by 0.815 ns, so the margin
  belongs to this placement.
* **A release rehearsal passes** on a clean harden of the same netlist:
  functional GL 30/30 plus `test_pio` and `test_eth_service`; SDF sets at
  each corner, full-speed USB included; a fresh slow STA; clock and reset
  checks; precheck; and RTL-to-netlist equivalence, 10754 of 10754 points,
  9 of 9 planted netlist bugs caught.
* **Status:** the release build. The release run, a clean harden of the
  shipping commit `2c97c15` (2026-11-15 23:20 to 2026-11-16 01:42 UTC), gave
  the same netlist and the same GDS once its dates are zeroed, and passed on
  2026-11-16: `RELEASE PASSED (SDF profile v2, slow target 48 MHz)`,
  equivalence `EQUIVALENT` (STA, gate level, precheck, formal equivalence;
  [records](../evidence/8x4-release-20261116/README.md)). It has not been fabricated. Nothing through the real pads
  has been measured.

## GitHub rebuilds and current `ttihp27a` status

The repository's GDS workflow (`.github/workflows/gds.yaml`) builds the chip on
GitHub's hosted runners, in three jobs to stay under GitHub's 6 h job limit,
and a step of its last job compares the build with the release identity
([evidence/8x4-release-expected.json](../evidence/8x4-release-expected.json)):
the final netlist's sha256 and the GDS's sha256 with its dates zeroed.

- **Current `ttihp27a` release (`158eb9d`, netlist `38deb232…`, GDS `912e91f4…`):**
  Three local clean-tree hardens (`cand1`, `rel1`, `rel2`) reproduced the
  exact netlist and date-zeroed GDS hashes bit-for-bit, and `rel1` passed all
  10 official Tiny Tapeout precheck checks plus `RELEASE PASSED (SDF profile v2,
  slow target 50 MHz)`. No GitHub Actions hosted build of `ttihp27a` has run
  yet; pushing the release branch will trigger the first hosted rebuild.
- **Earlier archived 2026-11-16 release (`2c97c15`, netlist `453d0af7…`, GDS `357ea15b…`):**
  Every green hosted build of that earlier release matched `453d0af7…` and
  `357ea15b…` at `a84401f`, `2c97c15`, `bc8882b`, and `00cd1c6`
  ([records](../evidence/8x4-release-20261116/README.md)). Since 2026-11-26
  the precheck job runs the shuttle's own flow pinned by commit (~15 min
  locally).

Details and times:
[release-evidence.md](release-evidence.md#the-3-core-8x4-release-candidate);
the route if a job ever hits the limit, not tried here:
[the custom GDS fallback](release-evidence.md#the-fallback-route-a-local-harden-and-tiny-tapeouts-custom-gds-action);
[current `ttihp27a` records](../evidence/8x4-release-ttihp27a/README.md);
[archived 2026-11-16 records](../evidence/8x4-release-20261116/README.md).

## Firmware changes after the release

Firmware is loaded over SPI, so changing it changes no part of the chip. For
the current `ttihp27a` release (`158eb9d`), all updated firmware listed below
was already present in `firmware/` at release qualification time (`rel1`
83/83 extended functional GL + 50 MHz slow-corner SDF suites); the notes below preserve the
historical changelog relative to the archived `2c97c15` release:

* **`i2c_master`: the release's 100 kHz image was short of Standard-mode.**
  On the cycle model at CLKDIV 60 and 48 MHz, the `I2C_MASTER` image of
  `2c97c15` held START for 2.5 µs, against UM10204's 4.0 µs minimum. Its
  SCL period was exactly the 10 µs minimum. After a stretched clock its
  tHIGH fell to 3.79 µs (minimum 4.0), its repeated-START setup to
  3.79 µs (4.7) and its STOP setup to 2.54 µs (4.0): the model's shortest
  less one clock, for a target that releases SCL just before the
  synchroniser's capturing edge. The current presets meet
  every minimum with margin, at 87.43 and 355.56 kHz
  ([guide.md](guide.md#i2c-controller-presets-at-48-mhz)). The fix is in
  firmware alone and needs no chip change. Evidence: model measurement, and
  RTL simulation of the current images. The release run's gate-level suite
  (2026-11-16) ran the release's program, not the current one.
* **`usb_enum_ep1` now keeps an unacknowledged report.** The release's
  version sampled the pins again on each retry. The current one resends the
  first report until the host ACKs it
  ([usb-enumeration.md](usb-enumeration.md#interrupt-in-retry-behavior)).
  Evidence: model and RTL simulation. The release run's gate-level suite
  ran the earlier version.
* **`uart_rx_packed`, `uart_rx_capture` and `uart_rx_capture_peer` now read
  the start bit again at mid-bit** (2026-11-26), as `uart_rx` does. The
  release's versions took a low pulse of one tick on an idle line for a
  frame of `0xFF`, with no flag
  ([uart-rx-timing.md](uart-rx-timing.md#start-bit-check-in-the-packed-and-declared-length-receivers)).
  Evidence: model and RTL simulation. These three were not in the release
  run's gate-level suite; the KV260 runs of 2026-10-14, the supplementary
  gate-level run of `test_uart_capture_host` on fo6 and the Lean UART-IN1
  comparison ([lean-verification.md](lean-verification.md#uart-in1-and-partial-push))
  are all of the earlier images.

## Historical physical status (6x4 run fo6)

* **Signoff passes with no waiver** (`flow/signoff.py`, and the stricter
  `flow/release_check.py`): 0 routing violations, 0 KLayout DRC, LVS clean,
  0 antenna violations, and no slew, capacitance or fanout violation at any
  corner. Tiny Tapeout's precheck passes on the GDS
  ([docs/physical.md](physical.md),
  [docs/release-evidence.md](release-evidence.md)).
* **Clock: the demos run at 48 MHz, with margin; 50 MHz is met at signoff**
  at all three corners. The worst flop or SRAM setup slack at the slow corner
  is +0.010 ns at 20 ns; hold slack is +0.19 / +0.36 / +0.095 ns at typ /
  slow / fast. The 48 MHz margin is derived, not measured on fo6: the clock
  period is 0.833 ns longer, and in every run of
  [physical.md](physical.md)'s settings table that has STA at both
  clocks, the 48 MHz slack is the 50 MHz slack plus 0.833 ns. Full-speed USB
  needs exactly 48 MHz. 10BASE-T receive meets 802.3's ±13.5 ns edge jitter
  at 50 MHz (where the slack is +0.010 ns); at the demo board's 40 MHz it
  tolerates ±12 ns in a one-off model sweep
  ([docs/guide.md](guide.md#known-limits)).
* The netlist is formally equivalent to the RTL and passes all 29 top-level
  tests at gate level (software `5457d8e`). A clean checkout rebuilt on a
  4-CPU machine reproduces the netlist bit for bit.
* Not yet measured: anything through the real pads, including the host
  port's speed from the demo board. Analogue behaviour is not simulated.

## The receipts' archives

Raw records are in [evidence/](../evidence/README.md). The current `ttihp27a`
release receipts archive (`wirelingo-release-evidence-158eb9d-ttihp27a.tar.gz`,
sha256 `7bff1c78…`, verified locally across all 1,108 payloads) and the
archived historical bundles (the 2026-11-16 3-core bundle `1ff19b7d…` and
fo6's `wirelingo-release-evidence-7685aba-fo6.tar.gz`, sha256 `868c5d3a…`)
are kept private outside git because raw build logs contain local filesystem
prefixes and tar owner metadata.

## Historical physical design (IHP SG13CMOS5L, 6x4 run fo6)

* 2 cores, 2 × 256x32 SRAM macros (bottom corners, pins facing the logic),
  8-deep FIFOs, the line unit and the quad host port.
* **Run fo6 passes signoff** (`flow/signoff.py`): 0 routing violations,
  0 KLayout DRC, LVS clean, 0 antenna violations. Setup is met at 50 MHz at
  all three corners (worst flop or SRAM slack +0.010 ns at the slow corner;
  the demos run at 48 MHz, with margin), hold everywhere (+0.19 / +0.36 / +0.095 ns typ / slow /
  fast), and no slew or capacitance violation at any corner. 47 % standard-cell
  utilization, 53 % with the macros; Metal3 at 64 % after global routing. What closed the slow
  corner (from about 46 MHz in run v2c) was the clock tree, not the RTL: the
  SRAMs are clocked from the clock root so their reads launch earlier, the
  pin registers' clocks are delayed, clock branches respect the cells' fanout
  limit, and repair runs with electrical margins.
* The stricter `flow/release_check.py` (zero electrical exceptions, actual
  50 MHz timing at every corner, receipts for this exact netlist) passes with
  no waiver. Detailed routing's antenna repair runs after every resizer step
  and its diodes count as loads; the project's routing step re-routes nets
  they take over the fanout limit behind one buffer (t48ba, the previous
  candidate, had one such net).
* Its netlist passes all 29 top-level tests at gate level (main suite 25,
  compiled PIO 2, Ethernet capture 2), and the SDF gate-level sets pass at
  typ, slow and fast at the claimed clocks, with an overclocked control that
  must fail; autonomous full-speed USB enumeration runs on it with real
  delays. (These receipts ran software `5457d8e`, with the firmware of that
  time; `uart_rx`, `i2c_master`, `can_rx` and the current 254-word `usb_enum`,
  with subsequent fault/configuration fixes, have not run on fo6's netlist;
  the 3-core release run's gate-level suite of 2026-11-16 ran the shipping
  `uart_rx`, `i2c_master` and `usb_enum` on the release netlist; `can_rx` has
  no gate-level test. `i2c_master` has changed since; see
  [firmware changes after the release](#firmware-changes-after-the-release).)
  The GDS passes Tiny Tapeout's precheck. Outside the release gate,
  the 16 post-freeze protocol tests pass on the netlist too (functional,
  hash-bound receipt). With SDF at the typical corner all 16 pass
  ([docs/post-freeze-protocols.md](post-freeze-protocols.md)), and at the
  slow and fast corners too, in supplementary single-case runs of 2026-11-02
  with no verifier report ([docs/release-evidence.md](release-evidence.md)).
* Its final netlist is formally equivalent to the RTL
  ([docs/equivalence.md](equivalence.md)), for every input and state,
  not only the tested cases. All 1647 flops, 1024 latches, 54 clock gates and
  both SRAMs correspond one to one. Every next state, clock, reset, latch,
  clock-gate and SRAM input and every output is proved, by ABC and by yosys,
  with the PDK cell models (checked against Liberty). Planted netlist bugs are
  caught. It is a functional, zero-delay check; timing is STA's.
* The SRAM power and PDN plumbing comes from PRISM
  ([kdp1965/ihp-um-janestreet-prism](https://github.com/kdp1965/ihp-um-janestreet-prism),
  Apache-2.0), another entry in this competition: `src/pdn_cfg.tcl`,
  `flow/odb_stripes.py` and `flow/odb_sram_diodes.py` are copied from it, and
  `librelane_plugin_protoemu.py` and the SRAM settings in `flow/gen_config.py`
  are adapted from it, as each file's header says.
* Routing is the constraint: one horizontal layer (Metal3) at ≈ 64 %. Global
  routing's reserve for detailed routing (`GRT_ADJUSTMENT` 0.10) was what made
  the historical v0.2 RTL routable ([docs/physical.md](physical.md)).
* [External review](review.md): the bugs an independent review found and
  how they were fixed and tested. `flow/gen_config.py --check` verifies that
  `src/config.json` matches the generator's current submission settings;
  that consistency check does not establish physical closure.
* [Optional board transport](board-transport.md): RP2350 PIO/DMA quad
  SPI; board throughput and sampling margin remain unmeasured.
* [Ethernet receive bench](eth10-receiver.md): a bounded capture service
  and a proposed comparator/squelch circuit, not yet built.
* [RMII study](rmii-study.md): 100 Mbit/s through an external PHY, at a
  50 MHz clock (the earlier 2026-11-16 release closed STA at 48 MHz slow and
  50 MHz typ/fast; the current `ttihp27a` release `158eb9d` closes STA at
  50.0 MHz slow with `+0.0687 ns` setup slack). RX and TX work in the model,
  RTL, and `ttihp27a` slow-corner SDF simulation; no PHY, pad or board has
  been tried, and the clock path outside the macro is open.
* [10BASE-T on a network](eth10-network.md): ARP, ping and UDP echo at the
  pads on the model, RTL and fo6's netlist, and Linux's own stack pinging the model
  through a TAP. No cable yet.

![The fo6 layout](fo6-layout.png)

*The historical 6x4, 2-core layout, run fo6, rendered from its GDS (sha256 `e67697034da6cd34…`,
[physical.md](physical.md)) with KLayout and the IHP layer colours.
The two instruction SRAMs are the blocks at the bottom corners; standard-cell
logic fills the rest.*
