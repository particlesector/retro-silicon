// SPDX-License-Identifier: Apache-2.0
// Zilog Z80 (NMOS), exact to the T-state: each T-state drives the bus pins as
// the chip does in it, with the read and write strobes for one T-state each
// (SingleStepTests' simplified timing). The CPU advances one T-state on each
// clock with `ce` high.
//
// Bus cycles, by T-state (T1 first):
//   opcode fetch  addr=PC, m1 | m1 mreq rd | addr=I:R rfsh mreq | rfsh
//   memory read   addr      | mreq rd    | -
//   memory write  addr dout | mreq wr    | -
//   I/O read      addr      | -          | iorq rd | -
//   I/O write     addr dout | -          | iorq wr | -
//   int. ack      addr=PC m1 | m1 | m1 | m1 iorq | addr=I:R rfsh mreq | rfsh
// A read takes `din` at the edge that ends its strobe T-state (the int. ack's
// iorq one: the system puts the vector on din while m1 and iorq are high); a
// write's data is on dout through the cycle. `wait_req` high in a strobe
// T-state repeats it. Some M-cycles add internal T-states after their bus
// cycle, and some are internal only; addr holds its last value through them.
//
// Interrupts: `irq` (the /INT line, high = asserted) is a level, sampled in
// an instruction's last T-state: with IFF1 set, and the instruction not EI,
// the next M-cycle is an interrupt acknowledge instead of an opcode fetch. In
// IM 0 the byte read in it is executed as the opcode (the Master System's
// bus gives $FF: RST $38); IM 1 calls $0038; IM 2 calls through the vector at
// I:byte. `nmi` (the /NMI line, high = asserted) is taken on its rising edge,
// before an interrupt: a fetch at PC with the opcode dropped, then a call to
// $0066 with IFF1 cleared. Accepting an interrupt straight after LD A,I or
// LD A,R clears P/V (the NMOS chip's quirk). HALT fetches the next opcode and
// then repeats fetches there, dropping them, until an interrupt.
//
// Save state (docs/conventions.md): ten words, readable and writable while
// ce is low, mid-instruction included; the README lists them.
module cpu_z80 #(
    parameter bit SAVE_STATE = 1'b1  // 0 leaves out the save-state port's logic: writes do nothing, reads give 0
) (
    input  logic        clk,
    input  logic        rst,        // synchronous; PC, I, R, IFF1, IFF2 and IM start at 0
    input  logic [15:0] rst_sp,     // the SP a reset sets: $FFFF as the chip, or what a system's start leaves
    input  logic        ce,         // one T-state per clock with ce high

    output logic [15:0] addr,
    output logic [7:0]  dout,
    input  logic [7:0]  din,
    output logic        m1,
    output logic        mreq,
    output logic        iorq,
    output logic        rd,
    output logic        wr,
    output logic        rfsh,
    output logic        halt,       // halted
    input  logic        wait_req,   // /WAIT asserted: repeats a strobe T-state
    input  logic        irq,        // /INT asserted (a level)
    input  logic        nmi,        // /NMI asserted (taken on its rising edge)

    output logic [15:0] dbg_pc,     // the next opcode's address, at a boundary
    output logic        dbg_boundary, // this T-state starts an instruction (a fetch or an int. ack)

    // Save-state port.
    input  logic [3:0]  st_addr,
    output logic [31:0] st_rdata,   // word st_addr, the clock after
    input  logic        st_we,
    input  logic [31:0] st_wdata
);

    // ---------------------------------------------------------------- state

    // The register file, by the opcodes' register numbers, then IX and IY.
    localparam int RB = 0, RC = 1, RD = 2, RE = 3, RH = 4, RL = 5, RF = 6, RA = 7;
    localparam int XH = 8, XL = 9, YH = 10, YL = 11;
    logic [11:0][7:0] g;     // B C D E H L F A IXH IXL IYH IYL
    logic [7:0][7:0]  s;     // the alternate set: B' C' D' E' H' L' F' A'
    logic [15:0]      sp, pc, wz;
    logic [7:0]       ri_, rr;  // I and R
    logic             iff1, iff2;
    logic [1:0]       im;
    logic [7:0]       q;     // F if the last instruction wrote it, else 0 (SCF's and CCF's X and Y)
    logic             p;     // the last instruction was LD A,I or LD A,R
    logic             eil;   // the last instruction was EI
    logic             halt_r;

    // Sequencer.
    localparam logic [2:0] T_FETCH = 3'd0, T_MR = 3'd1, T_MW = 3'd2, T_IOR = 3'd3, T_IOW = 3'd4,
                           T_INTA = 3'd5, T_NONE = 3'd6;
    localparam logic [1:0] I_NONE = 2'd0, I_NMI = 2'd1, I_INT = 2'd2;
    localparam logic [1:0] P_NONE = 2'd0, P_CB = 2'd1, P_ED = 2'd2;
    logic [2:0]  ty;         // this M-cycle's type
    logic [3:0]  tc, tl;     // its T-state, and its last
    logic [3:0]  ext;        // its T-states added to the bus cycle's own (tl comes from ty and this)
    logic [3:0]  mc;         // the step within the instruction: 0 after its (last) fetch; 8-14 shared steps
    logic [7:0]  op;         // opcode
    logic [1:0]  pfx;        // CB or ED prefix
    logic [1:0]  xy;         // DD or FD prefix: HL is IX (1) or IY (2)
    logic        ddcb;       // DD CB d op or FD CB d op
    logic [7:0]  dl;         // the last byte read
    logic [7:0]  opc_r;      // the opcode the step decodes: dl in M1 (mc 0), else op; kept with them
    logic [7:0]  tmp;        // an operand's low byte
    logic [15:0] addr_r;
    logic [7:0]  dout_r;
    logic        fw;         // F written during this instruction
    logic [1:0]  intm;       // this "instruction" answers an NMI or an interrupt
    logic        nmi_pend, nmi_prev;

    // ------------------------------------------------------------ functions

    // The register a 3-bit field names, with DD/FD's IXH, IXL, IYH, IYL for H and L.
    function automatic logic [3:0] rx(input logic [2:0] r, input logic [1:0] sel);
        if ((r == 3'd4 || r == 3'd5) && sel != 2'd0) rx = (sel == 2'd1 ? 4'd8 : 4'd10) + {3'd0, r[0]};
        else rx = {1'b0, r};
    endfunction

    // ALU A,v for sel (ADD ADC SUB SBC AND XOR OR CP): {result, flags S Z Y H X P/V N C}.
    function automatic logic [15:0] alu8(input logic [2:0] sel, input logic [7:0] a, input logic [7:0] v,
                                         input logic cin);
        logic [8:0] sum;
        logic [7:0] r, vv;
        logic       ci, h, ov, sub, c;
        // One adder: a subtraction adds the operand's complement, its borrow the carry's.
        sub = sel == 3'd2 || sel == 3'd3 || sel == 3'd7;
        ci = (sel == 3'd1 || sel == 3'd3) && cin;
        vv = sub ? ~v : v;
        sum = {1'b0, a} + {1'b0, vv} + {8'd0, ci ^ sub};
        r = sum[7:0]; c = sum[8] ^ sub;
        h = a[4] ^ v[4] ^ r[4];
        ov = ~(a[7] ^ vv[7]) & (a[7] ^ r[7]);
        case (sel)
            3'd4: begin r = a & v; h = 1'b1; ov = ~^r; c = 1'b0; end
            3'd5: begin r = a ^ v; h = 1'b0; ov = ~^r; c = 1'b0; end
            3'd6: begin r = a | v; h = 1'b0; ov = ~^r; c = 1'b0; end
            default: ;
        endcase
        // The result (CP's too: the caller keeps A), with X and Y from it, but
        // from the operand for CP.
        alu8 = {r, r[7], r == 8'd0, sel == 3'd7 ? v[5] : r[5], h, sel == 3'd7 ? v[3] : r[3], ov, sub, c};
    endfunction

    // INC or DEC v, keeping C: {result, flags}.
    function automatic logic [15:0] incdec(input logic dec, input logic [7:0] v, input logic cin);
        logic [7:0] r;
        r = v + {{7{dec}}, 1'b1};
        incdec = {r, r[7], r == 8'd0, r[5], dec ? v[3:0] == 4'h0 : v[3:0] == 4'hF, r[3],
                  dec ? v == 8'h80 : v == 8'h7F, dec, cin};
    endfunction

    // Rotate or shift (RLC RRC RL RR SLA SRA SLL SRL): {result, carry}.
    function automatic logic [8:0] rot(input logic [2:0] sel, input logic [7:0] v, input logic cin);
        case (sel)
            3'd0: rot = {v[6:0], v[7], v[7]};
            3'd1: rot = {v[0], v[7:1], v[0]};
            3'd2: rot = {v[6:0], cin, v[7]};
            3'd3: rot = {cin, v[7:1], v[0]};
            3'd4: rot = {v[6:0], 1'b0, v[7]};
            3'd5: rot = {v[7], v[7:1], v[0]};
            3'd6: rot = {v[6:0], 1'b1, v[7]};
            default: rot = {1'b0, v[7:1], v[0]};
        endcase
    endfunction

    // A CB-prefixed operation (o: the opcode's bits 7-3) on v: {result, flags}.
    // BIT's Y and X (xyb) come from v itself for a register, from WZ's high byte
    // for memory.
    function automatic logic [15:0] cbop(input logic [4:0] o, input logic [7:0] v, input logic [7:0] f,
                                         input logic [1:0] xyb);
        logic [8:0] rc;
        logic       b;
        rc = rot(o[2:0], v, f[0]);
        b = v[o[2:0]];
        case (o[4:3])
            2'd0: cbop = {rc[8:1], rc[8], rc[8:1] == 8'd0, rc[6], 1'b0, rc[4], ~^rc[8:1], 1'b0, rc[0]};
            2'd1: cbop = {v, o[2:0] == 3'd7 && b, ~b, xyb[1], 1'b1, xyb[0], ~b, 1'b0, f[0]};
            2'd2: cbop = {v & ~(8'd1 << o[2:0]), f};
            default: cbop = {v | (8'd1 << o[2:0]), f};
        endcase
    endfunction

    // ADD HL,v (sub = 0, adc = 0), ADC HL,v or SBC HL,v: {result, flags}. fk is
    // the flags ADD keeps (S, Z, P/V), then C (the carry in).
    function automatic logic [23:0] alu16(input logic sub, input logic adc, input logic [15:0] hl,
                                          input logic [15:0] v, input logic [3:0] fk);
        logic [16:0] sum;
        logic [15:0] r, vv;
        logic        ci, ov, h, c;
        ci = adc && fk[0];
        vv = sub ? ~v : v;
        sum = {1'b0, hl} + {1'b0, vv} + {16'd0, ci ^ sub};
        r = sum[15:0]; c = sum[16] ^ sub;
        h = hl[12] ^ v[12] ^ r[12];
        ov = ~(hl[15] ^ vv[15]) & (hl[15] ^ r[15]);
        if (adc) alu16 = {r, r[15], r == 16'd0, r[13], h, r[11], ov, sub, c};
        else alu16 = {r, fk[3:2], r[13], h, r[11], fk[1], 1'b0, c};
    endfunction

    // Flags from a byte for IN r,(C), RRD, RLD, LD A,I/R: S Z Y X from v, H N 0, P/V par, C kept.
    function automatic logic [7:0] szp(input logic [7:0] v, input logic pv, input logic cin);
        szp = {v[7], v == 8'd0, v[5], 1'b0, v[3], pv, 1'b0, cin};
    endfunction

    function automatic logic [15:0] sext(input logic [7:0] d);
        sext = {{8{d[7]}}, d};
    endfunction

    // ------------------------------------------------------------- the bus

    logic strobe, wait_t;
    always_comb begin
        m1 = 1'b0; mreq = 1'b0; iorq = 1'b0; rd = 1'b0; wr = 1'b0; rfsh = 1'b0; strobe = 1'b0;
        case (ty)
            T_FETCH: case (tc)
                4'd0: m1 = 1'b1;
                4'd1: begin m1 = 1'b1; mreq = 1'b1; rd = 1'b1; strobe = 1'b1; end
                4'd2: begin rfsh = 1'b1; mreq = 1'b1; end
                4'd3: rfsh = 1'b1;
                default: ;
            endcase
            T_MR: if (tc == 4'd1) begin mreq = 1'b1; rd = 1'b1; strobe = 1'b1; end
            T_MW: if (tc == 4'd1) begin mreq = 1'b1; wr = 1'b1; strobe = 1'b1; end
            T_IOR: if (tc == 4'd2) begin iorq = 1'b1; rd = 1'b1; strobe = 1'b1; end
            T_IOW: if (tc == 4'd2) begin iorq = 1'b1; wr = 1'b1; strobe = 1'b1; end
            T_INTA: case (tc)
                4'd0, 4'd1, 4'd2: m1 = 1'b1;
                4'd3: begin m1 = 1'b1; iorq = 1'b1; strobe = 1'b1; end
                4'd4: begin rfsh = 1'b1; mreq = 1'b1; end
                4'd5: rfsh = 1'b1;
                default: ;
            endcase
            default: ;
        endcase
    end
    assign wait_t = strobe && wait_req;
    assign addr = addr_r;
    assign dout = dout_r;
    assign halt = halt_r;
    assign dbg_pc = pc;
    assign dbg_boundary = (ty == T_FETCH || ty == T_INTA) && tc == 4'd0 && mc == 4'd0 && pfx == P_NONE &&
                          xy == 2'd0 && !ddcb;

    // A bus cycle's T-states before any added internal ones.
    function automatic logic [3:0] base(input logic [2:0] t);
        case (t)
            T_FETCH, T_IOR, T_IOW: base = 4'd4;
            T_MR, T_MW: base = 4'd3;
            T_INTA: base = 4'd6;
            default: base = 4'd0;
        endcase
    endfunction

    // The M-cycle's last T-state. Kept as its added T-states and summed here,
    // from registers, rather than summed at the step: there the sum would
    // follow the whole instruction decode, the slowest path in the core.
    assign tl = base(ty) + ext - 4'd1;

    // ------------------------------------------------------------ the step

    // At the end of each M-cycle, the step runs the instruction on and plans
    // the next M-cycle: its type, address, data and added T-states.
    logic [11:0][7:0] g_n;
    logic [7:0][7:0]  s_n;
    logic [15:0] sp_n, pc_n, wz_n;
    logic [7:0]  ri_n, rr_n, tmp_n, op_n, q_n, n_dout;
    logic        iff1_n, iff2_n, halt_n, p_n, eil_n, fw_n, ddcb_n;
    logic [1:0]  im_n, pfx_n, xy_n, intm_n;
    logic [2:0]  n_ty;
    logic [3:0]  n_ext, n_mc;
    logic [15:0] n_addr;
    logic        fin, fset, ei_now, p_now, take_nmi;

    // Decoded fields.
    logic [7:0]  opc;
    logic [2:0]  y, z;
    logic [1:0]  pp;
    logic [7:0]  ra, rf;
    logic [15:0] bc, de, hl, hlx, ea, rp, rp2, bc_dec;
    logic        cond;
    logic [15:0] r8w, r16w;  // scratch ALU results
    logic [23:0] r24w;
    // One of each arithmetic unit, shared by every instruction that needs it.
    logic [15:0] alu_r, idr, cbr;  // the 8-bit ALU's, INC/DEC's and the CB unit's {result, flags}
    logic [23:0] a16_r;            // ADD/ADC/SBC HL's
    logic [2:0]  alu_sel;
    logic [7:0]  alu_a, alu_v, id_v;
    // Kept as a net: without it GowinSynthesis 1.9.11.03 built the CB unit's result once for the
    // bus write (CB (HL), DD CB), where a register operand never reaches it, and then wrote that
    // into the register for CB r: RLC, RL, SLA and SLL r lost the register's bit 0 (testroms/sms/cb).
    logic [7:0]  cb_v /* synthesis syn_keep = 1 */;
    logic [4:0]  cb_o;
    logic [1:0]  cb_xy;
    logic [15:0] ixd, pcrel, pc1, wz_pm, nn, nn_inc, rp_pm, bcx, bcx_pm, hl_pm, de_pm,
                 hlx_inc, pc_m1, ndl_inc;
    logic [7:0]  b_dec;
    logic        blk, sp_up;
    logic [15:0] sp_pm;
    // Register writes by index, applied after the step.
    logic        w8_en, w16_en, w16_af;
    logic [3:0]  w8_idx;
    logic [7:0]  w8_v;
    logic [1:0]  w16_sel;
    logic [15:0] w16_v;
    logic [3:0]  rxy, rxz;
    logic [7:0]  vz, blk_v, blk_b, blk_l;
    logic [7:0]  blk_o;   // the byte added to the data for H, C and P/V
    logic [2:0]  blk_k;   // their sum's low bits
    logic        blk_c;   // its carry
    logic [2:0]  blk_p;
    logic        blk_rep;
    logic [15:0] pc_back;
    logic [7:0]  t8a, t8b;   // scratch
    logic [2:0]  t3a;
    logic        t1a, t1b;

    `define GO(t, a, e) begin n_ty = (t); n_addr = (a); n_ext = (e); end
    `define IDLE(e) begin n_ty = T_NONE; n_ext = (e); end
    `define RDPC(e) begin n_ty = T_MR; n_addr = pc; n_ext = (e); pc_n = pc1; end
    `define WRITE(a, d, e) begin n_ty = T_MW; n_addr = (a); n_dout = (d); n_ext = (e); end
    `define SETF(v) begin g_n[RF] = (v); fset = 1'b1; end
    `define NEXT_M1 begin n_ty = T_FETCH; n_addr = pc; n_ext = 4'd0; n_mc = 4'd0; end
    `define W8(i, v) begin w8_en = 1'b1; w8_idx = (i); w8_v = (v); end
    `define W16(sel, af, v) begin w16_en = 1'b1; w16_sel = (sel); w16_af = (af); w16_v = (v); end

    always_comb begin
        // Fields and register views.
        opc = opc_r;  // mc == 0 ? dl : op, from its own register: a mux there began the slowest paths
        y = opc[5:3];
        z = opc[2:0];
        pp = opc[5:4];
        ra = g[RA];
        rf = g[RF];
        bc = {g[RB], g[RC]};
        de = {g[RD], g[RE]};
        hl = {g[RH], g[RL]};
        hlx = xy == 2'd1 ? {g[XH], g[XL]} : xy == 2'd2 ? {g[YH], g[YL]} : hl;
        ea = xy != 2'd0 ? wz : hl;
        case (pp)
            2'd0: rp = bc;
            2'd1: rp = de;
            2'd2: rp = hlx;
            default: rp = sp;
        endcase
        rp2 = pp == 2'd3 ? {ra, rf} : rp;
        blk = pfx == P_ED && opc[7:5] == 3'b101 && !opc[2];  // LDI ... OTDR
        rxy = rx(y, xy);
        rxz = rx(z, xy);
        vz = g[rxz];
        // Condition codes NZ Z NC C PO PE P M, by y (JR's are y - 4).
        case (opc[7:6] == 2'd0 ? 2'd0 : y[2:1])
            2'd0: cond = y[1] ? rf[0] : rf[6];
            2'd1: cond = rf[0];
            2'd2: cond = rf[2];
            default: cond = rf[7];
        endcase
        cond = cond ^ ~y[0];
        pc_back = pc - 16'd2;  // a block instruction's repeat
        // PC + 1: the fetch's step past its opcode (in its read T-state) and RDPC's;
        // PC - 1 for a repeating block instruction's WZ (never at step 0, a fetch's).
        pc1 = pc + (blk && mc != 4'd0 ? 16'hFFFF : 16'h0001);
        pc_m1 = pc1;
        ixd = hlx + sext(dl);  // (IX+d)
        pcrel = pc + sext(dl);
        // Pops (11-12, POP, EX (SP),HL) count SP up; pushes count it down.
        sp_up = mc >= 4'd8 ? mc == 4'd11 || mc == 4'd12 : opc[7:6] == 2'd3 && !z[2] && z[0];
        sp_pm = sp + (sp_up ? 16'h0001 : 16'hFFFF);
        wz_pm = wz + {{15{pfx == P_ED && y[0]}}, 1'b1};
        nn = {dl, tmp};
        nn_inc = nn + 16'd1;
        // INC rr and DEC rr; DE's step in LDI and LDD.
        rp_pm = (blk ? de : rp) + {{15{blk ? y[0] : opc[3]}}, 1'b1};
        bcx = pfx == P_NONE && y[1] ? de : bc;
        // (BC) and (DE)'s WZ, IN r,(C)'s and OUT (C),r's, INI's and OUTI's, and BC's
        // count down in LDI and CPI.
        bcx_pm = bcx + {{15{blk && (!z[1] || y[0])}}, 1'b1};
        hl_pm = hl + {{15{y[0]}}, 1'b1};
        de_pm = rp_pm;
        hlx_inc = hlx + 16'd1;
        ndl_inc = {ra, dl} + 16'd1;
        b_dec = g[RB] - 8'd1;
        bc_dec = bcx_pm;
        // The 8-bit ALU: A op r, (HL) or n; NEG is 0 - A.
        alu_sel = pfx != P_ED ? y : blk ? 3'd7 : 3'd2;  // NEG is SUB from 0; CPI is CP (HL)
        alu_a = pfx == P_ED && !blk ? 8'd0 : ra;
        alu_v = pfx != P_ED ? (z == 3'd6 ? dl : vz) : blk ? dl : ra;
        alu_r = alu8(alu_sel, alu_a, alu_v, rf[0]);
        id_v = y == 3'd6 ? dl : g[rxy];
        idr = incdec(z[0], id_v, rf[0]);
        // The CB unit, which also rotates A for RLCA, RRCA, RLA and RRA.
        cb_o = pfx == P_NONE ? {3'b000, y[1:0]} : opc[7:3];
        cb_v = pfx == P_NONE ? ra : mc == 4'd0 && !ddcb ? g[z] : dl;
        cb_xy = mc == 4'd0 && !ddcb ? {g[z][5], g[z][3]} : {wz[13], wz[11]};
        cbr = cbop(cb_o, cb_v, rf, cb_xy);
        a16_r = alu16(pfx == P_ED && !opc[3], pfx == P_ED, hlx, rp, {rf[7:6], rf[2], rf[0]});

        g_n = g; s_n = s; sp_n = sp; pc_n = pc; wz_n = wz; ri_n = ri_; rr_n = rr;
        iff1_n = iff1; iff2_n = iff2; im_n = im; halt_n = halt_r;
        op_n = opc;
        pfx_n = pfx; xy_n = xy; ddcb_n = ddcb; tmp_n = tmp; intm_n = intm;
        q_n = q; p_n = p; eil_n = eil; fw_n = fw;
        n_ty = T_NONE; n_addr = addr_r; n_dout = dout_r; n_ext = 4'd1; n_mc = mc + 4'd1;
        fin = 1'b0; fset = 1'b0; ei_now = 1'b0; p_now = 1'b0; take_nmi = 1'b0;
        r8w = 16'd0; r16w = 16'd0; r24w = 24'd0;
        w8_en = 1'b0; w8_idx = 4'd0; w8_v = 8'd0; w16_en = 1'b0; w16_sel = 2'd0; w16_af = 1'b0; w16_v = 16'd0;
        t8a = 8'd0; t8b = 8'd0; t3a = 3'd0; t1a = 1'b0; t1b = 1'b0;
        blk_v = 8'd0; blk_b = 8'd0; blk_l = 8'd0; blk_o = 8'd0; blk_k = 3'd0; blk_c = 1'b0; blk_p = 3'd0; blk_rep = 1'b0;

        if (mc >= 4'd8) begin
            // Shared steps: push PC and jump to WZ (8-10), pop PC (11-12), IM 2's vector (13-14).
            case (mc)
                4'd8: begin sp_n = sp_pm; `WRITE(sp_pm, pc[15:8], 4'd0) end
                4'd9: begin sp_n = sp_pm; `WRITE(sp_pm, pc[7:0], 4'd0) end
                4'd10: if (intm == I_INT && im == 2'd2) begin
                    wz_n = {ri_, tmp};
                    `GO(T_MR, {ri_, tmp}, 4'd0)
                    n_mc = 4'd13;
                end else begin
                    pc_n = wz; fin = 1'b1;
                end
                4'd11: begin tmp_n = dl; sp_n = sp_pm; `GO(T_MR, sp_pm, 4'd0) end
                4'd12: begin sp_n = sp_pm; pc_n = {dl, tmp}; wz_n = {dl, tmp}; fin = 1'b1; end
                4'd13: begin tmp_n = dl; `GO(T_MR, wz_pm, 4'd0) end
                default: begin pc_n = {dl, tmp}; wz_n = {dl, tmp}; fin = 1'b1; end
            endcase
        end else if (intm == I_NMI) begin
            // The fetch's opcode is dropped; one internal T-state, then RST $66's push.
            wz_n = 16'h0066;
            `IDLE(4'd1)
            n_mc = 4'd8;
        end else if (intm == I_INT && im != 2'd0) begin
            // IM 1: a call to $0038; IM 2: the push, then the vector at I:byte.
            wz_n = 16'h0038;
            tmp_n = dl;
            `IDLE(4'd1)
            n_mc = 4'd8;
        end else if (halt_r && mc == 4'd0) begin
            fin = 1'b1;  // a halt's dropped fetch
        end else if (pfx == P_NONE) begin
            case (opc[7:6])
                2'd0: case (z)
                    3'd0: case (y)
                        3'd0: fin = 1'b1;  // NOP
                        3'd1: begin  // EX AF,AF'
                            g_n[RA] = s[7]; g_n[RF] = s[6]; s_n[7] = ra; s_n[6] = rf;
                            fin = 1'b1;
                        end
                        3'd2: case (mc)  // DJNZ d
                            4'd0: begin g_n[RB] = b_dec; `IDLE(4'd1) end
                            4'd1: `RDPC(g[RB] != 8'd0 ? 4'd5 : 4'd0)
                            default: begin
                                if (g[RB] != 8'd0) begin pc_n = pcrel; wz_n = pcrel; end
                                fin = 1'b1;
                            end
                        endcase
                        default: case (mc)  // JR d, JR cc,d
                            4'd0: `RDPC(y == 3'd3 || cond ? 4'd5 : 4'd0)
                            default: begin
                                if (y == 3'd3 || cond) begin pc_n = pcrel; wz_n = pcrel; end
                                fin = 1'b1;
                            end
                        endcase
                    endcase
                    3'd1: if (!opc[3]) begin  // LD rr,nn
                        case (mc)
                            4'd0: `RDPC(4'd0)
                            4'd1: begin tmp_n = dl; `RDPC(4'd0) end
                            default: begin
                                `W16(pp, 1'b0, nn)
                                fin = 1'b1;
                            end
                        endcase
                    end else begin  // ADD HL,rr
                        case (mc)
                            4'd0: `IDLE(4'd7)
                            default: begin
                                r24w = a16_r;
                                `W16(2'd2, 1'b0, r24w[23:8])
                                `SETF(r24w[7:0])
                                wz_n = hlx_inc;
                                fin = 1'b1;
                            end
                        endcase
                    end
                    3'd2: case (y)
                        3'd0, 3'd2: case (mc)  // LD (BC),A; LD (DE),A
                            4'd0: begin
                                `WRITE(bcx, ra, 4'd0)
                                wz_n = {ra, bcx_pm[7:0]};
                            end
                            default: fin = 1'b1;
                        endcase
                        3'd1, 3'd3: case (mc)  // LD A,(BC); LD A,(DE)
                            4'd0: begin `GO(T_MR, bcx, 4'd0) wz_n = bcx_pm; end
                            default: begin g_n[RA] = dl; fin = 1'b1; end
                        endcase
                        default: case (mc)  // LD (nn),HL; LD HL,(nn); LD (nn),A; LD A,(nn)
                            4'd0: `RDPC(4'd0)
                            4'd1: begin tmp_n = dl; `RDPC(4'd0) end
                            4'd2: case (y)
                                3'd4: begin `WRITE({dl, tmp}, g[rx(3'd5, xy)], 4'd0) wz_n = nn_inc; end
                                3'd5, 3'd7: begin `GO(T_MR, {dl, tmp}, 4'd0) wz_n = nn_inc; end
                                default: begin `WRITE({dl, tmp}, ra, 4'd0) wz_n = {ra, nn_inc[7:0]}; end
                            endcase
                            4'd3: case (y)
                                3'd4: `WRITE(wz, g[rx(3'd4, xy)], 4'd0)
                                3'd5: begin tmp_n = dl; `GO(T_MR, wz, 4'd0) end
                                3'd7: begin g_n[RA] = dl; fin = 1'b1; end
                                default: fin = 1'b1;
                            endcase
                            default: begin
                                if (y == 3'd5) `W16(2'd2, 1'b0, nn)
                                fin = 1'b1;
                            end
                        endcase
                    endcase
                    3'd3: case (mc)  // INC rr, DEC rr
                        4'd0: `IDLE(4'd2)
                        default: begin
                            r16w = rp_pm;
                            `W16(pp, 1'b0, r16w)
                            fin = 1'b1;
                        end
                    endcase
                    3'd4, 3'd5: if (y != 3'd6) begin  // INC r, DEC r
                        r8w = idr;
                        `W8(rxy, r8w[15:8])
                        `SETF(r8w[7:0])
                        fin = 1'b1;
                    end else begin  // INC (HL), DEC (HL)
                        case (mc)
                            4'd0: if (xy != 2'd0) `RDPC(4'd5)
                                  else begin `GO(T_MR, hl, 4'd1) n_mc = 4'd2; end
                            4'd1: begin wz_n = ixd; `GO(T_MR, ixd, 4'd1) end
                            4'd2: begin
                                r8w = idr;
                                `WRITE(ea, r8w[15:8], 4'd0)
                                `SETF(r8w[7:0])
                            end
                            default: fin = 1'b1;
                        endcase
                    end
                    3'd6: if (y != 3'd6) begin  // LD r,n
                        case (mc)
                            4'd0: `RDPC(4'd0)
                            default: begin `W8(rxy, dl) fin = 1'b1; end
                        endcase
                    end else begin  // LD (HL),n
                        case (mc)
                            4'd0: begin `RDPC(4'd0) if (xy == 2'd0) n_mc = 4'd2; end
                            4'd1: begin wz_n = ixd; `RDPC(4'd2) end
                            4'd2: `WRITE(ea, dl, 4'd0)
                            default: fin = 1'b1;
                        endcase
                    end
                    default: begin  // RLCA RRCA RLA RRA DAA CPL SCF CCF
                        case (y)
                            3'd4: begin  // DAA
                                if (rf[4] || ra[3:0] > 4'd9) t8a[3:0] = 4'h6;
                                if (rf[0] || ra > 8'h99) begin t8a[7:4] = 4'h6; t1a = 1'b1; end
                                else t1a = 1'b0;
                                t8b = rf[1] ? ra - t8a : ra + t8a;
                                t1b = rf[1] ? rf[4] && ra[3:0] < 4'd6 : ra[3:0] > 4'd9;
                                g_n[RA] = t8b;
                                `SETF({t8b[7], t8b == 8'd0, t8b[5], t1b, t8b[3], ~^t8b, rf[1], t1a})
                            end
                            3'd5: begin
                                g_n[RA] = ~ra;
                                `SETF({rf[7:6], ~ra[5], 1'b1, ~ra[3], rf[2], 1'b1, rf[0]})
                            end
                            3'd6, 3'd7: begin  // SCF, CCF: X and Y from (Q ^ F) | A
                                t8a = (q ^ rf) | ra;
                                `SETF({rf[7:6], t8a[5], y[0] ? rf[0] : 1'b0, t8a[3], rf[2], 1'b0, y[0] ? ~rf[0] : 1'b1})
                            end
                            default: begin
                                g_n[RA] = cbr[15:8];
                                `SETF({rf[7:6], cbr[13], 1'b0, cbr[11], rf[2], 1'b0, cbr[0]})
                            end
                        endcase
                        fin = 1'b1;
                    end
                endcase
                2'd1: if (opc == 8'h76) begin  // HALT
                    halt_n = 1'b1;
                    fin = 1'b1;
                end else if (z == 3'd6 || y == 3'd6) begin  // LD r,(HL); LD (HL),r
                    case (mc)
                        4'd0: if (xy != 2'd0) `RDPC(4'd5)
                              else begin
                                  if (z == 3'd6) `GO(T_MR, hl, 4'd0) else `WRITE(hl, g[z], 4'd0)
                                  n_mc = 4'd2;
                              end
                        4'd1: begin
                            wz_n = ixd;
                            if (z == 3'd6) `GO(T_MR, ixd, 4'd0) else `WRITE(ixd, g[z], 4'd0)
                        end
                        default: begin
                            if (z == 3'd6) `W8({1'b0, y}, dl)
                            fin = 1'b1;
                        end
                    endcase
                end else begin  // LD r,r'
                    `W8(rxy, vz)
                    fin = 1'b1;
                end
                2'd2: if (z != 3'd6) begin  // ALU A,r
                    r8w = alu_r;
                    if (alu_sel != 3'd7) g_n[RA] = r8w[15:8];
                    `SETF(r8w[7:0])
                    fin = 1'b1;
                end else begin  // ALU A,(HL)
                    case (mc)
                        4'd0: if (xy != 2'd0) `RDPC(4'd5)
                              else begin `GO(T_MR, hl, 4'd0) n_mc = 4'd2; end
                        4'd1: begin wz_n = ixd; `GO(T_MR, ixd, 4'd0) end
                        default: begin
                            r8w = alu_r;
                            if (alu_sel != 3'd7) g_n[RA] = r8w[15:8];
                            `SETF(r8w[7:0])
                            fin = 1'b1;
                        end
                    endcase
                end
                default: case (z)
                    3'd0: case (mc)  // RET cc
                        4'd0: `IDLE(4'd1)
                        default: if (cond) begin `GO(T_MR, sp, 4'd0) n_mc = 4'd11; end
                                 else fin = 1'b1;
                    endcase
                    3'd1: if (!opc[3]) begin  // POP rr
                        case (mc)
                            4'd0: `GO(T_MR, sp, 4'd0)
                            4'd1: begin tmp_n = dl; sp_n = sp_pm; `GO(T_MR, sp_pm, 4'd0) end
                            default: begin
                                sp_n = sp_pm;
                                `W16(pp, 1'b1, nn)
                                fin = 1'b1;
                            end
                        endcase
                    end else begin
                        case (pp)
                            2'd0: begin `GO(T_MR, sp, 4'd0) n_mc = 4'd11; end  // RET
                            2'd1: begin  // EXX
                                for (int k = 0; k < 6; k++) begin g_n[k] = s[k]; s_n[k] = g[k]; end
                                fin = 1'b1;
                            end
                            2'd2: begin pc_n = hlx; fin = 1'b1; end  // JP (HL)
                            default: case (mc)  // LD SP,HL
                                4'd0: `IDLE(4'd2)
                                default: begin sp_n = hlx; fin = 1'b1; end
                            endcase
                        endcase
                    end
                    3'd2, 3'd3: if (z == 3'd2 || y == 3'd0) begin  // JP cc,nn; JP nn
                        case (mc)
                            4'd0: `RDPC(4'd0)
                            4'd1: begin tmp_n = dl; `RDPC(4'd0) end
                            default: begin
                                wz_n = {dl, tmp};
                                if (z == 3'd3 || cond) pc_n = {dl, tmp};
                                fin = 1'b1;
                            end
                        endcase
                    end else begin
                        case (y)
                            3'd1: begin  // CB prefix
                                pfx_n = P_CB;
                                if (xy != 2'd0) begin ddcb_n = 1'b1; `RDPC(4'd0) n_mc = 4'd1; end
                                else `NEXT_M1
                            end
                            3'd2, 3'd3: case (mc)  // OUT (n),A; IN A,(n)
                                4'd0: `RDPC(4'd0)
                                4'd1: if (y == 3'd2) begin
                                    `GO(T_IOW, {ra, dl}, 4'd0)
                                    n_dout = ra;
                                    wz_n = {ra, ndl_inc[7:0]};
                                end else begin
                                    `GO(T_IOR, {ra, dl}, 4'd0)
                                    wz_n = ndl_inc;
                                end
                                default: begin
                                    if (y == 3'd3) g_n[RA] = dl;
                                    fin = 1'b1;
                                end
                            endcase
                            3'd4: case (mc)  // EX (SP),HL
                                4'd0: `GO(T_MR, sp, 4'd0)
                                4'd1: begin tmp_n = dl; `GO(T_MR, sp_pm, 4'd1) end
                                4'd2: begin wz_n = {dl, tmp}; `WRITE(sp_pm, g[rx(3'd4, xy)], 4'd0) end
                                4'd3: `WRITE(sp, g[rx(3'd5, xy)], 4'd2)
                                default: begin
                                    `W16(2'd2, 1'b0, wz)
                                    fin = 1'b1;
                                end
                            endcase
                            3'd5: begin  // EX DE,HL (never IX or IY)
                                g_n[RD] = g[RH]; g_n[RE] = g[RL]; g_n[RH] = g[RD]; g_n[RL] = g[RE];
                                fin = 1'b1;
                            end
                            3'd6: begin iff1_n = 1'b0; iff2_n = 1'b0; fin = 1'b1; end  // DI
                            default: begin iff1_n = 1'b1; iff2_n = 1'b1; ei_now = 1'b1; fin = 1'b1; end  // EI
                        endcase
                    end
                    3'd4: case (mc)  // CALL cc,nn
                        4'd0: `RDPC(4'd0)
                        4'd1: begin tmp_n = dl; `RDPC(cond ? 4'd1 : 4'd0) end
                        default: begin
                            wz_n = {dl, tmp};
                            if (cond) begin sp_n = sp_pm; `WRITE(sp_pm, pc[15:8], 4'd0) n_mc = 4'd9; end
                            else fin = 1'b1;
                        end
                    endcase
                    3'd5: if (!opc[3]) begin  // PUSH rr
                        case (mc)
                            4'd0: `IDLE(4'd1)
                            4'd1: begin sp_n = sp_pm; `WRITE(sp_pm, rp2[15:8], 4'd0) end
                            4'd2: begin sp_n = sp_pm; `WRITE(sp_pm, rp2[7:0], 4'd0) end
                            default: fin = 1'b1;
                        endcase
                    end else begin
                        case (pp)
                            2'd0: case (mc)  // CALL nn
                                4'd0: `RDPC(4'd0)
                                4'd1: begin tmp_n = dl; `RDPC(4'd1) end
                                default: begin
                                    wz_n = {dl, tmp};
                                    sp_n = sp_pm;
                                    `WRITE(sp_pm, pc[15:8], 4'd0)
                                    n_mc = 4'd9;
                                end
                            endcase
                            // DD and FD end an "instruction" of their own as far as Q goes.
                            2'd1: begin xy_n = 2'd1; q_n = 8'd0; `NEXT_M1 end  // DD
                            2'd2: begin pfx_n = P_ED; xy_n = 2'd0; `NEXT_M1 end  // ED
                            default: begin xy_n = 2'd2; q_n = 8'd0; `NEXT_M1 end  // FD
                        endcase
                    end
                    3'd6: case (mc)  // ALU A,n
                        4'd0: `RDPC(4'd0)
                        default: begin
                            r8w = alu_r;
                            if (alu_sel != 3'd7) g_n[RA] = r8w[15:8];
                            `SETF(r8w[7:0])
                            fin = 1'b1;
                        end
                    endcase
                    default: begin  // RST p
                        wz_n = {10'd0, y, 3'd0};
                        `IDLE(4'd1)
                        n_mc = 4'd8;
                    end
                endcase
            endcase
        end else if (pfx == P_CB) begin
            if (ddcb) begin
                // DD CB d op: d, then op (2 T-states added), then (IX+d).
                case (mc)
                    4'd1: begin wz_n = ixd; `RDPC(4'd2) end
                    4'd2: begin op_n = dl; `GO(T_MR, wz, 4'd1) end
                    4'd3: begin
                        r8w = cbr;
                        if (!op[7]) `SETF(r8w[7:0])
                        if (op[7:6] == 2'd1) fin = 1'b1;
                        else begin
                            `WRITE(wz, r8w[15:8], 4'd0)
                            if (z != 3'd6) `W8({1'b0, z}, r8w[15:8])  // also into a register
                        end
                    end
                    default: fin = 1'b1;
                endcase
            end else if (z != 3'd6) begin
                r8w = cbr;
                `W8({1'b0, z}, r8w[15:8])
                if (opc[7:6] != 2'd2 && opc[7:6] != 2'd3) `SETF(r8w[7:0])
                fin = 1'b1;
            end else begin
                case (mc)
                    4'd0: `GO(T_MR, hl, 4'd1)
                    4'd1: begin
                        r8w = cbr;
                        if (op[7:6] == 2'd1) begin `SETF(r8w[7:0]) fin = 1'b1; end
                        else begin
                            if (op[7:6] == 2'd0) `SETF(r8w[7:0])
                            `WRITE(hl, r8w[15:8], 4'd0)
                        end
                    end
                    default: fin = 1'b1;
                endcase
            end
        end else begin
            // ED prefix.
            if (opc[7:6] == 2'd1) begin
                case (z)
                    3'd0: case (mc)  // IN r,(C)
                        4'd0: begin `GO(T_IOR, bc, 4'd0) wz_n = bcx_pm; end
                        default: begin
                            if (y != 3'd6) `W8({1'b0, y}, dl)
                            `SETF(szp(dl, ~^dl, rf[0]))
                            fin = 1'b1;
                        end
                    endcase
                    3'd1: case (mc)  // OUT (C),r (OUT (C),0 for y = 6)
                        4'd0: begin `GO(T_IOW, bc, 4'd0) n_dout = y == 3'd6 ? 8'd0 : g[y]; wz_n = bcx_pm; end
                        default: fin = 1'b1;
                    endcase
                    3'd2: case (mc)  // SBC HL,rr; ADC HL,rr
                        4'd0: `IDLE(4'd7)
                        default: begin
                            r24w = a16_r;
                            `W16(2'd2, 1'b0, r24w[23:8])
                            `SETF(r24w[7:0])
                            wz_n = hlx_inc;
                            fin = 1'b1;
                        end
                    endcase
                    3'd3: case (mc)  // LD (nn),rr; LD rr,(nn)
                        4'd0: `RDPC(4'd0)
                        4'd1: begin tmp_n = dl; `RDPC(4'd0) end
                        4'd2: begin
                            wz_n = nn_inc;
                            if (opc[3]) `GO(T_MR, {dl, tmp}, 4'd0) else `WRITE({dl, tmp}, rp[7:0], 4'd0)
                        end
                        4'd3: if (opc[3]) begin tmp_n = dl; `GO(T_MR, wz, 4'd0) end
                              else `WRITE(wz, rp[15:8], 4'd0)
                        default: begin
                            if (opc[3]) `W16(pp, 1'b0, nn)
                            fin = 1'b1;
                        end
                    endcase
                    3'd4: begin  // NEG
                        r8w = alu_r;
                        if (alu_sel != 3'd7) g_n[RA] = r8w[15:8];
                        `SETF(r8w[7:0])
                        fin = 1'b1;
                    end
                    3'd5: begin  // RETN, RETI
                        iff1_n = iff2;
                        `GO(T_MR, sp, 4'd0)
                        n_mc = 4'd11;
                    end
                    3'd6: begin  // IM 0, 1, 2 (0 for $4E $6E as well)
                        im_n = y[1:0] == 2'd2 ? 2'd1 : y[1:0] == 2'd3 ? 2'd2 : 2'd0;
                        fin = 1'b1;
                    end
                    default: case (y)
                        3'd4, 3'd5: case (mc)  // RRD, RLD
                            4'd0: `GO(T_MR, hl, 4'd4)
                            4'd1: begin
                                if (y[0]) begin
                                    `WRITE(hl, {dl[3:0], ra[3:0]}, 4'd0)
                                    g_n[RA] = {ra[7:4], dl[7:4]};
                                    `SETF(szp({ra[7:4], dl[7:4]}, ~^{ra[7:4], dl[7:4]}, rf[0]))
                                end else begin
                                    `WRITE(hl, {ra[3:0], dl[7:4]}, 4'd0)
                                    g_n[RA] = {ra[7:4], dl[3:0]};
                                    `SETF(szp({ra[7:4], dl[3:0]}, ~^{ra[7:4], dl[3:0]}, rf[0]))
                                end
                                wz_n = hlx_inc;
                            end
                            default: fin = 1'b1;
                        endcase
                        3'd6, 3'd7: fin = 1'b1;
                        default: case (mc)  // LD I,A; LD R,A; LD A,I; LD A,R
                            4'd0: `IDLE(4'd1)
                            default: begin
                                case (y[1:0])
                                    2'd0: ri_n = ra;
                                    2'd1: rr_n = ra;
                                    2'd2: begin g_n[RA] = ri_; `SETF(szp(ri_, iff2, rf[0])) p_now = 1'b1; end
                                    default: begin g_n[RA] = rr; `SETF(szp(rr, iff2, rf[0])) p_now = 1'b1; end
                                endcase
                                fin = 1'b1;
                            end
                        endcase
                    endcase
                endcase
            end else if (opc[7:5] == 3'b101 && !opc[2]) begin
                // Block instructions: y[0] counts down, y[1] repeats.
                case (z)
                    3'd0: case (mc)  // LDI LDD LDIR LDDR
                        4'd0: `GO(T_MR, hl, 4'd0)
                        4'd1: `WRITE(de, dl, y[1] && bc != 16'd1 ? 4'd7 : 4'd2)
                        default: begin
                            t8a = ra + dl;
                            {g_n[RH], g_n[RL]} = hl_pm;
                            {g_n[RD], g_n[RE]} = de_pm;
                            {g_n[RB], g_n[RC]} = bc_dec;
                            blk_rep = y[1] && bc_dec != 16'd0;
                            if (blk_rep) begin
                                pc_n = pc_back; wz_n = pc_m1;
                                `SETF({rf[7:6], pc_back[13], 1'b0, pc_back[11], 1'b1, 1'b0, rf[0]})
                            end else
                                `SETF({rf[7:6], t8a[1], 1'b0, t8a[3], bc_dec != 16'd0, 1'b0, rf[0]})
                            fin = 1'b1;
                        end
                    endcase
                    3'd1: case (mc)  // CPI CPD CPIR CPDR
                        4'd0: `GO(T_MR, hl, 4'd5)
                        4'd1: begin
                            t8a = alu_r[15:8];
                            t1a = alu_r[4];
                            t8b = t8a - {7'd0, t1a};
                            {g_n[RH], g_n[RL]} = hl_pm;
                            {g_n[RB], g_n[RC]} = bc_dec;
                            wz_n = wz_pm;
                            blk_rep = y[1] && bc_dec != 16'd0 && t8a != 8'd0;
                            if (blk_rep) begin
                                pc_n = pc_back; wz_n = pc_m1;
                                `SETF({t8a[7], 1'b0, pc_back[13], t1a, pc_back[11], 1'b1, 1'b1, rf[0]})
                                `IDLE(4'd5)
                            end else begin
                                `SETF({t8a[7], t8a == 8'd0, t8b[1], t1a, t8b[3], bc_dec != 16'd0, 1'b1, rf[0]})
                                fin = 1'b1;
                            end
                        end
                        default: fin = 1'b1;
                    endcase
                    default: case (mc)  // INI IND INIR INDR; OUTI OUTD OTIR OTDR
                        4'd0: `IDLE(4'd1)
                        // B counts down once the byte is in hand: INI's port is BC before it,
                        // OUTI's after it.
                        4'd1: if (!z[0]) begin
                            `GO(T_IOR, bc, 4'd0)
                            wz_n = bcx_pm;
                        end else begin
                            g_n[RB] = b_dec;
                            `GO(T_MR, hl, 4'd0)
                        end
                        4'd2: if (!z[0]) begin g_n[RB] = b_dec; `WRITE(hl, dl, 4'd0) end
                              else begin `GO(T_IOW, bc, 4'd0) n_dout = dl; wz_n = bcx_pm; end
                        4'd3: begin
                            blk_v = dl;
                            blk_b = g[RB];
                            {g_n[RH], g_n[RL]} = hl_pm;
                            blk_l = hl_pm[7:0];
                            blk_o = z[0] ? blk_l : bcx_pm[7:0];  // L after its step, or C +/- 1
                            blk_k = blk_v[2:0] + blk_o[2:0];
                            blk_c = {1'b0, blk_v} + {1'b0, blk_o} > 9'd255;
                            // P/V: the parity of B's bits 7-3 and (k & 7) ^ B's bits 2-0; a
                            // repeat folds in B's low bits once more, moved by the carry.
                            blk_p = blk_k ^ blk_b[2:0];
                            blk_rep = y[1] && blk_b != 8'd0;
                            if (blk_rep) begin
                                t3a = blk_b[2:0];
                                t1a = 1'b0;
                                if (blk_c) begin
                                    if (blk_v[7]) begin t1a = blk_b[3:0] == 4'h0; t3a = blk_b[2:0] - 3'd1; end
                                    else begin t1a = blk_b[3:0] == 4'hF; t3a = blk_b[2:0] + 3'd1; end
                                end
                                pc_n = pc_back; wz_n = pc_m1;
                                `SETF({blk_b[7], 1'b0, pc_back[13], t1a, pc_back[11], ~^{blk_b[7:3], blk_p ^ t3a},
                                       blk_v[7], blk_c})
                                `IDLE(4'd5)
                            end else begin
                                `SETF({blk_b[7], blk_b == 8'd0, blk_b[5], blk_c, blk_b[3], ~^{blk_b[7:3], blk_p},
                                       blk_v[7], blk_c})
                                fin = 1'b1;
                            end
                        end
                        default: fin = 1'b1;
                    endcase
                endcase
            end else begin
                fin = 1'b1;  // the other ED opcodes: 8 T-states, nothing done
            end
        end

        if (w8_en) g_n[w8_idx] = w8_v;
        if (w16_en) case (w16_sel)
            2'd0: {g_n[RB], g_n[RC]} = w16_v;
            2'd1: {g_n[RD], g_n[RE]} = w16_v;
            2'd2: case (xy)
                2'd1: {g_n[XH], g_n[XL]} = w16_v;
                2'd2: {g_n[YH], g_n[YL]} = w16_v;
                default: {g_n[RH], g_n[RL]} = w16_v;
            endcase
            default: if (w16_af) {g_n[RA], g_n[RF]} = w16_v; else sp_n = w16_v;
        endcase

        // An instruction's end: an NMI, an interrupt, or the next opcode's fetch.
        if (fin) begin
            eil_n = ei_now;
            p_n = p_now;
            q_n = (fw || fset) ? g_n[RF] : 8'd0;
            fw_n = 1'b0;
            pfx_n = P_NONE; xy_n = 2'd0; ddcb_n = 1'b0;
            n_mc = 4'd0;
            n_ext = 4'd0;
            n_addr = pc_n;
            if (nmi_pend) begin
                take_nmi = 1'b1;
                intm_n = I_NMI; n_ty = T_FETCH;
                halt_n = 1'b0; iff1_n = 1'b0;
            end else if (irq && iff1_n && !ei_now) begin
                intm_n = I_INT; n_ty = T_INTA;
                halt_n = 1'b0; iff1_n = 1'b0; iff2_n = 1'b0;
                if (p_now) g_n[RF][2] = 1'b0;
            end else begin
                intm_n = I_NONE; n_ty = T_FETCH;
            end
        end else begin
            fw_n = fw || fset;
        end
    end

    `undef GO
    `undef IDLE
    `undef RDPC
    `undef WRITE
    `undef SETF
    `undef NEXT_M1
    `undef W8
    `undef W16

    // ------------------------------------------------------------ registers

    logic step;
    logic [7:0] dl_nx;  // dl after this clock
    assign dl_nx = strobe && !wr ? din : dl;
    assign step = ce && !wait_t && tc == tl;

    always_ff @(posedge clk) begin
        if (rst) begin
            g <= '1;  // AF and the rest $FFFF, as the chip is usually found
            s <= '1;
            sp <= rst_sp; pc <= 16'h0000; wz <= 16'h0000;
            ri_ <= 8'd0; rr <= 8'd0;
            iff1 <= 1'b0; iff2 <= 1'b0; im <= 2'd0;
            q <= 8'd0; p <= 1'b0; eil <= 1'b0; halt_r <= 1'b0;
            ty <= T_FETCH; tc <= 4'd0; ext <= 4'd0; mc <= 4'd0;
            op <= 8'd0; pfx <= P_NONE; xy <= 2'd0; ddcb <= 1'b0;
            dl <= 8'd0; opc_r <= 8'd0; tmp <= 8'd0; addr_r <= 16'h0000; dout_r <= 8'd0;
            fw <= 1'b0; intm <= I_NONE; nmi_pend <= 1'b0; nmi_prev <= 1'b0;
        end else if (SAVE_STATE && st_we) begin
            case (st_addr)
                4'd0: {g[RA], g[RF], g[RB], g[RC]} <= st_wdata;
                4'd1: {g[RD], g[RE], g[RH], g[RL]} <= st_wdata;
                4'd2: {s[7], s[6], s[0], s[1]} <= st_wdata;
                4'd3: {s[2], s[3], s[4], s[5]} <= st_wdata;
                4'd4: {g[XH], g[XL], g[YH], g[YL]} <= st_wdata;
                4'd5: {sp, pc} <= st_wdata;
                4'd6: {wz, ri_, rr} <= st_wdata;
                4'd7: begin
                    {addr_r, op, dl} <= st_wdata;
                    opc_r <= mc == 4'd0 ? st_wdata[7:0] : st_wdata[15:8];
                end
                4'd8: {tmp, dout_r, q, im, iff1, iff2, p, eil, halt_r, fw} <= st_wdata;
                4'd9: begin
                    {ty, tc, mc, pfx, xy, ddcb, intm, nmi_pend, nmi_prev} <= {st_wdata[23:17], st_wdata[12:0]};
                    ext <= st_wdata[16:13] - base(st_wdata[23:21]) + 4'd1;  // the word holds tl
                    opc_r <= st_wdata[12:9] == 4'd0 ? dl : op;
                end
                default: ;
            endcase
        end else if (ce) begin
            nmi_prev <= nmi;
            if (step && take_nmi) nmi_pend <= 1'b0;
            if (nmi && !nmi_prev) nmi_pend <= 1'b1;
            if (!wait_t) begin
                if (strobe && !wr) dl <= din;
                // opc_r follows dl, op and mc as they change here.
                if (tc == tl) opc_r <= n_mc == 4'd0 ? dl_nx : op_n;
                else if (mc == 4'd0) opc_r <= dl_nx;
                if (ty == T_FETCH && tc == 4'd1 && intm == I_NONE && !halt_r) pc <= pc1;
                if ((ty == T_FETCH && tc == 4'd1) || (ty == T_INTA && tc == 4'd3)) addr_r <= {ri_, rr};
                if ((ty == T_FETCH && tc == 4'd2) || (ty == T_INTA && tc == 4'd4)) rr[6:0] <= rr[6:0] + 7'd1;
                if (tc == tl) begin
                    g <= g_n; s <= s_n; sp <= sp_n; pc <= pc_n; wz <= wz_n; ri_ <= ri_n; rr <= rr_n;
                    iff1 <= iff1_n; iff2 <= iff2_n; im <= im_n; halt_r <= halt_n;
                    q <= q_n; p <= p_n; eil <= eil_n; fw <= fw_n;
                    op <= op_n; pfx <= pfx_n; xy <= xy_n; ddcb <= ddcb_n; tmp <= tmp_n; intm <= intm_n;
                    ty <= n_ty; tc <= 4'd0; ext <= n_ext;
                    addr_r <= n_addr; dout_r <= n_dout; mc <= n_mc;
                end else begin
                    tc <= tc + 4'd1;
                end
            end
        end
    end

    // Save-state reads.
    always_ff @(posedge clk) begin
        if (!SAVE_STATE) st_rdata <= 32'd0;
        else case (st_addr)
            4'd0: st_rdata <= {g[RA], g[RF], g[RB], g[RC]};
            4'd1: st_rdata <= {g[RD], g[RE], g[RH], g[RL]};
            4'd2: st_rdata <= {s[7], s[6], s[0], s[1]};
            4'd3: st_rdata <= {s[2], s[3], s[4], s[5]};
            4'd4: st_rdata <= {g[XH], g[XL], g[YH], g[YL]};
            4'd5: st_rdata <= {sp, pc};
            4'd6: st_rdata <= {wz, ri_, rr};
            4'd7: st_rdata <= {addr_r, op, dl};
            4'd8: st_rdata <= {tmp, dout_r, q, im, iff1, iff2, p, eil, halt_r, fw};
            4'd9: st_rdata <= {8'd0, ty, tc, tl, mc, pfx, xy, ddcb, intm, nmi_pend, nmi_prev};
            default: st_rdata <= 32'd0;
        endcase
    end

endmodule
