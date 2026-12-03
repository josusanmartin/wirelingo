# Wirelingo Speed Challenge — Engineering Lab Notebook

Chronological log of hypotheses, physical limits discovered, failures caught and resolved, and verified **Gate 1 → Gate 2 → Gate 3 (50.0 MHz post-layout slow-corner `ttihp27a` SDF, `nom_slow_1p08V_125C`)** breakthroughs on the **100% hash-locked frozen 3-core ASIC** (`src/` SHA-256 verified before every run).

---

## Entry 0 — Frozen Silicon Audit & Exact Physical Ceilings (`THEORY.md`)

**Date:** 2026-12-02
**Hypothesis:** Before writing firmware, extract every hard resource boundary from `src/*.sv` so every optimization targets the true bottleneck.

### Discoveries from Frozen RTL
1. **True Pinout (`src/project.v`, `src/pe_chip.sv`):**
   - `uo_out[7]` is permanently wired to host SPI MISO (`io_out[3]`) and is never core-driven. Cores drive `uo[6:0]` (`P8..P14`), where `uo[3:0]` is always free and `uo[6:4]` is free whenever `io_oe == 0` (idle, 1-bit SPI, or quad write).
   - **`uio[7:0]` (`P0..P7`) is an 8-bit contiguous bidirectional port 100% disjoint from QSPI!** That is the exact physical bus for 8-bit SDR **400.0 Mbit/s** TX or RX with full QSPI coexistence.
   - Combined output width during quad-write/idle: `uio[7:0]` (8) + `uo[6:0]` (7) = **15 pins (750.0 Mbit/s raw)**. Clean nibble-aligned striped width: **12 data bits (`uio[7:0]` + `uo[3:0]`) = 600.0 Mbit/s** + `uo[4]` (`TX_EN`).
2. **Hard Hostport Ceiling (`src/pe_hostport.sv`):**
   - Quad SPI transfers 4 bits/SCK at `SCK <= clk = 50.0 MHz` -> **1 word (32 bits) per 8 clocks = 200.0 Mbit/s** absolute half-duplex ceiling (`198.8 Mbit/s` for a 1518B `WRITE_FIXED` burst with 18-clk header/gap; `198.3 Mbit/s` for `READ_FIXED` with 26-clk header/gap).
   - Therefore, **200.0 Mbit/s** is the hard physical limit for continuous uncompressible host-to-wire streaming; **400–600 Mbit/s** requires host-pipelined `FJOIN_TX`/multi-core RXF bursts, autonomous continuous multi-core streaming/verification, or simultaneous multi-core full-duplex operation.
3. **Key Architectural Superpowers Used:**
   - **Per-pin `PIN_OWNER` (`0x0805/0x0806`):** All 3 cores drive disjoint pin subsets simultaneously on the exact same 20 ns rising clock edge.
   - **Broadcast `pins_in`:** All 3 cores read all 32 logical pins simultaneously on every clock edge with zero ownership conflict -> enables 2-way and 3-way phase-interleaved RX with zero extra pads!
   - **v0.3 bank-relative computed jump (`mov pc, r0`) + 256-word SRAM banks:** Unrolled `out pins, 4` slides emit arbitrary frame lengths with zero loop overhead and zero bubble cycles.
   - **Zero-cycle `.wrap_target .. .wrap` hardware loop:** Frees 1 instruction per loop iteration — the exact cycle needed for 6-clock 3-core 400 Mbit/s Fletcher-32 verification and 8-clock 200 Mbit/s dual-age RX!

---

## Entry 1 — Harness Calibration & Tier 1 Baseline (`100.0 Mbit/s` RMII)

**Challengers:** `rmii_tx_100m`, `rmii_rx_100m`, `rmii_match_100m` (wrapping existing `firmware/rmii_*.pasm`).

