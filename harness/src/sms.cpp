// SPDX-License-Identifier: Apache-2.0
#include "rig/sms.hpp"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <fstream>
#include <span>
#include <sstream>
#include <tuple>

#include "rig/crc32.hpp"

namespace rig::sms {

namespace {

std::string hex(uint32_t x, int digits) {
    char s[16];
    std::snprintf(s, sizeof s, "0x%0*x", digits, x);
    return s;
}

std::string spaces(std::string p) {
    for (size_t i; (i = p.find("%20")) != std::string::npos;) p.replace(i, 3, " ");
    return p;
}

std::string trim(std::string s) {
    while (!s.empty() && (std::isspace(static_cast<unsigned char>(s.back())) || s.back() == '\0')) s.pop_back();
    return s;
}

// Where the SDSC console's text and cartridge RAM's part, for a failure's detail.
std::string differ(const std::string& sdsc, const std::string& cram) {
    size_t i = 0;
    while (i < sdsc.size() && i < cram.size() && sdsc[i] == cram[i]) i++;
    auto at = [&](const std::string& t) {
        std::string s = t.substr(i, 40);
        for (char& c : s)
            if (c == '\n') c = '|';
        return '"' + s + '"';
    };
    return "cartridge RAM's text (" + std::to_string(cram.size()) + " bytes) differs from the SDSC console's (" +
           std::to_string(sdsc.size()) + ") from byte " + std::to_string(i) + ": " + at(cram) + ", " + at(sdsc);
}

} // namespace

void Console::put32(uint32_t reg, uint32_t v, int bytes) {
    std::vector<uint8_t> b;
    for (int i = 0; i < bytes; i++) b.push_back(static_cast<uint8_t>(v >> (8 * i)));
    c_.poke(kRegs + reg, b);
}
uint32_t stable32(const std::function<uint32_t()>& read) {
    uint32_t a = read();
    for (;;) {
        const uint32_t b = read();
        if (b == a) return b;
        a = b;
    }
}

uint32_t Console::get32(uint32_t reg) {
    auto b = c_.peek(kRegs + reg, 4);
    return b[0] | b[1] << 8 | b[2] << 16 | static_cast<uint32_t>(b[3]) << 24;
}
void Console::hold_reset() { put32(kCtrl, 2, 1); }

Mapper mapper_for(const std::vector<uint8_t>& rom) {
    // MAME's gamegear.xml, its `eeprom` slot: The Majors Pro Baseball, Nomo's World Series Baseball,
    // Pro Yakyuu GG League and '94, World Series Baseball '95, World Series Baseball v1 and v0.
    static constexpr uint32_t kEepromCrcs[] = {0x36ebcd6d, 0x4ed45bda, 0xa1a19135, 0x2da8e943,
                                               0x578a8a38, 0xbb38cfd7, 0x3d8d0dd6};
    Crc32 c;
    c.update(rom);
    if (std::ranges::find(kEepromCrcs, c.value()) != std::end(kEepromCrcs)) return kEeprom;
    if (rom.size() > 0x8000) {
        const uint32_t sum = rom[0x7FE6] | rom[0x7FE7] << 8, complement = rom[0x7FE8] | rom[0x7FE9] << 8;
        if (sum + complement == 0x10000) return kCodemasters;
    }
    return rom.size() <= 0xC000 ? kNoMapper : kSega;
}

std::optional<std::string> Console::load(const std::vector<uint8_t>& rom, const std::vector<uint8_t>* sav, bool gg,
                                         std::optional<Mapper> mapper) {
    const Mapper m = mapper ? *mapper : mapper_for(rom);
    int log2 = 13;
    while ((size_t{1} << log2) < rom.size()) log2++;
    if (log2 > c_.peek(kRegs + kRomRoom, 1)[0]) return std::string(kNoRoom);
    // The ROM's size, its mapper and the model (a Game Gear), written while held in reset.
    put32(kRomLog2, static_cast<uint32_t>(log2) | static_cast<uint32_t>(m) << 8 | uint32_t{gg} << 16, 3);
    std::vector<uint8_t> padded(rom);
    padded.resize(size_t{1} << log2, 0xFF);
    const std::vector<uint8_t>& image = padded;
    std::vector<uint8_t> ram(kCartRamSize, 0);
    if (m == kEeprom) std::fill_n(ram.begin(), kEepromBytes, 0xFF);
    if (sav) std::copy_n(sav->begin(), std::min(sav->size(), ram.size()), ram.begin());
    for (auto [addr, data, what] : {std::tuple{kCart, &image, "cartridge"}, std::tuple{kCartRam, static_cast<const std::vector<uint8_t>*>(&ram), "cartridge RAM"}}) {
        c_.write(addr, *data);
        Crc32 want;
        want.update(*data);
        uint32_t got = c_.crc(addr, static_cast<uint32_t>(data->size()));
        if (got != want.value())
            return std::string("the uploaded ") + what + " has CRC " + hex(got, 8) + ", expected " +
                   hex(want.value(), 8);
    }
    return std::nullopt;
}

void Console::set_keys(uint8_t keys, uint8_t keys2) { c_.poke(kRegs + kKeys, std::vector<uint8_t>{keys, keys2}); }
void Console::stop_frame(uint32_t n) { put32(kStopFrame, n); }
void Console::run() { put32(kCtrl, 1, 1); }
uint8_t Console::status() { return c_.peek(kRegs + kStatus, 1)[0]; }
uint32_t Console::frames() { return stable32([&] { return get32(kFrames); }); }
uint32_t Console::cycles() { return get32(kCycles); }  // changes every T-state: only for the stall check
uint32_t Console::frame_crc() { return get32(kFrameCrc); }
int Console::frame_lines() { return static_cast<int>(get32(kFrameLines) & 0x1FF); }
uint32_t Console::sound_crc() { return get32(kSoundCrc); }
std::pair<uint32_t, uint32_t> Console::pcm() { return {get32(kPcmCrc), get32(kPcmCount)}; }
void Console::run_to_frame(uint32_t n) {
    stop_frame(n);
    run();
    uint32_t last = 0, still = 0;
    while (!(status() & kStopped)) {
        const uint32_t now = cycles();
        still = now == last ? still + 1 : 0;
        last = now;
        if (still > 50) throw RigError("the system stopped counting T-states at " + std::to_string(now));
    }
}
uint16_t Console::pc() { return static_cast<uint16_t>(get32(kPc - 2) >> 16); }
uint32_t Console::sdsc_count() { return stable32([&] { return get32(kSdscCount); }); }

std::vector<uint8_t> Console::sdsc(uint32_t from) {
    const uint32_t n = sdsc_count();
    if (n - from > kSdscSize) from = n - kSdscSize;
    std::vector<uint8_t> out;
    for (uint32_t i = from; i < n;) {
        const uint32_t at = i % kSdscSize;
        const uint32_t len = std::min(n - i, kSdscSize - at);
        auto b = c_.read(kSdsc + at, len);
        out.insert(out.end(), b.begin(), b.end());
        i += len;
    }
    return out;
}

std::vector<uint8_t> Console::cart_ram() { return c_.read(kCartRam, kCartRamSize); }

void Console::pace(bool on) { put32(kVideo, on ? 1 : 0, 1); }

void Console::arm_video_crc(uint32_t index) {
    put32(kVcapFrame, index);
    put32(kVideo, 3, 1);  // pacing on, and take the CRC
}

Video Console::video() {
    Video v;
    v.valid = status() & kVideoCrcValid;
    v.whole = c_.peek(kRegs + kVideoWhole, 1)[0] & 1;
    v.crc = get32(kVideoCrc);
    auto n = c_.peek(kRegs + kVideoShown, 6);
    v.shown = static_cast<uint16_t>(n[0] | n[1] << 8);
    v.late = static_cast<uint16_t>(n[2] | n[3] << 8);
    v.overrun = static_cast<uint16_t>(n[4] | n[5] << 8);
    return v;
}

uint32_t Console::waits() { return get32(kWaits); }
uint32_t Console::cart_writes() { return get32(kCartWrites); }

void Console::wait_stopped() {
    // Keeping pace, the system waits up to a display frame for its request, without counting.
    uint32_t last = 0, still = 0;
    while (!(status() & kStopped)) {
        const uint32_t now = cycles();
        still = now == last ? still + 1 : 0;
        last = now;
        if (still > 1000) throw RigError("the system stopped counting T-states at " + std::to_string(now));
    }
}

std::vector<Golden> load_golden(const std::string& file) {
    std::ifstream f(file);
    if (!f) throw RigError("can't read " + file);
    std::vector<Golden> out;
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream s(line);
        Golden g;
        std::string crc;
        s >> g.id >> g.model >> g.frames >> g.lines >> crc >> g.check >> g.result >> g.path;
        if (!s) throw RigError(file + ": bad line: " + line);
        g.crc = static_cast<uint32_t>(std::stoul(crc, nullptr, 16));
        g.path = spaces(g.path);
        for (std::string extra; s >> extra;) {
            if (extra == "again") g.again = true;
            if (extra == "eeprom") g.eeprom = true;
            if (extra.rfind("sav=", 0) == 0) g.sav = spaces(extra.substr(4));
            if (extra.rfind("savcrc=", 0) == 0) g.savcrc = static_cast<uint32_t>(std::stoul(extra.substr(7), nullptr, 16));
            if (extra.rfind("input=", 0) != 0) continue;
            std::istringstream in(extra.substr(6));
            for (std::string item; std::getline(in, item, ',');) {
                auto c = item.find(':');
                if (c == std::string::npos) throw RigError(file + ": bad input script: " + line);
                g.input.emplace_back(static_cast<uint32_t>(std::stoul(item.substr(0, c))),
                                     static_cast<uint8_t>(std::stoul(item.substr(c + 1))));
            }
        }
        out.push_back(g);
    }
    return out;
}

