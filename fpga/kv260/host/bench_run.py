"""The step runner for the 3-core bench scripts (bench_parts.py; Ethernet on top of
it later), in hw_day.py's style and with its pieces (PinGuard, Lock, Signals,
prompt): a step prints its wiring, takes the author's typed phrase before any
PMOD pin is enabled, enables only the pins it names, and turns every PMOD pin
off on every exit (end, exception, SIGINT, SIGTERM, SIGHUP; SIGKILL can't be
caught: `off`).

What every run enforces (test/model/test_bench_parts.py checks it):

* fabric_guard first: the active app must be one the step names (Step.apps, no
  default: the parts steps name protoemu3c and protoemu3c48, the Ethernet steps
  protoemu3c12ma only) before anything maps the fabric, and the fabric's clk_div
  must be that app's (fabric_guard.APP_BUILD).
* One process: its own lock (/var/tmp/bench3c.lock), and a refusal while any
  other board script runs (hw_day.OTHER_BOARD_SCRIPTS, hw_day.py, the bench
  scripts, board_smoke.py's tools), its own process and its parents aside.
* The phrase: typed at the prompt, or given with --confirm by the orchestrator,
  who passes it only after the author has said the bench matches `show`. A
  wrong or missing phrase enables nothing.
* A step that needs another (Step.needs) runs only after that one PASSed within
  MAX_AGE_S (the state file /var/tmp/bench3c_state.json records each PASS).

The runner knows no part: a script gives it its steps and the module holding
`act_<action>(ctx)` functions; each returns (ok, result dict). `--model` runs a
step on the cycle model, with the script's far ends wired to the PMOD pads
(PadModelRig), no board, no guard, no phrase.
"""
import json
import os
import pathlib
import sys
import time
from dataclasses import dataclass, field
from typing import Callable

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
for p in (str(HERE), str(ROOT / "tools")):
    if p not in sys.path:
        sys.path.insert(0, p)

import hw_day  # noqa: E402  (its guards; it imports no board library at module level)
from hw_day import Lock, PinGuard, Refused, Signals, Stopped, prompt  # noqa: E402,F401

STATE = "/var/tmp/bench3c_state.json"
LOCK = "/var/tmp/bench3c.lock"
MAX_AGE_S = 12 * 3600
EXIT_OK, EXIT_FAILED, EXIT_REFUSED = 0, 1, 2
BENCH_SCRIPTS = ("hw_day.py", "bench_parts.py", "bench_eth.py", "pmod_test.py", "board_smoke.py")

# TT pin numbers in pe_spim.Spim.pmod(): 0-7 uio, 8-14 uo0-6, 16-20 ui0-4
UIO = list(range(8))
UO0, UO1, UI0 = 8, 9, 16
# pmod[] index -> the J2 silkscreen number (fpga/kv260/README.md, columns normal)
SILK = hw_day.SILK


@dataclass
class Step:
    name: str
    title: str
    apps: tuple = ()                  # fabric_guard names this step's board action accepts; none: refused
    pins: dict = field(default_factory=dict)   # pmod index -> set of TT pins it may enable
    action: str = ""                  # act_<action> in the script's module
    needs: tuple = ()                 # steps that must have PASSed within MAX_AGE_S
    checks: tuple = ()                # what to check on the parts before wiring (datasheet points)
    remove: tuple = ()
    wires: tuple = ()                 # (from, to), in the order to place them
    off: tuple = ()                   # what must stay disconnected
    host: tuple = ()                  # commands for another computer (PC, laptop), printed
    phrase: str | Callable[[dict], str] = ""   # a per-run phrase may validate parameters
    ok: str = ""
    fail: str = ""

    def typed(self, params=None):
        if callable(self.phrase):
            return self.phrase({} if params is None else params)
        return self.phrase or f"wired {self.name}"


def describe(step, out=print):
    out(f"== {step.name}: {step.title}")
    if step.needs:
        out("needs (PASS): " + ", ".join(step.needs))
    if step.apps:
        out("app: " + " or ".join(step.apps))
    out("FIRST: every PMOD pin off (`off`, or pmod_state.py shows PMOD0/1 = 00000000) while wiring")
    if step.checks:
        out("CHECK THE PARTS (3.3 V only; J2's pins are LVCMOS33):")
        for c in step.checks:
            out(f"  {c}")
    if step.remove:
        out("REMOVE FIRST:")
        for r in step.remove:
            out(f"  {r}")
    if step.wires:
        out("WIRING (in this order):")
        for a, b in step.wires:
            out(f"  {a}  ->  {b}")
    if step.off:
        out("MUST STAY DISCONNECTED:")
        for x in step.off:
            out(f"  {x}")
    if step.pins:
        out("PINS THIS STEP ENABLES: " + ", ".join(f"silkscreen {SILK[p]} (pmod[{p}])" for p in sorted(step.pins)))
    if step.host:
        out("ON THE OTHER COMPUTER:")
        for c in step.host:
            out(f"  {c}")
    out(f"success: {step.ok}")
    out(f"failure: {step.fail}")


