#!/usr/bin/env bash
# ==============================================================================
# Script Name: lossless_remux.sh
# Description: Losslessly converts MKV to MP4 by remuxing streams, and writes
#              the source's pixel aspect into both the MP4 container tag and
#              the H.264 header (video_processing/fix_sar.py).
#              Fails if the codecs are not supported by the MP4 container.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

usage() {
    cat <<'EOF'
Usage:
  lossless_remux.sh INPUT.mkv

Description:
  Copy compatible MKV streams into an MP4 container without re-encoding.
  The source's pixel aspect is written to the MP4 container tag and the
  H.264 header, so browsers that read either one show the right shape.

Options:
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.

Dependencies:
  ffmpeg, ffprobe, python3, MP4Box (gpac), mkvmerge (mkvtoolnix)
EOF
}

case "${1:-}" in
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac
[[ $# -eq 1 ]] || { usage >&2; exit 2; }

# 1. Dependency and Argument Check
if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
    echo "Error: ffmpeg and ffprobe are required."
    exit 1
fi
# fix_sar.py writes the pixel aspect into the MP4 (step 5). It needs MP4Box,
# and mkvmerge to read an MKV display size that ffprobe does not report.
local fix_sar tool hint
fix_sar="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/video_processing/fix_sar.py"
[[ -f $fix_sar ]] || { echo "[ERROR] fix_sar.py not found: $fix_sar" >&2; exit 1; }
for tool in python3 MP4Box mkvmerge; do
    case $tool in
        MP4Box) hint="install it with install_gpac.sh, at the top of this repository" ;;
        mkvmerge) hint='sudo apt install mkvtoolnix' ;;
        *) hint="sudo apt install $tool" ;;
    esac
    command -v "$tool" >/dev/null 2>&1 \
        || { echo "[ERROR] $tool is required ($hint)" >&2; exit 1; }
done

INPUT_FILE="$1"
OUTPUT_FILE="${INPUT_FILE%.*}.mp4"

if [[ ! -f "$INPUT_FILE" ]]; then
    echo "Error: File '$INPUT_FILE' not found."
    exit 1
fi

[[ ! -e "$OUTPUT_FILE" ]] || { echo "Error: Output already exists: $OUTPUT_FILE" >&2; exit 1; }

echo "--- Analyzing Codecs for Lossless Conversion ---"

# 2. Extract Codec Names
# We check the first video and first audio stream for standard MP4 compatibility.
V_CODEC=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE")
A_CODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE")

echo "Video: $V_CODEC"
echo "Audio: $A_CODEC"

# 3. Compatibility Logic
# Common MP4-compatible video: h264 (AVC), h265 (HEVC), mpeg4
# Common MP4-compatible audio: aac, mp3, ac3
CAN_REMUX=true
REASON=""

if [[ ! "$V_CODEC" =~ ^(h264|hevc|mpeg4)$ ]]; then
    CAN_REMUX=false
    REASON+="Video codec '$V_CODEC' is not natively supported by standard MP4 containers for lossless copy.\n"
fi

if [[ ! "$A_CODEC" =~ ^(aac|mp3|ac3)$ ]]; then
    CAN_REMUX=false
    REASON+="Audio codec '$A_CODEC' is often problematic or unsupported for lossless remuxing into MP4.\n"
fi

# 4. Action
if [ "$CAN_REMUX" = false ]; then
    echo -e "\n[!] CANNOT CONVERT LOSSLESSLY"
    echo -e "$REASON"
    echo "Exiting to prevent quality loss from re-encoding."
    exit 1
else
    echo -e "\n--- Starting Lossless Remux ---"
    # -map 0 ensures we bring all streams (if compatible)
    # -movflags +faststart optimizes for web streaming
    # The MP4 is written as <stem>.partial.mp4 and renamed only once its pixel
    # aspect is set, so a failed run never leaves a file named like a finished
    # one, which the "output already exists" guard above would refuse to retry.
    local partial="${OUTPUT_FILE%.mp4}.partial.mp4"
    [[ ! -e $partial ]] || { echo "Error: Partial output already exists: $partial" >&2; exit 1; }
    if ! ffmpeg -i "$INPUT_FILE" -map 0 -c copy -movflags +faststart "$partial"; then
        rm -f -- "$partial"
        echo "Error: remux failed; the partial output was removed." >&2
        exit 1
    fi

    # 5. Pixel aspect. Non-square pixels are common in legacy video: NTSC 4:3
    # is 8:9 and PAL 4:3 is 16:15. A stream copy carries an MKV's display size
    # into the MP4 container tag at most, never into the H.264 header, and
    # drops it when ffprobe cannot read it. fix_sar.py takes the ratio from the
    # source, with mkvmerge for what ffprobe misses, and sets both: Chrome
    # reads only the container tag and Firefox only the header.
    if ! python3 "$fix_sar" --source="$INPUT_FILE" -- "$partial"; then
        rm -f -- "$partial"
        echo "Error: the pixel aspect could not be set; the partial output was removed." >&2
        exit 1
    fi
    mv -n -- "$partial" "$OUTPUT_FILE"
    [[ ! -e $partial ]] || {
        echo "Error: $OUTPUT_FILE appeared during the remux; the new MP4 is kept as $partial" >&2
        exit 1
    }

    echo -e "\n✅ Done! Final file: $OUTPUT_FILE"
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
