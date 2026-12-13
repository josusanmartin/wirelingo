"""A TM1637 as its two pins see it, written from the datasheet alone
(Titan Micro Electronics, "LED Drive Control Special Circuit TM1637", V2.4:
"Interface interpretation", "Data command", the key-scan table, and the
timing tables on its pages 9 and 10). Not written from the firmware.

Both lines are open drain with a pull-up (the datasheet's circuit: 10 k and
100 pF, so a released line takes about 1.2 us to reach 0.7 VDD). The model
keeps, per line, who pulls it low and when a released line has risen; a line
falls at once and rises `rise_ns` after its last driver lets go.

    dev.feed(t_ns, clk_low, dio_low)   what the host pulls low, on every change
    dev.drive(t_ns) -> (clk_low, dio_low)   what the rest of the bus holds low
                       (the TM1637's DIO driver, and a line still rising)
    dev.next_change(t_ns)              when drive() next changes by itself

Datasheet figures checked on every transaction (violations go to .errors, the
smallest value of each seen to .seen, in ns):
    Fmax 500 kHz at 50 % duty        -> clock period >= 2000
    key read "less than 250K"        -> clock period >= 4000 while reading keys
    PWCLK >= 400                     -> CLK low >= 400
    tWAIT >= 1 us, CLK rise to fall  -> CLK high >= 1000
    tSETUP >= 100, tHOLD >= 100      -> DIO stable around CLK's rise
    DIO must not change while CLK is high inside a byte (that is START/STOP)
The device's own delays: tPZL <= 100 (it pulls DIO low), tPLZ <= 300 (it lets
go), both from CLK's fall; the model uses the maximum.
"""
import heapq

T_PERIOD, T_PERIOD_KEY, T_PWCLK, T_WAIT, T_SETUP, T_HOLD = 2000.0, 4000.0, 400.0, 1000.0, 100.0, 100.0
T_PZL, T_PLZ = 100.0, 300.0

# key codes: "low level is forward": the first bit on the wire is the left one
# of the table, and it is bit 0 of the byte ("1110_1111 stands for 0xF7").
KEY_NONE = 0xFF


def key_code(k, sg):
    """The byte for key line k (1 or 2) and segment line sg (1..8), from the table."""
    return (0xF7 if k == 1 else 0xEF) - (sg - 1)


class Line:
    def __init__(self):
        self.host_low = False
        self.dev_low = False
        self.level = 1
        self.rise_at = None


class Tm1637:
    def __init__(self, present=True, rise_ns=1200.0, key=KEY_NONE, nack_at=None, dio_stuck=False,
                 key_ack=True, t_pzl=T_PZL, t_plz=T_PLZ):
        self.present, self.rise_ns, self.key, self.nack_at = present, rise_ns, key, nack_at
        self.key_ack = key_ack       # False: a faulty part that sends the key byte but no ACK after it
        self.t_pzl, self.t_plz = t_pzl, t_plz
        self.clk, self.dio = Line(), Line()
        self.dio.dev_low = dio_stuck
        self.dio_stuck = dio_stuck
        if dio_stuck:
            self.dio.level = 0
        self.ev = []                 # (t, seq, action): the device's own scheduled changes
        self.seq = 0
        self.now = 0.0
        # protocol state
        self.active = False
        self.nbit = 0
        self.shift = 0
        self.nbyte = 0
        self.reading = False
        self.read_done = False
        self.acking = False
        self.t_start = 0.0
        self.addr = 0                # "once electrified, the default address is C0H"
        self.fixed = False
        self.have_addr = False
        self.ram = [0] * 6
        self.on, self.brightness = False, 0
        # records
        self.log = []                # (t, kind, value): start, cmd, data, key, stop
        self.errors = []
        self.seen = {}
        self.t_clk_rise = self.t_clk_fall = self.t_dio = None
        self.t_stop = None
        self.dio_by_host = False     # the last DIO change was the host's

    # ------------------------------------------------------------ plumbing
    def _sched(self, t, what):
        self.seq += 1
        heapq.heappush(self.ev, (t, self.seq, what))

    def _note(self, name, v, least=None):
        v = round(v, 3)
        if name not in self.seen or v < self.seen[name]:
            self.seen[name] = v
        if least is not None and v < least:
            self.errors.append(f"{name} {v} ns < {least} at {self.now:.0f}")

    def _update(self, line, t):
        """Recompute a line after one of its drivers changed at t."""
        low = line.host_low or line.dev_low
        if low:
            line.rise_at = None
            if line.level:
                line.level = 0
                self._edge(line, 0, t)
        elif not line.level and line.rise_at is None:
            line.rise_at = t + self.rise_ns
            self._sched(line.rise_at, ("rise", line))

    def _advance(self, t):
        while self.ev and self.ev[0][0] <= t:
            te, _, what = heapq.heappop(self.ev)
            self.now = te
            if what[0] == "rise":
                line = what[1]
                if line.rise_at == te and not (line.host_low or line.dev_low):
                    line.rise_at = None
                    line.level = 1
                    self._edge(line, 1, te)
            else:                    # ("dio", low)
                if not self.dio_stuck:
                    self.dio.dev_low = what[1]
                    self.dio_by_host = False
                    self._update(self.dio, te)
        self.now = t

    def feed(self, t, clk_low, dio_low):
        self._advance(t)
        if bool(clk_low) != self.clk.host_low:
            self.clk.host_low = bool(clk_low)
            self._update(self.clk, t)
        if bool(dio_low) != self.dio.host_low:
            self.dio.host_low = bool(dio_low)
            self.dio_by_host = True
            self._update(self.dio, t)

    def drive(self, t):
        self._advance(t)
        return (not self.clk.level and not self.clk.host_low,
                not self.dio.level and not self.dio.host_low)

    def next_change(self, t):
        self._advance(t)
        return self.ev[0][0] if self.ev else None

    def levels(self, t):
        self._advance(t)
        return self.clk.level, self.dio.level

    # ------------------------------------------------------------ protocol
    def _edge(self, line, level, t):
        self.now = t
        if line is self.dio:
            if self.clk.level:
                if not level:
                    self._start(t)
                elif self.active:
                    self._stop(t)
            elif self.active and self.dio_by_host and self.t_clk_rise is not None:
                self._note("hold", t - self.t_clk_rise, T_HOLD)   # a data change, CLK low
            self.t_dio = t
            return
        if not self.active:
            if level:
                self.t_clk_rise = t
            else:
                self.t_clk_fall = t
            return
        if level:
            self._clk_rise(t)
        else:
            self._clk_fall(t)

    def _start(self, t):
        if self.active:
            self.errors.append(f"DIO fell while CLK was high inside a transfer at {t:.0f}")
        if self.t_stop is not None:
            self._note("bus_free", t - self.t_stop)
        self.active, self.nbit, self.shift, self.nbyte = True, 0, 0, 0
        self.reading = self.read_done = False
        self.have_addr = False
        self.t_start = t
        self.t_clk_rise = None
        self.log.append((t, "start", 0))

    def _stop(self, t):
        if self.nbit != 1:                          # exactly the CLK rise that precedes the STOP
            self.errors.append(f"STOP inside a byte (bit {self.nbit}) at {t:.0f}")
        if self.t_clk_rise is not None:
            self._note("stop_setup", t - self.t_clk_rise, T_SETUP)
        self.active = False
        self.t_stop = t
        self._sched(t, ("dio", False))              # "serial communication is initialized"
        self.log.append((t, "stop", 0))

    def _clk_rise(self, t):
        if self.t_clk_fall is not None:
            self._note("clk_low", t - self.t_clk_fall, T_PWCLK)
        if self.t_clk_rise is not None:
            if self.reading:
                self._note("period_key", t - self.t_clk_rise, T_PERIOD_KEY)
            else:
                self._note("period", t - self.t_clk_rise, T_PERIOD)
        self.t_clk_rise = t
        self.nbit += 1
        if not self.reading and self.nbit <= 8:
            if self.t_dio is not None and self.dio_by_host:
                self._note("setup", t - self.t_dio, T_SETUP)
            self.shift |= self.dio.level << (self.nbit - 1)

    def _clk_fall(self, t):
        if self.t_clk_rise is None:                 # the fall that follows START
            self._note("start_hold", t - self.t_start, T_HOLD)
            self.t_clk_fall = t
            return
        self._note("clk_high", t - self.t_clk_rise, T_WAIT)
        self.t_clk_fall = t
        if self.reading:
            if self.nbit < 8:                       # the next key bit
                self._sched_bit(t, (self.key >> self.nbit) & 1)
            elif self.nbit == 8:                    # "the chip is automatically lowered at ACK"
                self._sched_bit(t, 0 if self.key_ack else 1)
            else:
                self._sched(t + self.t_plz, ("dio", False))
                self.log.append((t, "key", self.key))
                self.reading, self.read_done, self.nbit = False, True, 0
            return
        if self.nbit == 8:
            ack = self.present and self.nack_at != self.nbyte and not self.read_done
            self.acking = ack
            if ack:                                 # ACK "at the falling edge of the 8th clock"
                self._sched(t + self.t_pzl, ("dio", True))
        elif self.nbit == 9:                        # "released at the end of the 9th clock"
            b, self.nbit, self.shift = self.shift, 0, 0
            if self.acking:
                self._byte(t, b)
                if self.reading:                    # the first key bit comes out now
                    self._sched_bit(t, self.key & 1)
                else:
                    self._sched(t + self.t_plz, ("dio", False))
            self.nbyte += 1

    def _sched_bit(self, t, bit):
        if bit:
            self._sched(t + self.t_plz, ("dio", False))
        else:
            self._sched(t + self.t_pzl, ("dio", True))

    def _byte(self, t, b):
        if self.nbyte == 0:
            self.log.append((t, "cmd", b))
            kind = b >> 6
            if kind == 1:                           # data command
                if b & 0x08:
                    self.errors.append(f"test mode set by {b:#04x}")
                if b & 0x01 or b & 0x30:
                    self.errors.append(f"data command {b:#04x}: B0 = 1 or B5/B4 set are not permitted")
                self.fixed = bool(b & 0x04)
                if b & 0x02:
                    self.reading = True
            elif kind == 2:                         # display control
                self.on, self.brightness = bool(b & 0x08), b & 7
            elif kind == 3:                         # address command
                self.addr, self.have_addr = b & 0x0F, True
            else:
                self.errors.append(f"byte {b:#04x} is no command")
        else:
            self.log.append((t, "data", b))
            if not self.have_addr:
                self.errors.append(f"data byte {b:#04x} without an address command")
            elif self.addr < 6:                     # "C6H or higher: the data will be ignored"
                self.ram[self.addr] = b
                if not self.fixed:
                    self.addr += 1

    # ------------------------------------------------------------ results
    def bytes_seen(self):
        return [v for _, k, v in self.log if k in ("cmd", "data")]

    def transactions(self):
        """[[bytes...], ...] between each START and STOP, a read key as ('key', v)."""
        out, cur = [], None
        for _, k, v in self.log:
            if k == "start":
                cur = []
            elif k == "stop":
                if cur is not None:
                    out.append(cur)
                cur = None
            elif cur is not None:
                cur.append(("key", v) if k == "key" else v)
        return out
