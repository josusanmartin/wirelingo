"""bench_parts.py and its runner bench_run.py (G5): the three real-part steps end to
end on the cycle model, the 3-core chip with kv260_top's PMOD routing and model
far ends (tools/pe/parts.py) on the pads of the bench wiring table, at the apps'
50 and 48 MHz; then the runner's safety rules with fakes. This is model
evidence: the parts' models are written from their datasheets, and only the
board run checks the script against the real parts."""
import json
import os
import pathlib
import random
import signal
import sys
import types

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = ROOT / "fpga/kv260/host"
sys.path.insert(0, str(HOST))
import bench_parts as bp  # noqa: E402
import bench_run as br  # noqa: E402
import fabric_guard  # noqa: E402
from pe import i2c_controller, parts  # noqa: E402

STEP = {s.name: s for s in bp.STEPS}


def model_run(tmp_path, name, mhz, params, **part):
    rig = bp.model_rig(STEP[name], mhz * 1e6, params, **part)
    out = []
    save = tmp_path / f"{name}.json"
    app = "protoemu3c48" if mhz == 48 else "protoemu3c"
    status = br.run_step(STEP[name], bp, make_rig=lambda: rig, guard=lambda: app, params=params, save=str(save),
                         model=True, out=out.append, lock=str(tmp_path / "lock"))
    return status, rig, out, json.loads(save.read_text())


def pins_on_then_off(rig, name):
    """The step mapped exactly its pads, then every pin went off."""
    hist = rig.spim.history
    assert hist[-1] == {} and rig.closed
    used = [m for m in hist if m]
    assert used and all(m == {p: t for p, ts in STEP[name].pins.items() for t in ts} for m in used)


# ---------------------------------------------------------------- the parts' models

def test_crc8_maxim():
    assert parts.crc8_maxim(bytes.fromhex("021cb801000000")) == 0xA2        # Maxim's application-note example
    rom = parts.Ds18b20(dq=6).rom
    assert rom[0] == 0x28 and parts.crc8_maxim(rom) == 0 and len(set(rom[1:7])) > 1


# ---------------------------------------------------------------- end to end on the model

@pytest.mark.parametrize("mhz", [50, 48])
def test_flash_step_on_the_model(tmp_path, mhz):
    status, rig, out, rec = model_run(tmp_path, "flash", mhz, {"sectors": 1})
    assert status == br.EXIT_OK and rec["pass"], "\n".join(out)
    r = rec["result"]
    assert r["jedec"] == "ef4017" and r["part"] == "W25Q64" and bytes.fromhex(r["sfdp"])[:4] == b"SFDP"
    assert r["sectors"] == [dict(r["sectors"][0], addr="0x100000", erased_ff=512, equal=256, next_page_ff=256)]
    assert r["spi_div"] == 12 and abs(r["sck_hz"] - mhz * 1e6 / 48) < 1
    cmds = [c for c, _ in rig.part.log]
    assert (0x20, 0x100000) in rig.part.log and (0x02, 0x100000) in rig.part.log and cmds.count(0x06) == 2
    assert rig.part.byte_at(0x100000) != 0xFF or rig.part.byte_at(0x100001) != 0xFF
    pins_on_then_off(rig, "flash")


@pytest.mark.parametrize("mhz", [50, 48])
def test_eeprom_step_on_the_model(tmp_path, mhz):
    status, rig, out, rec = model_run(tmp_path, "eeprom", mhz, {"pages": 1, "rate": 400})
    assert status == br.EXIT_OK and rec["pass"], "\n".join(out)
    r = rec["result"]
    assert r["ack_0x50"] and not r["ack_0x51"] and r["flagged"] == []
    page = r["pages"][0]
    assert (page["write_acks"], page["sequential_equal"], page["random_equal"]) == (67, 64, 3)
    assert page["polls"] > 1 and any(k == "busy" for k, _ in rig.part.log)      # NACKed during the write cycle
    assert bytes(rig.part.mem[0x100:0x140]) == random.Random(f"{bp.SEED}-{0x100}").randbytes(64)
    pins_on_then_off(rig, "eeprom")


@pytest.mark.parametrize("mhz", [50, 48])
def test_onewire_step_on_the_model(tmp_path, mhz):
    status, rig, out, rec = model_run(tmp_path, "onewire", mhz, {"conversions": 1}, temp_c=21.0625)
    assert status == br.EXIT_OK and rec["pass"], "\n".join(out)
    r = rec["result"]
    assert r["rom"] == rig.part.rom.hex() and r["rom_crc_ok"]
    (c,) = r["conversions"]
    assert c["done"] and c["crc_ok"] and c["temp_c"] == 21.0625 and 1.5 < c["conv_ms"] < 4
    assert rig.part.cmds == [0x33, 0xCC, 0x44, 0xCC, 0xBE] and rig.part.conversions == 1
    pins_on_then_off(rig, "onewire")


def test_the_1_wire_divider_follows_the_clock():
    for mhz in (50, 48):
        assert bp.OneWire(br.PadModelRig(mhz * 1e6)).div == mhz


# ---------------------------------------------------------------- the EEPROM step's I2C rate

class PadProbe:
    """A far end that only watches: (chip clock, pads) at every change of the two I2C pads."""

    def __init__(self, f_clk, mask):
        self.f_clk, self.mask, self.edges, self.last = f_clk, mask, [], None

    def tick(self, t, pads):
        if pads & self.mask != self.last:
            self.last = pads & self.mask
            self.edges.append((round(t * self.f_clk), self.last))
        return 0


def pad_bus(probe):
    """The probe's record as test_i2c_presets' edges: (clock, SDA | SCL << 1)."""
    (sda_pad,), (scl_pad,) = ([p for p, t in bp.EEPROM_PADS.items() if t == pin] for pin in (bp.SDA, bp.SCL))
    return [(c, ((v >> sda_pad) & 1) | (((v >> scl_pad) & 1) << 1)) for c, v in probe.edges]


@pytest.mark.parametrize("mhz,rate,div,khz", [(48, 100, 61, 87.43), (48, 400, 15, 355.56),
                                               (50, 100, 63, 88.18), (50, 400, 16, 347.22)])
