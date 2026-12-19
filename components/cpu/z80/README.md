# Z80

The Zilog Z80 (NMOS), the Master System's and the Game Gear's CPU, exact to the T-state. In each T-state it drives the bus pins as the chip does then, so memory-mapped and port-mapped hardware sees each access when it would on the real chip. It runs every opcode, with the CB, ED, DD and FD prefixes and DD CB and FD CB. It also has the undocumented behaviour programs can see:
- the flags' X and Y bits;
- MEMPTR (WZ) and its effect on `BIT n,(HL)`;
- Q's effect on SCF and CCF;
- the block instructions' flags;
- SLL, `OUT (C),0` and `IN F,(C)`;
- DD CB's copy into a register.

It also handles interrupt modes 0, 1 and 2, NMI, HALT, EI's delay, the R register, WAIT, and `LD A,I`'s P/V quirk.

Module `cpu_z80`.

## Timing

- **Clock enable:** the CPU advances one T-state on each clock with `ce` high. The Master System's Z80 runs at 3.58 MHz.
- **Bus:** `addr`, `dout` and the strobes come from registers and stay steady through each T-state. The strobes are high for one T-state each: `rd` and `wr` with `mreq` or `iorq`. These are SingleStepTests' simplified timings; the chip holds MREQ and RD for about two. A read needs its data on `din` by the edge that ends its strobe T-state. A write takes effect at that edge, with `dout` valid through the whole cycle.

  | Cycle | T1 | T2 | T3 | T4 | T5, T6 |
  | --- | --- | --- | --- | --- | --- |
  | Opcode fetch (M1) | PC, `m1` | `m1 mreq rd` | I:R, `rfsh mreq` | `rfsh` | |
  | Memory read | address | `mreq rd` | | | |
  | Memory write | address, data | `mreq wr` | | | |
  | I/O read | port | | `iorq rd` | | |
  | I/O write | port, data | | `iorq wr` | | |
  | Interrupt acknowledge | PC, `m1` | `m1` | `m1` | `m1 iorq` (the vector on `din`) | I:R, `rfsh mreq`; `rfsh` |

