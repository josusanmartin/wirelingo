#!/usr/bin/env python3
"""Dual-assembler parity (wl_asm.exe vs tools/pe/asm.py) and cycle-model
verification of all 4 wlcc-compiled Wirelingo Protocol DSL examples."""

import json
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools"))

from pe import asm, host, postfreeze as pf, sim  # noqa: E402
from pe.modelhost import ModelHost  # noqa: E402

WLCC = ROOT / "ocaml/_build/default/bin/wlcc.exe"
WL_ASM = ROOT / "ocaml/_build/default/bin/wl_asm.exe"
EXAMPLES = ROOT / "ocaml/dsl/examples"
FIRMWARE = ROOT / "firmware"
CLK_HZ = 50_000_000.0
CLK_NS = 20.0  # 50 MHz


def canonical_py_dump(prog):
    """Canonical dump matching ocaml/asm/asm.ml Asm.dump byte-for-byte."""
    lines = [
        f"program {prog.name}",
        f"origin {prog.origin}",
        f"wrap {prog.wrap_bottom} {prog.wrap_top}",
        f"side {prog.side_count} {prog.side_opt} {prog.side_pindir}",
    ]
    for k in sorted(prog.config):
        lines.append(f"config {k} {prog.config[k]!r}")
    for k in sorted(prog.labels):
        lines.append(f"label {k} {prog.labels[k]}")
    reloc_set = set(prog.reloc)
    data_set = set(getattr(prog, "data", []))
    for i, w in enumerate(prog.words):
        lines.append(f"word {i} {w:08x} {1 if i in reloc_set else 0} {1 if i in data_set else 0}")
    for i, raw in prog.source_lines:
        lines.append(f"src {i} {raw}")
    return "\n".join(lines) + "\n"


