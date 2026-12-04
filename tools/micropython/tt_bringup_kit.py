"""Day-1 Tiny Tapeout RP2040/RP2350 Silicon Bring-Up & Built-In Self-Test (BIST) Kit
for Wirelingo (3-core 8x4 ttihp27a release silicon, ID 0x50453303).

Single-file, pure MicroPython + CPython compatible (no tools/pe dependency on board).
Copy protoemu.py and tt_bringup_kit.py to the Tiny Tapeout demo board, then:

    import tt_bringup_kit as kit
    pe = kit.connect()                # enable project, 48 MHz clock, reset, check ID
    res = kit.bist(pe)                # run full 6-stage hardware self-test
    print(res["report"])              # human-readable pass/fail summary
    kit.load_preset(pe, "blink")      # or "uart_hello", "spi_ping", "crc32_check"

Every stage also runs unmodified on CPython against a simulation adapter
(see test/model/test_tt_bringup_kit.py).
"""

from protoemu import (
    ProtoEmu,
    A_ID,
    A_CTRL,
    A_FSET,
    A_FCLR,
    A_SYNCBYP,
    A_OD,
    A_PINS,
    A_POUT,
    A_POE,
    A_HOSTCFG,
    A_LINECFG,
    C_CLKDIV,
    C_CRCCTRL,
    C_CRC,
    C_PC,
    C_STATUS,
    C_R0,
    C_FIFO,
    ST_HALTED,
    ST_FAULT,
    known_id,
    id_geometry,
    _crc32,
)

PROJECT = "tt_um_josusanmartin_protoemu"
ID_RELEASE = 0x50453303
C_POLY_HI = 0x11

# Hardware CRC-32 IEEE 802.3: poly=0x04C11DB7, width=32, OUT_TAP=1
CRC32_CTRL = 0x00AF1DB7
CRC32_POLY_HI = 0x000004C1
CRC32_CHECK_MSG = b"123456789"
CRC32_CHECK_EXPECTED = 0xCBF43926

# ------------------------------------------------------------------
# Pre-assembled Wirelingo v0.3 micro-images (assembled with tools/pe/asm.py)
# Every jump target is 0-based and relocated via _relocate(words, base).
# ------------------------------------------------------------------

# Stage 2: 6-word SRAM table-read stub (v0.3 `mov osr, [r0]`)
#   loop: mov osr, [r0]; mov isr, osr; push block; add r0, 1; jmp r1--, loop; halt
_SRAM_READER_WORDS = (
    0x3003E000,
    0x30030E00,
    0x20020000,
    0x48002001,
    0x00018400,
    0x60000000,
)

# Stage 3: 14-word ALU + FIFO execution proof (runs simultaneously on cores 0, 1, 2)
#   pulls a, b; pushes { (a + b) & 0xFFFF, ((a ^ b) - (b >> 2)) & 0xFFFF }; halts
_ALU_BIST_WORDS = (
    0x28020000,
    0x30000E00,
    0x28020000,
    0x30008E00,
    0x30010000,
    0x48008001,
    0x30018000,
    0x4804C001,
    0x48066002,
    0x4801C001,
    0x10010010,
    0x10018010,
    0x20020000,
    0x60000000,
)

# Stage 4 & preset crc32_check: 10-word HW CRC-32 IEEE engine (shift_out right)
#   mov crc, ~null; loop r0+1 bytes x 8 bits `out null, 1`; mov isr, ::crc; mov isr, ~isr; push; halt
_CRC32_IEEE_WORDS = (
    0x30063000,
    0x28020000,
    0x40010007,
    0x18040001,
    0x00018403,
    0x00018001,
    0x30035800,
    0x30032C00,
    0x20020000,
    0x60000000,
)

# Stage 5: Cross-core virtual pin V0..V7 + Flag F0/F1/F2 handoff across all 3 cores
#   Core 0 (.out_pins v0 8): pull -> drive V0..V7 -> set F0 -> wait F2 clear -> loop
_HANDOFF_C0_WORDS = (
    0x28020000,
    0x30020E00,
    0x58000000,
    0x08051380,
    0x00018000,
    0x60000000,
)
#   Core 1 (.in_pins v0): wait F0 clear -> read V0..V7 -> push -> set F1 -> loop
_HANDOFF_C1_WORDS = (
    0x08050380,
    0x30008800,
    0x480260FF,
    0x30030200,
    0x20020000,
    0x58000001,
    0x00018000,
    0x60000000,
)
#   Core 2 (.in_pins v0): wait F1 clear -> read V0..V7 -> xor 0x5A -> push -> set F2 -> loop
_HANDOFF_C2_WORDS = (
    0x08050B80,
    0x30008800,
    0x480260FF,
    0x4804605A,
    0x30030200,
    0x20020000,
    0x58000002,
    0x00018000,
    0x60000000,
)

# Preset 1: blink (toggles uo0 / P8 every 16 ticks)
_PRESET_BLINK_WORDS = (0x507C0008,)

# Preset 2: uart_hello (8 ticks/bit 8N1 TX on uo0 / P8; shift_out right, side_set 1 opt)
_PRESET_UART_TX_WORDS = (
    0x2E020000,
    0x38300000,
    0x40000007,
    0x18320001,
    0x00018003,
    0x38380001,
)

# Preset 3a: spi_ping external mode (CS_n=uo0, SCK=uo1, MOSI=uo2, MISO=ui0)
_PRESET_SPI_PING_EXT_WORDS = (
    0x28020000,
    0x40000007,
    0x50180008,
    0x181A0001,
    0x14120001,
    0x04018003,
    0x301C1000,
    0x50020008,
    0x20020000,
)

# Preset 3b: spi_ping virtual-loopback mode (MOSI=MISO=V0, SCK=V1, zero external wiring)
_PRESET_SPI_PING_LOOP_WORDS = (
    0x28020000,
    0x40000007,
    0x181A0001,
    0x14120001,
    0x04018002,
    0x20020000,
)

PRESET_NAMES = ("blink", "uart_hello", "spi_ping", "crc32_check")


def _relocate(words, base):
    """Relocate JMP (op=0) and CALL (op=13) targets from 0-based image to `base`."""
    out = []
    for w in words:
        op = w >> 27
        if op == 0 or op == 13:
            target = (w & 0x3FF) + base
            w = (w & ~0x3FF) | (target & 0x3FF)
        out.append(w)
    return out