- **Internal T-states:** some M-cycles add T-states after their bus cycle, and some have no bus cycle at all, as each instruction does on the chip (`INC BC` 6 T-states, `EX (SP),HL` 19, `LDIR` 21 while it repeats). `addr` holds its last value through them: the last bus cycle's address, or I:R after a fetch.
- **WAIT:** `wait_req` high in a strobe T-state repeats it. A read takes `din` in the last repeat, and a write takes effect at its end. The Master System adds no waits; the port is there for systems that do.
- **R:** each opcode fetch puts I:R on the bus in T3. R's low 7 bits then count up, and bit 7 keeps what `LD R,A` wrote. A prefix's fetch counts too, so `DD 21 nn nn` adds 2 and `DD CB d op` adds 2.
- **Interrupts:** `irq` is the /INT line (high means asserted), sampled in an instruction's last T-state. With IFF1 set, the next M-cycle is an interrupt acknowledge instead of a fetch, and IFF1 and IFF2 clear. Interrupts are held off after EI until the next instruction has ended, and a prefix's fetch isn't an instruction's end.
  - IM 1 calls $0038 (13 T-states).
  - IM 2 pushes PC, then reads the vector at I:`din` (19).
  - IM 0 runs the byte read in the acknowledge as the opcode, without advancing PC. The Master System's bus gives $FF, so this is RST $38 (13).
  - An acknowledge straight after `LD A,I` or `LD A,R` clears P/V (the NMOS chip's quirk).
- **NMI:** `nmi` is the /NMI line, taken on its rising edge and ahead of any interrupt, even right after EI. The CPU fetches at PC and drops the opcode, then pushes PC and jumps to $0066, with IFF1 cleared and IFF2 kept (11 T-states). RETN, and RETI too, copy IFF2 back to IFF1.
- **HALT:** HALT fetches the next opcode, then keeps fetching it at that address, dropping it each time, with `halt` high and R counting, until an interrupt or NMI ends the halt. The pushed PC is the address after the HALT.

## Ports

| Port | Dir | Width | Meaning |
| --- | --- | --- | --- |
| `clk`, `rst` | in | 1 | Clock; synchronous reset. Afterwards PC, I, R, IFF1, IFF2 and IM are 0, SP is `rst_sp`, every other register is $FFFF, and the first fetch is from $0000 |
| `rst_sp` | in | 16 | The SP a reset sets: $FFFF as the chip resets, or what a system's start leaves (the Game Gear's $DFF0, `systems/master-system`) |
| `ce` | in | 1 | One T-state per clock with `ce` high |
| `addr` | out | 16 | The address bus |
| `dout`, `din` | out, in | 8 | Data written; data read (and an acknowledge's vector) |
| `m1`, `mreq`, `iorq`, `rd`, `wr`, `rfsh` | out | 1 | The chip's control lines, active high (timing above) |
| `halt` | out | 1 | Halted |
| `wait_req` | in | 1 | /WAIT asserted: repeats a strobe T-state |
| `irq` | in | 1 | /INT asserted (a level) |
| `nmi` | in | 1 | /NMI asserted (taken on its rising edge) |
| `dbg_pc` | out | 16 | PC: at a boundary, the next opcode's address |
| `dbg_boundary` | out | 1 | This T-state starts an instruction: a fetch with no prefix pending, or an acknowledge |
| `st_addr`, `st_rdata`, `st_we`, `st_wdata` | | 4, 32, 1, 32 | Save-state port (below) |

The chip's BUSREQ and BUSACK aren't here: neither the Master System nor the Game Gear uses them.

## Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `SAVE_STATE` | 1 | 0 leaves out the save-state port's logic: writes do nothing and reads give 0. For a board short of logic |

## Save state

The port follows [docs/conventions.md](../../../docs/conventions.md): ten words, readable and writable while `ce` is low, mid-instruction included.

| Word | Holds (bits 31-0) |
| --- | --- |
| 0 | A, F, B, C |
| 1 | D, E, H, L |
| 2 | A', F', B', C' |
| 3 | D', E', H', L' |
| 4 | IX, IY |
| 5 | SP, PC |
| 6 | WZ, I, R |
| 7 | The address on the bus, the opcode, the last byte read |
| 8 | An operand's low byte, the data on the bus, Q, then IM (2 bits), IFF1, IFF2, P (the last instruction was `LD A,I` or `LD A,R`), EI (the last instruction was EI), halted, F written in this instruction |
| 9 | In bits 23-0: the M-cycle's type (3 bits), its T-state and its last (4 each), the step in the instruction (4), the CB or ED prefix (2), DD or FD (2), DD CB, an NMI's or interrupt's acknowledge under way (2), NMI pending, /NMI's last level |

Between instructions, word 9 is `3 << 13` (a fetch, T-state 0 of 0-3), and word 7 holds PC in its top half. The test benches start each case from that state.

<!-- size and speed: tools/timing/report.py --readmes writes this section -->
## Size and speed

Each top module placed alone by `tools/timing/report.py` (see `docs/timing.md` for how to read it): its fastest clock and its logic, in LUT4s and ALUs on the Gowin parts, LUT6s on the XC7Z020, and 18 Kbit block RAMs.

| Module | Tang Nano 20K (GW2A-18C) | Tang Console 138K (GW5AST-138C) | PYNQ-Z2 (XC7Z020) |
| --- | --- | --- | --- |
| `cpu_z80` | 67 MHz, 6012 LUTs | 75 MHz, 5975 LUTs | 51 MHz, 4354 LUTs |

<!-- end of size and speed -->

## Status

Sim tests:
- **SingleStepTests:** all 1,604,000 of [SingleStepTests' Z80 cases](https://github.com/SingleStepTests/z80) pass: 1,000 for each opcode, with every prefix and DD CB and FD CB. Each case checks the registers after one instruction, with WZ, Q, P, IFF1, IFF2, IM and R among them, plus memory and port writes. It also checks the bus in every T-state: the address, the strobes, and a write's data. Each case's registers go in through the save-state port. All 1,604 files run in about 10 seconds on 8 threads.
- **Unit tests:**
  - reset;
  - IM 1's, IM 2's and IM 0's acknowledges, with their T-states, vectors and pushed PC;
  - EI's delay and DI;
  - a prefix holding an interrupt off;
  - /INT sampled in the last T-state;
  - NMI's edge, its 11 T-states, and RETN;
  - NMI ahead of an interrupt;
  - HALT's repeated fetches and R, and its end by an interrupt or NMI;
  - `LD A,I`'s P/V quirk;
  - WAIT in a fetch and in a read.
- **Save state:** in each of 300 runs, random memory, registers and /INT and /NMI lines are saved at a random T-state and restored into another CPU. The 400 T-states after that must match. Leaving out word 7, 8 or 9 fails it.

Still to come:
- **The Game Gear's CMOS-like behaviour (S7):** `OUT (C),0` writes $FF on CMOS Z80s. The Game Gear's Z80 is inside its custom chip, so what it gives is to be settled there.
- **Contended or slow memory:** a system that adds waits drives `wait_req`; none does yet.

## References

- Zilog, *Z80 CPU User Manual* (UM0080): the instructions, their M-cycles and T-states, the bus cycles, interrupts, NMI and HALT.
- Sean Young, *The Undocumented Z80 Documented*: the undocumented opcodes and flags, the block instructions' flags, the R register, and the interrupt modes in detail.
- boo_boo and Vladimir Kladov, *MEMPTR, esoteric register of the Zilog Z80 CPU*: WZ after each instruction.
- [SingleStepTests/z80](https://github.com/SingleStepTests/z80): per-instruction tests with the bus in every T-state, made from ares's Z80 with fixes. Q, P and the repeating block instructions' flags follow them.
- [Gearsystem](https://github.com/drhelius/Gearsystem): its Z80's flags for the repeating block I/O instructions and for SCF and CCF, read for facts.
