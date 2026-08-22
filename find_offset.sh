#!/bin/bash
# ==============================================================================
# Script Name: find_offset.sh
# Description: Automatically estimates the time offset between two video
#              captures of the same tape by locating matching audio peaks.
#
# Method:
#   Extracts a mono audio segment from each file within a search window,
#   then uses ffmpeg's astats filter to find the timestamp of the loudest
#   peak in each. The difference between the two peak timestamps is the
#   estimated alignment offset for use with render_video_comparison.sh.
#
# Inputs:
#   Pass the video files (mkv, mp4, avi) directly. Audio is extracted
#   internally — no need to provide separate .mka files.
#
# Best results:
#   - Works best with a sharp, distinctive transient: a hand clap, a door
#     slam, a laugh, or any sudden loud sound that appears in both captures.
#   - Avoid sections with continuous noise (music, wind, crowd) — a peak
#     in a noisy section may not correspond to the same event in both files.
#   - Use dual_vlc.sh first to find a rough region and approximate offset,
#     then pass that region as the search window (-s / -S / -d options).
#     The search windows should be positioned so that the same transient
#     event falls inside BOTH windows — offset them by your rough estimate.
#   - If the two captures have very different audio levels, the peaks will
#     still align as long as the same transient is the loudest event in
#     both search windows.
#
# Output:
#   Reports the peak timestamp in each file, the computed offset, and a
#   ready-to-run render_video_comparison.sh command using the input video files.
#
# Limitations:
#   - Audio peak detection is not frame-accurate. It finds the loudest
#     sample within the search window, which may be off by a few frames.
#   - For final frame-level fine-tuning, use render_video_comparison.sh with the
#     computed offset as a starting point and nudge by ±0.017s (1 frame).
#   - Requires Python 3 (used for floating point arithmetic).
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

# ==============================================================================
# Defaults
# ==============================================================================
L_START=0        # Search window start in LEFT file (seconds)
R_START=0        # Search window start in RIGHT file (seconds)
WINDOW=30        # Duration of audio to analyse (seconds)

usage() {
    cat <<'EOF'
Usage:
  find_offset.sh [OPTIONS] LEFT RIGHT

Description:
  Estimate corresponding event times by finding the loudest audio peak in a
  search window from each video, then print a visual-comparison command.

Arguments:
  LEFT                  Left comparison video.
  RIGHT                 Right comparison video.

Options:
  -s SECONDS            LEFT search-window start (default: 0).
  -S SECONDS            RIGHT search-window start (default: 0).
  -d SECONDS            Search-window duration (default: 30).
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Examples:
  find_offset.sh old.mkv new.mkv
  find_offset.sh -s 55 -S 47 -d 20 old.mkv new.mkv

Dependencies:
  ffmpeg, ffprobe, and python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

if [[ ${1:-} == -V || ${1:-} == --version ]]; then
    printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0
fi

if [[ "${1:-}" == "--help" ]]; then
    usage; exit 0
fi

# ==============================================================================
# 1. Argument Parsing
# ==============================================================================
while getopts ":s:S:d:h" opt; do
    case $opt in
        s) L_START="$OPTARG" ;;
        S) R_START="$OPTARG" ;;
        d) WINDOW="$OPTARG" ;;
        h) usage; exit 0 ;;
        :) usage_error "-$OPTARG requires a value" ;;
        \?) usage_error "unknown option: -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))

[[ "$#" -eq 2 ]] || usage_error "exactly two input files are required"

LEFT_INPUT="$1"
RIGHT_INPUT="$2"

# Validate before values are passed to ffmpeg and the small Python arithmetic
# helpers below. Starts may be fractional but not negative; the window must be
# finite and greater than zero.
python3 - "$L_START" "$R_START" "$WINDOW" <<'PY' || \
    usage_error "-s and -S must be non-negative numbers; -d must be greater than zero"
import math
import sys

try:
    left, right, window = (float(value) for value in sys.argv[1:])
except ValueError:
    raise SystemExit(1)
if not all(math.isfinite(value) for value in (left, right, window)):
    raise SystemExit(1)
if left < 0 or right < 0 or window <= 0:
    raise SystemExit(1)
PY

# ==============================================================================
# 2. Input Validation
# ==============================================================================
if [ ! -f "$LEFT_INPUT" ]; then
    echo "[ERROR] Left input file not found: $LEFT_INPUT"
    exit 1
fi
if [ ! -f "$RIGHT_INPUT" ]; then
    echo "[ERROR] Right input file not found: $RIGHT_INPUT"
    exit 1
fi

