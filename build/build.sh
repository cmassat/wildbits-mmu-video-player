#!/bin/sh
set -eu

# Assemble the player, video.pgz. Needs the 25 MHz SD core.
#
#   ./build.sh                  the player, with the file menu
#   ./build.sh play NAME.vid    NAME.pgz: skips the menu and plays NAME.vid
#                               from the card root (long name, any case),
#                               again on a key
#
# Make .vid files with ../tools/convert.py (--hires or --lores); see ../README.md.

cd "$(dirname "$0")"

OUT=video
DEFS=""

case "${1:-}" in
    "") ;;
    play)
    NAME=${2:?usage: $0 play NAME.vid}
    case "$NAME" in
        */*) echo "build.sh: give the name on the card, not a path" >&2; exit 1 ;;
        *[!A-Za-z0-9._-]*) echo "build.sh: keep the name to letters, digits and . _ -" >&2; exit 1 ;;
        *.vid|*.VID) ;;
        *) echo "build.sh: $NAME does not end in .vid" >&2; exit 1 ;;
    esac
    OUT=${NAME%.*}
    DEFS="-D AUTOPLAY=\"$NAME\""
    ;;
    *) echo "usage: $0 [play NAME.vid]" >&2; exit 1 ;;
esac

# shellcheck disable=SC2086  # DEFS is empty or one -D word
64tass \
    $DEFS \
    --map "$OUT.map" \
    --output-exec=start \
    --c256-pgz \
    ../src/main.asm \
    --m65816 \
    --list="$OUT.lst" \
    -Wno-portable \
    -o "$OUT.pgz" >/dev/null
echo "built $OUT.pgz"
