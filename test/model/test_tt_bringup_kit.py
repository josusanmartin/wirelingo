"""Verification & fault-injection suite for tools/micropython/tt_bringup_kit.py.

Exercises probe(), all 6 stages of bist(), all 4 load_preset() smoke protocols,
human-readable report formatting, and fault injection (bad chip ID, SRAM single-bit
flips in both Pass A and Pass B, hardware CRC-32 mismatch, stuck virtual pin, and
Quad-SPI failure) against the real 3-core PKG3 Wirelingo cycle model (pe.sim.Chip).
"""
import pathlib
import sys
import zlib
import pytest

from pe import host, profile, sim
from pe.modelhost import ModelHost

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "micropython"))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import protoemu  # noqa: E402
import tt_bringup_kit as kit  # noqa: E402
from test_micropython_driver import FakeTT  # noqa: E402


class QuadSimTransport:
    """Simulated Quad-SPI host transport backed by ModelHost, enforcing
    HOSTCFG.QUAD_EN == 1 before accepting quad commands (0x42/0x43/0x4A/0x4B),
    matching src/pe_hostport.sv (docs/isa.md §6.1).
    """

    def __init__(self, mh: ModelHost, *, break_quad_en: bool = False):
        self.mh = mh
        self.quad_mode = False
        self.break_quad_en = break_quad_en
        self.quad_ops = 0

    def enable_quad(self):
        # 1-bit write to HOSTCFG.QUAD_EN = 1
        if not self.break_quad_en:
            self.mh.write(sim.A_HOSTCFG, 1)
        self.quad_mode = True
        self.mh.step(8)

    def disable_quad(self):
        self.quad_mode = False
        self.mh.step(8)

    def _require_quad_if_active(self):
        if self.quad_mode:
            self.quad_ops += 1
            if not (self.mh.chip.hostcfg & 1):
                return False
        return True

    def write(self, addr, words, fixed=False):
        if isinstance(words, int):
            words = [words]
        if not self._require_quad_if_active():
            # Hardware ignores quad commands while HOSTCFG.QUAD_EN == 0
            self.mh.step(8)
            return
        cur = addr
        for w in words:
            self.mh.write(cur, w & 0xFFFFFFFF)
            self.mh.step(4)
            if not fixed:
                cur += 1

    def read(self, addr, n=1, fixed=False):
        if not self._require_quad_if_active():
            self.mh.step(8)
            return 0 if n == 1 else [0] * n
        out = []
        cur = addr
        for _ in range(n):
            val = self.mh.snap(cur)
            self.mh.commit(cur)
            self.mh.step(4)
            out.append(val)
            if not fixed:
                cur += 1
        return out[0] if n == 1 else out

    def xfer(self, data, nread=0):
        raise NotImplementedError("QuadSimTransport uses read/write directly")


def make_pkg3_pe(*, fast_bus: bool = False):
    """Create a 3-core 8x4 release-geometry (0x50453303) ProtoEmu over FakeTT.

    When fast_bus=True, attaches a direct ModelHost bus transport so multi-test
    fault-injection suites run in seconds while still executing on real pe.sim.Chip.
    """
    mh = ModelHost(
        ncores=profile.PKG3.ncores,
        nbanks=profile.PKG3.nbanks,
        bank_words=profile.PKG3.bank_words,
        fifo_depth=profile.PKG3.fifo_depth,
    )
    tt = FakeTT(mh)
    pe = protoemu.ProtoEmu(tt)
    if fast_bus:
        pe.transport = QuadSimTransport(mh)
    return mh, tt, pe


# ------------------------------------------------------------------ probe()

def test_probe_healthy_3core_and_resets_dirty_state():
    mh, _, pe = make_pkg3_pe()
    # Dirty the chip state before probe()
    mh.write(sim.A_FSET, 0xFF)
    mh.write(sim.A_POUT, 0x00001F00)
    mh.write(sim.A_POE, 0xFF)

    info = kit.probe(pe)
    assert info["ok"] is True
    assert info["chip_id"] == 0x50453303
    assert info["ncores"] == 3
    assert info["nbanks"] == 3
    assert info["version"] == 3
    assert pe.ncores == 3 and pe.nbanks == 3
    # Verify clean reset state
    assert pe.read(protoemu.A_FSET) & 0xFF == 0
    assert pe.read(protoemu.A_POUT) == 0
    assert pe.read(protoemu.A_POE) == 0
    assert pe.read(protoemu.A_CTRL) & 0xF == 0


def test_probe_rejects_bad_and_wrong_chip_id():
    _, _, pe = make_pkg3_pe()
    orig_read = pe.read

    for bad_id in (0x00000000, 0xFFFFFFFF, 0xDEADBEEF, 0x50450002):
        pe.read = lambda addr, n=1, fixed=False, v=bad_id: (
            v if addr == protoemu.A_ID else orig_read(addr, n, fixed)
        )
        info = kit.probe(pe)
        assert info["ok"] is False
        assert info["chip_id"] == bad_id
        assert info["error"]

    # Unknown ID with expected_id=None must format cleanly without raising TypeError
    pe.read = lambda addr, n=1, fixed=False: (
        0xDEADBEEF if addr == protoemu.A_ID else orig_read(addr, n, fixed)
    )
    info_none = kit.probe(pe, expected_id=None)
    assert info_none["ok"] is False
    assert "0xDEADBEEF" in info_none["error"]
    res_none = kit.bist(pe, expected_id=None)
    assert res_none["ok"] is False
    assert "0xDEADBEEF" in res_none["report"]


# ------------------------------------------------------------------ bist() happy path

