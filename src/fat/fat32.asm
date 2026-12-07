; ------------------------------------------------------------------
; Read-only FAT32, on top of sd's SPI transport.
;
; Supports MBR-partitioned and unpartitioned volumes, root-directory FAT-chain
; traversal, VFAT long-name lookup, whole-file loading, and sequential file
; streaming. There is no path walking, subdirectory API, or write support.
;
; sd.init must have brought the card up first.
; ------------------------------------------------------------------

; stream_fast's contiguity walk reuses the FAT sector already in sd.sector
; when the next cluster's entry is in the same one (128 entries a sector).
; 1 normally; build with -D FAT_WALK_CACHE=0 to time the walk without it.
.weak
FAT_WALK_CACHE = 1
.endweak

fat .namespace

; Long filenames. Not optional on this card: its short 8.3 names have bit 5
; set in scattered bytes, proven by the LFN checksums failing to reconcile
; unless those bits are cleared. The long-name entries are intact, which is
; why the kernel's DIR lists files we could not find.
LFN_SLOT    = 64            ; bytes per assembled name, power of two
LFN_CHARS   = 13            ; characters carried by one $0F entry
LFN_MAX_ORD = (LFN_SLOT - 1) / LFN_CHARS

; Compact directory records produced by dir_load.
DIR_RECORD_SIZE = 64
DIR_NAME_MAX    = 52
DIR_NAME_LEN    = 53
DIR_ATTR        = 54
DIR_RESERVED    = 55
DIR_SIZE        = 56
DIR_CLUSTER     = 60




.section code

; ------------------------------------------------------------------
; Read the 512-byte sector at `lba` into sd.sector.
; lba is 4 bytes little-endian; CMD17 wants the address MSB first.
; C=1 on success.
; ------------------------------------------------------------------
read_sector
    #push_reg
    #all8
    lda lba + 3
    sta sd.arg + 0
    lda lba + 2
    sta sd.arg + 1
    lda lba + 1
    sta sd.arg + 2
    lda lba + 0
    sta sd.arg + 3
    lda #$FF
    sta sd.crc            ; ignored in SPI mode, end bit must be 1
    lda #17
    jsr sd.command
    bcc _fail
    cmp #0
    bne _fail

    jsr sd.read_block         ; token, 512 bytes, CRC -- the fast loop
    bcc _fail
    #pull_reg                 ; restores the entry flags, so set carry after
    sec
    rts
_fail
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Find the first FAT32 partition in the MBR now in sd.sector.
; Four 16-byte entries at $1BE: +4 is the type, +8 the start LBA.
; C=1 and part_lba set if found.
; ------------------------------------------------------------------
mbr_scan
    #push_reg
    #all8
    ldx #0
_entry
    lda sd.sector + $1be + 4,x
    cmp #$0b                  ; FAT32, CHS
    beq _found
    cmp #$0c                  ; FAT32, LBA
    beq _found
    txa
    clc
    adc #16
    tax
    cpx #64
    bne _entry
    #pull_reg
    clc
    rts
_found
    lda sd.sector + $1be + 8,x
    sta part_lba + 0
    lda sd.sector + $1be + 9,x
    sta part_lba + 1
    lda sd.sector + $1be + 10,x
    sta part_lba + 2
    lda sd.sector + $1be + 11,x
    sta part_lba + 3
    #pull_reg
    sec
    rts

; ------------------------------------------------------------------
; Read the MBR and the BPB, and work out where the data area starts.
; status: 0 = mounted, otherwise the step that failed.
; ------------------------------------------------------------------
mount
    #push_reg
    #all8
    stz status

    ; ---- LBA 0 ----
    stz lba + 0
    stz lba + 1
    stz lba + 2
    stz lba + 3
    jsr read_sector
    bcs +
    lda #1
    sta status
    jmp _done
+
    ; A card with no partition table holds the BPB at LBA 0 itself.
    jsr mbr_scan
    bcs +
    stz part_lba + 0
    stz part_lba + 1
    stz part_lba + 2
    stz part_lba + 3
+
    ; ---- the volume's first sector ----
    lda part_lba + 0
    sta lba + 0
    lda part_lba + 1
    sta lba + 1
    lda part_lba + 2
    sta lba + 2
    lda part_lba + 3
    sta lba + 3
    jsr read_sector
    bcs +
    lda #2
    sta status
    jmp _done
+
    lda sd.sector + $1fe
    cmp #$55
    bne _bad_bpb
    lda sd.sector + $1ff
    cmp #$aa
    beq +
_bad_bpb
    lda #3
    sta status
    jmp _done
+
    lda sd.sector + $0d
    sta sec_per_clus
    lda sd.sector + $2c
    sta root_clus + 0
    lda sd.sector + $2d
    sta root_clus + 1
    lda sd.sector + $2e
    sta root_clus + 2
    lda sd.sector + $2f
    sta root_clus + 3

    ; The current directory starts at the root. Everything that walks a
    ; directory now opens cwd_clus, so this is what makes the whole driver
    ; default to root-relative behaviour exactly as it did before.
    lda root_clus + 0
    sta cwd_clus + 0
    lda root_clus + 1
    sta cwd_clus + 1
    lda root_clus + 2
    sta cwd_clus + 2
    lda root_clus + 3
    sta cwd_clus + 3

    ; data_start = part_lba + reserved sectors
    #all16
    lda part_lba
    clc
    adc sd.sector + $0e
    sta data_start
    lda part_lba + 2
    adc #0
    sta data_start + 2
    ; the FAT itself begins here, before the copies are counted in
    lda data_start
    sta fat_start
    lda data_start + 2
    sta fat_start + 2
    #all8

    ; ... + number of FATs * sectors per FAT
    lda sd.sector + $10
    sta fat_count
_add_fat
    #all16
    lda data_start
    clc
    adc sd.sector + $24
    sta data_start
    lda data_start + 2
    adc sd.sector + $26
    sta data_start + 2
    #all8
    dec fat_count
    bne _add_fat
_done
    #pull_reg
    rts

; ------------------------------------------------------------------
; lba = data_start + (clus - 2) * sec_per_clus
; sec_per_clus is always a power of two, so this shifts rather than
; multiplies.
; ------------------------------------------------------------------
clus_to_lba
    #push_reg
    #all16
    lda clus
    sec
    sbc #2
    sta lba
    lda clus + 2
    sbc #0
    sta lba + 2
    #all8
    lda sec_per_clus
_shift
    lsr a
    beq _add_base
    pha
    #all16
    asl lba
    rol lba + 2
    #all8
    pla
    bra _shift
_add_base
    #all16
    lda lba
    clc
    adc data_start
    sta lba
    lda lba + 2
    adc data_start + 2
    sta lba + 2
    #all8
    #pull_reg
    rts


; ------------------------------------------------------------------
; Follow the FAT chain one link from `clus`.
; FAT32 entry N is four bytes at fat_start + (N >> 7), offset (N & 127) * 4.
; C=1 and clus updated. C=0/status=0 at end of chain; C=0/status=6 on
; a FAT-sector read or invalid/reserved chain entry.
;
; CLOBBERS sd.sector -- it has to read the FAT through the same buffer.
; ------------------------------------------------------------------
next_clus
    #push_reg
    #all16
    lda clus + 2
    sta tmp + 2
    lda clus
    sta tmp
    ldx #7                    ; N >> 7 gives the sector within the FAT
