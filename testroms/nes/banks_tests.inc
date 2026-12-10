; SPDX-License-Identifier: Apache-2.0
; banks: each mapper's settings (banks.s). bt_hi/bt_lo: the bank table in each 8 KB, $xE00.

.if MAPPER = 71 .or MAPPER = 232
font = $FB00                ; mkrom.py's copy of the hex digits, in every 8 KB
load_font:
    bit PPUSTATUS
    lda #$00
    sta PPUADDR
    sta PPUADDR
    ldx #0
@l: lda font,x
    sta PPUDATA
    inx
    bne @l
    rts
.endif

tests:
.if MAPPER = 71
    ; Camerica BF909x: a 16 KB bank at $8000 from $C000-$FFFF's writes; the last 16 KB at $C000.
    ldx #0
@b: stx tmp
    txa
    sta $FE00,x             ; the bank table: writes x
    lda #$80
    jsr prg_id
    lda #$A0
    jsr prg_id
    ldx tmp
    inx
    cpx #8
    bne @b
    lda #$C0
    jsr prg_id
    lda #$E0
    jsr prg_id
.elseif MAPPER = 232
    ; Camerica Quattro: $8000-$BFFF picks the 64 KB block (bits 4-3), $C000-$FFFF the 16 KB page
    ; in it (bits 1-0) at $8000; $C000 is the block's last page.
    lda #0
    sta tmp
@o: lda tmp
    asl a
    asl a
    asl a                   ; outer << 3
    tax
    sta $BE00,x
    ldx #0
@i: stx tmp+1
    txa
    sta $FE00,x
    lda #$80
    jsr prg_id
    lda #$C0
    jsr prg_id
    ldx tmp+1
    inx
    cpx #4
    bne @i
    inc tmp
    lda tmp
    cmp #4
    bne @o
.elseif MAPPER = 79 .or MAPPER = 148
    ; NINA-03/06 ($4100, address & $E100 = $4100) and Sachen SA-0037 ($8000-$FFFF): a 32 KB PRG
    ; bank (bit 3) and an 8 KB CHR bank (bits 2-0).
    ldx #0
@b: stx tmp
    txa
  .if MAPPER = 79
    sta $4100
  .else
    sta $FE00,x
  .endif
    lda #$80
    jsr prg_id
    lda #$00
    jsr chr_id
    lda #$1C
    jsr chr_id
    ldx tmp
    inx
    cpx #16
    bne @b
  .if MAPPER = 79
    lda #$0A                ; a mirror of the register: $5F00
    sta $5F00
    lda #$80
    jsr prg_id
    lda #$00
    jsr chr_id
    lda #$03                ; not a register: $4000-$40FF... $4200 (bit 8 clear)
    sta $4200
    lda #$80
    jsr prg_id
    lda #$00
    jsr chr_id
  .endif
.elseif MAPPER = 206
    ; Namco 108 (DxROM): $8000 picks R0-R7, $8001 sets it; R0 and R1 2 KB of CHR (bit 0
    ; ignored), R2-R5 1 KB at $1000-$1C00, R6 and R7 8 KB of PRG at $8000 and $A000; the last
    ; 16 KB fixed at $C000.
    ldx #0
@p: stx tmp
    lda #6
    sta $8000
    stx $8001
    lda #7
    sta $8000
    txa
    eor #$0F
    sta $8001
    lda #$80
    jsr prg_id
    lda #$A0
    jsr prg_id
    ldx tmp
    inx
    cpx #16
    bne @p
    lda #$C0
    jsr prg_id
    lda #$E0
    jsr prg_id
    ldx #0
@c: stx tmp
    txa
    asl a
    asl a
    asl a                   ; i * 8
    sta tmp+1
    lda #0
    sta $8000
    lda tmp+1
    ora #1
    sta $8001               ; R0 = i*8+1: $0000 = i*8, $0400 = i*8+1
    lda #1
    sta $8000
    lda tmp+1
    ora #5
    sta $8001               ; R1 = i*8+5: $0800 = i*8+4, $0C00 = i*8+5
    lda #2
    sta $8000
    lda tmp+1
    ora #2
    sta $8001
    lda #3
    sta $8000
    lda #63
    sec
    sbc tmp
    sta $8001
    lda #4
    sta $8000
    lda tmp
    asl a
    asl a
    sta $8001
    lda #5
    sta $8000
    lda tmp
    asl a
    asl a
    ora #3
    sta $8001
    lda #$00
    jsr chr_id
    lda #$04
    jsr chr_id
    lda #$08
    jsr chr_id
    lda #$0C
    jsr chr_id
    lda #$10
    jsr chr_id
    lda #$14
    jsr chr_id
    lda #$18
    jsr chr_id
    lda #$1C
    jsr chr_id
    ldx tmp
    inx
    cpx #8
    beq @cdone
    jmp @c
@cdone:
.else
  .error "no test for this mapper"
.endif
    rts