### Harness Engineering Notes
- **Hash-lock verification caught a 1-character typo** in the initial manifest draft (`src/project.v`), confirming mechanical tamper rejection works before any scoring runs.
- **Gate 3 SDF speed & accuracy:**
  - Prepared via `flow/sdf_prep.py` on `ttihp27a-rel1` `runs/wokwi/final/` (`netlist 38deb232f35d7ca0`, `nom_slow_1p08V_125C`): 84,835 combinational net delays folded (`<= 0.004 ns` rise/fall diff), **10,754 sequential/latch/clock-gate/SRAM `INTERCONNECT` entries preserved intact**, zero SDF/VPI annotation errors (aside from the two standard Icarus SDF header lines for unpopulated min/max voltage/temperature fields).
  - Because `vvp`'s `$sdf_annotate` linearly scans the flat 60k-cell scope for each kept `INTERCONNECT`, SDF startup takes ~11–14 min per `vvp` process while cycle simulation runs at ~13–20 cycles/sec.
  - Added compiled `sim.vvp` caching + `--jobs N` parallel workers + `--batch-size B` multi-challenger batching to `bench_speed.py`, cutting full-suite Gate 3 wall-clock time by ~9×.
- **Shared `ui_in` driver (`UiShared`):** Discovered that `test/test.py`'s `QuadSpi` cached `ui_in` locally and would clobber concurrent external drivers on `ui[1:0]`. Built `UiShared` in `rtl_helpers.py` so `ui[7:2]` (QSPI) and `ui[1:0]` (`RX_DV`) never collide.
- **Results (Gate 1 → Gate 2 → Gate 3 Slow-Corner `ttihp27a-rel1` SDF):**
  - `rmii_tx_100m`: **100.0 Mbit/s** wire / **98.3 Mbit/s** payload / **161.2 Mbit/s** measured host (2 frames: 1518B + 64B zeros, IEEE 802.3 CRC-32 FCS) — **G3 PASS**.
  - `rmii_rx_100m`: **100.0 Mbit/s** wire / **98.3 Mbit/s** payload / **92.4 Mbit/s** measured elapsed host (2 frames: 1518B + 64B zeros, `SYNC_BYPASS=0x0C`, zero `F_OVF`) — **G3 PASS**.
  - `rmii_match_100m`: **100.0 Mbit/s** cut-through matcher (3 frames, exact 10-clock / 200 ns reaction latency + FIFO hit log) — **G3 PASS**.

---

## Entry 2 — Tier 2 (`200.0 Mbit/s`): Saturating the Physical QSPI Hostport Ceiling

**Goal:** Double wire rate from 100 → 200 Mbit/s across TX, RX, and simultaneous full-duplex.

### Breakthroughs & Failures Resolved
1. **`mii50_tx_200m` (200.0 Mbit/s Sustained Host-Coupled 4-Bit Ethernet TX):**
   - Core 0 runs a 3-word `out pins, 4` loop (`autopull 32`, `FJOIN_TX = 16` words) on `uio[3:0]` = 1 word per 8 clocks; Core 1 runs a 10-word cycle-exact `TX_EN` controller on `uo[0]` using `wait 1 pin 15 timeout r0 side 1` (exact `N+1`-clock pulse!).
   - With 12 pre-filled words and one continuous `WRITE_FIXED` burst at `SCK = 50 MHz`, the FIFO stays rock-solid at level ~9/16 across the entire **1518B + 64B** Ethernet stream.
   - **Result:** **200.0 Mbit/s** wire / **196.3 Mbit/s** payload / **198.9 Mbit/s** sustained host QSPI (**99.45% of the theoretical 200.0 Mbit/s QSPI ceiling!**) — **G1, G2, and G3 Slow-Corner SDF PASS** on the first run!
