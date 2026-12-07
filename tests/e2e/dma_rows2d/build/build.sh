#!/bin/sh
set -eu

cd "$(dirname "$0")"

64tass \
    --map dma_rows2d.map \
    --output-exec=start \
    --c256-pgz \
    ../main.asm \
    --m65816 \
    --list=dma_rows2d.lst \
    -Wno-portable \
    -o dma_rows2d.pgz
