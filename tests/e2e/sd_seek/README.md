# sd_seek

Does `fat.stream_seek` jump to the right place inside a running CMD18 stream,
and how long does a jump take? This is the first step toward scene jumps
(a game that branches between clips of one `.vid`).

`fat.stream_seek` works on a stream that `fat.stream_fast` accepted, so the
file is in one piece and its sector k is the card's sector `seek_base + k`.
Set `fat.seek_sec` (the file's sector, 4 bytes) and call it: it ends the
running read with CMD12 (if one is running), starts CMD18 at the new sector,
and the next `fat.stream_next` returns that sector. No FAT walk, no reading
through the skipped sectors. On C=0, `fat.seek_why` says why:

| why | meaning |
|---|---|
| 1 | no stream to seek in (never fast, stopped, or `fat.status` not 0) |
| 2 | at or past the end of the file; nothing changed |
| 3 | CMD12 failed (`fat.status` 6, open the file again) |
| 4 | CMD18 failed (`fat.status` 6) |

## Run it

1. Make the test file and copy it to the **root** of the SD card from a PC
   (it is 32 MiB, far past FoenixMgr's `--copy` limit):

   ```sh
   python3 tests/e2e/sd_seek/make_seek_bin.py seek.bin
   ```

   Sector k holds k in bytes 0-3, then byte i = `(i + seed) & 255` with
   `seed = (3 * (k & 255) + (k >> 8)) & 255`. 65,536 sectors, the last one
   412 bytes. The test needs the file in one piece (FAIL 04 if not); a card
   with free space normally gives that.

2. Build and run:

   ```sh
   cd tests/e2e/sd_seek/build && ./build.sh && ./deploy.sh /dev/ttyUSB2
   ```

## What it does

| Step | Checks |
|---|---|
| S1 | open, `stream_fast` (one piece), sectors 0-15 in sequence |
| J1 | 1,024 jumps to pseudo-random sectors, forwards and back; the sector jumped to and the one after it are checked byte for byte |
| E1 | jump to the last sector: 412 bytes, then end of file |
| E2 | jump after end of file (no read running) back to sector 0: 0, then 1 |
| E3 | jumps to sector 65,536 and 2^23 refused with why 2; the stream carries on with sector 2 |
| T1 | times 2,048 sectors read in sequence |
| T2 | times 2,048 jumps, each `stream_seek` + the first `stream_next` |
| E4 | after `fat.stream_stop`, a jump is refused with why 1 |

T1 and T2 print the 60 Hz ticks and the microseconds per sector or per
jump. **JUMP COST** is (T2 - T1) per jump: what a jump adds over reading the
next sector in sequence. SLOW counts jumps that spanned 2 or more ticks (over
16.7 ms); MAX TICKS is the most one jump spanned.

For the player, a jump is seamless if JUMP COST fits in the frame's spare
time: 0.64 ticks (about 10,700 us) at 320x176/12 fps, 0.45 ticks (about
7,500 us) at 320x132/15 fps.

Failures print `SD SEEK FAIL NN K=sector GOT=first two bytes WHY=seek_why
ST=fat.status SN=fat.sn_fail`:

| NN | Meaning |
|---|---|
| 01 | mount failed |
| 02 | seek.bin not in the root |
| 03 | seek.bin is the wrong size |
| 04 | not in one piece on the card (`stream_fast` refused) |
| 05 | a sector read in sequence is wrong |
| 06 | `stream_next` failed |
| 07 | `stream_seek` failed where it should work |
| 08 | the sector jumped to is wrong |
| 09 | the sector after it is wrong |
| 10 | last sector: wrong length, or no end of file after it |
| 11 | a jump past the end not refused with why 2 |
| 12 | a jump after `stream_stop` not refused with why 1 |

`test_result`: `$A5` pass, `$FF` fail, `$00` not finished.

## Emulator check

```sh
python3 tests/e2e/sd_seek/check_seek.py
```

Runs the test's real machine code on the SMW 65816 emulator against a
simulated card that answers CMD17/CMD18/CMD12 at any address: `fat.mount`,
then every step S1-E4 as on hardware. Also a fragmented file (`stream_fast`
refuses, `stream_seek` why 1) and a `stream_fast` started part-way through a
file. Correctness only: the emulator's times mean nothing.

## Hardware (2026-12-07, screenshot 3f906ede, 25 MHz SD core)

```
S1 OPEN, ONE PIECE, SECTORS 0-15: OK
J1 1024 RANDOM JUMPS, CHECKED ........OK
E1 LAST SECTOR, THEN END OF FILE: OK
E2 JUMP AFTER END OF FILE TO 0: OK
E3 PAST THE END REFUSED, STREAM UNHARMED: OK
T1 2048 SECTORS IN SEQUENCE
   TICKS 103  US EACH 838.1
T2 2048 JUMPS (SEEK + FIRST SECTOR)
   TICKS 160  US EACH 1302.0  SLOW 0  MAX TICKS 1
JUMP COST OVER A SEQUENTIAL SECTOR, US: 463.8
E4 JUMP AFTER STREAM_STOP REFUSED: OK
SD SEEK PASS
```

A jump costs about 464 us more than reading the next sector in sequence:
0.03 of a tick, against 10,700 us of spare time per frame at
320x176/12 fps and 7,500 us at 320x132/15 fps. No jump in 2,048 took two
ticks. A scene jump fits inside the frame it happens in.
