// SPDX-License-Identifier: Apache-2.0
// The NES, as far as it's built: the 2A03's CPU, APU and DMA, the 2C02 PPU,
// 2 KB of RAM, a cartridge (PRG ROM in the board's memory, CHR ROM or RAM in
// block RAM, 8 KB of PRG RAM at $6000 if it has any, and its mapper, nes_cart,
// configured by registers from the ROM's header), and two standard
// controllers, under the test shell, with a save-state controller. Reads of $4018-$5FFF give open bus. The APU's channel
// levels go into the audio CRC, and through apu_mixer and audio/resampler out
// as 48 kHz PCM (800 samples per 29,780.5 CPU cycles, the average NES frame:
// 48 kHz against a 60 Hz display that the NES keeps pace with).
//
// The board's memory is a byte port, as memory/sdram's: the board puts SDRAM,
// block RAM or anything else behind it. memory/arbiter shares it between the
// CPU's PRG reads, first, and the shell.
//
// CHR ROM too big for its block RAM can come from the board's memory instead
// (CHR_EXT, for SDRAM like the Tang Nano 20K's; see "CHR ROM from the board's
// memory" below). Then CHR's reads go first of all, a word at a time
// (mem_rdata_w), each a dot ahead of the PPU's fetch, with the others kept
// out of the clocks just before one may come and refreshes held off while
// one waits (mem_ref_hold). It needs at least 8 clocks a dot.
//
// Timing. The PPU runs one dot per pulse of a phase accumulator at DOT_NUM/
// DOT_DEN of the clock: the NTSC rate exactly, on average. Each CPU cycle is
// three dots; the CPU's PPU register access falls after the second and its
// NMI sample after the third, as in MesenCE, and after reset the PPU runs
// LEAD_DOTS dots before the CPU's first cycle, which lines its first opcode
// fetch up with MesenCE's. A CPU cycle starts the clock after the last one
// ended: its address is valid then, a PRG read goes to memory at once (the
// cycle's last dot waits for it, if memory is slow; the sticky `late` status
// bit would record data that still missed), and RAM is read on that first
// clock and written on the last.
//
// The system stops and starts only between CPU cycles, so stopping (by the
// shell, a cycle or frame count, the video probe's capture, a save state or
// pacing for the display) leaves the CPU's bus and the PPU's output exactly as
// they would have been: the same on any board and in the sim.
//
// The PPU's pixels go out to nes_video, the HDMI output; with pacing on, the
// system waits at each frame's end for nes_video's request (see README.md).
//
// Shell address map (see README.md for the registers):
//   0x00000000-0x007FFFFF  the board's memory: PRG ROM from 0
//   0x01000000-0x010000FF  control and status registers
//   0x02000000-0x0200FFFF  the CPU's address space: RAM and PRG RAM; the rest reads 0
//   0x03000000-0x03003FFF  the PPU's: the first 8 KB of CHR, unbanked ($0000-$1FFF), and the
//                          nametables ($2000-$3FFF); 0x03004000-0x030047FF the nametable
//                          RAM as it is, unmirrored
//   0x04000000-0x0400000F  CPU save state; 0x04001000-0x04001193 PPU save state;
//                          0x04002000-0x04002053 the system's own; 0x04003000-0x04003043 APU save state
//   0x05000000-0x050003BF  line CRCs of the last frame; 0x05001000-0x050011FF the captured line
//   0x06000000-0x06007FFF  the save-state buffer
//   0x07000000-0x070007FF  the input script: 512 entries, written only
//   0x08000000-...         all of CHR in block RAM, unbanked (2^CHR_AW bytes)
//   0x00400000-0x007FFFFF  with CHR_EXT, CHR ROM in the board's memory, each tile's
//                          row r of plane p at byte 16 x tile + 2r + p
// LEDs (active low): led[0] a corrupt command frame, led[1] a stalled one,
// led[2] memory ready, led[3] running, led[4] halted or late, led[5] heartbeat.
module nes #(
    parameter int          CLKS_PER_BIT = 18,       // 27 MHz / 18 = 1.5 Mbaud
    parameter int          IDLE_CLKS    = 270_000,  // 10 ms at 27 MHz
    parameter int          DOT_NUM      = 35,       // PPU dots per DOT_DEN clocks:
    parameter int          DOT_DEN      = 176,      //   5.369318 MHz from 27 MHz
    parameter int          LEAD_DOTS    = 5,
    parameter bit          PACE         = 1'b0,     // keep pace with a display from reset
    parameter bit          SAVE_STATE   = 1'b1,     // 0 leaves out save states, for a board short of logic
    parameter int          CHR_AW       = 13,       // CHR ROM or RAM: 2^CHR_AW bytes of block RAM
    parameter int          CHR_BANK_AW  = CHR_AW,   // ...built from banks of 2^CHR_BANK_AW (openXC7: 32 KB)
    parameter int          MEM_AW       = 23,       // the board's memory: 2^MEM_AW bytes, for PRG ROM
    parameter bit          CHR_EXT      = 1'b0,     // CHR ROM can come from the board's memory
    parameter int          TRACE_AW     = 10,       // the trace buffer keeps the last 2^TRACE_AW CPU cycles
    parameter bit          DEBUG        = 1'b1,     // 0: the lean build, to play on (see README.md); needs SAVE_STATE 0
    parameter logic [31:0] BUILD_ID     = '0
) (
    input  logic        clk,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [5:0]  led,

    // The board's memory, as memory/sdram's user port.
    output logic        mem_req,
    output logic        mem_we,
    output logic [22:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic        mem_ack,
    input  logic [7:0]  mem_rdata,
    input  logic [31:0] mem_rdata_w,  // with CHR_EXT: a read's whole 32-bit word, byte lanes in address order
    input  logic        mem_ready,
    output logic        mem_ref_hold, // with CHR_EXT: keep the memory's refresh away now
    input  logic [95:0] mem_stats,    // a memory cache's counts, for registers 7C-87 (0 without one)

    // The picture, to nes_video, and its pacing and checks (see nes_video).
    output logic        pix_valid,
    output logic [8:0]  pix,
    output logic [7:0]  pix_x,
    output logic [7:0]  pix_y,
    output logic        v_waiting,
    input  logic        v_req,
    output logic        v_cap_t,
    input  logic [31:0] v_crc,
    input  logic        v_crc_ok,
    input  logic        v_crc_t,
    input  logic [15:0] v_shown,
    input  logic [15:0] v_late,
    input  logic [15:0] v_overrun,

    // The sound: a one-clock pulse with each 48 kHz sample, signed.
    output logic        a_valid,
    output logic [15:0] a_pcm
);
    logic rst;
    por u_por (.clk, .rst);

    // ---- Test shell, and the save-state controller ----
    // Both master the system's bus (s_*); the controller takes it for a
    // command's walk once the shell has no access in flight, and the shell's
    // next access waits until the walk is done.
    logic [31:0] t_addr, s_addr;
    logic        t_req, t_we, t_ack, s_req, s_we, s_ack;
    logic [7:0]  t_wdata, t_rdata, s_wdata, s_rdata;
    logic        crc_error, timeout;

    // The lean build (DEBUG=0) keeps the shell for loading and the live
    // controller registers, writes only: the shell has no PEEK or CRC, every
    // read gives 0, and the stops, captures, CRCs, trace buffer, video probe,
    // input script, vector override, reset button and alignment register are
    // left out (held at their power-up values, so synthesis drops them).
    if (!DEBUG && SAVE_STATE) begin : g_bad
        $error("nes: the lean build (DEBUG=0) has no save states: set SAVE_STATE=0");
    end

    test_shell #(.CLKS_PER_BIT(CLKS_PER_BIT), .IDLE_CLKS(IDLE_CLKS), .BUILD_ID(BUILD_ID), .READS(DEBUG)) u_shell (
        .clk, .rst, .uart_rx, .uart_tx,
        .bus_addr(t_addr), .bus_req(t_req), .bus_we(t_we), .bus_wdata(t_wdata),
        .bus_ack(t_ack), .bus_rdata(t_rdata),
        .crc_error, .timeout);

    // The regions a save state walks, in order: the CPU's, PPU's, system's and
    // APU's state words, RAM, PRG RAM, CHR RAM (the first 8 KB) and the
    // nametable RAM. 21,052 bytes.
    localparam int SS_REGIONS = 8;
    localparam logic [SS_REGIONS*32-1:0] SS_BASES = {
        32'h03004000, 32'h03000000, 32'h02006000, 32'h02000000,
        32'h04003000, 32'h04002000, 32'h04001000, 32'h04000000};
    localparam logic [SS_REGIONS*32-1:0] SS_LENS = {
        32'd2048, 32'd8192, 32'd8192, 32'd2048, 32'd68, 32'd84, 32'd404, 32'd16};

    logic [7:0]  ss_cmd, ss_done, ss_hq;
    logic        ss_busy, ss_hold_req, ss_hold_frame, ss_ready, ss_own;
    logic        b_req, b_we, b_ack;
    logic [31:0] b_addr;
    logic [7:0]  b_wdata;
    wire         sel_ssbuf;
    wire         ss_hwe;

    // Without save states (SAVE_STATE=0), no controller and no buffer (16
    // block RAMs on a GW2A): commands do nothing, and register 3A says so.
    if (SAVE_STATE) begin : g_ss
        save_state_ctrl #(.NREG(SS_REGIONS), .BASES(SS_BASES), .LENS(SS_LENS), .AW(15)) u_ss (
            .clk, .rst,
            .cmd(ss_cmd), .done(ss_done), .busy(ss_busy),
            .hold(ss_hold_req), .hold_frame(ss_hold_frame), .ready(ss_ready),
            .b_req, .b_we, .b_addr, .b_wdata, .b_ack, .b_rdata(s_rdata),
            .h_addr(s_addr[14:0]), .h_we(ss_hwe), .h_wdata(s_wdata), .h_rdata(ss_hq));
    end else begin : g_no_ss
        assign ss_done       = '0;
        assign ss_busy       = 1'b0;
        assign ss_hold_req   = 1'b0;
        assign ss_hold_frame = 1'b0;
        assign b_req         = 1'b0;
        assign b_we          = 1'b0;
        assign b_addr        = '0;
        assign b_wdata       = '0;
        assign ss_hq         = '0;
        wire unused_ss = &{1'b0, ss_ready, ss_hwe, ss_cmd, b_ack};
    end

    always_ff @(posedge clk)
        ss_own <= !rst && ss_busy && (ss_own || !t_req);

    assign s_addr  = ss_own ? b_addr : t_addr;
    assign s_req   = ss_own ? b_req : t_req;
    assign s_we    = ss_own ? b_we : t_we;
    assign s_wdata = ss_own ? b_wdata : t_wdata;
    assign b_ack   = ss_own && s_ack;
    assign t_ack   = !ss_own && s_ack;
    assign t_rdata = s_rdata;

    wire s_new     = s_req && !s_ack;
    wire sel_sdram = s_addr[31:23] == 9'h000;
    wire sel_reg   = s_addr[31:24] == 8'h01;
    wire sel_mem   = s_addr[31:24] == 8'h02;
    wire sel_vram  = s_addr[31:24] == 8'h03;
    wire sel_state = s_addr[31:24] == 8'h04;
    wire sel_probe = s_addr[31:24] == 8'h05;
    assign sel_ssbuf = s_addr[31:24] == 8'h06;
    wire sel_input = s_addr[31:24] == 8'h07;
    wire sel_chr   = s_addr[31:24] == 8'h08;
    wire sel_trace = s_addr[31:24] == 8'h09;

    // ---- Control registers ----
    logic        ctrl_run, ctrl_reset, mirror_v, chr_ram, wram_on, chr_ext, cart_mmc6;
    logic [7:0]  mapper;
    logic [22:0] prg_mask;
    logic [17:0] chr_mask;
    logic [15:0] vec;
    logic        vec_en;
    logic [31:0] stop_at, stop_frame, cycles, frames;
    logic        frame_end;   // the PPU's, below
    logic        stopped, late;
    logic [31:0] mem_waits;  // clocks the dots waited for memory since reset
    logic [31:0] trace_crc;
    logic        cap_en;
    logic [31:0] cap_frame;
    logic [7:0]  cap_line;

    // ---- Clock enables ----
    // dot_slot, then v_hold: the two clocks before a dot, when the PPU has its
    // video memory: it reads on dot_slot and the data holds through the dot,
    // so the PPU's next-dot logic gets a clock to settle on it.
    // ppu_ce: the dot. reg_ce: the PPU register access, the clock after the
    // CPU cycle's second dot. ce (state C_END): the CPU cycle's end, the clock
    // after its third dot. C_START: the next cycle's first clock, or the
    // clocks it waits while the system is stopped.
    typedef enum logic [1:0] {C_LEAD, C_START, C_RUN, C_END} cstate_t;

    cstate_t    cs;
    logic       go, sys_rst, halted, cap_held, ss_hold, pace_wait;
    logic       dot_slot, v_hold, ppu_ce, reg_ce, ce, cyc_start;
    logic       ppu_ce_q;  // the clock after ppu_ce, when the PPU's new address is out
    logic [1:0] dn;    // dots so far in this CPU cycle
    logic [2:0] lead;
    logic [2:0] lead_dots;  // register 8F: the lead after a reset, the CPU/PPU alignment

    // Stops are levels, so raising a limit runs on from where it stopped.
    // The checks are registered: each count against its limit as it stood a
    // clock before, and as it stands if it stepped on that clock (cycles on
    // ce, frames on frame_end). Otherwise the counts and limits change only
    // from the shell, at a reset or by a load, while the system isn't running.
    logic cyc_ge, cyc_ge1, frm_ge, frm_ge1, ce_p, fe_p;
    always_ff @(posedge clk) begin
        cyc_ge  <= stop_at != '0 && cycles >= stop_at;
        cyc_ge1 <= stop_at != '0 && 33'(cycles) + 33'd1 >= 33'(stop_at);
        frm_ge  <= stop_frame != '0 && frames >= stop_frame;
        frm_ge1 <= stop_frame != '0 && 33'(frames) + 33'd1 >= 33'(stop_frame);
        ce_p    <= ce;
        fe_p    <= frame_end;
    end
    assign stopped   = DEBUG && ((ce_p ? cyc_ge1 : cyc_ge) || (fe_p ? frm_ge1 : frm_ge));
    assign sys_rst   = rst || ctrl_reset;
    // The reset button (registers 90-97): pressed at the end of a chosen frame,
    // at the next boundary between CPU cycles. As in MesenCE, it restarts the
    // console's timing as a power-up does (the CPU's reset sequence, the PPU
    // at the pre-render line, the CPU/PPU alignment, DMA, the cycle count and
    // with it the APU's parity), but RAM, the mapper, the counts of frames, the
    // CRCs and the CPU, PPU and APU state MesenCE keeps (below) stay.
    logic        sreset, sreset_pend;
    logic [31:0] reset_at[2];  // frames ended when the button is pressed; 0 never
    wire         boot = sys_rst || sreset;
    assign sreset = sreset_pend && cs == C_START && !sys_rst;  // between CPU cycles
    logic       chr_cold;  // CHR from the board's memory has to be fetched before the system runs
    assign go        = ctrl_run && !ctrl_reset && !stopped && mem_ready && !cap_held && !ss_hold && !pace_wait
                       && !chr_cold;
    assign cyc_start = cs == C_START && go;
    assign ce        = cs == C_END;

    // The dots wait while memory is behind (below), which changes nothing
    // but how long the system takes. A cycle's PRG byte that isn't back yet
    // (cpu_wait) stops the dots, as `en`. A dot's CHR word from the board's
    // memory (chr_wait) is needed only on the dot's own dot_slot, the clock
    // its next dot is due, so it holds back only that pulse (`hold`): a word
    // that lands a clock or two into the dot that reads it costs nothing.
    // (Stopping the dots until it landed made the 20K's NES wait about 13,800
    // clocks a frame with 256 KB of CHR, 79% of its spare time keeping pace
    // with the display.) mem_waits counts the clocks lost either way.
    logic cpu_wait, chr_wait, dot_held;

    clock_enable #(.NUM(DOT_NUM), .DEN(DOT_DEN)) u_dot (
        .clk, .rst(boot), .en((cs == C_RUN || cs == C_END || go) && !cpu_wait), .hold(chr_wait), .ce(dot_slot),
        .held(dot_held));

    logic        st_we_cpu, st_we_ppu, st_we_sys, st_we_apu, st_we_cart;  // save-state writes, below
    logic [3:0]  st_sys_w;
    logic [31:0] st_wdata;
    logic [13:2] st_a;     // the state port's word address and write strobe, registered (below)
    logic        st_c;

    always_ff @(posedge clk) begin
        v_hold <= dot_slot;
        ppu_ce <= v_hold;
        reg_ce <= ppu_ce && cs == C_RUN && dn == 2'd1;
        case (cs)
            C_LEAD:
                if (ppu_ce) begin
                    lead <= lead - 3'd1;
                    if (lead == 3'd1)
                        cs <= C_START;
                end
            C_START:
                if (go) begin
                    cs <= C_RUN;
                    dn <= '0;
                end
            C_RUN:
                if (ppu_ce) begin
                    dn <= dn + 2'd1;
                    if (dn == 2'd2)
                        cs <= C_END;
                end
            default:
                cs <= C_START;
        endcase
        if (st_we_sys && st_sys_w == 4'd4) begin
            cs   <= cstate_t'(st_wdata[5:4]);
            lead <= st_wdata[8:6];
        end
        if (boot) begin
            v_hold <= 1'b0;
            ppu_ce <= 1'b0;
            reg_ce <= 1'b0;
            cs     <= lead_dots == '0 ? C_START : C_LEAD;
            lead   <= lead_dots;
            dn     <= '0;
        end
    end

    // ---- CPU ----
    logic [15:0] cpu_addr;
    logic        cpu_we, cpu_sync, cpu_rdy, nmi_n, irq_n, apu_irq_n, cart_irq_n;
    logic [7:0]  cpu_dout, cpu_din;
    logic [31:0] cpu_st_rdata;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] dbg_pc;
    logic [7:0]  dbg_a, dbg_x, dbg_y, dbg_s, dbg_p;
    /* verilator lint_on UNUSEDSIGNAL */

    // DIN_REG: the CPU takes its read data a clock before its cycle's end
    // (ce, C_END), from a register. Every source below holds by then: PRG and
    // RAM data arrive by the third dot, the PPU's from the clock after reg_ce,
    // the APU's and the pads' shift registers change only on ce, and the pads
    // themselves at a frame's end, the clock after a dot, never the clock
    // before ce. So the path from the CPU's address through the read decode
    // stops at that register instead of going on into the ALU.
    cpu_6502 #(.DECIMAL(0), .SAVE_STATE(SAVE_STATE), .DIN_REG(1'b1)) u_cpu (
        .clk, .rst(sys_rst), .soft_rst(sreset), .ce,
        .addr(cpu_addr), .we(cpu_we), .dout(cpu_dout), .din(cpu_din),
        .rdy(cpu_rdy), .irq_n, .nmi_n,
        .sync(cpu_sync), .halted,
        .dbg_pc, .dbg_a, .dbg_x, .dbg_y, .dbg_s, .dbg_p,
        .st_addr(st_a[3:2]), .st_rdata(cpu_st_rdata), .st_we(st_we_cpu), .st_wdata);

    // ---- DMA: the DMC's and OAM's ----
    // As the 2A03 runs them and MesenCE models it. A request (the DMC's, or a
    // $4014 write) halts the CPU on its next read cycle. Then, until both are
    // done, each cycle is one of these. On an even cycle (counted from reset),
    // the DMC's read once it has had its halt and dummy cycles, or else OAM
    // DMA's read. On an odd cycle, OAM DMA's write to $2004 if it has a byte.
    // OAM DMA's cycles count as the DMC's halt and dummy cycles. The halt
    // cycle and every cycle that moves nothing repeat the CPU's read on the bus.
    //
    // The APU's DMC requests and cancels come from its tick for the next CPU
    // cycle, so they wait in ev_start and ev_stop for that cycle's end. There
    // they apply after the cycle's own step and before its access, as MesenCE
    // applies them at the cycle's start.
    //
    // Not modelled: MesenCE restarts OAM DMA's count when a DMC request comes
    // during a DMC read (only with its sample-duplication glitch, off by
    // default), and its DMA reads of $4000-$401F while the CPU's address is
    // there.
    typedef enum logic [2:0] {D_NONE, D_HALT, D_DUMMY, D_DMC, D_GET, D_PUT} dcyc_t;

    logic        need_halt, need_dummy, dmc_run, dmc_abort, spr_on, in_dma;
    logic        ev_start, ev_stop;
    logic [7:0]  spr_page, spr_data;
    logic [8:0]  spr_cnt;        // OAM DMA's reads and writes so far
    dcyc_t       dkind, dkind_q, dk;
    logic [15:0] bus_addr, apu_dma_addr;
    logic        bus_we, bus_sync, dma_cycle, apu_dma_req, apu_dma_cancel;
    logic [7:0]  bus_wdata;

    // A cycle's kind comes from the DMA state at its start, and holds: the
    // CPU's own address doesn't change while it's stalled.
    always_comb begin
        dkind = D_NONE;
        if (!in_dma) begin
            if (need_halt && !cpu_we)
                dkind = D_HALT;
        end else if (cycles[0] == 1'b0)
            dkind = dmc_run && !need_halt && !need_dummy ? D_DMC : spr_on ? D_GET : D_DUMMY;
        else
            dkind = spr_on && spr_cnt[0] ? D_PUT : D_DUMMY;
    end

    assign dk        = cs == C_RUN || cs == C_END ? dkind_q : dkind;
    assign dma_cycle = dk != D_NONE;
    assign cpu_rdy   = !dma_cycle;
    assign bus_addr  = dk == D_DMC ? apu_dma_addr : dk == D_GET ? {spr_page, spr_cnt[8:1]} :
                       dk == D_PUT ? 16'h2004 : cpu_addr;
    assign bus_we    = dk == D_PUT || (!dma_cycle && cpu_we);
    assign bus_wdata = dk == D_PUT ? spr_data : cpu_dout;
    assign bus_sync  = !dma_cycle && cpu_sync;

    // The DMA state at this cycle's end.
    logic n_halt, n_dummy, n_run, n_abort, n_spr_on, n_in_dma;
    always_comb begin
        n_halt   = need_halt;
        n_dummy  = need_dummy;
        n_run    = dmc_run;
        n_abort  = dmc_abort;
        n_spr_on = spr_on;
        // The cycle's own step, before the tick.
        if (dkind_q == D_HALT)
            n_halt = 1'b0;
        else if (dkind_q != D_NONE) begin
            if (dmc_abort) begin
                n_run   = 1'b0;
                n_abort = 1'b0;
                n_dummy = 1'b0;
                n_halt  = 1'b0;
            end else if (need_halt)
                n_halt = 1'b0;
            else if (need_dummy)
                n_dummy = 1'b0;
        end
        // The tick: a cancel stops a request whose halt hasn't come, and
        // aborts one whose has; then a request.
        if (ev_stop && n_run) begin
            if (n_halt) begin
                n_run   = 1'b0;
                n_dummy = 1'b0;
                n_halt  = 1'b0;
            end else
                n_abort = 1'b1;
        end
        if (ev_start) begin
            n_run   = 1'b1;
            n_dummy = 1'b1;
            n_halt  = 1'b1;
        end
        // The access.
        if (dkind_q == D_NONE && bus_we && bus_addr == 16'h4014) begin
            n_spr_on = 1'b1;
            n_halt   = 1'b1;
        end
        if (dkind_q == D_PUT && spr_cnt == 9'h1FF)
            n_spr_on = 1'b0;
        // After the access.
        n_in_dma = in_dma;
        case (dkind_q)
            D_HALT: begin
                if (n_abort) begin
                    n_run   = 1'b0;
                    n_abort = 1'b0;
                    if (!spr_on)
                        n_dummy = 1'b0;
                end
                n_in_dma = n_run || n_spr_on;
            end
            D_DMC: begin
                n_run    = 1'b0;
                n_abort  = 1'b0;
                // A request in this cycle's tick halts the CPU again at once.
                n_in_dma = !n_halt && n_spr_on;
            end
            D_NONE: ;
            default: n_in_dma = n_run || n_spr_on;
        endcase
    end

    always_ff @(posedge clk) begin
        if (cyc_start)
            dkind_q <= dkind;
        if (ce) begin
            need_halt  <= n_halt;
            need_dummy <= n_dummy;
            dmc_run    <= n_run;
            dmc_abort  <= n_abort;
            spr_on     <= n_spr_on;
            in_dma     <= n_in_dma;
            ev_start   <= 1'b0;
            ev_stop    <= 1'b0;
            case (dkind_q)
                D_GET: begin
                    spr_data <= cpu_din;
                    spr_cnt  <= spr_cnt + 9'd1;
                end
                D_PUT:
                    spr_cnt <= spr_cnt + 9'd1;
                default: ;
            endcase
            if (dkind_q == D_NONE && bus_we && bus_addr == 16'h4014) begin
                spr_page <= bus_wdata;
                spr_cnt  <= '0;
            end
        end
        // The APU's pulses come the clock after a ce.
        if (apu_dma_req)
            ev_start <= 1'b1;
        if (apu_dma_cancel)
            ev_stop <= 1'b1;
        if (st_we_sys && st_sys_w == 4'd3)
            {spr_page, spr_cnt[7:0], spr_data} <= st_wdata[31:8];
        if (st_we_sys && st_sys_w == 4'd4)
            {spr_cnt[8], ev_stop, ev_start, in_dma, need_dummy, dmc_abort} <= st_wdata[14:9];
        if (st_we_sys && st_sys_w == 4'd4)
            {dmc_run, spr_on, need_halt} <= st_wdata[2:0];
        if (boot) begin
            need_halt  <= 1'b0;
            need_dummy <= 1'b0;
            dmc_run    <= 1'b0;
            dmc_abort  <= 1'b0;
            spr_on     <= 1'b0;
            in_dma     <= 1'b0;
            ev_start   <= 1'b0;
            ev_stop    <= 1'b0;
            dkind_q    <= D_NONE;
        end
    end

    // CPU-bus decode.
    wire c_ram  = bus_addr[15:13] == 3'b000;  // $0000-$1FFF, 2 KB mirrored
    wire c_ppu  = bus_addr[15:13] == 3'b001;  // $2000-$3FFF, 8 registers mirrored
    wire c_apu  = bus_addr[15:5] == 11'h200;  // $4000-$401F
    wire c_4015 = bus_addr == 16'h4015;
    wire c_pad1 = bus_addr == 16'h4016;
    wire c_pad2 = bus_addr == 16'h4017;  // reads; a write there is the APU's
    wire c_wram = bus_addr[15:13] == 3'b011;  // $6000-$7FFF
    wire c_prg  = bus_addr[15];               // $8000-$FFFF
    wire c_vec  = DEBUG && vec_en && bus_addr[15:1] == 15'h7FFE;

    // The access again, registered, for the PPU's and the APU's register
    // ports: they take it on reg_ce and ce, clocks into the cycle, and the bus
    // holds from the cycle's first clock to its end (the CPU's outputs change
    // only on ce, and DMA's choice is dkind_q from C_RUN). Reads start on the
    // first clock, from the bus itself. The DMC's byte is the read data a
    // clock before ce, where the CPU's registered read takes it too.
    logic [4:0] w_addr;
    logic [7:0] w_wdata, dma_din;
    logic       w_we, w_ppu, w_apu, w_4015;

    always_ff @(posedge clk) begin
        w_addr  <= bus_addr[4:0];
        w_wdata <= bus_wdata;
        w_we    <= bus_we;
        w_ppu   <= c_ppu;
        w_apu   <= c_apu;
        w_4015  <= c_4015;
        dma_din <= cpu_din;
    end

    // ---- The cartridge's mapper ----
    logic [22:0] cart_prg_a;
    logic [17:0] cart_chr_a, cart_chr_n;  // vaddr's and vaddr_next's
    logic [13:0] vaddr_next;
    logic        vread_next;
    logic [1:0]  cart_mirror;
    logic        cart_wram_rd, cart_wram_wr;
    logic [12:0] cart_wram_a;
    logic [31:0] cart_st_rdata;
    logic [13:0] vaddr;

    nes_cart #(.SAVE_STATE(SAVE_STATE)) u_cart (
        .clk, .rst(sys_rst),
        .mapper, .mmc6(cart_mmc6), .hdr_vertical(mirror_v), .chr_ram, .prg_512k(prg_mask[19:18] == 2'b01),
        .wr_ce(reg_ce), .ce, .addr(bus_addr), .we(bus_we), .wdata(bus_wdata),
        .prg_addr(cart_prg_a), .wram_rd(cart_wram_rd), .wram_wr(cart_wram_wr), .wram_addr(cart_wram_a), .irq_n(cart_irq_n),
        .va({vaddr_next[12:0], vaddr[12:0]}), .va13({vaddr_next[13], vaddr[13]}), .a12(vaddr[12]), .a12_ce(ppu_ce_q),
        .chr_addr({cart_chr_n, cart_chr_a}), .mirror(cart_mirror),
        .st_addr(st_a[4:2]), .st_rdata(cart_st_rdata), .st_we(st_we_cart), .st_wdata);

    assign irq_n = apu_irq_n && cart_irq_n;
    wire wram_rd = wram_on && cart_wram_rd;  // PRG RAM answers; otherwise $6000-$7FFF is open bus

    // ---- PPU ----
    logic        vwe;
    logic [7:0]  vwdata, vrdata, ppu_rdata;
    logic [31:0] ppu_st_rdata;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [8:0]  ppu_line, ppu_dot;
    /* verilator lint_on UNUSEDSIGNAL */

    ppu_2c02 #(.SAVE_STATE(SAVE_STATE)) u_ppu (
        .clk, .rst(sys_rst), .soft_rst(sreset), .ce(ppu_ce),
        .reg_ce(reg_ce && w_ppu), .reg_we(w_we), .reg_addr(w_addr[2:0]), .reg_wdata(w_wdata),
        .reg_rdata(ppu_rdata), .nmi_n,
        .vaddr, .vaddr_next, .vread_next, .vwe, .vwdata, .vrdata,
        .pix_valid, .pix, .pix_x, .pix_y, .frame_end,
        .dbg_line(ppu_line), .dbg_dot(ppu_dot),
        .st_addr(st_a[8:2]), .st_rdata(ppu_st_rdata), .st_we(st_we_ppu), .st_wdata);

    // ---- APU ----
    // Its access inputs are the cycle's from its second clock (registered,
    // above); it acts on them at the cycle's end, and irq_n follows them for
    // the CPU's sample there.
    //
    // MesenCE runs 8 CPU cycles from reset to the first opcode fetch, where
    // this CPU runs 7, and LEAD_DOTS lines the fetches up: so MesenCE's cycle
    // count is ours + 1. Its parity is the APU's `odd`, and the APU gets one
    // more tick, with no access, two clocks after reset (after its own first
    // cycle's tick, before the CPU's first cycle), for the cycle this CPU
    // doesn't run.
    logic [7:0]  apu_status;
    logic [31:0] apu_st_rdata;
    logic [3:0]  a_pulse1, a_pulse2, a_triangle, a_noise;
    logic [6:0]  a_dmc;
    logic [1:0]  apu_pre;
    wire         apu_extra = apu_pre == 2'd1;

    always_ff @(posedge clk)
        if (boot)
            apu_pre <= 2'd2;
        else if (apu_pre != '0)
            apu_pre <= apu_pre - 2'd1;

    apu_2a03 #(.SAVE_STATE(SAVE_STATE)) u_apu (
        .clk, .rst(sys_rst), .soft_rst(sreset), .ce(ce || apu_extra), .odd(!cycles[0]),
        .wr(w_we && w_apu && !apu_extra), .rd_status(!w_we && w_4015 && !apu_extra),
        .addr(w_addr), .wdata(w_wdata),
        .status(apu_status), .irq_n(apu_irq_n),
        .dma_req(apu_dma_req), .dma_cancel(apu_dma_cancel), .dma_addr(apu_dma_addr),
        .dma_done(dkind_q == D_DMC && !apu_extra), .dma_data(dma_din),
        .pulse1(a_pulse1), .pulse2(a_pulse2), .triangle(a_triangle), .noise(a_noise), .dmc(a_dmc),
        .st_addr(st_a[6:2]), .st_rdata(apu_st_rdata), .st_we(st_we_apu), .st_wdata);

    // ---- CHR and nametables, shared with the shell ----
    // The PPU has the port on each dot_slot and v_hold clock, reading on both
    // so the data holds, and writing on dot_slot; the shell has the others.
    logic [7:0]  ciram[2048];
    logic [7:0]  chr_q, ciram_q, sh_v_data;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [13:0] va;  // bit 12 only addresses CHR, which takes chr_a
    /* verilator lint_on UNUSEDSIGNAL */
    logic        va_we, va_ci_q;
    logic [7:0]  va_wdata;
    logic        sh_v_issue, sh_v_wait, sh_v_ack;

    assign sh_v_issue = !dot_slot && !v_hold && s_new && (sel_vram || sel_chr) && !sh_v_wait && !sh_v_ack;

    logic              va_raw;  // the shell's view of the nametable RAM as it is, unmirrored
    logic [CHR_AW-1:0] chr_a;
    /* verilator lint_off UNUSEDSIGNAL */  // the bits beyond CHR_AW
    wire  [17:0]       cart_chr_m = cart_chr_a & chr_mask;
    wire  [31:0]       sh_chr_a   = sel_chr ? s_addr : {19'b0, s_addr[12:0]};
    /* verilator lint_on UNUSEDSIGNAL */

    // The nametable RAM's A10, by the mapper's mirroring.
    function automatic logic ci_a10(input logic [1:0] m, input logic [1:0] a11_10);
        case (m)
            2'd0:    ci_a10 = 1'b0;
            2'd1:    ci_a10 = 1'b1;
            2'd2:    ci_a10 = a11_10[0];
            default: ci_a10 = a11_10[1];
        endcase
    endfunction

    // The PPU's address through the mapper, as its banks stand at the dot's
    // start: taken the clock after the dot's ppu_ce, before a mapper write in
    // that clock (wr_ce) takes effect, as MesenCE's PPU fetches before the
    // CPU's write in that dot. While the system is stopped it follows the
    // banks, so a loaded state's banks apply.
    logic              ci10_l;
    logic [17:0]       chr_l;
    logic              paused;

    always_ff @(posedge clk) begin
        ppu_ce_q <= ppu_ce;
        if (ppu_ce_q || paused) begin
            chr_l  <= cart_chr_m;
            ci10_l <= ci_a10(cart_mirror, vaddr[11:10]);
        end
        if (boot)
            ppu_ce_q <= 1'b0;
    end

    logic ci_10;
    always_comb
        if (dot_slot || v_hold) begin
            va       = vaddr;
            va_raw   = 1'b0;
            chr_a    = chr_l[CHR_AW-1:0];
            ci_10    = ci10_l;
            va_we    = dot_slot && vwe && (vaddr[13] || chr_ram);
            va_wdata = vwdata;
        end else begin
            va       = sel_chr ? 14'b0 : s_addr[13:0];
            va_raw   = !sel_chr && s_addr[14];
            chr_a    = sh_chr_a[CHR_AW-1:0];
            ci_10    = ci_a10(cart_mirror, va[11:10]);
            va_we    = sh_v_issue && s_we;
            va_wdata = s_wdata;
        end

    wire        va_ci = va[13] || va_raw;
    wire [10:0] ci_a  = va_raw ? va[10:0] : {ci_10, va[9:0]};

    always_ff @(posedge clk) begin
        if (va_we && va_ci)
            ciram[ci_a] <= va_wdata;
        ciram_q <= ciram[ci_a];
        va_ci_q <= va_ci;
    end

    // CHR, in banks if CHR_BANK_AW asks for them.
    localparam int CHR_NB = 2 ** (CHR_AW - CHR_BANK_AW);

    if (CHR_NB == 1) begin : g_chr1
        logic [7:0] chr[2**CHR_AW];

        always_ff @(posedge clk) begin
            if (va_we && !va_ci)
                chr[chr_a] <= va_wdata;
            chr_q <= chr[chr_a];
        end
    end else begin : g_chrn
        logic [7:0]                   bq[CHR_NB];
        logic [CHR_AW-CHR_BANK_AW-1:0] bsel;

        for (genvar b = 0; b < CHR_NB; b++) begin : g_bank
            logic [7:0] chr[2**CHR_BANK_AW];

            always_ff @(posedge clk) begin
                if (va_we && !va_ci && chr_a[CHR_AW-1:CHR_BANK_AW] == (CHR_AW - CHR_BANK_AW)'(b))
                    chr[chr_a[CHR_BANK_AW-1:0]] <= va_wdata;
                bq[b] <= chr[chr_a[CHR_BANK_AW-1:0]];
            end
        end

        always_ff @(posedge clk)
            bsel <= chr_a[CHR_AW-1:CHR_BANK_AW];

        assign chr_q = bq[bsel];
    end

    // ---- CHR ROM from the board's memory ----
    // CHR ROM is in the board's memory from 0x400000, each 16-byte tile with
    // its two planes interleaved, so one 32-bit word holds two rows of a
    // tile, both planes: CHR byte a is at 0x400000 + {a[17:4], a[2:0], a[3]}.
    // Two words are cached. In the clock after the PPU's next address is
    // final (vaddr_next: the second clock after a dot's ppu_ce, or the third
    // if the CPU accessed the PPU or wrote the mapper in that dot), it goes
    // through the mapper (whose banks hold until the next dot's start, when
    // chr_l takes them) and, if it's CHR the PPU will use (vread_next: a
    // pattern fetch or $2007 read, at most one word in 8 dots while it
    // renders) and not cached, its word is read
    // into the entry the current dot doesn't use, as soon as no other CHR
    // read is out. A dot's read comes from the cache, and one that isn't
    // there sets `late` (and is fetched, for the dots after). The other users of the
    // memory start nothing just before a CHR read may come (see mem_quiet),
    // so a CHR read waits for one access at most.
    // After reset or a state load (chr_cold), the current address is fetched
    // before the system runs on.
    function automatic logic [20:0] chr_word(input logic [15:0] tile_rows);  // {a[17:4], a[2:1]}
        chr_word = {1'b1, 4'b0, tile_rows};
    endfunction

    logic        ppu_ce_qq, ppu_ce_q3, pf_late_reg, pf_armed, cw_pend, cw_hit_q, cw_ext_q, vread_l;
    logic [1:0]  cw_valid;
    logic [20:0] cw_tag[2];
    logic [31:0] cw_data[2];
    logic [20:0] cw_addr;
    logic [7:0]  cw_q;
    wire         chr_x   = CHR_EXT && chr_ext;
    /* verilator lint_off UNUSEDSIGNAL */
    wire  [17:0] pf_chr  = cart_chr_n & chr_mask;  // its row's low bit and plane don't pick the word
    /* verilator lint_on UNUSEDSIGNAL */
    wire  [20:0] pf_word = chr_word({pf_chr[17:4], pf_chr[2:1]});
    wire  [20:0] cur_word = chr_word({chr_l[17:4], chr_l[2:1]});
    wire         pf_at   = pf_late_reg ? ppu_ce_q3 : ppu_ce_qq;
    wire         cur_e   = cw_valid[1] && cw_tag[1] == cur_word;  // the entry the current dot uses
    wire         pf_hit  = (cw_valid[0] && cw_tag[0] == pf_word) || (cw_valid[1] && cw_tag[1] == pf_word);
    wire         cur_hit = (cw_valid[0] && cw_tag[0] == cur_word) || cur_e;
    wire  [1:0]  cur_ln  = {chr_l[0], chr_l[3]};
    // The current dot's word is missing (late, or cold): chr_l has it from
    // the clock after ppu_ce. Only the reads the PPU uses (vread_next) count;
    // after a load, whatever vaddr is.
    wire         cur_need = !vaddr[13] && (vread_l || chr_cold);
    wire         cur_miss = cur_need && !cur_hit && !ppu_ce && !ppu_ce_q;
    logic        cw_ack;

    always_ff @(posedge clk) begin
        ppu_ce_qq <= ppu_ce_q;
        ppu_ce_q3 <= ppu_ce_qq;
        if (ppu_ce_q)
            pf_late_reg <= reg_ce && (c_ppu || (bus_we && c_prg));
        // A prefetch waits while another read is out; the next dot's start
        // ends its chance.
        if (pf_at)
            pf_armed <= 1'b1;
        if (ppu_ce)
            pf_armed <= 1'b0;
        if (chr_x && !cw_pend && !ctrl_reset) begin
            if (cur_miss) begin
                cw_pend <= 1'b1;
                cw_addr <= cur_word;
            end else if ((pf_at || pf_armed) && !vaddr_next[13] && vread_next && !pf_hit) begin
                cw_pend  <= 1'b1;
                cw_addr  <= pf_word;
                pf_armed <= 1'b0;
            end
            if (chr_cold && !cur_miss && !ppu_ce && !ppu_ce_q)
                chr_cold <= 1'b0;
        end
        if (cw_ack) begin
            cw_pend           <= 1'b0;
            cw_valid[!cur_e]  <= 1'b1;
            cw_tag[!cur_e]    <= cw_addr;
            cw_data[!cur_e]   <= mem_rdata_w;
        end
        // The current dot's byte, read with the block RAM's.
        cw_hit_q <= cur_hit;
        cw_q     <= cur_e ? cw_data[1][8*cur_ln +: 8] : cw_data[0][8*cur_ln +: 8];
        cw_ext_q <= chr_x && !va_ci && (dot_slot || v_hold);
        if (ppu_ce)
            vread_l <= vread_next;
        if (!chr_x || sys_rst || st_we_cpu || st_we_ppu || st_we_sys || st_we_cart) begin
            chr_cold <= chr_x;
            cw_valid <= '0;
        end
        if (sys_rst) begin
            ppu_ce_qq <= 1'b0;
            ppu_ce_q3 <= 1'b0;
            pf_armed  <= 1'b0;
            vread_l   <= 1'b0;
        end
        if (rst || !chr_x)
            cw_pend <= 1'b0;
    end

    // An access the memory starts in the clock after ppu_ce is done in time
    // for a CHR read that comes after it to land before the next dot reads
    // it; one started later isn't. So the other users start nothing in the
    // two clocks after that (three, when the CHR read waits for a register
    // access), and a refresh waits while a CHR read is out.
    wire mem_quiet = chr_x && (ppu_ce_q || ppu_ce_qq || (ppu_ce_q3 && pf_late_reg));
    assign mem_ref_hold = cw_pend;

    assign vrdata = va_ci_q ? ciram_q : cw_ext_q ? cw_q : chr_q;

    always_ff @(posedge clk) begin
        sh_v_ack <= 1'b0;
        if (sh_v_issue)
            sh_v_wait <= 1'b1;
        // The shell's read is in chr_q/ciram_q for one clock only: hold it.
        if (sh_v_wait) begin
            sh_v_wait <= 1'b0;
            sh_v_ack  <= 1'b1;
            sh_v_data <= vrdata;
        end
        if (rst) begin
            sh_v_wait <= 1'b0;
            sh_v_ack  <= 1'b0;
        end
    end

    // ---- The board's memory: the CPU's PRG reads first, then the shell ----
    logic        cpu_sd_pend;   // this cycle's PRG read is waiting for memory
    logic [7:0]  cpu_sd_data;
    logic        sh_sd_ack;     // the shell's access is done: acknowledge it a clock later
    logic [7:0]  sd_rdata_q;    // with its read data, held
    logic [22:0] prg_a;
    logic [2:0]  a_ack;
    logic [7:0]  a_rdata;

    // Clients: CHR's reads (CHR_EXT), the CPU's and the shell's.
    mem_arbiter #(.N(3), .AW(23)) u_arb (
        .clk, .rst,
        .c_req({s_new && sel_sdram && !mem_quiet, cpu_sd_pend && !mem_quiet, cw_pend}), .c_we({s_we, 2'b0}),
        .c_addr({s_addr[22:0], prg_a & prg_mask, cw_addr, 2'b00}), .c_wdata({s_wdata, 16'h0000}),
        .c_ack(a_ack), .c_rdata(a_rdata),
        .m_req(mem_req), .m_we(mem_we), .m_addr(mem_addr), .m_wdata(mem_wdata),
        .m_ack(mem_ack), .m_rdata(mem_rdata));

    assign cw_ack = a_ack[0];

    // A CPU cycle's third dot waits for its PRG read; a dot reading CHR from
    // the board's memory waits for its word.
    assign cpu_wait = cs == C_RUN && dn == 2'd2 && cpu_sd_pend;
    assign chr_wait = chr_x && cur_need && !cur_hit;

    always_ff @(posedge clk) begin
        sh_sd_ack <= a_ack[2];
        if (a_ack[2])
            sd_rdata_q <= a_rdata;
        if (cyc_start && !bus_we && c_prg && !c_vec) begin
            cpu_sd_pend <= 1'b1;
            prg_a       <= cart_prg_a;
        end
        if (a_ack[1]) begin
            cpu_sd_data <= a_rdata;
            cpu_sd_pend <= 1'b0;
        end
        if (rst) begin
            sh_sd_ack   <= 1'b0;
            cpu_sd_pend <= 1'b0;
        end
    end

    // ---- RAM and PRG RAM, shared with the shell ----
    // The CPU uses the port on its cycle's first clock (read) and last (write);
    // the shell gets the other clocks.
    logic [7:0] ram[2048];
    logic [7:0] wram[8192];
    logic [7:0] ram_q, wram_q, cpu_mem_data;
    logic [12:0] m_addr;
    logic       m_ram, m_wram, m_we;
    logic [7:0] m_wdata;
    logic       cpu_slot, cpu_rd_q, sh_m_issue, sh_m_wait, sh_m_ack, sh_m_wram, sh_m_mapped;
    logic [7:0] sh_m_data;

    assign cpu_slot   = cyc_start || ce;
    assign sh_m_issue = !cpu_slot && s_new && sel_mem && !sh_m_wait && !sh_m_ack;

    always_comb begin
        m_we    = 1'b0;
        m_wdata = bus_wdata;
        if (cpu_slot) begin
            m_addr = c_wram ? cart_wram_a : bus_addr[12:0];
            m_ram  = c_ram;
            m_wram = c_wram && cart_wram_wr && wram_on;
            m_we   = ce && bus_we;
        end else begin
            m_addr  = s_addr[12:0];
            m_ram   = s_addr[15:13] == 3'b000;
            m_wram  = s_addr[15:13] == 3'b011;
            m_we    = sh_m_issue && s_we;
            m_wdata = s_wdata;
        end
    end

    always_ff @(posedge clk) begin
        if (m_we && m_ram)
            ram[m_addr[10:0]] <= m_wdata;
        if (m_we && m_wram)
            wram[m_addr] <= m_wdata;
        ram_q  <= ram[m_addr[10:0]];
        wram_q <= wram[m_addr];
    end

    always_ff @(posedge clk) begin
        sh_m_ack <= 1'b0;
        // The CPU read issued on the first clock is in ram_q/wram_q on the second.
        cpu_rd_q <= cyc_start;
        if (cpu_rd_q)
            cpu_mem_data <= c_wram ? wram_q : ram_q;
        if (sh_m_issue) begin
            sh_m_wait   <= 1'b1;
            sh_m_wram   <= m_wram;
            sh_m_mapped <= m_ram || m_wram;
        end
        // The shell's read is in ram_q/wram_q for one clock only: hold it.
        if (sh_m_wait) begin
            sh_m_wait <= 1'b0;
            sh_m_ack  <= 1'b1;
            sh_m_data <= !sh_m_mapped ? 8'h00 : sh_m_wram ? wram_q : ram_q;
        end
        if (rst) begin
            sh_m_wait <= 1'b0;
            sh_m_ack  <= 1'b0;
        end
    end

    // ---- Controllers and the input player ----
    // Two standard controllers, as MesenCE models them: while $4016's bit 0
    // (the strobe) is set, they keep loading their buttons; each read of
    // $4016 or $4017 then gives the next button in bit 0 (A, B, Select, Start,
    // Up, Down, Left, Right) and 1s after the eighth. Every read cycle counts,
    // a DMA's repeated read included, as on the console.
    //
    // The buttons change only at a frame's end (line 240), so a run's input
    // is the same on any board and in the sim. With the player on, they come
    // from the input script, entries {frame[15:0], pad 2, pad 1} in frame
    // order: at each frame's end, the next entry applies if the new frame
    // count has reached its frame (one entry a frame at most). Otherwise
    // they're registers 64 and 65, for live input. The script is
    // configuration, like the ROM: it isn't part of a save state.
    logic        strobe, in_on;
    logic [7:0]  sr1, sr2, live1, live2;
    logic [15:0] pads;           // {pad 2, pad 1}, as the console sees them
    logic [8:0]  in_idx, in_idx_n;
    logic [9:0]  in_len;
    logic [31:0] script[512];
    logic [31:0] ent;
    logic [23:0] in_stage;
    logic        in_ack;
    wire         pad_bit = c_pad1 ? (strobe ? pads[0] : sr1[0]) : (strobe ? pads[8] : sr2[0]);
    wire         in_we = DEBUG && s_new && sel_input && s_we && !in_ack && s_addr[1:0] == 2'd3;

    // The script's block RAM takes its read address on the falling edge: on
    // the GW2AR-18 a block RAM's address needs more hold than a short path
    // from a register gives.
    always_ff @(negedge clk)
        in_idx_n <= in_idx;

    always_ff @(posedge clk) begin
        if (in_we)
            script[s_addr[10:2]] <= {s_wdata, in_stage};
        ent <= script[in_idx_n];
    end

    always_ff @(posedge clk) begin
        in_ack <= s_new && sel_input && !in_ack && !rst;
        if (s_new && sel_input && s_we && !in_ack)
            case (s_addr[1:0])
                2'd0: in_stage[7:0]   <= s_wdata;
                2'd1: in_stage[15:8]  <= s_wdata;
                2'd2: in_stage[23:16] <= s_wdata;
                default: ;
            endcase
        if (ce) begin
            if (bus_we && c_pad1)
                strobe <= bus_wdata[0];
            if (bus_we ? c_pad1 && bus_wdata[0] : strobe) begin
                sr1 <= pads[7:0];
                sr2 <= pads[15:8];
            end else if (!bus_we && (dk == D_NONE || dk == D_HALT)) begin
                // A DMA's halt cycle reads the CPU's address too, but its
                // dummy cycles after don't clock the pads: on an NES (not a
                // Famicom) /OE stays low through them, so the pad sees one read.
                if (c_pad1)
                    sr1 <= {1'b1, sr1[7:1]};
                if (c_pad2)
                    sr2 <= {1'b1, sr2[7:1]};
            end
        end
        if (frame_end) begin
            if (!in_on)
                pads <= {live2, live1};
            else if (10'(in_idx) < in_len && {16'b0, ent[31:16]} <= frames + 1'b1) begin
                pads   <= ent[15:0];
                in_idx <= in_idx + 1'b1;
            end
        end
        if (st_we_sys && st_sys_w == 4'd12)
            {pads, sr2, sr1} <= st_wdata;
        if (st_we_sys && st_sys_w == 4'd13)
            {in_idx, strobe} <= st_wdata[9:0];
        if (sys_rst) begin
            strobe <= 1'b0;
            sr1    <= '0;
            sr2    <= '0;
            pads   <= '0;
            in_idx <= '0;
        end
    end

    // ---- CPU data in, open bus and the trace CRC ----
    logic [7:0] open_bus;

    always_comb
        if (c_vec)
            cpu_din = bus_addr[0] ? vec[15:8] : vec[7:0];
        else if (c_prg)
            cpu_din = cpu_sd_data;
        else if (c_ram || (c_wram && wram_rd))
            cpu_din = cpu_mem_data;
        else if (c_ppu)
            cpu_din = ppu_rdata;
        else if (c_4015)
            cpu_din = apu_status | (open_bus & 8'h20);  // bit 5 is open bus
        else if (c_pad1 || c_pad2)
            cpu_din = {open_bus[7:5], 4'b0, pad_bit};
        else
            cpu_din = open_bus;  // the other APU registers, $4018-$5FFF

    // Each CPU cycle goes into the trace CRC as 4 bytes: address low, address
    // high, data (read or written), flags (bit 0 write, bit 1 opcode fetch).
    logic [31:0] tr;
    logic [2:0]  tr_n;

    if (DEBUG) begin : g_trace_crc
        crc32 u_trace (.clk, .rst(sys_rst), .en(tr_n != '0), .data(tr[7:0]), .crc(trace_crc),
                       .st_we(st_we_sys && st_sys_w == 4'd2), .st_wdata);
    end else begin : g_no_trace_crc
        assign trace_crc = '0;
    end

    // The same 4 bytes go into the trace buffer, the last 2^TRACE_AW cycles:
    // cycle n at ring index n mod 2^TRACE_AW (a state loaded sets the count).
    logic [31:0]       tb_count, tb_rdata;
    logic [TRACE_AW:0] tb_filled;

    if (DEBUG) begin : g_tbuf
        trace_buffer #(.W(32), .AW(TRACE_AW)) u_tbuf (
            .clk, .rst(sys_rst), .en(ce), .data({6'b0, bus_sync, bus_we, bus_we ? bus_wdata : cpu_din, bus_addr}),
            .set((st_we_sys && st_sys_w == 4'd0) || sreset), .set_count(sreset ? '0 : st_wdata), .count(tb_count),
            .filled(tb_filled), .raddr(s_addr[TRACE_AW+1:2]), .rdata(tb_rdata));
    end else begin : g_no_tbuf
        assign tb_count  = '0;
        assign tb_filled = '0;
        assign tb_rdata  = '0;
    end

    // The audio CRC: each CPU cycle's channel levels as 3 bytes, {pulse 2,
    // pulse 1}, {noise, triangle}, DMC.
    logic [31:0] audio_crc;
    logic [23:0] au;
    logic [1:0]  au_n;

    if (DEBUG) begin : g_audio_crc
        crc32 u_audio (.clk, .rst(sys_rst), .en(au_n != '0), .data(au[7:0]), .crc(audio_crc),
                       .st_we(st_we_sys && st_sys_w == 4'd5), .st_wdata);
    end else begin : g_no_audio_crc
        assign audio_crc = '0;
    end

    always_ff @(posedge clk) begin
        if (au_n != '0) begin
            au   <= au >> 8;
            au_n <= au_n - 1'b1;
        end
        if (ce) begin
            au   <= {1'b0, a_dmc, a_noise, a_triangle, a_pulse2, a_pulse1};
            au_n <= 2'd3;
        end
        if (sys_rst)
            au_n <= '0;
    end

    // ---- Sound: the mix, at 48 kHz ----
    // The mixer's sum has the levels from the second clock after the ce
    // that changed them (`apu_mixer`), so the resampler takes it on the
    // third. The PCM CRC covers every sample since reset, 2 bytes each, low
    // first; pcm_n counts them.
    logic [15:0] mix;
    logic        ce_q, ce_qq, ce_q3, pcm_v, rs_busy;
    logic [31:0] rs_st_rdata, pcm_crc, pcm_n;
    logic [15:0] pcm_b;
    logic [1:0]  pcm_bn;

    apu_mixer u_mix (.clk, .pulse1(a_pulse1), .pulse2(a_pulse2), .triangle(a_triangle), .noise(a_noise),
                     .dmc(a_dmc), .out(mix));

    resampler #(.SAVE_STATE(SAVE_STATE)) u_rs (.clk, .rst(sys_rst), .ce(ce_q3), .in(mix), .valid(pcm_v), .busy(rs_busy),
                    .out(a_pcm),
                    .st_addr(2'(st_sys_w - 4'd6)), .st_rdata(rs_st_rdata),
                    .st_we(st_we_sys && st_sys_w >= 4'd6 && st_sys_w <= 4'd9), .st_wdata);

    if (DEBUG) begin : g_pcm_crc
        crc32 u_pcm (.clk, .rst(sys_rst), .en(pcm_bn != '0), .data(pcm_b[7:0]), .crc(pcm_crc),
                     .st_we(st_we_sys && st_sys_w == 4'd10), .st_wdata);
    end else begin : g_no_pcm_crc
        assign pcm_crc = '0;
    end

    assign a_valid = pcm_v;

    always_ff @(posedge clk) begin
        ce_q  <= ce;
        ce_qq <= ce_q;
        ce_q3 <= ce_qq;
        if (pcm_bn != '0) begin
            pcm_b  <= pcm_b >> 8;
            pcm_bn <= pcm_bn - 1'b1;
        end
        if (pcm_v) begin
            pcm_b  <= a_pcm;
            pcm_bn <= 2'd2;
            pcm_n  <= pcm_n + 1'b1;
        end
        if (st_we_sys && st_sys_w == 4'd11)
            pcm_n <= st_wdata;
        if (sys_rst) begin
            ce_q   <= 1'b0;
            ce_qq  <= 1'b0;
            ce_q3  <= 1'b0;
            pcm_bn <= '0;
            pcm_n  <= '0;
        end
    end

    always_ff @(posedge clk) begin
        if (tr_n != '0) begin
            tr   <= tr >> 8;
            tr_n <= tr_n - 1'b1;
        end
        if (ce) begin
            // $4015 is read inside the 2A03: it leaves the data bus alone.
            if (bus_we || !c_4015)
                open_bus <= bus_we ? bus_wdata : cpu_din;
            tr       <= {6'b0, bus_sync, bus_we, bus_we ? bus_wdata : cpu_din, bus_addr};
            tr_n     <= 3'd4;
            cycles   <= cycles + 1'b1;
            if (cpu_sd_pend)
                late <= 1'b1;
        end
        if (ppu_ce && cw_ext_q && vread_l && !cw_hit_q)
            late <= 1'b1;  // a CHR read the cache didn't have
        if (frame_end) begin
            frames <= frames + 1'b1;
            for (int i = 0; i < 2; i++)
                if (reset_at[i] != '0 && frames + 1'b1 == reset_at[i])
                    sreset_pend <= 1'b1;
        end
        if (sreset)
            sreset_pend <= 1'b0;
        if ((cpu_wait && (cs == C_RUN || cs == C_END || go)) || dot_held)
            mem_waits <= mem_waits + 1'b1;
        if (st_we_sys)
            case (st_sys_w)
                4'd0: cycles   <= st_wdata;
                4'd1: frames   <= st_wdata;
                4'd3: open_bus <= st_wdata[7:0];
                4'd4: late     <= st_wdata[3];
                default: ;
            endcase
        if (sreset)
            cycles   <= '0;
        if (!DEBUG)
            cycles[31:1] <= '0;  // the lean build keeps only the parity, for the APU and DMA
        if (sys_rst) begin
            sreset_pend <= 1'b0;
            tr_n     <= '0;
            cycles   <= '0;
            frames   <= '0;
            late     <= 1'b0;
            open_bus <= '0;
            mem_waits <= '0;
        end
    end

    // ---- Display pacing and the video CRC ----
    // With pacing on, the system stops at each frame's end (line 240) until
    // the display asks for the next frame (v_req), so the display shows each
    // frame whole; the stop falls between CPU cycles, like any other, so it
    // changes nothing the system does. The video CRC is of the display frame
    // that starts frame vcap_frame (frames, at that request, equal to it).
    logic        vid_pace, vcap_armed, vcap_wait, vcap_valid, vcap_ok, v_crc_seen;
    logic [31:0] vcap_frame, vcrc;
    logic        vcap_arm;  // a write of register 3C with bit 1 set, below

    // It waits on the display only when nothing else holds it, so a request
    // that comes while it's stopped is left for the one after it's let go.
    wire held = !ctrl_run || ctrl_reset || stopped || !mem_ready || cap_held || ss_hold;
    assign v_waiting = pace_wait && !held;

    always_ff @(posedge clk) begin
        v_crc_seen <= v_crc_t;
        if (frame_end && vid_pace)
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
        if (sys_rst || !vid_pace)
            pace_wait <= 1'b0;
        if (rst) begin
            v_cap_t    <= 1'b0;
            vcap_armed <= 1'b0;
            vcap_wait  <= 1'b0;
            vcap_valid <= 1'b0;
            vcap_ok    <= 1'b0;
        end
    end

    // ---- Video probe ----
    logic [31:0] frame_crc, crc_frame, line_rdata;
    logic        crc_valid;
    logic [15:0] buf_rdata;

    if (DEBUG) begin : g_probe
        video_probe u_probe (
            .clk, .rst(sys_rst),
            .pix_valid, .pix({7'b0, pix}), .pix_x, .pix_y, .frame(frames),
            .frame_crc, .crc_frame, .crc_valid,
            .line_raddr(s_addr[9:2]), .line_rdata,
            .cap_en, .cap_frame, .cap_line, .cap_held,
            .buf_raddr(s_addr[8:1]), .buf_rdata);
    end else begin : g_no_probe
        assign frame_crc  = '0;
        assign crc_frame  = '0;
        assign crc_valid  = 1'b0;
        assign line_rdata = '0;
        assign cap_held   = 1'b0;
        assign buf_rdata  = '0;
        wire unused_probe = &{1'b0, cap_line, cap_frame};
    end

    // ---- Save state, probe and save-state buffer reads: registered, so three clocks ----
    // A state word goes through a register of its own before its byte is
    // picked: the PPU's word is a wide mux, and this keeps it off 50 MHz's
    // critical path.
    // A state word is written when its byte 3 is: bytes 0-2 go to a staging
    // word first. Writes count only while the system is held in reset or
    // stopped between cycles; the system's own words only out of reset.
    //
    // The system's own state words (0x04002000):
    //   0 CPU cycles, 1 frames, 2 the trace CRC,
    //   3 {OAM DMA page, OAM DMA count [7:0], OAM DMA byte, open bus},
    //   4 {OAM DMA count [8] [14], DMC cancel and request waiting [13:12], in DMA,
    //      DMC dummy cycle needed, DMC abort [10:9], lead dots [8:6],
    //      cycle state [5:4], late, DMC DMA on, OAM DMA on, halt needed},
    //   5 the audio CRC, 6-9 the resampler's words, 10 the PCM CRC, 11 the PCM sample count,
    //   12 {pads 2 and 1, controller 2's and 1's shift registers},
    //   13 {input script position [9:1], strobe [0]},
    //   16-20 the mapper's (nes_cart's) words 0-4.
    // Pipelines that drain within a few clocks of a stop (the trace CRC's
    // bytes) have drained before a save state's walk starts.
    logic [23:0] st_stage;
    logic [1:0]  sp_wait;
    logic [7:0]  sp_q;
    logic        sp_ack;
    logic [31:0] sys_st, st_q;
    wire         sp_issue = s_new && (sel_state || sel_probe || sel_ssbuf || sel_trace) && sp_wait == '0 && !sp_ack;
    assign       paused   = ctrl_reset || ((cs == C_START || cs == C_LEAD) && !go);
    wire  [1:0]  st_sel   = s_addr[13:12];  // CPU, PPU, the system's, APU
    wire         st_commit = DEBUG && sp_issue && sel_state && s_we && paused && s_addr[1:0] == 2'd3;

    // A state word lands the clock after its access, from registered copies
    // of the address and the strobe, so the bus's address mux and decode
    // aren't one path with the components' write enables (the word itself
    // holds, as the bus does until the ack). Reads take st_q two clocks after
    // the access, by then from the copied address too.
    always_ff @(posedge clk) begin
        st_a <= s_addr[13:2];
        st_c <= st_commit && !rst;
    end
    assign st_wdata = {s_wdata, st_stage};
    assign st_we_cpu = st_c && st_a[13:12] == 2'd0 && st_a[11:4] == '0;
    assign st_we_ppu = st_c && st_a[13:12] == 2'd1 && st_a[11:9] == '0;
    assign st_we_sys = st_c && st_a[13:12] == 2'd2 && st_a[11:6] == '0 && st_a[5:2] <= 4'd13;
    assign st_we_apu = st_c && st_a[13:12] == 2'd3 && st_a[11:7] == '0;
    assign st_we_cart = st_c && st_a[13:12] == 2'd2 && st_a[11:6] == 6'd1 && st_a[5:2] <= 4'd4;
    assign st_sys_w  = st_a[5:2];
    assign ss_hwe    = sp_issue && sel_ssbuf && s_we && !ss_busy;

    always_comb
        case (s_addr[5:2])
            4'd0:    sys_st = cycles;
            4'd1:    sys_st = frames;
            4'd2:    sys_st = trace_crc;
            4'd3:    sys_st = {spr_page, spr_cnt[7:0], spr_data, open_bus};
            4'd4:    sys_st = {17'b0, spr_cnt[8], ev_stop, ev_start, in_dma, need_dummy, dmc_abort,
                               lead, cs, late, dmc_run, spr_on, need_halt};
            4'd5:    sys_st = audio_crc;
            4'd6, 4'd7, 4'd8, 4'd9: sys_st = rs_st_rdata;
            4'd10:   sys_st = pcm_crc;
            4'd11:   sys_st = pcm_n;
            4'd12:   sys_st = {pads, sr2, sr1};
            4'd13:   sys_st = {22'b0, in_idx, strobe};
            default: sys_st = '0;
        endcase

    // A save state stops the system at its next frame boundary, or where it
    // stands if it's already stopped; a load stops it at once.
    always_ff @(posedge clk)
        if (rst || !ss_hold_req)
            ss_hold <= 1'b0;
        else if (!ss_hold_frame || frame_end || paused)
            ss_hold <= 1'b1;

    assign ss_ready = ss_hold && paused && !ctrl_reset && tr_n == '0 && au_n == '0
                      && !ce_q && !ce_qq && !ce_q3 && !rs_busy && !pcm_v && pcm_bn == '0;

    always_ff @(posedge clk) begin
        sp_ack <= sp_wait == 2'd1 && !rst;
        if (sp_issue)
            sp_wait <= 2'd3;
        else if (sp_wait != '0)
            sp_wait <= sp_wait - 2'd1;
        if (sp_issue && sel_state && s_we)
            case (s_addr[1:0])
                2'd0: st_stage[7:0]   <= s_wdata;
                2'd1: st_stage[15:8]  <= s_wdata;
                2'd2: st_stage[23:16] <= s_wdata;
                default: ;
            endcase
        if (sp_wait == 2'd2)
            case (st_sel)
                2'd0:    st_q <= s_addr[11:4] == '0 ? cpu_st_rdata : '0;
                2'd1:    st_q <= s_addr[11:9] == '0 ? ppu_st_rdata : '0;
                2'd2:    st_q <= s_addr[11:6] == '0 ? sys_st : s_addr[11:6] == 6'd1 ? cart_st_rdata : '0;
                default: st_q <= s_addr[11:7] == '0 ? apu_st_rdata : '0;
            endcase
        if (sp_wait == 2'd1) begin
            if (sel_ssbuf)
                sp_q <= s_addr[23:15] == '0 ? ss_hq : '0;
            else if (sel_trace)
                sp_q <= s_addr[23:TRACE_AW+2] == '0 ? tb_rdata[8*s_addr[1:0] +: 8] : '0;
            else if (sel_state)
                sp_q <= st_q[8*s_addr[1:0] +: 8];
            else if (!s_addr[12])
                sp_q <= s_addr[11:10] == '0 ? line_rdata[8*s_addr[1:0] +: 8] : '0;
            else
                sp_q <= s_addr[11:9] == '0 ? buf_rdata[8*s_addr[0] +: 8] : '0;
        end
        if (rst) begin
            sp_wait <= '0;
            sp_ack  <= 1'b0;
        end
    end

    // ---- Register file ----
    // A read takes two clocks, through 16 bytes, one per high nibble of the
    // address (reg_g), so its mux isn't one long path from the address.
    // reg_take is the access's first clock: a write lands then.
    logic       reg_ack, reg_p;
    logic [7:0] reg_q;
    logic [7:0] reg_g [16];
    wire  [7:0] r = s_addr[7:0];
    wire        running = go || cs == C_RUN || cs == C_END;

    wire        reg_take = s_new && sel_reg && !reg_p && !reg_ack;
    assign vcap_arm = DEBUG && reg_take && s_we && r == 8'h3C && s_wdata[1];

    always_ff @(posedge clk) begin
        reg_p   <= reg_take;
        reg_ack <= reg_p;
        if (reg_take && s_we)
            case (r)
                8'h00: {ctrl_reset, ctrl_run} <= s_wdata[1:0];
                8'h04: prg_mask[7:0]     <= s_wdata;
                8'h05: prg_mask[15:8]    <= s_wdata;
                8'h06: prg_mask[22:16]   <= s_wdata[6:0];
                8'h08: vec[7:0]          <= s_wdata;
                8'h09: vec[15:8]         <= s_wdata;
                8'h0A: vec_en            <= s_wdata[0];
                8'h0C: stop_at[7:0]      <= s_wdata;
                8'h0D: stop_at[15:8]     <= s_wdata;
                8'h0E: stop_at[23:16]    <= s_wdata;
                8'h0F: stop_at[31:24]    <= s_wdata;
                8'h1C: stop_frame[7:0]   <= s_wdata;
                8'h1D: stop_frame[15:8]  <= s_wdata;
                8'h1E: stop_frame[23:16] <= s_wdata;
                8'h1F: stop_frame[31:24] <= s_wdata;
                8'h2C: {cart_mmc6, chr_ext, wram_on, chr_ram, mirror_v} <= s_wdata[4:0];
                8'h2D: mapper            <= s_wdata;
                8'h30: cap_frame[7:0]    <= s_wdata;
                8'h31: cap_frame[15:8]   <= s_wdata;
                8'h32: cap_frame[23:16]  <= s_wdata;
                8'h33: cap_frame[31:24]  <= s_wdata;
                8'h34: cap_line          <= s_wdata;
                8'h35: cap_en            <= s_wdata[0];
                8'h38: ss_cmd            <= s_wdata;
                8'h3C: vid_pace          <= s_wdata[0];
                8'h40: vcap_frame[7:0]   <= s_wdata;
                8'h41: vcap_frame[15:8]  <= s_wdata;
                8'h42: vcap_frame[23:16] <= s_wdata;
                8'h43: vcap_frame[31:24] <= s_wdata;
                8'h60: in_on             <= s_wdata[0];
                8'h61: in_len[7:0]       <= s_wdata;
                8'h62: in_len[9:8]       <= s_wdata[1:0];
                8'h64: live1             <= s_wdata;
                8'h65: live2             <= s_wdata;
                8'h70: chr_mask[7:0]     <= s_wdata;
                8'h71: chr_mask[15:8]    <= s_wdata;
                8'h72: chr_mask[17:16]   <= s_wdata[1:0];
                8'h8F: lead_dots         <= s_wdata[2:0];
                8'h90, 8'h91, 8'h92, 8'h93, 8'h94, 8'h95, 8'h96, 8'h97:
                    reset_at[r[2]][8*r[1:0] +: 8] <= s_wdata;
                default: ;
            endcase
        for (int k = 0; k < 16; k++)
            reg_g[k] <= '0;
        // Stage 1: for each high nibble, the register its low nibble picks;
        // stage 2: the one the high nibble picks.
        case (r[3:0])
            4'h0: begin
                reg_g[0] <= {6'b0, ctrl_reset, ctrl_run};
                reg_g[1] <= cycles[7:0];
                reg_g[2] <= frames[7:0];
                reg_g[3] <= cap_frame[7:0];
                reg_g[4] <= vcap_frame[7:0];
                reg_g[5] <= audio_crc[7:0];
                reg_g[6] <= {7'b0, in_on};
                reg_g[7] <= chr_mask[7:0];
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h1: begin
                reg_g[1] <= cycles[15:8];
                reg_g[2] <= frames[15:8];
                reg_g[3] <= cap_frame[15:8];
                reg_g[4] <= vcap_frame[15:8];
                reg_g[5] <= audio_crc[15:8];
                reg_g[6] <= in_len[7:0];
                reg_g[7] <= chr_mask[15:8];
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h2: begin
                reg_g[1] <= cycles[23:16];
                reg_g[2] <= frames[23:16];
                reg_g[3] <= cap_frame[23:16];
                reg_g[4] <= vcap_frame[23:16];
                reg_g[5] <= audio_crc[23:16];
                reg_g[6] <= {6'b0, in_len[9:8]};
                reg_g[7] <= {6'b0, chr_mask[17:16]};
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h3: begin
                reg_g[1] <= cycles[31:24];
                reg_g[2] <= frames[31:24];
                reg_g[3] <= cap_frame[31:24];
                reg_g[4] <= vcap_frame[31:24];
                reg_g[5] <= audio_crc[31:24];
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h4: begin
                reg_g[0] <= prg_mask[7:0];
                reg_g[1] <= trace_crc[7:0];
                reg_g[2] <= frame_crc[7:0];
                reg_g[3] <= cap_line;
                reg_g[4] <= vcrc[7:0];
                reg_g[5] <= pcm_crc[7:0];
                reg_g[6] <= live1;
                reg_g[7] <= 8'(CHR_AW);
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h5: begin
                reg_g[0] <= prg_mask[15:8];
                reg_g[1] <= trace_crc[15:8];
                reg_g[2] <= frame_crc[15:8];
                reg_g[3] <= {7'b0, cap_en};
                reg_g[4] <= vcrc[15:8];
                reg_g[5] <= pcm_crc[15:8];
                reg_g[6] <= live2;
                reg_g[7] <= 8'(MEM_AW);
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h6: begin
                reg_g[0] <= {1'b0, prg_mask[22:16]};
                reg_g[1] <= trace_crc[23:16];
                reg_g[2] <= frame_crc[23:16];
                reg_g[4] <= vcrc[23:16];
                reg_g[5] <= pcm_crc[23:16];
                reg_g[6] <= in_idx[7:0];
                reg_g[7] <= {7'b0, CHR_EXT};
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h7: begin
                reg_g[1] <= trace_crc[31:24];
                reg_g[2] <= frame_crc[31:24];
                reg_g[4] <= vcrc[31:24];
                reg_g[5] <= pcm_crc[31:24];
                reg_g[6] <= {7'b0, in_idx[8]};
                reg_g[8] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[9] <= reset_at[r[2]][8*r[1:0] +: 8];
            end
            4'h8: begin
                reg_g[0] <= vec[7:0];
                reg_g[1] <= {vcap_valid, pace_wait, crc_valid, cap_held, running, late, stopped, halted};
                reg_g[2] <= crc_frame[7:0];
                reg_g[3] <= ss_cmd;
                reg_g[4] <= v_shown[7:0];
                reg_g[5] <= pcm_n[7:0];
                reg_g[6] <= pads[7:0];
                reg_g[7] <= mem_waits[7:0];
                reg_g[8] <= tb_count[7:0];
            end
            4'h9: begin
                reg_g[0] <= vec[15:8];
                reg_g[2] <= crc_frame[15:8];
                reg_g[3] <= ss_done;
                reg_g[4] <= v_shown[15:8];
                reg_g[5] <= pcm_n[15:8];
                reg_g[6] <= pads[15:8];
                reg_g[7] <= mem_waits[15:8];
                reg_g[8] <= tb_count[15:8];
            end
            4'hA: begin
                reg_g[0] <= {7'b0, vec_en};
                reg_g[2] <= crc_frame[23:16];
                reg_g[3] <= {7'b0, SAVE_STATE};
                reg_g[4] <= v_late[7:0];
                reg_g[5] <= pcm_n[23:16];
                reg_g[7] <= mem_waits[23:16];
                reg_g[8] <= tb_count[23:16];
            end
            4'hB: begin
                reg_g[2] <= crc_frame[31:24];
                reg_g[4] <= v_late[15:8];
                reg_g[5] <= pcm_n[31:24];
                reg_g[7] <= mem_waits[31:24];
                reg_g[8] <= tb_count[31:24];
            end
            4'hC: begin
                reg_g[0] <= stop_at[7:0];
                reg_g[1] <= stop_frame[7:0];
                reg_g[2] <= {3'b0, cart_mmc6, chr_ext, wram_on, chr_ram, mirror_v};
                reg_g[3] <= {6'b0, vcap_armed, vid_pace};
                reg_g[4] <= v_overrun[7:0];
                reg_g[7] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[8] <= 8'(tb_filled);
            end
            4'hD: begin
                reg_g[0] <= stop_at[15:8];
                reg_g[1] <= stop_frame[15:8];
                reg_g[2] <= mapper;
                reg_g[3] <= {7'b0, vcap_ok};
                reg_g[4] <= v_overrun[15:8];
                reg_g[7] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[8] <= 8'(tb_filled >> 8);
            end
            4'hE: begin
                reg_g[0] <= stop_at[23:16];
                reg_g[1] <= stop_frame[23:16];
                reg_g[7] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[8] <= 8'(TRACE_AW);
            end
            4'hF: begin
                reg_g[0] <= stop_at[31:24];
                reg_g[1] <= stop_frame[31:24];
                reg_g[7] <= mem_stats[8*(r - 8'h7C) +: 8];
                reg_g[8] <= {5'b0, lead_dots};
            end
            default: ;
        endcase
        reg_q <= reg_g[r[7:4]];
        if (rst) begin
            reg_ack    <= 1'b0;
            reg_p      <= 1'b0;
            ctrl_reset <= 1'b1;
            ctrl_run   <= 1'b0;
            prg_mask   <= 23'h7FFF;
            vec_en     <= 1'b0;
            stop_at    <= '0;
            stop_frame <= '0;
            mirror_v   <= 1'b0;
            chr_ram    <= 1'b0;
            wram_on    <= 1'b1;
            chr_ext    <= 1'b0;
            cart_mmc6  <= 1'b0;
            mapper     <= '0;
            chr_mask   <= 18'h1FFF;
            cap_en     <= 1'b0;
            ss_cmd     <= '0;
            vid_pace   <= PACE;
            vcap_frame <= '0;
            in_on      <= 1'b0;
            in_len     <= '0;
            live1      <= '0;
            live2      <= '0;
            lead_dots  <= 3'(LEAD_DOTS);
            reset_at[0] <= '0;
            reset_at[1] <= '0;
        end
        if (!DEBUG) begin
            reg_q       <= '0;
            vec_en      <= 1'b0;
            stop_at     <= '0;
            stop_frame  <= '0;
            cap_en      <= 1'b0;
            ss_cmd      <= '0;
            vcap_frame  <= '0;
            in_on       <= 1'b0;
            in_len      <= '0;
            lead_dots   <= 3'(LEAD_DOTS);
            reset_at[0] <= '0;
            reset_at[1] <= '0;
        end
    end

    // Accesses outside the map are acknowledged at once: writes vanish, reads give 0.
    logic       none_ack;

    always_ff @(posedge clk)
        none_ack <= s_new && !(sel_sdram || sel_reg || sel_mem || sel_vram || sel_state || sel_probe || sel_ssbuf || sel_input
                              || sel_chr || sel_trace)
                    && !none_ack && !rst;

    assign s_ack = sh_sd_ack || sh_m_ack || sh_v_ack || sp_ack || reg_ack || none_ack || in_ack;
    always_comb
        if (!DEBUG)
            s_rdata = 8'h00;
        else if (sh_sd_ack)
            s_rdata = sd_rdata_q;
        else if (sh_m_ack)
            s_rdata = sh_m_data;
        else if (sh_v_ack)
            s_rdata = sh_v_data;
        else if (sp_ack)
            s_rdata = sp_q;
        else if (reg_ack)
            s_rdata = reg_q;
        else
            s_rdata = 8'h00;

    // ---- LEDs ----
    logic        saw_crc_error, saw_timeout;
    logic [24:0] beat;

    always_ff @(posedge clk)
        if (rst) begin
            saw_crc_error <= 1'b0;
            saw_timeout   <= 1'b0;
            beat          <= '0;
        end else begin
            if (crc_error)
                saw_crc_error <= 1'b1;
            if (timeout)
                saw_timeout <= 1'b1;
            beat <= beat + 1'b1;
        end

    assign led = ~{beat[24], halted || late, running, mem_ready, saw_timeout, saw_crc_error};
endmodule
