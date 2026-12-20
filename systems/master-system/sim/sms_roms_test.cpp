// SPDX-License-Identifier: Apache-2.0
// The Master System against MesenCE's results for the test ROMs of
// testroms/manifest-sms.toml (harness/golden/sms_frames_crc32.txt): every ROM
// whose `needs` the system has so far runs from power-up, without a BIOS, on
// the console and a Sega-mapper cartridge (sms_cart_top), a master clock tick
// every 2 clocks, with its input script (the keys held from each frame on).
//
// A ROM checked by its frame (check = "frame") must give MesenCE's CRC-32 at
// the golden line's frame: the picture's pixels as sms_sys takes them (2 bytes
// a pixel, the colour as CRAM holds it, then 0, row by row). The ROMs that
// share a file and an input script share a run. RS_SMS_DUMP=<dir> writes each
// checked frame to <dir>/<id>.txt as `sms_frames.py --dump` writes MesenCE's,
// for `tools/frame.py --system sms diff`.
//
// A ROM checked by its text (check = "zex": ZEXDOC and ZEXALL, which print to
// the SDSC debug console and to cartridge RAM at once) must end with "Tests
// complete" and no " expected " (a test's CRC differing) in cartridge RAM from
// $8000, where MesenCE's check reads it, and the SDSC console must have
// printed the same text; it must end within twice the frames MesenCE took.
// ZEXDOC and ZEXALL take 267,420 and 316,800 frames in MesenCE, hours each in
// the sim: by default each runs to frame kShortFrames only, and the text so
// far must show no test failing. RS_SMS_LONG=1 runs them to the end.
//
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
#include "rig/sms.hpp"

namespace {

namespace fs = std::filesystem;

// What the system has so far (the manifest's `needs`; harness's rig::sms::system_has() is the same).
const std::set<std::string> kHas = {"cpu", "cart ram", "vdp", "io", "memory control", "line interrupt", "psg", "eeprom"};
constexpr long kShortFrames = 3000;

struct Rom {
    std::string id, check, result, path, input;
    long frames = 0;
    int lines = 0;
    uint32_t crc = 0;
    bool gg = false;      // model gg: a Game Gear
    bool eeprom = false;  // a 93C46 on the cartridge (the line's `eeprom`)
    std::set<std::string> needs;
};

// An input script ("frame:keys, ..."): the keys held from each frame on.
std::vector<std::pair<long, uint8_t>> parse_input(const std::string& v) {
    std::vector<std::pair<long, uint8_t>> out;
    std::istringstream s(v);
    std::string item;
    while (std::getline(s, item, ',')) {
        auto c = item.find(':');
        if (c != std::string::npos) out.emplace_back(std::stol(item.substr(0, c)), static_cast<uint8_t>(std::stoi(item.substr(c + 1))));
    }
    return out;
}

// CRC-32 (zlib's), as crc32 and sms_frames.py take it.
uint32_t crc_update(uint32_t c, uint8_t b) {
    c ^= b;
    for (int k = 0; k < 8; k++) c = c & 1 ? (c >> 1) ^ 0xEDB88320u : c >> 1;
    return c;
}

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

// The golden list's lines: id model frames lines crc check result path [input=...] [eeprom].
std::vector<Rom> read_golden(const std::string& file, const std::map<std::string, std::set<std::string>>& needs) {
    std::vector<Rom> out;
    std::ifstream in(file);
    std::string line;
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream s(line);
        Rom r;
        std::string model, crc, extra;
        s >> r.id >> model >> r.frames >> r.lines >> crc >> r.check >> r.result >> r.path;
        r.crc = static_cast<uint32_t>(std::stoul(crc, nullptr, 16));
        r.gg = model == "gg";
        for (size_t i; (i = r.path.find("%20")) != std::string::npos;) r.path.replace(i, 3, " ");
        while (s >> extra) {
            if (extra.rfind("input=", 0) == 0) r.input = extra.substr(6);
            if (extra == "eeprom") r.eeprom = true;
        }
        auto it = needs.find(r.id);
        if (it != needs.end()) r.needs = it->second;
        out.push_back(r);
    }
    return out;
}

