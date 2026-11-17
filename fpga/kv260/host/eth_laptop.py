#!/usr/bin/env python3
"""The laptop side of the 10BASE-T demos (bench_eth.py on the Kria): any Linux, one
file, Python 3 standard library only. The laptop's Ethernet port (or a USB adapter)
is on ONE patch cable to the chip's RJ45 breakout and nothing else: never a switch,
router, wall socket or PoE injector.

    python3 eth_laptop.py recipe --iface IF            # the capture commands, printed; runs nothing
    sudo python3 eth_laptop.py send --iface IF --seconds 120 [--gap-us 1000]
    python3 eth_laptop.py check eth-tx.pcap [--expect 600]       # the chip's frames in a capture
    python3 eth_laptop.py compare rx.json eth-sent.pcap          # what the chip received vs what was sent
    python3 eth_laptop.py filter in.pcap out.pcap                # only the two demo MACs: for publishing

recipe   the commands for the capture: NetworkManager off on IF (no DHCP, mDNS or
         hostname on this link), link up, ethtool before/after, tcpdump of the
         demo MACs only.
send     frames for the chip's receiver (bench_eth.py's eth-rx): broadcast, source
         LAPTOP_MAC (locally administered), ethertype 0x88B5, 62 bytes before the
         FCS the NIC appends, so 66 on the wire: 22 words of 24 bits exactly, the
         receive record's unit. The payload carries a sequence number in ASCII and
         no zero byte, and a salt byte is chosen so that no 24-bit word of the
         frame, FCS included, is all zeros: the Kria's blind burst can't tell such
         a word from an empty FIFO. Refuses a wireless interface, one with an
         IPv4 or an IPv6 default route, an IPv4 address or a global IPv6
         address, no carrier, or a speed other than 10 (the chip's link pulses
         give carrier at 10 Mbit/s); each check refuses when it can't tell. A
         laptop with IPv6 disabled has no /proc/net/ipv6_route, so send refuses
         there: enable IPv6 (the interface still gets no global address while
         NetworkManager leaves it alone).
check    frames from CHIP_MAC with ethertype 0x88B5 in a classic pcap (tcpdump -w):
         their payloads (bench_eth.tx_frame's), sequence numbers, missing ones,
         and, when the capture kept the FCS (ethtool -K IF rx-fcs on), each FCS
         against zlib's CRC-32. Exit 0 = at least 99 % of --expect frames, every
         payload right, no FCS wrong.
compare  bench_eth.py eth-rx's --save file (the runner's record, frames under
         "result") against the laptop's own capture of
         its sends: each frame the chip received (FCS included) must equal a sent
         frame plus zlib's FCS. A frame whose sequence number is not in the
         capture (sent outside it) is counted apart; one that isn't send's
         layout is different. Exit 0 = at least 10 equal, none different.
filter   copies only frames whose source or destination is one of the two demo
         MACs and whose ethertype is 0x88B5: nothing else the laptop said.

Evidence level: this is the far end of RTL in FPGA fabric (the KV260), not silicon.
"""
import argparse
import json
import pathlib
import socket
import struct
import subprocess
import sys
import time
import zlib

CHIP_MAC = bytes.fromhex("02574c000002")       # bench_eth.CHIP_MAC (as hw_day's)
LAPTOP_MAC = bytes.fromhex("02574c000001")     # locally administered, unicast
BROADCAST = b"\xff" * 6
ETHERTYPE = 0x88B5                             # IEEE local experimental
TX_TAG = b"WIRELINGO 3C ETH "                  # bench_eth.tx_frame's payload start
RX_TAG = b"WIRELINGO LAPTOP "
RX_LEN = 62                                    # + 4 FCS = 66 bytes = 22 x 24 bits
NET = "/sys/class/net"


def mac(b):
    return ":".join(f"{x:02x}" for x in b)


def fcs(body):
    return struct.pack("<I", zlib.crc32(body))


def zero_word(wire):
    """True if a 24-bit receive word (bits 24k..24k+23 of the frame, LSB-first bytes:
    bytes 3k..3k+2) is all zeros, or a final partial word is."""
    return any(not any(wire[i:i + 3]) for i in range(0, len(wire), 3))


def rx_frame(seq):
    """The frame `send` sends (without the FCS the NIC appends): no zero byte in the
    payload, and a salt (the last byte) such that no receive word, FCS included, is 0."""
    head = BROADCAST + LAPTOP_MAC + struct.pack(">H", ETHERTYPE) + RX_TAG + b"%06d " % (seq % 1000000)
    fill = bytes(((i * 11) & 255) | 1 for i in range(RX_LEN - 1 - len(head)))
    for salt in range(1, 256):
        body = head + fill + bytes([salt])
        if not zero_word(body + fcs(body)):
            return body
    raise ValueError("no salt avoids a zero word")       # never: 255 tries at about 2**-24 each


def parse_rx_seq(body):
    i = len(BROADCAST + LAPTOP_MAC) + 2
    if body[i:i + len(RX_TAG)] != RX_TAG:
        return None
    try:
        return int(body[i + len(RX_TAG):i + len(RX_TAG) + 6])
    except ValueError:
        return None


# ---------------------------------------------------------------- the interface

def read(path):
    try:
        return pathlib.Path(path).read_text().strip()
    except OSError:
        return None


def default_route_on(iface, route="/proc/net/route"):
    """An IPv4 default route (destination 00000000) on the interface? True when the
    table can't be read."""
    try:
        lines = pathlib.Path(route).read_text().splitlines()[1:]
    except OSError:
        return True
    return any(x.split()[0] == iface and x.split()[1] == "00000000" for x in lines if x.split())


def default_route6_on(iface, route6="/proc/net/ipv6_route"):
    """An IPv6 default route (::/0) on the interface? Each line of /proc/net/ipv6_route:
    destination (32 hex digits), its prefix length (hex), source, its prefix length,
    next hop, metric, refcount, use, flags, device. True when the table can't be read."""
    try:
        lines = pathlib.Path(route6).read_text().splitlines()
    except OSError:
        return True
    for x in lines:
        t = x.split()
        if len(t) >= 10 and t[9] == iface and t[0] == "0" * 32 and t[1] == "00":
            return True
    return False


