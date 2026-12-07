#!/bin/sh
set -eu

# Copy files to the SD-card root and do NOTHING else -- no PGZ, no boot after.
#
#   fnx_copy.sh FILE...               over /dev/ttyUSB2
#   fnx_copy.sh /dev/ttyUSB0 FILE...
#
# The counterpart to running a test with deploy.sh (no --copy) afterwards.
# Keeping the two apart is the point: `deploy.sh --copy` sends the PGZ the
# moment the last copy is staged, and every fnxmgr command halts the CPU --
# so the firmware's write of that last file can be cut short. Here nothing
# follows the copy, and the script prints how long the firmware needs before
# the board may be touched again.
#
# All timing comes from fnx_lib.sh (FNXMGR_COPY_RATE, default 4096 B/s, and
# FNXMGR_COPY_SETTLE_SECONDS) -- the same measured constants install uses.

. "$(dirname "$0")/fnx_lib.sh"

port=/dev/ttyUSB2
fnx_port_from "${1:-}" && shift || true
[ $# -gt 0 ] || fnx_die "nothing to copy"

for f in "$@"; do
    [ -f "$f" ] || fnx_die "file not found: $f"
done

fnx_require_tools
fnx_copy_files "$@"

# The last file was sent with no settle (nothing followed it). Say how long
# its write takes, so the next command does not interrupt it.
last=$(for f in "$@"; do printf '%s %s\n' "$(wc -c < "$f")" "$f"; done |
       sort -n | tail -1 | awk '{ print $2 }')
wait_s=$(( fnx_settle + $(wc -c < "$last") / fnx_rate ))
echo
echo "Wait about ${wait_s}s for the firmware to finish writing"
echo "$(basename "$last") before running anything else on the board."
