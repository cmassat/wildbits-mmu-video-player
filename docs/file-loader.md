# Loading a file from SD

> **On this branch (`mmu-player`):** this describes the shared modules as
> they are used across the full Core2Test repo. The apps and e2e tests it
> names (music player, `vs1053b_play_*`, `fat_*`, ...) live on branch
> `sd-25mhz-core`; here only the video player and `tests/e2e/sd_window` and
> `dma_rows2d` remain. The block readers other than `read_block`,
> `read_block_to`, `read_block_win` and `read_block_rows` were removed.

Read-only FAT32. Two modules, both in `src/fat/`:

- **`sdcard.asm`** — SPI transport, namespace `sd`
- **`fat32.asm`** — MBR, BPB, directory, file loading, namespace `fat`

Core calls produce data. Only the optional report helpers print through the
terminal routines. For the complete transport protocol, supported command
set, call contracts, and shared-state rules, see
[SD card and FAT32 developer reference](sd-fat32-developer.md).

---

## Startup, once

```asm
    jsr sd.init         ; bring the card up
    jsr fat.mount       ; read the MBR and the BPB
```

Check afterwards:

| | |
|---|---|
| `sd.result` | `$01` card is up, `$FF` failed |
| `sd.stage` | how far `init` got, 1-8, if it failed |
| `fat.status` | `$00` mounted, else the step that failed |

`fat.mount` copies the volume geometry into its own variables, so nothing
afterwards depends on the sector buffer. Both calls are once-only — re-run them
only if the card is swapped.

---

## Loading a file

Three inputs, then the call:

```asm
    lda #<my_name           ; 1. pointer to the name
    sta fat.fname
    lda #>my_name
    sta fat.fname + 1

    lda #<TARGET            ; 2. where to put it, 24-bit
    sta fat.load_addr + 0
    lda #>TARGET
    sta fat.load_addr + 1
    lda #`TARGET
    sta fat.load_addr + 2

    lda #<ROOM              ; 3. how much room is there, 32-bit
    sta fat.load_max + 0
    lda #>ROOM
    sta fat.load_max + 1
    lda #`ROOM
    sta fat.load_max + 2
    stz fat.load_max + 3

    jsr fat.load
    bcc failed

my_name
    .text "bitchin.wav", 0
```

### The name — `fat.fname`

A **16-bit address in bank 0** of a NUL-terminated string, not the string
itself. Case insensitive: `"bitchin.wav"`, `"BITCHIN.WAV"` and `"Bitchin.Wav"`
all match.

Matching prefers the **long filename**, falling back to the 8.3 short name only
when an entry has no long name. That order matters — see the caveat at the end.

### The address — `fat.load_addr`

**Three bytes, little-endian**, so anywhere in the 24-bit space: bank 0, or
extended SRAM like `$100000`. Written with a long indirect store, so there is
no bank restriction.

### The room — `fat.load_max`

**Four bytes, and not optional.** If the file is larger, `load` fails with
`fat.status = 7` and **writes nothing**. Leave it zero and everything is
rejected.

Without it a large file walks straight past the end of your buffer through
whatever follows — variables, stack, vectors.

---

## Results

`C=1` on success, `C=0` on failure.

| `fat.status` | |
|---|---|
| `$00` | loaded |
| `$05` | not found in the root directory |
| `$06` | read error partway through |
| `$07` | result is larger than `fat.load_max`, nothing written |

`fat.loaded` — 4 bytes, little-endian — is the byte count transferred, taken
from the directory entry. On success `fat.remain` is zero.

`fat.report_load` prints `" ld=NN n=NNNNNN"` (status, then count) if you want it
on screen.

### Playing the loaded buffer

RAM playback takes its own caller-selected 24-bit source address. It can be
copied directly from the loader inputs, while the exact byte count comes from
the loader result:

```asm
    lda fat.load_addr + 0
    sta vs1053.source_addr + 0
    lda fat.load_addr + 1
    sta vs1053.source_addr + 1
    lda fat.load_addr + 2
    sta vs1053.source_addr + 2

    lda fat.loaded + 0
    sta vs1053.length + 0
    lda fat.loaded + 1
    sta vs1053.length + 1
    lda fat.loaded + 2
    sta vs1053.length + 2
    lda fat.loaded + 3
    sta vs1053.length + 3

    jsr vs1053.play_paced
```

The buffer may begin anywhere in accessible 24-bit RAM and may cross 64 KB
bank boundaries. `play_paced` is blocking but rate-limited. `play_streamed`
does not take a source address: it cooperatively consumes the FAT reader's
internal `sd.sector` staging buffer, so no whole-file RAM allocation exists.

---

## Streaming a file one sector at a time

For audio and other large sequential files, set `fat.fname` as usual and open
the stream without providing a destination buffer:

```asm
    jsr fat.stream_open
    bcc failed

_next
    jsr fat.stream_next
    bcc finished
    ; fat.chunk bytes, from 1 through 512, are now in sd.sector.
    ; Consume them before calling stream_next again.
    bra _next
```

`fat.stream_open` puts the complete file size in `fat.loaded` and the unread
byte count in `fat.remain`. Each successful `fat.stream_next` reduces
`fat.remain` and returns the exact valid byte count in the 16-bit `fat.chunk`.

`C=0` with `fat.status = 0` means clean end of file. `C=0` with
`fat.status = 6` means an SD read failed or the FAT chain ended before the file
size was satisfied.

The caller must finish using `sd.sector` before requesting the next chunk. A
sector boundary may also be a cluster boundary, and following the FAT chain
uses that same buffer.

`vs1053.stream_start` and `vs1053.play_streamed` are a cooperative consumer of
this interface. `stream_start` sends four sectors to prefill the decoder FIFO
and stages the next one. Calls to `play_streamed` from the application loop
then consume at most one 60 Hz quota at a time. Neither routine calls
`stream_next` until `fat.chunk` bytes from the current sector have been sent.

---

## Reading a directory

```asm
    jsr fat.dir         ; start at the root and read the first sector
    bcc _done
