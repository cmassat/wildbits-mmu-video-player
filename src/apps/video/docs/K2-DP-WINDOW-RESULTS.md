---
title: "K2 DP-window reader: results and corrections"
subtitle: "Reply to K2-DP-WINDOW-READER.md, measured 2026-12-06"
---

## Result

The idea works. With Variant 2, raw 320x176 plays at **12 fps** on the 25 MHz
SD core. Measured on hardware with the same clip (`tig176_12.vid`) on the same
core:

| | Current reader | DP-window reader |
|---|---|---|
| Frames played | 946 of 946 | 946 of 946 |
| Late frames | 945 | **0** |
| Audio underrun ticks | 3,757 | **0** |
| Frame load | missed every deadline; really ran at 10 fps | **4.37 of 5 ticks** |
| Elapsed | 5,670 ticks (4,725 expected) | **4,725 (4,725 expected)** |

These are 1 MiB transfers under CMD18, timed against the 60 Hz SOF counter:

| Reader | Cycles a byte | Bytes a second |
|---|---|---|
| `read_block_to` (patched `sta long,x`) | 17.6 | 714,938 |
| `read_block_win` (`sta dp,x` window) | **14.6** | **861,843** |

The saving is 3.0 cycles a byte. The doc estimated 3.5; the MMU switching on
each sector takes the rest. At 7.5 fps the frame load dropped from 5.16 to 4.38
ticks, the 0.8 ticks the e2e timing predicted.

## What has to change on Core2x

It took several hardware runs to get there. On Core2x the MMU does not behave
the way the doc assumes, in three ways.

### 1. While `$0000` bit 3 is set, bank 0 ignores the slot table

Bit 3 of `MMU_MEM_CTRL` is "SRAM accessible in extended mode" (Core2x
short-form spec). Every program here runs with it set (`$0000 = $08`). With it
set, the 65816's 24-bit decode sends bank 0 straight to SRAM. Editing slot 5
changes nothing, and `$00:A000` stays physical `$00A000`.

Our first window runs wrote every frame into the same 8 KB of bank 0, and
nothing reached the framebuffer.

A probe with no SD card involved settled it. It wrote `$11` to `$00A000` and
`$22` to `$052000`, mapped slot 5 to block `$29`, read `$A000`, wrote a new
value there (`$33`, or `$44` in the bit-clear run), mapped slot 5 back, and
read `$A000` again.

| `$0000` bit 3 | `$A000` with slot 5 → `$29` | `$052000` after the write | `$A000` after mapping back | Meaning |
|---|---|---|---|---|
| set (normal) | `$11` | `$22` (the `$33` never arrived) | `$33` | slot table bypassed |
| clear | `$22` | `$44` | `$11` | slot table applies |

### 2. With bit 3 clear, `$F0xxxx` I/O stops decoding

With bit 3 clear, the SD control register at `$F01D00` reads `$FF` or `$E0`
(whatever is on the bus) instead of `$01`. Clear `MOVE_IO` (`$0001` bit 4)
as well, and I/O comes back the classic way in slot 6: the SD controller is at
`$00:DD00`, and reads `$01` correctly.

That address is still a 4-cycle absolute access, so the loop costs the same,
and DBR can stay 0.

While bit 3 is clear, nothing outside bank 0 may be touched. The player's IRQ
reads the audio ring at `$014000`, so the reader runs each sector with
interrupts off: about 6,500 cycles, 3% of a tick. Audio was unaffected (0
underruns at 12 fps).

### 3. Block `$40` is not `$080000`, and the window stops at bank `$07`

The Core2x 24-bit map, with flash in its default place:

| Range | Contents |
|---|---|
| `$00_0000-$07_FFFF` | SRAM page 0 |
| `$08_0000-$0F_FFFF` | Flash, until `MOVE_FLASH` moves it to `$F8xxxx` |
| `$10_0000-$13_FFFF` | Cartridge |
| `$20/$40/$60_0000` | SRAM pages 1-3 (block bits 8-9 in `$0002`/`$0003`, LUT0 only) |

Our programs set `MOVE_FLASH`, so `$080000` is RAM, and the RLE player's
packed buffer there works. But in the slot table, blocks `$40-$7F` are listed
as flash, and SRAM page 0 is only blocks `$00-$3F`. So block `$40` is not a
safe name for `$080000`. Whether it reaches that RAM once flash has moved is
untested.

As built, the window serves destinations in banks `$01-$07` only (blocks
`$08-$3F`). Any other destination falls back to `read_block_to`.

## The sequence per sector

```
    wait_token                       ; card has sent $FE
    sei
    $0000: clear bit 3, set EDIT_EN  ; bank 0 now goes through the slot table
    save $000D and $0003             ; restore exactly what was there
    $000D := destination block       ; slot 5 -> framebuffer block
    $0000: clear EDIT_EN
    save $0001, clear MOVE_IO        ; SD controller now at $00:DD01
    D := $A000 + page offset         ; first 256 bytes
      lda $DD01 / sty $DD01 / sta dp,x   x 32, X += 32, 8 times
    D := next page                   ; second 256 bytes, same loop body
    D := 0
    restore $0001, $000D, $0003; set bit 3 again
    CRC bytes, then pull_reg restores the caller's I flag
```

## Smaller changes from the doc

- **Unrolled 32, not 16.** Sixteen copies plus the loop control is 135 bytes,
  past `bne`'s reach. A `beq`/`jmp` per 16 would cost more than unrolling 32.
  One loop body serves both pages: after the first page, the low bit of D's
  page decides whether to switch D and go round again. Estimate: 12.4 cycles a
  byte, against 12.75.
- **Variant 1 is untested.** The fully unrolled `sta dp` version sits exactly
  on the 7-cycle bound that stage 9 of `sd.init` proves, so we stopped at
  Variant 2.

## Where it is

- `src/fat/sd_window.asm`: `sd.read_block_win`, selected with
  `fat.into = fat.INTO_WINDOW`. It is only assembled when a program sets
  `MMU_WINDOW = 1`.
- `src/apps/video/video_mmu.asm`: the player using it.
- `tests/e2e/sd_window`: the probes above. It also checks 128 sectors byte for
  byte against `read_sector`, checks bank 0 is untouched, tests the unaligned
  fallback, and times both readers.
