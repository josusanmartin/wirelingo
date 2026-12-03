#!/usr/bin/env python3
"""Wirelingo's autonomous USB device (firmware/usb_enum.pasm) on the Kria's own
USB-A port, through PMOD J2 (wiring and safety: fpga/kv260/README.md, "USB
device on the Kria's own USB port").

    sudo python3 fpga/kv260/host/usb_demo.py                # on the Kria, a 48 MHz app loaded
                                                            # (protoemu3c48, or protoemu48: 2 cores)
    sudo python3 fpga/kv260/host/usb_demo.py --dry-run      # no PMOD pin is touched
    python3 fpga/kv260/host/usb_demo.py --model             # cycle model, anywhere

With a separate Linux PC as the USB host (the cable to the PC, plus a GND wire;
docs/kv260-3core-bench.md, "USB with a separate Linux PC as the host"):

    sudo python3 fpga/kv260/host/usb_demo.py --speed low --external-host [--timeout 20]
    sudo python3 fpga/kv260/host/usb_demo.py --firmware ep1 --speed full --external-host --ep1-walk 3
    sudo python3 fpga/kv260/host/usb_demo.py --detach       # later: the hub sees a disconnect

--external-host runs board steps 1-4 as below, then does not watch the Kria's
kernel (it never sees a device on another computer): it waits --timeout
seconds with the host port idle, reads the chip's own state (address, F_CFG)
once, and leaves the device attached and running. The verdict is the PC's
(fpga/kv260/host/usb_pc.py check, dmesg, lsusb); the line printed here is the
chip's view. --firmware ep1 loads firmware/usb_enum_ep1 (v0.3: endpoint 1, an
interrupt IN of 2 bytes, [0] = P16..P23, so ui[4:0] in bits 4..0) instead of
usb_enum; --ep1-walk S then steps ui[4:0] through EP1_WALK from the PS GPIO,
S seconds each (no host-port access), while the PC runs `usb_pc.py ep1 --expect`.
--detach (a run of its own, the app still loaded): the PMOD pin that carries
uio1 is the pulled-up line at either speed; it is driven low (SE0) and core 0
stopped, as --stop does at the end of a run. That pin stays enabled (driven
low) after --detach exits: turn every pin off (`bench_parts.py off`, then
pmod_state.py showing 00000000) before touching the wiring.

Wiring (three connections, no GND, no VBUS; with a separate PC, a GND wire too):
D+ through 30-33 ohm to J2 silkscreen 1, D- through 30-33 ohm to silkscreen 3
(full speed's driver window is 28-44 ohm: 27 ohm alone is below it), 1.5 kohm
from D- to 3.3 V (low speed). In the scripts' Digilent numbering those are J2-1 and J2-2, i.e.
pmod[0] and pmod[1] if the header's columns run the way kv260.xdc assumes, or
pmod[3] and pmod[2] if they run the other way (the jumper loopback could not
tell): `detect` finds out from which pin carries the pull-up.

Steps on the board:
 1. identity and clock: the bitstream must be a 48 MHz build (clk_div 25), the
    measured clock within 0.1 % of 48 MHz;
 2. wiring check (`detect`): each top-row pin (silkscreen 1, 3, 5, 7) in turn is
    driven low for a few microseconds and released; the one that reads high
    right after is the pulled-up line (an open pin keeps its low charge). That
    tells the column order and whether the pull-up is on D- (low speed) or D+
    (full speed). Nothing else is driven; no pull-up found = stop, with a hint
    (if the 3.3 V and GND columns are the other way round, the resistor goes to
    GND and the device simply never attaches);
 3. soft detach: the pulled-up line is held low (SE0: the hub sees a
    disconnect) while core 0 is loaded with usb_enum, CRCCTRL and the line unit
    (pe.usbenum.load_writes) over the fabric SPI master;
 4. attach and start: the two PMOD pins are switched to uio0/uio1 (low speed:
    D+ = uio0, the line unit's pin, D- = uio1; full speed the other way round),
    which releases the pulled-up line (J: the hub sees a device), and core 0
    is started. That is the last access to the chip's host port;
 5. watch: the Kria's own kernel log (dmesg) and sysfs until the device with
    VID:PID 1209:5634 (pid.codes' test VID and the repository's placeholder PID;
    pe.usbdev.DEVICE_DESC) is configured (bConfigurationValue 1), or a timeout;
    verdict, the kernel's lines, `lsusb`;
 6. only then the chip's state over the host port (address in r3, F5 =
    configured). The device stays attached and running; --stop detaches it
    (holds the pulled-up line low with the core stopped) instead.

--model runs the host flow Linux uses (64-byte device descriptor read at
address 0, bus reset, SET_ADDRESS, descriptors, SET_CONFIGURATION) with the
independent host controller model pe.usbhost.ControlHost against the cycle
model, with the host transport refused after the start. The RTL of the whole
KV260 design runs this script's board steps 2-4 and the same flow on the PMOD
pads (fpga/kv260/sim, test_usb_demo).
"""
import argparse
import glob
import os
import re
import subprocess
import sys
import time

