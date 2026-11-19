; Autonomous USB device with EP0 and one interrupt IN endpoint that reports pins.
; Uses 256 words including both descriptor tables.
; r1 = complement of the outstanding EP1 report, or zero when empty.
; Report bits 7:5 are zero on the chip, so every encoded report is nonzero.
; r2 and r3 retain the EP0 transfer state and current token filter.
; LR selects the SETUP continuation after its length and CRC pass.
.program usb_enum_ep1
.origin 0                          ; descriptors live in core 0's bank
.shift_in right
.in_pins 16                         ; low half of PINS is the report
.shift_out right
.define F_STALL 0
.define F_ADDR 1
.define F_SENT 2
.define F_EXP 3
.define F_SETUP 4
.define F_CFG 5
.define F_T1 6                    ; endpoint 1's DATA toggle (0: DATA0)
.define F_SENT1 7                 ; our endpoint-1 DATA awaits the host's ACK
.define EP1_K 0x10D               ; token tail XOR between endpoint 0 and 1 at any address
.define FILTER0 0x0008             ; token filter of address 0, endpoint 0
; Before each response the J that ends the host's EOP is awaited with a timeout
; (2.5 us of SE0 there is a bus reset). At full speed the J is already there
; when that WAIT is reached, so the instructions before it count toward the
; turnaround; at low speed (TURN 63) the 2-bit EOP outlasts them and the WAIT
; waits. J_LATE tells the turnaround delays which, so the answer goes out on
; the same clock as before at either speed (docs/fault-testing.md, finding 6).
.define J_LATE (TURN > 8)
.define CRC5_K 0x08                ; constant term of the software CRC5 (`addr_filter`)
    jmp reset
se0:
    jmp pin DP, idle
; ---------------------------------------------------------------- bus reset, idle
reset:                             ; power-up and bus reset: the default address
    ldi r3, FILTER0
    flag clr F_ADDR
    flag clr F_CFG
    flag clr F_STALL
    ldi r1, 0
    ldi r2, dev                    ; no transfer
    wait 1 pin DM                  ; J
idle:
    ldi r0, 120                    ; 2.5 us of SE0 is a bus reset
    wait 1 pin DM timeout r0
    jmp t, se0
    wait 0 pin DM                  ; a packet (any K in its SYNC will do: the
    jmp !pin DP, idle              ; line unit queues from its first edge), or SE0
                                   ; (a level: `wait fall` missed an SE0 that began
                                   ; within 2 clocks before it, i.e. a bus reset)
    in line, 16                    ; SYNC + PID
    jmp t, idle
    mov r0, ::isr                  ; 0x100 | rev8(PID) when the SYNC is right
    cmp r0, 0x14B                  ; ACK
    jmp z, got_ack
    cmp r0, 0x1C3                  ; DATA0
    jmp z, got_data0
    cmp r0, 0x1D2                  ; DATA1
    jmp z, got_data1
