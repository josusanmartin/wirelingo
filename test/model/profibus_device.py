"""A pins-only PROFIBUS far end: a character decoder for the bus and a passive
station (slave) that checks a request and answers it. Written from the
description of the protocol, not from any firmware. Host-side helpers for
firmware/profibus_fdl.pasm are at the end (they follow that file's header).

Read (a secondary source; IEC 61158 / EN 50170 was not read): M. Felser,
PROFIBUS Manual, https://www.felser.ch/profibus-manual/
  * "UART coding" (uart_codierung.html): start bit 0, 8 data bits, even
    parity, stop bit 1; 11 bits per byte; idle is 1; at least 33 bits of idle
    (SYN) before each request; no idle between the characters of a telegram;
    the receiver checks start bit, stop bit and parity of each character.
  * "Telegram formats" (telegrammformate.html): SD1 0x10, SD2 0x68, SD3 0xA2,
    SD4 0xDC, ED 0x16, SC 0xE5 and the five layouts; variable length 4..249.
  * "Checksum" (pruefsumme.html): the arithmetic sum of DA, SA, FC (and the
    PDU for SD2 and SD3), without SD or ED, carries disregarded.
  * "Time relationships" (zeitverhaeltnisse.html): the response begins no
    sooner than min TSDR (11 bits) and no later than max TSDR (60 bits up to
    187.5 kbit/s, 100 at 500 k, 150 at 1.5 M, 250, 450, 800 above); the master
    waits TSL (100, 200, 300, 400, 600, 1000 bits).
From memory, not in the pages read: data bits are sent least significant
first (ordinary UART order); LE counts DA, SA, FC and the data bytes.
What a real station does with a request that breaks a rule is not in the
pages read either; this model records the error and does not answer.

Everything here sees only levels: feed(t_ns, tx, de) is the master's driver
input and enable; the bus level is `tx` while `de` is high, the station's
driver while it answers, else idle 1. drive(t_ns) gives (level, driving) of
the station's driver; bus(t_ns) the level every receiver sees; next_change
when to look again.
"""
import bisect

SD1, SD2, SD3, SD4, ED, SC = 0x10, 0x68, 0xA2, 0xDC, 0x16, 0xE5
MIN_TSDR, TSYN = 11, 33
MAX_TSDR = {9600: 60, 19200: 60, 45450: 60, 93750: 60, 187500: 60, 500000: 100, 1500000: 150,
            3000000: 250, 6000000: 450, 12000000: 800}
TSL = {9600: 100, 19200: 100, 45450: 100, 93750: 100, 187500: 100, 500000: 200, 1500000: 300,
       3000000: 400, 6000000: 600, 12000000: 1000}


def fcs(data):
    return sum(data) & 0xFF


def sd1(da, sa, fc):
    return bytes([SD1, da, sa, fc, fcs([da, sa, fc]), ED])


def sd2(da, sa, fc, du):
    body = bytes([da, sa, fc]) + bytes(du)
    assert 4 <= len(body) <= 249
    return bytes([SD2, len(body), len(body), SD2]) + body + bytes([fcs(body), ED])


def sd3(da, sa, fc, du):
    assert len(du) == 8
    body = bytes([da, sa, fc]) + bytes(du)
    return bytes([SD3]) + body + bytes([fcs(body), ED])


def sd4(da, sa):
    return bytes([SD4, da, sa])


def expected_length(head):
    """Total characters of a frame from its first characters, None if not yet
    known, 0 if the start delimiter is not one."""
    if not head:
        return None
    if head[0] == SC:
        return 1
    if head[0] == SD1:
        return 6
    if head[0] == SD3:
        return 14
    if head[0] == SD4:
        return 3
    if head[0] == SD2:
        return head[1] + 6 if len(head) >= 2 else None
    return 0


