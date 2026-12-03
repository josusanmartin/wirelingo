// Wirelingo Architectural Reference Card ("Green Card") — 2-Page Duplex US-Letter Landscape
// Compile: typst compile --root .. --font-path <fonts> manual/wirelingo-reference-card.typ manual/wirelingo-reference-card.pdf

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
  paper: "us-letter",
  flipped: true,
  margin: (top: 7.5mm, bottom: 7mm, left: 8.5mm, right: 8.5mm),
  fill: paper,
)

#set text(font: "IBM Plex Sans", size: 7.1pt, fill: ink)
#show raw: set text(font: "IBM Plex Mono", size: 6.1pt)

#let sec_hdr(kicker, title, accent: c0_strk) = {
  block(below: 2.5pt, width: 100%, {
    grid(
      columns: (auto, 1fr),
      column-gutter: 5pt,
      align: bottom,
      [#text(font: "IBM Plex Mono", size: 6.1pt, weight: "bold", fill: accent, tracking: 0.08em)[#kicker] #h(3.5pt) #text(size: 8.2pt, weight: "bold", fill: ink)[#title]],
      [#line(length: 100%, stroke: 0.6pt + rulecol)],
    )
  })
}

#let card_box(body, fill: white, stroke: 0.7pt + rulecol, pad_x: 4.5pt, pad_y: 3.5pt) = {
  block(
    width: 100%,
    fill: fill,
    stroke: stroke,
    radius: 3.5pt,
    inset: (x: pad_x, y: pad_y),
    body,
  )
}

#let banner(side_lbl) = {
  block(
    width: 100%,
    fill: ink,
    radius: 4pt,
    inset: (x: 10pt, y: 5.5pt),
    below: 5pt,
    grid(
      columns: (1fr, auto),
      align: horizon,
      [
        #text(font: "IBM Plex Mono", size: 6.2pt, weight: "bold", fill: rgb("#93C5FD"), tracking: 0.10em)[
          WIRELINGO ARCHITECTURAL REFERENCE CARD  ·  ISA v0.3  ·  TINY TAPEOUT TTIHP27A (IHP 130 nm CMOS5L)
        ] \
        #v(1pt)
        #text(size: 12.5pt, weight: "bold", fill: white)[WIRELINGO]
        #h(5pt)
        #text(size: 8.3pt, fill: rgb("#CBD5E1"))[3-Core Programmable Protocol Emulator ASIC  ·  `tt_um_josusanmartin_protoemu`  ·  ID `0x50453303`]
      ],
      [
        #box(
          fill: rgb("#1E293B"),
          stroke: 0.7pt + rgb("#60A5FA"),
          radius: 3pt,
          inset: (x: 7pt, y: 3pt),
          align(right)[
            #text(font: "IBM Plex Mono", size: 6.8pt, weight: "bold", fill: rgb("#93C5FD"))[#side_lbl] \
            #text(font: "IBM Plex Mono", size: 5.9pt, fill: rgb("#CBD5E1"))[50 MHz Slow · 0 DRC/LVS]
          ]
        )
      ]
    )
  )
}

// ============================================================================
// SIDE A: EXACT 2x2 BALANCED QUADRANT LAYOUT (CRISP LEGIBLE PRINT TYPOGRAPHY!)
// ============================================================================
#banner("SIDE A · PINOUT, GDS & ISA")

