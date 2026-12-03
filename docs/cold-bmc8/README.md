# Post-Freeze Framing Challenge: BMC-8 Autonomous Transponder

To test whether a fresh-context AI agent launched by us can teach the **frozen** Wirelingo silicon a previously unseen framing rule using the published documentation and toolchain, we drafted the specification for **BMC-8** ([spec.md](spec.md)): a 250 kbit/s Bi-Phase Mark transponder (`T = 4.0 us`, illegal `1.5T = 6.0 us` H/L sync mark, 24-bit `[ADDR, DATA, CRC-8/SMBUS]` frame, autonomous `20.0 +/- 2.0 us` reply with zero host SPI).

## Protocol, Chronology & Role Separation

1. **Specification, Oracle & Git Chronology:** We drafted [spec.md](spec.md) (which names the 8 nominal payload bytes and 8 fault classes) and [oracle.py](oracle.py) (withholding the reference decoder, ordering, jitter payload bytes, and exact recovery sequences) before launching the implementation agent. However, on the development branch they were committed into git 53 minutes after the agent's implementation commit, so **no independent git timestamp proves ordering**; role separation is team-attested. The six agent-authored files (`bmc8_rx.pasm`, `bmc8_tx.pasm`, `load_bmc8.py`, `verify_bmc8.py`, `test_bmc8_rtl.py`, `NOTES.md`) were not modified after the withheld oracle was run.
2. **Fresh-Context AI Agent Implementation (team-reported `21 min 35 s` wall time, single session):** A fresh-context AI agent launched by us (team-reported `2026-12-02 22:12:03Z` to `22:33:38Z`, zero prior conversation context) worked in the repository with [spec.md](spec.md), [docs/isa.md](../isa.md), [docs/asm.md](../asm.md), `tools/pe/`, and `test/`/`src/` available for self-testing, while [oracle.py](oracle.py) was withheld. It required zero post-evaluation revisions and authored a 2-core, **141-word** autonomous transponder:
   - Core 0 ([bmc8_rx.pasm](bmc8_rx.pasm), 93 / 256 words): self-clocked BMC edge decoder on `ui[0]` (`P16`) with live hardware CRC-8/SMBUS tap (`poly 0x07`), `TICKS`-timed turnaround, and zero-host handoff over virtual pins `V0..V7` + `Flag F0`.
   - Core 1 ([bmc8_tx.pasm](bmc8_tx.pasm), 48 / 256 words): sleeps on `wait 1 flag 0 clear`, reads the reply byte from `V0..V7`, computes CRC-8 live, and drives `uo[0]` (`P8`) at exact `96 / 192 / 288` clock half/full/sync pulses.
   - Host loader ([load_bmc8.py](load_bmc8.py)), author self-tests ([verify_bmc8.py](verify_bmc8.py), [test_bmc8_rtl.py](test_bmc8_rtl.py)), and friction log ([NOTES.md](NOTES.md)).
3. **Extended 20-Case Evaluation (Including Both Specified Adjacencies):** Originally evaluated on 19 withheld cases (11/11 positive + 8/8 silent) and extended on 2026-12-03 to **20 cases** by adding exact measured wire-gap checks for **exact `50.0 us` back-to-back REQ interframe gap** (`pos_0x00` → `pos_0xFF`, overlapping Core 1's active reply) and **exact `30.0 us` post-glitch valid recovery** (`neg_idle_glitch` → `pos_recovery_after_glitch_30us`) — both computed directly from driven REQ waveform edges and asserted in every receipt. Across **12 positive vectors** (all 8 nominal payloads, `+/-6%` sender rate jitter, and both recoveries) and **8 negative fault vectors** (wrong address, LSB/MSB CRC flips, 12-bit truncation, `1.0T`/`2.5T` sync violations, `0.5 us` idle glitch, and `2x` slow rate) with continuous host-SPI-idle enforcement:

| Layer | Positive (12) | Negative (8) | Measured Gaps (`50 / 30 us`) | Turnaround (spec 18–22 us) | Max TX Pulse Error (spec <= 5%) | Receipt |
|---|---:|---:|---|---|---|---|
| Python cycle model (`pe.sim.Chip`, [run_model.py](run_model.py)) | **12 / 12** | **8 / 8 silent** | `50.0 / 30.0 us` | `19.9958–20.0042 us` | `0.0000%` | [receipts/model_48mhz.json](receipts/model_48mhz.json) |
| Frozen 48 MHz 3-core RTL (`158eb9d`) | **12 / 12** | **8 / 8 silent** | `50.0 / 30.0 us` | `19.9799–19.9971 us` | `0.0032%` | [receipts/rtl_48mhz.json](receipts/rtl_48mhz.json) |
| `ttihp27a` Functional GL (`38deb232…`) | **12 / 12** | **8 / 8 silent** | `50.0 / 30.0 us` | `19.9799–19.9971 us` | `0.0032%` | [receipts/gl_func.json](receipts/gl_func.json) |
| `ttihp27a` Slow-Corner SDF (`nom_slow_1p08V_125C`) | **12 / 12** | **8 / 8 silent** | `50.0 / 30.0 us` | `19.9855–20.0027 us` | `0.0172%` | [receipts/gl_slow_sdf.json](receipts/gl_slow_sdf.json) |

## Replay on Cycle Model, RTL, or Packaged `ttihp27a` Release Netlist

```sh
# 1. Cycle model (no simulator needed, <1 s):
python3 docs/cold-bmc8/run_model.py

# 2. Pinned public RTL (works from full clone, shallow clone, or ZIP):
python3 docs/judge/replay.py --source . --demo bmc8 --rtl --out out-bmc8-rtl

# 3. Hash-checked ttihp27a release netlist + slow-corner SDF:
python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
python3 docs/judge/replay.py --source . --demo bmc8 \
  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \
  --sdf tt_um_josusanmartin_protoemu__nom_slow_1p08V_125C.sdf --corner slow --out out-bmc8-sdf
```
