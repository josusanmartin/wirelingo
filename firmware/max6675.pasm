; MAX6675 thermocouple-to-digital converter: the 16-bit read, with the
; conversion-time rule kept by the firmware. One core, 19 words.
; Maxim MAX6675 datasheet 19-2235 Rev 1 (3/02): Electrical Characteristics
; (timing rows), "Serial Interface" and "Open Thermocouple" (p. 5), Figures
; 1a, 1b and 2 (p. 6).
;
; Pins: CS (define; any output pad, a PIN instruction drives it), SCK = the
; side-set pin (an output pad), SO = IN_BASE (an input pad; give it a pull-up,
; see "no device" below).
; Tick: 125 ns (CLKDIV 6 at 48 MHz, no fraction). In ticks:
;   CS low to the first SCK rise 3 (375 ns; tCSS >= 100 ns)
;   SCK high 2, low 2 (250 ns each; tCH, tCL >= 100 ns): 2 MHz (fSCL <= 4.3 MHz)
;   SO is read by the instruction that raises SCK, 2 ticks after the fall that
;   shifted the bit out: the level 208 ns after that fall's pad edge (12 clocks
;   less the synchroniser's 2; tDO <= 100 ns), D15 333 ns after CS fell
;   (tDV <= 100 ns).
;   16 SCK cycles, then CS high.
; Conversion: CS high starts a conversion and CS low stops it (p. 5), and one
; takes at most 0.22 s. So CS stays high for (CONV + 1) * 64 ticks before
; every read: after the core starts and after each read. CONV 30000 = 240 ms.
; A request that comes sooner waits in the TX FIFO. A request that comes later
; is served at once (CS has been high longer than needed).
;
; Host protocol. TX FIFO: any word asks for one read. RX FIFO, one word per
; read: [15:0] the 16 bits as read, D15 first: [14:3] the temperature in
; 0.25 degC steps, [2] thermocouple open, [0] undefined (the device releases
; SO for D0); [18] = a copy of [2] (the device's own fault bit); [16] = no
; device: D15 or D1 was read as 1, which a MAX6675 never sends. With a pull-up
; on SO a missing or unpowered converter reads 0xFFFF and sets [16]; with SO
; pulled low it reads 0x0000, a legal 0 degC, and nothing can tell.
;
; Limits: one converter per core (one CS). After reset and until the core
; starts, the pads are 0: CS is low and the converter is held idle, which is
; harmless for a read-only part. The firmware does not average or convert to
; degrees.
.program max6675
.side_set 1 opt
.shift_in left
    pin CS, hi                        ; a conversion starts
.wrap_target
conv:
    ldi r1, CONV
cwait:
    jmp r1--, cwait           [63]    ; (CONV + 1) * 64 ticks with CS high
    pull block                        ; a request (CS stays high while waiting)
    pin CS, lo                        ; D15 appears on SO
    ldi r0, 15                [1]
bit:
    in pins, 1        side 1  [1]     ; read SO, SCK rises
    jmp r0--, bit     side 0  [1]     ; SCK falls: the next bit
    pin CS, hi                        ; the next conversion starts
    mov r0, isr                       ; the 16 bits
    mov r2, r0
    and r2, 4                         ; D2: thermocouple open
    ldi r3, 0x8002
    and r3, r0                        ; D15 and D1 are 0 from a MAX6675
    jmp !r3, ok
    or r2, 1
ok:
    in r2, 16                         ; [31:16] flags, [15:0] the bits
    in r0, 16
    push block
.wrap
