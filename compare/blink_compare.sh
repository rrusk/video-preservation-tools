#!/bin/bash
# ==============================================================================
# Script Name: blink_compare.sh
# Description: Extracts aligned frames from two video files and generates
#              an interactive HTML blink comparator for quality comparison.
#
# The HTML viewer lets you:
#   - Step through frame pairs with arrow keys or buttons
#   - Toggle blink mode (auto-alternates between old/new at adjustable speed)
#   - Manually flip between old and new with spacebar
#   - See both frames side-by-side or overlaid
#   - Zoom into regions of interest
#   - Save the nudge-adjusted offset as alignment.json (when -j is given)
#
# Usage:
#   ./blink_compare.sh [OPTIONS] <file_left> <file_right>
#
# Options:
#   -t TIME      Time in the LEFT video (default: 0)
#   -o SECONDS   Timeline difference: LEFT_TIME - RIGHT_TIME (default: 0)
#   -n FRAMES    Number of frame pairs to extract (default: 30)
#   -r EVERY     Extract every Nth frame (default: 15, ~0.5s apart at 29.97fps)
#   -d DIR       Output directory (default: blink_YYYYMMDD_HHMM)
#   -l LABEL     Label for left file  (default: filename stem)
#   -L LABEL     Label for right file (default: filename stem)
#   -j DIR       Inject a "Save Offset" button. The browser downloads
#                alignment.json (normally to ~/Downloads); DIR is recorded as
#                survey_dir in the JSON but cannot control the download path.
#
# RIGHT_TIME = LEFT_TIME - DIFFERENCE.  The viewer displays both timestamps.
#
# Examples:
#   Compare LEFT 24:52.000 with RIGHT 24:44.042 (difference +7.958s):
#     ./blink_compare.sh -t 24:52 -o 7.958 -n 30 old.mkv new.mkv
#
#   Extract every 30th frame with custom labels:
#     ./blink_compare.sh -t 1:02:15 -o 7.958 -n 20 -r 30 -l "S-Video" -L "DV-FireWire" old.mkv new.mkv
#
#   Align mode (called by blink_survey.sh): inject Save Offset button:
#     ./blink_compare.sh -t 5:00 -o 7.958 -r 1 -n 60 -j /path/to/survey old.mkv new.mkv
# ==============================================================================
{
main() {
ORIGINAL_ARGS=("$@")
set -euo pipefail

VERSION="1.0.0"

TIME_STR="0"
OFFSET="0"
NUM_FRAMES=30
EVERY_N=15
OUTPUT_DIR=""
LEFT_LABEL_OVERRIDE=""
RIGHT_LABEL_OVERRIDE=""
SAVE_OFFSET_DIR=""      # -j: directory where alignment.json should be downloaded

usage() {
    cat <<'EOF'
Usage:
  blink_compare.sh [OPTIONS] LEFT RIGHT

Description:
  Extract aligned frame pairs and create an interactive HTML blink comparator.
  The timeline difference is LEFT_TIME minus RIGHT_TIME.

Arguments:
  LEFT                  Video represented by the left view and timestamp.
  RIGHT                 Video represented by the right view and timestamp.

Options:
  -t TIME               Event time in LEFT (default: 0).
  -o SECONDS            LEFT event time minus RIGHT event time (default: 0).
  -n FRAMES             Frame pairs to extract (default: 30).
  -r EVERY              Extract every Nth frame (default: 15).
  -d DIR                Output directory (default: timestamped blink directory).
  -l LABEL              Left-view label.
  -L LABEL              Right-view label.
  -j DIR                Add Save Offset; record DIR in downloaded JSON.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Examples:
  blink_compare.sh left.mkv right.mkv
  blink_compare.sh -t 24:52 -o 7.958 old.mkv new.mkv
  blink_compare.sh -t 5:00 -o 7.958 -r 1 -n 60 -j SESSION left.dv right.dv

Dependencies:
  ffmpeg, ffprobe, python3, and xdg-open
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

# Refuses a command-line number before it can reach an interpreter. Every
# numeric option below was demonstrated executing a payload: the value was
# pasted straight into a `python3 -c` program, so `-o`, `-n` and `-r` each ran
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

while getopts ":t:o:n:r:d:l:L:j:h" opt; do
    case $opt in
        t) TIME_STR="$OPTARG" ;;
        o) require_number -o "$OPTARG" signed; OFFSET="$OPTARG" ;;
        n) require_number -n "$OPTARG" positive-integer; NUM_FRAMES="$OPTARG" ;;
        r) require_number -r "$OPTARG" positive-integer; EVERY_N="$OPTARG" ;;
        d) OUTPUT_DIR="$OPTARG" ;;
        l) LEFT_LABEL_OVERRIDE="$OPTARG" ;;
        L) RIGHT_LABEL_OVERRIDE="$OPTARG" ;;
        j) SAVE_OFFSET_DIR="$OPTARG" ;;
        h) usage; exit 0 ;;
        :) usage_error "-$OPTARG requires a value" ;;
        \?) usage_error "unknown option: -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))

[[ "$#" -eq 2 ]] || usage_error "exactly two input files are required"

# Parse time string to seconds (accepts mm:ss, hh:mm:ss, or raw seconds)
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

L_START=$(parse_time "$TIME_STR")
R_START=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 6))' "${L_START}" "${OFFSET}")

# Guard: neither alignment start time may be negative.
#
#   L_START = -t argument (left-file time of the alignment point)
#   R_START = L_START - OFFSET  (right-file time of the same moment)
#
# A negative L_START means -t was given a negative value.
# A negative R_START means OFFSET > L_START: the matching event's calculated
# RIGHT timestamp would be before the beginning of the right file.
#
# Both cases are caught here before any file I/O is attempted.  The silent
# max(0) clamp in L/R_START_EXTRACT further below would otherwise mask the
# problem and produce frames from the wrong position.
#
# The most common cause of a negative R_START is reversed video order; the
# fix is to swap the two input files and negate the offset.
if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)' "${L_START}"; then
    echo ""
    echo "[ERROR] Left alignment time is negative: ${L_START}s  (-t ${TIME_STR})"
    echo "        -t must be a non-negative time within the left video."
    echo ""
    exit 1
fi

if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)' "${R_START}"; then
    echo ""
    echo "[ERROR] The right video's alignment point is before its beginning."
    echo "        Left alignment time : ${L_START}s  (-t ${TIME_STR})"
    echo "        Offset              : ${OFFSET}s   (-o)"
    echo "        Right start time    : ${R_START}s  (= left_time - offset)"
    echo ""
    echo "        The right video would need to start at ${R_START}s, which is"
    echo "        before frame 0.  Try reversing the video order and negating"
    echo "        the offset, e.g.:"
    echo "          $0 -t ${TIME_STR} -o $(python3 -c 'import sys; print(-float(sys.argv[1]))' "${OFFSET}") ... right_file left_file"
    echo ""
    exit 1
fi

LEFT_INPUT="$1"
RIGHT_INPUT="$2"

if [ ! -f "$LEFT_INPUT" ]; then echo "[ERROR] File not found: $LEFT_INPUT"; exit 1; fi
if [ ! -f "$RIGHT_INPUT" ]; then echo "[ERROR] File not found: $RIGHT_INPUT"; exit 1; fi

# Reject seeks beyond either input before ffmpeg silently produces no frames.
LEFT_DURATION=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$LEFT_INPUT" 2>/dev/null)
RIGHT_DURATION=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$RIGHT_INPUT" 2>/dev/null)
python3 - "$L_START" "$LEFT_DURATION" "$R_START" "$RIGHT_DURATION" <<'PY'
import sys
lt, ld, rt, rd = map(float, sys.argv[1:])
errors = []
if lt >= ld:
    errors.append(f"left alignment time {lt:.6f}s is outside the {ld:.6f}s input")
if rt >= rd:
    errors.append(f"right alignment time {rt:.6f}s is outside the {rd:.6f}s input")
if errors:
    raise SystemExit("[ERROR] " + "\n[ERROR] ".join(errors))
PY

