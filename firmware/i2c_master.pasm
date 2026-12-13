; I2C master using open-drain pins (OD_MASK) with clock-stretching support.
; Ticks per data bit: 4 + LOW_EXTRA low, 4 + HIGH_EXTRA high. The source's
; defaults are the Standard-mode preset: at CLKDIV 61 (48 MHz) a tick is
; 1.271 us, SCL is 5.083 us low and 6.354 us high, 87.43 kHz. The Fast-mode
; preset is LOW_EXTRA 1, HIGH_EXTRA 0 at CLKDIV 15: 1.563 + 1.25 us,
; 355.56 kHz. Assemble a preset with python -m pe.i2c_controller --rate 100|400
; (docs/guide.md).
; Each high phase is timed from the controller's own SCL read-back: the tick on
; which the WAIT sees SCL high, not the release. After that tick SCL stays high
; 3 + HIGH_EXTRA ticks (tHIGH), SDA falls for a repeated START after
; 4 + HIGH_EXTRA ticks (tSU;STA) and rises for a STOP after 3 + HIGH_EXTRA
; ticks (tSU;STO) (python -m pe.timing: t_high_wait, t_su_sta, t_su_sto).
; After a stretched clock released at any phase, the shortest tHIGH, tSU;STA
; and tSU;STO are 5.125, 6.396 and 5.125 us (Standard-mode) and 0.979, 1.292
; and 0.979 us (Fast-mode). That is the cycle model's figure less one clock,
; for a target that releases SCL just before the synchroniser's capturing edge
; (docs/isa.md section 2). Each beats its UM10204 minimum plus the mode's
; largest allowed rise time (1 us, 0.3 us) by at least 79 ns
; (test/model/test_i2c_presets.py). The high phase needs CLKDIV >= 3; below
; that the 2-clock input synchronizer delays the SCL read-back WAIT by a tick.
; Command words (TX FIFO):
;   [31:24] data byte (MSB first), [1:0] cmd: 0=WRITE 1=READ 2=START 3=STOP
;   [2] for READ: ack bit to send (0 = ACK, 1 = NACK)
; Replies (RX FIFO): WRITE -> [0] = ACK bit from target (0 = ACK); READ -> [7:0] data.
; Pins: OUT_BASE = SDA (count 1), IN_BASE = SDA; SDA/SCL given as defines.
;
; Every SCL release waits for the line with a timeout of TMO ticks (R3). On a
; timeout the master releases both lines, sets F1, and a WRITE or READ replies
; 0x100 (bit 8 set) instead, so the host is never left waiting.
; SDA is read back wherever the master drives it high: before a START, after a
; STOP, every bit of a written byte (each sampled while SCL is high, compared
; after the ACK) and a READ's NACK. A bit read back low (SDA stuck low, or
; another driver) is a bus fault: F1, and a WRITE or READ replies 0x200 (bit 9)
; instead (docs/fault-testing.md, finding 2). The ISR is empty between
; commands: every path that writes it ends in a PUSH.
; r0 = bit counter, r1 = command, r2 = command type, r3 = timeout budget.
;
; Timing annotations (python -m pe.timing -D SDA=0 -D SCL=1 firmware/i2c_master.pasm),
; for the defaults at CLKDIV 61. SCL phases as the master drives them, from each
; `pin SCL` to the next, inside a command (avoid=top: SCL low between commands
; lasts as long as the host makes it). Clock stretching lengthens the high phase,
; up to the TMO-tick timeout; with no stretching (stall=scl_wait:0, which needs
; CLKDIV >= 3) it is 5 ticks inside a byte and 10 around a START. The *_wait
; deadlines start at the tick the WAIT sees SCL high, so they hold whatever the
; release-to-high time is. START hold is 4 ticks.
; @assume clkdiv=61                               ; Standard-mode at 48 MHz: 1 tick = 1.271 us
; @deadline scl_high from=scl_hi to=scl_lo avoid=top min=5 max=2010 unit=tick reach=conditional "high, stretching up to the timeout"
; @deadline scl_high_ns from=scl_hi to=scl_lo avoid=top stall=scl_wait:0 min=5 max=10 unit=tick reach=conditional "high, no stretching"
; @deadline scl_low from=scl_lo to=scl_hi avoid=top min=4 max=8 unit=tick reach=conditional "low phase inside a command"
; @deadline t_high from=scl_hi to=scl_lo avoid=top min=192 reach=conditional "100 kHz: tHIGH >= 4.0 us (192 clk)"
; @deadline t_high_wait from=scl_wait to=scl_lo avoid=top min=240 reach=conditional "100 kHz: tHIGH >= 4.0 us + 1 us rise after the SCL read-back"
; @deadline t_low from=scl_lo to=scl_hi avoid=top min=226 reach=conditional "100 kHz: tLOW >= 4.7 us (226 clk)"
; @deadline t_su_sta from=start_wait to=start_hold avoid=top min=274 reach=conditional "100 kHz: repeated START setup >= 4.7 us + 1 us rise after the SCL read-back"
; @deadline t_su_sta_ns from=start_scl to=start_hold avoid=top stall=start_wait:0 min=274 reach=conditional "100 kHz: repeated START setup >= 4.7 us + 1 us rise"
; @deadline t_su_sto from=stop_wait to=stop_rise avoid=top min=240 reach=conditional "100 kHz: STOP setup >= 4.0 us + 1 us rise after the SCL read-back"
; @deadline t_hd_sta from=start_hold to=scl_lo min=192 "100 kHz: START hold >= 4.0 us (192 clk)"
.program i2c_master
.shift_out left
.shift_in left
.define TMO 2000
.define LOW_EXTRA 0               ; data-bit low phase extension in ticks
.define HIGH_EXTRA 1              ; high phase extension after the SCL WAIT, in ticks
top:
    pull block
    mov r1, osr
    mov r2, r1
    and r2, 3
    jmp !r2, do_write
    cmp r2, 1
    jmp z, do_read
    cmp r2, 2
    jmp z, do_start
