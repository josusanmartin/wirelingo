"""fpga/kv260/host/bench_collect.py: one evidence folder per bench demo, with the
private data taken out before anything is written. Proved here on the cycle
model and on fakes, never on a board: the three parts steps run on the model
(test_bench_parts' rig and part models) and their own logs and records are
collected; the USB, Ethernet and board-identity sessions are files written here
in the formats the scripts and Linux print. Every private value below is made up
at run time, so none is in this file, and every folder the collector writes is
searched for them and with the repository's own scanners (test_private_hosts,
test_home_paths)."""
import ast
import hashlib
import json
import pathlib
import re
import secrets
import struct
import sys
import types
import zlib

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
sys.path.insert(0, str(HOST))
import bench_collect as bc  # noqa: E402
import bench_eth  # noqa: E402
import eth_laptop  # noqa: E402
import fabric_guard  # noqa: E402
import pmod_state  # noqa: E402
import usb_pc  # noqa: E402
import test_home_paths  # noqa: E402
import test_private_hosts  # noqa: E402
from test_bench_parts import model_run  # noqa: E402

REPORTS = ROOT / "fpga/kv260/reports"
BUILD = {"protoemu3c": "v03-20261117-3c", "protoemu3c48": "v03-20261117-3c48", "protoemu3c12ma": "v03-20261117-3c12ma"}


def made_up():
    """Private values of every class the collector knows, none of them in any file."""
    h = secrets.token_hex(3)
    p = types.SimpleNamespace(host="box" + h, user="usr" + secrets.token_hex(3), kbd=secrets.token_hex(8))
    p.magic = p.host + ".tail" + h + ".ts" + ".net"
    p.mac = ":".join(f"{b:02x}" for b in b"\x3c" + secrets.token_bytes(5))
    p.ip4 = "192.0.2." + str(17 + secrets.randbelow(200))
    p.ip6 = "2001:db8::" + secrets.token_hex(2).lstrip("0")
    p.ip6_full = "2001:db8:0:1:" + ":".join(secrets.token_hex(2).lstrip("0") or "0" for _ in range(4))
    p.home = "/ho" + "me/" + p.user
    p.serial = "SN" + secrets.token_hex(5).upper()
    p.words = [p.host, p.user]                      # what --private (or the defaults) would give
    p.secrets = [p.host, p.user, p.magic, p.mac, p.mac.replace(":", ""), p.mac.replace(":", "-").upper(), p.ip4,
                 p.ip6, p.ip6_full, p.serial, p.kbd]
    return p


def dirty_lines(p):
    """One line per form a private value takes in a session's files: (class, line)."""
    return [
        ("login", f"{p.user}@{p.host}:~/bench$ python3 x.py"), ("name", f"Linux {p.host.upper()} up 3 days"),
        ("name", f"uid=1000({p.user}) gid=1000({p.user})"),
        ("login", "ssh ubuntu@" + "kria.example uptime"), ("host", f"Warning: added '{p.magic}' to known hosts"),
        ("host", "ping printer-2." + "local"), ("host", "tailnet tail" + secrets.token_hex(3)),
        ("mac", f"    link/ether {p.mac} brd ff:ff:ff:ff:ff:ff"), ("mac", f"Permanent address: {p.mac.replace(':', '-').upper()}"),
        ("mac", f"Settings for enx{p.mac.replace(':', '')}:"), ("ipv4", f"    inet {p.ip4}/24 scope global"),
        ("ipv6", f"    inet6 {p.ip6}/64 scope global"), ("ipv6", f"    inet6 fe80::3e52:82ff:fe{secrets.token_hex(1)}:1%eth0 scope link"),
        ("ipv6", f"route to {p.ip6_full}"), ("home", f"saved {p.home}/wl/eeprom.json"),
        ("home", "tar: ho" + f"me/{p.user}/wl/x: file changed"), ("home", "/Us" + f"ers/{p.user}/wl"),
        ("home", "cwd -ho" + f"me-{p.user}-dev-x"), ("home", "/tmp/cla" + "ude-1000/scratch"),
        ("serial", f"  iSerial                 3 {p.serial}"), ("serial", f"usb 3-1: SerialNumber: {p.serial}"),
        ("serial", f"Serial Number: {p.serial}"),
    ]


PUBLIC = """from 02:57:4c:00:00:02 to ff:ff:ff:ff:ff:ff and from 02:57:4c:00:00:01
default route ::/0 on 0.0.0.0, loopback ::1 and 127.0.0.1
[eeprom] app protoemu3c, clk_div 24, clock 49.9981 MHz (RTL revision 1ea5cb7eda89)
board_smoke.py 2026-11-17 19:52:21 UTC; kernel 6.8.0-49-generic; bcdUSB 1.10; 199.9 Mbit/s
bus-info: 0000:00:1f.6; usb-0000:00:14.0-2; usb 1-1.4: new full-speed USB device number 7 using xhci_hcd
usb 3-2: New USB device strings: Mfr=1, Product=2, SerialNumber=0
  iSerial                 0
ROM 28 xx xx xx xx xx xx 5a: family 0x28; ID 0x50453303; 37284f02c2cff8abd295e6ad017c5b8a90dac0036f84ac75645a6e64f3905035
~/protoemu3c/fpga/kv260/host/bench_parts.py; ubuntu@<kria-host>; "$WL_KRIA"
"""


def clean_everywhere(text, p):
    """No planted value in any case, nothing the collector's own search or the
    repository's two scanners would flag."""
    low = text.lower()
    assert not [s for s in p.secrets if s.lower() in low]
    assert bc.leaks(text, p.words) == []
    data = text.encode()
    assert not test_private_hosts.tailnet(data) and test_home_paths.home_paths(data) == []


