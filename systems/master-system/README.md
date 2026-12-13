# Master System

The Sega Master System: an export Master System II (NTSC), started without a BIOS. The Z80 ([`cpu/z80`](../../components/cpu/z80/)) sits on the console's memory map and port decoding, with its 8 KB of work RAM, the memory control port, the I/O control port with TH and TR, the two joypad ports, Pause, and the SDSC debug console's port. The cartridge is outside the core; `sms_cart` is a cartridge with Sega's mapper and its RAM.

Module `sms`. **In progress** (S2 of the rig's Master System roadmap). The VDP (S3) and the PSG (S5) aren't here yet. Until they are, their ports read $FF and ignore writes, /INT stays high, and a frame is a count of T-states. ZEXDOC and ZEXALL ([Maxim's Master System ports](https://github.com/maxim-zhao/zexall-sms)) run on it in the sim, printing to the SDSC console and to cartridge RAM (below).

## Timing

- **T-states:** the system steps one T-state per `ce`, 3.579545 MHz on the console (315/88 MHz: 35/264 of a 27 MHz clock).
- **Clock-enable spacing:** `ce` must come at least 2 clocks apart, because a read takes block RAM's registered output a clock after its address came.
- **Writes** land at the clock that ends their strobe T-state.

The Master System has no wait states, so the CPU's `wait_req` is low.

**Frames, until the VDP.** A frame is 262 lines of 228 T-states (59,736 T-states, NTSC's), counted from reset. `frame_end` marks the end of each. The VDP will take this over in S3, with its line and frame interrupts.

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

The VDP, its counters and the PSG come in S3 and S5. Until then they read $FF and ignore writes.

- **Port $3E, memory control.** These bits are used: 6 turns the cartridge's slot off, 4 turns work RAM off, and 2 turns the joypad ports off (they then read $FF). A BIOS hands over with $AB: the cartridge, work RAM and I/O on, with the BIOS, card and expansion slots off. That is the state from reset here, with no BIOS, card or expansion slot.
- **Port $3F, I/O control.** Bits 0-3 make TR-A, TH-A, TR-B and TH-B inputs. Bits 4-7 are their levels when they are outputs. From reset it is $0F, with all four inputs.
- **Reading the pins back.** A pin set as an output reads back the level written. That is the export console's behaviour; the Japanese one reads TH inverted. As an input, a pin reads the controller: TR is button 2, and TH, which a joypad leaves unconnected, reads 1.

| Port | Bit 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| $DC | 2: down | 2: up | TR-A (1: button 2) | 1: button 1 | 1: right | 1: left | 1: down | 1: up |
| $DD | TH-B | TH-A | 1 | 1 (no reset button) | TR-B (2: button 2) | 2: button 1 | 2: right | 2: left |

Every bit is active low: 0 means pressed (1: is controller 1, 2: is controller 2). TH's rising edge latches the VDP's H counter on the console; that comes with the VDP.

- **Interrupt acknowledge:** the bus floats, so the CPU reads $FF. In IM 0 that is RST $38, and in IM 2 the vector is at I:$FF.
- **Pause:** Pause is wired to /NMI. Here it is sampled once a frame, as line 261 starts, which is where MesenCE's VDP samples it. The Z80 takes /NMI on its rising edge, so a press gives one NMI however long it is held.
- **The SDSC debug console** is an emulator's port and does nothing on the console itself; port $FD and port $FC read as the joypad ports. Each byte written to port $FD comes out on `sdsc_*`, the way blargg's Game Boy ROMs print over the serial port. A write of 1 to port $FC, the console's "suspend emulation" command, sets `sdsc_stop`. ZEXDOC and ZEXALL send it when they finish.

## The state without a BIOS

After a reset the system zeroes work RAM and puts $AB at `$C000`; `clearing` is high meanwhile, and `ce` must stay low until it ends. That is where a BIOS leaves its last write to port $3E, and programs built with devkitSMS read it back from there.

The rest matches what MesenCE does without a BIOS, so the golden frames match:
- port $3E starts at $AB and port $3F at $0F;
- the CPU starts from its reset: PC, I, R and the interrupt state are 0 and the other registers are $FFFF;
- the cartridge's RAM starts zeroed; the host loads it.

## The cartridge (`sms_cart`)

This is Sega's mapper: the 315-5235, plus the 315-5208 and 315-5365, which work alike. Three 16 KB slots hold the ROM, and there is up to 32 KB of RAM in two 16 KB banks. Its registers are write-only:

| Address | Sets |
| --- | --- |
| `$FFFC` | Bit 3 maps RAM at `$8000-$BFFF` in place of slot 2, and bit 2 picks its bank. Bit 4 maps RAM at `$C000-$FFFF` too, in the other bank (the console's work RAM takes priority there while it's on) |
| `$FFFD` | Slot 0's bank, `$0000-$3FFF`. The first 1 KB is always bank 0's, so the interrupt vectors stay put |
| `$FFFE` | Slot 1's bank, `$4000-$7FFF` |
| `$FFFF` | Slot 2's bank, `$8000-$BFFF` |

- **From reset:** the slots hold banks 0, 1 and 2, and the RAM is unmapped.
- **Bank numbers** wrap at the ROM's size (`rom_log2`, rounded up to a power of 2).
- **$FFFC's other bits** do nothing, as in MesenCE: bit 7 (ROM writes) and bits 1-0 (the bank shift). No known game uses them.

The ROM is outside, on `rom_addr`/`rom_q`, read a clock after its address comes. The RAM is block RAM inside. The host loads and reads it through `sh_*` while the system is held in reset or stopped.

## Ports of `sms`

| Port | Dir | Width | Meaning |
| --- | --- | --- | --- |
| `clk`, `rst` | in | 1 | Clock; synchronous reset |
| `ce` | in | 1 | One T-state, at least 2 clocks apart |
| `clearing` | out | 1 | Zeroing work RAM after a reset: hold `ce` low until it ends |
| `cart_addr`, `cart_wdata` | out | 16, 8 | The CPU's address and data |
| `cart_en` | out | 1 | Port $3E enables the cartridge's slot |
| `cart_wr` | out | 1 | A write lands at this clock (the slot on) |
| `cart_hi_wr` | out | 1 | The cartridge may take writes at `$C000-$FFFF` (work RAM is off) |
| `cart_rdata` | in | 8 | The cartridge's byte at `cart_addr`, a clock after it came |
| `cart_hi` | in | 1 | The cartridge maps its RAM at `$C000-$FFFF` |
| `keys` | in | 7 | Controller 1, 1 pressed: Pause, 2, 1, right, left, down, up (bit 6 to 0) |
| `keys2` | in | 6 | Controller 2: 2, 1, right, left, down, up |
| `sdsc_data`, `sdsc_valid` | out | 8, 1 | A byte written to port $FD |
| `sdsc_stop` | out | 1 | A write of 1 to port $FC |
| `frame_end` | out | 1 | A frame ends |
| `cpu_pc`, `cpu_boundary`, `cpu_halt` | out | 16, 1, 1 | The CPU's `dbg_pc`, `dbg_boundary` and `halt` |

## sms_sys, under the test shell

`sms_sys` puts the system under the test shell ([`debug/test-shell`](../../components/debug/test-shell/)):
- the cartridge's ROM is in block RAM (`ROM_LOG2`, 256 KB by default) and its 32 KB of RAM sits in `sms_cart`;
- T-states come at `T_NUM`/`T_DEN` of the clock;
- the host runs and stops the system by register.

It stops between T-states, so stopping and starting leave it exactly as if it had run on.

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
| `0x0C` | 1 | Read-only: bit 0 stopped at a limit, 1 running, 2 the SDSC console's "suspend emulation" came, 3 the CPU is halted |
| `0x10` | 4 | Stop once this many frames have ended since reset; 0 never |
| `0x14` | 4 | Read-only: frames ended since reset |
| `0x20` | 4 | Read-only: bytes written to the SDSC console since reset |
| `0x24` | 2 | `keys`, then `keys2` |
| `0x2A` | 2 | Read-only: the CPU's PC |
| `0x2C` | 2 | Read-only: the room for the cartridge's ROM and RAM, log2 |
| `0x50` | 1 | The cartridge's ROM's size, log2 (14 to 22): its banks wrap there |

The harness's [`rig::sms`](../../harness/include/rig/sms.hpp) drives it. `rig::sms::zex_test` runs ZEXDOC or ZEXALL and reads the SDSC console's bytes as they come, then cartridge RAM at the end.

## Tests

- **`sms_test`:** small programs report what they read through the SDSC port. Five tests cover:
  - the state without a BIOS ($AB at `$C000`), work RAM's mirror, and the ports that read the open bus;
  - the Sega mapper's three slots, with bank wrap and the fixed first 1 KB;
  - its RAM's two banks at `$8000` and at `$C000` with work RAM off;
  - the cartridge's slot and I/O off through port $3E, run from code copied to work RAM;
  - the joypad ports with TH and TR as inputs and as outputs;
  - Pause as one NMI a press.
- **`sms_roms_test`:** runs each ROM in `testroms/manifest-sms.toml` whose `needs` the system has, against MesenCE's result in `harness/golden/sms_frames_crc32.txt`. A T-state comes every 2 clocks. For now these are ZEXDOC and ZEXALL. Their text in cartridge RAM must match what the SDSC console printed, end with "Tests complete", and have no " expected " (a test's CRC differing). They must also finish within twice MesenCE's frames.
  - The full runs take about 2.5 and 3 hours (267,420 and 316,800 frames). By default each ROM runs to frame 3,000 instead, about 35 of its 67 tests, and the text so far must show none failing.
  - `RS_SMS_LONG=1` runs them to the end.
- **`harness_test`'s `sms_sys` cases:** ZEXDOC's first 200 frames through the shell, as a board runs it. Also checks the ROM room's limit.

## Status

- **ZEXDOC and ZEXALL:** both pass to the end in `sms_roms_test` with `RS_SMS_LONG=1`. ZEXDOC suspends the SDSC console at frame 267,421 and ZEXALL at 316,798; MesenCE's results come at 267,420 and 316,800, which its check (every 60 frames) rounds up. The text in cartridge RAM matches the SDSC console's text. The two runs took 3 h 45 min together on two threads. Until the VDP (S3), a frame here is 59,736 T-states from reset, not lined up with MesenCE's frames, so the counts can differ by a frame or so.
- **Still to come:**
  - the VDP (S3), with the frame and line interrupts and the H counter's latch on TH;
  - the PSG (S5);
  - the boards (S4);
  - the other mappers (Codemasters and the Korean ones), as games on hand need them;
  - the Game Gear (S7).

## References

- SMS Power!'s development documents (smspower.org) on the memory and I/O control ports, the port decoding and the Sega mapper: the facts here, checked against MesenCE.
- [MesenCE](https://github.com/SourMesen/Mesen2)'s Master System, read for facts (never copied):
  - the open bus on the Master System II;
  - port $3E's priorities;
  - the joypad ports and TH;
  - the state without a BIOS, $AB at `$C000` included;
  - the Sega mapper's fixed 1 KB, and its RAM at `$C000`;
  - where Pause is sampled.
- Eric R. Quinn's SDSC debug console (`sdsc.inc` in ZEXALL-SMS's source): ports $FC and $FD and the "suspend emulation" command.
