# Tang Nano 20K

Sipeed Tang Nano 20K: Gowin GW2AR-LV18QN88C8/I7 (family GW2A-18C), 27 MHz oscillator on pin 4, six LEDs on pins 15–20 (active low), 8 MB of SDRAM inside the FPGA package, an HDMI connector on pins 33–40, and an onboard BL616 USB bridge for JTAG and a UART.

## Building

`build.sh` runs `../gowin/build.sh` (Yosys, nextpnr-himbaechel and gowin_pack, with OSS CAD Suite on PATH) for this part at 27 MHz. A missed timing constraint fails the build.

```sh
boards/tang-nano-20k/build.sh -t <top> -c <pins.cst> -o <outdir> [-f <MHz>] [-k NET=MHz]... [-g NAME=VALUE]... <sources...>
```

`-f` constrains the oscillator's clock; `-k` constrains a clock the design makes itself, from a PLL or divider, whose rate nextpnr doesn't work out.

The CMake build runs it for each design below when nextpnr-himbaechel is on PATH (turn that off with `-DRS_BITSTREAMS=OFF`); bitstreams land in `build/fpga/<name>/`.

Load a bitstream into the FPGA's configuration SRAM, which is lost at power-off but doesn't wear the flash:

```sh
openFPGALoader -b tangnano20k build/fpga/uart_echo/uart_echo.fs
```

## Designs