_page
    ; Consume the 16 raw 32-byte entries in sd.sector here.
    ; The buffer remains valid until fat.more is called.
    jsr fat.more
    bcc _done
    bra _page
_done
```

Each successful call returns one complete 512-byte sector. `fat.dir_more` is
zero when a `$00` end marker was found in the returned sector; otherwise it is
nonzero while another sector may remain. `fat.dir_next` is retained as an alias
for `fat.more`. Low-level callers may use `fat.dir_open_root` to reset the walk
without immediately reading its first sector. Carry clear with status `$00`
means clean completion; carry clear with status `$06` means a read/chain error.

## Loading compact directory records

`fat.dir_load` uses the same destination contract as `fat.load`, but needs no
filename. Set `fat.load_addr` and `fat.load_max`, then call it:

```asm
    lda #<DIRECTORY_ADDR
    sta fat.load_addr + 0
    lda #>DIRECTORY_ADDR
    sta fat.load_addr + 1
    lda #`DIRECTORY_ADDR
    sta fat.load_addr + 2

    lda #<(DIRECTORY_ROOM)
    sta fat.load_max + 0
    lda #>(DIRECTORY_ROOM)
    sta fat.load_max + 1
    lda #((DIRECTORY_ROOM >> 16) & $ff)
    sta fat.load_max + 2
    lda #((DIRECTORY_ROOM >> 24) & $ff)
    sta fat.load_max + 3

    jsr fat.dir_load
    bcc failed
```

On success, `fat.dir_count` is the 16-bit number of records, `fat.loaded` is
`dir_count * 64`, and `fat.remain` is zero. The routine counts the directory
before writing, so status `$07` leaves the destination untouched. Status `$06`
means an SD read or FAT-chain error; a second-pass error may leave complete
partial records and `fat.remain` reports how many bytes were not written.

Each compact record is 64 bytes:

| Offset | Size | Contents |
|---:|---:|---|
| `$00` | 53 | NUL-terminated name, zero padded; at most 52 characters |
| `$35` | 1 | Name length, excluding the terminator |
| `$36` | 1 | Original FAT attribute byte |
| `$37` | 1 | Reserved, zero |
| `$38` | 4 | File size, little-endian |
| `$3C` | 4 | First cluster, little-endian |

Long VFAT names are preferred and short entries become trimmed `BASE.EXT`
names. Live files and folders are included. Deleted entries, volume labels,
and the raw `$0F` long-name fragments are excluded. The operation remains
root-only and uses `sd.sector`, so it cannot overlap another FAT operation or
an active stream.

---

## Constraints

**Root directory only.** No path walking, so `SUBDIR/FILE.BIN` will not resolve.

**One sector buffer.** `sd.sector` (512 bytes) is shared by everything, and
`fat.read_sector` is its only writer. Every read destroys the last. `load`
copies the entry's first cluster and size out the moment it finds them, because
walking the FAT chain reads through that same buffer.

**Long names cap at 52 characters** — `LFN_SLOT` is 64, four 13-character
pieces. Raise `LFN_SLOT` to 128 for 117, at the cost of another kilobyte.

**ASCII only.** Long-name characters are the low byte of each UTF-16 unit.

---

## Verifying a load

`fat.verify` checksums the loaded file on the machine, leaving a 16-bit sum in
`fat.cksum` and an 8-bit XOR in `fat.ckxor`. Call `fat.report_checksum` if you
want the optional `" ck=SSSS/XX"` terminal output. The checksum covers
`fat.loaded` bytes starting at `fat.load_addr`. Compare against the same
numbers from a PC:

```sh
python3 -c "
d=open('yourfile','rb').read()
x=0
for b in d: x^=b
print('ck=%04X/%02X  len=%d' % (sum(d)&0xFFFF, x, len(d)))"
```

The current stripped streamed test file is `deathhouserescue.mp3`: 6,992,952
bytes (`$006AB438`) with PC reference checksum `E888/84`. The standalone
`tests/e2e/vs1053b_play_streamed` program checks the opened size, plays every chunk,
validates the accumulated checksum, and drains the decoder FIFO. The older
510,529-byte RAM test verified that `verify` walks the full 32-bit
`fat.loaded` length and increments its source bank whenever its 16-bit index
wraps.

The standalone `tests/e2e/vs1053b_play_paced` test covers the complete RAM path
with `bitchin.wav`: load 7,390 bytes at the caller-selected `$01F000`, verify
`DE0B/83`, initialize the VS1053b, and call `vs1053.play_paced` with the source
address and length associated with `fat.load`. The file crosses a 64 KB bank
boundary. Its deploy script stages the small fixture with `--copy`
before launching the test.

For streaming, the VS driver calculates the same sum and XOR while it sends
each byte. Call `fat.report_checksum` when `vs1053.stream_state` reaches
`STREAM_DONE`; a match proves the stream passed the complete file to the FPGA
without requiring a RAM copy.

**Use this rather than a memory dump.** `fnxmgr --dump` corrupts roughly one
byte in sixty, setting bit 5, and it is repeatable enough to look like real
data. An entire debugging session was lost to reading SD "corruption" that was
purely an artifact of the debug port. `verify` runs entirely on the machine;
the optional report goes to its own screen, so nothing untrustworthy is in the
path.

The loader now treats a FAT chain that ends before the directory entry's file
size as status `$06`, rather than reporting a partial load as successful.

The large MP3 fixtures must be copied to the SD card manually because
FoenixMgr's file-copy staging limit is smaller than either test file.
