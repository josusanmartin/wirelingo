"""Sony SIRC far ends and host-side helpers, written from the public
descriptions and not from the firmware.

Sources. Sony has published no specification that could be found, so every
figure is from a secondary source:
  SB   SB-Projects, "Sony SIRC Protocol" (sbprojects.net/knowledge/ir/sirc.php):
       40 kHz carrier, duty 1/4 or 1/3 recommended; start burst 2.4 ms; a 1 is
       a 1.2 ms burst, a 0 a 0.6 ms burst; "all bursts are separated by a
       0.6ms long space interval"; LSB first; 12 bits = 7 command + 5 address,
       15 = 7 + 8, 20 = 7 + 5 + 8 extended; "repeated every 45ms (measured
       from start to start)". It gives no tolerances.
  KS   K. Shirriff, "Understanding Sony IR remote codes, LIRC files, and the
       Arduino library" (righto.com): sent "a minimum of three times".
  TSOP Vishay, "TSOP22.., TSOP24.., TSOP48.., TSOP44..", document 82459 rev.
       2.4 (the TSOP4840 is the 40 kHz part, marked for the Sony code): output
       active low; Fig. 1: tpi >= 10/f0, 7/f0 < td < 13/f0,
       tpi - 4/f0 < tpo < tpi + 4/f0; at least 10 cycles per burst.

Three far ends, all pins-only:
  Monitor   reads the transmitter's LED pin: carrier period and duty, burst
            lengths in carrier cycles, spaces, frame period, and the bits.
  Tsop      the receiver module between an LED pin and a receiver input.
  Remote    a remote control seen through a receiver module: it drives the
            demodulated line with any timing error or fault asked for.
`speed` divides every time, for runs with the dividers scaled down together.
"""

F0 = 40e3
PERIOD_NS = 1e9 / F0                  # 25 us
T_NS = 600e3                          # 24 carrier periods
START_NS, ONE_NS, ZERO_NS, SPACE_NS = 4 * T_NS, 2 * T_NS, T_NS, T_NS
FRAME_NS = 45e6
LENGTHS = (12, 15, 20)
CARRIER_TOL = 0.01                    # this file's choice: the sources give no tolerance
TIME_TOL = 0.02                       # the same, for bursts, spaces and the frame period


def fields(nbits, value):
    """(command, address, extended) of a frame's bits."""
    cmd = value & 0x7F
    if nbits == 15:
        return cmd, (value >> 7) & 0xFF, None
    return cmd, (value >> 7) & 0x1F, (value >> 12) & 0xFF if nbits == 20 else None


class Monitor:
    def __init__(self, speed=1.0):
        self.k = 1.0 / speed
        self.level = 0
        self.rises, self.falls = [], []

    def feed(self, t, level):
        if level != self.level:
            (self.rises if level else self.falls).append(t)
            self.level = level

    def bursts(self):
        """[(first rise, carrier cycles)]: a burst ends when the carrier pauses for over 1.5 periods."""
        out = []
        for t in self.rises:
            if out and t - out[-1][2] < 1.5 * PERIOD_NS * self.k:
                out[-1][1] += 1
                out[-1][2] = t
            else:
                out.append([t, 1, t])
        return [(a, n) for a, n, _ in out]

    def frames(self):
        """[(start, nbits, value)], with every figure checked on the way; errors
        and the extreme figures seen are left in self.errors and self.seen."""
        k = self.k
        self.errors, self.seen = [], {}
        r, f = self.rises, self.falls[:len(self.rises)]
        on = [b - a for a, b in zip(r, f)]
        per = [b - a for a, b in zip(r, r[1:]) if b - a < 1.5 * PERIOD_NS * k]
        if per:
            self.seen["carrier_ns"] = (min(per) / k, max(per) / k)
            self.seen["duty"] = (min(on) / (PERIOD_NS * k), max(on) / (PERIOD_NS * k))
            if not all(abs(p / k - PERIOD_NS) <= CARRIER_TOL * PERIOD_NS for p in per):
                self.errors.append(f"carrier period {min(per) / k:.1f} to {max(per) / k:.1f} ns")
            if not all(0.24 <= x / (PERIOD_NS * k) <= 0.34 for x in on):
                self.errors.append("carrier duty outside 1/4 to 1/3")
        frames, spaces = [], []
        bursts = self.bursts()
        for i, (t, n) in enumerate(bursts):
            if i:
                t0, n0 = bursts[i - 1]
                gap = (t - (t0 + n0 * PERIOD_NS * k)) / k
            if i == 0 or gap > 3 * SPACE_NS:
                if n != round(START_NS / PERIOD_NS):
                    self.errors.append(f"{t:.0f}: a frame starts with {n} cycles, not 96")
                frames.append([t, []])
                continue
            spaces.append(gap)
            if abs(gap - SPACE_NS) > TIME_TOL * SPACE_NS:
                self.errors.append(f"{t:.0f}: space of {gap / 1e3:.1f} us")
            if n not in (24, 48):
                self.errors.append(f"{t:.0f}: a burst of {n} cycles")
            frames[-1][1].append(1 if n > 36 else 0)
        if spaces:
            self.seen["space_ns"] = (min(spaces), max(spaces))
        starts = [t for t, _ in frames]
        gaps = [(b - a) / k for a, b in zip(starts, starts[1:])]
        if gaps:
            self.seen["frame_ns"] = (min(gaps), max(gaps))
        for t, bits in frames:
            if len(bits) not in LENGTHS:
                self.errors.append(f"{t:.0f}: a frame of {len(bits)} bits")
        return [(t, len(bits), sum(b << i for i, b in enumerate(bits))) for t, bits in frames]


class Tsop:
    """A 40 kHz receiver module: its output falls td after a burst begins and
    stays low for the burst's length plus `stretch_ns` (within +-4/f0). The
    data sheet asks for 10 cycles per burst; this model answers from 7, which
    no test here relies on."""

    def __init__(self, td_cycles=10, stretch_ns=0.0, speed=1.0):
        assert 7 < td_cycles < 13 and abs(stretch_ns) < 4 * PERIOD_NS
        self.k = 1.0 / speed
        self.td, self.stretch = td_cycles * PERIOD_NS * self.k, stretch_ns * self.k
        self.level = 0
        self.first = self.last = None
        self.cycles = 0
        self.wave = [(float("-inf"), 1)]

    def feed(self, t, level):
        p = PERIOD_NS * self.k
        if self.first is not None and t - self.last > 1.5 * p:
            if self.cycles >= 7:                               # the output fell: it rises after the burst's length
                self.wave.append((self.first + self.td + self.cycles * p + self.stretch, 1))
            self.first = None
        if level and not self.level:
            if self.first is None:
                self.first, self.cycles = t, 0
            self.cycles += 1
            self.last = t
            if self.cycles == 7:                               # td is more than 7 cycles: still ahead
                self.wave.append((self.first + self.td, 0))
        self.level = level

    def out(self, t):
        level = self.wave[0][1]
        for te, b in self.wave:
            if te > t:
                break
            level = b
        while len(self.wave) > 1 and self.wave[1][0] <= t:
            self.wave.pop(0)
        return level


    def next_change(self, t):
        later = [te for te, _ in self.wave if te > t]
        if self.first is not None:
            later.append(self.last + 1.6 * PERIOD_NS * self.k)   # to notice that the burst has ended
        return min(later) if later else None


class Remote:
    """The demodulated line of a receiver module watching a remote control."""

    def __init__(self, speed=1.0):
        self.k = 1.0 / speed
        self.wave = [(float("-inf"), 1)]
        self.end = 0.0

    def frame(self, t, nbits, value, rate=1.0, stretch_ns=0.0, fault=None):
        """One frame from t (ns). rate: the remote's timing error (1.05 = 5 %
        slow); stretch_ns: what the module adds to each burst and takes from
        the space after it. Returns the time the frame's last space ends."""
        k = self.k * rate
        bursts = [START_NS] + [ONE_NS if (value >> i) & 1 else ZERO_NS for i in range(nbits)]
        spaces = [SPACE_NS] * len(bursts)
        if fault == "short_start":
            bursts[0] = 1.5e6
        if fault == "long_burst":
            bursts[5] = 1.9e6
        if fault == "sliver":
            bursts[5] = 0.15e6
        if fault == "hole":                   # a burst lost: its time becomes space
            spaces[4] += bursts.pop(5) + spaces.pop(5)
        for b, s in zip(bursts, spaces):
            self.wave.append((t, 0))
            self.wave.append((t + b * k + stretch_ns * self.k, 1))
            t += (b + s) * k
        self.end = t
        return t

    def out(self, t):
        level = self.wave[0][1]
        for te, b in self.wave:
            if te > t:
                break
            level = b
        while len(self.wave) > 1 and self.wave[1][0] <= t:
            self.wave.pop(0)
        return level

    def next_change(self, t):
        for te, _ in self.wave:
            if te > t:
                return te
        return None


# ---- the host's side of firmware/sirc.pasm (its header is the reference)

TX_CLKDIV, RX_CLKDIV = 300, 480        # at 48 MHz: 6.25 us and 10 us per tick
BAD_COUNT, HOLE, SLIVER, LONG = 1, 2, 4, 8


def tx_word(nbits, value, copies=1):
    assert 1 <= nbits <= 20 and 1 <= copies <= 8 and 0 <= value < 1 << nbits
    return nbits | ((copies - 1) << 5) | (value << 8)


def rx_record(word):
    """(nbits, value, flags) of an RX FIFO word; flags 0 means a usable frame."""
    return (word >> 20) & 0xFF, word & 0xFFFFF, word >> 28
