"""Generate tools/micropython/protoemu_fw.py: assembled firmware + register settings
for the demo board, ready for ProtoEmu.load(**PROGRAM).

    python -m pe.mpy_bundle            # from tools/

Default pin map (logical pins, docs/isa.md §2):
    UART:  TX = uo0 (P8), RX = ui0 (P16); *_V24: both on virtual pin 24 (no wiring)
    SPI:   SCK = uio2, MOSI = uio3, MISO = uio4; CS = uio5 for the SPI_MODE*,
           SPI_PACKED_MODE* and SPI_PRELOADED images (divider 12: 4 ticks per
           bit, 1 MHz SCK at 48 MHz; the board helpers can change it)
    UART capture (UART_CAPTURE, UART_PACKED): RX = uio6 (P6), 115200 8N1
    I2C:   SDA = uio0, SCL = uio1 (open drain: set OD_MASK and PIN_OUT first).
           I2C_MASTER is the Standard-mode preset (87.43 kHz at 48 MHz) and
           I2C_MASTER_400KHZ the Fast-mode one (355.56 kHz); see pe.i2c_controller.
    WS2812: DOUT = uo1 (P9)
    10BASE-T TX: TD+ = uo0, TD- = uo1 (40 MHz project clock; pe.eth10_send())
    10BASE-T RX: comparator output = ui0 (P16), 50 MHz, line period 5
    ETH_STACK_50 / ETH_STACK_40: eth10_rx on core 0 and eth10_tx_cs on core 1 as
        register-write bursts for eth10_host.Eth10Host.configure() (50 or 40 MHz;
        TD+ = uo0, TD- = uo1, RXP = ui0); eth_stack.py is pe/eth.py, eth10_host.py
        is pe/ethhost.py
    USB_ENUM_LOW / USB_ENUM_FULL: the autonomous USB device (firmware/usb_enum.pasm,
        pe.usbenum) as register-write bursts for bringup.usb_enum(): low speed
        D+ = uio0, D- = uio1 (1.5k pull-up on D-); full speed D- = uio0, D+ = uio1
        (pull-up on D+)
    USB_UART_OVERLAP4 / USB_UART_ENVELOPE3 / USB_UART_BYTE: the UART -> USB pairs
        (pe.usb_uart_*.load_writes(rx_pin=6)) as register-write bursts for
        bringup.usb_uart(): UART RX = uio6 (P6), READY = uo0, ERROR = uo1 (not
        in the byte mailbox), low-speed D+ = uio0, D- = uio1 (1.5k pull-up on D-)
Clock dividers assume 48 MHz except the explicitly named Ethernet images.

A second, small module, tools/micropython/protoemu_fw3.py, holds what only the
3-core release chip (v0.3) runs; the board helpers import it when asked, so
`import bringup` costs no more memory than before:
    USB_ENUM_EP1_LOW / USB_ENUM_EP1_FULL: the autonomous USB device with an
        interrupt IN endpoint that reports ui[4:0] and V0-V7
        (firmware/usb_enum_ep1.pasm), for bringup.usb_enum(pe, speed, ep1=True);
        pins as USB_ENUM_*
    SPI_LOOP_C2: spi_master_modes (mode 0) on core 2 with MOSI and MISO both on
        virtual pin 25 and SCK on virtual pin 26, for bringup.three_cores()
"""
import pathlib
import argparse

from . import asm, ethhost, host, i2c_controller, usbdev, usbenum, usb_uart_byte, usb_uart_envelope3, usb_uart_overlap4
from .profile import PKG3

ROOT = pathlib.Path(__file__).resolve().parents[2]
FW = ROOT / "firmware"
F_CLK = 48e6


def prog(name, core, defines=None, program=None, *, source=None, profile=None, **cfg):
    text = (FW / f"{name}.pasm").read_text() if source is None else source
    if program is None:
        p = asm.assemble(text, defines or {})
    else:
        p = {q.name: q for q in asm.assemble_all(text, defines or {})}[program]
    base = core * 256
    host.load_program(core, p, base, profile=profile, **cfg)
    c = host.core_config(p, **cfg)
    words = p.relocate(base)
    wrap = (base + p.wrap_bottom) | ((base + p.wrap_top) << 16)
    d = dict(core=core, base=base, words=words, clkdiv=c["clkdiv"], pinctrl0=c["pinctrl0"],
             pinctrl1=c["pinctrl1"], shiftctrl=c["shiftctrl"], wrap=wrap)
    if "filter" in p.labels:
        d["filter_index"] = p.labels["filter"]
    if p.data:                          # `.data` table words: ProtoEmu.load must not check them as jumps
        d["data"] = sorted(p.data)
    return d


