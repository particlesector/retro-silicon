// SPDX-License-Identifier: Apache-2.0
// The console's own parts, by small programs that report what they read through
// the SDSC debug console's port ($FD) and stop with its "suspend emulation"
// command (1 to port $FC): the state without a BIOS, work RAM and its mirror,
// the ports that read the open bus, the memory control port ($3E), the Sega
// mapper's slots, its RAM at $8000 and $C000, the joypad ports with TH and TR,
// Pause as an NMI, a status read dropping the frame interrupt straight after
// EI, and the VDP's 192, 224 and 240-line modes (which no test ROM covers): the
// V counter's jump and the frame's lines.
#include <catch2/catch_test_macros.hpp>

#include <verilated.h>

#include <cstdint>
#include <memory>
#include <vector>

#include "Vsms_cart_top.h"

namespace {

// A program's bytes, with the few instructions these tests use.
struct Asm {
    std::vector<uint8_t> b;
    Asm& db(std::initializer_list<int> v) {
        for (int x : v) b.push_back(static_cast<uint8_t>(x));
        return *this;
    }
    Asm& ld_a(int n) { return db({0x3E, n}); }
    Asm& ld_a_mem(int a) { return db({0x3A, a & 0xFF, a >> 8}); }
    Asm& ld_mem_a(int a) { return db({0x32, a & 0xFF, a >> 8}); }
    Asm& in_a(int p) { return db({0xDB, p}); }
    Asm& out_a(int p) { return db({0xD3, p}); }
    Asm& report() { return out_a(0xFD); }
    Asm& peek(int a) { return ld_a_mem(a).report(); }
    Asm& port(int p) { return in_a(p).report(); }
    Asm& stop() { return ld_a(1).out_a(0xFC).db({0x18, 0xFE}); }  // and JR $
    Asm& vdp_reg(int r, int v) { return ld_a(v).out_a(0xBF).ld_a(0x80 | r).out_a(0xBF); }
    // Waits for the V counter to read `v`, then for it to change, and reports what it reads then.
    Asm& after_v(int v) {
        const int w1 = here();
        in_a(0x7E).db({0xFE, v, 0x20, (w1 - (here() + 4)) & 0xFF});   // CP v; JR NZ,w1
        const int w2 = here();
        in_a(0x7E).db({0xFE, v, 0x28, (w2 - (here() + 4)) & 0xFF});   // CP v; JR Z,w2
        return report();
    }
    int here() const { return static_cast<int>(b.size()); }
};

class Bench {
public:
    std::vector<uint8_t> rom;
    uint8_t keys = 0, keys2 = 0;
    std::vector<uint8_t> out;  // the bytes written to port $FD
    std::vector<int> frame_lines;  // the picture's lines as each frame ends, each change once
    bool stopped = false;
    long frames = 0;
    // The display windows (sms_vdp's vid_*), each to its vid_end: its lines, whether they came in
    // order from 0 with 256 pixels each, and pixels of the picture the window gave otherwise.
    struct Window {
        int lines = 0;
        bool ordered = true;
    };
    std::vector<Window> windows;
    long vid_mismatch = 0;

    explicit Bench(std::vector<uint8_t> image, int mapper = 0, bool gg = false)
        : ctx(std::make_unique<VerilatedContext>()), m(std::make_unique<Vsms_cart_top>(ctx.get())) {
        m->gg = gg;
        int log2 = 13;
        while ((size_t{1} << log2) < image.size()) log2++;
        rom.assign(size_t{1} << log2, 0xFF);
        std::copy(image.begin(), image.end(), rom.begin());
        m->rom_log2 = static_cast<uint8_t>(log2);
        m->mapper = static_cast<uint8_t>(mapper);
        m->rst = 1;
        m->sh_sel = 1;
        m->sh_we = 1;
        m->sh_wdata = 0;
        for (uint32_t i = 0; i < 32768; i++) {
            m->sh_addr = static_cast<uint16_t>(i);
            clock();
        }
        m->sh_we = 0;
        m->rst = 0;
        m->sh_sel = 0;
        clock();
        while (m->clearing) clock();
    }

    long tstates = 0;

