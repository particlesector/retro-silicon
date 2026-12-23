// SPDX-License-Identifier: Apache-2.0
#pragma once
// Host side of systems/master-system's sms_sys: its shell address map and registers, loading a
// cartridge, and the test ROMs' check against MesenCE (harness/golden/sms_frames_crc32.txt).

#include <cstdint>
#include <functional>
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
    kKeys = 0x24,        // 1 pressed: Reset, Pause, then controller 1: 2, 1, right, left, down, up (bit 7 to 0)
    kKeys2 = 0x25,       // controller 2: 2, 1, right, left, down, up
    kPc = 0x2A,          // 2 bytes, read-only: the CPU's PC
    kRomRoom = 0x2C,     // read-only: the room for the cartridge's ROM, log2
    kRamRoom = 0x2D,     // read-only: and for its RAM (15)
    kSoundCrc = 0x30,    // 4 bytes, read-only: the CRC-32 of the PSG's mix at each of its ticks since reset
    kVideo = 0x34,       // with VIDEO: bit 0 keep pace with the display; write bit 1 to take the video CRC
    kVideoWhole = 0x36,  // bit 0: the video CRC's display frame showed its window whole
    kVcapFrame = 0x38,   // 4 bytes: the video CRC is of the display frame showing frame kVcapFrame + 1
    kVideoCrc = 0x3C,    // 4 bytes, read-only
    kVideoShown = 0x40,  // 2 bytes, read-only: display frames whose window started on request
    kVideoLate = 0x42,   // 2 bytes, read-only: lines late
    kVideoOverrun = 0x44,  // 2 bytes, read-only: lines overwritten before they were shown
    kPcmCrc = 0x48,      // 4 bytes, read-only, with VIDEO: the CRC-32 of the sample pairs sent to HDMI
    kPcmCount = 0x4C,    // 4 bytes, read-only, with VIDEO: sample pairs sent since reset
    kRomLog2 = 0x50,     // the cartridge's ROM's size, log2 (13 to 22): its banks wrap there
    kMapper = 0x51,      // the cartridge's mapper (Mapper)
    kWaits = 0x54,       // 4 bytes, read-only, with ROM_EXT: clocks the CPU has waited on the ROM since reset
    kCartWrites = 0x58,  // 4 bytes, read-only: the system's writes to the cartridge's RAM since reset
};

// sms_cart's mappers.
enum Mapper : uint8_t { kSega = 0, kCodemasters = 1, kNoMapper = 2, kEeprom = 3 };
// The mapper for a ROM, as MesenCE picks it: Codemasters' for a ROM over 32 KB whose header has their
// checksum and its complement at $7FE6-$7FE9 (adding to $10000), no mapper for a ROM of 48 KB or less,
// and Sega's for the rest. MesenCE's few MSX and Korean mappers, by the ROM's CRC, aren't here. Sega's
// with a 93C46 EEPROM (kEeprom) for the 7 Game Gear games MAME's software list gives one, by their CRCs
// (MesenCE has none).
Mapper mapper_for(const std::vector<uint8_t>& rom);
// The cartridge RAM's bytes the 93C46's 64 words take (each low byte first, as MAME's .nv files); a new
// chip's are $FF.
inline constexpr size_t kEepromBytes = 128;

enum Status : uint8_t { kStopped = 1, kRunning = 2, kSdscStop = 4, kHalted = 8, kVideoCrcValid = 16 };

// The display's counts and the video CRC asked for.
struct Video {
    bool valid = false;  // the CRC asked for has come
    bool whole = false;  // ...and its display frame showed its window whole
    uint32_t crc = 0;
    uint16_t shown = 0, late = 0, overrun = 0;
};

// sms_sys through its test shell. Every call is an absolute register write or read.
// A 32-bit counter the system keeps changing, read with `read` until two reads in a row agree. The
// shell reads a register's 4 bytes on 4 bus cycles, straight from the live counter, so a read that
// spans a carry tears (the SDSC console's count read as $3FF while it steps from $2FF to $300).
uint32_t stable32(const std::function<uint32_t()>& read);

class Console {
public:
    explicit Console(shell::Client& c) : c_(c) {}

