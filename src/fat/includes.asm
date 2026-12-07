; ------------------------------------------------------------------
; Read-only SD + FAT32.
;
;   sdcard.asm   SPI transport and card bring-up. Namespace `sd`.
;   fat32.asm    MBR, BPB and directory decoding, including VFAT long
;                filenames. Namespace `fat`.
;
; Complete protocol, setup, and call reference:
;   docs/sd-fat32-developer.md
;
; Startup, once each:
;   jsr sd.init           bring the card up.
;                         sd.result  1 = sector read OK, $FF = failed
;                         sd.stage   how far it got, 1-8
;   jsr fat.mount         read the MBR and BPB.
;                         fat.status 0 = mounted, else the step that failed
;
; Directory navigation:
;   fat.cwd_clus          the directory every walk opens. mount seeds it with
;                         root_clus, so the default is root-relative.
;   fat.chdir             chdir_clus (4-byte LE cluster, straight from a
;                         record's $3C field) becomes the current directory.
;                         Cluster 0 means the root, which is what a ".." entry
;                         carries when its parent is the root.
;   fat.dir_open_cwd      reset the walk to cwd_clus without reading a sector.
;   fat.status_clear      clear a recoverable error. Every call below gates on
;                         status == 0 and only mount otherwise clears it, so
;                         one "not found" disables the driver until this runs.
;
; Directory access (all relative to fat.cwd_clus):
;   jsr fat.dir            start at the current directory; C=1: first sector is
;                         in sd.sector, C=0: unavailable
;   jsr fat.more           C=1: next 512-byte sector is in sd.sector
;                         C=0/status=0: traversal is finished
;                         C=0/status=6: read/chain error
;   fat.dir_more           non-zero while another sector may remain
;   fat.dir_next           compatibility alias for fat.more
;   fat.dir_open_root      low-level reset without reading a sector
;   jsr fat.dir_end        stop after finding a $00 directory entry
;   fat.dir_load           load compact root-directory records:
;                           fat.load_addr  3-byte destination
;                           fat.load_max   4-byte destination capacity
;                         C=1/status=0: fat.dir_count 64-byte records loaded,
;                         fat.loaded is their total byte size, remain is zero
;                         C=0/status=6: read/chain error
;                         C=0/status=7: capacity too small; nothing written
;                         Record: name[53], name length, attributes, reserved,
;                         4-byte size, 4-byte first cluster
;
; File access:
;   fat.load              load a file by name:
;                           fat.fname     -> NUL-terminated name in bank 0,
;                                            case insensitive; searched in
;                                            fat.cwd_clus
;                           fat.load_addr  3 bytes, anywhere including
;                                            extended SRAM
;                           fat.load_max   4-byte destination capacity
;                         C=1 loaded, fat.loaded = byte count.
;                         C=0 failed; fat.status explains why.
;
;   fat.stream_open       open fat.fname for sequential reading. C=1 and
;                         fat.loaded = total size on success.
;   fat.stream_next       C=1: fat.chunk bytes (1..512) in sd.sector.
;                         C=0/status=0: EOF. C=0/status=6: read/chain error.
;                         Consume sd.sector before calling again.
;   fat.stream_fast       (measured 2026-11-19: 361,577 B/s against 303,935)
;                         after an open: if the rest of the file is contiguous
;                         on the card, stream it as ONE multi-block read
;                         (CMD18) -- C=1. stream_next is used as before, but
;                         nothing else may touch the card until the file ends
;                         or stream_stop. C=0/status=0: fragmented, the stream
;                         carries on normally. C=0/status=6: FAT or CMD18 error.
;   fat.stream_stop       end a fast stream early and free the card.
;   fat.stream_seek       jump in a stream stream_fast accepted: set
;                         fat.seek_sec (the file's sector, 4 bytes) and the
;                         next stream_next returns it. Two SD commands (CMD12,
;                         CMD18), no FAT walk. C=0: fat.seek_why 1 not
;                         seekable, 2 past the end, 3/4 CMD12/CMD18 failed
;                         (status 6).
;   fat.into              where stream_next puts each sector: 0 (default)
;                         sd.sector; 1 straight to [sd.dest], 512 bytes;
;                         6 (INTO_WINDOW) as 1, through the MMU window
;                         (sd.read_block_win); 7 (INTO_ROWS) 320x132 rows
;                         through the window, three stored rows shown on
;                         display rows 4k+1..4k+3 (sd.read_block_rows).
;                         6 and 7 need MMU_WINDOW = 1. All direct modes
;                         advance sd.dest past what they wrote, and
;                         skip the copy out of sd.sector on the fast path.
;   fat.verify            calculate cksum/ckxor for a loaded file.
;   fat.report_checksum   print the sum/XOR already in cksum/ckxor.
;
;   fat.read_sector       lba (4 bytes, little-endian) -> sd.sector.
;                         C=1 on success. Everything else is made of this.
;
; ONE sector buffer, sd.sector, and fat.read_sector is its only writer.
; Every read destroys the previous contents. Directory access, file loading,
; and file streaming therefore cannot run concurrently.
;
; This stack makes no MicroKernel calls and implements no sector writes.
; ------------------------------------------------------------------

; MMU_WINDOW = 1 (set by the program before this include) adds
; sd.read_block_win, the MMU-window reader, as fat.into = fat.INTO_WINDOW.
; Left at 0, nothing it adds is assembled. See sd_window.asm.
.weak
MMU_WINDOW = 0
.endweak

.include "sdcard.asm"
.include "fat32.asm"
.if MMU_WINDOW
.include "sd_window.asm"
.endif
