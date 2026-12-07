.autsiz

; ------------------------------------------------------------------
; sd_seek -- does fat.stream_seek land in the right place, and how long
; does a jump take?
;
; Reads seek.bin from the card root (make_seek_bin.py writes it): 65,536
; sectors, the last one 412 bytes. Sector k holds k in bytes 0-3, then byte
; i = (i + seed) & 255 with seed = (3 * (k & 255) + (k >> 8)) & 255, so every
; sector can be checked here without the file.
;
; Checks, in this order (each prints OK):
;   S1  open, stream_fast (the file must be in one piece), sectors 0-15
;   J1  1,024 jumps to pseudo-random sectors, forwards and back: the sector
;       jumped to and the one after it must both be right
;   E1  jump to the last sector: 412 bytes, then end of file
;   E2  jump after end of file (no read running) to sector 0: 0 then 1
;   E3  jumps to sector 65,536 and 2^23 are refused (why 2), and the stream
;       carries on with sector 2 as if they never happened
;   T1  time 2,048 sequential sectors (stream_next only)
;   T2  time 2,048 jumps, each stream_seek + the first stream_next
;   E4  after fat.stream_stop a jump is refused (why 1)
;
; T1/T2 print the 60 Hz ticks taken and the microseconds per sector and per
; jump. JUMP COST is T2 - T1 per jump: what a jump adds over reading the next
; sector in sequence. SLOW counts jumps that spanned 2 or more ticks (over
; 16.7 ms), MAX is the most ticks one jump spanned.
;
; Failure codes (FAIL NN, then K= the sector, GOT= its first two bytes,
; WHY= fat.seek_why, ST= fat.status, SN= fat.sn_fail):
;   01 mount failed          02 seek.bin not in the root
;   03 seek.bin is the wrong size (make it again)
;   04 open or stream_fast refused: the file is not in one piece on the card
;   05 a sector read in sequence is wrong   06 stream_next failed
;   07 stream_seek failed where it should work
;   08 the sector jumped to is wrong        09 the sector after it is wrong
;   10 last sector: wrong length, or no end of file after it
;   11 jump past the end not refused with why 2
;   12 jump after stream_stop not refused with why 1
;
; Result: test_result in RAM, $A5 pass / $FF fail / $00 not finished.
; ------------------------------------------------------------------

MMU_WINDOW    = 0                       ; reads into sd.sector only

MMU_MEM_CTRL  = $0000
MMU_IO_CTRL   = $0001
STACK_SIZE    = $1fff
START_ADDR    = STACK_SIZE + 1
VARIABLE_ADDR = $8000

DIR_BUF       = $020000
DIR_MAX       = $10000

SEEK_SECTORS  = 65536
SEEK_LAST     = 412                     ; bytes in the last sector
SEEK_SIZE     = (SEEK_SECTORS - 1) * 512 + SEEK_LAST
J_COUNT       = 1024
T_COUNT       = 2048
; tenths of a microsecond per operation = ticks * 10^7 / (60 * T_COUNT)
;   = ticks * 81.38; ticks * 1302 / 16 = 81.375 is within 0.01%.
.if T_COUNT != 2048
    .error "TENTHS_MUL assumes T_COUNT = 2048"
.endif
TENTHS_MUL    = 1302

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
    cli                        ; SOF is the time base

    jsr video.mode_text_ext
    jsr terminal.home
    #all8
    stz test_result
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
    stz fat.into               ; every read lands in sd.sector
    lda fat.status
    beq +
    lda #1
    jmp test_fail
+
    jsr pick_named
    bcs +
    lda #2
    jmp test_fail
+
; check_seek.py starts here, with the card mounted and fat.open_clus /
; fat.open_size set: everything from the size check on runs unchanged.
after_pick
    #all16
    lda fat.open_size
    cmp #SEEK_SIZE & $ffff
    bne _bad_size
    lda fat.open_size + 2
    cmp #SEEK_SIZE >> 16
    beq +
_bad_size
    #all8
    lda #3
    jmp test_fail
+
    ; ---- S1: open, one piece, sectors 0-15 in sequence ----
    #acc8idx16
    ldx #msg_s1
    jsr print_z
    #all8
    jsr fat.stream_open_clus
    bcc _no_fast
    jsr fat.stream_fast
    bcs +
