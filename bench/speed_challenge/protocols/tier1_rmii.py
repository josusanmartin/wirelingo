"""Tier 1 Baseline Challengers: 100 Mbit/s RMII Ethernet (frozen firmware/*.pasm).

Wraps the existing rmii_tx.pasm, rmii_rx.pasm, and rmii_match.pasm in the
hash-locked speed challenge harness with independent pins-only decoding,
IEEE 802.3 CRC-32 FCS verification, and zero-X/Z checking for Gate 1/2/3.
"""
import pathlib

from pe import host, rmii, sim
from pe.profile import Profile

MODEL_PROFILE = Profile("ttihp27a", ncores=3, nbanks=3, bank_words=256, fifo_depth=8)
FIFO0 = sim.core_reg(0, sim.C_FIFO)
FIFO1 = sim.core_reg(1, sim.C_FIFO)


# ----------------------------------------------------------------- rmii_tx_100m
def _rmii_tx_frames():
    return [rmii.make_frame(1518, seed=9), rmii.make_frame(64, seed=10, fill=0)]


def _rmii_tx_metrics(frames, bursts, prog_words, host_words, host_clks, clock_mhz=50.0):
    assert len(bursts) == len(frames), f"expected {len(frames)} frames, got {len(bursts)}"
    total_wire_clks = 0
    total_bytes = 0
    for (t_start, data, pre_ok, n_dibits), expected in zip(bursts, frames):
        assert pre_ok, "RMII TX preamble/SFD damaged"
        assert data == expected, f"RMII TX byte mismatch ({len(data)} vs {len(expected)})"
        assert rmii.fcs_ok(data), "RMII TX IEEE 802.3 CRC-32 FCS failed"
        assert n_dibits == 4 * (8 + len(expected)), f"dibit count mismatch {n_dibits}"
        total_wire_clks += n_dibits
        total_bytes += len(expected)

    # Wire rate during active TX_EN: 2 bits/clk * clock_mhz
    wire_mbps = 2.0 * clock_mhz
    # Payload rate (excluding 8-byte preamble/SFD and 48-clk IFG):
    span_clks = total_wire_clks + rmii.MIN_GAP * (len(frames) - 1)
    payload_mbps = (total_bytes * 8.0 / span_clks) * clock_mhz
    # Sustained host QSPI streaming rate (32 bits/word across actual transfer clocks):
    host_mbps = (host_words * 32.0 / host_clks) * clock_mhz
    duration_us = span_clks / clock_mhz
    return dict(
        id="rmii_tx_100m",
        tier="T1",
        title="100BASE-TX RMII Ethernet TX (1518B+64B)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=2,
        direction="tx",
        mode="host_sustained",
        cores_used=1,
        imem_words=prog_words,
        pins_used="uo[2:0] (TXD0, TXD1, TX_EN)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(duration_us, 2),
        integrity_check="IEEE 802.3 CRC-32 FCS + preamble/SFD + unbroken TX_EN",
        notes="1-instr out pins,3 (30b autopull, FJOIN_TX=16w); 9w QSPI WRITE_FIXED bursts @ 10 clk/w (160 Mbit/s host)",
    )


def run_rmii_tx_model():
    prog = rmii.firmware("rmii_tx.pasm")
    frames = _rmii_tx_frames()
    w = rmii.tx_words(rmii.tx_samples(frames, gap=rmii.MIN_GAP, lead=0, tail=20))
    b = rmii.Bench(fifo_depth=8, profile=MODEL_PROFILE)
    b.load_tx(prog=prog, core=1)
    b.start(2)

    def feed():
        ramp = 40
        yield from b.port.write_fixed(FIFO1, w[:ramp], div=1, gap=4)
        for i in range(ramp, len(w), 9):
            yield from b.port.write_fixed(FIFO1, w[i:i + 9], div=1, gap=4)

    b.port.script = feed()
    t_start = b.chip.cycle
    b.run(len(w) * 10 + 400)
    host_clks = len(w) * 10  # exact paced 10 clk/word schedule
    assert b.port.pushes == len(w), f"pushed {b.port.pushes} != {len(w)}"
    return _rmii_tx_metrics(frames, b.phy_tx.frames(), len(prog.words), len(w), host_clks)


async def run_rmii_tx_rtl(dut):
    import cocotb
    from cocotb.triggers import ClockCycles, RisingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0, ext_val=0, quad=True)
    prog = load_pasm("rmii_tx.pasm", main_repo=True)
    await spi.apply_quad(
        host.load_program(1, prog, profile=PROFILE)
        + host.pin_owner_writes({rmii.TX_PINS + i: 1 for i in range(3)}, profile=PROFILE)
    )
    await spi.write1(sim.A_CTRL, [2 | (2 << 8)])
    frames = _rmii_tx_frames()
    w = rmii.tx_words(rmii.tx_samples(frames, gap=rmii.MIN_GAP, lead=0, tail=20))
    sink = rmii.PhyTx()

    async def sampler():
        while True:
            await RisingEdge(dut.clk)
            uo = check_resolved(dut.uo_out, 0x07, "uo_out(RMII_TX)")
            sink.sample(uo & 0x7F)

    task = cocotb.start_soon(sampler())
    t0 = cocotb.utils.get_sim_time(unit="ns")
    ramp = 40
    await spi.qwrite(FIFO1, w[:ramp], fixed=True)
    for i in range(ramp, len(w), 9):
        await spi.qwrite(FIFO1, w[i:i + 9], fixed=True)
    t1 = cocotb.utils.get_sim_time(unit="ns")
    await ClockCycles(dut.clk, 300)
    task.kill()
    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    return _rmii_tx_metrics(frames, sink.frames(), len(prog.words), len(w), host_clks, CLOCK_MHZ)


# ----------------------------------------------------------------- rmii_rx_100m
def _rmii_rx_frames():
    return [rmii.make_frame(1518, seed=5), rmii.make_frame(64, seed=6, fill=0)]


def _rmii_rx_metrics(frames, recs, rest, ovf_flag, prog_words, pin_clks, host_clks, clock_mhz=50.0):
    assert ovf_flag == 0, f"RMII RX overflow flag set: {ovf_flag}"
    assert rest == [], f"trailing dibits left: {len(rest)}"
    assert [r.data for r in recs] == frames, f"RMII RX mismatch: {[len(r.data) for r in recs]}"
    assert all(r.good and r.flags == 0 for r in recs), [(r.good, r.flags, r.count_ok) for r in recs]
    total_bytes = sum(len(f) for f in frames)
    total_wire_clks = sum(4 * (8 + len(f)) for f in frames) + rmii.MIN_GAP * (len(frames) - 1)
    wire_mbps = 2.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / total_wire_clks) * clock_mhz
    # Measured elapsed host QSPI delivery goodput (verified payload bits over elapsed host drain clocks)
    host_mbps = (total_bytes * 8.0 / max(1.0, host_clks)) * clock_mhz
    duration_us = total_wire_clks / clock_mhz
    return dict(
        id="rmii_rx_100m",
        tier="T1",
        title="100BASE-TX RMII Ethernet RX (1518B+64B, SYNC_BYPASS)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=round(host_mbps, 2),
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=2,
        direction="rx",
        mode="host_sustained",
        cores_used=1,
        imem_words=prog_words,
        pins_used="uio[4:0] (RXD0/1 doubled + CRS_DV), V7",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=round(clock_mhz, 3),
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(duration_us, 2),
        integrity_check="IEEE 802.3 CRC-32 FCS + CRS_DV toggle + zero F_OVF + word-count trailer",
        notes="Dual-age SYNC_BYPASS=0x0C captures 2 dibits/instr; live QSPI drain sustains 1518B+64B@MIN_GAP",
    )


