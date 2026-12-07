.autsiz

; ------------------------------------------------------------------
; sd_window -- is sd.read_block_win (src/fat/sd_window.asm) right, and faster?
;
; The MMU-window reader maps bank-0 slot 5 onto the destination's 8 KB SRAM
; block and stores each byte with `sta dp,x`. Before the video player trusts
; it with frames, this proves it against fat.read_sector -- the reference
; sd_speed lines D and F proved -- and times it against read_block_to.
;
;   V1  CORRECT   W_SECTORS sectors, one CMD18, into = INTO_WINDOW, to W_DEST
;                 ($042800: the player's raw-frame start, mid-block, so the
;                 run crosses eight 8 KB blocks and the $04 -> $05 bank).
;                 Each compared byte for byte with fat.read_sector.
;   V2  GUARDS    16 bytes either side of V1's run untouched; and bank 0
;                 $A000-$BFFF, filled with a pattern beforehand, still reads
;                 it -- so slot 5 went back to its own block, and no store
;                 leaked into bank 0.
;   V3  FALLBACK  16 sectors to an unaligned dest through INTO_WINDOW, which
;                 must fall back to read_block_to; compared the same way.
;   T1  TIME      1 MiB, CMD18, into = 1: read_block_to (patched sta long,x)
;   T2  TIME      1 MiB, CMD18, into = INTO_WINDOW: read_block_win
;
; T1 - T2 in cycles/byte is the saving; the doc estimates ~3.5. Both include
; the same per-sector card overhead, so only the difference is the loop.
;
; Needs the 25 MHz SD core (SD_WAIT = 0; stage 9 of sd.init proves it) and
; a CONTIGUOUS file of at least 1 MiB + 64 KiB in the card root, named at
; build time: FILE=name.vid ./build.sh (default tig176_75.vid).
;
; Result: "SD WINDOW PASS", or "SD WINDOW FAIL NN":
;   01 mount  02 root listing failed, or the named file is not there
;   03 the file is too short
;   07 reopening the file failed  08 not contiguous, or CMD18 would not start
;   09 a read error  10 V0 (control, old reader) found a sector that differs
;   11 V1 found a sector that differs (sector shown)
;   12 V2: a guard byte changed  13 V2: bank-0 $A000-$BFFF changed (count,
;   first offset, got/want shown). V2 always prints slot 5's block register
;   before and after V1, as read back with EDIT_EN.
;   14 V3: the fallback copy differs (sector shown)
; ------------------------------------------------------------------

MMU_WINDOW    = 1                       ; assemble sd.read_block_win
.weak
TEST_FILE     = "tig176_75.vid"         ; FILE=name.vid ./build.sh
.endweak

MMU_MEM_CTRL  = $0000
MMU_IO_CTRL   = $0001
STACK_SIZE    = $1fff
START_ADDR    = STACK_SIZE + 1
VARIABLE_ADDR = $8000

SECTORS       = 2048                    ; 1 MiB per timing
BYTES_X60     = SECTORS * 512 * 60      ; bytes/s = BYTES_X60 / frames
T_BUF         = $040000                 ; timing target, dest reset every
T_WRAP        = 128                     ; 128 sectors (64 KiB)

W_SECTORS     = 128                     ; V1: 64 KiB
W_DEST        = $042800
W_END         = W_DEST + W_SECTORS * 512
GUARD         = 16
F_SECTORS     = 16                      ; V3
F_DEST        = $060100                 ; not 512-aligned: must fall back

WIN_LO        = $a000                   ; slot 5 in bank 0
LAST_BLOCK    = (W_END - 1) & ~$1fff    ; the last block V1's window mapped
WIN_BYTES     = $2000

DIR_BUF       = $020000
DIR_MAX       = $10000

*= START_ADDR
.dsection code
*= VARIABLE_ADDR
.dsection variables
*= $e0
.dsection dpage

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

    jsr irq.init_mem
    #all8
    lda MMU_IO_CTRL
    ora #$30
    sta MMU_IO_CTRL
    jsr irq.install
    cli                        ; SOF is the time base

    jsr video.mode_text_ext
    jsr terminal.home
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
    lda #1
    jmp test_fail
+
    jsr dump_hw                ; state while everything works
    jsr mmu_probe
    jsr pick_named
    bcs +
    lda #2
    jmp test_fail
