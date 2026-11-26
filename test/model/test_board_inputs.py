"""The two demo-board helpers that touch the SDK's pin objects, against a
stand-in that has the SDK's surface and no more: ProtoEmu.use_soft_spi()
(machine.SoftSPI on the host-port pins) and bringup.release_inputs() (the
RP2350 stops driving ui pins). Not a board test: evidence level model.

The stand-in follows the public Tiny Tapeout demo-board SDK source
(TinyTapeout/tt-micropython-firmware, src/ttboard): tt.pins.ui_inN /
uo_outN are StandardPin objects with .raw_pin (a machine.Pin), .gpio_num and
a .mode property whose setter calls raw_pin.init(mode, pull=...);
ttboard.pins.upython.Pin is machine.Pin; in ASIC_RP_CONTROL every ui pin is
an output; tt.ui_in.value = v writes GPIO_OUT for all eight pins, which only
outputs feel, and remembers the rest. GPIO numbers are the demo board's
(ui_in0..7 = 17..24, uo_out0..7 = 33..40). machine.SoftSPI has MicroPython's
constructor keywords and write_readinto(). Unlike FakeTT, the chip here sees
the RP2350's level on a ui pin only while that pin is an output; a released
pin carries the external level, or 0 from the SDK's pull-down.
"""
import sys
import types

import pytest

from pe import sim
from pe.modelhost import ModelHost
from test_micropython_driver import PortValue, SpiPortModel, bringup, protoemu, protoemu_fw

UI0, UO0 = 17, 33                      # GPIO numbers (gpio_map_dbv3.py)
F_CLK, BAUD = 48e6, 115200


class Pin:
    """machine.Pin: the constants and methods the SDK and SoftSPI use."""
    IN, OUT, PULL_UP, PULL_DOWN = 0, 1, 1, 2

    def __init__(self, board, gpio, mode):
        self.board, self.gpio, self.mode_now = board, gpio, mode

    def init(self, mode=-1, pull=-1):
        if mode != -1:
            self.mode_now = mode
            self.board.settle()

    def value(self, v=None):
        if v is None:
            return self.board.level(self.gpio)
        self.board.gpio_out[self.gpio] = 1 if v else 0
        self.board.settle(clock=True)


class StandardPin:
    """ttboard.pins.standard.StandardPin, the attributes our helpers use."""

    def __init__(self, name, raw):
        self._name, self.raw_pin, self._mode, self._pull = name, raw, raw.mode_now, Pin.PULL_DOWN

    @property
    def gpio_num(self):
        return self.raw_pin.gpio

    @property
    def mode(self):
        return self._mode

    @mode.setter
    def mode(self, m):
        self._mode = m
        self.raw_pin.init(m, pull=self._pull)


class SdkBoard:
    """The demo board's `tt` after bringup.setup(): ui_in / uo_out ports, pins,
    and the chip (the cycle model) behind the SPI port model. `ext_ui` is what
    external devices drive on ui[4:0]."""

    class _Ui:
        def __init__(self, board):
            self.board, self.writes = board, 0

        @property
        def value(self):
            return PortValue(self.board.ui_byte())

        @value.setter
        def value(self, v):
            self.writes += 1
            for i in range(8):                      # write_ui_in_byte: GPIO_OUT, felt by outputs only
                self.board.gpio_out[UI0 + i] = (int(v) >> i) & 1
            self.board.settle(clock=True)

    class _Uo:
        def __init__(self, board):
            self.board = board

        @property
        def value(self):
            return PortValue(sum(self.board.level(UO0 + i) << i for i in range(8)))

    def __init__(self, mh, clock_hz=48_000_000):
        self.mh, self.port, self.ext_ui = mh, SpiPortModel(mh), 0
        self.gpio_out = {UI0 + i: 0 for i in range(8)}
        self.auto_clocking_freq = clock_hz
        self.pins = types.SimpleNamespace()
        for i in range(8):
            setattr(self.pins, "ui_in%d" % i, StandardPin("ui_in%d" % i, Pin(self, UI0 + i, Pin.OUT)))
            setattr(self.pins, "uo_out%d" % i, StandardPin("uo_out%d" % i, Pin(self, UO0 + i, Pin.IN)))
        self.ui_in, self.uo_out = SdkBoard._Ui(self), SdkBoard._Uo(self)

    def ui_byte(self):
        """ui[7:0] at the chip: the RP2350's level where it drives, else the
        external device's (ui[4:0]) or the pull-down's 0."""
        v = 0
        for i in range(8):
            pin = getattr(self.pins, "ui_in%d" % i).raw_pin
            v |= (self.gpio_out[UI0 + i] if pin.mode_now == Pin.OUT else (self.ext_ui >> i) & 1 if i < 5 else 0) << i
        return v

    def level(self, gpio):
        if gpio >= UO0:
            return self.port.miso if gpio == UO0 + 7 else (self.mh.chip.outputs()[0] >> (gpio - UO0)) & 1
        return (self.ui_byte() >> (gpio - UI0)) & 1

    def settle(self, clock=False):
        """The pads follow the pins; a host-port pin write also clocks the chip (SpiPortModel)."""
        ui = self.ui_byte()
        self.mh.ui = ui & 0x1F
        if clock:
            self.port.pins(ui)


class SoftSPI:
    """machine.SoftSPI. MicroPython's softspi.c reads MISO just after raising
    SCK; SpiPortModel moves MISO at that rise where the chip's output
    register changes on the fall (docs/isa.md §6.1), so this reads before."""
    made = []

    def __init__(self, baudrate=500000, *, polarity=0, phase=0, bits=8, firstbit=0, sck=None, mosi=None, miso=None):
        assert (polarity, phase, bits, firstbit) == (0, 0, 8, 0) and None not in (sck, mosi, miso)
        self.baudrate, self.sck, self.mosi, self.miso, self.nbytes = baudrate, sck, mosi, miso, 0
        self.stuck = False
        sck.init(Pin.OUT)
        mosi.init(Pin.OUT)
        miso.init(Pin.IN)
        sck.value(0)
        SoftSPI.made.append(self)

    def write_readinto(self, write_buf, read_buf):
        assert len(write_buf) == len(read_buf)
        for k in range(len(write_buf)):
            out, got = write_buf[k], 0
            for i in range(7, -1, -1):
                self.mosi.value((out >> i) & 1)
                got = (got << 1) | (0 if self.stuck else self.miso.value())
                self.sck.value(1)
                self.sck.value(0)
            read_buf[k] = got
            self.nbytes += 1


@pytest.fixture
def sdk(monkeypatch):
    """Install the stand-ins as `machine` and `ttboard...`; returns the holder
    for DemoBoard.get()'s board and what its enable() returns."""
    import time
    holder = types.SimpleNamespace(tt=None, enable=True, enabled=[])
    SoftSPI.made = []
    monkeypatch.setitem(sys.modules, "machine", types.SimpleNamespace(Pin=Pin, SoftSPI=SoftSPI))
    demo = types.ModuleType("ttboard.demoboard")
    demo.DemoBoard = types.SimpleNamespace(get=lambda: holder.tt)
    mode = types.ModuleType("ttboard.mode")
    mode.RPMode = types.SimpleNamespace(ASIC_RP_CONTROL=1)
    upython = types.ModuleType("ttboard.pins.upython")
    upython.Pin = Pin
    for name, mod in (("ttboard", types.ModuleType("ttboard")), ("ttboard.demoboard", demo), ("ttboard.mode", mode),
                      ("ttboard.pins", types.ModuleType("ttboard.pins")), ("ttboard.pins.upython", upython)):
        monkeypatch.setitem(sys.modules, name, mod)
    monkeypatch.setattr(time, "sleep_ms", lambda ms: None, raising=False)
    return holder


def board(holder, ncores=3, clock_hz=48_000_000):
    tt = SdkBoard(ModelHost(ncores=ncores, nbanks=ncores), clock_hz)

    def enable(force=False):
        holder.enabled.append(force)
        return holder.enable or force
    tt.shuttle = types.SimpleNamespace(**{bringup.PROJECT: types.SimpleNamespace(enable=enable)})
    tt.uio_oe_pico = types.SimpleNamespace(value=None)
    tt.mode = None
    tt.reset_project = lambda on: None
    tt.clock_project_PWM = lambda hz: setattr(tt, "auto_clocking_freq", hz)
    holder.tt = tt
    return tt


# ---------------------------------------------------------------- machine.SoftSPI transport

def test_default_transport_is_still_the_python_loop(sdk):
    tt = board(sdk)
    pe = bringup.setup()
    assert pe._spi is None and not SoftSPI.made and tt.ui_in.writes > 0
    assert pe.read(protoemu.A_ID) == sim.id_value(3, 3) and (pe.ncores, pe.nbanks) == (3, 3)


def test_soft_spi_carries_every_transaction_once_selected(sdk):
    tt = board(sdk)
    pe = bringup.setup(soft_spi=250_000)
    (spi,) = SoftSPI.made
    assert spi.baudrate == 250_000
    assert (spi.sck.gpio, spi.mosi.gpio, spi.miso.gpio, pe._cs.gpio) == (23, 22, 40, 24)   # ui6, ui5, uo7, ui7
    before, sent = tt.ui_in.writes, spi.nbytes
    assert sent == 8                                         # use_soft_spi's own ID read: cmd, addr, dummy, 4 data
    assert pe.read(protoemu.A_ID) == sim.id_value(3, 3)
    assert bringup.uart_loopback(pe, b"soft spi") == b"soft spi"      # loads two cores, pushes, pops
    pe.load(core=2, base=512, words=[0x30041000, 0x60000000])         # nop, halt in the third bank
    assert tt.mh.chip.imem[512:514] == [0x30041000, 0x60000000]
    assert tt.ui_in.writes == before and spi.nbytes > sent + 300      # nothing went through the Python loop
    assert tt.level(24) == 1 and tt.level(23) == 0                    # CS_n high, SCK low between transactions
    pe.use_bit_bang()
    n = spi.nbytes
    assert pe.read(protoemu.A_ID) == sim.id_value(3, 3) and spi.nbytes == n and tt.ui_in.writes > before


