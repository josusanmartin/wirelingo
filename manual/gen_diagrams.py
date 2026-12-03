#!/usr/bin/env python3
"""Generate Wirelingo's cohesive vector diagram suite (docs/figures/*.svg).

Design language: Swiss Precision Silicon Monograph (HP Journal / Tektronix / RP2040).
Data-locked inputs:
  - tools/pe/isa.py: all 14 opcode encodings mechanically verified
  - manual/floorplan_data.json: die, SRAM macro, FIFO cluster, and north-pin geometry
    extracted directly from routed ttihp27a DEF via manual/extract_floorplan.py
  - docs/sent-fast/live-reload-slow.json: recorded gate-level UART & I2C pin transitions

Usage:
    python3 manual/gen_diagrams.py           # regenerate all 11 SVGs
    python3 manual/gen_diagrams.py --check   # verify committed SVGs match
"""
from __future__ import annotations

import argparse
from html import escape
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from pe import isa  # noqa: E402

OUT_DIR = ROOT / "docs/figures"
FLOORPLAN_JSON = Path(__file__).resolve().parent / "floorplan_data.json"
LIVE_RELOAD_JSON = ROOT / "docs/sent-fast/live-reload-slow.json"

# ---- Unified Swiss Technical Palette ----
C = {
    "bg": "#FAF9F5",         # warm archival paper
    "card": "#FFFFFF",       # crisp inset panel
    "ink": "#141923",        # deep obsidian slate
    "sub": "#475569",        # secondary graphite
    "muted": "#64748B",      # fine labels
    "grid": "#E2E6EE",       # subtle blueprint grid
    "rule": "#CBD5E1",       # hairline borders
    "darkrule": "#334155",   # strong borders
    # Semantic accents
    "c0_fill": "#EFF6FF", "c0_stroke": "#1D4ED8", "c0_text": "#1E3A8A",  # Core 0 / Line Unit
    "c1_fill": "#F0FDFA", "c1_stroke": "#0F766E", "c1_text": "#134E4A",  # Core 1 / FIFOs
    "c2_fill": "#FFF7ED", "c2_stroke": "#C2410C", "c2_text": "#7C2D12",  # Core 2 / v0.3 / Timing
    "hp_fill": "#F5F3FF", "hp_stroke": "#6D28D9", "hp_text": "#4C1D95",  # Host Port / Pins
    "sr_fill": "#F7FEE7", "sr_stroke": "#4D7C0F", "sr_text": "#365314",  # SRAM Macros
    "er_fill": "#FEF2F2", "er_stroke": "#B91C1C", "er_text": "#7F1D1D",  # Fault / Limit / Boundary
    "am_fill": "#FEFCE8", "am_stroke": "#A16207", "am_text": "#713F12",  # Warning / Highlight
    "sl_fill": "#F1F5F9", "sl_stroke": "#475569", "sl_text": "#1E293B",  # Neutral hardware block
}

FONT_SANS = "'IBM Plex Sans', 'Inter', 'Liberation Sans', 'Helvetica Neue', Arial, sans-serif"
FONT_MONO = "'IBM Plex Mono', 'JetBrains Mono', 'Liberation Mono', 'DejaVu Sans Mono', monospace"


def svg_wrap(w: int, h: int, title: str, body: str, defs: str = "") -> str:
    # NOTE: Never set `fill` in CSS classes so inline SVG `fill="..."` attributes
    # always take precedence cleanly in every SVG renderer (browsers, Typst, rsvg).
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
        f'fill="{C["ink"]}" role="img" aria-label="{escape(title)}">\n'
        f"<title>{escape(title)}</title>\n"
        f"<defs>\n"
        f'  <style>\n'
        f'    .sans {{ font-family: {FONT_SANS}; }}\n'
        f'    .mono {{ font-family: {FONT_MONO}; }}\n'
        f'    .title {{ font-family: {FONT_SANS}; font-weight: 700; }}\n'
        f'    .sub {{ font-family: {FONT_SANS}; font-weight: 400; }}\n'
        f'    .kicker {{ font-family: {FONT_MONO}; font-weight: 600; font-size: 11px; letter-spacing: 0.07em; }}\n'
        f'    .lbl {{ font-family: {FONT_SANS}; font-weight: 600; font-size: 13px; }}\n'
        f'    .sm {{ font-family: {FONT_SANS}; font-weight: 400; font-size: 11.5px; }}\n'
        f'    .code {{ font-family: {FONT_MONO}; font-weight: 500; font-size: 11.2px; }}\n'
        f'    .tiny {{ font-family: {FONT_MONO}; font-weight: 500; font-size: 10px; }}\n'
        f'  </style>\n'
        f'  <marker id="arr" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">\n'
        f'    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="{C["darkrule"]}"/>\n'
        f'  </marker>\n'
        f'  <marker id="arr-c0" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">\n'
        f'    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="{C["c0_stroke"]}"/>\n'
        f'  </marker>\n'
        f'  <marker id="arr-hp" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">\n'
        f'    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="{C["hp_stroke"]}"/>\n'
        f'  </marker>\n'
        f'  <marker id="arr-c2" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">\n'
        f'    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="{C["c2_stroke"]}"/>\n'
        f'  </marker>\n'
        f'  <marker id="arr-sr" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">\n'
        f'    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="{C["sr_stroke"]}"/>\n'
        f'  </marker>\n'
        f"{defs}"
        f"</defs>\n"
        f'<rect x="0.5" y="0.5" width="{w-1}" height="{h-1}" rx="8" fill="{C["bg"]}" stroke="{C["rule"]}"/>\n'
        f"{body}\n"
        f"</svg>\n"
    )


def header_bar(w: int, kicker: str, title: str, subtitle: str, badge: str = "") -> str:
    parts = [
        f'<text x="24" y="25" class="kicker" fill="{C["sub"]}">{escape(kicker)}</text>',
        f'<text x="24" y="50" class="title" font-size="20" fill="{C["ink"]}">{escape(title)}</text>',
        f'<text x="24" y="69" class="sub" font-size="12.2" fill="{C["sub"]}">{escape(subtitle)}</text>',
        f'<line x1="24" y1="81" x2="{w-24}" y2="81" stroke="{C["rule"]}" stroke-width="1"/>',
    ]
    if badge:
        bw = max(144, len(badge) * 7.4 + 24)
        bx = w - 24 - bw
        parts.append(
            f'<rect x="{bx}" y="17" width="{bw}" height="26" rx="4" fill="{C["c0_fill"]}" stroke="{C["c0_stroke"]}" stroke-width="1"/>'
            f'<text x="{bx + bw/2:.1f}" y="34" text-anchor="middle" class="mono" font-size="11.2" font-weight="600" fill="{C["c0_text"]}">{escape(badge)}</text>'
        )
    return "\n".join(parts)


def box(x: float, y: float, w: float, h: float, fill: str, stroke: str, rx: int = 5, sw: float = 1.2, dash: str = "") -> str:
    d = f' stroke-dasharray="{dash}"' if dash else ""
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{d}/>'


def badge_pill(x: float, y: float, text: str, fill: str, stroke: str, text_col: str, w: float | None = None, h: float = 18) -> str:
    bw = w if w is not None else max(40, len(text) * 6.8 + 14)
    return (
        f'<rect x="{x}" y="{y}" width="{bw:.1f}" height="{h}" rx="3" fill="{fill}" stroke="{stroke}" stroke-width="0.9"/>'
        f'<text x="{x + bw/2:.1f}" y="{y + h - 5.0:.1f}" text-anchor="middle" class="mono" font-size="10.0" font-weight="600" fill="{text_col}">{escape(text)}</text>'
    )