+
    ; 1 MiB + 64 KiB = $110000
    #all8
    lda fat.open_size + 3
    bne +
    lda fat.open_size + 2
    cmp #$11
    bcs +
    lda #3
    jmp test_fail
+
    jsr fat.stream_open_clus
    bcs +
    lda #7
    jmp test_fail
+
    #all16
    lda fat.lba                ; the file's first sector, for read_sector
    sta ver_start
    lda fat.lba + 2
    sta ver_start + 2

; ---- V0: control -- the same run through the old read_block_to ---------
; If this hangs or fails too, the window reader is not the cause.
    #acc8idx16
    ldx #msg_v0
    jsr print_z
    #all8
    lda #1
    sta fat.into
    #all16
    lda #<>W_DEST
    sta sd.dest
    #all8
    lda #`W_DEST
    sta sd.dest + 2
    #all16
    lda #W_SECTORS
    jsr stream_n
    #all16
    lda #<>W_DEST
    sta gp
    #all8
    lda #`W_DEST
    sta gp + 2
    #all16
    lda #W_SECTORS
    jsr compare_n
    bcs +
    #all8                      ; compare_n returns 8-bit: say so, or the
    lda #10                     ; assembler emits a 16-bit lda (a9 xx 00 = BRK)
    jmp fail_sector
+   #acc8idx16
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline

; ---- V1 / V2: the window copy, and everything around it ----------------
    #acc8idx16
    ldx #msg_v1
    jsr print_z

    ; Clear V1's destination: V0 has just put the same bytes there, which
    ; would hide window stores that went somewhere else.
.if W_END - W_DEST != $10000
    .error "the clear below assumes V1 is exactly 64 KiB"
.endif
    #acc8idx16
    ldx #0
    lda #0
-   sta @l W_DEST,x
    inx
    bne -                      ; X wraps after 64 KiB: exactly V1's run

    ; guards either side of the run, and the bank-0 window pattern
    ldx #0
-   txa
    eor #$5a
    sta @l W_DEST - GUARD,x
    sta @l W_END,x
    inx
    cpx #GUARD
    bne -
    ldx #0
-   txa
    eor #$a5
    sta @w WIN_LO,x            ; DBR = 0: bank 0
    inx
    cpx #WIN_BYTES
    bne -

    #all8
    jsr read_slot5
    sta slot_before
    #acc8idx16
    ldx #msg_slot              ; shown before streaming, in case it hangs
    jsr print_z
    lda slot_before
    jsr hexout
    lda #' '
    jsr terminal.write
    #all8
    lda #fat.INTO_WINDOW
    sta fat.into
    #all16
    lda #<>W_DEST
    sta sd.dest
    #all8
    lda #`W_DEST
    sta sd.dest + 2
    #all16
    lda #W_SECTORS
    jsr stream_n
    #all8
    jsr read_slot5
    sta slot_after
    lda #'R'                   ; R slot 5 read back after streaming
    jsr terminal.write
    jsr terminal.newline
    jsr dump_hw                ; the same, just before the read that hangs

    #all16
    lda #<>W_DEST
    sta gp
    #all8
    lda #`W_DEST
    sta gp + 2
    #all16
    lda #W_SECTORS
    jsr compare_n
    bcs +
    #all8                      ; compare_n returns 8-bit: say so, or the
    lda #11                     ; assembler emits a 16-bit lda (a9 xx 00 = BRK)
    jmp fail_sector
+   #acc8idx16
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline

    #acc8idx16
    ldx #msg_v2
    jsr print_z
    ldx #msg_slot
    jsr print_z
    lda slot_before
    jsr hexout
    ldx #msg_arrow
    jsr print_z
    lda slot_after
    jsr hexout
    lda #' '
    jsr terminal.write
    ldx #0
-   txa
    eor #$5a
    cmp @l W_DEST - GUARD,x
    bne _v2_guard
    cmp @l W_END,x
    bne _v2_guard
    inx
    cpx #GUARD
    bne -
    #all16
    stz bad_count
    lda #$ffff
    sta first_off
    #acc8idx16
    ldx #0
_v2_scan
    txa
    eor #$a5
    cmp @w WIN_LO,x
    beq _v2_same
    #all16
    inc bad_count
    lda first_off
    cmp #$ffff
    bne +
    stx first_off