def test_soft_spi_with_a_dead_miso_falls_back(sdk):
    board(sdk)
    pe = bringup.setup()
    real = SoftSPI.__init__

    def dead(self, *a, **k):
        real(self, *a, **k)
        self.stuck = True
    SoftSPI.__init__ = dead
    try:
        with pytest.raises(RuntimeError, match="ID 00000000 through machine.SoftSPI at 500000 baud"):
            pe.use_soft_spi()
    finally:
        SoftSPI.__init__ = real
    assert pe._spi is None and pe.read(protoemu.A_ID) == sim.id_value(3, 3)


def test_setup_reports_a_refused_enable(sdk):
    board(sdk)
    sdk.enable = False
    with pytest.raises(RuntimeError, match=r"the SDK refused to enable tt_um_\w+ .*enable\(force=True\)"):
        bringup.setup()
    assert sdk.enabled == [False]


def test_wrong_id_message_leads_with_the_release_chip(sdk):
    tt = board(sdk)
    tt.mh.chip.read = lambda addr, read=tt.mh.chip.read: 0 if addr == sim.A_ID else read(addr)
    with pytest.raises(RuntimeError, match=r"ID 00000000, expected 50453303 \(the release chip.*"
                                           r"or a DIP switch on ui\[7:5\] is on"):
        bringup.setup()
    assert bringup.ID_RELEASE == sim.id_value(3, 3)


# ---------------------------------------------------------------- release_inputs

def ui_seen(pe):
    return (pe.read(protoemu.A_PINS) >> 16) & 0x1F


def test_external_signal_reaches_the_chip_only_after_release(sdk):
    tt = board(sdk)
    pe = bringup.setup()
    tt.ext_ui = 0b10101                                      # a device, a Pmod or DIP switches
    assert ui_seen(pe) == 0                                  # the RP2350 drives ui[4:0] low: the signal loses
    bringup.release_inputs(pe, 0b00101)
    assert ui_seen(pe) == 0b00101
    assert [getattr(tt.pins, "ui_in%d" % i).mode for i in range(8)] == [0, 1, 0, 1, 1, 1, 1, 1]
    bringup.release_inputs(pe)                               # default: all five
    assert ui_seen(pe) == 0b10101
    tt.ext_ui = 0b01010
    assert ui_seen(pe) == 0b01010                            # and the host port still works: ui[7:5] are outputs
    bringup.drive_inputs(pe, 0b00010)
    assert ui_seen(pe) == 0b01000
    bringup.drive_inputs(pe)
    assert ui_seen(pe) == 0 and all(getattr(tt.pins, "ui_in%d" % i).mode == Pin.OUT for i in range(8))


@pytest.mark.parametrize("mask", [0x20, 0x80, 0xFF, -1, True, "1", None])
def test_release_never_touches_the_host_port_pins(sdk, mask):
    tt = board(sdk)
    pe = bringup.setup()
    for f in (bringup.release_inputs, bringup.drive_inputs):
        with pytest.raises(ValueError, match="ui\\[4:0\\] only"):
            f(pe, mask)
    assert all(getattr(tt.pins, "ui_in%d" % i).mode == Pin.OUT for i in range(8))
    assert pe.read(protoemu.A_ID) == sim.id_value(3, 3)


def uart_send(tt, data):
    """An external UART transmitter on ui0: 8N1 at 115200 baud, clocks counted on the model."""
    t = 0.0
    for b in data:
        for level in [0] + [(b >> i) & 1 for i in range(8)] + [1]:
            tt.ext_ui = level
            tt.settle()
            t += F_CLK / BAUD
            n = int(t)
            t -= n
            tt.mh.step(n)


@pytest.mark.parametrize("released", [False, True])
def test_uart_rx_on_ui0_needs_the_release(sdk, released):
    """The bundle's UART_RX reads ui0 (logical pin 16). Without release_inputs
    the RP2350 holds ui0 low and the sender's bytes never arrive."""
    tt = board(sdk)
    pe = bringup.setup()
    tt.ext_ui = 1                                            # the sender idles high
    if released:
        bringup.release_inputs(pe, 1 << 0)
    bringup.load(pe, protoemu_fw.UART_RX)                    # core 1
    tt.mh.step(2000)
    pe.clear_fifos(2)                                        # drop what the start-up level produced
    uart_send(tt, b"ui0!")
    tt.mh.step(2000)
    got = bytes(w & 0xFF for w in pe.pop_all(1))
    assert got == (b"ui0!" if released else b"")


def test_eth10_receive_releases_ui0_first(sdk):
    tt = board(sdk, clock_hz=50_000_000)
    pe = bringup.setup(50_000_000)
    with pytest.raises(RuntimeError, match="Ethernet RX capture timed out"):
        bringup.eth10_receive(pe, timeout_us=1)
    assert [getattr(tt.pins, "ui_in%d" % i).mode for i in range(8)] == [Pin.IN] + [Pin.OUT] * 7
    assert pe.read(protoemu.A_ID) == sim.id_value(3, 3)
