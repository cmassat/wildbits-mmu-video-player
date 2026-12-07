# K2 player: a faster raw sector reader using a direct-page window

**For:** SprySloth
**From:** ahenry3068 (worked out with Claude)
**Status:** a proposal and cycle estimates only. Nothing has been built or run on hardware.
**Applies to:** the 25 MHz SD core build (`SD_WAIT = 0`), raw 320x176 frames (`read_block_to`), and `read_block_packed`.

## In short

`read_block_to` currently costs about 15.9 CPU cycles per byte. The idea:

- Use the MMU to map a free 8 KB slot of bank 0 onto the framebuffer's physical RAM.
- Point the direct page at the 256 bytes being filled.
- Store each byte with a 2-byte `sta dp`, with no index and no patching.

The byte cost drops to about 11 cycles, and a raw 320x176 frame drops from about 5.41 ticks to about 3.7. That's enough for **15 fps instead of 10**, without Auto-TX.

A safer variant with one cycle of timing margin costs about 12.75 cycles a byte and gives about 4.2 ticks, which is **12 fps**.

Neither variant needs 16-bit index registers, so the earlier question about writes to $F01D02 no longer applies to this item.

## Where the cycles go today

`read_block_to` (SD_WAIT = 0) is unrolled 4 times, with each store's address patched per sector:

```
    lda @w SPI_DATA & $ffff   ; 4  take the byte that arrived
    sty @w SPI_DATA & $ffff   ; 4  start the next one (Y = $FF)
_s0 sta @l 0,x                ; 5  operand patched per sector
    inx                       ; 2
    ...  x4, then bne         ; 3 per 4 bytes
```

That's 15 cycles per byte, plus 0.75 for the branch and about 0.15 for the per-sector patching: **about 15.9**.

## Why plain direct page isn't enough, and how the MMU fixes it

On the 65816 the direct page always lives in bank 0, and the framebuffers are at $040000 and $060000. D can't point there.

The MMU can map a bank-0 slot onto any 8 KB block of SRAM, the same way `irq.init_mem` points slot 7 at block $07. Map, for example, **slot 5 ($00:A000–$00:BFFF)** onto the framebuffer block being filled. Framebuffer 0 at $040000 is block $20, framebuffer 1 is block $30, and the packed buffer at $080000 is block $40.

VICKY scans physical SRAM, so bytes written through the window land in the framebuffer exactly as the long stores do now.

## The reader

**Per frame:**
- Map slot 5 to the block that holds the frame's first sector. The picture starts at row 32, so the first byte is at $042800: block $21, offset $0800.

**Per 8 KB (16 sectors):**
- Map slot 5 to the next block. That's a couple of MMU writes. A sector never crosses a block edge, because frames start on 512-byte boundaries and 8 KB is a multiple of 512.

**Per 256 bytes:**
- Set D to the window page that maps the current 256 bytes, for example `lda #page / xba / lda #0 / tcd`, about 9 cycles. D's low byte is always 0, so direct-page stores get no extra cycle.

**Per byte:**

```
    lda @w SPI_DATA & $ffff   ; 4  (DBR = $F0, as today)
    sty @w SPI_DATA & $ffff   ; 4  (8-bit Y = $FF, writes only SPI_DATA)
    sta $00 .. $FF            ; 3  direct page, operand = byte number in the page
```

### Variant 1: fully unrolled 256 bytes with `sta dp` (fastest)

- **Code:** 256 × (3 + 3 + 2) = **2,048 bytes**, plus about 60 for setup and the second half.
- **Space:** the current template build has 2,644 bytes free between the end of the code ($75AB) and the variables ($8000), so it fits.
- **Cost:** 11 cycles per byte, plus about 0.06 for the D and MMU changes: **about 11.1**.

### Variant 2: unrolled 16 times with `sta dp,x` (one cycle of timing margin)

- **Code:** 16 copies, operands $00..$0F, X stepping 0, 16 … 240 (`txa / clc / adc #16 / tax / bne`, 11 cycles per 16 bytes). **About 140 bytes.**
- **Cost:** 4 + 4 + 4 + 0.7 + 0.05 = **about 12.75 per byte**.

