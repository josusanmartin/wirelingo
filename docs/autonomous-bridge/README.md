# Autonomous 3-Core Wire-Speed Protocol Firewall & Translator

A flagship demonstration targeting the frozen **3-core 8×4 `ttihp27a` Wirelingo design** (`ID = 0x50453303`, `src/` unmodified), verified across cycle-model, RTL, functional gate-level, and post-layout slow-corner SDF simulation: all **3 cores** collaborate simultaneously as an autonomous ingress-to-egress protocol firewall and translator with **zero host SPI activity during the entire forwarding window** (`CS_n = 1`, `SCK = 0`, `MOSI = 0` continuously asserted across all `901.01 µs` of the 17-frame forwarding and drain window, followed by 6 explicit post-window diagnostic host SPI reads of core status and counters).

## Why This Matters

Fixed MCU peripherals (UART + SPI) require CPU interrupts or DMA round-trips to validate CRCs, enforce address allowlists, translate headers, and trigger egress transfers. A host-dependent PIO loop stalls whenever the host misses its service window. On Wirelingo's frozen 3-core fabric, **all three cores** pipeline the entire receive → verify → filter → translate → re-frame → transmit datapath autonomously on chip in **108 / 768 total instruction words**, performing **CRC-validated end-of-packet forwarding** (complete 4-byte UART packet reception and CRC-8 verification before asserting egress `CS_n`, not pre-EOF cut-through) in **`0.7753 µs` from final stop-bit center** (**`0.2753 µs` after the `40 µs` packet EOF**) in 50 MHz worst-case post-layout slow-corner SDF simulation (`nom_slow_1p08V_125C`, authenticated against the 5 official release PDK models `89d42ee6`).

## 3-Core Architecture & Pin / Flag Map

```mermaid
flowchart LR
    RX["ui[0] (P16)<br/>1 Mbps 8N1 UART<br/>[0xA5, ADDR, DATA, CRC8]"] --> C0["Core 0: ingress_rx.pasm (56 words)<br/>SYNC=0xA5 + Stop-Bit + Timeout<br/>HW CRC-8/SMBUS Verifier (OUT_TAP)"]
    C0 -->|"CRC / Frame Error"| E0["uo[4] (P12): CRC_ERR<br/>200 ns Audit Pulse"]
    C0 -->|"V0..V3 (P24..P27) + Flag F0<br/>4-Nibble Sync Burst (140 ns)"| C1["Core 1: firewall_xlat.pasm (29 words)<br/>Hardware Policy Firewall<br/>Allowlist: 0x10 <= ADDR <= 0x1F<br/>Translate: 0x80 | (ADDR & 0x0F)"]
    C1 -->|"Blocked ADDR"| E1["uo[3] (P11): FW_DROP<br/>200 ns Audit Pulse + r3++"]
    C1 -->|"V4..V7 (P28..P31) + Flag F1<br/>4-Nibble Sync Burst (140 ns)"| C2["Core 2: egress_spi.pasm (23 words)<br/>2.500 MHz SPI Mode 0 Master<br/>Live HW CRC-8/SMBUS Generator"]
    C2 --> SPI["uo[0..2] (P8..P10)<br/>CS_n, SCK, MOSI<br/>24-bit [TAG_ADDR, DATA, CRC8]"]
```

| Core | Firmware | Words / 256 | Hardware Role | Owned Pins / Signals |
|---|---|---:|---|---|
| **Core 0** | [ingress_rx.pasm](ingress_rx.pasm) | 56 | 1.000 Mbit/s 8N1 UART ingress, `SYNC = 0xA5` framer, stop-bit & 4.0 µs truncation timeout check, live hardware CRC-8/SMBUS (`poly = 0x07`, `OUT_TAP = 1`) verifier | Reads `ui[0]` (`P16`); drives `V0..V3` (`P24..P27`), `Flag F0`, `uo[4]` (`CRC_ERR`) |
| **Core 1** | [firewall_xlat.pasm](firewall_xlat.pasm) | 29 | Autonomous hardware allowlist firewall (`0x10 <= ADDR <= 0x1F`), address translator (`TAG_ADDR = 0x80 \| (ADDR & 0x0F)`), pass/drop counters (`r2`/`r3`) | Reads `V0..V3`, `Flag F0`; drives `V4..V7` (`P28..P31`), `Flag F1`, `uo[3]` (`FW_DROP`) |
| **Core 2** | [egress_spi.pasm](egress_spi.pasm) | 23 | 2.500 MHz SPI Mode 0 master (`CPOL=0, CPHA=0`) clocking 24-bit `[TAG_ADDR, DATA, CRC8_EGRESS]` with live hardware CRC-8 (`OUT_TAP = 1`) and zero SCK jitter | Reads `V4..V7`, `Flag F1`; drives `uo[0]` (`CS_n`), `uo[1]` (`SCK`), `uo[2]` (`MOSI`) |
| **Total** | [load_bridge.py](load_bridge.py) | **108 / 768** | Loaded once over real 1-bit SPI; **zero host SPI traffic during the `901.01 µs` forwarding window** (followed by 6 post-window diagnostic reads) | Host SPI `ui[7:5]` parked idle (`CS_n=1, SCK=0, MOSI=0`) during forwarding window |