def _reset_chip_state(pe, ncores=3):
    """Stop all cores, clear all FIFOs/flags/line-unit, and reset pin state."""
    mask = (1 << ncores) - 1
    pe.write(A_CTRL, mask << 16)       # disable all cores + clear all FIFOs
    pe.write(A_FCLR, 0xFF)             # clear global flags F0..F7
    pe.write(A_LINECFG, 0)             # disable line unit
    pe.write(A_SYNCBYP, 0)             # restore 2-flop sync
    pe.write(A_OD, 0)                  # push-pull
    pe.write(A_POUT, 0)                # outputs low
    pe.write(A_POE, 0)                 # uio inputs (released)
    pe.set_pin_owners({})              # all pins back to core 0


def _wait_halted(pe, cores, max_polls=2000):
    """Poll STATUS until every core in `cores` has HALTED=1 (raises on FAULT or timeout)."""
    for _ in range(max_polls):
        done = True
        for c in cores:
            st = pe.status(c)
            if st & ST_FAULT:
                raise RuntimeError("core %d faulted (STATUS=0x%04X)" % (c, st))
            if not (st & ST_HALTED):
                done = False
        if done:
            return
    raise RuntimeError("timed out waiting for cores %r to halt" % (list(cores),))


def _sram_pattern_word(pattern, bank, idx):
    """Deterministic 32-bit SRAM test pattern word.

    Default complementary suite ("checkerboard", "checkerboard_inv",
    "addr_unique", "addr_unique_inv") drives BOTH 0 and 1 at every bit (0..31)
    of every word (0..255) across all 3 banks and is bank-distinct at every
    address so cross-bank physical aliasing is caught immediately.
    """
    if pattern == "walking1":
        return 1 << ((idx + bank) & 31)
    if pattern == "walking0":
        return (~(1 << ((idx + bank) & 31))) & 0xFFFFFFFF
    if pattern == "checkerboard":
        return 0x55555555 if ((idx + bank) & 1) == 0 else 0xAAAAAAAA
    if pattern == "checkerboard_inv":
        return 0xAAAAAAAA if ((idx + bank) & 1) == 0 else 0x55555555
    if pattern == "addr_unique":
        base = (
            ((bank & 0xFF) << 24)
            | (((idx * 37 + bank * 13) & 0xFF) << 16)
            | ((idx & 0xFF) << 8)
            | ((~idx) & 0xFF)
        )
        return (base ^ 0xA5000000) & 0xFFFFFFFF
    if pattern == "addr_unique_inv":
        return (~_sram_pattern_word("addr_unique", bank, idx)) & 0xFFFFFFFF
    raise ValueError("unknown SRAM pattern: %r" % (pattern,))


DEFAULT_SRAM_PATTERNS = (
    "checkerboard",
    "checkerboard_inv",
    "addr_unique",
    "addr_unique_inv",
)


def _choose_bank_orders(pats, nbanks):
    """Assign ascending (False: 0..nbanks-1) or descending (True: nbanks-1..0)
    write order per pattern pass so bank-distinguishing patterns alternate
    directions and catch one-way cross-bank write leaks in both directions."""
    orders = []
    all_distinct_count = 0
    other_count = 0
    for p in pats:
        if nbanks >= 3 and _sram_pattern_word(p, 0, 0) != _sram_pattern_word(p, 2, 0):
            rev = (all_distinct_count & 1) == 1
            all_distinct_count += 1
        else:
            rev = (other_count & 1) == 1
            other_count += 1
        orders.append(rev)
    return tuple(orders)


def _resolve_full_coverage(allow_partial_patterns, require_full_coverage):
    if require_full_coverage is None:
        return not allow_partial_patterns
    if allow_partial_patterns and require_full_coverage:
        raise ValueError(
            "cannot set both allow_partial_patterns=True and require_full_coverage=True"
        )
    return bool(require_full_coverage)


def _analyze_sram_patterns(patterns, nbanks, bank_words, require_full_coverage=True):
    """Validate SRAM BIST pattern sequence and analyze full-coverage guarantees:
      1. Non-empty iterable of known pattern names (never a bare string/bytes).
      2. Complementary polarity: every bit (0..31) of every word across all banks
         takes both 0 and 1.
      3. Pairwise cross-bank distinguishability in both write directions: at every
         word address 0..bank_words-1 and for every distinct pair of banks b1 != b2,
         expected pattern words differ in both ascending and descending write passes.
    Returns (pats, bank_orders, complementary_ok, alias_ok).
    """
    if isinstance(patterns, (str, bytes)):
        raise ValueError("sram_patterns must be a sequence of pattern names, not a string/bytes")
    try:
        pats = tuple(patterns)
    except TypeError:
        raise ValueError("sram_patterns must be a non-empty iterable of pattern names")
    if not pats:
        raise ValueError("sram_patterns must be non-empty")
    for p in pats:
        _sram_pattern_word(p, 0, 0)

    orders = _choose_bank_orders(pats, nbanks)

    complementary_ok = True
    bad_comp = None
    for bank in range(nbanks):
        for idx in range(bank_words):
            or_mask = 0
            and_mask = 0xFFFFFFFF
            for p in pats:
                w = _sram_pattern_word(p, bank, idx)
                or_mask |= w
                and_mask &= w
            if or_mask != 0xFFFFFFFF or and_mask != 0:
                complementary_ok = False
                bad_comp = (bank, idx)
                break
        if not complementary_ok:
            break

    pairwise_ok = True
    bidirectional_ok = True
    bad_pair = None
    bad_dir = None
    if nbanks > 1:
        for idx in range(bank_words):
            vals = [
                [_sram_pattern_word(p, bank, idx) for bank in range(nbanks)]
                for p in pats
            ]
            for b1 in range(nbanks):
                for b2 in range(b1 + 1, nbanks):
                    diff_asc = False
                    diff_desc = False
                    for pi in range(len(pats)):
                        if vals[pi][b1] != vals[pi][b2]:
                            if orders[pi]:
                                diff_desc = True
                            else:
                                diff_asc = True
                    if not diff_asc and not diff_desc:
                        pairwise_ok = False
                        bidirectional_ok = False
                        if bad_pair is None:
                            bad_pair = (b1, b2, idx)
                        break
                    if not (diff_asc and diff_desc):
                        bidirectional_ok = False
                        if bad_dir is None:
                            bad_dir = (b1, b2, idx)
                if not pairwise_ok:
                    break
            if not pairwise_ok:
                break
    alias_ok = pairwise_ok and bidirectional_ok

    if require_full_coverage:
        if not complementary_ok:
            raise ValueError(
                "sram_patterns %r do not drive both 0 and 1 on every bit of "
                "bank %d word %d (pass require_full_coverage=False or "
                "allow_partial_patterns=True to override)"
                % (pats, bad_comp[0], bad_comp[1])
            )
        if not pairwise_ok:
            raise ValueError(
                "sram_patterns %r do not distinguish bank %d from bank %d at "
                "word %d (pass require_full_coverage=False or "
                "allow_partial_patterns=True to override)"
                % (pats, bad_pair[0], bad_pair[1], bad_pair[2])
            )
        if not bidirectional_ok:
            raise ValueError(
                "sram_patterns %r do not distinguish bank %d from bank %d in "
                "both write directions at word %d (pass require_full_coverage=False "
                "or allow_partial_patterns=True to override)"
                % (pats, bad_dir[0], bad_dir[1], bad_dir[2])
            )

    return pats, orders, complementary_ok, alias_ok


