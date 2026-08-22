#!/usr/bin/env bash
# Version: 1.0.0
#
# Extract every decoded video frame around an approximate MPG/MPEG-PS
# boundary so the exact first or last wanted frame can be selected for
# dvd_trim.sh.
#
# Workflow:
#   1. Read an approximate position from mpv with --center.
#   2. Extract every frame in a small window around it.
#   3. Inspect the PNGs in order.
#   4. Pass the PTS of the FIRST wanted frame to dvd_trim.sh --start, or
#      the PTS of the LAST wanted frame to dvd_trim.sh --end.
#
# Keyframes are marked in the table and frames.tsv for information only.
# dvd_trim.sh decides which GOP to retain for --start.

{
SCRIPT_VERSION="1.0.0"
OUTDIR="/tmp/mpg_boundary_frames"
DEFAULT_WINDOW="2"
SEEK_MARGIN="2"
NORM_MARGIN="10"
KEYFRAME_TOLERANCE="0.005"

main() {
set -euo pipefail

usage() {
    cat <<USAGE
Usage:
  extract_mpg_boundary_frames.sh --center TIME [--window SECONDS] INPUT.mpg

Options:
  --center TIME
      Approximate boundary position as shown by mpv. Accepts HH:MM:SS,
      MM:SS, or raw seconds.

  --window SECONDS
      Seconds to inspect before and after --center. Default: ${DEFAULT_WINDOW}.

  -h, --help
  -V, --version
      Show this help.

Output:
  ${OUTDIR}/frame_NNNN.png
  ${OUTDIR}/frames.tsv

Each PNG has its raw source PTS burned into the image. KEYFRAME is marked in
frames.tsv and in the printed table when the frame begins a GOP.

Use with dvd_trim.sh:
  --start: choose the PTS of the FIRST frame containing wanted content.
  --end:   choose the PTS of the LAST frame containing wanted content.

The value passed to --start is exact identification of the wanted frame, but
stream-copy trimming begins at the GOP containing it. If the opening loses or
damages wanted pictures, repeat dvd_trim.sh with --start-previous-gop.
The frame passed to --end is retained; the trim ends immediately after it.
USAGE
}

CENTER=""
WINDOW="$DEFAULT_WINDOW"
INPUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --center)
            [[ -n "${2:-}" ]] || { echo "[ERROR] --center requires a value." >&2; exit 1; }
            CENTER="$2"
            shift 2
            ;;
        --window)
            [[ -n "${2:-}" ]] || { echo "[ERROR] --window requires a value." >&2; exit 1; }
            WINDOW="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -V|--version)
            printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1" >&2
            usage >&2
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            if [[ -n "$INPUT" ]]; then
                echo "[ERROR] Unexpected argument: $1" >&2
                exit 1
            fi
            INPUT="$1"
            shift
            ;;
    esac
done

[[ -n "$CENTER" ]] || { echo "[ERROR] --center is required." >&2; usage >&2; exit 1; }
[[ -n "$INPUT" ]] || { echo "[ERROR] Input file is required." >&2; usage >&2; exit 1; }
[[ -f "$INPUT" ]] || { echo "[ERROR] File not found: $INPUT" >&2; exit 1; }

for cmd in ffmpeg ffprobe awk grep stat sort find; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required tool not found: $cmd" >&2
        exit 1
    }
done

if ! awk -v w="$WINDOW" 'BEGIN { exit !(w > 0) }'; then
    echo "[ERROR] --window must be greater than zero." >&2
    exit 1
fi

to_seconds() {
    awk -v t="$1" 'BEGIN {
        n = split(t, a, ":")
        if (n == 3) printf "%.6f", a[1]*3600 + a[2]*60 + a[3]
        else if (n == 2) printf "%.6f", a[1]*60 + a[2]
        else printf "%.6f", t + 0
    }'
}

secs_to_hms() {
    awk -v s="$1" 'BEGIN {
        h = int(s / 3600)
        m = int((s - h*3600) / 60)
        sec = s - h*3600 - m*60
        printf "%02d:%02d:%09.6f", h, m, sec
    }'
}

