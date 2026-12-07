; Streaming checksums are diagnostic work, not part of playback. At CD-quality
; PCM rates their per-byte cost is large enough to starve the decoder, so only
; tests that validate byte identity enable them before including this file.
.weak
VS1053_STREAM_CHECKSUM = 0
.endweak

; ---- EXPERIMENT, 2026-09-16 -------------------------------------
; Feed a surplus over the derived byte rate, so the codec's own input buffer --
; the only real cushion in the system -- runs fuller and can absorb a VBR file's
; dense passages. N shifts means +1/2^N: 3 is +12.5%, 4 is +6.25%. 0 disables
; it and restores exact rate pacing.
;
; What this is really testing: whether the FPGA back-pressures when the codec is
; saturated. Watch the FIFO readout in the browser header while diablo plays.
;   - climbs into the hundreds  -> it buffers, so a surplus plus a FIFO brake is
;                                  a real fix
;   - stays near 0040 and the audio runs ahead -> bytes are being dropped, there
;                                  is no back-pressure, and the Xing TOC is the
;                                  way to track VBR instead
.weak
VS1053_RATE_SURPLUS_SHIFT = 0
.endweak

; ------------------------------------------------------------------
; VS1053b compressed-audio playback for the F256K2 / Core2x flat I/O map.
;
; With MMU_IO_CTRL.MOVE_IO set, the old $D700 registers live at
; $F0:1700.  For RAM playback the caller supplies a 24-bit source address and
; a 32-bit byte count:
;
;     vs1053.source_addr = first byte to send
;     vs1053.length = exact number of bytes to send
;
; Call init once, then use play_paced for a RAM buffer.  For a FAT stream,
; call stream_start after fat.stream_open and call play_streamed regularly
; from the application loop.  The paced paths observe irq.sof_counter; they
; never consume the application's irq.semaphore.
; Calls return C=1 on success.  status is:
;   0 success, 1 CODEC timeout, 2 SCI timeout, 3 FIFO-full timeout,
;   4 FIFO-drain timeout, 5 FAT stream error
; ------------------------------------------------------------------

vs1053 .namespace

; Page-0 I/O after MOVE_IO.  These must be long addresses: $Dxxx is RAM
; in this application's bank-0 map.
CODEC_DATA      = $f01620
CODEC_ADDR      = $f01621
CODEC_CTRL      = $f01622

SCI_CTRL        = $f01700
SCI_ADDR        = $f01701
SCI_DATA_LO     = $f01702
SCI_DATA_HI     = $f01703
FIFO_COUNT_LO   = $f01704
FIFO_COUNT_HI   = $f01705
FIFO_DATA       = $f01707

SCI_MODE        = $00          ; VS1053b register numbers, for sci_write
SCI_CLOCKF      = $03

; SCI_MODE bits, from the VS1053b datasheet 8.7.1. The register defaults to
; SM_SDINEW alone, so every write here ORs that back in.
SM_RESET        = $0004        ; bit 2, soft reset, self-clearing
SM_CANCEL       = $0008        ; bit 3, cancel decoding the current file
SM_SDINEW       = $0800        ; bit 11, VS1002 native SPI mode

; Datasheet 9.5.2, "Cancelling Playback": after setting SM_CANCEL, keep sending
; data until the bit clears -- bounded at 2048 bytes -- then send 2052 bytes of
; endFillByte. We cannot poll SM_CANCEL (see stop), so both bounds are simply
; sent in full. endFillByte is read from the chip in the datasheet's procedure;
; 0 is its default and the usual practical choice for MP3 and WAV.
CANCEL_BYTES    = 2048
FILL_BYTES      = 2052
FLUSH_BYTES     = CANCEL_BYTES + FILL_BYTES
; **Measured 2026-09-16: the FIFO is 2,048 bytes, not the 4 KB long assumed.**
; Occupancy stops dead at $07FF even with this threshold raised to $0E, so
; $0800 is the hardware depth.
;
; That means $08 here is not "half full" -- it is *completely full*, and the
; driver runs with no margin. It is safe only because correct rate pacing keeps
; occupancy near zero (measured max $0040 at 193 kbps); the 512-byte unchecked
; burst below would overflow if the FIFO were ever near the mark.
FIFO_HALF_HI    = $08
FIFO_DEPTH      = $0800        ; measured, not from the datasheet
PREFILL_BYTES   = 1024         ; small cushion before paced writes begin
STREAM_PREFILL_SECTORS = 4     ; base prefill, before topping up to a cushion

; ---- TRIED 2026-09-16, DID NOT HELP. Left at 0. ------------------
; Keep queueing sectors past the base prefill until the FIFO *reads* a cushion.
;
; A fixed sector count does not build one: at stream_start the codec is empty
; and swallows everything, so occupancy stays at zero and playback then runs
; with the feed exactly matching the drain -- measured max $0040. The 2 KB FIFO
; sits unused, which is the obvious suspect for diablo.mp3's residual VBR
; glitches, where a dense passage briefly outruns a fixed average rate.
;
; Compared on the high nibble, so granularity is 256 bytes: a reading of 5 means
; occupancy is 1,280..1,535, and one more 512-byte sector tops out at 2,047 --
; just inside the measured 2,048 depth, so nothing is dropped. Do not raise this
; to 6: 1,791 + 512 would overflow.
; Result: it fills the FIFO as intended -- occupancy reached $07CA -- but the
; cushion drains to 0000 within a second and never returns, and diablo.mp3's
; glitches were unchanged. The comparison that settles it: eruption10.mp3 also
; sits at 0000 in steady state and plays perfectly. **An empty FIFO is normal,
; not starvation.** The real buffer is inside the codec and stays full; this
; FIFO is the last 2 KB of pipe, and exact rate pacing keeps it empty by
; definition, because it feeds precisely what is drained.
;
; So diablo's residual glitches are not a buffering problem. They are the VBR
; variance itself -- 8 to 160 kbps against one fixed average rate.
;
; 0 disables the top-up. Raise to 5 to re-run the experiment; do not exceed 5,
; because the comparison is on the high nibble and 1,791 + 512 would overflow
; the measured 2,048 depth.
STREAM_PREFILL_HI      = 0
STREAM_PREFILL_EXTRA   = 8     ; hard cap on extra sectors, in case it never fills
FIFO_WARMUP_FRAMES     = 60    ; skip one second before trusting the FIFO minimum
STREAM_MAX_CATCHUP_FRAMES = 4 ; recover quotas missed during a slow SD read
SOF_RATE        = 60
MP3_BYTES_PER_SECOND = MP3_FILE_BITRATE_KBPS * 125
TAIL_FRAMES     = 30           ; let the final buffered bytes finish

