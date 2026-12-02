#!/usr/bin/env python3
"""Mutation check: each mutant is a one-line bug in the model, the RTL, a
firmware program or the assembler, paired with the test that must catch it.
Each runs in a scratch copy of the tracked files; the working tree is never
touched. Exit status 1 if any mutant survives.

    python3 test/mutants.py [name or pattern ...]      # from the repo root (needs the test env)
    python3 test/mutants.py 'eth-*'                    # the 10BASE-T stack
    python3 test/mutants.py 'hw-*'                     # the hardware-day launcher and fabric guard
    python3 test/mutants.py 'fab-*'                    # eth_tap's FPGA backend (fabric_eth.py)
    python3 test/mutants.py 'reply-*'                  # match, then answer (eth10_reply)
    python3 test/mutants.py 'flow-sta-*'               # the fresh-STA receipt (48 MHz release path)
    python3 test/mutants.py 'flow-gate-*' 'flow-checks-*' 'flow-ship-*'   # 092's release gates
    python3 test/mutants.py 'rtl-line-*' 'rtl-hostport-*'   # the line unit and the host port, 3 cores
"""
import fnmatch
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[1]

LOCKSTEP = ("cd test && LOCKSTEP_SEEDS=40 LOCKSTEP_CYCLES=1000 PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 "
            "make TB=chip COCOTB_RESULTS_FILE=m.xml > m.log 2>&1; "
            "python3 check_results.py m.xml $(grep -c '^@cocotb.test()' test_lockstep.py)")


def lockstep3(test, module=None):
    """One lockstep test on the 8x4 package's build (3 cores, 3 SRAM banks, 8-deep FIFOs);
    `module`: a lockstep module other than test_lockstep."""
    module = f" COCOTB_TEST_MODULES={module}" if module else ""
    return (f"cd test && PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 make TB=chip TESTCASE={test}{module} "
            "COCOTB_RESULTS_FILE=m.xml > m.log 2>&1")


V03 = lockstep3("test_v03_corners")              # the v0.3 additions, every corner of the table read
V03_MODEL = "test/model/test_v03_isa.py"
CRC_RETIME = lockstep3("test_crc_retime")    # every corner of the retimed CRC step, 3 cores


def top(test, module=None):
    """Killed only if this test itself fails (TESTCASE reports the rest as skipped).
    `module`: a top-level module other than test.py; test/Makefile builds it at 3 cores too."""
    module = f" COCOTB_TEST_MODULES={module}" if module else ""
    return f"cd test && make TESTCASE={test}{module} COCOTB_RESULTS_FILE=m.xml > m.log 2>&1"


# The line unit (src/pe_line.sv) on the 8x4 package's build: the random lockstep (40 seeds x
# 1000 cycles, its line goals required), a jittered 10BASE-T frame in lockstep, the directed
# lockstep tests of test_line_lockstep.py (transmit endings, a push as the queue empties,
# IN LINE takes), and full-speed USB and 10BASE-T through the pins
LINE_RANDOM = lockstep3("test_random_lockstep")
LINE_JITTER = lockstep3("test_line_rx_jitter")
LINE_ENDINGS = lockstep3("test_line_tx_endings", "test_line_lockstep")
LINE_PUSH = lockstep3("test_line_tx_push_as_the_queue_empties", "test_line_lockstep")
LINE_TAKES = lockstep3("test_line_rx_takes", "test_line_lockstep")
USB_FS = top("test_usb_fs_device")
ETH_RX = top("test_eth10_rx_jitter")
# The host port (src/pe_hostport.sv) through the pins
HOST_ID = top("test_id")
HOST_FAST = top("test_host_port_fast")
HOST_EDGES = "test_hostport_edges"


def pytest(spec):
    return f"PYTHONPATH=tools python -m pytest -q -x -p no:cacheprovider --junitxml=m.xml {spec} > m.log 2>&1"


def ETH(selection):
    return pytest(f'test/model/test_eth_stack.py -k "{selection}"')

HW_TESTS = pytest("test/model/test_hw_day.py test/model/test_fabric_guard.py")
FAB = pytest("test/model/test_fabric_ping.py test/model/test_fabric_guard.py")
PRIVACY_SCAN = pytest("test/model/test_private_hosts.py -k no_tailnet")
HOME_SCAN = pytest("test/model/test_home_paths.py -k no_home")
HOME_SELF = pytest("test/model/test_home_paths.py -k 'planted or allowlist'")


def REPLY(selection):
    return pytest(f'test/model/test_eth10_reply.py -k "{selection}"')


REPLY50 = REPLY("match_then_reply_timing and 50000000.0")

FSDATA = "test/model/test_usb_fs_data.py -k"   # full-speed data over endpoint 0

SLOW48 = pytest("test/model/test_flow_slow48.py")   # the 48 MHz release path's fresh-STA receipt
SLOW48_VERIFY = pytest('test/model/test_flow_slow48.py -k "after_the_sta_receipt or forged_receipt"')
GATES = pytest("test/model/test_release_gates.py")   # 092: clock/reset checks, SRAM power, shipping build

