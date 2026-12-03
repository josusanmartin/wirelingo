"""Tier 3 Challengers (400.0 Mbit/s on Frozen 50.0 MHz 3-Core Silicon):

1. rx400_fletcher_match: 400.0 Mbit/s continuous 8-bit SDR framed RX (finite 4,620 B test)
   + 96-bit real-time hardware Fletcher-32x3 integrity verifier across 100% of
   every wire bit + 140 ns hardware cut-through matcher + single-bit-flip
   negative test (3 valid frames + 1 corrupted 1518B frame = 4,620 bytes!).
2. gmii50_tx_400m:       400.0 Mbit/s 8-bit SDR framed Ethernet TX (dual-core
   4+4 striped FJOIN_TX + live QSPI refill + Core 2 lockstep TX_EN; 3 pipelined
   IEEE 802.3 CRC-32 frames: 184B + 120B + 64B zeros!).
3. rx400_capture:        400.0 Mbit/s 8-bit SDR full-byte Ethernet capture
   (3-core block-interleaved into RXF0..2, 2x 96B frames verified byte-for-byte
   with IEEE 802.3 CRC-32 FCS!).
4. fd400_mii50:          400.0 Mbit/s SIMULTANEOUS FULL-DUPLEX (Core 0 200M 4-bit
   Ethernet TX + Cores 1-2 200M 4-bit continuous 64-bit HW Fletcher-32 RX,
   100% QSPI-coexistent!).
"""
import pathlib

from pe import asm, host, rmii, sim
from pe.profile import Profile

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parents[1]
FW_DIR = CHALLENGE_DIR / "firmware"
MODEL_PROFILE = Profile("ttihp27a", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
FIFO0 = sim.core_reg(0, sim.C_FIFO)
FIFO1 = sim.core_reg(1, sim.C_FIFO)
FIFO2 = sim.core_reg(2, sim.C_FIFO)


def _asm_local(name: str, defines: dict | None = None):
    return asm.assemble((FW_DIR / name).read_text(), defines or {})


# ------------------------------------------------------- rx400_fletcher_match
LANE_SEEDS = [(0xCAFE, 0xBABE), (0xCAFF, 0xBABF), (0xCAFC, 0xBAC0)]


def build_fletcher3x_frame(total_bytes: int, metric: int, frame_type: int, seq: int, seed: int, fill=None) -> bytes:
    """Build a 6*M-byte frame protected by 3-lane zero-residue Fletcher-32 (96-bit check).

    Layout (big-endian 16-bit words per lane):
      bytes 0..1: Metric (Lane 0 w0; also cut-through inspected by Core 2!)
      bytes 2..3: FrameType (Lane 1 w0)
      bytes 4..5: SeqNum (Lane 2 w0)
      bytes 6..N-13: varying payload
      bytes N-12..N-7: [c1_lane0, c1_lane1, c1_lane2]
      bytes N-6..N-1:  [c2_lane0, c2_lane1, c2_lane2]
    """
    assert total_bytes >= 18 and total_bytes % 6 == 0, total_bytes
    body_bytes = total_bytes - 12
    hdr = metric.to_bytes(2, "big") + frame_type.to_bytes(2, "big") + seq.to_bytes(2, "big")
    plen = body_bytes - 6
    if fill is not None:
        pay = bytes([fill]) * plen
    else:
        pay = bytes(((seed * 53 + i * 19 + (i >> 2)) & 0xFF) for i in range(plen))
    body = hdr + pay
    assert len(body) == body_bytes

    # Compute exact Fletcher-32 mod 65536 per lane and append zero-residue check words (c1, c2)
    c1s, c2s = [], []
    for k, (s1, s2) in enumerate(LANE_SEEDS):
        for off in range(2 * k, len(body), 6):
            w = (body[off] << 8) | body[off + 1]
            s1 = (s1 + w) & 0xFFFF
            s2 = (s2 + s1) & 0xFFFF
        c1 = (-s1 - s2) & 0xFFFF
        c2 = s2 & 0xFFFF
        # Self-verify zero residue mathematically
        s1a = (s1 + c1) & 0xFFFF
        s2a = (s2 + s1a) & 0xFFFF
        s1b = (s1a + c2) & 0xFFFF
        s2b = (s2a + s1b) & 0xFFFF
        assert s1b == 0 and s2b == 0
        c1s.append(c1)
        c2s.append(c2)

    trailer = b"".join(w.to_bytes(2, "big") for w in c1s) + b"".join(w.to_bytes(2, "big") for w in c2s)
    return body + trailer


def _rx400_test_frames():
    f0 = build_fletcher3x_frame(1518, metric=2500, frame_type=0x88B5, seq=1, seed=71)   # valid + HIT
    f1 = build_fletcher3x_frame(1518, metric=500,  frame_type=0x88B5, seq=2, seed=72)   # valid + MISS
    f2_good = bytearray(build_fletcher3x_frame(1518, metric=3000, frame_type=0x88B5, seq=3, seed=73))
    f2_good[777] ^= 0x04  # SINGLE-BIT FLIP mid-frame -> MUST trigger FRAME_ERR!
    f2_bad = bytes(f2_good)
    f3 = build_fletcher3x_frame(66,   metric=4000, frame_type=0x88B5, seq=4, seed=74, fill=0)  # all-zero payload + HIT
    # (data, expect_ok, expect_hit)
    return [(f0, True, True), (f1, True, False), (f2_bad, False, True), (f3, True, True)]


class BytePhyRx:
    """8-bit SDR GMII-50 PHY RX generator: (byte, dv) per 20 ns clock."""

    def __init__(self):
        self.pins = []

    def idle(self, n: int):
        self.pins += [(0, 0)] * n

    def frame(self, data: bytes, lead: int = 4):
        self.pins += [(0, 1)] * lead
        for b in rmii.PREAMBLE + data:
            self.pins.append((b, 1))

    def at(self, t: int):
        return self.pins[t] if t < len(self.pins) else (0, 0)


def _rx400_metrics(spec_frames, summary_words, pin_checks, clock_mhz=50.0, imem_words=94):
    assert len(summary_words) == len(spec_frames), f"summary count {len(summary_words)} != {len(spec_frames)}: {[hex(w) for w in summary_words]}"
    for idx, ((data, exp_ok, exp_hit), sw, (saw_ok, saw_err, saw_hit, hit_lat)) in enumerate(
        zip(spec_frames, summary_words, pin_checks)
    ):
        seq = sw >> 16
        stat = sw & 0xFFFF
        assert seq == idx + 1, f"frame {idx} bad seq {seq}"
        if exp_ok:
            assert stat == 0x0001, f"frame {idx} expected OK status 0x0001, got 0x{stat:04X}"
            assert saw_ok and not saw_err, f"frame {idx} pins ok={saw_ok} err={saw_err}"
        else:
            assert (stat & 0xF000) == 0xE000, f"corrupted frame {idx} MUST report error status, got 0x{stat:04X}"
            assert saw_err and not saw_ok, f"corrupted frame {idx} pins ok={saw_ok} err={saw_err}"
        assert saw_hit == exp_hit, f"frame {idx} cut-through hit={saw_hit} != {exp_hit}"
        if exp_hit:
            # Metric byte 1 arrives at SFD+2; MATCH_HIT rises at SFD+9 -> 7 clocks after Metric + 2-flop sync = 9 clks!
            assert hit_lat is not None and hit_lat <= 12, f"frame {idx} bad hit latency {hit_lat}"

    gap_clks = 32
    total_bytes = sum(len(f) for f, _, _ in spec_frames)
    wire_clks = sum(8 + len(f) for f, _, _ in spec_frames) + gap_clks * (len(spec_frames) - 1)
    wire_mbps = 8.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / wire_clks) * clock_mhz
    return dict(
        id="rx400_fletcher_match",
        tier="T3",
        title="400 Mbit/s Continuous 8-Bit RX + 96-Bit HW Fletcher-32x3 + 180ns Pin Match",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=8,
        direction="rx",
        mode="autonomous_continuous",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0] (RXD[7:0]), ui[0] (RX_DV), uo[2:0] (OK, ERR, HIT)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=0.0,
        verified_bytes=total_bytes,
        verified_frames=len(spec_frames),
        duration_us=round(wire_clks / clock_mhz, 2),
        integrity_check="96-bit HW Fletcher-32x3 error detection (4,620B finite test) + 1-bit flip negtest + cut-through match",
        notes="Continuous 6-clk loop (400M digital RX, zero SYNC_BYPASS): 9-clk (180ns) external-pin / 7-clk core match latency",
    )