CENTER_MPV=$(to_seconds "$CENTER")
INPUT_START_TIME=$(ffprobe -v error -show_entries format=start_time \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT" | head -n1 | tr -d ',[:space:]')
if [[ -z "$INPUT_START_TIME" || "$INPUT_START_TIME" == "N/A" ]]; then
    echo "[WARN] Could not determine format start_time; assuming 0." >&2
    INPUT_START_TIME="0"
fi

CENTER_RAW=$(awk -v c="$CENTER_MPV" -v s="$INPUT_START_TIME" 'BEGIN { printf "%.6f", c+s }')
WIN_START=$(awk -v c="$CENTER_RAW" -v w="$WINDOW" 'BEGIN { v=c-w; printf "%.6f", (v<0?0:v) }')
WIN_END=$(awk -v c="$CENTER_RAW" -v w="$WINDOW" 'BEGIN { printf "%.6f", c+w }')
NORM_LIMIT=$(awk -v e="$WIN_END" -v m="$NORM_MARGIN" 'BEGIN { printf "%.6f", e+m }')

WORKDIR=$(mktemp -d "$(dirname "$INPUT")/.extract_mpg_boundary.XXXXXX")
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

ext="${INPUT##*.}"
NORM_INPUT="$WORKDIR/normalized.${ext}"

printf 'extract_mpg_boundary_frames.sh version %s\n' "$SCRIPT_VERSION"
printf 'Input:             %s\n' "$INPUT"
printf 'mpv center:        %s (%ss)\n' "$CENTER" "$CENTER_MPV"
printf 'stream start PTS:  %ss\n' "$INPUT_START_TIME"
printf 'raw center PTS:    %ss\n' "$CENTER_RAW"
printf 'frame window:      %ss to %ss\n' "$WIN_START" "$WIN_END"
printf 'output:            %s\n' "$OUTDIR"

echo "Normalizing timestamps through the inspection window..."
ffmpeg -hide_banner -loglevel warning -y \
    -fflags +genpts -i "$INPUT" -c copy -t "$NORM_LIMIT" \
    -f vob "$NORM_INPUT"
[[ -s "$NORM_INPUT" ]] || { echo "[ERROR] Normalization produced an empty file." >&2; exit 1; }

# Packet-level keyframe PTS values are inexpensive to obtain and are only
# used to annotate the all-frame output. No separate keyframe images are made.
# Keep malformed keyframe records long enough to count and report them: they
# are skipped safely, but can indicate corruption, truncation, or a bad splice.
mapfile -t KEYFRAME_RECORDS < <(
    ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 "$NORM_INPUT" |
    tr ',' ' ' |
    awk '$2 ~ /K/ { print $1 }'
)

KEYFRAME_PTS=()
MALFORMED_KEYFRAME_PTS=0
for pts in "${KEYFRAME_RECORDS[@]}"; do
    if [[ "$pts" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        if awk -v p="$pts" -v a="$WIN_START" -v b="$WIN_END" \
            'BEGIN { exit !(p >= a && p <= b) }'; then
            KEYFRAME_PTS+=( "$pts" )
        fi
    else
        MALFORMED_KEYFRAME_PTS=$((MALFORMED_KEYFRAME_PTS + 1))
    fi
done

if [[ "$MALFORMED_KEYFRAME_PTS" -gt 0 ]]; then
    echo "[WARN] Skipped ${MALFORMED_KEYFRAME_PTS} keyframe packet(s) with missing or" >&2
    echo "       malformed PTS while scanning through the inspection region." >&2
    echo "       This can indicate corruption, truncation, or a damaged splice." >&2
    echo "       Consider checking the source with dvd_rescue_encode.sh." >&2
fi

# Normal DVD MPEG-2 GOP spacing is usually around 0.3-0.6s. A much denser
# keyframe pattern can be legitimate at scene changes, but can also indicate
# corruption or an anomalous splice. Warn only; frame extraction continues.
if [[ "${#KEYFRAME_PTS[@]}" -ge 2 ]]; then
    AVG_KEYFRAME_SPACING=$(printf '%s\n' "${KEYFRAME_PTS[@]}" | awk '
        NR == 1 { first=$1; prev=$1; next }
        { total += $1-prev; prev=$1; count++ }
        END { if (count > 0) printf "%.3f", total/count }
    ')
    if awk -v s="$AVG_KEYFRAME_SPACING" 'BEGIN { exit !(s < 0.15) }'; then
        echo "[WARN] Average keyframe spacing in this window is ${AVG_KEYFRAME_SPACING}s," >&2
        echo "       much denser than typical DVD MPEG-2 GOP spacing (~0.3-0.6s)." >&2
        echo "       Scene changes can cause this, but corruption or a splice can too." >&2
        echo "       Consider checking the source with dvd_rescue_encode.sh." >&2
    fi
fi

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR"

SEEK_TARGET=$(awk -v s="$WIN_START" -v m="$SEEK_MARGIN" 'BEGIN { v=s-m; printf "%.6f", (v<0?0:v) }')
FFLOG="$WORKDIR/ffmpeg_frames.log"

echo "Decoding every frame in the window..."
ffmpeg -hide_banner -loglevel info -copyts -ss "$SEEK_TARGET" -i "$NORM_INPUT" \
    -vf "select=between(t\,${WIN_START}\,${WIN_END}),showinfo,drawtext=text='%{pts}':x=10:y=10:fontsize=20:fontcolor=yellow:box=1:boxcolor=black" \
    -vsync 0 -y "$OUTDIR/frame_%04d.png" >"$FFLOG" 2>&1

# showinfo renders pts_time with only six significant digits (for example,
# 4.47063), while drawtext's %{pts} label uses six digits after the decimal
# (4.470633).  Derive the table value from showinfo's lossless integer PTS and
# exact filter-link time base so the PNG, terminal table, and TSV agree.
SHOWINFO_TIME_BASE=$(grep -m1 -oP 'config in time_base: \K[0-9]+/[0-9]+' "$FFLOG" || true)
if [[ -z "$SHOWINFO_TIME_BASE" ]]; then
    SHOWINFO_TIME_BASE=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=time_base -of default=noprint_wrappers=1:nokey=1 \
        "$NORM_INPUT" | head -n1 | tr -d ',[:space:]')
fi
if [[ ! "$SHOWINFO_TIME_BASE" =~ ^[0-9]+/[0-9]+$ ]]; then
    echo "[ERROR] Could not determine the decoded-frame time base." >&2
    exit 1
fi
IFS=/ read -r TIME_BASE_NUM TIME_BASE_DEN <<< "$SHOWINFO_TIME_BASE"
mapfile -t FRAME_PTS_TICKS < <(grep -oP ' pts:[[:space:]]*\K-?[0-9]+' "$FFLOG")
mapfile -t FRAME_PTS < <(
    printf '%s\n' "${FRAME_PTS_TICKS[@]}" |
        awk -v n="$TIME_BASE_NUM" -v d="$TIME_BASE_DEN" \
            '{ printf "%.6f\n", $1 * n / d }'
)
mapfile -t FRAME_FILES < <(find "$OUTDIR" -maxdepth 1 -type f -name 'frame_*.png' | sort)

if [[ ${#FRAME_FILES[@]} -eq 0 ]]; then
    echo "[ERROR] No frames were extracted. Increase --window or verify --center." >&2
    exit 1
fi

if [[ ${#FRAME_FILES[@]} -ne ${#FRAME_PTS[@]} ]]; then
    echo "[ERROR] Extracted ${#FRAME_FILES[@]} PNGs but parsed ${#FRAME_PTS[@]} frame PTS values." >&2
    echo "        Refusing to print a potentially misaligned frame table." >&2
    exit 1
fi

is_keyframe() {
    local pts="$1" kf
    for kf in "${KEYFRAME_PTS[@]}"; do
        if awk -v a="$pts" -v b="$kf" -v tol="$KEYFRAME_TOLERANCE" \
            'BEGIN { d=a-b; if(d<0)d=-d; exit !(d<tol) }'; then
            return 0
        fi
    done
    return 1
}

TSV="$OUTDIR/frames.tsv"
printf 'filename\tpts_seconds\thms\toffset_from_center_seconds\tkeyframe\n' > "$TSV"

echo
echo "Frame table (${#FRAME_FILES[@]} frames):"
printf '%-15s %-13s %-17s %-11s %s\n' "Frame" "PTS (s)" "HH:MM:SS" "Offset" "Marker"
printf '%-15s %-13s %-17s %-11s %s\n' "---------------" "-------------" "-----------------" "-----------" "---------"

for i in "${!FRAME_FILES[@]}"; do
    file="${FRAME_FILES[$i]}"
    name=$(basename "$file")
    pts="${FRAME_PTS[$i]}"
    hms=$(secs_to_hms "$pts")
    offset=$(awk -v p="$pts" -v c="$CENTER_RAW" 'BEGIN { printf "%+.3f", p-c }')
    marker=""
    keyflag="no"
    if is_keyframe "$pts"; then
        marker="KEYFRAME"
        keyflag="yes"
    fi
    printf '%-15s %-13s %-17s %10ss %s\n' "$name" "$pts" "$hms" "$offset" "$marker"
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$pts" "$hms" "$offset" "$keyflag" >> "$TSV"
done

# Retain the old size-jump idea only as a clearly-labelled visual hint. It
# is not used to choose a trim point and can be wrong for fades or titles.
mapfile -t FRAME_SIZES < <(for f in "${FRAME_FILES[@]}"; do stat -c%s "$f"; done)
JUMP_INDEX=""
if [[ ${#FRAME_SIZES[@]} -ge 2 ]]; then
    JUMP_INDEX=$(printf '%s\n' "${FRAME_SIZES[@]}" | awk '
        NR==1 { prev=$1; next }
        {
            ratio=(prev>0 ? $1/prev : 0)
            if (ratio>3 && $1>10240 && ratio>best) {
                best=ratio; idx=NR-1
            }
            prev=$1
        }
        END { if (idx!="") print idx }
    ')
fi

echo
if [[ -n "$JUMP_INDEX" ]]; then
    echo "Possible black-to-content transition (heuristic only):"
    echo "  $(basename "${FRAME_FILES[$JUMP_INDEX]}")  PTS=${FRAME_PTS[$JUMP_INDEX]}"
    echo "  Confirm visually; fades, titles, flashes, or noisy black can mislead it."
fi

echo "Boundary selection workflow:"
echo "  Start: choose the FIRST frame containing wanted content and pass its PTS"
echo "         to dvd_trim.sh --start. The trim begins at the GOP containing it."
echo "         If wanted opening pictures are missing or damaged, repeat with"
echo "         --start-previous-gop."
echo "  End:   choose the LAST frame containing wanted content and pass its PTS"
echo "         to dvd_trim.sh --end. That selected frame is retained."
echo
echo "Frames: $OUTDIR/frame_NNNN.png"
echo "Table:  $TSV"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
