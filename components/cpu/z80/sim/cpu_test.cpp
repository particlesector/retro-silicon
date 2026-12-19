// SPDX-License-Identifier: Apache-2.0
// Hand-written checks of what SingleStepTests can't show: reset, interrupts in
// IM 0, 1 and 2, NMI and RETN, HALT, EI's delay, DI, prefixes holding an
// interrupt off, LD A,I's P/V quirk, WAIT, and the save-state port. The
// behaviour follows Zilog's Z80 user manual (UM0080) and Sean Young's "The
// Undocumented Z80 Documented".
#include <catch2/catch_test_macros.hpp>

#include <initializer_list>
#include <random>
#include <vector>

#include "z80_bench.hpp"

namespace {

constexpr uint16_t kStart = 0x0100;
constexpr uint16_t kStack = 0xD000;

// A bench with `code` at kStart and the registers set there.
struct Program : Z80Bench {
    explicit Program(std::initializer_list<uint8_t> code, bool iff = false, uint8_t im = 1) {
        load(kStart, code);
        Z80Regs r{};
        r.pc = kStart;
        r.sp = kStack;
        r.iff1 = r.iff2 = iff;
        r.im = im;
        set_regs(r);
    }
    void load(uint16_t at, std::initializer_list<uint8_t> bytes) {
        for (uint8_t v : bytes) ram[at++] = v;
    }
    // Runs one instruction (or acknowledge, or halted fetch), from one boundary to the next.
    std::vector<TState> step() {
        std::vector<TState> ts;
        do ts.push_back(tick());
        while (!boundary() && ts.size() < 40);
        return ts;
    }
    uint16_t pushed() {
        uint16_t sp = regs().sp;
        return static_cast<uint16_t>(ram[sp] | ram[static_cast<uint16_t>(sp + 1)] << 8);
    }
};

} // namespace

TEST_CASE("Z80 starts at $0000 after reset, interrupts off, IM 0") {
    Z80Bench b;
    REQUIRE(b.boundary());
    auto r = b.regs();
    CHECK(r.pc == 0x0000);
    CHECK(!r.iff1);
    CHECK(!r.iff2);
    CHECK(r.im == 0);
    CHECK(r.i == 0);
    CHECK(r.r == 0);
    CHECK(r.sp == 0xFFFF);
    TState t = b.tick();
    CHECK(t.addr == 0x0000);
    CHECK(t.m1);
}

TEST_CASE("Z80 reset sets SP from rst_sp (a system's start, as the Game Gear's $DFF0)") {
    Z80Bench b(0xDFF0);
    REQUIRE(b.boundary());
    CHECK(b.regs().sp == 0xDFF0);
    CHECK(b.regs().pc == 0x0000);
}

TEST_CASE("Z80 IM 1: EI's delay, then a 13 T-state acknowledge and a call to $0038") {
    Program b({0xFB, 0x00, 0x00, 0x00}, false, 1);  // EI; NOP; NOP
    b.irq = true;
    CHECK(b.step().size() == 4);  // EI: no interrupt straight after it
    CHECK(b.step().size() == 4);  // the NOP after it runs
    auto ts = b.step();
    REQUIRE(ts.size() == 13);
    // The acknowledge: M1 with IORQ in its fourth T-state, no memory read, PC on the bus.
    CHECK(ts[0].addr == kStart + 2);
    CHECK(ts[0].m1);
    CHECK(!ts[1].rd);
    CHECK(ts[3].m1);
    CHECK(ts[3].iorq);
    CHECK(ts[4].rfsh);
    auto r = b.regs();
    CHECK(r.pc == 0x0038);
    CHECK(r.sp == kStack - 2);
    CHECK(b.pushed() == kStart + 2);
    CHECK(!r.iff1);
    CHECK(!r.iff2);
}

TEST_CASE("Z80 IM 2: the vector at I:byte, 19 T-states") {
    Program b({0x00}, true, 2);
    Z80Regs r = b.regs();
    r.i = 0x80;
    b.set_regs(r);
    b.vector = 0xFE;
    b.load(0x80FE, {0x34, 0x12});
    b.irq = true;
    b.step();  // the NOP: /INT is sampled at its end
    CHECK(b.step().size() == 19);
    CHECK(b.regs().pc == 0x1234);
    CHECK(b.pushed() == kStart + 1);
}