_shift
    lsr tmp + 2
    ror tmp
    dex
    bne _shift
    lda tmp
    clc
    adc fat_start
    sta lba
    lda tmp + 2
    adc fat_start + 2
    sta lba + 2

    ; Inside stream_fast's walk only (fc_on), sd.sector may still hold this
    ; very FAT sector from the previous call: nothing else runs between the
    ; walk's next_clus calls. Everywhere else a data read always intervenes,
    ; so fc_on is 0 and every call reads, exactly as before.
    #all8
    lda fc_on
    beq _nc_read
    #all16
    lda lba
    cmp fc_lba
    bne _nc_read
    lda lba + 2
    cmp fc_lba + 2
    beq _nc_have
_nc_read
    #all8
    jsr read_sector
    bcs +
    lda #6
    sta status
    jmp _bad
+
    #all16
    lda lba
    sta fc_lba
    lda lba + 2
    sta fc_lba + 2
    inc fc_reads               ; diagnostics: FAT sectors actually read
    #all8
    lda fc_walk                ; valid for the next call only inside a walk
    sta fc_on
_nc_have

    #all16
    lda clus
    and #$007f                ; (N & 127) * 4 is the offset in that sector
    asl a
    asl a
    tax
    #acc8idx16
    lda sd.sector + 0,x
    sta clus + 0
    lda sd.sector + 1,x
    sta clus + 1
    lda sd.sector + 2,x
    sta clus + 2
    lda sd.sector + 3,x
    and #$0f                  ; top four bits are reserved
    sta clus + 3

    ; $0FFFFFF8-$0FFFFFFF is a clean end of chain. Reserved/bad entries
    ; $0FFFFFF0-$0FFFFFF7 and cluster numbers below 2 are errors.
    #all8
    lda clus + 3
    cmp #$0f
    bne _check_min
    lda clus + 2
    cmp #$ff
    bne _check_min
    lda clus + 1
    cmp #$ff
    bne _check_min
    lda clus + 0
    cmp #$f8
    bcs _end
    cmp #$f0
    bcs _bad
_check_min
    lda clus + 3
    ora clus + 2
    ora clus + 1
    bne _good
    lda clus + 0
    cmp #2
    bcc _bad
_good
    #pull_reg
    sec
    rts
_bad
    lda #6
    sta status
_end
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Directory iteration. One sector at a time, because there is only one
; buffer. Typical use:
;
;   jsr fat.dir               ; start at the root and read its first sector
;   bcc _finished
; _loop
;   ...walk the 16 entries now in sd.sector...
;   jsr fat.more              ; read the next sector
;   bcc _finished
;   bra _loop
;
; Each successful call leaves all 512 raw bytes in sd.sector.  The caller must
; finish using them before calling more because following the FAT chain uses
; the same buffer.  dir_more is non-zero while another sector may remain.
; dir_next remains as a compatibility alias for more.
; ------------------------------------------------------------------
dir
    #push_reg
    #all8
    lda status
    bne _dir_unavailable       ; never mounted
    jsr dir_open_cwd
    jsr dir_next
    bcc _dir_unavailable
    #pull_reg
    sec
    rts
_dir_unavailable
    stz dir_more
    #pull_reg
    clc
    rts

dir_open
    #push_reg
    #all8
    lda clus + 0
    sta dir_clus + 0
    lda clus + 1
    sta dir_clus + 1
    lda clus + 2
    sta dir_clus + 2
    lda clus + 3
    sta dir_clus + 3
    stz dir_sec
    lda #1
    sta dir_more
    #pull_reg
    rts

dir_open_root
    #push_reg
    #all8
    lda root_clus + 0
    sta clus + 0
    lda root_clus + 1
    sta clus + 1
    lda root_clus + 2
    sta clus + 2
    lda root_clus + 3
    sta clus + 3
    jsr dir_open
    #pull_reg
    rts

; ------------------------------------------------------------------
; Reset the walk to the current directory. This is what dir, dir_load, load and
; stream_open all use, so changing cwd_clus redirects every one of them.
;
; cwd_clus is deliberately separate from clus: clus is scratch that next_clus
; and the _found paths overwrite, and dir_load reopens the directory a second
; time for its write pass, so the starting cluster has to survive in a variable
; nothing else touches.
; ------------------------------------------------------------------
dir_open_cwd
    #push_reg
    #all8
    lda cwd_clus + 0
    sta clus + 0
    lda cwd_clus + 1
    sta clus + 1
    lda cwd_clus + 2
    sta clus + 2
    lda cwd_clus + 3
    sta clus + 3
    jsr dir_open
    #pull_reg
    rts

; ------------------------------------------------------------------
; Change the current directory to the cluster in chdir_clus.
;
; A ".." entry whose parent is the root carries **cluster 0** on FAT32, not the
; root's actual cluster number. clus_to_lba would underflow on that, so zero is
; translated to root_clus here -- which is exactly what makes ".." work at the
; top level.
;
; Entry: chdir_clus holds a 4-byte little-endian cluster, straight out of a
; directory record's $3C field. Preserves A/X/Y.
; ------------------------------------------------------------------
chdir
    #push_reg
    #all8
    lda chdir_clus + 0
    ora chdir_clus + 1
    ora chdir_clus + 2
    ora chdir_clus + 3
    bne _chdir_use

    lda root_clus + 0           ; ".." pointing at the root
    sta cwd_clus + 0
    lda root_clus + 1
    sta cwd_clus + 1
    lda root_clus + 2
    sta cwd_clus + 2
    lda root_clus + 3
    sta cwd_clus + 3
    #pull_reg
    rts

_chdir_use
    lda chdir_clus + 0
    sta cwd_clus + 0
    lda chdir_clus + 1
    sta cwd_clus + 1
    lda chdir_clus + 2
    sta cwd_clus + 2
    lda chdir_clus + 3
    sta cwd_clus + 3
    #pull_reg
    rts

; ------------------------------------------------------------------
; Clear a recoverable error.
;
; Every entry point gates on status == 0, and mount is otherwise the only thing
; that ever clears it. That means one "file not found" (status 5) disables dir,
; dir_load, load and stream_open permanently -- which a file browser hits the
; first time a user picks something that has been deleted. Call this after
; handling a failure to put the driver back in service.
; ------------------------------------------------------------------
status_clear
    #push_reg
    #all8
    stz status
    #pull_reg
    rts

; Optional early stop. dir_next also recognizes a $00 entry automatically.
dir_end
    #push_reg
    #all8
    stz dir_more
    #pull_reg
    rts

; Read the next directory sector into sd.sector. C=1 if one was read.
; C=0/status=0 means clean completion; C=0/status=6 means read/chain error.
more
dir_next
    #push_reg
    #all8
    lda dir_more
    bne +
    jmp _none
+
    lda dir_sec
    cmp sec_per_clus
    bcc _read                 ; still inside the current cluster

    ; Next cluster. Safe to clobber the buffer here: the caller has
    ; finished with the previous sector and we have not read a new one.
    lda dir_clus + 0
    sta clus + 0
    lda dir_clus + 1
    sta clus + 1
    lda dir_clus + 2
    sta clus + 2
    lda dir_clus + 3
    sta clus + 3
    jsr next_clus
    bcs +
    jmp _none
+
    lda clus + 0
    sta dir_clus + 0
    lda clus + 1
    sta dir_clus + 1
    lda clus + 2
    sta dir_clus + 2
    lda clus + 3
    sta dir_clus + 3
    stz dir_sec

