// SPDX-License-Identifier: Apache-2.0
// systems/master-system as the Tang Nano 20K runs it (make_sms_hdmi_sim) and as the Tang Console 138K
// does (make_sms_console_sim): its cartridge's ROM in the SDRAM, and its HDMI output (sms_video). A receiver decodes every pixel clock as a sink does: each
// display frame must have 720p's timing, and the frame that shows a ROM's checked frame must show
// its display window three times its size, the picture's lines in the middle with MesenCE's CRC,
// the border colour above and below, black around it, with the video CRC of
// harness/golden/sms_hdmi_crc32.txt, the same on both boards. ZEXDOC's first tests run with the ROM in
// the SDRAM. Skipped when the ROMs aren't fetched.
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <memory>
#include <fstream>
#include <iterator>
#include <optional>
#include <string>
#include <vector>

#include "rig/crc32.hpp"
#include "rig/shell.hpp"
#include "rig/sim_systems.hpp"
#include "rig/sms.hpp"
#include "tmds_model.hpp"

namespace {

// An HDMI receiver for 1280x720 at 60 Hz (tmds::HdmiDecoder): it finds the frames, checks each
// against CEA-861's layout and takes its CRC as sms_video does, the data islands' packets as 0. It
// reads the picture back: 768 x 720 from (256, 0), each 3 x 3 block one of the VDP's 64 colours,
// black around it.
class Receiver {
public:
    static constexpr unsigned kH = 1650, kV = 750, kHa = 1280, kVa = 720, kX0 = 256, kW = 256, kLines = 240,
                              kS = 3;

    struct Result {
        uint32_t crc = 0;
        bool timing = true;   // syncs, blanking and the black border where they belong
        bool picture = true;  // each block is one colour, a VDP colour
        std::vector<uint8_t> window = std::vector<uint8_t>(kW * kLines);  // the VDP's 6-bit colours
    };
    std::vector<Result> frames;
    tmds::HdmiDecoder dec;

