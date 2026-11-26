"""A pins-only nRF24L01+ far end (its SPI side), written from the product
specification, not from any firmware. Host-side op-word helpers for
firmware/nrf24_spi.pasm are at the end (they follow that file's header).

Source for every figure: nRF24L01+ Single Chip 2.4GHz Transceiver Product
Specification v1.0, Nordic Semiconductor, September 2008, read from the copy
at https://cdn.sparkfun.com/assets/home_page_posts/2/6/7/3/nRF24L01P.pdf
  * 8.3.1 and Table 20 (p. 50-51): every command starts with a high to low
    transition on CSN; STATUS is shifted out on MISO while the command word
    is shifted in; command word MSBit first; data bytes LSByte to MSByte,
    MSBit in each byte first; the command set.
  * 8.3.2, Table 22 (p. 53, Cload = 5 pF), ns: Tdc >= 2, Tdh >= 2,
    Tcsd <= 38, Tcd <= 55, Tcl >= 40, Tch >= 40, Fsck <= 10 MHz, Tcc >= 2,
    Tcch >= 2, Tcwh >= 50, Tcdz <= 38. (Table 23, 10 pF: Tcsd 42, Tcd 58,
    Fsck 8 MHz.)
  * 6.1.7, Table 16 (p. 24): Thce, minimum CE high, 10 us; Tpece2csn, delay
    from CE positive edge to CSN low, 4 us; Tstby2a 130 us.
  * 8.4, 8.5 (p. 55-56): three-level TX and RX FIFOs; IRQ active low, set by
    RX_DR, TX_DS or MAX_RT in STATUS, reset by writing 1 to the bit.
  * 9.1 (p. 57-63): the register map and reset values; STATUS bit 7 reserved,
    0; W_REGISTER "executable in power down or standby modes only".
The radio is not modelled. What stands in for it, chosen here and not from the
specification: a transmission started by a CE pulse ends `t_air` later with
TX_DS (a peer acknowledged) or, with `ack = False`, with MAX_RT after
(ARC + 1) tries spaced by ARD; `deliver()` puts a received payload in the RX
FIFO. ACK payloads, dynamic payload length negotiation and the feature
commands (W_ACK_PAYLOAD, W_TX_PAYLOAD_NOACK) are recorded as not modelled.

The class sees only pad levels: feed(t_ns, csn, sck, mosi, ce); drive(t_ns)
gives MISO as (level, driven); irq(t_ns) the IRQ pin; next_change(t_ns) when
either may change next without an input edge. MISO edges are as late as Table
22 allows, and between an SCK fall and Tcd the pin shows the complement of
the coming bit, so a master that samples early reads wrong.
"""

T_DC = T_DH = T_CC = T_CCH = 2.0
T_CSD = T_CDZ = 38.0
T_CD = 55.0
T_CL = T_CH = 40.0
T_PERIOD = 100.0          # 10 MHz
T_CWH = 50.0
T_HCE = 10_000.0          # ns
T_PECE2CSN = 4_000.0

R_REGISTER, W_REGISTER = 0x00, 0x20
R_RX_PAYLOAD, W_TX_PAYLOAD = 0x61, 0xA0
FLUSH_TX, FLUSH_RX, REUSE_TX_PL, R_RX_PL_WID, NOP = 0xE1, 0xE2, 0xE3, 0x60, 0xFF
CONFIG, EN_AA, SETUP_RETR, STATUS, RX_ADDR_P0, TX_ADDR, RX_PW_P0, FIFO_STATUS = 0x00, 0x01, 0x04, 0x07, 0x0A, 0x10, 0x11, 0x17
RX_DR, TX_DS, MAX_RT, TX_FULL = 0x40, 0x20, 0x10, 0x01

