#!/usr/bin/env python3
"""Check a .vid file the way the player will read it -- independently of
convert.py, which is the point: a preview can look perfect while the file
holds nothing but audio.

    tools/check_vid.py FILE.vid [--preview PREVIEW.mp4] [--frames 0,400,900]
                 [--png DIR] [--mp3 OUT.mp3]

Accepts the two formats the player plays, both F256BMV1 at bitmap row 32:
  320x176 (--hires), 115 sectors a frame
  320x132 (--lores),  88 sectors a frame; display row d shows stored row
                      d * 3 // 4, the rows past 42,240 bytes are zero
It fails on:
  - a header the player would refuse, or a size that does not match it
  - pixel index 0 inside the picture (0 is transparent)
  - non-zero padding after the pixels
  - an audio slice longer than its 1,534-byte slot, or an audio total that
    differs from the header
An all-black palette is only a note: it is what a black picture gets.

It renders the chosen frames as VICKY shows them. With --preview it also
reports each one's PSNR against the MP4 convert.py wrote, which should be
high (it is only re-encoded by x264).
"""

import argparse
import mmap
import os
import struct
import subprocess
import sys

import numpy as np
from PIL import Image

SECTOR = 512
BM_PAL, BM_PIX = 3 * SECTOR, 5 * SECTOR
AUDIO_ROOM = BM_PAL - 2
FORMATS = {176: 115, 132: 88}           # rows: sectors a frame


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("vid")
    ap.add_argument("--preview")
    ap.add_argument("--frames", default="0")
    ap.add_argument("--png", help="write the rendered frames here")
    ap.add_argument("--mp3", help="write the reassembled audio here")
    args = ap.parse_args()

    # Mapped, not read: a whole film is up to 4 GB.
    with open(args.vid, "rb") as f:
        d = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    h = d[:SECTOR]
    if h[:8] != b"F256BMV1":
        sys.exit("not an F256BMV1 file")
    fps, cols, rows, top = h[8], h[9] * 2, h[10], h[11]
    tpf = h[27] or 60 // fps
    n = struct.unpack_from("<I", h, 12)[0]
    fs = h[16]
    kbps = struct.unpack_from("<H", h, 17)[0]
    rate, abytes = struct.unpack_from("<II", h, 19)
    print(f"F256BMV1: {n} frames, {cols}x{rows} from bitmap row {top}, "
          f"{fs} sectors a frame, every {tpf} ticks ({60 / tpf:g} fps), "
          f"audio {kbps} kbps {rate} Hz {abytes:,} bytes")
    if cols != 320 or top != 32 or FORMATS.get(rows) != fs:
        sys.exit("FAIL: the player plays 320x176 (115 sectors) or 320x132 "
                 "(88 sectors), at bitmap row 32")
    if not n or not fps or 60 % tpf and not h[27]:
        sys.exit("FAIL: no frames, or a frame rate that does not divide 60")
    if len(d) != SECTOR + n * fs * SECTOR:
        sys.exit(f"FAIL: size {len(d):,} does not match the header")

    def frame(i):
        b = d[SECTOR + i * fs * SECTOR:SECTOR + (i + 1) * fs * SECTOR]
        px = np.frombuffer(b[BM_PIX:BM_PIX + cols * rows], np.uint8).reshape(rows, cols)
        return b, px, np.frombuffer(b[BM_PIX + cols * rows:], np.uint8)

    bad, black = [], []
    audio = bytearray()
    for i in range(n):
        b, px, pad = frame(i)
        if not any(b[BM_PAL + 4:BM_PIX]):
            black.append(i)
        if (px == 0).any():
            bad.append(f"frame {i}: {int((px == 0).sum())} pixels use "
                       f"index 0, which is transparent")
        if pad.any():
            bad.append(f"frame {i}: non-zero padding after the pixels")
        alen = struct.unpack_from("<H", b, 0)[0]
        if alen > AUDIO_ROOM:
            bad.append(f"frame {i}: audio slice {alen} overflows its slot")
        audio += b[2:2 + alen]
        if len(bad) > 10:
            break
    if len(audio) != abytes and len(bad) <= 10:
        bad.append(f"audio total {len(audio):,} != header {abytes:,}")
    if bad:
        print("FAIL")
        print("\n".join(bad[:10]))
        sys.exit(1)
    print(f"every block OK; audio reassembles to {len(audio):,} bytes")
    if black:
        print(f"note: {len(black)} frames have an all-black palette (a black "
              f"picture), frames {black[0]}-{black[-1]}")

    if args.mp3:
        open(args.mp3, "wb").write(audio)

    for i in (int(x) for x in args.frames.split(",")):
        b, px, _ = frame(i)
        pal = np.frombuffer(b[BM_PAL:BM_PIX], np.uint8).reshape(256, 4)[:, 2::-1]
        px = px[np.arange(176) * rows // 176]       # 132: rows 2,1,1 of 3
        pic = pal[px].repeat(2, 0).repeat(2, 1)
        img = np.zeros((480, 640, 3), np.uint8)
        img[top * 2:top * 2 + pic.shape[0]] = pic
        line = f"frame {i}: rendered"
        if args.png:
            os.makedirs(args.png, exist_ok=True)
            Image.fromarray(img).save(os.path.join(args.png, f"frame{i:04d}.png"))
        if args.preview:
            ref = subprocess.run(
                ["ffmpeg", "-loglevel", "error", "-i", args.preview, "-vf",
                 f"select=eq(n\\,{i})", "-frames:v", "1", "-f", "rawvideo",
                 "-pix_fmt", "rgb24", "-"], capture_output=True, check=True).stdout
            ref = np.frombuffer(ref, np.uint8).reshape(480, 640, 3).astype(float)
            mse = ((ref - img) ** 2).mean()
            line += f", PSNR vs preview {10 * np.log10(255 ** 2 / max(mse, 1e-9)):.1f} dB"
        print(line)


if __name__ == "__main__":
    main()
