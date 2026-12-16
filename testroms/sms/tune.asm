; SPDX-License-Identifier: Apache-2.0
; tune: about 10 seconds of music on the PSG, over and over, for hearing the
; console's sound: a lead on tone 0 that decays like a plucked string, a bass
; on tone 1, and a noise hit on the beats, with the screen a new colour at
; each note. The tune is retro-silicon's own. It runs from power-up without
; input, so `sms-hdmi` can play it on a board while the capture dongle
; records the sound, and the frame check has a colour and the sound a CRC.
;
; A song step is 6 bytes: tone 0's latch and data bytes (a latch of 0 rests
; the lead), tone 1's, a noise hit (1) or not (0), and the screen's colour.
; Each step lasts 8 envelope steps of about 68,000 T-states, about 0.15 s.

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
    ; Silence first: every channel off
    ld a, $9F
    out ($7F), a
    ld a, $BF
    out ($7F), a
    ld a, $DF
    out ($7F), a
    ld a, $FF
    out ($7F), a
    ; The VDP: mode 4, display off while VRAM is cleared
    ld hl, vdp_regs
    ld b, vdp_regs_end - vdp_regs
    ld c, $BF
    otir
    ; Clear all 16 KB of VRAM: every tile blank, the name table all tile 0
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
    ; No sprites: the end marker at the start of the sprites' Y table ($3F00)
    xor a
    out ($BF), a
    ld a, $7F
    out ($BF), a
    ld a, $D0
    out ($BE), a
    ; Display on, no interrupts
    ld a, $C0
    out ($BF), a
    ld a, $81
    out ($BF), a
song_start:
    ld hl, song
    ld b, (song_end - song) / 6
step:
    push bc
    ; The lead: its tone, or a rest
    ld a, (hl)
    inc hl
    ld c, (hl)
    inc hl
    ld (lead_on), a     ; nonzero: the lead plays this step; 0: it rests
    or a
    jr z, rest
    out ($7F), a
    ld a, c
    out ($7F), a
rest:
    ; The bass
    ld a, (hl)
    inc hl
    out ($7F), a
    ld a, (hl)
    inc hl
    out ($7F), a
    ld a, $B4           ; the bass at -8 dB
    out ($7F), a
    ; A noise hit: white noise at rate 1 (its write resets the shift register)
    ld a, (hl)
    inc hl
    ld (hit), a         ; nonzero: a hit this step
    or a
    jr z, no_hit
    ld a, $E5
    out ($7F), a
no_hit:
    ; The screen's colour: colour RAM entries 0 (the background) and 16 (the border)
    ld a, (hl)
    inc hl
    ld c, a
    xor a
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, c
    out ($BE), a
    ld a, 16
    out ($BF), a
    ld a, $C0
    out ($BF), a
    ld a, c
    out ($BE), a
    ; The envelope: the lead from 0 dB and the hit from -2 dB, each 4 dB quieter a step
    ld e, 0
env:
    ld a, (lead_on)
    or a
    ld a, $9F
    jr z, lead_vol
    ld a, e
    add a, a
    or $90
lead_vol:
    out ($7F), a
    ld a, (hit)
    or a
    ld a, $FF
    jr z, hit_vol
    ld a, e
    add a, a
    inc a
    or $F0
hit_vol:
    out ($7F), a
    ; About 68,000 T-states: 2,600 x 26
    push de
    ld de, 2600
wait:
    dec de
    ld a, d
    or e
    jr nz, wait
    pop de
    inc e
    ld a, e
    cp 8
    jr nz, env
    pop bc
    dec b
    jr nz, step
    jp song_start

; Mode 4; display off; the name table at $3800; the sprites' table at $3F00 and their tiles at $0000;
; the border from colour 16; no scrolling; the line counter at its most
vdp_regs:
    .db $04, $80, $80, $81, $FF, $82, $FF, $83, $FF, $84, $FF, $85, $FB, $86, $00, $87
    .db $00, $88, $00, $89, $FF, $8A
