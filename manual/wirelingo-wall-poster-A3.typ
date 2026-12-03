// Wirelingo Single-Sheet Frameable Wall Poster (A3 Landscape: 420 x 297 mm)
// Designed to be printed at 100% on A3 / Tabloid and framed above a hardware bench.
// Compile: typst compile --root .. --font-path <fonts> manual/wirelingo-wall-poster-A3.typ manual/wirelingo-wall-poster-A3.pdf

#let paper    = rgb("#FAF8F3")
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

#set page(
  paper: "a3",
  flipped: true,
  margin: (top: 9mm, bottom: 8mm, left: 10mm, right: 10mm),
  fill: paper,
)

#set text(font: "IBM Plex Sans", size: 8pt, fill: ink)
#show raw: set text(font: "IBM Plex Mono", size: 7pt)

#let sec_hdr(kicker, title, accent: c0_strk) = {
  block(below: 3pt, width: 100%, {
    grid(
      columns: (auto, 1fr),
      column-gutter: 6pt,
      align: bottom,
      [#text(font: "IBM Plex Mono", size: 7pt, weight: "bold", fill: accent, tracking: 0.08em)[#kicker] #h(4pt) #text(size: 9.5pt, weight: "bold", fill: ink)[#title]],
      [#line(length: 100%, stroke: 0.7pt + rulecol)],
    )
  })
}

#let card_box(body, fill: white, stroke: 0.8pt + rulecol, pad_x: 5pt, pad_y: 4pt) = {
  block(width: 100%, fill: fill, stroke: stroke, radius: 4pt, inset: (x: pad_x, y: pad_y), body)
}

// ---- MONUMENTAL TOP HEADER BAND ----
#block(
  width: 100%,
  fill: ink,
  radius: 5pt,
  inset: (x: 14pt, y: 8pt),
  below: 7pt,
  grid(
    columns: (1fr, auto),
    align: horizon,
    [
      #text(font: "IBM Plex Mono", size: 7.4pt, weight: "bold", fill: rgb("#93C5FD"), tracking: 0.12em)[
        JANE STREET PROTOCOL EMULATOR ASIC COMPETITION  ·  TINY TAPEOUT TTIHP27A  ·  IHP SG13CMOS5L 130 nm
      ] \
      #v(2pt)
      #text(size: 19pt, weight: "bold", fill: white)[WIRELINGO]
      #h(8pt)
      #text(size: 11pt, fill: rgb("#E2E8F0"))[Three-Core Programmable Protocol Emulator ASIC  ·  Architectural Wall Poster]
    ],
    [
      #box(
        fill: rgb("#1E293B"),
        stroke: 0.9pt + rgb("#60A5FA"),
        radius: 4pt,
        inset: (x: 10pt, y: 5pt),
        align(right)[
          #text(font: "IBM Plex Mono", size: 8.5pt, weight: "bold", fill: rgb("#93C5FD"))[ID `0x50453303` · ISA v0.3] \
          #text(font: "IBM Plex Mono", size: 7pt, fill: rgb("#CBD5E1"))[8×4 Tiles (1.225 mm²) · 50 MHz Slow Closed · 0 DRC / 0 LVS]
        ]
      )
    ]
  )
)