# ---------------------------------------------------------------- redact()

def test_redact_removes_every_class_and_leaves_public_text_alone():
    p = made_up()
    lines = dirty_lines(p)
    for cls, line in lines:                             # each line alone: the class named is the one found
        clean, counts = bc.redact(line, p.words)
        assert counts[cls] >= 1, (cls, line, clean)
        assert cls in bc.leaks(line, p.words)
        clean_everywhere(clean, p)
    assert {cls for cls, _ in lines} == {"name", "login", "host", "mac", "ipv4", "ipv6", "home", "serial"}
    text = "\n".join(line for _, line in lines) + "\n"
    clean, counts = bc.redact(PUBLIC + text + PUBLIC, p.words)
    clean_everywhere(clean, p)
    assert clean.startswith(PUBLIC) and clean.endswith(PUBLIC)          # nothing public was touched
    assert sum(counts.values()) >= len(lines)
    assert bc.redact(clean, p.words) == (clean, {})                      # a fixed point: redacting twice changes nothing
    assert bc.redact(PUBLIC) == (PUBLIC, {})


def test_default_private_words_are_this_computers_and_the_krias():
    words = bc.default_private({"WL_KRIA": "ubuntu@" + "kria-7.example"}, lambda: "Bench-PC.lan", lambda: "alice")
    assert words == ["Bench-PC", "Bench-PC.lan", "alice", "kria-7.example"]
    # generic words are never taken (they would blank ordinary text), nor is an unset WL_KRIA
    assert bc.default_private({}, lambda: "localhost", lambda: "ubuntu") == []
    clean, counts = bc.redact("bench-pc: Alice ran it; malice and bench-pcx stay", words)
    assert clean == "[name redacted]: [name redacted] ran it; malice and bench-pcx stay" and counts == {"name": 2}


# ---------------------------------------------------------------- the PC's records

def dmesg_text(p):
    return "\n".join([
        f"[ 1001.100000] usb 3-1: new low-speed USB device number 4 using xhci_hcd",
        f"[ 1001.200000] usb 3-1: New USB device found, idVendor=046d, idProduct=c31c, bcdDevice=64.00",
        f"[ 1001.200001] usb 3-1: SerialNumber: {p.serial}",
        f"[ 1001.300000] input: Keyboard {p.kbd} as /devices/pci0000:00/usb3/3-1",
        f"[ 1002.000000] wlp2s0: associated with {p.mac}",
        f"[ 1500.000000] usb 3-2: new high-speed USB device number 5 using xhci_hcd",       # a phone, earlier, same port
        f"[ 1500.100000] usb 3-2: New USB device found, idVendor=05ac, idProduct=12a8, bcdDevice=14.04",
        f"[ 1500.100001] usb 3-2: Product: {p.user}'s phone",
        f"[ 1500.100002] usb 3-2: SerialNumber: {p.serial}",
        f"[ 1600.000000] usb 3-2: USB disconnect, device number 5",
        f"[ 1990.000000] usb 3-2: new full-speed USB device number 6 using xhci_hcd",       # ours, pulled up, core not started
        f"[ 1990.500000] usb 3-2: device descriptor read/64, error -71",
        f"[ 2000.100000] usb 3-2: new full-speed USB device number 7 using xhci_hcd",
        f"[ 2000.250000] usb 3-2: New USB device found, idVendor=1209, idProduct=5634, bcdDevice= 0.01",
        f"[ 2000.250010] usb 3-2: New USB device strings: Mfr=0, Product=0, SerialNumber=0",
        f"Nov 25 12:00:01 {p.host} kernel: [ 2031.000000] usb 3-2: USB disconnect, device number 7",
        f"[ 2040.000000] usb usb3-port2: unable to enumerate USB device",
        f"[ 2041.000000] usb usb3-port1: something about the keyboard's port",
        f"[ 2050.000000] audit: type=1400 apparmor denied name=\"{p.home}/x\"", ""])


def test_the_pcs_kernel_log_keeps_only_our_devices_port():
    p = made_up()
    text, stats = bc.dmesg_filter(dmesg_text(p))
    assert text.splitlines() == [
        "[ 1990.000000] usb 3-2: new full-speed USB device number 6 using xhci_hcd",   # a failed attempt names nobody: kept
        "[ 1990.500000] usb 3-2: device descriptor read/64, error -71",
        "[ 2000.100000] usb 3-2: new full-speed USB device number 7 using xhci_hcd",
        "[ 2000.250000] usb 3-2: New USB device found, idVendor=1209, idProduct=5634, bcdDevice= 0.01",
        "[ 2000.250010] usb 3-2: New USB device strings: Mfr=0, Product=0, SerialNumber=0",
        "[ 2031.000000] usb 3-2: USB disconnect, device number 7",                  # journalctl's host column is gone
        "[ 2040.000000] usb usb3-port2: unable to enumerate USB device"]
    assert stats == {"kept": 7, "dropped": 12, "ports": ["3-2"]}
    assert "05ac" not in text and "phone" not in text          # the device that was on the port before is not in it
    clean_everywhere(text, p)
    # a device that never enumerated names no port: nothing is kept unless the author names one
    never = "[ 1.0] usb 1-4: device descriptor read/64, error -71\n[ 2.0] usb 1-5: other\n"
    assert bc.dmesg_filter(never) == ("", {"kept": 0, "dropped": 2, "ports": []})
    assert bc.dmesg_filter(never, ["1-4"])[0] == "[ 1.0] usb 1-4: device descriptor read/64, error -71\n"


