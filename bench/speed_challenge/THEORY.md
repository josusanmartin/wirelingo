# Wirelingo Frozen-Silicon Throughput Theory (50 MHz `ttihp27a` 3-Core ASIC)

Exact architectural ceilings derived directly from the frozen RTL (`src/project.v`,
`src/pe_chip.sv`, `src/pe_core.sv`, `src/pe_hostport.sv`, `src/pe_fifos.sv`, `src/pe_imem.sv`).
All primary rates are at the Tapeout signoff clock **`clk = 50.0 MHz` (`20.0 ns`)** on the
slow corner (`nom_slow_1p08V_125C`).

---

## 1. Frozen Physical Pin Budget

From `src/project.v` and `src/pe_chip.sv`:

| Logical Pins | Physical Pads | Direction | Coexistence with Active QSPI Hostport | Raw Ceiling @ 50 MHz |
|---|---|---|---|---|
| `P0..P7` | `uio[7:0]` | Bidir (in/out) | **100% free** during 1-bit SPI, quad writes, quad reads, and idle | **400.0 Mbit/s** (8 bits/clk) |
| `P8..P11` | `uo[3:0]` | Output only | **100% free** during all hostport modes | **200.0 Mbit/s** (4 bits/clk) |
| `P12..P14` | `uo[6:4]` | Output only | Free during idle, 1-bit SPI, and **quad writes** (`io_oe == 0`); muxed to hostport only during quad-read data phase | **150.0 Mbit/s** (3 bits/clk) |
| `P15` | (tied 0) | Read-only 0 | Used by `wait 1 pin 15 timeout rN` for exact programmable `N+1`-clock timing pulses | — |
| `P16..P17` | `ui[1:0]` | Input only | **100% free** during all hostport modes | **100.0 Mbit/s** (2 bits/clk) |
| `P18..P20` | `ui[4:2]` | Input only | Free during idle and 1-bit SPI; shared with quad-SPI `IO[2:0]_in` during quad addr/write | **150.0 Mbit/s** (3 bits/clk) |
| `P24..P31` | `V0..V7` | Internal virtual | 1-cycle inter-core register bus (zero pad cost) | — |
| — | `ui[7:5]`, `uo[7]` | Dedicated hostport | `CS_n`, `SCK`, `MOSI/IO3_in`, `MISO/IO3_out` (never core-driven) | — |

### Key Pin Ceilings at 50.0 MHz
- **Contiguous 8-bit data port disjoint from QSPI:** `uio[7:0]` (`P0..P7`) -> **400.0 Mbit/s** TX or RX, with `uo[3:0]` and `ui[1:0]` free for framing (`TX_EN`, `RX_DV`, `FRAME_OK`, `FRAME_ERR`, `MATCH_HIT`) even while QSPI runs full-duplex at 50 MHz!
- **Total output pins (while QSPI idle or quad-writing):** `uio[7:0]` (8) + `uo[6:0]` (7) = **15 output pins -> 750.0 Mbit/s** raw pin ceiling (e.g., 12-bit striped data bus `uio[7:0]` + `uo[3:0]` = **600.0 Mbit/s** + `uo[4]` = `TX_EN`, with `uo[5..6]` spare!).
- **Total output pins (with simultaneous quad-read active):** `uio[7:0]` (8) + `uo[3:0]` (4) = **12 output pins -> 600.0 Mbit/s**.
- **Total input pins (while QSPI active):** `uio[7:0]` (8) + `ui[1:0]` (2) = **10 input pins -> 500.0 Mbit/s**.
- **Total input pins (while QSPI idle / 1-bit SPI):** `uio[7:0]` (8) + `ui[4:0]` (5) = **13 input pins -> 650.0 Mbit/s**.
- **Simultaneous full-duplex pins (with QSPI active):** e.g., `uio[7:0]` (8-bit RX = 400 Mbit/s) + `ui[0]` (`RX_DV`) + `uo[3:0]` (4-bit TX = 200 Mbit/s) + `uo[4]` (`TX_EN`, idle/write) = **600.0 Mbit/s aggregate full-duplex**! Or `uio[3:0]` (4-bit RX = 200 Mbit/s) + `uio[7:4]` (4-bit TX = 200 Mbit/s) + `ui[0]` (`RX_DV`) + `uo[0..2]` (`TX_EN`, `RX_OK`, `RX_ERR`) = **400.0 Mbit/s full-duplex with 100% quad-read + quad-write coexistence**!