// ---- ROW 1: ARCHITECTURE (LEFT) + ROUTED GDS LAYOUT & SIGNOFF (RIGHT) ----
#grid(
  columns: (1.28fr, 1fr),
  column-gutter: 9pt,
  [
    #sec_hdr("01", "THREE-CORE MICROARCHITECTURE & PRIVATE SRAM BANKS", accent: c0_strk)
    #card_box(pad_x: 3pt, pad_y: 3pt)[
      #align(center)[#image("/docs/figures/architecture-8x4.svg", height: 113mm)]
    ]
  ],
  [
    #sec_hdr("02", "ROUTED TTIHP27A GDS LAYOUT  (1,724.16 × 710.64 µm · 43,427 STDCELLS + 3 SRAMS)", accent: sr_strk)
    // Seamless white gallery frame so the white-background KLayout GDS render has zero border clash
    #block(width: 100%, fill: white, stroke: 0.9pt + rulecol, radius: 4pt, clip: true, {
      block(width: 100%, inset: (x: 5pt, y: 4pt), align(center)[#image("/docs/8x4-layout-ttihp27a.png", height: 59mm)])
      block(width: 100%, fill: lightbg, stroke: (top: 0.6pt + rulecol), inset: (x: 6pt, y: 3.5pt))[
        #text(font: "IBM Plex Mono", size: 6.2pt, fill: sub)[
          Bottom edge: 3× RM_IHPSG13_1P_256x32 SRAM (Banks 0/2/1). Top-left spine: 43 TT pins (`x = 29.8–191.0 µm`). 2.669 m wirelength · 344,621 vias · 15.7 mW total (34 µW leak) · 0.42 mV worst IR drop.
        ]
      ]
    })
    #v(4pt)
    #sec_hdr("03", "POST-PNR TIMING CLOSURE & HOLD AUDIT (ZERO WAIVERS)", accent: c1_strk)
    #card_box(pad_x: 5pt, pad_y: 3pt)[
      #set text(size: 6.8pt)
      #table(
        columns: (1.35fr, 1fr, 0.95fr, 1fr, 0.72fr),
        inset: (x: 3.5pt, y: 2.2pt),
        stroke: (x: none, y: 0.4pt + rulecol),
        fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*Corner / Clock*], [*Non-Latch Setup*], [*Hold (0.10ns)*], [*Hold (0.25ns)*], [*Vio*],
        [`nom_slow` 50 MHz (20.0 ns)], [*`+0.0687 ns`*], [`+0.7609 ns`], [`+0.6109 ns`], [*`0/0`*],
        [`nom_slow` 48 MHz (20.832 ns)], [*`+0.9007 ns`*], [`+0.7609 ns`], [`+0.6109 ns`], [*`0/0`*],
        [`nom_typ` 50 MHz (20.0 ns)], [`+3.4809 ns`], [`+0.4336 ns`], [`+0.2836 ns`], [*`0/0`*],
        [`nom_fast` 50 MHz (20.0 ns)], [`+3.8998 ns`], [`+0.2257 ns`], [*`+0.0757 ns`*], [*`0/0`*],
      )
    ]
  ]
)

#v(5.5pt)

// ---- ROW 2: COMPLETE 32-BIT ISA ENCODING (LEFT) + 24-PAD PINOUT & PROOFS (RIGHT) ----
#grid(
  columns: (1.06fr, 1fr),
  column-gutter: 9pt,
  [
    #sec_hdr("04", "ISA v0.3 COMPLETE 32-BIT INSTRUCTION ENCODING MATRIX  (VERIFIED AGAINST tools/pe/isa.py)", accent: c2_strk)
    #card_box(pad_x: 3pt, pad_y: 3pt)[
      #align(center)[#image("/docs/figures/isa-bitfields.svg", height: 121mm)]
    ]
  ],
  [
    #sec_hdr("05", "24-PAD TINY TAPEOUT PINOUT & DUAL-MODE QSPI HOST PORT", accent: hp_strk)
    #card_box(pad_x: 3pt, pad_y: 2.5pt)[
      #align(center)[#image("/docs/figures/pinout-ttihp27a.svg", height: 83mm)]
    ]
    #v(4pt)
    #sec_hdr("06", "POST-FREEZE FLEXIBILITY PROOFS & VERIFICATION LEDGER", accent: er_strk)
    #grid(
      columns: (1fr, 1fr),
      column-gutter: 6pt,
      card_box(fill: c0_fill, stroke: 0.7pt + c0_strk, pad_x: 5pt, pad_y: 3.5pt)[
        #set text(size: 6.3pt)
        #text(font: "IBM Plex Mono", size: 6.2pt, weight: "bold", fill: c0_txt)[POST-FREEZE FLEXIBILITY & DIGITAL SPEED (SDF)] \
        • *Pulse-Teach (`879826646236892377`):* 8/8 valid (`280 ps` `ttihp27a` SDF), 18/18 silent. \
        • *Live Hot-Swap & I²C:* Core 2 SENT↔UART (`280 ps` SDF) + 28/28 I²C recovery. \
        • *Agent `BMC-8`:* 141w (team-reported 21m 35s); *12/12* pos (`0.0172%` SDF, 50/30 µs) + *8/8* silent. \
        • *Speed (`100M→1.0G`):* *14/14* `rel1` slow SDF (*400M* cont. RX, *1.00G* burst FD).
      ],
      card_box(fill: er_fill, stroke: 0.7pt + er_strk, pad_x: 5pt, pad_y: 3.5pt)[
        #set text(size: 6.3pt)
        #text(font: "IBM Plex Mono", size: 6.2pt, weight: "bold", fill: er_txt)[VERIFICATION & SILICON BOUNDARY] \
        • *Precheck & Equiv:* *10/10* precheck · *10,754/10,754* netlist equiv (9/9 mut). \
        • *Hardcaml & SBY:* 10,763/10,763 Hardcaml · 18/18 SBY (29/29 mut). \
        • *Lean 4:* *118* theorems / 9 modules (0 sorry) · Python diff: 1,078 frames, 23 negctrls. \
        • *FPGA / Status:* v0.2 Linux USB + fabric Eth; v0.3 smoke — *not fabricated*.
      ]
    )
  ]
)
