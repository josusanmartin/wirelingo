#!/usr/bin/env python3
"""Stage 4 check: wl_export against tools/pe/host.py, export.py and isa.disasm.

    python3 ocaml/test/host_parity.py

For every firmware/*.pasm (swd_probe excluded, never opened) that assembles:
the listing, the load_program writes, and the text of `python -m pe.export` on
the release chip's three cores (the default profile, pkg3) and on the other
profiles, with a few pin and clock options; the same for two v0.3 programs
written here (table reads, `.data` words that read as out-of-bank jumps, CMPW,
`!t`, `flag tog`, ticks); and isa.disasm on 200000 words (all opcodes and random
operands). Then two directed sets: command lines (CLI: a --define against the
file's .define, each pin and clock option outside its register field, options
that are wrong together) and host.load_program's keyword overrides, in and out
of range (OVERRIDES). An error compares by its message, the text after
"error: " on the last stderr line, and both exit statuses must be 2. Prints
counts; exit status 0 only if all agree and every count reaches its floor.

SPDX-License-Identifier: Apache-2.0
"""
import pathlib
import random
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "tools"))
sys.path.insert(0, str(REPO / "ocaml/test"))
from pe import asm, host, isa  # noqa: E402
from asm_parity import define_sets, firmware_files  # noqa: E402

WL = str(REPO / "ocaml/_build/default/bin/wl_export.exe")
ENV = {"PYTHONPATH": str(REPO / "tools"), "PYTHONDONTWRITEBYTECODE": "1", "PATH": "/usr/bin:/bin"}


# A drop below these means coverage was lost, even with nothing disagreeing.
FLOORS = {"files": 93, "v03_files": 2, "export": 1350, "export_err": 540, "writes": 235, "listing": 235,
          "cli": 15, "cli_err": 50, "overrides": 30, "overrides_err": 65}