; ---------------------------------------------------------------- tokens
    flag clr F_SENT                ; the host's ACK must follow our DATA directly
    flag clr F_SENT1
    flag clr F_SETUP
    flag clr F_EXP
    in line, 16                    ; address, endpoint, CRC5 (or a SOF's frame)
    jmp t, idle                    ; too short
    in line, 1                     ; the frame must end here
    jmp !t, skip                   ; v0.3: `jmp !t`
tok_end:
    mov r0, ::isr                  ; the tail as the filter holds it
    cmp r0, r3
    jmp z, ours
    jmp !f F_ADDR, other           ; another address or endpoint, a SOF, a bad CRC5
    cmp r0, r2                     ; the new address, before we saw the ACK of
    jmp !z, idle                   ; SET_ADDRESS's status stage (it was lost):
commit:
    mov r3, r2
    flag clr F_ADDR
    ldi r2, dev
    jmp f F_SENT, clear_sent
ours:
    mov r0, isr
    cmp r0, 0x6980
    jmp z, got_in
not_in:
    cmp r0, 0xE180
    jmp z, expect
    cmp r0, 0x2D80
    jmp !z, idle
got_setup:
    flag set F_SETUP
    flag clr F_ADDR
expect:
    flag set F_EXP
    jmp idle
other:                             ; endpoint 1 at our address?
    xor r0, EP1_K
    cmp r0, r3
    jmp !z, idle
    jmp !f F_CFG, idle             ; it exists once configured
    mov r0, isr
    cmp r0, 0x6980
    jmp !z, idle
ep1_in:
    flag set F_SENT1               ; got_in's turnaround, then back to ep1_data
got_in:                            ; (no untimed WAIT here: a bus reset that
    ldi r0, 120                    ; runs on from the token's EOP must get out)
    wait 1 pin DM timeout r0       ; the host's EOP is over (J), or a bus reset:
    jmp t, se0                     ; SE0 (or K) for 121 ticks, no answer
    ldi r0, 0x80
    mov osr, r0 [TURN - 3 + J_LATE]
in_sync:
    out line, 8                    ; queue SYNC while choosing the PID
    jmp f F_SENT1, ep1_pid
    jmp f F_STALL, stall_pid
    jmp f F_ADDR, data1_pid
    mov r0, r2
    and r0, 0x100
    jmp z, data1_pid
data0_pid:
    ldi r0, 0xC3
    jmp send_pid
ep1_pid:
    jmp !f F_T1, data0_pid
data1_pid:
    ldi r0, 0x4B
send_pid:
    mov osr, r0
    out line, 8
    jmp f F_SENT1, ep1_data        ; endpoint 1's DATA (F_SENT1 is set only there)
    jmp f F_STALL, echo
    flag set F_SENT
    mov isr, r1                    ; save the report across EP0 DATA
    mov crc, ~null                 ; CRC16 over the payload
    jmp f F_ADDR, finish          ; SET_ADDRESS's status stage: no data
    jmp packet_len                 ; F_SENT selects the IN continuation
in_n:
    jmp !r0, finish                ; zero-length packet
    shl r0, 3
    sub r0, 1                      ; payload bits - 1
    mov r1, r2                     ; reuse r1 after saving the report in ISR
s_word:
    mov osr, [r1]                  ; v0.3 table read: the next 4 bytes (one more clock)
    add r1, 1
s_bit:                             ; through the CRC, LSB first
    out line, 1
    jmp r0--, s_more
    jmp finish                     ; the packet's last bit
s_more:
    jmp !osre, s_bit
    jmp s_word
finish:                            ; the CRC16, inverted, MSB first
    mov r1, ~crc
    mov osr, ::r1
    out null, 16
    out line, 16
    jmp f F_ADDR, addr_filter
restore:
    mov r1, isr                    ; recover the report before reading echo
; ---------------------------------------------------------------- packet ends
echo:                              ; our own packet comes back: drop it. First,
    ldi r0, 120 [2]
    jmp pin DP, skip               ; the first K has already arrived
    wait 1 pin DM timeout r0
    jmp t, se0                     ; SE0 for 2.5 us hid our own packet: a reset
skip:                              ; or the rest of one we don't want
    in line, 16
    jmp t, idle
    jmp skip
; ---------------------------------------------------------------- endpoint 1
stall_pid:
    ldi r0, 0x1E
    jmp send_pid
ep1_data:
    mov crc, ~null
    jmp r1, cached
    mov r1, ~pins                  ; complement: a captured report is never zero
cached:
    mov osr, ~r1
    mov isr, r1
    ldi r0, 15
    jmp s_bit
; ---------------------------------------------------------------- ACK
got_ack:
    mov isr, ~null
    in line, 4
    jmp !t, skip
    mov r0, ::isr
    cmp r0, 0xFFFF                 ; unread and received dribble bits are all ones
    jmp !z, idle
ack_end:
    jmp f F_SENT1, ack1
    jmp !f F_SENT, idle            ; not for our DATA
    jmp f F_ADDR, commit
    flag clr F_SENT
    jmp packet_len                 ; F_SENT is clear: advance after sizing
ack1:                              ; endpoint 1's packet went through
    flag clr F_SENT1
    flag tog F_T1                  ; v0.3: the other DATA toggle
    ldi r1, 0                     ; clear the accepted report
    jmp idle
clear_sent:
    flag clr F_SENT
    jmp idle
packet_len:                        ; r0 = min(8, bytes left)
    mov r0, r2
    shr r0, 10
    cmp r0, 8
    jmp c, pl_ret
    ldi r0, 8
pl_ret:
    jmp f F_SENT, in_n             ; IN payload length returned in r0
    shl r0, 10
    sub r2, r0                     ; bytes left - n
    add r2, 2                      ; the next packet's word
    xor r2, 0x100                  ; and the other DATA toggle
    jmp idle
addr_filter:                       ; r2 |= the CRC5 of (address, endpoint 0):
    mov r0, r2                     ; long division of the 11 bits, first bit
    shr r0, 3                      ; at bit 12 (13-bit ALU immediates); the
    and r0, 0x1FC0                 ; mask drops a CRC already there (a retry)
    ldi r1, 10
c5_bit:
    cmp r0, 0x1000
    jmp c, c5_next                 ; bit 12 clear
    xor r0, 0x1280                 ; x^5 + x^2 + 1 at bits 12, 9, 7
c5_next:
    shl r0, 1
    jmp r1--, c5_bit
    shr r0, 8                      ; the remainder was at bits 12..8
    xor r0, CRC5_K                 ; the 0x1F preset and final inversion
    or r2, r0
    jmp restore
; ---------------------------------------------------------------- DATA
got_data1:
    jmp f F_SETUP, skip            ; a SETUP's data stage is DATA0
got_data0:
    jmp !f F_EXP, skip
    flag clr F_EXP
    mov crc, ~null                 ; CRC16 over what follows the PID
    ldi r0, 31
    jmp !f F_SETUP, d_count
d_cap:                             ; read the first four SETUP bytes through the CRC
    in line, 1
    jmp t, idle
    jmp r0--, d_cap
setup_header:
    mov r0, isr                    ; bRequest and bmRequestType
    mov r2, ::isr                  ; reversed wValue
    ; Choose the return address while wLength and CRC are still arriving.
    ; The continuation runs after the handshake, never on rejection.
    cmp r0, 0x0680
    jmp z, get_desc_start
    cmp r0, 0x0500
    jmp z, set_addr_start
    cmp r0, 0x0900
    jmp z, set_cfg_start
    ldi r2, dev + 1 + (1 << 10)
    cmp r0, 0x0880
    jmp !z, check_status
    jmp !f F_CFG, capture_clamp
    ldi r2, cfg + 1 + (1 << 10)
capture_clamp:
    call d_count
    jmp clamp
check_status:
    ldi r2, dev + 1 + (2 << 10)
    sub r0, 0x80
    cmp r0, 3
    jmp c, capture_clamp
    call d_count
stall:
    flag set F_STALL
    jmp echo
d_count:
    ldi r0, 0                      ; bits from here on
.wrap_target
d_bit:                             ; 3 instructions per bit (full speed: 4 clocks)
    in line, 1                     ; through the CRC tap
    jmp t, d_end
    add r0, 1
.wrap
d_end:                             ; the ISR's low half is the last payload word
    jmp !f F_SETUP, d_crc          ; (a SETUP's wLength)
    cmp r0, 48                     ; 8 bytes + CRC16 in all
    jmp !z, idle
d_crc:
    mov r0, crc                    ; residue 0x800D (v0.3: one 16-bit compare)
    cmp r0, 0x800D
    jmp !z, idle                   ; bad: no handshake, the host retries
    ldi r0, 0xD280
    jmp f F_SETUP, handshake
    jmp !f F_STALL, handshake
    ldi r0, 0x1E80
handshake:
    mov osr, r0
    ldi r0, 120
    wait 1 pin DM timeout r0
    jmp t, se0 [TURN - 2 + 2 * J_LATE]
    out line, 16
    jmp !f F_SETUP, echo
    flag clr F_SETUP
    flag clr F_STALL
    ret                           ; dispatch after good length and CRC
get_desc_start:
    call d_count
get_desc:
    mov r0, r2
    and r0, 0xFF                   ; descriptor type, bit-reversed
    ldi r2, dev + (18 << 10)
    cmp r0, 0x80                   ; 1: device
    jmp z, clamp
    ldi r2, cfg + (25 << 10)
    cmp r0, 0x40                   ; 2: configuration
    jmp !z, stall                  ; strings, qualifier, ...
clamp:
    mov r0, isr                    ; wLength
    cmp r0, 32                    ; both tables are shorter than 32 bytes
    jmp !c, echo
    shl r0, 10
    cmp r0, r2
    jmp !c, echo
    and r2, 0x3FF
    or r2, r0
    jmp echo
set_addr_start:
    call d_count
set_addr:                          ; r2 = the address, bit-reversed (its filter
    flag set F_ADDR                ; is computed while the status stage's
    jmp echo
set_cfg_start:
    call d_count
set_cfg:                           ; validate wValue before changing configuration or toggles
    add r2, r2                     ; Z validates wValue, C is its bit 0
    jmp !z, stall
    ldi r1, 0
    flag clr F_CFG
    flag clr F_T1
    jmp !c, cfg_ok
    flag set F_CFG
cfg_ok:
    ldi r2, dev                    ; status stage: zero-length DATA1
    jmp echo
; ---------------------------------------------------------------- descriptors
; v0.3: a table of 32-bit words read by `mov osr, [r1]` (docs/isa.md §5.2), four
; bytes per word, the first in [7:0] (OUT shifts right, so it goes out first).
; r2's [7:0] is a word address here: a packet (8 bytes) is two words, so every
; transfer starts on a word (dev, cfg, dev+1 for 00 00 / 00, cfg+1 for 01). The
; bytes are pe.usbdev.DEVICE_DESC and CONFIG_DESC (test_usb_autonomous checks).
dev:                               ; device descriptor (18 bytes)
    .data 0x01100112               ; bLength 18, type 1, bcdUSB 1.10
    .data 0x08000000               ; class, subclass (GET_STATUS's 00 00), protocol, bMaxPacketSize0 8
    .data 0x56341209               ; idVendor 0x1209 (pid.codes), idProduct 0x5634
    .data 0x00000001               ; bcdDevice 0.01 (01: GET_CONFIGURATION, configured), iManufacturer, iProduct
    .data 0x00000100               ; iSerialNumber, bNumConfigurations 1 (+2 pad)
cfg:                               ; configuration + interface + endpoint (25 bytes)
    .data 0x00190209               ; bLength 9, type 2, wTotalLength 25
    .data 0x80000101               ; bNumInterfaces 1, bConfigurationValue 1, iConfiguration, bmAttributes
    .data 0x00040932               ; bMaxPower 100 mA; interface: bLength 9, type 4, number 0
    .data 0x00FF0100               ; alternate 0, 1 endpoint, class vendor, subclass 0
    .data 0x05070000               ; protocol 0, iInterface; endpoint: bLength 7, type 5
    .data 0x00080381               ; bEndpointAddress 0x81 (IN 1), interrupt, wMaxPacketSize 8
    .data 0x0000000A               ; bInterval 10 ms (+3 pad)
