#!/bin/bash
# ==============================================================================
# Script Name: dv_split.sh
# Version: 1.0.0
# Purpose:     Split a raw DV file at a specified elapsed time.
#              Works with files captured by capture_tape.sh / capture_passthrough.sh
#              using dvgrab --format raw (produces .dv files, not AVI).
#
# Usage:
#   split_dv.sh --time TIME [OPTIONS] INPUT.dv
#
# TIME formats:
#   HH:MM:SS[.sss]  e.g. 00:12:34.500
#   MM:SS[.sss]     e.g. 12:34.500
#   seconds         e.g. 754 or 754.500
#
# Output:
#   Two files alongside the input, named <stem>_part1.dv and <stem>_part2.dv
#   Output directory can be overridden with -o / --output-dir.
#
# Why dd and not ffmpeg?
#   Raw DV (dvgrab --format raw) stores exactly one DV frame per
#   DV_FRAME_BYTES bytes with no container wrapper, index, or keyframe
#   dependency.  A split at a frame boundary is therefore lossless and
#   instant with dd; no re-encoding is required.
#
# Frame size constants (IEC 61834 / SMPTE 314M):
#   NTSC  29.97 fps  120,000 bytes/frame
#   PAL   25    fps  144,000 bytes/frame
#
# The script auto-detects PAL vs NTSC by probing the file with ffprobe.
# ==============================================================================
{
main() {
set -uo pipefail

VERSION="1.0.0"

# ==============================================================================
# Constants
# ==============================================================================
readonly NTSC_FRAME_BYTES=120000
readonly PAL_FRAME_BYTES=144000
readonly NTSC_FPS_NUM=30000   # 30000/1001 = 29.97...
readonly NTSC_FPS_DEN=1001
readonly PAL_FPS_NUM=25
readonly PAL_FPS_DEN=1

# ==============================================================================
# Dependency preflight
# ==============================================================================
for _cmd in ffprobe bc dd gawk; do
    command -v "$_cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required command not found: $_cmd"
        exit 1
    }
done
unset _cmd

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  dv_split.sh --time TIME [OPTIONS] INPUT.dv

Description:
  Split a raw DV file at the nearest frame boundary using byte-exact copies.
The split is lossless — no re-encoding; frames are copied byte-for-byte.

TIME formats (rounded to the nearest frame):
  HH:MM:SS[.sss]    e.g. 00:12:34.500
  MM:SS[.sss]       e.g. 12:34.500
  seconds           e.g. 754 or 754.500

Options:
  --time TIME           Elapsed time at which to split (required)
  -o, --output-dir DIR   Directory for output files (default: same as input)
  -n, --dry-run          Show what would be done; do not create files
  -h, --help             Show this help
  -V, --version          Show the version and exit.

Output files:
  <stem>_part1.dv   frames 0 .. SPLIT_FRAME-1
  <stem>_part2.dv   frames SPLIT_FRAME .. end

Examples:
  dv_split.sh --time 00:12:34.500 tape_2004.dv
  dv_split.sh --time 754.5 -o /tmp tape_2004.dv
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ==============================================================================
# Argument parsing
# ==============================================================================
OUTPUT_DIR=""
DRY_RUN=0
SPLIT_ARG=""
INPUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --time)
            [[ $# -ge 2 ]] || usage_error "--time requires a time value"
            SPLIT_ARG="$2"; shift 2 ;;
        -o|--output-dir)
            [[ $# -ge 2 ]] || usage_error "$1 requires a directory"
            OUTPUT_DIR="$2"; shift 2 ;;
        -n|--dry-run)
            DRY_RUN=1; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage; exit 0 ;;
        -*)
            usage_error "unknown option: $1" ;;
        *)
            if [[ -n "$INPUT" ]]; then
                usage_error "unexpected argument: $1"
            fi
            INPUT="$1"; shift ;;
    esac
done

[[ -n "$SPLIT_ARG" ]] || usage_error "--time TIME is required"
[[ -n "$INPUT" ]] || usage_error "INPUT.dv is required"

# ==============================================================================
# Input validation
# ==============================================================================
if [[ ! -f "$INPUT" ]]; then
    echo "[ERROR] Input file not found: $INPUT"
    exit 1
fi

FILESIZE=$(stat -c%s "$INPUT")
if [[ "$FILESIZE" -eq 0 ]]; then
    echo "[ERROR] Input file is empty: $INPUT"
    exit 1
fi

# ==============================================================================
# Auto-detect PAL vs NTSC via ffprobe
# ==============================================================================
echo "[Info] Probing: $INPUT"

PROBE_JSON=$(ffprobe -v error \
    -select_streams v:0 \
    -show_entries stream=r_frame_rate,codec_name \
    -of default=noprint_wrappers=1 \
    "$INPUT" 2>&1)

CODEC=$(echo "$PROBE_JSON" | grep '^codec_name=' | cut -d= -f2)
RFRAME=$(echo "$PROBE_JSON" | grep '^r_frame_rate=' | cut -d= -f2)

