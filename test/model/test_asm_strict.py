"""Assembler and host inputs that used to be accepted silently
(tools/pe/asm.py, tools/pe/host.py): a caller's define against the file's
`.define`, operands after a mnemonic that takes none, a directive with a
missing argument, and keyword overrides outside their register field. None
of this changes what correct source assembles to: test_firmware_words.py."""
import pathlib
import sys

import pytest

from pe import asm, export, host, timing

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
    """The audit's case: eth10_match `.define`s HIT 8; --define HIT=9 was ignored."""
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