def run_rmii_rx_model():
    prog = rmii.firmware("rmii_rx.pasm")
    frames = _rmii_rx_frames()
    b = rmii.Bench(fifo_depth=8, profile=MODEL_PROFILE)
    b.load_rx(prog=prog, core=0)
    b.start(1)
    b.phy_rx.idle(100)
    b.phy_rx.frame(frames[0], toggle=2)
    b.phy_rx.idle(rmii.MIN_GAP)
    b.phy_rx.frame(frames[1])
    b.port.script = rmii.drain(b.port, core=0, burst=256, div=1, gap=4)
    t0 = b.chip.cycle
    b.run_all(tail=200)
    host_clks = max(1, b.chip.cycle - t0)
    recs, rest = rmii.parse_rx(b.words())
    ovf = b.flags() & rmii.OVF_FLAG_BIT
    return _rmii_rx_metrics(frames, recs, rest, ovf, len(prog.words), len(b.phy_rx.pins), host_clks)


async def run_rmii_rx_rtl(dut):
    import cocotb
    from cocotb.triggers import FallingEdge
    from rtl_helpers import CLK_NS, CLOCK_MHZ, PROFILE, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0x1F, ext_val=0, quad=True)
    prog = load_pasm("rmii_rx.pasm", main_repo=True)
    await spi.apply_quad(host.load_program(0, prog, profile=PROFILE))
    await spi.write1(sim.A_SYNCBYP, [rmii.SYNC_BYPASS])
    await spi.write1(sim.A_CTRL, [1 | (1 << 8)])

    frames = _rmii_rx_frames()
    p = rmii.PhyRx()
    p.idle(100)
    p.frame(frames[0], toggle=2)
    p.idle(rmii.MIN_GAP)
    p.frame(frames[1])

    async def phy():
        for rxd, crs in p.pins:
            await FallingEdge(dut.clk)
            dut.ext_val.value = rmii.rx_pads(rxd, crs)
        await FallingEdge(dut.clk)
        dut.ext_val.value = 0

    got = []
    nwords = (len(p.pins) + 200) // 8
    t0 = cocotb.utils.get_sim_time(unit="ns")
    phy_task = cocotb.start_soon(phy())
    while len(got) < nwords:
        got.extend(await spi.qread(FIFO0, nread=min(256, nwords - len(got)), fixed=True))
    await phy_task
    t1 = cocotb.utils.get_sim_time(unit="ns")
    host_clks = max(1.0, (t1 - t0) / CLK_NS)
    recs, rest = rmii.parse_rx(got)
    ovf = (await spi.qread(sim.A_FSET, nread=1))[0] & rmii.OVF_FLAG_BIT
    return _rmii_rx_metrics(frames, recs, rest, ovf, len(prog.words), len(p.pins), host_clks, CLOCK_MHZ)


# -------------------------------------------------------------- rmii_match_100m
def _rmii_match_frames():
    def frame(v):
        head = bytes.fromhex("ffffffffffff020000c0ffee") + (0x88B5).to_bytes(2, "big")
        return rmii.with_fcs(head + v.to_bytes(2, "little") + bytes(range(44)))
    vals = (2000, 999, 3000)
    return vals, [frame(v) for v in vals]


def _rmii_match_metrics(vals, frames, rises, marks, logged, prog_words, clock_mhz=50.0):
    expected_rises = [m + 10 for m, hit in marks if hit]
    assert rises == expected_rises, f"RMII match rises {rises} != {expected_rises}"
    expected_log = [v for v in vals if v >= 1000]
    assert logged == expected_log, f"RMII match log {logged} != {expected_log}"
    total_bytes = sum(len(f) for f in frames)
    span_clks = sum(4 * (8 + len(f)) for f in frames) + rmii.MIN_GAP * (len(frames) - 1)
    wire_mbps = 2.0 * clock_mhz
    payload_mbps = (total_bytes * 8.0 / span_clks) * clock_mhz
    return dict(
        id="rmii_match_100m",
        tier="T1",
        title="100BASE-TX RMII Cut-Through Matcher (200 ns latency)",
        wire_mbps=round(wire_mbps, 2),
        payload_mbps=round(payload_mbps, 2),
        sustained_host_mbps=0.0,
        clock_mhz=round(clock_mhz, 3),
        bus_width_bits=2,
        direction="cut_through",
        mode="autonomous_continuous",
        cores_used=1,
        imem_words=prog_words,
        pins_used="uio[1:0], uio[4] (RXD0/1, CRS_DV); uo[3] (HIT)",
        qspi_coexistence="full_qspi",
        hostport_sck_mhz=0.0,
        verified_bytes=total_bytes,
        verified_frames=len(frames),
        duration_us=round(span_clks / clock_mhz, 2),
        integrity_check="Exact 10-clk (200 ns) cut-through EtherType+threshold trigger + FIFO hit log",
        notes="10-clock reaction (2-flop sync + 8 instrs) before frame end; 2 hits + 1 reject verified",
        extra={"reaction_clocks": 10, "reaction_ns": round(10.0 * 1000.0 / clock_mhz, 1)},
    )


