; Core2x SDHC/SDXC SPI transport, read only.
; Register definitions/protocol reference:
; github.com/ghackwrench/F256_MicroKernel/blob/master/fat32/{regs.inc,sdcard.s}
; Core2x I/O page layout: f256wiki.wildbitscomputing.com IO_Pages
; Native mode, D=0, DBR=0, high IO decoding enabled. A/X/Y are 8-bit.
; No MicroKernel calls. CMD0/8/55/41/58/17/18/12. No sector writes.
sd .namespace
; Core2x has two SD controllers, not one. Page 0 of the I/O space, per
; f256wiki.wildbitscomputing.com IO_Pages:
;
;   slot 0  $DD00/$DD01  ->  $F01D00/$F01D01   external SD card
;   slot 1  $DD20/$DD21  ->  $F01D20/$F01D21   internal SD card
;
; The card the machine boots and loads from is the internal one. Probing
; slot 0 gives a live controller that clocks perfectly and never gets an
; answer, because the slot is empty.
SD_SLOT = 0

.if SD_SLOT == 0
SPI_CTRL = $F01D00
SPI_DATA = $F01D01
.else
SPI_CTRL = $F01D20
SPI_DATA = $F01D21
.endif

; Control register bits, confirmed by the wiki (BUSY, CLK, CS_EN) and by
; F256_MicroKernel fat32/regs.inc.
;   bit 0  CS_EN   card select
;   bit 1  SPI_CLK set = 400 kHz init clock, clear = 12.5 MHz standard
;   bit 7  BUSY    transfer in progress
SPI_SPEED  = $02          ; 400 kHz initialization clock; init later selects $00
CS_HIGH    = 1

; The spec minimum is 74 clocks, and the kernel sends 80 because it runs on a
; cold card. Ours has already been through the kernel's init, so it gets more.
INIT_CLOCKS = 80          ; bytes, so 640 clocks
CMD0_TRIES  = 16          ; real cards often ignore the first few


; Set non-zero only when the card is known to have been initialized already;
; that path skips CMD0/CMD8/ACMD41/CMD58 and goes straight to CMD17. The
; current value 0 runs the complete cold-card initialization sequence.
SKIP_INIT = 0

; How many bytes to wait for R1. The spec allows NCR = 0-8 bytes, but this
; card answered CMD17 on byte 17: with the old window of 16 the response was
; missed by one and every command looked like a dead card.
RESP_TRIES = 255

; SD_WAIT = 1 polls BUSY before every data byte in the block readers, which
; is correct on any controller. SD_WAIT = 0 (the default) drops that poll and
; relies on the byte finishing before the loop reads it: every hot loop puts
; at least 11 cycles between the write that starts a byte and the read that
; takes it. Measured byte time (src/apps/sdcard test 6): 17 cycles on the
; original Core2x SD controller, 5 on the 25 MHz core of 2026-11-30. So
; SD_WAIT = 0 needs the 25 MHz core, and sd.init proves it at stage 9: a
; slower controller fails init there instead of returning wrong data.
; Build with -D sd.SD_WAIT=1 for an older core: this file is inside the sd
; namespace, so a plain -D SD_WAIT=1 defines a different symbol and is ignored.
.weak
SD_WAIT = 0
.endweak

; Probe gap for stage 9, in cycles from the write to the BUSY read. Must be
; below every hot loop's gap (11 at the tightest).
SD_PROBE_TRIES = 16


.section code
; Abort the test on a transport/command timeout, retaining the stage.
checked .macro
    bcs +
    jmp failed
+
.endmacro

init
    #push_reg
    #all8
   
    lda #0
    sta result
    sta stage
    sta arg+0
    sta arg+1
    sta arg+2
    sta arg+3
    sta speed
    sta busy_seen
    sta sel_read
    ; Clear diagnostic payload so a partial read is recognizable.
    ldx #0
_clear
    sta sector,x
    sta sector+$100,x
    inx
    bne _clear
    lda #1
    sta stage                 ; initial deselected clocks, slow SPI
    lda #SPI_SPEED
    sta speed
    jsr deselect
    ldy #INIT_CLOCKS
_clocks
     
    lda #$FF
    jsr exchange
    #checked
    dey
    bne _clocks
    
    
.if SKIP_INIT != 0
    jmp _cmd17                ; card is already up; nothing to initialise
.endif

    lda #2
    sta stage                 ; CMD0: enter idle
    lda #CMD0_TRIES
    sta retries
_cmd0
    lda #$95
    sta crc
    lda #0
    jsr command
    bcc _cmd0_retry           ; transport timeout
    cmp #1
    beq _cmd0_ok              ; R1 = idle
_cmd0_retry
    dec retries
    beq _cmd0_give_up
    jsr deselect              ; re-clock deselected, then try again
    ldy #INIT_CLOCKS
_cmd0_clocks
    lda #$FF
    jsr exchange
    dey
    bne _cmd0_clocks
    bra _cmd0
_cmd0_give_up
    jmp failed
_cmd0_ok
    lda #3
    sta stage                 ; CMD8: SD v2 voltage/check pattern
    lda #$01
    sta arg+2
    lda #$AA
    sta arg+3
    lda #$87
    sta crc
    lda #8
    jsr command
    #checked
    cmp #1
    beq +
    jmp failed
+
    ldy #0
_r7
    lda #$FF
    jsr exchange
    #checked
    sta reply,y
    iny
    cpy #4
    bne _r7
    lda reply+2
    cmp #1
    beq +
    jmp failed
+
    lda reply+3
    cmp #$AA
    beq +
    jmp failed
+
    lda #4
    sta stage                 ; CMD55/ACMD41: bounded initialization
    lda #$FF
    sta retries
    lda #1
    sta crc
_init
    lda #0
    sta arg+0
    sta arg+2
    sta arg+3
    lda #55
    jsr command
    #checked
    cmp #2
    bcc +
    jmp failed
+
    lda #$40
    sta arg+0                 ; HCS, argument $40000000
    lda #41
    jsr command
    #checked
    cmp #0
    beq _ready
    cmp #1
    beq +
    jmp failed
+
    dec retries
    bne _init
    jmp failed
_ready

    
    lda #5
    sta stage                 ; CMD58: require block-addressed SDHC/SDXC
    lda #0
    sta arg+0
    lda #58
    jsr command
    #checked
    cmp #0
    beq +
    jmp failed
+
    ldy #0
_ocr
    lda #$FF
    jsr exchange
    #checked
    sta ocr,y
    iny
    cpy #4
    bne _ocr
    lda ocr
    and #$C0                  ; powered up and block addressing
    cmp #$C0
    beq +
    jmp failed
+
    ; Card is up and verified. Drop to the 12.5 MHz clock for data, which is
    ; what the kernel does -- we have been running every transfer at the
    ; 400 kHz init clock, and that is the last difference from a driver that
    ; reads this card correctly.
    lda #$00
    sta speed

_cmd17
    lda #6
    sta stage                 ; CMD17: read sector LBA zero
    lda #$FF
    sta crc                   ; ignored in SPI mode, but the end bit must be 1
    lda #17
    jsr command
    #checked
    cmp #0
    beq +
    jmp failed
+
    lda #7
    sta stage                 ; wait for $FE data token
    ldx #0
    ldy #0
_token
    lda #$FF
    jsr exchange
    #checked
    cmp #$FE
    beq _data
    cmp #$FF
    beq +
    jmp failed                ; unexpected token/error
+
    dey
    bne _token
    dex
    bne _token
    jmp failed
_data
    lda #8
    sta stage                 ; read 512 bytes, then discard CRC bytes
    ldy #0
_first
    lda #$FF
    jsr exchange
    #checked
    sta sector,y
    iny
    bne _first
_second
    lda #$FF
    jsr exchange
    #checked
    sta sector+$100,y
    iny
    bne _second
    lda #$FF
    jsr exchange
    #checked
    lda #$FF
    jsr exchange
    #checked
.if SD_WAIT == 0
    jsr probe_byte_time
    #checked
.endif
    lda #1
    sta result
    bra finish
failed
    lda #$FF
    sta result
finish
    jsr deselect              ; deselect even after an error
    lda #$FF
    jsr exchange              ; trailing clocks; bounded even if SPI stuck
    bcs +
    lda #$FF
    sta result
