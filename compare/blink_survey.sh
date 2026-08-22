#!/bin/bash
# ==============================================================================
# Script Name: blink_survey.sh
# Description: Two-mode wrapper around blink_compare.sh for VCR capture
#              comparison across a full tape.
#
# MODES
# =====
#
#   Align mode  (-a -t TIME)
#   ------------------------
#   Runs blink_compare.sh at a single scene with -r 1 (every frame, no gaps)
#   so the diff/nudge controls give a clean alignment signal.  The generated
#   HTML includes a "Save Offset" button that downloads alignment.json into
#   the survey output directory.  Once you are happy with the alignment, click
#   Save Offset — the JSON is consumed directly by survey mode.
#
#   Workflow:
#     1. Pick a scene with distinct content (e.g. 5:00 in the left file).
#     2. Run align mode with a rough offset:
#          ./blink_survey.sh -a -t 5:00 -o 7.5 left.dv right.dv
#     3. Open the HTML, use diff + nudge to get the diff as dark as possible.
#     4. Click "Save Offset" — browser downloads alignment.json.
#     5. Move alignment.json into the survey output directory (shown on screen),
#        or use -f to point survey mode at wherever it landed.
#
#   Survey mode  (default)
#   ----------------------
#   Samples the full file duration (or a specified window) at a regular
#   interval, runs blink_compare.sh for each scene, and generates a master
#   index.html with a left/right thumbnail pair and link for every scene.
#   Each scene's blink comparator also has a Save Offset button so you can
#   fine-tune per-scene alignment if needed.
#
#   Requires either:
#     -f alignment.json  (produced by align mode — recommended)
#     -o OFFSET          (manual offset in seconds)
#
# USAGE
# =====
#   ./blink_survey.sh [OPTIONS] <file_left> <file_right>
#
# OPTIONS
#   -a           Align mode (default: survey mode)
#   -t TIME      Scene time in LEFT file for align mode (default: 0)
#   -o SECONDS   Timeline difference: LEFT_TIME - RIGHT_TIME
#   -f FILE      Path to alignment.json (overrides -o / -l / -L if present)
#   -i MINUTES   Survey sample interval in minutes (default: 5)
#   -s TIME      Survey start time in left file (default: 0; recommended for tapes > 60 min)
#   -e TIME      Survey end time in left file   (default: full duration)
#   -n FRAMES    Frames per scene passed to blink_compare.sh (default: 20 align, 10 survey)
#   -d DIR       Output directory
#                (default: $PRESERVATION_ROOT/non-ai/<YYYYMMDD-HHMMSS>_survey)
#   -l LABEL     Label for left file  (default: filename stem or value from -f)
#   -L LABEL     Label for right file (default: filename stem or value from -f)
#   -b PATH      Path to blink_compare.sh (default: same directory as this script)
#
# EXAMPLES
#   Align mode — find offset at 5 minutes, rough offset 7.5s:
#     ./blink_survey.sh -a -t 5:00 -o 7.5 composite.dv svideo.dv
#
#   Survey mode — use saved alignment, sample every 5 minutes:
#     ./blink_survey.sh -f survey_20260410_1430/alignment.json composite.dv svideo.dv
#
#   Survey mode — manual offset, custom interval, restricted window:
#     ./blink_survey.sh -o 7.958 -i 3 -s 10:00 -e 45:00 composite.dv svideo.dv
#
#   Survey mode — long tape (> 60 min), restrict to first 60 minutes:
#     ./blink_survey.sh -f alignment.json -s 0 -e 1:00:00 composite.dv svideo.dv
# ==============================================================================
{
main() {
ORIGINAL_ARGS=("$@")
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_VERSION="1.0.0"   # increment when behaviour changes

# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)

# ------------------------------------------------------------------------------
# Defaults
# ------------------------------------------------------------------------------
ALIGN_MODE=false
TIME_STR=""
OFFSET=""
ALIGN_FILE=""
INTERVAL_MIN=5
START_STR=""
END_STR=""
NUM_FRAMES=""           # empty = use mode-specific default below
OUTPUT_DIR=""
LEFT_LABEL_OVERRIDE=""
RIGHT_LABEL_OVERRIDE=""
BLINK_SCRIPT="${SCRIPT_DIR}/blink_compare.sh"

usage() {
    cat <<'EOF'
Usage:
  blink_survey.sh [OPTIONS] LEFT RIGHT

Description:
  Generate blink-comparison samples across two video timelines. Align mode
  creates a dense scene for offset tuning; survey mode samples a time range.

Arguments:
  LEFT                  Video providing survey timestamps.
  RIGHT                 Corresponding comparison video.

Options:
  -a                    Align mode (default: survey mode).
  -t TIME               LEFT scene time in align mode (default: 0).
  -o SECONDS            LEFT event time minus RIGHT event time (default: 0).
  -f FILE               Read offset and labels from alignment.json.
  -i MINUTES            Survey interval (default: 5).
  -s TIME               Survey start in LEFT.
  -e TIME               Survey end in LEFT.
  -n FRAMES             Frames per scene (default: 20 align, 10 survey).
  -d DIR                Output directory (default: a timestamped survey_*
                        directory under $PRESERVATION_ROOT/non-ai,
                        where $PRESERVATION_ROOT is the
                        VIDEO_PRESERVATION_ROOT environment variable, or
                        $HOME/VideoPreservation when it is not set).
  -l LABEL              Left-view label.
  -L LABEL              Right-view label.
  -b PATH               blink_compare.sh path.
  -h, --help            Show this help and exit.
  -V, --version         Show the script version and exit.

Examples:
  blink_survey.sh -a -t 5:00 -o 7.5 left.dv right.dv
  blink_survey.sh -f SESSION/alignment.json left.dv right.dv

Dependencies:
  blink_compare.sh, ffprobe, python3, and xdg-open
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

if [[ "${1:-}" == "--help" ]]; then
    usage; exit 0
elif [[ "${1:-}" == "--version" ]]; then
    printf 'blink_survey.sh %s\n' "$SCRIPT_VERSION"; exit 0
fi

# Refuses a command-line number before it can reach an interpreter. Every
# numeric option below was demonstrated executing a payload: the value was
# pasted straight into a `python3 -c` program, so `-o`, `-i` and `-n` each ran
# arbitrary code. Two payload shapes were needed to find them all -- an
# arithmetic one for values landing in an expression, a quote-breaking one for
# values landing inside a string literal -- and no single shape found more than
# half of them.
require_number() {  # require_number <option> <value> <signed|positive|positive-integer>
    local option="$1" value="$2" kind="$3"
    case "$kind" in
        # The same finite decimal grammar parse_time uses, and narrower than
        # float() for the same reasons: no exponent, no leading whitespace, no
        # nan or inf. A bare leading point and a trailing point are accepted
        # because float() took them before this validator existed.
        signed)   [[ "$value" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || \
                      usage_error "$option requires a number, got: $value" ;;
        positive) [[ "$value" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && \
                      awk -v v="$value" 'BEGIN { exit !(v > 0) }' || \
                      usage_error "$option requires a positive number, got: $value" ;;
        # Compared in awk rather than with `(( value > 0 ))`, which reads a
        # leading zero as octal and emitted a diagnostic on `08`. That value is
        # a positive whole number under this interface and Python's int() reads
        # it as 8, so it is accepted; only the shell's own parsing needed
        # avoiding.
        positive-integer)
                  [[ "$value" =~ ^[0-9]+$ ]] && \
                      awk -v v="$value" 'BEGIN { exit !(v > 0) }' || \
                      usage_error "$option requires a positive whole number, got: $value" ;;
    esac
}

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
while getopts ":at:o:f:i:s:e:n:d:l:L:b:hV" opt; do
    case $opt in
        a) ALIGN_MODE=true ;;
        t) TIME_STR="$OPTARG" ;;
        o) require_number -o "$OPTARG" signed; OFFSET="$OPTARG" ;;
        f) ALIGN_FILE="$OPTARG" ;;
        i) require_number -i "$OPTARG" positive; INTERVAL_MIN="$OPTARG" ;;
        s) START_STR="$OPTARG" ;;
        e) END_STR="$OPTARG" ;;
        n) require_number -n "$OPTARG" positive-integer; NUM_FRAMES="$OPTARG" ;;
        d) OUTPUT_DIR="$OPTARG" ;;
        l) LEFT_LABEL_OVERRIDE="$OPTARG" ;;
        L) RIGHT_LABEL_OVERRIDE="$OPTARG" ;;
        b) BLINK_SCRIPT="$OPTARG" ;;
        h) usage; exit 0 ;;
        V) printf 'blink_survey.sh %s\n' "$SCRIPT_VERSION"; exit 0 ;;
        :) usage_error "-$OPTARG requires a value" ;;
        \?) usage_error "unknown option: -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))

