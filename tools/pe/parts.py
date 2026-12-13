"""Pin-level models of three real parts, for the bench script's model runs
(fpga/kv260/host/bench_parts.py): a Winbond W25Q-style SPI NOR flash, a
Microchip 24LC256-style I2C EEPROM and a Maxim DS18B20-style 1-Wire thermometer.

Each model sees the resolved levels of the pads it is wired to and returns
the pads it pulls low:

    low = part.tick(t, pads)     # t in seconds, pads a bitmask; low: a bitmask

A model is written from the parts' datasheets as remembered (command set,
framing, timing windows), not checked against a real part: the board run is
what checks the script against the parts. Times are parameters, so a test can
shorten the slow ones (a 4 kB erase, an EEPROM write cycle, a conversion).
"""
import random


def crc8_maxim(data):
    """Dallas/Maxim CRC-8 (x^8 + x^5 + x^4 + 1, LSB first, init 0): the DS18B20's ROM and
    scratchpad check byte. crc8_maxim(bytes + [crc]) == 0 for good data."""
    crc = 0
    for b in data:
        for _ in range(8):
            mix = (crc ^ b) & 1
            crc >>= 1
            if mix:
                crc ^= 0x8C
            b >>= 1
    return crc


class SpiNorFlash:
    """W25Q32/64/128JV-style flash, SPI mode 0 (mode 3 would work the same way):
    MOSI taken on SCK rising, MISO changed on SCK falling, driven only while /CS is
    low. Commands: 0x9F JEDEC ID, 0x5A SFDP (3 address bytes, 1 dummy), 0x05 status 1
    (WIP bit 0, WEL bit 1), 0x06 / 0x04 write enable / disable, 0x20 4 kB sector
    erase, 0x02 page program (wraps inside the 256-byte page, bits only cleared),
    0x03 read (continues to the end of the array, then wraps). Erase and program
    start when /CS rises after a whole command, only with WEL set; they set WIP for
    t_erase / t_program and then clear WIP and WEL. While WIP is set every command
    but 0x05 is ignored. Pads: sck, mosi, miso, cs (PMOD pad numbers)."""

    SFDP = bytes.fromhex("53464450" "06010001" "ff00060110000000")   # "SFDP", rev 1.6, 1 header; parameter header

    def __init__(self, sck, mosi, miso, cs, jedec=(0xEF, 0x40, 0x17), size=8 << 20,
                 t_erase=45e-3, t_program=0.7e-3):
        self.sck, self.mosi, self.miso, self.cs = sck, mosi, miso, cs
        self.jedec, self.size = bytes(jedec), size
        self.t_erase, self.t_program = t_erase, t_program
        self.mem = {}                 # 4 kB sector -> bytearray; absent = erased
        self.wel, self.busy_until = False, -1.0
        self.pcs, self.psck = 1, 0
        self.out = 1
        self.log = []                 # (command, address) per command /CS frame
        self._frame()

    def _frame(self):
        self.bits, self.byte, self.rx = 0, 0, bytearray()
        self.tx, self.tx_bits, self.reading = [], [], None

    def byte_at(self, a):
        a %= self.size
        s = self.mem.get(a >> 12)
        return 0xFF if s is None else s[a & 0xFFF]

    def _sector(self, a):
        return self.mem.setdefault((a % self.size) >> 12, bytearray(b"\xff" * 4096))

    def busy(self, t):
        return t < self.busy_until

    def _got_byte(self, t):
        rx = self.rx
        cmd = rx[0]
        if self.busy(t) and cmd != 0x05:
            return
        if len(rx) == 1:
            if cmd == 0x9F:
                self.tx = list(self.jedec) + [0xFF] * 4
            elif cmd == 0x05:
                self.reading = "status"
        if cmd in (0x03, 0x5A) and len(rx) == (4 if cmd == 0x03 else 5):
            self.reading = ("read", int.from_bytes(rx[1:4], "big")) if cmd == 0x03 else \
                ("sfdp", int.from_bytes(rx[1:4], "big"))

    def _next_out(self, t):
        if self.tx:
            return self.tx.pop(0)
        r = self.reading
        if r == "status":
            return int(self.busy(t)) | (self.wel << 1)
        if r and r[0] == "read":
            self.reading = ("read", r[1] + 1)
            return self.byte_at(r[1])
        if r and r[0] == "sfdp":
            self.reading = ("sfdp", r[1] + 1)
            return self.SFDP[r[1]] if r[1] < len(self.SFDP) else 0xFF
        return None

    def _end(self, t):
        """/CS rose: run a write-type command that arrived whole."""
        rx = self.rx
        if not rx or (self.busy(t) and rx[0] != 0x05):
            return
        cmd = rx[0]
        self.log.append((cmd, int.from_bytes(rx[1:4], "big") if len(rx) >= 4 else None))
        if cmd == 0x06 and len(rx) == 1:
            self.wel = True
        elif cmd == 0x04 and len(rx) == 1:
            self.wel = False
        elif cmd == 0x20 and len(rx) == 4 and self.wel:
            self.mem.pop((int.from_bytes(rx[1:4], "big") % self.size) >> 12, None)
            self.wel, self.busy_until = False, t + self.t_erase
        elif cmd == 0x02 and len(rx) >= 5 and self.wel:
            a = int.from_bytes(rx[1:4], "big")
            page, off = a & ~0xFF, a & 0xFF
            for i, b in enumerate(rx[4:][-256:]):
                p = page | ((off + i) & 0xFF)
                s = self._sector(p)
                s[p & 0xFFF] &= b
            self.wel, self.busy_until = False, t + self.t_program

    def tick(self, t, pads):
        cs, sck, mosi = (pads >> self.cs) & 1, (pads >> self.sck) & 1, (pads >> self.mosi) & 1
        if self.pcs and not cs:
            self._frame()
            self.out = 1
        elif cs and not self.pcs:
            self._end(t)
        elif not cs:
            if sck and not self.psck:                  # rising: take MOSI
                self.byte = ((self.byte << 1) | mosi) & 0xFF
                self.bits += 1
                if self.bits == 8:
                    self.rx.append(self.byte)
                    self.bits, self.byte = 0, 0
                    self._got_byte(t)
            elif self.psck and not sck:                # falling: the next MISO bit
                if not self.tx_bits:
                    b = self._next_out(t) if self.bits == 0 else None
                    if b is not None:
                        self.tx_bits = [(b >> i) & 1 for i in range(7, -1, -1)]
                if self.tx_bits:
                    self.out = self.tx_bits.pop(0)
        self.pcs, self.psck = cs, sck
        return 0 if cs or self.out else 1 << self.miso