std::map<std::string, std::set<std::string>> load_needs(const std::string& manifest) {
    std::ifstream f(manifest);
    if (!f) throw RigError("can't read " + manifest);
    std::map<std::string, std::set<std::string>> out;
    std::string line, id;
    bool rom = false;
    auto unquote = [](const std::string& v) {
        auto a = v.find('"'), b = v.rfind('"');
        return a == std::string::npos || b <= a ? v : v.substr(a + 1, b - a - 1);
    };
    while (std::getline(f, line)) {
        if (!line.empty() && line[0] == '[') {
            rom = line.rfind("[[rom]]", 0) == 0;
            id.clear();
            continue;
        }
        auto eq = line.find(" = ");
        if (!rom || eq == std::string::npos) continue;
        std::string k = line.substr(0, eq), v = line.substr(eq + 3);
        if (k == "id") {
            id = unquote(v);
            out[id];
        } else if (k == "needs" && !id.empty()) {
            std::istringstream s(unquote(v));
            std::string n;
            while (std::getline(s, n, ',')) {
                n.erase(0, n.find_first_not_of(' '));
                out[id].insert(n);
            }
        }
    }
    return out;
}

const std::set<std::string>& system_has() {
    static const std::set<std::string> has = {"cpu", "cart ram", "vdp", "io", "memory control", "line interrupt", "psg", "eeprom"};
    return has;
}

