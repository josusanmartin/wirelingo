"""Modbus ASCII far end and host-side helpers, written from the specification
and not from the firmware: MODBUS over Serial Line Specification and
Implementation Guide V1.02 (modbus.org), 2.5.2 "ASCII Transmission Mode",
2.5.2.1 framing, 2.5.2.2 and 6.2.1 LRC, 3.2 data signalling rates.

What the specification fixes and this file checks or produces:
  * a character is 10 bits: start, 7 data bits least significant first, one
    parity bit (even unless configured), one stop bit;
  * a frame is ':' (0x3A), then two characters '0'-'9' 'A'-'F' per byte, high
    nibble first, for address, function, data and LRC, then CR LF;
  * LRC: the bytes from the address to the last data byte are added without
    carry and the sum is two's-complemented; a receiver adding every byte and
    the LRC gets 0;
  * characters of one frame may be up to 1 s apart;
  * a transmitter keeps its rate within 1 %, a receiver accepts 2 % (3.2).

The far end sees pad levels only: feed(t_ns, tx, de) for every sample of the
host's pins, rx(t_ns) for the level it drives back. It is a server that
answers function 3 (read holding registers) and 6 (write single register),
replies with an exception to any other function, and stays silent on a frame
it cannot accept, as a server must. `fault` makes it break one rule in its
reply, to see that the firmware reports it.
"""

BITS = 10                         # start, 7 data, parity, stop
TX_RATE_TOL = 0.01                # 3.2: "better than 1% in transmission situation"
RX_RATE_TOL = 0.02                # 3.2: "must accept an error of 2% in reception situation"
MAX_GAP_NS = 1e9                  # 2.5.2.1: intervals of up to one second between characters


def lrc(data):
    return (-sum(data)) & 0xFF


def encode_frame(data, lowercase=False):
    """The characters of a frame for the bytes `data` (address, function, data): LRC and delimiters added."""
    body = bytes(data) + bytes([lrc(data)])
    text = body.hex() if lowercase else body.hex().upper()
    return b":" + text.encode() + b"\r\n"


def parse_frame(chars):
    """(bytes without the LRC, errors) from the characters of one frame."""
    errors = []
    if not chars.startswith(b":"):
        return None, ["no ':' at the start"]
    if not chars.endswith(b"\r\n"):
        return None, ["no CR LF at the end"]
    text = chars[1:-2]
    if len(text) % 2:
        errors.append("odd number of characters")
    if any(c not in b"0123456789ABCDEF" for c in text):
        errors.append("a character outside 0-9 A-F")
        return None, errors
    body = bytes(int(text[i:i + 2], 16) for i in range(0, len(text) - 1, 2))
    if len(body) < 3:
        errors.append("shorter than address, function and LRC")
    if sum(body) & 0xFF:
        errors.append("LRC")
    return body[:-1], errors


def char_levels(c, parity=0):
    """The 10 levels of one character on the wire."""
    data = [(c >> i) & 1 for i in range(7)]
    return [0] + data + [(sum(data) + parity) & 1] + [1]


class UartRx:
    """An asynchronous receiver that works on time: it samples every bit at its
    middle, counted from the start edge, and keeps each edge's distance from
    the bit grid so that the sender's rate can be judged."""

    def __init__(self, bit_ns, parity=0):
        self.bit, self.parity = bit_ns, parity
        self.level = 1
        self.t0 = None            # start edge of the character in progress
        self.n = 0                # samples taken of it
        self.samples = []
        self.chars = []           # (t_start, value, parity ok, stop ok)
        self.grid = []            # (bit position, edge time - grid time) for every edge inside a character
        self.ends = []            # end of each character's stop bit

    def feed(self, t, level):
        while self.t0 is not None and t >= self.t0 + (self.n + 0.5) * self.bit:
            self.samples.append(self.level)
            self.n += 1
            if self.n == BITS:
                s = self.samples
                value = sum(b << i for i, b in enumerate(s[1:8]))
                self.chars.append((self.t0, value, (sum(s[1:9]) & 1) == self.parity, s[9] == 1))
                self.ends.append(self.t0 + BITS * self.bit)
                self.t0, self.n, self.samples = None, 0, []
        if level != self.level:
            if self.t0 is None:
                if level == 0:
                    self.t0 = t
            else:
                k = round((t - self.t0) / self.bit)
                self.grid.append((k, t - self.t0 - k * self.bit))
            self.level = level

    def text(self):
        return bytes(c[1] for c in self.chars)


