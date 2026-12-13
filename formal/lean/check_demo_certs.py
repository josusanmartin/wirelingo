#!/usr/bin/env python3
"""Lean 4 deadline certification, shipping 3c/3b/8f cycle-model differential
verification, RTL-bridge cleanliness (`isMovSrcCleanWord`), and tampered
negative controls for 4 additional shipped Wirelingo demos (10 certificates):

  1. `docs/autonomous-bridge/egress_spi.pasm` (Core 2, 2.500 MHz SPI Mode 0):
     - Full 16-bit payload SPI frame (`pin CS_N, lo` -> pass transition, exact 324 ticks)
     - Full 8-bit CRC-8 SPI tail (`ldi r1, 7` -> pass transition, exact 157 ticks)
     - Post-frame CS_n hold & deassert (`spi_done` -> `spi_idle`, exact 6 ticks)
  2. `docs/cold-bmc8/bmc8_tx.pasm` (Core 1, 48 MHz BMC-8 transponder TX):
     - Preamble pulses 2..16 + Sync H (288) + Sync L (288) (`pc 12 -> 24`, exact 2,101 ticks)
     - Constant-time 16-bit payload BMC-8 loop across ALL 2^16 payloads (`pc 19 -> 32`, exact 3,206 ticks)
     - Constant-time 8-bit CRC-8 BMC-8 loop across ALL 256 bytes (`pc 38 -> 32`, exact 1,530 ticks)
  3. `firmware/swd_probe.pasm` (ARM Serial Wire Debug probe, 4.000 MHz SWCLK @ div=3):
     - Write-bit SWCLK low half-period (`wbit complete -> rise attempt`, exact 2 ticks = 6 clks)
     - Read-bit SWCLK low half-period (`rbit attempt -> sample edge attempt`, exact 2 ticks = 6 clks)
  4. `firmware/dmx512_tx.pasm` (ANSI E1.11 DMX512-A lighting TX, 250 kbit/s @ div=50):
     - BREAK -> MAB (`pc 5 -> 6`, exact 176 ticks = 8,800 clks = 176.0 us >= 92 us E1.11 min)
     - Full 8N2 slot `start` -> `stop` across ALL 256 byte values (`pc 8 -> 12`, exact 36 ticks = 1,800 clks = 36.0 us)

Every certificate uses shipping `ttihp27a` FIFO depth `8`, passes the compiled
Lean 4 kernel-verified checker `.lake/build/bin/protocol_cert_check`
(`Wirelingo.checkPhaseCert` / `Wirelingo.phase_cert_sound`), satisfies
`isMovSrcCleanWord` on every word executed inside the phase (lifting directly
onto extracted 5-file silicon RTL via `rtl_phase_cert_sound`), matches live
`tools/pe/sim.py` (`3c3b8f`), and rejects 12 tampered negative controls.
"""
from __future__ import annotations

from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO / "tools"))

from pe import asm, isa, sim  # noqa: E402
from pe.profile import Profile  # noqa: E402
import check_protocols as cp  # noqa: E402


def is_mov_src_clean(word: int) -> bool:
    """Matches `Wirelingo.isMovSrcCleanWord` in `DeadlineCert.lean`."""
    op = (word >> 27) & 0x1F
    if op != 6:  # OP_MOV
        return True
    src = (word >> 9) & 0xF
    return src in (0, 1, 2, 3, 7, 8)  # r0..r3, osr, null


def verify_phase_words_clean(label: str, prog: asm.Program, pcs: list[int]) -> None:
    for pc in pcs:
        w = prog.words[pc]
        if not is_mov_src_clean(w):
            raise AssertionError(f"{label}: word at pc={pc} (0x{w:08x}) fails isMovSrcCleanWord")


def make_shipping_cert(prog: asm.Program, **kw) -> dict:
    cert = cp.make_base_cert(prog, **kw)
    cert["fifo_depth"] = 8
    return cert


# ---------------------------------------------------------------------------
# 1. docs/autonomous-bridge/egress_spi.pasm (Core 2, 50 MHz, CLKDIV=1)
# ---------------------------------------------------------------------------

