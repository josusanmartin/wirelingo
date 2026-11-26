"""sdi12_recorder firmware on the cycle model of the release chip (3 cores,
48 MHz) against a sensor written from the SDI-12 specification
(sdi12_device.py), which sees only the line. docs/blind2/sdi12.md.

An exchange at 1200 baud lasts 80 ms and more, 4 million clocks, so only the
tests named `true_rate` run at the real divider (CLKDIV 1250). The others run
the same program with CLKDIV 25 and a sensor whose every time is a fiftieth
(speed = 50): the same waveform in ticks, 50 times shorter."""
import pathlib
import sys

import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import sdi12_device as sd

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
CLK_NS = 1000 / 48
TX, DE, RX = 8, 9, 16                 # uo0, uo1, ui0
TICK_MS = 1 / 1.2 / 32                # one tick at CLKDIV 1250: 26.04 us
LAT, END = 0x4000, 0x8000
FERR, PERR = 0x100, 0x200
NORESP, NOLF, GAP, OVERRUN = 0x100, 0x200, 0x400, 0x800
SRC = (FW / "sdi12_recorder.pasm").read_text()


def load(src=SRC):
    return asm.assemble(src, {"TX": TX, "DE": DE, "RX": RX})


def words(text, brk=True, wait=640):
    """The TX FIFO words of one command: n, the break flag and the wait, then
    the characters four to a word."""
    b = text.encode("latin-1")
    return [len(b) | (brk << 8) | (wait << 16)] + [int.from_bytes(b[i:i + 4], "little") for i in range(0, len(b), 4)]


class Reply:
    def __init__(self, recs):
        self.recs = recs
        self.end = recs[-1]
        self.lat = next((r & 0x3FFF for r in recs if r & LAT), None)
        self.chars = [r for r in recs if not r & (LAT | END)]
        self.text = "".join(chr(r & 0x7F) for r in self.chars)
        self.bad = [(i, r & 0x300) for i, r in enumerate(self.chars) if r & 0x300]
        self.flags, self.count = self.end & 0xF00, self.end & 0xFF


