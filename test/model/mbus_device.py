"""An M-Bus slave behind a level converter, as the converter's two logic pins
see it, written from "The M-Bus: A Documentation" (M-Bus Usergroup), chapter
5 "Data Link Layer": 5.1 transmission parameters, 5.2 telegram formats, 5.3
meaning of the fields, 5.4 communication process, 5.5 FCB/FCV. Not written
from the firmware. EN 13757-2 itself was not read (it is not free).

The master's TX is fed in as level changes; the slave's answer comes back as
the level of the converter's RX output. Characters are 8E1, least significant
bit first, idle = mark = 1.

    dev.feed(t_ns, tx_level)       on every change of the master's TX
    dev.drive(t_ns) -> rx_level
    dev.next_change(t_ns)          when the model needs to be looked at again

What it checks on the master (violations in .errors, measurements in .seen):
    every edge of a character on the bit grid of its start edge (grid_ns)
    11-bit characters with no pause between them inside a telegram
        (pause_ns: start edge to start edge, minus 11 bit times)
    parity, stop bits, start/stop characters, both L fields, the checksum
What it does as a slave (5.4): answers a valid telegram addressed to it (or to
254) after `reply_bits` bit times (the document allows 11 .. 330 + 50 ms);
SND_NKE and SND_UD with E5, REQ_UD2 with a RSP_UD long frame; nothing for
address 255 or for a faulty telegram. Faults it can inject in its answer:
`fault` = "cs" (wrong checksum), "parity" (one character's parity bit),
"stop" (a character's stop bit low), "l" (second L differs), "end" (last
character not 16h), "cut" (stops after `fault_at` characters), "none".
"""
import bisect

E5, START_SHORT, START_LONG, STOP = 0xE5, 0x10, 0x68, 0x16
SND_NKE, RSP_UD = 0x40, 0x08


def checksum(bs):
    return sum(bs) & 0xFF


def short_frame(c, a):
    return bytes([START_SHORT, c, a, checksum([c, a]), STOP])


def long_frame(c, a, ci, data=b""):
    body = bytes([c, a, ci]) + bytes(data)
    return bytes([START_LONG, len(body), len(body), START_LONG]) + body + bytes([checksum(body), STOP])


def char_bits(b, parity_flip=False, stop=1):
    """The 11 line levels of one character."""
    d = [(b >> i) & 1 for i in range(8)]
    return [0] + d + [(sum(d) & 1) ^ parity_flip, stop]