# Command lines for python -m pe.export and wl_export, after the file name.
# eth10_match has `.define HIT 8`: the caller's --define wins over it.
CLI = {
    "eth10_match.pasm": [
        [], ["--define", "HIT=8"], ["--define", "HIT=9"], ["-D", "HIT=9"], ["-D", "HIT=0x9", "--core", "2"],
        ["--define", "HIT=9", "--define", "ETHERTYPE=0x0800"], ["--define", "HIT=9", "-D", "HIT=10"], ["--define", "UNUSED=1"],
        ["--define", "HIT=32"], ["--define", "HIT"], ["--define", "=3"], ["--define", "HIT="], ["--define", "HIT=abc"],
        ["--define", "HIT=010"], ["--program", "eth10_match"], ["--program", "nosuch"], ["--program", "nosuch", "-D", "HIT=32"],
    ],
    "uart_tx.pasm": [
        ["--out-pins", "8,1", "--side-pins", "8", "--clkdiv", "52.083"],
        ["--out-pins", "31,32", "--set-pins", "30,5", "--side-pins", "31", "--in-pins", "31", "--clkdiv", "65535.996"],
        ["--out-pins", "0x8,0b1", "--set-pins", "0,0", "--side-pins", "0", "--in-pins", "0", "--clkdiv", "1"],
        # each option outside its register field: an error, never masked into another pin or count
        ["--out-pins", "40,99"], ["--out-pins", "32,1"], ["--out-pins", "8,33"], ["--out-pins", "8"], ["--out-pins", "1,2,3"],
        ["--out-pins", "x,1"], ["--out-pins", "8,"], ["--out-pins", "08,1"],
        ["--set-pins", "3,9"], ["--set-pins", "32,1"], ["--set-pins", "3,6"], ["--set-pins", "3"], ["--set-pins", "1,2,3"],
        ["--side-pins", "99"], ["--side-pins", "32"], ["--side-pins", "-1"],
        ["--in-pins", "77"], ["--in-pins", "32"], ["--in-pins", "-1"],
        ["--clkdiv", "0.5"], ["--clkdiv", "65536"], ["--clkdiv", "65535.999"], ["--clkdiv", "-3"], ["--clkdiv", "nan"],
        ["--clkdiv", "0"], ["--clkdiv", "-0"], ["--clkdiv", "inf"], ["--clkdiv", "1e999"],
        # two things wrong: the first one export.py reports
        ["--out-pins", "40,99", "--set-pins", "3,9", "--in-pins", "77"], ["--set-pins", "3,9", "--out-pins", "40,99"],
        ["--set-pins", "3", "--out-pins", "40,99"], ["--set-pins", "3", "--out-pins", "8"], ["--set-pins", "3", "--in-pins", "77"],
        ["--in-pins", "77", "--side-pins", "99"], ["--in-pins", "77", "--clkdiv", "0.5"], ["--out-pins", "x,1", "--set-pins", "3"],
        ["--set-pins", "x,1", "--out-pins", "8"], ["--out-pins", "8", "--clkdiv", "0.5"],
        ["--profile", "tapeout", "--core", "2", "--out-pins", "40,99"], ["--profile", "tapeout", "--core", "2", "--out-pins", "8"],
        ["--core", "1", "--base", "0", "--in-pins", "77"], ["--define", "X", "--out-pins", "40,99"],
        # the core against the profile
        ["--core", "2"], ["--core", "3"], ["--core", "-1"], ["--profile", "pkg3", "--core", "2"], ["--profile", "pkg3", "--core", "3"],
        ["--profile", "tapeout", "--core", "1"], ["--profile", "tapeout", "--core", "2"], ["--profile", "full", "--core", "3"],
        ["--profile", "full", "--core", "4"], ["--base", "1023"], ["--base", "1024"], ["--base", "-1"], ["--core", "2", "--base", "511"],
        # CRC configuration (C_CRCCTRL, C_POLY_HI, C_CRC)
        ["--crc", "0x07,8"], ["--crc", "0x07,8,1,0", "--crc-init", "0xFF"],
        ["--crc", "0x04C11DB7,32,0,1", "--crc-init", "0xFFFFFFFF"],
        ["--crc", "0x1021,16,1,1", "--core", "2"],
        ["--crc-init", "0xFF"], ["--crc", "0x07"], ["--crc", "0x07,33"], ["--crc", "0x07,0"],
        ["--crc", "0x100000000,32"], ["--crc", "0x07,8,2,0"], ["--crc", "0x07,8", "--crc-init", "0x100000000"],
        # A partial polynomial, tap or seed must not become a zero register write.
        ["--crc", "0x,32"], ["--crc", "7,8,0b"], ["--crc", "7,8", "--crc-init", "0x"],
        ["--crc", "7,8", "--crc-init", "0o"], ["--crc", "7,8", "--crc-init", "0x7__7"],
        ["--crc", "7,8", "--crc-init", "1_"], ["--crc", "7,8", "--crc-init", "0_1"],
        ["--crc", "0x_04c1_1db7,3_2,00,0b_1", "--crc-init", "0X_FFFF_FFFF"],
        ["--crc", "7,8", "--crc-init", "000"],
    ],
}

# host.load_program keyword overrides, each given to wl_export --writes as an
# option. Python's bool, float and wrong-arity cases have no OCaml value.
OVERRIDE_SRC = {
    "plain.pasm": ".side_set 2\nnop side 1\n",
    "directives.pasm": ".program d\n.side_set 1 opt\n.out_pins 8 2\n.set_pins 4 1\n.side_pins 10\n.in_pins 16\n"
                       ".shift_out right autopull 8\n.shift_in left autopush 24\n.clkdiv 54.25\nnop side 1\n",
}
OVERRIDES = [
    {}, dict(in_pins=0), dict(in_pins=31), dict(in_pins=32), dict(in_pins=77), dict(in_pins=-1),
    dict(side_pins=0), dict(side_pins=31), dict(side_pins=32), dict(side_pins=99), dict(side_pins=-1),
    dict(out_pins=(0, 0)), dict(out_pins=(31, 32)), dict(out_pins=(40, 99)), dict(out_pins=(8, 33)), dict(out_pins=(32, 0)),
    dict(out_pins=(-1, 1)), dict(out_pins=(0, -1)), dict(out_pins=(8, 64)),
    dict(set_pins=(0, 0)), dict(set_pins=(30, 5)), dict(set_pins=(3, 9)), dict(set_pins=(3, 6)), dict(set_pins=(32, 1)),
    dict(set_pins=(-1, 0)), dict(set_pins=(3, 8)),
    dict(shift_out=(True, True, 32)), dict(shift_out=(False, True, 1)), dict(shift_out=(False, False, 0)),
    dict(shift_out=(True, False, 33)), dict(shift_out=(True, True, -1)),
    dict(shift_in=(False, True, 1)), dict(shift_in=(True, False, 32)), dict(shift_in=(True, True, 33)),
    dict(shift_in=(False, False, 0)), dict(shift_in=(False, True, 64)),
    dict(shift_out=(0, 1, 8), shift_in=(1, 0, 32)),
    dict(shift_out=(-1, 1, 32)), dict(shift_out=(1, 2, 1)),
    dict(shift_in=(2, 0, 8)), dict(shift_in=(0, -1, 32)), dict(shift_in=(False, 2, 32)),
    dict(clkdiv=0x100), dict(clkdiv=0x3415), dict(clkdiv=0xFFFFFF), dict(clkdiv=0), dict(clkdiv=255), dict(clkdiv=0x1000000),
    dict(clkdiv=1 << 40), dict(clkdiv=-1),
    dict(out_pins=(31, 32), set_pins=(30, 5), side_pins=31, in_pins=31, shift_out=(True, True, 32), shift_in=(False, True, 1),
         clkdiv=0xFFFFFF),
    # two out of range: the first one host.py checks
    dict(out_pins=(40, 99), set_pins=(3, 9)), dict(set_pins=(3, 9), side_pins=99), dict(side_pins=99, in_pins=77),
    dict(in_pins=77, shift_out=(False, False, 0)), dict(shift_out=(False, False, 0), shift_in=(True, True, 33)),
    dict(shift_in=(True, True, 33), clkdiv=0), dict(out_pins=(8, 33), clkdiv=0), dict(in_pins=32, clkdiv=255),
]


