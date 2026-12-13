"""Generate the offline inspector data from the capture, assembled SRAM and replay records."""

import argparse
import json
from pathlib import Path

from image import BUS, CHIP_ID, CORE, SDA, SCL, assembly, observed_registers
from pe import asm, host, la
from pe.profile import PKG3


HERE = Path(__file__).resolve().parent


def explain_replay(record, address, table):
    """Associate each reply with the register pointer in the read-only firmware."""
    pointer = 0
    transfers = []
    for transfer in record["replay_transfers"]:
        data, acks = transfer["data"], transfer["acks"]
        registers = []
        if not transfer["addr_ack"]:
            if transfer["addr"] == address or data:
                raise ValueError("unexpected address NACK or payload after NACK")
        elif transfer["addr"] != address:
            raise ValueError("the replay acknowledged a different address")
        elif transfer["rw"] == "W":
            if data:
                if acks != [True] + [False] * (len(data) - 1):
                    raise ValueError("the replay did not ACK just the pointer byte")
                pointer = data[0]
        else:
            registers = [(pointer + offset) & 0xff for offset in range(len(data))]
            if data != [table[register] for register in registers]:
                raise ValueError("a recorded reply does not match the assembled table")
            pointer = (pointer + len(data)) & 0xff
        transfers.append({**transfer, "registers": registers})
    return transfers


def recovery_cases(directory, learned):
    """Check every recorded interruption against the pin clock count and the saved byte."""
    records = json.loads((directory / "recovery.json").read_text())
    if not isinstance(records, list) or 0x12 not in learned:
        raise ValueError("expected a recovery case list and a captured value at register 0x12")
    pending = {(field, ending, bits) for field in ("address", "pointer")
               for ending in ("repeated START", "STOP") for bits in range(1, 8)}
    for case in records:
        if not isinstance(case, dict):
            raise ValueError("expected a recovery case object")
        field, ending, bits = (case.get(name) for name in ("field", "ending", "prefix_bits"))
        if not isinstance(field, str) or not isinstance(ending, str) or type(bits) is not int:
            raise ValueError("invalid recovery field, ending or prefix length")
        key = (field, ending, bits)
        if key not in pending:
            raise ValueError(f"unexpected or duplicate recovery case {key}")
        pending.remove(key)
        # One SCL rise frames the boundary. A pointer follows eight address bits and their ACK.
        expected_clocks = bits + 1 + (9 if field == "pointer" else 0)
        clocks, value = case.get("observed_clocks_before_boundary"), case.get("read_byte")
        if type(clocks) is not int or clocks != expected_clocks:
            raise ValueError(f"wrong number of observed SCL rises for {key}")
        if type(value) is not int or value != learned[0x12]:
            raise ValueError(f"recovery read differs from captured register 0x12 for {key}")
    if pending:
        raise ValueError(f"missing recovery cases: {sorted(pending)}")
    return records


def trace(directory):
    words = [int(line, 16) for line in (directory / "capture.hex").read_text().split()]
    address, learned = observed_registers(words)
    capture = la.decode_records(words, BUS)
    source_transfers = la.i2c_transactions(la.i2c_events(capture, SDA, SCL))
    program = asm.assemble(assembly(address, learned))
    writes = dict(host.load_program(CORE, program, profile=PKG3, out_pins=(SDA, 1), in_pins=SDA))
    bank_base = CORE * PKG3.bank_words
    table_addresses = [bank_base + offset for offset in sorted(program.data)]
    if len(table_addresses) != 64 or table_addresses != list(range(table_addresses[0], table_addresses[0] + 64)):
        raise ValueError("the snapshot table must occupy 64 contiguous words")
    table_words = [writes[word_address] for word_address in table_addresses]
    table = b"".join(word.to_bytes(4, "big") for word in table_words)
    if table != bytes(learned.get(register, 0xff) for register in range(256)):
        raise ValueError("the assembled table differs from the capture")
    simulations = {}
    instructions = len(program.words) - len(program.data)
    for mode in ("functional", "slow"):
        record = json.loads((directory / f"{mode}.json").read_text())
        if (record["address"], record["observed_registers"], record["capture_records"],
                record["program_words"], record["table_words"]) != (
                address, {str(key): value for key, value in learned.items()}, len(words),
                instructions, len(table_words)):
            raise ValueError(f"{mode} replay metadata differs from the assembled capture")
        simulations[mode] = {
            "transfers": explain_replay(record, address, table),
            "timing": record["minimum_timing_ps"],
        }
    return {
        "address": address, "captureWords": len(words), "captureTransfers": source_transfers,
        "learned": learned, "core": CORE, "instructions": instructions, "bankWords": PKG3.bank_words,
        "tableBase": table_addresses[0], "tableWords": [f"{word:08X}" for word in table_words],
        "simulations": simulations, "recovery": recovery_cases(directory, learned),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="compare the generated data with trace.js")
    args = parser.parse_args()
    output = HERE / "trace.js"
    encoded = "/* Generated by build_trace.py from the capture and replay records. */\n"
    encoded += "const snapshotTrace = " + json.dumps(trace(HERE), separators=(",", ":")) + ";\n"
    if args.check:
        if output.read_text() != encoded:
            parser.exit(1, "trace.js differs from the archived capture and replay records.\n")
    else:
        output.write_text(encoded)


if __name__ == "__main__":
    main()