def run_rx400_fletcher_model():
    p0 = _asm_local("rx400_lane0.pasm")
    p1 = _asm_local("rx400_lane1.pasm")
    p2 = _asm_local("rx400_lane2.pasm")
    spec_frames = _rx400_test_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    for a, d in (
        host.load_program(0, p0, profile=MODEL_PROFILE)
        + host.load_program(1, p1, profile=MODEL_PROFILE)
        + host.load_program(2, p2, profile=MODEL_PROFILE)
        + host.pin_owner_writes({8: 0, 9: 0, 10: 2}, profile=MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=FIFO2, wdata=1000)  # cut-through threshold
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    phy = BytePhyRx()
    phy.idle(20)
    spans = []
    for idx, (data, _, _) in enumerate(spec_frames):
        if idx > 0:
            phy.idle(32)
        sfd_t = len(phy.pins) + 4 + 7  # SFD byte 0xD5 index
        phy.frame(data, lead=4)
        eof_t = len(phy.pins)
        spans.append((sfd_t, eof_t))
    phy.idle(40)

    trace = []
    for t in range(len(phy.pins)):
        b, dv = phy.at(t)
        chip.step(dv, b)
        uo, _, _ = chip.outputs()
        trace.append(uo & 7)

    pin_checks = []
    for sfd_t, eof_t in spans:
        # Check MATCH_HIT during frame (after SFD, before EOF)
        hit_t = None
        for t in range(sfd_t, eof_t):
            if trace[t] & 4:
                hit_t = t - (sfd_t + 2)
                break
        # Check FRAME_OK / FRAME_ERR in [eof_t, eof_t + 28]
        ok = any((trace[t] & 1) for t in range(eof_t, min(len(trace), eof_t + 28)))
        err = any((trace[t] & 2) for t in range(eof_t, min(len(trace), eof_t + 28)))
        pin_checks.append((ok, err, hit_t is not None, hit_t))

    summary = list(chip.cores[0].rxf)
    return _rx400_metrics(spec_frames, summary, pin_checks, imem_words=len(p0.words) + len(p1.words) + len(p2.words))


async def run_rx400_fletcher_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge
    from rtl_helpers import CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0xFF, ext_val=0, quad=True)
    p0 = load_pasm("rx400_lane0.pasm")
    p1 = load_pasm("rx400_lane1.pasm")
    p2 = load_pasm("rx400_lane2.pasm")
    spec_frames = _rx400_test_frames()

    await spi.apply_quad(
        host.load_program(0, p0, profile=PROFILE)
        + host.load_program(1, p1, profile=PROFILE)
        + host.load_program(2, p2, profile=PROFILE)
        + host.pin_owner_writes({8: 0, 9: 0, 10: 2}, profile=PROFILE)
    )
    await spi.write1(FIFO2, [1000])
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    phy = BytePhyRx()
    phy.idle(20)
    spans = []
    for idx, (data, _, _) in enumerate(spec_frames):
        if idx > 0:
            phy.idle(32)
        sfd_t = len(phy.pins) + 4 + 7
        phy.frame(data, lead=4)
        eof_t = len(phy.pins)
        spans.append((sfd_t, eof_t))
    phy.idle(40)

    trace = []
    for b, dv in phy.pins:
        await FallingEdge(dut.clk)
        uo = check_resolved(dut.uo_out, 0x07, "uo_out(RX400)")
        trace.append(uo & 7)
        dut.ext_val.value = b
        ui.set_bit(0, dv)
    await FallingEdge(dut.clk)
    dut.ext_val.value = 0
    ui.set_bit(0, 0)
    await ClockCycles(dut.clk, 10)

    pin_checks = []
    for sfd_t, eof_t in spans:
        hit_t = None
        for t in range(sfd_t, eof_t):
            if trace[t] & 4:
                hit_t = t - (sfd_t + 2)
                break
        ok = any((trace[t] & 1) for t in range(eof_t, min(len(trace), eof_t + 30)))
        err = any((trace[t] & 2) for t in range(eof_t, min(len(trace), eof_t + 30)))
        pin_checks.append((ok, err, hit_t is not None, hit_t))

    summary = await spi.qread(FIFO0, nread=len(spec_frames), fixed=True)
    return _rx400_metrics(
        spec_frames, summary, pin_checks, CLOCK_MHZ,
        imem_words=len(p0.words) + len(p1.words) + len(p2.words),
    )


