"""Unit tests for --crc-ctrl / --crc-poly / --crc-poly-hi / --crc-init (and
--crcctrl / --crcpoly / --crcpoly-hi / --crcinit aliases) in pe.run & pe.export.

Covers:
  - Real CRC-8/SMBUS firmware (poly=0x07, width=8, init=0x00, check vector "123456789" -> 0xF4)
  - Real CRC-32 IEEE 802.3 firmware (poly=0x04C11DB7, width=32, init=0xFFFFFFFF, residue 0xC704DD7B)
  - Real CRC-16/USB IN_TAP firmware (poly=0x8005, width=16, init=0xFFFF, residue 0x800D)
  - End-to-end execution of pe.export MicroPython snippets on ProtoEmu(FakeTT(ModelHost))
  - Validation & conflict rejection (one-line stderr, exit status 2, no traceback)
"""
import sys
import zlib

import pytest

from pe import export, run, sim, usb
from pe.modelhost import ModelHost
from test_micropython_driver import FakeTT, protoemu


# Shift NBYTES*8 bits MSB-first out of OSR (OUT_TAP feeds CRC), then push CRC to RX FIFO.
CRC_OUT_MSB_FW = """.program crc_out_msb
.define NBYTES 9
.shift_out left autopull 32
    ldi r0, NBYTES*8 - 1
bit:
    out null, 1
    jmp r0--, bit
    mov isr, crc
    push
    halt
"""

# Shift NBITS bits LSB-first out of OSR (OUT_TAP feeds CRC; matches IEEE 802.3 / USB wire order).
CRC_OUT_LSB_FW = """.program crc_out_lsb
.define NBITS 32
.shift_out right autopull 32
    ldi r0, NBITS - 1
bit:
    out null, 1
    jmp r0--, bit
    mov isr, crc
    push
    halt
"""

# Shift NBITS bits LSB-first via `in r1, 1` (IN_TAP feeds CRC) from words pulled via TX FIFO.
CRC_IN_TAP_FW = """.program crc_in_tap
.define NBITS 16
.shift_out right autopull 32
    ldi r0, NBITS - 1
bit:
    out r1, 1
    in r1, 1
    jmp r0--, bit
    mov isr, crc
    push
    halt
"""


def crc_msb_ref(data: bytes, poly: int, width: int, init: int) -> int:
    mask = (1 << width) - 1
    c = init & mask
    for byte in data:
        for bit in range(7, -1, -1):
            fb = ((c >> (width - 1)) ^ ((byte >> bit) & 1)) & 1
            c = ((c << 1) & mask) ^ ((poly & mask) if fb else 0)
    return c


def pack_be_words(data: bytes) -> list[int]:
    pad = (-len(data)) % 4
    buf = data + bytes(pad)
    return [int.from_bytes(buf[i:i + 4], "big") for i in range(0, len(buf), 4)]


def pack_le_words(data: bytes) -> list[int]:
    pad = (-len(data)) % 4
    buf = data + bytes(pad)
    return [int.from_bytes(buf[i:i + 4], "little") for i in range(0, len(buf), 4)]


def crcctrl_word(poly_lo: int, width: int, in_tap: int, out_tap: int) -> int:
    w = width - 1
    return (poly_lo & 0xFFFF) | ((w & 15) << 16) | (in_tap << 20) | (out_tap << 21) | (((w >> 4) & 1) << 23)


@pytest.mark.parametrize("crc_args", [
    ["--crc-ctrl", f"{crcctrl_word(0x07, 8, 0, 1):#x}", "--crc-init", "0"],
    ["--crc-ctrl", f"{crcctrl_word(0x00, 8, 0, 1):#x}", "--crc-poly", "0x07", "--crc-init", "0"],
    ["--crcctrl", f"{crcctrl_word(0x00, 8, 0, 1):#x}", "--crcpoly", "0x07", "--crcinit", "0x00"],
])
def test_pe_run_crc8_smbus_standard_check_vector(capsys, tmp_path, crc_args):
    """Canonical CRC-8/SMBUS over b'123456789' must yield exact check value 0xF4."""
    payload = b"123456789"
    want = crc_msb_ref(payload, poly=0x07, width=8, init=0x00)
    assert want == 0xF4
    f = tmp_path / "crc8.pasm"
    f.write_text(CRC_OUT_MSB_FW)
    tx_args = [a for w in pack_be_words(payload) for a in ("--tx", hex(w))]
    rc = run.main([str(f), *crc_args, *tx_args, "--cycles", "400"])
    assert rc == 0
    out = capsys.readouterr().out.splitlines()
    assert f"rx fifo: {want:08x}" in out
    assert f"crc: {want:08x}" in out