bool ZexText::complete() const {
    return sdsc.find("Tests complete") != std::string::npos && cram.find("Tests complete") != std::string::npos;
}
bool ZexText::failed() const {
    return sdsc.find(" expected ") != std::string::npos || cram.find(" expected ") != std::string::npos;
}

TestResult zex_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom, uint32_t frames,
                    std::optional<uint32_t> build_id) {
    TestResult r;
    r.name = g.id;
    auto t0 = std::chrono::steady_clock::now();
    shell::Client client(link);
    Console sms(client);

    auto finish = [&](std::string detail) {
        r.passed = detail.empty();
        r.detail = std::move(detail);
        r.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        if (!r.notes.empty()) r.notes += "; ";
        r.notes += std::to_string(client.stats.commands) + " commands in " + std::to_string(client.stats.attempts) +
                   " attempts";
        return r;
    };

    try {
        if (g.model != "sms") return finish("a ROM for the " + g.model);
        if (g.check != "zex") return finish("the " + g.check + " check isn't supported yet");
        auto info = client.info();
        if (info.version != shell::kVersion)
            return finish("shell protocol version " + std::to_string(info.version) + ", expected " +
                          std::to_string(shell::kVersion));
        if (build_id && info.build_id != *build_id)
            return finish("build ID " + hex(info.build_id, 8) + ", expected " + hex(*build_id, 8) +
                          ": the wrong bitstream is loaded");
        sms.hold_reset();
        if (auto e = sms.load(rom)) return finish(*e);
        r.bytes = rom.size();
        sms.set_keys(0);

        // MesenCE's result came kMargin frames before its golden frame.
        const uint32_t mesen = g.frames - kMargin;
        const uint32_t limit = frames ? frames : 2 * mesen;
        sms.stop_frame(limit);
        sms.run();
        ZexText text;
        uint32_t got = 0, last = 0, still = 0;
        // The SDSC console's bytes as they come (its buffer keeps the last 2,048), until the ROM
        // suspends it as it ends, or the limit.
        for (;;) {
            const uint8_t st = sms.status();
            auto b = sms.sdsc(got);
            got += static_cast<uint32_t>(b.size());
            text.sdsc.append(b.begin(), b.end());
            if (st & (kStopped | kSdscStop)) break;
            const uint32_t now = sms.cycles();
            still = now == last ? still + 1 : 0;
            last = now;
            if (still > 50) throw RigError("the system stopped counting T-states at " + std::to_string(now));
        }
        uint32_t at = sms.frames();
        // Stop at the next frame to read cartridge RAM.
        if (!(sms.status() & kStopped)) {
            sms.stop_frame(at + 1);
            while (!(sms.status() & kStopped)) {}
            auto b = sms.sdsc(got);
            text.sdsc.append(b.begin(), b.end());
        }
        // Cartridge RAM's 16 KB from $8000, which ZEXALL-SMS clears to spaces before it prints: the text
        // is to its last character that isn't white space, as MesenCE's check takes it
        // (tools/mesen/sms_frames.py). ZEXALL-SMS turns each \r into \n for the SDSC console only.
        const auto ram = sms.cart_ram();
        text.cram = trim(std::string(ram.begin(), ram.begin() + 16384));
        text.sdsc = trim(text.sdsc);
        std::string cram_n = text.cram;
        std::replace(cram_n.begin(), cram_n.end(), '\r', '\n');

        Crc32 crc;
        crc.update(std::span(reinterpret_cast<const uint8_t*>(text.sdsc.data()), text.sdsc.size()));
        r.crc32 = crc.value();
        r.notes = std::to_string(at) + " frames, " + std::to_string(text.sdsc.size()) + " bytes of text";
        if (text.sdsc.empty()) return finish("nothing came on the SDSC console");
        if (text.failed()) {
            auto e = text.sdsc.find(" expected ");
            auto s = text.sdsc.rfind('\n', e);
            auto line = text.sdsc.substr(s == std::string::npos ? 0 : s + 1, 120);
            return finish(g.result == "fail" ? "" : "a test failed: " + line.substr(0, line.find('\n')));
        }
        if (frames) {
            // Each character goes to the SDSC console first, then cartridge RAM: a run stopped at a
            // limit can stop between the two.
            if (text.sdsc.compare(0, cram_n.size(), cram_n) != 0 || text.sdsc.size() - cram_n.size() > 1)
                return finish(differ(text.sdsc, cram_n));
            return finish("");
        }
        if (cram_n != text.sdsc) return finish(differ(text.sdsc, cram_n));
        if (!text.complete())
            return finish("no \"Tests complete\" within " + std::to_string(limit) + " frames (MesenCE's came at " +
                          std::to_string(mesen) + ")");
        if (g.result != "pass") return finish("passed where MesenCE's result is " + g.result);
        return finish("");
    } catch (const RigError& e) {
        return finish(e.what());
    }
}

