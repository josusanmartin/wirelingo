"""Exhaustive cycle-accurate verification of the BMC-8 Transponder on pe.sim.Chip."""

import random
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from pe import sim
import load_bmc8

CLK_HZ = 48_000_000.0
US_TO_CLK = 48.0


def crc8_smbus(data_bytes):
    """Standard CRC-8/SMBUS: poly=0x07, init=0x00, MSB-first, xorout=0x00."""
    crc = 0x00
    for b in data_bytes:
        crc ^= b
        for _ in range(8):
            if crc & 0x80:
                crc = ((crc << 1) ^ 0x07) & 0xFF
            else:
                crc = (crc << 1) & 0xFF
    return crc


def encode_bmc8_edges(payload_bytes, *, bit_us=4.0, preamble_bits=8,
                      sync_h_us=None, sync_l_us=None, eof_tail_us=None,
                      omit_eof_edge=False, omit_eof_tail_fall=False,
                      extra_bits=()):
    """Return list of (time_us_from_start, new_level) edges and t_end_us.

    Starts from idle LOW (0) with a rising edge at t = 0.0 us.
    """
    half = bit_us / 2.0
    if sync_h_us is None:
        sync_h_us = 1.5 * bit_us
    if sync_l_us is None:
        sync_l_us = 1.5 * bit_us
    if eof_tail_us is None:
        eof_tail_us = half

    edges = []
    t = 0.0
    lvl = 0

    def toggle():
        nonlocal lvl
        lvl ^= 1
        edges.append((t, lvl))

    # 1. Preamble: preamble_bits consecutive '1' bits (each H half + L half)
    for _ in range(preamble_bits):
        toggle()  # 0 -> 1
        t += half
        toggle()  # 1 -> 0
        t += half

    # 2. Sync Mark: H for sync_h_us, L for sync_l_us
    if sync_h_us > 0:
        toggle()  # 0 -> 1
        t += sync_h_us
    if sync_l_us > 0:
        toggle()  # 1 -> 0
        t += sync_l_us

    # 3. Data bits (MSB-first)
    bits = []
    for byte in payload_bytes:
        for i in range(7, -1, -1):
            bits.append((byte >> i) & 1)
    bits.extend(extra_bits)

    for b in bits:
        toggle()  # mandatory start-of-cell transition
        if b:
            t += half
            toggle()  # midpoint transition
            t += half
        else:
            t += bit_us

    t_end = t

    # 4. EOF closing edge
    if not omit_eof_edge:
        toggle()
        if lvl == 1 and not omit_eof_tail_fall:
            t += eof_tail_us
            toggle()

    return edges, t_end, lvl


