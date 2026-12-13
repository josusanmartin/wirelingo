"""An SDI-12 sensor seen only through the line, for the blind test's second
round (docs/blind2/sdi12.md).

Written from "SDI-12: A Serial-Digital Interface Standard for
Microprocessor-Based Sensors", version 1.4 (SDI-12 Support Group, dated
January 10, 2019): section 3.1 and Table 1 (levels), section 4.1 and Table 2
(1200 baud, 1 start, 7 data LSB first, even parity, 1 stop), section 4.4
(commands), section 4.4.12 (CRC), section 7 and Figure 3 (timing). Not from
the firmware.

    s = Sdi12Sensor()
    s.feed(t_ns, tx, de)            # the recorder's driver: level and enable
    level, oe = s.drive(t_ns)       # the sensor's driver
    s.next_change(t_ns)             # when the sensor must be looked at again

The line is low when nobody drives it (every device's resistance to ground),
and low is marking. Levels here are the line's: 1 = spacing = high.

The sensor checks what section 7 asks of a recorder and collects violations
in `errors`; the figures it measured are in `seen` (milliseconds, unscaled:
see `speed`). It answers the way section 7 allows a sensor to: marking for
8.33 ms, the first start bit `resp_ms` after the command's last stop bit (at
most 15), its own bit rate, release `release_ms` after its last stop bit (at
most 7.5). Faults for the tests: no answer, a wrong parity bit, a stop bit
that is spacing, an answer cut short, a gap between characters, a bit rate
that is off, and `eye` = (from, to), fractions of a bit, which makes every
data and parity bit wrong outside that part of its time so that the
recorder's sample point shows.

`speed` divides every time, the bit included, so that a test can run the
same exchange in a fiftieth of the simulated time with the firmware's divider
a fiftieth too. The specification's figures are the speed = 1 ones.

Choices of this model where the specification is silent: a command with a
parity or framing error is ignored (section 7.2 covers only the recorder's
side); the start bit is spacing and the stop bit marking (the usual
asynchronous format on a line that idles marking; the text does not say).
"""
import bisect

MS = 1e6                       # ns
T_BREAK, T_BREAK_NEVER = 12.0, 6.5      # section 7: always a break above 12 ms, never below 6.5
T_MARK = 8.33                  # marking after a break, and before a response
T_RELEASE, T_RESPONSE = 7.5, 15.0
T_GAP = 1.66                   # most marking between two characters (no tolerance)
T_SLEEP = 100.0                # marking after which a sensor is in standby
TOL = 0.40                     # "the tolerance for all SDI-12 timing is +-0.40 ms"


def crc16(text):
    """Section 4.4.12.1: zero start, each character XORed in, eight right
    shifts with 0xA001."""
    crc = 0
    for ch in text:
        crc ^= ord(ch)
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
    return crc


def crc_chars(text):
    """Section 4.4.12.2: the three characters that carry the CRC."""
    c = crc16(text)
    return chr(0x40 | (c >> 12)) + chr(0x40 | ((c >> 6) & 0x3F)) + chr(0x40 | (c & 0x3F))


def even_parity(c):
    return bin(c & 0x7F).count("1") & 1