# ------------------------------------------------------------- gmii50_tx_400m
class GmiiTxSink:
    """Pins-only 8-bit SDR GMII-50 Ethernet sink (uio[7:0] = TXD, uo[0] = TX_EN)."""

    def __init__(self):
        self.bursts = []
        self.cur = None
        self.cycle = 0

    def sample(self, uio_out: int, uio_oe: int, uo_out: int):
        en = uo_out & 1
        if en:
            assert uio_oe == 0xFF, f"TXD[7:0] not all driven while TX_EN=1 (oe=0x{uio_oe:02x})"
            if self.cur is None:
                self.cur = []
                self.bursts.append((self.cycle, self.cur))
            self.cur.append(uio_out & 0xFF)
        elif self.cur is not None:
            self.cur = None
        self.cycle += 1

    def frames(self):
        pre = list(rmii.PREAMBLE)
        out = []
        for t, bs in self.bursts:
            out.append((t, bytes(bs[len(pre):]), bs[:len(pre)] == pre, len(bs)))
        return out


def _gmii50_tx_frames():
    # 184B (+8B pre = 192B: exercises live QSPI refill mid-frame!), 120B (+8B = 128B), 64B zeros (+8B = 72B)
    return [
        rmii.make_frame(184, seed=81),
        rmii.make_frame(120, seed=82),
        rmii.make_frame(64, seed=83, fill=0),
    ]


def _gmii50_pack_frame(frame: bytes, slide_end: int):
    wire = rmii.PREAMBLE + frame
    assert len(wire) % 8 == 0 and len(wire) <= 216, len(wire)
    entry_pc = slide_end - len(wire)
    lo_nibs = [b & 0xF for b in wire]
    hi_nibs = [(b >> 4) & 0xF for b in wire]
    lo_words = [entry_pc] + [sum(lo_nibs[i + j] << (4 * j) for j in range(8)) for i in range(0, len(wire), 8)]
    hi_words = [entry_pc] + [sum(hi_nibs[i + j] << (4 * j) for j in range(8)) for i in range(0, len(wire), 8)]
    return lo_words, hi_words, len(wire) - 1