class Eeprom24:
    """24LC256-style I2C EEPROM: 32 kB, 7-bit address (0x50 with A2..A0 tied low),
    two address bytes (high first), 64-byte write pages (the address wraps inside
    the page), a write cycle of t_wr after the STOP during which the part doesn't
    acknowledge its address (ACK polling), sequential reads that wrap at the end
    of the array. No clock stretching (the part has none). Pads: sda, scl."""

    def __init__(self, sda, scl, addr=0x50, size=32768, t_wr=5e-3, mem=None):
        self.sda, self.scl, self.addr, self.size, self.t_wr = sda, scl, addr, size, t_wr
        self.mem = bytearray(mem) if mem is not None else bytearray(b"\xff" * size)
        self.ptr, self.busy_until = 0, -1.0
        self.low = 0
        self.psda = self.pscl = 1
        self.state, self.bits, self.byte, self.rw = "idle", 0, 0, 0
        self.abytes, self.page = [], []
        self.send = 0
        self.log = []                 # ("W"|"R", [bytes]) per addressed transfer; ("busy", t) NACKs

    def _sda(self, level):
        self.low = 0 if level else 1 << self.sda

    def _commit(self, t):
        if self.page:
            base = self.ptr & ~63
            for i, b in enumerate(self.page):
                self.mem[base | ((self.ptr + i) & 63)] = b
            self.ptr = base | ((self.ptr + len(self.page)) & 63)
            self.busy_until = t + self.t_wr
        self.page = []

    def tick(self, t, pads):
        sda, scl = (pads >> self.sda) & 1, (pads >> self.scl) & 1
        if scl and self.pscl and self.psda and not sda:            # START (or repeated START)
            if self.state == "wdata":
                self.page = []                                     # a write cut by a START is dropped
            self.state, self.bits, self.byte = "addr", 0, 0
            self._sda(1)
        elif scl and self.pscl and not self.psda and sda:          # STOP
            if self.state in ("wdata", "ack") and not self.rw:
                self._commit(t)
            self.state = "idle"
            self._sda(1)
        elif scl and not self.pscl:                                # rising: sample
            if self.state in ("addr", "wdata") and self.bits < 8:
                self.byte = ((self.byte << 1) | sda) & 0xFF
                self.bits += 1
            elif self.state == "rack":
                self.state = "rnext" if sda == 0 else "idle"
        elif self.pscl and not scl:                                # falling: drive
            if self.state in ("addr", "wdata") and self.bits == 8:
                if self.state == "addr":
                    if self.byte >> 1 != self.addr:
                        self.state = "idle"
                    elif t < self.busy_until:
                        self.log.append(("busy", t))
                        self.state = "idle"
                    else:
                        self.rw = self.byte & 1
                        self.abytes, self.page = [], []
                        self.log.append(("R" if self.rw else "W", []))
                        self.state = "ack"
                        self._sda(0)
                else:
                    if len(self.abytes) < 2:
                        self.abytes.append(self.byte)
                        if len(self.abytes) == 2:
                            self.ptr = ((self.abytes[0] << 8) | self.abytes[1]) % self.size
                    elif len(self.page) < 64:
                        self.page.append(self.byte)
                    else:                                          # past a page: the oldest byte is overwritten
                        self.page = self.page[1:] + [self.byte]
                    self.log[-1][1].append(self.byte)
                    self.state = "ack"
                    self._sda(0)
            elif self.state == "ack":
                if self.rw:
                    self._load()
                else:
                    self._sda(1)
                    self.state, self.bits, self.byte = "wdata", 0, 0
            elif self.state == "rdata":
                if self.bits < 8:
                    self._sda((self.send >> (7 - self.bits)) & 1)
                    self.bits += 1
                else:
                    self._sda(1)                                   # the master's ACK bit
                    self.state = "rack"
            elif self.state == "rnext":
                self._load()
        self.psda, self.pscl = sda, scl
        return self.low

    def _load(self):
        self.send = self.mem[self.ptr]
        self.log[-1][1].append(self.send)
        self.ptr = (self.ptr + 1) % self.size
        self.state, self.bits = "rdata", 1
        self._sda((self.send >> 7) & 1)