import pathlib
HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
for sub in ("tools", "tools/micropython", str(HERE)):
    p = sub if sub == str(HERE) else str(ROOT / sub)
    if p not in sys.path:
        sys.path.insert(0, p)

from pe import sim, usbdev, usbenum   # noqa: E402

VID, PID = 0x1209, 0x5634                  # pe.usbdev.DEVICE_DESC (placeholder PID)
FIRMWARE = {"usb_enum": ROOT / "firmware" / "usb_enum.pasm", "ep1": ROOT / "firmware" / "usb_enum_ep1.pasm"}
EP1_WALK = (0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F, 0x15, 0x0A, 0x00)   # ui[4:0], in order
F_NOMINAL = 48e6
UO0 = 8                                    # TT pin index of uo0 (kv260_top.v PMOD routing)
UIO0, UIO1 = 0, 1
# Physical wiring: D+ on silkscreen 1, D- on silkscreen 3 (J2-1, J2-2). Which
# pmod[] index those are depends on the column order.
WIRING = {"normal": {"D+": 0, "D-": 1}, "reversed": {"D+": 3, "D-": 2}}
SILK = {"normal": {0: 1, 1: 3, 2: 5, 3: 7}, "reversed": {3: 1, 2: 3, 1: 5, 0: 7}}
PULLUP = {"low": "D-", "full": "D+"}


class WiringError(Exception):
    pass


def line_map(speed, order):
    """PMOD pin -> TT pin. The line unit's pin (uio0) is D+ at low speed and D-
    at full speed; uio1 the other (so J, the idle state, is uio1 high)."""
    w = WIRING[order]
    if speed == "low":
        return {w["D+"]: UIO0, w["D-"]: UIO1}
    return {w["D-"]: UIO0, w["D+"]: UIO1}


def detect(spim, pe, reps=5, log=print):
    """Find the pulled-up line among the four top-row pins: pulse each low from
    uo0 (PIN_OUT 0) and read it right after release, `reps` times. Returns
    (order, line) with line 'D-' (low-speed wiring) or 'D+' (full speed)."""
    pe.write(sim.A_POUT, 0)
    high = {}
    for p in range(4):
        n = 0
        for _ in range(reps):
            spim.pmod({p: UO0})
            spim.pmod({})
            n += spim.pmod_in() >> p & 1
        high[p] = n
    log("  pins pulsed low then read (of %d): " % reps
        + ", ".join(f"pmod[{p}] {high[p]}" for p in range(4)))
    up = [p for p in range(4) if high[p] == reps]
    odd = [p for p in range(4) if 0 < high[p] < reps]
    if odd:
        raise WiringError(f"pmod{odd} read high only sometimes: a loose wire or an unexpected load")
    if not up:
        raise WiringError("no pulled-up pin: the 1.5k pull-up is missing, or its end is on GND "
                          "(the 3.3 V and GND columns would then be the other way round: move it to "
                          "the other left column), or D+/D- are not on silkscreen 1 and 3")
    if len(up) > 1:
        raise WiringError(f"several pulled-up pins {up}: only one line may have the 1.5k")
    p = up[0]
    for order, w in WIRING.items():
        for line, q in w.items():
            if q == p:
                log(f"  pull-up found on pmod[{p}] = silkscreen {SILK[order][p]}: columns {order}, "
                    f"it is {line} ({'low' if line == 'D-' else 'full'}-speed wiring)")
                return order, line
    raise WiringError(f"pull-up on pmod[{p}] = silkscreen {SILK['normal'][p]} or {SILK['reversed'][p]}, "
                      "which is neither D+ nor D- (expected on silkscreen 1 or 3)")