def run_cmd(args):
    res = subprocess.run(args, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(f"command failed ({res.returncode}): {args}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}")
    return res.stdout


def compile_and_check_parity(name):
    wld = EXAMPLES / f"{name}.wld"
    check_out = run_cmd([str(WLCC), "check", str(wld)])
    pasm_text = run_cmd([str(WLCC), "compile", str(wld)])
    cert_text = run_cmd([str(WLCC), "emit-cert", str(wld)])
    cert = json.loads(cert_text)

    # Dual-assembler check: Python tools/pe/asm.py vs OCaml wl_asm.exe
    py_prog = asm.assemble(pasm_text)
    py_dump = canonical_py_dump(py_prog)
    with tempfile.NamedTemporaryFile("w", suffix=".pasm", delete=False) as tf:
        tf.write(pasm_text)
        tmp_pasm = pathlib.Path(tf.name)
    try:
        oc_dump = run_cmd([str(WL_ASM), str(tmp_pasm)])
    finally:
        tmp_pasm.unlink(missing_ok=True)

    # Byte-for-byte canonical dump parity between tools/pe/asm.py and ocaml/bin/wl_asm.exe
    assert py_dump == oc_dump, (
        f"Dual-assembler mismatch for {name}:\n--- py ---\n{py_dump}\n--- ocaml ---\n{oc_dump}"
    )

    # Check exact word parity against hand-written firmware where applicable
    ref_match = None
    if name in ("uart_tx", "spi_master"):
        ref_prog = asm.assemble((FIRMWARE / f"{name}.pasm").read_text())
        assert py_prog.words == ref_prog.words, (
            f"{name}: compiled words {[hex(w) for w in py_prog.words]} != "
            f"firmware/{name}.pasm {[hex(w) for w in ref_prog.words]}"
        )
        ref_match = True

    return {
        "name": name,
        "words": len(py_prog.words),
        "words_hex": [f"0x{w:08x}" for w in py_prog.words],
        "dual_asm_parity": True,
        "ref_firmware_word_exact": ref_match,
        "cert_budget": cert["budget"],
        "cert_lean_check_ok": cert["lean_check_cert_ok"],
        "cert_claimed_ticks": [cert["claimedMinTicks"], cert["claimedMaxTicks"]],
        "cert_claimed_clk": [cert["claimedMinClk"], cert["claimedMaxClk"]],
        "pasm": pasm_text,
        "prog": py_prog,
        "check_report": check_out.strip(),
    }


def verify_model_uart_tx(prog):
    mh = ModelHost()
    TX = 8  # uo0
    mh.apply(host.load_program(0, prog))  # uses compiled .clkdiv 2, .out_pins 8 1, .side_pins 8
    mh.start(1)
    msg = b"Hello, wlcc!\x00\x55\xaa\xff"
    cpb = 16  # 8 ticks * clkdiv 2 = 16 clocks/bit = 320 ns/bit
    log = pf.PinLog(mh, pf.pin_probe(TX), CLK_NS)
    log.step(40)  # let idle high settle
    decoded = bytearray()
    for i in range(0, len(msg), 4):
        chunk = msg[i : i + 4]
        for b in chunk:
            log.push(0, b)
        log.step(len(chunk) * 10 * cpb + 64)

    # Decode 8N1 frames from pin edges
    edges = log.edges()
    t_end = log.now()
    # Sample at mid-bit from each falling start edge
    level = edges[0][1]
    assert level == 1 or edges[1][1] == 1, f"UART TX did not idle high: {edges[:4]}"
    # Build helper to look up pin level at any time t
    idx = 0

    def sample_at(t_ns):
        val = edges[0][1]
        for et, el in edges:
            if et <= t_ns:
                val = el
            else:
                break
        return val

    bit_ns = cpb * CLK_NS  # 320.0 ns
    cur_t = edges[0][0]
    # Skip initial transition to idle high
    for et, el in edges:
        if el == 1:
            cur_t = et
            break
    framing_errors = 0
    start_widths = []
    # Find each start-bit falling edge strictly after previous stop bit
    i = 0
    while i < len(edges):
        et, el = edges[i]
        if et > cur_t and el == 0:
            # Start bit begins at et
            assert sample_at(et + 0.5 * bit_ns) == 0, f"bad start bit at {et}"
            byte_val = 0
            for bit in range(8):
                b = sample_at(et + (1.5 + bit) * bit_ns)
                byte_val |= b << bit
            stop = sample_at(et + 9.5 * bit_ns)
            if stop != 1:
                framing_errors += 1
            decoded.append(byte_val)
            # Check edge-to-edge alignment: every edge inside this frame is an exact multiple of bit_ns
            frame_end = et + 10.0 * bit_ns
            for et2, _ in edges[i + 1 :]:
                if et2 >= frame_end - 1e-6:
                    break
                dt = et2 - et
                nearest = round(dt / bit_ns) * bit_ns
                start_widths.append(abs(dt - nearest))
            cur_t = et + 9.5 * bit_ns
        i += 1

    assert bytes(decoded) == msg, f"UART decoded {bytes(decoded)!r} != {msg!r}"
    assert framing_errors == 0
    max_err_ns = max(start_widths) if start_widths else 0.0
    assert max_err_ns < 1e-6, f"UART edge error {max_err_ns} ns"
    return {
        "bytes": len(msg),
        "framing_errors": framing_errors,
        "nominal_bit_ns": bit_ns,
        "max_edge_err_ns": round(max_err_ns, 4),
    }


def verify_model_spi_master(prog):
    mh = ModelHost()
    SCK, MOSI, MISO = 2, 3, 4  # uio2, uio3, uio4
    # Enable outputs on SCK and MOSI
    mh.write(sim.A_POE, (1 << SCK) | (1 << MOSI))
    mh.apply(host.load_program(0, prog))
    tx = [0xA5, 0x0F, 0xFF, 0x00, 0x3C, 0xC3]
    resp = [0xC3, 0x5A, 0x01, 0x80, 0xE7, 0x42]

    # Mode-0 SPI slave driven on uio4 (MISO): assert MSB before transfer begins
    slave_rx = []
    nbit = 0
    cur_rx = 0
    resp_q = list(resp)

    def cur_miso():
        b = resp_q[0] if resp_q else 0
        return (b >> (7 - (nbit % 8))) & 1

    def drive_miso(b):
        mh.ext_oe |= 1 << MISO
        if b:
            mh.uio |= 1 << MISO
        else:
            mh.uio &= ~(1 << MISO)

    drive_miso(cur_miso())
    for b in tx:
        mh.push(0, b << 24)
    mh.start(1)
    prev_sck = 0
    sck_edges = []
    for cyc in range(600):
        mh.step()
        out, _ = mh.chip.eff_pins()
        sck = (out >> SCK) & 1
        mosi = (out >> MOSI) & 1
        if sck != prev_sck:
            sck_edges.append((cyc * CLK_NS, sck))
        if sck and not prev_sck:
            cur_rx = (cur_rx << 1) | mosi
        if prev_sck and not sck:
            nbit += 1
            if nbit % 8 == 0:
                slave_rx.append(cur_rx & 0xFF)
                cur_rx = 0
                if resp_q:
                    resp_q.pop(0)
            drive_miso(cur_miso())
        prev_sck = sck

    got = []
    while mh.chip.cores[0].rxf:
        got.append(mh.read(sim.core_reg(0, sim.C_FIFO), pop=True) & 0xFF)

    assert slave_rx == tx, f"SPI MOSI {slave_rx} != {tx}"
    assert got == resp, f"SPI MISO {got} != {resp}"
    # Check SCK high and low phase widths (within continuous transfer)
    hi_ns = []
    lo_ns = []
    for (t0, l0), (t1, l1) in zip(sck_edges, sck_edges[1:]):
        if l0 == 1 and l1 == 0:
            hi_ns.append(t1 - t0)
        elif l0 == 0 and l1 == 1:
            lo_ns.append(t1 - t0)
    assert hi_ns and lo_ns
    assert all(abs(x - 80.0) < 1e-6 for x in hi_ns), f"SCK high widths: {set(hi_ns)}"
    assert all(abs(x - 80.0) < 1e-6 for x in lo_ns), f"SCK low widths: {set(lo_ns)}"
    return {
        "bytes": len(tx),
        "sck_high_ns": [min(hi_ns), max(hi_ns)],
        "sck_low_ns": [min(lo_ns), max(lo_ns)],
        "max_phase_err_ns": round(max(abs(x - 80.0) for x in hi_ns + lo_ns), 4),
    }


def verify_model_ws2812(prog):
    mh = ModelHost()
    DOUT = 8  # uo0
    mh.apply(host.load_program(0, prog))  # clkdiv 1, side_pins 8
    mh.start(1)
    colours = [0xFF0000, 0x00A55A, 0x123456, 0xF00F55]
    for c in colours:
        mh.push(0, c << 8)
    level, t_edge, highs, lows = 0, 0, [], []
    for t in range(len(colours) * 24 * 62 + 300):
        mh.step()
        v = (mh.chip.pin_out >> DOUT) & 1
        if v != level:
            (highs if level else lows).append((t - t_edge) * CLK_NS)
            level, t_edge = v, t
    lows = lows[1:]  # drop initial idle low
    assert len(highs) == len(colours) * 24, f"expected {len(colours)*24} bits, got {len(highs)}"
    bits = [1 if h > 600.0 else 0 for h in highs]
    got = [int("".join(map(str, bits[24 * i : 24 * i + 24])), 2) for i in range(len(colours))]
    assert got == colours, f"WS2812 decoded {[hex(x) for x in got]} != {[hex(x) for x in colours]}"
    t0h = [h for b, h in zip(bits, highs) if b == 0]
    t1h = [h for b, h in zip(bits, highs) if b == 1]
    t0l = [lo for b, lo in zip(bits, lows) if b == 0]
    t1l = [lo for b, lo in zip(bits, lows) if b == 1]
    periods = [h + lo for h, lo in zip(highs, lows)]
    assert set(t0h) == {400.0}, set(t0h)
    assert set(t1h) == {800.0}, set(t1h)
    assert set(t0l) == {840.0}, set(t0l)
    assert set(t1l) == {440.0}, set(t1l)
    assert set(periods) == {1240.0}, set(periods)
    return {
        "leds": len(colours),
        "bits": len(highs),
        "t0h_ns": [min(t0h), max(t0h)],
        "t1h_ns": [min(t1h), max(t1h)],
        "t0l_ns": [min(t0l), max(t0l)],
        "t1l_ns": [min(t1l), max(t1l)],
        "period_ns": [min(periods), max(periods)],
        "max_err_ns": 0.0,
    }


def verify_model_dshot600(prog):
    mh = ModelHost()
    ESC = 8  # uo0
    BIT_NS = 1e9 / 600e3  # 1666.67 ns
    mh.apply(host.load_program(0, prog))  # clkdiv 1, side_pins 8
    mh.write(sim.core_reg(0, sim.C_R0), 0)  # initial throttle = 0
    mh.start(1)
    log = pf.PinLog(mh, pf.pin_probe(ESC), CLK_NS)
    vals = [(0, 0), (48, 0), (1047, 1), (2047, 0), (1, 1), (512, 0), (1500, 1), (777, 0)]
    for thr, tel in vals:
        log.push(0, (thr << 1) | tel)
        start = len(log.log)
        while sum(1 for _, b in log.log[start:] if b == 1) < 16:
            log.step(100)
    # Step one more full frame with empty FIFO to verify last-value repeat, stopping in idle gap
    start = len(log.log)
    while sum(1 for _, b in log.log[start:] if b == 1) < 16:
        log.step(50)
    log.step(300)

    frames = pf.dshot_decode(log.edges(), log.now(), BIT_NS)
    got = [pf.bits_value(b) for _, b, _, _ in frames]
    want = [pf.dshot_frame(t, k) for t, k in vals]
    assert all(len(b) == 16 for _, b, _, _ in frames)
    idx0 = got.index(want[0])
    dedup = [g for j, g in enumerate(got[idx0:]) if j == 0 or g != got[idx0 + j - 1]]
    assert dedup[: len(want)] == want, f"DShot600 {[hex(x) for x in dedup[:len(want)]]} != {[hex(x) for x in want]}"
    assert got[-1] == want[-1], "DShot600 did not repeat last value on empty FIFO"
    highs1 = [h for _, b, hs, _ in frames for x, h in zip(b, hs) if x]
    highs0 = [h for _, b, hs, _ in frames for x, h in zip(b, hs) if not x]
    pers = [p for _, _, _, ps in frames for p in ps]
    starts = [t for t, _, _, _ in frames]
    fper = [b - a for a, b in zip(starts, starts[1:])]
    assert set(highs1) == {1240.0}, set(highs1)
    assert set(highs0) == {620.0}, set(highs0)
    assert set(pers) == {1660.0}, set(pers)
    assert set(fper) == {36880.0}, set(fper)
    return {
        "frames_sent": len(vals),
        "frames_decoded": len(frames),
        "t0h_ns": [min(highs0), max(highs0)],
        "t1h_ns": [min(highs1), max(highs1)],
        "bit_ns": [min(pers), max(pers)],
        "frame_period_ns": [min(fper), max(fper)],
        "max_spec_err_ns": round(max(abs(1240.0 - 1250.0), abs(620.0 - 625.0), abs(1660.0 - BIT_NS)), 2),
        "max_quantized_err_ns": 0.0,
    }


def main():
    results = {}
    verifiers = {
        "uart_tx": verify_model_uart_tx,
        "spi_master": verify_model_spi_master,
        "ws2812": verify_model_ws2812,
        "dshot600": verify_model_dshot600,
    }
    for name in ("uart_tx", "spi_master", "ws2812", "dshot600"):
        info = compile_and_check_parity(name)
        model_res = verifiers[name](info["prog"])
        info.pop("pasm")
        info.pop("prog")
        info["cycle_model"] = model_res
        results[name] = info
        print(
            f"[PASS] {name:10s}: {info['words']:2d}/256 words | dual-asm=OK | "
            f"cert_lean_ok={info['cert_lean_check_ok']} | model={model_res}"
        )

    if len(sys.argv) > 1:
        out_path = pathlib.Path(sys.argv[1])
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
