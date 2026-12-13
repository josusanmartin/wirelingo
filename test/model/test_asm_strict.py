"""Assembler and host inputs that used to be accepted silently
(tools/pe/asm.py, tools/pe/host.py): a caller's define against the file's
`.define`, operands after a mnemonic that takes none, a directive with a
missing argument, and keyword overrides outside their register field. None
of this changes what correct source assembles to: test_firmware_words.py."""
import pathlib
import sys

import pytest

from pe import asm, export, host, run, timing
from pe.profile import PKG3

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"
SRC = ".define HIT 8\n.define MASK 1 << HIT\nldi r0, MASK\npin HIT, hi\n"


def test_the_callers_define_wins_over_the_files():
    default = asm.assemble(SRC)
    assert default.words == asm.assemble("ldi r0, 256\npin 8, hi\n").words
    for given in ({"HIT": 9}, {"HIT": 9, "UNUSED": 1}):
        assert asm.assemble(SRC, given).words == asm.assemble("ldi r0, 512\npin 9, hi\n").words   # MASK follows
    assert asm.assemble(SRC, {"HIT": 8}).words == default.words
    assert asm.assemble(SRC, {"MASK": 3}).words == asm.assemble("ldi r0, 3\npin 8, hi\n").words
    # a file may still redefine its own constant; a caller's name still cannot be a label
    assert asm.assemble(".define N 1\n.define N N + 1\nldi r0, N\n").words == asm.assemble("ldi r0, 2\n").words
    with pytest.raises(asm.AsmError, match="label 'HIT' conflicts with a constant"):
        asm.assemble("HIT: nop\n", {"HIT": 9})
    # each .program block of a file sees the caller's value
    two = asm.assemble_all(".program a\n.define K 1\nldi r0, K\n.program b\n.define K 2\nldi r0, K\n", {"K": 7})
    assert [p.words for p in two] == [asm.assemble("ldi r0, 7\n").words] * 2


def test_define_on_the_command_lines_reaches_a_defined_name(monkeypatch, capsys):
    """eth10_match `.define`s HIT 8; --define HIT=9 used to be ignored."""
    text = (FW / "eth10_match.pasm").read_text()
    assert asm.assemble(text, {"HIT": 9}).words != asm.assemble(text).words

    def shown(*args):
        export.main([str(FW / "eth10_match.pasm"), *args])
        return capsys.readouterr().out
    plain = shown()
    assert shown("--define", "HIT=8") == plain and shown("-D", "HIT=9") == shown("--define", "HIT=9") != plain
    words = [f"{w:#x}" for w in asm.assemble(text, {"HIT": 9}).words]
    assert f"words=[{', '.join(words)}]" in shown("--define", "HIT=9")
    assert timing.main([str(FW / "uart_tx.pasm"), "--define", "UNUSED=1"]) == 0     # pe.timing takes both spellings
    assert timing.main([str(FW / "uart_tx.pasm"), "-D", "UNUSED=1"]) == 0


@pytest.mark.parametrize("line", ["nop r0", "halt 3", "ret 5", "nop nop", "nop [3] x", "halt , ", "ret lr"])
def test_trailing_operands_are_errors(line):
    name = line.split()[0]
    with pytest.raises(asm.AsmError, match=f"line 2: {name} takes no operands: '"):
        asm.assemble("nop\n" + line + "\n")


def test_bare_mnemonics_still_take_side_and_delay():
    prog = asm.assemble(".side_set 1 opt\nnop\nNOP [3]\nret side 1\nhalt side 0 [2]\nnop side 1 [7]\n")
    assert [f"{w:08x}" for w in prog.words] == ["30041000", "301c1000", "36059c00", "64100000", "363c1000"]


@pytest.mark.parametrize("line, n", [(".side_set", 1), (".clkdiv", 1), (".out_pins 8", 2), (".out_pins", 2),
                                     (".set_pins 3", 2), (".side_pins", 1), (".in_pins", 1)])
def test_directive_with_a_missing_argument_names_the_line(line, n):
    with pytest.raises(asm.AsmError, match=rf"line 3: {line.split()[0]} needs {n} argument\(s\): '{line}'"):
        asm.assemble("nop\n\n" + line + "\nnop\n")


@pytest.mark.parametrize("kw, message", [
    (dict(in_pins=77), "in_pins must be a pin base 0..31, got 77"),
    (dict(in_pins=-1), "in_pins must be a pin base"),
    (dict(side_pins=99), "side_pins must be a pin base 0..31, got 99"),
    (dict(side_pins=True), "side_pins must be a pin base"),
    (dict(out_pins=(40, 99)), "out_pins must be (base 0..31, count 0..32), got (40, 99)"),
    (dict(out_pins=(8, 33)), "out_pins must be"),
    (dict(out_pins=8), "out_pins must be"),
    (dict(set_pins=(3, 9)), "set_pins must be (base 0..31, count 0..5), got (3, 9)"),
    (dict(set_pins=(32, 1)), "set_pins must be"),
    (dict(shift_in=(True, True, 33)), "shift_in must be (right, auto, threshold 1..32)"),
    (dict(shift_out=(False, False, 0)), "shift_out must be"),
    (dict(clkdiv=0), "clkdiv must be a CLKDIV register value 0x100..0xFFFFFF"),
    (dict(clkdiv=255), "clkdiv must be"),
    (dict(clkdiv=1 << 40), "clkdiv must be"),
    (dict(clkdiv=52.083), "clkdiv must be"),
])
def test_out_of_range_overrides_are_errors_not_masked(kw, message):
    prog = asm.assemble("nop\n")
    for call in (lambda: host.core_config(prog, **kw), lambda: host.load_program(0, prog, **kw)):
        with pytest.raises(ValueError) as e:
            call()
        assert message in str(e.value)


