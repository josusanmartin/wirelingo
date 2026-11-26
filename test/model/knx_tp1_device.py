"""KNX TP1 bus, peer device and host-side helpers, written from public
documents and not from the firmware.

Sources (the TP1 volume of the KNX standard, 03_02_02, could not be opened):
  NCN   onsemi NCN5110 data sheet rev. 6, p.14: "Each bit period is 104 us";
        an active pulse "has a duration of 35 us", followed by "an
        equalization pulse with a duration of 69 us"; "The transmitter will
        produce an active pulse whenever the TX pin is brought high".
  EVB   onsemi EVBUM2715 (NCN5100 shield manual), p.7: "The RXD-line will
        become high when an active pulse is detected on the bus ... also
        become high during transmission."
  STK   ST STKNX data sheet DS12399, 5.1.1 and 5.1.2: KNX_TX "forced high
        for 35 us (active pulse) and then low for 69 us"; KNX_RX "high during
        the active pulse, low during the equalization phase and idle state".
  DLL   KNX 03_03_02 Data Link Layer General v01.02.02, Table 1: inner-frame
        character 11 + 2 = 13 bit times; acknowledge: 15 bit times of pause
        before the character; start of a high-priority or repeated frame: 50
        bit times; low priority: 53. Priority codes 2.2.3.
  TUT   KNX Association, "Serial Data Transmission and KNX Protocol": control
        field 1 0 R 1 P P 0 0, the check field ("odd parity"), ACK 0xCC, NAK
        0x0C, BUSY 0xC0, lower priorities delayed by 3 bit times.
  THS   G. Neugschwandtner, TU Wien thesis 2004, section 3: a sender that
        reads a 0 it did not transmit "assumes a collision and cancels the
        transmission".
None of these gives a tolerance for the pulse width or for bit positions, so
the limits below are this file's choice and are named as such.

Bus sees the device under test through an analog-only transceiver: feed(t,
tx) for its TX pin, rx(t) for its RX pin. Peer is another device on the pair,
with correct bus access, arbitration and acknowledges, and with faults.
`speed` divides every time, for runs with the divider scaled down.
"""

BIT_NS = 1e9 / 9600                   # 104.17 us (NCN says 104 us)
PULSE_NS = 35e3
CHAR_BITS, FRAME_PAUSE, ACK_PAUSE, FREE_HIGH, FREE_LOW = 11, 2, 15, 50, 53
ACK, NAK, BUSY = 0xCC, 0x0C, 0xC0
PULSE_TOL_NS = 1.0e3                  # this file's choice
GRID_TOL_NS = 2.0e3                   # this file's choice: a bit's start against its character's start
PAUSE_TOL_NS = 5.0e3                  # this file's choice: 13 and 15 bit times between characters


def check_octet(octets):
    x = 0
    for b in octets:
        x ^= b
    return x ^ 0xFF


def l_data(src, dst, payload, group=False, priority=3, repeat=False, hops=6):
    """A standard L_Data frame without its check octet (TUT): control field,
    source, destination, address type | routing counter | length, payload
    (TPCI/APCI first). priority: 0 system, 2 urgent, 1 normal, 3 low (DLL)."""
    assert 1 <= len(payload) <= 16
    control = 0x90 | (0 if repeat else 0x20) | (priority << 2)
    return bytes([control, src >> 8, src & 0xFF, dst >> 8, dst & 0xFF,
                  (0x80 if group else 0) | (hops << 4) | (len(payload) - 1)]) + bytes(payload)


def low_priority(frame):
    """DLL Table 1: 53 bit times for normal and low priority frames that are not repeats."""
    return bool(frame[0] & 0x20) and (frame[0] >> 2) & 1 == 1


def char_bits(octet, bad_parity=False):
    data = [(octet >> i) & 1 for i in range(8)]
    return [0] + data + [(sum(data) + bad_parity) & 1]          # start, data, even parity


class Bus:
    def __init__(self, speed=1.0, rx_delay_ns=1000.0, clock_ns=1000 / 48):
        self.k = 1.0 / speed
        self.bit, self.pulse = BIT_NS * self.k, PULSE_NS * self.k
        self.rx_delay = rx_delay_ns * self.k
        self.clock = clock_ns
        self.tx = 0
        self.dut = []             # [start, end] of each pulse the device under test drives
        self.other = []           # the same for every peer, in time order
        self.peers = []
        self.stuck_rx = None

    # ---- the device under test
    def feed(self, t, tx):
        if tx != self.tx:
            self.tx = tx
            if tx:
                self.dut.append([t, None])
            else:
                self.dut[-1][1] = t
        for p in self.peers:
            p.run(t)

    def dut_driving(self, t):
        return any(a <= t and (b is None or t < b) for a, b in self.dut[-2:])

    def driven(self, t):
        """Is anyone pulling the pair at t?"""
        return self.dut_driving(t) or any(a <= t < b for a, b in self.other[-4:])

    def rx(self, t):
        if self.stuck_rx is not None:
            return self.stuck_rx
        return int(self.driven(t - self.rx_delay))

    def next_change(self, t):
        """The next time after t at which rx() or a peer may change by itself."""
        times = [x + self.rx_delay for pulse in self.dut[-2:] + self.other[-4:] for x in pulse if x is not None]
        for p in self.peers:
            times += [x[0] for x in p.plan[:1]] + [x[0] for x in p.checks[:1]]
            if not p._done and p._char is not None:
                times.append(p._char + (CHAR_BITS + 4) * self.bit + 1)
        later = [x for x in times if x > t]
        return min(later) if later else None

    def dut_chars(self):
        """[(start, octet, parity ok)] from the device's own pulses; the
        figures seen and the complaints are left in self.seen and self.errors."""
        k = self.k
        self.errors, self.seen = [], {}
        chars, cur = [], None
        widths, grid = [], []
        for a, b in self.dut:
            if b is None:
                self.errors.append(f"{a:.0f}: TX still high at the end")
                continue
            widths.append((b - a) / k)
            if cur is None or a - cur[0] > (CHAR_BITS - 0.5) * self.bit:
                cur = [a, set()]
                chars.append(cur)
                continue
            n = round((a - cur[0]) / self.bit)
            grid.append((a - cur[0] - n * self.bit) / k)
            if not 1 <= n <= 9:
                self.errors.append(f"{a:.0f}: a pulse in bit {n} of a character")
            cur[1].add(n)
        if widths:
            self.seen["pulse_ns"] = (min(widths), max(widths))
            if not all(abs(w - PULSE_NS) <= PULSE_TOL_NS for w in widths):
                self.errors.append(f"pulse width {min(widths):.0f} to {max(widths):.0f} ns")
        if grid:
            self.seen["grid_ns"] = (min(grid), max(grid))
            if not all(abs(g) <= GRID_TOL_NS for g in grid):
                self.errors.append(f"bit starts {min(grid):.0f} to {max(grid):.0f} ns off the grid")
        out = []
        for start, zeros in chars:
            bits = [0 if n in zeros else 1 for n in range(1, 10)]
            out.append((start, sum(b << i for i, b in enumerate(bits[:8])), sum(bits) % 2 == 0))
        return out

    def dut_frames(self):
        """[(start, octets, acknowledge?)]: characters 13 bit times apart are one frame."""
        k = self.k
        frames, gaps = [], []
        for start, octet, par in self.dut_chars():
            if not par:
                self.errors.append(f"{start:.0f}: parity")
            if frames and abs(start - frames[-1][3] - (CHAR_BITS + FRAME_PAUSE) * self.bit) <= PAUSE_TOL_NS * k:
                gaps.append((start - frames[-1][3]) / k)
                frames[-1][1].append(octet)
                frames[-1][3] = start
            else:
                frames.append([start, [octet], None, start])
        if gaps:
            self.seen["char_ns"] = (min(gaps), max(gaps))
        return [(a, bytes(o)) for a, o, _, _ in frames]

    def end_of(self, start, octets):
        """When a frame's last stop bit ends."""
        return start + ((len(octets) - 1) * (CHAR_BITS + FRAME_PAUSE) + CHAR_BITS) * self.bit


