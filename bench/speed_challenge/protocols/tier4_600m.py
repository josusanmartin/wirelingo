"""Tier 4 Challenger (600.0 Mbit/s — Pushing Beyond 400 Mbit/s on Frozen Silicon!):

tx600_striped12: 600.0 Mbit/s 3-Core Striped 12-Bit Framed Burst TX
  - Core 0 drives D[3:0]  on uio[3:0] (P0..P3)
  - Core 1 drives D[7:4]  on uio[7:4] (P4..P7)
  - Core 2 drives D[11:8] on uo[3:0]  (P8..P11) + TX_EN on uo[4] (P12, side-set!)
  - All 3 cores fire in 1-clock lockstep via computed-jump out pins, 4 slides!
  - Pre-staged 3 x 15 = 45 payload words = 180 bytes (120 12-bit beats @ 600 Mbit/s)
    per frame, pipelined across 2 frames (pseudorandom + all-zero payload), every
    frame carrying 6B preamble/SFD + 6B header + 164B payload + IEEE 802.3 CRC-32 FCS!
"""
import pathlib
import zlib

from pe import asm, host, rmii, sim
from pe.profile import Profile

CHALLENGE_DIR = pathlib.Path(__file__).resolve().parents[1]
FW_DIR = CHALLENGE_DIR / "firmware"
MODEL_PROFILE = Profile("ttihp27a", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
FIFO0 = sim.core_reg(0, sim.C_FIFO)
FIFO1 = sim.core_reg(1, sim.C_FIFO)
FIFO2 = sim.core_reg(2, sim.C_FIFO)

PRE6 = bytes([0x55, 0x55, 0x55, 0x55, 0x55, 0xD5])


def _asm_local(name: str, defines: dict | None = None):
    return asm.assemble((FW_DIR / name).read_text(), defines or {})


def make_12b_frame(seq: int, payload_len: int = 164, seed: int = 0, fill=None) -> bytes:
    """Build 180-byte (divisible by 3!) framed packet: 6B pre/SFD + 6B hdr + payload + 4B CRC-32."""
    hdr = b"WL" + seq.to_bytes(2, "big") + payload_len.to_bytes(2, "big")
    pay = bytes([fill]) * payload_len if fill is not None else bytes(((seed * 67 + i * 23) & 0xFF) for i in range(payload_len))
    body = hdr + pay
    fcs = zlib.crc32(body).to_bytes(4, "little")
    wire = PRE6 + body + fcs
    assert len(wire) % 3 == 0 and len(wire) // 3 * 2 == 120, len(wire)
    return wire


def bytes_to_12b_beats(wire: bytes) -> list[int]:
    assert len(wire) % 3 == 0
    beats = []
    for i in range(0, len(wire), 3):
        b0, b1, b2 = wire[i], wire[i + 1], wire[i + 2]
        beats.append(b0 | ((b1 & 0xF) << 8))
        beats.append((b1 >> 4) | (b2 << 4))
    return beats


def beats_12b_to_bytes(beats: list[int]) -> bytes:
    assert len(beats) % 2 == 0
    out = bytearray()
    for i in range(0, len(beats), 2):
        w0, w1 = beats[i], beats[i + 1]
        b0 = w0 & 0xFF
        b1 = ((w0 >> 8) & 0xF) | ((w1 & 0xF) << 4)
        b2 = (w1 >> 4) & 0xFF
        out += bytes([b0, b1, b2])
    return bytes(out)


class Tx600Sink:
    """Pins-only 12-bit SDR framed sink: D[3:0]=uio[3:0], D[7:4]=uio[7:4], D[11:8]=uo[3:0], TX_EN=uo[4]."""

    def __init__(self):
        self.bursts = []
        self.cur = None
        self.cycle = 0

    def sample(self, uio_out: int, uio_oe: int, uo_out: int):
        en = (uo_out >> 4) & 1
        if en:
            assert uio_oe == 0xFF, f"uio[7:0] not driven while TX_EN=1 (oe=0x{uio_oe:02x})"
            beat = (uio_out & 0xFF) | ((uo_out & 0xF) << 8)
            if self.cur is None:
                self.cur = []
                self.bursts.append((self.cycle, self.cur))
            self.cur.append(beat)
        elif self.cur is not None:
            self.cur = None
        self.cycle += 1

    def decode_frames(self):
        out = []
        for t, beats in self.bursts:
            raw = beats_12b_to_bytes(beats)
            assert raw[:6] == PRE6, f"bad preamble {raw[:6].hex()}"
            body_and_fcs = raw[6:]
            body, fcs = body_and_fcs[:-4], body_and_fcs[-4:]
            assert zlib.crc32(body).to_bytes(4, "little") == fcs, "CRC-32 mismatch on 600M 12-bit frame"
            assert body[:2] == b"WL", f"bad magic {body[:2]}"
            out.append((t, raw, len(beats)))
        return out


def _tx600_frames():
    return [
        make_12b_frame(seq=1, payload_len=164, seed=101),
        make_12b_frame(seq=2, payload_len=164, seed=102, fill=0),
    ]


def _tx600_pack(wire: bytes, slide_end: int):
    beats = bytes_to_12b_beats(wire)
    assert len(beats) % 8 == 0 and len(beats) <= 120, len(beats)
    entry = slide_end - len(beats)
    n0 = [b & 0xF for b in beats]
    n1 = [(b >> 4) & 0xF for b in beats]
    n2 = [(b >> 8) & 0xF for b in beats]
    pack = lambda ns: [entry] + [sum(ns[i + j] << (4 * j) for j in range(8)) for i in range(0, len(ns), 8)]
    return pack(n0), pack(n1), pack(n2)


def _tx600_metrics(frames, sink: Tx600Sink, imem_words: int, clock_mhz=50.0):
    got = sink.decode_frames()
    assert len(got) == len(frames), f"TX600 expected {len(frames)} frames, got {len(got)}"
    total_beats = 0
    total_payload_bytes = 0
    for (t_s, raw, n_beats), exp in zip(got, frames):
        assert raw == exp, "TX600 byte mismatch"
        total_beats += n_beats
        total_payload_bytes += len(exp) - 6  # excluding 6B preamble/SFD

    wire_mbps = 12.0 * clock_mhz
    payload_mbps = (total_payload_bytes * 8.0 / total_beats) * clock_mhz
    return dict(
        id="tx600_striped12",
        tier="T4",
        title="600 Mbit/s 3-Core Striped 12-Bit Framed Burst TX",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=12,
        direction="tx",
        mode="host_pipelined_burst",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0] (D[7:0]), uo[3:0] (D[11:8]), uo[4] (TX_EN)",
        qspi_coexistence="qspi_write_idle",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_payload_bytes,
        verified_frames=len(frames),
        duration_us=round(total_beats / clock_mhz, 2),
        integrity_check="6B preamble/SFD + WL header + IEEE 802.3 CRC-32 FCS across 12-bit bus (2x180B)",
        notes="3 cores lockstep via PIN_OWNER + computed-jump slides (45 pre-staged payload words = 180B/frame @ 600.0 Mbit/s!)",
    )


