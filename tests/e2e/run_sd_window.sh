#!/bin/sh
set -eu

here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
"$here/sd_window/build/build.sh"
"$here/sd_window/build/deploy.sh" "$@"
