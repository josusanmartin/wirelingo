"""python -m pe.run (tools/pe/run.py): one command from a .pasm to what its
pins did on the cycle model. Also the clear errors of pe.run and pe.export
(one line and exit status 2, no traceback)."""
import pathlib

import pytest

from pe import export, run

FW = pathlib.Path(__file__).resolve().parents[2] / "firmware"

SQUARE = """.program square
.clkdiv 48              ; one tick = 1 us at 48 MHz
.side_set 1
.side_pins uo3
.wrap_target
    nop side 1 [9]      ; high 10 us
    nop side 0 [29]     ; low 30 us
.wrap
"""
PUSHER = """.program pusher
.side_set 1 opt
.side_pins uio1
    wait 1 pin ui2
    ldi r0, 0x1234
    mov isr, r0
    push
    nop side 1          ; reaches the pad only if the host made uio1 an output
    halt
"""


def go(capsys, tmp_path, text, *args):
    f = tmp_path / "prog.pasm"
    f.write_text(text)
    assert run.main([str(f), *args]) == 0
    return capsys.readouterr().out.split("\n")


def test_uart_tx_firmware_on_core_2(capsys):
    assert run.main([str(FW / "uart_tx.pasm"), "--core", "2", "--clkdiv", "52.083", "--out-pins", "8,1",
                     "--side-pins", "8", "--tx", "0x41", "--tx", "0x42", "--uart", "uo0", "--cycles", "12000"]) == 0
    out = capsys.readouterr().out.split("\n")
    assert out[0] == "uart_tx: 4 words on core 2 at 512, clock 48 MHz, 1 tick = 52.082 clocks"
    assert out[1] == "ran 12000 clocks = 250.000 us"
    assert 'uart on uo0, 115200 baud 8N1: 2 bytes: 41 42  "AB"' in out
    assert "core 2: stalled at address 512 (`pull block          side 1 [7]`)" in out


def test_more_tx_words_than_the_fifo_holds(capsys):
    msg = b"Wirelingo says hi"
    tx = [x for b in msg for x in ("--tx", str(b))]
    assert run.main([str(FW / "uart_tx.pasm"), "--clkdiv", "52.083", "--out-pins", "8,1", "--side-pins", "8",
                     *tx, "--uart", "p8", "--cycles", "80000"]) == 0
    out = capsys.readouterr().out
    assert f'17 bytes: {msg.hex(" ")}  "Wirelingo says hi"' in out and "never taken" not in out


def test_square_wave_is_described(capsys, tmp_path):
    out = go(capsys, tmp_path, SQUARE, "--cycles", "9600")
    assert "uo3 (P11): 10 changes, square wave: high 10.000 us, low 30.000 us (25000.0 Hz)" in out
    assert go(capsys, tmp_path, SQUARE, "--cycles", "9600", "--clock", "24e6")[2].endswith(
        "square wave: high 20.000 us, low 60.000 us (12500.0 Hz)")


def test_input_rx_fifo_drive_and_state(capsys, tmp_path):
    out = go(capsys, tmp_path, PUSHER, "--cycles", "200")           # ui2 low: waits
    assert out[2:5] == ["no output pin changed", "rx fifo: nothing pushed",
                        "core 0: stalled at address 0 (`wait 1 pin ui2`)"]
    out = go(capsys, tmp_path, PUSHER, "--cycles", "200", "--ui", "4")
    assert out[2:5] == ["no output pin changed", "rx fifo: 00001234", "core 0: halted at address 5 (`halt`)"]
    out = go(capsys, tmp_path, PUSHER, "--cycles", "200", "--ui", "4", "--drive", "uio1")
    assert out[2].startswith("uio1 (P1): 1 changes, starts 0, changes at ")


def test_vcd_lists_the_pins_that_changed(capsys, tmp_path):
    vcd = tmp_path / "out.vcd"
    out = go(capsys, tmp_path, SQUARE, "--cycles", "4800", "--vcd", str(vcd))
    assert out[-2] == f"wrote {vcd}: uo3"
    text = vcd.read_text().split("\n")
    assert text[0] == "$timescale 1ns $end" and "$var wire 1 ! uo3 $end" in text
    times = [int(line[1:]) for line in text if line.startswith("#")]
    assert times[0] == 0 and times[-1] == 100000                     # ns: 4800 clocks at 48 MHz
    assert [b - a for a, b in zip(times[1:-1], times[2:-1])] == [10000, 30000, 10000, 30000, 10000]


@pytest.mark.parametrize("main", [run.main, export.main])
@pytest.mark.parametrize("text, args, message", [
    ("nop\nbogus r0\n", [], "line 2: unknown mnemonic: 'bogus r0'"),
    ("nop\n", ["--core", "3"], "core has no instruction bank in selected profile: --core 3 with --profile pkg3 (3 cores"),
    ("nop\n", ["--profile", "tapeout", "--core", "2"], "--core 2 with --profile tapeout (2 cores"),
    ("nop\n", ["--in-pins", "77"], "in_pins must be a pin base 0..31, got 77"),
    ("nop\n", ["--out-pins", "40,99"], "out_pins must be (base 0..31, count 0..32), got (40, 99)"),
    ("nop\n", ["--define", "X"], "--define takes NAME=value, got 'X'"),
    ("nop\n", ["--clkdiv", "0.5"], "clock divider 0.5 out of range"),
])
def test_errors_are_one_line(capsys, tmp_path, main, text, args, message):
    f = tmp_path / "prog.pasm"
    f.write_text(text)
    with pytest.raises(SystemExit) as e:
        main([str(f), *args])
    err = capsys.readouterr().err
    assert e.value.code == 2 and message in err.split("\n")[-2] and "Traceback" not in err


def test_run_rejects_bad_pin_names(capsys, tmp_path):
    f = tmp_path / "prog.pasm"
    f.write_text("nop\n")
    for args in (["--uart", "ui0"], ["--drive", "uo0"], ["--uart", "nopin"]):
        with pytest.raises(SystemExit):
            run.main([str(f), *args])
        assert "error:" in capsys.readouterr().err


def test_run_crc_option_computes_crc8(capsys, tmp_path):
    prog = """.program crc8_out
.shift_out left
    pull block
    ldi r0, 7
bit:
    out null, 1
    jmp r0--, bit
    mov isr, crc
    push
    halt
"""
    out = go(capsys, tmp_path, prog, "--crc", "0x07,8,0,1", "--crc-init", "0", "--tx", "0xa5000000", "--cycles", "50")
    want = 0
    for b in range(7, -1, -1):
        fb = ((want >> 7) ^ ((0xA5 >> b) & 1)) & 1
        want = ((want << 1) & 0xFF) ^ (0x07 if fb else 0)
    assert f"rx fifo: {want:08x}" in out


def test_crc_option_rejects_invalid_specs(capsys, tmp_path):
    f = tmp_path / "prog.pasm"
    f.write_text("halt\n")
    for bad in (["--crc", "0x07,0"], ["--crc", "0x07,33"], ["--crc", "0x07,8,2"], ["--crc-init", "0"]):
        with pytest.raises(SystemExit) as e:
            run.main([str(f), *bad])
        assert e.value.code == 2 and "error:" in capsys.readouterr().err