_no_fast
    lda #4
    jmp test_fail
+
    #all16
    stz want_k
-   jsr next_checked
    #all16
    inc want_k
    lda want_k
    cmp #16
    bne -
    jsr say_ok

    ; ---- J1: 1,024 random jumps, each checked with the sector after ----
    #acc8idx16
    ldx #msg_j1
    jsr print_z
    #all16
    lda #$ace1
    sta rng
    lda #J_COUNT
    sta count
_j1
    jsr random_k
    #all16
    sta want_k
    jsr seek_want
    #all8
    lda #8
    sta bad_stage
    jsr next_checked
    #all16
    lda want_k
    cmp #SEEK_SECTORS - 1      ; the last sector has nothing after it
    beq +
    inc want_k
    #all8
    lda #9
    sta bad_stage
    jsr next_checked
+
    #all16
    lda count
    and #127
    bne +
    #all8
    lda #'.'                   ; progress: 128 jumps done
    jsr terminal.write
+   #all16
    dec count
    bne _j1
    jsr say_ok

    ; ---- E1: the last sector, then end of file ----
    #acc8idx16
    ldx #msg_e1
    jsr print_z
    #all16
    lda #SEEK_SECTORS - 1
    sta want_k
    jsr seek_want
    #all8
    lda #10
    sta bad_stage
    jsr next_checked
    #all16
    lda fat.chunk
    cmp #SEEK_LAST
    bne _e1_bad
    #all8
    jsr fat.stream_next        ; must be end of file: C=0, status 0
    bcs _e1_bad
    lda fat.status
    bne _e1_bad
    jsr say_ok
    bra _e2
_e1_bad
    #all8
    lda #10
    jmp test_fail

    ; ---- E2: no read running now; jump back to 0 ----
_e2
    #acc8idx16
    ldx #msg_e2
    jsr print_z
    #all16
    stz want_k
    jsr seek_want
    jsr next_checked
    #all16
    inc want_k
    jsr next_checked
    jsr say_ok

    ; ---- E3: past the end is refused and changes nothing ----
    #acc8idx16
    ldx #msg_e3
    jsr print_z
    #all16
    stz fat.seek_sec
    lda #1                     ; 65,536: exactly at the end
    sta fat.seek_sec + 2
    jsr expect_refused
    #all16
    lda #$0080                 ; 2^23: refused before any arithmetic
    sta fat.seek_sec + 2
    jsr expect_refused
    #all16
    lda #2                     ; the stream runs on from where E2 left it
    sta want_k
    jsr next_checked
    jsr say_ok

    ; ---- T1: 2,048 sectors in sequence ----
    #acc8idx16
    ldx #msg_t1
    jsr print_z
    jsr terminal.newline
    #all16
    stz want_k
    jsr seek_want
    #all16                     ; seek_want returns 8-bit
    lda #T_COUNT
    sta count
    jsr timer_start
-   #all8
    jsr fat.stream_next
    bcs +
    lda #6
    jmp test_fail
+   jsr timer_tick             ; the 8-bit counter would wrap in 255 ticks
    #all16
    dec count
    bne -
    lda frames
    sta t1_frames
    #all8
    stz show_jumps
    jsr report_time

    ; ---- T2: 2,048 jumps ----
    #acc8idx16
    ldx #msg_t2
    jsr print_z
    jsr terminal.newline
    #all16
    lda #$1d2b
    sta rng
    lda #T_COUNT
    sta count
    stz slow
    stz max_d
    jsr timer_start
_t2
    jsr random_k
    #all16
    sta fat.seek_sec
    stz fat.seek_sec + 2
    #all8
    lda irq.sof_counter
    sta j_start
    jsr fat.stream_seek
    bcs +
    lda #7
    jmp test_fail
+   jsr fat.stream_next
    bcs +
    lda #6
    jmp test_fail
+   lda irq.sof_counter
    sec
    sbc j_start
    cmp max_d
    bcc +
    sta max_d
+   cmp #2
    bcc +
    #all16
    inc slow