    // Runs until the program stops, or `limit` T-states have run.
    void run(long limit = 200000) {
        const long end = tstates + limit;
        while (tstates < end && !stopped) tick();
    }
    // One master clock tick, over 2 clocks (sms_roms_test's pace).
    void tick() {
        for (int k = 0; k < 2; k++) {
            m->keys = keys;
            m->keys2 = keys2;
            m->ce_m = k == 0;
            m->eval();
            if (m->sdsc_valid) out.push_back(m->sdsc_data);
            if (m->sdsc_stop) stopped = true;
            if (m->frame_end) {
                frames++;
                if (frame_lines.empty() || frame_lines.back() != m->lines) frame_lines.push_back(m->lines);
            }
            if (m->ce) tstates++;
            if (m->vid_we) {
                if (m->vid_x == 0) {
                    if (m->vid_y != win.lines || px != 256) win.ordered = false;
                    win.lines++;
                    px = 0;
                }
                px++;
            }
            if (m->pix_we && (!m->vid_we || m->vid_x != m->pix_x || m->vid_y != m->pix_y + (240 - m->lines) / 2 ||
                              m->vid_color != m->pix_color))
                vid_mismatch++;
            if (m->vid_end) {
                if (px != 256) win.ordered = false;
                windows.push_back(win);
                win = Window{};
                px = 256;
            }
            clock();
        }
    }

private:
    Window win;
    int px = 256;
    std::unique_ptr<VerilatedContext> ctx;
    std::unique_ptr<Vsms_cart_top> m;
    void clock() {
        uint32_t a = m->rom_addr & static_cast<uint32_t>(rom.size() - 1);
        m->clk = 0;
        m->eval();
        m->clk = 1;
        m->eval();
        m->rom_q = rom[a];
        m->eval();
    }
};

std::vector<uint8_t> bytes(std::initializer_list<int> v) {
    std::vector<uint8_t> o;
    for (int x : v) o.push_back(static_cast<uint8_t>(x));
    return o;
}

} // namespace

TEST_CASE("Master System: the state without a BIOS, work RAM and the open bus") {
    Asm p;
    p.peek(0xC000).peek(0xC001).peek(0xDFFF);           // $AB, as a BIOS leaves port $3E's value; then 0s
    p.ld_a(0x5A).ld_mem_a(0xC123).peek(0xE123);         // the mirror
    p.port(0x3E).port(0x3F);                            // the open bus
    p.port(0xBF).port(0xBF).port(0xBE);                 // the VDP: VBlank and overflow pending as a BIOS leaves
                                                        // them, cleared by the read; its buffer: 0
    p.port(0xDC).port(0xDD).port(0xC0).port(0xFF);      // the joypads, nothing pressed; $C0 and $FF mirror them
    p.stop();
    Bench b(p.b);
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({0xAB, 0x00, 0x00, 0x5A, 0xFF, 0xFF, 0xDF, 0x1F, 0x00, 0xFF, 0xFF, 0xFF, 0xFF}));
}

TEST_CASE("Master System: the Sega mapper's slots and RAM") {
    // 128 KB: bank n is filled with n, but bank 0, which holds the program.
    std::vector<uint8_t> rom(0x20000);
    for (size_t i = 0x4000; i < rom.size(); i++) rom[i] = static_cast<uint8_t>(i >> 14);
    Asm p;
    p.peek(0x4400).peek(0x8400);                                      // 1, 2 from reset
    p.ld_a(5).ld_mem_a(0xFFFF).peek(0x8400);                          // slot 2: 5
    p.ld_a(3).ld_mem_a(0xFFFE).peek(0x4400);                          // slot 1: 3
    p.ld_a(9).ld_mem_a(0xFFFF).peek(0x8400);                          // 9 wraps to 1 in 8 banks
    p.peek(0xFFFF);                                                   // work RAM took the write: 9
    p.ld_a(6).ld_mem_a(0xFFFD).peek(0x0400).peek(0x03FF);             // slot 0: 6, but its first 1 KB stays bank 0's
    p.ld_a(0).ld_mem_a(0xFFFD);
    // RAM at $8000: bank 0 then 1, each its own.
    p.ld_a(0x08).ld_mem_a(0xFFFC).ld_a(0x5A).ld_mem_a(0x8000).peek(0x8000);  // $5A
    p.ld_a(0x0C).ld_mem_a(0xFFFC).peek(0x8000);                              // bank 1: 0
    p.ld_a(0xA5).ld_mem_a(0x8000);
    p.ld_a(0x08).ld_mem_a(0xFFFC).peek(0x8000);                              // bank 0: $5A
    p.ld_a(0x00).ld_mem_a(0xFFFC).peek(0x8000);                              // ROM again: slot 2's bank 1
    // RAM at $C000 too (the other bank): work RAM wins there while it's on, and the RAM shows with it
    // off (port $3E's bit 4).
    p.ld_a(0x10).ld_mem_a(0xFFFC).peek(0xC000);                              // work RAM: $AB
    p.ld_a(0xBB).out_a(0x3E).peek(0xC000);                                   // the RAM's bank 1: $A5
    p.ld_a(0x77).ld_mem_a(0xC001);
    p.ld_a(0xAB).out_a(0x3E).peek(0xC001);                                   // work RAM didn't take it: 0
    p.ld_a(0x0C).ld_mem_a(0xFFFC).peek(0x8001);                              // the RAM did: $77
    p.ld_a(0x00).ld_mem_a(0xFFFC);
    // Work RAM off with the RAM not at $C000: work RAM still reads there (MesenCE's).
    p.ld_a(0xBB).out_a(0x3E).peek(0xC000).ld_a(0xAB).out_a(0x3E);           // $AB
    p.stop();
    std::copy(p.b.begin(), p.b.end(), rom.begin());
    REQUIRE(p.b.size() < 0x3FF);
    rom[0x3FF] = 0xEE;
    for (size_t i = 0x400; i < 0x4000; i++) rom[i] = 0;
    Bench b(rom);
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({1, 2, 5, 3, 1, 9, 6, 0xEE, 0x5A, 0, 0x5A, 1, 0xAB, 0xA5, 0, 0x77, 0xAB}));
}

