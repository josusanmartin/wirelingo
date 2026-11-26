#!/usr/bin/env python3
"""Three real parts on one breadboard on J2, driven by the chip's RTL in the KV260's
fabric (3-core v0.3 apps): a W25Q32/64JV SPI NOR flash, a 24LC256 I2C EEPROM and
a DS18B20 1-Wire thermometer. The runner is bench_run.py (hw_day.py's rules: the
typed phrase before any pin, only the step's pins, every pin off on every exit,
fabric_guard before /dev/mem, one process).

On the Kria (the orchestrator, one command at a time, app loaded the three-command way):

    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py list
    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py show flash
    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run flash --confirm 'wired flash' --save flash.json
    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run eeprom --confirm 'wired eeprom overwrite 0x0100-0x01bf' --save eeprom.json
    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py run onewire --confirm 'wired onewire' --save onewire.json
    sudo python3 protoemu3c/fpga/kv260/host/bench_parts.py off

Anywhere, no board (the cycle model, model far ends from tools/pe/parts.py):

    python3 fpga/kv260/host/bench_parts.py run flash --model [--mhz 48]

Firmware, all on core 0, CLKDIVs from the app's clock (50 or 48 MHz):
flash   firmware/spi_master_modes.pasm (mode 0, MSB first, 4 ticks per bit;
        --spi-div clocks per tick, default f_clk / 4 MHz rounded: SCK about 1 MHz),
        /CS held by the host through PIN_OUT, as tools/micropython/bringup.py does;
eeprom  firmware/i2c_master.pasm as pe.i2c_controller's preset, --rate 100
        (Standard-mode, default) or 400 (Fast-mode): the preset's ticks per bit
        (4 + 5 or 5 + 4), and the smallest whole CLKDIV that keeps docs/guide.md's
        rule at the app's clock (i2c_clkdiv): 61 and 15 at 48 MHz, the presets' own
        (SCL 87.43 and 355.56 kHz); 63 and 16 at 50 MHz (88.18 and 347.22 kHz);
onewire firmware/onewire.pasm (open drain, 1 us ticks: CLKDIV = f_clk / 1 MHz).
"""
import pathlib
import random
import sys
from fractions import Fraction

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import bench_run  # noqa: E402  (sets up the import paths)
from bench_run import Step  # noqa: E402

# The 4 mA apps only: a wiring slip on the parts breadboard (/CS or SCK on a rail, a
# part's output on a pin the chip drives) costs several times the current at 12 mA,
# so protoemu3c12ma (the 10BASE-T app) is refused here.
APPS = ("protoemu3c", "protoemu3c48")
from pe import asm, host, i2c_controller, sim  # noqa: E402
from pe.parts import crc8_maxim  # noqa: E402

FW = bench_run.ROOT / "firmware"
FIFO0, STATUS0, PC0 = sim.core_reg(0, sim.C_FIFO), sim.core_reg(0, sim.C_STATUS), sim.core_reg(0, sim.C_PC)
STALLED, HALTED, FAULT = 1 << 12, 1 << 13, 1 << 14
DEPTH = 8

# chip pins (TT uio numbers) and the PMOD pads they go to (docs/bench-parts.md's wiring table)
SCK, MOSI, MISO, CS = 2, 3, 4, 5
SDA, SCL = 0, 1
DQ = 6
FLASH_PADS = {0: SCK, 1: MOSI, 2: MISO, 3: CS}
EEPROM_PADS = {4: SDA, 5: SCL}
ONEWIRE_PADS = {6: DQ}

FLASH_IDS = {(0xEF, 0x40, 0x16): "W25Q32", (0xEF, 0x40, 0x17): "W25Q64", (0xEF, 0x40, 0x18): "W25Q128"}
FLASH_SECTORS = (0x100000, 0x101000, 0x102000)     # 4 kB test sectors at 1 MB: inside every listed part
EEPROM_ADDR, EEPROM_BASE = 0x50, 0x0100
EEPROM_SIZE, EEPROM_PAGE_SIZE, EEPROM_DEFAULT_PAGES = 32768, 64, 3
EEPROM_MAX_PAGES = (EEPROM_SIZE - EEPROM_BASE) // EEPROM_PAGE_SIZE
SEED = 5                            # the bytes written at address a: pattern(SEED, a, n)


def pattern(seed, addr, n):
    """The test bytes for an address: anyone can regenerate them from a record's
    seed and address and compare them with its read_hex (bench_collect.py does)."""
    return random.Random(f"{seed}-{addr}").randbytes(n)


class PartError(RuntimeError):
    pass


def need(cond, msg):
    if not cond:
        raise PartError(msg)


def rd(rig, addr, n):
    if n <= 0:
        return []
    w = rig.read(addr, n, fixed=True)
    return [w] if n == 1 else list(w)


def stop_core0(rig):
    rig.write(sim.A_CTRL, 1 << 16)                   # every core disabled, core 0's FIFOs cleared


def start_core0(rig):
    rig.write(sim.A_CTRL, 1 | (1 << 8))


def load0(rig, prog, **cfg):
    for addr, words in host.coalesce(host.load_program(0, prog, 0, **cfg)):
        rig.write(addr, words)


def pins(rig, owners, od=0, pout=0, poe=0):
    for addr, words in host.coalesce(host.pin_owner_writes(owners)):
        rig.write(addr, words)
    rig.write(sim.A_OD, od)
    rig.write(sim.A_POUT, pout)
    rig.write(sim.A_POE, poe)


def pump(rig, words, nreplies, timeout_s=2.0, what="core 0"):
    """Push `words` into core 0's TX FIFO as room allows; return its first nreplies RX words."""
    got, sent, t_end = [], 0, rig.now() + timeout_s
    while len(got) < nreplies or sent < len(words):
        st = rig.read(STATUS0)
        if st & (HALTED | FAULT):
            raise PartError(f"{what} halted or faulted (STATUS 0x{st:08X})")
        got += rd(rig, FIFO0, (st >> 4) & 15)
        room = min(DEPTH - (st & 15), len(words) - sent)
        if room > 0:
            rig.write(FIFO0, words[sent:sent + room], fixed=True)
            sent += room
        elif len(got) < nreplies:
            rig.idle()
        if rig.now() > t_end:
            raise PartError(f"{what}: {len(got)} of {nreplies} replies after {timeout_s} s")
    return got[:nreplies]


# ---------------------------------------------------------------- SPI (flash)

class Spi:
    """spi_master_modes, mode 0, on core 0; /CS through PIN_OUT while SCK idles low."""

    def __init__(self, rig, div):
        self.rig, self.div = rig, div
        stop_core0(rig)
        pins(rig, {SCK: 0, MOSI: 0, CS: 0}, pout=1 << CS, poe=(1 << SCK) | (1 << MOSI) | (1 << CS))
        prog = asm.assemble_all((FW / "spi_master_modes.pasm").read_text(), {"CPOL": 0})[0]
        load0(rig, prog, out_pins=(MOSI, 1), side_pins=SCK, in_pins=MISO, clkdiv=div << 8)

    def sck_hz(self):
        return self.rig.f_clk / (4 * self.div)

    def xfer(self, tx, timeout_s=2.0):
        rig = self.rig
        stop_core0(rig)
        start_core0(rig)                            # waits at PULL, SCK low
        rig.write(sim.A_POUT, 0)                    # /CS low
        try:
            rx = pump(rig, [b << 24 for b in tx], len(tx), timeout_s, "SPI")
        finally:
            rig.write(sim.A_POUT, 1 << CS)          # every byte is complete: SCK is idle
            stop_core0(rig)
        return bytes(w & 0xFF for w in rx)


def flash_status(spi):
    return spi.xfer(bytes([0x05, 0]))[1]


def flash_wait(spi, what, timeout_s):
    """Poll status 1 until WIP clears. Returns the seconds it took (rig time)."""
    rig, t0 = spi.rig, spi.rig.now()
    while True:
        s = flash_status(spi)
        if not s & 1:
            return rig.now() - t0
        if rig.now() - t0 > timeout_s:
            raise PartError(f"{what}: WIP still set after {timeout_s} s")
        rig.idle()


