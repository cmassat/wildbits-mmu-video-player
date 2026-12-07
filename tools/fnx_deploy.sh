#!/bin/sh
set -eu

# Upload a PGZ into the F256's RAM and run it. Installs NOTHING: the board is
# left on the RAM boot LUT and nothing survives a power cycle. Use
# fnx_install.sh to put something on the SD card instead.
#
# A test's or app's build/deploy.sh is a thin wrapper that cds to itself and
# execs this. That cd is load-bearing: this script deliberately does not cd.
#
#   --pgz FILE      the binary to run (required)
#   --src FILE      a source the binary must be newer than (repeatable)
#   --fixture FILE  a data file this program needs on the SD card (repeatable)
#   then: --copy, and/or an optional /dev/... port
#
# Fixtures are NOT copied by default, because they usually already live on the
# card and copying 241 KB before every run is slow. Pass --copy to stage them
# first. That replaces what used to be done by commenting the --copy line in
# and out of twenty separate deploy scripts, which is how those scripts came to
# disagree with the documentation about whether they copy anything at all.
#
#   ./deploy.sh                 run it; assume fixtures are already there
#   ./deploy.sh --copy          stage the fixtures first, then run
#   ./deploy.sh /dev/ttyUSB0    a different port

. "$(dirname "$0")/fnx_lib.sh"

pgz=
srcs=
fixtures=
do_copy=0
while [ $# -gt 0 ]; do
    case "$1" in
        --pgz)     pgz=${2:?--pgz needs a file}; shift 2 ;;
        --src)     srcs="$srcs ${2:?--src needs a file}"; shift 2 ;;
        --fixture) fixtures="$fixtures ${2:?--fixture needs a file}"; shift 2 ;;
        --)        shift; break ;;
        *)         break ;;
    esac
done
[ -n "$pgz" ] || fnx_die "--pgz is required"

port=/dev/ttyUSB2
while [ $# -gt 0 ]; do
    case "$1" in
        --copy) do_copy=1; shift ;;
        /dev/*) port=$1; shift ;;
        *)      fnx_die "unexpected argument: $1" ;;
    esac
done

fnx_require_fresh "$pgz" $srcs
fnx_require_tools

# Even when not copying, check the fixtures exist locally. It is only a proxy
# for "is it on the card", but it catches the common case of never having
# fetched the file at all -- and the error can then name --copy.
for f in $fixtures; do
    [ -f "$f" ] ||
        fnx_die "fixture not found: $f (set MEDIA_DIR, or fetch it)"
done

if [ "$do_copy" -eq 1 ]; then
    fnx_copy_files $fixtures
    echo
fi

# FoenixMgr starts a 65816 PGZ through the RAM reset vector, so the RAM LUT has
# to be selected; with the flash LUT the board just returns to firmware.
# Restore it afterwards with: fnxmgr.py --boot FLASH
fnx --boot RAM
fnx --run-pgz "$pgz"
