// SPDX-License-Identifier: Apache-2.0
// A Master System cartridge with Sega's mapper (the 315-5235, and the
// 315-5208 and 315-5365 that work alike): the ROM in three 16 KB slots, and
// up to 32 KB of RAM. The ROM is outside, on `rom_*`; the RAM is here.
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
// The RAM isn't cleared on reset: the host loads it through the shell port
// (`sh_*`) while the system is held in reset, and reads it there then.
module sms_cart (
    input  logic        clk,
    input  logic        rst,

    input  logic [15:0] addr,
    input  logic        wr,          // a write lands at this clock (the slot enabled)
    input  logic        hi_wr,       // ...and it may land in RAM at $C000-$FFFF (the console's is off)
    input  logic [7:0]  wdata,
    output logic [7:0]  rdata,       // the byte at addr, a clock after it came
    output logic        hi,          // RAM is mapped at $C000-$FFFF

    input  logic [4:0]  rom_log2,    // the ROM's size, log2 (14 to 22)
    output logic [21:0] rom_addr,    // the ROM's byte at addr...
    input  logic [7:0]  rom_q,       // ...a clock after it came

    input  logic        sh_we,       // the shell's port to the RAM
    input  logic [14:0] sh_addr,
    input  logic [7:0]  sh_wdata,
    input  logic        sh_sel,      // the shell has the RAM's port (the system held in reset)
    output logic [7:0]  sh_q
);
    logic [2:0] ctl;  // $FFFC's bits 4-2
    logic [7:0] bank0, bank1, bank2;
    always_ff @(posedge clk)
        if (rst) begin
            ctl   <= '0;
            bank0 <= 8'd0;
            bank1 <= 8'd1;
            bank2 <= 8'd2;
        end else if (wr && addr[15:2] == 14'h3FFF)
            case (addr[1:0])
                2'd0: ctl   <= wdata[4:2];
                2'd1: bank0 <= wdata;
                2'd2: bank1 <= wdata;
                2'd3: bank2 <= wdata;
            endcase

    // ---- The ROM ----
    logic [7:0] bank;
    always_comb
        case (addr[15:14])
            2'd0:    bank = addr[13:10] == '0 ? 8'd0 : bank0;
            2'd1:    bank = bank1;
            default: bank = bank2;
        endcase
    wire [21:0] mask = ~(22'h3FFFFF << rom_log2);
    assign rom_addr = {bank, addr[13:0]} & mask;

    // ---- The RAM ----
    wire        lo_ram = addr[15:14] == 2'b10 && ctl[1];
    assign      hi     = ctl[2];
    wire        hi_ram = addr[15:14] == 2'b11 && ctl[2];
    wire [14:0] ram_a  = {ctl[0] ^ addr[14], addr[13:0]};  // $C000 takes the other bank
    wire        ram_we = wr && (lo_ram || (hi_ram && hi_wr));
    logic [7:0] ram [0:32767];
    logic [7:0] ram_q;
    always_ff @(posedge clk) begin
        if (sh_sel ? sh_we : ram_we) ram[sh_sel ? sh_addr : ram_a] <= sh_sel ? sh_wdata : wdata;
        ram_q <= ram[sh_sel ? sh_addr : ram_a];
    end
    assign sh_q  = ram_q;
    assign rdata = lo_ram || hi_ram ? ram_q : rom_q;
endmodule
