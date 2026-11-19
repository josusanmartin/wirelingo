"""Generate a single-target I2C replay assembly image from capture FIFO words."""

import argparse
from pathlib import Path

from pe import asm, host, la, sim
from pe.profile import PKG3


TEMPLATE = Path(__file__).with_name("target.pasm")
SDA, SCL = 0, 1
BUS = (1 << SDA) | (1 << SCL)
CHIP_ID = 0x50453303
CORE = 1


def observed_registers(words):
    capture = la.decode_records(words, BUS)
    if not capture.exact or capture.pulses:
        raise ValueError("capture contains a gap or an unresolved pulse")
    transfers = la.i2c_transactions(la.i2c_events(capture, SDA, SCL))
    if not transfers or transfers[-1]["end"] != "P":
        raise ValueError("capture must end with a complete transfer")
    data, pointers = {}, {}
    for transfer in transfers:
        if not transfer["addr_ack"]:
            continue
        address = transfer["addr"]
        values = transfer["data"]
        if transfer["rw"] == "W":
            if len(values) == 1 and transfer["acks"] == [True]:
                pointers[address] = values[0]
            elif values:
                # The pointer's post-write behavior depends on the device.
                pointers.pop(address, None)
        elif address in pointers:
            pointer = pointers[address]
            registers = data.setdefault(address, {})
            for value in values:
                registers[pointer] = value
                pointer = (pointer + 1) & 0xFF
            pointers[address] = pointer
    targets = [(address, registers) for address, registers in data.items() if registers]
    if len(targets) != 1:
        raise ValueError("expected observed register reads from one target")
    return targets[0]


def assembly(address, registers):
    values = bytes(registers.get(index, 0xFF) for index in range(256))
    words = [int.from_bytes(values[index:index + 4], "big") for index in range(0, 256, 4)]
    program = ".program i2c_snapshot\n"
    definitions = f".define ADDRESS {address:#x}\n.define SDA {SDA}\n.define SCL {SCL}\n"
    code = TEMPLATE.read_text().replace(program, program + definitions, 1)
    return code + "".join(f"    .data {word:#010x}\n" for word in words)


def micropython_module(program):
    writes = host.load_program(CORE, program, profile=PKG3, out_pins=(SDA, 1), in_pins=SDA)
    lines = [
        '"""I2C snapshot loader for a freshly reset Wirelingo 8×4 release."""',
        "",
        "",
        "def load_snapshot(pe):",
        f"    if pe.read_id() != {CHIP_ID:#010x}:",
        '        raise ValueError("I2C snapshot requires the three-core 8x4 release")',
        f"    if pe.nbanks <= {CORE} or pe.bank_words != 256:",
        '        raise ValueError("I2C snapshot requires the full 256-word bank for core 1")',
        f"    pe.stop({(1 << PKG3.ncores) - 1})",
        f"    pe.write({sim.A_POE:#05x}, 0)",
        f"    pe.write({sim.A_POUT:#05x}, {BUS})",
        f"    pe.set_pin_owners({{{SDA}: {CORE}, {SCL}: {CORE}}})",
        f"    pe.write({sim.A_OD:#05x}, {BUS})",
        "    # SRAM and core configuration checked by the host assembler and loader.",
    ]
    for address, words in host.coalesce(writes):
        lines.append(f"    pe.write({address:#05x}, (")
        for start in range(0, len(words), 6):
            lines.append("        " + ", ".join(f"{word:#010x}" for word in words[start:start + 6]) + ",")
        lines.append("    ))")
    lines.append(f"    pe.start({1 << CORE})")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path, help="la_capture hex FIFO records")
    parser.add_argument("--format", choices=("pasm", "micropython"), default="pasm",
                        help="assembly source or a MicroPython board loader")
    parser.add_argument("--out", type=Path, required=True, help="new output file")
    args = parser.parse_args()
    try:
        words = [int(word, 16) for word in args.capture.read_text().split()]
        address, registers = observed_registers(words)
        source = assembly(address, registers)
        if args.format == "micropython":
            source = micropython_module(asm.assemble(source))
        with args.out.open("x") as output:
            output.write(source)
    except (OSError, ValueError, asm.AsmError) as error:
        parser.exit(1, f"image generation failed: {error}\n")
    print(f"Target {address:#04x}: {len(registers)} captured registers, 0xff elsewhere.")


if __name__ == "__main__":
    main()
