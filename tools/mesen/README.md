<!-- SPDX-License-Identifier: Apache-2.0 -->
# MesenCE tools

[MesenCE](https://github.com/Mesen2/Mesen2) is the reference for the NES and the Game Boy: run headless (`xvfb-run -a Mesen --testrunner <rom> <script.lua>`), a generated Lua script takes the CRC-32 of a chosen frame in the same pixel format our RTL's CRC uses, and the golden lists in `harness/golden/` record them. MesenCE's source is read for facts only, never copied.

| File | What it does |
| --- | --- |
| `frames.py` | The NES's golden frames, from `testroms/manifest.toml`, into `harness/golden/nes_frames*_crc32.txt` |
| `gb_frames.py` | The Game Boy's and the Color's, from `testroms/manifest-gb.toml`, into `harness/golden/gb_frames_crc32.txt` |
| `check.py` | Checks the NES test ROMs' own pass/fail results in MesenCE (with `blargg.lua`) |
| `mesen.py` | What the scripts share: MesenCE's settings, firmware and battery saves in a home folder of its own, a headless run, input scripts, running ROMs in parallel, writing a golden list, and `LUA_PRELUDE`, the Lua each generated script starts with |

## A new system's script

MesenCE also emulates the Master System, the Game Gear, the SG-1000, the ColecoVision, the SNES, the Game Boy Advance, the PC Engine and the WonderSwan. A new system's golden script follows `gb_frames.py`:

1. Its settings with `mesen.settings(home, "<Section>", {...})`: colours MesenCE gives back exactly (so the screen buffer maps to our pixel values), RAM at power-up, controllers.
2. A Lua body written after `mesen.LUA_PRELUDE`, which gives it `rs.crc_screen(buffer, pixel)` (pixels as 16-bit values, low byte first, as our RTL's CRC takes them), `rs.crc_memory(memType)` for battery RAM, `rs.play_script(script, names, frame)` for an input script and `rs.dump(buffer, width, height, pixel, fmt)` for `--dump`.
3. `mesen.saves(home, rom, sav, ext)` before each run (MesenCE keeps battery RAM between runs otherwise), `mesen.testrunner(...)` to run it, `mesen.parallel(...)` to run a list on several cores, each run in a home of its own, and `mesen.write_golden(...)` to write the list (with `--only`, keeping the other lines).
