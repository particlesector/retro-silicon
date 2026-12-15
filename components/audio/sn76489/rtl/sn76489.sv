// SPDX-License-Identifier: Apache-2.0
//
// The SN76489 sound generator as Sega built it into the Master System's and
// the Game Gear's VDP: three square-wave tone channels and a noise channel,
// each with a 4-bit attenuator, written a byte at a time through one port.
// The noise channel's shift register is Sega's: 16 bits, white noise from
// taps 0 and 3. The Game Gear's stereo register (its port $06) routes each
// channel to the left and right outputs.
//
// Timing (README): the chip counts at the CPU clock over 16, one `tick` every
// 16 `ce`, the first at the (17 + TICK_PHASE)th after reset, as MesenCE's; a tone counter reloads and its output flips when it counts to 0
// (or is 0), so a period of 2 x N ticks. The noise counter does the same at
// $10, $20 or $40, or tone 2's value, and the shift register steps on every
// other reload. A write after a tick in the same `ce` lands after it.
module sn76489 #(
    parameter int TICK_PHASE = 0  // 0-15: the `ce`, counted from reset, on which ticks fall
) (
    input  logic        clk,
    input  logic        rst,      // synchronous: the power-up state (volumes off, registers 0)
    input  logic        ce,       // a CPU clock (T-state)
    input  logic        wr,       // a write to the chip's port, with ce
    input  logic [7:0]  wdata,
    input  logic        pan_wr,   // a write to the Game Gear's stereo register, with ce
    input  logic [7:0]  pan_wdata,
    output logic        tick,     // the chip counted at this ce (a pulse with ce)
    output logic [3:0]  bits,     // each channel's output bit (noise in bit 3); a tone of 0 or 1 holds 1
    output logic [15:0] vols,     // each channel's attenuation, 0 loudest to 15 off (noise in the top nibble)
    output logic [14:0] mix_l,    // the sum of the channels routed left: 0 to 4 x 8191
    output logic [14:0] mix_r,
    // Debug: the chip's state, as MesenCE shows its own (the harness compares them)
    output logic [2:0]  dbg_latch,
    output logic [29:0] dbg_reload,  // tone 2, 1, 0
    output logic [29:0] dbg_timer,
    output logic [2:0]  dbg_out,
    output logic [2:0]  dbg_noise_ctl,
    output logic [9:0]  dbg_noise_timer,
    output logic [15:0] dbg_lfsr,
    output logic        dbg_lfsr_in,
    output logic        dbg_noise_out,
    output logic [7:0]  dbg_pan
);
    logic [3:0]  div;            // ce since the last tick
    logic        armed;          // a whole 16 ce have passed since reset: the first tick is the 17th
    logic [2:0]  latch;          // the register the last latch byte chose: {channel, volume}
    logic [2:0][9:0] reload;     // packed: GowinSynthesis makes unpacked arrays RAM
    logic [2:0][9:0] timer;
    logic [2:0]  out;
    logic [3:0][3:0] vol;
    logic [2:0]  ctl;            // the noise register: white (bit 2), its rate (1-0)
    logic [9:0]  ntimer;
    logic [15:0] lfsr;
    logic        lfsr_in;        // flips at each noise reload; the register steps as it rises
    logic        nout;
    logic [7:0]  pan;

    assign tick = ce && div == 4'(TICK_PHASE) && armed;
    wire [2:0] r = wdata[7] ? wdata[6:4] : latch;  // the register a write goes to

    // The noise counter's reload: a fixed rate, or tone 2's value
    logic [9:0] nreload;
    always_comb
        case (ctl[1:0])
            2'd0: nreload = 10'h010;
            2'd1: nreload = 10'h020;
            2'd2: nreload = 10'h040;
            default: nreload = reload[2];
        endcase

    always_ff @(posedge clk)
        if (rst) begin
            div     <= '0;
            armed   <= 1'b0;
            latch   <= '0;
            out     <= '0;
            ctl     <= '0;
            ntimer  <= '0;
            lfsr    <= 16'h8000;
            lfsr_in <= 1'b0;
            nout    <= 1'b0;
            pan     <= 8'hFF;
            reload  <= '0;
            timer   <= '0;
            vol     <= 16'hFFFF;
        end else if (ce) begin
            div <= div + 4'd1;
            if (div == 4'(TICK_PHASE)) armed <= 1'b1;
            if (tick) begin
                for (int i = 0; i < 3; i++)
                    if (timer[i] <= 10'd1) begin
                        out[i]   <= !out[i];
                        timer[i] <= reload[i];
                    end else
                        timer[i] <= timer[i] - 10'd1;
                if (ntimer <= 10'd1) begin
                    lfsr_in <= !lfsr_in;
                    ntimer  <= nreload;
                    if (!lfsr_in) begin
                        lfsr <= {lfsr[0] ^ (ctl[2] & lfsr[3]), lfsr[15:1]};
                        nout <= lfsr[1];
                    end
                end else
                    ntimer <= ntimer - 10'd1;
            end
            // A write lands after the tick: a latch byte (bit 7) chooses the register; either kind writes it
            if (wr) begin
                if (wdata[7]) latch <= wdata[6:4];
                if (r[0])
                    vol[r[2:1]] <= wdata[3:0];
                else if (r[2:1] != 2'd3) begin
                    if (wdata[7]) reload[r[2:1]][3:0] <= wdata[3:0];
                    else          reload[r[2:1]][9:4] <= wdata[5:0];
                end else begin
                    ctl  <= wdata[2:0];
                    lfsr <= 16'h8000;
                end
            end
            if (pan_wr) pan <= pan_wdata;
        end

    // A tone of 0 or 1 holds its output at 1 (SMS Power!'s SN76489 page: Sega's chip, which games'
    // sample playback relies on); MesenCE flips it every tick instead, so its state still does here
    always_comb begin
        for (int i = 0; i < 3; i++) bits[i] = out[i] || reload[i] <= 10'd1;
        bits[3] = nout;
    end
    assign vols = vol;

    // Each step is 2 dB; 15 is off. 8191 x 10^(-v/10), rounded
    function automatic logic [12:0] amp(input logic [3:0] v);
        case (v)
            4'd0:  amp = 13'd8191;
            4'd1:  amp = 13'd6506;
            4'd2:  amp = 13'd5168;
            4'd3:  amp = 13'd4105;
            4'd4:  amp = 13'd3261;
            4'd5:  amp = 13'd2590;
            4'd6:  amp = 13'd2057;
            4'd7:  amp = 13'd1634;
            4'd8:  amp = 13'd1298;
            4'd9:  amp = 13'd1031;
            4'd10: amp = 13'd819;
            4'd11: amp = 13'd651;
            4'd12: amp = 13'd517;
            4'd13: amp = 13'd411;
            4'd14: amp = 13'd326;
            default: amp = 13'd0;
        endcase
    endfunction

    always_comb begin
        mix_l = '0;
        mix_r = '0;
        for (int i = 0; i < 4; i++) begin
            if (bits[i] && pan[4 + i]) mix_l = mix_l + 15'(amp(vol[i]));
            if (bits[i] && pan[i])     mix_r = mix_r + 15'(amp(vol[i]));
        end
    end

    assign dbg_latch       = latch;
    assign dbg_reload      = reload;
    assign dbg_timer       = timer;
    assign dbg_out         = out;
    assign dbg_noise_ctl   = ctl;
    assign dbg_noise_timer = ntimer;
    assign dbg_lfsr        = lfsr;
    assign dbg_lfsr_in     = lfsr_in;
    assign dbg_noise_out   = nout;
    assign dbg_pan         = pan;
endmodule
