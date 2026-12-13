// SPDX-License-Identifier: Apache-2.0
// The Master System against MesenCE's results for the test ROMs of
// testroms/manifest-sms.toml (harness/golden/sms_frames_crc32.txt): every ROM
// whose `needs` the system has so far runs from power-up, without a BIOS, on
// the console and a Sega-mapper cartridge (sms_cart_top), a T-state every 2
// clocks. A ROM checked by its text (check = "zex": ZEXDOC and ZEXALL, which
// print to the SDSC debug console and to cartridge RAM at once) must end with
// "Tests complete" and no " expected " (a test's CRC differing) in cartridge
// RAM from $8000, where MesenCE's check reads it, and the SDSC console must
// have printed the same text; it must end within twice the frames MesenCE
// took. Until the VDP (S3), frames are counts of T-states (sms's frame_end).
//
// ZEXDOC and ZEXALL take 267,420 and 316,800 frames in MesenCE, over an hour
// each in the sim: by default each runs to frame kShortFrames only, and the
// text so far must show no test failing. RS_SMS_LONG=1 runs them to the end.
// RS_SMS_ONLY=<id>[,<id>...] runs just those, RS_SMS_TRACE=1 prints the SDSC
// console's text as it comes. Skipped when the ROMs aren't fetched
// (testroms/fetch.py).
#include <catch2/catch_test_macros.hpp>

#include <verilated.h>

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "Vsms_cart_top.h"

namespace {

namespace fs = std::filesystem;

// What the system has so far (the manifest's `needs`; harness's rig::sms::system_has() is the same).
const std::set<std::string> kHas = {"cpu", "cart ram"};
constexpr long kShortFrames = 3000;

struct Rom {
    std::string id, check, result, path;
    long frames = 0;
    std::set<std::string> needs;
};

std::string unquote(std::string v) {
    v.erase(0, v.find_first_not_of(" \t"));
    v.erase(v.find_last_not_of(" \t\r") + 1);
    if (v.size() >= 2 && v.front() == '"' && v.back() == '"') v = v.substr(1, v.size() - 2);
    return v;
}

// The manifest's [[rom]] tables' `needs`, by id (its keys are one to a line).
std::map<std::string, std::set<std::string>> read_needs(const std::string& file) {
    std::map<std::string, std::set<std::string>> out;
    std::ifstream in(file);
    std::string line, id;
    bool rom = false;
    while (std::getline(in, line)) {
        if (line.rfind("[", 0) == 0) {
            rom = line.rfind("[[rom]]", 0) == 0;
            id.clear();
            continue;
        }
        auto eq = line.find('=');
        if (!rom || eq == std::string::npos || line[0] == '#') continue;
        std::string k = unquote(line.substr(0, eq)), v = unquote(line.substr(eq + 1));
        if (k == "id") id = v;
        if (k == "needs" && !id.empty()) {
            std::istringstream s(v);
            std::string n;
            while (std::getline(s, n, ',')) out[id].insert(unquote(n));
        }
    }
    return out;
}

// The golden list's lines: id model frames lines crc check result path [input=...].
std::vector<Rom> read_golden(const std::string& file, const std::map<std::string, std::set<std::string>>& needs) {
    std::vector<Rom> out;
    std::ifstream in(file);
    std::string line;
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream s(line);
        Rom r;
        std::string model, lines, crc;
        s >> r.id >> model >> r.frames >> lines >> crc >> r.check >> r.result >> r.path;
        auto it = needs.find(r.id);
        if (it != needs.end()) r.needs = it->second;
        out.push_back(r);
    }
    return out;
}

bool has_all(const std::set<std::string>& needs) {
    return std::all_of(needs.begin(), needs.end(), [](const std::string& n) { return kHas.count(n) != 0; });
}

struct Run {
    std::string sdsc;     // the SDSC console's text
    std::string cram;     // cartridge RAM's 16 KB from $8000
    long frames = 0;      // frames ended when it stopped
    long stop_frame = -1;  // ...when the SDSC console's "suspend emulation" came
    bool halted = false;
};

