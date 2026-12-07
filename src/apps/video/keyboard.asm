; Built-in optical keyboard for Core2x 02020112+.
; Matches apps/keyboard/kb.asm: check FIFO_EMPTY (status bit 0), then read
; exactly 16 bytes, with no priming read. Row N header is data[2*N], and
; its key bits are data[2*N+1]. The older shared driver uses 17 bytes and
; offsets shifted by one, so keep this adapter local to the video player.
; WASD/arrows, Return and Backspace feed the same queue as the joystick.
; Each key has a latch to queue one event per press, reset on release.

DEBUG_KEY_MATRIX = 0

; Key codes live in src/input/keys.asm, which must be included first. They are
; shared with the joystick module so a caller never learns which device an
; event came from.

; Level-scan one key, with the per-key latch doing edge detection.
;
; Note the shape: the macro's released path falls straight out of the bottom,
; so **every invocation must be followed by its own rts**. The pressed path
; returns from inside the macro.
;
; Entry: 8-bit A/X/Y.
scan_key .macro data_addr, bit_mask, latch_addr, char
    lda \data_addr
    and #\bit_mask
    cmp #\bit_mask
    bne _skip
    lda \latch_addr
    cmp #\char
    beq _end                ; still held, already queued
    lda #\char
    sta \latch_addr
    jsr kb.add2buffer
_end
    rts
_skip
    stz \latch_addr         ; released, so the next press queues again
.endmacro

kb .namespace

DATA_REG      = $F01DC0
STATUS_REG    = $F01DC1
EVENT_CNT_REG = $F01DC2     ; not used here, documented for the debug view

DATA_BYTES = 16
BUFFER_LEN = 20

.section code

; ------------------------------------------------------------
; Zero the raw matrix bytes, the queue and every latch.
; ------------------------------------------------------------
init
    #push_reg
    #all8

    ldx #0
_clear_data
    stz data,x
    inx
    cpx #DATA_BYTES
    bne _clear_data

    ldx #0
_clear_buf
    stz buffer,x
    inx
    cpx #BUFFER_LEN
    bne _clear_buf

    stz pending
    stz last_status
    stz latch_w
    stz latch_s
    stz latch_a
    stz latch_d
    stz latch_up
    stz latch_down
    stz latch_left
    stz latch_right
    stz latch_return
    stz latch_bs

    #pull_reg
    rts

; ------------------------------------------------------------
; Poll the controller and queue whatever changed. Call once per frame.
; Status bit 0 means the FIFO is empty, so that pass is skipped. The value is kept in last_status
; either way: if bit 0 is always set, nothing is scanned, and that is the
; first thing to check when no key registers at all.
; ------------------------------------------------------------
handle
    #push_reg
    #all8
    lda STATUS_REG
    sta last_status
    and #$01                   ; FIFO_EMPTY; ignore independent status bits
    bne _end
    jsr getChar
    jsr scan_all
_end
    #pull_reg
    rts

; ------------------------------------------------------------
; 16 consecutive reads of the same register. The controller advances its
; internal pointer per read, so these cannot be a loop over an index.
; Entry: 8-bit A.
; ------------------------------------------------------------
getChar
    lda DATA_REG
    sta data + 0
    lda DATA_REG
    sta data + 1
    lda DATA_REG
    sta data + 2
    lda DATA_REG
    sta data + 3
    lda DATA_REG
    sta data + 4
    lda DATA_REG
    sta data + 5
    lda DATA_REG
    sta data + 6
    lda DATA_REG
    sta data + 7
    lda DATA_REG
    sta data + 8
    lda DATA_REG
    sta data + 9
    lda DATA_REG
    sta data + 10
    lda DATA_REG
    sta data + 11
    lda DATA_REG
    sta data + 12
    lda DATA_REG
    sta data + 13
    lda DATA_REG
    sta data + 14
    lda DATA_REG
    sta data + 15
    rts

scan_all
    jsr scan_w
    jsr scan_s
    jsr scan_a
    jsr scan_d
    jsr scan_up
    jsr scan_down
    jsr scan_left
    jsr scan_right
    jsr scan_return
    jsr scan_bs
    rts

; Each of these needs the trailing rts -- see the note on the macro.

; WASD. Not shift-gated, so Shift+W is still Up -- harmless here, and it keeps
; the scan a single masked compare.
scan_w
    #scan_key data + 03, $02, latch_w, KEY_UP
    rts

scan_s
    #scan_key data + 03, $20, latch_s, KEY_DOWN
    rts

scan_a
    #scan_key data + 03, $04, latch_a, KEY_LEFT
    rts

scan_d
    #scan_key data + 05, $04, latch_d, KEY_RIGHT
    rts

scan_up
    #scan_key data + 01, $80, latch_up, KEY_UP
    rts