TEST_CASE("Master System: the Codemasters mapper's slots") {
    // 128 KB: bank n filled with n, but bank 0, which holds the program, and bank 6, a copy of bank 0
    // but for its byte $03FF (the program runs on when slot 0 takes bank 6).
    std::vector<uint8_t> rom(0x20000);
    for (size_t i = 0x4000; i < rom.size(); i++) rom[i] = static_cast<uint8_t>(i >> 14);
    Asm p;
    p.peek(0x4400).peek(0x8400);                                      // 1, 0 from reset (banks 0, 1, 0)
    p.ld_a(5).ld_mem_a(0x8000).peek(0x8400);                          // slot 2: 5
    p.ld_a(3).ld_mem_a(0x4000).peek(0x4400);                          // slot 1: 3
    p.ld_a(9).ld_mem_a(0x8000).peek(0x8400);                          // 9 wraps to 1 in 8 banks
    p.ld_a(2).ld_mem_a(0xFFFF).peek(0x8400);                          // $FFFF isn't a register here: 1
    p.ld_a(6).ld_mem_a(0x0000).peek(0x03FF);                          // slot 0 whole, its first 1 KB too: $66
    p.ld_a(0).ld_mem_a(0x0000).peek(0x03FF);                          // bank 0 again: $EE
    p.ld_a(0x08).ld_mem_a(0xFFFC).ld_a(0x5A).ld_mem_a(0x8000).peek(0x8400);  // no Sega RAM: bank $5A & 7, 2
    p.stop();
    REQUIRE(p.b.size() < 0x3FF);
    std::copy(p.b.begin(), p.b.end(), rom.begin());
    rom[0x3FF] = 0xEE;
    for (size_t i = 0x400; i < 0x4000; i++) rom[i] = 0;
    std::copy(rom.begin(), rom.begin() + 0x4000, rom.begin() + 6 * 0x4000);
    rom[6 * 0x4000 + 0x3FF] = 0x66;
    Bench b(rom, 1);
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({1, 0, 5, 3, 1, 1, 0x66, 0xEE, 2}));
}

TEST_CASE("Master System: a cartridge without a mapper (48 KB or less)") {
    // 32 KB: $0000-$BFFF is the ROM from its start, wrapping at its size; writes to $FFFC-$FFFF bank
    // nothing and map no RAM.
    std::vector<uint8_t> rom(0x8000);
    for (size_t i = 0x4000; i < rom.size(); i++) rom[i] = 1;
    Asm p;
    p.peek(0x4400).peek(0x8400);                                      // 1, then the ROM's $0400: $44
    p.ld_a(1).ld_mem_a(0xFFFF).peek(0x8400);                          // still $44
    p.ld_a(0).ld_mem_a(0xFFFE).peek(0x4400);                          // still 1
    p.ld_a(0x08).ld_mem_a(0xFFFC).ld_a(0x5A).ld_mem_a(0x8400).peek(0x8400);  // no RAM: $44
    p.peek(0xFFFC);                                                   // work RAM took the write: 8
    p.stop();
    REQUIRE(p.b.size() < 0x400);
    std::copy(p.b.begin(), p.b.end(), rom.begin());
    rom[0x400] = 0x44;
    Bench b(rom, 2);
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({1, 0x44, 0x44, 1, 0x44, 8}));
}