+
    lda SPI_CTRL
    sta control
    lda #$53
    sta marker
    lda #$44
    sta marker+1
    lda #$54
    sta marker+2
    lda #$31
    sta marker+3              ; SDT1: completion marker
    #pull_reg
    rts

.if SD_WAIT == 0
; Stage 9: prove the controller finishes a byte within 7 cycles, which the
; no-wait block readers (SD_WAIT = 0) depend on. Interrupts off so nothing
; stretches the gap. Card selected and idle: it answers $FF to the clocks.
; C=1 fast enough; C=0 BUSY was still set, or never cleared.
probe_byte_time
    lda #9
    sta stage
    php
    sei
    ldy #SD_PROBE_TRIES
_pb_try
    lda #$FF
    sta @l SPI_DATA           ; byte starts on this write
    nop                       ; 2 + lda long 5: read lands 7 cycles later
    lda @l SPI_CTRL
    bmi _pb_slow
    ldx #0
-   lda @l SPI_CTRL           ; let it finish before the next try
    bpl +
    dex
    bne -
    bra _pb_slow
+   dey
    bne _pb_try
    plp
    sec
    rts
_pb_slow
    ldx #0                    ; drain the byte so the caller can deselect
-   lda @l SPI_CTRL
    bpl +
    dex
    bne -
+   plp
    clc
    rts
.endif

; ------------------------------------------------------------------
; Print the outcome through the terminal.
;   st   stage reached, 1-8
;   r1   most recent card response
;   rs   01 = sector read OK, FF = failed
;   f/i  first non-$FF byte the card sent, and the tries left when it came
;   n    tries left when R1 arrived
;   d    first two bytes of LBA 0;  sig  the $55AA at offset $1FE
; ------------------------------------------------------------------
report
    #push_reg
    #all8
    ldx #0                    ; _banner
    jsr _label
    lda stage
    jsr _hex
    ldx #_r1lbl - _banner
    jsr _label
    lda r1
    jsr _hex
    ldx #_rslbl - _banner
    jsr _label
    lda result
    jsr _hex
    ldx #_flbl - _banner
    jsr _label
    lda first_byte
    jsr _hex
    ldx #_ilbl - _banner
    jsr _label
    lda first_idx
    jsr _hex
    ldx #_nlbl - _banner
    jsr _label
    lda resp_left
    jsr _hex
    ldx #_dlbl - _banner
    jsr _label
    lda sector
    jsr _hex
    lda sector + 1
    jsr _hex
    ldx #_siglbl - _banner
    jsr _label
    lda sector + $1fe
    jsr _hex
    lda sector + $1ff
    jsr _hex
    #pull_reg
    rts

; X = byte offset into the string table below. Prints up to the terminator.
_label
    lda _banner,x
    beq _label_done
    jsr terminal.write
    inx
    bra _label
_label_done
    rts

_banner
.if SD_SLOT == 0
    .text "SD0 st=", 0       ; external slot, $F01D00
.else
    .text "SD1 st=", 0       ; internal slot, $F01D20
.endif
_r1lbl
    .text " r1=", 0
_rslbl
    .text " rs=", 0
_flbl
    .text " f=", 0
_ilbl
    .text " i=", 0
_nlbl
    .text " n=", 0
_dlbl
    .text " d=", 0
_siglbl
    .text " sig=", 0

; A -> two hex digits on screen.
_hex
    pha
    lsr a
    lsr a
    lsr a
    lsr a
    jsr _nybble
    pla
    jsr _nybble
    rts

_nybble
    and #$0f
    cmp #10
    bcc _digit
    clc
    adc #'A' - 10
    bra _emit
_digit
    clc
    adc #'0'
_emit
    jsr terminal.write
    rts

; ------------------------------------------------------------
; Card select. speed always carries bit 0 clear, so one ora covers both senses.
select
    lda speed
.if CS_HIGH != 0
    ora #$01
.endif
    sta SPI_CTRL
    rts

deselect
    lda speed
.if CS_HIGH == 0
    ora #$01
.endif
    sta SPI_CTRL
    rts

