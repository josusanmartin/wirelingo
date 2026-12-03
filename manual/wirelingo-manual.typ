// Wirelingo Technical Reference Manual & Architecture Monograph (10-Page Precision Edition)
// Tufte Wide-Margin Monograph × Raspberry Pi RP2040 Datasheet × HP Journal Aesthetic
// Compile: typst compile --root .. --font-path <fonts> manual/wirelingo-manual.typ manual/wirelingo-manual.pdf

#let paper    = rgb("#FFFFFF")
#let cream    = rgb("#FAF9F5")
#let ink      = rgb("#141923")
#let sub      = rgb("#475569")
#let muted    = rgb("#64748B")
#let rulecol  = rgb("#CBD5E1")
#let lightbg  = rgb("#F8FAFC")
#let c0_fill  = rgb("#EFF6FF")
#let c0_strk  = rgb("#1D4ED8")
#let c0_txt   = rgb("#1E3A8A")
#let c1_fill  = rgb("#F0FDFA")
#let c1_strk  = rgb("#0F766E")
#let c1_txt   = rgb("#134E4A")
#let c2_fill  = rgb("#FFF7ED")
#let c2_strk  = rgb("#C2410C")
#let c2_txt   = rgb("#7C2D12")
#let hp_fill  = rgb("#F5F3FF")
#let hp_strk  = rgb("#6D28D9")
#let hp_txt   = rgb("#4C1D95")
#let sr_fill  = rgb("#F7FEE7")
#let sr_strk  = rgb("#4D7C0F")
#let sr_txt   = rgb("#365314")
#let er_fill  = rgb("#FEF2F2")
#let er_strk  = rgb("#B91C1C")
#let er_txt   = rgb("#7F1D1D")

#set document(
  title: "Wirelingo — Technical Reference Manual & Architecture Monograph (ISA v0.3)",
  author: "Josu San Martin",
)

#set page(
  paper: "us-letter",
  margin: (top: 15mm, bottom: 14mm, left: 14mm, right: 14mm),
  fill: paper,
  header: context {
    if counter(page).get().first() > 1 [
      #set text(font: "IBM Plex Mono", size: 6.8pt, fill: muted)
      #grid(
        columns: (1fr, auto),
        [WIRELINGO TECHNICAL REFERENCE MANUAL  ·  ISA v0.3  ·  TTIHP27A],
        [ID `0x50453303` · IHP SG13CMOS5L 130 nm],
      )
      #v(-4pt)
      #line(length: 100%, stroke: 0.5pt + rulecol)
    ]
  },
  footer: context {
    if counter(page).get().first() > 1 [
      #line(length: 100%, stroke: 0.5pt + rulecol)
      #v(-3pt)
      #set text(font: "IBM Plex Mono", size: 6.8pt, fill: muted)
      #grid(
        columns: (1fr, auto),
        [Digital Proof & Physical Layout Signoff (Silicon Not Yet Fabricated)],
        [Page #counter(page).display("1 of 1", both: true)],
      )
    ]
  },
)

#set text(font: "IBM Plex Serif", size: 8.7pt, fill: ink)
#set par(leading: 0.60em, justify: true, spacing: 0.65em)
#show table: set par(justify: false)
#show raw: set text(font: "IBM Plex Mono", size: 7.4pt)
#show raw.where(block: true): it => block(
  width: 100%,
  fill: lightbg,
  stroke: 0.6pt + rulecol,
  radius: 3.5pt,
  inset: (x: 7pt, y: 5pt),
  text(font: "IBM Plex Mono", size: 6.9pt, fill: ink, it),
)

#let chapter_hdr(num, kicker, title, accent: c0_strk) = {
  block(above: 0pt, below: 7pt, width: 100%, {
    text(font: "IBM Plex Mono", size: 7.1pt, weight: "bold", fill: accent, tracking: 0.12em)[CHAPTER #num  ·  #kicker]
    v(-2.5pt)
    text(font: "IBM Plex Sans", size: 15.2pt, weight: "bold", fill: ink)[#title]
    v(2.5pt)
    line(length: 100%, stroke: 1.3pt + accent)
  })
}

#let sub_hdr(title) = {
  block(above: 7.5pt, below: 4.5pt, sticky: true, {
    text(font: "IBM Plex Sans", size: 9.8pt, weight: "bold", fill: ink)[#title]
  })
}

#let tufte(main_body, margin_body) = {
  grid(
    columns: (2.15fr, 1fr),
    column-gutter: 12pt,
    align: top,
    main_body,
    block(
      width: 100%,
      inset: (left: 8pt, top: 1pt, bottom: 2pt),
      stroke: (left: 1.2pt + rulecol),
      {
        set par(leading: 0.52em, justify: false, spacing: 0.5em)
        set text(font: "IBM Plex Sans", size: 7.3pt, fill: sub)
        margin_body
      }
    ),
  )
}

#let sidenote_card(kicker, body, fill: cream, stroke: rulecol, accent: c0_txt) = {
  block(
    width: 100%,
    fill: fill,
    stroke: 0.7pt + stroke,
    radius: 3.5pt,
    inset: (x: 6.5pt, y: 5.0pt),
    {
      set par(leading: 0.52em, justify: false)
      text(font: "IBM Plex Mono", size: 6.3pt, weight: "bold", fill: accent, tracking: 0.08em)[#kicker]
      v(2.2pt)
      text(font: "IBM Plex Sans", size: 7.2pt, fill: ink, body)
    }
  )
}

#let fig_full(path, caption, height: auto) = {
  block(
    width: 100%,
    above: 5.5pt,
    below: 6pt,
    breakable: false,
    {
      block(
        width: 100%,
        fill: cream,
        stroke: 0.7pt + rulecol,
        radius: 4pt,
        inset: 3.5pt,
        align(center)[#image(path, height: height, width: if height == auto { 100% } else { auto })],
      )
      v(2.5pt)
      set par(leading: 0.52em, justify: false)
      text(font: "IBM Plex Sans", size: 7.4pt, fill: sub)[#caption]
    }
  )
}

#let callout(kicker, body, fill: c0_fill, stroke: c0_strk, accent: c0_txt) = {
  block(
    width: 100%,
    fill: fill,
    stroke: (left: 3pt + stroke, rest: 0.6pt + stroke),
    radius: 3.5pt,
    inset: (x: 8.5pt, y: 5.5pt),
    above: 5pt,
    below: 5pt,
    breakable: false,
    {
      set par(leading: 0.54em, justify: false)
      text(font: "IBM Plex Mono", size: 6.8pt, weight: "bold", fill: accent, tracking: 0.08em)[#kicker]
      v(2pt)
      text(font: "IBM Plex Sans", size: 7.8pt, fill: ink, body)
    }
  )
}

// ============================================================================
// PAGE 1: COVER SHEET — SWISS SILICON MONOGRAPH (SINGLE BALANCED PAGE)
// ============================================================================
#block(
  width: 100%,
  fill: ink,
  radius: 6pt,
  inset: (x: 16pt, y: 13pt),
  {
    text(font: "IBM Plex Mono", size: 7.4pt, weight: "bold", fill: rgb("#93C5FD"), tracking: 0.14em)[
      JANE STREET PROTOCOL EMULATOR ASIC COMPETITION  ·  TINY TAPEOUT TTIHP27A
    ]
    v(3pt)
    text(font: "IBM Plex Sans", size: 28pt, weight: "bold", fill: white)[WIRELINGO]
    v(-3pt)
    text(font: "IBM Plex Sans", size: 12.5pt, fill: rgb("#CBD5E1"))[
      Technical Reference Manual & Architecture Monograph
    ]
    v(5pt)
    line(length: 100%, stroke: 0.6pt + rgb("#334155"))
    v(5pt)
    grid(
      columns: (1fr, 1fr, 1fr),
      column-gutter: 10pt,
      [
        #text(font: "IBM Plex Mono", size: 6.4pt, fill: rgb("#94A3B8"))[SILICON TARGET] \
        #text(font: "IBM Plex Mono", size: 8.0pt, weight: "bold", fill: white)[IHP SG13CMOS5L 130 nm] \
        #text(font: "IBM Plex Mono", size: 6.7pt, fill: rgb("#CBD5E1"))[8×4 Tiles · 1.225 mm²]
      ],
      [
        #text(font: "IBM Plex Mono", size: 6.4pt, fill: rgb("#94A3B8"))[ARCHITECTURE & ID] \
        #text(font: "IBM Plex Mono", size: 8.0pt, weight: "bold", fill: white)[3 Cores · ISA v0.3] \
        #text(font: "IBM Plex Mono", size: 6.7pt, fill: rgb("#CBD5E1"))[`0x50453303` · 3×256×32 SRAM]
      ],
      [
        #text(font: "IBM Plex Mono", size: 6.4pt, fill: rgb("#94A3B8"))[POST-PNR CLOSURE] \
        #text(font: "IBM Plex Mono", size: 8.0pt, weight: "bold", fill: rgb("#5EEAD4"))[50 MHz Slow Closed] \
        #text(font: "IBM Plex Mono", size: 6.7pt, fill: rgb("#CBD5E1"))[0 DRC · 0 LVS · 0 Waivers]
      ],
    )
  }
)

#v(8pt)

// Clean white gallery frame so the white-background KLayout GDSII render integrates seamlessly
#block(
  width: 100%,
  fill: white,
  stroke: 1.0pt + rulecol,
  radius: 5pt,
  clip: true,
  {
    block(
      width: 100%,
      fill: rgb("#1E293B"),
      inset: (x: 10pt, y: 5pt),
      grid(
        columns: (1fr, auto),
        text(font: "IBM Plex Mono", size: 6.8pt, weight: "bold", fill: rgb("#93C5FD"), tracking: 0.08em)[
          ROUTED TTIHP27A GDSII RENDER  ·  `tt_um_josusanmartin_protoemu`
        ],
        text(font: "IBM Plex Mono", size: 6.6pt, fill: rgb("#CBD5E1"))[1,724.16 × 710.64 µm · 43,427 stdcells + 3 SRAMs],
      )
    )
    block(
      width: 100%,
      inset: (x: 8pt, y: 6pt),
      align(center)[#image("/docs/8x4-layout-ttihp27a.png", height: 67mm)]
    )
    block(
      width: 100%,
      fill: lightbg,
      stroke: (top: 0.6pt + rulecol),
      inset: (x: 10pt, y: 5.5pt),
      {
        set par(leading: 0.48em, justify: false)
        text(font: "IBM Plex Mono", size: 6.4pt, fill: sub)[
          Three `RM_IHPSG13_1P_256x32_c2_bm_bist` SRAM macros line the bottom edge (Banks 0, 2, 1); all 43 Tiny Tapeout spine pins sit on the top-left edge (`x = 29.8–191.0 µm`). Routed cleanly on LibreLane 3.1.0.dev4 + PDK `89d42ee6` with 2.669 m wirelength, 344,621 vias, 15.7 mW total power, and 0.42 mV worst IR drop.
        ]
      }
    )
  }
)

#v(8pt)

#grid(
  columns: (1fr, 1fr, 1fr, 1fr),
  column-gutter: 6.5pt,
  sidenote_card("POST-FREEZE FLEXIBILITY", [*19 / 19* candidate protocols (0 dropped), `pulse-teach` (`280 ps` `ttihp27a` SDF), & `BMC-8` (*12/12 + 8/8* slow SDF).], fill: c0_fill, stroke: c0_strk, accent: c0_txt),
  sidenote_card("DIGITAL SPEED (SDF)", [*100M → 1.000 Gbit/s* burst on unchanged 50 MHz SDF (*400M* cont. RX, *14/14* `rel1` + 100 MHz negctrl).], fill: c1_fill, stroke: c1_strk, accent: c1_txt),
  sidenote_card("TIMING & PRECHECK", [*50 MHz* slow non-latch `+0.0687 ns`; *48 MHz* `+0.9007 ns`; `0.25 ns` hold (`+75.7 ps` fast); *10/10* official precheck.], fill: sr_fill, stroke: sr_strk, accent: sr_txt),
  sidenote_card("FORMAL & LEAN 4", [*10,754/10,754* netlist equiv (9/9 mutants), *118* Lean 4 theorems (0 sorry, 23 negctrls), 18 SBY, Hardcaml equiv.], fill: hp_fill, stroke: hp_strk, accent: hp_txt),
)

#v(6pt)

#callout(
  "EPISTEMIC STATUS & SILICON BOUNDARY — READ FIRST",
  [
    *Wirelingo has not yet been fabricated.* Every result states its exact evidence level (*cycle model*, *RTL simulation*, *SymbiYosys formal*, *Hardcaml equivalence*, *Lean 4 proof*, *gate-level functional*, *gate-level slow-corner SDF*, or *RTL in FPGA fabric*). On the Kria KV260 FPGA board, the *earlier 2-core v0.2 RTL* ran real Linux USB host enumeration and a Linux network-stack test over an internal frame-at-a-time FPGA fabric bridge (no Ethernet cable, PHY/comparator, or PMOD signal); 3-core v0.3 KV260 runs cover internal fabric smoke tests and a 193.6 Mbit/s 64-word QSPI write only. No pad capacitance, comparator, or physical-silicon measurement exists yet.
  ],
  fill: er_fill,
  stroke: er_strk,
  accent: er_txt,
)

#v(5pt)

#block(
  width: 100%,
  fill: lightbg,
  stroke: 0.7pt + rulecol,
  radius: 4pt,
  inset: (x: 10pt, y: 7pt),
  {
    text(font: "IBM Plex Mono", size: 6.8pt, weight: "bold", fill: sub, tracking: 0.08em)[CONTENTS AT A GLANCE]
    v(3.5pt)
    set text(font: "IBM Plex Sans", size: 8.0pt)
    grid(
      columns: (1fr, 1fr),
      column-gutter: 16pt,
      row-gutter: 3pt,
      [*Ch. 1 (p. 2)*  Design Philosophy & 3-Core Microarchitecture], [*Ch. 5 (p. 7–8)*  Post-Fabrication Flexibility & `BMC-8`],
      [*Ch. 2 (p. 3)*  Silicon Floorplan & `ttihp27a` Physical Signoff], [*Ch. 6 (p. 9)*  Frozen-Silicon Throughput (`100M → 1.0 Gbit/s`)],
      [*Ch. 3 (p. 4–5)*  ISA v0.3 Encoding & Hardware Primitives], [*Ch. 7 (p. 10)*  Verification Stack, Limits & Judge Replay],
      [*Ch. 4 (p. 6)*  Pin Routing, QSPI Host Port & Live Hot-Swap], [*Companions:*  A3 Wall Poster & 2-Page Duplex Green Card],
    )
  }
)

#pagebreak()

// ============================================================================
// PAGE 2: CHAPTER 1 — DESIGN PHILOSOPHY & 3-CORE MICROARCHITECTURE
// ============================================================================
#chapter_hdr("01", "ARCHITECTURE", "Design Philosophy & Three-Core Microarchitecture", accent: c0_strk)