class Sdi12Sensor:
    def __init__(self, address="0", speed=1, baud=1200.0, resp_ms=9.0, release_ms=1.0, gap_ms=0.0,
                 mute=False, parity_fault=None, framing_fault=None, truncate=None, eye=None,
                 values="+1.23-4.56+789", service_ms=30.0):
        self.address, self.speed = address, speed
        self.ms = MS / speed
        self.bit = 1e9 / 1200 / speed          # the nominal bit, to read the recorder
        self.sbit = 1e9 / baud / speed         # this sensor's own bit
        self.resp_ms, self.release_ms, self.gap_ms, self.service_ms = resp_ms, release_ms, gap_ms, service_ms
        self.mute, self.parity_fault, self.framing_fault = mute, parity_fault, framing_fault
        self.truncate, self.eye, self.values = truncate, eye, values
        self.errors, self.seen, self.commands, self.ignored, self.breaks = [], {}, [], [], []
        self.level, self.de = 0, 0
        self.t_de_fall = None
        self.char_t0, self.char_edges = None, []
        self.in_break, self.break_t0, self.t_break_end = False, None, None
        self.cmd, self.cmd_bad, self.t_prev_end = [], False, None
        self.t_cmd_end, self.t_activity = None, None
        self.awake, self.with_crc, self.cmd_awake, self.service_due = False, False, False, False
        self.outs = []                         # (t_on, t_off, [times], [levels]) of this sensor's driver

    # ------------------------------------------------------------ recorder side
    def _max(self, name, v):
        self.seen[name] = max(self.seen.get(name, v), v)

    def _min(self, name, v):
        self.seen[name] = min(self.seen.get(name, v), v)

    def feed(self, t, tx, de):
        self._poll(t)
        if de != self.de:
            self.de = de
            if not de:
                self.t_de_fall = t
                self._released(t)
        if de and any(on <= t < off for on, off, _, _ in self.outs):
            self.errors.append(f"contention: the recorder drives at {t / self.ms:.3f} ms while the sensor does")
        level = tx if de else 0
        if level != self.level:
            self.level = level
            self._edge(t, level)

    def _edge(self, t, level):
        if self.in_break:                      # the end of a long spacing
            self.in_break = False
            d = (t - self.break_t0) / self.ms
            self.breaks.append(d)
            self._min("break_ms", d)
            if d >= T_BREAK:
                self.awake, self.t_break_end, self.cmd, self.cmd_bad = True, t, [], False
            elif d >= T_BREAK_NEVER:
                self.errors.append(f"spacing for {d:.2f} ms: neither a character nor surely a break")
            return
        if self.char_t0 is None:
            if level:
                self.char_t0, self.char_edges = t, []
        else:
            self.char_edges.append((t, level))

    def _poll(self, t):
        # a character is read once its stop bit has been sampled; an edge after
        # 9.75 bits belongs to the next one
        if self.char_t0 is not None and t >= self.char_t0 + 9.75 * self.bit:
            self._finish_char()

    def _finish_char(self):
        t0, bit, edges = self.char_t0, self.bit, self.char_edges
        self.char_t0 = None

        def at(x):
            lv = 1
            for te, l in edges:
                if te <= x:
                    lv = l
            return lv

        levels = [at(t0 + (1.5 + k) * bit) for k in range(8)]
        stop = at(t0 + 9.5 * bit)
        if all(levels) and stop and not edges:
            self.in_break, self.break_t0 = True, t0
            return
        for te, _ in edges:
            k = (te - t0) / bit
            self._max("bit_edge_err_ns", abs(k - round(k)) * bit * self.speed)
        data = sum((1 - levels[k]) << k for k in range(7))
        bad = (even_parity(data) != 1 - levels[7]) or stop
        if self.cmd and self.t_prev_end is not None:
            gap = (t0 - self.t_prev_end) / self.ms
            self._max("gap_ms", gap)
            self._min("stop_bits", (t0 - self.t_prev_end) / bit + 1)
            if gap < -0.02 * bit / self.ms:
                self.errors.append(f"a stop bit {-gap:.3f} ms shorter than a bit")
            if gap > T_MARK:                   # Appendix B-2: 8.33 ms of marking abandons a command
                self.cmd, self.cmd_bad = [], False
            elif gap > T_GAP:
                self.errors.append(f"{gap:.3f} ms of marking inside a command (most {T_GAP})")
        if not self.cmd:
            self.cmd_awake = self.awake and not self._slept(t0)
            if self.t_break_end is not None:
                m = (t0 - self.t_break_end) / self.ms
                self._min("mark_after_break_ms", m)
                if m < T_MARK:
                    self.errors.append(f"{m:.3f} ms of marking after the break (least {T_MARK})")
                self.t_break_end = None
        self.cmd.append(chr(data))
        self.cmd_bad |= bad
        self.t_prev_end = t0 + 10 * bit
        if chr(data) == "!":
            self._command(self.t_prev_end)

    def _slept(self, t):
        return self.t_break_end is None and self.t_activity is not None and (t - self.t_activity) / self.ms > T_SLEEP

    def _released(self, t):
        if self.t_cmd_end is None:
            return
        r = (t - self.t_cmd_end) / self.ms
        self.t_cmd_end = None
        self.seen["release_ms"] = r
        if r > T_RELEASE + TOL:
            self.errors.append(f"line released {r:.3f} ms after the command (most {T_RELEASE})")
        if r < -0.25 * self.bit / self.ms:
            self.errors.append(f"line released {-r:.3f} ms inside the last stop bit")

    def _command(self, t_end):
        text, bad, awake = "".join(self.cmd), self.cmd_bad, self.cmd_awake
        self.cmd, self.cmd_bad = [], False
        self.t_cmd_end = t_end
        if not self.de and self.t_de_fall is not None and self.t_de_fall >= t_end - self.bit / 2:
            self._released(self.t_de_fall)
        self.t_activity = t_end
        if not awake:
            self.awake = False
            self.ignored.append((text, "asleep: no break"))
            return
        if bad:
            self.ignored.append((text, "parity or framing error"))
            return
        if text[0] not in (self.address, "?"):
            self.awake = False                 # section 7: standby after an invalid address
            self.ignored.append((text, "not my address"))
            return
        self.commands.append(text)
        resp = None if self.mute else self._answer(text)
        if resp is not None:
            t = self._send(resp, t_end + self.resp_ms * self.ms)
            if self.service_due:
                self.service_due = False
                self._send(self.address + "\r\n", t + self.service_ms * self.ms)

    def _answer(self, text):
        a, body = self.address, text[1:-1]
        if body == "":
            return a + "\r\n"
        if body == "I":
            return a + "14" + "WIRELING" + "BLIND2" + "001" + "A1" + "\r\n"
        if body[0] == "A" and len(body) == 2:
            self.address = body[1]
            return self.address + "\r\n"
        if body in ("M", "MC"):
            self.with_crc = body == "MC"
            return a + "0003\r\n"              # ttt = 000: the data are ready, no service request
        if body == "M1":
            self.with_crc, self.service_due = False, True
            return a + "0011\r\n"              # ttt = 001: a service request follows
        if body == "D0":
            s = a + self.values
            return s + (crc_chars(s) if self.with_crc else "") + "\r\n"
        return None

    # ------------------------------------------------------------ sensor side
    def _send(self, text, t_start):
        """Schedule the driver: marking for 8.33 ms, the characters, release."""
        if self.truncate is not None:
            text = text[:self.truncate]
        b, eye = self.sbit, self.eye
        times, levels = [], []

        def put(t, lv):
            if levels and levels[-1] == lv:
                return
            times.append(t)
            levels.append(lv)

        t = t_start
        for i, ch in enumerate(text):
            c = ord(ch)
            par = even_parity(c) ^ (1 if self.parity_fault == i else 0)
            put(t, 1)                                           # start: spacing
            for k, v in enumerate([(c >> j) & 1 for j in range(7)] + [par]):
                lv, t0 = 1 - v, t + (1 + k) * b
                if eye is None:
                    put(t0, lv)
                else:                                           # right only in a part of the bit
                    put(t0, 1 - lv)
                    put(t0 + b * eye[0], lv)
                    put(t0 + b * eye[1], 1 - lv)
            if self.framing_fault == i:
                put(t + 9 * b, 1)
                put(t + 9.7 * b, 0)
            else:
                put(t + 9 * b, 0)
            t += 10 * b + self.gap_ms * self.ms
        t_last = t - self.gap_ms * self.ms
        on, off = t_start - T_MARK * self.ms, t_last + self.release_ms * self.ms
        self.outs.append((on, off, times, levels))
        self.t_activity = t_last
        return t_last

    def drive(self, t):
        for on, off, times, levels in self.outs:
            if on <= t < off:
                i = bisect.bisect_right(times, t)
                return (levels[i - 1] if i else 0), 1
        return 0, 0

    def next_change(self, t):
        c = [self.char_t0 + 9.75 * self.bit] if self.char_t0 is not None else []
        for on, off, times, _ in self.outs:
            if off > t:
                c += [on, off]
                i = bisect.bisect_right(times, t)
                if i < len(times):
                    c.append(times[i])
        c = [x for x in c if x > t]
        return min(c) if c else None
