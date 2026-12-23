# Master System

The Sega Master System: an export Master System II (NTSC), started without a BIOS. The Z80 ([`cpu/z80`](../../components/cpu/z80/)) sits on the console's memory map and port decoding, with its 8 KB of work RAM, the memory control port, the I/O control port with TH and TR, the two joypad ports, Pause and Reset, and the SDSC debug console's port. The VDP (`sms_vdp`, below) draws the picture, raises the frame and line interrupts, and has the V and H counters. The PSG ([`audio/sn76489`](../../components/audio/sn76489/), inside the VDP on the real console) makes the sound. The cartridge is outside the core; `sms_cart` is a cartridge with Sega's mapper and its RAM or a 93C46 EEPROM, Codemasters' mapper, or no mapper. With `gg` the same core is a Game Gear (below).

Module `sms`. **In progress** (S5 of the rig's Master System roadmap). ZEXDOC and ZEXALL ([Maxim's Master System ports](https://github.com/maxim-zhao/zexall-sms)) run on it in the sim, printing to the SDSC console and to cartridge RAM. FluBBa's SMS VDP Test and sverx's SMS Test Suite give MesenCE's frames, and the PSG has MesenCE's state at every write of our own PSG test ROM (below).

## Timing

- **The master clock:** `ce_m` is the console's 10.738635 MHz (945/88 MHz: 105/264 of a 27 MHz clock). Its ticks must come at least 2 clocks apart, because a read takes block RAM's registered output a clock after its address came.
- **Dots and T-states:** the VDP takes a dot every 2 master ticks (342 dots a line, 262 lines a frame) and the CPU a T-state every 3 (3.579545 MHz), as on the console. The CPU's T-state (`ce`, an output) comes a clock after its master tick, so its port accesses never share a clock with a dot.
- **Writes** land at the clock that ends their strobe T-state.

The Master System has no wait states, so the CPU's `wait_req` is low.

**Lining up with MesenCE.** MesenCE's CPU makes a port access, and checks for an interrupt, after a cycle's last T-state; the Z80 here does its port accesses at the end of T3, as the chip does, and samples /INT in an instruction's last T-state. Two settings make the two agree, both found against FluBBa's H counter page:
- **`START_CYCLE` = 3:** the VDP starts at dot 3 of line 0 (MesenCE's comment puts its own at 1, from the CPU's start), so the counters the CPU reads come out as MesenCE's.
- **/INT a T-state late:** the VDP's interrupt reaches the CPU a T-state after it rises, keeping it as far from the port accesses as MesenCE has it. Without it, the misc page's two "IRQ HCount" tests fail. Only its rise is late: when the VDP drops it (a status read, or a register write turning it off, at the end of T3), it falls at once, before the CPU samples it in that instruction's last T-state, so EI then IN A,($BF) takes no interrupt (Bomber Raid's, as in MesenCE, Gearsystem and MAME). Nor is a rise caused by a port write late: a register write turning an interrupt on while its flag is set raises /INT in time for the OUT's last T-state, so the interrupt is taken straight after the OUT (Rambo: First Blood Part II's, as in all three). Only such a write (register 0 setting bit 4, or register 1 bit 5, where it was clear) hurries /INT: when the frame or line flag rises in the last T-state of any other write to the VDP, a VRAM write or an address, the interrupt still waits for the next instruction (Ys: The Vanished Omens' title, as in Gearsystem).

`CPU_PHASE` and `DOT_PHASE` pick the master tick each T-state and dot falls on; 0 for both matches. MesenCE starts its VDP at a random line (0 to 200) each run, and with no BIOS its Z80 as a BIOS leaves it (R 29, SP $DFF0). Here the VDP starts at line 0 (`START_LINE`) and the Z80 as the chip resets, but for a Game Gear's SP, $DFF0 (`cpu_z80`'s `rst_sp`: Ecco the Dolphin pushes before it sets SP, and ran on Japanese Game Gears, which have no BIOS; MAME and Gearsystem start it so), and `sms_frames.py` starts MesenCE the same way: the test ROMs' frames don't depend on the start, but a game that seeds its random numbers from timing or R does.

## The memory map

| Address | Holds |
| --- | --- |
| `$0000-$BFFF` | The cartridge (`cart_*`), while port $3E enables its slot; $FF otherwise |
| `$C000-$FFFF` | Work RAM, 8 KB, mirrored at `$E000`, while port $3E enables it. With it off, the cartridge's slot decides: its RAM there if the mapper maps it, otherwise work RAM still (as MesenCE has it). With both off, $FF |

Writes to `$FFFC-$FFFF` go to the cartridge's mapper (with its slot on) as well as to work RAM; reads there give work RAM. A read nothing answers gives the open bus, which is $FF on the Master System II. The Master System I gives the last byte on the bus.

## Ports