    void operator()(uint32_t sym) {
        auto px = dec(static_cast<uint16_t>(sym & 0x3ff), static_cast<uint16_t>((sym >> 10) & 0x3ff),
                      static_cast<uint16_t>(sym >> 20));
        using tmds::Period;
        if (idx_ < 0) {  // finding the first frame: the first picture after a vertical sync
            bool vs = px.period != Period::Video && px.period != Period::VideoGuard && (px.sync & 2);
            if (vs) seen_vsync_ = true;
            if (!seen_vsync_ || px.period != Period::Video) return;
            idx_ = 0;
            cur_ = Result{};
            crc_ = 0xFFFFFFFFu;
        }
        uint32_t csym = px.period == Period::Island ? 0 : sym;
        for (int b = 0; b < 30; b++) {
            bool fb = (crc_ ^ (csym >> b)) & 1;
            crc_ = (crc_ >> 1) ^ (fb ? 0xEDB88320u : 0);
        }
        unsigned x = static_cast<unsigned>(idx_) % kH, y = static_cast<unsigned>(idx_) / kH;
        bool act = x < kHa && y < kVa;
        if (act != (px.period == Period::Video)) cur_.timing = false;
        if (act) {
            uint32_t rgb = static_cast<uint32_t>(px.d[2]) << 16 | px.d[1] << 8 | px.d[0];
            bool pic = x >= kX0 && x < kX0 + kW * kS;
            if (!pic) {
                if (rgb != 0) cur_.timing = false;
            } else {
                const unsigned wx = (x - kX0) / kS, wy = y / kS;
                // Each channel's 2 bits, spread over 8: 0, $55, $AA, $FF.
                auto two = [&](unsigned v) -> unsigned {
                    if (v % 0x55 != 0) cur_.picture = false;
                    return v / 0x55;
                };
                const uint8_t c = static_cast<uint8_t>(two(rgb >> 16) | two((rgb >> 8) & 0xFF) << 2 |
                                                       two(rgb & 0xFF) << 4);
                uint8_t& w = cur_.window[wy * kW + wx];
                if ((x - kX0) % kS == 0 && y % kS == 0) w = c;
                else if (w != c) cur_.picture = false;
            }
        } else {
            unsigned vline = x >= 1390 ? y : (y == 0 ? kV - 1 : y - 1);
            unsigned want = (vline >= 725 && vline < 730) << 1 | (x >= 1390 && x < 1430);
            if (px.period != Period::VideoGuard && px.sync != want) cur_.timing = false;
            bool next_pic = y + 1 < kVa || y == kV - 1;
            Period p = x >= 1284 && x < 1292   ? Period::IslandPreamble
                       : x >= 1292 && x < 1294 ? Period::IslandGuard
                       : x >= 1294 && x < 1358 ? Period::Island
                       : x >= 1358 && x < 1360 ? Period::IslandGuard
                       : next_pic && x >= kH - 10 && x < kH - 2 ? Period::VideoPreamble
                       : next_pic && x >= kH - 2               ? Period::VideoGuard
                                                                : Period::Control;
            if (px.period != p) cur_.timing = false;
        }
        if (++idx_ == static_cast<long>(kH * kV)) {
            cur_.crc = ~crc_;
            frames.push_back(std::move(cur_));
            idx_ = 0;
            cur_ = Result{};
            crc_ = 0xFFFFFFFFu;
        }
    }

private:
    long idx_ = -1;
    bool seen_vsync_ = false;
    Result cur_;
    uint32_t crc_ = 0xFFFFFFFFu;
};

std::vector<uint8_t> read_file(const std::string& path) {
    std::ifstream f(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(f), {}};
}

struct Rom {
    rig::sms::Golden g;
    std::vector<uint8_t> rom;
};

std::optional<Rom> rom(const std::string& id) {
    const char* env = std::getenv("RS_TESTROMS");
    const std::string dir = env ? env : RS_TESTROMS;
    for (const auto& g : rig::sms::load_golden(RS_SMS_GOLDEN)) {
        if (g.id != id) continue;
        Rom r{g, read_file(dir + "/" + g.path)};
        if (r.rom.empty()) return std::nullopt;
        return r;
    }
    FAIL(id << " isn't in sms_frames_crc32.txt");
    return std::nullopt;
}

// The picture's CRC as sms_sys takes it (2 bytes a pixel, the colour then 0, row by row), from the
// middle `lines` of a received window.
uint32_t picture_crc(const Receiver::Result& f, int lines) {
    const unsigned pad = (Receiver::kLines - static_cast<unsigned>(lines)) / 2;
    rig::Crc32 crc;
    for (unsigned y = pad; y < pad + static_cast<unsigned>(lines); y++)
        for (unsigned x = 0; x < Receiver::kW; x++) {
            const uint8_t two[2] = {f.window[y * Receiver::kW + x], 0};
            crc.update(two);
        }
    return crc.value();
}

// The border's lines above and below the picture are all one colour.
bool border_plain(const Receiver::Result& f, int lines) {
    const unsigned pad = (Receiver::kLines - static_cast<unsigned>(lines)) / 2;
    const uint8_t c = f.window[0];
    for (unsigned y = 0; y < Receiver::kLines; y++) {
        if (y >= pad && y < pad + static_cast<unsigned>(lines)) continue;
        for (unsigned x = 0; x < Receiver::kW; x++)
            if (f.window[y * Receiver::kW + x] != c) return false;
    }
    return true;
}

using Maker = std::function<std::unique_ptr<rig::SimLink>(std::function<void(uint32_t)>)>;

void receiver_check(const Maker& make) {
    auto r = rom("vdptest-data");
    if (!r) SKIP("vdptest-data isn't fetched");
    const auto golden = rig::sms::load_hdmi_golden(RS_SMS_HDMI_GOLDEN);
    Receiver rx;
    auto link = make([&rx](uint32_t s) { rx(s); });
    auto res = rig::sms::hdmi_test(*link, r->g, r->rom, RS_SMS_BUILD_ID);
    INFO(res.detail << " / " << res.notes);
    REQUIRE(res.passed);
    REQUIRE(rx.frames.size() > 2);
    int matched = 0;
    for (size_t i = 0; i < rx.frames.size(); i++) {
        INFO("display frame " << i);
        CHECK(rx.frames[i].timing);
        if (rx.frames[i].crc == res.crc32) {
            matched++;
            CHECK(rx.frames[i].picture);
            CHECK(picture_crc(rx.frames[i], r->g.lines) == r->g.crc);
            CHECK(border_plain(rx.frames[i], r->g.lines));
        }
    }
    CHECK(matched >= 1);
    INFO((rx.dec.errors.empty() ? std::string("no HDMI errors") : rx.dec.errors[0]));
    CHECK(rx.dec.errors.empty());
    INFO("video CRC 0x" << std::hex << res.crc32);
    REQUIRE(golden.count("vdptest-data"));
    CHECK(res.crc32 == golden.at("vdptest-data"));
    // The sound: every sample pair sms_sys sent, in order, at 48 kHz.
    rig::shell::Client client(*link);
    rig::sms::Console sms(client);
    auto [pcm_crc, pcm_n] = sms.pcm();
    CHECK(rx.dec.n == 6144);
    CHECK(pcm_n > 800 * (r->g.frames - 2));
    REQUIRE(rx.dec.samples.size() == pcm_n);
    rig::Crc32 c;
    for (auto [l, rr] : rx.dec.samples) {
        const uint16_t ul = static_cast<uint16_t>(l), ur = static_cast<uint16_t>(rr);
        c.update(std::vector<uint8_t>{static_cast<uint8_t>(ul), static_cast<uint8_t>(ul >> 8),
                                      static_cast<uint8_t>(ur), static_cast<uint8_t>(ur >> 8)});
    }
    CHECK(c.value() == pcm_crc);
}

void zexdoc_check(const Maker& make) {
    auto r = rom("zexdoc");
    if (!r) SKIP("zexdoc isn't fetched");
    auto link = make({});
    auto res = rig::sms::zex_test(*link, r->g, r->rom, 100, RS_SMS_BUILD_ID);
    INFO(res.detail << " (" << res.notes << ")");
    CHECK(res.passed);
    rig::shell::Client client(*link);
    rig::sms::Console sms(client);
    // A wait comes only when a refresh is in the way of a fetch.
    const uint32_t waits = sms.waits();
    const uint32_t cycles = sms.cycles();
    INFO(waits << " clocks waited in " << cycles << " T-states");
    CHECK(waits < cycles / 20);
}

void pace_check(const Maker& make) {
    // Keeping pace, each frame has to be ready within a display frame, or it waits for the next and
    // the display shows the last one twice. At the console's rate a frame of 179,208 master ticks
    // takes 100.1% of a 60 Hz display frame, so the master clock runs 1.7% fast. Measured with
    // pacing off, the ROM's fetches' waits included. Both boards' master clocks are the same fraction
    // of their pixel clocks.
    auto r = rom("suite-menu");
    if (!r) SKIP("suite-menu isn't fetched");
    uint64_t pix = 0;
    auto link = make([&pix](uint32_t) { pix++; });
    rig::shell::Client client(*link);
    rig::sms::Console sms(client);
    sms.hold_reset();
    REQUIRE_FALSE(sms.load(r->rom));
    sms.pace(false);
    sms.run();
    while (sms.frames() < 10) {
    }
    const uint32_t f0 = sms.frames();
    const uint64_t p0 = pix;
    while (sms.frames() < f0 + 4) {
    }
    const uint32_t frames = sms.frames() - f0;
    const double shown = static_cast<double>(pix - p0) / (1650.0 * 750.0);  // pixel clocks: symbols
    INFO(frames << " frames in " << shown << " display frames");
    CHECK(shown <= 0.986 * frames + 0.03);  // + the last frame's part, read late
    CHECK(shown >= 0.98 * frames);
}

const Maker nano20k = [](std::function<void(uint32_t)> f) { return rig::make_sms_hdmi_sim(std::move(f)); };
const Maker console138k = [](std::function<void(uint32_t)> f) { return rig::make_sms_console_sim(std::move(f)); };

} // namespace

TEST_CASE("Master System HDMI: a receiver sees VDPTest's first page at 720p, 3 times its size, in its border") {
    SECTION("Tang Nano 20K") { receiver_check(nano20k); }
    SECTION("Tang Console 138K") { receiver_check(console138k); }
}

TEST_CASE("Master System on the boards: ZEXDOC's first tests with the ROM in the SDRAM") {
    SECTION("Tang Nano 20K, its chip") { zexdoc_check(nano20k); }
    SECTION("Tang Console 138K, its module") { zexdoc_check(console138k); }
}

TEST_CASE("Master System HDMI: a frame takes at most 98.6% of a display frame") {
    SECTION("Tang Nano 20K") { pace_check(nano20k); }
    SECTION("Tang Console 138K") { pace_check(console138k); }
}
