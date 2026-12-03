"""Loader for the autonomous 2-core BMC-8 Transponder firmware on Wirelingo (PKG3).

Provides:
    build_frames()    -> list[bytes] of standard 1-bit SPI host write frames
                         (compatible with cocotb Spi.xfer / SpiHost.transfer and
                         pe.sim.Chip / ModelHost via apply_frames).
    program_summary() -> dict describing cores used, .pasm paths, and word counts.
    build_writes()    -> list[tuple[int, int]] of (addr, word) register writes.
    apply_frames()    -> replay build_frames() onto a pe.sim.Chip or ModelHost.
"""

from pathlib import Path

from pe import asm, host, isa, profile, sim

HERE = Path(__file__).resolve().parent
RX_PASM = HERE / "bmc8_rx.pasm"
TX_PASM = HERE / "bmc8_tx.pasm"

CORE_RX = 0
CORE_TX = 1
PROFILE = profile.PKG3

# Hardware CRC-8/SMBUS: poly = 0x07, width = 8, init = 0x00, MSB-first
CRC8_POLY = 0x07
CRC8_WIDTH = 8
CRCCTRL_RX, POLY_HI_RX = isa.crcctrl(CRC8_POLY, CRC8_WIDTH, in_tap=1, out_tap=0)
CRCCTRL_TX, POLY_HI_TX = isa.crcctrl(CRC8_POLY, CRC8_WIDTH, in_tap=0, out_tap=1)


def assemble_programs():
    """Assemble the RX (core 0) and TX (core 1) firmware images."""
    rx_prog = asm.assemble(RX_PASM.read_text())
    tx_prog = asm.assemble(TX_PASM.read_text())
    return rx_prog, tx_prog


def _stages():
    """Return ordered list of register-write stages (each stage coalesced into SPI frames)."""
    rx_prog, tx_prog = assemble_programs()

    # Stage 1: disable all 3 cores, clear all FIFOs, reset shared pin/flag/line state.
    # Placing global resets between A_CTRL disable and IMEM writes also guarantees
    # >= 3 cycles elapse before any IMEM write even under back-to-back model steps.
    stage_init = [
        (sim.A_CTRL, 0x00070000),   # disable cores 0..2, clear FIFOs 0..2
        (sim.A_FCLR, 0x000000FF),   # clear all global flags F0..F7
        (sim.A_SYNCBYP, 0x00000000),
        *host.pin_owner_writes({8: CORE_TX}, profile=PROFILE),  # P8 (uo0/REP) -> core 1; V0..V7 -> core 0
        (sim.A_OD, 0x00000000),
        (sim.A_POUT, 0x00000000),   # REP (uo0) idles strictly LOW (0)
        (sim.A_POE, 0x00000000),
        (sim.A_LINECFG, 0x00000000),
    ]

    # Stage 2: load Core 0 (RX) program, config, and CRC-8/SMBUS IN_TAP
    stage_rx = [
        *host.load_program(CORE_RX, rx_prog, profile=PROFILE),
        (sim.core_reg(CORE_RX, sim.C_CRCCTRL), CRCCTRL_RX),
        (sim.core_reg(CORE_RX, sim.C_CRC), 0),
        (sim.core_reg(CORE_RX, sim.C_POLY_HI), POLY_HI_RX),
    ]

    # Stage 3: load Core 1 (TX) program, config, and CRC-8/SMBUS OUT_TAP
    stage_tx = [
        *host.load_program(CORE_TX, tx_prog, profile=PROFILE),
        (sim.core_reg(CORE_TX, sim.C_CRCCTRL), CRCCTRL_TX),
        (sim.core_reg(CORE_TX, sim.C_CRC), 0),
        (sim.core_reg(CORE_TX, sim.C_POLY_HI), POLY_HI_TX),
    ]

    # Stage 4: restart and enable Core 0 and Core 1 simultaneously (autonomous thereafter)
    stage_start = host.start_writes((1 << CORE_RX) | (1 << CORE_TX))

    return [stage_init, stage_rx, stage_tx, stage_start]


def build_writes():
    """Return the flat list of (addr, word) host register writes to load & start BMC-8."""
    writes = []
    for stage in _stages():
        writes.extend(stage)
    return writes


def build_frames():
    """Return list[bytes] of standard 1-bit SPI host frames to load & start BMC-8."""
    frames = []
    for stage in _stages():
        for addr, words in host.coalesce(stage):
            frames.append(host.spi_frame(host.CMD_WRITE, addr, words))
    return frames


def decode_frame(frame):
    """Decode a 1-bit SPI write frame (CMD_WRITE / CMD_WRITE_FIXED) into (addr, word) pairs."""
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
    """Apply SPI write frames to a pe.sim.Chip or pe.modelhost.ModelHost."""
    if frames is None:
        frames = build_frames()
    chip = target.chip if hasattr(target, "chip") else target
    for frame in frames:
        for addr, word in decode_frame(frame):
            chip.step(0, 0, we=True, addr=addr, wdata=word)
    # Flush registered CTRL enable (acts t+1, enable takes effect t+2)
    chip.step(0, 0)
    chip.step(0, 0)


def program_summary():
    """Return summary dict of cores used, .pasm paths, and assembled word counts."""
    rx_prog, tx_prog = assemble_programs()
    return {
        "protocol": "BMC-8",
        "profile": PROFILE.name,
        "cores_used": [CORE_RX, CORE_TX],
        "num_cores": 2,
        "programs": {
            CORE_RX: {
                "name": rx_prog.name,
                "path": str(RX_PASM),
                "words": len(rx_prog.words),
                "bank_limit": PROFILE.bank_words,
            },
            CORE_TX: {
                "name": tx_prog.name,
                "path": str(TX_PASM),
                "words": len(tx_prog.words),
                "bank_limit": PROFILE.bank_words,
            },
        },
        "total_words": len(rx_prog.words) + len(tx_prog.words),
    }


if __name__ == "__main__":
    import json
    print(json.dumps(program_summary(), indent=2))
    frames = build_frames()
    print(f"SPI frames: {len(frames)}, total bytes: {sum(len(f) for f in frames)}")
