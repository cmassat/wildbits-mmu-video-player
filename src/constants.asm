; ------------------------------------------------------------
; Memory-text geometry and the extended-SRAM buffers.
;
; The text buffer is deliberately taller than the screen. Scrolling advances
; VICKY's text base pointer through it rather than moving the text: ~20 cycles
; instead of the ~66,000 an MVN of 9440 bytes costs, and the ~45 ms a
; cell-at-a-time copy costs. Only when the window reaches the top of the
; buffer does one compaction run, in terminal.compact.
;
; SCROLL_SCREENS trades SRAM for how often that happens. At 2 it is once
; every 60 rows, which amortises to about 0.18 ms per line scrolled.
; ------------------------------------------------------------
SCREEN_COLS    = 80
SCREEN_ROWS    = 60
ROW_BYTES      = SCREEN_COLS * 2            ; char byte + attribute byte
SCREEN_BYTES   = ROW_BYTES * SCREEN_ROWS    ; $2580, one visible screen
SCROLL_SCREENS = 2

TEXT_ADDR      = $100000
TEXT_BYTES     = SCREEN_BYTES * SCROLL_SCREENS

; ------------------------------------------------------------
; The window may sit this far into the buffer and still have a full screen
; plus one more row ahead of it. Past this, compact moves it home.
; ------------------------------------------------------------
SCROLL_LIMIT   = TEXT_BYTES - SCREEN_BYTES - ROW_BYTES

; ------------------------------------------------------------
; Colour is uniform and never scrolls, so it stays one screen tall and keeps a
; fixed base. $5000 of room is reserved for the text buffer below it.
; ------------------------------------------------------------
COLOR_ADDR     = TEXT_ADDR + $5000

; ------------------------------------------------------------
; Conventional application-managed buffer for full-file playback. The FAT
; loader and VS1053b driver now take independent caller-provided addresses, so
; this is only a convenient default for applications that want one.
; play_streamed uses only sd.sector and does not fill this buffer.
; ------------------------------------------------------------
MP3_FILE_LOAD_ADDR = $110000
MP3_FILE_LOAD_MAX  = $00080000

; ------------------------------------------------------------
; Fallback when the cooperative player cannot establish a WAV byte rate or
; corroborate MPEG Layer III headers during its four-sector prefill.
; ------------------------------------------------------------
MP3_FILE_BITRATE_KBPS = 32

.if TEXT_BYTES > $5000
    .error "text buffer overruns COLOR_ADDR -- lower SCROLL_SCREENS or move COLOR_ADDR up"
.endif


; ------------------------------------------------------------
; terminal.write advances screen_pos with a 16-bit add and no carry into the
; bank byte, which is only safe while the whole buffer sits in one bank.
; ------------------------------------------------------------
.if (TEXT_ADDR & $ffff) + TEXT_BYTES > $ffff
    .error "text buffer crosses a bank boundary -- screen_pos arithmetic assumes it does not"
.endif
