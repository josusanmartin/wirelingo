"""A MicroWire serial EEPROM of the 93xx46 family, seen only through its pins,
for the blind test's second round (docs/blind2/microwire.md).

Written from Microchip's data sheet "93AA46A/B/C, 93LC46A/B/C, 93C46A/B/C
1-Kbit Microwire Compatible Serial EEPROM", DS20001749L (07/2022):
Table 1-2 (AC characteristics), Tables 1-3 and 1-4 (instruction sets), sections
2.0-2.9 and 3.1-3.5. Not from the firmware.

    dev = Eeprom93()
    dev.feed(t_ns, cs, clk, di)      # every change of the three inputs
    level, oe = dev.drive(t_ns)      # DO
    dev.next_change(t_ns)            # when DO next changes by itself, or None

The device checks every input time of Table 1-2 (the column for
2.5 V <= VCC < 4.5 V, which is where 3.3 V pads sit) and collects violations in
`errors`; the smallest value of each figure it saw is in `seen`. Its own
outputs take the table's maximum: DO is the complement of the new bit until
tPD after the CLK rise, and stays high-Z until tSV after CS rises, so a master
that looks early reads wrong.

What the data sheet leaves open, and what this model does (each is this
model's choice, not a fact about the part):
* a WRITE or ERASE while write-disabled: the sheet says only that programming
  must be preceded by EWEN. Here no cycle starts and DO stays high-Z.
* the address after the last one in a sequential read: here it wraps to 0.
* DO after a start bit while it shows the status: here it goes high-Z at once
  (the sheet: "issuing a Start bit and then taking CS low will clear" it).
"""
from collections import namedtuple

Timing = namedtuple("Timing", "tckh tckl tcss tcsh tcsl tdis tdih tpd tcz tsv period twc")

# Table 1-2, ns. 2.5 V <= VCC < 4.5 V: FCLK 2 MHz, TCKH 250, TCKL 200, TCSS 100,
# TCSH 0, TCSL 250, TDIS 100, TDIH 100, TPD 250 max, TCZ 200 max, TSV 300 max,
# TWC 6 ms max (93AA/93LC).
LC_2V5 = Timing(tckh=250, tckl=200, tcss=100, tcsh=0, tcsl=250, tdis=100, tdih=100,
                tpd=250, tcz=200, tsv=300, period=500, twc=6e6)
# 1.8 V <= VCC < 2.5 V: 1 MHz, 450, 450, 250, 0, 250, 250, 250, TPD 400, TCZ 200, TSV 500.
LC_1V8 = Timing(tckh=450, tckl=450, tcss=250, tcsh=0, tcsl=250, tdis=250, tdih=250,
                tpd=400, tcz=200, tsv=500, period=1000, twc=6e6)

READ, WRITE, ERASE, EWEN, EWDS, ERAL, WRAL = "READ WRITE ERASE EWEN EWDS ERAL WRAL".split()
INF = float("inf")