def _gmii50_tx_metrics(frames, sink: GmiiTxSink, imem_words: int, host_clks: float, clock_mhz=50.0):
    got = sink.frames()
    assert len(got) == len(frames), f"GMII-50 TX expected {len(frames)} frames, got {len(got)}"
    total_bytes = 0
    total_wire_clks = 0
    for (t_s, data, pre_ok, n_b), exp in zip(got, frames):
        assert pre_ok, "GMII-50 TX preamble/SFD damaged"
        assert data == exp, f"GMII-50 TX byte mismatch ({len(data)} vs {len(exp)})"
        assert rmii.fcs_ok(data), "GMII-50 TX IEEE 802.3 CRC-32 FCS failed"
        assert n_b == 8 + len(exp), f"byte count mismatch {n_b}"
        total_bytes += len(exp)
        total_wire_clks += n_b

    wire_mbps = 8.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / total_wire_clks) * clock_mhz
    host_mbps = (total_bytes * 8.0 / max(1.0, host_clks)) * clock_mhz
    return dict(
        id="gmii50_tx_400m",
        tier="T3",
        title="400 Mbit/s GMII-50 8-Bit Ethernet TX (Dual-Core Striped + Live QSPI Refill)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=8,
        direction="tx",
        mode="host_pipelined_burst",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0] (TXD[7:0]), uo[0] (TX_EN)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(total_wire_clks / clock_mhz, 2),
        integrity_check="IEEE 802.3 CRC-32 FCS + preamble/SFD + unbroken TX_EN (184B+120B+64B zeros)",
        notes="C0(uio[3:0])+C1(uio[7:4]) computed-jump slides + C2 lockstep TX_EN; 192B burst uses live mid-frame QSPI refill",
    )


def run_gmii50_tx_model():
    p_lo = _asm_local("gmii50_tx_slide.pasm", {"OUT_BASE": 0})
    p_hi = _asm_local("gmii50_tx_slide.pasm", {"OUT_BASE": 4})
    p_en = _asm_local("gmii50_tx_en.pasm")
    slide_end = p_lo.labels["slide_end"]
    frames = _gmii50_tx_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)

    for a, d in (
        host.load_program(0, p_lo, profile=MODEL_PROFILE)
        + host.load_program(1, p_hi, profile=MODEL_PROFILE)
        + host.load_program(2, p_en, profile=MODEL_PROFILE)
        + host.pin_owner_writes({0: 0, 1: 0, 2: 0, 3: 0, 4: 1, 5: 1, 6: 1, 7: 1, 8: 2}, profile=MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    packed = [_gmii50_pack_frame(f, slide_end) for f in frames]

    def host_sched():
        for lo_w, hi_w, len_m1 in packed:
            # Pre-stage up to 16 words in Core 0 and Core 1 + length in Core 2
            p0 = min(16, len(lo_w))
            p1 = min(16, len(hi_w))
            yield from port.write_fixed(FIFO0, lo_w[:p0], div=1, gap=4)
            yield from port.write_fixed(FIFO1, hi_w[:p1], div=1, gap=4)
            yield from port.write_fixed(FIFO2, [len_m1], div=1, gap=4)
            # Launch!
            yield from port.write_fixed(sim.A_FSET, [2], div=1, gap=4)
            # Live QSPI refill mid-frame if frame > 120 wire bytes (15 payload words)
            rem0, rem1 = lo_w[p0:], hi_w[p1:]
            if rem0:
                yield from port.write_fixed(FIFO0, rem0, div=1, gap=4)
            if rem1:
                yield from port.write_fixed(FIFO1, rem1, div=1, gap=4)
            # Wait for frame completion before staging next frame
            for _ in range(160):
                yield (1, ())

    port.script = host_sched()
    sink = GmiiTxSink()
    host_clks = 0
    for step_i in range(2400):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
        if port.script is None:
            host_clks = step_i + 1
            break
    for _ in range(100):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)

    return _gmii50_tx_metrics(frames, sink, len(p_lo.words) + len(p_hi.words) + len(p_en.words), host_clks)


async def run_gmii50_tx_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    p_lo = load_pasm("gmii50_tx_slide.pasm", defines={"OUT_BASE": 0})
    p_hi = load_pasm("gmii50_tx_slide.pasm", defines={"OUT_BASE": 4})
    p_en = load_pasm("gmii50_tx_en.pasm")
    slide_end = p_lo.labels["slide_end"]
    frames = _gmii50_tx_frames()

    await spi.apply_quad(
        host.load_program(0, p_lo, profile=PROFILE)
        + host.load_program(1, p_hi, profile=PROFILE)
        + host.load_program(2, p_en, profile=PROFILE)
        + host.pin_owner_writes({0: 0, 1: 0, 2: 0, 3: 0, 4: 1, 5: 1, 6: 1, 7: 1, 8: 2}, profile=PROFILE)
    )
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    sink = GmiiTxSink()

    async def sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x01, "uo_out(TX_EN)")
            if uo & 1:
                uio_o = check_resolved(dut.uio_out, 0xFF, "uio_out(TXD)")
                uio_e = check_resolved(dut.uio_oe, 0xFF, "uio_oe(TXD)")
            else:
                uio_o, uio_e = 0, 0
            sink.sample(uio_o, uio_e, uo)

    task = cocotb.start_soon(sampler())
    t0 = cocotb.utils.get_sim_time(unit="ns")
    for f in frames:
        lo_w, hi_w, len_m1 = _gmii50_pack_frame(f, slide_end)
        p0, p1 = min(16, len(lo_w)), min(16, len(hi_w))
        await spi.qwrite(FIFO0, lo_w[:p0], fixed=True)
        await spi.qwrite(FIFO1, hi_w[:p1], fixed=True)
        await spi.qwrite(FIFO2, [len_m1], fixed=True)
        await spi.qwrite(sim.A_FSET, [2], fixed=False)
        if lo_w[p0:]:
            await spi.qwrite(FIFO0, lo_w[p0:], fixed=True)
        if hi_w[p1:]:
            await spi.qwrite(FIFO1, hi_w[p1:], fixed=True)
        await ClockCycles(dut.clk, 160)
    t1 = cocotb.utils.get_sim_time(unit="ns")
    await ClockCycles(dut.clk, 40)
    task.kill()

    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    return _gmii50_tx_metrics(
        frames, sink, len(p_lo.words) + len(p_hi.words) + len(p_en.words), host_clks, CLOCK_MHZ
    )