def flash_wren(spi):
    spi.xfer(bytes([0x06]))
    s = flash_status(spi)
    need(s & 2, f"write enable didn't set WEL (status 0x{s:02X}): /WP or wiring")


def flash_read(spi, addr, n):
    return spi.xfer(bytes([0x03]) + addr.to_bytes(3, "big") + bytes(n))[4:]


def act_flash(ctx):
    rig, p, say = ctx.rig, ctx.params, ctx.say
    div = p.get("spi_div") or max(3, round(rig.f_clk / 4e6))
    nsec = max(1, min(p.get("sectors") or 3, len(FLASH_SECTORS)))
    spi = Spi(rig, div)
    ctx.spim.pmod({0: SCK, 1: MOSI, 2: MISO, 3: CS})   # /CS already driven high
    res = {"spi_div": div, "sck_hz": spi.sck_hz(), "seed": SEED, "sectors": []}
    say(f"SPI mode 0, CLKDIV {div}: SCK {spi.sck_hz() / 1e6:.3f} MHz (4 ticks per bit)")
    jedec = tuple(spi.xfer(bytes([0x9F, 0, 0, 0]))[1:])
    res["jedec"] = bytes(jedec).hex()
    say(f"JEDEC ID {bytes(jedec).hex(' ')}: {FLASH_IDS.get(jedec, 'not a W25Q32/64/128JV')}")
    need(jedec in FLASH_IDS, f"JEDEC ID {bytes(jedec).hex(' ')}: FF FF FF = no answer (MISO, /CS, power), "
                             "00 00 00 = MISO held low; anything else is another part")
    res["part"] = FLASH_IDS[jedec]
    sfdp = spi.xfer(bytes([0x5A, 0, 0, 0, 0]) + bytes(8))[5:]
    res["sfdp"] = sfdp.hex()
    say(f"SFDP at 0: {sfdp.hex(' ')}")
    need(sfdp[:4] == b"SFDP", "SFDP header isn't 53 46 44 50")
    s = flash_status(spi)
    res["status1"] = s
    need(not s & 1, f"status 0x{s:02X}: WIP set before anything was written")
    ok = True
    for addr in FLASH_SECTORS[:nsec]:
        data = pattern(SEED, addr, 256)
        flash_wren(spi)
        spi.xfer(bytes([0x20]) + addr.to_bytes(3, "big"))
        t_erase = flash_wait(spi, "sector erase", 1.0)
        erased = flash_read(spi, addr, 512)
        flash_wren(spi)
        spi.xfer(bytes([0x02]) + addr.to_bytes(3, "big") + data)
        t_prog = flash_wait(spi, "page program", 0.1)
        back = flash_read(spi, addr, 512)
        r = {"addr": f"0x{addr:06X}", "erase_ms": round(t_erase * 1e3, 3), "program_ms": round(t_prog * 1e3, 3),
             "erased_ff": sum(b == 0xFF for b in erased), "equal": sum(a == b for a, b in zip(back[:256], data)),
             "next_page_ff": sum(b == 0xFF for b in back[256:]), "read_hex": back[:256].hex()}
        res["sectors"].append(r)
        good = r["erased_ff"] == 512 and r["equal"] == 256 and r["next_page_ff"] == 256
        ok &= good
        say(f"sector {r['addr']}: erase {r['erase_ms']} ms, {r['erased_ff']} of 512 bytes 0xFF after it; "
            f"page program {r['program_ms']} ms, {r['equal']} of 256 bytes read back equal, next page "
            f"{r['next_page_ff']} of 256 still 0xFF: {'ok' if good else 'BAD'}")
    return ok, res


# ---------------------------------------------------------------- I2C (EEPROM)

START, STOP = 2, 3
W, R = lambda b: (b & 0xFF) << 24, lambda nack: 1 | (int(nack) << 2)
TIMEOUT_BIT, FAULT_BIT = 0x100, 0x200


