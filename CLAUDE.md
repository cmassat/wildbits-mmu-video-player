# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

One program: the **MMU-window video player** for the Foenix **F256K2 / Jr2
(Core2x)** with the **25 MHz SD core**, plus its converter. Bare-metal 65C816
assembly: no MicroKernel calls, no C, no libraries. The player owns the MMU,
the interrupt vectors, VICKY, the SD controller, the DMA and the VS1053b from
`start` onward. **64tass** assembles it into a PGZ that **FoenixMgr** uploads
over the serial debug port.

This branch (`mmu-player`) was cut from `sd-25mhz-core` and stripped to the
two formats that play clean on hardware. Both are F256BMV1:

- `--hires`: 320x176 at 12 fps, 4.37 of 5 ticks a frame.
- `--lores`: 320x132 at 15 fps, 3.56 of 4 ticks.

Text mode, 160x88, 320x88, RLE, delta, tolerance and every experiment are
gone. The full history is on `sd-25mhz-core`.

`README.md` at the root is the user-facing doc. Start there.

Layout: `src/` (the player, `main.asm`, and its modules), `build/`
(`build.sh`, `deploy.sh`, `foenixmgr.ini`; outputs land here), `tools/`
(converter, checks, shared deploy scripts), `docs/`, `tests/e2e/`.

## Build, run, check

```sh
cd build && ./build.sh && ./deploy.sh /dev/ttyUSB2
./build.sh play NAME.vid                 # NAME.pgz: autoplays NAME.vid
# from the repo root:
python3 tools/convert.py CLIP --hires|--lores [--out N.vid --seconds S --preview P.mp4 --kbps K]
python3 tools/check_vid.py FILE.vid      # the file, read as the player reads it
python3 tools/check_player.py            # main.asm's real code on the 65816 emulator
```

`build.sh` only assembles, so it is also the assembly-only check. Build and
deploy are always separate steps. `deploy.sh` runs the player out of RAM, so
nothing survives a power cycle. It selects the **RAM** boot LUT before
`--run-pgz`; restore the machine with `fnxmgr.py --boot FLASH`.

FoenixMgr is expected at `../../FoenixMgr/FoenixMgr/fnxmgr.py`, relative to
the repo root. Override it with `FNXMGR_PATH`.

`check_player.py` needs SMW's `cpu65816.py` at `../smw/tools/emu`, beside
the repo, or `--cpu-dir`. It feeds `read_header` both presets and eight
headers it must refuse, checks `aim_bm_pix`, and streams a whole `--lores`
frame through `sd.read_block_rows` plus the DMA (and the `fill_132_rows`
fallback), comparing all 176 rows. Its bus model fails any access outside
bank 0 while `$0000` bit 3 is clear.

The `.vid` files go onto the SD-card root **by hand**, from a PC. They are far
past FoenixMgr's `--copy` staging limit. `--copy` is fire-and-forget anyway:
it returns, always exiting 0, before the firmware has written anything, and
any later fnxmgr command halts the CPU mid-write (`tools/README.md`).

