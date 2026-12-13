"""An RDM responder (or several) on a DMX512 line, as the controller's RS-485
transceiver pins see it, written from ANSI E1.20-2010: section 3 (Tables 3-1
to 3-4, 3.1.3 driver shutoff), 6.2 (packet format, 6.2.11 checksum), 7.5
(DISC_UNIQUE_BRANCH and its response, Tables 7-1 and 7-2), Appendix A (the
constants). Not written from the firmware.

    bus.feed(t_ns, tx, de)     the controller's DI and DE, on every change
    bus.drive(t_ns) -> ro      the transceiver's RO: the line, mark = 1
    bus.next_change(t_ns)

The line is the wired AND of everything driving it (a collision of two
responders gives the low level wherever either sends low; a real RS-485
collision is not that tidy, so this is one possible outcome, not the only
one); undriven, the bias network holds mark (E1.20 2.4.1's bias requirement).

What is checked on the controller, against Table 3-1 line 1 and Table 3-2
(violations in .errors; the smallest and largest seen in .seen, ns):
    BREAK 176..352 us, MARK AFTER BREAK 12..88 us
    slots: 8N2 at 4 us per bit, every edge on the slot's bit grid (grid)
    inter-slot time 0..2.0 ms (interslot = start edge to start edge - 44 us)
    the checksum (6.2.11) and the message length (6.2.3)
    driver on for the whole packet, off within 88 us of its end when a
        response is expected (de_off, measured from the end of the 2nd stop bit)
    spacing before the next BREAK: 176 us after a response or a broadcast,
        3.0 ms after an unanswered request, 5.8 ms after a discovery request
A responder answers 176 us .. 2.0 ms after the end of the request (Table
3-4): `delay_us`. Faults it can inject: `fault` = "cs", "none", "short_break"
(60 us), "long_break" (500 us), "stop" (a slot's stop bit low), "cut" (stops
after `fault_at` slots).
"""
import bisect

SC_RDM, SC_SUB = 0xCC, 0x01
CC_DISC, CC_GET, CC_SET = 0x10, 0x20, 0x30
PID_DUB, PID_MUTE, PID_UNMUTE = 0x0001, 0x0002, 0x0003
PID_DEVICE_INFO, PID_START_ADDRESS, PID_IDENTIFY = 0x0060, 0x00F0, 0x1000
ACK, NACK_REASON = 0x00, 0x02
NR_UNKNOWN_PID = 0x0000
BROADCAST = 0xFFFFFFFFFFFF
BIT = 4000.0                        # ns
SLOT = 11 * BIT


def checksum(bs):
    return sum(bs) & 0xFFFF


def packet(dest, src, tn, port, cc, pid, pd=b"", sub=0, count=0):
    """An RDM packet (Table 6-2) with its checksum."""
    body = bytes([SC_RDM, SC_SUB, 24 + len(pd)]) + dest.to_bytes(6, "big") + src.to_bytes(6, "big") \
        + bytes([tn, port, count]) + sub.to_bytes(2, "big") + bytes([cc]) + pid.to_bytes(2, "big") \
        + bytes([len(pd)]) + bytes(pd)
    return body + checksum(body).to_bytes(2, "big")


def dub_response(uid, preamble=7):
    """Table 7-1: preamble, separator, the UID and the checksum encoded."""
    euid = b"".join(bytes([b | 0xAA, b | 0x55]) for b in uid.to_bytes(6, "big"))
    cs = checksum(euid)
    ecs = bytes([(cs >> 8) | 0xAA, (cs >> 8) | 0x55, (cs & 0xFF) | 0xAA, (cs & 0xFF) | 0x55])
    return bytes([0xFE] * preamble + [0xAA]) + euid + ecs