def usbmon_text(p):
    """usbmon's text format on bus 3: a keyboard (device 4) typing, a thumb drive
    enumerating to address 9, and our device enumerating to address 7."""
    ours = "12011001 ff000008 09123456 01000000 0001"            # 18 bytes: 1209:5634 at offset 8
    other = "12010002 00000040 81075555 00010102 0301"
    return "\n".join([
        f"ffff8881{p.kbd[:8]} 100 C Ii:3:004:1 0:8 8 = 00001700 00000000",
        "ffff888100aa0001 200 S Ci:3:000:0 s 80 06 0100 0000 0040 64 <",
        "ffff888100aa0001 210 C Ci:3:000:0 0 8 = 12011001 ff000008",
        "ffff888100aa0002 220 S Co:3:000:0 s 00 05 0007 0000 0000 0",
        "ffff888100aa0002 230 C Co:3:000:0 0 0",
        "ffff888100aa0003 240 S Ci:3:007:0 s 80 06 0100 0000 0012 18 <",
        f"ffff888100aa0003 250 C Ci:3:007:0 0 18 = {ours}",
        f"ffff8881{p.kbd[8:]} 255 C Ii:3:004:1 0:8 8 = 00000b00 00000000",
        "ffff888100aa0004 260 S Co:3:007:0 s 00 09 0001 0000 0000 0",
        "ffff888100aa0004 270 C Co:3:007:0 0 0",
        "ffff888100bb0001 300 S Ci:3:000:0 s 80 06 0100 0000 0040 64 <",
        f"ffff888100bb0001 310 C Ci:3:000:0 0 18 = {other}",
        "ffff888100bb0002 320 S Co:3:000:0 s 00 05 0009 0000 0000 0",
        "ffff888100bb0002 330 C Co:3:000:0 0 0",
        f"ffff888100bb0003 340 C Ci:3:009:0 0 18 = {other}",
        "ffff888100aa0005 400 S Ii:3:007:1 -115:8 2 <",
        "ffff888100aa0005 410 C Ii:3:007:1 0:8 2 = 1f00",
        "ffff888100cc0001 500 S Ci:3:000:0 s 80 06 0100 0000 0040 64 <", ""])       # an enumeration that never ends


def test_the_usbmon_capture_keeps_only_our_devices_transfers():
    p = made_up()
    text, stats = bc.usbmon_filter(usbmon_text(p))
    assert text.splitlines() == [
        "u1 200 S Ci:3:000:0 s 80 06 0100 0000 0040 64 <",
        "u1 210 C Ci:3:000:0 0 8 = 12011001 ff000008",
        "u2 220 S Co:3:000:0 s 00 05 0007 0000 0000 0",
        "u2 230 C Co:3:000:0 0 0",
        "u3 240 S Ci:3:007:0 s 80 06 0100 0000 0012 18 <",
        "u3 250 C Ci:3:007:0 0 18 = 12011001 ff000008 09123456 01000000 0001",
        "u4 260 S Co:3:007:0 s 00 09 0001 0000 0000 0",
        "u4 270 C Co:3:007:0 0 0",
        "u5 400 S Ii:3:007:1 -115:8 2 <",
        "u5 410 C Ii:3:007:1 0:8 2 = 1f00"]
    assert stats == {"kept": 10, "dropped": 8, "devices": ["3:007"]}
    assert "00001700" not in text and "81075555" not in text and "ffff8881" not in text    # no key, no drive, no pointer
    clean_everywhere(text, p)
    assert bc.usbmon_filter("not usbmon\n" + usbmon_text(p).replace("09123456", "09123457"))[1]["kept"] == 0


def test_uname_gives_the_release_only():
    p = made_up()
    assert bc.uname_release(f"Linux {p.host} 6.8.0-49-generic #49-Ubuntu SMP x86_64 GNU/Linux\n") == "Linux 6.8.0-49-generic\n"
    assert bc.uname_release("6.12.4-arch1-1\n") == "Linux 6.12.4-arch1-1\n"
    with pytest.raises(bc.Refused, match="uname"):
        bc.uname_release(p.host + "\n")


# ---------------------------------------------------------------- the laptop's capture

def pcap_file(path, frames):
    eth_laptop.write_pcap(path, struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1),
                          [(1795000000 + i * 0.2, fr) for i, fr in enumerate(frames)])


def capture_frames(p):
    real = bytes.fromhex(p.mac.replace(":", ""))
    fcs = lambda fr: fr + struct.pack("<I", zlib.crc32(fr))             # noqa: E731
    chip = [fcs(bench_eth.tx_frame(n)) for n in range(3)]
    laptop = [eth_laptop.rx_frame(n) for n in range(2)]
    tag = struct.pack(">H", eth_laptop.ETHERTYPE)
    noise = [b"\xff" * 6 + real + b"\x08\x06" + f"who-has {p.host}".encode().ljust(46, b"\0"),       # an ARP
             b"\x01\x00\x5e\x00\x00\xfb" + real + b"\x08\x00" + f"{p.host}.local mDNS".encode().ljust(46, b"\0"),
             eth_laptop.CHIP_MAC + real + tag + b"x" * 46,              # the NIC's own address to a demo address
             real + eth_laptop.CHIP_MAC + tag + b"y" * 46,              # and a demo address to the NIC's
             b"\xff" * 6 + eth_laptop.CHIP_MAC + b"\x08\x00" + b"z" * 46,   # a demo address, another ethertype
             b"short"]
    return chip, laptop, noise


