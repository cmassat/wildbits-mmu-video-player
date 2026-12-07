#!/bin/sh
set -eu

cd "$(dirname "$0")"

64tass \
    --map sd_seek.map \
    --output-exec=start \
    --c256-pgz \
    ../main.asm \
    --m65816 \
    --list=sd_seek.lst \
    -Wno-portable \
    -o sd_seek.pgz >/dev/null
echo "built sd_seek.pgz"
