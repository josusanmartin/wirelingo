"""usb_fs_data_demo's board path (main, attach, run, the forked Linux client,
usb_demo.detach) on a fake board that logs every operation with the pid that
made it, and real signals (verifier 048). Only the demo's own process may
ever touch the board: the client child, which inherits the board's mapping,
must not, even when a signal reaches the whole process group (a terminal
Ctrl-C, an ssh hangup)."""
import os
import pathlib
import signal
import subprocess
import sys
import time

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
DRIVER = r'''
import os, pathlib, signal, sys, time, types
host, tools, log = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path[:0] = [host, tools]
from pe import sim

def note(op):
    with open(log, "a") as f:
        f.write(f"{os.getpid()} {op}\n")

class FakePE:
    transport = None
    def read(self, addr, *a, **k):
        return sim.ID_VALUE if addr == sim.A_ID else 0
    def write(self, addr, data):
        note(f"pe.write {addr:#x} {data}")
    def push(self, core, word):
        note(f"pe.push {core}")
    def pop_all(self, core):
        return []
    def stop(self, mask):
        note(f"pe.stop {mask}")

class FakeBoard:
    def reset(self):
        note("board.reset")
    def protoemu(self):
        return FakePE()
    def clk_hz(self):
        return 48e6

class FakeLab:
    GPIO = 1
    def identity(self):
        note("lab.identity")
        time.sleep(float(os.environ.get("LAB_DELAY", "0")))
        return {"clk_div": 25, "rtl_rev": "fake00000000"}
    def mode(self, m):
        pass

class FakeSpim:
    div = quad = None
    def select(self, fabric):
        pass
    def pmod(self, d):
        note(f"spim.pmod {d}")
    def pmod_in(self):                     # every pin reads low: no pull-up
        return 0

sys.modules["pe_kria"] = types.SimpleNamespace(Board=FakeBoard)
sys.modules["pe_lab"] = types.SimpleNamespace(Lab=FakeLab)
sys.modules["pe_spim"] = types.SimpleNamespace(Spim=FakeSpim)
import usb_fs_data_demo as d
os.sched_setaffinity = lambda *a: None
dev = pathlib.Path(log).parent / "dev"
dev.mkdir(exist_ok=True)
(dev / "bConfigurationValue").write_text("0\n" if os.environ.get("NOT_CONFIGURED") else "1\n")
d.usb_demo.sysfs_device = lambda *a, **k: str(dev)      # Linux has configured it (or never does)
detects = []
real_detect = d.usb_demo.detect

def detect(spim, pe):                      # each attach's wiring check; SLOW_DETECT=k: the k-th one hangs;
    detects.append(1)                      # NO_PULLUP=k: the k-th is the real check, and finds no pull-up
    note(f"usb_demo.detect {len(detects)}")
    if os.environ.get("SLOW_DETECT") == str(len(detects)):
        time.sleep(60)
    if os.environ.get("NO_PULLUP") == str(len(detects)):
        return real_detect(spim, pe)
    return "normal", "D+"
d.usb_demo.detect = detect

def fake_client(*a):
    note(f"client SIGINT={signal.getsignal(signal.SIGINT)!r}")
    time.sleep(60)
    return 0
real_client, d.client = d.client, fake_client
raises = os.environ.get("CLIENT_RAISES")
if raises:                                 # a client() that raises in the child; its exit status logged
    def raising_client(*a):
        note("client start")
        if raises == "stop":               # the one exception main() catches, and then cleans up after
            raise d.Stop("SIGTERM", signal.SIGTERM)
        d.usb_stress.find = lambda: None   # no device: the real client's os.open(None) raises TypeError
        return real_client(*a)
    d.client = raising_client
    real_waitpid = os.waitpid
    def waitpid(pid, flags):
        got, st = real_waitpid(pid, flags)
        if got:
            note(f"client exit {os.waitstatus_to_exitcode(st)}")
        return got, st
    os.waitpid = waitpid
if os.environ.get("FORK_SIGNAL"):          # a SIGTERM that lands between the fork and the unblock
    real_fork = os.fork
    def fork():
        pid = real_fork()
        if pid:
            os.kill(os.getpid(), signal.SIGTERM)     # blocked here: pending until fork_client unblocks
        return pid
    os.fork = fork
reap = os.environ.get("REAP_STOP")         # "done" or "limit", ":signal" or ":raise": a SIGINT just after run()
if reap or os.environ.get("SERVICE_RAISES"):   # reaps the client (verifier 054); every reap and kill logged
    real_waitpid, real_kill = os.waitpid, os.kill
    hit = []
    def waitpid(pid, flags):
        got, st = real_waitpid(pid, flags)
        if got:
            note(f"client reaped {got}")
        if reap and got and not hit and (flags == os.WNOHANG) == reap.startswith("done"):
            hit.append(1)                  # the first reap on that path only
            if reap.endswith(":signal"):   # a real one, as from a group Ctrl-C: Stop where Python handles it
                real_kill(os.getpid(), signal.SIGINT)
            else:                          # a Stop raised right there, whatever the mask
                raise d.Stop("SIGINT", signal.SIGINT)
        return got, st
    def kill(pid, sig):
        if os.environ.get("SERVICE_RAISES") and sig == 9:  # a SIGINT just before kill_client's kill
            real_kill(os.getpid(), signal.SIGINT)
        note(f"client kill {pid} {sig}")
        return real_kill(pid, sig)
    os.waitpid, os.kill = waitpid, kill
if reap and reap.startswith("done"):       # the client ends at once, so run()'s poll reaps it
    d.client = lambda *a: 0
if os.environ.get("SERVICE_RAISES"):       # run() fails (an SPI error, say) while the client runs
    real_service = d.usbfsdata.LoopbackDevice.service
    def service(self, *a):
        if d.LIVE["client"]:
            raise RuntimeError("the SPI port failed")
        return real_service(self, *a)
    d.usbfsdata.LoopbackDevice.service = service
serve_at = os.environ.get("SERVE_CONFIG_AT")   # --serve: the k-th service() call sees SET_CONFIGURATION 1
if serve_at:
    real_service = d.usbfsdata.LoopbackDevice.service
    calls = []
    def service(self, *a):
        calls.append(1)
        if len(calls) == int(serve_at):
            note("service: SET_ADDRESS 5, SET_CONFIGURATION 1")
            self.requests += ["0005050000000000", "0009010000000000"]
            self.address = 5
        return real_service(self, *a)
    d.usbfsdata.LoopbackDevice.service = service
sys.argv = ["usb_fs_data_demo.py", "--sizes", "8", "--rounds", "1", "--attaches", os.environ.get("ATTACHES", "1"),
            "--timeout", os.environ.get("TIMEOUT", "30"), "--limit", os.environ.get("LIMIT", "300")]
sys.argv += os.environ.get("EXTRA_ARGS", "").split()
d.main()
'''