    void hold_reset();
    // Writes the cartridge's ROM (filled with $FF to its power-of-2 size, 8 KB at least) and its
    // RAM (0s, as MesenCE's RAM starts, with a new EEPROM's $FFs for kEeprom, or `sav`, a battery save,
    // from its start), sets the ROM's size and its mapper (`mapper`, or mapper_for), and checks they
    // read back; an error message if they don't. A ROM bigger than the system's room gives kNoRoom.
    std::optional<std::string> load(const std::vector<uint8_t>& rom, const std::vector<uint8_t>* sav = nullptr,
                                    bool gg = false, std::optional<Mapper> mapper = std::nullopt);
    static constexpr const char* kNoRoom = "the system has no room for this cartridge";
    void set_keys(uint8_t keys, uint8_t keys2 = 0);
    void stop_frame(uint32_t n);
    void run();  // out of reset, running

    uint8_t status();
    uint32_t frames();
    uint32_t frame_crc();
    int frame_lines();
    uint32_t sound_crc();
    // With VIDEO: the CRC-32 of the sample pairs sent to HDMI (each 16-bit, left then right, low byte
    // first) and their count since reset.
    std::pair<uint32_t, uint32_t> pcm();
    // Runs on to `frames` frames ended and waits there (the system stays stopped at the limit).
    void run_to_frame(uint32_t frames);
    uint32_t cycles();
    uint16_t pc();
    uint32_t sdsc_count();
    // The SDSC console's bytes from byte `from` (the last kSdscSize at most).
    std::vector<uint8_t> sdsc(uint32_t from);
    // The cartridge's RAM, read with the system held in reset or stopped at a limit.
    std::vector<uint8_t> cart_ram();
    // The system's writes to the cartridge's RAM since reset (not counted while stopped): a battery
    // game saved when it changes.
    uint32_t cart_writes();
    // With VIDEO: keeping pace with the display (a frame limit then stops the system at the end of
    // the frame's display window, where it would wait).
    void pace(bool on);
    // Keeps pace and takes the video CRC of the display frame showing frame `index` + 1.
    void arm_video_crc(uint32_t index);
    Video video();
    uint32_t waits();
    // Waits until the system has stopped at a limit.
    void wait_stopped();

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
    bool again = false;              // run twice, the second time from the cartridge RAM the first left
    std::string sav;                 // or power up with this battery save (beside the ROM; sav=)
    std::optional<uint32_t> savcrc;  // the cartridge RAM's CRC-32 (32 KB) at the end
    bool eeprom = false;             // the cartridge has a 93C46 (kEeprom), for a ROM mapper_for doesn't know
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

// A line of harness/golden/sms_audio_crc32.txt (sms_roms_test's RS_SMS_AUDIO_OUT): the sound's CRC
// (register 30) at a ROM's golden frame, from the sim.
struct AudioGolden {
    uint32_t frames = 0;
    uint32_t crc = 0;
};
std::map<std::string, AudioGolden> load_audio_golden(const std::string& file);

// A frame check (a check "frame" line): the ROM from power-up with its input script, to the golden
// frame, whose CRC-32 and active lines must be MesenCE's (the result's CRC32 is the frame's). Given
// `audio`, the sound's CRC there must be audio->crc (the result's audio CRC32 is the sound's). The
// cartridge's RAM starts from `sav` (the file g.sav names) or, with g.again, from what a first run to
// the golden frame left, as MesenCE keeps a battery save between runs; with g.savcrc, the RAM must
// end with that CRC.
TestResult frame_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom,
                      std::optional<uint32_t> build_id = std::nullopt,
                      std::optional<AudioGolden> audio = std::nullopt, const std::vector<uint8_t>* sav = nullptr);

// A frame check on HDMI: as frame_test, its input script without pacing, then keeping pace with
// the display to the golden frame, whose display frame's video CRC it returns (the result's CRC32).
// Passes when the frame's CRC and lines are MesenCE's, its display frame showed it whole, and no
// line came late or was overwritten. Needs a system with a display: a board, or make_sms_hdmi_sim().
TestResult hdmi_test(Link& link, const Golden& g, const std::vector<uint8_t>& rom,
                     std::optional<uint32_t> build_id = std::nullopt);

// harness/golden/sms_hdmi_crc32.txt: id, and the video CRC of the display frame showing its golden
// frame.
std::map<std::string, uint32_t> load_hdmi_golden(const std::string& file);

} // namespace rig::sms