_read
    lda dir_clus + 0
    sta clus + 0
    lda dir_clus + 1
    sta clus + 1
    lda dir_clus + 2
    sta clus + 2
    lda dir_clus + 3
    sta clus + 3
    jsr clus_to_lba
    ; lba += dir_sec
    lda dir_sec
    sta tmp
    stz tmp + 1
    #all16
    lda lba
    clc
    adc tmp
    sta lba
    lda lba + 2
    adc #0
    sta lba + 2
    #all8
    inc dir_sec
    jsr read_sector
    bcs +
    lda #6
    sta status
    jmp _none
+

    ; A zero first byte terminates the logical directory. Return this sector
    ; so the caller can consume entries before it, but do not read another.
    #acc8idx16
    ldx #0
_dir_end_scan
    lda sd.sector,x
    beq _dir_last
    #all16
    txa
    clc
    adc #32
    tax
    cpx #512
    #acc8idx16
    bne _dir_end_scan
    #all8
    #pull_reg
    sec
    rts
_dir_last
    #all8
    stz dir_more
    #pull_reg
    sec
    rts
_none
    stz dir_more
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Load the root directory into compact, fixed-size records.
;
; Inputs are shared with load:
;   load_addr  24-bit destination
;   load_max   32-bit destination capacity
;
; Outputs:
;   loaded     total bytes required/loaded (dir_count * DIR_RECORD_SIZE)
;   remain     bytes not written; zero on success
;   dir_count  number of 64-byte records
;   C=1/status=0 success
;   C=0/status=6 read/chain error
;   C=0/status=7 insufficient capacity or more than 65535 records
;
; Capacity is checked in a complete first pass, so status 7 never changes the
; destination. A read error in the second pass may leave complete partial
; records; loaded retains the required total and remain says what is unwritten.
; ------------------------------------------------------------------
dir_load
    #push_reg
    #all8
    lda status
    beq +
    jmp _fail
+
    stz loaded + 0
    stz loaded + 1
    stz loaded + 2
    stz loaded + 3
    stz remain + 0
    stz remain + 1
    stz remain + 2
    stz remain + 3
    stz dir_count + 0
    stz dir_count + 1
    jsr dir_open_cwd

_count_sector
    jsr dir_next
    bcc _count_end
    #acc8idx16
    ldx #0
_count_entry
    lda sd.sector,x
    beq _count_ready
    cmp #$e5
    beq _count_advance
    lda sd.sector + $0b,x
    and #$0f
    cmp #$0f
    beq _count_advance
    lda sd.sector + $0b,x
    and #$08
    bne _count_advance

    #all16
    inc dir_count
    lda dir_count
    beq _count_overflow
    lda loaded
    clc
    adc #DIR_RECORD_SIZE
    sta loaded
    lda loaded + 2
    adc #0
    sta loaded + 2
    #acc8idx16

_count_advance
    #all16
    txa
    clc
    adc #32
    tax
    cpx #512
    #acc8idx16
    bne _count_entry
    #all8
    bra _count_sector

_count_overflow
    #all8
    lda #7
    sta status
    jmp _fail

_count_end
    #all8
    lda status
    beq _count_ready
    jmp _fail

_count_ready
    #all8
    lda loaded + 0
    sta remain + 0
    lda loaded + 1
    sta remain + 1
    lda loaded + 2
    sta remain + 2
    lda loaded + 3
    sta remain + 3

    #all16
    lda loaded + 2
    cmp load_max + 2
    bcc _capacity_ok
    bne _too_small
    lda loaded
    cmp load_max
    bcc _capacity_ok
    beq _capacity_ok
_too_small
    #all8
    lda #7
    sta status
    jmp _fail

_capacity_ok
    #all8
    lda load_addr + 0
    sta dptr + 0
    lda load_addr + 1
    sta dptr + 1
    lda load_addr + 2
    sta dptr + 2
    jsr clear_lfn
    jsr dir_open_cwd

_write_sector
    jsr dir_next
    bcc _write_end
    #acc8idx16
    ldx #0
_write_entry
    lda sd.sector,x
    beq _write_done
    cmp #$e5
    beq _write_discard
    lda sd.sector + $0b,x
    and #$0f
    cmp #$0f
    beq _write_lfn
    lda sd.sector + $0b,x
    and #$08
    bne _write_discard

    ; Guard against the directory changing between the count and write passes.
    #all16
    lda remain + 2
    bne +
    lda remain
    cmp #DIR_RECORD_SIZE
    bcc _write_changed
+
    #acc8idx16
    jsr dir_record_write

_write_discard
    jsr clear_lfn
    bra _write_advance

_write_lfn
    jsr store_lfn

_write_advance
    #all16
    txa
    clc
    adc #32
    tax
    cpx #512
    #acc8idx16
    bne _write_entry
    #all8
    bra _write_sector

_write_changed
    #all8
    lda #6
    sta status
    jmp _fail

_write_end
    #all8
    lda status
    bne _fail
_write_done
    #all8
    lda remain + 0
    ora remain + 1
    ora remain + 2
    ora remain + 3
    beq _success
    lda #6
    sta status
    bra _fail

_success
    #pull_reg
    sec
    rts
_fail
    #pull_reg
    clc
    rts

; Write the visible entry at sd.sector,x to the compact record at [dptr].
; Enter with A 8-bit and X/Y 16-bit. X is preserved by push_reg/pull_reg.
dir_record_write
    #push_reg
    #acc8idx16
    stx lsrc

    ; Clearing the record supplies filename padding, its terminator, and the
    ; reserved byte before the live fields are written below.
    ldy #0
    lda #0
_clear
    sta [dptr],y
    iny
    cpy #DIR_RECORD_SIZE
    bne _clear

    lda lfn
    beq _short
    ldy #0
_long
    cpy #DIR_NAME_MAX
    beq _name_done
    lda lfn,y
    beq _name_done
    sta [dptr],y
    iny
    bra _long

_short
    ldx lsrc
    ldy #0
_base
    lda sd.sector,x
    cpy #0
    bne +
    cmp #$05                  ; FAT escape for a real leading $E5
    bne +
    lda #$e5
+
    cmp #' '
    beq _base_done
    sta [dptr],y
    inx
    iny
    cpy #8
    bne _base
_base_done
    ldx lsrc
    lda sd.sector + 8,x
    cmp #' '
    beq _name_done
    lda #'.'
    sta [dptr],y
    iny

    lda sd.sector + 8,x
    cmp #' '
    beq _name_done
    sta [dptr],y
    iny
    lda sd.sector + 9,x
    cmp #' '
    beq _name_done
    sta [dptr],y
    iny
    lda sd.sector + 10,x
    cmp #' '
    beq _name_done
    sta [dptr],y
    iny

_name_done
    tya
    ldy #DIR_NAME_LEN
    sta [dptr],y

    ldx lsrc
    ldy #DIR_ATTR
    lda sd.sector + $0b,x
    sta [dptr],y

    ldy #DIR_SIZE
    lda sd.sector + $1c,x
    sta [dptr],y
    iny
    lda sd.sector + $1d,x
    sta [dptr],y
    iny
    lda sd.sector + $1e,x
    sta [dptr],y
    iny
    lda sd.sector + $1f,x
    sta [dptr],y

    ldy #DIR_CLUSTER
    lda sd.sector + $1a,x
    sta [dptr],y
    iny
    lda sd.sector + $1b,x
    sta [dptr],y
    iny
    lda sd.sector + $14,x
    sta [dptr],y
    iny
    lda sd.sector + $15,x
    sta [dptr],y

    #all16
    lda remain
    sec
    sbc #DIR_RECORD_SIZE
    sta remain
    lda remain + 2
    sbc #0
    sta remain + 2

    lda dptr
    clc
    adc #DIR_RECORD_SIZE
    sta dptr
    bcc +
    #all8
    inc dptr + 2
    #all16
+
    #acc8idx16
    #pull_reg
    rts

; ------------------------------------------------------------------
; Open a root-directory file for sequential, sector-at-a-time reading.
;
; Input:  fname -> NUL-terminated name in bank 0.
; Output: loaded = complete file size, remain = bytes not yet returned.
;         C=1 opened; C=0 and status=5 if the file was not found.
;
; Call stream_next until it returns C=0.  Each successful call leaves up to
; 512 bytes in sd.sector and their exact count in chunk.  The caller must use
; those bytes before calling stream_next again because FAT-chain reads share
; the same buffer.
; ------------------------------------------------------------------
stream_open
    jsr stream_stop            ; a running CMD18 would swallow the dir reads
    #push_reg
    #all8
    lda status
    beq +
    jmp _so_fail               ; never mounted
+
    jsr make83
    jsr dir_open_cwd

_so_search
    jsr dir_next
    bcs _so_have_sector
    lda status
    beq _so_missing
    jmp _so_fail
_so_have_sector
    #acc8idx16
    ldx #0
_so_entry
    lda sd.sector,x
    beq _so_missing_x          ; $00 = end of directory
    cmp #$e5
    beq _so_dead               ; deleted
    lda sd.sector + $0b,x
    and #$0f
    cmp #$0f
    beq _so_lfnpiece
    lda sd.sector + $0b,x
    and #$18
    bne _so_dead               ; volume label or directory

    lda lfn
    beq _so_try83
    jsr lfn_matches
    bcs _so_found
    bra _so_dead
_so_try83
    jsr name_matches
    bcs _so_found
_so_dead
    jsr clear_lfn
    bra _so_next
_so_lfnpiece
    jsr store_lfn
_so_next
    #all16
    txa
    clc
    adc #32
    tax
    cpx #512
    #acc8idx16
    bne _so_entry
    #all8
    bra _so_search

_so_missing_x
    #all8
_so_missing
    lda #5
    sta status
    bra _so_fail

_so_found
    ; Keep X 16-bit until every field has been copied. A directory entry may
    ; start at $0100-$01e0; #all8 here would truncate X and read the matching
    ; offset from the first half of the sector instead.
    #acc8idx16
    lda sd.sector + $1a,x      ; first cluster, low word
    sta clus + 0
    lda sd.sector + $1b,x
    sta clus + 1
    lda sd.sector + $14,x      ; first cluster, high word
    sta clus + 2
    lda sd.sector + $15,x
    sta clus + 3
    lda sd.sector + $1c,x      ; size in bytes, little-endian
    sta remain + 0
    sta loaded + 0
    lda sd.sector + $1d,x
    sta remain + 1
    sta loaded + 1
    lda sd.sector + $1e,x
    sta remain + 2
    sta loaded + 2
    lda sd.sector + $1f,x
    sta remain + 3
    sta loaded + 3

    jsr clus_to_lba
    lda sec_per_clus
    sta sec_left
    stz chunk
    stz chunk + 1
    #pull_reg
    sec
    rts

_so_fail
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Open a stream straight from a cluster and a size, with no directory scan.
;
; A caller that has listed a directory already holds both numbers -- the $3C and
; $38 fields of the compact record -- so going back through stream_open by name
; means walking the directory a second time, and it means the name has to
; survive LFN matching, which silently truncates anything past 52 characters.
;
; Entry: open_clus  4-byte LE first cluster
;        open_size  4-byte LE byte count
;        status must be 0.
; Exit:  C=1, loaded = open_size, remain = open_size, ready for stream_next.
;        C=0 if the volume is not mounted.
; ------------------------------------------------------------------
stream_open_clus
    jsr stream_stop            ; end any fast stream before reusing the state
    #push_reg
    #all8
    lda status
    bne _soc_fail

    lda open_clus + 0
    sta clus + 0
    lda open_clus + 1
    sta clus + 1
    lda open_clus + 2
    sta clus + 2
    lda open_clus + 3
    sta clus + 3

    lda open_size + 0
    sta remain + 0
    sta loaded + 0
    lda open_size + 1
    sta remain + 1
    sta loaded + 1
    lda open_size + 2
    sta remain + 2
    sta loaded + 2
    lda open_size + 3
    sta remain + 3
    sta loaded + 3

    jsr clus_to_lba
    lda sec_per_clus
    sta sec_left
    stz chunk
    stz chunk + 1
    #pull_reg
    sec
    rts

_soc_fail
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Whole-file load straight from a cluster and a size. The load counterpart of
; stream_open_clus, with the same destination contract as load:
;
; Entry: open_clus, open_size, load_addr (3 bytes), load_max (4 bytes).
; Exit:  C=1 and loaded = open_size, remain = 0.
;        C=0 with status 7 if it does not fit -- nothing is written.
;        C=0 with status 6 on a read or chain error.
;
; Built on the stream path rather than on load's copy loop: stream_next already
; does the remain bookkeeping that copy_sector also does, so the two cannot be
; combined without double-counting. The byte loop below is copy_sector's
; without that bookkeeping.
; ------------------------------------------------------------------
load_clus
    #push_reg
    #all8
    lda status
    bne _lc_fail

    ; Capacity first, so a refusal writes nothing.
    #all16
    lda open_size + 2
    cmp load_max + 2
    bcc _lc_size_ok
    bne _lc_too_big
    lda open_size
    cmp load_max
    bcc _lc_size_ok
    beq _lc_size_ok
_lc_too_big
    #all8
    lda #7
    sta status
    bra _lc_fail
_lc_size_ok
    #all8

    jsr stream_open_clus
    bcc _lc_fail

    lda load_addr + 0
    sta dptr + 0
    lda load_addr + 1
    sta dptr + 1
    lda load_addr + 2
    sta dptr + 2

_lc_next
    jsr stream_next
    bcs _lc_copy
    lda status                ; C=0: status 0 is a clean EOF
    bne _lc_fail
    #pull_reg
    sec
    rts

_lc_copy
    #acc8idx16
    ldy #0
_lc_byte
    cpy chunk
    beq _lc_advance
    lda sd.sector,y
    sta [dptr],y
    iny
    bra _lc_byte

_lc_advance
    #all16                    ; dptr += chunk, carrying into the bank byte
    lda dptr
    clc
    adc chunk
    sta dptr
    bcc +
    #all8
    inc dptr + 2
    #all16
+
    #all8
    bra _lc_next

_lc_fail
    #pull_reg
    clc
    rts

; Return the next piece of an open stream in sd.sector.
; C=1: chunk contains 1..512 valid bytes.
; C=0, status=0: clean EOF.  C=0, status=6: read error or short FAT chain.
INTO_WINDOW = 6               ; as 1, through the MMU window (MMU_WINDOW = 1)
INTO_ROWS   = 7               ; 320x132 rows through the window (sd.read_block_rows)