def run_tx600_model():
    p0 = _asm_local("tx600_slide_data.pasm", {"OUT_BASE": 0})
    p1 = _asm_local("tx600_slide_data.pasm", {"OUT_BASE": 4})
    p2 = _asm_local("tx600_slide_en.pasm")
    slide_end = p0.labels["slide_end"]
    assert p1.labels["slide_end"] == slide_end and p2.labels["slide_end"] == slide_end
    frames = _tx600_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)
    for a, d in (
        host.load_program(0, p0, profile=MODEL_PROFILE)
        + host.load_program(1, p1, profile=MODEL_PROFILE)
        + host.load_program(2, p2, profile=MODEL_PROFILE)
        + host.pin_owner_writes(
            {0: 0, 1: 0, 2: 0, 3: 0, 4: 1, 5: 1, 6: 1, 7: 1, 8: 2, 9: 2, 10: 2, 11: 2, 12: 2},
            profile=MODEL_PROFILE,
        )
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    packed = [_tx600_pack(f, slide_end) for f in frames]

    def host_sched():
        for w0, w1, w2 in packed:
            yield from port.write_fixed(FIFO0, w0, div=1, gap=4)
            yield from port.write_fixed(FIFO1, w1, div=1, gap=4)
            yield from port.write_fixed(FIFO2, w2, div=1, gap=4)
            yield from port.write_fixed(sim.A_FSET, [1], div=1, gap=4)
            for _ in range(150):
                yield (1, ())

    port.script = host_sched()
    sink = Tx600Sink()
    for _ in range(1800):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
        if port.script is None:
            break
    for _ in range(40):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
    return _tx600_metrics(frames, sink, len(p0.words) + len(p1.words) + len(p2.words))


async def run_tx600_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, RisingEdge
    from rtl_helpers import CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    p0 = load_pasm("tx600_slide_data.pasm", defines={"OUT_BASE": 0})
    p1 = load_pasm("tx600_slide_data.pasm", defines={"OUT_BASE": 4})
    p2 = load_pasm("tx600_slide_en.pasm")
    slide_end = p0.labels["slide_end"]
    frames = _tx600_frames()

    await spi.apply_quad(
        host.load_program(0, p0, profile=PROFILE)
        + host.load_program(1, p1, profile=PROFILE)
        + host.load_program(2, p2, profile=PROFILE)
        + host.pin_owner_writes(
            {0: 0, 1: 0, 2: 0, 3: 0, 4: 1, 5: 1, 6: 1, 7: 1, 8: 2, 9: 2, 10: 2, 11: 2, 12: 2},
            profile=PROFILE,
        )
    )
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    sink = Tx600Sink()

    async def sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x1F, "uo_out(TX600)")
            if (uo >> 4) & 1:
                uio_o = check_resolved(dut.uio_out, 0xFF, "uio_out(TX600)")
                uio_e = check_resolved(dut.uio_oe, 0xFF, "uio_oe(TX600)")
            else:
                uio_o, uio_e = 0, 0
            sink.sample(uio_o, uio_e, uo)

    task = cocotb.start_soon(sampler())
    for f in frames:
        w0, w1, w2 = _tx600_pack(f, slide_end)
        await spi.qwrite(FIFO0, w0, fixed=True)
        await spi.qwrite(FIFO1, w1, fixed=True)
        await spi.qwrite(FIFO2, w2, fixed=True)
        await spi.qwrite(sim.A_FSET, [1], fixed=False)
        await ClockCycles(dut.clk, 150)
    await ClockCycles(dut.clk, 40)
    task.kill()

    return _tx600_metrics(frames, sink, len(p0.words) + len(p1.words) + len(p2.words), CLOCK_MHZ)