# The divider rule of docs/guide.md ("I2C controller presets at 48 MHz"), for any
# clock. UM10204 rev. 7, Table 11, in ns: the minima the divider decides, and the
# largest SCL rise time of each mode; every interval that follows a stretched clock
# must beat its minimum plus that rise time by I2C_SPARE_NS.
I2C_MIN_NS = {100: {"tLOW": 4700, "tHIGH": 4000, "tHD;STA": 4000, "tSU;STA": 4700, "tSU;STO": 4000},
              400: {"tLOW": 1300, "tHIGH": 600, "tHD;STA": 600, "tSU;STA": 600, "tSU;STO": 600}}
I2C_RISE_NS = {100: 1000, 400: 300}
I2C_SPARE_NS = 50
I2C_SYNC_CLOCKS = 2                 # the input synchroniser, between SCL's rise and the tick the WAIT sees it on


def i2c_rate(rate):
    """The preset a rate names (100: Standard-mode, 400: Fast-mode), or PartError."""
    need(type(rate) is int and rate in i2c_controller.PRESETS,
         f"--rate is the i2c_master preset, {' or '.join(map(str, i2c_controller.PRESETS))}, not {rate!r}")
    return rate


def i2c_intervals(rate, div):
    """The shortest intervals of firmware/i2c_master.pasm in project clocks at a whole
    CLKDIV `div`, from the preset's LOW_EXTRA and HIGH_EXTRA (its header gives the tick
    counts): (clocks, needs the rise time). tLOW and the START hold are counted in
    ticks alone. tHIGH, tSU;STA and tSU;STO are the shortest after a stretched clock,
    measured from SCL's rise: the ticks after the WAIT saw SCL high, plus the
    synchroniser's 2 clocks. test/model/test_bench_parts.py measures all five on the
    cycle model, so a change to the firmware's ticks fails there."""
    _, low_extra, high_extra = i2c_controller.PRESETS[i2c_rate(rate)]
    after_wait = lambda ticks: ((ticks + high_extra) * div + I2C_SYNC_CLOCKS, True)   # noqa: E731
    return {"tLOW": ((4 + low_extra) * div, False), "tHD;STA": (4 * div, False),
            "tHIGH": after_wait(3), "tSU;STA": after_wait(4), "tSU;STO": after_wait(3)}


def i2c_margins_ns(f_clk, rate, div):
    """Each interval of i2c_intervals less what the rule asks of it, in ns (exact)."""
    f = Fraction(f_clk)
    return {name: Fraction(clocks * 10**9) / f - I2C_MIN_NS[rate][name]
            - ((I2C_RISE_NS[rate] + I2C_SPARE_NS) if rise else 0)
            for name, (clocks, rise) in i2c_intervals(rate, div).items()}


def i2c_clkdiv(f_clk, rate):
    """The smallest whole CLKDIV at f_clk that keeps the rule: at 48 MHz the presets'
    own 61 and 15, at 50 MHz 63 and 16. A whole divider, so every SCL period is a
    fixed number of clocks and scl_hz below is exact."""
    div = 3                          # the firmware's floor (its header: the SCL read-back WAIT)
    while min(i2c_margins_ns(f_clk, rate, div).values()) < 0:
        div += 1
    return div