def parse(frame):
    """A complete frame as a dict, or a text saying what is wrong with it."""
    f = bytes(frame)
    if not f:
        return "empty"
    if f == bytes([SC]):
        return dict(kind="SC")
    if f[0] == SD4:
        return dict(kind="SD4", da=f[1], sa=f[2]) if len(f) == 3 else "token length"
    if f[0] == SD1 and len(f) == 6:
        body = f[1:4]
    elif f[0] == SD3 and len(f) == 14:
        body = f[1:12]
    elif f[0] == SD2 and len(f) >= 10:
        if f[1] != f[2]:
            return "LE != LEr"
        if not 4 <= f[1] <= 249:
            return "LE out of range"
        if f[3] != SD2:
            return "second SD2 missing"
        if len(f) != f[1] + 6:
            return "length"
        body = f[4:4 + f[1]]
    else:
        return "start delimiter or length"
    if f[-1] != ED:
        return "ED"
    if f[-2] != fcs(body):
        return "FCS"
    return dict(kind={SD1: "SD1", SD2: "SD2", SD3: "SD3"}[f[0]], da=body[0], sa=body[1], fc=body[2], du=bytes(body[3:]))


def char_bits(byte, parity_error=False):
    """The 11 levels of a character: start, 8 data bits LSB first, even parity, stop."""
    data = [(byte >> i) & 1 for i in range(8)]
    par = sum(data) & 1
    return [0] + data + [par ^ int(parity_error), 1]


class Decoder:
    """8E1 (or 8O1) characters from the levels of one line, sampled at mid-bit from each
    start edge. chars: dicts t (start edge, ns), byte, parity_ok, stop_ok,
    skew (the largest distance of an edge inside the character from the bit
    grid its start edge sets, ns)."""

    def __init__(self, tbit, odd=False):
        self.tbit = tbit
        self.odd = odd                  # odd parity (HART) instead of even
        self.edges = [(-1.0, 1)]        # (t, level)
        self.chars = []
        self.start = None               # start edge of the character in progress
        self.free_from = 0.0            # a start edge counts from here on
        self.scan = 1                   # next edge to look at for a start

    def level_at(self, t):
        i = bisect.bisect_right(self.edges, (t, 2)) - 1
        return self.edges[max(i, 0)][1]

    def feed(self, t, level):
        if level != self.edges[-1][1]:
            self.edges.append((t, level))

    def advance(self, t):
        """Decode every character whose stop bit's middle is at or before t."""
        new = []
        while True:
            if self.start is None:
                while self.scan < len(self.edges):
                    te, lv = self.edges[self.scan]
                    self.scan += 1
                    if lv == 0 and te >= self.free_from:
                        self.start = te
                        break
                if self.start is None:
                    # a line still low at free_from (a framing error): the next fall after it rises
                    return new
            end = self.start + 10.5 * self.tbit
            if t < end:
                return new
            lv = [self.level_at(self.start + (k + 0.5) * self.tbit) for k in range(11)]
            byte = sum(b << i for i, b in enumerate(lv[1:9]))
            skew = 0.0
            for te, _ in self.edges:
                if self.start < te < end:
                    d = (te - self.start) % self.tbit
                    skew = max(skew, min(d, self.tbit - d))
            c = dict(t=self.start, byte=byte, start_ok=lv[0] == 0, parity_ok=(sum(lv[1:10]) & 1) == int(self.odd),
                     stop_ok=lv[10] == 1, skew=skew)
            self.chars.append(c)
            new.append(c)
            self.free_from = end
            self.start = None

    def pending(self):
        """When the character in progress will be decodable, or None."""
        return None if self.start is None else self.start + 10.5 * self.tbit