; Transfer one byte. Preserve X/Y. C=1 success, C=0 hardware timeout.
; LDA long replaces BIT absolute; the sign bit is the SPI busy flag.
exchange
    phx
    sta SPI_DATA              ; writing the data port starts the transfer


    ldx #0
_busy
    lda SPI_CTRL
    bpl _done
    dex
    bne _busy
    plx
    clc
    rts
_done
    lda SPI_DATA
    plx
    sec
    rts

; ------------------------------------------------------------
; Receive one data block into `sector`: wait for the $FE start token, then
; the 512 data bytes, then the two CRC bytes. A read command (CMD17, or a
; CMD18 still running) must already have been accepted with the card
; selected. C=1 OK; C=0 on a timeout or an error token.
;
; Used by fat.read_sector (one block per CMD17) and by multi-block streams
; (one block per call, all under one CMD18), so the byte loop exists once.
; ------------------------------------------------------------
; These loops use bank $F0 only between receive_begin and banked_crc_tail.
; Absolute SPI accesses cost one cycle less than long accesses, and STX
; starts the next transfer without the old TAX/LDA #$FF/STA/TXA shuffle.
; BUSY is polled only when SD_WAIT = 1; see SD_WAIT above.
; As before, the hot loops have no per-byte hardware timeout.
; X/Y MUST be 8-bit: a 16-bit STX would write the register after SPI_DATA.
; All RAM accessed while DBR=$F0 is direct-page or long-indirect. The IRQ
; handlers save DBR and set their own bank, so audio remains interruptible.
receive_begin .macro
    phb
    lda #`SPI_DATA
    pha
    plb
    ldx #$FF
    stx @w SPI_DATA & $ffff
.if SD_WAIT == 0
    nop                       ; first read 10 cycles after the stx, not 6
    nop
.endif
    ldy #0
.endmacro

; Wait for the byte in flight to finish. Absolute addressing: DBR = $F0.
; Nothing at all when SD_WAIT = 0.
spi_wait .macro
.if SD_WAIT
-   lda @w SPI_CTRL & $ffff
    bmi -
.endif
.endmacro

read_block
    #push_reg
    #all8
    jsr wait_token
    bcc _rb_fail
    ; dest2 is read_block's own pointer. Keep the public dest unchanged. The indirect store lets DBR select
    ; the SPI bank while this pointer still addresses bank-zero RAM.
    lda #<sector
    sta dest2
    lda #>sector
    sta dest2 + 1
    lda #`sector
    sta dest2 + 2
    lda #2
    sta passes
    #receive_begin
_rb_byte
    #spi_wait
    lda @w SPI_DATA & $ffff
    stx @w SPI_DATA & $ffff    ; X=$FF; next byte starts without changing A
    sta [dest2],y
    iny
.if SD_WAIT
    nop                        ; first BUSY check at 17 cycles, not 15: see below
.endif
    bne _rb_byte
    inc dest2 + 1
    dec passes
    bne _rb_byte
    jmp banked_crc_tail

_rb_fail
    #pull_reg
    clc
    rts

; Wait for a data block's $FE start token. 8-bit A/X/Y on entry; uses X and
; Y as a 65,536-try bound. C=1 got it; C=0 timeout or an error token.
wait_token
    ldx #0
    ldy #0
_wt
    lda #$FF
    jsr exchange
    bcc _wt_fail
    cmp #$FE
    beq _wt_ok
    cmp #$FF
    bne _wt_fail              ; anything else is an error token
    dey
    bne _wt
    dex
    bne _wt
_wt_fail
    clc
    rts
_wt_ok
    sec
    rts