US = 1e-6


class Ds18b20:
    """DS18B20-style 1-Wire thermometer, externally powered, the only device on the
    line. A reset (low > 480 us; > 400 us accepted) is answered by a presence
    pulse 30 us after the release, 120 us long. ROM commands: 0x33 READ ROM (8
    bytes), 0xCC SKIP ROM. Function commands after SKIP ROM: 0x44 CONVERT T
    (busy for t_conv: read slots return 0 until it ends, then 1), 0xBE READ
    SCRATCHPAD (9 bytes: temperature LSB/MSB, TH, TL, config 0x7F, 0xFF, 0x0C,
    0x10, CRC-8). The temperature register reads 85 C (0x0550) until the first
    conversion. Slots: a write slot low < 15 us is a 1; in a read slot a 0 is
    held low for 30 us from the master's falling edge. temp_c: a number or a
    callable of the time. Pad: dq."""

    def __init__(self, dq, rom=None, temp_c=23.5, t_conv=750e-3, present=True):
        if rom is None:
            rng = random.Random(7)
            body = bytes([0x28]) + bytes(rng.randrange(256) for _ in range(6))
            rom = body + bytes([crc8_maxim(body)])
        self.dq, self.rom, self.temp_c, self.t_conv, self.present = dq, bytes(rom), temp_c, t_conv, present
        self.raw = 0x0550
        self.conv_until = None
        self.low_since, self.prev = None, 1
        self.pull_until = -1.0
        self.presence_at = None
        self.state, self.bits, self.byte = "idle", 0, 0
        self.tx_bits = []
        self.cmds = []
        self.conversions = 0

    def scratchpad(self):
        body = bytes([self.raw & 0xFF, (self.raw >> 8) & 0xFF, 0x4B, 0x46, 0x7F, 0xFF, 0x0C, 0x10])
        return body + bytes([crc8_maxim(body)])

    def _send(self, data):
        self.state = "tx"
        self.tx_bits = [(b >> i) & 1 for b in data for i in range(8)]

    def _command(self, t, b):
        self.cmds.append(b)
        if self.state == "rom":
            if b == 0x33:
                self._send(self.rom)
            elif b == 0xCC:
                self.state, self.bits, self.byte = "func", 0, 0
            else:
                self.state = "idle"
        elif self.state == "func":
            if b == 0x44:
                c = self.temp_c(t) if callable(self.temp_c) else self.temp_c
                self.raw = int(round(c * 16)) & 0xFFFF
                self.conv_until = t + self.t_conv
                self.conversions += 1
                self.state = "conv"
            elif b == 0xBE:
                self._send(self.scratchpad())
            else:
                self.state = "idle"

    def tick(self, t, pads):
        if not self.present:
            return 0
        line = (pads >> self.dq) & 1
        if self.prev == 1 and line == 0 and t >= self.pull_until:      # the master's falling edge
            self.low_since = t
            if self.state == "tx" and self.tx_bits and self.tx_bits.pop(0) == 0:
                self.pull_until = t + 30 * US
            elif self.state == "conv" and t < self.conv_until:
                self.pull_until = t + 30 * US
        if self.prev == 0 and line == 1 and self.low_since is not None:
            dur = t - self.low_since
            if dur > 400 * US:
                self.state, self.bits, self.byte, self.tx_bits = "rom", 0, 0, []
                self.presence_at = t + 30 * US
            elif self.state in ("rom", "func"):
                self.byte |= (1 if dur < 15 * US else 0) << self.bits
                self.bits += 1
                if self.bits == 8:
                    b, self.bits, self.byte = self.byte, 0, 0
                    self._command(t, b)
            elif self.state == "tx" and not self.tx_bits:
                self.state = "idle"
            self.low_since = None
        if self.presence_at is not None and t >= self.presence_at:
            self.pull_until = t + 120 * US
            self.presence_at = None
        self.prev = line
        return 1 << self.dq if t < self.pull_until else 0
