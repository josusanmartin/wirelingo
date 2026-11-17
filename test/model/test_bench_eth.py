"""10BASE-T with a laptop: bench_eth.py's steps on the cycle model at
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
import bench_run as br  # noqa: E402
import eth_laptop  # noqa: E402
from pe import isa, sim  # noqa: E402

STEP = {s.name: s for s in bench_eth.STEPS}


def run(tmp_path, name, **params):
    """One step through bench_run.run_step on the model rig; (status, saved record, rig)."""
    rig = bench_eth.EthModelRig()
    assert rig.mh.read(sim.A_ID) == sim.id_value(3, 3)               # the 3-core chip
    save = tmp_path / f"{name}.json"
    out = []
    status = br.run_step(STEP[name], bench_eth, make_rig=lambda: rig, guard=lambda: "protoemu3c12ma",
                         params=dict({k: d for k, _, d, _ in bench_eth.PARAMS}, **params), save=str(save),
                         out=out.append, model=True, lock=str(tmp_path / "lock"), state_path=str(tmp_path / "st"))
    return status, json.loads(save.read_text()), rig, out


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

def test_eth_tx_on_the_model_sends_frames_a_nic_accepts(tmp_path):
    """eth10_tx_fcs as the step loads and feeds it: link pulses, then frames whose FCS
    the chip computed; the Wire's decoder takes each with a good FCS (as a NIC would)."""
    status, rec, rig, out = run(tmp_path, "eth-tx", frames=3)
    assert status == br.EXIT_OK and rec["pass"], out
    got = rig.wire.frames()
    assert got == [bench_eth.tx_frame(n) + struct.pack("<I", binascii.crc32(bench_eth.tx_frame(n))) for n in range(3)]
    assert rec["result"]["decoded"] == 3 and rec["result"]["clkdiv"] == 320
    h = rig.spim.history                                                           # enabled, then all off
    assert h[0] == {0: bench_eth.UO0, 1: bench_eth.UO1} and len(h) >= 2 and all(m == {} for m in h[1:])
    assert rig.wire.both_high == 0 and rig.wire.pulse_bursts()                       # link pulses first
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


def test_eth_rx_on_the_model_keeps_the_laptops_frames(tmp_path):
    status, rec, rig, out = run(tmp_path, "eth-rx", rounds=2, start_wait=1)
    res = rec["result"]
    assert status == br.EXIT_OK and res["good"] >= 10 and res["other"] == 0, out
    h = rig.spim.history
    assert h[0] == {0: bench_eth.UO0, 1: bench_eth.UO1, 3: bench_eth.UI0} and len(h) >= 2 and all(m == {} for m in h[1:])
    got = [bytes.fromhex(f["hex"]) for f in res["frames"]]
    assert all(g in [s + eth_laptop.fcs(s) for s in rig.sent] for g in got)
    # the laptop's side: its own capture of what it sent, compared with the chip's record as saved
    pcap = tmp_path / "sent.pcap"
    eth_laptop.write_pcap(pcap, struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1),
                          [(i * 0.001, s) for i, s in enumerate(rig.sent)])
    assert eth_laptop.main(["compare", str(tmp_path / "eth-rx.json"), str(pcap)]) == 0


def test_eth_rx_bursts_read_faster_than_a_word_fills():
    assert bench_eth.burst_div(50e6) == 10            # 8 SCK x 10 = 80 clocks (1.6 us) a read
    assert 8 * bench_eth.burst_div(50e6) < 24 * 5     # a 24-bit word fills in 120 clocks at 5 a bit


def test_eth_rx_refuses_other_clocks():
    ctx = types.SimpleNamespace(rig=types.SimpleNamespace(f_clk=48e6, sleep=None), params={})
    with pytest.raises(RuntimeError, match="50 MHz"):
        bench_eth.act_eth_rx(ctx)


# ---------------------------------------------------------------- the runner's rules for these steps

@pytest.mark.parametrize("app", ["protoemu3c", "protoemu3c48", "protoemu", "protoemu40"])
def test_only_the_12_ma_app_runs_them(tmp_path, app):
    for name in ("eth-tx", "eth-rx"):
        with pytest.raises(br.Refused, match="needs protoemu3c12ma"):
            br.run_step(STEP[name], bench_eth, make_rig=lambda: pytest.fail("mapped"), guard=lambda: app,
                        confirm=STEP[name].typed(), lock=str(tmp_path / "lock"), state_path=str(tmp_path / "st"),
                        out=lambda *a: None, model=True)


def test_no_phrase_enables_nothing_and_rx_needs_tx(tmp_path):
    (tmp_path / "proc").mkdir()
    kw = dict(make_rig=lambda: pytest.fail("mapped"), guard=lambda: pytest.fail("guard before the phrase"),
              lock=str(tmp_path / "lock"), state_path=str(tmp_path / "st"), out=lambda *a: None,
              proc=str(tmp_path / "proc"))
    with pytest.raises(br.Refused, match="not confirmed"):
        br.run_step(STEP["eth-tx"], bench_eth, confirm="wired eth-tx", **kw)      # the PoE words are part of it
    with pytest.raises(br.Refused, match="needs eth-tx PASSed first"):
        br.run_step(STEP["eth-rx"], bench_eth, confirm=STEP["eth-rx"].typed(), **kw)


def test_the_steps_pins_and_texts():
    assert STEP["eth-tx"].pins == {0: {bench_eth.UO0}, 1: {bench_eth.UO1}}
    assert STEP["eth-rx"].pins == {0: {bench_eth.UO0}, 1: {bench_eth.UO1}, 3: {bench_eth.UI0}}
    assert STEP["eth-tx"].typed() == "not poe wired eth-tx" and "pin risk accepted" in STEP["eth-rx"].typed()
    for s in bench_eth.STEPS:
        assert s.apps == ("protoemu3c12ma",) and any("PoE" in x for x in s.off)
        assert any("centre tap" in a and b.startswith("unconnected") for a, b in s.wires)


def test_main_model_runs_and_refuses_48_mhz(tmp_path, capsys):
    st = str(tmp_path / "st.json")
    assert bench_eth.main(["--state", st, "run", "eth-tx", "--model", "--frames", "2"]) == 0
    assert "the Wire decoded 2 frames" in capsys.readouterr().out
    assert bench_eth.main(["--state", st, "run", "eth-tx", "--model", "--mhz", "48"]) == br.EXIT_REFUSED


# ---------------------------------------------------------------- eth_laptop.py

def test_laptop_frames_never_hold_a_zero_receive_word():
    for n in range(300):
        body = eth_laptop.rx_frame(n)
        assert len(body) == 62 and eth_laptop.parse_rx_seq(body) == n
        assert not eth_laptop.zero_word(body + eth_laptop.fcs(body))
        assert body[6:12] == eth_laptop.LAPTOP_MAC and body[6] & 2 and not body[6] & 1     # local, unicast
    assert len(body + eth_laptop.fcs(body)) * 8 % 24 == 0                                  # whole words


V6_DEFAULT = "00000000000000000000000000000000 00 00000000000000000000000000000000 00 fe800000000000000000000000000001 00000400 00000001 00000000 00000003 {}\n"
V6_ZERO_96 = "00000000000000000000000000000000 60 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001 {}\n"
V6_LINKLOCAL = "fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001 {}\n"


def net_tree(tmp_path, iface="enx0", carrier="1", speed="10", wireless=False, v6_default=None):
    d = tmp_path / "net" / iface
    (d / "statistics").mkdir(parents=True)
    (d / "carrier").write_text(carrier + "\n")
    if speed is not None:
        (d / "speed").write_text(speed + "\n")
    if wireless:
        (d / "wireless").mkdir()
    route = tmp_path / "route"
    route.write_text("Iface\tDestination\tGateway\nwlp0\t00000000\t0101A8C0\n")
    route6 = tmp_path / "ipv6_route"
    # on the interface itself: its link-local /64 and a zero destination that is not /0 (::/96,
    # as a 6to4/SIT-style table can hold): neither is a default route
    route6.write_text(V6_LINKLOCAL.format(iface) + V6_ZERO_96.format(iface) + V6_DEFAULT.format("wlp0")
                      + (V6_DEFAULT.format(v6_default) if v6_default else ""))
    return str(tmp_path / "net"), str(route), str(route6)


@pytest.mark.parametrize("kw,ipv4,ipv6,why", [
    (dict(), False, False, None),
    (dict(carrier="0"), False, False, "no carrier"),
    (dict(speed="100"), False, False, "speed 100, not 10"),
    (dict(speed="1000"), False, False, "not 10"),
    (dict(speed=None), False, False, "speed None, not 10"),               # no speed file: refused
    (dict(wireless=True), False, False, "wireless"),
    (dict(), True, False, "IPv4 address"),
    (dict(), False, True, "global IPv6 address"),
    (dict(iface="wlp0"), False, False, "IPv4 default route"),
    (dict(v6_default="enx0"), False, False, "IPv6 default route"),       # an IPv6-only network
])
def test_send_refuses_anything_but_the_isolated_cable(tmp_path, kw, ipv4, ipv6, why):
    net, route, route6 = net_tree(tmp_path, **kw)
    iface = kw.get("iface", "enx0")
    got = eth_laptop.refuse_iface(iface, net=net, route=route, route6=route6, has_ipv4=lambda i: ipv4,
                                  has_ipv6=lambda i: ipv6)
    assert (got is None) if why is None else (why in got), got
    assert "no interface" in eth_laptop.refuse_iface("nope", net=net, route=route, route6=route6,
                                                     has_ipv4=lambda i: False, has_ipv6=lambda i: False)


