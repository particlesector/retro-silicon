// SPDX-License-Identifier: Apache-2.0
// The Master System (sms) under the test shell: a Sega-mapper cartridge
// (sms_cart) with its ROM in block RAM and its 32 KB of RAM, run and stop by
// register, and what a board can give the host to check: the SDSC debug
// console's bytes (where ZEXDOC and ZEXALL print, as blargg's ROMs use the
// Game Boy's serial port) and the cartridge's RAM.
//
// The master clock ticks at M_NUM/M_DEN of the clock (clock_enable), at least
// 2 clocks apart, while the system runs; the CPU's T-states and the VDP's dots
// come from it (sms). It stops between ticks, so stopping and starting leave
// it exactly as if it had run on: the same on any board and in the sim.
//
// A frame ends as MesenCE's do (sms_vdp's `frame_end`), and the system takes
// each frame's CRC-32 as its pixels come, as sms_frames.py takes MesenCE's:
// 2 bytes a pixel, low first (the colour as CRAM holds it, then 0), row by
// row; register 18 holds the last frame's, and register 1C its lines.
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
    parameter logic [31:0] BUILD_ID     = '0
) (
    input  logic       clk,
    input  logic       uart_rx,
    output logic       uart_tx,
    output logic [5:0] led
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
    logic [6:0]  keys;        // 24: controller 1 and Pause, 1 pressed (sms's `keys`)
    logic [5:0]  keys2;       // 25: controller 2
    logic [4:0]  rom_log2;    // 50: the cartridge's ROM's size, log2

    wire rst = por_rst || ctrl[1];

    logic [31:0] cycles, frames, sdsc_count;
    logic        sdsc_stopped;
    wire at_limit = (stop_cycle != 0 && cycles >= stop_cycle) || (stop_frame != 0 && frames >= stop_frame);
    logic ram_clearing;  // the console zeroing its RAM after a reset
    wire running = ctrl[0] && !rst && !ram_clearing && !at_limit;

    // ---- The master clock ----
    logic ce_m, ce;
    /* verilator lint_off UNUSEDSIGNAL */
    logic ce_held;
    /* verilator lint_on UNUSEDSIGNAL */
    clock_enable #(.NUM(M_NUM), .DEN(M_DEN)) u_ce (.clk, .rst, .en(running), .hold(1'b0), .ce(ce_m), .held(ce_held));

    // ---- The system ----
    logic [15:0] cart_addr, cpu_pc;
    logic        cart_en, cart_wr, cart_hi_wr, cart_hi;
    logic [7:0]  cart_wdata, cart_rdata;
    logic [7:0]  sdsc_data;
    logic        sdsc_valid, sdsc_stop, frame_end, cpu_boundary, cpu_halt;
    logic        pix_we;
    logic [7:0]  pix_x, pix_y;
    logic [5:0]  pix_color;
    logic [8:0]  lines;
    sms u_sms (
        .clk, .rst, .ce_m, .clearing(ram_clearing),
        .cart_addr, .cart_en, .cart_wr, .cart_hi_wr, .cart_wdata, .cart_rdata, .cart_hi,
        .keys, .keys2, .sdsc_data, .sdsc_valid, .sdsc_stop,
        .frame_end, .pix_we, .pix_x, .pix_y, .pix_color, .lines, .ce,
        .cpu_pc, .cpu_boundary, .cpu_halt);

    // ---- Each frame's CRC, as its pixels come ----
    logic [31:0] crc_now, frame_crc;
    logic [8:0]  frame_lines;
    crc32 #(.W(16)) u_fcrc (.clk, .rst(rst || frame_end), .en(pix_we), .data({10'd0, pix_color}),
                            .crc(crc_now), .st_we(1'b0), .st_wdata(32'd0));
    always_ff @(posedge clk)
        if (rst) begin
            frame_crc   <= '0;
            frame_lines <= '0;
        end else if (frame_end) begin
            frame_crc   <= crc_now;
            frame_lines <= lines;
        end

    // ---- The cartridge: the mapper and its RAM (sms_cart), and the ROM ----
    wire sh_rom  = s_req && s_addr[31:24] == 8'h00 && s_addr[23:ROM_LOG2] == '0;
    wire sh_cram = s_req && s_addr[31:24] == 8'h02 && s_addr[23:15] == '0;
    logic [21:0] rom_full;
    logic [7:0]  rom_q, cart_sh;
    // The shell writes the RAM only while the system is held in reset, and reads it then or while
    // the system is stopped at a limit (`ce` low until a shell write lets it run on).
    sms_cart u_cart (
        .clk, .rst,
        .addr(cart_addr), .wr(cart_wr), .hi_wr(cart_hi_wr), .wdata(cart_wdata), .rdata(cart_rdata), .hi(cart_hi),
        .rom_log2, .rom_addr(rom_full), .rom_q,
        .sh_we(rst && sh_cram && s_we && !s_ack), .sh_addr(s_addr[14:0]), .sh_wdata(s_wdata),
        .sh_sel(rst || at_limit), .sh_q(cart_sh));

    // A port that writes only for the shell: with Yosys, an 8-bit memory whose writing port also
    // reads takes twice the Gowin parts' block RAM.
    logic [7:0] rom [0:(1 << ROM_LOG2) - 1];
    always_ff @(posedge clk) begin
        rom_q <= rom[rst ? s_addr[ROM_LOG2-1:0] : rom_full[ROM_LOG2-1:0]];
        if (sh_rom && s_we && !s_ack) rom[s_addr[ROM_LOG2-1:0]] <= s_wdata;
    end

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

    logic [7:0] reg_q;
    always_comb begin
        reg_q = 8'd0;
        case (r[6:2])
            5'h00: reg_q = r[1:0] == 2'd0 ? {6'd0, ctrl} : 8'd0;
            5'h01: reg_q = byte_of(stop_cycle, r[1:0]);
            5'h02: reg_q = byte_of(cycles, r[1:0]);
            5'h03: reg_q = r[1:0] == 2'd0 ? {4'd0, cpu_halt, sdsc_stopped, running, at_limit} : 8'd0;
            5'h04: reg_q = byte_of(stop_frame, r[1:0]);
            5'h05: reg_q = byte_of(frames, r[1:0]);
            5'h06: reg_q = byte_of(frame_crc, r[1:0]);
            5'h07: reg_q = byte_of({23'd0, frame_lines}, r[1:0]);
            5'h08: reg_q = byte_of(sdsc_count, r[1:0]);
            5'h09: reg_q = byte_of({18'd0, keys2, 1'b0, keys}, r[1:0]);
            5'h0A: reg_q = byte_of({cpu_pc, 16'd0}, r[1:0]);
            5'h0B: reg_q = byte_of({16'd0, 8'd15, 8'(ROM_LOG2)}, r[1:0]);
            5'h14: reg_q = byte_of({27'd0, rom_log2}, r[1:0]);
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
            sh_wait    <= 1'b0;
        end else if (s_req && !s_ack) begin
            if (sh_rom || sh_cram || sh_sdsc) begin
                sh_wait <= !sh_wait;
                if (sh_wait) begin
                    s_ack   <= 1'b1;
                    s_rdata <= sh_rom ? rom_q : sh_cram ? cart_sh : sdsc_sh;
                end
            end else begin
                s_ack   <= 1'b1;
                s_rdata <= sh_reg ? reg_q : 8'd0;
                if (sh_reg && s_we)
                    case (r[6:2])
                        5'h00: if (r[1:0] == 2'd0) ctrl <= s_wdata[1:0];
                        5'h01: stop_cycle <= set_byte(stop_cycle, r[1:0], s_wdata);
                        5'h04: stop_frame <= set_byte(stop_frame, r[1:0], s_wdata);
                        5'h09: if (r[1:0] == 2'd0) keys <= s_wdata[6:0];
                               else if (r[1:0] == 2'd1) keys2 <= s_wdata[5:0];
                        5'h14: if (r[1:0] == 2'd0) rom_log2 <= s_wdata[4:0];
                        default: ;
                    endcase
            end
        end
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
