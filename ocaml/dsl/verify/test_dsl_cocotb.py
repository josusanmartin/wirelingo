"""Cocotb RTL & Slow-Corner SDF verification of all 4 wlcc-compiled protocols
on the frozen 3-core Wirelingo chip (`tt_um_josusanmartin_protoemu`).

Loads every compiled .pasm strictly through the real SPI host port (ui[7:5]/uo[7])
and measures pin waveforms with picosecond resolution (`get_sim_time(unit='ps')`).

Run on frozen 3-core RTL:
    PYTHONPATH=ocaml/dsl/verify:test:tools \\
        make -C test PE_CLK_NS=20 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 \\
        COCOTB_TEST_MODULES=test_dsl_cocotb

Run on authenticated v0.4 (ttihp27a) slow-corner SDF via flow/sdf_prep.py +
GATES=yes SDF=... GATE_LEVEL_NETLIST=... SDF_MTM=typ TB_EXT_DELAY=4 FST=-none.
"""

import hashlib
import json
import os
import pathlib
import re
import subprocess

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge, ValueChange
from cocotb.utils import get_sim_time

from pe import asm, host, postfreeze as pf, sim
from test import BUILD_ID, CLK_NS, PROFILE, SpiSlave, UIO, UO, setup

ROOT = pathlib.Path(__file__).resolve().parents[3]
WLCC = ROOT / "ocaml/_build/default/bin/wlcc.exe"
EXAMPLES = ROOT / "ocaml/dsl/examples"
CLK_PS = round(CLK_NS * 1000)


def compile_wld(name):
    wld = EXAMPLES / f"{name}.wld"
    res = subprocess.run(
        [str(WLCC), "compile", str(wld)],
        capture_output=True,
        text=True,
        check=True,
    )
    prog = asm.assemble(res.stdout)
    return prog, res.stdout


def collect_pdk_provenance():
    """Authenticate the 5 official IHP PDK models against docs/judge/pdk-models.json
    and compute raw netlist / date-zeroed SDF SHA-256 digests with zero local paths."""
    prov = {}
    pdk_root = os.environ.get("PDK_ROOT")
    if pdk_root and (os.environ.get("GATES") == "yes" or os.environ.get("DSL_EXPECT_SDF") == "1"):
        manifest = json.loads((ROOT / "docs/judge/pdk-models.json").read_text())
        pdk_dir = pathlib.Path(pdk_root)
        digests = {}
        for rel_path, expected_sha in manifest["sha256"].items():
            model_file = pdk_dir / rel_path
            if not model_file.is_file():
                raise FileNotFoundError(f"Missing official PDK model: {rel_path}")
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
    raw_nl = os.environ.get("DSL_RAW_NL")
    if raw_nl:
        prov["netlist_sha256"] = hashlib.sha256(pathlib.Path(raw_nl).read_bytes()).hexdigest()
    raw_sdf = os.environ.get("DSL_RAW_SDF")
    if raw_sdf:
        raw_bytes = pathlib.Path(raw_sdf).read_bytes()
        normalized, dates = re.subn(rb'(?m)^ \(DATE "[^"\r\n]*"\)$', b' (DATE "")', raw_bytes)
        if dates != 1:
            raise ValueError(f"Expected 1 OpenSTA DATE record in SDF, found {dates}")
        prov["sdf_date_zeroed_sha256"] = hashlib.sha256(normalized).hexdigest()
    return prov


def assert_sdf_if_required(sdf_delayed, clk_to_q_ps, name):
    """Fail immediately if an SDF-labeled run silently ran with zero clock-to-pin delay."""
    expect_sdf = (
        os.environ.get("DSL_EXPECT_SDF") == "1"
        or bool(os.environ.get("DSL_RAW_SDF"))
        or bool(os.environ.get("SDF"))
    )
    if expect_sdf:
        assert sdf_delayed, (
            f"DSL {name}: SDF-labeled run observed zero clock-to-pin delay (clk_to_pin_ps={clk_to_q_ps})"
        )


