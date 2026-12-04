"""Shared adversarial test suite, UART encoder, strict SPI Mode 0 decoder,
causal scoreboard attribution, and PDK provenance helpers for the
Autonomous 3-Core Wire-Speed Protocol Firewall & Translator.
"""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re

CLK_HZ = 50_000_000.0
BIT_US = 1.0          # 1.000 Mbit/s UART 8N1 (50 clocks/bit at 50 MHz)
SYNC_BYTE = 0xA5


def crc8_smbus(data: bytes | list[int]) -> int:
    """CRC-8/SMBUS: poly=0x07, init=0x00, MSB-first, xorout=0x00."""
    crc = 0x00
    for b in data:
        crc ^= b & 0xFF
        for _ in range(8):
            if crc & 0x80:
                crc = ((crc << 1) ^ 0x07) & 0xFF
            else:
                crc = (crc << 1) & 0xFF
    return crc


def make_packet(addr: int, data: int, *, sync: int = SYNC_BYTE, crc_xor: int = 0) -> bytes:
    """Build a 4-byte ingress packet [SYNC, ADDR, DATA, CRC8 ^ crc_xor]."""
    hdr = bytes([sync & 0xFF, addr & 0xFF, data & 0xFF])
    return hdr + bytes([(crc8_smbus(hdr) ^ crc_xor) & 0xFF])


def expected_egress(addr: int, data: int) -> bytes:
    """Expected 24-bit SPI egress frame [TAG_ADDR, DATA, CRC8([TAG_ADDR, DATA])]."""
    tag_addr = 0x80 | (addr & 0x0F)
    body = bytes([tag_addr, data & 0xFF])
    return body + bytes([crc8_smbus(body)])


def encode_uart_segments(
    raw_bytes: bytes,
    *,
    bit_us: float = BIT_US,
    inter_byte_idle_us: float = 0.0,
    bad_stop_byte_idx: int | None = None,
) -> tuple[list[tuple[int, float]], float, float]:
    """Encode bytes as 8N1 UART (level, duration_us) segments, starting from idle HIGH.

    If `bad_stop_byte_idx` is set, that byte's stop bit is driven LOW (0) instead of HIGH (1)
    to inject a deterministic UART framing error.

    Returns (segments, stop_center_us, end_of_frame_us), where stop_center_us is
    the center of the final byte's stop bit (9.5 T_bit of the last byte) and
    end_of_frame_us is the end of the final byte's stop bit (10.0 T_bit).
    """
    segs: list[tuple[int, float]] = []
    t = 0.0
    last_byte_start = 0.0
    for idx, b in enumerate(raw_bytes):
        if idx > 0 and inter_byte_idle_us > 0.0:
            segs.append((1, inter_byte_idle_us))
            t += inter_byte_idle_us
        last_byte_start = t
        segs.append((0, bit_us))          # start bit
        t += bit_us
        for bit_i in range(8):            # data bits LSB-first
            segs.append(((b >> bit_i) & 1, bit_us))
            t += bit_us
        stop_lvl = 0 if (bad_stop_byte_idx is not None and idx == bad_stop_byte_idx) else 1
        segs.append((stop_lvl, bit_us))   # stop bit
        t += bit_us
    stop_center_us = last_byte_start + 9.5 * bit_us
    return segs, stop_center_us, t


@dataclass(frozen=True)
class BridgeVector:
    name: str
    kind: str                     # "allow", "bad_crc", "bad_stop", "fw_block", "bad_sync", "truncated"
    raw_bytes: bytes
    expect_spi: bytes | None      # expected 3-byte SPI egress frame, or None
    expect_fw_drop: bool          # expect FW_DROP pulse on uo[3]
    expect_crc_err: bool          # expect CRC_ERR pulse on uo[4]
    post_idle_us: float = 16.0    # idle HIGH after frame (SPI txn takes 9.9 us; wait >= 12 us)
    bad_stop_byte_idx: int | None = None