def run_rmii_match_model():
    prog = rmii.firmware("rmii_match.pasm")
    vals, frames = _rmii_match_frames()
    b = rmii.Bench(fifo_depth=8, profile=MODEL_PROFILE)
    b.apply(host.load_program(0, prog, profile=MODEL_PROFILE))
    b.write(FIFO0, 1000)
    b.start(1)
    b.phy_rx.idle(40)
    marks = []
    for v, f in zip(vals, frames):
        marks.append((len(b.phy_rx.pins) + 4 + 32 + 4 * 16 - 1, v >= 1000))
        b.phy_rx.frame(f)
        b.phy_rx.idle(rmii.MIN_GAP)
    b.trace = []
    b.run_all(tail=40)
    rises, prev = [], 0
    for t, uo in b.trace:
        v = (uo >> (rmii.HIT_PIN - 8)) & 1
        if v and not prev:
            rises.append(t)
        prev = v
    logged = list(b.chip.cores[0].rxf)
    return _rmii_match_metrics(vals, frames, rises, marks, logged, len(prog.words))


async def run_rmii_match_rtl(dut):
    from cocotb.triggers import FallingEdge
    from rtl_helpers import CLOCK_MHZ, PROFILE, check_resolved, load_pasm, setup_dut

    ui, spi = await setup_dut(dut, ext_oe=0x1F, ext_val=0, quad=True)
    prog = load_pasm("rmii_match.pasm", main_repo=True)
    await spi.apply_quad(host.load_program(0, prog, profile=PROFILE))
    await spi.write1(FIFO0, [1000])
    await spi.write1(sim.A_CTRL, [1 | (1 << 8)])

    vals, frames = _rmii_match_frames()
    p = rmii.PhyRx()
    p.idle(40)
    marks = []
    for v, f in zip(vals, frames):
        marks.append((len(p.pins) + 4 + 32 + 4 * 16 - 1, v >= 1000))
        p.frame(f)
        p.idle(rmii.MIN_GAP)

    rises, prev = [], 0
    for i, (rxd, crs) in enumerate(p.pins):
        await FallingEdge(dut.clk)
        uo = check_resolved(dut.uo_out, 1 << (rmii.HIT_PIN - 8), "uo_out(HIT)")
        v = (uo >> (rmii.HIT_PIN - 8)) & 1
        if v and not prev:
            rises.append(i - 1)
        prev = v
        dut.ext_val.value = rmii.rx_pads(rxd, crs)
    await FallingEdge(dut.clk)
    dut.ext_val.value = 0
    logged = await spi.qread(FIFO0, nread=2, fixed=True)
    return _rmii_match_metrics(vals, frames, rises, marks, logged, len(prog.words), CLOCK_MHZ)


CHALLENGERS = [
    dict(id="rmii_tx_100m", tier="T1", title="100BASE-TX RMII Ethernet TX (1518B+64B)",
         run_model=run_rmii_tx_model, run_rtl=run_rmii_tx_rtl),
    dict(id="rmii_rx_100m", tier="T1", title="100BASE-TX RMII Ethernet RX (1518B+64B)",
         run_model=run_rmii_rx_model, run_rtl=run_rmii_rx_rtl),
    dict(id="rmii_match_100m", tier="T1", title="100BASE-TX RMII Cut-Through Matcher (200 ns)",
         run_model=run_rmii_match_model, run_rtl=run_rmii_match_rtl),
]