@pytest.mark.parametrize("crc_args", [
    ["--crc-ctrl", f"{crcctrl_word(0x1DB7, 32, 0, 1):#x}", "--crc-poly-hi", "0x04C1", "--crc-init", "0xFFFFFFFF"],
    ["--crc-ctrl", f"{crcctrl_word(0x0000, 32, 0, 1):#x}", "--crc-poly", "0x04C11DB7", "--crc-init", "0xFFFFFFFF"],
    ["--crcctrl", f"{crcctrl_word(0x1DB7, 32, 0, 1):#x}", "--crcpoly-hi", "0x04C1", "--crcinit", "0xFFFFFFFF"],
])
def test_pe_run_crc32_ieee_802_3_residue(capsys, tmp_path, crc_args):
    """IEEE 802.3 CRC-32 over payload + appended FCS must yield exact residue 0xC704DD7B."""
    payload = b"123456789"
    fcs = zlib.crc32(payload) & 0xFFFFFFFF
    assert fcs == 0xCBF43926
    frame = payload + fcs.to_bytes(4, "little")
    f = tmp_path / "crc32.pasm"
    f.write_text(CRC_OUT_LSB_FW)
    tx_args = [a for w in pack_le_words(frame) for a in ("--tx", hex(w))]
    rc = run.main([
        str(f), "-D", f"NBITS={len(frame) * 8}", *crc_args, *tx_args, "--cycles", "500",
    ])
    assert rc == 0
    out = capsys.readouterr().out.splitlines()
    assert "rx fifo: c704dd7b" in out
    assert "crc: c704dd7b" in out


def test_pe_run_crc16_usb_in_tap_residue(capsys, tmp_path):
    """USB CRC-16 via IN_TAP over payload + USB CRC field must yield residue 0x800D."""
    payload = b"Wirelingo"
    frame = payload + usb.crc16(payload)
    f = tmp_path / "crc16_in.pasm"
    f.write_text(CRC_IN_TAP_FW)
    tx_args = [a for w in pack_le_words(frame) for a in ("--tx", hex(w))]
    ctrl = crcctrl_word(0x8005, 16, in_tap=1, out_tap=0)
    rc = run.main([
        str(f), "-D", f"NBITS={len(frame) * 8}",
        "--crc-ctrl", hex(ctrl), "--crc-init", "0xFFFF",
        *tx_args, "--cycles", "600",
    ])
    assert rc == 0
    out = capsys.readouterr().out.splitlines()
    assert "rx fifo: 0000800d" in out
    assert "crc: 0000800d" in out


@pytest.mark.parametrize("crc_args", [
    ["--crc-ctrl", f"{crcctrl_word(0x1DB7, 32, 0, 1):#x}", "--crc-poly-hi", "0x04C1", "--crc-init", "0xFFFFFFFF"],
    ["--crc-ctrl", f"{crcctrl_word(0x0000, 32, 0, 1):#x}", "--crc-poly", "0x04C11DB7", "--crc-init", "0xFFFFFFFF"],
])
def test_pe_export_crc32_executes_on_micropython_model(monkeypatch, capsys, tmp_path, crc_args):
    """Exported MicroPython snippet configures core 1 CRC32 and computes residue 0xC704DD7B."""
    payload = b"Wirelingo-CRC32"
    fcs = zlib.crc32(payload) & 0xFFFFFFFF
    frame = payload + fcs.to_bytes(4, "little")
    f = tmp_path / "crc32_exp.pasm"
    f.write_text(CRC_OUT_LSB_FW)
    monkeypatch.setattr(sys, "argv", [
        "pe.export", str(f), "--core", "1", "-D", f"NBITS={len(frame) * 8}", *crc_args,
    ])
    export.main()
    snippet = capsys.readouterr().out
    assert "pe.write(pe.core_reg(1, 6), 0xaf1db7)" in snippet
    assert "pe.write(pe.core_reg(1, 17), 0x4c1)" in snippet
    assert "pe.write(pe.core_reg(1, 7), 0xffffffff)" in snippet

    mh = ModelHost(ncores=3, nbanks=3)
    pe = protoemu.ProtoEmu(FakeTT(mh))
    pe.use_id(sim.id_value(3, 3))
    exec(snippet, {"pe": pe})
    c1 = mh.chip.cores[1]
    assert c1.crc_w == 31 and c1.crc_poly == 0x1DB7 and c1.crc_poly_hi == 0x04C1
    assert c1.in_tap == 0 and c1.out_tap == 1 and c1.crc == 0xFFFFFFFF

    for w in pack_le_words(frame):
        mh.push(1, w)
    mh.start(1 << 1)
    mh.run(600)
    assert c1.halted and not c1.fault
    assert mh.pop_all(1) == [0xC704DD7B]


