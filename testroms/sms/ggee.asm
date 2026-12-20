; SPDX-License-Identifier: Apache-2.0
; ggee: the 93C46 serial EEPROM some Game Gear cartridges save to (The Majors
; Pro Baseball, World Series Baseball and '95), beside Sega's mapper: $FFFC's
; bit 3 puts the chip at $8000 (written: bit 2 CS, bit 1 the clock, bit 0 DI;
; read: the bits last written, bit 1 set, bit 0 DO), and bit 7 resets it. No
; public test ROM checks it, and MesenCE has none (it maps cartridge RAM
; there); the list's `eeprom` gives the ROM the chip, as the games get it by
; their CRCs. The chip is new (every word $FFFF) at the start.
;
; In order, it reads:
;   0  $8000 with CS low: $03 (DO high)
;   1-2  word 0 of the new chip: $FF, $FF
;   3  $8000 with CS high, nothing started: $07 (ready)
;   4-5  word 5 after writing it $1234 while locked (as from power-up): $FF, $FF
;   6  $8000 with CS high after that: $07 (nothing written, so not busy)
;   7  $8000 with CS high just after writing word 5 $1234, unlocked: $06 (busy)
;   8-9  the polls of $8000 until it's ready, high byte first: about 1.75 ms
;   10-11  word 5: $12, $34
;   12 $8000 with CS high after a read command sent while busy (after writing
;      word 6 $A55A) and then waiting until ready: $07 (the start bit not taken,
;      so no read's 0 first)
;   13 $8000 after CS and the clock rise in one write with DI high, then a read
;      of word 5's 8 bits ("10", 000101): $07 (DO high: the start bit was the
;      opcode's 1, so 1 bit of the command is still to come; not $06, a read's
;      first 0)
;   14 the 17th bit of reading word 5: $07 (1s after the word)
;   15-16  word 5 after erasing it: $FF, $FF
;   17-18  word 7 after erase all, writing word 7 $0F0F, write all $FF00: $0F, $00
;   19-20  word 0 then: $FF, $00
;   21 $8000 with CS high just after an erase all and then $FFFC's bit 7: $07
;      (the reset ends the busy time)
;   22-23  word 9 after locking and writing it $0000: $FF, $FF (the erase all's)
; and leaves word 63 $BEEF (unlocked again) and word 9 $0000, for the save.
; Each shows as a row of 8 blocks (white a 1, grey a 0), rows 3-19 and then
; rows 3-9 of a second column, on a green background when all but the poll
; count (8-9, shown) are as above, red when one isn't.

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
res     DSB 24          ; the values read
ln      DB              ; the lines last written
.ENDE
.DEFINE N 17           ; the values in the first column of rows
.DEFINE NALL 24
.DEFINE EE $8000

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
    ld a, $08           ; the chip at $8000
    ld ($FFFC), a
    xor a
    call out
    ld a, (EE)
    ld (ix+0), a
    ld a, $80           ; read word 0
    call cmd
    call read16
    ld (ix+1), h
    ld (ix+2), l
    call cs_cycle
    ld a, (EE)
    ld (ix+3), a
    ; A write while locked
    ld a, $45           ; write word 5
    ld hl, $1234
    call cmd_data
    call cs_cycle
    ld a, (EE)
    ld (ix+6), a
    ld a, $85
    call cmd
    call read16
    ld (ix+4), h
    ld (ix+5), l
    ; Unlocked, a write and its busy time
    call unlock
    ld a, $45
    ld hl, $1234
    call cmd_data
    call cs_cycle
    ld a, (EE)
    ld (ix+7), a
    call poll
    ld (ix+8), h
    ld (ix+9), l
    ld a, $85
    call cmd
    call read16
    ld (ix+10), h
    ld (ix+11), l
    ; A read command while busy is dropped
    ld a, $46           ; write word 6
    ld hl, $A55A
    call cmd_data
    call cs_cycle
    ld a, $86           ; read word 6, while busy
    call cmd
    call poll
    ld a, (EE)
    ld (ix+12), a
    ; CS and the clock rising together give no start bit
    xor a
    call out
    ld a, $07
    call out
    ld a, $05
    call out
    ld a, $85
    call bits8
    ld a, (EE)
    ld (ix+13), a
    ; Reading past the word
    ld a, $85
    call cmd
    call read16
    call clock
    ld a, (EE)
    ld (ix+14), a
    ; Erase
    ld a, $C5           ; erase word 5
    call cmd
    call cs_cycle
    call poll
    ld a, $85
    call cmd
    call read16
    ld (ix+15), h
    ld (ix+16), l
    ; Erase all, a word, write all
    ld a, $20           ; erase all
    call cmd
    call cs_cycle
    call poll
    ld a, $47
    ld hl, $0F0F
    call cmd_data
    call cs_cycle
    call poll
    ld a, $10           ; write all
    ld hl, $FF00
    call cmd_data
    call cs_cycle
    call poll
    ld a, $87
    call cmd
    call read16
    ld (ix+17), h
    ld (ix+18), l
    ld a, $80
    call cmd
    call read16
    ld (ix+19), h
    ld (ix+20), l
    ; $FFFC's bit 7 ends the busy time
    ld a, $20
    call cmd
    call cs_cycle
    ld a, $88
    ld ($FFFC), a
    ld a, $08
    ld ($FFFC), a
    xor a
    call out
    ld a, $04
    call out
    ld a, (EE)
    ld (ix+21), a
    ; Locked, a write is dropped
    ld a, $00           ; lock
    call cmd
    ld a, $49
    ld hl, $0000
    call cmd_data
    call cs_cycle
    call poll
    ld a, $89
    call cmd
    call read16
    ld (ix+22), h
    ld (ix+23), l
    ; For the save: word 63 $BEEF, word 9 $0000
    call unlock
    ld a, $7F
    ld hl, $BEEF
    call cmd_data
    call cs_cycle
    call poll
    ld a, $49
    ld hl, $0000
    call cmd_data
    call cs_cycle
    call poll
    xor a
    call out
    jp draw

; Writes A to the chip's lines.
out:
    ld (ln), a
    ld (EE), a
    ret

; CS low, then high.
cs_cycle:
    xor a
    call out
    ld a, $04
    jp out

; Clocks the bit in carry in: DI set with the clock low, then the clock high, then low.
bit:
    ld a, $04
    adc a, 0
    call out
    or $02
    call out
    and $05
    jp out

; Clocks once with DI low.
clock:
    or a
    jp bit

; Clocks A's 8 bits in, the high bit first.
bits8:
    ld b, 8
bits8_next:
    rlca
    push af
    call bit
    pop af
    djnz bits8_next
    ret

; CS low then high, the start bit, then command A's 8 bits.
cmd:
    push af
    call cs_cycle
    scf
    call bit
    pop af
    jp bits8

; Command A, then HL's 16 bits.
cmd_data:
    call cmd
    ld a, h
    call bits8
    ld a, l
    jp bits8

; Unlocks (writing enabled).
unlock:
    ld a, $30
    jp cmd

; Clocks 16 bits out into HL, the high bit first, reading DO after each rising clock.
read16:
    ld hl, 0
    ld b, 16
read16_next:
    ld a, $06
    call out
    ld a, (EE)
    rra
    adc hl, hl
    ld a, $04
    call out
    djnz read16_next
    ret

; Polls DO (CS high) until it's high; HL the polls before it was.
poll:
    ld hl, 0
poll_next:
    ld a, (EE)
    rra
    ret c
    inc hl
    jr poll_next

; ---- The display ----
draw:
    ld hl, vdp_regs
    ld b, vdp_regs_end - vdp_regs
    ld c, $BF
    otir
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
    ; Tiles 1 and 2 ($0020): solid colours 1 and 2
    ld a, $20
    out ($BF), a
    ld a, $40
    out ($BF), a
    ld e, 1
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
    cp 3
    jr nz, tiles
    ; No sprites
    xor a
    out ($BF), a
    ld a, $7F
    out ($BF), a
    ld a, $D0
    out ($BE), a
    ; Value n's row: columns 7-14 of row 3 + n; the rest in columns 16-23 from row 3
    ld ix, res
    ld hl, $3800 + (3 * 32 + 7) * 2
    ld c, N
    call rows
    ld hl, $3800 + (3 * 32 + 16) * 2
    ld c, NALL - N
    call rows
    ; The display on
    ld a, $40
    out ($BF), a
    ld a, $81
    out ($BF), a
    ; Pass or fail: every value but the poll count against the table
    ld hl, res
    ld de, want
    ld b, NALL
    ld c, $F0           ; green's low byte (red 0, green 15)
check:
    ld a, b
    cp NALL - 8
    jr z, check_next
    cp NALL - 9
    jr z, check_next
    ld a, (de)
    cp (hl)
    jr z, check_next
    ld c, $0F           ; red's
check_next:
    inc hl
    inc de
    djnz check
    ; Colour RAM: 0 green or red, 1 white, 2 grey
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
done:
    jr done

; Writes C values from IX as rows of 8 blocks, the first at HL, each 64 bytes (a row) on.
rows:
    call vaddr
    ld e, (ix+0)
    ld b, 8
row_bit:
    sla e
    ld a, 2
    jr nc, row_out
    ld a, 1
row_out:
    out ($BE), a
    xor a
    out ($BE), a
    djnz row_bit
    push de
    ld de, 64
    add hl, de
    pop de
    inc ix
    dec c
    jr nz, rows
    ret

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
    .DB $03, $FF, $FF, $07, $FF, $FF, $07, $06, $00, $00, $12, $34, $07, $07, $07, $FF
    .DB $FF, $0F, $00, $FF, $00, $07, $FF, $FF
