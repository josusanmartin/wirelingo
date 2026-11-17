#!/usr/bin/env python3
"""The PC side of the USB demos, for a Linux PC (not the Kria) that is the USB host
of the chip RTL in the KV260's fabric. One file, Python 3 standard library only:
copy it anywhere, or run it from a clone of the repository. It reads sysfs and
talks to the device through usbfs (/dev/bus/usb), as root.

    sudo python3 usb_pc.py check [--wait 30]            # is 1209:5634 there, configured, at which speed?
    sudo python3 usb_pc.py ep1 --seconds 40 [--expect 00,01,02,04,08,10,1f,15,0a,00]
    sudo python3 usb_pc.py data [--sizes 8,64,256,1024,4096] [--rounds 20] [--seed 1]

check  waits up to --wait seconds for the device, then prints what sysfs says
       (speed, bConfigurationValue, devnum, bcdUSB, bMaxPacketSize0, bcdDevice)
       and its port path: how many hubs sit between it and the root port.
       Exit 0 = configured (bConfigurationValue 1).
ep1    firmware/usb_enum_ep1 (the Kria side: usb_demo.py --firmware ep1
       --external-host --ep1-walk S). Claims interface 0 and reads interrupt IN
       endpoint 0x81 (2 bytes: [0] = P16..P23, ui[4:0] in bits 4..0; [1] = V0..V7)
       for --seconds, printing every change. With --expect, the ui[4:0] values the
       Kria steps through, in order: they must appear in that order (other values
       may come between, e.g. while a GPIO write lands). Exit 0 = no read error
       and, with --expect, the whole sequence seen.
data   firmware/usb_fs_dev with pe.usbfsdata's loopback device software (the Kria
       side: usb_fs_data_demo.py --serve S). Vendor control transfers: random bytes
       out (bmRequestType 0x40, bRequest 0x10), the same length back (0xC0, 0x11),
       compared; the same requests, seed and output lines as usb_fs_data_demo.py's
       Linux client on the Kria. Exit 0 = every round trip equal.

Nothing here writes outside the device's own usbfs node. The output names only
the device's own bus position (e.g. 3-2), no other device on the PC.
"""
import argparse
import ctypes
import errno
import fcntl
import glob
import os
import random
import sys
import time

VID, PID = 0x1209, 0x5634                 # pe.usbdev.DEVICE_DESC (pid.codes test VID, placeholder PID)
REQ_WRITE, REQ_READ = 0x10, 0x11          # pe.usbfsdata
EP1_IN = 0x81
SYS = "/sys/bus/usb/devices"


class CtrlTransfer(ctypes.Structure):
    _fields_ = [("bRequestType", ctypes.c_uint8), ("bRequest", ctypes.c_uint8),
                ("wValue", ctypes.c_uint16), ("wIndex", ctypes.c_uint16),
                ("wLength", ctypes.c_uint16), ("timeout", ctypes.c_uint32),
                ("data", ctypes.c_void_p)]


class BulkTransfer(ctypes.Structure):
    _fields_ = [("ep", ctypes.c_uint), ("len", ctypes.c_uint), ("timeout", ctypes.c_uint),
                ("data", ctypes.c_void_p)]


def _ioc(direction, nr, size):
    """Linux's _IOC for usbfs ('U'): direction 1 write, 2 read, 3 both."""
    return (direction << 30) | (size << 16) | (ord("U") << 8) | nr


USBDEVFS_CONTROL = _ioc(3, 0, ctypes.sizeof(CtrlTransfer))       # 0xC0185500 on 64-bit
USBDEVFS_BULK = _ioc(3, 2, ctypes.sizeof(BulkTransfer))          # 0xC0185502 on 64-bit
USBDEVFS_CLAIMINTERFACE = _ioc(2, 15, ctypes.sizeof(ctypes.c_uint))
USBDEVFS_RELEASEINTERFACE = _ioc(2, 16, ctypes.sizeof(ctypes.c_uint))


def attr(d, name):
    try:
        with open(os.path.join(d, name)) as f:
            return f.read().strip()
    except OSError:
        return None


