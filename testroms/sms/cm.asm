; SPDX-License-Identifier: Apache-2.0
; cm: the Codemasters mapper, which picks a 16 KB bank for each slot by a write
; to $0000, $4000 or $8000; no game on hand for the Master System uses it (the
; Game Gear's Codemasters games do), so this checks it in a frame.
;
; A 64 KB cartridge with Codemasters' header: at $7FE6 a checksum and at $7FE8
; its complement, adding to $10000, which is how emulators (MesenCE among them)
; tell this mapper apart. Banks 1 to 3 are filled with their number; bank 0
; holds the program, with $E0 at $03F0 and $3F00.
;
; In order, it reads:
;   $7F00 and $BF00 from reset (slot 1 bank 1, slot 2 bank 0): 1, $E0
;   $BF00 after 3 is written to $8000: 3
;   $7F00 after 2 is written to $4000: 2
;   $BF00 after 5 is written to $8000 (5 wraps to 1 in 4 banks): 1
;   $BF00 after 2 is written to $FFFF (not a register here): 1
;   $03F0 and $3F00 with slot 0 on bank 3, from RAM (no first 1 KB kept): 3, 3
;   $03F0 with slot 0 on bank 0 again: $E0
;   $FFFF, the console's work RAM, which took the write: 2
; Each shows as a row of 8 blocks, the high bit first (white a 1, grey a 0),
; on a green background when all 10 are as above, red when one isn't.

.MEMORYMAP
DEFAULTSLOT 0
SLOT 0 $0000 SIZE $4000
SLOT 1 $4000 SIZE $4000
SLOT 2 $8000 SIZE $4000
.ENDME
.ROMBANKMAP
BANKSTOTAL 4
BANKSIZE $4000
BANKS 4
.ENDRO
.EMPTYFILL $00

.ENUM $C000
res     DSB 10          ; the values read
.ENDE
.DEFINE ram_code $C100  ; the slot 0 switch, run from RAM
.DEFINE N 10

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
    ld ix, res
    ld a, ($7F00)
    ld (ix+0), a
    ld a, ($BF00)
    ld (ix+1), a
    ld a, 3
    ld ($8000), a
    ld a, ($BF00)
    ld (ix+2), a
    ld a, 2
    ld ($4000), a
    ld a, ($7F00)
    ld (ix+3), a
    ld a, 5
    ld ($8000), a
    ld a, ($BF00)
    ld (ix+4), a
    ld a, 2
    ld ($FFFF), a
    ld a, ($BF00)
    ld (ix+5), a
    ld hl, slot0
    ld de, ram_code
    ld bc, slot0_end - slot0
    ldir
    call ram_code
    ld (ix+6), b
    ld (ix+7), c
    ld a, ($03F0)
    ld (ix+8), a
    ld a, ($FFFF)
    ld (ix+9), a
    jp show

; Copied to RAM: slot 0 on bank 3, its bytes at $03F0 and $3F00 into B and C,
; then bank 0 again.
slot0:
    ld a, 3
    ld ($0000), a
    ld a, ($03F0)
    ld b, a
    ld a, ($3F00)
    ld c, a
    xor a
    ld ($0000), a
    ret
slot0_end:

show:
    ; The VDP: mode 4, display off while VRAM is cleared
    ld hl, vdp_regs
    ld b, vdp_regs_end - vdp_regs
    ld c, $BF
    otir
    xor a
    out ($BF), a
    ld a, $40
    out ($BF), a
    ld de, $4000
clear:
    xor a
    out ($BE), a
    dec de
    ld a, d
    or e
    jr nz, clear
    ; Pass or fail: every value against the table
    ld hl, res
    ld de, want
    ld b, N
    ld c, $0C           ; green
check:
    ld a, (de)
    cp (hl)
    jr z, check_next
    ld c, $03           ; red
check_next:
    inc hl
    inc de
    djnz check
    ; Colour RAM: all black, then 0 green or red (the picture's background), 1 white and 2 grey
    xor a
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld b, 32
    xor a
cram:
    out ($BE), a
    djnz cram
    xor a
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, c
    out ($BE), a
    ld a, $3F
    out ($BE), a
    ld a, $15
    out ($BE), a
    ; Tile 1 ($0020): plane 0 set; tile 2 ($0040): plane 1 set
    ld a, $20
    out ($BF), a
    ld a, $40
    out ($BF), a
    ld b, 8
tile1:
    ld a, $FF
    out ($BE), a
    xor a
    out ($BE), a
    out ($BE), a
    out ($BE), a
    djnz tile1
    ld b, 8
tile2:
    xor a
    out ($BE), a
    ld a, $FF
    out ($BE), a
    xor a
    out ($BE), a
    out ($BE), a
    djnz tile2
    ; No sprites: the end marker at the start of the sprites' Y table ($3F00)
    xor a
    out ($BF), a
    ld a, $7F
    out ($BF), a
    ld a, $D0
    out ($BE), a
    ; Value n's row: screen row 2 + 2n, columns 12-19, at $3800 + (row * 32 + 12) * 2
    ld ix, res
    ld hl, $3800 + (2 * 32 + 12) * 2
    ld c, N
row:
    ld a, l
    out ($BF), a
    ld a, h
    or $40
    out ($BF), a
    ld e, (ix+0)
    ld b, 8
bit:
    sla e
    ld a, 2
    jr nc, bit_out
    dec a
bit_out:
    out ($BE), a
    xor a
    out ($BE), a
    djnz bit
    inc ix
    ld de, 2 * 32 * 2
    add hl, de
    dec c
    jr nz, row
    ; Display on, no interrupts
    ld a, $C0
    out ($BF), a
    ld a, $81
    out ($BF), a
done:
    jr done

want:
    .db 1, $E0, 3, 2, 1, 1, 3, 3, $E0, 2

vdp_regs:
    .db $04, $80, $80, $81, $FF, $82, $FF, $83, $FF, $84, $FF, $85, $FB, $86, $00, $87
    .db $00, $88, $00, $89, $FF, $8A
vdp_regs_end:

.ORG $03F0
    .db $E0
.ORG $3F00
    .db $E0

.BANK 1 SLOT 1
.ORG $0000
    .DSB $3FE6, 1
    .dw $1234           ; Codemasters' checksum...
    .dw $EDCC           ; ...and its complement: $10000 together
    .DSB $3FF0 - $3FEA, 1
    .db "TMR SEGA"      ; Sega's header, as games have it
    .DSB 8, 1

.BANK 2 SLOT 2
.ORG $0000
    .DSB $4000, 2

.BANK 3 SLOT 2
.ORG $0000
    .DSB $4000, 3