// Top Row: Pinout (left) + Routed GDS & Signoff (right)
#grid(
  columns: (1.40fr, 1fr),
  column-gutter: 7pt,
  [
    #sec_hdr("A1", "24-PAD TINY TAPEOUT PINOUT & QSPI MULTIPLEXING", accent: hp_strk)
    #card_box(pad_x: 2.5pt, pad_y: 2.5pt)[
      #align(center)[#image("/docs/figures/pinout-ttihp27a.svg", height: 70mm)]
    ]
  ],
  [
    #sec_hdr("A2", "ROUTED TTIHP27A GDS LAYOUT (1,724.16 × 710.64 µm)", accent: sr_strk)
    // White card frame eliminates white-margin clash on dark background
    #block(width: 100%, fill: white, stroke: 0.8pt + rulecol, radius: 3.5pt, clip: true, {
      block(width: 100%, inset: (x: 3.5pt, y: 2.5pt), align(center)[#image("/docs/8x4-layout-ttihp27a.png", height: 34.5mm)])
      block(width: 100%, fill: lightbg, stroke: (top: 0.5pt + rulecol), inset: (x: 4.5pt, y: 2pt))[
        #text(font: "IBM Plex Mono", size: 5.3pt, fill: sub)[
          Bottom: 3× RM_IHPSG13_1P_256x32 SRAM (Banks 0/2/1). North spine: 43 pins (`29.8–191.0 µm`).
        ]
      ]
    })
    #v(2.5pt)
    #sec_hdr("A3", "POST-PNR TIMING & PHYSICAL SIGNOFF (ZERO WAIVERS)", accent: c0_strk)
    #card_box(pad_x: 4pt, pad_y: 2pt)[
      #set text(size: 5.9pt)
      #table(
        columns: (1.28fr, 0.9fr, 0.88fr, 0.92fr),
        inset: (x: 2.5pt, y: 1.5pt),
        stroke: (x: none, y: 0.35pt + rulecol),
        fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*Corner / Period*], [*Non-Latch*], [*Hold .10ns*], [*Hold .25ns*],
        [`slow` 50 MHz (20.0 ns)], [*`+0.0687 ns`*], [`+0.7609 ns`], [`+0.6109 ns`],
        [`slow` 48 MHz (20.832)], [*`+0.9007 ns`*], [`+0.7609 ns`], [`+0.6109 ns`],
        [`typ` 50 MHz (20.0 ns)], [`+3.4809 ns`], [`+0.4336 ns`], [`+0.2836 ns`],
        [`fast` 50 MHz (20.0 ns)], [`+3.8998 ns`], [`+0.2257 ns`], [*`+0.0757 ns`*],
      )
    ]
  ]
)

#v(4pt)

