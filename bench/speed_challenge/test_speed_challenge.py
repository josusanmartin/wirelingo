"""Verification tests for the Wirelingo Frozen-Silicon Speed Challenge harness.

Checks:
1. Frozen-silicon SHA-256 hash-lock passes on all 18 tracked src/ files and rejects tamper.
2. Gate 3 artifact authentication rejects tampered netlists, wrong SDF corners, and bad PDK models.
3. Independent integrity verifiers catch single-bit flips across every lane (including
   all 3 lanes of the 400 Mbit/s 96-bit HW Fletcher-32x3 receiver, 12-bit/15-bit/5-bit CRC-32,
   and 0xBEEF-in-payload mii50_rx regression frames).
4. All 14 challengers (100 -> 200 -> 400 -> 600 -> 750 -> 1,000 Mbit/s) pass Gate 1 cleanly.
"""
import pathlib
import shutil
import sys

import pytest

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = CHALLENGE_DIR.parents[1]
for p in (str(CHALLENGE_DIR), str(REPO_ROOT / "tools")):
    if p not in sys.path:
        sys.path.insert(0, p)

import lock  # noqa: E402
from protocols import REGISTRY, tier2_200m, tier3_400m, tier4_600m, tier5_1g  # noqa: E402
from pe import host, rmii, sim  # noqa: E402


def test_frozen_silicon_hash_lock_passes():
    m = lock.verify_frozen_silicon()
    assert len(m["files"]) == 18
    assert m["clock_mhz"] == 50.0


def test_frozen_silicon_hash_lock_rejects_tamper(tmp_path):
    (tmp_path / "src").mkdir()
    m = lock.load_manifest()
    for rel in m["files"]:
        dst = tmp_path / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO_ROOT / rel, dst)
    # Exact copy passes
    lock.verify_frozen_silicon(tmp_path, label="clean-copy")
    # Flip 1 byte in src/pe_core.sv -> MUST raise RuntimeError
    p = tmp_path / "src/pe_core.sv"
    p.write_text(p.read_text() + "\n// tamper\n")
    with pytest.raises(RuntimeError, match="FROZEN SILICON HASH-LOCK VIOLATION"):
        lock.verify_frozen_silicon(tmp_path, label="tampered-copy")


def test_run_dir_lock_rejects_missing_src_and_gate3_auth_rejects_tamper(tmp_path):
    import json
    # Missing src/ directory MUST fail (never silently skipped!)
    with pytest.raises(RuntimeError, match="Missing required source directory"):
        lock.verify_run_dir_silicon(tmp_path)

    # Set up minimal synthetic release manifests + files for Gate 3 authentication test
    nl = tmp_path / "rel.nl.v"
    nl.write_text("module top; endmodule\n")
    sdf = tmp_path / "slow.sdf"
    sdf.write_text('(DELAYFILE\n (DATE "Dec 03 2026")\n (DESIGN "top")\n)\n')
    sdf_norm = b'(DELAYFILE\n (DATE "")\n (DESIGN "top")\n)\n'
    pdk_dir = tmp_path / "pdk"
    pdk_rel = "ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v"
    pdk_file = pdk_dir / pdk_rel
    pdk_file.parent.mkdir(parents=True)
    pdk_file.write_text("module io; endmodule\n")

    import hashlib

    exp_m = tmp_path / "expected.json"
    exp_m.write_text(json.dumps({"netlist_sha256": lock.sha256_file(nl)}))
    sdf_m = tmp_path / "sdf.json"
    sdf_m.write_text(json.dumps({
        "sdf_sha256_without_date": {
            "slow": hashlib.sha256(sdf_norm).hexdigest(),
            "typ": "0" * 64,
        }
    }))
    pdk_m = tmp_path / "pdk.json"
    pdk_m.write_text(json.dumps({"pdk_revision": "test", "sha256": {pdk_rel: lock.sha256_file(pdk_file)}}))

    # Clean inputs authenticate
    auth = lock.verify_gate3_artifacts(nl, sdf, "slow", pdk_dir,
                                       expected_manifest=exp_m, sdf_manifest=sdf_m, pdk_manifest=pdk_m)
    assert auth["netlist_sha256"] == lock.sha256_file(nl)
    assert auth["sdf_corner"] == "slow"

    # Wrong requested corner rejected
    with pytest.raises(RuntimeError, match="SDF CORNER MISMATCH"):
        lock.verify_gate3_artifacts(nl, sdf, "typ", pdk_dir,
                                    expected_manifest=exp_m, sdf_manifest=sdf_m, pdk_manifest=pdk_m)
    # Tampered netlist rejected
    nl_bad = tmp_path / "bad.nl.v"
    nl_bad.write_text("module top; wire x; endmodule\n")
    with pytest.raises(RuntimeError, match="NETLIST MISMATCH"):
        lock.verify_gate3_artifacts(nl_bad, sdf, "slow", pdk_dir,
                                    expected_manifest=exp_m, sdf_manifest=sdf_m, pdk_manifest=pdk_m)
    # Tampered PDK model rejected
    pdk_file.write_text("module io; wire x; endmodule\n")
    with pytest.raises(RuntimeError, match="PDK MODEL MISMATCH"):
        lock.verify_gate3_artifacts(nl, sdf, "slow", pdk_dir,
                                    expected_manifest=exp_m, sdf_manifest=sdf_m, pdk_manifest=pdk_m)