# ==============================================================================
# 3. Peak Detection
# ==============================================================================
# Extracts a mono audio segment and uses ffmpeg's astats filter to find the
# timestamp of the loudest peak within the search window.
#
# ametadata output format (confirmed on FFmpeg 4.4):
#   "frame:N    pts:N       pts_time:1.2345"
#   "lavfi.astats.Overall.Peak_level=-20.5"  (or -inf for silence)
#
# Metadata is written to a temp file to avoid stdout contention with
# ffmpeg's -f null muxer. All echo statements go to stderr so that only
# the final numeric result is captured by the $() command substitution.
# ==============================================================================

find_peak() {
    local FILE="$1"
    local START="$2"

    echo "  Analysing: $FILE" >&2
    local WINDOW_END
    WINDOW_END=$(python3 - "$START" "$WINDOW" <<'PY'
import sys
print(float(sys.argv[1]) + float(sys.argv[2]))
PY
)
    echo "  Window: ${START}s to ${WINDOW_END}s" >&2

    local TMPFILE
    TMPFILE=$(mktemp /tmp/find_offset_XXXXXX.txt)

    ffmpeg -ss "$START" -t "$WINDOW" -i "$FILE" \
        -af "aresample=44100,astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.Overall.Peak_level:file=${TMPFILE}" \
        -vn -f null - 2>/dev/null

    local PEAK_TIME
    PEAK_TIME=$(awk '
        /pts_time:/ {
            split($0, a, "pts_time:")
            pts = a[2]
        }
        /lavfi.astats.Overall.Peak_level=/ {
            split($0, a, "=")
            val = a[2]
            if (val == "-inf") next
            val = val + 0
            if (!found || val > max_val) {
                max_val = val
                max_pts = pts
                found = 1
            }
        }
        END { if (found) print max_pts; else print "NOT_FOUND" }
    ' "$TMPFILE")

    rm -f "$TMPFILE"

    if [ -z "$PEAK_TIME" ] || [ "$PEAK_TIME" = "NOT_FOUND" ]; then
        echo "  [ERROR] No non-silent peak found in search window." >&2
        echo "  Try a different -s / -S / -d window containing a loud transient." >&2
        return 1
    fi

    # Peak time is relative to search window start — add start to get
    # absolute timestamp in the file.
    local ABS_TIME
    ABS_TIME=$(python3 - "$START" "$PEAK_TIME" <<'PY'
import sys
print(round(float(sys.argv[1]) + float(sys.argv[2]), 3))
PY
)

    echo "  Peak at ${PEAK_TIME}s into window = ${ABS_TIME}s absolute" >&2
    echo "$ABS_TIME"
}

echo ""
echo "=== Audio Peak Alignment ==="
echo ""
echo "--- Analysing LEFT file ---"
LEFT_PEAK=$(find_peak "$LEFT_INPUT" "$L_START")
echo ""
echo "--- Analysing RIGHT file ---"
RIGHT_PEAK=$(find_peak "$RIGHT_INPUT" "$R_START")

# ==============================================================================
# 4. Offset Calculation
# ==============================================================================
LEAD_IN=2

LEFT_SEEK=$(python3 - "$LEFT_PEAK" "$LEAD_IN" <<'PY'
import sys
print(round(max(0, float(sys.argv[1]) - float(sys.argv[2])), 3))
PY
)
OFFSET=$(python3 - "$LEFT_PEAK" "$RIGHT_PEAK" <<'PY'
import sys
print(round(float(sys.argv[1]) - float(sys.argv[2]), 3))
PY
)

LEFT_MM=$(python3 - "$LEFT_PEAK" <<'PY'
import sys
t = int(float(sys.argv[1]))
print(f'{t//60}:{t%60:02d}')
PY
)
RIGHT_MM=$(python3 - "$RIGHT_PEAK" <<'PY'
import sys
t = int(float(sys.argv[1]))
print(f'{t//60}:{t%60:02d}')
PY
)

echo ""
echo "=== Results ==="
echo ""
echo "  LEFT  peak at: ${LEFT_PEAK}s  (${LEFT_MM} in file)"
echo "  RIGHT peak at: ${RIGHT_PEAK}s  (${RIGHT_MM} in file)"
echo "  Computed offset (LEFT - RIGHT): ${OFFSET}s"
echo ""
echo "=== Suggested render_video_comparison.sh command ==="
echo ""
echo "  Seeks both clips to the matching peak with a ${LEAD_IN}s lead-in:"
echo ""
RENDER_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/compare/render_video_comparison.sh"
printf '  %q -w -t %q -o %q -d 10 \\\n' "$RENDER_SCRIPT" "$LEFT_SEEK" "$OFFSET"
echo "    \"${LEFT_INPUT}\" \\"
echo "    \"${RIGHT_INPUT}\" \\"
echo "    offset_check.mp4"
echo ""
echo "  Verify alignment visually with the wipe, then fine-tune with"
echo "  frame-sized timestamp adjustments as needed."
echo ""
echo "  To compare another point in the videos, keep -o ${OFFSET} and"
echo "  change -t to the desired LEFT-video timestamp."
echo ""
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