| Target | Design | Pins file | Notes |
| --- | --- | --- | --- |
| `uart_echo_bitstream` | `systems/uart-echo` | `uart_echo.cst` | 1.5 Mbaud (`CLKS_PER_BIT=18`) |
| `shell_ram_bitstream` | `systems/shell-ram` | `uart_echo.cst` | 1.5 Mbaud; `BUILD_ID` from the RTL's SHA-256 |
| `shell_sdram_bitstream` | `systems/shell-sdram`, through `rtl/shell_sdram_top.sv` | `uart_echo.cst` | As shell-ram, with the SDRAM |
| `nes_bitstream` | `systems/nes` on the SDRAM (`nes_sdram`), through `rtl/nes_top.sv` | `nes.cst` | 46.40625 MHz from the PLL; HDMI at 720p (below) |
| `a2600_bitstream` | `systems/atari-2600`'s `a2600_sys` with HDMI, through `rtl/a2600_top.sv` | `nes.cst` | The NES's clocks (below): 46.40625 MHz, colour clocks at 7/89 (2% fast of NTSC's, to keep pace); HDMI at 720p |
| `gb_bitstream` | `systems/game-boy`'s `gb_sys` with HDMI, through `rtl/gb_top.sv` | `nes.cst` | The NES's clocks (below): 46.40625 MHz, T-cycles at 7/76 (1.9% fast of the console's, to keep pace); the cartridge's ROM (up to 8 MB) in the SDRAM (`gb_sdram`), its RAM (32 KB) in block RAM; HDMI at 720p. A Game Boy only: built without the Color (`CGB` 0), which needs more block RAM than the GW2AR-18 has |
| `sms_bitstream` | `systems/master-system`'s `sms_sys` with HDMI, through `rtl/sms_top.sv` | `nes.cst` | The NES's clocks (below): 46.40625 MHz, master ticks at 4/17 (1.7% fast of the console's, to keep pace); the cartridge's ROM (up to 4 MB) in the SDRAM (`sms_sdram`), its RAM (32 KB) in block RAM; HDMI at 720p |

## SDRAM

The GW2AR-18's 2M × 32 SDRAM is wired inside the package to ports the toolchain recognises by name (`O_sdram_clk`, `O_sdram_addr`, `IO_sdram_dq` and so on), so a board top just declares them; they need no constraints. `rtl/*_top.sv` wrap a system that uses `memory/sdram`, drive the SDRAM's clock with the inverse of the system clock, and turn the controller's split data bus into the tristate `IO_sdram_dq`. nextpnr warns that it routes the clock to that inverter through general routing; at 27 MHz the half-cycle margin covers the extra delay, and a 1 MB and an 8 MB write-and-check pass.

## Clocks and HDMI

The NES makes its clocks with the one rPLL from the 27 MHz oscillator: 371.25 MHz (x55/4), the HDMI serializers' clock. `CLKDIV` divides that by 5 for the 74.25 MHz pixel clock, and the PLL's divided output, 371.25 / 8 = 46.40625 MHz, is the system clock. `DQCE` holds the system clock off until the PLL locks, so the SDRAM's power-up wait counts real time. The SDRAM's clock is the inverse of the PLL's output before `DQCE`, not after: with the open flow, an inverted `DQCE` output on `O_sdram_clk` leaves the SDRAM dead (every read is 0xFF, at 27 MHz as at 46), while either half alone works. At 46.40625 MHz a UART bit is 31 clocks (1.497 Mbaud, 0.2% slow of 1.5) and the PPU's dot rate is 13/110 of the clock, 2.1% faster than NTSC's: keeping pace with the display, the NES waits at each frame's end, and the 2% leaves room for memory waits, as on the PYNQ-Z2 (its README says why). The system clock leaves room for the SDRAM to serve the PPU's CHR reads too, when mappers need them.

The 2600 (`rtl/a2600_top.sv`) uses the same clocks without the SDRAM: its colour clock is 7/89 of the system clock, 3.64986 MHz, 1.96% faster than NTSC's, so a frame of 262 lines takes 98.2% of a display frame and it keeps pace as the NES does.

The Game Boy (`rtl/gb_top.sv`) does too, with its cartridge's ROM in the SDRAM (`gb_sdram`, G6; up to 8 MB) and its RAM in block RAM: its T-cycle is 7/76 of the system clock, 4.27426 MHz, 1.91% faster than the console's 4.194304, so a frame of 70,224 T-cycles takes 98.6% of a display frame (at the console's rate, 100.5%: it would miss every request).
- **Block RAM:** 35 of the GW2AR-18's 46 with the ROM in the SDRAM and 32 KB of cartridge RAM (G6; 39 with a 32 KB ROM in block RAM before). With Yosys, an 8-bit memory whose writing port also reads takes twice the block RAM (`gb_sys`'s README says how its memories avoid that); the first build, with two such, needed 59.
- **Timing:** the PPU's step for a dot is one clock's logic, and choosing the next object (the lowest X of ten, then the lowest slot) in it, in a chain of ten comparisons, held the system clock to 30 MHz. The choice is now made a clock ahead, in a tree of four comparisons' depth: 71.2 MHz, against the 46.4 it needs.
- **The APU (G5):** with it the build first missed timing (43 MHz): the CPU's write address and data ran through the APU's trigger logic in one clock. The APU takes them registered (they're steady the clock before a write lands): 57.3 MHz. Its mixes first scaled by NR50 with a multiply, which Yosys put in two `MULT9X9` blocks, signed; on the chip one product of `dmg_sound-01` came out wrong (-1 x 7 as 505) while the netlist was right, so the mixes now scale with adds (`audio/apu-gb`'s README). All 98 test ROMs then match MesenCE's results and frames and the sim's sound.
- **The cartridge (G6):** the CPU's ROM reads come from the SDRAM through `gb_sdram`; a T-cycle waits only when a fetch isn't done by the M-cycle's last one (`gb_sys`'s register 54 counts them), and over all 129 test ROMs none waited. Its first build decided that wait from the CPU's address in the same clock, in front of the T-cycle enable, and cost the 138K and the PYNQ-Z2 most of their margin; it's registered now (the address is steady three T-cycles before). The system clock places at 55.6 MHz, 20% over the 46.4 it runs at.
- **No Game Boy Color (G7).** Built with the Color, the Game Boy needed 77 of the 46 block RAMs (its frame buffer at 15 bits a pixel 23, the cartridge's RAM 16, the Color's 32 KB of work RAM 16, two banks of video RAM 8, its boot ROM 2) and 87% of the LUTs; with the cartridge and work RAM moved to the SDRAM it would still need about 45 blocks at about 90% of the LUTs, no room for timing margin. So `gb_top` builds `systems/game-boy` with `CGB` 0: 34 of 46 block RAMs, 67% of the LUTs, the system clock at 59.9 MHz (29% over, at G7's end), and a Color ROM is skipped (`rig::gb`'s `kNoColor`, register 2C's byte 2). The Color runs on the Tang Console 138K and the PYNQ-Z2.

The Master System (`rtl/sms_top.sv`, S4 of its roadmap) does too, with its cartridge's ROM in the SDRAM (`sms_sdram`; up to 4 MB) and its RAM in block RAM: its master tick is 4/17 of the system clock, 10.9191 MHz, 1.68% faster than the console's 10.738635, so a frame of 179,208 ticks takes 98.5% of a display frame (at the console's rate, 100.1%). The picture is the VDP's 240-line display window (the picture in the middle, the border colour above and below) three times its size, 768 × 720.
- **First build (Dec 13, seed 1):** 41 of the 46 block RAMs (the cartridge's RAM 16, video RAM 8, work RAM 4, the scaler's ring of lines and the shell's buffers the rest), 59% of the LUTs; the system clock places at 67.1 MHz, 45% over the 46.4 it runs at, and the pixel clock at 185 MHz.

`../gowin/rtl/tmds_phy.sv` serializes each 10-bit TMDS symbol (`OSER10`) onto the connector's pairs as true LVDS (`TLVDS_OBUF`, `LVDS25`). Every HDMI pair here is a true-LVDS pair, where the open flow doesn't allow emulated LVDS, and true LVDS outputs set their bank's I/O standard for the whole bank. So nothing else can share banks 4 and 5 with HDMI: the UART pins moved from 41/42, in bank 4, to 71/72.

## UART

Use an external 3.3 V USB-serial adapter for anything beyond short exchanges: FPGA pin 72 (TX) to the adapter's RX, the adapter's TX to FPGA pin 71 (RX), and a ground. Pins 71 and 72 are in bank 1, away from the HDMI pairs' banks. The onboard BL616's UART drops data in host-to-FPGA bursts over about 65 bytes, and corrupts sustained FPGA-to-host streams, after which it stops passing data until the board is power-cycled. See [docs/decisions/0002-uart-link.md](../../docs/decisions/0002-uart-link.md).