#tufte(
  [
    Wirelingo is a general-purpose programmable protocol emulator ASIC built for the Tiny Tapeout `ttihp27a` shuttle on IHP's open 130 nm CMOS5L process (`8×4` tiles, `1.225 mm²`). Rather than baking fixed UART, SPI, I²C, CAN, or USB controllers into silicon, *no protocol is fixed in hardware*. Every protocol is a program assembled offline (`tools/pe/asm.py`) and loaded over SPI into one of three private 256-instruction SRAM banks.

    #sub_hdr("Extending the RP2040 PIO Lineage")
    Raspberry Pi's RP2040 PIO proved that a tiny cycle-deterministic state machine can emulate arbitrary serial interfaces. Yet PIO's 32-word shared program space, two scratch counters, and untimed `WAIT` instructions force complex handshakes—USB CRC16 ACK/NAK turnarounds, I²C mid-byte recovery, or Ethernet FCS—back onto an on-chip CPU. On an external Tiny Tapeout ASIC over SPI, a host cannot intervene within 200 ns. Wirelingo moves the handshake into silicon:
    - *Private 256-word SRAM per core* (`3 × 256 × 32b`) so three unrelated protocols coexist and any stopped core hot-swaps without stalling its peers.
    - *Qualified, timeout-bounded `WAIT`s* (`wait fall SDA if pin SCL == 1 timeout r0`) that latch edges every clock and never wedge on a missing peer.
    - *Four 16-bit registers, 16-bit ALU, `CMPW`, `CALL/RET`, `TICKS`, and table read* for autonomous framing, timeouts, and address/checksum validation.
    - *1..32-bit hardware CRC tap* clocked automatically by `IN`/`OUT` shifts, plus a configurable *Core 0 Line Unit* (NRZ, NRZI, Manchester, stuffing, dual-edge CDR).
  ],
  [
    #sidenote_card("COMPANION POSTERS", [
      Print `manual/wirelingo-wall-poster-A3.pdf` (single-sheet A3 wall poster) or `manual/wirelingo-reference-card.pdf` (2-page duplex US-Letter Green Card) for desk-side bitfields and MMIO maps.
    ], fill: c0_fill, stroke: c0_strk, accent: c0_txt)
    #v(5pt)
    *Honest trade-off vs. PIO:* Wirelingo is *not* faster than PIO (50 MHz vs. 133 MHz), uses 32-bit words (vs. 16-bit), and talks to an external SPI host instead of on-chip DMA. What changes is how much of a protocol—handshakes, CRCs, fault recovery—runs autonomously on-chip.
  ]
)

#fig_full("/docs/figures/architecture-8x4.svg", [*Figure 1.1:* Full three-core microarchitecture. Each core owns a private 256×32 SRAM bank and an 8-word TX/RX latch FIFO pair (`FJOIN_TX` merges to 16 words). Core 0 also connects to `pe_line`.], height: 95mm)

#block(breakable: false, {
  sub_hdr("Architectural Comparison: Wirelingo v0.3 vs. RP2040 PIO")
  set text(font: "IBM Plex Sans", size: 7.6pt)
  table(
    columns: (0.98fr, 1.38fr, 1.58fr),
    inset: (x: 5pt, y: 3.4pt),
    stroke: (x: none, y: 0.45pt + rulecol),
    fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { lightbg },
    [*Dimension*], [*RP2040 PIO Engine*], [*Wirelingo (8×4 3-Core ISA v0.3)*],
    [*Program memory*], [32 × 16-bit instructions shared across 4 SMs], [256 × 32-bit private SRAM per core (768 words total)],
    [*Wait primitives*], [Single pin or IRQ level; no timeout or qualifier], [Level, rise, fall, edge, diff; 2nd-pin qualifier; 16-bit timeout],
    [*State & arithmetic*], [Two 32-bit counters (`X`, `Y`); 5-bit immediates], [4× 16-bit regs (`R0–R3`), 16-bit ALU, `CMPW`, `TICKS`, `CALL/RET`, table read],
    [*Protocol offload*], [Shift registers (`OSR`/`ISR`) + autopull/autopush], [Shift regs + CRC-1..32 tap + Core 0 Line Unit (NRZ/NRZI/Manch/CDR)],
    [*Where other wins*], [*PIO wins:* 133 MHz, 16-bit density, on-chip DMA], [*Wirelingo wins:* autonomous handshakes, 8× code space, live reload],
  )
})

#pagebreak()

// ============================================================================
// PAGE 3: CHAPTER 2 — SILICON FLOORPLAN & PHYSICAL SIGNOFF (TTIHP27A)
// ============================================================================
#chapter_hdr("02", "PHYSICAL DESIGN", "Silicon Floorplan & Post-PnR Signoff (ttihp27a)", accent: sr_strk)

#tufte(
  [
    Wirelingo is hardened for the Tiny Tapeout `ttihp27a` shuttle using `LibreLane 3.1.0.dev4`, IHP Open PDK `89d42ee6`, and `tt-support-tools` `21568ef7` with preset `rt10-8x4-ttihp27a` and *zero timing waivers* (`TIMING_VIOLATION_CORNERS = "*"`). Two clean-tree release hardens (`rel1` and `rel2` of `158eb9d`) plus an earlier candidate harden (`cand1`, differing only inside `FORMAL`-guarded blocks) reproduced the exact netlist (`38deb232…`) and date-zeroed GDS (`912e91f4…`) bit for bit.

    #sub_hdr("Physical Floorplan & LATE_CLOCK Output-Register Skew")
    The three `RM_IHPSG13_1P_256x32_c2_bm_bist` SRAM macros (`416.64 × 118.78 µm` each) sit along the bottom edge (`y = 3.78 µm`, at `x = 4.32`, `653.28`, `1302.72 µm`), leaving a clean sea-of-gates channel to the 43 Tiny Tapeout spine pins along the top-left edge (`x = 29.76–191.04 µm`). `flow/sram_clock_advance.tcl` advances the SRAM macro clocks relative to the register cloud and inserts a 6-stage `LATE_CLOCK` delay onto exactly *64 output-enable and output-data registers* (`u_chip.pin_oe*`, `*.pin_out_cur*`) across *21 branches*—verified by `flow/release_expected.py` on every build.
  ],
  [
    #sidenote_card("50 MHz SLOW-CORNER CLOSURE", [
      The prior `3.1.0.dev3` / `2bbec755` build closed 48 MHz at slow corner (`+0.43 ns`). On the official `ttihp27a` flow, *50.0 MHz closes all 3 corners* (`+68.7 ps` slow non-latch), more than doubling 48 MHz USB slow margin (`+900.7 ps`) and closing 50 MHz 10BASE-T jitter.
    ], fill: sr_fill, stroke: sr_strk, accent: sr_txt)
    #v(4pt)
    *Non-latch STA:* FIFO latches (`dlhq_1`) borrow time and clip aggregate WNS to `0.000 ns`. `flow/sta_nonlatch.py` times every flop, clock-gate enable (`*lgcp*`), SRAM input, and output separately.
  ]
)

#fig_full("/docs/figures/die-floorplan-annotated.svg", [*Figure 2.1:* Physical floorplan rendered from `manual/floorplan_data.json` (extracted directly from routed `rel1` DEF via `manual/extract_floorplan.py`). Dashed envelopes mark exact p10–p90 bounding boxes of the 3 cores' 537-cell latch FIFO arrays relative to SRAM Banks 0/2/1 and the 43 top-edge spine pins.], height: 87mm)