The export console's I/O chip decodes only A7, A6 and A0:

| A7 A6 | A0 = 0 | A0 = 1 |
| --- | --- | --- |
| 0 0 | write: memory control ($3E); read: $FF | write: I/O control ($3F); read: $FF |
| 0 1 | read: the V counter ($7E); write: the PSG | read: the H counter ($7F); write: the PSG |
| 1 0 | the VDP's data port ($BE) | the VDP's control port ($BF) |
| 1 1 | read: joypad port A ($DC) | read: joypad port B ($DD) |

A write to the PSG lands a T-state after the Z80's write strobe, at the end of the I/O cycle, where MesenCE's lands: our Z80 writes a port at the end of T3, as the chip does, and MesenCE counts the cycle's 4 T-states first. Which T-state the real PSG takes a write on isn't known. The PSG counts every 16 T-states, its first tick 16 after reset, as MesenCE's.

- **Port $3E, memory control.** These bits are used: 6 turns the cartridge's slot off, 4 turns work RAM off, and 2 turns the joypad ports off (they then read $FF). A BIOS hands over with $AB: the cartridge, work RAM and I/O on, with the BIOS, card and expansion slots off. That is the state from reset here, with no BIOS, card or expansion slot.
- **Port $3F, I/O control.** Bits 0-3 make TR-A, TH-A, TR-B and TH-B inputs. Bits 4-7 are their levels when they are outputs. From reset it is $0F, with all four inputs.
- **Reading the pins back.** A pin set as an output reads back the level written. That is the export console's behaviour; the Japanese one reads TH inverted. As an input, a pin reads the controller: TR is button 2, and TH, which a joypad leaves unconnected, reads 1.

| Port | Bit 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| $DC | 2: down | 2: up | TR-A (1: button 2) | 1: button 1 | 1: right | 1: left | 1: down | 1: up |
| $DD | TH-B | TH-A | 1 | Reset (0 pressed) | TR-B (2: button 2) | 2: button 1 | 2: right | 2: left |

Every bit is active low: 0 means pressed (1: is controller 1, 2: is controller 2). A rising TH, A or B, latches the VDP's H counter: a port $3F write that takes a pin from 0 to 1, as an output, or from an output's 0 to an input (which reads 1).

- **Interrupt acknowledge:** the bus floats, so the CPU reads $FF. In IM 0 that is RST $38, and in IM 2 the vector is at I:$FF.
- **Pause:** Pause is wired to /NMI. Here the VDP samples it once a frame, as its V counter becomes 261, which is where MesenCE's VDP samples it. The Z80 takes /NMI on its rising edge, so a press gives one NMI however long it is held.
- **Reset:** the Master System's Reset button is no reset: it reads on port $DD's bit 4 (0 pressed), and games that look at it restart themselves, as Gearsystem has it (MesenCE has no Reset button). The Game Gear has none: there the bit stays 1.
- **The SDSC debug console** is an emulator's port and does nothing on the console itself; port $FD and port $FC read as the joypad ports. Each byte written to port $FD comes out on `sdsc_*`, the way blargg's Game Boy ROMs print over the serial port. A write of 1 to port $FC, the console's "suspend emulation" command, sets `sdsc_stop`. ZEXDOC and ZEXALL send it when they finish.

## The VDP (`sms_vdp`)

The 315-5246 in its Master System mode (mode 4), dot by dot, after MesenCE's model of it, and its legacy TMS9918 modes (below):

- **The line:** 342 dots, 262 lines (NTSC). The picture is 256 pixels by 192, 224 or 240 lines (M1, M3 with M2). The V counter reads as the chip's, jumping back at $DA (192 lines) or $EA (224); the H counter, latched on TH, is the dot count halved with its jump from $93 to $E9.
- **VRAM:** 16 KB in two 8K × 8 banks, even and odd bytes, so the fetches read a 16-bit word at a time on one port (A). The other (B) serves the CPU's slots, its data-port reads and the clear after a reset; it is write-first (a byte written reads back on that clock), as GowinSynthesis can't build a read-before-write port into the GW5A's block RAM.
- **The fetches**, in each active line's dots, as MesenCE has them: a name-table word, two sprite evaluations, and a tile's 4 bit planes in each 8 dots; 8 sprites' X, tile and bit planes from dot 264; the next line's evaluation from dot 326. The CPU's slot is any other even dot. In vertical blanking, or with the display off, the evaluation and the slots take turns every 2 dots until dot 256, and every even dot after that is a slot.
- **The CPU's accesses:** a data port write, and the read that setting an address for reading starts, wait for the next slot; a CRAM write lands in one too. A data port read returns the buffer and refills it at once, as MesenCE does.
- **The picture:** the background with fine and coarse scroll, the locks of the top 2 rows' horizontal scroll and the right 8 columns' vertical scroll, the left column's mask, tile priority, and up to 8 sprites a line (8 × 8 or 8 × 16, zoomed or not, shifted left 8), the 9th setting the overflow flag.
- **Sprite collision** is checked on every line with the display on. Outside the picture the sprites still collide, though they draw nothing and can't overflow (FluBBa's "Offscreen Y, col"; MesenCE misses this one). There, port A fetches the sprites the blanking evaluation found, so the CPU's slots don't change.
- **Interrupts:** the frame interrupt at dot 315 of the line after the picture (as the V counter becomes $C1 with 192 lines), and the line interrupt from its counter (register 10), on `irq`. Reading the status clears both.
- **`frame_end`:** as the line after the picture starts, where MesenCE's frames end.
- **The display's window (`vid_*`):** for HDMI, 240 lines of 256 pixels: the picture in the middle, with the border colour on the lines above and below it (24 lines each way at 192 lines, 8 at 224, none at 240), as a TV shows the border. The picture's lines are its pixels as `pix_*` gives them. `vid_end` marks the window's last line's end. A system keeping pace with a display waits there, so the next window's first line always comes 22 lines later, whatever the mode.

**The legacy TMS9918 modes**, with mode 4 off (register 0's bit 2), as MesenCE draws them on a Master System II (F-16 Fighter and F-16 Fighting Falcon play in Graphic II):

- **The background:** Graphic I (a colour byte for each 8 tiles), Graphic II (each third of the screen its own 256 tiles, registers 3 and 4 masking the tables) and Multicolor (4 × 4-pixel blocks), from a name table at register 2's 4 bits (mode 4 ignores bit 0), with no scrolling and no left-column mask. Each 8 dots fetch a name byte, a pattern byte and a colour byte in the dots mode 4 fetches its name word and planes (Multicolor's colour dot is a CPU slot), and the pattern and colour become 4 planes for the same pixel path.
- **The colours:** each pixel's from the Master System's fixed 16-colour table, not CRAM; colour 0 is register 7's border colour from that table. The border and the blanked display still show CRAM's colour, as in mode 4.
- **Sprites:** the TMS9918's, 4 bytes each (Y, X, name, the early clock bit and a colour) in a 128-byte table at register 5's 7 bits, their patterns at register 6's 3 bits; 8 × 8 or 16 × 16, zoomed or not. One is evaluated a slot, 4 a line: the fifth sets the overflow flag, and its number is the status's low 5 bits until the status is read. In dots 264-325 each sprite's Y (its row again), X, name, attributes and pattern byte are fetched, and a 16 × 16 sprite's right half (an 8 × 8's last dot is a CPU slot). The early clock bit moves a sprite 32 pixels left; a sprite of colour 0 draws nothing.

`testroms/sms/tms` (`rs-tms-*`) checks all of this in four frames, against MesenCE's.

Not here: the legacy text mode (M1, which no game on hand uses; it draws as Graphic I), the Master System I's VDP quirks, and PAL.

## The state without a BIOS

After a reset the system zeroes work RAM and VRAM and puts $AB at `$C000`; `clearing` is high meanwhile, and `ce_m` must stay low until it ends. That is where a BIOS leaves its last write to port $3E, and programs built with devkitSMS read it back from there.

The rest matches what MesenCE does without a BIOS, so the golden frames match:
- port $3E starts at $AB and port $3F at $0F;
- the CPU starts from its reset: PC, I, R and the interrupt state are 0 and the other registers are $FFFF;
- the cartridge's RAM starts zeroed; the host loads it;
- the VDP's registers, CRAM and flags are as a BIOS leaves them (MesenCE's): the display on in mode 4, the frame interrupt pending and enabled, the sprite overflow flag set, the name table at $3800 and the sprite table at $3F00, and CRAM with the BIOS's palette.

## The Game Gear