class Peer:
    """Another device on the pair. It can: start a frame together with the
    device under test's next frame (`send_with`), winning or losing the
    arbitration by the rule; answer the device under test's frames (`answer`
    = ACK, NAK, BUSY or None); send a frame at a fixed time (`send_at`), with
    a wrong check octet or a parity error if asked."""

    def __init__(self, bus, answer=None, start_skew_ns=0.0):
        self.bus, self.answer, self.skew = bus, answer, start_skew_ns * bus.k
        bus.peers.append(self)
        self.plan = []            # (time, bit, arbitrate, (octet index, bit index)) still to come, in time order
        self.checks = []          # (time, where): a 1 of ours whose bit time must be looked at
        self.waiting = None
        self.sent, self.lost, self.answered = [], [], []
        self._pulses = 0
        self._char = None         # start of the device under test's character in progress
        self._chars = 0
        self._done = True

    def send_at(self, t, octets, bad_check=False, bad_parity_at=None):
        full = bytes(octets) + bytes([check_octet(octets) ^ (0x10 if bad_check else 0)])
        self._schedule(t, full, bad_parity_at)
        self.sent.append(full)
        return self.bus.end_of(t, full)

    def send_with(self, octets):
        """Start this frame when the device under test starts its next one."""
        self.waiting = bytes(octets) + bytes([check_octet(octets)])

    def _schedule(self, t, full, bad_parity_at=None, arbitrate=False):
        step = (CHAR_BITS + FRAME_PAUSE) * self.bus.bit
        for i, octet in enumerate(full):
            for n, b in enumerate(char_bits(octet, bad_parity_at == i)):
                self.plan.append((t + i * step + n * self.bus.bit, b, arbitrate, (i, n)))
        self.plan.sort(key=lambda x: x[0])

    def run(self, t):
        bus = self.bus
        new_pulse = len(bus.dut) > self._pulses
        self._pulses = len(bus.dut)
        if new_pulse:
            start = bus.dut[-1][0]
            if self._char is None or start - self._char > (CHAR_BITS - 0.5) * bus.bit:
                fresh = self._char is None or start - self._char > 40 * bus.bit
                self._chars = 1 if self._char is None or start - self._char > 14 * bus.bit else self._chars + 1
                self._char, self._done = start, False
                if fresh and self.waiting is not None:
                    self._schedule(start + self.skew, self.waiting, arbitrate=True)
                    self.sent.append(self.waiting)
                    self.waiting = None
        while self.plan and self.plan[0][0] <= t:
            when, bit, arbitrate, where = self.plan.pop(0)
            if bit == 0:
                bus.other.append([when, when + bus.pulse])
            elif arbitrate:
                self.checks.append((when + bus.pulse / 2, where))
        while self.checks and self.checks[0][0] <= t:
            when, where = self.checks.pop(0)
            if bus.dut_driving(when):                 # a 0 we did not send: withdraw (THS)
                self.lost.append(where)
                self.plan = [p for p in self.plan if not p[2]]
                self.checks = []
        # the device under test's frame is over 4 bit times after its last character
        if not self._done and self._char is not None and t > self._char + (CHAR_BITS + 4) * bus.bit:
            self._done = True
            if self.answer is not None and self._chars >= 6 and not self.plan:
                end = self._char + CHAR_BITS * bus.bit
                self._schedule(end + ACK_PAUSE * bus.bit, bytes([self.answer]))
                self.answered.append(end)


# ---- the host's side of firmware/knx_tp1.pasm (its header is the reference)

CLKDIV = 48e6 / (9600 * 48)           # 104.1667 clocks per tick, 48 ticks per bit
CRCCTRL = 0x01 | (7 << 16) | (1 << 20)
F_TX, F_OTHER, F_ERR, F_LOST, F_OVF, F_ACKPH, F_HACK, F_OWN = (1 << i for i in range(8))


def rev8(x):
    return int(f"{x:08b}"[::-1], 2)


def address_defines(address):
    """AH and AL for an individual address (16 bits)."""
    return {"AH": rev8(address >> 8), "AL": rev8(address & 0xFF)}


def tx_words(octets, wait53=None):
    octets = bytes(octets)
    assert 1 <= len(octets) <= 22
    if wait53 is None:
        wait53 = low_priority(octets)
    pad = octets + bytes(-len(octets) % 4)
    return [len(octets) | (int(wait53) << 8)] + [int.from_bytes(pad[i:i + 4], "little") for i in range(0, len(pad), 4)]


class Record:
    """One frame as the RX FIFO reports it: words up to and including an end word."""

    def __init__(self, words):
        end = words[-1]
        assert end & 0xFF == 0x80 and all(w & 0xFF == 0 for w in words[:-1]), [hex(w) for w in words]
        self.count = end >> 24
        self.flags = (end >> 16) & 0xFF
        self.ack = (end >> 8) & 0xFF
        data = b"".join(bytes([(w >> 8) & 0xFF, (w >> 16) & 0xFF, w >> 24]) for w in words[:-2])
        tail = words[-2] if len(words) > 1 else 0
        k = self.count - len(data)
        self.octets = data + bytes((tail >> (32 - 8 * (k - i))) & 0xFF for i in range(k)) if 0 <= k <= 2 else None
        self.own = bool(self.flags & F_OWN)
        self.lost = bool(self.flags & F_LOST)
        self.error = bool(self.flags & F_ERR)
        self.overflow = bool(self.flags & F_OVF)
        self.other = bool(self.flags & F_OTHER)
        self.acked = bool(self.flags & F_ACKPH)
        self.we_answered = self.acked and bool(self.flags & F_TX)

    def good(self):
        return self.octets is not None and len(self.octets) >= 2 and not self.error \
            and check_octet(self.octets[:-1]) == self.octets[-1]


def split_records(words):
    out, cur = [], []
    for w in words:
        cur.append(w)
        if w & 0xFF == 0x80:
            out.append(Record(cur))
            cur = []
    return out, cur