# name: (file, original text, mutated text, test command)
MUTANTS = {
    "model-alu-borrow": ("tools/pe/sim.py", "c = int(a < s)", "c = int(a <= s)", LOCKSTEP),
    "model-wait-not-sticky": ("tools/pe/sim.py", "self.wevent = int(e.edge_done)", "self.wevent = int(e.ev)", LOCKSTEP),
    "model-join-early-full": ("tools/pe/sim.py", "if core.txf and len(core.rxf) < self.fifo_depth:",
                              "if core.txf and len(core.rxf) < self.fifo_depth - 1:", LOCKSTEP),
    "rtl-wait-not-sticky": ("src/pe_core.sv", "wire        edge_done = wevent || (wkind == W_DIFF ? wdiff : (trans && qual));",
                            "wire        edge_done = (wkind == W_DIFF ? wdiff : (trans && qual));", LOCKSTEP),
    "rtl-join-ignores-full": ("src/pe_fifos.sv", "wire xfer      = fjoin && !txf_empty && !rxf_full;",
                              "wire xfer      = fjoin && !txf_empty;", LOCKSTEP),
    "rtl-pop-without-snapshot": ("src/pe_core.sv", "bus_commit && res_n != 2'd0 && res_v[0];", "bus_commit && res_n != 2'd0;",
                                 top("test_fifo_read_race")),
    "fw-usb-no-token-filter": ("firmware/usb_ls_rx.pasm",
                               "    jmp !z, eop_skip               ; another address or endpoint, or a bad CRC5",
                               "    nop", pytest("test/model/test_usb_model.py -k tokens_for_others")),
    "fw-i2c-data-wait-no-timeout": ("firmware/i2c_master.pasm",
                                    "    wait 1 pin SCL timeout r3     ; clock stretching",
                                    "    wait 1 pin SCL                ; clock stretching",
                                    pytest("test/model/test_i2c_timeout.py")),
    # The I2C presets' timing (docs/guide.md#i2c-controller-presets-at-48-mhz):
    # a READ's high phases timed from the release instead of the read-back, a
    # repeated START a tick short, and a STOP clock's SDA setup a tick short.
    "fw-i2c-rbit-high-from-release": ("firmware/i2c_master.pasm",
                                      "    pin SCL, hi                   ; high: pin, wait, jmp, in  @point scl_hi\n"
                                      "    wait 1 pin SCL timeout r3     ; @point scl_wait\n"
                                      "    jmp t, stretch_timeout   [HIGH_EXTRA]\n"
                                      "    in pins, 1                    ; sample at the end of the high phase",
                                      "    pin SCL, hi [HIGH_EXTRA]\n    wait 1 pin SCL timeout r3\n"
                                      "    jmp t, stretch_timeout\n    in pins, 1",
                                      pytest("test/model/test_i2c_presets.py -k stretched")),
    "fw-i2c-ack-clock-high-from-release": ("firmware/i2c_master.pasm",
                                           "ack_clk:\n    ldi r3, TMO\n"
                                           "    pin SCL, hi                   ; @point scl_hi\n"
                                           "    wait 1 pin SCL timeout r3     ; @point scl_wait\n"
                                           "    jmp t, stretch_timeout   [HIGH_EXTRA]\n",
                                           "ack_clk:\n    ldi r3, TMO\n    pin SCL, hi [HIGH_EXTRA]\n"
                                           "    wait 1 pin SCL timeout r3\n    jmp t, stretch_timeout\n",
                                           pytest("test/model/test_i2c_presets.py -k stretched")),
    "fw-i2c-repeated-start-setup-short": ("firmware/i2c_master.pasm",
                                          "    jmp t, stretch_timeout   [HIGH_EXTRA + 1]\n"
                                          "    jmp !pin SDA, start_fault",
                                          "    jmp t, stretch_timeout   [HIGH_EXTRA]\n    jmp !pin SDA, start_fault",
                                          pytest("test/model/test_i2c_presets.py -k ideal_edges")),
    "fw-i2c-stop-sda-setup-short": ("firmware/i2c_master.pasm",
                                    "do_stop:\n    pin SDA, lo              [1]", "do_stop:\n    pin SDA, lo",
                                    pytest("test/model/test_i2c_presets.py -k ideal_edges")),
    "fw-can-no-stuff-check": ("firmware/can_rx.pasm", "    jmp z, stuff_error                ; S+5   six identical bits",
                              "    nop                               ; S+5", pytest("test/model/test_can.py -k stuff")),
    "fw-eth10-short-tp-idl": ("firmware/eth10_tx.pasm", "    nop                       side 1 [9]",
                              "    nop                       side 1 [5]", pytest("test/model/test_eth10.py -k min_frame")),
    "asm-clkdiv-no-carry": ("tools/pe/isa.py", "    if f == 256:", "    if f == 257:", pytest("test/model/test_asm.py")),
    "rtl-config-in-base-field": ("src/pe_core.sv", "bus_wdata[12], bus_wdata[13], bus_wdata[20:16]}",
                                 "bus_wdata[12], bus_wdata[13], bus_wdata[21:17]}", LOCKSTEP),
    "rtl-line-no-falling-edge-sample": ("src/pe_chip.sv", "assign line_rx_mid = rx_is_pad ? (rx_byp ? rx_hq : rx_h2) : pins_in[line_rxp];",
                                        "assign line_rx_mid = pins_in[line_rxp];", top("test_eth10_rx_jitter")),
    "rtl-sync-bypass-ignored": ("src/pe_chip.sv", "wire [12:0] pad_in = (sync2 & ~sync_byp) | (sync1 & sync_byp);",
                                "wire [12:0] pad_in = sync2;", top("test_spi_master_fast")),
    "rtl-line-mid-ignores-bypass": ("src/pe_chip.sv", "(rx_byp ? rx_hq : rx_h2)", "rx_h2", LOCKSTEP),
    "model-sync-bypass-ignored": ("tools/pe/sim.py", "return (self.sync2 & ~self.sync_bypass) | (self.sync1 & self.sync_bypass)",
                                  "return self.sync2", pytest("test/model/test_spi_fast.py")),
    "model-line-fast-loop": ("tools/pe/line.py", "g = min(5, 1 + self.n // 6)", "g = 1",
                             pytest("test/model/test_eth10.py -k external")),
    "rtl-line-no-tx-stuff": ("src/pe_line.sv", "        if (k != 3'd0 && n_trun == k) begin                      // stuff bit",
                             "        if (1'b0) begin                                          // stuff bit", LINE_ENDINGS),
    "model-line-manchester-window": ("tools/pe/line.py", "-(48 * p12 if wide else 32 * p12)",
                                     "-(48 * p12 if wide else 44 * p12)", pytest("test/model/test_eth10.py -k external")),
    "rtl-line-nrzi-full-count": ("src/pe_line.sv", "wire [15:0] r_load = {1'b0, p[15:1]} - (edge1 ? 16'd2 : 16'd1);",
                                 "wire [15:0] r_load = {1'b0, p[15:1]} - 16'd1;", USB_FS),
    "model-line-nrzi-full-count": ("tools/pe/line.py", "        return int(h != self.rprev)", "        return 0",
                                   pytest("test/model/test_usb_fs.py -k duty_cycle")),
    "rtl-wait-diff-not-sticky": ("src/pe_core.sv", "default: wbase = in_wait ? edge_done : wdiff;", "default: wbase = wdiff;",
                                 LOCKSTEP),
    "rtl-wait-diff-ignores-mask": ("src/pe_core.sv", "wire        wdiff = |((pins_rot[7:0] ^ wref[7:0]) & x[7:0]);",
                                   "wire        wdiff = |(pins_rot[7:0] ^ wref[7:0]);", LOCKSTEP),
    "model-wait-diff-not-sticky": ("tools/pe/sim.py", "done = e.diff if first else e.edge_done", "done = e.diff",
                                   pytest("test/model/test_wait_diff.py")),
    "fw-la-no-gap-check": ("firmware/la_capture.pasm", "    jmp rxf, full               ; W+4",
                           "    nop                         ; W+4",
                           pytest("test/model/test_reverse_engineering.py -k gap")),
    "rtl-call-link-ignores-wrap": ("src/pe_core.sv", "    lr_nv = pc_seq;", "    lr_nv = pc + 10'd1;", LOCKSTEP),
    "rtl-call-no-link": ("src/pe_core.sv", "lr_we = op == OP_CALL && cond_ok;", "lr_we = 1'b0;", LOCKSTEP),
    "model-call-links-untaken": ("tools/pe/sim.py", "        if self._op_jmp(e):", "        if self._op_jmp(e) or True:",
                                 pytest("test/model/test_call.py")),
    "fw-i2c-device-no-rstart": ("firmware/i2c_device.pasm",
                                "    jmp pin SCL, start                 ; SDA fell while SCL high: repeated START",
                                "    jmp pin SCL, idle", pytest("test/model/test_reverse_engineering.py -k impersonate")),
    "fw-i2c-device-no-midbyte-stop": ("firmware/i2c_device.pasm",
                                      "    jmp pin SCL, rx_stop               ; SDA rose while SCL high: STOP",
                                      "    jmp pin SCL, rx_done",
                                      pytest("test/model/test_reverse_engineering.py -k mid_byte_stop")),
    "rtl-wait-diff-ref-r0": ("src/pe_core.sv", "wire [15:0] wref = rsel(x[15:14], r0, r1, r2, r3);",
                             "wire [15:0] wref = r0;", LOCKSTEP),
    "rtl-mov-lr-ignored": ("src/pe_core.sv", "          L_LR: begin\n            lr_we = 1'b1;",
                           "          L_LR: begin\n            lr_we = 1'b0;", LOCKSTEP),
    "asm-call-not-relocated": ("tools/pe/asm.py", "op in (isa.OP_JMP, isa.OP_CALL)", "op == isa.OP_JMP",
                               pytest("test/model/test_asm.py")),
    "driver-call-target-unchecked": ("tools/micropython/protoemu.py", "if w >> 27 in (0, 13) and", "if w >> 27 == 0 and",
                                     pytest("test/model/test_host_validation.py")),
    "fw-usb-record-no-marker": ("firmware/usb_ls_rx.pasm", "    ldi r1, 0x81                   ; trailer status: good",
                                "    ldi r1, 0x01                   ; trailer status: good",
                                pytest("test/model/test_usb_model.py -k rx_packets")),
    "fw-mdio-master-no-release": ("firmware/mdio_master.pasm",
                                  "    pin MDIO, hiz           side 0 [H-1]  ; turnaround: ours ends here",
                                  "    nop                     side 0 [H-1]  ; turnaround: ours ends here",
                                  pytest("test/model/test_mdio.py -k master_turnaround")),
    "fw-mdio-master-short-preamble": ("firmware/mdio_master.pasm", "ldi r0, PRE-2", "ldi r0, PRE-3",
                                      pytest("test/model/test_mdio.py -k exact_waveform")),
    "fw-mdio-master-write-no-release": ("firmware/mdio_master.pasm",
                                        "    pin MDIO, hiz           side 0 [H-1]  ; @point f\n",
                                        "    nop                     side 0 [H-1]  ; @point f\n",
                                        pytest("test/model/test_mdio.py -k master_turnaround")),
    "fw-mdio-master-late-sample": ("firmware/mdio_master.pasm",
                                   "    in pins, 1              side 1 [H-1]  ; @point r @point ta2",
                                   "    nop                     side 1\n    in pins, 1              side 1 [H-2]",
                                   pytest("test/model/test_mdio.py -k master_phy_clock_to_output")),
    "fw-mdio-master-no-idle": ("firmware/mdio_master.pasm",
                               "    nop                     side 1 [H-1]  ; one idle clock   @point r\n    ldi r0, 4",
                               "    ldi r0, 4", pytest("test/model/test_mdio.py -k exact_waveform")),
    "fw-mdio-master-misses-ta2": ("firmware/mdio_master.pasm", "    ldi r0, 16              side 0\n",
                                  "    ldi r0, 15              side 0\n", pytest("test/model/test_mdio.py -k exact_waveform")),
    "fw-mdio-phy-31-ones": ("firmware/mdio_phy.pasm", "    ldi r0, 31\n", "    ldi r0, 30\n",
                            pytest("test/model/test_mdio.py -k preamble_needs_32")),
    "fw-mdio-phy-zero-no-restart": ("firmware/mdio_phy.pasm", "    jmp !pin MDIO, h0 ", "    nop ;",
                                    pytest("test/model/test_mdio.py -k zero_in_preamble")),
    "fw-mdio-phy-any-address": ("firmware/mdio_phy.pasm", "    shr r1, 5                         ; ST1 OP1 OP0 PHYAD",
                                "    shr r1, 5\n    and r1, 0xE0\n    or r1, PHYAD",
                                pytest("test/model/test_mdio.py -k other_address")),
    "fw-mdio-phy-no-release": ("firmware/mdio_phy.pasm", "    pin MDIO, hiz                     ; @point drv", "    nop",
                               pytest("test/model/test_mdio.py -k phy_turnaround")),
    "fw-mdio-phy-early-ta": ("firmware/mdio_phy.pasm", "    wait rise MDC                     ; TA1: the STA",
                             "    pin MDIO, lo\n    wait rise MDC                     ; TA1: the STA",
                             pytest("test/model/test_mdio.py -k phy_turnaround")),
    "fw-mdio-phy-no-ta-check": ("firmware/mdio_phy.pasm", "    cmp r0, 1                         ; TA = 1, 0", "    cmp r0, r0",
                                pytest("test/model/test_mdio.py -k bad_turnaround")),
    "fw-mdio-phy-bmcr-no-self-clear": ("firmware/mdio_phy.pasm", "ldi r1, 0x7DFF", "ldi r1, 0xFFFF",
                                       pytest("test/model/test_mdio.py -k write_control")),
    "fw-mdio-phy-write-wrong-reg": ("firmware/mdio_phy.pasm", "    cmp r1, 4\n", "    cmp r1, 1\n",
                                  pytest("test/model/test_mdio.py -k read_only_writes")),
    "fw-mdio-phy-table-swap": ("firmware/mdio_phy.pasm", "    ldi r1, V5\n", "    ldi r1, V6\n",
                               pytest("test/model/test_mdio.py -k every_register")),
    "fw-mdio-phy-record-blocks": ("firmware/mdio_phy.pasm", "    push noblock\n", "    push block\n",
                                  pytest("test/model/test_mdio.py -k fifo_full")),
    "qsfp-no-page-rollover": ("tools/pe/qsfpdev.py", "return (a & 0x80) | ((a + 1) & 0x7F)", "return (a + 1) & 0xFF",
                              pytest("test/model/test_qsfpdev.py -k rolls")),
    "qsfp-accepts-any-page": ("tools/pe/qsfpdev.py", "self.lower[a] = b if b in PAGES else 0", "self.lower[a] = b if b in self.upper else self.page",
                              pytest("test/model/test_qsfpdev.py -k unsupported")),
    "qsfp-no-write-abort": ("tools/pe/qsfpdev.py", "self.pending = []            # a repeated START", "pass  # a repeated START",
                            pytest("test/model/test_qsfpdev.py -k repeated_start")),
    "qsfp-tears-a-read": ("tools/pe/qsfpdev.py", "v = self.view[self.ptr]", "v = self.image()[self.ptr]",
                          pytest("test/model/test_qsfpdev.py -k coherent")),
    "qsfp-temperature-scale": ("tools/pe/qsfpdev.py", "raw = round(celsius * 256)", "raw = round(celsius * 128)",
                               pytest("test/model/test_qsfpdev.py -k temperature_format")),
    "qsfp-vendor-offset": ("tools/pe/qsfpdev.py", "put(148, _ascii(vendor, 16))", "put(149, _ascii(vendor, 16))",
                           pytest("test/model/test_qsfpdev.py -k vendor_fields")),
    "qsfp-check-code": ("tools/pe/qsfpdev.py", "u[191 - 128] = check_code(u[:63])", "u[191 - 128] = check_code(u[1:63])",
                        pytest("test/model/test_qsfpdev.py -k check_codes")),
    "pmbus-mantissa-unsigned": ("tools/pe/pmbus.py", "y = y - 2048 if y & 0x400 else y", "y = y",
                                pytest("test/model/test_pmbus.py -k boundaries")),
    "pmbus-exponent-unsigned": ("tools/pe/pmbus.py", "    n = n - 32 if n & 0x10 else n\n    y =", "    y =",
                                pytest("test/model/test_pmbus.py -k boundaries")),
    "pmbus-returns-bad-pec": ("tools/pe/pmbus.py",
                              '    if record["result"] == "pec_bad":\n        raise BadPec(record)\n    if record["result"] != "pec_ok":',
                              '    if record["result"] not in ("pec_ok", "pec_bad"):',
                              pytest("test/model/test_pmbus.py -k every_single_bit")),
    "pmbus-byte-order": ("tools/pe/pmbus.py", "return high << 8 | low", "return low << 8 | high",
                         pytest("test/model/test_pmbus.py -k through_the_firmware")),
    "fw-smbus-pec-not-checked": ("firmware/smbus_host.pasm", "    ldi r1, 0x8200\n", "    ldi r1, 0x8100\n",
                                 pytest("test/model/test_pmbus.py -k every_single_bit")),
    # full-speed data over endpoint 0 (pe.usbfsdata; KV260 bug of 2026-11-03)
    "usbfs-zlp-staged-twice": ("tools/pe/usbfsdata.py",
                               "            self.incoming, self.expected = bytearray(), wlen   # service() stages the status ZLP once\n",
                               "            self.incoming, self.expected = bytearray(), wlen\n"
                               "            if not wlen:\n                self.pending = [b\"\"]\n",
                               pytest('test/model/test_usb_fs_data.py -k "zero_length_writes_with_software or nothing_left_staged"')),
    "usbfs-read0-no-status": ("tools/pe/usbfsdata.py", " % 8 == 0 or not wlen:", " % 8 == 0:",
                              pytest('test/model/test_usb_fs_data.py -k "round_trips and 0"')),
    "usbdev-zlp-at-wlength": ("tools/pe/usbdev.py", "if len(desc) % 8 == 0 and (len(desc) < wlen or not wlen):",
                              "if len(desc) % 8 == 0:", pytest('test/model/test_usb_fs_data.py -k "descriptor_ending or nothing_left_staged"')),
    "usbdev-restage-in-setup": ("tools/pe/usbdev.py", "return bool(flags & F_SETUP or rx_level)", "return bool(rx_level)",
                                pytest(f'{FSDATA} "no_restage and token"')),
    "usbdev-restage-after-setup": ("tools/pe/usbdev.py", "return bool(flags & F_SETUP or rx_level)",
                                   "return bool(flags & F_SETUP)", pytest(f'{FSDATA} "no_restage and not token"')),
    "usbdev-restage-unchecked": ("tools/pe/usbdev.py", "if elapsed >= 100 and not self.setup_since(flags):",
                                 "if elapsed >= 100:", pytest(f'{FSDATA} "no_restage and decision"')),
    "usbdev-fset-unchecked-before": ("tools/pe/usbdev.py",
                                     "        if self.setup_since(mh.read(sim.A_FSET)):\n            self.dirty = True",
                                     "        if False:\n            self.dirty = True", pytest(f'{FSDATA} "no_restage and first"')),
    "usbdev-fset-unchecked-after": ("tools/pe/usbdev.py",
                                    "        if self.setup_since(mh.read(sim.A_FSET)):\n            mh.write(sim.A_FCLR, F_STAGED)",
                                    "        if False:\n            mh.write(sim.A_FCLR, F_STAGED)", pytest(f'{FSDATA} "no_restage and FSET"')),
    "fw-usb-fs-no-in-guard": ("firmware/usb_fs_dev.pasm", "    jmp txne, send_data\nnak_in:", "    jmp send_data\nnak_in:",
                              pytest('test/model/test_usb_in_guard.py -k "fifo-full"')),
    # SET_CONFIGURATION's status stage answered by usb_fs_dev (branch usb-config-prestage)
    "fw-usb-fs-no-cfg-prestage": ("firmware/usb_fs_dev.pasm", "    flag set F_CFGZLP ", "    nop               ",
                                  pytest('test/model/test_usb_config_prestage.py -k "software_held or concurrently"')),
    "fw-usb-fs-cfgzlp-kept": ("firmware/usb_fs_dev.pasm", "    flag clr F_NAKOUT              ; (and a SETUP's DATA is never NAKed)\n"
                              "    flag clr F_CFGZLP\n", "    flag clr F_NAKOUT              ; (and a SETUP's DATA is never NAKed)\n",
                              pytest('test/model/test_usb_config_prestage.py -k "other_requests or bad_setup"')),
    "fw-usb-fs-cfgzlp-any-request": ("firmware/usb_fs_dev.pasm", "    jmp !z, dbit\n    flag set F_CFGZLP", "    flag set F_CFGZLP",
                                     pytest('test/model/test_usb_config_prestage.py -k other_requests')),
    "usbdev-cfg-zlp-staged-too": ("tools/pe/usbdev.py", "            if not self.fw_cfg_status:", "            if True:",
                                  pytest('test/model/test_usb_config_prestage.py -k "software_held or concurrently"')),
    "usbfs-zlp-staged-twice-counted": ("tools/pe/usbfsdata.py",
                                       "            self.incoming, self.expected = bytearray(), wlen   # service() stages the status ZLP once\n",
                                       "            self.incoming, self.expected = bytearray(), wlen\n"
                                       "            if not wlen:\n                self.pending = [b\"\"]\n",
                                       pytest('test/model/test_usb_config_prestage.py -k stages_its_status_once')),
    "hw-ab-arms-unchecked": ("fpga/kv260/host/usb_prestage_ab.py", "        if words is None or pre != want:",
                             "        if words is None:", pytest('test/model/test_usb_prestage_ab.py -k refuses')),
    "hw-ab-stall-as-other": ("fpga/kv260/host/usb_prestage_ab.py", "        if seen and seen[-1] == SET_CONFIG:",
                             "        if False:", pytest('test/model/test_usb_prestage_ab.py -k "classify or stand_in"')),
    "hw-guard-run-signals-ignored": ("fpga/kv260/host/usb_guard_run.py",
                                     "            signal.signal(s, self.handler)", "            pass",
                                     pytest('test/model/test_usb_guard_run.py -k "signal_stops"')),
    "hw-guard-run-child-not-told": ("fpga/kv260/host/usb_guard_run.py",
                                    "                self.child.send_signal(signal.SIGTERM)", "                pass",
                                    pytest('test/model/test_usb_guard_run.py -k "signal_stops"')),
    "hw-guard-run-no-give-up": ("fpga/kv260/host/usb_guard_run.py", "                if empty == a.give_up:",
                                "                if False:", pytest('test/model/test_usb_guard_run.py -k "no_device_stops"')),
    "hw-demo-dies-on-sigterm": ("fpga/kv260/host/usb_fs_data_demo.py",
                                "    for s in STOP_SIGNALS:\n        signal.signal(s, handler)",
                                "    pass", pytest('test/model/test_usb_guard_run.py -k "signal_stops"')),
    "hw-demo-client-keeps-handlers": ("fpga/kv260/host/usb_fs_data_demo.py",
                                      "            for s in STOP_SIGNALS:\n                signal.signal(s, signal.SIG_DFL)\n",
                                      "", pytest('test/model/test_usb_fs_data_demo_board.py -k "group_signal"')),
    "hw-demo-client-recorded-late": ("fpga/kv260/host/usb_fs_data_demo.py",
                                     '    LIVE["client"] = child\n    signal.pthread_sigmask(signal.SIG_SETMASK, old)\n',
                                     '    signal.pthread_sigmask(signal.SIG_SETMASK, old)\n    LIVE["client"] = child\n',
                                     pytest('test/model/test_usb_fs_data_demo_board.py -k "fork_unblock"')),
    "hw-demo-client-exception-escapes": ("fpga/kv260/host/usb_fs_data_demo.py",
                                         "        try:\n"
                                         "            for s in STOP_SIGNALS:\n"
                                         "                signal.signal(s, signal.SIG_DFL)\n"
                                         "            signal.pthread_sigmask(signal.SIG_SETMASK, old)\n"
                                         "            os._exit(client(sizes, a.rounds, a.seed, a.nodata, a.rt, a.rq))\n"
                                         "        finally:\n"
                                         "            os._exit(1)\n",
                                         "        for s in STOP_SIGNALS:\n"
                                         "            signal.signal(s, signal.SIG_DFL)\n"
                                         "        signal.pthread_sigmask(signal.SIG_SETMASK, old)\n"
                                         "        os._exit(client(sizes, a.rounds, a.seed, a.nodata, a.rt, a.rq))\n",
                                         pytest('test/model/test_usb_fs_data_demo_board.py -k "client_that_raises"')),
    "hw-demo-reattach-wiring-escapes": ("fpga/kv260/host/usb_fs_data_demo.py",
                                        "                try:\n"
                                        "                    prog, order = attach(board, spim, pe)\n"
                                        "                except usb_demo.WiringError as e:",
                                        "                if True:\n"
                                        "                    prog, order = attach(board, spim, pe)\n"
                                        "                if False:",
                                        pytest('test/model/test_usb_fs_data_demo_board.py -k "wiring_failure_on_a_re_attach"')),
    "hw-demo-reap-unheld": ("fpga/kv260/host/usb_fs_data_demo.py",
                            "                with stops_held():                   # the reap and the pid cleared as one",
                            "                if True:                             # the reap and the pid cleared as one",
                            pytest('test/model/test_usb_fs_data_demo_board.py -k "just_after_the_client_is_reaped '
                                   'and signal and done"')),
    "hw-demo-limit-reap-unheld": ("fpga/kv260/host/usb_fs_data_demo.py",
                                  "                    with stops_held():\n                        os.kill(child, 9)",
                                  "                    if True:\n                        os.kill(child, 9)",
                                  pytest('test/model/test_usb_fs_data_demo_board.py -k "just_after_the_client_is_reaped '
                                         'and signal and limit"')),
    "hw-demo-kill-client-unheld": ("fpga/kv260/host/usb_fs_data_demo.py",
                                   '    with stops_held():\n        child, LIVE["client"] = LIVE["client"], None',
                                   '    if True:\n        child, LIVE["client"] = LIVE["client"], None',
                                   pytest('test/model/test_usb_fs_data_demo_board.py -k "inside_kill_client"')),
    "hw-demo-kill-client-intolerant": ("fpga/kv260/host/usb_fs_data_demo.py",
                                       "            except (ProcessLookupError, ChildProcessError):\n                pass",
                                       "            except ():\n                pass",
                                       pytest('test/model/test_usb_fs_data_demo_board.py -k "just_after_the_client_is_reaped"')),
    "hw-guard-run-wait-unheld": ("fpga/kv260/host/usb_guard_run.py",
                                 "            with stopper.held():\n                rc = proc.wait(timeout=0.2)",
                                 "            if True:\n                rc = proc.wait(timeout=0.2)",
                                 pytest('test/model/test_usb_guard_run.py -k "as_the_demo_is_reaped"')),
    "hw-guard-run-raw-buffer-size": ("fpga/kv260/host/usb_guard_run.py",
                                     "        if size.isdigit():\n            put(\"buffer_size_kb\", size + \"\\n\")",
                                     "        if True:\n            put(\"buffer_size_kb\", self.saved[\"buffer_size_kb\"])",
                                     pytest('test/model/test_usb_guard_run.py -k "fake_tracefs"')),
    "fw-usb-ls-tx-no-setup-flush": ("firmware/usb_ls_tx.pasm",
                                    "    jmp f F_SETUP, setup_flush     ; a SETUP aborts the transfer (usb_ls_rx clears F_STAGED)\n",
                                    "", pytest('test/model/test_usb_in_guard.py -k "setup_drops"')),
    "fw-usb-ls-tx-in-kept-in-setup": ("firmware/usb_ls_tx.pasm",
                                      "    flag clr F_IN                  ; the host software pushed for the abandoned transfer,\n",
                                      "    nop\n", pytest('test/model/test_usb_in_setup.py -k "two_core"')),
    "fw-usb-ls-tx-no-in-guard": ("firmware/usb_ls_tx.pasm",
                                 "    jmp txne, staged               ; F_STAGED over an empty TX FIFO (flushed below): NAK\n",
                                 "    jmp staged\n", pytest('test/model/test_usb_in_guard.py -k "two_core_in_with"')),
    "fw-usb-ls-no-in-guard": ("firmware/usb_ls_dev.pasm", "    jmp txne, send_data\nnak_in:", "    jmp send_data\nnak_in:",
                              pytest('test/model/test_usb_in_guard.py -k "fifo-low"')),
    "usbdev-dirty-not-cleared": ("tools/pe/usbdev.py", "        if self.dirty:                             # the host waits",
                                 "        if False:                                  # the host waits",
                                 pytest(f'{FSDATA} "no_restage and first"')),
    # the 10BASE-T stack (`python3 test/mutants.py 'eth-*'`)
    "eth-fw-no-window": ("firmware/eth10_tx_cs.pasm", "    jmp t, frame              side 0       ; quiet all the way",
                         "    jmp frame                 side 0       ; quiet all the way", ETH("carrier_sense_defers")),
    "eth-fw-95-bit-window": ("firmware/eth10_tx_cs.pasm", ".define IFG_TICKS 96 * 4", ".define IFG_TICKS 95 * 4",
                             ETH("carrier_sense_defers")),
    "eth-fw-no-timer-restart": ("firmware/eth10_tx_cs.pasm",
                                "    ldi r1, 9999              side 0       ; the next link pulse is 16 ms away",
                                "    nop                       side 0       ; the next link pulse is 16 ms away",
                                ETH("restarts_the_pulse_timer")),
    "eth-no-fcs-check": ("tools/pe/eth.py", "if not MIN_FRAME <= len(raw) <= MAX_FRAME or not fcs_ok(raw):",
                         "if not MIN_FRAME <= len(raw) <= MAX_FRAME:", ETH("no_reply_at_the_pads")),
    "eth-no-size-check": ("tools/pe/eth.py", "if not MIN_FRAME <= len(raw) <= MAX_FRAME or not fcs_ok(raw):",
                          "if not fcs_ok(raw):", ETH("illegal_sizes_at_the_pads")),
    "eth-no-mac-check": ("tools/pe/eth.py", "if dst != self.mac and dst != BROADCAST:", "if False:",
                         ETH("no_reply_at_the_pads")),
    "eth-no-ip-check": ("tools/pe/eth.py", 'if dst != self.ip or src == b"\\xff\\xff\\xff\\xff" or src == bytes(4):',
                        'if src == b"\\xff\\xff\\xff\\xff" or src == bytes(4):', ETH("no_reply_at_the_pads")),
    "eth-no-ip-source-check": ("tools/pe/eth.py", 'if dst != self.ip or src == b"\\xff\\xff\\xff\\xff" or src == bytes(4):',
                               "if dst != self.ip:", ETH("station_rejects")),
    "eth-no-ip-length-check": ("tools/pe/eth.py", "if ihl < 20 or total < ihl or total > len(p) or checksum(p[:ihl]):",
                               "if ihl < 20 or total < ihl or checksum(p[:ihl]):", ETH("station_rejects")),
    "eth-rejects-dribble-bits": ("tools/pe/eth.py", "    if start is None:\n", "    if start is None or (count - start) & 7:\n",
                                 ETH("core_behind_at_a_frames_end")),
    "eth-spim-select-not-nested": ("fpga/kv260/host/eth_tap.py",
                                   "            if sel is not None:\n                spim.enable_quad(False)\n        finally:\n",
                                   "            if sel is not None:\n                spim.enable_quad(False)\n        except ZeroDivisionError:\n            pass\n        else:\n",
                                   ETH("stuck_master")),
    "eth-spim-no-sighup": ("fpga/kv260/host/eth_tap.py", "signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)",
                           "signals = (signal.SIGINT, signal.SIGTERM)", ETH("measure_spim_signal")),
    "eth-spim-second-signal": ("fpga/kv260/host/eth_tap.py", "        live[0] = False            # from here on a signal raises nothing\n",
                               "        live[0] = True\n", ETH("second_signal")),
    "eth-echoes-padding": ("tools/pe/eth.py", "return p[12:16], p[16:20], p[9], p[ihl:total], p[8]",
                           "return p[12:16], p[16:20], p[9], p[ihl:], p[8]", ETH("station_answers")),
    "eth-blind-fifo-read": ("tools/pe/ethhost.py", "        n = (st >> 4) & 15\n", "        n = 8\n", ETH("arp_then_ping")),
    "eth-no-rx-recovery": ("tools/pe/ethhost.py", "            self._rx_recover()\n", "",
                           ETH("overflow_loses_one_frame")),
    "eth-no-overflow-check": ("tools/pe/ethhost.py", "if self.port.read(A_LINESTAT) & LS_RX_OVERFLOW:", "if False:",
                              ETH("overflow_loses_one_frame")),
    "eth-no-underrun-rule": ("tools/pe/ethhost.py", "if self.go and left and self.since_us(t0) > (txf + rxf) * WORD_US:",
                             "if False:", ETH("tx_underrun_abandons")),
    "eth-tx-load-during-rx": ("tools/pe/ethhost.py", "if not self.go or self.skipped & 7:", "if False:",
                              ETH("rate_table and 50000000.0-True-7")),
    "eth-no-deferral-limit": ("tools/pe/ethhost.py", "late = self.since_us(self.t_go) > self.tx_timeout_us", "late = False",
                              ETH("line_never_quiet")),
    "eth-wrong-rx-period": ("tools/pe/ethhost.py", "return (1 << 8) | 0x40, 5 ", "return (1 << 8) | 0x40, 4 ",
                            ETH("arp_then_ping")),
    # match, then answer (`python3 test/mutants.py 'reply-*'`, docs/eth10-reaction.md)
    "reply-fw-no-window": ("firmware/eth10_reply.pasm", "    jmp t, first\n", "    jmp first\n", REPLY50),
    "reply-95-bit-window": ("tools/pe/ethreply.py", "IFG_BITS = 96", "IFG_BITS = 95",
                            REPLY("match_then_reply_timing and 40000000.0")),
    "reply-window-a-clock-short": ("tools/pe/ethreply.py", "WINDOW_TRIM = 8", "WINDOW_TRIM = 9", REPLY50),
    "reply-fw-no-low-wait": ("firmware/eth10_reply.pasm", "    wait 0 pin RXP                ;",
                             "    nop                           ;", REPLY50),
    "reply-fw-carrier-not-heard": ("firmware/eth10_reply.pasm", "    jmp frame                     ; carrier:",
                                   "    jmp defer                     ; carrier:", REPLY("back_to_back")),
    "reply-fw-quiet-ends-on-carrier": ("firmware/eth10_reply.pasm", "    jmp quiet\n", "    jmp ended\n",
                                       REPLY("frame_just_after_our_reply and 50000000.0")),
    "reply-quiet-too-short": ("tools/pe/ethreply.py", "QUIET_BITS = 40", "QUIET_BITS = 30",
                              REPLY("back_to_back and 50000000.0")),
    "reply-fw-owed-not-counted": ("firmware/eth10_reply.pasm", "    add r0, 1 ", "    nop        ", REPLY50),
    "reply-fw-owed-never-paid": ("firmware/eth10_reply.pasm", "    sub r0, 1\n", "    nop\n", REPLY50),
    "reply-fw-second-preamble": ("firmware/eth10_reply.pasm", "    ldi r1, 0x5555                ; the next",
                                 "    ldi r1, 0x5554                ; the next", REPLY("back_to_back and 40000000.0")),
    "reply-short-tp-idl": ("tools/pe/ethreply.py", "END_BITS = 3 ", "END_BITS = 2 ", REPLY50),
    "reply-tx-rate": ("tools/pe/ethreply.py", "(128 if p == 5 else 0)", "(64 if p == 5 else 0)", REPLY50),
    "reply-chunks-any-last-bit": ("tools/pe/ethreply.py", "    if raw[-1] >> 7:", "    if False:", REPLY("chunks_refuse")),
    "reply-chunks-no-fcs-check": ("tools/pe/ethreply.py", "    if not eth.fcs_ok(raw):", "    if False:",
                                  REPLY("chunks_refuse")),
    "reply-wire-phase-ignored": ("tools/pe/ethsim.py", ' + q["offset"]', "", REPLY("blind_window and 50000000.0")),
    "hw-no-prereq-check": ("fpga/kv260/host/hw_day.py", '    if left:\n',
        '    if False:\n', HW_TESTS),
    "hw-direct-needs-only": ("fpga/kv260/host/hw_day.py", '    return [n for n in closure(step) if not fresh(state, n)]',
        '    return [n for n in step.needs if not fresh(state, n)]', HW_TESTS),
    "hw-never-expires": ("fpga/kv260/host/hw_day.py", '    return 0 <= age < MAX_AGE_S',
        '    return age >= 0', HW_TESTS),
    "hw-future-time-counts": ("fpga/kv260/host/hw_day.py", '    return 0 <= age < MAX_AGE_S',
        '    return age < MAX_AGE_S', HW_TESTS),
    "hw-usb-pi-keeps-usb-off": ("fpga/kv260/host/hw_day.py", '         clears=("usb-off",),\n',
        '', HW_TESTS),
    "hw-clear-only-at-pass": ("fpga/kv260/host/hw_day.py", '            if step.clears:                 # the wiring is on now, whatever happens next',
        '            if False:', HW_TESTS),
    "hw-rx-no-usb-removal": ("fpga/kv260/host/hw_day.py", '         remove=("USB plug out of the Pi first, before anything else here", "USB cable\'s black wire out of a24, and taped",\n',
        '         remove=(\n', HW_TESTS),
    "hw-root-at-import": ("fpga/kv260/host/hw_day.py", 'STATE = "/var/tmp/hw_day_state.json"',
        'ROOT = HERE.parents[2]\nSTATE = "/var/tmp/hw_day_state.json"', HW_TESTS),
    "hw-phrase-ignored": ("fpga/kv260/host/hw_day.py", 'if prompt(read, "> ") != step.typed():',
        'if prompt(read, "> ") == "never":', HW_TESTS),
    "hw-pins-not-turned-off": ("fpga/kv260/host/hw_day.py", '                        rig.spim.pmod({})\n                    finally:',
        '                        pass\n                    finally:', HW_TESTS),
    "hw-close-skipped": ("fpga/kv260/host/hw_day.py", '                    finally:\n                        rig.close()',
        '                    finally:\n                        pass', HW_TESTS),
    "hw-signal-interrupts-off": ("fpga/kv260/host/hw_day.py", '                    sig.live = False             # nothing interrupts the turning off\n',
        '', HW_TESTS),
    "hw-sighup-not-caught": ("fpga/kv260/host/hw_day.py", 'NAMES = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)',
        'NAMES = (signal.SIGINT, signal.SIGTERM)', HW_TESTS),
    "hw-off-writes-nothing": ("fpga/kv260/host/hw_day.py", '    Spim().pmod({})\n',
        '    Spim()\n', HW_TESTS),
    "hw-off-always-refuses": ("fpga/kv260/host/hw_day.py", "        fabric_guard.check(listapps_fn or listapps)\n    except",
        "        raise fabric_guard.NoActiveApp('x')\n    except", HW_TESTS),
    "hw-off-false-reassurance": ("fpga/kv260/host/hw_day.py",
        '"NOTHING WAS WRITTEN: don\'t assume the pins are off. Pull the wires from J2, "', '"every pin is off "', HW_TESTS),
    "hw-forget-does-nothing": ("fpga/kv260/host/hw_day.py", '            state.pop(a.step, None)\n',
        '', HW_TESTS),
    "hw-i2c-capture-drives": ("fpga/kv260/host/hw_day.py", '    k.pfd.setup(rig)\n    la_load(rig, k, 0b11)\n',
        '    k.pfd.setup(rig, poe=0b11)\n    la_load(rig, k, 0b11)\n', HW_TESTS),
    "hw-tx-bench-pins-first": ("fpga/kv260/host/hw_day.py", '    k.pfd.setup(rig)\n    ctx.spim.pmod({0: UO0, 1: UO1})\n    for column',
        '    ctx.spim.pmod({0: UO0, 1: UO1})\n    k.pfd.setup(rig)\n    for column', HW_TESTS),
    "hw-i2c-lines-not-released": ("fpga/kv260/host/hw_day.py", 'owners={UIO0: 1, UIO1: 1}, od=0b11, pout=0b11',
        'owners={UIO0: 1, UIO1: 1}, od=0, pout=0', HW_TESTS),
    "hw-pi-send-on-a-network": ("fpga/kv260/host/hw_day.py", '    if default_route_on(iface, route):\n',
        '    if False:\n', HW_TESTS),
    "hw-pi-send-off-a-pi": ("fpga/kv260/host/hw_day.py", '    if not is_pi(model):\n        raise Refused("pi-send',
        '    if False:\n        raise Refused("pi-send', HW_TESTS),
    "hw-pi-send-no-link": ("fpga/kv260/host/hw_day.py", '    if "carrier 1 " not in link_line(iface, net):',
        '    if False:', HW_TESTS),
    "hw-pi-watch-off-a-pi": ("fpga/kv260/host/hw_day.py", '    if not is_pi(model):\n        raise Refused("pi-watch',
        '    if False:\n        raise Refused("pi-watch', HW_TESTS),
    "hw-no-app-check": ("fpga/kv260/host/hw_day.py", "app = check_app(step, listapps_fn)",
        'app = "protoemu40"', HW_TESTS),
    "hw-wrong-app": ("fpga/kv260/host/hw_day.py", '    if app not in step.apps:\n',
        '    if False:\n', HW_TESTS),
    "hw-guard-open": ("fpga/kv260/host/hw_day.py", 'if tt is not None and tt not in self._allowed.get(pin, ()):',
        'if False:', HW_TESTS),
    "hw-other-scripts-ignored": ("fpga/kv260/host/hw_day.py", '        if others:\n',
        '        if False:\n', HW_TESTS),
    "hw-lock-open": ("fpga/kv260/host/hw_day.py", 'fcntl.flock(self.f, fcntl.LOCK_EX | fcntl.LOCK_NB)',
        'pass', HW_TESTS),
    "hw-pass-not-asked": ("fpga/kv260/host/hw_day.py", 'if prompt(read, "> ") != phrase:',
        'if False:', HW_TESTS),
    "hw-usb-off-not-needed": ("fpga/kv260/host/hw_day.py", 'Step("rails", "Find GND and 3.3 V on J2 without a meter", needs=("usb-off",)',
        'Step("rails", "Find GND and 3.3 V on J2 without a meter", needs=("preflight",)', HW_TESTS),
    "hw-isolated-cable-not-needed": ("fpga/kv260/host/hw_day.py", 'needs=("tx-pi",), apps=("protoemu40",),\n         action="tx", pins={0: {UO0}, 1: {UO1}}, phrase="not poe',
        'needs=("rails",), apps=("protoemu40",),\n         action="tx", pins={0: {UO0}, 1: {UO1}}, phrase="not poe', HW_TESTS),
    "hw-poe-phrase-gone": ("fpga/kv260/host/hw_day.py", 'phrase="not poe wired tx-switch",',
        '', HW_TESTS),
    "hw-read-pin": ("fpga/kv260/host/hw_day.py", 'READ_PIN = 3 ',
        'READ_PIN = 2 ', HW_TESTS),
    "hw-tx-divider": ("fpga/kv260/host/hw_day.py", '{40e6: 1 << 8, 50e6: 320}',
        '{40e6: 320, 50e6: 320}', HW_TESTS),
    "hw-rails-one-read": ("fpga/kv260/host/hw_day.py", 'need(reads == [1, 0, 1]',
        'need(reads[0] == 1', HW_TESTS),
    "hw-clk-div-unchecked": ("fpga/kv260/host/hw_day.py", 'if rig.ident["clk_div"] != APPS[app]:',
        'if False:', HW_TESTS),
    "hw-stuck-pad-ignored": ("fpga/kv260/host/hw_day.py", 'need(high < 0.5,',
        'need(True,', HW_TESTS),
    "hw-eth-stack-unchecked": ("fpga/kv260/host/hw_day.py", '    if absent:\n        raise Refused(f"{step.name} needs',
        '    if False:\n        raise Refused(f"{step.name} needs', HW_TESTS),
    "hw-ethsim-unlisted": ("fpga/kv260/host/hw_day.py", '"tools/pe/eth.py", "tools/pe/ethsim.py", "firmware',
        '"tools/pe/eth.py", "firmware', HW_TESTS),
    "hw-hit-below-threshold": ("fpga/kv260/host/hw_day.py", 'need(not any(r[0] is not None for r in results[3000])',
        'need(True or any(r[0] is not None for r in results[3000])', HW_TESTS),
    "hw-sampler-too-short": ("fpga/kv260/host/hw_day.py", 'rig.burst(1, 4096, 1, True)[9:]',
        'rig.burst(1, 16, 1, True)[9:]', HW_TESTS),
    "hw-hit-pin-wrong": ("fpga/kv260/host/hw_day.py", '.replace(".define HIT 8", ".define HIT 1")',
        '.replace(".define HIT 8", ".define HIT 3")', HW_TESTS),
    "hw-mitm-wrong-register": ("fpga/kv260/host/hw_day.py", 'reg = min(mem)',
        'reg = max(mem)', HW_TESTS),
    "hw-rx-parts-overlap": ("fpga/kv260/host/hw_day.py", '("1 kohm", "d17 to d21"),',
        '("1 kohm", "d17 to d27"),', HW_TESTS),
    "hw-cut-no-wiring": ("fpga/kv260/host/hw_day.py", 'phrase="pin risk accepted wired cut",\n         wires=RX_WIRES,',
        'phrase="pin risk accepted wired cut",\n         wires=(("Same as step rx", "nothing moves"),),', HW_TESTS),
    "hw-corrupt-state-crashes": ("fpga/kv260/host/hw_day.py", '    except ValueError:\n        state = None\n',
        '', HW_TESTS),
    "hw-spim-unguarded": ("fpga/kv260/host/pe_spim.py", '        fabric_guard.require_app()',
        '        pass', HW_TESTS),
    "hw-kria-unguarded": ("fpga/kv260/host/pe_kria.py", '        fabric_guard.require_app()',
        '        pass', HW_TESTS),
    "hw-lab-unguarded": ("fpga/kv260/host/pe_lab.py", '        fabric_guard.require_app()',
        '        pass', HW_TESTS),
    "hw-guard-any-line-a-row": ("fpga/kv260/host/fabric_guard.py", '        r = row(line)\n',
        '        r = row(line) or (t[0], t[-1])\n', HW_TESTS),
    "hw-guard-column-count": ("fpga/kv260/host/fabric_guard.py", '    if len(t) == len(HEADER):\n',
        '    if len(t) >= len(HEADER):\n', HW_TESTS),
    "hw-guard-slot-count-unchecked": ("fpga/kv260/host/fabric_guard.py", 'or not SLOTS.fullmatch(slots) or',
        'or', HW_TESTS),
    "hw-guard-merged-any-suffix": ("fpga/kv260/host/fabric_guard.py",
        'if len(merged) <= len(name) or not merged.endswith(name):', 'if len(merged) <= len(name):', HW_TESTS),
    "hw-guard-merged-not-read": ("fpga/kv260/host/fabric_guard.py", '    elif len(t) == len(HEADER) - 1:',
        '    elif False:', HW_TESTS),
    "hw-guard-base-not-name": ("fpga/kv260/host/fabric_guard.py", 'not NAME.fullmatch(name) or base != name or',
        'not NAME.fullmatch(name) or', HW_TESTS),
    "hw-guard-any-type": ("fpga/kv260/host/fabric_guard.py", 'or not TYPE.fullmatch(kind) or', 'or', HW_TESTS),
    "hw-guard-any-pid": ("fpga/kv260/host/fabric_guard.py", ' or pid != PID\n', '\n', HW_TESTS),
    "hw-guard-any-base-type": ("fpga/kv260/host/fabric_guard.py", 'or base_type != kind or', 'or', HW_TESTS),
    "hw-guard-duplicate-rows": ("fpga/kv260/host/fabric_guard.py", '    if len(set(names)) != len(names):\n',
        '    if False:\n', HW_TESTS),
    "hw-preflight-substring": ("fpga/kv260/host/hw_day.py",
        '    apps = [name for name, _ in fabric_guard.rows(listapps())]', '    apps = listapps()', HW_TESTS),
    "hw-guard-slot-field-loose": ("fpga/kv260/host/fabric_guard.py", 'ACTIVE = re.compile(r"\\d+->\\d+,")',
        'ACTIVE = re.compile(r"\\d+.*")', HW_TESTS),
    "hw-guard-two-active": ("fpga/kv260/host/fabric_guard.py", '    if len(active) > 1:\n',
        '    if False:\n', HW_TESTS),
    "hw-guard-no-header-needed": ("fpga/kv260/host/fabric_guard.py", '    if headers != 1 or not out:\n',
        '    if not out:\n', HW_TESTS),
    "hw-guard-prefix-match": ("fpga/kv260/host/fabric_guard.py", '    if app not in KNOWN:\n',
        '    if not app.startswith("protoemu"):\n', HW_TESTS),
    "hw-guard-firmware-absent-ok": ("fpga/kv260/host/fabric_guard.py", '    if f != app + ".bit.bin":\n',
        '    if f is not None and f != app + ".bit.bin":\n', HW_TESTS),
    "hw-guard-firmware-ignored": ("fpga/kv260/host/fabric_guard.py", '    if f != app + ".bit.bin":\n',
        '    if False:\n', HW_TESTS),
    "hw-guard-state-absent-ok": ("fpga/kv260/host/fabric_guard.py", '    if s != "operating":\n',
        '    if s is not None and s != "operating":\n', HW_TESTS),
    "hw-guard-state-ignored": ("fpga/kv260/host/fabric_guard.py", '    if s != "operating":\n',
        '    if False:\n', HW_TESTS),
    "hw-guard-not-installed-ok": ("fpga/kv260/host/fabric_guard.py", '    if not (firmware_dir / app / f"{app}.bit.bin").is_file():\n',
        '    if False:\n', HW_TESTS),
    "hw-guard-old-dt-path": ("fpga/kv260/host/fabric_guard.py", 'FIRMWARE_NAME = "/proc/device-tree/fpga-region/firmware-name"',
        'FIRMWARE_NAME = "/proc/device-tree/fpga-full/firmware-name"', HW_TESTS),
    "hw-guard-xmutil-status": ("fpga/kv260/host/fabric_guard.py", 'if r.returncode:',
        'if False:', HW_TESTS),
    "hw-guard-refusal-cached": ("fpga/kv260/host/fabric_guard.py", '        _checked = check(**kw)\n',
        "        try:\n            _checked = check(**kw)\n        except NoActiveApp:\n            _checked = 'protoemu'\n", HW_TESTS),
    "hw-guard-no-sequence": ("fpga/kv260/host/fabric_guard.py", '{SEQUENCE}. {STOP}")\n    if app not in KNOWN',
        '{STOP}")\n    if app not in KNOWN', HW_TESTS),
    "hw-recover-expires": ("fpga/kv260/host/hw_day.py", '    if name in BY_NAME and BY_NAME[name].once:\n        return age >= 0\n',
        '', HW_TESTS),
    "hw-recover-not-once": ("fpga/kv260/host/hw_day.py", 'Step("recover", "Bring the board back; find out why loadapp failed", once=True,',
        'Step("recover", "Bring the board back; find out why loadapp failed",', HW_TESTS),
    "hw-check-app-skips-guard": ("fpga/kv260/host/hw_day.py", '        app = fabric_guard.check(read or listapps)\n',
        '        app = (read or listapps)().split()[0]\n', HW_TESTS),
    "hw-off-unguarded": ("fpga/kv260/host/hw_day.py", '        fabric_guard.check(listapps_fn or listapps)\n',
        '        pass\n', HW_TESTS),
    "hw-chained-load-line": ("fpga/kv260/host/hw_day.py", 'f"  sudo xmutil unloadapp\\n  sudo xmutil loadapp {app}\\n  sudo xmutil listapps\\n"',
        'f"  sudo xmutil unloadapp; sudo xmutil loadapp {app} && sudo xmutil listapps\\n"', HW_TESTS),
    # a tailnet name or address as install.sh's default, caught by the tracked-files scan
    # (made-up names, split with + so that neither the lines of this file nor its joined
    # string constants hold one)
    "privacy-kria-default-host": ("fpga/kv260/install.sh", 'kria=${WL_KRIA:-${KRIA:-}}',
        'kria=${WL_KRIA:-${KRIA:-ubuntu@kria.tail' + '0c0ffe.ts' + '.net}}', PRIVACY_SCAN),
    "privacy-kria-magicdns-host": ("fpga/kv260/install.sh", 'kria=${WL_KRIA:-${KRIA:-}}',
        'kria=${WL_KRIA:-${KRIA:-ubuntu@kria.example-example.ts' + '.net}}', PRIVACY_SCAN),
    "privacy-kria-tailnet-address": ("fpga/kv260/install.sh", 'kria=${WL_KRIA:-${KRIA:-}}',
        'kria=${WL_KRIA:-${KRIA:-ubuntu@100.10' + '1.102.103}}', PRIVACY_SCAN),
    # the scan itself: a label split across adjacent Python literals goes unseen without the
    # AST pass; an IPv6 match cut to the prefix is the allowlisted class, so real addresses pass
    "privacy-scan-no-python-pass": ("test/model/test_private_hosts.py",
        '        if name.endswith(".py"):\n            lines |= python_constant_lines(data)\n', '',
        pytest("test/model/test_private_hosts.py -k planted")),
    "privacy-scan-v6-prefix-only": ("test/model/test_private_hosts.py",
        '[:][0-9a-f:]*(?:/[0-9]+)?")', '[:]")', pytest("test/model/test_private_hosts.py -k planted")),
    # a home path in a tracked file (test_home_paths.py; made-up user, split with + as above):
    # a checkout's path as install.sh's default, a scratch path in a verbatim-looking record,
    # and the scan weakened (the dashed form dropped; any /home name allowed)
    "privacy-home-path-default": ("fpga/kv260/install.sh", 'out=${OUT_DIR:-$here/out}',
        'out=${OUT_DIR:-/ho' + 'me/jdoe/dev/protoemu/fpga/kv260/out}', HOME_SCAN),
    "privacy-home-scratch-in-readme": ("fpga/kv260/README.md", "written `<scratch>/out3c`",
        "written `/tmp/cla" + "ude-1000/-ho" + "me-jdoe/0f1e/scratchpad/out3c`", HOME_SCAN),
    "privacy-home-scan-no-dashed": ("test/model/test_home_paths.py",
        '    ("home", re.compile(rb"(?<![A-Za-z0-9-])-ho" rb"me-([A-Za-z0-9_.]+)(?![A-Za-z0-9_.])")),\n', '', HOME_SELF),
    # 078 finding 1: the dashed class needing a '-' after the name misses the home directory's own name
    "privacy-home-scan-dashed-needs-dash": ("test/model/test_home_paths.py",
        'rb"me-([A-Za-z0-9_.]+)(?![A-Za-z0-9_.])")', 'rb"me-([A-Za-z0-9_.]+)-")', HOME_SELF),
    "privacy-home-scan-no-relative": ("test/model/test_home_paths.py",
        '    ("home", re.compile(rb"(?<![A-Za-z0-9/])ho" rb"me/" + NAME + rb"/")),\n', '', HOME_SELF),
    "privacy-home-scan-any-name": ("test/model/test_home_paths.py",
        '            if kind == "home" and allowed(m.group(1), path):', '            if kind == "home":', HOME_SELF),
    # 078 finding 3: an allowed name anywhere (runner1 outside evidence/); 2: symlink targets unread
    "privacy-home-allow-anywhere": ("test/model/test_home_paths.py",
        "    return entry is not None and path is not None and any(path.startswith(p) for p in entry[1])",
        "    return entry is not None", HOME_SELF),
    "privacy-home-scan-no-symlink": ("test/model/test_home_paths.py",
        "            if home_paths(os.fsencode(os.readlink(p)), name):", "            if False:", HOME_SELF),
    # any other default host: install.sh must still refuse with no host given
    "privacy-kria-other-default": ("fpga/kv260/install.sh", 'kria=${WL_KRIA:-${KRIA:-}}',
        'kria=${WL_KRIA:-${KRIA:-ubuntu@kria.local}}', pytest("test/model/test_private_hosts.py -k install")),
    # eth_tap's FPGA backend through the KV260 fabric (`python3 test/mutants.py 'fab-*'`)
    "fab-zero-words-not-restored": ("fpga/kv260/host/fabric_eth.py", "        out += words + [last, w]",
        "        out += [x for x in words if x] + [last, w]", FAB),
    "fab-last-word-dropped": ("fpga/kv260/host/fabric_eth.py", "        last = burst[i - 1] if i else 0",
        "        last = 0", FAB),
    "fab-no-cadence-check": ("fpga/kv260/host/fabric_eth.py", "if not top < k < full or abs(j - i0 - k * r) > tol:",
        "if not top < k < full:", FAB),
    "fab-cadence-not-refined": ("fpga/kv260/host/fabric_eth.py", "                r = (j - i0) / k\n", "", FAB),
    "fab-generator-unbounded": ("fpga/kv260/host/fabric_eth.py", "    if len(out) > PG_DEPTH:\n", "    if False:\n", FAB),
    "fab-tx-fifos-unbounded": ("fpga/kv260/host/fabric_eth.py", "if not eth.MIN_FRAME <= len(raw) <= TX_MAX:",
        "if not eth.MIN_FRAME <= len(raw) <= eth.MAX_FRAME:", FAB),
    "fab-both-high-uncounted": ("fpga/kv260/host/fabric_eth.py", "        both += v == 3\n", "        both += 0\n", FAB),
    "fab-any-app-will-do": ("fpga/kv260/host/fabric_eth.py",
        "    fabric_guard.require_app(expect=fabric_guard.apps_at(round(clock_hz / 1e6)))",
        "    fabric_guard.require_app()", FAB),
    "fab-guard-expect-ignored": ("fpga/kv260/host/fabric_guard.py", "    if expect is not None and _checked not in want:\n",
        "    if False:\n", FAB),
    "fab-measure-spim-any-app": ("fpga/kv260/host/eth_tap.py",
        "fabric_guard.require_app(expect=fabric_guard.apps_at(int(a.clock)))", "fabric_guard.require_app()", FAB),
    "fab-board-not-closed": ("fpga/kv260/host/eth_tap.py", "            backend.close()\n", "            pass\n", FAB),
    "fab-no-sighup": ("fpga/kv260/host/eth_tap.py", "    signals = (signal.SIGHUP, signal.SIGTERM, signal.SIGINT)",
        "    signals = (signal.SIGTERM, signal.SIGINT)", FAB),
    "fab-sigint-not-ours": ("fpga/kv260/host/eth_tap.py", "    signals = (signal.SIGHUP, signal.SIGTERM, signal.SIGINT)",
        "    signals = (signal.SIGHUP, signal.SIGTERM)", FAB),
    "fab-stop-keeps-live": ("fpga/kv260/host/eth_tap.py",
        "        if live[0]:\n            live[0] = False\n            raise KeyboardInterrupt if signum == signal.SIGINT",
        "        if live[0]:\n            raise KeyboardInterrupt if signum == signal.SIGINT", FAB),
    "fab-way-out-live-on-return": ("fpga/kv260/host/eth_tap.py",
        "        live[0] = False                        # from here on, signals are ignored\n", "", FAB),
    "fab-way-out-live-on-exception": ("fpga/kv260/host/eth_tap.py",
        "        live[0] = False                        # an exception from make or the body, Ctrl-C included\n",
        "", FAB),
    "fab-holder-not-closed": ("fpga/kv260/host/eth_tap.py", "            if not held.close() and backend is not None:",
        "            if backend is not None:", FAB),
    "fab-compare-blind-to-edges": ("fpga/kv260/host/eth_tap.py", "if seen in phases:", "if True:", FAB),
    "fab-compare-blind-to-pulses": ("fpga/kv260/host/eth_tap.py",
        'return dict(pulses=[list(p) for p in r.get("tx_pulses") or []], edges=r.get("tx_edges"))',
        'return dict(pulses=[], edges=r.get("tx_edges"))', FAB),
    "fab-probe-ignores-pulse": ("fpga/kv260/host/eth_tap.py",
        "eth.fcs_ok(f) and link_pulse_ok(tx, fab.clk_ns)", "eth.fcs_ok(f)", FAB),
    "fab-give-back-leaves-quad": ("fpga/kv260/host/fabric_eth.py", "            spim.write(0x80B, 0)  ",
        "            pass  ", FAB),
    "fab-give-back-sel-read-unguarded": ("fpga/kv260/host/fabric_eth.py", "        step(quad_off)\n",
        "        quad_off()\n", FAB),
    "fab-held-after-the-rig": ("fpga/kv260/host/fabric_eth.py",
        "    hold(closer)\n    board.reset()                                # what Hw() does when it builds its own board\n"
        "    closer.rig = pfd.HwRig(hw=Hw(board=board, spim=spim, lab=lab))\n",
        "    board.reset()\n    closer.rig = pfd.HwRig(hw=Hw(board=board, spim=spim, lab=lab))\n    hold(closer)\n", FAB),
    "fab-closer-gives-back-parts-only": ("fpga/kv260/host/fabric_eth.py", "        if self.rig is not None:\n            try:",
        "        if False:\n            try:", FAB),
    "fab-rig-built-before-handlers": ("fpga/kv260/host/eth_tap.py", "        return run_closing(make, run_probe)",
        "        return run_closing(lambda held, b=make(Held()): b, run_probe)", FAB),
    "fab-bad-fcs-to-linux": ("fpga/kv260/host/eth_tap.py", "            if f is None or not eth.fcs_ok(f):",
        "            if f is None:", FAB),
    "fab-port-not-given-back": ("fpga/kv260/host/postfreeze_demo.py", "        self.spim.select(fabric=False)\n",
        "        pass\n", FAB),
    # v0.3 (docs/isa.md §4.1, §4.5, §5.2, §6.2): the RTL against the model, the model,
    # assembler and checker against test_v03_isa
    "rtl-cmpw-as-ldi": ("src/pe_core.sv", "        if (x[18]) z_we = 1'b1;                     // CMPW: flags only",
                        "        if (1'b0) z_we = 1'b1;", V03),
    "rtl-cmpw-imm-top-bits": ("src/pe_core.sv", "{is_cmpw ? x[17:16] : 2'd0, x[13] && is_cmpw, x[12:0]}",
                              "{2'd0, x[13] && is_cmpw, x[12:0]}", V03),
    "rtl-not-t-always": ("src/pe_core.sv", "cond_ok = jsel != 5'd1 || !t;", "cond_ok = 1'b1;", V03),
    "rtl-table-word-executes": ("src/pe_core.sv", "assign      exec    = attempt && bank_ok && !tbl_pend;",
                                "assign      exec    = attempt && bank_ok;", V03),
    "rtl-table-pc-jumps": ("src/pe_core.sv", "      pc <= tbl_issue ? pc_seq : fetch_addr;", "      pc <= fetch_addr;", V03),
    "rtl-table-not-cancelled-by-host": ("src/pe_core.sv", "mop == 2'd3 && !host_pc_w;", "mop == 2'd3;", V03),
    "rtl-table-no-extra-tick": ("src/pe_core.sv", "          if (tbl_pend) begin\n            // the table read's tick",
                                "          if (1'b0) begin\n            // the table read's tick", V03),
    "rtl-table-word-not-written": ("src/pe_core.sv", "      if (tbl_pend) begin\n        osr <= instr;",
                                   "      if (1'b0) begin\n        osr <= instr;", V03),
    "rtl-tog-as-set-clear": ("src/pe_core.sv", "if (x[17] ? flags[x[2:0]] : x[18]) fclr", "if (x[18]) fclr", V03),
    "rtl-pc-write-absolute": ("src/pe_core.sv", "            jump_target = {pc[9:8], mov_val[7:0]};\n          end\n          L_CRC",
                              "            jump_target = mov_val[9:0];\n          end\n          L_CRC", V03),
    "rtl-ticks-read-divider": ("src/pe_core.sv", "L_TICKS:  src_val = {16'd0, tcnt};", "L_TICKS:  src_val = {16'd0, cnt};", V03),
    "rtl-ticks-kept-on-restart": ("src/pe_core.sv", "        stalled <= 1'b0;\n        tcnt <= 16'd0;\n",
                                  "        stalled <= 1'b0;\n", V03),
    "rtl-crc-poly-hi-ignored": ("src/pe_core.sv", "wire [31:0] crc_poly_m = {crc_poly_hi, crc_poly} & crc_mask;",
                                "wire [31:0] crc_poly_m = {16'd0, crc_poly} & crc_mask;", V03),
    "rtl-crc-width-4-bits": ("src/pe_core.sv", "{bus_wdata[15:0], bus_wdata[23], bus_wdata[19:16],",
                             "{bus_wdata[15:0], 1'b0, bus_wdata[19:16],", V03),
    "rtl-crc-host-write-32": ("src/pe_core.sv", "5'h07: crc <= {crc_w[4] ? bus_wdata[31:16] : 16'd0, bus_wdata[15:0]};",
                              "5'h07: crc <= bus_wdata;", V03),
    # the retimed CRC step (src/pe_core.sv crc_eff): each a way the pending step shows
    "rtl-crc-step-new-settings": ("src/pe_core.sv", "(((crc << 1) & crc_mask_q) ^ (crc_fbq ? crc_pm_q : 32'd0))",
                                  "(((crc << 1) & crc_mask) ^ (crc_fbq ? crc_poly_m : 32'd0))", CRC_RETIME),
    "rtl-crc-pend-survives-host-write": ("src/pe_core.sv", "exec && crc_feed && !crc_set && !(host_w && bus_off == 5'h07);",
                                         "exec && crc_feed && !crc_set;", CRC_RETIME),
    "rtl-crc-pend-survives-set": ("src/pe_core.sv", "exec && crc_feed && !crc_set && !(host_w", "exec && crc_feed && !(host_w",
                                  CRC_RETIME),
    "rtl-crc-read-before-step": ("src/pe_core.sv", "L_CRC:    src_val = crc_eff;", "L_CRC:    src_val = crc;", CRC_RETIME),
    "rtl-crc-host-read-before-step": ("src/pe_core.sv", "5'h07: bus_rdata = crc_eff;", "5'h07: bus_rdata = crc;", CRC_RETIME),
    "rtl-crc-feed-reads-register": ("src/pe_core.sv", "wire        crc_fb = crc_eff[crc_w] ^ crc_bit;",
                                    "wire        crc_fb = crc[crc_w] ^ crc_bit;", CRC_RETIME),
    "rtl-id-v02": ("src/pe_chip.sv", "{16'h5045, ID_NB, ID_NC, 8'h03}", "32'h5045_0002", lockstep3("test_registers")),
    "model-table-no-extra-tick": ("tools/pe/sim.py", "        if self.tbl is not None:              # the clock after",
                                  "        if False:              # the clock after", pytest(V03_MODEL)),
    "model-table-word-at-once": ("tools/pe/sim.py", "                else:\n                    core.tbl = tbl[c]",
                                 "                else:\n                    core.osr, core.osr_cnt = tbl[c], 0", pytest(V03_MODEL)),
    "model-crc-poly-hi-ignored": ("tools/pe/sim.py", "        poly = (self.crc_poly_hi << 16) | self.crc_poly",
                                  "        poly = self.crc_poly", pytest(V03_MODEL)),
    "model-ticks-read-after": ("tools/pe/sim.py", "        self.ticks = core.ticks          # the tick counter",
                               "        self.ticks = core.ticks + 1      # the tick counter", pytest(V03_MODEL)),
    "isa-cmpw-imm-low-only": ("tools/pe/isa.py", "    return (((x >> 16) & 3) << 14) | (x & 0x3FFF)",
                              "    return x & 0x3FFF", pytest(V03_MODEL)),
    "asm-not-t-as-always": ("tools/pe/asm.py", "            cond, sel = isa.C_ALWAYS, isa.XC_NT",
                            "            cond, sel = isa.C_ALWAYS, 0", pytest(V03_MODEL)),
    "timing-table-read-one-tick": ("tools/pe/timing.py", "        return (d + int(i == 1 and f == 0), d + int(i == 1))",
                                   "        return d, d", pytest(V03_MODEL)),
    # v0.3 firmware: the 10BASE-T FCS in the engine, the USB device with endpoint 1
    "fw-eth10-tx-fcs-not-reversed": ("firmware/eth10_tx_fcs.pasm",
                                     "    mov osr, ::crc            side 1       ; H  OSR[0] = CRC[31]",
                                     "    mov osr, crc              side 1       ; H", pytest("test/model/test_eth10_fcs.py -k tx_fcs_min")),
    "fw-eth10-tx-fcs-no-preset": ("firmware/eth10_tx_fcs.pasm", "    mov crc, ~null            side 0       ; CRC-32 preset",
                                  "    nop                       side 0", pytest("test/model/test_eth10_fcs.py -k tx_fcs_streamed")),
    "fw-eth10-tx-fcs-31-bits": ("firmware/eth10_tx_fcs.pasm", "    ldi r1, 31                side 0",
                                "    ldi r1, 30                side 0", pytest("test/model/test_eth10_fcs.py -k tx_fcs_min")),
    "fw-eth10-tx-fcs-no-link-reload": ("firmware/eth10_tx_fcs.pasm", "    ldi r1, 9999              side 1       ; back at 16 ms",
                                       "    nop                       side 1       ; back at 16 ms",
                                       pytest("test/model/test_eth10_fcs.py -k 'link_pulse and True'")),
    "fw-usb-ep1-turnaround-one-tick-more": ("firmware/usb_enum_ep1.pasm",
                                            "    flag set F_SENT1               ; got_in's turnaround",
                                            "    flag set F_SENT1        [1]    ; got_in's turnaround",
                                            pytest("test/model/test_usb_enum_ep1.py -k deadlines_static")),
    "fw-eth10-rx-fcs-residue": ("firmware/eth10_rx_fcs.pasm", "    cmp r0, 0xDD7B                ; CMPW, low half",
                                "    cmp r0, 0xDD7A                ; CMPW, low half",
                                pytest("test/model/test_eth10_fcs.py -k good_frames_pass")),
    "fw-usb-ep1-toggle-stuck": ("firmware/usb_enum_ep1.pasm", "    flag tog F_T1                  ; v0.3: the other DATA toggle",
                                "    flag set F_T1                  ; v0.3: the other DATA toggle",
                                pytest("test/model/test_usb_enum_ep1.py -k reports_pins")),
    "fw-usb-ep1-data-as-ep0": ("firmware/usb_enum_ep1.pasm", "    jmp f F_SENT1, ep1_data        ; endpoint 1's DATA",
                               "    nop                            ; endpoint 1's DATA",
                               pytest("test/model/test_usb_enum_ep1.py -k reports_pins")),
    # 080 findings 2-3 (AT): each takes out one check of the fresh-STA receipt
    "flow-sta-verify-skips-run": ("flow/release_receipts.py",
                                  "skipped = sta_recheck(worktree, data, path.parent, allow_absent=True)",
                                  "skipped = []", SLOW48),
    # finish() shares these two checks; only release_check's tests after the receipt run here
    "flow-sta-inputs-not-compared": ("flow/release_receipts.py", "    if inputs != recorded:", "    if False:",
                                     SLOW48_VERIFY),
    "flow-sta-config-not-compared": ("flow/release_receipts.py",
                                     '    if read_json(Path(out) / "config.json") != config:', "    if False:",
                                     SLOW48_VERIFY),
    "flow-sta-final-spef-not-bound": ("flow/release_receipts.py",
                                      "    files[str(final_spef.relative_to(wt))] = digest(final_spef)", "    pass",
                                      SLOW48),
    "flow-sta-archive-if-either-absent": ("flow/release_receipts.py",
                                          'not any(os.path.lexists(step / name) for name in ("state_in.json", "config.json"))',
                                          'not all(os.path.lexists(step / name) for name in ("state_in.json", "config.json"))',
                                          SLOW48),
    "flow-sta-archive-present-unchecked": ("flow/release_receipts.py", "        if changed:", "        if False:", SLOW48),
    "flow-sta-skip-not-printed": ("flow/release_check.py", 'print(f"slow-corner STA receipt, SKIPPED: {check}")',
                                  "pass", SLOW48),
    "flow-sta-skip-not-in-verdict": ("flow/release_check.py",
                                     "(the run's STA inputs are absent)\" if skipped else \"\")",
                                     "(the run's STA inputs are absent)\" if False else \"\")", SLOW48),
    "flow-sta-runs-the-tag": ("flow/sta_rerun.py", '"-w", str(out), image_id,', '"-w", str(out), image,', SLOW48),
    "flow-sta-other-librelane-runs": ("flow/sta_rerun.py", "    if image_version != version:", "    if False:", SLOW48),
    "flow-sta-receipt-version-unchecked": ("flow/release_receipts.py",
                                           '        if version != config["meta"]["librelane_version"]:',
                                           "        if False:", SLOW48),
    "flow-sta-receipt-ran-image-unchecked": ("flow/release_receipts.py",
                                             '        if f" {image_id} python3 -m librelane.steps run --id {STA_STEP_ID} " '
                                             "not in command:", "        if False:", SLOW48),
    "flow-sta-receipt-no-image-id": ("flow/release_receipts.py",
                                     "        if not isinstance(image_id, str) or not re.fullmatch(IMAGE_ID_RE, image_id):",
                                     "        if False:", SLOW48),
    "flow-sta-metric-repeat": ("flow/release_receipts.py", "        if key in found and found[key] != value:",
                               "        if False:", SLOW48),
    # 082 findings 1-3 (AT2)
    "flow-sta-require-flag-ignored": ("flow/release_check.py", '            if a.require_sta_inputs and fresh["skipped"]:',
                                      "            if False:", SLOW48),
    "flow-sta-evidence-no-require-flag": ("flow/release_evidence.py",
                                          '"--sdf-profile", sdf_profile, "--require-sta-inputs"]',
                                          '"--sdf-profile", sdf_profile]', SLOW48),
    "flow-sta-evidence-accepts-skipped": ("flow/release_evidence.py", "    if receipts.SKIPPED_VERDICT in line:",
                                          "    if False:", SLOW48),
    "flow-sta-archive-accepts-skipped-verdict": ("flow/archive_evidence.py",
                                                 '    if receipts.SKIPPED_VERDICT in verdict["verdict"]:',
                                                 "    if False:", SLOW48),
    "flow-sta-archive-accepts-skipped-receipt": ("flow/archive_evidence.py", '        if data.get("skipped"):',
                                                 "        if False:", SLOW48),
    # (the archive trigger's lexists has no mutant: with is_file() there, a directory or
    # dangling link at a step file is a recorded input that is present and not regular,
    # so the next check refuses it; the two are equivalent for every receipt begin writes)
    "flow-sta-archive-absent-is-file": ("flow/release_receipts.py",
                                        "absent = sorted(name for name in recorded if not os.path.lexists(wt / name))",
                                        "absent = sorted(name for name in recorded if not (wt / name).is_file())", SLOW48),
    "flow-sta-archive-irregular-unchecked": ("flow/release_receipts.py", "        if irregular:", "        if False:",
                                             SLOW48),
    "flow-sta-version-not-from-resolved": ("flow/release_receipts.py",
                                           '    if plan.get("librelane_version") != run_version:', "    if False:", SLOW48),
    "flow-sta-archive-netlist-unchecked": ("flow/release_receipts.py",
                                           "        changed += [name for name in netlists if recorded[name] != digest(final_nl)]",
                                           "        pass", SLOW48),
    "flow-sta-verify-error-unnamed": ("flow/release_receipts.py", '        raise ValueError(f"{path}: {e}") from e',
                                      "        raise", SLOW48),
    # 092 (BA): each takes out one release gate or one check of the clock/reset receipt
    "flow-gate-timing-not-called": ("flow/release_check.py",
                                    "problems, notes = gates.timing_check_failures(wt, checks_dir)",
                                    "problems, notes = [], []", GATES),
    "flow-gate-pulse-from-signoff": ("flow/release_gates.py",
                                     'source = pulse if kind == "min_pulse_width" else signoff', "source = signoff",
                                     GATES),
    "flow-gate-no-check-accepted": ("flow/release_gates.py", "                if kind in NO_CHECK_EXCEPTIONS:",
                                    "                if True:", GATES),
    "flow-gate-violators-ignored": ("flow/release_gates.py", "if violated(body) or slacks(bad) or violated(bad):",
                                    "if violated(body):", GATES),
    "flow-gate-sram-pins-unchecked": ("flow/release_gates.py", "        for pin in pins:", "        for pin in []:",
                                      GATES),
    "flow-gate-own-report-unchecked": ("flow/release_gates.py", "        elif violated(own):", "        elif False:",
                                       GATES),
    "flow-gate-own-report-optional": ("flow/release_gates.py", "        if own is None:", "        if False:", GATES),
    "flow-gate-no-receipt-accepted": ("flow/release_gates.py", "    if checks_dir is None:\n        failures.append(",
                                      "    if checks_dir is None:\n        return failures, notes\n        failures.append(",
                                      GATES),
    "flow-gate-stripe-warnings-ignored": ("flow/release_gates.py", "        if reason is None:", "        if False:",
                                          GATES),
    "flow-gate-stripes-not-called": ("flow/release_check.py", "lambda: gates.stripes_failures(wt, sram)",
                                     "lambda: ([], [])", GATES),
    "flow-gate-stripes-unfinished": ("flow/release_gates.py", '        if not re.search(rf"^\\[INFO\\] {net}: tidy: ", text, re.M):',
                                     "        if False:", GATES),
    "flow-gate-region-unchecked": ("flow/release_gates.py", "        elif min(regions[inst]) < 1:", "        elif False:",
                                   GATES),
    "flow-gate-macro-not-called": ("flow/release_check.py", "lambda: gates.macro_power_failures(wt)",
                                   "lambda: ([], [])", GATES),
    "flow-gate-macro-half": ("flow/release_gates.py", "missing = [half for half, n in counts.items() if n == 0]",
                             "missing = []", GATES),
    "flow-gate-macro-short": ("flow/release_gates.py", "                if shorts:", "                if False:", GATES),
    "flow-gate-macro-logical": ("flow/release_gates.py",
                                'if (inst, pin) not in conns and ("*", pin) not in conns:', "if False:", GATES),
    "flow-gate-macro-rule": ("flow/release_gates.py", "                if len(set(nets_for)) != 1:",
                             "                if not nets_for:", GATES),
    "flow-gate-archive-skips-live": ("flow/release_gates.py",
                                     '    return not any(os.path.lexists(step / name) for name in ("state_in.json", "config.json"))',
                                     "    return True", GATES),
    "flow-gate-skip-not-in-verdict": ("flow/release_check.py",
                                      '{receipts.GATES_SKIPPED_VERDICT}" if gate_skipped else "")',
                                      '{receipts.GATES_SKIPPED_VERDICT}" if False else "")', GATES),
    "flow-gate-require-ignores-gates": ("flow/release_check.py", "    if a.require_sta_inputs and gate_skipped:",
                                        "    if False:", GATES),
    "flow-gate-evidence-accepts-skipped": ("flow/release_evidence.py",
                                           "    if receipts.GATES_SKIPPED_VERDICT in line:", "    if False:", GATES),
    "flow-gate-archive-accepts-skipped": ("flow/archive_evidence.py",
                                          '    if receipts.GATES_SKIPPED_VERDICT in verdict["verdict"]:',
                                          "    if False:", GATES),
    "flow-gate-archive-no-checks": ("flow/archive_evidence.py", '    if kinds.count("checks") != 1:', "    if False:",
                                    GATES),
    "flow-checks-sdc-unchecked": ("flow/release_receipts.py",
                                  '    if removed != plan["sdc_removed"] or (Path(out) / "pulse/pulse.sdc").read_text() != text:',
                                  "    if False:", GATES),
    "flow-checks-config-unchecked": ("flow/release_receipts.py",
                                     '        if read_json(Path(out) / name / "config.json") != config:',
                                     "        if False:", GATES),
    "flow-checks-inputs-unchecked": ("flow/release_receipts.py",
                                     "    differ = sorted(n for n in set(now) | set(recorded) if now.get(n) != recorded.get(n))",
                                     "    differ = []", GATES),
    "flow-checks-tcl-unchecked": ("flow/release_receipts.py", '            if digest(d / tcl) != plan["tcl"][name]:',
                                  "            if False:", GATES),
    "flow-checks-image-unchecked": ("flow/release_receipts.py",
                                    '            if " ".join(["", ran, "python3 -m librelane.steps run --id", STA_STEP_ID, ""]) '
                                    "not in first:", "            if False:", GATES),
    "flow-checks-verify-skips-run": ("flow/release_receipts.py",
                                     "skipped = checks_recheck(worktree, data, path.parent, allow_absent=True)",
                                     "skipped = []", GATES),
    "flow-checks-pulse-keeps-exceptions": ("flow/release_receipts.py", "    return PULSE_SDC_PREAMBLE + text, named",
                                           "    return text, named", GATES),
    # 092b: 092's findings 1, 4, 5, 6
    "flow-checks-preamble-one-command": ("flow/release_receipts.py",
                                         'PATH_EXCEPTIONS = ("set_max_delay", "set_min_delay", "set_false_path", '
                                         '"set_multicycle_path")', 'PATH_EXCEPTIONS = ("set_max_delay",)', GATES),
    "flow-gate-clock-coverage-unchecked": ("flow/release_gates.py", "                if unchecked:",
                                           "                if False:", GATES),
    "flow-gate-pulse-table-unchecked": ("flow/release_gates.py", "            if violated(table):",
                                        "            if False:", GATES),
    "flow-gate-corner-header-unchecked": ("flow/release_gates.py", '            if f"corner {corner}" not in found:',
                                          "            if False:", GATES),
    "flow-gate-stale-tcl-accepted": ("flow/release_check.py", "            if stale:", "            if False:", GATES),
    "flow-ship-generator-unchecked": ("flow/release_check.py", "            if rc != 0:", "            if False:", GATES),
    "flow-ship-generator-a-layout-input": ("flow/build_manifest.py", "            if path == GENERATOR:",
                                           "            if False:", GATES),
    "flow-ship-plugin-named-unbound": ("flow/build_manifest.py",
                                       "    todo += [name for name in re.findall(PLUGIN_NAMED_RE, text)",
                                       "    todo += [name for name in []", GATES),
    # 092c: 092b's finding 1 (an unclocked register, sta:: names) and its 4 surviving mutants
    "flow-gate-unclocked-unchecked": ("flow/release_gates.py", "                if unclocked:",
                                      "                if False:", GATES),
    "flow-gate-all-registers-unchecked": ("flow/release_gates.py",
                                          "                lost = [pin for pin in everything if pin not in checked]",
                                          "                lost = []", GATES),
    "flow-gate-all-registers-optional": ("flow/release_gates.py", "            if everything is None:",
                                         "            if False:", GATES),
    "flow-gate-regs-section-optional": ("flow/release_gates.py", "        if not registers or table is None:",
                                        "        if table is None:", GATES),
    "flow-gate-violated-row-dropped": ("flow/release_gates.py", r'\s+-?[\d.]+ \((?:MET|VIOLATED)\)", re.M)',
                                       r'\s+-?[\d.]+ \((?:MET)\)", re.M)', GATES),
    "flow-checks-rerun-cpus-dropped": ("flow/check_rerun.py",
                                       'limit = ["--cpus", f"{a.cpus:g}"] if a.cpus else []', "limit = []", GATES),
    "flow-checks-preamble-proc-renamed": ("flow/release_receipts.py",
                                          '"    proc ::$protoemu_pulse_cmd {args} {}\\n"',
                                          '"    proc ::${protoemu_pulse_cmd}_off {args} {}\\n"', GATES),
    "flow-checks-preamble-no-sta": ("flow/release_receipts.py",
                                    '"    if {[namespace exists ::sta]} { proc ::sta::$protoemu_pulse_cmd {args} {} }\\n"',
                                    '""', GATES),
    "flow-checks-rerun-runs-the-tag": ("flow/check_rerun.py", '"-w", str(d), image_id,', '"-w", str(d), image,',
                                       GATES),
    "flow-ship-not-compared": ("flow/release_check.py", '            failures += [f"shipping build: {p}" for p in problems]',
                               "            pass", GATES),
    "flow-ship-scripts-unbound": ("flow/build_manifest.py", "    for name in executed_scripts(root):",
                                  "    for name in []:", GATES),
    "flow-ship-sourced-unfollowed": ("flow/build_manifest.py",
                                     "            todo += re.findall(TCL_SOURCE_RE, path.read_text(), re.M)",
                                     "            pass", GATES),
    "flow-ship-info-unbound": ("flow/build_manifest.py", "    if (root / INFO).is_file():", "    if False:", GATES),
    "flow-ship-gds-raw": ("flow/build_manifest.py", "            data[i + 4:i + length] = bytes(length - 4)",
                          "            pass", GATES),
    "flow-ship-evidence-unbound": ("flow/release_evidence.py",
                                   '    cmd += ["--shipping-root", str(shipping or validation)]', "    pass", GATES),
    # The line unit at 3 cores (docs/isa.md §4.7). Receive, Manchester: the locking window, the
    # loop's gain, rounding and sign, the frame end, the edge's age, the first edge's phase
    "rtl-line-manch-window-never-wide": ("src/pe_line.sv", "m_e >= -(mn < 6'd32 ? m_wide : m_win);", "m_e >= -m_win;",
                                         LINE_RANDOM),
    "rtl-line-manch-gain-never-finest": ("src/pe_line.sv", "mn < 6'd24 ? 3'd4 : 3'd5;", "3'd4;", LINE_JITTER),
    "rtl-line-manch-loop-no-rounding": ("src/pe_line.sv",
                                        "wire signed [20:0] m_r = (m_e + (21'sd1 <<< (m_g - 3'd1))) >>> m_g;",
                                        "wire signed [20:0] m_r = m_e >>> m_g;", LINE_JITTER),
    "rtl-line-manch-loop-sign": ("src/pe_line.sv", "n_q = m_q - m_bit - m_r;", "n_q = m_q - m_bit + m_r;", ETH_RX),
    "rtl-line-manch-end-a-full-bit": ("src/pe_line.sv", "wire signed [20:0] m_end  = {3'd0, p12, 6'd0};",
                                      "wire signed [20:0] m_end  = {2'd0, p12, 7'd0};", LINE_JITTER),
    "rtl-line-manch-edge-age": ("src/pe_line.sv", "wire signed [20:0] m_age = edge1 ? 21'sd96 : 21'sd32;",
                                "wire signed [20:0] m_age = 21'sd32;", ETH_RX),
    "rtl-line-manch-start-phase": ("src/pe_line.sv", "n_q = m_age - m_bit; ", "n_q = m_age - m_end; ", ETH_RX),
    # receive, NRZ/NRZI: the decoding, SE0, the quiet limit, a stuff error, the run at a frame's start
    "rtl-line-nrzi-rx-inverted": ("src/pe_line.sv", "deliver(nrzi ? (rx == rlast) : rx);",
                                  "deliver(nrzi ? (rx != rlast) : rx);", USB_FS),
    "rtl-line-se0-ignores-rxn": ("src/pe_line.sv", "if (diff && !rx && !rxn) begin", "if (diff && !rx) begin", USB_FS),
    "rtl-line-quiet-limit-short": ("src/pe_line.sv", "{1'b0, k} + 4'd2 : 4'd8", "{1'b0, k} + 4'd1 : 4'd8", USB_FS),
    "rtl-line-rx-stuff-error-ignored": ("src/pe_line.sv", "if (bit_in != (ones ? 1'b0 : !n_rrunbit)) begin",
                                        "if (1'b0) begin", LINE_RANDOM),
    "rtl-line-rx-run-kept": ("src/pe_line.sv", "          n_rrun = 3'd0;\n          n_rrunv = 1'b0;\n", "", LINE_RANDOM),
    # the receive queue and IN LINE: overflow, the pending end and what clears it
    "rtl-line-no-overflow-flag": ("src/pe_line.sv", "if (new_v && rcount >= 6'd32) ovf <= 1'b1;",
                                  "if (1'b0) ovf <= 1'b1;", LINE_RANDOM),
    "rtl-line-end-cleared-by-any-take": ("src/pe_line.sv", "else if (take && in_ok && in_t) end_pend <= 1'b0;",
                                         "else if (take && in_ok) end_pend <= 1'b0;", LINE_TAKES),
    "rtl-line-end-without-t": ("src/pe_line.sv", "in_k = rcount;\n        in_t = 1'b1;",
                               "in_k = rcount;\n        in_t = 1'b0;", LINE_TAKES),
    # transmit: the codes, the symbol time's fraction, the send order, END 1's idle bit and END 2's
    # levels (the random lockstep's 40 seeds end no frame with END 2, and never make the push below)
    "rtl-line-nrzi-tx-inverted": ("src/pe_line.sv", "if (!b) n_level = !n_level;", "if (b) n_level = !n_level;", USB_FS),
    "rtl-line-manch-tx-inverted": ("src/pe_line.sv", "            n_half = 1'b0;\n            n_level = !b;",
                                   "            n_half = 1'b0;\n            n_level = b;", LINE_ENDINGS),
    "rtl-line-tx-fraction-ignored": ("src/pe_line.sv",
                                     "n_tcnt = {8'd0, div[15:8]} - 16'd1 + {15'd0, fs[8]};\n        if (ending",
                                     "n_tcnt = {8'd0, div[15:8]} - 16'd1;\n        if (ending", LINE_ENDINGS),
    "rtl-line-tx-msb-first-ignored": ("src/pe_line.sv", "wire [5:0] head_idx = e_msb0 ? e_n0 - 6'd1 - e_pos : e_pos;",
                                      "wire [5:0] head_idx = e_pos;", LINE_ENDINGS),
    "rtl-line-no-eop-idle-bit": ("src/pe_line.sv", "if (endm == 2'd1 && !eop_idle) begin", "if (1'b0) begin", LINE_ENDINGS),
    "rtl-line-end2-levels": ("src/pe_line.sv", "end else if (endm == 2'd2) begin\n            n_level = 1'b1;",
                             "end else if (endm == 2'd2) begin\n            n_level = 1'b0;", LINE_ENDINGS),
    # an entry queued in the clock the queue's last entry ends: it is the head
    "rtl-line-push-slot": ("src/pe_line.sv", "if (e_cnt1 == 2'd0) begin", "if (e_cnt == 2'd0) begin", LINE_PUSH),
    # The host port at 3 cores, through the pins (docs/isa.md §6.1): the address increment of
    # writes, snapshots and commits, quad mode, the two words fetched ahead, a word committed
    # at its last bit, a transaction selected across reset. test.py's five host-port tests let
    # the three judged by test_hostport_edges.py through.
    # (CS_n rising without its cancel has no mutant here: the next transaction's address
    # cancels instead, one clk later and inside the timing contract, so the pins show nothing;
    # formal/hostport_mutants.py's cs-rise-no-cancel is killed by the proof.)
    "rtl-hostport-write-fixed-increments": ("src/pe_hostport.sv",
                                            "bus_wdata <= w_hold;\n        bus_addr <= snap_addr;\n"
                                            "        snap_addr <= snap_addr + {15'd0, c_inc};",
                                            "bus_wdata <= w_hold;\n        bus_addr <= snap_addr;\n"
                                            "        snap_addr <= snap_addr + 16'd1;", HOST_ID),
    "rtl-hostport-read-fixed-increments": ("src/pe_hostport.sv",
                                           "snap_addr <= snap_addr + {15'd0, c_inc};\n"
                                           "        outstanding <= outstanding + 2'd1;",
                                           "snap_addr <= snap_addr + 16'd1;\n"
                                           "        outstanding <= outstanding + 2'd1;", HOST_FAST),
    "rtl-hostport-commit-never-increments": ("src/pe_hostport.sv", "        com_addr <= com_addr + {15'd0, c_inc};\n", "",
                                             top("test_read_across_a_fifo_address", HOST_EDGES)),
    "rtl-hostport-stale-commit-address": ("src/pe_hostport.sv", "        snap_addr <= a_hold;\n        com_addr <= a_hold;",
                                          "        snap_addr <= a_hold;", HOST_FAST),
    "rtl-hostport-one-word-ahead": ("src/pe_hostport.sv",
                                    "need_snap <= outstanding == 2'd0;      // after the first, fetch the second",
                                    "need_snap <= 1'b0;", HOST_ID),
    "rtl-hostport-read-commit-early": ("src/pe_hostport.sv",
                                       "if (phase == PH_DATA && cnt == word_len) begin\n        if (rd) r_tog <= !r_tog;",
                                       "if (phase == PH_DATA && cnt == word_len - {5'd0, rd}) begin\n"
                                       "        if (rd) r_tog <= !r_tog;",
                                       top("test_read_cut_before_the_last_bit", HOST_EDGES)),
    "rtl-hostport-quad-nibble-reversed": ("src/pe_hostport.sv", "wire [31:0] sh_n4 = {sh[27:0], io_in};",
                                          "wire [31:0] sh_n4 = {sh[27:0], io_in[0], io_in[1], io_in[2], io_in[3]};",
                                          HOST_FAST),
    "rtl-hostport-quad-without-enable": ("src/pe_hostport.sv", "(cmd_n[7:4] == 4'h4 && quad_en)", "(cmd_n[7:4] == 4'h4)",
                                         HOST_FAST),
    "rtl-hostport-quad-pins-in-1bit-read": ("src/pe_hostport.sv", "phase == PH_DATA && rd && quad;",
                                            "phase == PH_DATA && rd;", top("test_uo_pins_in_each_read_phase", HOST_EDGES)),
    "rtl-hostport-reset-skips-rearm": ("src/pe_hostport.sv", "else if (&cs_s) host_ready <= 1'b1;",
                                       "else host_ready <= 1'b1;", top("test_host_reset_aborts_selected_transaction")),
    # Substantive RTL mutants across pe_fifo, pe_cg, pe_imem, project.v, and pe_core execution paths (3 cores)
    "rtl-fifo-push-ignores-full": ("src/pe_fifo.sv", "wire do_push = push && !cnt[LOG2];",
                                   "wire do_push = push;", lockstep3("test_fifo_races")),
    "rtl-fifo-clear-ignored": ("src/pe_fifo.sv", "end else if (clear) begin",
                               "end else if (1'b0) begin", LINE_RANDOM),
    "rtl-fifo-head2-is-head": ("src/pe_fifo.sv", "assign head2 = ent[rd + 1'b1];",
                               "assign head2 = ent[rd];", HOST_FAST),
    "rtl-cg-ignores-enable": ("src/pe_cg.sv", "assign gclk = clk & en_l;",
                              "assign gclk = clk;", lockstep3("test_registers")),
    "rtl-latch-always-transparent": ("src/pe_cg.sv", "always @(*) if (en) r = d;",
                                     "always @(*) r = d;", lockstep3("test_fifo_races")),
    "rtl-imem-bank-decode-ignored": ("src/pe_imem.sv", ".we(we && waddr[9:8] == b),",
                                     ".we(we),", LINE_RANDOM),
    "rtl-imem-sram-addr-ignores-we": ("src/pe_imem.sv", ".A_ADDR(we ? waddr : raddr),",
                                      ".A_ADDR(raddr),", LINE_RANDOM),
    "rtl-top-quad-uo-mux": ("src/project.v", "assign uo_out[6:4] = io_oe ? io_out[2:0] : chip_uo[6:4];",
                            "assign uo_out[6:4] = chip_uo[6:4];", HOST_FAST),
    "rtl-top-ui-pin0-dropped": ("src/project.v", ".ui_in(ui_in[4:0]),",
                                ".ui_in({ui_in[4:1], 1'b0}),", top("test_uart_rx")),
    "rtl-core-alu-borrow": ("src/pe_core.sv", "3'd1, 3'd7: alu_res = {(alu_a < alu_s), alu_a - alu_s};",
                            "3'd1, 3'd7: alu_res = {(alu_a <= alu_s), alu_a - alu_s};", LINE_RANDOM),
    "rtl-core-clkdiv-no-frac": ("src/pe_core.sv",
                                "wire [15:0] cnt_next = tick ? (div_int - 16'd1 + {15'd0, fsum[8]}) : (cnt - 16'd1);",
                                "wire [15:0] cnt_next = tick ? (div_int - 16'd1) : (cnt - 16'd1);", LINE_RANDOM),
    "rtl-core-sideset-always-en": ("src/pe_core.sv", "wire        side_en = side_opt ? sd[7] : 1'b1;",
                                   "wire        side_en = 1'b1;", LINE_RANDOM),
    "rtl-core-shifter-in-dir": ("src/pe_core.sv", "wire        shr = is_in ? in_shr : out_shr;",
                                "wire        shr = out_shr;", LINE_RANDOM),
    "rtl-core-wait-timeout-wins": ("src/pe_core.sv", "        if (wbase) begin",
                                   "        if (wbase && !(w_to && w_tr == 16'd0)) begin", lockstep3("test_wait_diff")),
    "rtl-core-bank-check-ignored": ("src/pe_core.sv", "wire        bank_ok = pc[9:8] == IDX;",
                                    "wire        bank_ok = 1'b1;", lockstep3("test_registers")),
}


