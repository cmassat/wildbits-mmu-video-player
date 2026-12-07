#!/usr/bin/env python3
"""Run the sd_seek test's real machine code against a simulated SD card.

    python3 check_seek.py [--cpu-dir /path/to/smw/tools/emu]

Assembles main.asm and runs it on the SMW 65816 emulator. The card model
answers the SPI bytes the driver sends: CMD17 (one block), CMD18 (blocks
until CMD12) and CMD12, at any address. The card holds an unpartitioned
FAT32 volume with seek.bin (make_seek_bin.py's bytes) in one piece.

fat.mount runs for real; then the test runs from `after_pick` (the size
check) to test_pass, with every check S1-E4 exactly as on the hardware.
terminal.write is stubbed to collect the screen text, and the 60 Hz counter
advances every 20,000 instructions, so the T1/T2 times are not meaningful
here: hardware gives those. Then two cases the test cannot set up itself:
a fragmented file (stream_fast refuses, stream_seek says why 1) and a jump
inside a file stream_fast accepted after reading part of it.

Correctness only, not timing.
"""

import argparse
import re
from collections import deque
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ap = argparse.ArgumentParser(description=__doc__,
                             formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--cpu-dir", type=Path,
                default=HERE.parents[2].parent / "smw/tools/emu",
                help="directory containing the SMW cpu65816.py emulator")
args = ap.parse_args()
if not (args.cpu_dir / "cpu65816.py").is_file():
    ap.error("cpu65816.py not found; give --cpu-dir")
sys.path.insert(0, str(args.cpu_dir))
sys.path.insert(0, str(HERE))
from cpu65816 import CPU  # noqa: E402
from make_seek_bin import sector, SECTORS, LAST  # noqa: E402

scratch = tempfile.TemporaryDirectory(prefix="f256-seek-")
ROOT = Path(scratch.name)
subprocess.run(["64tass", "--quiet", "--vice-labels",
                "--labels=" + str(ROOT / "s.labels"), "--output-exec=start",
                "--c256-pgz", str(HERE / "main.asm"), "--m65816",
                "-Wno-portable", "-o", str(ROOT / "s.pgz")], check=True)
labels = {}
for line in (ROOT / "s.labels").read_text().splitlines():
    _, val, name = line.split()
    labels[name.lstrip(".").replace(":", ".")] = int(val, 16)
image = (ROOT / "s.pgz").read_bytes()

# The volume: no MBR, BPB at LBA 0, 32 reserved sectors, one 16-sector FAT,
# 64 sectors (32 KiB) a cluster, data from LBA 48. seek.bin is clusters
# 3..1026, one piece; cluster 2 is the (unused) root directory.
SPC, RESERVED, FAT_SECS = 64, 32, 16
DATA = RESERVED + FAT_SECS
FIRST = 3
CLUSTERS = SECTORS // SPC
SIZE = (SECTORS - 1) * 512 + LAST


def volume(chain):
    """Card sectors: BPB, FAT, and the file laid out along `chain`."""
    card = {}
    bpb = bytearray(512)
    bpb[0x0B:0x0D] = (512).to_bytes(2, "little")
    bpb[0x0D] = SPC
    bpb[0x0E:0x10] = RESERVED.to_bytes(2, "little")
    bpb[0x10] = 1
    bpb[0x24:0x28] = FAT_SECS.to_bytes(4, "little")
    bpb[0x2C:0x30] = (2).to_bytes(4, "little")
    bpb[0x1FE:0x200] = b"\x55\xaa"
    card[0] = bytes(bpb)
    fat = bytearray(FAT_SECS * 512)
    for c in (0, 1, 2):
        fat[c * 4:c * 4 + 4] = (0x0FFFFFFF).to_bytes(4, "little")
    for a, b in zip(chain, chain[1:] + [0x0FFFFFFF]):
        fat[a * 4:a * 4 + 4] = b.to_bytes(4, "little")
    for s in range(FAT_SECS):
        card[RESERVED + s] = bytes(fat[s * 512:(s + 1) * 512])
    for i, c in enumerate(chain):
        for j in range(SPC):
            k = i * SPC + j
            card[DATA + (c - 2) * SPC + j] = sector(k)
    return card


