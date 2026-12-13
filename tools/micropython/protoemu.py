"""protoemu host driver for the Tiny Tapeout demo board (MicroPython on the RP2350).

The chip's host port is SPI mode 0 on ui[5]=MOSI, ui[6]=SCK, ui[7]=CS_n, uo[7]=MISO
(docs/isa.md §6.1). This driver bit-bangs it through the demo board's `tt` object,
so it needs no particular pin mux. Two faster transports are optional and must
be selected explicitly: pe.use_soft_spi() (MicroPython's C bit-bang on the same
pins) and quad_spi.py (PIO/DMA, docs/board-transport.md). Neither has run on a
board.

    from protoemu import ProtoEmu
    pe = ProtoEmu(tt)
    pe.read_id()                         # 0x50450002 (v0.2) or 0x5045BC03 (v0.3); sets the geometry
    pe.load(core=0, words=[...], base=0, clkdiv=..., pinctrl0=..., pinctrl1=..., shiftctrl=..., wrap=...)
    pe.start(0b0001)
    pe.push(0, ord('A'))

Programs are assembled on a PC (tools/pe/asm.py); `python -m pe.export file.pasm`
prints the words and register values to paste here.
"""

CMD_WRITE, CMD_READ, CMD_WRITE_FIXED, CMD_READ_FIXED = 0x02, 0x03, 0x0A, 0x0B
A_ID, A_CTRL, A_FSET, A_FCLR, A_SYNCBYP, A_POWN_LO, A_POWN_HI, A_OD, A_PINS, A_POUT, A_POE, A_HOSTCFG = range(0x800, 0x80C)
A_LINECFG, A_LINEDIV, A_LINEPINS, A_LINESTAT = range(0x80C, 0x810)
CORE_BASE, CORE_STRIDE = 0x400, 0x20
C_CLKDIV, C_PINCTRL0, C_PINCTRL1, C_SHIFTCTRL, C_ENTRY, C_WRAP, C_CRCCTRL, C_CRC = range(8)
C_PC, C_STATUS, C_R0, C_ISR, C_OSR, C_FIFO = 8, 9, 0xA, 0xE, 0xF, 0x10
ST_HALTED, ST_FAULT = 1 << 13, 1 << 14   # STATUS bits


def known_id(v):
    """0x50450002 (v0.2), or a v0.3/v0.4 build's 0x5045BC03/0x5045BC04 (B banks, C cores): as pe.sim.known_id."""
    if type(v) is not int:
        return False
    nc, nb = (v >> 8) & 15, (v >> 12) & 15
    return v == 0x50450002 or (v >> 16 == 0x5045 and (v & 0xFF) in (3, 4) and 1 <= nb <= nc <= 4)


def id_geometry(v):
    """(cores, banks) of a known ID: v0.2's is the 2-core 6x4 tapeout's, a v0.3/v0.4
    ID carries them (as pe.profile.for_id). ValueError for any other value."""
    if type(v) is not int or not known_id(v):
        raise ValueError("chip ID %r is not a protoemu ID (v0.2 0x50450002 or v0.3/v0.4 0x5045BC03/0x5045BC04)" % (v,))
    if v == 0x50450002:
        return 2, 2
    return (v >> 8) & 15, (v >> 12) & 15

MOSI, SCK, CS = 5, 6, 7