# --------------------------------------------------------------- fd600_8rx_4tx
def _fd600_to_nibs(data: bytes) -> list[int]:
    return [(b >> s) & 0xF for b in data for s in (0, 4)]


def _fd600_from_nibs(nibs: list[int]) -> bytes:
    return bytes((nibs[i] | (nibs[i + 1] << 4)) for i in range(0, len(nibs) - 1, 2))


class Fd600TxSink:
    """Pins-only 4-bit TX sink on uo[3:0] (D) + uo[4] (TX_EN)."""

    def __init__(self):
        self.bursts = []
        self.cur = None
        self.cycle = 0

    def sample(self, uo_out: int):
        en = (uo_out >> 4) & 1
        if en:
            if self.cur is None:
                self.cur = []
                self.bursts.append((self.cycle, self.cur))
            self.cur.append(uo_out & 0xF)
        elif self.cur is not None:
            self.cur = None
        self.cycle += 1

    def frames(self):
        pre = _fd600_to_nibs(rmii.PREAMBLE)
        return [(t, _fd600_from_nibs(n[len(pre):]), n[:len(pre)] == pre, len(n)) for t, n in self.bursts]


def _fd600_data():
    # Two full-duplex rounds: each round simultaneously captures a 64B Ethernet frame at 400M RX
    # AND transmits a 64B Ethernet frame (+8B preamble = 144 nibbles) at 200M TX (live QSPI refill)!
    rx_frames = [rmii.make_frame(64, seed=111), rmii.make_frame(64, seed=112, fill=0)]
    tx_frames = [rmii.make_frame(64, seed=113), rmii.make_frame(64, seed=114, fill=0)]
    return rx_frames, tx_frames


def _fd600_pack_tx(frame: bytes, slide_end: int):
    nibs = _fd600_to_nibs(rmii.PREAMBLE + frame)
    assert len(nibs) == 144 and len(nibs) % 8 == 0
    entry = slide_end - len(nibs)
    return [entry] + [sum(nibs[i + j] << (4 * j) for j in range(8)) for i in range(0, len(nibs), 8)]


def _fd600_reassemble(w0: list[int], w1: list[int]) -> bytes:
    assert len(w0) == 8 and len(w1) == 8, (len(w0), len(w1))
    out = bytearray()
    for a, b in zip(w0, w1):
        out += a.to_bytes(4, "little") + b.to_bytes(4, "little")
    return bytes(out)


