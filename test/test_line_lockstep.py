"""Directed lockstep tests of the line unit (src/pe_line.sv against
tools/pe/line.py), compared every cycle with test_lockstep.py's harness.

test_lockstep.py's random run reaches the unit's core-0 side rarely: at CI's 40
seeds x 1000 cycles on the 3-core build it queues 13 entries, ends 6 transmitted
frames (none driving END 2) and completes 10 IN LINEs (the counts its log
prints as coverage), and its directed line test is Manchester receive alone.
These walk those corners on purpose: every END mode under every line code and
both send orders; an entry queued in the very clock the queue's last entry
gives up its last bit; NRZ and NRZI frames taken by IN LINE of several sizes
by a core that keeps up or falls behind. Each test also checks that its
stimulus got there (test/mutants.py names them as judges of its `rtl-line-*`
mutants).

    PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 make TB=chip COCOTB_TEST_MODULES=test_line_lockstep
"""
import itertools
import random

import cocotb

from pe import asm, host, sim
from test_lockstep import start

TXP = 8                         # uo0 (TXN = uo1 with DIFF); the unit also listens there
FIFO = sim.core_reg(0, sim.C_FIFO)
NRZ, NRZI, MANCHESTER = range(3)


def linecfg(code, stuff_k=0, stuff_ones=0, diff=0, end=0, end_bits=0, idle=0):
    """LINECFG (docs/isa.md §4.7) with EN and RX_EN set."""
    return (1 | code << 1 | stuff_k << 3 | stuff_ones << 6 | diff << 7 | end << 8 | end_bits << 10
            | idle << 13 | 1 << 14)


def frame_over(h):
    """A check, called once per clock, that turns true when a frame has been sent
    and the line released with nothing left to send."""
    line, core0 = h.model.line, h.model.cores[0]
    started = [False]

    def over():
        started[0] |= bool(line.tx_on)
        return started[0] and not line.tx_on and not line.entries and not core0.txf
    return over


async def run_until(h, done, watch=lambda: None, limit=1500):
    """Step until `done` (and four clocks more); `watch` sees the model after each clock."""
    for _ in range(limit):
        await h.cycle_step()
        watch()
        if done():
            break
    else:
        raise AssertionError("the transmitter did not finish")
    for _ in range(4):
        await h.cycle_step()
        watch()


@cocotb.test()
async def test_line_tx_endings(dut):
    """Every END mode (release, SE0 then IDLE, high, hold) under every line code
    and both IDLE levels, three times over with END_BITS 0 to 3, the send order,
    DIFF, stuffing and the symbol time drawn at random. Core 0 queues two
    entries per host word and the frame ends when the FIFO runs dry. The unit
    hears its own pins, so its receiver takes each frame too."""
    h = await start(dut)
    prog = asm.assemble("""
    .wrap_target
        pull block
        out line, 7
        out line, 5
    .wrap
    """)
    for addr, data in host.load_program(0, prog, 0, clkdiv=1 << 8):
        await h.write(addr, data)
    await h.write(sim.A_LINEPINS, TXP | TXP << 8)
    await h.write(sim.A_CTRL, 1)
    rng = random.Random(3)
    line = h.model.line
    seen = set()
    for _ in range(3):
        for code, end, idle in itertools.product(range(3), range(4), range(2)):
            end_bits = rng.randrange(4)
            shr = rng.getrandbits(1)
            tx_int = rng.randrange(2, 5)
            spb = 2 if code == MANCHESTER else 1

            def watch():
                if line.tx_on and line.ending and not line.eop_idle:
                    seen.add(("end", code, end))
                    if end == 2:                       # TP_IDL: TXP high, TXN low
                        assert (line.level, line.txn) == (1, 0)
                if line.eop_idle:
                    seen.add(("idle bit", code))
                if line.tx_on and not line.ending:
                    seen.add(("order", code, shr))

            await h.write(sim.A_LINECFG, 0)            # the unit back to idle, queues empty
            await h.write(sim.core_reg(0, sim.C_SHIFTCTRL), shr)
            await h.write(sim.A_LINEDIV, (tx_int * spb) << 16 | tx_int << 8 | rng.choice((0, 0x80)))
            await h.write(sim.A_LINECFG, linecfg(code, stuff_k=rng.choice((0, 0, 2, 3)), stuff_ones=rng.getrandbits(1),
                                                 diff=rng.getrandbits(1), end=end, end_bits=end_bits, idle=idle))
            for _ in range(2):
                await h.cycle_step(we=True, addr=FIFO, wdata=rng.getrandbits(32))
            await run_until(h, frame_over(h), watch)
    want = {("end", code, end) for code in range(3) for end in (1, 2, 3)}
    want |= {("idle bit", code) for code in range(3)} | {("order", code, shr) for code in range(3) for shr in range(2)}
    assert want <= seen, sorted(want - seen)
    missing = [g for g in ("line:tx_stuff", "line:tx_manchester_half", "line:tx_frame_end", "line:rx_frame_end")
               if not h.model.stats.get(g)]
    assert not missing, missing