+   #acc8idx16
_v2_same
    inx
    cpx #WIN_BYTES
    bne _v2_scan
    #all16
    lda bad_count
    bne _v2_win
    #acc8idx16
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline
    jmp _v3
_v2_guard
    #all8
    lda #12
    jmp test_fail
_v2_win                        ; CHANGED n FIRST off GOT xx WANT xx
    #acc8idx16
    ldx #msg_changed
    jsr print_z
    #all16
    lda bad_count
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_first
    jsr print_z
    #all16
    lda first_off
    sta div_n
    stz div_n + 2
    jsr print_dec
    #acc8idx16
    ldx #msg_got
    jsr print_z
    ldx first_off
    lda @w WIN_LO,x
    jsr hexout
    ldx #msg_want
    jsr print_z
    lda first_off
    eor #$a5
    jsr hexout
    jsr terminal.newline

    ; Diagnosis. 1: does $A000 hold block $29 ($052000), the last block V1
    ; mapped? Then the restore did not take effect, whatever $000D reads.
    #all16
    stz bad_count
    #acc8idx16
    ldx #0
-   lda @w WIN_LO,x
    cmp @l LAST_BLOCK,x
    bne +
    #all16
    inc bad_count
    #acc8idx16
+   inx
    cpx #WIN_BYTES
    bne -
    ldx #msg_same29
    jsr print_z
    #all16
    lda bad_count
    sta div_n
    stz div_n + 2
    jsr print_dec
    jsr terminal.newline

    ; 2: write slot 5 = $05 ourselves and count the pattern bytes again.
    #all8
    lda @l MMU_MEM_CTRL
    ora #$80
    sta @l MMU_MEM_CTRL
    lda #$05
    sta @l $00000d
    lda @l MMU_MEM_CTRL
    and #$7f
    sta @l MMU_MEM_CTRL
    #all16
    stz bad_count
    #acc8idx16
    ldx #0
-   txa
    eor #$a5
    cmp @w WIN_LO,x
    beq +
    #all16
    inc bad_count
    #acc8idx16
+   inx
    cpx #WIN_BYTES
    bne -
    ldx #msg_rewrite
    jsr print_z
    #all16
    lda bad_count
    sta div_n
    stz div_n + 2
    jsr print_dec
    jsr terminal.newline
    #all8
    lda #13
    jmp test_fail


; ---- V3: an unaligned dest falls back to read_block_to -----------------
_v3
    #acc8idx16
    ldx #msg_v3
    jsr print_z
    #all8
    lda #fat.INTO_WINDOW
    sta fat.into
    #all16
    lda #<>F_DEST
    sta sd.dest
    #all8
    lda #`F_DEST
    sta sd.dest + 2
    #all16
    lda #F_SECTORS
    jsr stream_n
    #all16
    lda #<>F_DEST
    sta gp
    #all8
    lda #`F_DEST
    sta gp + 2
    #all16
    lda #F_SECTORS
    jsr compare_n
    bcs +
    #all8                      ; compare_n returns 8-bit: say so, or the
    lda #14                     ; assembler emits a 16-bit lda (a9 xx 00 = BRK)
    jmp fail_sector
+   #acc8idx16
    ldx #msg_ok
    jsr print_z
    jsr terminal.newline

; ---- T1 / T2: the two loops, 1 MiB each ---------------------------------
    #acc8idx16
    ldx #msg_t1
    jsr print_z
    jsr terminal.newline
    #all8
    lda #1
    jsr time_mib

    #acc8idx16
    ldx #msg_t2
    jsr print_z
    jsr terminal.newline
    #all8
    lda #fat.INTO_WINDOW
    jsr time_mib

    #all8
    stz fat.into
    jmp test_pass

; ------------------------------------------------------------
; Stream A (16-bit) sectors from the start of the file under one CMD18,
; stored wherever fat.into / sd.dest say.
; ------------------------------------------------------------
stream_n
    #all16
    sta count
    #all8
    jsr fat.stream_open_clus
    bcs +
    lda #7
    jmp test_fail
+   jsr fat.stream_fast
    bcs _sn_go
    lda #8
    jmp test_fail
_sn_go
-   #all8
    jsr fat.stream_next
    bcs +
    lda #9
    jmp test_fail
+   #all16
    lda count
    and #15
    bne +
    #all8
    lda #'.'                   ; progress: 16 sectors streamed
    jsr terminal.write