# Resolve absolute paths so alignment.json contains unambiguous references
LEFT_ABS=$(cd "$(dirname -- "$LEFT_INPUT")" && pwd)/$(basename -- "$LEFT_INPUT")
RIGHT_ABS=$(cd "$(dirname -- "$RIGHT_INPUT")" && pwd)/$(basename -- "$RIGHT_INPUT")

# Labels
get_label() { basename -- "$1" | sed 's/\.[^.]*$//'; }
LEFT_LABEL="${LEFT_LABEL_OVERRIDE:-$(get_label "$LEFT_INPUT")}"
RIGHT_LABEL="${RIGHT_LABEL_OVERRIDE:-$(get_label "$RIGHT_INPUT")}"

# Output directory
if [ -z "$OUTPUT_DIR" ]; then
    source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
    run_start comparison blink "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
    run_manifest_set "$RUN_DIR" sources "$(run_json_array "$LEFT_INPUT" "$RIGHT_INPUT")" || exit 1
    OUTPUT_DIR="$RUN_DIR/artifacts"
fi
[[ ! -e "$OUTPUT_DIR" ]] || {
    echo "[ERROR] Output path already exists; choose a new -d directory: $OUTPUT_DIR" >&2
    exit 1
}
mkdir -p "$OUTPUT_DIR/frames_left"
mkdir -p "$OUTPUT_DIR/frames_right"

# ==============================================================================
# Probe frame rate and dimensions from the actual input files.
# Works with any container ffprobe supports: mp4, mkv, avi, mov, etc.
# Differing frame rates are reconciled below by sampling both at one rate.
# ==============================================================================
probe_video() {
    local FILE="$1"
    local SIDE="$2"

    # Query each field separately to avoid ffprobe output ordering ambiguity
    local FPS_RAW WIDTH HEIGHT
    FPS_RAW=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=r_frame_rate \
        -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null)
    WIDTH=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width \
        -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null)
    HEIGHT=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=height \
        -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null)

    if [ -z "$FPS_RAW" ] || [ -z "$WIDTH" ] || [ -z "$HEIGHT" ]; then
        echo "[ERROR] ffprobe could not read video stream from ${SIDE} file: $FILE" >&2
        echo "        fps='${FPS_RAW}' width='${WIDTH}' height='${HEIGHT}'" >&2
        exit 1
    fi

    echo "${FPS_RAW} ${WIDTH} ${HEIGHT}"
}

echo ""
echo "--- Probing input files ---"

LEFT_INFO=$(probe_video  "$LEFT_INPUT"  "left")
RIGHT_INFO=$(probe_video "$RIGHT_INPUT" "right")

LEFT_FPS_RAW=$(echo  "$LEFT_INFO"  | awk '{print $1}')
LEFT_WIDTH=$(echo    "$LEFT_INFO"  | awk '{print $2}')
LEFT_HEIGHT=$(echo   "$LEFT_INFO"  | awk '{print $3}')

RIGHT_FPS_RAW=$(echo "$RIGHT_INFO" | awk '{print $1}')
RIGHT_WIDTH=$(echo   "$RIGHT_INFO" | awk '{print $2}')
RIGHT_HEIGHT=$(echo  "$RIGHT_INFO" | awk '{print $3}')

# Convert fps fraction to float for duration math
fps_to_float() {
    # The fraction arrives as an argument, not as program text.
    python3 -c "
import sys
n, d = sys.argv[1].split('/')
print(f'{int(n)/int(d):.6f}')" "$1"
}

LEFT_FPS=$(fps_to_float  "$LEFT_FPS_RAW")
RIGHT_FPS=$(fps_to_float "$RIGHT_FPS_RAW")

echo "  Left:  ${LEFT_WIDTH}x${LEFT_HEIGHT} @ ${LEFT_FPS_RAW} (${LEFT_FPS} fps)"
echo "  Right: ${RIGHT_WIDTH}x${RIGHT_HEIGHT} @ ${RIGHT_FPS_RAW} (${RIGHT_FPS} fps)"

# Both strips are sampled at ONE frame rate, so that pair i on each side is
# the same elapsed time from its strip start and a nudge of one pair is one
# period of that rate on both.  Sampling each side at its own rate would
# make the pairs drift apart by the period difference at every step -- the
# strips would not even span the same time, and the alignment point would
# sit at a different pair on each -- so any offset read off them would
# depend on which pair was being looked at.  When the rates differ the
# higher one is used: the slower side repeats each frame, and the nudge
# keeps the finer resolution.
# Written with double-quoted Python literals so the program can be wrapped in
# single shell quotes. The converter that rewrote the rest of this file
# deliberately refused these two rather than emit an apostrophe inside a
# single-quoted string, which would have ended the string and handed the
# remainder to the shell.
FPS_MATCH=$(python3 -c 'import sys; print("yes" if abs(float(sys.argv[1]) - float(sys.argv[2])) < 0.01 else "no")' \
    "$LEFT_FPS" "$RIGHT_FPS")
if [ "$FPS_MATCH" = "yes" ]; then
    FPS_RAW="$LEFT_FPS_RAW"
    FPS="$LEFT_FPS"
else
    if python3 -c 'import sys; raise SystemExit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' \
        "$LEFT_FPS" "$RIGHT_FPS"; then
        FPS_RAW="$LEFT_FPS_RAW"; FPS="$LEFT_FPS"; SLOWER="right"
    else
        FPS_RAW="$RIGHT_FPS_RAW"; FPS="$RIGHT_FPS"; SLOWER="left"
    fi
    echo ""
    echo "[NOTE] Frame rates differ: left=${LEFT_FPS_RAW}, right=${RIGHT_FPS_RAW}."
    echo "       Both strips are sampled at ${FPS_RAW} (${FPS} fps); the ${SLOWER} side"
    echo "       repeats each of its frames, and one nudge is one period of that rate."
fi

# Frame period in seconds (used in JS for nudge display)
FRAME_PERIOD=$(python3 -c 'import sys; print(f"{1.0 / float(sys.argv[1]):.6f}")' "$FPS")

# Use left file's dimensions as the canonical display size.
# If the files differ in size, ffmpeg will scale both to match during extraction.
VID_WIDTH="$LEFT_WIDTH"
VID_HEIGHT="$LEFT_HEIGHT"

# ==============================================================================
# Frame Extraction
# ==============================================================================
# We extract NUM_FRAMES from each side, but start HALF_FRAMES earlier than the
# requested alignment point so that the point lands in the centre of the strip.
# This gives equal nudge room in both directions before hitting the limit.
HALF_FRAMES=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(num(sys.argv[1]) // 2)' "${NUM_FRAMES}")
TARGET_SEEK_PREROLL=15
HALF_WINDOW_SECS=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(num(sys.argv[1]) * num(sys.argv[2]) / num(sys.argv[3]))' "${HALF_FRAMES}" "${EVERY_N}" "${FPS}")
if python3 - "$HALF_WINDOW_SECS" "$TARGET_SEEK_PREROLL" <<'PY'
import sys
raise SystemExit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)
PY
then
    echo "[ERROR] Blink half-window ${HALF_WINDOW_SECS}s exceeds the fixed ${TARGET_SEEK_PREROLL}s target preroll." >&2
    echo "        Reduce --frames/-n or --every/-r; otherwise ffmpeg would receive" >&2
    echo "        a negative output-side -ss and silently label the wrong frame as" >&2
    echo "        the alignment target (the same silent-seek hazard guarded above)." >&2
    exit 1
fi