class ProtoEmu:
    def __init__(self, tt, fifo_depth=8, ncores=None, bank_words=256, owners=None, nbanks=None):
        """A 256-word bank per core and 8-deep FIFOs, as every build with an ID.
        The core and bank counts: each of `ncores`/`nbanks` that is given wins
        (up to the chip's); each one that is not comes from the chip's ID,
        once read_id() or use_id() has run (bringup.setup() does that); until
        then 2 and 2, the tapeout's (or nbanks cores, if only nbanks is given).
        These counts say which cores the driver loads and owns pins for; CTRL
        write-backs keep every core the chip has (ctrl_mask()).
        PIN_OWNER is write-only, so the driver keeps its own copy of the owner
        map, starting from the reset state; pass `owners` (pin -> core) when
        attaching to a chip that was configured before.
        """
        self._given = (ncores, nbanks)
        self.chip_ncores = None             # the chip's core count, once use_id() has seen its ID
        if ncores is None:
            ncores = 2 if nbanks is None else max(2, nbanks)
        if not 1 <= ncores <= 4 or bank_words not in (16, 32, 64, 128, 256):
            raise ValueError("invalid hardware profile")
        nbanks = ncores if nbanks is None else nbanks
        if not 1 <= nbanks <= ncores:
            raise ValueError("invalid bank count")
        self.tt = tt
        self.depth = fifo_depth
        self.ncores, self.bank_words = ncores, bank_words
        self.nbanks = nbanks
        self._owners = self._owner_words(owners or {})
        self.transport = None
        self._spi = self._cs = None         # use_soft_spi()
        self.ui = 1 << CS
        self._set_ui()

    def use_id(self, v):
        """Take the core and bank counts from ID value v, except a count given
        to the constructor: that one wins, but may not exceed the ID's (a
        smaller geometry leaves the extra cores alone). An unspecified bank
        count is the ID's, capped at the core count. Records the chip's core
        count for ctrl_mask(). ValueError for an unknown ID, for counts above
        the ID's, or for an owner map that names a core the driver lacks;
        nothing changes then."""
        nc, nb = id_geometry(v)
        gc, gb = self._given
        c = nc if gc is None else gc
        b = min(nb, c) if gb is None else gb
        if c > nc or b > nb or not 1 <= b <= c:
            raise ValueError("driver geometry %d cores, %d banks exceeds chip ID %08x (%d cores, %d banks)"
                             % (c, b, v, nc, nb))
        lo, hi = self._owners
        for w in (lo, hi):
            for i in range(16):
                if (w >> 2 * i) & 3 >= c:
                    raise ValueError("pin owner does not exist on this chip")
        self.ncores, self.nbanks, self.chip_ncores = c, b, nc

    def chip_cores(self):
        """The chip's core count: its ID's once use_id() has run, else the driver's."""
        return self.ncores if self.chip_ncores is None else self.chip_ncores

    def ctrl_mask(self):
        """CTRL's enable bits for every core the chip has (chip_cores()); a
        write-back of CTRL keeps these, whichever cores the driver uses."""
        return (1 << self.chip_cores()) - 1

    def read_id(self):
        """Read the ID register, check it and take the geometry from it (use_id); returns the ID."""
        v = self.read(A_ID)
        self.use_id(v)
        return v

    # -- low level
    def _set_ui(self):
        self.tt.ui_in.value = self.ui

    def _bit(self, b):
        self.ui = (self.ui & ~(1 << MOSI)) | (b << MOSI)
        self._set_ui()
        # .value is the SDK's LogicArray: it converts to int but has no shift operator
        r = (int(self.tt.uo_out.value) >> 7) & 1
        self.ui |= 1 << SCK
        self._set_ui()
        self.ui &= ~(1 << SCK)
        self._set_ui()
        return r

    def use_soft_spi(self, baudrate=500_000):
        """Send every later transaction with machine.SoftSPI, MicroPython's C
        bit-bang, instead of this file's Python loop. NOT TESTED ON A BOARD:
        it is tested only against a stand-in for `machine` and the SDK's pin
        objects (test/model/test_board_inputs.py), and SoftSPI on the RP2350B's
        GPIO 40 (MISO) is unverified. The default stays the Python loop.

        Uses the pins the SDK already holds as plain GPIOs, through its
        StandardPin.raw_pin: CS_n ui_in7, SCK ui_in6, MOSI ui_in5, MISO
        uo_out7; mode 0, most significant bit first. SoftSPI samples MISO just
        after it raises SCK; the chip changes MISO on SCK falls (docs/isa.md
        §6.1). The ID is read back through the new path: if it is not a known
        ID the Python loop is selected again and RuntimeError raised.
        """
        import machine
        pins = self.tt.pins
        cs = pins.ui_in7.raw_pin
        cs.value(1)
        spi = machine.SoftSPI(baudrate=baudrate, polarity=0, phase=0, sck=pins.ui_in6.raw_pin,
                              mosi=pins.ui_in5.raw_pin, miso=pins.uo_out7.raw_pin)
        self._spi, self._cs = spi, cs
        got = self.read(A_ID)
        if not known_id(got):
            self.use_bit_bang()
            raise RuntimeError("ID %08x through machine.SoftSPI at %d baud: not a protoemu ID; "
                               "the Python bit-bang transport is selected again" % (got, baudrate))

    def use_bit_bang(self):
        """Back to the default transport, the Python loop through tt.ui_in / tt.uo_out."""
        self._spi = self._cs = None
        self._set_ui()                      # CS_n high, SCK low, as the shadow says

    def xfer(self, data, nread=0):
        if self.transport is not None:
            return self.transport.xfer(data, nread)
        if self._spi is not None:
            buf = bytearray(bytes(data) + bytes(nread))
            self._cs.value(0)
            try:
                self._spi.write_readinto(buf, buf)
            finally:
                self._cs.value(1)
            return bytes(buf)
        self.ui &= ~(1 << CS)
        self._set_ui()
        out = bytearray()
        for byte in bytes(data) + bytes(nread):
            r = 0
            for i in range(7, -1, -1):
                r = (r << 1) | self._bit((byte >> i) & 1)
            out.append(r)
        self.ui |= 1 << CS
        self._set_ui()
        return bytes(out)

    # -- bus
    def write(self, addr, words, fixed=False):
        if self.transport is not None:
            return self.transport.write(addr, words, fixed)
        if isinstance(words, int):
            words = [words]
        frame = bytearray([CMD_WRITE_FIXED if fixed else CMD_WRITE, addr >> 8, addr & 0xFF])
        for w in words:
            frame += w.to_bytes(4, "big")
        self.xfer(frame)

    def read(self, addr, n=1, fixed=False):
        if self.transport is not None:
            return self.transport.read(addr, n, fixed)
        r = self.xfer(bytes([CMD_READ_FIXED if fixed else CMD_READ, addr >> 8, addr & 0xFF, 0]), 4 * n)[4:]  # 0: dummy byte
        words = [int.from_bytes(r[4 * i:4 * i + 4], "big") for i in range(n)]
        return words[0] if n == 1 else words

    # -- convenience
    @staticmethod
    def core_reg(core, off):
        return CORE_BASE + CORE_STRIDE * core + off

    def load(self, core, words, base, clkdiv=1 << 8, pinctrl0=0, pinctrl1=0, shiftctrl=0, wrap=None, data=()):
        """Load relocated words at `base` and configure `core` (which must be stopped).
        `data`: the indices in `words` of table words (the assembler's `.data`,
        printed by pe.export); they are not instructions, so they are not
        checked as jumps. Every other word that is a JMP or CALL must stay in
        the core's bank."""
        words = list(words)
        if not isinstance(core, int) or not 0 <= core < self.nbanks:
            raise ValueError("core has no instruction bank in selected profile")
        lo = core * 256
        hi = lo + self.bank_words
        if not words or not isinstance(base, int) or not lo <= base < hi or base + len(words) > hi:
            raise ValueError("program exceeds core's fixed instruction bank or is empty")
        if wrap is None:
            wrap = base | ((base + len(words) - 1) << 16)
        if not isinstance(wrap, int) or wrap < 0 or wrap >> 32 or not base <= (wrap & 0xFFFF) <= (wrap >> 16) < base + len(words):
            raise ValueError("wrap must lie inside the loaded image")
        for i, w in enumerate(words):
            if not isinstance(w, int) or not 0 <= w <= 0xFFFFFFFF:
                raise ValueError("instruction must be a 32-bit word")
            if w >> 27 in (0, 13) and i not in data and not lo <= (w & 0x3FF) < hi:   # JMP, CALL
                raise ValueError("JMP/CALL target leaves core's fixed instruction bank")
        self.write(base, words)
        r = lambda o: self.core_reg(core, o)
        self.write(r(C_CLKDIV), [clkdiv, pinctrl0, pinctrl1, shiftctrl, base, wrap])

    def start(self, mask):
        """Restart the cores in mask (PC = ENTRY) and enable them."""
        en = self.read(A_CTRL) & 15
        self.write(A_CTRL, en | mask | (mask << 8))

    def stop(self, mask):
        """Disable the cores in mask; their state is frozen (enable() resumes)."""
        en = self.read(A_CTRL) & 15
        self.write(A_CTRL, en & ~mask)

    def enable(self, mask):
        """Resume the cores in mask where they stopped (no restart)."""
        self.write(A_CTRL, (self.read(A_CTRL) & 15) | mask)

    def clear_fifos(self, mask):
        """Empty both FIFOs of the cores in mask."""
        self.write(A_CTRL, (self.read(A_CTRL) & 15) | (mask << 16))

    def own_pins(self, core, pins):
        """Give logical pins (docs/isa.md §2) to core: only the owner drives them."""
        if not isinstance(core, int) or not 0 <= core < self.ncores:
            raise ValueError("core does not exist in selected profile")
        pins = list(pins)
        self._owner_words({p: core for p in pins})  # validate all fields before any writes
        lo, hi = self._owners
        for p in pins:
            if p < 16:
                lo = (lo & ~(3 << 2 * p)) | (core << 2 * p)
            else:
                hi = (hi & ~(3 << 2 * (p - 16))) | (core << 2 * (p - 16))
        self.write(A_POWN_LO, [lo, hi])
        self._owners = (lo, hi)

    def _owner_words(self, owners):
        lo = hi = 0
        for p, c in owners.items():
            if not isinstance(p, int) or not 0 <= p < 32:
                raise ValueError("pin must be in 0..31")
            if not isinstance(c, int) or not 0 <= c < self.ncores:
                raise ValueError("pin owner does not exist in selected profile")
            if p < 16:
                lo |= c << (2 * p)
            else:
                hi |= c << (2 * (p - 16))
        return lo, hi

    def set_pin_owners(self, owners):
        """Replace the complete ownership map (unspecified pins belong to core 0).
        Use this to resynchronise after chip reset or another configuration writer.
        """
        values = self._owner_words(owners)
        self.write(A_POWN_LO, list(values))
        self._owners = values

    def status(self, core):
        return self.read(self.core_reg(core, C_STATUS))

    def push(self, core, word, tries=10000):
        """Push one TX FIFO word, waiting for room. Raises if the core halts or
        faults, or if the FIFO stays full for `tries` polls."""
        for _ in range(tries):
            st = self.status(core)
            if st & 15 < self.depth:
                self.write(self.core_reg(core, C_FIFO), word, fixed=True)
                return
            if st & (ST_HALTED | ST_FAULT):
                raise RuntimeError("core %d %s, TX FIFO full" % (core, "faulted" if st & ST_FAULT else "halted"))
        raise RuntimeError("core %d TX FIFO still full" % core)

    def pop(self, core):
        """Return one RX FIFO word, or None if empty."""
        if (self.status(core) >> 4) & 15 == 0:
            return None
        return self.read(self.core_reg(core, C_FIFO), fixed=True)

    def pop_all(self, core):
        """Drain a bounded snapshot of RX availability, without starving service.
        Words arriving during the burst are collected on the next service call.
        """
        n = (self.status(core) >> 4) & 15
        if not n:
            return []
        words = self.read(self.core_reg(core, C_FIFO), n, fixed=True)
        return [words] if n == 1 else words

    @staticmethod
    def now_us():
        import time
        if hasattr(time, "ticks_us"):
            return time.ticks_us()
        return time.monotonic_ns() // 1000

    @staticmethod
    def elapsed_us(now, before):
        import time
        return time.ticks_diff(now, before) if hasattr(time, "ticks_diff") else now - before

    # -- 10BASE-T (firmware/eth10_tx.pasm, 40 MHz clock)
    def eth10_send(self, core, frame, flag=0):
        """Send one Ethernet frame: destination MAC .. payload, at most 60 bytes
        (padded to 60; the FCS is appended here). 64 bytes fit the joined FIFO,
        so this needs no streaming. Returns at once; see eth10_busy()."""
        frame = bytes(frame)
        assert len(frame) <= 60
        frame += bytes(60 - len(frame))
        frame += _crc32(frame).to_bytes(4, "little")
        self.write(self.core_reg(core, C_R0), 8 * len(frame) - 1)
        for i in range(0, len(frame), 4):
            self.push(core, int.from_bytes(frame[i:i + 4], "little"))
        self.write(A_FSET, 1 << flag)

    def eth10_busy(self, flag=0):
        return (self.read(A_FSET) >> flag) & 1


def _crc32(data):
    try:
        import binascii
        return binascii.crc32(data) & 0xFFFFFFFF
    except (ImportError, AttributeError):
        c = 0xFFFFFFFF
        for b in data:
            c ^= b
            for _ in range(8):
                c = (c >> 1) ^ (0xEDB88320 & -(c & 1))
        return c ^ 0xFFFFFFFF
