// SPDX-License-Identifier: Apache-2.0
// The Sega Master System (an export Master System II, without a BIOS): the
// Z80 (`cpu/z80`) on the console's memory map and port decoding, with its
// 8 KB of work RAM, the memory control port ($3E), the I/O control port
// ($3F) with TH and TR, the two joypad ports, Pause as the NMI, and the SDSC
// debug console's port as a byte stream. The cartridge is outside, on
// `cart_*` (sms_cart: the Sega mapper and its RAM).
//
// Clocks: `ce_m` is the console's master clock (10.738635 MHz), its ticks at
// least 2 clocks apart. The VDP takes a dot every 2 master ticks and the CPU a
// T-state every 3 (3.579545 MHz), as on the console; the CPU's T-state comes a
// clock after its master tick, so its port accesses never land on a dot's
// clock. A read takes block RAM's registered output, a clock after the address
// came. A write lands at the clock that ends its strobe T-state.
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
// The VDP (sms_vdp) drives /INT, ends frames and samples Pause where MesenCE's
// does (as the V counter becomes 261), and a rising TH latches its H counter.
// The PSG (audio/sn76489, in the VDP on the real console) takes writes to
// ports $40-$7F; its ticks fall every 16 T-states from reset (PSG_PHASE).
//
// After a reset the system zeroes work RAM (`clearing`: hold `ce` low until
// it ends) and puts $AB at $C000, as MesenCE starts without a BIOS: the value
// a BIOS leaves of port $3E there, which programs read back.
//
// With `gg` (held through and after a reset) it is a Game Gear, as MesenCE
// has it: $A8 at $C000; the cartridge's slot and the I/O ports always on
// (port $3E's bits 6 and 2 do nothing); Pause is the Start button, read on
// port $00 (bit 7, 0 pressed; bit 6 1, an export console), not an NMI; ports
// $01-$03 and $05 hold what is written (the link port's, not built; from $7F,
// $FF, $00 and $00), but for $05's bits 0-2, its serial status (read only, 0:
// nothing sent or received; Gearsystem and MAME, where MesenCE keeps what is
// written there and drops $01's bit 7), $04 reads $FF, and $06 sets the PSG's stereo (audio/sn76489's pan); ports
// $07-$3F read $FF; of $C0-$FF only $C0/$DC and $C1/$DD read the joypad
// ports, the rest $FF. Writes to $07 and up decode as the Master System's.
// Its Z80 starts with SP $DFF0, as a BIOS leaves it, not the chip's $FFFF: Ecco
// the Dolphin pushes before it sets SP (from $FFFF its pushes change the
// mapper's banks), and ran on Japanese Game Gears, which have no BIOS; MAME
// and Gearsystem start it so. The Master System's starts at $FFFF.
module sms #(
    // Where the CPU's T-states and the VDP's dots fall among the master clock's ticks, and the
    // VDP's start: set against MesenCE's (README)
    parameter int CPU_PHASE   = 0,  // 0-2: the master tick of the 3 a T-state takes
    parameter int DOT_PHASE   = 0,  // 0-1: the master tick of the 2 a dot takes
    parameter int START_CYCLE = 3,
    parameter int START_LINE  = 0,
    parameter int PSG_PHASE   = 0   // 0-15: the T-state, of the 16 from reset, the PSG ticks on
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        ce_m,        // a master clock tick
    input  logic        gg,          // a Game Gear
    output logic        clearing,    // zeroing work RAM and video RAM after a reset: hold ce_m low until it ends

    output logic [15:0] cart_addr,
    output logic        cart_en,     // port $3E enables the cartridge's slot
    output logic        cart_wr,     // write cart_wdata at cart_addr at this clock (slot enabled)
    output logic        cart_hi_wr,  // ...and the cartridge may take a write at $C000-$FFFF (work RAM is off)
    output logic [7:0]  cart_wdata,
    input  logic [7:0]  cart_rdata,  // the cartridge's byte at cart_addr, a clock after it came
    input  logic        cart_hi,     // the cartridge maps its RAM at $C000-$FFFF
    output logic        cart_rd,     // the CPU's read strobe is on the cartridge's slot below $C000
    output logic        cpu_next,    // the next master tick makes a CPU T-state (from registers)

    input  logic [7:0]  keys,        // 1 pressed: Reset, Pause, then controller 1: 2, 1, right, left, down, up (bit 7 to 0)
    input  logic [5:0]  keys2,       // controller 2: 2, 1, right, left, down, up

    output logic [7:0]  sdsc_data,   // a byte written to port $FD
    output logic        sdsc_valid,
    output logic        sdsc_stop,   // a write of 1 to port $FC

    output logic        frame_end,   // a frame ends: the VDP's line after the picture starts
    output logic        pix_we,      // a pixel of the picture (sms_vdp)
    output logic [7:0]  pix_x,
    output logic [7:0]  pix_y,
    output logic [11:0] pix_color,
    output logic [8:0]  lines,       // the picture's lines: 192, 224 or 240
    output logic        vid_we,      // the display's window (sms_vdp's)
    output logic [7:0]  vid_x,
    output logic [7:0]  vid_y,
    output logic [11:0] vid_color,
    output logic        vid_end,
    output logic        ce,          // a CPU T-state (for the system's counts)
    output logic        psg_tick,    // the PSG counted, with ce
    output logic [14:0] psg_mix,     // the PSG's channels mixed (audio/sn76489's left mix: the Master System's mono)
    output logic [14:0] psg_mix_r,   // ...and its right mix (the Game Gear's right side)
    output logic        psg_wr,      // a write to the PSG lands at this clock
    output logic [112:0] psg_state,  // the PSG's state, for the sim's comparison with MesenCE's (sms_roms_test)
    output logic [15:0] cpu_pc,
    output logic        cpu_boundary,
    output logic        cpu_halt
);
    // ---- Clocks ----
    logic [2:0] m6;  // the master tick, mod 6
    logic       ce_dot;
    always_ff @(posedge clk)
        if (rst) begin
            m6 <= '0;
            ce <= 1'b0;
        end else begin
            ce <= ce_m && (m6 == 3'(CPU_PHASE) || m6 == 3'(CPU_PHASE + 3));
            if (ce_m) m6 <= m6 == 3'd5 ? 3'd0 : m6 + 3'd1;
        end
    assign ce_dot = ce_m && m6[0] == 1'(DOT_PHASE);
    assign cpu_next = m6 == 3'(CPU_PHASE) || m6 == 3'(CPU_PHASE + 3);

    // ---- The CPU ----
    logic [15:0] a;
    logic [7:0]  dout, din;
    logic        m1, mreq, iorq, rd, wr, rfsh;
    logic        nmi, irq, irq_q, vdp_irq, vdp_irq_on, irq_on_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] st_rdata;
    /* verilator lint_on UNUSEDSIGNAL */
    cpu_z80 #(.SAVE_STATE(1'b0)) u_cpu (
        .clk, .rst, .ce,
        .rst_sp(gg ? 16'hDFF0 : 16'hFFFF),  // the Game Gear's: see above
        .addr(a), .dout, .din, .m1, .mreq, .iorq, .rd, .wr, .rfsh, .halt(cpu_halt),
        .wait_req(1'b0), .irq, .nmi,
        .dbg_pc(cpu_pc), .dbg_boundary(cpu_boundary),
        .st_addr(4'd0), .st_rdata, .st_we(1'b0), .st_wdata(32'd0));

    wire mem_wr = mreq && wr;
    wire io_wr  = iorq && wr;
    wire ack    = iorq && m1;       // an interrupt acknowledge: the bus floats, $FF
    wire [1:0] pg = {a[7], a[6]};   // the port's group

    // ---- Port $3E (memory control) and port $3F (I/O control) ----
    logic [2:0] mem_ctl;  // port $3E's bits 6, 4 and 2: the cartridge's slot off, work RAM off, I/O off
    logic [7:0] io_ctl;   // bits 3-0 TH-B, TR-B, TH-A, TR-A are inputs; bits 7-4 their levels as outputs
    wire gg_low    = gg && a[7:0] < 8'h07;   // the Game Gear's ports $00-$06
    wire io_ctl_wr = ce && io_wr && pg == 2'b00 && a[0] && !gg_low;
    always_ff @(posedge clk)
        if (rst) begin
            mem_ctl <= 3'b000;  // $AB, as a BIOS leaves it for a cartridge
            io_ctl  <= 8'h0F;
        end else if (ce && io_wr && pg == 2'b00 && !gg_low) begin
            if (a[0]) io_ctl <= dout;
            else      mem_ctl <= {dout[6], dout[4], dout[2]};
        end
    wire wram_on = !mem_ctl[1];
    wire io_on   = !mem_ctl[0] || gg;
    assign cart_en = !mem_ctl[2] || gg;

    // ---- The Game Gear's ports $01-$06 ----
    logic [7:0] gg_ext, gg_cfg, gg_send, gg_ser;
    wire        pan_wr = ce && io_wr && gg && a[7:0] == 8'h06;
    always_ff @(posedge clk)
        if (rst) begin
            // The hardware's (SMS Power!'s documentation, and Gearsystem's): MesenCE 2.2.1 starts $01 at $FF
            // and $02 at $7F, which sms_frames.py sets to these.
            gg_ext <= 8'h7F; gg_cfg <= 8'hFF; gg_send <= 8'h00; gg_ser <= 8'h00;
        end else if (ce && io_wr && gg)
            case (a[7:0])
                8'h01: gg_ext  <= dout;
                8'h02: gg_cfg  <= dout;
                8'h03: gg_send <= dout;
                8'h05: gg_ser  <= {dout[7:3], 3'b000};
                default: ;
            endcase

    // ---- Work RAM: 8 KB, zeroed after a reset with $AB at $C000 ----
    logic [7:0]  wram [0:8191];
    logic [7:0]  wram_q;
    logic [12:0] clr_addr;
    logic        clr_ram, clr_vram;
    logic        hi;     // the address is in $C000-$FFFF
    logic        hi_wram;  // ...and reads work RAM
    assign hi      = a[15:14] == 2'b11;
    assign hi_wram = wram_on || (cart_en && !cart_hi);
    wire   wram_we = clr_ram || (ce && mem_wr && hi && hi_wram);
    always_ff @(posedge clk) begin
        if (wram_we) wram[clr_ram ? clr_addr : a[12:0]] <= clr_ram ? (clr_addr == '0 ? (gg ? 8'hA8 : 8'hAB) : 8'h00) : dout;
        wram_q <= wram[a[12:0]];
    end
    always_ff @(posedge clk)
        if (rst) begin
            clr_ram  <= 1'b1;
            clr_addr <= '0;
        end else if (clr_ram) begin
            clr_addr <= clr_addr + 13'd1;
            if (clr_addr == 13'h1FFF) clr_ram <= 1'b0;
        end
    assign clearing = clr_ram || clr_vram;

    // ---- The cartridge ----
    assign cart_addr  = a;
    assign cart_wdata = dout;
    assign cart_wr    = ce && mem_wr && cart_en;
    assign cart_hi_wr = !wram_on;
    assign cart_rd    = mreq && rd && !hi && cart_en;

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
    // Bit 4 is the console's Reset button (0 pressed: a button games read, not a reset); the Game
    // Gear has none.
    wire        reset_n = !(keys[7] && !gg);
    wire  [7:0] port_dd = {th_b, th_a, 1'b1, reset_n, tr_b, p2[4:2]};
    // TH as a port $3F write leaves it: a rise latches the VDP's H counter.
    wire        th_a_new = dout[1] ? 1'b1 : dout[5];
    wire        th_b_new = dout[3] ? 1'b1 : dout[7];
    wire        th_rise  = io_ctl_wr && ((!th_a && th_a_new) || (!th_b && th_b_new));

    // ---- The VDP ----
    wire        vdp_port = iorq && !m1 && (pg == 2'b01 || pg == 2'b10);
    logic [7:0] vdp_rdata;
    logic       pause_tick;
    sms_vdp #(.START_CYCLE(START_CYCLE), .START_LINE(START_LINE)) u_vdp (
        .clk, .rst, .ce_dot, .gg, .clearing(clr_vram),
        .port_cnt(pg == 2'b01), .port_a0(a[0]),
        .port_rd(ce && vdp_port && rd), .port_wr(ce && io_wr && pg == 2'b10),
        .port_wdata(dout), .port_rdata(vdp_rdata), .th_rise,
        .irq(vdp_irq), .irq_on(vdp_irq_on), .pause_tick, .frame_end,
        .pix_we, .pix_x, .pix_y, .pix_color, .lines,
        .vid_we, .vid_x, .vid_y, .vid_color, .vid_end);

    // The CPU samples /INT in an instruction's last T-state, a T-state after
    // the point where it reads and writes ports (the end of T3). MesenCE
    // takes both at a cycle's end, so the VDP's own interrupts (its frame and
    // line events) reach the CPU a T-state late, keeping them as far from the
    // port accesses as there. A write's effect isn't delayed, either way:
    // a status read (or a write turning the interrupt off) in an
    // instruction's T3 drops /INT before that instruction's last T-state, so
    // EI / IN A,($BF) takes no interrupt (Bomber Raid relies on it); and a
    // write turning an interrupt on while its flag is set raises /INT in
    // time for the OUT's last T-state, so it's taken straight after the OUT
    // (Rambo: First Blood Part II relies on it). Both as in MesenCE,
    // Gearsystem and MAME. Only a write that turns an interrupt on hurries
    // it: other VDP writes leave the flags' rise a T-state late (Ys: The
    // Vanished Omens' VRAM writes).
    always_ff @(posedge clk)
        if (rst) begin
            irq_q <= 1'b0;
            irq_on_q <= 1'b0;
        end else if (ce) begin
            irq_q <= vdp_irq;
            irq_on_q <= vdp_irq_on;
        end
    assign irq = vdp_irq && (irq_q || irq_on_q);

    // ---- The data bus ----
    always_comb begin
        din = 8'hFF;
        if (ack)
            din = 8'hFF;
        else if (iorq && gg) begin
            case (a[7:0])
                8'h00: din = {!keys[6], 1'b1, 6'd0};
                8'h01: din = gg_ext;
                8'h02: din = gg_cfg;
                8'h03: din = gg_send;
                8'h05: din = gg_ser;
                8'hC0, 8'hDC: din = port_dc;
                8'hC1, 8'hDD: din = port_dd;
                default: if (pg == 2'b01 || pg == 2'b10) din = vdp_rdata;
            endcase
        end else if (iorq) begin
            if (pg == 2'b11 && io_on) din = a[0] ? port_dd : port_dc;
            else if (pg == 2'b01 || pg == 2'b10) din = vdp_rdata;
        end else if (hi) begin
            if (hi_wram) din = wram_q;
            else if (cart_en) din = cart_rdata;
        end else if (cart_en)
            din = cart_rdata;
    end

    // ---- The SDSC debug console ----
    // ---- The PSG: ports $40-$7F, written only ----
    // A write lands a T-state after the Z80's write strobe, at the end of the I/O cycle, where
    // MesenCE's lands (it counts the cycle's 4 T-states, then writes): our Z80 writes a port at
    // the end of T3, as the chip does. Which T-state the real PSG takes it on isn't known.
    logic       psg_pend;
    logic [7:0] psg_wdata;
    always_ff @(posedge clk)
        if (rst) psg_pend <= 1'b0;
        else if (ce) begin
            psg_pend  <= io_wr && pg == 2'b01;
            psg_wdata <= dout;
        end
    assign psg_wr = ce && psg_pend;
    logic [2:0]  p_latch, p_out, p_ctl;
    logic [29:0] p_reload, p_timer;
    logic [9:0]  p_ntimer;
    logic [15:0] p_lfsr, p_vols;
    logic [7:0]  p_pan;
    logic [3:0]  p_bits;
    logic        p_lfsr_in, p_nout;
    sn76489 #(.TICK_PHASE(PSG_PHASE)) u_psg (
        .clk, .rst, .ce, .wr(psg_wr), .wdata(psg_wdata), .pan_wr, .pan_wdata(dout),
        .tick(psg_tick), .bits(p_bits), .vols(p_vols), .mix_l(psg_mix), .mix_r(psg_mix_r),
        .dbg_latch(p_latch), .dbg_reload(p_reload), .dbg_timer(p_timer), .dbg_out(p_out),
        .dbg_noise_ctl(p_ctl), .dbg_noise_timer(p_ntimer), .dbg_lfsr(p_lfsr), .dbg_lfsr_in(p_lfsr_in),
        .dbg_noise_out(p_nout), .dbg_pan(p_pan));
    assign psg_state = {p_vols, p_nout, p_lfsr_in, p_lfsr, p_ntimer, p_ctl, p_out, p_timer, p_reload, p_latch};

    assign sdsc_valid = ce && io_wr && a[7:0] == 8'hFD;
    assign sdsc_data  = dout;
    assign sdsc_stop  = ce && io_wr && a[7:0] == 8'hFC && dout == 8'h01;

    // ---- Pause: the NMI's level, sampled once a frame where MesenCE samples it ----
    always_ff @(posedge clk)
        if (rst) nmi <= 1'b0;
        else if (pause_tick) nmi <= keys[6] && !gg;

    wire unused = &{1'b0, rfsh, p_bits, p_pan};
endmodule