def start(tmp_path, env=None):
    driver, log = tmp_path / "driver.py", tmp_path / "board.log"
    driver.write_text(DRIVER)
    log.write_text("")
    p = subprocess.Popen([sys.executable, str(driver), str(HOST), str(ROOT / "tools"), str(log)],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True,
                         env={**os.environ, **(env or {})})
    return p, log


def wait_for(log, text, timeout=120):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if text in log.read_text():
            return
        time.sleep(0.1)
    raise AssertionError(f"never logged {text!r}: {log.read_text()}")


def ops(log):
    return [line.split(" ", 1) for line in log.read_text().splitlines()]


DETACH = ["pe.write 0x809 0", "spim.pmod {0: 8}", "pe.stop 1"]   # usb_demo.detach, as a normal end


def test_a_group_signal_reaches_only_the_demo_on_the_board(tmp_path):
    """A SIGINT to the whole process group while the Linux client runs: the
    client (default handlers, so it just dies) never touches the board; the
    demo kills it, detaches as at a normal end, and says STOPPED (130)."""
    p, log = start(tmp_path)
    wait_for(log, "client SIGINT=")
    os.killpg(p.pid, signal.SIGINT)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 130 and "STOPPED" in out and "the Linux client killed" in out, out
    client = [pid for pid, op in ops(log) if op.startswith("client")]
    assert client and client[0] != str(p.pid)
    assert "SIG_DFL" in [op for pid, op in ops(log) if op.startswith("client")][0], "the client kept the demo's handler"
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    assert [op for _, op in board][-3:] == DETACH, board[-5:]
    assert "[device software] attach 1: 0 requests, 0 packets re-staged; detached" in out, out