class I2c:
    """i2c_master on core 0 (open drain, clock stretching with a timeout): the
    pe.i2c_controller preset `rate` (100 or 400), at i2c_clkdiv's divider."""

    def __init__(self, rig, rate=100):
        self.rig, self.rate = rig, i2c_rate(rate)
        self.div = i2c_clkdiv(rig.f_clk, rate)
        self.ticks_per_bit = i2c_controller.ticks_per_bit(rate)
        stop_core0(rig)
        pins(rig, {SDA: 0, SCL: 0}, od=(1 << SDA) | (1 << SCL), pout=(1 << SDA) | (1 << SCL))
        prog = i2c_controller.assemble(rate, sda=SDA, scl=SCL)     # the preset's image; its own .clkdiv is for 48 MHz
        load0(rig, prog, out_pins=(SDA, 1), in_pins=SDA, clkdiv=self.div << 8)
        start_core0(rig)
        self.flagged = []                           # every reply with bit 8 (timeout) or 9 (bus fault)

    def scl_hz(self):
        """SCL of a data bit with ideal edges: the firmware's ticks per bit, not a constant here."""
        return self.rig.f_clk / (self.ticks_per_bit * self.div)

    def run(self, words, nreplies):
        got = pump(self.rig, words, nreplies, 2.0, "I2C")
        self.flagged += [w for w in got if w & (TIMEOUT_BIT | FAULT_BIT)]
        return got

    def probe(self, addr):
        """True when the address is ACKed (an empty write)."""
        return self.run([START, W(addr << 1), STOP], 1)[0] == 0

    def write(self, addr, data):
        """The ACK bits: [address, each byte]; 0 = ACK."""
        return self.run([START, W(addr << 1)] + [W(b) for b in data] + [STOP], 1 + len(data))

    def write_read(self, addr, wdata, n):
        """Write wdata, repeated START, read n (ACK all but the last). (acks, bytes)."""
        words = [START, W(addr << 1)] + [W(b) for b in wdata] + [START, W((addr << 1) | 1)]
        words += [R(i == n - 1) for i in range(n)] + [STOP]
        got = self.run(words, len(wdata) + 2 + n)
        return got[:len(wdata) + 2], bytes(w & 0xFF for w in got[len(wdata) + 2:])

    def close(self):
        """Stop the core once the bus is idle. A STOP has no reply, so the last
        transfer's replies arrive while its STOP is still queued: wait (at most
        50 ms) until the controller is back at its first PULL with nothing queued,
        or the part would be left without its STOP."""
        rig, t_end = self.rig, self.rig.now() + 0.05
        while rig.now() < t_end:
            st = rig.read(STATUS0)
            if st & (HALTED | FAULT) or (st & STALLED and not st & 15 and rig.read(PC0) == 0):
                break
            rig.idle()
        stop_core0(rig)


def eeprom_pages(params):
    pages = params.get("pages", EEPROM_DEFAULT_PAGES)
    if type(pages) is not int or not 1 <= pages <= EEPROM_MAX_PAGES:
        raise bench_run.Refused(f"EEPROM pages must be in 1..{EEPROM_MAX_PAGES} from 0x{EEPROM_BASE:04x}")
    return pages


def eeprom_rate(params):
    rate = params.get("rate", 100)
    if type(rate) is not int or rate not in i2c_controller.PRESETS:
        raise bench_run.Refused(f"EEPROM --rate is the i2c_master preset, "
                                f"{' or '.join(map(str, i2c_controller.PRESETS))}, not {rate!r}")
    return rate


def eeprom_confirmation(params):
    """The phrase for this run's parameters. The runner asks for it before the lock,
    the guard and the rig, so a page count or a rate it refuses opens nothing."""
    eeprom_rate(params)
    end = EEPROM_BASE + eeprom_pages(params) * EEPROM_PAGE_SIZE - 1
    return f"wired eeprom overwrite 0x{EEPROM_BASE:04x}-0x{end:04x}"