STREAM_IDLE     = 0
STREAM_PLAYING  = 1
STREAM_TAIL     = 2
STREAM_DONE     = 3
STREAM_ERROR    = $ff

.section code

; Enable every CODEC input, including AIN4 (the VS1053b), then raise the
; decoder clock to 4.5x.  This is the sequence used by the board example.
init
    #push_reg
    #all8
    stz status

    lda #$1f
    sta CODEC_DATA
    lda #$2a
    sta CODEC_ADDR
    lda #$01
    sta CODEC_CTRL
    jsr wait_codec
    bcc _codec_timeout

    #all16
    lda #$c000                ; SCI_CLOCKF = $C000, 4.5x XTALI
    sta sci_value
    #all8
    lda #SCI_CLOCKF
    jsr sci_write
    bcc _sci_timeout

    #all8
    #pull_reg
    sec
    rts

_codec_timeout
    #all8
    lda #1
    sta status
    bra _init_fail
_sci_timeout
    #all8
    lda #2
    sta status
_init_fail
    #pull_reg
    clc
    rts

; The CODEC controller holds bit 0 high while its serial write is active.
; Global rather than _local: sci_write and stop are separate global labels, and
; a _local here would be scoped to init alone.
wait_codec
    #acc8idx16
    ldx #0
_codec_busy
    lda CODEC_CTRL
    and #$01
    beq _codec_ready
    dex
    bne _codec_busy
    clc
    rts
_codec_ready
    sec
    rts

; The VS FPGA interface exposes its command-busy state in bit 7.
wait_sci
    #acc8idx16
    ldx #0
_sci_busy
    lda SCI_CTRL
    bpl _sci_ready
    dex
    bne _sci_busy
    clc
    rts
_sci_ready
    sec
    rts

; ------------------------------------------------------------
; Write one VS1053b SCI register through the FPGA interface.
; Entry: 8-bit A = register number, sci_value = the 16-bit value.
; Exit:  C=1, or C=0 with status 2 if the interface stayed busy.
;
; The value travels in a variable rather than a register because A is 8-bit
; here, and moving 16 bits through X would drag in the hidden B accumulator.
; ------------------------------------------------------------
sci_write
    #push_reg
    #all8
    sta SCI_ADDR
    lda sci_value + 0
    sta SCI_DATA_LO
    lda sci_value + 1
    sta SCI_DATA_HI
    lda #$01                  ; pulse start
    sta SCI_CTRL
    lda #0
    sta SCI_CTRL
    jsr wait_sci
    bcc _sciw_timeout
    #pull_reg
    sec
    rts
_sciw_timeout
    #all8
    lda #2
    sta status
    #pull_reg
    clc
    rts

; ------------------------------------------------------------
; Stop playback and leave the decoder ready for a different file.
;
; This is the datasheet's "Cancelling Playback" (9.5.2), adapted to an
; interface that cannot read SCI registers back:
;
;   1. stop queueing file data
;   2. set SM_CANCEL
;   3. keep sending data -- zeros -- so the codec notices the cancel. It then
;      stops decoding and **discards its stream buffer**, which is what makes
;      the old track stop rather than play out.
;   4. send endFillByte so no format is left part-decoded
;   5. drain the FPGA FIFO
;
; The two departures from the book, both forced by the hardware interface:
;
; **SM_CANCEL is never polled.** Steps 3 and 6 of 9.5.2 want SCI_MODE read back
; to see the bit clear. The Core2x FPGA interface at $D700 exposes SCI address
; and data as write-only, with no documented read path, so instead the full
; 2048-byte bound the datasheet gives is simply sent.
;
; **endFillByte is assumed to be 0** rather than read from WRAM $1E06, for the
; same reason. Zero is its default and the usual choice for MP3 and WAV.
;
; The FPGA's own FIFO has no documented flush, so whatever is already queued
; there still reaches the chip -- but that is exactly the "continue sending
; audio file" the procedure calls for, so it costs nothing.
;
; Exit: C=1, or C=0 with status 2 (SCI busy), 3 (FIFO stayed full) or
; 4 (FIFO would not drain).
; ------------------------------------------------------------
stop
    #push_reg
    #all8
    stz status

    lda #STREAM_IDLE          ; nothing queues file data from here on
    sta stream_state
    stz tail_left
    stz prefill_left

    #all16
    lda #SM_SDINEW | SM_CANCEL
    sta sci_value
    #all8
    lda #SCI_MODE
    jsr sci_write
    bcc _stop_fail

    jsr flush_silence         ; let the codec see the cancel, then fill
    bcc _stop_fail
    jsr drain                 ; and let the FPGA FIFO empty
    bcc _stop_fail

    #pull_reg
    sec
    rts
_stop_fail
    #pull_reg
    clc
    rts

; ------------------------------------------------------------
; Push FLUSH_BYTES zero bytes into the FIFO, with the same occupancy polling
; play uses. That is CANCEL_BYTES to carry the cancel through, then FILL_BYTES
; of endFillByte. Exit: C=1, or C=0 with status 3.
; ------------------------------------------------------------
flush_silence
    #push_reg
    #all16
    lda #FLUSH_BYTES
    sta flush_left

_flush_byte
    #acc8idx16
    ldx #0
_flush_busy
    ; Low byte first, exactly as play does: the FPGA may latch the high byte
    ; on that read.
    lda FIFO_COUNT_LO
    lda FIFO_COUNT_HI
    and #$0f
    cmp #FIFO_HALF_HI
    bcc _flush_room
    dex
    bne _flush_busy
    #all8
    lda #3
    sta status
    #pull_reg
    clc
    rts

_flush_room
    lda #0
    sta FIFO_DATA
    #all16
    dec flush_left
    bne _flush_byte
    #all8
    #pull_reg
    sec
    rts

; Send exactly length bytes beginning at source_addr.  Polling each byte
; is deliberately conservative and leaves half of the FPGA's 4 KB FIFO free.
; That avoids an overrun without making assumptions about the file's bitrate.
play
    #push_reg
    #all8
    stz status

    lda source_addr + 0
    sta stream_ptr + 0
    lda source_addr + 1
    sta stream_ptr + 1
    lda source_addr + 2
    sta stream_ptr + 2

    lda length + 0
    sta remaining + 0
    lda length + 1
    sta remaining + 1
    lda length + 2
    sta remaining + 2
    lda length + 3
    sta remaining + 3

    lda remaining + 0
    ora remaining + 1
    ora remaining + 2
    ora remaining + 3
    beq _play_done

    #acc8idx16
    ldy #0
