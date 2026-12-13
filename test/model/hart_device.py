"""A pins-only HART far end: a field device (slave) behind either the digital
side of a modem IC (TXD, RTS in; RXD, CD out) or the FSK line itself (the
chip's square wave in; a comparator's two-level output back). Written from
the description of the protocol, not from any firmware. Host-side helpers for
firmware/hart_master.pasm are at the end (they follow that file's header).

Read (secondary sources; the HART specifications were not read):
  * TI application note SLAAEH0, "A Basic Guide to the HART Protocol"
    (November 2023), https://www.ti.com/lit/pdf/slaaeh0 : 1.3 the FSK signal
    (1200 Hz = 1, 2200 Hz = 0, 1200 bit/s, 833 us per bit); 1.5.2 the byte
    (start bit 0, 8 data bits LSB first, odd parity, stop bit 1); 1.5.3 and
    Table 1-1 the frame (preamble 5..20 bytes 0xFF, start byte, address 1 or
    5 bytes, expansion 0..3, command, byte count, 2 status bytes in a
    response, data, checksum = XOR of all bytes from the start byte to the
    last data byte); Figure 1-10 the start byte (bit 7 long address, bits 6:5
    expansion bytes, bits 2:0 frame type: 010 host to device, 110 device to
    host, 001 burst); Figures 1-11, 1-12 the address (bit 7 primary host,
    bit 6 burst mode).
  * FieldComm Group support article "How is Character Time calculated?",
    https://support.fieldcommgroup.org/support/solutions/articles/8000040648 :
    character time 9.167 ms; slave time-out STO 28 character times
    (256.667 ms); a gap between two characters must be under one character
    time; start of message = two consecutive 0xFF followed by a delimiter.
From memory, not in what was read: the tones' tolerance (1 %); that a device
answers with the address it was called by.

Time scale. `speed` runs everything `speed` times faster than HART: the bit
is 833.33 us / speed and the tones are 1200 and 2200 Hz times speed. The
tests use it to shorten runs (the firmware's dividers are divided by the same
factor); speed 1 is HART.
"""
import bisect

from profibus_device import Decoder

BAUD, F_MARK, F_SPACE = 1200.0, 1200.0, 2200.0
STX, ACK, BACK = 0x02, 0x06, 0x01
STO_CHARS = 28


def check(data):
    c = 0
    for b in data:
        c ^= b
    return c


def frame(delim, addr, cmd, data=b""):
    """Delimiter to check byte. addr: 1 byte (short frame) or 5 (long, delim | 0x80)."""
    body = bytes([delim]) + bytes(addr) + bytes([cmd, len(data)]) + bytes(data)
    return body + bytes([check(body)])


def request(poll, cmd, data=b"", primary=True, long_addr=None):
    """A host-to-device frame (STX), short address unless long_addr (5 bytes) is given."""
    host = 0x80 if primary else 0
    if long_addr is not None:
        a = bytes([host | (long_addr[0] & 0x3F)]) + bytes(long_addr[1:])
        return frame(STX | 0x80, a, cmd, data)
    return frame(STX, [host | (poll & 0x3F)], cmd, data)


def parse(f):
    """A whole frame (delimiter to check byte) as a dict, or a text saying what is wrong."""
    f = bytes(f)
    if len(f) < 5:
        return "too short"
    d = f[0]
    na, ne = (5 if d & 0x80 else 1), (d >> 5) & 3
    if len(f) < 1 + na + ne + 3:
        return "too short"
    bc = f[1 + na + ne + 1]
    if len(f) != 1 + na + ne + 2 + bc + 1:
        return "length"
    if check(f) != 0:
        return "check byte"
    return dict(delim=d, addr=f[1:1 + na], exp=f[1 + na:1 + na + ne], cmd=f[1 + na + ne], data=f[4 + na + ne - 1:-1])


def expected_length(head):
    """Characters of a frame from its first ones, or None if not known yet."""
    if not head:
        return None
    n = 1 + (5 if head[0] & 0x80 else 1) + ((head[0] >> 5) & 3) + 2
    return n + head[n - 1] + 1 if len(head) >= n else None


def char_bits(byte, parity_error=False):
    """Start, 8 data bits LSB first, odd parity, stop."""
    data = [(byte >> i) & 1 for i in range(8)]
    return [0] + data + [(sum(data) & 1) ^ 1 ^ int(parity_error), 1]


