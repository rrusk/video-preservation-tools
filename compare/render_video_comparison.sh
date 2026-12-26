#!/bin/bash
# ==============================================================================
# Script Name: render_video_comparison.sh - Rendered A/B Video Comparison
# Version: 1.0.0
# ==============================================================================
# Compares two captures of the same tape side-by-side or with an animated wipe.
# Useful for evaluating re-captures after head cleans, or comparing different
# capture hardware (e.g. Sony DCR-VTR330 FireWire DV vs Philips DVDR3575H
# S-Video), or comparing pre- and post-enhancement pipeline outputs.
#
# ALIGNMENT WORKFLOW
# ==================
# Use blink_compare.sh to find and verify the frame-accurate offset between
# the two files. Once you have -t and -o values that give good alignment in
# the blink comparator, use the same values here to render a longer clip.
#
#   1. Find alignment with blink_compare.sh:
#        ./blink_compare.sh -t 37:31 -o 7.958 -n 30 left.mkv right.mkv
#
#   2. Render a wipe comparison at the same scene:
#        ./render_video_comparison.sh -w -t 37:31 -o 7.958 -d 10 left.mkv right.mkv out.mp4
#        vlc --loop out.mp4
#
#   3. To compare a different scene, just change -t while keeping -o the same:
#        ./render_video_comparison.sh -w -t 1:02:15 -o 7.958 -d 30 left.mkv right.mkv out.mp4
#
# The right video start time is computed as: LEFT_TIME - OFFSET
# OFFSET = LEFT_TIME - RIGHT_TIME for the same event.  A positive value means
# that event has a later timestamp in the left file.
#
# NOTE: Perfect frame-lock between two independent analog captures is not
# achievable — tape speed variation and capture card clock differences will
# always leave a small residual offset that may drift slightly over time.
#
# WIPE IMPLEMENTATION NOTE (FFmpeg 4.4)
# ======================================
# The animated wipe is implemented using ffmpeg's blend filter with a
# per-pixel expression: if(lte(X, W*N/TOTAL_FRAMES), B, A)
# This evaluates per pixel per frame, correctly showing clip B (right/new)
# on the left of the boundary and clip A (left/old) on the right. A narrow
# marker band below the picture tracks that boundary without obscuring detail.
#
# overlay, drawbox, and crop were all tried and rejected for this purpose:
#   - overlay x= is evaluated once at config time, not per-frame
#   - drawbox x= similarly has no access to timeline variables (t, W, N)
#   - crop w= does not support per-frame expressions either
#   - blend all_expr is the correct per-pixel-per-frame solution in FFmpeg 4.4
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

WIPE_MODE=false
TIME_STR="0"
OFFSET="0"
DURATION=10
ZOOM=2
LEFT_LABEL_OVERRIDE=""
RIGHT_LABEL_OVERRIDE=""
FORCE=false
DISPLAY_ASPECT=""
ENCODE_CRF=18
PIX_FMT=yuv420p

