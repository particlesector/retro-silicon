// SPDX-License-Identifier: Apache-2.0
#pragma once
// Drives the Verilated cpu_z80 one T-state at a time against a flat 64 KB
// memory and a port space, recording each T-state's bus pins. Registers go in
// and out through the save-state port.

#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <utility>
#include <vector>

#include "Vcpu_z80.h"
#include "verilated.h"

// One T-state's pins, as SingleStepTests write them: the address, and the
// read, write, memory-request and I/O-request strobes (the refresh's memory
// request isn't one).
struct TState {
    uint16_t addr;
    bool rd, wr, mreq, iorq;
    uint8_t data;  // a write's data
    bool m1, rfsh;
};

struct Z80Regs {
    uint8_t a, f, b, c, d, e, h, l;
    uint16_t af_, bc_, de_, hl_;
    uint16_t ix, iy, sp, pc, wz;
    uint8_t i, r, im, q;
    bool iff1, iff2, p, ei, halted;
};

class Z80Bench {
public:
    std::array<uint8_t, 65536> ram{};
    std::function<uint8_t(uint16_t)> port_in = [](uint16_t) { return uint8_t{0xFF}; };
    std::vector<std::pair<uint16_t, uint8_t>> port_out;
    bool irq = false, nmi = false, wait = false;
    uint8_t vector = 0xFF;  // the byte read in an interrupt acknowledge
    uint64_t tstates = 0;

    // rst_sp: the SP the reset sets ($FFFF as the chip resets).
    explicit Z80Bench(uint16_t rst_sp = 0xFFFF)
        : ctx(std::make_unique<VerilatedContext>()), m(std::make_unique<Vcpu_z80>(ctx.get())) {
        m->ce = 0;
        m->rst_sp = rst_sp;
        m->rst = 1;
        clock();
        m->rst = 0;
        drive();
    }

    // Loads every register, at an instruction boundary: the next T-state starts an opcode fetch at PC.
    void set_regs(const Z80Regs& r) {
        put(0, word(r.a, r.f, r.b, r.c));
        put(1, word(r.d, r.e, r.h, r.l));
        put(2, word(r.af_ >> 8, r.af_ & 0xFF, r.bc_ >> 8, r.bc_ & 0xFF));
        put(3, word(r.de_ >> 8, r.de_ & 0xFF, r.hl_ >> 8, r.hl_ & 0xFF));
        put(4, static_cast<uint32_t>(r.ix) << 16 | r.iy);
        put(5, static_cast<uint32_t>(r.sp) << 16 | r.pc);
        put(6, static_cast<uint32_t>(r.wz) << 16 | static_cast<uint32_t>(r.i) << 8 | r.r);
        put(7, static_cast<uint32_t>(r.pc) << 16);
        put(8, static_cast<uint32_t>(r.q) << 8 | static_cast<uint32_t>(r.im & 3) << 6 | r.iff1 << 5 | r.iff2 << 4 |
                   r.p << 3 | r.ei << 2 | r.halted << 1);
        put(9, 3u << 13);  // an opcode fetch, T-state 0 of 0-3, step 0
    }

    Z80Regs regs() {
        uint32_t w[10];
        for (int i = 0; i < 10; i++) w[i] = get(static_cast<uint8_t>(i));
        auto b = [](uint32_t v, int n) { return static_cast<uint8_t>(v >> (24 - 8 * n)); };
        Z80Regs r{};
        r.a = b(w[0], 0); r.f = b(w[0], 1); r.b = b(w[0], 2); r.c = b(w[0], 3);
        r.d = b(w[1], 0); r.e = b(w[1], 1); r.h = b(w[1], 2); r.l = b(w[1], 3);
        r.af_ = static_cast<uint16_t>(w[2] >> 16); r.bc_ = static_cast<uint16_t>(w[2]);
        r.de_ = static_cast<uint16_t>(w[3] >> 16); r.hl_ = static_cast<uint16_t>(w[3]);
        r.ix = static_cast<uint16_t>(w[4] >> 16); r.iy = static_cast<uint16_t>(w[4]);
        r.sp = static_cast<uint16_t>(w[5] >> 16); r.pc = static_cast<uint16_t>(w[5]);
        r.wz = static_cast<uint16_t>(w[6] >> 16); r.i = b(w[6], 2); r.r = b(w[6], 3);
        r.q = static_cast<uint8_t>(w[8] >> 8); r.im = (w[8] >> 6) & 3;
        r.iff1 = w[8] >> 5 & 1; r.iff2 = w[8] >> 4 & 1; r.p = w[8] >> 3 & 1; r.ei = w[8] >> 2 & 1;
        r.halted = w[8] >> 1 & 1;
        return r;
    }

    uint32_t get(uint8_t word) {
        m->st_addr = word;
        clock();
        return m->st_rdata;
    }
    void put(uint8_t word, uint32_t v) {
        m->st_addr = word;
        m->st_wdata = v;
        m->st_we = 1;
        clock();
        m->st_we = 0;
    }

    // Runs one T-state and returns its pins.
    TState tick() {
        drive();
        TState t{m->addr, m->rd != 0, m->wr != 0, m->mreq && !m->rfsh, m->iorq != 0, 0, m->m1 != 0, m->rfsh != 0};
        if (t.rd) {
            m->din = t.iorq ? port_in(t.addr) : ram[t.addr];
            m->eval();
        } else if (t.m1 && t.iorq) {
            m->din = vector;
            m->eval();
        }
        if (t.wr) t.data = m->dout;
        m->ce = 1;
        clock();
        m->ce = 0;
        if (t.wr && !wait) {
            if (t.iorq) port_out.emplace_back(t.addr, t.data);
            else ram[t.addr] = t.data;
        }
        tstates++;
        return t;
    }

    bool boundary() { drive(); return m->dbg_boundary; }
    bool halted() { drive(); return m->halt; }
    uint16_t pc() { drive(); return m->dbg_pc; }

    // Runs to the next instruction boundary (at most `limit` T-states); false if none.
    bool to_boundary(int limit = 100) {
        for (int i = 0; i < limit; i++) {
            tick();
            if (boundary()) return true;
        }
        return false;
    }

    std::unique_ptr<VerilatedContext> ctx;
    std::unique_ptr<Vcpu_z80> m;

private:
    static uint32_t word(unsigned a, unsigned b, unsigned c, unsigned d) {
        return (a & 0xFF) << 24 | (b & 0xFF) << 16 | (c & 0xFF) << 8 | (d & 0xFF);
    }
    void drive() {
        m->irq = irq;
        m->nmi = nmi;
        m->wait_req = wait;
        m->eval();
    }
    void clock() {
        m->clk = 0;
        m->eval();
        m->clk = 1;
        m->eval();
    }
};