# ==============================================================================
# 1. ARCHITECTURE DIAGRAM (docs/figures/architecture-8x4.svg)
# ==============================================================================
def gen_architecture() -> str:
    w, h = 1120, 626
    p: list[str] = []
    p.append(header_bar(
        w,
        "SYSTEM MICROARCHITECTURE",
        "Wirelingo 8×4 Three-Core Protocol Emulator ASIC (ISA v0.3)",
        "Three independent bit-banging cores with private 256×32 SRAMs, joinable FIFOs, Core 0 Line Unit, and QSPI host port",
        "IHP SG13CMOS5L · 50 MHz",
    ))

    # Left column: External Host + SPI/QSPI Host Port
    p.append(box(24, 96, 182, 128, C["card"], C["rule"], 6))
    p.append(f'<text x="35" y="116" class="kicker" fill="{C["sub"]}">EXTERNAL HOST</text>')
    p.append(f'<text x="35" y="135" class="lbl" fill="{C["ink"]}">RP2350 / FPGA / MCU</text>')
    p.append(f'<text x="35" y="153" class="sm" fill="{C["sub"]}">• Assembles .pasm offline</text>')
    p.append(f'<text x="35" y="169" class="sm" fill="{C["sub"]}">• Loads IMEM over SPI/QSPI</text>')
    p.append(f'<text x="35" y="185" class="sm" fill="{C["sub"]}">• Streams FIFOs or idles</text>')
    p.append(f'<text x="35" y="201" class="sm" fill="{C["sub"]}">• Live-reloads idle cores</text>')
    p.append(badge_pill(35, 205, "SPI 1b / QUAD 4b", C["hp_fill"], C["hp_stroke"], C["hp_text"], 124, 16))

    p.append(box(24, 256, 182, 224, C["hp_fill"], C["hp_stroke"], 6, 1.5))
    p.append(f'<text x="35" y="276" class="kicker" fill="{C["hp_text"]}">HOST PORT (pe_hostport)</text>')
    p.append(f'<text x="35" y="295" class="lbl" fill="{C["hp_text"]}">Source-Sync QSPI Slave</text>')
    p.append(f'<text x="35" y="313" class="code" font-size="10.4" fill="{C["ink"]}">SCK domain ↔ clk domain</text>')
    p.append(f'<text x="35" y="330" class="sm" fill="{C["sub"]}">• 2-flop CDC synchronizers</text>')
    p.append(f'<text x="35" y="346" class="sm" fill="{C["sub"]}">• Formal ref-equiv (P1–P6)</text>')
    p.append(f'<text x="35" y="362" class="sm" fill="{C["sub"]}">• Snap / commit / cancel</text>')
    p.append(f'<text x="35" y="378" class="sm" fill="{C["sub"]}">  FIFO read reservations</text>')
    p.append(f'<text x="35" y="394" class="sm" fill="{C["sub"]}">• Burst WRITE/READ_FIXED</text>')
    p.append(box(33, 407, 164, 62, C["card"], C["hp_stroke"], 4, 0.9))
    p.append(f'<text x="41" y="423" class="code" font-size="10.2" fill="{C["hp_text"]}">MMIO Word Space</text>')
    p.append(f'<text x="41" y="438" class="tiny" fill="{C["muted"]}">0x000–2FF IMEM Banks 0–2</text>')
    p.append(f'<text x="41" y="451" class="tiny" fill="{C["muted"]}">0x400–45F Core 0–2 Regs</text>')
    p.append(f'<text x="41" y="464" class="tiny" fill="{C["muted"]}">0x800–80F Global / Line</text>')

    p.append(f'<line x1="115" y1="224" x2="115" y2="253" stroke="{C["hp_stroke"]}" stroke-width="1.8" marker-end="url(#arr-hp)" marker-start="url(#arr-hp)"/>')
    p.append(f'<text x="122" y="244" class="tiny" fill="{C["hp_text"]}">CS_n, SCK, IO[3:0]</text>')

    p.append(box(24, 500, 182, 96, C["sl_fill"], C["sl_stroke"], 6, 1.2))
    p.append(f'<text x="35" y="520" class="kicker" fill="{C["sub"]}">INTER-CORE FABRIC</text>')
    p.append(f'<text x="35" y="539" class="lbl" fill="{C["ink"]}">8 Shared Flags F0–F7</text>')
    p.append(f'<text x="35" y="555" class="sm" fill="{C["sub"]}">set / clr / tog / wait 1|0</text>')
    p.append(f'<text x="35" y="574" class="lbl" fill="{C["ink"]}">8 Virtual Pins V0–V7</text>')
    p.append(f'<text x="35" y="590" class="sm" fill="{C["sub"]}">P24–P31 on-chip wire bus</text>')

    bus_x = 232
    p.append(f'<line x1="206" y1="365" x2="{bus_x}" y2="365" stroke="{C["hp_stroke"]}" stroke-width="2.2"/>')
    p.append(f'<line x1="{bus_x}" y1="164" x2="{bus_x}" y2="545" stroke="{C["hp_stroke"]}" stroke-width="2.4"/>')
    p.append(f'<text x="{bus_x - 8}" y="318" text-anchor="middle" transform="rotate(-90 {bus_x - 8} 318)" class="tiny" font-weight="700" fill="{C["hp_text"]}">32-BIT HOST BUS</text>')
    p.append(f'<line x1="{bus_x}" y1="545" x2="209" y2="545" stroke="{C["hp_stroke"]}" stroke-width="1.4" marker-end="url(#arr-hp)"/>')

    core_specs = [
        (0, 96,  C["c0_fill"], C["c0_stroke"], C["c0_text"], "CORE 0 (0x000–0x0FF)", "+ Line Unit (Core 0 exclusive)"),
        (1, 266, C["c1_fill"], C["c1_stroke"], C["c1_text"], "CORE 1 (0x100–0x1FF)", "Identical ISA v0.3 engine"),
        (2, 436, C["c2_fill"], C["c2_stroke"], C["c2_text"], "CORE 2 (0x200–0x2FF)", "Hot-swappable live-reload bank"),
    ]
    for cid, cy, fill, stroke, tcol, label, note in core_specs:
        ch = 154 if cid == 0 else 150
        p.append(box(254, cy, 576, ch, fill, stroke, 6, 1.5))
        p.append(f'<text x="266" y="{cy+20}" class="kicker" fill="{tcol}">{escape(label)}</text>')
        p.append(f'<text x="454" y="{cy+20}" class="sm" fill="{tcol}">{escape(note)}</text>')

        p.append(f'<line x1="{bus_x}" y1="{cy+68}" x2="252" y2="{cy+68}" stroke="{C["hp_stroke"]}" stroke-width="1.6" marker-end="url(#arr-hp)"/>')

        p.append(box(264, cy+31, 130, 72, C["sr_fill"], C["sr_stroke"], 4, 1.1))
        p.append(f'<text x="329" y="{cy+49}" text-anchor="middle" class="lbl" font-size="12" fill="{C["sr_text"]}">IMEM Bank {cid}</text>')
        p.append(f'<text x="329" y="{cy+65}" text-anchor="middle" class="code" font-size="10.4" fill="{C["ink"]}">256 × 32b SRAM</text>')
        p.append(f'<text x="329" y="{cy+80}" text-anchor="middle" class="tiny" fill="{C["muted"]}">RM_IHPSG13_1P</text>')
        p.append(f'<text x="329" y="{cy+94}" text-anchor="middle" class="tiny" fill="{C["muted"]}">1-port, private</text>')

        p.append(box(264, cy+108, 130, 35, C["card"], stroke, 4, 0.9))
        p.append(f'<text x="329" y="{cy+123}" text-anchor="middle" class="code" font-size="10.2" fill="{tcol}">TXF 8w · RXF 8w</text>')
        p.append(f'<text x="329" y="{cy+137}" text-anchor="middle" class="tiny" fill="{C["muted"]}">latch · FJOIN→16w</text>')

        ew = 250 if cid == 0 else 410
        p.append(box(408, cy+31, ew, 112, C["card"], stroke, 4, 1.1))
        p.append(f'<text x="418" y="{cy+49}" class="lbl" font-size="12.2" fill="{tcol}">Execution Core (pe_core)</text>')
        if cid == 0:
            p.append(f'<text x="418" y="{cy+66}" class="code" font-size="10.2">R0–R3 (16b) · ALU · CMPW · LR</text>')
            p.append(f'<text x="418" y="{cy+82}" class="code" font-size="10.2">OSR/ISR (32b) · TICKS (16b)</text>')
            p.append(f'<text x="418" y="{cy+98}" class="code" font-size="10.2">WAIT: edge + qual + timeout</text>')
            p.append(f'<text x="418" y="{cy+114}" class="code" font-size="10.2">CRC-1..32 tap · Frac CLKDIV</text>')
            p.append(f'<text x="418" y="{cy+130}" class="code" font-size="10.2">Side-set + delay · CALL/RET</text>')
            p.append(box(668, cy+31, 152, 112, C["c0_fill"], C["c0_stroke"], 4, 1.2))
            p.append(f'<text x="744" y="{cy+49}" text-anchor="middle" class="lbl" font-size="12" fill="{C["c0_text"]}">Line Unit</text>')
            p.append(f'<text x="744" y="{cy+64}" text-anchor="middle" class="tiny" fill="{C["muted"]}">(pe_line · Core 0)</text>')
            p.append(f'<text x="677" y="{cy+82}" class="sm" fill="{C["sub"]}">• NRZ / NRZI / Manch</text>')
            p.append(f'<text x="677" y="{cy+98}" class="sm" fill="{C["sub"]}">• Bit stuff &amp; EOP</text>')
            p.append(f'<text x="677" y="{cy+114}" class="sm" fill="{C["sub"]}">• Dual-edge CDR</text>')
            p.append(f'<text x="677" y="{cy+130}" class="sm" fill="{C["sub"]}">• USB-FS / 10BASE-T</text>')
            p.append(f'<line x1="658" y1="{cy+86}" x2="666" y2="{cy+86}" stroke="{C["c0_stroke"]}" stroke-width="1.4" marker-end="url(#arr-c0)"/>')
        else:
            p.append(f'<text x="418" y="{cy+67}" class="code" font-size="10.0">Regs:     R0–R3 (16b) · OSR/ISR (32b) · PC/LR · TICKS</text>')
            p.append(f'<text x="418" y="{cy+84}" class="code" font-size="10.0">Timing:   16.8 Frac CLKDIV · Side-set + 8b delay</text>')
            p.append(f'<text x="418" y="{cy+101}" class="code" font-size="10.0">Datapath: 16b ALU + CMPW · HW CRC-1..32 · CALL/RET</text>')
            p.append(f'<text x="418" y="{cy+118}" class="code" font-size="10.0">Triggers: WAIT edge + 2nd-pin qual + 16b timeout</text>')
            p.append(f'<text x="418" y="{cy+135}" class="tiny" fill="{C["muted"]}">Private SRAM reloads a stopped core without stalling peers</text>')

        p.append(f'<line x1="394" y1="{cy+66}" x2="406" y2="{cy+66}" stroke="{C["sr_stroke"]}" stroke-width="1.5" marker-end="url(#arr-sr)"/>')
        p.append(f'<line x1="394" y1="{cy+124}" x2="406" y2="{cy+124}" stroke="{stroke}" stroke-width="1.4" marker-end="url(#arr)"/>')
        p.append(f'<line x1="830" y1="{cy+76}" x2="862" y2="{cy+76}" stroke="{stroke}" stroke-width="1.8" marker-end="url(#arr)" marker-start="url(#arr)"/>')

    # Right column: Pin Routing Matrix & Pads
    p.append(box(864, 96, 232, 492, C["card"], C["darkrule"], 6, 1.5))
    p.append(f'<text x="876" y="117" class="kicker" fill="{C["sub"]}">PIN ROUTING &amp; PAD RING</text>')
    p.append(f'<text x="876" y="137" class="lbl" fill="{C["ink"]}">32-Pin Space (P0–P31)</text>')

    p.append(box(875, 150, 210, 84, C["hp_fill"], C["hp_stroke"], 4, 1.0))
    p.append(f'<text x="884" y="168" class="lbl" font-size="11.8" fill="{C["hp_text"]}">Per-Pin Ownership Mux</text>')
    p.append(f'<text x="884" y="185" class="sm" font-size="11" fill="{C["sub"]}">• PIN_OWNER_LO/HI (2b/pin)</text>')
    p.append(f'<text x="884" y="201" class="sm" font-size="11" fill="{C["sub"]}">• OD_MASK open-drain (P0–7)</text>')
    p.append(f'<text x="884" y="217" class="sm" font-size="11" fill="{C["sub"]}">• LATE_CLOCK: 64 out/oe ffs</text>')

    p.append(box(875, 246, 210, 76, C["c1_fill"], C["c1_stroke"], 4, 1.0))
    p.append(f'<text x="884" y="264" class="lbl" font-size="11.8" fill="{C["c1_text"]}">Input Sync &amp; Edge Track</text>')
    p.append(f'<text x="884" y="281" class="sm" font-size="11" fill="{C["sub"]}">• Default 2-flop synchronizers</text>')
    p.append(f'<text x="884" y="297" class="sm" font-size="11" fill="{C["sub"]}">• SYNC_BYPASS: 1-flop mode</text>')
    p.append(f'<text x="884" y="313" class="sm" font-size="10.8" fill="{C["sub"]}">  (dual-age capture for RMII)</text>')

    pad_groups = [
        (336, "uio[7:0] ↔ P0–P7", "8 bidir · open-drain capable", C["c1_stroke"], C["c1_fill"]),
        (408, "uo[7:0]  → P8–P15", "8 out · uo[7:4] w/ QSPI", C["c0_stroke"], C["c0_fill"]),
        (480, "ui[7:0]  ← P16–P23", "5 proto in + SPI hostport", C["c2_stroke"], C["c2_fill"]),
    ]
    for py, pname, pdesc, ps, pf in pad_groups:
        p.append(box(875, py, 210, 60, pf, ps, 4, 1.1))
        p.append(f'<text x="884" y="{py+21}" class="code" font-size="11.5" font-weight="600" fill="{C["ink"]}">{escape(pname)}</text>')
        p.append(f'<text x="884" y="{py+39}" class="sm" font-size="10.8" fill="{C["sub"]}">{escape(pdesc)}</text>')
        p.append(f'<text x="884" y="{py+53}" class="tiny" fill="{C["muted"]}">Tiny Tapeout 8×4 top spine</text>')

    p.append(f'<text x="980" y="566" text-anchor="middle" class="tiny" fill="{C["muted"]}">V0–V7 = P24–P31 (on-chip)</text>')
    p.append(f'<text x="980" y="581" text-anchor="middle" class="tiny" fill="{C["muted"]}">clk (50/48 MHz) · Async rst_n</text>')

    p.append(f'<text x="24" y="614" class="tiny" fill="{C["muted"]}">Target: Tiny Tapeout ttihp27a · IHP SG13CMOS5L 130 nm · 1724.16 × 710.64 µm (1.225 mm²) · 43,427 stdcells + 3 SRAMs · 0 DRC / 0 LVS</text>')

    return svg_wrap(w, h, "Wirelingo 8x4 Three-Core Microarchitecture", "\n".join(p))


# ==============================================================================
# 2. ISA v0.3 BITFIELD ENCODING MATRIX (docs/figures/isa-bitfields.svg)
# ==============================================================================
def gen_isa_bitfields() -> str:
    assert (isa.OP_JMP, isa.OP_WAIT, isa.OP_IN, isa.OP_OUT, isa.OP_PUSH, isa.OP_PULL,
            isa.OP_MOV, isa.OP_SET, isa.OP_LDI, isa.OP_ALU, isa.OP_PIN, isa.OP_FLAG,
            isa.OP_HALT, isa.OP_CALL) == tuple(range(14))

    rows = [
        ("JMP",       "00000 (0)",  False, [(18,15,"cond","c0"), (14,10,"sel (!t=1)","c2"), (9,0,"addr [9:0]","sr")]),
        ("CALL",      "01101 (13)", False, [(18,15,"cond","c0"), (14,10,"sel (!t=1)","c2"), (9,0,"addr [9:0]","sr")]),
        ("WAIT",      "00001 (1)",  False, [(18,16,"kind 0–6","c0"), (15,11,"idx","c1"), (10,10,"to","c2"), (9,8,"tr","c2"), (7,7,"cl","sl"), (6,6,"qe","hp"), (5,5,"qp","hp"), (4,0,"qpin","hp")]),
        ("WAIT diff", "00001 (1)",  False, [(18,16,"kind = 7","c0"), (15,14,"rref","c1"), (13,11,"0","sl"), (10,10,"to","c2"), (9,8,"tr","c2"), (7,0,"mask [7:0]","hp")]),
        ("IN",        "00010 (2)",  False, [(18,15,"src [3:0]","c1"), (14,5,"0 (reserved)","sl"), (4,0,"count (0=32)","sr")]),
        ("OUT",       "00011 (3)",  False, [(18,15,"dst [3:0]","c1"), (14,5,"0 (reserved)","sl"), (4,0,"count (0=32)","sr")]),
        ("PUSH",      "00100 (4)",  False, [(18,18,"if","c0"), (17,17,"bk","c2"), (16,0,"0 (reserved)","sl")]),
        ("PULL",      "00101 (5)",  False, [(18,18,"ie","c0"), (17,17,"bk","c2"), (16,0,"0 (reserved)","sl")]),
        ("MOV",       "00110 (6)",  False, [(18,15,"dst [3:0]","c1"), (14,13,"op 3=tbl","c2"), (12,9,"src [3:0]","c0"), (8,0,"0 (reserved)","sl")]),
        ("SET",       "00111 (7)",  False, [(18,18,"pd","c0"), (17,5,"0 (reserved)","sl"), (4,0,"value [4:0]","sr")]),
        ("LDI",       "01000 (8)",  False, [(18,18,"0","sl"), (17,16,"rd","c1"), (15,0,"imm16 [15:0]","sr")]),
        ("CMPW",      "01000 (8)",  True,  [(18,18,"1","c2"), (17,16,"hi","c2"), (15,14,"rd","c1"), (13,0,"imm16 [13:0]","sr")]),
        ("ALU",       "01001 (9)",  False, [(18,16,"aop [2:0]","c0"), (15,14,"rd","c1"), (13,13,"im","c2"), (12,0,"imm13 / [1:0] rs","sr")]),
        ("PIN",       "01010 (10)", False, [(18,17,"act","c0"), (16,5,"0 (reserved)","sl"), (4,0,"pin [4:0]","hp")]),
        ("FLAG",      "01011 (11)", True,  [(18,18,"cl","c0"), (17,17,"tg","c2"), (16,3,"0 (reserved)","sl"), (2,0,"idx","hp")]),
        ("HALT",      "01100 (12)", False, [(18,0,"0 (reserved) — stops core until host restart","sl")]),
    ]

    w = 1120
    row_h = 32
    top_y = 124
    h = top_y + len(rows) * row_h + 108

    x_mn = 24
    x_grid = 152
    bit_w = 29.4

    p: list[str] = []
    p.append(header_bar(
        w,
        "ISA v0.3 MACHINE ENCODING MATRIX  (VERIFIED AGAINST tools/pe/isa.py)",
        "Fixed-Width 32-Bit Instruction Word Format — All 14 Opcodes",
        "Uniform [31:27] opcode and [26:19] side-set/delay across every instruction; v0.3 extensions occupy previously reserved bits",
        "32-BIT FIXED · 14 OPCODES",
    ))

    p.append(f'<text x="{x_mn}" y="110" class="kicker" fill="{C["sub"]}">MNEMONIC</text>')
    for b in range(31, -1, -1):
        bx = x_grid + (31 - b) * bit_w
        p.append(f'<text x="{bx + bit_w/2:.1f}" y="106" text-anchor="middle" class="tiny" font-weight="600" fill="{C["muted"]}">{b}</text>')
        p.append(f'<line x1="{bx:.1f}" y1="112" x2="{bx:.1f}" y2="{top_y + len(rows)*row_h}" stroke="{C["grid"]}" stroke-width="0.7"/>')
    for (bhi, blo, lbl, col) in [(31, 27, "OPCODE [31:27]", C["ink"]), (26, 19, "SIDE-SET / DELAY [26:19]", C["hp_text"]), (18, 0, "OPERAND PAYLOAD [18:0]", C["c0_text"])]:
        x0 = x_grid + (31 - bhi) * bit_w + 1
        x1 = x_grid + (32 - blo) * bit_w - 1
        p.append(f'<line x1="{x0:.1f}" y1="92" x2="{x1:.1f}" y2="92" stroke="{col}" stroke-width="1.4"/>')
        p.append(f'<text x="{(x0+x1)/2:.1f}" y="89" text-anchor="middle" class="tiny" font-weight="700" fill="{col}">{lbl}</text>')

    def col_pair(ck: str) -> tuple[str, str, str]:
        return C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]

    for i, (mn, op_s, is_v03, fields) in enumerate(rows):
        ry = top_y + i * row_h
        p.append(f'<text x="{x_mn}" y="{ry + 19}" class="mono" font-size="12.2" font-weight="700" fill="{C["ink"]}">{escape(mn)}</text>')
        if is_v03:
            p.append(badge_pill(x_mn + 78, ry + 6, "v0.3", C["c2_fill"], C["c2_stroke"], C["c2_text"], 38, 16))

        ox = x_grid
        ow = 5 * bit_w
        p.append(box(ox + 0.5, ry + 2, ow - 1, row_h - 5, C["sl_fill"], C["darkrule"], 3, 1.0))
        p.append(f'<text x="{ox + ow/2:.1f}" y="{ry + 19}" text-anchor="middle" class="mono" font-size="10.8" font-weight="600" fill="{C["ink"]}">{escape(op_s)}</text>')

        sx = x_grid + 5 * bit_w
        sw = 8 * bit_w
        p.append(box(sx + 0.5, ry + 2, sw - 1, row_h - 5, C["hp_fill"], C["hp_stroke"], 3, 0.9))
        p.append(f'<text x="{sx + sw/2:.1f}" y="{ry + 19}" text-anchor="middle" class="mono" font-size="10.4" fill="{C["hp_text"]}">side [26:27-k] / delay</text>')

        for (hi, lo, flbl, ck) in fields:
            fx = x_grid + (31 - hi) * bit_w
            fw = (hi - lo + 1) * bit_w
            ff, fs, ft = col_pair(ck)
            p.append(box(fx + 0.5, ry + 2, fw - 1, row_h - 5, ff, fs, 3, 0.95))
            if len(flbl) > 6 and fw < 65:
                fsize = 9.0
            elif fw >= 58:
                fsize = 10.4
            elif fw >= 30:
                fsize = 9.4
            else:
                fsize = 8.8
            p.append(f'<text x="{fx + fw/2:.1f}" y="{ry + 19}" text-anchor="middle" class="mono" font-size="{fsize}" font-weight="600" fill="{ft}">{escape(flbl)}</text>')

    ly = top_y + len(rows) * row_h + 14
    p.append(box(24, ly, w - 48, 80, C["card"], C["rule"], 5, 1.0))
    p.append(f'<text x="36" y="{ly + 19}" class="kicker" fill="{C["sub"]}">SRC / DST OPERAND CODES (4-BIT)</text>')
    opcodes_str1 = "0:R0   1:R1   2:R2   3:R3   4:PINS   5:PINDIRS   6:ISR   7:OSR"
    opcodes_str2 = "8:NULL   9:STATUS   10:FLAGS   11:PC (bank-rel)   12:CRC   13:LINE (Core 0)   14:LR   15:TICKS (v0.3)"
    p.append(f'<text x="36" y="{ly + 38}" class="code" font-size="11.0" fill="{C["ink"]}">{escape(opcodes_str1)}</text>')
    p.append(f'<text x="36" y="{ly + 55}" class="code" font-size="11.0" fill="{C["ink"]}">{escape(opcodes_str2)}</text>')
    p.append(f'<text x="36" y="{ly + 72}" class="tiny" fill="{C["muted"]}">v0.3 additions (backward-compatible with v0.2): CMPW (op 8 [18]=1), JMP/CALL !t (cond=0, sel=1), MOV [tbl] (op=3), FLAG tog ([17]=1), TICKS (src=15)</text>')

    return svg_wrap(w, h, "Wirelingo ISA v0.3 32-bit Instruction Encoding Matrix", "\n".join(p))


