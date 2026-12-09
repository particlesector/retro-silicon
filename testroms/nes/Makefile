# SPDX-License-Identifier: Apache-2.0
# retro-silicon's own NES test ROMs (README.md): banks.s built once for each mapper with cc65's
# ca65 and ld65 (2.19), laid out by mkrom.py.
MAPPERS := 71 79 148 206 232
ROMS := $(foreach m,$(MAPPERS),banks_m$(m).nes)

all: $(ROMS)

banks_m%.nes: banks.s banks_tests.inc banks.cfg mkrom.py
	ca65 -D MAPPER=$* -o banks_m$*.o banks.s
	ld65 -C banks.cfg -o banks_m$*.bin banks_m$*.o
	python3 -I mkrom.py $* banks_m$*.bin $@
	rm -f banks_m$*.o banks_m$*.bin

clean:
	rm -f $(ROMS) *.o *.bin

.PHONY: all clean