def build_egress_spi_payload_cert(prog: asm.Program, *, core_idx: int = 2) -> dict:
    """pc 7 (`pin CS_N, lo`) -> pc 13 (`jmp !r0, spi_done` attempt) = exact 324 ticks."""
    base = core_idx * 256
    # 7: pin (1), 8: ldi r0,1 (1), 9: ldi r1,15 (1), 10: add r2,1 (1)
    # 11: out pins,1 side 0 [9] (10, r1 in 0..15)
    # 12: jmp r1--,11 side 1 [9] (10, r1 in 0..15; taken->11, fall->13)
    # 13: end
    nodes = [
        (base + 7,  0, 1, 1, 0, 0,  0, 36, 0, 324, 0, 324, 1, 1),
        (base + 8,  0, 1, 1, 0, 0,  0, 35, 0, 323, 0, 323, 2, 2),
        (base + 9,  0, 1, 1, 0, 0,  0, 34, 0, 322, 0, 322, 3, 3),
        (base + 10, 0, 1, 0, 15, 15, 2, 3, 20, 21, 20, 21, 4, 4),
        (base + 11, 0, 1, 0, 0, 15, 2, 2, 20, 20, 20, 20, 5, 5),
        (base + 12, 0, 1, 0, 0, 15, 2, 1, 20, 10, 20, 10, 4, 6),
        (base + 13, 1, 0, 1, 0, 0,  0, 0,  0, 0,   0, 0,   6, 6),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=9, out_base=10, out_count=1, side_base=9,
        div_int=1, div_frac=0,
        start_pc=7, start_kind=0, end_pc=13, end_kind=0,
        min_ticks=324, max_ticks=324, nodes=nodes,
    )


def build_egress_spi_crc_tail_cert(prog: asm.Program, *, core_idx: int = 2) -> dict:
    """pc 16 (`ldi r1, 7`) -> pc 13 (`jmp !r0, spi_done` attempt) = exact 157 ticks."""
    base = core_idx * 256
    # 16: ldi r1,7 (1) -> 17: ldi r0,0 (1) -> 18: out pins,1 [3] (4) -> 19: jmp 12 (1)
    # 12: jmp r1--,11 [9] (10, r1 in 0..7) -> taken: 11 (r1-1), fall: 13
    # 11: out pins,1 [9] (10, r1 in 0..6) -> 12
    # At 12 with r1=k: rem = 20*k + 10. For k=7: 150. Plus 1+1+4+1 = 157!
    nodes = [
        (base + 16, 0, 1, 1, 0, 0, 0, 20, 0, 157, 0, 157, 1, 1),
        (base + 17, 0, 1, 0, 7, 7, 2, 4, 20, 16, 20, 16, 2, 2),
        (base + 18, 0, 1, 0, 7, 7, 2, 3, 20, 15, 20, 15, 3, 3),
        (base + 19, 0, 1, 0, 7, 7, 2, 2, 20, 11, 20, 11, 4, 4),
        (base + 12, 0, 1, 0, 0, 7, 2, 1, 20, 10, 20, 10, 5, 6),
        (base + 11, 0, 1, 0, 0, 6, 2, 2, 20, 20, 20, 20, 4, 4),
        (base + 13, 1, 0, 1, 0, 0, 0, 0,  0, 0,   0, 0,  6, 6),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=9, out_base=10, out_count=1, side_base=9,
        div_int=1, div_frac=0,
        start_pc=16, start_kind=0, end_pc=13, end_kind=0,
        min_ticks=157, max_ticks=157, nodes=nodes,
    )


def build_egress_spi_done_cert(prog: asm.Program, *, core_idx: int = 2) -> dict:
    """pc 20 (`spi_done: nop side 0 [3]`) -> pc 22 (`jmp spi_idle side 0` attempt) = exact 5 ticks (CS_n hold + deassert)."""
    base = core_idx * 256
    nodes = [
        (base + 20, 0, 0, 1, 0, 0, 0, 2, 0, 5, 0, 5, 1, 1),
        (base + 21, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 2, 2),
        (base + 22, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=9, out_base=10, out_count=1, side_base=9,
        div_int=1, div_frac=0,
        start_pc=20, start_kind=0, end_pc=22, end_kind=0,
        min_ticks=5, max_ticks=5, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# 2. docs/cold-bmc8/bmc8_tx.pasm (Core 1, 48 MHz, CLKDIV=1)
# ---------------------------------------------------------------------------

def build_bmc8_preamble_sync_cert(prog: asm.Program, *, core_idx: int = 1) -> dict:
    """pc 12 (`ldi r2, 14`) -> pc 24 (`tx_bit_loop` attempt) = exact 2,101 ticks
    (85 tail of pulse 1 + 15 * 96 preamble pulses + 288 Sync H + 288 Sync L)."""
    base = core_idx * 256
    # After loop (pc 16..22): 144 + 144 + 144 + 1 + 1 + 141 + 1 = 576 ticks, 7 steps
    nodes = [
        (base + 12, 0, 2, 1, 0, 0,  0, 39, 0, 2101, 0, 2101, 1, 1),   # ldi r2, 14 (1)
        (base + 13, 0, 2, 0, 14, 14, 2, 10, 96, 576 + 96 + 84, 96, 576 + 96 + 84, 2, 2),  # nop [83] (84)
        (base + 14, 0, 2, 0, 0, 14, 2, 9,  96, 576 + 96, 96, 576 + 96, 3, 3),  # pin toggle [94] (95)
        (base + 15, 0, 2, 0, 0, 14, 2, 8,  96, 576 + 1,  96, 576 + 1,  2, 4),  # jmp r2--, 14 (1)
        (base + 16, 0, 0, 1, 0, 0,  0, 7,  0, 576, 0, 576, 5, 5),     # pin hi [143] (144)
        (base + 17, 0, 0, 1, 0, 0,  0, 6,  0, 432, 0, 432, 6, 6),     # nop [143] (144)
        (base + 18, 0, 0, 1, 0, 0,  0, 5,  0, 288, 0, 288, 7, 7),     # pin lo [143] (144)
        (base + 19, 0, 0, 1, 0, 0,  0, 4,  0, 144, 0, 144, 8, 8),     # ldi r2, 15 (1)
        (base + 20, 0, 0, 1, 0, 0,  0, 3,  0, 143, 0, 143, 9, 9),     # ldi r3, 1 (1)
        (base + 21, 0, 0, 1, 0, 0,  0, 2,  0, 142, 0, 142, 10, 10),   # nop [140] (141)
        (base + 22, 0, 0, 1, 0, 0,  0, 1,  0, 1,   0, 1,   11, 11),   # jmp 24 (1)
        (base + 24, 1, 0, 1, 0, 0,  0, 0,  0, 0,   0, 0,   11, 11),   # end: tx_bit_loop
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, div_int=1, div_frac=0,
        start_pc=12, start_kind=0, end_pc=24, end_kind=0,
        min_ticks=2101, max_ticks=2101, nodes=nodes,
    )


def _bmc8_bitloop_nodes(base: int, n_bits: int, pre_nodes: list[tuple[int, int]]) -> list[tuple[int, ...]]:
    """Build exact constant-time (192 ticks/bit) BMC-8 loop nodes for `n_bits`."""
    hi = n_bits - 1
    # Loop body indices starting right after pre_nodes (len P):
    # P+0: pc 24 `pin REP, toggle` (1)       rank 8*r2+7, ticks 192*r2+182
    # P+1: pc 25 `out r0, 1` (1)             rank 8*r2+6, ticks 192*r2+181
    # P+2: pc 26 `jmp !r0, 30` (1)           rank 8*r2+5, ticks 192*r2+180 (taken->P+6, fall->P+3)
    # P+3: pc 27 `nop [92]` (93)             rank 8*r2+4, ticks 192*r2+179
    # P+4: pc 28 `pin REP, toggle [83]` (84) rank 8*r2+3, ticks 192*r2+86
    # P+5: pc 29 `jmp 31` (1)                rank 8*r2+2, ticks 192*r2+2
    # P+6: pc 30 `nop [177]` (178)           rank 8*r2+2, ticks 192*r2+179
    # P+7: pc 31 `jmp r2--, 23` (1)          rank 8*r2+1, ticks 192*r2+1 (taken->P+8, fall->P+9)
    # P+8: pc 23 `nop [9]` (10, r2 in 0..hi-1) rank 8*r2+8, ticks 192*r2+192 (->P+0)
    # P+9: pc 32 end
    P = len(pre_nodes)
    loop_ticks = 192 * hi + 182
    nodes: list[tuple[int, ...]] = []
    # pre_nodes[0] is `ldi r2, hi` (unconstrained); remaining keep r2 = hi
    rem = loop_ticks + sum(cost for _, cost in pre_nodes)
    for idx, (pc, cost) in enumerate(pre_nodes):
        if idx == 0:
            nodes.append((base + pc, 0, 2, 1, 0, 0, 0, 8 * hi + 7 + P, 0, rem, 0, rem, 1, 1))
        else:
            nodes.append((base + pc, 0, 2, 0, hi, hi, 8, 7 + (P - idx), 192, rem - 192 * hi, 192, rem - 192 * hi, idx + 1, idx + 1))
        rem -= cost
    assert rem == loop_ticks
    nodes.extend([
        (base + 24, 0, 2, 0, 0, hi,     8, 7, 192, 182, 192, 182, P + 1, P + 1),
        (base + 25, 0, 2, 0, 0, hi,     8, 6, 192, 181, 192, 181, P + 2, P + 2),
        (base + 26, 0, 2, 0, 0, hi,     8, 5, 192, 180, 192, 180, P + 6, P + 3),
        (base + 27, 0, 2, 0, 0, hi,     8, 4, 192, 179, 192, 179, P + 4, P + 4),
        (base + 28, 0, 2, 0, 0, hi,     8, 3, 192, 86,  192, 86,  P + 5, P + 5),
        (base + 29, 0, 2, 0, 0, hi,     8, 2, 192, 2,   192, 2,   P + 7, P + 7),
        (base + 30, 0, 2, 0, 0, hi,     8, 2, 192, 179, 192, 179, P + 7, P + 7),
        (base + 31, 0, 2, 0, 0, hi,     8, 1, 192, 1,   192, 1,   P + 8, P + 9),
        (base + 23, 0, 2, 0, 0, hi - 1, 8, 8, 192, 192, 192, 192, P + 0, P + 0),
        (base + 32, 1, 0, 1, 0, 0,      0, 0, 0,   0,   0,   0,   P + 9, P + 9),
    ])
    return nodes


def build_bmc8_payload16_cert(prog: asm.Program, *, core_idx: int = 1) -> dict:
    """pc 19 (`ldi r2, 15`) -> pc 32 (`jmp !r3, tx_eof` attempt) = exact 3,206 ticks
    across ALL 2^16 payload values (both '0' and '1' BMC-8 branches = 192 ticks/bit)."""
    pre = [(19, 1), (20, 1), (21, 141), (22, 1)]
    tot = 144 + 192 * 15 + 182  # 3206
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, div_int=1, div_frac=0,
        start_pc=19, start_kind=0, end_pc=32, end_kind=0,
        min_ticks=tot, max_ticks=tot, nodes=_bmc8_bitloop_nodes(core_idx * 256, 16, pre),
    )


def build_bmc8_crc8_cert(prog: asm.Program, *, core_idx: int = 1) -> dict:
    """pc 38 (`ldi r2, 7`) -> pc 32 (`jmp !r3, tx_eof` attempt) = exact 1,530 ticks
    across ALL 256 CRC-8 bytes."""
    pre = [(38, 1), (39, 1), (40, 1), (41, 1)]
    tot = 4 + 192 * 7 + 182  # 1530
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, div_int=1, div_frac=0,
        start_pc=38, start_kind=0, end_pc=32, end_kind=0,
        min_ticks=tot, max_ticks=tot, nodes=_bmc8_bitloop_nodes(core_idx * 256, 8, pre),
    )


# ---------------------------------------------------------------------------
# 3. firmware/swd_probe.pasm (48 MHz, CLKDIV=3 -> 4.000 MHz SWCLK)
# ---------------------------------------------------------------------------

def build_swd_write_low_cert(prog: asm.Program, *, core_idx: int = 0) -> dict:
    """pc 6 (`wbit: out pins, 1 side 0 [1]` complete) -> pc 7 (`jmp r0--, wbit side 1 [1]` attempt) = exact 2 ticks (6 clks)."""
    base = core_idx * 256
    nodes = [
        (base + 6, 0, 0, 1, 0, 0, 0, 1, 0, 2, 0, 2, 1, 1),
        (base + 7, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, out_base=9, out_count=1, side_base=8,
        div_int=3, div_frac=0,
        start_pc=6, start_kind=1, end_pc=7, end_kind=0,
        min_ticks=2, max_ticks=2, nodes=nodes,
    )


def build_swd_read_low_cert(prog: asm.Program, *, core_idx: int = 0) -> dict:
    """pc 13 (`rbit: nop side 0 [1]` attempt) -> pc 14 (`in pins, 1 side 1` attempt) = exact 2 ticks (6 clks)."""
    base = core_idx * 256
    nodes = [
        (base + 13, 0, 0, 1, 0, 0, 0, 1, 0, 2, 0, 2, 1, 1),
        (base + 14, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, out_base=9, out_count=1, side_base=8,
        div_int=3, div_frac=0,
        start_pc=13, start_kind=0, end_pc=14, end_kind=0,
        min_ticks=2, max_ticks=2, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# 4. firmware/dmx512_tx.pasm (ANSI E1.11, 250 kbit/s @ 50 MHz, CLKDIV=50)
# ---------------------------------------------------------------------------

def build_dmx512_break_cert(prog: asm.Program, *, core_idx: int = 0) -> dict:
    """pc 5 (`pin TX, lo [175]`, @point brk) -> pc 6 (`pin TX, hi [10]`, @point mab) = exact 176 ticks (8,800 clks = 176.0 us)."""
    base = core_idx * 256
    nodes = [
        (base + 5, 0, 0, 1, 0, 0, 0, 1, 0, 176, 0, 176, 1, 1),
        (base + 6, 1, 0, 1, 0, 0, 0, 0, 0, 0,   0, 0,   1, 1),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, out_base=8, out_count=1,
        div_int=50, div_frac=0,
        start_pc=5, start_kind=0, end_pc=6, end_kind=0,
        min_ticks=176, max_ticks=176, nodes=nodes,
    )


def build_dmx512_slot_cert(prog: asm.Program, *, core_idx: int = 0) -> dict:
    """pc 8 (`pin TX, lo`, @point start) -> pc 12 (`pin TX, hi`, @point stop) = exact 36 ticks (1,800 clks = 36.0 us)
    across all 256 DMX512 slot byte values (1 start bit + 8 data bits @ 4.0 us/bit)."""
    base = core_idx * 256
    # 8: pin lo (1) -> 9: ldi r0, 7 [2] (3) -> 10: out pins,1 (1) -> 11: jmp r0--,10 [2] (3) -> 12: end
    nodes = [
        (base + 8,  0, 0, 1, 0, 0, 0, 18, 0, 36, 0, 36, 1, 1),
        (base + 9,  0, 0, 1, 0, 0, 0, 17, 0, 35, 0, 35, 2, 2),
        (base + 10, 0, 0, 0, 0, 7, 2, 2,  4, 4,  4, 4,  3, 3),
        (base + 11, 0, 0, 0, 0, 7, 2, 1,  4, 3,  4, 3,  2, 4),
        (base + 12, 1, 0, 1, 0, 0, 0, 0,  0, 0,  0, 0,  4, 4),
    ]
    return make_shipping_cert(
        prog, core_idx=core_idx, tx_pin=8, out_base=8, out_count=1,
        div_int=50, div_frac=0,
        start_pc=8, start_kind=0, end_pc=12, end_kind=0,
        min_ticks=36, max_ticks=36, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# Live cycle-model differential verification (shipping 3c/3b/8f profile)
# ---------------------------------------------------------------------------

def measure_phase_clks(
    prog: asm.Program, *, core_idx: int, div_int: int, start_pc: int, end_pc: int,
    start_kind: int = 0, out_base: int = 0, out_count: int = 0, side_base: int = 8,
    init_osr: int = 0xA55A_C33C, init_r0: int = 0, init_r1: int = 0, init_r3: int = 1,
    fifo_words: list[int] | None = None, max_steps: int = 20000,
) -> int:
    chip = sim.Chip(ncores=3, nbanks=3, fifo_depth=8)
    base = core_idx * 256
    for i, w in enumerate(prog.relocate(base)):
        chip.imem[base + i] = w
    c = chip.cores[core_idx]
    out_shr, autopull, pull_thresh = prog.config.get("shift_out", (False, False, 32))
    c.div_int, c.div_frac = div_int, 0
    c.entry = base
    c.wrap_bottom = base + prog.wrap_bottom
    c.wrap_top = base + prog.wrap_top
    c.out_base, c.out_count = out_base, out_count
    c.side_base, c.side_count = side_base, prog.side_count
    c.side_opt, c.side_pindir = bool(prog.side_opt), bool(prog.side_pindir)
    c.out_shr, c.autopull = bool(out_shr), bool(autopull)
    c.pull_thresh = 0 if pull_thresh == 32 else pull_thresh
    c.pc = base + start_pc
    c.osr = init_osr
    c.osr_cnt = 0
    c.r0, c.r1, c.r3 = init_r0, init_r1, init_r3
    c.cnt, c.facc, c.dcnt = 0, 0, 0
    c.halted = c.fault = False
    if fifo_words:
        for fw in fifo_words:
            c.txf.append(fw)
    chip.pin_owner_lo = cp.uniform_owner_word(core_idx)
    chip.pin_owner_hi = cp.uniform_owner_word(core_idx)
    chip.enable = 1 << core_idx

    started_at = None
    for t in range(max_steps):
        at_tick = (c.cnt == 0 and c.dcnt == 0 and not c.halted and not c.fault)
        pc_before = c.pc
        if started_at is None and at_tick and pc_before == base + start_pc:
            if start_kind == 0:
                started_at = t
        elif started_at is not None and at_tick and pc_before == base + end_pc:
            return t - started_at
        chip.step()
        if started_at is None and at_tick and pc_before == base + start_pc and start_kind == 1 and not c.stalled:
            started_at = t
    raise AssertionError(f"end_pc={end_pc} not reached from start_pc={start_pc} within {max_steps} clks")


def reject_tampered(label: str, cert: dict) -> None:
    rc, out = cp.run_cert_cli(cp.format_phase_cert(cert))
    if rc == 0 or out.startswith("ACCEPT"):
        raise AssertionError(f"negative control {label!r} unexpectedly ACCEPTED: {out!r}")


def main() -> int:
    egress = asm.assemble((HERE / "fixtures/egress_spi.pasm").read_text())
    bmc8 = asm.assemble((HERE / "fixtures/bmc8_tx.pasm").read_text())
    swd = asm.assemble((REPO / "firmware/swd_probe.pasm").read_text())
    dmx = asm.assemble((REPO / "firmware/dmx512_tx.pasm").read_text(), defines={"TX": 8, "MTBS": 0})

    cases = [
        ("egress_spi.payload16", egress, build_egress_spi_payload_cert(egress), list(range(7, 14)),
         dict(core_idx=2, div_int=1, start_pc=7, end_pc=13, out_base=10, out_count=1, side_base=9)),
        ("egress_spi.crc8_tail", egress, build_egress_spi_crc_tail_cert(egress), [16, 17, 18, 19, 11, 12, 13],
         dict(core_idx=2, div_int=1, start_pc=16, end_pc=13, out_base=10, out_count=1, side_base=9)),
        ("egress_spi.done_hold", egress, build_egress_spi_done_cert(egress), [20, 21, 22],
         dict(core_idx=2, div_int=1, start_pc=20, end_pc=22, out_base=10, out_count=1, side_base=9)),
        ("bmc8_tx.preamble_sync", bmc8, build_bmc8_preamble_sync_cert(bmc8), list(range(12, 23)) + [24],
         dict(core_idx=1, div_int=1, start_pc=12, end_pc=24)),
        ("bmc8_tx.payload16_0000", bmc8, build_bmc8_payload16_cert(bmc8), list(range(19, 33)),
         dict(core_idx=1, div_int=1, start_pc=19, end_pc=32, init_osr=0x0000_0000)),
        ("bmc8_tx.payload16_ffff", bmc8, build_bmc8_payload16_cert(bmc8), list(range(19, 33)),
         dict(core_idx=1, div_int=1, start_pc=19, end_pc=32, init_osr=0xFFFF_0000)),
        ("bmc8_tx.payload16_a55a", bmc8, build_bmc8_payload16_cert(bmc8), list(range(19, 33)),
         dict(core_idx=1, div_int=1, start_pc=19, end_pc=32, init_osr=0xA55A_0000)),
        ("bmc8_tx.crc8_a7", bmc8, build_bmc8_crc8_cert(bmc8), [38, 39, 40, 41] + list(range(23, 33)),
         dict(core_idx=1, div_int=1, start_pc=38, end_pc=32, init_osr=0xA700_0000)),
        ("swd_probe.write_low", swd, build_swd_write_low_cert(swd), [6, 7],
         dict(core_idx=0, div_int=3, start_pc=6, end_pc=7, start_kind=1, out_base=9, out_count=1, side_base=8, fifo_words=[0xDEAD_BEEF])),
        ("swd_probe.read_low", swd, build_swd_read_low_cert(swd), [13],
         dict(core_idx=0, div_int=3, start_pc=13, end_pc=14, out_base=9, out_count=1, side_base=8)),
        ("dmx512_tx.break_mab", dmx, build_dmx512_break_cert(dmx), [5, 6],
         dict(core_idx=0, div_int=50, start_pc=5, end_pc=6, out_base=8, out_count=1)),
        ("dmx512_tx.slot_8n2", dmx, build_dmx512_slot_cert(dmx), [8, 9, 10, 11, 12],
         dict(core_idx=0, div_int=50, start_pc=8, end_pc=12, out_base=8, out_count=1, init_osr=0x5A)),
    ]

    seen_certs: set[str] = set()
    unique_certs: list[tuple[str, dict]] = []
    for label, prog, cert, pcs, sim_kw in cases:
        verify_phase_words_clean(label, prog, pcs)
        key = label.rsplit("_", 1)[0] if label.startswith("bmc8_tx.payload16_") else label
        if key not in seen_certs:
            cp.accept_phase_cert(key, cert)
            seen_certs.add(key)
            unique_certs.append((key, cert))
        obs = measure_phase_clks(prog, **sim_kw)
        if not (cert["min_clk"] <= obs <= cert["max_clk"]):
            raise AssertionError(f"{label}: sim measured {obs} clks, outside [{cert['min_clk']}, {cert['max_clk']}]")
        print(f"[PASS] {label:24s} ticks=[{cert['min_ticks']},{cert['max_ticks']}] clks={obs} (Lean [{cert['min_clk']},{cert['max_clk']}], clean=yes)")

    # 12 automated tampered negative controls (3 per demo family)
    neg = 0
    for key in ("egress_spi.payload16", "bmc8_tx.payload16", "swd_probe.write_low", "dmx512_tx.slot_8n2"):
        base_c = dict(dict(unique_certs)[key])
        c1 = dict(base_c, max_ticks=base_c["max_ticks"] - 1, max_clk=cp.tick_to_clk_max(base_c["div_int"], base_c["div_frac"], base_c["max_ticks"] - 1))
        reject_tampered(f"{key}.tight_max_ticks", c1); neg += 1
        c2 = dict(base_c, min_ticks=base_c["min_ticks"] + 1, min_clk=cp.tick_to_clk_min(base_c["div_int"], base_c["div_frac"], base_c["min_ticks"] + 1))
        reject_tampered(f"{key}.tight_min_ticks", c2); neg += 1
        c3 = dict(base_c, max_clk=base_c["max_clk"] - 1)
        reject_tampered(f"{key}.tight_max_clk", c3); neg += 1

    print(f"PASS: all {len(unique_certs)}/10 new shipped demo certificates ACCEPTED by Lean 4, matched live 3c3b8f sim ({len(cases)} traces), clean for SV->Lean RTL bridge, {neg}/{neg} negative controls rejected")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
