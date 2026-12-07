.autsiz

; ------------------------------------------------------------------
; dma_rows2d -- can one 2D DMA copy do the player's 320x132 row doubling?
;
; In a 320x132 frame, sd.read_block_rows fills display rows 4k+1..4k+3 of
; the picture (bitmap rows 32..207) and leaves row 4k for a copy of 4k+1.
; Today fill_132_rows does that with 44 MVNs (~0.5 ticks a frame). This
; test does it with ONE 2D DMA copy, exactly as the player would:
;
;   source  buffer + 32*320 + 320   (display row 1), stride 1280
;   dest    buffer + 32*320         (display row 0), stride 1280
;   320 bytes wide, 44 lines: 14,080 bytes, under the ~18,482 bytes a 1D
;   copy gets right in one vertical blank (tests/e2e/dma_probe).
;
; Never measured before: dma_probe tested 2D FILL and 1D COPY, not 2D COPY.
;
; Four cases, each on a fresh CPU-written pattern over the whole 320x240
; bitmap (byte = row * 29 + col * 7 + 3, so every row differs from the
; next in every byte):
;   1 framebuffer $040000, DMA started at a frame edge
;   2 framebuffer $060000, at a frame edge
;   3 framebuffer $040000, started mid-frame (as the player would: when
;     the frame's last sector is in, at any time)
;   4 framebuffer $060000, mid-frame
; Display row 172's copy crosses the $x0FFFF bank boundary in both buffers.
;
; The CPU then checks all 76,800 bytes: rows 4k must equal rows 4k+1,
; every other byte must be untouched. Per case: TICKS from START until
; BUSY clears, OK or BAD with the count and the first wrong byte.
;
; Result: test_result in RAM, $A5 pass / $FF fail / $00 not finished.
; ------------------------------------------------------------------

MMU_MEM_CTRL  = $0000
MMU_IO_CTRL   = $0001
STACK_SIZE    = $1fff
START_ADDR    = STACK_SIZE + 1
VARIABLE_ADDR = $8000

DMA_CTRL      = $f01f00
DMA_STATUS    = $f01f01               ; read: bit 7 BUSY
DMA_SRC       = $f01f04               ; 24-bit
DMA_DST       = $f01f08               ; 24-bit
DMA_WIDTH     = $f01f0c               ; 2D: 16-bit
DMA_HEIGHT    = $f01f0e
DMA_SSTRIDE   = $f01f10
DMA_DSTRIDE   = $f01f12
CTRL_START    = $80
CTRL_2D       = $02
CTRL_ENABLE   = $01

W             = 320
H             = 240                    ; the whole bitmap is checked
TOP           = 32                     ; the player's picture: bitmap row 32
SHOWN         = 176
GROUPS        = 44                     ; 132 stored rows / 3
COPY_SRC_OFF  = TOP * W + W            ; display row 1
COPY_DST_OFF  = TOP * W                ; display row 0
STRIDE        = 4 * W                  ; 1,280
TIMEOUT_TICKS = 120
DELAY_LOOPS   = 20000                  ; x 5 cycles: about half a frame
.if GROUPS * 4 != SHOWN || W * H > $20000
    .error "layout does not add up"
.endif

*= START_ADDR
.dsection code
*= VARIABLE_ADDR
.dsection variables
*= $e0
.virtual
.dsection dpage
.endvirtual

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
    ldx #$1e                   ; zero direct page: the section is virtual
-   stz $e0,x
    dex
    dex
    bpl -

    jsr irq.init_mem
    #all8
    lda MMU_IO_CTRL
    ora #$30
    sta MMU_IO_CTRL
    jsr irq.install
    cli

    jsr video.mode_text_ext
    jsr terminal.home
    #acc8idx16
    ldx #msg_title
    jsr print_z
    jsr terminal.newline
    ldx #msg_what
    jsr print_z
    jsr terminal.newline
    #all8
    lda #0
    sta @l DMA_CTRL            ; whatever a previous program left: off
    stz any_bad
    stz test_result

    lda #$04
    sta bank
    stz late
    #acc8idx16
    ldx #msg_c1
    jsr run_case
    #all8
    lda #$06
    sta bank
    #acc8idx16
    ldx #msg_c2
    jsr run_case
    #all8
    lda #$04
    sta bank
    lda #1
    sta late
    #acc8idx16
    ldx #msg_c3
    jsr run_case
    #all8
    lda #$06
    sta bank
    #acc8idx16
    ldx #msg_c4
    jsr run_case

    #all8
    lda any_bad
    bne +
    lda #$a5
    sta test_result
    #acc8idx16
    ldx #msg_pass
    jsr print_z
    jsr terminal.newline
    bra _halt
+   lda #$ff
    sta test_result
    #acc8idx16
    ldx #msg_fail
    jsr print_z
    jsr terminal.newline
_halt
    wai
    bra _halt

; ------------------------------------------------------------
; X = the case's name. Pattern, program, start (at the edge or half a
; frame later), wait for idle, check, print.
; ------------------------------------------------------------
run_case
    #acc8idx16
    jsr print_z
    jsr fill_pattern
    jsr dma_program
    #all8
    lda irq.sof_counter        ; a fresh frame edge
-   cmp irq.sof_counter
    beq -
    lda late
    beq +
    #acc8idx16
    ldx #DELAY_LOOPS
-   dex
    bne -
    #all8
+   lda irq.sof_counter
    sta t_start
    lda #CTRL_ENABLE | CTRL_2D | CTRL_START
    sta @l DMA_CTRL
    stz timed_out
_rc_poll
    lda @l DMA_STATUS
    bpl _rc_idle               ; BUSY is bit 7
    lda irq.sof_counter
    sec
    sbc t_start
    cmp #TIMEOUT_TICKS
    bcc _rc_poll
    lda #1
    sta timed_out
_rc_idle
    lda irq.sof_counter
    sec
    sbc t_start
    sta ticks
    lda #0
    sta @l DMA_CTRL
    #acc8idx16
    ldx #msg_ticks
    jsr print_z
    lda ticks
    jsr hexout
    lda timed_out
    beq +
    ldx #msg_timeout
    jsr print_z
    lda #1
    sta any_bad
+   jsr verify
    #acc8idx16
    lda first_found
    bne _rc_bad
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline
    rts
_rc_bad
    lda #1
    sta any_bad
    ldx #msg_bad_n
    jsr print_z
    lda bad_count + 1
    jsr hexout
    lda bad_count
    jsr hexout
    jsr terminal.newline
    ldx #msg_row
    jsr print_z
    lda bad_row
    jsr hexout
    ldx #msg_col
    jsr print_z
    lda bad_col + 1
    jsr hexout
    lda bad_col
    jsr hexout
    ldx #msg_got
    jsr print_z
    lda bad_got
    jsr hexout
    ldx #msg_want
    jsr print_z
    lda bad_want
    jsr hexout
    jsr terminal.newline
    rts

; The player's copy, for the framebuffer at bank:0000. ENABLE and the mode
; first, then the registers, as dma_probe does; START is written later.
dma_program
    #all8
    lda #CTRL_ENABLE | CTRL_2D
    sta @l DMA_CTRL
    lda #<COPY_SRC_OFF
    sta @l DMA_SRC
    lda #>COPY_SRC_OFF
    sta @l DMA_SRC + 1
    lda bank
    sta @l DMA_SRC + 2
    lda #<COPY_DST_OFF
    sta @l DMA_DST
    lda #>COPY_DST_OFF
    sta @l DMA_DST + 1
    lda bank
    sta @l DMA_DST + 2
    lda #<W
    sta @l DMA_WIDTH
    lda #>W
    sta @l DMA_WIDTH + 1
    lda #<GROUPS
    sta @l DMA_HEIGHT
    lda #>GROUPS
    sta @l DMA_HEIGHT + 1
    lda #<STRIDE
    sta @l DMA_SSTRIDE
    lda #>STRIDE
    sta @l DMA_SSTRIDE + 1
    lda #<STRIDE
    sta @l DMA_DSTRIDE
    lda #>STRIDE
    sta @l DMA_DSTRIDE + 1
    rts

; Point p1 at bank:0000, row 0, rowv = row 0's first byte.
start_rows
    #all8
    stz p1
    stz p1 + 1
    lda bank
    sta p1 + 2
    stz row
    lda #3
    sta rowv
    rts

; p1 += 320 (carrying into the bank), rowv += 29, row += 1.
next_row
    #all16
    lda p1
    clc
    adc #W
    sta p1
    #all8
    lda p1 + 2
    adc #0
    sta p1 + 2
    lda rowv
    clc
    adc #29
    sta rowv
    inc row
    rts

; Every byte of the bitmap: row * 29 + col * 7 + 3. [p1],y with a 16-bit Y
; carries into the bank.
fill_pattern
    jsr start_rows
_fp_row
    #acc8idx16
    lda rowv
    ldy #0
-   sta [p1],y
    clc
    adc #7
    iny
    cpy #W
    bne -
    jsr next_row
    lda row
    cmp #H
    bne _fp_row
    rts

; After the copy: display row 4k (bitmap rows 32 + 4k) must hold row
; 4k+1's pattern; everything else its own.
verify
    #all16
    stz bad_count
    #all8
    stz first_found
    jsr start_rows
_vf_row
    #acc8idx16
    lda rowv
    sta wantv
    lda row
    sec
    sbc #TOP
    bcc _vf_cols               ; above the picture
    cmp #SHOWN
    bcs _vf_cols               ; below it
    and #3
    bne _vf_cols
    lda rowv                   ; a copied row: the next row's pattern
    clc
    adc #29
    sta wantv
_vf_cols
    ldy #0
-   lda [p1],y
    cmp wantv
    beq +
    jsr note_bad
+   lda wantv
    clc
    adc #7
    sta wantv
    iny
    cpy #W
    bne -
    jsr next_row
    lda row
    cmp #H
    bne _vf_row
    rts

; A = the wrong byte, Y = its column; acc8idx16 in and out.
note_bad
    sta got_v
    #all16
    inc bad_count
    #acc8idx16
    lda first_found
    bne +
    inc first_found
    lda row
    sta bad_row
    sty bad_col
    lda got_v
    sta bad_got
    lda wantv
    sta bad_want
+   rts

; A (8-bit) as two hex digits. acc8idx16; clobbers X.
hexout
    #acc8idx16
    pha
    lsr
    lsr
    lsr
    lsr
    #all16
    and #$000f
    tax
    #acc8idx16
    lda hexchars,x
    jsr terminal.write
    pla
    #all16
    and #$000f
    tax
    #acc8idx16
    lda hexchars,x
    jsr terminal.write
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

msg_title
    .text "DMA ROWS2D  (320X132 ROW DOUBLING AS ONE 2D DMA COPY)", 0
msg_what
    .text "320 WIDE X 44, STRIDE 1280: ROW 4K+1 -> ROW 4K", 0
msg_c1
    .text "1 BUF $040000 AT EDGE   ", 0
msg_c2
    .text "2 BUF $060000 AT EDGE   ", 0
msg_c3
    .text "3 BUF $040000 MID-FRAME ", 0
msg_c4
    .text "4 BUF $060000 MID-FRAME ", 0
msg_ticks
    .text "TICKS ", 0
msg_timeout
    .text " TIMEOUT", 0
msg_ok
    .text "  OK", 0
msg_bad_n
    .text "  BAD N=", 0
msg_row
    .text "    FIRST: BITMAP ROW ", 0
msg_col
    .text " COL ", 0
msg_got
    .text " GOT ", 0
msg_want
    .text " WANT ", 0
hexchars
    .text "0123456789ABCDEF"
msg_pass
    .text "DMA ROWS2D PASS", 0
msg_fail
    .text "DMA ROWS2D FAIL", 0

.include "../../../src/constants.asm"
.include "../../../src/macros/chip.asm"
.include "../../../src/irq.asm"
.include "../../../src/screen/video.asm"
.include "../../../src/screen/terminal.asm"
.endsection

.section dpage
p1          .fill 3, 0
.endsection

.section variables
bank        .byte 0
late        .byte 0
t_start     .byte 0
ticks       .byte 0
timed_out   .byte 0
any_bad     .byte 0
row         .byte 0
rowv        .byte 0
wantv       .byte 0
got_v       .byte 0
first_found .byte 0
bad_count   .word 0
bad_row     .byte 0
bad_col     .word 0
bad_got     .byte 0
bad_want    .byte 0
test_result .byte 0            ; $A5 pass, $FF fail, $00 not completed
.endsection
