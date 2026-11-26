"""A pins-only MAX6675 far end, written from the datasheet, not from any firmware.

Source for every figure: Maxim MAX6675 datasheet, 19-2235 Rev 1 (3/02), read
from the copy at https://cdn-shop.adafruit.com/datasheets/MAX6675.pdf
  * Electrical Characteristics, TIMING rows (p. 3): fSCL <= 4.3 MHz,
    tCH >= 100 ns, tCL >= 100 ns, tCSS (CS fall to SCK rise) >= 100 ns,
    tDV (CS fall to output enable) <= 100 ns, tTR (CS rise to output disable)
    <= 100 ns, tDO (SCK fall to output data valid) <= 100 ns; conversion time
    0.17 s typical, 0.22 s maximum.
  * "Serial Interface" (p. 5): CS low stops any conversion and puts the first
    bit on SO; CS high starts a new conversion; a complete read is 16 clock
    cycles; D15 is a dummy sign bit, always 0; D14-D3 the temperature, MSB
    first; D2 high when the thermocouple is open; D1 low (device ID); D0
    three-state. Figures 1a, 1b, 2 (p. 6).
Not in the datasheet, chosen here and labelled where used: what a read returns
when CS fell before the conversion finished (this model keeps the previous
result and records an error), and the temperature bits of an open-thermocouple
reading (left as they are).

The class sees only pad levels. feed(t_ns, cs, sck) gives it the two inputs;
drive(t_ns) says what it puts on SO as (level, driven); next_change(t_ns) says
when that may change next without an input edge. Every output edge is as late
as the datasheet allows (tDV, tDO at their maximums), and between an SCK fall
and tDO the pin shows the complement of the coming bit, so a master that
samples early reads wrong.
"""

T_CH = T_CL = 100.0       # ns, minimums
T_CSS = 100.0             # ns, minimum
T_DV = T_DO = T_TR = 100.0  # ns, maximums (the model uses the maximum)
F_SCL_MAX = 4.3e6
T_PERIOD = 1e9 / F_SCL_MAX  # 232.6 ns
T_CONV_NS = 0.22e9        # maximum conversion time


def word(quarter_degrees, open_tc=False):
    """The 16 bits of Figure 2 for a 12-bit reading: D15 0, D14-D3, D2, D1 0, D0 (shown as 0)."""
    assert 0 <= quarter_degrees < 4096
    return (quarter_degrees << 3) | (int(open_tc) << 2)