The Game Gear is the Master System's chips in a handheld, with a different palette, screen and ports. With `gg` high (held through a reset and after it) the core is one, as MesenCE has it:
- **Colours:** CRAM holds 32 colours of 12 bits (red in bits 0-3, green 4-7, blue 8-11), written a word at a time: a byte written at an even CRAM address goes to a latch, and one at an odd address writes its low 4 bits and the latch to that colour. The write lands as it comes, not in an access slot (MesenCE's; the hardware's timing isn't documented that I could find). The latch stays across address changes, so an odd byte takes whatever even byte came last (`rs-gg` checks it). `pix_color` and `vid_color` give the 12 bits.
- **The screen:** the middle 160 × 144 of the display's window (`vid_*`: x 48-207, y 48-191), which in 192-line mode is the picture's lines 24-167. The VDP draws its whole 256 × 192 picture as on the Master System.
- **The start:** the VDP's registers as the Game Gear powers up (MesenCE's: register 0 $06, 1 $80 with the display off, 2-5 $FF, 6 $FB, 7 $F0, 10 $FF), its other state 0, CRAM 0; $A8 at `$C000`.
- **Ports:** Start is bit 7 of port $00 (0 pressed; bit 6 1, an export console), not an NMI (`keys`' Pause bit is Start). Ports $01-$03 and $05 hold what's written, for the link port, which isn't built, starting at $7F, $FF, $00 and $00 as the hardware does (SMS Power!'s documentation and Gearsystem; MesenCE 2.2.1 starts $01 at $FF and $02 at $7F, and `sms_frames.py` sets them to the hardware's), but for $05's bits 0-2, its serial status, which read 0 (nothing sent or received): Gearsystem and MAME have $01 keep all 8 bits and $05's status read only, where MesenCE drops $01's bit 7 and keeps $05's as written (`rs-gg`'s manifest `override`); $04 reads $FF. Port $06 sets the PSG's stereo (`audio/sn76489`'s pan: bits 4-7 left, 0-3 right; `psg_mix_r` is the right side). Reads of ports $07-$3F give $FF, and of $C0-$FF only $C0 and $DC, $C1 and $DD the joypad ports, the rest $FF. Writes to $07 and up decode as the Master System's, but port $3E can't turn the cartridge's slot or the I/O ports off.
- **Not here:** the link port's serial and parallel transfers, and the Game Gear's Master System mode (a Master System cartridge in an adapter, which shows the picture scaled into the screen).

## The cartridge (`sms_cart`)

Three 16 KB slots hold the ROM, banked by one of four mappers (`mapper`). The host picks it as MesenCE does (`rig::sms::mapper_for`), but for the EEPROM:
- **Sega's with a 93C46 EEPROM (3)** for the 7 Game Gear games MAME's software list gives one (`eeprom`), by their CRCs: The Majors Pro Baseball, World Series Baseball (v0 and v1), World Series Baseball '95, Nomo's World Series Baseball, and Pro Yakyuu GG League and '94. A golden line's `eeprom` gives a test ROM one. MesenCE has no EEPROM;
- **Codemasters' (1)** for a ROM over 32 KB whose header has Codemasters' checksum at `$7FE6` and its complement at `$7FE8`, adding to $10000;
- **no mapper (2)** for any other ROM of 48 KB or less;
- **Sega's (0)** for the rest.

MesenCE's few MSX and Korean mappers, which it picks by the ROM's CRC, aren't here: no game on hand uses them.

### Sega's mapper

This is the 315-5235, plus the 315-5208 and 315-5365, which work alike. There is up to 32 KB of RAM in two 16 KB banks. Its registers are write-only:

| Address | Sets |
| --- | --- |
| `$FFFC` | Bit 3 maps RAM at `$8000-$BFFF` in place of slot 2, and bit 2 picks its bank. Bit 4 maps RAM at `$C000-$FFFF` too, in the other bank (the console's work RAM takes priority there while it's on) |
| `$FFFD` | Slot 0's bank, `$0000-$3FFF`. The first 1 KB is always bank 0's, so the interrupt vectors stay put |
| `$FFFE` | Slot 1's bank, `$4000-$7FFF` |
| `$FFFF` | Slot 2's bank, `$8000-$BFFF` |

- **From reset:** the slots hold banks 0, 1 and 2, and the RAM is unmapped.
- **Bank numbers** wrap at the ROM's size (`rom_log2`, rounded up to a power of 2).
- **$FFFC's other bits** do nothing, as in MesenCE: bit 7 (ROM writes) and bits 1-0 (the bank shift). No known game uses them.

### Codemasters' mapper

A write anywhere in `$0000-$3FFF`, `$4000-$7FFF` or `$8000-$BFFF` sets that slot's bank, as MesenCE decodes it; the games write `$0000`, `$4000` and `$8000`. All of slot 0 banks, its first 1 KB included. From reset the slots hold banks 0, 1 and 0. Writes to `$FFFC-$FFFF` go only to the console's work RAM. The 8 KB of RAM that one Codemasters game maps at `$A000` (Ernie Els Golf, on the Game Gear) isn't here.

### Sega's mapper with a 93C46 EEPROM

The banks are Sega's mapper's, but there's no RAM to map. `$FFFC`'s bit 3 puts the EEPROM (`sms_93c46`) at `$8000`, that one address only; the rest of `$8000-$BFFF` stays slot 2's ROM. A write there sets the chip's lines: bit 2 CS, bit 1 the clock, bit 0 DI. A read gives the byte last written, with bit 1 set and bit 0 the chip's DO. A write of `$FFFC` with bit 7 set resets the chip: its busy time ends and CS drops. These are MAME's facts (its `sega8_eeprom` cartridge and 93C46).

The 93C46 here is 64 words of 16 bits. With CS high, a 1 on DI at a rising clock is the start bit, then 2 opcode bits and 6 address bits, high bit first:

| Bits | Command |
| --- | --- |
| `10 aaaaaa` | Read: DO gives a 0, then the word's 16 bits on the next 16 rising clocks, then 1s |
| `01 aaaaaa` | Write: 16 data bits follow |
| `11 aaaaaa` | Erase: the word becomes $FFFF |
| `00 11xxxx` | Unlock (writes enabled) |
| `00 00xxxx` | Lock |
| `00 10xxxx` | Erase all |
| `00 01xxxx` | Write all: 16 data bits follow, and each word is ANDed with them, as after an erase all |

- **Locked from power-up:** writes and erases do nothing until an unlock.
- **Busy:** after a write or erase, DO reads 0 (CS high, no command started) until it's done, and no start bit is taken meanwhile: 1.75 ms a write, 1 ms an erase, 8 ms either of all, as MAME times them, counted in CPU T-states.
- **CS dropping** ends any command. A write that raises CS and the clock at once gives no start bit.
- **The words** live in the cartridge RAM's first 128 bytes, each low byte first, as MAME's `.nv` files: the host loads and saves them as it does a battery game's RAM, with $FF for a new chip.

### No mapper

`$0000-$BFFF` is the ROM from its start, wrapping at its size. There are no registers and no RAM.

### The ROM and the RAM

The ROM is outside, on `rom_addr`/`rom_q`, read a clock after its address comes. The RAM is block RAM inside. The host loads and reads it through `sh_*` while the system is held in reset or stopped.

## Ports of `sms`

