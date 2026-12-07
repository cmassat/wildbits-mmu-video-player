# F256K2 MMU-window video player

A video player for the Foenix **F256K2 / Jr2 (Core2x)** with the **25 MHz SD
core**. It lists the `.vid` files in the SD card's root and plays one, with
MP3 sound through the VS1053b. There are two formats, both measured clean on
hardware on 2026-12-06:

| Preset | Picture | fps | Sectors a frame | Frame load (measured) | On screen |
|---|---|---|---|---|---|
| `--hires` | 320x176 | 12 | 115 | **4.37 of 5 ticks** | every row its own |
| `--lores` | 320x132 | 15 | 88 | **3.56 of 4 ticks** | three rows shown as four |

Both fill the same 640x352 box on the 640x480 screen (VICKY doubles a
320x240 bitmap), letterboxed, with 255 colours a frame. Hardware results on
the Tigger clip: `--hires` 946/946 frames, `--lores` 1183/1183 frames, both
with **0 late frames, 0 audio underrun ticks**, and ELAPSED equal to
EXPECTED.

This player, as published, was run again on hardware on 2026-12-06:
`--hires` FRAME LOAD avg 4.36, max 4.36 of 5; `--lores` avg 3.55, max 3.56
of 4. Both had 0 late frames and 0 audio underrun ticks.

## Make a video

Run these from the repo root.

Needs Python 3 with numpy and Pillow (`pip install numpy pillow`) and ffmpeg
with libmp3lame.

```sh
python3 tools/convert.py CLIP.mp4 --hires           # -> CLIP.vid, 320x176 at 12 fps
python3 tools/convert.py CLIP.mp4 --lores           # -> CLIP.vid, 320x132 at 15 fps
python3 tools/convert.py CLIP.mp4 --hires --out MYCLIP.vid --seconds 30 --preview look.mp4
```

