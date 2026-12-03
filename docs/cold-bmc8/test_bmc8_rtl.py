"""Cocotb RTL verification of the autonomous BMC-8 Transponder on the frozen 3-core chip.

Loads firmware strictly through load_bmc8.build_frames() over the real SPI host port,
then keeps CS_n=1, SCK=0 continuously idle for the entire autonomous test sequence.

Run with:
    PYTHONPATH=docs/cold-bmc8:test:tools \\
        make -C test PE_CLK_NS=20.834 COCOTB_TEST_MODULES=test_bmc8_rtl
"""

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, Timer, ValueChange
from cocotb.utils import get_sim_time

from pe import sim
from test import BUILD_ID, CLK_NS, setup

import load_bmc8
from verify_bmc8 import crc8_smbus, encode_bmc8_edges


async def assert_spi_idle(dut):
    """Fail immediately if CS_n drops or SCK toggles during autonomous operation."""
    while True:
        val = int(dut.ui_in.value)
        assert (val & 0xC0) == 0x80, f"Host SPI became active during autonomous run: ui_in={val:#04x}"
        await ValueChange(dut.ui_in)


async def record_rep_edges(dut, edges_ps):
    """Record every transition (time_ps, level) on REP = uo_out[0]."""
    prev = int(dut.uo_out.value) & 1
    while True:
        await ValueChange(dut.uo_out)
        cur = int(dut.uo_out.value) & 1
        if cur != prev:
            edges_ps.append((int(get_sim_time(unit="ps")), cur))
            prev = cur


async def drive_req_edges_ps(spi, edges_us, *, phase_ps=0):
    """Drive a BMC-8 waveform onto REQ = ui_in[0] with picosecond timing."""
    if phase_ps:
        await Timer(phase_ps, unit="ps")
    t_origin = int(get_sim_time(unit="ps"))
    prev_ps = 0
    for t_us, lvl in edges_us:
        target_ps = round(t_us * 1_000_000)
        dt = target_ps - prev_ps
        if dt > 0:
            await Timer(dt, unit="ps")
            prev_ps = target_ps
        spi.set_low_inputs(lvl & 1)
    return t_origin


def decode_reply_ps(edges_ps, t_end_ps):
    """Strictly decode a BMC-8 reply waveform in picoseconds against the spec."""
    assert edges_ps, "Expected reply edges on REP (uo[0]), got none"
    assert edges_ps[0][1] == 1, f"Reply must start rising: {edges_ps[0]}"
    assert edges_ps[-1][1] == 0, f"Reply must return LOW: {edges_ps[-1]}"
    for (t0, l0), (t1, l1) in zip(edges_ps, edges_ps[1:]):
        assert l0 != l1 and t1 > t0, f"Non-alternating reply edges: {(t0, l0)} -> {(t1, l1)}"

    turn_us = (edges_ps[0][0] - t_end_ps) / 1_000_000.0
    assert 18.0 <= turn_us <= 22.0, f"Turnaround {turn_us:.3f} us outside [18.0, 22.0] us"

    pulses = [(edges_ps[i + 1][0] - edges_ps[i][0], edges_ps[i][1])
              for i in range(len(edges_ps) - 1)]
    max_err_pct = 0.0

    def check_width(w_ps, nom_us, label):
        nonlocal max_err_pct
        w_us = w_ps / 1_000_000.0
        err_pct = abs(w_us - nom_us) / nom_us * 100.0
        max_err_pct = max(max_err_pct, err_pct)
        assert err_pct <= 5.0, f"{label}: {w_us:.4f} us vs {nom_us:.4f} us ({err_pct:.2f}%)"

    idx = 0
    assert len(pulses) >= 18
    for p in range(16):
        w, lvl = pulses[idx]
        assert lvl == (1 if p % 2 == 0 else 0)
        check_width(w, 2.0, f"preamble[{p}]")
        idx += 1

    w, lvl = pulses[idx]
    assert lvl == 1
    check_width(w, 6.0, "sync_H")
    idx += 1

    w, lvl = pulses[idx]
    assert lvl == 0
    check_width(w, 6.0, "sync_L")
    idx += 1

    bits = []
    expected_lvl = 1
    for b_idx in range(24):
        assert idx < len(pulses), f"Truncated reply at bit {b_idx}"
        w, lvl = pulses[idx]
        assert lvl == expected_lvl
        if w < 3_000_000:  # < 3.0 us -> half-bit ('1')
            check_width(w, 2.0, f"bit[{b_idx}].h1")
            idx += 1
            assert idx < len(pulses)
            w2, lvl2 = pulses[idx]
            assert lvl2 == (expected_lvl ^ 1)
            check_width(w2, 2.0, f"bit[{b_idx}].h2")
            idx += 1
            bits.append(1)
        else:
            check_width(w, 4.0, f"bit[{b_idx}].full")
            idx += 1
            bits.append(0)
            expected_lvl ^= 1

    if expected_lvl == 0:
        assert idx == len(pulses), f"Unexpected trailing pulses: {pulses[idx:]}"
    else:
        assert idx == len(pulses) - 1, f"Expected single EOF HIGH tail: {pulses[idx:]}"
        w, lvl = pulses[idx]
        assert lvl == 1
        check_width(w, 2.0, "eof_tail")

    out_bytes = []
    for byte_i in range(3):
        val = 0
        for bit_i in range(8):
            val = (val << 1) | bits[byte_i * 8 + bit_i]
        out_bytes.append(val)

    return {
        "bytes": out_bytes,
        "turnaround_us": turn_us,
        "max_pulse_err_pct": max_err_pct,
    }