| Port | Dir | Width | Meaning |
| --- | --- | --- | --- |
| `clk`, `rst` | in | 1 | Clock; synchronous reset |
| `ce_m` | in | 1 | A master clock tick, at least 2 clocks apart |
| `gg` | in | 1 | A Game Gear (held through a reset and after) |
| `clearing` | out | 1 | Zeroing work RAM and VRAM after a reset: hold `ce_m` low until it ends |
| `cart_addr`, `cart_wdata` | out | 16, 8 | The CPU's address and data |
| `cart_en` | out | 1 | Port $3E enables the cartridge's slot |
| `cart_wr` | out | 1 | A write lands at this clock (the slot on) |
| `cart_hi_wr` | out | 1 | The cartridge may take writes at `$C000-$FFFF` (work RAM is off) |
| `cart_rdata` | in | 8 | The cartridge's byte at `cart_addr`, a clock after it came |
| `cart_hi` | in | 1 | The cartridge maps its RAM at `$C000-$FFFF` |
| `keys` | in | 8 | 1 pressed: Reset (none on the Game Gear), Pause (the Game Gear's Start), then controller 1: 2, 1, right, left, down, up (bit 7 to 0) |
| `keys2` | in | 6 | Controller 2: 2, 1, right, left, down, up |
| `sdsc_data`, `sdsc_valid` | out | 8, 1 | A byte written to port $FD |
| `sdsc_stop` | out | 1 | A write of 1 to port $FC |
| `frame_end` | out | 1 | A frame ends: the line after the picture starts |
| `pix_we` | out | 1 | A pixel of the picture, at `pix_x`, `pix_y` |
| `pix_x`, `pix_y` | out | 8, 8 | Its place |
| `pix_color` | out | 12 | Its colour as CRAM holds it: red in bits 0-1, green 2-3, blue 4-5 (the Game Gear's: 0-3, 4-7, 8-11) |
| `lines` | out | 9 | The picture's lines: 192, 224 or 240 |
| `vid_we`, `vid_x`, `vid_y`, `vid_color` | out | 1, 8, 8, 12 | A pixel of the display's window: 240 lines, the picture in the middle |
| `vid_end` | out | 1 | The window's last line ends |
| `cart_rd` | out | 1 | The CPU's read strobe is on the cartridge's slot below `$C000` |
| `cpu_next` | out | 1 | The next master tick makes a CPU T-state (from registers, for a hold on `ce_m`) |
| `ce` | out | 1 | A CPU T-state |
| `psg_tick` | out | 1 | The PSG counted, with `ce` |
| `psg_mix` | out | 15 | The PSG's channels summed (`audio/sn76489`'s left mix: the Master System's sound is mono) |
| `psg_mix_r` | out | 15 | Its right mix: the Game Gear's right side |
| `psg_wr`, `psg_state` | out | 1, 113 | A write lands at the PSG, and its state (`sms_roms_test` compares it with MesenCE's) |
| `cpu_pc`, `cpu_boundary`, `cpu_halt` | out | 16, 1, 1 | The CPU's `dbg_pc`, `dbg_boundary` and `halt` |

## sms_sys, under the test shell

`sms_sys` puts the system under the test shell ([`debug/test-shell`](../../components/debug/test-shell/)):
- the cartridge's ROM is in block RAM (`ROM_LOG2`, 256 KB by default), or with `ROM_EXT` in an outside memory on the `mem_*` port (`memory/sdram`'s byte port), from address 0; its 32 KB of RAM sits in `sms_cart`;
- the master clock ticks at `M_NUM`/`M_DEN` of the clock;
- it takes each frame's CRC-32 as its pixels come, in `sms_frames.py`'s format (2 bytes a pixel, the colour then 0, row by row);
- the host runs and stops the system by register.

It stops between master ticks, so stopping and starting leave it exactly as if it had run on.

- **ROM outside (`ROM_EXT`):** a ROM byte is fetched as its address comes, while the CPU drives any address in the cartridge's slot below `$C000`, and held. The master tick that makes the CPU's T-state ending a read strobe there waits (`clock_enable`'s hold) until the byte has been there a clock. The address comes a T-state before the strobe, so a fetch has two T-states, about 26 clocks at the boards' rates against an SDRAM read's 8 or so: only a refresh in the way costs time. Register `54` counts the clocks waited. The shell's accesses to the ROM take the port between fetches. `sms_sdram` puts it in an SDRAM (`memory/sdram`), 4 MB of room, as `gb_sdram` does; `sms_axi` behind an AXI slave, through a read cache (`memory/cache`, fetching the next line after a miss) and `memory/axi-bridge`, as `gb_axi` does: the PYNQ-Z2's DDR3 through HP0.
- **HDMI (`VIDEO`):** `sms_video` shows the VDP's display window at 720p through `video/line-scaler`: three times its size, 768 × 720 in the middle, each 2-bit channel spread over 8 bits ($00, $55, $AA, $FF), as HDMI with audio: the PSG's mix resampled to 48 kHz (`audio/resampler`, 800 samples a frame of 3,733.5 PSG ticks, one frame a display frame while keeping pace), each side its own (the same on the Master System). A Game Gear's screen shows three times its size too, 480 × 432 in the middle, black around it, each 4-bit channel spread over 8 bits ($00 to $FF in steps of $11); 5 times (800 × 720) would need a frame buffer, as the Game Gear draws its 144 lines in about 9 ms of a 16.7 ms frame, which the Tang Nano 20K has no block RAM for. With register `34`'s bit 0 the system keeps pace with the display: it waits at each window's end until the display's request at line 670, so each display frame shows one window whole. Keeping pace, a frame limit stops the system at that frame's window's end, where it would wait, so the display frame showing it is drawn whole. The boards run the master clock 1.7% fast (4/17 of the Tang Nano 20K's 46.40625 MHz, 5/17 of the Tang Console 138K's 37.1875 MHz: the same fraction of each board's pixel clock), so a frame of 179,208 ticks takes 98.5% of a display frame; at the console's rate it would take 100.1% and miss every request.

| Shell address | Holds |
| --- | --- |
| `0x00000000-...` | The cartridge's ROM, 2^`ROM_LOG2` bytes, written and read while held in reset |
| `0x01000000-0x0100007F` | Registers (below) |
| `0x02000000-0x02007FFF` | The cartridge's RAM, written while held in reset, read then or while stopped at a limit |
| `0x04000000-0x040007FF` | The SDSC console's bytes: byte n at n mod 2048 |

| Register | Bytes | Meaning |
| --- | --- | --- |
| `0x00` | 1 | Bit 0 run, bit 1 hold the system in reset (from power-up: held) |
| `0x04` | 4 | Stop once this many T-states have run since reset; 0 never |
| `0x08` | 4 | Read-only: T-states since reset, mod 2^32 |
| `0x0C` | 1 | Read-only: bit 0 stopped at a limit, 1 running, 2 the SDSC console's "suspend emulation" came, 3 the CPU is halted, 4 the video CRC asked for has come |
| `0x10` | 4 | Stop once this many frames have ended since reset; 0 never |
| `0x14` | 4 | Read-only: frames ended since reset |
| `0x18` | 4 | Read-only: the last frame's CRC-32 |
| `0x1C` | 2 | Read-only: the last frame's lines |
| `0x20` | 4 | Read-only: bytes written to the SDSC console since reset |
| `0x24` | 2 | `keys`, then `keys2` |
| `0x2A` | 2 | Read-only: the CPU's PC |
| `0x2C` | 2 | Read-only: the room for the cartridge's ROM and RAM, log2 |
| `0x30` | 4 | Read-only: the sound's CRC-32: the PSG's mix at each of its ticks since reset, 16 bits, low byte first |
| `0x34` | 1 | With `VIDEO`: bit 0 keep pace with the display; write bit 1 to take the video CRC |
| `0x36` | 1 | Read-only: bit 0, the video CRC's display frame showed its window whole |
| `0x38` | 4 | The video CRC is of the display frame showing frame this + 1 |
| `0x3C` | 4 | Read-only: the video CRC (of the display frame's TMDS symbols, the data islands' packets as 0, as `nes_video`'s) |
| `0x40` | 4 | Read-only: display frames whose window started on request, then lines late (2 bytes each) |
| `0x44` | 2 | Read-only: lines overwritten before they were shown |
| `0x48` | 4 | Read-only, with `VIDEO`: the CRC-32 of the sample pairs sent to HDMI (left then right, each 16-bit, low byte first) |
| `0x4C` | 4 | Read-only, with `VIDEO`: the sample pairs sent since reset |
| `0x50` | 1 | The cartridge's ROM's size, log2 (13 to 22): its banks wrap there |
| `0x51` | 1 | The cartridge's mapper: 0 Sega's, 1 Codemasters', 2 none, 3 Sega's with a 93C46 |
| `0x52` | 1 | Bit 0: a Game Gear (`sms`'s `gg`); written while held in reset. Its frames' CRCs (register `18`) are of its screen, 160 × 144 (register `1C`: 144) |
| `0x54` | 4 | Read-only, with `ROM_EXT`: clocks the CPU has waited on the ROM since reset |
| `0x58` | 4 | Read-only: the system's writes to the cartridge's RAM (or its EEPROM's words) since reset, none counted while stopped: a battery game saved when it changes |
| `0x5C` | 4 | Read-only: the sound's right side's CRC-32, as register `30`'s (the Game Gear's stereo) |

The harness's [`rig::sms`](../../harness/include/rig/sms.hpp) drives it. `rig::sms::zex_test` runs ZEXDOC or ZEXALL and reads the SDSC console's bytes as they come, then cartridge RAM at the end. `rig::sms::frame_test` runs a frame check: it stops at each frame the ROM's input script changes the keys at, then at the golden frame, and reads its CRC and lines, and the sound's CRC to check against the sim's (`harness/golden/sms_audio_crc32.txt`). A golden line can give the cartridge's RAM too, as the Game Boy's do: `sav=` powers up with a battery save (MesenCE's `.sav`, from its start, the rest 0s), `again` runs twice, the second time from the RAM the first run left, as MesenCE keeps a battery save between runs, and `savcrc=` is the CRC-32 of the 32 KB of RAM at the end; a failure reports the frame and the RAM each, as a save can come out right in a frame that differs. `rig::sms::hdmi_test` runs one on HDMI: the input script without pacing, then keeping pace to the golden frame, and takes the video CRC of the display frame showing it.

## Tests

- **`sms_test`:** small programs report what they read through the SDSC port. Eleven tests cover:
  - the state without a BIOS ($AB at `$C000`), work RAM's mirror, the ports that read the open bus, and the VDP's status from reset;
  - the Sega mapper's three slots, with bank wrap and the fixed first 1 KB;
  - its RAM's two banks at `$8000` and at `$C000` with work RAM off;
  - Codemasters' mapper: its three slots, their banks from reset, all of slot 0 banked, and `$FFFF` not a register;
  - a cartridge without a mapper: the ROM from its start, wrapping, and no registers or RAM;
  - an 8 KB cartridge, mirrored every 8 KB as MesenCE maps it (not padded to 16 KB): the same byte at `$0400`, `$2400`, `$6400` and `$A400`;
  - the cartridge's slot and I/O off through port $3E, run from code copied to work RAM;
  - the joypad ports with TH and TR as inputs and as outputs;
  - Pause as one NMI a press;
  - the VDP's 192, 224 and 240-line modes, which no test ROM covers: the V counter's jump and each frame's lines;
  - the display's window in each mode: 240 lines in order, the picture's pixels in its middle.
- **`sms_roms_test`:** runs each ROM in `testroms/manifest-sms.toml` whose `needs` the system has, against MesenCE's result in `harness/golden/sms_frames_crc32.txt`. A master tick comes every 2 clocks.
  - **Frame checks:** FluBBa's VDP Test's six pages, sverx's Test Suite's menu and System Info, and our own test ROMs' (`testroms/sms`, `rs-gg` a Game Gear's), each run from power-up with its input script to its golden frame, whose CRC-32 and lines must be MesenCE's. The runs that share a ROM and a script run once, on a thread each (about 80 s). `RS_SMS_DUMP=<dir>` writes each frame there, a row a line in hex, for `tools/frame.py --system sms diff` (`--system gg` for a Game Gear's) against `sms_frames.py --dump`. `RS_SMS_GOLDEN_LIST=<file>` with `RS_SMS_ROMS=<dir>` runs another list's frame checks in the same format instead (games, say), with no needs or sound to check, to dump their frames. The sound's CRC at each golden frame must be `harness/golden/sms_audio_crc32.txt`'s, which `RS_SMS_AUDIO_OUT=<file>` writes instead, after an intended change to the sound; the boards must give the same.
  - **The PSG's state:** for each ROM in `harness/golden/sms_psg_crc32.txt` (`tools/mesen/sms_psg.py`: the manifest's ROMs with `psg`), at each instruction that writes the PSG, the PSG's state as that instruction starts must be MesenCE's: the latch, each tone's register, counter, output bit and volume, the noise register, counter, shift register, its input bit, output and volume. The golden line is the count of writes and the CRC of a line each; `RS_SMS_PSG_DUMP=<dir>` writes the lines, to diff against `sms_psg.py --dump`. All 91 writes of `testroms/sms/psg` match. MesenCE's port-write callbacks don't fire in its test runner, so the script watches for the instructions instead, and its `getState` runs the PSG up to the moment. sverx's Test Suite plays tunes on each channel, but only at a button press, which MesenCE's test runner doesn't apply at the same moment every run, so it isn't a check.
  - **ZEXDOC and ZEXALL:** their text in cartridge RAM must match what the SDSC console printed, end with "Tests complete", and have no " expected " (a test's CRC differing). They must also finish within twice MesenCE's frames.
  - The full runs take about 2.5 and 3 hours (267,420 and 316,800 frames). By default each ROM runs to frame 3,000 instead, about 35 of its 67 tests, and the text so far must show none failing.
  - `RS_SMS_LONG=1` runs them to the end.
- **`harness_test`'s `sms_sys` cases:** ZEXDOC's first 200 frames and VDP Test's first page through the shell, as a board runs them, on the bare system and on the PYNQ-Z2's build (`make_sms_axi_sim`: `sms_axi` on the AXI memory model). Also checks the ROM room's limit.
- **`harness_test`'s Master System HDMI cases**, on the Tang Nano 20K's build (`make_sms_hdmi_sim`: `sms_sdram` and the SDRAM model) and the Tang Console 138K's (`make_sms_console_sim`: its SDRAM module, the system clock half the pixel clock), each the same: a receiver decodes VDP Test's first page from the TMDS symbols, keeping pace, and reads its picture back three times its size, with MesenCE's CRC, the border plain, 720p's timing, and the video CRC of `harness/golden/sms_hdmi_crc32.txt`, and every 48 kHz sample pair `sms_sys` sent arriving in the HDMI audio packets, in order; ZEXDOC's first 100 frames with the ROM in the SDRAM, waiting on it under 5% of the time; and a frame taking at most 98.6% of a display frame. The Game Gear's case, on both builds: `rs-gg`'s screen decoded three times its size with MesenCE's CRC, black around it, every sample pair of both sides.

## Status

- **The VDP:** all 8 frame checks match. On VDP Test, every result is Ok. but MesenCE's own miss on the sprite page ("Offscreen Y, col"), where the golden frame is the hardware's (Gearsystem's) and the core gives it.
- **ZEXDOC and ZEXALL:** both passed to the end in `sms_roms_test` with `RS_SMS_LONG=1` before the VDP (S2): ZEXDOC suspends the SDSC console at frame 267,421 and ZEXALL at 316,798; MesenCE's results come at 267,420 and 316,800, which its check (every 60 frames) rounds up. The two runs took 3 h 45 min together on two threads. They now run with the VDP's frames and interrupts.
- **The PSG:** its state is MesenCE's at all 91 writes of our PSG test ROM, which writes every register through each path the port has; each frame check's sound has the sim's CRC.
- **Still to come:**
  - the PSG on the boards: the sound's CRCs and an HDMI recording (S5);
  - the Tang Nano 20K's HDMI capture (S4);
  - Codemasters' mapper in its games, which are all Game Gear games here (S7);
  - the Game Gear (S7): its core matches MesenCE on `rs-gg` in the sim and on all three boards, and its screen and stereo sound reach HDMI in the sim; its games.

## References

- SMS Power!'s development documents (smspower.org) on the memory and I/O control ports, the port decoding and the Sega mapper: the facts here, checked against MesenCE.
- FluBBa's SMS VDP Test (its source and ReadMe): what each VDP test checks, the hardware's collisions in the border included.
- [MesenCE](https://github.com/SourMesen/Mesen2)'s Master System, read for facts (never copied):
  - the open bus on the Master System II;
  - port $3E's priorities;
  - the joypad ports and TH;
  - the state without a BIOS, $AB at `$C000` included;
  - the Sega mapper's fixed 1 KB, and its RAM at `$C000`;
  - how it picks a mapper, and Codemasters' mapper;
  - the size of its battery saves (`.sav`: 8, 16 or 32 KB, by what was written);
  - where Pause is sampled;
  - the VDP: its dot schedule of fetches and slots, the counters, the flags and interrupts, the registers and the state without a BIOS.
- Eric R. Quinn's SDSC debug console (`sdsc.inc` in ZEXALL-SMS's source): ports $FC and $FD and the "suspend emulation" command.