def test_bist_1bit_all_5_active_stages_pass_and_stage6_skipped():
    _, _, pe = make_pkg3_pe()
    res = kit.bist(pe, quad=False)
    assert res["ok"] is True, res["report"]
    assert res["passed"] == 5
    assert res["failed"] == 0
    assert res["skipped"] == 1
    statuses = {s["stage"]: s["status"] for s in res["stages"]}
    assert statuses == {1: "PASS", 2: "PASS", 3: "PASS", 4: "PASS", 5: "PASS", 6: "SKIPPED"}

    # Verify Stage 2 exercised all 3 x 256 words x 4 complementary patterns = 3072 word checks
    s2 = res["stages"][1]
    assert s2["metrics"]["banks"] == 3
    assert s2["metrics"]["words_per_bank"] == 256
    assert s2["metrics"]["total_word_checks"] == 3 * 256 * 4
    assert s2["metrics"]["complementary_verified"] is True
    assert s2["metrics"]["alias_verified"] is True
    assert "cross-bank aliasing checked" in s2["detail"]

    # Verify Stage 4 exact IEEE CRC-32 digest
    s4 = res["stages"][3]
    assert s4["metrics"]["got"] == "0xCBF43926"

    # Verify human-readable report
    assert "ALL STAGES PASSED" in res["report"]
    assert "0x50453303" in res["report"]
    assert "0xCBF43926" in res["report"]


def test_bist_with_quad_spi_all_6_stages_pass():
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    qtr = pe.transport

    def enable_q(drv):
        drv.transport = qtr
        qtr.enable_quad()

    def disable_q(drv):
        qtr.disable_quad()
        drv.transport = None

    res = kit.bist(pe, quad=True, quad_enable=enable_q, quad_disable=disable_q)
    assert res["ok"] is True, res["report"]
    assert res["passed"] == 6
    assert res["failed"] == 0
    assert res["skipped"] == 0
    assert all(s["status"] == "PASS" for s in res["stages"])
    assert qtr.quad_ops >= 4
    # Verify 1-bit bit-bang transport cleanly restored and HOSTCFG.QUAD_EN cleared
    assert pe.transport is None
    assert (mh.chip.hostcfg & 1) == 0


# ------------------------------------------------------------------ fault injection

def test_fault_injection_bad_chip_id_caught():
    _, _, pe = make_pkg3_pe(fast_bus=True)
    orig_read = pe.read
    pe.read = lambda addr, n=1, fixed=False: (
        0x504500FF if addr == protoemu.A_ID else orig_read(addr, n, fixed)
    )
    res = kit.bist(pe)
    assert res["ok"] is False
    assert res["failed"] == 1
    assert res["stages"][0]["status"] == "FAIL"
    assert "0x504500FF" in res["stages"][0]["detail"]
    assert all(s["status"] == "SKIPPED" for s in res["stages"][1:])
    assert "BIST FAILED" in res["report"]


def test_fault_injection_stage1_subchecks_ctrl_status_regs_flags():
    """Inject faults into each Stage 1 sub-check (CTRL enable, CTRL disable,
    STATUS fault bit, R0..R3 scratch readback, and FLAGS_SET/FLAGS_CLR) so
    removing any check is caught."""
    # 1a. CTRL enable readback mismatch
    _, _, pe1 = make_pkg3_pe(fast_bus=True)
    orig_r1 = pe1.read
    pe1.read = lambda addr, n=1, fixed=False: (
        0x0 if addr == protoemu.A_CTRL else orig_r1(addr, n, fixed)
    )
    r1 = kit.bist(pe1)
    assert r1["ok"] is False and r1["stages"][0]["status"] == "FAIL"
    assert "CTRL enable readback" in r1["stages"][0]["detail"]

    # 1b. CTRL disable readback mismatch (enable bits stuck high after clearing)
    _, _, pe1b = make_pkg3_pe(fast_bus=True)
    orig_r1b = pe1b.read
    pe1b.read = lambda addr, n=1, fixed=False: (
        0x7 if addr == protoemu.A_CTRL else orig_r1b(addr, n, fixed)
    )
    r1b = kit.bist(pe1b)
    assert r1b["ok"] is False and r1b["stages"][0]["status"] == "FAIL"
    assert "CTRL disable readback" in r1b["stages"][0]["detail"]

    # 2. STATUS ST_FAULT bit set on Core 1
    _, _, pe2 = make_pkg3_pe(fast_bus=True)
    orig_st2 = pe2.status
    pe2.status = lambda c: (orig_st2(c) | protoemu.ST_FAULT) if c == 1 else orig_st2(c)
    r2 = kit.bist(pe2)
    assert r2["ok"] is False and r2["stages"][0]["status"] == "FAIL"
    assert "core 1 STATUS fault bit set" in r2["stages"][0]["detail"]

    # 3. R0..R3 scratch register mismatch on Core 2
    _, _, pe3 = make_pkg3_pe(fast_bus=True)
    orig_r3 = pe3.read
    c2_r0 = pe3.core_reg(2, protoemu.C_R0)

    def bad_r0(addr, n=1, fixed=False):
        v = orig_r3(addr, n, fixed)
        if addr == c2_r0 and n == 4:
            return [v[0], v[1] ^ 0x0001, v[2], v[3]]
        return v

    pe3.read = bad_r0
    r3 = kit.bist(pe3)
    assert r3["ok"] is False and r3["stages"][0]["status"] == "FAIL"
    assert "core 2 R0..R3 mismatch" in r3["stages"][0]["detail"]

    # 4. FLAGS_SET / FLAGS_CLR readback mismatch
    _, _, pe4 = make_pkg3_pe(fast_bus=True)
    orig_r4 = pe4.read
    pe4.read = lambda addr, n=1, fixed=False: (
        0x00 if addr == protoemu.A_FSET else orig_r4(addr, n, fixed)
    )
    r4 = kit.bist(pe4)
    assert r4["ok"] is False and r4["stages"][0]["status"] == "FAIL"
    assert "FLAGS readback failed" in r4["stages"][0]["detail"]


