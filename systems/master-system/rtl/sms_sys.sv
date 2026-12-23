// SPDX-License-Identifier: Apache-2.0
// The Master System (sms) under the test shell: a Sega-mapper cartridge
// (sms_cart) with its 32 KB of RAM and its ROM in block RAM or, with ROM_EXT,
// in an outside memory on `mem_*` (a byte port as memory/sdram's, from
// address 0), run and stop by
// register, and what a board can give the host to check: the SDSC debug
// console's bytes (where ZEXDOC and ZEXALL print, as blargg's ROMs use the
// Game Boy's serial port) and the cartridge's RAM.
//
// The master clock ticks at M_NUM/M_DEN of the clock (clock_enable), at least
// 2 clocks apart, while the system runs; the CPU's T-states and the VDP's dots
// come from it (sms). It stops between ticks, so stopping and starting leave
// it exactly as if it had run on: the same on any board and in the sim.
//
// With ROM_EXT, a ROM byte is fetched as its address comes (any address in
// the cartridge's slot below $C000, while the CPU drives it) and held; the
// master tick that makes the CPU's T-state ending a read strobe there waits
// (clock_enable's hold) until the byte has been there a clock. The address
// comes a T-state before the strobe, so a fetch has two T-states, about 26
// clocks at the boards' rates against an SDRAM read's 8 or so: only a
// refresh in the way costs time. Register 54 counts the clocks waited. The
// shell's accesses to the ROM take the port between fetches.
//
// With VIDEO, the picture goes to HDMI at 720p (sms_video, on `pclk`), and
// register 34 can make the system keep pace with the display: it waits at
// the end of the VDP's display window (sms_vdp's `vid_end`) until the display
// asks for the next.
//
// A frame ends as MesenCE's do (sms_vdp's `frame_end`), and the system takes
// each frame's CRC-32 as its pixels come, as sms_frames.py takes MesenCE's:
// 2 bytes a pixel, low first (the colour as CRAM holds it, then its high bits
// or 0), row by row; register 18 holds the last frame's, and register 1C its
// lines. Register 52's bit 0, written while held in reset, makes the system a
// Game Gear (sms's `gg`); a Game Gear frame's CRC is of its screen, the middle
// 160 x 144 of the display's window, its lines 144.
//
// Shell address map (README.md has the registers):
//   0x00000000-...         the cartridge's ROM, 2^ROM_LOG2 bytes, written and read while held in reset
//   0x01000000-0x0100007F  control and status registers
//   0x02000000-0x02007FFF  the cartridge's RAM, written and read while held in reset; read too while
//                          stopped at a limit
//   0x04000000-0x040007FF  the SDSC debug console's bytes: byte n at n mod 2048
//
// LEDs (active low): led[0] a corrupt command frame, led[1] a stalled one,
// led[3] running, led[4] stopped at a limit, led[5] heartbeat.
module sms_sys #(
    parameter int          CLKS_PER_BIT = 18,       // 27 MHz / 18 = 1.5 Mbaud
    parameter int          IDLE_CLKS    = 270_000,  // 10 ms at 27 MHz
    parameter int          M_NUM        = 105,      // master ticks per M_DEN clocks: the console's
    parameter int          M_DEN        = 264,      //   10.738635 MHz (945/88) from 27 MHz
    parameter int          ROM_LOG2     = 18,       // room for the cartridge's ROM: 2^ROM_LOG2 bytes (14 to 22)
    parameter bit          ROM_EXT      = 1'b0,     // the ROM on mem_*, not in block RAM
    parameter bit          VIDEO        = 1'b0,     // the picture on HDMI (sms_video)
    parameter logic [31:0] BUILD_ID     = '0
) (
    input  logic        clk,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [5:0]  led,

    // With ROM_EXT: the memory the ROM is in (memory/sdram's byte port)
    output logic        mem_req,
    output logic        mem_we,
    output logic [21:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic        mem_ack,
    input  logic [7:0]  mem_rdata,

    // With VIDEO: the HDMI pixel clock, 74.25 MHz, and the TMDS symbols
    input  logic        pclk,
    output logic [9:0]  tmds0,
    output logic [9:0]  tmds1,
    output logic [9:0]  tmds2
);
    logic por_rst;
    por u_por (.clk, .rst(por_rst));

    // ---- Test shell ----
    logic [31:0] s_addr;
    logic        s_req, s_we, s_ack;
    logic [7:0]  s_wdata, s_rdata;
    logic        crc_error, timeout;
    test_shell #(.CLKS_PER_BIT(CLKS_PER_BIT), .IDLE_CLKS(IDLE_CLKS), .BUILD_ID(BUILD_ID)) u_shell (
        .clk, .rst(por_rst), .uart_rx, .uart_tx,
        .bus_addr(s_addr), .bus_req(s_req), .bus_we(s_we), .bus_wdata(s_wdata),
        .bus_ack(s_ack), .bus_rdata(s_rdata),
        .crc_error, .timeout);

    // ---- Registers ----
    logic [1:0]  ctrl;        // 00: bit 0 run, bit 1 hold in reset
    logic [31:0] stop_cycle;  // 04: T-states
    logic [31:0] stop_frame;  // 10
    logic [7:0]  keys;        // 24: controller 1, Pause and Reset, 1 pressed (sms's `keys`)
    logic [5:0]  keys2;       // 25: controller 2
    logic [4:0]  rom_log2;    // 50: the cartridge's ROM's size, log2
    logic [1:0]  mapper;      // 51: its mapper, 0 Sega's, 1 Codemasters', 2 none, 3 Sega's with a 93C46 (sms_cart)
    logic        gg;          // 52: a Game Gear

    wire rst = por_rst || ctrl[1];
    logic        vid_pace;    // 34: keep pace with the display
    logic        pace_wait;   // waiting for the display's request
    logic        vcap_armed, vcap_wait, vcap_valid, vcap_ok, v_crc_seen, v_cap_t;
    logic [31:0] vcap_frame, vcrc;
    logic        v_req, v_crc_ok, v_crc_t;
    logic [31:0] v_crc;
    logic [15:0] v_shown, v_late, v_over;

    logic [31:0] cycles, frames, sdsc_count;
    logic        sdsc_stopped;
    // Keeping pace, a frame limit stops the system where it would wait, at the frame's display
    // window's end: the display frame showing it is drawn whole.
    wire at_limit = (stop_cycle != 0 && cycles >= stop_cycle) ||
                    (stop_frame != 0 && frames >= stop_frame && (!vid_pace || pace_wait));
    logic ram_clearing;  // the console zeroing its RAM after a reset
    wire running = ctrl[0] && !rst && !ram_clearing && !at_limit && !pace_wait;

    // ---- The master clock ----
    logic ce_m, ce, ce_held, cart_wait;
    clock_enable #(.NUM(M_NUM), .DEN(M_DEN)) u_ce (.clk, .rst, .en(running), .hold(cart_wait), .ce(ce_m), .held(ce_held));

    // ---- The system ----
    logic [15:0] cart_addr, cpu_pc;
    logic        cart_en, cart_wr, cart_hi_wr, cart_hi, cart_rd, cpu_next, cram_wr;
    logic [7:0]  cart_wdata, cart_rdata;
    logic [7:0]  sdsc_data;
    logic        sdsc_valid, sdsc_stop, frame_end, cpu_boundary, cpu_halt;
    logic        pix_we;
    logic [7:0]  pix_x, pix_y;
    logic [11:0] pix_color;
    logic [8:0]  lines;
    logic        vid_we, vid_end;
    logic [7:0]  vid_x, vid_y;
    logic [11:0] vid_color;
    sms u_sms (
        .clk, .rst, .ce_m, .gg, .clearing(ram_clearing),
        .cart_addr, .cart_en, .cart_wr, .cart_hi_wr, .cart_wdata, .cart_rdata, .cart_hi, .cart_rd, .cpu_next,
        .keys, .keys2, .sdsc_data, .sdsc_valid, .sdsc_stop,
        .frame_end, .pix_we, .pix_x, .pix_y, .pix_color, .lines,
        .vid_we, .vid_x, .vid_y, .vid_color, .vid_end, .ce,
        .psg_tick, .psg_mix, .psg_mix_r, .psg_wr, .psg_state,
        .cpu_pc, .cpu_boundary, .cpu_halt);

    // ---- The sound's CRC: the PSG's mix at each of its ticks since reset (register 30; the right
    // side's, the Game Gear's other, register 5C) ----
    logic        psg_tick, psg_wr;
    logic [14:0] psg_mix, psg_mix_r;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [112:0] psg_state;  // the sim's (sms_cart_top's), for the comparison with MesenCE's
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] snd_crc;
    crc32 #(.W(16)) u_scrc (.clk, .rst, .en(psg_tick), .data({1'b0, psg_mix}), .crc(snd_crc),
                            .st_we(1'b0), .st_wdata(32'd0));
    logic [31:0] snd_crc_r;
    crc32 #(.W(16)) u_scrc_r (.clk, .rst, .en(psg_tick), .data({1'b0, psg_mix_r}), .crc(snd_crc_r),
                              .st_we(1'b0), .st_wdata(32'd0));
    wire unused_psg = &{1'b0, psg_wr};

    // ---- Each frame's CRC, as its pixels come ----
    logic [31:0] crc_now, frame_crc;
    logic [8:0]  frame_lines;
    // The Game Gear's screen: x 48-207, y 48-191 of the display's window.
    wire gg_pix = vid_we && vid_x >= 8'd48 && vid_x < 8'd208 && vid_y >= 8'd48 && vid_y < 8'd192;
    crc32 #(.W(16)) u_fcrc (.clk, .rst(rst || frame_end), .en(gg ? gg_pix : pix_we),
                            .data({4'd0, gg ? vid_color : pix_color}),
                            .crc(crc_now), .st_we(1'b0), .st_wdata(32'd0));
    always_ff @(posedge clk)
        if (rst) begin
            frame_crc   <= '0;
            frame_lines <= '0;
        end else if (frame_end) begin
            frame_crc   <= crc_now;
            frame_lines <= gg ? 9'd144 : lines;
        end

    // ---- The cartridge: the mapper and its RAM (sms_cart), and the ROM ----
    wire sh_rom  = s_req && s_addr[31:24] == 8'h00 && s_addr[23:ROM_LOG2] == '0;
    wire sh_cram = s_req && s_addr[31:24] == 8'h02 && s_addr[23:15] == '0;
    logic [21:0] rom_full;
    logic [7:0]  rom_q, rom_sh, cart_sh;
    logic        rom_sh_ack;  // with ROM_EXT, the shell's ROM access is done
    // The shell writes the RAM only while the system is held in reset, and reads it then or while
    // the system is stopped at a limit (`ce` low until a shell write lets it run on).
    sms_cart u_cart (
        .clk, .rst, .tick(ce),
        .addr(cart_addr), .wr(cart_wr), .hi_wr(cart_hi_wr), .wdata(cart_wdata), .rdata(cart_rdata), .hi(cart_hi),
        .rom_log2, .mapper, .rom_addr(rom_full), .rom_q,
        .sh_we(rst && sh_cram && s_we && !s_ack), .sh_addr(s_addr[14:0]), .sh_wdata(s_wdata),
        .sh_sel(rst || at_limit), .sh_q(cart_sh), .ram_wr(cram_wr));

    // The system's writes to the cartridge's RAM since reset (register 58): the host sees a battery
    // game save when it changes. None while stopped.
    logic [31:0] cram_writes;
    always_ff @(posedge clk)
        if (rst) cram_writes <= '0;
        else if (cram_wr) cram_writes <= cram_writes + 32'd1;

    wire [ROM_LOG2-1:0] rom_a = rom_full[ROM_LOG2-1:0];
    // The CPU drives an address in the cartridge's ROM slots: fetch its byte.
    wire rom_need = !rst && cart_en && cart_addr[15:14] != 2'b11;

    if (!ROM_EXT) begin : g_rom_bram
        // A port that writes only for the shell: with Yosys, an 8-bit memory whose writing port also
        // reads takes twice the Gowin parts' block RAM.
        logic [7:0] rom [0:(1 << ROM_LOG2) - 1];
        always_ff @(posedge clk) begin
            rom_q <= rom[rst ? s_addr[ROM_LOG2-1:0] : rom_a];
            if (sh_rom && s_we && !s_ack) rom[s_addr[ROM_LOG2-1:0]] <= s_wdata;
        end
        assign rom_sh     = rom_q;
        assign rom_sh_ack = 1'b0;
        assign cart_wait  = 1'b0;
        assign mem_req    = 1'b0;
        assign mem_we     = 1'b0;
        assign mem_addr   = '0;
        assign mem_wdata  = '0;
        wire unused_mem = &{1'b0, mem_ack, mem_rdata, rom_need, cart_rd, cpu_next};
    end else begin : g_rom_ext
        // A ROM byte, fetched as its address comes and held (gb_sys's). The wait is decided from
        // registers (whether the strobe reads the cartridge, and whether its byte has been here two
        // clocks, as of the clock before), so the CPU's decode isn't in front of the clock enable. A
        // clock old is still exact: the address and the strobe change only at a T-state, at least 2
        // clocks before the next master tick. Reset by `por_rst` only: an access the memory has
        // started must finish.
        logic                busy, for_sh, f_valid, have_q, rd_q, ok_q;
        logic [ROM_LOG2-1:0] f_ra;
        wire                 have = f_valid && f_ra == rom_a;
        always_ff @(posedge clk) begin
            have_q <= have;
            rd_q   <= cart_rd;
            ok_q   <= have && have_q;
            if (!busy) begin
                if (sh_rom && !s_ack && !rom_sh_ack) begin
                    busy      <= 1'b1;
                    for_sh    <= 1'b1;
                    mem_we    <= s_we;
                    mem_addr  <= 22'(s_addr[ROM_LOG2-1:0]);
                    mem_wdata <= s_wdata;
                    if (s_we) f_valid <= 1'b0;
                end else if (rom_need && !have) begin
                    busy     <= 1'b1;
                    for_sh   <= 1'b0;
                    mem_we   <= 1'b0;
                    mem_addr <= 22'(rom_a);
                end
            end else if (mem_ack) begin
                busy <= 1'b0;
                if (!for_sh) begin
                    rom_q   <= mem_rdata;
                    f_ra    <= ROM_LOG2'(mem_addr);
                    f_valid <= 1'b1;
                end
            end
            if (por_rst) begin
                busy    <= 1'b0;
                f_valid <= 1'b0;
            end
        end
        assign mem_req    = busy;
        assign rom_sh_ack = busy && for_sh && mem_ack;
        assign rom_sh     = mem_rdata;
        assign cart_wait  = cpu_next && rd_q && !ok_q;
    end

    // The clocks the CPU's reads have waited on the ROM since reset (register 54).
    logic [31:0] waits;
    always_ff @(posedge clk)
        if (rst) waits <= '0;
        else if (ce_held) waits <= waits + 32'd1;

    // ---- The SDSC debug console's bytes ----
    logic [7:0] sdsc_buf [0:2047];
    logic [7:0] sdsc_sh;
    wire        sh_sdsc = s_req && s_addr[31:24] == 8'h04 && s_addr[23:11] == '0;
    always_ff @(posedge clk) begin
        if (sdsc_valid) sdsc_buf[sdsc_count[10:0]] <= sdsc_data;
        sdsc_sh <= sdsc_buf[s_addr[10:0]];
    end

    // ---- Counts ----
    always_ff @(posedge clk)
        if (rst) begin
            cycles       <= '0;
            frames       <= '0;
            sdsc_count   <= '0;
            sdsc_stopped <= 1'b0;
        end else begin
            if (ce) cycles <= cycles + 32'd1;
            if (frame_end) frames <= frames + 32'd1;
            if (sdsc_valid) sdsc_count <= sdsc_count + 32'd1;
            if (sdsc_stop) sdsc_stopped <= 1'b1;
        end

    // ---- The shell's bus ----
    wire       sh_reg = s_req && s_addr[31:24] == 8'h01 && s_addr[23:7] == '0;
    wire [6:0] r = s_addr[6:0];

    function automatic logic [7:0] byte_of(input logic [31:0] v, input logic [1:0] b);
        byte_of = v[8 * b +: 8];
    endfunction

    function automatic logic [31:0] set_byte(input logic [31:0] v, input logic [1:0] b, input logic [7:0] d);
        set_byte = v;
        set_byte[8 * b +: 8] = d;
    endfunction

    wire         vcap_arm = s_req && !s_ack && sh_reg && s_we && r == 7'h34 && s_wdata[1];

    logic [7:0] reg_q;
    always_comb begin
        reg_q = 8'd0;
        case (r[6:2])
            5'h00: reg_q = r[1:0] == 2'd0 ? {6'd0, ctrl} : 8'd0;
            5'h01: reg_q = byte_of(stop_cycle, r[1:0]);
            5'h02: reg_q = byte_of(cycles, r[1:0]);
            5'h03: reg_q = r[1:0] == 2'd0 ? {3'd0, vcap_valid, cpu_halt, sdsc_stopped, running, at_limit} : 8'd0;
            5'h04: reg_q = byte_of(stop_frame, r[1:0]);
            5'h05: reg_q = byte_of(frames, r[1:0]);
            5'h06: reg_q = byte_of(frame_crc, r[1:0]);
            5'h07: reg_q = byte_of({23'd0, frame_lines}, r[1:0]);
            5'h08: reg_q = byte_of(sdsc_count, r[1:0]);
            5'h09: reg_q = byte_of({18'd0, keys2, keys}, r[1:0]);
            5'h0A: reg_q = byte_of({cpu_pc, 16'd0}, r[1:0]);
            5'h0B: reg_q = byte_of({16'd0, 8'd15, 8'(ROM_LOG2)}, r[1:0]);
            5'h0C: reg_q = byte_of(snd_crc, r[1:0]);
            5'h0D: reg_q = byte_of({15'd0, vcap_ok, 14'd0, vcap_armed, vid_pace}, r[1:0]);
            5'h0E: reg_q = byte_of(vcap_frame, r[1:0]);
            5'h0F: reg_q = byte_of(vcrc, r[1:0]);
            5'h10: reg_q = byte_of({v_late, v_shown}, r[1:0]);
            5'h11: reg_q = byte_of({16'd0, v_over}, r[1:0]);
            5'h12: reg_q = byte_of(pcm_crc, r[1:0]);
            5'h13: reg_q = byte_of(pcm_n, r[1:0]);
            5'h14: reg_q = byte_of({7'd0, gg, 6'd0, mapper, 11'd0, rom_log2}, r[1:0]);
            5'h15: reg_q = byte_of(waits, r[1:0]);
            5'h16: reg_q = byte_of(cram_writes, r[1:0]);
            5'h17: reg_q = byte_of(snd_crc_r, r[1:0]);
            default: ;
        endcase
    end

    // A read of a memory takes its registered output a clock after the address came.
    logic sh_wait;
    always_ff @(posedge clk) begin
        s_ack <= 1'b0;
        if (por_rst) begin
            ctrl       <= 2'b10;
            stop_cycle <= '0;
            stop_frame <= '0;
            keys       <= '0;
            keys2      <= '0;
            rom_log2   <= 5'd15;
            mapper     <= 2'd0;
            gg         <= 1'b0;
            sh_wait    <= 1'b0;
            vid_pace   <= 1'b0;
            vcap_frame <= '0;
        end else if (s_req && !s_ack) begin
            if (ROM_EXT && sh_rom) begin
                if (rom_sh_ack) begin
                    s_ack   <= 1'b1;
                    s_rdata <= rom_sh;
                end
            end else if (sh_rom || sh_cram || sh_sdsc) begin
                sh_wait <= !sh_wait;
                if (sh_wait) begin
                    s_ack   <= 1'b1;
                    s_rdata <= sh_rom ? rom_sh : sh_cram ? cart_sh : sdsc_sh;
                end
            end else begin
                s_ack   <= 1'b1;
                s_rdata <= sh_reg ? reg_q : 8'd0;
                if (sh_reg && s_we)
                    case (r[6:2])
                        5'h00: if (r[1:0] == 2'd0) ctrl <= s_wdata[1:0];
                        5'h01: stop_cycle <= set_byte(stop_cycle, r[1:0], s_wdata);
                        5'h04: stop_frame <= set_byte(stop_frame, r[1:0], s_wdata);
                        5'h09: if (r[1:0] == 2'd0) keys <= s_wdata[7:0];
                               else if (r[1:0] == 2'd1) keys2 <= s_wdata[5:0];
                        5'h0D: if (r[1:0] == 2'd0) vid_pace <= VIDEO && s_wdata[0];
                        5'h0E: vcap_frame <= set_byte(vcap_frame, r[1:0], s_wdata);
                        5'h14: if (r[1:0] == 2'd0) rom_log2 <= s_wdata[4:0];
                               else if (r[1:0] == 2'd1) mapper <= s_wdata[1:0];
                               else if (r[1:0] == 2'd2 && rst) gg <= s_wdata[0];
                        default: ;
                    endcase
            end
        end
    end

    // ---- Display pacing and the video CRC (gb_sys's) ----
    // With register 34's bit 0, the system waits at the end of each display window until the
    // display asks for the next. A write of bit 1 asks for the video CRC of the display frame whose
    // request comes as `frames` equals register 38 (the frame that window starts in, + 1).

    wire v_live    = ctrl[0] && !rst && !at_limit;
    wire v_waiting = pace_wait && v_live;

    always_ff @(posedge clk) begin
        v_crc_seen <= v_crc_t;
        if (vid_end && vid_pace)
            pace_wait <= 1'b1;
        if (v_req && v_waiting) begin
            pace_wait <= 1'b0;
            if (vcap_armed && frames == vcap_frame) begin
                v_cap_t    <= !v_cap_t;
                vcap_armed <= 1'b0;
                vcap_wait  <= 1'b1;
            end
        end
        if (v_crc_t != v_crc_seen && vcap_wait) begin
            vcrc       <= v_crc;
            vcap_ok    <= v_crc_ok;
            vcap_valid <= 1'b1;
            vcap_wait  <= 1'b0;
        end
        if (vcap_arm) begin
            vcap_armed <= 1'b1;
            vcap_wait  <= 1'b0;
            vcap_valid <= 1'b0;
        end
        if (rst || !vid_pace)
            pace_wait <= 1'b0;
        if (por_rst) begin
            v_cap_t    <= 1'b0;
            vcap_armed <= 1'b0;
            vcap_wait  <= 1'b0;
            vcap_valid <= 1'b0;
            vcap_ok    <= 1'b0;
            vcrc       <= '0;
        end
    end

    // ---- The sound sent to HDMI: the CRC of its sample pairs (left then right, each 16-bit
    // little-endian) and their count since reset, registers 48 and 4C (0 without VIDEO) ----
    logic        pcm_v;
    logic [31:0] pcm_lr, pcm_crc, pcm_n;
    crc32 #(.W(32)) u_pcrc (.clk, .rst, .en(pcm_v), .data(pcm_lr), .crc(pcm_crc), .st_we(1'b0), .st_wdata(32'd0));
    always_ff @(posedge clk)
        if (rst) pcm_n <= '0;
        else if (pcm_v) pcm_n <= pcm_n + 32'd1;

    if (VIDEO) begin : g_video
        // The PSG's mix, 0 to 32,764, to 48 kHz: 800 samples a frame of 3,733.5 ticks (59,736
        // T-states), one frame a display frame while keeping pace. Each side has its own: the
        // Master System's are the same (the PSG's stereo register is the Game Gear's only).
        logic        a_v, a_v_r;
        logic [15:0] a_s, a_s_r;
        /* verilator lint_off UNUSEDSIGNAL */
        logic        a_busy, a_busy_r;
        logic [31:0] a_st, a_st_r;
        /* verilator lint_on UNUSEDSIGNAL */
        resampler #(.NUM(1600), .DEN(7467), .SAVE_STATE(1'b0)) u_rs (
            .clk, .rst, .ce(psg_tick), .in({psg_mix, 1'b0}), .valid(a_v), .busy(a_busy), .out(a_s),
            .st_addr(2'd0), .st_rdata(a_st), .st_we(1'b0), .st_wdata(32'd0));
        resampler #(.NUM(1600), .DEN(7467), .SAVE_STATE(1'b0)) u_rs_r (
            .clk, .rst, .ce(psg_tick), .in({psg_mix_r, 1'b0}), .valid(a_v_r), .busy(a_busy_r), .out(a_s_r),
            .st_addr(2'd0), .st_rdata(a_st_r), .st_we(1'b0), .st_wdata(32'd0));
        wire unused_rs = &{1'b0, a_v_r};
        // The Game Gear's screen, with black around it (Chris, Dec 17: 3 times its size, 480 x 432,
        // through the Master System's scaler; 5 times would need a frame buffer the Tang Nano 20K
        // has no room for).
        wire        gg_out = gg && !(vid_x >= 8'd48 && vid_x < 8'd208 && vid_y >= 8'd48 && vid_y < 8'd192);
        wire [11:0] vid_px = gg_out ? 12'd0 : vid_color;
        assign pcm_v  = a_v;
        assign pcm_lr = {a_s_r, a_s};
        sms_video u_video (
            .clk, .rst, .gg, .pix_valid(vid_we), .pix(vid_px), .pix_x(vid_x), .pix_y(vid_y),
            .a_valid(a_v), .a_l(a_s), .a_r(a_s),
            .waiting(v_waiting), .req(v_req),
            .cap_t(v_cap_t), .crc(v_crc), .crc_ok(v_crc_ok), .crc_t(v_crc_t),
            .shown(v_shown), .late(v_late), .overrun(v_over),
            .pclk, .tmds0, .tmds1, .tmds2);
    end else begin : g_no_video
        assign v_req    = 1'b0;
        assign v_crc    = '0;
        assign v_crc_ok = 1'b0;
        assign v_crc_t  = 1'b0;
        assign v_shown  = '0;
        assign v_late   = '0;
        assign v_over   = '0;
        assign tmds0    = '0;
        assign tmds1    = '0;
        assign tmds2    = '0;
        assign pcm_v    = 1'b0;
        assign pcm_lr   = '0;
        wire unused_video = &{1'b0, pclk, v_waiting, v_cap_t, vid_we, vid_color, vid_x, vid_y};
    end

    // ---- LEDs ----
    logic        bad_frame, stalled;
    logic [24:0] beat;
    always_ff @(posedge clk)
        if (por_rst) begin
            bad_frame <= 1'b0;
            stalled   <= 1'b0;
            beat      <= '0;
        end else begin
            if (crc_error) bad_frame <= 1'b1;
            if (timeout) stalled <= 1'b1;
            beat <= beat + 25'd1;
        end
    assign led = ~{beat[24], at_limit, running, 1'b0, stalled, bad_frame};

    wire unused = &{1'b0, cpu_boundary, cart_en, rom_full, pix_x, pix_y};
endmodule