+   #all16
    dec count
    bne -
    #all8
    lda #'S'                   ; S stopping the CMD18, s stopped (! = C=0)
    jsr terminal.write
    jsr fat.stream_stop
    lda #'s'
    bcs +
    lda #'!'
+   jsr terminal.write
    rts

; ------------------------------------------------------------
; Compare A (16-bit) sectors at [gp] with fat.read_sector from the file's
; start. C=1 all equal; C=0 with ver_i = the first sector that differs.
; ------------------------------------------------------------
compare_n
    #all16
    sta count
    stz ver_i
_cn_sector
    #all16
    lda ver_start
    clc
    adc ver_i
    sta fat.lba
    lda ver_start + 2
    adc #0
    sta fat.lba + 2
    #all8
    lda #'r'                   ; r a read_sector starting (first 4 only)
    ldx ver_i
    cpx #4
    bcs +
    jsr terminal.write
+   jsr fat.read_sector
    bcs +
    #all8
    lda #9
    jmp test_fail
+   #acc8idx16
    ldy #0
-   lda sd.sector,y
    cmp [gp],y
    bne _cn_bad
    iny
    cpy #512
    bne -
    #all16
    lda gp
    clc
    adc #512
    sta gp
    #all8
    lda gp + 2
    adc #0
    sta gp + 2
    #all16
    inc ver_i
    lda ver_i
    and #15
    bne +
    #all8
    lda #'+'                   ; progress: 16 sectors compared
    jsr terminal.write
+   #all16
    dec count
    bne _cn_sector
    #all8
    lda #'='                   ; =N sectors compared
    jsr terminal.write
    #all16
    lda ver_i
    sta div_n
    stz div_n + 2
    jsr print_dec
    #all8
    sec
    rts
_cn_bad
    #all8
    clc
    rts

; A = slot 5's MMU block register ($000D), read with EDIT_EN set.
read_slot5
    #all8
    lda @l MMU_MEM_CTRL
    ora #$80
    sta @l MMU_MEM_CTRL
    lda @l $00000d
    pha
    lda @l MMU_MEM_CTRL
    and #$7f
    sta @l MMU_MEM_CTRL
    pla
    rts

; HW C=SPI_CTRL M=$0000 I=$0001 H=$0002 $0003 S=slots 0-7 (EDIT_EN on
; only while reading $0002-$000F), then a newline.
dump_hw
    #push_reg
    #acc8idx16
    ldx #msg_hw
    jsr print_z
    lda @l sd.SPI_CTRL
    jsr hexout
    ldx #msg_hw_m
    jsr print_z
    lda @l MMU_MEM_CTRL
    jsr hexout
    ldx #msg_hw_i
    jsr print_z
    lda @l MMU_IO_CTRL
    jsr hexout
    ldx #msg_hw_h
    jsr print_z
    sei                        ; nothing else may see EDIT_EN
    lda @l MMU_MEM_CTRL
    ora #$80
    sta @l MMU_MEM_CTRL
    ldx #0
-   lda @l $000002,x           ; $0002, $0003
    sta hw_copy,x
    inx
    cpx #2
    bne -
    ldx #0
-   lda @l $000008,x           ; slots 0-7
    sta hw_copy + 2,x
    inx
    cpx #8
    bne -
    lda @l MMU_MEM_CTRL
    and #$7f
    sta @l MMU_MEM_CTRL
    cli
    lda hw_copy
    jsr hexout
    lda hw_copy + 1
    jsr hexout
    ldx #msg_hw_s
    jsr print_z
    ldy #0
-   lda hw_copy + 2,y
    jsr hexout
    iny
    cpy #8
    bne -
    jsr terminal.newline
    #pull_reg
    rts

