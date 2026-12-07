#!/bin/sh
set -eu

# FILE=name.vid ./build.sh   reads that file (default tig176_75.vid)
cd "$(dirname "$0")"

FILE=${FILE:-tig176_75.vid}
case "$FILE" in
    */*|*[!A-Za-z0-9._-]*) echo "build.sh: FILE is a plain name on the card root" >&2; exit 1 ;;
esac

64tass \
    -D TEST_FILE="\"$FILE\"" \
    --map sd_window.map \
    --output-exec=start \
    --c256-pgz \
    ../main.asm \
    --m65816 \
    --list=sd_window.lst \
    -Wno-portable \
    -o sd_window.pgz >/dev/null
echo "built sd_window.pgz for $FILE"