; ------------------------------------------------------------
; read_block, but straight to [dest] instead of into `sector`.
;
;   read_block_to    512 bytes to dest, dest + 1, ... ; dest += 512
;
; dest (direct page, 24-bit) is left just past what was written, so the
; consecutive blocks of one destination need it set only once. It may
; cross a 64 KB bank: the long-indirect stores and pointer increments
; both carry into the bank byte.
;
; Same overlapped loop as read_block, with a long-indirect store and no
; copy afterwards. That removes the caller's MVN (7 cycles a byte). Measured need: the video player's frames spent ~160,000 cycles each
; copying out of `sector` (src/apps/video, 2026-11-19).
;
; The block is always stored whole, all 512 bytes: a caller with fewer real
; bytes must make sure the rest are harmless where they land.
; ------------------------------------------------------------
; Direct pixels share a four-byte loop-control check. Each byte still waits
; independently for BUSY and starts the next transfer before storing A.
; A byte takes exactly 17 cycles from the stx that starts it (measured
; 2026-11-24, src/apps/sdcard test 6). A BUSY check before that always
; fails and costs a 7-cycle re-check, so each copy pads the gap to its next
; check to exactly 17: `pad` = 5 when the next copy follows at once (6 + 2
; + 5 + 4), 2 before the closing bne (6 + 2 + 2 + 3 + 4). nop and bit dp
; change no flag the loop reads: bne tests the last iny, bmi its own lda.
receive_to_pixel .macro pad
    #spi_wait
    lda @w SPI_DATA & $ffff
    stx @w SPI_DATA & $ffff
    sta [dest],y
    iny
.if SD_WAIT == 0
.elsif \pad == 5
    nop
    bit passes                ; 3 cycles; direct page, so bank 0 under DBR $F0
.elsif \pad == 2
    nop
.endif
.endmacro

.if SD_WAIT == 0
; No-wait version (2026-11-30): self-modified `sta long,x` stores, for any
; destination. Before the loop the eight
; stores are patched with dest (the first 256 bytes) and dest + 256 (the
; second), so each byte is lda 4 + sty 4 + sta long,x 5 + inx 2 = 15 cycles
; plus a quarter branch, against 16.75 with sta [dest],y. long,x carries
; into the bank byte, so dest need not be aligned and a sector may cross a
; bank. Needs DBR = 0 and writable bank-0 code.
; dest is left 512 further on, as before.
rbt_read .macro
    lda @w SPI_DATA & $ffff
    sty @w SPI_DATA & $ffff    ; start the next byte (Y = $FF)
.endmacro

read_block_to
    #push_reg
    #all8
    jsr wait_token
    bcs +
    jmp _rbt_fail
+   #all16
    lda dest                   ; first half: dest
    sta _rbt_s0 + 1
    sta _rbt_s1 + 1
    sta _rbt_s2 + 1
    sta _rbt_s3 + 1
    clc
    adc #256                   ; second half: dest + 256
    sta _rbt_s4 + 1
    sta _rbt_s5 + 1
    sta _rbt_s6 + 1
    sta _rbt_s7 + 1
    #all8                      ; sep keeps the carry for the bank
    lda dest + 2
    sta _rbt_s0 + 3
    sta _rbt_s1 + 3
    sta _rbt_s2 + 3
    sta _rbt_s3 + 3
    adc #0
    sta _rbt_s4 + 3
    sta _rbt_s5 + 3
    sta _rbt_s6 + 3
    sta _rbt_s7 + 3
    #all16
    lda dest                   ; dest += 512 for the caller
    clc
    adc #512
    sta dest
    #all8
    lda dest + 2
    adc #0
    sta dest + 2
    phb
    lda #`SPI_DATA
    pha
    plb
    ldy #$FF
    sty @w SPI_DATA & $ffff    ; start byte 0
    nop                       ; first read 10 cycles after the sty
    nop
    ldx #0
_rbt_first
    #rbt_read
_rbt_s0 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s1 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s2 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s3 sta @l 0,x             ; operand patched per sector
    inx
    bne _rbt_first             ; X wraps after 64 four-byte groups
_rbt_second
    #rbt_read
_rbt_s4 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s5 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s6 sta @l 0,x             ; operand patched per sector
    inx
    #rbt_read
_rbt_s7 sta @l 0,x             ; operand patched per sector
    inx
    bne _rbt_second
    jmp banked_crc_tail        ; the last sty started the first CRC byte
_rbt_fail
    #pull_reg
    clc
    rts
.else
read_block_to
    #push_reg
    #all8
    jsr wait_token
    bcc _rbt_fail
    lda #2                    ; two passes of 256
    sta passes
    #receive_begin
