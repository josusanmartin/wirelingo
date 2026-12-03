# Wirelingo Architecture & Release History

This page archives the earlier physical and architectural milestones that led to the 3-core `8×4` `ttihp27a` submission so that [README.md](../README.md) can stay focused on the current shipping design.

## 1. Chronology of Physical Geometries

| Milestone | Tiles | Geometry | Flow / PDK | Timing & Physical Result | Role Today |
|---|---|---|---|---|---|
| **v0.2 `fo6` (2-core 6×4)** | `6×4` | 2 cores, 2×256w SRAM, 8-word FIFOs | Earlier LibreLane / IHP `2bbec755` | Closed 50 MHz (+0.010 ns slow setup, +0.095 ns fast hold); 29/29 GL; 14 post-freeze protocols + KV260 real Linux USB host & internal FPGA-fabric Linux Ethernet bridge (no cable/PHY) | Historical baseline; proved KV260 Linux USB interop and internal FPGA-fabric ARP/ping/UDP |
| **v0.3 2-core 8×4 fallback (`fallback-8x4`)** | `8×4` | 2 cores, 2×256w SRAM, 8-word FIFOs | Earlier LibreLane `3.1.0.dev3` | Contingency fallback configuration while 3-core congestion & hold closure were solved | Superseded contingency (`flow/gen_config.py` keeps the preset) |
| **v0.3 3-core 8×4 public release (`2c97c15`)** | `8×4` | 3 cores, 3×256w SRAM, 8-word FIFOs | `LibreLane 3.1.0.dev3` + PDK `2bbec755` + `tt-support-tools` `d66cf17` | Closed **48 MHz** at slow corner (`+0.4304 ns` non-latch); 50 MHz typ/fast only; `LATE_CLOCK` 64 regs / 23 branches; 0 DRC/LVS; public GitHub rebuild & precheck passed | Prior archived public release ([evidence/8x4-release-20261116/](../evidence/8x4-release-20261116/README.md)) |
| **v0.3 3-core 8×4 `ttihp27a` candidate (`rt10-8x4-ttihp27a`)** | `8×4` | 3 cores, 3×256w SRAM, 8-word FIFOs (frozen `src/`) | `LibreLane 3.1.0.dev4` + PDK `89d42ee6` + `tt-support-tools` `21568ef7` | **Closed 50.0 MHz at all 3 corners** (`+0.0687 ns` slow non-latch; `+0.9007 ns` @ 48 MHz); **0.25 ns hold audit** met (`+0.0757 ns` fast); 0 DRC/LVS/ant; 0 waivers | Active `ttihp27a` shuttle submission |

## 2. Earlier Layout & Audit Documents

- Earlier 6×4 layout render: [`docs/fo6-layout.png`](fo6-layout.png)
- Earlier `2c97c15` 8×4 layout render: [`docs/8x4-layout.png`](8x4-layout.png)
- Physical study & 8×4 exploration logs: [`docs/physical.md`](physical.md), [`docs/8x4-study.md`](8x4-study.md)
- Detailed release evidence & workflow policy: [`docs/release.md`](release.md), [`docs/release-evidence.md`](release-evidence.md)
- Adversarial claims audit & verifier inbox archive: [`docs/claims-audit.md`](claims-audit.md), [`evidence/verifier/README.md`](../evidence/verifier/README.md)
- Historical Lean exploration log: [`docs/lean-verification-history.md`](lean-verification-history.md)
