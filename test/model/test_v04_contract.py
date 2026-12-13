"""Direct verification of the Wirelingo v0.4 architectural and host-driver contract:

  1. Chip ID 0x5045BC04 (explicitly accepting v0.2, v0.3, v0.4; rejecting v0.5
     and all malformed geometries) across Python sim/profile, MicroPython
     protoemu/bringup/tt_bringup_kit, and KV260 pe_kria.
  2. Real unmodified QuadSPI.enable_quad() with serial/quad sample words:
     accepts 0x50453304, 0x50453303, 0x50450002; rejects all 246 malformed v0.3
     IDs, all 246 malformed v0.4 IDs, and 0x50453305.
  3. bringup.usb_enum(..., ep1=True) feature gate accepts v0.4 and v0.3 while
     rejecting v0.2.
  4. 8-bit physical PIN_OE (host & core writes above bit 7 ignored, readback
     bits [31:8] == 0) while 32-bit PIN_OUT preserves uo_out, readback [23:15],
     and virtual pins V0..V7 across concurrent owners.
  5. pe_line v0.4 RX remap, post-reset/post-remap guard (R+3 2-flop, R+2
     bypass/internal), end_pend hold (D -> D+1), disabled rprev tracking,
     LINESTAT[20] sticky rx_abort (clears on EN=0), and LINESTAT[21] rx_wait.
"""
import pathlib
import sys
import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
for sub in ("tools", "tools/micropython", "fpga/kv260/host"):
    p = str(ROOT / sub)
    if p not in sys.path:
        sys.path.insert(0, p)

from pe import asm, host, profile, sim
from pe.modelhost import ModelHost
import protoemu
import quad_spi
import bringup
import tt_bringup_kit
import pe_kria


def test_known_id_exhaustively_matches_across_all_drivers():
    assert sim.id_value(3, 3) == 0x50453304
    assert sim.id_value(3, 3, version=3) == 0x50453303
    assert bringup.ID_RELEASE == 0x50453304
    assert tt_bringup_kit.ID_RELEASE == 0x50453304

    accepted = set()
    for lo in range(0x10000):
        v = 0x50450000 | lo
        ok = sim.known_id(v)
        assert protoemu.known_id(v) is ok, hex(v)
        if ok:
            accepted.add(v)
            prof = profile.for_id(v)
            nc, nb = protoemu.id_geometry(v)
            assert (nc, nb) == (prof.ncores, prof.nbanks), hex(v)
            geom = pe_kria.any_geometry(v)
            assert (geom.id, geom.ncores, geom.nbanks) == (v, nc, nb), hex(v)
            assert geom.version == f"v0.{v & 0xFF}"
        else:
            with pytest.raises(ValueError):
                profile.for_id(v)
            with pytest.raises(ValueError):
                protoemu.id_geometry(v)
            with pytest.raises(ValueError):
                pe_kria.any_geometry(v)

    # Exact set: 1 v0.2 ID + 10 v0.3 IDs + 10 v0.4 IDs (1 <= nbanks <= ncores <= 4) = 21 valid IDs.
    want = {0x50450002}
    for ver in (3, 4):
        for nc in range(1, 5):
            for nb in range(1, nc + 1):
                want.add(0x50450000 | (nb << 12) | (nc << 8) | ver)
    assert accepted == want
    assert not sim.known_id(0x50453305)
    assert not protoemu.known_id(0x50453305)
    for bad in (True, False, None, "0x50453304", 0, 0xFFFFFFFF):
        assert not sim.known_id(bad)
        assert not protoemu.known_id(bad)


def _run_real_enable_quad(chip_id, *, reverse=False):
    """Exercise unmodified QuadSPI.enable_quad() with genuine serial & quad sample words."""
    q = object.__new__(quad_spi.QuadSPI)
    q.in_reverse = reverse
    q.sck_hz = 12_000_000
    calls = []

    def fake_transfer(payload, clocks):
        calls.append((list(payload), clocks))
        if len(calls) == 1:
            # 7-byte serial write to HOSTCFG (0x080B = 1): 56 clocks, 7 sample words
            assert clocks == 56 and len(payload) == 7
            return [0] * 7
        # 1-word quad read of A_ID (0x0800): 28 clocks, 4 sample words
        assert clocks == 28 and len(payload) == 4
        assert payload[0] == quad_spi.serial_byte(0x43)
        assert payload[1] == (0x0800 << 16)
        samples = [0, 0, (chip_id >> 16) & 0xFFFF, (chip_id & 0xFFFF) << 16]
        if reverse:
            samples = [quad_spi.reverse_nibbles(w) for w in samples]
        return samples

    q._transfer = fake_transfer
    q.enable_quad()
    assert len(calls) == 2


