"""Loader for the autonomous 3-core Wire-Speed Protocol Firewall & Translator (PKG3).

Provides:
    build_frames()    -> list[bytes] of standard 1-bit SPI host write frames
    build_writes()    -> list[tuple[int, int]] of (addr, word) host register writes
    apply_frames()    -> replay build_frames() onto a pe.sim.Chip or ModelHost
    program_summary() -> dict with core assignments, .pasm paths, and word counts
"""

from pathlib import Path

from pe import asm, host, isa, profile, sim

HERE = Path(__file__).resolve().parent
INGRESS_PASM = HERE / "ingress_rx.pasm"
FIREWALL_PASM = HERE / "firewall_xlat.pasm"
EGRESS_PASM = HERE / "egress_spi.pasm"

CORE_INGRESS = 0
CORE_FIREWALL = 1
CORE_EGRESS = 2
PROFILE = profile.PKG3

# Hardware CRC-8/SMBUS: poly = 0x07, width = 8, init = 0x00, MSB-first, OUT_TAP = 1
CRC8_POLY = 0x07
CRC8_WIDTH = 8
CRCCTRL_OUT, POLY_HI_OUT = isa.crcctrl(CRC8_POLY, CRC8_WIDTH, in_tap=0, out_tap=1)


def assemble_programs():
    """Assemble Core 0 (ingress), Core 1 (firewall), and Core 2 (egress) firmware."""
    p0 = asm.assemble(INGRESS_PASM.read_text())
    p1 = asm.assemble(FIREWALL_PASM.read_text())
    p2 = asm.assemble(EGRESS_PASM.read_text())
    return p0, p1, p2


def _stages():
    """Return ordered list of register-write stages (each stage coalesced into SPI frames)."""
    p0, p1, p2 = assemble_programs()

    # Pin ownership map (unspecified pins default to Core 0):
    #   uo0 (P8) = CS_n, uo1 (P9) = SCK, uo2 (P10) = MOSI -> Core 2
    #   uo3 (P11) = FW_DROP audit pulse, V4..V7 (P28..P31) -> Core 1
    #   uo4 (P12) = CRC_ERR audit pulse, V0..V3 (P24..P27) -> Core 0
    owners = {
        8: CORE_EGRESS,
        9: CORE_EGRESS,
        10: CORE_EGRESS,
        11: CORE_FIREWALL,
        12: CORE_INGRESS,
        24: CORE_INGRESS,
        25: CORE_INGRESS,
        26: CORE_INGRESS,
        27: CORE_INGRESS,
        28: CORE_FIREWALL,
        29: CORE_FIREWALL,
        30: CORE_FIREWALL,
        31: CORE_FIREWALL,
    }

    # Stage 1: stop all 3 cores, clear FIFOs & flags, configure ownership & idle outputs.
    # CS_n = uo0 (P8) idles HIGH (bit 8 = 1); SCK/MOSI/FW_DROP/CRC_ERR idle LOW (0).
    stage_init = [
        (sim.A_CTRL, 0x00070000),
        (sim.A_FCLR, 0x000000FF),
        (sim.A_SYNCBYP, 0x00000000),
        *host.pin_owner_writes(owners, profile=PROFILE),
        (sim.A_OD, 0x00000000),
        (sim.A_POUT, 1 << 8),          # CS_n (uo0) = 1 idle HIGH
        (sim.A_POE, 0x00000000),
        (sim.A_LINECFG, 0x00000000),
    ]

    # Stage 2: Core 0 — Framed UART ingress + HW CRC-8/SMBUS verifier
    stage_c0 = [
        *host.load_program(CORE_INGRESS, p0, profile=PROFILE),
        (sim.core_reg(CORE_INGRESS, sim.C_CRCCTRL), CRCCTRL_OUT),
        (sim.core_reg(CORE_INGRESS, sim.C_CRC), 0),
        (sim.core_reg(CORE_INGRESS, sim.C_POLY_HI), POLY_HI_OUT),
    ]

    # Stage 3: Core 1 — Policy firewall + address translator (zero counters r2, r3)
    stage_c1 = [
        *host.load_program(CORE_FIREWALL, p1, profile=PROFILE),
        (sim.core_reg(CORE_FIREWALL, sim.C_R0 + 2), 0),
        (sim.core_reg(CORE_FIREWALL, sim.C_R0 + 3), 0),
    ]

    # Stage 4: Core 2 — SPI Mode 0 egress master + live HW CRC-8/SMBUS generator
    stage_c2 = [
        *host.load_program(CORE_EGRESS, p2, profile=PROFILE),
        (sim.core_reg(CORE_EGRESS, sim.C_CRCCTRL), CRCCTRL_OUT),
        (sim.core_reg(CORE_EGRESS, sim.C_CRC), 0),
        (sim.core_reg(CORE_EGRESS, sim.C_POLY_HI), POLY_HI_OUT),
        (sim.core_reg(CORE_EGRESS, sim.C_R0 + 2), 0),
    ]

    # Stage 5: restart and enable all 3 cores simultaneously (autonomous thereafter!)
    stage_start = host.start_writes(
        (1 << CORE_INGRESS) | (1 << CORE_FIREWALL) | (1 << CORE_EGRESS)
    )

    return [stage_init, stage_c0, stage_c1, stage_c2, stage_start]


