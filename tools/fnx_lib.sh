# Shared helpers for talking to an F256 over the serial debug port.
# Sourced, never executed. Callers set $port before using fnx().
#
# ---- Why the copy delays are the whole trick -----------------------------
# Read copy_file() in fnxmgr.py before changing fnx_copy_files(). --copy does
# NOT write to the SD card. It stages the file into the F256's RAM at $010000,
# writes "COPYFILE" to $0080 to raise a request, and returns immediately. The
# *firmware*, running on the CPU, performs the write afterwards.
#
#   1. Every fnxmgr command calls enter_debug(), which HALTS THE CPU. Issue the
#      next one too early and the firmware is stopped mid-write -- and the next
#      --copy overwrites the staging area it is still reading from.
#
#   2. --copy exits 0 unconditionally, even when it prints "File too large".
#      No failure is detectable from the host, so there is NO retry: retrying
#      something that always reports success just prints reassuring lies. The
#      size limit is the one thing the host CAN check, so it is a hard error.
#
#   3. The LAST file is free. Nothing follows it to halt the CPU, so it
#      finishes in its own time. Files are sorted largest-last to exploit that,
#      which makes the biggest file the cheapest one to send.
#
# MEASURED 2026-09-20, four files in one run, flat delays:
#
#   bitchin.wav       7,390 bytes   3s wait   ok
#   winampintro.mp3  43,598 bytes   4s wait   CORRUPTED, cut off mid-write
#   eruption10.mp3  241,415 bytes   last      ok
#
# The largest file survived and a far smaller one did not, purely because the
# large one was last. 43,598 bytes needing more than 4s puts the firmware's
# write rate well under 32 KB/s, so FNXMGR_COPY_RATE defaults to 4096 B/s --
# conservative on purpose. That is ONE measurement from ONE card; if a file
# still arrives short, FNXMGR_COPY_RATE=1024 quadruples every wait.
#
# Do NOT re-assert --boot between files. An earlier version did, on the theory
# that each copy needed a fresh firmware transaction. It made things worse:
# set_boot_source() is another enter_debug/exit_debug pair, two more CPU halts
# landing squarely on the write window.
#
#   FNXMGR_COPY_SETTLE_SECONDS   fixed wait per file, seconds  (default 4)
#   FNXMGR_COPY_RATE             assumed write rate, bytes/sec (default 4096)
# -------------------------------------------------------------------------

# tools/ sits one level under the repo root. Resolving from the library's own
# location is what lets callers stop counting ../../../../../.. to FoenixMgr.
fnx_root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)

fnxmgr=${FNXMGR_PATH:-$fnx_root/../../FoenixMgr/FoenixMgr/fnxmgr.py}
config_dir=${FNXMGR_CONFIG_DIR:-$fnx_root/build}
fnx_settle=${FNXMGR_COPY_SETTLE_SECONDS:-4}
fnx_rate=${FNXMGR_COPY_RATE:-4096}

# fnxmgr.py refuses anything at or above (7*65536)-(9*1024), printing
# "File too large" and still exiting 0.
FNX_COPY_MAX=449536

fnx() {
    FOENIXMGR="$config_dir" python "$fnxmgr" --port "$port" "$@"
}

fnx_die() {
    echo "error: $*" >&2
    exit 2
}

# The port is optional and positional: anything starting with /dev/ is a port,
# anything else is a file. Without this, `deploy.sh track.mp3` would silently
# try to talk to a serial port named track.mp3. Sets $port; caller shifts.
fnx_port_from() {
    case "${1:-}" in
        /dev/*) port=$1; return 0 ;;
    esac
    return 1
}

fnx_require_tools() {
    [ -f "$fnxmgr" ] || fnx_die "FoenixMgr not found: $fnxmgr"
    [ -f "$config_dir/foenixmgr.ini" ] ||
        fnx_die "FoenixMgr configuration not found: $config_dir/foenixmgr.ini"
}

# $1 = built binary, rest = sources it must be newer than.
fnx_require_fresh() {
    _bin=$1; shift
    [ -f "$_bin" ] || fnx_die "$_bin does not exist; run ./build.sh first"
    for _s in "$@"; do
        [ -f "$_s" ] || continue
        [ "$_s" -nt "$_bin" ] &&
            fnx_die "$_bin is older than $_s; run ./build.sh first"
    done
    return 0
}

# Check existence and the size limit for every file up front: a file rejected
# for size, or a typo in the last name, should not surface after half the set
# is already on the card.
fnx_check_copyable() {
    for _f in "$@"; do
        [ -f "$_f" ] || fnx_die "file not found: $_f"
        _sz=$(wc -c < "$_f")
        if [ "$_sz" -ge "$FNX_COPY_MAX" ]; then
            echo "error: $(basename "$_f") is $_sz bytes; --copy refuses >= $FNX_COPY_MAX" >&2
            echo "       copy it to the card by hand instead" >&2
            exit 2
        fi
    done
}

# Copy every argument to the SD-card root. See the header for the timing.
fnx_copy_files() {
    [ $# -gt 0 ] || return 0
    fnx_check_copyable "$@"

    # The firmware serves COPYFILE, so boot it once -- then leave the CPU alone
    # until every file is done.
    fnx --boot FLASH

    # Largest last, so the biggest file lands in the free slot. (Paths with
    # spaces are unsupported; none of this project's fixtures have any.)
    _ordered=$(for _f in "$@"; do printf '%s %s\n' "$(wc -c < "$_f")" "$_f"; done \
               | sort -n | awk '{ print $2 }')
    _total=$(printf '%s\n' $_ordered | wc -l)

    _i=0
    for _f in $_ordered; do
        _i=$((_i + 1))
        _sz=$(wc -c < "$_f")
        if [ "$_i" -eq "$_total" ]; then
            _w=0                    # last file: nothing will interrupt it
        else
            _w=$(( fnx_settle + _sz / fnx_rate ))
        fi
        printf 'copying %-24s %7d bytes, settling %2ds ... ' \
            "$(basename "$_f")" "$_sz" "$_w"
        fnx --copy "$_f" >/dev/null
        [ "$_w" -gt 0 ] && sleep "$_w" || true
        echo "sent"
    done

    echo "NOTE: --copy reports no result, so this cannot confirm they landed."
}