# r_frame_rate is reported as a fraction, e.g. "30000/1001" or "25/1".
FPS_NUM=$(echo "$RFRAME" | cut -d/ -f1)
FPS_DEN=$(echo "$RFRAME" | cut -d/ -f2)

# Distinguish PAL (25 fps) from NTSC (30000/1001 ≈ 29.97 fps).
# Use integer arithmetic: PAL if num/den rounds to 25.
FPS_INT=$(( FPS_NUM / FPS_DEN ))

if [[ "$FPS_INT" -eq 25 ]]; then
    FRAME_BYTES=$PAL_FRAME_BYTES
    FPS_LABEL="PAL 25fps"
    FPS_NUM=$PAL_FPS_NUM
    FPS_DEN=$PAL_FPS_DEN
elif [[ "$FPS_INT" -eq 29 || "$FPS_INT" -eq 30 ]]; then
    FRAME_BYTES=$NTSC_FRAME_BYTES
    FPS_LABEL="NTSC 29.97fps"
    FPS_NUM=$NTSC_FPS_NUM
    FPS_DEN=$NTSC_FPS_DEN
else
    echo "[ERROR] Unrecognised frame rate from ffprobe: $RFRAME"
    echo "        Only NTSC (29.97fps) and PAL (25fps) raw DV are supported."
    exit 1
fi

# Verify file is an integer number of frames.
if (( FILESIZE % FRAME_BYTES != 0 )); then
    echo "[WARN] File size $FILESIZE is not a multiple of $FRAME_BYTES ($FPS_LABEL)."
    echo "       The file may be truncated or corrupted. Proceeding anyway."
fi

TOTAL_FRAMES=$(( FILESIZE / FRAME_BYTES ))
echo "[Info] Format : $FPS_LABEL  ($CODEC)"
echo "[Info] Frames : $TOTAL_FRAMES  ($(bc <<< "scale=3; $TOTAL_FRAMES * $FPS_DEN / $FPS_NUM") s)"
echo "[Info] Size   : $FILESIZE bytes"

# ==============================================================================
# Convert --time to a frame number
# ==============================================================================

# Helper: convert HH:MM:SS[.sss], MM:SS[.sss], or raw seconds to total elapsed
# seconds. Always print a
# fixed number of decimal places: gawk's default significant-digit formatting
# loses timestamp precision on long captures (the same precaution used by
# dv_trim.sh).
time_to_sec() {
    local value="$1"
    gawk -v t="$value" 'BEGIN {
        n = split(t, a, ":")
        if (n == 3) printf "%.9f", a[1] * 3600 + a[2] * 60 + a[3]
        else if (n == 2) printf "%.9f", a[1] * 60 + a[2]
        else printf "%.9f", t + 0
    }'
}

# Helper: convert seconds (decimal) to nearest frame number.
sec_to_frame() {
    local sec="$1"
    # frame = round(sec * FPS_NUM / FPS_DEN)
    # Do not use bc with scale=0 here: it truncates the division before 0.5 is
    # added and therefore selects the previous frame for part of every frame
    # interval.  This mirrors dv_trim.sh's nearest-frame calculation.
    gawk -v sec="$sec" -v fps_num="$FPS_NUM" -v fps_den="$FPS_DEN" \
        'BEGIN { printf "%.0f\n", int(sec * fps_num / fps_den + 0.5) }'
}

if ! [[ "$SPLIT_ARG" =~ ^[0-9]+([.][0-9]+)?$ ||
        "$SPLIT_ARG" =~ ^[0-9]+:[0-9]{2}([.][0-9]+)?$ ||
        "$SPLIT_ARG" =~ ^[0-9]+:[0-9]{2}:[0-9]{2}([.][0-9]+)?$ ]]; then
    echo "[ERROR] Invalid --time value: $SPLIT_ARG"
    echo "        Use HH:MM:SS, MM:SS, or raw seconds (decimals accepted)."
    exit 1
fi

SEC=$(time_to_sec "$SPLIT_ARG")
SPLIT_FRAME=$(sec_to_frame "$SEC")

# ==============================================================================
# Validate split frame
# ==============================================================================
if [[ "$SPLIT_FRAME" -le 0 ]]; then
    echo "[ERROR] Split frame $SPLIT_FRAME is at or before the start of the file."
    exit 1
fi

if [[ "$SPLIT_FRAME" -ge "$TOTAL_FRAMES" ]]; then
    echo "[ERROR] Split frame $SPLIT_FRAME is at or beyond end of file ($TOTAL_FRAMES frames)."
    exit 1
fi

SPLIT_BYTES=$(( SPLIT_FRAME * FRAME_BYTES ))
PART1_FRAMES=$SPLIT_FRAME
PART2_FRAMES=$(( TOTAL_FRAMES - SPLIT_FRAME ))

# Human-readable durations via bc.
PART1_DUR=$(bc <<< "scale=3; $PART1_FRAMES * $FPS_DEN / $FPS_NUM")
PART2_DUR=$(bc <<< "scale=3; $PART2_FRAMES * $FPS_DEN / $FPS_NUM")