// Full-width tables so ZERO rows wrap awkwardly!
#block(breakable: false, {
  sub_hdr("Post-PnR Timing Closure, Tightened 0.25 ns Hold Audit & Physical Inventory")
  set text(font: "IBM Plex Sans", size: 7.4pt)
  table(
    columns: (1.58fr, 1.38fr, 0.90fr, 1.00fr, 0.56fr, 0.68fr),
    inset: (x: 4.5pt, y: 2.8pt),
    stroke: (x: none, y: 0.4pt + rulecol),
    fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { lightbg },
    [*Corner & Clock Period*], [*Non-Latch Setup Slack*], [*Hold (0.10 ns)*], [*Hold (0.25 ns)*], [*Vio*], [*DRC/LVS*],
    [`nom_slow` @ 50 MHz (`20.000 ns`)], [*`+0.0687 ns`* (`_52701_/D`)], [`+0.7609 ns`], [`+0.6109 ns`], [*`0 / 0`*], [*`0 / 0`*],
    [`nom_slow` @ 48 MHz (`20.832 ns`)], [*`+0.9007 ns`* (`_52701_/D`)], [`+0.7609 ns`], [`+0.6109 ns`], [*`0 / 0`*], [*`0 / 0`*],
    [`nom_typ` @ 50 MHz (`20.000 ns`)], [`+3.4809 ns` (`sck`) / `+6.31 ns`], [`+0.4336 ns`], [`+0.2836 ns`], [*`0 / 0`*], [*`0 / 0`*],
    [`nom_fast` @ 50 MHz (`20.000 ns`)], [`+3.8998 ns` (`sck`) / `+6.20 ns`], [`+0.2257 ns`], [*`+0.0757 ns`*], [*`0 / 0`*], [*`0 / 0`*],
  )
  v(4pt)
  table(
    columns: (0.85fr, 1.50fr, 0.85fr, 1.50fr),
    inset: (x: 4.5pt, y: 2.6pt),
    stroke: (x: none, y: 0.35pt + rulecol),
    fill: (_, y) => if calc.odd(y) { lightbg } else { white },
    [*Die Area*], [`1.225 mm²` (`1724.16 × 710.64 µm`)], [*Stdcells*], [`43,427` (`55.2%` util / `60.7%` incl. macros)],
    [*Seq / SRAM*], [`3,882` seq · `79` ICGs · `3` SRAM macros], [*Comb / Inv*], [`25,678` multi-in · `999` inv · `587` diodes],
    [*Wire / Vias*], [`2.669 m` routed · `344,621` vias], [*Metals*], [`M2 61.4%` · `M3 67.2%` · `M4 11.7%`],
    [*Power (typ)*], [`15.71 mW` total (`34.1 µW` leakage)], [*IR Drop / DRVs*], [`0.417 mV` worst IR · `0` antenna / slew / cap / fanout],
  )
  v(3.5pt)
  callout(
    "2.5× TIGHTENED 0.25 ns HOLD AUDIT",
    [Signoff SDC applies `-hold 0.10 ns` (`+225.7 ps` fast slack). Re-timing all 3 corners in OpenSTA with `set_clock_uncertainty -hold 0.25 [all_clocks]` still clears every flop with *`+75.7 ps`* (`clk` @ `_52750_/D`) and *`+108.5 ps`* (`sck` @ `_53567_/D`) — zero hold violations anywhere.],
    fill: c1_fill, stroke: c1_strk, accent: c1_txt,
  )
})

#pagebreak()

// ============================================================================
// PAGE 4: CHAPTER 3A — ISA v0.3 MACHINE ENCODING
// ============================================================================
#chapter_hdr("03", "INSTRUCTION SET", "Core Microarchitecture, ISA v0.3 & Hardware Primitives", accent: c2_strk)

#tufte(
  [
    Every instruction is a fixed 32-bit word (`[31:27]` opcode, `[26:19]` side-set and delay, `[18:0]` operand payload) executing in one tick of the core's fractional `16.8` clock divider (`CLKDIV`, `INT ∈ [1, 65535]`, `FRAC ∈ [0, 255]/256`). Side-set drives up to 5 pins or pin directions simultaneously with *any* instruction, and the remaining bits of `[26:19]` specify `0..255` post-instruction delay ticks—packing bit output, clock strobe, and bit-period hold into a single instruction.

    #sub_hdr("ISA v0.3 Extensions (Driven by Post-Freeze Protocol Limits)")
    Fourteen protocols implemented on the frozen 2-core v0.2 chip documented 25 instruction-set limits (`docs/post-freeze-protocols.md`). Five high-leverage additions fit inside v0.3's area budget using strictly reserved v0.2 bit positions (100% backward-compatible with v0.2 binaries):
    - *`CMPW rd, #imm16`* (`op 8, [18]=1`): Full 16-bit immediate compare for pulse windows and EtherTypes without sacrificing a register.
    - *`JMP !t` / `CALL !t`* (`cond=0, sel=1`): Branch directly when a bounded `WAIT` succeeded before timeout.
    - *`MOV osr, [src]`* (`MOV op=3`): Bank-local 256-word SRAM table lookup (CRC tables, 8b/10b, lookup waveforms).
    - *`FLAG tog k`* (`op 11, [17]=1`): Single-cycle toggle of shared inter-core flags `F0–F7`.
    - *`TICKS` source (`src=15`)*: Free-running 16-bit tick counter for cycle-exact pulse measurement (`pulse-teach`, SENT, `BMC-8`).
  ],
  [
    #sidenote_card("HARDWARE CRC-1..32 TAP", [
      Writing `CRCCTRL` and `POLY_HI` selects *any* CRC width from 1 to 32 bits and arbitrary generator polynomial. When `IN_TAP` or `OUT_TAP` is enabled, every `IN` or `OUT` shifts `1..32` bits through the CRC LFSR on the exact same cycle—used by USB CRC16, 10BASE-T FCS-32, CAN CRC15, and BMC-8 CRC8.
    ], fill: c2_fill, stroke: c2_strk, accent: c2_txt)
    #v(5pt)
    *Bank-relative `PC`:* `MOV PC, ...` and `RET` (`MOV PC, LR`) preserve `PC[9:8]`, so routines assembled at address `0` relocate cleanly to Core 0, Core 1, or Core 2 without re-linking.
  ]
)

#fig_full("/docs/figures/isa-bitfields.svg", [*Figure 3.1:* Complete ISA v0.3 32-bit machine encoding matrix, verified directly against `tools/pe/isa.py`. All 14 opcodes share uniform `[31:27]` opcode and `[26:19]` side-set/delay fields; v0.3 extensions occupy previously reserved bits.], height: 118mm)

#block(breakable: false, {
  callout(
    "ASSEMBLER DIRECTIVES & RELOCATION (docs/asm.md)",
    [Programs assemble offline via `tools/pe/asm.py` with `.clkdiv`, `.in_pins`, `.out_pins`, `.set_pins`, `.side_set`, `.side_pins`, `.shift_in`, `.shift_out`, `.wrap_target`, and `.wrap`. Directives use whitespace separation while instructions use commas; `pe.host.load_program(core, prog, profile=PKG3)` relocates bank-relative labels to Bank 0 (`0x000`), Bank 1 (`0x100`), or Bank 2 (`0x200`) automatically.],
    fill: lightbg, stroke: rulecol, accent: sub,
  )
})

#pagebreak()

// ============================================================================
// PAGE 5: CHAPTER 3B — HARDWARE TIMING PRIMITIVES & CORE 0 LINE UNIT
// ============================================================================
#sub_hdr("Hardware Timing Primitives, Edge Tracking & Core 0 Line Unit")
#tufte(
  [
    Three hardware primitives distinguish Wirelingo from generic bit-banging state machines:
    1. *Qualified edge `WAIT`s with full-clock tracking:* Even when a core runs at `CLKDIV > 1`, `pe_core` tracks rising and falling edges on all 32 pins every system clock. A single instruction `wait fall SDA if pin SCL == 1` detects an I²C START condition on the exact clock edge while ignoring arbitrary SDA transitions while `SCL = 0`.
    2. *Non-hanging timeouts:* Any `WAIT` may attach `timeout rN`, decrementing `rN` each tick and setting sticky flag `T = 1` on expiry (with deterministic tie-break: same-tick event wins over `timeout == 0`). Interrupted bus frames (`i2c_device`, `BMC-8`) escape cleanly in hardware rather than wedging the core.
    3. *Core 0 Line Unit (`pe_line`):* A configurable bit-layer coprocessor serving Core 0 via `in line, N` and `out line, N`. Software selects NRZ, NRZI, or Manchester coding, USB (`6×1`) or CAN (`5×same`) bit-stuffing, EOP detection (`SE0` / carrier loss), and a dual-edge receive clock-recovery loop (`±13.5 ns` IEEE 802.3 10BASE-T jitter at 50 MHz). Protocols outside this menu—including all 19 blind-list protocols, `pulse-teach`, and `BMC-8`—run purely in core firmware on any core.
  ],
  [
    #sidenote_card("STATIC TIMING CHECKER", [
      Firmware authors annotate real protocol deadlines right next to `.pasm` code (`@deadline ... min=8 max=26 unit=tick`). `tools/pe/timing.py` verifies every CFG path statically against the deadline—preventing silent regression in USB ACK turnaround, 10BASE-T cut-through, and RMII framing.
    ], fill: c0_fill, stroke: c0_strk, accent: c0_txt)
  ]
)

