; SPDX-License-Identifier: Apache-2.0
; banks: retro-silicon's test of a discrete mapper's banking (testroms/nes's README). Built once
; for each mapper (ca65 -D MAPPER=n); mkrom.py lays the image out. Every 8 KB of PRG starts with
; its own number and ends with this code, so it runs from whichever bank is at $E000; every 1 KB of
; CHR holds the hex digits (tiles 0-15) and its own number (tile 16). For each bank setting the
; program reads the number at the start of each PRG window and the CHR tile's number, keeps them,
; then prints them, two hex digits each, eight to a row: the picture is the mapper's banking.
; A write to $8000-$FFFF goes to the bank table's byte equal to the value, so a mapper with bus
; conflicts sees the same value.

.ifndef MAPPER
.error "MAPPER must be defined"
.endif

PPUCTRL   = $2000
PPUMASK   = $2001
PPUSTATUS = $2002
PPUSCROLL = $2005
PPUADDR   = $2006
PPUDATA   = $2007

out   = $0300            ; the results
n_out = $00              ; how many
ptr   = $02              ; a PRG window to read
tmp   = $04

.segment "CODE"

reset:
    sei
    cld
    ldx #$FF
    txs
    inx
    stx PPUCTRL
    stx PPUMASK
    stx n_out
    bit PPUSTATUS
@vb1:
    bit PPUSTATUS
    bpl @vb1
@vb2:
    bit PPUSTATUS
    bpl @vb2
.if MAPPER = 71 .or MAPPER = 232
    jsr load_font           ; CHR RAM
.endif
    jsr tests
    jmp show

; A = the PRG window's high byte: keeps its bank's number.
prg_id:
    sta ptr+1
    lda #0
    sta ptr
    ldy #0
    lda (ptr),y
    jmp keep

; A = the CHR 1 KB window's high byte ($00-$1C): keeps the number of its tile 16.
chr_id:
    ora #$01                ; tile 16: $100 into the window
    bit PPUSTATUS
    sta PPUADDR
    lda #$00
    sta PPUADDR
    lda PPUDATA             ; the read buffer's old byte
    lda PPUDATA
    jmp keep

keep:
    ldx n_out
    sta out,x
    inx
    stx n_out
    rts

.include "banks_tests.inc"

; Prints the results from the top left, eight to a row, two hex digits and a space each.
show:
    bit PPUSTATUS
    lda #$3F
    sta PPUADDR
    lda #$00
    sta PPUADDR
    lda #$0F
    sta PPUDATA             ; black
    lda #$30
    sta PPUDATA             ; white
    sta PPUDATA
    sta PPUDATA
    ; clear the first nametable to tile $20 (blank: past the font, all zero)
    lda #$20
    sta PPUADDR
    lda #$00
    sta PPUADDR
    ldy #4
    ldx #0
    lda #$20
@clr:
    sta PPUDATA
    inx
    bne @clr
    dey
    bne @clr
    ldx #0                  ; result
@row:
    txa
    lsr a
    lsr a
    lsr a                   ; row = x / 8
    clc
    adc #2                  ; from row 2
    sta tmp
    lda #0
    lsr tmp
    ror a
    lsr tmp
    ror a
    lsr tmp
    ror a                   ; tmp:a = row * 32
    ora #2                  ; column 2
    pha
    lda tmp
    ora #$20
    sta PPUADDR
    pla
    sta PPUADDR
    ldy #8
@col:
    cpx n_out
    beq @done
    lda out,x
    lsr a
    lsr a
    lsr a
    lsr a
    sta PPUDATA
    lda out,x
    and #$0F
    sta PPUDATA
    lda #$20
    sta PPUDATA
    sta PPUDATA
    inx
    dey
    bne @col
    jmp @row
@done:
.if MAPPER = 71
    ; Mirroring: the header's (horizontal) puts $2800 on the other page from $2000, which shows.
    ; A write to $8000-$8FFF, which Codemasters' games make at boot, leaves it; a write to
    ; $9000-$9FFF (Fire Hawk's BF9097) gives one-screen mirroring from bit 4. After each, a row
    ; of 8s or 9s written at $2800 shows on screen only if $2800 is $2000's page.
    lda #$10
    sta $8001
    lda #$2A
    ldy #8
    jsr mark
    lda #$10
    sta $9000
    lda #$2A
    ldy #9
    jsr mark
.endif
    bit PPUSTATUS
    lda #0
    sta PPUSCROLL
    sta PPUSCROLL
    sta PPUCTRL
    lda #$0A                ; the background, its left column too
    sta PPUMASK
@forever:
    jmp @forever

.if MAPPER = 71
; Writes 16 of tile Y on row 20 (Y = 8: $2A80) or 22 (Y = 9: $2AC0) of the page at $2800
; (A = $2A).
mark:
    bit PPUSTATUS
    sta PPUADDR
    lda #$80
    cpy #8
    beq @lo
    lda #$C0
@lo:
    sta PPUADDR
    ldx #16
@m: sty PPUDATA
    dex
    bne @m
    rts
.endif

nmi:
irq:
    rti

.segment "TABLE"
banktab:
    .repeat 256, I
    .byte I
    .endrepeat

.segment "VECTORS"
    .word nmi, reset, irq