def addr_on(iface, family, scope=None, run=subprocess.run):
    """Any address of `family` ("4" or "6") on the interface, from `ip -<family> -o addr`
    (with `scope`, only that scope, e.g. global)? True when it can't tell: `ip`
    missing, failing or slow."""
    cmd = ["ip", f"-{family}", "-o", "addr", "show", "dev", iface] + (["scope", scope] if scope else [])
    try:
        r = run(cmd, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return True                                  # can't tell: refuse
    if r.returncode != 0:
        return True
    return (" inet6 " if family == "6" else " inet ") in f" {r.stdout} "


def ipv4_on(iface):
    return addr_on(iface, "4")


def ipv6_global_on(iface, run=subprocess.run):
    """A global IPv6 address (link-local fe80:: ones are on every interface with IPv6 up)."""
    return addr_on(iface, "6", scope="global", run=run)


def refuse_iface(iface, net=NET, route="/proc/net/route", route6="/proc/net/ipv6_route", has_ipv4=ipv4_on,
                 has_ipv6=ipv6_global_on):
    """The reason this interface may not send, or None. Each check fails closed."""
    d = pathlib.Path(net) / iface
    if not d.is_dir():
        return f"no interface {iface}"
    if (d / "wireless").exists() or (d / "phy80211").exists():
        return f"{iface} is wireless: the demo is one patch cable to the chip"
    if default_route_on(iface, route):
        return f"{iface} carries an IPv4 default route (or the table can't be read): it is on a network"
    if default_route6_on(iface, route6):
        return f"{iface} carries an IPv6 default route (or the table can't be read): it is on a network"
    if has_ipv4(iface):
        return (f"{iface} has an IPv4 address (or `ip` can't tell): take it out of NetworkManager first "
                f"(nmcli device set {iface} managed no; sudo ip addr flush dev {iface})")
    if has_ipv6(iface):
        return (f"{iface} has a global IPv6 address (or `ip` can't tell): it is on a network; take it out "
                f"of NetworkManager first")
    if read(d / "carrier") != "1":
        return f"{iface} has no carrier: the chip's link pulses aren't reaching it (is bench_eth.py running?)"
    if read(d / "speed") != "10":
        return (f"{iface} reads speed {read(d / 'speed')}, not 10: the chip gives only 10BASE-T link pulses, "
                f"so this link is to something else")
    return None


def link_line(iface, net=NET):
    d = pathlib.Path(net) / iface
    g = lambda n: read(d / n) or "-"            # noqa: E731
    return (f"carrier {g('carrier')} speed {g('speed')} duplex {g('duplex')} rx {g('statistics/rx_packets')} "
            f"errors {g('statistics/rx_errors')} crc {g('statistics/rx_crc_errors')} "
            f"frame {g('statistics/rx_frame_errors')}")


def cmd_send(a):
    why = refuse_iface(a.iface)
    if why:
        print(f"REFUSED: {why}", file=sys.stderr)
        return 2
    print(f"[send] {a.iface}: {link_line(a.iface)}")
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
    s.bind((a.iface, 0))
    n, end = 0, time.monotonic() + a.seconds
    while time.monotonic() < end:
        s.send(rx_frame(n))
        n += 1
        t0 = time.monotonic()
        while time.monotonic() - t0 < a.gap_us / 1e6:
            pass
    s.close()
    print(f"{n} frames sent from {mac(LAPTOP_MAC)} (sequence 0..{n - 1}); {link_line(a.iface)}")
    return 0


def cmd_recipe(a):
    i = a.iface
    flt = f"ether proto 0x88b5 and (ether host {mac(CHIP_MAC)} or ether host {mac(LAPTOP_MAC)})"
    for c in (f"nmcli device set {i} managed no        # no DHCP, mDNS or hostname on this link",
              f"sudo ip addr flush dev {i}",
              f"sudo ip link set {i} up",
              f"sudo ethtool -K {i} rx-fcs on rx-all on   # optional, driver-dependent: keeps the FCS, passes bad frames",
              f"ethtool {i} | tee eth-ethtool.txt           # Speed: 10Mb/s, Duplex: Half, Link detected: yes",
              f"ethtool -S {i} > eth-stats-before.txt",
              f"sudo tcpdump -i {i} -n -e -w eth-capture.pcap '{flt}'   # Ctrl-C when the Kria is done",
              f"ethtool -S {i} > eth-stats-after.txt",
              "python3 eth_laptop.py check eth-capture.pcap --expect 600",
              f"nmcli device set {i} managed yes       # afterwards"):
        print(c)
    return 0


# ---------------------------------------------------------------- pcaps

def read_pcap(path):
    """[(seconds, frame bytes)] from a classic pcap, LINKTYPE_ETHERNET (tcpdump -w)."""
    data = pathlib.Path(path).read_bytes()
    if len(data) < 24:
        raise ValueError(f"{path}: not a pcap")
    magic = data[:4]
    order = {b"\xd4\xc3\xb2\xa1": "<", b"\xa1\xb2\xc3\xd4": ">", b"\x4d\x3c\xb2\xa1": "<",
             b"\xa1\xb2\x3c\x4d": ">"}.get(magic)
    if order is None:
        raise ValueError(f"{path}: not a classic pcap (pcapng? write it with tcpdump -w, or editcap -F pcap)")
    nano = magic in (b"\x4d\x3c\xb2\xa1", b"\xa1\xb2\x3c\x4d")
    if struct.unpack(order + "I", data[20:24])[0] != 1:
        raise ValueError(f"{path}: not an Ethernet capture")
    out, i = [], 24
    while i + 16 <= len(data):
        sec, frac, incl, _ = struct.unpack(order + "IIII", data[i:i + 16])
        out.append((sec + frac / (1e9 if nano else 1e6), data[i + 16:i + 16 + incl]))
        i += 16 + incl
    return out, data[:24]


def write_pcap(path, header, records):
    order = "<" if header[:4] in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1") else ">"
    nano = header[:4] in (b"\x4d\x3c\xb2\xa1", b"\xa1\xb2\x3c\x4d")
    with open(path, "wb") as f:
        f.write(header)
        for t, fr in records:
            sec = int(t)
            frac = round((t - sec) * (1e9 if nano else 1e6))
            f.write(struct.pack(order + "IIII", sec, frac, len(fr), len(fr)) + fr)


def ours(fr):
    return len(fr) >= 14 and fr[12:14] == struct.pack(">H", ETHERTYPE) and \
        (fr[6:12] in (CHIP_MAC, LAPTOP_MAC) or fr[:6] in (CHIP_MAC, LAPTOP_MAC))


def chip_frame_check(fr):
    """(sequence or None, 'ok' / what is wrong, FCS state: 'good', 'BAD' or 'absent')."""
    if fr[:6] != BROADCAST or fr[6:12] != CHIP_MAC or fr[12:14] != struct.pack(">H", ETHERTYPE):
        return None, "not the chip's broadcast", "absent"
    body, state = fr, "absent"
    if len(fr) == 64:                            # FCS kept (rx-fcs on): the chip's frames are 60 + 4
        body, state = fr[:60], "good" if fr[60:] == fcs(fr[:60]) else "BAD"
    elif len(fr) != 60:
        return None, f"length {len(fr)}", state
    i = 14
    if body[i:i + len(TX_TAG)] != TX_TAG:
        return None, "payload tag", state
    try:
        seq = int(body[i + len(TX_TAG):i + len(TX_TAG) + 4])
    except ValueError:
        return None, "sequence field", state
    want = tx_payload(seq)
    return seq, ("ok" if body[14:] == want else "payload bytes"), state


def tx_payload(seq):
    """bench_eth.tx_frame's 46 payload bytes (kept equal by a test)."""
    return (TX_TAG + b"%04d " % (seq % 10000)).ljust(46, b".")


def cmd_check(a):
    recs, _ = read_pcap(a.pcap)
    seqs, bad, fcs_states = [], {}, {"good": 0, "BAD": 0, "absent": 0}
    for _, fr in recs:
        if fr[6:12] != CHIP_MAC:
            continue
        seq, what, state = chip_frame_check(fr)
        fcs_states[state] += 1
        if what != "ok":
            bad[what] = bad.get(what, 0) + 1
            continue
        seqs.append(seq)
    uniq = sorted(set(seqs))
    print(f"{a.pcap}: {len(recs)} frames; from {mac(CHIP_MAC)}: {len(seqs) + sum(bad.values())}, "
          f"{len(seqs)} with the right payload ({len(uniq)} distinct sequence numbers), wrong: {bad or 'none'}")
    print(f"  FCS in the capture: {fcs_states['good']} good, {fcs_states['BAD']} wrong, "
          f"{fcs_states['absent']} not kept (the NIC dropped it; a bad one would not appear at all then)")
    ok = not bad and not fcs_states["BAD"] and bool(seqs)
    if a.expect:
        missing = [s for s in range(a.expect) if s not in set(seqs)]
        print(f"  of {a.expect} sent: {a.expect - len(missing)} seen, missing {missing[:20]}"
              f"{' ...' if len(missing) > 20 else ''}")
        ok = ok and a.expect - len(missing) >= 0.99 * a.expect
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def cmd_compare(a):
    got = json.loads(pathlib.Path(a.rx_json).read_text())
    if "frames" not in got:                      # bench_eth.py run eth-rx --save: the runner's record
        got = got.get("result", {})
    recs, _ = read_pcap(a.pcap)
    sent = {}
    for _, fr in recs:
        if fr[6:12] == LAPTOP_MAC:
            body = fr[:RX_LEN]
            seq = parse_rx_seq(body)
            if seq is not None:
                sent.setdefault(seq, body)
    equal, different, unknown = 0, 0, 0
    for f in got.get("frames", []):
        fr = bytes.fromhex(f["hex"])
        seq = parse_rx_seq(fr)
        if seq is None:                          # not send's layout: bytes changed on the way
            different += 1
            continue
        if seq not in sent:                      # sent before the capture started, or after it ended
            unknown += 1
            continue
        if fr == sent[seq] + fcs(sent[seq]) and f.get("fcs_good"):
            equal += 1
        else:
            different += 1
    print(f"{a.rx_json}: {len(got.get('frames', []))} good-FCS frames from the chip; {equal} equal to a sent "
          f"frame + its FCS, {different} different, {unknown} not in the laptop's capture "
          f"({len(sent)} sent frames there)")
    ok = equal >= 10 and not different
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def cmd_filter(a):
    recs, header = read_pcap(a.pcap)
    keep = [(t, fr) for t, fr in recs if ours(fr)]
    write_pcap(a.out, header, keep)
    print(f"{a.out}: {len(keep)} of {len(recs)} frames kept (ethertype 0x88b5, {mac(CHIP_MAC)} or {mac(LAPTOP_MAC)})")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("recipe")
    r.add_argument("--iface", default="IF")
    s = sub.add_parser("send")
    s.add_argument("--iface", required=True)
    s.add_argument("--seconds", type=float, default=60)
    s.add_argument("--gap-us", type=float, default=1000)
    c = sub.add_parser("check")
    c.add_argument("pcap")
    c.add_argument("--expect", type=int, help="frames the Kria sent (sequence 0..N-1)")
    m = sub.add_parser("compare")
    m.add_argument("rx_json")
    m.add_argument("pcap")
    f = sub.add_parser("filter")
    f.add_argument("pcap")
    f.add_argument("out")
    a = ap.parse_args(argv)
    try:
        return {"recipe": cmd_recipe, "send": cmd_send, "check": cmd_check, "compare": cmd_compare,
                "filter": cmd_filter}[a.cmd](a)
    except ValueError as e:
        print(f"FAIL: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