std::map<std::string, AudioGolden> load_audio_golden(const std::string& file) {
    std::ifstream f(file);
    if (!f) throw RigError("can't read " + file);
    std::map<std::string, AudioGolden> out;
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream s(line);
        std::string id, crc;
        AudioGolden g;
        s >> id >> g.frames >> crc;
        if (!s) throw RigError(file + ": bad line: " + line);
        g.crc = static_cast<uint32_t>(std::stoul(crc, nullptr, 16));
        out[id] = g;
    }
    return out;
}

TestResult frame_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom, std::optional<uint32_t> build_id,
                      std::optional<AudioGolden> audio, const std::vector<uint8_t>* sav) {
    TestResult r;
    r.name = g.id;
    auto t0 = std::chrono::steady_clock::now();
    shell::Client client(link);
    Console sms(client);

    auto finish = [&](std::string detail) {
        r.passed = detail.empty();
        r.detail = std::move(detail);
        r.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        if (!r.notes.empty()) r.notes += "; ";
        r.notes += std::to_string(client.stats.commands) + " commands in " + std::to_string(client.stats.attempts) +
                   " attempts";
        return r;
    };

    try {
        if (g.model != "sms" && g.model != "gg") return finish("a ROM for the " + g.model);
        const bool gg = g.model == "gg";
        const std::optional<Mapper> ee = g.eeprom ? std::optional<Mapper>(kEeprom) : std::nullopt;
        if (g.check != "frame") return finish("not a frame check: " + g.check);
        auto info = client.info();
        if (info.version != shell::kVersion)
            return finish("shell protocol version " + std::to_string(info.version) + ", expected " +
                          std::to_string(shell::kVersion));
        if (build_id && info.build_id != *build_id)
            return finish("build ID " + hex(info.build_id, 8) + ", expected " + hex(*build_id, 8) +
                          ": the wrong bitstream is loaded");
        // The system stops at each frame the script changes the keys at (as sms_roms_test changes
        // them, once that many frames have ended), then at the golden frame.
        auto play = [&] {
            sms.set_keys(0);
            for (auto [at, keys] : g.input) {
                if (at >= g.frames) break;
                if (at > 0) sms.run_to_frame(at);
                sms.set_keys(keys);
            }
            sms.run_to_frame(g.frames);
        };
        // The cartridge's RAM: from `sav`, or with `again` what a first run to the golden frame left.
        std::vector<uint8_t> ram_in;
        if (sav) ram_in = *sav;
        if (g.again) {
            sms.hold_reset();
            if (auto e = sms.load(rom, &ram_in, gg, ee)) return finish(*e);
            play();
            ram_in = sms.cart_ram();
        }
        sms.hold_reset();
        if (auto e = sms.load(rom, sav || g.again ? &ram_in : nullptr, gg, ee)) return finish(*e);
        r.bytes = rom.size();
        play();
        const uint32_t got = sms.frames();
        r.crc32 = sms.frame_crc();
        const int lines = sms.frame_lines();
        r.notes = "frame " + std::to_string(got) + ", " + std::to_string(lines) + " lines";
        if (got != g.frames)
            return finish("stopped at frame " + std::to_string(got) + ", not " + std::to_string(g.frames));
        if (lines != g.lines)
            return finish(std::to_string(lines) + " active lines, MesenCE's " + std::to_string(g.lines));
        // The frame and the cartridge RAM are each reported: a save can come out right in a frame
        // that differs, and the other way round.
        std::string bad;
        if (r.crc32 != g.crc) bad = "frame CRC " + hex(r.crc32, 8) + ", MesenCE's " + hex(g.crc, 8);
        if (g.savcrc) {
            Crc32 c;
            c.update(sms.cart_ram());
            if (c.value() != *g.savcrc)
                bad += (bad.empty() ? "" : "; ") + std::string("the cartridge RAM at the end has CRC ") +
                       hex(c.value(), 8) + ", MesenCE's " + hex(*g.savcrc, 8);
            else if (!bad.empty())
                bad += "; the cartridge RAM matches";
        }
        if (!bad.empty()) return finish(bad);
        const uint32_t sound = sms.sound_crc();
        r.audio_crc32 = sound;
        if (audio && (audio->frames != g.frames || audio->crc != sound))
            return finish("sound CRC " + hex(sound, 8) + " at frame " + std::to_string(g.frames) + ", the sim's " +
                          hex(audio->crc, 8) + " (to frame " + std::to_string(audio->frames) + ")");
        return finish("");
    } catch (const RigError& e) {
        return finish(e.what());
    }
}

