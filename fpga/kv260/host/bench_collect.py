#!/usr/bin/env python3
"""One evidence folder per bench demo, from the files a session left behind.

    python3 fpga/kv260/host/bench_collect.py list
    python3 fpga/kv260/host/bench_collect.py DEMO SESSION_DIR [--date YYYYMMDD] [--tag NAME]
            [--app APP] [--build-info FILE] [--bitstream-sha256 HEX] [--usb-port 3-2]
            [--private WORD ...] [--keep-rom] [--out evidence]

DEMO is usb, eth, flash, eeprom or onewire. SESSION_DIR is a directory outside the
repository holding what the demo's commands wrote, under the names `list` prints
(docs/hardware-day.md gives each command with its file name): the Kria script's
log, the other side's own record (the PC's kernel log and usbmon text, the laptop's
capture and counters, the bytes a part returned), pmod_state.py before and after.
The collector writes evidence/kv260-3core-DEMO-DATE/ with a cleaned copy of each
file and a README naming the app, the RTL revision, the bitstream's build and
every file's sha256. A session of --model runs gives model-kv260-3core-DEMO-DATE
and says so: that is a rehearsal on the cycle model, not a board result.

It runs on the author's computer and reads local files only: it opens no board,
runs no command and connects to nothing (test/model/test_bench_collect.py checks
its imports). The raw session directory is never copied; it stays private.

What leaves a file before anything is written:

* every text goes through redact(): the words given with --private (by default
  this computer's host name and user and the host in $WL_KRIA), ssh logins and
  email addresses, MagicDNS and local host names, MAC addresses (also inside
  enx... interface names) other than the two demo addresses, IPv4 and IPv6
  addresses, home directories and serial numbers;
* the PC's kernel log keeps only the lines of the port our device (1209:5634)
  was on, without any other device the kernel identified on that port earlier,
  and with whatever stood before the kernel's own text (a host name, in
  journalctl's format) cut off;
* the usbmon text keeps only the transfers of the devices that answered with our
  device descriptor, and the default-address transfers that led to them: a
  keyboard on the same bus is not in it. URB tags (kernel pointers) are renumbered;
* a capture keeps only frames between the two demo MAC addresses or from one of
  them to broadcast, ethertype 0x88B5;
* a DS18B20's ROM keeps its family code and CRC byte; its 48-bit serial is
  masked (--keep-rom keeps it);
* a file name the demo doesn't list is refused, not copied.

Then every output, the README included, is searched again; if anything of those
classes is still there, nothing is written. Evidence level of a board session:
RTL in FPGA fabric (KV260), not silicon.
"""
import argparse
import collections
import fnmatch
import getpass
import hashlib
import json
import os
import pathlib
import random
import re
import socket
import struct
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import eth_laptop  # noqa: E402  (standard library only: the demo MACs, the pcap reader)
import fabric_guard  # noqa: E402  (the apps' builds; nothing here calls its checks)
import usb_pc  # noqa: E402  (standard library only: the device's VID and PID)


class Refused(Exception):
    pass


# ---------------------------------------------------------------- redaction