def test_the_capture_keeps_only_the_demos_frames(tmp_path):
    p = made_up()
    chip, laptop, noise = capture_frames(p)
    pcap_file(tmp_path / "in.pcap", [chip[0], noise[0], laptop[0], noise[1], chip[1], noise[2], noise[3], noise[4],
                                     laptop[1], noise[5], chip[2]])
    data, stats = bc.pcap_filter(tmp_path / "in.pcap")
    (tmp_path / "out.pcap").write_bytes(data)
    recs, header = eth_laptop.read_pcap(tmp_path / "out.pcap")
    assert [fr for _, fr in recs] == [chip[0], laptop[0], chip[1], laptop[1], chip[2]]
    assert [round(t - 1795000000, 1) for t, _ in recs] == [0.0, 0.4, 0.8, 1.6, 2.0]      # their own timestamps
    assert stats == {"kept": 5, "dropped": 6}
    assert bytes.fromhex(p.mac.replace(":", "")) not in data and p.host.encode() not in data
    # stricter than eth_laptop.py filter, which keeps a frame whose other end is any address
    assert eth_laptop.ours(noise[2]) and eth_laptop.ours(noise[3]) and not bc.demo_frame(noise[2])
    (tmp_path / "bad.pcap").write_bytes(b"\x0a\x0d\x0d\x0a" + bytes(40))                  # pcapng
    with pytest.raises(bc.Refused, match="not a classic pcap"):
        bc.pcap_filter(tmp_path / "bad.pcap")


# ---------------------------------------------------------------- the parts, end to end on the cycle model

class OffMem:
    def rd(self, off):
        return pmod_state.VERSION_VALUE if off == pmod_state.VERSION else 0


PMOD_OFF = pmod_state.state(OffMem())[1] + "\n"                # pmod_state.py's own line, every pin off
PARAMS = {"flash": {"sectors": 1}, "eeprom": {"pages": 1, "rate": 400}, "onewire": {"conversions": 2}}


@pytest.fixture(scope="module")
def model_steps(tmp_path_factory):
    """A parts step on the cycle model, run when first asked for and once per worker:
    model_steps[name] is (the lines it printed, its --save record)."""
    class Steps(dict):
        def __missing__(self, name):
            with pytest.MonkeyPatch.context() as patch:
                patch.chdir(tmp_path_factory.mktemp(name))
                status, _, lines, rec = model_run(pathlib.Path("."), name, 50, PARAMS[name])
            assert lines.count(f"saved {name}.json") == 1
            assert status == 0 and rec["pass"] and rec["model"], "\n".join(lines)
            self[name] = (lines, rec)
            return self[name]
    return Steps()


def session(tmp_path, p, lines, rec, name="s"):
    """A session directory as the checklist's commands leave it, with private text added
    where a real one has it: the ssh command's echo, a prompt, a path."""
    d = tmp_path / name
    d.mkdir()
    extra = [line for _, line in dirty_lines(p)]
    (d / "kria.log").write_text("\n".join(extra[:6] + list(lines) + extra[6:]) + "\n")
    rec = json.loads(json.dumps(rec))
    rec["params"]["note"] = f"copied to {p.home}/wl by {p.user}@{p.host} ({p.ip4})"
    (d / "result.json").write_text(json.dumps(rec))
    (d / "pmod-before.txt").write_text(PMOD_OFF)
    (d / "pmod-after.txt").write_text(PMOD_OFF)
    (d / "markings.txt").write_text(f"marking 25Q64JVSIQ 2217, bag label serial: {p.serial}\n")
    return d


def folder_text(folder, p):
    """Every file of a written folder is clean; returns {name: text} (the pcaps aside)."""
    texts = {}
    for f in sorted(folder.iterdir()):
        data = f.read_bytes()
        assert not [s for s in p.secrets if s.lower().encode() in data.lower()], f.name
        if f.suffix != ".pcap":
            texts[f.name] = data.decode()
            clean_everywhere(texts[f.name], p)
    listed = dict(reversed(ln.split("  ")) for ln in texts["README.md"].split("## sha256")[1].split("```")[1].split("\n") if ln)
    assert listed == {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in folder.iterdir() if f.name != "README.md"}
    return texts


@pytest.mark.parametrize("demo", ["flash", "eeprom", "onewire"])
def test_a_model_run_of_each_part_becomes_one_clean_folder(tmp_path, model_steps, demo):
    p = made_up()
    lines, rec = model_steps[demo]
    said = []
    folder = bc.collect(demo, session(tmp_path, p, lines, rec), out=tmp_path / "evidence", private=p.words, say=said.append)
    date = rec["utc"][:10].replace("-", "")
    assert folder == tmp_path / "evidence" / f"model-kv260-3core-{demo}-{date}"       # named as a rehearsal
    texts = folder_text(folder, p)
    assert sorted(texts) == ["README.md", "kria.log", "markings.txt", "pmod-after.txt", "pmod-before.txt", "result.json"]
    readme = texts["README.md"]
    assert "Evidence level: **cycle model (a `--model` run: no board, model parts)**" in readme
    assert "cycle-model rehearsal" in readme.splitlines()[0] and "FPGA" not in readme and "RTL revision" not in readme
    assert f"* `{demo}`: **PASS** by its record" in readme and "`kria.log`: its verdict lines: `PASS`" in readme
    assert readme.count("every PMOD pin off: yes") == 2
    # the step's own lines are all there, in order, and the record is the step's, strings cleaned
    kept = texts["kria.log"].splitlines()
    saved = json.loads(texts["result.json"])
    if demo == "onewire":
        rom = rec["result"]["rom"]
        masked = rom[:2] + "x" * 12 + rom[14:]
        assert saved["result"]["rom"] == masked and rom not in "".join(texts.values())
        spaced = " ".join(rom[i:i + 2] for i in range(0, 16, 2))
        assert spaced not in texts["kria.log"] and f"ROM {masked[:2]} xx xx xx xx xx xx {masked[14:]}" in texts["kria.log"]
        assert f"ROM {masked} (CRC-8 good); 2 conversions, 2 scratchpads with a good CRC-8" in readme
        assert [c["scratchpad"] for c in saved["result"]["conversions"]] == [c["scratchpad"] for c in rec["result"]["conversions"]]
        lines = [ln.replace(spaced, " ".join(masked[i:i + 2] for i in range(0, 16, 2))) for ln in lines]
    else:
        rows = saved["result"]["sectors" if demo == "flash" else "pages"]
        assert rows == rec["result"]["sectors" if demo == "flash" else "pages"]
        assert len(rows[0]["read_hex"]) == (512 if demo == "flash" else 128)             # the bytes the part returned
        assert "the bytes in the record equal the seeded pattern: yes" in readme
    assert [ln for ln in kept if ln in lines] == lines
    assert "saved ~/wl/eeprom.json" in kept
    assert saved["params"]["note"] == "copied to ~/wl by [login redacted] ([ip redacted])"
    assert dict(saved, params=None) == dict(rec, params=None, result=saved["result"])
    assert "| `kria.log` | Kria |" in readme and "| `result.json` | Kria |" in readme and "| `markings.txt` | author |" in readme
    assert said and "read every file once before committing" in said[-1]


