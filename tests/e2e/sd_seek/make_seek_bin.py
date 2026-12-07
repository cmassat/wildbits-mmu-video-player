#!/usr/bin/env python3
"""Write seek.bin, the test file for tests/e2e/sd_seek.

    python3 make_seek_bin.py [OUT]      (default ./seek.bin)

65,536 sectors (32 MiB), the last one cut short at 412 bytes. Sector k holds
k in its first four bytes (little-endian), then byte i = (i + seed) & 255
for i = 4 .. 511, where seed = (3 * (k & 255) + ((k >> 8) & 255)) & 255.
Every byte is a function of where it is in the file, so the F256 can check a
sector it jumped to without the file.

Copy it to the ROOT of the SD card from a PC (a fresh or roomy card keeps it
in one piece, which the test needs).
"""
import sys

SECTORS = 65536
LAST = 412                         # bytes in the last sector


def sector(k):
    seed = (3 * (k & 255) + ((k >> 8) & 255)) & 255
    body = bytes((i + seed) & 255 for i in range(512))
    return k.to_bytes(4, "little") + body[4:]


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "seek.bin"
    with open(out, "wb") as f:
        for k in range(SECTORS):
            s = sector(k)
            f.write(s if k < SECTORS - 1 else s[:LAST])
    print(f"wrote {out}: {(SECTORS - 1) * 512 + LAST:,} bytes. Copy it to the "
          f"SD card's root.")


if __name__ == "__main__":
    main()
