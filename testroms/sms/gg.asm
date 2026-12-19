; SPDX-License-Identifier: Apache-2.0
; gg: what makes a Game Gear differ from a Master System, which no public test
; ROM checks: its ports, its 12-bit colours written a word at a time, and its
; 160 x 144 screen. Built as gg.gg, so emulators (MesenCE among them) run it as
; a Game Gear's.
;
; In order, it reads (with button 1 held from the start, and Start from frame
; 20, by the manifest's input script; the joypad, port $3E's and Start's reads
; come after 40 frames, as MesenCE's script gives its input only once a frame
; has polled for it):
;   $C000 at the start, where a BIOS leaves port $3E's value: $A8
;   port $00 at the start: $C0 (Start up, an export console)
;   ports $01 and $02 at the start, as the hardware starts them: $7F, $FF
;     (shown last, the two rows under the colours)
;   port $01 after $FF is written to it: $FF (bit 7 too: MesenCE keeps 7
;     bits, Gearsystem and MAME all 8)
;   ports $02 and $03 after $5A and $A5 are written: $5A, $A5
;   port $04 (the link's received byte, none): $FF
;   port $05 after $3C is written: $38 (bits 0-2 the serial status, read only:
;     nothing sent or received; MesenCE keeps them as written, Gearsystem and
;     MAME don't)
;   port $06 after $F0 is written (the PSG's stereo, written only): $FF
;   port $07 and port $3E (nothing below $40 but $00-$05): $FF, $FF
;   port $C0 and port $DC, the joypad with button 1 held: $EF, $EF
;   port $C2 (the Master System's joypad mirror, not the Game Gear's): $FF
;   a ROM byte, $E0, after $4C is written to port $3E (the cartridge and the
;   I/O ports off on a Master System, not on a Game Gear), and port $DC: $E0, $EF
;   port $00 at frame 40, Start held: $40
;   the NMIs taken (Start isn't Pause): 0
;   SP at the start, low byte then high: $F0, $DF (with no BIOS, the Game Gear
;     starts its Z80 with SP $DFF0, as a BIOS leaves it, not the chip's $FFFF:
;     Ecco the Dolphin pushes before it sets SP, and ran on Japanese Game Gears,
;     which have no BIOS; MAME and Gearsystem start it so)
;     (shown last, under the start's ports $01 and $02)
; Each shows as a row of 8 blocks (white a 1, grey a 0): the first 17 on
; screen rows 3-19, the start's ports $01 and $02 and SP on rows 16-19 beside
; them, on a green background when all 21 are as above, red when one isn't. Beside
; them, colours 3-15 as a column of blocks (12-bit: red c, green 15 - c, blue
; 5c mod 16), colour 14 written with the latch an even address left (colour
; 15's, $34, with $0F at colour 14's odd address: $F34), and white columns at
; the screen's first and last tile columns (6 and 25) for its edges.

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

.ENUM $C100
res     DSB 21          ; the values read
nmis    DB              ; the NMIs taken
.ENDE
.DEFINE N 17           ; the values in the first column of rows
.DEFINE NALL 21

.BANK 0 SLOT 0
.ORG $0000
    di
    im 1
    ld (res + 19), sp   ; SP as the console starts it
    ld sp, $DFF0
    jp main

.ORG $0066
    push af
    ld a, (nmis)
    inc a
    ld (nmis), a
    pop af
    retn

.ORG $0100
main:
    ld ix, res
    ld a, ($C000)
    ld (ix+0), a
    xor a
    ld (nmis), a
    in a, ($00)
    ld (ix+1), a
    in a, ($01)
    ld (ix+17), a
    in a, ($02)
    ld (ix+18), a
    ld a, $FF
    out ($01), a
    in a, ($01)
    ld (ix+2), a
    ld a, $5A
    out ($02), a
    in a, ($02)
    ld (ix+3), a
    ld a, $A5
    out ($03), a
    in a, ($03)
    ld (ix+4), a
    in a, ($04)
    ld (ix+5), a
    ld a, $3C
    out ($05), a
    in a, ($05)
    ld (ix+6), a
    ld a, $F0
    out ($06), a
    in a, ($06)
    ld (ix+7), a
    in a, ($07)
    ld (ix+8), a
    in a, ($3E)
    ld (ix+9), a

    ; The VDP: mode 4, display off; then 40 frames, by the status's frame flag
    ld hl, vdp_regs
    ld b, vdp_regs_end - vdp_regs
    ld c, $BF
    otir
    in a, ($BF)
    ld b, 40
frames:
    in a, ($BF)
    rlca
    jr nc, frames
    djnz frames
    in a, ($C0)
    ld (ix+10), a
    in a, ($DC)
    ld (ix+11), a
    in a, ($C2)
    ld (ix+12), a
    ld a, $4C           ; cartridge off (bit 6), I/O off (bit 2), work RAM on
    out ($3E), a
    ld a, (marker)
    ld (ix+13), a
    in a, ($DC)
    ld (ix+14), a
    ld a, $A8
    out ($3E), a
    in a, ($00)
    ld (ix+15), a
    ld a, (nmis)
    ld (ix+16), a

    ; VRAM cleared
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
    ; Tiles 0-15 ($0000): tile c is solid colour c, plane p set where bit p of c is
    xor a
    out ($BF), a
    ld a, $40
    out ($BF), a
    ld e, 0             ; the tile
tiles:
    ld b, 8
tile_row:
    ld d, e
    ld c, 4
tile_plane:
    xor a
    srl d
    jr nc, plane_out
    ld a, $FF
plane_out:
    out ($BE), a
    dec c
    jr nz, tile_plane
    djnz tile_row
    inc e
    ld a, e
    cp 16
    jr nz, tiles
    ; No sprites: the end marker at the start of the sprites' Y table ($3F00)
    xor a
    out ($BF), a
    ld a, $7F
    out ($BF), a
    ld a, $D0
    out ($BE), a
    ; The edges: tile 1 (white) in columns 6 and 25, rows 3-19
    ld hl, $3800 + (3 * 32 + 6) * 2
    ld b, N
edges:
    push bc
    call vaddr
    ld a, 1
    out ($BE), a
    ld de, (25 - 6) * 2
    add hl, de
    call vaddr
    ld a, 1
    out ($BE), a
    ld de, (32 - 25 + 6) * 2
    add hl, de
    pop bc
    djnz edges
    ; The colours' column: tile 3 + n in columns 17-23 of row 3 + n
    ld hl, $3800 + (3 * 32 + 17) * 2
    ld e, 3
ramp:
    call vaddr
    ld b, 7
ramp_tile:
    ld a, e
    out ($BE), a
    xor a
    out ($BE), a
    djnz ramp_tile
    push de
    ld de, 64
    add hl, de
    pop de
    inc e
    ld a, e
    cp 16
    jr nz, ramp
    ; Value n's row: columns 8-15 of row 3 + n; the last four in columns 17-24 of rows 16-19
    ld ix, res
    ld hl, $3800 + (3 * 32 + 8) * 2
    ld c, N
    call rows
    ld hl, $3800 + (16 * 32 + 17) * 2
    ld c, NALL - N
    call rows
    jp display

; Writes C values from IX as rows of 8 blocks, the first at HL, each 64 bytes (a row) on.
rows:
    call vaddr
    ld e, (ix+0)
    ld b, 8
bit:
    sla e
    ld a, 2
    jr nc, bit_out
    ld a, 1
bit_out:
    out ($BE), a
    xor a
    out ($BE), a
    djnz bit
    push de
    ld de, 64
    add hl, de
    pop de
    inc ix
    dec c
    jr nz, rows
    ret

display:
    ; The display on
    ld a, $40
    out ($BF), a
    ld a, $81
    out ($BF), a

    ; Pass or fail: every value against the table
    ld hl, res
    ld de, want
    ld b, NALL
    ld c, $F0           ; green's low byte (red 0, green 15)
check:
    ld a, (de)
    cp (hl)
    jr z, check_next
    ld c, $0F           ; red's
check_next:
    inc hl
    inc de
    djnz check
    ; Colour RAM, a word a colour: 0 green or red, 1 white, 2 grey, 3-15 the ramp; then colour 14
    ; from colour 15's latch
    xor a
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, c
    out ($BE), a
    xor a
    out ($BE), a
    ld a, $FF
    out ($BE), a
    ld a, $0F
    out ($BE), a
    ld a, $88
    out ($BE), a
    ld a, $08
    out ($BE), a
    ld e, 3
cram:
    ld a, 15            ; green 15 - c in the high nibble, red c in the low
    sub e
    rlca
    rlca
    rlca
    rlca
    or e
    out ($BE), a
    ld a, e             ; blue 5c mod 16
    add a, a
    add a, a
    add a, e
    and $0F
    out ($BE), a
    inc e
    ld a, e
    cp 16
    jr nz, cram
    ld a, 30            ; colour 15's even byte: $34 to the latch
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, $34
    out ($BE), a
    ld a, 29            ; colour 14's odd byte: $0F, with the latch
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, $0F
    out ($BE), a
done:
    jr done

; Sets the VDP's address to HL for a write.
vaddr:
    ld a, l
    out ($BF), a
    ld a, h
    or $40
    out ($BF), a
    ret

vdp_regs:
    .DB $06, $80        ; mode 4
    .DB $00, $81        ; display off
    .DB $FF, $82        ; name table $3800
    .DB $FF, $85        ; sprites $3F00
    .DB $FB, $86
    .DB $00, $87        ; border: colour 16
    .DB $00, $88, $00, $89, $FF, $8A
vdp_regs_end:

want:
    .DB $A8, $C0, $FF, $5A, $A5, $FF, $38, $FF, $FF, $FF, $EF, $EF, $FF, $E0, $EF, $40, $00, $7F, $FF, $F0, $DF

.ORG $3F00
marker:
    .DB $E0
