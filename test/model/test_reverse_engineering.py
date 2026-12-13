"""Capture -> understand -> impersonate, on the model (docs/reverse-engineering.md).

1. Capture: an I2C master talks to an EEPROM; core 0 runs la_capture on the
   two bus lines and the host drains its records.
2. Understand: pe.la decodes the records into a transcript and the register
   image the EEPROM exposed.
3. Impersonate: the EEPROM is removed; core 1 runs i2c_device at the decoded
   address, serving the decoded image. The same master gets the same answers,
   and core 0's capture of the clone decodes to the same transcript. Then a
   man in the middle: one register is changed on its way to the master.

Plus the capture timing contract (edges timestamped to the tick by WAIT kind
7's timeout counter) and the gap marker when the host stops draining.
"""
import os
import pathlib
import random

import pytest

from pe import asm, host, i2cbus, i2cdev, la, sim
from pe.modelhost import ModelHost

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
SDA, SCL = 0, 1
HALF = 62                                   # SCL half period, clocks: 400 kHz at 50 MHz
CHANNELS = 0b11                             # la_capture's MASK: SDA, SCL
_rng = random.Random(5)
ROM = bytes(_rng.getrandbits(8) for _ in range(256))
OPS = [
    ("wr", 0x50, [0x10], 8),                # register read: pointer 0x10, 8 bytes
    ("w", 0x50, [0x20, 0xCA, 0xFE]),        # write two bytes at 0x20
    ("wr", 0x50, [0x20], 2),                # read them back
    ("w", 0x51, [0x00]),                    # nobody at 0x51
]
TRANSCRIPT = [
    "write to 0x50: 10",
    "read 8 bytes from 0x50: " + " ".join(f"{b:02X}" for b in ROM[0x10:0x18]),
    "write to 0x50: 20 CA FE",
    "write to 0x50: 20",
    "read 2 bytes from 0x50: CA FE",
    "write to 0x51: address NACKed",
]


def chip():
    mh = ModelHost()
    mh.apply(host.pin_owner_writes({SDA: 1, SCL: 1}))
    mh.write(sim.A_POUT, 0b11)               # released
    mh.write(sim.A_OD, 0b11)
    mh.pull_up = 0b11
    cap = asm.assemble((FW / "la_capture.pasm").read_text(), {"MASK": CHANNELS})
    mh.apply(host.load_program(0, cap, in_pins=0, clkdiv=1 << 8))
    return mh


def run_master(mh, ops, eeprom=None, device=None, budget=600000):
    """Master (+ EEPROM) on the bus; the host drains core 0's records and
    serves core 1's events. Returns (master results, capture words)."""
    m = i2cbus.Master(mh.bus_uio, SDA, SCL, HALF)
    gen, wait = m.run(ops), 0
    words = []
    en = 0b11 if device else 0b01
    mh.write(sim.A_CTRL, en | (1 << 8) | (1 << 16))   # (re)start core 0 with its FIFOs cleared
    for _ in range(budget):
        bus = mh.bus_uio()
        if eeprom:
            eeprom.tick(bus)
        if wait == 0:
            try:
                wait = next(gen)
            except StopIteration:
                break
        wait -= 1
        mh.ext_oe = m.low | (eeprom.low if eeprom else 0)
        mh.uio = 0
        mh.step()
        words += mh.pop_all(0)
        if device:
            for ev in mh.pop_all(1):
                for b in device.handle(ev):
                    mh.push(1, b)
    else:
        raise AssertionError("master did not finish")
    mh.step(200)
    words += mh.pop_all(0)
    return m, words


def decode(words):
    cap = la.decode_records(words, CHANNELS)
    assert cap.exact, cap.gaps
    ev = la.i2c_events(cap, SDA, SCL)
    return cap, ev, la.i2c_summary(ev)


def test_capture_understand_impersonate():
    mh = chip()
    # 1. capture the real device
    ee = i2cbus.Eeprom(SDA, SCL, 0x50, ROM)
    m, words = run_master(mh, OPS, eeprom=ee)
    answers = m.results
    assert answers[0] == list(ROM[0x10:0x18]) and answers[2] == [0xCA, 0xFE] and answers[3] is None
    # 2. understand
    cap, ev, text = decode(words)
    print("\ncaptured:", len(words), "records,", f"{cap.end * 20 / 1000:.0f} us\n  " + "\n  ".join(text))
    assert text == TRANSCRIPT
    if os.environ.get("RE_DUMP"):                  # keep the records for pe.la's command line
        d = pathlib.Path(os.environ["RE_DUMP"])
        d.mkdir(parents=True, exist_ok=True)
        (d / "capture.txt").write_text("".join(f"{w:08x}\n" for w in words))
    image = la.i2c_register_image(ev)
    assert list(image) == [0x50]
    assert image[0x50] == {**{r: ROM[r] for r in range(0x10, 0x18)}, 0x20: 0xCA, 0x21: 0xFE}
    # 3. impersonate: the EEPROM is gone; core 1 answers at the decoded address
    addr = list(image)[0]
    dev = i2cdev.Device(addr, mem=image[addr])
    mh.apply(dev.setup_writes(1, asm.assemble((FW / "i2c_device.pasm").read_text(), {"SDA": SDA, "SCL": SCL}), SDA, SCL))
    m2, words2 = run_master(mh, OPS, device=dev)
    assert m2.results == answers
    _, _, text2 = decode(words2)
    assert text2 == TRANSCRIPT                     # the clone looks the same on the wire
    print("clone: same answers, same transcript")
    # man in the middle: register 0x12 is changed on its way to the master
    mitm = i2cdev.Device(addr, mem=image[addr], on_read=lambda reg, v: 0x00 if reg == 0x12 else v)
    m3, words3 = run_master(mh, OPS[:1], device=mitm)
    want = list(ROM[0x10:0x18])
    want[2] = 0x00
    assert m3.results == [want]
    assert decode(words3)[2][1] == "read 8 bytes from 0x50: " + " ".join(f"{b:02X}" for b in want)


def test_register_image_follows_the_ack_on_each_byte():
    """A byte the device NACKed is not learned as written, and a read ends at
    the byte the controller NACKs. The transcript still shows every byte."""
    events = []

    def transfer(address_byte, data):
        events.append(("S", len(events)))
        for byte, ack in [(address_byte, True), *data]:
            events.append(("B", len(events), byte, ack))
        events.append(("P", len(events)))

    # pointer 0xfe, one accepted byte, one refused, and one more after the NACK
    transfer(0xa0, [(0xfe, True), (0x10, True), (0x99, False), (0x88, True)])
    transfer(0xa0, [(0x27, False)])            # refused pointer: it stays at 0xff
    transfer(0xa1, [(0x20, True), (0x30, False), (0x77, True)])   # 0x77 follows the read's NACK
    transfer(0xa1, [(0x40, False)])            # the NACKed last byte of a read counts
    assert la.i2c_register_image(events) == {0x50: {0xfe: 0x10, 0xff: 0x20, 0: 0x30, 1: 0x40}}
    assert la.i2c_transactions(events)[0]["data"] == [0xfe, 0x10, 0x99, 0x88]
    # a write whose only data byte is refused teaches nothing, and neither does the read after it
    events.clear()
    transfer(0xa0, [(0x10, False), (0xba, True)])
    transfer(0xa1, [(0x55, False)])
    assert la.i2c_register_image(events) == {0x50: {}}


def test_la_command_line(tmp_path, capsys):
    """python -m pe.la on a logged capture: transcript and a VCD."""
    mh = chip()
    _, words = run_master(mh, OPS[:1], eeprom=i2cbus.Eeprom(SDA, SCL, 0x50, ROM))
    f = tmp_path / "words.txt"
    f.write_text("".join(f"{w:08x}\n" for w in words))
    la.main([str(f), "--mask", "3", "--vcd", str(tmp_path / "bus.vcd"), "--i2c", "SDA=0,SCL=1"])
    out = capsys.readouterr().out.splitlines()
    assert out[0].startswith(f"{len(words)} states") and out[1:] == TRANSCRIPT[:2]
    vcd = (tmp_path / "bus.vcd").read_text()
    assert "$var wire 1 ! SDA $end" in vcd and "$var wire 1 \" SCL $end" in vcd
    assert vcd.count("\n#") >= len(words)


def test_device_ignores_other_addresses_and_back_pressure():
    """The clone alone on the bus: other addresses NACK; a host that answers
    late only stretches SCL; a write-only transfer stores the bytes."""
    mh = chip()
    dev = i2cdev.Device(0x2A, mem={0: 0x11, 1: 0x22})
    mh.apply(dev.setup_writes(1, asm.assemble((FW / "i2c_device.pasm").read_text(), {"SDA": SDA, "SCL": SCL}), SDA, SCL))
    mh.start(2)
    slow = []                                      # events held back for 3000 clocks
    ops = [("r", 0x2A, 2), ("w", 0x2B, [1]), ("w", 0x2A, [5, 0x55, 0x66]), ("wr", 0x2A, [5], 2)]
    m = i2cbus.Master(mh.bus_uio, SDA, SCL, HALF)
    gen, wait, held = m.run(ops), 0, 0
    for _ in range(400000):
        if wait == 0:
            try:
                wait = next(gen)
            except StopIteration:
                break
        wait -= 1
        mh.ext_oe, mh.uio = m.low, 0
        mh.step()
        evs = mh.pop_all(1)
        slow += evs
        held = held + 1 if slow else 0
        if held >= 3000:                           # the host gets round to it
            for ev in slow:
                for b in dev.handle(ev):
                    mh.push(1, b)
            slow.clear()
    else:
        raise AssertionError("master did not finish")
    assert m.results == [[0x11, 0x22], None, [True] * 4, [0x55, 0x66]]
    assert m.stretched >= 3 * 3000                 # each read byte waited for the host
    assert dev.log == [("R", [0x11, 0x22]), ("W", [5, 0x55, 0x66]), ("W", [5]), ("R", [0x55, 0x66])]


def test_device_mid_byte_stop_and_repeated_start_recovery():
    """firmware/i2c_device.pasm recovers cleanly from a mid-byte STOP or repeated
    START after bits 1..7 of either an address byte or a write data byte."""
    import sys
    sys.path.insert(0, str(FW.parent / "docs/i2c-autonomous"))
    from recovery import interrupted_read

    mh = chip()
    addr, ptr, val = 0x52, 0x12, 0x71
    dev = i2cdev.Device(addr, mem={ptr: val})
    mh.apply(dev.setup_writes(1, asm.assemble((FW / "i2c_device.pasm").read_text(), {"SDA": SDA, "SCL": SCL}), SDA, SCL))
    mh.start(2)
    mh.step(30)
    m = i2cbus.Master(mh.bus_uio, SDA, SCL, HALF)

    cases = 0
    for field in ("address", "pointer"):
        for ending in ("repeated START", "STOP"):
            for bits in range(1, 8):
                gen = interrupted_read(m, addr, ptr, field, bits, ending)
                wait = 0
                got = None
                for _ in range(100000):
                    if wait == 0:
                        try:
                            wait = next(gen)
                        except StopIteration as done:
                            got = done.value
                            break
                    wait -= 1
                    mh.ext_oe, mh.uio = m.low, 0
                    mh.step()
                    for ev in mh.pop_all(1):
                        for b in dev.handle(ev):
                            mh.push(1, b)
                assert got == [val], (field, ending, bits, got)
                cases += 1
    assert cases == 28


def test_device_response_times():
    """How fast the clone answers, from the SCL fall on the bus (no host bus
    traffic during the transfer: the read bytes are queued beforehand)."""
    mh = chip()
    dev = i2cdev.Device(0x2A)
    mh.apply(dev.setup_writes(1, asm.assemble((FW / "i2c_device.pasm").read_text(), {"SDA": SDA, "SCL": SCL}), SDA, SCL))
    mh.push(1, 0x5A)
    mh.push(1, 0xA5)
    mh.start(2)
    m = i2cbus.Master(mh.bus_uio, SDA, SCL, HALF)
    gen, wait = m.run([("w", 0x2A, [0x00]), ("r", 0x2A, 2)]), 0
    fall, prev_bus, prev_oe, sda_lat, scl_lat, stretch = 0, 3, 0, [], [], []
    while True:
        if wait == 0:
            try:
                wait = next(gen)
            except StopIteration:
                break
        wait -= 1
        mh.ext_oe, mh.uio = m.low, 0
        mh.step()
        bus, oe = mh.bus_uio(), mh.chip.outputs()[2]     # OD pins: oe = pulling low
        if prev_bus & 2 and not bus & 2 and not oe & 2:
            fall = mh.chip.cycle
        if (oe ^ prev_oe) & 1:
            sda_lat.append(mh.chip.cycle - fall)
        if oe & 2 and not prev_oe & 2:
            scl_lat.append(mh.chip.cycle - fall)
            t0 = mh.chip.cycle
        if prev_oe & 2 and not oe & 2:
            stretch.append(mh.chip.cycle - t0)
        prev_bus, prev_oe = bus, oe
    assert m.results == [[True, True], [0x5A, 0xA5]]
    assert [ev for ev in mh.pop_all(1)] == [0x154, 0x200, 0x400, 0x155, 0x300, 0x300, 0x500, 0x400]
    print(f"\nSDA changes {min(sda_lat)}..{max(sda_lat)} clocks after an SCL fall; "
          f"stretch starts {max(scl_lat)} clocks after it and lasts {min(stretch)} clocks")
    assert max(sda_lat) <= 10 and max(scl_lat) <= 4 and min(stretch) == 22


def la_core(mask):
    mh = ModelHost()
    mh.apply(host.load_program(0, asm.assemble((FW / "la_capture.pasm").read_text(), {"MASK": mask}),
                               in_pins=0, clkdiv=1 << 8))
    mh.ext_oe, mh.uio = 0xFF, 0
    return mh


def test_capture_timestamps():
    """Random edges on 4 channels (and noise on 4 unmasked ones), spaced >= 7
    ticks: every record's time is the edge's time plus the same constant (the
    synchroniser), i.e. timestamps to the tick; an idle stretch longer than a
    counter round is bridged by an idle record."""
    rng = random.Random(3)
    mh = la_core(0x0F)
    t, sched = 100, []
    for i in range(160):
        t += rng.randint(7, 400) if i != 60 else 400000      # one gap > 65536 ticks
        sched.append((t, rng.randint(1, 15) | (rng.getrandbits(4) << 4)))  # 1-4 channels + noise
    mh.start(1)
    t0, words, state, got = mh.chip.cycle, [], 0, []
    for when, flip in sched:
        while mh.chip.cycle - t0 < when:
            mh.step()
            words += mh.chip.cores[0].rxf          # take records without bus cycles (exact time)
            mh.chip.cores[0].rxf.clear()
        state ^= flip
        mh.uio = state
        got.append(state & 0x0F)
    mh.step(100)
    words += mh.chip.cores[0].rxf
    cap = la.decode_records(words, 0x0F)
    assert cap.exact and not cap.pulses
    assert [s for _, s in cap.edges[1:]] == got
    assert len(cap.idles) == 400000 // 65536
    lag = {ct - et for (ct, _), (et, _) in zip(cap.edges[1:], sched)}   # capture time - edge time
    assert len(lag) == 1, sorted(lag)
    print(f"\n{len(got)} edges >= 7 ticks apart: capture time - edge time = {lag.pop()} ticks for every one")


