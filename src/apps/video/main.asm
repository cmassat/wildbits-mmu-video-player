.autsiz

; ------------------------------------------------------------------
; video -- the MMU-window video player for the F256K2 / Jr2 (Core2x).
; Needs the 25 MHz SD core.
;
; Lists the .vid files in the SD-card root and plays one. It plays one file
; format, F256BMV1, written by convert.py in one of two presets:
;
;   --hires  320x176, 12 fps. 115-sector blocks: 3 audio, 2 palette, 110
;            pixel. The pixels stream straight into the hidden framebuffer
;            through the MMU window (sd.read_block_win, fat.INTO_WINDOW).
;            Measured: 4.37 of 5 ticks a frame, 0 late, 0 underruns.
;   --lores  320x132, 15 fps. 88-sector blocks: 3 audio, 2 palette, 83
;            pixel. Each group of three stored rows is shown as four:
;            sd.read_block_rows (fat.INTO_ROWS) writes display rows
;            4k+1..4k+3, then ONE 2D DMA copy (dma_132_rows, started by
;            vsync_irq at the frame edge, before the flip) copies every row
;            4k+1 onto 4k. Measured: 3.56 of 4 ticks, 0 late, 0 underruns.
;            ROWS132_DMA = 0 uses the CPU's fill_132_rows (44 MVNs) instead.
;
; Both are shown at bitmap row BM_TOP (32) of a 320x240 bitmap that VICKY
; doubles: the same 640x352 box on screen, letterboxed.
;
; THE MMU WINDOW (src/fat/sd_window.asm). Per sector, with interrupts off:
; clear $0000 bit 3 so bank 0 obeys the slot table, map slot 5 ($A000) to the
; framebuffer's block, clear MOVE_IO so the SD controller answers at
; $00:DD00, and store each byte with `sta dp,x` while D points into the
; window. Then everything is put back. See CLAUDE.md, Traps.
;
; DOUBLE BUFFERING. Two framebuffers, BMBUF0/1; a flip points bitmap 0 at the
; other one. Frame i loads into buffer i & 1 while the other is on screen. One
; 256-entry CLUT 0: VICKY reads it live, so a frame's palette streams into
; PAL_STAGE[buf] and the SOF interrupt copies it into CLUT 0 at the moment it
; flips the bitmap address. Index 0 is never used by a picture: it is
; transparent, and the letterbox bars are index 0 over a black background.
;
; PACING. Frame i is due at tick T0 + i * (60 / fps), where T0 is set once
; frame 0 has finished loading. Frame i waits for frame i-1's flip before
; writing to its framebuffer.
;
; AUDIO. Each frame's MP3 slice is copied into an 8 KiB ring in RAM as the
; frame loads, and the SOF interrupt feeds the VS1053b from the ring at a FIXED
; RATE: the header's total audio bytes over the clip's total ticks, in 8.16
; fixed point. Rate pacing is the only kind that works here: the FPGA's 2 KB
; FIFO drains faster than the codec decodes (docs/vs1053.md). Audio starts on
; frame 0's tick, and the slices are cut along the same timeline.
;
; At the end it returns to the text screen and reports: frames played, LATE
; frames, MIN SLACK, AUDIO UNDERRUN TICKS and FRAME LOAD (the average and
; slowest load, in 60 Hz ticks, against the frame's budget).
; ------------------------------------------------------------------
MMU_WINDOW    = 1               ; assembles sd.read_block_win / read_block_rows

MMU_MEM_CTRL  = $0000
MMU_IO_CTRL   = $0001
STACK_SIZE    = $1fff
START_ADDR    = STACK_SIZE + 1
VARIABLE_ADDR = $8000

; ---- The file format, F256BMV1 (convert.py writes it) ---------------------
; Header (sector 0): +0 "F256BMV1", +8 fps, +9 width / 2 (160), +10 rows
; (176 or 132), +11 BM_TOP, +12 frames (32 bits), +16 sectors a block,
; +23 audio bytes (32 bits), +27 ticks a frame (0: 60 / fps).
; Then one block a frame: 3 audio sectors (2-byte length, MP3 bytes),
; 2 palette sectors (256 x B,G,R,pad), then the pixel sectors.
BM_W_WIDE     = 320                           ; pixels, shown as they are
BM_H_FULL     = 176                           ; --hires: rows, written once
BM_H_132      = 132                           ; --lores: the first of three twice
BM_TOP        = 32                            ; bitmap row of the picture's top
BM_SEC_PAL    = 3                             ; 2: 256 x B,G,R,pad
BM_SEC_PIX    = 5
BM_FULL_SECTORS = BM_SEC_PIX + BM_W_WIDE * BM_H_FULL / 512        ; 115
BM_132_SECTORS  = BM_SEC_PIX + (BM_W_WIDE * BM_H_132 + 511) / 512 ; 88
AUDIO_OFF     = 2                             ; MP3 bytes follow the length
.if BM_W_WIDE * BM_H_FULL % 512 != 0 || BM_TOP + BM_H_FULL > BITMAP_H
    .error "full-height bitmap must fit the screen and whole pixel sectors"
.endif
.if BM_H_132 * 4 != BM_H_FULL * 3 || BM_W_WIDE * 3 != sd.ROWS_GROUP || BM_W_WIDE != sd.ROWS_SKIP
    .error "320x132 must be groups of three stored rows shown as four"
.endif

.weak
ROWS132_DMA   = 1               ; 320x132 row doubling: 1 2D DMA, 0 MVNs
.endweak
; Core2x DMA (tests/e2e/dma_rows2d). It runs only in vertical blank with the
; CPU halted. A copy is right only if it ends inside one blank's slot
; (~18,482 bytes from a frame edge); this one is 14,080, and dma_rows2d
; measured it correct from a frame edge: TICKS 0, all bytes OK.
DMA_CTRL      = $f01f00
DMA_SRC       = $f01f04
DMA_DST       = $f01f08
DMA_WIDTH     = $f01f0c
DMA_HEIGHT    = $f01f0e
DMA_SSTRIDE   = $f01f10
DMA_DSTRIDE   = $f01f12
DMA_ENABLE    = $01
DMA_2D        = $02
DMA_START     = $80

; ---- Audio ring -----------------------------------------------------------
; Bank $01 above irq.SLOT7_SHADOW ($010000-$011FFF). A power of two, so an
; index wraps with a mask. 8 KiB is ~0.5 s at 128 kbps.
RING          = $014000
RING_SIZE     = $2000
RING_MASK     = RING_SIZE - 1
OWE_MAX       = 600                           ; bytes a short tick may carry over
.if (RING >> 16) != ((RING + RING_SIZE - 1) >> 16)
    .error "audio ring must fit in one bank for contiguous MVN copies"
.endif

; ---- Bitmap buffers -------------------------------------------------------
; Clear of DIR_BUF ($020000-$02FFFF), which the menu still needs afterwards.
; Banks $04-$07: inside what the MMU window can map (blocks $08-$3F).
BITMAP_W      = 320
BITMAP_H      = 240
BITMAP_BYTES  = BITMAP_W * BITMAP_H           ; 76,800, $12C00
BMBUF0        = $040000
BMBUF1        = $060000
PAL_STAGE     = $016000                       ; 2 x 1 KiB, above the ring
.if PAL_STAGE < RING + RING_SIZE
    .error "palette stage overlaps the audio ring"
.endif

; ---- The file menu ------------------------------------------------------
DIR_BUF       = $020000                       ; root listing, 64-byte records
DIR_MAX       = $10000                        ; 1,024 records, 16-bit offsets
MAX_FILES     = 200
LIST_TOP      = 3                             ; first list row on screen
LIST_ROWS     = 55                            ; rows 3-57

; ---- Load timing --------------------------------------------------------
IDLE_CYCLES   = 19                            ; one pass of play's wait loop
TICK_CYCLES   = 209874                        ; measured, tests/e2e/cpu_speed
HUNDREDTH     = (TICK_CYCLES + 50) / 100      ; 2,099 cycles

; ---- I/O ----------------------------------------------------------------
MT_CTRL       = $f01300
MT_CURSOR     = $f01301
MSTR_CTRL_0   = $f01000
MSTR_CTRL_1   = $f01001
BKG_B         = $f0100d                       ; background B,G,R
LAYER_CTRL_0  = $f01002
LAYER_CTRL_1  = $f01003
BM0_CTRL      = $f01100                       ; +0 bit 0 enable, +1..3 address
BM1_CTRL      = $f01108
BM2_CTRL      = $f01110
CLUT0         = $f03000                       ; B,G,R,pad
MC0_TEXT      = $01
MC0_GRAPH     = $04
MC0_BITMAP    = $08

*= START_ADDR
.dsection code
*= VARIABLE_ADDR
.dsection variables
; Direct page is VIRTUAL: its labels are assigned here but nothing goes
; into the PGZ, and `start` zeroes $E0-$FF instead. MEASURED 2026-11-20: a
; PGZ whose direct-page segment reaches $00FB drops the firmware's loader
; into the machine monitor when launched from the SD card (music_player
; padded to $FB failed, the same padded past $6000 in code worked), though
; deploy.sh's debug-port load was fine. Every dpage variable starts at
; zero, so clearing is exactly what loading did.
; AUTOPLAY: build with -D AUTOPLAY='"name.vid"' (build.sh play NAME.vid) for a
; player that skips the menu, plays that one file from the card root, and
; plays it again on a key. The name matches the long name, ignoring case.
.weak
AUTOPLAY = ""
.endweak
AUTO = len(AUTOPLAY) > 0

*= $e0
.virtual
.dsection dpage
.endvirtual

; A 32-bit counter += 1, with 16-bit A. The label is local to each
; expansion, so a branch to an anonymous + around a call is not captured.
inc32 .macro addr
    inc \addr
    bne _inc32_done
    inc \addr + 2
_inc32_done
.endmacro

.section code
start
    sei
    clc
    xce
    rep #$30
    .al
    .xl
    ldx #STACK_SIZE
    txs
    lda #0
    tcd
    phk
    plb
    ldx #$1e                   ; zero direct page $E0-$FF: see the .virtual
-   stz $e0,x                  ; dpage section at the top
    dex
    dex
    bpl -

    jsr irq.init_mem
    #all8
    lda MMU_IO_CTRL
    ora #$30
    sta MMU_IO_CTRL
    jsr sd.win_setup           ; the MMU as the window expects it: needed
    jsr irq.install            ; when the firmware launches us (sd_window.asm)
    cli

    jsr video.mode_text_ext
    jsr terminal.home
    jsr kb.init
    jsr joy.init
    #acc8idx16
    ldx #msg_title
    jsr print_z
    jsr terminal.newline

    jsr sd.init
    jsr sd.report
    jsr terminal.newline
    jsr fat.mount
    jsr fat.report
    jsr terminal.newline
    #all8
    lda fat.status
    beq +
    #acc8idx16                 ; X must be 16-bit to hold the address
    ldx #msg_no_card
    jmp fail
+
    jsr scan_files
.if AUTO
    jsr find_autoplay
    bcs _auto
    #acc8idx16
    ldx #msg_auto_missing
    jmp fail
_auto
    jsr play_file              ; returns on a key after it ends: play again
    bra _auto

; sel <- the files[] entry whose long name is AUTOPLAY, ignoring case.
; C=1 found, C=0 not on the card.
find_autoplay
    #all16
    stz sel
_ap_file
    #all16
    lda sel
    cmp nfiles
    bcs _ap_none
    jsr selected_record        ; X = its DIR_BUF offset, 8-bit A
    #acc8idx16                 ; tell the assembler what it returned in
    lda @l DIR_BUF + $35,x     ; name length
    cmp #len(AUTOPLAY)
    bne _ap_next
    ldy #0
-   lda @l DIR_BUF,x
    ora #$20                   ; lower case both sides
    sta tmp
    lda autoplay_name,y
    ora #$20
    cmp tmp
    bne _ap_next
    inx
    iny
    cpy #len(AUTOPLAY)
    bne -
    #all8
    sec
    rts
_ap_next
    #all16
    inc sel
    bra _ap_file
_ap_none
    #all8
    clc
    rts
.else
_menu
    jsr menu                   ; returns when a file has been chosen
    jsr play_file
    bra _menu
.endif

; ------------------------------------------------------------
; Play the chosen file, files[sel], and come back. Any problem is shown and
; waits for a key, so the player always returns to the list.
; ------------------------------------------------------------
play_file
    jsr video.mode_text_ext
    jsr terminal.home
    #acc8idx16
    ldx #msg_title
    jsr print_z
    jsr terminal.newline
    jsr selected_record        ; X = the record's offset in DIR_BUF
    jsr print_name
    jsr terminal.newline

    ; Open by the record's first cluster and size: no second directory walk,
    ; and no long-name matching.
    jsr fat.status_clear
    #acc8idx16
    jsr selected_record
    #all16
    lda @l DIR_BUF + $3c,x
    sta fat.open_clus
    lda @l DIR_BUF + $3e,x
    sta fat.open_clus + 2
    lda @l DIR_BUF + $38,x
    sta fat.open_size
    lda @l DIR_BUF + $3a,x
    sta fat.open_size + 2
    #all8
    jsr fat.stream_open_clus
    bcs +
    #acc8idx16
    ldx #msg_no_file
    jmp show_error
+
    jsr read_header
    bcs +
    #acc8idx16
    ldx #msg_bad_header
    jmp show_error
+
    jsr print_header

    ; Stream the frames as one multi-block read (CMD18) if the file is in one
    ; piece on the card: 361,577 bytes/s against 303,935 with a command per
    ; sector (tests/e2e/sd_speed, 2026-11-19). Otherwise carry on as before.
    ; From here until the end of the file nothing else may touch the card,
    ; and nothing does: the player only streams.
    ;
    ; Named labels, not +/++: this block once said `bra ++`, which landed on
    ; `ldx #msg_slow` and announced every contiguous file as FRAGMENTED,
    ; while the report at the end (which reads fast_mode) said ONE PIECE.
    jsr fat.stream_fast
    #all8
    stz fast_mode
    bcc _pf_not_fast
    inc fast_mode
    #acc8idx16
    ldx #msg_fast
    bra _pf_say_mode
_pf_not_fast
    lda fat.status
    beq _pf_fragmented
    #acc8idx16
    ldx #msg_fast_err
    jmp show_error
_pf_fragmented
    #acc8idx16
    ldx #msg_slow
_pf_say_mode
    jsr print_z
    jsr terminal.newline

    jsr audio_quota

    jsr vs1053.init
    bcs +
    jsr fat.stream_stop
    #acc8idx16
    ldx #msg_no_codec
    jmp show_error
+
    ; A moment to read the screen before it goes.
    #all8
    lda #90
    jsr wait_ticks

    jsr setup_video
    jsr play
    ; Every exit, including a short file or a failed read, must release the
    ; stream and its direct destination before another header is read.
    #all8
    stz audio_armed
    stz audio_on
    stz fat.into
    jsr fat.stream_stop
    jsr vs1053.stop
    jsr report
    #acc8idx16
    ldx #msg_back
    jsr print_z
    jsr terminal.newline
    jsr wait_key
    rts

; X = message: show it under whatever is on screen, wait for a key, and
; return from play_file to the list.
show_error
    jsr print_z
    jsr terminal.newline
    #acc8idx16
    ldx #msg_back
    jsr print_z
    jsr terminal.newline
    jsr wait_key
    rts

; ------------------------------------------------------------
; List the root directory and keep every .vid file: their record offsets go
; in files[], nfiles of them. Folders, volume labels and names starting with
; '.' (macOS leaves "._name" files on cards) are skipped.
; ------------------------------------------------------------
scan_files
    #all8
    lda #<DIR_BUF
    sta fat.load_addr
    lda #>DIR_BUF
    sta fat.load_addr + 1
    lda #`DIR_BUF
    sta fat.load_addr + 2
    #all16
    lda #DIR_MAX & $ffff
    sta fat.load_max
    lda #DIR_MAX >> 16
    sta fat.load_max + 2
    stz nfiles
    stz sel
    stz first_shown
    jsr fat.status_clear
    jsr fat.dir_load
    bcs +
    #all8
    rts                        ; nothing listed: the menu says so
+
    #all16
    lda fat.dir_count
    bne +
    jmp _sf_done
+   sta count
    ldx #0
_sf_record
    #acc8idx16
    lda @l DIR_BUF + $36,x     ; attributes
    and #$18                   ; folder or volume label
    bne _sf_next
    lda @l DIR_BUF,x
    cmp #'.'
    beq _sf_next
    lda @l DIR_BUF + $35,x     ; name length
    cmp #5                     ; at least "x.vid"
    bcc _sf_next
    #all16
    and #$00ff
    sta tmp
    txa
    clc
    adc tmp                    ; X + length = just past the name
    tay
    #acc8idx16
    phx
    tyx
    lda @l DIR_BUF - 4,x
    cmp #'.'
    bne _sf_not
    lda @l DIR_BUF - 3,x
    ora #$20                   ; lower case
    cmp #'v'
    bne _sf_not
    lda @l DIR_BUF - 2,x
    ora #$20
    cmp #'i'
    bne _sf_not
    lda @l DIR_BUF - 1,x
    ora #$20
    cmp #'d'
    bne _sf_not
    plx
    #all16
    lda nfiles
    cmp #MAX_FILES
    bcs _sf_done               ; the list is full
    asl
    tay
    txa
    sta files,y
    inc nfiles
    bra _sf_next
_sf_not
    plx
_sf_next
    #all16
    txa
    clc
    adc #64
    tax
    dec count
    bne _sf_record
_sf_done
    #all8
    rts

; X (16-bit) <- the DIR_BUF offset of files[sel]. Returns with 8-bit A and
; 16-bit X: #all8 here would cut X to its low byte.
selected_record
    #all16
    lda sel
    asl
    tay
    lda files,y
    tax
    #acc8idx16
    rts

; Print the record at DIR_BUF + X through the terminal: its long name.
print_name
    #acc8idx16
    lda @l DIR_BUF + $35,x
    sta name_left
    beq +
-   lda @l DIR_BUF,x
    jsr terminal.write
    inx
    dec name_left
    bne -
+   #all8
    rts

; ------------------------------------------------------------
; The menu: show the .vid files, move with W/S or the stick, Return or fire
; to choose. Returns with `sel` chosen. With no files it says how to make one
; and rescans the card on any key.
; ------------------------------------------------------------
menu
    jsr video.mode_text_ext
_menu_draw
    jsr draw_menu
    #all16
    lda nfiles
    bne _menu_keys
    jsr wait_key               ; no files: rescan when asked
    jsr scan_files
    bra _menu_draw
_menu_keys
    jsr wait_key
    #all8                      ; wait_key returns 8-bit; tell the assembler too
    cmp #KEY_RETURN
    beq _menu_go
    cmp #KEY_UP
    beq _menu_up
    cmp #KEY_DOWN
    bne _menu_keys
    #all16                     ; down
    lda sel
    inc a
    cmp nfiles
    bcs _menu_keys
    sta sel
    sec
    sbc first_shown
    cmp #LIST_ROWS
    bcc _menu_draw
    inc first_shown
    bra _menu_draw
_menu_up
    #all16
    lda sel
    beq _menu_keys
    dec sel
    lda sel
    cmp first_shown
    bcs _menu_draw
    sta first_shown
    bra _menu_draw
_menu_go
    #all8
    rts

draw_menu
    jsr screen.clear
    #all8
    lda #0
    jsr screen.row_start
    #acc8idx16
    ldx #msg_title
    jsr screen.put_string
    #all8
    lda #1
    jsr screen.row_start
    #acc8idx16
    ldx #msg_help
    jsr screen.put_string
    #all16
    lda nfiles
    bne +
    #all8
    lda #LIST_TOP
    jsr screen.row_start
    #acc8idx16
    ldx #msg_none
    jsr screen.put_string
    #all8
    lda #LIST_TOP + 2
    jsr screen.row_start
    #acc8idx16
    ldx #msg_none2
    jsr screen.put_string
    #all8
    rts
+
    ; rows LIST_TOP .. : files[top] onwards
    #all16
    stz row
_dm_row
    #all16
    lda first_shown
    clc
    adc row
    cmp nfiles
    bcs _dm_bar
    asl
    tay
    lda files,y
    sta rec
    #all8
    lda row
    clc
    adc #LIST_TOP
    jsr screen.row_start
    lda #' '
    jsr screen.put_char
    jsr screen.put_char
    #acc8idx16
    ldx rec
    lda @l DIR_BUF + $35,x
    sta name_left
    beq _dm_next
-   lda @l DIR_BUF,x
    jsr screen.put_char
    inx
    dec name_left
    bne -
_dm_next
    #all16
    inc row
    lda row
    cmp #LIST_ROWS
    bcc _dm_row
_dm_bar
    #all8
    lda sel                    ; the selection bar
    sec
    sbc first_shown
    clc
    adc #LIST_TOP
    jsr screen.row_highlight
    rts

; Wait for a key from the keyboard or either joystick. Returns it in A
; (8-bit). Polls once a frame.
wait_key
    #all8
    jsr kb.clear_buffer
    jsr joy.clear_buffer
_wk
    #all8
    lda irq.sof_counter
-   cmp irq.sof_counter
    beq -
    jsr get_key
    bcc _wk
    rts

; One poll of both devices: C=1 and A = key code, or C=0.
get_key
    #all8
    jsr kb.handle
    #all8
    jsr joy.handle
    #all8
    jsr kb.getkey
    bcs +
    jsr joy.getkey
+   rts


; ------------------------------------------------------------
; Read sector 0 and check it is a file this player understands: F256BMV1,
; 320 wide, at BM_TOP, 176 rows (--hires) or 132 (--lores). Sets lores,
; blk_sectors, frames, fps and tpf (ticks per frame). C=1 OK.
; ------------------------------------------------------------
read_header
    #all8
    jsr fat.stream_next
    bcs +
    jmp _rh_bad
+   #acc8idx16
    ldx #0
-   lda sd.sector,x
    cmp magic_bm,x
    bne _rh_bad_near
    inx
    cpx #8
    bne -
    lda sd.sector + 11
    cmp #BM_TOP
    bne _rh_bad_near
    lda sd.sector + 9          ; width / 2: 320 does not fit a byte
    cmp #BM_W_WIDE / 2
    bne _rh_bad_near
    stz lores
    lda sd.sector + 10
    cmp #BM_H_132
    beq _rh_132
    cmp #BM_H_FULL
    bne _rh_bad_near
    lda #BM_FULL_SECTORS
    bra _rh_sectors
_rh_132
    inc lores
    lda #BM_132_SECTORS
_rh_sectors
    cmp sd.sector + 16
    bne _rh_bad_near
    sta blk_sectors
    bra _rh_fps
_rh_bad_near
    jmp _rh_bad
_rh_fps

    ; tpf from header +27 if the file gives it, else 60 / fps, and then fps
    ; must divide 60.
    lda sd.sector + 8
    sta fps
    beq _rh_bad
    stz tpf + 1
    lda sd.sector + 27
    beq +
    sta tpf
    bra _rh_tpf
+   stz tpf
    lda #60
-   cmp fps
    bcc +
    sec
    sbc fps
    inc tpf
    bra -
+   cmp #0
    bne _rh_bad                ; a remainder: fps does not divide 60
_rh_tpf

    ; Frame count, audio total and their duration are all 32 bits.
    #all16
    lda sd.sector + 23
    sta audio_total
    lda sd.sector + 25         ; bytes 25-26; +27 is tpf
    sta audio_total + 2
    lda sd.sector + 12
    sta frames
    lda sd.sector + 14
    sta frames + 2
    ora frames
    beq _rh_bad16
    ; audio_quota divides by this duration. Reject a 32-bit overflow here
    ; instead of letting a malformed file wrap its denominator.
    stz total_ticks
    stz total_ticks + 2
    ldx tpf
_rh_duration
    lda total_ticks
    clc
    adc frames
    sta total_ticks
    lda total_ticks + 2
    adc frames + 2
    sta total_ticks + 2
    bcs _rh_bad16
    dex
    bne _rh_duration          ; nonzero: both frames and tpf are positive
    #all8
    sec
    rts
_rh_bad16
    #all8
_rh_bad
    #all8
    clc
    rts

; FRAMES n AT f FPS, 320xH, EVERY t TICKS -- from the header read_header
; accepted.
print_header
    #acc8idx16
    ldx #msg_frames
    jsr print_z
    #acc8idx16
    ldx #frames
    jsr report_u32
    #acc8idx16
    ldx #msg_at
    jsr print_z
    #all16
    lda fps
    and #$00ff
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_fps
    jsr print_z
    ldx #msg_mode_hires
    lda lores
    beq +
    ldx #msg_mode_lores
+   jsr print_z
    ldx #msg_every
    jsr print_z
    #all16
    lda tpf
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_ticks_short
    jsr print_z
    jsr terminal.newline
    #all8
    rts

; ------------------------------------------------------------
; The audio quota per 60 Hz tick, 8.16 fixed point:
;   (audio_total << 16) / (frames * tpf)  ->  q_int . q_frac
; read_header validates the nonzero 32-bit denominator. The fraction
; accumulates in vsync_irq to keep pacing aligned over the whole clip. It
; rounds down by under 1/65536 byte a tick: ~7 bytes over two hours, where
; 8.8 would have lost up to ~1.7 KB, most of the codec's 2 KB FIFO.
; ------------------------------------------------------------
audio_quota
    #all16
    stz ld_n                   ; ld_n = audio_total << 16, 48 bits
    lda audio_total
    sta ld_n + 2
    lda audio_total + 2
    sta ld_n + 4
    lda total_ticks            ; validated once by read_header
    sta ld_d
    lda total_ticks + 2
    sta ld_d + 2
    jsr udiv48
    lda ld_n + 4               ; 65,536+ bytes a tick: no real file, but
    beq +                      ; never let it wrap to a small quota
    lda #$ffff
    sta ld_n
    sta ld_n + 2
+   lda ld_n
    sta q_frac
    lda ld_n + 2
    sta q_int
    #all8
    rts


; ------------------------------------------------------------
; Blank both framebuffers, take over the screen, empty the audio ring, and
; install the flip handler. Buffer 1 is shown first (blank), so frame 0
; loads into buffer 0 unseen.
; ------------------------------------------------------------
setup_video
    jsr setup_bitmap
    #all16
    stz ring_r
    stz ring_w
    stz owe
    stz underruns
    stz underruns + 2
    stz overflows
    stz overflows + 2
    stz audio_put
    stz audio_put + 2
    stz audio_sent
    stz audio_sent + 2
    lda #$ffff
    sta slice_min
    stz slice_max
    stz frac_acc
    #all8
    stz audio_on
    stz audio_armed
    stz audio_eof

    ; Replace irq.sof_irq with one that also flips buffers in vertical
    ; blank. irq.install has already masked everything but SOF.
    sei
    lda #<vsync_irq
    sta irq.VEC_IRQ
    lda #>vsync_irq
    sta irq.VEC_IRQ + 1
    stz flip_pending
    stz dma_req
    cli
    rts

; ------------------------------------------------------------
; BITMAP: blank both framebuffers, show buffer 1 (blank) on bitmap 0 alone.
; Leaves A/X/Y 8-bit.
; ------------------------------------------------------------
setup_bitmap
    #all8
    lda #0
    sta @l MT_CTRL             ; memory text off
    sta @l MSTR_CTRL_0         ; the whole display off while it is rebuilt
    sta @l BM0_CTRL
    sta @l BM1_CTRL            ; a previous program may have left these on
    sta @l BM2_CTRL
    sta @l BKG_B               ; index 0 is transparent: the bars show this
    sta @l BKG_B + 1
    sta @l BKG_B + 2
    sta @l MT_CURSOR
    sta @l video.BRDR_CTRL
    sta @l LAYER_CTRL_0        ; layer 0 <- bitmap 0
    sta @l LAYER_CTRL_1

    #all16                     ; both framebuffers to index 0
    lda #0
    tax
-   sta @l BMBUF0,x
    sta @l BMBUF1,x
    inx
    inx
    bne -                      ; the first 64 KiB of each
-   sta @l BMBUF0 + $10000,x
    sta @l BMBUF1 + $10000,x
    inx
    inx
    cpx #BITMAP_BYTES - $10000
    bne -

    #all8
    ldx #1
    jsr set_bm_addr
    lda #$01                   ; enable, CLUT 0
    sta @l BM0_CTRL
    lda @l MSTR_CTRL_1         ; 60 Hz; memory text and its overlay off
    and #$3e
    sta @l MSTR_CTRL_1
    lda #MC0_GRAPH | MC0_BITMAP
    sta @l MSTR_CTRL_0
    rts

; X (8-bit) = buffer: bitmap 0 shows it.
set_bm_addr
    #all8
    lda bm_table + 0,x
    sta @l BM0_CTRL + 1
    lda bm_table + 2,x
    sta @l BM0_CTRL + 2
    lda bm_table + 4,x
    sta @l BM0_CTRL + 3
    rts

; The flip, BITMAP: X (8-bit) = buffer. Show it, and its palette with it.
; Runs in vsync_irq. The MVN changes DBR, so it is saved around it.
flip_bm
    jsr set_bm_addr
    #all16
    txa                        ; X's high byte is 0 after an 8-bit run
    xba
    asl
    asl                        ; buf * 1024
    clc
    adc #<>PAL_STAGE
    tax
    ldy #<>CLUT0
    lda #1023
    phb
    mvn #`PAL_STAGE, #`CLUT0
    plb
    #all8
    rts

bm_table
    .byte <BMBUF0, <BMBUF1
    .byte >BMBUF0, >BMBUF1
    .byte `BMBUF0, `BMBUF1

; ------------------------------------------------------------
; SOF handler: irq.sof_irq's job (acknowledge, count) plus the DMA start, the
; flip and the audio feed. Runs at the start of vertical blank, so the new
; bitmap address takes effect on a frame boundary.
; ------------------------------------------------------------
vsync_irq
    ; 16-bit FIRST, so A, X and Y are saved whole whatever the interrupted
    ; code's widths were. An 8-bit pha would lose the hidden B byte, which
    ; this handler then overwrites (lda #0) -- and code that builds a word
    ; with xba in 8-bit mode would resume with it corrupted. rti restores
    ; the interrupted P itself.
    #all16
    pha
    phx
    phy
    php
    phb
    phd
    #all16
    lda #0
    tcd
    #all8
    phk
    plb

    lda @l irq.INT_PENDING0
    and #irq.SOF_BIT
    beq _vi_done
    lda #irq.SOF_BIT
    sta @l irq.INT_PENDING0
    inc irq.sof_counter
    #all16
    #inc32 ticks               ; play's pacing reads only the low word
    #all8
    lda dma_req                ; 320x132: start the row copy at the frame
    beq +                      ; edge, so it ends in this blank -- before
    lda #DMA_ENABLE | DMA_2D | DMA_START  ; any flip below shows it
    sta @l DMA_CTRL
    stz dma_req
+   lda flip_pending
    beq _vi_audio
    #all16
    lda ticks
    sec
    sbc flip_at
    #all8
    bmi _vi_audio              ; not due yet
    beq _vi_flip               ; zero is on time at the actual SOF
    #all16
    #inc32 late                ; count once when the frame really displays
    #all8
_vi_flip
    ldx flip_buf
    jsr flip_bm
    stz flip_pending

_vi_audio
    jsr feed_audio
_vi_done
    pld
    plb
    plp
    ply
    plx
    pla
    rti

; ------------------------------------------------------------
; Audio: send this tick's quota from the ring to the VS1053b. Called by
; vsync_irq once a tick, with DP = 0 and DBR = the program bank.
; ------------------------------------------------------------
feed_audio
    #all8
    lda audio_on
    bne _va_feed
    lda audio_armed            ; armed by play once T0 is known
    beq _fa_quit
    #all16
    lda ticks
    sec
    sbc t0
    #all8
    bmi _fa_quit               ; frame 0 not due yet
    lda #1
    sta audio_on
    stz audio_armed
    bra _va_feed
_fa_quit
    rts                        ; still 8-bit: nothing to send yet
_va_feed
    ; want = q_int + carry out of the fraction + what earlier ticks owe
    #all16
    lda frac_acc
    clc
    adc q_frac
    sta frac_acc
    lda q_int
    adc #0
    clc
    adc owe
    sta want
    lda ring_w                 ; available = (w - r) & mask
    sec
    sbc ring_r
    and #RING_MASK
    cmp want
    bcc _va_short
    lda want
    sta send
    stz owe
    bra _va_send
_va_short
    sta send                   ; everything there is
    lda audio_eof
    and #$00ff
    bne +                      ; the end of the clip, not a starved tick
    #inc32 underruns
+   lda want
    sec
    sbc send
    cmp #OWE_MAX
    bcc +
    lda #OWE_MAX
+   sta owe
_va_send
    lda send
    beq _fa_done
    ; Split at the ring boundary once, rather than testing X for wrap on
    ; every byte. send is at most the available ring contents (< RING_SIZE).
    lda ring_r
    clc
    adc send
    cmp #RING_SIZE
    bcc _va_one_run
    sec
    sbc #RING_SIZE
    sta feed_left             ; bytes to send after wrapping to offset 0
    lda #RING_SIZE
    sec
    sbc ring_r
    tay
    bra _va_first
_va_one_run
    stz feed_left
    ldy send
_va_first
    ldx ring_r
    #acc8idx16
-   lda @l RING,x
    sta @l vs1053.FIFO_DATA
    inx
    dey
    bne -
    #all16
    txa
    and #RING_MASK
    tax
    ldy feed_left
    beq _va_published
    #acc8idx16
-   lda @l RING,x
    sta @l vs1053.FIFO_DATA
    inx
    dey
    bne -
_va_published
    #all16
    stx ring_r
    lda audio_sent
    clc
    adc send
    sta audio_sent
    lda audio_sent + 2
    adc #0
    sta audio_sent + 2
_fa_done
    #all8
    rts


; ------------------------------------------------------------
; Play every frame.
; ------------------------------------------------------------
play
    #all8
    stz stopped
    stz playback_failed
    stz back                   ; setup_video shows buffer 1: frame 0 -> 0
    #all16
    stz frame
    stz frame + 2
    stz late
    stz late + 2
    ; Not $7FFF: slack - min_slack is a signed compare and would overflow for
    ; a negative slack, hiding exactly the late frames. Slack never exceeds a
    ; few ticks.
    lda #1000
    sta min_slack
    lda #$ffff                 ; load timing: see the wait loop below
    sta min_idle
    stz idle_sum
    stz idle_sum + 2
    stz idle_sum + 4
    stz meas_count
    stz meas_count + 2

_frame
    ; Wait until the previous frame's flip has happened: until then, this
    ; frame's buffer is still on screen.
    ;
    ; The wait is also the instrument. Each pass is exactly IDLE_CYCLES (inc
    ; abs 8, lda abs 5, and # 3, bne taken 3, all 16-bit, native mode), so
    ; `idle` passes is the time the previous frame left spare, to within one
    ; pass; time stolen by the interrupt is simply not counted as idle. A
    ; frame's load time is then its budget, tpf ticks, minus that.
    ;
    ; This wait follows frame - 1's load. Frame 0 has no full budget -- the
    ; clock starts once it is loaded -- so measuring starts at frame 2's wait,
    ; which times frame 1.
    #all16
    stz idle
_wait_flip
    inc idle
    lda flip_pending
    and #$00ff
    bne _wait_flip

    lda frame + 2              ; frame >= 2, in 32 bits
    bne +
    lda frame
    cmp #2
    bcc _no_measure
+
    #inc32 meas_count
    lda idle
    cmp min_idle
    bcs +
    sta min_idle               ; the least spare time = the slowest load
+   lda idle
    clc
    adc idle_sum
    sta idle_sum
    lda idle_sum + 2
    adc #0
    sta idle_sum + 2
    lda idle_sum + 4           ; 48 bits: two hours of 4-tick budgets can
    adc #0                     ; pass 2^32 passes
    sta idle_sum + 4
_no_measure

    #all8
    lda back                   ; the hidden buffer
    sta buf
    jsr load_frame
    bcs _frame_loaded
    #all8
    lda #1
    sta playback_failed
    #all16
    stz elapsed
    stz elapsed + 2
    lda frame
    ora frame + 2
    beq +
    jsr set_elapsed
+
    #all8
    rts                        ; read error or end of file: stop
_frame_loaded
    ; Frame 0 is loaded: start the clock one tick from now, and arm the
    ; audio to start on the same tick.
    #all16
    lda frame
    ora frame + 2              ; frame 0 only
    bne +
    php
    sei                        ; ticks and ticks + 2 from the same tick
    lda ticks
    clc
    adc #1
    sta t0
    lda ticks + 2
    adc #0
    sta t0 + 2
    plp
    #all8
    lda #1
    sta audio_armed
+
    #all16
    jsr calc_due
    sta due

    ; slack measures load completion. Presentation lateness is counted
    ; separately by vsync_irq, including a missed SOF when slack was zero.
    sec
    sbc ticks
    sta slack
    lda slack
    sec
    sbc min_slack
    bpl +                      ; values are small: no overflow
    lda slack
    sta min_slack
+
    lda due
    sta flip_at
    #all8
    lda buf
    sta flip_buf
    lda #1
    sta flip_pending           ; last: the ISR reads flip_at/flip_buf after this
    lda back
    eor #1
    sta back

    #all16
    #inc32 frame
    lda frame
    cmp frames
    bne +
    lda frame + 2
    cmp frames + 2
    beq _play_complete
+
    #all8
    jsr get_key                ; Return / Backspace (fire / button 2) stops
    bcc _no_stop
    cmp #KEY_RETURN
    beq _stopped
    cmp #KEY_BACKSPACE
    beq _stopped
_no_stop
    jmp _frame
_play_complete

    ; Every audio byte is in the ring: a short tick from here on is the
    ; end of the clip, not an underrun.
    #all8
    lda #1
    sta audio_eof

    ; Let the last flip happen and the last frame show for its full time.
-   lda flip_pending
    bne -
    #all16
    jsr set_elapsed

    ; Let the ring empty, give the codec half a second to play what it
    ; holds, then stop it cleanly.
-   lda ring_r
    cmp ring_w
    bne -
    #all8
    lda #30
    jsr wait_ticks
    stz audio_on
    rts

    ; Stopped by the user: end the CMD18 so the card is free, silence the
    ; codec, and let the report say so.
_stopped
    #all8
    lda #1
    sta stopped
    stz audio_armed
    stz audio_on
    jsr fat.stream_stop
-   lda flip_pending           ; let a frame already due finish its flip
    bne -
    #all16
    jsr set_elapsed
    #all8
    rts

; elapsed (32 bits) <- ticks - t0. Interrupts off for the read, so the two
; words of ticks are from one tick. Called with 16-bit A.
set_elapsed
    php
    sei
    lda ticks
    sec
    sbc t0
    sta elapsed
    lda ticks + 2
    sbc t0 + 2
    sta elapsed + 2
    plp
    rts

; A (16-bit) <- t0 + frame * tpf, the tick frame is due, modulo 65,536:
; only frame's low word matters, and every user compares by signed
; difference, which survives the wrap. Uses div_n and X.
calc_due
    #all16
    lda frame
    sta div_n
    lda #0
    ldx tpf
-   clc
    adc div_n
    dex
    bne -
    clc
    adc t0
    rts


; ------------------------------------------------------------
; Read one frame block into buffer `buf`. C=1 OK.
;   sectors 0-2  audio: into sd.sector, then put_audio copies it to the ring
;   sectors 3-4  palette: streamed into PAL_STAGE[buf] (fat.into = 1)
;   sectors 5-   pixels: straight into framebuffer `buf` through the MMU
;                window (aim_bm_pix picks INTO_WINDOW or INTO_ROWS)
; --lores then programs the DMA that fills the rows the reader skipped.
; ------------------------------------------------------------
load_frame
    #all8
    stz sec_k
    stz fat.into
_lf_audio
    jsr fat.stream_next
    bcc _lf_fail
    jsr put_audio
    inc sec_k
    lda sec_k
    cmp #BM_SEC_PAL
    bne _lf_audio

    jsr aim_bm_pal
_lf_palette
    jsr fat.stream_next
    bcc _lf_fail
    inc sec_k
    lda sec_k
    cmp #BM_SEC_PIX
    bne _lf_palette

    jsr aim_bm_pix
_lf_pixels
    jsr fat.stream_next
    bcc _lf_fail
    inc sec_k
    lda sec_k
    cmp blk_sectors
    bne _lf_pixels
    stz fat.into               ; leave stream_next's default as found
    lda lores
    beq +
.if ROWS132_DMA
    jsr dma_132_rows           ; 320x132: the rows the reader skipped
.else
    jsr fill_132_rows
.endif
+   #all8
    sec
    rts
_lf_fail
    #all8
    stz fat.into
    clc
    rts

aim_bm_pal                     ; PAL_STAGE + buf * 1024
    #all16
    lda buf
    and #$0001
    xba
    asl
    asl
    clc
    adc #<>PAL_STAGE
    sta sd.dest
    #all8
    lda #`PAL_STAGE
    sta sd.dest + 2
    lda #1
    sta fat.into
    rts

aim_bm_pix                     ; framebuffer `buf`, the picture's top row
    #all8
    ldx buf
    lda bm_table + 4,x         ; both buffers start on a bank boundary
    sta sd.dest + 2
    lda lores
    bne _aim_bm_132
    #all16
    lda #BM_TOP * BITMAP_W
    sta sd.dest
    #all8
    lda #fat.INTO_WINDOW       ; 320x176: direct, through the MMU window
    sta fat.into
    rts
_aim_bm_132                    ; 320x132: start at display row 1; row 0,
    #all16                     ; like every 4k, is dma_132_rows' copy
    lda #BM_TOP * BITMAP_W + BM_W_WIDE
    sta sd.dest
    #all8
    lda #sd.ROWS_CHUNKS
    sta sd.rw_left
    lda #fat.INTO_ROWS
    sta fat.into
    rts

; 320x132: program the 2D DMA copy of display row 4k+1 onto 4k for all
; 44 groups of buffer `buf`, and ask vsync_irq to start it at the next frame
; edge. The previous copy is long done: it started at an SOF before this
; frame's pixels could be written (they wait for the previous flip) and
; ran inside that blank. ENABLE and the mode go in first, as dma_rows2d.
dma_132_rows
    #all8
    lda #0
    sta @l DMA_CTRL
    lda #DMA_ENABLE | DMA_2D
    sta @l DMA_CTRL
    ldx buf
    lda bm_table + 4,x
    sta @l DMA_SRC + 2
    sta @l DMA_DST + 2
    lda #<(BM_TOP * BITMAP_W + BM_W_WIDE)
    sta @l DMA_SRC
    lda #>(BM_TOP * BITMAP_W + BM_W_WIDE)
    sta @l DMA_SRC + 1
    lda #<(BM_TOP * BITMAP_W)
    sta @l DMA_DST
    lda #>(BM_TOP * BITMAP_W)
    sta @l DMA_DST + 1
    lda #<BM_W_WIDE
    sta @l DMA_WIDTH
    lda #>BM_W_WIDE
    sta @l DMA_WIDTH + 1
    lda #<(BM_H_132 / 3)
    sta @l DMA_HEIGHT
    lda #>(BM_H_132 / 3)
    sta @l DMA_HEIGHT + 1
    lda #<(4 * BM_W_WIDE)
    sta @l DMA_SSTRIDE
    sta @l DMA_DSTRIDE
    lda #>(4 * BM_W_WIDE)
    sta @l DMA_SSTRIDE + 1
    sta @l DMA_DSTRIDE + 1
    lda #1
    sta dma_req                ; last: vsync_irq starts it
    rts
.if BM_TOP * BITMAP_W + BM_W_WIDE > $ffff || BITMAP_W != BM_W_WIDE
    .error "dma_132_rows: the copy must start in the buffer's first bank"
.endif

; 320x132: read_block_rows left display row 4k of every group untouched;
; copy row 4k+1 (the same stored row) onto it, 44 times. MVN, 7 cycles a
; byte: ~0.5 ticks a frame (not measured). A copy is split where the source
; or destination crosses a bank: only the last group's does, at $x0FF00.
; IRQs stay on; vsync_irq saves DBR around its own work.
fill_132_rows
    #all8
    ldx buf
    lda bm_table + 4,x
    sta f132_dst + 2
    #all16
    lda #BM_TOP * BITMAP_W
    sta f132_dst
    #all8
    lda #BM_H_132 / 3
    sta f132_left
_f132_row
    #all16
    lda f132_dst               ; source: the next display row
    clc
    adc #BM_W_WIDE
    sta f132_src
    lda #BM_W_WIDE
    sta f132_rem
    #all8
    lda f132_dst + 2
    adc #0
    sta f132_src + 2
_f132_piece
    #all16
    lda f132_rem
    dec a
    sta f132_cnt               ; count - 1, what MVN wants...
    lda f132_src
    eor #$ffff                 ; ...bounded by the bytes left in each bank
    cmp f132_cnt
    bcs +
    sta f132_cnt
+   lda f132_dst
    eor #$ffff
    cmp f132_cnt
    bcs +
    sta f132_cnt
+   #all8
    lda f132_dst + 2
    sta _f132_mvn + 1          ; MVN encodes dest bank first, then source
    lda f132_src + 2
    sta _f132_mvn + 2
    #all16
    lda f132_cnt
    ldx f132_src
    ldy f132_dst
    phb
_f132_mvn
    mvn #0, #0                 ; both banks patched above
    plb
    lda f132_cnt
    inc a
    sta f132_cnt               ; bytes moved
    clc
    adc f132_src
    sta f132_src
    #all8
    lda f132_src + 2
    adc #0
    sta f132_src + 2
    #all16
    lda f132_cnt
    clc
    adc f132_dst
    sta f132_dst
    #all8
    lda f132_dst + 2
    adc #0
    sta f132_dst + 2
    #all16
    lda f132_rem
    sec
    sbc f132_cnt
    sta f132_rem
    bne _f132_piece
    lda f132_dst               ; dst is now row 4k+1: row 4k+4 is 3 on
    clc
    adc #3 * BM_W_WIDE
    sta f132_dst
    #all8
    lda f132_dst + 2
    adc #0
    sta f132_dst + 2
    dec f132_left
    beq +
    jmp _f132_row
+   rts

; Audio sector 0-2 -> the ring. Sector 0 starts with the slice's 2-byte
; length; the slice then runs on through sectors 1 and 2 as needed. The
; whole slice is checked for room once, at sector 0, and dropped (counted in
; overflows) if it would not fit -- which a ring this size never should.
put_audio
    #all16
    lda sec_k
    bne _pa_more
    lda sd.sector
    sta a_left
    cmp slice_min
    bcs +
    sta slice_min
+   cmp slice_max
    bcc +
    sta slice_max
+
    lda ring_r                 ; free = (r - w - 1) & mask
    clc
    sbc ring_w
    and #RING_MASK
    cmp a_left
    bcs +
    #inc32 overflows
    stz a_left
    #all8
    rts
+
    #all16                     ; arrived 16-bit; resync the assembler too
    ldx #AUDIO_OFF             ; the data follows the length
    bra _pa_copy
_pa_more
    ldx #0
_pa_copy
    ; this sector's share: min(a_left, 512 - X)
    stx tmp
    lda #512
    sec
    sbc tmp
    cmp a_left
    bcc +
    lda a_left
+   sta count
    lda a_left
    sec
    sbc count
    sta a_left
    lda count
    beq _pa_done
    clc
    adc audio_put
    sta audio_put
    lda audio_put + 2
    adc #0
    sta audio_put + 2
    lda count
    clc
    adc tmp
    sta a_end                  ; copy sd.sector[X .. a_end)
    ; Split at the ring boundary. Each contiguous run can use MVN instead
    ; of a byte copy loop. Publish ring_w only after both runs finish, so
    ; the ISR cannot consume a partially copied slice. MVN is interruptible;
    ; vsync_irq preserves its A/X/Y widths and temporarily changed DBR.
    lda #RING_SIZE
    sec
    sbc ring_w
    cmp count
    bcc +
    lda count
+   sta count                 ; first run's length, always nonzero
    lda tmp
    clc
    adc #<>sd.sector
    tax
    lda ring_w
    clc
    adc #<>RING
    tay
    lda count
    dec a
    phb
    mvn #`sd.sector, #`RING
    plb
    txa
    sec
    sbc #<>sd.sector
    tax                       ; source offset after the first run
    tya
    sec
    sbc #<>RING
    and #RING_MASK
    tay
    cpx a_end
    beq _pa_published
    stx tmp
    txa
    clc
    adc #<>sd.sector
    tax
    ldy #<>RING
    lda a_end
    sec
    sbc tmp
    dec a
    phb
    mvn #`sd.sector, #`RING
    plb
    tya
    sec
    sbc #<>RING
    tay
_pa_published
    sty ring_w                 ; one 16-bit store: the ISR sees it whole
_pa_done
    #all8
    rts

; ------------------------------------------------------------
; Back to the normal text screen, and say how it went.
; ------------------------------------------------------------
report
    ; irq.sof_irq back, so the terminal's own vblank work runs again.
    #all8
    sei
    lda #<irq.sof_irq
    sta irq.VEC_IRQ
    lda #>irq.sof_irq
    sta irq.VEC_IRQ + 1
    cli
    ; Graphics off: mode_text_ext only ORs text in, and would leave a
    ; bitmap showing under it.
    lda #0
    sta @l BM0_CTRL
    lda #MC0_TEXT
    sta @l MSTR_CTRL_0
    jsr video.mode_text_ext
    jsr terminal.home

    #acc8idx16
    ldx #msg_done
    lda stopped
    beq +
    ldx #msg_stopped
+   lda playback_failed
    beq +
    ldx #msg_read_error
+   jsr print_z
    jsr terminal.newline
    lda playback_failed
    beq _no_sd_why
    ; Which SD step failed: fat.sn_fail 1 = a CMD18 block, 2 = the CMD12
    ; after the file's last sector; sd.stop_why 1 no R1, 2 R1 nonzero,
    ; 3 busy timeout; then that R1 and fat.status.
    ldx #msg_sd_why
    jsr print_z
    lda fat.sn_fail
    jsr print_byte_dec
    ldx #msg_stop_why
    jsr print_z
    lda sd.stop_why
    jsr print_byte_dec
    ldx #msg_stop_r1
    jsr print_z
    lda sd.stop_r1
    jsr print_byte_dec
    ldx #msg_fat_status
    jsr print_z
    lda fat.status
    jsr print_byte_dec
    jsr terminal.newline
_no_sd_why
    #acc8idx16

    ldx #msg_slow              ; how the card was read
    lda fast_mode
    beq +
    ldx #msg_fast
+   jsr print_z
    jsr terminal.newline

    #acc8idx16
    ldx #msg_played
    jsr print_z
    #acc8idx16
    ldx #frame
    jsr report_u32
    #acc8idx16
    ldx #msg_of
    jsr print_z
    #acc8idx16
    ldx #frames
    jsr report_u32
    jsr terminal.newline

    #acc8idx16
    ldx #msg_late
    jsr print_z
    #acc8idx16
    ldx #late
    jsr report_u32
    jsr terminal.newline

    #acc8idx16
    ldx #msg_slack
    jsr print_z
    #all16
    lda min_slack
    bpl +
    #all8
    lda #'-'
    jsr terminal.write
    #all16
    lda min_slack
    eor #$ffff
    inc a
+   sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_ticks
    jsr print_z
    jsr terminal.newline

    #acc8idx16
    ldx #msg_underruns
    jsr print_z
    #acc8idx16
    ldx #underruns
    jsr report_u32
    #acc8idx16
    ldx #msg_overflows
    jsr print_z
    #acc8idx16
    ldx #overflows
    jsr report_u32
    jsr terminal.newline

    jsr report_audio_stats
    jsr report_load_stats

    #acc8idx16
    ldx #msg_elapsed
    jsr print_z
    #acc8idx16
    ldx #elapsed
    jsr report_u32
    #acc8idx16
    ldx #msg_expected
    jsr print_z
    #all16
    lda frames                 ; the last frame is due (frames - 1) * tpf
    sec                        ; after the first, all 32 bits
    sbc #1
    sta ld_d
    lda frames + 2
    sbc #0
    sta ld_d + 2
    stz div_n
    stz div_n + 2
    ldx tpf
-   lda div_n
    clc
    adc ld_d
    sta div_n
    lda div_n + 2
    adc ld_d + 2
    sta div_n + 2
    dex
    bne -
    jsr print_dec
    #acc8idx16
    ldx #msg_close
    jsr print_z
    jsr terminal.newline
    #all8
    rts

; ------------------------------------------------------------
; A (16-bit) = idle passes of the wait loop. Print the matching load time,
;   load = tpf * TICK_CYCLES - idle * IDLE_CYCLES
; as ticks to two decimals (one hundredth = TICK_CYCLES / 100 cycles).
; ------------------------------------------------------------
print_load
    #all16
    sta tmp
    stz div_n                  ; div_n = idle * IDLE_CYCLES, 32-bit
    stz div_n + 2
    ldx #IDLE_CYCLES
-   lda div_n
    clc
    adc tmp
    sta div_n
    lda div_n + 2
    adc #0
    sta div_n + 2
    dex
    bne -
    stz load_c                 ; load_c = tpf * TICK_CYCLES
    stz load_c + 2
    ldx tpf
-   lda load_c
    clc
    adc #<>TICK_CYCLES
    sta load_c
    lda load_c + 2
    adc #TICK_CYCLES >> 16
    sta load_c + 2
    dex
    bne -
    lda load_c                 ; load = budget - idle; clamp at 0
    sec
    sbc div_n
    sta div_n
    lda load_c + 2
    sbc div_n + 2
    sta div_n + 2
    bcs +
    stz div_n
    stz div_n + 2
+   lda #HUNDREDTH             ; hundredths of a tick
    sta div_d
    jsr udiv32
print_hundredths
    #all16
    lda #100
    sta div_d
    jsr udiv32                 ; whole ticks in div_n, hundredths in div_r
    lda div_r
    sta tmp
    jsr print_dec
    #all8
    lda #'.'
    jsr terminal.write
    #all16
    lda tmp                    ; two digits, with a leading zero
    sta div_n
    stz div_n + 2
    lda #10
    sta div_d
    jsr udiv32
    #all8
    lda div_n
    clc
    adc #'0'
    jsr terminal.write
    lda div_r
    clc
    adc #'0'
    jsr terminal.write
    rts

fail
    jsr print_z
    jsr terminal.newline
_fail_halt
    wai
    bra _fail_halt

; A (8-bit) ticks.
wait_ticks
    #all8
    clc
    adc irq.sof_counter
-   cmp irq.sof_counter
    bne -
    rts


; Idle-derived load timing assumes the previous flip happened on schedule.
; Once a deadline is missed, elapsed wall ticks are the useful measurement:
; do not subtract idle time from a budget that the frame already exceeded.

report_load_stats
    #all16
    lda late
    ora late + 2
    bne +
    jmp _rl_on_time
+
    #acc8idx16
    ldx #msg_load_invalid
_rl_print_unavailable
    jsr print_z
    jsr terminal.newline
    #all16
    lda frame + 2              ; frame >= 2, in 32 bits
    bne +
    lda frame
    cmp #2
    bcc _rl_done
+
    #acc8idx16
    ldx #msg_frame_interval
    jsr print_z
    #all16
    lda frame
    sec
    sbc #1
    sta ld_d
    lda frame + 2
    sbc #0
    sta ld_d + 2
    stz ld_n
    stz ld_n + 2
    stz ld_n + 4
    ldx #100                  ; hundredths of actual frame interval
-   lda ld_n
    clc
    adc elapsed
    sta ld_n
    lda ld_n + 2
    adc elapsed + 2
    sta ld_n + 2
    lda ld_n + 4
    adc #0
    sta ld_n + 4
    dex
    bne -
    jsr udiv48                ; elapsed * 100 / (frames - 1)
    lda ld_n
    sta div_n
    lda ld_n + 2
    sta div_n + 2
    jsr print_hundredths
    #acc8idx16
    ldx #msg_load_ticks
    jsr print_z
    jsr terminal.newline
_rl_done
    #all8
    rts
_rl_on_time
    ; FRAME LOAD: the average and the slowest, in ticks, against the budget.
    #acc8idx16
    ldx #msg_load
    jsr print_z
    #all16
    lda meas_count
    ora meas_count + 2
    bne +
    jmp _no_load               ; too short a clip to have measured anything
+   lda idle_sum               ; average idle passes = sum / count
    sta ld_n
    lda idle_sum + 2
    sta ld_n + 2
    lda idle_sum + 4
    sta ld_n + 4
    lda meas_count
    sta ld_d
    lda meas_count + 2
    sta ld_d + 2
    jsr udiv48
    lda ld_n
    jsr print_load
    #acc8idx16
    ldx #msg_load_max
    jsr print_z
    #all16
    lda min_idle
    jsr print_load
    #acc8idx16
    ldx #msg_load_of
    jsr print_z
    #all16
    lda tpf
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_load_ticks
    jsr print_z
_no_load
    jsr terminal.newline

    #all8
    rts

; Audio accounting for hardware diagnosis. These counters are independent
; of the ring indexes and are never used to make playback decisions.
report_audio_stats
    #acc8idx16
    ldx #msg_audio_put
    jsr print_z
    ldx #audio_put
    jsr report_u32
    #acc8idx16
    ldx #msg_of
    jsr print_z
    ldx #audio_total
    jsr report_u32
    #acc8idx16
    ldx #msg_audio_sent
    jsr print_z
    ldx #audio_sent
    jsr report_u32
    jsr terminal.newline
    #acc8idx16
    ldx #msg_audio_quota
    jsr print_z
    #all16
    lda q_int
    sta div_n
    stz div_n + 2
    jsr print_dec
    #all8
    lda #'+'
    jsr terminal.write
    #all16
    lda q_frac
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_audio_slice
    jsr print_z
    #all16
    lda slice_min
    sta div_n
    stz div_n + 2
    jsr print_dec
    #all8
    lda #'-'
    jsr terminal.write
    #all16
    lda slice_max
    sta div_n
    stz div_n + 2
    jsr print_dec
    jsr terminal.newline
    rts

; X points to a 32-bit diagnostic value in bank zero.
report_u32
    #all16
    lda @w 0,x
    sta div_n
    lda @w 2,x
    sta div_n + 2
    jsr print_dec
    rts

; ---- Printing (as tests/e2e/sd_speed) ------------------------------------

; ld_n (48 bits) / ld_d (32 bits) -> ld_n quotient, ld_r remainder. For
; the sums and totals that outgrew udiv32's 16-bit divisor: the audio
; quota, the load average and the frame interval. Leaves 16-bit A/X/Y.
udiv48
    #all16
    stz ld_r
    stz ld_r + 2
    ldx #48
_u48
    asl ld_n
    rol ld_n + 2
    rol ld_n + 4
    rol ld_r
    rol ld_r + 2
    bcs _u48_sub               ; bit 32 of the remainder: past any divisor
    lda ld_r + 2
    cmp ld_d + 2
    bcc _u48_next
    bne _u48_sub
    lda ld_r
    cmp ld_d
    bcc _u48_next
_u48_sub
    lda ld_r                   ; modulo 2^32, right even with bit 32 set
    sec
    sbc ld_d
    sta ld_r
    lda ld_r + 2
    sbc ld_d + 2
    sta ld_r + 2
    inc ld_n                   ; the quotient bit asl just cleared
_u48_next
    dex
    bne _u48
    rts

; div_n (32 bits) / div_d (16 bits) -> div_n quotient, div_r remainder.
udiv32
    #all16
    stz div_r
    ldx #32
_ud
    asl div_n
    rol div_n + 2
    rol div_r
    bcs _ud_sub
    lda div_r
    cmp div_d
    bcc _ud_next
_ud_sub
    lda div_r
    sec
    sbc div_d
    sta div_r
    inc div_n
_ud_next
    dex
    bne _ud
    rts

; Print A (8-bit) in decimal. Returns 8-bit A, 16-bit X/Y.
print_byte_dec
    #all16
    and #$00ff
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    rts

; Print div_n in decimal. Destroys div_n.
print_dec
    #all16
    stz digits
_pd
    lda #10
    sta div_d
    jsr udiv32
    #all8
    lda div_r
    clc
    adc #'0'
    pha
    inc digits
    #all16
    lda div_n
    ora div_n + 2
    bne _pd
    #all8
_pd_out
    pla
    jsr terminal.write
    dec digits
    bne _pd_out
    rts

print_z
    #acc8idx16
_char
    lda @w 0,x
    beq _done
    jsr terminal.write
    inx
    bra _char
_done
    #acc8idx16
    rts

magic_bm
    .text "F256BMV1"
msg_title
    .text "F256 VIDEO PLAYER (MMU WINDOW)", 0
msg_mode_hires
    .text ", 320x176 HIRES", 0
msg_mode_lores
    .text ", 320x132 LORES", 0
msg_sd_why
    .text "SD FAIL AT ", 0
msg_stop_why
    .text "  CMD12 WHY ", 0
msg_stop_r1
    .text "  R1 ", 0
msg_fat_status
    .text "  FAT STATUS ", 0
msg_every
    .text ", EVERY ", 0
msg_ticks_short
    .text " TICKS", 0
msg_help
    .text "W/S OR STICK: CHOOSE   RETURN OR FIRE: PLAY   RETURN/BACKSPACE: STOP", 0
msg_none
    .text "NO .VID FILES IN THE SD-CARD ROOT.", 0
msg_none2
    .text "MAKE ONE WITH convert.py ON A PC, COPY IT TO THE CARD, THEN PRESS A KEY.", 0
msg_back
.if AUTO
    .text "PRESS RETURN OR FIRE TO PLAY AGAIN", 0
msg_auto_missing
    .text "NOT ON THE CARD: PUT ", AUTOPLAY, " IN THE ROOT FOLDER", 0
autoplay_name
    .text AUTOPLAY
.else
    .text "PRESS RETURN OR FIRE FOR THE LIST", 0
.endif
msg_stopped
    .text "PLAYBACK STOPPED", 0
msg_read_error
    .text "PLAYBACK FAILED: FRAME READ ERROR OR TRUNCATED FILE", 0
msg_no_card
    .text "NO CARD: fat.mount failed", 0
msg_no_file
    .text "COULD NOT OPEN THE FILE", 0
msg_bad_header
    .text "NOT A PLAYABLE .VID: NEEDS F256BMV1 320x176 OR 320x132", 0
msg_load_invalid
    .text "FRAME LOAD UNAVAILABLE: DEADLINES MISSED", 0
msg_frame_interval
    .text "ACTUAL FRAME INTERVAL AVG ", 0
msg_load
    .text "FRAME LOAD AVG ", 0
msg_load_max
    .text "  MAX ", 0
msg_load_of
    .text "  OF ", 0
msg_load_ticks
    .text " TICKS", 0
msg_fast
    .text "SD: ONE MULTI-BLOCK READ (CMD18) - THE FILE IS IN ONE PIECE", 0
msg_slow
    .text "SD: A COMMAND PER SECTOR - THE FILE IS FRAGMENTED", 0
msg_fast_err
    .text "SD: COULD NOT READ THE FAT OR START CMD18", 0
msg_no_codec
    .text "VS1053B DID NOT INITIALISE", 0
msg_underruns
    .text "AUDIO UNDERRUN TICKS ", 0
msg_overflows
    .text "  RING OVERFLOWS ", 0
msg_audio_put
    .text "AUDIO COPIED ", 0
msg_audio_sent
    .text "  SENT ", 0
msg_audio_quota
    .text "AUDIO QUOTA ", 0
msg_audio_slice
    .text "/65536 BYTES/TICK  SLICE ", 0
msg_frames
    .text "FRAMES ", 0
msg_at
    .text " AT ", 0
msg_fps
    .text " FPS", 0
msg_done
    .text "PLAYBACK FINISHED", 0
msg_played
    .text "PLAYED ", 0
msg_of
    .text " OF ", 0
msg_late
    .text "LATE FRAMES ", 0
msg_slack
    .text "MIN SLACK ", 0
msg_ticks
    .text " TICKS (60 HZ)", 0
msg_elapsed
    .text "ELAPSED ", 0
msg_expected
    .text " TICKS (EXPECTED ", 0
msg_close
    .text ")", 0

.endsection

.section variables
fps         .byte 0
lores       .byte 0            ; 0 --hires 320x176, 1 --lores 320x132
f132_dst    .long 0            ; fill_132_rows: destination, 24-bit
f132_src    .long 0            ; ...source
f132_cnt    .word 0            ; ...this MVN's count - 1, then bytes moved
f132_rem    .word 0            ; ...bytes of this row left
f132_left   .byte 0            ; ...groups left
dma_req     .byte 0            ; 1: vsync_irq starts the programmed DMA copy
back        .byte 0, 0         ; the hidden buffer, 0 or 1 (word: buf is read 16-bit)
blk_sectors .byte 0            ; from the header: 115 or 88
fast_mode   .byte 0            ; 1 when the file streams as one CMD18
stopped     .byte 0            ; 1 if the user stopped playback
playback_failed .byte 0        ; frame read failed before the expected end
nfiles      .word 0            ; .vid files found by scan_files
sel         .word 0            ; the menu's selection
first_shown .word 0            ; the first file shown
row         .word 0
rec         .word 0
name_left   .byte 0
files       .fill MAX_FILES * 2, 0   ; DIR_BUF offsets of the .vid records
idle        .word 0            ; wait-loop passes, this frame
min_idle    .word 0            ; fewest passes over the clip: the slowest load
idle_sum    .fill 6, 0         ; 48 bits
meas_count  .fill 4, 0
load_c      .fill 4, 0
tpf         .word 0
total_ticks .fill 4, 0         ; validated frames * tpf, nonzero, 32 bits
frames      .fill 4, 0
frame       .fill 4, 0         ; 32 bits; pacing uses only the low word
buf         .word 0            ; 0 or 1; read 16-bit in places, high byte 0
sec_k       .word 0            ; sector within the frame block
count       .word 0
tmp         .word 0
ticks       .fill 4, 0         ; 60 Hz, kept by vsync_irq; pacing uses the low word
t0          .fill 4, 0
due         .word 0
slack       .word 0
min_slack   .word 0
late        .fill 4, 0
elapsed     .fill 4, 0
flip_at     .word 0            ; ISR input: flip at this tick or later
flip_buf    .byte 0            ; ISR input: to this buffer
flip_pending .byte 0           ; set last by play, cleared by the ISR
audio_total .fill 4, 0         ; from the header
audio_put   .fill 4, 0         ; diagnostic: audio bytes copied into the ring
audio_sent  .fill 4, 0         ; diagnostic: bytes delivered to codec FIFO
slice_min   .word $ffff        ; diagnostic: smallest frame audio slice
slice_max   .word 0            ; diagnostic: largest frame audio slice
q_int       .word 0            ; audio bytes a tick, integer part
q_frac      .word 0            ; ...and 1/65536ths
frac_acc    .word 0            ; ISR: the fraction so far
want        .word 0            ; ISR scratch
send        .word 0            ; ISR scratch
feed_left   .word 0            ; ISR: second audio run after ring wrap
owe         .word 0            ; ISR: bytes a short tick still owes
ring_r      .word 0            ; ISR reads from here
ring_w      .word 0            ; put_audio writes here
a_left      .word 0            ; bytes of this frame's slice still to copy
a_end       .word 0
underruns   .fill 4, 0         ; ticks the ring could not cover
overflows   .fill 4, 0         ; slices dropped for want of room
audio_on    .byte 0            ; ISR is feeding
audio_armed .byte 0            ; ISR starts feeding at tick t0
audio_eof   .byte 0            ; every slice is in the ring
div_n       .fill 4, 0
ld_n        .fill 6, 0         ; udiv48: dividend, then quotient
ld_d        .fill 4, 0         ; udiv48: divisor
ld_r        .fill 4, 0         ; udiv48: remainder
div_d       .word 0
div_r       .word 0
digits      .word 0
.endsection

.include "../../constants.asm"
.include "../../macros/chip.asm"
.include "../../irq.asm"
.include "../../screen/video.asm"
.include "../../screen/terminal.asm"
.include "../../screen/screen.asm"
.include "../../input/keys.asm"
.include "keyboard.asm"         ; Core2x 02020112+ 16-byte optical FIFO
.include "../../input/joystick.asm"
.include "../../fat/includes.asm"
.include "../../audio/vs1053b.asm"