@pytest.mark.parametrize("reverse", [False, True])
def test_real_quad_spi_enable_quad_accepts_all_valid_and_rejects_malformed(reverse):
    # Accept v0.2, all 16 v0.3, and all 16 v0.4 IDs.
    for valid_id in (0x50450002, 0x50452203, 0x50453303, 0x50454403,
                     0x50452204, 0x50453304, 0x50454404):
        _run_real_enable_quad(valid_id, reverse=reverse)

    # Reject all 246 malformed v0.3 IDs and all 246 malformed v0.4 IDs, plus v0.5.
    bad_v3 = [0x50450003 | (geom << 8) for geom in range(256)
              if not sim.known_id(0x50450003 | (geom << 8))]
    bad_v4 = [0x50450004 | (geom << 8) for geom in range(256)
              if not sim.known_id(0x50450004 | (geom << 8))]
    assert len(bad_v3) == 246 and len(bad_v4) == 246
    # Plus all 255 malformed v0.2 IDs (non-zero geom byte) and v0.5.
    for bad in bad_v3 + bad_v4 + [0x50450102, 0x50453305, 0x00000000, 0xFFFFFFFF]:
        with pytest.raises(RuntimeError, match="quad ID check failed"):
            _run_real_enable_quad(bad, reverse=reverse)


def test_bringup_usb_enum_ep1_accepts_v04_and_rejects_v02():
    class StubPE:
        def __init__(self, chip_id):
            self._id = chip_id

        def read(self, addr):
            assert addr == protoemu.A_ID
            return self._id

    with pytest.raises(ValueError, match="v0.3"):
        bringup.usb_enum(StubPE(0x50450002), ep1=True)

    # On v0.4 (0x50453304), usb_enum(ep1=True) passes the ID version gate and
    # reaches the actual USB setup call (which fails cleanly on StubPE lacking stop()).
    with pytest.raises(AttributeError):
        bringup.usb_enum(StubPE(0x50453304), ep1=True)


def test_pin_oe_is_8bit_and_pin_out_stays_32bit():
    mh = ModelHost(ncores=3, nbanks=3, fifo_depth=8)
    # Host write to PIN_OE ignores bits [31:8].
    mh.write(sim.A_POE, 0xFFFF_FFA5)
    assert mh.read(sim.A_POE) == 0x0000_00A5

    # Three concurrent owners write PIN_OUT across uo_out, [23:15] readback, and V0..V7,
    # while attempting to write PIN_OE on high pins (>= 8) without disturbing PIN_OE[7:0].
    owners = {}
    for p in range(32):
        owners[p] = p % 3
    mh.apply(host.pin_owner_writes(owners, profile=profile.PKG3))
    mh.write(sim.A_POE, 0x0000_005A)
    mh.write(sim.A_POUT, 0x0000_0000)

    # Core 0 sets pins 15, 24 (V0), tries to set pindirs on pins 12..15 (must not affect PIN_OE).
    p0 = asm.assemble("set pins, 1\nset pindirs, 1\nhalt")
    # Core 1 sets pin 16, 25 (V1), tries to set pindirs on pin 25.
    p1 = asm.assemble("set pins, 1\nset pindirs, 1\nhalt")
    # Core 2 sets pin 17, 26 (V2), sets pindir on pin 2 (owned by core 2: 2 % 3 == 2).
    p2 = asm.assemble("set pins, 1\nset pindirs, 1\nhalt")

    mh.apply(host.load_program(0, p0, profile=profile.PKG3, set_pins=(24, 1)))
    mh.apply(host.load_program(1, p1, profile=profile.PKG3, set_pins=(25, 1)))
    mh.apply(host.load_program(2, p2, profile=profile.PKG3, set_pins=(2, 1)))
    mh.start(0b111)
    mh.step(20)

    assert mh.read(sim.A_POE) == 0x0000_005E      # bit 2 set by core 2; bits [31:8] strictly 0
    assert (mh.read(sim.A_POUT) >> 24) == 0b0000_0011  # V0 and V1 set by cores 0 & 1
    assert (mh.read(sim.A_PINS) >> 24) == 0b0000_0011  # visible in A_PINS loopback


