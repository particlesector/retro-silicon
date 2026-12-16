; SPDX-License-Identifier: Apache-2.0
; cb: every CB-prefixed instruction, on each register, (HL), (IX+d) and
; (IY+d), and the accumulator rotates (RLCA, RRCA, RLA, RRA), for checking a
; build's Z80 against the reference in a frame. ZEXALL covers these too, but
; a board's frame check stops it long before its shift and rotate tests.
;
; Each instruction runs from RAM on 8 values with F at $00 and at $FF, every
; register (B, C, D, E, H, L, A) and the byte at (HL) or (IX+d) holding the
; value first. After it, B, C, D, E, H, L, A, F and the byte go through a
; CRC-16 (CCITT), one for each of 9 groups: CB 00-3F, 40-7F, 80-BF, C0-FF;
; DD CB 00-3F, FD CB 40-7F, DD CB 80-BF, FD CB C0-FF; and the 4 rotates.
; Then the display shows each group's CRC as a row of 16 blocks, the high bit
; first (white a 1, grey a 0), so a wrong row in a frame shows the group.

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

.ENUM $C000
crcs    DSB 18          ; the groups' CRCs, low byte first
crc     DW              ; the running CRC
afw     DW              ; F (low) and A (high) for a test
vi      DB              ; the value's index
fi      DB              ; F's index
opn     DB              ; the opcode
grp     DB              ; the group
res     DSB 9           ; B, C, D, E, H, L, A, F and the byte after a test
.ENDE
.DEFINE table $C100     ; the CRC table, 256 words
.DEFINE code  $C300     ; the instruction under test: 5 bytes, then RET
.DEFINE buf   $C320     ; the byte (HL), (IX+d) or (IY+d) points at
.DEFINE DISP  5         ; d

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
    ; The CRC table: entry i is i << 8 shifted 8 times through $1021
    ld ix, table
    ld c, 0
mk_entry:
    ld h, c
    ld l, 0
    ld b, 8
mk_bit:
    add hl, hl
    jr nc, mk_next
    ld a, h
    xor $10
    ld h, a
    ld a, l
    xor $21
    ld l, a
mk_next:
    djnz mk_bit
    ld (ix+0), l
    ld (ix+1), h
    inc ix
    inc ix
    inc c
    jr nz, mk_entry
    ; The groups
    xor a
    ld (grp), a
group:
    ld hl, $FFFF
    ld (crc), hl
    xor a
    ld (opn), a
op_loop:
    call make_code
    jr c, op_next       ; not in this group
    xor a
    ld (vi), a
val_loop:
    xor a
    ld (fi), a
f_loop:
    call run_one
    ld hl, fi
    inc (hl)
    ld a, (hl)
    cp 2
    jr nz, f_loop
    ld hl, vi
    inc (hl)
    ld a, (hl)
    cp 8
    jr nz, val_loop
op_next:
    ld hl, opn
    inc (hl)
    jr nz, op_loop
    ; The group's CRC
    ld a, (grp)
    add a, a
    ld e, a
    ld d, 0
    ld hl, crcs
    add hl, de
    ld de, (crc)
    ld (hl), e
    inc hl
    ld (hl), d
    ld hl, grp
    inc (hl)
    ld a, (hl)
    cp 9
    jr nz, group
    jp show

; Writes the instruction for group grp and opcode opn at code; carry set when
; the opcode isn't in the group (groups 0-7 take a quarter of the opcodes
; each, group 8 the 4 rotates).
make_code:
    ld a, (grp)
    cp 8
    jr z, mc_rot
    ld b, a             ; the quarter: group & 3, against opn's top 2 bits
    ld a, (opn)
    rlca
    rlca
    and 3
    ld c, a
    ld a, b
    and 3
    cp c
    scf
    ret nz
    ld hl, code
    ld a, b
    cp 4
    jr nc, mc_index
    ; CB op: LD HL,buf first when it reads (HL), else 3 NOPs
    ld a, (opn)
    and 7
    cp 6
    jr nz, mc_nops
    ld (hl), $21
    inc hl
    ld (hl), <buf
    inc hl
    ld (hl), >buf
    inc hl
    jr mc_cb
