"""10BASE-T with a laptop (bench plan G6): bench_eth.py's steps on the cycle model at
50 MHz with pe.ethsim.Wire as the laptop's port (it decodes TD and checks each
FCS; it sends frames on ui0 at a random phase), and eth_laptop.py, the laptop's
standard-library side. Model evidence only: no board, no laptop."""
import ast
import binascii
import json
import pathlib
import struct
import sys
import types

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
sys.path.insert(0, str(HOST))
import bench_eth  # noqa: E402
import eth_laptop  # noqa: E402
import postfreeze_demo as pfd  # noqa: E402
from pe import ethsim, isa, sim  # noqa: E402


class FakeSpim:
    def __init__(self):
        self.calls = []

    def pmod(self, mapping):
        self.calls.append(dict(mapping))

    def pmod_in(self):
        return 0


def ctx(rig):
    return types.SimpleNamespace(rig=rig, spim=FakeSpim(), say=lambda *a: None, ask=lambda *a: "", app="protoemu3c12ma")


def model_rig():
    """pfd.ModelRig at 50 MHz on a 3-core model (the KV260 builds'), Wire on uo0/uo1 and ui0."""
    from pe.modelhost import ModelHost
    rig = pfd.ModelRig(50e6)
    real = ModelHost.__init__.__defaults__
    try:
        ModelHost.__init__.__defaults__ = (256, 8, 3, 3)
        rig.model_clock(50e6)
    finally:
        ModelHost.__init__.__defaults__ = real
    assert rig.mh.read(sim.A_ID) == sim.id_value(3, 3)
    return rig, ethsim.Wire(rig.mh, 50e6, td_pin=8)


# ---------------------------------------------------------------- constants shared with the laptop's file

def test_the_two_sides_agree():
    assert bench_eth.TX_CRC == isa.crcctrl(0x04C11DB7, 32, out_tap=1)
    assert bench_eth.RX_CRC == isa.crcctrl(0x04C11DB7, 32, in_tap=1)
    assert bytes.fromhex(bench_eth.CHIP_MAC.replace(":", "")) == eth_laptop.CHIP_MAC
    assert bench_eth.TX_TAG == eth_laptop.TX_TAG and bench_eth.ETHERTYPE == eth_laptop.ETHERTYPE
    for n in (0, 7, 599, 12345):
        fr = bench_eth.tx_frame(n)
        assert len(fr) == 60 and fr[14:] == eth_laptop.tx_payload(n)
        assert eth_laptop.chip_frame_check(fr + struct.pack("<I", binascii.crc32(fr))) == (n % 10000, "ok", "good")
        assert eth_laptop.chip_frame_check(fr) == (n % 10000, "ok", "absent")
    assert "0x00AF1DB7" in (ROOT / "firmware/eth10_tx_fcs.pasm").read_text()
    assert "0x009F1DB7" in (ROOT / "firmware/eth10_rx_fcs.pasm").read_text()
    assert bench_eth.APPS == ("protoemu3c12ma",)
    import fabric_guard
    assert fabric_guard.APP_DRIVE["protoemu3c12ma"] == 12 and fabric_guard.APP_BUILD["protoemu3c12ma"] == (3, 24)


