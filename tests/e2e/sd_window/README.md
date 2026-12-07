# sd_window — the MMU-window sector reader, checked and timed

Proves `sd.read_block_win` (`src/fat/sd_window.asm`) before the video player
trusts it with frames, and measures what it saves over `sd.read_block_to`.
Background: `src/apps/video/docs/K2-DP-WINDOW-READER.md` ("Variant 2").

The reader maps bank-0 slot 5 (`$00:A000-$00:BFFF`) onto the destination's
8 KB SRAM block, points the direct page at the 256 bytes being filled, and
stores each byte with `sta dp,x`.

| | What | Checks |
|---|---|---|
| **V1** | 128 sectors under one CMD18 through `fat.INTO_WINDOW` to `$042800` (the player's raw-frame start: crosses eight 8 KB blocks and the `$04`→`$05` bank) | every byte against `fat.read_sector` |
| **V2** | 16 bytes either side of V1's run; bank 0 `$A000-$BFFF`, filled with a pattern first | nothing written outside the run; slot 5 restored, nothing leaked into bank 0 |
| **V3** | 16 sectors through `INTO_WINDOW` to an unaligned dest (`$060100`) | the fallback to `read_block_to` is correct |
| **T1** | 1 MiB, CMD18, `into = 1` (`read_block_to`, patched `sta long,x`) | cycles per byte |
| **T2** | 1 MiB, CMD18, `INTO_WINDOW` (`read_block_win`) | cycles per byte |

**T1 − T2** is the saving per byte. Estimate: about 3.5 cycles (15.9 → 12.4).
Both include the same per-sector card overhead, so only the difference
measures the loop.

## Run

Needs the **25 MHz SD core** (`SD_WAIT = 0`; `sd.init` fails at stage 9
otherwise) and a **contiguous** file of at least 1 MiB + 64 KiB in the card
root, named at build time. The default is `tig176_75.vid`, the raw 320x176
clip that the player (`src/apps/video`) plays next:

```sh
cd tests/e2e/sd_window/build && ./build.sh && ./deploy.sh /dev/ttyUSB2
FILE=other.vid ./build.sh       # any other file on the card root
```

V1 shows `SLOT5 xx` (slot 5's block as read back), then a `.` per 16 sectors
streamed and a `+` per 16 compared, so a hang shows where it stopped.

## Result

First real pass 2026-12-06 (25 MHz core, `tig176_75.vid`): V1 `=128OK`,
T1 17.6 and T2 14.6 cycles/byte (714,938 vs 861,843 B/s). The probe lines
at the top (`MMU PROBE`, `B`, `C`) record the Core2x MMU behaviour the reader
depends on: see the bit-3 entry under Traps in `CLAUDE.md`.

`SD WINDOW PASS` with the two timings. `SD WINDOW FAIL NN`:

| NN | Meaning |
|---|---|
| 01 | `fat.mount` failed |
| 02 | the root listing failed, or the named file isn't in the root (the name is printed) |
| 03 | the file is shorter than 1 MiB + 64 KiB |
| 07 | reopening the file failed |
| 08 | the file isn't contiguous, or the CMD18 wouldn't start |
| 09 | a read error |
| 10 | V0 (the control, old reader) found a sector that differs (sector shown) |
| 11 | V1: a window-copied sector differs (sector shown) |
| 12 | V2: a guard byte beside the run changed |
| 13 | V2: bank 0 `$A000-$BFFF` changed (count, first offset, got/want shown) — slot 5 not restored, or a store leaked |
| 14 | V3: the fallback copy differs (sector shown) |

Cycles per byte assume 209,874 cycles a frame (`cpu_speed`).
