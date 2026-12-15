<!-- SPDX-License-Identifier: Apache-2.0 -->
# MesenCE tools

[MesenCE](https://github.com/Mesen2/Mesen2) is the reference for the NES, the Game Boy and the Master System: run headless (`xvfb-run -a Mesen --testrunner <rom> <script.lua>`), a generated Lua script takes the CRC-32 of a chosen frame in the same pixel format our RTL's CRC uses, and the golden lists in `harness/golden/` record them. MesenCE's source is read for facts only, never copied.

| File | What it does |
| --- | --- |
| `frames.py` | The NES's golden frames, from `testroms/manifest.toml`, into `harness/golden/nes_frames*_crc32.txt` |
| `gb_frames.py` | The Game Boy's and the Color's, from `testroms/manifest-gb.toml`, into `harness/golden/gb_frames_crc32.txt` |
| `sms_frames.py` | The Master System's, from `testroms/manifest-sms.toml`, into `harness/golden/sms_frames_crc32.txt`, and ZEXDOC's and ZEXALL's results from cartridge RAM |
| `sms_psg.py` | The Master System PSG's state at each write, for the manifest's ROMs with `psg`, into `harness/golden/sms_psg_crc32.txt`: MesenCE's `getState` at each instruction that writes the PSG (its port-write callbacks don't fire in the test runner) |
| `check.py` | Checks the NES test ROMs' own pass/fail results in MesenCE (with `blargg.lua`) |
| `mesen.py` | What the scripts share: MesenCE's settings, firmware and battery saves in a home folder of its own, a headless run, input scripts, running ROMs in parallel, writing a golden list, and `LUA_PRELUDE`, the Lua each generated script starts with |

## A new system's script

MesenCE also emulates the Game Gear, the SG-1000, the ColecoVision, the SNES, the Game Boy Advance, the PC Engine and the WonderSwan. A new system's golden script follows `gb_frames.py` or `sms_frames.py`:

1. Its settings with `mesen.settings(home, "<Section>", {...})`: colours MesenCE gives back exactly (so the screen buffer maps to our pixel values), RAM at power-up, controllers.
2. A Lua body written after `mesen.LUA_PRELUDE`, which gives it `rs.crc_screen(buffer, pixel)` (pixels as 16-bit values, low byte first, as our RTL's CRC takes them), `rs.crc_memory(memType)` for battery RAM, `rs.play_script(script, names, frame)` for an input script and `rs.dump(buffer, width, height, pixel, fmt)` for `--dump`.
3. `mesen.saves(home, rom, sav, ext)` before each run (MesenCE keeps battery RAM between runs otherwise), `mesen.testrunner(...)` to run it, `mesen.parallel(...)` to run a list on several cores, each run in a home of its own, and `mesen.write_golden(...)` to write the list (with `--only`, keeping the other lines).

What a script has to find out about MesenCE's side of a system, as `sms_frames.py` did for the Master System:

- **Its settings section and names** (MesenCE's `UI/Config/<System>Config.cs`, read for facts): the Master System's is `Sms`, with `Region`, `Revision` (`Sms1`, `Sms2` or `Compatibility`), `RamPowerOnState`, `EnableFmAudio` (on by default: an export console has no FM chip) and `Port1`/`Port2` (`{"Type": "SmsController"}`; with no controller, `setInput` does nothing).
- **The buttons' names** for `rs.play_script`: print `emu.getInput(0)` once a controller is plugged in. The Master System's are `up`, `down`, `left`, `right`, `one`, `two` and `pause`.
- **The screen buffer's size and pixel values**: `emu.getScreenSize()` and a few pixels against the palette in `emu.getState()`. The Master System's is 256 × 240 with the active lines in the middle (rows 24 to 215 at 192 lines), each pixel 24-bit RGB with the 2-bit channels at 0x00, 0x52, 0xAD and 0xFF.
- **Its memory types** for reading results: `emu.memType`'s keys (`smsCartRam`, `smsWorkRam`, `smsVideoRam`, `smsPaletteRam`, ...). Not every write is visible: a memory callback on `smsPort` never fired for the SDSC debug console's port $FD, so ZEXALL's text is read from cartridge RAM instead.
- **How long a run takes**: MesenCE's test runner stops a run after `--timeout` seconds (100 by default, exiting -1); `mesen.testrunner` passes its own timeout. The Master System runs at about 370 frames a second on a Ryzen 5 3600, so ZEXALL, 88 minutes of console time, takes about 15.
