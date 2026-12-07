#!/usr/bin/env python3
"""Convert a video clip into a .vid for the F256K2 MMU-window video player.

    python3 tools/convert.py CLIP --hires      -> CLIP.vid, 320x176 at 12 fps
    python3 tools/convert.py CLIP --lores      -> CLIP.vid, 320x132 at 15 fps
    python3 tools/convert.py CLIP --hires --out NAME.vid --seconds 30 --preview see.mp4
    python3 tools/convert.py CLIP --lores --start 600 --seconds 60   (a minute from 10:00)

One .vid holds at most ~101 minutes at --hires or ~106 at --lores: FAT32's
4 GB file. A longer clip is split into equal parts, NAME_1.vid, NAME_2.vid,
..., each its own file in the player's list.

Two presets, both measured on hardware on the 25 MHz SD core (2026-12-06):

  preset    picture   fps  sectors a frame  frame load       on screen
  --hires   320x176    12  115              4.37 of 5 ticks  every row its own
  --lores   320x132    15   88              3.56 of 4 ticks  3 rows shown as 4

Both play on video.pgz (this repo's player) and need the 25 MHz SD core.
They fill the same 640x352 box on the 640x480 screen, letterboxed.

Each frame gets its own 255-colour palette (index 0 is the black letterbox).
Audio is constant-bitrate MP3, 128 kbps by default, cut along the same
timeline as the pictures so the two never drift.

THE FILE (F256BMV1). Sector 0 is the header:
  +0  "F256BMV1"      +8  fps (display)     +9  width / 2 (160)
  +10 rows (176/132)  +11 bitmap top row 32 +12 frames (u32)
  +16 sectors a frame +17 kbps (u16)        +19 sample rate (u32)
  +23 audio bytes (u32)                     +27 ticks a frame (60 / fps)
then one block a frame:
  sectors 0-2   u16 slice length, then that many MP3 bytes
  sectors 3-4   palette: 256 x B,G,R,0 (entry 0 unused)
  sectors 5-    the pixels, 320 a row, rows back to back; --lores pads its
                42,240 bytes with zeros to 83 whole sectors

Needs Python 3 with numpy and Pillow (pip install numpy pillow) and ffmpeg
(with libmp3lame) on the PATH. Copy the .vid to the ROOT of the SD card.
"""

import argparse
import multiprocessing as mp
import os
import shutil
import struct
import subprocess
import sys
import tempfile

try:
    import numpy as np
    from PIL import Image
except ImportError:
    sys.exit("needs numpy and Pillow: pip install numpy pillow")

# The 640x352 box on the 640x480 screen; the bitmap is 320x240 doubled.
W, H = 640, 352
SCREEN_H = 480
BOX_TOP = 64                                    # screen row of the box

SECTOR = 512
BM_W, BM_TOP = 320, 32                          # bitmap row of the picture
BM_SEC_AUDIO, BM_SEC_PAL, BM_SEC_PIX = 0, 3, 5
AUDIO_MAX = BM_SEC_PAL * SECTOR - 2             # 1,534 bytes a frame
SHOWN_ROWS = 176                                # rows on screen, both presets
assert BM_TOP * 2 == BOX_TOP

PRESETS = {
    # name: (rows, fps, measured frame load, its budget in ticks)
    "hires": (176, 12, 4.36, 5),
    "lores": (132, 15, 3.55, 4),
}
MP3_KBPS = (32, 40, 48, 56, 64, 80, 96, 112, 128)

# The player's frame count, tick total and audio total are all 32 bits; past
# these, FAT32's 4 GB file limit always binds first.
U32 = (1 << 32) - 1


