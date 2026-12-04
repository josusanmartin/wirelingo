"""ARM ADIv5.2 Serial Wire Debug (SWD) protocol helpers, cycle-accurate Cortex-M
DAP target responder, and wire-level timing/turnaround/contention analyzer.

Used across all 4 verification layers (Python cycle model, frozen 50 MHz RTL,
ttihp27a functional GL, and authenticated ttihp27a-rel1 50 MHz slow-corner SDF)
driving the unmodified firmware/swd_probe.pasm engine on Wirelingo.
"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re

SWCLK = 2  # uio[2] (logical P2)
SWDIO = 3  # uio[3] (logical P3, pulled HIGH externally)

ACK_OK = 0b001
ACK_WAIT = 0b010
ACK_FAULT = 0b100
ACK_NO_TARGET = 0b111
VALID_NON_OK_ACKS = (ACK_WAIT, ACK_FAULT)

JTAG_TO_SWD = 0xE79E
DPIDR_CORTEX_M = 0x2BA01477   # ARM Cortex-M3/M4 SW-DP v1 DPIDR
AP_IDR_AHB_M4 = 0x24770011    # ARM Cortex-M4 AHB-AP IDR
AP_BASE_ROM = 0xE00FF003      # Cortex-M ROM Table base
AP_CSW_DEFAULT = 0x23000012   # 32-bit word transfer, auto-increment
AP_TAR_CPUID = 0xE000ED00     # Cortex-M System Control Block CPUID


def swd_parity(val: int) -> int:
    """ARM ADIv5.2 SWD parity bit: 1 iff val has an odd number of 1-bits
    (so total parity over {val, parity_bit} is even)."""
    return bin(val & 0xFFFFFFFF).count("1") & 1


def build_request(apndp: int, rnw: int, addr: int) -> int:
    """Build 8-bit SWD request byte (sent LSB-first on SWDIO):
      [0] Start=1, [1] APnDP, [2] RnW, [3] A[2], [4] A[3],
      [5] Parity(APnDP^RnW^A[2]^A[3]), [6] Stop=0, [7] Park=1
    """
    a2 = (addr >> 2) & 1
    a3 = (addr >> 3) & 1
    par = (apndp ^ rnw ^ a2 ^ a3) & 1
    return (
        1
        | ((apndp & 1) << 1)
        | ((rnw & 1) << 2)
        | (a2 << 3)
        | (a3 << 4)
        | (par << 5)
        | (0 << 6)
        | (1 << 7)
    )


class SwdDapTarget:
    """Cycle-accurate ARM Cortex-M SW-DP + AHB-AP responder.

    Samples SWDIO on SWCLK rising edges and updates its SWDIO driver right after
    each rising edge (matching ARM ADIv5.2 B4.1). Enforces the full JTAG-to-SWD
    switch sequence (>=50 ones -> 0xE79E -> >=50 ones -> idle 0) before enabling
    SWD packet decoding, implements pipelined AP reads through DP RDBUFF, and
    provides deterministic fault injection hooks for WAIT, FAULT, and parity errors.
    """

    def __init__(self, drive_cb):
        self._drive = drive_cb
        self.mode = "JTAG_LOCKED"   # JTAG_LOCKED -> RESET1 -> SWITCHED -> RESET2 -> SWD_ACTIVE
        self.state = "idle"
        self.ones = 0
        self.hist16 = 0
        self.bits: list[int] = []
        self.out: list[int | None] = []
        self.req: tuple[int, int, int] = (0, 0, 0)

        # Architectural DP / AP state
        self.dp_ctrl_stat = 0x00000000
        self.dp_select = 0x00000000
        self.dp_rdbuff = 0x00000000
        self.sticky_fault = False
        self.ap_regs: dict[tuple[int, int, int], int] = {
            (0, 0x0, 0x0): AP_CSW_DEFAULT,
            (0, 0x0, 0x4): AP_TAR_CPUID,
            (0, 0xF, 0x8): AP_BASE_ROM,
            (0, 0xF, 0xC): AP_IDR_AHB_M4,
        }

        # Deterministic error-injection controls
        self.inject_wait_count = 0
        self.inject_bad_parity_once = False
        self.inject_corrupt_ack_xor_once = 0

        # Observability log
        self.log: list[tuple] = []

    def _release(self) -> None:
        self._drive(None)

    def _update_switch_fsm(self, d: int) -> bool:
        """Track >=50-bit line resets and the 16-bit 0xE79E JTAG-to-SWD sequence."""
        self.hist16 = ((self.hist16 >> 1) | ((d & 1) << 15)) & 0xFFFF
        prev_ones = self.ones
        self.ones = (self.ones + 1) if d == 1 else 0

        if self.mode == "JTAG_LOCKED":
            if self.ones >= 50:
                self.mode = "RESET1"
                self.log.append(("fsm", "RESET1"))
            return True

        if self.mode == "RESET1":
            if self.hist16 == JTAG_TO_SWD:
                self.mode = "SWITCHED"
                self.ones = 0
                self.log.append(("fsm", "SWITCHED_0xE79E"))
            return True

        if self.mode == "SWITCHED":
            if self.ones >= 50:
                self.mode = "RESET2"
                self.log.append(("fsm", "RESET2"))
            return True

        if self.mode == "RESET2":
            if d == 0:
                self.mode = "SWD_ACTIVE"
                self.state = "idle"
                self.bits = []
                self.out = []
                self._release()
                self.log.append(("fsm", "SWD_ACTIVE"))
            return True

        # While SWD_ACTIVE: >=50 consecutive 1s performs an SWD Line Reset
        if self.ones >= 50 and prev_ones == 49:
            self.mode = "RESET2"
            self.state = "idle"
            self.bits = []
            self.out = []
            self._release()
            self.log.append(("fsm", "LINE_RESET"))
            return True

        return False

    def _read_reg(self, apndp: int, addr: int) -> int:
        if apndp == 0:
            if addr == 0x0:
                return DPIDR_CORTEX_M
            if addr == 0x4:
                return self.dp_ctrl_stat | (0x20 if self.sticky_fault else 0)
            if addr == 0x8:
                return self.dp_select
            if addr == 0xC:
                return self.dp_rdbuff
            return 0
        # AP read is pipelined: returns previous RDBUFF and fetches addressed AP register
        apsel = (self.dp_select >> 24) & 0xFF
        apbank = (self.dp_select >> 4) & 0xF
        prev = self.dp_rdbuff
        self.dp_rdbuff = self.ap_regs.get((apsel, apbank, addr), 0)
        return prev

    def _write_reg(self, apndp: int, addr: int, val: int) -> None:
        val &= 0xFFFFFFFF
        if apndp == 0:
            if addr == 0x0:  # ABORT
                if val & 0x1E:
                    self.sticky_fault = False
                self.log.append(("abort", hex(val)))
            elif addr == 0x4:  # CTRL/STAT
                # Acknowledge CSYSPWRUPREQ (bit 30 -> 31) and CDBGPWRUPREQ (bit 28 -> 29)
                ack_bits = 0
                if val & (1 << 30):
                    ack_bits |= 1 << 31
                if val & (1 << 28):
                    ack_bits |= 1 << 29
                self.dp_ctrl_stat = (val & 0x5FFFFFFF) | ack_bits
            elif addr == 0x8:  # SELECT
                self.dp_select = val
        else:
            apsel = (self.dp_select >> 24) & 0xFF
            apbank = (self.dp_select >> 4) & 0xF
            self.ap_regs[(apsel, apbank, addr)] = val

    def on_swclk_rise(self, d: int) -> None:
        """Advance target state machine on one rising edge of SWCLK."""
        d &= 1

        # If target owns SWDIO, shift next queued bit (or release) right after edge
        if self.out:
            nxt = self.out.pop(0)
            self._drive(nxt)
            if not self.out:
                if self.state in ("rdata", "ack_only"):
                    # Released right after parity (read) or ACK[2] (non-OK ACK):
                    # consume the mandatory 1-bit target->host turnaround clock
                    # before returning to idle so floating pull-up is not parsed as Start.
                    self.state = "trn_back"
            return

        if self.state == "trn_back":
            self._release()
            self.state = "idle"
            return

        if self._update_switch_fsm(d):
            return

        if self.state == "idle":
            if d == 1:
                self.state = "req"
                self.bits = [1]
        elif self.state == "req":
            self.bits.append(d)
            if len(self.bits) == 8:
                b = self.bits
                apndp, rnw = b[1], b[2]
                addr = (b[3] << 2) | (b[4] << 3)
                hdr_ok = ((b[1] ^ b[2] ^ b[3] ^ b[4]) == b[5]) and b[6] == 0 and b[7] == 1
                self.req = (apndp, rnw, addr)
                self.log.append(("req", apndp, rnw, hex(addr), hdr_ok))
                self.state = "trn" if hdr_ok else "idle"
        elif self.state == "trn":
            apndp, rnw, addr = self.req
            is_abort = (apndp == 0 and rnw == 0 and addr == 0x0)
            is_dpidr = (apndp == 0 and rnw == 1 and addr == 0x0)
            is_ctrlstat_read = (apndp == 0 and rnw == 1 and addr == 0x4)

            # Arm ADIv5.2 B4.2.3 / B4.2.4: ABORT writes, DPIDR reads, and
            # CTRL/STAT reads must never return WAIT or FAULT.
            is_exempt = is_abort or is_dpidr or is_ctrlstat_read
            if not is_exempt and self.inject_wait_count > 0:
                self.inject_wait_count -= 1
                ack = ACK_WAIT
            elif not is_exempt and self.sticky_fault:
                ack = ACK_FAULT
            else:
                ack = ACK_OK

            self.log.append(("ack", ack))
            wire_ack = ack
            if self.inject_corrupt_ack_xor_once and ack == ACK_OK:
                wire_ack = (ack ^ self.inject_corrupt_ack_xor_once) & 0x7
                self.log.append(("inject_corrupt_ack", ack, wire_ack))
                self.inject_corrupt_ack_xor_once = 0
            ack_bits = [(wire_ack >> i) & 1 for i in range(3)]
            self._drive(ack_bits[0])

            if ack != ACK_OK:
                # Non-OK ACK: target drives ACK[1], ACK[2], then releases SWDIO
                self.out = [ack_bits[1], ack_bits[2], None]
                self.state = "ack_only"
            elif rnw == 1:
                val = self._read_reg(apndp, addr)
                data_bits = [(val >> i) & 1 for i in range(32)]
                par = swd_parity(val)
                if self.inject_bad_parity_once:
                    par ^= 1
                    self.inject_bad_parity_once = False
                    self.log.append(("inject_bad_parity", hex(val)))
                # Target drives ACK[1..2], 32 data bits, parity, then releases SWDIO
                # right after the parity rising edge for the mandatory return turnaround.
                self.out = [ack_bits[1], ack_bits[2], *data_bits, par, None]
                self.state = "rdata"
            else:
                self.out = [ack_bits[1], ack_bits[2], None]
                self.state = "wtrn"
                self.bits = []
        elif self.state == "wtrn":
            # Host turnaround cycle before WDATA
            self.state = "wdata"
        elif self.state == "wdata":
            self.bits.append(d)
            if len(self.bits) == 33:
                val = sum(bit << i for i, bit in enumerate(self.bits[:32]))
                par_ok = swd_parity(val) == self.bits[32]
                apndp, _, addr = self.req
                self.log.append(("write", apndp, hex(addr), hex(val), par_ok))
                if par_ok:
                    self._write_reg(apndp, addr, val)
                else:
                    self.sticky_fault = True
                self.state = "idle"


class SwdWireMonitor:
    """Measures SWCLK frequency, SWDIO write setup/hold margins, transition-level
    bus contention, and independent wire-level ADIv5.2 turnaround compliance."""

    def __init__(
        self,
        *,
        t_clk_rise_ps: int | None = None,
        clk_ps: int = 20_000,
        ownership_scope: str = "all_transitions",
    ):
        self.prev_clk = 0
        self.prev_dio_out = 1
        self.prev_chip_oe = 0
        self.last_dio_change_ps = 0
        self.last_rise_ps: int | None = None
        self.last_fall_ps: int | None = None
        self.swclk_rises = 0
        self.highs_ns: list[float] = []
        self.lows_ns: list[float] = []
        self.periods_ns: list[float] = []
        self.write_setup_min_ns = float("inf")
        self.write_hold_min_ns = float("inf")

        # Transition-level contention tracking (checked on EVERY observe() call,
        # not only on SWCLK rising edges!)
        self._in_contention = False
        self._contention_start_ps = 0
        self._last_t_ps = 0
        self.contention_events = 0
        self.contention_duration_ps = 0
        self.ownership_scope = ownership_scope
        self.monitored_transitions = 0

        # Independent wire-level turnaround compliance monitor
        self._host_bits: list[int] = []
        self._released_phase: dict | None = None
        self.read_return_trns: list[int] = []
        self.non_ok_return_trns: list[tuple[int, int]] = []
        self.wait_fault_return_trns: list[tuple[int, int]] = []
        self.invalid_ack_released_clks: list[tuple[int, int]] = []
        self.write_trns: list[int] = []
        self.return_trn_violations = 0
        self.invalid_ack_trn_violations = 0
        self.write_trn_violations = 0
        self.trn_ext_oe_violations = 0

        # Clock-to-pin delay measurement for SDF verification
        self._t_clk_rise_ps = t_clk_rise_ps
        self._clk_ps = clk_ps
        self._clk_to_pin_offsets_ps: list[int] = []

    def _close_released_phase(self) -> None:
        p = self._released_phase
        if p is None:
            return
        self._released_phase = None
        clks = p["clks"]
        ack_bits = p["ack_bits"]
        if len(ack_bits) < 3:
            self.return_trn_violations += 1
            return
        ack = ack_bits[0] | (ack_bits[1] << 1) | (ack_bits[2] << 2)
        if ack in VALID_NON_OK_ACKS:
            # Arm ADIv5.2 Table B4-6: valid WAIT/FAULT -> >= 1 released return turnaround clock
            ret_trn = clks - 4
            self.non_ok_return_trns.append((ack, ret_trn))
            self.wait_fault_return_trns.append((ack, ret_trn))
            if ret_trn < 1:
                self.return_trn_violations += 1
        elif ack != ACK_OK:
            # Arm ADIv5.2 Table B4-6: invalid/no-ACK -> >= 34 released clocks
            # (32 possible data + 1 possible parity + 1 return turnaround)
            rel_clks = clks - 4
            self.non_ok_return_trns.append((ack, rel_clks))
            self.invalid_ack_released_clks.append((ack, rel_clks))
            if rel_clks < 34:
                self.invalid_ack_trn_violations += 1
                self.return_trn_violations += 1
        elif p["rnw"] == 1:
            ret_trn = clks - 37  # 1 H2T trn + 3 ACK + 32 RDATA + 1 parity
            self.read_return_trns.append(ret_trn)
            if ret_trn < 1:
                self.return_trn_violations += 1
        else:
            w_trn = clks - 4  # 1 H2T trn + 3 ACK
            self.write_trns.append(w_trn)
            if w_trn < 1:
                self.write_trn_violations += 1

    def observe(
        self,
        t_ps: int,
        swclk: int,
        swdio_out: int,
        chip_oe: int,
        ext_oe: int,
        swdio_bus: int | None = None,
    ) -> None:
        self.monitored_transitions += 1
        self._last_t_ps = t_ps

        # Transition-level bus contention check (both host OE and effective target OE)
        now_contending = bool(chip_oe and ext_oe)
        if now_contending and not self._in_contention:
            self.contention_events += 1
            self._contention_start_ps = t_ps
        elif not now_contending and self._in_contention:
            self.contention_duration_ps += max(0, t_ps - self._contention_start_ps)
        self._in_contention = now_contending

        # Detect host releasing / reacquiring SWDIO for turnaround tracking
        if self.prev_chip_oe == 1 and chip_oe == 0:
            if len(self._host_bits) >= 8:
                b = self._host_bits[-8:]
                hdr_ok = (
                    b[0] == 1
                    and b[6] == 0
                    and b[7] == 1
                    and ((b[1] ^ b[2] ^ b[3] ^ b[4]) == b[5])
                )
                if hdr_ok:
                    self._released_phase = {
                        "apndp": b[1],
                        "rnw": b[2],
                        "addr": (b[3] << 2) | (b[4] << 3),
                        "clks": 0,
                        "ack_bits": [],
                    }
        elif self.prev_chip_oe == 0 and chip_oe == 1:
            if self._released_phase is not None:
                self._close_released_phase()

        if chip_oe and swdio_out != self.prev_dio_out:
            if self.last_rise_ps is not None:
                hold_ns = (t_ps - self.last_rise_ps) / 1000.0
                if hold_ns < 400.0:  # ignore idle gaps between transactions
                    self.write_hold_min_ns = min(self.write_hold_min_ns, hold_ns)
            self.last_dio_change_ps = t_ps
            self.prev_dio_out = swdio_out

        if self.prev_clk == 0 and swclk == 1:
            self.swclk_rises += 1
            if self._t_clk_rise_ps is not None:
                self._clk_to_pin_offsets_ps.append((t_ps - self._t_clk_rise_ps) % self._clk_ps)
            if chip_oe:
                self._host_bits.append(swdio_out & 1)
                if len(self._host_bits) > 16:
                    self._host_bits = self._host_bits[-16:]
                setup_ns = (t_ps - self.last_dio_change_ps) / 1000.0
                if setup_ns > 0:
                    self.write_setup_min_ns = min(self.write_setup_min_ns, setup_ns)
            elif self._released_phase is not None:
                p = self._released_phase
                p["clks"] += 1
                c = p["clks"]
                bus_bit = (swdio_out if swdio_bus is None else swdio_bus) & 1
                if c == 1:
                    # Host->target turnaround edge: target must not yet be driving
                    if ext_oe != 0:
                        self.trn_ext_oe_violations += 1
                elif 2 <= c <= 4:
                    p["ack_bits"].append(bus_bit)
                else:
                    ack = p["ack_bits"][0] | (p["ack_bits"][1] << 1) | (p["ack_bits"][2] << 2)
                    if (
                        ack in VALID_NON_OK_ACKS
                        or (ack == ACK_OK and p["rnw"] == 0)
                        or (ack == ACK_OK and p["rnw"] == 1 and c >= 38)
                        or (ack not in (ACK_OK, ACK_WAIT, ACK_FAULT) and c >= 38)
                    ):
                        # Return/write turnaround edge (or post-data-phase edge on invalid ACK):
                        # target must have released SWDIO.
                        if ext_oe != 0:
                            self.trn_ext_oe_violations += 1
            if self.last_rise_ps is not None:
                dt_ns = (t_ps - self.last_rise_ps) / 1000.0
                if dt_ns < 400.0:  # intra-burst SWCLK period (exclude inter-transaction host gaps)
                    self.periods_ns.append(dt_ns)
            if self.last_fall_ps is not None:
                low_ns = (t_ps - self.last_fall_ps) / 1000.0
                if low_ns < 250.0:
                    self.lows_ns.append(low_ns)
            self.last_rise_ps = t_ps
        elif self.prev_clk == 1 and swclk == 0:
            if self._t_clk_rise_ps is not None:
                self._clk_to_pin_offsets_ps.append((t_ps - self._t_clk_rise_ps) % self._clk_ps)
            if self.last_rise_ps is not None:
                high_ns = (t_ps - self.last_rise_ps) / 1000.0
                if high_ns < 250.0:
                    self.highs_ns.append(high_ns)
            self.last_fall_ps = t_ps

        self.prev_clk = swclk
        self.prev_chip_oe = chip_oe

    def sdf_delay_stats(self) -> tuple[bool, list[int]]:
        if not self._clk_to_pin_offsets_ps:
            return False, [0, 0]
        return (
            any(o != 0 for o in self._clk_to_pin_offsets_ps),
            [min(self._clk_to_pin_offsets_ps), max(self._clk_to_pin_offsets_ps)],
        )

    def summary(self) -> dict:
        if self._released_phase is not None:
            self._close_released_phase()
        cont_dur = self.contention_duration_ps
        if self._in_contention:
            cont_dur += max(0, self._last_t_ps - self._contention_start_ps)
        avg_period = sum(self.periods_ns) / len(self.periods_ns) if self.periods_ns else 0.0
        all_return_trns = (
            list(self.read_return_trns)
            + [n for _, n in self.wait_fault_return_trns]
            + [n - 33 for _, n in self.invalid_ack_released_clks]
        )
        return {
            "swclk_rising_edges": self.swclk_rises,
            "swclk_freq_mhz": round(1000.0 / avg_period, 4) if avg_period else 0.0,
            "swclk_period_min_ns": round(min(self.periods_ns), 3) if self.periods_ns else 0.0,
            "swclk_period_max_ns": round(max(self.periods_ns), 3) if self.periods_ns else 0.0,
            "swclk_high_min_ns": round(min(self.highs_ns), 3) if self.highs_ns else 0.0,
            "swclk_low_min_ns": round(min(self.lows_ns), 3) if self.lows_ns else 0.0,
            "swdio_write_setup_min_ns": round(self.write_setup_min_ns, 3),
            "swdio_write_hold_min_ns": round(self.write_hold_min_ns, 3),
            "bus_contention_events": self.contention_events,
            "bus_contention_duration_ps": cont_dur,
            "ownership_monitor_scope": self.ownership_scope,
            "read_ok_transactions": len(self.read_return_trns),
            "write_ok_transactions": len(self.write_trns),
            "wait_fault_ack_transactions": len(self.wait_fault_return_trns),
            "invalid_ack_transactions": len(self.invalid_ack_released_clks),
            "non_ok_ack_transactions": len(self.non_ok_return_trns),
            "return_trn_clocks_min": min(all_return_trns) if all_return_trns else 0,
            "invalid_ack_released_clks_min": (
                min(n for _, n in self.invalid_ack_released_clks)
                if self.invalid_ack_released_clks
                else 0
            ),
            "write_trn_clocks_min": min(self.write_trns) if self.write_trns else 0,
            "return_trn_violations": self.return_trn_violations,
            "invalid_ack_trn_violations": self.invalid_ack_trn_violations,
            "write_trn_violations": self.write_trn_violations,
            "trn_ext_oe_violations": self.trn_ext_oe_violations,
        }


def collect_pdk_provenance(
    repo_root: Path,
    pdk_root: str | Path | None,
    raw_nl: str | Path | None = None,
    raw_sdf: str | Path | None = None,
) -> dict:
    """Authenticate the 5 official IHP PDK models against docs/judge/pdk-models.json
    and compute raw netlist / date-zeroed SDF SHA-256 digests with zero local paths."""
    prov: dict = {}
    if pdk_root:
        manifest_path = repo_root / "docs" / "judge" / "pdk-models.json"
        manifest = json.loads(manifest_path.read_text())
        pdk_dir = Path(pdk_root)
        digests: dict[str, str] = {}
        for rel_path, expected_sha in manifest["sha256"].items():
            model_file = pdk_dir / rel_path
            if not model_file.is_file():
                raise FileNotFoundError(f"Missing PDK model: {rel_path}")
            actual_sha = hashlib.sha256(model_file.read_bytes()).hexdigest()
            if actual_sha != expected_sha:
                raise ValueError(
                    f"PDK model digest mismatch for {rel_path}: "
                    f"got {actual_sha}, expected {expected_sha} "
                    f"(official revision {manifest['pdk_revision']})"
                )
            digests[rel_path] = actual_sha
        prov["pdk_revision"] = manifest["pdk_revision"]
        prov["pdk_models_sha256"] = digests
    if raw_nl:
        prov["netlist_sha256"] = hashlib.sha256(Path(raw_nl).read_bytes()).hexdigest()
    if raw_sdf:
        raw_bytes = Path(raw_sdf).read_bytes()
        normalized, dates = re.subn(rb'(?m)^ \(DATE "[^"\r\n]*"\)$', b' (DATE "")', raw_bytes)
        if dates != 1:
            raise ValueError(f"Expected 1 OpenSTA DATE record in SDF, found {dates}")
        prov["sdf_date_zeroed_sha256"] = hashlib.sha256(normalized).hexdigest()
    return prov
