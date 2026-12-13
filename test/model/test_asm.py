"""Assembler self-test: every mnemonic form encodes to what the disassembler reads back."""
import pytest

from pe import asm, host, isa

CASES = {
    "nop": "mov null, null",
    "jmp 5": "jmp 5",
    "jmp !r1, 7": "jmp !r1, 7",
    "jmp r2, 7": "jmp r2, 7",
    "jmp r3--, 9": "jmp r3--, 9",
    "jmp pin 17, 3": "jmp pin 17, 3",
    "jmp !pin uio4, 3": "jmp !pin 4, 3",
    "jmp z, 1": "jmp z, 1", "jmp !z, 1": "jmp !z, 1", "jmp c, 1": "jmp c, 1", "jmp !c, 1": "jmp !c, 1",
    "jmp t, 1": "jmp t, 1", "jmp !osre, 1": "jmp !osre, 1", "jmp txne, 1": "jmp txne, 1",
    "jmp rxf, 1": "jmp rxf, 1", "jmp f 3, 1": "jmp f 3, 1", "jmp !f 7, 1": "jmp !f 7, 1",
    "wait 1 pin 9": "wait 1 pin 9", "wait 0 pin ui2": "wait 0 pin 18",
    "wait rise 3": "wait rise 3", "wait fall 3 if pin 4 == 1": "wait fall 3 if pin 4 == 1",
    "wait edge v2 timeout r1": "wait edge 26 timeout r1",
    "wait 1 flag 5 clear": "wait 1 flag 5 clear", "wait 0 flag 2 timeout": "wait 0 flag 2 timeout r3",
    "wait pins != r1 mask 0x0F timeout r2": "wait pins != r1 mask 0x0f timeout r2",
    "wait pins != x": "wait pins != r0 mask 0xff",
    "in pins, 8": "in pins, 8", "in r2, 32": "in r2, 32", "in null, 1": "in null, 1",
    "out pindirs, 3": "out pindirs, 3", "out pc, 5": "out pc, 5", "out isr, 16": "out isr, 16",
    "push": "push block", "push iffull noblock": "push iffull noblock",
    "pull ifempty": "pull ifempty block", "pull noblock": "pull noblock",
    "mov isr, ::osr": "mov isr, ::osr", "mov r1, ~pins": "mov r1, ~pins", "mov pc, r2": "mov pc, r2",
    "mov r0, status": "mov r0, status", "mov r3, flags": "mov r3, flags",
    "set pins, 21": "set pins, 21", "set pindirs, 3": "set pindirs, 3",
    "ldi r2, 65535": "ldi r2, 65535",
    "add r0, 8191": "add r0, 8191", "sub r1, r2": "sub r1, r2", "and r2, 7": "and r2, 7",
    "or r3, r0": "or r3, r0", "xor r0, 3": "xor r0, 3", "shl r1, 4": "shl r1, 4",
    "shr r1, r3": "shr r1, r3", "cmp r3, 0x50": "cmp r3, 80",
    "pin 5, lo": "pin 5, lo", "pin uo2, hi": "pin 10, hi", "pin 3, toggle": "pin 3, toggle", "pin 0, hiz": "pin 0, hiz",
    "flag set 6": "flag set 6", "flag clr 1": "flag clr 1",
    "halt": "halt",
    "call 12": "call 12", "call !r2, 7": "call !r2, 7", "call !pin uio3, 4": "call !pin 3, 4",
    "ret": "mov pc, lr", "mov r1, lr": "mov r1, lr", "mov lr, r3": "mov lr, r3",
}


def test_roundtrip():
    for src, want in CASES.items():
        p = asm.assemble(src + "\n")
        assert isa.disasm(p.words[0]) == want, (src, isa.disasm(p.words[0]))


def test_call_is_relocated():
    p = asm.assemble("call sub\njmp 0\nsub: ret\n")
    assert p.relocate(256)[:2] == [isa.enc(isa.OP_CALL, 0, 258), isa.enc(isa.OP_JMP, 0, 256)]


@pytest.mark.parametrize("source, defines, message", [
    (".define RX 16\n.in_pins RX\nRX: wait fall RX", None, "line 3: label 'RX' conflicts with a constant"),
    (".in_pins RX\nRX: wait fall RX", {"RX": 16}, "line 2: label 'RX' conflicts with a constant"),
    ("RX: wait fall RX\n.define RX 16\n.in_pins RX", None, "line 2: constant 'RX' conflicts with a label"),
])
def test_labels_and_explicit_constants_cannot_share_a_name(source, defines, message):
    with pytest.raises(asm.AsmError) as error:
        asm.assemble(source, defines)
    assert str(error.value) == message