TestResult hdmi_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom, std::optional<uint32_t> build_id) {
    TestResult r;
    r.name = g.id;
    auto t0 = std::chrono::steady_clock::now();
    shell::Client client(link);
    Console sms(client);

    auto finish = [&](std::string detail) {
        r.passed = detail.empty();
        r.detail = std::move(detail);
        r.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        if (!r.notes.empty()) r.notes += "; ";
        r.notes += std::to_string(client.stats.commands) + " commands in " + std::to_string(client.stats.attempts) +
                   " attempts";
        return r;
    };

    try {
        if (g.model != "sms" && g.model != "gg") return finish("a ROM for the " + g.model);
        if (g.check != "frame") return finish("not a frame check: " + g.check);
        auto info = client.info();
        if (info.version != shell::kVersion)
            return finish("shell protocol version " + std::to_string(info.version) + ", expected " +
                          std::to_string(shell::kVersion));
        if (build_id && info.build_id != *build_id)
            return finish("build ID " + hex(info.build_id, 8) + ", expected " + hex(*build_id, 8) +
                          ": the wrong bitstream is loaded");
        sms.hold_reset();
        sms.pace(false);
        if (auto e = sms.load(rom, nullptr, g.model == "gg")) return finish(*e);
        r.bytes = rom.size();
        sms.set_keys(0);
        // The input script as frame_test plays it, without pacing: stopped at a frame limit while
        // keeping pace, the system would run on to its window's end first, and the keys would land
        // later than in MesenCE.
        for (auto [at, keys] : g.input) {
            if (at >= g.frames) break;
            if (at > 0) sms.run_to_frame(at);
            sms.set_keys(keys);
        }
        Video before = sms.video();
        sms.arm_video_crc(g.frames - 1);
        sms.stop_frame(g.frames);
        sms.run();
        sms.wait_stopped();
        // Stopped at the window's end, the display frame showing it runs on: read on for over two
        // display frames, so a line it missed shows up.
        Video v = sms.video();
        for (int i = 0; i < 64 || !v.valid; i++) {
            if (i >= 100 && !v.valid) break;
            v = sms.video();
        }
        r.crc32 = v.crc;
        const uint32_t got = sms.frames();
        const uint32_t crc = sms.frame_crc();
        const int lines = sms.frame_lines();
        r.notes = "frame " + std::to_string(got) + ", " + std::to_string(lines) + " lines; shown " +
                  std::to_string(static_cast<uint16_t>(v.shown - before.shown)) + " display frames, " +
                  std::to_string(static_cast<uint16_t>(v.late - before.late)) + " lines late, " +
                  std::to_string(static_cast<uint16_t>(v.overrun - before.overrun)) + " overwritten";
        if (got != g.frames)
            return finish("stopped at frame " + std::to_string(got) + ", not " + std::to_string(g.frames));
        if (lines != g.lines)
            return finish(std::to_string(lines) + " active lines, MesenCE's " + std::to_string(g.lines));
        if (crc != g.crc) return finish("frame CRC " + hex(crc, 8) + ", MesenCE's " + hex(g.crc, 8));
        if (!v.valid) return finish("no video CRC for frame " + std::to_string(g.frames));
        if (!v.whole) return finish("the display frame showing frame " + std::to_string(g.frames) + " wasn't whole");
        if (v.late != before.late)
            return finish(std::to_string(static_cast<uint16_t>(v.late - before.late)) + " lines late");
        if (v.overrun != before.overrun)
            return finish(std::to_string(static_cast<uint16_t>(v.overrun - before.overrun)) + " lines overwritten");
        return finish("");
    } catch (const RigError& e) {
        return finish(e.what());
    }
}

std::map<std::string, uint32_t> load_hdmi_golden(const std::string& file) {
    std::ifstream f(file);
    if (!f) throw RigError("can't read " + file);
    std::map<std::string, uint32_t> out;
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream s(line);
        std::string id, crc;
        s >> id >> crc;
        if (!s) throw RigError(file + ": bad line: " + line);
        out[id] = static_cast<uint32_t>(std::stoul(crc, nullptr, 16));
    }
    return out;
}

} // namespace rig::sms