def _validate_sram_patterns(
    patterns, nbanks, bank_words, require_full_coverage=True, require_complementary=None
):
    """Validate SRAM BIST pattern sequence (non-empty, known names, and by default
    driving both 0 and 1 on every bit plus pairwise bank-distinguishing signatures
    in both write directions across all addresses)."""
    if require_complementary is not None:
        require_full_coverage = bool(require_complementary)
    pats, _, _, _ = _analyze_sram_patterns(
        patterns, nbanks, bank_words, require_full_coverage=require_full_coverage
    )
    return pats


def _write_imem_chunked(pe, base_addr, words, chunk=64):
    """Write IMEM words in small SPI bursts (friendly to RP2040/RP2350 MicroPython RAM)."""
    n = len(words)
    i = 0
    while i < n:
        pe.write(base_addr + i, words[i : i + chunk])
        i += chunk


def _alu_expected(a, b):
    """Reference 32-bit signature for _ALU_BIST_WORDS."""
    hi = (a + b) & 0xFFFF
    lo = ((a ^ b) - (b >> 2)) & 0xFFFF
    return (hi << 16) | lo


def _clkdiv_for(project_hz, tick_hz):
    """Compute Q16.8 CLKDIV register value (INT << 8 | FRAC)."""
    raw = int(round((project_hz * 256.0) / tick_hz))
    if raw < 0x100:
        raw = 0x100
    if raw > 0xFFFFFF:
        raw = 0xFFFFFF
    return raw


# ------------------------------------------------------------------
# Public API: connect(), probe(), bist(), load_preset(), format_report()
# ------------------------------------------------------------------

def connect(clock_hz=48_000_000, soft_spi=None, force_enable=False):
    """Tiny Tapeout DemoBoard helper (MicroPython on RP2040/RP2350):
    selects tt_um_josusanmartin_protoemu, starts the project clock, resets the
    ASIC cleanly, verifies chip ID 0x50453303, and returns a configured ProtoEmu.
    """
    import time
    from ttboard.demoboard import DemoBoard
    from ttboard.mode import RPMode

    tt = DemoBoard.get()
    proj = getattr(tt.shuttle, PROJECT)
    ok = proj.enable(force=True) if force_enable else proj.enable()
    if ok is False:
        raise RuntimeError(
            "TT SDK refused to enable %s (try force_enable=True)" % PROJECT
        )
    tt.mode = RPMode.ASIC_RP_CONTROL
    tt.uio_oe_pico.value = 0
    tt.reset_project(True)
    tt.clock_project_PWM(clock_hz)
    actual = tt.auto_clocking_freq
    if actual != clock_hz:
        raise RuntimeError(
            "project clock %r Hz != requested %r Hz" % (actual, clock_hz)
        )
    time.sleep_ms(10)
    tt.reset_project(False)
    time.sleep_ms(1)
    pe = ProtoEmu(tt)
    info = probe(pe)
    if not info["ok"]:
        raise RuntimeError("probe failed: %s" % info["error"])
    if soft_spi is not None:
        pe.use_soft_spi(soft_spi)
    return pe


def probe(pe, expected_id=ID_RELEASE):
    """Check chip ID (default 0x50453303) and reset all 3 cores cleanly.

    Never raises on an ID mismatch — returns a structured dict with `ok=False`
    and diagnostic `error` so interactive bring-up and automated BIST report cleanly.
    """
    got = pe.read(A_ID)
    if not known_id(got):
        exp_msg = (
            "expected 0x%08X" % expected_id
            if expected_id is not None
            else "expected a known Wirelingo v0.2/v0.3 ID"
        )
        return {
            "ok": False,
            "chip_id": got,
            "expected_id": expected_id,
            "ncores": 0,
            "nbanks": 0,
            "version": got & 0xFF,
            "error": (
                "unexpected chip ID 0x%08X (%s): check shuttle "
                "project select, project clock, and DIP switches ui[7:5]"
                % (got, exp_msg)
            ),
        }
    if expected_id is not None and got != expected_id:
        nc, nb = id_geometry(got)
        return {
            "ok": False,
            "chip_id": got,
            "expected_id": expected_id,
            "ncores": nc,
            "nbanks": nb,
            "version": got & 0xFF,
            "error": (
                "chip ID 0x%08X (%d cores, %d banks) != expected 0x%08X"
                % (got, nc, nb, expected_id)
            ),
        }
    pe.use_id(got)
    nc, nb = id_geometry(got)
    _reset_chip_state(pe, ncores=nc)
    return {
        "ok": True,
        "chip_id": got,
        "expected_id": expected_id,
        "ncores": nc,
        "nbanks": nb,
        "version": got & 0xFF,
        "error": None,
    }


