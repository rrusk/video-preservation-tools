#!/bin/bash
# ==============================================================================
# Script Name: avi_to_dv.sh
# Description: Extracts the DV packet payload from a DV AVI byte-for-byte,
#              without passing it through FFmpeg's DV muxer.  No decode,
#              re-encode, or DV auxiliary-metadata regeneration is performed.
#
#              The original .avi file is left untouched.  Delete it manually
#              once the .dv output has been verified.
#
# Usage:
#   ./avi_to_dv.sh <input.avi> [output.dv]
#
# Arguments:
#   input.avi    Source DV1 AVI file.
#   output.dv    Optional. Defaults to <stem>.dv alongside input.
#
# Examples:
#   ./avi_to_dv.sh capture001.avi
#   ./avi_to_dv.sh capture001.avi /archive/capture001.dv
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  avi_to_dv.sh [OPTIONS] INPUT.avi [OUTPUT.dv]

Description:
  Extract the AVI's DV video packet payloads directly into a raw .dv file.
  FFmpeg demuxes the AVI, but the generic data muxer writes each DV packet
  unchanged, avoiding the DV muxer's metadata regeneration.

Arguments:
  INPUT.avi             Source DV AVI.
  OUTPUT.dv             Output path (default: INPUT stem with .dv).

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Dependencies:
  ffmpeg and gawk
EOF
}