def record_result(key, data):
    out_path = os.environ.get("DSL_RESULTS_JSON")
    if not out_path:
        return
    p = pathlib.Path(out_path)
    p.parent.mkdir(parents=True, exist_ok=True)
    cur = json.loads(p.read_text()) if p.exists() else {}
    prov = collect_pdk_provenance()
    if prov:
        cur["_provenance"] = prov
    cur[key] = data
    p.write_text(json.dumps(cur, indent=2) + "\n")


def safe_bit(sig, bit):
    s = str(sig.value)
    idx = len(s) - 1 - bit
    if idx < 0 or idx >= len(s):
        return None
    ch = s[idx]
    if ch == "0":
        return 0
    if ch == "1":
        return 1
    return None


async def watch_pin(sig, bit, edges_ps):
    """Record every resolved (time_ps, 0|1) transition on `sig[bit]`."""
    prev = safe_bit(sig, bit)
    if prev is not None:
        edges_ps.append((int(get_sim_time(unit="ps")), prev))
    while True:
        await ValueChange(sig)
        cur = safe_bit(sig, bit)
        if cur is not None and cur != prev:
            edges_ps.append((int(get_sim_time(unit="ps")), cur))
            prev = cur


def sdf_delay_stats(edges_ps, t_clk_rise_ps):
    """Measure pin transition offsets relative to rising clock edges (0 ps in zero-delay RTL,
    real gate+interconnect clock-to-pad delay in SDF)."""
    offsets = [(t - t_clk_rise_ps) % CLK_PS for t, _ in edges_ps[1:]]
    if not offsets:
        return False, [0, 0]
    return any(o != 0 for o in offsets), [min(offsets), max(offsets)]