2. **`mii50_rx_200m` (200.0 Mbit/s 4-Bit Ethernet RX, Tested 8-Frame / 36-Clock-IFG Batch):**
   - Wired `RXD[3:0]` to both `uio[3:0]` (2-flop, older/low nibble) and `uio[7:4]` (`SYNC_BYPASS = 0xF0`, 1-flop, newer/high nibble), with `RX_DV` on `ui[0]`.
   - One `in pins, 8` captures an **already-unscrambled byte `{hi_nib, lo_nib}`** in 1 clock! Four `in pins, 8` instructions per 8 clocks (`autopush 32`) match QSPI `READ_FIXED` 1:1 with zero tag bits!
   - **Design trade-off caught:** Inside the 8-clock loop, 4 odd clocks must cover EOF detection (`end0`, `end1`, `end23`) AND `jmp rxf, overflow` (must check `rxf` before every autopush so RX never stalls silently!). Adding a 10-word byte counter on Core 1 watching the exact same `ui[0]`/`uio[3]` pins resolves all 4 length residues (`N % 4 ∈ {0, 1, 2, 3}`), verified on **1518B + 65B (odd!) + 64B (all zeros!) + 67B (odd!)**.
   - **Pre-push audit fix (out-of-band framing):** Cold signoff review flagged that the initial `0xBEEF0000` in-band trailer could collide with arbitrary user payload containing `0xBEEF`. Replaced with out-of-band `.side_set 1` `IRQ` on `uo[0]` + balanced `end1`/`end23` pulse-width framing, and added 4 valid-FCS `0xBEEF`/`0xA55A0001`-in-payload regression frames (`8f / 3,428 B`).
   - **Result:** **200.0 Mbit/s** wire / **189.5 Mbit/s** framed / **183.7 Mbit/s** measured elapsed host goodput (`200.0 Mbit/s` quad data-phase peak; 8 frames = 3,428B incl. 4 valid-FCS `0xBEEF`/`0xA55A0001` payload regression frames, zero `F_OVF`) — **G1, G2, and G3 Slow-Corner `ttihp27a-rel1` SDF PASS**!
3. **`rmii_fd_200m` (200.0 Mbit/s Full-Duplex 100BASE-TX RMII — All 3 Cores Concurrent):**
   - Core 0 = `rmii_rx` (100M RX), Core 1 = `rmii_tx` (100M TX), Core 2 = `rmii_match` (200 ns trigger), all running simultaneously.
   - **Failure caught in Gate 1:** Alternating 7-word TX writes (`74 clks`) + 26-clk `READ_FIXED` header = `100 clks` (`8.33 > 8` RXF words -> `F_OVF = 1`). Fixed by pre-staging 16 words in `FJOIN_TX` and sending a single 13-word TX refill burst (`122 clks`) timed during early RX so RXF0 peaks at `<= 6 < 8` words while TX and RX overlap for 164+ active wire cycles!
   - **Result:** **200.0 Mbit/s** aggregate full-duplex (dual CRC-32 FCS + 200 ns match + zero `F_OVF`) — **G1, G2, and G3 Slow-Corner SDF PASS**!

---

## Entry 3 — Tier 3 (`400.0 Mbit/s`): The Frozen-Silicon Breakthrough

**Goal:** Achieve and verify genuine, framed, integrity-checked **400.0 Mbit/s** at 50.0 MHz slow-corner SDF across TX, continuous RX, full-byte capture, and full-duplex!

