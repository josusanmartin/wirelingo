"""Registered fetch on adjacent internal CTRL and IMEM writes (ISA §§3, 5.3).

SPI words cannot arrive one clock apart. These are pe_chip bus operations.
"""
import pytest

from pe import asm, sim


def write(chip, addr, word):
    chip.step(we=True, addr=addr, wdata=word)


def load(chip, base, source):
    for offset, word in enumerate(asm.assemble(source).words):
        write(chip, base + offset, word)


@pytest.mark.parametrize("bank_words", [16, 256])
@pytest.mark.parametrize("restart", [False, True])
def test_enable_edge_reads_old_instruction_once(bank_words, restart):
    chip = sim.Chip(bank_words=bank_words, ncores=2, nbanks=2)
    load(chip, 0, "add r0, 1")
    write(chip, sim.core_reg(0, sim.C_WRAP), 0)
    load(chip, 256, "ldi r0, 0xaa")
    write(chip, sim.core_reg(1, sim.C_WRAP), (256 << 16) | 256)
    write(chip, sim.A_CTRL, 1)
    chip.step()
    write(chip, sim.A_CTRL, 3 | (restart << 9))
    assert chip.enable == 1
    load(chip, 256, "ldi r0, 0xbb")
    assert chip.enable == 3
    chip.step()
    assert chip.read(sim.core_reg(1, sim.C_R0)) == 0xAA
    assert chip.read(sim.core_reg(0, sim.C_R0)) == 3
    chip.step()
    assert chip.read(sim.core_reg(1, sim.C_R0)) == 0xBB


@pytest.mark.parametrize("bank_words, expected", [(256, 0xAA), (16, 0xCC)])
def test_enable_edge_restart_at_different_entry(bank_words, expected):
    chip = sim.Chip(bank_words=bank_words)
    load(chip, 0, "ldi r0, 0xaa\nldi r0, 0xcc")
    write(chip, sim.core_reg(0, sim.C_ENTRY), 1)
    write(chip, sim.A_CTRL, 0x101)
    load(chip, 1, "ldi r0, 0xbb")
    assert chip.cores[0].pc == 1
    chip.step()
    # The SRAM holds PC 0's word. The flop bank reads ENTRY before writing it.
    assert chip.read(sim.core_reg(0, sim.C_R0)) == expected


@pytest.mark.parametrize("bank_words, expected", [(256, 0xAA), (16, 0xCC)])
def test_enable_edge_after_table_read(bank_words, expected):
    chip = sim.Chip(bank_words=bank_words)
    load(chip, 0, "ldi r0, 3\nmov osr, [r0]\nldi r1, 0xcc\nldi r1, 0xaa")
    write(chip, sim.A_CTRL, 1)
    chip.step()
    write(chip, sim.A_CTRL, 0)
    write(chip, sim.A_CTRL, 1)  # table read on the last enabled clock
    assert chip.enable == 0 and chip.cores[0].pc == 2
    load(chip, 2, "ldi r1, 0xbb")
    assert chip.read(sim.core_reg(0, sim.C_OSR)) == chip.fetch(3)
    chip.step()
    # The held SRAM output here was table data, not the word at PC 2.
    assert chip.read(sim.core_reg(0, sim.C_R0 + 1)) == expected


def test_no_pending_read_for_absent_core():
    chip = sim.Chip(ncores=2, nbanks=4)
    write(chip, sim.A_CTRL, 7)
    load(chip, 512, "ldi r0, 1")
    assert chip.fetch(512) != 0
    assert all(core._prefetch is None for core in chip.cores)