usage() {
    cat <<'EOF'
Usage:
  render_video_comparison.sh [OPTIONS] LEFT RIGHT [OUTPUT]

Description:
  Render a silent side-by-side or animated-wipe comparison using corresponding
  event times from two videos.

Arguments:
  LEFT                  Video shown on the left or revealed by the wipe.
  RIGHT                 Video shown on the right or initially full-screen.
  OUTPUT                Output MP4 (default: timestamped comparison filename).

Options:
  -t TIME               Comparison start time in LEFT (default: 0).
  -o SECONDS            LEFT event time minus RIGHT event time (default: 0).
  -d SECONDS            Clip duration (default: 10).
  -w                    Render an animated wipe instead of side-by-side.
  -z FACTOR             Output scale factor, a positive whole number (default: 2).
  -l LABEL              Left-view label.
  -L LABEL              Right-view label.
  --display-aspect W:H  Override output display aspect; derives the correct SAR.
                        Otherwise the left input's SAR is preserved when known.
  --encode-crf N        Comparison-render x264 CRF (default: 18).
  --pix-fmt FORMAT      Comparison-render pixel format (default: yuv420p).
  -f, --force           Replace an existing OUTPUT after successful rendering.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Examples:
  render_video_comparison.sh left.mkv right.mkv
  render_video_comparison.sh -t 37:31 -o 7.958 left.mkv right.mkv
  render_video_comparison.sh -w -t 37:31 -o 7.958 -d 30 left.mkv right.mkv out.mp4

Dependencies:
  ffmpeg, ffprobe, and python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ==============================================================================
# 1. Argument Parsing
# ==============================================================================
INPUTS=()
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
        # The zoom factor was always applied as int(ZOOM), so a fractional value
        # silently scaled by the truncated integer. Refusing it keeps that
        # contract while replacing a silent surprise with an error; widening it
        # to real fractional scaling is a feature decision, not part of making
        # the value safe to interpolate.
        #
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

require_time() {  # require_time <option> <value>
    [[ "$2" =~ ^[0-9]+(:[0-5]?[0-9])?(:[0-5]?[0-9])?([.][0-9]+)?$ ]] || \
        usage_error "$1 requires seconds, mm:ss or hh:mm:ss, got: $2"
}

while (( $# )); do
    case "$1" in
        -w) WIPE_MODE=true; shift ;;
        -t|-o|-d|-z|-l|-L|--display-aspect|--encode-crf|--pix-fmt)
            (( $# >= 2 )) || usage_error "$1 requires a value"
            case "$1" in
                # These four end up inside a python3 -c or awk program below,
                # so a value that is not a number is a way to run code rather
                # than a way to get a wrong picture. Checked here, once.
                -t) require_time -t "$2"; TIME_STR="$2" ;;
                -o) require_number -o "$2" signed; OFFSET="$2" ;;
                -d) require_number -d "$2" positive; DURATION="$2" ;;
                -z) require_number -z "$2" positive-integer; ZOOM="$2" ;;
                -l) LEFT_LABEL_OVERRIDE="$2" ;;
                -L) RIGHT_LABEL_OVERRIDE="$2" ;;
                --display-aspect) DISPLAY_ASPECT="$2" ;;
                --encode-crf) ENCODE_CRF="$2" ;;
                --pix-fmt) PIX_FMT="$2" ;;
            esac
            shift 2
            ;;
        -f|--force) FORCE=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; INPUTS+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[[ -z "$DISPLAY_ASPECT" || "$DISPLAY_ASPECT" =~ ^[1-9][0-9]*:[1-9][0-9]*$ ]] || \
    usage_error "--display-aspect must be W:H (for example 4:3)"
if [[ ! "$ENCODE_CRF" =~ ^[0-9]+$ ]] || (( ENCODE_CRF > 51 )); then
    usage_error "--encode-crf must be an integer from 0 through 51"
fi
[[ "$PIX_FMT" =~ ^[A-Za-z0-9_]+$ ]] || usage_error "invalid --pix-fmt"

(( ${#INPUTS[@]} == 2 || ${#INPUTS[@]} == 3 )) || usage_error "two input files and at most one output file are required"

LEFT_INPUT="${INPUTS[0]}"
RIGHT_INPUT="${INPUTS[1]}"
OUTPUT_FILE="${INPUTS[2]:-comparison_$(date +%Y%m%d_%H%M).mp4}"
if [[ -e "$OUTPUT_FILE" && "$FORCE" != true ]]; then
    echo "[ERROR] Output already exists: $OUTPUT_FILE (use --force to replace it)" >&2
    exit 1
fi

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
# 3. Parse time string to seconds
# Accepts mm:ss, hh:mm:ss, or raw seconds — same convention as blink_compare.sh
# ==============================================================================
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

L_OFF=$(parse_time "$TIME_STR")
R_OFF=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' \
    "$L_OFF" "$OFFSET")

echo ""
echo "  Left time:  ${TIME_STR} = ${L_OFF}s"
echo "  Right time: ${R_OFF}s"
echo "  Timeline mapping: LEFT ${L_OFF}s and RIGHT ${R_OFF}s show the same event"

# ==============================================================================
# 4. Label Generation
# ==============================================================================
get_label() {
    basename "$1" | sed 's/\.[^.]*$//'
}

LEFT_LABEL="$(get_label "$LEFT_INPUT")"
RIGHT_LABEL="$(get_label "$RIGHT_INPUT")"

[ -n "$LEFT_LABEL_OVERRIDE" ]  && LEFT_LABEL="$LEFT_LABEL_OVERRIDE"
[ -n "$RIGHT_LABEL_OVERRIDE" ] && RIGHT_LABEL="$RIGHT_LABEL_OVERRIDE"

# ==============================================================================
# 5. Detect fps and resolution from the left input file
#
# Both inputs are scaled and fps-normalised to the left file's detected values.
# This handles any container (mp4, mkv, avi, ...) and any frame rate, whether
# source captures at 29.97fps or RIFE-interpolated output at 59.94fps.
#
# Using the left file as reference is consistent with -t referring to the left
# video's timeline.
# ==============================================================================
echo ""
echo "--- Probing input files ---"

probe_field() {
    local FILE="$1"
    local FIELD="$2"
    local SIDE="$3"
    local VAL
    VAL=$(ffprobe -v error -select_streams v:0 \
        -show_entries "stream=${FIELD}" \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null)
    # "N/A" is ffprobe reporting that it could not read the field, not a value.
    # It passed this guard, reached the frame-rate split as data, and the
    # operator got a Python traceback where a diagnosis belongs.
    if [ -z "$VAL" ] || [ "$VAL" = "N/A" ]; then
        echo "[ERROR] ffprobe could not read ${FIELD} from ${SIDE} file: $FILE" >&2
        exit 1
    fi
    echo "$VAL"
}

LEFT_FPS_RAW=$(probe_field  "$LEFT_INPUT"  "r_frame_rate" "left")
LEFT_WIDTH=$(probe_field     "$LEFT_INPUT"  "width"        "left")
LEFT_HEIGHT=$(probe_field    "$LEFT_INPUT"  "height"       "left")
LEFT_SAR=$(probe_field       "$LEFT_INPUT"  "sample_aspect_ratio" "left")
RIGHT_FPS_RAW=$(probe_field  "$RIGHT_INPUT" "r_frame_rate" "right")
RIGHT_WIDTH=$(probe_field    "$RIGHT_INPUT" "width"        "right")
RIGHT_HEIGHT=$(probe_field   "$RIGHT_INPUT" "height"       "right")
RIGHT_SAR=$(probe_field      "$RIGHT_INPUT" "sample_aspect_ratio" "right")

LEFT_FPS=$(python3 -c \
    "import sys; n,d = sys.argv[1].split('/'); print(f'{int(n)/int(d):.4f}')" \
    "${LEFT_FPS_RAW}")
RIGHT_FPS=$(python3 -c \
    "import sys; n,d = sys.argv[1].split('/'); print(f'{int(n)/int(d):.4f}')" \
    "${RIGHT_FPS_RAW}")

# Determine whether each input needs deinterlacing.  Container/codec field_order
# is authoritative when present.  If it is absent, inspect decoded frame flags;
# this covers raw DV and other inputs whose container metadata is incomplete.
detect_scan_type() {
    local FILE="$1"
    local FIELD_ORDER FRAME_FLAGS

    FIELD_ORDER=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=field_order \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || true)

    case "${FIELD_ORDER,,}" in
        progressive) echo "progressive"; return ;;
        tt|bb|tb|bt) echo "interlaced";  return ;;
    esac

    FRAME_FLAGS=$(ffprobe -v error -select_streams v:0 \
        -read_intervals '%+#50' \
        -show_entries frame=interlaced_frame \
        -of default=nw=1:nk=1 \
        "$FILE" 2>/dev/null || true)

    if grep -qx '1' <<< "$FRAME_FLAGS"; then
        echo "interlaced"
    elif grep -qx '0' <<< "$FRAME_FLAGS"; then
        echo "progressive"
    else
        echo "unknown"
    fi
}

double_rate() {
    python3 - "$1" <<'PY'
from fractions import Fraction
import sys
rate = Fraction(sys.argv[1]) * 2
print(f"{rate.numerator}/{rate.denominator}")
PY
}

LEFT_SCAN=$(detect_scan_type "$LEFT_INPUT")
RIGHT_SCAN=$(detect_scan_type "$RIGHT_INPUT")

# bwdif mode=1 emits one progressive frame per field.  Its effective frame
# rate is therefore twice the encoded interlaced frame rate.
LEFT_EFFECTIVE_FPS_RAW="$LEFT_FPS_RAW"
RIGHT_EFFECTIVE_FPS_RAW="$RIGHT_FPS_RAW"
[[ "$LEFT_SCAN" == "interlaced" ]]  && LEFT_EFFECTIVE_FPS_RAW=$(double_rate "$LEFT_FPS_RAW")
[[ "$RIGHT_SCAN" == "interlaced" ]] && RIGHT_EFFECTIVE_FPS_RAW=$(double_rate "$RIGHT_FPS_RAW")

LEFT_EFFECTIVE_FPS=$(python3 -c \
    "import sys; n,d = sys.argv[1].split('/'); print(f'{int(n)/int(d):.4f}')" \
    "${LEFT_EFFECTIVE_FPS_RAW}")
RIGHT_EFFECTIVE_FPS=$(python3 -c \
    "import sys; n,d = sys.argv[1].split('/'); print(f'{int(n)/int(d):.4f}')" \
    "${RIGHT_EFFECTIVE_FPS_RAW}")

echo "  Left:  ${LEFT_WIDTH}x${LEFT_HEIGHT}, SAR ${LEFT_SAR} @ ${LEFT_FPS_RAW} (${LEFT_FPS} fps), ${LEFT_SCAN}"
echo "  Right: ${RIGHT_WIDTH}x${RIGHT_HEIGHT}, SAR ${RIGHT_SAR} @ ${RIGHT_FPS_RAW} (${RIGHT_FPS} fps), ${RIGHT_SCAN}"

if [[ "$LEFT_SCAN" == "interlaced" ]]; then
    echo "         Left will be deinterlaced with bwdif to ${LEFT_EFFECTIVE_FPS_RAW}."
elif [[ "$LEFT_SCAN" == "unknown" ]]; then
    echo "  [WARN] Left scan type could not be determined; deinterlacing will not be applied."
fi
if [[ "$RIGHT_SCAN" == "interlaced" ]]; then
    echo "         Right will be deinterlaced with bwdif to ${RIGHT_EFFECTIVE_FPS_RAW}."
elif [[ "$RIGHT_SCAN" == "unknown" ]]; then
    echo "  [WARN] Right scan type could not be determined; deinterlacing will not be applied."
fi

FPS_MATCH=$(python3 -c \
    "import sys; print('yes' if abs(float(sys.argv[1]) - float(sys.argv[2])) < 0.01 else 'no')" \
    "${LEFT_EFFECTIVE_FPS}" "${RIGHT_EFFECTIVE_FPS}")
if [ "$FPS_MATCH" != "yes" ]; then
    echo ""
    echo "  [NOTE] Progressive frame rates differ after scan conversion"
    echo "         (left: ${LEFT_EFFECTIVE_FPS_RAW}, right: ${RIGHT_EFFECTIVE_FPS_RAW})."
    echo "         Both will be normalised to left fps (${LEFT_EFFECTIVE_FPS_RAW}) in the output."
fi

TARGET_FPS="${LEFT_EFFECTIVE_FPS_RAW}"
TARGET_WIDTH="${LEFT_WIDTH}"
TARGET_HEIGHT="${LEFT_HEIGHT}"

# Preserve the left input's display geometry instead of unconditionally
# forcing square pixels. Some processed files have lost their SAR metadata;
# --display-aspect reconstructs it from DAR and the encoded raster.
if [[ -n "$DISPLAY_ASPECT" ]]; then
    TARGET_SAR=$(python3 - "$DISPLAY_ASPECT" "$TARGET_WIDTH" "$TARGET_HEIGHT" <<'PY'
from fractions import Fraction
import sys
dar = Fraction(*(int(v) for v in sys.argv[1].split(':')))
sar = dar / Fraction(int(sys.argv[2]), int(sys.argv[3]))
print(f"{sar.numerator}/{sar.denominator}")
PY
)
elif [[ "$LEFT_SAR" =~ ^[1-9][0-9]*:[1-9][0-9]*$ ]]; then
    TARGET_SAR=${LEFT_SAR/:/\/}
