// SPDX-License-Identifier: Apache-2.0
// For sms_roms_test: the console (sms, or with `gg` a Game Gear) with a cartridge (sms_cart),
// the ROM outside on `rom_addr`/`rom_q` (the test serves it a clock later, as
// block RAM would), and the cartridge's RAM on sms_cart's shell port.
module sms_cart_top (
    input  logic         clk,
    input  logic         rst,
    input  logic         ce_m,
    input  logic [4:0]   rom_log2,
    input  logic [1:0]   mapper,
    input  logic         gg,
    output logic [21:0]  rom_addr,
    input  logic [7:0]   rom_q,

    input  logic         sh_sel,
    input  logic         sh_we,
    input  logic [14:0]  sh_addr,
    input  logic [7:0]   sh_wdata,
    output logic [7:0]   sh_q,
    output logic         cram_wr,     // the system writes the cartridge's RAM

    input  logic [7:0]   keys,
    input  logic [5:0]   keys2,
    output logic [7:0]   sdsc_data,
    output logic         sdsc_valid,
    output logic         sdsc_stop,
    output logic         frame_end,
    output logic         pix_we,
    output logic [7:0]   pix_x,
    output logic [7:0]   pix_y,
    output logic [11:0]  pix_color,
    output logic [8:0]   lines,
    output logic         vid_we,
    output logic [7:0]   vid_x,
    output logic [7:0]   vid_y,
    output logic [11:0]  vid_color,
    output logic         vid_end,
    output logic         ce,
    output logic         psg_tick,
    output logic [14:0]  psg_mix,
    output logic [14:0]  psg_mix_r,
    output logic         psg_wr,
    output logic [112:0] psg_state,
    output logic [15:0]  cpu_pc,
    output logic         cpu_boundary,
    output logic         cpu_halt,
    output logic         clearing
);
    logic [15:0] cart_addr;
    logic        cart_en, cart_wr, cart_hi_wr, cart_hi, cart_rd, cpu_next;
    logic [7:0]  cart_wdata, cart_rdata;

    sms u_sms (
        .clk, .rst, .ce_m, .gg, .clearing,
        .cart_addr, .cart_en, .cart_wr, .cart_hi_wr, .cart_wdata, .cart_rdata, .cart_hi, .cart_rd, .cpu_next,
        .keys, .keys2, .sdsc_data, .sdsc_valid, .sdsc_stop,
        .frame_end, .pix_we, .pix_x, .pix_y, .pix_color, .lines,
        .vid_we, .vid_x, .vid_y, .vid_color, .vid_end, .ce,
        .psg_tick, .psg_mix, .psg_mix_r, .psg_wr, .psg_state,
        .cpu_pc, .cpu_boundary, .cpu_halt);

    sms_cart u_cart (
        .clk, .rst, .tick(ce),
        .addr(cart_addr), .wr(cart_wr), .hi_wr(cart_hi_wr), .wdata(cart_wdata), .rdata(cart_rdata), .hi(cart_hi),
        .rom_log2, .mapper, .rom_addr, .rom_q,
        .sh_we, .sh_addr, .sh_wdata, .sh_sel, .sh_q, .ram_wr(cram_wr));

    wire unused = &{1'b0, cart_en, cart_rd, cpu_next};
endmodule