# -------------------------------------------------------------- rx400_capture
def _rx400_cap_frames():
    # 96-byte Ethernet frames (multiple of 12 bytes = 8 words per core x 3 cores = 24 words!)
    return [
        rmii.make_frame(96, seed=91),
        rmii.make_frame(96, seed=92, fill=0),
    ]


def _reassemble_cap(w0: list[int], w1: list[int], w2: list[int]) -> bytes:
    assert len(w0) == len(w1) == len(w2) == 8, (len(w0), len(w1), len(w2))
    out = bytearray()
    for a, b, c in zip(w0, w1, w2):
        out += a.to_bytes(4, "little") + b.to_bytes(4, "little") + c.to_bytes(4, "little")
    return bytes(out)


def _rx400_cap_metrics(frames, got_frames, ovf, imem_words, clock_mhz=50.0):
    assert ovf == 0, f"rx400_capture overflow flag set: {ovf}"
    assert got_frames == frames, "rx400_capture byte mismatch"
    assert all(rmii.fcs_ok(f) for f in got_frames), "rx400_capture FCS failed"
    total_bytes = sum(len(f) for f in frames)
    wire_clks = sum(8 + len(f) for f in frames)
    return dict(
        id="rx400_capture",
        tier="T3",
        title="400 Mbit/s 8-Bit Full-Byte Ethernet Capture (3-Core Block-Interleaved)",
        wire_mbps=round(8.0 * clock_mhz, 2),
        payload_mbps=round((total_bytes * 8.0 / wire_clks) * clock_mhz, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=8,
        direction="rx",
        mode="autonomous_burst",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0] (RXD[7:0]), ui[0] (RX_DV, SYNC_BYPASS)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(wire_clks / clock_mhz, 2),
        integrity_check="Byte-exact 96B Ethernet capture x2 (incl. all-0 payload) + IEEE 802.3 CRC-32 FCS + zero F_OVF",
        notes="3 cores x 8w RXF = 96B lossless raw capture at 400.0 Mbit/s with zero mid-frame QSPI traffic; drained lazily",
    )


def run_rx400_cap_model():
    p0 = _asm_local("rx400_cap_lane0.pasm")
    p1 = _asm_local("rx400_cap_lane.pasm", {"STAGGER_M1": 3})
    p2 = _asm_local("rx400_cap_lane.pasm", {"STAGGER_M1": 7})
    frames = _rx400_cap_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    for a, d in (
        host.load_program(0, p0, profile=MODEL_PROFILE)
        + host.load_program(1, p1, profile=MODEL_PROFILE)
        + host.load_program(2, p2, profile=MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_SYNCBYP, wdata=1 << 16)  # ui[0] = RX_DV 1-flop sync
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    got = []
    for f in frames:
        phy = BytePhyRx()
        phy.idle(16)
        phy.frame(f, lead=4)
        phy.idle(20)
        for b, dv in phy.pins:
            chip.step(dv, b)
        w0 = list(chip.cores[0].rxf); chip.cores[0].rxf.clear()
        w1 = list(chip.cores[1].rxf); chip.cores[1].rxf.clear()
        w2 = list(chip.cores[2].rxf); chip.cores[2].rxf.clear()
        got.append(_reassemble_cap(w0, w1, w2))

    return _rx400_cap_metrics(frames, got, chip.flags & 1, len(p0.words) + len(p1.words) + len(p2.words))


async def run_rx400_cap_rtl(dut):
    from cocotb.triggers import ClockCycles, FallingEdge
    from rtl_helpers import CLOCK_MHZ, PROFILE, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0xFF, ext_val=0, quad=True)
    p0 = load_pasm("rx400_cap_lane0.pasm")
    p1 = load_pasm("rx400_cap_lane.pasm", defines={"STAGGER_M1": 3})
    p2 = load_pasm("rx400_cap_lane.pasm", defines={"STAGGER_M1": 7})
    frames = _rx400_cap_frames()

    await spi.apply_quad(
        host.load_program(0, p0, profile=PROFILE)
        + host.load_program(1, p1, profile=PROFILE)
        + host.load_program(2, p2, profile=PROFILE)
    )
    await spi.write1(sim.A_SYNCBYP, [1 << 16])
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    got = []
    for f in frames:
        phy = BytePhyRx()
        phy.idle(16)
        phy.frame(f, lead=4)
        phy.idle(20)
        for b, dv in phy.pins:
            await FallingEdge(dut.clk)
            dut.ext_val.value = b
            ui.set_bit(0, dv)
        await FallingEdge(dut.clk)
        dut.ext_val.value = 0
        ui.set_bit(0, 0)
        await ClockCycles(dut.clk, 10)
        w0 = await spi.qread(FIFO0, nread=8, fixed=True)
        w1 = await spi.qread(FIFO1, nread=8, fixed=True)
        w2 = await spi.qread(FIFO2, nread=8, fixed=True)
        got.append(_reassemble_cap(w0, w1, w2))

    ovf = (await spi.qread(sim.A_FSET, nread=1))[0] & 1
    return _rx400_cap_metrics(frames, got, ovf, len(p0.words) + len(p1.words) + len(p2.words), CLOCK_MHZ)


