"""PSI5 sensors behind a transceiver, as the transceiver's two logic pins see
them: SYNC (the ECU's trigger for the voltage sync pulse) in, and the current
comparator's output out (1 while a sensor draws its high current).

Sources, all secondary; the PSI5 base standard (psi5.org) is only handed out
through a form and was NOT read:
  * Teledyne LeCroy, "PSI5 ... decode" guide (docview id 7720): Manchester,
    "a logic 0 is represented by a rising slope and a logic 1 by a falling
    slope of the current in the middle of a bit"; two start bits, always 0;
    10 to 28 data bits; one even parity bit or three CRC bits; 125 or 189
    kbit/s; frames separated by a gap longer than one bit; idle = low current.
  * A transceiver's manual as quoted on its maker's forum (L9663):
    "generator polynomial g(x)=1+x+x3, initialization value 111".
  * Search-result excerpts of two transceiver documents, not the documents
    themselves: synchronous mode P10P-500/3L has a sync period of 495..505 us
    and slot 1 starts 44 us after the sync pulse; bit rate 119..132 kbit/s
    (bit time 7.58..8.40 us), gap at least 8.4 us.
  * FROM MEMORY of the standard, unchecked: data bits are sent least
    significant first; the CRC is computed over the data bits in that order
    followed by three zeros (the augmented method) and sent C2, C1, C0.
Not written from the firmware.

    dev.feed(t_ns, sync)       on every change of SYNC
    dev.drive(t_ns) -> rx
    dev.next_change(t_ns)
"""
import bisect
import random

T_BIT = 8000.0                      # ns at 125 kbit/s
BIT_TOL = 0.05                      # 7.6 .. 8.4 us
SYNC_MIN, SYNC_MAX = 495e3, 505e3   # P10P-500/3L (excerpt)
GAP_MIN = 8400.0


def crc3(bits):
    """The 3-bit CRC of the data bits (in the order sent): polynomial
    x^3 + x + 1, register preset to 111, three zeros appended (the augmented
    form: the incoming bit enters at the register's low end)."""
    reg = 0b111
    for b in list(bits) + [0, 0, 0]:
        reg = (reg << 1) | b
        if reg & 0b1000:
            reg ^= 0b1011
    return reg


def frame_bits(value, n, check):
    """The bits of a frame after the start bits, in the order sent."""
    data = [(value >> i) & 1 for i in range(n)]
    if check == "parity":
        return data + [sum(data) & 1]
    c = crc3(data)
    return data + [(c >> 2) & 1, (c >> 1) & 1, c & 1]


def manchester(bits, t0, tbit, jitter=None):
    """Level changes [(t, level)] of bits starting at t0 from a low line: a 0
    is low then high, a 1 high then low; the line ends low."""
    out, level = [], 0
    t = t0
    for b in bits:
        first = 1 if b else 0
        if first != level:
            out.append((t, first))
        out.append((t + tbit / 2, 1 - first))
        level = 1 - first
        t += tbit
    if level:
        out.append((t, 0))
    if jitter:
        out = [(te + jitter(), v) for te, v in out]
    return out


class Sensor:
    def __init__(self, slot_us=44.0, n=10, check="parity", bit_us=8.0, values=None, fault=None,
                 jitter_ns=0.0, seed=1):
        self.slot, self.n, self.check, self.tbit = slot_us * 1000, n, check, bit_us * 1000
        self.values = list(values) if values is not None else None
        self.fault, self.jitter_ns = fault, jitter_ns
        self.rng = random.Random(seed)
        self.sent = []                      # (t_start, value, bits)
        self.count = 0

    def frame(self, t0):
        """Edges of this sensor's frame for the sync pulse at t0, or []."""
        if self.values is not None and self.count >= len(self.values):
            return []
        v = self.values[self.count] if self.values is not None else self.rng.getrandbits(self.n)
        self.count += 1
        bits = frame_bits(v, self.n, self.check)
        f = self.fault
        if f == "check":
            bits[-1] ^= 1
        if f == "data":
            bits[0] ^= 1                    # a bit flipped after the check was computed
        if f == "long":
            bits = bits + [getattr(self, "extra", 1)]
        if f == "short":
            bits = bits[:-2]
        start = [1, 0] if f == "start" else [0, 0]
        ts = t0 + self.slot
        jit = (lambda: self.rng.uniform(-self.jitter_ns, self.jitter_ns)) if self.jitter_ns else None
        e = manchester(start + bits, ts, self.tbit, jit)
        if f == "flat":                     # bit 3's mid-bit transition missing: its second half repeats the first
            k = 2 + 3
            tm = ts + (k + 0.5) * self.tbit
            lvl = 1 if bits[3] else 0
            e = [x for x in e if abs(x[0] - tm) > 1]
            # keep the line at the first-half level until the next bit begins
            nxt = ts + (k + 1) * self.tbit
            want = 1 if bits[4] else 0
            e = [x for x in e if abs(x[0] - nxt) > 1]
            if want != lvl:
                e.append((nxt, want))
            e.sort()
        self.sent.append((ts, v, bits))
        return e