def build_adversarial_vectors() -> list[BridgeVector]:
    """17-frame adversarial back-to-back test suite covering all 3 cores and fault classes,
    including a malformed stop-bit frame with recovery and a zero-gap allowed -> rejected boundary."""
    return [
        # 1-3: Valid allowed frames spanning allowlist boundaries (0x10..0x1F) and extreme data
        BridgeVector(
            name="allow_0x10_zero",
            kind="allow",
            raw_bytes=make_packet(0x10, 0x00),
            expect_spi=expected_egress(0x10, 0x00),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        BridgeVector(
            name="allow_0x1F_ff",
            kind="allow",
            raw_bytes=make_packet(0x1F, 0xFF),
            expect_spi=expected_egress(0x1F, 0xFF),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        BridgeVector(
            name="allow_0x15_a5",
            kind="allow",
            raw_bytes=make_packet(0x15, 0xA5),
            expect_spi=expected_egress(0x15, 0xA5),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        # 4: Corrupted CRC-8 (LSB flip) -> strictly dropped, zero SPI, CRC_ERR pulse
        BridgeVector(
            name="drop_bad_crc_lsb",
            kind="bad_crc",
            raw_bytes=make_packet(0x12, 0x55, crc_xor=0x01),
            expect_spi=None,
            expect_fw_drop=False,
            expect_crc_err=True,
            post_idle_us=0.0,  # immediate 0-gap recovery check on next vector!
        ),
        # 5: Immediate 0-gap recovery right after bad-CRC frame!
        BridgeVector(
            name="allow_recovery_after_crc",
            kind="allow",
            raw_bytes=make_packet(0x12, 0x55),
            expect_spi=expected_egress(0x12, 0x55),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        # 6-8: Valid CRC-8 but unauthorized addresses -> Core 1 firewall blocks, zero SPI, FW_DROP pulse
        BridgeVector(
            name="drop_fw_blocked_0x99",
            kind="fw_block",
            raw_bytes=make_packet(0x99, 0xDE),
            expect_spi=None,
            expect_fw_drop=True,
            expect_crc_err=False,
        ),
        BridgeVector(
            name="drop_fw_boundary_0x0F",
            kind="fw_block",
            raw_bytes=make_packet(0x0F, 0x42),
            expect_spi=None,
            expect_fw_drop=True,
            expect_crc_err=False,
        ),
        BridgeVector(
            name="drop_fw_boundary_0x20",
            kind="fw_block",
            raw_bytes=make_packet(0x20, 0x42),
            expect_spi=None,
            expect_fw_drop=True,
            expect_crc_err=False,
        ),
        # 9: Immediate recovery after 3 consecutive firewall drops
        BridgeVector(
            name="allow_recovery_after_fw",
            kind="allow",
            raw_bytes=make_packet(0x1A, 0x3C),
            expect_spi=expected_egress(0x1A, 0x3C),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        # 10: Bad-SYNC noise burst (no 0xA5 byte) -> silently ignored, zero SPI, zero audit pulses
        BridgeVector(
            name="drop_bad_sync_noise",
            kind="bad_sync",
            raw_bytes=bytes([0x5A, 0x00, 0xFF, 0x13]),
            expect_spi=None,
            expect_fw_drop=False,
            expect_crc_err=False,
            post_idle_us=0.0,  # immediate 0-gap valid frame right after noise!
        ),
        # 11: Immediate 0-gap resync & forward after bad-SYNC noise
        BridgeVector(
            name="allow_after_noise",
            kind="allow",
            raw_bytes=make_packet(0x17, 0xC3),
            expect_spi=expected_egress(0x17, 0xC3),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
        # 12: Corrupted CRC-8 (MSB flip)
        BridgeVector(
            name="drop_bad_crc_msb",
            kind="bad_crc",
            raw_bytes=make_packet(0x1E, 0x7E, crc_xor=0x80),
            expect_spi=None,
            expect_fw_drop=False,
            expect_crc_err=True,
        ),
        # 13: Truncated 2-byte frame followed by idle (> 4 us inter-byte timeout) -> aborted cleanly
        BridgeVector(
            name="drop_truncated_2bytes",
            kind="truncated",
            raw_bytes=bytes([SYNC_BYTE, 0x13]),
            expect_spi=None,
            expect_fw_drop=False,
            expect_crc_err=True,
            post_idle_us=12.0,
        ),
        # 14: Malformed stop bit (low stop bit on byte 3) -> single CRC_ERR pulse, zero SPI, clean recovery
        BridgeVector(
            name="drop_bad_stop_bit",
            kind="bad_stop",
            raw_bytes=make_packet(0x14, 0x6B),
            expect_spi=None,
            expect_fw_drop=False,
            expect_crc_err=True,
            post_idle_us=12.0,
            bad_stop_byte_idx=3,
        ),
        # 15: Clean recovery after malformed stop bit, with ZERO post-idle immediately before a rejected frame!
        BridgeVector(
            name="allow_zero_gap_before_fw_drop",
            kind="allow",
            raw_bytes=make_packet(0x18, 0x71),
            expect_spi=expected_egress(0x18, 0x71),
            expect_fw_drop=False,
            expect_crc_err=False,
            post_idle_us=0.0,
        ),
        # 16: Zero-gap firewall-blocked frame immediately following an allowed frame
        BridgeVector(
            name="drop_fw_zero_gap_after_allow",
            kind="fw_block",
            raw_bytes=make_packet(0x33, 0xAB),
            expect_spi=None,
            expect_fw_drop=True,
            expect_crc_err=False,
        ),
        # 17: Final clean recovery
        BridgeVector(
            name="allow_final_recovery",
            kind="allow",
            raw_bytes=make_packet(0x1B, 0x96),
            expect_spi=expected_egress(0x1B, 0x96),
            expect_fw_drop=False,
            expect_crc_err=False,
        ),
    ]


def decode_spi_transactions(events_ps: list[tuple[int, int]]) -> list[dict]:
    """Decode SPI Mode 0 transactions from (time_ps, uo_out_low5) transitions.

    Pin assignments on uo[4:0]:
      bit 0 (uo0): CS_n (active LOW)
      bit 1 (uo1): SCK  (CPOL=0, CPHA=0)
      bit 2 (uo2): MOSI (sampled on rising SCK)
      bit 3 (uo3): FW_DROP
      bit 4 (uo4): CRC_ERR

    Checks SPI Mode 0 invariants and measures exact timing margins in ns:
      - SCK idles LOW while CS_n is HIGH
      - CS_n setup (CS_n fall -> first SCK rise)
      - CS_n hold  (last SCK fall -> CS_n rise)
      - SCK high & low half-period min/max and frequency
      - MOSI setup before every SCK rising edge
      - MOSI hold after every SCK rising edge
    """
    txns: list[dict] = []
    prev_t = 0
    prev_v = 0x01  # CS_n=1, SCK=0, MOSI=0
    active: dict | None = None
    last_mosi_change_ps = 0

    for t_ps, val in events_ps:
        cs = (val >> 0) & 1
        sck = (val >> 1) & 1
        mosi = (val >> 2) & 1
        p_cs = (prev_v >> 0) & 1
        p_sck = (prev_v >> 1) & 1
        p_mosi = (prev_v >> 2) & 1

        if mosi != p_mosi:
            # Check hold margin after the most recent rising SCK edge
            if active is not None and active["sck_rises"]:
                hold_ns = (t_ps - active["sck_rises"][-1]) / 1000.0
                active["mosi_hold_min_ns"] = min(active["mosi_hold_min_ns"], hold_ns)
            last_mosi_change_ps = t_ps

        if p_cs == 1 and cs == 0:
            assert sck == 0, f"SPI Mode 0 violation: SCK=1 at CS_n falling edge t={t_ps} ps"
            active = {
                "cs_fall_ps": t_ps,
                "cs_rise_ps": None,
                "bits": [],
                "sck_rises": [],
                "sck_falls": [],
                "mosi_setup_min_ns": float("inf"),
                "mosi_hold_min_ns": float("inf"),
            }
        elif p_cs == 0 and cs == 1:
            assert active is not None
            assert sck == 0, f"SPI Mode 0 violation: SCK=1 at CS_n rising edge t={t_ps} ps"
            active["cs_rise_ps"] = t_ps
            # Final bit hold is at least until CS_n rise if MOSI did not change earlier
            if active["sck_rises"]:
                hold_ns = (t_ps - active["sck_rises"][-1]) / 1000.0
                active["mosi_hold_min_ns"] = min(active["mosi_hold_min_ns"], hold_ns)
            txns.append(_finalize_txn(active))
            active = None
        elif cs == 1:
            assert sck == 0, f"SPI Mode 0 violation: SCK toggled while CS_n=1 at t={t_ps} ps"

        if active is not None:
            if p_sck == 0 and sck == 1:
                # Rising SCK: sample MOSI (must have been stable BEFORE this edge!)
                # If MOSI changed in the exact same timestamp, setup would be 0.
                setup_ns = (t_ps - last_mosi_change_ps) / 1000.0
                active["mosi_setup_min_ns"] = min(active["mosi_setup_min_ns"], setup_ns)
                active["bits"].append(mosi)
                active["sck_rises"].append(t_ps)
            elif p_sck == 1 and sck == 0:
                active["sck_falls"].append(t_ps)

        prev_t = t_ps
        prev_v = val

    assert active is None, "SPI transaction left CS_n asserted at end of simulation"
    return txns


def _finalize_txn(a: dict) -> dict:
    bits = a["bits"]
    assert len(bits) % 8 == 0 and len(bits) > 0, f"Non-byte SPI bit count: {len(bits)}"
    data = bytearray()
    for i in range(0, len(bits), 8):
        v = 0
        for b in bits[i : i + 8]:
            v = (v << 1) | b
        data.append(v)

    rises = a["sck_rises"]
    falls = a["sck_falls"]
    assert len(rises) == len(falls) == len(bits)
    highs_ns = [(f - r) / 1000.0 for r, f in zip(rises, falls)]
    lows_ns = [(rises[i + 1] - falls[i]) / 1000.0 for i in range(len(falls) - 1)]
    periods_ns = [(rises[i + 1] - rises[i]) / 1000.0 for i in range(len(rises) - 1)]

    return {
        "bytes": bytes(data),
        "hex": bytes(data).hex(),
        "nbits": len(bits),
        "cs_fall_ps": a["cs_fall_ps"],
        "cs_rise_ps": a["cs_rise_ps"],
        "first_sck_rise_ps": rises[0],
        "cs_setup_ns": round((rises[0] - a["cs_fall_ps"]) / 1000.0, 3),
        "cs_hold_ns": round((a["cs_rise_ps"] - falls[-1]) / 1000.0, 3),
        "sck_high_min_ns": round(min(highs_ns), 3),
        "sck_high_max_ns": round(max(highs_ns), 3),
        "sck_low_min_ns": round(min(lows_ns), 3),
        "sck_low_max_ns": round(max(lows_ns), 3),
        "sck_period_min_ns": round(min(periods_ns), 3),
        "sck_period_max_ns": round(max(periods_ns), 3),
        "sck_freq_mhz": round(1000.0 / (sum(periods_ns) / len(periods_ns)), 4),
        "mosi_setup_min_ns": round(a["mosi_setup_min_ns"], 3),
        "mosi_hold_min_ns": round(a["mosi_hold_min_ns"], 3),
    }


def extract_pulses(events_ps: list[tuple[int, int]], bit_idx: int) -> list[tuple[int, int]]:
    """Return list of (rise_ps, width_ps) for every HIGH pulse on uo[bit_idx]."""
    pulses: list[tuple[int, int]] = []
    prev = 0
    rise_ps = None
    for t_ps, val in events_ps:
        cur = (val >> bit_idx) & 1
        if prev == 0 and cur == 1:
            rise_ps = t_ps
        elif prev == 1 and cur == 0 and rise_ps is not None:
            pulses.append((rise_ps, t_ps - rise_ps))
            rise_ps = None
        prev = cur
    assert rise_ps is None, f"Audit pulse bit {bit_idx} left HIGH at end of simulation"
    return pulses


def score_bridge_run(
    windows: list[tuple[BridgeVector, int, int, int, int]],
    txns: list[dict],
    fw_drops: list[tuple[int, int]],
    crc_errs: list[tuple[int, int]],
) -> tuple[list[dict], list[float], list[float], int, int]:
    """Causally attribute egress SPI frames and audit pulses to completed ingress frames.

    Unlike naive time-window filtering on [t_start_ps, t_end_ps), associating egress
    transactions with the completed allowed ingress frame that triggered them handles
    zero-gap back-to-back allowed -> rejected boundaries accurately without misattributing
    the preceding allowed frame's ~0.275 us post-EOF CS_n falling edge to the next frame.
    """
    allow_indices = [i for i, w in enumerate(windows) if w[0].expect_spi is not None]
    assert len(txns) == len(allow_indices), (
        f"Expected {len(allow_indices)} SPI txns, got {len(txns)}: {txns}"
    )

    # 1. Causally match every egress SPI transaction to its source completed allowed frame.
    txn_by_win: dict[int, tuple[int, dict, float, float]] = {}
    attributed_txns: set[int] = set()
    for tidx, win_idx in enumerate(allow_indices):
        v, _t_start, t_stop_ps, t_eof_ps, _t_end = windows[win_idx]
        txn = txns[tidx]
        assert txn["bytes"] == v.expect_spi, (
            f"ALLOW FAIL {v.name}: got {txn['hex']} want {v.expect_spi.hex()}"
        )
        assert txn["nbits"] == 24
        assert crc8_smbus(txn["bytes"][:2]) == txn["bytes"][2]
        assert 395.0 <= txn["sck_period_min_ns"] and txn["sck_period_max_ns"] <= 405.0, (
            f"{v.name}: SPI SCK period {txn['sck_period_min_ns']}..{txn['sck_period_max_ns']} ns outside 400.0 +/- 5.0 ns"
        )
        assert 2.45 <= txn["sck_freq_mhz"] <= 2.55, (
            f"{v.name}: SPI SCK freq {txn['sck_freq_mhz']} MHz outside 2.50 +/- 0.05 MHz"
        )
        assert txn["sck_high_min_ns"] >= 195.0 and txn["sck_low_min_ns"] >= 195.0, (
            f"{v.name}: SPI SCK H/L {txn['sck_high_min_ns']}/{txn['sck_low_min_ns']} ns < 195 ns"
        )
        l_stop = (txn["cs_fall_ps"] - t_stop_ps) / 1_000_000.0
        l_eof = (txn["cs_fall_ps"] - t_eof_ps) / 1_000_000.0
        assert 0.0 < l_stop < 1.0, (
            f"{v.name}: end-of-packet latency from stop-bit center {l_stop:.4f} us out of (0, 1.0) us"
        )
        assert 0.0 < l_eof < 0.6, (
            f"{v.name}: end-of-packet latency from EOF {l_eof:.4f} us out of (0, 0.6) us"
        )
        txn_by_win[win_idx] = (tidx, txn, l_stop, l_eof)
        attributed_txns.add(tidx)

    assert len(attributed_txns) == len(txns), "Unattributed SPI transaction detected!"

    # 2. Causally attribute FW_DROP and CRC_ERR pulses to completed frames (each pulse used once).
    used_fw: set[int] = set()
    used_crc: set[int] = set()
    results: list[dict] = []
    lat_stop_us: list[float] = []
    lat_eof_us: list[float] = []
    allow_pass = drop_pass = 0

    for idx, (v, t_start_ps, t_stop_ps, t_eof_ps, t_end_ps) in enumerate(windows):
        # Audit pulse causal window relative to THIS frame's completion
        pulse_lo = t_stop_ps - 100_000
        pulse_hi = t_eof_ps + (8_000_000 if v.kind == "truncated" else 1_500_000)

        win_fw_ids = [
            j for j, p in enumerate(fw_drops)
            if j not in used_fw and pulse_lo <= p[0] < pulse_hi
        ]
        win_crc_ids = [
            j for j, p in enumerate(crc_errs)
            if j not in used_crc and pulse_lo <= p[0] < pulse_hi
        ]
        assert len(win_fw_ids) == (1 if v.expect_fw_drop else 0), (
            f"{v.name}: expected {int(v.expect_fw_drop)} FW_DROP pulse(s), got {[fw_drops[j] for j in win_fw_ids]}"
        )
        assert len(win_crc_ids) == (1 if v.expect_crc_err else 0), (
            f"{v.name}: expected {int(v.expect_crc_err)} CRC_ERR pulse(s), got {[crc_errs[j] for j in win_crc_ids]}"
        )
        used_fw.update(win_fw_ids)
        used_crc.update(win_crc_ids)

        if v.expect_spi is None:
            # Verify zero unattributed SPI transactions AND no transaction triggered by this frame's completion
            stray = [
                t for j, t in enumerate(txns)
                if (j not in attributed_txns) or (t_stop_ps <= t["cs_fall_ps"] < t_eof_ps + 1_500_000)
            ]
            assert not stray, f"DROP FAIL {v.name}: unexpected SPI txn {stray}"
            drop_pass += 1
            results.append({
                "name": v.name,
                "kind": v.kind,
                "pass": True,
                "ingress_hex": v.raw_bytes.hex(),
                "spi_txns": 0,
                "fw_drop_pulse_ns": round(fw_drops[win_fw_ids[0]][1] / 1000.0, 2) if win_fw_ids else 0.0,
                "crc_err_pulse_ns": round(crc_errs[win_crc_ids[0]][1] / 1000.0, 2) if win_crc_ids else 0.0,
            })
        else:
            _, txn, l_stop, l_eof = txn_by_win[idx]
            lat_stop_us.append(l_stop)
            lat_eof_us.append(l_eof)
            allow_pass += 1
            results.append({
                "name": v.name,
                "kind": v.kind,
                "pass": True,
                "ingress_hex": v.raw_bytes.hex(),
                "egress_spi_hex": txn["hex"],
                "forwarding_from_stop_center_us": round(l_stop, 4),
                "forwarding_from_stop_center_clks": round(l_stop * 50.0, 2),
                "forwarding_from_eof_us": round(l_eof, 4),
                "sck_freq_mhz": txn["sck_freq_mhz"],
                "mosi_setup_min_ns": txn["mosi_setup_min_ns"],
                "mosi_hold_min_ns": txn["mosi_hold_min_ns"],
                "cs_setup_ns": txn["cs_setup_ns"],
                "cs_hold_ns": txn["cs_hold_ns"],
            })

    assert len(used_fw) == len(fw_drops), f"Unattributed FW_DROP pulses: {len(fw_drops) - len(used_fw)}"
    assert len(used_crc) == len(crc_errs), f"Unattributed CRC_ERR pulses: {len(crc_errs) - len(used_crc)}"
    return results, lat_stop_us, lat_eof_us, allow_pass, drop_pass


def collect_pdk_provenance(
    repo_root: Path,
    pdk_root: str | Path | None,
    raw_nl: str | Path | None = None,
    raw_sdf: str | Path | None = None,
) -> dict:
    """Authenticate the 5 official IHP PDK models against docs/judge/pdk-models.json
    and compute raw netlist / date-zeroed SDF SHA-256 digests with zero local paths."""
    prov: dict = {}
    if pdk_root:
        manifest_path = repo_root / "docs" / "judge" / "pdk-models.json"
        manifest = json.loads(manifest_path.read_text())
        pdk_dir = Path(pdk_root)
        digests: dict[str, str] = {}
        for rel_path, expected_sha in manifest["sha256"].items():
            model_file = pdk_dir / rel_path
            if not model_file.is_file():
                raise FileNotFoundError(f"Missing PDK model: {rel_path}")
            actual_sha = hashlib.sha256(model_file.read_bytes()).hexdigest()
            if actual_sha != expected_sha:
                raise ValueError(
                    f"PDK model digest mismatch for {rel_path}: "
                    f"got {actual_sha}, expected {expected_sha} "
                    f"(official revision {manifest['pdk_revision']})"
                )
            digests[rel_path] = actual_sha
        prov["pdk_revision"] = manifest["pdk_revision"]
        prov["pdk_models_sha256"] = digests
    if raw_nl:
        prov["netlist_sha256"] = hashlib.sha256(Path(raw_nl).read_bytes()).hexdigest()
    if raw_sdf:
        raw_bytes = Path(raw_sdf).read_bytes()
        normalized, dates = re.subn(rb'(?m)^ \(DATE "[^"\r\n]*"\)$', b' (DATE "")', raw_bytes)
        if dates != 1:
            raise ValueError(f"Expected 1 OpenSTA DATE record in SDF, found {dates}")
        prov["sdf_date_zeroed_sha256"] = hashlib.sha256(normalized).hexdigest()
    return prov