#fig_full("/docs/figures/wait-timing-waveforms.svg", [*Figure 3.2:* Cycle-exact digital waveforms for (A) qualified edge `WAIT` (I²C START), (B) timeout-bounded `WAIT` recovery, and (C) source-synchronous Quad-SPI read reservation (`snap` / `commit` / `cancel`).], height: 112mm)

#block(breakable: false, {
  sub_hdr("Operand Codes (4-Bit src / dst) & Execution Conflict Semantics")
  set text(font: "IBM Plex Sans", size: 7.6pt)
  table(
    columns: (0.42fr, 0.78fr, 1.62fr, 1.75fr),
    inset: (x: 4.5pt, y: 3.0pt),
    stroke: (x: none, y: 0.4pt + rulecol),
    fill: (_, y) => if y == 0 { c2_fill } else if calc.odd(y) { white } else { lightbg },
    [*Code*], [*Name*], [*As Source (`MOV` / `IN`)*], [*As Destination (`MOV` / `OUT`)*],
    [`0–3`], [`R0–R3`], [Zero-extended 16b → 32b], [Stores low 16 bits],
    [`4–5`], [`PINS / PINDIRS`], [`rotr(pins_in, IN_BASE)` / `0`], [`OUT_COUNT` pins from `OUT_BASE` → `pin_out` / `pin_oe`],
    [`6–7`], [`ISR / OSR`], [32-bit shift register value], [Loads shift reg & clears counter (`OSR` not an `OUT` dst)],
    [`8–10`], [`NULL/STAT/FLG`], [`0` · `{T,C,Z,RXF,TXF}` · `F[7:0]`], [Discard],
    [`11,14`], [`PC / LR`], [`{22'b0, PC}` / `{22'b0, LR}`], [Bank-relative jump `{PC[9:8], v[7:0]}` / `LR = v[9:0]`],
    [`12–13`], [`CRC / LINE`], [Live 32b CRC / Core 0 Line RX bits], [Seed CRC (`& MASK`) / Core 0 Line TX bits],
    [`15`], [`TICKS` (v0.3)], [`{16'b0, TICKS}` (16-bit free counter)], [Discard (read-only)],
  )
})

#pagebreak()

// ============================================================================
// PAGE 6: CHAPTER 4 — PIN ROUTING, QSPI HOST PORT & LIVE HOT-SWAP
// ============================================================================
#chapter_hdr("04", "INTERFACES", "Pin Routing, Source-Synchronous QSPI Host Port & Live Hot-Swap", accent: hp_strk)

#tufte(
  [
    All 24 Tiny Tapeout digital pads (`uio[7:0]`, `uo[7:0]`, `ui[7:0]`) plus 8 internal virtual wires (`V0–V7`) map onto a unified 32-pin space (`P0–P31`). Per-pin ownership (`PIN_OWNER_LO/HI`) assigns output/OE drive to one core at a time while every core reads any pin concurrently. `OD_MASK` enables hardware open-drain on `uio[7:0]`, and `SYNC_BYPASS` switches individual input pads from 2-flop to 1-flop sync—enabling `firmware/rmii_rx.pasm`'s dual-age pad trick (sampling two clocks of 100 Mbit/s RMII dibits in one `in pins, 5` instruction).

    #sub_hdr("Source-Synchronous QSPI Host Port & Pad Timing Budget")
    `src/pe_hostport.sv` clocks SPI Mode 0 directly on `SCK`, crossing 32-bit words into `clk` through 2-flop synchronizers proved equivalent to a pin-level reference via k-induction (`formal/hostport_ref.sby`; 13/13 mutants killed). In quad mode (`HOSTCFG.QUAD_EN=1`), the command moves 1-bit on `ui[5]`, followed by 4-bit address and burst words (`193 Mbit/s` payload in RTL @ `SCK=clk=50 MHz`). On physical Tiny Tapeout silicon, under the unmeasured ≈10 ns pad+mux round-trip estimate, reads at `SCK = clk/2` (`24–25 MHz`) retain ≈17.6 ns low-phase allowance, whereas writes are unaffected by round-trip flight.
  ],
  [
    #sidenote_card("ZERO-STALL LIVE RELOAD", [
      Because each core owns a private SRAM bank, clearing bit 2 of `CTRL` halts Core 2 while Cores 0 and 1 run uninterrupted. The host writes `0x200..0x2FF`, configures Core 2, and asserts restart+enable—achieving *0 ps* SCL error and *280 ps* UART interval error on `ttihp27a` slow SDF (`80 ps` on archived Nov 2026 `453d0af7…`).
    ], fill: hp_fill, stroke: hp_strk, accent: hp_txt)
  ]
)

#fig_full("/docs/figures/pinout-ttihp27a.svg", [*Figure 4.1:* Complete 24-pad Tiny Tapeout `8×4` signal map showing dual-mode QSPI multiplexing (`ui[4:2]`, `uo[6:4]`), open-drain `uio[7:0]`, `SYNC_BYPASS`, `LATE_CLOCK`, and on-chip virtual wires `V0–V7`.], height: 93mm)

#block(breakable: false, {
  sub_hdr("Complete Host-Port MMIO Register Map (32-Bit Word Addresses, Matching docs/isa.md)")
  set text(font: "IBM Plex Sans", size: 7.2pt)
  grid(
    columns: (1fr, 1fr),
    column-gutter: 9pt,
    table(
      columns: (0.72fr, 0.84fr, 0.30fr, 1.85fr),
      inset: (x: 3.2pt, y: 2.1pt),
      stroke: (x: none, y: 0.35pt + rulecol),
      fill: (_, y) => if y == 0 { hp_fill } else if calc.odd(y) { white } else { lightbg },
      [*Addr*], [*Global Reg*], [*RW*], [*Bitfields & Semantics*],
      [`0x000–2FF`], [`IMEM[0..2]`], [W], [3×256-word private SRAM banks],
      [`0x800`], [`ID`], [R], [`0x50453303` (`"PE"`, 3B, 3C, v0.3)],
      [`0x801`], [`CTRL`], [RW], [`[3:0]` en; `[11:8]` rst; `[19:16]` fclr],
      [`0x802–3`], [`FLAGS_S/C`], [RW], [Read/set/clear shared `F0–F7`],
      [`0x804`], [`SYNC_BYP`], [W], [1-flop sync bypass (`P0–7, P16–20`)],
      [`0x805–6`], [`POWN_L/H`], [W], [2-bit core owner per pin (`0..31`)],
      [`0x807`], [`OD_MASK`], [W], [Open-drain enable (`P0–P7`)],
      [`0x808`], [`PINS`], [R], [Live synchronized `pins_in[31:0]`],
      [`0x809–A`], [`PIN_OUT/OE`], [RW], [Host pin output & OE overrides],
      [`0x80B`], [`HOSTCFG`], [W], [`[0]` `QUAD_EN` (accept `0x4x` cmds)],
      [`0x80C–E`], [`LINE CFG/DIV/P`], [W], [Core 0 Line Unit cfg, div & pin mux],
      [`0x80F`], [`LINESTAT`], [R], [Core 0 Line Unit TX/RX/EOP status],
    ),
    table(
      columns: (0.50fr, 0.80fr, 0.30fr, 2.05fr),
      inset: (x: 3.2pt, y: 2.1pt),
      stroke: (x: none, y: 0.35pt + rulecol),
      fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { lightbg },
      [*Off*], [*Core `c`*], [*RW*], [*Offset from `0x400 + 0x20·c`*],
      [`0x00`], [`CLKDIV`], [W], [`[23:8]` INT (rst 1), `[7:0]` FRAC],
      [`0x01–2`], [`PINCTRL0/1`], [W], [OUT/SET/SIDE/IN bases & counts],
      [`0x03`], [`SHIFTCTRL`], [W], [Shift dir, autopull/push, `FJOIN_TX`],
      [`0x04–5`], [`ENTRY/WRAP`], [W], [Restart PC & loop wrap bounds],
      [`0x06,11`], [`CRCCTRL/HI`], [W], [1..32b polynomial & IN/OUT taps],
      [`0x07`], [`CRC`], [RW], [Live 32-bit CRC register],
      [`0x08`], [`PC`], [RW], [Current PC (writes jump directly)],
      [`0x09`], [`STATUS`], [R], [TXF/RXF lvls, Z/C/T, stall/halt/flt],
      [`0x0A–D`], [`R0–R3`], [RW], [Four 16-bit general-purpose regs],
      [`0x0E–F`], [`ISR / OSR`], [R], [32-bit input & output shift regs],
      [`0x10`], [`FIFO`], [RW], [W: push TXF · R: pop RXF (0 empty)],
      [—], [*(WO note)*], [—], [Write-only cfg regs saved ≈33% cong.],
    ),
  )
})