def test_the_eeprom_steps_recorded_scl_rate_is_the_one_on_the_pads(tmp_path, mhz, rate, div, khz):
    """The rate the step prints and saves, against SCL as a far end sees it on the pads of
    the wiring table: the shortest SCL period (a data bit) in project clocks. The step's
    figure comes from the firmware's ticks per bit (pe.i2c_controller), so a firmware
    whose bit is a tick longer or shorter than the script believes fails here. (It did,
    silently, when the script divided by a constant 8 and the bit became 9 ticks: the
    step ran at 89.6 kHz and recorded 100.8 kHz.)"""
    import test_i2c_presets as tp
    f_clk = mhz * 1e6
    rig = bp.model_rig(STEP["eeprom"], f_clk, {})
    probe = PadProbe(f_clk, sum(1 << p for p in bp.EEPROM_PADS))
    rig.mh.devices.append(probe)
    out, save = [], tmp_path / "eeprom.json"
    status = br.run_step(STEP["eeprom"], bp, make_rig=lambda: rig, guard=lambda: "protoemu3c48" if mhz == 48 else "protoemu3c",
                         params={"pages": 1, "rate": rate}, save=str(save), model=True, out=out.append,
                         lock=str(tmp_path / "lock"))
    assert status == br.EXIT_OK, "\n".join(out)
    r = json.loads(save.read_text())["result"]
    timings = tp.TIMING.pin_timings(pad_bus(probe))       # it also asserts that the capture ends on an idle bus:
    assert len(timings["tSU;STO"]) >= 8                    # every transfer got its STOP, the last one too
    period = min(timings["period"])
    assert period == i2c_controller.ticks_per_bit(rate) * div                     # the firmware's bit, on the pads
    assert r["scl_hz"] == pytest.approx(f_clk / period, rel=1e-12)               # what the record says
    assert (r["rate"], r["clkdiv"], r["ticks_per_bit"]) == (rate, div, period // div)
    assert r["preset"] == i2c_controller.NAMES[rate] and round(r["scl_hz"] / 1e3, 2) == khz
    assert any(f"CLKDIV {div}: SCL {khz:.2f} kHz" in ln for ln in out), out
    # the low phase and the START hold are the script's own model of the firmware (i2c_intervals)
    want = bp.i2c_intervals(rate, div)
    assert min(timings["tLOW"]) == want["tLOW"][0] and min(timings["tHD;STA"]) == want["tHD;STA"][0]
    # and no UM10204 minimum is missed on the pads (ideal edges, exact arithmetic)
    for name, ps in tp.TIMING.MINIMUM_PS[rate].items():
        assert min(timings[name]) * 10**12 >= ps * f_clk, name


@pytest.mark.parametrize("rate", [100, 400])
def test_the_i2c_divider_at_48_mhz_is_the_presets_own(rate, monkeypatch):
    """At the release clock the step loads exactly pe.i2c_controller's preset: same
    words, same divider, same SCL rate; and the script's model of the firmware's
    intervals gives the clocks test_i2c_presets pins from its measurements."""
    import test_i2c_presets as tp
    preset = i2c_controller.assemble(rate, sda=bp.SDA, scl=bp.SCL)
    div = bp.i2c_clkdiv(48e6, rate)
    assert (div, 0) == preset.config["clkdiv"] and div == tp.TICK[rate]
    loads, real = [], bp.host.load_program
    monkeypatch.setattr(bp.host, "load_program", lambda core, prog, bank, **cfg: (
        loads.append((prog.words, cfg["clkdiv"])), real(core, prog, bank, **cfg))[1])
    bus = bp.I2c(br.PadModelRig(48e6), rate)
    assert loads == [(preset.words, div << 8)]
    assert bus.scl_hz() == pytest.approx(i2c_controller.scl_hz(rate), rel=1e-12)
    got = {name: clocks for name, (clocks, _) in bp.i2c_intervals(rate, div).items()}
    assert got == dict({k: tp.STRETCHED[rate][k] - tp.ALIGN for k in tp.STRETCHED[rate]},
                       **{k: tp.IDEAL[rate][k] for k in ("tLOW", "tHD;STA")})
    # the rule's constants are the presets' test's and UM10204's
    assert (bp.I2C_RISE_NS, bp.I2C_SPARE_NS) == (tp.RISE_NS, tp.SPARE_NS)
    assert all(ns * 1000 == tp.TIMING.MINIMUM_PS[rate][k] for k, ns in bp.I2C_MIN_NS[rate].items())
    # the guide's figures: 125 and 79 ns beyond minimum + rise; one divider less leaves 42 and 17 ns
    spare = lambda d: float(min(bp.i2c_margins_ns(48e6, rate, d).values())) + bp.I2C_SPARE_NS   # noqa: E731
    assert (round(spare(div)), round(spare(div - 1))) == {100: (125, 42), 400: (79, 17)}[rate]


@pytest.mark.parametrize("rate,div,spare_ns", [(100, 63, 80), (400, 16, 100)])
def test_the_i2c_divider_at_50_mhz_keeps_the_rule_on_the_model(rate, div, spare_ns, monkeypatch):
    """The 50 MHz app's divider, measured as the presets are at 48 MHz
    (test_i2c_presets): a target stretches SCL past every phase of the tick at every
    kind of release; less the one-clock alignment, tHIGH, tSU;STA and tSU;STO must
    equal the script's model of them and beat the UM10204 minimum plus the mode's
    largest rise time by 50 ns. One divider less does not, and the release's own
    dividers (61, 15), loaded unchanged at 50 MHz, do not either."""
    import test_i2c_presets as tp
    f_clk = 50_000_000
    assert bp.i2c_clkdiv(f_clk, rate) == div
    monkeypatch.setitem(tp.TICK, rate, div)             # stretched_commands: one release per phase of this tick
    prog = i2c_controller.assemble(rate)
    prog.config["clkdiv"] = (div, 0)
    commands = tp.stretched_commands(rate)
    edges, replies, f1 = tp.run(prog, commands, stretch=lambda k: 2 * div + k % div)
    assert not f1 and len(replies) == sum(1 for c in commands if c & 3 in (0, 1))
    timings = tp.TIMING.pin_timings(edges)
    assert len(timings["tSU;STA"]) >= div and len(timings["tSU;STO"]) >= div and len(timings["tHIGH"]) >= 4 * div
    model = bp.i2c_intervals(rate, div)
    for name in ("tHIGH", "tSU;STA", "tSU;STO"):
        honest = min(timings[name]) - tp.ALIGN
        assert honest == model[name][0], name
        assert honest * 10**9 >= (bp.I2C_MIN_NS[rate][name] + bp.I2C_RISE_NS[rate] + bp.I2C_SPARE_NS) * f_clk, name
    margins = bp.i2c_margins_ns(f_clk, rate, div)
    assert min(margins.values()) + bp.I2C_SPARE_NS == spare_ns and min(margins, key=margins.get) in ("tHIGH", "tSU;STO")
    assert min(bp.i2c_margins_ns(f_clk, rate, div - 1).values()) < 0
    assert min(bp.i2c_margins_ns(f_clk, rate, int(i2c_controller.PRESETS[rate][0])).values()) < 0


@pytest.mark.parametrize("rate", [200, 0, 100.0, True, None])
@pytest.mark.parametrize("model", [False, True])
def test_the_eeprom_step_refuses_a_rate_that_is_no_preset_before_the_rig(tmp_path, rate, model):
    def unexpected(*args, **kwargs):
        pytest.fail("a rate that is no preset reached the confirmation, the guard or the rig")

    lock = tmp_path / "lock"
    with pytest.raises(br.Refused, match="EEPROM --rate is the i2c_master preset, 100 or 400, not"):
        br.run_step(STEP["eeprom"], bp, make_rig=unexpected, guard=unexpected, read=unexpected,
                    params={"pages": 1, "rate": rate}, lock=str(lock), state_path=str(tmp_path / "state"),
                    proc=str(tmp_path), model=model)
    assert not lock.exists()
    with pytest.raises(bp.PartError, match="--rate is the i2c_master preset"):
        bp.I2c(None, 200)                                   # the class refuses too, before it touches the rig


# ---------------------------------------------------------------- failure paths on the model

@pytest.mark.parametrize("name,params,part,why", [
    ("flash", {"sectors": 1}, dict(jedec=(0xC2, 0x20, 0x17)), "JEDEC ID c2 20 17"),
    ("onewire", {"conversions": 1}, dict(present=False), "no presence pulse"),
    ("eeprom", {"pages": 1, "rate": 400}, dict(addr=0x57), "no ACK at 0x50"),
])
def test_a_wrong_or_missing_part_fails_with_the_pins_off(tmp_path, name, params, part, why):
    status, rig, out, rec = model_run(tmp_path, name, 50, params, **part)
    assert status == br.EXIT_FAILED and not rec["pass"] and why in rec["result"]["error"]
    pins_on_then_off(rig, name)


def test_a_part_on_the_wrong_pads_is_not_found(tmp_path):
    """The model routes only the pads a step enables: a flash wired one column over
    (MISO on pad 7, never enabled) reads FF FF FF."""
    rig = br.PadModelRig(50e6, devices=[parts.SpiNorFlash(sck=0, mosi=1, miso=7, cs=3)])
    out = []
    status = br.run_step(STEP["flash"], bp, make_rig=lambda: rig, guard=lambda: "protoemu3c",
                         params={"sectors": 1}, model=True, out=out.append, lock=str(tmp_path / "lock"))
    assert status == br.EXIT_FAILED and any("JEDEC ID ff ff ff" in ln for ln in out)


# ---------------------------------------------------------------- the runner's rules (fakes)

class FakeSpim:
    def __init__(self, log):
        self.log = log

    def pmod(self, m):
        self.log.append(("pmod", dict(m)))

    def pmod_in(self):
        return 0


class FakeRig:
    model = False

    def __init__(self, log, clk_div=24):
        self.log = log
        self.spim = FakeSpim(log)
        self.ident = {"rtl_rev": "f" * 40, "clk_div": clk_div}
        self.f_clk = self.f_meas = 1200e6 / clk_div
        log.append("rig")

    def close(self):
        self.log.append("close")


def actions(fn):
    return types.SimpleNamespace(act_flash=fn)


def board_run(tmp_path, fn, *, typed="wired flash", confirm=None, guard="protoemu3c", clk_div=24, proc=None):
    log = []
    proc = proc or tmp_path / "proc"
    proc.mkdir(exist_ok=True)

    def g():
        log.append("guard")
        if isinstance(guard, Exception):
            raise guard
        return guard
    status = br.run_step(STEP["flash"], actions(fn), make_rig=lambda: FakeRig(log, clk_div), guard=g,
                         read=lambda _: typed, out=lambda *_: None, confirm=confirm,
                         state_path=str(tmp_path / "state.json"), lock=str(tmp_path / "lock"), proc=str(proc))
    return status, log


def ok_action(ctx):
    ctx.spim.pmod({0: bp.SCK, 1: bp.MOSI, 2: bp.MISO, 3: bp.CS})
    return True, {}


def test_a_good_run_maps_its_pins_then_turns_them_off_and_records_a_pass(tmp_path):
    status, log = board_run(tmp_path, ok_action)
    assert status == br.EXIT_OK
    assert log == ["guard", "rig", ("pmod", {0: 2, 1: 3, 2: 4, 3: 5}), ("pmod", {}), "close"]
    assert br.passed(json.loads((tmp_path / "state.json").read_text()), "flash")


@pytest.mark.parametrize("typed,confirm", [("wired flsh", None), ("", None), ("x", "wired eeprom"),
                                           ("wired flash", "wired flash ")])
def test_no_phrase_no_guard_no_rig(tmp_path, typed, confirm):
    if confirm == "wired flash ":           # --confirm is stripped: that one is right
        assert board_run(tmp_path, ok_action, typed="no", confirm=confirm)[0] == br.EXIT_OK
        return
    with pytest.raises(br.Refused, match="not confirmed"):
        board_run(tmp_path, lambda ctx: pytest.fail("ran"), typed=typed, confirm=confirm)


@pytest.mark.parametrize("guard,why", [("protoemu", "needs protoemu3c"), ("protoemu40", "needs protoemu3c"),
                                       (br.Refused("no app"), "no app")])
def test_the_guard_refuses_before_anything_maps(tmp_path, guard, why):
    log = []
    with pytest.raises(br.Refused, match=why):
        br.run_step(STEP["flash"], actions(ok_action), make_rig=lambda: pytest.fail("mapped"),
                    guard=(lambda: (_ for _ in ()).throw(guard)) if isinstance(guard, Exception) else (lambda: guard),
                    read=lambda _: "wired flash", out=log.append, state_path=str(tmp_path / "s"),
                    lock=str(tmp_path / "l"), proc=str(tmp_path))


@pytest.mark.parametrize("app", ["protoemu3c12ma", "protoemu", "protoemu40", "protoemu48"])
def test_only_the_4_ma_3_core_apps_run_the_parts(tmp_path, app):
    """The mirror of test_bench_eth's test_only_the_12_ma_app_runs_them: the 10BASE-T
    app (12 mA PMOD pins) is refused for every parts step, before anything maps."""
    for name, step in STEP.items():
        assert step.apps == ("protoemu3c", "protoemu3c48"), name
        with pytest.raises(br.Refused, match=f"step {name} needs protoemu3c or protoemu3c48, and {app} is active"):
            br.run_step(step, bp, make_rig=lambda: pytest.fail("mapped"), guard=lambda: app,
                        confirm=step.typed(), out=lambda *_: None, state_path=str(tmp_path / "s"),
                        lock=str(tmp_path / "l"), model=True)
    assert br.Step("x", "y").apps == ()                      # a step that names no app runs on none


@pytest.mark.parametrize("model", [False, True])
def test_a_step_that_names_no_app_is_refused_cleanly(tmp_path, model):
    """112b note: a clean Refused, before the lock, the phrase, the guard or any map."""
    step = br.Step("bare", "no apps", pins={0: {bp.SCK}}, action="flash")
    with pytest.raises(br.Refused, match="step bare names no app, so it runs on none"):
        br.run_step(step, actions(lambda ctx: pytest.fail("ran")), make_rig=lambda: pytest.fail("mapped"),
                    guard=lambda: pytest.fail("guard"), read=lambda _: pytest.fail("asked"), out=lambda *_: None,
                    state_path=str(tmp_path / "s"), lock=str(tmp_path / "l"), proc=str(tmp_path), model=model)


@pytest.mark.parametrize("pages", [-1, 0, 509, 1024, True])
@pytest.mark.parametrize("model", [False, True])
def test_eeprom_rejects_invalid_page_range_before_rig(tmp_path, pages, model):
    def unexpected(*args, **kwargs):
        pytest.fail("invalid EEPROM range reached board setup or confirmation")

    lock = tmp_path / "lock"
    with pytest.raises(br.Refused, match=r"EEPROM pages must be in 1\.\.508"):
        br.run_step(STEP["eeprom"], bp, make_rig=unexpected, guard=unexpected,
                    read=unexpected, params={"pages": pages}, lock=str(lock),
                    state_path=str(tmp_path / "state"), proc=str(tmp_path), model=model)
    assert not lock.exists()


@pytest.mark.parametrize("params, end", [({}, "01bf"), ({"pages": 1}, "013f"), ({"pages": 508}, "7fff")])
def test_eeprom_phrase_names_range(params, end):
    assert STEP["eeprom"].typed(params) == f"wired eeprom overwrite 0x0100-0x{end}"


def test_eeprom_confirmation_for_different_range_is_refused(tmp_path):
    def unexpected(*args, **kwargs):
        pytest.fail("incorrect EEPROM confirmation reached board setup")

    proc = tmp_path / "proc"
    proc.mkdir()
    with pytest.raises(br.Refused, match="wired eeprom overwrite 0x0100-0x017f"):
        br.run_step(STEP["eeprom"], bp, make_rig=unexpected, guard=unexpected,
                    params={"pages": 2}, confirm="wired eeprom overwrite 0x0100-0x013f",
                    state_path=str(tmp_path / "state"), lock=str(tmp_path / "lock"), proc=str(proc))


def test_the_real_guard_off_the_board_refuses_before_any_map(tmp_path, monkeypatch):
    monkeypatch.setattr(fabric_guard, "listapps", lambda: "not the table")
    with pytest.raises(br.Refused, match="No tool may run"):
        br.run_step(STEP["flash"], actions(ok_action), make_rig=lambda: pytest.fail("mapped"),
                    read=lambda _: "wired flash", out=lambda *_: None, state_path=str(tmp_path / "s"),
                    lock=str(tmp_path / "l"), proc=str(tmp_path))


def test_another_apps_clock_refuses_and_closes(tmp_path):
    with pytest.raises(br.Refused, match="clk_div 24, the fabric says 25"):
        board_run(tmp_path, lambda ctx: pytest.fail("ran"), clk_div=25)


def test_the_48_mhz_app_is_a_parts_app(tmp_path):
    assert board_run(tmp_path, ok_action, guard="protoemu3c48", clk_div=25)[0] == br.EXIT_OK
    # every 3-core app at 50 or 48 MHz with the default (4 mA) drive: not protoemu3c12ma
    four_ma = {a for a in fabric_guard.apps_at(50, cores=3) + fabric_guard.apps_at(48, cores=3)
               if a not in fabric_guard.APP_DRIVE}
    assert four_ma == {"protoemu3c", "protoemu3c48"} and all(set(s.apps) == four_ma for s in bp.STEPS)


def boom(ctx):
    ctx.spim.pmod({0: bp.SCK})
    raise RuntimeError("part on fire")


def wrong_pin(ctx):
    ctx.spim.pmod({0: bp.SCK, 6: bp.DQ})


def signalled(ctx):
    ctx.spim.pmod({0: bp.SCK})
    os.kill(os.getpid(), signal.SIGTERM)
    pytest.fail("the signal didn't stop the step")


@pytest.mark.parametrize("fn,status", [(boom, br.EXIT_FAILED), (wrong_pin, br.EXIT_REFUSED),
                                       (signalled, br.EXIT_FAILED)])
def test_every_exit_turns_every_pin_off(tmp_path, fn, status):
    got, log = board_run(tmp_path, fn)
    assert got == status
    assert log[-2:] == [("pmod", {}), "close"]
    assert ("pmod", {0: bp.SCK, 6: bp.DQ}) not in log           # the guard never passed the stray pin
    assert not (tmp_path / "state.json").exists() or "flash" not in json.loads((tmp_path / "state.json").read_text())


def test_another_board_script_refuses(tmp_path):
    proc = tmp_path / "proc"
    (proc / "4242").mkdir(parents=True)
    (proc / "4242" / "cmdline").write_bytes(b"python3\0hw_day.py\0run\0tx-pi\0")
    with pytest.raises(br.Refused, match="other board scripts"):
        board_run(tmp_path, lambda ctx: pytest.fail("ran"), proc=proc)


def test_its_own_process_and_parents_are_not_others(tmp_path):
    proc = tmp_path / "proc"
    for pid, ppid, cmd in ((10, 1, b"sudo\0python3\0bench_parts.py\0run\0flash"),
                           (11, 10, b"python3\0bench_parts.py\0run\0flash"), (12, 1, b"bash")):
        (proc / str(pid)).mkdir(parents=True)
        (proc / str(pid) / "cmdline").write_bytes(cmd)
        (proc / str(pid) / "stat").write_text(f"{pid} (x y) S {ppid} 0 0")
    assert br.other_board_scripts(str(proc), mine={10, 11}) == []
    assert br.other_board_scripts(str(proc), mine={11}) == ["10: bench_parts.py"]


def test_a_step_with_needs_waits_for_their_pass(tmp_path):
    step = br.Step("after", "x", needs=("flash",), action="flash", apps=("protoemu3c",))
    with pytest.raises(br.Refused, match="needs flash PASSed first"):
        br.run_step(step, actions(ok_action), make_rig=lambda: pytest.fail("mapped"), guard=lambda: "protoemu3c",
                    state_path=str(tmp_path / "s.json"), lock=str(tmp_path / "l"), proc=str(tmp_path))


def test_the_steps_pins_are_the_wiring_tables():
    """Disjoint per part, pad 7 never enabled, and each enabled pad is named in its wiring."""
    seen = set()
    for s in bp.STEPS:
        assert not seen & set(s.pins) and 7 not in s.pins and all(len(t) == 1 for t in s.pins.values())
        seen |= set(s.pins)
        text = " ".join(a for a, _ in s.wires)
        for p, (tt,) in s.pins.items():
            assert f"J2 silkscreen {br.SILK[p]} (uio{tt} " in text
    assert seen == {0, 1, 2, 3, 4, 5, 6}


def test_list_and_show_touch_nothing(capsys, tmp_path):
    assert bp.main(["--state", str(tmp_path / "s.json"), "list"]) == 0
    assert bp.main(["show", "eeprom"]) == 0
    out = capsys.readouterr().out
    assert "flash" in out and "PINS THIS STEP ENABLES: silkscreen 2 (pmod[4]), silkscreen 4 (pmod[5])" in out


# ---------------------------------------------------------------- verifier 112 finding 7 (M24, M09)

class RecordingMem:
    """pe_spim's window, recorded: every write, and VERSION for the constructor."""
    writes = []

    def __init__(self):
        pass

    def rd(self, off):
        import pe_spim
        return pe_spim.VERSION_VALUE if off == pe_spim.VERSION else 0

    def wr(self, off, v):
        RecordingMem.writes.append((off, v))


def test_off_really_writes_both_pmod_registers_zero(monkeypatch, capsys):
    """M24: `off` (the recovery after a SIGKILL) goes through the real Spim.pmod({}):
    PMOD0 and PMOD1 written 0, which kv260_top reads as every pad's OE off."""
    import pe_spim
    RecordingMem.writes = []
    monkeypatch.setattr(pe_spim, "SpimMem", RecordingMem)
    br.turn_off(guard=lambda: "protoemu3c48")
    assert RecordingMem.writes == [(pe_spim.PMOD0, 0), (pe_spim.PMOD1, 0)]
    assert "every PMOD pin is off" in capsys.readouterr().out


def test_the_board_rig_turns_every_pin_off_before_it_builds_anything(monkeypatch):
    """A run killed with SIGKILL leaves its mapping enabled. The next run's rig writes
    PMOD0 and PMOD1 zero first, before the chip's reset and the 2 s clock measurement
    of postfreeze_demo.HwRig."""
    import pe_spim
    import postfreeze_demo
    RecordingMem.writes = []
    monkeypatch.setattr(pe_spim, "SpimMem", RecordingMem)
    seen = []

    class FakeHw:
        def __init__(self):
            seen.append(list(RecordingMem.writes))
            self.spim, self.ident, self.f_clk, self.f_meas = "spim", {"clk_div": 24}, 50e6, 50e6
    monkeypatch.setattr(postfreeze_demo, "HwRig", FakeHw)
    rig = br.BoardRig()
    assert seen == [[(pe_spim.PMOD0, 0), (pe_spim.PMOD1, 0)]] and rig.spim == "spim" and not rig.model


def test_off_with_no_app_writes_nothing_and_says_so(monkeypatch):
    import pe_spim
    RecordingMem.writes = []
    monkeypatch.setattr(pe_spim, "SpimMem", RecordingMem)
    with pytest.raises(br.Refused, match="NOTHING WAS WRITTEN"):
        br.turn_off(guard=lambda: (_ for _ in ()).throw(br.Refused("no app")))
    assert RecordingMem.writes == []


@pytest.mark.parametrize("script", ["bench_parts.py", "bench_eth.py"])
def test_hw_day_refuses_while_a_bench_script_runs(tmp_path, script):
    """M09: the exclusion from hw_day's side (the bench side's is tested above)."""
    import time
    import hw_day
    proc = tmp_path / "proc"
    (proc / "4242").mkdir(parents=True)
    (proc / "4242" / "cmdline").write_bytes(b"python3\0protoemu3c/fpga/kv260/host/" + script.encode() + b"\0run\0x\0")
    assert hw_day.other_board_scripts(str(proc)) == [f"4242: {script}"]
    state = tmp_path / "state.json"
    state.write_text(json.dumps({"recover": time.time()}))
    with pytest.raises(hw_day.Refused, match=f"other board scripts are running: \\['4242: {script}'\\]"):
        hw_day.run_step(hw_day.BY_NAME["preflight"], str(state), make_rig=lambda: pytest.fail("mapped"),
                        read=lambda _: pytest.fail("asked"), out=lambda *_: None,
                        listapps_fn=lambda: pytest.fail("listapps"), proc=str(proc), lock=str(tmp_path / "lock"))