_next_byte
    ldx #0
_fifo_busy
    ; Read the 12-bit count low byte first, exactly as a 16-bit PEEK does in
    ; the board example.  The FPGA may latch the high byte on this read.
    lda FIFO_COUNT_LO
    lda FIFO_COUNT_HI
    and #$0f                  ; count is a 12-bit occupied-byte count
    cmp #FIFO_HALF_HI
    bcc _fifo_room
    dex
    bne _fifo_busy
    #all8
    lda #3
    sta status
    #pull_reg
    clc
    rts

_fifo_room
    lda [stream_ptr],y
    sta FIFO_DATA
    iny
    bne +
    inc stream_ptr + 2        ; Y wrapped after a full 64 KB
+
    #all16
    lda remaining
    bne +
    dec remaining + 2
+
    dec remaining
    lda remaining
    ora remaining + 2
    beq _play_done_16
    #acc8idx16
    bra _next_byte

_play_done_16
    #all8
_play_done
    #pull_reg
    sec
    rts

; Paced playback for either the generated constant-bitrate MP3 or a WAV.
;
; The current hardware test suggests the FIFO counter is not throttling writes:
; roughly one FIFO of data played although the complete source was sent.
; This routine therefore preloads only 1 KB and then writes one calculated
; quota per video frame.  SOF is already enabled by irq.install.
;
; A RIFF/WAVE file carries its byte rate at header offset 28.  For other input,
; derive the rate from MP3_FILE_BITRATE_KBPS in constants.asm.  A fractional
; accumulator alternates adjacent frame quotas to reproduce the exact bytes
; per second without slowly filling or emptying the FIFO.  No FIFO-count
; register is consulted here.
play_paced
    #push_reg
    #all8
    stz status

    lda source_addr + 0
    sta stream_ptr + 0
    lda source_addr + 1
    sta stream_ptr + 1
    lda source_addr + 2
    sta stream_ptr + 2

    lda length + 0
    sta remaining + 0
    lda length + 1
    sta remaining + 1
    lda length + 2
    sta remaining + 2
    lda length + 3
    sta remaining + 3

    jsr _choose_frame_quota
    lda irq.sof_counter
    sta paced_frame

    lda remaining + 0
    ora remaining + 1
    ora remaining + 2
    ora remaining + 3
    beq _paced_tail

    #acc8idx16
    ldy #0
    ldx #PREFILL_BYTES
_paced_prefill
    jsr _paced_put
    bcc _paced_tail
    dex
    bne _paced_prefill

_paced_wait
    lda irq.sof_counter
    cmp paced_frame
    beq _paced_wait
    sta paced_frame

    jsr _next_frame_quota
_paced_frame
    jsr _paced_put
    bcc _paced_tail
    dex
    bne _paced_frame
    bra _paced_wait

; Queue one byte and return C=1 if more source bytes remain.  Y is the offset
; within the current 64-KB source bank and stream_ptr+2 advances when it wraps.
_paced_put
    lda [stream_ptr],y
    sta FIFO_DATA
    iny
    bne +
    inc stream_ptr + 2
+
    #all16
    lda remaining
    bne +
    dec remaining + 2
+
    dec remaining
    lda remaining
    ora remaining + 2
    #acc8idx16
    beq _paced_last
    sec
    rts

_paced_last
    clc
    rts

; The final byte was accepted by the FPGA but can still be buffered.  Half a
; second covers the small initial prefill plus scheduling variation.
_paced_tail
    #acc8idx16
    ldx #TAIL_FRAMES
    lda irq.sof_counter
    sta paced_frame
_paced_tail_wait
    lda irq.sof_counter
    cmp paced_frame
    beq _paced_tail_wait
    sta paced_frame
    dex
    bne _paced_tail_wait
    #all8
    #pull_reg
    sec
    rts

; Return the next 60-Hz byte allowance in X.  frame_quota is floor(rate/60);
; the fractional accumulator distributes the division remainder exactly.
_next_frame_quota
    lda quota_accum
    clc
    adc quota_remainder
    cmp #SOF_RATE
    bcc _next_base_quota
    sbc #SOF_RATE
    sta quota_accum
    ldx frame_quota
    inx
    rts
_next_base_quota
    sta quota_accum
    ldx frame_quota
    rts

; Select a 60-Hz byte quota.  Standard WAV files store a 32-bit average byte
; rate at offsets 28-31.  Other input uses MP3_BYTES_PER_SECOND.  Division is
; repeated subtraction because it runs only once per file and keeps the code
; independent of a hardware math unit.
;
; A caller that already knows the rate can set byte_rate_override first and
; skip detection entirely; zero means detect.  This exists because the RAM
; path has no MP3 header scan -- detect_mpeg and detect_xing read sd.sector
; directly and so serve only the streaming path -- which means every MP3
; played from RAM otherwise falls back to MP3_FILE_BITRATE_KBPS no matter
; what it really is.  A 192 kbps file fed at 32 kbps underfeeds 6x.
;
; Only play_paced reaches here, so the override cannot affect streaming.
_choose_frame_quota
    #acc8idx16
    stz quota_accum

    lda byte_rate_override + 0
    ora byte_rate_override + 1
    ora byte_rate_override + 2
    ora byte_rate_override + 3
    beq _quota_detect
    lda byte_rate_override + 0
    sta byte_rate + 0
    lda byte_rate_override + 1
    sta byte_rate + 1
    lda byte_rate_override + 2
    sta byte_rate + 2
    lda byte_rate_override + 3
    sta byte_rate + 3
    jmp set_byte_rate

_quota_detect
    ldy #0
    lda [stream_ptr],y
    cmp #'R'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'I'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'F'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'F'
    bne _quota_not_wav
    ldy #8
    lda [stream_ptr],y
    cmp #'W'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'A'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'V'
    bne _quota_not_wav
    iny
    lda [stream_ptr],y
    cmp #'E'
    bne _quota_not_wav
    bra _quota_wav
_quota_not_wav
    lda #<MP3_BYTES_PER_SECOND
    sta byte_rate + 0
    lda #>MP3_BYTES_PER_SECOND
    sta byte_rate + 1
    lda #((MP3_BYTES_PER_SECOND >> 16) & $ff)
    sta byte_rate + 2
    lda #((MP3_BYTES_PER_SECOND >> 24) & $ff)
    sta byte_rate + 3
    jmp set_byte_rate

