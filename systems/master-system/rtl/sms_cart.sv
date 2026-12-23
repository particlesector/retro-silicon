// SPDX-License-Identifier: Apache-2.0
// A Master System cartridge: the ROM in three 16 KB slots, banked by one of
// three mappers (`mapper`, which the host picks as MesenCE does: no mapper for
// a ROM of 48 KB or less, Codemasters' for a ROM with their header, Sega's
// otherwise), and up to 32 KB of RAM with Sega's. The ROM is outside, on
// `rom_*`; the RAM is here.
//
// Sega's mapper (mapper 0: the 315-5235, and the 315-5208 and 315-5365 that
// work alike):
//
// The mapper's registers sit at $FFFC-$FFFF (written only; the console's
// work RAM there takes the same writes, and reads give it):
//   $FFFC  bit 3 RAM at $8000-$BFFF instead of slot 2, bit 2 its 16 KB bank;
//          bit 4 RAM at $C000-$FFFF too, the other bank (the console's work
//          RAM wins there while it's on)
//   $FFFD  slot 0's bank, $0000-$3FFF (the first 1 KB is always bank 0's)
//   $FFFE  slot 1's bank, $4000-$7FFF
//   $FFFF  slot 2's bank, $8000-$BFFF
// From reset the slots hold banks 0, 1 and 2, and the RAM is unmapped. A bank
// number wraps at the ROM's size (`rom_log2`, the size rounded up to a power
// of 2). $FFFC's bits 7 (ROM writes) and 1-0 (the bank shift) do nothing, as
// in MesenCE: no known game needs them.
//
// Codemasters' (mapper 1): a write anywhere in $0000-$3FFF, $4000-$7FFF or
// $8000-$BFFF sets that slot's bank, as MesenCE decodes it (the games write
// $0000, $4000 and $8000). All of slot 0 banks, its first 1 KB too. From reset
// the slots hold banks 0, 1 and 0. Writes to $FFFC-$FFFF are only the console's
// work RAM's. The 8 KB of RAM that one Codemasters game (Ernie Els Golf, on the
// Game Gear) maps at $A000 with bit 7 of slot 1's bank isn't here.
//
// No mapper (mapper 2): $0000-$BFFF is the ROM from its start, wrapping at its
// size, with no registers and no RAM.
//
// Sega's with a 93C46 EEPROM (mapper 3, a few Game Gear games', as MAME's
// software list gives it): the banks as Sega's, but no RAM to map. $FFFC's
// bit 3 puts the chip (sms_93c46) at $8000 alone: a write there gives its
// lines (bit 2 CS, bit 1 the clock, bit 0 DI), a read the byte last written
// with bit 1 set and bit 0 the chip's DO; the rest of $8000-$BFFF is slot 2's
// ROM. A write of $FFFC with bit 7 set resets the chip. Its 64 words are the
// RAM's first 128 bytes, each low byte first, for the host to load and save.
//
// The RAM isn't cleared on reset: the host loads it through the shell port
// (`sh_*`) while the system is held in reset, and reads it there then.
module sms_cart (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,        // a CPU T-state (sms_93c46's busy times)

    input  logic [15:0] addr,
    input  logic        wr,          // a write lands at this clock (the slot enabled)
    input  logic        hi_wr,       // ...and it may land in RAM at $C000-$FFFF (the console's is off)
    input  logic [7:0]  wdata,
    output logic [7:0]  rdata,       // the byte at addr, a clock after it came
    output logic        hi,          // RAM is mapped at $C000-$FFFF

    input  logic [4:0]  rom_log2,    // the ROM's size, log2 (13 to 22)
    input  logic [1:0]  mapper,      // 0 Sega's, 1 Codemasters', 2 none, 3 Sega's with a 93C46
    output logic [21:0] rom_addr,    // the ROM's byte at addr...
    input  logic [7:0]  rom_q,       // ...a clock after it came

    input  logic        sh_we,       // the shell's port to the RAM
    input  logic [14:0] sh_addr,
    input  logic [7:0]  sh_wdata,
    input  logic        sh_sel,      // the shell has the RAM's port (the system held in reset)
    output logic [7:0]  sh_q,
    output logic        ram_wr       // the system writes the RAM (or the EEPROM's words) at this clock
);
    wire ee   = mapper == 2'd3;
    wire sega = mapper == 2'd0 || ee;
    wire cm   = mapper == 2'd1;
    logic [2:0] ctl;  // $FFFC's bits 4-2
    logic [7:0] bank0, bank1, bank2;
    always_ff @(posedge clk)
        if (rst) begin
            ctl   <= '0;
            bank0 <= 8'd0;
            bank1 <= 8'd1;
            bank2 <= cm ? 8'd0 : 8'd2;
        end else if (wr && sega && addr[15:2] == 14'h3FFF)
            case (addr[1:0])
                2'd0: ctl   <= wdata[4:2];
                2'd1: bank0 <= wdata;
                2'd2: bank1 <= wdata;
                2'd3: bank2 <= wdata;
            endcase
        else if (wr && cm)
            case (addr[15:14])
                2'd0:    bank0 <= wdata;
                2'd1:    bank1 <= wdata;
                2'd2:    bank2 <= wdata;
                default: ;
            endcase

    // ---- The ROM ----
    logic [7:0] bank;
    always_comb
        if (!sega && !cm)
            bank = {6'd0, addr[15:14]};
        else
            case (addr[15:14])
                2'd0:    bank = sega && addr[13:10] == '0 ? 8'd0 : bank0;
                2'd1:    bank = bank1;
                default: bank = bank2;
            endcase
    wire [21:0] mask = ~(22'h3FFFFF << rom_log2);
    assign rom_addr = {bank, addr[13:0]} & mask;

    // ---- The EEPROM ----
    wire       at_ee = ee && ctl[1] && addr == 16'h8000;  // $FFFC's bit 3 on
    logic [7:2] ee_lines;  // the byte last written there (its bits 1-0 read otherwise)
    logic       ee_do, ee_we, ee_rd;
    logic [6:0] ee_a;
    logic [7:0] ee_d;
    always_ff @(posedge clk) begin
        if (rst) ee_lines <= '0;
        else if (wr && at_ee) ee_lines <= wdata[7:2];
        ee_rd <= at_ee;
    end
    sms_93c46 u_ee (
        .clk, .rst(rst || !ee), .tick,
        .wr(wr && at_ee), .lines(wdata[2:0]),
        .reset(wr && ee && addr == 16'hFFFC && wdata[7]),
        .dout(ee_do),
        .hold(sh_sel), .mem_we(ee_we), .mem_a(ee_a), .mem_d(ee_d), .mem_q(ram_q));

    // ---- The RAM ----
    wire        lo_ram = !ee && addr[15:14] == 2'b10 && ctl[1];
    assign      hi     = !ee && ctl[2];
    wire        hi_ram = !ee && addr[15:14] == 2'b11 && ctl[2];
    wire [14:0] ram_a  = ee ? {8'd0, ee_a} : {ctl[0] ^ addr[14], addr[13:0]};  // $C000 takes the other bank
    wire        ram_we = ee ? ee_we : wr && (lo_ram || (hi_ram && hi_wr));
    logic [7:0] ram [0:32767];
    logic [7:0] ram_q;
    always_ff @(posedge clk) begin
        if (sh_sel ? sh_we : ram_we) ram[sh_sel ? sh_addr : ram_a] <= sh_sel ? sh_wdata : ee ? ee_d : wdata;
        ram_q <= ram[sh_sel ? sh_addr : ram_a];
    end
    assign sh_q  = ram_q;
    assign ram_wr = !sh_sel && ram_we;
    assign rdata = ee_rd ? {ee_lines[7:2], 1'b1, ee_do} : lo_ram || hi_ram ? ram_q : rom_q;
endmodule