TEST_CASE("Master System: an 8 KB cartridge, mirrored every 8 KB") {
    // As MesenCE maps it: an 8 KB ROM (no mapper) shows at $2000, $4000 and on, not padded to 16 KB.
    std::vector<uint8_t> rom(0x2000);
    Asm p;
    p.peek(0x0400).peek(0x2400).peek(0x6400).peek(0xA400);   // $44 each time
    p.stop();
    REQUIRE(p.b.size() < 0x400);
    std::copy(p.b.begin(), p.b.end(), rom.begin());
    rom[0x400] = 0x44;
    Bench b(rom, 2);
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({0x44, 0x44, 0x44, 0x44}));
}

TEST_CASE("Master System: the cartridge's slot and I/O off (port $3E)") {
    // Code copied to work RAM turns the cartridge's slot off, reads, and turns it on again.
    Asm ram;
    ram.ld_a(0xEB).out_a(0x3E).peek(0x4000).peek(0x8000).peek(0xC000);  // $FF $FF, work RAM still $AB
    ram.ld_a(0xAB).out_a(0x3E).db({0xC3, 0x00, 0x10});                   // JP $1000
    Asm p;
    p.db({0x21, 0x00, 0xC8});                                            // LD HL,$C800
    for (uint8_t x : ram.b) p.db({0x36, x, 0x23});                       // LD (HL),x; INC HL
    p.db({0xC3, 0x00, 0xC8});                                            // JP $C800
    std::vector<uint8_t> rom(0x8000, 0x42);
    std::copy(p.b.begin(), p.b.end(), rom.begin());
    Asm back;
    back.peek(0x4000);                                                   // the slot is back: $42
    back.port(0xDC).ld_a(0xAF).out_a(0x3E).port(0xDC).port(0xDD);        // up held: $FE; I/O off: $FF $FF
    back.ld_a(0xAB).out_a(0x3E).port(0xDC);                              // $FE
    back.stop();
    std::copy(back.b.begin(), back.b.end(), rom.begin() + 0x1000);
    Bench b(rom);
    b.keys = 0x01;
    b.run();
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({0xFF, 0xFF, 0xAB, 0x42, 0xFE, 0xFF, 0xFF, 0xFE}));
}

TEST_CASE("Master System: the joypad ports, TH and TR") {
    Asm p;
    p.port(0xDC).port(0xDD);                         // controller 1: up, 1, 2; controller 2: down, right, 2
    p.ld_a(0x55).out_a(0x3F).port(0xDC).port(0xDD);  // TH-A and TH-B outputs at 0; TR inputs
    p.ld_a(0xA5).out_a(0x3F).port(0xDD);             // ...at 1
    p.ld_a(0x00).out_a(0x3F).port(0xDC).port(0xDD);  // every pin an output at 0
    p.ld_a(0xF0).out_a(0x3F).port(0xDC).port(0xDD);  // ...at 1: the buttons on TR don't show
    p.stop();
    Bench b(p.b);
    b.keys = 0x31;   // up, 1, 2
    b.keys2 = 0x2A;  // down, right, 2
    b.run();
    REQUIRE(b.stopped);
    // $DC: controller 2's down (bit 7) and up, TR-A (2), 1, right, left, down, up.
    // $DD: TH-B, TH-A, 1, 1 (Reset not pressed), TR-B (controller 2's 2), its 1, right, left.
    CHECK(b.out == bytes({0x4E, 0xF5, 0x4E, 0x35, 0xF5, 0x4E, 0x35, 0x6E, 0xFD}));
}

TEST_CASE("Master System: the Reset button reads on port $DD's bit 4, the Game Gear has none") {
    // The Master System's Reset button isn't a reset: games read it (0 pressed) and restart
    // themselves. The Game Gear has no Reset button: its bit 4 stays 1.
    for (bool gg : {false, true}) {
        INFO((gg ? "Game Gear" : "Master System"));
        Asm p;
        p.port(0xDD).stop();
        Bench b(p.b, 0, gg);
        b.keys = 0x80;
        b.run();
        REQUIRE(b.stopped);
        CHECK(b.out == bytes({static_cast<uint8_t>(gg ? 0xFF : 0xEF)}));
    }
}