@cocotb.test()
async def test_line_tx_push_as_the_queue_empties(dut):
    """An entry queued in the clock in which the queue's one entry gives up its
    last bit becomes the head (the frame goes on with it). The second OUT LINE
    is moved one clock at a time across the first entry's bits and past the
    frame's end, under each line code; the meeting itself is counted."""
    h = await start(dut)
    prog = asm.assemble("""
        pull block
        out line, 6
    hold:
        jmp r1--, hold
        out line, 9
        halt
    """)
    for addr, data in host.load_program(0, prog, 0, clkdiv=1 << 8, shift_out=(True, False, 32)):
        await h.write(addr, data)
    await h.write(sim.A_LINEPINS, TXP | TXP << 8)
    rng = random.Random(4)
    line, core0 = h.model.line, h.model.cores[0]
    met = {}
    at_start = [0]
    step, commit = line.step, line.commit

    def counted_step(*args, **kw):
        at_start[0] = len(line.entries)
        return step(*args, **kw)

    def counted_commit():
        if line.en and line._push is not None and at_start[0] == 1 and not line.entries:
            met[line.code] = met.get(line.code, 0) + 1
        return commit()
    line.step, line.commit = counted_step, counted_commit
    for code, tx_int, end in ((NRZ, 2, 0), (NRZ, 3, 1), (NRZI, 2, 3), (MANCHESTER, 2, 2)):
        spb = 2 if code == MANCHESTER else 1
        for delay in range(5 * tx_int * spb + 6):
            await h.write(sim.A_CTRL, 1 << 8 | 1 << 16)          # core 0 back at its entry, FIFOs empty
            await h.write(sim.A_LINECFG, 0)
            await h.write(sim.core_reg(0, sim.C_R0 + 1), delay)
            await h.write(sim.A_LINEDIV, (tx_int * spb) << 16 | tx_int << 8)
            await h.write(sim.A_LINECFG, linecfg(code, diff=1, end=end, end_bits=1))
            await h.write(sim.A_CTRL, 1)
            await h.cycle_step(we=True, addr=FIFO, wdata=rng.getrandbits(32) | 0x2A80)
            over = frame_over(h)
            await run_until(h, lambda: over() and core0.halted)
    assert all(met.get(code) for code in range(3)), met


def nrz_wave(frames, code, diff, p, gaps):
    """ui values, one per clock, for `frames` (lists of bits) at `p` clocks per bit: RXP =
    ui0, idle low, and with DIFF RXN = ui1 = !RXP, the frame ended by two bits of SE0.
    Without DIFF the line just goes low, so a frame ends when it has been quiet for long
    enough; `gaps` are the bit times of idle after each frame."""
    idle = 2 if diff else 0
    wave = [idle] * (4 * p)
    for bits, gap in zip(frames, gaps):
        level = 0
        for b in bits:
            level = level ^ (1 - b) if code == NRZI else b
            wave += [level | (((1 - level) << 1) if diff else 0)] * p
        if diff:
            wave += [0] * (2 * p)
        wave += [idle] * (gap * p)
    return wave + [idle] * (12 * p)


@cocotb.test()
async def test_line_rx_takes(dut):
    """NRZ and NRZI frames on ui0, to the clock, with and without DIFF (SE0 or a
    quiet line ends the frame) and stuffing (the frames are not stuffed, so the
    receiver drops bits and meets stuff errors), their edges on either side of
    the falling-edge sample. Core 0 takes them with IN LINE 1, 5, 8 or 32, at
    once or with a delay that lets the next frame arrive behind a pending end
    and the queue overflow. Counted: a take of whole bits, one behind a
    pending end, a frame's last bits (fewer than asked) and an empty end."""
    h = await start(dut)
    rng = random.Random(6)
    line = h.model.line
    takes = set()
    consume = line.consume

    def counted(k, t):
        takes.add(("end", "partial" if k else "empty") if t else ("bits", "end pending" if line.end_pend else "no end"))
        return consume(k, t)
    line.consume = counted
    await h.write(sim.A_LINEPINS, 16 << 8)                    # RXP = ui0 (RXN = ui1)
    takers = ((1, 0), (1, 31), (5, 7), (8, 0), (8, 31), (32, 0))     # IN LINE n, then a delay in ticks
    for code, diff, (n, delay) in itertools.product((NRZ, NRZI), (0, 1), takers):
        prog = asm.assemble(f"""
        top:
            in line, {n}
            jmp t, top      [{delay}]
            jmp top
        """)
        await h.write(sim.A_CTRL, 0)
        for addr, data in host.load_program(0, prog, 0, clkdiv=1 << 8):
            await h.write(addr, data)
        p = rng.choice((4, 5, 6))
        frames = [[int(code == NRZ)] + [rng.getrandbits(1) for _ in range(rng.randrange(3, 24))] for _ in range(5)]
        await h.write(sim.A_LINECFG, 0)
        await h.write(sim.A_LINEDIV, p << 16 | p << 8)
        await h.write(sim.A_LINECFG, linecfg(code, stuff_k=rng.choice((0, 0, 3)), stuff_ones=rng.getrandbits(1),
                                             diff=diff))
        await h.write(sim.A_CTRL, 1 | 1 << 8)
        wave = nrz_wave(frames, code, diff, p, [rng.choice((3, 3, 12)) for _ in frames])
        for ui, following in zip(wave, wave[1:] + wave[-1:]):
            h.next_mid = (rng.choice((ui, following)), 0)        # the pad at the next falling edge
            await h.cycle_step(ui, 0)
    want = {("bits", "no end"), ("bits", "end pending"), ("end", "partial"), ("end", "empty")}
    assert want <= takes, sorted(want - takes)
    goals = ("line:rx_stuff", "line:rx_overflow", "line:rx_frame_end", "line:in_bits", "line:in_frame_end")
    missing = [g for g in goals if not h.model.stats.get(g)]
    assert not missing, missing
