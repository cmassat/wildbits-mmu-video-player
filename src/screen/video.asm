video .namespace
.section code
clear_text
    #push_reg
    #all8
    lda #2 
    sta MMU_IO_CTRL
    lda #' '
    ldx #0
_loop
    sta $c000,x
    sta $c100,x 
    sta $c200,x 
    sta $c300,x 
    sta $c400,x
    sta $c500,x
    sta $c600,x
    sta $c700,x
    sta $c800,x 
    sta $c900,x 
    sta $ca00,x 
    sta $cb00,x 
    sta $cc00,x 
    sta $cd00,x 
    sta $ce00,x 
    sta $cf00,x 
    sta $d000,x
    sta $d100,x 
    sta $d200,x 
    inx 
    cpx #0 
    bne _loop 
    lda #1 
    sta MMU_IO_CTRL
    #pull_reg
    rts 

 ; Geometry and the buffer addresses live in constants.asm.
FONT_ADDR = $F0A000
; LUT offsets and B,G,R,padding layout retained from src/text.asm.
;
; FG_LUT0 and BG_LUT0 are MEASURED (tests/e2e/memtext_probe, 2026-11-19).
; FG_LUT1 and BG_LUT1 are WRONG: a cell selecting LUT 1 (attribute bits 2-3)
; shows black even after these addresses are written. LUT 1 lives somewhere
; else, not yet found. mode_text_ext still writes them, harmlessly.
FG_LUT0 = $F08000
FG_LUT1 = $F08400               ; NOT where LUT 1 is -- see above
BG_LUT0 = $F08800
BG_LUT1 = $F08C00               ; NOT where LUT 1 is -- see above

; Core2x VICKY border registers in the flat I/O map.
BRDR_CTRL   = $F01004
BRDR_BLUE   = $F01005
BRDR_GREEN  = $F01006
BRDR_RED    = $F01007
BRDR_WIDTH  = $F01008
BRDR_HEIGHT = $F01009

mode_text_ext
    #push_reg
    #all8

    ; Every program starts borderless unless it explicitly opts in afterward.
    ; VICKY register state may survive loading a new PGZ without a hard reset.
    lda #$00
    sta BRDR_CTRL

    ; Disable memory text while initializing it.
    lda #$00
    sta $F01300
    sta $F01301              ; cursor off, 8x8

    ; Load the supplied 8x8 font into memory-text font bank 0.
    #acc8idx16
    ldx #$0000
_font
    lda @l font_data,x
    sta FONT_ADDR,x
    inx
    cpx #$0800
    bne _font

    ; Lay down a real palette. Previously every one of the 256 entries in all
    ; four LUTs held the same colour, so a per-cell colour index could not
    ; change anything on screen.
    ;
    ; All four LUTs get the same table, which means the per-cell FG/BG
    ; LUT-select attribute bits do not alter the colour and a caller only has
    ; to think about the index. Indices 1 and 2 keep the cyan-on-orange this
    ; project has always used, so existing output looks unchanged.
    #acc8idx16
    ldx #$0000
_lut_palette
    lda palette_data,x
    sta FG_LUT0,x
    sta FG_LUT1,x
    sta BG_LUT0,x
    sta BG_LUT1,x
    inx
    cpx #PALETTE_BYTES
    bne _lut_palette

    ; Everything above the palette reads black rather than a stale colour.
    lda #$00
_lut_rest
    sta FG_LUT0,x
    sta FG_LUT1,x
    sta BG_LUT0,x
    sta BG_LUT1,x
    inx
    cpx #$0400
    bne _lut_rest

    ; Clear to spaces, font bank 0, LUTs 0. The whole text buffer, not just
    ; the visible screen: rows scroll in from below the window and have to
    ; already hold spaces.
    #all16
    ldx #$0000
_fill
    lda #$0020
    sta TEXT_ADDR,x
    inx
    inx
    cpx #TEXT_BYTES
    bne _fill

    ; Colour does not scroll, so one screen is enough.
    ldx #$0000
_fill_color
    lda #$0102              ; foreground index 1, background index 2
    sta COLOR_ADDR,x
    inx
    inx
    cpx #SCREEN_BYTES
    bne _fill_color

    #all8
    lda #<TEXT_ADDR
    sta $F01304
    lda #>TEXT_ADDR
    sta $F01305
    lda #`TEXT_ADDR
    sta $F01306
    lda #<COLOR_ADDR
    sta $F01308
    lda #>COLOR_ADDR
    sta $F01309
    lda #`COLOR_ADDR
    sta $F0130A

    ; Preserve resolution and other display settings, enable memory text BG.
    lda $F01001
    ora #$C0
    sta $F01001
    lda $F01000
    and #$7F                ; video scanning on
    ora #$01                ; text enabled
    sta $F01000
    lda #$01                ; memory text enabled, 8x8
    sta $F01300

    #pull_reg
    rts

; Frame the browser with one 8x8 text cell on every edge. The colour is a
; muted blue that separates the dark navy content area from the display edge
; without competing with the cyan selection bar.
border_on
    #push_reg
    #all8
    lda #$50
    sta BRDR_BLUE
    lda #$28
    sta BRDR_GREEN
    lda #$08
    sta BRDR_RED
    lda #8
    sta BRDR_WIDTH
    sta BRDR_HEIGHT
    lda #$01
    sta BRDR_CTRL
    #pull_reg
    rts

; Snapshot after initialization. CPU reads extended addresses and stores the
; results in low RAM. Dump $8000, count $40, after running this build.
; +$00 text bytes, +$10 color bytes, +$20 controller registers $F01300-0F
; +$30 "MTXT" completion marker, +$34 MMU controls, +$36 VICKY controls.
capture_text_state
    #push_reg
    #acc8idx16
    ldx #$0000
_capture
    lda TEXT_ADDR,x
    sta @l text_snapshot,x
    lda COLOR_ADDR,x
    sta @l text_snapshot+$10,x
    lda $F01300,x
    sta @l text_snapshot+$20,x
    inx
    cpx #$0010
    bne _capture

    lda MMU_MEM_CTRL
    sta @l text_snapshot+$34
    lda MMU_IO_CTRL
    sta @l text_snapshot+$35
    lda $F01000
    sta @l text_snapshot+$36
    lda $F01001
    sta @l text_snapshot+$37

    ; Write the marker last so it identifies a completed capture.
    lda #$4D
    sta @l text_snapshot+$30
    lda #$54
    sta @l text_snapshot+$31
    lda #$58
    sta @l text_snapshot+$32
    lda #$54
    sta @l text_snapshot+$33
    #pull_reg
    rts

; LUT entries are four bytes in **B, G, R, padding** order -- not RGB. Getting
; that backwards is an easy and very confusing mistake.
palette_data
    .byte $00, $00, $00, $00    ; 0 black
    .byte $ff, $ff, $00, $00    ; 1 cyan    (the long-standing foreground)
    .byte $00, $80, $ff, $00    ; 2 orange  (the long-standing background)
    .byte $ff, $ff, $ff, $00    ; 3 white
    .byte $00, $00, $ff, $00    ; 4 red
    .byte $00, $ff, $00, $00    ; 5 green
    .byte $00, $ff, $ff, $00    ; 6 yellow
    .byte $ff, $00, $00, $00    ; 7 blue
    .byte $80, $80, $80, $00    ; 8 grey
    .byte $30, $18, $08, $00    ; 9 dark navy
palette_end
PALETTE_BYTES = palette_end - palette_data

font_data
    .binary "../f256_bigblue-charset.fnt"
.endsection
.section variables
text_snapshot
    .fill $40, 0
.endsection
.endnamespace