_rbt_byte
    #receive_to_pixel 5
    #receive_to_pixel 5
    #receive_to_pixel 5
    #receive_to_pixel 2
    bne _rbt_byte              ; Y wraps after 64 four-pixel groups
    inc dest + 1
    bne +
    inc dest + 2             ; full-height frames cross a bank
+   dec passes
    bne _rbt_byte
    jmp banked_crc_tail
_rbt_fail
    #pull_reg
    clc
    rts
.endif

; All block readers arrive with #push_reg still on the stack and the
; first CRC byte already on the wire. The banked readers also saved DBR;
; bitmap readers keep DBR=0 and jump directly to crc_tail.
banked_crc_tail
    plb                       ; restore DBR before exchange / absolute RAM
    ; fall through

crc_tail
-   lda @l SPI_CTRL
    bmi -
    lda @l SPI_DATA           ; first CRC byte, discarded
    lda #$FF
    jsr exchange              ; second CRC byte, discarded
    bcc _ct_fail
    #pull_reg
    sec
    rts
_ct_fail
    #pull_reg
    clc
    rts

; ------------------------------------------------------------
; Start a multi-block read (CMD18) at `arg` (block address, MSB first).
; Leaves the card selected and the transfer running: take each block with
; read_block, and end with multi_stop. Nothing else may use the card
; in between. C=1 OK.
;
; Against CMD17 per sector this saves the command, its response wait and the
; card's per-command access delay on every block but the first.
; ------------------------------------------------------------
multi_start
    #push_reg
    #all8
    lda #$FF
    sta crc                   ; ignored in SPI mode, end bit must be 1
    lda #18
    jsr command
    bcc _ms_fail
    cmp #0
    bne _ms_fail
    #pull_reg
    sec
    rts
_ms_fail
    jsr deselect
    #pull_reg
    clc
    rts

; ------------------------------------------------------------
; Stop a multi-block read with CMD12 (STOP_TRANSMISSION), then deselect.
;
; Sent here byte by byte rather than through `command`, which deselects
; before every command -- and the card is still mid-transfer. The procedure
; is the usual SPI one (as in FatFs): the byte after CMD12 is a stuff byte
; and is discarded, then comes R1, then the card holds the line low (busy)
; until it is ready, then $FF. C=1 OK.
; ------------------------------------------------------------
mst_fail_far                  ; multi_stop's exits that a branch can't reach
    jsr deselect
    #pull_reg
    clc
    rts

multi_stop
    #push_reg
    #all8
    lda #1                    ; stop_why: 1 no R1 (or exchange timeout),
    sta stop_why              ; 2 R1 nonzero (stop_r1), 3 busy timeout, 0 OK
    stz stop_r1
    ldy #0
-   lda stop_packet,y
    jsr exchange
    bcc mst_fail_far
    iny
    cpy #6
    bne -
    lda #$FF
    jsr exchange              ; the stuff byte
    bcc mst_fail_far
    ; R1 can come late. On the 25 MHz core (2026-11-30, tig3_10b.vid, the
    ; file's last frame) the card sent no R1 in 16 bytes, nor in 255 (~0.6
    ; ms): presumably still fetching the next block of the CMD18. Wait up to
    ; 65,535 bytes (~150 ms). stop_wait counts them; stop_seen keeps the
    ; first four, to tell an idle $FF line from data still streaming.
    stz stop_wait
    stz stop_wait + 1
_mst_r1
    lda #$FF
    jsr exchange
    bcc mst_fail_far
    sta r1
    ldy stop_wait + 1
    bne +
    ldy stop_wait
    cpy #4
    bcs +
    sta stop_seen,y
+   lda r1
    bpl _mst_response         ; R1 has bit 7 clear
    inc stop_wait
    bne _mst_r1
    inc stop_wait + 1
    lda stop_wait + 1
    cmp #$FF
    bne _mst_r1
    bra _mst_fail             ; 65,280 bytes and no R1
_mst_response
    pha
    lda stop_wait + 1         ; keep the longest wait since boot
    cmp stop_wait_max + 1
    bcc _mst_kept
    bne _mst_new
    lda stop_wait
    cmp stop_wait_max
    bcc _mst_kept
_mst_new
    lda stop_wait
    sta stop_wait_max
    lda stop_wait + 1
    sta stop_wait_max + 1
