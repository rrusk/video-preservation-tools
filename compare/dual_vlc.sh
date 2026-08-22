#!/bin/bash
# ==============================================================================
# Script Name: dual_vlc.sh
# Description: Opens two clearly labelled video files in separate VLC instances,
#              asks where the same event occurs on each timeline, and prints a
#              ready-to-run render_video_comparison.sh command.
#
# Usage: ./dual_vlc.sh [OPTIONS] <file_left> <file_right>
#
# Options:
#   --left-label LABEL   Label for the first (left) VLC view
#   --right-label LABEL  Label for the second (right) VLC view
#
# Tips:
#   - Press E to step forward one frame at a time when paused.
#   - Press Shift+Left / Shift+Right to jump ±3 seconds.
#   - Click the time display and type a timestamp (h:mm:ss.mmm) to jump precisely.
#   - View -> Advanced Controls adds a frame-step button to the toolbar.
#   - Find one unmistakable event in both views and enter the timestamp shown
#     by each VLC instance. This script calculates the timeline difference.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage:
  dual_vlc.sh [OPTIONS] LEFT RIGHT

Description:
  Open independently controlled, labelled VLC views. After the same event is
  identified in both timelines, print a render_video_comparison.sh command.

Arguments:
  LEFT                    Video shown in the left-labelled VLC view.
  RIGHT                   Video shown in the right-labelled VLC view.

Options:
      --left-label LABEL  Left-view label.
      --right-label LABEL Right-view label.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

Dependencies:
  vlc and python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

LEFT_LABEL=""
RIGHT_LABEL=""
INPUTS=()

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --left-label)
            [[ "$#" -ge 2 ]] || usage_error "--left-label requires a value"
            LEFT_LABEL="$2"
            shift 2
            ;;
        --right-label)
            [[ "$#" -ge 2 ]] || usage_error "--right-label requires a value"
            RIGHT_LABEL="$2"
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)
            usage
            exit 0
            ;;
        --)
            shift
            INPUTS+=("$@")
            break
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            INPUTS+=("$1")
            shift
            ;;
    esac
done

[[ "${#INPUTS[@]}" -eq 2 ]] || usage_error "exactly two input files are required"

LEFT="${INPUTS[0]}"
RIGHT="${INPUTS[1]}"

if [ ! -f "$LEFT" ]; then
    echo "[ERROR] File not found: $LEFT"
    exit 1
fi
if [ ! -f "$RIGHT" ]; then
    echo "[ERROR] File not found: $RIGHT"
    exit 1
fi

if ! command -v vlc >/dev/null 2>&1; then
    echo "[ERROR] VLC is not installed. Install it with: sudo apt install vlc" >&2
    exit 1
fi

LEFT_LABEL="${LEFT_LABEL:-$(basename "$LEFT")}"
RIGHT_LABEL="${RIGHT_LABEL:-$(basename "$RIGHT")}"

parse_time() {
    python3 - "$1" <<'PY'
import re
import sys

value = sys.argv[1].strip()
parts = value.split(":")
try:
    if len(parts) == 1:
        seconds = float(parts[0])
    elif len(parts) == 2:
        seconds = int(parts[0]) * 60 + float(parts[1])
    elif len(parts) == 3:
        seconds = int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
    else:
        raise ValueError
except ValueError:
    raise SystemExit(1)

if seconds < 0:
    raise SystemExit(1)
print(round(seconds, 6))
PY
}