def test_a_record_whose_bytes_are_not_the_pattern_says_so(tmp_path, model_steps):
    p = made_up()
    lines, rec = model_steps["eeprom"]
    rec = json.loads(json.dumps(rec))
    h = rec["result"]["pages"][0]["read_hex"]
    rec["result"]["pages"][0]["read_hex"] = ("00" if h[:2] != "00" else "01") + h[2:]
    readme = (bc.collect("eeprom", session(tmp_path, p, lines, rec), out=tmp_path / "e", private=p.words,
                         say=lambda *_: None) / "README.md").read_text()
    assert "equal the seeded pattern: NO" in readme
    del rec["result"]["seed"]
    readme = (bc.collect("eeprom", session(tmp_path, p, lines, rec, "t"), out=tmp_path / "e", tag="b", private=p.words,
                         say=lambda *_: None) / "README.md").read_text()
    assert "equal the seeded pattern: not recorded" in readme


def test_keep_rom_keeps_the_sensors_serial(tmp_path, model_steps):
    p = made_up()
    lines, rec = model_steps["onewire"]
    folder = bc.collect("onewire", session(tmp_path, p, lines, rec), out=tmp_path / "e", private=p.words, keep_rom=True,
                        say=lambda *_: None)
    assert json.loads((folder / "result.json").read_text())["result"]["rom"] == rec["result"]["rom"]
    assert "--keep-rom" in (folder / "README.md").read_text()


# ---------------------------------------------------------------- a board session's identity (fakes)

def board_record(rec, app, step=None, result=None):
    """A model record made to look like the board's: the app's committed build identity."""
    b = json.loads((REPORTS / BUILD[app] / "build_info.json").read_text())
    rec = json.loads(json.dumps(rec))
    rec.update(model=False, app=app, f_clk=1200e6 / b["clk_div"],
               ident={"rtl_rev": b["rtl_rev"], "clk_div": b["clk_div"], "build_utc": b["build_utc"],
                      "digest": b["digest"], "dirty": False})
    if step:
        rec.update(step=step, result=result, params={})
    return rec, b


def board_lines(lines, app, b):
    """The runner's identity line as it prints on the board (bench_run.run_step)."""
    assert "(RTL revision {str(rig.ident['rtl_rev'])[:12]})" in (HOST / "bench_run.py").read_text()
    return [re.sub(r"app \S+, clk_div \d+, clock \S+ MHz \(RTL revision \w+\)",
                   f"app {app}, clk_div {b['clk_div']}, clock {1200 / b['clk_div'] - 0.0019:.4f} MHz "
                   f"(RTL revision {b['rtl_rev'][:12]})", ln) for ln in lines]


def test_a_board_session_names_its_app_rtl_revision_and_bitstream(tmp_path, model_steps):
    p = made_up()
    lines, rec = model_steps["eeprom"]
    rec, b = board_record(rec, "protoemu3c")
    lines = board_lines(lines, "protoemu3c", b)
    assert any("RTL revision " + b["rtl_rev"][:12] in ln for ln in lines)
    folder = bc.collect("eeprom", session(tmp_path, p, lines, rec), out=tmp_path / "evidence", date="20261201",
                        private=p.words, say=lambda *_: None)
    assert folder.name == "kv260-3core-eeprom-20261201"
    readme = folder_text(folder, p)["README.md"]
    sha = (REPORTS / BUILD["protoemu3c"] / "protoemu.bit.bin.sha256").read_text().split()[0]
    assert "Evidence level: **RTL in FPGA fabric (Kria KV260, 3.3 V LVCMOS33 pins); not silicon**" in readme
    assert "| App | `protoemu3c` (3 cores, clk_div 24: 50 MHz; PMOD drive 4 mA) |" in readme
    assert f"| RTL revision | `{b['rtl_rev']}` |" in readme and len(b["rtl_rev"]) == 40
    assert (f"| Bitstream build | digest `{b['digest']}`, built {b['build_utc']} UTC from `{b['head']}` "
            f"(`fpga/kv260/reports/{BUILD['protoemu3c']}/build_info.json`) |") in readme
    assert f"| `protoemu.bit.bin` sha256 | `{sha}` |" in readme and "rehearsal" not in readme
    assert "KV260 bench session, 2026-12-01" in readme.splitlines()[0]