class Card:
    """The card's side of each SPI byte. Bytes out come from `out`, else from
    a running CMD18, else $FF. A byte 01xxxxxx starts a 6-byte command."""

    def __init__(self, sectors):
        self.sectors = sectors
        self.out = deque()
        self.cmd = None
        self.stream = None
        self.counts = {}

    def block(self, lba):
        data = self.sectors.get(lba, bytes(512))
        return [0xFE] + list(data[:512].ljust(512, b"\0")) + [0x12, 0x34]

    def blocks(self, lba):
        while True:
            yield 0xFF
            yield from self.block(lba)
            lba += 1

    def byte(self, v):
        if self.out:
            r = self.out.popleft()
        elif self.stream:
            r = next(self.stream)
        else:
            r = 0xFF
        if self.cmd is None:
            if v & 0xC0 == 0x40:
                self.cmd = [v]
        else:
            self.cmd.append(v)
            if len(self.cmd) == 6:
                self.run(self.cmd[0] & 0x3F, int.from_bytes(bytes(self.cmd[1:5]), "big"))
                self.cmd = None
        return r

    def run(self, n, arg):
        self.counts[n] = self.counts.get(n, 0) + 1
        if n == 12:
            assert self.stream, "CMD12 with no CMD18 running"
            self.stream = None
            self.out = deque([0xFF, 0x00, 0x00, 0xFF])   # stuff, R1, busy
            return
        assert not self.stream, f"CMD{n} while a CMD18 is running"
        if n == 17:
            self.out = deque([0xFF, 0x00, 0xFF] + self.block(arg))
        elif n == 18:
            self.out = deque([0xFF, 0x00])
            self.stream = self.blocks(arg)
        else:
            raise AssertionError(f"unexpected CMD{n}")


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
    def __init__(self, card):
        self.mem = load()
        self.card = card
        self.data = 0xFF

    def read8(self, a):
        if a == 0xF01D00:
            return 0x00                 # never BUSY
        if a == 0xF01D01:
            return self.data
        return self.mem[a]

    def write8(self, a, v):
        if a == 0xF01D00:
            return
        if a == 0xF01D01:
            self.data = self.card.byte(v)
            return
        self.mem[a] = v

    def put(self, name, v, n):
        a = labels[name]
        self.mem[a:a + n] = v.to_bytes(n, "little")

    def get(self, name, n):
        a = labels[name]
        return int.from_bytes(self.mem[a:a + n], "little")


class Done(Exception):
    pass


def cpu(bus, screen=None):
    c = CPU(bus)
    c.e = 0
    c.p = 0x30
    c.s = 0x1FFF
    c.dbr = 0
    c.d = 0

    def write(cpu_):
        if screen is not None:
            screen.append(chr(cpu_.a & 0xFF))
        cpu_.pc = (cpu_.pull16() + 1) & 0xFFFF     # rts
        return True

    def newline(cpu_):
        if screen is not None:
            screen.append("\n")
        cpu_.pc = (cpu_.pull16() + 1) & 0xFFFF
        return True

    def end(result):
        def f(cpu_):
            raise Done(result)
        return f

    c.hooks[labels["terminal.write"]] = write
    c.hooks[labels["terminal.newline"]] = newline
    c.hooks[labels["test_pass"]] = end("pass")
    c.hooks[labels["test_fail"]] = end("fail")
    return c


def call(bus, label, p=0x30, budget=50_000_000):
    """Run a subroutine to its rts. Returns C (1 or 0)."""
    c = cpu(bus)
    c.p = p
    c.pc = labels[label]
    c.push16(0x1FFE)                   # rts lands on $1FFF
    for _ in range(budget):
        if c.pc == 0x1FFF:
            return c.p & 1
        c.step()
    raise AssertionError("budget exhausted in " + label)


