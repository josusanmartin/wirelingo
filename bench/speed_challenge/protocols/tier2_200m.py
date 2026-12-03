"""Tier 2 Challengers (200.0 Mbit/s):
1. mii50_tx_200m: 200.0 Mbit/s sustained host-coupled 4-bit SDR Ethernet TX
   (1518B + 64B, saturating 99.4% of the physical QSPI hostport ceiling).
2. mii50_rx_200m: 200.0 Mbit/s sustained host-coupled 4-bit SDR Ethernet RX
   (1518B + 65B odd + 64B zeros via dual-age SYNC_BYPASS, zero tag overhead).
3. rmii_fd_200m:  200.0 Mbit/s simultaneous full-duplex 100BASE-TX RMII
   (Core 0 RX + Core 1 TX + Core 2 200 ns cut-through matcher ALL AT ONCE).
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

MII_PREAMBLE = rmii.PREAMBLE  # 7x 0x55 + 0xD5
MII_MIN_GAP_NIBBLES = 28      # 112 bit times (>= 96-bit IEEE 802.3 IFG), aligns cleanly to 8-nibble words


def _asm_local(name: str):
    return asm.assemble((FW_DIR / name).read_text())


def to_nibbles(data: bytes) -> list[int]:
    """Bytes to 4-bit MII nibbles, low nibble first per byte."""
    return [(b >> s) & 0xF for b in data for s in (0, 4)]


def from_nibbles(nibs: list[int]) -> bytes:
    return bytes((nibs[i] | (nibs[i + 1] << 4)) for i in range(0, len(nibs) - 1, 2))


# --------------------------------------------------------------- mii50_tx_200m
class MiiTxSink:
    """Pins-only 4-bit SDR MII-50 Ethernet sink (uio[3:0] = TXD, uo[0] = TX_EN)."""

    def __init__(self):
        self.bursts = []
        self.cur = None
        self.cycle = 0
        self.gaps = []
        self.last_end = None

    def sample(self, uio_out: int, uio_oe: int, uo_out: int):
        en = uo_out & 1
        d = uio_out & 0xF
        if en:
            assert (uio_oe & 0xF) == 0xF, f"TXD[3:0] not driven while TX_EN=1 (oe=0x{uio_oe:02x})"
            if self.cur is None:
                if self.last_end is not None:
                    self.gaps.append(self.cycle - self.last_end)
                self.cur = []
                self.bursts.append((self.cycle, self.cur))
            self.cur.append(d)
        elif self.cur is not None:
            self.last_end = self.cycle
            self.cur = None
        self.cycle += 1

    def frames(self):
        pre = to_nibbles(MII_PREAMBLE)
        out = []
        for t, nibs in self.bursts:
            out.append((t, from_nibbles(nibs[len(pre):]), nibs[:len(pre)] == pre, len(nibs)))
        return out


def _mii50_tx_frames():
    return [rmii.make_frame(1518, seed=21), rmii.make_frame(64, seed=22, fill=0)]


def _mii50_tx_pack(frames, gap_nibbles=MII_MIN_GAP_NIBBLES):
    """Build contiguous nibble stream + Core 1 descriptor words."""
    nibs = []
    descs = []
    for idx, fr in enumerate(frames):
        wire_nibs = to_nibbles(MII_PREAMBLE + fr)
        if idx > 0:
            nibs.extend([0] * gap_nibbles)
            descs.append(gap_nibbles - 5)
        nibs.extend(wire_nibs)
        descs.append(len(wire_nibs) - 1)
    nibs.extend([0] * 16)  # idle tail
    nibs.extend([0] * (-len(nibs) % 8))
    words = [sum(nibs[i + j] << (4 * j) for j in range(8)) for i in range(0, len(nibs), 8)]
    return words, descs


def _mii50_tx_metrics(frames, sink: MiiTxSink, imem_words: int, host_words: int, host_clks: float, clock_mhz=50.0):
    got = sink.frames()
    assert len(got) == len(frames), f"expected {len(frames)} frames, got {len(got)}"
    total_wire_clks = 0
    total_bytes = 0
    for (t_start, data, pre_ok, n_nibs), exp in zip(got, frames):
        assert pre_ok, "MII-50 TX preamble/SFD damaged"
        assert data == exp, f"MII-50 TX byte mismatch ({len(data)} vs {len(exp)})"
        assert rmii.fcs_ok(data), "MII-50 TX IEEE 802.3 CRC-32 FCS failed"
        assert n_nibs == 2 * (8 + len(exp)), f"nibble count mismatch {n_nibs}"
        total_wire_clks += n_nibs
        total_bytes += len(exp)
    if len(frames) > 1:
        assert sink.gaps == [MII_MIN_GAP_NIBBLES] * (len(frames) - 1), f"unexpected IFGs: {sink.gaps}"

    span_clks = total_wire_clks + MII_MIN_GAP_NIBBLES * (len(frames) - 1)
    wire_mbps = 4.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / span_clks) * clock_mhz
    host_mbps = (host_words * 32.0 / host_clks) * clock_mhz
    return dict(
        id="mii50_tx_200m",
        tier="T2",
        title="200 Mbit/s MII-50 4-Bit Ethernet TX (QSPI-Saturated)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=4,
        direction="tx",
        mode="host_sustained",
        cores_used=2,
        imem_words=imem_words,
        pins_used="uio[3:0] (TXD[3:0]), uo[0] (TX_EN)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(span_clks / clock_mhz, 2),
        integrity_check="IEEE 802.3 CRC-32 FCS + preamble/SFD + exact IFG + unbroken TX_EN",
        notes="Core 0 out pins,4 (1 word/8 clks) + Core 1 cycle-exact TX_EN; saturates 99%+ of 200 Mbit/s QSPI ceiling",
    )


def run_mii50_tx_model():
    p_data = _asm_local("mii50_tx_data.pasm")
    p_ctrl = _asm_local("mii50_tx_ctrl.pasm")
    frames = _mii50_tx_frames()
    words, descs = _mii50_tx_pack(frames)

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)

    def apply(writes):
        for a, d in writes:
            chip.step(we=True, addr=a, wdata=d)

    apply(host.load_program(0, p_data, profile=MODEL_PROFILE))
    apply(host.load_program(1, p_ctrl, profile=MODEL_PROFILE))
    apply(host.pin_owner_writes({0: 0, 1: 0, 2: 0, 3: 0, 8: 1}, profile=MODEL_PROFILE))
    prefill = 12
    for w in words[:prefill]:
        chip.step(we=True, addr=FIFO0, wdata=w)
    for d in descs:
        chip.step(we=True, addr=FIFO1, wdata=d)
    # Start Core 0 and Core 1 in exact lockstep
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x03 | (0x03 << 8))

    rem = words[prefill:]
    port.script = port.write_fixed(FIFO0, rem, div=1, gap=4)
    sink = MiiTxSink()
    total_clks = len(rem) * 8 + 300
    t_stream_start = chip.cycle
    for _ in range(total_clks):
        uo, uio_out, uio_oe = chip.outputs()
        sink.sample(uio_out, uio_oe, uo)
        port.clock(0, 0)
    assert port.pushes == len(rem), f"pushed {port.pushes} != {len(rem)}"
    host_clks = len(rem) * 8 + 18
    return _mii50_tx_metrics(frames, sink, len(p_data.words) + len(p_ctrl.words), len(rem), host_clks)


async def run_mii50_tx_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    p_data = load_pasm("mii50_tx_data.pasm")
    p_ctrl = load_pasm("mii50_tx_ctrl.pasm")
    frames = _mii50_tx_frames()
    words, descs = _mii50_tx_pack(frames)

    await spi.apply_quad(
        host.load_program(0, p_data, profile=PROFILE)
        + host.load_program(1, p_ctrl, profile=PROFILE)
        + host.pin_owner_writes({0: 0, 1: 0, 2: 0, 3: 0, 8: 1}, profile=PROFILE)
    )
    prefill = 12
    await spi.qwrite(FIFO0, words[:prefill], fixed=True)
    await spi.qwrite(FIFO1, descs, fixed=True)

    sink = MiiTxSink()

    async def sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x01, "uo_out(TX_EN)")
            if uo & 1:
                uio_o = check_resolved(dut.uio_out, 0x0F, "uio_out(TXD)")
                uio_e = check_resolved(dut.uio_oe, 0x0F, "uio_oe(TXD)")
            else:
                uio_o, uio_e = 0, 0
            sink.sample(uio_o, uio_e, uo)

    task = cocotb.start_soon(sampler())
    # Start Core 0 + Core 1 via quad write (only 18 clks!) then immediately stream rest of frame
    await spi.qwrite(sim.A_CTRL, [0x03 | (0x03 << 8)], fixed=False)
    rem = words[prefill:]
    t0 = cocotb.utils.get_sim_time(unit="ns")
    await spi.qwrite(FIFO0, rem, fixed=True)
    t1 = cocotb.utils.get_sim_time(unit="ns")
    await ClockCycles(dut.clk, 200)
    task.kill()
    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    return _mii50_tx_metrics(
        frames, sink, len(p_data.words) + len(p_ctrl.words), len(rem), host_clks, CLOCK_MHZ
    )


# --------------------------------------------------------------- mii50_rx_200m
class MiiPhyRx:
    """4-bit SDR MII-50 Ethernet PHY RX generator: (nibble, dv) per clock."""

    def __init__(self):
        self.pins = []

    def idle(self, n):
        self.pins += [(0, 0)] * n

    def frame(self, data: bytes, lead: int = 4):
        self.pins += [(0, 1)] * lead
        for nib in to_nibbles(MII_PREAMBLE + data):
            self.pins.append((nib, 1))

    def at(self, cycle: int):
        return self.pins[cycle] if cycle < len(self.pins) else (0, 0)


def _make_beef_payload_frame(size: int, seed: int) -> bytes:
    """Build a valid IEEE 802.3 Ethernet frame whose payload words collide with 0xBEEFxxxx & 0xA55A0001."""
    raw = bytearray(rmii.make_frame(size, seed=seed))
    body = bytearray(raw[:-4])
    # Embed 0xBEEF in upper 16 bits of word 0 (bytes 2..3), middle word, and last full payload word,
    # plus 0xA55A0001 in word 4, then recompute valid IEEE 802.3 CRC-32 FCS!
    body[2:4] = b"\xEF\xBE"
    mid = ((len(body) // 2) // 4) * 4
    if mid + 4 <= len(body):
        body[mid:mid + 4] = b"\x34\x12\xEF\xBE"
    if len(body) >= 20:
        body[16:20] = (0xA55A0001).to_bytes(4, "little")
    last_w = ((len(body) - 4) // 4) * 4
    if last_w >= 4 and last_w + 4 <= len(body):
        body[last_w:last_w + 4] = b"\xFE\xCA\xEF\xBE"
    return rmii.with_fcs(bytes(body))


def _mii50_rx_frames():
    # Cover N%4 == 2 (1518B), N%4 == 1 (65B odd), N%4 == 0 (64B all-zero), N%4 == 3 (67B),
    # PLUS 4 valid-FCS frames containing 0xBEEFxxxx & 0xA55A0001 payload words at every N%4 phase!
    return [
        rmii.make_frame(1518, seed=31),
        rmii.make_frame(65, seed=32),
        rmii.make_frame(64, seed=33, fill=0),
        rmii.make_frame(67, seed=34),
        _make_beef_payload_frame(1518, seed=35),
        _make_beef_payload_frame(65, seed=36),
        _make_beef_payload_frame(64, seed=37),
        _make_beef_payload_frame(67, seed=38),
    ]


def _decode_mii50_rx_frames(frame_word_lists: list[list[int]], lengths: list[int]) -> list[bytes]:
    """Verify exact START/TRAILER positions and unpack exact byte lengths from Core 1."""
    START = 0xA55A0001
    assert len(frame_word_lists) == len(lengths), (len(frame_word_lists), len(lengths))
    recs = []
    for fidx, (words, nbytes) in enumerate(zip(frame_word_lists, lengths)):
        nwords = (nbytes + 3) // 4
        assert len(words) == nwords + 2, f"frame {fidx}: got {len(words)} words, expected {nwords + 2}"
        assert words[0] == START, f"frame {fidx}: bad start marker 0x{words[0]:08X}"
        trailer = words[-1]
        assert (trailer >> 16) == 0xBEEF, f"bad trailer 0x{trailer:08X} at frame {fidx}"
        assert (trailer & 0xFFFF) == 0, f"non-zero RX flags 0x{trailer & 0xFFFF:04X}"
        raw = b"".join(w.to_bytes(4, "little") for w in words[1:-1])
        recs.append(raw[:nbytes])
    return recs


def _mii50_rx_metrics(frames, got_frames, ovf_flag, imem_words, host_elapsed_clks, clock_mhz=50.0):
    assert ovf_flag == 0, f"MII-50 RX overflow flag set: {ovf_flag}"
    assert got_frames == frames, f"MII-50 RX mismatch: {[len(f) for f in got_frames]} vs {[len(f) for f in frames]}"
    assert all(rmii.fcs_ok(f) for f in got_frames), "MII-50 RX FCS failed"
    total_bytes = sum(len(f) for f in frames)
    gap_clks = 36
    total_wire_clks = sum(2 * (8 + len(f)) for f in frames) + gap_clks * (len(frames) - 1)
    wire_mbps = 4.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / total_wire_clks) * clock_mhz
    # Actual measured sustained host goodput across elapsed host QSPI transaction clocks
    host_mbps = (total_bytes * 8.0 / max(1.0, host_elapsed_clks)) * clock_mhz
    quad_data_phase_mbps = (32.0 / 8.0) * clock_mhz
    return dict(
        id="mii50_rx_200m",
        tier="T2",
        title="200 Mbit/s MII-50 4-Bit Ethernet RX (SYNC_BYPASS, All Phases + 0xBEEF Payload Regression)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=4,
        direction="rx",
        mode="host_sustained",
        cores_used=2,
        imem_words=imem_words,
        pins_used="uio[7:0] (RXD[3:0] doubled), ui[0] (RX_DV), uo[0] (IRQ)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(total_wire_clks / clock_mhz, 2),
        integrity_check="IEEE 802.3 CRC-32 FCS across N%4=0,1,2,3 incl. zeros + 4x 0xBEEF/0xA55A payload frames + zero F_OVF",
        notes="Out-of-band IRQ pulse-width framing + Core 1 exact length (tested 8-frame batch / 36-clk IFG; 8-deep len FIFO drained post-batch)",
        extra={"quad_data_phase_mbps": round(quad_data_phase_mbps, 2), "host_elapsed_clks": round(host_elapsed_clks, 1)},
    )


def run_mii50_rx_model():
    p_data = _asm_local("mii50_rx_data.pasm")
    p_len = _asm_local("mii50_rx_len.pasm")
    frames = _mii50_rx_frames()

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)

    def apply(writes):
        for a, d in writes:
            chip.step(we=True, addr=a, wdata=d)

    apply(host.load_program(0, p_data, profile=MODEL_PROFILE))
    apply(host.load_program(1, p_len, profile=MODEL_PROFILE))
    apply(host.pin_owner_writes({8: 0}, profile=MODEL_PROFILE))
    chip.step(we=True, addr=sim.A_SYNCBYP, wdata=0xF0)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x03 | (0x03 << 8))
    chip.step()
    chip.step()

    phy = MiiPhyRx()
    phy.idle(40)
    for idx, f in enumerate(frames):
        if idx > 0:
            phy.idle(36)
        phy.frame(f, lead=4)
    phy.idle(120)

    # Host tracks out-of-band IRQ (uo[0]) pulse width T_irq_hi = 8*nw + {7,8,9} -> exact
    # word count (1 + nw + 1) per frame with ZERO payload-word sentinel inspection and
    # ZERO FIFO1 pause between frames! Core 1's FIFO1 provides exact byte length N.
    frame_word_lists: list[list[int]] = []
    host_t = [None, None]
    clk_box = [0]
    irq_state = {"prev": 0, "rise": 0, "done_widths": []}

    def host_rx_script():
        for fidx in range(len(frames)):
            while not (chip.outputs()[0] & 1):
                yield (1, ())
            if host_t[0] is None:
                host_t[0] = clk_box[0]
            # Wait 4 clocks after SFD IRQ rise (START_MARKER already in RXF0; header takes 20 clks -> w0 buffered)
            for _ in range(4):
                yield (1, ())
            rx_start = len(port.rx)
            port.a_hold, port.m_hold = FIFO0, (1, 0)
            yield (0, ())
            yield from port._rises(8, 1)
            yield from port._rises(4, 1, ("a",))
            yield from port._rises(8, 1, ("l",))
            words_read = 0
            target_words = None
            while True:
                if target_words is None and len(irq_state["done_widths"]) > fidx:
                    nw = (irq_state["done_widths"][fidx] - 4) // 8
                    target_words = 1 + nw + 1
                words_read += 1
                if target_words is not None and words_read >= target_words:
                    yield from port._rises(8, 1, ("s",))
                    break
                yield from port._rises(8, 1, ("s", "l"))
            yield (0, ())
            for _ in range(4):
                yield (1, ())
            host_t[1] = clk_box[0]
            frame_word_lists.append([w for _, w in port.rx[rx_start:]])

        # Drain exact byte lengths from Core 1's FIFO1 via QSPI (included in elapsed host time!)
        len_start = len(port.rx)
        yield from port.read_fixed(FIFO1, len(frames), div=1, gap=4)
        host_t[1] = clk_box[0]
        irq_state["lengths"] = [w for _, w in port.rx[len_start:]]

    port.script = host_rx_script()
    for t in range(len(phy.pins) + 300):
        clk_box[0] = t
        nib, dv = phy.at(t)
        irq_now = chip.outputs()[0] & 1
        if irq_now and not irq_state["prev"]:
            irq_state["rise"] = t
        elif not irq_now and irq_state["prev"]:
            irq_state["done_widths"].append(t - irq_state["rise"])
        irq_state["prev"] = irq_now
        port.clock(dv & 1, nib | (nib << 4))
        if port.script is None and t >= len(phy.pins):
            break

    assert port.script is None, f"host_rx_script did not finish ({len(frame_word_lists)}/{len(frames)} frames)"
    lengths = irq_state["lengths"]
    got_frames = _decode_mii50_rx_frames(frame_word_lists, lengths)
    ovf = chip.flags & 1
    host_elapsed = float((host_t[1] or 1) - (host_t[0] or 0))
    return _mii50_rx_metrics(frames, got_frames, ovf, len(p_data.words) + len(p_len.words), host_elapsed)


async def run_mii50_rx_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
    from cocotb.utils import get_sim_time
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0xFF, ext_val=0, quad=True)
    p_data = load_pasm("mii50_rx_data.pasm")
    p_len = load_pasm("mii50_rx_len.pasm")
    frames = _mii50_rx_frames()

    await spi.apply_quad(
        host.load_program(0, p_data, profile=PROFILE)
        + host.load_program(1, p_len, profile=PROFILE)
        + host.pin_owner_writes({8: 0}, profile=PROFILE)
    )
    await spi.write1(sim.A_SYNCBYP, [0xF0])
    await spi.write1(sim.A_CTRL, [0x03 | (0x03 << 8)])

    phy = MiiPhyRx()
    phy.idle(40)
    for idx, f in enumerate(frames):
        if idx > 0:
            phy.idle(36)
        phy.frame(f, lead=4)
    phy.idle(120)

    async def drive_phy():
        for nib, dv in phy.pins:
            await FallingEdge(dut.clk)
            dut.ext_val.value = nib | (nib << 4)
            ui.set_bit(0, dv)
        await FallingEdge(dut.clk)
        dut.ext_val.value = 0
        ui.set_bit(0, 0)

    # Track out-of-band IRQ (uo[0]) pulse width on clock rising edges (exact T_irq_hi = 8*nw + {7,8,9})
    irq_done_widths: list[int] = []

    async def watch_irq():
        prev = 0
        rise_clk = 0
        cyc = 0
        while True:
            await RisingEdge(dut.clk)
            cyc += 1
            cur = check_resolved(dut.uo_out, 0x01, "uo_out(IRQ)") & 1
            if cur and not prev:
                rise_clk = cyc
            elif not cur and prev:
                irq_done_widths.append(cyc - rise_clk)
            prev = cur

    async def read_one_frame_by_irq_width(fidx: int) -> list[int]:
        await ClockCycles(dut.clk, 4)
        ui.set_bit(spi.CS, 0)
        await spi._wait(spi.cs_setup)

        async def sck_nib(nib: int, sample_quad: bool = False) -> int:
            ui.set_bits(0x3C, (nib & 0xF) << spi.IO_SHIFT)
            await spi._wait(spi.lo)
            r = 0
            if sample_quad:
                uo = check_resolved(dut.uo_out, 0xF0, "uo_out(QSPI_IO)")
                r = (uo >> 4) & 0xF
            ui.set_bit(spi.SCK, 1)
            await spi._wait(spi.hi)
            ui.set_bit(spi.SCK, 0)
            return r

        for i in range(7, -1, -1):
            await sck_nib(((0x4B >> i) & 1) << 3)
        for i in range(3, -1, -1):
            await sck_nib(FIFO0 >> (4 * i))
        for _ in range(8):
            await sck_nib(0)

        words = []
        target_words = None
        while True:
            w = 0
            for _ in range(8):
                w = (w << 4) | await sck_nib(0, sample_quad=True)
            words.append(w)
            if target_words is None and len(irq_done_widths) > fidx:
                nw = (irq_done_widths[fidx] - 4) // 8
                target_words = 1 + nw + 1
            if target_words is not None and len(words) >= target_words:
                break
        await spi._wait(spi.cs_hold)
        ui.set_bit(spi.CS, 1)
        await spi._wait(spi.cs_gap)
        return words

    irq_task = cocotb.start_soon(watch_irq())
    phy_task = cocotb.start_soon(drive_phy())
    frame_word_lists: list[list[int]] = []
    host_t0 = None
    for fidx in range(len(frames)):
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x01, "uo_out(IRQ)")
            if uo & 1:
                break
        if host_t0 is None:
            host_t0 = get_sim_time(unit="ns")
        frame_word_lists.append(await read_one_frame_by_irq_width(fidx))

    await phy_task
    await ClockCycles(dut.clk, 10)
    lengths = await spi.qread(FIFO1, nread=len(frames), fixed=True)
    host_t1 = get_sim_time(unit="ns")
    irq_task.kill()
    ovf = (await spi.qread(sim.A_FSET, nread=1))[0] & 1
    got_frames = _decode_mii50_rx_frames(frame_word_lists, lengths)
    host_elapsed_clks = max(1.0, (host_t1 - host_t0) / CLK_NS)
    return _mii50_rx_metrics(frames, got_frames, ovf, len(p_data.words) + len(p_len.words), host_elapsed_clks, CLOCK_MHZ)


# --------------------------------------------------------------- rmii_fd_200m
def _rmii_fd_frames():
    rx_frames = [
        rmii.make_frame(128, seed=41, ethertype=0x88B5),
        rmii.make_frame(128, seed=42, ethertype=0x88B5),
    ]
    # Patch match field (bytes 14..15) in rx_frames so frame 0 hits (>=1000) and frame 1 misses (<1000)
    def make_matchable(size, val, seed):
        head = bytes.fromhex("ffffffffffff020000c0ffee") + (0x88B5).to_bytes(2, "big")
        body = head + val.to_bytes(2, "little") + bytes(((seed * 29 + i * 7) & 255) for i in range(size - 20))
        return rmii.with_fcs(body)

    rx_frames = [make_matchable(128, 2500, 41), make_matchable(128, 500, 42)]
    tx_frames = [rmii.make_frame(64, seed=43)]
    return rx_frames, tx_frames


def _rmii_fd_metrics(
    rx_frames, tx_frames, recs, rest, tx_bursts, ovf, hit_rises, hit_marks, match_log,
    imem_words, rx_spans, host_clks, clock_mhz=50.0,
):
    assert ovf == 0, f"Full-duplex RMII RX overflow flag set: {ovf}"
    assert rest == [], f"trailing RX dibits: {len(rest)}"
    assert [r.data for r in recs] == rx_frames, "Full-duplex RMII RX mismatch"
    assert all(r.good and r.flags == 0 for r in recs), "Full-duplex RMII RX bad record"
    assert len(tx_bursts) == len(tx_frames), f"expected {len(tx_frames)} TX frames, got {len(tx_bursts)}"
    tx_spans = []
    for (t_s, data, pre_ok, n_d), exp in zip(tx_bursts, tx_frames):
        assert pre_ok and data == exp and rmii.fcs_ok(data)
        tx_spans.append((t_s, t_s + n_d))
    assert hit_rises == [m + 10 for m, h in hit_marks if h], (hit_rises, hit_marks)
    assert match_log == [2500], f"match log {match_log}"

    # Verify true temporal overlap: TX burst MUST overlap active RX reception on the wire!
    overlap_clks = sum(
        max(0, min(re, te) - max(rs, ts))
        for (rs, re) in rx_spans
        for (ts, te) in tx_spans
    )
    assert overlap_clks >= 150, (
        f"RMII full-duplex requires simultaneous TX+RX overlap >=150 clks, got {overlap_clks} "
        f"(rx_spans={rx_spans}, tx_spans={tx_spans})"
    )

    rx_bytes = sum(len(f) for f in rx_frames)
    tx_bytes = sum(len(f) for f in tx_frames)
    total_bytes = rx_bytes + tx_bytes
    rx_clks = sum(4 * (8 + len(f)) for f in rx_frames) + rmii.MIN_GAP * (len(rx_frames) - 1)
    # Simultaneous aggregate wire rate: 100 Mbit/s TX + 100 Mbit/s RX = 200.0 Mbit/s
    wire_mbps = 4.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / rx_clks) * clock_mhz
    host_mbps = (total_bytes * 8.0 / max(1.0, host_clks)) * clock_mhz
    return dict(
        id="rmii_fd_200m",
        tier="T2",
        title="200 Mbit/s Full-Duplex 100BASE-TX RMII (TX + RX + 200ns Match)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=4,
        direction="full_duplex",
        mode="hybrid",
        cores_used=3,
        imem_words=imem_words,
        pins_used="uio[4:0] (RXD/CRS), uo[2:0] (TXD/TX_EN), uo[3] (HIT)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(rx_frames) + len(tx_frames),
        duration_us=round(rx_clks / clock_mhz, 2),
        integrity_check="Dual IEEE 802.3 CRC-32 FCS (TX+RX) + 10-clk HW cut-through match + overlap assert + zero F_OVF",
        notes=f"All 3 cores concurrent ({overlap_clks} clks exact TX/RX overlap): C0 100M RX + C1 100M TX + C2 200ns match",
        extra={"simultaneous_overlap_clks": overlap_clks},
    )


def run_rmii_fd_model():
    p_rx = rmii.firmware("rmii_rx.pasm")
    p_tx = rmii.firmware("rmii_tx.pasm")
    p_m = rmii.firmware("rmii_match.pasm")
    rx_frames, tx_frames = _rmii_fd_frames()
    tx_w = rmii.tx_words(rmii.tx_samples(tx_frames, lead=0, tail=2))

    chip = sim.Chip(bank_words=256, ncores=3, nbanks=3, fifo_depth=8)
    port = rmii.QuadPort(chip)

    def apply(writes):
        for a, d in writes:
            chip.step(we=True, addr=a, wdata=d)

    apply(host.load_program(0, p_rx, profile=MODEL_PROFILE))
    apply(host.load_program(1, p_tx, profile=MODEL_PROFILE))
    apply(host.load_program(2, p_m, profile=MODEL_PROFILE))
    apply(host.pin_owner_writes({8: 1, 9: 1, 10: 1, 11: 2, 31: 0}, profile=MODEL_PROFILE))
    chip.step(we=True, addr=sim.A_SYNCBYP, wdata=rmii.SYNC_BYPASS)
    # Pre-stage Core 2 match threshold (1000) and 16 words in Core 1 TXF (full FJOIN_TX cushion!)
    chip.step(we=True, addr=FIFO2, wdata=1000)
    prefill = 16
    for w in tx_w[:prefill]:
        chip.step(we=True, addr=FIFO1, wdata=w)
    chip.step(we=True, addr=sim.A_CTRL, wdata=0x07 | (0x07 << 8))
    chip.step()
    chip.step()

    phy = rmii.PhyRx()
    phy.idle(90)
    marks = []
    rx_spans = []
    for idx, f in enumerate(rx_frames):
        if idx > 0:
            phy.idle(rmii.MIN_GAP)
        r_start = len(phy.pins)
        marks.append((r_start + 4 + 32 + 4 * 16 - 1, idx == 0))
        phy.frame(f)
        rx_spans.append((r_start, len(phy.pins)))

    # Host schedule: TX has 16-word FJOIN_TX cushion (160 clks). At t=70 (7 slots free),
    # one single 13-word WRITE_FIXED delivers all remaining words of the 64B Ethernet frame
    # while RX starts at t=90 (SFD t=126 -> RXF0 reaches <=6 < 8 before READ_FIXED begins!),
    # giving 164+ clocks of simultaneous 100M TX + 100M RX + 100M cut-through match!
    rem_tx = tx_w[prefill:]
    assert len(rem_tx) == 13, len(rem_tx)

    def fd_host():
        for _ in range(70):
            yield (1, ())
        yield from port.write_fixed(FIFO1, rem_tx, div=1, gap=4)
        while True:
            yield from port.read_fixed(FIFO0, 64, div=1, gap=4)

    port.script = fd_host()
    tx_sink = rmii.PhyTx()
    rises, prev_hit = [], 0
    for t in range(len(phy.pins) + 200):
        uo, _, _ = chip.outputs()
        tx_sink.sample(uo)
        rxd, crs = phy.at(t)
        port.clock(0, rmii.rx_pads(rxd, crs))
        uo_after, _, _ = chip.outputs()
        hit = (uo_after >> (rmii.HIT_PIN - 8)) & 1
        if hit and not prev_hit:
            rises.append(t)
        prev_hit = hit

    recs, rest = rmii.parse_rx([w for _, w in port.rx])
    ovf = chip.flags & rmii.OVF_FLAG_BIT
    match_log = list(chip.cores[2].rxf)
    host_clks = len(phy.pins) + 200 - 70
    return _rmii_fd_metrics(
        rx_frames, tx_frames, recs, rest, tx_sink.frames(), ovf, rises, marks, match_log,
        len(p_rx.words) + len(p_tx.words) + len(p_m.words), rx_spans, host_clks,
    )


async def run_rmii_fd_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0x1F, ext_val=0, quad=True)
    p_rx = load_pasm("rmii_rx.pasm", main_repo=True)
    p_tx = load_pasm("rmii_tx.pasm", main_repo=True)
    p_m = load_pasm("rmii_match.pasm", main_repo=True)
    rx_frames, tx_frames = _rmii_fd_frames()
    tx_w = rmii.tx_words(rmii.tx_samples(tx_frames, lead=0, tail=2))

    await spi.apply_quad(
        host.load_program(0, p_rx, profile=PROFILE)
        + host.load_program(1, p_tx, profile=PROFILE)
        + host.load_program(2, p_m, profile=PROFILE)
        + host.pin_owner_writes({8: 1, 9: 1, 10: 1, 11: 2, 31: 0}, profile=PROFILE)
    )
    await spi.write1(sim.A_SYNCBYP, [rmii.SYNC_BYPASS])
    await spi.write1(FIFO2, [1000])
    prefill = 16
    await spi.qwrite(FIFO1, tx_w[:prefill], fixed=True)
    await spi.qwrite(sim.A_CTRL, [0x07 | (0x07 << 8)], fixed=False)

    phy = rmii.PhyRx()
    phy.idle(90)
    marks = []
    rx_spans = []
    for idx, f in enumerate(rx_frames):
        if idx > 0:
            phy.idle(rmii.MIN_GAP)
        r_start = len(phy.pins)
        marks.append((r_start + 4 + 32 + 4 * 16 - 1, idx == 0))
        phy.frame(f)
        rx_spans.append((r_start, len(phy.pins)))

    tx_sink = rmii.PhyTx()
    rises, prev_hit = [], 0

    async def tx_sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x0F, "uo_out(RMII_FD)")
            tx_sink.sample(uo & 0x7F)

    async def drive_rx_and_watch_hit():
        nonlocal prev_hit
        for i, (rxd, crs) in enumerate(phy.pins):
            await FallingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 1 << (rmii.HIT_PIN - 8), "uo_out(HIT)")
            v = (uo >> (rmii.HIT_PIN - 8)) & 1
            if v and not prev_hit:
                rises.append(i - 1)
            prev_hit = v
            dut.ext_val.value = rmii.rx_pads(rxd, crs)
        await FallingEdge(dut.clk)
        dut.ext_val.value = 0

    tx_task = cocotb.start_soon(tx_sampler())
    rx_task = cocotb.start_soon(drive_rx_and_watch_hit())

    got_rx = []
    rem_tx = tx_w[prefill:]
    await ClockCycles(dut.clk, 70)
    t0 = cocotb.utils.get_sim_time(unit="ns")
    await spi.qwrite(FIFO1, rem_tx, fixed=True)
    while not rx_task.done():
        got_rx.extend(await spi.qread(FIFO0, nread=64, fixed=True))
    got_rx.extend(await spi.qread(FIFO0, nread=32, fixed=True))
    t1 = cocotb.utils.get_sim_time(unit="ns")
    await ClockCycles(dut.clk, 40)
    tx_task.kill()

    recs, rest = rmii.parse_rx(got_rx)
    ovf = (await spi.qread(sim.A_FSET, nread=1))[0] & rmii.OVF_FLAG_BIT
    match_log = await spi.qread(FIFO2, nread=1, fixed=True)
    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    return _rmii_fd_metrics(
        rx_frames, tx_frames, recs, rest, tx_sink.frames(), ovf, rises, marks, match_log,
        len(p_rx.words) + len(p_tx.words) + len(p_m.words), rx_spans, host_clks, CLOCK_MHZ,
    )


CHALLENGERS = [
    dict(id="mii50_tx_200m", tier="T2", title="200 Mbit/s MII-50 4-Bit Ethernet TX (QSPI-Saturated)",
         run_model=run_mii50_tx_model, run_rtl=run_mii50_tx_rtl),
    dict(id="mii50_rx_200m", tier="T2", title="200 Mbit/s MII-50 4-Bit Ethernet RX (SYNC_BYPASS)",
         run_model=run_mii50_rx_model, run_rtl=run_mii50_rx_rtl),
    dict(id="rmii_fd_200m", tier="T2", title="200 Mbit/s Full-Duplex 100BASE-TX RMII (TX+RX+Match)",
         run_model=run_rmii_fd_model, run_rtl=run_rmii_fd_rtl),
]
