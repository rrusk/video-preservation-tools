#!/usr/bin/env bash
#
# While local media players (like VLC or QuickTime) have built-in
# decoders for AC-3, web browsers generally do not support AC-3
# natively inside an HTML5 <video> container due to licensing and
# browser engine limitations. When you open the file locally in a
# media player, it decodes the audio fine. When played via Chrome or
# Firefox on your server, the browser decodes the H.264 video stream
# but drops or silences the AC-3 audio stream entirely.
#
# For broader playback and browser compatibility, re-encode the audio
# stream to AAC (Advanced Audio Coding) while leaving the video stream
# untouched (copying it directly so you don't lose quality or waste time
# re-encoding video). The source channel layout is preserved, so a 5.1
# track stays 5.1; players that need stereo still need a downmix.

{
VERSION="1.0.0"

main() {
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  convert_aac.sh INPUT_VIDEO

Description:
  Copy the video stream and convert audio to 192 kb/s AAC for compatibility.

Options:
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.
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
command -v ffmpeg >/dev/null 2>&1 || { echo "[ERROR] ffmpeg is required" >&2; exit 1; }
command -v ffprobe >/dev/null 2>&1 || { echo "[ERROR] ffprobe is required" >&2; exit 1; }

INPUT="$1"

# Check if input file exists
if [ ! -f "$INPUT" ]; then
  echo "Error: File '$INPUT' not found."
  exit 1
fi

# Extract path, filename, extension, and stem
DIR=$(dirname "$INPUT")
FILENAME=$(basename "$INPUT")
EXTENSION="${FILENAME##*.}"
STEM="${FILENAME%.*}"

# Construct output filename
OUTPUT="${DIR}/${STEM}_aac.${EXTENSION}"
[[ ! -e "$OUTPUT" ]] || { echo "[ERROR] Output already exists: $OUTPUT" >&2; exit 1; }

# This tool exists to convert audio. Given a file with no audio it used to
# stream-copy the video, write an audio-free result, and report success -- so a
# silently muted source produced a "converted" file nobody would re-check.
# Probed separately from the audio check below so an unreadable file is
# reported as unreadable, rather than as a video that happens to have no audio.
if ! ffprobe -v error -show_entries format=format_name -of csv=p=0 "$INPUT" \
        >/dev/null 2>&1; then
    echo "[ERROR] Not a readable media file: $INPUT" >&2
    exit 1
fi

if ! ffprobe -v error -select_streams a:0 -show_entries stream=codec_type \
        -of default=nw=1:nk=1 "$INPUT" 2>/dev/null | grep -q audio; then
    echo "[ERROR] No audio stream in: $INPUT" >&2
    echo "        There is nothing to convert; the file is already video-only." >&2
    exit 1
fi

echo "Converting audio to AAC for web compatibility..."
echo "Input:  $INPUT"
echo "Output: $OUTPUT"

# Run FFmpeg: copy video stream directly (-c:v copy), convert audio to AAC (-c:a aac)
# Remove a partial file if the encode fails: an aborted run used to leave a
# truncated <stem>_aac.mp4 that looked like a finished conversion, and that
# would then block a retry through the "Output already exists" check above.
trap 'rm -f -- "$OUTPUT"' ERR
ffmpeg -i "$INPUT" -c:v copy -c:a aac -b:a 192k "$OUTPUT"
trap - ERR

echo "Done! Saved to $OUTPUT"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