stream_next
    #push_reg
    #all8
    lda remain + 0
    ora remain + 1
    ora remain + 2
    ora remain + 3
    bne _sn_more
    stz chunk
    stz chunk + 1
    #pull_reg
    clc
    rts

_sn_more
    stz sn_fail
    lda fast
    beq _sn_slow
    lda into                  ; the next block of the running CMD18, to
    beq _sn_f0                ; wherever `into` says
.if MMU_WINDOW
    cmp #INTO_WINDOW
    beq _sn_window
    cmp #INTO_ROWS
    beq _sn_rows
.endif
    jsr sd.read_block_to
    bra _sn_fchk
.if MMU_WINDOW
_sn_window
    jsr sd.read_block_win
    bra _sn_fchk
_sn_rows
    jsr sd.read_block_rows
    bra _sn_fchk
.endif
_sn_f0
    jsr sd.read_block
_sn_fchk
    bcs _sn_count
    jmp _sn_fast_error
_sn_slow
    lda sec_left
    bne _sn_read

    ; next_clus reads through sd.sector, which is safe now: the caller has
    ; already consumed the previous chunk.
    jsr next_clus
    bcs +
    jmp _sn_error
+   jsr clus_to_lba
    lda sec_per_clus
    sta sec_left

_sn_read
    jsr read_sector
    bcc _sn_error
    jsr copy_into             ; honour `into` on the slow path too

_sn_count
    ; chunk = min(512, remain), then account for the bytes being returned.
    lda remain + 2
    ora remain + 3
    bne _sn_full
    #all16
    lda remain
    cmp #512
    bcc _sn_have
_sn_full
    #all16
    lda #512
_sn_have
    sta chunk
    lda remain
    sec
    sbc chunk
    sta remain
    lda remain + 2
    sbc #0
    sta remain + 2

    ; Advance within this cluster, but defer following the FAT chain until
    ; the next call so sd.sector remains intact for the consumer.
    inc lba
    bne +
    inc lba + 2
+
    #all8
    dec sec_left              ; meaningless in fast mode, and harmless

    ; A fast stream that has just delivered its last bytes stops the
    ; transfer, so the card is free for anything else afterwards.
    lda fast
    beq +
    lda remain + 0
    ora remain + 1
    ora remain + 2
    ora remain + 3
    bne +
    lda #2                    ; sn_fail 2: data all delivered, CMD12 failed
    sta sn_fail
    jsr sd.multi_stop
    stz fast
    bcc _sn_error              ; do not turn a failed CMD12 into success
    stz sn_fail
+
    #pull_reg
    sec
    rts

_sn_fast_error
    #all8
    lda #1                    ; sn_fail 1: a CMD18 block read failed
    sta sn_fail
    jsr sd.multi_stop         ; best effort: leave the card idle
    stz fast
_sn_error
    #all8
    lda #6
    sta status
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Switch the open stream to ONE multi-block read (CMD18), if the rest of the
; file is contiguous on the card.
;
; Call after stream_open / stream_open_clus, anywhere before the end of the
; file. It walks the FAT chain from the stream's current cluster, one
; FAT-sector read per cluster (through sd.sector -- consume it first), and
; puts the stream position back exactly as it found it.
;
; C=1   fast mode is on: stream_next now takes each block from the running
;       transfer -- no command, no response wait and no per-command card
;       delay per sector, and no FAT lookups. The card stays selected until
;       the last byte is read or stream_stop is called; NOTHING else may use
;       the card until then (no read_sector, load, dir, another open).
; C=0, status 0   the rest of the file is fragmented, or nothing is left.
;       The stream is untouched and stream_next carries on as before.
; C=0, status 6   a FAT read or the CMD18 failed.
;
; The idea and the warning both come from the Commander X16's "SPI direct"
; videos (src/apps/video, X16 Media Studio): sector-aligned files read
; straight off the card, which only works if the file is in one piece.
; ------------------------------------------------------------------
stream_fast
    #push_reg
    #all8
    lda status
    beq +
    jmp _sf_no
+
    ; need = ceil(remain / 512) sectors
    #all16
    lda remain
    clc
    adc #511
    sta need
    lda remain + 2
    adc #0
    sta need + 2
    ldx #9
-   lsr need + 2
    ror need
    dex
    bne -
    lda need
    ora need + 2
    bne +
    jmp _sf_no                ; nothing left to read
+
    ; Save the stream position: next_clus moves clus and lba.
    lda clus
    sta sv_clus
    lda clus + 2
    sta sv_clus + 2
    lda lba
    sta sv_lba
    lda lba + 2
    sta sv_lba + 2

    ; Turn the FAT-sector reuse on for the walk. _sf_restore, which every
    ; exit from here runs, turns it off again.
    #all8
    lda #FAT_WALK_CACHE
    sta fc_walk
    stz fc_on
    #all16

    ; have = sectors reachable without leaving the contiguous run so far:
    ; what is left of the current cluster.
    lda sec_left
    and #$00ff
    sta have
    stz have + 2
_sf_walk
    #all16
    lda have + 2               ; have >= need: the whole rest is in one piece
    cmp need + 2
    bcc _sf_more
    bne _sf_yes
    lda have
    cmp need
    bcs _sf_yes
_sf_more
    lda clus                   ; the next cluster must be clus + 1
    clc
    adc #1
    sta expect
    lda clus + 2
    adc #0
    sta expect + 2
    #all8
    jsr next_clus
    bcc _sf_chain_end
    #all16
    lda clus
    cmp expect
    bne _sf_frag
    lda clus + 2
    cmp expect + 2
    bne _sf_frag
    lda sec_per_clus
    and #$00ff
    clc
    adc have
    sta have
    lda have + 2
    adc #0
    sta have + 2
    bra _sf_walk

_sf_chain_end
    jsr _sf_restore            ; status 0: the chain ended early, so it is
    bra _sf_no                 ; not a clean run; status 6: a read failed
_sf_frag
    jsr _sf_restore
_sf_no
    #pull_reg
    clc
    rts

_sf_yes
    jsr _sf_restore
    #all8
    lda lba + 3                ; CMD18 at the stream's next sector
    sta sd.arg + 0
    lda lba + 2
    sta sd.arg + 1
    lda lba + 1
    sta sd.arg + 2
    lda lba + 0
    sta sd.arg + 3
    jsr sd.multi_start
    bcs +
    lda #6
    sta status
    bra _sf_no
+
    lda #1
    sta fast
    sta seekable               ; in one piece: stream_seek may jump in it
    ; seek_base = the file's first sector on the card = lba (the stream's
    ; next sector) - the sectors already read, (loaded - remain) / 512.
    ; Every chunk before the last is a whole 512 bytes, so this is exact.
    #all16
    lda loaded
    sec
    sbc remain
    sta tmp
    lda loaded + 2
    sbc remain + 2
    sta tmp + 2
    ldx #9
-   lsr tmp + 2
    ror tmp
    dex
    bne -
    lda lba
    sec
    sbc tmp
    sta seek_base
    lda lba + 2
    sbc tmp + 2
    sta seek_base + 2
    #all8
    #pull_reg
    sec
    rts

_sf_restore
    #all8
    stz fc_walk                ; the walk is over: sd.sector is anyone's again
    stz fc_on
    #all16
    lda sv_clus
    sta clus
    lda sv_clus + 2
    sta clus + 2
    lda sv_lba
    sta lba
    lda sv_lba + 2
    sta lba + 2
    #all8
    rts