#pagebreak()

// ============================================================================
// PAGE 7: CHAPTER 5A — POST-FREEZE FLEXIBILITY: PULSE-TEACH & LIVE RELOAD
// ============================================================================
#chapter_hdr("05", "FLEXIBILITY PROOFS", "Post-Fabrication Flexibility on Frozen Silicon", accent: c1_strk)

#tufte(
  [
    Jane Street's judging criteria prioritize *post-fabrication flexibility*: once silicon is frozen, can a judge or fresh agent teach the chip a protocol it was never designed for? Wirelingo demonstrates this five independent ways with `src/` byte-for-byte frozen.

    #sub_hdr("1. Judge-Editable Teach-by-Example (pulse-teach)")
    Supply *any* 64-bit decimal seed. On 26 Nov 2026 (team-reported date, bound to the earlier 3-core candidate), an AI reviewer agent picked holdout seed `879826646236892377` (exceeding JavaScript's exact `2^53` integer range); we reproduced it on frozen December `ttihp27a-rel1`. Core 0 records an unknown sensor's raw pin edges via `la_capture`; `tools/pe/pulse_teach.py` infers the acceptance window and compiles a standalone Core 1 program (`47` and `45` words); host SPI goes idle. On frozen RTL and authenticated `ttihp27a-rel1` slow-corner SDF (`evidence/8x4-release-ttihp27a/pulse-teach-holdout/`), Wirelingo answered *8/8 valid requests* (`0 ps` RTL / *`280 ps`* max reply-width error on `ttihp27a` slow SDF; `<2.7%` of half-clock) and stayed LOW on *18/18 invalid inputs* (12 near-miss widths ±3 ticks + 6 other-sensor, truncated, and extra-pulse trials).
  ],
  [
    #sidenote_card("INTERACTIVE OFFLINE STUDIO", [
      Open `web/pulse-teach/index.html` (compiled from OCaml via `js_of_ocaml`, 203 KB, zero CDN, verified 0-mismatch Gate 0 32-bit parity against Python & native OCaml across 7,800 seeded trials and lossless Zarith BigInt strings) to edit seeds or pulse widths live.
    ], fill: c0_fill, stroke: c0_strk, accent: c0_txt)
  ]
)

#fig_full("/docs/figures/pulse-teach-story.svg", [*Figure 5.1:* Judge-editable `pulse-teach` workflow. Changing the 64-bit seed changes both sensors; the frozen netlist learns the new window and rejects out-of-window and malformed pulses with host SPI idle.], height: 61mm)

#v(-2pt)
#sub_hdr("2. Live Core 2 Hot-Swap & Curated I²C Fault Recovery")
#tufte(
  [
    While Core 0 transmits 8N1 UART (`0x55`) on `uo[0]` and Core 1 completes I²C EEPROM reads on `uio[0:1]`, the host halts Core 2, loads a 77-word post-freeze SAE J2716 SENT receiver (`414.9 µs` SPI write), receives `0x0B183F92`, and swaps Core 2 back to UART (`78.9 µs` write). On `ttihp27a-rel1` slow-corner SDF, max UART interval error is *280 ps* (`<2.7%` of the `10,416 ps` half-clock budget) and *0 ps* SCL error (archived Nov 2026 `453d0af7…` trace plotted below: `0 ps` functional / `80 ps` slow SDF).
  ],
  [
    #sidenote_card("DEFECT → FIX: 28/28 I²C RECOVERY", [
      An AI review agent caught `i2c_device.pasm` wedging on mid-byte STOP or repeated START. Rewriting `rxbits` in firmware alone *saved 9 instructions* and recovered *28/28* interrupted reads byte-for-byte on RTL and slow SDF.
    ], fill: c2_fill, stroke: c2_strk, accent: c2_txt)
  ]
)

#fig_full("/docs/figures/live-reload.svg", [*Figure 5.2:* Recorded gate-level pin transitions across both live Core 2 SRAM writes (`docs/sent-fast/live-reload-slow.json`). Core 0 UART edges (16 + 3 inside write windows) and Core 1 I²C SCL edges (65 + 12 inside write windows) proceed undisturbed.], height: 50mm)

#pagebreak()

// ============================================================================
// PAGE 8: CHAPTER 5B — POST-FREEZE BMC-8 CHALLENGE & PROTOCOL MATRIX
// ============================================================================
#sub_hdr("3. Fresh-Context AI Agent Framing Challenge (BMC-8 Transponder)")
#tufte(
  [
    To test whether a fresh-context AI agent launched by us can extend the frozen ASIC to an unseen framing rule, we drafted the specification for *BMC-8* (`docs/cold-bmc8/spec.md`): a 250 kbit/s Bi-Phase Mark transponder (`T = 4.0 µs`, illegal `1.5T = 6.0 µs` H/L sync mark, 24-bit `[ADDR, DATA, CRC-8/SMBUS]` frame, autonomous `20.0 ± 2.0 µs` reply with zero host SPI). Working in the repository (team-reported `21 min 35 s` wall time) with `spec.md`, `docs/isa.md`, `docs/asm.md`, `tools/pe/`, and `test/`/`src/` available—while `oracle.py` was kept separate (role separation is team-attested; spec and oracle were committed 53 min after the agent's commit on the development branch, with all six agent files unchanged afterward)—the agent authored a 2-core, 141-word solution (`bmc8_rx.pasm` 93w + `bmc8_tx.pasm` 48w) using the v0.3 hardware CRC-8 tap, `TICKS`, virtual pins `V0–V7`, and `Flag F0`.

    Originally evaluated on 19 withheld cases (`11/11 + 8/8`) and extended on 2026-12-03 to 20 cases verifying *exact measured `50.0 µs` back-to-back REQ IFG* overlapping Core 1's active reply and *exact measured `30.0 µs` post-glitch recovery*—*12 positive* frames (all 8 nominal payloads, `±6%` sender jitter, and both recoveries) and *8 negative* fault vectors (wrong address, LSB/MSB CRC flips, 12-bit truncation, `1.0T`/`2.5T` sync violations, `0.5 µs` glitch, `2×` slow rate)—the unchanged firmware scores *12/12 positive + 8/8 silent* across all four layers: cycle model (`run_model.py`, `0.0000%`), frozen 48 MHz RTL (`0.0032%`), `ttihp27a` functional GL (`0.0032%`), and `ttihp27a-rel1` slow-corner SDF (`19.9855–20.0027 µs` turnaround, *`0.0172%`* max TX pulse error).
  ],
  [
    #sidenote_card("ISA FRICTION LOGGED BY AGENT", [
      The agent also logged real friction in `docs/cold-bmc8/NOTES.md`: (1) `IN` has no `~null` source, costing 2 words (`ldi r3,1` + `in r3,1`) to shift a `1`; (2) `.pasm` directives use spaces while instructions use commas; (3) `host.load_program` defaults to 2-core unless `PKG3` is passed.
    ], fill: hp_fill, stroke: hp_strk, accent: hp_txt)
  ]
)