---

## 2. Hostport QSPI Sustained Ceiling (`src/pe_hostport.sv`)

The hostport (`pe_hostport.sv`) is a single half-duplex, source-synchronous SPI/QSPI slave with `SCK <= clk = 50.0 MHz`:

- **Quad data transfer rate:** 4 bits/SCK -> **8 SCK per 32-bit word**.
- **Internal `clk`-domain service cost:**
  - `WRITE_FIXED` (`0x4A`): `w_tog` toggles every 8 SCK -> 2-flop sync -> 1 `bus_we` cycle per 8 clocks (zero internal bottleneck).
  - `READ_FIXED` (`0x4B`): `r_tog` toggles every 8 SCK -> 2-flop sync -> `bus_commit` (1 clk) + `bus_snap` (1 clk) + `buf` capture (1 clk) = 3 cycles per 8 clocks (zero internal bottleneck; 2-word read-ahead hides CDC latency).
- **Transaction overhead (at `SCK = clk = 50 MHz`, `cs_setup = 1`, `cs_hold = 1`, `cs_gap = 4`):**
  - `WRITE_FIXED` of $N$ words: $1 + 8\text{ (cmd)} + 4\text{ (addr)} + 8N + 1 + 4 = 8N + 18$ clocks.
    - Effective sustained rate: $\frac{32N}{8N + 18} \times 50\text{ Mbit/s}$:
      - $N = 16$: $175.3\text{ Mbit/s}$
      - $N = 64$: $193.2\text{ Mbit/s}$
      - $N = 382$ (1518-byte Ethernet frame + 8B preamble): **$198.8\text{ Mbit/s}$**
      - $N \to \infty$: **$200.0\text{ Mbit/s}$ exact hard ceiling**.
  - `READ_FIXED` of $N$ words: $1 + 8\text{ (cmd)} + 4\text{ (addr)} + 8\text{ (dummy)} + 8N + 1 + 4 = 8N + 26$ clocks.
    - Effective sustained rate: $\frac{32N}{8N + 26} \times 50\text{ Mbit/s}$:
      - $N = 64$: $190.3\text{ Mbit/s}$
      - $N = 382$: **$198.3\text{ Mbit/s}$**
      - $N \to \infty$: **$200.0\text{ Mbit/s}$ exact hard ceiling**.

**Consequence (Fundamental Law of Frozen Silicon):**
- **Sustained host-coupled ceiling (uncompressible arbitrary data continuously crossing QSPI):** **$200.0\text{ Mbit/s}$** (half-duplex, 1 word per 8 clocks).
- Any wire rate $> 200.0\text{ Mbit/s}$ MUST therefore use one of:
  1. **Host-buffered burst-framed TX/RX** (pre-staged `FJOIN_TX` / multi-core RXF + live 200 Mbit/s QSPI refill/drain during the frame, pipelined across frames with IFG refill -> **400.0 Mbit/s** or **600.0 Mbit/s** wire rate per frame, up to **200.0 Mbit/s** continuous host-coupled average!).
  2. **Autonomous / cut-through on-chip protocol processing** (all 3 cores reading `pins_in` in parallel at 50 MHz -> **400.0 Mbit/s continuous RX** with real-time 96-bit hardware Fletcher-32 error detection + cut-through matching, verified over a finite 4,620 B multi-frame stream!).
  3. **Multi-core full-duplex / striped aggregation** (simultaneous TX + RX across independent pins owned by separate cores via `PIN_OWNER` -> **400.0 Mbit/s** or **600.0 Mbit/s** simultaneous wire rate!).

---

## 3. Multi-Core & FIFO Mechanics (`src/pe_chip.sv`, `src/pe_core.sv`, `src/pe_fifos.sv`)

Three crucial frozen-silicon superpowers unlock 200 -> 400 -> 600 Mbit/s:

### 3.1 Per-Pin `PIN_OWNER` Zero-Contention Striping (TX)
In `src/pe_chip.sv:197-200`, every pin $p \in [0, 31]$ has an independent 2-bit owner (`PIN_OWNER_LO/HI`). All 3 cores execute in lockstep at 50 MHz and update their owned pins on the exact same rising clock edge:
- **1-core 8-bit TX (`out pins, 8 side 1`):** Core 0 owns `uio[7:0]` + `uo[0]` (`TX_EN`). Using an unrolled `out pins, 8 side 1` slide in its 256-word SRAM bank with a single bank-relative `mov pc, r0` entry jump, Core 0 drives **any frame length 1..220 bytes** with **zero bubble cycles** at **400.0 Mbit/s**!
  - Pre-staged cushion (`FJOIN_TX` = 16 words + 1 OSR word): $17 \times 4 = 68$ bytes.
  - With simultaneous live QSPI `WRITE_FIXED` refill (1 word / 8 clks while core drains 1 word / 4 clks -> net drain 0.5 word / 4 clks = 1 word / 8 clks): max continuous burst without underrun is **$32\text{ words} = 128\text{ bytes}$** (e.g., 120-byte Ethernet frame + 8B preamble/SFD, or multiple 64B Ethernet frames back-to-back!).
- **2-core 4+4 striped 8-bit TX (`400.0 Mbit/s`):** Core 0 owns `uio[3:0]`, Core 1 owns `uio[7:4]`, Core 2 owns `uo[0]` (`TX_EN`).
  - Pre-staged cushion BEFORE QSPI starts: $(16 + 1) \times 2 = 34$ words = **136 bytes**!
  - With alternating 10–12 word QSPI `WRITE_FIXED` bursts during the frame: up to **~232 bytes** continuous at **400.0 Mbit/s**!
- **3-core 4+4+4 striped 12-bit TX (`600.0 Mbit/s`):** Core 0 owns `uio[3:0]`, Core 1 owns `uio[7:4]`, Core 2 owns `uo[3:0]` + `uo[4]` (`TX_EN`, valid since QSPI is in write/idle mode so `io_oe == 0`).
  - Pre-staged cushion BEFORE QSPI starts: $(16 + 1) \times 3 = 51$ words = **204 bytes** (136 clocks × 12 bits/clk = 1,632 bits) at **600.0 Mbit/s**!

### 3.2 Broadcast `pins_in` Multi-Core Phase-Interleaved Capture & Real-Time Integrity Verification (RX)
In `src/pe_chip.sv:113`, ALL 3 cores read the full 32-bit `pins_in` bus simultaneously with zero pin-ownership restriction:
- **1-core `SYNC_BYPASS` dual-age 4-bit RX (`200.0 Mbit/s` host-sustained):**
  - Wire `RXD[3:0]` to both `uio[3:0]` (2-flop sync, older nibble) and `uio[7:4]` (`SYNC_BYPASS = 0xF0`, 1-flop sync, newer nibble), and `RX_DV` to `ui[0]`.
  - One `in pins, 8` captures **2 consecutive nibbles (1 byte)** in 1 clock, leaving 1 free instruction per byte (4 free instructions per 32-bit word = 8 clocks)!
  - Produces **exact 1 word per 8 clocks = 200.0 Mbit/s** matching continuous QSPI `READ_FIXED` (`1 word / 8 clocks`) with full end-of-frame detection, overflow flag (`F_OVF`), and zero silent loss across full 1518-byte Ethernet frames!
- **3-core phase-interleaved 8-bit RX + Real-Time Hardware Fletcher-32×3 Verifier (`400.0 Mbit/s` continuous RX):**
  - Wire `RXD[7:0]` directly to `uio[7:0]` (NO doubled pads, NO `SYNC_BYPASS` required!) and `RX_DV` to `ui[0]`.
  - After SFD (`0xD5`), Core 0, Core 1, Core 2 stagger by 2 clocks each and run a **6-clock zero-bubble loop**:
    - 2 clocks `in pins, 8` -> 16-bit word in `ISR[15:0]`
    - `mov r0, isr` (1 clk)
    - `add r1, r0` (1 clk, Fletcher `sum1 mod 65536`)
    - `add r2, r1` (1 clk, Fletcher `sum2 mod 65536`)
    - `jmp pin RX_DV, loop` (1 clk)
  - Every single wire byte at **400.0 Mbit/s** is processed by exactly one lane in the 6-clock loop with **zero FIFO pressure** (verified over a finite 4,620 B multi-frame stream incl. 1518 B frames).
  - Appending 2 zero-residue Fletcher check words per lane (12 bytes = 2×6B trailer) provides a 96-bit aggregate hardware error-detection check (driving `(r1, r2)` to `(0, 0)` on intact frames and raising `uo[1] = FRAME_ERR` on single-bit flips — note a zero Fletcher residue detects errors like any finite checksum rather than mathematically proving every bit intact).
  - Simultaneously, header inspection fires `uo[2] = MATCH_HIT` in cut-through (**7 clocks = 140 ns core latency**, **9 clocks = 180 ns external-pin latency** including 2-flop input synchronizer)!