Neither variant patches any store address, and X and Y stay 8-bit.

## Estimates, raw 320x176 frame

I convert cycles to ticks the same way as the earlier speed-ups note: 1 cycle per pixel byte is about 0.3 ticks on a raw 320x176 frame. Every row includes the two small extras from that note: audio sectors straight into the ring (0.07) and a leaner raw sector loop (about 0.17).

| Reader | Cycles a byte | Frame | Frame rate |
|---|---|---|---|
| Today | 15.9 | 5.41 ticks | 10 fps |
| 16x `sta long,x`, no `inx`, still patched | 14.0 | about 4.6 | 12 fps |
| Variant 2: 16x `sta dp,x` | 12.75 | about 4.2 | 12 fps |
| Variant 1: 256x `sta dp` | 11.1 | **about 3.7** | **15 fps** |

The per-sector card overhead (about 1,380 cycles, most of it the card pausing between blocks) is part of the 5.41 baseline and doesn't change.

## The one hard edge: time between bytes

`sdcard.asm` says every no-wait loop leaves at least 11 cycles between the write that starts a byte and the read that takes it. The 25 MHz core was measured finishing a byte in 5 cycles, and `sd.init` stage 9 proves it within 7.

| Reader | Write to read, cycles |
|---|---|
| Today (`sta long,x` + `inx` + `lda`) | 11 |
| 16x `sta long,x`, no `inx` | 9 |
| Variant 2 (`sta dp,x` + `lda`) | 8 |
| Variant 1 (`sta dp` + `lda`) | **7** |

Variant 1 sits exactly on what stage 9 proves. It's 2 cycles above the measured byte time, but it has no margin over the proof. A slower card or core revision would fail at stage 9 during init rather than corrupt a movie, but it's still the edge.

Variant 2 keeps one cycle over the proof. Padding Variant 1 with a `nop` would cost more than Variant 2, so Variant 2 is the fallback.

## What doesn't need to change

- **Interrupts:** `sof_irq` and the main IRQ handler already do `phd`, set D = 0, and `pld`. An interrupt in the middle of the stream sees its own direct page, and it only lengthens one gap.
- **SPI accesses:** still absolute with DBR = $F0, as today.
- **Hidden-buffer writing and flips:** unchanged.

## What does need care

1. **MMU writes inside the reader.** While the reader runs, DBR is $F0 and D isn't 0. The MMU registers at $00:0000–$00:000F must be written with long addressing (`sta @l $000000`), not absolute or direct page. The sequence is the one `init_mem` uses: set EDIT_EN in MMU_MEM_CTRL, write the slot register (`MMU_EDIT_SLOT5`, plus the high bits in `MMU_EDIT_SLOT_HI` if a block number ever passes $FF), then clear EDIT_EN.
2. **The reader's own direct-page variables** (`passes`, `dest`) can't be reached while D points into the window. Load what's needed into registers or self-modified operands before moving D, and restore D = 0 before `banked_crc_tail`.
3. **Restore slot 5** when the frame is done, if anything else expects its normal contents.
4. **`read_block_packed`** has the same shape: block $40, and 56,320 bytes cover 7 blocks. It can use the same reader. The 160x88 doubling reader writes two rows 320 bytes apart, so it doesn't fit a single 256-byte page as neatly. I haven't evaluated it.

## Questions for you

1. **Is a bank-0 slot free for the window?** Slot 5 ($A000–$BFFF) looks unused in the memory map, but I can't tell whether the firmware or the PGZ loader expects anything there. Slot 6 ($C000–$DFFF), freed by MOVE_IO, is the other candidate.
2. **Is remapping a slot every 8 KB while SPI data is streaming safe on the Core2x?** For example, does an MMU write take effect on the next cycle, and could it stall?
3. **Are you comfortable running at exactly the stage-9 bound (Variant 1, 15 fps),** or would you rather keep one cycle of margin (Variant 2, 12 fps)? Variant 2 is also the quick first test of the window idea, since it's only about 140 bytes.
4. **Would you measure `wait_token` polls per sector** on your card while you're in there? The card's pause between blocks is now the next biggest cost.