do_stop:
    pin SDA, lo              [1]
    ldi r3, TMO
    pin SCL, hi                   ; @point scl_hi
    wait 1 pin SCL timeout r3     ; @point scl_wait @point stop_wait
    jmp t, stretch_timeout   [HIGH_EXTRA + 1]
    pin SDA, hi              [1]  ; STOP: SDA rises while SCL high  @point stop_rise
    jmp pin SDA, top              ; it did
    jmp sda_fault
do_start:
    pin SDA, hi
    ldi r3, TMO
    pin SCL, hi                   ; @point scl_hi @point start_scl
    wait 1 pin SCL timeout r3     ; @point scl_wait @point start_wait
    jmp t, stretch_timeout   [HIGH_EXTRA + 1]
    jmp !pin SDA, start_fault     ; SDA low with SCL high: no START
    pin SDA, lo              [3]  ; START: SDA falls while SCL high  @point start_hold
    pin SCL, lo              [1]  ; @point scl_lo
    jmp top
do_write:
    mov r0, ::osr                 ; r0[7:0] = the byte, bit-reversed
    out r1, 8                     ; r1 = the byte
    mov osr, ::r0                 ; and back to OSR[31:24], MSB first
    shl r1, 1                     ; what ISR holds after the ACK, but the ACK bit
    ldi r0, 7
wbit:                             ; low: out, ldi (+ pin lo, jmp of the previous bit)
    out pins, 1                   ; SDA = next data bit (SCL is low)
    ldi r3, TMO
    pin SCL, hi                   ; high: pin, wait, jmp, in  @point scl_hi
    wait 1 pin SCL timeout r3     ; clock stretching  @point scl_wait
    jmp t, stretch_timeout   [HIGH_EXTRA]
    in pins, 1                    ; read the bit back
    pin SCL, lo                   ; @point scl_lo
    jmp r0--, wbit       [LOW_EXTRA]
    pin SDA, hi                   ; release SDA for the ACK
    ldi r3, TMO
    pin SCL, hi                   ; @point scl_hi
    wait 1 pin SCL timeout r3     ; @point scl_wait
    jmp t, stretch_timeout   [HIGH_EXTRA]
    in pins, 1                    ; sample ACK: ISR = read-back << 1 | ACK
    pin SCL, lo                   ; @point scl_lo
    mov r0, isr
    xor r0, r1                    ; the ACK alone if every bit read back as sent
    cmp r0, 2
    jmp !c, sda_fault
    mov isr, r0
    push block
    jmp top
do_read:
    ldi r0, 7
    pin SDA, hi                   ; release SDA
rbit:                             ; low: ldi (+ pin lo [1], jmp of the previous bit)
    ldi r3, TMO
    pin SCL, hi                   ; high: pin, wait, jmp, in  @point scl_hi
    wait 1 pin SCL timeout r3     ; @point scl_wait
    jmp t, stretch_timeout   [HIGH_EXTRA]
    in pins, 1                    ; sample at the end of the high phase
    pin SCL, lo       [1 + LOW_EXTRA]  ; @point scl_lo
    jmp r0--, rbit
    and r1, 4                     ; ack bit to send
    jmp !r1, send_ack
    pin SDA, hi
    jmp ack_clk
send_ack:
    pin SDA, lo
ack_clk:
    ldi r3, TMO
    pin SCL, hi                   ; @point scl_hi
    wait 1 pin SCL timeout r3     ; @point scl_wait
    jmp t, stretch_timeout   [HIGH_EXTRA]
    mov r0, ~pins                 ; r0[0] = SDA read back, inverted
    pin SCL, lo                   ; @point scl_lo
    pin SDA, hi
    shl r0, 2
    and r0, r1                    ; r1 = 4 for a NACK: SDA must have been high
    jmp r0, sda_fault
    push block
    jmp top
start_fault:                      ; SCL low again, as after a START: a target
    pin SCL, lo              [1]  ; holding SDA for a clock edge gets it
sda_fault:                        ; SDA read back low where the master released it
    ldi r0, 0x200
    jmp fault
stretch_timeout:                  ; SCL held low by someone else for TMO ticks
    pin SDA, hi                   ; release the bus (SCL is already released)
    ldi r0, 0x100
fault:                            ; r0 = the reply
    flag set 1
    cmp r2, 2
    jmp !c, top                   ; START/STOP: no reply
    mov isr, r0
    push block
    jmp top