; ------------------------------------------------------------------
; The slow path's half of `into`: copy the sector just read in sd.sector to
; [sd.dest] the way the fast path would have stored it, and advance sd.dest
; the same way. Nothing to do for into = 0.
; ------------------------------------------------------------------
copy_into
    #push_reg
    #all8
    lda into
    beq _ci_done
.if MMU_WINDOW
    cmp #INTO_ROWS
    bne +
    jsr sd.rows_copy
    bra _ci_done
+
.endif
    #acc8idx16
    ldy #0
-   lda sd.sector,y
    sta [sd.dest],y
    iny
    cpy #512
    bne -
    #all16
    lda sd.dest
    clc
    adc #512
    sta sd.dest
    #all8
    lda sd.dest + 2
    adc #0                    ; retain the low-word addition's carry
    sta sd.dest + 2
_ci_done
    #pull_reg
    rts

; ------------------------------------------------------------------
; End a fast stream early (stop the CMD18 and free the card). Harmless when
; no fast stream is running. The stream itself cannot continue afterwards:
; open it again.
; ------------------------------------------------------------------
stream_stop
    #push_reg
    #all8
    stz seekable               ; stream_seek needs stream_fast again
    lda fast
    beq +
    jsr sd.multi_stop
    stz fast
+
    #pull_reg
    rts

; ------------------------------------------------------------------
; Jump within a stream that stream_fast accepted (the file is in one piece,
; so the file's sector k is the card's seek_base + k).
;
; Entry: seek_sec  the file's sector to read next, 4 bytes LE (sector k
;                  holds the file's bytes k * 512 ..)
; Exit:  C=1: the next stream_next returns sector seek_sec, and the stream
;        runs on from there to the end of the file exactly as before. It
;        works whether or not the running read had already reached the end.
;        C=0: seek_why says why, and nothing about the stream has changed
;        unless the card failed:
;          1 no stream to seek in: stream_fast never accepted this file,
;            stream_stop or another open has ended it since, or fat.status
;            is not 0 (a read failed)
;          2 seek_sec is at or past the end of the file
;          3 the CMD12 ending the running read failed  } status 6; the stream
;          4 the new CMD18 failed                      } is dead: open again
;
; Costs two commands: CMD12 (if a read is running) and CMD18. Nothing walks
; the FAT and nothing reads through the skipped sectors.
; ------------------------------------------------------------------
stream_seek
    #push_reg
    #all8
    stz seek_why
    lda status                 ; a failed read (status 6) ended the stream
    bne +
    lda seekable
    bne _ss_ok
+   lda #1
    jmp _ss_fail
_ss_ok
    ; tmp = seek_sec * 512. A sector past 2^23 is past any FAT32 file.
    #all16
    lda seek_sec + 2
    cmp #$0080
    bcc +
    jmp _ss_end
+   lda seek_sec
    asl a                      ; bytes 1-2 of seek_sec << 9; C = bit 15
    sta tmp + 1
    #all8                      ; sep leaves C alone
    lda seek_sec + 2
    rol a                      ; byte 3
    sta tmp + 3
    stz tmp
    ; ss_left = the bytes from there to the end: must be more than 0
    #all16
    lda loaded
    sec
    sbc tmp
    sta ss_left
    lda loaded + 2
    sbc tmp + 2
    sta ss_left + 2
    bcc _ss_end                ; past the end
    ora ss_left
    beq _ss_end                ; exactly at the end

    #all8
    lda fast                   ; end the running read, if it has not ended
    beq +
    stz fast
    jsr sd.multi_stop
    bcs +
    lda #3
    bra _ss_card
+
    #all16                     ; lba = seek_base + seek_sec
    lda seek_base
    clc
    adc seek_sec
    sta lba
    lda seek_base + 2
    adc seek_sec + 2
    sta lba + 2
    #all8
    lda lba + 3                ; CMD18 there, address MSB first
    sta sd.arg + 0
    lda lba + 2
    sta sd.arg + 1
    lda lba + 1
    sta sd.arg + 2
    lda lba + 0
    sta sd.arg + 3
    jsr sd.multi_start
    bcs +
    lda #4
    bra _ss_card
+
    #all16
    lda ss_left
    sta remain
    lda ss_left + 2
    sta remain + 2
    #all8
    lda #1
    sta fast
    stz sn_fail
    #pull_reg
    sec
    rts

_ss_end
    #all8
    lda #2
    bra _ss_fail
_ss_card
    sta seek_why
    stz seekable
    lda #6
    sta status
    #pull_reg
    clc
    rts
_ss_fail
    sta seek_why
    #pull_reg
    clc
    rts

; ------------------------------------------------------------------
; Load a file from the root directory.
;
;   fat.fname      16-bit address of a NUL-terminated name in bank 0,
;                  e.g. "TEST.BIN". Case insensitive; VFAT long name or 8.3.
;   fat.load_addr  3 bytes, where to put it. May be anywhere, including
;                  extended SRAM.
;
; C=1  loaded. fat.loaded holds the byte count (4 bytes).
; C=0  failed, and fat.status says why: 5 not found, 6 read error.
;
; The entry's first cluster and size are copied out the moment it is
; found, because walking the chain reuses sd.sector.
; ------------------------------------------------------------------
load
    #push_reg
    #all8
    lda status
    beq +
    jmp _fail                 ; never mounted
+
    jsr make83
    jsr dir_open_cwd

_search
    jsr dir_next
    bcs _have_sector
    lda status
    beq _missing
    jmp _fail
_have_sector
    #acc8idx16
    ldx #0
_entry
    lda sd.sector,x
    beq _missing_x            ; $00 = end of directory
    cmp #$e5
    beq _dead                 ; deleted
    lda sd.sector + $0b,x
    and #$0f                  ; this card sets bit 5, so test the low nibble
    cmp #$0f
    beq _lfnpiece
    lda sd.sector + $0b,x
    and #$18
    bne _dead                 ; volume label or directory

    ; Prefer the long name. The 8.3 names on this card are unreliable, so
    ; only fall back to them when no long name preceded the entry.
    lda lfn
    beq _try83
    jsr lfn_matches
    bcs _found
    bra _dead
_try83
    jsr name_matches
    bcs _found
_dead
    jsr clear_lfn
    bra _next
_lfnpiece
    jsr store_lfn
_next
    #all16
    txa
    clc
    adc #32
    tax
    cpx #512
    #acc8idx16
    bne _entry
    #all8
    bra _search

_missing_x
    #all8
_missing
    lda #5
    sta status
    jmp _fail

; --- found it: take what we need before touching the buffer again ---
_found
    ; Keep X 16-bit while using it as the offset into the 512-byte sector.
    ; Switching the index to 8-bit here aliases entries $0100-$01e0 onto
    ; entries $0000-$00e0 and yields the wrong cluster and file size.
    #acc8idx16
    lda sd.sector + $1a,x     ; first cluster, low word
    sta clus + 0
    lda sd.sector + $1b,x
    sta clus + 1
    lda sd.sector + $14,x     ; first cluster, high word
    sta clus + 2
    lda sd.sector + $15,x
    sta clus + 3
    lda sd.sector + $1c,x     ; size in bytes, little-endian
    sta remain + 0
    sta loaded + 0
    lda sd.sector + $1d,x
    sta remain + 1
    sta loaded + 1
    lda sd.sector + $1e,x
    sta remain + 2
    sta loaded + 2
    lda sd.sector + $1f,x
    sta remain + 3
    sta loaded + 3

    ; Refuse anything bigger than the caller said it had room for. Without
    ; this a large file walks straight through whatever follows the target.
    #all16
    lda remain + 2
    cmp load_max + 2
    bcc _size_ok
    bne _too_big
    lda remain
    cmp load_max
    bcc _size_ok
    beq _size_ok
