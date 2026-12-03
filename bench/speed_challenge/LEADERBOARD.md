# Wirelingo Frozen-Silicon Speed Challenge Leaderboard

All entries run on the **100% hash-locked frozen 50.0 MHz `ttihp27a` 3-core ASIC** (all 18 tracked `src/` files, full release netlist `38deb232…`, date-normalized SDF corner, and all 5 IHP SG13CMOS5L PDK Verilog models SHA-256 verified before every Gate 3 run).
Every entry moves **framed, independently verified digital protocol data** with real integrity checks (IEEE 802.3 CRC-32 FCS or 96-bit HW Fletcher-32×3 error detection + bit-flip negative test) and **zero X/Z** on active outputs in Gate 2/3. These are digital model/RTL/SDF results (silicon is unfabricated; external pad timing is unmeasured).

> **Metric definitions & simulator limits (important):**
> - **Active Wire Rate (Mbit/s):** Digital pin bit rate during the active burst or continuous stream (`bus_width × clock_mhz`). For burst modes (`tx600`, `tx750_15bit`, `fd1000_20pin`), this excludes host FIFO staging/refill/drain intervals (`fd1000_20pin` overlaps all 20 pins for `48` simultaneous clocks = `0.96 µs` per round; averaged over a full staging + burst + drain round of ~926 clocks, sustained round average is ≈58 Mbit/s).
> - **Framed Rate (Mbit/s):** Total verified framed bytes (header + application payload + FCS) over the active wire window. Application-payload-only goodput over the same active window is `593.75 Mbit/s` for `tx750_15bit` and `743.75 Mbit/s` aggregate for `fd1000_20pin` (also recorded in `leaderboard.json`).
> - **Host QSPI (Mbit/s):** Measured delivered verified bytes over elapsed host QSPI transaction clocks (not synthetic constants and not just the 200 Mbit/s quad data-phase peak).
> - **Icarus SDF limit:** `flow/sdf_prep.py` preserves all sequential, latch, clock-gate, and SRAM interconnect delays, but Icarus Verilog drops `3,964` `TIMINGCHECK` setup/hold blocks; static setup/hold closure is established separately by OpenSTA (`+0.0687 ns` slow setup, `+0.0757 ns` fast hold at `0.25 ns` uncertainty).

## Official 50.0 MHz Slow-Corner Digital Leaderboard

