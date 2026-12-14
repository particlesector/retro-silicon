// SPDX-License-Identifier: Apache-2.0
// sn76489 on its own: the power-up state, the latch and data bytes, each
// channel's period, the noise register's two modes and its reset, the
// attenuators and the Game Gear's stereo register.
#include <catch2/catch_test_macros.hpp>

#include <cstdint>

#include "Vsn76489.h"

namespace {

struct Bench {
    Vsn76489 m;
    long ce_count = 0;
    long ticks = 0;

    Bench() {
        m.rst = 1;
        clock();
        m.rst = 0;
        clock();
    }
    void clock() {
        m.clk = 0;
        m.eval();
        m.clk = 1;
        m.eval();
    }
    // One CPU clock, with or without a write.
    void step(bool wr = false, uint8_t v = 0) {
        m.ce = 1;
        m.wr = wr;
        m.wdata = v;
        m.eval();
        if (m.tick) ticks++;
        clock();
        m.ce = 0;
        m.wr = 0;
        clock();
        ce_count++;
    }
    void write(uint8_t v) { step(true, v); }
    void pan(uint8_t v) {
        m.pan_wr = 1;
        m.pan_wdata = v;
        step();
        m.pan_wr = 0;
    }
    void run_ticks(long n) {
        long end = ticks + n;
        while (ticks < end) step();
    }
    bool bit(int ch) const { return (m.bits >> ch) & 1; }
    unsigned vol(int ch) const { return (m.vols >> (4 * ch)) & 0xF; }
    unsigned reload(int ch) const { return (m.dbg_reload >> (10 * ch)) & 0x3FF; }
    // Ticks between this channel's output flips, over a few periods.
    long half_period(int ch) {
        bool b = bit(ch);
        while (bit(ch) == b) step();  // line up with a flip
        b = bit(ch);
        long t0 = ticks;
        while (bit(ch) == b) step();
        return ticks - t0;
    }
};

}  // namespace

TEST_CASE("sn76489: the power-up state is silence", "[sn76489]") {
    Bench b;
    for (int ch = 0; ch < 4; ch++) CHECK(b.vol(ch) == 15);
    CHECK(b.m.dbg_lfsr == 0x8000);
    CHECK(b.m.dbg_pan == 0xFF);
    b.run_ticks(1000);
    CHECK(b.m.mix_l == 0);
    CHECK(b.m.mix_r == 0);
}

TEST_CASE("sn76489: a tick every 16 CPU clocks", "[sn76489]") {
    Bench b;
    b.run_ticks(1);
    long c0 = b.ce_count;
    b.run_ticks(100);
    CHECK(b.ce_count - c0 == 1600);
}

TEST_CASE("sn76489: latch and data bytes", "[sn76489]") {
    Bench b;
    b.write(0x8E);  // latch tone 0, low 4 bits $E
    CHECK(b.reload(0) == 0x00E);
    b.write(0x0F);  // data: high 6 bits
    CHECK(b.reload(0) == 0x0FE);
    b.write(0x3F);  // another data byte still goes to tone 0's high bits
    CHECK(b.reload(0) == 0x3FE);
    CHECK(b.m.dbg_latch == 0);
    b.write(0xB5);  // latch tone 1's volume, 5
    CHECK(b.vol(1) == 5);
    b.write(0x09);  // a data byte to a volume register writes it (Alex Kidd, Micro Machines)
    CHECK(b.vol(1) == 9);
    CHECK(b.m.dbg_latch == 3);
    b.write(0xC3);  // latch tone 2: only the low 4 bits change
    b.write(0x22);
    CHECK(b.reload(2) == 0x223);
    b.write(0xC1);
    CHECK(b.reload(2) == 0x221);
    CHECK(b.reload(0) == 0x3FE);
}