def find(sys_root=SYS):
    """The sysfs directory of 1209:5634, or None."""
    for d in sorted(glob.glob(os.path.join(sys_root, "*"))):
        v, p = attr(d, "idVendor"), attr(d, "idProduct")
        if v and p and (int(v, 16), int(p, 16)) == (VID, PID):
            return d
    return None


def node(d):
    return "/dev/bus/usb/%03d/%03d" % (int(attr(d, "busnum")), int(attr(d, "devnum")))


def hubs_between(name):
    """Hubs between a device and its root port, from its sysfs name: 3-2 is on a root
    port, 1-1.4 behind one hub (USB's own naming: bus-port.port...)."""
    return name.split("-", 1)[1].count(".")


def wait_for(seconds, sys_root=SYS, sleep=time.sleep, now=time.monotonic):
    end = now() + seconds
    while True:
        d = find(sys_root)
        if d and attr(d, "bConfigurationValue") == "1" or now() >= end:
            return d
        sleep(0.2)


def describe(d):
    name = os.path.basename(d)
    lines = [f"device {VID:04x}:{PID:04x} at {name} ({node(d)})"]
    for a in ("speed", "bConfigurationValue", "version", "bMaxPacketSize0", "bcdDevice", "bNumConfigurations"):
        lines.append(f"  {a}: {attr(d, a)}")
    n = hubs_between(name)
    lines.append(f"  port path {name}: " + ("on a root port, no hub between" if n == 0 else
                                             f"behind {n} hub(s): full and low speed go through a "
                                             f"transaction translator if a hub is high speed"))
    return lines


def cmd_check(a):
    d = wait_for(a.wait)
    if d is None:
        print(f"FAIL: no {VID:04x}:{PID:04x} after {a.wait:g} s (dmesg shows what the PC's hub saw)")
        return 1
    for ln in describe(d):
        print(ln)
    ok = attr(d, "bConfigurationValue") == "1"
    print("PASS: configured" if ok else "FAIL: present but not configured")
    return 0 if ok else 1


# ---------------------------------------------------------------- ep1

def claim(fd, interface=0, ioctl=fcntl.ioctl):
    ioctl(fd, USBDEVFS_CLAIMINTERFACE, ctypes.c_uint(interface))


def release(fd, interface=0, ioctl=fcntl.ioctl):
    ioctl(fd, USBDEVFS_RELEASEINTERFACE, ctypes.c_uint(interface))


def read_in(fd, ep, n, timeout_ms, ioctl=fcntl.ioctl):
    """One IN transfer (usbfs's BULK ioctl also serves interrupt endpoints: the kernel
    picks the pipe from the endpoint's type). Returns the bytes."""
    buf = ctypes.create_string_buffer(n)
    got = ioctl(fd, USBDEVFS_BULK, BulkTransfer(ep, n, timeout_ms, ctypes.addressof(buf)))
    return buf.raw[:got]


def in_order(seen, expect):
    """True if `expect` appears in `seen` in order (a subsequence)."""
    it = iter(seen)
    return all(any(v == e for v in it) for e in expect)


def ep1_session(fd, seconds, interval_s=0.01, ioctl=fcntl.ioctl, now=time.monotonic, sleep=time.sleep, out=print):
    """Reads EP 0x81 for `seconds`. Returns (ui values in the order they changed, reads, errors)."""
    claim(fd, 0, ioctl)
    seq, last, reads, errors = [], None, 0, {}
    t0 = now()
    try:
        while now() - t0 < seconds:
            try:
                b = read_in(fd, EP1_IN, 2, 200, ioctl)
                reads += 1
            except OSError as e:
                name = errno.errorcode.get(e.errno, str(e.errno))
                errors[name] = errors.get(name, 0) + 1
                if errors[name] <= 3:
                    out(f"  {now() - t0:7.3f} s  read error {name}")
                sleep(interval_s)
                continue
            if len(b) != 2:
                errors["short"] = errors.get("short", 0) + 1
                continue
            v = (b[0] & 0x1F, b[1])
            if v != last:
                out(f"  {now() - t0:7.3f} s  ui[4:0] = 0x{v[0]:02x}  V0-V7 = 0x{v[1]:02x}  (byte 0 = 0x{b[0]:02x})")
                seq.append(v[0])
                last = v
            sleep(interval_s)
    finally:
        release(fd, 0, ioctl)
    return seq, reads, errors


def cmd_ep1(a):
    d = wait_for(a.wait)
    if d is None or attr(d, "bConfigurationValue") != "1":
        print(f"FAIL: {VID:04x}:{PID:04x} not configured (run `check` first)")
        return 1
    for ln in describe(d):
        print(ln)
    fd = os.open(node(d), os.O_RDWR)
    try:
        print(f"[ep1] reading endpoint 0x81 for {a.seconds:g} s")
        seq, reads, errors = ep1_session(fd, a.seconds)
    finally:
        os.close(fd)
    print(f"[ep1] {reads} reads, errors {errors or 'none'}; ui[4:0] values in order: "
          + " ".join(f"{v:02x}" for v in seq))
    ok = not errors and reads > 0
    if a.expect:
        want = [int(x, 16) for x in a.expect.split(",")]
        got = in_order(seq, want)
        print(f"  expected in order {' '.join(f'{v:02x}' for v in want)}: {'seen' if got else 'NOT seen'}")
        ok = ok and got
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


# ---------------------------------------------------------------- data

def control(fd, request_type, request, data=None, length=0, timeout_ms=5000, ioctl=fcntl.ioctl):
    n = len(data) if data is not None else length
    buf = ctypes.create_string_buffer(data, max(n, 1)) if data else ctypes.create_string_buffer(max(n, 1))
    got = ioctl(fd, USBDEVFS_CONTROL, CtrlTransfer(request_type, request, 0, 0, n, timeout_ms, ctypes.addressof(buf)))
    return buf.raw[:got]


def data_session(fd, sizes, rounds, seed, ioctl=fcntl.ioctl, now=time.monotonic, out=print):
    """usb_fs_data_demo.client's round trips (without its no-data requests). Returns the exit status."""
    rng = random.Random(seed)
    status = 0
    for size in sizes:
        bad = 0
        t0 = now()
        for _ in range(rounds):
            data = rng.randbytes(size)
            control(fd, 0x40, REQ_WRITE, data=data, ioctl=ioctl)
            bad += control(fd, 0xC0, REQ_READ, length=size, ioctl=ioctl) != data
        dt = max(now() - t0, 1e-9)
        out(f"  {size:5d} B x {rounds}: {rounds - bad} of {rounds} equal, "
            f"{2 * size * rounds / dt / 1e3:.1f} kB/s both ways together")
        status |= bad != 0
    return status


def cmd_data(a):
    d = wait_for(a.wait)
    if d is None or attr(d, "bConfigurationValue") != "1":
        print(f"FAIL: {VID:04x}:{PID:04x} not configured (the Kria side must be serving: usb_fs_data_demo.py --serve)")
        return 1
    for ln in describe(d):
        print(ln)
    fd = os.open(node(d), os.O_RDWR)
    try:
        print("[data] random bytes out and back (the throughput is the Kria's Python service loop, not the chip)")
        status = data_session(fd, [int(s) for s in a.sizes.split(",")], a.rounds, a.seed)
    except OSError as e:
        print(f"  transfer failed: {errno.errorcode.get(e.errno, e.errno)} ({os.strerror(e.errno)})")
        status = 1
    finally:
        os.close(fd)
    print("PASS" if status == 0 else "FAIL")
    return status


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--wait", type=float, default=0, help="seconds to wait for the device to be configured")
    e = sub.add_parser("ep1")
    e.add_argument("--seconds", type=float, default=30)
    e.add_argument("--expect", help="comma-separated hex ui[4:0] values that must appear in this order")
    e.add_argument("--wait", type=float, default=10)
    d = sub.add_parser("data")
    d.add_argument("--sizes", default="8,64,256,1024,4096")
    d.add_argument("--rounds", type=int, default=20)
    d.add_argument("--seed", type=int, default=1)
    d.add_argument("--wait", type=float, default=10)
    a = ap.parse_args(argv)
    return {"check": cmd_check, "ep1": cmd_ep1, "data": cmd_data}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