def test_send_fails_closed_when_it_cant_tell(tmp_path):
    """Verifier 112 M22/M23: an unreadable route table, or `ip` missing, failing or
    slow, refuses, as if the interface were on a network."""
    net, route, route6 = net_tree(tmp_path)
    ok = dict(net=net, route=route, route6=route6, has_ipv4=lambda i: False, has_ipv6=lambda i: False)
    assert eth_laptop.refuse_iface("enx0", **ok) is None
    gone = str(tmp_path / "missing")
    assert "IPv4 default route (or the table can't be read)" in eth_laptop.refuse_iface("enx0", **dict(ok, route=gone))
    assert "IPv6 default route (or the table can't be read)" in eth_laptop.refuse_iface("enx0", **dict(ok, route6=gone))
    assert eth_laptop.default_route_on("enx0", gone) and eth_laptop.default_route6_on("enx0", gone)

    def raising(exc):
        def run(*a, **k):
            raise exc
        return run
    failed = lambda *a, **k: types.SimpleNamespace(returncode=1, stdout="", stderr="Device not found")   # noqa: E731
    for run in (raising(FileNotFoundError("ip")), raising(eth_laptop.subprocess.TimeoutExpired("ip", 10)), failed):
        for fam, scope in (("4", None), ("6", "global")):
            assert eth_laptop.addr_on("enx0", fam, scope, run=run) is True
    seen = []

    def ip(cmd, **k):
        seen.append(cmd)
        out = {"4": "", "6": "2: enx0    inet6 2001:db8::5/64 scope global dynamic"}[cmd[1][1]]
        return types.SimpleNamespace(returncode=0, stdout=out, stderr="")
    assert eth_laptop.addr_on("enx0", "4", run=ip) is False and eth_laptop.addr_on("enx0", "6", "global", run=ip)
    assert seen[1][-2:] == ["scope", "global"] and "inet6" not in seen[0]


def test_the_ipv6_address_check_is_global_scope_only():
    """112b M36: every interface with IPv6 up has a link-local fe80:: address; only a
    global one means a network. ip lists the link-local one unless asked for scope global."""
    def ip(cmd, **k):
        glob = cmd[-2:] == ["scope", "global"]
        out = "" if glob else "2: enx0    inet6 fe80::1/64 scope link \\       valid_lft forever"
        return types.SimpleNamespace(returncode=0, stdout=out, stderr="")
    assert eth_laptop.ipv6_global_on("enx0", run=ip) is False
    assert eth_laptop.addr_on("enx0", "6", run=ip) is True                    # without the scope it would refuse


def test_only_a_zero_length_prefix_is_a_default_route(tmp_path):
    """112b M35: ::/0 on the interface refuses; ::/96 (zero destination, prefix 0x60) does not."""
    r6 = tmp_path / "r6"
    r6.write_text(V6_ZERO_96.format("enx0") + V6_LINKLOCAL.format("enx0"))
    assert eth_laptop.default_route6_on("enx0", str(r6)) is False
    r6.write_text(V6_ZERO_96.format("enx0") + V6_DEFAULT.format("enx0"))
    assert eth_laptop.default_route6_on("enx0", str(r6)) is True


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
    extra = eth_laptop.rx_frame(99)                         # sent outside the capture: counted apart
    rx.write_text(json.dumps({"frames": [{"hex": g.hex(), "fcs_good": True} for g in got + [extra + eth_laptop.fcs(extra)]]}))
    assert eth_laptop.main(["compare", str(rx), pcap]) == 0
    for i in (20, 40):                                      # in the tag (not send's layout); in the fill
        bad = list(got)
        bad[3] = bad[3][:i] + b"X" + bad[3][i + 1:]
        rx.write_text(json.dumps({"result": {"frames": [{"hex": g.hex(), "fcs_good": True} for g in bad]}}))
        assert eth_laptop.main(["compare", str(rx), pcap]) == 1


def test_recipe_runs_nothing_and_filters_on_our_macs(capsys):
    assert eth_laptop.main(["recipe", "--iface", "enx0"]) == 0
    out = capsys.readouterr().out
    assert "nmcli device set enx0 managed no" in out and "ether host 02:57:4c:00:00:02" in out
    assert "ether host 02:57:4c:00:00:01" in out and "ether proto 0x88b5" in out