def test_a_stop_before_the_wiring_check_is_clean(tmp_path):
    """A SIGTERM before [wiring] (here, during Lab.identity): STOPPED and 143,
    no traceback, and the board not touched (verifier 048 note 1)."""
    p, log = start(tmp_path, {"LAB_DELAY": "5"})
    wait_for(log, "lab.identity")
    p.send_signal(signal.SIGTERM)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 143 and "STOPPED" in out and "Traceback" not in out, out
    assert "[device software] no attach; the board not touched" in out, out
    assert [op for _, op in ops(log)] == ["lab.identity"]


def test_a_stop_raised_by_the_fork_unblock_still_kills_the_client(tmp_path):
    """A signal pending across the fork is handled when fork_client unblocks,
    before the pid is back in run(): the client is still killed (the demo
    does not sit on an orphan holding its output) and attach 1 is reported."""
    p, log = start(tmp_path, {"FORK_SIGNAL": "1"})
    out, _ = p.communicate(timeout=30)
    assert p.returncode == 143 and "STOPPED" in out and "the Linux client killed" in out, out
    assert "[device software] attach 1: 0 requests, 0 packets re-staged; detached" in out, out
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)} and [op for _, op in board][-3:] == DETACH


@pytest.mark.parametrize("sig", ["SIGTERM", "SIGHUP"])
def test_a_stop_during_an_attach_reports_that_attach(tmp_path, sig):
    """A SIGTERM or SIGHUP to the demo alone while attach 1's client runs: the
    report names attach 1 (verifier 048 note 3), the client killed, detached."""
    p, log = start(tmp_path)
    wait_for(log, "client SIGINT=")
    p.send_signal(getattr(signal, sig))
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 128 + getattr(signal, sig) and "STOPPED" in out, out
    assert "[device software] attach 1: 0 requests, 0 packets re-staged; detached" in out, out
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)} and [op for _, op in board][-3:] == DETACH


@pytest.mark.parametrize("n", [1, 2])
def test_a_stop_during_a_wiring_check_names_that_attach(tmp_path, n):
    """A SIGTERM while attach n's wiring check runs (attach 1 never configured,
    so main() re-attaches): the report names attach n, not the attach before
    it (verifier 049 note 1), and says it had no device software yet. The
    board ends as before: cores stopped and pins off if no attach finished,
    else attach 1's detach."""
    env = {"ATTACHES": "2", "SLOW_DETECT": str(n), "NOT_CONFIGURED": "1", "TIMEOUT": "1"}
    p, log = start(tmp_path, env)
    wait_for(log, f"usb_demo.detect {n}")
    p.send_signal(signal.SIGTERM)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 143 and "STOPPED" in out and "Traceback" not in out, out
    left = "every PMOD pin disabled, the cores stopped" if n == 1 else "detached"
    assert f"[device software] attach {n}: stopped before its device software started; {left}" in out, out
    assert out.count("[device software]") == 1, out
    assert ("  attach 1 of 2: not configured after 1 s" in out) == (n == 2), out
    board = ops(log)
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    assert [op for _, op in board][-3:] == (["usb_demo.detect 1", "spim.pmod {}", "pe.stop 3"] if n == 1 else DETACH)