class Station:
    """A passive station at `addr`. `respond(request dict)` returns the bytes
    of its answer (or None for silence). `fault` bends the next answer:
    "fcs", "ed", "le", "silent", ("parity", k), ("gap", k, bits) an idle
    before character k, ("short", n) only the first n characters,
    ("stop", k) a low stop bit on character k."""

    def __init__(self, addr, respond, bit_rate=1_500_000, tsdr=MIN_TSDR, tx_bit_scale=1.0):
        self.addr, self.respond = addr, respond
        self.tbit = 1e9 / bit_rate
        self.tsdr = tsdr
        self.tx_tbit = self.tbit * tx_bit_scale     # the station's own bit clock, if it is off
        self.fault = None
        self.dec = Decoder(self.tbit)               # what the bus carries while the master drives
        self.errors = []
        self.requests = []          # (t_ns of the first start edge, bytes, parse result)
        self.tsyn = []              # idle before each request's first start bit, in bits
        self.gaps = []              # start-to-start of consecutive request characters less 11 bits, ns
        self.skew = 0.0             # the largest edge distance from the bit grid in a request, ns
        self.de_lead = []           # DE rise to the first start edge, ns
        self.de_lag = []            # the last stop bit's end to DE fall, ns (negative: released early)
        self.contention = 0         # looks at the pads with both drivers on
        self.buf = []               # characters of the request in progress
        self.broken = False         # idle seen inside it
        self.tx = None              # (t0, t1, edges) of the answer being sent
        self.answers = []           # (t0, bytes as sent)
        self.due = None             # (t, answer bytes) scheduled
        self.idle_since = 0.0
        self.tx_level, self.de = 1, 0
        self.t_de_rise = None
        self.t_req_end = None       # end of the last stop bit of the last request

    def _err(self, t, text):
        self.errors.append(f"{t:.0f} ns: {text}")

    # ------------------------------------------------------------ inputs
    def feed(self, t, tx, de):
        if de != self.de:
            self.de = de
            if de:
                self.t_de_rise = t
            elif self.t_req_end is not None:
                self.de_lag.append(t - self.t_req_end)
        self.tx_level = tx
        if de and self._driving(t):
            self.contention += 1
        self.dec.feed(t, tx if de else 1)
        self._work(t)

    def _work(self, t):
        for c in self.dec.advance(t):
            if not self.buf:
                self.tsyn.append((c["t"] - self.idle_since) / self.tbit)
                if self.t_de_rise is not None:
                    self.de_lead.append(c["t"] - self.t_de_rise)
                if c["t"] - self.idle_since < TSYN * self.tbit - 1e-6:
                    self._err(c["t"], f"request after {(c['t'] - self.idle_since) / self.tbit:.1f} bits of idle (< 33)")
            else:
                gap = c["t"] - self.buf[-1]["t"] - 11 * self.tbit
                self.gaps.append(gap)
                if abs(gap) > 0.05 * self.tbit:
                    self.broken = True
                    self._err(c["t"], f"{gap / self.tbit:+.2f} bits of idle between characters of a request")
            self.skew = max(self.skew, c["skew"])
            if not (c["start_ok"] and c["parity_ok"] and c["stop_ok"]):
                self._err(c["t"], f"request character {len(self.buf)}: start/parity/stop "
                                  f"{c['start_ok']}/{c['parity_ok']}/{c['stop_ok']}")
            self.buf.append(c)
            n = expected_length([x["byte"] for x in self.buf])
            if n == 0:
                self._err(c["t"], f"unknown start delimiter {c['byte']:#04x}")
            if n is not None and len(self.buf) >= max(n, 1):
                self._request(self.buf)
                self.buf = []
        if self.due and t >= self.due[0]:
            self._send(*self.due)
            self.due = None
        if self.tx and t >= self.tx[1]:
            self.idle_since = self.tx[1]
            self.tx = None

    def _request(self, chars):
        frame = bytes(c["byte"] for c in chars)
        t_end = chars[-1]["t"] + 11 * self.tbit
        self.t_req_end = self.idle_since = t_end
        p = parse(frame)
        self.requests.append((chars[0]["t"], frame, p))
        if not isinstance(p, dict):
            self._err(t_end, f"request {frame.hex()}: {p}")
            return
        broken, self.broken = self.broken, False
        if broken or any(not (c["start_ok"] and c["parity_ok"] and c["stop_ok"]) for c in chars):
            return
        if p["kind"] in ("SD4", "SC") or p["da"] & 0x7F != self.addr:
            return
        ans = self.respond(p)
        if self.fault == "silent":
            self.fault = None
            return
        if ans is None:
            return
        self.due = (t_end + self.tsdr * self.tbit, bytes(ans))

    def _send(self, t0, ans):
        f, ans = self.fault, bytearray(ans)
        self.fault = None
        if f == "fcs":
            ans[-2] ^= 0x01
        elif f == "ed":
            ans[-1] = 0x17
        elif f == "le":
            ans[2] ^= 0x10
        if isinstance(f, tuple) and f[0] == "short":
            ans = ans[:f[1]]
        edges, t, level = [], t0, 1
        for k, b in enumerate(ans):
            if isinstance(f, tuple) and f[0] == "gap" and f[1] == k:
                t += f[2] * self.tx_tbit
            bits = char_bits(b, parity_error=isinstance(f, tuple) and f[0] == "parity" and f[1] == k)
            if isinstance(f, tuple) and f[0] == "stop" and f[1] == k:
                bits[10] = 0
            for lv in bits:
                if lv != level:
                    edges.append((t, lv))
                    level = lv
                t += self.tx_tbit
        if level != 1:
            edges.append((t, 1))
        self.tx = (t0 - 0.5 * self.tbit, t, edges)      # driver on half a bit before the start bit
        self.answers.append((t0, bytes(ans)))

    # ------------------------------------------------------------ outputs
    def _driving(self, t):
        return self.tx is not None and self.tx[0] <= t < self.tx[1]

    def drive(self, t):
        """(level, driving) of the station's driver at time t."""
        self._work(t)
        if not self._driving(t):
            return 1, 0
        i = bisect.bisect_right(self.tx[2], (t, 2)) - 1
        return (self.tx[2][i][1] if i >= 0 else 1), 1

    def bus(self, t):
        """The level every receiver sees: the master's driver, the station's, or idle."""
        if self.de:
            return self.tx_level
        lv, on = self.drive(t)
        return lv if on else 1

    def next_change(self, t):
        cands = [self.dec.pending(), self.due[0] if self.due else None]
        if self.tx:
            cands.append(self.tx[0])
            cands.append(self.tx[1])
            i = bisect.bisect_right(self.tx[2], (t, 2))
            if i < len(self.tx[2]):
                cands.append(self.tx[2][i][0])
        cands = [x for x in cands if x is not None and x > t]
        return min(cands) if cands else None