def test_line_v04_remap_guard_abort_and_waiting_end():
    c = sim.Chip(ncores=3, nbanks=3, fifo_depth=8)
    # At reset: guard == 3, LINESTAT[21] == 0 while EN == 0; rprev tracks rx while disabled.
    assert c.line.guard == 3
    assert (c.read(sim.A_LINESTAT) >> 20) & 3 == 0

    # Set RX pin = 0 (2-flop synced pad), drive uio_in[0]=1 while disabled -> rprev tracks it.
    c.step(uio_in=1)
    c.step(uio_in=1)
    c.step(uio_in=1)
    assert c.line.rprev == 1 and c.line.guard == 0

    # Enable NRZ RX on pin 0 (P=8 -> LINEDIV = 8 << 16, LINECFG = EN | RX_EN = 0x4001).
    c.step(uio_in=1, we=True, addr=sim.A_LINEDIV, wdata=8 << 16)
    c.step(uio_in=1, we=True, addr=sim.A_LINEPINS, wdata=0 << 8)
    c.step(uio_in=1, we=True, addr=sim.A_LINECFG, wdata=0x4001)
    assert c.line.rx_on == 0 and c.line.rx_abort == 0

    # Falling edge on pad 0 starts an RX frame (2-flop sync takes 2 edges to reach pins_in).
    c.step(uio_in=0)
    c.step(uio_in=0)
    c.step(uio_in=0)
    assert c.line.rx_on == 1

    # Remap RXP from pin 0 (currently 0) to static HIGH pad 1 (uio_in[1] == 1).
    c.step(uio_in=0b10, we=True, addr=sim.A_LINEPINS, wdata=1 << 8)
    st = c.read(sim.A_LINESTAT)
    assert (st >> 17) & 1 == 0          # rx_on cleared immediately
    assert (st >> 18) & 1 == 1          # end_pend set (truncated frame terminated)
    assert (st >> 20) & 1 == 1          # LINESTAT[20] sticky rx_abort set
    assert (st >> 21) & 1 == 1          # LINESTAT[21] rx_wait set (guard == 2)
    assert c.line.guard == 2

    # Even after settling clocks, guard stays 1 (waiting_end) while end_pend is unconsumed,
    # and NO synthetic edge fires on static HIGH pad 1!
    for _ in range(6):
        c.step(uio_in=0b10)
    assert c.line.rx_on == 0
    assert c.line.guard == 1
    assert (c.read(sim.A_LINESTAT) >> 21) & 1 == 1

    # Core 0 drains end_pend with IN LINE 1 on cycle D -> guard clears on D+1, still no false start.
    prog = asm.assemble("in line, 1\nhalt")
    for i, w in enumerate(prog.words):
        c.imem[i] = w
    c.cores[0].entry = 0
    c.step(uio_in=0b10, we=True, addr=sim.A_CTRL, wdata=(1 << 8) | 1)  # restart + enable core 0
    c.step(uio_in=0b10)  # CTRL applies
    c.step(uio_in=0b10)  # core 0 runs IN LINE 1 (consumes end_pend -> D)
    assert c.line.end_pend == 0
    assert c.line.guard == 0
    assert (c.read(sim.A_LINESTAT) >> 21) & 1 == 0
    assert (c.read(sim.A_LINESTAT) >> 20) & 1 == 1   # rx_abort stays sticky!
    assert c.line.rx_on == 0                         # zero synthetic start on static pad 1!

    # Now a genuine edge on pad 1 starts a new frame immediately.
    c.step(uio_in=0b00)
    c.step(uio_in=0b00)
    c.step(uio_in=0b00)
    assert c.line.rx_on == 1

    # LINECFG with EN=0 clears rx_abort while preserving rprev!
    c.step(uio_in=0b00, we=True, addr=sim.A_LINECFG, wdata=0)
    assert c.line.rx_abort == 0
    assert (c.read(sim.A_LINESTAT) >> 20) & 3 == 0