## Wire Protocols & Security Policy

1. **Ingress (`ui[0]`):** Nominal `1.000 Mbit/s` 8N1 UART (`50` clocks = `1.000 µs` per bit at 50 MHz), 4-byte framed packets `[SYNC=0xA5, ADDR, DATA, CRC8_SMBUS([0xA5, ADDR, DATA])]`. Measured baud-rate tolerance on the cycle model: **`±1%` passes (`-2%` through `+1%` forwards `8/8` allowed frames); `+2%` fast fails** (stop-bit sample drifts past the next start edge). Measured inter-byte truncation timeout: **`3.60 µs` post-stop idle** (`INTERBYTE_TO = 200` clocks = `4.00 µs` from the `9.5 T` stop-bit sample; gaps `<= 3.60 µs` after the stop bit succeed, gaps `>= 3.62 µs` abort cleanly with `CRC_ERR`).
2. **Firewall Policy (Core 1):**
   - **Allowed (`0x10 <= ADDR <= 0x1F`):** translates `ADDR` → `TAG_ADDR = 0x80 | (ADDR & 0x0F)` (`0x80..0x8F`), preserves `DATA` byte-for-byte, increments `r2` (`FW_PASS_COUNT`), hands off to Core 2.
   - **Blocked (`ADDR < 0x10` or `ADDR > 0x1F`):** never sets `Flag F1` (strictly zero SPI egress activity), increments `r3` (`FW_DROP_COUNT`), emits a 200 ns (`10`-clock) audit pulse on `uo[3]` (`FW_DROP`).
3. **Egress (`uo[0..2]`):** 24-bit SPI Mode 0 transaction `[TAG_ADDR, DATA, CRC8_SMBUS([TAG_ADDR, DATA])]` at exact **2.500 MHz** (`400.0 ns` period asserted within `±5.0 ns`, `200 ns` HIGH / `200 ns` LOW, zero inter-byte clock stretch).

## 4-Layer Verification Results (50.0 MHz / `20.0 ns`)

Tested against the **17-frame adversarial suite** ([vectors.py](vectors.py)) using causal frame-to-egress scoreboard attribution (associating each egress SPI transaction and audit pulse with its completed ingress frame):
- **8 allowed frames** spanning exact allowlist boundaries (`0x10`, `0x1F`), zero-gap recoveries immediately after corrupted-CRC and bad-SYNC noise bursts, recovery after a malformed stop-bit framing error, and a **zero-gap back-to-back allowed → firewall-blocked boundary** (`allow_zero_gap_before_fw_drop` → `drop_fw_zero_gap_after_allow`);
- **9 hostile/fault frames** (LSB & MSB CRC-8 corruptions, firewall-blocked `0x99`, `0x33`, and exact off-by-one boundaries `0x0F` & `0x20`, 4-byte bad-SYNC noise burst `[0x5A, 0x00, 0xFF, 0x13]`, truncated 2-byte frame aborted by the `4.0 µs` timeout, and a **malformed low stop-bit frame** on byte 3) — every single one producing **strictly zero SPI egress activity** and exact expected `FW_DROP` (`4/4`) / `CRC_ERR` (`4/4`) audit pulses.
- **Host SPI idle window:** `CS_n = 1, SCK = 0, MOSI = 0` is continuously asserted on every `ui_in` change across the entire **`901.01 µs`** active forwarding and drain window after the 16 boot SPI frames. After the watcher stops, 6 explicit post-window diagnostic host SPI reads verify zero core faults and exact hardware counters (`Core 1 FW_PASS = 8`, `Core 1 FW_DROP = 4`, `Core 2 SPI_TX = 8`).