_mst_kept
    pla
    sta stop_r1
    cmp #0
    beq +
    lda #2
    sta stop_why
    bra _mst_fail              ; a nonzero R1 is a command error
+   lda #3
    sta stop_why
_mst_busy
    ldx #0
    ldy #0
-   lda #$FF
    jsr exchange
    bcc _mst_fail
    cmp #$FF
    beq _mst_done
    dey
    bne -
    dex
    bne -
    bra _mst_fail
_mst_done
    stz stop_why
    jsr deselect
    lda #$FF
    jsr exchange              ; release the line, as after any command
    bcc _mst_fail
    #pull_reg
    sec
    rts
_mst_fail
    jsr deselect
    #pull_reg
    clc
    rts

stop_packet
    .byte $40 | 12, 0, 0, 0, 0, $61   ; CMD12, argument 0, CRC7 + end bit

; A=command number. arg is four bytes in wire order (MSB first).
; Leaves card selected. Returns R1 in A and records it; C=0 on timeout.
command
    stz first_byte            ; capture is per command, so the fields below
    stz first_idx             ; always describe the attempt that just ran
    ora #$40
    sta cmd
  
    jsr deselect
    lda #$FF
    jsr exchange
    bcc _error
    jsr select
    lda SPI_CTRL
    sta sel_read              ; what the select write actually took
    ldx #0
    ldy #0
_wait
     
    lda #$FF
    jsr exchange
    bcc _error
    cmp #$FF
    beq _send
    dey
    bne _wait
    dex
    bne _wait
    bra _error
_send
    
    ldy #0
_packet
    lda cmd,y                 ; cmd, four argument bytes, CRC
    jsr exchange
    bcc _error
    iny
    cpy #6
    bne _packet
   
    ldy #RESP_TRIES
_response
    lda #$FF
    jsr exchange
    bcc _error
    sta r1
    cmp #$FF
    beq _check                ; still idle, nothing to record
    ldx first_idx
    bne _check                ; already captured the first one
    sta first_byte
    tya
    sta first_idx             ; tries left, so 255 means it came straight away
_check
    lda r1
    bpl _ok
    dey
    bne _response
_error
    clc
    rts
_ok
    sty resp_left             ; RESP_TRIES - this = bytes the card took
    sec
    rts
.endsection

.section dpage
passes  .byte 0               ; block-reader counter; independent of DBR
dest    .fill 3, 0            ; read_block_to / _win / _rows: where the bytes go
dest2   .fill 3, 0            ; read_block's own pointer into `sector`
.endsection

.section variables
; This follows video's 64-byte snapshot at $8000.
status
result  .byte 0               ; 0=in progress, 1=read OK, FF=failed
stage   .byte 0               ; stage numbers documented above
r1      .byte 0               ; most recent command response
stop_why .byte 0              ; multi_stop's last outcome, see multi_stop
stop_r1  .byte 0              ; multi_stop's R1, or 0 if none arrived
stop_wait .word 0             ; multi_stop: bytes before R1 came
stop_wait_max .word 0         ; most stop_wait has been since the program started
stop_seen .fill 4, 0          ; multi_stop: first four bytes after the stuff byte
control .byte 0
ocr     .fill 4, 0
marker  .fill 4, 0
reply   .fill 4, 0            ; CMD8 R7
sector  .fill 512, 0
cmd     .byte 0
arg     .fill 4, 0
crc     .byte 0
speed   .byte 0
retries .byte 0
heart_beat .byte $61
; Reserved transport diagnostic. init clears it, but the current exchange
; routine does not update it.
busy_seen  .byte 0
; SPI_CTRL read back immediately after the select write in command. We fail at
; CMD0, so this is always CMD0's. $03 = the select bit took.
sel_read   .byte 0
; Tries left when R1 arrived. RESP_TRIES minus this is how many bytes the
; card actually took to answer.
resp_left  .byte 0
; First byte the card sent that was not $FF, and the try count remaining when
; it arrived ($FF = the very first read). Reset at the top of every command,
; so these always describe the attempt that just ran, unlike r1.
first_byte .byte 0
first_idx  .byte 0
.endsection
.endnamespace