# ==============================================================================
# 3. TINY TAPEOUT 8x4 PINOUT & PAD MULTIPLEXING (docs/figures/pinout-ttihp27a.svg)
# ==============================================================================
def gen_pinout() -> str:
    w, h = 1140, 594
    p: list[str] = []
    p.append(header_bar(
        w,
        "PACKAGE PINOUT & PAD MULTIPLEXING",
        "Tiny Tapeout 8×4 Signal Map — 24 Digital I/O Pads + Dual-Mode Host QSPI",
        "Mapping between Tiny Tapeout tile pins (ui/uo/uio), 32-pin internal space (P0–P31), QSPI host port, SYNC_BYPASS, and LATE_CLOCK",
        "24 DIGITAL PADS · 8 VIRTUAL",
    ))

    cx, cy, cw, ch = 385, 110, 370, 358
    p.append(box(cx, cy, cw, ch, C["ink"], C["darkrule"], 10, 2.0))
    p.append(box(cx + 12, cy + 12, cw - 24, ch - 24, "#1E293B", "#475569", 6, 1.0))
    p.append(f'<circle cx="{cx + 34}" cy="{cy + 34}" r="7" fill="none" stroke="#94A3B8" stroke-width="1.5"/>')
    p.append(f'<text x="{cx + cw/2}" y="{cy + 58}" text-anchor="middle" class="kicker" fill="#93C5FD">TINY TAPEOUT TTIHP27A · 8×4 TILES</text>')
    p.append(f'<text x="{cx + cw/2}" y="{cy + 88}" text-anchor="middle" class="title" font-size="25" fill="#FFFFFF">WIRELINGO</text>')
    p.append(f'<text x="{cx + cw/2}" y="{cy + 109}" text-anchor="middle" class="mono" font-size="11.5" fill="#E2E8F0">tt_um_josusanmartin_protoemu</text>')
    p.append(f'<text x="{cx + cw/2}" y="{cy + 128}" text-anchor="middle" class="mono" font-size="10.8" fill="#7DD3FC">ID = 0x50453303  (3 Banks · 3 Cores · v0.3)</text>')

    for bx, lbl, col in [(cx+26, "Core 0 + Line", "#60A5FA"), (cx+138, "Core 1", "#2DD4BF"), (cx+250, "Core 2", "#FB923C")]:
        p.append(f'<rect x="{bx}" y="{cy+148}" width="94" height="58" rx="4" fill="#0F172A" stroke="{col}" stroke-width="1.3"/>')
        p.append(f'<text x="{bx+47}" y="{cy+173}" text-anchor="middle" class="mono" font-size="10.2" font-weight="700" fill="{col}">{lbl}</text>')
        p.append(f'<text x="{bx+47}" y="{cy+193}" text-anchor="middle" class="tiny" fill="#CBD5E1">256×32 SRAM</text>')

    p.append(f'<rect x="{cx+26}" y="{cy+222}" width="318" height="46" rx="4" fill="#0F172A" stroke="#C4B5FD" stroke-width="1.2"/>')
    p.append(f'<text x="{cx+cw/2}" y="{cy+241}" text-anchor="middle" class="mono" font-size="11.0" font-weight="700" fill="#DDD6FE">Source-Sync SPI / QSPI Host Port</text>')
    p.append(f'<text x="{cx+cw/2}" y="{cy+258}" text-anchor="middle" class="tiny" fill="#CBD5E1">193 Mbit/s quad RTL @ 50 MHz · clk/2 board reads</text>')

    p.append(f'<rect x="{cx+26}" y="{cy+280}" width="152" height="46" rx="4" fill="#0F172A" stroke="#5EEAD4" stroke-width="1.1"/>')
    p.append(f'<text x="{cx+102}" y="{cy+299}" text-anchor="middle" class="mono" font-size="10.6" font-weight="700" fill="#5EEAD4">SYNC_BYPASS</text>')
    p.append(f'<text x="{cx+102}" y="{cy+316}" text-anchor="middle" class="tiny" fill="#CBD5E1">1-flop vs 2-flop age</text>')

    p.append(f'<rect x="{cx+192}" y="{cy+280}" width="152" height="46" rx="4" fill="#0F172A" stroke="#FDBA74" stroke-width="1.1"/>')
    p.append(f'<text x="{cx+268}" y="{cy+299}" text-anchor="middle" class="mono" font-size="10.6" font-weight="700" fill="#FDBA74">LATE_CLOCK</text>')
    p.append(f'<text x="{cx+268}" y="{cy+316}" text-anchor="middle" class="tiny" fill="#CBD5E1">64 pin_out/oe flops</text>')

    left_pins = [
        ("ui[7]", "CS_n",       "Host SPI chip select (active low)", "hp"),
        ("ui[6]", "SCK",        "Host SPI clk (Mode 0, src-sync)",   "hp"),
        ("ui[5]", "MOSI/IO3",   "Host 1b MOSI or Quad IO3 in",       "hp"),
        ("ui[4]", "P20 / IO2",  "Protocol in (or Quad IO2 in)",      "c2"),
        ("ui[3]", "P19 / IO1",  "Protocol in (or Quad IO1 in)",      "c2"),
        ("ui[2]", "P18 / IO0",  "Protocol in (or Quad IO0 in)",      "c2"),
        ("ui[1]", "P17",        "Protocol in (SYNC_BYP capable)",    "c0"),
        ("ui[0]", "P16",        "Protocol in (SYNC_BYP capable)",    "c0"),
    ]
    right_pins = [
        ("uo[7]", "MISO/IO3",   "Host 1b MISO or Quad IO3 out",      "hp"),
        ("uo[6]", "P14 / IO2",  "Protocol out (Quad IO2 on reads)",  "c2"),
        ("uo[5]", "P13 / IO1",  "Protocol out (Quad IO1 on reads)",  "c2"),
        ("uo[4]", "P12 / IO0",  "Protocol out (Quad IO0 on reads)",  "c2"),
        ("uo[3]", "P11",        "Dedicated protocol output",         "c0"),
        ("uo[2]", "P10",        "Dedicated protocol output",         "c0"),
        ("uo[1]", "P9",         "Dedicated protocol output",         "c0"),
        ("uo[0]", "P8",         "Dedicated protocol output",         "c0"),
    ]

    for idx, (pad, fn, desc, ck) in enumerate(left_pins):
        py = cy + 24 + idx * 38
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<line x1="354" y1="{py+13}" x2="{cx}" y2="{py+13}" stroke="{fs}" stroke-width="1.6" marker-end="url(#arr)"/>')
        p.append(box(24, py, 328, 27, C["card"], C["rule"], 4, 0.9))
        p.append(box(286, py, 66, 27, ff, fs, 4, 1.1))
        p.append(f'<text x="319" y="{py+18}" text-anchor="middle" class="mono" font-size="11.2" font-weight="700" fill="{ft}">{escape(pad)}</text>')
        p.append(f'<text x="32" y="{py+18}" class="mono" font-size="10.5" font-weight="700" fill="{ft}">{escape(fn)}</text>')
        p.append(f'<text x="104" y="{py+18}" class="sm" font-size="10.2" fill="{C["sub"]}">{escape(desc)}</text>')

    for idx, (pad, fn, desc, ck) in enumerate(right_pins):
        py = cy + 24 + idx * 38
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<line x1="{cx + cw}" y1="{py+13}" x2="786" y2="{py+13}" stroke="{fs}" stroke-width="1.6" marker-end="url(#arr)"/>')
        p.append(box(788, py, 328, 27, C["card"], C["rule"], 4, 0.9))
        p.append(box(788, py, 66, 27, ff, fs, 4, 1.1))
        p.append(f'<text x="821" y="{py+18}" text-anchor="middle" class="mono" font-size="11.2" font-weight="700" fill="{ft}">{escape(pad)}</text>')
        p.append(f'<text x="860" y="{py+18}" class="mono" font-size="10.5" font-weight="700" fill="{ft}">{escape(fn)}</text>')
        p.append(f'<text x="932" y="{py+18}" class="sm" font-size="10.2" fill="{C["sub"]}">{escape(desc)}</text>')

    p.append(box(24, 441, 328, 27, C["sl_fill"], C["sl_stroke"], 4, 1.0))
    p.append(f'<text x="36" y="458.5" class="mono" font-size="10.6" font-weight="600" fill="{C["ink"]}">clk (50/48 MHz)  ·  rst_n (async)  ·  ena</text>')
    p.append(box(788, 441, 328, 27, C["sl_fill"], C["sl_stroke"], 4, 1.0))
    p.append(f'<text x="800" y="458.5" class="mono" font-size="10.6" font-weight="600" fill="{C["ink"]}">P24–P31 = Virtual Pins V0–V7 (on-chip)</text>')

    p.append(f'<text x="24" y="490" class="kicker" fill="{C["c1_text"]}">BIDIRECTIONAL PROTOCOL PADS  (OPEN-DRAIN OD_MASK[7:0] + SYNC_BYPASS[7:0])</text>')
    bus_y = 502
    by = 514
    p.append(f'<line x1="{cx+cw/2}" y1="{cy+ch}" x2="{cx+cw/2}" y2="{bus_y}" stroke="{C["c1_stroke"]}" stroke-width="1.8"/>')
    pw = 130
    gap = 8
    first_cx = 24 + pw / 2
    last_cx = 24 + 7 * (pw + gap) + pw / 2
    p.append(f'<line x1="{first_cx:.1f}" y1="{bus_y}" x2="{last_cx:.1f}" y2="{bus_y}" stroke="{C["c1_stroke"]}" stroke-width="1.3"/>')
    for i in range(8):
        px = 24 + i * (pw + gap)
        pcx = px + pw / 2
        p.append(f'<line x1="{pcx:.1f}" y1="{bus_y}" x2="{pcx:.1f}" y2="{by}" stroke="{C["c1_stroke"]}" stroke-width="1.2"/>')
        p.append(box(px, by, pw, 50, C["c1_fill"], C["c1_stroke"], 5, 1.15))
        p.append(f'<text x="{pcx:.1f}" y="{by+19}" text-anchor="middle" class="mono" font-size="11.5" font-weight="700" fill="{C["c1_text"]}">uio[{i}] ↔ P{i}</text>')
        role = ["SDA / D+ / RX0", "SCL / D- / RX1", "MOSI / RX0*", "MISO / RX1*", "CRS_DV / IO", "General IO", "General IO", "General IO"][i]
        p.append(f'<text x="{pcx:.1f}" y="{by+34}" text-anchor="middle" class="sm" font-size="10.0" fill="{C["sub"]}">{escape(role)}</text>')
        p.append(f'<text x="{pcx:.1f}" y="{by+46}" text-anchor="middle" class="tiny" fill="{C["muted"]}">OD · SYNC_BYP</text>')

    p.append(f'<text x="24" y="582" class="tiny" fill="{C["muted"]}">* Example board roles only — every P0–P20 pad is software-assignable. When HOSTCFG.QUAD_EN=0, ui[4:2] and uo[6:4] serve protocol cores full-time.</text>')

    return svg_wrap(w, h, "Wirelingo Tiny Tapeout 8x4 Pinout and Multiplexing", "\n".join(p))


# ==============================================================================
# 4. ANNOTATED SILICON DIE FLOORPLAN (docs/figures/die-floorplan-annotated.svg)
#    Reads exact DEF-extracted coordinates from manual/floorplan_data.json!
# ==============================================================================
def gen_die_floorplan() -> str:
    fp = json.loads(FLOORPLAN_JSON.read_text())
    die_w = fp["die_w_um"]
    die_h = fp["die_h_um"]
    def_sha12 = fp["source_def_sha256"][:12]

    w, h = 1120, 626
    p: list[str] = []
    p.append(header_bar(
        w,
        f"PHYSICAL FLOORPLAN & POST-PNR SIGNOFF  (DEF {def_sha12}…)",
        f"Routed Geometry — {die_w:,.2f} × {die_h:.2f} µm (1.225 mm², 8×4 Tiles)",
        "Die, SRAM macro, FIFO-latch p10–p90 bounds, and 43 north-edge pins loaded from manual/floorplan_data.json (extracted from rel1 DEF)",
        "0 DRC · 0 LVS · 50 MHz SLOW",
    ))

    scale = 0.56
    dx, dy = 96.0, 128.0
    dw, dh = die_w * scale, die_h * scale

    def sx(um_x: float) -> float:
        return dx + um_x * scale

    def sy(um_y: float) -> float:
        return dy + dh - um_y * scale

    p.append(f'<rect x="{dx:.1f}" y="{dy:.1f}" width="{dw:.1f}" height="{dh:.1f}" fill="#F8FAFC" stroke="{C["ink"]}" stroke-width="2"/>')
    for gx in (200, 400, 600, 800, 1000, 1200, 1400):
        x = sx(gx)
        p.append(f'<line x1="{x:.1f}" y1="{dy:.1f}" x2="{x:.1f}" y2="{dy+dh:.1f}" stroke="{C["grid"]}" stroke-width="0.8" stroke-dasharray="3,3"/>')
        p.append(f'<text x="{x:.1f}" y="{dy+dh+16:.1f}" text-anchor="middle" class="tiny" fill="{C["muted"]}">{gx} µm</text>')
    p.append(f'<text x="{dx:.1f}" y="{dy+dh+16:.1f}" text-anchor="middle" class="tiny" fill="{C["muted"]}">0</text>')
    p.append(f'<text x="{dx+dw:.1f}" y="{dy+dh+16:.1f}" text-anchor="end" class="tiny" font-weight="700" fill="{C["ink"]}">{die_w:.2f} µm</text>')

    for gy in (0, 175, 350, 525):
        y = sy(gy)
        p.append(f'<line x1="{dx:.1f}" y1="{y:.1f}" x2="{dx+dw:.1f}" y2="{y:.1f}" stroke="{C["grid"]}" stroke-width="0.8" stroke-dasharray="3,3"/>')
        p.append(f'<text x="{dx-8:.1f}" y="{y+4:.1f}" text-anchor="end" class="tiny" fill="{C["muted"]}">{gy} µm</text>')
    p.append(f'<text x="{dx-8:.1f}" y="{dy+4:.1f}" text-anchor="end" class="tiny" font-weight="700" fill="{C["ink"]}">{die_h:.1f} µm</text>')

    p.append(
        f'<rect x="{sx(2.88):.1f}" y="{sy(706.86):.1f}" width="{(1721.28-2.88)*scale:.1f}" '
        f'height="{(706.86-3.78)*scale:.1f}" fill="#EEF2F6" fill-opacity="0.55" stroke="#94A3B8" stroke-width="0.8" stroke-dasharray="4,2"/>'
    )

    # Real FIFO clusters from floorplan_data.json
    c_style = {
        0: (C["c0_fill"], C["c0_stroke"], C["c0_text"], "Core 0 FIFO Latches", "above Bank 0", 174.0),
        1: (C["c1_fill"], C["c1_stroke"], C["c1_text"], "Core 1 FIFOs", "", 564.0),
        2: (C["c2_fill"], C["c2_stroke"], C["c2_text"], "Core 2 FIFO Latches", "above Bank 1", 198.0),
    }
    for cl in fp["fifo_clusters"]:
        cid = cl["core"]
        ff, fs, ft, lbl, note, ly_um = c_style[cid]
        rx, ry = sx(cl["x_p10_um"]), sy(cl["y_p90_um"])
        rw = (cl["x_p90_um"] - cl["x_p10_um"]) * scale
        rh = (cl["y_p90_um"] - cl["y_p10_um"]) * scale
        ly_px = sy(ly_um)
        sub_txt = f'{cl["cells"]} cells · {note}' if note else f'{cl["cells"]} cells'
        p.append(f'<rect x="{rx:.1f}" y="{ry:.1f}" width="{rw:.1f}" height="{rh:.1f}" rx="5" fill="{ff}" fill-opacity="0.88" stroke="{fs}" stroke-width="1.3" stroke-dasharray="4,2"/>')
        p.append(f'<text x="{rx+rw/2:.1f}" y="{ly_px:.1f}" text-anchor="middle" class="lbl" font-size="11.2" fill="{ft}">{escape(lbl)}</text>')
        p.append(f'<text x="{rx+rw/2:.1f}" y="{ly_px+14:.1f}" text-anchor="middle" class="tiny" fill="{ft}">{escape(sub_txt)}</text>')

    p.append(f'<rect x="{sx(240):.1f}" y="{sy(635):.1f}" width="{(1420-240)*scale:.1f}" height="{(635-285)*scale:.1f}" rx="8" fill="#FFFFFF" fill-opacity="0.84" stroke="{C["darkrule"]}" stroke-width="1.1"/>')
    p.append(f'<text x="{sx(830):.1f}" y="{sy(540):.1f}" text-anchor="middle" class="title" font-size="15.0" fill="{C["ink"]}">Shared Sea-of-Gates Execution &amp; Control Fabric</text>')
    p.append(f'<text x="{sx(830):.1f}" y="{sy(504):.1f}" text-anchor="middle" class="sub" font-size="12.2" fill="{C["sub"]}">Cores 0–2 ALUs/Shifters/WAITs · Core 0 Line Unit · Source-Sync QSPI Host Port · Pin Mux · CTS Clock Tree</text>')
    p.append(f'<text x="{sx(830):.1f}" y="{sy(466):.1f}" text-anchor="middle" class="code" font-size="11.2" fill="{C["ink"]}">43,427 stdcells  ·  3,882 sequential  ·  25,678 comb  ·  79 ICGs  ·  587 antenna diodes</text>')
    p.append(f'<text x="{sx(830):.1f}" y="{sy(432):.1f}" text-anchor="middle" class="code" font-size="11.2" fill="{C["ink"]}">Metal2 61.4%  ·  Metal3 67.2%  ·  Metal4 11.7%  ·  2.669 m wirelength  ·  344,621 vias</text>')
    p.append(f'<text x="{sx(830):.1f}" y="{sy(398):.1f}" text-anchor="middle" class="code" font-size="11.2" fill="{C["c2_text"]}">LATE_CLOCK: 64 output/OE registers delayed across 21 branches  ·  Worst IR drop: 0.42 mV</text>')

    # Real SRAM macro placements from floorplan_data.json (cleanly styled without internal line collision!)
    for mc in fp["macros"]:
        mx, my, mw, mh = mc["x_um"], mc["y_um"], mc["w_um"], mc["h_um"]
        bank = mc["bank"]
        rx, ry = sx(mx), sy(my + mh)
        rw, rh = mw * scale, mh * scale
        p.append(f'<rect x="{rx:.1f}" y="{ry:.1f}" width="{rw:.1f}" height="{rh:.1f}" rx="3" fill="{C["sr_fill"]}" stroke="{C["sr_stroke"]}" stroke-width="1.8"/>')
        p.append(f'<text x="{rx+rw/2:.1f}" y="{ry+23:.1f}" text-anchor="middle" class="lbl" font-size="12.0" fill="{C["sr_text"]}">IMEM BANK {bank} (Core {bank})</text>')
        p.append(f'<text x="{rx+rw/2:.1f}" y="{ry+40:.1f}" text-anchor="middle" class="mono" font-size="10.0" fill="{C["sr_text"]}">RM_IHPSG13_1P_256x32 ({mw:.1f}×{mh:.1f} µm)</text>')
        p.append(f'<text x="{rx+rw/2:.1f}" y="{ry+55:.1f}" text-anchor="middle" class="tiny" fill="{C["sr_text"]}">x = {mx:.2f} µm, y = {my:.2f} µm ({mc["orient"]})</text>')
        # Thin amber pin-access bar cleanly above macro
        p.append(f'<rect x="{rx:.1f}" y="{ry-7:.1f}" width="{rw:.1f}" height="4.5" fill="{C["am_fill"]}" stroke="{C["am_stroke"]}" stroke-width="0.6"/>')

    # Real 43 north-edge pin tick marks from floorplan_data.json
    npins = fp["north_pins"]
    px0, px1 = sx(npins[0]["x_um"]), sx(npins[-1]["x_um"])
    for pin in npins:
        px = sx(pin["x_um"])
        p.append(f'<line x1="{px:.1f}" y1="{dy-6:.1f}" x2="{px:.1f}" y2="{dy:.1f}" stroke="{C["hp_stroke"]}" stroke-width="1.1"/>')
    p.append(f'<rect x="{px0-1:.1f}" y="{dy-7:.1f}" width="{px1-px0+2:.1f}" height="4" rx="1.5" fill="{C["hp_stroke"]}"/>')
    p.append(f'<line x1="{(px0+px1)/2:.1f}" y1="{dy-8:.1f}" x2="{(px0+px1)/2:.1f}" y2="{dy-20:.1f}" stroke="{C["hp_stroke"]}" stroke-width="1.3"/>')
    p.append(f'<text x="{px0:.1f}" y="{dy-24:.1f}" class="mono" font-size="10.8" font-weight="700" fill="{C["hp_text"]}">{fp["north_pin_count"]} TT Spine Pins (x = {npins[0]["x_um"]:.1f}–{npins[-1]["x_um"]:.1f} µm, top edge): uio, uo, ui, clk, rst_n, ena</text>')

    sy_bar = 554
    cards = [
        ("50.0 MHz SLOW CLOSURE", "+0.0687 ns non-latch", "48 MHz: +0.9007 ns (2.1× old)", "c0"),
        ("HOLD (0.25 ns UNC.)", "+0.0757 ns fast", "0.10 ns unc: +0.226 ns fast", "c1"),
        ("PHYSICAL SIGNOFF", "0 DRC · 0 LVS · 0 Ant", "0 slew/cap/fanout · 55.2% util", "sr"),
        ("POWER & IR DROP", "15.7 mW · 34 µW leak", "Worst IR: 0.42 mV (avg 0.04)", "hp"),
    ]
    cw = 258
    for i, (k, v, s, ck) in enumerate(cards):
        cx = 24 + i * (cw + 13)
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(cx, sy_bar, cw, 58, ff, fs, 5, 1.1))
        p.append(f'<text x="{cx+10}" y="{sy_bar+17}" class="kicker" fill="{ft}">{escape(k)}</text>')
        p.append(f'<text x="{cx+10}" y="{sy_bar+36}" class="mono" font-size="12.0" font-weight="700" fill="{C["ink"]}">{escape(v)}</text>')
        p.append(f'<text x="{cx+10}" y="{sy_bar+51}" class="tiny" fill="{ft}">{escape(s)}</text>')

    return svg_wrap(w, h, "Wirelingo ttihp27a Routed Die Floorplan and Signoff Summary", "\n".join(p))


# ==============================================================================
# 5. CYCLE-EXACT TIMING WAVEFORMS (docs/figures/wait-timing-waveforms.svg)
# ==============================================================================
def wave_path(x0: float, y_hi: float, y_lo: float, step: float, levels: list[int]) -> str:
    pts = []
    for i, lv in enumerate(levels):
        y = y_hi if lv else y_lo
        x = x0 + i * step
        if i == 0:
            pts.append(f"M {x:.1f} {y:.1f}")
        else:
            prev_y = y_hi if levels[i - 1] else y_lo
            if y != prev_y:
                pts.append(f"L {x:.1f} {y:.1f}")
        pts.append(f"L {x + step:.1f} {y:.1f}")
    return " ".join(pts)


def gen_wait_waveforms() -> str:
    w, h = 1120, 666
    p: list[str] = []
    p.append(header_bar(
        w,
        "HARDWARE TIMING PRIMITIVES  (CYCLE-EXACT DIGITAL WAVEFORMS)",
        "Qualified Edge WAITs, Non-Hanging Timeouts, and Zero-Loss QSPI Reservations",
        "Three primitives that let protocol handshakes run directly inside the cores without polling loops or silent FIFO drops",
        "SINGLE-CYCLE RESOLUTION",
    ))

    # --- Panel A: Qualified Edge WAIT ---
    p.append(box(24, 96, 528, 226, C["card"], C["c0_stroke"], 6, 1.2))
    p.append(f'<text x="38" y="114" class="kicker" fill="{C["c0_text"]}">A  ·  QUALIFIED EDGE WAIT  (I²C START IN ONE INSTR)</text>')
    p.append(f'<text x="38" y="132" class="mono" font-size="11.8" font-weight="600" fill="{C["ink"]}">wait fall SDA if pin SCL == 1</text>')

    wx, step, nclk = 114.0, 26.0, 16
    for i in range(nclk + 1):
        gx = wx + i * step
        p.append(f'<line x1="{gx:.1f}" y1="152" x2="{gx:.1f}" y2="288" stroke="{C["grid"]}" stroke-width="0.8"/>')
        if i < nclk and i % 2 == 0:
            p.append(f'<text x="{gx + step/2:.1f}" y="149" text-anchor="middle" class="tiny" fill="{C["muted"]}">t{i}</text>')

    p.append(f'<text x="38" y="168" class="mono" font-size="11.0" font-weight="600" fill="{C["ink"]}">clk</text>')
    clk_pts = []
    for i in range(nclk):
        x = wx + i * step
        clk_pts.append(f"{'M' if i==0 else 'L'} {x:.1f} 171 L {x:.1f} 157 L {x+step/2:.1f} 157 L {x+step/2:.1f} 171 L {x+step:.1f} 171")
    p.append(f'<path d="{" ".join(clk_pts)}" fill="none" stroke="{C["muted"]}" stroke-width="1.2"/>')

    scl = [0,0,0,0,0, 1,1,1,1,1,1,1, 0,0,0,0]
    p.append(f'<text x="38" y="201" class="mono" font-size="11.0" font-weight="600" fill="{C["c0_text"]}">SCL</text>')
    p.append(f'<path d="{wave_path(wx, 186, 204, step, scl)}" fill="none" stroke="{C["c0_stroke"]}" stroke-width="2.0"/>')

    sda = [1,1,1, 0,0,0, 1,1,1, 0,0,0,0,0,0,0]
    p.append(f'<text x="38" y="239" class="mono" font-size="11.0" font-weight="600" fill="{C["c1_text"]}">SDA</text>')
    p.append(f'<path d="{wave_path(wx, 224, 242, step, sda)}" fill="none" stroke="{C["c1_stroke"]}" stroke-width="2.0"/>')

    p.append(f'<text x="38" y="276" class="mono" font-size="11.0" font-weight="600" fill="{C["ink"]}">Core</text>')
    p.append(box(wx, 260, 9*step, 23, C["sl_fill"], C["sl_stroke"], 3, 1.0))
    p.append(f'<text x="{wx + 4.5*step:.1f}" y="275.5" text-anchor="middle" class="mono" font-size="10.0" fill="{C["ink"]}">WAIT (t3 ignored: SCL=0)</text>')
    p.append(box(wx + 9*step, 260, 7*step, 23, C["c0_fill"], C["c0_stroke"], 3, 1.2))
    p.append(f'<text x="{wx + 12.5*step:.1f}" y="275.5" text-anchor="middle" class="mono" font-size="10.2" font-weight="700" fill="{C["c0_text"]}">MATCH → next PC (t9)</text>')

    p.append(f'<circle cx="{wx + 3*step:.1f}" cy="233" r="4" fill="{C["er_fill"]}" stroke="{C["er_stroke"]}" stroke-width="1.4"/>')
    p.append(f'<text x="{wx + 3*step:.1f}" y="255" text-anchor="middle" class="tiny" fill="{C["er_text"]}">ignored</text>')
    p.append(f'<line x1="{wx + 9*step:.1f}" y1="178" x2="{wx + 9*step:.1f}" y2="260" stroke="{C["c2_stroke"]}" stroke-width="1.4" stroke-dasharray="3,2"/>')
    p.append(f'<circle cx="{wx + 9*step:.1f}" cy="233" r="4.5" fill="{C["c2_fill"]}" stroke="{C["c2_stroke"]}" stroke-width="1.6"/>')
    p.append(f'<text x="{wx + 9*step + 54:.1f}" y="220" text-anchor="middle" class="mono" font-size="10.2" font-weight="700" fill="{C["c2_text"]}">START detected</text>')
    p.append(f'<text x="38" y="309" class="sm" fill="{C["sub"]}">Edges are latched every system clock (even when CLKDIV &gt; 1), avoiding missed pulses.</text>')

    # --- Panel B: Non-Hanging Timeout WAIT ---
    p.append(box(568, 96, 528, 226, C["card"], C["c2_stroke"], 6, 1.2))
    p.append(f'<text x="582" y="114" class="kicker" fill="{C["c2_text"]}">B  ·  BOUNDED WAIT WITH TIMEOUT  (NEVER WEDGES)</text>')
    p.append(f'<text x="582" y="132" class="mono" font-size="11.6" font-weight="600" fill="{C["ink"]}">wait 0 pin RX timeout r0   ;   jmp t, fault_recover</text>')

    wx2 = 658.0
    for i in range(nclk + 1):
        gx = wx2 + i * step
        p.append(f'<line x1="{gx:.1f}" y1="152" x2="{gx:.1f}" y2="288" stroke="{C["grid"]}" stroke-width="0.8"/>')
        if i < nclk and i % 2 == 0:
            p.append(f'<text x="{gx + step/2:.1f}" y="149" text-anchor="middle" class="tiny" fill="{C["muted"]}">t{i}</text>')

    rx = [1]*nclk
    p.append(f'<text x="582" y="173" class="mono" font-size="11.0" font-weight="600" fill="{C["er_text"]}">RX</text>')
    p.append(f'<path d="{wave_path(wx2, 159, 177, step, rx)}" fill="none" stroke="{C["er_stroke"]}" stroke-width="2.0"/>')
    p.append(f'<text x="{wx2 + 8*step:.1f}" y="173" text-anchor="middle" class="tiny" fill="{C["er_text"]}">peer silent / bus stuck HIGH</text>')

    p.append(f'<text x="582" y="206" class="mono" font-size="11.0" font-weight="600" fill="{C["ink"]}">r0 cnt</text>')
    vals = ["8","7","6","5","4","3","2","1","0"]
    for i in range(9):
        bx = wx2 + i * step
        fill = C["am_fill"] if i == 8 else C["sl_fill"]
        strk = C["am_stroke"] if i == 8 else C["rule"]
        p.append(box(bx+1, 190, step-2, 22, fill, strk, 2, 0.9))
        p.append(f'<text x="{bx+step/2:.1f}" y="205" text-anchor="middle" class="mono" font-size="10.4" font-weight="600" fill="{C["ink"]}">{vals[i]}</text>')
    p.append(box(wx2 + 9*step + 1, 190, 7*step - 2, 22, C["c2_fill"], C["c2_stroke"], 2, 1.0))
    p.append(f'<text x="{wx2 + 12.5*step:.1f}" y="205" text-anchor="middle" class="mono" font-size="10.2" fill="{C["c2_text"]}">recovery handler</text>')

    tflag = [0]*9 + [1]*7
    p.append(f'<text x="582" y="241" class="mono" font-size="11.0" font-weight="600" fill="{C["c2_text"]}">Flag T</text>')
    p.append(f'<path d="{wave_path(wx2, 226, 244, step, tflag)}" fill="none" stroke="{C["c2_stroke"]}" stroke-width="2.0"/>')

    p.append(f'<text x="582" y="276" class="mono" font-size="11.0" font-weight="600" fill="{C["ink"]}">Exec</text>')
    p.append(box(wx2, 260, 9*step, 23, C["sl_fill"], C["sl_stroke"], 3, 1.0))
    p.append(f'<text x="{wx2 + 4.5*step:.1f}" y="275.5" text-anchor="middle" class="mono" font-size="10.2" fill="{C["ink"]}">waiting (r0 counts down)</text>')
    p.append(box(wx2 + 9*step, 260, 3*step, 23, C["c2_fill"], C["c2_stroke"], 3, 1.2))
    p.append(f'<text x="{wx2 + 10.5*step:.1f}" y="275.5" text-anchor="middle" class="mono" font-size="10.0" font-weight="700" fill="{C["c2_text"]}">jmp t</text>')
    p.append(box(wx2 + 12*step, 260, 4*step, 23, C["c1_fill"], C["c1_stroke"], 3, 1.1))
    p.append(f'<text x="{wx2 + 14*step:.1f}" y="275.5" text-anchor="middle" class="mono" font-size="10.0" font-weight="700" fill="{C["c1_text"]}">idle/clean</text>')
    p.append(f'<text x="582" y="309" class="sm" fill="{C["sub"]}">Same-tick event + timeout==0 tie-break: event wins (verified in RTL lockstep + Lean 4).</text>')

    # --- Panel C: Quad-SPI Host Port Transaction ---
    p.append(box(24, 340, 1072, 298, C["card"], C["hp_stroke"], 6, 1.3))
    p.append(f'<text x="38" y="361" class="kicker" fill="{C["hp_text"]}">C  ·  SOURCE-SYNCHRONOUS QUAD-SPI HOST BURST  (ZERO-LOSS FIFO SNAPSHOT / COMMIT / CANCEL)</text>')
    p.append(f'<text x="38" y="380" class="mono" font-size="11.6" font-weight="600" fill="{C["ink"]}">cmd=0x4B (QUAD READ_FIXED) → addr=0x0410 (Core 0 RXF) → 8 dummy SCK → 32b words @ 4b/SCK</text>')

    qx = 136.0
    phases = [
        (0,   42,  "CS↓",          "1 clk",              "sl"),
        (42,  136, "CMD 0x4B",     "8 SCK (1b IO3)",     "hp"),
        (178, 114, "ADDR 0x0410",  "4 SCK (4b)",         "c0"),
        (292, 148, "8 DUMMY SCK",  "snap word 0",        "am"),
        (440, 190, "WORD 0 [31:0]","8 SCK · snap w1",    "c1"),
        (630, 190, "WORD 1 [31:0]","8 SCK · snap w2",    "c1"),
        (820, 70,  "ABORT",        "CS↑ early",          "er"),
        (890, 46,  "IDLE",         "≥4 clk",             "sl"),
    ]
    p.append(f'<text x="38" y="413" class="mono" font-size="11.2" font-weight="600" fill="{C["ink"]}">CS_n</text>')
    p.append(f'<path d="M {qx} 398 L {qx+22} 398 L {qx+22} 416 L {qx+878} 416 L {qx+878} 398 L {qx+936} 398" fill="none" stroke="{C["hp_stroke"]}" stroke-width="2.0"/>')

    p.append(f'<text x="38" y="456" class="mono" font-size="11.2" font-weight="600" fill="{C["ink"]}">IO[3:0]</text>')
    for (ox, ow, title_s, sub_s, ck) in phases:
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(qx + ox + 1, 431, ow - 2, 43, ff, fs, 4, 1.15))
        p.append(f'<text x="{qx + ox + ow/2:.1f}" y="450" text-anchor="middle" class="mono" font-size="10.8" font-weight="700" fill="{ft}">{escape(title_s)}</text>')
        p.append(f'<text x="{qx + ox + ow/2:.1f}" y="465" text-anchor="middle" class="tiny" fill="{ft}">{escape(sub_s)}</text>')

    p.append(f'<text x="38" y="514" class="mono" font-size="10.8" font-weight="600" fill="{C["am_text"]}">prefetch</text>')
    p.append(f'<text x="38" y="556" class="mono" font-size="10.8" font-weight="600" fill="{C["c1_text"]}">commit/</text>')
    p.append(f'<text x="38" y="570" class="mono" font-size="10.8" font-weight="600" fill="{C["er_text"]}">cancel</text>')

    events = [
        (366, 492, 134, "snap(w0)",   "reserves RXF head",   "am"),
        (535, 492, 134, "snap(w1)",   "prefetch 1 ahead",    "am"),
        (725, 492, 134, "snap(w2)",   "prefetch 1 ahead",    "am"),
        (596, 538, 134, "commit(w0)", "pops w0 on bit 0",    "c1"),
        (744, 538, 134, "commit(w1)", "pops w1 on bit 0",    "c1"),
        (890, 538, 138, "cancel(w2)", "CS↑ keeps w2 safe",   "er"),
    ]
    for ex, ey, bw, elbl, esub, ck in events:
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        px = qx + ex
        bx = min(px - bw / 2, 1084 - bw)
        anchor_x = bx + bw / 2
        if elbl == "commit(w0)":
            anchor_x = qx + 630
        elif elbl == "commit(w1)":
            anchor_x = qx + 820
        elif elbl == "cancel(w2)":
            anchor_x = qx + 878
        p.append(f'<line x1="{anchor_x:.1f}" y1="474" x2="{anchor_x:.1f}" y2="{ey}" stroke="{fs}" stroke-width="1.2" stroke-dasharray="2,2"/>')
        p.append(box(bx, ey, bw, 36, ff, fs, 4, 1.1))
        p.append(f'<text x="{bx + bw/2:.1f}" y="{ey+15}" text-anchor="middle" class="mono" font-size="10.6" font-weight="700" fill="{ft}">{escape(elbl)}</text>')
        p.append(f'<text x="{bx + bw/2:.1f}" y="{ey+29}" text-anchor="middle" class="tiny" fill="{ft}">{escape(esub)}</text>')

    p.append(f'<text x="38" y="602" class="sm" fill="{C["sub"]}">Formally verified against a pin-level reference via k-induction (formal/hostport_ref.sby; 13/13 CDC &amp; protocol mutants killed):</text>')
    p.append(f'<text x="38" y="620" class="sm" fill="{C["sub"]}">aborting a quad read on any clock cancels prefetched reservations without dropping an unread word. 193 Mbit/s RTL @ 50 MHz; clk/2 board-safe reads.</text>')

    p.append(f'<text x="24" y="655" class="tiny" fill="{C["muted"]}">Each invariant corresponds directly to SymbiYosys formal proofs (18/18 PASS) and 3-core RTL lockstep tests.</text>')

    return svg_wrap(w, h, "Wirelingo Cycle-Exact Hardware Timing Primitives", "\n".join(p))