# ---------------------------------------------------------------- host side
# TX FIFO words and reply decoding of firmware/profibus_fdl.pasm (its header
# is the reference).

CRCCTRL = 0x300001          # 1-bit CRC, polynomial 1, fed by IN and OUT: the parity
EXPECT = 1 << 12
ST_PARITY, ST_FRAMING, ST_SHORT, ST_FCS, ST_ED, ST_SD, ST_OVERFLOW, ST_NO_RESPONSE = (1 << k for k in range(8, 16))


def request_words(frame, expect=True):
    """Words for a complete frame (as sd1(), sd2(), sd3(), sd4() build it):
    the header, then the bytes without FCS and ED, 4 per word."""
    f = bytes(frame)
    if f[0] == SD4:
        raw, body, send = 3, 0, f
    else:
        raw = 4 if f[0] == SD2 else 1
        send = f[:-2]
        body = len(send) - raw
    words = [body | (raw << 8) | (EXPECT if expect else 0)]
    for i in range(0, len(send), 4):
        words.append(int.from_bytes(send[i:i + 4].ljust(4, b"\0"), "little"))
    return words


def defines(tb=32, tsl_bits=300, tx=8, de=9, rx=16, done=0):
    # TSYN: 33 bits of idle plus the 9 high bits a character can end with (the firmware's header)
    return {"TX": tx, "DE": de, "RX": rx, "TB": tb, "TSYN": (TSYN + 9) * tb, "TSL": tsl_bits * tb, "GAP": tb,
            "DONE": done}


def response(words):
    """(status word, the characters received) from one message cycle's RX FIFO words."""
    st = words[-1]
    n = st & 0xFF
    data = bytearray()
    for i, w in enumerate(words[:-1]):
        k = min(4, n - 4 * i)
        b = w.to_bytes(4, "little")
        data += b[:4] if k == 4 else b[4 - k:]
    return st, bytes(data)
