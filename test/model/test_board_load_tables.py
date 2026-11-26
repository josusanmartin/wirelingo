"""A program with `.data` table words through the demo-board driver.

The desktop loader (pe.host.load_program) knows which words are tables and
does not check them as jumps. The board driver's pe.load() only saw a list of
words and checked every one: a table word below 2**27 (opcode field 0, JMP),
or with opcode field 13 (CALL), whose low ten bits are outside the core's
bank was refused, so `python -m pe.export`'s output for such a program could
not be loaded. pe.load() now takes the table indices as `data`, and pe.export
prints them. An instruction that jumps out of the bank is refused as before.
"""
import sys

import pytest

from pe import asm, export, host
from pe.modelhost import ModelHost
from test_micropython_driver import FakeTT, protoemu

TABLE = """
.program table
.wrap_target
    ldi r0, tbl
    mov osr, [r0]
    out null, 8
.wrap
tbl:
    .data 0x000003ff
    .data 0x00000100
"""
CORE, BASE = 1, 256


def image():
    prog = asm.assemble(TABLE)
    c = host.core_config(prog)
    wrap = (BASE + prog.wrap_bottom) | ((BASE + prog.wrap_top) << 16)
    return prog, dict(core=CORE, base=BASE, words=prog.relocate(BASE), wrap=wrap, **c)


def board():
    mh = ModelHost()
    return mh, protoemu.ProtoEmu(FakeTT(mh))


def test_the_board_loader_takes_table_words_named_as_data():
    prog, kw = image()
    assert sorted(prog.data) == [3, 4] and kw["words"][3:] == [0x3ff, 0x100]
    host.load_program(CORE, prog)                       # the desktop loader accepts the image
    mh, pe = board()
    before = [mh.chip.fetch(BASE + i) for i in range(5)]
    with pytest.raises(ValueError, match="JMP/CALL target leaves"):
        pe.load(**kw)                                   # 0x3ff read as `jmp 0x3ff`: outside core 1's bank
    assert [mh.chip.fetch(BASE + i) for i in range(5)] == before    # refused before any write
    pe.load(data=sorted(prog.data), **kw)
    assert [mh.chip.fetch(BASE + i) for i in range(5)] == kw["words"]
    pe.start(1 << CORE)
    seen = set()
    for _ in range(40):
        mh.step()
        seen.add(mh.chip.cores[CORE].osr)
    assert 0x3ff in seen and not mh.chip.cores[CORE].fault          # the core read its table word


def test_a_jump_out_of_the_bank_is_still_refused_beside_a_table():
    prog, kw = image()
    words = list(kw["words"])
    words[2] = 0x000003ff                               # an instruction, not a table word: jmp 0x3ff
    mh, pe = board()
    with pytest.raises(ValueError, match="JMP/CALL target leaves"):
        pe.load(**dict(kw, words=words), data=sorted(prog.data))
    words[2] = 13 << 27 | 0x3ff                         # call 0x3ff
    with pytest.raises(ValueError, match="JMP/CALL target leaves"):
        pe.load(**dict(kw, words=words), data=sorted(prog.data))
    assert mh.chip.fetch(BASE) == 0


def test_export_prints_the_table_indices_and_its_output_loads(monkeypatch, capsys, tmp_path):
    source = tmp_path / "table.pasm"
    source.write_text(TABLE)
    monkeypatch.setattr(sys, "argv", ["pe.export", str(source), "--core", str(CORE), "--profile", "tapeout"])
    export.main()
    snippet = capsys.readouterr().out
    assert snippet.rstrip().endswith("data=[3, 4])")
    mh, pe = board()
    exec(snippet, {"pe": pe})
    prog, kw = image()
    assert [mh.chip.fetch(BASE + i) for i in range(5)] == kw["words"]


def test_export_of_a_program_without_tables_is_as_it_was(monkeypatch, capsys, tmp_path):
    source = tmp_path / "plain.pasm"
    source.write_text(TABLE.replace(".data", ".word 0x30000000 ;"))     # two NOP-like raw words instead
    monkeypatch.setattr(sys, "argv", ["pe.export", str(source), "--core", str(CORE), "--profile", "tapeout"])
    export.main()
    assert "data=" not in capsys.readouterr().out
