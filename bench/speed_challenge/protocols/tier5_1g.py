"""Tier 5 Challengers (750 Mbit/s TX -> 1.000 Gbit/s Full-Duplex @ 50.0 MHz Slow-Corner SDF,
and 1.05+ Gbit/s Single-Direction / 1.40+ Gbit/s Full-Duplex @ 70.0 MHz Typ-Corner SDF!):

1. tx750_15bit:  100% of ALL 15 output pins on the frozen silicon (uio[7:0] + uo[6:0]):
   - Core 0: uio[7:0] (8b/clk = 400.0 Mbit/s @ 50 MHz)
   - Core 1: uo[6:0]  (7b/clk = 350.0 Mbit/s @ 50 MHz)
   - Total: 15b/clk = 750.0 Mbit/s @ 50.0 MHz slow-corner SDF (1,050.0 Mbit/s @ 70.0 MHz typ SDF!)
   - In-band self-delimited framing: idle=15'h0000, 7x 15'h5555 + 1x 15'h7D55 SFD +
     56 beats = 105 exact bytes (6B WL header + 95B payload + 4B IEEE 802.3 CRC-32 FCS),
     returning cleanly to 15'h0000 after beat 63!

2. fd1000_20pin: 100% of ALL 20 core-accessible protocol pins simultaneously:
   - Core 0 + Core 1: 15-bit in-band framed TX (uio[7:0] + uo[6:0] = 750.0 Mbit/s @ 50 MHz)
   - Core 2:           5-bit in-band framed RX (ui[4:0] = 250.0 Mbit/s @ 50 MHz, 30B w/ IEEE 802.3 CRC-32)
   - Total simultaneous verified wire rate at official 50.0 MHz slow-corner SDF:
     750.0 + 250.0 = 1,000.0 Mbit/s = 1.000 Gbit/s EXACTLY! (1.400 Gbit/s @ 70.0 MHz typ SDF!)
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

PRE15 = [0x5555] * 7 + [0x7D55]  # 8-beat 15-bit preamble + SFD (non-zero, MSB=1 on SFD)
RX5_PRE = [0x0A] * 4 + [0x1D]    # 4x 5'b01010 (ui[4]=0) + 1x 5'b11101 (ui[4]=1 SFD)


def _asm_local(name: str):
    return asm.assemble((FW_DIR / name).read_text())


# --------------------------------------------------------------- 15-bit TX codec
def make_15b_payload_bytes(seq: int, seed: int = 0, fill=None) -> bytes:
    """Build 105-byte exact payload block: 6B header + 95B data + 4B IEEE 802.3 CRC-32."""
    hdr = b"WL" + seq.to_bytes(2, "big") + (95).to_bytes(2, "big")
    pay = bytes([fill]) * 95 if fill is not None else bytes(((seed * 73 + i * 29) & 0xFF) for i in range(95))
    body = hdr + pay
    fcs = zlib.crc32(body).to_bytes(4, "little")
    out = body + fcs
    assert len(out) == 105  # 840 bits = 56 x 15-bit beats exactly!
    return out


def bytes_to_15b_beats(data: bytes) -> list[int]:
    """Pack 105 bytes (840 bits) into 56 exact 15-bit beats (LSB-first bitstream)."""
    assert len(data) * 8 % 15 == 0
    val = int.from_bytes(data, "little")
    nbeats = (len(data) * 8) // 15
    return [(val >> (15 * i)) & 0x7FFF for i in range(nbeats)]


def beats_15b_to_bytes(beats: list[int]) -> bytes:
    assert len(beats) * 15 % 8 == 0
    val = 0
    for i, b in enumerate(beats):
        val |= (b & 0x7FFF) << (15 * i)
    return val.to_bytes((len(beats) * 15) // 8, "little")


def pack_15b_frame(payload_105b: bytes) -> tuple[list[int], list[int]]:
    """Pack 64-beat 15-bit frame (8B-equiv preamble/SFD + 56 payload beats) into 16w C0 + 16w C1."""
    beats = PRE15 + bytes_to_15b_beats(payload_105b)
    assert len(beats) == 64
    lo8 = [b & 0xFF for b in beats]
    hi7 = [(b >> 8) & 0x7F for b in beats]
    w0 = [sum(lo8[i + j] << (8 * j) for j in range(4)) for i in range(0, 64, 4)]
    w1 = [sum(hi7[i + j] << (7 * j) for j in range(4)) for i in range(0, 64, 4)]
    assert len(w0) == 16 and len(w1) == 16
    return w0, w1


class Tx750Sink:
    """Pins-only in-band 15-bit SDR sink: D[7:0]=uio[7:0], D[14:8]=uo[6:0].

    Detects frames purely in-band (no TX_EN pin!): watches for the 8-beat
    preamble+SFD (7x 0x5555 + 0x7D55), captures the following 56 beats (105 bytes),
    verifies clean return to 15'h0000 idle, header magic/len, and IEEE 802.3 CRC-32!
    """

    def __init__(self):
        self.samples = []  # (beat15, uio_oe8)

    def sample(self, uio_out: int, uio_oe: int, uo_out: int):
        beat = (uio_out & 0xFF) | ((uo_out & 0x7F) << 8)
        oe = uio_oe & 0xFF
        if beat != 0:
            assert oe == 0xFF, f"uio[7:0] not driven during active 15-bit beat (oe=0x{oe:02x})"
        self.samples.append((beat, oe))

    def decode_frames(self):
        """Return list of (start_cycle, end_cycle, payload_105b) verified with CRC-32.

        Checks uio_oe == 0xFF on EVERY beat (all 64 active beats, including all-zero beats)
        of each decoded frame so undriven zero-valued lanes can never pass silently.
        """
        s = self.samples
        out = []
        i = 0
        n = len(s)
        while i <= n - 64:
            if [b for b, _ in s[i:i + 8]] == PRE15:
                for off in range(64):
                    b_val, oe_val = s[i + off]
                    assert oe_val == 0xFF, (
                        f"uio[7:0] undriven on active frame beat {off} (beat=0x{b_val:04X}, oe=0x{oe_val:02X})"
                    )
                beats = [b for b, _ in s[i + 8:i + 64]]
                assert len(beats) == 56
                # Verify clean return to 15'h0000 right after beat 63
                if i + 64 < n:
                    assert s[i + 64][0] == 0, f"expected 15'h0000 idle after beat 63, got 0x{s[i + 64][0]:04X}"
                raw = beats_15b_to_bytes(beats)
                body, fcs = raw[:-4], raw[-4:]
                assert body[:2] == b"WL", f"bad magic {body[:2]!r}"
                assert zlib.crc32(body).to_bytes(4, "little") == fcs, "CRC-32 mismatch on 15-bit TX frame"
                out.append((i, i + 64, raw))
                i += 64
            else:
                i += 1
        return out


# --------------------------------------------------------------- 5-bit RX codec
def make_5b_rx_frame(seq: int, seed: int = 0, fill=None) -> bytes:
    """Build 30-byte (240-bit = 48 x 5-bit beats) RX frame: 2B hdr + 24B payload + 4B CRC-32."""
    hdr = bytes([0x57, seq & 0xFF])
    pay = bytes([fill]) * 24 if fill is not None else bytes(((seed * 47 + i * 17) & 0xFF) for i in range(24))
    body = hdr + pay
    fcs = zlib.crc32(body).to_bytes(4, "little")
    out = body + fcs
    assert len(out) == 30
    return out


def bytes_to_5b_beats(data: bytes) -> list[int]:
    assert len(data) * 8 % 5 == 0
    val = int.from_bytes(data, "little")
    nbeats = (len(data) * 8) // 5
    return [(val >> (5 * i)) & 0x1F for i in range(nbeats)]


def unpack_rx5_words(words: list[int]) -> bytes:
    """Unpack 8 words (30-bit right-shifted autopush, 6 beats/word) -> 48 beats -> 30 bytes."""
    assert len(words) == 8, len(words)
    beats = []
    for w in words:
        for j in range(6):
            beats.append((w >> (2 + 5 * j)) & 0x1F)
    assert len(beats) == 48
    val = 0
    for i, b in enumerate(beats):
        val |= (b & 0x1F) << (5 * i)
    return val.to_bytes(30, "little")


# ----------------------------------------------------------------- tx750_15bit
def _tx750_frames():
    return [
        make_15b_payload_bytes(seq=1, seed=121),
        make_15b_payload_bytes(seq=2, seed=122, fill=0),
    ]


def _tx750_metrics(frames, sink: Tx750Sink, imem_words: int, clock_mhz=50.0):
    got = sink.decode_frames()
    assert len(got) == len(frames), f"TX750 expected {len(frames)} frames, got {len(got)}"
    for (_, _, raw), exp in zip(got, frames):
        assert raw == exp, "TX750 byte mismatch"
    total_beats = 64 * len(frames)
    total_bytes = sum(len(f) for f in frames)
    app_bytes = 95 * len(frames)
    wire_mbps = 15.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / total_beats) * clock_mhz
    app_payload_mbps = (app_bytes * 8.0 / total_beats) * clock_mhz
    return dict(
        id="tx750_15bit",
        tier="T5",
        title="750 Mbit/s Digital Burst 15-Bit In-Band Framed TX (15 Output Pins)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=15,
        direction="tx",
        mode="host_pipelined_burst",
        cores_used=2,
        imem_words=imem_words,
        pins_used="uio[7:0] (D[7:0]), uo[6:0] (D[14:8]) — 15 output pins",
        qspi_coexistence="qspi_write_idle",
        hostport_sck_mhz=round(min(clock_mhz, 50.0), 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(total_beats / clock_mhz, 2),
        integrity_check="In-band 8-beat 15b preamble/SFD + WL header + IEEE 802.3 CRC-32 FCS (2x105B, incl. zeros)",
        notes="Digital burst (64 clks/frame, excl. host staging): 656.25M framed / 593.75M app payload at 50 MHz slow SDF",
        extra={"app_payload_mbps": round(app_payload_mbps, 2), "active_clks_per_round": 64},
    )


def run_tx750_model():
    p0 = _asm_local("tx750_lo8.pasm")
    p1 = _asm_local("tx750_hi7.pasm")
    frames = _tx750_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)
    for a, d in (
        host.load_program(0, p0, profile=MODEL_PROFILE)
        + host.load_program(1, p1, profile=MODEL_PROFILE)
        + host.pin_owner_writes(
            {**{i: 0 for i in range(8)}, **{8 + i: 1 for i in range(7)}},
            profile=MODEL_PROFILE,
        )
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x03 | (0x03 << 8))
    chip.step()
    chip.step()

    packed = [pack_15b_frame(f) for f in frames]

    def host_sched():
        for w0, w1 in packed:
            yield from port.write_fixed(FIFO0, w0, div=1, gap=4)
            yield from port.write_fixed(FIFO1, w1, div=1, gap=4)
            yield from port.write_fixed(sim.A_FSET, [1], div=1, gap=4)
            for _ in range(90):
                yield (1, ())

    port.script = host_sched()
    sink = Tx750Sink()
    for _ in range(1200):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
        if port.script is None:
            break
    for _ in range(30):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
    return _tx750_metrics(frames, sink, len(p0.words) + len(p1.words))


async def run_tx750_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, SpeedHostSpi, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    # At >50 MHz typ-corner characterization, keep host SCK at <= 50 MHz (20 ns) per signoff SCK spec!
    if CLK_NS < 19.5:
        spi = SpeedHostSpi(dut, ui, period_ns=20.0)
    p0 = load_pasm("tx750_lo8.pasm")
    p1 = load_pasm("tx750_hi7.pasm")
    frames = _tx750_frames()

    await spi.apply_quad(
        host.load_program(0, p0, profile=PROFILE)
        + host.load_program(1, p1, profile=PROFILE)
        + host.pin_owner_writes(
            {**{i: 0 for i in range(8)}, **{8 + i: 1 for i in range(7)}},
            profile=PROFILE,
        )
    )
    await spi.qwrite(sim.A_CTRL, [0x03 | (0x03 << 8)], fixed=False)
    await ClockCycles(dut.clk, 6)

    sink = Tx750Sink()

    async def sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x7F, "uo_out(TX750)")
            uio_o = check_resolved(dut.uio_out, 0xFF, "uio_out(TX750)")
            uio_e = check_resolved(dut.uio_oe, 0xFF, "uio_oe(TX750)")
            sink.sample(uio_o, uio_e, uo)

    task = cocotb.start_soon(sampler())
    for f in frames:
        w0, w1 = pack_15b_frame(f)
        await spi.qwrite(FIFO0, w0, fixed=True)
        await spi.qwrite(FIFO1, w1, fixed=True)
        await spi.qwrite(sim.A_FSET, [1], fixed=False)
        await ClockCycles(dut.clk, 90)
    await ClockCycles(dut.clk, 20)
    task.kill()
    return _tx750_metrics(frames, sink, len(p0.words) + len(p1.words), CLOCK_MHZ)


# ---------------------------------------------------------------- fd1000_20pin
def _fd1000_frames():
    tx_frames = [
        make_15b_payload_bytes(seq=1, seed=131),
        make_15b_payload_bytes(seq=2, seed=132, fill=0),
    ]
    rx_frames = [
        make_5b_rx_frame(seq=1, seed=141),
        make_5b_rx_frame(seq=2, seed=142, fill=0),
    ]
    return tx_frames, rx_frames


def _fd1000_metrics(tx_frames, tx_sink: Tx750Sink, rx_frames, got_rx, overlap_cycles: list[int], imem_words: int, clock_mhz=50.0):
    got_tx = tx_sink.decode_frames()
    assert len(got_tx) == len(tx_frames), f"FD1000 TX expected {len(tx_frames)} frames, got {len(got_tx)}"
    for (_, _, raw), exp in zip(got_tx, tx_frames):
        assert raw == exp, "FD1000 750M TX mismatch"

    assert len(got_rx) == len(rx_frames), f"FD1000 RX count mismatch {len(got_rx)}"
    for raw, exp in zip(got_rx, rx_frames):
        assert raw == exp, f"FD1000 250M RX byte mismatch"
        body, fcs = raw[:-4], raw[-4:]
        assert zlib.crc32(body).to_bytes(4, "little") == fcs, "FD1000 RX CRC-32 failed"

    # Strictly enforce real simultaneous overlap across all 20 pins!
    assert all(ov >= 48 for ov in overlap_cycles), f"insufficient 20-pin overlap: {overlap_cycles}"

    total_bytes = sum(len(f) for f in tx_frames) + sum(len(f) for f in rx_frames)
    app_bytes = 95 * len(tx_frames) + 24 * len(rx_frames)
    # Active simultaneous digital burst pin rate: 15b TX + 5b RX = 20 bits/clk * clock_mhz
    wire_mbps = 20.0 * clock_mhz
    tx_beats = 64 * len(tx_frames)
    payload_mbps = (total_bytes * 8.0 / tx_beats) * clock_mhz
    app_payload_mbps = (app_bytes * 8.0 / tx_beats) * clock_mhz
    return dict(
        id="fd1000_20pin",
        tier="T5",
        title="1.000 Gbit/s Digital Burst Full-Duplex 20-Pin Engine (15b TX + 5b RX)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=20,
        direction="full_duplex",
        mode="hybrid",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[7:0]+uo[6:0] (750M 15b TX), ui[4:0] (250M 5b RX) — 20 protocol pins",
        qspi_coexistence="qspi_idle",
        hostport_sck_mhz=round(min(clock_mhz, 50.0), 3),
        verified_bytes=total_bytes,
        verified_frames=len(tx_frames) + len(rx_frames),
        duration_us=round(tx_beats / clock_mhz, 2),
        integrity_check="Dual independent IEEE 802.3 CRC-32 FCS (2x105B 15b TX + 2x30B 5b RX) + 48-clk (0.96 us) 20-pin overlap/round",
        notes="Digital burst (48 simultaneous clks = 0.96 us/round, excl. host refill/drain): 843.75M framed / 743.75M app payload at 50 MHz",
        extra={
            "simultaneous_20pin_clocks_per_round": overlap_cycles,
            "simultaneous_window_us_per_round": round(min(overlap_cycles) / clock_mhz, 3),
            "app_payload_mbps": round(app_payload_mbps, 2),
        },
    )


def run_fd1000_model():
    p0 = _asm_local("tx750_lo8.pasm")
    p1 = _asm_local("tx750_hi7.pasm")
    p2 = _asm_local("rx250_5bit.pasm")
    tx_frames, rx_frames = _fd1000_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    for a, d in (
        host.load_program(0, p0, profile=MODEL_PROFILE)
        + host.load_program(1, p1, profile=MODEL_PROFILE)
        + host.load_program(2, p2, profile=MODEL_PROFILE)
        + host.pin_owner_writes(
            {**{i: 0 for i in range(8)}, **{8 + i: 1 for i in range(7)}},
            profile=MODEL_PROFILE,
        )
    ):
        chip.step(we=True, addr=a, wdata=d)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    tx_sink = Tx750Sink()
    got_rx = []
    rx_intervals = []
    for txf, rxf in zip(tx_frames, rx_frames):
        w0, w1 = pack_15b_frame(txf)
        for w in w0:
            chip.step(we=True, addr=FIFO0, wdata=w)
        for w in w1:
            chip.step(we=True, addr=FIFO1, wdata=w)
        # Launch all 3 cores via F0 while CS_n is idle!
        chip.step(we=True, addr=sim.A_FSET, wdata=1)

        # RX waveform on ui[4:0]: 4 idle + 4 preamble(0x0A) + 1 SFD(0x1D) + 48 data beats + idle
        rx_beats = [0] * 4 + RX5_PRE + bytes_to_5b_beats(rxf) + [0] * 25
        base_idx = len(tx_sink.samples)
        rx_intervals.append((base_idx + 4 + len(RX5_PRE), base_idx + 4 + len(RX5_PRE) + 48))

        for rb in rx_beats:
            uo, uio_out, uio_oe = chip.outputs()
            tx_sink.sample(uio_out, uio_oe, uo)
            chip.step(rb & 0x1F, 0)
        w2 = list(chip.cores[2].rxf)
        chip.cores[2].rxf.clear()
        got_rx.append(unpack_rx5_words(w2))

    got_tx = tx_sink.decode_frames()
    overlaps = [
        max(0, min(tx_e, rx_e) - max(tx_s, rx_s))
        for (tx_s, tx_e, _), (rx_s, rx_e) in zip(got_tx, rx_intervals)
    ]
    return _fd1000_metrics(
        tx_frames, tx_sink, rx_frames, got_rx, overlaps,
        len(p0.words) + len(p1.words) + len(p2.words),
    )


async def run_fd1000_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, SpeedHostSpi, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    if CLK_NS < 19.5:
        spi = SpeedHostSpi(dut, ui, period_ns=20.0)
    p0 = load_pasm("tx750_lo8.pasm")
    p1 = load_pasm("tx750_hi7.pasm")
    p2 = load_pasm("rx250_5bit.pasm")
    tx_frames, rx_frames = _fd1000_frames()

    await spi.apply_quad(
        host.load_program(0, p0, profile=PROFILE)
        + host.load_program(1, p1, profile=PROFILE)
        + host.load_program(2, p2, profile=PROFILE)
        + host.pin_owner_writes(
            {**{i: 0 for i in range(8)}, **{8 + i: 1 for i in range(7)}},
            profile=PROFILE,
        )
    )
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)
    await ClockCycles(dut.clk, 6)

    tx_sink = Tx750Sink()
    sampling = False
    rx_intervals = []

    async def tx_sampler():
        while True:
            await RisingEdge(dut.clk)
            if sampling:
                uo = check_resolved(dut.uo_out, 0x7F, "uo_out(FD1000)")
                uio_o = check_resolved(dut.uio_out, 0xFF, "uio_out(FD1000)")
                uio_e = check_resolved(dut.uio_oe, 0xFF, "uio_oe(FD1000)")
                tx_sink.sample(uio_o, uio_e, uo)

    tx_task = cocotb.start_soon(tx_sampler())
    got_rx = []

    for txf, rxf in zip(tx_frames, rx_frames):
        w0, w1 = pack_15b_frame(txf)
        await spi.qwrite(FIFO0, w0, fixed=True)
        await spi.qwrite(FIFO1, w1, fixed=True)
        # Ensure ui[4:0] = 0 cleanly before launching via 1-bit SPI write1 (never touches ui[4:0]!)
        ui.set_bits(0x1F, 0)
        await ClockCycles(dut.clk, 2)

        rx_beats = [0] * 2 + RX5_PRE + bytes_to_5b_beats(rxf) + [0] * 18
        rx_data_off = 2 + len(RX5_PRE)

        sampling = True

        async def drive_rx_on_tx_start(beats=rx_beats, doff=rx_data_off):
            while True:
                await RisingEdge(dut.clk)
                uo = check_resolved(dut.uo_out, 0x7F, "uo_out(FD1000_SYNC)")
                uio_o = check_resolved(dut.uio_out, 0xFF, "uio_out(FD1000_SYNC)")
                if ((uio_o & 0xFF) | ((uo & 0x7F) << 8)) == 0x5555:
                    break
            rx_base = len(tx_sink.samples)
            rx_intervals.append((rx_base + doff, rx_base + doff + 48))
            for rb in beats:
                await FallingEdge(dut.clk)
                ui.set_bits(0x1F, rb)
            await FallingEdge(dut.clk)
            ui.set_bits(0x1F, 0)

        rx_task = cocotb.start_soon(drive_rx_on_tx_start())
        await spi.write1(sim.A_FSET, [1], fixed=False)
        await rx_task
        await ClockCycles(dut.clk, 12)
        sampling = False

        # Drain captured 250M RX frame (8 words = 30 bytes) lazily after TX burst finished!
        w2 = await spi.qread(FIFO2, nread=8, fixed=True)
        got_rx.append(unpack_rx5_words(w2))

    tx_task.kill()
    got_tx = tx_sink.decode_frames()
    overlaps = [
        max(0, min(tx_e, rx_e) - max(tx_s, rx_s))
        for (tx_s, tx_e, _), (rx_s, rx_e) in zip(got_tx, rx_intervals)
    ]
    return _fd1000_metrics(
        tx_frames, tx_sink, rx_frames, got_rx, overlaps,
        len(p0.words) + len(p1.words) + len(p2.words), CLOCK_MHZ,
    )


CHALLENGERS = [
    dict(id="tx750_15bit", tier="T5",
         title="750 Mbit/s 15-Bit In-Band Framed TX (100% of Output Pins)",
         run_model=run_tx750_model, run_rtl=run_tx750_rtl),
    dict(id="fd1000_20pin", tier="T5",
         title="1.000 Gbit/s Full-Duplex 20-Pin Engine (750M 15b TX + 250M 5b RX)",
         run_model=run_fd1000_model, run_rtl=run_fd1000_rtl),
]