def test_capture_close_edges():
    """Edges on two channels d = 1..6 ticks apart (inside the 7-tick loop):
    neither is lost; the second is timestamped at most 1 tick early (folded
    into the first's record) or 5 ticks late. A square wave on one channel
    with an edge every 7 ticks is captured exactly; faster, pulses go missing."""
    for d in range(1, 7):
        mh = la_core(0x03)
        mh.start(1)
        mh.step(30)
        t0, words, want = mh.chip.cycle, [], []
        for rep in range(10):
            for ch in (0, 1):                          # ch0 changes, then ch1 d ticks later
                want.append((mh.chip.cycle - t0, mh.uio ^ (1 << ch)))
                mh.uio ^= 1 << ch
                for _ in range(d if ch == 0 else 40):
                    mh.step()
                    words += mh.chip.cores[0].rxf
                    mh.chip.cores[0].rxf.clear()
        cap = la.decode_records(words, 0x03)
        got = cap.edges[1:]
        assert cap.exact and got[-1][1] == want[-1][1]
        assert [s for _, s in got if s in (0, 3)] == [s for _, s in want if s in (0, 3)]   # no pair lost
        lag = got[0][0] - want[0][0]
        firsts = [t for t, s in got if s in (1, 2)]
        seconds = [t for t, s in got if s in (0, 3)]
        assert all(t - w - lag in range(-1, 6) for t, (w, _) in zip(seconds, want[1::2])), (d, cap.edges)
        assert len(firsts) + len(seconds) <= 20
    for spacing, exact in ((7, True), (6, False)):
        mh = la_core(0x01)
        mh.start(1)
        mh.step(30)
        words = []
        for i in range(40):
            mh.uio ^= 1
            for _ in range(spacing):
                mh.step()
                words += mh.chip.cores[0].rxf
                mh.chip.cores[0].rxf.clear()
        mh.step(60)
        words += mh.chip.cores[0].rxf
        cap = la.decode_records(words, 0x01)
        assert (len(cap.edges) == 41) == exact, (spacing, len(cap.edges))


def test_capture_gap_when_host_stops_draining():
    """RXF full: the core waits, and a gap word marks it."""
    mh = la_core(1)
    mh.start(1)
    for i in range(20):                            # 20 edges, nobody draining
        mh.step(50)
        mh.uio ^= 1
    mh.step(50)
    words = mh.pop_all(0)
    mh.step(100)
    words += mh.pop_all(0)
    assert words[0] >> 24 == la.M_FIRST and sum(w >> 24 == la.M_GAP for w in words) == 1
    mh.uio ^= 1
    mh.step(100)
    words += mh.pop_all(0)
    cap = la.decode_records(words, 1)
    assert not cap.exact and len(cap.gaps) == 1
    assert cap.edges[-1][1] == mh.uio & 1


def test_no_i2c_transfer_across_a_fifo_gap():
    def capture(delay):
        mh = la_core(CHANNELS)
        mh.uio = 3
        mh.step(10)
        mh.start(1)
        mh.step(40)
        words = []

        def drive(state, drain=True):
            mh.uio = state
            mh.step(20)
            if drain:
                words.extend(mh.pop_all(0))

        drive(2, False)  # START
        drive(0, False)
        for i, bit in enumerate("101000000101010100"):  # 0x50 write, ACK, AA, ACK
            for state in (int(bit), int(bit) | 2, int(bit)):
                drive(state, i >= delay)
        drive(0)
        drive(2)
        drive(3)  # STOP
        return la.decode_records(words, CHANNELS)

    assert la.i2c_summary(la.i2c_events(capture(0), SDA, SCL)) == ["write to 0x50: AA"]
    cap = capture(4)
    assert cap.gaps and not cap.exact
    # The missing clock used to turn the write into a read at 0x40.
    with pytest.raises(ValueError, match="gap"):
        la.i2c_events(cap, SDA, SCL)


def test_no_i2c_transfer_from_an_unresolved_pulse(tmp_path, capsys):
    words = [0xF0030000, 0xFF03FFFE]
    cap = la.decode_records(words, CHANNELS)
    assert cap.pulses and cap.exact
    with pytest.raises(ValueError, match="pulse"):
        la.i2c_events(cap, SDA, SCL)
    path = tmp_path / "words.txt"
    path.write_text("f0030000 ff03fffe")
    with pytest.raises(SystemExit) as exc:
        la.main([str(path), "--mask", "3", "--i2c", "SDA=0,SCL=1"])
    assert exc.value.code == 2 and "pulse" in capsys.readouterr().err