def act_eeprom(ctx):
    rig, p, say = ctx.rig, ctx.params, ctx.say
    npages, rate = eeprom_pages(p), eeprom_rate(p)
    bus = I2c(rig, rate)
    ctx.spim.pmod({4: SDA, 5: SCL})                   # both released (open drain, PIN_OUT high)
    name = i2c_controller.NAMES[bus.rate]
    res = {"rate": bus.rate, "preset": name, "clkdiv": bus.div, "ticks_per_bit": bus.ticks_per_bit,
           "scl_hz": bus.scl_hz(), "seed": SEED, "pages": []}
    say(f"I2C, {name} preset ({bus.ticks_per_bit} ticks per bit), CLKDIV {bus.div}: "
        f"SCL {bus.scl_hz() / 1e3:.2f} kHz")
    a50, a51 = bus.probe(EEPROM_ADDR), bus.probe(EEPROM_ADDR + 1)
    res.update(ack_0x50=a50, ack_0x51=a51)
    say(f"address 0x50: {'ACK' if a50 else 'NACK'}; 0x51: {'ACK' if a51 else 'NACK'}")
    need(a50, "no ACK at 0x50: the part, its A0-A2 (to GND), SDA/SCL swapped, or a missing pull-up")
    need(not a51, "0x51 ACKed too: A0 isn't tied to GND, or another part is on the bus")
    ok = True
    for i in range(npages):
        a = EEPROM_BASE + EEPROM_PAGE_SIZE * i
        data = pattern(SEED, a, EEPROM_PAGE_SIZE)
        acks = bus.write(EEPROM_ADDR, [a >> 8, a & 0xFF] + list(data))
        t0, polls = rig.now(), 0
        while True:                                    # ACK polling: NACKed during the write cycle
            polls += 1
            if bus.probe(EEPROM_ADDR):
                break
            need(rig.now() - t0 < 0.05, "still busy 50 ms after the page write (5 ms is the datasheet's)")
        t_wr = rig.now() - t0
        _, seq = bus.write_read(EEPROM_ADDR, [a >> 8, a & 0xFF], 64)
        singles = {o: bus.write_read(EEPROM_ADDR, [(a + o) >> 8, (a + o) & 0xFF], 1)[1][0] for o in (0, 31, 63)}
        r = {"addr": f"0x{a:04X}", "write_acks": sum(x == 0 for x in acks), "write_ms": round(t_wr * 1e3, 3),
             "polls": polls, "sequential_equal": sum(x == y for x, y in zip(seq, data)),
             "random_equal": sum(singles[o] == data[o] for o in singles), "read_hex": seq.hex()}
        res["pages"].append(r)
        good = r["write_acks"] == 67 and r["sequential_equal"] == 64 and r["random_equal"] == 3
        ok &= good
        say(f"page {r['addr']}: {r['write_acks']} of 67 bytes ACKed (address, 2 word-address bytes, 64 data), write cycle {r['write_ms']} ms "
            f"({polls} polls); sequential read {r['sequential_equal']} of 64 equal, random reads "
            f"{r['random_equal']} of 3: {'ok' if good else 'BAD'}")
    bus.close()
    res["flagged"] = [hex(w) for w in bus.flagged]
    if bus.flagged:
        say(f"replies with a clock-stretch timeout (bit 8) or bus fault (bit 9): {res['flagged']}")
    return ok and not bus.flagged, res


# ---------------------------------------------------------------- 1-Wire (DS18B20)

class OneWire:
    def __init__(self, rig):
        self.rig = rig
        stop_core0(rig)
        pins(rig, {DQ: 0}, od=1 << DQ, pout=1 << DQ)
        prog = asm.assemble((FW / "onewire.pasm").read_text(), {"DQ": DQ})
        self.div = round(rig.f_clk / 1e6)
        load0(rig, prog, in_pins=DQ, clkdiv=self.div << 8)
        start_core0(rig)

    def reset(self):
        return pump(self.rig, [0], 1, 0.1, "1-Wire")[0] == 1

    def write(self, *bs):
        pump(self.rig, [1 | (b << 8) for b in bs], len(bs), 0.1 + 0.001 * len(bs), "1-Wire")

    def read(self, n=1):
        return bytes(w & 0xFF for w in pump(self.rig, [2] * n, n, 0.1 + 0.001 * n, "1-Wire"))

    def close(self):
        stop_core0(self.rig)