TEST_CASE("sn76489: a tone's output flips every N ticks", "[sn76489]") {
    for (unsigned n : {2u, 3u, 0x0FEu, 0x3FFu}) {
        Bench b;
        b.write(0x80 | (n & 0xF));
        b.write((n >> 4) & 0x3F);
        b.half_period(0);
        CHECK(b.half_period(0) == long(n));
        CHECK(b.half_period(0) == long(n));
    }
}

TEST_CASE("sn76489: a tone of 0 or 1 holds its output at 1", "[sn76489]") {
    for (unsigned n : {0u, 1u}) {
        Bench b;
        b.write(0xA0 | n);  // tone 1
        b.write(0x00);
        b.write(0xB0);  // full volume
        for (int i = 0; i < 100; i++) {
            b.run_ticks(1);
            CHECK(b.bit(1));
        }
        CHECK(b.m.mix_l == 8191);
    }
}

TEST_CASE("sn76489: periodic noise is 1 for one shift in 16", "[sn76489]") {
    Bench b;
    b.write(0xE0);  // periodic, rate $10
    CHECK(b.m.dbg_lfsr == 0x8000);
    int ones = 0, shifts = 0;
    uint16_t prev = b.m.dbg_lfsr;
    while (shifts < 160) {
        b.step();
        if (b.m.dbg_lfsr != prev) {
            prev = b.m.dbg_lfsr;
            shifts++;
            if (b.bit(3)) ones++;
        }
    }
    CHECK(ones == 10);
}

TEST_CASE("sn76489: the noise shifts every 2 x 16, 32 or 64 ticks, or tone 2's", "[sn76489]") {
    for (unsigned rate = 0; rate < 4; rate++) {
        Bench b;
        b.write(0xC5);  // tone 2 = $25
        b.write(0x02);
        b.write(0xE4 | rate);  // white noise
        auto next_shift = [&] {
            uint16_t l = b.m.dbg_lfsr;
            long t0 = b.ticks;
            while (b.m.dbg_lfsr == l) b.step();
            return b.ticks - t0;
        };
        next_shift();
        long want = 2 * (rate == 3 ? 0x25 : 0x10 << rate);
        CHECK(next_shift() == want);
        CHECK(next_shift() == want);
    }
}

TEST_CASE("sn76489: white noise repeats every 57,337 shifts; a noise write resets it", "[sn76489]") {
    Bench b;
    b.write(0xE4);
    long shifts = 0;
    uint16_t prev = b.m.dbg_lfsr;
    // Past the first states, which the sequence doesn't return to, then count a whole cycle
    while (shifts < 100) {
        b.step();
        if (b.m.dbg_lfsr != prev) { prev = b.m.dbg_lfsr; shifts++; }
    }
    uint16_t start = b.m.dbg_lfsr;
    long n = 0;
    do {
        b.step();
        if (b.m.dbg_lfsr != prev) { prev = b.m.dbg_lfsr; n++; }
    } while ((n == 0 || b.m.dbg_lfsr != start) && n < 70000);
    CHECK(n == 57337);
    b.write(0x01);  // a data byte to the noise register resets it too
    CHECK(b.m.dbg_lfsr == 0x8000);
    CHECK(b.m.dbg_noise_ctl == 1);
}

TEST_CASE("sn76489: the attenuators and the Game Gear's stereo register", "[sn76489]") {
    Bench b;
    b.write(0x81);  // tone 0 = 1: held at 1
    b.write(0x00);
    b.write(0xA1);  // tone 1 = 1
    b.write(0x00);
    b.write(0x90);  // tone 0 at 0 dB
    b.write(0xB3);  // tone 1 at -6 dB
    b.step();
    CHECK(b.m.mix_l == 8191 + 4105);
    CHECK(b.m.mix_r == 8191 + 4105);
    b.pan(0x12);  // tone 0 left, tone 1 right
    CHECK(b.m.mix_l == 8191);
    CHECK(b.m.mix_r == 4105);
    b.write(0x9F);  // off
    CHECK(b.m.mix_l == 0);
}