vdp_regs_end:

.ENUM $C000
lead_on DB
hit     DB
.ENDE

; Tone values: 3,579,545 / (32 x f)
.DEFINE C3 855
.DEFINE F2 641
.DEFINE G2 571
.DEFINE A2 508
.DEFINE C4 427
.DEFINE D4 381
.DEFINE E4 339
.DEFINE F4 320
.DEFINE G4 285
.DEFINE A4 254
.DEFINE B4 226
.DEFINE C5 214
.DEFINE D5 190
.DEFINE E5 170

; A step: the lead's note (or REST), the bass's note, a hit, a colour (%00BBGGRR)
.MACRO NOTE ARGS lead, bass, hit, colour
    .db $80 | (lead & $F), (lead >> 4) & $3F
    .db $A0 | (bass & $F), (bass >> 4) & $3F
    .db hit, colour
.ENDM
.MACRO REST ARGS bass, hit, colour
    .db 0, 0
    .db $A0 | (bass & $F), (bass >> 4) & $3F
    .db hit, colour
.ENDM

song:
    ; Bar 1: C
    NOTE C4, C3, 1, $30
    NOTE E4, C3, 0, $34
    NOTE G4, C3, 1, $38
    NOTE C5, C3, 0, $3C
    NOTE G4, C3, 1, $38
    NOTE E4, C3, 0, $34
    NOTE G4, C3, 1, $38
    REST C3, 0, $20
    ; Bar 2: A minor
    NOTE A4, A2, 1, $0C
    NOTE C5, A2, 0, $0D
    NOTE E5, A2, 1, $0E
    NOTE C5, A2, 0, $0D
    NOTE A4, A2, 1, $0C
    NOTE E4, A2, 0, $08
    NOTE A4, A2, 1, $0C
    REST A2, 0, $04
    ; Bar 3: F
    NOTE F4, F2, 1, $03
    NOTE A4, F2, 0, $07
    NOTE C5, F2, 1, $0B
    NOTE A4, F2, 0, $07
    NOTE F4, F2, 1, $03
    NOTE A4, F2, 0, $07
    NOTE C5, F2, 1, $0B
    NOTE D5, F2, 0, $0F
    ; Bar 4: G
    NOTE B4, G2, 1, $33
    NOTE D5, G2, 0, $37
    NOTE B4, G2, 1, $33
    NOTE G4, G2, 0, $23
    NOTE D4, G2, 1, $13
    NOTE G4, G2, 0, $23
    NOTE B4, G2, 1, $33
    REST G2, 1, $3F
    ; Bars 5 to 8: the same chords, the lead coming down
    NOTE E5, C3, 1, $30
    NOTE C5, C3, 0, $34
    NOTE G4, C3, 1, $38
    NOTE E4, C3, 0, $3C
    NOTE G4, C3, 1, $38
    NOTE C5, C3, 0, $34
    NOTE E5, C3, 1, $38
    REST C3, 0, $20
    NOTE E5, A2, 1, $0C
    NOTE C5, A2, 0, $0D
    NOTE A4, A2, 1, $0E
    NOTE E4, A2, 0, $0D
    NOTE C4, A2, 1, $0C
    NOTE E4, A2, 0, $08
    NOTE A4, A2, 1, $0C
    REST A2, 0, $04
    NOTE C5, F2, 1, $03
    NOTE A4, F2, 0, $07
    NOTE F4, F2, 1, $0B
    NOTE C4, F2, 0, $07
    NOTE F4, F2, 1, $03
    NOTE A4, F2, 0, $07
    NOTE C5, F2, 1, $0B
    NOTE A4, F2, 0, $0F
    NOTE G4, G2, 1, $33
    NOTE B4, G2, 0, $37
    NOTE D5, G2, 1, $33
    NOTE B4, G2, 0, $23
    NOTE G4, G2, 1, $13
    NOTE D4, G2, 0, $23
    NOTE C4, C3, 1, $3F
    REST C3, 1, $30
song_end:
