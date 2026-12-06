#!/usr/bin/env python3
"""Immuch360 (IMMUCH360-NOTE.md of media_kit_video, patch 22): writes a PNG beside each binary PPM of a folder.

The stitch pictures of the CI (linux/test/stitch_reference.cc on Mesa, macos/test/spatial/main.swift on Metal) are
written as PPM by both harnesses, which is what they compare; the PNG beside each is for a person to look at in the
artifacts. Pure Python (zlib), so that neither runner needs Pillow.

    ppm_to_png.py FOLDER
"""

import pathlib
import struct
import sys
import zlib


def read_ppm(path: pathlib.Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    fields = []
    index = 0
    while len(fields) < 4:
        while data[index:index + 1].isspace():
            index += 1
        start = index
        while not data[index:index + 1].isspace():
            index += 1
        fields.append(data[start:index].decode('ascii'))
    index += 1
    if fields[0] != 'P6' or fields[3] != '255':
        raise ValueError(f'{path.name}: not a binary PPM of 8 bits')
    width, height = int(fields[1]), int(fields[2])
    pixels = data[index:]
    if len(pixels) != width * height * 3:
        raise ValueError(f'{path.name}: {len(pixels)} bytes for {width} x {height}')
    return width, height, pixels


def png(width: int, height: int, rgb: bytes) -> bytes:
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body) & 0xFFFFFFFF)

    rows = b''.join(b'\x00' + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))
    header = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', zlib.compress(rows, 9)) + chunk(b'IEND', b'')


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    folder = pathlib.Path(sys.argv[1])
    count = 0
    for path in sorted(folder.glob('*.ppm')):
        width, height, rgb = read_ppm(path)
        path.with_suffix('.png').write_bytes(png(width, height, rgb))
        count += 1
    print(f'{count} PNG written in {folder}')
    return 0 if count else 1


if __name__ == '__main__':
    sys.exit(main())