RESET = {0x00: 0x08, 0x01: 0x3F, 0x02: 0x03, 0x03: 0x03, 0x04: 0x03, 0x05: 0x02, 0x06: 0x0E, 0x08: 0x00,
         0x09: 0x00, 0x0C: 0xC3, 0x0D: 0xC4, 0x0E: 0xC5, 0x0F: 0xC6, 0x11: 0, 0x12: 0, 0x13: 0, 0x14: 0,
         0x15: 0, 0x16: 0, 0x1C: 0, 0x1D: 0}
RESET5 = {0x0A: bytes([0xE7] * 5), 0x0B: bytes([0xC2] * 5), 0x10: bytes([0xE7] * 5)}


class Nrf24:
    def __init__(self, t_cd=T_CD, t_csd=T_CSD, present=True, ack=True, t_air=200_000.0):
        self.t_cd, self.t_csd = t_cd, t_csd
        self.present, self.ack, self.t_air = present, ack, t_air
        self.reg = dict(RESET)
        self.reg5 = {k: bytearray(v) for k, v in RESET5.items()}
        self.flags = 0                  # RX_DR | TX_DS | MAX_RT
        self.txf, self.rxf = [], []     # payloads; rxf entries are (pipe, bytes)
        self.reuse = False
        self.errors = []
        self.seen = {}                  # smallest Tcc, Tcch, Tcwh, Tcl, Tch, period, Tdc, Tdh, Thce, Tpece2csn seen
        self.frames = []                # (t_ns, command byte, data bytes written, data bytes read)
        self.sent = []                  # (t_ns, payload) transmissions completed with TX_DS
        self.lost = []                  # (t_ns, payload) ended with MAX_RT
        self.ce_pulses = []             # CE high times, ns
        self.csn = self.sck = self.mosi = self.ce = None
        self.t_csn_fall = self.t_csn_rise = None
        self.t_sck_rise = self.t_sck_fall = None
        self.t_mosi = None
        self.t_ce_rise = None
        self.nbits = 0
        self.sh_in = 0
        self.cmd = None
        self.out_bytes = []             # what MISO sends: STATUS, then the command's data
        self.wr = bytearray()
        self.rd_count = 0
        self.bit_out = None             # (t_valid, level, held_from)
        self.release_at = None
        self.radio_at = None            # when the pending transmission ends
        self.irq_low = False

    # ------------------------------------------------------------ helpers
    def _low(self, name, v):
        if name not in self.seen or v < self.seen[name]:
            self.seen[name] = v

    def _err(self, t, text):
        self.errors.append(f"{t:.1f} ns: {text}")

    def status(self):
        pipe = self.rxf[0][0] if self.rxf else 7
        return self.flags | (pipe << 1) | (TX_FULL if len(self.txf) >= 3 else 0)

    def fifo_status(self):
        return ((int(self.reuse) << 6) | (int(len(self.txf) >= 3) << 5) | (int(not self.txf) << 4)
                | (int(len(self.rxf) >= 3) << 1) | int(not self.rxf))

    def read_reg(self, a):
        if a == STATUS:
            return bytes([self.status()])
        if a == FIFO_STATUS:
            return bytes([self.fifo_status()])
        if a in self.reg5:
            return bytes(self.reg5[a])
        return bytes([self.reg.get(a, 0)])

    def _irq_update(self):
        masked = (self.reg[CONFIG] >> 4) & 7        # MASK_RX_DR, MASK_TX_DS, MASK_MAX_RT
        self.irq_low = bool((self.flags >> 4) & 7 & ~masked)

    def deliver(self, payload, pipe=0):
        """The radio received a payload (PRX with CE high). False if the RX FIFO is full."""
        if len(self.rxf) >= 3:
            return False
        self.rxf.append((pipe, bytes(payload)))
        self.flags |= RX_DR
        self._irq_update()
        return True

    # ------------------------------------------------------------ inputs
    def feed(self, t, csn, sck, mosi, ce):
        self._radio(t)
        if self.csn is None:
            self.csn, self.sck, self.mosi, self.ce = csn, sck, mosi, ce
            if ce:
                self.t_ce_rise = t
            return
        if ce != self.ce:
            self.ce = ce
            if ce:
                self.t_ce_rise = t
            else:
                self._ce_fall(t)
        if mosi != self.mosi:
            self.mosi = mosi
            self.t_mosi = t
            if self.csn == 0 and self.t_sck_rise is not None and self.sck and t - self.t_sck_rise < T_DH:
                self._err(t, f"Tdh {t - self.t_sck_rise:.1f} ns < {T_DH}")
        if csn != self.csn:
            self.csn = csn
            if csn == 0:
                self._csn_fall(t)
            else:
                self._csn_rise(t)
        if sck != self.sck:
            self.sck = sck
            if self.csn == 0 and self.t_csn_fall is not None:
                if sck:
                    self._sck_rise(t)
                else:
                    self._sck_fall(t)

    def _ce_fall(self, t):
        if self.t_ce_rise is None:
            return
        high = t - self.t_ce_rise
        self.ce_pulses.append(high)
        self._low("Thce", high)
        if high < T_HCE:
            self._err(t, f"CE high {high / 1e3:.2f} us < 10 us")
            return
        self._start_tx(self.t_ce_rise)

    def _start_tx(self, t):
        cfg = self.reg[CONFIG]
        if not cfg & 2 or cfg & 1 or not self.txf or self.radio_at is not None:
            return                                  # powered down, PRX, nothing to send, or busy
        if self.ack or not self.reg[EN_AA] & 1:
            self.radio_at = (t + self.t_air, True)
        else:
            ard = 250_000.0 * ((self.reg[SETUP_RETR] >> 4) + 1)
            tries = (self.reg[SETUP_RETR] & 15) + 1
            self.radio_at = (t + tries * (self.t_air + ard), False)

    def _radio(self, t):
        if self.radio_at is not None and t >= self.radio_at[0]:
            t_end, ok = self.radio_at
            self.radio_at = None
            if ok:
                self.sent.append((t_end, self.txf[0] if self.reuse else self.txf.pop(0)))
                self.flags |= TX_DS
            else:
                self.lost.append((t_end, self.txf[0]))   # the payload stays in the TX FIFO
                self.flags |= MAX_RT
            self._irq_update()

    def _csn_fall(self, t):
        if self.t_csn_rise is not None:
            self._low("Tcwh", t - self.t_csn_rise)
            if t - self.t_csn_rise < T_CWH:
                self._err(t, f"Tcwh {t - self.t_csn_rise:.1f} ns < {T_CWH}")
        if self.ce and self.t_ce_rise is not None:
            self._low("Tpece2csn", t - self.t_ce_rise)
            if t - self.t_ce_rise < T_PECE2CSN:
                self._err(t, f"CSN low {(t - self.t_ce_rise) / 1e3:.2f} us after CE rose (< 4 us)")
        if self.sck:
            self._err(t, "SCK high when CSN fell (mode 0 idles low)")
        self.t_csn_fall = t
        self.t_sck_rise = self.t_sck_fall = None
        self.nbits = self.sh_in = 0
        self.cmd = None
        self.wr = bytearray()
        self.rd_count = 0
        self.out_bytes = [self.status()]            # "always read to MISO after a high to low transition on CSN"
        self.release_at = None
        self.bit_out = (t + self.t_csd, (self.out_bytes[0] >> 7) & 1, None)

    def _sck_rise(self, t):
        if self.nbits == 0 and self.t_sck_fall is None:
            self._low("Tcc", t - self.t_csn_fall)
            if t - self.t_csn_fall < T_CC:
                self._err(t, "Tcc below 2 ns")
        if self.t_sck_fall is not None:
            self._low("Tcl", t - self.t_sck_fall)
            if t - self.t_sck_fall < T_CL:
                self._err(t, f"Tcl {t - self.t_sck_fall:.1f} ns < {T_CL}")
        if self.t_sck_rise is not None:
            self._low("period", t - self.t_sck_rise)
            if t - self.t_sck_rise < T_PERIOD - 1e-6:
                self._err(t, f"SCK period {t - self.t_sck_rise:.1f} ns: faster than 10 MHz")
        if self.t_mosi is not None and self.t_mosi >= self.t_csn_fall:
            self._low("Tdc", t - self.t_mosi)
            if t - self.t_mosi < T_DC:
                self._err(t, f"Tdc {t - self.t_mosi:.1f} ns < {T_DC}")
        self.t_sck_rise = t
        self.sh_in = ((self.sh_in << 1) | self.mosi) & 0xFF
        self.nbits += 1
        if self.nbits % 8 == 0:
            self._byte_in(t, self.sh_in)

    def _sck_fall(self, t):
        self._low("Tch", t - self.t_sck_rise if self.t_sck_rise is not None else 0.0)
        if self.t_sck_rise is None or t - self.t_sck_rise < T_CH:
            self._err(t, "Tch below 40 ns")
        if self.t_mosi is not None and self.t_sck_rise is not None and self.t_mosi > self.t_sck_rise:
            self._low("Tdh", self.t_mosi - self.t_sck_rise)
        self.t_sck_fall = t
        k = self.nbits                               # bits already sampled by the master
        byte = self.out_bytes[k // 8] if k // 8 < len(self.out_bytes) else 0
        self.bit_out = (t + self.t_cd, (byte >> (7 - k % 8)) & 1, t)

    def _byte_in(self, t, b):
        if self.cmd is None:
            self.cmd = b
            self._command(t, b)
        else:
            self.wr.append(b)
        self.rd_count = max(0, self.nbits // 8 - 1)

    def _command(self, t, c):
        if c & 0xE0 == R_REGISTER:
            self.out_bytes += list(self.read_reg(c & 31))
        elif c == R_RX_PAYLOAD:
            if self.rxf:
                self.out_bytes += list(self.rxf[0][1])
            else:
                self._err(t, "R_RX_PAYLOAD with the RX FIFO empty")
        elif c == R_RX_PL_WID:
            self.out_bytes.append(len(self.rxf[0][1]) if self.rxf else 0)
        elif c & 0xE0 == W_REGISTER or c in (W_TX_PAYLOAD, FLUSH_TX, FLUSH_RX, REUSE_TX_PL, NOP):
            pass
        else:
            self._err(t, f"command {c:#04x} is not modelled")

    def _csn_rise(self, t):
        self.t_csn_rise = t
        self.release_at = t + T_CDZ
        if self.t_csn_fall is None:
            return
        if self.t_sck_fall is not None:
            self._low("Tcch", t - self.t_sck_fall)
            if t - self.t_sck_fall < T_CCH:
                self._err(t, "Tcch below 2 ns")
        if self.sck:
            self._err(t, "SCK high when CSN rose")
        if self.nbits % 8 or self.nbits == 0:
            self._err(t, f"{self.nbits} bits in a CSN frame: not whole bytes")
            return
        c, data = self.cmd, bytes(self.wr)
        nread = 0
        if c & 0xE0 == R_REGISTER:
            nread = len(data)
            if nread > len(self.read_reg(c & 31)):
                self._err(t, f"{nread} bytes read from register {c & 31:#04x}")
        elif c & 0xE0 == W_REGISTER:
            self._write_reg(t, c & 31, data)
        elif c == R_RX_PAYLOAD:
            nread = len(data)
            if self.rxf:
                if nread != len(self.rxf[0][1]):
                    self._err(t, f"R_RX_PAYLOAD read {nread} bytes of a {len(self.rxf[0][1])}-byte payload")
                self.rxf.pop(0)                      # "Payload is deleted from FIFO after it is read"
        elif c == W_TX_PAYLOAD:
            if not 1 <= len(data) <= 32:
                self._err(t, f"W_TX_PAYLOAD with {len(data)} bytes")
            elif len(self.txf) >= 3:
                self._err(t, "W_TX_PAYLOAD with the TX FIFO full")
            else:
                self.txf.append(data)
                self.reuse = False
        elif c == FLUSH_TX:
            self.txf, self.reuse = [], False
        elif c == FLUSH_RX:
            self.rxf = []
        elif c == REUSE_TX_PL:
            self.reuse = True
        elif c == R_RX_PL_WID:
            nread = len(data)
        if c in (FLUSH_TX, FLUSH_RX, REUSE_TX_PL, NOP) and data:
            self._err(t, f"command {c:#04x} takes no data bytes, got {len(data)}")
        self.frames.append((self.t_csn_fall, c, data if not nread else b"", nread))

    def _write_reg(self, t, a, data):
        if not data:
            self._err(t, f"W_REGISTER {a:#04x} without data")
            return
        if self.ce and self.reg[CONFIG] & 2:
            self._err(t, f"W_REGISTER {a:#04x} with CE high: executable in power down or standby only")
        if a == STATUS:
            self.flags &= ~(data[0] & (RX_DR | TX_DS | MAX_RT))     # write 1 to clear
            self._irq_update()
        elif a in self.reg5:
            if len(data) > 5:
                self._err(t, f"{len(data)} bytes written to register {a:#04x}")
            self.reg5[a][:len(data)] = data[:5]                      # LSByte first; the rest unchanged
        elif a in (FIFO_STATUS, 0x08, 0x09):
            self._err(t, f"register {a:#04x} is read-only")
        else:
            if len(data) != 1:
                self._err(t, f"{len(data)} bytes written to one-byte register {a:#04x}")
            self.reg[a] = data[0]
            if a == CONFIG:
                self._irq_update()

    # ------------------------------------------------------------ outputs
    def drive(self, t):
        """(level, driven) on MISO at time t."""
        if not self.present or self.csn is None or self.bit_out is None:
            return 0, 0
        if self.csn and (self.release_at is None or t >= self.release_at):
            return 0, 0
        t_valid, level, held_from = self.bit_out
        if t < t_valid:
            if held_from is None:
                return 0, 0                          # before Tcsd
            return level ^ 1, 1                      # between the SCK fall and Tcd: not the bit yet
        return level, 1

    def irq(self, t):
        """The IRQ pin (active low) at time t."""
        if not self.present:
            return 1
        self._radio(t)
        return 0 if self.irq_low else 1

    def next_change(self, t):
        cands = [x for x in (self.bit_out[0] if self.bit_out else None, self.release_at,
                             self.radio_at[0] if self.radio_at else None) if x is not None and x > t]
        return min(cands) if cands else None


# ---------------------------------------------------------------- host side
# Op words of firmware/nrf24_spi.pasm (its header is the reference).

WAIT_IRQ, RD = 1 << 31, 1 << 30
CE_PULSE, CE_HIGH, CE_LOW = 1 << 24, 2 << 24, 3 << 24
NO_DEVICE, IRQ_TIMEOUT = 0x100, 0x200


def op(cmd, data=b"", read=0, flags=0):
    """TX FIFO words for one command: `data` is written, or `read` bytes are read."""
    assert not (data and read) and len(data) <= 32 and read <= 32
    if read:
        return [flags | RD | (read << 16) | (cmd << 8)]
    words = [flags | (len(data) << 16) | (cmd << 8)]
    for i in range(0, len(data), 4):
        words.append(int.from_bytes(bytes(data[i:i + 4]).ljust(4, b"\0"), "big"))
    return words


def nwords(read):
    """RX FIFO words an op with `read` data bytes returns."""
    return 1 + (read + 3) // 4


def unpack(words, read):
    """(status word, the bytes read) from an op's reply words."""
    return words[0], b"".join(w.to_bytes(4, "big") for w in words[1:])[:read]