def _stage_1_id_and_regs(pe, expected_id):
    info = probe(pe, expected_id=expected_id)
    if not info["ok"]:
        return {
            "stage": 1,
            "name": "ID & Register Readback",
            "status": "FAIL",
            "detail": info["error"],
            "metrics": {"chip_id": "0x%08X" % info["chip_id"]},
        }

    nc = info["ncores"]
    # Check CTRL enable/disable readback while cores are halted on HALT instructions
    for c in range(nc):
        base = c * 256
        pe.load(c, [0x60000000], base=base)  # single HALT word
    ctrl_mask = (1 << nc) - 1
    pe.write(A_CTRL, ctrl_mask | (ctrl_mask << 8))
    ctrl_en = pe.read(A_CTRL) & ctrl_mask
    if ctrl_en != ctrl_mask:
        _reset_chip_state(pe, nc)
        return {
            "stage": 1,
            "name": "ID & Register Readback",
            "status": "FAIL",
            "detail": "CTRL enable readback 0x%X != 0x%X" % (ctrl_en, ctrl_mask),
            "metrics": {},
        }
    pe.write(A_CTRL, 0)
    ctrl_dis = pe.read(A_CTRL) & ctrl_mask
    if ctrl_dis != 0:
        _reset_chip_state(pe, nc)
        return {
            "stage": 1,
            "name": "ID & Register Readback",
            "status": "FAIL",
            "detail": "CTRL disable readback 0x%X != 0" % ctrl_dis,
            "metrics": {},
        }

    # Check STATUS (zero fault) and R0..R3 scratch write/readback on all 3 cores
    for c in range(nc):
        st = pe.status(c)
        if st & ST_FAULT:
            _reset_chip_state(pe, nc)
            return {
                "stage": 1,
                "name": "ID & Register Readback",
                "status": "FAIL",
                "detail": "core %d STATUS fault bit set (0x%04X)" % (c, st),
                "metrics": {},
            }
        pats = [
            (0x1357 + c * 0x1111) & 0xFFFF,
            (0x2468 + c * 0x1111) & 0xFFFF,
            (0xA55A ^ (c * 0x3333)) & 0xFFFF,
            (0x5AA5 ^ (c * 0x2222)) & 0xFFFF,
        ]
        pe.write(pe.core_reg(c, C_R0), pats)
        got = pe.read(pe.core_reg(c, C_R0), 4)
        if got != pats:
            _reset_chip_state(pe, nc)
            return {
                "stage": 1,
                "name": "ID & Register Readback",
                "status": "FAIL",
                "detail": "core %d R0..R3 mismatch: got %r want %r" % (c, got, pats),
                "metrics": {},
            }

    # Check global FLAGS_SET / FLAGS_CLR readback
    pe.write(A_FCLR, 0xFF)
    pe.write(A_FSET, 0xA5)
    f1 = pe.read(A_FSET) & 0xFF
    pe.write(A_FCLR, 0xA5)
    f2 = pe.read(A_FSET) & 0xFF
    if f1 != 0xA5 or f2 != 0x00:
        _reset_chip_state(pe, nc)
        return {
            "stage": 1,
            "name": "ID & Register Readback",
            "status": "FAIL",
            "detail": "FLAGS readback failed: set=0x%02X clr=0x%02X" % (f1, f2),
            "metrics": {},
        }

    _reset_chip_state(pe, nc)
    return {
        "stage": 1,
        "name": "ID & Register Readback",
        "status": "PASS",
        "detail": (
            "ID=0x%08X (%dc/%db v%d), CTRL/STATUS/R0..R3/FLAGS verified"
            % (info["chip_id"], nc, info["nbanks"], info["version"])
        ),
        "metrics": {
            "chip_id": "0x%08X" % info["chip_id"],
            "ncores": nc,
            "nbanks": info["nbanks"],
        },
    }


def _verify_sram_pass_all_banks(
    pe, nbanks, start_idx, count, stub_offset, pattern, max_polls=4000, reverse_banks=False
):
    """Write `pattern` into [start_idx : start_idx + count] across ALL banks first
    (in ascending or descending bank order), then load each bank's 6-word reader stub
    at `stub_offset` and verify every single 32-bit word bit-for-bit. Writing all banks
    in alternating directions across patterns catches both symmetric and one-way
    cross-bank physical aliasing in Pass A and Pass B.
    """
    mask = (1 << pe.ncores) - 1
    pe.stop(mask)
    pe.clear_fifos(mask)

    bank_order = range(nbanks - 1, -1, -1) if reverse_banks else range(nbanks)
    expected_by_bank = [None] * nbanks
    for bank in bank_order:
        bank_base = bank * 256
        expected = [_sram_pattern_word(pattern, bank, start_idx + i) for i in range(count)]
        expected_by_bank[bank] = expected
        _write_imem_chunked(pe, bank_base + start_idx, expected)

    checked = 0
    for bank in range(nbanks):
        bank_base = bank * 256
        stub_base = bank_base + stub_offset
        expected = expected_by_bank[bank]

        pe.stop(1 << bank)
        pe.clear_fifos(1 << bank)
        stub_words = _relocate(_SRAM_READER_WORDS, stub_base)
        pe.load(bank, stub_words, base=stub_base)
        pe.write(pe.core_reg(bank, C_R0), [start_idx, count - 1])
        pe.start(1 << bank)

        got = []
        for _ in range(max_polls):
            chunk = pe.pop_all(bank)
            if chunk:
                got.extend(chunk)
            if len(got) >= count:
                break
            st = pe.status(bank)
            if st & ST_FAULT:
                pe.stop(1 << bank)
                return checked, "bank %d faulted during %s readback (STATUS=0x%04X)" % (bank, pattern, st)
        pe.stop(1 << bank)

        if len(got) != count:
            return checked, "bank %d %s [%d..%d]: got %d/%d words" % (
                bank, pattern, start_idx, start_idx + count - 1, len(got), count
            )
        for i in range(count):
            if got[i] != expected[i]:
                return checked, (
                    "bank %d word %d (%s): mismatch got=0x%08X want=0x%08X"
                    % (bank, start_idx + i, pattern, got[i], expected[i])
                )
        checked += count
    return checked, None