@pytest.mark.parametrize("change,named,why", [
    (lambda rec, lines: rec["ident"].update(rtl_rev="5ff5e08" + "0" * 33), True, "which is not the build"),
    (lambda rec, lines: rec["ident"].update(rtl_rev="5ff5e08" + "0" * 33), False, "0 build_info.json under reports/ fit protoemu3c "),
    (lambda rec, lines: rec["ident"].update(digest="00000000"), False, "digest 00000000"),
    (lambda rec, lines: rec["ident"].update(dirty=True), False, "a dirty bitstream"),
    (lambda rec, lines: lines.append("[identity] RTL revision 5ff5e08aaaaa, clk_div 24"), True, "5ff5e08aaaaa"),
    (lambda rec, lines: rec.update(app="protoemu3c12ma"), False, "eeprom runs on protoemu3c or protoemu3c48, not protoemu3c12ma"),
    (lambda rec, lines: rec.update(app="protoemu3c48"), True, "is not a build of protoemu3c48"),
    (lambda rec, lines: (rec["ident"].pop("rtl_rev"), lines.clear(), lines.append("PASS")), False,
     "names the bitstream's RTL revision"),
])
def test_an_identity_that_does_not_hold_together_writes_nothing(tmp_path, model_steps, change, named, why):
    """named: the bitstream's build_info.json given with --build-info, or found by the collector."""
    p = made_up()
    lines, rec = model_steps["eeprom"]
    rec, b = board_record(rec, "protoemu3c")
    lines = board_lines(lines, "protoemu3c", b)
    change(rec, lines)
    info = REPORTS / BUILD["protoemu3c"] / "build_info.json" if named else None
    with pytest.raises(bc.Refused, match=why):
        bc.collect("eeprom", session(tmp_path, p, lines, rec), out=tmp_path / "evidence", private=p.words, build_info=info)
    assert not (tmp_path / "evidence").exists()


def test_the_bitstream_hashes_are_the_bench_pages():
    """The .sha256 files the collector reads are the hashes docs/kv260-3core-bench.md gives."""
    page = (ROOT / "docs/kv260-3core-bench.md").read_text()
    for app, d in BUILD.items():
        sha, name = (REPORTS / d / "protoemu.bit.bin.sha256").read_text().split()
        row = next(ln for ln in page.splitlines() if ln.startswith(f"| `{app}` (clk_div"))
        assert name == "protoemu.bit.bin" and f"`{sha}`" in row and re.fullmatch(r"[0-9a-f]{64}", sha)
        assert bc.find_build_info(app, {json.loads((REPORTS / d / "build_info.json").read_text())["rtl_rev"][:12]}) \
            == REPORTS / d / "build_info.json"


# ---------------------------------------------------------------- USB and Ethernet sessions (fakes)

def fake_sysfs(tmp_path, name="1-1.4"):
    """/sys/bus/usb/devices with a root hub, our device and a mouse (test_usb_external's)."""
    root = tmp_path / "sys"
    for d, vid, pid in (("usb1", "1d6b", "0002"), (name, "1209", "5634"), ("1-1.2", "046d", "c52b")):
        (root / d).mkdir(parents=True)
        for k, v in dict(idVendor=vid, idProduct=pid, busnum="1", devnum="7", speed="12", bConfigurationValue="1",
                         version=" 1.10", bMaxPacketSize0="8", bcdDevice="0001", bNumConfigurations="1").items():
            (root / d / k).write_text(v + "\n")
    return str(root)


def test_a_usb_session_with_a_pc(tmp_path):
    p = made_up()
    b = json.loads((REPORTS / BUILD["protoemu3c48"] / "build_info.json").read_text())
    assert '[identity] RTL revision {ident[\'rtl_rev\'][:12]}' in (HOST / "usb_demo.py").read_text()
    d = tmp_path / "usb"
    d.mkdir()
    (d / "kria-usb-low.log").write_text(
        f"{p.user}@{p.host}:~$ ssh ubuntu@{p.magic} sudo python3 protoemu3c48/fpga/kv260/host/usb_demo.py --speed low\n"
        f"[identity] RTL revision {b['rtl_rev'][:12]}, clk_div 25, built {b['build_utc']} UTC\n"
        "[external host] address 7, F_CFG set: the chip says it was configured\nPASS\n")
    (d / "pc-dmesg.txt").write_text(dmesg_text(p))
    (d / "pc-usbmon.txt").write_text(usbmon_text(p))
    (d / "pc-uname.txt").write_text(f"Linux {p.host} 6.8.0-49-generic #49-Ubuntu SMP x86_64 GNU/Linux\n")
    check = usb_pc.describe(usb_pc.find(fake_sysfs(tmp_path)))            # usb_pc.py check's own lines, on its test's sysfs
    (d / "pc-check.txt").write_text("\n".join(check) + "\nPASS: configured\n")
    (d / "pc-lsusb.txt").write_text(f"Bus 001 Device 007: ID 1209:5634\n  iSerial                 3 {p.serial}\n")
    (d / "notes.txt").write_text(f"J2 silkscreen 9 is GND by the meter (0.2 ohm to the USB shell). Typed on {p.host}.\n")
    with pytest.raises(bc.Refused, match="with no record, pass --app"):
        bc.collect("usb", d, out=tmp_path / "evidence", private=p.words)
    folder = bc.collect("usb", d, out=tmp_path / "evidence", app="protoemu3c48", date="20261201", private=p.words,
                        say=lambda *_: None)
    texts = folder_text(folder, p)
    assert folder.name == "kv260-3core-usb-20261201" and sorted(texts) == [
        "README.md", "kria-usb-low.log", "notes.txt", "pc-check.txt", "pc-dmesg.txt", "pc-lsusb.txt", "pc-uname.txt",
        "pc-usbmon.txt"]
    assert texts["notes.txt"] == "J2 silkscreen 9 is GND by the meter (0.2 ohm to the USB shell). Typed on [name redacted].\n"
    assert "| `notes.txt` | author |" in texts["README.md"]
    assert texts["pc-uname.txt"] == "Linux 6.8.0-49-generic\n"
    assert texts["pc-dmesg.txt"].count("usb 3-2:") == 6 and "3-1" not in texts["pc-dmesg.txt"]
    assert texts["pc-usbmon.txt"].count("\n") == 10 and "1209:5634 at 1-1.4" in texts["pc-check.txt"]
    readme = texts["README.md"]
    assert "| App | `protoemu3c48` (3 cores, clk_div 25: 48 MHz; PMOD drive 4 mA) |" in readme
    assert f"| RTL revision | `{b['rtl_rev']}` |" in readme and "`pc-check.txt`: its verdict lines: `PASS: configured`" in readme
    assert "| `pc-dmesg.txt` | PC |" in readme and "kept 7, dropped 12, ports ['3-2']" in readme
    assert "kept 10, dropped 8, devices ['3:007']" in readme and "`pmod_state.py` before and after: not recorded" in readme


