/* Immutable recorded post-PnR signoff and 3-PVT SDF simulation receipts
 * for the shipping Wirelingo v0.4 (0x50453304) layout (netlist f774452c…).
 *
 * Strictly separated from live ideal-clock OCaml/JS simulation in Tabs 1 & 2.
 * Zero external fetches — works identically via file:// and HTTP.
 */
"use strict";

window.WIRELINGO_TTIHP27A_EVIDENCE = Object.freeze({
  schemaVersion: "wirelingo-ttihp27a-evidence-v2",
  epistemicNote:
    "Wirelingo v0.4 has not been fabricated. Every figure below comes from post-PnR OpenSTA (50 MHz, 600 ps CLK/SCK slew, 250 ps setup and hold uncertainty, 5% derate), KLayout DRC (328 rules), Netgen LVS, Tiny Tapeout precheck (10/10), SymbiYosys + Lean 4 formal proofs, or Icarus+cocotb post-layout SDF simulations on the shipping v0.4 layout (netlist f774452c…) — never synthesized by the browser JS cycle model.",
  viewer3dUrl: "https://josusanmartin.com/wirelingo/",
  release: {
    shuttle: "Tiny Tapeout ttihp27a (v0.4)",
    pdk: "IHP SG13CMOS5L 130 nm (e73adb40)",
    flow: "LibreLane 3.1.0rc1 · stock automatic CTS (240 µm) · zero manual clock edits · zero timing waivers",
    tiles: "8×4 tiles · 1,724.16 × 710.64 µm (1.225 mm²)",
    chipId: "0x50453304",
    sram: "3 × 256 × 32-bit private SRAM macros (768 words total)",
    netlistSha256: "f774452c498b90a61dd67ebaf09a1db813f0903bccd7c8feb2f1f0884c34f175",
    gdsNormSha256: "572c9d3f03693606776cc08e211c2acb9e7bd25b98079dd4f713bebe9ca5a5ab",
    lefSha256: "8d579a7a1438bfd01d6c4dbc38104c268ccc91cc436c1a0c9f7163b5b07933d5",
    slowSdfSha256: "44cf8d37e7a3586f7a1dcbee2dfc0b4c39c65bd391439ddedcc085f6290767df",
    typSdfSha256: "b84b8e785c0e5081ce704a1d9aa4ad9c93b8d12e7c75217d503b524b63961882",
    fastSdfSha256: "c0221b5d29ce00ca58b5193e87b7024dc76be0a1be1c9dde1bce7844dda9a923",
    reproducibility: "4 clean 80-stage builds matched normalized GDS & all path slacks (+861.6/+243.8 ps)",
    physical: {
      stdcells: "42,981 stdcells (55.67% stdcell / 61.12% incl. 3 SRAM macros) · 101,424 DEF instances",
      seqCells: "3,959 clock sinks · 79 ICGs · 10 NDR trunks · 0 manual LATE_CLOCK buffers",
      wirelength: "2.588 m routed · 333,795 vias",
      power: "17.47 mW typ vectorless (34.0 µW leak) · 11.59 mW 50 MHz bridge VCD · 0.95 mV tile dual-edge IR",
    },
  },
  signoffCorners: [
    {
      corner: "nom_slow_1p08V_125C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+0.8616 ns (SRAM1→PIN_OUT[14])",
      hold10: "+0.9110 ns",
      hold25: "+2.7543 / +1.1525 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
    {
      corner: "nom_typ_1p20V_25C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+5.8576 ns (83.6 MHz Fmax)",
      hold10: "+0.4910 ns",
      hold25: "+3.4384 / +0.6232 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
    {
      corner: "nom_fast_1p32V_m40C",
      clock: "50.0 MHz (20.000 ns)",
      setupSlack: "+5.8651 ns (127.8 MHz Fmax)",
      hold10: "+0.2438 ns (core2 rxf_level[1])",
      hold25: "+3.8664 / +0.3201 ns",
      vio: "0 / 0",
      drcLvsAnt: "0 / 0 / 0",
    },
  ],
  gatesSummary: [
    { label: "Tiny Tapeout Precheck", value: "10 / 10 PASS", detail: "SG13CMOS5L KLayout DRC (328 rules) · Netgen LVS unique · 0 route/antenna/PG errors" },
    { label: "50 MHz Stressed STA", value: "+862 / +244 ps", detail: "Slow setup +861.6 ps · Fast hold +243.8 ps (600 ps slew, 250 ps unc., 5% derate)" },
    { label: "Formal Verification", value: "35 SBY + Lean 4", detail: "35/35 SymbiYosys + Lean 4 RTL bridge & full-ISA proof + dual-solver SMT (0 sorryAx)" },
    { label: "Post-Layout Gate Suites", value: "33/33 + 198/198 SDF", detail: "33/33 TT13 GL · 99/99 vector + 99/99 per-bit 3-PVT SDF · 25/25 demos · 771/771 reset clamp" },
  ],
  experiments: [
    {
      id: "pulse-teach",
      title: "Pulse-Teach Autonomous Learn & Replace (Seed 20261126)",
      badge: "8/8 Valid · 18/18 Silent · 100 ps",
      corner: "v0.4 (0x50453304) · RTL, GL, and 3-PVT SDF @ 48 MHz",
      sourceRef: "docs/pulse-teach/record.js (netlist f774452c… / slow SDF 44cf8d37…)",
      summary:
        "Core 0 captures two unknown pulse-encoded sensors via la_capture.pasm; the compiler synthesizes standalone Core 1 recognizers (47w Sensor A, 45w Sensor B); host SPI goes silent while Core 1 accepts valid timing and rejects all 18 adversarial inputs.",
      metrics: [
        { k: "Valid Replies", v: "8 / 8 PASS (all 5 profiles)" },
        { k: "Adversarial Rejects", v: "18 / 18 SILENT" },
        { k: "Max Reply-Width Err", v: "100 ps (slow SDF) / 0 ps (RTL)" },
        { k: "Sensor A / B SRAM", v: "47/256w (43b2fd1d…) · 45/256w (71f16973…)" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo pulse-teach --rtl --out /tmp/wl-pulse-rtl",
    },
    {
      id: "live-reload",
      title: "Live Core-2 Hot-Swap (SENT ↔ UART) Under Load",
      badge: "100 ps UART · 0 ps SCL",
      corner: "v0.4 (0x50453304) · RTL, GL, and 3-PVT SDF @ 48 MHz",
      sourceRef: "docs/sent-fast/live-reload-slow.json (netlist f774452c… / slow SDF 44cf8d37…)",
      summary:
        "Private 256-word SRAM banks let the host halt and reprogram Core 2 live over SPI (77w SAE J2716 SENT, then back to 14w UART) across 35 host frames with zero stalls on Core 0 (8N1 UART TX) or Core 1 (I²C EEPROM reads).",
      metrics: [
        { k: "Core 0 UART Error", v: "100 / 80 / 40 ps slow/typ/fast (< 1% of 10,416 ps limit)" },
        { k: "Core 1 I²C SCL Error", v: "0 ps across all 3 PVT corners" },
        { k: "Core 2 Hot-Swap 1", v: "77w SENT (61 SCL + 16 UART edges during upload)" },
        { k: "Core 2 Hot-Swap 2", v: "14w UART (11 SCL + 3 UART edges during upload)" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo live-reload --rtl --out /tmp/wl-reload-rtl",
    },
    {
      id: "i2c-autonomous",
      title: "Autonomous 400 kHz I²C EEPROM Synthesis & 28/28 Recovery",
      badge: "13/13 Transfers · 28/28 Recovery",
      corner: "v0.4 (0x50453304) · RTL, GL, and 3-PVT SDF @ 48 MHz",
      sourceRef: "docs/i2c-autonomous/slow.json (netlist f774452c… / slow SDF 44cf8d37…)",
      summary:
        "Core 0 passively sniffs a 400 kHz I²C bus (387 FIFO words byte-identical across RTL, functional GL, and all 3 SDF corners). Synthesis packs a 67-word responder + 64-word lookup table into Core 1's bank; host SPI drops silent for all 13 replay transfers and 28/28 interrupted-byte recoveries.",
      metrics: [
        { k: "Capture FIFO Parity", v: "387 / 387 words byte-exact (RTL = GL = 3-PVT SDF)" },
        { k: "Replay Transfers", v: "13 / 13 PASS (reads, wrap, write-protect, NACK)" },
        { k: "Aborted-Byte Recovery", v: "28 / 28 PASS (1–7 bit prefixes × Sr / STOP)" },
        { k: "Core 1 Bank Usage", v: "67w code + 64w table = 131 / 256 words" },
      ],
      reproCmd:
        "python3 docs/judge/replay.py --source . --demo i2c-autonomous --rtl --out /tmp/wl-i2c-rtl",
    },
  ],
  speedLeaderboard: [
    { rank: 1, entry: "pulse-teach (seed 20261126)", active: "48 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "UIO", cores: 2, words: "47w / 45w", check: "8/8 valid replies, 18/18 silent rejects, 100 ps max slow width err" },
    { rank: 2, entry: "live-reload (SENT ↔ UART)", active: "48 MHz", framed: "RTL + GL + 3 PVT", qspi: "35 frames", width: "3-core", cores: 3, words: "77w + 14w", check: "0 ps I²C SCL err, 100/80/40 ps UART err during 91-word live uploads" },
    { rank: 3, entry: "i2c-autonomous (400 kHz)", active: "48 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "OD UIO", cores: 2, words: "67w + 64w", check: "387/387 capture words identical, 13/13 transfers, 28/28 interrupted recoveries" },
    { rank: 4, entry: "wlcc DSL: uart_tx / ws2812 / dshot600", active: "50 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "UO / UIO", cores: 3, words: "4w / 4w / 24w", check: "12/12 DSL runs PASS (3 PVT), ≤ 100 ps slow edge spread, Lean cert checked" },
    { rank: 5, entry: "wlcc DSL: spi_master", active: "50 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "UIO reg", cores: 1, words: "2w", check: "6 B full-duplex (48 SCK), registered UIO clk→pin 1.773–1.783 ns (10 ps slow spread)" },
    { rank: 6, entry: "autonomous_bridge_50mhz", active: "50 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "UART→SPI", cores: 3, words: "3-core", check: "17/17 allow/drop/CRC/firewall cases + per-bit SRAM SDF 27,000/27,000 words exact" },
    { rank: 7, entry: "swd_dap_50mhz", active: "50 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "SWD UIO", cores: 2, words: "2-core", check: "4.17 MHz SWCLK, 26/26 transactions, 0 ps bus contention, 10 ps clk→pin spread" },
    { rank: 8, entry: "eth_checked_50mhz (UIO5/6)", active: "50 MHz", framed: "RTL + GL + 3 PVT", qspi: "0 (auton)", width: "LINE UIO5/6", cores: 2, words: "2-core", check: "10BASE-T Manchester TX/RX PRBS9: 61/51/31 ps slow/typ/fast differential skew" },
    { rank: 9, entry: "quad_spi_readback_sweep", active: "50 MHz", framed: "3 PVT SDF", qspi: "50 MHz QSPI", width: "4b QSPI", cores: 3, words: "hostport", check: "792/792 in-budget sessions (69,696 read nibbles, 0 errors); 48/48 late controls caught" },
    { rank: 10, entry: "od_reset_clamp_sweep", active: "50 MHz", framed: "3 PVT × 2 SDF", qspi: "async rst_n", width: "8b UIO", cores: 3, words: "pad clamp", check: "771/771 reset phases (incl. all 2,149 active FF clear arcs): 0 unintended HIGH pulses" },
  ],
});