# ---------------------------------------------------------------- fd400_mii50
def _to_nibbles(data: bytes) -> list[int]:
    return [(b >> s) & 0xF for b in data for s in (0, 4)]


def _from_nibbles(nibs: list[int]) -> bytes:
    return bytes((nibs[i] | (nibs[i + 1] << 4)) for i in range(0, len(nibs) - 1, 2))


def build_fletcher2x_4b_frame(total_bytes: int, seed: int, fill=None) -> bytes:
    """Build a 4*M-byte frame protected by 2-lane zero-residue Fletcher-32 over 4-bit MII nibbles.

    Each lane captures 4 consecutive nibbles into ISR[15:0] (shift left), i.e.,
    for 2 bytes (b0, b1) transmitted low-nibble-first [b0_lo, b0_hi, b1_lo, b1_hi],
    the 16-bit lane word is (b0_lo<<12)|(b0_hi<<8)|(b1_lo<<4)|b1_hi.
    """
    assert total_bytes >= 12 and total_bytes % 4 == 0, total_bytes
    body_len = total_bytes - 8
    body = bytes([fill]) * body_len if fill is not None else bytes(((seed * 41 + i * 13) & 0xFF) for i in range(body_len))

    def bytes_to_lane_word(b0, b1):
        return ((b0 & 0xF) << 12) | ((b0 >> 4) << 8) | ((b1 & 0xF) << 4) | (b1 >> 4)

    def lane_word_to_bytes(w):
        b0 = ((w >> 12) & 0xF) | (((w >> 8) & 0xF) << 4)
        b1 = ((w >> 4) & 0xF) | ((w & 0xF) << 4)
        return bytes([b0, b1])

    c1s, c2s = [], []
    for k, (s1, s2) in enumerate([(0xCAFE, 0xBABE), (0xCAFF, 0xBABF)]):
        for off in range(2 * k, len(body), 4):
            w = bytes_to_lane_word(body[off], body[off + 1])
            s1 = (s1 + w) & 0xFFFF
            s2 = (s2 + s1) & 0xFFFF
        c1 = (-s1 - s2) & 0xFFFF
        c2 = s2 & 0xFFFF
        c1s.append(c1)
        c2s.append(c2)

    trailer = (
        lane_word_to_bytes(c1s[0]) + lane_word_to_bytes(c1s[1])
        + lane_word_to_bytes(c2s[0]) + lane_word_to_bytes(c2s[1])
    )
    return body + trailer


class Fd400TxSink:
    """Pins-only 4-bit TX sink on uio[7:4] + uo[0] (TX_EN)."""

    def __init__(self):
        self.bursts = []
        self.cur = None
        self.cycle = 0

    def sample(self, uio_out: int, uio_oe: int, uo_out: int):
        en = uo_out & 1
        if en:
            assert (uio_oe & 0xF0) == 0xF0, f"TXD[3:0] (uio[7:4]) not driven while TX_EN=1 (oe=0x{uio_oe:02x})"
            if self.cur is None:
                self.cur = []
                self.bursts.append((self.cycle, self.cur))
            self.cur.append((uio_out >> 4) & 0xF)
        elif self.cur is not None:
            self.cur = None
        self.cycle += 1

    def frames(self):
        pre = _to_nibbles(rmii.PREAMBLE)
        return [(t, _from_nibbles(n[len(pre):]), n[:len(pre)] == pre, len(n)) for t, n in self.bursts]


def _fd400_test_data():
    tx_frames = [rmii.make_frame(112, seed=51), rmii.make_frame(64, seed=52, fill=0)]
    r0 = build_fletcher2x_4b_frame(256, seed=53)
    r1_bad = bytearray(build_fletcher2x_4b_frame(256, seed=54))
    r1_bad[123] ^= 0x10  # single-bit flip negative proof!
    r2 = build_fletcher2x_4b_frame(64, seed=55, fill=0)
    rx_spec = [(r0, True), (bytes(r1_bad), False), (r2, True)]
    return tx_frames, rx_spec


def _fd400_pack_tx(frame: bytes, slide_end: int):
    nibs = _to_nibbles(rmii.PREAMBLE + frame)
    assert len(nibs) % 8 == 0 and len(nibs) <= 240, len(nibs)
    entry = slide_end - len(nibs)
    return [entry] + [sum(nibs[i + j] << (4 * j) for j in range(8)) for i in range(0, len(nibs), 8)]