[[ "$#" -eq 2 ]] || usage_error "exactly two input files are required"

LEFT_INPUT="$1"
RIGHT_INPUT="$2"

# ------------------------------------------------------------------------------
# Input validation
# ------------------------------------------------------------------------------
if [ ! -f "$LEFT_INPUT" ]; then
    echo "[ERROR] Left file not found: $LEFT_INPUT"
    exit 1
fi
if [ ! -f "$RIGHT_INPUT" ]; then
    echo "[ERROR] Right file not found: $RIGHT_INPUT"
    exit 1
fi
if [ ! -x "$BLINK_SCRIPT" ]; then
    echo "[ERROR] blink_compare.sh not found or not executable: $BLINK_SCRIPT"
    echo "        Use -b PATH to specify its location."
    exit 1
fi

# ------------------------------------------------------------------------------
# Resolve absolute paths for embedding in alignment.json
# ------------------------------------------------------------------------------
LEFT_ABS=$(cd "$(dirname "$LEFT_INPUT")" && pwd)/$(basename "$LEFT_INPUT")
RIGHT_ABS=$(cd "$(dirname "$RIGHT_INPUT")" && pwd)/$(basename "$RIGHT_INPUT")

# ------------------------------------------------------------------------------
# Default labels from filenames
# ------------------------------------------------------------------------------
get_label() { basename "$1" | sed 's/\.[^.]*$//'; }
LEFT_LABEL="${LEFT_LABEL_OVERRIDE:-$(get_label "$LEFT_INPUT")}"
RIGHT_LABEL="${RIGHT_LABEL_OVERRIDE:-$(get_label "$RIGHT_INPUT")}"