format_time() {
    python3 - "$1" <<'PY'
import sys
s = float(sys.argv[1])
h = int(s // 3600)
m = int((s % 3600) // 60)
sec = s % 60
print(f"{h:02d}:{m:02d}:{sec:06.3f}")
PY
}

echo ""
echo "Launching two independent VLC views:"
echo ""
echo "  LEFT VIEW  = $LEFT_LABEL"
echo "               $LEFT"
echo "  RIGHT VIEW = $RIGHT_LABEL"
echo "               $RIGHT"
echo ""
echo "Tips:"
echo "  E             = step one frame forward"
echo "  Shift+L/R     = jump ±3 seconds"
echo "  Click time    = type exact timestamp (h:mm:ss.mmm)"
echo "  View -> Advanced Controls = adds frame-step button"
echo ""

VLC_LEFT_LOG="${TMPDIR:-/tmp}/dual_vlc_left_${$}.log"
VLC_RIGHT_LOG="${TMPDIR:-/tmp}/dual_vlc_right_${$}.log"

# VLC is very noisy on stdout/stderr (codec, VA-API, and display diagnostics).
# Keep that output out of the interactive timestamp prompt while preserving it
# in per-view logs for troubleshooting.
vlc --no-one-instance --input-title-format="LEFT VIEW — ${LEFT_LABEL}" \
    "$LEFT" </dev/null >"$VLC_LEFT_LOG" 2>&1 &
vlc --no-one-instance --input-title-format="RIGHT VIEW — ${RIGHT_LABEL}" \
    "$RIGHT" </dev/null >"$VLC_RIGHT_LOG" 2>&1 &

echo "VLC diagnostics are being written to:"
echo "  LEFT : $VLC_LEFT_LOG"
echo "  RIGHT: $VLC_RIGHT_LOG"
echo ""
echo "┌──────────────────────────────────────────────────────────────┐"
echo "│  1. Use the VLC windows to find the same event in each video.│"
echo "│  2. Note the timestamp displayed in each VLC window.         │"
echo "│  3. RETURN TO THIS TERMINAL and type the timestamps below.   │"
echo "└──────────────────────────────────────────────────────────────┘"
echo ""

while true; do
    printf "TYPE LEFT-view event time here  (e.g. 10 or 01:23.500): "
    read -r LEFT_TIME_INPUT </dev/tty
    if LEFT_TIME=$(parse_time "$LEFT_TIME_INPUT"); then
        break
    fi
    echo "[ERROR] Invalid LEFT timestamp. Use seconds, mm:ss, or hh:mm:ss."
done

while true; do
    printf "TYPE RIGHT-view event time here (e.g. 15 or 01:28.500): "
    read -r RIGHT_TIME_INPUT </dev/tty
    if RIGHT_TIME=$(parse_time "$RIGHT_TIME_INPUT"); then
        break
    fi
    echo "[ERROR] Invalid RIGHT timestamp. Use seconds, mm:ss, or hh:mm:ss."
done

OFFSET=$(python3 -c \
    "import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))" \
    "${LEFT_TIME}" "${RIGHT_TIME}")
ABS_DIFFERENCE=$(python3 -c "import sys; print(abs(float(sys.argv[1])))" "${OFFSET}")

echo ""
echo "Matching event positions:"
echo "  LEFT view : $(format_time "$LEFT_TIME") (${LEFT_TIME}s)"
echo "  RIGHT view: $(format_time "$RIGHT_TIME") (${RIGHT_TIME}s)"
echo "  Timeline difference: ${ABS_DIFFERENCE}s"

if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)" \
        "${LEFT_TIME}" "${RIGHT_TIME}"; then
    echo "  The event occurs ${ABS_DIFFERENCE}s earlier on the LEFT timeline."
elif python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)" \
        "${RIGHT_TIME}" "${LEFT_TIME}"; then
    echo "  The event occurs ${ABS_DIFFERENCE}s earlier on the RIGHT timeline."
else
    echo "  The event occurs at the same timestamp in both videos."
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPARE_SCRIPT="${SCRIPT_DIR}/render_video_comparison.sh"
DEFAULT_OUTPUT="comparison_$(date +%Y%m%d_%H%M).mp4"

printf -v COMPARE_CMD '%q -w -t %q -o %q -d 10 -l %q -L %q %q %q %q' \
    "$COMPARE_SCRIPT" "$LEFT_TIME" "$OFFSET" "$LEFT_LABEL" "$RIGHT_LABEL" \
    "$LEFT" "$RIGHT" "$DEFAULT_OUTPUT"

echo ""
echo "Suggested rendered wipe comparison:"
echo "  $COMPARE_CMD"
echo ""
echo "The signed -o value is calculated internally from the two timestamps;"
echo "you do not need to interpret its sign. Both VLC windows remain open."
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
