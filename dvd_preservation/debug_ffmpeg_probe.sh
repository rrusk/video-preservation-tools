#!/usr/bin/env bash
# debug_ffmpeg_probe.sh -- diagnose a slow/stalled `ffmpeg -i <file>` probe
# on an already-extracted file, without guessing.
#
# Background: dvd_extract.sh's audio-stream resolution step runs a plain
# `ffmpeg -i <file>` (no decode, no output -- just reading enough of the
# header to print each stream's identity) to determine the real 0:a:N
# order for dvd_transcode.sh's --audio-stream option. This has tested
# instant (well under 0.1s) in every isolated test, including a direct
# `time ffmpeg -i ...` run by hand against this exact kind of file. But
# at least once, in the middle of a real dvd_extract.sh run, the same
# call took longer than a generous timeout and had to be abandoned.
#
# This script reruns that exact probe against an already-extracted .mpg,
# while sampling the process's actual OS-level state (not just terminal
# output, which earlier in this investigation repeatedly turned out to
# be ambiguous on its own -- a `\r`-overwriting progress line, a
# `tail`-without-`-f` buffering an entire run before printing anything,
# and a backgrounded job silently entering "Stopped" state were all
# mistaken for hangs before being correctly diagnosed by checking the
# process directly instead of trusting what the terminal showed).
#
# It is read-only: it never writes to, modifies, or deletes the file
# being probed.
#
# Usage:
#   ./debug_ffmpeg_probe.sh <file.mpg> [timeout_seconds]
#
#   <file.mpg>         The already-extracted file to probe (e.g. the
#                       dvd_extract.sh output sitting in the current
#                       directory).
#   [timeout_seconds]  How long to let the probe run before giving up
#                       and reporting what was observed. Default: 30.
#                       (dvd_extract.sh itself uses 10; this defaults a
#                       bit higher purely so a slow-but-not-infinite case
#                       has more time to be captured and reported on,
#                       not because 10s is too short in normal use.)
#
# What it reports, every 0.2s while the probe runs:
#   - elapsed wall-clock time
#   - the probe process's actual state (R=running, S=sleeping,
#     D=uninterruptible sleep/disk wait, Z=zombie) and CPU time consumed
#     so far -- distinguishes "stuck waiting on disk/IO" from "still
#     computing" from "scheduled but not running" at a glance
#   - system-wide load average and how many *other* ffmpeg processes are
#     present at that exact moment (the one piece of evidence repeatedly
#     missing from earlier incidents -- by the time a person runs `ps`
#     by hand after noticing a delay, whatever was contending for
#     resources may have already finished)
#   - how many bytes of the target file are currently resident in the
#     page cache, on the theory that probing a file immediately after a
#     multi-GB write (before the OS has finished writing it back /
#     updating its cached state) could behave differently than probing
#     the same file once it has settled -- this was floated as a
#     plausible explanation but never confirmed; this script collects
#     the evidence needed to actually check it next time, rather than
#     leaving it as an unverified guess
#
# At the end, it prints the full captured ffmpeg output and a summary
# verdict.

{
VERSION="1.0.0"

main() {
set -uo pipefail

usage() {
    cat <<'EOF'
Usage:
  debug_ffmpeg_probe.sh FILE [TIMEOUT_SECONDS]

Description:
  Diagnose a slow or stalled ffmpeg input probe while sampling process state.
  The source file is only read; the default timeout is 30 seconds.

Options:
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.
EOF
}

case "${1:-}" in
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac
(( $# >= 1 && $# <= 2 )) || { usage >&2; exit 2; }

TARGET="$1"
TIMEOUT="${2:-30}"

if [[ ! -f "$TARGET" ]]; then
    echo "[ERROR] File not found: $TARGET"
    exit 1
fi
if ! [[ "$TIMEOUT" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] timeout_seconds must be a non-negative integer, got: $TIMEOUT"
    exit 1
fi

command -v ffmpeg >/dev/null 2>&1 || { echo "[ERROR] ffmpeg not found on PATH"; exit 1; }

echo "========================================================================"
echo "  debug_ffmpeg_probe.sh"
echo "========================================================================"
echo "  Target file   : $TARGET"
echo "  File size     : $(du -h "$TARGET" 2>/dev/null | cut -f1) ($(stat -c%s "$TARGET" 2>/dev/null) bytes)"
echo "  Last modified : $(stat -c%y "$TARGET" 2>/dev/null)"
echo "  Timeout        : ${TIMEOUT}s"
echo "  ffmpeg         : $(command -v ffmpeg) ($(timeout 5 ffmpeg -version 2>/dev/null | head -1))"
echo ""

# --------------------------------------------------------------------------
# Pre-flight: filesystem and cache state, captured BEFORE the probe runs,
# so a before/after comparison is possible.
# --------------------------------------------------------------------------
echo "--- Pre-flight checks ---"
echo ""
echo "  Mount point and filesystem type:"
df -T "$TARGET" 2>/dev/null | tail -1 | awk '{print "    " $1 " (" $2 ") mounted at " $NF}'
echo ""

if command -v vmtouch >/dev/null 2>&1; then
    echo "  Page cache residency (vmtouch):"
    vmtouch "$TARGET" 2>/dev/null | sed 's/^/    /'
else
    echo "  Page cache residency: vmtouch not installed (sudo apt install vmtouch"
    echo "  for this detail in future runs) -- skipping."
fi
echo ""

echo "  Other ffmpeg/heavy processes running right now:"
ps -eo pid,ppid,stat,pcpu,pmem,etime,cmd --sort=-pcpu 2>/dev/null \
    | grep -iE "ffmpeg|x264|x265|upscal|inference|rife" | grep -v "grep -iE" \
    | sed 's/^/    /' || echo "    (none found)"
echo ""

echo "  System load average:"
uptime | sed 's/^/    /'
echo ""

echo "  CPU count: $(nproc)"
echo ""

# --------------------------------------------------------------------------
# Run the actual probe, exactly as dvd_extract.sh does, sampling process
# state at short, fixed intervals throughout.
# --------------------------------------------------------------------------
echo "--- Running probe: ffmpeg -i \"$TARGET\" ---"
echo ""

PROBE_LOG=$(mktemp /tmp/debug_ffmpeg_probe_XXXXXX.log)
cleanup() { rm -f -- "$PROBE_LOG"; }
trap cleanup EXIT INT TERM
START_EPOCH=$(date +%s.%N)

(timeout -s KILL "$TIMEOUT" ffmpeg -i "$TARGET" < /dev/null > "$PROBE_LOG" 2>&1) &
WRAPPER_PID=$!
disown "$WRAPPER_PID" 2>/dev/null

# Sample the actual ffmpeg child's state, not the `timeout` wrapper's --
# `timeout` itself always shows state S (sleeping, waiting on its child)
# regardless of what ffmpeg is actually doing underneath, which would
# mask exactly the R/D/S distinction this script exists to capture.
# The child PID may take a moment to appear after the wrapper starts, so
# this polls for it briefly before falling back to the wrapper's own PID.
PROBE_PID=""
for _ in 1 2 3 4 5; do
    PROBE_PID=$(pgrep -P "$WRAPPER_PID" 2>/dev/null | head -1)
    [[ -n "$PROBE_PID" ]] && break
    sleep 0.02
done
[[ -z "$PROBE_PID" ]] && PROBE_PID="$WRAPPER_PID"

SAMPLE_NUM=0
while kill -0 "$WRAPPER_PID" 2>/dev/null; do
    SAMPLE_NUM=$((SAMPLE_NUM + 1))
    NOW_EPOCH=$(date +%s.%N)
    ELAPSED=$(awk -v now_epoch="$NOW_EPOCH" -v start_epoch="$START_EPOCH" \
        'BEGIN { printf "%.2f", now_epoch - start_epoch }')

    # /proc/<pid>/stat field 3 is the single-letter process state.
    # ps is used for a human-readable cpu time and %cpu snapshot alongside it.
    if [[ -r "/proc/$PROBE_PID/stat" ]]; then
        PROC_STATE=$(awk '{print $3}' "/proc/$PROBE_PID/stat" 2>/dev/null)
    else
        PROC_STATE="?"
    fi
    PS_LINE=$(ps -o pid,stat,pcpu,time,cmd -p "$PROBE_PID" 2>/dev/null | tail -1)

    printf "  [t=%6ss #%03d] state=%-2s | %s\n" \
        "$ELAPSED" "$SAMPLE_NUM" "$PROC_STATE" "${PS_LINE:-(process gone)}"

    sleep 0.2
done

wait "$WRAPPER_PID" 2>/dev/null
PROBE_EXIT=$?
END_EPOCH=$(date +%s.%N)
TOTAL_ELAPSED=$(awk -v end_epoch="$END_EPOCH" -v start_epoch="$START_EPOCH" \
    'BEGIN { printf "%.3f", end_epoch - start_epoch }')

echo ""
echo "--- Probe finished ---"
echo "  Total wall-clock time : ${TOTAL_ELAPSED}s"
echo "  Exit code             : $PROBE_EXIT"
case "$PROBE_EXIT" in
    0)   echo "  Meaning               : ffmpeg exited 0 -- unusual for a plain -i"
         echo "                          probe with no output specified; check the"
         echo "                          captured output below for what actually"
         echo "                          happened." ;;
    1)   echo "  Meaning               : ffmpeg exited 1 -- the EXPECTED, NORMAL exit"
         echo "                          for 'ffmpeg -i <file>' with no -f/output"
         echo "                          given (\"At least one output file must be"
         echo "                          specified\"). This is success for a header-"
         echo "                          only probe." ;;
    137) echo "  Meaning               : killed by SIGKILL after the ${TIMEOUT}s timeout"
         echo "                          -- the probe genuinely did not finish in time." ;;
    *)   echo "  Meaning               : unexpected exit code -- see captured output." ;;
esac
echo ""

echo "--- Post-flight: page cache residency after the probe ---"
if command -v vmtouch >/dev/null 2>&1; then
    vmtouch "$TARGET" 2>/dev/null | sed 's/^/    /'
else
    echo "    (vmtouch not installed -- skipped, same as pre-flight)"
fi
echo ""

echo "--- Captured ffmpeg output ---"
cat "$PROBE_LOG"
echo ""

AUDIO_LINES=$(grep -coP 'Stream #0:\d+\[0x[0-9a-fA-F]+\]: Audio:.*' "$PROBE_LOG" 2>/dev/null)
AUDIO_LINES="${AUDIO_LINES:-0}"
echo "--- Summary ---"
echo "  Recognisable audio stream lines found : $AUDIO_LINES"
if [[ "$SAMPLE_NUM" -le 2 ]]; then
    echo "  Verdict: fast. Finished within the first couple of 0.2s samples --"
    echo "  this matches every prior isolated test of this exact command."
elif [[ "$PROBE_EXIT" -eq 137 ]]; then
    echo "  Verdict: STALLED. The probe did not finish within ${TIMEOUT}s and had to"
    echo "  be killed. Look at the per-sample 'state=' column above for the run:"
    echo "  mostly 'D' points at disk/IO wait; mostly 'R' with low elapsed CPU time"
    echo "  (visible in the ps TIME column) points at being scheduled but not"
    echo "  actually making progress, which would be unusual and worth flagging"
    echo "  upstream; 'S' for an extended period is unusual for an active process."
else
    echo "  Verdict: SLOW but finished. Took $SAMPLE_NUM samples (~$(awk -v sample_num="$SAMPLE_NUM" 'BEGIN{printf "%.1f", sample_num*0.2}')s"
    echo "  of polling) to complete. Compare the pre-flight 'other ffmpeg/heavy"
    echo "  processes' list above against what was actually running during this"
    echo "  window -- that is the most direct evidence for whether contention"
    echo "  from another job explains the delay."
fi

rm -f "$PROBE_LOG"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