async def send_and_capture(spi, rep_edges, payload, *, idle_us=42.0, wait_us=180.0,
                           phase_ps=0, bit_us=4.0, preamble_bits=8,
                           sync_h_us=None, sync_l_us=None, eof_tail_us=None,
                           omit_eof_edge=False, omit_eof_tail_fall=False, extra_bits=()):
    spi.set_low_inputs(0)
    await Timer(round(idle_us * 1_000_000), unit="ps")
    mark = len(rep_edges)
    edges_us, t_end_us, _ = encode_bmc8_edges(
        payload, bit_us=bit_us, preamble_bits=preamble_bits,
        sync_h_us=sync_h_us, sync_l_us=sync_l_us, eof_tail_us=eof_tail_us,
        omit_eof_edge=omit_eof_edge, omit_eof_tail_fall=omit_eof_tail_fall,
        extra_bits=extra_bits,
    )
    t_origin = await drive_req_edges_ps(spi, edges_us, phase_ps=phase_ps)
    t_end_ps = t_origin + round(t_end_us * 1_000_000)
    await Timer(round(wait_us * 1_000_000), unit="ps")
    spi.set_low_inputs(0)
    return rep_edges[mark:], t_end_ps


@cocotb.test(timeout_time=30, timeout_unit="ms")
async def test_bmc8_transponder_rtl(dut):
    assert BUILD_ID == 0x50453303, f"Expected 3-core v0.3 build, got {BUILD_ID:#010x}"
    assert abs(CLK_NS - 20.834) < 0.01, f"Expected 48 MHz clock (20.834 ns), got {CLK_NS}"

    spi = await setup(dut)
    await ClockCycles(dut.clk, 4)
    assert await spi.read(sim.A_ID) == [BUILD_ID]

    # Load firmware strictly via load_bmc8.build_frames() over SPI
    frames = load_bmc8.build_frames()
    for frame in frames:
        await spi.xfer(frame)
    await ClockCycles(dut.clk, 10)
    assert (int(dut.uo_out.value) & 1) == 0, "REP must idle LOW after firmware load"

    # Autonomous section: SPI stays strictly idle (CS_n=1, SCK=0) throughout!
    rep_edges = []
    watchers = [
        cocotb.start_soon(assert_spi_idle(dut)),
        cocotb.start_soon(record_rep_edges(dut, rep_edges)),
    ]

    try:
        # 1. Valid payloads across asynchronous sub-cycle phases
        test_data = [0x00, 0xFF, 0xA5, 0x5A, 0x01, 0x80, 0x3C, 0xC3, 0x55, 0xAA]
        phases_ps = [0, 5208, 10417, 15625]
        turn_min, turn_max, worst_err = 999.0, 0.0, 0.0
        for i, d in enumerate(test_data):
            await FallingEdge(dut.clk)
            req = [0xA5, d, crc8_smbus([0xA5, d])]
            want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
            got_edges, t_end_ps = await send_and_capture(
                spi, rep_edges, req, phase_ps=phases_ps[i % len(phases_ps)]
            )
            dec = decode_reply_ps(got_edges, t_end_ps)
            assert dec["bytes"] == want, f"DATA={d:#04x}: got {dec['bytes']} want {want}"
            turn_min = min(turn_min, dec["turnaround_us"])
            turn_max = max(turn_max, dec["turnaround_us"])
            worst_err = max(worst_err, dec["max_pulse_err_pct"])
        dut._log.info(
            "RTL positive payloads (%d): all exact, turnaround=[%.3f, %.3f] us, max TX pulse err=%.3f%%",
            len(test_data), turn_min, turn_max, worst_err,
        )

        # 2. Bit-rate tolerance sweep (-7% .. +7%, exceeding +/-6% requirement)
        for pct in (-7, -6, -3, 3, 6, 7):
            d = (0x20 + (pct + 10) * 11) & 0xFF
            req = [0xA5, d, crc8_smbus([0xA5, d])]
            want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
            got_edges, t_end_ps = await send_and_capture(
                spi, rep_edges, req, bit_us=4.0 * (1.0 + pct / 100.0), phase_ps=7812
            )
            dec = decode_reply_ps(got_edges, t_end_ps)
            assert dec["bytes"] == want, f"rate {pct:+d}% failed: {dec}"
        dut._log.info("RTL bit-rate sweep (-7%%..+7%%): all passed")

        # Helper for negative tests + immediate recovery verification
        rec_idx = 0

        async def check_reject_and_recover(label, coro):
            nonlocal rec_idx
            mark = len(rep_edges)
            await coro
            spi.set_low_inputs(0)
            await Timer(45_000_000, unit="ps")  # wait 45 us (> turnaround)
            assert len(rep_edges) == mark, f"RTL NEGATIVE FAILED ({label}): REP moved! {rep_edges[mark:]}"
            # Verify clean recovery with a valid request
            d = (0x41 + rec_idx * 19) & 0xFF
            rec_idx += 1
            req = [0xA5, d, crc8_smbus([0xA5, d])]
            want = [0x5A, d ^ 0xA5, crc8_smbus([0x5A, d ^ 0xA5])]
            got_edges, t_end_ps = await send_and_capture(spi, rep_edges, req, idle_us=5.0)
            dec = decode_reply_ps(got_edges, t_end_ps)
            assert dec["bytes"] == want, f"RTL RECOVERY FAILED after {label}: {dec}"

        valid_req = [0xA5, 0x77, crc8_smbus([0xA5, 0x77])]

        # 3. Negative: wrong address
        await check_reject_and_recover(
            "wrong_addr",
            send_and_capture(spi, rep_edges, [0x5A, 0x77, crc8_smbus([0x5A, 0x77])], wait_us=10.0),
        )
        # 4. Negative: bad CRC-8
        await check_reject_and_recover(
            "bad_crc",
            send_and_capture(spi, rep_edges, [0xA5, 0x77, crc8_smbus([0xA5, 0x77]) ^ 0x01], wait_us=10.0),
        )
        # 5. Negative: truncated frame (stops mid-data)
        async def drive_truncated():
            await Timer(42_000_000, unit="ps")
            edges_us, _, _ = encode_bmc8_edges(valid_req)
            await drive_req_edges_ps(spi, edges_us[:26])
            await Timer(10_000_000, unit="ps")
            spi.set_low_inputs(0)
        await check_reject_and_recover("truncated_mid_data", drive_truncated())

        # 6. Negative: invalid sync widths (4 us, 5 us, 7 us, 8 us, asymmetric 6/4 us)
        for label, sh, sl in (("sync_4us", 4.0, 4.0), ("sync_5us", 5.0, 5.0),
                              ("sync_7us", 7.0, 7.0), ("sync_6_4us", 6.0, 4.0)):
            await check_reject_and_recover(
                label,
                send_and_capture(spi, rep_edges, valid_req, sync_h_us=sh, sync_l_us=sl, wait_us=10.0),
            )

        # 7. Negative: invalid preamble (4 bits instead of 8) & extra trailing bit
        await check_reject_and_recover(
            "short_preamble_4",
            send_and_capture(spi, rep_edges, valid_req, preamble_bits=4, wait_us=10.0),
        )
        await check_reject_and_recover(
            "extra_trailing_bit",
            send_and_capture(spi, rep_edges, valid_req, extra_bits=(1,), wait_us=10.0),
        )

        # 8. Negative: short idle glitches (100 ns, 500 ns, 2.0 us)
        for g_ns in (100, 500, 2000):
            async def drive_glitch(ns=g_ns):
                await Timer(20_000_000, unit="ps")
                spi.set_low_inputs(1)
                await Timer(ns * 1000, unit="ps")
                spi.set_low_inputs(0)
            await check_reject_and_recover(f"idle_glitch_{g_ns}ns", drive_glitch())

        # 9. Negative: gross out-of-spec bit rates (-20%, -15%, +15%, +20%)
        for pct in (-20, -15, 15, 20):
            await check_reject_and_recover(
                f"rate_{pct:+d}pct",
                send_and_capture(spi, rep_edges, valid_req, bit_us=4.0 * (1.0 + pct / 100.0), wait_us=10.0),
            )

        # 10. Pipelined/overlapped 2-core test: Req 2 starts 40 us after Req 1's t_end (during Rep 1!)
        await Timer(45_000_000, unit="ps")
        r1 = [0xA5, 0x12, crc8_smbus([0xA5, 0x12])]
        r2 = [0xA5, 0xED, crc8_smbus([0xA5, 0xED])]
        e1, te1, _ = encode_bmc8_edges(r1)
        e2, te2, _ = encode_bmc8_edges(r2)
        off_us = te1 + 40.0
        combined = list(e1) + [(t + off_us, lvl) for t, lvl in e2]
        mark = len(rep_edges)
        t_origin = await drive_req_edges_ps(spi, combined)
        await Timer(220_000_000, unit="ps")
        both = rep_edges[mark:]
        split = next(i + 1 for i in range(len(both) - 1) if both[i + 1][0] - both[i][0] > 20_000_000)
        d1 = decode_reply_ps(both[:split], t_origin + round(te1 * 1_000_000))
        d2 = decode_reply_ps(both[split:], t_origin + round((off_us + te2) * 1_000_000))
        assert d1["bytes"] == [0x5A, 0x12 ^ 0xA5, crc8_smbus([0x5A, 0x12 ^ 0xA5])]
        assert d2["bytes"] == [0x5A, 0xED ^ 0xA5, crc8_smbus([0x5A, 0xED ^ 0xA5])]
        dut._log.info(
            "RTL overlapped 2-core test passed: Rep1 turn=%.3f us, Rep2 turn=%.3f us",
            d1["turnaround_us"], d2["turnaround_us"],
        )
    finally:
        for w in watchers:
            w.cancel()

    # Post-run health check over SPI (after autonomous test ended)
    for c in (0, 1):
        st, = await spi.read(sim.core_reg(c, sim.C_STATUS))
        assert (st & ((1 << 13) | (1 << 14))) == 0, f"Core {c} halted/faulted: status={st:#x}"
    assert (int(dut.uo_out.value) & 1) == 0, "REP must end LOW"
    dut._log.info("ALL RTL BMC-8 TRANSPONDER TESTS PASSED!")