def test_capture_mask_and_word_format():
    for mask in (0, 256, -1, True):
        with pytest.raises(ValueError, match="MASK"):
            la.decode_records([], mask)
    for bad in (-1, 0x1F0030000, False, 1.0, 0xFC000001):
        with pytest.raises(ValueError, match="FIFO word|gap marker"):
            la.decode_records([0xF0030000, bad])
    # A first record has all eight inputs, but the WAIT timed only 1 and 3.
    cap = la.decode_records([0, 0xF0FF5678, 0], 0x0A)
    assert cap.edges == [(0, 0x0A)] and la.i2c_events(cap, 1, 3) == []
    for sda, scl in ((1, 1), (1, 2), (8, 1), (-1, 1)):
        with pytest.raises(ValueError, match="channel"):
            la.i2c_events(cap, sda, scl)
    for render in (lambda: la.channel_edges(cap, 2), lambda: la.to_vcd(cap, {0: "SDA"})):
        with pytest.raises(ValueError, match="mask"):
            render()
    for tick in (0, -1, float("inf"), float("nan")):
        with pytest.raises(ValueError, match="tick"):
            la.to_vcd(cap, {1: "SDA"}, tick)


def test_uncertainty_survives_vcd_export(tmp_path, capsys):
    # A pulse at tick 8, then a gap at 15. The next sample can share
    # tick 15 because the missing time is unknown. End on another gap.
    path, out = tmp_path / "words.txt", tmp_path / "trace.vcd"
    path.write_text("F0030000 FF03FFFE FC000000 FF02FFFF FC000000")
    with pytest.raises(SystemExit) as exc:
        la.main([str(path), "--mask", "3", "--vcd", str(out), "--i2c", "SDA=0,SCL=1"])
    assert exc.value.code == 2 and "gap" in capsys.readouterr().err
    lines = out.read_text().splitlines()
    assert "$var wire 1 g gap_seen $end" in lines
    assert "$var wire 1 p unresolved_pulse_seen $end" in lines
    assert "0g" in lines and "0p" in lines
    assert [lines[i-1] for i, line in enumerate(lines) if line == "1g"] == ["#300", "#440"]
    assert [lines[i-1] for i, line in enumerate(lines) if line == "1p"] == ["#160"]
    assert lines[-1] == "#440" and "0!" in lines
    assert len([line for line in lines if line.startswith("$comment gap")]) == 2
    assert not any(line.startswith("$comment") for line in lines[lines.index("#0"):])


def test_sigrok_preserves_the_full_vcd_interval_after_a_gap(tmp_path):
    import subprocess
    from pe import sigrok

    if sigrok.cli() is None:
        pytest.skip(sigrok.INSTALL_HINT)
    words = [0xF0030000, 0xFF03FFFE, 0xFC000000, 0xFF02FFFF, 0xFC000000]
    path = tmp_path / "interval.vcd"
    path.write_text(la.to_vcd(la.decode_records(words, 3), {0: "SDA", 1: "SCL"}, 20))
    cmd = [sigrok.cli(), "-i", str(path), "-I", "vcd", "-O", "csv"]
    output = subprocess.run(cmd, capture_output=True, check=True, text=True, timeout=30)
    samples = [v for v in output.stdout.splitlines() if v.startswith(("0,", "1,"))]
    assert samples == ["1,1,0,0"] * 160 + ["1,1,0,1"] * 140 + ["0,1,1,1"] * 140


@pytest.mark.parametrize("option", ["SDA=0,SDA=1", "SDA=1", "SDA=0,SCL=0", "SDA=0,SCL=8"])
def test_cli_requires_two_valid_channels(tmp_path, capsys, option):
    path = tmp_path / "capture.txt"
    path.write_text("f0030000")
    with pytest.raises(SystemExit) as exc:
        la.main([str(path), "--mask", "3", "--i2c", option])
    assert exc.value.code == 2 and "error" in capsys.readouterr().err