_quota_wav
    ldy #28
    lda [stream_ptr],y
    sta byte_rate + 0
    iny
    lda [stream_ptr],y
    sta byte_rate + 1
    iny
    lda [stream_ptr],y
    sta byte_rate + 2
    iny
    lda [stream_ptr],y
    sta byte_rate + 3
    ora byte_rate + 2
    ora byte_rate + 1
    ora byte_rate + 0
    beq _quota_not_wav        ; a zero rate means a bad header: use the default
    jmp set_byte_rate


; ------------------------------------------------------------
; ------------------------------------------------------------
; C=1 if sd.sector opens with a Xing/Info VBR header, in which case byte_rate
; is set to the file's true average and set_byte_rate has been called.
;
; The tag sits a fixed distance past the frame header, decided by version and
; channel mode, and carries a flags word then optional fields. Both the frame
; count and the byte count are required; without them there is nothing to
; average.
;
;   byte_rate = total_bytes / (frames * samples_per_frame / sample_rate)
;
; Entry: 8-bit A, 16-bit X.
; ------------------------------------------------------------
detect_xing
    #acc8idx16
    ldx #0
    jsr mpeg_header_at_x
    bcs +
    clc
    rts
+
    ; Version, from byte 1 bits 4:3. %11 is MPEG1 (1152 samples/frame and the
    ; wider tag offsets); everything else is MPEG2 or 2.5 at 576.
    lda sd.sector + 1
    and #$18
    cmp #$18
    beq _xg_v1
    ldx #21                   ; MPEG2/2.5, not mono
    ldy #13                   ; MPEG2/2.5, mono
    lda #0
    bra _xg_ver_done
_xg_v1
    ldx #36                   ; MPEG1, not mono
    ldy #21                   ; MPEG1, mono
    lda #1
_xg_ver_done
    sta xing_v1
    ; Channel mode is byte 3 bits 7:6; %11 is mono.
    lda sd.sector + 3
    and #$c0
    cmp #$c0
    bne +
    tyx
+
    stx xing_off

    ; Magic: "Xing" (VBR) or "Info" (CBR written by a VBR encoder). Either
    ; carries the same counts.
    lda sd.sector,x
    cmp #'X'
    beq _xg_magic2
    cmp #'I'
    bne _xg_no
_xg_magic2
    lda sd.sector + 3,x
    cmp #'g'
    beq _xg_flags
    cmp #'o'
    bne _xg_no

_xg_flags
    ; Flags are big-endian; only the low byte carries the bits we need.
    lda sd.sector + 7,x
    and #$03                  ; bit 0 frame count, bit 1 byte count
    cmp #$03
    bne _xg_no                ; need both

    jsr _xg_load_counts
    jsr _xg_compute
    bcc _xg_no
    #all8
    jsr set_byte_rate
    sec
    rts

_xg_no
    #all8
    clc
    rts

; Pull the two big-endian 32-bit counts out of the tag and store them
; little-endian. X = tag offset.
_xg_load_counts
    #acc8idx16
    lda sd.sector + 8,x
    sta xing_frames + 3
    lda sd.sector + 9,x
    sta xing_frames + 2
    lda sd.sector + 10,x
    sta xing_frames + 1
    lda sd.sector + 11,x
    sta xing_frames + 0
    lda sd.sector + 12,x
    sta xing_bytes + 3
    lda sd.sector + 13,x
    sta xing_bytes + 2
    lda sd.sector + 14,x
    sta xing_bytes + 1
    lda sd.sector + 15,x
    sta xing_bytes + 0
    rts

; byte_rate from the counts. C=0 if anything is degenerate.
_xg_compute
    #acc8idx16
    ; Sample rate index is byte 2 bits 3:2; the table is ordered
    ; MPEG1 then MPEG2 then MPEG2.5, three entries each.
    lda sd.sector + 2
    lsr
    lsr
    and #$03
    cmp #$03
    bne +
    jmp _xgc_bad              ; reserved sample-rate index; out of branch range
+
    asl                       ; two bytes per table entry
    tay
    lda sd.sector + 1
    and #$18
    cmp #$18
    beq _xgc_v1_sr
    cmp #$10
    beq _xgc_v2_sr
    #all16                    ; %00 = MPEG2.5
    lda sr_v25,y
    bra _xgc_have_sr
_xgc_v2_sr
    #all16
    lda sr_v2,y
    bra _xgc_have_sr
_xgc_v1_sr
    #all16
    lda sr_v1,y
_xgc_have_sr
    sta divisor
    stz divisor + 2

    ; dividend = frames * samples-per-frame.
    ; 576 = (f<<6)*8 + (f<<6);  1152 = (f<<7)*8 + (f<<7). Shifts and one add,
    ; so no general multiply is needed.
    lda xing_frames
    sta dividend
    lda xing_frames + 2
    sta dividend + 2
    #all8
    lda xing_v1
    beq +
    jsr _xg_shl32             ; MPEG1 needs one extra doubling
+
    #all16
    ldx #6
_xgc_pre
    jsr _xg_shl32
    dex
    bne _xgc_pre

    ; scratch = dividend; dividend <<= 3; dividend += scratch
    lda dividend
    sta scratch
    lda dividend + 2
    sta scratch + 2
    ldx #3
_xgc_x8
    jsr _xg_shl32
    dex
    bne _xgc_x8
    clc
    lda dividend
    adc scratch
    sta dividend
    lda dividend + 2
    adc scratch + 2
    sta dividend + 2

    jsr _xg_div32             ; dividend = duration in whole seconds
    lda dividend
    ora dividend + 2
    beq _xgc_bad              ; under a second, or a bogus tag

    ; byte_rate = total bytes / duration
    lda dividend
    sta divisor
    lda dividend + 2
    sta divisor + 2
    lda xing_bytes
    sta dividend
    lda xing_bytes + 2
    sta dividend + 2
    jsr _xg_div32

    lda dividend
    sta byte_rate
    lda dividend + 2
    sta byte_rate + 2
    ora byte_rate
    beq _xgc_bad
    #all8
    sec
    rts

_xgc_bad
    #all8
    clc
    rts

; dividend <<= 1, 32-bit. Entry/exit 16-bit.
_xg_shl32
    #all16
    asl dividend
    rol dividend + 2
    rts