else
    TARGET_SAR=1/1
    echo "  [WARN] Left SAR is unavailable; assuming square pixels."
    echo "         Use --display-aspect W:H when the intended display shape is known."
fi
TARGET_DAR=$(python3 - "$TARGET_WIDTH" "$TARGET_HEIGHT" "$TARGET_SAR" <<'PY'
from fractions import Fraction
import sys
sar = Fraction(sys.argv[3])
dar = Fraction(int(sys.argv[1]), int(sys.argv[2])) * sar
print(f"{dar.numerator}:{dar.denominator}")
PY
)

# Apply zoom: output dimensions = source × ZOOM (kept even for libx264).
OUT_WIDTH=$(python3 -c 'import sys; w = int(sys.argv[1]) * int(sys.argv[2]); print(w if w % 2 == 0 else w + 1)' \
    "$LEFT_WIDTH" "$ZOOM")
OUT_HEIGHT=$(python3 -c 'import sys; h = int(sys.argv[1]) * int(sys.argv[2]); print(h if h % 2 == 0 else h + 1)' \
    "$LEFT_HEIGHT" "$ZOOM")

# TOTAL_FRAMES needed by the wipe blend expression (integer, computed via awk)
TOTAL_FRAMES=$(awk -v fps="$LEFT_EFFECTIVE_FPS" -v d="$DURATION" 'BEGIN {printf "%d", fps * d}')

# Deinterlace each input independently when required.  Convert to yuv444p first
# because bwdif cannot operate directly on formats such as NTSC DV's yuv411p.
# Scale to source dims, normalise fps, then zoom to output size.
LEFT_DEINTERLACE=""
RIGHT_DEINTERLACE=""
[[ "$LEFT_SCAN" == "interlaced" ]]  && LEFT_DEINTERLACE="format=yuv444p,bwdif=mode=1:parity=auto:deint=all,"
[[ "$RIGHT_SCAN" == "interlaced" ]] && RIGHT_DEINTERLACE="format=yuv444p,bwdif=mode=1:parity=auto:deint=all,"
SCALE="scale=${TARGET_WIDTH}:${TARGET_HEIGHT},setsar=${TARGET_SAR},fps=${TARGET_FPS},scale=${OUT_WIDTH}:${OUT_HEIGHT}:flags=lanczos,setsar=${TARGET_SAR}"

# ==============================================================================
# 6. Filter Construction
# ==============================================================================
if [ "$WIPE_MODE" = true ]; then
    echo ""
    echo "--- Mode: Animated Wipe (${DURATION}s, ${TOTAL_FRAMES} frames) ---"
    echo "    Left:  $LEFT_LABEL  (from ${L_OFF}s)"
    echo "    Right: $RIGHT_LABEL (from ${R_OFF}s)"
    echo "    FPS:   ${TARGET_FPS}  Source: ${TARGET_WIDTH}x${TARGET_HEIGHT}  Output: ${OUT_WIDTH}x${OUT_HEIGHT} (${ZOOM}×)"
    echo "    SAR:   ${TARGET_SAR}  Display aspect: ${TARGET_DAR}"

    # Wipe blend expression:
    #   X / W = pixel position as fraction of frame width
    #   N / TOTAL_FRAMES = time as fraction of clip duration
    #   Pixels left of the boundary show B (right input); right of it show A (left input).
    #   At t=0 the boundary is at x=0 (full right frame); at t=end it is at x=W
    #   (full left frame). A marker in a separate bottom band shows its position
    #   without placing a distracting blade over the comparison image.
    FILTER="