_too_big
    #all8
    lda #7
    sta status
    jmp _fail
_size_ok
    #all8

    lda load_addr + 0         ; working copy of the destination
    sta dptr + 0
    lda load_addr + 1
    sta dptr + 1
    lda load_addr + 2
    sta dptr + 2

_cluster
    jsr clus_to_lba           ; lba = first sector of this cluster
    lda sec_per_clus
    sta sec_left
_one_sector
    jsr read_sector
    bcc _readerr

    jsr copy_sector
    lda remain + 0            ; all of it transferred?
    ora remain + 1
    ora remain + 2
    ora remain + 3
    beq _done

    #all16                    ; next sector within this cluster
    inc lba
    bne +
    inc lba + 2
+
    #all8
    dec sec_left
    bne _one_sector

    jsr next_clus             ; clobbers sd.sector, but we are between
    bcs _cluster              ; sectors so nothing is pending
    bra _readerr              ; chain ended before the directory size

_readerr
    lda #6
    sta status
_fail
    #pull_reg
    clc
    rts
_done
    #pull_reg
    sec
    rts

; ------------------------------------------------------------------
; Copy min(512, remain) bytes from sd.sector to (dptr), then advance
; dptr and reduce remain by that many.
; ------------------------------------------------------------------
copy_sector
    #push_reg
    #all8
    lda remain + 2            ; more than 64K left? then a whole sector
    ora remain + 3
    bne _full
    #all16
    lda remain
    cmp #512
    bcc _part                 ; less than a sector left
    #all8
_full
    #all16
    lda #512
    bra _have
_part
    #all16
    lda remain
_have
    sta chunk                 ; 16-bit byte count for this sector

    ; remain -= chunk
    lda remain
    sec
    sbc chunk
    sta remain
    lda remain + 2
    sbc #0
    sta remain + 2
    #acc8idx16

    ldy #0
_cp
    cpy chunk
    beq _cp_done
    lda sd.sector,y
    sta [dptr],y
    iny
    bra _cp
_cp_done

    #all16                    ; dptr += chunk, carrying into the bank byte
    lda dptr
    clc
    adc chunk
    sta dptr
    bcc +
    #all8
    inc dptr + 2
    #all16
+
    #all8
    #pull_reg
    rts

; ------------------------------------------------------------------
; Build the 11-byte padded directory form of (fname) in fname83.
; "test.bin" -> "TEST    BIN"
; ------------------------------------------------------------------
make83
    #push_reg
    #acc8idx16
    ldy #0
    lda #' '
_pad
    sta fname83,y
    iny
    cpy #11
    bne _pad

    ldx fname
    ldy #0
_base
    lda @w 0,x
    beq _out
    cmp #'.'
    beq _dot
    jsr upper
    sta fname83,y
    inx
    iny
    cpy #8
    bne _base
_skip                         ; name longer than 8: run on to the dot
    lda @w 0,x
    beq _out
    cmp #'.'
    beq _dot
    inx
    bra _skip
_dot
    inx                       ; step over the '.'
    ldy #8
_ext
    lda @w 0,x
    beq _out
    jsr upper
    sta fname83,y
    inx
    iny
    cpy #11
    bne _ext
_out
    #pull_reg
    rts

upper
    cmp #'a'
    bcc +
    cmp #'z' + 1
    bcs +
    and #$df
+
    rts

; ------------------------------------------------------------------
; C=1 if the 11 name bytes at sd.sector,x equal fname83.
; X is preserved.
; ------------------------------------------------------------------
name_matches
    #push_reg
    #acc8idx16
    phx
    ldy #0
_nm
    lda sd.sector,x
    cmp fname83,y
    bne _no
    inx
    iny
    cpy #11
    bne _nm
    plx
    #pull_reg
    sec
    rts
_no
    plx
    #pull_reg
    clc
    rts
; ------------------------------------------------------------------
; Fold one long-filename entry into `lfn`.
;
; VFAT stores the name across the entries preceding the short one, in
; REVERSE order, 13 UTF-16 characters each at the scattered offsets in
; lfn_off. The entry with bit 6 of the sequence byte set is the last piece
; of the name and the first on disk, so that is where the buffer resets.
; X = entry offset. A 8-bit, X/Y 16-bit.
; ------------------------------------------------------------------
store_lfn
    #push_reg
    #acc8idx16
    stx lsrc
    lda sd.sector,x
    and #$40
    beq +
    jsr clear_lfn             ; first piece on disk: start a new name
+
    lda sd.sector,x
    and #$1f                  ; ordinal, 1 based
    beq _out
    cmp #LFN_MAX_ORD + 1
    bcs _out                  ; longer than a slot holds; drop it
    dec a

    #all16                    ; lfndst = lfn + ordinal * 13, as 8n + 4n + n
    and #$00ff
    sta m0
    asl a
    asl a
    sta m1
    asl a
    clc
    adc m1
    clc
    adc m0
    clc
    adc #lfn
    sta lfndst
    #acc8idx16

    ldy #0
_char
    phy
    lda lfn_off,y
    #all16
    and #$00ff
    clc
    adc lsrc
    tay
    lda sd.sector,y           ; the UTF-16 unit
    #acc8idx16
    cmp #$ff
    beq _tail                 ; $FFFF padding
    cmp #0
    beq _tail                 ; NUL: end of the name
    jsr lfnput
    ply
    iny
    cpy #LFN_CHARS
    bne _char
_out
    #pull_reg
    rts
_tail
    ply
    #pull_reg
    rts

; Byte offsets of the 13 characters inside a long-filename entry.
lfn_off
    .byte 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30

lfnput
    sta (lfndst)
    #all16
    inc lfndst
    #acc8idx16
    rts

clear_lfn
    #push_reg
    #acc8idx16
    ldy #0
    lda #0
_cl
    sta lfn,y
    iny
    cpy #LFN_SLOT
    bne _cl
    #pull_reg
    rts

; ------------------------------------------------------------------
; C=1 if the assembled long name equals the caller's fname, ignoring case.
; ------------------------------------------------------------------
lfn_matches
    #push_reg
    #acc8idx16
    ldx fname
    ldy #0
_lm
    lda lfn,y
    jsr upper
    sta mtmp
    lda @w 0,x
    jsr upper
    cmp mtmp
    bne _no
    lda mtmp
    beq _yes                  ; both ended together
    inx
    iny
    cpy #LFN_SLOT
    bne _lm
_no
    #pull_reg
    clc
    rts
_yes
    #pull_reg
    sec
    rts

