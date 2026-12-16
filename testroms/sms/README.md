# Master System test ROMs

Our own test ROMs for the Master System, for behaviour that no public test suite covers. Each is a 32 KB cartridge written for WLA DX 10.8 (`wla-z80`, `wlalink`); `make` builds them, and `testroms/fetch.py` does it into its folder and checks each against `testroms/manifest-sms.toml`.

| ROM | Tests |
| --- | --- |
| `psg` | The PSG (SN76489), which no public test ROM covers and which can't be read back: a table of writes through every path the port has (latch and data bytes to every register, data bytes to a volume or the noise register, tones of 0 and 1, both noise modes at each rate and at tone 2's, the noise register's reset, two writes within one tick, every volume step, the port's mirrors at `$7E` and `$40`), with waits between. It checks nothing itself: the harness compares the PSG's state at each write with MesenCE's (`tools/mesen/sms_psg.py`) and the sound's CRC with the sim's |
| `tune` | About 10 seconds of music on the PSG, over and over, from power-up without input, for hearing the console's sound: a lead on tone 0 that decays, a bass on tone 1, white noise hits on the beats, and the screen a new colour at each note. Its frame is MesenCE's at frame 600 and its sound CRC the sim's; `sms-hdmi` plays it on a board while the capture dongle records |