| Rank | Tier | Entry | Active Wire (Mbit/s) | Framed Rate (Mbit/s) | Host QSPI (Mbit/s) | Mode | Dir | Width | Cores | IMEM | Verified | Integrity Check | Highest Gate |
|---:|:---:|---|---:|---:|---:|---|---|---:|---:|---:|---|---|---|
| 1 | T5 | `fd1000_20pin` — 1.000 Gbit/s Digital Burst Full-Duplex 20-Pin Engine (15b TX + 5b RX) | **1000.0** | 843.8 | 0 (auton/buf) | `hybrid` | `full_duplex` | 20b | 3 | 192w | 4f / 270B (2.6 us) | Dual independent IEEE 802.3 CRC-32 FCS (2x105B 15b TX + 2x30B 5b RX) + 48-clk (0.96 us) 20-pin overlap/round | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 2 | T5 | `tx750_15bit` — 750 Mbit/s Digital Burst 15-Bit In-Band Framed TX (15 Output Pins) | **750.0** | 656.2 | 0 (auton/buf) | `host_pipelined_burst` | `tx` | 15b | 2 | 140w | 2f / 210B (2.6 us) | In-band 8-beat 15b preamble/SFD + WL header + IEEE 802.3 CRC-32 FCS (2x105B, incl. zeros) | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 3 | T4 | `tx600_striped12` — 600 Mbit/s 3-Core Striped 12-Bit Framed Burst TX | **600.0** | 580.0 | 0 (auton/buf) | `host_pipelined_burst` | `tx` | 12b | 3 | 498w | 2f / 348B (4.8 us) | 6B preamble/SFD + WL header + IEEE 802.3 CRC-32 FCS across 12-bit bus (2x180B) | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 4 | T4 | `fd600_8rx_4tx` — 600 Mbit/s Simultaneous Full-Duplex (400M 8-Bit RX + 200M 4-Bit TX) | **600.0** | 355.6 | 0 (auton/buf) | `hybrid` | `full_duplex` | 12b | 3 | 193w | 4f / 256B (5.8 us) | Dual independent IEEE 802.3 CRC-32 FCS (400M 8b RX + 200M 4b TX, 2 rounds) + overlap assert + zero F_OVF | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 5 | T3 | `rx400_fletcher_match` — 400 Mbit/s Continuous 8-Bit RX + 96-Bit HW Fletcher-32x3 + 180ns Pin Match | **400.0** | 389.2 | 0 (auton/buf) | `autonomous_continuous` | `rx` | 8b | 3 | 94w | 4f / 4620B (95.0 us) | 96-bit HW Fletcher-32x3 error detection (4,620B finite test) + 1-bit flip negtest + cut-through match | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 6 | T3 | `gmii50_tx_400m` — 400 Mbit/s GMII-50 8-Bit Ethernet TX (Dual-Core Striped + Live QSPI Refill) | **400.0** | 375.5 | 89.5 | `host_pipelined_burst` | `tx` | 8b | 3 | 450w | 3f / 368B (7.8 us) | IEEE 802.3 CRC-32 FCS + preamble/SFD + unbroken TX_EN (184B+120B+64B zeros) | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 7 | T3 | `rx400_capture` — 400 Mbit/s 8-Bit Full-Byte Ethernet Capture (3-Core Block-Interleaved) | **400.0** | 369.2 | 0 (auton/buf) | `autonomous_burst` | `rx` | 8b | 3 | 41w | 2f / 192B (4.2 us) | Byte-exact 96B Ethernet capture x2 (incl. all-0 payload) + IEEE 802.3 CRC-32 FCS + zero F_OVF | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 8 | T3 | `fd400_mii50` — 400 Mbit/s Simultaneous Full-Duplex MII-50 (200M TX + 200M Verified RX) | **400.0** | 238.0 | 79.8 | `hybrid` | `full_duplex` | 8b | 3 | 304w | 5f / 752B (25.3 us) | TX IEEE 802.3 CRC-32 FCS + RX 64-bit HW Fletcher-32x2 + 1-bit flip negtest + overlap assert | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 9 | T2 | `mii50_tx_200m` — 200 Mbit/s MII-50 4-Bit Ethernet TX (QSPI-Saturated) | **200.0** | 196.3 | 198.9 | `host_sustained` | `tx` | 4b | 2 | 13w | 2f / 1582B (64.5 us) | IEEE 802.3 CRC-32 FCS + preamble/SFD + exact IFG + unbroken TX_EN | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 10 | T2 | `mii50_rx_200m` — 200 Mbit/s MII-50 4-Bit Ethernet RX (SYNC_BYPASS, All Phases + 0xBEEF Payload Regression) | **200.0** | 189.5 | 183.7 | `host_sustained` | `rx` | 4b | 2 | 44w | 8f / 3428B (144.7 us) | IEEE 802.3 CRC-32 FCS across N%4=0,1,2,3 incl. zeros + 4x 0xBEEF/0xA55A payload frames + zero F_OVF | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 11 | T2 | `rmii_fd_200m` — 200 Mbit/s Full-Duplex 100BASE-TX RMII (TX + RX + 200ns Match) | **200.0** | 112.7 | 86.5 | `hybrid` | `full_duplex` | 4b | 3 | 96w | 3f / 320B (22.7 us) | Dual IEEE 802.3 CRC-32 FCS (TX+RX) + 10-clk HW cut-through match + overlap assert + zero F_OVF | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 12 | T1 | `rmii_rx_100m` — 100BASE-TX RMII Ethernet RX (1518B+64B, SYNC_BYPASS) | **100.0** | 98.3 | 92.4 | `host_sustained` | `rx` | 2b | 1 | 55w | 2f / 1582B (128.8 us) | IEEE 802.3 CRC-32 FCS + CRS_DV toggle + zero F_OVF + word-count trailer | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 13 | T1 | `rmii_tx_100m` — 100BASE-TX RMII Ethernet TX (1518B+64B) | **100.0** | 98.3 | 161.2 | `host_sustained` | `tx` | 2b | 1 | 1w | 2f / 1582B (128.8 us) | IEEE 802.3 CRC-32 FCS + preamble/SFD + unbroken TX_EN | **G3: 50 MHz Slow-Corner ttihp27a SDF** |
| 14 | T1 | `rmii_match_100m` — 100BASE-TX RMII Cut-Through Matcher (200 ns latency) | **100.0** | 80.0 | 0 (auton/buf) | `autonomous_continuous` | `cut_through` | 2b | 1 | 40w | 3f / 192B (19.2 us) | Exact 10-clk (200 ns) cut-through EtherType+threshold trigger + FIFO hit log | **G3: 50 MHz Slow-Corner ttihp27a SDF** |