`build/` also holds the shared `foenixmgr.ini` that every `deploy.sh` (the
e2e tests' included) points at via `FOENIXMGR=<dir>`. Its `port=` line is a
stale macOS device name, which is why every script passes `--port`
explicitly.

### E2E tests (hardware)

- `tests/e2e/sd_window`: the MMU probes that found the bit-3 trap. It also
  checks `read_block_win` against `read_sector` byte for byte over 128
  sectors, and times both readers.
- `tests/e2e/dma_rows2d`: proves the 2D DMA copy the `--lores` path uses.
- `tests/e2e/sd_seek`: `fat.stream_seek` jumps inside a running CMD18
  stream (scene jumps). Needs `seek.bin` from its `make_seek_bin.py` on the
  card root; `check_seek.py` runs it on the emulator against a simulated card.

Each prints PASS or FAIL on the F256's screen. Read its `README.md`.

## The player (`src/main.asm`)

Each frame block holds 3 audio sectors, then 2 palette sectors, then the
pixels, in that order, and `load_frame` reads it in that order:

- **Audio** goes into `sd.sector`, then `put_audio` copies it into an 8 KiB
  ring at `$014000`.
- **The palette** streams into `PAL_STAGE[buf]`.
- **The pixels** go straight into the hidden framebuffer (`$040000` or
  `$060000`, picture at bitmap row 32) through the MMU window:
  - `--hires` uses `fat.into = INTO_WINDOW` (`sd.read_block_win`);
  - `--lores` uses `INTO_ROWS` (`sd.read_block_rows`). It stores three rows
    and skips one, then `dma_132_rows` programs one 2D DMA copy of each row
    4k+1 onto 4k.

`vsync_irq`, the SOF interrupt, does the rest:

1. counts ticks;
2. starts the programmed DMA at the frame edge. The Core2x DMA runs only in
   vertical blank, with the CPU halted, and is correct only within one slot
   of about 18.5 KB;
3. flips the bitmap address and copies the staged palette into CLUT 0, which
   VICKY reads live;
4. feeds the VS1053b from the ring at a fixed 8.16 quota. Rate pacing is the
   only kind that works, because the FIFO drains faster than the codec
   decodes (`docs/vs1053.md`).

## The MMU window (`src/fat/sd_window.asm`, assembled only with `MMU_WINDOW = 1`)

Per sector, with interrupts off:

1. Clear `$0000` bit 3 (set EDIT_EN while writing `$000D`).
2. Map slot 5 (`$A000`) to the destination's 8 KB block.
3. Clear MOVE_IO, so the SD controller is at `$00:DD01`.
4. Store each byte with `sta dp,x` while D walks the window.
5. Restore everything.

Destinations must be sector-aligned and in banks `$01-$07`, otherwise it
falls back to `read_block_to`. The measured cost is 14.6 cycles a byte,
against 17.6. `docs/K2-DP-WINDOW-RESULTS.md` has the
measurements and the corrections to the original proposal.

## Architecture

One binary, one include tree. `main.asm` declares the three `.dsection`s and
`.include`s every module at its bottom, by path relative to `src/`
(`fat/includes.asm`, `input/keyboard.asm`). 64tass resolves an include
relative to the file that issues it.

Each module is a `.namespace` (`irq`, `video`, `terminal`, `screen`, `kb`,
`joy`, `sd`, `fat`, `vs1053`) and contributes to the shared sections rather
than placing its own code: `code` at `$2000`, `variables` at `$8000`, `dpage`
at `$00E0`. The dpage section is **`.virtual`**, and `start` zeroes
`$E0-$FF` itself: a PGZ whose dpage segment reaches `$00FB` drops the
firmware's loader into the monitor when launched from the card.

**Adding one variable anywhere shifts everything below it.** Never hardcode
an address the assembler gives you a label for. The `.lst` and `.map` from
`build.sh` show the layout.

### Boot order

`sei / xce / txs / tcd / phk,plb` → `irq.init_mem` → set MOVE_IO+MOVE_FLASH →
`irq.install` → `cli`. The order is load-bearing:

- `irq.install` needs the interrupt controller, which decodes at `$F0:1660`
  only once MOVE_IO is set.
- In native mode the CPU fetches IRQ from `$00FFEE`, and flash fills only the
  emulation vectors, so a `cli` before `irq.install` locks the machine.

### Flat I/O

With MOVE_IO set, page-0 I/O `$Dxxx` appears at `$F01xxx`:

- SD at `$F01D00`;
- VS1053b at `$F01700`;
- DMA at `$F01F00`;
- CLUT 0 at `$F03000`.

Any write to `MMU_IO_CTRL` must be `lda / ora / sta` against the current
value. An absolute write wipes MOVE_IO, and every `$F0xxxx` long address
stops decoding.

### SD / FAT32 (`src/fat/`)

Read-only, root directory only, no writes by design. `sdcard.asm` is the SPI
transport (`sd`, `SD_WAIT = 0`: no BUSY polls, which only the 25 MHz core
allows; `sd.init` proves it at stage 9). `fat32.asm` handles the MBR, BPB,
directory and files (`fat`).

The player opens a file by its first cluster and streams it as **one CMD18**
if the file is in one piece (`fat.stream_fast`). Until the file ends or
`fat.stream_stop` is called, nothing else may touch the card.
Inside such a stream, `fat.stream_seek` jumps to any sector of the file
(`fat.seek_sec`) with one CMD12 and one CMD18: no FAT walk.

`fat.into` modes:

- 0: `sd.sector`
- 1: `[sd.dest]`
- 6: `INTO_WINDOW`
- 7: `INTO_ROWS`

**`sd.sector` is the only 512-byte buffer, and `fat.read_sector` is its only
writer.** Every read destroys the previous contents.

## Conventions

- `.autsiz` at the top of every file. Register widths change only through
  the `chip.asm` macros `#all8`, `#all16`, `#acc8idx16` and `#acc16idx8`,
  which emit the `sep`/`rep` **and** the matching `.as`/`.al`/`.xs`/`.xl`
  directive. A bare `sep`/`rep` desyncs the assembler from the CPU.
- `#push_reg` / `#pull_reg` wrap routines that must preserve A/X/Y/P.
- The assembler tracks widths through the text, not the call. After a `jsr`
  to a routine that returns 8-bit, code the caller assembled as 16-bit is
  mis-sized: `lda #11` became `a9 0b 00`, and the `00` ran as BRK. Set the
  width explicitly after any call whose exit width differs.
- Public calls return **`C=1` on success, `C=0` on failure**, with a status
  byte (`sd.result`, `sd.stage`, `fat.status`, `vs1053.status`) naming the
  reason.
- Direct page is `D = 0` and DBR is 0 everywhere, except inside the window
  reader, which restores both.

## Traps

**On Core2x, bank 0 ignores the MMU slot table while `$0000` bit 3 is set.**
Bit 3 is "SRAM accessible in extended mode". It is normally set (`M=$08`),
and then editing a slot changes nothing in bank 0.

With bit 3 clear, the slot table applies, but `$F0xxxx` I/O stops decoding.
Clear MOVE_IO as well and I/O is back in slot 6 the classic way. While bit 3
is clear, only bank 0 may be touched, so interrupts must be off: the ISR
reads the ring at `$014000`.

This was measured 2026-12-06 by `tests/e2e/sd_window`. Slot-table blocks
`$40-$7F` are flash, so the window cannot reach `$080000`.

**Never trust `fnxmgr --dump`.** It corrupts about one byte in sixty by
setting bit 5, repeatably enough to look like real data. Verify on the
machine, or with the player's own report.

**FRAME LOAD is the number to compare.** It is the average CPU work per
frame against the budget: 5 ticks at 12 fps, 4 at 15. LATE FRAMES and AUDIO
UNDERRUN TICKS should be 0.

Limits:

- Long filenames cap at 52 characters, ASCII only.
- No subdirectories: `.vid` files must be in the card's root.
- A fragmented file reads a command per sector and plays late.
- Slot 7 is never handed back, so there is no clean exit to the kernel.

## Docs

- `README.md`: the player, the converter, the format, the checks.
- `docs/K2-DP-WINDOW-*.md`: the window idea and the results.
- `docs/file-loader.md`, `docs/sd-fat32-developer.md`: SD/FAT32 usage and
  call contracts.
- `docs/vs1053.md`: the codec and why audio is rate-paced.
- `tools/README.md`: the shared deploy scripts.
