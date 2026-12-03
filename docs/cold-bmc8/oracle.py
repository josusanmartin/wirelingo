"""Independent withheld BMC-8 encoder, strict waveform decoder, and test suite.

Original 19-vector suite (10 positive + 8 negative + 1 post-fault recovery) was
withheld from the fresh-context implementation agent; extended 2026-12-03 to
20 vectors by adding exact 50.0 us back-to-back REQ IFG and exact 30.0 us
post-glitch recovery checks per spec.md.
Supports both Python cycle-model (`pe.sim.Chip`) evaluation and cocotb RTL /
gate-level (functional and slow-corner SDF) evaluation at 48 MHz.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable

CLK_HZ = 48_000_000
T_US = 4.0
HALF_US = 2.0
SYNC_US = 6.0
IDLE_US = 45.0
TURNAROUND_MIN_US = 18.0
TURNAROUND_MAX_US = 22.0
TX_TOL = 0.05  # +/- 5% on chip's transmitted pulse widths


def crc8_smbus(data: Iterable[int]) -> int:
    c = 0
    for b in data:
        c ^= b & 0xFF
        for _ in range(8):
            c = ((c << 1) ^ 0x07) & 0xFF if (c & 0x80) else (c << 1) & 0xFF
    return c


def encode_bmc8_segments(
    frame_bytes: bytes,
    *,
    rate_scale: float = 1.0,
    sync_high_mult: float = 1.5,
    sync_low_mult: float = 1.5,
    truncate_bits: int | None = None,
    trailing_idle_us: float = IDLE_US,
) -> tuple[list[tuple[int, float]], float]:
    """Encode a BMC-8 frame as (level, duration_us) segments starting from rising preamble edge.

    Returns (segments, t_end_us) where t_end_us is the exact closing edge time of Bit 23
    relative to segment start (0.0 us).
    """
    t = T_US * rate_scale
    half = t * 0.5
    segs: list[tuple[int, float]] = []

    # 1. Preamble: 8 x '1' bits -> 16 alternating half-bit pulses starting HIGH
    level = 1
    for _ in range(16):
        segs.append((level, half))
        level ^= 1

    # 2. Sync Mark: HIGH for sync_high_mult * T, LOW for sync_low_mult * T
    assert level == 1
    segs.append((1, t * sync_high_mult))
    segs.append((0, t * sync_low_mult))
    level = 0  # next bit cell starts with mandatory transition 0 -> 1

    # 3. Data bits (MSB-first)
    bits: list[int] = []
    for byte in frame_bytes:
        for shift in range(7, -1, -1):
            bits.append((byte >> shift) & 1)
    if truncate_bits is not None:
        bits = bits[:truncate_bits]

    for bit in bits:
        level ^= 1
        if bit == 1:
            segs.append((level, half))
            level ^= 1
            segs.append((level, half))
        else:
            segs.append((level, t))

    t_end_us = sum(d for _, d in segs)

    # 4. EOF closing edge (only if not truncated mid-frame; if truncated, drop to 0)
    if truncate_bits is not None:
        segs.append((0, trailing_idle_us))
    else:
        closing = level ^ 1
        if closing == 1:
            segs.append((1, half))
            segs.append((0, trailing_idle_us))
        else:
            segs.append((0, trailing_idle_us))

    return segs, t_end_us


@dataclass
class DecodedReply:
    frame: bytes
    turnaround_us: float
    max_pulse_err_pct: float
    edges_us: list[tuple[float, int]]


def decode_bmc8_reply(
    edges_us: list[tuple[float, int]],
    req_t_end_us: float,
    *,
    tol: float = TX_TOL,
) -> DecodedReply:
    """Strictly decode a BMC-8 reply from (time_us, new_level) transitions.

    Raises ValueError on any framing, sync, bit-timing, EOF, turnaround, or CRC violation.
    """
    if not edges_us:
        raise ValueError("no reply edges observed")
    if edges_us[0][1] != 1:
        raise ValueError(f"first reply edge is not rising: {edges_us[0]}")

    turnaround_us = edges_us[0][0] - req_t_end_us
    if not (TURNAROUND_MIN_US <= turnaround_us <= TURNAROUND_MAX_US):
        raise ValueError(
            f"turnaround {turnaround_us:.3f} us outside [{TURNAROUND_MIN_US}, {TURNAROUND_MAX_US}] us"
        )

    # Build pulses (level, duration_us) between consecutive edges
    pulses: list[tuple[int, float]] = []
    for i in range(len(edges_us) - 1):
        t0, lvl0 = edges_us[i]
        t1, lvl1 = edges_us[i + 1]
        if lvl1 == lvl0:
            raise ValueError(f"non-alternating edge at index {i}")
        pulses.append((lvl0, t1 - t0))
    if edges_us[-1][1] != 0:
        raise ValueError("reply did not return to idle LOW (0)")

    max_err = 0.0

    def check_pulse(idx: int, expected_lvl: int, nominal_us: float, label: str) -> None:
        nonlocal max_err
        if idx >= len(pulses):
            raise ValueError(f"truncated reply before {label} (only {len(pulses)} pulses)")
        lvl, dur = pulses[idx]
        if lvl != expected_lvl:
            raise ValueError(f"{label}: expected level {expected_lvl}, got {lvl}")
        err = abs(dur - nominal_us) / nominal_us
        if err > tol:
            raise ValueError(
                f"{label}: duration {dur:.3f} us deviates {err*100:.2f}% from {nominal_us:.3f} us (limit {tol*100:.1f}%)"
            )
        if err > max_err:
            max_err = err

    idx = 0
    # 1. 16 preamble half-bit pulses
    for k in range(16):
        check_pulse(idx, 1 if (k % 2 == 0) else 0, HALF_US, f"preamble[{k}]")
        idx += 1

    # 2. Sync mark: 6.0 us HIGH, 6.0 us LOW
    check_pulse(idx, 1, SYNC_US, "sync_high")
    idx += 1
    check_pulse(idx, 0, SYNC_US, "sync_low")
    idx += 1

    # 3. 24 BMC data bits
    bits: list[int] = []
    last_level = 0
    for b in range(24):
        expected_lvl = last_level ^ 1
        if idx >= len(pulses):
            raise ValueError(f"truncated data at bit {b}")
        lvl, dur = pulses[idx]
        if lvl != expected_lvl:
            raise ValueError(f"bit {b}: expected level {expected_lvl}, got {lvl}")
        err_half = abs(dur - HALF_US) / HALF_US
        err_full = abs(dur - T_US) / T_US
        if err_half <= tol:
            # Must be bit 1: check second half-bit pulse
            max_err = max(max_err, err_half)
            idx += 1
            check_pulse(idx, expected_lvl ^ 1, HALF_US, f"bit[{b}].half2")
            idx += 1
            bits.append(1)
            last_level = expected_lvl ^ 1
        elif err_full <= tol:
            max_err = max(max_err, err_full)
            idx += 1
            bits.append(0)
            last_level = expected_lvl
        else:
            raise ValueError(
                f"bit {b}: invalid pulse duration {dur:.3f} us (neither {HALF_US} nor {T_US} within ±{tol*100:.1f}%)"
            )

    # 4. EOF check:
    # If last_level == 1, closing edge goes to 0 (no extra pulse left -> idx == len(pulses)).
    # If last_level == 0, closing edge goes to 1 for 2.0 us, then falls to 0 -> 1 pulse left.
    if last_level == 1:
        if idx != len(pulses):
            raise ValueError(f"extra trailing pulses after EOF (expected {idx}, got {len(pulses)})")
    else:
        check_pulse(idx, 1, HALF_US, "eof_high")
        idx += 1
        if idx != len(pulses):
            raise ValueError(f"extra trailing pulses after EOF high (expected {idx}, got {len(pulses)})")

    # Pack 24 bits MSB-first into 3 bytes
    out = bytearray(3)
    for bi in range(3):
        val = 0
        for j in range(8):
            val = (val << 1) | bits[bi * 8 + j]
        out[bi] = val
    frame = bytes(out)

    expected_crc = crc8_smbus(frame[:2])
    if frame[2] != expected_crc:
        raise ValueError(f"reply CRC8 mismatch: got 0x{frame[2]:02X}, expected 0x{expected_crc:02X}")

    return DecodedReply(
        frame=frame,
        turnaround_us=turnaround_us,
        max_pulse_err_pct=max_err * 100.0,
        edges_us=edges_us,
    )


@dataclass
class Vector:
    name: str
    segments: list[tuple[int, float]]
    t_end_us: float
    expect_reply: bytes | None
    post_idle_us: float = 220.0


def build_withheld_vectors() -> list[Vector]:
    """Extended 20-vector withheld suite (12 positive + 8 negative; originally 19 vectors,
    extended 2026-12-03 with both specified REQ adjacencies).

    Explicitly includes:
      - Back-to-back valid frames separated by EXACT 50.0 us LOW idle on REQ (pos_0x00 -> pos_0xFF)
      - 0.5 us idle glitch followed EXACTLY 30.0 us later by a valid frame (neg_idle_glitch -> pos_recovery_after_glitch_30us)
      - All 8 nominal payloads, +-6% rate jitter, all 8 fault classes, and post-fault recovery.
    """
    vecs: list[Vector] = []

    def add_pos(
        name: str,
        data: int,
        rate_scale: float = 1.0,
        post_idle_us: float = 220.0,
        trailing_idle_us: float = IDLE_US,
    ) -> None:
        req = bytes([0xA5, data, crc8_smbus([0xA5, data])])
        rep_d = data ^ 0xA5
        rep = bytes([0x5A, rep_d, crc8_smbus([0x5A, rep_d])])
        segs, t_end = encode_bmc8_segments(req, rate_scale=rate_scale, trailing_idle_us=trailing_idle_us)
        vecs.append(Vector(name, segs, t_end, rep, post_idle_us=post_idle_us))

    # 10 nominal/jitter positive vectors (pos_0x00 -> pos_0xFF uses exact 50.0 us total LOW on REQ!)
    for idx, data in enumerate((0x00, 0xFF, 0xAA, 0x55, 0x81, 0x7E, 0x3C, 0xC3)):
        if idx == 0:
            add_pos(f"pos_0x{data:02X}", data, trailing_idle_us=50.0, post_idle_us=0.0)
        else:
            add_pos(f"pos_0x{data:02X}", data, post_idle_us=220.0)
    add_pos("pos_jitter_minus6pct", 0x69, rate_scale=0.94)
    add_pos("pos_jitter_plus6pct", 0x96, rate_scale=1.06)

    # 8 negative vectors (+ immediate 30 us post-glitch recovery and final post-fault recovery)
    # 1. Wrong address (valid CRC)
    req_addr = bytes([0xA4, 0x33, crc8_smbus([0xA4, 0x33])])
    s, te = encode_bmc8_segments(req_addr)
    vecs.append(Vector("neg_wrong_addr", s, te, None, post_idle_us=120.0))

    # 2. Bad CRC (LSB flip)
    req_lsb = bytes([0xA5, 0x42, crc8_smbus([0xA5, 0x42]) ^ 0x01])
    s, te = encode_bmc8_segments(req_lsb)
    vecs.append(Vector("neg_crc_lsb_flip", s, te, None, post_idle_us=120.0))

    # 3. Bad CRC (MSB flip)
    req_msb = bytes([0xA5, 0x42, crc8_smbus([0xA5, 0x42]) ^ 0x80])
    s, te = encode_bmc8_segments(req_msb)
    vecs.append(Vector("neg_crc_msb_flip", s, te, None, post_idle_us=120.0))

    # 4. Truncated frame (12 bits only)
    req_tr = bytes([0xA5, 0x55, crc8_smbus([0xA5, 0x55])])
    s, te = encode_bmc8_segments(req_tr, truncate_bits=12)
    vecs.append(Vector("neg_truncated_12bits", s, te, None, post_idle_us=120.0))

    # 5. Missing sync violation (1.0 T instead of 1.5 T)
    s, te = encode_bmc8_segments(req_tr, sync_high_mult=1.0, sync_low_mult=1.0)
    vecs.append(Vector("neg_sync_1p0T", s, te, None, post_idle_us=120.0))

    # 6. Over-long sync violation (2.5 T instead of 1.5 T)
    s, te = encode_bmc8_segments(req_tr, sync_high_mult=2.5, sync_low_mult=2.5)
    vecs.append(Vector("neg_sync_2p5T", s, te, None, post_idle_us=120.0))

    # 7. Short idle glitch (0.5 us HIGH) followed EXACTLY 30.0 us later by a valid frame!
    vecs.append(Vector("neg_idle_glitch", [(1, 0.5)], 0.5, None, post_idle_us=30.0))
    add_pos("pos_recovery_after_glitch_30us", 0x3A, post_idle_us=220.0)

    # 8. Out-of-spec rate (2.0x too slow)
    s, te = encode_bmc8_segments(req_tr, rate_scale=2.0)
    vecs.append(Vector("neg_rate_2x_slow", s, te, None, post_idle_us=120.0))

    # Final post-fault recovery positive vector!
    add_pos("pos_recovery_after_all_faults", 0x5A, post_idle_us=220.0)

    return vecs


if __name__ == "__main__":
    # Self-check our encoder <-> decoder round-trip across all 10 positive vectors
    vecs = build_withheld_vectors()
    for v in vecs:
        if v.expect_reply is not None:
            segs, _ = encode_bmc8_segments(v.expect_reply)
            t = 20.0
            edges = []
            prev = 0
            for lvl, dur in segs:
                if lvl != prev:
                    edges.append((t, lvl))
                    prev = lvl
                t += dur
            dec = decode_bmc8_reply(edges, 0.0)
            assert dec.frame == v.expect_reply, (dec.frame, v.expect_reply)
    print(f"Oracle self-check OK: {len(vecs)} vectors ({sum(v.expect_reply is not None for v in vecs)} pos, {sum(v.expect_reply is None for v in vecs)} neg)")