def act_onewire(ctx):
    rig, p, say = ctx.rig, ctx.params, ctx.say
    n = max(1, p.get("conversions") or 10)
    interval = p.get("interval")
    interval = (0.0 if rig.model else 1.0) if interval is None else interval
    ow = OneWire(rig)
    ctx.spim.pmod({6: DQ})
    need(ow.reset(), "no presence pulse: DQ wiring, the 4.7 kohm pull-up, VDD or GND (flat face toward you: GND, DQ, VDD)")
    ow.write(0x33)
    rom = ow.read(8)
    res = {"rom": rom.hex(), "rom_crc_ok": crc8_maxim(rom) == 0, "conversions": []}
    say(f"ROM {rom.hex(' ')}: family 0x{rom[0]:02X}, CRC-8 {'good' if res['rom_crc_ok'] else 'BAD'}")
    need(rom[0] == 0x28, f"family 0x{rom[0]:02X}, not 0x28 (DS18B20)")
    need(res["rom_crc_ok"], "ROM CRC-8 bad")
    ok = True
    for i in range(n):
        t_start = rig.now()
        need(ow.reset(), f"conversion {i}: no presence")
        ow.write(0xCC, 0x44)
        t0, done = rig.now(), False
        while rig.now() - t0 < 1.0:                  # read slots: 0 while converting, then 1
            if ow.read(1)[0] == 0xFF:
                done = True
                break
        t_conv = rig.now() - t0
        need(ow.reset(), f"conversion {i}: no presence")
        ow.write(0xCC, 0xBE)
        pad = ow.read(9)
        raw = int.from_bytes(pad[:2], "little", signed=True)
        c = {"t_s": round(t_start, 3), "done": done, "conv_ms": round(t_conv * 1e3, 1), "scratchpad": pad.hex(),
             "crc_ok": crc8_maxim(pad) == 0, "temp_c": raw / 16}
        res["conversions"].append(c)
        good = done and c["crc_ok"] and raw != 0x0550 and -20 <= c["temp_c"] <= 70
        ok &= good
        say(f"conversion {i}: {c['conv_ms']} ms{'' if done else ' (NOT DONE in 1 s)'}, scratchpad "
            f"{pad.hex(' ')}, CRC-8 {'good' if c['crc_ok'] else 'BAD'}, {c['temp_c']:.4f} C"
            + ("" if good else " BAD (85.0 C is the power-on value: no conversion)"))
        if interval and i < n - 1:
            rig.sleep(interval)
    ow.close()
    return ok, res


# ---------------------------------------------------------------- steps

POWER = (("100 nF", "from the part's VCC to its GND, at the part"),
         ("3.3 V and GND", "from J2 silkscreen 11/12 (3.3 V) and 9/10 (GND): measure 9 = GND with the meter first"))