#fig_full("/docs/figures/bmc8-cold-challenge.svg", [*Figure 5.3:* `BMC-8` transponder architecture and wire frame anatomy (`docs/cold-bmc8/`). Core 0 decodes BMC + live CRC-8 and hands off over virtual wires `V0..V7` + `F0` to Core 1 with zero host SPI.], height: 70mm)

#block(breakable: false, {
  sub_hdr("4. Complete Post-Freeze Protocol & Hardware Evidence Matrix")
  set text(font: "IBM Plex Sans", size: 7.2pt)
  table(
    columns: (1.30fr, 0.72fr, 0.62fr, 1.06fr, 1.44fr),
    inset: (x: 4pt, y: 2.5pt),
    stroke: (x: none, y: 0.4pt + rulecol),
    fill: (_, y) => if y == 0 { c1_fill } else if calc.odd(y) { white } else { lightbg },
    [*Experiment / Protocol Family*], [*Geometry*], [*Clock*], [*Peer / Simulator*], [*Verified Result & Honest Limits*],
    [*19-Protocol Candidate List* (`blind-test` + `blind-test-2` + SENT)], [3-core 8×4 v0.3], [48 MHz], [Model, RTL, GL func (SENT slow SDF)], [*11 full-role + 8 bounded subset* (0 dropped; e.g. ATA PIO limited to 8 bidir pads; analog modems digital-only)],
    [*14 Earlier Post-Freeze Protocols* (DMX, LIN, DALI, DShot, CEC…)], [v0.2 & 3-core v0.3], [48/50 MHz], [Model, RTL, sigrok, GL + typ SDF; v0.2 FPGA], [21 programs / 16 RTL tests pass on 3-core RTL & GL; documented 25 ISA limits that shaped v0.3],
    [*Agent Framing Challenge* (`BMC-8` 250 kbps + CRC-8)], [3-core 8×4 v0.3], [48 MHz], [Model, RTL, `ttihp27a` GL & slow SDF], [141 words / 2 cores (team-reported 21m 35s); *12/12* pos (`0.0172%` SDF, 50 µs IFG, 30 µs glitch rec.) + *8/8* silent; 0 SPI],
    [*Autonomous I²C Clone & Recovery* (`la_capture` + `i2c_device`)], [3-core 8×4 v0.3], [48 MHz], [Model, RTL, GL func & slow SDF], [Sniffs EEPROM & clones @ 400 kHz host-idle; *28/28* mid-byte STOP/START reads recovered],
    [*USB LS/FS & Autonomous Enum* (`usb_fs_dev`, `usb_enum`)], [v0.2 FPGA · v0.3 SDF], [48 MHz exact], [*v0.2 KV260 vs real Linux USB host*; v0.3 SDF], [v0.2 FPGA: 32/32 attaches, 66,000 reads vs real Linux USB host. v0.3: 3-corner SDF pass (not re-run vs Linux)],
    [*10BASE-T Ethernet* (`eth10_*`, `eth10_48_*`)], [v0.2 FPGA · v0.3 GL], [50 MHz (`48` fw)], [*v0.2 KV260 Linux fabric bridge*; v0.3 GL], [v0.2 FPGA: Linux ARP/ping/UDP via internal frame-at-a-time fabric bridge (no cable/PHY/PMOD). v0.3: 50 MHz STA + GL],
    [*3-Core KV260 Fabric Bring-Up* (`docs/kv260-3core-bench.md`)], [3-core 8×4 v0.3], [50 MHz], [Kria KV260 FPGA fabric (internal)], [Internal fabric smoke, 3-core CRC32, inter-core demos, *193.6 Mbit/s* 64-word QSPI write (no external interop)],
  )
})

#pagebreak()

// ============================================================================
// PAGE 9: CHAPTER 6 — FROZEN-SILICON THROUGHPUT SCALING (100M -> 1.000 Gbit/s)
// ============================================================================
#chapter_hdr("06", "THROUGHPUT ENGINEERING", "Frozen-Silicon Throughput Scaling: 100M → 1.000 Gbit/s", accent: c2_strk)

#tufte(
  [
    Closing 50.0 MHz across all corners on `ttihp27a` lets us test how much verified, integrity-checked digital wire throughput firmware can extract from unchanged 50 MHz 130 nm silicon. Using a hash-locked benchmark harness (`bench/speed_challenge/`, authenticating all *18 tracked `src/*` files*, the full release netlist `38deb232…`, date-normalized SDF corner, and all 5 IHP PDK Verilog models before every Gate 3 run), *all 14/14 challengers* pass Gate 3 on authenticated `ttihp27a-rel1` 50.0 MHz slow-corner SDF (`nom_slow_1p08V_125C`, simulation logs retained locally by the team).

    Three frozen-silicon mechanisms drive this ladder: (1) *Per-pin `PIN_OWNER` striping* lets 2 or 3 cores drive 8-, 12-, or all 15 output pads (`uio[7:0]`+`uo[6:0]`) in lockstep via computed-jump slides (`mov pc, r0`); (2) *Dual-age `SYNC_BYPASS`* grabs two consecutive nibbles per `in pins, 8` for 200 Mbit/s MII-50 RX (with out-of-band `IRQ` pulse-width framing, passing 8 frames / 3,428 B incl. 4 valid-FCS `0xBEEF` payload regression frames at `183.7 Mbit/s` measured elapsed host goodput); (3) *Broadcast `pins_in` 3-core phase interleaving* runs a 6-clock zero-bubble loop across Cores 0–2 (`in8 | in8 | mov | add r1 | add r2 | jmp DV`) for *400.0 Mbit/s continuous RX* (verified over 4,620 B incl. 1518 B frames, 96-bit HW Fletcher-32×3, `180 ns` external-pin / `140 ns` core match, zero `SYNC_BYPASS`, zero host SPI).
  ],
  [
    #sidenote_card("METRIC BOUNDARIES & CEILINGS", [
      *Burst vs. sustained:* `fd1000_20pin` overlaps all 20 pins for `48` clocks (`0.96 µs`/round; `743.75M` app payload active, ≈58 Mbit/s averaged over a full ≈926-clock staging+burst+drain round). `tx750_15bit` active app payload is `593.75M`. \
      *Host ceiling:* 200M QSPI quad peak (≈100M reads under unmeasured ≈10 ns TT pad RTT). \
      *Typ appendix (`14 ns` / `71.43 MHz`):* `1.071G` TX / `1.429G` burst FD. All 14 receipts are digital SDF simulations (Icarus drops 3,964 TIMINGCHECKs; OpenSTA closes setup/hold).
    ], fill: c2_fill, stroke: c2_strk, accent: c2_txt)
  ]
)

#fig_full("/docs/figures/speed-challenge-1g.svg", [*Figure 6.1:* Frozen-silicon digital speed ladder (`100 Mbit/s → 1.000 Gbit/s`, 14/14 `rel1` Gate 3 slow SDF) and the 3-core 6-clock interleaved loop sustaining 400 Mbit/s continuous RX with live 96-bit integrity + unconfounded 100 MHz timing negative control.], height: 73mm)