def _stage_2_sram_bist(
    pe, patterns, bank_words=256, allow_partial_patterns=False, require_full_coverage=None
):
    nbanks = pe.nbanks
    full_cov = _resolve_full_coverage(allow_partial_patterns, require_full_coverage)
    pats, orders, complementary_ok, alias_ok = _analyze_sram_patterns(
        patterns, nbanks, bank_words, require_full_coverage=full_cov
    )
    stub_len = len(_SRAM_READER_WORDS)  # 6 words
    pass_a_count = bank_words - stub_len  # 250 words: 0..249 (stub at 250..255)
    pass_b_count = stub_len               #   6 words: 250..255 (stub at 0..5)
    words_checked = 0

    for pat_idx in range(len(pats)):
        pat = pats[pat_idx]
        rev = orders[pat_idx]
        n_a, err = _verify_sram_pass_all_banks(
            pe, nbanks, 0, pass_a_count, pass_a_count, pat, reverse_banks=rev
        )
        words_checked += n_a
        if err is not None:
            _reset_chip_state(pe, pe.ncores)
            return {
                "stage": 2,
                "name": "3x256 SRAM Pattern BIST",
                "status": "FAIL",
                "detail": err,
                "metrics": {"words_checked": words_checked, "failed_pattern": pat},
            }

        n_b, err = _verify_sram_pass_all_banks(
            pe, nbanks, pass_a_count, pass_b_count, 0, pat, reverse_banks=rev
        )
        words_checked += n_b
        if err is not None:
            _reset_chip_state(pe, pe.ncores)
            return {
                "stage": 2,
                "name": "3x256 SRAM Pattern BIST",
                "status": "FAIL",
                "detail": err,
                "metrics": {"words_checked": words_checked, "failed_pattern": pat},
            }

    _reset_chip_state(pe, pe.ncores)
    total_bank_words = nbanks * bank_words
    if complementary_ok and alias_ok:
        cov_note = "stuck-0/1 + cross-bank aliasing checked"
    elif complementary_ok:
        cov_note = "stuck-0/1 checked; cross-bank aliasing NOT verified"
    elif alias_ok:
        cov_note = "partial polarity coverage; cross-bank aliasing checked"
    else:
        cov_note = "partial coverage; cross-bank aliasing NOT verified"
    return {
        "stage": 2,
        "name": "3x256 SRAM Pattern BIST",
        "status": "PASS",
        "detail": (
            "%dx%d=%d words verified x %d patterns (%d total word reads, 0 bit errors; %s)"
            % (nbanks, bank_words, total_bank_words, len(pats), words_checked, cov_note)
        ),
        "metrics": {
            "banks": nbanks,
            "words_per_bank": bank_words,
            "patterns": list(pats),
            "total_word_checks": words_checked,
            "complementary_verified": complementary_ok,
            "alias_verified": alias_ok,
        },
    }


def _stage_3_alu_fifo(pe):
    nc = pe.ncores
    _reset_chip_state(pe, nc)
    vectors = (
        (0x1234, 0x5678),
        (0xA55A, 0x3CC3),
        (0xFFFF, 0x0042),
        (0x8001, 0x7FFF),
    )[:nc]

    for c in range(nc):
        base = c * 256
        pe.load(c, _relocate(_ALU_BIST_WORDS, base), base=base)
        a, b = vectors[c]
        pe.push(c, a)
        pe.push(c, b)

    mask = (1 << nc) - 1
    pe.start(mask)
    try:
        _wait_halted(pe, range(nc))
    except RuntimeError as exc:
        _reset_chip_state(pe, nc)
        return {
            "stage": 3,
            "name": "3-Core ALU + FIFO Proof",
            "status": "FAIL",
            "detail": str(exc),
            "metrics": {},
        }

    sigs = {}
    for c in range(nc):
        a, b = vectors[c]
        want = _alu_expected(a, b)
        got = pe.pop_all(c)
        if got != [want]:
            _reset_chip_state(pe, nc)
            return {
                "stage": 3,
                "name": "3-Core ALU + FIFO Proof",
                "status": "FAIL",
                "detail": "core %d ALU mismatch: got %r want [0x%08X]" % (c, got, want),
                "metrics": {},
            }
        sigs["core%d" % c] = "0x%08X" % want

    _reset_chip_state(pe, nc)
    return {
        "stage": 3,
        "name": "3-Core ALU + FIFO Proof",
        "status": "PASS",
        "detail": "%d cores executed ALU+FIFO in parallel (%s)" % (
            nc, ", ".join("%s=%s" % (k, sigs[k]) for k in sorted(sigs))
        ),
        "metrics": sigs,
    }


def _setup_hw_crc32(pe, data, core=0):
    """Load the 10-word IEEE 802.3 CRC-32 firmware and configure hardware CRC registers."""
    base = core * 256
    pe.stop(1 << core)
    pe.clear_fifos(1 << core)
    pe.load(core, _relocate(_CRC32_IEEE_WORDS, base), base=base, shiftctrl=0x1)
    pe.write(pe.core_reg(core, C_CRCCTRL), CRC32_CTRL)
    pe.write(pe.core_reg(core, C_POLY_HI), CRC32_POLY_HI)
    pe.write(pe.core_reg(core, C_CRC), 0)
    if data:
        pe.write(pe.core_reg(core, C_R0), len(data) - 1)


def run_hw_crc32(pe, data=CRC32_CHECK_MSG, core=0):
    """Run Wirelingo's hardware 32-bit CRC-32 IEEE engine on `data` and return the uint32 digest."""
    data = bytes(data)
    if not data:
        return 0x00000000
    _setup_hw_crc32(pe, data, core=core)
    pe.start(1 << core)
    for b in data:
        pe.push(core, b)
    _wait_halted(pe, (core,))
    out = pe.pop_all(core)
    pe.stop(1 << core)
    if len(out) != 1:
        raise RuntimeError("CRC-32 core returned %d words (expected 1)" % len(out))
    return out[0]


def _stage_4_crc32(pe):
    _reset_chip_state(pe, pe.ncores)
    try:
        got = run_hw_crc32(pe, CRC32_CHECK_MSG, core=0)
    except RuntimeError as exc:
        _reset_chip_state(pe, pe.ncores)
        return {
            "stage": 4,
            "name": "Hardware CRC-32 IEEE",
            "status": "FAIL",
            "detail": str(exc),
            "metrics": {},
        }
    _reset_chip_state(pe, pe.ncores)
    if got != CRC32_CHECK_EXPECTED:
        return {
            "stage": 4,
            "name": "Hardware CRC-32 IEEE",
            "status": "FAIL",
            "detail": (
                "CRC-32('123456789') mismatch: got=0x%08X want=0x%08X"
                % (got, CRC32_CHECK_EXPECTED)
            ),
            "metrics": {"got": "0x%08X" % got, "expected": "0x%08X" % CRC32_CHECK_EXPECTED},
        }
    return {
        "stage": 4,
        "name": "Hardware CRC-32 IEEE",
        "status": "PASS",
        "detail": "CRC-32('123456789') = 0x%08X (exact IEEE 802.3 match)" % got,
        "metrics": {"got": "0x%08X" % got, "expected": "0x%08X" % CRC32_CHECK_EXPECTED},
    }