def test_a_wiring_failure_on_a_re_attach_reports_as_on_the_first(tmp_path):
    """The pull-up gone at attach 2's wiring check (attach 1 never configured,
    so main() re-attaches): FAIL (wiring) and exit 2 as at attach 1, no
    traceback, and a [device software] line naming attach 2 (verifier 052
    note 1). The board is left as the check leaves it: reset, cores stopped,
    every PMOD pin disabled; no detach after it."""
    env = {"ATTACHES": "2", "NO_PULLUP": "2", "NOT_CONFIGURED": "1", "TIMEOUT": "1"}
    p, log = start(tmp_path, env)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 2 and "Traceback" not in out and "STOPPED" not in out, out
    assert out.splitlines()[-1] == "FAIL (wiring): every PMOD pin disabled, the core not started", out
    assert "  no pulled-up pin: the 1.5k pull-up is missing" in out, out
    assert "  attach 1 of 2: not configured after 1 s" in out, out
    assert ("[device software] attach 2: its wiring check failed before its device software started; "
            "every PMOD pin disabled, the cores stopped") in out, out
    assert out.count("[device software]") == 1, out
    board = ops(log)
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    pulses = [f"spim.pmod {{{q}: 8}}" if i % 2 == 0 else "spim.pmod {}" for q in range(4) for i in range(10)]
    tail = (["spim.pmod {}", "board.reset", "pe.stop 3", "usb_demo.detect 2", "pe.write 0x809 0"] + pulses
            + ["spim.pmod {}"])          # attach()'s start, the check's pulses, the handler's pins off
    assert [op for _, op in board][-len(tail):] == tail, board[-len(tail) - 3:]


@pytest.mark.parametrize("how", ["no-device", "stop"])
def test_a_client_that_raises_exits_1_and_leaves_the_board_alone(tmp_path, how):
    """client() raising in the child (no device found: the real client's
    os.open(None); or a Stop, which main() would catch and clean up after)
    ends the child by fork_client's os._exit(1) (verifier 049 note 2): no
    traceback, no board operation from the child, and the demo itself reports
    the failure and detaches as at a normal end."""
    p, log = start(tmp_path, {"CLIENT_RAISES": how})
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 1 and out.splitlines()[-1] == "FAIL", out
    assert "Traceback" not in out and "STOPPED" not in out, out
    started = [pid for pid, op in ops(log) if op == "client start"]
    assert len(started) == 1 and started[0] != str(p.pid), ops(log)
    assert [(pid, op) for pid, op in ops(log) if op.startswith("client exit")] == [(str(p.pid), "client exit 1")]
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    assert [op for _, op in board][-3:] == DETACH, board[-5:]
    assert "[device software] attach 1: 0 requests, 0 packets re-staged; detached" in out, out


def signalled_after_reaping(log):
    """(pid, signal) for each kill the demo sent to a client it had already reaped."""
    reaped, late = set(), []
    for _, op in ops(log):
        word = op.split()
        if word[:2] == ["client", "reaped"]:
            reaped.add(word[2])
        elif word[:2] == ["client", "kill"] and word[2] in reaped:
            late.append((word[2], word[3]))
    return late


@pytest.mark.parametrize("path", ["done", "limit"])
@pytest.mark.parametrize("how", ["signal", "raise"])
def test_a_stop_just_after_the_client_is_reaped(tmp_path, path, how):
    """A SIGINT just after run() reaps the client (verifier 054), on either
    reap: the client's own end (run()'s poll) or the --limit kill. Before, the
    Stop left the reaped pid recorded and kill_client's os.kill raised
    ProcessLookupError in its place: rc 1, a traceback, no detach. "signal"
    is a real SIGINT, as from a group Ctrl-C that killed the client at the
    same moment: held off until the pid is cleared, so the reaped pid is never
    signalled (a reused one would be some other process). "raise" is a Stop
    raised right there whatever the mask: kill_client takes the client as
    gone. Either way STOPPED, 130, the normal detach last, and only the demo's
    pid on the board."""
    p, log = start(tmp_path, {"REAP_STOP": f"{path}:{how}", "LIMIT": "1"})
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 130 and "STOPPED" in out and "Traceback" not in out, out
    assert "[stop] SIGINT: stopping" in out and "the Linux client killed" not in out, out
    assert "client still running" not in out, out                  # the Stop came first
    assert "[device software] attach 1: 0 requests, 0 packets re-staged; detached" in out, out
    reaped = [pid for pid, op in ops(log) if op.startswith("client reaped")]
    assert reaped == [str(p.pid)], ops(log)                         # one reap, by the demo
    if how == "signal":
        assert signalled_after_reaping(log) == [], ops(log)
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    assert [op for _, op in board][-3:] == DETACH, board[-5:]