def test_eth_laptop_is_standard_library_only():
    tree = ast.parse((HOST / "eth_laptop.py").read_text())
    mods = {a.name.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
    mods |= {n.module.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
    assert mods <= set(sys.stdlib_module_names), mods - set(sys.stdlib_module_names)


# ---------------------------------------------------------------- transmit

def test_eth_tx_on_the_model_sends_frames_a_nic_accepts():
    """eth10_tx_fcs as the step loads and feeds it: link pulses, then frames whose FCS
    the chip computed; the Wire's decoder takes each with a good FCS (as a NIC would)."""
    rig, wire = model_rig()
    c = ctx(rig)
    out = bench_eth.act_eth_tx(c, frames=3, seconds=0, sleep=lambda s: rig.wait(2e-5))
    rig.wait(2e-4)
    got = wire.frames()
    assert got == [bench_eth.tx_frame(n) + struct.pack("<I", binascii.crc32(bench_eth.tx_frame(n))) for n in range(3)]
    assert out == {"frames": 3} and c.spim.calls == [{0: bench_eth.UO0, 1: bench_eth.UO1}]
    assert wire.both_high == 0 and wire.pulse_bursts()                  # link pulses before the first frame
    assert all(eth_laptop.chip_frame_check(f)[1:] == ("ok", "good") for f in got)


def test_tx_divider_and_frame_limit():
    assert bench_eth.tx_divider(50e6) == 320 and bench_eth.tx_divider(40e6) == 256
    with pytest.raises(RuntimeError, match="40 or 50 MHz"):
        bench_eth.tx_divider(48e6)
    with pytest.raises(RuntimeError, match="streaming"):
        bench_eth.tx_send(None, None, 0, bytes(65))


# ---------------------------------------------------------------- receive

def records_words(frame, good=True):
    """The words eth10_rx_fcs pushes for a frame: 24 line bits a word in [31:8], a
    final partial word's bits at the top, then the trailer."""
    bits = [(b >> i) & 1 for b in frame for i in range(8)]
    words = []
    full, rem = divmod(len(bits), 24)
    for k in range(full):
        words.append(sum(bit << (8 + i) for i, bit in enumerate(bits[24 * k:24 * k + 24])))
    if rem:
        words.append(sum(bit << (32 - rem + i) for i, bit in enumerate(bits[24 * full:])))
    return words + [(len(bits) << 16) | 0x80 | int(good)]


def test_rx_records_decode_drop_empties_and_flag_cut_records():
    a = eth_laptop.rx_frame(3)
    a += eth_laptop.fcs(a)
    b = bytes(range(1, 61)) + b"\x05"                       # 61 bytes: a partial last word
    words = [0, 0] + records_words(a) + [0] * 5 + records_words(b, good=False)
    assert bench_eth.rx_records(words) == [(a, True, 8 * len(a)), (b, False, 8 * len(b))]
    cut = records_words(a)[3:]                              # the burst began mid-frame
    assert bench_eth.rx_records(cut) == [(None, False, 8 * len(a))]
    assert bench_eth.laptop_frame(a) and not bench_eth.laptop_frame(b)
    assert not bench_eth.laptop_frame(a[:-1] + bytes([a[-1] ^ 1]))


class BurstRig:
    """Queues `per_burst` laptop frames on the Wire before each burst, and reads a
    quarter of the step's burst (the same cadence; a shorter model run)."""

    def __init__(self, rig, wire, per_burst=6):
        self.rig, self.wire, self.per_burst, self.seq = rig, wire, per_burst, 0
        self.sent = []

    def burst(self, core, n, div, quad):
        assert (core, n, div, quad) == (0, 4096, bench_eth.burst_div(50e6), True) and div == 10
        for _ in range(self.per_burst):
            body = eth_laptop.rx_frame(self.seq)
            self.sent.append(body)
            self.wire.send(body + eth_laptop.fcs(body))
            self.seq += 1
        return self.rig.burst(core, n // 4, div, quad)

    def __getattr__(self, name):
        return getattr(self.rig, name)


def test_eth_rx_on_the_model_keeps_the_laptops_frames(tmp_path):
    rig, wire = model_rig()
    br = BurstRig(rig, wire)
    c = ctx(br)
    save = tmp_path / "rx.json"
    out = bench_eth.act_eth_rx(c, rounds=2, save=str(save), sleep=lambda s: rig.wait(2e-5))
    assert out["good"] >= 10 and out["other"] == 0, out
    assert c.spim.calls == [{0: bench_eth.UO0, 1: bench_eth.UO1, 3: bench_eth.UI0}]
    data = json.loads(save.read_text())
    got = [bytes.fromhex(f["hex"]) for f in data["frames"]]
    assert all(g in [s + eth_laptop.fcs(s) for s in br.sent] for g in got)
    # the laptop's side: its own capture of what it sent, compared with the chip's
    pcap = tmp_path / "sent.pcap"
    eth_laptop.write_pcap(pcap, struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1),
                          [(i * 0.001, s) for i, s in enumerate(br.sent)])
    assert eth_laptop.main(["compare", str(save), str(pcap)]) == 0


def test_eth_rx_refuses_other_clocks():
    rig = types.SimpleNamespace(f_clk=48e6)
    with pytest.raises(RuntimeError, match="50 MHz"):
        bench_eth.act_eth_rx(ctx(rig), rounds=1)


# ---------------------------------------------------------------- eth_laptop.py

def test_laptop_frames_never_hold_a_zero_receive_word():
    for n in range(300):
        body = eth_laptop.rx_frame(n)
        assert len(body) == 62 and eth_laptop.parse_rx_seq(body) == n
        assert not eth_laptop.zero_word(body + eth_laptop.fcs(body))
        assert body[6:12] == eth_laptop.LAPTOP_MAC and body[6] & 2 and not body[6] & 1     # local, unicast
    assert len(body + eth_laptop.fcs(body)) * 8 % 24 == 0                                  # whole words


def net_tree(tmp_path, iface="enx0", carrier="1", wireless=False):
    d = tmp_path / "net" / iface
    (d / "statistics").mkdir(parents=True)
    (d / "carrier").write_text(carrier + "\n")
    if wireless:
        (d / "wireless").mkdir()
    route = tmp_path / "route"
    route.write_text("Iface\tDestination\tGateway\nwlp0\t00000000\t0101A8C0\n")
    return str(tmp_path / "net"), str(route)


@pytest.mark.parametrize("kw,ipv4,why", [
    (dict(), False, None),
    (dict(carrier="0"), False, "no carrier"),
    (dict(wireless=True), False, "wireless"),
    (dict(), True, "IPv4 address"),
    (dict(iface="wlp0"), False, "default route"),
])
def test_send_refuses_anything_but_the_isolated_cable(tmp_path, kw, ipv4, why):
    net, route = net_tree(tmp_path, **kw)
    iface = kw.get("iface", "enx0")
    got = eth_laptop.refuse_iface(iface, net=net, route=route, has_ipv4=lambda i: ipv4)
    assert (got is None) if why is None else (why in got), got
    assert "no interface" in eth_laptop.refuse_iface("nope", net=net, route=route, has_ipv4=lambda i: False)


def pcap_with(tmp_path, frames, name="c.pcap"):
    p = tmp_path / name
    eth_laptop.write_pcap(p, struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1),
                          [(1.0 + i / 100, f) for i, f in enumerate(frames)])
    return str(p)


def with_fcs(fr):
    return fr + struct.pack("<I", binascii.crc32(fr))


def test_check_counts_sequence_numbers_and_fcs(tmp_path, capsys):
    other = b"\xff" * 6 + bytes.fromhex("0a0b0c0d0e0f") + b"\x08\x00" + bytes(46)
    good = [with_fcs(bench_eth.tx_frame(n)) for n in range(100) if n != 50]
    assert eth_laptop.main(["check", pcap_with(tmp_path, good + [other]), "--expect", "100"]) == 0
    assert "99 seen, missing [50]" in capsys.readouterr().out
    bad = good[:10] + [good[10][:-1] + bytes([good[10][-1] ^ 1])]
    assert eth_laptop.main(["check", pcap_with(tmp_path, bad, "b.pcap"), "--expect", "11"]) == 1
    assert "1 wrong" in capsys.readouterr().out
    few = [bench_eth.tx_frame(n) for n in range(90)]                     # FCS not kept: still counted
    assert eth_laptop.main(["check", pcap_with(tmp_path, few, "f.pcap"), "--expect", "100"]) == 1


def test_filter_keeps_only_the_demo_frames(tmp_path):
    other = b"\xff" * 6 + bytes.fromhex("0a0b0c0d0e0f") + b"\x08\x06" + bytes(46)
    mdns = bytes.fromhex("01005e0000fb") + eth_laptop.LAPTOP_MAC + b"\x08\x00" + bytes(46)   # ours, not 0x88b5
    keep = [bench_eth.tx_frame(1), eth_laptop.rx_frame(2)]
    src = pcap_with(tmp_path, [other, keep[0], mdns, keep[1]])
    out = str(tmp_path / "out.pcap")
    assert eth_laptop.main(["filter", src, out]) == 0
    recs, _ = eth_laptop.read_pcap(out)
    assert [f for _, f in recs] == keep


def test_compare_fails_on_a_different_frame(tmp_path):
    sent = [eth_laptop.rx_frame(n) for n in range(12)]
    pcap = pcap_with(tmp_path, sent)
    got = [s + eth_laptop.fcs(s) for s in sent]
    rx = tmp_path / "rx.json"
    rx.write_text(json.dumps({"frames": [{"hex": g.hex(), "fcs_good": True} for g in got]}))
    assert eth_laptop.main(["compare", str(rx), pcap]) == 0
    got[3] = got[3][:20] + b"X" + got[3][21:]
    rx.write_text(json.dumps({"frames": [{"hex": g.hex(), "fcs_good": True} for g in got]}))
    assert eth_laptop.main(["compare", str(rx), pcap]) == 1


def test_recipe_runs_nothing_and_filters_on_our_macs(capsys):
    assert eth_laptop.main(["recipe", "--iface", "enx0"]) == 0
    out = capsys.readouterr().out
    assert "nmcli device set enx0 managed no" in out and "ether host 02:57:4c:00:00:02" in out
    assert "ether host 02:57:4c:00:00:01" in out and "ether proto 0x88b5" in out
