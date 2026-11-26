"""BiSS-C encoder (slave) and host-side helpers, written from the protocol
documents and not from the firmware.

Sources (biss-interface.com unless noted):
  D2   "BiSS C Protocol Description", rev. D2: idle levels and frame (p.6),
       edges (p.5), timeout and CDM (p.7, p.14, Fig. 9), Table 10 (p.29):
       MA 80 kHz to 10 MHz, static timeout 12.5 to 40 us, tbusy from LAT to
       the start bit 2 TMA to 40 us, line delay 0 to 40 us measured from MA's
       second rising edge to SL's first falling edge.
  RN   Renishaw, "BiSS C-mode (unidirectional) for RESOLUTE and FORTiS
       encoders", L-9709-9005-05-A (renishaw.com): nE and nW active low, the
       CRC (x^6 + x + 1, start 0, MSB first, inverted, START and the "0" bit
       left out), "the MA clock frequency must be constant" inside a cycle,
       "the duty cycle should be 1:1".
  AN21 "BiSS AN21", rev. A1: CRC example, data 010011010101 gives 0x1C as sent.

The encoder sees MA only and drives SLO. MA reaches it and SLO returns after
`delay_ns` in total (the line delay as the master sees it). What it sends, one
bit per rising edge of MA: nothing on the first (LAT), 0 from the second (ACK)
for `ack_clocks` clocks, START = 1, CDS, `nbits` of position MSB first, nE,
nW, six CRC bits, then 0 until MA has been still for `timeout_ns`, then 1.
"""

MA_MIN_HZ, MA_MAX_HZ = 80e3, 10e6      # D2 Table 10
TIMEOUT_MIN_NS, TIMEOUT_MAX_NS = 12.5e3, 40e3
BUSY_MAX_NS = 40e3
DELAY_MAX_NS = 40e3


def crc6(bits):
    """x^6 + x + 1 over the bits in the order sent, start value 0."""
    c = 0
    for b in bits:
        c = ((c << 1) & 0x3F) ^ (0x03 if ((c >> 5) ^ b) & 1 else 0)
    return c


def frame_bits(position, nbits, n_err=1, n_warn=1):
    """The bits after CDS: position, nE, nW and the CRC as sent (inverted)."""
    body = [(position >> i) & 1 for i in range(nbits - 1, -1, -1)] + [n_err, n_warn]
    c = crc6(body) ^ 0x3F
    return body + [(c >> i) & 1 for i in range(5, -1, -1)]


assert frame_bits(0b0100110101, 10, 0, 1)[-6:] == [0, 1, 1, 1, 0, 0]   # AN21's vector: 0x1C


class Encoder:
    def __init__(self, nbits=26, delay_ns=0.0, ack_clocks=1, timeout_ns=20e3, fault=None,
                 clock_ns=1000 / 48, cds=(), eye_ns=None):
        """eye_ns: each bit after START is right only for eye_ns around its middle
        and wrong (the complement) for the rest of its MA period, so a master
        that samples away from the middle reads garbage."""
        assert ack_clocks >= 1
        self.eye = eye_ns
        self.nbits, self.delay, self.ack_clocks, self.timeout = nbits, delay_ns, ack_clocks, timeout_ns
        self.fault, self.clock = fault, clock_ns
        self.position = 0
        self.n_err = self.n_warn = 1
        self.cds = list(cds)
        self.errors, self.cycles, self.cdm, self.sent = [], [], [], []
        self.seen = {}
        self.wave = [(float("-inf"), 0 if fault == "stuck_low" else 1)]   # SLO as the master sees it
        self.ma = 1
        self.rises, self.falls = [], []
        self.busy = False          # inside a frame, up to the end of the timeout
        self.t_edge = None         # MA's last edge
        self.t_release = None      # when SLO last went back high
        self.bits = []

    # ---- MA, as the master drives it
    def feed(self, t, ma):
        self._expire(t)
        if ma == self.ma:
            return
        self.ma = ma
        if not self.busy:
            if ma == 1:
                return                      # MA returning high after a CDM = 1 cycle
            self.busy = True
            self.rises, self.falls = [], []
            if self.t_release is not None:
                self.seen["ready_to_start_ns"] = min(self.seen.get("ready_to_start_ns", 1e18), t - self.t_release)
            cds = self.cds.pop(0) if self.cds else 0
            self.bits = [1, cds] + frame_bits(self.position, self.nbits, self.n_err, self.n_warn)
            if self.fault == "crc":
                self.bits[-1] ^= 1
            if self.fault == "data":
                self.bits[5] ^= 1
            self.sent.append((self.position, self.n_err, self.n_warn, cds))
        elif self.rises[1:] and t - self.t_edge > 2 * (self.rises[1] - self.rises[0]):
            self.errors.append(f"{t:.0f}: MA moved again inside the timeout (the cycle before had not ended)")
        self.t_edge = t
        if ma == 0:
            self.falls.append(t)
            return
        self.rises.append(t)
        n = len(self.rises)
        if self.fault in ("no_ack", "stuck_low"):
            return
        if n == 2:
            self._drive(t, 0)                                   # ACK
        k = n - 2 - self.ack_clocks                             # 0 = START
        if self.fault == "no_start":
            return
        if k >= 0:
            bit = self.bits[k] if k < len(self.bits) else 0
            if self.eye is None or not 1 <= k < len(self.bits):
                self._drive(t, bit)
            else:
                period = self.rises[-1] - self.rises[-2]
                self._drive(t, 1 - bit)
                self._drive(t + (period - self.eye) / 2, bit)
                self._drive(t + (period + self.eye) / 2, 1 - bit)

    def _drive(self, t, level):
        if self.wave[-1][1] != level:
            self.wave.append((t + self.delay, level))

    def _expire(self, t):
        """The timeout: MA still for timeout_ns ends the cycle and releases SLO."""
        if not self.busy or t < self.t_edge + self.timeout:
            return
        te = self.t_edge + self.timeout
        self.busy = False
        self.cdm.append(1 - self.ma)                            # D2 Fig. 9: the level is the inverted CDM
        if self.fault not in ("stuck_low", "stuck_timeout"):
            self._drive(te, 1)
            self.t_release = te + self.delay
        self._judge(te)

    def _judge(self, t):
        r, f = self.rises, self.falls
        need = 2 + self.ack_clocks + len(self.bits)
        self.cycles.append(len(r))
        if self.fault in ("no_ack", "stuck_low", "no_start"):
            return
        if len(r) < need:
            self.errors.append(f"{t:.0f}: MA stopped after {len(r)} clocks, the frame needs {need}")
        periods = [b - a for a, b in zip(r, r[1:])]
        if periods:
            lo, hi = min(periods), max(periods)
            self.seen["ma_period_ns"] = (lo, hi)
            if hi - lo > 0.5 * self.clock:
                self.errors.append(f"{t:.0f}: MA period not constant inside a cycle ({lo:.1f} to {hi:.1f} ns)")
            if not 1e9 / MA_MAX_HZ - 0.01 <= lo and hi <= 1e9 / MA_MIN_HZ:
                self.errors.append(f"{t:.0f}: MA period {lo:.1f} to {hi:.1f} ns outside 80 kHz to 10 MHz")
            lows = [b - a for a, b in zip(f, r)]
            self.seen["ma_low_ns"] = (min(lows), max(lows))
            if not 0.4 * lo - 0.01 <= min(lows) and max(lows) <= 0.6 * hi + 0.01:
                self.errors.append(f"{t:.0f}: MA duty outside 40 to 60 %")
        self.seen["extra_clocks"] = max(self.seen.get("extra_clocks", 0), len(r) - need)

    # ---- SLO, as the master sees it
    def slo(self, t):
        self._expire(t)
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
        if self.busy:
            return max(t + 1, self.t_edge + self.timeout)
        return None


# ---- the host's side of firmware/biss_c.pasm (its header is the reference)

CRC_POLY, CRC_WIDTH = 0x03, 6
CRCCTRL = CRC_POLY | ((CRC_WIDTH - 1) << 16) | (1 << 20)     # docs/isa.md 6.2: POLY, CRC_W, IN_TAP
NOT_READY, NO_ACK, NO_START = 1, 2, 3


def cycle_word(nbits, cdm=0):
    return (nbits + 6) | (cdm << 8)


def cycle_words(nbits):
    """RX FIFO words of a good cycle: header, data words, trailer."""
    return 1 + (nbits + 8) // 32 + 1 + 1


class Cycle:
    def __init__(self, words, nbits, tack=None, tout=None):
        head = words[0]
        self.code = head & 0xFFFF
        self.ack_ticks = None if tack is None else tack - (head >> 16)
        self.ok = self.code == 0
        if not self.ok:
            assert len(words) == 1, [hex(w) for w in words]
            return
        assert len(words) == cycle_words(nbits), [hex(w) for w in words]
        total = nbits + 8
        v = 0
        for w in words[1:-2]:
            v = (v << 32) | w
        v = (v << (total % 32)) | (words[-2] & ((1 << (total % 32)) - 1))
        self.position = v >> 8
        self.n_err, self.n_warn = (v >> 7) & 1, (v >> 6) & 1
        self.crc_bits = v & 0x3F
        tr = words[-1]
        self.crc_ok = bool(tr & 1)
        self.cds = (tr >> 1) & 1
        self.stuck = bool(tr & 4)
        self.timeout_ticks = None if tout is None else tout - (tr >> 16)
