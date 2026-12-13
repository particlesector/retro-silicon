// SPDX-License-Identifier: Apache-2.0
#pragma once
// Host side of systems/master-system's sms_sys: its shell address map and registers, loading a
// cartridge, and the test ROMs' check against MesenCE (harness/golden/sms_frames_crc32.txt).

#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "rig/link.hpp"
#include "rig/shell.hpp"
#include "rig/test_result.hpp"

namespace rig::sms {

constexpr uint32_t kCart = 0x00000000;     // the cartridge's ROM, up to 2^(kRomRoom) bytes
constexpr uint32_t kRegs = 0x01000000;
constexpr uint32_t kCartRam = 0x02000000;  // the cartridge's RAM, kCartRamSize bytes
constexpr uint32_t kSdsc = 0x04000000;     // the SDSC debug console's bytes: byte n at n mod kSdscSize
constexpr uint32_t kCartRamSize = 32768;
constexpr uint32_t kSdscSize = 2048;

enum Reg : uint32_t {
    kCtrl = 0x00,        // bit 0 run, bit 1 hold the system in reset
    kStopCycle = 0x04,   // 4 bytes: stop once this many T-states have run since reset; 0 never
    kCycles = 0x08,      // 4 bytes, read-only: T-states since reset, mod 2^32
    kStatus = 0x0C,      // read-only, see Status
    kStopFrame = 0x10,   // 4 bytes: stop once this many frames have ended since reset; 0 never
    kFrames = 0x14,      // 4 bytes, read-only: frames ended since reset
    kFrameCrc = 0x18,    // 4 bytes, read-only: the last frame's CRC-32 (sms_frames.py's pixel format)
    kFrameLines = 0x1C,  // 2 bytes, read-only: the last frame's active lines
    kSdscCount = 0x20,   // 4 bytes, read-only: bytes written to the SDSC console since reset
    kKeys = 0x24,        // controller 1, 1 pressed: Pause, 2, 1, right, left, down, up (bit 6 to 0)
    kKeys2 = 0x25,       // controller 2: 2, 1, right, left, down, up
    kPc = 0x2A,          // 2 bytes, read-only: the CPU's PC
    kRomRoom = 0x2C,     // read-only: the room for the cartridge's ROM, log2
    kRamRoom = 0x2D,     // read-only: and for its RAM (15)
    kRomLog2 = 0x50,     // the cartridge's ROM's size, log2 (14 to 22): its banks wrap there
};

enum Status : uint8_t { kStopped = 1, kRunning = 2, kSdscStop = 4, kHalted = 8 };

// sms_sys through its test shell. Every call is an absolute register write or read.
class Console {
public:
    explicit Console(shell::Client& c) : c_(c) {}

    void hold_reset();
    // Writes the cartridge's ROM (filled with $FF to its power-of-2 size, 16 KB at least) and its
    // RAM (0s, as MesenCE's RAM starts), sets the ROM's size, and checks they read back; an error
    // message if they don't. A ROM bigger than the system's room gives kNoRoom.
    std::optional<std::string> load(const std::vector<uint8_t>& rom);
    static constexpr const char* kNoRoom = "the system has no room for this cartridge";
    void set_keys(uint8_t keys, uint8_t keys2 = 0);
    void stop_frame(uint32_t n);
    void run();  // out of reset, running

    uint8_t status();
    uint32_t frames();
    uint32_t frame_crc();
    int frame_lines();
    // Runs on to `frames` frames ended and waits there (the system stays stopped at the limit).
    void run_to_frame(uint32_t frames);
    uint32_t cycles();
    uint16_t pc();
    uint32_t sdsc_count();
    // The SDSC console's bytes from byte `from` (the last kSdscSize at most).
    std::vector<uint8_t> sdsc(uint32_t from);
    // The cartridge's RAM, read with the system held in reset or stopped at a limit.
    std::vector<uint8_t> cart_ram();

private:
    shell::Client& c_;
    void put32(uint32_t reg, uint32_t v, int bytes = 4);
    uint32_t get32(uint32_t reg);
};

// A line of harness/golden/sms_frames_crc32.txt (tools/mesen/sms_frames.py): a test ROM, the model,
// the frame MesenCE's line was taken at, the active lines, that frame's CRC, how its result is read,
// MesenCE's result, and the ROM's path.
struct Golden {
    std::string id;
    std::string model;    // sms or gg
    uint32_t frames = 0;  // for a ROM with a result, kMargin frames after it came
    int lines = 0;
    uint32_t crc = 0;
    std::string check;    // zex (ZEXDOC's and ZEXALL's text) or frame
    std::string result;   // pass, fail or (a frame check) -
    std::string path;     // under the test-ROM directory, %20 as a space
    // The input script: the keys (kKeys's bits) held from each frame ended on.
    std::vector<std::pair<uint32_t, uint8_t>> input;
};
constexpr uint32_t kMargin = 30;  // sms_frames.py's frames from a result to its golden frame
std::vector<Golden> load_golden(const std::string& file);

// testroms/manifest-sms.toml's `needs` for each ROM id, and what the system has of them so far
// (systems/master-system's sms_roms_test runs the ROMs whose needs it has: the same list).
std::map<std::string, std::set<std::string>> load_needs(const std::string& manifest);
const std::set<std::string>& system_has();

// ZEXDOC's or ZEXALL's text, as it stands in cartridge RAM from $8000 (16 KB, cleared to spaces before
// it prints: to its last character that isn't white space, as MesenCE's check takes it) and as the
// SDSC console printed it (each \r there a \n): passing means "Tests complete" and no " expected ".
struct ZexText {
    std::string sdsc, cram;
    bool complete() const;
    bool failed() const;  // a test's CRC differs
};

// A ZEXDOC or ZEXALL run from power-up (a check "zex" line). With `frames` 0, it runs until the ROM
// suspends the SDSC console as it ends, within twice the frames MesenCE took, and must end with
// MesenCE's result. Given `frames`, it stops there instead, and passes when the text so far shows
// no test failing and cartridge RAM holds what the SDSC console printed. The result's CRC32 is the
// text's.
TestResult zex_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom, uint32_t frames = 0,
                    std::optional<uint32_t> build_id = std::nullopt);

// A frame check (a check "frame" line): the ROM from power-up with its input script, to the golden
// frame, whose CRC-32 and active lines must be MesenCE's (the result's CRC32 is the frame's).
TestResult frame_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom,
                      std::optional<uint32_t> build_id = std::nullopt);

} // namespace rig::sms