| Layer | Allowed (8) | Dropped (9, 0 SPI) | EOP Latency (Stop Center → `CS_n`) | EOP Latency (EOF → `CS_n`) | SPI SCK | Min MOSI Setup / Hold | Min `CS_n` Setup / Hold | Receipt |
|---|---:|---:|---|---|---|---|---|---|
| Python cycle model (`pe.sim.Chip`, [run_model.py](run_model.py)) | **8 / 8** | **9 / 9** | `0.7800 µs` (`39.00` clks) | `0.2800 µs` (`14.00` clks) | `2.5000 MHz` | `100.00 / 200.00 ns` | `280.00 / 100.00 ns` | [model_50mhz.json](../../evidence/8x4-release-ttihp27a/autonomous-bridge/model_50mhz.json) |
| Frozen 50 MHz 3-core RTL (`src/`) | **8 / 8** | **9 / 9** | `0.7700 µs` (`38.50` clks) | `0.2700 µs` (`13.50` clks) | `2.5000 MHz` | `100.00 / 200.00 ns` | `280.00 / 100.00 ns` | [rtl_50mhz.json](../../evidence/8x4-release-ttihp27a/autonomous-bridge/rtl_50mhz.json) |
| `ttihp27a-rel1` Functional GL (`38deb232…`, official PDK `89d42ee6`) | **8 / 8** | **9 / 9** | `0.7700 µs` (`38.50` clks) | `0.2700 µs` (`13.50` clks) | `2.5000 MHz` | `100.00 / 200.00 ns` | `280.00 / 100.00 ns` | [gl_func_50mhz.json](../../evidence/8x4-release-ttihp27a/autonomous-bridge/gl_func_50mhz.json) |
| **`ttihp27a-rel1` Slow-Corner SDF (`nom_slow_1p08V_125C`, official PDK `89d42ee6`)** | **8 / 8** | **9 / 9** | **`0.7753 µs`** (`38.76` clks) | **`0.2753 µs`** (`13.76` clks) | **`2.5000 MHz`** (`199.680 ns` H / `200.320 ns` L) | **`100.481 / 199.279 ns`** | **`280.553 / 100.047 ns`** | [gl_slow_sdf_50mhz.json](../../evidence/8x4-release-ttihp27a/autonomous-bridge/gl_slow_sdf_50mhz.json) |

*(End-of-packet forwarding waits for the full `40 µs` 4-byte UART packet and hardware CRC-8 check before asserting `CS_n`. The `10 ns` offset between cycle model `0.7800 µs` and RTL/GL `0.7700 µs` reflects cocotb driving UART edges on the falling clock edge; post-layout slow-corner SDF simulation adds `+5.3 ns` of simulated `nom_slow_1p08V_125C` cell + interconnect clock-to-pad delay (`clk_to_pin_ps = [5130, 5940]`, `sdf_delayed = true` asserted), with **0 unexpected SDF/VPI errors** (2 documented OpenSTA header-field lines in `annotate.sdf:9,11`) and all 5 official `89d42ee6` PDK model SHA-256 digests + netlist `38deb232…` + date-zeroed SDF `efb02abe…` bound inside the JSON receipt.)*

## Replay Commands

```sh
# 0. Fetch & authenticate the 5 official release PDK models (89d42ee6):
python3 docs/judge/fetch_pdk_models.py --out /tmp/wirelingo-pdk-official

# 1. Cycle model (< 1 s, no simulator required):
python3 docs/autonomous-bridge/run_model.py \
  --out evidence/8x4-release-ttihp27a/autonomous-bridge/model_50mhz.json

# 2. Frozen 50 MHz 3-core RTL (cocotb + Icarus Verilog):
PYTHONPATH=$PWD/docs/autonomous-bridge:$PWD/test:$PWD/tools \
  BRIDGE_RECEIPT_OUT=$PWD/evidence/8x4-release-ttihp27a/autonomous-bridge/rtl_50mhz.json \
  make -C test SIM=icarus TB=top IMEM=sram PE_CLK_NS=20 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \
  COCOTB_TEST_MODULES=test_bridge_rtl

# 3. Authenticated ttihp27a-rel1 50 MHz slow-corner SDF (OSS CAD Suite + official 89d42ee6 PDK):
mkdir -p /tmp/bridge_sdf
python3 flow/sdf_prep.py "$RELEASE_NL" "$SLOW_SDF" /tmp/bridge_sdf/netlist.v /tmp/bridge_sdf/annotate.sdf
PYTHONPATH=$PWD/docs/autonomous-bridge:$PWD/test:$PWD/tools \
  PDK_ROOT=/tmp/wirelingo-pdk-official GATES=yes BRIDGE_EXPECT_SDF=1 \
  BRIDGE_SDF_CORNER=nom_slow_1p08V_125C BRIDGE_RAW_NL="$RELEASE_NL" BRIDGE_RAW_SDF="$SLOW_SDF" \
  BRIDGE_RECEIPT_OUT=$PWD/evidence/8x4-release-ttihp27a/autonomous-bridge/gl_slow_sdf_50mhz.json \
  make -C test GATES=yes SIM=icarus TB=top IMEM=sram SDF_MTM=typ TB_EXT_DELAY=4 PE_CLK_NS=20 \
  PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 SDF=/tmp/bridge_sdf/annotate.sdf \
  GATE_LEVEL_NETLIST=/tmp/bridge_sdf/netlist.v COCOTB_TEST_MODULES=test_bridge_rtl
```
