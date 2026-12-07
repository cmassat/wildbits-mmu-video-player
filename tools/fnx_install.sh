#!/bin/sh
set -eu

# Install an app and any extra files onto the F256's SD card, then leave the
# board on the FLASH boot LUT -- booting the firmware is how you run what was
# just installed. The counterpart to fnx_deploy.sh, which installs nothing.
#
# An app's build/install.sh is a thin wrapper that cds to itself and execs
# this. That cd is load-bearing: this script deliberately does not cd, so the
# relative paths below resolve against the app's build directory.
#
#   --pgz FILE     the binary to install (required)
#   --src FILE     a source the binary must be newer than (repeatable)
#   then: an optional /dev/... port, then any extra files to copy
#
# The copy timing lives in tools/fnx_lib.sh. Read its header before changing
# any delay -- the numbers were measured the hard way.

. "$(dirname "$0")/fnx_lib.sh"

pgz=
srcs=
while [ $# -gt 0 ]; do
    case "$1" in
        --pgz) pgz=${2:?--pgz needs a file}; shift 2 ;;
        --src) srcs="$srcs ${2:?--src needs a file}"; shift 2 ;;
        --)    shift; break ;;
        *)     break ;;
    esac
done
[ -n "$pgz" ] || fnx_die "--pgz is required"

port=/dev/ttyUSB2
fnx_port_from "${1:-}" && shift || true
extra=$*

fnx_require_fresh "$pgz" $srcs
fnx_require_tools

fnx_copy_files "$pgz" $extra

echo
echo "Installed to the SD-card root. Check the card from the F256's own"
echo "launcher, and check the LAST-listed file if you changed the delays."