def _fd400_metrics(
    tx_frames, tx_sink: Fd400TxSink, rx_spec, rx_summary, rx_pins, imem_words,
    rx_spans, host_clks, clock_mhz=50.0,
):
    got_tx = tx_sink.frames()
    assert len(got_tx) == len(tx_frames), f"FD400 TX expected {len(tx_frames)}, got {len(got_tx)}"
    tx_spans = []
    for (t_s, data, pre_ok, n_n), exp in zip(got_tx, tx_frames):
        assert pre_ok and data == exp and rmii.fcs_ok(data) and n_n == 2 * (8 + len(exp))
        tx_spans.append((t_s, t_s + n_n))

    overlap_clks = sum(
        max(0, min(re, te) - max(rs, ts))
        for (rs, re) in rx_spans
        for (ts, te) in tx_spans
    )
    assert overlap_clks >= 200, (
        f"FD400 full-duplex requires simultaneous TX+RX overlap >=200 clks, got {overlap_clks} "
        f"(rx_spans={rx_spans}, tx_spans={tx_spans})"
    )

    assert len(rx_summary) == len(rx_spec), f"FD400 RX summary {len(rx_summary)} != {len(rx_spec)}"
    for idx, ((_, exp_ok), sw, (ok, err)) in enumerate(zip(rx_spec, rx_summary, rx_pins)):
        assert (sw >> 16) == idx + 1
        if exp_ok:
            assert (sw & 0xFFFF) == 0x0001 and ok and not err
        else:
            assert (sw & 0xF000) == 0xE000 and err and not ok

    tx_bytes = sum(len(f) for f in tx_frames)
    total_bytes = tx_bytes + sum(len(f) for f, _ in rx_spec)
    rx_clks = sum(2 * (8 + len(f)) for f, _ in rx_spec) + 32 * (len(rx_spec) - 1)
    wire_mbps = 8.0 * clock_mhz  # 4b TX (200M) + 4b RX (200M) simultaneously!
    payload_mbps = (total_bytes * 8.0 / rx_clks) * clock_mhz
    host_mbps = (tx_bytes * 8.0 / max(1.0, host_clks)) * clock_mhz
    return dict(
        id="fd400_mii50",
        tier="T3",
        title="400 Mbit/s Simultaneous Full-Duplex MII-50 (200M TX + 200M Verified RX)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=8,
        direction="full_duplex",
        mode="hybrid",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:4]+uo[0] (200M TX), uio[3:0]+ui[0]+uo[2:1] (200M RX)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(tx_frames) + len(rx_spec),
        duration_us=round(rx_clks / clock_mhz, 2),
        integrity_check="TX IEEE 802.3 CRC-32 FCS + RX 64-bit HW Fletcher-32x2 + 1-bit flip negtest + overlap assert",
        notes=f"Simultaneous 200M TX (C0, live QSPI) + 200M RX (C1+C2, zero SYNC_BYPASS), {overlap_clks} clks verified overlap",
        extra={"simultaneous_overlap_clks": overlap_clks},
    )