def frame_sectors(rows):
    return BM_SEC_PIX + -(-BM_W * rows // SECTOR)


def fitting_kbps(fps):
    """The highest standard rate whose slice, plus its length, fits a frame."""
    return max(k for k in MP3_KBPS if k * 1000 / 8 / fps + 1 <= AUDIO_MAX)


def need(tool):
    if shutil.which(tool) is None:
        sys.exit(f"needs {tool} on the PATH")


# ---- one frame -----------------------------------------------------------

def bitmap_frame(item):
    """(rgb (rows,320,3), want_preview) -> (palette 1,024 bytes, pixel bytes,
    preview (352,640,3) or None). 255 colours as indices 1-255; 0 is
    transparent and left to the bars. The preview shows what the player
    does: display row d shows stored row d * rows // 176."""
    rgb, want_preview = item
    q = Image.fromarray(np.asarray(rgb)).quantize(
        colors=255, method=Image.Quantize.MEDIANCUT, kmeans=2,
        dither=Image.Dither.NONE)
    idx = np.asarray(q).astype(np.uint16)
    pal = np.array(q.getpalette()[: 3 * 255], np.uint8).reshape(-1, 3)
    pal = np.vstack([pal, np.zeros((255 - len(pal), 3), np.uint8)])
    clut = np.zeros((256, 4), np.uint8)
    clut[1:, 0], clut[1:, 1], clut[1:, 2] = pal[:, 2], pal[:, 1], pal[:, 0]
    pixels = (idx + 1).astype(np.uint8)
    preview = None
    if want_preview:
        h, w = pixels.shape
        rgbpal = np.vstack([np.zeros((1, 3), np.uint8), pal])
        shown = pixels[np.arange(SHOWN_ROWS) * h // SHOWN_ROWS]
        preview = rgbpal[shown].repeat(H // SHOWN_ROWS, 0).repeat(W // w, 1)
    return clut.tobytes(), pixels.tobytes(), preview


# ---- the whole clip ------------------------------------------------------

def fit_filter(path):
    """Crop to fill the box if the clip is within 3% of its aspect, else
    letterbox: a sliver of black bar is worse than losing a few pixels."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                          "-show_entries", "stream=width,height", "-of", "csv=p=0",
                          path], capture_output=True, text=True, check=True).stdout
    cw, ch = (int(v) for v in out.strip().split(",")[:2])
    if abs((cw / ch) / (W / H) - 1) < 0.03:
        return (f"scale={W}:{H}:force_original_aspect_ratio=increase:flags=lanczos,"
                f"crop={W}:{H}")
    return (f"scale={W}:{H}:force_original_aspect_ratio=decrease:flags=lanczos,"
            f"pad={W}:{H}:(ow-iw)/2:(oh-ih)/2")


def read_frames(path, fps, start, seconds, rows, spill):
    """Every frame as (n, rows, 320, 3) RGB, memory-mapped from a temporary
    file in `spill` (next to the output) rather than held in RAM: a whole
    film is several GB. The file is unlinked at once; the mapping keeps it
    until the process ends."""
    cmd = ["ffmpeg", "-loglevel", "error", "-ss", str(start), "-i", path]
    if seconds:
        cmd += ["-t", str(seconds)]
    # Fit to the 640x352 box, THEN squeeze to the stored size, so a picture
    # stretched unevenly on screen keeps its aspect.
    cmd += ["-vf", f"fps={fps},{fit_filter(path)},scale={BM_W}:{rows}:flags=area",
            "-f", "rawvideo", "-pix_fmt", "rgb24"]
    size = BM_W * rows * 3
    fd, tmp = tempfile.mkstemp(suffix=".rgb", dir=spill)
    os.close(fd)
    try:
        subprocess.run(cmd + ["-y", tmp], check=True)
        n = os.path.getsize(tmp) // size
        if n == 0:
            return np.zeros((0, rows, BM_W, 3), np.uint8)
        return np.memmap(tmp, np.uint8, "r", shape=(n, rows, BM_W, 3))
    finally:
        os.unlink(tmp)


def has_audio(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a",
                          "-show_entries", "stream=index", "-of", "csv=p=0", path],
                         capture_output=True, text=True).stdout
    return bool(out.strip())


def encode_audio(path, start, seconds, kbps, tmp):
    """Constant-bitrate MP3 with no tags, so every byte is audio frames."""
    out = os.path.join(tmp, "audio.mp3")
    cmd = ["ffmpeg", "-loglevel", "error", "-y", "-ss", str(start), "-i", path]
    if seconds:
        cmd += ["-t", str(seconds)]
    cmd += ["-vn", "-ac", "2", "-ar", "48000", "-codec:a", "libmp3lame",
            "-b:a", f"{kbps}k", "-write_xing", "0", "-id3v2_version", "0",
            "-write_id3v1", "0", out]
    subprocess.run(cmd, check=True)
    return open(out, "rb").read()


class Preview:
    """An MP4 of what the F256 shows: each (352,640,3) picture letterboxed
    into the 640x480 screen, written as it comes (a film's pictures would be
    ~50 GB held at once). The sound is muxed in at close()."""

    def __init__(self, dest, fps):
        self.dest, self.fps = dest, fps
        self.silent = dest + ".video.mp4"
        self.enc = subprocess.Popen(
            ["ffmpeg", "-loglevel", "error", "-y",
             "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{SCREEN_H}",
             "-r", str(fps), "-i", "-",
             "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "16", self.silent],
            stdin=subprocess.PIPE)
        self.screen = np.zeros((SCREEN_H, W, 3), np.uint8)

    def add(self, picture):
        self.screen[BOX_TOP:BOX_TOP + H] = picture
        self.enc.stdin.write(self.screen.tobytes())

    def close(self, mp3):
        self.enc.stdin.close()
        self.enc.wait()
        if mp3:
            subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", self.silent,
                            "-i", mp3, "-c:v", "copy", "-c:a", "aac", "-shortest",
                            self.dest], check=True)
            os.unlink(self.silent)
        else:
            os.replace(self.silent, self.dest)
        print(f"preview {self.dest}")


def clip_seconds(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                          "format=duration", "-of", "csv=p=0", path],
                         capture_output=True, text=True).stdout.strip()
    try:
        return float(out)
    except ValueError:
        return None


def longest_seconds(rows, fps, kbps):
    """The longest clip one .vid can hold: FAT32's 4 GB file, or a 32-bit
    count in the player (never the limit in practice)."""
    return min(U32 / 60, U32 / (max(kbps, 1) * 125), U32 / fps,
               (U32 - SECTOR) / (frame_sectors(rows) * SECTOR * fps))


def default_name(path):
    """The clip's name, cut to what the player shows: ASCII letters, digits,
    '-' and '_', at most 40 characters ("Charade (1963) Cary..." -> Charade_1963_...)."""
    stem = os.path.splitext(os.path.basename(path))[0]
    keep = "".join(c if c.isascii() and (c.isalnum() or c in "-_") else "_"
                   for c in stem)
    keep = "_".join(w for w in keep.split("_") if w)[:40].rstrip("_")
    return (keep or "video") + ".vid"


def check_disk(out, seconds, parts, rows, fps):
    """Every part's .vid goes beside the output, and so do one part's decoded
    frames at a time (a temporary file): refuse before decoding if they will
    not fit."""
    where = os.path.dirname(os.path.abspath(out))
    n = seconds * fps
    need = n * frame_sectors(rows) * SECTOR + n / parts * BM_W * rows * 3
    have = shutil.disk_usage(where).free
    if need > have * 0.9:
        sys.exit(f"{seconds / 60:.1f} minutes needs about {need / 2**30:.1f} GB "
                 f"free in {where} (decoded frames, then the .vid); "
                 f"{have / 2**30:.1f} GB is free.")


def convert(args, rows, fps, out, start, seconds, preview):
    """One .vid from `seconds` of the clip from `start` (0: to the end).
    Each block is written as its frame is converted, so RAM use does not
    grow with the clip's length."""
    spill = os.path.dirname(os.path.abspath(out))
    frames = read_frames(args.input, fps, start, seconds, rows, spill)
    n = len(frames)
    if n == 0:
        sys.exit("ffmpeg gave no frames")
    sectors = frame_sectors(rows)
    print(f"{out}: {n} frames, 320x{rows} at {fps} fps (--{args.preset})")

    with tempfile.TemporaryDirectory() as tmp:
        kbps = args.kbps
        if has_audio(args.input):
            audio = encode_audio(args.input, start, seconds, kbps, tmp)
        else:
            print("no audio track: the video will play silently")
            audio = b""
            kbps = 0
        biggest = max(len(audio) * (i + 1) // n - len(audio) * i // n
                      for i in range(n))
        if biggest > AUDIO_MAX:
            sys.exit(f"{biggest} audio bytes in a frame exceeds {AUDIO_MAX}: "
                     f"lower --kbps")
        if (1 + n * sectors) * SECTOR > U32:
            sys.exit("past FAT32's 4 GB file limit: convert a shorter part "
                     "with --seconds")

        header = bytearray(SECTOR)
        header[0:8] = b"F256BMV1"
        header[8] = fps
        header[9], header[10], header[11] = BM_W // 2, rows, BM_TOP
        struct.pack_into("<I", header, 12, n)
        header[16] = sectors
        struct.pack_into("<H", header, 17, kbps)
        struct.pack_into("<I", header, 19, 48000)
        struct.pack_into("<I", header, 23, len(audio))
        header[27] = 60 // fps

        look = Preview(preview, fps) if preview else None
        with open(out, "wb") as f, mp.Pool() as pool:
            f.write(header)
            work = pool.imap(bitmap_frame, ((fr, bool(look)) for fr in frames),
                             chunksize=8)
            for i, (clut, pixels, picture) in enumerate(work):
                block = bytearray(sectors * SECTOR)
                # One slice per write: block[o:][:n] = x assigns into a COPY
                # and silently drops the data.
                o = BM_SEC_PAL * SECTOR
                block[o:o + len(clut)] = clut
                o = BM_SEC_PIX * SECTOR
                block[o:o + len(pixels)] = pixels
                # Audio bytes are spread by the timeline, not rounded per
                # frame, so the two never drift apart.
                chunk = audio[len(audio) * i // n:len(audio) * (i + 1) // n]
                o = BM_SEC_AUDIO * SECTOR
                struct.pack_into("<H", block, o, len(chunk))
                block[o + 2:o + 2 + len(chunk)] = chunk
                f.write(block)
                if look:
                    look.add(picture)
                if (i + 1) % 500 == 0 or i + 1 == n:
                    print(f"  converted {i + 1}/{n}", flush=True)

        size = os.path.getsize(out)
        print(f"wrote {out}: {size:,} bytes, {n / fps:.1f} s, "
              f"{sectors * SECTOR * fps:,} bytes/s to stream")
        if audio:
            print(f"audio {kbps} kbps, {len(audio):,} bytes, "
                  f"at most {biggest} a frame")
        if look:
            look.close(os.path.join(tmp, "audio.mp3") if audio else None)

    checker = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check_vid.py")
    if os.path.isfile(checker):
        print("checking the file as the player will read it:", flush=True)
        if subprocess.run([sys.executable, checker, out]).returncode:
            sys.exit("the check FAILED -- please report this, with the clip")
    return size


def main():
    ap = argparse.ArgumentParser(
        description="Convert a video into a .vid for the F256K2 MMU-window "
                    "player (25 MHz SD core).",
        epilog="--hires: 320x176 at 12 fps (4.36 of 5 ticks a frame, measured). "
               "--lores: 320x132 at 15 fps, three rows shown as four (3.55 of 4). "
               "One .vid holds at most ~101 minutes (--hires) or ~106 (--lores): "
               "FAT32's 4 GB file. A longer clip is split into equal parts, "
               "NAME_1.vid, NAME_2.vid, ... Copy the .vid files to the ROOT of "
               "the SD card and run video.pgz.")
    ap.add_argument("input", help="any video ffmpeg can read")
    p = ap.add_mutually_exclusive_group(required=True)
    p.add_argument("--hires", dest="preset", action="store_const", const="hires",
                   help="320x176 at 12 fps")
    p.add_argument("--lores", dest="preset", action="store_const", const="lores",
                   help="320x132 at 15 fps")
    ap.add_argument("--out", metavar="NAME.vid",
                    help="output file (default: the clip's name, cut to ASCII)")
    ap.add_argument("--start", type=float, default=0, metavar="S",
                    help="start S seconds into the clip")
    ap.add_argument("--seconds", type=float, default=0, metavar="N",
                    help="convert only N seconds")
    ap.add_argument("--preview", metavar="LOOK.mp4",
                    help="also write an MP4 of what the F256 will show")
    ap.add_argument("--kbps", type=int, choices=MP3_KBPS, metavar="KBPS",
                    help="MP3 bitrate (default 128)")
    args = ap.parse_args()

    need("ffmpeg")
    need("ffprobe")
    if not os.path.isfile(args.input):
        sys.exit(f"no such file: {args.input}")
    if args.start < 0 or args.seconds < 0:
        sys.exit("--start and --seconds must not be negative")
    rows, fps, load, budget = PRESETS[args.preset]
    if args.kbps is None:
        args.kbps = fitting_kbps(fps)
    if not args.out:
        args.out = default_name(args.input)
    name = os.path.basename(args.out)
    if not name.lower().endswith(".vid"):
        sys.exit(f"{name}: the player only lists files ending in .vid")
    if len(name) > 48 or not name.isascii() or name.startswith("."):
        print(f"warning: {name!r} -- the player shows ASCII names up to 52 "
              f"characters (parts add _N), and skips names starting with '.'; "
              f"rename it with --out if it does not show up", file=sys.stderr)

    total = clip_seconds(args.input)
    if total is not None:
        if args.start >= total:
            sys.exit(f"--start {args.start:g} is past the clip's end ({total:.1f} s)")
        total -= args.start
        if args.seconds:
            total = min(total, args.seconds)
    elif args.seconds:
        total = args.seconds
    longest = longest_seconds(rows, fps, args.kbps)
    parts = 1 if total is None else int(-(-total // longest))
    if parts == 1:
        jobs = [(args.out, args.start, args.seconds, args.preview)]
    else:
        # Equal parts, cut on whole frames so each part's frame count and
        # audio come from the same span.
        step = -(-round(total * fps) // parts) / fps
        base = os.path.splitext(args.out)[0]
        look = os.path.splitext(args.preview)[0] if args.preview else None
        jobs = [(f"{base}_{k + 1}.vid", args.start + k * step,
                 step if k < parts - 1 else total - k * step,
                 f"{look}_{k + 1}.mp4" if look else None) for k in range(parts)]
        print(f"{total / 60:.1f} minutes is more than one .vid holds at "
              f"--{args.preset} ({longest / 60:.1f}: FAT32's 4 GB file), so it "
              f"is split into {parts} parts of {step / 60:.1f} minutes: "
              + ", ".join(os.path.basename(j[0]) for j in jobs))
    if total:
        check_disk(args.out, total, parts, rows, fps)
    sizes = [convert(args, rows, fps, *job) for job in jobs]

    files = "\n".join(f"  {os.path.basename(j[0])}  ({s / 1e6:.1f} MB)"
                      for j, s in zip(jobs, sizes))
    print(f"""
Done:
{files}
Measured on hardware at this preset: {load} of {budget} ticks a frame.

Copy {'it' if parts == 1 else 'them'} to the ROOT of the F256's SD card from a PC, then run
video.pgz on the F256 (25 MHz SD core) and pick from the list. A freshly
formatted or roomy card keeps each file in one piece, which the player needs
to keep up (it says "ONE MULTI-BLOCK READ" before playing).""")


if __name__ == "__main__":
    main()