#block(breakable: false, {
  sub_hdr("Verified Gate 3 Slow-Corner SDF Leaderboard (bench/speed_challenge/LEADERBOARD.md)")
  set text(font: "IBM Plex Sans", size: 6.9pt)
  table(
    columns: (0.36fr, 1.15fr, 0.56fr, 0.62fr, 0.90fr, 1.56fr),
    inset: (x: 3.4pt, y: 2.0pt),
    stroke: (x: none, y: 0.4pt + rulecol),
    fill: (_, y) => if y == 0 { hp_fill } else if calc.odd(y) { white } else { lightbg },
    [*Tier*], [*Challenger*], [*Wire*], [*Framed*], [*Mode / Width*], [*Verified Integrity Check (All 50 MHz `rel1` Slow SDF)*],
    [*T5*], [`fd1000_20pin`], [*1.00G*], [843.8M], [3c burst FD · 20p], [750M 15b TX + 250M 5b RX exact 48-clk overlap (×2), dual CRC-32 (743.8M app)],
    [*T5*], [`tx750_15bit`], [*750M*], [656.2M], [2c burst TX · 15p], [All 15 output pins (`uio[7:0]`+`uo[6:0]`), 2×105B IEEE CRC-32 (593.8M app)],
    [*T4*], [`tx600_striped12`], [*600M*], [580.0M], [3c burst TX · 12p], [3-core lockstep slides (2×180B), IEEE 802.3 CRC-32 FCS],
    [*T4*], [`fd600_8rx_4tx`], [*600M*], [355.6M], [3c burst FD · 8+4p], [400M 8b RX + 200M 4b TX with asserted overlap, dual IEEE CRC-32],
    [*T3*], [`rx400_fletcher_match`], [*400M*], [389.2M], [3c cont. RX · 8p], [96-bit HW Fletcher-32×3 (4,620B) + 9/9 model / 1 GL flip + 180 ns match],
    [*T3*], [`gmii50_tx` / `rx400_cap`], [*400M*], [375/369M], [3c 8b TX / cap RX], [Dual-core striped TX (368B, mid-frame QSPI refill) & 3-core 8b capture (192B)],
    [*T3*], [`fd400_mii50`], [*400M*], [238.0M], [3c hybrid FD · 4+4p], [200M TX (CRC-32) + 200M RX (64b Fletcher-32×2) with asserted overlap],
    [*T2*], [`mii50_tx` / `mii50_rx`], [*200M*], [196/190M], [2c QSPI · 4p], [1518B+64B TX (`198.9M`) & 8f/3428B RX batch (36-clk IFG, `183.7M`, 4× `0xBEEF`)],
    [*T2/1*], [`rmii_fd` / `rmii_100m`], [200/100M], [113/98M], [3c FD / 1c RMII], [100BASE-TX CRC-32 TX/RX/match + concurrent FD with asserted overlap],
  )
})

#pagebreak()

// ============================================================================
// PAGE 10: CHAPTER 7 — VERIFICATION STACK, HONEST LIMITS & JUDGE REPLAY
// ============================================================================
#chapter_hdr("07", "VERIFICATION & REPLAY", "Verification Stack, Epistemic Honesty & Judge Replay", accent: hp_strk)

#tufte(
  [
    Wirelingo was built by one person with no prior chip-design background directing AI coding agents (Claude and Codex). Because AI agents can rationalize subtle flaws, every claim rests on executable checks—and on adversarial verifier and review agents tasked with assuming claims are wrong and breaking them with planted faults.

    Seven independent verification layers converge on the release build: 3-core random lockstep and a 419-bug mutation suite (367/367 CI kills at `2c97c15` + 52 added since); a formally equivalent Hardcaml/OCaml second RTL (`10,763/10,763`, 272M+ cycles, 33/33 `self_check`); 18 SymbiYosys k-induction proofs (29/29 formal mutants); *118 Lean 4 theorems* across 9 manual-specification modules (`0 sorry`, standard foundations, proving `uart_tx.pasm` finite-deadline & 256-byte waveform over a 4-deep FIFO model; `formal/lean/README.md`), cross-checked separately in Python across 1,078 frames (both 4/4/4 and shipping 3/3/8 geometries) with 23/23 negative controls; routed-netlist equivalence (`10,754/10,754`, 9/9 mutants); *10/10 official `ttihp27a` precheck*; and fixed-SDF gate-level simulation.
  ],
  [
    #sidenote_card("WHAT ADVERSARIAL AUDITS CAUGHT", [
      • `eth10_match` hid a 2× reaction bug behind a loose test (`Reports 000–004 → 009`). \
      • `flow/sdf_prep.py` previously folded `INTERCONNECT` into sequential/latch/SRAM cells (fixed under `-gspecify -ginterconnect`). \
      • `i2c_device.pasm` wedged on mid-byte STOP/START (fixed; 28/28 recovery). \
      • Pre-push cold audits caught `mii50_rx` `0xBEEF` collision, missing `BMC-8` 50/30 µs adjacencies, missing holdout `rel1` receipt (`280 ps`), and Studio green-on-failure paths — all fixed & re-verified.
    ], fill: er_fill, stroke: er_strk, accent: er_txt)
  ]
)

#fig_full("/docs/figures/verification-pyramid.svg", [*Figure 7.1:* Seven independent verification layers below an explicit unfabricated-silicon boundary. Hardware rows strictly separate 2-core v0.2 KV260 Linux USB/fabric-Ethernet from 3-core v0.3 fabric smoke and post-layout SDF simulation.], height: 83mm)

#block(breakable: false, {
  sub_hdr("Independent Judge Reproduction (Full Clone, Shallow Clone, or ZIP)")
  tufte(
    [
      A judge needs only Icarus Verilog, Python 3, `cocotb`, and this repository (`replay.py` runs at 48 MHz / `20.834 ns` and authenticates staged files via Git or consistency-checks them against the in-tree `source-manifest.json`; 50 MHz slow closure is established by OpenSTA, the 83/83 extended functional GL suite, and timed SDF suites):
      ```sh
      # 1. Quick 48 MHz RTL replay (no PDK/submission files needed, ~20 s):
      python3 docs/judge/replay.py --source . --demo pulse-teach \
        --seed 879826646236892377 --rtl --out out-pulse-rtl

      # 2. Hash-checked ttihp27a netlist + slow-corner SDF replay:
      python3 docs/judge/fetch_pdk_models.py --out wirelingo-pdk
      python3 docs/judge/replay.py --source . --demo pulse-teach \
        --seed 879826646236892377 --release-artifact wirelingo-submission \
        --pdk-root wirelingo-pdk --sdf slow.sdf --corner slow --out out-pulse-sdf

      # 3. Also replay: --demo live-reload | i2c-autonomous | bmc8
      # 4. Speed suite (Gate 1) & offline OCaml browser studio:
      python3 bench/speed_challenge/bench_speed.py --challenger all --gate 1
      open web/pulse-teach/index.html
      ```
      *Tamper-evident checks:* Supplying a wrong SDF corner (`fast.sdf` vs `--corner slow`), corrupted netlist/PDK byte, or edited fixture makes `replay.py` exit non-zero immediately.
    ],
    [
      #sidenote_card("ENGINEERING LIMITS", [
        1. *Not fabricated:* Zero measured pad/board silicon data. \
        2. *KV260 FPGA split:* 2-core v0.2 ran real Linux USB host & internal FPGA-fabric Linux Ethernet bridge (no cable/PHY/PMOD); 3-core v0.3 ran fabric smoke & 193.6M QSPI write only. \
        3. *Analog front-ends:* 10BASE-T RX comparator unbuilt; USB needs 48 MHz + series resistors. \
        4. *Host reads:* Expected `SCK ≤ clk/2` through TT pads until silicon is measured. \
        5. *Line Unit:* Core 0 only; fixed selectable menu. \
        6. *Icarus SDF:* Simulates delays, not Verilog `TIMINGCHECK` setup/hold assertions (covered by OpenSTA + `0.25 ns` hold audit).
      ], fill: cream, stroke: rulecol, accent: ink)
    ]
  )
})