| Option | |
|---|---|
| `--hires` / `--lores` | the preset (one is required) |
| `--out NAME.vid` | output name: ASCII, up to 52 characters, ending `.vid` (default: the clip's name, cut to ASCII) |
| `--start S` | start S seconds into the clip |
| `--seconds N` | only N seconds |
| `--preview LOOK.mp4` | an MP4 of exactly what the F256 will show, with the sound |
| `--kbps KBPS` | MP3 bitrate; 128 by default (fits both presets) |

**Long clips are split.** One `.vid` holds at most about 101 minutes at
`--hires` or 106 at `--lores`: FAT32's 4 GB file. A longer clip, such as a
113-minute film, is split into equal parts, `NAME_1.vid`, `NAME_2.vid` and so
on. Each part is its own file in the player's list, starting on the exact frame
where the last one ended. Each frame is written as it is converted, so RAM use
stays flat; the decoded frames of one part at a time spill to a temporary
file beside the output (about 6 GB for an hour at `--hires`).

The converter checks each finished file with `check_vid.py`, which reads it the
way the player does, independently of the converter.

Copy the `.vid` to the **root** of the SD card from a PC. A freshly formatted
or roomy card keeps the file in one piece. The player needs that to keep
up, and it prints `SD: ONE MULTI-BLOCK READ (CMD18)` before playing. A
fragmented file still plays, but reads a command per sector and runs late.

## Build and run

Everything runs on the hardware; there is no emulator target.
[64tass](https://sourceforge.net/projects/tass64/) assembles the player and
[FoenixMgr](https://github.com/pweingar/FoenixMgr) uploads it over the
debug port:

```sh
cd build
./build.sh                       # video.pgz, with the file menu
./deploy.sh /dev/ttyUSB2         # upload into RAM and run it
./build.sh play NAME.vid         # NAME.pgz: skips the menu, plays NAME.vid
PGZ=NAME.pgz ./deploy.sh /dev/ttyUSB2
```

`deploy.sh` expects FoenixMgr at `../../FoenixMgr/FoenixMgr/fnxmgr.py`
relative to the repo's root; set `FNXMGR_PATH` to point elsewhere
(`tools/README.md`). Nothing
is installed: a power cycle returns the machine to its firmware. To run it
from the card instead, copy `video.pgz` to the card and launch it from the
firmware.

In the menu, **W/S** or the joystick moves and **Return** or fire plays.
**Return** or **Backspace** stops playback. When a clip ends, the player prints
a report, and any key goes back to the list:

```
PLAYBACK FINISHED
SD: ONE MULTI-BLOCK READ (CMD18) - THE FILE IS IN ONE PIECE
PLAYED 1183 OF 1183
LATE FRAMES 0
MIN SLACK 0 TICKS (60 HZ)
AUDIO UNDERRUN TICKS 0  RING OVERFLOWS 0
AUDIO COPIED ...  SENT ...
AUDIO QUOTA ...
FRAME LOAD AVG 3.56  MAX ...  OF 4 TICKS
ELAPSED 4728 TICKS (EXPECTED 4728)
```

**FRAME LOAD** is the measurement that matters. It is the CPU time per frame
against the frame's budget (5 ticks at 12 fps, 4 at 15), so compare the AVG.
LATE FRAMES and AUDIO UNDERRUN TICKS should both be 0.

## How it works

### The MMU window (`src/fat/sd_window.asm`)

The SPI controller hands over one byte per register read, so the loop that
stores each byte into the framebuffer sets the frame rate. The usual store,
`sta long,x`, costs 17.6 cycles a byte all told. This player maps the
framebuffer into bank 0 and stores with `sta dp,x` while the direct page
register points into the window: **14.6 cycles a byte**, 861,843 bytes a
second (measured, 1 MiB under CMD18).

Per sector, with interrupts off:

1. Clear `$0000` bit 3. On Core2x, bank 0 ignores the MMU slot table while
   that bit is set (measured, `tests/e2e/sd_window`).
2. Map slot 5 (`$A000-$BFFF`) to the framebuffer's 8 KB block.
3. Clear MOVE_IO, so the SD controller answers at `$00:DD00`. `$F0xxxx` I/O
   does not decode while bit 3 is clear.
4. Move D across the window, 256 bytes at a time, storing each byte with
   `sta dp,x`.
5. Put everything back: D, MOVE_IO, slot 5, bit 3.

The idea came from ahenry3068's `docs/K2-DP-WINDOW-READER.md`. What had to
change on Core2x, with the measurements, is in
`docs/K2-DP-WINDOW-RESULTS.md` (and `.pdf`).

### --hires: 320x176

Each 115-sector block holds 3 sectors of audio, then 2 of palette, then 110
of pixels. The pixels go straight into the hidden framebuffer through the
window (`fat.into = INTO_WINDOW`, `sd.read_block_win`).

### --lores: 320x132, three rows shown as four

Each 88-sector block holds 3 sectors of audio, then 2 of palette, then 83 of
pixels: 42,240 pixel bytes followed by 256 zero bytes. Display row *d* shows
stored row *d* × 3 / 4, so the first of every three stored rows is shown
twice.

1. `sd.read_block_rows` (`fat.into = INTO_ROWS`) stores 960 bytes (three
   rows), then skips 320 bytes, so every three stored rows land on display
   rows 4k+1, 4k+2 and 4k+3.
2. ONE 2D DMA copy (`dma_132_rows`: 320 wide, 44 lines, strides 1,280) then
   copies every row 4k+1 onto row 4k.
3. The Core2x DMA runs only in vertical blank, with the CPU halted, and a
   copy is correct only if it ends within one blank's slot (~18.5 KB from a
   frame edge). This one is 14,080 bytes. `vsync_irq` starts it at the frame
   edge, before the flip. `tests/e2e/dma_rows2d` proved it on hardware.
4. `ROWS132_DMA = 0` (`-D ROWS132_DMA=0`) uses the CPU instead:
   `fill_132_rows`, 44 MVNs, ~0.5 ticks. That version measured 4.06 of 4
   ticks at 15 fps, so it is late at 15 fps.

### Double buffering and pacing

There are two framebuffers, at `$040000` and `$060000`. Frame *i* loads into
buffer *i* & 1 while the other is on screen. It waits for frame *i*-1's flip
first.

VICKY reads the CLUT live, so each frame's palette streams into a staging
area. The SOF interrupt copies it into CLUT 0 in the same vertical blank
that points bitmap 0 at the new buffer.

Frame *i* is due at tick T0 + *i* × 60 / fps, where T0 is set once frame 0
has finished loading.

### Audio

Each frame's MP3 slice is copied into an 8 KiB ring at `$014000` as the frame
loads. The SOF interrupt feeds the VS1053b from the ring at a **fixed rate**:
the file's total audio bytes over its total ticks, in 8.16 fixed point.

Rate pacing is the only kind that works here. The FPGA's 2 KB FIFO drains
faster than the codec decodes, so the FIFO having room says nothing about
whether the codec needs data (`docs/vs1053.md`).

Audio comes first in each block, so the next frame's slice is in the ring
before it is due. A tick the ring cannot cover sends what it has and carries
the shortfall forward, up to 600 bytes.

The converter cuts audio slices along the same timeline as the frames, so
sound and picture never drift. Every count is 32 bits, so one file can run
up to FAT32's 4 GB file size: about 1.7 hours at `--hires` and 1.8 at
`--lores`. The converter splits anything longer into parts.

## The file format (`F256BMV1`)

Sector 0 is the header (little-endian):

| Offset | Size | |
|---|---|---|
| +0 | 8 | `F256BMV1` |
| +8 | 1 | fps (display only) |
| +9 | 1 | width / 2 = 160 |
| +10 | 1 | rows: 176 (`--hires`) or 132 (`--lores`) |
| +11 | 1 | bitmap row of the picture's top, 32 |
| +12 | 4 | frames |
| +16 | 1 | sectors a frame: 115 or 88 |
| +17 | 2 | MP3 kbps |
| +19 | 4 | sample rate |
| +23 | 4 | audio bytes in the whole file |
| +27 | 1 | ticks a frame: 5 or 4 |

Then one block a frame:

| Sectors | |
|---|---|
| 0-2 | 2-byte slice length, then that many MP3 bytes (at most 1,534) |
| 3-4 | the palette: 256 × B,G,R,0. Entry 0 is unused: index 0 is transparent, and the letterbox bars are index 0 over a black background |
| 5- | the pixels, 320 a row, rows back to back; zero-padded to a whole sector |

## Checks

```sh
python3 tools/check_vid.py FILE.vid [--frames 0,100] [--png DIR] [--preview LOOK.mp4]
python3 tools/check_player.py
```

`check_vid.py` reads a `.vid` the way the player does. It checks the header,
the size, the pixels (index 0 inside the picture is a failure) and the
padding, and that the audio slices add up to the header's total. It renders
frames as VICKY shows them, and with `--preview` it also reports the PSNR
against the preview.

`check_player.py` assembles `main.asm` and runs its real machine code on a
65816 emulator (SMW's `cpu65816.py`, expected at `smw/tools/emu` beside
this repo, or `--cpu-dir`). The emulator models the MMU window: bit 3, slot
5 and MOVE_IO, plus the SPI and DMA registers. The check:

- feeds `read_header` both presets, plus eight headers it must refuse;
- checks where `aim_bm_pix` points each preset;
- streams a whole `--lores` frame through `sd.read_block_rows` and the DMA
  copy, and does the same for the CPU fallback `fill_132_rows`, comparing all
  176 rows byte for byte in both buffers.

On the hardware, `tests/e2e/sd_window` proves the window reader against
`read_sector` byte for byte and times it, and `tests/e2e/dma_rows2d` proves
the 2D DMA copy.

## Layout

| Folder | |
|---|---|
| `src/` | the player: `main.asm` and the modules it includes |
| `build/` | `build.sh`, `deploy.sh` and the FoenixMgr config; the `.pgz` lands here |
| `tools/` | the converter, the two checks and the shared deploy scripts |
| `docs/` | the MMU window, SD/FAT32 and VS1053b notes |
| `tests/e2e/` | hardware tests for the window reader, the 2D DMA and seeking |

## License

MIT: see [`LICENSE`](LICENSE).
`docs/K2-DP-WINDOW-READER.md` is ahenry3068's proposal, included with credit.
