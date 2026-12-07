# dma_rows2d

Can ONE 2D DMA copy replace `fill_132_rows` (44 MVNs, ~0.5 ticks a frame)
in the player's (`src/apps/video/main.asm`) 320x132 mode? `tests/e2e/dma_probe`
measured 2D *fill* and 1D *copy*, never 2D *copy*.

```sh
cd tests/e2e/dma_rows2d/build && ./build.sh && ./deploy.sh /dev/ttyUSB2
```

The copy is the player's: source `buffer + 32*320 + 320` (display row 1),
destination `buffer + 32*320` (display row 0), 320 wide, 44 lines, both
strides 1,280. 14,080 bytes, under the 18,482 that a 1D copy gets right in
one vertical blank.

| Case | Framebuffer | DMA started |
|---|---|---|
| 1 | `$040000` | at a frame edge |
| 2 | `$060000` | at a frame edge |
| 3 | `$040000` | half a frame later (as the player would) |
| 4 | `$060000` | half a frame later |

Each case writes `row * 29 + col * 7 + 3` over the whole 320x240 bitmap, runs
the copy, and checks all 76,800 bytes: rows 4k must equal 4k+1, the rest must
be untouched. Display row 172's copy crosses the bank boundary. Prints TICKS
(start to idle, hex), then OK or `BAD N=` (hex count) with the first wrong
byte's bitmap row, column, GOT and WANT. A copy that does nothing gives
`N=3700` (14,080) from row `20` (32); checked on the 65816 emulator.

`test_result`: `$A5` pass, `$FF` fail, `$00` not finished.

## Hardware (2026-12-06, screenshot d787e046)

```
1 BUF $040000 AT EDGE   TICKS 00  OK
2 BUF $060000 AT EDGE   TICKS 00  OK
3 BUF $040000 MID-FRAME TICKS 01  OK
4 BUF $060000 MID-FRAME TICKS 01  OK
DMA ROWS2D PASS
```

2D COPY works, across the bank boundary too. Started at an edge it finishes
in that blank; started mid-frame it waits for the next blank and finishes
there. 14,080 bytes is inside one slot either way.