# ==============================================================================
# 6. PULSE-TEACH POST-FREEZE FLEXIBILITY STORY (docs/figures/pulse-teach-story.svg)
# ==============================================================================
def gen_pulse_teach_story() -> str:
    w, h = 1120, 480
    p: list[str] = []
    p.append(header_bar(
        w,
        "JUDGE-CONTROLLED POST-FREEZE FLEXIBILITY  (PULSE-TEACH)",
        "Teach the Frozen Chip an Unknown Pulse Sensor by Example — Then Test Near Misses",
        "Holdout seed 879826646236892377 (team-reported 26 Nov pick, replayed on rel1): 8/8 valid (280 ps max err slow SDF), 18/18 silent",
        "RTL + TTIHP27A SLOW SDF",
    ))

    stages = [
        (24,  340, "1 · OBSERVE UNKNOWN SENSOR", "Core 0 runs la_capture on pins",
         ["Pick any 64-bit seed (879826646236892377)", "Chip logs raw request/reply edge timestamps", "Zero prior sensor timing baked into silicon"], "c0"),
        (390, 340, "2 · LEARN & COMPILE FIRMWARE", "tools/pe/pulse_teach.py → SRAM",
         ["Infers request acceptance window [T_min, T_max]", "Compiles standalone Core 1 recognizer (45–47w)", "Loads SRAM over SPI; host SPI goes idle"], "hp"),
        (756, 340, "3 · CHALLENGE FROZEN NETLIST", "Autonomous run on ttihp27a SDF",
         ["8/8 valid requests elicit exact timed replies", "18/18 invalid inputs stay strictly LOW", "Max reply error: 0 ps RTL / 280 ps slow SDF"], "c1"),
    ]
    for sx, sw, stitle, ssub, bullets, ck in stages:
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(sx, 98, sw, 118, ff, fs, 6, 1.3))
        p.append(f'<text x="{sx+13}" y="119" class="kicker" fill="{ft}">{escape(stitle)}</text>')
        p.append(f'<text x="{sx+13}" y="138" class="lbl" fill="{C["ink"]}">{escape(ssub)}</text>')
        for bi, btxt in enumerate(bullets):
            p.append(f'<text x="{sx+13}" y="{159 + bi*18}" class="sm" fill="{C["sub"]}">• {escape(btxt)}</text>')

    p.append(f'<line x1="364" y1="157" x2="388" y2="157" stroke="{C["darkrule"]}" stroke-width="2" marker-end="url(#arr)"/>')
    p.append(f'<line x1="730" y1="157" x2="754" y2="157" stroke="{C["darkrule"]}" stroke-width="2" marker-end="url(#arr)"/>')

    # Left: Valid
    p.append(box(24, 236, 528, 214, C["card"], C["c1_stroke"], 6, 1.3))
    p.append(f'<text x="38" y="258" class="kicker" fill="{C["c1_text"]}">IN-TOLERANCE REQUEST → TIMED REPLY (8 / 8 PASS)</text>')
    p.append(f'<text x="38" y="298" class="mono" font-size="11.2" font-weight="700" fill="{C["ink"]}">REQ (in)</text>')
    p.append(f'<path d="M 118 308 L 146 308 L 146 278 L 288 278 L 288 308 L 532 308" fill="none" stroke="{C["c0_stroke"]}" stroke-width="2.2"/>')
    p.append(f'<rect x="268" y="272" width="40" height="40" fill="{C["c1_fill"]}" fill-opacity="0.65" stroke="{C["c1_stroke"]}" stroke-width="1" stroke-dasharray="3,2"/>')
    p.append(f'<text x="212" y="298" text-anchor="middle" class="mono" font-size="9.4" font-weight="600" fill="{C["c0_text"]}">T_req ∈ [T_min, T_max]</text>')
    p.append(f'<text x="288" y="267" text-anchor="middle" class="tiny" fill="{C["c1_text"]}">accept window</text>')

    p.append(f'<text x="38" y="370" class="mono" font-size="11.2" font-weight="700" fill="{C["c1_text"]}">REP (out)</text>')
    p.append(f'<path d="M 118 378 L 352 378 L 352 348 L 492 348 L 492 378 L 532 378" fill="none" stroke="{C["c1_stroke"]}" stroke-width="2.4"/>')
    p.append(f'<line x1="288" y1="326" x2="352" y2="326" stroke="{C["c2_stroke"]}" stroke-width="1.3" marker-start="url(#arr-c2)" marker-end="url(#arr-c2)"/>')
    p.append(f'<text x="320" y="340" text-anchor="middle" class="tiny" font-weight="700" fill="{C["c2_text"]}">T_gap</text>')
    p.append(f'<text x="422" y="368" text-anchor="middle" class="mono" font-size="10.2" font-weight="700" fill="{C["c1_text"]}">T_reply (±280 ps SDF)</text>')
    p.append(f'<text x="38" y="412" class="sm" fill="{C["sub"]}">Host SPI stays idle throughout request measurement and reply generation.</text>')
    p.append(f'<text x="38" y="432" class="code" font-size="10.4" fill="{C["c1_text"]}">Holdout receipt: 8/8 valid · 280 ps max width err (&lt;2.7% half-clk)</text>')

    # Right: Invalid / near-miss rejection
    p.append(box(568, 236, 528, 214, C["card"], C["er_stroke"], 6, 1.3))
    p.append(f'<text x="582" y="258" class="kicker" fill="{C["er_text"]}">OUT-OF-WINDOW / INVALID → STRICT SILENCE (18 / 18)</text>')
    p.append(f'<text x="582" y="298" class="mono" font-size="11.2" font-weight="700" fill="{C["ink"]}">REQ (in)</text>')
    p.append(f'<path d="M 662 308 L 690 308 L 690 278 L 866 278 L 866 308 L 1076 308" fill="none" stroke="{C["er_stroke"]}" stroke-width="2.2"/>')
    p.append(f'<rect x="806" y="272" width="40" height="40" fill="{C["c1_fill"]}" fill-opacity="0.65" stroke="{C["c1_stroke"]}" stroke-width="1" stroke-dasharray="3,2"/>')
    p.append(f'<text x="826" y="269" text-anchor="middle" class="tiny" fill="{C["c1_text"]}">accept window</text>')
    p.append(f'<circle cx="866" cy="293" r="4.5" fill="{C["er_fill"]}" stroke="{C["er_stroke"]}" stroke-width="1.6"/>')
    p.append(f'<text x="928" y="291" class="mono" font-size="10.2" font-weight="700" fill="{C["er_text"]}">too wide (+Δ)</text>')

    p.append(f'<text x="582" y="370" class="mono" font-size="11.2" font-weight="700" fill="{C["er_text"]}">REP (out)</text>')
    p.append(f'<line x1="662" y1="378" x2="1076" y2="378" stroke="{C["er_stroke"]}" stroke-width="2.4"/>')
    p.append(f'<text x="869" y="365" text-anchor="middle" class="mono" font-size="11.2" font-weight="700" fill="{C["er_text"]}">STRICTLY LOW (0) — NO FALSE REPLY</text>')
    p.append(f'<text x="582" y="412" class="sm" fill="{C["sub"]}">12 near-miss widths (±3 ticks) + other sensor, truncated, &amp; extra pulse.</text>')
    p.append(f'<text x="582" y="432" class="code" font-size="10.4" fill="{C["er_text"]}">18/18 silent; quiet gap 328–528 ticks separates consecutive requests</text>')

    p.append(f'<text x="24" y="468" class="tiny" fill="{C["muted"]}">Offline browser studio: web/pulse-teach/index.html · CLI replay (48 MHz): python3 docs/judge/replay.py --source . --demo pulse-teach --seed 879826646236892377</text>')

    return svg_wrap(w, h, "Wirelingo Pulse-Teach Post-Freeze Flexibility Proof", "\n".join(p))


# ==============================================================================
# 7. LIVE RELOAD WAVEFORM (docs/figures/live-reload.svg)
#    Unified Swiss style generated directly from docs/sent-fast/live-reload-slow.json!
# ==============================================================================
def gen_live_reload() -> str:
    data = json.loads(LIVE_RELOAD_JSON.read_text())
    uart_edges = data["uart"]
    scl_groups = data["scl"]
    loads = data["loads"]

    t0_ps = uart_edges[0][0]
    t1_ps = max(uart_edges[-1][0], scl_groups[-1][-1][0]) + 40_000_000
    span_ps = t1_ps - t0_ps

    w, h = 1120, 412
    p: list[str] = []
    p.append(header_bar(
        w,
        "PRIVATE-BANK LIVE HOT-SWAP  (RECORDED GATE-LEVEL TRACE)",
        "Core 2 Hot-Swap (UART → SENT → UART) While Core 0 & Core 1 Run Live",
        "Plotted from docs/sent-fast/live-reload-slow.json (48 MHz); ttihp27a-rel1 slow SDF: 280 ps UART / 0 ps SCL",
        "0 PS SCL · 280 PS UART (TTIHP27A)",
    ))

    wx0, wx1 = 186.0, 1086.0
    ww = wx1 - wx0

    def tx(t_ps: float) -> float:
        return wx0 + ((t_ps - t0_ps) / span_ps) * ww

    # Waveform plot frame
    p.append(box(24, 96, 1072, 184, C["card"], C["darkrule"], 6, 1.2))

    # Shaded Core 2 SPI reload windows
    load_styles = [
        (C["c2_fill"], C["c2_stroke"], C["c2_text"], "SPI Write 1: Load SENT (77w, 414.9 µs)"),
        (C["sr_fill"], C["sr_stroke"], C["sr_text"], "Write 2: UART (14w, 78.9 µs)"),
    ]
    for ld, (ff, fs, ft, lbl) in zip(loads, load_styles):
        lx0, lx1 = tx(ld["start_ps"]), tx(ld["end_ps"])
        p.append(f'<rect x="{lx0:.1f}" y="114" width="{lx1 - lx0:.1f}" height="140" rx="3" fill="{ff}" stroke="{fs}" stroke-width="1.0" stroke-dasharray="3,2"/>')
        p.append(f'<text x="{(lx0+lx1)/2:.1f}" y="109" text-anchor="middle" class="tiny" font-weight="700" fill="{ft}">{escape(lbl)}</text>')

    # Time axis grid (0.0 .. 2.0 ms)
    for ms_i in range(5):
        t_ps = t0_ps + ms_i * 500_000_000
        if t_ps <= t1_ps:
            gx = tx(t_ps)
            p.append(f'<line x1="{gx:.1f}" y1="114" x2="{gx:.1f}" y2="254" stroke="{C["grid"]}" stroke-width="0.9"/>')
            p.append(f'<text x="{gx:.1f}" y="271" text-anchor="middle" class="tiny" fill="{C["muted"]}">{ms_i * 0.5:.1f} ms</text>')

    # Row 1: Core 0 UART TX (uo[0])
    p.append(f'<text x="38" y="144" class="lbl" font-size="12.2" fill="{C["c0_text"]}">Core 0 · UART TX</text>')
    p.append(f'<text x="38" y="162" class="tiny" fill="{C["muted"]}">uo[0] · 8× 0x55</text>')
    y_hi, y_lo = 128.0, 166.0
    u_pts = [f"M {wx0:.1f} {y_hi:.1f}"]
    for t_ps, lv in uart_edges:
        x = tx(t_ps)
        y = y_hi if lv else y_lo
        u_pts.append(f"H {x:.2f} V {y:.1f}")
    u_pts.append(f"H {wx1:.1f}")
    p.append(f'<path d="{" ".join(u_pts)}" fill="none" stroke="{C["c0_stroke"]}" stroke-width="1.7"/>')

    # Row 2: Core 1 I2C SCL (uio[1])
    p.append(f'<text x="38" y="216" class="lbl" font-size="12.2" fill="{C["hp_text"]}">Core 1 · I²C SCL</text>')
    p.append(f'<text x="38" y="234" class="tiny" fill="{C["muted"]}">uio[1] · 2 EEPROM reads</text>')
    sy_hi, sy_lo = 200.0, 238.0
    s_pts = [f"M {wx0:.1f} {sy_hi:.1f}"]
    for grp in scl_groups:
        for t_ps, lv in grp:
            x = tx(t_ps)
            y = sy_hi if lv else sy_lo
            s_pts.append(f"H {x:.2f} V {y:.1f}")
    s_pts.append(f"H {wx1:.1f}")
    p.append(f'<path d="{" ".join(s_pts)}" fill="none" stroke="{C["hp_stroke"]}" stroke-width="1.6"/>')

    # Bottom 3 summary cards (clean Swiss metric strip)
    cards = [
        ("RELOAD 1 · CORE 2 → SENT", "77 words · 414.9 µs SPI write", "16 UART & 65 SCL edges during write · RX 0x0B183F92", "c2"),
        ("RELOAD 2 · CORE 2 → UART", "14 words · 78.9 µs SPI write", "3 UART & 12 SCL edges during write · RX 'U'→'R'", "sr"),
        ("SLOW-CORNER SDF CADENCE", "280 ps UART · 0 ps SCL (ttihp27a)", "<2.7% of 10,416 ps limit (archived Nov trace: 80 ps)", "c0"),
    ]
    cw = 348
    for i, (k, v, s, ck) in enumerate(cards):
        cx = 24 + i * (cw + 14)
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(cx, 294, cw, 82, ff, fs, 5, 1.2))
        p.append(f'<text x="{cx+12}" y="314" class="kicker" fill="{ft}">{escape(k)}</text>')
        p.append(f'<text x="{cx+12}" y="336" class="mono" font-size="12.0" font-weight="700" fill="{C["ink"]}">{escape(v)}</text>')
        p.append(f'<text x="{cx+12}" y="357" class="sm" font-size="11.0" fill="{ft}">{escape(s)}</text>')

    p.append(f'<text x="24" y="399" class="tiny" fill="{C["muted"]}">Both I²C exchanges (0xBEEF, 0x1234) matched control SCL cadence byte-for-byte. Replay: python3 docs/judge/replay.py --source . --demo live-reload</text>')

    return svg_wrap(w, h, "Wirelingo Live Core 2 Reload Pin Activity", "\n".join(p))