def decode_bmc8_reply(edges_clks, t_end_clk):
    """Strictly decode a BMC-8 reply from (cycle, level) edges on REP (uo[0]).

    Checks:
      - Turnaround in [18.0, 22.0] us ([864, 1056] clocks) after t_end_clk
      - Every half-bit (2.0 us), full-bit (4.0 us), and sync (6.0 us) pulse within +/-5%
      - Valid 16-pulse preamble, 6us H + 6us L sync, 24 BMC bits, and valid EOF
    Returns dict with decoded bytes, turnaround_us, and worst pulse error %.
    """
    assert edges_clks, "Expected reply edges on REP, got none"
    assert edges_clks[0][1] == 1, f"Reply must start with rising edge, got {edges_clks[0]}"
    assert edges_clks[-1][1] == 0, f"Reply must end LOW, got {edges_clks[-1]}"
    for (t0, l0), (t1, l1) in zip(edges_clks, edges_clks[1:]):
        assert l0 != l1 and t1 > t0, f"Non-alternating edges: {(t0, l0)} -> {(t1, l1)}"

    turn_clks = edges_clks[0][0] - t_end_clk
    turn_us = turn_clks / US_TO_CLK
    assert 18.0 <= turn_us <= 22.0, f"Turnaround {turn_us:.3f} us ({turn_clks} clks) out of [18, 22] us"

    pulses = [(edges_clks[i + 1][0] - edges_clks[i][0], edges_clks[i][1])
              for i in range(len(edges_clks) - 1)]

    max_err_pct = 0.0

    def check_width(w_clk, nom_clk, label):
        nonlocal max_err_pct
        err_pct = abs(w_clk - nom_clk) / nom_clk * 100.0
        max_err_pct = max(max_err_pct, err_pct)
        assert err_pct <= 5.0, f"{label}: width {w_clk} clks ({w_clk/US_TO_CLK:.3f} us) vs nom {nom_clk} ({err_pct:.2f}%)"

    idx = 0
    # 1. Preamble: 16 alternating half-bits (H, L, ..., H, L)
    assert len(pulses) >= 18, f"Too few pulses for preamble+sync: {len(pulses)}"
    for p in range(16):
        w, lvl = pulses[idx]
        assert lvl == (1 if p % 2 == 0 else 0), f"Preamble pulse {p} wrong level {lvl}"
        check_width(w, 96, f"preamble[{p}]")
        idx += 1

    # 2. Sync Mark: H 288 clks, L 288 clks
    w, lvl = pulses[idx]
    assert lvl == 1
    check_width(w, 288, "sync_H")
    idx += 1
    w, lvl = pulses[idx]
    assert lvl == 0
    check_width(w, 288, "sync_L")
    idx += 1

    # 3. 24 data bits
    bits = []
    expected_lvl = 1  # Bit 0 starts with rising edge
    for b_idx in range(24):
        assert idx < len(pulses), f"Truncated reply at bit {b_idx}"
        w, lvl = pulses[idx]
        assert lvl == expected_lvl, f"Bit {b_idx} wrong starting level {lvl} vs {expected_lvl}"
        if w < 144:  # half-bit -> '1'
            check_width(w, 96, f"bit[{b_idx}].h1")
            idx += 1
            assert idx < len(pulses), f"Truncated reply mid-1-bit {b_idx}"
            w2, lvl2 = pulses[idx]
            assert lvl2 == (expected_lvl ^ 1)
            check_width(w2, 96, f"bit[{b_idx}].h2")
            idx += 1
            bits.append(1)
            # After '1' (2 transitions), next cell starts with same level as current start
        else:  # full-bit -> '0'
            check_width(w, 192, f"bit[{b_idx}].full")
            idx += 1
            bits.append(0)
            expected_lvl ^= 1  # After '0' (1 transition), next cell starts inverted

    # 4. EOF check
    # Right after Bit 23, the closing edge transitions to expected_lvl!
    if expected_lvl == 0:
        assert idx == len(pulses), f"Unexpected trailing pulses after LOW EOF: {pulses[idx:]}"
    else:
        assert idx == len(pulses) - 1, f"Expected single HIGH EOF tail, got {pulses[idx:]}"
        w, lvl = pulses[idx]
        assert lvl == 1
        check_width(w, 96, "eof_tail")
        idx += 1

    out_bytes = []
    for byte_i in range(3):
        val = 0
        for bit_i in range(8):
            val = (val << 1) | bits[byte_i * 8 + bit_i]
        out_bytes.append(val)

    return {
        "bytes": out_bytes,
        "turnaround_clks": turn_clks,
        "turnaround_us": turn_us,
        "max_pulse_err_pct": max_err_pct,
        "eof_high_tail": expected_lvl == 1,
        "end_clk": edges_clks[-1][0],
    }


class SimHarness:
    def __init__(self):
        self.chip = sim.Chip(bank_words=256, fifo_depth=8, ncores=3, nbanks=3)
        load_bmc8.apply_frames(self.chip)
        self.req = 0
        self.prev_rep = self._rep()
        assert self.prev_rep == 0, "REP must idle LOW after firmware load"
        self.rep_edges = []

    def _rep(self):
        uo, _, _ = self.chip.outputs()
        return uo & 1

    def step(self, n=1):
        for _ in range(n):
            self.chip.step(self.req, 0)
            r = self._rep()
            if r != self.prev_rep:
                self.rep_edges.append((self.chip.cycle, r))
                self.prev_rep = r

    def drive_edges_us(self, edges_us, *, start_phase_clk=0.0, jitter_rng=None, jitter_max_clk=0):
        """Drive a waveform given as (time_us, new_level) relative to now.
        Returns absolute clock cycle of each driven edge.
        """
        t0 = self.chip.cycle
        driven_clks = []
        for idx, (t_us, lvl) in enumerate(edges_us):
            target = t0 + int(round(t_us * US_TO_CLK + start_phase_clk))
            if jitter_rng and jitter_max_clk:
                target += jitter_rng.randint(-jitter_max_clk, jitter_max_clk)
            if target < self.chip.cycle:
                target = self.chip.cycle
            if target > self.chip.cycle:
                self.step(target - self.chip.cycle)
            self.req = lvl
            driven_clks.append(self.chip.cycle)
        return driven_clks

    def send_request(self, payload, *, idle_before_us=45.0, wait_after_us=200.0,
                     bit_us=4.0, preamble_bits=8, sync_h_us=None, sync_l_us=None,
                     eof_tail_us=None, omit_eof_edge=False, omit_eof_tail_fall=False,
                     extra_bits=(), start_phase_clk=0.0, jitter_rng=None, jitter_max_clk=0):
        self.req = 0
        if idle_before_us > 0:
            self.step(int(round(idle_before_us * US_TO_CLK)))
        edge_mark = len(self.rep_edges)
        edges_us, t_end_us, _ = encode_bmc8_edges(
            payload, bit_us=bit_us, preamble_bits=preamble_bits,
            sync_h_us=sync_h_us, sync_l_us=sync_l_us, eof_tail_us=eof_tail_us,
            omit_eof_edge=omit_eof_edge, omit_eof_tail_fall=omit_eof_tail_fall,
            extra_bits=extra_bits,
        )
        t0 = self.chip.cycle
        driven = self.drive_edges_us(edges_us, start_phase_clk=start_phase_clk,
                                     jitter_rng=jitter_rng, jitter_max_clk=jitter_max_clk)
        # t_end clock is the clock of the EOF closing edge (or calculated if omitted)
        if not omit_eof_edge:
            # closing edge is last edge if lvl==0 after closing, else second-to-last (if tail fell)
            t_end_clk = t0 + int(round(t_end_us * US_TO_CLK + start_phase_clk))
        else:
            t_end_clk = t0 + int(round(t_end_us * US_TO_CLK + start_phase_clk))
        self.step(int(round(wait_after_us * US_TO_CLK)))
        self.req = 0
        return self.rep_edges[edge_mark:], t_end_clk, driven

    def check_health(self):
        for c in (0, 1):
            st = self.chip.cores[c].status()
            assert (st & (1 << 13)) == 0, f"Core {c} halted! status={st:#x}"
            assert (st & (1 << 14)) == 0, f"Core {c} faulted! status={st:#x}"