[0:v]${LEFT_DEINTERLACE}${SCALE},drawtext=text='${LEFT_LABEL}':x=20:y=20:fontsize=24:fontcolor=yellow:box=1:boxcolor=black@0.4[old];
[1:v]${RIGHT_DEINTERLACE}${SCALE},drawtext=text='${RIGHT_LABEL}':x=w-tw-20:y=20:fontsize=24:fontcolor=cyan:box=1:boxcolor=black@0.4[new];
[old][new]blend=all_expr='if(lte(X\,W*N/${TOTAL_FRAMES})\,B\,A)'[wipe];
color=c=black:s=${OUT_WIDTH}x24:r=${TARGET_FPS}:d=${DURATION},format=yuv444p,setsar=${TARGET_SAR}[marker_bg];
color=c=yellow:s=${OUT_WIDTH}x24:r=${TARGET_FPS}:d=${DURATION},format=yuv444p,setsar=${TARGET_SAR}[marker_fg];
[marker_bg][marker_fg]blend=all_expr='if(lte(abs(X-W*N/${TOTAL_FRAMES})\,8)\,B\,A)'[marker];
[wipe][marker]vstack=shortest=1[out]
"
    MAP_OPT=(-map '[out]')

else
    echo ""
    echo "--- Mode: Side-by-Side (${DURATION}s) ---"
    echo "    Left:  $LEFT_LABEL  (from ${L_OFF}s)"
    echo "    Right: $RIGHT_LABEL (from ${R_OFF}s)"
    echo "    FPS:   ${TARGET_FPS}  Source: ${TARGET_WIDTH}x${TARGET_HEIGHT}  Output: ${OUT_WIDTH}x${OUT_HEIGHT} (${ZOOM}×)"
    echo "    SAR:   ${TARGET_SAR}  Display aspect: ${TARGET_DAR}"

    FILTER="
[0:v]${LEFT_DEINTERLACE}${SCALE},drawtext=text='${LEFT_LABEL}':x=20:y=20:fontsize=24:fontcolor=yellow:box=1:boxcolor=black@0.4[l];
[1:v]${RIGHT_DEINTERLACE}${SCALE},drawtext=text='${RIGHT_LABEL}':x=20:y=20:fontsize=24:fontcolor=cyan:box=1:boxcolor=black@0.4[r];
[l][r]hstack[out]
"
    MAP_OPT=(-map '[out]')
fi

# ==============================================================================
# 7. Execution
# ==============================================================================
echo "--- Output: $OUTPUT_FILE ---"

OUTPUT_DIR=$(dirname -- "$OUTPUT_FILE")
OUTPUT_BASE=$(basename -- "$OUTPUT_FILE")
[[ -d "$OUTPUT_DIR" ]] || { echo "[ERROR] Output directory does not exist: $OUTPUT_DIR" >&2; exit 1; }
TEMP_OUTPUT=$(mktemp "${OUTPUT_DIR%/}/.${OUTPUT_BASE}.XXXXXX.mp4")
cleanup() {
    local status=$?
    trap - EXIT
    rm -f -- "$TEMP_OUTPUT"
    exit "$status"
}
trap cleanup EXIT

ffmpeg -y \
    -ss "$L_OFF" -t "$DURATION" -i "$LEFT_INPUT" \
    -ss "$R_OFF" -t "$DURATION" -i "$RIGHT_INPUT" \
    -filter_complex "$FILTER" \
    "${MAP_OPT[@]}" \
    -c:v libx264 -crf "$ENCODE_CRF" -preset veryfast -pix_fmt "$PIX_FMT" \
    -an \
    "$TEMP_OUTPUT"

# ==============================================================================
# 8. Result
# ==============================================================================
if [[ -s "$TEMP_OUTPUT" ]]; then
    chmod 0644 -- "$TEMP_OUTPUT"
    mv -f -- "$TEMP_OUTPUT" "$OUTPUT_FILE"
    trap - EXIT
    FILE_SIZE=$(du -h "$OUTPUT_FILE" | cut -f1)
    echo ""
    echo "[SUCCESS] Comparison saved: $OUTPUT_FILE ($FILE_SIZE)"
    echo "          Left:  $LEFT_INPUT (from ${L_OFF}s)"
    echo "          Right: $RIGHT_INPUT (from ${R_OFF}s)"
    echo "          Duration: ${DURATION}s @ ${TARGET_FPS}fps"
    echo ""
    echo "          To review: vlc --loop $OUTPUT_FILE"
    echo "          To compare another scene: change -t, keep -o ${OFFSET}"
else
    echo ""
    echo "[ERROR] Output file was not created or is empty. Check ffmpeg output above."
    exit 1
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