# ==============================================================================
# 8. VERIFICATION PYRAMID & EPISTEMIC LEDGER (docs/figures/verification-pyramid.svg)
# ==============================================================================
def gen_verification_pyramid() -> str:
    w, h = 1120, 578
    p: list[str] = []
    p.append(header_bar(
        w,
        "VERIFICATION STACK & EPISTEMIC LEDGER",
        "Seven Independent Evidence Layers — With an Explicit Unfabricated-Silicon Boundary",
        "Every claim names its exact layer, geometry, clock, and reproducible receipt; FPGA fabric is never blurred into silicon",
        "0 WAIVERS · HONEST BOUNDARY",
    ))

    p.append(box(24, 96, 1072, 48, C["er_fill"], C["er_stroke"], 6, 1.5, "6,4"))
    p.append(f'<text x="560" y="117" text-anchor="middle" class="mono" font-size="12.2" font-weight="700" fill="{C["er_text"]}">▲  PHYSICAL SILICON BOUNDARY — NOT YET FABRICATED (TARGET: TTIHP27A, MARCH 2027)  ▲</text>')
    p.append(f'<text x="560" y="135" text-anchor="middle" class="sm" fill="{C["er_text"]}">No pad capacitance, comparator, crystal, or real-silicon measurement exists yet. Everything below is digital proof, layout signoff, or FPGA fabric.</text>')

    layers = [
        ("L7", "FPGA Fabric Bench", "Kria KV260 Hardware", "2-core v0.2: Linux USB host (32/32, 66k reads) + internal fabric Linux Eth bridge (no cable/PHY) · 3-core v0.3: fabric smoke + 193.6M QSPI", "am"),
        ("L6", "Post-Layout Signoff & SDF GL", "ttihp27a Routed GDS", "50 MHz slow (+68.7 ps) & 48 MHz (+900.7 ps) · 0.25 ns hold (+75.7 ps) · 10/10 precheck · SDF GL (pulse-teach, live-reload, I²C, BMC-8, 14/14 speed)", "c0"),
        ("L5", "Gate-Level Netlist Equiv", "Yosys / ABC / Liberty", "Routed ttihp27a netlist vs RTL: 10,754/10,754 proven (0 unproven) · ABC equiv · 59 cell types (50 comb = Liberty) · 9/9 planted mutants caught", "c1"),
        ("L4", "Lean 4 Manual-Spec Proofs", "Lean 4.28 + Diff Sim", "118 theorems / 9 modules (0 sorry, std axioms; 4-deep FIFO uart_tx deadline) · Separate Python diff: 1,078 frames (4/4/4 & 3/3/8) · 23/23 negctrls", "hp"),
        ("L3", "SymbiYosys Formal (k-Ind.)", "18 / 18 Formal Tasks", "FIFOs (depths 4 & 8 + rxf_head2), Host Port pin-ref (13/13 CDC mutants), Core invariants + host-FIFO reserve (16/16), Line Unit, pe_cg equiv", "c0"),
        ("L2", "Independent Hardcaml Port", "OCaml / Hardcaml v0.17", "Full-chip second RTL formally proved EQUIVALENT (10,763/10,763 3-core; 7,978/7,978 2-core; 10/10 mutants each) + 272M+ cycle parity + 33/33 self_check", "sr"),
        ("L1", "3-Core RTL + Mutation Suite", "Icarus / Cocotb / Sigrok", "Cycle-by-cycle random lockstep (PE_NCORES=3) · 419 planted bugs (367/367 CI at 2c97c15 + 52 added) · 19 candidate list + BMC-8 + 14 speed tests", "c2"),
    ]

    ly = 158
    lh = 54
    for idx, (tag, name, engine, detail, ck) in enumerate(layers):
        y = ly + idx * (lh + 5)
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(24, y, 1072, lh, C["card"], C["rule"], 5, 1.0))
        p.append(box(24, y, 52, lh, ff, fs, 5, 1.3))
        p.append(f'<text x="50" y="{y + 32}" text-anchor="middle" class="mono" font-size="14" font-weight="700" fill="{ft}">{tag}</text>')
        p.append(f'<text x="88" y="{y + 23}" class="lbl" font-size="13.0" fill="{C["ink"]}">{escape(name)}</text>')
        p.append(f'<text x="88" y="{y + 41}" class="mono" font-size="10.4" fill="{ft}">{escape(engine)}</text>')
        p.append(f'<line x1="306" y1="{y + 8}" x2="306" y2="{y + lh - 8}" stroke="{C["rule"]}" stroke-width="1"/>')
        if len(detail) > 98:
            cut = detail.rfind(" · ", 0, 98)
            if cut == -1:
                cut = detail.rfind(" ", 0, 98)
            l1, l2 = detail[:cut], detail[cut:].lstrip(" ·")
            p.append(f'<text x="320" y="{y + 23}" class="sm" font-size="11.5" fill="{C["ink"]}">{escape(l1)}</text>')
            p.append(f'<text x="320" y="{y + 41}" class="sm" font-size="11.2" fill="{C["sub"]}">{escape(l2)}</text>')
        else:
            p.append(f'<text x="320" y="{y + 31}" class="sm" font-size="11.5" fill="{C["ink"]}">{escape(detail)}</text>')

    return svg_wrap(w, h, "Wirelingo Verification Stack and Epistemic Ledger", "\n".join(p))


# ==============================================================================
# 9. PAGE-1 HERO EXECUTIVE BANNER (docs/figures/hero-overview.svg)
# ==============================================================================
def gen_hero_overview() -> str:
    w, h = 1120, 398
    p: list[str] = []
    p.append(f'<rect x="1" y="1" width="{w-2}" height="108" rx="7" fill="{C["ink"]}"/>')
    p.append(f'<rect x="1" y="96" width="{w-2}" height="14" fill="{C["ink"]}"/>')
    p.append(f'<text x="28" y="31" class="mono" font-size="11.2" font-weight="600" letter-spacing="0.09em" fill="#93C5FD">JANE STREET PROTOCOL EMULATOR ASIC COMPETITION  ·  TINY TAPEOUT TTIHP27A (IHP 130 nm CMOS5L)</text>')
    p.append(f'<text x="28" y="65" class="title" font-size="28" fill="#FFFFFF">WIRELINGO  <tspan font-weight="400" font-size="18.5" fill="#CBD5E1">—  3-Core Programmable Protocol Emulator ASIC</tspan></text>')
    p.append(f'<text x="28" y="90" class="mono" font-size="11.8" fill="#94A3B8">8×4 Tiles (1.225 mm²) · 3× 256-Word Private SRAMs · 50 MHz Slow-Corner Closed · 0 DRC / 0 LVS · Zero Fixed Protocols</text>')

    pillars = [
        ("01 · TEACH BY EXAMPLE", "Pulse-Coded Sensors",
         "Pick any 64-bit seed; Core 0 captures pins and Core 1 emulates with host idle.",
         "8/8 valid (280 ps SDF) · 18/18 silent", "c0"),
        ("02 · LIVE HOT-SWAP", "Core 2 Bank Reload",
         "Core 2 reloads SENT ↔ UART over SPI while Core 0 UART + Core 1 I²C run live.",
         "0 ps SCL · 280 ps UART (ttihp27a)", "c1"),
        ("03 · CAPTURE & RECOVER", "Autonomous I²C + Faults",
         "Core 0 sniffs EEPROM; Core 1 clones at 400 kHz with mid-byte STOP recovery.",
         "28/28 interrupted reads recovered", "c2"),
        ("04 · AGENT & SPEED", "BMC-8 & 1.0G Burst SDF",
         "Fresh AI agent builds BMC-8; frozen 50 MHz SDF hits 400M RX & 1.0G burst FD.",
         "BMC-8 12/12+8/8 · 14/14 rel1 SDF", "hp"),
    ]
    cw = 258
    for i, (k, t, desc, stat, ck) in enumerate(pillars):
        cx = 24 + i * (cw + 13)
        cy = 128
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(box(cx, cy, cw, 188, C["card"], fs, 6, 1.4))
        p.append(f'<rect x="{cx}" y="{cy}" width="{cw}" height="30" rx="5" fill="{ff}"/>')
        p.append(f'<line x1="{cx}" y1="{cy+30}" x2="{cx+cw}" y2="{cy+30}" stroke="{fs}" stroke-width="0.9"/>')
        p.append(f'<text x="{cx+12}" y="{cy+19.5}" class="kicker" fill="{ft}">{escape(k)}</text>')
        p.append(f'<text x="{cx+12}" y="{cy+54}" class="title" font-size="15.0" fill="{C["ink"]}">{escape(t)}</text>')
        words = desc.split()
        lines, cur = [], ""
        for wd in words:
            if len(cur) + len(wd) + 1 > 31:
                lines.append(cur)
                cur = wd
            else:
                cur = f"{cur} {wd}".strip()
        if cur:
            lines.append(cur)
        for li, line in enumerate(lines[:3]):
            p.append(f'<text x="{cx+12}" y="{cy+76 + li*17}" class="sm" font-size="11.5" fill="{C["sub"]}">{escape(line)}</text>')
        p.append(box(cx + 10, cy + 140, cw - 20, 36, ff, fs, 4, 0.9))
        p.append(f'<text x="{cx + cw/2:.1f}" y="{cy+162}" text-anchor="middle" class="mono" font-size="10.0" font-weight="700" fill="{ft}">{escape(stat)}</text>')

    p.append(box(24, 330, w - 48, 52, C["sl_fill"], C["rule"], 5, 1.0))
    metrics = [
        ("SIGNOFF & HOLD", "50 MHz (+69 ps) · +76 ps @ 0.25 ns"),
        ("FORMAL & LEAN 4", "10,754 Equiv · 118 Lean · 18 SBY"),
        ("DIGITAL SPEED (SDF)", "400M cont. RX · 1.0G burst FD"),
        ("EPISTEMIC STATUS", "Digital Proof & Layout (Not Fab'd)"),
    ]
    for i, (mk, mv) in enumerate(metrics):
        mx = 38 + i * 265
        if i > 0:
            p.append(f'<line x1="{mx-12}" y1="338" x2="{mx-12}" y2="374" stroke="{C["rule"]}" stroke-width="1"/>')
        p.append(f'<text x="{mx}" y="349" class="kicker" fill="{C["sub"]}">{escape(mk)}</text>')
        p.append(f'<text x="{mx}" y="369" class="mono" font-size="10.6" font-weight="700" fill="{C["ink"]}">{escape(mv)}</text>')

    return svg_wrap(w, h, "Wirelingo Executive Overview", "\n".join(p))


# ==============================================================================
# 10. POST-FREEZE FRAMING CHALLENGE: BMC-8 (docs/figures/bmc8-cold-challenge.svg)
# ==============================================================================
def gen_bmc8_challenge() -> str:
    w, h = 1120, 492
    p: list[str] = []
    p.append(header_bar(
        w,
        "POST-FREEZE FRAMING CHALLENGE  (BMC-8 TRANSPONDER)",
        "250 kbit/s Bi-Phase Mark + CRC-8 Built by a Fresh-Context AI Agent",
        "Fresh-context AI agent (team-reported 21m 35s) given spec, docs/isa.md, docs/asm.md, tools/pe & test/ — 12-pos / 8-neg oracle",
        "141 WORDS · 2 CORES · 0 HOST SPI",
    ))

    p.append(box(24, 96, 336, 118, C["c0_fill"], C["c0_stroke"], 6, 1.3))
    p.append(f'<text x="36" y="116" class="kicker" fill="{C["c0_text"]}">CORE 0 · bmc8_rx.pasm (93 / 256w)</text>')
    p.append(f'<text x="36" y="136" class="lbl" fill="{C["ink"]}">Self-Clocked BMC Decoder + CRC-8</text>')
    p.append(f'<text x="36" y="154" class="sm" fill="{C["sub"]}">• Samples REQ on ui[0] (P16) @ 48 MHz</text>')
    p.append(f'<text x="36" y="171" class="sm" fill="{C["sub"]}">• Checks 16× 2 µs preamble + 6 µs 1.5T sync</text>')
    p.append(f'<text x="36" y="188" class="sm" fill="{C["sub"]}">• Decodes 24 BMC bits + HW CRC-8 (0x07)</text>')
    p.append(f'<text x="36" y="205" class="sm" fill="{C["sub"]}">• Verifies ADDR==0xA5, CRC==0, TICKS</text>')

    p.append(box(382, 114, 170, 82, C["hp_fill"], C["hp_stroke"], 5, 1.2))
    p.append(f'<text x="467" y="134" text-anchor="middle" class="kicker" fill="{C["hp_text"]}">ON-CHIP HANDOFF</text>')
    p.append(f'<text x="467" y="154" text-anchor="middle" class="mono" font-size="11.2" font-weight="700" fill="{C["ink"]}">V0..V7 = DATA^0xA5</text>')
    p.append(f'<text x="467" y="171" text-anchor="middle" class="mono" font-size="10.6" fill="{C["hp_text"]}">Flag F0 trigger</text>')
    p.append(f'<text x="467" y="187" text-anchor="middle" class="tiny" fill="{C["muted"]}">Zero host SPI traffic</text>')
    p.append(f'<line x1="360" y1="155" x2="380" y2="155" stroke="{C["hp_stroke"]}" stroke-width="1.8" marker-end="url(#arr-hp)"/>')
    p.append(f'<line x1="552" y1="155" x2="572" y2="155" stroke="{C["hp_stroke"]}" stroke-width="1.8" marker-end="url(#arr-hp)"/>')

    p.append(box(574, 96, 324, 118, C["c1_fill"], C["c1_stroke"], 6, 1.3))
    p.append(f'<text x="586" y="116" class="kicker" fill="{C["c1_text"]}">CORE 1 · bmc8_tx.pasm (48 / 256w)</text>')
    p.append(f'<text x="586" y="136" class="lbl" fill="{C["ink"]}">Cycle-Exact BMC Reply + CRC-8</text>')
    p.append(f'<text x="586" y="154" class="sm" fill="{C["sub"]}">• Sleeps on wait 1 flag 0 clear; owns REP</text>')
    p.append(f'<text x="586" y="171" class="sm" fill="{C["sub"]}">• Reads V0..V7; computes CRC-8 live</text>')
    p.append(f'<text x="586" y="188" class="sm" fill="{C["sub"]}">• Emits 96 / 192 / 288 clk pulses (0.000%)</text>')
    p.append(f'<text x="586" y="205" class="sm" fill="{C["sub"]}">• Core 0 re-arms (50 µs IFG pipelined)</text>')

    p.append(box(914, 96, 182, 118, C["sr_fill"], C["sr_stroke"], 6, 1.3))
    p.append(f'<text x="926" y="116" class="kicker" fill="{C["sr_text"]}">TTIHP27A SLOW SDF</text>')
    p.append(f'<text x="926" y="139" class="mono" font-size="14.0" font-weight="700" fill="{C["sr_text"]}">12 / 12 POS</text>')
    p.append(f'<text x="926" y="159" class="mono" font-size="14.0" font-weight="700" fill="{C["sr_text"]}">8 / 8 SILENT</text>')
    p.append(f'<text x="926" y="180" class="sm" fill="{C["sub"]}">19.985–20.003 µs</text>')
    p.append(f'<text x="926" y="198" class="sm" fill="{C["sub"]}">0.0172% err · ±6% jit</text>')

    p.append(box(24, 230, 1072, 234, C["card"], C["darkrule"], 6, 1.3))
    p.append(f'<text x="38" y="251" class="kicker" fill="{C["sub"]}">BMC-8 WIRE FRAME ANATOMY  (T = 4.0 µs / 192 clks · T/2 = 2.0 µs · SYNC = 1.5T = 6.0 µs H/L)</text>')

    p.append(f'<text x="38" y="300" class="mono" font-size="11.2" font-weight="700" fill="{C["c0_text"]}">REQ ui[0]</text>')
    req_d = (
        "M 116 310 L 146 310 "
        "L 146 280 L 158 280 L 158 310 L 170 310 L 170 280 L 182 280 L 182 310 L 194 310 "
        "L 194 280 L 206 280 L 206 310 L 218 310 L 218 280 L 230 280 L 230 310 L 242 310 "
        "L 242 280 L 278 280 L 278 310 L 314 310 "
        "L 314 280 L 326 280 L 326 310 L 338 310 "
        "L 338 280 L 362 280 "
        "L 362 310 L 374 310 L 374 280 L 386 280 "
        "L 386 310 L 410 310 "
        "L 410 280 L 422 280 L 422 310 L 434 310 "
        "L 434 280 L 446 280 L 446 310 L 458 310 "
        "L 458 280 L 482 280 "
        "L 482 310 L 506 310 "
        "L 506 280 L 518 280 L 518 310 L 1076 310"
    )
    p.append(f'<path d="{req_d}" fill="none" stroke="{C["c0_stroke"]}" stroke-width="2.0"/>')

    for bx, bw, lbl, ck in [
        (146, 96,  "Preamble (8×'1')",       "sl"),
        (242, 72,  "Sync 1.5T",              "c2"),
        (314, 192, "24b: [0xA5, DATA, CRC8]", "c0"),
        (506, 12,  "EOF",                    "hp"),
    ]:
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<rect x="{bx}" y="259" width="{bw}" height="16" rx="2" fill="{ff}" stroke="{fs}" stroke-width="0.7"/>')
        if bw >= 35:
            p.append(f'<text x="{bx+bw/2:.1f}" y="270.5" text-anchor="middle" class="tiny" font-weight="700" fill="{ft}">{escape(lbl)}</text>')

    p.append(f'<line x1="506" y1="278" x2="506" y2="392" stroke="{C["c2_stroke"]}" stroke-width="1.2" stroke-dasharray="3,2"/>')
    p.append(f'<line x1="612" y1="278" x2="612" y2="392" stroke="{C["c2_stroke"]}" stroke-width="1.2" stroke-dasharray="3,2"/>')
    p.append(f'<line x1="508" y1="344" x2="610" y2="344" stroke="{C["c2_stroke"]}" stroke-width="1.6" marker-start="url(#arr-c2)" marker-end="url(#arr-c2)"/>')
    p.append(box(513, 319, 92, 18, C["c2_fill"], C["c2_stroke"], 3, 0.8))
    p.append(f'<text x="559" y="331.5" text-anchor="middle" class="mono" font-size="9.6" font-weight="700" fill="{C["c2_text"]}">20.0 µs ±2 µs</text>')

    p.append(f'<text x="38" y="382" class="mono" font-size="11.2" font-weight="700" fill="{C["c1_text"]}">REP uo[0]</text>')
    rep_d = (
        "M 116 392 L 612 392 "
        "L 612 362 L 624 362 L 624 392 L 636 392 L 636 362 L 648 362 L 648 392 L 660 392 "
        "L 660 362 L 672 362 L 672 392 L 684 392 L 684 362 L 696 362 L 696 392 L 708 392 "
        "L 708 362 L 744 362 L 744 392 L 780 392 "
        "L 780 362 L 804 362 L 804 392 L 816 392 L 816 362 L 828 362 "
        "L 828 392 L 852 392 L 852 362 L 864 362 L 864 392 L 876 392 "
        "L 876 362 L 900 362 L 900 392 L 924 392 L 924 362 L 936 362 L 936 392 L 948 392 "
        "L 948 362 L 972 362 "
        "L 972 392 L 1076 392"
    )
    p.append(f'<path d="{rep_d}" fill="none" stroke="{C["c1_stroke"]}" stroke-width="2.2"/>')
    for bx, bw, lbl, ck in [
        (612, 96,  "Reply Preamble",            "sl"),
        (708, 72,  "Sync 1.5T",                 "c2"),
        (780, 192, "24b: [0x5A, DATA^0xA5, CRC8]", "c1"),
    ]:
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<rect x="{bx}" y="397" width="{bw}" height="16" rx="2" fill="{ff}" stroke="{fs}" stroke-width="0.7"/>')
        p.append(f'<text x="{bx+bw/2:.1f}" y="408.5" text-anchor="middle" class="tiny" font-weight="700" fill="{ft}">{escape(lbl)}</text>')

    p.append(box(38, 425, 1042, 28, C["er_fill"], C["er_stroke"], 4, 0.9))
    p.append(f'<text x="559" y="443" text-anchor="middle" class="mono" font-size="10.2" font-weight="600" fill="{C["er_text"]}">8 Faults Silent + Both Adjacencies Verified: 50 µs back-to-back IFG · 30 µs post-glitch recovery · CRC flips · trunc · bad sync · 2× slow</text>')

    p.append(f'<text x="24" y="481" class="tiny" fill="{C["muted"]}">Role separation team-attested (spec/oracle committed after impl; 6 agent files untouched) · Model 0.000% · RTL &amp; GL func 0.0032% · Slow SDF 0.0172%.</text>')

    return svg_wrap(w, h, "Wirelingo Post-Freeze BMC-8 Framing Challenge", "\n".join(p))