class Psi5Bus:
    def __init__(self, sensors=(), sync_mode=True, async_period_us=250.0):
        self.sensors = list(sensors)
        self.sync_mode = sync_mode
        self.edges = [(0.0, 0)]             # rx: the OR of the sensors' currents over the threshold
        self.per = {id(s): [(0.0, 0)] for s in self.sensors}
        self.sync = 0
        self.t_rise = None
        self.syncs = []                     # sync pulse start times
        self.errors, self.seen = [], {}
        self.async_period = async_period_us * 1000
        self.t_async = 20e3
        self.now = 0.0

    def _note(self, name, v):
        v = round(v, 3)
        lo, hi = self.seen.get(name, (v, v))
        self.seen[name] = (min(lo, v), max(hi, v))

    def _emit(self, t0):
        for s in self.sensors:
            e = s.frame(t0)
            if e:
                self.per[id(s)].extend(e)
        self._merge()

    def _merge(self):
        times = sorted({t for lst in self.per.values() for t, _ in lst})
        out, last = [], None
        for t in times:
            v = 0
            for lst in self.per.values():
                i = bisect.bisect_right(lst, (t, 2)) - 1
                v |= lst[max(i, 0)][1]
            if v != last:
                out.append((t, v))
                last = v
        self.edges = out or [(0.0, 0)]

    def feed(self, t, sync):
        self._advance(t)
        if sync == self.sync:
            return
        self.sync = sync
        if sync:
            if self.t_rise is not None:
                p = t - self.t_rise
                self._note("sync_period", p)
                if not SYNC_MIN <= p <= SYNC_MAX:
                    self.errors.append(f"sync period {p:.0f} ns at {t:.0f}")
            self.t_rise = t
            self.syncs.append(t)
            if self.sync_mode:
                self._emit(t)
        else:
            self._note("sync_width", t - self.t_rise)

    def _advance(self, t):
        self.now = t
        if not self.sync_mode:
            while self.t_async <= t:
                self._emit(self.t_async)
                self.t_async += self.async_period

    def drive(self, t):
        self._advance(t)
        i = bisect.bisect_right(self.edges, (t, 2)) - 1
        return self.edges[max(i, 0)][1]

    def next_change(self, t):
        self._advance(t)
        i = bisect.bisect_right(self.edges, (t, 2))
        cand = [self.edges[i][0]] if i < len(self.edges) else []
        if not self.sync_mode:
            cand.append(self.t_async)
        return min(cand) if cand else None


# ---------------------------------------------------------------- host side
# What the host reads from firmware/psi5_ecu.pasm (its header).

PERIOD = 1000                       # ticks of 0.5 us
F_CHECK, F_VIOL, F_START, F_LONG = 1 << 16, 1 << 17, 1 << 18, 1 << 19
CRCCTRL = {"parity": 0x100001, "crc": 0x120003}
CRCINIT = {"parity": 0, "crc": 2}


def defines(sync, rx, n, check, period=PERIOD, syncw=62):
    return {"SYNC": sync, "RX": rx, "NB": n + (1 if check == "parity" else 3), "CRCINIT": CRCINIT[check],
            "PERIOD": period, "SYNCW": syncw}


def frames(words, n, period=PERIOD):
    """[(data value, check bits, flags, start in us after SYNC rose)] from
    pairs of words; a word out of step is dropped."""
    out, i = [], 0
    while i + 1 < len(words):
        d, info = words[i], words[i + 1]
        if d >> 31 or not info >> 31:
            i += 1
            continue
        first_rise = (period - 2 - (info & 0xFFFF)) / 2 - 0.25   # us after SYNC rose, +/- 0.25
        out.append((d & ((1 << n) - 1), d >> n, info & 0xF0000, first_rise - 4.0))
        i += 2
    return out