## Pinout, Coexistence & Reproducibility Details

| Entry | Pins Used | QSPI Coexistence | SCK (MHz) | Period (ns) | SDF Corner | Netlist SHA-256 (16) | SDF Norm SHA-256 (16) | Notes |
|---|---|---|---:|---:|---|---|---|---|
| `fd1000_20pin` | `uio[7:0]+uo[6:0] (750M 15b TX), ui[4:0] (250M 5b RX) — 20 protocol pins` | `qspi_idle` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Digital burst (48 simultaneous clks = 0.96 us/round, excl. host refill/drain): 843.75M framed / 743.75M app payload at 50 MHz |
| `tx750_15bit` | `uio[7:0] (D[7:0]), uo[6:0] (D[14:8]) — 15 output pins` | `qspi_write_idle` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Digital burst (64 clks/frame, excl. host staging): 656.25M framed / 593.75M app payload at 50 MHz slow SDF |
| `tx600_striped12` | `uio[7:0] (D[7:0]), uo[3:0] (D[11:8]), uo[4] (TX_EN)` | `qspi_write_idle` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | 3 cores lockstep via PIN_OWNER + computed-jump slides (45 pre-staged payload words = 180B/frame @ 600.0 Mbit/s!) |
| `fd600_8rx_4tx` | `uio[7:0]+ui[0] (400M RX), uo[3:0]+uo[4] (200M TX)` | `qspi_write_idle` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | C0+C1 capture 64B @ 400M RX while C2 transmits 64B @ 200M TX ([73, 73] clks verified overlap/round) |
| `rx400_fletcher_match` | `uio[7:0] (RXD[7:0]), ui[0] (RX_DV), uo[2:0] (OK, ERR, HIT)` | `full_qspi` | 0.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Continuous 6-clk loop (400M digital RX, zero SYNC_BYPASS): 9-clk (180ns) external-pin / 7-clk core match latency |
| `gmii50_tx_400m` | `uio[7:0] (TXD[7:0]), uo[0] (TX_EN)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | C0(uio[3:0])+C1(uio[7:4]) computed-jump slides + C2 lockstep TX_EN; 192B burst uses live mid-frame QSPI refill |
| `rx400_capture` | `uio[7:0] (RXD[7:0]), ui[0] (RX_DV, SYNC_BYPASS)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | 3 cores x 8w RXF = 96B lossless raw capture at 400.0 Mbit/s with zero mid-frame QSPI traffic; drained lazily |
| `fd400_mii50` | `uio[7:4]+uo[0] (200M TX), uio[3:0]+ui[0]+uo[2:1] (200M RX)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Simultaneous 200M TX (C0, live QSPI) + 200M RX (C1+C2, zero SYNC_BYPASS), 384 clks verified overlap |
| `mii50_tx_200m` | `uio[3:0] (TXD[3:0]), uo[0] (TX_EN)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Core 0 out pins,4 (1 word/8 clks) + Core 1 cycle-exact TX_EN; saturates 99%+ of 200 Mbit/s QSPI ceiling |
| `mii50_rx_200m` | `uio[7:0] (RXD[3:0] doubled), ui[0] (RX_DV), uo[0] (IRQ)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Out-of-band IRQ pulse-width framing + Core 1 exact length (tested 8-frame batch / 36-clk IFG; 8-deep len FIFO drained post-batch) |
| `rmii_fd_200m` | `uio[4:0] (RXD/CRS), uo[2:0] (TXD/TX_EN), uo[3] (HIT)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | All 3 cores concurrent (200 clks exact TX/RX overlap): C0 100M RX + C1 100M TX + C2 200ns match |
| `rmii_rx_100m` | `uio[4:0] (RXD0/1 doubled + CRS_DV), V7` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | Dual-age SYNC_BYPASS=0x0C captures 2 dibits/instr; live QSPI drain sustains 1518B+64B@MIN_GAP |
| `rmii_tx_100m` | `uo[2:0] (TXD0, TXD1, TX_EN)` | `full_qspi` | 50.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | 1-instr out pins,3 (30b autopull, FJOIN_TX=16w); 9w QSPI WRITE_FIXED bursts @ 10 clk/w (160 Mbit/s host) |
| `rmii_match_100m` | `uio[1:0], uio[4] (RXD0/1, CRS_DV); uo[3] (HIT)` | `full_qspi` | 0.0 | 20 | `nom_slow_1p08V_125C` | `38deb232f35d7ca0` | `efb02abe2c609896` | 10-clock reaction (2-flop sync + 8 instrs) before frame end; 2 hits + 1 reject verified |