; ------------------------------------------------------------
; MMU PROBE: does an edit of slot 5 move bank 0 $A000, with no SD involved?
;   P1  $00A000 := $11 (slot 5 on its own block), $052000 := $22
;   map slot 5 -> block $29 ($052000)
;   P2  read $A000: $22 if the map took effect, $11 if not
;   P3  write $33 to $A000, read $052000 long: $33 if the map took effect
;   map slot 5 back to $05
;   P4  read $A000: $11 if back on block 5
; Prints "MMU PROBE P2=xx P3=xx P4=xx" (want 22 33 11), then probe B
; with $0000 bit 3 clear: "MMU PROBE B ... P2=xx P3=xx P4=xx" (22 44 11 if
; the slot table applies to bank 0 once bit 3 is off).
; ------------------------------------------------------------
mmu_probe
    #push_reg
    #all8
    lda #$11
    sta @l $00a000
    lda #$22
    sta @l $052000
    lda #$29
    jsr probe_map
    lda @l $00a000
    sta hw_copy
    lda #$33
    sta @l $00a000
    lda @l $052000
    sta hw_copy + 1
    lda #$05
    jsr probe_map
    lda @l $00a000
    sta hw_copy + 2
    #acc8idx16
    ldx #msg_probe
    jsr print_z
    lda hw_copy
    jsr hexout
    ldx #msg_p3
    jsr print_z
    lda hw_copy + 1
    jsr hexout
    ldx #msg_p4
    jsr print_z
    lda hw_copy + 2
    jsr hexout
    jsr terminal.newline

    ; Probe B: the same with $0000 bit 3 ("SRAM accessible in extended
    ; mode", Core2x spec) CLEAR. Hypothesis: with it set, 24-bit decode
    ; sends bank 0 straight to SRAM and the slot table is bypassed. Only
    ; bank-0 accesses while it is clear; interrupts off throughout.
    #all8
    lda #$11
    sta @l $00a000
    lda #$22
    sta @l $052000
    sei
    lda @l MMU_MEM_CTRL
    and #$f7
    sta @l MMU_MEM_CTRL        ; bit 3 off
    lda #$29
    jsr probe_map
    lda $a000                  ; bank 0, DBR = 0
    sta hw_copy
    lda #$44
    sta $a000
    lda #$05
    jsr probe_map
    lda $a000
    sta hw_copy + 2
    lda @l sd.SPI_CTRL         ; does I/O still decode with bit 3 clear?
    sta hw_copy + 3
    lda @l MMU_MEM_CTRL
    ora #$08
    sta @l MMU_MEM_CTRL        ; bit 3 back on
    cli
    lda @l $052000
    sta hw_copy + 1
    #acc8idx16
    ldx #msg_probe_b
    jsr print_z
    lda hw_copy
    jsr hexout
    ldx #msg_p3
    jsr print_z
    lda hw_copy + 1
    jsr hexout
    ldx #msg_p4
    jsr print_z
    lda hw_copy + 2
    jsr hexout
    ldx #msg_io
    jsr print_z
    lda hw_copy + 3
    jsr hexout
    ldx #msg_io2
    jsr print_z
    lda @l sd.SPI_CTRL
    jsr hexout
    jsr terminal.newline

    ; Probe C: bit 3 AND MOVE_IO clear. Is the SD controller back at the
    ; classic $00:DDxx? Want the same value as "(ON)" above.
    #all8
    sei
    lda @l MMU_MEM_CTRL
    and #$f7
    sta @l MMU_MEM_CTRL
    lda @l MMU_IO_CTRL
    pha
    and #$ef
    sta @l MMU_IO_CTRL
    lda (sd.SPI_CTRL & $1fff) | $c000      ; bank 0, DBR = 0
    sta hw_copy
    pla
    sta @l MMU_IO_CTRL
    lda @l MMU_MEM_CTRL
    ora #$08
    sta @l MMU_MEM_CTRL
    cli
    #acc8idx16
    ldx #msg_probe_c
    jsr print_z
    lda hw_copy
    jsr hexout
    jsr terminal.newline
    #pull_reg
    rts

; slot 5 := A, the same EDIT_EN sequence irq.init_mem uses for slot 7
probe_map
    pha
    lda @l MMU_MEM_CTRL
    ora #$80
    sta @l MMU_MEM_CTRL
    pla
    sta @l $00000d
    lda @l MMU_MEM_CTRL
    and #$7f
    sta @l MMU_MEM_CTRL
    rts

; A = fail code; print "BAD SECTOR n" first.
fail_sector
    #all8
    pha
    #acc8idx16
    ldx #msg_bad
    jsr print_z
    #all16
    lda ver_i
    sta div_n
    stz div_n + 2
    jsr print_dec
    jsr terminal.newline
    #all8
    pla
    jmp test_fail

; ------------------------------------------------------------
; Time 1 MiB under one CMD18 with fat.into = A, dest cycling through T_BUF's
; 64 KiB. The dest reset and the counting are the same for both loops.
; ------------------------------------------------------------
time_mib
    #all8
    sta fat.into
    jsr fat.stream_open_clus
    bcs +
    lda #7
    jmp test_fail
+   jsr fat.stream_fast
    bcs +
    lda #8
    jmp test_fail
+   jsr timer_start
    #all16
    lda #SECTORS
    sta count
_tm_wrap
    #all16
    lda #<>T_BUF
    sta sd.dest
    #all8
    lda #`T_BUF
    sta sd.dest + 2
    lda #T_WRAP
    sta wrap
_tm_sector
    #all8
    jsr fat.stream_next
    bcs +
    lda #9
    jmp test_fail
+   jsr timer_tick
    #all16
    dec count
    beq _tm_done
    #all8
    dec wrap
    bne _tm_sector
    bra _tm_wrap
_tm_done
    #all8
    jsr fat.stream_stop
    jsr report_rate
    rts

; ------------------------------------------------------------
; List the root and find the file named want_name (case ignored). Leaves
; fat.open_clus / fat.open_size set; prints the name and size.
; Records are 64 bytes: name +$00, length +$35, attributes +$36,
; size +$38, first cluster +$3C. C=1 found a file.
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
    stz fat.open_size
    stz fat.open_size + 2
    lda #$ffff
    sta best_off
    lda fat.dir_count
    beq _pl_done
    sta count
    ldx #0
_pl_record
    #acc8idx16
    lda @l DIR_BUF + $36,x
    and #$18                   ; directory or volume label
    bne _pl_next
    lda @l DIR_BUF + $35,x     ; name length must match
    cmp #len(TEST_FILE)
    bne _pl_next
    stx best_off
    ldy #0
-   lda @l DIR_BUF,x           ; compare, ignoring case
    jsr upper
    sta name_left
    lda want_name,y
    jsr upper
    cmp name_left
    bne _pl_miss
    inx
    iny
    cpy #len(TEST_FILE)
    bne -
    ldx best_off               ; found: size and first cluster
    #all16
    lda @l DIR_BUF + $38,x
    sta fat.open_size
    lda @l DIR_BUF + $3a,x
    sta fat.open_size + 2
    lda @l DIR_BUF + $3c,x
    sta fat.open_clus
    lda @l DIR_BUF + $3e,x
    sta fat.open_clus + 2
    bra _pl_done
_pl_miss
    #all16
    ldx best_off
    lda #$ffff
    sta best_off
_pl_next
    #all16
    txa
    clc
    adc #64
    tax
    dec count
    beq _pl_done
    jmp _pl_record
_pl_done
    #all16
    lda best_off
    cmp #$ffff
    bne +
    #acc8idx16
    ldx #msg_nofile
    jsr print_z
    ldx #want_name
    jsr print_z
    jsr terminal.newline
    #all8
    clc
    rts
+
    #acc8idx16
    ldx #msg_file
    jsr print_z
    ldx best_off
    lda @l DIR_BUF + $35,x
    sta name_left
    beq _pl_size
-   lda @l DIR_BUF,x
    jsr terminal.write
    inx
    dec name_left
    bne -
_pl_size
    #acc8idx16
    ldx #msg_size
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

; ------------------------------------------------------------
; Timing, reporting and printing: as in sd_speed.
; ------------------------------------------------------------
timer_start
    #all8
    lda irq.sof_counter
-   cmp irq.sof_counter        ; start on a frame edge
    beq -
    lda irq.sof_counter
    sta last_sof
    #all16
    stz frames
    #all8
    rts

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
    #all8
    rts

; FRAMES, BYTES/S and CYCLES/BYTE for the 1 MiB just timed.
report_rate
    #acc8idx16
    ldx #msg_frames
    jsr print_z
    #all16
    lda frames
    sta div_n
    stz div_n + 2
    jsr print_dec

    #acc8idx16
    ldx #msg_bps
    jsr print_z
    #all16
    lda #BYTES_X60 & $ffff
    sta div_n
    lda #BYTES_X60 >> 16
    sta div_n + 2
    lda frames
    sta div_d
    jsr udiv32
    jsr print_dec

    ; cycles/byte = frames * 209,874 / 1,048,576 = frames * 0.2001...
    ; so tenths of a cycle = frames * 2, to within 0.08%.
    #acc8idx16
    ldx #msg_cpb
    jsr print_z
    #all16
    lda frames
    asl
    sta div_n
    stz div_n + 2
    lda #10
    sta div_d
    jsr udiv32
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
    jsr terminal.newline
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
    #acc8idx16
    ldx #fail_message
    jsr print_z
    lda fail_stage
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

; A (8-bit) to upper case if it is a-z.
upper
    cmp #'a'
    bcc +
    cmp #'z' + 1
    bcs +
    and #$df
+   rts

; The file to read: FILE=name.vid ./build.sh, default tig176_75.vid.
want_name
    .text TEST_FILE
    .byte 0
msg_nofile
    .text "FILE NOT FOUND IN ROOT: ", 0

hexchars
    .text "0123456789ABCDEF"
msg_title
    .text "SD WINDOW TEST  (MMU SLOT 5 + DIRECT PAGE READER)", 0
msg_file
    .text "FILE ", 0
msg_size
    .text "  SIZE ", 0
msg_v0
    .text "V0 CONTROL  128 sectors via read_block_to: ", 0
msg_v1
    .text "V1 CORRECT  128 sectors via window vs read_sector: ", 0
msg_v2
    .text "V2 GUARDS   run edges and bank-0 $A000-$BFFF: ", 0
msg_v3
    .text "V3 FALLBACK unaligned dest, 16 sectors: ", 0
msg_t1
    .text "T1 read_block_to  (sta long,x), 1 MIB CMD18", 0
msg_t2
    .text "T2 read_block_win (sta dp,x window), 1 MIB CMD18", 0
msg_ok
    .text "OK", 0
msg_bad
    .text "BAD SECTOR ", 0
msg_probe
    .text "MMU PROBE P2=", 0
msg_probe_b
    .text "MMU PROBE B (BIT3 OFF) P2=", 0
msg_probe_c
    .text "MMU PROBE C (BIT3+MOVE_IO OFF) SPI AT $DD00=", 0
msg_io
    .text " SPI(BIT3 OFF)=", 0
msg_io2
    .text " (ON)=", 0
msg_p3
    .text " P3=", 0
msg_p4
    .text " P4=", 0
msg_same29
    .text "SAME AS LAST WINDOW BLOCK: ", 0
msg_rewrite
    .text "CHANGED AFTER OUR OWN SLOT5=05 WRITE: ", 0
msg_hw
    .text "HW C=", 0
msg_hw_m
    .text " M=", 0
msg_hw_i
    .text " I=", 0
msg_hw_h
    .text " H=", 0
msg_hw_s
    .text " S=", 0
msg_slot
    .text "SLOT5 ", 0
msg_arrow
    .text "->", 0
msg_changed
    .text "CHANGED ", 0
msg_first
    .text " FIRST ", 0
msg_got
    .text " GOT ", 0
msg_want
    .text " WANT ", 0
msg_frames
    .text "   FRAMES ", 0
msg_bps
    .text "  BYTES/S ", 0
msg_cpb
    .text "  CYCLES/BYTE ", 0
pass_message
    .text "SD WINDOW PASS", 0
fail_message
    .text "SD WINDOW FAIL ", 0

.include "../../../src/constants.asm"
.include "../../../src/macros/chip.asm"
.include "../../../src/irq.asm"
.include "../../../src/screen/video.asm"
.include "../../../src/screen/terminal.asm"
.include "../../../src/fat/includes.asm"
.endsection

.section variables
count       .word 0
wrap        .byte 0
frames      .word 0
last_sof    .byte 0
tenths      .word 0
div_n       .fill 4, 0
div_d       .word 0
div_r       .word 0
digits      .word 0
fail_stage  .byte 0
best_off    .word 0
ver_start   .fill 4, 0
ver_i       .word 0
name_left   .byte 0
slot_before .byte 0            ; slot 5's block before V1, as read back
slot_after  .byte 0            ; and after
bad_count   .word 0
hw_copy     .fill 10, 0        ; dump_hw: $0002, $0003, slots 0-7
first_off   .word 0
test_result .byte 0         ; $A5 pass, $FF fail, $00 not completed
.endsection

.section dpage
gp          .fill 3, 0         ; compare pointer
.endsection