- **3-core block-interleaved 8-bit Raw Capture (`400.0 Mbit/s` full-byte capture into RX FIFOs):**
  - Each core captures 4 consecutive bytes (`in pins, 8` × 4 -> 32-bit autopush) every 12 clocks (8 free clocks per core for `RX_DV`, `rxf`, and counter!).
  - Captures **24 words = 96 bytes** losslessly into the 3 RX FIFOs with zero QSPI traffic during the frame (and ~160 bytes with live QSPI drain), verified byte-for-byte with IEEE 802.3 CRC-32 FCS!

---

## 4. Target Progression Ladder

| Tier | Entry | Target Wire Rate | Mode | Direction | Integrity Check |
|---|---|---|---|---|---|
| **T1** | `rmii_tx` | 100.0 Mbit/s | Host-sustained QSPI | TX (2-bit) | IEEE 802.3 CRC-32 FCS (1518B) |
| **T1** | `rmii_rx` | 100.0 Mbit/s | Host-sustained QSPI | RX (2-bit, dual-age) | IEEE 802.3 CRC-32 FCS (1518B + 64B) |
| **T1** | `rmii_match` | 100.0 Mbit/s | Autonomous cut-through | RX + trigger | EtherType + 16-bit threshold (200 ns latency) |
| **T2A** | `rmii_fd_200m` | 200.0 Mbit/s | Hybrid full-duplex (3 cores) | 100M TX + 100M RX + match | Dual IEEE 802.3 CRC-32 FCS + live match |
| **T2B** | `mii50_tx_200m` | 200.0 Mbit/s | Host-sustained QSPI | TX (4-bit) | IEEE 802.3 CRC-32 FCS (1518B, saturates QSPI) |
| **T2C** | `mii50_rx_200m` | 200.0 Mbit/s | Host-coupled batch (8f, 36-clk IFG) | RX (4-bit, dual-age) | IEEE 802.3 CRC-32 FCS (8f / 3,428B incl. zeros & 4× `0xBEEF`) |
| **T3A** | `gmii50_tx_400m` | **400.0 Mbit/s** | Host-pipelined burst (1c & 2c striped) | TX (8-bit) | IEEE 802.3 CRC-32 FCS (120B–224B frames + multi-frame) |
| **T3B** | `rx400_fletcher_match` | **400.0 Mbit/s** | **Autonomous continuous (finite 4,620 B test)** | RX (8-bit, 3c interleaved) | **96-bit HW Fletcher-32×3 + bit-flip negative test + cut-through match (1518B multi-frame)** |
| **T3C** | `rx400_capture` | **400.0 Mbit/s** | Host-drained burst (3c block-interleaved) | RX (8-bit) | Full byte capture + IEEE 802.3 CRC-32 FCS |
| **T3D** | `fd400_mii50` | **400.0 Mbit/s** | **Simultaneous full-duplex (3 cores)** | 200M TX + 200M RX | Independent TX CRC-32 + RX 64-bit HW Fletcher-32 |
| **T4+** | `tx600_striped12` | **600.0 Mbit/s** | Host-buffered burst (3c striped 12-bit) | TX (12-bit) | Framed 12-bit bus + IEEE 802.3 CRC-32 FCS (192B) |
| **T4+** | `fd600_8rx_4tx` | **600.0 Mbit/s** | Simultaneous full-duplex (3 cores) | 400M 8b RX + 200M 4b TX | Dual independent IEEE 802.3 CRC-32 FCS |
| **T5** | `tx750_15bit` | **750.0 Mbit/s** *(1.071G @ 71.4M typ)* | In-band self-delimited burst (all 15 output pins) | TX (15-bit) | 8-beat 15b Sync/SFD + IEEE 802.3 CRC-32 FCS (2×105B) |
| **T5** | `fd1000_20pin` | **1,000.0 Mbit/s** *(1.429G @ 71.4M typ)* | Full-duplex 100% silicon I/O (all 20 protocol pins!) | 750M 15b TX + 250M 5b RX | Dual independent IEEE 802.3 CRC-32 FCS + 48-clk exact overlap |
