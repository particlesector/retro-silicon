# SPDX-License-Identifier: Apache-2.0
# retro-silicon's own Master System test ROMs: one 32 KB .sms from each .asm, with WLA DX 10.8
# (wla-z80 and wlalink; tools/fetch.sh in the rig installs it, as FluBBa's VDP Test needs it too).
ROMS := $(patsubst %.asm,%.sms,$(wildcard *.asm))

all: $(ROMS)

%.sms: %.asm
	wla-z80 -o $*.o $<
	printf '[objects]\n$*.o\n' > $*.link
	wlalink -d -r $*.link $@
	rm -f $*.o $*.link

clean:
	rm -f $(ROMS) *.o *.link

.PHONY: all clean