scan_down
    #scan_key data + 00, $01, latch_down, KEY_DOWN
    rts

scan_left
    #scan_key data + 01, $04, latch_left, KEY_LEFT
    rts

scan_right
    #scan_key data + 12, $01, latch_right, KEY_RIGHT
    rts

scan_return
    #scan_key data + 01, $02, latch_return, KEY_RETURN
    rts

scan_bs
    #scan_key data + 15, $02, latch_bs, KEY_BACKSPACE
    rts

; ------------------------------------------------------------
; Append A to the queue. A zero byte marks a free slot, so a full queue drops
; the key rather than overwriting one already waiting.
; Entry: 8-bit A/X/Y, A = key code. Preserves X and Y; A is returned unchanged.
; ------------------------------------------------------------
add2buffer
    sta pending
    phy
    ldy #0
_find
    lda buffer,y
    beq _write
    iny
    cpy #BUFFER_LEN
    bne _find
    bra _done               ; queue full
_write
    lda pending
    sta buffer,y
_done
    ply
    lda pending
    rts

; ------------------------------------------------------------
; Pop the oldest key.
; Entry: 8-bit A/X/Y. Preserves X and Y.
; Exit:  C=1 and A = key code, or C=0 and A undefined when the queue is empty.
; ------------------------------------------------------------
getkey
    phx
    phy
    lda buffer
    beq _empty

    sta pending
    ldx #1
    ldy #0
_shift
    lda buffer,x
    sta buffer,y
    inx
    iny
    cpx #BUFFER_LEN
    bne _shift
    ; The shift vacates the last slot. add2buffer treats a zero byte as free,
    ; so a stale copy left there would occupy it permanently.
    stz buffer + BUFFER_LEN - 1

    lda pending
    ply
    plx
    sec
    rts
_empty
    ply
    plx
    clc
    rts

; ------------------------------------------------------------
; Drop everything queued. Latches are left alone, so a key held across the call
; will not re-queue until it is released.
; Entry: 8-bit A/X/Y.
; ------------------------------------------------------------
clear_buffer
    #push_reg
    #all8
    ldx #0
_loop
    stz buffer,x
    inx
    cpx #BUFFER_LEN
    bne _loop
    #pull_reg
    rts

.if DEBUG_KEY_MATRIX
; ------------------------------------------------------------
; Live view of all 16 raw matrix bytes so an unknown key can be identified
; rather than guessed at: hold the key and watch which byte changes, and to
; what. Row 56 is the byte index, row 57 the value.
;
; Writes the memory-text plane directly -- 2 bytes per cell, character in the
; even byte -- because this has to work before any screen module exists.
; ------------------------------------------------------------
MATRIX_ROW  = 56
MATRIX_CELL = TEXT_ADDR + (MATRIX_ROW * SCREEN_COLS * 2)

show_matrix
    #push_reg
    #acc8idx16

    ldx #0                  ; byte index
_col
    phx

    txa                     ; index, as two hex digits on row 56
    jsr _digits
    ldy _cell_off
    sty _dst
    lda _hi
    sta MATRIX_CELL,y
    lda _lo
    sta MATRIX_CELL + 2,y

    plx
    phx
    lda data,x              ; value, as two hex digits on row 57
    jsr _digits
    ldy _cell_off
    lda _hi
    sta MATRIX_CELL + (SCREEN_COLS * 2),y
    lda _lo
    sta MATRIX_CELL + (SCREEN_COLS * 2) + 2,y

    #all16
    lda _cell_off
    clc
    adc #6                  ; two digits plus a gap
    sta _cell_off
    #acc8idx16

    plx
    inx
    cpx #DATA_BYTES
    bne _col

    stz _cell_off
    #pull_reg
    rts

; A -> _hi/_lo as ASCII hex. Entry 8-bit A, 16-bit X. Clobbers A.
_digits
    pha
    lsr
    lsr
    lsr
    lsr
    tay
    lda _hexchars,y
    sta _hi
    pla
    and #$0f
    tay
    lda _hexchars,y
    sta _lo
    rts

_hexchars
    .text "0123456789ABCDEF"
.endif

.endsection

.section variables
data    .fill DATA_BYTES, 0
buffer  .fill BUFFER_LEN, 0
pending .byte 0
; Last value read from STATUS_REG, refreshed every handle call.
last_status .byte 0

latch_w      .byte 0
latch_s      .byte 0
latch_a      .byte 0
latch_d      .byte 0
latch_up     .byte 0
latch_down   .byte 0
latch_left   .byte 0
latch_right  .byte 0
latch_return .byte 0
latch_bs     .byte 0

.if DEBUG_KEY_MATRIX
_cell_off .word 0
_dst      .word 0
_hi       .byte 0
_lo       .byte 0
.endif
.endsection

.endnamespace