TEST_CASE("Z80 IM 0: the byte on the bus runs as the opcode ($FF: RST $38), PC not advanced") {
    Program b({0x00}, true, 0);
    b.vector = 0xFF;
    b.irq = true;
    b.step();
    CHECK(b.step().size() == 13);
    CHECK(b.regs().pc == 0x0038);
    CHECK(b.pushed() == kStart + 1);
}

TEST_CASE("Z80 DI acts at once; EI then DI lets no interrupt in") {
    Program b({0xFB, 0xF3, 0x00, 0x00}, false, 1);  // EI; DI; NOP
    b.irq = true;
    b.step();
    b.step();
    b.step();
    CHECK(b.regs().pc == kStart + 3);
}

TEST_CASE("Z80 a prefix holds an interrupt off until its instruction ends") {
    Program b({0xDD, 0x21, 0x34, 0x12, 0x00}, true, 1);  // LD IX,$1234
    b.irq = true;
    CHECK(b.step().size() == 14);
    CHECK(b.regs().ix == 0x1234);
    CHECK(b.regs().pc == kStart + 4);
    b.step();  // the acknowledge
    CHECK(b.regs().pc == 0x0038);
}

TEST_CASE("Z80 samples /INT in an instruction's last T-state") {
    SECTION("asserted only then: taken") {
        Program b({0x00, 0x00}, true, 1);
        for (int i = 0; i < 3; i++) b.tick();
        b.irq = true;
        b.tick();
        b.irq = false;
        b.step();
        CHECK(b.regs().pc == 0x0038);
    }
    SECTION("asserted from the next T-state: after the next instruction") {
        Program b({0x00, 0x00, 0x00}, true, 1);
        for (int i = 0; i < 4; i++) b.tick();
        b.irq = true;
        CHECK(b.step().size() == 4);
        CHECK(b.regs().pc == kStart + 2);
        b.step();
        CHECK(b.regs().pc == 0x0038);
    }
}

TEST_CASE("Z80 NMI: taken on the rising edge, 11 T-states, a call to $0066; RETN restores IFF1") {
    Program b({0x00, 0x00, 0x00}, true, 1);
    b.load(0x0066, {0xED, 0x45});  // RETN
    b.nmi = true;
    b.step();  // the edge is seen during the NOP; taken after it
    auto ts = b.step();
    REQUIRE(ts.size() == 11);
    CHECK(ts[1].rd);  // the opcode is fetched, and dropped
    CHECK(ts[1].m1);
    CHECK(ts[1].addr == kStart + 1);
    auto r = b.regs();
    CHECK(r.pc == 0x0066);
    CHECK(!r.iff1);
    CHECK(r.iff2);
    CHECK(b.pushed() == kStart + 1);
    b.step();  // RETN, with /NMI still held: no second NMI
    r = b.regs();
    CHECK(r.pc == kStart + 1);
    CHECK(r.iff1);
    b.step();
    CHECK(b.regs().pc == kStart + 2);
}

TEST_CASE("Z80 NMI comes before an interrupt, and right after EI") {
    Program b({0xFB, 0x00}, false, 1);
    b.irq = true;
    b.nmi = true;
    b.step();
    b.step();
    CHECK(b.regs().pc == 0x0066);
}

TEST_CASE("Z80 HALT fetches the next opcode over and over, dropping it, until an interrupt") {
    Program b({0x76, 0x3C}, true, 1);  // HALT; INC A
    b.step();
    CHECK(b.halted());
    uint8_t r0 = b.regs().r;
    for (int i = 0; i < 5; i++) {
        auto ts = b.step();
        REQUIRE(ts.size() == 4);
        CHECK(ts[1].rd);
        CHECK(ts[1].addr == kStart + 1);
    }
    CHECK(b.regs().pc == kStart + 1);
    CHECK(b.regs().a == 0x00);
    CHECK(static_cast<uint8_t>(b.regs().r - r0) == 5);
    b.irq = true;
    b.step();  // the last halted fetch sees /INT
    b.step();  // the acknowledge
    CHECK(!b.halted());
    CHECK(b.regs().pc == 0x0038);
    CHECK(b.pushed() == kStart + 1);
}

TEST_CASE("Z80 HALT with interrupts off: an NMI ends it") {
    Program b({0x76, 0x00}, false, 1);
    b.step();
    b.step();
    b.nmi = true;
    b.step();
    b.step();
    CHECK(!b.halted());
    CHECK(b.regs().pc == 0x0066);
    CHECK(b.pushed() == kStart + 1);
}