def fsk_edges(levels, t_on, t_off, half_mark, half_space, phase=0.0):
    """Edge times of an ideal comparator on a phase-continuous FSK signal that
    is on from t_on to t_off: `levels` is [(t, level)] of the data (1 = mark)
    in time order, the first at or before t_on; `phase` in half cycles (0..1)
    at t_on. Each time the phase passes a whole number, an edge."""
    out, t, ph = [], t_on, phase
    pts = [x for x in levels if x[0] > t_on and x[0] < t_off] + [(t_off, None)]
    lv = [l for tt, l in levels if tt <= t_on][-1]
    for t_next, l_next in pts:
        half = half_mark if lv else half_space
        while t + (1.0 - ph) * half <= t_next + 1e-9:
            t += (1.0 - ph) * half
            ph = 0.0
            out.append(t)
        ph += (t_next - t) / half
        t = t_next
        lv = l_next
    return out


class ToneReader:
    """The far end's own reading of a square FSK wave: half-cycle lengths, the
    data levels behind them and the tones' frequencies. A half cycle whose
    length is neither tone's holds a bit edge; where it lies follows from the
    length (a part of one tone's half cycle and the rest of the other's)."""

    def __init__(self, half_mark, half_space, tol):
        self.hm, self.hs, self.tol = half_mark, half_space, tol
        self.last = None            # time of the last edge
        self.level = None
        self.halves = []            # (t_start, length)
        self.data = [(-1.0, 1)]     # (t, level) of the recovered data: 1 = mark
        self.tone = 1
        self.pure = {1: [], 0: []}  # lengths of the half cycles that are one tone throughout

    def feed(self, t, level):
        if self.level is None:
            self.level = level
            return
        if level == self.level:
            return
        self.level = level
        if self.last is not None and t - self.last < 1.6 * self.hm:
            self._half(self.last, t - self.last)
        self.last = t

    def _half(self, a, length):
        self.halves.append((a, length))
        own, other = (self.hm, self.hs) if self.tone else (self.hs, self.hm)
        if abs(length - own) <= self.tol:
            self.pure[self.tone].append(length)
        elif abs(length - other) <= self.tol:        # the bit edge fell on a zero crossing
            self.tone ^= 1
            self.data.append((a, self.tone))
            self.pure[self.tone].append(length)
        else:                                        # a part f of the old tone's half cycle, then the new tone
            f = (length - other) / (own - other)
            self.tone ^= 1
            self.data.append((a + min(max(f, 0.0), 1.0) * own, self.tone))

    def carrier_end(self, t):
        """True once no edge has come for 1.6 mark half cycles."""
        return self.last is not None and t - self.last > 1.6 * self.hm

    def freq(self, tone):
        """Mean frequency of a tone over its whole half cycles, Hz (None if none seen)."""
        p = self.pure[tone]
        return 1e9 / (2 * sum(p) / len(p)) if p else None

    def jitter(self, tone):
        """Largest distance of a whole half cycle from its ideal length, ns."""
        ideal = self.hm if tone else self.hs
        return max((abs(x - ideal) for x in self.pure[tone]), default=0.0)