+   jsr timer_tick
    #all16
    dec count
    bne _t2
    lda frames
    sta t2_frames
    #all8
    lda #1
    sta show_jumps
    jsr report_time

    ; JUMP COST: (T2 - T1) per jump, in tenths of a microsecond
    #acc8idx16
    ldx #msg_cost
    jsr print_z
    #all16
    lda t2_frames
    sec
    sbc t1_frames
    bcs +
    lda #0                     ; T2 faster than T1: report 0
+   jsr print_tenths_us
    jsr terminal.newline

    ; ---- E4: stream_stop ends seeking ----
    #acc8idx16
    ldx #msg_e4
    jsr print_z
    #all8
    jsr fat.stream_stop
    #all16
    lda #5
    sta fat.seek_sec
    stz fat.seek_sec + 2
    #all8
    jsr fat.stream_seek
    bcs _e4_bad
    lda fat.seek_why
    cmp #1
    bne _e4_bad
    jsr say_ok
    jmp test_pass
_e4_bad
    #all8
    lda #12
    jmp test_fail

; ------------------------------------------------------------
; fat.seek_sec = want_k; fat.stream_seek must succeed (else FAIL 07).
; Returns with A and X/Y 8-bit, as does next_checked.
; ------------------------------------------------------------
seek_want
    #all16
    lda want_k
    sta fat.seek_sec
    stz fat.seek_sec + 2
    #all8
    jsr fat.stream_seek
    bcs +
    lda #7
    jmp test_fail
+   rts

; fat.stream_seek with fat.seek_sec as set must fail with why 2 (else FAIL 11).
expect_refused
    #all8
    jsr fat.stream_seek
    bcs _er_bad
    lda fat.seek_why
    cmp #2
    bne _er_bad
    rts
_er_bad
    #all8
    lda #11
    jmp test_fail

; ------------------------------------------------------------
; The next 16-bit pseudo-random sector number in A (xorshift 7/9/8; never
; 0, so sector 0 is covered by S1 and E2 instead).
; ------------------------------------------------------------
random_k
    #all16
    lda rng
    asl
    asl
    asl
    asl
    asl
    asl
    asl
    eor rng
    sta rng
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    eor rng
    sta rng
    xba
    and #$ff00
    eor rng
    sta rng
    rts

; ------------------------------------------------------------
; fat.stream_next, then check sd.sector is file sector want_k. On a wrong
; sector FAIL bad_stage (5 unless the caller set it), on a read error FAIL 06.
; Resets bad_stage to 5 afterwards.
; ------------------------------------------------------------
next_checked
    #all8
    jsr fat.stream_next
    bcs +
    lda #6
    jmp test_fail
+
    #all16
    lda want_k                 ; bytes 0-3: k
    cmp sd.sector
    bne _nc_bad
    lda sd.sector + 2
    bne _nc_bad
    #all8                      ; seed = 3 * (k & 255) + (k >> 8)
    lda want_k
    asl
    clc
    adc want_k
    clc
    adc want_k + 1
    sta seed
    #acc8idx16
    ldx #4
-   txa                        ; low byte of the offset
    clc
    adc seed
    cmp sd.sector,x
    bne _nc_bad
    inx
    cpx fat.chunk
    bne -
    #all8
    lda #5
    sta bad_stage
    rts
_nc_bad
    #all8
    lda bad_stage
    jmp test_fail

say_ok
    #acc8idx16
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline
    rts

; ------------------------------------------------------------
; Find seek.bin in the root. Records are 64 bytes: name +$00, length +$35,
; attributes +$36, size +$38, first cluster +$3C. Leaves fat.open_clus /
; fat.open_size set. C=1 found.
; ------------------------------------------------------------
pick_named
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
    jsr fat.dir_load
    bcs +
    #all8
    clc
    rts
+
    #all16
    lda fat.dir_count
    bne +
    jmp _pn_none
+   sta count
    ldx #0
_pn_record
    #acc8idx16
    lda @l DIR_BUF + $36,x
    and #$18                   ; directory or volume label
    bne _pn_next
    lda @l DIR_BUF + $35,x
    cmp #len(FILE_NAME)
    bne _pn_next
    stx rec_off
    ldy #0