def build_writes():
    writes = []
    for stage in _stages():
        writes.extend(stage)
    return writes


def build_frames():
    frames = []
    for stage in _stages():
        for addr, words in host.coalesce(stage):
            frames.append(host.spi_frame(host.CMD_WRITE, addr, words))
    return frames


def decode_frame(frame):
    if len(frame) < 3 or (len(frame) - 3) % 4 != 0:
        raise ValueError(f"invalid SPI write frame length: {len(frame)}")
    cmd = frame[0]
    if cmd not in (host.CMD_WRITE, host.CMD_WRITE_FIXED):
        raise ValueError(f"unsupported SPI command in write frame: 0x{cmd:02X}")
    addr = (frame[1] << 8) | frame[2]
    nwords = (len(frame) - 3) // 4
    writes = []
    for i in range(nwords):
        word = int.from_bytes(frame[3 + 4 * i : 7 + 4 * i], "big")
        writes.append((addr if cmd == host.CMD_WRITE_FIXED else addr + i, word))
    return writes


def apply_frames(target, frames=None):
    if frames is None:
        frames = build_frames()
    chip = target.chip if hasattr(target, "chip") else target
    for frame in frames:
        for addr, word in decode_frame(frame):
            # Keep ui0=1 (UART idle HIGH) during boot configuration
            chip.step(0x81, 0, we=True, addr=addr, wdata=word)
    chip.step(0x81, 0)
    chip.step(0x81, 0)


def program_summary():
    p0, p1, p2 = assemble_programs()
    return {
        "protocol": "Autonomous 3-Core Wire-Speed Protocol Firewall & Translator",
        "profile": PROFILE.name,
        "cores_used": [CORE_INGRESS, CORE_FIREWALL, CORE_EGRESS],
        "num_cores": 3,
        "programs": {
            CORE_INGRESS: {
                "name": p0.name,
                "file": INGRESS_PASM.name,
                "words": len(p0.words),
                "bank_limit": PROFILE.bank_words,
            },
            CORE_FIREWALL: {
                "name": p1.name,
                "file": FIREWALL_PASM.name,
                "words": len(p1.words),
                "bank_limit": PROFILE.bank_words,
            },
            CORE_EGRESS: {
                "name": p2.name,
                "file": EGRESS_PASM.name,
                "words": len(p2.words),
                "bank_limit": PROFILE.bank_words,
            },
        },
        "total_words": len(p0.words) + len(p1.words) + len(p2.words),
    }


if __name__ == "__main__":
    import json
    print(json.dumps(program_summary(), indent=2))
    frames = build_frames()
    print(f"SPI frames: {len(frames)}, total bytes: {sum(len(f) for f in frames)}")