class HartDevice:
    """A field device at polling address `poll`. respond(request dict) returns
    the response's data field (status bytes first) or None for silence.
    mode "modem": feed(t, txd, rts); rxd(t), cd(t). mode "fsk": feed(t, fsk
    level); fsk(t) gives the comparator's output.
    `fault` bends the next response: "check", "silent", "no_som" (one 0xFF
    only), ("parity", k), ("gap", k, characters of idle before character k),
    ("cut", n) carrier off after n characters, ("stop", k). Character 0 is the
    delimiter."""

    def __init__(self, poll=0, respond=None, mode="modem", speed=1.0, delay_chars=3.0, preambles=5,
                 phase=0.0, tone_scale=1.0, bit_scale=1.0, cd_delay_bits=3.0):
        self.poll, self.mode, self.speed = poll, mode, speed
        self.respond = respond or (lambda p: bytes(2))
        self.tbit = 1e9 / (BAUD * speed)
        self.tchar = 11 * self.tbit
        self.hm, self.hs = 1e9 / (2 * F_MARK * speed), 1e9 / (2 * F_SPACE * speed)
        self.delay, self.preambles = delay_chars * self.tchar, preambles
        self.phase, self.tone_scale, self.bit_scale = phase, tone_scale, bit_scale
        self.cd_delay = cd_delay_bits * self.tbit
        self.fault = None
        self.errors = []
        self.requests = []          # (t of the delimiter's start bit, frame bytes, parse result, preamble count)
        self.max_gap = 0.0          # largest idle between two request characters, in bits
        self.skew = 0.0             # largest distance of a data edge from its character's bit grid, ns
        self.lead = []              # carrier on to the first start bit, in bits
        self.tail = []              # the last stop bit's end to carrier off, in bits
        self.dec = Decoder(self.tbit, odd=True)
        self.tones = ToneReader(self.hm, self.hs, tol=0.035 * self.hs) if mode == "fsk" else None
        self.fed = 1                # data transitions of self.tones already given to the decoder
        self.chars = []             # characters since the carrier came on
        self.t_on = None            # the master's carrier
        self.rts = 0
        self.t_req_end = None
        self.answer = None          # (t_on, t_off, [(t, level)] data, [edge times] or None)
        self.answers = []           # (t of carrier on, frame bytes as sent)
        self.due = None

    def _err(self, t, text):
        self.errors.append(f"{t / 1e6:.3f} ms: {text}")

    # ------------------------------------------------------------ inputs
    def feed(self, t, a, rts=None):
        if self.mode == "modem":
            if rts != self.rts:
                self.rts = rts
                if rts:
                    self.t_on = t
                else:
                    self._carrier_off(t)
            if self._answering(t) and rts:
                self._err(t, "RTS high while the device answers")
            self.dec.feed(t, a if rts else 1)
        else:
            was = self.tones.last
            self.tones.feed(t, a)
            if self.tones.last != was and self.t_on is None:
                self.t_on = t
            for tt, lv in self.tones.data[self.fed:]:
                self.dec.feed(tt, lv)
            self.fed = len(self.tones.data)
        self._work(t)

    def _carrier_off(self, t):
        if self.t_req_end is not None and self.t_on is not None:
            self.tail.append((t - self.t_req_end) / self.tbit)
        self.t_on = None
        self.chars = []
        if self.tones and self.tones.tone == 0:      # the line idles at mark
            self.tones.tone = 1
            self.tones.data.append((t, 1))

    def _work(self, t):
        ended = self.mode == "fsk" and self.t_on is not None and self.tones.carrier_end(t)
        # the FSK reader knows a level only once the half cycle after it is over (or the carrier is)
        horizon = t if self.mode == "modem" or ended else t - 2.2 * self.hm
        for c in self.dec.advance(horizon):
            if not self.chars and self.t_on is not None:
                self.lead.append((c["t"] - self.t_on) / self.tbit)
            if self.chars:
                gap = (c["t"] - self.chars[-1]["t"]) / self.tbit - 11
                self.max_gap = max(self.max_gap, gap)
                if gap >= 11:
                    self._err(c["t"], f"a gap of {gap:.1f} bits between request characters")
            self.skew = max(self.skew, c["skew"])
            if not (c["start_ok"] and c["parity_ok"] and c["stop_ok"]):
                self._err(c["t"], f"request character {len(self.chars)}: start/parity/stop "
                                  f"{c['start_ok']}/{c['parity_ok']}/{c['stop_ok']}")
            self.chars.append(c)
            self._frame()
        if ended:
            self._carrier_off(self.tones.last)
            self.tones.last = None
        if self.due and t >= self.due[0]:
            self._send(*self.due)
            self.due = None
        if self.answer and t >= self.answer[1] + self.cd_delay + self.tbit:
            self.answer = None

    def _frame(self):
        b = [c["byte"] for c in self.chars]
        npre = 0
        while npre < len(b) and b[npre] == 0xFF:
            npre += 1
        n = expected_length(b[npre:])
        if n is None or len(b) - npre < n:
            return
        chars, f, allc = self.chars[npre:], bytes(b[npre:]), self.chars
        self.chars = []
        t_end = chars[-1]["t"] + 11 * self.tbit
        self.t_req_end = t_end
        p = parse(f)
        self.requests.append((chars[0]["t"], f, p, npre))
        if npre < 5:
            self._err(t_end, f"{npre} preamble bytes (5 to 20)")
        if not isinstance(p, dict):
            self._err(t_end, f"request {f.hex()}: {p}")
            return
        if any(not (c["start_ok"] and c["parity_ok"] and c["stop_ok"]) for c in allc) or npre < 2:
            return
        if p["delim"] & 7 != STX or (len(p["addr"]) == 1 and p["addr"][0] & 0x3F != self.poll):
            return
        data = self.respond(p)
        if self.fault == "silent":
            self.fault = None
            return
        if data is None:
            return
        self.due = (t_end + self.delay, frame((p["delim"] & 0x80) | ACK, p["addr"], p["cmd"], data))

    def _send(self, t0, ans):
        f, ans = self.fault, bytearray(ans)
        self.fault = None
        if f == "check":
            ans[-1] ^= 0x40
        tb = self.tbit * self.bit_scale
        seq = [0xFF] * (1 if f == "no_som" else self.preambles) + list(ans)
        first = len(seq) - len(ans)
        if isinstance(f, tuple) and f[0] == "cut":
            seq = seq[:first + f[1]]
        data, t, level = [(t0 - 1.0, 1)], t0 + tb, 1          # a bit time of mark first
        for i, byte in enumerate(seq):
            k = i - first
            if isinstance(f, tuple) and f[0] == "gap" and f[1] == k:
                t += f[2] * 11 * tb
            bits = char_bits(byte, parity_error=isinstance(f, tuple) and f[0] == "parity" and f[1] == k)
            if isinstance(f, tuple) and f[0] == "stop" and f[1] == k:
                bits[10] = 0
            for lv in bits:
                if lv != level:
                    data.append((t, lv))
                    level = lv
                t += tb
        if level != 1:
            data.append((t, 1))
        t_off = t + tb                                         # and one after
        edges = None
        if self.mode == "fsk":
            edges = fsk_edges(data, t0, t_off, self.hm / self.tone_scale, self.hs / self.tone_scale, self.phase)
        self.answer = (t0, t_off, data, edges)
        self.answers.append((t0, bytes(ans)))

    # ------------------------------------------------------------ outputs
    def _answering(self, t):
        return self.answer is not None and self.answer[0] <= t < self.answer[1]

    def rxd(self, t):
        """Modem mode: the demodulated data the modem IC gives the chip."""
        self._work(t)
        if not self._answering(t):
            return 1
        d = self.answer[2]
        return d[bisect.bisect_right(d, (t, 2)) - 1][1]

    def cd(self, t):
        """Modem mode: carrier detect, cd_delay after the carrier comes and goes."""
        self._work(t)
        return int(self.answer is not None and self.answer[0] + self.cd_delay <= t < self.answer[1] + self.cd_delay)

    def fsk(self, t):
        """FSK mode: the comparator's output (low without a carrier)."""
        self._work(t)
        if not self._answering(t):
            return 0
        return 1 - (bisect.bisect_right(self.answer[3], t) & 1)

    def next_change(self, t):
        cands = [self.dec.pending(), self.due[0] if self.due else None]
        if self.mode == "fsk":
            if self.dec.pending() is not None:
                cands.append(self.dec.pending() + 2.2 * self.hm)
            if self.t_on is not None and self.tones.last is not None:
                cands.append(self.tones.last + 1.6 * self.hm + 1.0)
        if self.answer:
            a = self.answer
            cands += [a[0], a[1], a[0] + self.cd_delay, a[1] + self.cd_delay, a[1] + self.cd_delay + self.tbit]
            seq = a[3] if self.mode == "fsk" else [x[0] for x in a[2]]
            i = bisect.bisect_right(seq, t)
            if i < len(seq):
                cands.append(seq[i])
        cands = [x for x in cands if x is not None and x > t]
        return min(cands) if cands else None


# ---------------------------------------------------------------- host side
# TX FIFO words and reply decoding of firmware/hart_master.pasm (its header is
# the reference).

CRCCTRL = 0x300001          # 1-bit CRC, polynomial 1, fed by IN and OUT: the parity
EXPECT = 1 << 13
ST_PARITY, ST_FRAMING, ST_CUT, ST_CHECK, ST_BUSY, ST_NO_SOM, ST_OVERFLOW, ST_NO_CARRIER = (1 << k for k in range(8, 16))
TB = 64
CLKDIV_UART = 625.0         # 48 MHz / (1200 * 64)
CLKDIV_FSK = 39.0625        # both FSK cores: 1228800 ticks per second


def request_words(f, preambles=5, expect=True):
    """Words for a frame built by request() or frame(): the check byte is left
    to the firmware."""
    body = bytes(f[:-1])
    words = [len(body) | (preambles << 8) | (EXPECT if expect else 0)]
    for i in range(0, len(body), 4):
        words.append(int.from_bytes(body[i:i + 4].ljust(4, b"\0"), "little"))
    return words


def defines(txd, rts, rxd, cd, done=0, hunt=40):
    return {"TXD": txd, "RTS": rts, "RXD": rxd, "CD": cd, "TB": TB, "STO": STO_CHARS * 11 * TB,
            "GAP": 11 * TB + TB // 2, "HUNT": hunt, "DONE": done}


def response(words):
    """(status word, the characters from the delimiter on) from one transaction's RX FIFO words."""
    st = words[-1]
    n = st & 0xFF
    data = bytearray()
    for i, w in enumerate(words[:-1]):
        k = min(4, n - 4 * i)
        b = w.to_bytes(4, "little")
        data += b[:4] if k == 4 else b[4 - k:]
    return st, bytes(data)
