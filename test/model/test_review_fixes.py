"""Regression test for lazy Core._src ticks:read coverage."""
from pe import asm, host
from pe.modelhost import ModelHost


def test_core_src_ticks_read_coverage_is_not_vacuous():
    """Reading non-TICKS sources (PINS, ISR, STATUS, PC, LR) must not fire
    cover('ticks:read'); reading TICKS must fire it."""
    mh = ModelHost(ncores=3, nbanks=3)
    prog = asm.assemble("""
.program no_ticks
    mov r0, pins
    mov r1, isr
    mov r2, status
    mov r3, pc
    mov r0, lr
    halt
""")
    mh.apply(host.load_program(0, prog, 0, clkdiv=1 << 8))
    mh.start(1)
    mh.step(20)
    assert mh.chip.cores[0].halted
    assert "ticks:read" not in mh.chip.stats

    mh2 = ModelHost(ncores=3, nbanks=3)
    prog2 = asm.assemble("""
.program reads_ticks
    mov r0, ticks
    halt
""")
    mh2.apply(host.load_program(0, prog2, 0, clkdiv=1 << 8))
    mh2.start(1)
    mh2.step(20)
    assert mh2.chip.cores[0].halted
    assert mh2.chip.stats.get("ticks:read", 0) == 1