## Secondary Appendix: Typical-Silicon Room-Temp Characterization (`nom_typ_1p20V_25C`)

> **Note:** Separate from the official `50.0 MHz` slow-corner Tapeout signoff table above.
> Post-PnR OpenSTA on `ttihp27a-rel1` (`38deb232f35d7ca0…`) closes `nom_typ_1p20V_25C` (1.20 V, 25°C) at `20.0 ns` with `+3.4809 ns` non-latch slack on `uo_out[7]` / `sck` (`evidence/8x4-release-ttihp27a/sta-nonlatch-50mhz.txt`) and `+6.31 ns` on `clk` (`evidence/8x4-release-ttihp27a/hold-audit-0p25ns.txt`; derived `20.0 − 6.31 = 13.69 ns` / `73.0 MHz`, not a separate 14 ns STA run).
> Verified below in digital `14.0 ns` (`71.43 MHz`) typical-corner burst simulations with staging host SCK kept at `50.0 MHz` (`20.0 ns`).

| Entry | Period (ns) | Clock (MHz) | Active Burst (Mbit/s) | Framed Rate (Mbit/s) | Dir | Width | Verified | SDF Corner | Netlist SHA-256 (16) | Repro Command |
|---|---:|---:|---:|---:|---|---:|---|---|---|---|
| `fd1000_20pin` — 1.000 Gbit/s Digital Burst Full-Duplex 20-Pin Engine (15b TX + 5b RX) | 14 | 71.43 | **1428.6** | 1205.4 | `full_duplex` | 20b | 4f / 270B | `nom_typ_1p20V_25C` | `38deb232f35d7ca0` | `python3 bench/speed_challenge/bench_speed.py --challenger fd1000_20pin --gate 3 --corner typ --clk-ns 14 --run-dir <ttihp27a-run-dir>` |
| `tx750_15bit` — 750 Mbit/s Digital Burst 15-Bit In-Band Framed TX (15 Output Pins) | 14 | 71.43 | **1071.4** | 937.5 | `tx` | 15b | 2f / 210B | `nom_typ_1p20V_25C` | `38deb232f35d7ca0` | `python3 bench/speed_challenge/bench_speed.py --challenger tx750_15bit --gate 3 --corner typ --clk-ns 14 --run-dir <ttihp27a-run-dir>` |

## Reproduce

```bash
# Gate 1 (Python cycle model, <1 s per entry):
python3 bench/speed_challenge/bench_speed.py --challenger all --gate 1

# Gate 2 (50 MHz Frozen RTL, Icarus + cocotb):
python3 bench/speed_challenge/bench_speed.py --challenger all --gate 2

# Gate 3 (50 MHz Post-Layout Slow-Corner ttihp27a SDF via flow/sdf_prep.py):
python3 bench/speed_challenge/bench_speed.py --challenger all --gate 3 --run-dir <ttihp27a-run-dir>
```
