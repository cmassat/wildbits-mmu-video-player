; ------------------------------------------------------------------
; Atari-style joystick input, polled once per frame.
;
; The F256 does not have a dedicated joystick register. Both DE-9 ports are
; wired to VIA0:
;
;   joystick 0 -> Port B        joystick 1 -> Port A
;
; VIA0 is page-0 $DC00, so with MOVE_IO set the flat addresses are $F01C0x.
; Confirmed twice over, against the F256 reference manual (chapter 12, "Game
; Controllers") and the f256wiki IO_Pages article:
;
;   https://f256wiki.wildbitscomputing.com/index.php?title=IO_Pages
;
;   bit    7       6        5        4       3      2      1     0
;          --   BUTTON2  BUTTON1  BUTTON0  RIGHT  LEFT   DOWN   UP
;
; **Switches are active low.** A closed switch reads 0, an open one reads 1, so
; an idle port reads $FF. `handle` inverts once into `state`, and everything
; downstream of that is active high.
;
; The DDR bits must be 0 for the ports to read as inputs -- `init` does that.
;
; Both ports are read and OR-ed together, so a stick in either socket drives the
; UI. The per-port values are kept in raw0/raw1 for diagnostics.
;
; Caveat worth knowing: on the F256k, Port B doubles as keyboard column 8, so
; joystick 0 can pick up matrix scanning. This board's keyboard is the separate
; optical controller at $F01DC0, so that sharing should not apply here -- but if
; raw0 ever shows bits moving on their own, use port 1 and set PORTS = 1.
;
; Produces the same KEY_* codes as the keyboard module (src/input/keys.asm), so
; a caller never learns which device the input came from:
;
;   stick directions -> KEY_UP / KEY_DOWN / KEY_LEFT / KEY_RIGHT
;   button 0         -> KEY_RETURN     (select)
;   button 1         -> KEY_BACKSPACE  (back)
;
; Usage:
;   jsr joy.init        once, after MOVE_IO is set
;   jsr joy.handle      once per frame
;   jsr joy.getkey      C=1 and A = key code, or C=0 if nothing is queued
;
; joy.state can be read directly instead, for held-direction auto-repeat.
; ------------------------------------------------------------------

; Which ports to merge: 0 = joystick 0 only, 1 = joystick 1 only, 2 = both.
JOY_PORTS = 2

; Bit masks within a port, after inversion.
JOY_UP      = $01
JOY_DOWN    = $02
JOY_LEFT    = $04
JOY_RIGHT   = $08
JOY_BUTTON0 = $10
JOY_BUTTON1 = $20
JOY_BUTTON2 = $40
JOY_ALL     = $7f       ; bit 7 is not connected

; Level-scan one control, with the per-control latch doing edge detection.
;
; Same shape as the keyboard's scan_key: the pressed path returns from inside
; the macro, the released path falls out of the bottom, so **every invocation
; must be followed by its own rts**.
;
; Entry: 8-bit A/X/Y, joy.state already built.
scan_joy .macro bit_mask, latch_addr, char
    lda joy.state
    and #\bit_mask
    beq _skip
    lda \latch_addr
    cmp #\char
    beq _end                ; still held, already queued
    lda #\char
    sta \latch_addr
    jsr joy.add2buffer
_end
    rts
_skip
    stz \latch_addr         ; released, so the next push queues again
.endmacro

joy .namespace

; VIA0. Page-0 $DC00 with MOVE_IO set.
VIA_IORB = $F01C00          ; joystick 0 data
VIA_IORA = $F01C01          ; joystick 1 data
VIA_DDRB = $F01C02
VIA_DDRA = $F01C03

BUFFER_LEN = 20

.section code

; ------------------------------------------------------------
; Both VIA ports to input, then clear the queue and every latch.
; Must run after MOVE_IO is set, or $F01C0x does not decode.
; ------------------------------------------------------------
init
    #push_reg
    #all8

    ; 0 = input. Without this the port may drive its own pins and read back
    ; whatever was last written rather than the switch state.
    ; stz has no long addressing mode, so these have to go through A.
    lda #$00
    sta VIA_DDRB
    sta VIA_DDRA

    ldx #0
_clear_buf
    stz buffer,x
    inx
    cpx #BUFFER_LEN
    bne _clear_buf

    stz pending
    stz state
    lda #$ff                ; idle level, so a dump before the first poll reads
    sta raw0                ; as "nothing pressed" rather than "everything"
    sta raw1

    stz latch_up
    stz latch_down
    stz latch_left
    stz latch_right
    stz latch_fire
    stz latch_back

    #pull_reg
    rts

; ------------------------------------------------------------
; Read the ports, normalise to active high, and queue what changed.
; Call once per frame.
; ------------------------------------------------------------
handle
    #push_reg
    #all8

.if JOY_PORTS == 1
    lda #$ff
    sta raw0
.else
    lda VIA_IORB
    sta raw0
.endif

.if JOY_PORTS == 0
    lda #$ff
    sta raw1
.else
    lda VIA_IORA
    sta raw1
.endif

    ; Active low on the wire, active high from here on.
    lda raw0
    eor #$ff
    sta state
    lda raw1
    eor #$ff
    ora state
    and #JOY_ALL
    sta state

    jsr scan_all
    #pull_reg
    rts

scan_all
    jsr scan_up
    jsr scan_down
    jsr scan_left
    jsr scan_right
    jsr scan_fire
    jsr scan_back
    rts

; Each of these needs the trailing rts -- see the note on the macro.
scan_up
    #scan_joy JOY_UP, latch_up, KEY_UP
    rts

scan_down
    #scan_joy JOY_DOWN, latch_down, KEY_DOWN
    rts

scan_left
    #scan_joy JOY_LEFT, latch_left, KEY_LEFT
    rts

scan_right
    #scan_joy JOY_RIGHT, latch_right, KEY_RIGHT
    rts

scan_fire
    #scan_joy JOY_BUTTON0, latch_fire, KEY_RETURN
    rts

scan_back
    #scan_joy JOY_BUTTON1, latch_back, KEY_BACKSPACE
    rts

; ------------------------------------------------------------
; Append A to the queue. A zero byte marks a free slot, so a full queue drops
; the event rather than overwriting one already waiting.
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
; Pop the oldest event.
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
; Drop everything queued. Latches are left alone, so a direction held across
; the call will not re-queue until it is released.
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

.endsection

.section variables
raw0    .byte $ff           ; last VIA Port B read, as it came off the wire
raw1    .byte $ff           ; last VIA Port A read
state   .byte 0             ; both ports merged and inverted: 1 = pressed
buffer  .fill BUFFER_LEN, 0
pending .byte 0

latch_up    .byte 0
latch_down  .byte 0
latch_left  .byte 0
latch_right .byte 0
latch_fire  .byte 0
latch_back  .byte 0
.endsection

.endnamespace