# ------------------------------------------------------------------------------
# Load alignment.json if provided (-f).
# Values from the file are used as defaults; command-line -o/-l/-L override them.
# ------------------------------------------------------------------------------
if [ -n "$ALIGN_FILE" ]; then
    if [ ! -f "$ALIGN_FILE" ]; then
        echo "[ERROR] alignment.json not found: $ALIGN_FILE"
        exit 1
    fi
    echo ""
    echo "--- Reading alignment from $ALIGN_FILE ---"

    # Use python3 for robust JSON parsing
    ALIGN_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGN_FILE}" 2>/dev/null) || { echo "[ERROR] Could not read 'offset' from $ALIGN_FILE"; exit 1; }

    ALIGN_LEFT_LABEL=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('left_label', ''))
" "${ALIGN_FILE}" 2>/dev/null)

    ALIGN_RIGHT_LABEL=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('right_label', ''))
" "${ALIGN_FILE}" 2>/dev/null)

    ALIGN_ALIGNED_AT=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('aligned_at', '(unknown)'))
" "${ALIGN_FILE}" 2>/dev/null)

    echo "  Difference (LEFT - RIGHT): ${ALIGN_OFFSET}s"
    echo "  Aligned:   ${ALIGN_ALIGNED_AT}"
    echo "  Left:      ${ALIGN_LEFT_LABEL}"
    echo "  Right:     ${ALIGN_RIGHT_LABEL}"

    # Apply file values as defaults (command-line flags take precedence)
    [ -z "$OFFSET" ]              && OFFSET="$ALIGN_OFFSET"
    [ -z "$LEFT_LABEL_OVERRIDE"  ] && [ -n "$ALIGN_LEFT_LABEL"  ] && LEFT_LABEL="$ALIGN_LEFT_LABEL"
    [ -z "$RIGHT_LABEL_OVERRIDE" ] && [ -n "$ALIGN_RIGHT_LABEL" ] && RIGHT_LABEL="$ALIGN_RIGHT_LABEL"
fi

OFFSET=${OFFSET:-0}
TIME_STR=${TIME_STR:-0}

# ------------------------------------------------------------------------------
# Output directory
# ------------------------------------------------------------------------------
SURVEY_RUN="$(run_root "$PRESERVATION_ROOT")/$(run_make_id survey)"
if [ -z "$OUTPUT_DIR" ]; then
    # Comparison work belongs under the common root (see docs/output-layout.md);
    # -d still wins so a one-off survey can be written anywhere.
    OUTPUT_DIR="$SURVEY_RUN/artifacts"
