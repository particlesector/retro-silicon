# SPDX-License-Identifier: Apache-2.0
"""What every system's MesenCE golden-frame script shares (frames.py for the NES, gb_frames.py for the
Game Boy): MesenCE's home folder and settings, its battery saves, a headless run, input scripts, the
golden list's file, running ROMs in parallel, and the Lua the generated test-runner scripts start with
(CRC-32s of the screen and of memory, the input script, the frame dump).

A new system's script writes its own Lua body after LUA_PRELUDE and calls these; see
tools/mesen/README.md.
"""
import concurrent.futures
import json
import os
import queue
import shutil
import subprocess
from pathlib import Path

# The Lua every generated script starts with: plain Lua, not a format string. `rs.crc_screen` CRCs
# the screen as 16-bit pixel values, low byte first, so a system's CRC is the one its RTL computes.
LUA_PRELUDE = """
-- SPDX-License-Identifier: Apache-2.0
-- From tools/mesen/mesen.py's LUA_PRELUDE.
local rs = {}
rs.crc_table = {}
for i = 0, 255 do
  local c = i
  for _ = 1, 8 do
    if c & 1 == 1 then c = 0xEDB88320 ~ (c >> 1) else c = c >> 1 end
  end
  rs.crc_table[i] = c
end
-- The CRC-32 of the screen buffer `b`, each pixel as pixel(v), 16 bits, low byte first.
function rs.crc_screen(b, pixel)
  local t, c = rs.crc_table, 0xFFFFFFFF
  for i = 1, #b do
    local p = pixel(b[i])
    c = t[(c ~ p) & 0xFF] ~ (c >> 8)
    c = t[(c ~ (p >> 8)) & 0xFF] ~ (c >> 8)
  end
  return (~c) & 0xFFFFFFFF
end
-- The CRC-32 of all of a memory (emu.memType), as battery RAM's "savcrc".
function rs.crc_memory(mem)
  local t, c = rs.crc_table, 0xFFFFFFFF
  for a = 0, emu.getMemorySize(mem) - 1 do
    c = t[(c ~ emu.read(a, mem)) & 0xFF] ~ (c >> 8)
  end
  return (~c) & 0xFFFFFFFF
end
-- Plays an input script, {{frame, buttons}, ...} in frame order, on controller 1: from each entry's
-- frame on (frames ended, as frame() gives it), the buttons byte's bit i holds names[i + 1].
function rs.play_script(script, names, frame)
  if #script == 0 then return end
  emu.addEventCallback(function()
    local k, now = 0, frame()
    for _, e in ipairs(script) do
      if e[1] <= now then k = e[2] end
    end
    local t = {}
    for i = 1, #names do t[names[i]] = (k >> (i - 1)) & 1 == 1 end
    emu.setInput(t, 0)
  end, emu.eventType.inputPolled)
end
-- Prints the screen buffer `b` (width x height) a row a line, "row y v v ...", each pixel as
-- string.format(fmt, pixel(v)); tools/frame.py and the --dump options read these.
function rs.dump(b, width, height, pixel, fmt)
  for y = 0, height - 1 do
    local row = {}
    for x = 0, width - 1 do row[#row + 1] = string.format(fmt, pixel(b[y * width + x + 1])) end
    print("row " .. y .. " " .. table.concat(row, " "))
  end
end
"""


def settings(home: Path, section: str, values: dict) -> None:
    """Sets MesenCE's settings for one system (its settings.json section, "Nes", "Gameboy", ...),
    keeping the rest of the file."""
    cfg = home / ".config" / "MesenCE"
    cfg.mkdir(parents=True, exist_ok=True)
    path = cfg / "settings.json"
    try:
        cur = json.loads(path.read_text())
    except (OSError, ValueError):
        cur = {}
    cur.setdefault(section, {}).update(values)
    path.write_text(json.dumps(cur))


def firmware(home: Path, files: dict) -> None:
    """Puts {name: path} into MesenCE's Firmware folder (boot ROMs)."""
    fw = home / ".config" / "MesenCE" / "Firmware"
    fw.mkdir(parents=True, exist_ok=True)
    for name, path in files.items():
        shutil.copyfile(path, fw / name)


def saves(home: Path, rom: Path, sav: Path | None, ext: str) -> None:
    """MesenCE keeps a game's battery RAM between runs, as Saves/<ROM's name><ext>, written as it
    stops: clears them, so a run starts from power-up, then puts `sav` there if given."""
    folder = home / ".config" / "MesenCE" / "Saves"
    shutil.rmtree(folder, ignore_errors=True)
    if sav:
        folder.mkdir(parents=True)
        shutil.copyfile(sav, folder / (rom.stem + ext))


def testrunner(mesen, home: Path, rom: Path, lua: Path, timeout: int = 900) -> str:
    """Runs `rom` in headless MesenCE with the Lua script `lua` (emu.stop ends it); returns what the
    script printed. MesenCE's test runner stops a run itself after `timeout` seconds too (its own
    default is 100, after which it exits with -1 and the script's output so far)."""
    env = dict(os.environ, HOME=str(home))
    p = subprocess.run(["xvfb-run", "-a", str(mesen), "--testrunner", f"--timeout={timeout}", str(rom), str(lua)],
                       capture_output=True, text=True, timeout=timeout, env=env)
    return p.stdout


def script_table(entries) -> str:
    """An input script, [(frame, buttons), ...], as the Lua table rs.play_script takes."""
    return "{" + ", ".join(f"{{{f}, {k}}}" for f, k in entries) + "}"


def parallel(items, run, jobs: int, home: Path):
    """run(item, home) for each item, `jobs` at a time, each run with a MesenCE home of its own
    (home/job0, job1, ...: MesenCE's settings and saves aren't safe to share); yields (item, its
    result) in the items' order."""
    homes = queue.Queue()
    for i in range(jobs):
        homes.put(home / f"job{i}")

    def one(item):
        h = homes.get()
        try:
            return item, run(item, h)
        finally:
            homes.put(h)

    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        yield from pool.map(one, items)


def write_golden(out: Path, head: list, lines: dict, order: list, only=None) -> None:
    """Writes a golden list: the `head` comment lines, then lines[id] for each id in `order` that has
    one. With `only` (the ids just run), the file's other lines are kept as they were."""
    if only is not None and out.exists():
        old = {}
        for line in out.read_text().splitlines():
            if line and not line.startswith("#"):
                old[line.split()[0]] = line
        old.update(lines)
        lines = old
    out.write_text("\n".join(head + [lines[i] for i in order if i in lines]) + "\n")
