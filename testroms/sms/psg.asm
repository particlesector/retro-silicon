; SPDX-License-Identifier: Apache-2.0
; psg: the Master System's PSG (SN76489), written through every path its
; port has, for comparing the chip's state with MesenCE's at each write. The
; PSG is write-only, so the ROM checks nothing itself: the harness compares
; the state after each write, and the sound's CRC, with the references.
;
; Each table entry is a byte for port $7F and a wait after it, in units of
; about 85 T-states (5 PSG ticks); 0 writes the next byte at once, inside
; the same tick. Then the ports' mirrors ($7E, $40), the other instructions
; that write a port (OUT (C),r, OUT (C),0, OUTI, OTIR), and a last write,
; whose state check covers the one before it. The display stays off.

.MEMORYMAP
DEFAULTSLOT 0
SLOT 0 $0000 SIZE $8000
.ENDME
.ROMBANKMAP
BANKSTOTAL 1
BANKSIZE $8000
BANKS 1
.ENDRO
.SMSTAG

.BANK 0 SLOT 0
.ORG $0000
    di
    im 1
    ld sp, $DFF0
    jp main

.ORG $0066
    retn

.ORG $0100
main:
    ld hl, table
    ld d, (table_end - table) / 2
next:
    ld a, (hl)
    inc hl
    ld c, (hl)
    inc hl
    out ($7F), a
    inc c
    dec c
    jr z, done
wait:
    ld b, 5
inner:
    djnz inner          ; 5 x 13 - 5 = 60 T
    dec c               ; + 4
    jr nz, wait         ; + 12 (+ 7 for b): about 83 T a unit
done:
    dec d
    jr nz, next
    ; The mirrors: $7E and $40 are the same port on an export console
    ld a, $C7           ; tone 2 low bits 7
    out ($7E), a
    ld a, $01           ; high bits: $017
    out ($40), a
    ld b, 200
pause:
    djnz pause
    ; The other instructions that write a port: OUT (C),r, OUT (C),0 (an NMOS Z80 writes 0: a
    ; data byte of 0 to the latched register, tone 2's high bits), OUTI and OTIR
    ld c, $7F
    ld d, $9A           ; tone 0 at -20 dB
    out (c), d
    ld e, $C9           ; tone 2's low bits 9
    out (c), e
    .db $ED, $71        ; out (c),0
    ld hl, burst
    outi
    outi
    ld b, burst_end - burst - 2
    otir
    ld b, 200
pause2:
    djnz pause2
    ld a, $9F           ; the last write: its check covers the state before it
    out ($7F), a
forever:
    jr forever

; For OUTI and OTIR: tone 1 at $155, full volume, then the noise white at rate 2, -4 dB
burst:
    .db $A5, $15, $B0, $E6, $F2
burst_end:

; byte, wait
table:
    ; All off, then tone 0 at $0FE full volume
    .db $9F, 1, $BF, 1, $DF, 1, $FF, 1
    .db $8E, 0, $0F, 40, $90, 60
    ; Tone 0's high bits alone, and back-to-back data bytes within a tick
    .db $3F, 30, $00, 0, $07, 0, $0F, 25
    ; Tone 1 at 1 and tone 2 at 0: held at 1 on Sega's chip
    .db $A1, 0, $00, 10, $B4, 30, $C0, 0, $00, 10, $D8, 30
    ; A data byte to a volume register writes it (Alex Kidd, Micro Machines)
    .db $B0, 5, $07, 20, $0C, 20
    ; Periodic noise at each rate, then tone 2's, at full volume
    .db $E0, 60, $F0, 60, $E1, 120, $E2, 200, $E3, 50
    ; Tone 2 at $025 with the noise following it
    .db $C5, 0, $02, 150, $E3, 100
    ; White noise at each rate; a data byte to the noise register resets it too
    .db $E4, 80, $E5, 80, $E6, 120, $E7, 60, $06, 40, $05, 40, $E4, 0, $E4, 30
    ; Tone 2 changing under rate 3's noise
    .db $E7, 30, $C1, 20, $00, 30, $CF, 10, $3F, 60, $C3, 5, $01, 40
    ; Tone 0 short and long periods
    .db $82, 0, $00, 30, $83, 0, $00, 30, $8F, 0, $3F, 255
    ; A volume sweep on each channel
    .db $90, 2, $91, 2, $92, 2, $93, 2, $94, 2, $95, 2, $96, 2, $97, 2
    .db $98, 2, $99, 2, $9A, 2, $9B, 2, $9C, 2, $9D, 2, $9E, 2, $9F, 2
    .db $B0, 3, $B5, 3, $BA, 3, $BF, 3, $D0, 3, $D5, 3, $DA, 3, $DF, 3
    .db $F0, 3, $F5, 3, $FA, 3, $FF, 3
    ; A latch byte to tone 1 then a volume data byte meant elsewhere: it goes to tone 1's high bits
    .db $A4, 0, $1F, 30, $B2, 60
table_end:
