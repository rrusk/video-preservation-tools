#!/usr/bin/env bash
# ==============================================================================
# Script Name: extract_boundary_frames.sh
# Description: Extracts a small window of frames around a timestamp as PNG
#              images, with each frame's exact original-file timestamp
#              (pts, in seconds) burned into the top-left corner. Intended
#              for visually pinpointing an exact cut frame for dv_trim.sh's
#              --start/--end, when mpv's OSD time display isn't trustworthy
#              to single-frame accuracy (a couple of frames of OSD slop is
#              normal -- this gives an exact, file-relative answer instead).
#
#              Also prints a table of every frame in the window with its
#              exact pts, in both raw-seconds and HH:MM:SS.ffffff form --
#              once you've picked the cut frame by eye, hand its pts
#              directly to dv_trim.sh's --start or --end (same value works
#              for either; see Notes for why).
#
#              Output always overwrites /tmp/boundary_frames.
#
# Usage:
#   extract_boundary_frames.sh --center TIME --frames N <input.dv>
#
# Arguments:
#   --center TIME   Approximate timestamp to center the window on (from
#                    mpv's OSD, etc). HH:MM:SS, MM:SS, or raw seconds.
#   --frames N      Total number of frames to extract, centered on --center
#                    (roughly N/2 frames before and after). Default: 15.
#   input            Source .dv file (assumes NTSC 30000/1001 fps).
#
# Output:
#   /tmp/boundary_frames/frame_0001.png, frame_0002.png, ...
#   Each has its exact pts (seconds, matching ffprobe's
#   best_effort_timestamp_time) burned into the top-left corner.
#
#   A printed table maps each frame_NNNN.png to its pts (raw seconds and
#   HH:MM:SS.ffffff) -- the value to hand dv_trim.sh directly for --start
#   or --end once you've picked the cut frame from the images. dv_trim.sh
#   accepts either form; both columns are shown for convenience when
#   cross-checking against mpv's OSD or handwritten notes.
#
# Example:
#   extract_boundary_frames.sh --center 00:37:17.03 --frames 15 \
#       hi8_tape1_original_20260626_131626.dv
#
# Notes:
#   - Uses -copyts so the burned-in pts is the file's own absolute
#     timestamp, not reset to 0 -- directly comparable to ffprobe output
#     and to dv_trim.sh --start/--end values.
#   - Uses -vsync 0 rather than -fps_mode (older ffmpeg compatibility).
#   - Assumes NTSC 30000/1001 fps for the frame-count -> time-window
#     conversion. PAL support would need a --pal flag; not added since
#     this project's tapes are all NTSC Hi8/VHS.
#   - --start and --end: use the relevant frame's own pts directly, no
#     midpoint. dv_trim.sh's DV path (dd-based, byte-exact) rounds both to
#     the NEAREST frame -- there's no floor/ceiling/GOP-snapping ambiguity
#     the way there was with ffmpeg's -ss/-t on MPEG-2, since DV is
#     all-intra and every frame is independently addressable by exact byte
#     offset. Confirmed directly in dv_trim.sh's own DV-path comment.
#       --start: pts of the first frame you want kept.
#       --end:   pts of the LAST frame you want kept (not the first
#                unwanted one) -- same rule as --start, read straight off
#                the table.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

OUTDIR="/tmp/boundary_frames"
NTSC_FRAME_DUR="1001/30000"

# ------------------------------------------------------------------------------
# Dependency check
# ------------------------------------------------------------------------------
for cmd in ffmpeg ffprobe gawk; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required tool not found: $cmd"
        exit 1
    }
done

# ------------------------------------------------------------------------------
# Usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage:
  extract_boundary_frames.sh --center TIME [OPTIONS] INPUT.dv

Description:
  Extract timestamp-labelled DV frames around an approximate cut point.

Options:
      --center TIME     Approximate center timestamp (required).
      --frames N       Number of frames (default: 15).
  -h, --help           Show this help and exit.
  -V, --version        Show the version and exit.

Output:
  ${OUTDIR}/frame_NNNN.png; this disposable directory is replaced each run.