# The centre pair is the frame nearest each requested time, by the files' own
# timestamps. The requested times fall between frames, on two different
# frame grids, so the pair actually shown can be up to a frame from -o; the
# offset the page saves is the pair's own, or a match made by eye would be
# recorded up to a frame wrong. Times are from each file's start (its
# format start_time), as -t is.
nearest_frame_time() {  # FILE TIME -> the time of the frame nearest TIME, or nothing
    python3 - "$1" "$2" <<'PY'
import subprocess, sys
path, t = sys.argv[1], float(sys.argv[2])
def probe(args):
    return subprocess.run(["ffprobe", "-v", "error"] + args + [path], capture_output=True, text=True).stdout
start = probe(["-show_entries", "format=start_time", "-of", "csv=p=0"]).strip()
start = float(start) if start not in ("", "N/A") else 0.0
out = probe(["-select_streams", "v:0", "-read_intervals", f"{max(0.0, start + t - 1.0)}%{start + t + 1.0}",
             "-show_entries", "frame=best_effort_timestamp_time", "-of", "default=nw=1:nk=1"])
times = [float(x) - start for x in out.split() if x.strip() not in ("", "N/A")]
if times:
    print(f"{min(times, key=lambda x: abs(x - t)):.6f}")
PY
}
L_FRAME=$(nearest_frame_time "$LEFT_INPUT" "$L_START")
R_FRAME=$(nearest_frame_time "$RIGHT_INPUT" "$R_START")
if [[ -z "$L_FRAME" || -z "$R_FRAME" ]]; then
    echo "[WARN] Could not read the frame timestamps near the alignment point; the centre" >&2
    echo "       pair is taken at the requested times and Save Offset records -o itself," >&2
    echo "       which can be up to a frame from the pair shown." >&2
    L_FRAME="$L_START"; R_FRAME="$R_START"
fi
PAIR_OFFSET=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${L_FRAME}" "${R_FRAME}")

# Near the start of a file there are fewer than HALF_FRAMES frames before its
# centre frame. Both strips then start as many frames before their centre as
# the shorter side has, the same number on each side, so frame HALF_FRAMES of
# each is still the centre pair; clamping one strip at the file's start alone
# would slide it against the other, and nudge 0 would show two moments apart.
HALF_FRAMES=$(python3 -c 'import sys; h, e, f = int(float(sys.argv[1])), int(sys.argv[2]), float(sys.argv[3]); print(max(0, min([h] + [round(float(t) * f) // e for t in sys.argv[4:]])))' \
    "${HALF_FRAMES}" "${EVERY_N}" "${FPS}" "${L_FRAME}" "${R_FRAME}")

# Back up the extraction start by HALF_FRAMES * EVERY_N source frames, and half
# a frame more: ffmpeg keeps the first frame at or after the start, so the
# strip then begins on the frame HALF_FRAMES before the centre frame found
# above rather than on the one after it. Clamped to zero so we never seek
# before the beginning of the file.
L_START_EXTRACT=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(max(0.0, round(num(sys.argv[1]) - (num(sys.argv[2]) * num(sys.argv[3]) + 0.5) / num(sys.argv[4]), 6)))' "${L_FRAME}" "${HALF_FRAMES}" "${EVERY_N}" "${FPS}")
R_START_EXTRACT=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(max(0.0, round(num(sys.argv[1]) - (num(sys.argv[2]) * num(sys.argv[3]) + 0.5) / num(sys.argv[4]), 6)))' "${R_FRAME}" "${HALF_FRAMES}" "${EVERY_N}" "${FPS}")

# Input-side -ss alone can make MPEG program-stream demuxers select the GOP
# after the requested timestamp. More subtly, seeking at the *start of the
# extracted strip* made the frame labelled as ALIGN_SECS depend on NUM_FRAMES:
# a 600-frame comparison decoded about 10 seconds before its centre while a
# 120-frame comparison decoded about 2 seconds before it, and the nominally
# identical centre differed by three frames in a real DVD capture.
#
# Anchor demux seeking to the alignment target itself, always 15 seconds early,
# then decode/discard up to the requested strip start. The target therefore has
# the same decoder history regardless of browser window length. DV is
# intra-frame, but using the same form on both sides keeps extraction symmetric.
L_INPUT_SEEK=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(max(0.0, round(num(sys.argv[1]) - num(sys.argv[2]), 6)))' "${L_FRAME}" "${TARGET_SEEK_PREROLL}")
R_INPUT_SEEK=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(max(0.0, round(num(sys.argv[1]) - num(sys.argv[2]), 6)))' "${R_FRAME}" "${TARGET_SEEK_PREROLL}")
L_DECODE_FORWARD=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 6))' "${L_START_EXTRACT}" "${L_INPUT_SEEK}")
R_DECODE_FORWARD=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 6))' "${R_START_EXTRACT}" "${R_INPUT_SEEK}")

# Duration needed: enough frames to select NUM_FRAMES after skipping EVERY_N
DURATION=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) * num(sys.argv[2]) / num(sys.argv[3]) + 2, 1))' "${NUM_FRAMES}" "${EVERY_N}" "${FPS}")

echo ""
echo "=== Blink Comparator Frame Extraction ==="
echo ""
echo "  Left:   $LEFT_INPUT  (from ${L_START_EXTRACT}s, alignment point at ${L_START}s, centre frame ${L_FRAME}s)"
echo "  Right:  $RIGHT_INPUT  (from ${R_START_EXTRACT}s, alignment point at ${R_START}s, centre frame ${R_FRAME}s)"
echo "  Centre pair offset: ${PAIR_OFFSET}s (requested ${OFFSET}s); Save Offset measures nudges from it"
echo "  Frames: ${NUM_FRAMES} pairs, every ${EVERY_N}th frame (centred on alignment point)"
echo "  Output: $OUTPUT_DIR"
echo ""

# With one frame rate on both sides, each strip is cut by the files' own
# timestamps (-copyts, a select on the source time, no resampling) and every
# frame's source time is logged, so the centre pair's offset is read, not
# predicted: a recording break, a splice or an irregular timestamp cannot
# move a frame into the centre slot unnoticed. Differing rates still need
# the fps filter, which resamples; there the pair's offset is the prediction.
extract_strip() {  # INPUT CENTRE_TIME OUTDIR -> the source time of each extracted frame, one per line
    python3 - "$1" "$2" "$3" "$HALF_FRAMES" "$EVERY_N" "$FPS" "$NUM_FRAMES" "$VID_WIDTH" "$VID_HEIGHT" \
        "$TARGET_SEEK_PREROLL" <<'PY'
import re, subprocess, sys
path, centre, out, half, every, fps, num, w, h, preroll = sys.argv[1:]
centre, half, every, fps, num, preroll = float(centre), int(half), int(every), float(fps), int(num), float(preroll)
st = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=start_time", "-of", "csv=p=0", path],
                    capture_output=True, text=True).stdout.strip()
st = float(st) if st not in ("", "N/A") else 0.0
first = centre - (half * every + 0.5) / fps          # half a frame early: the first frame at or after it
vf = (f"select='gte(t,{st + first:.6f})',select='not(mod(n,{every}))',"
      f"scale={w}:{h},setsar=1,showinfo")
r = subprocess.run(["ffmpeg", "-v", "info", "-ss", f"{max(0.0, centre - preroll):.6f}", "-copyts", "-i", path,
                    "-vf", vf, "-vsync", "vfr", "-frames:v", str(num), "-q:v", "2", f"{out}/frame_%04d.jpg"],
                   capture_output=True, text=True)
times = [float(t) - st for t in re.findall(r"pts_time:\s*(-?[0-9.]+)", r.stderr)][:num]
print("\n".join(f"{t:.6f}" for t in times))
PY
}

PAIR_MEASURED=no
if [ "$FPS_MATCH" = "yes" ]; then
    echo "--- Extracting LEFT frames ---"
    LEFT_TIMES=$(extract_strip "$LEFT_INPUT" "$L_FRAME" "$OUTPUT_DIR/frames_left")
    echo "  Done."
    echo "--- Extracting RIGHT frames ---"
    RIGHT_TIMES=$(extract_strip "$RIGHT_INPUT" "$R_FRAME" "$OUTPUT_DIR/frames_right")
    echo "  Done."
    L_CENTRE=$(sed -n "$((HALF_FRAMES + 1))p" <<<"$LEFT_TIMES")
    R_CENTRE=$(sed -n "$((HALF_FRAMES + 1))p" <<<"$RIGHT_TIMES")
    if [[ -n "$L_CENTRE" && -n "$R_CENTRE" ]]; then
        L_FRAME="$L_CENTRE"; R_FRAME="$R_CENTRE"; PAIR_MEASURED=yes
        PAIR_OFFSET=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${L_FRAME}" "${R_FRAME}")
    else
        echo "[WARN] The centre frames' timestamps were not logged; Save Offset uses the" >&2
        echo "       predicted centre pair, which can be up to a frame from the pair shown." >&2
    fi