class Server:
    """A Modbus ASCII server on the far side of an RS-485 transceiver."""

    def __init__(self, baud=19200, address=0x11, parity=0, clock_ns=1000 / 48, turnaround_ns=None,
                 fault=None, rate_error=0.0, gap_ns=0.0, gap_at=None):
        self.bit = 1e9 / baud
        self.address, self.parity, self.clock = address, parity, clock_ns
        self.turn = 2 * self.bit if turnaround_ns is None else turnaround_ns
        self.fault, self.rate_error, self.gap_ns, self.gap_at = fault, rate_error, gap_ns, gap_at
        self.reg = {i: (0xA5C3 * (i + 1) + 0x0B0F) & 0xFFFF for i in range(16)}
        self.rx_uart = UartRx(self.bit, parity)
        self.errors, self.requests, self.replies = [], [], []
        self.tx_edges = []        # (t, level) of the host's TX
        self.de_edges = []
        self.wave = []            # (t, level) this end drives on the host's RX
        self.seen = {}
        self._tx = 1
        self._de = 0
        self._done = 0            # characters already judged

    # ---- the wire, from the host
    def feed(self, t, tx, de):
        if de != self._de:
            self.de_edges.append((t, de))
            self._de = de
        if tx != self._tx:
            self.tx_edges.append((t, tx))
            if not de:
                self.errors.append(f"{t:.0f}: TX moved with the driver off")
            self._tx = tx
        if not de and self.rx_uart.t0 is not None and t < self.rx_uart.t0 + BITS * self.bit - self.clock:
            self.errors.append(f"{t:.0f}: driver released inside a character")
        u = self.rx_uart
        u.feed(t, tx if de else 1)
        chars = u.text()
        if len(chars) > self._done and chars.endswith(b"\r\n"):
            start = chars.rfind(b":", self._done)
            frame = chars[start:] if start >= 0 else chars[self._done:]
            self._judge(t, frame, len(chars) - len(frame))
            self._done = len(chars)

    def _judge(self, t, frame, first):
        u = self.rx_uart
        mine = u.chars[first:]
        if not all(p for _, _, p, _ in mine):
            self.errors.append(f"{t:.0f}: parity error in the request")
            return
        if not all(s for _, _, _, s in mine):
            self.errors.append(f"{t:.0f}: framing error in the request")
            return
        body, errs = parse_frame(frame)
        if errs:
            self.errors += [f"{t:.0f}: request: {e}" for e in errs]
            return
        gaps = [b[0] - a for a, b in zip(u.ends[first:], mine[1:])]
        if gaps:
            self.seen["max_gap_ns"] = max(self.seen.get("max_gap_ns", 0), max(gaps))
            if max(gaps) > MAX_GAP_NS:
                self.errors.append(f"{t:.0f}: characters more than 1 s apart")
            if min(gaps) < -self.clock:
                self.errors.append(f"{t:.0f}: a character started inside the stop bit before it")
        # the sender's rate: every edge inside a character against the start edge's grid
        worst = max((abs(d) / (k * self.bit) for k, d in u.grid if k), default=0.0)
        slack = max((abs(d) - self.clock for k, d in u.grid if k), default=0.0)
        self.seen["rate_error"] = max(self.seen.get("rate_error", 0.0), worst)
        spans = [(k * self.bit + d) / k for k, d in u.grid if k >= 8]      # a bit time, over 8 or 9 bits of one character
        if spans:
            lo, hi = self.seen.get("bit_ns", (spans[0], spans[0]))
            self.seen["bit_ns"] = (min(lo, *spans), max(hi, *spans))
        self.seen["grid_ns"] = max(self.seen.get("grid_ns", 0.0), max((abs(d) for _, d in u.grid), default=0.0))
        if any(abs(d) > TX_RATE_TOL * k * self.bit + self.clock for k, d in u.grid if k):
            self.errors.append(f"{t:.0f}: an edge more than 1 % off the bit grid (slack {slack:.0f} ns)")
        u.grid.clear()
        self.requests.append(body)
        if body[0] == 0:
            self._execute(body)       # a broadcast is executed and not answered
            return
        if body[0] != self.address:
            return
        reply = self._execute(body)
        self.replies.append(reply)
        self._send(t + self.turn, reply)

    def _execute(self, body):
        fn = body[1]
        if fn == 3 and len(body) == 6:
            first, count = int.from_bytes(body[2:4], "big"), int.from_bytes(body[4:6], "big")
            if 1 <= count <= 125 and first + count <= len(self.reg):
                data = b"".join(self.reg[first + i].to_bytes(2, "big") for i in range(count))
                return bytes([body[0], 3, len(data)]) + data
            return bytes([body[0], 0x83, 2])
        if fn == 6 and len(body) == 6:
            a = int.from_bytes(body[2:4], "big")
            if a < len(self.reg):
                self.reg[a] = int.from_bytes(body[4:6], "big")
                return bytes(body)
            return bytes([body[0], 0x86, 2])
        return bytes([body[0], fn | 0x80, 1])

    # ---- the wire, to the host
    def _send(self, t, reply):
        f = self.fault
        chars = bytearray(encode_frame(reply, lowercase=(f == "lowercase")))
        if f == "silent":
            return
        if f == "lrc":
            chars[-3] = ord("0") if chars[-3] != ord("0") else ord("1")
        if f == "no_lf":
            chars[-1] = ord("X")
        if f == "odd":
            del chars[3]
        if f == "bad_char":
            chars[4] = ord("G")
        if f == "restart":                # half a frame, then the whole one (2.5.2.1's receive diagram)
            chars = chars[:7] + chars
        if f == "restart_after_cr":
            chars = chars[:-1] + chars
        if f == "noise_first":            # characters before any ':' are not a frame
            chars = bytearray(b"\x7fU") + chars
        if f == "cut":
            chars = chars[:9]
        bit = self.bit * (1 + self.rate_error)
        level = 1
        self.wave_start = t
        for i, c in enumerate(chars):
            levels = char_levels(c, self.parity)
            if f == "parity" and i == 5:
                levels[8] ^= 1
            if f == "stop" and i == 5:
                levels[9] = 0
            for k, b in enumerate(levels):
                if b != level:
                    self.wave.append((t + k * bit, b))
                    level = b
            t += BITS * bit
            if f == "stop" and i == 5:
                self.wave.append((t, 1))
                level = 1
                t += bit
            if self.gap_at == i:
                t += self.gap_ns
        self.reply_end = t

    def rx(self, t):
        level = 1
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


