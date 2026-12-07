#!/bin/sh
set -eu

# Upload sd_window into the F256's RAM and run it. Installs nothing.
# Reads the largest file in the SD-card root (contiguous, at least 1 MiB + 64 KiB).
#
# All the logic lives in tools/fnx_deploy.sh.

cd "$(dirname "$0")"

exec ../../../../tools/fnx_deploy.sh \
    --pgz sd_window.pgz \
    --src ../main.asm \
    "$@"
