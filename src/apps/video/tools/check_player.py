#!/usr/bin/env python3
"""Check the player (main.asm) on the host: its header check, and the
320x132 (--lores) pixel path byte for byte.

Assembles main.asm and runs its real machine code on the SMW 65816
emulator. read_header is run on headers of both presets (made here exactly
as convert.py writes them) and on ones it must refuse; aim_bm_pix must aim
--hires at the MMU window. Then, for --lores: sd.read_block_rows for every pixel
sector of a frame, then dma_132_rows (its 2D copy done as the registers
say; the slow-path run uses fill_132_rows), and compares the framebuffer with
what convert.py --lores means: display row d shows stored row
d * 3 // 4. Also runs the slow path (sd.rows_copy) the same way.

The bus models what the reader depends on, as measured on Core2x
(tests/e2e/sd_window, 2026-12-06):
  - $0000 bit 3 set: bank 0 ignores the slot table. Clear: slot 5's block
    ($000D, written only with EDIT_EN, $0000 bit 7) appears at $A000-$BFFF.
  - While bit 3 is clear, nothing outside bank 0 decodes: any such access
    FAILS the check (the real machine would read $FF and lose data).
  - The SD controller is at $F01D00 with MOVE_IO ($0001 bit 4) set, and at
    $00:DD00 with MOVE_IO clear.
Correctness only, not timing: hardware gives FRAME LOAD.

    python3 tools/check_player.py [--cpu-dir /path/to/smw/tools/emu]
"""

import argparse
from collections import deque
from pathlib import Path
import random
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parent                      # src/apps/video
ap = argparse.ArgumentParser(description=__doc__,
                             formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--cpu-dir", type=Path,
                default=APP.parents[2].parent / "smw/tools/emu",
                help="directory containing the SMW cpu65816.py emulator")
args = ap.parse_args()
if not (args.cpu_dir / "cpu65816.py").is_file():
    ap.error("cpu65816.py not found; give --cpu-dir")
sys.path.insert(0, str(args.cpu_dir))
from cpu65816 import CPU  # noqa: E402

scratch = tempfile.TemporaryDirectory(prefix="f256-rows132-")
ROOT = Path(scratch.name)
subprocess.run(["64tass", "--quiet", "--vice-labels",
                "--labels=" + str(ROOT / "v.labels"), "--output-exec=start",
                "--c256-pgz", str(APP / "main.asm"), "--m65816",
                "-Wno-portable", "-D", "sd.SD_WAIT=0",
                "-o", str(ROOT / "v.pgz")], check=True, cwd=APP / "build")
labels = {}
for line in (ROOT / "v.labels").read_text().splitlines():
    _, val, name = line.split()
    labels[name.lstrip(".").replace(":", ".")] = int(val, 16)
image = (ROOT / "v.pgz").read_bytes()

