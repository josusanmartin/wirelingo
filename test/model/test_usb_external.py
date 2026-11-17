"""USB with a separate Linux PC as the host: usb_demo.py's
--external-host, --firmware ep1, --ep1-walk and --detach, and usb_pc.py, the
PC's standard-library side. The chip is the cycle model with the independent
host controller models of test_usb_autonomous; the PC's usbfs ioctls are faked
on top of that host model, so usb_pc.py's request layout is exercised as it
would reach the kernel. Model evidence only: no PC, no board."""
import ast
import ctypes
import pathlib
import sys
import types

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
sys.path.insert(0, str(HOST))
import pe_spim  # noqa: E402
import usb_demo  # noqa: E402
import usb_fs_data_demo  # noqa: E402
import usb_pc  # noqa: E402
from pe import host, sim, usbenum  # noqa: E402
from test_usb_autonomous import TransportIdle  # noqa: E402
from test_usb_enum_ep1 import configure, device  # noqa: E402


# ---------------------------------------------------------------- usb_pc.py's usbfs layer

@pytest.mark.parametrize("name", ["usb_pc.py", "usb_stress.py"])
def test_the_pc_side_is_standard_library_only(name):
    tree = ast.parse((HOST / name).read_text())
    mods = {a.name.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
    mods |= {n.module.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
    assert mods <= set(sys.stdlib_module_names), mods - set(sys.stdlib_module_names)


@pytest.mark.skipif(ctypes.sizeof(ctypes.c_void_p) != 8, reason="the constants below are the 64-bit ones")
def test_usbfs_request_numbers_are_linuxs():
    # linux/usbdevice_fs.h on a 64-bit kernel: _IOWR('U', 0/2, ...), _IOR('U', 15/16, unsigned int)
    assert usb_pc.USBDEVFS_CONTROL == 0xC0185500 == __import__("usb_stress").USBDEVFS_CONTROL
    assert usb_pc.USBDEVFS_BULK == 0xC0185502
    assert (usb_pc.USBDEVFS_CLAIMINTERFACE, usb_pc.USBDEVFS_RELEASEINTERFACE) == (0x8004550F, 0x80045510)


def test_in_order_and_hub_count():
    assert usb_pc.in_order([0, 1, 1, 3, 2, 4], [0, 1, 2, 4]) and not usb_pc.in_order([0, 2, 1], [0, 1, 2])
    assert usb_pc.in_order([], []) and not usb_pc.in_order([1], [1, 1])
    assert usb_pc.hubs_between("3-2") == 0 and usb_pc.hubs_between("1-1.4") == 1 and usb_pc.hubs_between("2-1.3.1") == 2


def fake_sysfs(tmp_path, config="1", name="1-1.4"):
    root = tmp_path / "sys"
    for d, vid, pid in (("usb1", "1d6b", "0002"), (name, "1209", "5634"), ("1-1.2", "046d", "c52b")):
        (root / d).mkdir(parents=True)
        for k, v in dict(idVendor=vid, idProduct=pid, busnum="1", devnum="7", speed="12",
                         bConfigurationValue=config, version=" 1.10", bMaxPacketSize0="8", bcdDevice="0001",
                         bNumConfigurations="1").items():
            (root / d / k).write_text(v + "\n")
    return str(root)


def test_check_names_only_our_device(tmp_path):
    root = fake_sysfs(tmp_path)
    d = usb_pc.find(root)
    assert pathlib.Path(d).name == "1-1.4" and usb_pc.node(d) == "/dev/bus/usb/001/007"
    text = "\n".join(usb_pc.describe(d))
    assert "1209:5634 at 1-1.4" in text and "behind 1 hub(s)" in text and "speed: 12" in text
    assert "046d" not in text and "1-1.2" not in text
    assert usb_pc.wait_for(0, fake_sysfs(tmp_path / "b", config="")) is not None   # present, not configured
    assert usb_pc.find(str(tmp_path / "none")) is None


# ---------------------------------------------------------------- endpoint 1 on the model, read as the PC reads it

class ModelUsbfs:
    """fcntl.ioctl for one usbfs node, answered by the host controller model on the
    cycle model: BULK on 0x81 is an IN to endpoint 1 at `addr` (toggle tracked)."""

    def __init__(self, h, addr):
        self.h, self.addr, self.toggle, self.calls = h, addr, 0, []

    def __call__(self, fd, req, arg):
        self.calls.append(req)
        if req in (usb_pc.USBDEVFS_CLAIMINTERFACE, usb_pc.USBDEVFS_RELEASEINTERFACE):
            assert isinstance(arg, ctypes.c_uint) and arg.value == 0
            return 0
        assert req == usb_pc.USBDEVFS_BULK and isinstance(arg, usb_pc.BulkTransfer)
        assert (arg.ep, arg.len) == (0x81, 2) and arg.timeout > 0
        data = self.h.data_in(self.addr, self.toggle, endp=1)
        self.toggle ^= 1
        ctypes.memmove(arg.data, data, len(data))
        return len(data)


@pytest.mark.parametrize("speed", ["low", "full"])
def test_ep1_walk_reaches_the_pc(speed):
    """The Kria's walk (PS GPIO into ui[4:0], no host-port access) and the PC's reads of
    endpoint 0x81, interleaved: every walk value reaches the PC, in order."""
    mh, h = device(speed)
    seen = []
    with TransportIdle(mh):
        configure(h, 7)
        fs = ModelUsbfs(h, 7)
        board = types.SimpleNamespace(set_inputs=lambda ui_low=None, uio=None: setattr(mh, "ui", ui_low))

        def pc_reads(_s):                               # the walk's hold time: the PC reads meanwhile
            mh.step(20)                                 # through the input synchronizer
            for _ in range(3):
                b = usb_pc.read_in(3, 0x81, 2, 200, ioctl=fs)
                seen.append(b[0] & 0x1F)
        log = []
        usb_demo.ep1_walk(board, 1.0, log=log.append, sleep=pc_reads)
    assert usb_pc.in_order(seen, usb_demo.EP1_WALK)
    assert [ln.split("ui[4:0] = ")[1] for ln in log] == [f"0x{v:02x}" for v in usb_demo.EP1_WALK]
    assert usbenum.state(mh.read)["configured"]


def test_ep1_session_prints_changes_claims_and_releases():
    script = [b"\x00\x00", b"\x00\x00", b"\x81\x00", b"\x82\x05", OSError(110, "timeout"), b"\x82\x05", b"\x9f\x05"]
    calls, t = [], [0.0]

    def ioctl(fd, req, arg):
        calls.append(req)
        if req == usb_pc.USBDEVFS_BULK:
            r = script.pop(0) if script else b"\x9f\x05"
            if isinstance(r, Exception):
                raise r
            ctypes.memmove(arg.data, r, len(r))
            return len(r)
        return 0

    def sleep(s):
        t[0] += 1
    out = []
    seq, reads, errors = usb_pc.ep1_session(3, 8.5, ioctl=ioctl, now=lambda: t[0], sleep=sleep, out=out.append)
    assert seq == [0x00, 0x01, 0x02, 0x1F] and errors == {"ETIMEDOUT": 1} and reads == 8
    assert calls[0] == usb_pc.USBDEVFS_CLAIMINTERFACE and calls[-1] == usb_pc.USBDEVFS_RELEASEINTERFACE
    assert any("V0-V7 = 0x05" in ln for ln in out)


# ---------------------------------------------------------------- the data client: the same requests as the Kria's

def test_usb_pc_data_sends_what_the_kria_client_sends(monkeypatch):
    """usb_pc.data_session and usb_fs_data_demo.client (the Kria's Linux client, which
    the 2026-10-30 board run used), on an echoing fake usbfs: the same control
    transfers, in the same order, the same seed, and both PASS."""
    def recorder(log):
        buf = {}

        def ioctl(fd, req, x):
            assert req == usb_pc.USBDEVFS_CONTROL
            data = ctypes.string_at(x.data, x.wLength)
            log.append((x.bRequestType, x.bRequest, x.wLength, data if x.bRequestType == 0x40 else None))
            if x.bRequestType == 0x40:
                buf["last"] = data
                return x.wLength
            ctypes.memmove(x.data, buf["last"], x.wLength)
            return x.wLength
        return ioctl
    pc, kria = [], []
    assert usb_pc.data_session(3, [8, 64, 1024], 3, 1, ioctl=recorder(pc), out=lambda *a: None) == 0
    monkeypatch.setattr(usb_fs_data_demo.fcntl, "ioctl", recorder(kria))
    monkeypatch.setattr(usb_fs_data_demo.os, "open", lambda *a: 3)
    monkeypatch.setattr(usb_fs_data_demo.os, "close", lambda fd: None)
    monkeypatch.setattr(usb_fs_data_demo.os, "sched_setaffinity", lambda *a: None)
    monkeypatch.setattr(usb_fs_data_demo.usb_stress, "find", lambda: "/dev/bus/usb/001/007")
    assert usb_fs_data_demo.client([8, 64, 1024], 3, 1) == 0
    assert pc == kria and len(pc) == 18
    assert (usb_pc.REQ_WRITE, usb_pc.REQ_READ) == (usb_fs_data_demo.usbfsdata.REQ_WRITE,
                                                   usb_fs_data_demo.usbfsdata.REQ_READ)
    assert (usb_pc.VID, usb_pc.PID) == (usb_demo.VID, usb_demo.PID)


# ---------------------------------------------------------------- usb_demo.py's board side, on fakes

class FakeMem:
    def __init__(self):
        self.r = {pe_spim.VERSION: pe_spim.VERSION_VALUE, pe_spim.PMOD0: 0, pe_spim.PMOD1: 0}

    def rd(self, off):
        return self.r.get(off, 0)

    def wr(self, off, v):
        self.r[off] = v


class FakePE:
    def __init__(self, read=None):
        self.ops = []
        self._read = read

    def write(self, addr, words, fixed=False):
        self.ops.append(("write", addr, words))

    def read(self, addr, n=1, fixed=False):
        return self._read(addr) if self._read else 0

    def stop(self, mask):
        self.ops.append(("stop", mask))


@pytest.mark.parametrize("speed,order", [("low", "normal"), ("full", "normal"), ("full", "reversed")])
def test_detach_finds_the_pulled_up_line_from_the_pmod_map(speed, order):
    spim = pe_spim.Spim(FakeMem())
    spim.pmod(usb_demo.line_map(speed, order))          # what the attach left
    pe = FakePE()
    up = usb_demo.detach_running(spim, pe, log=lambda *a: None)
    assert up == usb_demo.WIRING[order][usb_demo.PULLUP[speed]]
    assert usb_demo.pmod_map(spim) == {up: usb_demo.UO0}
    assert pe.ops == [("write", sim.A_POUT, 0), ("stop", 1)]


def test_detach_with_nothing_attached_disables_every_pin():
    spim = pe_spim.Spim(FakeMem())
    spim.pmod({0: usb_demo.UO0})
    pe, log = FakePE(), []
    assert usb_demo.detach_running(spim, pe, log=log.append) is None
    assert usb_demo.pmod_map(spim) == {} and ("stop", 1) in pe.ops and "no single pin on uio1" in log[0]


@pytest.mark.parametrize("firmware", ["usb_enum", "ep1"])
def test_prepare_loads_the_asked_firmware(monkeypatch, firmware):
    monkeypatch.setattr(usb_demo, "detect", lambda spim, pe, log=print: ("normal", "D+"))
    spim = pe_spim.Spim(FakeMem())
    pe = FakePE()
    board = types.SimpleNamespace(reset=lambda: None, pins=lambda: (0, 0, 0, 1))
    usb_demo.prepare(board, spim, pe, "full", hold_s=0, log=lambda *a: None, firmware=firmware)
    prog = usb_demo.assemble("full", firmware)
    want = host.coalesce(usbenum.load_writes(prog, "full", start=False))
    got = [(a, w) for op, a, w in [o for o in pe.ops if o[0] == "write"]]
    assert all(x in got for x in want)
    assert len(prog.words) == (256 if firmware == "ep1" else len(usbenum.assemble("full").words))
    assert usb_demo.pmod_map(spim) == usb_demo.line_map("full", "normal")


@pytest.mark.parametrize("configured", [True, False])
def test_external_reports_the_chips_view_and_leaves_it_attached(configured):
    mh, h = device("full")
    if configured:
        with TransportIdle(mh):
            configure(h, 7)
    pe = FakePE(read=mh.read)
    a = types.SimpleNamespace(timeout=20, ep1_walk=None, stop=False, speed="full")
    slept, log = [], []
    rc = usb_demo.external(None, None, pe, a, "normal", log=log.append, sleep=slept.append)
    assert rc == (0 if configured else 1)
    assert slept and slept[-1] <= 20 and not pe.ops            # no write: left attached, running
    text = "\n".join(log)
    assert f"configured {configured}" in text and "usb_demo.py --detach" in text
    assert ("PASS (chip view: configured)" in text) == configured


def test_ep1_walk_needs_ep1_and_detach_runs_alone():
    import subprocess
    for argv, why in ((["--ep1-walk", "2"], "--ep1-walk needs --firmware ep1"),
                      (["--detach", "--stop"], "--detach is a run of its own")):
        r = subprocess.run([sys.executable, str(HOST / "usb_demo.py"), *argv], capture_output=True, text=True)
        assert r.returncode == 2 and why in r.stderr, r.stderr


# ---------------------------------------------------------------- usb_fs_data_demo --serve's configured state

@pytest.mark.parametrize("requests,want", [
    ([], False),
    (["0005050000000000", "0009010000000000"], True),
    (["0005050000000000", "0009010000000000", "4010000000000800", "c011000000000800"], True),
    (["0005050000000000", "0009010000000000", "0009000000000000"], False),       # SET_CONFIGURATION 0 later
    (["0005050000000000", "0009010000000000", "0009020000000000"], False),       # an unknown configuration
    (["0009000000000000", "0009010000000000"], True),
    (["0009010000000000", "0005070000000000"], False),                           # re-enumerating
    (["0009010000000100"], False),                                               # wIndex not 0: not the same request
])
def test_serve_configured_follows_the_latest_set_configuration(requests, want):
    """Verifier 112 finding 5: a later SET_CONFIGURATION 0 or 2 de-configures."""
    assert usb_fs_data_demo.configured(types.SimpleNamespace(requests=requests)) is want