# ==============================================================================
# 11. FROZEN-SILICON SPEED CHALLENGE (docs/figures/speed-challenge-1g.svg)
# ==============================================================================
def gen_speed_challenge() -> str:
    w, h = 1120, 488
    p: list[str] = []
    p.append(header_bar(
        w,
        "FROZEN-SILICON SPEED CHALLENGE  (50.0 MHz SLOW-CORNER TTIHP27A SDF)",
        "100 Mbit/s → 1.000 Gbit/s Digital Wire Rates on Unchanged 50 MHz Silicon",
        "All 14 challengers authenticate 18 src/* files + netlist 38deb232… + slow SDF + 5 PDK models; burst rates exclude host staging/drain",
        "14/14 REL1 SLOW SDF",
    ))

    p.append(box(24, 96, 594, 358, C["card"], C["darkrule"], 6, 1.3))
    p.append(f'<text x="38" y="116" class="kicker" fill="{C["sub"]}">50.0 MHz ACTIVE WIRE-RATE LADDER  (14/14 REL1 SLOW SDF)</text>')

    bar_x0 = 192
    bar_max_w = 248.0  # 1000 Mbit/s -> 248 px (ends at 440, leaving 168 px for crisp labels)
    qspi_x = bar_x0 + bar_max_w * (200.0 / 1000.0)
    p.append(f'<line x1="{qspi_x:.1f}" y1="134" x2="{qspi_x:.1f}" y2="386" stroke="{C["c2_stroke"]}" stroke-width="1.2" stroke-dasharray="4,3"/>')
    p.append(f'<text x="{qspi_x + 4:.1f}" y="133" class="tiny" font-weight="700" fill="{C["c2_text"]}">200M QSPI peak</text>')

    rungs = [
        ("fd1000_20pin",         1000.0, "1.00G · 20p burst (0.96 µs)", "hp"),
        ("tx750_15bit",           750.0, "750M · 15p burst CRC32",      "hp"),
        ("tx600 / fd600",         600.0, "600M · 12p burst / FD",       "hp"),
        ("rx400_fletcher_match",  400.0, "400M · cont. RX (4,620B)",    "c1"),
        ("gmii50_tx / fd400",     400.0, "400M · 8b TX / MII FD",       "c0"),
        ("mii50_tx / rx_200m",    200.0, "200M · 8f QSPI (0xBEEF OK)",  "c2"),
        ("rmii_tx/rx/match",      100.0, "100M · 100BASE-TX RMII",      "sl"),
    ]
    for i, (name, mbps, note, ck) in enumerate(rungs):
        ry = 146 + i * 36
        bw = bar_max_w * (mbps / 1000.0)
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<text x="{bar_x0 - 8}" y="{ry + 15}" text-anchor="end" class="mono" font-size="10.2" font-weight="700" fill="{C["ink"]}">{escape(name)}</text>')
        p.append(f'<rect x="{bar_x0}" y="{ry + 1}" width="{bw:.1f}" height="21" rx="3" fill="{ff}" stroke="{fs}" stroke-width="1.3"/>')
        p.append(f'<text x="{bar_x0 + bw + 7:.1f}" y="{ry + 15}" class="mono" font-size="9.8" font-weight="700" fill="{ft}">{escape(note)}</text>')

    p.append(box(36, 414, 570, 28, C["sl_fill"], C["rule"], 4, 0.8))
    leg = [
        (46,  "hp", "600M–1.0G burst/FD"),
        (194, "c1", "400M cont. RX"),
        (320, "c0", "400M TX/FD"),
        (428, "c2", "200M host-coupled"),
    ]
    for lx, lck, ltxt in leg:
        p.append(f'<rect x="{lx}" y="423" width="10" height="10" rx="2" fill="{C[f"{lck}_fill"]}" stroke="{C[f"{lck}_stroke"]}" stroke-width="1.2"/>')
        p.append(f'<text x="{lx + 15}" y="432" class="tiny" font-weight="600" fill="{C["sub"]}">{escape(ltxt)}</text>')

    # Right panel: 3-core 6-clock zero-bubble pipeline for 400 Mbit/s continuous RX
    p.append(box(634, 96, 462, 358, C["card"], C["c1_stroke"], 6, 1.3))
    p.append(f'<text x="648" y="116" class="kicker" fill="{C["c1_text"]}">HOW 50 MHz SUSTAINS 400 Mbit/s CONTINUOUS RX</text>')
    p.append(f'<text x="648" y="135" class="sm" fill="{C["sub"]}">3 cores share uio[7:0] (no SYNC_BYPASS, 0 SPI), staggered by 2 clks:</text>')

    gx0 = 710
    cw = 61
    for ci in range(6):
        cx = gx0 + ci * cw
        p.append(f'<text x="{cx + cw/2:.1f}" y="155" text-anchor="middle" class="mono" font-size="9.8" font-weight="700" fill="{C["muted"]}">clk {ci}</text>')

    rows = [
        ("Core 0", "c0", [("in8 B0", True), ("in8 B1", True), ("mov r0", False), ("add r1", False), ("add r2", False), ("jmp DV", False)]),
        ("Core 1", "c1", [("add r2", False), ("jmp DV", False), ("in8 B2", True), ("in8 B3", True), ("mov r0", False), ("add r1", False)]),
        ("Core 2", "c2", [("mov r0", False), ("add r1", False), ("add r2", False), ("jmp DV", False), ("in8 B4", True), ("in8 B5", True)]),
    ]
    for ri, (cname, ck, cells) in enumerate(rows):
        ry = 163 + ri * 34
        ff, fs, ft = C[f"{ck}_fill"], C[f"{ck}_stroke"], C[f"{ck}_text"]
        p.append(f'<text x="648" y="{ry + 17}" class="mono" font-size="10.6" font-weight="700" fill="{ft}">{cname}</text>')
        for ci, (op, is_cap) in enumerate(cells):
            cx = gx0 + ci * cw
            bg = ff if is_cap else C["sl_fill"]
            bd = fs if is_cap else C["rule"]
            tc = ft if is_cap else C["sub"]
            sw = 1.4 if is_cap else 0.8
            p.append(f'<rect x="{cx + 2}" y="{ry}" width="{cw - 4}" height="25" rx="3" fill="{bg}" stroke="{bd}" stroke-width="{sw}"/>')
            p.append(f'<text x="{cx + cw/2:.1f}" y="{ry + 16.5}" text-anchor="middle" class="mono" font-size="9.6" font-weight="{"700" if is_cap else "500"}" fill="{tc}">{op}</text>')

    p.append(box(648, 272, 434, 92, C["c1_fill"], C["c1_stroke"], 5, 1.0))
    p.append(f'<text x="660" y="291" class="kicker" fill="{C["c1_text"]}">ZERO-BUBBLE BYTE COVERAGE &amp; LIVE 96-BIT INTEGRITY</text>')
    p.append(f'<text x="660" y="309" class="sm" fill="{C["ink"]}">• Highlighted slots capture 1 byte/clk (8b × 50 MHz = 400 Mbit/s)</text>')
    p.append(f'<text x="660" y="326" class="sm" fill="{C["ink"]}">• Live Fletcher-32×3 catches bit flips (9/9 model, 1 GL; 4,620 B)</text>')
    p.append(f'<text x="660" y="343" class="sm" fill="{C["ink"]}">• Match fires uo[2] in 180 ns pin / 140 ns core latency</text>')
    p.append(f'<text x="660" y="358" class="tiny" fill="{C["c1_text"]}">Typ appendix (14 ns / 71.43 MHz): 1.071G TX · 1.429G burst FD</text>')

    p.append(box(648, 374, 434, 70, C["er_fill"], C["er_stroke"], 5, 1.1))
    p.append(f'<text x="660" y="393" class="kicker" fill="{C["er_text"]}">SDF TIMING SENSITIVITY &amp; SIMULATOR BOUNDARY</text>')
    p.append(f'<text x="660" y="410" class="sm" fill="{C["ink"]}">• 50 MHz (20 ns) rel1 slow SDF: 14/14 PASS (0 X/Z on outputs)</text>')
    p.append(f'<text x="660" y="427" class="sm" fill="{C["er_text"]}">• 100 MHz (10 ns, host SCK 20 ns): datapath fails on same SDF</text>')
    p.append(f'<text x="660" y="440" class="tiny" fill="{C["sub"]}">Icarus drops 3,964 TIMINGCHECKs; OpenSTA closes setup/hold.</text>')

    p.append(f'<text x="24" y="476" class="tiny" fill="{C["muted"]}">bench/speed_challenge/ · Honest limits: burst rates exclude staging (~58M full-round avg for fd1000); TT pad reads ≈100M under unmeasured ≈10 ns RTT; digital SDF only.</text>')

    return svg_wrap(w, h, "Wirelingo Frozen-Silicon 100M-1.0G Speed Challenge", "\n".join(p))


TARGETS = {
    "architecture-8x4.svg": gen_architecture,
    "isa-bitfields.svg": gen_isa_bitfields,
    "pinout-ttihp27a.svg": gen_pinout,
    "die-floorplan-annotated.svg": gen_die_floorplan,
    "wait-timing-waveforms.svg": gen_wait_waveforms,
    "pulse-teach-story.svg": gen_pulse_teach_story,
    "live-reload.svg": gen_live_reload,
    "verification-pyramid.svg": gen_verification_pyramid,
    "hero-overview.svg": gen_hero_overview,
    "bmc8-cold-challenge.svg": gen_bmc8_challenge,
    "speed-challenge-1g.svg": gen_speed_challenge,
}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="fail if any generated SVG differs from disk")
    args = ap.parse_args(argv)
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    drifted = []
    for name, fn in TARGETS.items():
        content = fn()
        path = OUT_DIR / name
        if args.check:
            if not path.is_file() or path.read_text() != content:
                drifted.append(name)
        else:
            path.write_text(content)
            print(f"wrote {path.relative_to(ROOT)} ({len(content):,} bytes)")
    if args.check:
        if drifted:
            print(f"SVG drift detected: {', '.join(drifted)}", file=sys.stderr)
            return 1
        print(f"All {len(TARGETS)} SVGs match generator.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
