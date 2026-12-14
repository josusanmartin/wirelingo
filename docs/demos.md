# Reproducible Demonstrations (`v0.4`)

Wirelingo ships three end-to-end demonstrations that run identically through the Python/OCaml cycle models, 3-core `src/` RTL, functional gate-level netlist (`gds/tt_um_josusanmartin_protoemu.v`), and 3-corner timing-annotated SDF (`nom_slow_1p08V_125C`, `nom_typ_1p20V_25C`, `nom_fast_1p32V_m40C` @ `20.834 ns` / `48 MHz`).

Every demo is replayed from a fresh checkout (full clone, shallow clone, or ZIP archive) using [`docs/judge/replay.py`](judge/replay.py):

```bash
# RTL replays (no PDK required)
python3 docs/judge/replay.py --source . --demo pulse-teach --rtl --out /tmp/wl-pulse-rtl
python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload-rtl
python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c-rtl

# Hash-checked v0.4 gate-level netlist + raw OpenSTA SDF (anonymous HTTPS fetch;
# requires Icarus Verilog >= 13 such as Tiny Tapeout iverilog 13.0-1 or 14 for -ginterconnect)
python3 docs/judge/fetch_pdk_models.py --out /tmp/wl-pdk
python3 docs/judge/fetch_sdf.py --corner slow --out /tmp/wl-slow.sdf   # slow | typ | fast
python3 docs/judge/replay.py --source . --demo pulse-teach \
  --release-artifact gds/ --pdk-root /tmp/wl-pdk \
  --sdf /tmp/wl-slow.sdf --corner slow \
  --out /tmp/wl-pulse-slow
```

---

## 1. Teach, Change, Refuse (`docs/pulse-teach/`)

<p align="center">
  <img src="figures/pulse-teach-story.svg" alt="Pulse-Teach capture, synthesis, and refusal story" width="95%">
</p>

- **What happens:** Core 0 runs `firmware/la_capture.pasm` to record edge timestamps of an unknown pulse-coded sensor into its RX FIFO (`pulse-a.hex` and `pulse-b.hex`). The host decodes the intervals (`tools/pe/pulse_teach.py`, mirrored bit-for-bit in OCaml/JS inside `web/studio/`), synthesizes a standalone Core 1 recognizer (`47` words for Sensor A, `45` words for Sensor B), loads Core 1, and disconnects SPI.
- **What is checked (`pulse_demo.py`):** Accepts exact and boundary-tolerance (`±2` ticks) waveforms, replies with the exact taught multi-segment waveform, and remains **strictly silent** on out-of-spec widths, truncated pulses, extra pulses, and the other sensor's signature (`16/16` valid replies + `42/42` rejections verified across RTL, GL, and 3-PVT SDF).
- **Custom seed:** Pass `--seed 879826646236892377` (or any 64-bit/128-bit integer) to synthesize and verify an unseen sensor pair on the fly.
- **Interactive viewer:** Open [`docs/pulse-teach/index.html`](pulse-teach/index.html) or [`web/studio/index.html`](../web/studio/index.html) locally via `file://`.

---

## 2. Live Core Hot-Swap Under Traffic (`docs/sent-fast/`)

<p align="center">
  <img src="figures/live-reload.svg" alt="Live Core 2 hot-swap while Core 0 UART and Core 1 I2C run undisturbed" width="95%">
</p>

- **What happens:** Core 0 transmits continuous 8N1 UART on `uo[0]`; Core 1 runs an I²C controller reading an external EEPROM on open-drain `uio[0..1]`; Core 2 starts as a second UART, is halted and hot-swapped over SPI (`35` host frames, `91` words uploaded across two swaps) to a 77-word SAE J2716 SENT decoder (`sent_fast_rx.pasm`), decodes a live SENT frame, and is hot-swapped back to a 14-word UART.
- **Why it works without stalling:** Each core fetches exclusively from its own private `256 × 32` SRAM bank (`src/pe_imem.sv`), so writing Bank 2 while Core 2 is halted never blocks instruction fetches on Banks 0 or 1.
- **Measured timing (`v0.4` locked 3-PVT SDF @ `20.834 ns`):** `0 ps` I²C SCL cadence error across both reads (`61` + `11` SCL edges during uploads) and `≤ 100 / 80 / 40 ps` (slow/typ/fast) UART edge error (`16` + `3` UART edges during uploads, budget `10,416 ps`).
- **Interactive viewer:** Open [`docs/sent-fast/live-reload/index.html`](sent-fast/live-reload/index.html).

---

## 3. Autonomous I²C Capture & Replay (`docs/i2c-autonomous/`)

<p align="center">
  <img src="figures/i2c-snapshot.svg" alt="Autonomous I2C capture and standalone target replay" width="95%">
</p>

- **What happens:** Core 0 passively captures an I²C bus (`387` FIFO records, `capture.hex`) while an external controller reads an EEPROM (`0x52`). `docs/i2c-autonomous/image.py` extracts the observed address and learned register bytes, assembles a 67-word standalone I²C target plus a 64-word data table into Core 1's SRAM bank, disconnects the real EEPROM, and lets Core 1 answer the bus autonomously with zero host SPI traffic.
- **What is checked (`replay_demo.py`):** All `13` replay transactions (pointer writes, multi-byte reads, wraparound, unknown-register `0xFF`, write-protect NACK, wrong-address NACK) plus all `28` mid-address/mid-pointer repeated-START and STOP interruption recovery cases match bit-for-bit across RTL, functional GL, and all 3 SDF corners.
- **Interactive inspector:** Open [`docs/i2c-autonomous/index.html`](i2c-autonomous/index.html).

---

## Line-Coder Showcases (USB & 10BASE-T)

- **USB Low-Speed & Full-Speed (`firmware/usb_ls_*`, `firmware/usb_enum*.pasm`):** Runs on Core 0 + `pe_line` at `48 MHz` (`D+`/`D-` on registered `uio[0..1]`), verified in `test/test.py` (including concurrent SPI service in `test_usb_concurrent_service`).
- **10BASE-T Ethernet (`firmware/eth10_checked_reply.pasm`, `eth10_tx_fcs.pasm`, `eth10_rx_fcs.pasm`):**
  - Use registered `UIO` pins — specifically **`UIO5/6`** (`TD+`/`TD-`), which achieved `≤ 10,061 ps` pulse width and `61 / 51 / 31 ps` (slow/typ/fast) PRBS9 skew on the locked `v0.4` SDF (`UIO5/6` is a tested good pair, not claimed globally optimal).
  - Do **not** route high-speed `pe_line` TX onto combinational `UO[6:0]` pins (`UO0/1` fails the digital skew limit at slow/typ and `UO` pins exhibit unintended narrow LOW command pulses on LINE start/release; see [`docs/physical-limits.md`](physical-limits.md#5-electrical--interface-operating-boundaries)).
- **No analog PHY/board compliance claim:** All USB and 10BASE-T results in this repo are digital protocol/RTL/GL/SDF simulations, not analog electrical compliance measurements on silicon.