class MbusSlave:
    def __init__(self, addr=1, baud=2400, reply_bits=11.0, baud_err=0.0, echo=False, echo_ns=2000.0,
                 fault=None, fault_at=0, data=b"\x78\x56\x34\x12", pause_bits=0.0):
        self.addr, self.baud = addr, baud
        self.tbit = 1e9 / baud                      # the master's nominal bit, ns
        self.tslave = self.tbit / (1.0 + baud_err)  # this slave's own bit
        self.reply_bits, self.echo, self.echo_ns = reply_bits, echo, echo_ns
        self.fault, self.fault_at, self.data = fault, fault_at, bytes(data)
        self.pause_bits = pause_bits                # extra mark between this slave's characters
        self.tx = [(0.0, 1)]                        # the master's TX: (t, level)
        self.out = [(0.0, 1)]                       # this slave's contribution to RX
        self.char_t = None                          # start edge of the character being received
        self.char_end = 0.0
        self.buf, self.buf_t = [], []
        self.requests, self.replies = [], []        # (t_end, bytes), (t_start, bytes)
        self.errors, self.seen = [], {}
        self.access, self.last_fcb, self.last_reply = 0, None, None
        self.user_data = None
        self.prev_start = None

    # ------------------------------------------------------------ plumbing
    @staticmethod
    def _level(edges, t):
        i = bisect.bisect_right(edges, (t, 2)) - 1
        return edges[max(i, 0)][1]

    def _note(self, name, v, big=True):
        v = round(v, 3)
        if name not in self.seen or (v > self.seen[name] if big else v < self.seen[name]):
            self.seen[name] = v

    def feed(self, t, level):
        self._advance(t)
        if level != self.tx[-1][1]:
            self.tx.append((t, level))
            if not level and self.char_t is None and t >= self.char_end - 0.25 * self.tbit:
                self.char_t = t

    def drive(self, t):
        self._advance(t)
        v = self._level(self.out, t)
        if self.echo:
            v &= self._level(self.tx, t - self.echo_ns)
        return v

    def next_change(self, t):
        self._advance(t)
        cand = []
        i = bisect.bisect_right(self.out, (t, 2))
        if i < len(self.out):
            cand.append(self.out[i][0])
        if self.echo:
            i = bisect.bisect_right(self.tx, (t - self.echo_ns, 2))
            if i < len(self.tx):
                cand.append(self.tx[i][0] + self.echo_ns)
        if self.char_t is not None:
            cand.append(self.char_t + 10.6 * self.tbit)
        return min(cand) if cand else None

    def _advance(self, t):
        if self.char_t is not None and t >= self.char_t + 10.5 * self.tbit:
            self._char(self.char_t)

    # ------------------------------------------------------------ the master's characters
    def _char(self, t0):
        T = self.tbit
        bits = [self._level(self.tx, t0 + (k + 0.5) * T) for k in range(11)]
        byte = sum(b << i for i, b in enumerate(bits[1:9]))
        ok = bits[0] == 0 and (sum(bits[1:10]) & 1) == 0 and bits[10] == 1
        if not ok:
            self.errors.append(f"character at {t0:.0f}: bits {bits}")
        for te, _ in self.tx[bisect.bisect_left(self.tx, (t0, 0)):]:
            if te > t0 + 10.5 * T:
                break
            k = round((te - t0) / T)
            self._note("grid_ns", abs(te - t0 - k * T))
        if self.buf and self.prev_start is not None:
            pause = t0 - self.prev_start - 11 * T
            self._note("pause_ns", pause)
            if pause > 22 * T:                      # not one telegram any more
                self.errors.append(f"telegram abandoned after {bytes(self.buf).hex()}")
                self.buf, self.buf_t = [], []
        self.prev_start = t0
        self.char_t, self.char_end = None, t0 + 11 * T
        self.buf.append(byte if ok else -1)
        self.buf_t.append(t0)
        self._frame()

    def _frame(self):
        b = self.buf
        if b[0] == START_SHORT:
            need = 5
        elif b[0] == START_LONG:
            if len(b) > 1 and b[1] < 0:             # the length itself was faulty
                self.buf, self.buf_t = [], []
                return
            need = b[1] + 6 if len(b) > 1 else 2
        else:
            self.errors.append(f"telegram starts with {b[0]:#x}")
            self.buf, self.buf_t = [], []
            return
        if len(b) < need:
            return
        t_end = self.buf_t[-1] + 11 * self.tbit
        self.buf, self.buf_t = [], []
        if -1 in b:
            return                                  # a faulty character: no answer (5.4)
        fr = bytes(b)
        if fr[0] == START_LONG:
            good = fr[1] == fr[2] and fr[1] >= 3 and fr[3] == START_LONG
            body = fr[4:-2]
        else:
            good, body = True, fr[1:3]
        good = good and fr[-1] == STOP and fr[-2] == checksum(body)
        if not good:
            self.errors.append(f"faulty telegram {fr.hex()}")
            return
        self.requests.append((t_end, fr))
        ans = self._answer(body)
        if ans is not None and self.fault != "none":
            self._reply(t_end + self.reply_bits * self.tbit, ans)

    # ------------------------------------------------------------ the slave
    def _answer(self, body):
        c, a = body[0], body[1]
        if a not in (self.addr, 254):
            return None                             # 255: broadcast, never answered; or not ours
        if c == SND_NKE:
            self.last_fcb = None                    # 5.5: SND_NKE clears the FCB memory
            return bytes([E5])
        if c & 0x4F == 0x4B:                        # REQ_UD2 (5Bh / 7Bh)
            fcb = (c >> 5) & 1 if c & 0x10 else None
            if fcb is None or fcb != self.last_fcb or self.last_reply is None:
                self.access = (self.access + 1) & 0xFF
                self.last_reply = long_frame(RSP_UD, self.addr, 0x72, bytes([self.access]) + self.data)
            self.last_fcb = fcb
            return self.last_reply
        if c & 0x4F == 0x43 and len(body) >= 3:     # SND_UD (53h / 73h)
            self.user_data = bytes(body[2:])
            return bytes([E5])
        if c & 0x4F == 0x4A:                        # REQ_UD1: no alarm data kept here
            return bytes([E5])
        return None

    def _reply(self, t, fr):
        fr = bytearray(fr)
        if self.fault == "cs" and len(fr) > 1:
            fr[-2] ^= 0x01
        if self.fault == "l" and len(fr) > 1:
            fr[2] ^= 0x04
        if self.fault == "end" and len(fr) > 1:
            fr[-1] = 0x17
        if self.fault == "cut":
            fr = fr[:self.fault_at]
        self.replies.append((t, bytes(fr)))
        T = self.tslave
        level = 1
        for i, b in enumerate(fr):
            bits = char_bits(b, parity_flip=self.fault == "parity" and i == self.fault_at,
                             stop=0 if self.fault == "stop" and i == self.fault_at else 1)
            for k, v in enumerate(bits):
                if v != level:
                    self.out.append((t + k * T, v))
                    level = v
            t += (11 + self.pause_bits) * T
        if level != 1:
            self.out.append((t, 1))


# ---------------------------------------------------------------- host side
# What the host pushes to and pops from firmware/mbus_master.pasm (its header).

TB = 16
CRCCTRL = 0x300001                  # the CRC tap as a parity bit: POLY 1, width 1, IN_TAP | OUT_TAP
F_BUSY, F_OVF, F_SHORT, F_FRAME, F_PAR, F_FMT, F_CS, F_NOREPLY = (1 << b for b in range(21, 29))
T_SINGLE, T_SHORT, T_LONG = 1, 2, 3


def clkdiv(baud, f_clk=48e6):
    """The CLKDIV register value and the baud rate it really gives."""
    d = round(f_clk / (TB * baud) * 256)
    return d, f_clk * 256 / d / TB


def rto(baud):
    """Reply timeout in ticks, counted from 2 bit times after our stop bit:
    330 bit times + 50 ms after it."""
    return round(330 * TB + 0.05 * baud * TB) - 2 * TB


def defines(baud, tx, rx):
    return {"TX": tx, "RX": rx, "RTO": rto(baud)}


def request_words(body, expect=True):
    body = bytes(body)
    return [len(body) | (expect << 8)] + [int.from_bytes(body[i:i + 4], "little") for i in range(0, len(body), 4)]


def parse(words, baud):
    """(bytes received, end word fields) for the words of one exchange."""
    assert words and words[-1] >> 31 and not any(w >> 31 for w in words[:-1]), [hex(w) for w in words]
    end = words[-1]
    left = end & 0xFFFF
    return bytes(w & 0xFF for w in words[:-1]), {
        "type": (end >> 16) & 3, "flags": end & 0x1FE00000, "left": left,
        "turnaround_bits": (2 * TB + rto(baud) - left) / TB,
    }