def override_args(kw):
    args = []
    for k, v in kw.items():
        args += ["--clkdiv-reg" if k == "clkdiv" else "--" + k.replace("_", "-"),
                 ",".join(str(int(x)) for x in v) if isinstance(v, tuple) else str(v)]
    return args

# v0.3 syntax (docs/isa.md section 5.2), which no firmware file used when this was
# written. A `.data` word is a table entry, not a jump, so load_program does not
# check its address field; the same word as `.word` must be refused.
V03 = {
    "v03_table.pasm": """
.program v03_table
top:
    ldi r1, t
    mov osr, [r1]
    mov r0, osr
    cmpw r0, 0xBEEF
    jmp !z, top
    mov osr, [r1] [2]
    mov r2, ticks
    in ticks, 16
    flag tog 2
    jmp !t, top
    call !t, top
    cmp r2, 40000
    mov pc, r2
t:  .data 0xBEEF
    .data 0x000003FF
""",
    "v03_word.pasm": """
.program v03_word
    mov osr, [r0]
    jmp 0
    .word 0x000003FF
""",
}


def assembles(text, d):
    try:
        asm.assemble_all(text, d)
        return True
    except asm.AsmError:
        return False


def last_err(s):
    """The message of a one-line error: what follows "error: " on the last stderr line."""
    t = s.strip().split("\n")
    return t[-1].partition(": error: ")[2] if t else ""


def same_error(py_rc, py_err, ml):
    """Both ended with status 2 and the same message (and there is one)."""
    return py_rc == ml.returncode == 2 and last_err(py_err) == last_err(ml.stderr) != ""