def run_test(bus, screen):
    c = cpu(bus, screen)
    c.pc = labels["after_pick"]
    sof = labels["irq.sof_counter"]
    n = 0
    try:
        while True:
            c.step()
            n += 1
            if n % 20_000 == 0:
                bus.mem[sof] = (bus.mem[sof] + 1) & 0xFF
    except Done as d:
        return d.args[0], n, c.s


def mounted(chain):
    card = Card(volume(chain))
    bus = Bus(card)
    call(bus, "fat.mount")
    assert bus.get("fat.status", 1) == 0, f"mount status {bus.get('fat.status', 1)}"
    assert bus.get("fat.sec_per_clus", 1) == SPC
    bus.put("fat.open_clus", chain[0], 4)
    bus.put("fat.open_size", SIZE, 4)
    return card, bus


def main():
    # 1: the whole test, S1-E4, on a file in one piece
    chain = list(range(FIRST, FIRST + CLUSTERS))
    card, bus = mounted(chain)
    screen = []
    result, steps, s = run_test(bus, screen)
    text = "".join(screen)
    print(text.rstrip())
    assert result == "pass", "the test FAILED in the emulator"
    # test_pass is reached by jmp from the top level: a stray push or a
    # missing pull anywhere (a width slip assembling `lda #` one byte long
    # runs the next byte as an opcode) leaves S off $1FFF.
    assert s == 0x1FFF, f"stack pointer ${s:04X} at test_pass, want $1FFF"
    # T1 is 2,048 sectors: about 2,700 instructions each, a tick per 20,000
    t1 = int(re.search(r"T1 .*\n +TICKS (\d+)", text).group(1))
    assert 250 <= t1 <= 300, f"T1 took {t1} emulator ticks: not 2,048 sectors"
    print(f"-- whole test PASS in the emulator ({steps:,} instructions; "
          f"CMD17 x{card.counts.get(17, 0)}, CMD18 x{card.counts.get(18, 0)}, "
          f"CMD12 x{card.counts.get(12, 0)})")

    # 2: a fragmented file: stream_fast refuses, stream_seek says why 1
    frag = chain[:]
    frag[5], frag[6] = frag[6], frag[5]
    card, bus = mounted(frag)
    bus.put("fat.into", 0, 1)
    assert call(bus, "fat.stream_open_clus") == 1
    assert call(bus, "fat.stream_fast") == 0, "stream_fast took a fragmented file"
    assert bus.get("fat.status", 1) == 0
    bus.put("fat.seek_sec", 100, 4)
    assert call(bus, "fat.stream_seek") == 0, "stream_seek worked on a fragmented file"
    assert bus.get("fat.seek_why", 1) == 1
    assert call(bus, "fat.stream_next") == 1
    assert bus.mem[labels["sd.sector"]:labels["sd.sector"] + 512] == sector(0), \
        "a refused seek moved the slow stream"
    print("-- fragmented file: stream_fast refused, stream_seek why 1, stream untouched")

    # 3: stream_fast after reading part of the file, then jump: seek_base must
    #    come out as the file's sector 0, not where the CMD18 started
    card, bus = mounted(chain)
    bus.put("fat.into", 0, 1)
    assert call(bus, "fat.stream_open_clus") == 1
    for k in range(70):                # past the first cluster, slow path
        assert call(bus, "fat.stream_next") == 1
    assert call(bus, "fat.stream_fast") == 1
    assert call(bus, "fat.stream_next") == 1
    got = bus.mem[labels["sd.sector"]:labels["sd.sector"] + 512]
    assert got == sector(70), "stream_fast did not continue at sector 70"
    for k in (3, 64, 65000, 69, 71):
        bus.put("fat.seek_sec", k, 4)
        assert call(bus, "fat.stream_seek") == 1, f"seek {k} refused"
        assert call(bus, "fat.stream_next") == 1
        got = bus.mem[labels["sd.sector"]:labels["sd.sector"] + 512]
        assert got == sector(k), f"seek {k} after a late stream_fast: wrong sector"
    print("-- stream_fast after 70 sectors: jumps to 3, 64, 65000, 69, 71 land right")
    print("PASS")


if __name__ == "__main__":
    main()