def result(work, cmd):
    """Only an executed test's failure kills a mutant. Missing XML, collection
    errors, compilation failures and empty selections are infrastructure errors.
    """
    xml = work / ("test/m.xml" if cmd.startswith("cd test") else "m.xml")
    xml.unlink(missing_ok=True)
    rc = subprocess.run(cmd, shell=True, cwd=work, env=os.environ).returncode
    if not xml.exists():
        return "INFRASTRUCTURE (no fresh test results)"
    try:
        cases = ET.parse(xml).findall(".//testcase")
    except ET.ParseError:
        return "INFRASTRUCTURE (invalid test results)"
    if not cases or any(c.find("error") is not None for c in cases):
        return "INFRASTRUCTURE (test collection/execution error)"
    failed = [c.get("name", "?") for c in cases if c.find("failure") is not None]
    if failed:
        return "killed: " + ", ".join(failed)
    if rc != 0 or not any(c.find("skipped") is None for c in cases):
        return "INFRASTRUCTURE (runner failed or no tests executed)"
    return "pass"


def source_files(root):
    files = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"], cwd=root,
                           capture_output=True, text=True, check=True).stdout.splitlines()
    return [f for f in files if (root / f).is_file()]


def snapshot(scratch):
    """Copy the checkout (tracked and new files) once: every baseline and mutant
    starts from this copy, so edits made while the run goes on don't leak in."""
    work = pathlib.Path(scratch) / "candidate"
    work.mkdir()
    files = source_files(ROOT)
    for name in files:
        (work / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / name, work / name)
    return work, files


