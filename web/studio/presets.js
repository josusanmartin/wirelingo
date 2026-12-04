/* Built from real Wirelingo repository firmware (firmware/*.pasm & docs/cold-bmc8/).
 * Zero fetch() calls — works identically over file:// and HTTP.
 */
"use strict";
window.WIRELINGO_STUDIO_PRESETS = Object.freeze([
  {
    "id": "uart_loopback",
    "title": "UART 8N1 TX + RX (2-Core Loopback)",
    "shortTitle": "UART 8N1 Loopback",
    "category": "2-Core Serial",
    "badge": "2 Cores \u00b7 18w",
    "description": "Real firmware/uart_tx.pasm (Core 0) streams 8N1 bytes 'W','L','!','3' on uo0 wired externally to ui0, where firmware/uart_rx.pasm (Core 1) mid-bit samples and pushes exact decoded bytes into Core 1 RX FIFO.",
    "expectedNote": "Core 1 RX FIFO decodes 0x57 0x4C 0x21 0x33 ('WL!3'), Flags = 0 (zero framing errors).",
    "maxCycles": 820,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 256,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 0
    },
    "wires": [
      {
        "from": "uo0",
        "to": "ui0"
      }
    ],
    "uioTies": [],
    "stimulus": [],
    "channels": [
      {
        "id": "uo0",
        "label": "uo0 \u00b7 UART TX (C0)",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "ui0",
        "label": "ui0 \u00b7 UART RX (wire)",
        "kind": "ui",
        "bit": 0,
        "color": "#60a5fa"
      },
      {
        "id": "flags",
        "label": "F0..7 \u00b7 Framing Err",
        "kind": "bus",
        "field": "flags",
        "color": "#f59e0b"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (uart_tx)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      },
      {
        "id": "pc1",
        "label": "Core 1 PC (uart_rx)",
        "kind": "pc",
        "core": 1,
        "color": "#818cf8"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "uart_tx.pasm",
        "source": "; UART transmitter, 8N1, LSB first. 8 ticks per bit: CLKDIV = f_clk / (8 * baud).\n; Pins: side-set pin = TX (also OUT pin). Push one byte per TX FIFO word.\n;\n; Timing annotations (python -m pe.timing firmware/uart_tx.pasm; docs/timing-check.md).\n; The TX pin changes when `ldi side 0` runs (start bit), when `out pins` completes\n; (data bits) and when `pull` is first attempted (side-set acts on every attempt:\n; stop bit). Each bit must last exactly 8 ticks.\n; @assume clkdiv=52.083                          ; 115200 baud at 48 MHz (fractional)\n; @deadline start_bit from=start to=bit min=8 max=8 unit=tick \"start bit\"\n; @deadline data_bit from=bit to=bit avoid=stop min=8 max=8 unit=tick \"bit to bit inside a byte\"\n; @deadline last_bit from=bit to=stop.enter avoid=bit min=8 max=8 unit=tick \"bit 7 to the stop bit\"\n; @deadline frame from=start to=stop.enter min=72 max=72 unit=tick \"start + 8 data bits\"\n; @deadline stop_bit from=stop.enter to=start min=8 unit=tick \"stop bit (and idle: as long as the FIFO is empty)\"\n.program uart_tx\n.side_set 1 opt\n.shift_out right\n.wrap_target\n    pull block          side 1 [7]  ; stop bit / idle high, stall until data   @point stop\n    ldi r0, 7           side 0 [7]  ; start bit, 8 ticks                       @point start\nbitloop:\n    out pins, 1                     ; data bit                                 @point bit\n    jmp r0--, bitloop          [6]  ; 8 ticks per bit\n.wrap\n",
        "defines": {},
        "overrides": {
          "clkdiv": 2,
          "outPins": [
            8,
            1
          ],
          "sidePins": 8
        },
        "initRegs": {},
        "crc": null,
        "txFifo": [
          "0x57",
          "0x4C",
          "0x21",
          "0x33"
        ]
      },
      {
        "id": 1,
        "enabled": true,
        "label": "uart_rx.pasm",
        "source": "; UART receiver, 8N1, LSB first. 8 ticks per bit: CLKDIV = f_clk / (8 * baud).\n; IN_BASE = RX pin (JMP/WAIT use absolute pin RX, passed as a define).\n; Each byte arrives in RXF [7:0]. A framing error (stop bit low) sets flag F0;\n; the byte has already been pushed by then, so the host should treat the bytes\n; around an F0 as suspect.\n;\n; Timing (D = the tick the start-bit WAIT completes, at most a tick after the\n; falling edge): data bits are sampled at D+12, D+20, ..., D+68, the stop bit at\n; D+76. The byte is pushed during the stop bit, so a good stop bit returns to\n; the start-bit WAIT at D+77. In the selected +3 % true-baud regression it\n; can rearm 9 clocks after the next physical START (docs/uart-rx-timing.md).\n; The start bit is read again at D+4, its middle: a low pulse that is over by\n; then is a glitch, not a frame, and the receiver goes back to the WAIT with\n; nothing pushed and no flag (docs/fault-testing.md, finding 1).\n; The WAIT is on the level, not the edge: arriving just after\n; a start edge, an edge WAIT would miss it (its first attempt only samples).\n.program uart_rx\n.shift_in right\n    wait 1 pin RX                   ; once: the line idles high (a virtual pin starts low)\n.wrap_target\nstart:\n    wait 0 pin RX              [3]  ; start bit: D, D+1..3\n    jmp pin RX, start               ; D+4  mid-bit: high again is a glitch, no frame\n    ldi r0, 7                  [6]  ; D+5..11\nbitloop:\n    in pins, 1                      ; D+12 + 8k\n    jmp !r0, last                   ;  +1\n    sub r0, 1                       ;  +2\n    jmp bitloop                [4]  ;  +3..7\nlast:\n    in null, 24                     ; D+70  right-align the byte\n    push block                      ; D+71\n    nop                        [3]  ; D+72..75\n    jmp pin RX, start               ; D+76  stop bit high: next byte\n    flag set 0                      ; framing error / break\n    wait 1 pin RX\n.wrap\n",
        "defines": {
          "RX": 16
        },
        "overrides": {
          "clkdiv": 2,
          "inPins": 16
        },
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "spi_mode0",
    "title": "SPI Mode 0 Master (CS_n, SCK, MOSI/MISO)",
    "shortTitle": "SPI Mode 0 Master",
    "category": "Synchronous Serial",
    "badge": "1 Core \u00b7 11w",
    "description": "Real firmware/spi_master_preloaded_once.pasm on Core 0 drives active-low CS_n (uo2), Mode-0 SCK (uo1), and MSB-first MOSI (uo0) with uo0 \u2192 ui0 MISO loopback, auto-pushing received bytes into RX FIFO.",
    "expectedNote": "Core 0 shifts 0xA5, 0x3C, 0xF0 (24 bits) inside CS_n low frame, halts cleanly, and RX FIFO reads back 0xA5, 0x3C, 0xF0.",
    "maxCycles": 420,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 1024,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 0,
      "9": 0,
      "10": 0
    },
    "wires": [
      {
        "from": "uo0",
        "to": "ui0"
      }
    ],
    "uioTies": [],
    "stimulus": [],
    "channels": [
      {
        "id": "uo2",
        "label": "uo2 \u00b7 SPI CS_n",
        "kind": "uo",
        "bit": 2,
        "color": "#f472b6"
      },
      {
        "id": "uo1",
        "label": "uo1 \u00b7 SPI SCK",
        "kind": "uo",
        "bit": 1,
        "color": "#fbbf24"
      },
      {
        "id": "uo0",
        "label": "uo0 \u00b7 SPI MOSI",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "ui0",
        "label": "ui0 \u00b7 SPI MISO (loop)",
        "kind": "ui",
        "bit": 0,
        "color": "#60a5fa"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (spi_once)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "spi_master_preloaded_once.pasm",
        "source": "; Headerless one-shot mode0 SPI, core0: caller writes R0=8*N-1, R1=N%4\n; while disabled/empty, then preloads ceil(N/4) high-aligned payload words.\n; 1..32 bytes fit depth8 with no FIFO header; partial RX is low-aligned.\n; Restart retains R0/R1 but clears OSR/ISR counters; HALT follows CS release.\n; Startup ISR-clear delay adds 2 ticks without a word: at div3 it prevents\n; CS asserting during the trailing host start call (SCK8, setup/hold4/gap8).\n; Native regression covers mode0/div3/sync/peer-launch2 and two paid rearmed32B\n; frames. Other host speeds need their own startup/hold/wait qualification.\n; Final CS hold is 1 tick (3 clocks at div3), not Atlas's4-clock requirement.\n; Caller must wait/drain/check HALT/no fault/empty STATUS/idle POUT before\n; disabling and rearming; never silently clear unexpected FIFO contents.\n.program spi_preloaded_once\n.side_set 1\n.shift_out left autopull WORD_BITS\n.shift_in left autopush WORD_BITS\n.wrap_target\nframe:\nfirst_payload:\n    pull block             side CPOL\n    mov isr, null          side CPOL [2]\n    pin CS, lo             side CPOL\nbit:\n    out pins, 1            side CPOL [1]\nsample:\n    in pins, 1             side (1-CPOL)\n    jmp r0--, bit          side (1-CPOL)\n    jmp !r1, finish        side (1-CPOL)\ntail:\n    push block             side (1-CPOL)\nfinish:\n    nop                    side CPOL\n    pin CS, hi             side CPOL\n    halt                   side CPOL\n.wrap\n\n",
        "defines": {
          "WORD_BITS": 8,
          "CPOL": 0,
          "CS": 10
        },
        "overrides": {
          "clkdiv": 4,
          "outPins": [
            8,
            1
          ],
          "sidePins": 9,
          "inPins": 16
        },
        "initRegs": {
          "r0": 23,
          "r1": 0
        },
        "crc": null,
        "txFifo": [
          "0xA5000000",
          "0x3C000000",
          "0xF0000000"
        ]
      },
      {
        "id": 1,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "i2c_2core",
    "title": "I\u00b2C Controller + Autonomous Target (Open-Drain)",
    "shortTitle": "I\u00b2C 2-Core Open-Drain",
    "category": "2-Core Open-Drain",
    "badge": "2 Cores \u00b7 177w",
    "description": "Real firmware/i2c_master.pasm (Core 0 on open-drain uio0/1) talks over wired-AND pull-up SDA/SCL jumpers to firmware/i2c_device.pasm (Core 1 on uio2/3, 7-bit addr 0x50): START \u2192 WRITE 0xAB \u2192 Repeated START \u2192 Clock-Stretched READ 0xBE \u2192 STOP!",
    "expectedNote": "C0 RX: [0, 0, 0 (3 ACKs), 0xBE (read byte)]. C1 RX: [0x1A0, 0x2AB, 0x1A1, 0x300, 0x500, 0x400]. High-Z segments shown dashed in orange!",
    "maxCycles": 2000,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 15,
    "odMask": 15,
    "pinOutInit": 15,
    "pinOeInit": 0,
    "pinOwners": {
      "0": 0,
      "1": 0,
      "2": 1,
      "3": 1
    },
    "wires": [],
    "uioTies": [
      [
        0,
        2
      ],
      [
        1,
        3
      ]
    ],
    "stimulus": [],
    "channels": [
      {
        "id": "uio0",
        "label": "uio0 \u00b7 SDA Master (OD)",
        "kind": "uio",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "uio1",
        "label": "uio1 \u00b7 SCL Master (OD)",
        "kind": "uio",
        "bit": 1,
        "color": "#fbbf24"
      },
      {
        "id": "uio2",
        "label": "uio2 \u00b7 SDA Target (OD)",
        "kind": "uio",
        "bit": 2,
        "color": "#a78bfa"
      },
      {
        "id": "uio3",
        "label": "uio3 \u00b7 SCL Target (stretch)",
        "kind": "uio",
        "bit": 3,
        "color": "#f472b6"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (i2c_master)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      },
      {
        "id": "pc1",
        "label": "Core 1 PC (i2c_device)",
        "kind": "pc",
        "core": 1,
        "color": "#818cf8"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "i2c_master.pasm",
        "source": "; I2C master using open-drain pins (OD_MASK) with clock-stretching support.\n; Ticks per data bit: 4 + LOW_EXTRA low, 4 + HIGH_EXTRA high. The source's\n; defaults are the Standard-mode preset: at CLKDIV 61 (48 MHz) a tick is\n; 1.271 us, SCL is 5.083 us low and 6.354 us high, 87.43 kHz. The Fast-mode\n; preset is LOW_EXTRA 1, HIGH_EXTRA 0 at CLKDIV 15: 1.563 + 1.25 us,\n; 355.56 kHz. Assemble a preset with python -m pe.i2c_controller --rate 100|400\n; (docs/guide.md).\n; Each high phase is timed from the controller's own SCL read-back: the tick on\n; which the WAIT sees SCL high, not the release. After that tick SCL stays high\n; 3 + HIGH_EXTRA ticks (tHIGH), SDA falls for a repeated START after\n; 4 + HIGH_EXTRA ticks (tSU;STA) and rises for a STOP after 3 + HIGH_EXTRA\n; ticks (tSU;STO) (python -m pe.timing: t_high_wait, t_su_sta, t_su_sto).\n; After a stretched clock released at any phase, the shortest tHIGH, tSU;STA\n; and tSU;STO are 5.125, 6.396 and 5.125 us (Standard-mode) and 0.979, 1.292\n; and 0.979 us (Fast-mode). That is the cycle model's figure less one clock,\n; for a target that releases SCL just before the synchroniser's capturing edge\n; (docs/isa.md section 2). Each beats its UM10204 minimum plus the mode's\n; largest allowed rise time (1 us, 0.3 us) by at least 79 ns\n; (test/model/test_i2c_presets.py). The high phase needs CLKDIV >= 3; below\n; that the 2-clock input synchronizer delays the SCL read-back WAIT by a tick.\n; Command words (TX FIFO):\n;   [31:24] data byte (MSB first), [1:0] cmd: 0=WRITE 1=READ 2=START 3=STOP\n;   [2] for READ: ack bit to send (0 = ACK, 1 = NACK)\n; Replies (RX FIFO): WRITE -> [0] = ACK bit from target (0 = ACK); READ -> [7:0] data.\n; Pins: OUT_BASE = SDA (count 1), IN_BASE = SDA; SDA/SCL given as defines.\n;\n; Every SCL release waits for the line with a timeout of TMO ticks (R3). On a\n; timeout the master releases both lines, sets F1, and a WRITE or READ replies\n; 0x100 (bit 8 set) instead, so the host is never left waiting.\n; SDA is read back wherever the master drives it high: before a START, after a\n; STOP, every bit of a written byte (each sampled while SCL is high, compared\n; after the ACK) and a READ's NACK. A bit read back low (SDA stuck low, or\n; another driver) is a bus fault: F1, and a WRITE or READ replies 0x200 (bit 9)\n; instead (docs/fault-testing.md, finding 2). The ISR is empty between\n; commands: every path that writes it ends in a PUSH.\n; r0 = bit counter, r1 = command, r2 = command type, r3 = timeout budget.\n;\n; Timing annotations (python -m pe.timing -D SDA=0 -D SCL=1 firmware/i2c_master.pasm),\n; for the defaults at CLKDIV 61. SCL phases as the master drives them, from each\n; `pin SCL` to the next, inside a command (avoid=top: SCL low between commands\n; lasts as long as the host makes it). Clock stretching lengthens the high phase,\n; up to the TMO-tick timeout; with no stretching (stall=scl_wait:0, which needs\n; CLKDIV >= 3) it is 5 ticks inside a byte and 10 around a START. The *_wait\n; deadlines start at the tick the WAIT sees SCL high, so they hold whatever the\n; release-to-high time is. START hold is 4 ticks.\n; @assume clkdiv=61                               ; Standard-mode at 48 MHz: 1 tick = 1.271 us\n; @deadline scl_high from=scl_hi to=scl_lo avoid=top min=5 max=2010 unit=tick reach=conditional \"high, stretching up to the timeout\"\n; @deadline scl_high_ns from=scl_hi to=scl_lo avoid=top stall=scl_wait:0 min=5 max=10 unit=tick reach=conditional \"high, no stretching\"\n; @deadline scl_low from=scl_lo to=scl_hi avoid=top min=4 max=8 unit=tick reach=conditional \"low phase inside a command\"\n; @deadline t_high from=scl_hi to=scl_lo avoid=top min=192 reach=conditional \"100 kHz: tHIGH >= 4.0 us (192 clk)\"\n; @deadline t_high_wait from=scl_wait to=scl_lo avoid=top min=240 reach=conditional \"100 kHz: tHIGH >= 4.0 us + 1 us rise after the SCL read-back\"\n; @deadline t_low from=scl_lo to=scl_hi avoid=top min=226 reach=conditional \"100 kHz: tLOW >= 4.7 us (226 clk)\"\n; @deadline t_su_sta from=start_wait to=start_hold avoid=top min=274 reach=conditional \"100 kHz: repeated START setup >= 4.7 us + 1 us rise after the SCL read-back\"\n; @deadline t_su_sta_ns from=start_scl to=start_hold avoid=top stall=start_wait:0 min=274 reach=conditional \"100 kHz: repeated START setup >= 4.7 us + 1 us rise\"\n; @deadline t_su_sto from=stop_wait to=stop_rise avoid=top min=240 reach=conditional \"100 kHz: STOP setup >= 4.0 us + 1 us rise after the SCL read-back\"\n; @deadline t_hd_sta from=start_hold to=scl_lo min=192 \"100 kHz: START hold >= 4.0 us (192 clk)\"\n.program i2c_master\n.shift_out left\n.shift_in left\n.define TMO 2000\n.define LOW_EXTRA 0               ; data-bit low phase extension in ticks\n.define HIGH_EXTRA 1              ; high phase extension after the SCL WAIT, in ticks\ntop:\n    pull block\n    mov r1, osr\n    mov r2, r1\n    and r2, 3\n    jmp !r2, do_write\n    cmp r2, 1\n    jmp z, do_read\n    cmp r2, 2\n    jmp z, do_start\ndo_stop:\n    pin SDA, lo              [1]\n    ldi r3, TMO\n    pin SCL, hi                   ; @point scl_hi\n    wait 1 pin SCL timeout r3     ; @point scl_wait @point stop_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA + 1]\n    pin SDA, hi              [1]  ; STOP: SDA rises while SCL high  @point stop_rise\n    jmp pin SDA, top              ; it did\n    jmp sda_fault\ndo_start:\n    pin SDA, hi\n    ldi r3, TMO\n    pin SCL, hi                   ; @point scl_hi @point start_scl\n    wait 1 pin SCL timeout r3     ; @point scl_wait @point start_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA + 1]\n    jmp !pin SDA, start_fault     ; SDA low with SCL high: no START\n    pin SDA, lo              [3]  ; START: SDA falls while SCL high  @point start_hold\n    pin SCL, lo              [1]  ; @point scl_lo\n    jmp top\ndo_write:\n    mov r0, ::osr                 ; r0[7:0] = the byte, bit-reversed\n    out r1, 8                     ; r1 = the byte\n    mov osr, ::r0                 ; and back to OSR[31:24], MSB first\n    shl r1, 1                     ; what ISR holds after the ACK, but the ACK bit\n    ldi r0, 7\nwbit:                             ; low: out, ldi (+ pin lo, jmp of the previous bit)\n    out pins, 1                   ; SDA = next data bit (SCL is low)\n    ldi r3, TMO\n    pin SCL, hi                   ; high: pin, wait, jmp, in  @point scl_hi\n    wait 1 pin SCL timeout r3     ; clock stretching  @point scl_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA]\n    in pins, 1                    ; read the bit back\n    pin SCL, lo                   ; @point scl_lo\n    jmp r0--, wbit       [LOW_EXTRA]\n    pin SDA, hi                   ; release SDA for the ACK\n    ldi r3, TMO\n    pin SCL, hi                   ; @point scl_hi\n    wait 1 pin SCL timeout r3     ; @point scl_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA]\n    in pins, 1                    ; sample ACK: ISR = read-back << 1 | ACK\n    pin SCL, lo                   ; @point scl_lo\n    mov r0, isr\n    xor r0, r1                    ; the ACK alone if every bit read back as sent\n    cmp r0, 2\n    jmp !c, sda_fault\n    mov isr, r0\n    push block\n    jmp top\ndo_read:\n    ldi r0, 7\n    pin SDA, hi                   ; release SDA\nrbit:                             ; low: ldi (+ pin lo [1], jmp of the previous bit)\n    ldi r3, TMO\n    pin SCL, hi                   ; high: pin, wait, jmp, in  @point scl_hi\n    wait 1 pin SCL timeout r3     ; @point scl_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA]\n    in pins, 1                    ; sample at the end of the high phase\n    pin SCL, lo       [1 + LOW_EXTRA]  ; @point scl_lo\n    jmp r0--, rbit\n    and r1, 4                     ; ack bit to send\n    jmp !r1, send_ack\n    pin SDA, hi\n    jmp ack_clk\nsend_ack:\n    pin SDA, lo\nack_clk:\n    ldi r3, TMO\n    pin SCL, hi                   ; @point scl_hi\n    wait 1 pin SCL timeout r3     ; @point scl_wait\n    jmp t, stretch_timeout   [HIGH_EXTRA]\n    mov r0, ~pins                 ; r0[0] = SDA read back, inverted\n    pin SCL, lo                   ; @point scl_lo\n    pin SDA, hi\n    shl r0, 2\n    and r0, r1                    ; r1 = 4 for a NACK: SDA must have been high\n    jmp r0, sda_fault\n    push block\n    jmp top\nstart_fault:                      ; SCL low again, as after a START: a target\n    pin SCL, lo              [1]  ; holding SDA for a clock edge gets it\nsda_fault:                        ; SDA read back low where the master released it\n    ldi r0, 0x200\n    jmp fault\nstretch_timeout:                  ; SCL held low by someone else for TMO ticks\n    pin SDA, hi                   ; release the bus (SCL is already released)\n    ldi r0, 0x100\nfault:                            ; r0 = the reply\n    flag set 1\n    cmp r2, 2\n    jmp !c, top                   ; START/STOP: no reply\n    mov isr, r0\n    push block\n    jmp top\n",
        "defines": {
          "SDA": 0,
          "SCL": 1,
          "LOW_EXTRA": 0,
          "HIGH_EXTRA": 0
        },
        "overrides": {
          "clkdiv": 4,
          "outPins": [
            0,
            1
          ],
          "inPins": 0
        },
        "initRegs": {},
        "crc": null,
        "txFifo": [
          "0x00000002",
          "0xA0000000",
          "0xAB000000",
          "0x00000002",
          "0xA1000000",
          "0x00000005",
          "0x00000003"
        ]
      },
      {
        "id": 1,
        "enabled": true,
        "label": "i2c_device.pasm",
        "source": "; I2C target (device) at a host-chosen 7-bit address, with clock stretching.\n; The core does the bus; the host is the device's register model (pe.i2cdev:\n; an EEPROM by default, or anything else, e.g. a clone of a captured device).\n;\n; Pins: SDA and SCL open drain (OD_MASK, pull-ups), owned by this core;\n; OUT_BASE = SDA (count 1), IN_BASE = SDA; SDA/SCL given as defines.\n; R3 = the 7-bit address (the host writes it before starting the core).\n; Tick = clk (CLKDIV 1): the core sees an SCL edge 2-3 clocks after the pad\n; (synchronizer). Measured on the model from the SCL fall (test_reverse_engineering):\n; a data bit is on SDA after 3 clocks, a data byte's ACK after 5 (g4: 4; the\n; RET from the bit loop), the address ACK after 10 (the compare), the read\n; stretch starts after 4. At 50 MHz that\n; is <= 200 ns into an SCL low phase of >= 1300 ns (fast mode) or 500 ns (Fm+).\n;\n; RX events (core -> host):\n;   0x100 | byte  address byte matched and ACKed ([0] = R/W)\n;   0x200 | byte  data byte written by the master (ACKed)\n;   0x300         read request: push the next byte to send\n;   0x400         STOP\n;   0x500         the master NACKed the byte just sent (end of the read)\n; A repeated START shows up as the next 0x1xx. Other addresses are ignored.\n; TX words (host -> core): [7:0] the byte to send, one per 0x300.\n;\n; Clock stretching: SCL is held low (1) from the start of each read byte until\n; the host's byte is there, for at least 22 ticks, and (2) during an ACK when\n; RXF is full, until the host drains it. So a slow host only slows the bus\n; down (the master must allow stretching: i2c_master does, with a timeout).\n; Each byte to send is on SDA 16 ticks before SCL is released (data setup:\n; >= 250 ns at 50 MHz). The STOP and NACK events are pushed without blocking\n; (the bus is free and can't be stretched there); they are dropped if RXF is\n; full.\n;\n; r0 = byte/event, r1 = bit counter, r2 = R/W, then the constant 1, r3 = address.\n; Three subroutines (CALL / RET, one level: docs/isa.md \u00a75.2) carry what the\n; address and data paths share: the bit loop, the event push with its stretch,\n; and the bit that may turn out to be a STOP or a repeated START. g4, without\n; CALL, had two copies of each (98 instructions; now 88). The cost is a CALL and\n; a RET per use (2 ticks): a written byte's ACK comes a clock later, and after\n; a NACK followed by a clock the core is back in idle 2 ticks later; nothing\n; else moves (test_device_response_times).\n.program i2c_device\n.shift_in left\n.shift_out left\n.define SETUP 15\nidle:\n    pin SDA, hi\n    pin SCL, hi\n    wait fall SDA if pin SCL == 1      ; START\nstart:\n    pin SDA, hi\n    mov isr, null                      ; the address byte lands alone in the ISR\n    wait 0 pin SCL\n    ldi r2, 0                          ; unaddressed: mid-byte STOP returns silently to idle\n    ldi r1, 7\n    call rxbits                        ; address byte, MSB first\n    mov r0, isr\n    mov r2, r0\n    shr r2, 1\n    cmp r2, r3\n    jmp !z, idle                       ; not ours: wait for the next START\n    pin SDA, lo                        ; ACK (SCL is low)\n    mov r2, r0\n    and r2, 1                          ; R/W\n    or r0, 0x100\n    call event                         ; push it; returns in the ACK clock\n    wait 0 pin SCL\n    jmp r2, rbyte\n; ---- the master writes\nwbyte:\n    pin SDA, hi                        ; release the ACK\n    mov isr, null\n    ldi r2, 1                          ; addressed: STOP on any bit reports 0x400\n    ldi r1, 7\n    call rxbits                        ; bits 1..8 (handles mid-byte STOP / repeated START)\n    pin SDA, lo                        ; ACK\n    mov r0, isr\n    or r0, 0x200\n    call event\n    wait 0 pin SCL\n    jmp wbyte\nstop:\n    ldi r0, 0x400\n    mov isr, r0\n    push noblock\n    jmp idle\n; ---- the master reads\nrbyte:                                 ; SCL is low: hold it until the host's byte is here\n    pin SCL, lo\n    ldi r0, 0x300\n    mov isr, r0\n    push block\n    pull block\n    out null, 24\n    out pins, 1               [SETUP]  ; MSB, set up before SCL is released\n    pin SCL, hi\n    ldi r1, 6\nrbit:\n    wait 1 pin SCL\n    wait 0 pin SCL\n    out pins, 1\n    jmp r1--, rbit\n    wait 1 pin SCL\n    wait 0 pin SCL\n    pin SDA, hi                        ; release SDA for the master's ACK\n    wait 1 pin SCL\n    jmp pin SDA, rnack\n    wait 0 pin SCL\n    jmp rbyte                          ; ACK: another byte\nrnack:\n    ldi r0, 0x500\n    mov isr, r0\n    push noblock\n    wait 0 pin SCL\n    ldi r2, 1\n    ldi r1, 0\n    call rxbits                        ; after a NACK: STOP or repeated START (rxbits goes there)\n    jmp idle                           ; a clock instead: not ours any more\n; ---- subroutines\n; Sample while SCL is high. A change on SDA before SCL falls ends the byte:\n; rising SDA -> STOP (0x400 if r2!=0, else idle), falling SDA -> repeated START.\n; Recheck SCL on a changed SDA to allow data to change just after SCL falls.\nrxbits:                                ; r1 + 1 bits, MSB first, into the ISR; returns after the last SCL fall\n    wait 1 pin SCL\n    in pins, 1                         ; SDA, sampled while SCL is high\n    jmp pin SDA, rx_h1\nrx_h0:\n    jmp !pin SCL, rx_done\n    jmp !pin SDA, rx_h0\n    jmp pin SCL, rx_stop               ; SDA rose while SCL high: STOP\n    jmp rx_done\nrx_h1:\n    jmp !pin SCL, rx_done\n    jmp pin SDA, rx_h1\n    jmp pin SCL, start                 ; SDA fell while SCL high: repeated START\nrx_done:\n    jmp r1--, rxbits\n    ret\nrx_stop:\n    jmp r2, stop\n    jmp idle\nevent:                                 ; push r0; with RXF full, stretch SCL until the host reads.\n    mov isr, r0                        ; returns once the ACK clock is high\n    jmp rxf, estall\n    push\n    jmp eclk\nestall:\n    pin SCL, lo\n    push block\n    pin SCL, hi\neclk:\n    wait 1 pin SCL\n    ret\n",
        "defines": {
          "SDA": 2,
          "SCL": 3,
          "SETUP": 8
        },
        "overrides": {
          "clkdiv": 1,
          "outPins": [
            2,
            1
          ],
          "inPins": 2
        },
        "initRegs": {
          "r3": 80
        },
        "crc": null,
        "txFifo": [
          "0x000000BE"
        ]
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "bmc8_transponder",
    "title": "BMC-8 2-Core Autonomous Transponder (CRC-8)",
    "shortTitle": "BMC-8 Transponder",
    "category": "Unseen Challenge",
    "badge": "2 Cores \u00b7 141w",
    "description": "Unmodified post-freeze AI-authored BMC-8 transponder (docs/cold-bmc8/): Core 0 decodes 250 kbit/s Bi-Phase Mark REQ [0xA5, 0x3C, CRC-8] on ui0, verifies HW CRC-8/SMBUS, passes DATA^0xA5 (0x99) over virtual pins V0..V7, raises Flag F0 at 20.00 \u00b5s, and Core 1 emits [0x5A, 0x99, 0x48] on uo0 with zero host SPI.",
    "expectedNote": "V0..V7 latches 0x99 (0x3C ^ 0xA5), Flag F0 pulses at turnaround, Core 1 emits exact 54-edge BMC-8 reply 0x5A9948 on uo0.",
    "maxCycles": 16000,
    "sampleStride": 4,
    "clockMhz": 48,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 1
    },
    "wires": [],
    "uioTies": [],
    "stimulus": [
      {
        "cycle": 0,
        "ui": 0
      },
      {
        "cycle": 100,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 196,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 292,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 388,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 484,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 580,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 676,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 772,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 868,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 964,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 1060,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 1156,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 1252,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 1348,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 1444,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 1540,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 1636,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 1924,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 2212,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 2308,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 2404,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 2596,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 2692,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 2788,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 2980,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 3172,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 3268,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 3364,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 3556,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 3652,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 3748,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 3940,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 4132,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 4228,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 4324,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 4420,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 4516,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 4612,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 4708,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 4804,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 4900,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 5092,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 5284,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 5380,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 5476,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 5572,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 5668,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 5764,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 5860,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 6052,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 6148,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 6244,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 6340,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 6436,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 6628,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 6724,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 6820,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 6916,
        "uiBit": 0,
        "val": 0
      }
    ],
    "channels": [
      {
        "id": "ui0",
        "label": "ui0 \u00b7 BMC-8 REQ (in)",
        "kind": "ui",
        "bit": 0,
        "color": "#60a5fa"
      },
      {
        "id": "uo0",
        "label": "uo0 \u00b7 BMC-8 REP (C1)",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "vpins",
        "label": "V0..7 \u00b7 Handoff Byte",
        "kind": "bus",
        "field": "vpins",
        "color": "#c084fc"
      },
      {
        "id": "flags",
        "label": "F0..7 \u00b7 Trigger F0",
        "kind": "bus",
        "field": "flags",
        "color": "#fbbf24"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (bmc8_rx)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      },
      {
        "id": "pc1",
        "label": "Core 1 PC (bmc8_tx)",
        "kind": "pc",
        "core": 1,
        "color": "#818cf8"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "bmc8_rx.pasm",
        "source": "; BMC-8 Autonomous Transponder \u2014 Receiver & Validator (Core 0)\n; System clock: 48.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.833 ns)\n;\n; Pins:\n;   REQ (input):  ui0 (P16) \u2014 BMC-8 request stream, idle LOW (>= 40 us)\n;   V0..V7 (out): P24..P31  \u2014 8-bit reply DATA^0xA5 handoff to Core 1 (TX)\n; Flags:\n;   F0 (shared):  set by Core 0 at exact turnaround target to trigger Core 1 TX\n;   F1 (local):   expected current REQ level (1 = HIGH wait for 0; 0 = LOW wait for 1)\n;\n; Host register setup required (not set by .pasm directives):\n;   CRCCTRL (core 0) = 0x00170007  (CRC-8/SMBUS: poly=0x07, width=8, IN_TAP=1)\n;   POLY_HI (core 0) = 0x00000000\n;   PIN_OWNER: P24..P31 owned by core 0 (default), P8 owned by core 1\n;   FLAGS_CLR = 0xFF, PIN_OUT = 0, SYNC_BYPASS = 0\n\n.program bmc8_rx\n.clkdiv 1\n.shift_in left\n.shift_out left\n.out_pins v0 8\n.in_pins ui0\n\n.define REQ           ui0\n\n; Nominal 48 MHz pulse widths:\n;   0.5 T = 2.0 us =  96 clks  -> accept [ 86, 106] (+/-10.4%, >= +/-6% + sync/jitter margin)\n;   1.0 T = 4.0 us = 192 clks  -> accept [172, 212] (+/-10.4%)\n;   1.5 T = 6.0 us = 288 clks  -> accept [258, 318] (+/-10.4%)\n; Clean forbidden deadbands between classes: <86, 107..171, 213..257, >318 all rejected.\n.define MIN_HALF      86\n.define MAX_HALF_P1   107\n.define MIN_FULL      172\n.define MAX_FULL_P1   213\n.define MIN_SYNC      258\n.define MAX_SYNC_P1   319\n\n; WAIT timeout budgets (exceed upper bound so in-range pulses never spuriously time out,\n; while truncated frames or stuck lines abort within <= 7 us).\n.define TO_HALF       114\n.define TO_FULL       220\n.define TO_SYNC       326\n\n; Quiet LOW drain after any rejected/aborted frame: 336+1 = 337 clocks = 7.02 us\n; (> max sync pulse 6.65 us, so cannot false-lock mid-burst, yet recovers << 40 us idle).\n.define IDLE_QUIET    336\n\n; Protocol constants\n.define ADDR_EXPECT   0xA5\n.define DATA_XOR      0xA5\n\n; Turnaround calibration:\n;   External t_end -> pins_in[16] (2-flop sync): ~2 clocks (1..2 clks async)\n;   t_end to wait timeout completion:            TARGET_TRIG + 5 clocks\n;   timeout -> jmp !t -> mov pins -> flag set 0: +3 clocks (F0 latches at +8)\n;   Core 1 wait 1 flag 0 clear -> pin REP, hi:   +2 clocks (uo[0] rises at +11)\n;   Total external turnaround = TARGET_TRIG + 13 clocks -> 947 + 13 = 960 clks = 20.000 us!\n.define TARGET_TRIG   947\n\n.wrap_target\nrx_boot:\n    wait 0 pin REQ                  ; at boot, ensure REQ is LOW before arming\n    jmp rx_armed\n\nrx_reset:\n    wait 0 pin REQ                  ; on abort, wait for REQ to return LOW\n    ldi r3, IDLE_QUIET\n    wait 1 pin REQ timeout r3       ; require >= 7.02 us of continuous LOW\n    jmp !t, rx_reset                ; any glitch or burst edge resets the drain\n\nrx_armed:\n    ; --- Phase 1: Preamble (8 consecutive '1' bits = 16 alternating 2.0 us half-bits) ---\n    wait 1 pin REQ                  ; rising edge starting Preamble Pulse 1 (H)\n    mov r0, ticks                   ; r0 = t_edge + 1\n    flag set 1                      ; F1 = 1 (line is HIGH; expect falling edge next)\n    ldi r1, 15                      ; 16 half-bit pulses (15 down to 0)\npre_loop:\n    ldi r3, TO_HALF\n    call meas_pulse                 ; r2 = pulse width (clks), updates r0 & toggles F1\n    cmp r2, MIN_HALF\n    jmp c, rx_reset                 ; < 86 clks\n    cmp r2, MAX_HALF_P1\n    jmp !c, rx_reset                ; >= 107 clks\n    jmp r1--, pre_loop\n\n    ; --- Phase 2: Sync Mark (1.5 T HIGH = 6.0 us, then 1.5 T LOW = 6.0 us) ---\n    ; F1 is now 1 (16th preamble pulse ended with rising edge starting Sync H)\n    ldi r3, TO_SYNC\n    call meas_pulse                 ; Sync H\n    cmp r2, MIN_SYNC\n    jmp c, rx_reset\n    cmp r2, MAX_SYNC_P1\n    jmp !c, rx_reset\n\n    ; F1 is now 0 (Sync H fell; expect rising edge starting Data Bit 0)\n    ldi r3, TO_SYNC\n    call meas_pulse                 ; Sync L\n    cmp r2, MIN_SYNC\n    jmp c, rx_reset\n    cmp r2, MAX_SYNC_P1\n    jmp !c, rx_reset\n\n    ; --- Phase 3: Data (24 BMC bits MSB-first: ADDR, DATA, CRC8) ---\n    ; F1 is now 1 (Sync L ended with rising edge starting Bit 0)\n    mov isr, null                   ; clear ISR (and ISR_CNT = 0)\n    mov crc, null                   ; init CRC-8/SMBUS = 0x00\n    ldi r1, 23                      ; 24 data bits (23 down to 0)\ndata_loop:\n    ldi r3, TO_FULL\n    call meas_pulse                 ; first pulse of bit cell\n    cmp r2, MIN_HALF\n    jmp c, rx_reset                 ; < 86 clks -> glitch / too fast\n    cmp r2, MAX_HALF_P1\n    jmp c, bit_one                  ; 86..106 clks -> first half of bit '1'\n    cmp r2, MIN_FULL\n    jmp c, rx_reset                 ; 107..171 clks -> forbidden deadband\n    cmp r2, MAX_FULL_P1\n    jmp !c, rx_reset                ; >= 213 clks -> too slow / truncated\n    in null, 1                      ; valid '0' bit -> shift 0 into ISR & CRC tap\n    jmp bit_next\n\nbit_one:\n    ldi r3, TO_HALF\n    call meas_pulse                 ; second half of bit '1' must also be 86..106 clks\n    cmp r2, MIN_HALF\n    jmp c, rx_reset\n    cmp r2, MAX_HALF_P1\n    jmp !c, rx_reset\n    ldi r3, 1\n    in r3, 1                        ; valid '1' bit -> shift 1 into ISR & CRC tap\n\nbit_next:\n    jmp r1--, data_loop\n\n    ; --- Phase 4: Validate CRC-8, ADDR, EOF tail, and quiet turnaround ---\n    ; Right now: r0 = t_end + 1 (Bit 23 closing edge), F1 = !last_level,\n    ;            CRC = residue over all 24 bits (must be 0), ISR[23:0] = {ADDR, DATA, CRC8}.\n    mov r2, crc\n    jmp r2, rx_reset                ; nonzero CRC residue -> invalid frame\n\n    mov osr, isr                    ; OSR = {8'b0, ADDR, DATA, CRC8}\n    out null, 8                     ; discard top 8 zero bits\n    out r2, 8                       ; r2 = ADDR\n    cmp r2, ADDR_EXPECT\n    jmp !z, rx_reset                ; ADDR != 0xA5 -> ignore\n    out r1, 8                       ; r1 = DATA\n    xor r1, DATA_XOR                ; r1 = DATA ^ 0xA5 (reply byte 1)\n\n    ; Verify EOF closing tail (preserving r0 = t_end + 1!)\n    jmp !f 1, eof_low               ; if !last_level == 0, line is already LOW\n    ldi r3, TO_HALF\n    wait 0 pin REQ timeout r3       ; !last_level == 1: must hold HIGH for 0.5 T then fall\n    mov r2, ticks\n    jmp t, rx_reset                 ; stuck HIGH -> invalid\n    sub r2, r0                      ; exact width of EOF HIGH tail\n    cmp r2, MIN_HALF\n    jmp c, rx_reset                 ; < 86 clks -> glitch\n    cmp r2, MAX_HALF_P1\n    jmp !c, rx_reset                ; >= 107 clks -> extra '0' bit or malformed EOF\n\neof_low:\n    ; Wait remaining turnaround ticks until t_end + 20.0 us while verifying REQ stays LOW\n    mov r2, ticks                   ; current tick count\n    sub r2, r0                      ; elapsed clocks since t_end + 1 (mod 2^16)\n    ldi r3, TARGET_TRIG\n    sub r3, r2                      ; remaining clocks to wait before trigger\n    wait 1 pin REQ timeout r3       ; timeout expires cleanly (T=1) iff REQ stays LOW\n    jmp !t, rx_reset                ; any edge during turnaround -> extra trailing bits!\n\n    ; Trigger autonomous reply on Core 1!\n    mov pins, r1                    ; drive V0..V7 = DATA ^ 0xA5\n    flag set 0                      ; wake Core 1 TX (F0 = 1)\n    jmp rx_armed                    ; REQ was already steady LOW for >= 17.5 us\n\n; --- Subroutine: measure one pulse width in exact clocks ---\n; In:  r0 = t_prev (prev_edge + 1), r3 = timeout budget, F1 = expected current REQ level\n; Out: r2 = exact width (clks), r0 = t_now (new_edge + 1), F1 toggled\n; On timeout: jumps directly to rx_reset (safe: no stack in Wirelingo ISA).\nmeas_pulse:\n    jmp f 1, mp_hi\n    wait 1 pin REQ timeout r3\n    mov r2, ticks                   ; always edge_cycle + 1\n    jmp mp_done\nmp_hi:\n    wait 0 pin REQ timeout r3\n    mov r2, ticks                   ; always edge_cycle + 1\nmp_done:\n    jmp t, rx_reset\n    flag tog 1\n    mov r3, r2\n    sub r2, r0\n    mov r0, r3\n    ret\n.wrap\n",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": {
          "poly": 7,
          "width": 8,
          "inTap": true,
          "outTap": false,
          "init": 0
        },
        "txFifo": []
      },
      {
        "id": 1,
        "enabled": true,
        "label": "bmc8_tx.pasm",
        "source": "; BMC-8 Autonomous Transponder \u2014 Cycle-Exact Transmitter (Core 1)\n; System clock: 48.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.833 ns)\n;\n; Pins:\n;   REP (output): uo0 (P8)  \u2014 BMC-8 reply stream, idle LOW (0), push-pull\n;   V0..V7 (in):  P24..P31  \u2014 8-bit reply byte 1 (DATA ^ 0xA5) from Core 0\n; Flags:\n;   F0 (shared):  waits for F0 == 1 (set by Core 0), clears F0 on wakeup\n;\n; Host register setup required (not set by .pasm directives):\n;   CRCCTRL (core 1) = 0x00270007  (CRC-8/SMBUS: poly=0x07, width=8, OUT_TAP=1)\n;   POLY_HI (core 1) = 0x00000000\n;   PIN_OWNER: P8 owned by core 1\n;   PIN_OUT = 0 (REP idles LOW from reset)\n;\n; Pulse timing (exact 0.00% nominal error at 48.0 MHz):\n;   Half-bit (0.5 T):  96 clocks = 2.000 us\n;   Full-bit (1.0 T): 192 clocks = 4.000 us\n;   Sync half (1.5 T): 288 clocks = 6.000 us\n\n.program bmc8_tx\n.clkdiv 1\n.shift_in left\n.shift_out left\n.in_pins v0\n\n.define REP           uo0\n.define REPLY_ADDR    0x5A\n\n.wrap_target\ntx_idle:\n    wait 1 flag 0 clear             ; sleep with REP = 0 until Core 0 sets F0\n\n    ; --- Preamble Pulse 1 (H: exact 96 clocks) ---\n    ; Drive rising edge immediately, prepare [0x5A, DATA^0xA5] during Pulse 1!\n    pin REP, hi                     ; clk 0: REP -> 1\n    mov r0, pins                    ; clk 1: read V0..V7 = DATA ^ 0xA5\n    and r0, 0xFF                    ; clk 2: isolate low 8 bits\n    ldi r1, REPLY_ADDR              ; clk 3: r1 = 0x5A\n    shl r1, 8                       ; clk 4: r1 = 0x5A00\n    or  r1, r0                      ; clk 5: r1 = {0x5A, DATA ^ 0xA5}\n    mov isr, null                   ; clk 6\n    in  r1, 16                      ; clk 7: ISR = {16'b0, 0x5A, DATA ^ 0xA5}\n    in  null, 16                    ; clk 8: ISR = {0x5A, DATA ^ 0xA5, 16'b0}\n    mov osr, isr                    ; clk 9: OSR = {0x5A, DATA ^ 0xA5, 16'b0}\n    mov crc, null                   ; clk 10: init CRC-8/SMBUS = 0x00\n    ldi r2, 14                      ; clk 11: 15 remaining preamble pulses (Pulses 2..16)\n    nop [83]                        ; clk 12..95 (84 clks) -> total Pulse 1 = 96 clks\n\n    ; --- Preamble Pulses 2..16 (15 pulses: L, H, ..., H, L; each exact 96 clocks) ---\ntx_pre:\n    pin REP, toggle [94]            ; clk 0..94 (95 clks)\n    jmp r2--, tx_pre                ; clk 95 (1 clk) -> total = 96 clks/pulse\n\n    ; --- Sync Mark: H for 288 clocks (6.0 us), L for 288 clocks (6.0 us) ---\n    pin REP, hi [143]               ; clk 0..143 (144 clks)\n    nop [143]                       ; clk 144..287 (144 clks) -> Sync H = 288 clks\n    pin REP, lo [143]               ; clk 0..143 (144 clks)\n    ldi r2, 15                      ; clk 144 (1 clk): 16 bits [Byte 0, Byte 1]\n    ldi r3, 1                       ; clk 145 (1 clk): pass 1 -> send CRC8 next\n    nop [140]                       ; clk 146..286 (141 clks)\n    jmp tx_bit_loop                 ; clk 287 (1 clk) -> Sync L = 288 clks\n\n    ; --- Data: 16 payload bits (feeding hardware CRC tap) + 8 CRC-8 bits ---\ntx_loop_pad:\n    nop [9]                         ; clk 182..191 (10 clks) -> falls into clk 192\ntx_bit_loop:\n    pin REP, toggle                 ; clk 0: mandatory bit-cell start transition\n    out r0, 1                       ; clk 1: shift MSB into r0 & feed hardware CRC tap\n    jmp !r0, tx_zero                ; clk 2: branch if bit == 0\n    ; Bit '1': midpoint transition at clk 96\n    nop [92]                        ; clk 3..95 (93 clks)\n    pin REP, toggle [83]            ; clk 96..179 (84 clks) -> 1st half = 96 clks\n    jmp tx_bit_done                 ; clk 180 (1 clk) -> lands at clk 181\ntx_zero:\n    ; Bit '0': hold level for full 192 clocks\n    nop [177]                       ; clk 3..180 (178 clks) -> falls into clk 181\ntx_bit_done:\n    jmp r2--, tx_loop_pad           ; clk 181 (1 clk): next bit if r2 != 0\n\n    ; Pass transition (clk 182..191 = exactly 10 clocks to next cell boundary!)\n    jmp !r3, tx_eof                 ; clk 182 (1 clk): pass 2 done -> emit EOF\n    mov r1, crc                     ; clk 183 (1 clk): capture CRC8(0x5A, DATA^0xA5)\n    mov isr, null                   ; clk 184 (1 clk)\n    in  r1, 8                       ; clk 185 (1 clk): ISR[7:0] = CRC8\n    in  null, 24                    ; clk 186 (1 clk): ISR[31:24] = CRC8\n    mov osr, isr                    ; clk 187 (1 clk): OSR = {CRC8, 24'b0}\n    ldi r2, 7                       ; clk 188 (1 clk): 8 CRC bits (7 down to 0)\n    ldi r3, 0                       ; clk 189 (1 clk): pass 2 -> EOF after CRC\n    nop                             ; clk 190 (1 clk): exact alignment pad\n    jmp tx_bit_loop                 ; clk 191 (1 clk) -> Bit 16 starts at clk 192!\n\n    ; --- EOF Closing Edge (at exact clk 192 of Bit 23) ---\ntx_eof:\n    nop [8]                         ; clk 183..191 (9 clks)\n    pin REP, toggle                 ; clk 192: closing edge (last_level -> !last_level)\n    jmp !pin REP, tx_idle           ; clk 193: if !last_level == 0, stay LOW & finish!\n    nop [93]                        ; clk 194..287 (94 clks) -> hold HIGH for 96 clks\n    pin REP, lo                     ; clk 288: fall LOW (exact 2.0 us EOF HIGH tail)\n    jmp tx_idle                     ; return to idle with REP = 0\n.wrap\n",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": {
          "poly": 7,
          "width": 8,
          "inTap": false,
          "outTap": true,
          "init": 0
        },
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "dshot600",
    "title": "DShot600 Digital ESC Protocol (Accelerated Scope Preview)",
    "shortTitle": "DShot600 ESC (Accel.)",
    "category": "Pulse-Width Framing",
    "badge": "1 Core · 25w · Accel",
    "description": "Real firmware/dshot600.pasm computes the 4-bit XOR checksum in-core and drives 37.5% ('0') vs 75% ('1') PWM frames on uo0 for 0x420 and 0x6AA, repeating the last command on empty FIFO. Accelerated preview uses clkdiv=2 and GAP=40 (vs spec 600 kbps clkdiv=10.42, GAP=454) so two full frames fit in 900 cycles — switch to .wld mode for exact spec-rate 50 MHz DShot600.",
    "expectedNote": "Accelerated preview (clkdiv=2, GAP=40): exact 3-tick ('0') & 6-tick ('1') pulses in 8-tick bit cells on uo0.",
    "maxCycles": 900,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 0
    },
    "wires": [],
    "uioTies": [],
    "stimulus": [],
    "channels": [
      {
        "id": "uo0",
        "label": "uo0 \u00b7 DShot600 Signal",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (dshot600)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "dshot600.pasm",
        "source": "; DShot600 ESC protocol transmitter: written after the RTL freeze (tag\n; rc-01ce16d-t48ba), firmware only (docs/post-freeze-protocols.md).\n;\n; Frame: 16 bits MSB first: 11-bit throttle, telemetry request bit, 4-bit\n; checksum = (v ^ v >> 4 ^ v >> 8) & 15 with v = throttle << 1 | telemetry,\n; computed here. Bit = 1.667 us (600 kbit/s), a rising edge every bit:\n; 1 = high 1.25 us (75 %), 0 = high 0.625 us (37.5 %). The line idles low.\n; 8 ticks per bit: CLKDIV = f_clk / 4.8 MHz (10 at 48 MHz, exact; 10.42 at\n; 50 MHz, so an edge moves by up to one clock, 20 ns).\n; Pins: side-set (1 pin) = the ESC signal.\n;\n; Host protocol: TX FIFO word [11:0] = v (throttle << 1 | telemetry). The\n; frame repeats every FRAME ticks with the last value when the FIFO is empty\n; (`pull noblock` loads R0, which holds the last value): an ESC sees a steady\n; stream without the host. The host should zero R0 before starting (0 = motor\n; stop). Commands 1..47 must be repeated by the host as the ESC requires.\n;\n; r0 = last value, r1 = bit counter, r2 = frame, r3 = bit / scratch.\n;\n; GAP (define) sets the frame period: FRAME = 146 + GAP ticks (GAP = 454: 600\n; ticks = 125 us at 4.8 MHz ticks, an 8 kHz loop; the frame itself is 26.7 us).\n;\n; Timing annotations (python -m pe.timing firmware/dshot600.pasm -D GAP=454):\n; @assume clkdiv=10                                ; 48 MHz: 1 tick = 208.3 ns\n; @deadline bit from=rise to=rise avoid=frame min=8 max=8 unit=tick reach=conditional \"1.667 us per bit\"\n; @deadline t1h from=rise to=fall1 avoid=fall0 min=6 max=6 unit=tick \"1: high 1.25 us\"\n; @deadline t0h from=rise to=fall0 avoid=fall1 min=3 max=3 unit=tick reach=conditional \"0: high 0.625 us\"\n; @deadline period from=frame to=frame min=600 max=600 unit=tick \"frame period 146 + GAP ticks (GAP = 454)\"\n.program dshot600\n.side_set 1\n.shift_out left\n.wrap_target\nframe:\n    pull noblock              side 0   ; next value, or R0 (the last one)  @point frame\n    mov r0, osr               side 0   ; remember it\n    mov r2, osr               side 0\n    and r2, 0xFFF             side 0   ; v (12 bits)\n    mov r3, r2                side 0\n    shr r3, 4                 side 0\n    xor r3, r2                side 0   ; v ^ v >> 4\n    mov r1, r2                side 0\n    shr r1, 8                 side 0\n    xor r3, r1                side 0   ; ^ v >> 8\n    and r3, 15                side 0   ; checksum\n    shl r2, 4                 side 0\n    or r2, r3                 side 0   ; frame = v << 4 | checksum\n    mov osr, r2               side 0\n    out null, 16              side 0   ; frame to OSR[31:16], MSB first\n    ldi r1, 15                side 0\nbit:\n    out r3, 1                 side 1      ; t0: rising edge              @point rise\n    jmp !r3, zero             side 1 [1]  ; t1..t2 high\n    nop                       side 1 [2]  ; t3..t5 high: a 1\n    nop                       side 0      ; t6 low                       @point fall1\nnext:\n    jmp r1--, bit             side 0      ; t7\n    ldi r3, GAP               side 0      ; the line rests low\nwait_gap:\n    jmp r3--, wait_gap        side 0\n.wrap\nzero:\n    nop                       side 0 [2]  ; t3..t5 low: a 0              @point fall0\n    jmp next                  side 0      ; t6\n",
        "defines": {
          "GAP": 40
        },
        "overrides": {
          "clkdiv": 2,
          "sidePins": 8
        },
        "initRegs": {
          "r0": 0
        },
        "crc": null,
        "txFifo": [
          "0x00000420",
          "0x000006AA"
        ]
      },
      {
        "id": 1,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "pulse_teach_holdout",
    "title": "Pulse-Teach Holdout (879826646236892377)",
    "shortTitle": "Pulse-Teach Holdout",
    "category": "Synthesized Firmware",
    "badge": "Core 1 \u00b7 47w",
    "description": "Exact standalone Core 1 firmware synthesized by OCaml Pulse-Teach for holdout seed 879826646236892377 Sensor A (SHA-256 9e39cfd6\u2026). Stimulus sends near-miss [37, 67, 42] (+3 ticks past \u00b12 tol) followed by valid [37, 64, 42].",
    "expectedNote": "Near-miss [37, 67, 42] stays strictly LOW on uo0; valid [37, 64, 42] triggers exact 3-pulse reply [35, 47, 307] after 83-tick turnaround.",
    "maxCycles": 1200,
    "sampleStride": 1,
    "clockMhz": 48,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 1
    },
    "wires": [],
    "uioTies": [],
    "stimulus": [
      {
        "cycle": 0,
        "ui": 0
      },
      {
        "cycle": 100,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 137,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 204,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 246,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 406,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 443,
        "uiBit": 0,
        "val": 0
      },
      {
        "cycle": 507,
        "uiBit": 0,
        "val": 1
      },
      {
        "cycle": 549,
        "uiBit": 0,
        "val": 0
      }
    ],
    "channels": [
      {
        "id": "ui0",
        "label": "ui0 \u00b7 Request Probe",
        "kind": "ui",
        "bit": 0,
        "color": "#60a5fa"
      },
      {
        "id": "uo0",
        "label": "uo0 \u00b7 Core 1 Reply",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "pc1",
        "label": "Core 1 PC (taught_pulse)",
        "kind": "pc",
        "core": 1,
        "color": "#818cf8"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 1,
        "enabled": true,
        "label": "taught_pulse_A.pasm",
        "source": ".program taught_pulse\n.define REQUEST 16\n.define REPLY 8\n    pin REPLY, lo\nidle:\n    wait 0 pin REQUEST\n    ldi r3, 69\n    wait 1 pin REQUEST timeout r3\n    jmp !t, idle\n    wait 1 pin REQUEST\n    mov r0, ticks\n    ldi r3, 39\n    wait 0 pin REQUEST timeout r3\n    mov r1, ticks\n    jmp t, idle\n    mov r2, r1\n    sub r2, r0\n    cmp r2, 35\n    jmp c, idle\n    cmp r2, 40\n    jmp !c, idle\n    ldi r3, 66\n    wait 1 pin REQUEST timeout r3\n    mov r0, ticks\n    jmp t, idle\n    mov r2, r0\n    sub r2, r1\n    cmp r2, 62\n    jmp c, idle\n    cmp r2, 67\n    jmp !c, idle\n    ldi r3, 44\n    wait 0 pin REQUEST timeout r3\n    mov r1, ticks\n    jmp t, idle\n    mov r2, r1\n    sub r2, r0\n    cmp r2, 40\n    jmp c, idle\n    cmp r2, 45\n    jmp !c, idle\n    ldi r3, 71\n    wait 1 pin REQUEST timeout r3\n    jmp !t, idle\n    pin REPLY, hi [34]\n    pin REPLY, lo [46]\n    pin REPLY, hi\n    ldi r3, 304\nhold_2:\n    jmp r3--, hold_2\n    pin REPLY, lo\n    jmp idle\n",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "three_core_mix",
    "title": "3-Core Concurrent Mix (UART + SPI + Heartbeat)",
    "shortTitle": "3-Core Concurrent Mix",
    "category": "All 3 Cores Live",
    "badge": "3 Cores \u00b7 20w",
    "description": "All 3 private SRAM banks executing simultaneously on independent clocks and pins: Core 0 streams 8N1 UART on uo0, Core 1 runs SPI Mode 0 on uo1..uo3 with uo2 \u2192 ui0 loopback, and Core 2 runs an autonomous heartbeat on uo4, virtual pin V0, and global Flag F0.",
    "expectedNote": "Zero cross-core stalling: C0 UART TX, C1 SPI RX FIFO [0xA5, 0x5A], and C2 V0/F0 heartbeat run concurrently.",
    "maxCycles": 500,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 2304,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 0,
      "9": 1,
      "10": 1,
      "11": 1,
      "12": 2,
      "24": 2
    },
    "wires": [
      {
        "from": "uo2",
        "to": "ui0"
      }
    ],
    "uioTies": [],
    "stimulus": [],
    "channels": [
      {
        "id": "uo0",
        "label": "uo0 \u00b7 C0 UART TX",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "uo3",
        "label": "uo3 \u00b7 C1 SPI CS_n",
        "kind": "uo",
        "bit": 3,
        "color": "#f472b6"
      },
      {
        "id": "uo1",
        "label": "uo1 \u00b7 C1 SPI SCK",
        "kind": "uo",
        "bit": 1,
        "color": "#fbbf24"
      },
      {
        "id": "uo2",
        "label": "uo2 \u00b7 C1 SPI MOSI",
        "kind": "uo",
        "bit": 2,
        "color": "#60a5fa"
      },
      {
        "id": "uo4",
        "label": "uo4 \u00b7 C2 Heartbeat",
        "kind": "uo",
        "bit": 4,
        "color": "#c084fc"
      },
      {
        "id": "v0",
        "label": "V0  \u00b7 C2 Virtual Pin",
        "kind": "vpin",
        "bit": 0,
        "color": "#a78bfa"
      },
      {
        "id": "flags",
        "label": "F0..7 \u00b7 C2 Flag F0",
        "kind": "bus",
        "field": "flags",
        "color": "#f59e0b"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (uart_tx)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      },
      {
        "id": "pc1",
        "label": "Core 1 PC (spi_once)",
        "kind": "pc",
        "core": 1,
        "color": "#818cf8"
      },
      {
        "id": "pc2",
        "label": "Core 2 PC (heartbeat)",
        "kind": "pc",
        "core": 2,
        "color": "#fb7185"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "uart_tx.pasm",
        "source": "; UART transmitter, 8N1, LSB first. 8 ticks per bit: CLKDIV = f_clk / (8 * baud).\n; Pins: side-set pin = TX (also OUT pin). Push one byte per TX FIFO word.\n;\n; Timing annotations (python -m pe.timing firmware/uart_tx.pasm; docs/timing-check.md).\n; The TX pin changes when `ldi side 0` runs (start bit), when `out pins` completes\n; (data bits) and when `pull` is first attempted (side-set acts on every attempt:\n; stop bit). Each bit must last exactly 8 ticks.\n; @assume clkdiv=52.083                          ; 115200 baud at 48 MHz (fractional)\n; @deadline start_bit from=start to=bit min=8 max=8 unit=tick \"start bit\"\n; @deadline data_bit from=bit to=bit avoid=stop min=8 max=8 unit=tick \"bit to bit inside a byte\"\n; @deadline last_bit from=bit to=stop.enter avoid=bit min=8 max=8 unit=tick \"bit 7 to the stop bit\"\n; @deadline frame from=start to=stop.enter min=72 max=72 unit=tick \"start + 8 data bits\"\n; @deadline stop_bit from=stop.enter to=start min=8 unit=tick \"stop bit (and idle: as long as the FIFO is empty)\"\n.program uart_tx\n.side_set 1 opt\n.shift_out right\n.wrap_target\n    pull block          side 1 [7]  ; stop bit / idle high, stall until data   @point stop\n    ldi r0, 7           side 0 [7]  ; start bit, 8 ticks                       @point start\nbitloop:\n    out pins, 1                     ; data bit                                 @point bit\n    jmp r0--, bitloop          [6]  ; 8 ticks per bit\n.wrap\n",
        "defines": {},
        "overrides": {
          "clkdiv": 2,
          "outPins": [
            8,
            1
          ],
          "sidePins": 8
        },
        "initRegs": {},
        "crc": null,
        "txFifo": [
          "0x33",
          "0x43",
          "0x21"
        ]
      },
      {
        "id": 1,
        "enabled": true,
        "label": "spi_master_preloaded_once.pasm",
        "source": "; Headerless one-shot mode0 SPI, core0: caller writes R0=8*N-1, R1=N%4\n; while disabled/empty, then preloads ceil(N/4) high-aligned payload words.\n; 1..32 bytes fit depth8 with no FIFO header; partial RX is low-aligned.\n; Restart retains R0/R1 but clears OSR/ISR counters; HALT follows CS release.\n; Startup ISR-clear delay adds 2 ticks without a word: at div3 it prevents\n; CS asserting during the trailing host start call (SCK8, setup/hold4/gap8).\n; Native regression covers mode0/div3/sync/peer-launch2 and two paid rearmed32B\n; frames. Other host speeds need their own startup/hold/wait qualification.\n; Final CS hold is 1 tick (3 clocks at div3), not Atlas's4-clock requirement.\n; Caller must wait/drain/check HALT/no fault/empty STATUS/idle POUT before\n; disabling and rearming; never silently clear unexpected FIFO contents.\n.program spi_preloaded_once\n.side_set 1\n.shift_out left autopull WORD_BITS\n.shift_in left autopush WORD_BITS\n.wrap_target\nframe:\nfirst_payload:\n    pull block             side CPOL\n    mov isr, null          side CPOL [2]\n    pin CS, lo             side CPOL\nbit:\n    out pins, 1            side CPOL [1]\nsample:\n    in pins, 1             side (1-CPOL)\n    jmp r0--, bit          side (1-CPOL)\n    jmp !r1, finish        side (1-CPOL)\ntail:\n    push block             side (1-CPOL)\nfinish:\n    nop                    side CPOL\n    pin CS, hi             side CPOL\n    halt                   side CPOL\n.wrap\n\n",
        "defines": {
          "WORD_BITS": 8,
          "CPOL": 0,
          "CS": 11
        },
        "overrides": {
          "clkdiv": 3,
          "outPins": [
            10,
            1
          ],
          "sidePins": 9,
          "inPins": 16
        },
        "initRegs": {
          "r0": 15,
          "r1": 0
        },
        "crc": null,
        "txFifo": [
          "0xA5000000",
          "0x5A000000"
        ]
      },
      {
        "id": 2,
        "enabled": true,
        "label": "heartbeat.pasm",
        "source": "; Autonomous Core 2 Heartbeat & Inter-Core Flag Sync\n; Toggles uo4 every 24 clocks, pulses V0 high every 2nd beat, and toggles Flag F0.\n.program heartbeat\n.clkdiv 1\n.define HB uo4\n.define SYNC_V v0\n.wrap_target\n    pin HB, hi       [11]\n    pin SYNC_V, hi   [11]\n    pin HB, lo       [11]\n    pin SYNC_V, lo   [10]\n    flag tog 0\n.wrap\n",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  },
  {
    "id": "ws2812_scratchpad",
    "title": "WS2812 NeoPixel & Custom Scratchpad (Accelerated Scope Preview)",
    "shortTitle": "WS2812 / Scratchpad (Accel.)",
    "category": "Editable Starter",
    "badge": "1 Core · 4w · Accel",
    "description": "Minimal 4-instruction firmware/ws2812.pasm driving 24-bit GRB NeoPixel bit timing (3/7 vs 7/3 ticks) on uo0 for 0xAA550F and 0x00FF80. Accelerated scope preview runs at clkdiv=1 (5 Mbit/s; use clkdiv=6.25 at 50 MHz for real 800 kHz LEDs, or switch to .wld mode for exact 20 ns-quantized 800 kHz ws2812.wld).",
    "expectedNote": "Accelerated preview (clkdiv=1): exact 10-tick bit cells ('1'=7H/3L, '0'=3H/7L) on uo0.",
    "maxCycles": 600,
    "sampleStride": 1,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "pinOwners": {
      "8": 0
    },
    "wires": [],
    "uioTies": [],
    "stimulus": [],
    "channels": [
      {
        "id": "uo0",
        "label": "uo0 \u00b7 WS2812 DIN",
        "kind": "uo",
        "bit": 0,
        "color": "#2dd4bf"
      },
      {
        "id": "pc0",
        "label": "Core 0 PC (ws2812)",
        "kind": "pc",
        "core": 0,
        "color": "#34d399"
      }
    ],
    "cores": [
      {
        "id": 0,
        "enabled": true,
        "label": "ws2812.pasm",
        "source": "; WS2812 (\"NeoPixel\") driver: 800 kbit/s, 10 ticks per bit (CLKDIV = f_clk / 8 MHz).\n;   0 bit: 3 ticks high, 7 low (375 / 875 ns);  1 bit: 7 high, 3 low (875 / 375 ns)\n; Push 24-bit GRB colours in TX FIFO bits [31:8] (MSB first). The line idles low;\n; a gap of > 50 us between frames latches the LEDs.\n.program ws2812\n.side_set 1\n.shift_out left autopull 24\n.wrap_target\nbitloop:\n    out r0, 1           side 0 [2]    ; low: 3 ticks (stalls here, low, when the FIFO is empty)\n    jmp !r0, do_zero    side 1 [2]    ; rising edge, high: 3 ticks\ndo_one:\n    jmp bitloop         side 1 [3]    ; a 1 stays high: 7 ticks in all\ndo_zero:\n    nop                 side 0 [3]    ; a 0 goes low: 7 ticks with the next `out`\n.wrap\n",
        "defines": {},
        "overrides": {
          "clkdiv": 1,
          "sidePins": 8
        },
        "initRegs": {},
        "crc": null,
        "txFifo": [
          "0xAA550F00",
          "0x00FF8000"
        ]
      },
      {
        "id": 1,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      },
      {
        "id": 2,
        "enabled": false,
        "label": "unused",
        "source": "",
        "defines": {},
        "overrides": {},
        "initRegs": {},
        "crc": null,
        "txFifo": []
      }
    ]
  }
]);

/* Real shipped Wirelingo Protocol DSL (.wld) examples from ocaml/dsl/examples/.
 * Compiled live in-browser via Wirelingo_dsl.Compiler (wlcc in js_of_ocaml).
 */
window.WIRELINGO_WLD_PRESETS = Object.freeze([
  {
    "id": "uart_tx",
    "filename": "uart_tx.wld",
    "title": "UART 8N1 TX (uart_tx.wld)",
    "shortTitle": "UART 8N1 TX (.wld)",
    "badge": "4w · 4 @budgets · Lean ✓",
    "description": "Compiled verbatim from ocaml/dsl/examples/uart_tx.wld via in-browser OCaml wlcc. Produces exact 4-word parity with firmware/uart_tx.pasm and a Lean 4 checkCert-verified DeadlineCert (72 ticks / 144 clocks).",
    "expectedNote": "4/4 @budgets PASS · Lean 4 checkCert = PASS · streams 'W','L','!','3' on uo0 (320 ns/bit @ 50 MHz).",
    "maxCycles": 820,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 256,
    "pinOeInit": 0,
    "wires": [],
    "uioTies": [],
    "stimulus": [],
    "defines": {},
    "txFifo": ["0x57", "0x4C", "0x21", "0x33"],
    "channels": [
      { "id": "uo0", "label": "uo0 · UART TX (wlcc)", "kind": "uo", "bit": 0, "color": "#2dd4bf" }
    ],
    "source": "// 8N1 UART transmitter (LSB first, 8 ticks per bit).\n// At 50 MHz with clkdiv = 2 (25 MHz ticks -> 3.125 Mbaud, 320 ns/bit);\n// override clkdiv with 54.253 for 115200 baud at 50 MHz (or 52.083 at 48 MHz).\nprotocol uart_tx {\n    clk 50 MHz;\n    clkdiv 2;\n    bit 8 cycles;\n    side_set 1 opt;\n    shift_out right;\n    pin tx = uo0;\n    out_pins tx 1;\n    side_pins tx;\n}\n\nloop {\n    @point stop;\n    pull block side 1 for 8 cycles;   // stop bit / idle high; stalls until TX FIFO has a byte\n    @point start;\n    drive tx = 0 for 8 cycles;        // start bit (8 ticks); fuses `repeat 8` counter init\n    repeat 8 {\n        @point bit;\n        shift_out 1 for 8 cycles;     // 8 LSB-first data bits, exact 8 ticks each\n    }\n}\n\n@budget start_bit: start.enter -> bit.done == 8 cycles;\n@budget data_bit:  bit.done -> bit.done avoid stop == 8 cycles;\n@budget last_bit:  bit.done -> stop.enter avoid bit == 8 cycles;\n@budget frame:     start.enter -> stop.enter == 72 cycles;\n"
  },
  {
    "id": "spi_master",
    "filename": "spi_master.wld",
    "title": "SPI Mode 0 Master (spi_master.wld)",
    "shortTitle": "SPI Mode 0 (.wld)",
    "badge": "2w · 3 @budgets · 6.25 MHz",
    "description": "Compiled verbatim from ocaml/dsl/examples/spi_master.wld via in-browser OCaml wlcc. Exact 2-word parity with firmware/spi_master.pasm: 50/50 SCK (80 ns low + 80 ns high) with uio3 MOSI → uio4 MISO loopback.",
    "expectedNote": "3/3 @budgets PASS · 2/256 words · RX FIFO loops back 0xA5, 0x3C, 0xF0 byte-for-byte.",
    "maxCycles": 320,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 12,
    "wires": [
      { "from": "uio3", "to": "uio4" }
    ],
    "uioTies": [],
    "stimulus": [],
    "defines": {},
    "txFifo": ["0xA5000000", "0x3C000000", "0xF0000000"],
    "channels": [
      { "id": "uio2", "label": "uio2 · SPI SCK (side)", "kind": "uio", "bit": 2, "color": "#fbbf24" },
      { "id": "uio3", "label": "uio3 · SPI MOSI (out)", "kind": "uio", "bit": 3, "color": "#2dd4bf" },
      { "id": "uio4", "label": "uio4 · SPI MISO (loop)", "kind": "uio", "bit": 4, "color": "#60a5fa" }
    ],
    "source": "// Mode 0 SPI master (CPOL=0, CPHA=0, MSB-first, 8-bit full duplex).\n// SCK = side-set pin (uio2), MOSI = OUT pin (uio3), MISO = IN pin (uio4).\n// Exact 50/50 SCK symmetry: 2 ticks low + 2 ticks high = 4 ticks/bit (6.25 MHz at 50 MHz, clkdiv = 2).\n// Note: `sck_low` uses `autopull 8` (stalls low when TX FIFO empty) and `sck_high` uses\n// `autopush 8` (stalls high when RX FIFO full), so each stall-free half-cycle is bounded\n// from its instruction's `.done` completion to the opposite instruction's `.enter` attempt.\nprotocol spi_master {\n    clk 50 MHz;\n    clkdiv 2;\n    bit 4 cycles;\n    side_set 1;\n    shift_out left autopull 8;\n    shift_in left autopush 8;\n    pin sck  = uio2;\n    pin mosi = uio3;\n    pin miso = uio4;\n    out_pins mosi 1;\n    side_pins sck;\n    in_pins miso;\n}\n\nloop {\n    @point sck_low;\n    shift_out 1 side 0 for 80 ns;     // 2 ticks: drive MOSI while SCK is low (stalls low when TX empty)\n    @point sck_high;\n    shift_in  1 side 1 for 80 ns;     // 2 ticks: sample MISO on SCK rising edge while SCK is high\n}\n\n@budget sck_lo: sck_low.done -> sck_high.enter == 80 ns;\n@budget sck_hi: sck_high.done -> sck_low.enter == 80 ns;\n"
  },
  {
    "id": "ws2812",
    "filename": "ws2812.wld",
    "title": "WS2812B NeoPixel (ws2812.wld)",
    "shortTitle": "WS2812B LED (.wld)",
    "badge": "4w · 5 @budgets · 800 kHz",
    "description": "Compiled verbatim from ocaml/dsl/examples/ws2812.wld via in-browser OCaml wlcc. Synthesizes exact 20 ns-quantized 1-wire pulse widths at 50 MHz (zero fractional-divider jitter) with 5 compile-time @budget proofs.",
    "expectedNote": "5/5 @budgets PASS · T0H=400 ns (20 clk), T1H=800 ns (40 clk), period=1240 ns (62 clk) on uo0.",
    "maxCycles": 3200,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "wires": [],
    "uioTies": [],
    "stimulus": [],
    "defines": {},
    "txFifo": ["0xA55A0F00", "0xFF005500"],
    "channels": [
      { "id": "uo0", "label": "uo0 · WS2812B DOUT", "kind": "uo", "bit": 0, "color": "#2dd4bf" }
    ],
    "source": "// WS2812B (\"NeoPixel\") 800 kHz 1-wire pulse-width LED protocol at 50 MHz (20 ns clock, clkdiv = 1).\n// Exact to the single 20 ns clock with zero fractional-divider jitter:\n//   0-bit: T0H = 400 ns (20 clk), T0L = 840 ns (42 clk = 400 ns pre-refill + 440 ns post-refill)\n//   1-bit: T1H = 800 ns (40 clk), T1L = 440 ns (22 clk), intra-word bit cell = 1240 ns (62 clk)\n// Push 24-bit GRB values left-aligned in TX FIFO bits [31:8].\n// Note: `bit_low` uses `autopull 24` and stalls low whenever the TX FIFO is empty (generating the\n// >50 us LED reset/latch gap between frames), so stall-free contracts begin after `bit_low.done`\n// and end at or before `bit_low.enter`.\nprotocol ws2812 {\n    clk 50 MHz;\n    clkdiv 1;\n    bit 1240 ns;\n    side_set 1;\n    shift_out left autopull 24;\n    pin dout = uo0;\n    side_pins dout;\n}\n\nreg bit;\n\nloop {\n    @point bit_low;\n    shift_out 1 -> bit side 0 for 440 ns;  // 22 clk low (T1L = 440 ns; stalls low when FIFO empty)\n    @point rise;\n    if (bit != 0) side 1 for 400 ns {      // 20 clk high (T0H = 400 ns)\n        @point one_hi;\n        drive side 1 for 400 ns;           // +20 clk high -> T1H = 800 ns; folds back-jump to bit_low\n    } else {\n        @point zero_lo;\n        drive side 0 for 400 ns;           // +20 clk low  -> T0L = 400 + 440 = 840 ns (no stall); free .wrap\n    }\n}\n\n@budget t0h:                  rise.enter -> zero_lo.enter avoid one_hi == 400 ns;\n@budget t1h:                  rise.enter -> bit_low.enter avoid zero_lo == 800 ns;\n@budget t0l_pre_refill:       zero_lo.enter -> bit_low.enter avoid one_hi == 400 ns;\n@budget t1l:                  bit_low.done -> rise.enter == 440 ns;\n@budget bit_loop_post_refill: bit_low.done -> bit_low.enter == 1240 ns;\n"
  },
  {
    "id": "dshot600",
    "filename": "dshot600.wld",
    "title": "DShot600 ESC (dshot600.wld)",
    "shortTitle": "DShot600 ESC (.wld)",
    "badge": "24w · 4 @budgets · CRC4",
    "description": "Compiled verbatim from ocaml/dsl/examples/dshot600.wld via in-browser OCaml wlcc. Liveness-allocates 4 registers (r0..r3), computes 4-bit ESC checksum inline, emits 16 PWM bits + 2-word synthesized 500-cycle idle gap.",
    "expectedNote": "4/4 @budgets PASS · 24/256w · exact 1844 cycles/frame (try Defines: GAP=100 to watch @budget live-update!).",
    "maxCycles": 2200,
    "clockMhz": 50,
    "pullUps": 0,
    "odMask": 0,
    "pinOutInit": 0,
    "pinOeInit": 0,
    "wires": [],
    "uioTies": [],
    "stimulus": [],
    "defines": {},
    "txFifo": ["0x0400", "0x07FF"],
    "channels": [
      { "id": "uo0", "label": "uo0 · DShot600 ESC", "kind": "uo", "bit": 0, "color": "#2dd4bf" }
    ],
    "source": "// DShot600 digital ESC protocol (600 kbit/s) at 50 MHz (20 ns clock, clkdiv = 1).\n// Frame: 16 bits MSB-first = (v << 4) | crc4, where v = (throttle[10:0] << 1) | telemetry\n//   crc4 = (v ^ (v >> 4) ^ (v >> 8)) & 0xF (computed in hardware core before transmission).\n// Bit timing (spec: 1666.7 ns period, T1H = 1250 ns [75%], T0H = 625 ns [37.5%]):\n//   50 MHz exact integer cycles (zero fractional jitter):\n//     Bit period = 1660 ns (83 clk, -0.4%)\n//     T1H        = 1240 ns (62 clk, -0.8%), T1L = 420 ns (21 clk)\n//     T0H        =  620 ns (31 clk, -0.8%), T0L = 1040 ns (52 clk)\n// Repeats last command via `pull noblock` (r0) when TX FIFO is empty.\nprotocol dshot600 {\n    clk 50 MHz;\n    clkdiv 1;\n    bit 1660 ns;\n    side_set 1;\n    shift_out left;\n    pin esc = uo0;\n    side_pins esc;\n    const GAP = 500;           // 10.0 us inter-frame idle-low gap (> 2 * 1.667 us)\n}\n\nreg last @ r0;                 // pinned to r0: `pull noblock` reloads r0 on empty FIFO\nreg frame;\nreg tmp;\nreg scratch;\n\nloop {\n    @point frame_start;\n    pull noblock side 0;       // load next 12-bit value, or repeat `last` (r0)\n    last = osr side 0;\n    frame = osr side 0;\n    frame &= 0xFFF side 0;     // v = throttle << 1 | telemetry (12 bits)\n    tmp = frame side 0;\n    tmp >>= 4 side 0;\n    tmp ^= frame side 0;       // v ^ (v >> 4)\n    scratch = frame side 0;\n    scratch >>= 8 side 0;\n    tmp ^= scratch side 0;     // v ^ (v >> 4) ^ (v >> 8)\n    tmp &= 15 side 0;          // 4-bit checksum\n    frame <<= 4 side 0;\n    frame |= tmp side 0;       // 16-bit DShot frame\n    osr = frame side 0;\n    shift_out 16 -> null side 0;   // align 16-bit frame to OSR[31:16] for MSB-first shift\n\n    repeat 16 side 0 {\n        @point rise;\n        shift_out 1 -> tmp side 1 for 20 ns;  // 1 clk high (rising edge)\n        if (tmp != 0) side 1 for 600 ns {     // +30 clk high = 620 ns (T0H)\n            drive side 1 for 620 ns;          // +31 clk high = 1240 ns (T1H)\n            @point fall1;\n            drive side 0 for 420 ns;          // 21 clk low (T1L; backedge absorbed)\n        } else {\n            @point fall0;\n            drive side 0 for 1040 ns;         // 52 clk low (T0L; branch + backedge absorbed)\n        }\n    }\n\n    @point gap_start;\n    delay GAP cycles side 0;   // synthesized 2-word exact 500-cycle (10.0 us) idle gap\n}\n\n@budget t0h:         rise.enter -> fall0.enter avoid fall1 == 620 ns;\n@budget t1h:         rise.enter -> fall1.enter avoid fall0 == 1240 ns;\n@budget bit_period:  rise.enter -> rise.enter avoid frame_start, gap_start == 1660 ns;\n@budget frame_total: frame_start.enter -> frame_start.enter == (1344 + GAP) cycles;\n"
  }
]);
