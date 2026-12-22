// SPDX-License-Identifier: Apache-2.0
// The Master System II's VDP (315-5246) in mode 4, NTSC: 342 dots a line, 262
// lines, the picture 192, 224 or 240 lines of 256 pixels. Its 16 KB of video
// RAM and 32 colours of CRAM are inside.
//
// Each dot does what MesenCE's VDP does in it (the Master System II's
// revision), and the README lists the timing: the background's fetches every
// 8 dots, the sprites' evaluation (two a slot) and their fetches in the
// border, the CPU's access slots between them, the line's events at dots 313,
// 315 and 316, and the line's end at 341. Each line's sprites are evaluated
// on the line before they show and fetched at its end.
// One thing differs from MesenCE, as the hardware does: sprites collide
// outside the picture too (FluBBa's VDPTest, "Offscreen Y, col").
//
// Clocks: one dot per `ce_dot`. The CPU's port accesses (`port_*`) come on
// other clocks, never on a `ce_dot` clock or the clock before one. Video RAM
// is two block RAMs of 8 K bytes (even and odd), read a 16-bit word at a time
// for the fetches (port A); the CPU's slots and its data-port reads use
// port B. A fetch's word comes a clock after its dot and is taken then.
//
// For a display (`vid_*`) it also gives a window of 240 lines, each the
// picture's 256 pixels: the picture in the middle, and the border colour on
// the lines above and below it (24 each way at 192 lines, 8 at 224, none at
// 240), as a TV shows the border. `vid_end` marks the window's last line's
// end, where a system keeping pace with a display waits, so that the next
// window's first line always comes the same 22 lines after.
//
// With `gg`, it is the Game Gear's: CRAM holds 32 colours of 12 bits, written
// a word at a time (an even address's byte to a latch, the odd address's low
// 4 bits with it, as the write comes rather than in a slot), and it starts
// from the Game Gear's power-up state, as MesenCE does. The Game Gear's
// screen is the middle 160 x 144 of the display's window (x 48-207, y 48-191).
//
// With mode 4 off (register 0's bit 2) it draws the TMS9918's legacy modes as
// MesenCE does: Graphic I, Graphic II (with registers 3 and 4's table masks)
// and Multicolor, in the same dots as mode 4's fetches (Multicolor's colour
// dot is the CPU's), each pixel from the Master System's fixed 16-colour
// table rather than CRAM (the border still CRAM's), and the TMS9918's sprites:
// 4 bytes each in a 128-byte table, evaluated one a slot, 4 a line (the
// fifth's number in the status's low bits), 8 x 8 or 16 x 16 and zoomed, one
// colour each, the early clock bit 32 pixels left, colour 0 transparent.
//
// Not built (MesenCE has them): the legacy text mode (M1), which no game on
// hand uses (it draws as Graphic I here), the Master System I's differences,
// PAL.
module sms_vdp #(
    parameter int START_CYCLE = 1,  // the dot and line the VDP starts at after a reset
    parameter int START_LINE  = 0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        ce_dot,
    input  logic        gg,         // the Game Gear's VDP (held through and after a reset)
    output logic        clearing,   // zeroing video RAM after a reset (8,192 clocks)

    // The CPU's ports: $7E/$7F read (the counters), $BE/$BF (data, control).
    input  logic        port_cnt,   // the access is to the counters (A7 A6 = 01), else data/control
    input  logic        port_a0,
    input  logic        port_rd,    // a read ends at this clock (its side effects)
    input  logic        port_wr,    // a write at this clock (data/control only)
    input  logic [7:0]  port_wdata,
    output logic [7:0]  port_rdata, // the byte a read gets, while the port is addressed
    input  logic        th_rise,    // TH-A or TH-B went from 0 to 1: latch the H counter

    output logic        irq,        // /INT (high = asserted)
    output logic        irq_on,     // a register write turning an interrupt on (0 to 1): /INT may rise for it
    output logic        pause_tick, // the dot where MesenCE samples Pause (VCounter becomes 261)
    output logic        frame_end,  // the line after the picture's last starts (MesenCE's frame end)

    output logic        pix_we,     // a pixel of the picture, at a ce_dot clock
    output logic [7:0]  pix_x,
    output logic [7:0]  pix_y,
    output logic [11:0] pix_color,  // its colour as CRAM holds it: on the Master System red bits 0-1,
                                    // green 2-3, blue 4-5; on the Game Gear red 0-3, green 4-7, blue 8-11
    output logic [8:0]  lines,      // the picture's lines: 192, 224 or 240

    output logic        vid_we,     // a pixel of the display's window, at a ce_dot clock
    output logic [7:0]  vid_x,
    output logic [7:0]  vid_y,      // its line in the window, 0 to 239
    output logic [11:0] vid_color,
    output logic        vid_end     // the window's last line ends
);
    // The kinds of fetch.
    typedef enum logic [3:0] {F_NONE, F_NT, F_TILE01, F_TILE23, F_EVAL, F_SPRX, F_SPR01, F_SPR23,
                              // a legacy mode's sprite fetches: Y, X, name, attributes, its pattern bytes
                              F_LSY, F_LSX, F_LST, F_LSA, F_LSP0, F_LSP1} fetch_t;

    // ---- Registers ----
    logic       m2, mode4, spr_left, line_ie, mask_col, hlock, vlock;  // register 0
    logic       zoom, tall, m3, m1, vbl_ie, disp;                      // register 1
    logic [3:1] nt;      // register 2: the name table at nt << 10 (bit 0 masked in mode 4)
    logic       nt0;     // register 2's bit 0 (a legacy mode's name table: {nt, nt0} << 10)
    logic [7:0] cta;     // register 3: a legacy mode's colour table at cta << 6
    logic [2:0] pta;     // register 4: a legacy mode's patterns at pta << 11
    logic [5:0] sat;     // register 5: the sprite table at sat << 8
    logic       sat0;    // register 5's bit 0 (a legacy mode's: {sat, sat0} << 7)
    logic       spg;     // register 6: sprite patterns at $2000 if set
    logic [1:0] spg_lo;  // register 6's bits 0-1 (a legacy mode's: {spg, spg_lo} << 11)
    logic [3:0] bgc;     // register 7: the border colour (from the sprites' palette)
    logic [7:0] hscroll, vscroll, lcount;  // registers 8, 9, 10
    logic [7:0] hs_latch, vs_latch, lc_latch;

    logic       vbl_pend, line_pend, ovf, coll, ovf_pend;
    logic       toggle;
    logic [1:0] code;
    logic [13:0] addr;
    logic [7:0] buffer;
    logic       buf_ld;   // the buffer's byte comes from port B's read at this clock
    logic       wpend, rpend;
    logic [7:0] hlatch;

    logic [11:0] cram [0:31];
    logic [7:0]  pal_latch;  // the Game Gear's: a colour's low byte, written at an even address

    logic [8:0] cyc, line, vcnt;  // the next dot, the line (Scanline), the V counter

    wire tall_mode = mode4 && m2 && (m3 || m1);
    wire leg = !mode4;               // a legacy TMS9918 mode
    wire mc  = leg && m3;            // Multicolor
    wire g2  = leg && m2 && !m3;     // Graphic II (else Graphic I)
    assign lines = !tall_mode ? 9'd192 : m3 ? 9'd240 : 9'd224;
    wire [8:0] nt_height = tall_mode ? 9'd256 : 9'd224;
    wire [13:1] nt_base = tall_mode ? {nt[3:2], 11'h380} : {nt[3:1], 10'd0};  // a word address

    // ---- Video RAM ----
    logic [7:0]  vram_e [0:8191];
    logic [7:0]  vram_o [0:8191];
    logic [12:0] va_addr;         // port A: a word for a fetch
    logic [15:0] va_q;
    logic [12:0] vb_addr;         // port B
    logic        vb_we_e, vb_we_o;
    logic [7:0]  vb_wdata;
    logic [15:0] vb_q;
    logic        vb_hi;           // the byte port B's read takes: odd
    // Port B is write-first: a byte written gives itself, as the Game Boy's video RAM's CPU port
    // does. GowinSynthesis can't build a read-before-write port into the GW5A's dual-port block RAM
    // (PA2122). A data-port read on the clock a pending write lands then takes the new byte.
    always_ff @(posedge clk) begin
        va_q <= {vram_o[va_addr], vram_e[va_addr]};
        if (vb_we_e) begin
            vram_e[vb_addr] <= vb_wdata;
            vb_q[7:0]       <= vb_wdata;
        end else
            vb_q[7:0] <= vram_e[vb_addr];
        if (vb_we_o) begin
            vram_o[vb_addr] <= vb_wdata;
            vb_q[15:8]      <= vb_wdata;
        end else
            vb_q[15:8] <= vram_o[vb_addr];
    end
    wire [7:0] vb_byte = vb_hi ? vb_q[15:8] : vb_q[7:0];
    wire [7:0] buf_now = buf_ld ? vb_byte : buffer;

    logic [12:0] clr_addr;

    // ---- The background's tiles: four, each drawn from 8 to 22 dots after its fetch began ----
    logic [13:2] bg_ta;      // the tile row's address, from the name table
    logic        bg_hflip;
    logic [7:0]  bg_p [0:3][0:3];  // [tile][plane]
    logic        bg_pri [0:3];
    logic        bg_pal [0:3];
    logic [9:0]  bg_idx;     // a legacy mode's tile (Graphic II: the screen's third in bits 8-9)
    logic [7:0]  leg_pat;    // its pattern byte, until its colour comes

    // ---- Sprites ----
    logic [3:0]  spr_n;      // sprites on this line
    logic signed [9:0] spr_x [0:7];
    logic [7:0]  spr_d [0:7][0:3];
    // A legacy mode's: sprite j is shifters 2j and 2j + 1 (16 x 16's right half), each one colour.
    logic [3:0]  sg_col [0:7];
    logic        spr_lg;     // the line's sprites are 16 x 16
    logic [3:0]  lrow [0:3];
    logic [7:0]  lattr [0:3];
    logic [13:0] lta [0:3];  // the pattern byte's address
    logic [7:0]  lsx [0:3];  // X
    logic [4:0]  ovf_idx;    // the fifth sprite's number, the status's low bits

    // The fetch being taken this clock (the dot before's).
    fetch_t      tk;
    logic [2:0]  tn;
    logic        tk_b;       // the fetch's byte: odd (a legacy mode's fetches read bytes)
    logic        tk_leg, tk_mc;
    logic [1:0]  tg;         // its tile's entry (cyc >> 3, mod 4)
    logic        tk_tall, tk_zoom, tk_left, tk_192, tk_spg;
    logic [8:0]  tk_vcnt;
    logic        tk_last;    // the sprite fetches' last: the line's sprites are fetched
    logic        tk_x;       // the fetch is from the kept list
    logic [2:0]  tk_vrow;    // the background tile's row
    logic        take;       // a fetch's word is here (the clock after its dot)

    // The colours a BIOS leaves in CRAM (entry 0 in the low bits)
    localparam logic [191:0] BIOS_CRAM = {
        6'h00, 6'h00, 6'h00, 6'h00, 6'h00, 6'h00, 6'h0F, 6'h00,
        6'h02, 6'h3F, 6'h16, 6'h07, 6'h0F, 6'h30, 6'h03, 6'h00,
        6'h00, 6'h00, 6'h00, 6'h00, 6'h00, 6'h00, 6'h3F, 6'h37,
        6'h3F, 6'h38, 6'h30, 6'h30, 6'h3F, 6'h3E, 6'h3F, 6'h00};

    // ---- What this dot does ----
    wire visible = line < lines;
    wire special = visible || vcnt == 9'd0 || vcnt == 9'd261;  // the active path's lines
    wire c_even  = !cyc[0];

    fetch_t      fk;
    logic [2:0]  fn;        // the sprite, for a sprite fetch
    logic        slot;      // the CPU's slot
    logic        fbv;       // the forced-blank/VBlank routine runs (its evaluation and slots)
    logic        eval_rst;  // the evaluation starts again at sprite 0, before this dot's
    logic        draw;
    logic [8:0]  so;        // the dot in the sprite fetches, from 264

    // The display's window: the picture, and the border's lines above and below it.
    wire [8:0] pad    = 9'd120 - (lines >> 1);          // 24, 8 or 0
    wire       win_lo = line < lines + pad;              // the picture and the border under it
    wire       win_hi = pad != 9'd0 && line >= 9'd262 - pad;  // the border over it
    wire [7:0] win_y  = 8'(win_lo ? line + pad : line + pad - 9'd262);
    wire       wdraw  = (win_lo || win_hi) && cyc >= 9'd8 && cyc < 9'd264;

    // Sprite evaluation's state.
    logic [7:0] ev_cnt;     // the next sprite, $FF stopped at $D0
    logic [3:0] ev_n;       // sprites in range
    logic [5:0] ev_idx [0:7];
    logic [3:0] ev_row [0:7];

    // Outside the picture, with the display on, the sprites still collide
    // (FluBBa's VDPTest: "Offscreen Y, col"), though they draw nothing and
    // can't overflow. The blanking lines' evaluation restarts every pass, so
    // its last whole pass is kept; port A fetches those sprites at 264-325
    // and the next line shifts them for collisions only. The CPU's slots on
    // port B are as they were.
    wire        xline = !(visible || vcnt == 9'd0 || line == 9'd261);  // fetches the kept list
    logic [5:0] cs_idx [0:7];
    logic [3:0] cs_row [0:7];
    logic [3:0] cs_n;
    logic       spr_ok;     // this line's sprites were fetched on the last
    logic       fetched;    // this line's sprites are fetched

    always_comb begin
        fk = F_NONE; fn = 3'd0; slot = 1'b0; fbv = 1'b0; eval_rst = 1'b0; draw = 1'b0;
        so = cyc - 9'd264;
        if (!disp) begin
            fbv  = 1'b1;
            draw = visible && cyc >= 9'd8 && cyc < 9'd264;
        end else if (cyc < 9'd264) begin
            if (special) begin
                if (cyc < 9'd256) begin
                    if (visible) begin
                        case (cyc[2:0])
                            3'd0: fk = F_NT;
                            3'd2: if (cyc[4:3] != 2'b00) fk = F_EVAL;
                            3'd4: fk = F_TILE01;
                            3'd6: if (!mc) fk = F_TILE23;  // Multicolor's colour is its pattern byte
                            default: ;
                        endcase
                    end else if (cyc[2:0] == 3'd2 && cyc[4:3] != 2'b00)
                        fk = F_EVAL;
                end
                draw = visible && cyc >= 9'd8;
                slot = c_even && fk == F_NONE;
            end else
                fbv = 1'b1;
        end else if (cyc < 9'd326) begin
            if (leg) begin
                // A legacy mode's: each sprite's Y, X, name, attributes, pattern, and 16 x 16's right half
                if (!xline)
                    case (so)
                        9'd0, 9'd12, 9'd34, 9'd46:  fk = F_LSY;
                        9'd2, 9'd14, 9'd36, 9'd48:  fk = F_LSX;
                        9'd4, 9'd16, 9'd38, 9'd50:  fk = F_LST;
                        9'd6, 9'd18, 9'd40, 9'd52:  fk = F_LSA;
                        9'd8, 9'd20, 9'd42, 9'd54:  fk = F_LSP0;
                        9'd10, 9'd22, 9'd44, 9'd56: if (tall) fk = F_LSP1;
                        default: ;
                    endcase
                fn[2:1] = so < 9'd12 ? 2'd0 : so < 9'd34 ? 2'd1 : so < 9'd46 ? 2'd2 : 2'd3;
                slot = c_even && fk == F_NONE;
            end else begin
                case (so)
                    9'd0, 9'd12, 9'd34, 9'd46: fk = F_SPRX;
                    9'd2, 9'd14, 9'd36, 9'd48: begin fk = F_SPRX; fn[0] = 1'b1; end
                    9'd4, 9'd16, 9'd38, 9'd50: fk = F_SPR01;
                    9'd6, 9'd18, 9'd40, 9'd52: fk = F_SPR23;
                    9'd8, 9'd20, 9'd42, 9'd54: begin fk = F_SPR01; fn[0] = 1'b1; end
                    9'd10, 9'd22, 9'd44, 9'd56: begin fk = F_SPR23; fn[0] = 1'b1; end
                    default: ;
                endcase
                fn[2:1] = so < 9'd12 ? 2'd0 : so < 9'd34 ? 2'd1 : so < 9'd46 ? 2'd2 : 2'd3;
                slot = c_even && (fk == F_NONE || xline);
            end
        end else if (c_even) begin
            if (special) begin
                fk = F_EVAL;
                eval_rst = cyc == 9'd326;
            end else
                slot = 1'b1;
        end
        if (fbv) begin
            if (cyc < 9'd256) begin
                // Mode 4's (a legacy mode evaluates nothing here)
                if (mode4 && (cyc == 9'd0 || ev_cnt >= 8'h40)) eval_rst = 1'b1;
                if (mode4 && cyc[1:0] == 2'd0) fk = F_EVAL;
                slot = cyc[1:0] == 2'd2;
            end else
                slot = c_even;
        end
        if (disp && !visible && spr_ok && cyc >= 9'd8 && cyc < 9'd264) draw = 1'b1;
    end

    // ---- Port A's address ----
    logic [7:0]  bg_off_y;   // the background's line for this line
    logic [3:0]  border;     // the line's first pixels in the border colour
    logic [8:0]  min_draw;
    logic [7:0]  spr_x_raw [0:7];  // a sprite's X, between its fetches
    logic [13:2] spr_ta [0:7];  // a sprite's tile row, between its fetches
    logic [7:1]  ev_i;      // the word of the sprite an evaluation starts at
    logic        fb;        // the byte a legacy mode's fetch takes: odd
    always_comb begin
        logic [4:0] tcol, trow;
        logic [13:0] lp, lc, ls;
        logic [4:0] li;
        tcol = hlock && line < 9'd16 ? cyc[7:3] : cyc[7:3] - hs_latch[7:3];
        trow = cyc >= 9'd192 && vlock ? line[7:3] : bg_off_y[7:3];
        ev_i = eval_rst || ev_cnt == 8'hFF ? 7'd0 : ev_cnt[7:1];
        // A legacy mode's byte addresses: the tile's pattern and colour (no scrolling), the sprites'
        li = eval_rst || ev_cnt == 8'hFF ? 5'd0 : ev_cnt[4:0];
        lp = mc ? {pta, bg_idx[7:0], line[4:3], line[2]}
           : g2 ? {pta[2], bg_idx[9:8] & pta[1:0], bg_idx[7:0], line[2:0]}
           :      {pta, bg_idx[7:0], line[2:0]};
        lc = g2 ? {cta[7], bg_idx[9:3] & cta[6:0], bg_idx[2:0], line[2:0]} : {cta, 1'b0, bg_idx[7:3]};
        ls = fk == F_LSP1 ? lta[fn[2:1]] + 14'd16 : lta[fn[2:1]];
        fb = 1'b0;
        case (fk)
            F_NT:     if (leg) begin va_addr = {nt, nt0, line[7:3], cyc[7:4]}; fb = cyc[3]; end
                      else va_addr = nt_base + {3'd0, trow, tcol};
            F_TILE01: if (leg) begin va_addr = lp[13:1]; fb = lp[0]; end else va_addr = {bg_ta, 1'b0};
            F_TILE23: if (leg) begin va_addr = lc[13:1]; fb = lc[0]; end else va_addr = {bg_ta, 1'b1};
            F_EVAL:   va_addr = leg ? {sat, sat0, li, 1'b0} : {sat, ev_i};
            F_SPRX:   va_addr = {sat, 1'b1, xline ? cs_idx[fn] : ev_idx[fn]};
            F_SPR01:  va_addr = {spr_ta[fn], 1'b0};
            F_SPR23:  va_addr = {spr_ta[fn], 1'b1};
            F_LSY:    va_addr = {sat, sat0, ev_idx[{1'b0, fn[2:1]}][4:0], 1'b0};
            F_LSX:    begin va_addr = {sat, sat0, ev_idx[{1'b0, fn[2:1]}][4:0], 1'b0}; fb = 1'b1; end
            F_LST:    va_addr = {sat, sat0, ev_idx[{1'b0, fn[2:1]}][4:0], 1'b1};
            F_LSA:    begin va_addr = {sat, sat0, ev_idx[{1'b0, fn[2:1]}][4:0], 1'b1}; fb = 1'b1; end
            F_LSP0, F_LSP1: begin va_addr = ls[13:1]; fb = ls[0]; end
            default:  va_addr = 13'd0;
        endcase
    end
    wire [7:0] tb = tk_b ? va_q[15:8] : va_q[7:0];  // a legacy mode's fetched byte


    // Two evaluations on one word (the sprites at ev_i and the next).
    logic [7:0] e_cnt;
    logic [3:0] e_n;
    logic       e_ovf;
    logic [4:0] e_ovf_i;    // a legacy mode's: the sprite that overflowed
    logic [5:0] e_idx [0:7];
    logic [3:0] e_row [0:7];
    always_comb begin
        logic [8:0] ln;
        logic [8:0] sy, h;
        logic [7:0] yb;
        sy = 9'd0; yb = 8'd0;
        e_cnt = ev_cnt; e_n = ev_n; e_ovf = 1'b0; e_ovf_i = 5'd0;
        for (int k = 0; k < 8; k++) begin e_idx[k] = ev_idx[k]; e_row[k] = ev_row[k]; end
        ln = tk_vcnt + 9'd17;
        if (ln >= 9'd262) ln = ln - 9'd262;
        h  = (tk_tall ? 9'd16 : 9'd8) << tk_zoom;
        // Mode 4 evaluates two sprites a slot, 8 a line; a legacy mode one, 4 a line.
        for (int e = 0; e < 2; e++) if (e == 0 || !tk_leg) begin
            logic [5:0] i;
            i  = e_cnt == 8'hFF ? 6'd0 : e_cnt[5:0];
            yb = i[0] && !tk_leg ? va_q[15:8] : va_q[7:0];
            sy = {1'b0, yb + 8'd17};
            if (tk_192 && sy[7:0] == 8'hE1)
                e_cnt = 8'hFF;
            else if (e_cnt != 8'hFF) begin
                e_cnt = e_cnt + 8'd1;
                if (ln >= sy && ln < sy + h) begin
                    if (e_n >= (tk_leg ? 4'd4 : 4'd8)) begin
                        e_ovf = 1'b1;
                        e_ovf_i = i[4:0];
                    end else begin
                        e_idx[e_n[2:0]] = i;
                        e_row[e_n[2:0]] = 4'((ln - sy) >> tk_zoom);
                        e_n = e_n + 4'd1;
                    end
                end
            end
        end
    end

    // ---- The pixel ----
    logic [11:0] pcolor;
    logic       p_coll;
    logic [7:0] sh_mask;     // the sprites that shift this pixel
    logic [7:0] px;
    always_comb begin
        logic       found;
        logic [3:0] s, bgcol;
        logic       pri, pal;
        logic [4:0] j;
        logic [1:0] te;
        logic [2:0] b;
        px = cyc[7:0] - 8'd8;
        bgcol = 4'd0; pri = 1'b0; pal = 1'b0;
        found = 1'b0; s = 4'd0; p_coll = 1'b0; sh_mask = 8'd0;
        for (int i = 0; i < 8; i++) begin
            logic signed [10:0] xs, xe, xx;
            logic [3:0] c;
            xx = {3'd0, px};
            xs = {spr_x[i][9], spr_x[i]};
            xe = xs + (zoom ? 11'sd16 : 11'sd8);
            c  = {spr_d[i][3][7], spr_d[i][2][7], spr_d[i][1][7], spr_d[i][0][7]};
            if ((mode4 ? 4'(i) < spr_n : 4'(i >> 1) < spr_n && (i % 2 == 0 || spr_lg)) && xx >= xs && xx < xe) begin
                sh_mask[i] = !zoom || (spr_x[i][0] ^ px[0]);  // zoomed: every other pixel
                if (c != 4'd0) begin
                    if (found) p_coll = 1'b1;
                    // a legacy mode's sprite of colour 0 draws nothing (and doesn't collide with a later one)
                    else if (mode4 || sg_col[i] != 4'd0) begin found = 1'b1; s = mode4 ? c : sg_col[i]; end
                end
            end
        end
        // The background
        j = px[4:0] - {1'b0, border};
        te = j[4:3];
        b  = 3'd7 - j[2:0];
        if (px < {4'd0, border}) begin
            bgcol = bgc; pri = 1'b0; pal = 1'b1;
        end else begin
            bgcol = {bg_p[te][3][b], bg_p[te][2][b], bg_p[te][1][b], bg_p[te][0][b]};
            pri = bg_pri[te]; pal = bg_pal[te];
        end
        pcolor = 12'd0;
        if (!disp || cyc < min_draw)
            pcolor = cram[{1'b1, bgc}];
        else if (!found || (pri && bgcol != 4'd0))
            pcolor = mode4 ? cram[{pal, bgcol}] : sg_color(bgcol == 4'd0 ? bgc : bgcol);
        else
            pcolor = mode4 ? cram[{1'b1, s}] : sg_color(s);
    end

    // The V counter as the CPU reads it, and the status.
    logic [8:0] vlim;
    assign vlim = m2 && m3 ? 9'h1FF : m2 && m1 ? 9'd234 : 9'd218;
    wire [7:0] vc_read = vcnt <= vlim ? vcnt[7:0] : vcnt[7:0] - 8'd6;  // VCounter - 262
    wire [7:0] status  = {vbl_pend, ovf, coll, mode4 ? 5'h1F : ovf_idx};
    always_comb
        if (port_cnt) port_rdata = port_a0 ? hlatch : vc_read;
        else          port_rdata = port_a0 ? status : buf_now;

    // ---- Port B: the CPU's slots, its data-port reads and the clear ----
    wire slot_w  = ce_dot && slot && wpend && code != 2'd3;
    wire slot_c  = ce_dot && slot && wpend && code == 2'd3 && !gg;
    always_comb begin
        vb_addr  = addr[13:1];
        vb_wdata = buf_now;
        vb_we_e  = slot_w && !addr[0];
        vb_we_o  = slot_w && addr[0];
        if (clearing) begin
            vb_addr = clr_addr; vb_wdata = 8'd0; vb_we_e = 1'b1; vb_we_o = 1'b1;
        end
    end

    function automatic logic [7:0] hcount(input logic [8:0] c);
        logic [8:0] t;
        logic [7:0] h;
        t = c + 9'd3;
        if (t >= 9'd342) t = t - 9'd342;
        h = t[8:1];
        hcount = h > 8'h93 ? h + 8'h55 : h;
    endfunction

    always_ff @(posedge clk) begin
        frame_end  <= 1'b0;
        pause_tick <= 1'b0;
        pix_we     <= 1'b0;
        vid_we     <= 1'b0;
        vid_end    <= 1'b0;
        if (rst) begin
            // MesenCE's state without a BIOS: on the Master System as a BIOS leaves it, on the Game Gear
            // its power-on registers (0 $06, 1 $80, 2-5 $FF, 6 $FB, 7 $F0, 10 $FF) and the rest 0
            {m2, mode4, spr_left, line_ie, mask_col, hlock, vlock} <= gg ? 7'b1100000 : 7'b1101100;
            {zoom, tall, m3, m1, vbl_ie, disp} <= gg ? 6'b000000 : 6'b000011;
            nt <= 3'h7; sat <= 6'h3F; spg <= 1'b0; bgc <= 4'd0;
            nt0 <= 1'b1; cta <= 8'hFF; pta <= 3'h7; sat0 <= 1'b1; spg_lo <= 2'b11;  // registers 2-5 $FF, 6 $FB
            ovf_idx <= 5'd0; spr_lg <= 1'b0; bg_idx <= 10'd0; leg_pat <= 8'd0;
            hscroll <= 8'd0; vscroll <= 8'd0; lcount <= 8'hFF;
            hs_latch <= 8'd0; vs_latch <= 8'd0; lc_latch <= gg ? 8'h00 : 8'hFC;
            vbl_pend <= !gg; line_pend <= 1'b0; ovf <= !gg; coll <= 1'b0; ovf_pend <= 1'b0;
            toggle <= 1'b0; code <= gg ? 2'd0 : 2'd1; addr <= gg ? 14'h0000 : 14'h3D6A;
            buffer <= 8'd0; buf_ld <= 1'b0;
            wpend <= 1'b0; rpend <= 1'b0; hlatch <= 8'd0; pal_latch <= 8'd0;
            cyc <= 9'(START_CYCLE); line <= 9'(START_LINE); vcnt <= 9'(START_LINE);
            bg_off_y <= 8'd0; border <= 4'd0; min_draw <= 9'd0;
            ev_cnt <= 8'd0; ev_n <= 4'd0; spr_n <= 4'd0; cs_n <= 4'd0; spr_ok <= 1'b0; fetched <= 1'b0;
            for (int k = 0; k < 8; k++) begin
                ev_idx[k] <= 6'd0; ev_row[k] <= 4'd0; spr_x[k] <= 10'sd0; spr_ta[k] <= 12'd0;
                cs_idx[k] <= 6'd0; cs_row[k] <= 4'd0;
                for (int p = 0; p < 4; p++) spr_d[k][p] <= 8'd0;
                sg_col[k] <= 4'd0;
            end
            take <= 1'b0; tk <= F_NONE; tk_b <= 1'b0; tk_leg <= 1'b0; tk_mc <= 1'b0;
            clearing <= 1'b1; clr_addr <= '0;
        end else begin
            if (clearing) begin
                clr_addr <= clr_addr + 13'd1;
                if (clr_addr == 13'h1FFF) clearing <= 1'b0;
            end
            // Port B's read lands in the buffer.
            if (buf_ld) begin buffer <= vb_byte; buf_ld <= 1'b0; end

            // ---- A fetch's word, the clock after its dot ----
            take <= 1'b0;
            if (take) begin
                case (tk)
                    F_NT: if (tk_leg) begin
                        bg_idx     <= {line[7:6], tb};
                        bg_pal[tg] <= 1'b0;
                        bg_pri[tg] <= 1'b0;
                    end else begin
                        logic [2:0] r;
                        r = va_q[10] ? 3'd7 - tk_vrow : tk_vrow;
                        bg_ta    <= {va_q[8:0], r};
                        bg_hflip <= va_q[9];
                        bg_pal[tg] <= va_q[11];
                        bg_pri[tg] <= va_q[12];
                    end
                    F_TILE01: if (tk_leg) begin
                        leg_pat <= tb;
                        // Multicolor: the byte's high nibble the left 4 pixels' colour, its low the right's
                        if (tk_mc)
                            for (int p = 0; p < 4; p++) bg_p[tg][p] <= {{4{tb[4 + p]}}, {4{tb[p]}}};
                    end else begin
                        bg_p[tg][0] <= bg_hflip ? rev(va_q[7:0]) : va_q[7:0];
                        bg_p[tg][1] <= bg_hflip ? rev(va_q[15:8]) : va_q[15:8];
                    end
                    F_TILE23: if (tk_leg) begin
                        // The pattern's 1s in the colour byte's high nibble, its 0s in its low, as 4 planes
                        for (int p = 0; p < 4; p++)
                            bg_p[tg][p] <= (leg_pat & {8{tb[4 + p]}}) | (~leg_pat & {8{tb[p]}});
                    end else begin
                        bg_p[tg][2] <= bg_hflip ? rev(va_q[7:0]) : va_q[7:0];
                        bg_p[tg][3] <= bg_hflip ? rev(va_q[15:8]) : va_q[15:8];
                    end
                    F_EVAL: begin
                        ev_cnt <= e_cnt; ev_n <= e_n;
                        if (e_ovf) ovf_pend <= 1'b1;
                        if (e_ovf && tk_leg && !ovf_pend) ovf_idx <= e_ovf_i;
                        for (int k = 0; k < 8; k++) begin ev_idx[k] <= e_idx[k]; ev_row[k] <= e_row[k]; end
                    end
                    F_SPRX: begin
                        spr_x_raw[tn] <= va_q[7:0];
                        spr_ta[tn] <= {tk_spg, (tk_tall ? {va_q[15:9], 1'b0} : va_q[15:8]), 3'd0}
                                    | {8'd0, tk_x ? cs_row[tn] : ev_row[tn]};
                    end
                    F_SPR01: begin
                        spr_d[tn][0] <= va_q[7:0];
                        spr_d[tn][1] <= va_q[15:8];
                    end
                    F_SPR23: begin
                        logic signed [9:0] xs;
                        logic [7:0] d0, d1, d2, d3;
                        xs = $signed({2'b00, spr_x_raw[tn]}) - (tk_left ? 10'sd8 : 10'sd0);
                        d0 = spr_d[tn][0]; d1 = spr_d[tn][1]; d2 = va_q[7:0]; d3 = va_q[15:8];
                        if (xs < 0) begin
                            logic [3:0] n;
                            n = 4'(-xs);
                            d0 = d0 << n; d1 = d1 << n; d2 = d2 << n; d3 = d3 << n;
                        end
                        spr_x[tn] <= xs;
                        spr_d[tn][0] <= d0; spr_d[tn][1] <= d1; spr_d[tn][2] <= d2; spr_d[tn][3] <= d3;
                        if (tk_last) begin
                            spr_n   <= tk_x ? cs_n : ev_n > 4'd8 ? 4'd8 : ev_n;
                            fetched <= 1'b1;
                        end
                    end
                    // A legacy mode's sprite j (shifters 2j and 2j + 1)
                    F_LSY: begin
                        logic [8:0] ln;
                        logic [7:0] d;
                        ln = tk_vcnt + 9'd17;
                        if (ln >= 9'd262) ln = ln - 9'd262;
                        // the row from Y read again: only its low bits, as Y may have changed since
                        d = (ln[7:0] - (tb + 8'd17)) & ((tk_tall ? 8'h0F : 8'h07) << tk_zoom);
                        lrow[tn[2:1]] <= 4'(d >> tk_zoom);
                    end
                    F_LSX: lsx[tn[2:1]] <= tb;
                    F_LST: lta[tn[2:1]] <= {spg, spg_lo, 11'({tb[7:2], tk_tall ? 2'b00 : tb[1:0], 3'd0})}
                                           | {10'd0, lrow[tn[2:1]]};
                    F_LSA: lattr[tn[2:1]] <= tb;
                    F_LSP0, F_LSP1: begin
                        logic signed [9:0] xs;
                        logic [7:0] d;
                        logic [2:0] k;
                        k  = {tn[2:1], tk == F_LSP1};
                        xs = $signed({2'b00, lsx[tn[2:1]]})
                           + (tk == F_LSP1 ? (tk_zoom ? 10'sd16 : 10'sd8) : 10'sd0)
                           - (lattr[tn[2:1]][7] ? 10'sd32 : 10'sd0);  // the early clock bit
                        d  = tb;
                        if (xs < 0) d = xs < -10'sd7 ? 8'd0 : d << 3'(-xs);
                        spr_x[k] <= xs;
                        spr_d[k][0] <= d; spr_d[k][1] <= 8'd0; spr_d[k][2] <= 8'd0; spr_d[k][3] <= 8'd0;
                        sg_col[k] <= lattr[tn[2:1]][3:0];
                        if (tk_last && (tk == F_LSP1 || !tk_tall)) begin
                            spr_n   <= ev_n > 4'd4 ? 4'd4 : ev_n;
                            spr_lg  <= tk_tall;
                            fetched <= 1'b1;
                        end
                    end
                    default: ;
                endcase
            end

            // ---- A dot ----
            if (ce_dot) begin
                tk <= fk; tn <= fn; tg <= cyc[4:3]; take <= fk != F_NONE;
                tk_b <= fb; tk_leg <= leg; tk_mc <= mc;
                tk_tall <= tall; tk_zoom <= zoom; tk_left <= spr_left; tk_192 <= !tall_mode;
                tk_spg <= spg; tk_vcnt <= vcnt; tk_last <= so == 9'd56 || (leg && !tall && so == 9'd54); tk_x <= xline;
                tk_vrow <= (cyc >= 9'd192 && vlock ? line[2:0] : bg_off_y[2:0]);
                // A blanking line's pass has ended: keep its list.
                if (fbv && disp && cyc != 9'd0 && cyc <= 9'd256 && ev_cnt >= 8'h40) begin
                    cs_n <= ev_n > 4'd8 ? 4'd8 : ev_n;
                    for (int k = 0; k < 8; k++) begin cs_idx[k] <= ev_idx[k]; cs_row[k] <= ev_row[k]; end
                end
                if (eval_rst) begin
                    ev_cnt <= 8'd0; ev_n <= 4'd0;
                    for (int k = 0; k < 8; k++) ev_idx[k] <= 6'd0;
                end

                // The pixel, then the sprites shift.
                if (wdraw) begin
                    vid_we <= 1'b1; vid_x <= px; vid_y <= win_y;
                    vid_color <= !visible ? cram[{1'b1, bgc}] : !disp && slot_c ? {6'd0, buf_now[5:0]} : pcolor;
                end
                if (draw) begin
                    pix_we <= visible; pix_x <= px; pix_y <= line[7:0];
                    pix_color <= !disp && slot_c ? {6'd0, buf_now[5:0]} : pcolor;
                    if (disp) begin
                        if (p_coll) coll <= 1'b1;
                        for (int k = 0; k < 8; k++)
                            if (sh_mask[k])
                                for (int p = 0; p < 4; p++) spr_d[k][p] <= spr_d[k][p] << 1;
                    end
                end

                // The CPU's slot.
                if (slot && wpend) begin
                    if (code == 2'd3 && !gg) cram[addr[4:0]] <= {6'd0, buf_now[5:0]};
                    addr  <= addr + 14'd1;
                    wpend <= 1'b0;
                end else if (slot && rpend) begin
                    vb_hi  <= addr[0];
                    buf_ld <= 1'b1;
                    addr   <= addr + 14'd1;
                    rpend  <= 1'b0;
                end

                // The line's events.
                if (cyc == 9'd313) hs_latch <= hscroll;
                if (cyc == 9'd315) begin
                    logic [8:0] v;
                    v = vcnt == 9'd261 ? 9'd0 : vcnt + 9'd1;
                    if (line == lines) vbl_pend <= 1'b1;
                    vcnt <= v;
                    if (v == 9'd261) pause_tick <= 1'b1;
                    if (ovf_pend) begin
                        ovf_pend <= 1'b0;
                        if (visible || v == 9'd0) ovf <= 1'b1;
                    end
                end
                if (cyc == 9'd316) begin
                    if (line <= 9'd191 || line == 9'd261) begin
                        if (lc_latch == 8'd0) begin
                            lc_latch  <= lcount;
                            line_pend <= 1'b1;
                        end else
                            lc_latch <= lc_latch - 8'd1;
                    end else
                        lc_latch <= lcount;
                end

                // The line's end.
                if (cyc == 9'd341) begin
                    logic [8:0] l, oy;
                    logic [7:0] vsl;
                    l   = line + 9'd1;
                    vsl = vs_latch;
                    if (l == lines) frame_end <= 1'b1;
                    if (l == lines + pad) vid_end <= 1'b1;
                    else if (l >= 9'd262) begin
                        l = 9'd0;
                        vsl = vscroll;
                        vs_latch <= vscroll;
                    end
                    line <= l;
                    border <= !mode4 || (hlock && l < 9'd16) ? 4'd0 : {1'b0, hs_latch[2:0]};
                    min_draw <= !disp ? 9'd342 : mask_col && mode4 ? 9'd16 : 9'd8;
                    spr_ok  <= fetched;
                    fetched <= 1'b0;
                    oy = l + {1'b0, vsl};
                    if (oy >= nt_height) oy = oy - nt_height;
                    bg_off_y <= oy[7:0];
                    cyc <= 9'd0;
                end else
                    cyc <= cyc + 9'd1;
            end

            // ---- The CPU's port accesses ----
            if (th_rise) hlatch <= hcount(cyc);
            if (port_rd && !port_cnt) begin
                toggle <= 1'b0;
                if (port_a0) begin
                    vbl_pend <= 1'b0; line_pend <= 1'b0; ovf <= 1'b0; coll <= 1'b0; ovf_idx <= 5'd0;
                end else begin
                    vb_hi  <= addr[0];
                    buf_ld <= 1'b1;
                    addr   <= addr + 14'd1;
                end
            end
            if (port_wr) begin
                if (port_a0) begin
                    if (toggle) begin
                        code <= port_wdata[7:6];
                        addr <= {port_wdata[5:0], addr[7:0]};
                        if (port_wdata[7:6] == 2'd0) rpend <= 1'b1;
                        if (port_wdata[7:6] == 2'd2)
                            case (port_wdata[3:0])
                                4'd0: {vlock, hlock, mask_col, line_ie, spr_left, mode4, m2} <= addr[7:1];
                                4'd1: {disp, vbl_ie, m1, m3, tall, zoom} <= {addr[6:3], addr[1:0]};
                                4'd2: {nt, nt0} <= addr[3:0];
                                4'd3: cta <= addr[7:0];
                                4'd4: pta <= addr[2:0];
                                4'd5: {sat, sat0} <= addr[6:0];
                                4'd6: {spg, spg_lo} <= addr[2:0];
                                4'd7: bgc <= addr[3:0];
                                4'd8: hscroll <= addr[7:0];
                                4'd9: vscroll <= addr[7:0];
                                4'd10: lcount <= addr[7:0];
                                default: ;
                            endcase
                    end else
                        addr <= {addr[13:8], port_wdata};
                    toggle <= !toggle;
                end else begin
                    toggle <= 1'b0;
                    buffer <= port_wdata;
                    buf_ld <= 1'b0;
                    if (gg && code == 2'd3) begin
                        // The Game Gear's CRAM takes a colour a word at a time, at once (MesenCE's, not
                        // in a slot): the even byte to a latch, the odd byte's low 4 bits with it.
                        if (addr[0]) cram[addr[5:1]] <= {port_wdata[3:0], pal_latch};
                        else         pal_latch <= port_wdata;
                        addr <= addr + 14'd1;
                    end else
                        wpend <= 1'b1;
                end
            end
        end
        // CRAM's reset: the colours a BIOS leaves (the Game Gear's: 0, MesenCE's RAM at power-up)
        if (rst) begin
            for (int k = 0; k < 32; k++) cram[k] <= gg ? 12'd0 : {6'd0, BIOS_CRAM[k*6 +: 6]};
        end
    end


    function automatic logic [7:0] rev(input logic [7:0] v);
        for (int k = 0; k < 8; k++) rev[k] = v[7 - k];
    endfunction

    // A legacy mode's colour c: the Master System's fixed table, as CRAM holds a colour (MesenCE's)
    localparam logic [95:0] SG_PAL = {
        6'h3F, 6'h15, 6'h33, 6'h04, 6'h0F, 6'h05, 6'h03, 6'h02,
        6'h3C, 6'h01, 6'h30, 6'h10, 6'h0C, 6'h08, 6'h00, 6'h00};
    function automatic logic [11:0] sg_color(input logic [3:0] c);
        logic [5:0] v;
        v = SG_PAL[c*6 +: 6];
        // the Game Gear's 12 bits: each 2-bit level as 4 (times 5)
        sg_color = gg ? {v[5:4], v[5:4], v[3:2], v[3:2], v[1:0], v[1:0]} : {6'd0, v};
    endfunction

    assign irq = (vbl_pend && vbl_ie) || (line_pend && line_ie);
    // The write's own rise, not the flags': register 0 setting bit 4 (the line interrupt) or
    // register 1 setting bit 5 (the frame interrupt) where it was clear.
    assign irq_on = port_wr && port_a0 && toggle && port_wdata[7:6] == 2'd2 &&
                    ((port_wdata[3:0] == 4'd0 && addr[4] && !line_ie) ||
                     (port_wdata[3:0] == 4'd1 && addr[5] && !vbl_ie));

endmodule