bool has_all(const std::set<std::string>& needs) {
    return std::all_of(needs.begin(), needs.end(), [](const std::string& n) { return kHas.count(n) != 0; });
}

struct Frame {
    uint32_t crc = 0;
    uint32_t sound = 0;  // the sound's CRC to this frame's end (sms_sys's register 30)
    int lines = 0;
    int width = 256;               // 160 on the Game Gear
    std::vector<uint16_t> pixels;  // `width` a line, as many lines as it has
};

struct Run {
    std::string sdsc;     // the SDSC console's text
    std::string cram;     // cartridge RAM's 16 KB from $8000
    long frames = 0;      // frames ended when it stopped
    long stop_frame = -1;  // ...when the SDSC console's "suspend emulation" came
    bool halted = false;
    std::map<long, Frame> at;  // the frames asked for, by the count of frames ended
    // At each write to the PSG: "<frame> <T-state> <state>", the T-state its instruction started
    // at (T-states before it) and the PSG's state then, as MesenCE's Lua shows it
    // there: the latched register, each tone's reload, timer, output and volume, then the noise's
    // control, timer, LFSR, its input bit, output and volume.
    std::vector<std::string> psg;
};

// The PSG's state from sms_cart_top's psg_state, as MesenCE's Lua shows its own.
std::string psg_state(const VlWide<4>& w) {
    auto bits = [&](int lo, int n) {
        uint64_t v = 0;
        for (int i = 0; i < n; i++) v |= uint64_t((w[(lo + i) / 32] >> ((lo + i) % 32)) & 1) << i;
        return static_cast<unsigned>(v);
    };
    // {vols 16, nout, lfsr_in, lfsr 16, ntimer 10, ctl 3, out 3, timer 30, reload 30, latch 3}
    const unsigned latch = bits(0, 3);
    std::string t = std::to_string(latch);
    for (int i = 0; i < 3; i++) {
        t += " " + std::to_string(bits(3 + 10 * i, 10)) + " " + std::to_string(bits(33 + 10 * i, 10)) + " " +
             std::to_string(bits(63 + i, 1)) + " " + std::to_string(bits(97 + 4 * i, 4));
    }
    t += " " + std::to_string(bits(66, 3)) + " " + std::to_string(bits(69, 10)) + " " + std::to_string(bits(79, 16)) +
         " " + std::to_string(bits(95, 1)) + " " + std::to_string(bits(96, 1)) + " " + std::to_string(bits(109, 4));
    return t;
}

// Runs from power-up until `limit` frames have ended (or, `zex`, the SDSC console's "suspend
// emulation"), with the input script, keeping the frames `want` asks for. With `gg`, a Game Gear,
// whose frames are its screen: the middle 160 x 144 of the display's window, as sms_sys takes them.
// With `eeprom`, the cartridge has a 93C46 (mapper_for gives it to the games it knows).
Run run(const std::vector<uint8_t>& image, long limit, bool trace, bool zex,
        const std::vector<std::pair<long, uint8_t>>& input = {}, const std::set<long>& want = {},
        bool gg = false, bool eeprom = false) {
    auto ctx = std::make_unique<VerilatedContext>();
    auto m = std::make_unique<Vsms_cart_top>(ctx.get());
    int log2 = 13;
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
    m->mapper = eeprom ? rig::sms::kEeprom : rig::sms::mapper_for(image);
    m->gg = gg;
    m->keys = 0;
    m->keys2 = 0;
    m->ce_m = 0;
    // Cartridge RAM zeroed (MesenCE's power-up: its RAM all 0s), through the shell port in reset; a
    // 93C46's words a new chip's $FFFF.
    m->rst = 1;
    m->sh_sel = 1;
    m->sh_we = 1;
    for (uint32_t i = 0; i < 32768; i++) {
        m->sh_addr = static_cast<uint16_t>(i);
        m->sh_wdata = m->mapper == rig::sms::kEeprom && i < rig::sms::kEepromBytes ? 0xFF : 0;
        clock();
    }
    m->sh_we = 0;
    clock();
    m->rst = 0;
    m->sh_sel = 0;
    clock();
    while (m->clearing) clock();

    Frame f;
    uint32_t crc = 0xFFFFFFFFu;
    f.pixels.assign(256 * 240, 0);
    size_t next_key = 0;
    bool phase = false;
    long tstates = 0;
    uint32_t sound = 0xFFFFFFFFu;  // the PSG's mix at each tick, 16 bits low byte first, as sms_sys's
    struct Snap { long t; VlWide<4> w; };
    std::vector<Snap> ring(32);  // the PSG's state after each of the last 32 T-states
    long start = 0;              // T-states before the instruction running now
    while (r.frames < limit) {
        while (next_key < input.size() && input[next_key].first <= r.frames) m->keys = input[next_key++].second;
        m->ce_m = !phase;
        phase = !phase;
        m->eval();
        if (m->sdsc_valid) {
            char ch = static_cast<char>(m->sdsc_data);
            r.sdsc += ch;
            if (trace) std::fputc(ch, stderr);
        }
        if (!gg && m->pix_we) {
            crc = crc_update(crc_update(crc, m->pix_color & 0xFF), m->pix_color >> 8);
            if (m->pix_y < 240) f.pixels[m->pix_y * 256 + m->pix_x] = m->pix_color;
        }
        if (gg && m->vid_we && m->vid_x >= 48 && m->vid_x < 208 && m->vid_y >= 48 && m->vid_y < 192) {
            crc = crc_update(crc_update(crc, m->vid_color & 0xFF), m->vid_color >> 8);
            f.pixels[(m->vid_y - 48) * 160 + (m->vid_x - 48)] = m->vid_color;
        }
        bool stop = m->sdsc_stop;
        bool fe = m->frame_end;
        int lines = gg ? 144 : m->lines;
        bool psg_wr = m->psg_wr;
        if (m->psg_tick) sound = crc_update(crc_update(sound, m->psg_mix & 0xFF), m->psg_mix >> 8);
        bool ce = m->ce;
        if (ce) tstates++;
        if (ce && m->cpu_boundary) start = tstates - 1;
        if (psg_wr) {
            const Snap& at = ring[start & 31];
            r.psg.push_back(std::to_string(r.frames) + " " + std::to_string(at.t) + " " + psg_state(at.w));
        }
        clock();
        if (ce) ring[tstates & 31] = {tstates, m->psg_state};
        if (fe) {
            r.frames++;
            if (want.count(r.frames)) {
                Frame k;
                k.crc = ~crc;
                k.sound = ~sound;
                k.lines = lines;
                k.width = gg ? 160 : 256;
                k.pixels.assign(f.pixels.begin(), f.pixels.begin() + k.width * lines);
                r.at[r.frames] = k;
            }
            crc = 0xFFFFFFFFu;
        }
        if (zex && stop && r.stop_frame < 0) {
            r.stop_frame = r.frames;
            break;
        }
    }
    r.halted = m->cpu_halt;
    // Cartridge RAM from $8000 (bank 0): 16 KB, which ZEXALL-SMS clears to spaces before it prints.
    m->ce_m = 0;
    clock();
    clock();
    m->sh_sel = 1;
    for (uint32_t i = 0; i < 16384; i++) {
        m->sh_addr = static_cast<uint16_t>(i);
        clock();
        clock();
        r.cram += static_cast<char>(m->sh_q);
    }
    return r;
}

std::string trim(std::string s) {
    while (!s.empty() && (std::isspace(static_cast<unsigned char>(s.back())) || s.back() == '\0')) s.pop_back();
    return s;
}

std::string tail(const std::string& s, size_t n = 600) { return s.size() > n ? "..." + s.substr(s.size() - n) : s; }

} // namespace