class Max6675:
    def __init__(self, t_conv=T_CONV_NS, t_do=T_DO, t_dv=T_DV, present=True):
        self.t_conv, self.t_do, self.t_dv = t_conv, t_do, t_dv
        self.present = present      # False: nothing on the pins (a missing converter)
        self.temp = 0               # the thermocouple now, in 0.25 degC steps (0..4095)
        self.open_tc = False        # thermocouple disconnected
        self.result = None          # the last finished conversion: (temp, open)
        self.errors = []            # timing and protocol violations, as text
        self.seen = {}              # smallest tCSS, tCH, tCL, period, CS high time seen, ns
        self.reads = []             # (t_ns of CS fall, 16-bit word shifted out, fresh)
        self.cs = self.sck = None
        self.t_cs_fall = self.t_cs_rise = None
        self.t_sck_rise = self.t_sck_fall = None
        self.conv_start = 0.0       # power-up starts a conversion if CS is high
        self.shift = 0              # the word being read
        self.nfall = 0              # SCK falls in this read
        self.nrise = 0
        self.bit_from = None        # (t_valid, level, t_invalid_from): the bit on SO
        self.release_at = None      # tTR after CS rose
        self.driving = False
        self.level = 0

    # ------------------------------------------------------------ helpers
    def _low(self, name, v):
        if name not in self.seen or v < self.seen[name]:
            self.seen[name] = v

    def _err(self, t, text):
        self.errors.append(f"{t:.1f} ns: {text}")

    def _bit(self, k):
        """Bit k of the word on SO (15 first), or None for D0: three-state."""
        return None if k == 0 else (self.shift >> k) & 1

    # ------------------------------------------------------------ inputs
    def feed(self, t, cs, sck):
        if self.cs is None:                       # the first look at the pads
            self.cs, self.sck = cs, sck
            if cs == 0:
                self.conv_start = None            # held idle: no conversion runs
                self.t_cs_fall = None
            return
        if cs != self.cs:
            self.cs = cs
            if cs == 0:
                self._cs_fall(t)
            else:
                self._cs_rise(t)
        if sck != self.sck:
            self.sck = sck
            if self.cs == 0 and self.t_cs_fall is not None:
                if sck:
                    self._sck_rise(t)
                else:
                    self._sck_fall(t)

    def _cs_fall(self, t):
        fresh = False
        if self.conv_start is not None:
            self._low("cs_high", t - self.conv_start)
            if t - self.conv_start >= self.t_conv:
                self.result = (self.temp, self.open_tc)
                fresh = True
            else:
                self._err(t, f"CS fell {(t - self.conv_start) / 1e6:.3f} ms into a conversion "
                             f"(needs {self.t_conv / 1e6:.0f} ms): it is stopped, the result is the old one")
        self.conv_start = None                    # "immediately stops any conversion process"
        temp, op = self.result if self.result else (0, False)
        self.shift = word(temp, op)
        self.reads.append([t, self.shift, fresh, 0])
        self.t_cs_fall = t
        self.nfall = self.nrise = 0
        self.t_sck_rise = self.t_sck_fall = None
        if self.sck:
            self._err(t, "SCK high when CS fell")
        self.release_at = None
        self.bit_from = (t + self.t_dv, self._bit(15), None)   # output enabled tDV after CS falls

    def _cs_rise(self, t):
        if self.t_cs_fall is not None:
            if self.nfall != 16 or self.nrise != 16:
                self._err(t, f"{self.nrise} SCK rises and {self.nfall} falls in a read: a complete read is 16 clock cycles")
            if self.sck:
                self._err(t, "SCK high when CS rose")
        self.conv_start = t                       # "Initiate a new conversion process by forcing CS high"
        self.t_cs_rise = t
        self.release_at = t + T_TR

    def _sck_rise(self, t):
        self.nrise += 1
        if self.nrise == 1:
            self._low("tCSS", t - self.t_cs_fall)
            if t - self.t_cs_fall < T_CSS:
                self._err(t, f"tCSS {t - self.t_cs_fall:.1f} ns < {T_CSS}")
        if self.t_sck_fall is not None:
            self._low("tCL", t - self.t_sck_fall)
            if t - self.t_sck_fall < T_CL:
                self._err(t, f"tCL {t - self.t_sck_fall:.1f} ns < {T_CL}")
        if self.t_sck_rise is not None:
            self._low("period", t - self.t_sck_rise)
            if t - self.t_sck_rise < T_PERIOD - 1e-6:
                self._err(t, f"SCK period {t - self.t_sck_rise:.1f} ns: faster than 4.3 MHz")
        self.t_sck_rise = t
        if self.reads:
            self.reads[-1][3] = self.nrise

    def _sck_fall(self, t):
        self.nfall += 1
        self._low("tCH", t - self.t_sck_rise if self.t_sck_rise is not None else 0.0)
        if self.t_sck_rise is None or t - self.t_sck_rise < T_CH:
            self._err(t, "tCH below 100 ns")
        self.t_sck_fall = t
        if self.nfall <= 15:
            nxt = self._bit(15 - self.nfall)
            self.bit_from = (t + self.t_do, nxt, t)       # valid tDO after the fall
        else:
            self.bit_from = (t, None, None)               # past D0: nothing

    # ------------------------------------------------------------ output
    def drive(self, t):
        """(level, driven) on SO at time t."""
        if not self.present or self.cs is None:
            return 0, 0
        if self.cs:
            if self.release_at is not None and t < self.release_at and self.bit_from:
                return self._shown(t)
            return 0, 0
        if self.bit_from is None:
            return 0, 0
        return self._shown(t)

    def _shown(self, t):
        t_valid, level, t_from = self.bit_from
        if level is None:                 # D0: three-state (once the previous bit's hold is over)
            if t < t_valid:
                prev = self._bit(15 - self.nfall + 1) if self.nfall else None
                return (prev or 0), int(prev is not None)
            return 0, 0
        if t < t_valid:
            if t_from is None:
                return 0, 0               # before tDV: not enabled yet
            return level ^ 1, 1           # between the SCK fall and tDO: not the bit yet
        return level, 1

    def next_change(self, t):
        cands = []
        if self.bit_from and self.bit_from[0] > t:
            cands.append(self.bit_from[0])
        if self.release_at is not None and self.release_at > t:
            cands.append(self.release_at)
        return min(cands) if cands else None