fi
[[ ! -e "$OUTPUT_DIR" ]] || {
    echo "[ERROR] Output path already exists; choose a new -d directory: $OUTPUT_DIR" >&2
    exit 1
}
run_create "$SURVEY_RUN" >/dev/null || exit 1
run_manifest_init "$SURVEY_RUN" comparison "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$SURVEY_RUN" sources "$(run_json_array "$LEFT_INPUT" "$RIGHT_INPUT")" || exit 1
run_begin_log "$SURVEY_RUN" || exit 1
mkdir -p "$OUTPUT_DIR" "$SURVEY_RUN/work"

# ------------------------------------------------------------------------------
# Time string parser — accepts mm:ss, hh:mm:ss, or raw seconds
# ------------------------------------------------------------------------------
parse_time() {
    local T="$1"
    local PARTS
    IFS=':' read -ra PARTS <<< "$T"
    # Components are checked here and then passed as arguments, never
    # interpolated into the source: a component containing a quote would
    # otherwise close the string literal and the rest of it would run as code.
    # The check belongs in this function rather than at each call site because
    # most callers are interactive answers, not command-line options, and an
    # answer typed at a prompt reaches exactly the same interpreter.
    local INDEX PART PATTERN
    for INDEX in "${!PARTS[@]}"; do
        PART="${PARTS[$INDEX]}"
        # The patterns accept the finite decimal time forms this tool
        # supports, including the historically accepted .5, 45., leading-zero
        # and signed spellings. They are NARROWER than int() and float():
        # those also read +5, 1e3, leading whitespace, 1_0, and -- the reason
        # this is a narrowing worth making -- nan and inf, which parsed
        # cleanly before and carried the words "nan" and "inf" straight into
        # the seek arithmetic downstream. Anything the patterns admit is
        # something int()/float() will convert, so a value that gets past this
        # point cannot raise instead of returning; the converse does not hold,
        # and is deliberate.
        # A leading sign is allowed deliberately: a negative time is refused
        # further down, by a guard that can say which of -t and the offset
        # produced it. Rejecting it here would replace that with a generic
        # format complaint, which is a worse message for the same input.
        if (( INDEX + 1 == ${#PARTS[@]} )); then
            PATTERN='^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$'
        else
            PATTERN='^-?[0-9]+$'
        fi
        [[ "$PART" =~ $PATTERN ]] || { echo "[ERROR] Invalid time format: $T (use mm:ss, hh:mm:ss, or raw seconds)" >&2; exit 1; }
    done
    case ${#PARTS[@]} in
        1) python3 -c 'import sys; print(float(sys.argv[1]))' \
               "${PARTS[0]}" ;;
        2) python3 -c 'import sys; print(int(sys.argv[1]) * 60 + float(sys.argv[2]))' \
               "${PARTS[0]}" "${PARTS[1]}" ;;
        3) python3 -c 'import sys; print(int(sys.argv[1]) * 3600 + int(sys.argv[2]) * 60 + float(sys.argv[3]))' \
               "${PARTS[0]}" "${PARTS[1]}" "${PARTS[2]}" ;;
        *)
            echo "[ERROR] Invalid time format: $T (use mm:ss, hh:mm:ss, or raw seconds)" >&2
            exit 1
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Probe duration of a video file using ffprobe.
# Returns duration in seconds as a float.
#
# DV AVI files produced by dvgrab frequently have an incorrect or missing
# duration in the video stream header.  We collect all available values and
# let python3 pick the best one, avoiding shell string-comparison and set -e
# hazards entirely.
#
# Tries in order:
#   1. Video stream duration
#   2. Format/container duration
#   3. Packet count × frame period  (slow but always correct)
# ------------------------------------------------------------------------------
probe_duration() {
    local FILE="$1"

    # Collect stream duration, format duration, fps, and packet count in one
    # python3 call that handles N/A and missing values cleanly.
    python3 - "$FILE" << 'PYEOF'
import subprocess, sys

file = sys.argv[1]

def ffprobe(*args):
    """Run ffprobe and return stdout, ignoring errors."""
    r = subprocess.run(
        ['ffprobe', '-v', 'error'] + list(args) + [file],
        capture_output=True, text=True
    )
    return r.stdout.strip()

# Method 1: video stream duration
stream_dur = ffprobe(
    '-select_streams', 'v:0',
    '-show_entries', 'stream=duration',
    '-of', 'default=noprint_wrappers=1:nokey=1'
)
try:
    v = float(stream_dur)
    if v > 1:
        print(f'{v:.6f}')
        sys.exit(0)
except (ValueError, TypeError):
    pass

# Method 2: format/container duration
fmt_dur = ffprobe(
    '-show_entries', 'format=duration',
    '-of', 'default=noprint_wrappers=1:nokey=1'
)
try:
    v = float(fmt_dur)
    if v > 1:
        print(f'{v:.6f}')
        sys.exit(0)
except (ValueError, TypeError):
    pass

# Method 3: packet count × frame period
print(f'  [NOTE] Counting packets for duration (stream/format headers unreliable)...', file=sys.stderr)
fps_raw = ffprobe(
    '-select_streams', 'v:0',
    '-show_entries', 'stream=r_frame_rate',
    '-of', 'default=noprint_wrappers=1:nokey=1'
)
packets = ffprobe(
    '-select_streams', 'v:0',
    '-count_packets',
    '-show_entries', 'stream=nb_read_packets',
    '-of', 'default=noprint_wrappers=1:nokey=1'
)
try:
    n, d = fps_raw.split('/')
    fps = int(n) / int(d)
    dur = int(packets) / fps
    print(f'{dur:.6f}')
    sys.exit(0)
except Exception as e:
    print(f'[ERROR] Could not determine duration of: {file}: {e}', file=sys.stderr)
    sys.exit(1)
PYEOF
}

# ==============================================================================
# ALIGN MODE
# ==============================================================================
if [ "$ALIGN_MODE" = true ]; then
    N_FRAMES="${NUM_FRAMES:-20}"   # default 20 frames for alignment
    ALIGN_LEFT_SECS=$(parse_time "$TIME_STR")
    ALIGN_RIGHT_SECS=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${ALIGN_LEFT_SECS}" "${OFFSET}")

    echo ""
    echo "=== Align Mode (blink_survey.sh v${SCRIPT_VERSION}) ==="
    echo ""
    echo "  Left:    $LEFT_INPUT"
    echo "  Right:   $RIGHT_INPUT"
    echo "  Time:    $TIME_STR"
    echo "  LEFT timeline:  ${TIME_STR}"
    echo "  RIGHT timeline: ${ALIGN_RIGHT_SECS}s"
    echo "  Difference (LEFT - RIGHT): ${OFFSET}s"
    echo "  Frames:  $N_FRAMES pairs, every frame (-r 1)"
    echo "  Output:  $OUTPUT_DIR"
    echo ""
    echo "  After opening the HTML:"
    echo "    1. Switch to Diff mode (D key)"
    echo "    2. Use nudge (,/.) to minimise visible difference"
    echo "    3. Click 'Save Offset' to download alignment.json"
    echo "    4. Move alignment.json to $OUTPUT_DIR/ for use with survey mode"
    echo ""

    ALIGN_SUBDIR="${OUTPUT_DIR}/align_$(date +%H%M%S)"

    "$BLINK_SCRIPT" \
        -t "$TIME_STR" \
        -o "$OFFSET" \
        -r 1 \
        -n "$N_FRAMES" \
        -d "$ALIGN_SUBDIR" \
        -l "$LEFT_LABEL" \
        -L "$RIGHT_LABEL" \
        -j "$OUTPUT_DIR" \
        "$LEFT_INPUT" \
        "$RIGHT_INPUT"

    # Write alignment.json now with the initial offset so survey mode can
    # proceed immediately.  If the user nudges in the browser and clicks
    # Save Offset, the downloaded file overwrites this one with the
    # nudge-corrected value.
    ALIGN_JSON="${OUTPUT_DIR}/alignment.json"
    # Every value is an argument, none is source. Labels and paths are
    # arbitrary text on purpose -- a label reaches this through -l and a path
    # through the command line, and both may legitimately hold an apostrophe,
    # a backslash or a newline. Pasted into the program, "Grandma's birthday"
    # ended the string literal and the run died with a SyntaxError before any
    # alignment record was written; a crafted label executed instead.
    # OFFSET is validated at parse time by require_number, so float() here
    # cannot raise on a value that reached this point.
    python3 -c '
import datetime, json, sys
left_file, right_file, offset, left_label, right_label, out = sys.argv[1:7]
data = {
    "left_file":   left_file,
    "right_file":  right_file,
    "offset":      float(offset),
    "left_label":  left_label,
    "right_label": right_label,
    "aligned_at":  datetime.datetime.now().isoformat(timespec="seconds"),
    "aligned_by":  "blink_survey.sh align mode (initial offset \u2014 overwrite with Save Offset if nudged)",
}
with open(out, "w") as handle:
    json.dump(data, handle, indent=2)
print("  Written: " + out)
' "$LEFT_ABS" "$RIGHT_ABS" "$OFFSET" "$LEFT_LABEL" "$RIGHT_LABEL" "$ALIGN_JSON"

    echo ""
    echo "=== Align mode complete ==="
    echo ""
    echo "  Open in browser:  open ${ALIGN_SUBDIR}/index.html"
    echo "  After saving offset, run survey mode:"
    echo "    $0 -f ${OUTPUT_DIR}/alignment.json \\"
    echo "      \"$LEFT_INPUT\" \\"
    echo "      \"$RIGHT_INPUT\""
    echo ""
    exit 0
fi

# ==============================================================================
# SURVEY MODE
# ==============================================================================
N_FRAMES="${NUM_FRAMES:-10}"   # default 10 frames per survey scene

echo ""
echo "=== Survey Mode (blink_survey.sh v${SCRIPT_VERSION}) ==="
echo ""
echo "  Left:     $LEFT_INPUT  [$LEFT_LABEL]"
echo "  Right:    $RIGHT_INPUT  [$RIGHT_LABEL]"
echo "  Difference (LEFT - RIGHT): ${OFFSET}s"
echo "  Interval: ${INTERVAL_MIN} min"
echo "  Output:   $OUTPUT_DIR"
echo ""

# Probe left file duration to determine survey window
LEFT_DURATION=$(probe_duration "$LEFT_INPUT")
echo "  Left file duration: ${LEFT_DURATION}s"

# Resolve start/end of survey window
if [ -n "$START_STR" ]; then
    SURVEY_START=$(parse_time "$START_STR")
else
    SURVEY_START="0"
fi
if [ -n "$END_STR" ]; then
    SURVEY_END=$(parse_time "$END_STR")
else
    SURVEY_END="$LEFT_DURATION"
fi

# Clamp end to actual duration
SURVEY_END=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(min(num(sys.argv[1]), num(sys.argv[2])))' "${SURVEY_END}" "${LEFT_DURATION}")

echo "  Survey window: ${SURVEY_START}s – ${SURVEY_END}s"

INTERVAL_SECS=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(num(sys.argv[1]) * 60)' "${INTERVAL_MIN}")

# Build list of sample times (left-file seconds)
SCENE_COUNT=$(python3 -c "
import sys
start = float(sys.argv[1])
end   = float(sys.argv[2])
step  = float(sys.argv[3])
t = start
n = 0
while t <= end:
    n += 1
    t += step
if (end - (start + (n-1)*step)) > step * 0.5:
    n += 1
print(n)
" "${SURVEY_START}" "${SURVEY_END}" "${INTERVAL_SECS}")
echo "  Scenes:   $SCENE_COUNT"
echo ""

# ------------------------------------------------------------------------------
# Write sample times to a temp file before looping.
# Using a process substitution < <(python3 ...) causes blink_compare.sh to
# drain the remaining lines from the pipe on each iteration (it reads stdin
# internally), so only the first value is ever seen by the loop.
# A temp file is immune to this — each iteration reads sequentially by
# file position, unaffected by anything blink_compare.sh does with stdin.
# ------------------------------------------------------------------------------
SAMPLE_FILE=$(mktemp "$SURVEY_RUN/work/samples_XXXXXX.txt")
trap 'rm -f "$SAMPLE_FILE"; rmdir "$SURVEY_RUN/work" 2>/dev/null || true' EXIT

python3 -c "
import sys
start    = float(sys.argv[1])
end      = float(sys.argv[2])
step     = float(sys.argv[3])
# Default start: 60s in (skips tape leader / calibration signal).
# Only apply the default when the user has not explicitly set -s.
if start == 0:
    start = min(60.0, end)
# Keep samples at least 60s from the file end so the last scene has
# real content rather than tape run-out.
safe_end = end - 60.0
if safe_end < start:
    safe_end = start
t = start
times = []
while t <= safe_end:
    times.append(t)
    t += step
# Include the safe end if the last step lands more than half an interval short
if times and (safe_end - times[-1]) > step * 0.5:
    times.append(safe_end)
for v in times:
    print(f'{v:.3f}')
" "${SURVEY_START}" "${SURVEY_END}" "${INTERVAL_SECS}" > "$SAMPLE_FILE"

SCENE_TIMES=()
SCENE_DIRS=()
SCENE_NUM=0

# Open the sample file on fd 3 so the loop is immune to anything
# blink_compare.sh does with stdin (fd 0) — including redirecting or
# closing it via its own heredocs and set -euo pipefail interactions.
while IFS= read -r -u3 L_TIME; do
    SCENE_NUM=$((SCENE_NUM + 1))

    # Guard against empty or malformed L_TIME
    R_TIME=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${L_TIME}" "${OFFSET}")

    # Directory-safe timestamp token
    L_MMSS=$(python3 -c "
import sys
t = int(float(sys.argv[1]))
print(f'{t//3600:02d}h{(t%3600)//60:02d}m{t%60:02d}s' if t >= 3600 else f'{t//60:02d}m{t%60:02d}s')
" "${L_TIME}")

    # hh:mm:ss.sss form for blink_compare.sh -t (unambiguous, no float edge cases)
    BLINK_TIME=$(python3 -c "
import sys
t = float(sys.argv[1])
h = int(t // 3600)
m = int((t % 3600) // 60)
s = t % 60
print(f'{h:02d}:{m:02d}:{s:06.3f}')
" "${L_TIME}")

    SCENE_DIR="${OUTPUT_DIR}/scene_$(printf '%03d' $SCENE_NUM)_${L_MMSS}"
    echo "--- Scene ${SCENE_NUM}/${SCENE_COUNT}: left=${L_TIME}s (${L_MMSS}) blink_t=${BLINK_TIME}  right=${R_TIME}s ---"

    # Continue on failure — a single bad scene (e.g. seek past EOF) should
    # not abort the entire survey.  The scene directory will be absent or
    # empty and the index will show a broken thumbnail, which is recoverable.
    "$BLINK_SCRIPT" \
        -t "$BLINK_TIME" \
        -o "$OFFSET" \
        -r 1 \
        -n "$N_FRAMES" \
        -d "$SCENE_DIR" \
        -l "$LEFT_LABEL" \
        -L "$RIGHT_LABEL" \
        -j "$OUTPUT_DIR" \
        "$LEFT_INPUT" \
        "$RIGHT_INPUT" || echo "  [WARNING] Scene ${SCENE_NUM} failed, continuing."

    SCENE_TIMES+=("$L_TIME")
    SCENE_DIRS+=("$SCENE_DIR")

done 3< "$SAMPLE_FILE"

echo ""
echo "--- Generating master index ---"

# ------------------------------------------------------------------------------
# Build master index.html
#
# Each row shows:
#   - Scene number and timestamp
#   - Left thumbnail (frame_0001.jpg extracted by blink_compare.sh)
#   - Right thumbnail (frame_0001.jpg)
#   - Link to the scene's blink comparator
# ------------------------------------------------------------------------------
INDEX_FILE="${OUTPUT_DIR}/index.html"

# Open the heredoc for the static header portion
cat > "$INDEX_FILE" << IDXEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Survey — ${LEFT_LABEL} vs ${RIGHT_LABEL}</title>
<style>
  @import url('https://fonts.googleapis.com/css2?family=Share+Tech+Mono&family=Barlow:wght@300;500;700&display=swap');

  :root {
    --bg:        #0a0c0f;
    --panel:     #111418;
    --border:    #1e2530;
    --accent:    #00e5ff;
    --accent2:   #ff6b35;
    --text:      #c8d4e0;
    --dim:       #4a5568;
    --left-col:  #ffd166;
    --right-col: #06d6a0;
  }

  * { box-sizing: border-box; margin: 0; padding: 0; }

  body {
    background: var(--bg);
    color: var(--text);
    font-family: 'Barlow', sans-serif;
    font-weight: 300;
    min-height: 100vh;
    padding: 24px 16px;
  }

  h1 {
    font-family: 'Share Tech Mono', monospace;
    font-size: 13px;
    letter-spacing: 0.15em;
    text-transform: uppercase;
    color: var(--accent);
    margin-bottom: 6px;
  }

  .subtitle {
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    color: var(--dim);
    margin-bottom: 24px;
  }

  /* Grid of scene cards */
  .scene-grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(340px, 1fr));
    gap: 16px;
    max-width: 1600px;
  }

  .scene-card {
    background: var(--panel);
    border: 1px solid var(--border);
    padding: 12px;
    display: flex;
    flex-direction: column;
    gap: 8px;
    transition: border-color 0.15s;
  }

  .scene-card:hover { border-color: var(--accent); }

  .scene-header {
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    color: var(--accent);
    letter-spacing: 0.1em;
  }

  /* Side-by-side thumbnail pair */
  .thumb-pair {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 4px;
  }

  .thumb-wrap {
    display: flex;
    flex-direction: column;
    gap: 3px;
  }

  .thumb-wrap img {
    width: 100%;
    aspect-ratio: 4/3;
    object-fit: cover;
    display: block;
    border: 1px solid var(--border);
  }

  .thumb-label {
    font-family: 'Share Tech Mono', monospace;
    font-size: 9px;
    letter-spacing: 0.08em;
    text-transform: uppercase;
    text-align: center;
  }

  .scene-link {
    display: block;
    text-align: center;
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    letter-spacing: 0.08em;
    color: var(--accent);
    text-decoration: none;
    border: 1px solid var(--border);
    padding: 6px;
    transition: background 0.15s, border-color 0.15s;
  }

  .scene-link:hover {
    background: var(--accent);
    border-color: var(--accent);
    color: #000;
  }
</style>
</head>
<body>

<h1>⬡ VCR Capture Survey</h1>
<div class="subtitle">
  <span style="color:var(--left-col)">${LEFT_LABEL}</span>
  <span style="color:var(--dim)"> ↔ </span>
  <span style="color:var(--right-col)">${RIGHT_LABEL}</span>
  <span style="color:var(--dim)"> · LEFT−RIGHT ${OFFSET}s · ${SCENE_COUNT} scenes · every ${INTERVAL_MIN} min · blink_survey.sh v${SCRIPT_VERSION}</span>
</div>

<div class="scene-grid">
IDXEOF

# Append one card per scene
for i in "${!SCENE_DIRS[@]}"; do
    SDIR="${SCENE_DIRS[$i]}"
    STIME="${SCENE_TIMES[$i]}"
    SNUM=$((i + 1))

    # Format timestamp for display
    SMMSS=$(python3 -c "
import sys
t = int(float(sys.argv[1]))
print(f'{t//3600}:{(t%3600)//60:02d}:{t%60:02d}' if t >= 3600 else f'{t//60}:{t%60:02d}')
" "${STIME}")

    # Relative path from index.html to the scene directory
    SREL=$(basename "$SDIR")

    # Thumbnail paths — blink_compare.sh always names them frame_0001.jpg
    LEFT_THUMB="${SREL}/frames_left/frame_0001.jpg"
    RIGHT_THUMB="${SREL}/frames_right/frame_0001.jpg"

    cat >> "$INDEX_FILE" << CARDEOF
  <div class="scene-card">
    <div class="scene-header">Scene ${SNUM} — ${SMMSS}</div>
    <div class="thumb-pair">
      <div class="thumb-wrap">
        <img src="${LEFT_THUMB}" alt="Left frame at ${SMMSS}" loading="lazy">
        <div class="thumb-label" style="color:var(--left-col)">${LEFT_LABEL}</div>
      </div>
      <div class="thumb-wrap">
        <img src="${RIGHT_THUMB}" alt="Right frame at ${SMMSS}" loading="lazy">
        <div class="thumb-label" style="color:var(--right-col)">${RIGHT_LABEL}</div>
      </div>
    </div>
    <a class="scene-link" href="${SREL}/index.html">Open Blink Comparator →</a>
  </div>
CARDEOF
done

# Close the HTML
cat >> "$INDEX_FILE" << IDXEOF2
</div>
</body>
</html>
IDXEOF2

# ==============================================================================
# Done
# ==============================================================================
echo "  Done."
echo ""
echo "=== Survey complete ==="
echo ""
echo "  Output directory: $OUTPUT_DIR/"
echo "  Master index:     open ${INDEX_FILE}"
echo ""
echo "  Each scene has its own blink comparator.  If you adjust the offset in"
echo "  any scene and click 'Save Offset', alignment.json will be updated in:"
echo "  ${OUTPUT_DIR}/alignment.json"
echo ""
echo "  To re-run the survey with the saved offset:"
echo "    $0 -f ${OUTPUT_DIR}/alignment.json \\"
echo "      \"$LEFT_INPUT\" \\"
echo "      \"$RIGHT_INPUT\""
echo ""
run_record_artifact "$SURVEY_RUN" "$OUTPUT_DIR" || exit 1
run_manifest_finish "$SURVEY_RUN" || exit 1

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