else
    echo "--- Extracting LEFT frames ---"
    ffmpeg -ss "$L_INPUT_SEEK" -i "$LEFT_INPUT" -ss "$L_DECODE_FORWARD" -t "$DURATION" \
        -vf "scale=${VID_WIDTH}:${VID_HEIGHT},setsar=1,fps=${FPS_RAW},select=not(mod(n\,${EVERY_N}))" \
        -vsync vfr \
        -frames:v "$NUM_FRAMES" \
        -q:v 2 \
        "$OUTPUT_DIR/frames_left/frame_%04d.jpg" 2>/dev/null
    echo "  Done."

    echo "--- Extracting RIGHT frames ---"
    ffmpeg -ss "$R_INPUT_SEEK" -i "$RIGHT_INPUT" -ss "$R_DECODE_FORWARD" -t "$DURATION" \
        -vf "scale=${VID_WIDTH}:${VID_HEIGHT},setsar=1,fps=${FPS_RAW},select=not(mod(n\,${EVERY_N}))" \
        -vsync vfr \
        -frames:v "$NUM_FRAMES" \
        -q:v 2 \
        "$OUTPUT_DIR/frames_right/frame_%04d.jpg" 2>/dev/null
    echo "  Done."
fi
echo "  Centre pair: LEFT ${L_FRAME}s, RIGHT ${R_FRAME}s, offset ${PAIR_OFFSET}s ($( [ "$PAIR_MEASURED" = yes ] && echo "measured from the frames' own timestamps" || echo "predicted"))"

# Count actual extracted frames
LEFT_COUNT=$(find "$OUTPUT_DIR/frames_left" -maxdepth 1 -type f -name '*.jpg' -printf . | wc -c)
RIGHT_COUNT=$(find "$OUTPUT_DIR/frames_right" -maxdepth 1 -type f -name '*.jpg' -printf . | wc -c)
PAIR_COUNT=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(min(num(sys.argv[1]), num(sys.argv[2])))' "${LEFT_COUNT}" "${RIGHT_COUNT}")

echo ""
echo "  Extracted: $LEFT_COUNT left frames, $RIGHT_COUNT right frames, $PAIR_COUNT pairs"

if [ "$PAIR_COUNT" -eq 0 ]; then
    echo "[ERROR] No frames extracted. Check offsets and input files."
    exit 1
fi

# ==============================================================================
# HTML Generation
# ==============================================================================
echo ""
echo "--- Generating HTML comparator ---"

# Build JS arrays of frame filenames
LEFT_FRAMES=""
RIGHT_FRAMES=""
for i in $(seq 1 "$PAIR_COUNT"); do
    FNAME=$(printf "frame_%04d.jpg" "$i")
    printf -v LEFT_FRAMES '%s  '\''frames_left/%s'\'',\n' "$LEFT_FRAMES" "$FNAME"
    printf -v RIGHT_FRAMES '%s  '\''frames_right/%s'\'',\n' "$RIGHT_FRAMES" "$FNAME"
done

# ==============================================================================
# Save Offset button — only injected when -j DIR is given.
#
# The button is placed in its own ctrl-group alongside the nudge controls.
# When clicked, it packages the nudge-corrected offset plus file metadata into
# a JSON blob and triggers a browser download.  Because this runs from a
# file:// URL, we use URL.createObjectURL / revokeObjectURL rather than any
# server-side mechanism.
#
# The download filename is always "alignment.json".  The browser will save it
# to the user's Downloads folder by default; the UI note tells the user to
# move it to SAVE_OFFSET_DIR if needed, but blink_survey.sh also accepts
# -f PATH so the user can point it wherever the file lands.
# ==============================================================================
# Encode every user- or path-derived value for the language in which it will
# be embedded. This keeps filenames and labels containing quotes, ampersands,
# backslashes, or non-ASCII characters from corrupting the generated page.
js_string() {
    python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"
}
html_string() {
    python3 -c 'import html, sys; print(html.escape(sys.argv[1], quote=True))' "$1"
}
LEFT_ABS_JS=$(js_string "$LEFT_ABS")
RIGHT_ABS_JS=$(js_string "$RIGHT_ABS")
LEFT_LABEL_JS=$(js_string "$LEFT_LABEL")
RIGHT_LABEL_JS=$(js_string "$RIGHT_LABEL")
SAVE_DIR_JS=$(js_string "$SAVE_OFFSET_DIR")
LEFT_LABEL_HTML=$(html_string "$LEFT_LABEL")
RIGHT_LABEL_HTML=$(html_string "$RIGHT_LABEL")