; ------------------------------------------------------------------
; Read one directory sector twice -- once through the flat map, once
; through the MMU window -- and leave both for comparison.
;   $4000  read via $F01D00/$F01D01   (flat map)
;   $4200  read via $DD00/$DD01       (MMU window)
; ------------------------------------------------------------------
AB_FLAT = $5000               ; virgin addresses, so stale data cannot fool us
AB_MARK = $5FFF
; ------------------------------------------------------------------
; Checksum the loaded file: a 16-bit sum and an 8-bit XOR over all `loaded`
; bytes starting at load_addr. Results are left in cksum and ckxor; call
; report_checksum explicitly when diagnostic terminal output is wanted.
;
; Computed on the machine, so the debug port is not in the path.
; Compare against the same two numbers taken on a PC.
; ------------------------------------------------------------------
verify
    #push_reg
    #all8
    lda load_addr + 0
    sta dptr + 0
    lda load_addr + 1
    sta dptr + 1
    lda load_addr + 2
    sta dptr + 2
    lda loaded + 0
    sta remain + 0
    lda loaded + 1
    sta remain + 1
    lda loaded + 2
    sta remain + 2
    lda loaded + 3
    sta remain + 3
    stz cksum
    stz cksum + 1
    stz ckxor

    #acc8idx16
    ldy #0
_vl
    lda remain + 0
    ora remain + 1
    ora remain + 2
    ora remain + 3
    beq _vdone
    lda [dptr],y
    sta ckbyte
    clc
    lda cksum
    adc ckbyte
    sta cksum
    lda cksum + 1
    adc #0
    sta cksum + 1
    lda ckbyte
    eor ckxor
    sta ckxor
    iny
    bne +
    inc dptr + 2              ; continue at the next 64-KB bank
+
    #all16
    lda remain
    bne +
    dec remain + 2
+
    dec remain
    #acc8idx16
    bra _vl
_vdone
    #all8
    #pull_reg
    rts

; Print the checksum already held in cksum/ckxor.  Streaming playback updates
; these fields as bytes enter the VS1053 FIFO, so it can use the same report.
report_checksum
    #push_reg
    #all8
    ldx #0
_vmsg
    lda _vlbl,x
    beq _vout
    jsr terminal.write
    inx
    bra _vmsg
_vout
    lda cksum + 1
    jsr hexout
    lda cksum
    jsr hexout
    lda #'/'
    jsr terminal.write
    lda ckxor
    jsr hexout
    jsr terminal.newline
    #pull_reg
    rts

_vlbl
    .text " ck=", 0

; ------------------------------------------------------------------
; " fat=NN" -- 00 mounted, else the step that failed:
;   01 could not read LBA 0
;   02 could not read the volume's first sector
;   03 that sector had no $55AA signature
;   04 could not read the root directory
; ------------------------------------------------------------------
report
    #push_reg
    #all8
    ldx #0
_msg
    lda _label,x
    beq _value
    jsr terminal.write
    inx
    bra _msg
_value
    lda status
    jsr hexout
    #pull_reg
    rts

_label
    .text " fat=", 0

; ------------------------------------------------------------------
; " ld=NN n=NNNNNN" -- load/stream/directory status, then loaded byte count.
;   00 ready    05 not found   06 read error   07 larger than load_max
; ------------------------------------------------------------------
report_load
    #push_reg
    #all8
    ldx #0
_lmsg
    lda _llabel,x
    beq _lval
    jsr terminal.write
    inx
    bra _lmsg
_lval
    lda status
    jsr hexout
    ldx #0
_nmsg
    lda _nlabel,x
    beq _nval
    jsr terminal.write
    inx
    bra _nmsg
_nval
    lda loaded + 2
    jsr hexout
    lda loaded + 1
    jsr hexout
    lda loaded + 0
    jsr hexout
    #pull_reg
    rts

_llabel
    .text " ld=", 0
_nlabel
    .text " n=", 0
hexout
    pha
    lsr a
    lsr a
    lsr a
    lsr a
    jsr hexnyb
    pla
    jsr hexnyb
    rts

hexnyb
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

.endsection

.section dpage
lsrc         .word 0          ; store_lfn: entry base
lfndst       .word 0          ; store_lfn: output pointer
m0           .word 0          ; store_lfn: the *13
m1           .word 0
; copy_sector writes through [dptr],y, so it has to be direct page.
dptr         .fill 3, 0
.endsection

.section variables
fat_base
lfn          .fill LFN_SLOT, 0 ; assembled long name, survives across sectors
mtmp         .byte 0          ; lfn_matches scratch
lba          .fill 4, 0       ; little-endian, the sector to read
part_lba     .fill 4, 0       ; first sector of the FAT32 partition
data_start   .fill 4, 0       ; first sector of the cluster data area
clus         .fill 4, 0       ; cluster being converted
root_clus    .fill 4, 0       ; root directory's first cluster
cwd_clus     .fill 4, 0       ; directory every walk opens; mount seeds it
chdir_clus   .fill 4, 0       ; input to chdir, 4-byte LE cluster
open_clus    .fill 4, 0       ; input to stream_open_clus / load_clus
open_size    .fill 4, 0       ; input to stream_open_clus / load_clus
sec_per_clus .byte 0
fat_count    .byte 0
status       .byte 0          ; 0 = mounted, else the step that failed
sn_fail      .byte 0          ; stream_next: 1 CMD18 block failed, 2 end-of-file CMD12 failed
fat_start    .fill 4, 0       ; first sector of the FAT itself
tmp          .fill 4, 0       ; scratch for the chain arithmetic
dir_clus     .fill 4, 0       ; cluster the directory walk is in
dir_sec      .byte 0          ; sector within that cluster
dir_more     .byte 0          ; non-zero while more may remain
dir_count    .word 0          ; number of compact records from dir_load
fname        .word 0          ; -> NUL-terminated name the caller wants
fname83      .fill 11, 0      ; padded directory form of it
load_addr    .fill 3, 0       ; where the caller wants the file
load_max     .fill 4, 0       ; biggest file the caller has room for
remain       .fill 4, 0       ; bytes still to transfer
loaded       .fill 4, 0       ; file size, what a successful load moved
chunk        .word 0          ; bytes copied from the current sector
sec_left     .byte 0          ; sectors remaining in the current cluster
fast         .byte 0          ; 1 while a stream runs as one CMD18 (stream_fast)
seekable     .byte 0          ; 1 once stream_fast accepted the stream: stream_seek works
seek_base    .fill 4, 0       ; stream_seek: the card sector of the file's sector 0
seek_sec     .fill 4, 0       ; input to stream_seek: the file's sector to read next
seek_why     .byte 0          ; stream_seek's failure: see stream_seek
ss_left      .fill 4, 0       ; stream_seek: bytes from seek_sec to the end
into         .byte 0          ; where stream_next puts a sector: 0 sd.sector,
                              ; 1 [sd.dest] contiguous, 2 [sd.dest] every
                              ; other byte (both advance sd.dest; see
                              ; sd.read_block_to), 6 as 1 through the MMU
                              ; window (sd_window.asm)
need         .fill 4, 0       ; stream_fast: sectors the rest of the file needs
have         .fill 4, 0       ; stream_fast: sectors contiguous so far
expect       .fill 4, 0       ; stream_fast: the cluster that must come next
sv_clus      .fill 4, 0       ; stream_fast: the position it puts back
sv_lba       .fill 4, 0
fc_walk      .byte 0          ; next_clus: 1 while stream_fast walks the chain
fc_on        .byte 0          ; next_clus: sd.sector holds the FAT sector fc_lba
fc_lba       .fill 4, 0
fc_reads     .word 0          ; FAT sectors next_clus has read (diagnostic)
cksum        .word 0          ; verify/stream: 16-bit sum
ckxor        .byte 0          ; verify/stream: 8-bit XOR
ckbyte       .byte 0          ; verify/stream: scratch
.endsection

.endnamespace