TEST_CASE("Master System: the test ROMs' frames match MesenCE's") {
    // RS_SMS_GOLDEN_LIST=<file> with RS_SMS_ROMS=<dir> runs another list's frame checks instead (games,
    // say, with no needs and no sound to check), to dump their frames (RS_SMS_DUMP) beside MesenCE's.
    const char* other = std::getenv("RS_SMS_GOLDEN_LIST");
    const fs::path roms = other && std::getenv("RS_SMS_ROMS") ? fs::path(std::getenv("RS_SMS_ROMS")) : fs::path(RS_TESTROMS);
    if (!other && !fs::exists(roms / "flubba-vdp")) SKIP("test ROMs not found: run testroms/fetch.py");
    auto needs = read_needs(RS_SMS_MANIFEST);
    auto golden = read_golden(other ? other : RS_SMS_GOLDEN, needs);
    std::string only = std::getenv("RS_SMS_ONLY") ? std::string(",") + std::getenv("RS_SMS_ONLY") + "," : "";
    const char* dump = std::getenv("RS_SMS_DUMP");

    // The ROMs to run, a run for each file and input script.
    std::map<std::pair<std::string, std::string>, std::vector<Rom>> groups;
    for (const auto& g : golden)
        if (g.check == "frame" && has_all(g.needs) && (only.empty() || only.find("," + g.id + ",") != std::string::npos))
            groups[{g.path, g.input}].push_back(g);
    if (groups.empty()) SKIP("no frame-checked ROMs selected");

    std::vector<std::pair<std::string, std::string>> keys;
    for (auto& [k, v] : groups) keys.push_back(k);
    std::vector<Run> runs(keys.size());
    std::vector<std::thread> pool;
    for (size_t i = 0; i < keys.size(); i++)
        pool.emplace_back([&, i] {
            std::ifstream f(roms / keys[i].first, std::ios::binary);
            std::vector<uint8_t> image((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
            std::set<long> want;
            long last = 0;
            for (const auto& g : groups[keys[i]]) { want.insert(g.frames); last = std::max(last, g.frames); }
            runs[i] = image.empty() ? Run{}
                                    : run(image, last, false, false, parse_input(keys[i].second), want,
                                          groups[keys[i]].front().gg, groups[keys[i]].front().eeprom);
        });
    for (auto& t : pool) t.join();

    // The sound's CRC at each checked frame must be harness/golden/sms_audio_crc32.txt's, which
    // RS_SMS_AUDIO_OUT=<file> writes instead, after an intended change to the sound. MesenCE has no
    // equivalent: the PSG's check against MesenCE is its state at each write (below).
    const char* audio_out = std::getenv("RS_SMS_AUDIO_OUT");
    std::map<std::string, std::pair<long, uint32_t>> audio_golden, audio_got;
    {
        std::ifstream a(RS_SMS_AUDIO_GOLDEN);
        std::string l;
        while (std::getline(a, l)) {
            if (l.empty() || l[0] == '#') continue;
            std::istringstream ls(l);
            std::string id, c;
            long fr = 0;
            ls >> id >> fr >> c;
            audio_golden[id] = {fr, static_cast<uint32_t>(std::stoul(c, nullptr, 16))};
        }
    }

    for (size_t i = 0; i < keys.size(); i++)
        for (const auto& g : groups[keys[i]]) {
            auto it = runs[i].at.find(g.frames);
            INFO(g.id << " (" << g.path << ") at frame " << g.frames);
            REQUIRE(it != runs[i].at.end());
            const Frame& f = it->second;
            if (dump) {
                std::ofstream o(fs::path(dump) / (g.id + ".txt"));
                for (int y = 0; y < f.lines; y++) {
                    for (int x = 0; x < f.width; x++) {
                        char h[8];
                        std::snprintf(h, sizeof h, g.gg ? (x ? " %03x" : "%03x") : (x ? " %02x" : "%02x"),
                                      f.pixels[y * f.width + x]);
                        o << h;
                    }
                    o << "\n";
                }
            }
            std::printf("%s: frame %ld, %d lines, CRC %08x (MesenCE's %08x), sound %08x\n", g.id.c_str(), g.frames,
                        f.lines, f.crc, g.crc, f.sound);
            CHECK(f.lines == g.lines);
            CHECK(f.crc == g.crc);
            audio_got[g.id] = {g.frames, f.sound};
            if (!audio_out && !other) {
                auto a = audio_golden.find(g.id);
                CHECK(a != audio_golden.end());
                if (a != audio_golden.end()) {
                    CHECK(a->second.first == g.frames);
                    CHECK(a->second.second == f.sound);
                }
            }
        }
    if (audio_out && only.empty() && !other) {
        std::ofstream o(audio_out);
        o << "# The sound's CRC-32 at each frame-checked ROM's golden frame, from the sim: id, the frame, the CRC\n"
             "# of the PSG's mix at each of its ticks since reset (sms_sys's register 30). Written by\n"
             "# systems/master-system's sms_roms_test (RS_SMS_AUDIO_OUT); the boards must give the same.\n";
        for (const auto& [id, v] : audio_got) {
            char c[16];
            std::snprintf(c, sizeof c, "0x%08x", v.second);
            o << id << " " << v.first << " " << c << "\n";
        }
    }
}

TEST_CASE("Master System: ZEXDOC and ZEXALL match MesenCE's results") {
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
            runs[i] = image.empty() ? Run{} : run(image, long_run ? 2 * mesen : kShortFrames, trace, true);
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

TEST_CASE("Master System: the PSG's state at each write matches MesenCE's") {
    // harness/golden/sms_psg_crc32.txt (tools/mesen/sms_psg.py): id, frames, writes, the CRC-32 of a
    // line a write, "<T-states before its instruction> <the PSG's state>\n". The ROM's path and input
    // come from its frame check's line. RS_SMS_PSG_DUMP=<dir> writes <id>.psg, the lines with each
    // write's frame first, as sms_psg.py --dump prints them.
    if (!fs::exists(fs::path(RS_TESTROMS) / "sms-roms")) SKIP("test ROMs not found: run testroms/fetch.py");
    const fs::path roms_dir = RS_TESTROMS;
    const auto frames = read_golden(RS_SMS_GOLDEN, {});
    std::ifstream in(RS_SMS_PSG_GOLDEN);
    REQUIRE(in);
    const char* dump = std::getenv("RS_SMS_PSG_DUMP");
    std::string line;
    int n = 0;
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream ls(line);
        std::string id, crc;
        long want_frames = 0;
        size_t writes = 0;
        ls >> id >> want_frames >> writes >> crc;
        auto f = std::find_if(frames.begin(), frames.end(), [&](const Rom& r) { return r.id == id; });
        INFO(id);
        REQUIRE(f != frames.end());
        const fs::path p = roms_dir / f->path;
        REQUIRE(fs::exists(p));
        std::ifstream rf(p, std::ios::binary);
        std::vector<uint8_t> image((std::istreambuf_iterator<char>(rf)), std::istreambuf_iterator<char>());
        Run r = run(image, want_frames, false, false, parse_input(f->input), {}, f->gg, f->eeprom);
        uint32_t c = 0xFFFFFFFFu;
        std::ofstream d;
        if (dump) d.open(fs::path(dump) / (id + ".psg"));
        for (const auto& l : r.psg) {
            const std::string t = l.substr(l.find(' ') + 1) + "\n";  // without the frame
            for (char ch : t) c = crc_update(c, static_cast<uint8_t>(ch));
            if (dump) d << l << "\n";
        }
        char got[16];
        std::snprintf(got, sizeof got, "0x%08x", ~c);
        std::printf("%-12s %zu writes in %ld frames, %s (MesenCE %zu, %s)\n", id.c_str(), r.psg.size(), want_frames,
                    got, writes, crc.c_str());
        CHECK(r.psg.size() == writes);
        CHECK(std::string(got) == crc);
        n++;
    }
    CHECK(n > 0);
}