if [ -n "$SAVE_OFFSET_DIR" ]; then
    # Tape position (left-file seconds) where this alignment was done
    ALIGN_SECS=$(python3 -c 'import sys; print(round(float(sys.argv[1]), 6))' "${L_FRAME}")

    # Load existing offset_points from alignment.json if present
    EXISTING_JSON="${SAVE_OFFSET_DIR}/alignment.json"
    if [[ -f "$EXISTING_JSON" ]]; then
        EXISTING_POINTS=$(python3 -c "
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    pts = d.get('offset_points', [])
    if not pts and 'offset' in d:
        pts = [{'secs': d.get('aligned_at_secs', 0), 'offset': d['offset']}]
    print(json.dumps(pts))
except Exception:
    print('[]')
" "${EXISTING_JSON}" 2>/dev/null || echo "[]")
    else
        EXISTING_POINTS="[]"
    fi

    SAVE_OFFSET_HTML='
  <div class="ctrl-group" style="grid-column:1/-1">
    <h3>Save Alignment</h3>
    <div class="btn-row">
      <button id="btn-save-offset" title="Download alignment.json with current nudge-adjusted offset">
        ⬇ Save Offset
      </button>
      <span id="save-offset-status" class="note-line"
            style="color:var(--dim);margin-left:12px;flex:1 1 0;min-width:0;align-self:center">
        Downloads alignment.json — move to survey directory if needed.
      </span>
    </div>
  </div>'

    SAVE_OFFSET_JS="
// ----------------------------------------------------------------------
// Save Offset button
// Packages the nudge-corrected offset into alignment.json and triggers
// a browser download.  Works from file:// URLs via createObjectURL.
// If alignment.json already exists in survey_dir (injected below as a
// JS variable), the new point is appended to offset_points array so
// dual_compare.sh can interpolate a drift curve across the tape.
// ----------------------------------------------------------------------
document.getElementById('btn-save-offset').addEventListener('click', () => {
  const everyN     = ${EVERY_N};
  const frameSecs  = FRAME_PERIOD;
  const adjustSecs = nudge * everyN * frameSecs;
  const savedOffset = (${PAIR_OFFSET} - adjustSecs);
  // The walk's between-two-nudges button: it saves the offset half a frame
  // beside this nudge, where the fields match.
  const between = window.BLINK_BETWEEN === true;
  window.BLINK_BETWEEN = false;

  // Parse the aligned_at time into seconds from start of file for the
  // offset_points array.  aligned_at_secs is the left-file time of this
  // alignment point, injected by blink_compare.sh as the -t argument.
  const alignedAtSecs = ${ALIGN_SECS};

  const now = new Date().toISOString();

  // Load existing offset_points if available (injected as JS variable)
  let existingPoints = ${EXISTING_POINTS};
  // Remove any existing point at the same position (within 5 seconds)
  existingPoints = existingPoints.filter(p => Math.abs(p.secs - alignedAtSecs) > 5);
  // Add new point
  existingPoints.push({secs: alignedAtSecs, offset: parseFloat(savedOffset.toFixed(6)),
                       extraction_revision: 'fixed-target-preroll-v2'});
  // Sort by position
  existingPoints.sort((a, b) => a.secs - b.secs);

  const data = {
    left_file:       ${LEFT_ABS_JS},
    right_file:      ${RIGHT_ABS_JS},
    offset:          parseFloat(savedOffset.toFixed(6)),
    aligned_at_secs: alignedAtSecs,
    offset_points:   existingPoints,
    left_label:      ${LEFT_LABEL_JS},
    right_label:     ${RIGHT_LABEL_JS},
    aligned_at:      now,
    aligned_by:      'blink_compare.sh',
    extraction_revision: 'fixed-target-preroll-v2',
    survey_dir:      ${SAVE_DIR_JS}
  };
  if (between) data.between_nudges = true;

  // Served by blink_align.py --walk or decide_dropouts_gui.py, the page
  // hands the save to that tool, which records it and moves on; opened on
  // its own it downloads alignment.json.
  if (window.BLINK_POST) {
    // One save at a time: a second click while the first is on its way
    // would record the moment twice.
    if (window.BLINK_SAVING) return;
    window.BLINK_SAVING = true;
    const status = document.getElementById('save-offset-status');
    fetch(window.BLINK_POST, {method: 'POST', headers: {'Content-Type': 'application/json'},
                              body: JSON.stringify(data)})
      .then(r => r.json())
      .then(o => { if (o.next) { location.href = o.next; return; }
                   window.BLINK_SAVING = false;
                   status.textContent = 'not saved: ' + (o.error || 'no reply'); })
      .catch(e => { window.BLINK_SAVING = false; status.textContent = 'not saved: ' + e; });
    return;
  }
  const blob = new Blob([JSON.stringify(data, null, 2)], {type: 'application/json'});
  const url  = URL.createObjectURL(blob);
  const a    = document.createElement('a');
  a.href     = url;
  a.download = 'alignment.json';
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  URL.revokeObjectURL(url);

  const status = document.getElementById('save-offset-status');
  const savedRightTime = alignedAtSecs - savedOffset;
  status.textContent = 'Saved: LEFT ' + alignedAtSecs.toFixed(6) + 's · RIGHT ' +
                       savedRightTime.toFixed(6) + 's · LEFT−RIGHT ' +
                       savedOffset.toFixed(6) + 's  (' + now + ')';
  status.style.color = 'var(--accent)';
});
"
else
    SAVE_OFFSET_HTML=""
    SAVE_OFFSET_JS=""
fi

cat > "$OUTPUT_DIR/index.html" << HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Blink Comparator — ${LEFT_LABEL_HTML} vs ${RIGHT_LABEL_HTML}</title>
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

  /* The scrollbar's room is kept whether or not the page scrolls, so the
     page never shifts sideways when it starts or stops. */
  html { scrollbar-gutter: stable; }

  body {
    background: var(--bg);
    color: var(--text);
    font-family: 'Barlow', sans-serif;
    font-weight: 300;
    min-height: 100vh;
    display: flex;
    flex-direction: column;
    align-items: center;
    padding: 24px 16px;
    gap: 20px;
  }

  header {
    width: 100%;
    max-width: 900px;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  h1 {
    font-family: 'Share Tech Mono', monospace;
    font-size: 13px;
    letter-spacing: 0.15em;
    text-transform: uppercase;
    color: var(--accent);
  }

  .subtitle {
    font-size: 11px;
    color: var(--dim);
    letter-spacing: 0.08em;
    font-family: 'Share Tech Mono', monospace;
  }

  /* ── Main viewer ── */
  /* The viewer takes the whole width and the height the controls leave in
     the window (at least 60% of it), whatever the view mode: a single frame
     and the side-by-side pair are each fitted into the same box, so changing
     mode moves nothing below it. */
  .viewer-wrap {
    width: 100%;
    flex: 1 0 0;
    min-height: 60vh;
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .label-bar {
    display: grid;
    grid-template-columns: 1fr 14ch 1fr;
    gap: 12px;
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    letter-spacing: 0.1em;
  }

  .label-bar span { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .label-left  { color: var(--left-col); }
  .label-right { color: var(--right-col); text-align: right; }
  .label-mode  { color: var(--accent); text-align: center; }

  .frame-container {
    position: relative;
    width: 100%;
    flex: 1 0 0;
    min-height: 0;
    background: #000;
    border: 1px solid var(--border);
    overflow: hidden;
    cursor: crosshair;
    user-select: none;
  }

  .frame-container.zoomed { cursor: grab; }
  .frame-container.zoomed.dragging { cursor: grabbing; }

  .frame-container img {
    position: absolute;
    top: 0; left: 0;
    width: 100%; height: 100%;
    object-fit: contain;
    transition: opacity 0.05s;
    transform-origin: 0 0;
    will-change: transform;
    pointer-events: none;
  }

  #img-display { opacity: 1; width: 100%; height: 100%; }

  /* Zoom indicator */
  .zoom-badge {
    position: absolute;
    bottom: 10px; right: 10px;
    background: rgba(0,0,0,0.75);
    border: 1px solid var(--dim);
    padding: 3px 8px;
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    color: var(--dim);
    pointer-events: none;
    z-index: 10;
    transition: color 0.2s, border-color 0.2s;
  }
  .zoom-badge.active {
    color: var(--accent);
    border-color: var(--accent);
  }

  /* Side-by-side draws both frames on the canvas and diff one; either is
     fitted into the viewer like a single frame. */
  #sbs-canvas {
    display: none;
    position: absolute;
    top: 0; left: 0;
    width: 100%; height: 100%;
    object-fit: contain;
    transform-origin: 0 0;
    will-change: transform;
  }
  .frame-container.wide-mode #sbs-canvas {
    display: block;
  }
  .frame-container.wide-mode #img-display {
    display: none;
  }

  /* Corner badge */
  .badge {
    position: absolute;
    top: 10px; left: 10px;
    background: rgba(0,0,0,0.75);
    border: 1px solid currentColor;
    padding: 3px 8px;
    font-family: 'Share Tech Mono', monospace;
    font-size: 13px;
    letter-spacing: 0.1em;
    pointer-events: none;
    z-index: 10;
    transition: color 0.1s;
  }

  /* ── Controls ── */
  .controls {
    width: 100%;
    max-width: 1440px;
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 12px;
  }

  .ctrl-group {
    background: var(--panel);
    border: 1px solid var(--border);
    padding: 14px 16px;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .ctrl-group h3 {
    font-family: 'Share Tech Mono', monospace;
    font-size: 10px;
    letter-spacing: 0.15em;
    text-transform: uppercase;
    color: var(--dim);
    margin-bottom: 2px;
  }

  .btn-row {
    display: flex;
    gap: 8px;
    flex-wrap: wrap;
  }

  button {
    background: transparent;
    border: 1px solid var(--border);
    color: var(--text);
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    letter-spacing: 0.08em;
    padding: 6px 12px;
    cursor: pointer;
    transition: border-color 0.15s, color 0.15s, background 0.15s;
  }

  button:hover {
    border-color: var(--accent);
    color: var(--accent);
  }

  button.active {
    background: var(--accent);
    border-color: var(--accent);
    color: #000;
  }

  button.danger.active {
    background: var(--accent2);
    border-color: var(--accent2);
    color: #000;
  }

  /* Frame strip */
  .strip-wrap {
    width: 100%;
    max-width: 1440px;
    background: var(--panel);
    border: 1px solid var(--border);
    padding: 12px;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .strip-label {
    font-family: 'Share Tech Mono', monospace;
    font-size: 10px;
    letter-spacing: 0.12em;
    text-transform: uppercase;
    color: var(--dim);
  }

  .strip-row {
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .strip-side-label {
    font-family: 'Share Tech Mono', monospace;
    font-size: 10px;
    letter-spacing: 0.1em;
    white-space: nowrap;
    min-width: 80px;
    text-align: right;
    flex-shrink: 0;
  }

  .strip {
    position: relative;
    display: flex;
    gap: 4px;
    overflow-x: auto;
    padding-bottom: 4px;
    flex: 1;
  }

  .strip-thumb {
    flex-shrink: 0;
    width: 80px;
    height: 54px;
    object-fit: cover;
    border: 2px solid transparent;
    cursor: pointer;
    opacity: 0.5;
    transition: opacity 0.15s, border-color 0.15s;
  }

  .strip-thumb:hover { opacity: 0.8; }
  .strip-thumb.active {
    border-color: var(--accent);
    opacity: 1;
  }

  /* Slider */
  .slider-row {
    display: flex;
    align-items: center;
    gap: 10px;
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    color: var(--dim);
  }

  input[type=range] {
    flex: 1;
    accent-color: var(--accent);
    height: 2px;
  }

  /* Info bar */
  .info-bar {
    width: 100%;
    max-width: 1440px;
    display: flex;
    justify-content: space-between;
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    color: var(--dim);
    padding: 0 2px;
  }

  /* A line that comes and goes keeps its room, so nothing below it moves. */
  .note-line {
    font-family: 'Share Tech Mono', monospace;
    font-size: 11px;
    height: 1.5em;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  kbd {
    display: inline-block;
    background: var(--panel);
    border: 1px solid var(--border);
    padding: 1px 5px;
    font-family: 'Share Tech Mono', monospace;
    font-size: 10px;
    color: var(--text);
    border-radius: 2px;
  }

  ::-webkit-scrollbar { height: 4px; background: var(--bg); }
  ::-webkit-scrollbar-thumb { background: var(--border); }
</style>
</head>
<body>

<header>
  <h1>⬡ Blink Comparator</h1>
  <div class="subtitle">
    <span style="color:var(--left-col)">${LEFT_LABEL_HTML}</span>
    <span style="color:var(--dim)"> ↔ </span>
    <span style="color:var(--right-col)">${RIGHT_LABEL_HTML}</span>
    <span style="color:var(--dim)"> · ${PAIR_COUNT} frame pairs · every ${EVERY_N} frames · LEFT ${L_START}s · RIGHT ${R_START}s · LEFT−RIGHT ${OFFSET}s · centre pair LEFT ${L_FRAME}s · RIGHT ${R_FRAME}s · ${PAIR_OFFSET}s</span>
  </div>
</header>

<div class="viewer-wrap">
  <div class="label-bar">
    <span class="label-left" id="lbl-left">${LEFT_LABEL_HTML}</span>
    <span class="label-mode" id="lbl-mode">BLINK</span>
    <span class="label-right" id="lbl-right">${RIGHT_LABEL_HTML}</span>
  </div>

  <div class="frame-container" id="viewer">
    <img id="img-display" src="" alt="frame">
    <img id="img-preload" src="" alt="" style="display:none">
    <canvas id="sbs-canvas"></canvas>
    <div class="badge" id="badge" style="color:var(--left-col)">${LEFT_LABEL_HTML}</div>
    <div class="zoom-badge" id="zoom-badge">1×</div>
  </div>
</div>

<div class="controls">
  <div class="ctrl-group">
    <h3>Navigation</h3>
    <div class="btn-row">
      <button id="btn-prev" title="Previous frame pair (←)">◀ Prev</button>
      <button id="btn-next" title="Next frame pair (→)">Next ▶</button>
    </div>
    <div class="slider-row">
      <span>1</span>
      <input type="range" id="frame-slider" min="1" max="${PAIR_COUNT}" value="1">
      <span>${PAIR_COUNT}</span>
      <span id="frame-counter" style="color:var(--accent);flex:none;width:28ch;text-align:right;white-space:nowrap;overflow:hidden">1/${PAIR_COUNT}</span>
    </div>
  </div>

  <div class="ctrl-group">
    <h3>View Mode</h3>
    <div class="btn-row">
      <button id="btn-blink" class="active" title="Auto-blink (B)">Blink</button>
      <button id="btn-toggle" title="Manual toggle (Space)">Toggle</button>
      <button id="btn-side" title="Side by side (S)">Side/Side</button>
      <button id="btn-diff" class="danger" title="Difference overlay (D)">Diff</button>
    </div>
  </div>

  <div class="ctrl-group">
    <h3>Blink Speed</h3>
    <div class="slider-row">
      <span>Fast</span>
      <input type="range" id="speed-slider" min="100" max="2000" value="500" step="50">
      <span>Slow</span>
      <span id="speed-label" style="color:var(--accent);min-width:4em;text-align:right">0.5s</span>
    </div>
  </div>

  <div class="ctrl-group">
    <h3>Show</h3>
    <div class="btn-row">
      <button id="btn-show-left"  title="Show left only (1)">Left Only</button>
      <button id="btn-show-right" title="Show right only (2)">Right Only</button>
    </div>
  </div>

  <div class="ctrl-group" style="grid-column:1/-1">
    <h3>RIGHT timeline selection — choose the RIGHT frame paired with the current LEFT frame</h3>
    <div class="btn-row">
      <button id="btn-nudge-m5"  title="Use a RIGHT frame 5 sampled frames earlier">−5</button>
      <button id="btn-nudge-m1"  title="Use a RIGHT frame 1 sampled frame earlier (,)">−1</button>
      <button id="btn-nudge-0"   title="Reset nudge (0)" class="active">Reset</button>
      <button id="btn-nudge-p1"  title="Use a RIGHT frame 1 sampled frame later (.)">+1</button>
      <button id="btn-nudge-p5"  title="Use a RIGHT frame 5 sampled frames later">+5</button>
      <span id="nudge-label" class="note-line" style="color:var(--accent);margin-left:12px;width:44ch;align-self:center">nudge: 0 pairs</span>
    </div>
    <div id="nudge-reextract" class="note-line" style="color:var(--accent2);visibility:hidden">
      ⚠ Re-run with <span id="nudge-reextract-val"></span> and reset nudge
    </div>
  </div>
${SAVE_OFFSET_HTML}
</div>

<div class="strip-wrap">
  <div class="strip-row">
    <div class="strip-side-label" style="color:var(--left-col)">${LEFT_LABEL_HTML}</div>
    <div class="strip" id="strip-left"></div>
  </div>
  <div class="strip-row">
    <div class="strip-side-label" style="color:var(--right-col)">${RIGHT_LABEL_HTML}</div>
    <div class="strip" id="strip-right"></div>
  </div>
  <div class="strip-label">Click thumbnails to jump · Top strip tracks left frame · Bottom strip tracks paired right frame</div>
</div>

<div class="info-bar">
  <span><kbd>←</kbd><kbd>→</kbd> frames &nbsp; <kbd>Space</kbd> toggle &nbsp; <kbd>B</kbd> blink &nbsp; <kbd>S</kbd> side/side &nbsp; <kbd>D</kbd> diff &nbsp; <kbd>1</kbd><kbd>2</kbd> left/right &nbsp; <kbd>,</kbd><kbd>.</kbd> nudge &nbsp; <kbd>scroll</kbd> zoom &nbsp; <kbd>drag</kbd> pan &nbsp; <kbd>Z</kbd> reset zoom</span>
  <span id="info-offset">LEFT ${L_START}s · RIGHT ${R_START}s · LEFT−RIGHT $(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 3))' "${L_START}" "${R_START}")s</span>
</div>

<script>
const leftFrames = [
$(printf '%s' "${LEFT_FRAMES}")
];
const rightFrames = [
$(printf '%s' "${RIGHT_FRAMES}")
];

// Frame period in seconds, derived from the actual detected fps of the left file
const FRAME_PERIOD = ${FRAME_PERIOD};

const TOTAL = Math.min(leftFrames.length, rightFrames.length);
// INITIAL_NUDGE is the centre frame index — both strips were extracted starting
// HALF_FRAMES before the alignment point, so frame INITIAL_NUDGE in each strip
// corresponds to the requested alignment time.
const INITIAL_NUDGE = ${HALF_FRAMES};
// Start at the centre of the extracted strip so nudge has equal room in
// both directions before hitting the frame boundary.
let current = INITIAL_NUDGE;
let nudge = 0;   // how many right frames to offset relative to left (0 = aligned)
let blinking = true;
let showingRight = false;
let blinkInterval = null;
let blinkSpeed = 500;
let mode = 'blink'; // blink | side | diff | manual

const viewer    = document.getElementById('viewer');
const imgDisplay = document.getElementById('img-display');
const imgPreload = document.getElementById('img-preload');
const sbsCanvas  = document.getElementById('sbs-canvas');
const badge     = document.getElementById('badge');
const slider    = document.getElementById('frame-slider');
const counter   = document.getElementById('frame-counter');
const speedSlider = document.getElementById('speed-slider');
const speedLabel  = document.getElementById('speed-label');
const lblMode   = document.getElementById('lbl-mode');

// Single-image blink: track which source is currently displayed
let currentSrc = 'left';  // 'left' or 'right'

// Zoom / pan state
let zoomLevel = 1.0;
const ZOOM_MIN = 1.0;
const ZOOM_MAX = 16.0;
const ZOOM_STEP = 0.2;
let panX = 0;
let panY = 0;
let isDragging = false;
let dragStartX = 0;
let dragStartY = 0;
let panStartX = 0;
let panStartY = 0;

const zoomBadge = document.getElementById('zoom-badge');

function applyZoom() {
  const img = imgDisplay;
  const canvas = sbsCanvas;
  const el = (mode === 'side' || mode === 'diff') ? canvas : img;

  // Clamp pan so image doesn't drift fully off screen
  const container = viewer.getBoundingClientRect();
  const maxPanX = container.width  * (zoomLevel - 1);
  const maxPanY = container.height * (zoomLevel - 1);
  panX = Math.max(-maxPanX, Math.min(0, panX));
  panY = Math.max(-maxPanY, Math.min(0, panY));

  const transform = zoomLevel === 1
    ? 'none'
    : 'scale(' + zoomLevel + ') translate(' + (panX / zoomLevel) + 'px, ' + (panY / zoomLevel) + 'px)';

  img.style.transform    = transform;
  canvas.style.transform = transform;

  viewer.classList.toggle('zoomed', zoomLevel > 1);
  zoomBadge.textContent = zoomLevel.toFixed(1) + '×';
  zoomBadge.classList.toggle('active', zoomLevel > 1);
}

function zoomTo(level, cx, cy) {
  const container = viewer.getBoundingClientRect();
  cx = (cx !== undefined) ? cx : 0.5;
  cy = (cy !== undefined) ? cy : 0.5;

  const prevZoom = zoomLevel;
  zoomLevel = Math.max(ZOOM_MIN, Math.min(ZOOM_MAX, level));

  if (zoomLevel === 1) {
    panX = 0;
    panY = 0;
  } else {
    const scaleChange = zoomLevel / prevZoom;
    panX = cx * container.width  * (1 - zoomLevel) + (panX - cx * container.width  * (1 - prevZoom)) * scaleChange / prevZoom * prevZoom;
    panY = cy * container.height * (1 - zoomLevel) + (panY - cy * container.height * (1 - prevZoom)) * scaleChange / prevZoom * prevZoom;
  }
  applyZoom();
}

function resetZoom() {
  zoomLevel = 1;
  panX = 0;
  panY = 0;
  applyZoom();
}

// Mouse wheel zoom
viewer.addEventListener('wheel', e => {
  e.preventDefault();
  const rect = viewer.getBoundingClientRect();
  const cx = (e.clientX - rect.left) / rect.width;
  const cy = (e.clientY - rect.top)  / rect.height;
  const delta = e.deltaY < 0 ? (1 + ZOOM_STEP) : (1 / (1 + ZOOM_STEP));
  zoomTo(zoomLevel * delta, cx, cy);
}, { passive: false });

// Double-click to reset zoom
viewer.addEventListener('dblclick', () => resetZoom());

// Drag to pan
viewer.addEventListener('mousedown', e => {
  if (zoomLevel <= 1) return;
  isDragging = true;
  dragStartX = e.clientX;
  dragStartY = e.clientY;
  panStartX = panX;
  panStartY = panY;
  viewer.classList.add('dragging');
  e.preventDefault();
});

document.addEventListener('mousemove', e => {
  if (!isDragging) return;
  panX = panStartX + (e.clientX - dragStartX);
  panY = panStartY + (e.clientY - dragStartY);
  applyZoom();
});

document.addEventListener('mouseup', () => {
  if (isDragging) {
    isDragging = false;
    viewer.classList.remove('dragging');
  }
});

function showLeft() {
  currentSrc = 'left';
  imgDisplay.src = leftFrames[current];
  badge.style.color = 'var(--left-col)';
  badge.textContent = ${LEFT_LABEL_JS};
}

function showRight() {
  const rightIdx = Math.max(0, Math.min(TOTAL - 1, current + nudge));
  currentSrc = 'right';
  imgDisplay.src = rightFrames[rightIdx];
  badge.style.color = 'var(--right-col)';
  badge.textContent = ${RIGHT_LABEL_JS};
}

function drawSideBySide() {
  const rightIdx = Math.max(0, Math.min(TOTAL - 1, current + nudge));
  const lImg = new Image();
  const rImg = new Image();
  let loaded = 0;
  const onLoad = () => {
    loaded++;
    if (loaded < 2) return;
    sbsCanvas.width  = lImg.naturalWidth * 2;
    sbsCanvas.height = lImg.naturalHeight;
    const ctx = sbsCanvas.getContext('2d');
    ctx.drawImage(lImg, 0, 0);
    ctx.drawImage(rImg, lImg.naturalWidth, 0);
  };
  lImg.onload = onLoad;
  rImg.onload = onLoad;
  lImg.src = leftFrames[current];
  rImg.src = rightFrames[rightIdx];
}

// Build dual thumbnail strips
const stripLeft  = document.getElementById('strip-left');
const stripRight = document.getElementById('strip-right');

for (let i = 0; i < TOTAL; i++) {
  // Left strip
  const lImg = document.createElement('img');
  lImg.src = leftFrames[i];
  lImg.className = 'strip-thumb' + (i === INITIAL_NUDGE ? ' active' : '');
  lImg.title = 'Left frame ' + (i+1);
  lImg.addEventListener('click', () => goTo(i));
  stripLeft.appendChild(lImg);

  // Right strip — src set dynamically to reflect nudge; nudge=0 at init so mirrors left
  const rImg = document.createElement('img');
  const rIdx = i;  // nudge is 0 at init: right frame i pairs with left frame i
  rImg.src = rightFrames[rIdx];
  rImg.className = 'strip-thumb' + (i === INITIAL_NUDGE ? ' active' : '');
  rImg.title = 'Right frame paired with left ' + (i+1);
  rImg.addEventListener('click', () => goTo(i));
  stripRight.appendChild(rImg);
}

function updateRightStrip() {
  // Refresh right strip thumbnails to reflect current nudge
  const thumbs = stripRight.children;
  for (let i = 0; i < TOTAL; i++) {
    const rIdx = Math.max(0, Math.min(TOTAL - 1, i + nudge));
    thumbs[i].src = rightFrames[rIdx];
    const clamped = (i + nudge) !== rIdx;
    thumbs[i].style.borderColor = clamped ? 'var(--accent2)' : '';
    thumbs[i].title = 'Right frame ' + (rIdx+1) + (clamped ? ' ⚠ clamped' : '') + ' (paired with left ' + (i+1) + ')';
  }
}

function goTo(idx) {
  current = Math.max(0, Math.min(TOTAL - 1, idx));
  const rightIdx = Math.max(0, Math.min(TOTAL - 1, current + nudge));

  // Preload both frames for this pair
  imgPreload.src = rightFrames[rightIdx];

  // Show whichever side is currently active
  if (mode === 'side') {
    drawSideBySide();
  } else if (mode === 'diff') {
    drawDiff();
  } else if (currentSrc === 'right') {
    showRight();
  } else {
    showLeft();
  }

  slider.value = current + 1;
  const everyN = ${EVERY_N};
  const rightClamped = (current + nudge) !== rightIdx;
  const pairLabel = 'L:' + (current+1) + ' R:' + (rightIdx+1) + (everyN > 1 ? ' (×' + everyN + ')' : '') + (rightClamped ? ' ⚠' : '');
  counter.textContent = (current+1) + '/' + TOTAL + '  ' + pairLabel;

  // Update both strips — highlight active frame in each
  Array.from(stripLeft.children).forEach((el, i) => {
    el.classList.toggle('active', i === current);
  });
  Array.from(stripRight.children).forEach((el, i) => {
    el.classList.toggle('active', i === current);
  });
  centreThumb(stripLeft, stripLeft.children[current]);
  centreThumb(stripRight, stripRight.children[current]);
}

// Scrolls a strip sideways to put a thumbnail in its middle. Only the strip
// scrolls: the page stays where it is however far down it was scrolled.
function centreThumb(strip, thumb) {
  if (!thumb) return;
  strip.scrollTo({left: thumb.offsetLeft - (strip.clientWidth - thumb.offsetWidth) / 2, behavior: 'smooth'});
}

function drawDiff() {
  const rightIdx = Math.max(0, Math.min(TOTAL - 1, current + nudge));
  const lImg = new Image();
  const rImg = new Image();
  let loaded = 0;
  const onLoad = () => {
    loaded++;
    if (loaded < 2) return;
    // Diff draws a single frame width (not double), so the aspect ratio
    // must match a single frame — same as blink mode.
    sbsCanvas.width  = lImg.naturalWidth;
    sbsCanvas.height = lImg.naturalHeight;
    const ctx = sbsCanvas.getContext('2d');
    ctx.drawImage(lImg, 0, 0);
    ctx.globalCompositeOperation = 'difference';
    ctx.drawImage(rImg, 0, 0);
    ctx.globalCompositeOperation = 'source-over';
  };
  lImg.onload = onLoad;
  rImg.onload = onLoad;
  lImg.src = leftFrames[current];
  rImg.src = rightFrames[rightIdx];
}

function setNudge(n) {
  // Clamp nudge so the right index stays within [0, TOTAL-1] at the current
  // position.  This is the tightest meaningful bound: going further would only
  // show the same clamped frame again.
  const minNudge = -current;
  const maxNudge = (TOTAL - 1) - current;
  const clamped_n = Math.max(minNudge, Math.min(maxNudge, n));

  // If already at the frame-level limit and the request would push further,
  // do nothing — prevents the display from updating when nothing can change.
  if (clamped_n === nudge && n !== nudge) return;

  nudge = clamped_n;

  const everyN = ${EVERY_N};
  const frameSecs = FRAME_PERIOD;
  const sourceFrames = nudge * everyN;
  let label = 'nudge: ' + (nudge >= 0 ? '+' : '') + nudge + ' pair' + (Math.abs(nudge) !== 1 ? 's' : '');
  if (everyN > 1) label += ' (' + sourceFrames + ' src frames, ~' + (Math.abs(sourceFrames) * frameSecs).toFixed(2) + 's)';
  else label += ' (~' + (Math.abs(nudge) * frameSecs).toFixed(3) + 's)';

  const reextractEl = document.getElementById('nudge-reextract');
  const reextractVal = document.getElementById('nudge-reextract-val');
  if (nudge !== 0) {
    // A positive nudge selects a later RIGHT timestamp, which reduces
    // LEFT_TIME - RIGHT_TIME. A negative nudge selects an earlier timestamp.
    const currentOffset = ${PAIR_OFFSET};
    const adjustSecs = nudge * everyN * frameSecs;
    const newOffset = (currentOffset - adjustSecs).toFixed(6).replace(/\.?0+$/, '');
    const direction = adjustSecs > 0 ? 'decrease' : 'increase';
    reextractVal.textContent = '-o ' + newOffset + '  (' + direction + ' from ${PAIR_OFFSET})';
    reextractEl.style.visibility = 'visible';
  } else {
    reextractEl.style.visibility = 'hidden';
  }

  document.getElementById('nudge-label').textContent = label;
  document.getElementById('nudge-label').style.color = 'var(--accent)';
  document.getElementById('btn-nudge-0').classList.toggle('active', nudge === 0);
  updateRightStrip();
  goTo(current);
}

function setMode(m) {
  mode = m;
  stopBlink();
  viewer.classList.remove('wide-mode');
  imgDisplay.style.display = '';
  badge.style.display = '';

  ['btn-blink','btn-side','btn-diff'].forEach(id => {
    document.getElementById(id).classList.remove('active');
  });

  if (m === 'blink') {
    lblMode.textContent = 'BLINK';
    document.getElementById('btn-blink').classList.add('active');
    startBlink();
  } else if (m === 'side') {
    lblMode.textContent = 'SIDE/SIDE';
    document.getElementById('btn-side').classList.add('active');
    viewer.classList.add('wide-mode');
    badge.style.display = 'none';
    drawSideBySide();
  } else if (m === 'diff') {
    lblMode.textContent = 'DIFF';
    document.getElementById('btn-diff').classList.add('active');
    viewer.classList.add('wide-mode');
    badge.style.display = 'none';
    drawDiff();
  } else if (m === 'manual') {
    lblMode.textContent = currentSrc === 'right' ? 'RIGHT' : 'LEFT';
  }
}

function startBlink() {
  stopBlink();
  // Start on left
  showLeft();
  blinkInterval = setInterval(() => {
    if (currentSrc === 'left') {
      showRight();
    } else {
      showLeft();
    }
  }, blinkSpeed);
}

function stopBlink() {
  if (blinkInterval) { clearInterval(blinkInterval); blinkInterval = null; }
}

// One frame at a time, the left or the right, until another mode is chosen.
function oneFrame() {
  stopBlink(); mode = 'manual';
  viewer.classList.remove('wide-mode');
  badge.style.display = '';
}

function manualToggle() {
  if (mode !== 'manual') oneFrame();
  if (currentSrc === 'left') {
    showRight();
    lblMode.textContent = 'RIGHT';
  } else {
    showLeft();
    lblMode.textContent = 'LEFT';
  }
}

// Controls
document.getElementById('btn-prev').addEventListener('click', () => goTo(current - 1));
document.getElementById('btn-next').addEventListener('click', () => goTo(current + 1));
document.getElementById('btn-blink').addEventListener('click', () => setMode('blink'));
document.getElementById('btn-toggle').addEventListener('click', manualToggle);
document.getElementById('btn-side').addEventListener('click', () => setMode('side'));
document.getElementById('btn-diff').addEventListener('click', () => setMode('diff'));
document.getElementById('btn-show-left').addEventListener('click', () => {
  oneFrame();
  showLeft();
  lblMode.textContent = 'LEFT';
});
document.getElementById('btn-show-right').addEventListener('click', () => {
  oneFrame();
  showRight();
  lblMode.textContent = 'RIGHT';
});

slider.addEventListener('input', () => goTo(parseInt(slider.value) - 1));

speedSlider.addEventListener('input', () => {
  blinkSpeed = parseInt(speedSlider.value);
  speedLabel.textContent = (blinkSpeed/1000).toFixed(1) + 's';
  if (mode === 'blink') startBlink();
});

document.addEventListener('keydown', e => {
  if (e.target.tagName === 'INPUT') return;
  switch(e.key) {
    case 'ArrowLeft':  e.preventDefault(); goTo(current - 1); break;
    case 'ArrowRight': e.preventDefault(); goTo(current + 1); break;
    case ' ':          e.preventDefault(); manualToggle(); break;
    case 'b': case 'B': setMode('blink'); break;
    case 's': case 'S': setMode('side'); break;
    case 'd': case 'D': setMode('diff'); break;
    case '1': document.getElementById('btn-show-left').click(); break;
    case '2': document.getElementById('btn-show-right').click(); break;
    case ',': setNudge(nudge - 1); break;
    case '.': setNudge(nudge + 1); break;
    case 'z': case 'Z': resetZoom(); break;
  }
});

// Nudge controls
document.getElementById('btn-nudge-m5').addEventListener('click', () => setNudge(nudge - 5));
document.getElementById('btn-nudge-m1').addEventListener('click', () => setNudge(nudge - 1));
document.getElementById('btn-nudge-0').addEventListener('click',  () => setNudge(0));
document.getElementById('btn-nudge-p1').addEventListener('click', () => setNudge(nudge + 1));
document.getElementById('btn-nudge-p5').addEventListener('click', () => setNudge(nudge + 5));

${SAVE_OFFSET_JS}

// Init — start at the centred alignment frame so both strips open on the
// alignment point with equal nudge room in both directions.
goTo(INITIAL_NUDGE);
setMode('blink');
</script>
</body>
</html>
HTMLEOF

echo "  Done."
echo ""
echo "=== Complete ==="
echo ""
echo "  Output directory: $OUTPUT_DIR/"
echo "  Open in browser:  open $OUTPUT_DIR/index.html"
echo ""
echo "  Controls:"
echo "    ←/→       Step through frame pairs"
echo "    Space     Manual toggle left/right"
echo "    B         Blink mode (auto-alternates)"
echo "    S         Side-by-side mode"
echo "    D         Difference overlay mode"
echo "    1 / 2     Show left or right only"
if [ -n "$SAVE_OFFSET_DIR" ]; then
echo "    Save Offset button → downloads alignment.json"
fi
echo ""
[[ -z ${RUN_DIR:-} ]] || run_manifest_finish "$RUN_DIR"

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