def _fd600_metrics(rx_frames, got_rx, tx_frames, tx_sink: Fd600TxSink, ovf, imem_words, rx_spans, clock_mhz=50.0):
    assert ovf == 0, f"FD600 RX overflow flag set: {ovf}"
    assert got_rx == rx_frames, "FD600 400M RX mismatch"
    assert all(rmii.fcs_ok(f) for f in got_rx), "FD600 RX FCS failed"
    got_tx = tx_sink.frames()
    assert len(got_tx) == len(tx_frames), f"FD600 TX expected {len(tx_frames)}, got {len(got_tx)}"
    tx_spans = []
    for (t_s, data, pre_ok, n_n), exp in zip(got_tx, tx_frames):
        assert pre_ok and data == exp and rmii.fcs_ok(data) and n_n == 2 * (8 + len(exp))
        tx_spans.append((t_s, t_s + n_n))

    assert len(rx_spans) == len(tx_spans)
    per_round_overlap = [
        max(0, min(re, te) - max(rs, ts))
        for (rs, re), (ts, te) in zip(rx_spans, tx_spans)
    ]
    assert all(ov >= 50 for ov in per_round_overlap), (
        f"FD600 requires simultaneous 400M RX + 200M TX overlap >=50 clks/round, "
        f"got {per_round_overlap} (rx_spans={rx_spans}, tx_spans={tx_spans})"
    )

    total_bytes = sum(len(f) for f in rx_frames) + sum(len(f) for f in tx_frames)
    # Simultaneous aggregate wire rate: 8b RX (400M) + 4b TX (200M) = 600.0 Mbit/s!
    tx_clks = sum(2 * (8 + len(f)) for f in tx_frames)
    return dict(
        id="fd600_8rx_4tx",
        tier="T4",
        title="600 Mbit/s Simultaneous Full-Duplex (400M 8-Bit RX + 200M 4-Bit TX)",
        wire_mbps=round(12.0 * clock_mhz, 2),
        payload_mbps=round((total_bytes * 8.0 / tx_clks) * clock_mhz, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=12,
        direction="full_duplex",
        mode="hybrid",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0]+ui[0] (400M RX), uo[3:0]+uo[4] (200M TX)",
        qspi_coexistence="qspi_write_idle",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(rx_frames) + len(tx_frames),
        duration_us=round(tx_clks / clock_mhz, 2),
        integrity_check="Dual independent IEEE 802.3 CRC-32 FCS (400M 8b RX + 200M 4b TX, 2 rounds) + overlap assert + zero F_OVF",
        notes=f"C0+C1 capture 64B @ 400M RX while C2 transmits 64B @ 200M TX ({per_round_overlap} clks verified overlap/round)",
        extra={"simultaneous_overlap_clks_per_round": per_round_overlap},
    )


def run_fd600_model():
    p_r0 = _asm_local("fd600_rx_cap0.pasm")
    p_r1 = _asm_local("fd600_rx_cap1.pasm")
    p_tx = _asm_local("tx600_slide_en.pasm")
    slide_end = p_tx.labels["slide_end"]
    rx_frames, tx_frames = _fd600_data()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)
    for a, d in (
        host.load_program(0, p_r0, profile=MODEL_PROFILE)
        + host.load_program(1, p_r1, profile=MODEL_PROFILE)
        + host.load_program(2, p_tx, profile=MODEL_PROFILE)
        + host.pin_owner_writes({8: 2, 9: 2, 10: 2, 11: 2, 12: 2}, profile=MODEL_PROFILE)
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_SYNCBYP, wdata=1 << 16)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    tx_sink = Fd600TxSink()
    got_rx = []
    rx_spans = []
    for rxf, txf in zip(rx_frames, tx_frames):
        tx_w = _fd600_pack_tx(txf, slide_end)
        # Pre-stage 16 words in TXF2 (1 descriptor + 15 payload words), leave 3 refill words!
        for w in tx_w[:16]:
            chip.step(we=True, addr=FIFO2, wdata=w)
        # Build RX 8-bit stream timed to overlap dead-center with the 144-clk 200M TX burst!
        rx_stream = [(0, 0)] * 28 + [(0, 1)] * 4 + [(b, 1) for b in rmii.PREAMBLE + rxf] + [(0, 0)] * 60
        r_base = tx_sink.cycle
        rx_spans.append((r_base + 28, r_base + 28 + 4 + len(rmii.PREAMBLE) + len(rxf)))

        def round_host(rem=tx_w[16:]):
            yield from port.write_fixed(sim.A_FSET, [1], div=1, gap=4)  # launch TX (F0)
            yield from port.write_fixed(FIFO2, rem, div=1, gap=4)      # live QSPI refill (io_oe==0!)

        port.script = round_host()
        for t in range(len(rx_stream) + 40):
            uo, _, _ = chip.outputs()
            tx_sink.sample(uo)
            b, dv = rx_stream[t] if t < len(rx_stream) else (0, 0)
            port.clock(dv, b)
        w0 = list(chip.cores[0].rxf); chip.cores[0].rxf.clear()
        w1 = list(chip.cores[1].rxf); chip.cores[1].rxf.clear()
        got_rx.append(_fd600_reassemble(w0, w1))

    ovf = (chip.flags >> 1) & 1
    return _fd600_metrics(
        rx_frames, got_rx, tx_frames, tx_sink, ovf,
        len(p_r0.words) + len(p_r1.words) + len(p_tx.words), rx_spans,
    )