def test_mii50_rx_beef_in_payload_all_lengths_regression():
    """Astra regression: valid-FCS frames containing 0xBEEFxxxx & 0xA55A0001 across all N%4 lengths."""
    frames = tier2_200m._mii50_rx_frames()
    assert len(frames) == 8
    beef_frames = frames[4:]
    assert [len(f) for f in beef_frames] == [1518, 65, 64, 67]
    for f in beef_frames:
        assert rmii.fcs_ok(f)
        # Confirm upper 16 bits of word 0 actually contain 0xBEEF
        w0 = int.from_bytes(f[0:4], "little")
        assert (w0 >> 16) == 0xBEEF
    res = tier2_200m.run_mii50_rx_model()
    assert res["verified_frames"] == 8
    assert res["verified_bytes"] == sum(len(f) for f in frames)
    assert 150.0 < res["sustained_host_mbps"] < 200.0  # true elapsed goodput < 200M quad peak


@pytest.mark.parametrize("lane_byte_idx", [0, 1, 2, 3, 4, 5, 777, 1505, 1517])
def test_rx400_fletcher_catches_single_bit_flip_in_every_lane(lane_byte_idx):
    """Prove the 400 Mbit/s 96-bit HW Fletcher-32x3 catches a 1-bit flip in ANY lane or trailer."""
    p0 = tier3_400m._asm_local("rx400_lane0.pasm")
    p1 = tier3_400m._asm_local("rx400_lane1.pasm")
    p2 = tier3_400m._asm_local("rx400_lane2.pasm")
    good = tier3_400m.build_fletcher3x_frame(1518, metric=2000, frame_type=0x88B5, seq=1, seed=99)
    bad = bytearray(good)
    bad[lane_byte_idx] ^= 0x01

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    for a, d in (
        host.load_program(0, p0, profile=tier3_400m.MODEL_PROFILE)
        + host.load_program(1, p1, profile=tier3_400m.MODEL_PROFILE)
        + host.load_program(2, p2, profile=tier3_400m.MODEL_PROFILE)
        + host.pin_owner_writes({8: 0, 9: 0, 10: 2}, profile=tier3_400m.MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=tier3_400m.FIFO2, wdata=1000)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    phy = tier3_400m.BytePhyRx()
    phy.idle(12)
    phy.frame(good, lead=4)
    phy.idle(32)
    phy.frame(bytes(bad), lead=4)
    phy.idle(32)
    for b, dv in phy.pins:
        chip.step(dv, b)

    summary = list(chip.cores[0].rxf)
    assert len(summary) == 2
    assert (summary[0] & 0xFFFF) == 0x0001, f"clean frame failed: 0x{summary[0]:08X}"
    assert (summary[1] & 0xF000) == 0xE000, f"1-bit flip at byte {lane_byte_idx} missed: 0x{summary[1]:08X}"


def test_tx600_12bit_crc_catches_single_bit_flip():
    frame = tier4_600m.make_12b_frame(seq=7, payload_len=164, seed=55)
    beats = tier4_600m.bytes_to_12b_beats(frame)
    # Clean decode succeeds
    sink = tier4_600m.Tx600Sink()
    for b in beats:
        sink.sample(b & 0xFF, 0xFF, ((b >> 8) & 0xF) | 0x10)
    sink.sample(0, 0xFF, 0)
    assert sink.decode_frames()[0][1] == frame

    # Flip 1 bit in beat 60 -> CRC-32 verifier MUST fail!
    beats[60] ^= 0x040
    sink2 = tier4_600m.Tx600Sink()
    for b in beats:
        sink2.sample(b & 0xFF, 0xFF, ((b >> 8) & 0xF) | 0x10)
    sink2.sample(0, 0xFF, 0)
    with pytest.raises(AssertionError, match="CRC-32 mismatch"):
        sink2.decode_frames()


def test_tx750_15bit_and_rx250_5bit_crc_catches_single_bit_flip():
    # 15-bit in-band TX negative bit-flip test
    pay = tier5_1g.make_15b_payload_bytes(seq=3, seed=77)
    beats = tier5_1g.PRE15 + tier5_1g.bytes_to_15b_beats(pay)
    sink = tier5_1g.Tx750Sink()
    for b in beats:
        sink.sample(b & 0xFF, 0xFF, (b >> 8) & 0x7F)
    sink.sample(0, 0xFF, 0)
    assert sink.decode_frames()[0][2] == pay

    beats_bad = list(beats)
    beats_bad[30] ^= 0x0400  # flip 1 bit in uo[2] lane!
    sink_bad = tier5_1g.Tx750Sink()
    for b in beats_bad:
        sink_bad.sample(b & 0xFF, 0xFF, (b >> 8) & 0x7F)
    sink_bad.sample(0, 0xFF, 0)
    with pytest.raises(AssertionError, match="CRC-32 mismatch"):
        sink_bad.decode_frames()

    # 5-bit in-band RX negative bit-flip test (must fail IEEE CRC-32 FCS verification!)
    rxf = tier5_1g.make_5b_rx_frame(seq=5, seed=88)
    assert rmii.fcs_ok(rxf)
    rbeats = tier5_1g.bytes_to_5b_beats(rxf)
    words = [sum(rbeats[6 * w + j] << (2 + 5 * j) for j in range(6)) for w in range(8)]
    assert tier5_1g.unpack_rx5_words(words) == rxf
    words[3] ^= 1 << 12
    corrupted = tier5_1g.unpack_rx5_words(words)
    assert corrupted != rxf
    assert not rmii.fcs_ok(corrupted), "single-bit flip in 5-bit RX frame must fail IEEE CRC-32 FCS"


def test_tx750_rejects_undriven_zero_beats():
    """Negative control: disabling uio_oe on zero-valued active beats must fail decode_frames()."""
    f_zero = tier5_1g.make_15b_payload_bytes(seq=2, seed=112, fill=0)
    w0, w1 = tier5_1g.pack_15b_frame(f_zero)
    beats = []
    for wi in range(16):
        lo, hi = w0[wi], w1[wi]
        for b in range(4):
            beats.append(((lo >> (8 * b)) & 0xFF) | (((hi >> (7 * b)) & 0x7F) << 8))
    assert len(beats) == 64
    sink = tier5_1g.Tx750Sink()
    undriven = 0
    for idx, b in enumerate(beats):
        oe = 0xFF
        # Disable uio_oe on zero-valued payload beats (matches Astra's negative control!)
        if idx >= 8 and b == 0 and undriven < 50:
            oe = 0x00
            undriven += 1
        sink.sample(b & 0xFF, oe, (b >> 8) & 0x7F)
    sink.sample(0, 0xFF, 0)
    assert undriven >= 40, f"expected >=40 zero-valued active beats, got {undriven}"
    with pytest.raises(AssertionError, match="uio\\[7:0\\] undriven on active frame beat"):
        sink.decode_frames()


def test_gate3_cache_detects_tampered_annotate_sdf(tmp_path):
    """Gate 3 cache validation must reject a modified cached annotate.sdf."""
    import bench_speed as bs
    vvp = tmp_path / "sim.vvp"
    nl = tmp_path / "netlist.v"
    sdf = tmp_path / "annotate.sdf"
    stamp = tmp_path / "stamp.txt"
    vvp.write_bytes(b"vvp-bytes")
    nl.write_bytes(b"module top; endmodule\n")
    sdf.write_bytes(b"(DELAYFILE (CELL (CELLTYPE \"a\")))\n")
    key = "test_cache_key"
    stamp.write_text("\n".join([
        key,
        bs.sha256_file(vvp),
        bs.sha256_file(nl),
        bs.sha256_file(sdf),
    ]) + "\n")
    assert bs._gate3_cache_valid(stamp, key, vvp, nl, sdf)
    sdf.write_bytes(b"(DELAYFILE)\n")  # gut cached annotate.sdf
    assert not bs._gate3_cache_valid(stamp, key, vvp, nl, sdf)


@pytest.mark.parametrize("cid", list(REGISTRY.keys()))
def test_all_challengers_gate1(cid):
    res = REGISTRY[cid]["run_model"]()
    assert res["id"] == cid
    assert res["wire_mbps"] >= 100.0
    assert res["verified_bytes"] > 0 and res["verified_frames"] > 0