def test_an_ethernet_session_with_a_laptop(tmp_path):
    p = made_up()
    tx, b = board_record({"utc": "2026-12-01 10:00:00", "pass": True, "params": {}}, "protoemu3c12ma", "eth-tx",
                         {"frames": 600, "seconds": 120.0, "clkdiv": 640})
    rx, _ = board_record({"utc": "2026-12-01 10:10:00", "pass": False, "params": {}}, "protoemu3c12ma", "eth-rx",
                         {"good": 0, "other": 3, "short": 41, "rounds": 30, "high": 0, "frames": []})
    chip, laptop, noise = capture_frames(p)
    d = tmp_path / "eth"
    d.mkdir()
    (d / "kria-tx.log").write_text(f"[eth-tx] app protoemu3c12ma, clk_div 24, clock 49.9995 MHz (RTL revision "
                                   f"{b['rtl_rev'][:12]})\n600 frames sent (sequence 0..599)\nevery PMOD pin is off\nPASS\n")
    (d / "tx.json").write_text(json.dumps(tx))
    (d / "rx.json").write_text(json.dumps(rx))
    pcap_file(d / "eth-capture.pcap", chip + noise + laptop)
    iface = "enx" + p.mac.replace(":", "")
    (d / "eth-ethtool.txt").write_text(f"Settings for {iface}:\n\tSpeed: 10Mb/s\n\tDuplex: Half\n\tLink detected: yes\n")
    (d / "eth-stats-before.txt").write_text("NIC statistics:\n     rx_packets: 12\n     rx_crc_errors: 0\n")
    (d / "eth-stats-after.txt").write_text("NIC statistics:\n     rx_packets: 612\n     rx_crc_errors: 0\n")
    (d / "eth-check.txt").write_text(f"{p.user}@{p.host}:~$ python3 eth_laptop.py check eth.pcap --expect 600\n"
                                        "600 frames from 02:57:4c:00:00:02, 600 payloads right, FCS good 600\nPASS\n")
    folder = bc.collect("eth", d, out=tmp_path / "evidence", private=p.words, say=lambda *_: None)
    texts = folder_text(folder, p)
    assert folder.name == "kv260-3core-eth-20261201"                               # the record's date
    recs, _ = eth_laptop.read_pcap(folder / "eth-capture.pcap")
    assert [fr for _, fr in recs] == chip + laptop
    assert texts["eth-ethtool.txt"].startswith("Settings for enx[mac redacted]:\n\tSpeed: 10Mb/s")
    assert "600 frames from 02:57:4c:00:00:02" in texts["eth-check.txt"]         # the demo's own address stays
    readme = texts["README.md"]
    assert "| App | `protoemu3c12ma` (3 cores, clk_div 24: 50 MHz; PMOD drive 12 mA) |" in readme
    assert "* `eth-tx`: **PASS** by its record" in readme and "600 frames sent over 120.0 s" in readme
    assert "* `eth-rx`: **FAIL** by its record" in readme and "0 laptop frames received with a good FCS" in readme
    assert "| `eth-capture.pcap` | laptop |" in readme and "kept 5, dropped 6" in readme
    assert "`eth-check.txt`: its verdict lines: `PASS`" in readme


# ---------------------------------------------------------------- it fails closed, and touches nothing

def test_a_file_the_demo_does_not_list_stops_everything(tmp_path, model_steps):
    p = made_up()
    lines, rec = model_steps["flash"]
    for i, (name, make) in enumerate([("todo.txt", lambda f: f.write_text("x")), (".bash_history", lambda f: f.write_text("x")),
                                      ("raw", lambda f: f.mkdir()), ("pmod-after.txt.bak", lambda f: f.write_text("x")),
                                      ("link.txt", lambda f: f.symlink_to("kria.log"))]):
        d = session(tmp_path, p, lines, rec, f"s{i}")
        make(d / name)
        with pytest.raises(bc.Refused, match="is not a file this demo takes"):
            bc.collect("flash", d, out=tmp_path / "evidence", private=p.words)
    d = session(tmp_path, p, lines, rec, "sym")
    (d / "markings.txt").unlink()
    (d / "markings.txt").symlink_to(d / "kria.log")              # a listed name, but a link: not followed
    with pytest.raises(bc.Refused, match="markings.txt"):
        bc.collect("flash", d, out=tmp_path / "evidence", private=p.words)
    d = session(tmp_path, p, lines, rec, "miss")
    (d / "result.json").unlink()
    with pytest.raises(bc.Refused, match=r"missing from the session: \['result.json'\]"):
        bc.collect("flash", d, out=tmp_path / "evidence", private=p.words)
    with pytest.raises(bc.Refused, match="no session directory"):
        bc.collect("flash", tmp_path / "nowhere", out=tmp_path / "evidence", private=p.words)
    with pytest.raises(bc.Refused, match="is not a file this demo takes"):          # another demo's session
        bc.collect("eth", session(tmp_path, p, lines, rec, "wrong"), out=tmp_path / "evidence", private=p.words)
    assert not (tmp_path / "evidence").exists()


