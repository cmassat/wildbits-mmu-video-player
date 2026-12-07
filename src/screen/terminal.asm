terminal .namespace
.section code

; ------------------------------------------------------------
; Cursor to the top-left of the buffer, window back to offset 0.
; ------------------------------------------------------------
home
    #push_reg
    #all8
    stz cursor_x
    stz cursor_y

    #all16
    stz base_off
    lda #(TEXT_ADDR & $ffff)
    sta screen_pos
    sta base_addr
    #all8
    lda #`TEXT_ADDR
    sta screen_pos + 2
    sta base_addr + 2
    lda #1
    sta base_dirty          ; ISR pushes it at the next start of frame
    #pull_reg
    rts

; ------------------------------------------------------------
; Write the a register to the screen, a byte at a time.
; Must be called with an 8 bit accumulator.
; ------------------------------------------------------------
write
    #push_reg
    #acc8idx16
    ldy #0
    sta [screen_pos],y      ; character byte; the attribute byte is left alone

    ; Next cell. Rows are contiguous in the buffer, so crossing a row costs
    ; nothing here. The whole buffer is inside one bank (checked in
    ; constants.asm), so this add can never carry into screen_pos + 2.
    #all16
    lda screen_pos
    clc
    adc #2
    sta screen_pos

    #all8
    inc cursor_x
    lda cursor_x
    cmp #SCREEN_COLS
    bcc _done
    stz cursor_x
    inc cursor_y
    lda cursor_y
    cmp #SCREEN_ROWS
    bcc _done
    jsr scroll_up
_done
    #pull_reg
    rts

; ------------------------------------------------------------
; End the current line: move to column 0 of the next row.
;
; Rows are contiguous in the buffer, so this is just an add. Afterwards
; screen_pos points at the row below the window, which is exactly the state
; scroll_up expects -- the same contract write relies on.
; ------------------------------------------------------------
newline
    #push_reg
    #all8
    lda #SCREEN_COLS
    sec
    sbc cursor_x            ; cells left in this row
    #all16
    and #$00ff              ; the 8-bit subtract left junk in the high byte
    asl a                   ; two bytes per cell
    clc
    adc screen_pos
    sta screen_pos
    #all8
    stz cursor_x
    inc cursor_y
    lda cursor_y
    cmp #SCREEN_ROWS
    bcc _nl_done
    jsr scroll_up
_nl_done
    #pull_reg
    rts

; ------------------------------------------------------------
; The cursor has run off the bottom. Advance the visible window by one row
; instead of moving 9440 bytes of text.
;
; On entry screen_pos already points at the row below the window, which is
; exactly the row about to become the new bottom row, so the write pointer
; needs no adjustment at all.
; ------------------------------------------------------------
scroll_up
    #push_reg
    #all16
    lda base_off
    cmp #SCROLL_LIMIT + 1
    bcc _advance
    jsr compact             ; window home, screen_pos rebased

_advance
    #all16
    lda base_off
    clc
    adc #ROW_BYTES
    sta base_off
    clc
    adc #(TEXT_ADDR & $ffff)

    ; Interrupts off for the handoff only: on_vblank reads base_addr as soon
    ; as it sees base_dirty, and must never see half of a new value.
    sei
    sta base_addr
    #all8
    lda #`TEXT_ADDR
    sta base_addr + 2
    lda #1
    sta base_dirty
    cli

    jsr clear_row           ; the row scrolling in at the bottom
    #all8
    lda #SCREEN_ROWS - 1
    sta cursor_y
    stz cursor_x
    #pull_reg
    rts

; ------------------------------------------------------------
; The window has walked to the top of the buffer. Move the visible screen
; back to offset 0 in a single MVN pass and reset the window.
;
; ~67,000 cycles, run once every SCROLL_LIMIT/ROW_BYTES rows. The destination
; is entirely outside the visible window, and the source is left untouched, so
; nothing on screen changes while this runs -- the display keeps showing the
; old window until on_vblank moves the base.
; ------------------------------------------------------------
compact
    #push_reg
    phb
    #all16
    lda base_off
    clc
    adc #(TEXT_ADDR & $ffff)
    tax                             ; source offset
    ldy #(TEXT_ADDR & $ffff)        ; destination offset
    lda #SCREEN_BYTES - 1           ; MVN moves count + 1 bytes
    mvn `TEXT_ADDR, `TEXT_ADDR
    plb                             ; MVN leaves DBR = destination bank

    #all16
    stz base_off
    lda #((TEXT_ADDR & $ffff) + SCREEN_BYTES)
    sta screen_pos                  ; the row below the window, as before
    #all8
    lda #`TEXT_ADDR
    sta screen_pos + 2
    #pull_reg
    rts

; ------------------------------------------------------------
; Blank the row starting at screen_pos, without moving it.
; Only the character bytes are touched: the attribute bytes are zeroed by
; mode_text_ext and nothing here ever writes them.
; ------------------------------------------------------------
clear_row
    #push_reg
    #acc8idx16
    ldy #0
    lda #' '
_loop
    sta [screen_pos],y
    iny
    iny
    cpy #ROW_BYTES
    bne _loop
    #pull_reg
    rts

; ------------------------------------------------------------
; Called from sof_irq. The text base register may only change between frames
; or the display tears mid-scan, so scroll_up sets base_dirty and the register
; write lands here.
;
; Entered with an 8 bit accumulator, DBR = program bank, D = 0.
; ------------------------------------------------------------
on_vblank
    lda base_dirty
    beq _done
    stz base_dirty
    lda base_addr
    sta $F01304
    lda base_addr + 1
    sta $F01305
    lda base_addr + 2
    sta $F01306
_done
    rts

.endsection

.section dpage
screen_pos
    .byte 0,0,0
base_off
    .byte 0,0
.endsection

.section variables
cursor_x
    .byte 0
cursor_y
    .byte 0
base_addr
    .byte 0,0,0
base_dirty
    .byte 0
.endsection

.endnamespace
