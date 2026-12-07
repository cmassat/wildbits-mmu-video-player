#!/bin/sh
set -eu

# Upload dma_rows2d into the F256's RAM and run it. Installs nothing.
#
# All the logic lives in tools/fnx_deploy.sh.

cd "$(dirname "$0")"

exec ../../../../tools/fnx_deploy.sh \
    --pgz dma_rows2d.pgz \
    --src ../main.asm \
    "$@"