def test_pin_alias_labels_and_program_local_constants():
    transmit, receive = asm.assemble_all(
        ".program transmit\n"
        "p1: jmp p1\n"
        ".program receive\n"
        ".define p1 16\n"
        "wait fall p1\n"
    )
    assert isa.disasm(transmit.words[0]) == "jmp 0"
    assert isa.disasm(receive.words[0]) == "wait fall 16"


@pytest.mark.parametrize("directive", [".word", ".data"])
@pytest.mark.parametrize("expr", ["-2147483649", "0x100000000", "(1 << 64) | 0xa5"])
def test_out_of_range_raw_words_are_rejected(directive, expr):
    with pytest.raises(asm.AsmError) as error:
        asm.assemble(f"nop\n{directive} {expr}")
    assert str(error.value) == f"line 2: {directive} value must fit in 32 bits"


@pytest.mark.parametrize("directive", [".word", ".data"])
@pytest.mark.parametrize("expr, word", [
    ("-2147483648", 0x80000000),
    ("-1", 0xFFFFFFFF),
    ("0", 0),
    ("0xFFFFFFFF", 0xFFFFFFFF),
    ("((1 << 64) | 0xa5) & 0xffffffff", 0xA5),
])
def test_raw_words_keep_their_bits(directive, expr, word):
    program = asm.assemble(f"{directive} {expr}")
    assert program.relocate(256) == [word]
    assert program.data == ({0} if directive == ".data" else set())


def test_side_delay():
    p = asm.assemble(".side_set 2 opt\n out pins, 1 side 2 [3]\n nop\n")
    op, sd, _ = isa.fields(p.words[0])
    assert sd == (1 << 7) | (2 << 5) | 3  # 5 delay bits, side at [6:5], enable at [7]
    assert isa.fields(p.words[1])[1] == 0


def test_clkdiv_rounding_carries():
    assert asm.assemble(".clkdiv 1.999\nnop").config["clkdiv"] == (2, 0)
    assert asm.assemble(".clkdiv 2.999\nnop").config["clkdiv"] == (3, 0)
    assert asm.assemble(".clkdiv 2.5\nnop").config["clkdiv"] == (2, 128)
    assert host.clkdiv_for(48e6, 48e6 / 1.999) == 2 << 8
    for bad in ("0.5", "65536"):
        with pytest.raises(asm.AsmError):
            asm.assemble(f".clkdiv {bad}\nnop")


@pytest.mark.parametrize("directive", [
    ".side_set -1", ".side_set 5", ".out_pins -1 1", ".out_pins 32 1",
    ".out_pins 0 -1", ".out_pins 0 33", ".out_pins 0 64",
    ".set_pins -1 1", ".set_pins 32 1", ".set_pins 0 -1",
    ".set_pins 0 6", ".set_pins 0 8", ".side_pins -1", ".side_pins 32",
    ".in_pins -1", ".in_pins 32",
])
def test_pin_directives_do_not_silently_wrap(directive):
    with pytest.raises(asm.AsmError, match=r"line 1: .* must be"):
        asm.assemble(directive + "\nnop")


@pytest.mark.parametrize("base", [0, 31])
@pytest.mark.parametrize("out_count,set_count", [(0, 0), (32, 5)])
def test_pin_directive_boundaries_preserve_encoded_fields(base, out_count, set_count):
    prog = asm.assemble(f".out_pins {base} {out_count}\n.set_pins {base} {set_count}\n"
                        f".side_pins {base}\n.in_pins {base}\n.side_set 4 opt\nnop side 15")
    cfg = host.core_config(prog)
    assert cfg["pinctrl0"] == base | out_count << 8 | base << 16 | set_count << 24
    assert cfg["pinctrl1"] == base | 4 << 8 | 1 << 12 | base << 16
    assert isa.fields(prog.words[0])[1] == 0xF8


@pytest.mark.parametrize("src", [
    "pull blcok",                       # typo used to mean `pull block`
    "push iffull ifempty",
    "pull block noblock",
    "out osr, 8",                       # OUT to OSR only discards (docs/isa.md)
    "out status, 4",
    ".shift_out rigth autopull 8\nnop",  # typo used to select left
    ".shift_in left autopull\nnop",     # autopull belongs to .shift_out
    ".shift_out right 8 16\nnop",
    ".shift_out right 33\nnop",
    ".fifo join_rx\nnop",
    "ldi r0",                           # missing operands used to raise IndexError
    "set pins",
    "pin 3",
    "flag set",
    "add r0",
    "wait pins != r0 mask 256",         # 8-bit mask
    "wait pins != r0 if pin 3 == 1",    # kind 7 has no qualifier (its bits are the mask)
    "wait pins != 5",
    "wait pins != r0 0x0F",
    "out lr, 4",                        # OUT to LR only discards (MOV writes it)
    "call",
    "call 1024",
])
def test_rejects_malformed(src):
    with pytest.raises(asm.AsmError):
        asm.assemble(src)
