; Autonomous 3-Core Protocol Firewall & Translator — Core 1: Hardware Policy Firewall & Transformer
; System clock: 50.0 MHz (CLKDIV = 1 -> 1 tick = 1 clock = 20.0 ns)
;
; Policy:
;   Allowlist: 0x10 <= ADDR <= 0x1F (16 authorized addresses)
;   Blocked:   ADDR < 0x10 or ADDR > 0x1F -> silently drop on SPI (F1 never set),
;              increment on-chip drop counter (r3), and emit a 200 ns audit pulse on uo3 (FW_DROP).
;   Allowed:   translate ADDR -> TAG_ADDR = 0x80 | (ADDR & 0x0F) (maps 0x10..0x1F -> 0x80..0x8F),
;              increment on-chip pass counter (r2), and hand off (TAG_ADDR, DATA) to Core 2.
;
; Inter-core fabric (zero external pins, zero host SPI):
;   Ingress: V0..V3 (P24..P27, owned by Core 0) + Flag F0
;   Egress:  V4..V7 (P28..P31, owned by Core 1) + Flag F1
;   Audit:   FW_DROP = uo3 (P11, owned by Core 1)
;
; Register map (observable post-run via host SPI debug readback):
;   r2 = FW_PASS_COUNT (allowed & forwarded frames)
;   r3 = FW_DROP_COUNT (firewall-blocked frames)

.program firewall_xlat
.clkdiv 1
.shift_in left
.shift_out right
.in_pins v0
.out_pins v4 4

.define FW_DROP       uo3
.define ALLOW_MIN     0x10
.define ALLOW_MAX_P1  0x20
.define TAG_PREFIX    0x80

.wrap_target
fw_loop:
    wait 1 flag 0 clear             ; sleep until Core 0 delivers a verified frame
    in pins, 4                      ; read V0..V3 = ADDR[7:4]
    in pins, 4                      ; read V0..V3 = ADDR[3:0]
    in pins, 4                      ; read V0..V3 = DATA[7:4]
    in pins, 4                      ; read V0..V3 = DATA[3:0] -> ISR[15:0] = {ADDR, DATA}

    mov osr, isr                    ; OSR[15:0] = {ADDR, DATA}
    out r1, 8                       ; r1 = DATA[7:0] (shift_out right)
    out r0, 8                       ; r0 = ADDR[7:0]

    ; --- On-chip hardware allowlist check: 0x10 <= ADDR <= 0x1F ---
    cmp r0, ALLOW_MIN
    jmp c, fw_block                 ; ADDR < 0x10 -> BLOCK
    cmp r0, ALLOW_MAX_P1
    jmp !c, fw_block                ; ADDR >= 0x20 -> BLOCK

    ; --- Allowed: translate ADDR -> TAG_ADDR = 0x80 | (ADDR & 0x0F) ---
    and r0, 0x0F
    or  r0, TAG_PREFIX              ; r0 = TAG_ADDR (0x80..0x8F)
    shl r0, 8
    or  r0, r1                      ; r0 = {TAG_ADDR, DATA}
    mov osr, r0                     ; OSR[15:0] = {TAG_ADDR, DATA}
    add r2, 1                       ; FW_PASS_COUNT++

    ; Cycle-exact 4-nibble handoff to Core 2 over V4..V7 + Flag F1 (7 clocks = 140 ns)
    ; Order (shift_out right): DATA[3:0], DATA[7:4], TAG_ADDR[3:0], TAG_ADDR[7:4]
    out pins, 4                     ; t+0: V4..V7 = DATA[3:0] (visible t+1)
    flag set 1                      ; t+1: F1 = 1 (Core 2 wakes at t+2)
    nop                             ; t+2: hold DATA[3:0] steady for Core 2 read at t+3
    out pins, 4                     ; t+3: V4..V7 = DATA[7:4] (Core 2 reads DATA[3:0])
    out pins, 4                     ; t+4: V4..V7 = TAG_ADDR[3:0] (Core 2 reads DATA[7:4])
    out pins, 4                     ; t+5: V4..V7 = TAG_ADDR[7:4] (Core 2 reads TAG_ADDR[3:0])
    jmp fw_loop                     ; t+6: back to wait 1 flag 0 clear

fw_block:
    add r3, 1                       ; FW_DROP_COUNT++
    pin FW_DROP, hi [9]             ; 10-clock (200 ns) firewall drop audit pulse on uo3
    pin FW_DROP, lo
    jmp fw_loop                     ; Flag F1 never set -> strictly zero SPI egress activity
.wrap