-   lda @l DIR_BUF,x           ; compare, ignoring case
    jsr upper
    sta name_c
    lda want_name,y
    jsr upper
    cmp name_c
    bne _pn_miss
    inx
    iny
    cpy #len(FILE_NAME)
    bne -
    ldx rec_off
    #all16
    lda @l DIR_BUF + $38,x
    sta fat.open_size
    lda @l DIR_BUF + $3a,x
    sta fat.open_size + 2
    lda @l DIR_BUF + $3c,x
    sta fat.open_clus
    lda @l DIR_BUF + $3e,x
    sta fat.open_clus + 2
    #acc8idx16
    ldx #msg_file
    jsr print_z
    #all16
    lda fat.open_size
    sta div_n
    lda fat.open_size + 2
    sta div_n + 2
    jsr print_dec
    jsr terminal.newline
    #all8
    sec
    rts
_pn_miss
    #all16
    ldx rec_off
_pn_next
    #all16
    txa
    clc
    adc #64
    tax
    dec count
    beq _pn_none
    jmp _pn_record
_pn_none
    #acc8idx16
    ldx #msg_nofile
    jsr print_z
    jsr terminal.newline
    #all8
    clc
    rts

; A (8-bit) to upper case if it is a-z.
upper
    cmp #'a'
    bcc +
    cmp #'z' + 1
    bcs +
    and #$df
+   rts

; ------------------------------------------------------------
; Timing over irq.sof_counter (60 Hz). timer_start waits for a frame edge
; and zeroes `frames`; timer_tick adds to it.
; ------------------------------------------------------------
timer_start
    #all8
    lda irq.sof_counter
-   cmp irq.sof_counter
    beq -
    lda irq.sof_counter
    sta last_sof
    #all16
    stz frames
    rts

; Add the ticks since the last call to `frames`. Call it at least every 255
; ticks: irq.sof_counter is 8 bits. Clobbers A and X.
timer_tick
    #all8
    lda irq.sof_counter
    tax
    sec
    sbc last_sof
    stx last_sof
    #all16
    and #$00ff
    clc
    adc frames
    sta frames
    rts

; "   TICKS n  US/OP t.t", and for T2 "  SLOW n  MAX n".
report_time
    #acc8idx16
    ldx #msg_ticks
    jsr print_z
    #all16
    lda frames
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_us
    jsr print_z
    #all16
    lda frames
    jsr print_tenths_us
    #all8
    lda show_jumps
    beq _rt_done
    #acc8idx16
    ldx #msg_slow
    jsr print_z
    #all16
    lda slow
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_max
    jsr print_z
    #all16
    lda max_d
    and #$00ff
    sta div_n
    stz div_n + 2
    jsr print_dec
_rt_done
    jsr terminal.newline
    rts

; A (16-bit) = ticks for T_COUNT operations; print microseconds per
; operation with one decimal: tenths = ticks * 1302 / 16.
print_tenths_us
    #all16
    sta mul_a
    stz div_n
    stz div_n + 2
    lda #TENTHS_MUL
    sta mul_b
    ldx #16
-   asl div_n                  ; div_n = mul_a * mul_b, shift and add
    rol div_n + 2
    asl mul_b
    bcc +
    lda div_n
    clc
    adc mul_a
    sta div_n
    lda div_n + 2
    adc #0
    sta div_n + 2
+   dex
    bne -
    ldx #4
-   lsr div_n + 2              ; / 16
    ror div_n
    dex
    bne -
    lda #10
    sta div_d
    jsr udiv32
    #all16
    lda div_r
    sta tenths
    jsr print_dec
    #all8
    lda #'.'
    jsr terminal.write
    lda tenths
    clc
    adc #'0'
    jsr terminal.write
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

; Print div_n (32 bits) in decimal, no leading zeros. Destroys div_n.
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

hexout
    #push_reg
    #all8
    pha
    lsr
    lsr
    lsr
    lsr
    tax
    lda hexchars,x
    jsr terminal.write
    pla
    and #$0f
    tax
    lda hexchars,x
    jsr terminal.write
    #pull_reg
    rts

; A (16-bit) as four hex digits.
hexout16
    #all16
    pha
    xba
    #all8
    jsr hexout
    #all16
    pla
    #all8
    jsr hexout
    rts

test_pass
    #all8
    lda #$a5
    sta test_result
    #acc8idx16
    ldx #pass_message
    jsr print_z
    jsr terminal.newline
_pass_halt
    wai
    bra _pass_halt