; dividend / divisor -> dividend, remainder discarded. Shift-and-subtract, so
; 32 passes rather than the tens of thousands repeated subtraction would need
; for a byte count. Entry/exit 16-bit.
_xg_div32
    #all16
    stz remain
    stz remain + 2
    ldx #32
_xgd_loop
    asl dividend
    rol dividend + 2
    rol remain
    rol remain + 2
    lda remain + 2
    cmp divisor + 2
    bcc _xgd_next
    bne _xgd_sub
    lda remain
    cmp divisor
    bcc _xgd_next
_xgd_sub
    lda remain
    sec
    sbc divisor
    sta remain
    lda remain + 2
    sbc divisor + 2
    sta remain + 2
    inc dividend              ; bit 0 was just shifted in as 0
_xgd_next
    dex
    bne _xgd_loop
    rts

sr_v1  .word 44100, 48000, 32000
sr_v2  .word 22050, 24000, 16000
sr_v25 .word 11025, 12000, 8000

; Turn byte_rate (4 bytes, bytes per second) into the per-frame quota.
;
; Public: a caller that knows the rate some other way can set byte_rate and
; call this directly. Division is repeated subtraction by 60; byte_rate holds
; the remainder afterwards, which becomes quota_remainder.
; ------------------------------------------------------------
set_byte_rate
    #all8
    stz quota_accum
    #all16
    stz frame_quota
.if VS1053_RATE_SURPLUS_SHIFT > 0
    ; byte_rate += byte_rate >> SHIFT, before the divide, since the division
    ; consumes byte_rate as its remainder.
    lda byte_rate + 0
    sta rate_surplus + 0
    lda byte_rate + 2
    sta rate_surplus + 2
    ldx #VS1053_RATE_SURPLUS_SHIFT
_srate_surplus
    lsr rate_surplus + 2
    ror rate_surplus + 0
    dex
    bne _srate_surplus
    clc
    lda byte_rate + 0
    adc rate_surplus + 0
    sta byte_rate + 0
    lda byte_rate + 2
    adc rate_surplus + 2
    sta byte_rate + 2
.endif
_srate_divide
    lda byte_rate + 2
    bne _srate_subtract
    lda byte_rate + 0
    cmp #SOF_RATE
    bcc _srate_done
_srate_subtract
    lda byte_rate + 0
    sec
    sbc #SOF_RATE
    sta byte_rate + 0
    lda byte_rate + 2
    sbc #0
    sta byte_rate + 2
    inc frame_quota
    bra _srate_divide
_srate_done
    #all8
    lda byte_rate + 0         ; division remainder, always 0..59
    sta quota_remainder
    rts

; ------------------------------------------------------------
; Derive the pacing rate from the current sector in isolation. Streaming uses
; rate_scan_begin/rate_scan_sector so MPEG corroboration may cross sectors.
;
;   RIFF/WAVE   -> the byte rate declared at offset 28
;   MPEG Layer III -> the bitrate field of a validated frame header
;   anything else  -> MP3_BYTES_PER_SECOND, the old fixed default
; ------------------------------------------------------------
detect_rate
    #push_reg
    jsr rate_scan_begin
    jsr rate_scan_sector
    #pull_reg
    rts

; Start a rate scan with the configured MP3 rate as its safe fallback. MPEG
; candidates deliberately survive rate_scan_sector calls: high-bitrate frames
; can be farther apart than the 512-byte FAT buffer.
rate_scan_begin
    #push_reg
    #all8
    stz cand_valid
    stz rate_detected
    lda #1
    sta rate_scan_first
    lda #<MP3_BYTES_PER_SECOND
    sta byte_rate + 0
    lda #>MP3_BYTES_PER_SECOND
    sta byte_rate + 1
    stz byte_rate + 2
    stz byte_rate + 3
    jsr set_byte_rate
    #pull_reg
    rts

; Add the current sd.sector to an in-progress rate scan. RIFF/WAVE is checked
; only in the first sector; MPEG candidates are compared across every sector.
rate_scan_sector
    #push_reg
    #all8
    lda rate_detected
    bne _rss_done
    lda rate_scan_first
    beq _rss_mpeg
    stz rate_scan_first
    jsr detect_wav
    bcs _rss_found
    ; A Xing/Info header carries the whole file's frame and byte counts, which
    ; is the only way to get a VBR file's true average rate. It must be tried
    ; before detect_mpeg: that heuristic takes the first two matching frame
    ; headers, and a VBR file's opening frames are not representative.
    ; diablo.mp3 begins with a run of 8 kbps frames and averages 124.7 kbps,
    ; so the heuristic underfeeds it 16x.
    jsr detect_xing
    bcs _rss_found
_rss_mpeg
    jsr detect_mpeg
    bcc _rss_done
_rss_found
    #all8
    lda #1
    sta rate_detected
_rss_done
    #pull_reg
    rts

; C=1 if sd.sector holds a RIFF/WAVE header, in which case the rate is set.
detect_wav
    #acc8idx16
    lda sd.sector + 0
    cmp #'R'
    bne _wav_no
    lda sd.sector + 1
    cmp #'I'
    bne _wav_no
    lda sd.sector + 2
    cmp #'F'
    bne _wav_no
    lda sd.sector + 3
    cmp #'F'
    bne _wav_no
    lda sd.sector + 8
    cmp #'W'
    bne _wav_no
    lda sd.sector + 9
    cmp #'A'
    bne _wav_no
    lda sd.sector + 10
    cmp #'V'
    bne _wav_no
    lda sd.sector + 11
    cmp #'E'
    bne _wav_no

    lda sd.sector + 28        ; bytes per second, little-endian
    sta byte_rate + 0
    lda sd.sector + 29
    sta byte_rate + 1
    lda sd.sector + 30
    sta byte_rate + 2
    lda sd.sector + 31
    sta byte_rate + 3
    ora byte_rate + 2
    ora byte_rate + 1
    ora byte_rate + 0
    beq _wav_no               ; a zero rate is not usable
    jsr set_byte_rate
    sec
    rts
_wav_no
    clc
    rts

; ------------------------------------------------------------
; Find an MPEG Layer III frame header in sd.sector and take its bitrate.
;
; **One header on its own is not enough.** The 11-bit sync pattern turns up in
; ordinary audio data, and a file can legitimately open with a frame that does
; not represent the stream -- deathhouserescue.mp3 begins with a single 56 kbps
; frame and only then settles into the 32 kbps it really is. Trusting the first
; sync would overfeed that file by 75%.
;
; So a candidate is only accepted once a second valid header appears with the
; same version, layer, bitrate and sample rate. The candidate may have come
; from a previous FAT sector. The padding bit is masked out because it
; legitimately alternates between frames.
;
; C=1 if a rate was found and set.
; ------------------------------------------------------------
MPEG_SCAN_END = 512 - 4