// Bottom Row: ISA v0.3 Bitfields (left) + Native Crisp Architecture Block & Summary (right)
#grid(
  columns: (1.58fr, 1fr),
  column-gutter: 7pt,
  [
    #sec_hdr("A4", "32-BIT INSTRUCTION ENCODING MATRIX (VERIFIED AGAINST tools/pe/isa.py)", accent: c2_strk)
    #card_box(pad_x: 2.5pt, pad_y: 2.5pt)[
      #align(center)[#image("/docs/figures/isa-bitfields.svg", height: 87mm)]
    ]
  ],
  [
    #sec_hdr("A5", "3-CORE MICROARCHITECTURE & SILICON BUDGET", accent: c1_strk)
    // Native crisp Typst architecture schematic (6pt+ readable typography instead of tiny 2.5pt downscaled SVG!)
    #card_box(pad_x: 4.5pt, pad_y: 3.5pt)[
      #set text(size: 5.9pt)
      #grid(
        columns: (0.88fr, 1.48fr, 0.88fr),
        column-gutter: 4pt,
        align: horizon,
        block(width: 100%, fill: hp_fill, stroke: 0.7pt + hp_strk, radius: 3pt, inset: 3.5pt)[
          #text(font: "IBM Plex Mono", size: 5.7pt, weight: "bold", fill: hp_txt)[QSPI HOSTPORT] \
          Source-sync SCK \
          1b / Quad 4b \
          Snap/Commit/Cancel \
          MMIO `0x000–80F` \
          #v(2pt)
          #text(font: "IBM Plex Mono", size: 5.3pt, fill: sub)[Flags `F0–F7` · `V0–V7`]
        ],
        stack(
          spacing: 2.5pt,
          block(width: 100%, fill: c0_fill, stroke: 0.7pt + c0_strk, radius: 3pt, inset: 3pt)[
            #text(font: "IBM Plex Mono", size: 5.8pt, weight: "bold", fill: c0_txt)[CORE 0 + LINE UNIT] \
            256×32 SRAM · 8/16w FIFO · CRC · `pe_line`
          ],
          block(width: 100%, fill: c1_fill, stroke: 0.7pt + c1_strk, radius: 3pt, inset: 3pt)[
            #text(font: "IBM Plex Mono", size: 5.8pt, weight: "bold", fill: c1_txt)[CORE 1 (ISA v0.3)] \
            256×32 SRAM · 8/16w FIFO · CRC-1..32
          ],
          block(width: 100%, fill: c2_fill, stroke: 0.7pt + c2_strk, radius: 3pt, inset: 3pt)[
            #text(font: "IBM Plex Mono", size: 5.8pt, weight: "bold", fill: c2_txt)[CORE 2 (LIVE-RELOAD)] \
            256×32 SRAM · 8/16w FIFO · Zero-stall swap
          ],
        ),
        block(width: 100%, fill: sr_fill, stroke: 0.7pt + sr_strk, radius: 3pt, inset: 3.5pt)[
          #text(font: "IBM Plex Mono", size: 5.7pt, weight: "bold", fill: sr_txt)[32-PIN MATRIX] \
          `P0–7`: `uio` (OD) \
          `P8–15`: `uo` \
          `P16–20`: `ui` \
          `P24–31`: `V0–7` \
          `SYNC_BYP` · `LATE`
        ],
      )
    ]
    #v(3pt)
    #card_box(fill: rgb("#F8FAFC"), stroke: 0.7pt + rulecol, pad_x: 4.5pt, pad_y: 3.5pt)[
      #set text(size: 5.9pt)
      #text(font: "IBM Plex Mono", size: 5.8pt, weight: "bold", fill: c0_txt)[TTIHP27A PHYSICAL & VERIFICATION METRICS] \
      #v(1.5pt)
      • *Area:* 1.225 mm² (55.2% stdcell, 60.7% incl. 3 SRAMs) \
      • *Cells:* 43,427 stdcells (3,882 seq, 25,678 comb, 79 ICG) \
      • *Routing:* 2.669 m wire, 344,621 vias, Metal2 61% / M3 67% \
      • *Power / IR:* 15.7 mW total (34 µW leak), 0.42 mV worst IR \
      • *Signoff:* 0 DRC · 0 KLayout DRC · 0 LVS · 0 Ant · 0 Slew/Cap \
      • *LATE_CLOCK:* 64 output/OE flops across 21 clock branches \
      • *Equiv / Formal:* 10,754 netlist equiv · 10,763 Hardcaml · 18 SBY · 118 Lean 4
    ]
  ]
)

#v(2pt)
#align(center)[
  #text(font: "IBM Plex Mono", size: 5.6pt, fill: muted)[
    Status: Digital verification & physical layout signoff complete on ttihp27a flow (LibreLane 3.1.0.dev4 + PDK 89d42ee6); silicon not yet fabricated.  ·  Turn over for MMIO Map, ISA Tables, QSPI Timing & Cookbook.
  ]
]

#pagebreak()

// ============================================================================
// SIDE B: COMPLETE MMIO MAP + ISA TABLES + HOST PORT + PROTOCOL COOKBOOK
// ============================================================================
#banner("SIDE B · REGISTERS, ISA & COOKBOOK")