{
main() {
set -euo pipefail

VERSION="1.0.0"

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

if [[ ${1:-} == -V || ${1:-} == --version ]]; then
    printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then usage; exit 0; fi
[[ "${1:-}" != "--" ]] || shift
[[ "${1:-}" != -* ]] || usage_error "unknown option: $1"
(( $# == 1 || $# == 2 )) || usage_error "INPUT.avi and at most one OUTPUT.dv are required"

for cmd in ffmpeg ffprobe gawk; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "[ERROR] Required: $cmd"; exit 1; }
done

INPUT="$1"

[[ -f "$INPUT" ]] || { echo "[ERROR] File not found: $INPUT"; exit 1; }

if [[ $# -eq 2 ]]; then
    OUTPUT="$2"
else
    dir=$(dirname -- "$INPUT")
    base=$(basename -- "$INPUT")
    OUTPUT="${dir}/${base%.*}.dv"
fi

[[ "$INPUT" -ef "$OUTPUT" ]] && { echo "[ERROR] Output is same file as input."; exit 1; }
[[ -e "$OUTPUT" ]] && { echo "[ERROR] Output already exists: $OUTPUT"; exit 1; }

# Count the source frames before converting. A DV stream is a fixed number of
# bytes per frame, so the output can be verified exactly rather than trusted:
# ffmpeg exiting 0 does not by itself mean every frame arrived. Frames lost in
# a conversion are invisible afterwards -- the result plays, and is simply
# shorter than the tape.
# The DV muxer used to refuse a non-DV stream outright ("Can't initialize DV
# format!"). The data muxer writes whatever packets it is handed, so that
# check is gone: pointed at an MPEG-4 AVI it produces a .dv full of MPEG-4.
# The frame-count verification below still catches it, but reports a truncated
# stream, which sends you looking for a disk or read error that is not there.
# Checking the codec says what is actually wrong, before anything is written.
SOURCE_CODEC=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
    -of default=nw=1:nk=1 "$INPUT" 2>/dev/null) || true
if [[ "$SOURCE_CODEC" != "dvvideo" ]]; then
    echo "[ERROR] Not a DV stream: $INPUT" >&2
    echo "        Video codec is '${SOURCE_CODEC:-unknown}', expected 'dvvideo'." >&2
    echo "        This tool copies DV packets; it cannot convert other codecs." >&2
    exit 1
fi

SOURCE_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$INPUT" 2>/dev/null) || true
[[ "$SOURCE_FRAMES" =~ ^[0-9]+$ ]] && (( SOURCE_FRAMES > 0 )) || {
    echo "[ERROR] Could not count the DV frames in: $INPUT" >&2
    echo "        Refusing to convert without a number to verify against." >&2
    exit 1
}

# NTSC DV is 120,000 bytes per frame and PAL is 144,000, with no exceptions and
# no variable-length frames, so the output frame count is exact arithmetic on
# its size rather than another probe of the file just written.
DV_FRAME_BYTES=120000
SOURCE_HEIGHT=$(ffprobe -v error -select_streams v:0 -show_entries stream=height \
    -of default=nw=1:nk=1 "$INPUT" 2>/dev/null) || true
[[ "$SOURCE_HEIGHT" == 576 ]] && DV_FRAME_BYTES=144000

echo "Input:    $INPUT"
echo "Output:   $OUTPUT"
echo "Frames:   $SOURCE_FRAMES to convert (${DV_FRAME_BYTES} bytes each)"
echo "Started:  $(date)"

# Extract the DV packet payloads without using FFmpeg's DV muxer.  This is
# deliberately different from "-f dv": the DV muxer may regenerate subcode/VAUX
# metadata even with -c:v copy.  The generic data muxer accepts a single stream
# of any codec and writes packet payloads directly, so the original 120,000-byte
# NTSC (or 144,000-byte PAL) DV packets from the AVI are concatenated unchanged.
# Embedded DIF audio and all original DV auxiliary metadata therefore stay in
# the packet bytes exactly as stored in the AVI.
#
# -map 0:v:0: select only the AVI's DV stream.
# -c:v copy:  pass the compressed DV packets without decoding/re-encoding.
# -an:         exclude separately exposed AVI PCM streams.
# -f data:     write each selected packet payload directly; do NOT invoke the
#              DV muxer and its metadata injection.
# -stats:      emit progress to stderr using \r to overwrite the line in place.
# -loglevel warning: suppress info messages; keep warnings and -stats output.
#
# gawk splits on \r (RS="\r") since ffmpeg's -stats lines are \r-terminated.
# Each \r record may contain \n-embedded sublines (e.g. a warning followed by
# a stats update), so we split on \n and process sublines individually.
if ! stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats \
    -i "$INPUT" \
    -map 0:v:0 \
    -c:v copy \
    -an \
    -f data \
    "$OUTPUT" 2>&1 | gawk '
    BEGIN { RS = "\r" }
    {
        n = split($0, sublines, "\n")
        for (i = 1; i <= n; i++) {
            line = sublines[i]
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if (line == "") continue

            if (line ~ /^frame=/) {
                printf "\r  %s", line
                fflush()
            } else {
                printf "\n  %s\n", line
                fflush()
            }
        }
    }
'; then
    # ffmpeg creates the destination before writing its header. Do not leave a
    # zero-byte or partial file that makes the next attempt fail the script's
    # existing "output already exists" safety check.
    rm -f -- "$OUTPUT"
    echo "[ERROR] Conversion failed; incomplete output removed: $OUTPUT" >&2
    exit 1
fi

# Verify the conversion rather than trusting ffmpeg's exit status. Two things
# are checked, and they fail differently: a size that is not a whole number of
# frames means the stream was truncated mid-frame, and a whole but wrong number
# means frames were dropped.
OUTPUT_BYTES=$(stat -c%s "$OUTPUT" 2>/dev/null) || OUTPUT_BYTES=0
if (( OUTPUT_BYTES % DV_FRAME_BYTES != 0 )); then
    rm -f -- "$OUTPUT"
    echo "[ERROR] Output is ${OUTPUT_BYTES} bytes, not a whole number of" >&2
    echo "        ${DV_FRAME_BYTES}-byte DV frames -- the stream was truncated" >&2
    echo "        mid-frame. Incomplete output removed: $OUTPUT" >&2
    exit 1
fi
OUTPUT_FRAMES=$(( OUTPUT_BYTES / DV_FRAME_BYTES ))
if (( OUTPUT_FRAMES != SOURCE_FRAMES )); then
    rm -f -- "$OUTPUT"
    echo "[ERROR] Frame count changed: $SOURCE_FRAMES in, $OUTPUT_FRAMES out" >&2
    echo "        ($(( SOURCE_FRAMES - OUTPUT_FRAMES )) frame(s) lost)." >&2
    echo "        Incomplete output removed: $OUTPUT" >&2
    exit 1
fi

echo ""
echo "Finished: $(date)"
echo "Output:   $OUTPUT"
echo "Verified: $OUTPUT_FRAMES frames, matching the source exactly"

# Preserve the source file's mtime on the output so the .dv timestamp
# reflects when the tape was captured, not when the conversion ran.
touch --reference="$INPUT" "$OUTPUT"
echo "mtime:    set to match $INPUT"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