def test_a_stop_inside_kill_client_still_kills_the_client(tmp_path):
    """run() failing while the client runs (an exception other than Stop), then
    a SIGINT inside kill_client between its clearing the pid and its kill:
    kill_client is one step with the signals held (verifier 054), so the
    client is still killed and reaped; unheld, it was left running with no pid
    left for main() to kill. The Stop then ends the demo: STOPPED, 130, the
    normal detach."""
    p, log = start(tmp_path, {"SERVICE_RAISES": "1"})
    try:
        out, _ = p.communicate(timeout=120)
    finally:
        try:
            os.killpg(p.pid, signal.SIGKILL)   # a client left running
        except ProcessLookupError:
            pass
    assert p.returncode == 130 and "STOPPED" in out and "Traceback" not in out, out
    assert "the Linux client killed" in out, out
    kills = [op.split()[2] for _, op in ops(log) if op.startswith("client kill")]
    assert len(kills) == 1 and f"client reaped {kills[0]}" in [op for _, op in ops(log)], ops(log)
    board = [(pid, op) for pid, op in ops(log) if not op.startswith("client")]
    assert {pid for pid, _ in board} == {str(p.pid)}, f"another process touched the board: {board}"
    assert [op for _, op in board][-3:] == DETACH, board[-5:]


# ---------------------------------------------------------------- --serve (a separate PC is the host)

def test_serve_answers_until_configured_then_for_its_seconds(tmp_path):
    """--serve: no client is forked and the Kria's sysfs is not read (the fake sysfs
    says not configured); the device software's own SET_CONFIGURATION is the cue;
    it serves its seconds, then detaches as a normal end and exits 0."""
    env = {"EXTRA_ARGS": "--serve 1", "SERVE_CONFIG_AT": "300", "NOT_CONFIGURED": "1", "TIMEOUT": "30"}
    p, log = start(tmp_path, env)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 0, out
    assert "configured by the PC after" in out and "address 5" in out and "[serve] answering for 1 s" in out, out
    assert "PASS (served 1 s once configured; the round trips' verdict is the PC's)" in out, out
    assert not any(op.startswith("client") for _, op in ops(log)), "a client was forked in --serve"
    assert [op for _, op in ops(log)][-3:] == DETACH


def test_serve_never_configured_fails_after_its_attaches(tmp_path):
    env = {"EXTRA_ARGS": "--serve 5", "ATTACHES": "2", "TIMEOUT": "1"}       # sysfs says configured: ignored
    p, log = start(tmp_path, env)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 1 and "FAIL (the PC never configured the device)" in out, out
    assert "attach 1 of 2: not configured after 1 s" in out and "attach 2 of 2: not configured" in out, out
    assert not any(op.startswith("client") for _, op in ops(log))
    assert [op for _, op in ops(log)][-3:] == DETACH


def test_a_stop_while_serving_detaches(tmp_path):
    env = {"EXTRA_ARGS": "--serve 600", "SERVE_CONFIG_AT": "300", "TIMEOUT": "30"}
    p, log = start(tmp_path, env)
    wait_for(log, "service: SET_ADDRESS 5")
    time.sleep(0.5)
    p.send_signal(signal.SIGTERM)
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 143 and "STOPPED" in out and "Traceback" not in out, out
    assert "[device software] attach 1:" in out and "detached" in out, out
    assert [op for _, op in ops(log)][-3:] == DETACH


def test_serve_refuses_the_model_and_nodata():
    for extra in (["--model"], ["--nodata", "3"]):
        r = subprocess.run([sys.executable, str(HOST / "usb_fs_data_demo.py"), "--serve", "5", *extra],
                           capture_output=True, text=True)
        assert r.returncode == 2 and "--serve is the board with a PC as host" in r.stderr, r.stderr
