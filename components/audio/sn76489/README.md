# sn76489

The SN76489 sound generator as Sega built it into the Master System's and the Game Gear's VDP: three square-wave tone channels and a noise channel, each with a 4-bit attenuator, written a byte at a time through one port. The noise channel's shift register is Sega's: 16 bits, white noise from taps 0 and 3. The Game Gear's stereo register (its port `$06`) routes each channel to the left and right outputs. Its timing and state follow MesenCE's model of the chip (read for facts), checked write by write against MesenCE's own (below); the facts about Sega's chip come from SMS Power!'s SN76489 page.

Module `sn76489`.

## How it works

- **Ticks:** the chip counts at the CPU's clock over 16 (3.58 MHz / 16, about 224 kHz): a `tick` every 16 `ce`, the first at the 17th after reset (`TICK_PHASE` moves it), as MesenCE's first is.
- **Tones:** each has a 10-bit counter. On a tick, a counter at 0 or 1 reloads from the channel's register and its output flips; otherwise it counts down. So the output's period is 2 × N ticks, N being the register.
- **Tones of 0 and 1** hold their output at 1 on Sega's chip, which games' sample playback relies on (a tone of 1 at full volume, its volume changed for each sample). The counter still flips its output bit every tick, as MesenCE's does, so the state matches MesenCE's; `bits` and the mixes take the held 1.
- **Noise:** its counter reloads at `$10`, `$20` or `$40`, or tone 2's register (the noise register's low 2 bits), and its input bit flips each reload; the shift register steps as that bit rises, so every 2 reloads. It shifts right, its new bit 15 bit 0 (periodic noise) or bit 0 XOR bit 3 (white, the register's bit 2); the output is the new bit 0. Writing the noise register, by a latch or a data byte, resets it to `$8000`. White noise repeats every 57,337 steps, periodic noise every 16, a 1 in 16 of them.
- **Writes:** a byte with bit 7 set latches the register it names (bits 6-4: channel, then volume or tone) and writes its low 4 bits there: a tone's low 4 bits, a volume, or the noise register. A byte with bit 7 clear writes the latched register again: its low 6 bits as a tone's high 6, or its low bits to a volume or the noise register (games rely on both: SMS Power! names Alex Kidd in Miracle World and Micro Machines). A write in the same `ce` as a tick lands after it.
- **Volume:** each step is 2 dB down; 15 is off. The amplitudes are 8191 × 10^(−v/10), rounded, so the four channels' sum fits 15 bits. Sega's chip in the Master System II clips its loudest three steps; that isn't modelled.
- **Power-up:** the volumes off (15), the tone registers, counters and outputs 0, the noise register 0 and its shift register `$8000`, the latch on tone 0, the stereo register `$FF` (every channel both sides), as MesenCE starts.

## Ports

| Port | Dir | Width | Meaning |
| --- | --- | --- | --- |
| `clk`, `rst` | in | 1 | Clock; synchronous reset to the power-up state |
| `ce` | in | 1 | A CPU clock (T-state) |
| `wr`, `wdata` | in | 1, 8 | A write to the chip's port, with `ce` |
| `pan_wr`, `pan_wdata` | in | 1, 8 | A write to the Game Gear's stereo register, with `ce`: bits 0-3 each channel right, 4-7 left |
| `tick` | out | 1 | The chip counted at this `ce` |
| `bits` | out | 4 | Each channel's output bit, the noise in bit 3 (a tone of 0 or 1 as 1) |
| `vols` | out | 16 | Each channel's attenuation, the noise in the top nibble |
| `mix_l`, `mix_r` | out | 15 | The channels routed to each side, summed: 0 to 32,764 |
| `dbg_*` | out | | The state, as MesenCE's Lua shows its own: the latch, each tone's reload, counter and output, the noise register, counter, shift register, its input bit and output, the stereo register |

## Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `TICK_PHASE` | 0 | 0-15: where ticks fall among the `ce`, counted from reset |

## Status

Sim tests (`sim/sn76489_test.cpp`):

- the power-up state is silence, and ticks come every 16 `ce`;
- latch and data bytes: a tone's low and high bits, data bytes to a tone, a volume and the noise register, the latch kept;
- a tone's output flips every N ticks (N 2, 3, `$FE` and `$3FF`); a tone of 0 or 1 holds it at 1;
- periodic noise is 1 for one step in 16, and steps every 2 × `$10`, `$20`, `$40` or tone 2's ticks;
- white noise repeats every 57,337 steps (moving its tap to bit 2 fails this), and a noise write resets it;
- the volume steps and the Game Gear's stereo register.

In `systems/master-system`, the PSG's state at each write (`tools/mesen/sms_psg.py`) is MesenCE's for all 91 writes of `testroms/sms/psg.sms`, which writes every register through each path the port has and each instruction that writes a port.

## What it leaves out

- the Master System II's clipping of the loudest three volume steps (sverx's Test Suite has a test of it, by ear);
- the analogue side: the output's filtering and its DC level (the system's `audio/resampler` centres it);
- the TI chip's own differences (a 15-bit shift register with taps 0 and 1, and tones of 0 as 1024), for the SG-1000 and ColecoVision.

## References

- SMS Power!, "SN76489": <https://www.smspower.org/Development/SN76489>
- MesenCE's `Core/SMS/SmsPsg.cpp` (Sour, GPL-3.0), read for facts: <https://github.com/SourMesen/Mesen2>