W, ROWS, SHOWN, TOP = 320, 132, 176, 32
PIX = W * ROWS                         # 42,240
SECTORS = -(-PIX // 512)               # 83
BUFS = (0x040000, 0x060000)


def load():
    mem = bytearray(1 << 24)
    n = 3 if image[0] == ord("Z") else 4
    i = 1
    while i < len(image):
        addr = int.from_bytes(image[i:i + n], "little"); i += n
        size = int.from_bytes(image[i:i + n], "little"); i += n
        mem[addr:addr + size] = image[i:i + size]
        i += size
    return mem


class Bus:
    def __init__(self):
        self.mem = load()
        self.mem[0x0000] = 0x08        # bit 3: 24-bit SRAM decode, as every app
        self.mem[0x0001] = 0x30        # MOVE_IO | MOVE_FLASH
        self.slot5 = 0x05              # home block of $A000
        self.slot_hi = 0
        self.rx = deque()
        self.data = 0xFF
        self.remaps = 0
        self.dma = {}                  # $F01F00-$F01F1F as last written

    def bit3(self):
        return self.mem[0x0000] & 0x08

    def move_io(self):
        return self.mem[0x0001] & 0x10

    def phys(self, a, what):
        if not self.bit3():
            assert a < 0x10000, f"{what} ${a:06X} outside bank 0 with bit 3 clear"
            if 0xA000 <= a < 0xC000:
                return self.slot5 * 0x2000 + (a - 0xA000)
        return a

    def spi(self, a):
        """0 or 1 for the SD control or data register, else False."""
        if a in (0xF01D00, 0xF01D01):
            assert self.bit3() and self.move_io(), \
                f"${a:06X} does not decode now (bit 3 or MOVE_IO clear)"
            return a - 0xF01D00
        if a in (0x00DD00, 0x00DD01) and not self.move_io():
            return a - 0x00DD00
        return False

    def read8(self, a):
        r = self.spi(a)
        if r is not False:
            return 1 if r == 0 else self.data
        if a == 0x00000D:
            return self.slot5
        if a == 0x000003:
            return self.slot_hi
        return self.mem[self.phys(a, "read")]

    def write8(self, a, v):
        if 0xF01F00 <= a < 0xF01F20:
            assert self.bit3() and self.move_io(), "DMA register write while I/O is dead"
            self.dma[a - 0xF01F00] = v
            return
        r = self.spi(a)
        if r is not False:
            if r == 1:
                assert v == 0xFF, f"SPI sent ${v:02X}, not $FF"
                self.data = self.rx.popleft() if self.rx else 0xFF
            return
        if a == 0x00000D:
            assert self.mem[0x0000] & 0x80, "slot 5 written without EDIT_EN"
            if v != self.slot5:
                self.remaps += 1
            self.slot5 = v
            return
        if a == 0x000003:
            self.slot_hi = v
            return
        self.mem[self.phys(a, "write")] = v

    def put(self, name, v, n):
        a = labels[name]
        self.mem[a:a + n] = v.to_bytes(n, "little")

    def get(self, name, n):
        a = labels[name]
        return int.from_bytes(self.mem[a:a + n], "little")


def call(bus, label, p=0x30, budget=2_000_000):
    c = CPU(bus)
    c.e = 0
    c.p = p
    c.pc = labels[label]
    c.s = 0x1FFF
    c.dbr = 0
    c.d = 0
    c.push16(0x1FFE)                   # RTS to $1FFF
    for _ in range(budget):
        if c.pc == 0x1FFF:
            break
        c.step()
    else:
        raise AssertionError("instruction budget exhausted: " + label)
    assert c.d == 0 and c.dbr == 0, f"{label} left D=${c.d:04X} DBR=${c.dbr:02X}"
    assert c.s == 0x1FFF, f"{label} left the stack at ${c.s:04X}"
    return c


def run_dma(bus):
    """The 2D copy the DMA registers describe, as dma_rows2d measured it."""
    d = bus.dma
    def r(o, n):
        return sum(d.get(o + i, 0) << (8 * i) for i in range(n))
    assert d.get(0) == 0x03, f"DMA_CTRL ${d.get(0, 0):02X}, want ENABLE|2D"
    src, dst = r(4, 3), r(8, 3)
    width, height, ss, ds = r(0xC, 2), r(0xE, 2), r(0x10, 2), r(0x12, 2)
    assert width * height <= 18000, "copy longer than one blank's slot"
    for k in range(height):
        bus.mem[dst + k * ds:dst + k * ds + width] = \
            bus.mem[src + k * ss:src + k * ss + width]
    return width, height, ss, ds


def expected(stored):
    rows = [stored[r * W:(r + 1) * W] for r in range(ROWS)]
    return b"".join(rows[d * ROWS // SHOWN] for d in range(SHOWN))


def frame(bus, buf, stored, slow):
    base = BUFS[buf] + TOP * W
    bus.put("buf", buf, 2)             # 0 or 1, read 16-bit in places
    data = stored + bytes(SECTORS * 512 - PIX)
    if slow:
        bus.put("sd.dest", base + W, 3)
        bus.put("sd.rw_left", 30, 1)
        for s in range(SECTORS):
            a = labels["sd.sector"]
            bus.mem[a:a + 512] = data[s * 512:(s + 1) * 512]
            call(bus, "sd.rows_copy")
    else:
        # what aim_bm_pix sets up, then one read_block_rows per sector
        bus.put("lores", 1, 1)
        call(bus, "aim_bm_pix")
        assert bus.get("sd.dest", 3) == base + W, "aim_bm_pix: wrong start"
        assert bus.get("fat.into", 1) == 7                 # fat.INTO_ROWS
        for s in range(SECTORS):
            bus.rx.extend([0xFE] + list(data[s * 512:(s + 1) * 512]) + [0, 0])
            c = call(bus, "sd.read_block_rows")
            assert c.p & 1, f"sector {s}: read_block_rows returned C=0"
            assert bus.bit3() and bus.move_io(), "window left open"
            assert bus.slot5 == 0x05, "slot 5 not restored"
        assert not bus.rx, f"{len(bus.rx)} SPI bytes unread"
    if slow:
        call(bus, "fill_132_rows")     # the CPU's way (ROWS132_DMA = 0)
    else:
        call(bus, "dma_132_rows")      # the player's way: program, then the
        assert bus.get("dma_req", 1) == 1   # SOF interrupt starts it
        geo = run_dma(bus)
        assert geo == (320, 44, 1280, 1280), f"DMA geometry {geo}"
    got = bytes(bus.mem[base:base + SHOWN * W])
    want = expected(stored)
    if got != want:
        i = next(k for k in range(len(want)) if got[k] != want[k])
        raise AssertionError(f"{'slow' if slow else 'fast'} buf {buf}: first "
                             f"difference at display row {i // W} column "
                             f"{i % W}: got {got[i]:02X} want {want[i]:02X}")
    # Above the picture untouched; below it only the zero tail.
    assert not any(bus.mem[BUFS[buf]:base]), "wrote above the picture"
    tail = bus.mem[base + SHOWN * W:BUFS[buf] + 320 * 240]
    assert not any(tail), "non-zero bytes below the picture"


def header(magic=b"F256BMV1", rows=176, sectors=115, fps=12, width=320,
           top=32, frames=1000):
    h = bytearray(512)
    h[0:8] = magic
    h[8], h[9], h[10], h[11] = fps, width // 2, rows, top
    h[12:16] = frames.to_bytes(4, "little")
    h[16] = sectors
    h[23:27] = (200_000).to_bytes(4, "little")
    h[27] = 60 // fps
    return bytes(h)


def read_header(h):
    """read_header after its stream_next (sep #$30 + jsr = 5 bytes), with
    C = 1 as a good read leaves it and the sector in sd.sector."""
    bus = Bus()
    a = labels["sd.sector"]
    bus.mem[a:a + 512] = h
    labels["_rh_after_read"] = labels["read_header"] + 5
    c = call(bus, "_rh_after_read", p=0x31)
    return bus, bool(c.p & 1)


def check_headers():
    for name, rows, sectors, fps, tpf, lores in (("--hires", 176, 115, 12, 5, 0),
                                                 ("--lores", 132, 88, 15, 4, 1)):
        bus, ok = read_header(header(rows=rows, sectors=sectors, fps=fps))
        assert ok, f"{name} header refused"
        got = (bus.get("lores", 1), bus.get("blk_sectors", 1), bus.get("tpf", 2),
               bus.get("frames", 4))
        assert got == (lores, sectors, tpf, 1000), f"{name}: read {got}"
        bus.put("buf", 1, 2)
        call(bus, "aim_bm_pix")
        into = bus.get("fat.into", 1)
        dest = bus.get("sd.dest", 3)
        want = (7, BUFS[1] + TOP * W + W) if lores else (6, BUFS[1] + TOP * W)
        assert (into, dest) == want, f"{name}: aim_bm_pix gave into {into} dest ${dest:06X}"
        print(f"{name} header accepted: {sectors} sectors, every {tpf} ticks; "
              f"pixels aimed at ${dest:06X} with fat.into {into}")
    refuse = {
        "F256BMV2 (RLE)": header(magic=b"F256BMV2"),
        "F256TXV4 (text)": header(magic=b"F256TXV4", width=160, rows=44, sectors=29),
        "320x88": header(rows=88, sectors=60),
        "160x88": header(width=160, rows=88, sectors=35),
        "320x176 with 88 sectors": header(sectors=88),
        "top row 0": header(top=0),
        "0 frames": header(frames=0),
        "7 fps": header(fps=7) [:27] + b"\0" + header(fps=7)[28:],
    }
    for why, h in refuse.items():
        _, ok = read_header(h)
        assert not ok, f"read_header accepted {why}"
    print(f"{len(refuse)} other headers refused: " + ", ".join(refuse))


def check_win_setup():
    """A firmware launch can leave another LUT active, another edited, slots
    mapped elsewhere and another I/O page: sd.win_setup must undo it all."""
    bus = Bus()
    bus.mem[0x0000] = 0x08 | 0x10 | 0x03    # bit 3, edit LUT 1, active LUT 3
    bus.mem[0x0001] = 0x30 | 0x40 | 0x0A    # + sprite bank, I/O page 2, page bit 2
    bus.mem[0x0002] = 0x55
    bus.slot_hi = 0xAA
    bus.slot5 = 0x33
    for s in range(8):
        if s != 5:
            bus.mem[0x0008 + s] = 0x20 + s
    call(bus, "sd.win_setup")
    slots = [bus.slot5 if s == 5 else bus.mem[0x0008 + s] for s in range(8)]
    got = (bus.mem[0x0000], bus.mem[0x0001], bus.mem[0x0002], bus.slot_hi, slots)
    want = (0x08, 0x70, 0, 0, list(range(8)))
    assert got == want, f"win_setup left {got}, want {want}"
    print("sd.win_setup: LUT 0 active and edited, bank 0 one to one, I/O page 0")


def main():
    check_win_setup()
    check_headers()
    rng = random.Random(132)
    for slow in (False, True):
        for buf in (0, 1):
            bus = Bus()
            stored = bytes(rng.randrange(1, 256) for _ in range(PIX))
            frame(bus, buf, stored, slow)
            extra = "" if slow else f", {bus.remaps} slot-5 remaps"
            print(f"{'slow' if slow else 'fast'} path, buffer {buf}: 176 rows "
                  f"match{extra}")
    print("PASS")


main()