def run_fd400_model():
    p_tx = _asm_local("fd400_tx_slide.pasm")
    p_r1 = _asm_local("fd400_rx_lane1.pasm")
    p_r2 = _asm_local("fd400_rx_lane2.pasm")
    slide_end = p_tx.labels["slide_end"]
    tx_frames, rx_spec = _fd400_test_data()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)
    for a, d in (
        host.load_program(0, p_tx, profile=MODEL_PROFILE)
        + host.load_program(1, p_r1, profile=MODEL_PROFILE)
        + host.load_program(2, p_r2, profile=MODEL_PROFILE)
        + host.pin_owner_writes({4: 0, 5: 0, 6: 0, 7: 0, 8: 0, 9: 1, 10: 1}, profile=MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    # Build RX nibble waveform
    rx_pins = [(0, 0)] * 24
    spans = []
    rx_spans = []
    for idx, (data, _) in enumerate(rx_spec):
        if idx > 0:
            rx_pins += [(0, 0)] * 32
        r_start = len(rx_pins)
        rx_pins += [(0, 1)] * 4
        for nib in _to_nibbles(rmii.PREAMBLE + data):
            rx_pins.append((nib, 1))
        spans.append(len(rx_pins))
        rx_spans.append((r_start, len(rx_pins)))
    rx_pins += [(0, 0)] * 40

    packed_tx = [_fd400_pack_tx(f, slide_end) for f in tx_frames]

    def host_tx():
        for w in packed_tx:
            p0 = min(16, len(w))
            yield from port.write_fixed(FIFO0, w[:p0], div=1, gap=4)
            yield from port.write_fixed(sim.A_FSET, [1], div=1, gap=4)
            if w[p0:]:
                yield from port.write_fixed(FIFO0, w[p0:], div=1, gap=4)
            for _ in range(180):
                yield (1, ())

    port.script = host_tx()
    tx_sink = Fd400TxSink()
    uo_trace = []
    host_clks = len(rx_pins)
    for t in range(len(rx_pins)):
        uo, uio_out, uio_oe = chip.outputs()
        tx_sink.sample(uio_out, uio_oe, uo)
        nib, dv = rx_pins[t]
        # Drive RX on uio[3:0] while TX drives uio[7:4]
        uio_bus = (uio_out & uio_oe) | (nib & 0xF)
        port.clock(dv, uio_bus)
        if port.script is None and host_clks == len(rx_pins):
            host_clks = t + 1
        uo_trace.append(chip.outputs()[0] & 7)

    rx_checks = []
    for eof_t in spans:
        ok = any((uo_trace[t] & 2) for t in range(eof_t, min(len(uo_trace), eof_t + 30)))
        err = any((uo_trace[t] & 4) for t in range(eof_t, min(len(uo_trace), eof_t + 30)))
        rx_checks.append((ok, err))

    rx_summary = list(chip.cores[1].rxf)
    return _fd400_metrics(
        tx_frames, tx_sink, rx_spec, rx_summary, rx_checks,
        len(p_tx.words) + len(p_r1.words) + len(p_r2.words), rx_spans, host_clks,
    )


async def run_fd400_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    # External PHY drives ONLY uio[3:0] (ext_oe = 0x0F); chip drives uio[7:4]!
    ui, spi = await setup_dut(dut, ext_oe=0x0F, ext_val=0, quad=True)
    p_tx = load_pasm("fd400_tx_slide.pasm")
    p_r1 = load_pasm("fd400_rx_lane1.pasm")
    p_r2 = load_pasm("fd400_rx_lane2.pasm")
    slide_end = p_tx.labels["slide_end"]
    tx_frames, rx_spec = _fd400_test_data()

    await spi.apply_quad(
        host.load_program(0, p_tx, profile=PROFILE)
        + host.load_program(1, p_r1, profile=PROFILE)
        + host.load_program(2, p_r2, profile=PROFILE)
        + host.pin_owner_writes({4: 0, 5: 0, 6: 0, 7: 0, 8: 0, 9: 1, 10: 1}, profile=PROFILE)
    )
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    rx_pins = [(0, 0)] * 24
    spans = []
    rx_spans = []
    for idx, (data, _) in enumerate(rx_spec):
        if idx > 0:
            rx_pins += [(0, 0)] * 32
        r_start = len(rx_pins)
        rx_pins += [(0, 1)] * 4
        for nib in _to_nibbles(rmii.PREAMBLE + data):
            rx_pins.append((nib, 1))
        spans.append(len(rx_pins))
        rx_spans.append((r_start, len(rx_pins)))
    rx_pins += [(0, 0)] * 40

    tx_sink = Fd400TxSink()
    uo_trace = []

    async def tx_sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x07, "uo_out(FD400)")
            if uo & 1:
                uio_o = check_resolved(dut.uio_out, 0xF0, "uio_out(FD400_TX)")
                uio_e = check_resolved(dut.uio_oe, 0xF0, "uio_oe(FD400_TX)")
            else:
                uio_o, uio_e = 0, 0
            tx_sink.sample(uio_o, uio_e, uo)

    async def rx_driver():
        for nib, dv in rx_pins:
            await FallingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x06, "uo_out(FD400_RX)")
            uo_trace.append(uo & 7)
            dut.ext_val.value = nib & 0xF
            ui.set_bit(0, dv)
        await FallingEdge(dut.clk)
        dut.ext_val.value = 0
        ui.set_bit(0, 0)

    tx_task = cocotb.start_soon(tx_sampler())
    rx_task = cocotb.start_soon(rx_driver())

    t0 = cocotb.utils.get_sim_time(unit="ns")
    for f in tx_frames:
        w = _fd400_pack_tx(f, slide_end)
        p0 = min(16, len(w))
        await spi.qwrite(FIFO0, w[:p0], fixed=True)
        await spi.qwrite(sim.A_FSET, [1], fixed=False)
        if w[p0:]:
            await spi.qwrite(FIFO0, w[p0:], fixed=True)
        await ClockCycles(dut.clk, 180)
    t1 = cocotb.utils.get_sim_time(unit="ns")

    await rx_task
    await ClockCycles(dut.clk, 20)
    tx_task.kill()

    rx_checks = []
    for eof_t in spans:
        ok = any((uo_trace[t] & 2) for t in range(eof_t, min(len(uo_trace), eof_t + 30)))
        err = any((uo_trace[t] & 4) for t in range(eof_t, min(len(uo_trace), eof_t + 30)))
        rx_checks.append((ok, err))

    rx_summary = await spi.qread(FIFO1, nread=len(rx_spec), fixed=True)
    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    return _fd400_metrics(
        tx_frames, tx_sink, rx_spec, rx_summary, rx_checks,
        len(p_tx.words) + len(p_r1.words) + len(p_r2.words), rx_spans, host_clks, CLOCK_MHZ,
    )


CHALLENGERS = [
    dict(id="rx400_fletcher_match", tier="T3",
         title="400 Mbit/s Continuous 8-Bit RX + 96-Bit HW Fletcher-32x3 + 140ns Match",
         run_model=run_rx400_fletcher_model, run_rtl=run_rx400_fletcher_rtl),
    dict(id="gmii50_tx_400m", tier="T3",
         title="400 Mbit/s GMII-50 8-Bit Ethernet TX (Dual-Core Striped + Live QSPI)",
         run_model=run_gmii50_tx_model, run_rtl=run_gmii50_tx_rtl),
    dict(id="rx400_capture", tier="T3",
         title="400 Mbit/s 8-Bit Full-Byte Ethernet Capture (3-Core Block-Interleaved)",
         run_model=run_rx400_cap_model, run_rtl=run_rx400_cap_rtl),
    dict(id="fd400_mii50", tier="T3",
         title="400 Mbit/s Simultaneous Full-Duplex MII-50 (200M TX + 200M Verified RX)",
         run_model=run_fd400_model, run_rtl=run_fd400_rtl),
]