Run run(const std::vector<uint8_t>& image, long limit, bool trace) {
    auto ctx = std::make_unique<VerilatedContext>();
    auto m = std::make_unique<Vsms_cart_top>(ctx.get());
    int log2 = 14;
    while ((size_t{1} << log2) < image.size()) log2++;
    std::vector<uint8_t> rom(size_t{1} << log2, 0xFF);
    std::copy(image.begin(), image.end(), rom.begin());
    const uint32_t mask = static_cast<uint32_t>(rom.size() - 1);

    auto clock = [&] {
        uint32_t a = m->rom_addr & mask;  // block RAM: the address before the edge
        m->clk = 0;
        m->eval();
        m->clk = 1;
        m->eval();
        m->rom_q = rom[a];
        m->eval();
    };

    Run r;
    m->rom_log2 = static_cast<uint8_t>(log2);
    m->keys = 0;
    m->keys2 = 0;
    m->ce = 0;
    // Cartridge RAM zeroed (MesenCE's power-up: its RAM all 0s), through the shell port in reset.
    m->rst = 1;
    m->sh_sel = 1;
    m->sh_we = 1;
    m->sh_wdata = 0;
    for (uint32_t i = 0; i < 32768; i++) {
        m->sh_addr = static_cast<uint16_t>(i);
        clock();
    }
    m->sh_we = 0;
    clock();
    m->rst = 0;
    m->sh_sel = 0;
    clock();
    while (m->clearing) clock();

    bool phase = false;
    while (r.frames < limit) {
        m->ce = phase;
        phase = !phase;
        m->eval();
        bool ce = m->ce;
        if (ce && m->sdsc_valid) {
            char ch = static_cast<char>(m->sdsc_data);
            r.sdsc += ch;
            if (trace) std::fputc(ch, stderr);
        }
        bool stop = ce && m->sdsc_stop;
        bool fe = ce && m->frame_end;
        clock();
        if (fe) r.frames++;
        if (stop && r.stop_frame < 0) {
            r.stop_frame = r.frames;
            break;
        }
    }
    r.halted = m->cpu_halt;
    // Cartridge RAM from $8000 (bank 0): 16 KB, which ZEXALL-SMS clears to spaces before it prints.
    m->ce = 0;
    m->sh_sel = 1;
    for (uint32_t i = 0; i < 16384; i++) {
        m->sh_addr = static_cast<uint16_t>(i);
        clock();
        clock();
        r.cram += static_cast<char>(m->sh_q);
    }
    if (std::getenv("RS_SMS_TRACE"))
        std::fprintf(stderr, "cartridge RAM: %zu bytes to the first 0\n", r.cram.find('\0'));
    return r;
}

std::string trim(std::string s) {
    while (!s.empty() && (std::isspace(static_cast<unsigned char>(s.back())) || s.back() == '\0')) s.pop_back();
    return s;
}

std::string tail(const std::string& s, size_t n = 600) { return s.size() > n ? "..." + s.substr(s.size() - n) : s; }

} // namespace

TEST_CASE("Master System: the test ROMs' results match MesenCE's") {
    if (!fs::exists(fs::path(RS_TESTROMS) / "zexall-sms")) SKIP("test ROMs not found: run testroms/fetch.py");
    auto needs = read_needs(RS_SMS_MANIFEST);
    auto golden = read_golden(RS_SMS_GOLDEN, needs);
    const bool long_run = std::getenv("RS_SMS_LONG") != nullptr;
    const bool trace = std::getenv("RS_SMS_TRACE") != nullptr;
    std::string only = std::getenv("RS_SMS_ONLY") ? std::string(",") + std::getenv("RS_SMS_ONLY") + "," : "";

    std::vector<Rom> todo;
    for (const auto& g : golden)
        if (g.check == "zex" && has_all(g.needs) && (only.empty() || only.find("," + g.id + ",") != std::string::npos))
            todo.push_back(g);
    REQUIRE(!todo.empty());

    std::vector<Run> runs(todo.size());
    std::vector<std::thread> pool;
    for (size_t i = 0; i < todo.size(); i++)
        pool.emplace_back([&, i] {
            std::ifstream f(fs::path(RS_TESTROMS) / todo[i].path, std::ios::binary);
            std::vector<uint8_t> image((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
            // MesenCE's result came 30 frames before the golden line's frame (sms_frames.py's margin).
            long mesen = todo[i].frames - 30;
            runs[i] = image.empty() ? Run{} : run(image, long_run ? 2 * mesen : kShortFrames, trace);
        });
    for (auto& t : pool) t.join();

    for (size_t i = 0; i < todo.size(); i++) {
        const Rom& g = todo[i];
        const Run& r = runs[i];
        long mesen = g.frames - 30;
        INFO(g.id << ": " << r.frames << " frames (MesenCE's result at " << mesen << "), the SDSC console's text:\n"
                  << tail(r.sdsc));
        CHECK(!r.sdsc.empty());
        CHECK(r.sdsc.find(" expected ") == std::string::npos);
        // The text, as MesenCE's check takes it (tools/mesen/sms_frames.py): to its last character that
        // isn't white space. ZEXALL-SMS turns each \r into \n for the SDSC console only.
        std::string cram = trim(r.cram), sdsc = trim(r.sdsc);
        std::replace(cram.begin(), cram.end(), '\r', '\n');
        // Each character goes to the SDSC console first, then to cartridge RAM: a run stopped at a
        // limit can stop between the two.
        if (long_run) CHECK(cram == sdsc);
        else CHECK((sdsc.compare(0, cram.size(), cram) == 0 && sdsc.size() - cram.size() <= 1));
        if (long_run) {
            CHECK(r.stop_frame >= 0);
            CHECK(r.sdsc.find("Tests complete") != std::string::npos);
            CHECK(cram.find("Tests complete") != std::string::npos);
            CHECK((g.result == "pass") == (r.sdsc.find(" expected ") == std::string::npos));
        }
        std::printf("%s: %ld frames%s, %zu bytes of text\n", g.id.c_str(), r.frames,
                    r.stop_frame >= 0 ? " (done)" : "", r.sdsc.size());
    }
}