TEST_CASE("Z80 interrupt straight after LD A,I clears P/V (the NMOS quirk)") {
    SECTION("with no interrupt, P/V is IFF2") {
        Program b({0xFB, 0xED, 0x57, 0x00}, false, 1);  // EI; LD A,I
        b.step();
        b.step();
        CHECK((b.regs().f & 0x04) != 0);
    }
    SECTION("accepted after it, P/V is 0") {
        Program b({0xFB, 0xED, 0x57, 0x00}, false, 1);
        b.irq = true;
        b.step();
        b.step();
        CHECK(b.regs().pc == kStart + 3);
        b.step();
        CHECK(b.regs().pc == 0x0038);
        CHECK((b.regs().f & 0x04) == 0);
    }
}

TEST_CASE("Z80 WAIT repeats a strobe T-state") {
    Program b({0x3A, 0x00, 0x80}, false, 1);  // LD A,($8000)
    b.ram[0x8000] = 0x5A;
    std::vector<TState> ts;
    // The fetch's strobe held for 2 more T-states, then the data read's for 1.
    for (int i = 0; i < 40 && (ts.empty() || !b.boundary()); i++) {
        size_t n = ts.size();
        b.wait = n == 1 || n == 2 || n == 13;
        ts.push_back(b.tick());
    }
    b.wait = false;
    CHECK(ts.size() == 13 + 3);
    CHECK(ts[1].rd);
    CHECK(ts[2].rd);
    CHECK(ts[3].rd);
    CHECK(ts[4].rfsh);
    CHECK(ts[13].rd);
    CHECK(ts[14].rd);
    CHECK(ts[14].addr == 0x8000);
    CHECK(b.regs().a == 0x5A);
}

TEST_CASE("Z80 save state: restored mid-instruction, it carries on the same") {
    std::mt19937 rng(80);
    auto in = [](uint16_t port) { return static_cast<uint8_t>(port * 7 + 3); };
    for (int run = 0; run < 300; run++) {
        Z80Bench a;
        for (auto& v : a.ram) v = static_cast<uint8_t>(rng());
        a.vector = static_cast<uint8_t>(rng());
        a.port_in = in;
        Z80Regs r{};
        r.a = static_cast<uint8_t>(rng()); r.f = static_cast<uint8_t>(rng());
        r.b = static_cast<uint8_t>(rng()); r.h = static_cast<uint8_t>(rng());
        r.pc = static_cast<uint16_t>(rng()); r.sp = static_cast<uint16_t>(rng());
        r.ix = static_cast<uint16_t>(rng()); r.iy = static_cast<uint16_t>(rng());
        r.i = static_cast<uint8_t>(rng()); r.im = static_cast<uint8_t>(rng() % 3);
        r.iff1 = r.iff2 = (rng() & 1) != 0;
        a.set_regs(r);
        // The interrupt and NMI lines change at random T-states, the same for both runs.
        std::vector<std::pair<bool, bool>> lines(1400);
        bool irq = false, nmi = false;
        for (auto& l : lines) {
            if (rng() % 97 == 0) irq = !irq;
            if (rng() % 331 == 0) nmi = !nmi;
            l = {irq, nmi};
        }
        int before = 1 + static_cast<int>(rng() % 1000);
        for (int i = 0; i < before; i++) {
            a.irq = lines[i].first;
            a.nmi = lines[i].second;
            a.tick();
        }

        std::vector<uint32_t> words;
        for (uint8_t w = 0; w < 10; w++) words.push_back(a.get(w));
        Z80Bench b;
        b.ram = a.ram;
        b.vector = a.vector;
        b.port_in = in;
        for (uint8_t w = 0; w < 10; w++) b.put(w, words[w]);
        for (uint8_t w = 0; w < 10; w++) REQUIRE(b.get(w) == words[w]);

        for (int i = before; i < before + 400; i++) {
            a.irq = b.irq = lines[i].first;
            a.nmi = b.nmi = lines[i].second;
            TState x = a.tick(), y = b.tick();
            INFO("run " << run << ", T-state " << i - before << " after the restore");
            REQUIRE(x.addr == y.addr);
            REQUIRE(x.rd == y.rd);
            REQUIRE(x.wr == y.wr);
            REQUIRE(x.data == y.data);
            REQUIRE(x.m1 == y.m1);
            REQUIRE(x.iorq == y.iorq);
        }
        for (uint8_t w = 0; w < 10; w++) REQUIRE(a.get(w) == b.get(w));
    }
}
