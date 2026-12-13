"""Clock edge sensitivity in read-only post-route STA. These are scenarios only."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sta_nonlatch as sta  # noqa: E402

EXTRA = r"""
puts "== HOLD"
report_worst_slack -min -digits 6
puts "== TIGHT"
set_clock_uncertainty -hold 0.25 [all_clocks]
report_worst_slack -min -digits 6
puts "== INPUT"
foreach clock {clk sck} {
  puts "== CLK $clock"
  report_checks -from [get_clocks $clock] -path_group $clock -to $ends -path_delay max -group_path_count 1 -format full_clock_expanded -fields {input slew} -digits 6
}
puts "== MISO"
report_checks -from [get_clocks sck] -to [get_ports {uo_out[4] uo_out[5] uo_out[6] uo_out[7]}] -path_group sck -path_delay max -group_path_count 1 -format end -digits 6
puts "== ELECTRICAL"
report_check_types -max_slew -violators -digits 6
puts "== COMPLETE"
"""


def scenario(template, clock, spi):
    mark = 'read_sdc $::env(STA_SDC)'
    if template.count(mark) != 1 or not template.rstrip().endswith('puts "== END"'):
        raise ValueError("expected one complete non-latch script")
    lines = [mark]
    for port, slope in [('clk', clock), ('{ui_in[6]}', spi)]:
        if slope is not None:
            # The release's three stdcell views declare 2.5074 ns.
            if type(slope) is not int or not 1 <= slope <= 2507:
                raise ValueError("use 1..2507 integer ps within the release transition limit")
            lines.append(f"set_input_transition {slope/1000:.6f} [get_ports {port}]")
    return template.replace(mark, '\n'.join(lines)).replace('-digits 4', '-digits 6') + '\n' + EXTRA


def input_identity(run, folder, plan, corner):
    """Digest the files actually mounted, including the two Liberty models."""
    base, pdk = Path(plan["base"]), Path(plan["pdk"])
    for root in (base, pdk):
        if not root.is_absolute() or not root.is_dir():
            raise ValueError("missing STA mount")
        if folder.is_relative_to(root.resolve()):
            raise ValueError("choose an output folder outside the run and PDK")
    design = sta.receipts.sta_inputs(run)
    if run != base and design != sta.receipts.sta_inputs(base):
        raise ValueError("release view differs from mounted run")
    for path in [plan["netlist"], plan["sdc"], plan["spef"][corner]]:
        p = Path(path)
        if (not p.is_file() or not p.resolve().is_relative_to(base.resolve())
                or str(p.relative_to(base)) not in design):
            raise ValueError("unverified STA design input")
    libs = plan["libs"][corner]
    if (not libs or len(set(libs)) != len(libs)
            or any(not Path(p).is_relative_to(pdk) or not Path(p).is_file()
                   or not Path(p).resolve().is_relative_to(pdk.resolve()) for p in libs)):
        raise ValueError("missing, duplicate or unmounted Liberty input")
    return dict(design_inputs_sha256=hashlib.sha256(
                    json.dumps(design, sort_keys=True).encode()).hexdigest(),
                liberty_sha256=[sta.receipts.digest(p) for p in libs])


def once(run, folder, corner, period, clock, spi):
    run = run.resolve()
    folder = folder.resolve()
    if folder.is_relative_to(run):
        raise ValueError("choose a new output folder outside the run")
    if type(period) is not int or period <= 0:
        raise ValueError("positive period in integer picoseconds required")
    plan = sta.plan_of(run, period / 1000)
    matches = [c for c in plan["corners"] if c.startswith(f"nom_{corner}_")]
    if len(matches) != 1:
        raise ValueError("expected one matching corner")
    corner, = matches
    before = input_identity(run, folder, plan, corner)
    env = dict(plan["env"], STA_CORNER=corner, STA_LIBS=" ".join(plan["libs"][corner]),
               STA_NETLIST=plan["netlist"], STA_SPEF=plan["spef"][corner], STA_SDC=plan["sdc"],
               STA_TOP=plan["top"], STA_MACROS=" ".join(plan["macros"]), STA_ICG=sta.ICG)
    script = scenario(Path(sta.__file__).with_suffix('.tcl').read_text(), clock, spi)
    image = sta.run_image(run)
    if (not image or not re.fullmatch(r"sha256:[0-9a-f]{64}", image)
            or image != sta.run_image(Path(plan["base"]))):
        raise ValueError("missing original tool image ID")
    tcl = folder / "budget.tcl"
    mounts = [plan['base'], plan['pdk'], str(tcl)]
    if any("," in m or "\n" in m for m in mounts):
        raise ValueError("unsupported mount path")
    folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    tcl.write_text(script)
    cmd = ["docker", "run", "--pull=never", "--rm", "--network", "none", "--cpus=1",
           "--memory=3g", "-u", f"{os.getuid()}:{os.getgid()}", "-e", "HOME=/tmp",
           "--mount", f"type=bind,src={mounts[0]},dst={mounts[0]},readonly",
           "--mount", f"type=bind,src={mounts[1]},dst={mounts[1]},readonly",
           "--mount", f"type=bind,src={tcl},dst=/tmp/budget.tcl,readonly"]
    for key, value in sorted(env.items()):
        cmd.extend(["-e", f"{key}={value}"])
    cmd.extend([image, "sta", "-no_splash", "-exit", "/tmp/budget.tcl"])
    rpt = folder / "analysis.rpt"
    with rpt.open("x") as f:
        subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT, check=True)
    result = validate(rpt.read_text(), plan, corner, period, clock, spi)
    if (input_identity(run, folder, plan, corner) != before or tcl.read_text() != script
            or sta.run_image(run) != image):
        raise ValueError("STA inputs changed during analysis")
    result.update(image=image, sta_step=plan["step"],
                  scenario_sha256=sta.receipts.digest(tcl), **before)
    return result


def validate(report, plan, corner, period, clock, spi):
    """Check what OpenSTA actually read, including the slew at each clock port."""
    if any(x is not None and (type(x) is not int or not 1 <= x <= 2507 or 2*x >= period)
           for x in (clock, spi)):
        raise ValueError("clock transition outside study range")
    timing = sta.parse(report)
    if timing["corner"] != corner or timing["libs"] != plan["libs"][corner]:
        raise ValueError("STA corner or library mismatch")
    # OpenSTA prints six decimals from a single-precision period. For
    # example the report for 20,832 ps says 20.832001 ns on both clocks.
    ns = period / 1000
    f32 = struct.unpack("f", struct.pack("f", ns))[0]
    if (timing["clocks"] not in (dict(clk=v, sck=v) for v in (ns, round(f32, 6)))
            or len(re.findall(r"^CLOCK ", report, re.M)) != 2):
        raise ValueError("unexpected period or clocks")
    if re.search(r"^\s*(?:Error|Warning)\b", report, re.M | re.I) or not report.rstrip().endswith("== COMPLETE"):
        raise ValueError("incomplete or failed STA")
    counts = re.findall(r"^(== LATCH|ICG_PINS|== NONLATCH) (\d+)$", report, re.M)
    if (counts != [("== LATCH", "1536"), ("ICG_PINS", "79"), ("== NONLATCH", "5707")]
            or timing["latch"] is None):
        raise ValueError("endpoint population differs from the three-bank release")
    markers = ["== END", "== HOLD", "== TIGHT", "== INPUT", "== CLK clk", "== CLK sck",
               "== MISO", "== ELECTRICAL", "== COMPLETE"]
    found = re.findall(r"^== .+$", report[report.index("== END"):], re.M)
    if found != markers:
        raise ValueError("missing or repeated scenario sections")

    def part(a, b):
        return report.split("== " + a + "\n")[1].split("== " + b + "\n")[0]

    def slope(signal, expected, text):
        values = re.findall(r"^\s*([\d.]+)\s+[-.\d]+\s+[-.\d]+\s+[\^v] "
                            + re.escape(signal) + r" \(in\)$", text, re.M)
        actual = {round(float(v) * 1000, 3) for v in values}
        if actual != {expected if expected is not None else 0}:
            raise ValueError(f"unexpected {signal} transition in ps {actual}")
        return actual.pop()

    clk = slope("clk", clock, part("CLK clk", "CLK sck"))
    sck = slope("ui_in[6]", spi, part("CLK sck", "MISO"))
    pins = sta.END_RE.findall(part("MISO", "ELECTRICAL"))
    if not pins or any(not re.fullmatch(r"uo_out\[[4-7]\]", p[0]) for p in pins):
        raise ValueError("missing SPI read-data setup path")

    def hold(a, b):
        result, = re.findall(r"^worst slack min (\S+)$", part(a, b), re.M)
        return float(result)

    slacks = dict(all=timing["all"], nonlatch=timing["nonlatch"], hold=hold("HOLD", "TIGHT"),
                  hold_at_250ps=hold("TIGHT", "INPUT"), miso=min(float(p[4]) for p in pins))
    if not all(math.isfinite(x) for x in slacks.values()):
        raise ValueError("nonfinite slack")
    delta = slacks["hold"] - slacks["hold_at_250ps"]
    if not math.isclose(delta, 0.15, abs_tol=2e-6):
        raise ValueError("hold slack does not track the 100 to 250 ps change")
    if part("ELECTRICAL", "COMPLETE").strip():
        raise ValueError("review the maximum transition report")
    return dict(scope="sensitivity only", corner=corner, period_ps=period,
                reported_clock_ns=timing["clocks"]["clk"], clk_transition_ps=clk,
                sck_transition_ps=sck, endpoint=timing["nonlatch_endpoint"],
                endpoints={k.removeprefix("== ").lower(): int(n) for k, n in counts},
                slack_ps={k: round(v * 1000, 3) for k, v in slacks.items()})


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("worktree", type=Path, help="finished run with the original STA inputs")
    ap.add_argument("--out", type=Path, required=True, help="new private directory outside the run")
    ap.add_argument("--period-ps", type=int, default=20000, help="period of both clocks in ps")
    ap.add_argument("--clk-ps", type=int, help="override the project clock input transition, in ps")
    ap.add_argument("--sck-ps", type=int, help="override the host clock input transition, in ps")
    ap.add_argument("--corner", choices=("slow", "typ", "fast"), default="slow")
    args = ap.parse_args()
    result = once(args.worktree, args.out, args.corner, args.period_ps, args.clk_ps, args.sck_ps)
    data = json.dumps(result, indent=2, sort_keys=True, allow_nan=False)
    (args.out / "sensitivity.json").write_text(data + "\n")
    print(data)


if __name__ == "__main__":
    main()
