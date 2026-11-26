"""A Hall sensor with the SPC (Short PWM Code) interface, seen only through
its open-drain line, for the blind test's second round (docs/blind2/spc.md).

Written from Infineon's "TLE4998C3, TLE4998C4 Programmable Linear Hall
Sensor" data sheet, Rev 1.0 (2008-12), chapter 13: 13.1 (frame: master
trigger, synchronisation period 56 UT, status nibble, 3 to 6 data nibbles,
CRC nibble, end pulse; a nibble is the time between two falling edges, 12 to
27 UT, with a 3 UT low pulse), 13.2 (unit time, 3 us nominal, +-20 %), 13.3
to 13.6 and Table 24 (master low time and total trigger time per mode), 13.7
and Figure 18 (the CRC), and the note that the sensor is "available for the
next sample 90 us after the falling edge of the end pulse". Not from the
firmware.

    s = SpcSensor(mode="id", ident=2)
    s.feed(t_ns, master_low)        # the master's open-drain driver: 1 = pulling low
    level, oe = s.drive(t_ns)       # (0, 1) while the sensor holds the line low
    s.next_change(t_ns)

All of the sensor's own times are counts of its unit time `ut_ns`, so a
sensor whose oscillator is 20 % off measures the master's pulse with that
clock too. `rise_ns` is the time the line takes to cross the threshold after
anyone releases it (the pull-up charging the line's capacitance): the sensor
sees the master's low time that much longer, and holds the line low that much
longer in this model after every release. Violations by the master are in
`errors`; `seen` has the master's low time and the idle time before a
trigger.

Not in the data sheet, so choices of this model: a low time outside the
window of the sensor's mode gets no answer at all (the sheet says so only for
"too long"); the end pulse is the same 3 UT low as every other pulse.
"""
CRC_LOOKUP = [0, 13, 7, 10, 14, 3, 9, 4, 1, 12, 6, 11, 15, 2, 8, 5]     # Figure 18

# Master low time windows in unit times, and the total trigger time (typ.):
# Table 24 and its companions in 13.4 to 13.6.
SYNC_WINDOW = (1.5, 4.0)
ID_WINDOWS = [(9.0, 12.0), (19.0, 23.0), (35.5, 40.5), (61.5, 67.5)]
TMTR = {"sync": 13.0, "id": 90.0}
IDLE_AFTER_END_NS = 90e3
IDLE_AFTER_REFUSAL_NS = 30e3


def crc4(nibbles):
    """Figure 18: seed 5, each nibble XORed in and looked up."""
    c = 5
    for n in nibbles:
        c = CRC_LOOKUP[c ^ n]
    return c


class SpcSensor:
    def __init__(self, mode="sync", ident=0, ut_ns=3000.0, data=(0x7, 0x9, 0x3), state=0, rise_ns=0.0,
                 mute=False, bad_crc=False, truncate=None, stretch=None):
        self.mode, self.ident, self.ut, self.data, self.state = mode, ident, ut_ns, list(data), state
        self.rise, self.mute, self.bad_crc, self.truncate, self.stretch = rise_ns, mute, bad_crc, truncate, stretch
        self.errors, self.seen, self.frames, self.refused = [], {}, [], []
        self.master, self.t_fall, self.t_release = 0, None, None
        self.pulses = []                       # (t_low, t_high) of this sensor's own low pulses
        self.t_busy = 0.0                      # no trigger before this
        self.t_last_end = None

    def nibbles(self):
        status = (self.state << 2) | (self.ident if self.mode == "id" else 0)
        body = [status] + self.data
        crc = crc4(body)
        return body + [(crc + 1) & 15 if self.bad_crc else crc]

    # ------------------------------------------------------------ the master's side
    def feed(self, t, master_low):
        if master_low == self.master:
            return
        self.master = master_low
        if master_low:
            if any(lo <= t < hi for lo, hi in self.pulses) or (self.pulses and t < self.pulses[-1][1] and t >= self.pulses[0][0]):
                self.errors.append(f"the master pulls the line low at {t:.0f} ns, inside the sensor's frame")
            elif t < self.t_busy:
                self.errors.append(f"trigger {self.t_busy - t:.0f} ns before the sensor is available again")
            if self.t_last_end is not None:
                idle = t - self.t_last_end
                self.seen["idle_before_trigger_ns"] = min(self.seen.get("idle_before_trigger_ns", idle), idle)
            self.t_fall = t
        else:
            self.t_release = t
            if self.t_fall is not None:
                self._trigger(self.t_fall, t)

    def _trigger(self, t_fall, t_rel):
        low_ns = t_rel + self.rise - t_fall
        low = low_ns / self.ut
        self.seen["low_ns"] = t_rel - t_fall
        self.seen["low_ut"] = low
        lo, hi = SYNC_WINDOW if self.mode == "sync" else ID_WINDOWS[self.ident]
        if not (lo <= low <= hi) or self.mute:
            self.refused.append(low)
            self.t_busy = t_rel + self.rise + IDLE_AFTER_REFUSAL_NS
            return
        t = t_fall + TMTR[self.mode] * self.ut
        nib = self.nibbles()
        lengths = [56.0] + [12.0 + n for n in nib]
        if self.stretch:
            i, ut = self.stretch
            lengths[1 + i] = ut
        falls = [t]
        for ln in lengths:
            falls.append(falls[-1] + ln * self.ut)
        if self.truncate is not None:
            falls = falls[:self.truncate]
        self.pulses = [(f, f + 3 * self.ut + self.rise) for f in falls]
        self.frames.append(nib)
        self.t_last_end = falls[-1]
        self.t_busy = falls[-1] + IDLE_AFTER_END_NS

    # ------------------------------------------------------------ the sensor's side
    def drive(self, t):
        if any(lo <= t < hi for lo, hi in self.pulses):
            return 0, 1
        if self.rise and self.t_release is not None and not self.master and self.t_release <= t < self.t_release + self.rise:
            return 0, 1                        # the line has not risen yet after the master's release
        return 0, 0

    def next_change(self, t):
        c = [x for lo, hi in self.pulses for x in (lo, hi)]
        if self.t_release is not None:
            c.append(self.t_release + self.rise)
        c = [x for x in c if x > t]
        return min(c) if c else None
