"""The digital side of an AS-Interface transceiver in master mode with one
slave on the line, for the blind test's second round (docs/blind2/asi.md).

Written from public documents, not from the standard (EN 50295 / IEC 62026-2
is not free) and not from the firmware:
* IDT "ASI4U / ASI4U-E / ASI4U-F Datasheet" (January 26, 2016): section 3.4
  and Table 3.2 (the master calls and the slave's answers), section 4.12
  (the UART: Manchester-II, idle high, "falling (= '0') or rising (= '1')
  signal transitions in the middle of every bit time", parity "excluding
  start and end bits, including the parity bit", the error list), the master
  mode pins (a Manchester-II send input and a Manchester-II receive output);
* IDT "SAP51 / SAP5S Datasheet" (January 28, 2016), master mode: the receive
  output repeats the send input 4.9 to 6.5 us later;
* Siemens "AS-Interface / ASIsafe System Manual" 11/2008, sections 4.2.4 and
  4.3: 6 us per bit, pulses at n x 3 us (+1 / -0.5 us), master pause "at
  least 2 bit times, max. 10", slave pause 1.5 to 2 bit times.

    bus = AsiBus(address=1)
    bus.feed(t_ns, tx)              # the master's Manchester-II send signal
    level, oe = bus.drive(t_ns)     # the receive signal (always driven)
    bus.next_change(t_ns)

What a real line adds (pulse shaping, amplitude, the alternation and timing
of the pulses) is in the transceiver and is not modelled: this is the logic
the transceiver's digital pins show. Violations by the master are in
`errors`, measured figures in `seen` (ns, or bit times where named so).
"""
import bisect

BIT, HALF = 6000.0, 3000.0
GRID_TOL = 500.0               # the tighter side of "+1 / -0.5 us"
PAUSE_MIN_BITS = 1.5           # the slave pause the next request must respect

# CB, I4..I0 of the calls a slave answers (ASI4U data sheet, Table 3.2)
READ_IO, READ_ID, READ_STATUS, RESET, DELETE_ADDR = 0b10000, 0b10001, 0b11110, 0b11100, 0b00000


def parity(bits):
    return sum(bits) & 1