def _stage_5_crosscore_handoff(pe):
    if pe.ncores < 3 or pe.nbanks < 3:
        return {
            "stage": 5,
            "name": "Cross-Core Flags & V0..V7",
            "status": "SKIPPED",
            "detail": "requires 3 cores (chip has %d)" % pe.ncores,
            "metrics": {},
        }
    _reset_chip_state(pe, pe.ncores)
    payload = (0xAA, 0x55, 0xA5, 0x3C)
    count = len(payload)

    # Core 0 owns V0..V7 (P24..P31), drives each byte and signals F0 -> Core 1 -> F1 -> Core 2 -> F2
    pe.set_pin_owners({p: 0 for p in range(24, 32)})
    pe.load(0, _relocate(_HANDOFF_C0_WORDS, 0), base=0, pinctrl0=0x00000818)
    pe.load(1, _relocate(_HANDOFF_C1_WORDS, 256), base=256, pinctrl1=0x00180000)
    pe.load(2, _relocate(_HANDOFF_C2_WORDS, 512), base=512, pinctrl1=0x00180000)
    for c in range(3):
        pe.write(pe.core_reg(c, C_R0), count - 1)
    for b in payload:
        pe.push(0, b)

    pe.start(0b111)
    try:
        _wait_halted(pe, (0, 1, 2))
    except RuntimeError as exc:
        _reset_chip_state(pe, pe.ncores)
        return {
            "stage": 5,
            "name": "Cross-Core Flags & V0..V7",
            "status": "FAIL",
            "detail": str(exc),
            "metrics": {},
        }

    got1 = pe.pop_all(1)
    got2 = pe.pop_all(2)
    want1 = list(payload)
    want2 = [b ^ 0x5A for b in payload]
    _reset_chip_state(pe, pe.ncores)

    if got1 != want1 or got2 != want2:
        return {
            "stage": 5,
            "name": "Cross-Core Flags & V0..V7",
            "status": "FAIL",
            "detail": "handoff mismatch: c1=%r (want %r), c2=%r (want %r)" % (got1, want1, got2, want2),
            "metrics": {},
        }
    return {
        "stage": 5,
        "name": "Cross-Core Flags & V0..V7",
        "status": "PASS",
        "detail": "4/4 patterns across V0..V7 + F0/F1/F2 verified on Cores 0->1->2",
        "metrics": {"patterns": [hex(b) for b in payload], "core2_xored": [hex(b) for b in got2]},
    }


def _check_chip_id(got, expected_id, label):
    if not isinstance(got, int) or not known_id(got):
        exp_msg = (
            "expected 0x%08X" % expected_id
            if expected_id is not None
            else "expected a known Wirelingo v0.2/v0.3 ID"
        )
        got_hex = "0x%08X" % got if isinstance(got, int) else repr(got)
        raise RuntimeError("%s %s invalid (%s)" % (label, got_hex, exp_msg))
    if expected_id is not None and got != expected_id:
        raise RuntimeError("%s 0x%08X != 0x%08X" % (label, got, expected_id))


def _stage_6_quad_spi(
    pe,
    quad,
    quad_enable,
    quad_disable,
    expected_id,
    onebit_transport=None,
    onebit_verify=None,
):
    if not quad:
        return {
            "stage": 6,
            "name": "Quad-SPI Mode & Burst",
            "status": "SKIPPED",
            "detail": "1-bit transport active (pass quad=True with quad transport to test)",
            "metrics": {},
        }

    has_attached_quad = pe.transport is not None and hasattr(pe.transport, "enable_quad")
    if quad_enable is None and not has_attached_quad:
        return {
            "stage": 6,
            "name": "Quad-SPI Mode & Burst",
            "status": "FAIL",
            "detail": "quad=True requested, but no quad transport or quad_enable callback provided",
            "metrics": {},
        }

    orig_transport = pe.transport
    quad_transport_used = None
    qid = None
    stage_err = None
    try:
        # Enable quad mode via callback or attached transport.enable_quad().
        # Wrapped in try/finally so even a partial-enable exception after writing
        # HOSTCFG=1 always rolls back HOSTCFG=0 and restores 1-bit transport!
        if quad_enable is not None:
            quad_enable(pe)
        else:
            pe.transport.enable_quad()
        quad_transport_used = pe.transport

        # 1. Verify chip ID over Quad-SPI read
        qid = pe.read(A_ID)
        _check_chip_id(qid, expected_id, "quad ID read")

        # 2. Verify 4-word incremental Quad-SPI write + readback (C_R0..C_R3 on Core 0)
        burst = [0x1122, 0x3344, 0x5566, 0x7788]
        pe.write(pe.core_reg(0, C_R0), burst)
        got = pe.read(pe.core_reg(0, C_R0), 4)
        if got != burst:
            raise RuntimeError("quad burst R0..R3 mismatch: got %r want %r" % (got, burst))

        # 3. Verify fixed-address Quad-SPI FIFO burst push + STATUS level readback
        pe.clear_fifos(0b111)
        pe.write(pe.core_reg(1, C_FIFO), [0xDEADBEEF, 0xCAFEBABE, 0x12345678, 0xA5A55A5A], fixed=True)
        lvl = pe.status(1) & 15
        if lvl != 4:
            raise RuntimeError("quad fixed FIFO burst level=%d != 4" % lvl)
        pe.clear_fifos(0b111)
    except Exception as exc:
        stage_err = str(exc)
    finally:
        # Always attempt to clear HOSTCFG.QUAD_EN=0 while active transport is still
        # attached (if quad mode was entered), then disable/release the quad transport,
        # and finally clear HOSTCFG=0 on 1-bit SPI as a safety net.
        try:
            pe.write(A_HOSTCFG, 0)
        except Exception:
            pass
        disabled_ok = False
        if quad_disable is not None:
            try:
                quad_disable(pe)
                disabled_ok = True
            except Exception as exc:
                if stage_err is None:
                    stage_err = "quad_disable failed: %s" % exc
        elif pe.transport is not None and hasattr(pe.transport, "disable_quad"):
            try:
                pe.transport.disable_quad()
                disabled_ok = True
            except Exception as exc:
                if stage_err is None:
                    stage_err = "transport.disable_quad failed: %s" % exc
        if (quad_disable is None or not disabled_ok) and pe.transport is not orig_transport:
            pe.transport = orig_transport
        try:
            pe.write(A_HOSTCFG, 0)
        except Exception:
            pass

    if stage_err is not None:
        return {
            "stage": 6,
            "name": "Quad-SPI Mode & Burst",
            "status": "FAIL",
            "detail": stage_err,
            "metrics": {},
        }

    # Confirm genuine 1-bit SPI readback works after leaving quad mode and
    # releasing pins. Never silently route this check over the still-attached
    # quad transport!
    try:
        if onebit_verify is not None:
            saved_transport = pe.transport
            if onebit_transport is not None:
                if quad_transport_used is not None and onebit_transport is quad_transport_used:
                    raise RuntimeError("onebit_transport must be distinct from the quad transport")
                try:
                    pe.transport = onebit_transport
                    pe.write(A_HOSTCFG, 0)
                    id_back = onebit_verify(pe)
                finally:
                    pe.transport = saved_transport
                recovery_path = "onebit_verify_transport"
            elif saved_transport is not None:
                # Detach the still-attached quad adapter before invoking driver-based
                # callbacks (e.g., ProtoEmu.read_id) so a broken 1-bit GPIO path fails
                # instead of silently reading through the quad adapter.
                try:
                    pe.transport = None
                    id_back = onebit_verify(pe)
                finally:
                    pe.transport = saved_transport
                recovery_path = "onebit_verify_detached"
            else:
                id_back = onebit_verify(pe)
                recovery_path = "onebit_verify_bit_bang"
        elif onebit_transport is not None:
            if quad_transport_used is not None and onebit_transport is quad_transport_used:
                raise RuntimeError("onebit_transport must be distinct from the quad transport")
            saved_transport = pe.transport
            try:
                pe.transport = onebit_transport
                pe.write(A_HOSTCFG, 0)
                id_back = pe.read(A_ID)
            finally:
                pe.transport = saved_transport
            recovery_path = "onebit_transport"
        elif pe.transport is None:
            id_back = pe.read(A_ID)
            recovery_path = "bit_bang"
        else:
            # An attached transport is still present (e.g., already-attached
            # transport path with no quad_disable and no explicit 1-bit verifier).
            # Temporarily detach pe.transport so the recovery read genuinely executes
            # over 1-bit GPIO SPI; if 1-bit GPIO is broken/unavailable, this FAILS.
            saved_transport = pe.transport
            try:
                pe.transport = None
                if getattr(pe, "_spi", None) is None and hasattr(pe, "_set_ui"):
                    pe._set_ui()
                id_back = pe.read(A_ID)
            finally:
                pe.transport = saved_transport
            recovery_path = "bit_bang_detached"
        _check_chip_id(id_back, expected_id, "post-quad 1-bit ID read")
        if id_back != qid:
            raise RuntimeError(
                "post-quad 1-bit ID read 0x%08X != quad ID 0x%08X" % (id_back, qid)
            )
    except Exception as exc:
        return {
            "stage": 6,
            "name": "Quad-SPI Mode & Burst",
            "status": "FAIL",
            "detail": "post-quad 1-bit recovery failed: %s" % exc,
            "metrics": {},
        }

    recovery_desc = (
        "caller-attested 1-bit restore (%s)" % recovery_path
        if onebit_verify is not None
        else "1-bit restore verified (%s)" % recovery_path
    )
    return {
        "stage": 6,
        "name": "Quad-SPI Mode & Burst",
        "status": "PASS",
        "detail": (
            "QUAD_EN switch, ID=0x%08X, 4-word inc/fixed bursts & %s"
            % (qid, recovery_desc)
        ),
        "metrics": {
            "quad_id": "0x%08X" % qid,
            "onebit_id": "0x%08X" % id_back,
            "onebit_recovery_path": recovery_path,
            "burst_words": 4,
        },
    }


