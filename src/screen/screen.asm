; ------------------------------------------------------------------
; Random-access cell writes for Core2x memory-text mode.
;
; `terminal` is the scrolling stream writer -- write a byte, wrap, scroll. This
; module is the other half: absolute (x,y) positioning for a fixed full-screen
; UI that must never scroll. The two share the same buffers but not the same
; cursor, so a caller picks one and stays with it. `terminal.home` once, then
; only `screen.*`, keeps base_off at 0 and the two planes aligned.
;
; Format, from the Core2x short-form spec, "NEW Memory Text Controller".
; Both planes are **16 bits per cell**, little-endian, so cell n is at +2n.
;
;   TEXT plane ($F01304 base, TEXT_ADDR)
;     [7:0]   ASCII character            -> even byte
;     [8]     font bank select 0         -> odd byte, bit 0
;     [9]     font bank select 1         -> odd byte, bit 1
;     [10]    foreground LUT choice      -> odd byte, bit 2
;     [11]    background LUT choice      -> odd byte, bit 3
;     [12]    FONT INVERSION ENABLE      -> odd byte, bit 4
;     [13]    font flashing enable       -> odd byte, bit 5
;
;   COLOUR plane ($F01308 base, COLOR_ADDR)
;     [7:0]   background index into BG LUT  -> even byte
;     [15:8]  foreground index into FG LUT  -> odd byte
;
; **The highlight bar is the inversion bit**, not a colour rewrite. Setting bit
; 4 of a cell's attribute byte swaps its foreground and background without
; touching the character or the colour plane, so a selection bar is one
; read-modify-write per cell and needs no palette at all.
;
; The whole visible screen is 9,600 bytes and sits inside one bank, so every
; access here is long-indexed off TEXT_ADDR / COLOR_ADDR with a 16-bit X.
;
; Usage:
;   lda #col / jsr screen.set_x
;   lda #row / jsr screen.set_y
;   jsr screen.goto_xy
;   lda #'A' / jsr screen.put_char        ; advances one cell
;
; pos_x / pos_y are words so that goto_xy can read them 16-bit, but only the low
; byte is ever meaningful. Go through set_x / set_y rather than storing them
; directly: they are the only place that knows the high byte has to be cleared,
; and a forgotten `stz pos_x + 1` produces a wild offset that nothing here
; bounds-checks.
; ------------------------------------------------------------------

screen .namespace

; Attribute bits, in the odd byte of a text cell.
ATTR_FONT_BANK0 = $01
ATTR_FONT_BANK1 = $02
ATTR_FG_LUT1    = $04
ATTR_BG_LUT1    = $08
ATTR_INVERT     = $10
ATTR_FLASH      = $20

; Palette indices laid down by video.mode_text_ext. 1 and 2 are the colours
; this project has always used, kept at those slots so existing output is
; unchanged.
COLOR_BLACK  = 0
COLOR_CYAN   = 1
COLOR_ORANGE = 2
COLOR_WHITE  = 3
COLOR_RED    = 4
COLOR_GREEN  = 5
COLOR_YELLOW = 6
COLOR_BLUE   = 7
COLOR_GREY   = 8
COLOR_DARK_NAVY = 9

; A colour-plane word: foreground in the high byte, background in the low.
DEFAULT_COLOR = (COLOR_WHITE << 8) | COLOR_DARK_NAVY


.section code

; ------------------------------------------------------------
; Store the column in A, clearing the high byte the caller would otherwise have
; to remember. The one routine that knows pos_x is wider than its range.
;
; #push_reg pushes A without destroying it, and #pull_reg restores P before the
; pulls, so the width change in between is safe and A survives.
; Entry: 8-bit A = column. Preserves A/X/Y.
; ------------------------------------------------------------
set_x
    #push_reg
    #all8
    sta pos_x
    stz pos_x + 1
    #pull_reg
    rts

; ------------------------------------------------------------
; Store the row in A, clearing the high byte. See set_x.
; Entry: 8-bit A = row. Preserves A/X/Y.
; ------------------------------------------------------------
set_y
    #push_reg
    #all8
    sta pos_y
    stz pos_y + 1
    #pull_reg
    rts

; ------------------------------------------------------------
; Compute the byte offset of (pos_x, pos_y) into offset.
;
; offset = (pos_y * SCREEN_COLS + pos_x) * 2, and SCREEN_COLS is 80, so the
; multiply is (y<<6) + (y<<4). Max is 59*80+79 = 4799 cells, 9,598 bytes, which
; is why a 16-bit offset is enough.
;
; Entry: pos_x / pos_y set, normally through set_x / set_y. Preserves A/X/Y.
; ------------------------------------------------------------
goto_xy
    #push_reg
    #all16
    lda pos_y
    asl
    asl
    asl
    asl                     ; y * 16
    sta tmp
    lda pos_y
    asl
    asl
    asl
    asl
    asl
    asl                     ; y * 64
    clc
    adc tmp                 ; y * 80
    clc
    adc pos_x
    asl                     ; two bytes per cell
    sta offset
    #pull_reg
    rts

