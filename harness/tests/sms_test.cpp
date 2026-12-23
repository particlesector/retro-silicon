// SPDX-License-Identifier: Apache-2.0
// systems/master-system's sms_sys through its test shell, in the sim, as a board runs it: ZEXDOC's
// first 200 frames print its header and first tests to the SDSC console and cartridge RAM alike,
// none failing; and FluBBa's VDPTest's first page, after its input script's presses, is MesenCE's
// frame. systems/master-system's sms_roms_test runs ZEXDOC and ZEXALL (to the end with RS_SMS_LONG=1)
// and every frame check on the bare system. Both again on the PYNQ-Z2's build, the ROM behind AXI
// (make_sms_axi_sim). Skipped when the ROMs aren't fetched (testroms/fetch.py).
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "rig/sim_systems.hpp"
#include "rig/sms.hpp"

namespace {

std::vector<uint8_t> read_file(const std::string& path) {
    std::ifstream f(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(f), {}};
}

} // namespace

TEST_CASE("sms: a live counter's torn read is read again") {
    // The SDSC console's count stepping from $2FF to $300 during the first read: its low byte read
    // before the carry and its high byte after give $3FF. ZEXALL's text then took 256 stale bytes
    // from the console's buffer (on the PYNQ-Z2 and the 20K, at its byte 769).
    std::vector<uint32_t> reads = {0x3FF, 0x300, 0x300};
    size_t n = 0;
    CHECK(rig::sms::stable32([&] { return reads[n++]; }) == 0x300);
    CHECK(n == 3);
    // A steady counter takes two reads.
    n = 0;
    reads = {0x42, 0x42};
    CHECK(rig::sms::stable32([&] { return reads[n++]; }) == 0x42);
    CHECK(n == 2);
}

TEST_CASE("sms_sys: ZEXDOC's first tests through the shell") {
    const bool axi = GENERATE(false, true);  // the bare system, then the PYNQ-Z2's build
    INFO((axi ? "sms_axi, the ROM behind AXI" : "sms_sys"));
    const char* env = std::getenv("RS_TESTROMS");
    const std::string roms = env ? env : RS_TESTROMS;
    const auto golden = rig::sms::load_golden(RS_SMS_GOLDEN);
    auto g = std::find_if(golden.begin(), golden.end(), [](auto& x) { return x.id == "zexdoc"; });
    REQUIRE(g != golden.end());
    const auto rom = read_file(roms + "/" + g->path);
    if (rom.empty()) SKIP("no " << roms << "/" << g->path);
    auto link = axi ? rig::make_sms_axi_sim() : rig::make_sms_sim();
    const uint32_t id = axi ? RS_SMS_AXI_BUILD_ID : RS_SMS_BUILD_ID;
    auto r = rig::sms::zex_test(*link, *g, rom, 200, id);
    INFO(r.detail << " (" << r.notes << ")");
    CHECK(r.passed);
    CHECK(r.notes.find(" 0 bytes") == std::string::npos);
}

TEST_CASE("sms_sys: VDPTest's first page through the shell") {
    const bool axi = GENERATE(false, true);  // the bare system, then the PYNQ-Z2's build
    INFO((axi ? "sms_axi, the ROM behind AXI" : "sms_sys"));
    const char* env = std::getenv("RS_TESTROMS");
    const std::string roms = env ? env : RS_TESTROMS;
    const auto golden = rig::sms::load_golden(RS_SMS_GOLDEN);
    auto g = std::find_if(golden.begin(), golden.end(), [](auto& x) { return x.id == "vdptest-data"; });
    REQUIRE(g != golden.end());
    REQUIRE(!g->input.empty());
    const auto rom = read_file(roms + "/" + g->path);
    if (rom.empty()) SKIP("no " << roms << "/" << g->path);
    auto link = axi ? rig::make_sms_axi_sim() : rig::make_sms_sim();
    const uint32_t id = axi ? RS_SMS_AXI_BUILD_ID : RS_SMS_BUILD_ID;
    const auto audio = rig::sms::load_audio_golden(RS_SMS_AUDIO_GOLDEN);
    auto r = rig::sms::frame_test(*link, *g, rom, id, audio.at(g->id));
    INFO(r.detail << " (" << r.notes << ")");
    CHECK(r.passed);
    CHECK(r.crc32 == g->crc);
}

TEST_CASE("sms_sys: the cartridge RAM's writes are counted, and it reads back while stopped at a frame") {
    // rig-run play keeps a battery game's saves as it plays: it sees the game write its RAM
    // (cart_writes), stops it at a frame's end, reads the RAM and lets it run on. ZEXDOC writes its
    // text to the cartridge's RAM as it goes.
    const char* env = std::getenv("RS_TESTROMS");
    const std::string roms = env ? env : RS_TESTROMS;
    const auto golden = rig::sms::load_golden(RS_SMS_GOLDEN);
    auto g = std::find_if(golden.begin(), golden.end(), [](auto& x) { return x.id == "zexdoc"; });
    REQUIRE(g != golden.end());
    const auto rom = read_file(roms + "/" + g->path);
    if (rom.empty()) SKIP("no " << roms << "/" << g->path);
    auto link = rig::make_sms_sim();
    rig::shell::Client client(*link);
    rig::sms::Console sms(client);
    sms.hold_reset();
    REQUIRE_FALSE(sms.load(rom));
    CHECK(sms.cart_writes() == 0);
    sms.stop_frame(60);
    sms.run();
    sms.wait_stopped();
    const uint32_t w = sms.cart_writes();
    CHECK(w > 0);
    const auto ram = sms.cart_ram();
    CHECK(std::count(ram.begin(), ram.end(), 0) < static_cast<long>(ram.size()));
    CHECK(sms.cart_writes() == w);  // stopped, nothing counts
    // It runs on from there.
    sms.stop_frame(90);
    sms.wait_stopped();
    CHECK(sms.frames() == 90);
    CHECK(sms.cart_writes() >= w);
}

TEST_CASE("sms_sys: a cartridge too big for its room") {
    auto link = rig::make_sms_sim();
    rig::shell::Client client(*link);
    rig::sms::Console sms(client);
    CHECK(client.peek(rig::sms::kRegs + rig::sms::kRomRoom, 2) == std::vector<uint8_t>{18, 15});
    sms.hold_reset();
    CHECK(sms.load(std::vector<uint8_t>(512 * 1024, 0)) == std::string(rig::sms::Console::kNoRoom));
}