def format_report(result):
    """Format a bist() result dict as a crisp human-readable pass/fail summary table."""
    lines = [
        "======================================================================",
        " Wirelingo Day-1 Silicon Bring-Up & BIST Report",
        "======================================================================",
    ]
    for st in result["stages"]:
        lines.append(
            " [Stage %d] %-26s : %-7s  %s"
            % (st["stage"], st["name"], st["status"], st["detail"])
        )
    lines.append("----------------------------------------------------------------------")
    verdict = "ALL STAGES PASSED" if result["ok"] else "BIST FAILED"
    lines.append(
        " VERDICT: %s  (passed=%d, failed=%d, skipped=%d)"
        % (verdict, result["passed"], result["failed"], result["skipped"])
    )
    lines.append("======================================================================")
    return "\n".join(lines)


def bist(
    pe,
    expected_id=ID_RELEASE,
    quad=False,
    quad_enable=None,
    quad_disable=None,
    sram_patterns=DEFAULT_SRAM_PATTERNS,
    stop_on_id_fail=True,
    allow_partial_patterns=False,
    require_full_coverage=None,
    onebit_transport=None,
    onebit_verify=None,
):
    """Run the structured 6-stage Day-1 hardware Built-In Self-Test (BIST).

    Stages:
      1. ID & register readback (ID, CTRL, STATUS, R0..R3, FLAGS)
      2. Full 3x256-word SRAM pattern write/readback across all 3 private core banks
         (complementary 0/1 coverage at every bit + pairwise bank-distinguishing
         signatures written in both bank orders to detect bidirectional aliasing)
      3. Core 0, Core 1, Core 2 independent ALU + FIFO execution proof
      4. Hardware CRC-32 IEEE ("123456789" -> 0xCBF43926) proof on chip
      5. Cross-core Flag (F0/F1/F2) & virtual pin V0..V7 handoff proof
      6. Quad-SPI mode switch, burst read/write & genuine 1-bit SPI recovery check
         (when quad=True)
    """
    # Validate SRAM pattern set upfront so empty/invalid/non-complementary or
    # bank-colliding patterns can never silently claim full coverage.
    full_cov = _resolve_full_coverage(allow_partial_patterns, require_full_coverage)
    sram_patterns = _validate_sram_patterns(
        sram_patterns,
        pe.nbanks,
        pe.bank_words,
        require_full_coverage=full_cov,
    )

    stages = []

    s1 = _stage_1_id_and_regs(pe, expected_id)
    stages.append(s1)

    if s1["status"] != "PASS" and stop_on_id_fail:
        for num, name in (
            (2, "3x256 SRAM Pattern BIST"),
            (3, "3-Core ALU + FIFO Proof"),
            (4, "Hardware CRC-32 IEEE"),
            (5, "Cross-Core Flags & V0..V7"),
            (6, "Quad-SPI Mode & Burst"),
        ):
            stages.append({
                "stage": num,
                "name": name,
                "status": "SKIPPED",
                "detail": "skipped after Stage 1 ID/register failure",
                "metrics": {},
            })
    else:
        stages.append(
            _stage_2_sram_bist(
                pe,
                sram_patterns,
                bank_words=pe.bank_words,
                allow_partial_patterns=allow_partial_patterns,
                require_full_coverage=require_full_coverage,
            )
        )
        stages.append(_stage_3_alu_fifo(pe))
        stages.append(_stage_4_crc32(pe))
        stages.append(_stage_5_crosscore_handoff(pe))
        stages.append(
            _stage_6_quad_spi(
                pe,
                quad,
                quad_enable,
                quad_disable,
                expected_id,
                onebit_transport=onebit_transport,
                onebit_verify=onebit_verify,
            )
        )

    passed = sum(1 for s in stages if s["status"] == "PASS")
    failed = sum(1 for s in stages if s["status"] == "FAIL")
    skipped = sum(1 for s in stages if s["status"] == "SKIPPED")
    res = {
        "ok": failed == 0 and passed > 0,
        "passed": passed,
        "failed": failed,
        "skipped": skipped,
        "stages": stages,
    }
    res["report"] = format_report(res)
    return res