@cocotb.test()
async def test_dsl_uart_tx(dut):
    """Verify wlcc-compiled uart_tx.wld (4 words) on core 0 at 50 MHz (320 ns/bit)."""
    spi = await setup(dut)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    assert (await spi.read(sim.A_ID))[0] == BUILD_ID
    prog, _ = compile_wld("uart_tx")
    assert len(prog.words) == 4

    # Preload 8 diverse bytes into core 0's 8-deep TX FIFO before starting (back-to-back stream)
    msg = b"WLCC!\x00\x55\xaa"
    await spi.apply(host.load_program(0, prog, 0, profile=PROFILE))
    await spi.write(sim.core_reg(0, sim.C_FIFO), list(msg), fixed=True)

    edges_ps = []
    mon = cocotb.start_soon(watch_pin(dut.uo_out, 0, edges_ps))
    await spi.apply(host.start_writes(1, 0))

    # 8 bytes * 10 bits * 16 clks/bit = 1280 clks + 16 clks initial pull + margin
    await ClockCycles(dut.clk, 1450)
    mon.cancel()

    bit_ps = 16 * CLK_PS  # 320_000 ps = 320 ns

    def sample_at(t_ps):
        val = edges_ps[0][1]
        for et, el in edges_ps:
            if et <= t_ps:
                val = el
            else:
                break
        return val

    cur_t = None
    for et, el in edges_ps:
        if el == 1:
            cur_t = et
            break
    assert cur_t is not None, f"UART TX never idled high: {edges_ps[:6]}"

    decoded = bytearray()
    framing_errors = 0
    edge_errs_ps = []
    for i, (et, el) in enumerate(edges_ps):
        if et > cur_t and el == 0:
            assert sample_at(et + bit_ps // 2) == 0, f"start bit error at {et} ps"
            byte_val = 0
            for b in range(8):
                val = sample_at(et + int((1.5 + b) * bit_ps))
                byte_val |= val << b
            if sample_at(et + int(9.5 * bit_ps)) != 1:
                framing_errors += 1
            decoded.append(byte_val)
            frame_end = et + 10 * bit_ps
            for et2, _ in edges_ps[i + 1 :]:
                if et2 >= frame_end - bit_ps // 4:
                    break
                dt = et2 - et
                nearest = round(dt / bit_ps) * bit_ps
                edge_errs_ps.append(abs(dt - nearest))
            cur_t = et + int(9.5 * bit_ps)

    assert bytes(decoded) == msg, f"UART decoded {bytes(decoded)!r} != {msg!r}"
    assert framing_errors == 0
    max_err_ps = max(edge_errs_ps) if edge_errs_ps else 0
    assert max_err_ps <= 2000, f"UART max edge error {max_err_ps} ps > 2000 ps"

    sdf_delayed, clk_to_q_ps = sdf_delay_stats(edges_ps, t_clk_rise_ps)
    assert_sdf_if_required(sdf_delayed, clk_to_q_ps, "uart_tx")
    res = {
        "protocol": "uart_tx",
        "core": 0,
        "words": len(prog.words),
        "bytes_verified": len(msg),
        "framing_errors": framing_errors,
        "nominal_bit_ps": bit_ps,
        "max_edge_err_ps": max_err_ps,
        "max_edge_err_pct": round(max_err_ps / bit_ps * 100.0, 4),
        "clk_to_pin_ps": clk_to_q_ps,
        "sdf_delayed": sdf_delayed,
        "pass": True,
    }
    record_result("uart_tx", res)
    dut._log.info(f"DSL uart_tx PASS: {res}")


@cocotb.test()
async def test_dsl_spi_master(dut):
    """Verify wlcc-compiled spi_master.wld (2 words) on core 2 at 50 MHz (6.25 MHz SCK)."""
    spi = await setup(dut)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    prog, _ = compile_wld("spi_master")
    assert len(prog.words) == 2

    SCK, MOSI, MISO = UIO(2), UIO(3), UIO(4)
    c = 2
    await spi.apply(host.pin_owner_writes({SCK: c, MOSI: c, MISO: c}, profile=PROFILE))
    await spi.write(sim.A_POE, [(1 << SCK) | (1 << MOSI)])

    tx = [0xA5, 0x0F, 0xFF, 0x00, 0x3C, 0xC3]
    resp = [0xC3, 0x5A, 0x01, 0x80, 0xE7, 0x42]
    slave = SpiSlave(dut, SCK, MOSI, MISO, resp)

    await spi.apply(host.load_program(c, prog, c * 256, profile=PROFILE))
    await spi.write(sim.core_reg(c, sim.C_FIFO), [b << 24 for b in tx], fixed=True)

    sck_edges_ps = []
    mon = cocotb.start_soon(watch_pin(dut.uio_out, SCK, sck_edges_ps))
    await spi.apply(host.start_writes(1 << c, 0))

    # 6 bytes * 8 bits * 8 clks/bit = 384 clks + margin (no SPI status polling needed!)
    await ClockCycles(dut.clk, 460)
    mon.cancel()
    slave.task.cancel()

    got = await spi.read(sim.core_reg(c, sim.C_FIFO), len(tx), fixed=True)
    assert list(slave.rx) == tx, f"SPI MOSI {list(slave.rx)} != {tx}"
    assert [g & 0xFF for g in got] == resp, f"SPI MISO {[g & 0xFF for g in got]} != {resp}"

    hi_ps = []
    lo_ps = []
    for (t0, l0), (t1, l1) in zip(sck_edges_ps, sck_edges_ps[1:]):
        dt = t1 - t0
        if l0 == 1 and l1 == 0:
            hi_ps.append(dt)
        elif l0 == 0 and l1 == 1 and dt < 200_000:
            lo_ps.append(dt)

    nom_phase_ps = 4 * CLK_PS  # 80_000 ps = 80 ns
    assert len(hi_ps) == len(tx) * 8, f"expected {len(tx)*8} SCK highs, got {len(hi_ps)}"
    assert len(lo_ps) == len(tx) * 8 - 1, f"expected {len(tx)*8 - 1} SCK lows, got {len(lo_ps)}"
    max_err_ps = max(abs(x - nom_phase_ps) for x in hi_ps + lo_ps)
    assert max_err_ps <= 2000, f"SPI SCK max phase error {max_err_ps} ps > 2000 ps"

    sdf_delayed, clk_to_q_ps = sdf_delay_stats(sck_edges_ps, t_clk_rise_ps)
    assert_sdf_if_required(sdf_delayed, clk_to_q_ps, "spi_master")
    res = {
        "protocol": "spi_master",
        "core": c,
        "words": len(prog.words),
        "bytes_exchanged": len(tx),
        "sck_pulses": len(hi_ps),
        "nominal_phase_ps": nom_phase_ps,
        "sck_high_ps": [min(hi_ps), max(hi_ps)],
        "sck_low_ps": [min(lo_ps), max(lo_ps)],
        "max_phase_err_ps": max_err_ps,
        "max_phase_err_pct": round(max_err_ps / nom_phase_ps * 100.0, 4),
        "clk_to_pin_ps": clk_to_q_ps,
        "sdf_delayed": sdf_delayed,
        "pass": True,
    }
    record_result("spi_master", res)
    dut._log.info(f"DSL spi_master PASS: {res}")


@cocotb.test()
async def test_dsl_ws2812(dut):
    """Verify wlcc-compiled ws2812.wld (4 words) on core 0 at 50 MHz (exact 20 ns clock)."""
    spi = await setup(dut)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    prog, _ = compile_wld("ws2812")
    assert len(prog.words) == 4

    colours = [0xFF0000, 0x00A55A, 0x123456]
    await spi.apply(host.load_program(0, prog, 0, profile=PROFILE))
    await spi.write(sim.core_reg(0, sim.C_FIFO), [c << 8 for c in colours], fixed=True)

    edges_ps = []
    mon = cocotb.start_soon(watch_pin(dut.uo_out, 0, edges_ps))
    await spi.apply(host.start_writes(1, 0))

    await ClockCycles(dut.clk, len(colours) * 24 * 62 + 120)
    mon.cancel()

    highs_ps = []
    lows_ps = []
    for (t0, l0), (t1, l1) in zip(edges_ps, edges_ps[1:]):
        if l0 == 1 and l1 == 0:
            highs_ps.append(t1 - t0)
        elif l0 == 0 and l1 == 1:
            lows_ps.append(t1 - t0)
    lows_ps = lows_ps[1:]
    assert len(highs_ps) == len(colours) * 24, f"expected {len(colours)*24} WS2812 bits, got {len(highs_ps)}"
    assert len(lows_ps) == len(colours) * 24 - 1

    bits = [1 if h > 600_000 else 0 for h in highs_ps]
    got = [int("".join(map(str, bits[24 * i : 24 * i + 24])), 2) for i in range(len(colours))]
    assert got == colours, f"WS2812 decoded {[hex(g) for g in got]} != {[hex(c) for c in colours]}"

    t0h = [h for b, h in zip(bits, highs_ps) if b == 0]
    t1h = [h for b, h in zip(bits, highs_ps) if b == 1]
    t0l = [lo for b, lo in zip(bits[:-1], lows_ps) if b == 0]
    t1l = [lo for b, lo in zip(bits[:-1], lows_ps) if b == 1]
    periods = [h + lo for h, lo in zip(highs_ps[:-1], lows_ps)]

    max_err_ps = max(
        [abs(x - 400_000) for x in t0h]
        + [abs(x - 800_000) for x in t1h]
        + [abs(x - 840_000) for x in t0l]
        + [abs(x - 440_000) for x in t1l]
        + [abs(x - 1_240_000) for x in periods]
    )
    assert max_err_ps <= 2000, f"WS2812 max timing error {max_err_ps} ps > 2000 ps"

    sdf_delayed, clk_to_q_ps = sdf_delay_stats(edges_ps, t_clk_rise_ps)
    assert_sdf_if_required(sdf_delayed, clk_to_q_ps, "ws2812")
    res = {
        "protocol": "ws2812",
        "core": 0,
        "words": len(prog.words),
        "leds_verified": len(colours),
        "bits_verified": len(bits),
        "t0h_ps": [min(t0h), max(t0h)],
        "t1h_ps": [min(t1h), max(t1h)],
        "t0l_ps": [min(t0l), max(t0l)],
        "t1l_ps": [min(t1l), max(t1l)],
        "period_ps": [min(periods), max(periods)],
        "max_err_ps": max_err_ps,
        "max_err_pct": round(max_err_ps / 400_000 * 100.0, 4),
        "clk_to_pin_ps": clk_to_q_ps,
        "sdf_delayed": sdf_delayed,
        "pass": True,
    }
    record_result("ws2812", res)
    dut._log.info(f"DSL ws2812 PASS: {res}")


@cocotb.test()
async def test_dsl_dshot600(dut):
    """Verify wlcc-compiled dshot600.wld (24 words) on core 1 at 50 MHz."""
    spi = await setup(dut)
    await RisingEdge(dut.clk)
    t_clk_rise_ps = int(get_sim_time(unit="ps"))
    prog, _ = compile_wld("dshot600")
    assert len(prog.words) == 24

    c = 1
    ESC = UO(0)
    await spi.apply(host.pin_owner_writes({ESC: c}, profile=PROFILE))

    vals = [(0, 0), (1047, 1), (2047, 0)]
    await spi.apply(host.load_program(c, prog, c * 256, profile=PROFILE))
    await spi.write(sim.core_reg(c, sim.C_R0), [0])
    # Preload 3 commands into TX FIFO; 4th frame verifies empty-FIFO last-value repeat!
    await spi.write(sim.core_reg(c, sim.C_FIFO), [(t << 1) | k for t, k in vals], fixed=True)

    edges_ps = []
    mon = cocotb.start_soon(watch_pin(dut.uo_out, 0, edges_ps))
    await spi.apply(host.start_writes(1 << c, 0))

    # 4 frames * 1844 clks = 7376 clks; stop cleanly in the idle-low gap after frame 4
    await ClockCycles(dut.clk, 4 * 1844 - 200)
    t_end_ns = get_sim_time(unit="ps") / 1000.0
    mon.cancel()

    BIT_NS = 1e9 / 600e3  # 1666.667 ns
    edges_ns = [(t / 1000.0, lvl) for t, lvl in edges_ps]
    frames = pf.dshot_decode(edges_ns, t_end_ns, BIT_NS)
    assert len(frames) >= 4, f"expected >= 4 DShot600 frames, got {len(frames)}"
    frames = frames[:4]
    assert all(len(b) == 16 for _, b, _, _ in frames), [len(b) for _, b, _, _ in frames]

    got = [pf.bits_value(b) for _, b, _, _ in frames]
    want = [pf.dshot_frame(t, k) for t, k in vals] + [pf.dshot_frame(*vals[-1])]
    assert got == want, f"DShot600 {[hex(g) for g in got]} != {[hex(w) for w in want]}"

    t0h_ps = [round(h * 1000) for _, b, hs, _ in frames for x, h in zip(b, hs) if not x]
    t1h_ps = [round(h * 1000) for _, b, hs, _ in frames for x, h in zip(b, hs) if x]
    bit_ps = [round(p * 1000) for _, _, _, ps in frames for p in ps]
    starts_ps = [round(t * 1000) for t, _, _, _ in frames]
    fper_ps = [b - a for a, b in zip(starts_ps, starts_ps[1:])]

    max_quant_err_ps = max(
        [abs(x - 620_000) for x in t0h_ps]
        + [abs(x - 1_240_000) for x in t1h_ps]
        + [abs(x - 1_660_000) for x in bit_ps]
        + [abs(x - 36_880_000) for x in fper_ps]
    )
    assert max_quant_err_ps <= 2000, f"DShot600 max quantized error {max_quant_err_ps} ps > 2000 ps"

    sdf_delayed, clk_to_q_ps = sdf_delay_stats(edges_ps, t_clk_rise_ps)
    assert_sdf_if_required(sdf_delayed, clk_to_q_ps, "dshot600")
    res = {
        "protocol": "dshot600",
        "core": c,
        "words": len(prog.words),
        "frames_verified": len(frames),
        "repeat_verified": got[3] == got[2],
        "t0h_ps": [min(t0h_ps), max(t0h_ps)],
        "t1h_ps": [min(t1h_ps), max(t1h_ps)],
        "bit_ps": [min(bit_ps), max(bit_ps)],
        "frame_period_ps": [min(fper_ps), max(fper_ps)],
        "max_quantized_err_ps": max_quant_err_ps,
        "max_quantized_err_pct": round(max_quant_err_ps / 620_000 * 100.0, 4),
        "max_spec_err_ns": round(
            max(
                max(abs(x / 1000.0 - 625.0) for x in t0h_ps),
                max(abs(x / 1000.0 - 1250.0) for x in t1h_ps),
                max(abs(x / 1000.0 - BIT_NS) for x in bit_ps),
            ),
            3,
        ),
        "clk_to_pin_ps": clk_to_q_ps,
        "sdf_delayed": sdf_delayed,
        "pass": True,
    }
    record_result("dshot600", res)
    dut._log.info(f"DSL dshot600 PASS: {res}")