def test_a_leak_that_survives_cleaning_writes_nothing(tmp_path, model_steps, monkeypatch):
    """The second search is its own gate: with the record's cleaning switched off, the
    planted address is still found, and no folder appears."""
    p = made_up()
    lines, rec = model_steps["flash"]
    monkeypatch.setattr(bc, "clean_record", lambda rec, private, keep_rom: (rec, {}, {}))
    with pytest.raises(bc.Refused, match=r"still private after cleaning, so nothing was written: \{'result.json'"):
        bc.collect("flash", session(tmp_path, p, lines, rec), out=tmp_path / "evidence", private=p.words)
    assert not (tmp_path / "evidence").exists()


def test_an_existing_folder_is_not_overwritten(tmp_path, model_steps):
    p = made_up()
    lines, rec = model_steps["flash"]
    first = bc.collect("flash", session(tmp_path, p, lines, rec), out=tmp_path / "e", private=p.words, say=lambda *_: None)
    before = {f.name: f.read_bytes() for f in first.iterdir()}
    with pytest.raises(bc.Refused, match="exists: remove it, or give this run a --tag"):
        bc.collect("flash", session(tmp_path, p, lines, rec, "again"), out=tmp_path / "e", private=p.words)
    assert before == {f.name: f.read_bytes() for f in first.iterdir()}
    second = bc.collect("flash", tmp_path / "again", out=tmp_path / "e", tag="b", private=p.words, say=lambda *_: None)
    assert second.name == first.name + "-b"
    with pytest.raises(bc.Refused, match="--date is YYYYMMDD"):
        bc.collect("flash", tmp_path / "again", out=tmp_path / "e", date="1 Dec", private=p.words)


def test_the_collector_reads_files_and_nothing_else(tmp_path, model_steps, monkeypatch, capsys):
    """Standard library plus three import-safe siblings; no process, no connection, no
    fabric: the guard and subprocess are made to fail the test if anything reaches them."""
    tree = ast.parse((HOST / "bench_collect.py").read_text())
    mods = {a.name.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
    mods |= {n.module.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
    assert mods - set(sys.stdlib_module_names) == {"eth_laptop", "fabric_guard", "usb_pc"}
    assert not mods & {"subprocess", "ctypes", "mmap", "pe_spim", "pe_kria", "pe_lab", "bench_run", "hw_day"}
    used = {n.attr for n in ast.walk(tree) if isinstance(n, ast.Attribute)} | {n.id for n in ast.walk(tree) if isinstance(n, ast.Name)}
    assert not used & {"system", "popen", "Popen", "run", "connect", "require_app", "check", "listapps", "socket"} - {"socket"}
    assert "socket.gethostname" in (HOST / "bench_collect.py").read_text()          # the one use of socket: a name
    assert "/dev/" not in (HOST / "bench_collect.py").read_text()
    import subprocess
    boom = lambda *a, **kw: pytest.fail("the collector reached for the board")      # noqa: E731
    for mod, name in ((fabric_guard, "require_app"), (fabric_guard, "check"), (fabric_guard, "listapps"),
                      (subprocess, "run"), (subprocess, "Popen")):
        monkeypatch.setattr(mod, name, boom)
    p = made_up()
    lines, rec = model_steps["eeprom"]
    d = session(tmp_path, p, lines, rec)
    assert bc.main(["eeprom", str(d), "--out", str(tmp_path / "evidence"), "--private", p.host, "--private", p.user]) == 0
    assert bc.main(["eeprom", str(d), "--out", str(tmp_path / "evidence"), "--private", p.host]) == 2    # it exists now
    assert bc.main(["flash"]) == 2 and bc.main(["list"]) == 0
    out, err = capsys.readouterr()
    assert "REFUSED:" in err and "kv260-3core-eeprom-" in out and "== usb: USB device, a separate Linux PC as the host" in out


def test_the_checklist_names_every_file_and_command_the_collector_takes():
    """docs/hardware-day.md's 3-core checklist and the collector agree: each demo's
    section gives the collect command, a file for every pattern the demo needs, and
    no session file name the collector would refuse."""
    doc = (ROOT / "docs/hardware-day.md").read_text()
    start = doc.index("## The 3-core bench session: a checklist")
    checklist = doc[start:doc.index("\n## ", start + 10)]
    sections = dict(zip(*[iter(re.split(r"^### Demo \d: .*\(`(\w+)`\)$", checklist, flags=re.M)[1:])] * 2))
    assert list(sections) == ["usb", "flash", "eeprom", "onewire", "eth"]
    for demo, text in sections.items():
        assert f"python3 fpga/kv260/host/bench_collect.py {demo} ~/wl-bench/{demo}" in text, demo
        assert f"evidence/kv260-3core-{demo}-" in text, demo
        names = set(re.findall(rf"~/wl-bench/{demo}/([A-Za-z0-9_.-]+\.(?:log|json|txt|pcap))", text))
        files = bc.DEMOS[demo][2]
        for name in names:
            assert any(pathlib.PurePath(name).match(f.pattern) for f in files), (demo, name)
        for f in files:
            if f.required:
                assert any(pathlib.PurePath(n).match(f.pattern) for n in names), (demo, f.pattern)
        assert {"pmod-before.txt", "pmod-after.txt"} <= names, demo
        for word in ("Never run on hardware", "Pass:", "Parts:", "Wiring"):
            assert word in text, (demo, word)
