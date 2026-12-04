/* Immutable recorded post-PnR signoff and slow-corner SDF simulation receipts
 * for the frozen Wirelingo ttihp27a-rel1 release (netlist 38deb232…).
 *
 * Strictly separated from live ideal-clock OCaml/JS simulation in Tabs 1 & 2.
 * Zero external fetches — works identically via file:// and HTTP.
 */
"use strict";

window.WIRELINGO_TTIHP27A_EVIDENCE = Object.freeze({
  schemaVersion: "wirelingo-ttihp27a-evidence-v1",
  epistemicNote:
    "Wirelingo has not been fabricated. Every figure below comes from authenticated post-PnR OpenSTA, Yosys/ABC (&cec) formal netlist equivalence, Tiny Tapeout precheck, or Icarus+cocotb slow-corner SDF gate-level simulations on the frozen ttihp27a-rel1 release — never synthesized by the browser JS cycle model.",
  viewer3dUrl: "https://josusanmartin.com/wirelingo/",
  release: {
    shuttle: "Tiny Tapeout ttihp27a",
    pdk: "IHP SG13CMOS5L 130 nm (89d42ee6)",
    flow: "LibreLane 3.1.0.dev4 · preset rt10-8x4-ttihp27a · zero timing waivers",
    tiles: "8×4 tiles · 1,724.16 × 710.64 µm (1.225 mm²)",
    chipId: "0x50453303",
    sram: "3 × 256 × 32-bit private SRAM macros (768 words total)",
    srcTreeSha1: "854166a298085374f38f354806a11ab706dabdb4",
    shippingCommit: "55a7710fe7cb61201b8356ec50e93a1dc86073b2",
    netlistSha256: "38deb232f35d7ca09745efc0ba0fa704923ee81f4925746bcc12c2ad0d9da71a",
    gdsNormSha256: "912e91f48677d4c2a6f995395f7d15be08f5c70ebd15271a2c68835a229ec109",
    slowSdfSha256: "efb02abe2c609896e96c30603a03e9e37886b0136b1032c7540647b266bb5b1c",
    typSdfSha256: "55ad7f540522752b967ad717697dcad3aea32cbad6a90a4117f9fbac2073406e",
    fastSdfSha256: "180742ee455e73365ca71a5ad01642318697d40322250231dc8c296baf96dfe7",
    reproducibility: "3-way bit-exact clean hardens: cand1 == rel1 == rel2",
    ciRunId: "47189724107",
    ttSubmissionArtifact: "15788702750",
    gdsLogsArtifact: "15788942268",
    physical: {
      stdcells: "43,427 (55.2% stdcell / 60.7% incl. 3 SRAM macros)",
      seqCells: "3,882 sequential · 79 ICGs · 64 late-clock output/OE regs",
      wirelength: "2.669 m routed · 344,621 vias",
      power: "15.71 mW total · 34.1 µW leakage · 0.417 mV worst IR drop",
    },
  },
  signoffCorners: [
    {
      corner: "nom_slow_1p08V_125C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+0.0687 ns (_52701_/D)",
      hold10: "+0.7609 ns",
      hold25: "+0.6109 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
    {
      corner: "nom_slow_1p08V_125C",
      clock: "48.0 MHz (20.832 ns)",
      setupSlack: "+0.9007 ns (_52701_/D)",
      hold10: "+0.7609 ns",
      hold25: "+0.6109 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
    {
      corner: "nom_typ_1p20V_25C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+3.4809 ns (sck) / +6.31 ns (clk)",
      hold10: "+0.4336 ns",
      hold25: "+0.2836 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
    {
      corner: "nom_fast_1p32V_m40C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+3.8998 ns (sck) / +6.20 ns (clk)",
      hold10: "+0.2257 ns",
      hold25: "+0.0757 ns (_52750_/D)",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
  ],
  gatesSummary: [
    { label: "Tiny Tapeout Precheck", value: "10 / 10 PASS", detail: "SG13CMOS5L KLayout DRC + yowasp-yosys syntax (PnR LVS/Antenna 0/0)" },
    { label: "Formal Netlist Equiv", value: "10,754 / 10,754", detail: "Yosys/ABC (&cec) VERDICT: EQUIVALENT · 0 unproven · 9/9 planted mutants caught" },
    { label: "Extended Functional GL", value: "83 / 83 PASS", detail: "cocotb on netlist 38deb232… incl. native sigrok-cli decoders" },
    { label: "Release Qualification", value: "9 / 9 JOBS PASS", detail: "RELEASE PASSED (SDF profile v2, slow target 50 MHz)" },
  ],
  experiments: [
    {
      id: "pulse-teach",
      title: "Pulse-Teach Holdout (Seed 879826646236892377)",
      badge: "8/8 Valid · 18/18 Silent · 280 ps",
      corner: "ttihp27a-rel1 · nom_slow_1p08V_125C @ 48 MHz",
      sourceRef: "evidence/8x4-release-ttihp27a/pulse-teach-holdout/slow-sdf/pulse_exchange.json",
      summary:
        "Reviewer-selected holdout seed above JS Number.MAX_SAFE_INTEGER (2⁵³). Core 0 captures unknown pulse sensors via la_capture.pasm; OCaml/Python compiles standalone Core 1 recognizers (47w Sensor A, 45w Sensor B); host SPI goes idle.",
      metrics: [
        { k: "Valid Replies", v: "8 / 8 PASS" },
        { k: "Adversarial Rejects", v: "18 / 18 SILENT" },
        { k: "Max Reply-Width Err", v: "280 ps (slow SDF) / 0 ps (RTL)" },
        { k: "Sensor A / B SRAM", v: "47/256w (9e39cfd6…) · 45/256w (4b57bbf6…)" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377 --release-artifact wirelingo-submission --pdk-root wirelingo-pdk --sdf slow.sdf --corner slow --out out-pulse-slow",
    },
    {
      id: "live-reload",
      title: "Live Core-2 Hot-Swap (SENT ↔ UART) Under Load",
      badge: "280 ps UART · 0 ps SCL",
      corner: "ttihp27a-rel1 · nom_slow_1p08V_125C @ 48 MHz",
      sourceRef: "docs/live-reload.md (replayed on ttihp27a-rel1 netlist 38deb232… / slow SDF efb02abe…)",
      summary:
        "Private 256-word SRAM banks let the host halt and reprogram Core 2 live over SPI (77w SAE J2716 SENT in 414.9 µs, then back to 14w UART in 78.9 µs) with zero stalls on Core 0 (8N1 UART TX) or Core 1 (I²C EEPROM reads).",
      metrics: [
        { k: "Core 0 UART Error", v: "280 ps (< 2.7% of 10,416 ps limit)" },
        { k: "Core 1 I²C SCL Error", v: "0 ps (both EEPROM reads)" },
        { k: "Core 2 Hot-Swap 1", v: "77w SENT loaded in 414.9 µs" },
        { k: "Core 2 Hot-Swap 2", v: "14w UART restored in 78.9 µs" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo live-reload --release-artifact wirelingo-submission --pdk-root wirelingo-pdk --sdf slow.sdf --corner slow --out out-reload-slow",
    },
    {
      id: "cold-bmc8",
      title: "Cold BMC-8 Unseen Framing Challenge (AI-Authored, Team-Attested)",
      badge: "12/12 Pos · 8/8 Neg · 19.9855–20.0027 µs",
      corner: "ttihp27a-rel1 · nom_slow_1p08V_125C @ 48 MHz",
      sourceRef: "docs/cold-bmc8/receipts/gl_slow_sdf.json",
      summary:
        "Fresh-context AI agent (team-attested blind session) wrote a 2-core autonomous 250 kbit/s Bi-Phase Mark transponder (93w RX + 48w TX = 141w, HW CRC-8/SMBUS, V0..V7, Flag F0, 0 host SPI) against a withheld oracle. Zero changes across model, RTL, GL, and slow SDF.",
      metrics: [
        { k: "Positive Vectors", v: "12 / 12 PASS (incl. ±6% jitter)" },
        { k: "Fault Vectors", v: "8 / 8 STRICTLY SILENT" },
        { k: "Measured Turnaround", v: "19.9855 – 20.0027 µs (target 20 ± 2 µs)" },
        { k: "Max TX Pulse Error", v: "0.0172% · 50 µs IFG & 30 µs glitch recovery" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo bmc8 --release-artifact wirelingo-submission --pdk-root wirelingo-pdk --sdf slow.sdf --corner slow --out out-bmc8-slow",
    },
    {
      id: "speed-challenge",
      title: "Frozen-RTL 50 MHz Slow-SDF Digital Throughput Scaling",
      badge: "14/14 PASS · 1.000 Gbit/s Burst · 400 Mbit/s RX",
      corner: "ttihp27a-rel1 · nom_slow_1p08V_125C @ 50.0 MHz",
      sourceRef: "bench/speed_challenge/LEADERBOARD.md",
      summary:
        "All 14/14 challengers pass Gate 3 on hash-authenticated 50.0 MHz slow-corner SDF with real integrity checks (IEEE CRC-32 or 96-bit HW Fletcher-32×3) plus an unconfounded 100 MHz slow-SDF negative timing control.",
      metrics: [
        { k: "Peak Burst (fd1000_20pin)", v: "1,000.0 Mbit/s active (843.8 framed / 743.8 payload)" },
        { k: "Continuous RX (rx400)", v: "400.0 Mbit/s 8-bit · 4,620 B · 180 ns match" },
        { k: "Host-Coupled Ethernet", v: "200.0 Mbit/s MII-50 (198.9 TX / 183.7 RX QSPI)" },
        { k: "15-Pin Burst (tx750)", v: "750.0 Mbit/s active (656.2 framed / 593.8 payload)" },
      ],
      reproCmd:
        "python3 bench/speed_challenge/bench_speed.py --challenger all --gate 3 --corner slow --run-dir <ttihp27a-run-dir>",
    },
  ],
  speedLeaderboard: [
    { rank: 1, entry: "fd1000_20pin", active: "1000.0", framed: "843.8", qspi: "0 (auton/buf)", width: "20b", cores: 3, words: "192w", check: "Dual IEEE 802.3 CRC-32 FCS (2×105B 15b TX + 2×30B 5b RX) + 48-clk (0.96 µs) 20-pin overlap" },
    { rank: 2, entry: "tx750_15bit", active: "750.0", framed: "656.2", qspi: "0 (auton/buf)", width: "15b", cores: 2, words: "140w", check: "In-band 8-beat 15b preamble/SFD + WL header + IEEE 802.3 CRC-32 FCS (2×105B)" },
    { rank: 3, entry: "tx600_striped12", active: "600.0", framed: "580.0", qspi: "0 (auton/buf)", width: "12b", cores: 3, words: "498w", check: "6B preamble/SFD + 3-core lockstep 12-bit slide + IEEE 802.3 CRC-32 FCS (2×180B)" },
    { rank: 4, entry: "fd600_8rx_4tx", active: "600.0", framed: "355.6", qspi: "0 (auton/buf)", width: "12b", cores: 3, words: "193w", check: "Dual IEEE 802.3 CRC-32 FCS (400M 8b RX + 200M 4b TX, 2 rounds) + overlap assert + zero F_OVF" },
    { rank: 5, entry: "rx400_fletcher_match", active: "400.0", framed: "389.2", qspi: "0 (auton/buf)", width: "8b", cores: 3, words: "94w", check: "Continuous 4,620B · 96-bit HW Fletcher-32×3 + 1-bit flip negtest + 180 ns pin match" },
    { rank: 6, entry: "gmii50_tx_400m", active: "400.0", framed: "375.5", qspi: "89.5", width: "8b", cores: 3, words: "450w", check: "Dual-core striped GMII-50 + live QSPI refill + IEEE 802.3 CRC-32 FCS (184B+120B+64B)" },
    { rank: 7, entry: "rx400_capture", active: "400.0", framed: "369.2", qspi: "0 (auton/buf)", width: "8b", cores: 3, words: "41w", check: "Byte-exact 96B Ethernet capture ×2 (incl. all-0) + IEEE 802.3 CRC-32 FCS + zero F_OVF" },
    { rank: 8, entry: "fd400_mii50", active: "400.0", framed: "238.0", qspi: "79.8", width: "8b", cores: 3, words: "304w", check: "Simultaneous 200M TX (CRC-32) + 200M RX (64-bit HW Fletcher-32×2) + 384-clk overlap" },
    { rank: 9, entry: "mii50_tx_200m", active: "200.0", framed: "196.3", qspi: "198.9", width: "4b", cores: 2, words: "13w", check: "QSPI-saturated MII-50 TX (1582B) + IEEE 802.3 CRC-32 FCS + exact IFG" },
    { rank: 10, entry: "mii50_rx_200m", active: "200.0", framed: "189.5", qspi: "183.7", width: "4b", cores: 2, words: "44w", check: "8-frame 3428B batch · all N%4 phases + 0xBEEF/0xA55A payload + IEEE CRC-32 + zero F_OVF" },
    { rank: 11, entry: "rmii_fd_200m", active: "200.0", framed: "112.7", qspi: "86.5", width: "4b", cores: 3, words: "96w", check: "3-core full-duplex 100BASE-TX (TX+RX+200 ns match) + dual CRC-32 + 200-clk overlap" },
    { rank: 12, entry: "rmii_rx_100m", active: "100.0", framed: "98.3", qspi: "92.4", width: "2b", cores: 1, words: "55w", check: "1518B+64B RMII RX (SYNC_BYPASS) + IEEE 802.3 CRC-32 FCS + CRS_DV toggle + zero F_OVF" },
    { rank: 13, entry: "rmii_tx_100m", active: "100.0", framed: "98.3", qspi: "161.2", width: "2b", cores: 1, words: "1w", check: "1-instr 30b autopull + FJOIN_TX=16w + IEEE 802.3 CRC-32 FCS (1518B+64B)" },
    { rank: 14, entry: "rmii_match_100m", active: "100.0", framed: "80.0", qspi: "0 (auton/buf)", width: "2b", cores: 1, words: "40w", check: "Exact 10-clk (200 ns) cut-through EtherType+threshold trigger + FIFO hit log" },
  ],
});