def main():
    n = {"files": 0, "v03_files": 0, "export": 0, "export_err": 0, "writes": 0, "listing": 0,
         "cli": 0, "cli_err": 0, "overrides": 0, "overrides_err": 0, "bad": 0}
    bad = []
    tmp = pathlib.Path(tempfile.mkdtemp())
    for name, text in V03.items():
        (tmp / name).write_text(text)
    v03 = [tmp / name for name in V03]
    for f in firmware_files() + v03:
        text = f.read_text()
        sets = define_sets(text)
        # sets[:3] are fixed sets for three firmwares, the rest discovered for this file;
        # up to three that assemble, the discovered ones first
        use = [d for d in sets[3:] if assembles(text, d)][:3] or [d for d in sets[:3] if assembles(text, d)]
        covered = False
        for d in use:
            try:
                progs = asm.assemble_all(text, d)
            except asm.AsmError:
                continue
            covered = True
            if len(progs) != 1:
                sel = [["--program", p.name] for p in progs if p.name]
            else:
                sel = [[]]
            defs = [x for k, v in d.items() for x in ("--define", f"{k}={v}")]
            opts = [[], ["--core", "1"], ["--out-pins", "8,3", "--side-pins", "10", "--in-pins", "16", "--clkdiv", "54.25"],
                    ["--core", "1", "--base", "300", "--set-pins", "1,2"], ["--profile", "full", "--core", "3"],
                    ["--base", "250"], ["--core", "2"], ["--profile", "tapeout", "--core", "2"]]
            for s in sel:
                for o in opts:
                    args = [str(f), *defs, *s, *o]
                    py = subprocess.run([sys.executable, "-m", "pe.export", *args], capture_output=True, text=True, env=ENV)
                    ml = subprocess.run([WL, *args], capture_output=True, text=True)
                    if py.returncode:
                        same = same_error(py.returncode, py.stderr, ml)
                        n["export_err"] += same
                    else:
                        same = py.stdout == ml.stdout and ml.returncode == 0
                        n["export"] += same
                    if not same:
                        n["bad"] += 1
                        bad.append((args, py.stdout[:300], py.stderr[-200:], ml.stdout[:300], ml.stderr[-200:]))
                p = progs[0] if not s else [q for q in progs if q.name == s[1]][0]
                base = p.origin if p.origin is not None else 0
                want = p.listing(base) + "\n"
                ml = subprocess.run([WL, "--listing", str(f), *defs, *s, "--base", str(base)], capture_output=True, text=True)
                n["listing"] += want == ml.stdout
                if want != ml.stdout:
                    n["bad"] += 1
                    bad.append(("listing", f.name, want[:400], ml.stdout[:400], ml.stderr[-200:]))
                try:
                    w = host.load_program(0, p)
                except ValueError:
                    continue
                want = "".join(f"{a} {b}\n" for a, b in w)
                ml = subprocess.run([WL, "--writes", str(f), *defs, *s], capture_output=True, text=True)
                n["writes"] += want == ml.stdout
                if want != ml.stdout:
                    n["bad"] += 1
                    bad.append(("writes", f.name, want[:300], ml.stdout[:300], ml.stderr[-200:]))
        n["v03_files" if f in v03 else "files"] += covered
    # directed command lines
    for name, cases in CLI.items():
        for o in cases:
            args = [str(REPO / "firmware" / name), *o]
            py = subprocess.run([sys.executable, "-m", "pe.export", *args], capture_output=True, text=True, env=ENV)
            ml = subprocess.run([WL, *args], capture_output=True, text=True)
            if py.returncode:
                same = same_error(py.returncode, py.stderr, ml)
                n["cli_err"] += same
            else:
                same = py.stdout == ml.stdout and ml.returncode == 0
                n["cli"] += same
            if not same:
                n["bad"] += 1
                bad.append((name, o, py.returncode, py.stdout[:300], py.stderr[-300:], ml.returncode, ml.stdout[:300], ml.stderr[-300:]))
    # directed keyword overrides: host.load_program against wl_export --writes
    for name, text in OVERRIDE_SRC.items():
        (tmp / name).write_text(text)
        prog = asm.assemble(text)
        for kw in OVERRIDES:
            ml = subprocess.run([WL, "--writes", str(tmp / name), *override_args(kw)], capture_output=True, text=True)
            try:
                want = "".join(f"{a} {b}\n" for a, b in host.load_program(0, prog, **kw))
            except ValueError as e:
                same = same_error(2, f"host: error: {e}", ml)
                n["overrides_err"] += same
            else:
                same = want == ml.stdout and ml.returncode == 0
                n["overrides"] += same
            if not same:
                n["bad"] += 1
                bad.append((name, kw, ml.returncode, ml.stdout[:300], ml.stderr[-300:]))
    rng = random.Random(1)
    words = [(op << 27) | rng.getrandbits(27) for op in range(32) for _ in range(1000)] + \
        [rng.getrandbits(32) for _ in range(168000)]
    py = "".join(isa.disasm(w) + "\n" for w in words)
    ml = subprocess.run([WL, "--disasm"], input="".join(f"{w:08x}\n" for w in words), capture_output=True, text=True)
    same = py == ml.stdout
    print(f"disasm words {len(words)} {'agree' if same else 'DISAGREE'}")
    if not same:
        n["bad"] += 1
        for a, b, w in zip(py.split("\n"), ml.stdout.split("\n"), words):
            if a != b:
                print(f"{w:08x}: py {a!r} ml {b!r}")
                break
    print(n)
    for b in bad[:6]:
        print("DISAGREE", str(b)[:900])
    low = {k: (n[k], v) for k, v in FLOORS.items() if n[k] < v}
    if low:
        print("BELOW FLOOR (got, floor):", low)
    sys.exit(1 if n["bad"] or low else 0)


if __name__ == "__main__":
    main()