class Eeprom93:
    def __init__(self, abits=6, dbits=16, tm=LC_2V5, twc=None, stuck_busy=False, mem=None):
        self.abits, self.dbits, self.tm = abits, dbits, tm
        self.twc = tm.twc if twc is None else twc      # the cycle's real length: the table has no minimum
        self.stuck_busy = stuck_busy                   # fault: the cycle never ends
        self.size = 1 << abits
        self.mem = list(mem) if mem else [(1 << dbits) - 1] * self.size
        self.ewen = False                              # section 2.3: powers up write-disabled
        self.errors, self.log, self.seen = [], [], {}
        self.cs = self.clk = self.di = 0
        self.t_cs_rise = self.t_cs_fall = self.t_clk_rise = self.t_clk_fall = self.t_di = None
        self.t_done = None                             # end of the running cycle; None: none since power-on
        self.status = False                            # DO shows ready/busy while CS is high
        self.out = None                                # READ output: (t_valid, bit, was driving)
        self.extra_clocks = 0
        self._reset_logic()

    # ------------------------------------------------------------ helpers
    def _reset_logic(self):
        self.bits, self.started, self.op, self.addr, self.done = [], False, None, 0, False
        self.rd_left = 0

    def _need(self, name, value, least, t):
        self.seen[name] = min(self.seen.get(name, INF), value)
        if value < least:
            self.errors.append(f"{name} {value:.1f} ns < {least} at {t:.1f}")

    def busy(self, t):
        return self.t_done is not None and t < self.t_done

    # ------------------------------------------------------------ inputs
    def feed(self, t, cs, clk, di):
        if di != self.di:
            if self.cs and self.started is not None and self.t_clk_rise is not None and not self.done:
                self._need("tDIH", t - self.t_clk_rise, self.tm.tdih, t)
            self.di, self.t_di = di, t
        if cs != self.cs:
            self.cs = cs
            if cs:
                self._cs_rise(t, clk, di)
            else:
                self._cs_fall(t, clk)
        if clk != self.clk:
            self.clk = clk
            if clk:
                self._clk_rise(t)
            else:
                if self.cs and self.t_clk_rise is not None:
                    self._need("tCKH", t - self.t_clk_rise, self.tm.tckh, t)
                self.t_clk_fall = t

    def _cs_rise(self, t, clk, di):
        if self.t_cs_fall is not None:
            self._need("tCSL", t - self.t_cs_fall, self.tm.tcsl, t)
        if clk and di:
            self.errors.append(f"CLK and DI both high as CS rises at {t:.1f} (section 2.1)")
        self.t_cs_rise, self.t_clk_rise = t, None
        self._reset_logic()
        self.status = self.t_done is not None          # sections 2.4, 3.4: 0 busy, 1 ready, once CS is back high
        self.first_clock = True

    def _cs_fall(self, t, clk):
        self.t_cs_fall = t
        if clk:
            self.errors.append(f"CS falls with CLK high at {t:.1f} (tCSH)")
        elif self.t_clk_fall is not None and self.t_cs_rise is not None and self.t_clk_fall >= self.t_cs_rise:
            self._need("tCSH", t - self.t_clk_fall, self.tm.tcsh, t)
        self.status, self.out = False, None
        if self.started and not self.done and self.op is None:
            self.errors.append(f"CS fell inside an instruction at {t:.1f}: {len(self.bits)} bits")
        if self.done and self.op in (WRITE, ERASE, ERAL, WRAL):
            # 93AA/93LC: the falling edge of CS starts the self-timed cycle (sections 2.4, 2.8)
            if not self.ewen:
                self.log.append((t, self.op + " ignored (write-disabled)", self.addr, None))
            else:
                ones = (1 << self.dbits) - 1
                if self.op == WRITE:
                    self.mem[self.addr] = self.data
                elif self.op == ERASE:
                    self.mem[self.addr] = ones
                else:
                    self.mem = [ones if self.op == ERAL else self.data] * self.size
                self.t_done = INF if self.stuck_busy else t + self.twc
                self.log.append((t, self.op, self.addr, getattr(self, "data", None)))
        self._reset_logic()

    def _clk_rise(self, t):
        if not self.cs:
            self.t_clk_rise = None
            return
        if self.first_clock:
            self._need("tCSS", t - self.t_cs_rise, self.tm.tcss, t)
            self.first_clock = False
        elif self.t_clk_fall is not None:
            self._need("tCKL", t - self.t_clk_fall, self.tm.tckl, t)
        if self.t_clk_rise is not None:
            self._need("period", t - self.t_clk_rise, self.tm.period, t)
        self.t_clk_rise = t
        if self.busy(t):
            self.errors.append(f"clocked while busy at {t:.1f}")
            return
        if self.rd_left:                               # READ output, sequential (section 2.7)
            self._shift_out(t)
            return
        if self.done:
            self.extra_clocks += 1                     # section 3.2: don't care; counted for the tests
            return
        if self.t_di is not None:
            self._need("tDIS", t - self.t_di, self.tm.tdis, t)
        if not self.started:
            if self.di:                                # section 2.1: CS and DI high at a CLK rise
                self.started, self.status = True, False
            return
        self.bits.append(self.di)
        n = len(self.bits)
        if n == 2 + self.abits:
            op, a = self.bits[0] << 1 | self.bits[1], int("".join(map(str, self.bits[2:])), 2)
            top2 = a >> (self.abits - 2)
            self.addr = a
            self.op = {2: READ, 1: WRITE, 3: ERASE}.get(op) or (EWDS, WRAL, ERAL, EWEN)[top2]
            if self.op == READ:
                self.rd_left = self.dbits
                self.rd_word = self.mem[self.addr]
                self.out = (t + self.tm.tpd, 0, False)         # the dummy zero
                self.log.append((t, READ, self.addr, self.rd_word))
                self.done = True
            elif self.op in (EWEN, EWDS):
                self.ewen = self.op == EWEN
                self.log.append((t, self.op, None, None))
                self.done = True
            elif self.op in (ERASE, ERAL):
                self.done = True
        elif n == 2 + self.abits + self.dbits:
            self.data = int("".join(map(str, self.bits[2 + self.abits:])), 2)
            self.done = True

    def _shift_out(self, t):
        self.rd_left -= 1
        bit = (self.rd_word >> self.rd_left) & 1
        self.out = (t + self.tm.tpd, bit, True)
        if not self.rd_left:                           # the next word follows with no dummy bit
            self.addr = (self.addr + 1) % self.size
            self.rd_word = self.mem[self.addr]
            self.rd_left = self.dbits
            self.log.append((t, "READ next", self.addr, self.rd_word))

    # ------------------------------------------------------------ output
    def drive(self, t):
        """(level, oe) of DO at t."""
        if not self.cs:
            return 0, 0
        if self.status:
            if t < self.t_cs_rise + self.tm.tsv:
                return 0, 0
            return (0 if self.busy(t) else 1), 1
        if self.out:
            t_valid, bit, was = self.out
            if t >= t_valid:
                return bit, 1
            return (1 - bit, 1) if was else (0, 0)
        return 0, 0

    def next_change(self, t):
        c = []
        if self.cs and self.status:
            c += [self.t_cs_rise + self.tm.tsv, self.t_done]
        if self.cs and self.out:
            c.append(self.out[0])
        c = [x for x in c if x is not None and t < x < INF]
        return min(c) if c else None