def test_pe_export_crc8_executes_on_micropython_model(monkeypatch, capsys, tmp_path):
    """Exported MicroPython snippet configures core 2 CRC-8/SMBUS and computes 0xF4."""
    payload = b"123456789"
    f = tmp_path / "crc8_exp.pasm"
    f.write_text(CRC_OUT_MSB_FW)
    monkeypatch.setattr(sys, "argv", [
        "pe.export", str(f), "--core", "2",
        "--crc-ctrl", hex(crcctrl_word(0x00, 8, 0, 1)),
        "--crc-poly", "0x07", "--crc-init", "0x00",
    ])
    export.main()
    snippet = capsys.readouterr().out
    assert "pe.write(pe.core_reg(2, 6), 0x270007)" in snippet
    assert "pe.write(pe.core_reg(2, 17)" not in snippet
    assert "pe.write(pe.core_reg(2, 7), 0x0)" in snippet

    mh = ModelHost(ncores=3, nbanks=3)
    pe = protoemu.ProtoEmu(FakeTT(mh))
    pe.use_id(sim.id_value(3, 3))
    exec(snippet, {"pe": pe})
    for w in pack_be_words(payload):
        mh.push(2, w)
    mh.start(1 << 2)
    mh.run(400)
    assert mh.chip.cores[2].halted and not mh.chip.cores[2].fault
    assert mh.pop_all(2) == [0xF4]


@pytest.mark.parametrize("main_fn", [run.main, export.main])
@pytest.mark.parametrize("args, expected_err", [
    (["--crc", "0x07,8", "--crc-ctrl", "0x270007"], "--crc cannot be combined"),
    (["--crc", "0x07,8", "--crc-poly", "0x07"], "--crc cannot be combined"),
    (["--crc", "0x07,8", "--crc-poly-hi", "0x04c1"], "--crc cannot be combined"),
    (["--crc-poly", "0x07"], "--crc-poly requires --crc-ctrl"),
    (["--crc-init", "0xff"], "--crc-init requires --crc"),
    (["--crc-ctrl", "-1"], "--crc-ctrl must fit in 32 bits"),
    (["--crc-ctrl", "0x100000000"], "--crc-ctrl must fit in 32 bits"),
    (["--crc-ctrl", "0x270000", "--crc-poly", "0x100000000"], "--crc-poly must fit in 32 bits"),
    (["--crc-ctrl", "0xaf0000", "--crc-poly-hi", "0x10000"], "--crc-poly-hi must fit in 16 bits"),
    (["--crc-ctrl", "0xaf0000", "--crc-poly", "0x04c11db7", "--crc-poly-hi", "0x1234"],
     "--crc-poly-hi conflicts with upper 16 bits of --crc-poly"),
    (["--crc-ctrl", "0x270007", "--crc-init", "0x100000000"], "--crc-init must fit in 32 bits"),
])
def test_crcctrl_invalid_options_rejected_cleanly(capsys, tmp_path, main_fn, args, expected_err):
    f = tmp_path / "halt.pasm"
    f.write_text(".program noop\nhalt\n")
    with pytest.raises(SystemExit) as exc:
        main_fn([str(f), *args])
    err = capsys.readouterr().err
    assert exc.value.code == 2
    assert expected_err in err.splitlines()[-1]
    assert "Traceback" not in err


def test_non_crc_run_and_export_unchanged(capsys, tmp_path):
    """Without CRC flags, pe.run emits no crc line and pe.export emits no CRC register writes."""
    f = tmp_path / "halt.pasm"
    f.write_text(".program plain\nhalt\n")
    assert run.main([str(f), "--cycles", "10"]) == 0
    run_out = capsys.readouterr().out
    assert "crc:" not in run_out
    export.main([str(f)])
    exp_out = capsys.readouterr().out
    assert "core_reg" not in exp_out