echo "[Info] Split at frame $SPLIT_FRAME  (byte offset $SPLIT_BYTES)"
echo "[Info] Part 1: frames 0..$((SPLIT_FRAME - 1))  ($PART1_FRAMES frames, ${PART1_DUR}s)"
echo "[Info] Part 2: frames ${SPLIT_FRAME}..$((TOTAL_FRAMES - 1))  ($PART2_FRAMES frames, ${PART2_DUR}s)"

# ==============================================================================
# Determine output paths
# ==============================================================================
INPUT_DIR=$(dirname "$INPUT")
STEM=$(basename "$INPUT")
STEM="${STEM%.dv}"   # strip .dv extension if present

if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="$INPUT_DIR"
fi

OUT1="${OUTPUT_DIR}/${STEM}_part1.dv"
OUT2="${OUTPUT_DIR}/${STEM}_part2.dv"

echo "[Info] Output 1: $OUT1"
echo "[Info] Output 2: $OUT2"

# Refuse to clobber existing outputs.
for _out in "$OUT1" "$OUT2"; do
    if [[ -e "$_out" ]]; then
        echo "[ERROR] Output already exists: $_out"
        echo "        Remove it or choose a different --output-dir."
        exit 1
    fi
done
unset _out

# ==============================================================================
# Dry-run exit
# ==============================================================================
if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[Dry-run] No files written."
    exit 0
fi

# ==============================================================================
# Pre-flight: verify the output filesystem has enough free space.
# df -k reports available blocks in 1024-byte units; convert to bytes.
# We need FILESIZE bytes total (part1 + part2 = original file size).
# ==============================================================================
AVAIL_KB=$(df -k "$OUTPUT_DIR" | awk 'NR==2 {print $4}')
AVAIL_BYTES=$(( AVAIL_KB * 1024 ))
if [[ "$AVAIL_BYTES" -lt "$FILESIZE" ]]; then
    echo "[ERROR] Not enough space in $OUTPUT_DIR"
    echo "        Need : $FILESIZE bytes"
    echo "        Available: $AVAIL_BYTES bytes"
    exit 1
fi

# ==============================================================================
# Split with dd
#
# Part 1: bytes 0 .. SPLIT_BYTES-1
#   dd reads SPLIT_BYTES bytes from the start of INPUT.
#   bs=FRAME_BYTES so the kernel does PART1_FRAMES single-frame reads — no
#   partial-frame buffering, no seek.
#
# Part 2: bytes SPLIT_BYTES .. end
#   dd skips SPLIT_FRAME blocks of FRAME_BYTES each (skip=), then copies
#   the remainder.  conv=notrunc is omitted because OUT2 is a new file.
#
# dd exit status is checked explicitly; 2>&1 alone does not propagate it
# through the pipeline when status=progress is in use.
# After each dd, the output file size is verified against the expected byte
# count so that a silent partial write (e.g. filesystem full mid-copy) is
# caught immediately rather than leaving a truncated file behind.
# ==============================================================================

# Helper: run dd and verify the output file reached the expected size.
# Args: $1=expected_bytes  $2=label  -- remaining args are passed to dd.
dd_verified() {
    local expected_bytes="$1"
    local label="$2"
    shift 2

    echo ""
    echo "[Split] Writing ${label}..."
    if ! dd "$@" status=progress 2>&1; then
        echo "[ERROR] dd failed writing ${label}."
        exit 1
    fi

    # Extract the output file path from the dd arguments (of=...).
    local outfile=""
    for arg in "$@"; do
        case "$arg" in of=*) outfile="${arg#of=}" ;; esac
    done

    local actual_bytes
    actual_bytes=$(stat -c%s "$outfile" 2>/dev/null || echo 0)
    if [[ "$actual_bytes" -ne "$expected_bytes" ]]; then
        echo "[ERROR] ${label} is incomplete: expected $expected_bytes bytes, got $actual_bytes bytes."
        echo "        The output filesystem may have run out of space."
        echo "        Partial file left at: $outfile"
        exit 1
    fi
}

PART1_BYTES=$(( PART1_FRAMES * FRAME_BYTES ))
PART2_BYTES=$(( PART2_FRAMES * FRAME_BYTES ))

dd_verified "$PART1_BYTES" "part 1" \
    if="$INPUT" of="$OUT1" \
    bs="$FRAME_BYTES" \
    count="$PART1_FRAMES"

dd_verified "$PART2_BYTES" "part 2" \
    if="$INPUT" of="$OUT2" \
    bs="$FRAME_BYTES" \
    skip="$SPLIT_FRAME"

# Both parts keep the source's file time, as dv_trim.sh's output does: a
# capture's mtime says when its tape was digitised, not when it was split.
touch -r "$INPUT" "$OUT1" "$OUT2"

echo ""
echo "[Done]"
echo "  Part 1: $(stat -c%s "$OUT1") bytes  →  $OUT1"
echo "  Part 2: $(stat -c%s "$OUT2") bytes  →  $OUT2"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