mc_nops:
    xor a
    ld (hl), a
    inc hl
    ld (hl), a
    inc hl
    ld (hl), a
    inc hl
mc_cb:
    ld (hl), $CB
    inc hl
    ld a, (opn)
    ld (hl), a
    inc hl
    ld (hl), $C9
    or a
    ret
mc_index:
    ; DD CB d op (groups 4 and 6) or FD CB d op (5 and 7), after a NOP
    ld (hl), 0
    inc hl
    and 1
    ld a, $DD
    jr z, mc_dd
    ld a, $FD
mc_dd:
    ld (hl), a
    inc hl
    ld (hl), $CB
    inc hl
    ld (hl), DISP
    inc hl
    ld a, (opn)
    ld (hl), a
    inc hl
    ld (hl), $C9
    or a
    ret
mc_rot:
    ; 07, 0F, 17, 1F: opn's bits 0-2 all set and 5-7 clear
    ld a, (opn)
    and $E7
    cp $07
    scf
    ret nz
    ld hl, code
    xor a
    ld (hl), a
    inc hl
    ld (hl), a
    inc hl
    ld (hl), a
    inc hl
    ld (hl), a
    inc hl
    ld a, (opn)
    ld (hl), a
    inc hl
    ld (hl), $C9
    or a
    ret

; One test: every register and the byte to value vi, F to $00 or $FF (fi),
; IX and IY to buf - d, the instruction, then the results into the CRC.
run_one:
    ld a, (vi)
    ld e, a
    ld d, 0
    ld hl, values
    add hl, de
    ld a, (hl)
    ld (afw + 1), a
    ld (buf), a
    ld a, (fi)
    neg                 ; 0 -> $00, 1 -> $FF
    ld (afw), a
    ld ix, buf - DISP
    ld iy, buf - DISP
    ld hl, (afw)
    push hl
    pop af
    ld b, a
    ld c, a
    ld d, a
    ld e, a
    ld h, a
    ld l, a
    call code
    ld (res + 4), hl
    push af
    pop hl
    ld (res + 6), hl    ; F, then A
    ld (res + 0), bc
    ld (res + 2), de
    ld a, (buf)
    ld (res + 8), a
    ; res holds C, B, E, D, L, H, F, A, byte: 9 bytes into the CRC
    ld hl, res
    ld b, 9
    ld de, (crc)
crc_byte:
    push bc
    push hl
    ld a, (hl)
    xor d
    ld l, a
    ld h, 0
    add hl, hl
    ld bc, table
    add hl, bc
    ld a, (hl)          ; the entry's low byte
    inc hl
    ld d, (hl)          ; its high byte
    ld c, a
    ld a, e
    xor d
    ld d, a             ; new high: old low ^ the entry's high
    ld e, c             ; new low: the entry's low
    pop hl
    pop bc
    inc hl
    djnz crc_byte
    ld (crc), de
    ret

; The display: tile 1 white, tile 2 grey, each group's CRC on its own row
show:
    ; Colour RAM: all black, then 1 white and 2 grey
    xor a
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld b, 32
    xor a
cram:
    out ($BE), a
    djnz cram
    ld a, 1
    out ($BF), a
    ld a, $C0
    out ($BF), a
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
    ; Group g's row: screen row 2 + 2g, columns 8-23, at $3800 + (row * 32 + 8) * 2
    ld ix, crcs
    ld hl, $3800 + (2 * 32 + 8) * 2
    ld c, 9
row:
    ld a, l
    out ($BF), a
    ld a, h
    or $40
    out ($BF), a
    ld e, (ix+0)
    ld d, (ix+1)
    ld b, 16
bit:
    sla e
    rl d
    ld a, 2
    jr nc, bit_out
    dec a
bit_out:
    out ($BE), a
    xor a
    out ($BE), a
    djnz bit
    inc ix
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

values:
    .db $00, $01, $7F, $80, $55, $AA, $96, $FF

vdp_regs:
    .db $04, $80, $80, $81, $FF, $82, $FF, $83, $FF, $84, $FF, $85, $FB, $86, $00, $87
    .db $00, $88, $00, $89, $FF, $8A
vdp_regs_end:
