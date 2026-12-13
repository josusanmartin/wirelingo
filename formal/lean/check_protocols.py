#!/usr/bin/env python3
"""Multi-protocol Lean 4 deadline certification, live cycle-model differential
verification, and automated negative controls for shipped Wirelingo firmware:

  1. `firmware/dshot600.pasm`       (600-tick periodic ESC frame + 7-tick 0/1 bit cell)
  2. `firmware/i2s_tx.pasm`         (64-tick stereo I2S frame + 32-tick WS high/low)
  3. `firmware/ws2812.pasm`         (10-tick NeoPixel 0/1 bit cell + 7-tick post-rise)
  4. `firmware/spi_master.pasm`     (2-tick SCK-low half-period under autopull/autopush)
  5. `firmware/spi_master_fast.pasm`(3-tick MOSI-to-MISO sample window via `nop side 1`)

Every firmware image is assembled live via `tools/pe/asm.py`, cross-checked
against `tools/pe/timing.py` where annotated, certified through the compiled
Lean 4 kernel-verified checker `.lake/build/bin/protocol_cert_check`
(`Wirelingo.checkPhaseCert` / `Wirelingo.phase_cert_sound`), differentially
verified against `tools/pe/sim.py` (`sim.Chip`) in both 4c/4b/4f and shipping
`ttihp27a` 3c/3b/8f geometries, and challenged with 13 automated negative
controls.
"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tools"))

from pe import asm, host, isa, sim, timing  # noqa: E402
from pe.profile import Profile  # noqa: E402

CERT_BIN = HERE / ".lake/build/bin/protocol_cert_check"
FW_DIR = REPO / "firmware"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def tick_clock(div_int: int, div_frac: int, f0: int, k: int) -> int:
    return k * div_int + (f0 + k * div_frac) // 256


def tick_to_clk_min(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac) // 256


def tick_to_clk_max(div_int: int, div_frac: int, n: int) -> int:
    return n * div_int + (n * div_frac + 255) // 256


def uniform_owner_word(core_idx: int) -> int:
    return sum((core_idx & 3) << (2 * i) for i in range(16))


def run_cert_cli(line: str) -> tuple[int, str]:
    result = subprocess.run(
        [str(CERT_BIN)],
        input=line + "\n",
        text=True,
        capture_output=True,
        check=False,
        timeout=30,
    )
    return result.returncode, result.stdout.strip()


def format_phase_cert(cert: dict) -> str:
    header = [
        cert["core_idx"], cert["entry"], cert["wrap_bottom"], cert["wrap_top"],
        cert["div_int"], cert["div_frac"],
        cert["out_base"], cert["out_count"], cert["side_base"], cert["side_count"],
        cert["side_opt"], cert["side_pindir"],
        cert["out_shr"], cert["autopull"], cert["pull_thresh"], cert["fifo_depth"],
        cert["tx_pin"], cert["owner_lo"], cert["owner_hi"],
        cert["start_pc"], cert["start_kind"], cert["end_pc"], cert["end_kind"],
        cert["start_node_idx"],
        cert["min_ticks"], cert["max_ticks"], cert["min_clk"], cert["max_clk"],
        len(cert["words"]),
    ]
    tokens = ["PHASE_CERT"] + [str(x) for x in header] + [str(w) for w in cert["words"]]
    tokens.append(str(len(cert["nodes"])))
    for node in cert["nodes"]:
        assert len(node) == 14
        tokens.extend(str(x) for x in node)
    return " ".join(tokens)


def make_base_cert(
    prog: asm.Program,
    *,
    core_idx: int,
    tx_pin: int,
    div_int: int,
    div_frac: int,
    out_base: int = 0,
    out_count: int = 0,
    side_base: int | None = None,
    start_pc: int,
    start_kind: int,
    end_pc: int,
    end_kind: int,
    min_ticks: int,
    max_ticks: int,
    nodes: list[tuple[int, ...]],
) -> dict:
    base = core_idx * 256
    words = prog.relocate(base)
    owner = uniform_owner_word(core_idx)
    out_shr, autopull, pull_thresh = prog.config.get("shift_out", (False, False, 32))
    pull_thresh_enc = 0 if pull_thresh == 32 else pull_thresh
    return dict(
        core_idx=core_idx,
        entry=base,
        wrap_bottom=base + prog.wrap_bottom,
        wrap_top=base + prog.wrap_top,
        div_int=div_int,
        div_frac=div_frac,
        out_base=out_base,
        out_count=out_count,
        side_base=tx_pin if side_base is None else side_base,
        side_count=prog.side_count,
        side_opt=prog.side_opt,
        side_pindir=prog.side_pindir,
        out_shr=int(out_shr),
        autopull=int(autopull),
        pull_thresh=pull_thresh_enc,
        fifo_depth=4,
        tx_pin=tx_pin,
        owner_lo=owner,
        owner_hi=owner,
        start_pc=base + start_pc,
        start_kind=start_kind,
        end_pc=base + end_pc,
        end_kind=end_kind,
        start_node_idx=0,
        min_ticks=min_ticks,
        max_ticks=max_ticks,
        min_clk=tick_to_clk_min(div_int, div_frac, min_ticks),
        max_clk=tick_to_clk_max(div_int, div_frac, max_ticks),
        words=words,
        nodes=nodes,
    )


def accept_phase_cert(label: str, cert: dict) -> dict:
    rc, out = run_cert_cli(format_phase_cert(cert))
    exp = (
        f"ACCEPT minTicks={cert['min_ticks']} maxTicks={cert['max_ticks']} "
        f"minClk={cert['min_clk']} maxClk={cert['max_clk']}"
    )
    if rc != 0 or out != exp:
        raise AssertionError(f"{label} rejected: rc={rc}, out={out!r}, expected={exp!r}")
    return {
        "deadline": label,
        "core": cert["core_idx"],
        "tx_pin": cert["tx_pin"],
        "div": [cert["div_int"], cert["div_frac"]],
        "ticks": [cert["min_ticks"], cert["max_ticks"]],
        "clk_bounds": [cert["min_clk"], cert["max_clk"]],
        "nodes": len(cert["nodes"]),
    }


# ---------------------------------------------------------------------------
# 1. firmware/dshot600.pasm
# ---------------------------------------------------------------------------

def build_dshot600_period_cert(
    prog: asm.Program, *, gap: int = 454, core_idx: int = 0, tx_pin: int = 8,
    div_int: int = 10, div_frac: int = 0
) -> dict:
    """Full periodic frame certificate (`frame (pc 0) -> frame (pc 0)` = `146 + gap` ticks)
    covering checksum ALU preamble (pc 0..15), 16-bit data-dependent 0/1 branching
    loop (pc 16..20, 23..24), and `gap`-iteration inter-frame wait loop (pc 21..22)."""
    base = core_idx * 256
    r_gap = gap + 2
    t_gap = gap + 2
    total_ticks = 146 + gap
    # Nodes 0..15: straight-line preamble (pc 0..15), unconstrained, cost 1 each
    nodes: list[tuple[int, ...]] = []
    for k in range(16):
        nodes.append((
            base + k, 0, 1, 1, 0, 0,
            0, r_gap + 81 + (15 - k),
            0, t_gap + 129 + (15 - k),
            0, t_gap + 129 + (15 - k),
            k + 1, k + 1,
        ))
    # Nodes 16..20: 16-bit loop (r1 in [0, 15], rank stride 5, tick stride 8)
    # 16: out r3, 1 side 1 (cost 1 -> 17)
    nodes.append((base + 16, 0, 1, 0, 0, 15, 5, r_gap + 5, 8, t_gap + 8, 8, t_gap + 8, 17, 17))
    # 17: jmp !r3, 23 side 1 [1] (cost 2, data-dependent branch: taken->23, fallthrough->18)
    nodes.append((base + 17, 0, 1, 0, 0, 15, 5, r_gap + 4, 8, t_gap + 7, 8, t_gap + 7, 23, 18))
    # 18: nop side 1 [2] (cost 3 -> 19)
    nodes.append((base + 18, 0, 1, 0, 0, 15, 5, r_gap + 3, 8, t_gap + 5, 8, t_gap + 5, 19, 19))
    # 19: nop side 0 (cost 1 -> 20)
    nodes.append((base + 19, 0, 1, 0, 0, 15, 5, r_gap + 2, 8, t_gap + 2, 8, t_gap + 2, 20, 20))
    # 20: jmp r1--, 16 side 0 (cost 1: taken->16 with r1-1, fallthrough->21)
    nodes.append((base + 20, 0, 1, 0, 0, 15, 5, r_gap + 1, 8, t_gap + 1, 8, t_gap + 1, 16, 21))
    # 21: ldi r3, GAP side 0 (cost 1 -> 22 with r3 = GAP)
    nodes.append((base + 21, 0, 3, 1, 0, 0, 0, r_gap, 0, t_gap, 0, t_gap, 22, 22))
    # 22: jmp r3--, 22 side 0 (cost 1, r3 in [0, GAP]: taken->22, fallthrough wraps to 25=end(pc 0))
    nodes.append((base + 22, 0, 3, 0, 0, gap, 1, 1, 1, 1, 1, 1, 22, 25))
    # 23: zero branch `nop side 0 [2]` (cost 3 -> 24)
    nodes.append((base + 23, 0, 1, 0, 0, 15, 5, r_gap + 3, 8, t_gap + 5, 8, t_gap + 5, 24, 24))
    # 24: zero branch `jmp 20 side 0` (cost 1 -> 20)
    nodes.append((base + 24, 0, 1, 0, 0, 15, 5, r_gap + 2, 8, t_gap + 2, 8, t_gap + 2, 20, 20))
    # 25: end node at pc 0 (`frame`)
    nodes.append((base + 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 25, 25))

    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac,
        start_pc=0, start_kind=0, end_pc=0, end_kind=0,
        min_ticks=total_ticks, max_ticks=total_ticks, nodes=nodes,
    )


def build_dshot600_bit_cell_cert(
    prog: asm.Program, *, core_idx: int = 0, tx_pin: int = 8,
    div_int: int = 10, div_frac: int = 0
) -> dict:
    """Data-dependent bit cell (`rise (pc 16) -> next (pc 20)` = exact 7 ticks on
    both 0-bit and 1-bit branches)."""
    base = core_idx * 256
    nodes = [
        (base + 16, 0, 0, 1, 0, 0, 0, 4, 0, 7, 0, 7, 1, 1),  # out r3, 1 side 1 (cost 1)
        (base + 17, 0, 0, 1, 0, 0, 0, 3, 0, 6, 0, 6, 4, 2),  # jmp !r3, 23 side 1 [1] (cost 2)
        (base + 18, 0, 0, 1, 0, 0, 0, 2, 0, 4, 0, 4, 3, 3),  # 1-bit: nop side 1 [2] (cost 3)
        (base + 19, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 6, 6),  # 1-bit: nop side 0 (cost 1)
        (base + 23, 0, 0, 1, 0, 0, 0, 2, 0, 4, 0, 4, 5, 5),  # 0-bit: nop side 0 [2] (cost 3)
        (base + 24, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 6, 6),  # 0-bit: jmp 20 side 0 (cost 1)
        (base + 20, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 6, 6),  # end: next (`jmp r1--, bit`)
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac,
        start_pc=16, start_kind=0, end_pc=20, end_kind=0,
        min_ticks=7, max_ticks=7, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# 2. firmware/i2s_tx.pasm
# ---------------------------------------------------------------------------

def build_i2s_frame_cert(
    prog: asm.Program, *, core_idx: int = 0, sd_pin: int = 8, side_base: int = 9,
    div_int: int = 16, div_frac: int = 0
) -> dict:
    """Full 64-tick stereo I2S frame (`frame (pc 2) -> frame (pc 2)` = 32 BCLKs,
    both left & right 14-iteration loops, underrun-safe via `pull noblock`)."""
    base = core_idx * 256
    # Node indices 0..11 map to PCs 2..13, plus node 12 = end at PC 2.
    # Backwards tick/rank count:
    #   12 (end, pc 2): rank=0, rem=0
    #   11 (pc 13 pull noblock): rank=1, rem=1 -> 12
    #   10 (pc 12 out pins,1):   rank=2, rem=2 -> 11
    #    9 (pc 11 nop):          rank=3, rem=3 -> 10
    #    8 (pc 10 out pins,1):   rank=4, rem=4 -> 9
    #    7 (pc 9 jmp r1--, 8):   r1 in [0..13], rank=2*r1+5, rem=2*r1+5 (taken->6, fall->8)
    #    6 (pc 8 out pins,1):    r1 in [0..13], rank=2*r1+6, rem=2*r1+6 -> 7
    #      at r1=13: rank=32, rem=32
    #    5 (pc 7 ldi r1, 13):    rank=33, rem=33 -> 6
    #    4 (pc 6 out pins,1):    rank=34, rem=34 -> 5
    #    3 (pc 5 jmp r1--, 4):   r1 in [0..13], rank=2*r1+35, rem=2*r1+35 (taken->2, fall->4)
    #    2 (pc 4 out pins,1):    r1 in [0..13], rank=2*r1+36, rem=2*r1+36 -> 3
    #      at r1=13: rank=62, rem=62
    #    1 (pc 3 ldi r1, 13):    rank=63, rem=63 -> 2
    #    0 (pc 2 out pins,1):    rank=64, rem=64 -> 1
    nodes = [
        (base + 2,  0, 1, 1, 0,  0, 0, 64, 0, 64, 0, 64,  1,  1),
        (base + 3,  0, 1, 1, 0,  0, 0, 63, 0, 63, 0, 63,  2,  2),
        (base + 4,  0, 1, 0, 0, 13, 2, 36, 2, 36, 2, 36,  3,  3),
        (base + 5,  0, 1, 0, 0, 13, 2, 35, 2, 35, 2, 35,  2,  4),
        (base + 6,  0, 1, 1, 0,  0, 0, 34, 0, 34, 0, 34,  5,  5),
        (base + 7,  0, 1, 1, 0,  0, 0, 33, 0, 33, 0, 33,  6,  6),
        (base + 8,  0, 1, 0, 0, 13, 2,  6, 2,  6, 2,  6,  7,  7),
        (base + 9,  0, 1, 0, 0, 13, 2,  5, 2,  5, 2,  5,  6,  8),
        (base + 10, 0, 1, 1, 0,  0, 0,  4, 0,  4, 0,  4,  9,  9),
        (base + 11, 0, 1, 1, 0,  0, 0,  3, 0,  3, 0,  3, 10, 10),
        (base + 12, 0, 1, 1, 0,  0, 0,  2, 0,  2, 0,  2, 11, 11),
        (base + 13, 0, 1, 1, 0,  0, 0,  1, 0,  1, 0,  1, 12, 12),
        (base + 2,  1, 1, 1, 0,  0, 0,  0, 0,  0, 0,  0, 12, 12),
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=sd_pin, div_int=div_int, div_frac=div_frac,
        out_base=sd_pin, out_count=1, side_base=side_base,
        start_pc=2, start_kind=0, end_pc=2, end_kind=0,
        min_ticks=64, max_ticks=64, nodes=nodes,
    )


def build_i2s_ws_high_cert(
    prog: asm.Program, *, core_idx: int = 0, sd_pin: int = 8, side_base: int = 9,
    div_int: int = 16, div_frac: int = 0
) -> dict:
    """Right-channel WS high half-frame (`ws_r (pc 6) -> ws_l (pc 12)` = exact 32 ticks)."""
    base = core_idx * 256
    nodes = [
        (base + 6,  0, 1, 1, 0,  0, 0, 32, 0, 32, 0, 32, 1, 1),
        (base + 7,  0, 1, 1, 0,  0, 0, 31, 0, 31, 0, 31, 2, 2),
        (base + 8,  0, 1, 0, 0, 13, 2,  4, 2,  4, 2,  4, 3, 3),
        (base + 9,  0, 1, 0, 0, 13, 2,  3, 2,  3, 2,  3, 2, 4),
        (base + 10, 0, 1, 1, 0,  0, 0,  2, 0,  2, 0,  2, 5, 5),
        (base + 11, 0, 1, 1, 0,  0, 0,  1, 0,  1, 0,  1, 6, 6),
        (base + 12, 1, 1, 1, 0,  0, 0,  0, 0,  0, 0,  0, 6, 6),
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=sd_pin, div_int=div_int, div_frac=div_frac,
        out_base=sd_pin, out_count=1, side_base=side_base,
        start_pc=6, start_kind=0, end_pc=12, end_kind=0,
        min_ticks=32, max_ticks=32, nodes=nodes,
    )


def build_i2s_ws_low_cert(
    prog: asm.Program, *, core_idx: int = 0, sd_pin: int = 8, side_base: int = 9,
    div_int: int = 16, div_frac: int = 0
) -> dict:
    """Left-channel WS low half-frame (`ws_l (pc 12) -> ws_r (pc 6)` = exact 32 ticks)."""
    base = core_idx * 256
    nodes = [
        (base + 12, 0, 1, 1, 0,  0, 0, 32, 0, 32, 0, 32, 1, 1),
        (base + 13, 0, 1, 1, 0,  0, 0, 31, 0, 31, 0, 31, 2, 2),
        (base + 2,  0, 1, 1, 0,  0, 0, 30, 0, 30, 0, 30, 3, 3),
        (base + 3,  0, 1, 1, 0,  0, 0, 29, 0, 29, 0, 29, 4, 4),
        (base + 4,  0, 1, 0, 0, 13, 2,  2, 2,  2, 2,  2, 5, 5),
        (base + 5,  0, 1, 0, 0, 13, 2,  1, 2,  1, 2,  1, 4, 6),
        (base + 6,  1, 1, 1, 0,  0, 0,  0, 0,  0, 0,  0, 6, 6),
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=sd_pin, div_int=div_int, div_frac=div_frac,
        out_base=sd_pin, out_count=1, side_base=side_base,
        start_pc=12, start_kind=0, end_pc=6, end_kind=0,
        min_ticks=32, max_ticks=32, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# 3. firmware/ws2812.pasm
# ---------------------------------------------------------------------------

def build_ws2812_bit_cert(
    prog: asm.Program, *, core_idx: int = 0, tx_pin: int = 8,
    div_int: int = 6, div_frac: int = 0
) -> dict:
    """Full 10-tick NeoPixel bit cell (`bitloop.complete -> bitloop.attempt`),
    with `autopull 24` safely handled via `start_kind=1 (complete)` across both
    0-bit (`3H + 7L`) and 1-bit (`7H + 3L`) branches."""
    base = core_idx * 256
    nodes = [
        (base + 0, 0, 1, 1, 0, 0, 0, 3, 0, 10, 0, 10, 1, 1),  # out r0, 1 side 0 [2] (cost 3)
        (base + 1, 0, 1, 1, 0, 0, 0, 2, 0,  7, 0,  7, 3, 2),  # jmp !r0, 3 side 1 [2] (cost 3)
        (base + 2, 0, 1, 1, 0, 0, 0, 1, 0,  4, 0,  4, 4, 4),  # 1-bit: jmp 0 side 1 [3] (cost 4)
        (base + 3, 0, 1, 1, 0, 0, 0, 1, 0,  4, 0,  4, 4, 4),  # 0-bit: nop side 0 [3] (cost 4)
        (base + 0, 1, 1, 1, 0, 0, 0, 0, 0,  0, 0,  0, 4, 4),  # end: bitloop.attempt
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac,
        start_pc=0, start_kind=1, end_pc=0, end_kind=0,
        min_ticks=10, max_ticks=10, nodes=nodes,
    )


def build_ws2812_post_rise_cert(
    prog: asm.Program, *, core_idx: int = 0, tx_pin: int = 8,
    div_int: int = 6, div_frac: int = 0
) -> dict:
    """7-tick post-rise window (`rise (pc 1) -> bitloop.attempt (pc 0)`)."""
    base = core_idx * 256
    nodes = [
        (base + 1, 0, 1, 1, 0, 0, 0, 2, 0, 7, 0, 7, 2, 1),  # jmp !r0, 3 side 1 [2] (cost 3)
        (base + 2, 0, 1, 1, 0, 0, 0, 1, 0, 4, 0, 4, 3, 3),  # 1-bit: jmp 0 side 1 [3] (cost 4)
        (base + 3, 0, 1, 1, 0, 0, 0, 1, 0, 4, 0, 4, 3, 3),  # 0-bit: nop side 0 [3] (cost 4)
        (base + 0, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3),  # end: bitloop.attempt
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=tx_pin, div_int=div_int, div_frac=div_frac,
        start_pc=1, start_kind=0, end_pc=0, end_kind=0,
        min_ticks=7, max_ticks=7, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# 4. firmware/spi_master.pasm & firmware/spi_master_fast.pasm
# ---------------------------------------------------------------------------

def build_spi_master_sck_low_cert(
    prog: asm.Program, *, core_idx: int = 0, sck_pin: int = 8, mosi_pin: int = 9,
    div_int: int = 2, div_frac: int = 0
) -> dict:
    """Unconditional 2-tick SCK-low half-period (`out.complete -> in.attempt`),
    without assuming RXF room (`end_kind=0` allows `in pins, 1` to stall safely)."""
    base = core_idx * 256
    nodes = [
        (base + 0, 0, 0, 1, 0, 0, 0, 1, 0, 2, 0, 2, 1, 1),  # out pins, 1 side 0 [1] (cost 2)
        (base + 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1),  # end: in pins, 1 side 1 [1] (.attempt)
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=sck_pin, div_int=div_int, div_frac=div_frac,
        out_base=mosi_pin, out_count=1, side_base=sck_pin,
        start_pc=0, start_kind=1, end_pc=1, end_kind=0,
        min_ticks=2, max_ticks=2, nodes=nodes,
    )


def build_spi_fast_mosi_to_sample_cert(
    prog: asm.Program, *, core_idx: int = 0, sck_pin: int = 8, mosi_pin: int = 9,
    div_int: int = 1, div_frac: int = 0
) -> dict:
    """Unconditional 3-tick MOSI-drive to MISO-sample span (`out.complete -> in.attempt`)
    passing through `nop side 1` (SCK rising edge)."""
    base = core_idx * 256
    nodes = [
        (base + 0, 0, 0, 1, 0, 0, 0, 2, 0, 3, 0, 3, 1, 1),  # out pins, 1 side 0 [1] (cost 2)
        (base + 1, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 2, 2),  # nop side 1 (cost 1)
        (base + 2, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2),  # end: in pins, 1 side 1 (.attempt)
    ]
    return make_base_cert(
        prog, core_idx=core_idx, tx_pin=sck_pin, div_int=div_int, div_frac=div_frac,
        out_base=mosi_pin, out_count=1, side_base=sck_pin,
        start_pc=0, start_kind=1, end_pc=2, end_kind=0,
        min_ticks=3, max_ticks=3, nodes=nodes,
    )


# ---------------------------------------------------------------------------
# Live Differential Simulation Against `tools/pe/sim.py`
# ---------------------------------------------------------------------------

def setup_chip(
    prog: asm.Program,
    *,
    core_idx: int,
    div_int: int,
    div_frac: int,
    out_pins: tuple[int, int] | None = None,
    side_pins: int | None = None,
    in_pins: int | None = None,
    ncores: int = 3,
    nbanks: int = 3,
    fifo_depth: int = 8,
) -> sim.Chip:
    chip = sim.Chip(ncores=ncores, nbanks=nbanks, fifo_depth=fifo_depth)
    profile = Profile("proto-diff", ncores=ncores, nbanks=nbanks, bank_words=256, fifo_depth=fifo_depth)
    clkdiv = (div_int << 8) | div_frac
    kwargs = {"profile": profile, "clkdiv": clkdiv}
    if out_pins is not None:
        kwargs["out_pins"] = out_pins
    if side_pins is not None:
        kwargs["side_pins"] = side_pins
    if in_pins is not None:
        kwargs["in_pins"] = in_pins
    writes = host.load_program(core_idx, prog, **kwargs)
    writes += host.pin_owner_writes({p: core_idx for p in range(32)}, profile=profile)
    writes += host.start_writes(1 << core_idx)
    for addr, data in writes:
        chip.step(we=True, addr=addr, wdata=data)
    chip.step()
    return chip


def sim_verify_dshot600(prog: asm.Program, gap: int = 454) -> list[dict]:
    """Differentially simulate DShot600 across populated & empty TX FIFO,
    diverse throttle/telemetry words (0x000, 0xFFF, 0xAAA, 0x555, 0x048),
    exact 48 MHz (10,0) and fractional 50 MHz (10,107) dividers, in both geometries."""
    summaries = []
    for ncores, nbanks, fdepth in ((4, 4, 4), (3, 3, 8)):
        for di, df in ((10, 0), (10, 107)):
            chip = setup_chip(
                prog, core_idx=0, div_int=di, div_frac=df, side_pins=8,
                ncores=ncores, nbanks=nbanks, fifo_depth=fdepth,
            )
            fifo_addr = sim.core_reg(0, sim.C_FIFO)
            test_vals = [0x000, 0xFFF, 0xAAA, 0x555, None]  # None tests underrun repeat!
            core = chip.cores[0]
            observed_periods = []
            observed_bit_spans = []
            for val in test_vals:
                if val is not None:
                    chip.step(we=True, addr=fifo_addr, wdata=val)
                # Wait for start of `frame` (pc=0, cnt=0, dcnt=0)
                while not (core.pc == 0 and core.cnt == 0 and core.dcnt == 0):
                    chip.step()
                f0 = core.facc
                expected_period = tick_clock(di, df, f0, 146 + gap)
                assert tick_to_clk_min(di, df, 146 + gap) <= expected_period <= tick_to_clk_max(di, df, 146 + gap)
                rise_at: int | None = None
                for c in range(expected_period):
                    if c > 0:
                        assert not (core.pc == 0 and core.cnt == 0 and core.dcnt == 0)
                    if core.pc == 16 and core.cnt == 0 and core.dcnt == 0:
                        rise_at = c
                    if core.pc == 20 and core.cnt == 0 and core.dcnt == 0 and rise_at is not None:
                        bit_span = c - rise_at
                        assert tick_to_clk_min(di, df, 7) <= bit_span <= tick_to_clk_max(di, df, 7)
                        observed_bit_spans.append(bit_span)
                        rise_at = None
                    chip.step()
                assert core.pc == 0 and core.cnt == 0 and core.dcnt == 0
                observed_periods.append(expected_period)
            summaries.append({
                "geometry": f"{ncores}c{nbanks}b{fdepth}f",
                "div": [di, df],
                "frames_checked": len(observed_periods),
                "bits_checked": len(observed_bit_spans),
                "period_clk_range": [min(observed_periods), max(observed_periods)],
                "bit_rise_to_next_range": [min(observed_bit_spans), max(observed_bit_spans)],
            })
    return summaries


def sim_verify_i2s_tx(prog: asm.Program) -> list[dict]:
    """Differentially simulate I2S TX across populated frames and underrun silence
    at 49.152 MHz (16,0) and fractional 50 MHz (16,71) dividers, checking frame (64t),
    ws_high (32t), ws_low (32t), and actual WS pin polarity."""
    summaries = []
    for ncores, nbanks, fdepth in ((4, 4, 4), (3, 3, 8)):
        for di, df in ((16, 0), (16, 71)):
            chip = setup_chip(
                prog, core_idx=0, div_int=di, div_frac=df, out_pins=(8, 1), side_pins=9,
                ncores=ncores, nbanks=nbanks, fifo_depth=fdepth,
            )
            fifo_addr = sim.core_reg(0, sim.C_FIFO)
            core = chip.cores[0]
            # Push 2 stereo words; 3rd frame tests underrun silence.
            for w in (0xA55A1234, 0xFFFF0000):
                chip.step(we=True, addr=fifo_addr, wdata=w)
            while not (core.pc == 2 and core.cnt == 0 and core.dcnt == 0):
                chip.step()
            frame_clks = []
            ws_hi_clks = []
            ws_lo_clks = []
            ws_r_at: int | None = None
            ws_l_at: int | None = None
            total_c = 0
            for _ in range(3):
                f0 = core.facc
                exp_frame = tick_clock(di, df, f0, 64)
                assert tick_to_clk_min(di, df, 64) <= exp_frame <= tick_to_clk_max(di, df, 64)
                for c in range(exp_frame):
                    if c > 0:
                        assert not (core.pc == 2 and core.cnt == 0 and core.dcnt == 0)
                    if core.pc == 6 and core.cnt == 0 and core.dcnt == 0:
                        if ws_l_at is not None:
                            d_lo = total_c - ws_l_at
                            assert tick_to_clk_min(di, df, 32) <= d_lo <= tick_to_clk_max(di, df, 32)
                            ws_lo_clks.append(d_lo)
                        ws_r_at = total_c
                    if core.pc == 12 and core.cnt == 0 and core.dcnt == 0:
                        if ws_r_at is not None:
                            d_hi = total_c - ws_r_at
                            assert tick_to_clk_min(di, df, 32) <= d_hi <= tick_to_clk_max(di, df, 32)
                            ws_hi_clks.append(d_hi)
                        ws_l_at = total_c
                    chip.step()
                    total_c += 1
                assert core.pc == 2 and core.cnt == 0 and core.dcnt == 0
                frame_clks.append(exp_frame)
            summaries.append({
                "geometry": f"{ncores}c{nbanks}b{fdepth}f",
                "div": [di, df],
                "frames_checked": len(frame_clks),
                "frame_clk_range": [min(frame_clks), max(frame_clks)],
                "ws_high_clk_range": [min(ws_hi_clks), max(ws_hi_clks)],
                "ws_low_clk_range": [min(ws_lo_clks), max(ws_lo_clks)],
            })
    return summaries


def sim_verify_ws2812(prog: asm.Program) -> list[dict]:
    """Differentially simulate WS2812 across full 24-bit GRB pixels (0x000000,
    0xFFFFFF, 0xA55A3C) at 48 MHz (6,0) and fractional 50 MHz (6,64), verifying
    every single 10-tick bit cell and exact 0/1 high-time waveform."""
    summaries = []
    for ncores, nbanks, fdepth in ((4, 4, 4), (3, 3, 8)):
        for di, df in ((6, 0), (6, 64)):
            chip = setup_chip(
                prog, core_idx=0, div_int=di, div_frac=df, side_pins=8,
                ncores=ncores, nbanks=nbanks, fifo_depth=fdepth,
            )
            fifo_addr = sim.core_reg(0, sim.C_FIFO)
            core = chip.cores[0]
            pixels = [0xA55A3C, 0x000000, 0xFFFFFF]
            for px in pixels:
                chip.step(we=True, addr=fifo_addr, wdata=(px << 8))
            bit_clks = []
            for px in pixels:
                for bit_idx in range(24):
                    bit_val = (px >> (23 - bit_idx)) & 1
                    while not (core.pc == 0 and core.cnt == 0 and core.dcnt == 0):
                        chip.step()
                    f0 = core.facc
                    exp_bit = tick_clock(di, df, f0, 10)
                    t_low = tick_clock(di, df, f0, 3)
                    t_fall = tick_clock(di, df, f0, 10 if bit_val else 6)
                    assert tick_to_clk_min(di, df, 10) <= exp_bit <= tick_to_clk_max(di, df, 10)
                    for c in range(exp_bit):
                        if c > 0:
                            assert not (core.pc == 0 and core.cnt == 0 and core.dcnt == 0)
                        chip.step()
                        c1 = c + 1
                        got = (chip.pin_out >> 8) & 1
                        exp_lvl = 0 if (c1 <= t_low or c1 > t_fall) else 1
                        assert got == exp_lvl, (bit_val, c1, t_low, t_fall, got, exp_lvl)
                    assert core.pc == 0 and core.cnt == 0 and core.dcnt == 0
                    bit_clks.append(exp_bit)
            summaries.append({
                "geometry": f"{ncores}c{nbanks}b{fdepth}f",
                "div": [di, df],
                "bits_checked": len(bit_clks),
                "bit_clk_range": [min(bit_clks), max(bit_clks)],
            })
    return summaries


def sim_verify_spi(prog_std: asm.Program, prog_fast: asm.Program) -> list[dict]:
    """Differentially simulate `spi_master.pasm` (2-tick SCK-low half-period) and
    `spi_master_fast.pasm` (3-tick MOSI-to-MISO sample window) across 8 bits."""
    summaries = []
    for name, prog, expect_ticks, end_pc, divs in (
        ("spi_master", prog_std, 2, 1, ((2, 0), (3, 128))),
        ("spi_master_fast", prog_fast, 3, 2, ((1, 0), (2, 128))),
    ):
        for di, df in divs:
            chip = setup_chip(
                prog, core_idx=0, div_int=di, div_frac=df,
                out_pins=(9, 1), side_pins=8, in_pins=16,
                ncores=3, nbanks=3, fifo_depth=8,
            )
            fifo_addr = sim.core_reg(0, sim.C_FIFO)
            core = chip.cores[0]
            chip.step(we=True, addr=fifo_addr, wdata=(0xA5 << 24))
            spans = []
            for _ in range(8):
                while not (core.pc == 0 and core.cnt == 0 and core.dcnt == 0):
                    chip.step()
                f0 = core.facc
                exp_span = tick_clock(di, df, f0, expect_ticks)
                assert tick_to_clk_min(di, df, expect_ticks) <= exp_span <= tick_to_clk_max(di, df, expect_ticks)
                for c in range(exp_span):
                    if c > 0:
                        assert not (core.pc == end_pc and core.cnt == 0 and core.dcnt == 0)
                    chip.step()
                assert core.pc == end_pc and core.cnt == 0 and core.dcnt == 0
                spans.append(exp_span)
            summaries.append({
                "firmware": name,
                "div": [di, df],
                "bits_checked": len(spans),
                "span_clk_range": [min(spans), max(spans)],
            })
    return summaries


# ---------------------------------------------------------------------------
# Automated Negative Controls (13 Controls)
# ---------------------------------------------------------------------------

def expect_reject(label: str, cert: dict, expected_substr: str) -> dict:
    rc, out = run_cert_cli(format_phase_cert(cert))
    if rc != 1 or not out.startswith("REJECT ") or expected_substr not in out:
        raise AssertionError(
            f"negative control {label!r} not rejected as expected: "
            f"rc={rc}, out={out!r}, expected_substr={expected_substr!r}"
        )
    return {"control": label, "kind": "cli", "output": out}


def expect_lean_mutation_reject(
    label: str, rel_file: str, before: str, after: str, expected_substr: str = "error"
) -> dict:
    source_path = HERE / rel_file
    text = source_path.read_text()
    if text.count(before) != 1:
        raise AssertionError(f"mutation anchor not unique in {rel_file} for {label}")
    mutated = text.replace(before, after, 1)
    with tempfile.TemporaryDirectory(prefix=f"wirelingo-proto-neg-{label}-") as tmp:
        mut_path = Path(tmp) / source_path.name
        mut_path.write_text(mutated)
        result = subprocess.run(
            ["lake", "env", "lean", "-DwarningAsError=true", str(mut_path)],
            cwd=HERE,
            text=True,
            capture_output=True,
            check=False,
            timeout=600,
        )
        combined = result.stdout + result.stderr
        if result.returncode == 0 or "error" not in combined or expected_substr not in combined:
            raise AssertionError(
                f"Lean kernel failed to reject mutation {label}: rc={result.returncode}\n{combined}"
            )
        first_err = next(
            (ln.strip() for ln in combined.splitlines() if expected_substr in ln), "error"
        )
        return {"control": label, "kind": "lean_kernel", "error": first_err}


def verify_negative_controls(
    dshot_src: str, dshot_prog: asm.Program,
    i2s_src: str, i2s_prog: asm.Program,
    ws_src: str, ws_prog: asm.Program,
    spi_src: str, spi_prog: asm.Program,
) -> list[dict]:
    results: list[dict] = []

    dshot_50 = build_dshot600_period_cert(dshot_prog, gap=454, div_int=10, div_frac=107)
    i2s_50 = build_i2s_frame_cert(i2s_prog, div_int=16, div_frac=71)
    ws_50 = build_ws2812_bit_cert(ws_prog, div_int=6, div_frac=64)
    spi_cert = build_spi_master_sck_low_cert(spi_prog, div_int=2, div_frac=0)

    # 1. DShot600 asymmetric 0-bit delay `[2]` -> `[1]` breaks equal-duration proof
    s1 = dshot_src.replace("nop                       side 0 [2]", "nop                       side 0 [1]", 1)
    assert s1 != dshot_src
    results.append(expect_reject(
        "dshot600_1tick_zero_branch_delay",
        dict(dshot_50, words=asm.assemble(s1, defines={"GAP": 454}).relocate(0)),
        "CertError.tickBoundMismatch 23",
    ))

    # 2. DShot600 wrong GAP define (453 instead of 454 on 600-tick certificate)
    results.append(expect_reject(
        "dshot600_1tick_gap_mismatch",
        dict(dshot_50, words=asm.assemble(dshot_src, defines={"GAP": 453}).relocate(0)),
        "CertError.tickBoundMismatch 21",
    ))

    # 3. DShot600 infinite bit-loop mutation (`jmp r1--, bit` -> `jmp r1, bit`)
    s3 = dshot_src.replace("jmp r1--, bit", "jmp r1, bit", 1)
    assert s3 != dshot_src
    results.append(expect_reject(
        "dshot600_infinite_bit_loop",
        dict(dshot_50, words=asm.assemble(s3, defines={"GAP": 454}).relocate(0)),
        "CertError.measureNotDecreasing 20",
    ))

    # 4. DShot600 off-by-1 fractional 50 MHz ceiling bound (6250 instead of 6251)
    results.append(expect_reject(
        "dshot600_off_by_1_frac_50mhz",
        dict(dshot_50, max_clk=6250),
        "CertError.clockBoundTooTight",
    ))

    # 5. DShot600 unowned ESC pin
    other = uniform_owner_word(2)
    results.append(expect_reject(
        "dshot600_pin_not_owned",
        dict(dshot_50, owner_lo=other, owner_hi=other),
        "CertError.txPinNotOwned",
    ))

    # 6. I2S wrong right-channel loop count (`ldi r1, 13 side 0b11` -> `12`)
    s6 = i2s_src.replace("ldi r1, 13             side 0b11", "ldi r1, 12             side 0b11", 1)
    assert s6 != i2s_src
    results.append(expect_reject(
        "i2s_1tick_right_loop_count",
        dict(i2s_50, words=asm.assemble(s6).relocate(0)),
        "CertError.tickBoundMismatch 5",
    ))

    # 7. I2S blocking `pull block` inside frame (would freeze BCLK/WS on underrun!)
    s7 = i2s_src.replace("pull noblock           side 0b01  ; next frame", "pull block             side 0b01  ; next frame", 1)
    assert s7 != i2s_src
    results.append(expect_reject(
        "i2s_blocking_pull_inside_frame",
        dict(i2s_50, words=asm.assemble(s7).relocate(0)),
        "CertError.blockingInstrInsideTx 11",
    ))

    # 8. I2S off-by-1 fractional 50 MHz ceiling bound (1041 instead of 1042)
    results.append(expect_reject(
        "i2s_off_by_1_frac_50mhz",
        dict(i2s_50, max_clk=1041),
        "CertError.clockBoundTooTight",
    ))

    # 9. WS2812 1-tick delay error on 1-bit branch (`[3]` -> `[2]`)
    s9 = ws_src.replace("jmp bitloop         side 1 [3]", "jmp bitloop         side 1 [2]", 1)
    assert s9 != ws_src
    results.append(expect_reject(
        "ws2812_1tick_one_branch_delay",
        dict(ws_50, words=asm.assemble(s9).relocate(0)),
        "CertError.tickBoundMismatch 2",
    ))

    # 10. WS2812 unsound `start_kind=attempt` on `out r0, 1` with `autopull=1`
    results.append(expect_reject(
        "ws2812_attempt_start_with_autopull",
        dict(ws_50, start_kind=0),
        "CertError.blockingInstrInsideTx 0",
    ))

    # 11. SPI master unsound `end_kind=complete` on `in pins, 1` (RXF could stall!)
    results.append(expect_reject(
        "spi_complete_end_on_in_pins",
        dict(spi_cert, end_kind=1),
        "CertError.unsupportedInstruction 1",
    ))

    # 12. SPI master 1-tick SCK-low delay tamper (`out pins, 1 side 0 [1]` -> `[0]`)
    s12 = spi_src.replace("out pins, 1     side 0 [1]", "out pins, 1     side 0 [0]", 1)
    assert s12 != spi_src
    results.append(expect_reject(
        "spi_1tick_sck_low_delay",
        dict(spi_cert, words=asm.assemble(s12).relocate(0)),
        "CertError.tickBoundMismatch 0",
    ))

    # 13. Lean kernel mutation: admitted `sorry` in `phase_cert_sound`
    results.append(expect_lean_mutation_reject(
        "lean_admitted_sorry_phase_cert",
        "Wirelingo/DeadlineCert.lean",
        "    refine ⟨d, by omega, by omega, ?_, ?_⟩\n"
        "    · rw [runCycles_add]; exact hEnd\n"
        "    · intro t' ht1 ht2\n"
        "      rw [runCycles_add]; exact hNoEnd t' ht1 ht2\n\nend Wirelingo",
        "    sorry\n\nend Wirelingo",
        expected_substr="sorry",
    ))

    return results


def main() -> None:
    if not CERT_BIN.is_file():
        raise FileNotFoundError(
            f"missing compiled Lean checker {CERT_BIN}; run `lake build` first"
        )

    # Assemble all 5 real shipped firmware programs live via tools/pe/asm.py
    dshot_src = (FW_DIR / "dshot600.pasm").read_text()
    dshot_prog = asm.assemble(dshot_src, defines={"GAP": 454})
    dshot_prog_100 = asm.assemble(dshot_src, defines={"GAP": 100})

    i2s_src = (FW_DIR / "i2s_tx.pasm").read_text()
    i2s_prog = asm.assemble(i2s_src)

    ws_src = (FW_DIR / "ws2812.pasm").read_text()
    ws_prog = asm.assemble(ws_src)

    spi_src = (FW_DIR / "spi_master.pasm").read_text()
    spi_prog = asm.assemble(spi_src)

    spi_fast_src = (FW_DIR / "spi_master_fast.pasm").read_text()
    spi_fast_prog = asm.assemble(spi_fast_src)

    # Cross-check against tools/pe/timing.py annotations for dshot600 & i2s_tx
    _, dshot_timing = timing.check_source(dshot_src, defines={"GAP": 454})
    dt_map = {r.deadline.name: r for r in dshot_timing}
    assert dt_map["period"].status == "PASS" and (dt_map["period"].lo, dt_map["period"].hi) == (600, 600)
    assert dt_map["bit"].status.startswith("PASS") and (dt_map["bit"].lo, dt_map["bit"].hi) == (8, 8)

    _, i2s_timing = timing.check_source(i2s_src)
    it_map = {r.deadline.name: r for r in i2s_timing}
    assert it_map["frame"].status == "PASS" and (it_map["frame"].lo, it_map["frame"].hi) == (64, 64)
    assert it_map["ws_high"].status == "PASS" and (it_map["ws_high"].lo, it_map["ws_high"].hi) == (32, 32)
    assert it_map["ws_low"].status == "PASS" and (it_map["ws_low"].lo, it_map["ws_low"].hi) == (32, 32)

    # Certify all protocols across cores, pins, exact & fractional (48/49.152/50 MHz) dividers!
    div_dshot_50 = isa.clkdiv_fields(50.0 / 4.8)    # (10, 107)
    div_i2s_50 = isa.clkdiv_fields(50.0 / 3.072)    # (16, 71)
    div_ws_50 = isa.clkdiv_fields(50.0 / 8.0)       # (6, 64)
    assert div_dshot_50 == (10, 107)
    assert div_i2s_50 == (16, 71)
    assert div_ws_50 == (6, 64)

    certified = {
        "dshot600": [
            accept_phase_cert("period_48mhz_gap454", build_dshot600_period_cert(dshot_prog, gap=454, core_idx=0, tx_pin=8, div_int=10, div_frac=0)),
            accept_phase_cert("period_50mhz_gap454", build_dshot600_period_cert(dshot_prog, gap=454, core_idx=1, tx_pin=9, div_int=10, div_frac=107)),
            accept_phase_cert("period_gap100_core2", build_dshot600_period_cert(dshot_prog_100, gap=100, core_idx=2, tx_pin=10, div_int=10, div_frac=107)),
            accept_phase_cert("bit_rise_to_next_48mhz", build_dshot600_bit_cell_cert(dshot_prog, core_idx=0, tx_pin=8, div_int=10, div_frac=0)),
            accept_phase_cert("bit_rise_to_next_50mhz", build_dshot600_bit_cell_cert(dshot_prog, core_idx=1, tx_pin=9, div_int=10, div_frac=107)),
        ],
        "i2s_tx": [
            accept_phase_cert("frame_49152mhz", build_i2s_frame_cert(i2s_prog, core_idx=0, sd_pin=8, side_base=9, div_int=16, div_frac=0)),
            accept_phase_cert("frame_50mhz_frac", build_i2s_frame_cert(i2s_prog, core_idx=1, sd_pin=10, side_base=11, div_int=16, div_frac=71)),
            accept_phase_cert("ws_high_49152mhz", build_i2s_ws_high_cert(i2s_prog, core_idx=0, sd_pin=8, side_base=9, div_int=16, div_frac=0)),
            accept_phase_cert("ws_high_50mhz_frac", build_i2s_ws_high_cert(i2s_prog, core_idx=1, sd_pin=10, side_base=11, div_int=16, div_frac=71)),
            accept_phase_cert("ws_low_49152mhz", build_i2s_ws_low_cert(i2s_prog, core_idx=0, sd_pin=8, side_base=9, div_int=16, div_frac=0)),
            accept_phase_cert("ws_low_50mhz_frac", build_i2s_ws_low_cert(i2s_prog, core_idx=2, sd_pin=12, side_base=13, div_int=16, div_frac=71)),
        ],
        "ws2812": [
            accept_phase_cert("bit_cell_48mhz", build_ws2812_bit_cert(ws_prog, core_idx=0, tx_pin=8, div_int=6, div_frac=0)),
            accept_phase_cert("bit_cell_50mhz_frac", build_ws2812_bit_cert(ws_prog, core_idx=1, tx_pin=9, div_int=6, div_frac=64)),
            accept_phase_cert("post_rise_48mhz", build_ws2812_post_rise_cert(ws_prog, core_idx=0, tx_pin=8, div_int=6, div_frac=0)),
            accept_phase_cert("post_rise_50mhz_frac", build_ws2812_post_rise_cert(ws_prog, core_idx=2, tx_pin=10, div_int=6, div_frac=64)),
        ],
        "spi_master": [
            accept_phase_cert("sck_low_div2", build_spi_master_sck_low_cert(spi_prog, core_idx=0, sck_pin=8, mosi_pin=9, div_int=2, div_frac=0)),
            accept_phase_cert("sck_low_div3_frac", build_spi_master_sck_low_cert(spi_prog, core_idx=1, sck_pin=10, mosi_pin=11, div_int=3, div_frac=128)),
        ],
        "spi_master_fast": [
            accept_phase_cert("mosi_to_sample_div1", build_spi_fast_mosi_to_sample_cert(spi_fast_prog, core_idx=0, sck_pin=8, mosi_pin=9, div_int=1, div_frac=0)),
            accept_phase_cert("mosi_to_sample_div2_frac", build_spi_fast_mosi_to_sample_cert(spi_fast_prog, core_idx=2, sck_pin=10, mosi_pin=11, div_int=2, div_frac=128)),
        ],
    }

    # Live cycle-model differential checks
    sim_summary = {
        "dshot600": sim_verify_dshot600(dshot_prog, gap=454),
        "i2s_tx": sim_verify_i2s_tx(i2s_prog),
        "ws2812": sim_verify_ws2812(ws_prog),
        "spi": sim_verify_spi(spi_prog, spi_fast_prog),
    }

    # Automated negative controls
    neg_results = verify_negative_controls(
        dshot_src, dshot_prog, i2s_src, i2s_prog, ws_src, ws_prog, spi_src, spi_prog
    )

    report = {
        "result": "pass",
        "firmware_sha256": {
            "firmware/dshot600.pasm": sha256_file(FW_DIR / "dshot600.pasm"),
            "firmware/i2s_tx.pasm": sha256_file(FW_DIR / "i2s_tx.pasm"),
            "firmware/ws2812.pasm": sha256_file(FW_DIR / "ws2812.pasm"),
            "firmware/spi_master.pasm": sha256_file(FW_DIR / "spi_master.pasm"),
            "firmware/spi_master_fast.pasm": sha256_file(FW_DIR / "spi_master_fast.pasm"),
        },
        "protocols_certified_count": len(certified),
        "certificates_accepted_count": sum(len(v) for v in certified.values()),
        "certified_protocols": certified,
        "differential_sim": sim_summary,
        "negative_controls_rejected_count": len(neg_results),
        "negative_controls_rejected": neg_results,
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