detect_mpeg
    #acc8idx16
    ldx #0
    lda cand_valid
    bne _mp_next
_mp_first
    jsr mpeg_header_at_x
    bcs _mp_candidate
    inx
    cpx #MPEG_SCAN_END
    bne _mp_first
    clc
    rts

_mp_candidate
    lda sd.sector + 1,x
    sta cand_h1
    lda sd.sector + 2,x
    sta cand_h2
    lda #1
    sta cand_valid
    inx                       ; a frame is never shorter than its own header
    inx
    inx
    inx

_mp_next
    cpx #MPEG_SCAN_END
    bcs _mp_give_up
    jsr mpeg_header_at_x
    bcs _mp_compare
    inx
    bra _mp_next

_mp_compare
    lda sd.sector + 1,x
    eor cand_h1
    and #$1e                  ; version and layer
    bne _mp_candidate         ; disagrees, so this one becomes the candidate
    lda sd.sector + 2,x
    eor cand_h2
    and #$fc                  ; bitrate and sample rate; padding masked out
    bne _mp_candidate
    bra _mp_accept

_mp_give_up
    clc
    rts

_mp_accept
    #all8
    lda cand_h2
    lsr
    lsr
    lsr
    lsr                       ; bitrate index, 1..14
    sta bitrate_idx
    stz bitrate_idx + 1
    #acc8idx16
    ldy bitrate_idx
    lda cand_h1
    and #$18
    cmp #$18                  ; 11 = MPEG1, otherwise MPEG2 or MPEG2.5
    beq _mp_v1
    lda mpeg2_l3_rate,y
    bra _mp_have
_mp_v1
    lda mpeg1_l3_rate,y
_mp_have
    beq _mp_give_up           ; free-format or reserved
    sta rate_t
    stz rate_t + 1

    ; bytes per second = kbps * 125, and the tables hold kbps/8, so this is
    ; t * 1000 -- done as (t<<10) - (t<<4) - (t<<3) to avoid a multiply.
    #all16
    lda rate_t
    asl
    asl
    asl
    sta rate_t8               ; t * 8
    asl
    sta rate_t16              ; t * 16
    asl
    asl
    asl
    asl
    asl
    asl                       ; t * 1024
    sec
    sbc rate_t16
    sec
    sbc rate_t8
    sta byte_rate
    stz byte_rate + 2
    #all8
    jsr set_byte_rate
    sec
    rts

; C=1 if sd.sector,x looks like a Layer III frame header.
; Entry: 8-bit A, 16-bit X. X preserved.
mpeg_header_at_x
    lda sd.sector,x
    cmp #$ff
    bne _hdr_no
    lda sd.sector + 1,x
    and #$e0
    cmp #$e0                  ; remaining sync bits
    bne _hdr_no
    lda sd.sector + 1,x
    and #$18
    cmp #$08                  ; version 01 is reserved
    beq _hdr_no
    lda sd.sector + 1,x
    and #$06
    cmp #$02                  ; layer 01 = Layer III; nothing else is supported
    bne _hdr_no
    lda sd.sector + 2,x
    and #$f0
    beq _hdr_no               ; bitrate index 0 = free format
    cmp #$f0
    beq _hdr_no               ; 15 = bad
    lda sd.sector + 2,x
    and #$0c
    cmp #$0c                  ; sample-rate index 3 is reserved
    beq _hdr_no
    sec
    rts
_hdr_no
    clc
    rts

; Layer III bitrates as kbps/8, so a byte holds them: 320 kbps -> 40. Index 0
; is free format and 15 is invalid; both are stored as 0 and rejected above.
; Verified against the fixtures: MPEG1 index 9 = 128, index 11 = 192;
; MPEG2 index 4 = 32, measured from real frame spacing in deathhouserescue.mp3.
mpeg1_l3_rate
    .byte 0, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 0
mpeg2_l3_rate
    .byte 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 18, 20, 0

; Begin streaming an open FAT file through the single 512-byte SD sector
; buffer.  The caller must have completed fat.stream_open.  Four sectors are
; queued immediately to establish the FIFO cushion, and the next sector is
; staged.  After this bounded setup, call play_streamed from the application
; loop to service playback cooperatively.
;
; Diagnostic builds may accumulate a 16-bit sum and 8-bit XOR in
; fat.cksum/fat.ckxor as bytes enter the FPGA FIFO. Production playback leaves
; that work out so uncompressed WAV can sustain its much higher byte rate.
stream_start
    #push_reg
    #all8
    stz status
    stz stream_state
    stz stream_offset
    stz stream_offset + 1
    stz fat.cksum
    stz fat.cksum + 1
    stz fat.ckxor
    #all16
    lda #$ffff
    sta fifo_min
    stz fifo_max
    #all8
    lda #FIFO_WARMUP_FRAMES
    sta fifo_warmup
    stz prefill_extra
    lda #STREAM_PREFILL_SECTORS
    sta prefill_left
    jsr rate_scan_begin
    lda irq.sof_counter
    sta stream_frame

_stream_start_next
    jsr fat.stream_next
    bcs _stream_start_got
    jmp _stream_start_end
_stream_start_got
    ; Corroborate MPEG headers throughout the prefill. At 192 kbps adjacent
    ; frames are about 627 bytes apart and cannot both fit in one FAT sector.
    jsr rate_scan_sector
    #acc8idx16
    jsr play_streamed._stream_wait_room
    bcc _stream_start_fifo_error
_stream_start_queue
    #acc8idx16
    ldy #0

_stream_prefill
    jsr play_streamed._stream_put
    cpy fat.chunk
    bne _stream_prefill
    #all8
    dec prefill_left
    beq +
    jmp _stream_start_next
+
    ; Base prefill done. Top up until the FIFO actually holds something.
    lda prefill_extra
    cmp #STREAM_PREFILL_EXTRA
    bcs _stream_prefill_full
    jsr play_streamed._stream_fifo_low
    bcc _stream_prefill_full
    inc prefill_extra
    lda #1
    sta prefill_left
    jmp _stream_start_next
_stream_prefill_full

    ; Keep the next sector staged while waiting for its first playback frame.
    jsr fat.stream_next
    bcs +
    jmp _stream_start_end
+
    #all8
    lda #STREAM_PLAYING
    sta stream_state
    #pull_reg
    sec
    rts