class AsiBus:
    def __init__(self, address=1, inputs=0x5, io_code=0x7, id_code=0xF, status=0x0, pause_bits=3.0,
                 loopback_ns=5700.0, slave_bit_ns=BIT, fault=None):
        self.address, self.inputs, self.io_code, self.id_code, self.status = address, inputs, io_code, id_code, status
        self.pause_bits, self.loopback, self.sbit, self.fault = pause_bits, loopback_ns, slave_bit_ns, fault
        self.outputs = self.params = None
        self.errors, self.seen, self.telegrams, self.responses = [], {}, [], []
        self.tx, self.edges = 1, []            # the master's signal: level and (t, level) changes
        self.t0 = None                         # the fall in the middle of the start bit of a request
        self.t_req_end = self.t_resp_end = self.t_prev_start = None
        self.wave = None                       # (t_start, t_end, [times], [levels]) of the slave response

    def _min(self, name, v):
        self.seen[name] = min(self.seen.get(name, v), v)

    def _max(self, name, v):
        self.seen[name] = max(self.seen.get(name, v), v)

    # ------------------------------------------------------------ the master's side
    def feed(self, t, tx):
        self._poll(t)
        if tx == self.tx:
            return
        self.tx = tx
        self.edges.append((t, tx))
        if self.wave and self.wave[0] - HALF < t < self.wave[1]:
            self.errors.append(f"the master sends at {t:.0f} ns, inside the slave response")
        if self.t0 is None:
            if tx:
                self.errors.append(f"a rise on an idle line at {t:.0f} ns")
                return
            self.t0, self.req_edges = t, [(t, 0)]
            start = t - HALF                   # the start bit began half a bit before its edge
            if self.t_resp_end is not None:
                self._min("pause_after_response_bits", (start - self.t_resp_end) / BIT)
                if start - self.t_resp_end < PAUSE_MIN_BITS * BIT:
                    self.errors.append(f"request {start - self.t_resp_end:.0f} ns after a response")
            elif self.t_req_end is not None:
                self._min("pause_after_silence_bits", (start - self.t_req_end) / BIT)
            if self.t_prev_start is not None:
                self._min("cycle_ns", start - self.t_prev_start)
            self.t_prev_start, self.t_resp_end = start, None
        else:
            n = (t - self.t0) / HALF
            self._max("edge_err_ns", abs(n - round(n)) * HALF)
            if abs(n - round(n)) * HALF > GRID_TOL:
                self.errors.append(f"edge {t - self.t0:.0f} ns after the first: off the 3 us grid")
            self.req_edges.append((t, tx))

    def _poll(self, t):
        if self.t0 is not None and t >= self.t0 + 13 * BIT + HALF:
            self._request()

    def _request(self):
        t0, edges = self.t0, self.req_edges
        self.t0 = None
        t_end = t0 + 13 * BIT + HALF
        self.t_req_end = t_end

        def at(x):
            lv = 1
            for te, l in edges:
                if te <= x:
                    lv = l
            return lv

        bits, ok = [], True
        for k in range(14):
            a, b = at(t0 + k * BIT - HALF / 2), at(t0 + k * BIT + HALF / 2)
            ok &= a != b
            bits.append(b)
        if at(t_end + 1) != 1 or edges[-1][0] > t0 + 13 * BIT + GRID_TOL:
            ok = False
        self.seen["request_ns"] = edges[-1][0] - t0 + BIT          # start of the start bit to the end of the end bit
        self.telegrams.append(bits)
        if not ok:
            self.errors.append(f"request {bits}: not Manchester-II of 14 bits")
            return
        if bits[0] != 0 or bits[13] != 1 or parity(bits[1:13]):
            self.errors.append(f"request {bits}: start, end or parity bit wrong")
            return
        cb, addr = bits[1], int("".join(map(str, bits[2:7])), 2)
        info = int("".join(map(str, bits[7:12])), 2)
        resp = self._slave(cb, addr, info)
        self.responses.append(resp)
        if resp is not None and self.fault != "none":
            self._respond(resp, t_end + self.pause_bits * BIT)

    def _slave(self, cb, addr, info):
        """I3..I0 of the answer, or None (ASI4U data sheet, Table 3.2)."""
        if addr != self.address:
            return None
        if not cb:
            if addr == 0:                      # Address_Assignment
                self.address = info
                return 0b0110
            if info & 0x10:                    # Write_Parameter
                self.params = info & 15
                return self.params
            self.outputs = info & 15           # Data_Exchange
            return self.inputs
        if info == READ_IO:
            return self.io_code
        if info == READ_ID:
            return self.id_code
        if info == READ_STATUS:
            return self.status
        if info == RESET:
            self.outputs = self.params = None
            return 0b0110
        if info == DELETE_ADDR:
            self.address = 0
            return 0b0000
        return None

    # ------------------------------------------------------------ the slave's side
    def _respond(self, nibble, t_start):
        """ST, I3..I0, PB, EB from t_start (the beginning of the start bit)."""
        b = self.sbit
        info = [(nibble >> i) & 1 for i in (3, 2, 1, 0)]
        bits = [0] + info + [parity(info), 1]
        if self.fault == "parity":
            bits[5] ^= 1
        if self.fault == "end":
            bits[6] = 0
        if self.fault == "long":
            bits.append(0)                     # an eighth bit where the pause should be
        halves = []
        for i, bit in enumerate(bits):
            halves += [1 - bit, bit]
            if self.fault == "code" and i == 3:
                halves[-2:] = [halves[-3], halves[-3]]       # no transition in the middle of I1
        times, levels, lv = [], [], 1
        for i, h in enumerate(halves):
            if h != lv:
                times.append(t_start + i * b / 2)
                levels.append(h)
                lv = h
        t_end = t_start + len(bits) * b
        if lv != 1:
            times.append(t_end)
            levels.append(1)
        self.wave = (t_start, t_end, times, levels)
        self.t_resp_end = t_start + 7 * b
        self.seen["response_start_ns"] = t_start - self.t_req_end

    def drive(self, t):
        if self.wave and self.wave[0] <= t < self.wave[1] + BIT:
            _, _, times, levels = self.wave
            i = bisect.bisect_right(times, t)
            return (levels[i - 1] if i else 1), 1
        lv = 1                                 # the echo of the send signal
        for te, l in reversed(self.edges[-40:]):
            if te + self.loopback <= t:
                lv = l
                break
        return lv, 1

    def next_change(self, t):
        c = [self.t0 + 13 * BIT + HALF] if self.t0 is not None else []
        if self.wave:
            c += [self.wave[0], self.wave[1] + BIT] + self.wave[2]
        c += [te + self.loopback for te, _ in self.edges[-40:]]
        c = [x for x in c if x > t]
        return min(c) if c else None