class Rig:
    def __init__(self, dev=None, speed=50, drain=True, src=SRC, clkdiv=None, **sensor):
        self.mh = ModelHost(ncores=3, nbanks=3)
        self.dev = dev or sd.Sdi12Sensor(speed=speed, **sensor)
        self.speed = speed
        self.prog = load(src)
        self.mh.apply(host.load_program(0, self.prog, out_pins=(TX, 1), in_pins=RX,
                                        clkdiv=clkdiv or (1250 // speed) << 8))
        self.mh.write(sim.core_reg(0, sim.C_CRCCTRL), 0x100001)      # the parity tap
        self.mh.start(1)
        self.rx, self.drain = [], drain
        self.t_release = None

    def now_ms(self):
        """Time in the specification's milliseconds (speed scaled out)."""
        return self.mh.chip.cycle * CLK_NS * self.speed / 1e6

    def step(self):
        m = self.mh
        t = round(m.chip.cycle * CLK_NS, 4)
        uo = m.chip.outputs()[0]
        tx, de = (uo >> (TX - 8)) & 1, (uo >> (DE - 8)) & 1
        self.dev.feed(t, tx, de)
        level, oe = self.dev.drive(t + CLK_NS - 0.001)
        m.ui = tx if de else (level if oe else 0)     # nobody driving: the line rests at marking
        m.step()
        if self.drain and m.chip.cores[0].rxf:
            self.rx += m.pop_all(0)

    def run_ms(self, ms):
        for _ in range(int(ms * 1e6 / self.speed / CLK_NS)):
            self.step()

    def cmd(self, text, brk=True, wait=640, limit=8_000_000):
        for w in words(text, brk, wait):
            self.mh.push(0, w)
        for _ in range(limit):
            self.step()
            if self.rx and self.rx[-1] & END:
                out, self.rx = self.rx, []
                return Reply(out)
        raise AssertionError(f"no end record for {text!r}: {self.rx}")


def test_size():
    assert len(load().words) == 92


def test_crc_of_the_specification_examples():
    """Section 4.4.12.2's examples, so that the far end's CRC is the specification's."""
    for body, crc in (("0+3.14", "OqZ"), ("0+3.14+2.718+1.414", "Ipz"), ("0+1.11+2.22+3.33+4.44+5.55+6.66", "I]q"),
                      ("0+7.77+8.88+9.99", "IvW"), ("1+1.23+2.34+345+4.4678", "KoO"), ("0", "AP@")):
        assert sd.crc_chars(body) == crc


def test_acknowledge_identify_measure_data():
    r = Rig()
    a = r.cmd("0!")
    assert (a.text, a.flags, a.count, a.bad) == ("0\r\n", 0, 3, [])
    a = r.cmd("0I!", brk=False)
    assert (a.text, a.flags, a.bad) == ("014WIRELINGBLIND2001A1\r\n", 0, [])
    a = r.cmd("0M!", brk=False)
    assert (a.text, a.flags) == ("00003\r\n", 0)
    a = r.cmd("0D0!", brk=False)
    assert (a.text, a.flags, a.count) == ("0+1.23-4.56+789\r\n", 0, 17)
    assert r.dev.commands == ["0!", "0I!", "0M!", "0D0!"]
    assert not r.dev.errors and not r.dev.ignored, (r.dev.errors, r.dev.ignored)


def test_crc_response_checked_by_the_host():
    r = Rig(values="+3.14")
    assert r.cmd("0MC!").text == "00003\r\n"
    a = r.cmd("0D0!", brk=False)
    assert a.text == "0+3.14OqZ\r\n" and a.flags == 0          # the specification's own example
    body, crc = a.text[:-5], a.text[-5:-2]
    assert sd.crc_chars(body) == crc
    assert not r.dev.errors, r.dev.errors


def check_figures(r, a, resp_ms):
    seen = r.dev.seen
    assert not r.dev.errors, r.dev.errors
    assert seen["break_ms"] == pytest.approx(12.5, abs=1e-6)             # 480 ticks; at least 12
    assert seen["mark_after_break_ms"] == pytest.approx(8.75, abs=1e-6)  # 336 ticks; at least 8.33
    assert seen["bit_edge_err_ns"] < 0.01                                # every edge on the 1200 baud grid
    assert abs(seen["gap_ms"]) < 1e-6 and seen["stop_bits"] == pytest.approx(1, abs=1e-6)
    assert abs(seen["release_ms"]) < 1e-6                                # at the end of the stop bit; at most 7.5
    # the latency record: the start bit is seen on tick t of a wait that begins 4 ticks after the release
    assert (a.lat + 4) * TICK_MS == pytest.approx(resp_ms, abs=TICK_MS + 0.002)
    assert (a.lat + 4) * TICK_MS >= resp_ms


def test_true_rate_exchange_and_figures():
    """1200 baud at 48 MHz, CLKDIV 1250, nothing scaled: break, marking,
    command, release, response; the sensor's figures against section 7."""
    r = Rig(speed=1, resp_ms=9.0)
    t0 = r.now_ms()
    a = r.cmd("0!")
    assert (a.text, a.flags, a.count, a.bad) == ("0\r\n", 0, 3, [])
    check_figures(r, a, 9.0)
    # break 12.5, marking 8.75, 2 characters, 9 ms, 3 characters, then 8.85 ms from the middle of the last stop
    # bit; and about 32 ticks (0.84 ms) of instructions before the break and after the wait
    total = 12.5 + 8.75 + 20 / 1.2 + 9.0 + 30 / 1.2 + 340 * TICK_MS - 0.5 / 1.2
    assert 0 < r.now_ms() - t0 - total < 1.0


def test_true_rate_no_response():
    """A mute sensor at the real rate: the end record says so 16.67 ms after the release."""
    r = Rig(speed=1, mute=True)
    for w in words("0!"):
        r.mh.push(0, w)
    t_rel = None
    while not r.rx:
        de = (r.mh.chip.outputs()[0] >> (DE - 8)) & 1
        r.step()
        if de and not (r.mh.chip.outputs()[0] >> (DE - 8)) & 1:
            t_rel = r.now_ms()
    assert r.rx == [END | NORESP]
    waited = r.now_ms() - t_rel
    assert 16.67 <= waited < 16.67 + 0.4, waited
    assert r.dev.commands == ["0!"] and not r.dev.errors


def test_figures_scaled_run_matches():
    """The same figures from the scaled run the other tests use."""
    r = Rig(resp_ms=12.0)
    a = r.cmd("0!")
    check_figures(r, a, 12.0)


@pytest.mark.parametrize("resp_ms", [8.33, 10.0, 15.0, 15.4])
def test_latency_record_follows_the_sensor(resp_ms):
    r = Rig(resp_ms=resp_ms)
    a = r.cmd("0!")
    assert a.text == "0\r\n" and a.flags == 0
    assert 0 <= (a.lat + 4) * TICK_MS - resp_ms < TICK_MS + 0.002
    assert not r.dev.errors, r.dev.errors


def test_no_response_and_late_response():
    r = Rig(mute=True)
    a = r.cmd("0!")
    assert a.recs == [END | NORESP]
    r2 = Rig(resp_ms=17.5)                 # later than the 16.67 ms the recorder waits
    assert r2.cmd("0!").recs == [END | NORESP]
    r2.run_ms(60)
    r2.rx = []
    r2.dev.resp_ms = 9.0
    assert r2.cmd("0!").text == "0\r\n"    # the core lives


@pytest.mark.parametrize("k", [0, 3, 22, 23])
def test_parity_error_is_reported(k):
    r = Rig(parity_fault=k)
    a = r.cmd("0I!")
    assert a.bad == [(k, PERR)]
    assert a.count == 24
    assert (a.flags == NOLF) == (k == 23)          # a line feed with a bad parity bit is not a line feed
    good = "014WIRELINGBLIND2001A1\r\n"
    assert a.text[:k] + a.text[k + 1:] == good[:k] + good[k + 1:]


def test_framing_error_is_reported():
    r = Rig(framing_fault=2)
    a = r.cmd("0I!")
    assert (2, FERR) in a.bad and a.count == 24


def test_response_cut_short():
    r = Rig(truncate=5)
    a = r.cmd("0I!")
    assert (a.text, a.flags, a.count) == ("014WI", NOLF, 5)


def test_gap_between_characters():
    r = Rig(gap_ms=1.5)
    a = r.cmd("0I!")
    assert a.text == "014WIRELINGBLIND2001A1\r\n" and a.flags == 0
    r = Rig(gap_ms=1.9)                    # more than the 1.66 ms section 7 allows
    a = r.cmd("0I!")
    assert a.text == "014WIRELINGBLIND2001A1\r\n" and a.flags == GAP and not a.bad


@pytest.mark.parametrize("baud", [1152.0, 1176.0, 1224.0, 1248.0])
def test_sensor_bit_rate_off_by_up_to_4_percent(baud):
    r = Rig(baud=baud)
    a = r.cmd("0I!")
    assert (a.text, a.flags, a.bad) == ("014WIRELINGBLIND2001A1\r\n", 0, [])


@pytest.mark.parametrize("baud", [1100.0, 1300.0])
def test_sensor_bit_rate_off_by_8_percent_is_flagged(baud):
    r = Rig(baud=baud)
    a = r.cmd("0I!")
    assert a.bad or a.flags, (a.text, a.bad, a.flags)


def test_sample_point_is_the_middle_of_the_bit():
    """Every data and parity bit is right only between 49 % and 55 % of its
    time and the recorder still reads right: it samples 48 to 49 ticks after
    the start edge, 50 % to 53 % of a bit. A window just before or just after
    reads wrong, so the far end has teeth."""
    good = "014WIRELINGBLIND2001A1\r\n"
    a = Rig(eye=(0.49, 0.55)).cmd("0I!")
    assert (a.text, a.flags, a.bad) == (good, 0, [])
    for eye in ((0.40, 0.49), (0.55, 0.64)):
        a = Rig(eye=eye).cmd("0I!")
        assert a.text != good


def test_break_rule_and_sleep():
    """Section 7: no break is needed within 87 ms of marking for the same
    sensor; after 100 ms the sensor is in standby and only a break wakes it."""
    r = Rig()
    assert r.cmd("0!").text == "0\r\n"
    r.run_ms(60)
    assert r.cmd("0!", brk=False).text == "0\r\n"
    r.run_ms(120)
    assert r.cmd("0!", brk=False).recs == [END | NORESP]
    assert r.dev.ignored[-1] == ("0!", "asleep: no break")
    assert r.cmd("0!").text == "0\r\n"
    assert not r.dev.errors, r.dev.errors


def test_other_address_and_address_change():
    r = Rig(address="3")
    assert r.cmd("0!").recs == [END | NORESP]
    assert r.cmd("?!").text == "3\r\n"
    assert r.cmd("3A5!", brk=False).text == "5\r\n"
    assert r.cmd("3!").recs == [END | NORESP]
    assert r.cmd("5!").text == "5\r\n"
    assert not r.dev.errors, r.dev.errors


def test_service_request_heard_by_a_listen_command():
    """aM1! answers ttt = 001; the sensor's service request comes 30 ms after
    its response. A zero command word listens without touching the line."""
    r = Rig()
    assert r.cmd("0M1!").text == "00011\r\n"
    de_seen = []
    r.mh.push(0, 2000 << 16)               # listen for 2000 ticks (52 ms)
    while not (r.rx and r.rx[-1] & END):
        r.step()
        de_seen.append((r.mh.chip.outputs()[0] >> (DE - 8)) & 1)
    a = Reply(r.rx)
    assert a.text == "0\r\n" and a.flags == 0
    assert not any(de_seen)
    assert not r.dev.errors, r.dev.errors


def test_longest_staged_command():
    """A command word and 28 characters fill the 8-word FIFO."""
    text = "0X" + "ABCDEFGHIJKLMNOPQRSTUVWXY" + "!"
    assert len(text) == 28 and len(words(text)) == 8
    r = Rig()
    assert r.cmd(text).recs == [END | NORESP]      # the sensor has no such command
    assert r.dev.commands == [text]
    assert abs(r.dev.seen["gap_ms"]) < 1e-6 and not r.dev.errors, r.dev.errors


def test_every_character_both_ways():
    """All 128 codes sent (parity made here, checked by the sensor) and all
    128 received (parity checked here)."""
    codes = [c for c in range(128) if chr(c) != "!"]
    r = Rig()
    sent = []
    for i in range(0, len(codes), 26):
        text = "0" + "".join(map(chr, codes[i:i + 26])) + "!"
        r.cmd(text, brk=True)
        sent.append(text)
    assert r.dev.commands == sent and not r.dev.ignored and not r.dev.errors
    got = ""
    for i in range(0, 128, 64):
        r.dev.values = "".join(map(chr, range(i, i + 64)))
        a = r.cmd("0D0!")
        assert not a.bad and a.count == 67
        got += a.text[1:-2]
    assert got == "".join(map(chr, range(128)))


def test_rx_overrun_is_reported():
    """The host does not drain: 8 records fit, the rest are dropped and the end
    record says so once there is room for it."""
    r = Rig(drain=False)
    for w in words("0I!"):
        r.mh.push(0, w)
    r.run_ms(400)
    c = r.mh.chip.cores[0]
    assert len(c.rxf) == 8 and c.stalled
    first = r.mh.pop_all(0)
    assert first[0] & LAT and "".join(chr(x & 0x7F) for x in first[1:]) == "014WIRE"
    r.drain = True
    r.run_ms(5)
    a = Reply(r.rx)
    assert a.flags == OVERRUN and a.count == 24 and a.text == "\n"       # the last character is kept for the end
    r.rx = []
    assert r.cmd("0!").text == "0\r\n"


def test_far_end_rejects_a_short_break_and_a_wrong_rate():
    r = Rig(src=SRC.replace(".define BRK 480", ".define BRK 400"))      # 10.4 ms
    assert r.cmd("0!").recs == [END | NORESP]
    assert any("surely a break" in e for e in r.dev.errors), r.dev.errors
    r = Rig(src=SRC.replace(".define MRK 336", ".define MRK 300"))      # 7.8 ms of marking
    r.cmd("0!")
    assert any("marking after the break" in e for e in r.dev.errors), r.dev.errors
    r = Rig(clkdiv=26 << 8)                                             # 4 % slow
    r.cmd("0I!")
    assert r.dev.seen["bit_edge_err_ns"] > 100e3