_stream_start_fifo_error
    #all8
    lda #STREAM_ERROR
    sta stream_state
    #pull_reg
    clc
    rts

_stream_start_end
    #all8
    lda fat.status
    beq +
    jmp play_streamed._stream_error
+
    jsr play_streamed._stream_begin_tail
    #pull_reg
    sec
    rts

; Service the elapsed 60-Hz byte quotas and return. Catch-up is capped at four
; frames so a delayed caller cannot overfill the 4 KB FIFO. stream_frame is
; this driver's private timing byte, so calling this more than once during the
; same video frame is harmless. It never reads or clears irq.semaphore.
;
; stream_state reports STREAM_PLAYING, STREAM_TAIL, STREAM_DONE, or
; STREAM_ERROR.  C=0 only reports an existing/new stream error; otherwise C=1.
play_streamed
    #push_reg
    #all8
    lda stream_state
    cmp #STREAM_ERROR
    bne +
    jmp _stream_service_error
+
    cmp #STREAM_PLAYING
    beq _stream_service_playing
    cmp #STREAM_TAIL
    bne +
    jmp _stream_service_tail
+
    #pull_reg                    ; idle or already complete
    sec
    rts

_stream_service_playing
    jsr _vs_sample_fifo         ; before feeding: catches the low-water mark
    lda irq.sof_counter
    sta stream_now
    sec
    sbc stream_frame
    beq _stream_service_ok
    cmp #STREAM_MAX_CATCHUP_FRAMES + 1
    bcc +
    lda #STREAM_MAX_CATCHUP_FRAMES
+
    sta stream_frames_due
    lda stream_now
    sta stream_frame

_stream_due_frame
    #acc8idx16
    ldy stream_offset
    jsr _stream_next_frame_quota
    cpx #0
    beq _stream_frame_done
    jsr _stream_wait_room
    bcc _stream_fifo_error

_stream_frame
    jsr _stream_put
    dex
    beq _stream_frame_done
    cpy fat.chunk
    bne _stream_frame

    ; A quota can cross a sector boundary.  Refill only after Y reaches chunk,
    ; then continue sending the unused part of the same frame quota.
    jsr fat.stream_next
    bcs +
    jmp _stream_service_end
+
    jsr _stream_wait_room
    bcc _stream_fifo_error
    #acc8idx16
    ldy #0
    bra _stream_frame

_stream_frame_done
    cpy fat.chunk
    bne _stream_save_offset
    ; The frame ended exactly at a sector boundary.  Stage its successor now
    ; so the SD read is covered by the 2 KB already queued in the FPGA FIFO.
    jsr fat.stream_next
    bcs +
    jmp _stream_service_end
+
    #acc8idx16
    ldy #0

_stream_save_offset
    sty stream_offset
    #all8
    dec stream_frames_due
    bne _stream_due_frame
_stream_service_ok
    jsr _vs_sample_fifo         ; after feeding: catches the high-water mark
    #all8
    #pull_reg
    sec
    rts

_stream_service_end
    #all8
    lda fat.status
    bne _stream_error
    jsr _stream_begin_tail
    #pull_reg
    sec
    rts

_stream_service_tail
    lda irq.sof_counter
    cmp stream_frame
    beq _stream_service_ok
    sta stream_frame
    dec tail_left
    bne _stream_service_ok
    lda #STREAM_DONE
    sta stream_state
    bra _stream_service_ok

_stream_service_error
    #pull_reg
    clc
    rts

_stream_error
    lda #5
    sta status
_stream_fifo_error
    lda #STREAM_ERROR
    sta stream_state
    #pull_reg
    clc
    rts

; Record min/max FIFO occupancy. Instrumentation only -- nothing here gates the
; feed, so playback behaves exactly as it did without it.
;
; vs1053b_fifo_probe showed the count pinned at 0000 while pushing filler bytes, but
; filler is not a real MPEG stream: the codec swallows it as fast as it can and
; DREQ never throttles. This answers the question that actually matters -- does
; occupancy ever back up under real audio? If it stays 0000/0000 here too, the
; FIFO is a pipe and occupancy can never pace playback.
;
; #push_reg/#pull_reg restores the caller's widths, so the assembler's view and
; the CPU's stay in agreement across the jsr.
; Low byte first: the FPGA latches the high byte on that read.
_vs_sample_fifo
    #push_reg
    #all8
    lda FIFO_COUNT_LO
    sta fifo_count
    lda FIFO_COUNT_HI
    and #$0f
    sta fifo_count + 1

    ; Ignore the first second for the minimum. At stream_start the codec is
    ; empty and pulls its own internal buffer full, which empties the FIFO
    ; briefly -- and since fifo_min is a running minimum, that single early
    ; zero pins it for the whole file and hides what steady state looks like.
    ; The maximum is tracked from the first sample, so the prefill still shows.
    lda fifo_warmup
    beq _vsf_track_min
    dec fifo_warmup
    bra _vsf_max_only
_vsf_track_min
    #all16
    lda fifo_count
    cmp fifo_min
    bcs +
    sta fifo_min
+
_vsf_max_only
    #all16
    lda fifo_count
    cmp fifo_max
    bcc +
    sta fifo_max
+
    #pull_reg
    rts

; C=1 while FIFO occupancy is still below STREAM_PREFILL_HI, i.e. another
; sector's worth can be queued without passing the measured 2,048 depth.
; Low byte first: the FPGA latches the high byte on that read.
_stream_fifo_low
    #all8
    lda FIFO_COUNT_LO
    lda FIFO_COUNT_HI
    and #$0f
    cmp #STREAM_PREFILL_HI      ; C=1 if at or above target
    bcc +
    clc                         ; at target: stop topping up
    rts
+
    sec
    rts

; Queue one byte from the current sector and include that exact byte in the
; stream checksum. A and Y remain 8/16-bit respectively; X is untouched.
_stream_put
    lda sd.sector,y
    sta FIFO_DATA
.if VS1053_STREAM_CHECKSUM
    sta fat.ckbyte
    clc
    lda fat.cksum
    adc fat.ckbyte
    sta fat.cksum
    lda fat.cksum + 1
    adc #0
    sta fat.cksum + 1
    lda fat.ckbyte
    eor fat.ckxor
    sta fat.ckxor
.endif
    iny
    rts