Dependencies:
  ffmpeg, ffprobe, and gawk
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
CENTER=""
FRAMES=15
INPUT=""

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --center)
            [[ $# -ge 2 ]] || usage_error "--center requires a time value"
            CENTER="$2"
            shift 2
            ;;
        --frames)
            [[ $# -ge 2 ]] || usage_error "--frames requires a number"
            FRAMES="$2"
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            if [[ -z "$INPUT" ]]; then
                INPUT="$1"
            else
                usage_error "unexpected argument: $1"
            fi
            shift
            ;;
    esac
done

[[ -n "$CENTER" ]] || usage_error "--center TIME is required"
[[ -n "$INPUT" ]] || usage_error "INPUT.dv is required"
[[ -f "$INPUT" ]] || { echo "[ERROR] File not found: $INPUT"; exit 1; }

if ! [[ "$FRAMES" =~ ^[0-9]+$ ]] || [[ "$FRAMES" -lt 1 ]]; then
    echo "[ERROR] --frames must be a positive integer: $FRAMES"
    exit 1
fi

# ------------------------------------------------------------------------------
# Convert --center to seconds (HH:MM:SS, MM:SS, or raw seconds -- same
# convention as dv_trim.sh's to_seconds).
# ------------------------------------------------------------------------------
to_seconds() {
    local T="$1"
    gawk -v t="$T" 'BEGIN {
        n = split(t, a, ":")
        if (n == 3) printf "%.9f", a[1]*3600 + a[2]*60 + a[3]
        else if (n == 2) printf "%.9f", a[1]*60 + a[2]
        else printf "%.9f", t + 0
    }'
}
CENTER_SECS=$(to_seconds "$CENTER")

# ------------------------------------------------------------------------------
# Helper: convert raw seconds back to HH:MM:SS.ffffff, for display alongside
# the raw-seconds value -- both forms are valid dv_trim.sh --start/--end
# arguments (it accepts either, per its own to_seconds), this is purely so
# the printed table is easy to cross-check against mpv's OSD or handwritten
# notes, which are usually in HH:MM:SS form.
# ------------------------------------------------------------------------------
secs_to_hms() {
    local S="$1"
    gawk -v s="$S" 'BEGIN {
        h = int(s / 3600)
        m = int((s - h*3600) / 60)
        sec = s - h*3600 - m*60
        printf "%02d:%02d:%09.6f", h, m, sec
    }'
}

# ------------------------------------------------------------------------------
# Compute the seek window: --frames total, centered on CENTER_SECS, using
# the NTSC frame duration. Half the frames before, half after (extra frame
# from odd counts goes after the center).
# ------------------------------------------------------------------------------
WINDOW=$(gawk -v c="$CENTER_SECS" -v n="$FRAMES" -v fd="$NTSC_FRAME_DUR" 'BEGIN {
    split(fd, parts, "/")
    frame_dur = parts[1] / parts[2]
    half_before = int(n / 2)
    half_after  = n - half_before
    start = c - (half_before * frame_dur)
    if (start < 0) start = 0
    end   = c + (half_after * frame_dur)
    printf "%.6f %.6f", start, end
}')
SEEK_START=$(echo "$WINDOW" | cut -d' ' -f1)
SEEK_END=$(echo "$WINDOW" | cut -d' ' -f2)

echo "Center:   ${CENTER} (${CENTER_SECS}s)"
echo "Window:   ${SEEK_START}s to ${SEEK_END}s (~${FRAMES} frames)"
echo "Output:   ${OUTDIR}/ (overwriting any previous contents)"

# ------------------------------------------------------------------------------
# Reset output directory.
# ------------------------------------------------------------------------------
rm -rf "$OUTDIR"
mkdir -p "$OUTDIR"

# ------------------------------------------------------------------------------
# Extract frames with absolute pts burned in.
#
# -copyts preserves the input file's own timestamps through the seek, so
# the burned-in %{pts} matches ffprobe's best_effort_timestamp_time exactly
# -- directly usable as a dv_trim.sh --start/--end value.
#
# -vsync 0 used instead of -fps_mode (this project's ffmpeg predates that
# option); the deprecation warning ffmpeg prints for -vsync 0 is harmless.
# ------------------------------------------------------------------------------
ffmpeg -hide_banner -loglevel warning -copyts \
    -ss "$SEEK_START" -i "$INPUT" \
    -to "$SEEK_END" \
    -vf "drawtext=text='%{pts}':x=10:y=10:fontsize=20:fontcolor=yellow:box=1:boxcolor=black" \
    -vsync 0 "${OUTDIR}/frame_%04d.png"

COUNT=$(find "$OUTDIR" -maxdepth 1 -type f -name 'frame_*.png' -printf . | wc -c)
if [[ "$COUNT" -eq 0 ]]; then
    echo "[ERROR] No frames were extracted -- check --center is within the file." >&2
    exit 1
fi
echo "Extracted ${COUNT} frame(s) to ${OUTDIR}/"
echo ""

# ------------------------------------------------------------------------------
# Read back the exact pts of each extracted frame.
#
# A PNG has no embedded timestamp -- the burned-in text is pixels, not
# metadata -- so pts can't be read from the PNGs themselves. Ground truth
# instead comes from ffprobe reading the SAME INPUT FILE over the SAME
# seek window used for extraction above; with -copyts semantics matching
# (ffprobe's best_effort_timestamp_time is the absolute file pts, same
# value drawtext burned into each frame), the Nth line here corresponds
# exactly to frame_<N>.png.
# ------------------------------------------------------------------------------
mapfile -t PTS_VALUES < <(ffprobe -v error -select_streams v:0 \
    -show_entries frame=best_effort_timestamp_time \
    -read_intervals "${SEEK_START}%${SEEK_END}" \
    -of default=nw=1:nk=1 "$INPUT")

if [[ "${#PTS_VALUES[@]}" -ne "$COUNT" ]]; then
    echo "[WARN] ffprobe found ${#PTS_VALUES[@]} frame(s) in the window but" >&2
    echo "       ${COUNT} PNG(s) were extracted -- frame/pts pairing below" >&2
    echo "       may be misaligned. Trust the pts burned into each PNG over" >&2
    echo "       this table if they disagree." >&2
fi

echo "Frame           PTS (s)       HH:MM:SS.ffffff"
echo "--------------  ------------  -------------------"
total=${#PTS_VALUES[@]}
for (( i=0; i<total; i++ )); do
    pts="${PTS_VALUES[$i]}"
    frame_name=$(printf "frame_%04d.png" "$((i+1))")
    hms=$(secs_to_hms "$pts")
    printf "%-14s  %-12s  %s\n" "$frame_name" "$pts" "$hms"
done
echo ""
echo "--start: pts of the first frame you want kept."
echo "--end:   pts of the LAST frame you want kept -- NOT the first unwanted"
echo "         one. Same rule as --start (dv_trim.sh rounds --end to the"
echo "         nearest frame, same as --start; no midpoint needed -- see"
echo "         script header Notes)."
echo ""
echo "Frames written to: ${OUTDIR}/ (${COUNT} file(s), frame_0001.png ... frame_$(printf '%04d' "$COUNT").png)"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
