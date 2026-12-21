#!/usr/bin/env python3
"""Writes the loose app-icon PNGs (no Xcode asset catalog needed).

Usage: python3 make_icon.py <folder inside the .app>
Creates AppIcon60x60@2x.png (120 px) and AppIcon60x60@3x.png (180 px).
Pure standard library, so it runs on a stock GitHub macOS runner.
"""
import math
import os
import struct
import sys
import zlib


def chunk(tag, data):
    body = tag + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


def write_png(path, size):
    rows = bytearray()
    c = (size - 1) / 2.0
    for y in range(size):
        rows.append(0)  # PNG filter type: none
        t = y / (size - 1)
        for x in range(size):
            d = math.hypot((x - c) / size, (y - c) / size)
            # dark navy background with a slight vertical gradient
            r = 14 + 10 * t
            g = 16 + 8 * t
            b = 28 + 22 * t
            # magenta glow ring
            ring = max(0.0, 1.0 - abs(d - 0.27) / 0.13) ** 2
            r += (255 - r) * ring
            g += (40 - g) * ring
            b += (125 - b) * ring
            # soft white core
            core = max(0.0, 1.0 - d / 0.13) ** 2
            r += (255 - r) * core * 0.9
            g += (255 - g) * core * 0.9
            b += (255 - b) * core * 0.9
            rows += bytes((min(255, int(r)), min(255, int(g)), min(255, int(b))))
    ihdr = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)  # 8-bit RGB, no alpha
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(data)


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out, exist_ok=True)
    write_png(os.path.join(out, "AppIcon60x60@2x.png"), 120)
    write_png(os.path.join(out, "AppIcon60x60@3x.png"), 180)
    print("icons written to", out)