def load_preset(
    pe,
    name,
    clock_hz=48_000_000,
    clkdiv=None,
    message=b"Hello, Wirelingo!\r\n",
    payload=b"\x9f\x00\xa5\x5a",
    loopback=True,
    data=CRC32_CHECK_MSG,
    start=True,
):
    """Load and optionally execute a built-in Day-1 smoke protocol preset:

      - "blink"       : toggles uo[0] (P8) cleanly (default ~22.89 Hz square wave /
                        45.78 Hz toggle rate at 48 MHz with clkdiv=0xFFFF00, 16 ticks/toggle)
      - "uart_hello"  : 115200 8N1 UART TX on uo[0] (P8), queues `message`
      - "spi_ping"    : SPI Mode 0 master clocking `payload` in FIFO-safe chunks
                        (loopback=True uses V0/V1 with zero wiring; loopback=False uses uo0..uo2/ui0)
      - "crc32_check" : loads & configures HW CRC-32 IEEE on Core 0 and (if start=True)
                        computes and checks the digest of `data`
    """
    if name not in PRESET_NAMES:
        raise ValueError("unknown preset %r (choose from %r)" % (name, PRESET_NAMES))

    _reset_chip_state(pe, pe.ncores)

    if name == "blink":
        # Default 48 MHz / (65535 * 16) ~= 45.78 Hz toggle rate (~22.89 Hz full square wave)
        div = 0xFFFF00 if clkdiv is None else clkdiv
        pe.own_pins(0, [8])
        pe.load(0, list(_PRESET_BLINK_WORDS), base=0, clkdiv=div)
        if start:
            pe.start(1)
        return {
            "preset": "blink",
            "ok": True,
            "core": 0,
            "pin": "uo[0] (P8)",
            "clkdiv": div,
            "detail": "Core 0 toggling uo[0] (clkdiv=0x%06X)" % div,
        }

    if name == "uart_hello":
        msg = bytes(message)
        div = _clkdiv_for(clock_hz, 8 * 115200) if clkdiv is None else clkdiv
        pe.own_pins(0, [8])
        pe.write(A_POUT, 1 << 8)  # UART TX idles HIGH
        pe.load(
            0,
            list(_PRESET_UART_TX_WORDS),
            base=0,
            clkdiv=div,
            pinctrl0=0x01080108,
            pinctrl1=0x00001108,
            shiftctrl=0x1,
        )
        if start:
            pe.start(1)
            for b in msg:
                pe.push(0, b)
        return {
            "preset": "uart_hello",
            "ok": True,
            "core": 0,
            "pin": "uo[0] (P8)",
            "clkdiv": div,
            "bytes_queued": len(msg) if start else 0,
            "detail": "115200 8N1 UART TX queued %d bytes on uo[0]" % (len(msg) if start else 0),
        }

    if name == "spi_ping":
        tx = bytes(payload)
        div = (4 << 8) if clkdiv is None else clkdiv
        if loopback:
            pe.own_pins(0, [24, 25])
            pe.load(
                0,
                list(_PRESET_SPI_PING_LOOP_WORDS),
                base=0,
                clkdiv=div,
                pinctrl0=0x00000118,
                pinctrl1=0x00180119,
                shiftctrl=0x0,
            )
            pin_desc = "V0(MOSI=MISO), V1(SCK) internal loopback"
        else:
            pe.own_pins(0, [8, 9, 10])
            pe.write(A_POUT, 1 << 8)  # CS_n (uo0) idles HIGH
            pe.load(
                0,
                list(_PRESET_SPI_PING_EXT_WORDS),
                base=0,
                clkdiv=div,
                pinctrl0=0x0000010A,
                pinctrl1=0x00100109,
                shiftctrl=0x0,
            )
            pin_desc = "uo[0]=CS_n, uo[1]=SCK, uo[2]=MOSI, ui[0]=MISO"
        rx = bytearray()
        if start:
            pe.start(1)
            # Chunk <= FIFO depth (draining RX after each chunk) so large pings
            # (e.g. 32 bytes) never stall on RX FIFO full or overflow TX FIFO.
            chunk_size = max(1, min(getattr(pe, "depth", 8), 4))
            for off in range(0, len(tx), chunk_size):
                chunk = tx[off : off + chunk_size]
                for b in chunk:
                    pe.push(0, (b & 0xFF) << 24)
                want_len = off + len(chunk)
                for _ in range(2000):
                    for w in pe.pop_all(0):
                        rx.append(w & 0xFF)
                    if len(rx) >= want_len:
                        break
                if len(rx) < want_len:
                    break
            pe.stop(1)
        rx_bytes = bytes(rx)
        ok = (rx_bytes == tx) if (start and loopback) else (len(rx_bytes) == len(tx) if start else True)
        return {
            "preset": "spi_ping",
            "ok": ok,
            "core": 0,
            "loopback": loopback,
            "pins": pin_desc,
            "tx": tx,
            "rx": rx_bytes,
            "detail": (
                "SPI Mode 0 %s: tx=%s rx=%s (%s)"
                % ("loopback" if loopback else "external", tx.hex(), rx_bytes.hex(), "PASS" if ok else "MISMATCH")
            ),
        }

    # preset == "crc32_check"
    raw = bytes(data)
    expected = _crc32(raw)
    if start:
        got = run_hw_crc32(pe, raw, core=0)
        ok = got == expected
    else:
        _setup_hw_crc32(pe, raw, core=0)
        got = None
        ok = True
    return {
        "preset": "crc32_check",
        "ok": ok,
        "core": 0,
        "got": got,
        "expected": expected,
        "loaded": True,
        "detail": (
            "HW CRC-32(%d bytes) = 0x%08X (expected 0x%08X, %s)"
            % (len(raw), got, expected, "PASS" if ok else "MISMATCH")
            if start
            else "HW CRC-32 firmware & registers loaded on Core 0 (stopped, ready for start)"
        ),
    }
