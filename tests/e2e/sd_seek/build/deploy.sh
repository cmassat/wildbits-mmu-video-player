#!/bin/sh
set -eu

# Upload sd_seek into the F256's RAM and run it. Installs nothing: seek.bin
# must already be in the SD card's root (python3 ../make_seek_bin.py).
#
# All the logic lives in tools/fnx_deploy.sh.

cd "$(dirname "$0")"

exec ../../../../tools/fnx_deploy.sh \
    --pgz sd_seek.pgz \
    --src ../main.asm \
    "$@"