def test_fault_injection_stage3_alu_result_mismatch_caught():
    """Corrupt Core 1 and Core 2 ALU output words and prove Stage 3 catches each mismatch."""
    for target_core, (a, b) in ((1, (0xA55A, 0x3CC3)), (2, (0xFFFF, 0x0042))):
        _, _, pe = make_pkg3_pe(fast_bus=True)
        orig_pop = pe.pop_all
        corrupted = [False]
        want = kit._alu_expected(a, b)

        def bad_alu_pop(core, _orig=orig_pop, _tc=target_core, _want=want, _flag=corrupted):
            out = _orig(core)
            if core == _tc and len(out) == 1 and out[0] == _want and not _flag[0]:
                _flag[0] = True
                return [out[0] ^ 0x00010000]
            return out

        pe.pop_all = bad_alu_pop
        res = kit.bist(pe, sram_patterns=("addr_unique", "addr_unique_inv"))
        assert res["ok"] is False
        assert res["stages"][0]["status"] == "PASS"
        assert res["stages"][1]["status"] == "PASS"
        assert res["stages"][2]["status"] == "FAIL"
        assert ("core %d ALU mismatch" % target_core) in res["stages"][2]["detail"]


def test_default_sram_patterns_full_polarity_and_bank_distinct():
    """Prove mathematically that DEFAULT_SRAM_PATTERNS drives BOTH 0 and 1 on every
    single bit (0..31) of every word (0..255) across all 3 banks, and that addr_unique
    is distinct across all 3 banks at every address."""
    for bank in range(3):
        for idx in range(256):
            or_m = 0
            and_m = 0xFFFFFFFF
            for pat in kit.DEFAULT_SRAM_PATTERNS:
                w = kit._sram_pattern_word(pat, bank, idx)
                or_m |= w
                and_m &= w
            assert or_m == 0xFFFFFFFF, (bank, idx, hex(or_m))
            assert and_m == 0, (bank, idx, hex(and_m))
    for idx in range(256):
        words = {kit._sram_pattern_word("addr_unique", b, idx) for b in range(3)}
        assert len(words) == 3, (idx, words)


def test_sram_pattern_validation_rejects_empty_non_iterable_and_uncomplementary():
    _, _, pe = make_pkg3_pe(fast_bus=True)
    with pytest.raises(ValueError, match="non-empty"):
        kit.bist(pe, sram_patterns=())
    with pytest.raises(ValueError, match="non-empty"):
        kit.bist(pe, sram_patterns=[])
    with pytest.raises(ValueError, match="iterable"):
        kit.bist(pe, sram_patterns=42)
    with pytest.raises(ValueError, match="string"):
        kit.bist(pe, sram_patterns="addr_unique")
    # Non-complementary pattern sets must be rejected under default full-coverage validation
    with pytest.raises(ValueError, match="both 0 and 1"):
        kit.bist(pe, sram_patterns=("walking1", "checkerboard", "addr_unique"))
    with pytest.raises(ValueError, match="both 0 and 1"):
        kit.bist(pe, sram_patterns=("addr_unique",))
    # Complementary pair with bank 0 == bank 2 collision must be rejected by default
    with pytest.raises(ValueError, match="do not distinguish bank 0 from bank 2"):
        kit.bist(pe, sram_patterns=("checkerboard", "checkerboard_inv"))
    # One-way-only bank distinguishability (only one bank-distinct pattern) must be rejected by default
    with pytest.raises(ValueError, match="both write directions"):
        kit.bist(pe, sram_patterns=("addr_unique", "checkerboard", "checkerboard_inv"))
    # Contradictory coverage override flags must raise ValueError
    with pytest.raises(ValueError, match="cannot set both"):
        kit.bist(pe, allow_partial_patterns=True, require_full_coverage=True)


def test_fault_injection_sram_stuck_0_and_stuck_1_pass_a_caught():
    """Inject BOTH stuck-at-0 (Bank 1 word 137 bit 3) and stuck-at-1
    (Bank 0 word 42 bit 17) in Pass A and prove default Stage 2 catches both."""
    # 1. Stuck-at-0 at Bank 1 word 137 bit 3
    mh0, _, pe0 = make_pkg3_pe(fast_bus=True)
    orig_fetch0 = mh0.chip.fetch
    fault_addr0 = 1 * 256 + 137

    def stuck0_fetch(addr):
        w = orig_fetch0(addr)
        if addr == fault_addr0:
            return w & ~(1 << 3)
        return w

    mh0.chip.fetch = stuck0_fetch
    res0 = kit.bist(pe0)
    assert res0["ok"] is False
    assert res0["stages"][0]["status"] == "PASS"
    assert res0["stages"][1]["status"] == "FAIL"
    assert "bank 1 word 137" in res0["stages"][1]["detail"]

    # 2. Stuck-at-1 at Bank 0 word 42 bit 17
    mh1, _, pe1 = make_pkg3_pe(fast_bus=True)
    orig_fetch1 = mh1.chip.fetch
    fault_addr1 = 0 * 256 + 42

    def stuck1_fetch(addr):
        w = orig_fetch1(addr)
        if addr == fault_addr1:
            return w | (1 << 17)
        return w

    mh1.chip.fetch = stuck1_fetch
    res1 = kit.bist(pe1)
    assert res1["ok"] is False
    assert res1["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 42" in res1["stages"][1]["detail"]


def test_fault_injection_sram_stuck_0_and_stuck_1_pass_b_tail_caught():
    """Inject BOTH stuck-at-0 and stuck-at-1 into the Pass B tail region (words 250..255)."""
    # 1. Pass B stuck-at-0 at Bank 2 word 253 bit 3
    mh0, _, pe0 = make_pkg3_pe(fast_bus=True)
    orig_fetch0 = mh0.chip.fetch
    fault_addr0 = 2 * 256 + 253

    def tail_stuck0(addr):
        w = orig_fetch0(addr)
        if addr == fault_addr0 and (mh0.chip.cores[2].pc & 0xFF) < 50:
            return w & ~(1 << 3)
        return w

    mh0.chip.fetch = tail_stuck0
    res0 = kit.bist(pe0)
    assert res0["ok"] is False
    assert res0["stages"][1]["status"] == "FAIL"
    assert "bank 2 word 253" in res0["stages"][1]["detail"]

    # 2. Pass B stuck-at-1 at Bank 1 word 251 bit 29
    mh1, _, pe1 = make_pkg3_pe(fast_bus=True)
    orig_fetch1 = mh1.chip.fetch
    fault_addr1 = 1 * 256 + 251

    def tail_stuck1(addr):
        w = orig_fetch1(addr)
        if addr == fault_addr1 and (mh1.chip.cores[1].pc & 0xFF) < 50:
            return w | (1 << 29)
        return w

    mh1.chip.fetch = tail_stuck1
    res1 = kit.bist(pe1)
    assert res1["ok"] is False
    assert res1["stages"][1]["status"] == "FAIL"
    assert "bank 1 word 251" in res1["stages"][1]["detail"]


def test_fault_injection_sram_3bank_physical_aliasing_caught():
    """Alias all 3 logical 256-word banks onto ONE physical 256-word store and prove
    Stage 2 catches the aliasing immediately (both full-bank and Pass-B-tail-only)."""
    # 1. Full 3-bank-to-1-bank physical aliasing (all banks map to physical 0..255)
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    mh.chip._imem_index = lambda addr: addr & 0xFF
    res = kit.bist(pe, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res["ok"] is False
    assert res["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 0" in res["stages"][1]["detail"]

    # 2. Pass B tail-only aliasing (words 250..255 shared across all 3 banks)
    mh2, _, pe2 = make_pkg3_pe(fast_bus=True)
    orig_idx = mh2.chip._imem_index
    mh2.chip._imem_index = lambda addr: (addr & 0xFF) if (addr & 0xFF) >= 250 else orig_idx(addr)
    res2 = kit.bist(pe2, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res2["ok"] is False
    assert res2["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 250" in res2["stages"][1]["detail"]


def test_fault_injection_sram_single_word_and_bidirectional_aliasing():
    """Verify single-word cross-bank aliasing (both redirect and one-way write leaks
    in both bank 2 -> bank 0 and bank 0 -> bank 2 directions) and honest partial-coverage
    reporting when bank-colliding custom patterns are explicitly opted in."""
    # 1. Single-word redirect: bank 2 word 137 -> bank 0 word 137
    mh1, _, pe1 = make_pkg3_pe(fast_bus=True)
    orig_idx1 = mh1.chip._imem_index
    mh1.chip._imem_index = lambda addr: (
        orig_idx1(0 * 256 + 137) if addr == 2 * 256 + 137 else orig_idx1(addr)
    )
    # Default patterns must catch it immediately
    res_def = kit.bist(pe1)
    assert res_def["ok"] is False
    assert res_def["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 137" in res_def["stages"][1]["detail"]

    # Bank-colliding pair rejected under default validation
    with pytest.raises(ValueError, match="do not distinguish bank 0 from bank 2"):
        kit.bist(pe1, sram_patterns=("checkerboard", "checkerboard_inv"))

    # When explicitly allowed via require_full_coverage=False, Stage 2 MUST report
    # alias_verified=False and MUST NOT claim cross-bank aliasing was checked!
    res_partial = kit.bist(
        pe1,
        sram_patterns=("checkerboard", "checkerboard_inv"),
        require_full_coverage=False,
    )
    s2p = res_partial["stages"][1]
    assert s2p["status"] == "PASS"
    assert s2p["metrics"]["complementary_verified"] is True
    assert s2p["metrics"]["alias_verified"] is False
    assert "cross-bank aliasing checked" not in s2p["detail"]
    assert "cross-bank aliasing NOT verified" in s2p["detail"]

    # 2. Reverse-direction single-word redirect: bank 0 word 137 -> bank 2 word 137
    mh2, _, pe2 = make_pkg3_pe(fast_bus=True)
    orig_idx2 = mh2.chip._imem_index
    mh2.chip._imem_index = lambda addr: (
        orig_idx2(2 * 256 + 137) if addr == 0 * 256 + 137 else orig_idx2(addr)
    )
    res_rev_redir = kit.bist(pe2)
    assert res_rev_redir["ok"] is False
    assert res_rev_redir["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 137" in res_rev_redir["stages"][1]["detail"]

    # 3. One-way write leak in reverse direction: write to bank 0 word 137 ALSO leaks
    #    into bank 2 word 137 (while reads stay independent) — caught by descending pass!
    mh3, _, pe3 = make_pkg3_pe(fast_bus=True)
    orig_write3 = mh3.write

    def leak_b0_to_b2(addr, val):
        orig_write3(addr, val)
        if addr == 0 * 256 + 137:
            orig_write3(2 * 256 + 137, val)

    mh3.write = leak_b0_to_b2
    res_leak_02 = kit.bist(pe3, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res_leak_02["ok"] is False
    assert res_leak_02["stages"][1]["status"] == "FAIL"
    assert "bank 2 word 137" in res_leak_02["stages"][1]["detail"]

    # 4. One-way write leak in forward direction: write to bank 2 word 137 ALSO leaks
    #    into bank 0 word 137 — caught by ascending pass!
    mh4, _, pe4 = make_pkg3_pe(fast_bus=True)
    orig_write4 = mh4.write

    def leak_b2_to_b0(addr, val):
        orig_write4(addr, val)
        if addr == 2 * 256 + 137:
            orig_write4(0 * 256 + 137, val)

    mh4.write = leak_b2_to_b0
    res_leak_20 = kit.bist(pe4, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res_leak_20["ok"] is False
    assert res_leak_20["stages"][1]["status"] == "FAIL"
    assert "bank 0 word 137" in res_leak_20["stages"][1]["detail"]


def test_fault_injection_stage2_sram_readback_fault_status_caught():
    """Inject ST_FAULT during Stage 2 SRAM readback and prove Stage 2 fails cleanly."""
    _, _, pe = make_pkg3_pe(fast_bus=True)
    orig_status = pe.status
    orig_pop = pe.pop_all
    stage2_seen = [False]

    def pop_and_track(core):
        out = orig_pop(core)
        if core == 1 and out:
            stage2_seen[0] = True
            return []  # force Stage 2 loop to poll status()
        return out

    def fault_in_stage2(core):
        st = orig_status(core)
        if core == 1 and stage2_seen[0]:
            return st | protoemu.ST_FAULT
        return st

    pe.pop_all = pop_and_track
    pe.status = fault_in_stage2
    res = kit.bist(pe, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res["ok"] is False
    assert res["stages"][0]["status"] == "PASS"
    assert res["stages"][1]["status"] == "FAIL"
    assert "bank 1 faulted during" in res["stages"][1]["detail"]


def test_fault_injection_crc32_mismatch_caught():
    """Corrupt Core 0's CRC-32 digest once on halt and prove Stage 4 catches it."""
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    orig_step = mh.chip.step
    injected = [False]

    def corrupt_crc_step(*args, **kwargs):
        orig_step(*args, **kwargs)
        if (not injected[0]) and mh.chip.cores[0].crc_w == 31 and mh.chip.cores[0].halted and mh.chip.cores[0].rxf:
            mh.chip.cores[0].rxf[0] ^= 0x00000001
            injected[0] = True

    mh.chip.step = corrupt_crc_step
    res = kit.bist(pe, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res["ok"] is False
    assert res["stages"][3]["status"] == "FAIL"
    assert "CRC-32('123456789') mismatch" in res["stages"][3]["detail"]
    assert "0xCBF43927" in res["stages"][3]["detail"]


def test_fault_injection_virtual_pin_stuck_caught():
    """Force virtual pin V3 (bit 27) stuck LOW and prove Stage 5 catches the handoff error."""
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    orig_step = mh.chip.step

    def stuck_v3_step(*args, **kwargs):
        orig_step(*args, **kwargs)
        mh.chip.pin_out &= ~(1 << 27)

    mh.chip.step = stuck_v3_step
    res = kit.bist(pe, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res["ok"] is False
    assert res["stages"][4]["status"] == "FAIL"
    assert "handoff mismatch" in res["stages"][4]["detail"]


def test_fault_injection_quad_spi_broken_caught_and_restored():
    """Break HOSTCFG.QUAD_EN and prove Stage 6 fails cleanly and restores 1-bit transport."""
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    qtr = QuadSimTransport(mh, break_quad_en=True)

    def enable_q(drv):
        drv.transport = qtr
        qtr.enable_quad()

    def disable_q(drv):
        qtr.disable_quad()
        drv.transport = None

    res = kit.bist(
        pe,
        quad=True,
        quad_enable=enable_q,
        quad_disable=disable_q,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res["ok"] is False
    assert res["stages"][5]["status"] == "FAIL"
    assert "quad ID read 0x00000000" in res["stages"][5]["detail"]
    assert pe.transport is None
    assert (mh.chip.hostcfg & 1) == 0
    assert pe.read(protoemu.A_ID) == 0x50453303


def test_fault_injection_quad_partial_enable_exception_rolls_back_cleanly():
    """Inject an exception inside quad_enable() right after setting HOSTCFG=1
    (matching QuadSPI.enable_quad() failing its quad ID check) and prove try/finally
    always clears HOSTCFG=0, calls quad_disable, and restores working 1-bit probe()."""
    mh, _, pe = make_pkg3_pe(fast_bus=True)
    qtr = QuadSimTransport(mh)
    disabled = [False]

    def partial_enable_raises(drv):
        drv.transport = qtr
        qtr.enable_quad()  # writes HOSTCFG = 1 and puts transport into quad mode!
        assert (mh.chip.hostcfg & 1) == 1
        raise RuntimeError("simulated quad ID verification failure right after HOSTCFG=1")

    def disable_q(drv):
        disabled[0] = True
        qtr.disable_quad()
        drv.transport = None

    res = kit.bist(
        pe,
        quad=True,
        quad_enable=partial_enable_raises,
        quad_disable=disable_q,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res["ok"] is False
    assert res["stages"][5]["status"] == "FAIL"
    assert "simulated quad ID verification failure" in res["stages"][5]["detail"]
    assert disabled[0] is True, "quad_disable must run even when quad_enable raised!"
    assert pe.transport is None, "1-bit transport must be restored on partial-enable failure"
    assert (mh.chip.hostcfg & 1) == 0, "HOSTCFG.QUAD_EN must be cleared to 0 on rollback"
    # Independently verify 1-bit bit-bang probe() succeeds afterward!
    info = kit.probe(pe)
    assert info["ok"] is True and info["chip_id"] == 0x50453303


def test_stage6_attached_transport_requires_genuine_onebit_recovery():
    """Prove Stage 6 never falsely claims 1-bit recovery by reusing an attached
    quad transport when 1-bit GPIO SPI is unavailable or broken, and passes when
    a genuine 1-bit recovery path (detached bit-bang GPIO, onebit_transport, or
    onebit_verify) succeeds."""
    # 1. Attached transport with unavailable 1-bit GPIO MUST FAIL Stage 6
    mh1, _, pe1 = make_pkg3_pe(fast_bus=True)
    qtr1 = pe1.transport

    class BrokenPin:
        @property
        def value(self):
            raise RuntimeError("actual one-bit GPIO is unavailable")

        @value.setter
        def value(self, _v):
            raise RuntimeError("actual one-bit GPIO is unavailable")

    class BrokenTT:
        ui_in = BrokenPin()
        uo_out = BrokenPin()

    pe1.tt = BrokenTT()
    res_broken = kit.bist(pe1, quad=True, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res_broken["ok"] is False
    assert res_broken["stages"][5]["status"] == "FAIL"
    assert "post-quad 1-bit recovery failed" in res_broken["stages"][5]["detail"]
    assert "actual one-bit GPIO is unavailable" in res_broken["stages"][5]["detail"]
    assert (mh1.chip.hostcfg & 1) == 0
    assert pe1.transport is qtr1

    # 2. Attached transport with working 1-bit GPIO (FakeTT) PASSES and proves the
    #    post-quad A_ID read executed over 1-bit GPIO, NOT over the attached transport!
    mh2, tt2, pe2 = make_pkg3_pe(fast_bus=True)
    qtr2 = pe2.transport
    qtr2_id_reads = []
    orig_qtr2_read = qtr2.read

    def spy_qtr_read(addr, n=1, fixed=False):
        if addr == protoemu.A_ID:
            qtr2_id_reads.append((addr, mh2.chip.hostcfg & 1))
        return orig_qtr2_read(addr, n, fixed)

    qtr2.read = spy_qtr_read
    gpio_id_reads = []
    orig_port_byte = tt2.port.byte

    def spy_gpio_byte(b):
        orig_port_byte(b)
        if len(tt2.port.bytes_in) == 3 and tt2.port.cmd == protoemu.CMD_READ and tt2.port.addr == protoemu.A_ID:
            gpio_id_reads.append((tt2.port.addr, mh2.chip.hostcfg & 1))

    tt2.port.byte = spy_gpio_byte
    res_ok = kit.bist(pe2, quad=True, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert res_ok["ok"] is True, res_ok["report"]
    s6 = res_ok["stages"][5]
    assert s6["status"] == "PASS"
    assert s6["metrics"]["onebit_recovery_path"] == "bit_bang_detached"
    assert s6["metrics"]["onebit_id"] == "0x50453303"
    # Stage 1 read A_ID once at hostcfg=0, Stage 6 quad read A_ID at hostcfg=1;
    # NO post-quad A_ID read went through the attached quad transport!
    assert qtr2_id_reads == [(protoemu.A_ID, 0), (protoemu.A_ID, 1)], qtr2_id_reads
    assert gpio_id_reads == [(protoemu.A_ID, 0)], gpio_id_reads
    assert pe2.transport is qtr2
    assert (mh2.chip.hostcfg & 1) == 0

    # 3. Attached transport with explicit onebit_transport (working passes, broken fails,
    #    reusing the same quad transport object fails)
    mh3, _, pe3 = make_pkg3_pe(fast_bus=True)
    pe3.tt = BrokenTT()
    onebit_reads = []

    class OneBitTransport:
        def __init__(self, host, *, corrupt=False):
            self.host = host
            self.corrupt = corrupt

        def write(self, addr, words, fixed=False):
            if isinstance(words, int):
                words = [words]
            for i, w in enumerate(words):
                self.host.write(addr if fixed else addr + i, w & 0xFFFFFFFF)

        def read(self, addr, n=1, fixed=False):
            onebit_reads.append((addr, self.host.chip.hostcfg & 1))
            if self.corrupt:
                return 0x00000000 if n == 1 else [0] * n
            vals = [self.host.snap(addr if fixed else addr + i) for i in range(n)]
            for i in range(n):
                self.host.commit(addr if fixed else addr + i)
            return vals[0] if n == 1 else vals

    good_1b = OneBitTransport(mh3, corrupt=False)
    res_1b_ok = kit.bist(
        pe3,
        quad=True,
        onebit_transport=good_1b,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_1b_ok["ok"] is True, res_1b_ok["report"]
    assert res_1b_ok["stages"][5]["metrics"]["onebit_recovery_path"] == "onebit_transport"
    assert onebit_reads == [(protoemu.A_ID, 0)]

    bad_1b = OneBitTransport(mh3, corrupt=True)
    res_1b_fail = kit.bist(
        pe3,
        quad=True,
        onebit_transport=bad_1b,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_1b_fail["ok"] is False
    assert res_1b_fail["stages"][5]["status"] == "FAIL"
    assert "post-quad 1-bit ID read 0x00000000" in res_1b_fail["stages"][5]["detail"]

    res_same = kit.bist(
        pe3,
        quad=True,
        onebit_transport=pe3.transport,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_same["ok"] is False
    assert res_same["stages"][5]["status"] == "FAIL"
    assert "distinct from the quad transport" in res_same["stages"][5]["detail"]

    # 4. Attached transport with explicit onebit_verify callback:
    #    - Driver-based callback (ProtoEmu.read_id) with broken 1-bit GPIO MUST FAIL
    #      because Stage 6 detaches the quad adapter before invoking onebit_verify(pe).
    res_cb_broken = kit.bist(
        pe1,
        quad=True,
        onebit_verify=protoemu.ProtoEmu.read_id,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_cb_broken["ok"] is False
    assert res_cb_broken["stages"][5]["status"] == "FAIL"
    assert "actual one-bit GPIO is unavailable" in res_cb_broken["stages"][5]["detail"]
    assert pe1.transport is qtr1, "saved transport must be restored after onebit_verify failure"

    #    - External caller-attested callback succeeds and is labeled caller-attested
    seen_detached = []
    def _external_cb(drv):
        seen_detached.append(drv.transport is None)
        return 0x50453303

    res_cb_ok = kit.bist(
        pe3,
        quad=True,
        onebit_verify=_external_cb,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_cb_ok["ok"] is True
    assert seen_detached == [True], "quad transport must be detached during onebit_verify(pe)"
    assert res_cb_ok["stages"][5]["metrics"]["onebit_recovery_path"] == "onebit_verify_detached"
    assert "caller-attested 1-bit restore" in res_cb_ok["stages"][5]["detail"]

    res_cb_fail = kit.bist(
        pe3,
        quad=True,
        onebit_verify=lambda _drv: 0xDEADBEEF,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert res_cb_fail["ok"] is False
    assert res_cb_fail["stages"][5]["status"] == "FAIL"
    assert "post-quad 1-bit ID read 0xDEADBEEF" in res_cb_fail["stages"][5]["detail"]


def test_fault_injection_stage6_burst_fifo_postid_and_fallback():
    """Inject faults into Stage 6 R0..R3 burst readback, fixed FIFO burst level,
    post-quad 1-bit ID readback, expected_id=None invalid ID, and missing quad_disable
    transport restoration fallback."""
    # 1. Quad R0..R3 incremental burst readback mismatch
    mh1, _, pe1 = make_pkg3_pe(fast_bus=True)
    qtr1 = pe1.transport
    orig_r1 = qtr1.read
    c0_r0 = pe1.core_reg(0, protoemu.C_R0)
    qtr1.read = lambda addr, n=1, fixed=False: (
        [0x1122, 0x3345, 0x5566, 0x7788]
        if (qtr1.quad_mode and addr == c0_r0 and n == 4)
        else orig_r1(addr, n, fixed)
    )
    r1 = kit.bist(pe1, quad=True, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert r1["ok"] is False and r1["stages"][5]["status"] == "FAIL"
    assert "quad burst R0..R3 mismatch" in r1["stages"][5]["detail"]

    # 2. Quad fixed FIFO burst level mismatch
    mh2, _, pe2 = make_pkg3_pe(fast_bus=True)
    qtr2 = pe2.transport
    orig_r2 = qtr2.read
    c1_st = pe2.core_reg(1, protoemu.C_STATUS)
    qtr2.read = lambda addr, n=1, fixed=False: (
        (orig_r2(addr, n, fixed) & ~15) | 3
        if (qtr2.quad_mode and addr == c1_st)
        else orig_r2(addr, n, fixed)
    )
    r2 = kit.bist(pe2, quad=True, sram_patterns=("addr_unique", "addr_unique_inv"))
    assert r2["ok"] is False and r2["stages"][5]["status"] == "FAIL"
    assert "quad fixed FIFO burst level=3 != 4" in r2["stages"][5]["detail"]

    # 3. Post-quad 1-bit ID mismatch after clean quad phase (and with expected_id=None)
    mh3, _, pe3 = make_pkg3_pe(fast_bus=True)
    qtr3 = pe3.transport
    r3_wrong = kit.bist(
        pe3,
        quad=True,
        onebit_verify=lambda _drv: 0x50450002,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert r3_wrong["ok"] is False and r3_wrong["stages"][5]["status"] == "FAIL"
    assert "post-quad 1-bit ID read 0x50450002" in r3_wrong["stages"][5]["detail"]

    # expected_id=None must still reject an unknown quad ID
    orig_r3 = qtr3.read
    qtr3.read = lambda addr, n=1, fixed=False: (
        0xDEADBEEF if (qtr3.quad_mode and addr == protoemu.A_ID) else orig_r3(addr, n, fixed)
    )
    r3_none = kit.bist(
        pe3,
        expected_id=None,
        quad=True,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert r3_none["ok"] is False and r3_none["stages"][5]["status"] == "FAIL"
    assert "quad ID read 0xDEADBEEF invalid" in r3_none["stages"][5]["detail"]

    # 4. Fallback transport restoration when quad_enable attaches a transport and
    #    no quad_disable callback is supplied
    mh4, _, pe4 = make_pkg3_pe(fast_bus=False)
    qtr4 = QuadSimTransport(mh4)

    def en_no_disable(drv):
        drv.transport = qtr4
        qtr4.enable_quad()

    r4 = kit.bist(
        pe4,
        quad=True,
        quad_enable=en_no_disable,
        quad_disable=None,
        sram_patterns=("addr_unique", "addr_unique_inv"),
    )
    assert r4["ok"] is True, r4["report"]
    assert pe4.transport is None
    assert r4["stages"][5]["metrics"]["onebit_recovery_path"] == "bit_bang"
    assert (mh4.chip.hostcfg & 1) == 0


# ------------------------------------------------------------------ load_preset()

def test_preset_blink_toggles_uo0():
    mh, _, pe = make_pkg3_pe()
    kit.probe(pe)
    out = kit.load_preset(pe, "blink", clkdiv=1 << 8)
    assert out["ok"] is True
    seen = set()
    for _ in range(100):
        mh.step()
        seen.add((mh.chip.pin_out >> 8) & 1)
    assert seen == {0, 1}, f"Expected uo0 to toggle between 0 and 1, saw {seen}"


def test_preset_uart_hello_decodes_exact_8n1():
    mh, _, pe = make_pkg3_pe()
    kit.probe(pe)
    samples = []
    step0 = mh.step

    def record_step(n=1):
        for _ in range(n):
            step0()
            samples.append((mh.chip.pin_out >> 8) & 1)

    mh.step = record_step
    msg = b"Hello, Wirelingo!\r\n"
    # Use clkdiv=2 (16 clocks/bit) for fast exact decoding on cycle model
    out = kit.load_preset(pe, "uart_hello", clkdiv=2 << 8, message=msg)
    assert out["ok"] is True and out["bytes_queued"] == len(msg)
    mh.step(12 * 16 * len(msg) + 500)

    # Decode 8N1 from samples (16 clks/bit)
    decoded = []
    i = samples.index(1)
    while i < len(samples) and len(decoded) < len(msg):
        if samples[i] == 0:
            b = sum(samples[i + 16 * (k + 1) + 8] << k for k in range(8))
            assert samples[i + 16 * 9 + 8] == 1, "UART stop bit framing error"
            decoded.append(b)
            i += 16 * 9 + 8
        else:
            i += 1
    assert bytes(decoded) == msg, bytes(decoded)


def test_preset_spi_ping_virtual_loopback_and_external():
    mh, _, pe = make_pkg3_pe()
    kit.probe(pe)
    payload = b"\x9f\x00\xa5\x5a"
    out = kit.load_preset(pe, "spi_ping", payload=payload, loopback=True)
    assert out["ok"] is True
    assert out["rx"] == payload

    # 32-byte payload (4x FIFO depth) must chunk & drain RX cleanly without TX FIFO overflow!
    long_payload = bytes((i * 19 + 7) & 0xFF for i in range(32))
    out_long = kit.load_preset(pe, "spi_ping", payload=long_payload, loopback=True)
    assert out_long["ok"] is True
    assert out_long["rx"] == long_payload

    # External SPI slave responder on uo0=CS_n, uo1=SCK, uo2=MOSI, ui0=MISO
    slave_reply = [0xEF, 0x40, 0x18, 0x5A]
    slave_idx = [0]
    bit_pos = [7]
    prev_sck = [0]
    mosi_rx = bytearray()
    cur_rx = [0]
    step0 = mh.step

    def spi_slave_step(n=1):
        for _ in range(n):
            uo, _, _ = mh.chip.outputs()
            cs = (uo >> 0) & 1
            sck = (uo >> 1) & 1
            mosi = (uo >> 2) & 1
            if cs == 0:
                b = slave_reply[slave_idx[0]] if slave_idx[0] < len(slave_reply) else 0
                mh.ui = (b >> bit_pos[0]) & 1
                if sck == 1 and prev_sck[0] == 0:
                    cur_rx[0] = ((cur_rx[0] << 1) | mosi) & 0xFF
                elif sck == 0 and prev_sck[0] == 1:
                    if bit_pos[0] == 0:
                        mosi_rx.append(cur_rx[0])
                        cur_rx[0] = 0
                        bit_pos[0] = 7
                        slave_idx[0] += 1
                    else:
                        bit_pos[0] -= 1
            else:
                mh.ui = 0
            prev_sck[0] = sck
            step0()

    mh.step = spi_slave_step
    out_ext = kit.load_preset(pe, "spi_ping", payload=payload, loopback=False, clkdiv=2 << 8)
    assert out_ext["ok"] is True
    assert out_ext["rx"] == bytes(slave_reply)
    assert bytes(mosi_rx) == payload


def test_preset_crc32_check_and_unknown_preset():
    _, _, pe = make_pkg3_pe()
    kit.probe(pe)

    res_std = kit.load_preset(pe, "crc32_check")
    assert res_std["ok"] is True
    assert res_std["got"] == 0xCBF43926
    assert res_std["expected"] == 0xCBF43926

    custom = b"Wirelingo ttihp27a 3-core Day-1 silicon!"
    res_custom = kit.load_preset(pe, "crc32_check", data=custom)
    assert res_custom["ok"] is True
    assert res_custom["got"] == (zlib.crc32(custom) & 0xFFFFFFFF)

    # start=False must actually load firmware & configure CRC registers before returning ready!
    res_nostart = kit.load_preset(pe, "crc32_check", data=kit.CRC32_CHECK_MSG, start=False)
    assert res_nostart["ok"] is True and res_nostart["got"] is None and res_nostart["loaded"] is True
    pe.start(1)
    for b in kit.CRC32_CHECK_MSG:
        pe.push(0, b)
    kit._wait_halted(pe, (0,))
    assert pe.pop_all(0) == [0xCBF43926]

    with pytest.raises(ValueError, match="unknown preset"):
        kit.load_preset(pe, "does_not_exist")