def assemble(speed, firmware="usb_enum"):
    """usb_enum or usb_enum_ep1 (same defines, same load: core 0 at 0)."""
    return usbenum.assemble(speed, FIRMWARE[firmware].read_text())


def prepare(board, spim, pe, speed="low", order=None, hold_s=0.5, log=print, firmware="usb_enum"):
    """Board steps 2-4 (module docstring): wiring check, soft detach, load,
    attach, start. The start is the last host-port access. Returns the order."""
    spim.pmod({})
    board.reset()
    pe.stop(3)
    found, line = detect(spim, pe, log=log)
    if line != PULLUP[speed]:
        raise WiringError(f"the pull-up is on {line}, which is {('full' if line == 'D+' else 'low')}-speed "
                          f"wiring; for {speed} speed it belongs on {PULLUP[speed]} (or pass --speed)")
    if order and order != found:
        raise WiringError(f"--order {order}, but the pull-up says {found}")
    order = found
    up = WIRING[order][PULLUP[speed]]
    spim.pmod({up: UO0})                              # SE0: the hub sees a disconnect
    log(f"  holding {PULLUP[speed]} (pmod[{up}]) low: detached")
    t0 = time.monotonic()
    prog = assemble(speed, firmware)
    from pe import host
    for addr, words in host.coalesce(usbenum.load_writes(prog, speed, start=False)):
        pe.write(addr, words)
    log(f"  loaded {FIRMWARE[firmware].stem} ({len(prog.words)} words, {speed} speed) into core 0, CRCCTRL, line unit")
    oe = board.pins()[2]
    if oe & 3:
        raise RuntimeError(f"uio_oe = 0x{oe:02X} before the start: the chip drives uio0/1")
    time.sleep(max(0.0, hold_s - (time.monotonic() - t0)))
    m = line_map(speed, order)
    spim.pmod(m)                                       # releases the pulled-up line: attach
    for addr, words in host.coalesce(host.start_writes(1)):
        pe.write(addr, words)                          # the last host-port access
    log("  attached: " + ", ".join(f"pmod[{p}] (silkscreen {SILK[order][p]}) = uio{t}" for p, t in sorted(m.items()))
        + "; core 0 started; host port idle from here on")
    return order


def detach(board, spim, pe, speed, order):
    """Stop the core and hold the pulled-up line low (the hub sees a disconnect)."""
    up = WIRING[order][PULLUP[speed]]
    pe.write(sim.A_POUT, 0)
    spim.pmod({up: UO0})
    pe.stop(1)


def pmod_map(spim):
    """pmod index -> TT pin of every enabled PMOD pin, as pe_spim's registers hold it."""
    from pe_spim import PMOD0, PMOD1
    v = spim.mem.rd(PMOD0) | spim.mem.rd(PMOD1) << 32
    return {p: (v >> 8 * p) & 31 for p in range(8) if (v >> 8 * p) & 0x80}


def detach_running(spim, pe, log=print):
    """--detach, after an earlier run left the device attached: the pin carrying uio1
    is the pulled-up line at either speed (line_map); hold it low, stop core 0.
    Returns the pin, or None (nothing on uio1: every PMOD pin disabled instead)."""
    m = pmod_map(spim)
    up = [p for p, t in m.items() if t == UIO1]
    pe.write(sim.A_POUT, 0)
    if len(up) != 1:
        spim.pmod({})
        pe.stop(1)
        log(f"  PMOD map {m}: no single pin on uio1, so no attached device here; every PMOD pin disabled, "
            "core 0 stopped")
        return None
    spim.pmod({up[0]: UO0})
    pe.stop(1)
    log(f"  pmod[{up[0]}] (the pulled-up line) held low: detached; core 0 stopped. It stays so until the "
        "app is reloaded or another run")
    return up[0]


def ep1_walk(board, hold_s, values=EP1_WALK, log=print, sleep=time.sleep):
    """Step ui[4:0] through `values` from the PS GPIO, hold_s each: no host-port access."""
    t0 = time.monotonic()
    for v in values:
        board.set_inputs(ui_low=v)
        log(f"  {time.monotonic() - t0:7.3f} s  {time.strftime('%H:%M:%S', time.gmtime())} UTC  ui[4:0] = 0x{v:02x}")
        sleep(hold_s)
    board.set_inputs(ui_low=0)


# ---------------------------------------------------------------- the host side (Linux)

USB_LINE = re.compile(r"^\[\s*([0-9.]+)\]\s+(.*)$")
INTERESTING = re.compile(r"\busb\b|hub|xhci|USB")


def kernel_log():
    """[(timestamp, text)] from dmesg."""
    out = subprocess.run(["dmesg"], capture_output=True, text=True, check=True).stdout
    lines = []
    for ln in out.splitlines():
        m = USB_LINE.match(ln)
        if m:
            lines.append((float(m.group(1)), m.group(2)))
    return lines


def sysfs_device(vid=VID, pid=PID):
    """The sysfs directory of the device, or None."""
    for d in glob.glob("/sys/bus/usb/devices/*"):
        try:
            v = open(os.path.join(d, "idVendor")).read().strip()
            p = open(os.path.join(d, "idProduct")).read().strip()
        except OSError:
            continue
        if int(v, 16) == vid and int(p, 16) == pid:
            return d
    return None


def sysfs_attr(d, name):
    try:
        return open(os.path.join(d, name)).read().strip()
    except OSError:
        return None


HINTS = [
    ("device descriptor read", "the device's answers don't arrive or don't decode: D+/D- swapped, the 27 ohm "
                               "resistors on the wrong lines, or the clock is not 48 MHz"),
    ("device not accepting address", "the device answered address 0 but not SET_ADDRESS's new address"),
    ("can't set config", "SET_CONFIGURATION failed"),
    ("Cannot enable", "the port reset failed: check the D+/D- wiring"),
    ("unable to enumerate", "the hub saw a device but enumeration failed (see the lines above)"),
]


def watch(t_start, timeout, speed, log=print):
    """Kernel log and sysfs until the device is configured or `timeout` s.
    Returns (ok, lines after t_start, sysfs dir)."""
    deadline = time.monotonic() + timeout
    seen = 0
    lines = []
    found_new = False
    while True:
        lines = [(t, s) for t, s in kernel_log() if t > t_start]
        for t, s in lines[seen:]:
            if INTERESTING.search(s):
                log(f"  [{t:12.6f}] {s}")
            if f"new {speed}-speed USB device" in s:
                found_new = True
        seen = len(lines)
        d = sysfs_device()
        if d and found_new and sysfs_attr(d, "bConfigurationValue") == "1":
            return True, lines, d
        if time.monotonic() > deadline:
            return False, lines, d
        time.sleep(0.2)


def verdict(ok, lines, d, speed):
    text = [s for _, s in lines]
    if ok:
        print(f"PASS: Linux enumerated {VID:04x}:{PID:04x} at {speed} speed and configured it "
              f"({os.path.basename(d)}: devnum {sysfs_attr(d, 'devnum')}, speed {sysfs_attr(d, 'speed')} Mbit/s, "
              f"bConfigurationValue {sysfs_attr(d, 'bConfigurationValue')}, bMaxPacketSize0 "
              f"{sysfs_attr(d, 'bMaxPacketSize0')}, bcdDevice {sysfs_attr(d, 'bcdDevice')})")
        for cmd in (["lsusb", "-d", f"{VID:04x}:{PID:04x}"], ["lsusb", "-t"]):
            try:
                r = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
                print(f"  $ {' '.join(cmd)}\n" + "".join(f"    {ln}\n" for ln in r.stdout.splitlines()), end="")
            except (OSError, subprocess.TimeoutExpired) as e:
                print(f"  {cmd[0]}: {e}")
        return
    print("FAIL: no configured %04x:%04x" % (VID, PID))
    if not any("USB device" in s for s in text):
        print("  the kernel logged no new USB device: the hub never saw the attach. Check the pull-up "
              "(on D-, to 3.3 V) and that the cable's D+/D- go to the Kria's USB-A port")
    for key, hint in HINTS:
        if any(key in s for s in text):
            print(f"  '{key}': {hint}")


def external(board, spim, pe, a, order, log=print, sleep=time.sleep):
    """--external-host after the attach: no kernel watch here; the host port stays idle
    for --timeout s (the ep1 walk, if asked, runs then: PS GPIO only); then one read
    of the chip's state. Returns the exit status: 0 if the chip says configured."""
    log(f"[external host] the PC is the host: run its checks now (usb_pc.py check, dmesg, lsusb). "
        f"Host port idle for {a.timeout:.0f} s")
    t0 = time.monotonic()
    if a.ep1_walk is not None:
        log(f"[ep1 walk] ui[4:0] through {' '.join(f'{v:02x}' for v in EP1_WALK)}, {a.ep1_walk:g} s each "
            f"(on the PC: usb_pc.py ep1 --expect {','.join(f'{v:02x}' for v in EP1_WALK)})")
        ep1_walk(board, a.ep1_walk, log=log, sleep=sleep)
    sleep(max(0.0, a.timeout - (time.monotonic() - t0)))
    st = usbenum.state(pe.read)
    log(f"[chip] over the host port: address {st['address']}, configured {st['configured']}, "
        f"pending address {st['pending_address']}, stalled {st['stalled']}")
    if a.stop:
        detach(board, spim, pe, a.speed, order)
        log(f"  --stop: core 0 stopped, {PULLUP[a.speed]} held low (detached)")
    else:
        log("  left running and attached; `usb_demo.py --detach` detaches it")
    ok = st["configured"] and st["address"] != 0
    log(f"{'PASS' if ok else 'FAIL'} (chip view: {'configured' if ok else 'not configured'}); "
        "the verdict that counts is the PC's")
    return 0 if ok else 1


# ---------------------------------------------------------------- simulation paths

EP1_CONFIG_DESC = bytes([
    9, 2, 25, 0, 1, 1, 0, 0x80, 50,
    9, 4, 0, 0, 1, 0xFF, 0, 0, 0,
    7, 5, 0x81, 3, 8, 0, 10,
])


def linux_flow(h, addr=7, config_desc=None):
    """The control transfers Linux's hub driver makes for a new device ("new
    scheme"), as h (pe.usbhost.ControlHost or a subclass) runs them: the 64-byte
    device descriptor read at address 0, a bus reset, SET_ADDRESS, the device
    descriptor, the configuration's header, all of it, SET_CONFIGURATION 1.
    Returns the device descriptor."""
    want_cfg = usbdev.CONFIG_DESC if config_desc is None else config_desc
    dev = h.get_descriptor(0, 1, 64)
    assert dev == usbdev.DEVICE_DESC, dev.hex()
    h.bus_reset()
    h.control_write(0, bytes([0x00, 5, addr, 0, 0, 0, 0, 0]))
    assert h.get_descriptor(addr, 1, 18) == usbdev.DEVICE_DESC
    cfg = h.get_descriptor(addr, 2, 9)
    assert cfg == want_cfg[:9], cfg.hex()
    assert h.get_descriptor(addr, 2, cfg[2]) == want_cfg
    h.control_write(addr, bytes([0x00, 9, 1, 0, 0, 0, 0, 0]))
    assert h.control_read(addr, bytes([0x80, 8, 0, 0, 0, 0, 1, 0])) == b"\x01"   # GET_CONFIGURATION
    return dev