; Wait until the FIFO is below FIFO_HALF_HI. Streaming calls this at the start
; of every frame quota and before each 512-byte sector.
;
; **The old claim here -- "ample room in the 4 KB FIFO" -- was wrong.** The FIFO
; is 2,048 bytes and $08 is full, not half. Passing this check at 2,047 and then
; writing 512 unchecked bytes would drop 511 of them. It has never bitten
; because correct pacing holds occupancy near zero, but there is no margin here,
; and a caller that feeds faster than the codec drains will lose data.
;
; X carries the caller's remaining frame quota, so preserve it while using a
; private 16-bit timeout counter.
_stream_wait_room
    phx
    #acc8idx16
    ldx #0
_swr_poll
    lda FIFO_COUNT_LO
    lda FIFO_COUNT_HI
    and #$0f
    cmp #FIFO_HALF_HI
    bcc _swr_ready
    dex
    bne _swr_poll
    #all8
    lda #3
    sta status
    #acc8idx16
    plx
    clc
    rts
_swr_ready
    plx
    sec
    rts

; Reset streamed pacing to the configured fallback. Kept as a local entry for
; callers that only want the old fixed-rate behaviour.
_stream_choose_quota
    jmp rate_scan_begin

_stream_next_frame_quota
    lda quota_accum
    clc
    adc quota_remainder
    cmp #SOF_RATE
    bcc _stream_base_quota
    sbc #SOF_RATE
    sta quota_accum
    ldx frame_quota
    inx
    rts
_stream_base_quota
    sta quota_accum
    ldx frame_quota
    rts

; The final byte was accepted by the FPGA but can still be buffered.  Enter a
; cooperative half-second tail instead of holding the CPU in a wait loop.
_stream_begin_tail
    lda #TAIL_FRAMES
    sta tail_left
    lda irq.sof_counter
    sta stream_frame
    lda #STREAM_TAIL
    sta stream_state
    rts

; Wait until the FPGA FIFO has consumed every queued byte.  Reset the timeout
; whenever the count changes, so low-bitrate streams are allowed to drain at
; their natural rate while a genuinely stuck decoder still returns an error.
drain
    #push_reg
    #all8
    stz status
    lda #$ff
    sta last_count + 0
    sta last_count + 1
    #acc8idx16
    ldx #0
_drain_wait
    lda FIFO_COUNT_LO
    sta fifo_count + 0
    lda FIFO_COUNT_HI
    and #$0f
    sta fifo_count + 1
    lda fifo_count + 0
    ora fifo_count + 1
    beq _drain_done

    #all16
    lda fifo_count
    cmp last_count
    beq _drain_same
    sta last_count
    ldx #0
    #acc8idx16
    bra _drain_wait

_drain_same
    #acc8idx16
    dex
    bne _drain_wait
    #all8
    lda #4
    sta status
    #pull_reg
    clc
    rts

_drain_done
    #all8
    #pull_reg
    sec
    rts

; Print " vs=NN" so a hardware timeout is visible on the machine.
report
    #push_reg
    #all8
    ldx #0
_report_char
    lda _report_label,x
    beq _report_status
    jsr terminal.write
    inx
    bra _report_char
_report_status
    lda status
    jsr fat.hexout
    ldx #0
_report_fifo_label
    lda _report_fifo,x
    beq _report_fifo_vals
    jsr terminal.write
    inx
    bra _report_fifo_label
_report_fifo_vals
    lda fifo_min + 1
    jsr fat.hexout
    lda fifo_min
    jsr fat.hexout
    lda #'/'
    jsr terminal.write
    lda fifo_max + 1
    jsr fat.hexout
    lda fifo_max
    jsr fat.hexout
    jsr terminal.newline
    #pull_reg
    rts

_report_fifo
    .text "  FIFO ", 0

_report_label
    .text " vs=", 0

.endsection

.section dpage
stream_ptr  .fill 3, 0        ; long-indirect playback pointer
.endsection

.section variables
source_addr .fill 3, 0        ; caller input: RAM playback source address
length      .fill 4, 0        ; caller input: encoded file size
remaining   .fill 4, 0        ; private working byte count
status      .byte 0
fifo_warmup .byte 0           ; service calls to skip before tracking the minimum
fifo_min    .word 0           ; lowest occupancy seen while streaming
fifo_max    .word 0           ; highest occupancy seen while streaming
fifo_count  .word 0           ; drain: current 12-bit FIFO occupancy
last_count  .word 0           ; drain: detect a decoder that stopped consuming
frame_quota    .word 0        ; floor(bytes per second / 60)
byte_rate      .fill 4, 0     ; input rate; holds remainder after division
byte_rate_override .fill 4, 0 ; play_paced: caller-set rate, 0 = detect
quota_remainder .byte 0       ; extra bytes to distribute across 60 frames
quota_accum     .byte 0       ; fractional pacing accumulator
prefill_left    .byte 0       ; streaming sectors still to queue immediately
prefill_extra   .byte 0       ; extra sectors queued while building the cushion
paced_frame     .byte 0       ; private SOF cursor for blocking RAM playback
stream_frame    .byte 0       ; private SOF cursor for cooperative streaming
stream_offset   .word 0       ; next unsent byte in the staged FAT chunk
tail_left       .byte 0       ; cooperative final-buffer frame countdown
stream_state    .byte STREAM_IDLE ; public cooperative-stream state
sci_value       .word 0        ; input to sci_write
cand_h1         .byte 0        ; candidate MPEG header bytes 1 and 2
cand_h2         .byte 0
cand_valid      .byte 0        ; candidate may come from an earlier sector
rate_detected   .byte 0        ; a corroborated MPEG or WAV rate was found
rate_scan_first .byte 0        ; only the first sector can contain a WAV header
xing_off        .word 0        ; offset of the Xing/Info tag within the frame
xing_v1         .byte 0        ; 1 = MPEG1 (1152 samples/frame), 0 = MPEG2/2.5
xing_frames     .dword 0       ; total MPEG frames, from the tag
xing_bytes      .dword 0       ; total stream bytes, from the tag
rate_surplus    .dword 0       ; scratch for the surplus experiment
dividend        .dword 0       ; _xg_div32 input, quotient on exit
divisor         .dword 0
remain          .dword 0
scratch         .dword 0
bitrate_idx     .word 0        ; table index; a word so ldy can read it
rate_t          .word 0        ; table value, kbps/8
rate_t8         .word 0
rate_t16        .word 0
flush_left      .word 0        ; countdown inside flush_silence
stream_now      .byte 0        ; sampled SOF counter for catch-up accounting
stream_frames_due .byte 0      ; elapsed quotas left in this service call
.endsection

.endnamespace
