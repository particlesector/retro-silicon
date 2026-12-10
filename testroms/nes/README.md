# NES test ROMs

Our own test ROMs for the NES, for mappers no public test ROM covers (Holy Mapperel covers Color Dreams, BNROM and GxROM, among others). `make` builds them with cc65 2.19's ca65 and ld65, and `mkrom.py` lays each image out; `testroms/fetch.py` does it into its folder and checks each against `testroms/manifest.toml`. Each is checked by its frame (`harness/golden/nes_frames_crc32.txt`, from MesenCE, as with the other ROMs).

| ROM | Mapper | Tests |
| --- | --- | --- |
| `banks_m71` | 71, Camerica BF909x | Each 16 KB bank at `$8000` by a write to `$C000-$FFFF`, and the last 16 KB fixed at `$C000` (128 KB of PRG, CHR RAM); then the mirroring: a write to `$8001` leaves the header's, and a write of `$10` to `$9000` gives one-screen mirroring on the lower page, shown by a row written at `$2800` (from Micro Machines and Fire Hawk) |
| `banks_m79` | 79, NINA-03/06 | Each 32 KB PRG bank (bit 3) and 8 KB CHR bank (bits 2-0) by a write to `$4100`; `$5F00` is a mirror of the register, and `$4200` (address bit 8 clear) isn't one (64 KB of each) |
| `banks_m148` | 148, Sachen SA-0037 | The same banks by writes to `$8000-$FFFF` |
| `banks_m206` | 206, Namco 108 | R6 and R7's 8 KB PRG banks at `$8000` and `$A000` and the last 16 KB fixed at `$C000`; R0 and R1's 2 KB CHR banks (their bit 0 ignored) and R2-R5's 1 KB banks (128 KB of PRG, 64 KB of CHR) |
| `banks_m232` | 232, Camerica Quattro | Each 64 KB block (bits 4-3, by a write to `$8000-$BFFF`) and each 16 KB page in it at `$8000` (bits 1-0, by a write to `$C000-$FFFF`), with the block's last page at `$C000` (256 KB of PRG, CHR RAM) |

**How they work.** `banks.s` is one program, built once for each mapper (`ca65 -D MAPPER=n`). Every 8 KB of PRG starts with its own number and ends with the same 1 KB of code, so the program runs from whichever bank is at `$E000`, and every 1 KB of CHR ROM holds the hex digits (tiles 0-15) and its own number (tile 16). For each bank setting, the program reads the number at the start of each PRG window and the CHR tile's number through `$2007`, and prints them all as hex, eight to a row: the picture is the mapper's banking. A write to `$8000-$FFFF` goes to the byte of a table in ROM that holds the value written, so a board with bus conflicts sees the same value.
