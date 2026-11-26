# Blind test round 2 and the 48 MHz Ethernet firmware on the release netlist (2026-11-26)

**What this is.** The RTL test modules of the second blind test
([docs/blind-test-2.md](../../../docs/blind-test-2.md)) and of the firmware-only
10BASE-T programs ([docs/eth10-48.md](../../../docs/eth10-48.md)), run
unchanged at gate level on the 3-core release netlist (sha256 `453d0af7…`),
on runner1 with `flow/gl_module_test.py`. Functional: no SDF delays.
Supplementary evidence, not part of the release check.

| Module | Protocols | Result | Wall time |
|---|---|---|---|
| `test_blind2_a` | AS-Interface, Hall-sensor SPC, MicroWire, SDI-12 | 9 of 9 pass | 5 min 20 s |
| `test_blind2_b` | BiSS-C, KNX TP1, Modbus ASCII, Sony SIRC | 12 of 12 pass | 5 min 31 s |
| `test_blind2_c` | DMX RDM, M-Bus, PSI5, TM1637 | 10 of 10 pass | 12 min 51 s |
| `test_blind2_d` | HART, MAX6675, PROFIBUS DP frame, nRF24 SPI framing | 13 of 13 pass | 7 min 20 s |
| `test_eth10_48` | 10BASE-T at 48 MHz in firmware, also beside full-speed USB | 3 of 3 pass | 4 min 20 s |

**Conditions.**

* Tests and firmware from validation commit `71b7e26` (a clean clone); the
  netlist from the release candidate's run directory. Each receipt binds
  both by sha256.
* 3 cores, 3 banks; four tests at a time. Every one of these tests starts its
  own 20.834 ns clock (48 MHz to the simulator's picosecond); the runner's
  20 ns default does not apply to them.
* No SDF delays, so this shows the netlist's logic, not its timing. Several
  tests run their protocol with scaled dividers to keep simulated time short;
  each protocol's page says which figures were measured at the real divider
  and at which level.
* The far ends are the tests' own models. No sigrok decoder is involved.

**Not run.** Any of these with SDF delays; no FPGA and no silicon.

**Files.** One receipt and one log per module; `times.txt` has the start and
end of each. The build host's home directory is written as `~`; nothing else
is changed. The per-test simulator logs the receipts name by sha256 stayed on
runner1 and are not kept.

**Command**, per module (`RUN` is the release run directory, `.` a clone at
the validation commit):

    flow/gl_module_test.py run RUN --validation-root . --module test_blind2_a --jobs 4 --out OUT