test_fail
    #all8
    sta fail_stage
    lda #$ff
    sta test_result
    jsr terminal.newline
    #acc8idx16
    ldx #fail_message
    jsr print_z
    #all8
    lda fail_stage
    jsr hexout
    #acc8idx16
    ldx #msg_k
    jsr print_z
    #all16
    lda want_k
    jsr hexout16
    #acc8idx16
    ldx #msg_got
    jsr print_z
    #all16
    lda sd.sector
    jsr hexout16
    #acc8idx16
    ldx #msg_why
    jsr print_z
    #all8
    lda fat.seek_why
    jsr hexout
    #acc8idx16
    ldx #msg_st
    jsr print_z
    #all8
    lda fat.status
    jsr hexout
    #acc8idx16
    ldx #msg_sn
    jsr print_z
    #all8
    lda fat.sn_fail
    jsr hexout
    jsr terminal.newline
_fail_halt
    wai
    bra _fail_halt

print_z
    #acc8idx16
_char
    lda @w 0,x
    beq _done
    jsr terminal.write
    inx
    bra _char
_done
    #acc8idx16                 ; never leave X 8-bit here
    rts

FILE_NAME = "seek.bin"
want_name
    .text FILE_NAME
    .byte 0
hexchars
    .text "0123456789ABCDEF"
msg_title
    .text "SD SEEK TEST  (FAT.STREAM_SEEK IN ONE CMD18 STREAM)", 0
msg_nofile
    .text "SEEK.BIN NOT FOUND IN ROOT: RUN MAKE_SEEK_BIN.PY", 0
msg_file
    .text "SEEK.BIN  SIZE ", 0
msg_s1
    .text "S1 OPEN, ONE PIECE, SECTORS 0-15: ", 0
msg_j1
    .text "J1 1024 RANDOM JUMPS, CHECKED ", 0
msg_e1
    .text "E1 LAST SECTOR, THEN END OF FILE: ", 0
msg_e2
    .text "E2 JUMP AFTER END OF FILE TO 0: ", 0
msg_e3
    .text "E3 PAST THE END REFUSED, STREAM UNHARMED: ", 0
msg_t1
    .text "T1 2048 SECTORS IN SEQUENCE", 0
msg_t2
    .text "T2 2048 JUMPS (SEEK + FIRST SECTOR)", 0
msg_cost
    .text "JUMP COST OVER A SEQUENTIAL SECTOR, US: ", 0
msg_e4
    .text "E4 JUMP AFTER STREAM_STOP REFUSED: ", 0
msg_ok
    .text "OK", 0
msg_ticks
    .text "   TICKS ", 0
msg_us
    .text "  US EACH ", 0
msg_slow
    .text "  SLOW ", 0
msg_max
    .text "  MAX TICKS ", 0
msg_k
    .text " K=", 0
msg_got
    .text " GOT=", 0
msg_why
    .text " WHY=", 0
msg_st
    .text " ST=", 0
msg_sn
    .text " SN=", 0
pass_message
    .text "SD SEEK PASS", 0
fail_message
    .text "SD SEEK FAIL ", 0

.include "../../../src/constants.asm"
.include "../../../src/macros/chip.asm"
.include "../../../src/irq.asm"
.include "../../../src/screen/video.asm"
.include "../../../src/screen/terminal.asm"
.include "../../../src/fat/includes.asm"
.endsection

.section variables
count       .word 0
rng         .word 0
want_k      .word 0            ; the file sector expected next
seed        .byte 0
bad_stage   .byte 5            ; next_checked's failure code
j_start     .byte 0
show_jumps  .byte 0            ; report_time: print SLOW and MAX
max_d       .word 0            ; most ticks one T2 jump spanned (low byte)
slow        .word 0            ; T2 jumps spanning 2+ ticks
frames      .word 0
last_sof    .byte 0
t1_frames   .word 0
t2_frames   .word 0
tenths      .word 0
mul_a       .word 0
mul_b       .word 0
div_n       .fill 4, 0
div_d       .word 0
div_r       .word 0
digits      .word 0
fail_stage  .byte 0
rec_off     .word 0
name_c      .byte 0
test_result .byte 0            ; $A5 pass, $FF fail, $00 not completed
.endsection
