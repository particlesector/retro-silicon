// SPDX-License-Identifier: Apache-2.0
// A 93C46 serial EEPROM in its 16-bit organisation (64 words of 16 bits), as a
// few Game Gear cartridges carry beside Sega's mapper to keep their saves
// (The Majors Pro Baseball, World Series Baseball and '95, Pro Yakyuu GG
// League and '94). The words live in the cartridge's RAM, bytes 0-127, each
// low byte first (MAME's .nv layout): the host loads and saves them there as it
// does a battery game's RAM, with 0xFF for a new chip.
//
// The chip's three inputs come from the CPU's writes (`wr`, `lines`: bit 2
// CS, bit 1 the clock, bit 0 DI). A write that changes CS acts on CS before the
// clock; a write that raises CS and the clock at once gives no start bit.
// With CS high, a 1 on DI at a rising clock is the start bit, then 2 opcode
// bits and 6 address bits, MSB first:
//   10 aaaaaa  read: DO gives a 0, then the word's 16 bits from the next 16
//              rising clocks (more clocks give 1s)
//   01 aaaaaa  write: 16 data bits follow; the word takes them
//   11 aaaaaa  erase: the word becomes $FFFF
//   00 11xxxx  unlock (writing enabled), 00 00xxxx lock
//   00 10xxxx  erase all, 00 01xxxx write all (16 data bits: each word ANDed
//              with them, as after an erase all)
// Writes and erases do nothing while locked, as they are from power-up. A
// write or erase keeps the chip busy afterwards: DO reads 0 (with CS high and
// no command started) until it's done, and no start bit is taken meanwhile.
// The times are MAME's: 1.75 ms a write, 1 ms an erase, 8 ms either of all;
// counted in the CPU's T-states (`tick`, 3.579545 MHz), so the same on every
// board. DO is 1 otherwise. `reset` (a write of $FFFC with bit 7 set) ends the
// busy time and drops CS.
module sms_93c46 (
    input  logic       clk,
    input  logic       rst,
    input  logic       tick,     // a CPU T-state
    input  logic       wr,       // the CPU writes the lines
    input  logic [2:0] lines,    // CS, the clock, DI
    input  logic       reset,    // $FFFC's bit 7 written
    output logic       dout,

    input  logic       hold,     // the host has the RAM's port: wait
    output logic       mem_we,   // the RAM, bytes 0-127; its byte a clock after mem_a
    output logic [6:0] mem_a,
    output logic [7:0] mem_d,
    input  logic [7:0] mem_q
);
    localparam int T_WRITE = 6264;   // 1.75 ms in T-states
    localparam int T_ERASE = 3580;   // 1 ms
    localparam int T_ALL   = 28636;  // 8 ms

    typedef enum logic [2:0] {S_RESET, S_START, S_CMD, S_READ, S_DATA, S_DONE} state_t;
    state_t     st;
    logic       cs, sk, locked, all;  // all: the data is for write all
    logic [3:0] n;                    // bits taken
    logic [6:0] cmd;  // the command's bits so far
    logic [5:0] addr;
    logic [15:0] sr;                  // the data shifting in, or the word shifting out
    logic        rd_bit;              // DO while reading
    logic [14:0] busy;
    wire         ready = busy == '0;

    // The RAM's sequencer: a word read for a read command, a word written, every
    // byte set to $FF (erase all) or ANDed (write all).
    typedef enum logic [2:0] {M_IDLE, M_RD0, M_RD1, M_RD2, M_WR0, M_WR1, M_ALL0, M_ALL1} mop_t;
    mop_t        mop;
    logic [15:0] word;   // the word read, or to write; for erase all $FFFF
    logic        and_q;  // ANDing (write all) rather than setting (erase all)
    logic [6:0]  mi;

    always_comb begin
        mem_we = 1'b0;
        mem_a  = mi;
        mem_d  = mi[0] ? word[15:8] : word[7:0];
        case (mop)
            M_WR0, M_WR1: mem_we = 1'b1;
            M_ALL1: begin
                mem_we = 1'b1;
                if (and_q) mem_d = mem_q & (mi[0] ? word[15:8] : word[7:0]);
            end
            default: ;
        endcase
    end

    assign dout = st == S_START ? ready : st == S_READ ? rd_bit : 1'b1;

    // A command's 8 bits are in: start it.
    task automatic execute(input logic [7:0] c);
        addr <= c[5:0];
        n    <= '0;
        case (c[7:6])
            2'b10: begin  // read: the word comes before the first clock
                st     <= S_READ;
                rd_bit <= 1'b0;
                mi     <= {c[5:0], 1'b0};
                mop    <= M_RD0;
            end
            2'b01: begin
                st  <= S_DATA;
                all <= 1'b0;
            end
            2'b11:
                if (locked) st <= S_RESET;
                else begin
                    st   <= S_DONE;
                    busy <= 15'(T_ERASE);
                    word <= 16'hFFFF;
                    mi   <= {c[5:0], 1'b0};
                    mop  <= M_WR0;
                end
            default:
                case (c[5:4])
                    2'b00: begin locked <= 1'b1; st <= S_RESET; end
                    2'b11: begin locked <= 1'b0; st <= S_RESET; end
                    2'b01: begin st <= S_DATA; all <= 1'b1; end
                    default:
                        if (locked) st <= S_RESET;
                        else begin
                            st    <= S_DONE;
                            busy  <= 15'(T_ALL);
                            word  <= 16'hFFFF;
                            and_q <= 1'b0;
                            mi    <= '0;
                            mop   <= M_ALL0;
                        end
                endcase
        endcase
    endtask

    always_ff @(posedge clk)
        if (rst) begin
            st     <= S_RESET;
            cs     <= 1'b0;
            sk     <= 1'b0;
            locked <= 1'b1;
            all    <= 1'b0;
            n      <= '0;
            cmd    <= '0;
            addr   <= '0;
            sr     <= '0;
            rd_bit <= 1'b0;
            busy   <= '0;
            mop    <= M_IDLE;
            word   <= '0;
            and_q  <= 1'b0;
            mi     <= '0;
        end else begin
            if (tick && !ready) busy <= busy - 15'd1;

            // The sequencer (waiting while the host has the RAM; a read starts over)
            if (hold) begin
                if (mop == M_RD1 || mop == M_RD2) begin
                    mop <= M_RD0;
                    mi  <= {addr, 1'b0};
                end else if (mop == M_ALL1) mop <= M_ALL0;
            end else
                case (mop)
                    M_RD0:  begin mi <= mi + 7'd1; mop <= M_RD1; end
                    M_RD1:  begin word[7:0] <= mem_q; mop <= M_RD2; end
                    M_RD2:  begin word[15:8] <= mem_q; mop <= M_IDLE; end
                    M_WR0:  begin mi <= mi + 7'd1; mop <= M_WR1; end
                    M_WR1:  mop <= M_IDLE;
                    M_ALL0: mop <= M_ALL1;
                    M_ALL1: begin
                        mi  <= mi + 7'd1;
                        mop <= mi == 7'd127 ? M_IDLE : M_ALL0;
                    end
                    default: ;
                endcase

            if (reset) begin
                busy <= '0;
                cs   <= 1'b0;
                if (cs) st <= S_RESET;
            end else if (wr) begin
                logic   rise_cs, rise_sk;
                state_t s;
                rise_cs = lines[2] && !cs;
                rise_sk = lines[1] && !sk;
                cs <= lines[2];
                sk <= lines[1];
                // CS first
                s = st;
                if (rise_cs && st == S_RESET) s = S_START;
                else if (!lines[2] && cs) s = S_RESET;
                st <= s;
                // then the clock
                if (rise_sk)
                    case (s)
                        S_START:
                            if (lines[0] && ready && !rise_cs) begin
                                st  <= S_CMD;
                                n   <= '0;
                                cmd <= '0;
                            end
                        S_CMD: begin
                            cmd <= {cmd[5:0], lines[0]};
                            n   <= n + 4'd1;
                            if (n == 4'd7) execute({cmd[6:0], lines[0]});
                        end
                        S_READ: begin  // the word's bits, then 1s
                            n      <= 4'd1;
                            rd_bit <= n == '0 ? word[15] : sr[15];
                            sr     <= n == '0 ? {word[14:0], 1'b1} : {sr[14:0], 1'b1};
                        end
                        S_DATA: begin
                            sr <= {sr[14:0], lines[0]};
                            n  <= n + 4'd1;
                            if (n == 4'd15) begin
                                if (locked) st <= S_RESET;
                                else begin
                                    st    <= S_DONE;
                                    busy  <= 15'(all ? T_ALL : T_WRITE);
                                    word  <= {sr[14:0], lines[0]};
                                    and_q <= 1'b1;
                                    mi    <= all ? 7'd0 : {addr, 1'b0};
                                    mop   <= all ? M_ALL0 : M_WR0;
                                end
                            end
                        end
                        default: ;
                    endcase
            end
        end
endmodule