TEST_CASE("Master System: Pause is the NMI, once a press") {
    Asm p;
    p.db({0x31, 0xF0, 0xDF}).db({0x18, 0xFE});  // LD SP,$DFF0; JR $
    while (p.here() < 0x66) p.db({0x00});
    p.ld_a(0x66).report().db({0xED, 0x45});     // the handler: report, RETN
    Bench b(p.b);
    auto run_frames = [&](long n) {
        long end = b.frames + n;
        while (b.frames < end) b.tick();
    };
    run_frames(2);
    CHECK(b.out.empty());
    b.keys = 0x40;
    run_frames(3);
    CHECK(b.out == bytes({0x66}));
    b.keys = 0;
    run_frames(2);
    b.keys = 0x40;
    run_frames(1);
    b.keys = 0;
    run_frames(2);
    CHECK(b.out == bytes({0x66, 0x66}));
}

TEST_CASE("Master System: reading the status after EI drops the frame interrupt in time") {
    // With interrupts off past the frame interrupt (line 192), EI then a read of the VDP's status
    // ($BF): the read clears the interrupt before the CPU samples /INT at the read's last T-state,
    // so no interrupt is taken (Bomber Raid's EI / IN A,($BF) at $848F). With a NOP in the read's
    // place, the interrupt is taken after it.
    for (bool read : {true, false}) {
        INFO((read ? "EI; IN A,($BF)" : "EI; NOP"));
        Asm p;
        p.db({0xF3, 0x31, 0xF0, 0xDF, 0xED, 0x56, 0xC3, 0x80, 0x00});  // DI; LD SP,$DFF0; IM 1; JP $0080
        while (p.here() < 0x38) p.db({0x00});
        p.ld_a(0x38).report().stop();                                 // the interrupt's handler
        while (p.here() < 0x80) p.db({0x00});
        p.vdp_reg(1, 0x20);                                           // the frame interrupt on, display off
        const int w = p.here();
        p.in_a(0x7E).db({0xFE, 0xC8, 0x20, (w - (p.here() + 4)) & 0xFF});  // to line 200: pending
        p.db({0xFB});                                                 // EI
        if (read) p.in_a(0xBF).report();
        else p.db({0x00});
        p.ld_a(0x11).report().stop();
        Bench b(p.b);
        b.run(200000);
        REQUIRE(b.stopped);
        if (read) {  // the status with the frame flag (bit 7), then no interrupt
            REQUIRE(b.out.size() == 2);
            CHECK((b.out[0] & 0x80) != 0);
            CHECK(b.out[1] == 0x11);
        }
        else CHECK(b.out == bytes({0x38}));
    }
}

TEST_CASE("Master System: turning an interrupt on while its flag is set raises /INT in time") {
    // With interrupts on at the CPU and the VDP's frame (or line) flag already set, the write that
    // turns that interrupt on (register 1 bit 5, register 0 bit 4) raises /INT before the CPU
    // samples it at the OUT's last T-state, so the interrupt is taken straight after the OUT, as in
    // MesenCE, Gearsystem and MAME (Rambo: First Blood Part II's OUT ($BF),A at $03F5).
    for (bool frame : {true, false}) {
        INFO((frame ? "register 1, the frame interrupt" : "register 0, the line interrupt"));
        Asm p;
        p.db({0xF3, 0x31, 0xF0, 0xDF, 0xED, 0x56, 0xC3, 0x80, 0x00});  // DI; LD SP,$DFF0; IM 1; JP $0080
        while (p.here() < 0x38) p.db({0x00});
        p.ld_a(0x38).report().stop();                                 // the interrupt's handler
        while (p.here() < 0x80) p.db({0x00});
        p.vdp_reg(10, 0x00);                                          // a line interrupt every line
        p.vdp_reg(0, 0x00).vdp_reg(1, 0x00);                          // both off, display off
        // To line 200 (the frame flag set), then for the line flag line 16 of the next frame (the
        // line counter, $FC from a reset, takes register 10 only from line 192 on).
        for (int line : frame ? std::vector<int>{0xC8} : std::vector<int>{0xC8, 0x10}) {
            const int w = p.here();
            p.in_a(0x7E).db({0xFE, uint8_t(line), 0x20, (w - (p.here() + 4)) & 0xFF});
        }
        p.db({0xFB});                                                 // EI
        if (frame) p.vdp_reg(1, 0x20);
        else p.vdp_reg(0, 0x10);
        p.report().stop();                                            // A, the register's number
        Bench b(p.b);
        b.run(400000);
        REQUIRE(b.stopped);
        CHECK(b.out == bytes({0x38}));                                // taken before the report
    }
}