def run_all_tests():
    # 0. Sanity-check CRC-8/SMBUS reference values from spec
    assert crc8_smbus([0xA5, 0x00]) == 0x59
    assert crc8_smbus([0xA5, 0xFF]) == 0xAA
    assert crc8_smbus([0x5A, 0xA5]) == 0xFC
    print("[PASS] CRC-8/SMBUS reference check values verified")

    h = SimHarness()

    # 1. Immediate boot request (only 2 us after CTRL enable!)
    req = [0xA5, 0x00, crc8_smbus([0xA5, 0x00])]
    rep_edges, t_end, _ = h.send_request(req, idle_before_us=2.0)
    dec = decode_bmc8_reply(rep_edges, t_end)
    assert dec["bytes"] == [0x5A, 0xA5, 0xFC], dec
    assert dec["max_pulse_err_pct"] == 0.0, dec
    print(f"[PASS] Immediate-boot request (2 us): reply={[hex(x) for x in dec['bytes']]}, "
          f"turnaround={dec['turnaround_us']:.3f} us ({dec['turnaround_clks']} clks), "
          f"max_pulse_err={dec['max_pulse_err_pct']:.3f}%")

    # 2. All 256 DATA values 0x00..0xFF continuously with SPI idle
    turn_min, turn_max = 10**9, 0
    eof_low_cnt = eof_hi_cnt = 0
    for data in range(256):
        req = [0xA5, data, crc8_smbus([0xA5, data])]
        want_data = data ^ 0xA5
        want = [0x5A, want_data, crc8_smbus([0x5A, want_data])]
        rep_edges, t_end, _ = h.send_request(req, idle_before_us=42.0, wait_after_us=180.0)
        dec = decode_bmc8_reply(rep_edges, t_end)
        assert dec["bytes"] == want, f"DATA={data:#04x}: got {dec['bytes']} want {want}"
        assert dec["max_pulse_err_pct"] == 0.0, f"DATA={data:#04x}: pulse err {dec['max_pulse_err_pct']}"
        turn_min = min(turn_min, dec["turnaround_clks"])
        turn_max = max(turn_max, dec["turnaround_clks"])
        if dec["eof_high_tail"]:
            eof_hi_cnt += 1
        else:
            eof_low_cnt += 1
    h.check_health()
    print(f"[PASS] All 256 payloads (0x00..0xFF): 256/256 exact, 0.000% TX pulse error, "
          f"turnaround=[{turn_min}, {turn_max}] clks ([{turn_min/48:.3f}, {turn_max/48:.3f}] us), "
          f"reply EOF low={eof_low_cnt} high_tail={eof_hi_cnt}")

    # 3. Positive bit-rate sweep (-8% .. +8%) across diverse payloads + phases + jitter
    # Note: CRC-8/SMBUS polynomial 0x107 = (x+1)(x^7+x^6+x^5+x^4+x^3+x^2+1) has even parity,
    # so every valid 24-bit codeword [ADDR, DATA, CRC8] has even Hamming weight -> last_level == 0
    # -> !last_level == 1 (2.0 us EOF HIGH tail). Verify this invariant holds for all 256 values!
    for d in range(256):
        bs = [0xA5, d, crc8_smbus([0xA5, d])]
        assert sum(bin(b).count("1") for b in bs) % 2 == 0
    d_low, d_hi = 0x00, 0xFF  # distinct bit densities (and odd-weight bad-CRC tests exercise EOF-low!)

    rng = random.Random(20261202)
    pos_rates = [-8, -7, -6, -5, -3, 0, 3, 5, 6, 7, 8]
    rate_turn_min, rate_turn_max = 10**9, 0
    for pct in pos_rates:
        bit_us = 4.0 * (1.0 + pct / 100.0)
        for d in (0x00, 0x55, 0xAA, 0xFF):
            req = [0xA5, d, crc8_smbus([0xA5, d])]
            want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
            for phase in (0.0, 0.37, 0.71):
                rep_edges, t_end, _ = h.send_request(req, bit_us=bit_us, start_phase_clk=phase)
                dec = decode_bmc8_reply(rep_edges, t_end)
                assert dec["bytes"] == want, f"rate={pct}% d={d:#x}: {dec}"
                rate_turn_min = min(rate_turn_min, dec["turnaround_clks"])
                rate_turn_max = max(rate_turn_max, dec["turnaround_clks"])
    # Also +/-6% WITH +/-1 clock per-edge random jitter!
    for pct in (-6, 0, 6):
        bit_us = 4.0 * (1.0 + pct / 100.0)
        for d in (0x00, 0x55, 0xA5, 0x5A, 0xFF):
            req = [0xA5, d, crc8_smbus([0xA5, d])]
            want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
            rep_edges, t_end, _ = h.send_request(req, bit_us=bit_us, jitter_rng=rng, jitter_max_clk=1)
            dec = decode_bmc8_reply(rep_edges, t_end)
            assert dec["bytes"] == want, f"jitter rate={pct}% d={d:#x}: {dec}"
    print(f"[PASS] Bit-rate sweep {pos_rates}% (4 payloads + 3 phases + +/-1clk jitter): "
          f"all passed, turnaround=[{rate_turn_min/48:.3f}, {rate_turn_max/48:.3f}] us")

    # Helper: run a negative stimulus, assert strictly ZERO REP edges, then assert clean recovery!
    recovery_seq = 0

    def assert_rejected_and_recovers(name, fn, recovery_idle_us=42.0):
        nonlocal recovery_seq
        mark = len(h.rep_edges)
        fn()
        h.req = 0
        h.step(int(round(60.0 * US_TO_CLK)))  # watch well past 20 us turnaround
        assert len(h.rep_edges) == mark, f"NEGATIVE TEST FAILED ({name}): REP toggled! {h.rep_edges[mark:]}"
        # Immediate recovery check with a valid request
        d = (0x13 + recovery_seq * 29) & 0xFF
        recovery_seq += 1
        req = [0xA5, d, crc8_smbus([0xA5, d])]
        want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
        rep_edges, t_end, _ = h.send_request(req, idle_before_us=recovery_idle_us, wait_after_us=180.0)
        dec = decode_bmc8_reply(rep_edges, t_end)
        assert dec["bytes"] == want, f"RECOVERY FAILED after {name}: got {dec['bytes']} want {want}"

    # 4. Negative: gross out-of-spec bit rates
    neg_rates = [-50, -30, -25, -20, -15, -12, 12, 15, 20, 25, 30, 50, 100]
    for pct in neg_rates:
        bit_us = 4.0 * (1.0 + pct / 100.0)
        req = [0xA5, 0x42, crc8_smbus([0xA5, 0x42])]
        assert_rejected_and_recovers(f"rate_{pct:+d}%", lambda b=bit_us, r=req: h.send_request(r, bit_us=b, wait_after_us=5.0))
    print(f"[PASS] Out-of-spec bit rates rejected + recovered: {neg_rates}%")

    # 5. Negative: wrong address (with valid CRC8 over wrong address)
    for bad_addr in (0x5A, 0xA4, 0xA6, 0x00, 0xFF, 0x25, 0xB5):
        for d in (0x00, 0x42, 0xFF):
            req = [bad_addr, d, crc8_smbus([bad_addr, d])]
            assert_rejected_and_recovers(f"wrong_addr_{bad_addr:#04x}_{d:#04x}",
                                         lambda r=req: h.send_request(r, wait_after_us=5.0))
    print("[PASS] Wrong addresses (21 cases, both EOF parities) rejected + recovered")

    # 6. Negative: bad CRC-8 (all 8 single-bit flips + common bad CRCs + data/addr bit flips)
    for d in (d_low, d_hi):
        good_crc = crc8_smbus([0xA5, d])
        for bit in range(8):
            req = [0xA5, d, good_crc ^ (1 << bit)]
            assert_rejected_and_recovers(f"bad_crc_d{d:#04x}_b{bit}",
                                         lambda r=req: h.send_request(r, wait_after_us=5.0))
        req = [0xA5, d ^ 0x01, good_crc]
        assert_rejected_and_recovers(f"flipped_data_d{d:#04x}",
                                     lambda r=req: h.send_request(r, wait_after_us=5.0))
    print("[PASS] Bad CRC-8 & flipped payload bits (18 cases) rejected + recovered")

    # 7. Negative: invalid sync pulse widths
    bad_syncs = [
        ("1.0T/1.0T", 4.0, 4.0),
        ("1.25T/1.25T", 5.0, 5.0),
        ("1.75T/1.75T", 7.0, 7.0),
        ("2.0T/2.0T", 8.0, 8.0),
        ("6usH/4usL", 6.0, 4.0),
        ("4usH/6usL", 4.0, 6.0),
        ("6usH/2usL", 6.0, 2.0),
        ("6usH/8usL", 6.0, 8.0),
        ("8usH/6usL", 8.0, 6.0),
        ("5.2us/5.2us", 5.2, 5.2),
        ("6.8us/6.8us", 6.8, 6.8),
    ]
    valid_req = [0xA5, 0x3C, crc8_smbus([0xA5, 0x3C])]
    for label, sh, sl in bad_syncs:
        assert_rejected_and_recovers(f"bad_sync_{label}",
                                     lambda sh=sh, sl=sl: h.send_request(valid_req, sync_h_us=sh, sync_l_us=sl, wait_after_us=5.0))
    print(f"[PASS] Invalid sync pulse widths ({len(bad_syncs)} cases) rejected + recovered")

    # 8. Negative: invalid preamble lengths
    for pb in (0, 1, 4, 7, 9, 12, 17):
        assert_rejected_and_recovers(f"bad_preamble_{pb}",
                                     lambda pb=pb: h.send_request(valid_req, preamble_bits=pb, wait_after_us=5.0))
    print("[PASS] Invalid preamble lengths (0, 1, 4, 7, 9, 12, 17 bits) rejected + recovered")

    # 9. Negative: truncated frames (at preamble, sync, every byte boundary, mid-1-bit, missing EOF, stuck HIGH!)
    full_edges, _, _ = encode_bmc8_edges(valid_req)
    for cut in (1, 2, 7, 15, 16, 17, 18, 19, 25, 35, len(full_edges) - 3, len(full_edges) - 2):
        def drive_trunc(c=cut):
            h.step(int(42 * US_TO_CLK))
            h.drive_edges_us(full_edges[:c])
            # hold final state briefly (even if HIGH!) then return LOW
            h.step(int(12 * US_TO_CLK))
            h.req = 0
        assert_rejected_and_recovers(f"truncated_at_edge_{cut}", drive_trunc)

    # Missing EOF edge & malformed EOF tails
    for d in (d_low, d_hi):
        req = [0xA5, d, crc8_smbus([0xA5, d])]
        assert_rejected_and_recovers(f"omit_eof_edge_{d:#04x}",
                                     lambda r=req: (h.send_request(r, omit_eof_edge=True, wait_after_us=12.0)))
    req_hi = [0xA5, d_hi, crc8_smbus([0xA5, d_hi])]
    assert_rejected_and_recovers("eof_tail_stuck_high",
                                 lambda: h.send_request(req_hi, omit_eof_tail_fall=True, wait_after_us=12.0))
    assert_rejected_and_recovers("eof_tail_short_0.5us",
                                 lambda: h.send_request(req_hi, eof_tail_us=0.5, wait_after_us=5.0))
    assert_rejected_and_recovers("eof_tail_long_4.0us",
                                 lambda: h.send_request(req_hi, eof_tail_us=4.0, wait_after_us=5.0))
    print("[PASS] Truncated frames & malformed EOFs (17 cases) rejected + recovered")

    # 10. Negative: extra trailing bits (25-bit and 32-bit frames, both EOF parities)
    for d in (d_low, d_hi):
        req = [0xA5, d, crc8_smbus([0xA5, d])]
        for eb in ((0,), (1,), (1, 0, 1, 0, 0, 1, 1, 0)):
            assert_rejected_and_recovers(f"extra_bits_d{d:#04x}_{eb}",
                                         lambda r=req, eb=eb: h.send_request(r, extra_bits=eb, wait_after_us=5.0))
    print("[PASS] Extra trailing bits (6 cases) rejected + recovered")

    # 11. Negative: BMC phase violations (0.75T pulse, 1.25T pulse, asymmetric '1' bit)
    def drive_phase_violation(kind):
        h.step(int(42 * US_TO_CLK))
        edges, _, _ = encode_bmc8_edges(valid_req)
        # Mutate the first data bit (index 18..19)
        if kind == "0.75T":
            mut = list(edges[:19])
            t0 = edges[18][0]
            mut.append((t0 + 3.0, 0))
            mut.append((t0 + 6.0, 1))
            mut.append((t0 + 8.0, 0))
        elif kind == "1.25T":
            mut = list(edges[:19])
            t0 = edges[18][0]
            mut.append((t0 + 5.0, 0))
            mut.append((t0 + 9.0, 1))
            mut.append((t0 + 11.0, 0))
        else:  # unpaired half-bit (2us then 4us!)
            mut = list(edges[:19])
            t0 = edges[18][0]
            mut.append((t0 + 2.0, 0))
            mut.append((t0 + 6.0, 1))
            mut.append((t0 + 8.0, 0))
        h.drive_edges_us(mut)

    for kind in ("0.75T", "1.25T", "unpaired_half"):
        assert_rejected_and_recovers(f"phase_{kind}", lambda k=kind: drive_phase_violation(k))
    print("[PASS] BMC phase violations (0.75T, 1.25T, unpaired half-bit) rejected + recovered")

    # 12. Negative: short idle glitches (1 clk to 10 us, glitch burst, tight pre-frame glitch, mid-turnaround glitch)
    for g_clks in (1, 2, 5, 10, 24, 48, 96, 192, 480):
        def drive_glitch(gc=g_clks):
            h.step(int(20 * US_TO_CLK))
            h.req = 1
            h.step(gc)
            h.req = 0
        assert_rejected_and_recovers(f"idle_glitch_{g_clks}clk", drive_glitch, recovery_idle_us=15.0)

    def drive_glitch_burst():
        h.step(int(20 * US_TO_CLK))
        for _ in range(4):
            h.req = 1
            h.step(24)
            h.req = 0
            h.step(24)
    assert_rejected_and_recovers("idle_glitch_burst", drive_glitch_burst, recovery_idle_us=15.0)

    def drive_turnaround_glitch():
        edges_us, t_end_us, _ = encode_bmc8_edges(valid_req)
        edges_us.append((t_end_us + 10.0, 1))
        edges_us.append((t_end_us + 10.1, 0))
        h.step(int(42 * US_TO_CLK))
        h.drive_edges_us(edges_us)
    assert_rejected_and_recovers("turnaround_glitch", drive_turnaround_glitch)
    print("[PASS] Short idle glitches (1 clk..10 us, bursts, turnaround glitch) rejected + recovered")

    # 13. Full-duplex pipelining test: Request 2 arrives 40 us after Request 1's t_end (while Reply 1 is still transmitting!)
    h.step(int(45 * US_TO_CLK))
    r1 = [0xA5, 0x12, crc8_smbus([0xA5, 0x12])]
    r2 = [0xA5, 0xED, crc8_smbus([0xA5, 0xED])]
    e1, te1, _ = encode_bmc8_edges(r1)
    e2, te2, _ = encode_bmc8_edges(r2)
    t_r2_offset = te1 + 40.0  # starts right in the middle of Reply 1!
    combined = list(e1) + [(t + t_r2_offset, lvl) for t, lvl in e2]
    mark = len(h.rep_edges)
    t_start = h.chip.cycle
    h.drive_edges_us(combined)
    h.step(int(220 * US_TO_CLK))
    rep_all = h.rep_edges[mark:]
    # Split rep_all into Reply 1 and Reply 2 at the large gap (> 20 us = 960 clks)
    split = next(i + 1 for i in range(len(rep_all) - 1) if rep_all[i + 1][0] - rep_all[i][0] > 960)
    dec1 = decode_bmc8_reply(rep_all[:split], t_start + int(round(te1 * US_TO_CLK)))
    dec2 = decode_bmc8_reply(rep_all[split:], t_start + int(round((t_r2_offset + te2) * US_TO_CLK)))
    assert dec1["bytes"] == [0x5A, 0x12 ^ 0xA5, crc8_smbus([0x5A, 0x12 ^ 0xA5])]
    assert dec2["bytes"] == [0x5A, 0xED ^ 0xA5, crc8_smbus([0x5A, 0xED ^ 0xA5])]
    h.check_health()
    print(f"[PASS] Overlapped/pipelined 2-core test (Req2 during Rep1!): "
          f"Rep1 turnaround={dec1['turnaround_us']:.3f} us, Rep2 turnaround={dec2['turnaround_us']:.3f} us")

    print("\nALL PYTHON GOLDEN-MODEL VERIFICATION TESTS PASSED!")


if __name__ == "__main__":
    run_all_tests()