def dub_decode(slots):
    """Table 7-2, as a controller does it: (uid, checksum ok) or None."""
    s = bytes(slots)
    while s[:1] == b"\xFE":
        s = s[1:]
    if s[:1] != b"\xAA" or len(s) != 17:
        return None
    e = s[1:]
    uid = bytes(e[2 * i] & e[2 * i + 1] for i in range(6))
    cs = ((e[12] & e[13]) << 8) | (e[14] & e[15])
    return int.from_bytes(uid, "big"), cs == checksum(e[:12])


def slot_edges(edges, t, byte, level, stop_low=False):
    """Append the level changes of one slot starting at t; returns the level after it."""
    bits = [0] + [(byte >> i) & 1 for i in range(8)] + ([0, 1] if stop_low else [1, 1])
    for k, v in enumerate(bits):
        if v != level:
            edges.append((t + k * BIT, v))
            level = v
    return level


class Responder:
    def __init__(self, uid, delay_us=200.0, fault=None, fault_at=0, preamble=7, interslot_us=0.0,
                 break_us=180.0, mab_us=14.0, bit_err=0.0):
        self.uid, self.delay, self.fault, self.fault_at = uid, delay_us * 1000, fault, fault_at
        self.preamble, self.interslot = preamble, interslot_us * 1000
        self.break_ns, self.mab_ns, self.bit_err = break_us * 1000, mab_us * 1000, bit_err
        self.muted = False
        self.start_address, self.identify = 1, 0
        self.out = [(0.0, 1)]                # this responder's line contribution
        self.sent = []                       # (t_start, t_end, kind, slots)

    def answer(self, pkt):
        """What this responder sends for a valid controller packet: None,
        ("dub", slots) or ("rdm", slots)."""
        dest = int.from_bytes(pkt[3:9], "big")
        src = int.from_bytes(pkt[9:15], "big")
        tn, cc, pid, pdl = pkt[15], pkt[20], int.from_bytes(pkt[21:23], "big"), pkt[23]
        pd = pkt[24:24 + pdl]
        mine = dest == self.uid
        vendorcast = dest == ((self.uid >> 32) << 32 | 0xFFFFFFFF)
        if not (mine or dest == BROADCAST or vendorcast):
            return None

        def reply(rtype, data=b""):
            return ("rdm", packet(src, self.uid, tn, rtype, cc + 1, pid, data))
        if cc == CC_DISC and pid == PID_DUB:
            lo, hi = int.from_bytes(pd[:6], "big"), int.from_bytes(pd[6:12], "big")
            if self.muted or not lo <= self.uid <= hi:
                return None
            return ("dub", dub_response(self.uid, self.preamble))
        if cc == CC_DISC and pid in (PID_MUTE, PID_UNMUTE):
            self.muted = pid == PID_MUTE
            return reply(ACK, b"\x00\x00") if mine else None
        if not mine:                         # broadcast GET/SET: act, never answer (6.2.10.1)
            if cc == CC_SET and pid == PID_START_ADDRESS:
                self.start_address = int.from_bytes(pd, "big")
            return None
        if cc == CC_GET and pid == PID_START_ADDRESS:
            return reply(ACK, self.start_address.to_bytes(2, "big"))
        if cc == CC_SET and pid == PID_START_ADDRESS:
            self.start_address = int.from_bytes(pd, "big")
            return reply(ACK)
        if cc == CC_GET and pid == PID_DEVICE_INFO:
            return reply(ACK, bytes.fromhex("0100") + bytes(17))
        if cc == CC_SET and pid == PID_IDENTIFY:
            self.identify = pd[0]
            return reply(ACK)
        return reply(NACK_REASON, NR_UNKNOWN_PID.to_bytes(2, "big"))

    def schedule(self, t_eop, kind, slots):
        """Put the answer on the line from t_eop + delay; returns its end time."""
        if self.fault == "none":
            return None
        slots = bytearray(slots)
        if self.fault == "cs":
            slots[-1] ^= 0x02                # (bit 1: in a discovery response bit 0 of this slot is a fixed 1)
        if self.fault == "cut":
            slots = slots[:self.fault_at]
        t = t0 = t_eop + self.delay
        e, level = self.out, 1
        if kind == "rdm":
            brk = {"short_break": 60e3, "long_break": 500e3}.get(self.fault, self.break_ns)
            e.append((t, 0))
            e.append((t + brk, 1))
            t += brk + self.mab_ns
        bit_scale = 1.0 + self.bit_err
        for i, b in enumerate(slots):
            seg = []
            level = slot_edges(seg, 0.0, b, level, stop_low=self.fault == "stop" and i == self.fault_at)
            e.extend((t + dt * bit_scale, v) for dt, v in seg)
            t += SLOT * bit_scale + self.interslot
        if level != 1:
            e.append((t - BIT * bit_scale, 1))
        self.sent.append((t0, t, kind, bytes(slots)))
        return t