STEPS = [
    Step("flash", "SPI NOR flash: JEDEC ID, SFDP, erase, program, read", pins={p: {t} for p, t in FLASH_PADS.items()},
         action="flash", apps=APPS,
         checks=("Winbond W25Q32JV / W25Q64JV (or ...FV): 2.7-3.6 V. Never a W25Q..FW (1.8 V)",
                 "A module: no regulator, no level shifter; /WP and /HOLD pulled to VCC"),
         wires=(("J2 silkscreen 1 (uio2 SCK)", "flash pin 6 CLK"), ("J2 silkscreen 3 (uio3 MOSI)", "flash pin 5 DI/IO0"),
                ("J2 silkscreen 5 (uio4 MISO, input)", "flash pin 2 DO/IO1"),
                ("J2 silkscreen 7 (uio5 /CS)", "flash pin 1 /CS, and 10 kohm from it to 3.3 V"),
                ("3.3 V", "flash pins 8 VCC, 3 /WP, 7 /HOLD"), ("GND", "flash pin 4")) + POWER,
         off=("J2 silkscreen 8 (pmod[7]): nothing", "No 5 V anywhere on the breadboard"),
         ok="JEDEC EF 40 16/17/18, SFDP header, 3 sectors: 512 of 512 0xFF after erase, 256 of 256 equal, next page 0xFF",
         fail="FF FF FF: MISO, /CS or power. 00 00 00: MISO held low. WEL not set: /WP low"),
    Step("eeprom", "I2C EEPROM: ACK at 0x50, page writes, ACK polling, reads", pins={p: {t} for p, t in EEPROM_PADS.items()},
         action="eeprom", apps=APPS, phrase=eeprom_confirmation,
         checks=("Microchip 24LC256 / 24AA256 (DIP-8, 2.5-5.5 V), or an AT24C256 module powered at 3.3 V",
                 "A module: its pull-ups go to its own VCC pin (3.3 V here), never to an on-board 5 V",
                 "Use a scratch part. This step overwrites the entire address range in the confirmation phrase"),
         wires=(("J2 silkscreen 2 (uio0 SDA)", "24LC256 pin 5 SDA, and 4.7 kohm from it to 3.3 V"),
                ("J2 silkscreen 4 (uio1 SCL)", "24LC256 pin 6 SCL, and 4.7 kohm from it to 3.3 V"),
                ("3.3 V", "24LC256 pin 8 VCC"), ("GND", "24LC256 pins 1, 2, 3 (A0-A2), 4 (VSS) and 7 (WP)")) + POWER,
         off=("J2 silkscreen 8 (pmod[7]): nothing",),
         ok="ACK at 0x50, NACK at 0x51; 3 pages: 67 of 67 ACKed, 64 of 64 and 3 of 3 read back equal; no flagged reply",
         fail="no ACK at 0x50: A0-A2, SDA/SCL swapped, pull-ups. Bit 8 replies: SCL held low. Bit 9: SDA stuck low"),
    Step("onewire", "DS18B20: presence, ROM, conversions with CRC-8", pins={p: {t} for p, t in ONEWIRE_PADS.items()},
         action="onewire", apps=APPS,
         checks=("Maxim DS18B20 (TO-92, 3.0-5.5 V), externally powered (VDD wired), not parasitic",
                 "Or the 3-pin module that carries the 4.7 kohm"),
         wires=(("J2 silkscreen 6 (uio6 DQ)", "DS18B20 middle pin DQ, and 4.7 kohm from it to 3.3 V"),
                ("3.3 V", "DS18B20 right pin VDD (flat face toward you)"), ("GND", "DS18B20 left pin")) + POWER,
         off=("J2 silkscreen 8 (pmod[7]): nothing",),
         ok="presence; ROM family 0x28, CRC-8 good; 10 conversions, CRC-8 good, room temperature, rising when held",
         fail="no presence: DQ, the pull-up, VDD. 85.0 C: the conversion didn't run (power)"),
]
PARAMS = (("spi_div", int, None, "flash: protoemu clocks per SPI tick (>= 3; default f_clk / 4 MHz)"),
          ("sectors", int, 3, "flash: test sectors (1-3)"),
          ("rate", int, 100, "eeprom: the i2c_master preset, 100 (Standard-mode) or 400 (Fast-mode)"),
          ("pages", int, EEPROM_DEFAULT_PAGES, f"eeprom: 64-byte scratch pages (1-{EEPROM_MAX_PAGES})"),
          ("conversions", int, 10, "onewire: conversions"),
          ("interval", float, None, "onewire: seconds between conversions (default 1 on the board)"))


def model_rig(step, f_clk, params, **kw):
    """The step's part on the cycle model, on the pads the wiring table gives it.
    kw: the part model's options (tests: a wrong ID, no presence, a short write cycle)."""
    from pe import parts
    if step.name == "flash":
        kw.setdefault("t_erase", 200e-6)
        kw.setdefault("t_program", 50e-6)
        dev = parts.SpiNorFlash(sck=0, mosi=1, miso=2, cs=3, **kw)
    elif step.name == "eeprom":
        kw.setdefault("t_wr", 300e-6)
        dev = parts.Eeprom24(sda=4, scl=5, **kw)
    else:
        kw.setdefault("t_conv", 2e-3)
        dev = parts.Ds18b20(dq=6, **kw)
    rig = bench_run.PadModelRig(f_clk, devices=[dev])
    rig.part = dev
    return rig


def main(argv=None):
    return bench_run.main(argv, STEPS, sys.modules[__name__], __doc__, model_rig=model_rig, params=PARAMS)


if __name__ == "__main__":
    sys.exit(main())
