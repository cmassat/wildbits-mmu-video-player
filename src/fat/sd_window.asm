.autsiz

; ------------------------------------------------------------------
; read_block_win: read_block_to through an MMU window and the direct page.
;
; Assembled only when the program sets MMU_WINDOW = 1 (fat/includes.asm);
; selected per stream with fat.into = fat.INTO_WINDOW. Everything else, and
; every program that leaves MMU_WINDOW alone, is unchanged.
;
; The idea (docs: src/apps/video/docs/K2-DP-WINDOW-READER.md, "Variant 2"):
; the direct page is always in bank 0, so map bank-0 slot 5 ($00:A000-
; $00:BFFF) onto the 8 KB SRAM block that holds the destination, point D at
; the 256 bytes being filled, and store each byte with `sta dp,x` (4 cycles)
; instead of the patched `sta long,x` + `inx` (7). VICKY scans physical SRAM,
; so bytes written through the window land exactly where the long stores
; would have put them.
;
; MEASURED 2026-12-06 (tests/e2e/sd_window, 25 MHz core, tig176_75.vid,
; 1 MiB CMD18): read_block_to 17.6 cycles/byte, read_block_win 14.6 -- a
; saving of 3.0 (est. 3.5; the per-sector MMU switching takes the rest).
; All 128 V1 sectors byte-identical to read_sector.
;
; Per byte: lda abs 4 + sty abs 4 + sta dp,x 4 = 12, plus 13 cycles of loop
; control per 32 bytes: about 12.4 cycles a byte, against about 15.9 for the
; patched read_block_to. (The doc unrolls 16 with a bne; 16 copies are out
; of bne's reach, and a beq/jmp per 16 would cost more than unrolling 32.)
; One loop body serves both 256-byte pages. Between the sty that starts a byte and the lda that
; takes it: sta dp,x 4 + lda 4 = 8 cycles. sd.init's stage 9 proves 7.
;
; Requirements, checked on entry; if any fails this falls back to
; read_block_to, so the result is always correct, only slower:
;   dest on a 512-byte boundary (a sector then never crosses an 8 KB block)
;   dest in banks $01-$07. On Core2x, blocks $00-$3F are the first 512 KB
;   of SRAM, but $40-$7F is FLASH and $80-$FF cartridge/reserved: SRAM past
;   $080000 is block $100+ (SRAM page 1, high bits + SRAM_EN; wiki,
;   Memory_Management). Bank 0 is excluded because it would alias the
;   window itself.
;
; Slot 5 is put back on whatever block it held before, so nothing
; outside this routine ever sees the window. On Core2x the slot table only
; applies to bank 0 while $0000 bit 3 is clear (see win_open), so the data
; phase runs with interrupts off (~6,500 cycles a sector); pull_reg restores
; the caller's I flag.
;
; Needs the 25 MHz SD core (SD_WAIT = 0): with BUSY polling the byte time,
; not the store, sets the pace and the window gains nothing.
; ------------------------------------------------------------------

.namespace sd

.if SD_WAIT != 0
    .error "read_block_win needs SD_WAIT = 0 (the 25 MHz SD core)"
.endif

WIN_CTRL     = $000000         ; MMU_MEM_CTRL: bit 7 EDIT_EN
WIN_SLOT_HI  = $000003         ; high block bits, slots 4-7; slot 5 = bits 2-3
WIN_SLOT     = $00000D         ; MMU_EDIT_SLOT5
WIN_PAGE     = $A0             ; slot 5's first page in bank 0
WIN_IO_CTRL  = $000001         ; MMU_IO_CTRL: bit 4 MOVE_IO
WIN_MOVE_IO  = %00010000
; While the window is open, I/O is reached the classic way: MOVE_IO clear,
; I/O page 0 in slot 6, so the SD controller's $F01Dxx is $00:DDxx.
WIN_SPI_DATA = (SPI_DATA & $1fff) | $c000

.section code

read_block_win
    #push_reg
    #all8
    lda dest                   ; 512-byte aligned?
    bne _rbw_slow
    lda dest + 1
    lsr a
    bcs _rbw_slow
    lda dest + 2               ; banks $01-$07 only
    beq _rbw_slow
    cmp #$08
    bcc _rbw_go
_rbw_slow
    #pull_reg
    jmp read_block_to

_rbw_go
    jsr wait_token
    bcs +
    #pull_reg
    clc
    rts
+
    ; block = bank * 8 + (page >> 5)
    lda dest + 2
    asl a
    asl a
    asl a
    sta win_block
    lda dest + 1
    lsr a
    lsr a
    lsr a
    lsr a
    lsr a
    ora win_block
    sei                        ; until pull_reg: nothing else may run while
                               ; bit 3 is clear (see win_open)
    jsr win_open               ; slot 5 -> the destination block

    ; D for each half: $A0xx + the page's offset in its block
    #all16
    lda dest
    and #$1F00
    ora #WIN_PAGE << 8
    sta win_d
    lda dest                   ; dest += 512 for the caller
    clc
    adc #512
    sta dest
    #all8
    lda dest + 2
    adc #0
    sta dest + 2

    ; Stack, top last: DBR (0), D (0), second half's D, first half's D.
    ; Each pld takes the next; banked_crc_tail's plb takes the DBR.
    phb
    phd
    #all16
    lda win_d
    clc
    adc #$0100
    pha
    lda win_d
    pha
    #all8
    pld                        ; D = first half's page; DBR stays 0: the SPI
                               ; registers are in bank 0 while the window is open
    ldy #$FF
    sty WIN_SPI_DATA           ; start byte 0
    nop                        ; first read 10 cycles after the sty
    nop
    ldx #0
_rbw_loop
    #rbw_group
    txa
    clc
    adc #32
    tax
    beq _rbw_page              ; X wraps after 8 thirty-two-byte groups
    jmp _rbw_loop              ; a whole group is out of bne's reach
_rbw_page
    tdc                        ; B = D's page: even first, odd second
    xba
    lsr a
    bcs _rbw_done
    pld                        ; D = second half's page
    jmp _rbw_loop
_rbw_done
    pld                        ; D = 0 again
    jsr win_close              ; the last sty started the first CRC byte
    jmp banked_crc_tail
.endsection

; Thirty-two bytes to D + X + 0 .. D + X + 31.
rbw_group .macro
.for _k := 0, _k < 32, _k += 1
    lda WIN_SPI_DATA
    sty WIN_SPI_DATA           ; start the next byte (Y = $FF)
    sta @b _k,x                ; direct page: the window
.next
.endmacro

; ------------------------------------------------------------------
; read_block_rows: read_block_win for 320x132 video (fat.into = INTO_ROWS).
;
; The stream is 132 picture rows of 320 bytes, back to back. Display row d
; of 176 shows stored row d * 3 // 4, so every three stored rows (960
; bytes) fill display rows 4k+1, 4k+2 and 4k+3, and display row 4k is a
; copy of 4k+1 that the caller makes afterwards (one MVN a group). This
; reader leaves that row's 320 bytes alone: it stores ROWS_GROUP bytes,
; skips ROWS_SKIP, and so on.
;
; dest is the running destination, kept across calls: the caller points it
; at display row 1 (the picture's top row + 320) and sets rw_left to
; ROWS_CHUNKS before the first sector. Every row starts on a 64-byte
; boundary, and 960, 320 and 512 are all multiples of 32, so the reader
; moves in 32-byte chunks that never straddle a page or an 8 KB block.
;
; Per chunk, on top of read_block_win's 13 cycles of loop control: two
; counters (16 cycles), so about 12.9 cycles a byte instead of 12.4. Page
; and block steps happen anywhere in a sector; a block step rewrites slot 5
; with interrupts still off.
;
; dest must be in banks $01-$07 and a multiple of 32; otherwise the sector
; is read into sd.sector and rows_copy stores it, the slow path's way.
; ------------------------------------------------------------------
ROWS_GROUP  = 960              ; stored bytes in a row, row, row run
ROWS_SKIP   = 320              ; ...then the copied row's place is skipped
ROWS_CHUNKS = ROWS_GROUP / 32  ; 30
.if ROWS_GROUP % 32 != 0 || ROWS_SKIP % 32 != 0
    .error "read_block_rows moves in 32-byte chunks"
.endif

.section code
read_block_rows
    #push_reg
    #all8
    lda dest                   ; a multiple of 32?
    and #%00011111
    bne _rbr_slow
    lda dest + 2               ; banks $01-$07 only
    beq _rbr_slow
    cmp #$08
    bcc _rbr_go
_rbr_slow
    #pull_reg
    jsr read_block             ; into sd.sector...
    bcc +
    jsr rows_copy              ; ...then to dest, gaps and all
    sec
+   rts

_rbr_go
    jsr wait_token
    bcs +
    #pull_reg
    clc
    rts
+
    lda dest + 2               ; block = bank * 8 + (page >> 5)
    asl a
    asl a
    asl a
    sta win_block
    lda dest + 1
    lsr a
    lsr a
    lsr a
    lsr a
    lsr a
    ora win_block
    sta win_block
    sei                        ; until pull_reg (see win_open)
    jsr win_open
    lda #512 / 32
    sta rw_chunks
    ldx dest                   ; X = offset in the page, a multiple of 32
    phb                        ; for banked_crc_tail's plb
    phd                        ; D = 0, for the pld at the end
    #acc16idx8
    lda dest
    and #$1F00
    ora #WIN_PAGE << 8
    tcd                        ; D = the page, through the window
    #all8
    ldy #$FF
    sty WIN_SPI_DATA           ; start byte 0
    nop
    nop
_rbr_loop
    #rbw_group                 ; 32 bytes to D + X
    dec @w rw_left             ; end of a row, row, row run?
    beq _rbr_gap
    txa
    clc
    adc #32
    tax
    bcs _rbr_page              ; X wrapped: the next page
_rbr_more
    dec @w rw_chunks
    beq _rbr_end
    jmp _rbr_loop
_rbr_gap                       ; next = this chunk + 32 + 320 = + $160
    lda #ROWS_CHUNKS
    sta @w rw_left
    txa
    clc
    adc #(32 + ROWS_SKIP) & $ff
    tax
    #acc16idx8
    tdc                        ; flags untouched: C is still X's carry
    bcc +
    adc #((32 + ROWS_SKIP) & $ff00) + $ff  ; + C = one page more
    bra _rbr_setd
+   adc #(32 + ROWS_SKIP) & $ff00
    bra _rbr_setd
_rbr_page
    #acc16idx8
    tdc
    clc
    adc #$0100
_rbr_setd
    cmp #(WIN_PAGE << 8) + $2000
    bcc _rbr_samed             ; still inside the 8 KB window
    sbc #$2000                 ; C = 1 here
    tcd
    #all8
    jsr win_next_block         ; slot 5 -> the next block
    bra _rbr_more
_rbr_samed
    tcd
    #all8
    bra _rbr_more

_rbr_end                       ; dest = block * $2000 + (D - $A000) + X
    #acc16idx8
    tdc
    and #$1F00
    sta @w rw_tmp
    lda @w win_block
    and #$0007
    xba                        ; * $100
    asl a                      ; * $2000
    asl a
    asl a
    asl a
    asl a
    ora @w rw_tmp
    sta @w dest
    #all8
    stx @w dest
    lda @w win_block
    lsr a
    lsr a
    lsr a
    sta @w dest + 2
    pld                        ; D = 0 again
    jsr win_close              ; the last sty started the first CRC byte
    jmp banked_crc_tail

; Slot 5 -> win_block + 1, the window already open (interrupts off).
win_next_block
    inc @w win_block
    lda @l WIN_CTRL
    ora #$80                   ; EDIT_EN
    sta @l WIN_CTRL
    lda @w win_block
    sta @l WIN_SLOT
    lda @l WIN_CTRL
    and #$7F
    sta @l WIN_CTRL
    rts

; The slow path: the 512 bytes in sd.sector to dest, as read_block_rows
; would have stored them, and dest and rw_left advanced the same way.
rows_copy
    #push_reg
    #acc8idx16
    ldx #0
_rc_chunk
    ldy #0
-   lda sector,x
    sta [dest],y
    inx
    iny
    cpy #32
    bne -
    #all16
    lda dest
    clc
    adc #32
    sta dest
    #acc8idx16
    lda dest + 2
    adc #0
    sta dest + 2
    dec rw_left
    bne _rc_next
    lda #ROWS_CHUNKS
    sta rw_left
    #all16
    lda dest
    clc
    adc #ROWS_SKIP
    sta dest
    #acc8idx16
    lda dest + 2
    adc #0
    sta dest + 2
_rc_next
    cpx #512
    bne _rc_chunk
    #pull_reg
    rts
.endsection

.section code
; win_open: interrupts must already be off. Clear $0000 bit 3 so bank 0 is
; mapped through the slot table, save slot 5's block and high bits, then
; point it at block A (8-bit). win_close: put both back exactly as found and
; set bit 3 again. Long addressing throughout: DBR may be $F0, D may not be 0.
;
; Bit 3 is "SRAM accessible in extended mode" (Core2x short-form spec). With
; it SET -- our normal state -- 24-bit decode sends bank 0 straight to SRAM
; and the slot table is bypassed: editing slot 5 does nothing (measured
; 2026-12-06, tests/e2e/sd_window probe A: 11 22 33). With it CLEAR the
; slot table applies to bank 0 (probe B: 22 44 11). While it is clear only
; bank 0 may be touched -- and $F0xxxx I/O does not decode either (SPI read
; $FF, probe B), so win_open also clears MOVE_IO and the reader reaches the
; SD controller at $00:DDxx. No interrupt may run in between: the player's
; IRQ reads the audio ring at $014000.
WIN_BIT3 = %00001000

; ------------------------------------------------------------------
; win_setup: call ONCE at boot, after irq.init_mem has set $0000 bit 3 and
; before any read through the window, with interrupts off.
;
; The window only works if bank 0 goes through a known table: win_open
; clears bit 3, and from then until win_close the CPU fetches its own code,
; stack and variables through the ACTIVE LUT. It edits slot 5 of the EDIT
; LUT and reaches the SD controller at $00:DD01, which is I/O page 0. After
; a reset all of that is true (deploy.sh). Launched from the card by the
; firmware it need not be: the loader can leave another LUT active, a
; different one selected for editing, slots mapped elsewhere, or another
; I/O page in $0001 bits 0-3. Then slot 5 changes nothing, or the code
; vanishes for a sector, or the reader reads text memory instead of SPI.
;
; So: LUT 0 active and edited, slot n -> block n (bank 0 one to one), its
; high bits ($0002/$0003, LUT 0 only) zero, and I/O page 0, enabled. While
; bit 3 is set bank 0 bypasses the table, so none of this disturbs the
; running program.
; ------------------------------------------------------------------
win_setup
    #push_reg
    #all8
    lda #$80 | WIN_BIT3        ; EDIT_EN, edit LUT 0, active LUT 0
    sta @l WIN_CTRL
    ldx #0
-   txa                        ; slot n -> block n
    sta @l $000008,x
    inx
    cpx #8
    bne -
    lda #0
    sta @l $000002             ; slots 0-3 high bits
    sta @l WIN_SLOT_HI         ; slots 4-7 high bits
    lda #WIN_BIT3              ; EDIT_EN off, LUT 0 active
    sta @l WIN_CTRL
    lda @l WIN_IO_CTRL         ; I/O page 0 and enabled; MOVE_IO, MOVE_FLASH
    and #%11110000             ; and the sprite bank stay as they are
    sta @l WIN_IO_CTRL
    #pull_reg
    rts

win_open
    pha
    lda @l WIN_CTRL
    and #~WIN_BIT3 & $ff       ; bank 0 through the slot table
    ora #$80                   ; EDIT_EN
    sta @l WIN_CTRL
    lda @l WIN_SLOT
    sta @l win_home
    lda @l WIN_SLOT_HI
    sta @l win_home_hi
    and #%11110011
    sta @l WIN_SLOT_HI
    pla
    sta @l WIN_SLOT
    lda @l WIN_CTRL
    and #$7F                   ; EDIT_EN off, bit 3 stays clear
    sta @l WIN_CTRL
    lda @l WIN_IO_CTRL         ; I/O back into slot 6: $F0xxxx does not
    sta @l win_io              ; decode with bit 3 clear (SPI read $FF,
    and #~WIN_MOVE_IO & $ff    ; measured), the classic $Dxxx does
    sta @l WIN_IO_CTRL
    rts

win_close
    lda @l win_io              ; MOVE_IO back exactly as it was
    sta @l WIN_IO_CTRL
    lda @l WIN_CTRL
    ora #$80
    sta @l WIN_CTRL
    lda @l win_home
    sta @l WIN_SLOT
    lda @l win_home_hi         ; slot 5's two bits only: the other slots'
    and #%00001100             ; bits are left exactly as they are now
    sta @l win_home_hi
    lda @l WIN_SLOT_HI
    and #%11110011
    ora @l win_home_hi
    sta @l WIN_SLOT_HI
    lda @l WIN_CTRL
    and #$7F                   ; EDIT_EN off
    ora #WIN_BIT3              ; 24-bit SRAM decode back on
    sta @l WIN_CTRL
    rts
.endsection

.section variables
win_block   .byte 0            ; read_block_win: block number being mapped
win_d       .word 0            ; read_block_win: first half's direct page
win_home    .byte 0            ; slot 5's block before the window opened
win_home_hi .byte 0            ; $0003 (slots 4-7 high bits) before it opened
win_io      .byte 0            ; $0001 (MMU_IO_CTRL) before it opened
rw_left     .byte 0            ; read_block_rows: 32-byte chunks left in the run
rw_chunks   .byte 0            ; read_block_rows: chunks left in this sector
rw_tmp      .word 0            ; read_block_rows: scratch
.endsection

.endnamespace