class Bus:
    """The line with one controller port and any number of responders."""

    def __init__(self, responders=(), echo=True):
        self.resp = list(responders)
        self.echo = echo                     # the transceiver's receiver stays on while it drives
        self.ctl = [(0.0, 1)]                # the controller's line contribution
        self.tx, self.de = 1, 0
        self.errors, self.seen = [], {}
        self.packets = []                    # (t_break, t_eop, slots) of valid controller packets
        self.state = "idle"
        self.t_fall = self.t_rise = None
        self.slots, self.slot_t = [], None
        self.need = None
        self.t_eop = None
        self.t_de_off = None
        self.next_ok = None                  # (earliest next BREAK, why)
        self.expect = False

    def _note(self, name, v):
        v = round(v, 3)
        lo, hi = self.seen.get(name, (v, v))
        self.seen[name] = (min(lo, v), max(hi, v))

    @staticmethod
    def _level(edges, t):
        i = bisect.bisect_right(edges, (t, 2)) - 1
        return edges[max(i, 0)][1]

    def line(self, t, with_ctl=True):
        v = self._level(self.ctl, t) if with_ctl else 1
        for r in self.resp:
            v &= self._level(r.out, t)
        return v

    def drive(self, t):
        self._advance(t)
        return self.line(t, with_ctl=self.echo)

    def next_change(self, t):
        self._advance(t)
        cand = []
        for r in self.resp:
            i = bisect.bisect_right(r.out, (t, 2))
            if i < len(r.out):
                cand.append(r.out[i][0])
        if self.state == "slot":
            cand.append(self.slot_t + 10.6 * BIT)
        return min(cand) if cand else None

    def feed(self, t, tx, de):
        self._advance(t)
        if de != self.de:
            self.de = de
            if not de:
                self.t_de_off = t
                if self.state not in ("idle", "done"):
                    self.errors.append(f"driver off inside a packet ({self.state}) at {t:.0f}")
                    self.state = "idle"
                elif self.t_eop is not None and self.expect:
                    self._note("de_off", t - self.t_eop)
                    if t - self.t_eop > 88e3:
                        self.errors.append(f"driver off {t - self.t_eop:.0f} ns after the packet (88 us)")
        level = tx if de else 1
        if level != self.ctl[-1][1]:
            self.ctl.append((t, level))
            self._edge(t, level)
        self.tx = tx

    # ------------------------------------------------------------ the controller's packet
    def _edge(self, t, level):
        if self.state in ("idle", "done"):
            if not level:
                self.state, self.t_fall = "break", t
        elif self.state == "break":
            brk = t - self.t_fall
            self._note("break", brk)
            if not 176e3 <= brk <= 352e3:
                self.errors.append(f"BREAK {brk:.0f} ns")
            if self.next_ok is not None and self.t_fall < self.next_ok[0]:
                self.errors.append(f"BREAK at {self.t_fall:.0f}, {self.next_ok[1]} allows it from {self.next_ok[0]:.0f}")
            if self.next_ok is not None:
                self._note("spacing_" + self.next_ok[1], self.t_fall - self.next_ok[2])
            self.state, self.t_rise, self.slots, self.need = "mab", t, [], None
            self.t_break = self.t_fall
        elif self.state in ("mab", "gap"):
            if not level:
                if self.state == "mab":
                    mab = t - self.t_rise
                    self._note("mab", mab)
                    if not 12e3 <= mab <= 88e3:
                        self.errors.append(f"MARK AFTER BREAK {mab:.0f} ns")
                else:
                    gap = t - self.slot_t - SLOT
                    self._note("interslot", gap)
                    if not -1 <= gap <= 2.0e6:
                        self.errors.append(f"inter-slot time {gap:.0f} ns")
                self.state, self.slot_t = "slot", t

    def _advance(self, t):
        while self.state == "slot" and t >= self.slot_t + 10.5 * BIT:
            self._slot()

    def _slot(self):
        t0 = self.slot_t
        bits = [self._level(self.ctl, t0 + (k + 0.5) * BIT) for k in range(11)]
        if bits[0] or not (bits[9] and bits[10]):
            self.errors.append(f"slot {len(self.slots)} framing {bits}")
        for te, _ in self.ctl[bisect.bisect_left(self.ctl, (t0, 0)):]:
            if te > t0 + 10.5 * BIT:
                break
            self._note("grid", abs(te - t0 - round((te - t0) / BIT) * BIT))
        self.slots.append(sum(b << i for i, b in enumerate(bits[1:9])))
        self.state = "gap"
        if len(self.slots) == 3:
            self.need = self.slots[2] + 2
        if self.need is not None and len(self.slots) == self.need:
            self._packet(t0 + SLOT)

    def _packet(self, t_eop):
        pkt = bytes(self.slots)
        self.state, self.t_eop = "done", t_eop
        if pkt[0] != SC_RDM or pkt[1] != SC_SUB or checksum(pkt[:-2]) != int.from_bytes(pkt[-2:], "big"):
            self.errors.append(f"faulty packet {pkt.hex()}")
            self.next_ok, self.expect = None, False
            return
        self.packets.append((self.t_break, t_eop, pkt))
        dub = pkt[20] == CC_DISC and int.from_bytes(pkt[21:23], "big") == PID_DUB
        dest = int.from_bytes(pkt[3:9], "big")
        self.expect = dub or (dest & 0xFFFFFFFF) != 0xFFFFFFFF
        ends = []
        for r in self.resp:
            a = r.answer(pkt)
            if a is not None:
                end = r.schedule(t_eop, *a)
                if end is not None:
                    ends.append(end)
        if dub:                              # Table 3-2 line 2
            self.next_ok = (t_eop + 5.8e6, "discovery", t_eop)
        elif not self.expect:                # line 6
            self.next_ok = (t_eop + 176e3, "broadcast", t_eop)
        elif ends:                           # line 4
            self.next_ok = (max(ends) + 176e3, "response", max(ends))
        else:                                # line 5
            self.next_ok = (t_eop + 3.0e6, "lost", t_eop)


# ---------------------------------------------------------------- host side
# What the host pushes to and pops from firmware/rdm_ctrl.pasm (its header).

RTO = 5596
F_DUB, F_NONE, F_CS, F_FRAME, F_SHORT, F_BREAK, F_OVF, F_FMT = (1 << b for b in range(16, 24))


def request_words(pkt_without_checksum, mode):
    p = bytes(pkt_without_checksum)
    return [len(p) | (mode << 9)] + [int.from_bytes(p[i:i + 4], "little") for i in range(0, len(p), 4)]


def parse(words):
    """(slots received, flags, turnaround in us or None) for one exchange's words."""
    assert words and words[-1] >> 31 and not any(w >> 31 for w in words[:-1]), [hex(w) for w in words]
    flags = words[-1] & 0x00FF0000
    if len(words) == 1:
        return b"", flags, None
    return bytes(w & 0xFF for w in words[1:-1]), flags, (RTO - words[0] + 4) / 2