#grid(
  columns: (1.06fr, 1.04fr, 0.96fr),
  column-gutter: 7pt,

  // ---- COLUMN 1: COMPLETE MMIO REGISTER MAP ----
  [
    #sec_hdr("B1", "GLOBAL MMIO REGISTERS (32-BIT WORD ADDR)", accent: hp_strk)
    #card_box(pad_x: 4pt, pad_y: 3pt)[
      #set text(size: 6.1pt)
      #table(
        columns: (0.72fr, 0.85fr, 0.30fr, 1.85fr),
        inset: (x: 2.5pt, y: 2.0pt),
        stroke: (x: none, y: 0.35pt + rulecol),
        fill: (_, y) => if y == 0 { hp_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*Addr*], [*Name*], [*RW*], [*Bitfields & Semantics*],
        [`0x000–2FF`], [`IMEM[0..2]`], [W], [3×256-word private SRAM banks (`256·c + pc`)],
        [`0x400+20c`], [`CORE[c]`], [—], [Per-core control/status/FIFO block (below)],
        [`0x800`], [`ID`], [R], [`0x50453303`: `"PE"`, 3 banks, 3 cores, ISA v0.3],
        [`0x801`], [`CTRL`], [RW], [`[3:0]` en; W1P: `[11:8]` restart, `[19:16]` FIFO clr],
        [`0x802`], [`FLAGS_SET`], [RW], [R: `F[7:0]`; W: set bits where 1],
        [`0x803`], [`FLAGS_CLR`], [RW], [R: `F[7:0]`; W: clear bits where 1],
        [`0x804`], [`SYNC_BYP`], [W], [`[7:0]` P0–7, `[20:16]` P16–20: 1-flop sync bypass],
        [`0x805`], [`POWN_LO`], [W], [`[2i+1:2i]` core owner of pin `i` (`0..15`)],
        [`0x806`], [`POWN_HI`], [W], [`[2i+1:2i]` core owner of pin `16+i`],
        [`0x807`], [`OD_MASK`], [W], [`[7:0]` open-drain enable for `P0..P7` (`uio`)],
        [`0x808`], [`PINS`], [R], [Live synchronized `pins_in[31:0]`],
        [`0x809`], [`PIN_OUT`], [RW], [Pin output latches (host write overrides cycle)],
        [`0x80A`], [`PIN_OE`], [RW], [Pin output enables (host write overrides cycle)],
        [`0x80B`], [`HOSTCFG`], [W], [`[0]` `QUAD_EN`: enable 4-bit SPI cmds (`0x4x`)],
        [`0x80C`], [`LINECFG`], [W], [Core 0 Line Unit coding / stuff / EOP config],
        [`0x80D`], [`LINEDIV`], [W], [Core 0 Line Unit TX/RX bit-clock divider],
        [`0x80E`], [`LINEPINS`], [W], [Core 0 Line Unit TX/RX/diff pin selectors],
        [`0x80F`], [`LINESTAT`], [R], [Core 0 Line Unit TX/RX/EOP/error status],
      )
    ]

    #v(4.5pt)
    #sec_hdr("B2", "PER-CORE BLOCK (BASE 0x0400 + 0x20·c)", accent: c0_strk)
    #card_box(pad_x: 4pt, pad_y: 3pt)[
      #set text(size: 6.1pt)
      #table(
        columns: (0.45fr, 0.78fr, 0.30fr, 2.15fr),
        inset: (x: 2.5pt, y: 1.95pt),
        stroke: (x: none, y: 0.35pt + rulecol),
        fill: (_, y) => if y == 0 { c0_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*Off*], [*Name*], [*RW*], [*Bitfields*],
        [`0x00`], [`CLKDIV`], [W], [`[23:8]` INT (rst 1), `[7:0]` FRAC (`1/256`)],
        [`0x01`], [`PINCTRL0`], [W], [`[4:0]` OUT_B, `[13:8]` OUT_N, `[20:16]` SET_B, `[26:24]` SET_N],
        [`0x02`], [`PINCTRL1`], [W], [`[4:0]` SIDE_B, `[10:8]` SIDE_N, `[12]` OPT, `[13]` OE, `[20:16]` IN_B],
        [`0x03`], [`SHIFTCTRL`], [W], [`[0]` OSR_R, `[1]` ISR_R, `[2]` APULL, `[3]` APUSH, `[4]` FJOIN_TX, `[12:8]` PT, `[20:16]` PU],
        [`0x04`], [`ENTRY`], [W], [`[9:0]` restart PC (reset `256·c`)],
        [`0x05`], [`WRAP`], [W], [`[9:0]` WRAP_BOTTOM, `[25:16]` WRAP_TOP],
        [`0x06`], [`CRCCTRL`], [W], [`[15:0]` POLY_LO, `[19:16]` W_LO, `[20]` IN_T, `[21]` OUT_T, `[23]` W_HI],
        [`0x07`], [`CRC`], [RW], [`[31:0]` CRC state (widths 1..32, masked)],
        [`0x08`], [`PC`], [RW], [`[9:0]` live PC (writes jump directly)],
        [`0x09`], [`STATUS`], [R], [`[3:0]` TXF, `[7:4]` RXF, `[8]` Z, `[9]` C, `[10]` T, `[12]` STL, `[13]` HLT, `[14]` FLT],
        [`0x0A–D`], [`R0–R3`], [RW], [Four 16-bit general-purpose registers],
        [`0x0E–F`], [`ISR/OSR`], [R], [32-bit input & output shift registers],
        [`0x10`], [`FIFO`], [RW], [W: push TXF (drop if full); R: pop RXF (0 if empty)],
        [`0x11`], [`POLY_HI`], [W], [`[15:0]` POLY[31:16] for 17..32-bit CRC],
      )
      #v(2pt)
      #text(size: 5.7pt, fill: sub)[Config regs are write-only (reads return 0) — saved ≈33% routing congestion.]
    ]
  ],

  // ---- COLUMN 2: ISA DECODING TABLES & HOST PORT ----
  [
    #sec_hdr("B3", "JMP / CALL CONDITIONS  [18:15]  &  ALU / WAIT / PIN", accent: c2_strk)
    #card_box(pad_x: 3.5pt, pad_y: 3pt)[
      #set text(size: 5.95pt)
      #table(
        columns: (0.36fr, 0.72fr, 1.08fr, 0.36fr, 0.66fr, 1.04fr),
        inset: (x: 1.8pt, y: 1.85pt),
        stroke: (x: none, y: 0.35pt + rulecol),
        fill: (_, y) => if y == 0 { c2_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*c*], [*Syn*], [*Condition*], [*c*], [*Syn*], [*Condition*],
        [`0`], [(none)], [always (`sel=0`)], [`8`], [`c`], [ALU carry `C=1`],
        [`0*`], [`!t`], [`T=0` (`sel=1`, v0.3)], [`9`], [`!c`], [ALU carry `C=0`],
        [`1`], [`!rN`], [`rN == 0`], [`10`], [`t`], [WAIT timeout `T=1`],
        [`2`], [`rN`], [`rN != 0`], [`11`], [`!osre`], [OSR not empty],
        [`3`], [`rN--`], [post-dec `!= 0`], [`12`], [`txne`], [TX FIFO non-empty],
        [`4`], [`pin P`], [`pins[P] == 1`], [`13`], [`rxf`], [RX FIFO full],
        [`5`], [`!pin P`], [`pins[P] == 0`], [`14`], [`f K`], [Flag `F[K] == 1`],
        [`6`], [`z`], [ALU zero `Z=1`], [`15`], [`!f K`], [Flag `F[K] == 0`],
        [`7`], [`!z`], [ALU zero `Z=0`], [—], [`ret`], [`mov pc, lr` (bank)],
      )
      #v(3pt)
      #grid(
        columns: (1fr, 1fr),
        column-gutter: 5pt,
        [
          #text(font: "IBM Plex Mono", size: 5.9pt, weight: "bold", fill: c0_txt)[WAIT KIND `[18:16]`] \
          #text(font: "IBM Plex Mono", size: 5.75pt)[
            `0`: `1 pin`  ·  `1`: `0 pin` \
            `2`: `rise`   ·  `3`: `fall` \
            `4`: `edge`   ·  `5`: `1 flag` \
            `6`: `0 flag` ·  `7`: `pins != rref` \
            Qual: `if pin qpin == qpol`
          ]
        ],
        [
          #text(font: "IBM Plex Mono", size: 5.9pt, weight: "bold", fill: c1_txt)[ALU `[18:16]` · PIN · MOV] \
          #text(font: "IBM Plex Mono", size: 5.75pt)[
            ALU: `0:add 1:sub 2:and 3:or` \
            `4:xor 5:shl 6:shr 7:cmp` \
            PIN: `0:lo 1:hi 2:tog 3:hiz` \
            MOV: `0:id 1:~ 2::: 3:[tbl]`
          ]
        ]
      )
    ]

    #v(4.5pt)
    #sec_hdr("B4", "HOST PORT SPI / QSPI PROTOCOL & TIMING", accent: hp_strk)
    #card_box(pad_x: 4pt, pad_y: 3.5pt)[
      #set text(size: 6.1pt)
      *SPI Mode 0 (CPOL=0, CPHA=0), MSB first, source-synchronous SCK.* \
      Frame: `cmd[7:0] (1b)` → `addr[15:0]` → `[8 dummy SCK, reads]` → `words...`
      #v(2pt)
      #table(
        columns: (0.65fr, 0.72fr, 1.05fr, 1.7fr),
        inset: (x: 2.5pt, y: 1.9pt),
        stroke: (x: none, y: 0.35pt + rulecol),
        fill: (_, y) => if y == 0 { hp_fill } else if calc.odd(y) { white } else { rgb("#F8FAFC") },
        [*1-Bit*], [*Quad*], [*Command*], [*Behavior*],
        [`0x02`], [`0x42`], [`WRITE`], [32b words; `addr += 1` each word],
        [`0x0A`], [`0x4A`], [`WRITE_FIXED`], [Burst to fixed `addr` (TX FIFO)],
        [`0x03`], [`0x43`], [`READ`], [8 dummy SCK; `addr += 1`],
        [`0x0B`], [`0x4B`], [`READ_FIXED`], [8 dummy SCK; fixed `addr` (RX FIFO)],
      )
      #v(2.5pt)
      #text(font: "IBM Plex Mono", size: 5.8pt, fill: sub)[
        *Min timing (in `clk` cycles):* `T_sck ≥ 1`, `t_hi/t_lo ≥ 0.5`, `CS↓→SCK↑ ≥ 1`, `SCK↓→CS↑ ≥ 1`, `CS↑ gap ≥ 4`, `rst_n↑→CS↓ ≥ 7`. \
        *Read reservation:* `snap` reserves RXF head (1 ahead); `commit` pops only after bit 0 clocks out; early `CS↑` triggers `cancel` (0 words lost). \
        *Board note:* RTL proves `SCK=clk` (193 Mbit/s); board pads assumed to need `SCK ≤ clk/2` for reads until silicon is measured.
      ]
    ]

    #v(4.5pt)
    #sec_hdr("B5", "CORE 0 LINE UNIT MENU (LINECFG / LINEDIV)", accent: c0_strk)
    #card_box(pad_x: 4pt, pad_y: 3pt)[
      #text(size: 6.1pt)[
        Hardware bit-layer coprocessor attached to Core 0 (`in line, N` / `out line, N`): \
        • *Codings:* NRZ, NRZI (USB), Manchester (10BASE-T), optional bit-stuffing (USB 6×1 / CAN 5×same), EOP detection (`SE0` / carrier loss). \
        • *CDR:* Dual-edge receive phase tracker (`±13.5 ns` IEEE 802.3 jitter @ 50 MHz). \
        • *Scope:* Fixed selectable menu; protocols outside the menu run purely in core firmware (`19/19` candidate list + `pulse-teach` + `BMC-8`).
      ]
    ]
  ],

  // ---- COLUMN 3: PROTOCOL COOKBOOK & JUDGE VERIFICATION ----
  [
    #sec_hdr("B6", "PROTOCOL FIRMWARE COOKBOOK (REAL IDIOMS)", accent: c1_strk)
    #card_box(fill: rgb("#F8FAFC"), stroke: 0.7pt + c1_strk, pad_x: 4.5pt, pad_y: 3.5pt)[
      #set text(size: 5.85pt)
      #text(font: "IBM Plex Mono", weight: "bold", fill: c1_txt)[1. I²C START + Mid-Byte Fault Recovery (i2c_device.pasm)]
      #v(-2pt)
      ```pasm
      wait fall SDA if pin SCL == 1 ; 1-instr START
      wait rise SCL timeout r0      ; bounded wait
      jmp t, recover_idle           ; never wedges
      ```
      #v(2pt)
      #text(font: "IBM Plex Mono", weight: "bold", fill: c0_txt)[2. Dual-Age 100 Mbit/s RMII RX (SYNC_BYPASS=0x0C)]
      #v(-2pt)
      ```pasm
      ; RXD0→uio0(2ff)+uio2(1ff), RXD1→uio1+uio3
      in pins, 5        ; 2 clocks of dibits / cyc!
      jmp pin CRS, loop ; free cycle checks carrier
      ```
      #v(2pt)
      #text(font: "IBM Plex Mono", weight: "bold", fill: c2_txt)[3. Hardware CRC-1..32 Tap + Table Lookup (v0.3)]
      #v(-2pt)
      ```pasm
      mov crc, r0       ; seed CRC (CRCCTRL poly)
      in  pins, 8       ; shift 8b + clock CRC tap
      mov osr, [r1]     ; bank-local table lookup
      ```
      #v(2pt)
      #text(font: "IBM Plex Mono", weight: "bold", fill: hp_txt)[4. Zero-Stall Core 2 Live Hot-Swap (Host SPI)]
      #v(-2pt)
      ```text
      WR CTRL  = 0x0000_0003  # halt C2; keep C0+C1
      WR IMEM2 = [77 words]   # load SENT to Bank 2
      WR CTRL  = 0x0000_0407  # restart + enable C2
      ```
    ]

    #v(4.5pt)
    #sec_hdr("B7", "POST-FREEZE PROOFS & EPISTEMIC LEDGER", accent: sr_strk)
    #card_box(pad_x: 4.5pt, pad_y: 3pt)[
      #set text(size: 5.85pt)
      • *Pulse-Teach (`879826646236892377`):* 8/8 valid (`280 ps` `ttihp27a` SDF), 18/18 silent. \
      • *Live Reload & I²C:* Core 2 SENT↔UART (`280 ps` SDF) + 28/28 I²C recovery. \
      • *Agent `BMC-8` & 19 List:* 141w (*12/12* pos `0.0172%` SDF, 50/30 µs + *8/8* silent); 19/19 list. \
      • *Digital Speed:* *14/14* `rel1` slow SDF (`400M` cont. RX, `1.00G` burst FD). \
      • *Formal / Equiv / Lean:* *10/10* precheck, *10,754* netlist equiv, *118* Lean 4 thms (0 sorry) + Python diff 1,078 frames, Hardcaml *10,763*, 18 SBY. \
      • *FPGA:* v0.2 Linux USB + fabric Eth bridge; v0.3 smoke + 193.6M QSPI (not fab'd).
    ]

    #v(4.5pt)
    #sec_hdr("B8", "JUDGE REPRODUCTION (48 MHz RTL / SLOW SDF)", accent: er_strk)
    #card_box(fill: er_fill, stroke: 0.7pt + er_strk, pad_x: 4.5pt, pad_y: 3pt)[
      ```sh
      # Quick RTL replay (~20s, works from ZIP/clone):
      python3 docs/judge/replay.py --source . \
        --demo pulse-teach --seed 879826646236892377 \
        --rtl --out out-rtl
      # Hash-checked ttihp27a slow SDF replay:
      python3 docs/judge/fetch_pdk_models.py --out pdk
      python3 docs/judge/replay.py --source . \
        --demo pulse-teach --seed 879826646236892377 \
        --release-artifact wirelingo-submission \
        --pdk-root pdk --sdf slow.sdf --corner slow \
        --out out-sdf
      ```
    ]
  ]
)