async def run_fd600_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
    from rtl_helpers import CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0xFF, ext_val=0, quad=True)
    p_r0 = load_pasm("fd600_rx_cap0.pasm")
    p_r1 = load_pasm("fd600_rx_cap1.pasm")
    p_tx = load_pasm("tx600_slide_en.pasm")
    slide_end = p_tx.labels["slide_end"]
    rx_frames, tx_frames = _fd600_data()

    await spi.apply_quad(
        host.load_program(0, p_r0, profile=PROFILE)
        + host.load_program(1, p_r1, profile=PROFILE)
        + host.load_program(2, p_tx, profile=PROFILE)
        + host.pin_owner_writes({8: 2, 9: 2, 10: 2, 11: 2, 12: 2}, profile=PROFILE)
    )
    await spi.write1(sim.A_SYNCBYP, [1 << 16])
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 4)

    tx_sink = Fd600TxSink()
    sampling_tx = False

    async def tx_sampler():
        while True:
            await RisingEdge(dut.clk)
            if sampling_tx:
                uo = check_resolved(dut.uo_out, 0x1F, "uo_out(FD600_TX)")
                tx_sink.sample(uo)

    tx_task = cocotb.start_soon(tx_sampler())
    got_rx = []
    rx_spans = []

    for rxf, txf in zip(rx_frames, tx_frames):
        tx_w = _fd600_pack_tx(txf, slide_end)
        await spi.qwrite(FIFO2, tx_w[:16], fixed=True)
        rx_stream = [(0, 0)] * 28 + [(0, 1)] * 4 + [(b, 1) for b in rmii.PREAMBLE + rxf] + [(0, 0)] * 30
        r_base = tx_sink.cycle
        rx_spans.append((r_base + 28, r_base + 28 + 4 + len(rmii.PREAMBLE) + len(rxf)))

        async def drive_rx(stream=rx_stream):
            for b, dv in stream:
                await FallingEdge(dut.clk)
                dut.ext_val.value = b
                ui.set_bit(0, dv)
            await FallingEdge(dut.clk)
            dut.ext_val.value = 0
            ui.set_bit(0, 0)

        sampling_tx = True
        rx_task = cocotb.start_soon(drive_rx())
        await spi.qwrite(sim.A_FSET, [1], fixed=False)
        await spi.qwrite(FIFO2, tx_w[16:], fixed=True)
        await rx_task
        await ClockCycles(dut.clk, 60)
        sampling_tx = False
        # Drain captured 400M RX frame lazily (io_oe=1 during quad read is AFTER TX burst ended!)
        w0 = await spi.qread(FIFO0, nread=8, fixed=True)
        w1 = await spi.qread(FIFO1, nread=8, fixed=True)
        got_rx.append(_fd600_reassemble(w0, w1))

    tx_task.kill()
    ovf = ((await spi.qread(sim.A_FSET, nread=1))[0] >> 1) & 1
    return _fd600_metrics(
        rx_frames, got_rx, tx_frames, tx_sink, ovf,
        len(p_r0.words) + len(p_r1.words) + len(p_tx.words), rx_spans, CLOCK_MHZ,
    )


CHALLENGERS = [
    dict(id="tx600_striped12", tier="T4",
         title="600 Mbit/s 3-Core Striped 12-Bit Framed Burst TX",
         run_model=run_tx600_model, run_rtl=run_tx600_rtl),
    dict(id="fd600_8rx_4tx", tier="T4",
         title="600 Mbit/s Simultaneous Full-Duplex (400M 8-Bit RX + 200M 4-Bit TX)",
         run_model=run_fd600_model, run_rtl=run_fd600_rtl),
]