# ---------------------------------------------------------------- state

def load_state(path):
    return hw_day.load_state(path)


def save_state(path, state):
    hw_day.save_state(path, state)


def passed(state, name, now=None):
    t = state.get(name)
    if not isinstance(t, (int, float)) or isinstance(t, bool) or t != t:
        return False
    return 0 <= (now or time.time()) - t < MAX_AGE_S


# ---------------------------------------------------------------- processes

def ancestors(proc="/proc"):
    """This process and its parents (sudo, a shell): their command lines name the script too."""
    pids, pid = set(), os.getpid()
    while pid > 1 and pid not in pids:
        pids.add(pid)
        try:
            stat = (pathlib.Path(proc) / str(pid) / "stat").read_text()
            pid = int(stat.rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return pids


def other_board_scripts(proc="/proc", mine=None):
    mine = ancestors(proc) if mine is None else mine
    names = tuple(dict.fromkeys(tuple(hw_day.OTHER_BOARD_SCRIPTS) + BENCH_SCRIPTS))
    found = []
    for p in pathlib.Path(proc).iterdir():
        if not p.name.isdigit() or int(p.name) in mine:
            continue
        try:
            cmd = (p / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
        except OSError:
            continue
        found += [f"{p.name}: {s}" for s in names if s in cmd]
    return found


# ---------------------------------------------------------------- rigs

class BoardRig:
    """The board, after fabric_guard: postfreeze_demo.HwRig (v2_demo.Hw: GPIO path for
    the reset, pe_spim at SCK = clk for the host port, pe_lab in GPIO mode), plus the
    clock helpers the steps use. Building it turns every PMOD pin off before anything
    else. close(): cores stopped, pins released, every PMOD pin disabled, host port
    back on the GPIO path."""

    model = False

    def __init__(self):
        import postfreeze_demo as pfd
        from pe_spim import Spim
        # First, before the chip's reset and the 2 s clock measurement: a mapping a
        # killed earlier run (SIGKILL can't be caught) left enabled goes off now.
        Spim().pmod({})
        self.rig = pfd.HwRig()
        self.spim, self.ident, self.f_clk, self.f_meas = self.rig.spim, self.rig.ident, self.rig.f_clk, self.rig.f_meas

    def write(self, addr, words, fixed=False):
        self.rig.write(addr, words, fixed)

    def read(self, addr, n=1, fixed=False):
        return self.rig.read(addr, n, fixed)

    def now(self):
        return time.monotonic()

    def sleep(self, s):
        time.sleep(s)

    def idle(self):
        pass

    def close(self):
        from pe import sim
        self.rig.write(sim.A_CTRL, 0b111 << 16)        # every core of the 3-core chip stopped
        self.rig.close()

    def __getattr__(self, name):
        """Anything else is HwRig's (burst, wait, lab_mode, gpio_uio: bench_eth.py's steps)."""
        if name == "rig":
            raise AttributeError(name)
        return getattr(self.rig, name)


class PadSpim:
    """pe_spim's PMOD registers on the model: pmod() maps pads, pmod_in() reads them."""

    def __init__(self, host):
        self.host = host
        self.history = []             # every mapping written, in order

    def pmod(self, mapping):
        m = {p: t for p, t in mapping.items() if t is not None}
        for p, t in m.items():
            if not (0 <= p < 8 and (0 <= t <= 14 or 16 <= t <= 20)):
                raise ValueError(f"pmod[{p}] = {t}")
        self.host.pmod = m
        self.history.append(dict(m))

    def pmod_in(self):
        return self.host.pads

    class _Mem:
        def __init__(self, spim):
            self.spim = spim

        def rd(self, off):
            from pe_spim import PMOD0, PMOD1
            f = [0] * 8
            for p, t in self.spim.host.pmod.items():
                f[p] = 0x80 | t
            return {PMOD0: f[0] | f[1] << 8 | f[2] << 16 | f[3] << 24,
                    PMOD1: f[4] | f[5] << 8 | f[6] << 16 | f[7] << 24}.get(off, 0)

    @property
    def mem(self):
        return PadSpim._Mem(self)


def pad_host(ncores, f_clk, devices):
    """pe.modelhost.ModelHost with kv260_top's PMOD routing for the uio pins: a pad
    mapped to uio n carries the chip's drive when uio_oe[n] and gives uio_in[n] its
    level; the far ends (devices) see the pads and pull them low; a pad nobody
    pulls low reads 1 (the bench's pull-ups; a floating pad is taken as high too). Unmapped uio pins read the chip's own drive or the PS's
    0xFF. Each device ticks once per chip clock."""
    from pe.modelhost import ModelHost

    class _H(ModelHost):
        def __init__(self):
            super().__init__(ncores=ncores, nbanks=ncores)
            self.pmod, self.pads, self.dev_low = {}, 0xFF, 0
            self.devices, self.f_clk = list(devices), f_clk

        def bus_uio(self):
            _, out, oe = self.chip.outputs()
            low = hi = 0
            for p, t in self.pmod.items():
                if t < 8 and (oe >> t) & 1:
                    if (out >> t) & 1:
                        hi |= 1 << p
                    else:
                        low |= 1 << p
            pads = 0xFF & ~(low | self.dev_low)
            if self.devices:
                tnow = self.chip.cycle / self.f_clk
                dl = 0
                for d in self.devices:
                    dl |= d.tick(tnow, pads)
                self.dev_low = dl & ~hi           # a pad the chip drives high wins in this model
                pads = 0xFF & ~(low | self.dev_low)
            self.pads = pads
            v = (oe & out) | (~oe & 0xFF)
            for p, t in self.pmod.items():
                if t < 8:
                    v = (v & ~(1 << t)) | (((pads >> p) & 1) << t)
            return v & 0xFF
    return _H()


class PadModelRig:
    """A bench step on the cycle model: the 3-core chip, kv260_top's PMOD routing,
    far ends on the pads. f_clk: 50e6 or 48e6 (the apps' clocks)."""

    model = True

    def __init__(self, f_clk=50e6, devices=(), ncores=3):
        self.f_clk = self.f_meas = self.f_nominal = f_clk
        self.ident = {"rtl_rev": "model", "clk_div": round(1200e6 / f_clk), "build_utc": "-", "digest": "-",
                      "dirty": False}
        self.mh = pad_host(ncores, f_clk, devices)
        self.spim = PadSpim(self.mh)
        self.closed = False

    def write(self, addr, words, fixed=False):
        if isinstance(words, int):
            words = [words]
        for i, w in enumerate(words):
            self.mh.write(addr if fixed else addr + i, w)

    def read(self, addr, n=1, fixed=False):
        out = [self.mh.read(addr if fixed else addr + i, pop=True) for i in range(n)]
        return out[0] if n == 1 else out

    def now(self):
        return self.mh.chip.cycle / self.f_clk

    def sleep(self, s):
        self.mh.step(max(1, int(s * self.f_clk)))

    def idle(self):
        self.mh.step(32)

    def close(self):
        from pe import sim
        self.write(sim.A_CTRL, 0b111 << 16)
        for a in (sim.A_OD, sim.A_POUT, sim.A_POE, sim.A_SYNCBYP):
            self.write(a, 0)
        self.spim.pmod({})
        self.closed = True


# ---------------------------------------------------------------- one step

class Ctx:
    def __init__(self, step, rig, say, app, params):
        self.step, self.rig, self.say, self.app, self.params = step, rig, say, app, params
        self.spim = PinGuard(rig.spim, step.pins)


def guard_app(listapps_fn=None):
    """The active app (fabric_guard.check), or Refused. Touches no fabric address."""
    import fabric_guard
    try:
        return fabric_guard.check(listapps_fn or fabric_guard.listapps)
    except fabric_guard.NoActiveApp as e:
        raise Refused(str(e))


def run_step(step, actions, *, make_rig=BoardRig, guard=guard_app, read=input, out=print, confirm=None,
             params=None, save=None, state_path=STATE, lock=LOCK, proc="/proc", model=False):
    """One step, start to end. Returns the exit status; the result goes to `save` (JSON)."""
    import fabric_guard
    params = dict(params or {})
    if not step.apps:                   # a step must name its apps; none means it runs on none
        raise Refused(f"step {step.name} names no app, so it runs on none: nothing was opened")
    phrase = step.typed(params)
    state = load_state(state_path) if not model else {}
    missing = [n for n in step.needs if not passed(state, n)]
    if missing and not model:
        raise Refused(f"{step.name} needs {', '.join(missing)} PASSed first (run {missing[0]})")
    with Lock(lock):
        others = other_board_scripts(proc) if not model else []
        if others:
            raise Refused(f"other board scripts are running: {others}. One process on the Kria at a time")
        describe(step, out)
        if step.pins and not model:
            if confirm is None:
                out(f"\nType exactly `{phrase}` if the wiring above is what is on the bench. "
                    "Anything else stops here, with no pin enabled.")
                typed = prompt(read, "> ")
            else:
                typed = confirm.strip()
                out(f"\n--confirm `{typed}`")
            if typed != phrase:
                raise Refused(f"not confirmed (`{phrase}` expected): nothing was enabled")
        app = guard()
        if app not in step.apps:
            raise Refused(f"step {step.name} needs {' or '.join(step.apps)}, and {app} is active. "
                          f"{hw_day.load_line(step.apps[0])}")
        rig = make_rig()
        want = fabric_guard.APP_BUILD.get(app, (None, None))[1]
        if rig.ident["clk_div"] != want:
            try:
                rig.close()
            finally:
                raise Refused(f"{app} should have clk_div {want}, the fabric says {rig.ident['clk_div']}")
        ctx = Ctx(step, rig, out, app, params)
        status, result = EXIT_OK, {}
        out(f"[{step.name}] app {app}, clk_div {rig.ident['clk_div']}, clock {rig.f_meas / 1e6:.4f} MHz "
            f"(RTL revision {str(rig.ident['rtl_rev'])[:12]})")
        with Signals() as sig:
            try:
                ok, result = getattr(actions, "act_" + step.action)(ctx)
                status = EXIT_OK if ok else EXIT_FAILED
            except Refused as e:
                out(f"REFUSED: {e}")
                status, result = EXIT_REFUSED, {"refused": str(e)}
            except Stopped as e:
                out(f"stopped by {e}")
                status, result = EXIT_FAILED, {"stopped": str(e)}
            except Exception as e:             # a failed step; the pins go off below
                out(f"FAILED: {e!r}")
                status, result = EXIT_FAILED, dict(result or {}, error=repr(e))
            finally:
                sig.live = False                # nothing interrupts the turning off
                try:
                    rig.spim.pmod({})
                finally:
                    rig.close()
        out("every PMOD pin is off")
    record = {"step": step.name, "app": app, "ident": rig.ident, "f_clk": rig.f_clk, "model": model,
              "utc": time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime()), "params": ctx.params,
              "pass": status == EXIT_OK, "result": result}
    if save:
        pathlib.Path(save).write_text(json.dumps(record, indent=1, default=str) + "\n")
        out(f"saved {save}")
    if status == EXIT_OK and not model:
        state = load_state(state_path)
        state[step.name] = time.time()
        save_state(state_path, state)
    out("PASS" if status == EXIT_OK else "FAIL" if status == EXIT_FAILED else "REFUSED")
    return status


def turn_off(guard=guard_app, out=print):
    """Every PMOD pin disabled; nothing else touched."""
    try:
        guard()
    except Refused as e:
        raise Refused("NOTHING WAS WRITTEN: don't assume the pins are off. Pull the wires from J2, "
                      f"and run nothing else on the board. {e}")
    from pe_spim import Spim
    Spim().pmod({})
    out("every PMOD pin is off")


def main(argv, steps, actions, description, model_rig=None, params=(), model_app=None):
    """list / show STEP / run STEP [--confirm PHRASE] [--save FILE] [--model [--mhz 50|48]] / off.
    params: (name, type, default, help) options passed to the actions as ctx.params.
    model_app: the app a --model run stands for (default protoemu3c, or protoemu3c48 at 48)."""
    import argparse
    by_name = {s.name: s for s in steps}
    ap = argparse.ArgumentParser(description=description, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--state", default=STATE, help="PASS records")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    sub.add_parser("show").add_argument("step", choices=list(by_name))
    r = sub.add_parser("run")
    r.add_argument("step", choices=list(by_name))
    r.add_argument("--confirm", help="the step's phrase, typed by the author or passed on their word")
    r.add_argument("--save", help="the result as JSON")
    r.add_argument("--model", action="store_true", help="the cycle model with model far ends; no board")
    r.add_argument("--mhz", type=float, default=50, choices=(50, 48), help="--model: the app clock")
    for name, typ, default, hlp in params:
        r.add_argument(f"--{name.replace('_', '-')}", dest=name, type=typ, default=default, help=hlp)
    sub.add_parser("off")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "list":
            state = load_state(a.state)
            for i, s in enumerate(steps):
                when = time.strftime("PASS %H:%M UTC", time.gmtime(state[s.name])) if passed(state, s.name) else "-"
                print(f"{i:2} {s.name:10} {when:16} {s.title}")
        elif a.cmd == "show":
            describe(by_name[a.step])
        elif a.cmd == "off":
            turn_off()
        else:
            step = by_name[a.step]
            p = {name: getattr(a, name) for name, *_ in params}
            if a.model:
                app = model_app or ("protoemu3c48" if a.mhz == 48 else "protoemu3c")
                return run_step(step, actions, make_rig=lambda: model_rig(step, a.mhz * 1e6, p),
                                guard=lambda: app, params=p, save=a.save, model=True,
                                lock=str(pathlib.Path(a.state).with_suffix(".model.lock")))
            return run_step(step, actions, confirm=a.confirm, params=p, save=a.save, state_path=a.state)
    except Refused as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return EXIT_REFUSED
    return EXIT_OK
