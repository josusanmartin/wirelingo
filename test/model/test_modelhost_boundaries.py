"""Host helpers must respect registered CTRL and the two hardware FIFO roles."""
import pytest

from pe import asm, host, sim
from pe.modelhost import ModelHost
from pe.postfreeze import PinLog


@pytest.mark.parametrize("pending", [0, 1, 5])
def test_start_keeps_the_pending_enable_mask(pending):
    mh = ModelHost(ncores=3, nbanks=3)
    mh.write(512, asm.assemble("halt").words[0])
    mh.write(sim.A_CTRL, 4)
    mh.step()
    mh.write(sim.A_CTRL, pending | (1 << 8) | (1 << 16))
    mh.start(2)
    assert mh.chip.ctrl_pend == (pending | 2 | (2 << 8))
    mh.step()
    assert mh.chip.enable == (pending | 2)


def test_adjacent_starts_enable_both_cores():
    mh = ModelHost(ncores=3, nbanks=3)
    for i in (0, 1):
        mh.apply(host.load_program(i, asm.assemble("halt")))
    mh.start(1)
    mh.start(2)
    mh.step(2)
    assert mh.chip.enable == 3
    assert [c.ticks for c in mh.chip.cores[:2]] == [2, 1]


@pytest.mark.parametrize("recording", [False, True])
@pytest.mark.parametrize("joined", [False, True])
def test_pop_all_is_bounded_by_the_readable_queue_at_entry(recording, joined, monkeypatch):
    mh = ModelHost(ncores=3, nbanks=3)
    if joined:
        mh.write(sim.core_reg(0, sim.C_SHIFTCTRL), 1 << 4)
        mh.push(0, 0xFEDCBA98)
        mh.step()
        assert mh.chip.cores[0].rxf == [0xFEDCBA98]
        expected = []
    else:
        mh.apply(host.load_program(0, asm.assemble(".shift_in left autopush 32\nin ticks, 32")))
        mh.start(1)
        mh.step(4)
        assert mh.chip.cores[0].rxf == [0, 1, 2]
        expected = [0, 1, 2]
    reads = []
    read = mh.read

    def checked_read(*args, **kwargs):
        assert len(reads) < len(expected), "drain continued past its snapshot"
        reads.append(read(*args, **kwargs))
        return reads[-1]

    monkeypatch.setattr(mh, "read", checked_read)
    reader = PinLog(mh, lambda m: m.chip.cycle, 1) if recording else mh
    start = mh.chip.cycle
    assert reader.pop_all(0) == reads == expected
    assert mh.chip.cycle == start + 3 * len(expected)
    if recording:
        assert [t for t, _ in reader.log] == list(range(start, mh.chip.cycle + 1, 3))
    assert mh.chip.cores[0].rxf[0] == (0xFEDCBA98 if joined else 3)


@pytest.mark.parametrize("bad", [-1, 16, 0x100, 0x10000, 1 << 64, False, True, 1.0, "1", None])
def test_bad_start_mask_does_not_advance_pending_ctrl_or_clear_fifo(bad):
    mh = ModelHost(ncores=3, nbanks=3)
    mh.push(0, 123)
    mh.write(sim.A_CTRL, 4)
    cycle = mh.chip.cycle
    with pytest.raises(ValueError, match="mask"):
        mh.start(bad)
    assert mh.chip.cycle == cycle and mh.chip.ctrl_pend == 4
    mh.step()
    assert mh.chip.enable == 4 and mh.chip.cores[0].txf == [123]


def test_model_start_preserves_all_four_ctrl_bits_but_no_pending_pulses():
    # CTRL stores the four enables even in reduced builds.
    for enabled in range(16):
        for mask in range(16):
            mh = ModelHost(ncores=3, nbanks=3)
            mh.write(sim.A_CTRL, enabled | 0xF0F00)
            mh.start(mask)
            expected = enabled | mask | (mask << 8)
            assert host.start_writes(mask, enabled) == [(sim.A_CTRL, expected)]
            assert mh.chip.ctrl_pend == expected
            mh.step()
            assert mh.chip.enable == enabled | mask
