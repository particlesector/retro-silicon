; SPDX-License-Identifier: Apache-2.0
; tms: the VDP's legacy TMS9918 modes, which a Master System draws when
; register 0's mode 4 bit is clear (F-16 Fighter and F-16 Fighting Falcon draw
; their play screens in Graphic II). No public test ROM checks them.
;
; Video RAM is filled with the high bytes of a 16-bit LCG (x * 5 + $3B, from
; $ACE1), so every pattern, colour and name entry differs; then the sprite
; patterns at $3800-$3BFF are each a box with a box inside, and the sprite
; table ($1B00) is written. The ROM steps through four pages, 64 frames each,
; counted from the end of that (about frame 28), all with sprites:
;   frames 0-63, Graphic II as F-16 sets it (name table $1800, patterns $0000,
;     colours $2000, each third of the screen its own 256 tiles), 16 x 16
;     sprites, the border colour 4
;   frames 64-127, Graphic II with registers 3 and 4's masks ($9F and $00:
;     every third the first 256 tiles' patterns and colours), 8 x 8 sprites
;     zoomed, the border colour 5
;   frames 128-191, Graphic I (name table $1C00, register 2's bit 0, which
;     mode 4 ignores; colours $2000, a byte for 8 tiles), 16 x 16 sprites
;     zoomed, their patterns at $3000, the border colour 13
;   frames 192-255, Multicolor (each name entry a 4 x 4 block of two colours
;     per 2 rows), 8 x 8 sprites, the border colour 10
; The sprites: 0-4 on one line (a line shows 4: the fifth is dropped, the
; overflow flag and its number, 4, set), 5 and 6 overlapping (collision),
; 7 with the early clock bit (32 pixels left: from X 20, its last 4 columns at the left edge), 8 of
; colour 0 (transparent), 9 at Y $F8 (over the top), 10 at X 250 (cut at the
; right edge), 11's Y $D0 (the table ends), 12 after it (never shown).
; Each frame's interrupt reads the status; the next frame shows it in the top
; row's first 8 name entries (tile 1 a 1, tile 2 a 0, bit 7 first) of both
; name tables.

.MEMORYMAP
DEFAULTSLOT 0
SLOT 0 $0000 SIZE $4000
SLOT 1 $4000 SIZE $4000
.ENDME
.ROMBANKMAP
BANKSTOTAL 2
BANKSIZE $4000
BANKS 2
.ENDRO
.EMPTYFILL $00

.ENUM $C000
stat    DB              ; the status, as the last interrupt read it
frame   DB              ; frames since the start
.ENDE

.BANK 0 SLOT 0
.ORG $0000
    di
    im 1
    ld sp, $DFF0
    jp main

.ORG $0038
    push af
    in a, ($BF)
    ld (stat), a
    pop af
    ei
    reti

.ORG $0066
    retn

.ORG $0100
main:
    ld a, $80           ; register 1: the display off
    out ($BF), a
    ld a, $81
    out ($BF), a
    ; Video RAM: the LFSR's bytes, from $0000
    xor a
    out ($BF), a
    ld a, $40
    out ($BF), a
    ld hl, $ACE1
    ld bc, $4000
fill:
    ld d, h             ; HL = HL * 5 + $3B
    ld e, l
    add hl, hl
    add hl, hl
    add hl, de
    ld de, $3B
    add hl, de
    ld a, h
    out ($BE), a
    dec bc
    ld a, b
    or c
    jr nz, fill
    ; Sprite patterns at $3800-$3BFF: every tile a box with a box inside, for the sprites to show
    xor a
    out ($BF), a
    ld a, $40 | $38
    out ($BF), a
    ld b, 128
spr_tiles:
    ld hl, box
    ld c, $BE
    push bc
    ld b, 8
    otir
    pop bc
    djnz spr_tiles
    ; The sprite table
    xor a
    out ($BF), a
    ld a, $40 | $1B
    out ($BF), a
    ld hl, sprites
    ld b, sprites_end - sprites
    ld c, $BE
    otir
    xor a
    ld (stat), a
    ld (frame), a
    call page
    in a, ($BF)         ; nothing pending
    ei

loop:
    halt
    ; The status, in both name tables' top rows
    ld d, $40 | $18
    call status_row
    ld d, $40 | $1C
    call status_row
    ; The next page every 64 frames
    ld a, (frame)
    inc a
    ld (frame), a
    and $3F
    jr nz, loop
    call page
    jr loop

; Writes the status's 8 bits as tiles 1 (set) and 2 (clear) at name entry 0 of the table at D << 8.
status_row:
    xor a
    out ($BF), a
    ld a, d
    out ($BF), a
    ld a, (stat)
    ld e, a
    ld b, 8
status_bit:
    sla e
    ld a, 1
    jr c, status_out
    ld a, 2
status_out:
    out ($BE), a
    djnz status_bit
    ret

; Sets registers 0-7 for the page of (frame) (its bits 6 and 7).
page:
    ld a, (frame)
    and $C0
    rrca
    rrca                ; the page's 16 bytes
    ld e, a
    ld d, 0
    ld hl, pages
    add hl, de
    ld b, 16
    ld c, $BF
    otir
    ret

pages:
    ; Graphic II as F-16's: 16 x 16 sprites
    .DB $02, $80, $E2, $81, $06, $82, $FF, $83, $03, $84, $36, $85, $07, $86, $F4, $87
    ; Graphic II, masked: 8 x 8 sprites zoomed
    .DB $02, $80, $E1, $81, $06, $82, $9F, $83, $00, $84, $36, $85, $07, $86, $F5, $87
    ; Graphic I: 16 x 16 sprites zoomed, name table $1C00, sprite patterns $3000
    .DB $00, $80, $E3, $81, $07, $82, $80, $83, $00, $84, $36, $85, $06, $86, $FD, $87
    ; Multicolor: 8 x 8 sprites
    .DB $00, $80, $E8, $81, $06, $82, $FF, $83, $00, $84, $36, $85, $07, $86, $FA, $87

box:
    .DB $FF, $81, $BD, $A5, $A5, $BD, $81, $FF

sprites:                ; Y, X, pattern, early clock and colour
    .DB 39, $20, 0, 2
    .DB 39, $38, 4, 3
    .DB 39, $50, 8, 6
    .DB 39, $68, 12, 7
    .DB 39, $80, 16, 9
    .DB 99, 100, 20, 15
    .DB 103, 106, 24, 11
    .DB 140, 20, 28, $8C
    .DB 140, 60, 32, 0
    .DB $F8, 200, 36, 13
    .DB 160, 250, 40, 14
    .DB $D0, 0, 0, 0
    .DB 60, 60, 44, 5
sprites_end:
