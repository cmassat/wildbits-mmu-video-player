# SD card and FAT32 developer reference

> **On this branch (`mmu-player`):** this describes the shared modules as
> they are used across the full Core2Test repo. The apps and e2e tests it
> names (music player, `vs1053b_play_*`, `fat_*`, ...) live on branch
> `sd-25mhz-core`; here only the video player and `tests/e2e/sd_window` and
> `dma_rows2d` remain. The block readers other than `read_block`,
> `read_block_to`, `read_block_win` and `read_block_rows` were removed.

This document describes the implementation in [`src/fat/sdcard.asm`](../src/fat/sdcard.asm)
and [`src/fat/fat32.asm`](../src/fat/fat32.asm). It is a bare-metal, read-only
stack: it does not call the Foenix MicroKernel and it contains no sector-write
command or FAT update path.

The intended include is:

```asm
.include "./fat/includes.asm"
```

That includes the SD transport first and the FAT32 layer second. Public names
are in the `sd` and `fat` namespaces.

## Requirements and current configuration

The caller must already have established the execution environment used by
`main.asm`:

- 65C816 native mode with direct page `D = 0` and data bank `DBR = 0`.
- High I/O decoding enabled (`MMU_IO_CTRL.MOVE_IO`).
- A valid stack. High-level `sd.init` and `fat.*` calls save the caller's
  registers and width flags; low-level SD calls have the separate contracts
  documented below.
- A 512-byte-sector SDHC or SDXC card. SDSC byte addressing is not supported.

Current compile-time settings in `sdcard.asm` are:

| Setting | Value | Meaning |
|---|---:|---|
| `SD_SLOT` | `0` | External controller at `$F01D00/$F01D01` |
| `SPI_SPEED` | `$02` | 400 kHz initialization clock |
| data speed | `$00` | 12.5 MHz after initialization |
| `CS_HIGH` | `1` | Bit 0 is asserted when selecting the card |
| `INIT_CLOCKS` | `80` bytes | 640 deselected startup clocks |
| `CMD0_TRIES` | `16` | Maximum CMD0 attempts |
| `RESP_TRIES` | `255` | Maximum R1 polling bytes per command |
| `SKIP_INIT` | `0` | Run the complete cold-card sequence |

Slot 1, selected by changing `SD_SLOT` to `1`, uses
`$F01D20/$F01D21`. The source identifies that as the internal controller.

The controller registers are:

| Register | Purpose |
|---|---|
| `SPI_CTRL` | Bit 7 busy, bit 1 clock selection, bit 0 card select |
| `SPI_DATA` | Write to start one transfer; read after busy clears |

## Startup calls

Initialize the transport and mount the volume once:

```asm
    jsr sd.init
    lda sd.result
    cmp #1
    bne _sd_failed

    jsr fat.mount
    lda fat.status
    bne _fat_failed
```

Do not test carry after `sd.init` or `fat.mount`. Those routines preserve the
caller's flags; their result variables are the contract.

`sd.init` also reads LBA 0 into `sd.sector`. `fat.mount` reads it again and
then reads the FAT32 volume boot sector. Mounting extracts all geometry needed
by later calls, so the BPB does not need to remain in `sd.sector`.

### SD initialization stages and commands

With the current `SKIP_INIT = 0`, `sd.init` performs this sequence:

| `sd.stage` | Operation | Argument | CRC byte | Required result |
|---:|---|---:|---:|---|
| 1 | Deselect and send 640 startup clocks | — | — | Transfers complete |
| 2 | `CMD0` GO_IDLE_STATE | `$00000000` | `$95` | R1 = `$01`; retry up to 16 times |
| 3 | `CMD8` SEND_IF_COND | `$000001AA` | `$87` | R1 = `$01`; R7 ends in `$01AA` |
| 4 | `CMD55` + `ACMD41` initialization loop | `$00000000`, then `$40000000` | `$01` | ACMD41 changes from R1 `$01` to `$00` |
| 5 | `CMD58` READ_OCR | `$00000000` | `$01` | R1 = `$00`; OCR bits 31:30 = `%11` |
| 6 | Switch to fast SPI; issue `CMD17` | `$00000000` | `$FF` | R1 = `$00` |
| 7 | Wait for the data token | — | — | Token `$FE` |
| 8 | Read 512 bytes and discard two CRC bytes | — | — | Completed transfer |

Requiring the OCR power-up and CCS bits is what limits this driver to
block-addressed SDHC/SDXC cards. Every later sector read also uses `CMD17`;
the LBA is sent directly as the command argument.

If `SKIP_INIT` is non-zero, the driver sends startup clocks and jumps directly
to the LBA-0 `CMD17` test. Use that only when another component is guaranteed
to have initialized the same card already.

### SD results and diagnostics

| Variable | Meaning |
|---|---|
| `sd.result` / `sd.status` | `0` in progress, `1` success, `$FF` failure |
| `sd.stage` | Last stage reached, 1 through 8 |
| `sd.r1` | Most recent R1 response |
| `sd.reply[4]` | CMD8 R7 response |
| `sd.ocr[4]` | CMD58 OCR response |
| `sd.sector[512]` | LBA-0 data after successful initialization |
| `sd.control` | Final `SPI_CTRL` snapshot |
| `sd.busy_seen` | Reserved; cleared by `sd.init` and not otherwise updated |
| `sd.sel_read` | Control-register value immediately after selection |
| `sd.resp_left` | R1 poll count remaining when the response arrived |
| `sd.first_byte` | First non-`$FF` byte during the latest command |
| `sd.first_idx` | Poll count remaining when `first_byte` arrived |

```asm
    jsr sd.report
```

prints a diagnostic line beginning with `SD0 st=` or `SD1 st=` and includes
R1, result, response timing, the first two LBA-0 bytes, and the `$55AA`
signature bytes.

## Low-level SD calls

Most application code should use `fat.read_sector`, not these routines.

### `sd.exchange`

Input: A is the byte to transmit. Output: A is the received byte. Carry is set
on success and clear if the controller's busy flag times out. X and Y are
preserved.

### `sd.command`

Before calling, put the four argument bytes in wire order (most significant
first) in `sd.arg`, put the CRC/end-bit byte in `sd.crc`, and put the command
number in A:

```asm
    #all8
    stz sd.arg + 0
    stz sd.arg + 1
    stz sd.arg + 2
    stz sd.arg + 3
    lda #$95
    sta sd.crc
    lda #0                  ; CMD0
    jsr sd.command
    bcc _transport_timeout
    cmp #$01
    bne _unexpected_r1
```

The routine constructs the six-byte packet in the contiguous
`sd.cmd/sd.arg/sd.crc` fields, manages deselect/select before sending, polls
until R1 bit 7 clears, and leaves the card selected. Carry reports transport
completion, not command acceptance; the caller must also validate A/R1 and
clock out any command-specific trailing response.

## FAT32 mount

```asm
    jsr fat.mount
    lda fat.status
    bne _mount_failed
```

`fat.mount`:

1. Reads LBA 0 through `fat.read_sector`.
2. Searches the four MBR entries for the first partition of type `$0B` or
   `$0C`.
3. Treats LBA 0 as an unpartitioned FAT32 volume if neither type is present.
4. Reads the volume boot sector and requires its `$55AA` signature.
5. Extracts sectors-per-cluster, reserved-sector count, FAT count, FAT size,
   and root cluster.
6. Calculates `fat.fat_start` and `fat.data_start`.

The implementation assumes 512-byte sectors and FAT32's 32-bit cluster
entries. Only the low 28 bits of each FAT entry are used; values
`$0FFFFFF8-$0FFFFFFF` terminate a chain.

### FAT status values

| `fat.status` | Meaning |
|---:|---|
| `$00` | Mounted/operation successful |
| `$01` | Could not read LBA 0 |
| `$02` | Could not read the volume boot sector |
| `$03` | Volume boot sector lacks `$55AA` |
| `$04` | Reserved by the diagnostic text; current code does not assign it |
| `$05` | Root-directory file lookup failed |
| `$06` | Sector read failed or a file's cluster chain ended early |
| `$07` | File or compact directory is larger than `fat.load_max`; nothing copied |

An error remains in `fat.status`. Re-run `fat.mount` after replacing or
reinitializing a card; mount clears the status before probing.

## Raw sector read

`fat.read_sector` accepts a four-byte little-endian block LBA in `fat.lba` and
places exactly 512 bytes in `sd.sector`:

```asm
    lda #$34
    sta fat.lba + 0
    lda #$12
    sta fat.lba + 1
    stz fat.lba + 2
    stz fat.lba + 3          ; LBA $00001234

    jsr fat.read_sector
    bcc _read_failed
    ; sd.sector now contains the sector
```

The call uses `CMD17`, waits for token `$FE`, reads two groups of 256 bytes,
and discards the two card CRC bytes. Carry is set on success.

## Directory calls

Start a root-directory read with `fat.dir`, consume each raw sector, and call
`fat.more` for subsequent sectors:

```asm
    jsr fat.dir
    bcc _directory_done
_directory_sector
    ; Parse 16 entries of 32 bytes each from sd.sector here. Finish using the
    ; sector before the next call because there is only one shared buffer.
    jsr fat.more
    bcc _directory_done
    bra _directory_sector
_directory_done
```

Both calls set carry when they have loaded a 512-byte sector into `sd.sector`.
Carry clear with status `$00` means clean completion; carry clear with status
`$06` means an SD read or invalid/reserved FAT-chain entry.
`fat.dir` resets the traversal to `fat.root_clus`; `fat.more` continues it and
returns carry clear when traversal is finished. `fat.dir_more` is cleared as
soon as a returned sector contains a `$00` end marker and is otherwise nonzero
while another sector may remain. `fat.dir_next` is a compatibility alias for
`fat.more`. The low-level `fat.dir_open` and `fat.dir_open_root` calls reset a
walk without reading; `fat.dir_end` can still stop one explicitly.

For an application-ready snapshot, set `fat.load_addr` and `fat.load_max` as
for `fat.load`, then call `fat.dir_load`. It performs a sizing pass before it
writes, returns a 16-bit record count in `fat.dir_count`, the total byte size in
`fat.loaded`, and zero in `fat.remain` on success. Carry clear with status `$07`
means the complete result did not fit and the destination was not changed;
status `$06` means an SD/FAT-chain read failed.

`fat.dir_load` emits one 64-byte record for every live file and folder. Bytes
`$00-$34` are a zero-padded, NUL-terminated name; `$35` is its length; `$36`
is the FAT attribute; `$37` is reserved; `$38-$3B` contain the little-endian
file size; and `$3C-$3F` contain the little-endian first cluster. Deleted
entries, volume labels, and raw VFAT fragments are omitted. Names use the VFAT
long name when present and otherwise a trimmed 8.3 `BASE.EXT` form.

The raw and compact directory APIs, lookup API, loader, and streamer share `sd.sector`,
`fat.clus`, `fat.lba`, and scratch fields. Therefore directory traversal must
not run during an active file stream. List first, then call `fat.stream_open`.

## Whole-file load

Inputs:

- `fat.fname`: 16-bit bank-0 pointer to a NUL-terminated name.
- `fat.load_addr`: 24-bit little-endian destination.
- `fat.load_max`: 32-bit little-endian destination capacity.

```asm
    lda #<file_name
    sta fat.fname + 0
    lda #>file_name
    sta fat.fname + 1

    lda #<TARGET_ADDR
    sta fat.load_addr + 0
    lda #>TARGET_ADDR
    sta fat.load_addr + 1
    lda #`TARGET_ADDR
    sta fat.load_addr + 2

    lda #<(TARGET_SIZE)
    sta fat.load_max + 0
    lda #>(TARGET_SIZE)
    sta fat.load_max + 1
    lda #((TARGET_SIZE >> 16) & $ff)
    sta fat.load_max + 2
    lda #((TARGET_SIZE >> 24) & $ff)
    sta fat.load_max + 3

    jsr fat.load
    bcc _load_failed
    ; fat.loaded is the 32-bit byte count

file_name
    .text "Bitchin.wav", 0
```

Lookup is case-insensitive, supports the root directory only, and prefers a
VFAT long name when present; otherwise it compares the generated 8.3 name.
The long-name workspace holds at most 52 ASCII characters. `fat.load` rejects
an oversized file before copying any file data.

`fat.report_load` prints ` ld=NN n=NNNNNN`, where `NN` is `fat.status` and the
six following hex digits are the low 24 bits of `fat.loaded`.

## Sequential streaming

Set `fat.fname`, then open and consume the file one piece at a time:

```asm
    jsr fat.stream_open
    bcc _open_failed

_next_piece
    jsr fat.stream_next
    bcc _stream_finished_or_failed

    ; Consume exactly fat.chunk bytes at sd.sector before another FAT/SD call.
    bra _next_piece

_stream_finished_or_failed
    lda fat.status
    bne _stream_failed       ; normally $06
    ; status $00 means clean EOF
```

On open:

- `fat.loaded` receives the complete 32-bit file size.
- `fat.remain` receives the unread byte count.
- `fat.chunk` is cleared.

Each successful `fat.stream_next` returns 1 through 512 valid bytes in
`sd.sector`, records that count in the 16-bit `fat.chunk`, and subtracts it
from `fat.remain`. It follows the FAT chain only after the previous chunk has
been consumed.

For playback after `fat.load`, copy the caller-selected `fat.load_addr` into
the three-byte `vs1053.source_addr`, and copy the four-byte `fat.loaded` into
`vs1053.length` before calling `vs1053.play_paced`. The source may cross 64 KB
bank boundaries.

For the current VS1053 path, the intended sequence is:

```asm
    jsr fat.stream_open
    bcc _open_failed
    jsr vs1053.init
    bcc _codec_failed
    jsr vs1053.stream_start
    bcc _stream_failed

_app_loop
    lda irq.semaphore
    beq _app_loop
    stz irq.semaphore        ; only the application clears this byte
    jsr vs1053.play_streamed
    bra _app_loop
```

The VS driver consumes the staged sector before allowing `fat.stream_next` to
replace it. No other FAT routine, including `fat.dir`, may run concurrently.
This streaming path has no configurable full-file address because it reads
directly from the internal `sd.sector` staging buffer.

## Verification and reporting

After `fat.load`, calculate a 16-bit sum plus 8-bit XOR, then optionally report
it through the terminal:

```asm
    jsr fat.verify           ; leaves results in fat.cksum and fat.ckxor
    jsr fat.report_checksum  ; optional: prints " ck=SSSS/XX"
```

`fat.verify` uses `fat.loaded` bytes beginning at `fat.load_addr`. Streaming
playback accumulates the same fields as bytes enter the VS FIFO; after
`vs1053.stream_state == vs1053.STREAM_DONE`, use:

```asm
    jsr fat.report_checksum
```

Available diagnostic/report calls are:

| Call | Output or purpose |
|---|---|
| `sd.report` | SD initialization and LBA-0 diagnostics |
| `fat.report` | ` fat=NN` |
| `fat.report_load` | ` ld=NN n=NNNNNN` |
| `fat.verify` | Calculate `fat.cksum` and `fat.ckxor` for a loaded file |
| `fat.report_checksum` | Print the existing checksum fields |

## Shared-state and safety rules

1. `sd.sector` is the only 512-byte sector buffer. Every successful
   `fat.read_sector` replaces it.
2. Consume `fat.chunk` completely before any call that can read another
   sector.
3. Do not mix directory traversal, `fat.load`, raw reads, or another stream
   with an active stream.
4. `fat.dir` starts a root-directory traversal and returns its first raw
   sector; `fat.more` returns subsequent sectors one call at a time.
5. File names must reside in bank 0 because `fat.fname` is a 16-bit pointer.
6. Only root-directory lookup is implemented; paths and subdirectories are
   unsupported.
7. The storage stack is read-only. There is no `CMD24`, multi-block write command,
   FAT allocation, directory update, deletion, or file creation code.