def bursts(writes):
    """(addr, data) writes as [addr, [data...]] runs of consecutive addresses,
    in the original order: one SPI transaction per run on the board."""
    out = []
    for addr, data in writes:
        if out and out[-1][0] + len(out[-1][1]) == addr:
            out[-1][1].append(data)
        else:
            out.append([addr, [data]])
    return out


def usb_enum(speed, name="usb_enum"):
    """Everything up to the start (the board starts core 0 itself)."""
    p = usbenum.assemble(speed, (FW / f"{name}.pasm").read_text())
    return dict(speed=speed, writes=bursts(usbenum.load_writes(p, speed, start=False)))


def v3_images():
    """protoemu_fw3.py: images for the 3-core v0.3 chip only."""
    return {
        "USB_ENUM_EP1_LOW": usb_enum("low", "usb_enum_ep1"),
        "USB_ENUM_EP1_FULL": usb_enum("full", "usb_enum_ep1"),
        # no wiring: MOSI and MISO on virtual pin 25, SCK on virtual pin 26
        "SPI_LOOP_C2": prog("spi_master_modes", 2, {"CPOL": 0}, program="spi_master_cpha0", profile=PKG3,
                            out_pins=(25, 1), side_pins=26, in_pins=25, clkdiv=SPI_DIV << 8),
    }


def render(progs, head):
    out = list(head) + [""]
    for name, d in progs.items():
        out.append(f"{name} = {d!r}")
        out.append("")
    return "\n".join(out)


SPI_SCK, SPI_MOSI, SPI_MISO, SPI_CS, UART_CAPTURE_RX = 2, 3, 4, 5, 6
SPI_DIV = 12


def spi_uart_images():
    """spi_master_modes, spi_master_packed, spi_master_preloaded_once,
    uart_rx_capture and uart_rx_packed on core 0, at the board pins above."""
    spi = dict(out_pins=(SPI_MOSI, 1), side_pins=SPI_SCK, in_pins=SPI_MISO, clkdiv=SPI_DIV << 8)
    uart = dict(in_pins=UART_CAPTURE_RX, clkdiv=host.clkdiv_for(F_CLK, 8 * 115200))
    out = {}
    for mode in range(4):
        out[f"SPI_MODE{mode}"] = prog("spi_master_modes", 0, {"CPOL": mode >> 1},
                                      program=f"spi_master_cpha{mode & 1}", **spi)
    for mode in range(4):
        out[f"SPI_PACKED_MODE{mode}"] = prog(
            "spi_master_packed", 0, {"CPOL": mode >> 1, "WORD_BITS": 32, "CS": SPI_CS},
            program=f"spi_packed_cpha{mode & 1}", **spi)
    out["SPI_PRELOADED"] = prog("spi_master_preloaded_once", 0,
                                {"CPOL": 0, "WORD_BITS": 32, "CS": SPI_CS}, **spi)
    out["UART_CAPTURE"] = prog("uart_rx_capture", 0, {"RX": UART_CAPTURE_RX}, **uart)
    out["UART_PACKED"] = prog("uart_rx_packed", 0, {"RX": UART_CAPTURE_RX}, **uart)
    return out


USB_UART_RX = UART_CAPTURE_RX       # the board's UART RX pad, as for the capture: uio6


