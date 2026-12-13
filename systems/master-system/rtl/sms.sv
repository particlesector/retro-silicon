// SPDX-License-Identifier: Apache-2.0
// The Sega Master System (an export Master System II, without a BIOS): the
// Z80 (`cpu/z80`) on the console's memory map and port decoding, with its
// 8 KB of work RAM, the memory control port ($3E), the I/O control port
// ($3F) with TH and TR, the two joypad ports, Pause as the NMI, and the SDSC
// debug console's port as a byte stream. The cartridge is outside, on
// `cart_*` (sms_cart: the Sega mapper and its RAM).
//
// One T-state per `ce` (3.579545 MHz on the console), at least 2 clocks
// apart: a read takes block RAM's registered output, a clock after the
// address came. A write lands at the clock that ends its strobe T-state.
//
// Memory map, as MesenCE has it on the Master System II:
//   $0000-$BFFF  the cartridge, while port $3E enables its slot
//   $C000-$FFFF  work RAM (8 KB, mirrored), while port $3E enables it; with
//                it off, the cartridge's (its RAM there if the mapper maps
//                it, else work RAM still), and with both off nothing
//   anything else reads the open bus, $FF on the Master System II
// Writes to $FFFC-$FFFF go to the cartridge's mapper too.
//
// Ports, decoded from A7, A6 and A0 as the export console's I/O chip does:
//   $3E / $3F (A7 A6 = 00)   write: memory control / I/O control; read: $FF
//   $7E / $7F (01)           read: the V and H counters; write: the PSG
//   $BE / $BF (10)           the VDP's data and control ports
//   $DC / $DD (11)           read: the joypad ports, while port $3E enables I/O
// The SDSC debug console (an emulator's port, nothing on the console): each
// byte written to port $FD comes out on `sdsc_*`, as ZEXDOC and ZEXALL print
// to it, and a write of 1 to port $FC (its "suspend emulation" command) sets
// `sdsc_stop`.
//
// Not here yet (S3 and S5 of the Master System's roadmap): the VDP and the
// PSG. Until then their ports read $FF and take writes without effect, /INT
// stays high, and a frame is a count of T-states (`frame_end`: 262 lines of
// 228, NTSC's), with Pause sampled once a frame at the start of its last
// line, where MesenCE's VDP samples it.
//
// After a reset the system zeroes work RAM (`clearing`: hold `ce` low until
// it ends) and puts $AB at $C000, as MesenCE starts without a BIOS: the value
// a BIOS leaves of port $3E there, which programs read back.
module sms (
    input  logic        clk,
    input  logic        rst,
    input  logic        ce,          // one T-state
    output logic        clearing,    // zeroing work RAM after a reset: hold ce low until it ends

    output logic [15:0] cart_addr,
    output logic        cart_en,     // port $3E enables the cartridge's slot
    output logic        cart_wr,     // write cart_wdata at cart_addr at this clock (slot enabled)
    output logic        cart_hi_wr,  // ...and the cartridge may take a write at $C000-$FFFF (work RAM is off)
    output logic [7:0]  cart_wdata,
    input  logic [7:0]  cart_rdata,  // the cartridge's byte at cart_addr, a clock after it came
    input  logic        cart_hi,     // the cartridge maps its RAM at $C000-$FFFF

    input  logic [6:0]  keys,        // controller 1, 1 pressed: Pause, 2, 1, right, left, down, up (bit 6 to 0)
    input  logic [5:0]  keys2,       // controller 2: 2, 1, right, left, down, up

    output logic [7:0]  sdsc_data,   // a byte written to port $FD
    output logic        sdsc_valid,
    output logic        sdsc_stop,   // a write of 1 to port $FC

    output logic        frame_end,   // a frame ends (until the VDP: every 59,736 T-states)
    output logic [15:0] cpu_pc,
    output logic        cpu_boundary,
    output logic        cpu_halt
);
    // ---- The CPU ----
    logic [15:0] a;
    logic [7:0]  dout, din;
    logic        m1, mreq, iorq, rd, wr, rfsh;
    logic        nmi;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] st_rdata;
    /* verilator lint_on UNUSEDSIGNAL */
    cpu_z80 #(.SAVE_STATE(1'b0)) u_cpu (
        .clk, .rst, .ce,
        .addr(a), .dout, .din, .m1, .mreq, .iorq, .rd, .wr, .rfsh, .halt(cpu_halt),
        .wait_req(1'b0), .irq(1'b0), .nmi,
        .dbg_pc(cpu_pc), .dbg_boundary(cpu_boundary),
        .st_addr(4'd0), .st_rdata, .st_we(1'b0), .st_wdata(32'd0));

    wire mem_wr = mreq && wr;
    wire io_wr  = iorq && wr;
    wire ack    = iorq && m1;       // an interrupt acknowledge: the bus floats, $FF
    wire [1:0] pg = {a[7], a[6]};   // the port's group

    // ---- Port $3E (memory control) and port $3F (I/O control) ----
    logic [2:0] mem_ctl;  // port $3E's bits 6, 4 and 2: the cartridge's slot off, work RAM off, I/O off
    logic [7:0] io_ctl;   // bits 3-0 TH-B, TR-B, TH-A, TR-A are inputs; bits 7-4 their levels as outputs
    always_ff @(posedge clk)
        if (rst) begin
            mem_ctl <= 3'b000;  // $AB, as a BIOS leaves it for a cartridge
            io_ctl  <= 8'h0F;
        end else if (ce && io_wr && pg == 2'b00) begin
            if (a[0]) io_ctl <= dout;
            else      mem_ctl <= {dout[6], dout[4], dout[2]};
        end
    wire wram_on = !mem_ctl[1];
    wire io_on   = !mem_ctl[0];
    assign cart_en = !mem_ctl[2];

    // ---- Work RAM: 8 KB, zeroed after a reset with $AB at $C000 ----
    logic [7:0]  wram [0:8191];
    logic [7:0]  wram_q;
    logic [12:0] clr_addr;
    logic        hi;     // the address is in $C000-$FFFF
    logic        hi_wram;  // ...and reads work RAM
    assign hi      = a[15:14] == 2'b11;
    assign hi_wram = wram_on || (cart_en && !cart_hi);
    wire   wram_we = clearing || (ce && mem_wr && hi && hi_wram);
    always_ff @(posedge clk) begin
        if (wram_we) wram[clearing ? clr_addr : a[12:0]] <= clearing ? (clr_addr == '0 ? 8'hAB : 8'h00) : dout;
        wram_q <= wram[a[12:0]];
    end
    always_ff @(posedge clk)
        if (rst) begin
            clearing <= 1'b1;
            clr_addr <= '0;
        end else if (clearing) begin
            clr_addr <= clr_addr + 13'd1;
            if (clr_addr == 13'h1FFF) clearing <= 1'b0;
        end

    // ---- The cartridge ----
    assign cart_addr  = a;
    assign cart_wdata = dout;
    assign cart_wr    = ce && mem_wr && cart_en;
    assign cart_hi_wr = !wram_on;

    // ---- The joypad ports ----
    // A pin set as an output reads back the level written (the export console's: the Japanese one
    // reads TH inverted); as an input, the controller's (TH unconnected on a joypad: 1).
    wire  [5:0] p1 = ~keys[5:0];
    wire  [5:0] p2 = ~keys2;
    wire        tr_a = io_ctl[0] ? p1[5] : io_ctl[4];
    wire        th_a = io_ctl[1] ? 1'b1  : io_ctl[5];
    wire        tr_b = io_ctl[2] ? p2[5] : io_ctl[6];
    wire        th_b = io_ctl[3] ? 1'b1  : io_ctl[7];
    wire  [7:0] port_dc = {p2[1:0], tr_a, p1[4:0]};
    wire  [7:0] port_dd = {th_b, th_a, 2'b11, tr_b, p2[4:2]};

    // ---- The data bus ----
    always_comb begin
        din = 8'hFF;
        if (ack)
            din = 8'hFF;
        else if (iorq) begin
            if (pg == 2'b11 && io_on) din = a[0] ? port_dd : port_dc;
        end else if (hi) begin
            if (hi_wram) din = wram_q;
            else if (cart_en) din = cart_rdata;
        end else if (cart_en)
            din = cart_rdata;
    end

    // ---- The SDSC debug console ----
    assign sdsc_valid = ce && io_wr && a[7:0] == 8'hFD;
    assign sdsc_data  = dout;
    assign sdsc_stop  = ce && io_wr && a[7:0] == 8'hFC && dout == 8'h01;

    // ---- Frames, until the VDP: 262 lines of 228 T-states; Pause sampled as line 261 starts ----
    logic [7:0] lt;    // the T-state in the line
    logic [8:0] line;
    always_ff @(posedge clk)
        if (rst) begin
            lt   <= '0;
            line <= '0;
            nmi  <= 1'b0;
        end else if (ce) begin
            lt <= lt == 8'd227 ? 8'd0 : lt + 8'd1;
            if (lt == 8'd227) begin
                line <= line == 9'd261 ? 9'd0 : line + 9'd1;
                if (line == 9'd260) nmi <= keys[6];
            end
        end
    assign frame_end = ce && lt == 8'd227 && line == 9'd261;

    wire unused = &{1'b0, rfsh, rd, a[5:1]};
endmodule