# ---- the host's side of firmware/modbus_ascii.pasm (its header is the reference)

ST_PAR, ST_FRAME, ST_BAD, ST_LOST, ST_HUNT, ST_END = 4, 8, 16, 32, 64, 128
WHY = {0: "delimited", 1: "no response", 2: "silence", 3: "CR without LF"}
GOOD, RESTART = 8, 4


def request_words(data, expect=True):
    """TX FIFO words for the bytes `data` (address, function, data; no LRC)."""
    data = bytes(data)
    assert 1 <= len(data) <= 255
    pad = data + bytes(-len(data) % 4)
    return [len(data) | (int(expect) << 8)] + [int.from_bytes(pad[i:i + 4], "big") for i in range(0, len(pad), 4)]


class Response:
    """What the RX FIFO words of one response say."""

    def __init__(self, words):
        assert words and (words[-1] >> 7) & 1 and ((words[-1] >> 16) & 7) != RESTART, [hex(w) for w in words]
        for i, w in enumerate(words[:-1]):          # a ':' inside the frame: forget what came before
            if (w >> 7) & 1:
                assert ((w >> 16) & 15) == RESTART, hex(w)
                self.restarted = True
                words = words[i + 1:]
                break
        else:
            self.restarted = False
        if any((w >> 7) & 1 for w in words[:-1]):
            return self.__init__(words) or None      # more than one restart
        end = words[-1]
        self.status = end & 0xFFFF
        self.why = (end >> 16) & 7
        self.good = bool((end >> 19) & 1)
        k = end & 3
        nibbles = [n for w in words[:-1] for n in ((w >> 28) & 15, (w >> 24) & 15, (w >> 20) & 15, (w >> 16) & 15)]
        nibbles += [(end >> (20 + 4 * (k - 1 - i))) & 15 for i in range(k)]
        self.half = len(nibbles) & 1
        self.data = bytes(nibbles[i] << 4 | nibbles[i + 1] for i in range(0, len(nibbles) - 1, 2))
        self.sum = (end >> 8) & 0xFF
        self.parity_error = bool(end & ST_PAR)
        self.framing_error = bool(end & ST_FRAME)
        self.bad_char = bool(end & ST_BAD)
        self.lost = bool(end & ST_LOST)
        self.no_colon = bool(end & ST_HUNT)

    @property
    def body(self):
        """Address, function and data of a good frame (the LRC byte dropped)."""
        return self.data[:-1]