def run_model(ppm=0.0, speed="low", firmware="usb_enum"):
    """The cycle model: load, start, then linux_flow with every host-transport
    operation refused. Honors both `speed` ('low'|'full') and `firmware`."""
    from pe import usb
    from pe.modelhost import ModelHost
    from pe.usbfs import FsControlHost
    from pe.usbhost import ControlHost
    source = FIRMWARE[firmware].read_text()
    mh = ModelHost(ncores=3, nbanks=3)
    mh.apply(usbenum.load_writes(usbenum.assemble(speed, source), speed))
    mh.pull_up = 0b10                                   # 1.5k on uio1 (D- low speed, D+ full speed)
    mh.step(100)
    if speed == "low":
        h = ControlHost(mh, ppm=ppm)
    else:
        h = FsControlHost(mh, ppm=ppm, ipd_bits=2.0, ack_bits=2.0)
    saved = {op: getattr(mh, op) for op in ("write", "read", "apply", "snap", "commit")}

    def refuse(op):
        def f(*a, **kw):
            raise AssertionError(f"host transport used after the start: {op}")
        return f
    for op in saved:
        setattr(mh, op, refuse(op))
    linux_flow(h, config_desc=EP1_CONFIG_DESC if firmware == "ep1" else usbdev.CONFIG_DESC)
    if firmware == "ep1":
        mh.ui = 0x15
        mh.step(20)
        h._send(usb.token(usb.PID_IN, 7, 1))
        pkt = h._response()
        assert pkt is not None and (pkt[0] & 0x0F) == usb.PID_DATA0 and pkt[1] == 0x15, pkt
        h._send(usb.handshake(usb.PID_ACK))
        h.gap()
    for op, f in saved.items():
        setattr(mh, op, f)
    st = usbenum.state(mh.read)
    return h, st, mh.chip.cycle


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--speed", choices=("low", "full"), default="low")
    ap.add_argument("--order", choices=("normal", "reversed"), help="column order (default: detected)")
    ap.add_argument("--timeout", type=float, default=20.0, help="seconds to wait for the kernel")
    ap.add_argument("--stop", action="store_true", help="detach (hold the pulled-up line low) and stop at the end")
    ap.add_argument("--dry-run", action="store_true",
                    help="identity, clock, load and start with NO PMOD pin enabled, then stop")
    ap.add_argument("--model", action="store_true", help="cycle model only (no hardware)")
    ap.add_argument("--firmware", choices=sorted(FIRMWARE), default="usb_enum",
                    help="usb_enum, or ep1: usb_enum_ep1 (v0.3 chips: interrupt IN endpoint 1 reporting pins)")
    ap.add_argument("--external-host", action="store_true",
                    help="the USB host is another computer: no Kria kernel watch; wait --timeout s, read the "
                         "chip's state, leave it attached; the verdict is the PC's")
    ap.add_argument("--ep1-walk", type=float, metavar="S",
                    help="with --firmware ep1: step ui[4:0] through EP1_WALK, S seconds each, after the attach")
    ap.add_argument("--detach", action="store_true",
                    help="only detach a device an earlier run left attached (pulled-up line low, core 0 stopped)")
    a = ap.parse_args()
    if a.ep1_walk is not None and a.firmware != "ep1":
        ap.error("--ep1-walk needs --firmware ep1")
    if a.detach and (a.dry_run or a.model or a.stop):
        ap.error("--detach is a run of its own")

    if a.model:
        ppms = (0, 15000, -15000) if a.speed == "low" else (0, 2500, -2500)
        for ppm in ppms:
            h, st, cyc = run_model(ppm, speed=a.speed, firmware=a.firmware)
            ok = st == dict(address=7, configured=True, pending_address=False, stalled=False)
            ta = [x[1] if isinstance(x, tuple) else x for x in h.turnarounds] if h.turnarounds else [0.0]
            print(f"[model {a.firmware}/{a.speed}, clock offset {ppm / 1e4:+.2f} %] {len(h.log)} transactions, "
                  f"{cyc} cycles ({cyc / 48e3:.2f} ms at 48 MHz), turnaround {min(ta):.2f}-{max(ta):.2f}; "
                  f"chip state {st}: {'PASS' if ok else 'FAIL'}")
            if not ok:
                sys.exit(1)
        print("PASS (model)")
        return

    from pe_kria import Board
    from pe_spim import Spim
    from pe_lab import Lab
    lab = Lab()
    ident = lab.identity()
    if a.detach:                                       # no reset: it would release the line to J
        board = Board()
        spim = Spim()
        spim.div, spim.quad = 1, False
        spim.select(fabric=True)
        pe = board.protoemu()
        pe.transport = spim
        print("[detach]")
        detach_running(spim, pe)
        sys.exit(0)
    lab.mode(Lab.GPIO)
    print(f"[identity] RTL revision {ident['rtl_rev'][:12]}{' DIRTY' if ident['dirty'] else ''}, "
          f"clk_div {ident['clk_div']}, built {ident['build_utc']} UTC")
    if ident["clk_div"] != 25:
        sys.exit(f"FAIL: this bitstream runs protoemu at 1200/{ident['clk_div']} MHz; USB needs the 48 MHz "
                 "build (clk_div 25). Load it one command at a time, reading what each prints:\n"
                 "  sudo xmutil unloadapp\n  sudo xmutil loadapp protoemu3c48\n  sudo xmutil listapps\n"
                 "and run nothing unless the table shows protoemu3c48 as its one active row (protoemu48: the "
                 "2-core chip)")
    board = Board()
    board.reset()
    f = board.clk_hz()
    print(f"[clock] protoemu clk measured {f / 1e6:.4f} MHz")
    if abs(f - F_NOMINAL) > 1e-3 * F_NOMINAL:
        sys.exit("FAIL: clock more than 0.1 % from 48 MHz")
    spim = Spim()
    spim.div, spim.quad = 1, False
    spim.select(fabric=True)
    pe = board.protoemu()
    pe.transport = spim
    if not sim.known_id(pe.read(sim.A_ID)):
        sys.exit("FAIL: chip ID over the fabric master")

    if a.dry_run:
        spim.pmod({})
        board.reset()
        board.set_inputs(uio=0x02)                     # undriven uio pads: J (uio1 high, uio0 low)
        prog = assemble(a.speed, a.firmware)
        from pe import host
        for addr, words in host.coalesce(usbenum.load_writes(prog, a.speed)):
            pe.write(addr, words)
        time.sleep(0.2)
        _, _, oe, _ = board.pins()
        ctrl = pe.read(sim.A_CTRL)
        st = usbenum.state(pe.read)
        pe.stop(3)
        board.set_inputs(uio=0xFF)
        ok = ctrl & 1 and not oe & 3 and not st["configured"] and st["address"] == 0
        print(f"[dry run] {FIRMWARE[a.firmware].stem} loaded ({len(prog.words)} words) and started with every "
              f"PMOD pin disabled: "
              f"CTRL 0x{ctrl:03X}, uio_oe 0x{oe:02X} (idle bus: the device never drives), state {st}; "
              f"PMOD {spim.mem.rd(0x8020):08X} {spim.mem.rd(0x8024):08X}; core stopped")
        print("PASS (dry run)" if ok else "FAIL (dry run)")
        sys.exit(0 if ok else 1)

    print("[wiring]")
    try:
        before = kernel_log()
        t_before = before[-1][0] if before else 0.0
        order = prepare(board, spim, pe, a.speed, a.order, firmware=a.firmware)
    except WiringError as e:
        spim.pmod({})
        print(f"  {e}\nFAIL (wiring): every PMOD pin disabled, the core not started")
        sys.exit(2)
    if a.external_host:
        sys.exit(external(board, spim, pe, a, order))
    print(f"[kernel] waiting up to {a.timeout:.0f} s for {VID:04x}:{PID:04x} (no host-port access meanwhile)")
    ok, lines, d = watch(t_before, a.timeout, a.speed)
    verdict(ok, lines, d, a.speed)
    st = usbenum.state(pe.read)                        # after the verdict: the chip's view
    print(f"[chip] after the verdict, over the host port: address {st['address']}, configured {st['configured']}, "
          f"pending address {st['pending_address']}, stalled {st['stalled']}")
    if a.stop:
        detach(board, spim, pe, a.speed, order)
        print(f"  --stop: core 0 stopped, {PULLUP[a.speed]} held low (detached) until the app is reloaded")
    else:
        print("  left running and attached (--stop detaches)")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