TEST_CASE("Master System: a VDP write that turns no interrupt on doesn't hurry the frame interrupt") {
    // Only a write turning an interrupt on raises /INT at once; the frame flag's own rise reaches
    // the CPU a T-state late whatever the OUT before wrote. A chain of OUTs runs across the flag's
    // rise from each of the 11 T-states an OUT takes, and the interrupt must land at the same
    // instruction for writes to the VDP's data port, or its control port with an address, as for
    // the PSG's (Ys: The Vanished Omens' OUT ($BE),A at $0D6D, frame 594 of its title check).
    auto landing = [](uint8_t port, int k) {
        Asm p;
        p.db({0xF3, 0x31, 0xF0, 0xDF, 0xED, 0x56, 0xC3, 0x80, 0x00});  // DI; LD SP,$DFF0; IM 1; JP $0080
        while (p.here() < 0x38) p.db({0x00});
        p.db({0xE1, 0x7D}).report().db({0x7C}).report().stop();       // POP HL: where it was taken
        while (p.here() < 0x80) p.db({0x00});
        p.vdp_reg(0, 0x00).vdp_reg(1, 0x20);                          // the frame interrupt on
        const int w = p.here();                                       // to line 192
        p.in_a(0x7E).db({0xFE, 0xC0, 0x20, (w - (p.here() + 4)) & 0xFF});
        p.in_a(0xBF);                                                 // no flag left from a reset
        p.db({0xAF, 0xFB});                                           // XOR A; EI
        for (int i = 0; i < k; i++) p.db({0x00});
        for (int i = 0; i < 40; i++) p.out_a(port);                   // OUT (port),A
        p.stop();
        Bench b(p.b);
        b.run(400000);
        REQUIRE(b.stopped);
        REQUIRE(b.out.size() == 2);
        return b.out[0] | b.out[1] << 8;
    };
    for (int k = 0; k < 11; k++) {
        INFO("NOPs before the chain: " << k);
        const int psg = landing(0x7F, k);
        CHECK(landing(0xBE, k) == psg);
        CHECK(landing(0xBF, k) == psg);
    }
}

TEST_CASE("Master System: the VDP's 224 and 240-line modes") {
    Asm p;
    p.vdp_reg(0, 0x36);               // M2 and mode 4, as a BIOS leaves them
    p.vdp_reg(1, 0x50);               // M1: 224 lines
    p.after_v(0xEA);                  // 234 reads $EA, then 235 reads $E5 (262 lines in all)
    p.vdp_reg(1, 0x48);               // M3: 240 lines
    p.after_v(0xFF);                  // no jump: $FF, then $00 for line 256
    p.vdp_reg(1, 0x40);               // 192 lines
    p.after_v(0xDA);                  // 218 reads $DA, then 219 reads $D5
    p.after_v(0x00);                  // a frame on: line 1
    p.stop();
    Bench b(p.b);
    b.run(2000000);
    REQUIRE(b.stopped);
    CHECK(b.out == bytes({0xE5, 0x00, 0xD5, 0x01}));
    // The frames ended with each mode's picture, the first still 192 lines (set before the program ran).
    CHECK(b.frame_lines == std::vector<int>{224, 240, 192});
    CHECK(b.vid_mismatch == 0);
}

TEST_CASE("Master System: the display's window, 240 lines with the picture in the middle") {
    // sms_vdp's vid_* for a display: in each mode a window of 240 lines of 256 pixels, in order to
    // vid_end, the picture's pixels in its middle lines (24 lines of border over a 192-line picture,
    // 8 over 224, none over 240), the same as pix_*.
    for (auto [r1, lines] : {std::pair{0x40, 192}, std::pair{0x50, 224}, std::pair{0x48, 240}}) {
        INFO(lines << " lines");
        Asm p;
        p.vdp_reg(0, 0x36);
        p.vdp_reg(1, r1);
        for (int i = 0; i < 5; i++) p.after_v(0x10);
        p.stop();
        Bench b(p.b);
        b.run(2000000);
        REQUIRE(b.stopped);
        CHECK(b.frame_lines.back() == lines);
        // The first window starts at the picture, the VDP starting at line 0; the others are whole.
        REQUIRE(b.windows.size() >= 3);
        for (size_t i = 1; i < b.windows.size(); i++) {
            INFO("window " << i);
            CHECK(b.windows[i].lines == 240);
            CHECK(b.windows[i].ordered);
        }
        CHECK(b.vid_mismatch == 0);
    }
}
