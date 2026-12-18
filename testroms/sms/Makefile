# SPDX-License-Identifier: Apache-2.0
# retro-silicon's own Master System test ROMs: one .sms from each .asm, with WLA DX 10.8
# (wla-z80 and wlalink; tools/fetch.sh in the rig installs it, as FluBBa's VDP Test needs it too).
# The Game Gear's (gg*.asm) are .gg, as emulators tell a Game Gear's ROM by its name.
GG_ASM := $(wildcard gg*.asm)
ROMS := $(patsubst %.asm,%.sms,$(filter-out $(GG_ASM),$(wildcard *.asm))) $(patsubst %.asm,%.gg,$(GG_ASM))

all: $(ROMS)

%.sms: %.asm
	wla-z80 -o $*.o $<
	printf '[objects]\n$*.o\n' > $*.link
	wlalink -d -r $*.link $@
	rm -f $*.o $*.link

%.gg: %.asm
	wla-z80 -o $*.o $<
	printf '[objects]\n$*.o\n' > $*.link
	wlalink -d -r $*.link $@
	rm -f $*.o $*.link

clean:
	rm -f $(ROMS) *.o *.link

.PHONY: all clean
