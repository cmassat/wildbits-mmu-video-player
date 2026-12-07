#!/bin/sh
set -eu

here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
"$here/dma_rows2d/build/build.sh"
"$here/dma_rows2d/build/deploy.sh" "$@"