def usb_uart_images():
    """The UART -> USB pairs with RX on uio6: every cold-load write, the start
    included, in the helpers' order (bringup.usb_uart applies them as they
    are). `owners` is the core-1 part of the PIN_OWNER map those writes set,
    for the driver's copy (unlisted pins belong to core 0)."""
    out = {}
    for mode, mod in (("overlap4", usb_uart_overlap4), ("envelope3", usb_uart_envelope3),
                      ("byte", usb_uart_byte)):
        error = getattr(mod, "ERROR", None)
        pins = [USB_UART_RX, mod.READY] + ([error] if error is not None else []) + list(range(24, 32))
        out["USB_UART_" + mode.upper()] = dict(
            mode=mode, rx=USB_UART_RX, ready=mod.READY, error=error, owners={p: 1 for p in pins},
            request=mod.vendor_request(), writes=bursts(mod.load_writes(rx_pin=USB_UART_RX)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="read-only stale bundle check")
    a = ap.parse_args()
    progs = {
        "UART_TX": prog("uart_tx", 0, out_pins=(8, 1), side_pins=8,
                        clkdiv=host.clkdiv_for(F_CLK, 8 * 115200)),
        "UART_RX": prog("uart_rx", 1, {"RX": 16}, in_pins=16,
                        clkdiv=host.clkdiv_for(F_CLK, 8 * 115200)),
        # internal loopback for bring-up: TX on virtual pin 24 (a wire between cores)
        "UART_TX_V24": prog("uart_tx", 0, out_pins=(24, 1), side_pins=24,
                            clkdiv=host.clkdiv_for(F_CLK, 8 * 115200)),
        "UART_RX_V24": prog("uart_rx", 1, {"RX": 24}, in_pins=24,
                            clkdiv=host.clkdiv_for(F_CLK, 8 * 115200)),
        "SPI_MASTER": prog("spi_master", 0, out_pins=(3, 1), side_pins=2, in_pins=4,
                           clkdiv=host.clkdiv_for(F_CLK, 4 * 1e6)),
        "I2C_MASTER": prog("i2c_master", 0, {"SDA": 0, "SCL": 1}, out_pins=(0, 1), in_pins=0,
                           source=i2c_controller.source_for(100)),
        "I2C_MASTER_400KHZ": prog("i2c_master", 0, {"SDA": 0, "SCL": 1}, out_pins=(0, 1), in_pins=0,
                                  source=i2c_controller.source_for(400)),
        "WS2812": prog("ws2812", 0, side_pins=9, clkdiv=host.clkdiv_for(F_CLK, 8e6)),
        # needs a 40 MHz project clock: 4 clocks per bit; TD+ = uo0, TD- = uo1
        "ETH10_TX": prog("eth10_tx", 0, {"F_GO": 0}, side_pins=8, clkdiv=1 << 8),
        "ETH10_RX": prog("eth10_rx", 0, clkdiv=1 << 8),
        "ETH_STACK_50": dict(clock_hz=50_000_000, writes=bursts(ethhost.load_writes(50e6))),
        "ETH_STACK_40": dict(clock_hz=40_000_000, writes=bursts(ethhost.load_writes(40e6))),
        "USB_RX": prog("usb_ls_rx", 0, usbdev.defines(), clkdiv=1 << 8),
        "USB_TX": prog("usb_ls_tx", 1, usbdev.defines(), out_pins=(0, 2), clkdiv=1 << 8),
        "USB_LINE": prog("usb_ls_dev", 0, usbdev.defines(), clkdiv=1 << 8),
        "USB_ENUM_LOW": usb_enum("low"),
        "USB_ENUM_FULL": usb_enum("full"),
    }
    progs.update(spi_uart_images())
    progs.update(usb_uart_images())
    out = ['"""protoemu firmware bundle (generated by tools/pe/mpy_bundle.py; do not edit).',
           "", "    from protoemu import ProtoEmu", "    from protoemu_fw import UART_TX",
           "    pe = ProtoEmu(tt); pe.load(**UART_TX); pe.start(1); pe.push(0, ord('A'))", '"""', ""]
    for name, d in progs.items():
        out.append(f"{name} = {d!r}")
        out.append("")
    dst = ROOT / "tools" / "micropython" / "protoemu_fw.py"
    rendered = "\n".join(out)
    usb_src = (ROOT / "tools/pe/usbdev.py").read_text().replace(
        "from . import sim, usb", "import protoemu as sim\nimport usb_bits as usb")
    eth_host = (ROOT / "tools/pe/ethhost.py").read_text().replace("from . import eth\n", "import eth_stack as eth\n")
    v3 = render(v3_images(), ['"""protoemu firmware for the 3-core v0.3 chip (generated by tools/pe/mpy_bundle.py; do not edit).',
                              "", "bringup.usb_enum(pe, speed, ep1=True) and bringup.three_cores(pe) import this module.", '"""'])
    outputs = {dst: rendered,
               dst.with_name("protoemu_fw3.py"): v3,
               dst.with_name("eth_stack.py"): "# Generated by pe.mpy_bundle; do not edit.\n" + (ROOT / "tools/pe/eth.py").read_text(),
               dst.with_name("eth10_host.py"): "# Generated by pe.mpy_bundle; do not edit.\n" + eth_host,
               dst.with_name("usb_device.py"): "# Generated by pe.mpy_bundle; do not edit.\n" + usb_src,
               dst.with_name("usb_bits.py"): "# Generated by pe.mpy_bundle; do not edit.\n" + (ROOT / "tools/pe/usb.py").read_text()}
    if a.check:
        for path, content in outputs.items():
            if not path.exists() or path.read_text() != content:
                raise SystemExit(f"{path.name} is stale; run python -m pe.mpy_bundle")
        print("firmware bundle matches validated sources")
        return
    for path, content in outputs.items():
        path.write_text(content)
    print(f"wrote {dst} ({', '.join(progs)})")


if __name__ == "__main__":
    main()
