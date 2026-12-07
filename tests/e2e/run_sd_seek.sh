#!/bin/sh
set -eu

here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
"$here/sd_seek/build/build.sh"
"$here/sd_seek/build/deploy.sh" "$@"
