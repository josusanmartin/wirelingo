"""10BASE-T at the 48 MHz clock, in firmware (docs/eth10-48.md).

A bit is 4.8 clocks, so nothing here uses the line unit's whole-clock bit
period. Transmit puts every half-bit boundary on the nearest clock (2 or 3
clocks per half bit, 24 per five bits); receive re-times its sample on every
mid-bit edge. This module holds what the firmware in firmware/eth10_48_*.pasm
and its tests share:

  * the transmit schedule and a checker for a sampled TD waveform,
  * the generators of the three programs that are too regular to write by
    hand (`python3 -m pe.eth48 tx_fcs|echo_rx|echo_tx` prints the .pasm),
  * the receive records' decoder and the CRC constants for complemented bits,
  * the request and reply frames of the two-core echo.

The transmitter with the FCS, the preamble calibration and the echo pair
were first written on another branch of this project; they are ported here.
"""
import zlib

from . import isa, sim

CLOCK_HZ = 48e6
CLK_NS = 1e9 / CLOCK_HZ
HALF_CLOCKS = ((2, 3), (2, 3), (2, 2), (3, 2), (3, 2))   # (first, second) half of bits 0..4
POLY = 0x04C11DB7
RESIDUE = 0xC704DD7B                   # the CRC register after DA .. FCS (docs/isa.md 4.5)
# TD+ stays high this many clocks beyond the last bit: 271 ns after a final 0,
# 312 or 333 ns after a final 1 (its second half is 2 or 3 clocks of the same level)
TP_IDL_CLOCKS = 13


# ---------------------------------------------------------------- the CRC of complemented bits
def crc_step(state, bit):
    """One bit through the engine's CRC-32 (docs/isa.md 4.5)."""
    fb = (state >> 31) ^ bit
    return ((state << 1) & 0xFFFFFFFF) ^ (POLY if fb else 0)


def _ones_fixed_point():
    """The register value a 1 bit maps to itself: bit i is the parity of POLY[i:0]."""
    u = acc = 0
    for i in range(32):
        acc ^= (POLY >> i) & 1
        u |= acc << i
    assert crc_step(u, 1) == u
    return u


# Feeding every bit complemented adds POLY to the register at each step. With
# the preset moved by U that sum stays U for any number of bits, so a good
# frame ends at RESIDUE ^ U whatever its length.
U = _ones_fixed_point()                # 0x03BF0B6D
RX_PRESET = 0xFFFFFFFF ^ U             # 0xFC40F492, eth10_48_rx's table word
RX_RESIDUE = RESIDUE ^ U               # 0xC4BBD616

RX_CRC = isa.crcctrl(POLY, 32, in_tap=1)      # (CRCCTRL, POLY_HI): 0x009F1DB7, 0x04C1
TX_CRC = isa.crcctrl(POLY, 32, out_tap=1)     # 0x00AF1DB7, 0x04C1


def crc_writes(core, ctrl):
    return [(sim.core_reg(core, sim.C_CRCCTRL), ctrl[0]), (sim.core_reg(core, sim.C_POLY_HI), ctrl[1])]


# ---------------------------------------------------------------- receive records
def decode_records(words):
    """eth10_48_rx FIFO words -> [(frame bytes, FCS good, bits)]. The data words
    carry the frame's bits complemented, 24 per word in [31:8], the first bit
    lowest; the last word its k bits at the top; the trailer count << 16 | 0x80
    | good. Bits past the last whole byte are dropped."""
    out, data = [], []
    for w in words:
        if not w & 0xFF:
            data.append(w)
            continue
        n = w >> 16
        full, rem = divmod(n, 24)
        bits = []
        for d in data[:full]:
            bits += [~(d >> (8 + i)) & 1 for i in range(24)]
        if rem and len(data) > full:
            bits += [~(data[full] >> (32 - rem + i)) & 1 for i in range(rem)]
        raw = bytes(sum(b << j for j, b in enumerate(bits[8 * k:8 * k + 8])) for k in range(len(bits) // 8))
        out.append((raw, bool(w & 1), n))
        data = []
    return out


# ---------------------------------------------------------------- the transmit schedule
def half_boundary(half):
    """The clock at which half-cell `half` of a frame starts, counted from the
    frame's first driven clock: the clock nearest to half * 50 ns (2.4 clocks)."""
    return (12 * half + 2) // 5


def wire_bits(raw):
    """Preamble, SFD and frame bits in line order."""
    return [1, 0] * 31 + [1, 1] + [(b >> i) & 1 for b in raw for i in range(8)]


def expected_levels(raw):
    """The TD state at every clock of a frame, from its first driven clock to the
    last clock of its last bit: 1 = TD+ high, 2 = TD- high (a 1 is 2 then 1)."""
    out = []
    for i, bit in enumerate(wire_bits(raw)):
        for h, lv in enumerate((1 + bit, 2 - bit)):
            j = 2 * i + h
            out += [lv] * (half_boundary(j + 1) - half_boundary(j))
    return out


def check_tx(samples, raw, tail_clocks):
    """samples: the TD state (0 idle, 1 TD+, 2 TD-) at every clock, holding one
    frame. Every clock must equal the schedule, the frame must be followed by
    `tail_clocks` of TD+ (TP_IDL) and then idle. Returns the first driven index."""
    start = next(i for i, lv in enumerate(samples) if lv)
    want = expected_levels(raw)
    got = samples[start:start + len(want)]
    if got != want:
        bad = next(i for i, (a, b) in enumerate(zip(got, want)) if a != b) if len(got) == len(want) else len(got)
        raise AssertionError(f"TD differs from the schedule at clock {bad} of {len(want)}")
    end = start + len(want)
    tail = samples[end:end + tail_clocks]
    assert tail == [1] * tail_clocks, f"TP_IDL: {tail}"
    assert not any(samples[end + tail_clocks:]), "TD driven after TP_IDL"
    return start


def schedule_error_ns():
    """(worst early, worst late) of a TD edge against the ideal 50 ns grid, and of
    the intervals a conformance test measures (8.0 and 8.5 bit times after an
    edge), in ns: arithmetic on the schedule, no analog effect in it."""
    edge = [half_boundary(j) * CLK_NS - 50.0 * j for j in range(10)]
    mean = sum(edge) / len(edge)
    at = {}
    for halves in (16, 17):
        d = [(half_boundary(j + halves) - half_boundary(j)) * CLK_NS - 50.0 * halves for j in range(10)]
        at[halves / 2] = (min(d), max(d))
    return (min(edge) - mean, max(edge) - mean), at


# ---------------------------------------------------------------- transmit with the FCS (generator)
def _ins(op, pins, clocks=1):
    delay = f" [{clocks - 1}]" if clocks > 1 else ""
    return f"    {op:<32} side {pins}{delay}"


def _preamble():
    lines = ["preamble_10:"]
    for i in range(10):
        bit, (first, second) = 1 - i % 2, HALF_CLOCKS[i % 5]
        tail = "jmp r2--, preamble_10" if i == 9 else "nop"
        lines += [_ins("nop", 1 + bit, first), _ins(tail, 2 - bit, second)]
    lines.append("; six passes are 60 bits; the last four of preamble and SFD: 1, 0, 1, 1")
    for bit, (first, second) in zip((1, 0, 1), HALF_CLOCKS):
        lines += [_ins("nop", 1 + bit, first), _ins("nop", 2 - bit, second)]
    lines += [_ins("nop", 2, 3), _ins("out r3, 1", 1), _ins("jmp r3, data_4_1", 1)]
    return lines


def _frame_bits(start_phase=4, last_phase=None):
    lines = [".wrap_target", "; ten blocks, one per phase and bit value; the jump keeps the value at the",
             "; next phase, falling through changes it"]
    for i in range(10):
        phase, bit = (i + start_phase) % 5, i % 2
        nxt = (phase + 1) % 5
        first, second = HALF_CLOCKS[phase]
        leading, trailing = 1 + bit, 2 - bit
        branch = "r3" if bit else "!r3"
        lines.append(f"data_{phase}_{bit}:")
        if last_phase is None or last_phase == phase:
            lines += [_ins(f"jmp !r0, last_data_{phase}_{bit}", leading),
                      _ins("sub r0, 1", leading, first - 1)]
        else:
            lines.append(_ins("sub r0, 1", leading, first))
        lines += [_ins("out r3, 1", trailing, second - 1),
                  _ins(f"jmp {branch}, data_{nxt}_{bit}", trailing)]
    return lines + [".wrap"]


def _checksum_bits(last_data_phase=None, last_fcs_phase=None):
    lines = ["; the last body bit: the CRC, bit-reversed, becomes the shift register, and",
             "; its first bit is taken; each FCS bit goes out complemented (the branch)"]
    for phase, (data_first, data_second) in enumerate(HALF_CLOCKS):
        fcs_phase = (phase + 1) % 5
        following = (fcs_phase + 1) % 5
        first, second = HALF_CLOCKS[fcs_phase]
        for bit in (0, 1):
            leading, trailing = 1 + bit, 2 - bit
            block = f"fcs_{fcs_phase}_{bit}"
            branch = "r3" if bit else "!r3"
            if last_data_phase is None or last_data_phase == phase:
                lines += [f"last_data_{phase}_{bit}:",
                          _ins("mov osr, ::crc", leading, data_first - 1),
                          _ins("out r3, 1", trailing, data_second - 1),
                          _ins(f"jmp {branch}, fcs_{fcs_phase}_{1 - bit}", trailing)]
            lines.append(f"{block}:")
            if last_fcs_phase is None or last_fcs_phase == fcs_phase:
                lines += [_ins(f"jmp r1--, {block}_more", leading),
                          _ins("nop", leading, first - 1),
                          _ins("jmp tp_idl", trailing, second),
                          f"{block}_more:"]
            else:
                lines.append(_ins("sub r1, 1", leading))
            lines += [_ins("out r3, 1", leading, first - 1),
                      _ins(f"jmp r3, {block}_next_zero", trailing, second - 1),
                      _ins(f"jmp fcs_{following}_1", trailing),
                      f"{block}_next_zero:",
                      _ins(f"jmp fcs_{following}_0", trailing)]
    return lines


TX_FCS_HEADER = """\
; 10BASE-T transmitter for the 48 MHz clock with the FCS from the engine:
; eth10_48_tx's schedule (24 clocks per five bits), plus the preamble and SFD
; in the core and the 802.3 FCS from the 32-bit CRC tap (v0.3 ISA).
; GENERATED by tools/pe/eth48.py (python3 -m pe.eth48 tx_fcs); the test
; test_eth10_48.py checks this file against the generator. Do not edit.
;
; Config: CLKDIV = 1, side-set pins TD+ and TD- (side 1 = TD+ high, 2 = TD-
; high, 0 = idle), CRCCTRL = 0x00AF1DB7 and POLY_HI = 0x04C1 (CRC-32, OUT_TAP),
; define F_GO.
; Host: R0 = body bits - 1 (the body is DA .. payload, at least 60 bytes),
; push the body little-endian, 4 bytes per word, set F_GO. The core sends
; preamble, SFD, body, FCS and TP_IDL and clears F_GO. Words left in the FIFO
; (a part-used last word is not) would start the next frame: push whole frames.
; r0 = body bits left, r1 = FCS bits left (idle: link-pulse count), r2 =
; preamble passes, r3 = the bit being sent.
;
; A bit is 4.8 clocks. Its two half bits take (2,3), (2,3), (2,2), (3,2) or
; (3,2) clocks by its position in a group of five, so every edge is on the
; clock nearest to its ideal time. There is one block of code per phase and
; bit value, laid out so that taken and not-taken branches cost the same.
"""


def tx_fcs_source():
    entry = TX_FCS_HEADER + """\
.program eth10_48_tx_fcs
.side_set 2
.shift_out right autopull 32
.fifo join_tx
idle:
    nop                              side 1 [4]     ; link pulse, 104 ns
    ldi r1, 11999                    side 0
idle_wait:                                          ; 12000 x 64 clocks = 16 ms
    jmp f F_GO, frame                side 0 [31]
    jmp r1--, idle_wait              side 0 [31]
    jmp idle                         side 0
frame:
    mov crc, ~null                   side 0
    ldi r1, 31                       side 0
    ldi r2, 5                        side 0
"""
    finish = """\
tp_idl:
    ldi r1, 11999                    side 1 [12]    ; TP_IDL, 13 clocks; the next link pulse in 16 ms
    flag clr F_GO                    side 0
    jmp idle_wait                    side 0
"""
    return entry + "\n".join(_preamble() + _frame_bits() + _checksum_bits()) + "\n" + finish


# ---------------------------------------------------------------- the two-core echo (generators)
# A request is a 64-byte frame with EtherType 0x88B5 whose first two payload
# bytes, little-endian, are at least the threshold the host loaded. The
# receiver checks SFD, EtherType, field, FCS and the quiet line after the
# frame, then hands the field to the transmit core over eight virtual pins
# and two flags; that core sends a 64-byte reply ending in the field and an
# FCS it computes. The host port is idle throughout.
ECHO_RX_PIN = 16          # ui0
ECHO_TX_PIN = 8           # uo0 = TD+, uo1 = TD-
ECHO_FLAG, ECHO_ACK = 0, 1
ECHO_BYTE_PINS = 24       # v0..v7
ECHO_ETHERTYPE = 0x88B5
ECHO_THRESHOLD = 1000
# Fifths of a clock. Residues 0, 2 and 4 leave the five-clock gaps the inline
# SFD and field checks need.
PHASE_BIASES = (2, 4, 5, 7, 9, 10)


def echo_request(field, *, size=64, ethertype=ECHO_ETHERTYPE, fill=0):
    body = b"\xff" * 6 + bytes.fromhex("020000000002") + ethertype.to_bytes(2, "big")
    body += field.to_bytes(2, "little") + bytes((fill * 29 + i * 7 + 1) & 0xFF for i in range(size - 20))
    return body + zlib.crc32(body).to_bytes(4, "little")


def echo_reply(field):
    """The reply to a request whose field (an int) passed."""
    body = b"\xff" * 6 + b"\x02\x00\x00\x00\x00\x01\x88\xb5\xa1" + bytes(43) + field.to_bytes(2, "little")
    return body + zlib.crc32(body).to_bytes(4, "little")


def _scheduled(start, end, operations):
    """One instruction at each timestamp, the gaps filled with delays."""
    operations = sorted(operations)
    if operations[0][0] > start:
        operations.insert(0, (start, "nop"))
    assert operations[0][0] == start
    lines = []
    for (tick, operation), (next_tick, _) in zip(operations, operations[1:] + [(end, "")]):
        clocks = next_tick - tick
        assert clocks > 0, operation
        while clocks > 256:
            lines.append(f"    {operation} [255]")
            operation = "nop"
            clocks -= 256
        lines.append("    " + operation + (f" [{clocks - 1}]" if clocks > 1 else ""))
    return lines


def _sampled(first, stop, tick):
    return [(tick(index), "in pins, 1") for index in range(first, stop)]


def _five_bit_loop(first, label, tick):
    end = tick(first + 5)
    operations = _sampled(first, first + 5, tick) + [(end - 1, f"jmp r0--, {label}")]
    return [label + ":"] + _scheduled(tick(first), end, operations)


def _receive_frame(tick, start, suffix):
    """SFD, header checks and the whole frame through the CRC tap, every
    instruction at a fixed clock: tick(i) is the sample of wire bit i."""
    preamble = [(start, "ldi r0, 21")] + _sampled(56, 64, tick)
    preamble += [(tick(63) + i, op) for i, op in enumerate(
        ("mov r1, ::isr", "cmp r1, 0xAB", "jmp !z, quiet", "mov crc, ~null"), 1)]
    lines = _scheduled(start, tick(64), preamble)
    lines += _five_bit_loop(64, "header" + suffix, tick)
    tail = _sampled(174, 176, tick) + [(tick(175) + i, op) for i, op in enumerate(
        ("in null, 16", "mov r1, isr", "cmp r1, 0xB588"), 1)]
    lines += _scheduled(tick(174), tick(176), tail)
    field = _sampled(176, 192, tick) + [(tick(176) + 1, "jmp !z, quiet"), (tick(176) + 2, "ldi r0, 75")]
    field += [(tick(191) + i, op) for i, op in enumerate(
        ("in null, 16", "mov r2, isr", "cmp r2, r3", "jmp c, quiet"), 1)]
    lines += _scheduled(tick(176), tick(192), field)
    lines += _five_bit_loop(192, "body" + suffix, tick)
    body_tail = _sampled(572, 576, tick) + [(tick(572) + 1, "mov osr, r2")]
    lines += _scheduled(tick(572), tick(575) + 1, body_tail)
    return lines + ["    mov r0, ticks"]


def _finish_receive():
    return [
        "    mov r1, crc                  ; the residue 0xC704DD7B, in two halves",
        "    cmp r1, 0xDD7B",
        "    jmp !z, quiet",
        "    mov r1, ::crc",
        "    cmp r1, 0x20E3",
        "    jmp !z, quiet",
        "    ldi r1, 22                   ; TP_IDL must end when a 64-byte frame's does",
        "    wait 0 pin RX timeout r1",
        "    jmp t, quiet",
        "    mov r2, ticks",
        "    ldi r1, 461                  ; a high level in the 9.6 us gap cancels the reply",
        "    wait 1 pin RX timeout r1",
        "    jmp !t, quiet",
        "    sub r2, r0",
        "    cmp r2, 14",
        "    jmp c, quiet",
        "    cmp r2, 22",
        "    jmp !c, quiet",
        "    out pins, 8                  ; the field's low byte, then ready",
        "    flag set F_REQ",
        "    wait 1 flag F_ACK",
        "    out pins, 8                  ; the high byte, then ready off",
        "    flag clr F_REQ",
        "    wait 0 flag F_ACK            ; the transmit core clears it after its frame",
        "    jmp quiet",
    ]


ECHO_RX_HEADER = """\
; 10BASE-T request receiver for the 48 MHz clock with a sampling phase chosen
; from the preamble (v0.3 ISA: the tick counter, a table read, CMPW, jmp !t).
; GENERATED by tools/pe/eth48.py (python3 -m pe.eth48 echo_rx); the test
; test_eth10_48_echo.py checks this file against the generator. Do not edit.
; It fills its bank: 256 words, the last six a table.
;
; Config: CLKDIV = 1, IN_BASE = RX (comparator output, idle low), OUT pins =
; 8 virtual pins (the field for the transmit core), CRCCTRL = 0x009F1DB7 and
; POLY_HI = 0x04C1 (CRC-32, IN_TAP). Define RX, F_REQ, F_ACK. Push the
; threshold to the TX FIFO before starting: the core pulls it once into r3.
;
; It accepts one kind of frame: 64 bytes, EtherType 0x88B5, the first two
; payload bytes (little-endian) >= the threshold, a good FCS, TP_IDL of the
; right length and a quiet line for 9.6 us after it. Anything else returns to
; `quiet` without a word to anyone.
;
; Phase calibration. After 380 quiet clocks the first rising edge is the
; anchor (its tick count + 1 is kept in the ISR). The next sixteen rising
; edges of the preamble are 9.6 clocks apart; the core adds their sixteen
; tick counts, less sixteen times the anchor's. A single edge is known to one
; clock; the sum moves by one for every sixteenth of a clock the wave moves
; against the chip's clock. Five compares against thresholds sort the sum
; into one of six classes of a fifth of a clock, and the class's table word
; gives the clock at which to start one of three sampling schedules (bits at
; floor((24 i + p) / 5), p = 0, 2, 4), each of which samples five bits every 24
; clocks from there to the end of the frame. Nothing re-times the samples
; after the preamble: a frequency offset moves them by 5.8 ns over 64 bytes at
; 100 ppm, which is why the frame length is fixed and short.
"""


def echo_rx_source():
    lines = [
        ".program eth10_48_echo_rx",
        ".shift_in right",
        ".shift_out right",
        "    pull block",
        "    mov r3, osr                  ; the threshold",
        "quiet:",
        "    ldi r1, 380",
        "    wait edge RX timeout r1      ; an edge within 380 clocks: not quiet yet",
        "    jmp !t, quiet",
        "    wait 0 pin RX",
        "    wait 1 pin RX                ; the anchor: the first rising edge",
        "    mov r2, ticks",
        "    mov isr, r2                  ; the anchor's tick + 1",
        "    shl r2, 4",
        "    mov r1, null",
        "    sub r1, r2                   ; r1 = -16 x that (mod 65536)",
        "    ldi r0, 15 [4]",
        "preamble:                        ; sixteen more rising edges, one per 9.6 clocks",
        "    ldi r2, 6",
        "    wait 0 pin RX timeout r2",
        "    ldi r2, 8",
        "    wait 1 pin RX timeout r2",
        "    jmp t, quiet                 ; the carrier stopped",
        "    mov r2, ticks",
        "    add r1, r2",
        "    jmp r0--, preamble",
    ]
    # Rising edges of wire bits 4, 6, ..., 34 against the anchor (bit 0): each
    # tick read is one instruction later, plus half a clock of mean input
    # quantisation. The expected sum, in tenths of a clock:
    nominal_sum = 48 * sum(range(4, 35, 2)) + 16 * 15
    lines.append("    ldi r0, phase_table")
    for low, high in zip(PHASE_BIASES, PHASE_BIASES[1:]):
        # the sample belongs 1.2 clocks after the true mid-bit edge; the floor
        # in the schedule adds half a clock
        boundary = (nominal_sum + 16 * (low + high - 17) + 9) // 10
        lines += [f"    cmp r1, {boundary}", "    jmp c, launch", "    add r0, 1"]
    lines += [
        "launch:",
        "    mov osr, [r0]                ; schedule entry << 16 | clocks from the anchor",
        "    out r1, 16",
        "    out r0, 16",
        "    mov r2, isr",
        "    add r2, r1",
        "    mov r1, ticks",
        "    sub r2, r1                   ; clocks left until the schedule starts",
        "    cmp r2, 128",
        "    jmp !c, quiet",
        "    mov isr, null",
        "align:",
        "    jmp r2--, align",
        "    mov pc, r0",
    ]
    for phase in (0, 2, 4):
        def tick(index, phase=phase):
            return (24 * index + phase) // 5

        lines += [f"phase_{phase}:"]
        lines += _receive_frame(tick, tick(56) - 1, f"_{phase}")
        if phase != 4:
            lines.append("    jmp verify")
    lines += ["verify:"] + _finish_receive()
    lines.append("phase_table:")
    for bias in PHASE_BIASES:
        # the entry starts one tick before the first SFD-byte sample; the anchor
        # stamp and the launch instructions take eight ticks together
        offset = (24 * 56 + bias) // 5 - 1 - 8
        lines.append(f"    .data (phase_{bias % 5} << 16) | {offset}")
    return ECHO_RX_HEADER + "\n".join(lines) + "\n"


def _cells(raw):
    """(TD state, clocks) of every half bit of preamble, SFD and raw."""
    wire = b"\x55" * 7 + b"\xd5" + raw
    for i in range(8 * len(wire)):
        bit = wire[i // 8] >> (i % 8) & 1
        for phase, pins in enumerate((1 + bit, 2 - bit)):
            j = 2 * i + phase
            yield pins, half_boundary(j + 1) - half_boundary(j)


def _playback(halves, counter):
    """A fixed bit sequence as side-set nops, runs of a repeating 5- or 10-bit
    pattern folded into loops; the clock schedule is unchanged."""
    instructions, labels, index = [], {}, 0
    while index < len(halves):
        best = (0, 0)
        for period in (10, 20):
            pattern = halves[index:index + period]
            repeat = 1
            while len(pattern) == period and halves[index + repeat * period:index + (repeat + 1) * period] == pattern:
                repeat += 1
            if repeat >= 3 and (repeat - 1) * period > (best[1] - 1) * best[0]:
                best = period, repeat
        period, repeat = best
        if repeat and (index == 0 or instructions[-1][0] == "nop"):
            if not index:
                instructions.append((f"ldi {counter}, {repeat - 1}", 0, 1))
            else:
                _, pins, clocks = instructions[-1]
                instructions[-1] = (f"ldi {counter}, {repeat - 1}", pins, clocks)
            label = f"repeat_{index}"
            labels[len(instructions)] = label + ":"
            instructions.extend(("nop", pins, clocks) for pins, clocks in halves[index:index + period])
            _, pins, clocks = instructions[-1]
            instructions[-1] = (f"jmp {counter}--, {label}", pins, clocks)
            index += period * repeat
        else:
            pins, clocks = halves[index]
            instructions.append(("nop", pins, clocks))
            index += 1
    lines = []
    for index, (operation, pins, clocks) in enumerate(instructions):
        if index in labels:
            lines.append(labels[index])
        delay = f" [{clocks - 1}]" if clocks > 1 else ""
        lines.append(f"    {operation} side {pins}{delay}")
    return lines


ECHO_TX_HEADER = """\
; The reply half of the two-core echo at 48 MHz: a fixed 64-byte frame whose
; last two payload bytes come from the receive core, with the FCS from the
; CRC tap (v0.3 ISA: the 32-bit CRC and a table read for its seed).
; GENERATED by tools/pe/eth48.py (python3 -m pe.eth48 echo_tx); the test
; test_eth10_48_echo.py checks this file against the generator. Do not edit.
;
; Config: CLKDIV = 1, side-set pins TD+ and TD-, IN_BASE = the 8 virtual pins
; the receive core drives, CRCCTRL = 0x00AF1DB7 and POLY_HI = 0x04C1 (CRC-32,
; OUT_TAP). Define F_REQ, F_ACK.
; The preamble, SFD and the constant 58 bytes are played back from side-set
; instructions on eth10_48_tx's schedule; the CRC register is then loaded
; with the state those 58 bytes leave (the table word), the 16 field bits go
; through the tap, and the FCS follows as in eth10_48_tx_fcs.
"""


def echo_tx_source():
    prefix = echo_reply(0)[:-6]                  # without the field and the FCS
    prefix_bits = (8 + len(prefix)) * 8          # with preamble and SFD
    first_phase = prefix_bits % 5
    last_data_phase = (prefix_bits + 16 - 1) % 5
    last_fcs_phase = (prefix_bits + 16 + 32 - 1) % 5
    # the engine's register is the unreversed form of zlib's reflected state
    seed = sim.rev32(zlib.crc32(prefix) ^ 0xFFFFFFFF)
    entry = """\
.program eth10_48_echo_tx
.side_set 2
.shift_in right
.shift_out right
idle:
    wait 1 flag F_REQ side 0
    in pins, 8 side 0
    flag set F_ACK side 0
    wait 0 flag F_REQ side 0
    in pins, 8 side 0
    in null, 16 side 0
    ldi r2, crc_seed side 0
    mov osr, [r2] side 0
    mov crc, osr side 0
    mov osr, isr side 0
    ldi r0, 15 side 0
    ldi r1, 31 side 0
"""
    halves = list(_cells(prefix))
    pin, clocks = halves.pop()
    assert clocks >= 2
    lines = _playback(halves, "r2")
    lines += [_ins("out r3, 1", pin, clocks - 1), _ins(f"jmp r3, data_{first_phase}_1", pin)]
    lines += _frame_bits(first_phase, last_data_phase)
    lines += _checksum_bits(last_data_phase, last_fcs_phase)
    lines += ["tp_idl:", _ins("nop", 1, TP_IDL_CLOCKS), _ins("flag clr F_ACK", 0), _ins("jmp idle", 0),
              "crc_seed:", f"    .data {seed:#010x}"]
    return ECHO_TX_HEADER + entry + "\n".join(lines) + "\n"


GENERATED = {"tx_fcs": ("eth10_48_tx_fcs.pasm", tx_fcs_source),
             "echo_rx": ("eth10_48_echo_rx.pasm", echo_rx_source),
             "echo_tx": ("eth10_48_echo_tx.pasm", echo_tx_source)}


if __name__ == "__main__":
    import sys
    sys.stdout.write(GENERATED[sys.argv[1]][1]())