### Breakthroughs & Failures Resolved
1. **`rx400_fletcher_match` (400.0 Mbit/s Continuous RX + 96-Bit HW Fletcher-32×3 + 180 ns Pin / 140 ns Core Cut-Through Match):**
   - **Key Insight:** All 3 cores read `uio[7:0]` (`RXD[7:0]`) and `ui[0]` (`RX_DV`) simultaneously with **zero `SYNC_BYPASS` pads** and **100% full QSPI coexistence**.
   - After SFD (`0xD5`, detected via `wait 1 pin 7` since lead `0x00` and preamble `0x55` have bit 7 = 0), Cores 0, 1, 2 stagger by 0, +2, +4 clocks and run a **6-clock zero-bubble `.wrap` loop**: 2× `in pins, 8`, `mov r0, isr`, `add r1, r0`, `add r2, r1`, `jmp !pin RX_DV, eof`.
   - **Subtle EOF edge case caught during design:** For a `6M`-byte frame (`RX_DV = 1` on `t = 1..6M`), Core 0/1 check `jmp !pin RX_DV, eof` at `clk 2` (`t = 6M+3` / `6M+5`) *before* modifying `(r1, r2)`, whereas Core 2's last word arrives at `t = 6M-1..6M` so placing `jmp !pin RX_DV, eof` at `clk 5` (`t = 6M+4`) exits right *after* folding the final word!
   - **Zero-Residue 96-Bit Error-Detection Check:** Each lane initializes non-zero distinct seeds `(0xCAFE^k, 0xBABE+k)` and computes Fletcher-32 mod 65536. Appending `c1 = (-s1 - s2) mod 65536`, `c2 = s2 mod 65536` per lane drives `(r1, r2) -> (0, 0)` on intact frames and detects bit flips across all 3 lanes (like any finite checksum, a zero Fletcher residue is strong error detection rather than a collision-free proof of every bit).
   - **Cut-Through Match Latency:** During `t = 1..4` (while waiting for Lane 2's first bytes 4..5!), Core 2 inspects bytes 0..1 (`Metric`) against a host-loaded threshold and raises `uo[2] = MATCH_HIT` via `side 1` at **7 clocks (140 ns) core latency / 9 clocks (180 ns) from external input pin** (including the 2-flop input synchronizer; gate test permits `<= 12` clocks).
   - **Verified Negative Tests:** Flipped 1 single bit in byte 777 of a 1518B frame in GL (plus 9 parametrized bit-flip positions across all 3 lanes & trailer bytes `[0, 1, 2, 3, 4, 5, 777, 1505, 1517]` in the model `test_speed_challenge.py`): hardware asserts `FRAME_ERR` (`uo[1]`) and `0xE000 | lane_mask` in RXF0 every time!
   - **Result:** **400.0 Mbit/s** continuous digital RX / **389.2 Mbit/s** framed rate (finite 4-frame test = 4,620B: 1518B valid + 1518B valid + 1518B corrupted negtest + 66B all-zeros) — **G1, G2, and G3 Slow-Corner SDF PASS**!
2. **`gmii50_tx_400m` (400.0 Mbit/s 8-Bit SDR Ethernet TX, Dual-Core Striped + Live QSPI Refill):**
   - Core 0 (`uio[3:0]`) and Core 1 (`uio[7:4]`) each run a 216-cycle unrolled `out pins, 4` slide entered via v0.3 bank-relative `mov pc, r0`; Core 2 drives cycle-exact `TX_EN` on `uo[0]`.
   - 184B Ethernet frame (+8B preamble = 192 wire bytes) exceeds the 120B pre-staged FIFO cushion and exercises **live 200 Mbit/s QSPI `WRITE_FIXED` refill mid-frame**, followed by pipelined 120B and 64B all-zero frames!
   - **Result:** **400.0 Mbit/s** wire / **375.5 Mbit/s** payload (3 frames, 368B, IEEE 802.3 CRC-32 FCS) — **G1, G2, and G3 Slow-Corner SDF PASS (`1157.2s`)**!
3. **`rx400_capture` (400.0 Mbit/s 8-Bit Full-Byte Lossless Ethernet Capture):**
   - 3 cores block-interleaved (4 bytes every 12 clocks each) capture **3 × 8 = 24 words = 96 bytes** losslessly into RXF0..2 with zero mid-frame QSPI traffic; `SYNC_BYPASS = 1 << 16` on `ui[0]` (`RX_DV`) makes EOF visible 1 clock early at `clk 11`.
   - **Failure caught in Gate 1:** On the 8th (final) word of a 96B frame, `RXF` became full (`8`) right before `clk 10: jmp rxf, overflow`, triggering a false overflow before `clk 11: jmp !pin RX_DV, armed`. Fixed in 1 instruction: `overflow:` checks `jmp !pin RX_DV, armed` at `clk 11` before asserting `F_OVF`, preserving exact 96B capacity while still flagging genuine `> 96B` overflows loudly!
   - **Result:** **400.0 Mbit/s** wire / **369.2 Mbit/s** payload (2×96B Ethernet frames incl. all-zero payload, IEEE 802.3 CRC-32 FCS) — **G1, G2, and G3 Slow-Corner SDF PASS (`1147.3s`)**!
4. **`fd400_mii50` (400.0 Mbit/s Simultaneous Full-Duplex MII-50):**
   - Core 0 transmits 4-bit Ethernet frames (112B + 64B zeros, IEEE 802.3 CRC-32, live QSPI refill) on `uio[7:4]` + `uo[0]` at **200.0 Mbit/s** WHILE Cores 1 & 2 simultaneously receive and 64-bit hardware Fletcher-32 verify 256B + 256B(bit-flipped negtest) + 64B frames on `uio[3:0]` + `ui[0]` at **200.0 Mbit/s** — **100% QSPI-coexistent**!
   - **Result:** **400.0 Mbit/s** simultaneous full-duplex (5 frames, 752B) — **G1, G2, and G3 Slow-Corner SDF PASS (`1175.2s`)**!

---

## Entry 4 — Tier 4 (`600.0 Mbit/s`): Pushing 1.5× Beyond 400 Mbit/s on Frozen Silicon

**Goal:** Push all the way to **12 active data bits/clock @ 50.0 MHz = 600.0 Mbit/s** with real framed CRC-32 protocols in both TX and simultaneous full-duplex!

1. **`tx600_striped12` (600.0 Mbit/s 3-Core Striped 12-Bit Framed Burst TX):**
   - Core 0 drives `D[3:0]` (`uio[3:0]`), Core 1 drives `D[7:4]` (`uio[7:4]`), Core 2 drives `D[11:8]` (`uo[3:0]`) + `TX_EN` (`uo[4]` via `side 1`, valid since QSPI is in write/idle mode where `io_oe == 0`).
   - All 3 cores fire in 1-clock lockstep via computed-jump `out pins, 4` slides (45 pre-staged payload words = **180 bytes / 120 12-bit beats per frame**), carrying 6B preamble/SFD + `"WL"` header + seq/len + 164B payload (pseudorandom + all-zero) + **IEEE 802.3 CRC-32 FCS**.
   - **Result:** **600.0 Mbit/s** wire / **580.0 Mbit/s** payload (2 frames, 348B payload, CRC-32 verified) — **G1, G2, and G3 Slow-Corner SDF PASS (`1165.8s`)**!
2. **`fd600_8rx_4tx` (600.0 Mbit/s Simultaneous Full-Duplex: 400M 8-Bit RX + 200M 4-Bit TX):**
   - Cores 0 & 1 run 2-core 4-on/4-off 8-bit capture on `uio[7:0]` + `ui[0]` (`400.0 Mbit/s` RX, full 64B Ethernet frames into RXF0+RXF1) WHILE Core 2 simultaneously transmits 64B Ethernet frames on `uo[3:0]` + `uo[4]` (`200.0 Mbit/s` TX, live QSPI write refill during the burst!).
   - Dual independent IEEE 802.3 CRC-32 FCS verified across 2 full-duplex rounds (incl. all-zero payloads)!
   - **Result:** **600.0 Mbit/s** simultaneous full-duplex (4 frames, 256B) — **G1, G2, and G3 Slow-Corner SDF PASS (`1155.1s`)**!

---

## Entry 5 — Unconfounded Gate 3 Negative Timing Control & Full-Suite `ttihp27a-rel1` Signoff

- **Unconfounded Negative Timing Control (`10.0 ns` / 100.0 MHz Core Clock on `nom_slow_1p08V_125C`):**
  - Executed `tx750_15bit` at `--clk-ns 10 --sck-ns 20 --ext-delay 1` against the exact authenticated `ttihp27a-rel1` netlist (`38deb232f35d7ca0…`) and slow-corner SDF (`efb02abe2c609896…`), keeping staging host SPI SCK at a conservative `20 ns` (`50 MHz`) so SPI setup does not confound the datapath test.
  - `$sdf_annotate` loaded cleanly (`rc=0`, only the two whitelisted Icarus header lines), `setup_dut` passed cleanly (`[setup_dut] PASS: chip_id=0x50453303 clk=10ns host_sck=20ns quad=True`, quad enable + IMEM load + SRAM/register setup all succeeded), and the 100 MHz datapath failed functionally (`AssertionError: uio[7:0] not driven during active 15-bit beat (oe=0x7f)`, `NEGCTRL_EXIT=1`), confirming back-annotated post-layout delays are actively enforced on the datapath.
- **Final Scoreboard Summary (14/14 challengers authenticated on `ttihp27a-rel1` 50.0 MHz Slow-Corner SDF, `efb02abe2c609896…`):**
  - **Sustained host-coupled ceiling achieved:** `200.0 Mbit/s` wire / `198.9 Mbit/s` host TX (`mii50_tx_200m`, 99.45% of QSPI ceiling) and `200.0 Mbit/s` wire / `183.7 Mbit/s` measured elapsed host RX (`mii50_rx_200m`, tested 8-frame / 3,428 B batch with 36-clk IFG incl. 4× `0xBEEF` payload regression frames; Core 1's 8-deep length FIFO is drained post-batch).
  - **Continuous digital wire rate achieved:** **`400.0 Mbit/s`** (`rx400_fletcher_match`, finite 4,620 B multi-frame test with 96-bit HW Fletcher-32×3 error detection + single-bit-flip negative proof in GL / 9 positions in model + 180 ns pin / 140 ns core cut-through trigger).
  - **Peak digital burst wire rates achieved (50 MHz slow SDF):** **`600.0 Mbit/s`** (`tx600_striped12` / `fd600_8rx_4tx`), **`750.0 Mbit/s`** (`tx750_15bit`, 593.75 Mbit/s app payload), and **`1,000.0 Mbit/s`** (`fd1000_20pin`, 48 simultaneous 20-pin clks = `0.96 µs`/round, 743.75 Mbit/s app payload active / ≈58 Mbit/s sustained full-round average).
- **Hygiene & Hash-Lock Checks:**
  - `src/` diff vs `158eb9d`: 0 lines changed; all **18** tracked `src/` files + full 64-hex netlist + date-normalized SDF + all 5 IHP PDK Verilog models verified before every Gate 3 run.
  - `bench/speed_challenge/test_speed_challenge.py`: **31/31 passed** (all 18 `src/` tamper tests, Gate 3 netlist/SDF/PDK tamper test, cached `annotate.sdf` tamper test, undriven zero-valued active-beat OE negative control, 4× `0xBEEF` payload frames, 9-position Fletcher bit-flip detection, non-trivial CRC-32 bit-flip assertions, and all 14 Gate 1 challengers).
  - `test/model/test_home_paths.py` + `test/model/test_private_hosts.py`: 0 hits across all tracked files.

---

## Entry 6 — Tier 5 (`750 Mbit/s` → `1.000 Gbit/s` @ 50 MHz Slow-Corner, and `1.071 / 1.429 Gbit/s` @ 71.43 MHz Typ-Corner!)

**Hypothesis:** All 20 protocol-accessible pins on the frozen silicon (`uio[7:0]` = 8b, `uo[6:0]` = 7b, `ui[4:0]` = 5b) map cleanly 1-to-1 onto our 3 cores (`Core 0 -> uio[7:0]`, `Core 1 -> uo[6:0]`, `Core 2 -> ui[4:0]`). Using in-band self-delimited framing (non-zero Sync/SFD + IEEE 802.3 CRC-32 FCS, idle `0`) eliminates dedicated `TX_EN`/`RX_DV` pins and hits **100.0% of the chip's physical I/O ceiling = `1,000.0 Mbit/s` (`1.000 Gbit/s`) at strictly `50.0 MHz` slow-corner signoff**!

### Engineering Notes & Edge Cases Caught
1. **`mov pindirs, ~null` for 8-bit `uio[7:0]` enable:** `set pindirs` is limited to 5 bits; `mov pindirs, ~null` drives all 8 `OUT_COUNT` pins in a single cycle.
2. **Exact 15-bit byte alignment (`105 bytes = 56 × 15 bits`):** 8-beat 15-bit preamble/SFD (`7 × 15'h5555 + 15'h7D55`) + 56 payload beats = 64 beats = **16 words** in Core 0 (`autopull 32`, 4×8b) and **16 words** in Core 1 (`autopull 28`, 4×7b) -> 105 exact bytes (`6B header + 95B payload + 4B IEEE 802.3 CRC-32`) with clean return to `15'h0000` on beat 64.
3. **All-zero payload overlap verification:** Measured simultaneous 20-pin overlap from exact decoded `[tx_start, tx_start+64)` vs `[rx_start, rx_start+48)` intervals (rather than non-zero pin activity), verifying all **48 consecutive clocks** of simultaneous 20-pin activity even during the all-`0x00` payload round!
4. **Cocotb sub-picosecond clock precision caught:** `14.285714 ns` fails cocotb's `1 ps` timescale rounding (`ValueError: Bad period`); switched typ-corner characterization to exact `14.0 ns` (`71.43 MHz`, `7000 ps` half-period — within the `13.69 ns` derived `clk` period from receipted `20.0 ns` typ slack `+6.31 ns` in `evidence/8x4-release-ttihp27a/hold-audit-0p25ns.txt`), keeping staging SPI SCK at `50.0 MHz` (`20.0 ns`, inside `+3.4809 ns` `sck` typ slack).

### Gate 3 Post-Layout `ttihp27a` SDF Results (`38deb232f35d7ca0`, zero X/Z, all 64 active beats OE-verified)
- **Official `50.0 MHz` Slow-Corner (`nom_slow_1p08V_125C`, `+0.0687 ns` non-latch STA slack):**
  - `tx750_15bit`: **`750.0 Mbit/s`** wire / **`656.2 Mbit/s`** framed (`593.8 Mbit/s` app payload, 2f / 210B, 100% of 15 output pins, IEEE 802.3 CRC-32) — **G3 PASS**.
  - `fd1000_20pin`: **`1,000.0 Mbit/s` (`1.000 Gbit/s`)** wire / **`843.8 Mbit/s`** framed (`743.8 Mbit/s` app payload, 4f / 270B, 100% of all 20 protocol pins active simultaneously for 48 clocks/round, dual IEEE 802.3 CRC-32) — **G3 PASS**.
- **Secondary `71.43 MHz` Typical-Corner (`nom_typ_1p20V_25C`, 1.20 V, 25°C; `+3.4809 ns` `sck` / `+6.31 ns` `clk` STA slack at `20.0 ns`):**
  - `tx750_15bit` @ `71.43 MHz`: **`1,071.4 Mbit/s` (`1.071 Gbit/s`) SINGLE-DIRECTION** wire / **`937.5 Mbit/s`** framed — **G3 Typ SDF PASS**.
  - `fd1000_20pin` @ `71.43 MHz`: **`1,428.6 Mbit/s` (`1.429 Gbit/s`) FULL-DUPLEX** wire / **`1,205.4 Mbit/s`** framed — **G3 Typ SDF PASS**.