def test_in_range_overrides_keep_their_fields():
    prog = asm.assemble(".side_set 2\nnop side 1\n")
    c = host.core_config(prog, out_pins=(31, 32), set_pins=[30, 5], side_pins=31, in_pins=31,
                         shift_out=(True, True, 32), shift_in=(False, True, 1), clkdiv=0xFFFFFF)
    assert c == dict(clkdiv=0xFFFFFF, pinctrl0=31 | (32 << 8) | (30 << 16) | (5 << 24),
                     pinctrl1=31 | (2 << 8) | (31 << 16), shiftctrl=1 | 4 | 8 | (0 << 8) | (1 << 16))
    assert host.core_config(prog) == dict(clkdiv=0x100, pinctrl0=0, pinctrl1=2 << 8, shiftctrl=0)
    assert host.core_config(prog, clkdiv=host.clkdiv_for(48e6, 8 * 115200))["clkdiv"] == 0x3415


@pytest.mark.parametrize("key", ["shift_out", "shift_in"])
@pytest.mark.parametrize("field", [0, 1])
@pytest.mark.parametrize("bad", [-1, 2, 0x100, "1", 1.0, None])
def test_shift_flags_cannot_write_neighboring_fields(key, field, bad):
    # In particular, shift_in=(False, 2, 32) used to set FJOIN_TX (bit 4)
    # instead of AUTOPUSH (bit 3). The timing checker assumed AUTOPUSH.
    prog = asm.assemble("push block")
    value = [False, False, 32]
    value[field] = bad
    kw = {key: value}
    for call in (lambda: host.core_config(prog, **kw), lambda: host.load_program(0, prog, **kw),
                 lambda: timing.Checker(prog, **kw)):
        with pytest.raises(ValueError, match=key):
            call()


def test_shift_bits_encode_exactly_and_keep_fifo_mode():
    for join in (0, 1):
        prog = asm.assemble((".fifo join_tx\n" if join else "") + "nop")
        for bits in range(16):
            for cast in (int, bool):
                out_r, in_r, pull, push = [cast(bits >> i & 1) for i in range(4)]
                kw = dict(shift_out=(out_r, pull, 32), shift_in=[in_r, push, 7])
                assert host.core_config(prog, **kw)["shiftctrl"] == bits | join << 4 | 7 << 16
                chk = timing.Checker(prog, **kw)
                assert (chk.autopull, chk.autopush, chk.pull_th, chk.push_th) == (pull, push, 32, 7)
    prog.config["fjoin"] = 16  # would spill into PULL_THRESH
    with pytest.raises(ValueError, match="fjoin"):
        host.core_config(prog)


def test_pin_expressions_select_the_requested_pads():
    source = """.define Offset 0
.side_set 1 opt
.side_pins uo0 + Offset
.in_pins ui0 + 1
.shift_in left autopush 1
in pins, 1 side 1 [ Offset + 1 ]
halt
"""
    prog = asm.assemble(source, {"Offset": 2})
    mh, _, rx, _ = run.simulate(host.load_program(0, prog, profile=PKG3), 0, PKG3, 16, ui=2)
    assert mh.chip.outputs() == (4, 0, 0)
    assert rx == [1]


def test_side_options_select_direction_in_either_order():
    for options in ("opt pindirs", "PiNdIrS OPT"):
        prog = asm.assemble(f".side_set 1 {options}\n.side_pins uio0\nnop [ 1 + 2 ] side 1\nhalt")
        mh, _, _, _ = run.simulate(host.load_program(0, prog, profile=PKG3), 0, PKG3, 16)
        assert mh.chip.outputs() == (0, 0, 1)


@pytest.mark.parametrize("directive", [
    ".wrap 0", ".wrap_target here", ".program x y", ".programX", ".shift_out left autopull autopull",
    ".shift_in left autopush 1 autopush", ".side_set 1 pindir", ".side_set 1 opt OPT", ".side_set 1 opt, pindirs", ".side_set 1 [opt]",
    ".in_pins ui0 1", ".side_pins 31 + 1", ".side_pins uo0, 1", ".clkdiv 48 / 8",
    ".out_pins uo0 1 + 1", ".set_pins 1 2 3", ".shift_in left autopush 4 + 4",
])
def test_directives_never_ignore_trailing_fields(directive):
    with pytest.raises(asm.AsmError, match="line 2:"):
        asm.assemble("nop\n" + directive)


@pytest.mark.parametrize("source,message", [
    ("[3]", "expected instruction before suffix"),
    ("jmp , 1", "missing jump condition"), ("call , 1", "missing jump condition"),
    (".clkdiv inf", "clock divider must be finite"), (".clkdiv -1e999", "clock divider must be finite")
])
def test_malformed_assembly_reports_line(source, message):
    with pytest.raises(asm.AsmError, match=f"line 2: {message}"):
        asm.assemble("nop\n" + source)


@pytest.mark.parametrize("divider", ["0", "-0", "inf", "1e999"])
def test_bad_explicit_divider_is_not_a_default(divider, capsys):
    for command in (export, run):
        with pytest.raises(SystemExit) as error:
            command.main([str(FW / "uart_tx.pasm"), "--clkdiv", divider])
        assert error.value.code == 2
        result = capsys.readouterr()
        assert not result.out and "clock divider" in result.err and "Traceback" not in result.err
