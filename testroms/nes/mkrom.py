#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Lays out a banks test ROM (testroms/nes's README): mkrom.py MAPPER CODE.bin OUT.nes.

Each 8 KB of PRG starts with its number, holds the hex digits at $1B00 and ends with the code
(CODE.bin, 1 KB, assembled for $FC00); each 1 KB of CHR (CHR ROM) holds the hex digits as tiles
0-15 and its number in every byte of tile 16.
"""
import sys

# The mappers' sizes: PRG and CHR ROM in KB (0: 8 KB of CHR RAM), and vertical mirroring.
LAYOUT = {71: (128, 0, False), 232: (256, 0, False), 79: (64, 64, True), 148: (64, 64, True),
          206: (128, 64, True)}

GLYPHS = [
    "01110 10001 10011 10101 11001 10001 01110",  # 0
    "00100 01100 00100 00100 00100 00100 01110",
    "01110 10001 00001 00110 01000 10000 11111",
    "11110 00001 00001 01110 00001 00001 11110",
    "00010 00110 01010 10010 11111 00010 00010",
    "11111 10000 11110 00001 00001 10001 01110",
    "00110 01000 10000 11110 10001 10001 01110",
    "11111 00001 00010 00100 01000 01000 01000",
    "01110 10001 10001 01110 10001 10001 01110",
    "01110 10001 10001 01111 00001 00010 01100",
    "01110 10001 10001 11111 10001 10001 10001",  # A
    "11110 10001 10001 11110 10001 10001 11110",
    "01110 10001 10000 10000 10000 10001 01110",
    "11110 10001 10001 10001 10001 10001 11110",
    "11111 10000 10000 11110 10000 10000 11111",
    "11111 10000 10000 11110 10000 10000 10000",  # F
]


def font():
    out = bytearray()
    for g in GLYPHS:
        rows = [int(r, 2) << 2 for r in g.split()] + [0]
        out += bytes(rows) + bytes(8)  # plane 0 (colour 1), plane 1 clear
    return out


def main():
    mapper, code_path, out_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    prg_kb, chr_kb, vertical = LAYOUT[mapper]
    code = open(code_path, "rb").read()
    assert len(code) == 0x400, len(code)
    digits = font()
    prg = bytearray()
    for n in range(prg_kb // 8):
        chunk = bytearray(b"\xFF" * 0x2000)
        chunk[0] = n
        chunk[0x1B00:0x1B00 + len(digits)] = digits
        chunk[0x1C00:] = code
        prg += chunk
    chr_rom = bytearray()
    for n in range(chr_kb):
        chunk = bytearray(0x400)
        chunk[:len(digits)] = digits
        chunk[0x100:0x110] = bytes([n]) * 16
        chr_rom += chunk
    hdr = bytes([0x4E, 0x45, 0x53, 0x1A, prg_kb // 16, chr_kb // 8,
                 (mapper & 0x0F) << 4 | (1 if vertical else 0), mapper & 0xF0]) + bytes(8)
    open(out_path, "wb").write(hdr + prg + chr_rom)


if __name__ == "__main__":
    main()
