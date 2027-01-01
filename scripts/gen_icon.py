#!/usr/bin/env python3
"""Generate simple clean PNG app icons without external dependencies."""
import math
import os
import struct
import sys
import zlib


def write_png(path: str, width: int, height: int, rgba_rows: list[bytes]) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = b"".join(b"\x00" + row for row in rgba_rows)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(png)


def make_icon(path: str, size: int) -> None:
    rows = []
    cx = size / 2.0
    cy = size / 2.0
    r_outer = size * 0.34
    r_inner = size * 0.24
    line_half = size * 0.048

    for y in range(size):
        row = bytearray()
        t = y / max(1, size - 1)
        bg_r = int(28 + 18 * t)
        bg_g = int(42 + 24 * t)
        bg_b = int(74 + 36 * t)

        for x in range(size):
            dx = x - cx
            dy = y - cy
            dist = math.hypot(dx, dy)

            # Shield/No-Update circle with diagonal slash
            in_ring = r_inner <= dist <= r_outer
            diag_dist = abs(dx - dy) / math.sqrt(2.0)
            in_slash = (dist <= r_outer) and (diag_dist <= line_half)

            if in_ring or in_slash:
                row.extend((255, 82, 82, 255))
            else:
                row.extend((bg_r, bg_g, bg_b, 255))
        rows.append(bytes(row))

    write_png(path, size, size, rows)


def main() -> None:
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out_dir, exist_ok=True)
    make_icon(os.path.join(out_dir, "AppIcon60x60@2x.png"), 120)
    make_icon(os.path.join(out_dir, "AppIcon60x60@3x.png"), 180)


if __name__ == "__main__":
    main()