def run(name, scratch, baselines, candidate, files):
    path, old, new, cmd = MUTANTS[name]
    work = pathlib.Path(tempfile.mkdtemp(prefix=f"{name}-", dir=scratch))
    tar = subprocess.Popen(["tar", "cf", "-", "--", *files], cwd=candidate, stdout=subprocess.PIPE)
    subprocess.run(["tar", "xf", "-"], cwd=work, stdin=tar.stdout, check=True)
    if tar.wait() != 0:
        return "INFRASTRUCTURE (source copy failed)"
    f = work / path
    src = f.read_text()
    if src.count(old) != 1:
        return "STALE (mutation site not found)"
    if cmd not in baselines:
        baseline = result(work, cmd)
        baselines[cmd] = baseline
        log = work / ("test/m.log" if cmd.startswith("cd test") else "m.log")
        if log.exists():
            log.rename(log.with_name("baseline.log"))
        xml = work / ("test/m.xml" if cmd.startswith("cd test") else "m.xml")
        if xml.exists():
            xml.rename(xml.with_name("baseline.xml"))
    if baselines[cmd] != "pass":
        return "BASELINE FAILED: " + baselines[cmd]
    f.write_text(src.replace(old, new))
    t = time.time()
    status = result(work, cmd)
    return f"{'SURVIVED' if status == 'pass' else status} ({time.time() - t:.0f} s)"


def select(patterns):
    """Mutant names for shell-style patterns; a pattern that matches none is an error."""
    names = []
    for pattern in patterns:
        hit = fnmatch.filter(MUTANTS, pattern)
        if not hit:
            sys.exit(f"no mutant matches {pattern!r}")
        names += hit
    return names


def main(names):
    scratch = tempfile.mkdtemp(prefix="protoemu-mutants-")
    bad = 0
    baselines = {}
    candidate, files = snapshot(scratch)
    for name in names or MUTANTS:
        r = run(name, scratch, baselines, candidate, files)
        bad += not r.startswith("killed")
        print(f"{name:32s} {r}", flush=True)
    print(f"{len(names or MUTANTS) - bad} of {len(names or MUTANTS)} mutants killed (scratch: {scratch})")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main(select(sys.argv[1:]))