; ------------------------------------------------------------
; Write the character in A at offset, leaving the attribute byte alone, then
; advance one cell.
; Entry: 8-bit A. Preserves A/X/Y.
; ------------------------------------------------------------
put_char
    #push_reg
    #acc8idx16
    ldx offset
    sta TEXT_ADDR,x
    #all16
    lda offset
    clc
    adc #2
    sta offset
    #pull_reg
    rts

; ------------------------------------------------------------
; Write a NUL-terminated string from offset onward.
; Entry: 8-bit A, 16-bit X = bank-0 address of the string. Preserves A/X/Y.
; ------------------------------------------------------------
put_string
    #push_reg
    #acc8idx16
_ps_loop
    lda @w 0,x
    beq _ps_done
    jsr put_char
    inx
    bra _ps_loop
_ps_done
    #pull_reg
    rts

; ------------------------------------------------------------
; Blank the visible screen: spaces, no attributes, default colours. Leaves
; offset at the top left.
;
; Only one screen, unlike video.mode_text_ext which fills the whole taller
; scroll buffer -- this module never scrolls, so the rows below the window are
; not its business.
; Entry/exit: preserves A/X/Y.
; ------------------------------------------------------------
clear
    #push_reg
    #all16

    ldx #0
    lda #$0020              ; space, attribute 0
_cl_text
    sta TEXT_ADDR,x
    inx
    inx
    cpx #SCREEN_BYTES
    bne _cl_text

    ldx #0
    lda #DEFAULT_COLOR
_cl_color
    sta COLOR_ADDR,x
    inx
    inx
    cpx #SCREEN_BYTES
    bne _cl_color

    stz offset
    #pull_reg
    rts

; ------------------------------------------------------------
; Point offset at column 0 of the row in A. Shared by the row_* routines, so it
; cannot be a _local label -- those are scoped to the preceding global one.
; Entry: 8-bit A = row. Clobbers pos_x/pos_y.
; ------------------------------------------------------------
row_start
    #all8
    jsr set_y               ; A is preserved across set_y
    lda #0
    jsr set_x
    jsr goto_xy
    rts

; ------------------------------------------------------------
; Set the inversion attribute across a whole row -- the selection bar.
; The characters and the colour plane are untouched, so this can be applied and
; removed without redrawing the text.
; Entry: 8-bit A = row. Preserves A/X/Y.
; ------------------------------------------------------------
row_highlight
    #push_reg
    jsr row_start
    #acc8idx16
    ldx offset
    ldy #SCREEN_COLS
_rh_loop
    lda TEXT_ADDR + 1,x
    ora #ATTR_INVERT
    sta TEXT_ADDR + 1,x
    inx
    inx
    dey
    bne _rh_loop
    #pull_reg
    rts

; ------------------------------------------------------------
; Clear the inversion attribute across a whole row.
; Entry: 8-bit A = row. Preserves A/X/Y.
; ------------------------------------------------------------
row_normal
    #push_reg
    jsr row_start
    #acc8idx16
    ldx offset
    ldy #SCREEN_COLS
_rn_loop
    lda TEXT_ADDR + 1,x
    and #$ff ^ ATTR_INVERT
    sta TEXT_ADDR + 1,x
    inx
    inx
    dey
    bne _rn_loop
    #pull_reg
    rts

; ------------------------------------------------------------
; Set the colour of a whole row from fg / bg.
; Entry: 8-bit A = row, fg and bg set. Preserves A/X/Y.
; ------------------------------------------------------------
row_color
    #push_reg
    jsr row_start
    #acc8idx16
    ldx offset
    ldy #SCREEN_COLS
_rc_loop
    lda bg
    sta COLOR_ADDR,x        ; [7:0] background
    lda fg
    sta COLOR_ADDR + 1,x    ; [15:8] foreground
    inx
    inx
    dey
    bne _rc_loop
    #pull_reg
    rts

.endsection

.section variables
; Only the low byte of each position is meaningful. They are words so that
; goto_xy can read them 16-bit without picking up a neighbouring variable; set_x
; and set_y are what keep the unused high byte at zero.
pos_x  .word 0
pos_y  .word 0
offset .word 0
tmp    .word 0
fg     .byte COLOR_WHITE
bg     .byte COLOR_DARK_NAVY
.endsection

.endnamespace