DEMO_MACS = {eth_laptop.mac(eth_laptop.CHIP_MAC), eth_laptop.mac(eth_laptop.LAPTOP_MAC)}
PUBLIC_MACS = DEMO_MACS | {"ff:ff:ff:ff:ff:ff", "00:00:00:00:00:00"}
PUBLIC_IPV4 = {"0.0.0.0", "127.0.0.1", "255.255.255.255"}
PUBLIC_IPV6 = {"::", "::/0", "::1", "::1/128"}
GENERIC = {"localhost", "ubuntu", "root", "user", "host", "name", "kria", "linux"}   # never taken as private words
HEX4 = r"[0-9A-Fa-f]{1,4}"
# (class, pattern, replacement or function): the secret is group "s" where there is one
DETECTORS = [
    ("login", re.compile(r"[A-Za-z0-9_.+-]+@[A-Za-z0-9][A-Za-z0-9_.-]*"), "[login redacted]"),
    ("host", re.compile(r"(?<![A-Za-z0-9.-])(?:[A-Za-z0-9_-]+\.)+(?:ts\.net|local|lan|home|internal|localdomain)"
                        r"(?![A-Za-z0-9-])", re.I), "[host redacted]"),
    ("host", re.compile(r"(?<![A-Za-z0-9])tail[0-9a-f]{4,}(?![A-Za-z0-9])", re.I), "[host redacted]"),
    ("mac", re.compile(r"(?<![A-Za-z0-9])(?P<p>en|wl|ww)x(?P<s>[0-9A-Fa-f]{12})(?![0-9A-Za-z])"),
     lambda m: m.group("p") + "x[mac redacted]"),
    ("mac", re.compile(r"(?<![0-9A-Fa-f:-])(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:-])"),
     lambda m: m.group() if m.group().lower().replace("-", ":") in PUBLIC_MACS else "[mac redacted]"),
    ("ipv6", re.compile(rf"(?<![\w:.])(?:(?:{HEX4}:){{7}}{HEX4}|(?:{HEX4}(?::{HEX4})*)?::(?:{HEX4}(?::{HEX4})*)?)"
                        r"(?:%\w+)?(?:/\d{1,3})?(?![\w:])"),
     lambda m: m.group() if m.group().lower() in PUBLIC_IPV6 else "[ip redacted]"),
    ("ipv4", re.compile(r"(?<![0-9A-Za-z.])(?:\d{1,3}\.){3}\d{1,3}(?![0-9]|\.[0-9])"),
     lambda m: m.group() if m.group() in PUBLIC_IPV4 else "[ip redacted]"),
    ("home", re.compile(r"/(?:home|Users)/[A-Za-z0-9_][A-Za-z0-9_.-]*"), "~"),
    ("home", re.compile(r"(?<![A-Za-z0-9/])home/[A-Za-z0-9_][A-Za-z0-9_.-]*/"), "~/"),
    ("home", re.compile(r"(?<![A-Za-z0-9-])-home-[A-Za-z0-9_.]+"), "-home-[user]"),
    ("home", re.compile(r"/tmp/claude-[0-9]+"), "/tmp/[scratch]"),
    ("serial", re.compile(r"(?P<k>\biSerial[ \t]+[1-9]\d*[ \t]+)(?P<s>(?!\[)\S.*)$", re.M),
     lambda m: m.group("k") + "[serial redacted]"),
    # `SerialNumber=3` in the kernel's "New USB device strings" line is a string index, not a serial
    ("serial", re.compile(r"(?P<k>\bserial(?:[ _]?(?:number|no\.?))?[ \t]*[:=][ \t]*)(?P<s>(?!\[)\S+)", re.I),
     lambda m: m.group() if m.group("k").endswith("=") and re.fullmatch(r"\d{1,2},?", m.group("s"))
     else m.group("k") + "[serial redacted]"),
]
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def default_private(environ=os.environ, hostname=socket.gethostname, user=getpass.getuser):
    """This computer's host name (whole and first label) and user, and the host in
    $WL_KRIA: the words most likely to sit in a log this collector is handed."""
    words = set()
    try:
        words |= {hostname(), hostname().split(".")[0], user()}
    except (OSError, KeyError):
        pass
    words.add(environ.get("WL_KRIA", "").rpartition("@")[2])
    return sorted(w for w in words if len(w) >= 3 and w.lower() not in GENERIC)


def redact(text, private=(), swaps=None):
    """(clean text, Counter of what was replaced, by class). `swaps`: {literal:
    replacement}, applied first (a sensor's ROM and its masked form); then the
    classes of DETECTORS; then `private`: words replaced wherever one still stands
    alone (any case). A clean text comes back unchanged with an empty Counter:
    leaks() is that test."""
    counts = collections.Counter()
    for literal, repl in sorted((swaps or {}).items(), key=lambda kv: -len(kv[0])):
        n = text.count(literal)
        if n and literal != repl:
            text, counts["serial"] = text.replace(literal, repl), counts["serial"] + n
    for cls, pattern, repl in DETECTORS:
        def one(m, cls=cls, repl=repl):
            new = repl(m) if callable(repl) else repl
            counts[cls] += new != m.group()
            return new
        text = pattern.sub(one, text)
    for word in sorted({w for w in private if w}, key=len, reverse=True):
        text, n = re.subn(rf"(?<![A-Za-z0-9]){re.escape(word)}(?![A-Za-z0-9])", "[name redacted]", text, flags=re.I)
        counts["name"] += n
    return text, +counts


def leaks(text, private=()):
    """The classes redact() would still change in `text`: [] for a clean text."""
    return sorted(redact(text, private)[1])


def as_text(raw):
    return ANSI.sub("", raw.decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n"))


# ---------------------------------------------------------------- the other sides' records

OUR_ID = f"idvendor={usb_pc.VID:04x}, idproduct={usb_pc.PID:04x}"
KLINE = re.compile(r"(\[[^\]]*\]\s*)?(usb (\d+-\d+(?:\.\d+)*): .*)$")
KROOT = re.compile(r"(\[[^\]]*\]\s*)?(usb usb(\d+)-port(\d+): .*)$")
NEWDEV = re.compile(r": new [\w-]+ USB device number \d+")


def dmesg_filter(text, ports=()):
    """The kernel's lines for the port(s) our device enumerated on (and --usb-port's),
    each from its `[time]` on: (text, {"kept", "dropped", "ports"}). A port's lines
    run in sessions, each from a `new ... USB device number N` line: a session the
    kernel identified as another device (an idVendor line that isn't ours: whatever
    was plugged into that port before) is dropped whole, with its product name and
    serial; one with no idVendor line (an enumeration that failed) is kept."""
    lines = text.splitlines()
    rows, session, ours, foreign = [], {}, set(), set()
    for ln in lines:
        m = KLINE.search(ln)
        if m:
            port = m.group(3)
            if NEWDEV.search(m.group(2)) or port not in session:
                session[port] = len(rows)                 # a new session's id: its first row
            if "idvendor=" in ln.lower():
                (ours if OUR_ID in ln.lower() else foreign).add(session[port])
            rows.append(((m.group(1) or "") + m.group(2), port, session[port]))
        elif m := KROOT.search(ln):
            rows.append(((m.group(1) or "") + m.group(2), f"{m.group(3)}-{m.group(4)}", None))
    keep = set(ports) | {port for _, port, sid in rows if sid in ours}
    out = [line for line, port, sid in rows if port in keep and sid not in foreign]
    return "".join(ln + "\n" for ln in out), {"kept": len(out), "dropped": len(lines) - len(out), "ports": sorted(keep)}


UMON = re.compile(r"^(\S+) (\d+) ([SCE]) ([CZIB][io]):(\d+):(\d+):(\d+)(.*)$")
OUR_DESC = "".join(f"{b:02x}" for b in struct.pack("<HH", usb_pc.VID, usb_pc.PID))     # bytes 8..11 of the descriptor


def usbmon_filter(text):
    """usbmon's text format (/sys/kernel/debug/usb/usbmon/<bus>u), cut to our device:
    the (bus, device) pairs whose GET_DESCRIPTOR(device) reply is 18 bytes of 1209:5634,
    and the default-address transfers that end in a SET_ADDRESS to one of them.
    Everything else on the bus is dropped; URB tags become u1, u2, ..."""
    rows = [(ln, UMON.match(ln)) for ln in text.splitlines()]
    ours = set()
    for _, m in rows:
        if m and m.group(3) == "C" and m.group(4) == "Ci" and m.group(7) == "0":
            data = m.group(8).partition("=")[2].replace(" ", "")
            if data.startswith("1201") and data[16:24] == OUR_DESC:
                ours.add((m.group(5), int(m.group(6))))
    keep, pending, target = set(), {}, {}
    for i, (_, m) in enumerate(rows):
        if not m:
            continue
        bus, dev = m.group(5), int(m.group(6))
        if dev:
            if (bus, dev) in ours:
                keep.add(i)
            continue
        pending.setdefault(bus, []).append(i)                # the default address: whose it is shows later
        setup = re.match(r" s 00 05 ([0-9a-f]{4}) ", m.group(8))
        if m.group(3) == "S" and setup:
            target[bus] = int(setup.group(1), 16)
        elif m.group(3) == "C" and m.group(4) == "Co" and bus in target:
            if (bus, target.pop(bus)) in ours:
                keep.update(pending[bus])
            pending[bus] = []
    tags, out = {}, []
    for i in sorted(keep):
        m = rows[i][1]
        tag = tags.setdefault(m.group(1), f"u{len(tags) + 1}")
        out.append(f"{tag} {m.group(2)} {m.group(3)} {m.group(4)}:{m.group(5)}:{m.group(6)}:{m.group(7)}{m.group(8)}")
    return "".join(ln + "\n" for ln in out), {"kept": len(out), "dropped": len(rows) - len(out),
                                                 "devices": sorted(f"{b}:{d:03d}" for b, d in ours)}


def demo_frame(fr):
    """A frame of the demo and nothing else: from one of the two demo MACs, to the
    other or to broadcast, ethertype 0x88B5."""
    macs = (eth_laptop.CHIP_MAC, eth_laptop.LAPTOP_MAC)
    return (len(fr) >= 14 and fr[6:12] in macs and fr[:6] in macs + (eth_laptop.BROADCAST,)
            and fr[12:14] == struct.pack(">H", eth_laptop.ETHERTYPE))


def pcap_filter(path):
    """(pcap bytes holding only demo frames, {"kept", "dropped"})."""
    try:
        recs, header = eth_laptop.read_pcap(path)
    except ValueError as e:
        raise Refused(str(e))
    order = "<" if header[:4] in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1") else ">"
    unit = 1e9 if header[:4] in (b"\x4d\x3c\xb2\xa1", b"\xa1\xb2\x3c\x4d") else 1e6
    keep = [(t, fr) for t, fr in recs if demo_frame(fr)]
    body = b"".join(struct.pack(order + "IIII", int(t), round((t - int(t)) * unit), len(fr), len(fr)) + fr
                    for t, fr in keep)
    return header + body, {"kept": len(keep), "dropped": len(recs) - len(keep)}


def uname_release(text):
    """`uname -r`, or the release out of `uname -a` (whose second word is the host name)."""
    words = text.split()
    rel = words[2] if words[:1] == ["Linux"] and len(words) >= 3 else (words[0] if words else "")
    if not re.fullmatch(r"\d+\.\d+[\w.+~-]*", rel):
        raise Refused("pc-uname.txt isn't `uname -r` (or `uname -a`) output")
    return f"Linux {rel}\n"


def mask_rom(rom_hex):
    return rom_hex[:2] + "x" * 12 + rom_hex[14:]


def clean_record(rec, private, keep_rom):
    """A bench_run record (--save) with every string redacted; (record, counts, swaps):
    swaps carries the ROM's forms to their masked ones for the step's log."""
    counts, swaps = collections.Counter(), {}
    rom = (rec.get("result") or {}).get("rom") if isinstance(rec.get("result"), dict) else None
    if isinstance(rom, str) and len(rom) == 16 and not keep_rom:
        spaced = lambda h: " ".join(h[i:i + 2] for i in range(0, len(h), 2))      # noqa: E731
        swaps = {rom: mask_rom(rom), spaced(rom): spaced(mask_rom(rom))}
        rec["result"]["rom"] = mask_rom(rom)
        counts["serial"] += 1

    def walk(v):
        if isinstance(v, str):
            new, c = redact(v, private)
            counts.update(c)
            return new
        if isinstance(v, list):
            return [walk(x) for x in v]
        if isinstance(v, dict):
            return {walk(k): walk(x) for k, x in v.items()}
        return v
    return walk(rec), +counts, swaps


# ---------------------------------------------------------------- the demos

F = collections.namedtuple("F", "pattern kind required who what")
PMOD = (F("pmod-before.txt", "text", False, "Kria", "`pmod_state.py` before the demo: every PMOD pin off"),
        F("pmod-after.txt", "text", False, "Kria", "`pmod_state.py` after it"),
        F("notes.txt", "text", False, "author", "the author's notes: what the meter showed, what no file records"))


def part(step, far):
    return (F("kria.log", "text", True, "Kria", f"`bench_parts.py run {step}`: the step's own lines, PASS or FAIL"),
            F("result.json", "record", True, "Kria", "the step's `--save` record: app, build identity, clock, " + far),
            F("markings.txt", "text", False, "author", "the part's markings, as read off it")) + PMOD


DEMOS = {
    "usb": ("USB device, a separate Linux PC as the host", ("protoemu3c48",), (
        F("kria-*.log", "text", True, "Kria", "`bringup_kria.py`, `usb_demo.py --external-host`, `usb_fs_data_demo.py --serve`"),
        F("pc-dmesg*.txt", "dmesg", True, "PC", "the PC's kernel log (`dmesg -w`), cut to the device's port"),
        F("pc-usbmon*.txt", "usbmon", False, "PC", "usbmon's text capture of the bus, cut to the device's transfers"),
        F("pc-uname.txt", "uname", False, "PC", "the PC's kernel release (`uname -r`)"),
        F("pc-*.txt", "text", True, "PC", "`usb_pc.py check`, `ep1`, `data`, `usb_stress.py`, `lsusb -v -d 1209:5634`"),
    ) + PMOD),
    "eth": ("10BASE-T, a Linux laptop's Ethernet port", ("protoemu3c12ma",), (
        F("kria-*.log", "text", True, "Kria", "`bench_eth.py run eth-tx` (and `eth-rx`): the steps' own lines"),
        F("tx.json", "record", True, "Kria", "eth-tx's `--save` record: app, build identity, frames sent"),
        F("rx.json", "record", False, "Kria", "eth-rx's `--save` record: the frames the chip received, FCS included"),
        F("eth-*.pcap", "pcap", True, "laptop", "the laptop's `tcpdump -w` capture, cut to the demo's frames"),
        F("eth-*.txt", "text", True, "laptop", "`ethtool`, `ethtool -S` before and after, `eth_laptop.py check` (and `send`, `compare`)"),
    ) + PMOD),
    "flash": ("SPI NOR flash (W25Q32JV / W25Q64JV)", ("protoemu3c", "protoemu3c48"),
              part("flash", "JEDEC ID, SFDP, and per sector the page read back")),
    "eeprom": ("I2C EEPROM (24LC256)", ("protoemu3c", "protoemu3c48"),
               part("eeprom", "the preset and SCL rate, and per page the bytes read back")),
    "onewire": ("DS18B20 1-Wire thermometer", ("protoemu3c", "protoemu3c48"),
                part("onewire", "the ROM and every scratchpad read")),
}


def match_files(session, files):
    """{file name: its F}, each name by the first pattern it fits; Refused for a name
    that fits none, a directory, or a required pattern with no file."""
    names = sorted(p.name for p in session.iterdir())
    got, stray = {}, []
    for n in names:
        f = next((f for f in files if fnmatch.fnmatchcase(n, f.pattern)), None)
        if f is None or not (session / n).is_file() or (session / n).is_symlink():
            stray.append(n)
        else:
            got[n] = f
    if stray:
        raise Refused(f"not collected, and nothing written: {stray} is not a file this demo takes "
                      f"(`list` gives the names). Move it out of {session.name}/ or rename it")
    missing = [f.pattern for f in files if f.required and f not in got.values()]
    if missing:
        raise Refused(f"missing from the session: {missing}")
    return got


# ---------------------------------------------------------------- identity

def find_build_info(app, rtl_revs, reports=None):
    """The committed build_info.json of this app's bitstream: its core count, clk_div
    and PMOD drive are the app's, and every RTL revision the session names is its."""
    reports = pathlib.Path(reports or ROOT / "fpga/kv260/reports")
    cores, clk_div = fabric_guard.APP_BUILD[app]
    drive = fabric_guard.APP_DRIVE.get(app, fabric_guard.PMOD_DRIVE_DEFAULT)
    fits = []
    for p in sorted(reports.glob("*/build_info.json")):
        b = json.loads(p.read_text())
        if (b.get("cores"), b.get("clk_div"), b.get("pmod_drive")) == (cores, clk_div, drive) \
                and all(str(b.get("rtl_rev", "")).startswith(r) for r in rtl_revs):
            fits.append(p)
    if len(fits) != 1:
        raise Refused(f"{len(fits)} build_info.json under {reports.name}/ fit {app} and the session's RTL "
                      f"revision(s) {sorted(rtl_revs)}: name the bitstream's with --build-info")
    return fits[0]


def identity(demo, records, logs, app, build_info, bitstream_sha256):
    """What ran: {"level", "model", "app", "rtl_rev", ...}, from the records, the logs'
    `RTL revision` lines and the bitstream's build_info.json; Refused when they disagree."""
    apps = {r.get("app") for r in records} | ({app} if app else set())
    if len(apps) != 1:
        raise Refused(f"the app: the records and --app give {sorted(map(str, apps))}; "
                      "one session is one app (with no record, pass --app)")
    app = apps.pop()
    if app not in DEMOS[demo][1]:
        raise Refused(f"{demo} runs on {' or '.join(DEMOS[demo][1])}, not {app}")
    models = {bool(r.get("model")) for r in records}
    if models == {True}:
        return {"model": True, "app": app, "level": "cycle model (a `--model` run: no board, model parts)"}
    if True in models:
        raise Refused("the session mixes --model records with board records")
    revs = {m for text in logs for m in re.findall(r"RTL revision ([0-9a-f]{7,40})\b", text)}
    revs |= {str(r["ident"]["rtl_rev"]) for r in records if isinstance(r.get("ident"), dict) and r["ident"].get("rtl_rev")}
    if not revs:
        raise Refused("no log line or record in the session names the bitstream's RTL revision "
                      "(bringup_kria.py, usb_demo.py and the bench steps all print it)")
    path = pathlib.Path(build_info) if build_info else find_build_info(app, revs)
    b = json.loads(path.read_text())
    cores, clk_div = fabric_guard.APP_BUILD[app]
    drive = fabric_guard.APP_DRIVE.get(app, fabric_guard.PMOD_DRIVE_DEFAULT)
    if (b.get("cores"), b.get("clk_div"), b.get("pmod_drive")) != (cores, clk_div, drive):
        raise Refused(f"{path.name} is not a build of {app} ({cores} cores, clk_div {clk_div}, {drive} mA)")
    bad = sorted(r for r in revs if not b["rtl_rev"].startswith(r))
    for r in records:
        ident = r.get("ident") or {}
        for key, theirs in (("digest", b.get("digest")), ("build_utc", b.get("build_utc")), ("clk_div", clk_div)):
            if key in ident and ident[key] != theirs:
                bad.append(f"{key} {ident[key]}")
        if ident.get("dirty"):
            bad.append("a dirty bitstream")
    if bad:
        raise Refused(f"the session names {bad}, which is not the build in {path.parent.name}/{path.name} "
                      f"(RTL revision {b['rtl_rev'][:12]}, digest {b.get('digest')})")
    sha = path.with_name("protoemu.bit.bin.sha256")
    if not bitstream_sha256 and sha.is_file():
        bitstream_sha256 = sha.read_text().split()[0]
    if bitstream_sha256 and not re.fullmatch(r"[0-9a-f]{64}", bitstream_sha256):
        raise Refused("--bitstream-sha256 is 64 hex digits")
    return {"model": False, "app": app, "level": "RTL in FPGA fabric (Kria KV260, 3.3 V LVCMOS33 pins); not silicon",
            "rtl_rev": b["rtl_rev"], "digest": b.get("digest"), "build_utc": b.get("build_utc"),
            "built_from": b.get("head"), "cores": cores, "clk_div": clk_div, "pmod_drive": drive,
            "mhz": 1200 / clk_div, "bitstream_sha256": bitstream_sha256, "build_info": f"{path.parent.name}/{path.name}"}


# ---------------------------------------------------------------- the README

def read_back(rec):
    """For a flash or EEPROM record: do the bytes it read back (read_hex) equal the
    seeded pattern of bench_parts.pattern? "yes", "NO" or "not recorded"."""
    res = rec.get("result") or {}
    rows = res.get("sectors") or res.get("pages") or []
    if not rows or "seed" not in res or any("read_hex" not in r for r in rows):
        return "not recorded"
    ok = all(bytes.fromhex(r["read_hex"]) == random.Random(f"{res['seed']}-{int(r['addr'], 16)}").randbytes(
        len(r["read_hex"]) // 2) for r in rows)
    return "yes" if ok else "NO"


def headline(rec):
    """One line of a record's figures, by step."""
    res, step = rec.get("result") or {}, rec.get("step")
    if "error" in res or "refused" in res or "stopped" in res:
        return str(res.get("error") or res.get("refused") or res.get("stopped"))
    if step == "flash":
        rows = res.get("sectors", [])
        return (f"JEDEC ID {res.get('jedec')} ({res.get('part')}), SFDP {str(res.get('sfdp'))[:8]}, SCK "
                f"{res.get('sck_hz', 0) / 1e6:.3f} MHz; {len(rows)} sectors: {sum(r['equal'] for r in rows)} of "
                f"{256 * len(rows)} programmed bytes read back equal; the bytes in the record equal the seeded "
                f"pattern: {read_back(rec)}")
    if step == "eeprom":
        rows = res.get("pages", [])
        return (f"{res.get('preset')} preset, CLKDIV {res.get('clkdiv')}, SCL {res.get('scl_hz', 0) / 1e3:.2f} kHz; "
                f"ACK at 0x50: {res.get('ack_0x50')}, at 0x51: {res.get('ack_0x51')}; {len(rows)} pages: "
                f"{sum(r['sequential_equal'] for r in rows)} of {64 * len(rows)} bytes read back equal; the bytes "
                f"in the record equal the seeded pattern: {read_back(rec)}; flagged replies: {res.get('flagged')}")
    if step == "onewire":
        conv = res.get("conversions", [])
        temps = [c["temp_c"] for c in conv] or [float("nan")]
        return (f"ROM {res.get('rom')} (CRC-8 {'good' if res.get('rom_crc_ok') else 'BAD'}); {len(conv)} conversions, "
                f"{sum(bool(c.get('crc_ok')) for c in conv)} scratchpads with a good CRC-8, "
                f"{min(temps):.4f} to {max(temps):.4f} C")
    if step == "eth-tx":
        return f"{res.get('frames')} frames sent over {res.get('seconds')} s, CLKDIV {res.get('clkdiv')}"
    if step == "eth-rx":
        return (f"{res.get('good')} laptop frames received with a good FCS, {res.get('other')} other records, "
                f"{res.get('short')} cut or short, in {res.get('rounds')} bursts")
    return ""


def verdicts(text):
    return [ln.strip() for ln in text.splitlines() if re.match(r"\s*(ALL PASS|PASS|FAILED|FAIL|REFUSED)\b", ln)]


def readme(demo, date, ident, items, records, argv):
    title = DEMOS[demo][0]
    out = [f"# {title}: {'cycle-model rehearsal' if ident['model'] else 'KV260 bench session'}, {date}", "",
           f"Evidence level: **{ident['level']}**.", ""]
    if ident["model"]:
        out += [f"A rehearsal of the collector on `--model` runs standing for app `{ident['app']}`: what answers the chip "
                "is a model written from the part's datasheet, not the part. No board was involved.", ""]
    else:
        sha = ident["bitstream_sha256"]
        out += ["| | |", "|---|---|", f"| App | `{ident['app']}` ({ident['cores']} cores, clk_div {ident['clk_div']}: "
                f"{ident['mhz']:g} MHz; PMOD drive {ident['pmod_drive']} mA) |",
                f"| RTL revision | `{ident['rtl_rev']}` |",
                f"| Bitstream build | digest `{ident['digest']}`, built {ident['build_utc']} UTC from `{ident['built_from']}` "
                f"(`fpga/kv260/reports/{ident['build_info']}`) |",
                f"| `protoemu.bit.bin` sha256 | {'`' + sha + '`' if sha else 'not recorded'} |", ""]
    out += ["## Results", ""]
    for rec in records:
        out.append(f"* `{rec.get('step')}`: **{'PASS' if rec.get('pass') else 'FAIL'}** by its record ({rec.get('utc')} UTC, "
                   f"clock {float(rec.get('f_clk') or 0) / 1e6:g} MHz). {headline(rec)}")
    for name, it in items.items():
        if it["kind"] == "text" and it["verdicts"]:
            out.append(f"* `{name}`: its verdict lines: " + "; ".join(f"`{v}`" for v in it["verdicts"][-4:]))
        if name.startswith("pmod-"):
            off = re.search(r"PMOD0 0{8} PMOD1 0{8}", it["text"]) is not None
            out.append(f"* `{name}`: every PMOD pin off: {'yes' if off else 'NO'}")
    if not any(n.startswith("pmod-") for n in items):
        out.append("* `pmod_state.py` before and after: not recorded")
    out += ["", "The verdicts are the scripts' own, copied from the files below; this page adds none.", "",
            "## Files", "", "| File | From | What | Removed before it was written |", "|---|---|---|---|"]
    for name, it in items.items():
        cut = [f"{n} {c}" for c, n in sorted(it["counts"].items())] + [f"{k} {v}" for k, v in it["stats"].items()]
        cut = ", ".join(cut) or "nothing"
        out.append(f"| `{name}` | {it['who']} | {it['what']} | {cut} |")
    out += ["", "Removed classes: `name` (the words given as private), `login` (ssh logins, email addresses), `host`, "
            "`mac`, `ipv4`, `ipv6`, `home` (home directories) and `serial`; `kept`/`dropped` count the lines or frames "
            "of a record cut to the demo's own device. The raw session files are not in the repository.", "",
            "Made by `fpga/kv260/host/bench_collect.py " + " ".join(argv) + "`.", "", "## sha256", "", "```"]
    out += [f"{hashlib.sha256(it['bytes']).hexdigest()}  {name}" for name, it in items.items()]
    return "\n".join(out + ["```", ""])


# ---------------------------------------------------------------- collect

def collect(demo, session, *, out=None, date=None, tag="", app=None, build_info=None, bitstream_sha256=None,
            usb_ports=(), private=None, keep_rom=False, say=print):
    """Read SESSION, clean it, check it, write the folder. Returns the folder's path.
    Refused (and nothing written) for a stray or missing file, an identity that
    doesn't hold together, an existing folder, or a leak that survived."""
    if demo not in DEMOS:
        raise Refused(f"no demo {demo}: {', '.join(DEMOS)}")
    session = pathlib.Path(session)
    if not session.is_dir():
        raise Refused(f"no session directory {session}")
    private = default_private() if private is None else list(private)
    files = match_files(session, DEMOS[demo][2])
    items, records, swaps = {}, [], {}
    for name, f in files.items():                      # the records first: a ROM's masked form is for the logs too
        if f.kind == "record":
            try:
                raw = json.loads((session / name).read_text())
            except ValueError as e:
                raise Refused(f"{name}: not JSON ({e})")
            rec, counts, sw = clean_record(raw, private, keep_rom)
            swaps.update(sw)
            records.append(rec)
            items[name] = dict(kind="record", text=json.dumps(rec, indent=1) + "\n", counts=counts, stats={})
    logs = []
    for name, f in files.items():
        raw = (session / name).read_bytes()
        stats = {}
        if f.kind == "record":
            continue
        if f.kind == "pcap":
            data, stats = pcap_filter(session / name)
            items[name] = dict(kind="pcap", bytes=data, text="", counts={}, stats=stats)
            continue
        text = as_text(raw)
        if f.kind == "dmesg":
            text, stats = dmesg_filter(text, usb_ports)
        elif f.kind == "usbmon":
            text, stats = usbmon_filter(text)
        elif f.kind == "uname":
            text = uname_release(text)
        elif f.who == "Kria" and f.kind == "text":
            logs.append(text)
        text, counts = redact(text, private, swaps)
        items[name] = dict(kind=f.kind, text=text, counts=counts, stats=stats)
    for name, it in items.items():
        it.update(who=files[name].who, what=files[name].what, verdicts=verdicts(it["text"]))
        it.setdefault("bytes", it["text"].encode())
    items = dict(sorted(items.items()))
    records.sort(key=lambda r: str(r.get("utc")))
    ident = identity(demo, records, logs, app, build_info, bitstream_sha256)
    date = date or (records[0].get("utc", "")[:10].replace("-", "") if records else "") or time.strftime("%Y%m%d", time.gmtime())
    if not re.fullmatch(r"20\d{6}", date) or (tag and not re.fullmatch(r"[a-z0-9-]+", tag)):
        raise Refused("--date is YYYYMMDD; --tag is lower-case letters, digits and dashes")
    argv = [demo, "SESSION", "--date", date] + (["--tag", tag] if tag else []) + (["--keep-rom"] if keep_rom else [])
    text = readme(demo, f"{date[:4]}-{date[4:6]}-{date[6:]}", ident, items, records, argv)
    found = {n: leaks(it["text"], private) for n, it in items.items()} | {"README.md": leaks(text, private)}
    found = {n: c for n, c in found.items() if c}
    if found:
        raise Refused(f"still private after cleaning, so nothing was written: {found}")
    folder = pathlib.Path(out or ROOT / "evidence") / (
        ("model-" if ident["model"] else "") + f"kv260-3core-{demo}-{date}" + (f"-{tag}" if tag else ""))
    if folder.exists():
        raise Refused(f"{folder} exists: remove it, or give this run a --tag")
    folder.mkdir(parents=True)
    for name, it in items.items():
        (folder / name).write_bytes(it["bytes"])
    (folder / "README.md").write_text(text)
    say(f"{folder}: README.md and {len(items)} files ({ident['level']})")
    say("read every file once before committing: the collector knows classes of private data, not all of it")
    return folder


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("demo", choices=["list"] + list(DEMOS))
    ap.add_argument("session", nargs="?")
    ap.add_argument("--out", help="where the folder goes (default: the checkout's evidence/)")
    ap.add_argument("--date", help="YYYYMMDD of the session (default: the record's, else today's, UTC)")
    ap.add_argument("--tag", default="", help="a suffix when one day has two sessions of a demo")
    ap.add_argument("--app", help="the app that ran (usb: its logs don't carry a record that names it)")
    ap.add_argument("--build-info", help="the bitstream's build_info.json (default: the one under fpga/kv260/reports that fits)")
    ap.add_argument("--bitstream-sha256", help="sha256 of protoemu.bit.bin, when no .sha256 file sits by build_info.json")
    ap.add_argument("--usb-port", action="append", default=[], help="usb: also keep this port's kernel lines (e.g. 3-2)")
    ap.add_argument("--private", action="append", help="a word to remove wherever it stands (repeatable; replaces the defaults)")
    ap.add_argument("--keep-rom", action="store_true", help="onewire: keep the sensor's 48-bit serial")
    a = ap.parse_args(argv)
    if a.demo == "list":
        for name, (title, apps, files) in DEMOS.items():
            print(f"== {name}: {title} (app {' or '.join(apps)}) -> evidence/kv260-3core-{name}-DATE/")
            for f in files:
                print(f"  {f.pattern:16} {'needed' if f.required else 'if any':7} {f.who:7} {f.what}")
        return 0
    try:
        if not a.session:
            raise Refused("give the session directory")
        collect(a.demo, a.session, out=a.out, date=a.date, tag=a.tag, app=a.app, build_info=a.build_info,
                bitstream_sha256=a.bitstream_sha256, usb_ports=a.usb_port, private=a.private, keep_rom=a.keep_rom)
    except Refused as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
