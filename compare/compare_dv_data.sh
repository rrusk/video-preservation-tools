#!/usr/bin/env bash
# ==============================================================================
# compare_dv_data.sh — DV identity, remux-verification, and transfer comparison
#
# Use cases:
#   1. Verify that avi_to_dv.sh copied an AVI-wrapped DV stream losslessly.
#   2. Compare two native Digital8/DV transfers made at different times or with
#      different camcorders and identify the level at which they diverge.
#
# The checks progress from strictest to most content-oriented:
#   file bytes -> extracted DV payload -> decoded video frames -> metadata
#
# Inputs may be AVI-wrapped DV or raw .dv. FFmpeg auto-detects each container;
# never force the raw-DV demuxer on an AVI input.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

usage() {
    cat <<EOF
Usage:
  compare_dv_data.sh [OPTIONS] FIRST SECOND

Description:
  Compare two AVI-wrapped or raw DV files at the file, DV-payload, decoded
  frame, and metadata levels.

Arguments:
  FIRST                 First AVI or DV transfer.
  SECOND                Second AVI or DV transfer.

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Examples:
  # Verify an AVI-to-raw-DV stream copy:
  $0 capture.avi capture.dv

  # Compare an older and newer Digital8 transfer:
  $0 old_transfer.dv new_transfer.dv

Interpretation:
  Same extracted DV payload = lossless remux / identical DV data.
  Different payload but same decoded frames = visible video is identical;
      audio, timecode, DV auxiliary data, or encoding bytes differ.
  Different decoded frames = inspect the reported frame indices and use
      compare_frames.sh or a visual comparison tool for detailed review.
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

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage; exit 0
fi
[[ "${1:-}" != "--" ]] || shift
[[ $# -eq 2 ]] || usage_error "exactly two input files are required"

for cmd in ffmpeg ffprobe sha256sum awk paste mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required tool not found: $cmd" >&2
        exit 1
    }
done

FILE1="$1"
FILE2="$2"

for file in "$FILE1" "$FILE2"; do
    [[ -f "$file" ]] || { echo "[ERROR] File not found: $file" >&2; exit 1; }
done

# The payload hash stream-copies through the data muxer, which, unlike the DV
# muxer, writes packets of any codec: two H.264 files would "verify" as DV.
# Only a DV stream is compared.
for file in "$FILE1" "$FILE2"; do
    codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 "$file" 2>/dev/null) || true
    if [[ "$codec" != "dvvideo" ]]; then
        echo "[ERROR] Not a DV stream: $file" >&2
        echo "        Video codec is '${codec:-unknown}', expected 'dvvideo'." >&2
        exit 1
    fi
done

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/compare_dv_data.XXXXXX")
cleanup() {
    local status=$?
    trap - EXIT
    rm -rf -- "$WORK_DIR"
    exit "$status"
}
trap cleanup EXIT

separator() {
    printf '%s\n' "================================================================================"
}

stream_value() {
    local file="$1" entries="$2"
    ffprobe -v error -select_streams v:0 \
        -show_entries "stream=${entries}" \
        -of default=noprint_wrappers=1:nokey=0 \
        "$file" 2>/dev/null || true
}

frame_count() {
    ffprobe -v error -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames \
        -of default=noprint_wrappers=1:nokey=1 \
        "$1" 2>/dev/null || true
}

timecode() {
    local value
    value=$(ffprobe -v error \
        -show_entries format_tags=timecode:stream_tags=timecode \
        -of default=noprint_wrappers=1:nokey=1 \
        "$1" 2>/dev/null | awk 'NF {print; exit}' || true)
    printf '%s' "${value:-unavailable}"
}

recorded_date() {
    if command -v mediainfo >/dev/null 2>&1; then
        local value
        value=$(mediainfo --Inform='General;%Recorded_Date%' "$1" 2>/dev/null || true)
        printf '%s' "${value:-unavailable}"
    else
        printf '%s' "unavailable (mediainfo not installed)"
    fi
}

# Hash exactly the DV payload that avi_to_dv.sh extracts: the first DV video
# stream's packets written unchanged by the data muxer, with separately exposed
# AVI audio omitted. DV audio, timecode, and auxiliary packs embedded in the DIF
# stream remain part of this hash. The DV muxer would regenerate subcode/VAUX
# on both sides and hide a file whose packs it had already rewritten.
dv_payload_hash() {
    ffmpeg -v error -i "$1" \
        -map 0:v:0 -c:v copy -an -f data - 2>/dev/null |
        sha256sum | awk '{print $1}'
}

# Write one SHA-256 hash per decoded video frame. Container headers, audio, and
# timestamps are excluded; ordinal frame number is used so the report can name
# the first differing frames when both transfers have matching boundaries.
write_frame_hashes() {
    local input="$1" output="$2"
    ffmpeg -v error -i "$input" -map 0:v:0 -an -vsync 0 \
        -f framemd5 -hash sha256 - 2>/dev/null |
        awk -F',' '
            /^[[:space:]]*#/ { next }
            NF >= 6 {
                hash=$6
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", hash)
                printf "%d\t%s\n", frame_index, hash
                frame_index++
            }
        ' > "$output"
}

separator
echo "DV COMPARISON"
echo "  FIRST : $FILE1"
echo "  SECOND: $FILE2"
separator

echo ""
echo "--- 1. Input identity ---"
SIZE1=$(stat -c%s "$FILE1")
SIZE2=$(stat -c%s "$FILE2")
FILE_HASH1=$(sha256sum "$FILE1" | awk '{print $1}')
FILE_HASH2=$(sha256sum "$FILE2" | awk '{print $1}')
echo "  First size : $SIZE1 bytes"
echo "  Second size: $SIZE2 bytes"
echo "  First SHA-256 : $FILE_HASH1"
echo "  Second SHA-256: $FILE_HASH2"

FILES_IDENTICAL=false
if [[ "$FILE_HASH1" == "$FILE_HASH2" ]]; then
    FILES_IDENTICAL=true
    echo "  RESULT: Files are byte-for-byte identical."
else
    echo "  RESULT: Files differ at the container/file level."
    echo "          This is expected for AVI versus raw DV; for two raw-DV files it"
    echo "          means they are not exact archival copies."
fi

echo ""
echo "--- 2. DV stream description ---"
echo "  FIRST:"
stream_value "$FILE1" "codec_name,codec_long_name,width,height,pix_fmt,r_frame_rate,field_order" | sed 's/^/    /'
echo "  SECOND:"
stream_value "$FILE2" "codec_name,codec_long_name,width,height,pix_fmt,r_frame_rate,field_order" | sed 's/^/    /'

echo ""
echo "--- 3. Extracted DV payload identity ---"
echo "  Extracting and hashing the first DV video stream from each input..."
DV_HASH1=$(dv_payload_hash "$FILE1")
DV_HASH2=$(dv_payload_hash "$FILE2")
echo "  First DV SHA-256 : $DV_HASH1"
echo "  Second DV SHA-256: $DV_HASH2"

DV_IDENTICAL=false
if [[ "$DV_HASH1" == "$DV_HASH2" ]]; then
    DV_IDENTICAL=true
    echo "  RESULT: Extracted DV payloads are byte-for-byte identical."
    echo "          AVI-to-DV stream-copy verification PASSED."
else
    echo "  RESULT: Extracted DV payloads differ."
    echo "          For two independent Digital8 reads, later checks will show"
    echo "          whether the decoded video frames also differ."
fi

echo ""
echo "--- 4. Frame count and DV metadata ---"
FRAMES1=$(frame_count "$FILE1")
FRAMES2=$(frame_count "$FILE2")
TC1=$(timecode "$FILE1")
TC2=$(timecode "$FILE2")
DATE1=$(recorded_date "$FILE1")
DATE2=$(recorded_date "$FILE2")
echo "  First frame count : ${FRAMES1:-unavailable}"
echo "  Second frame count: ${FRAMES2:-unavailable}"
if [[ -n "$FRAMES1" && -n "$FRAMES2" && "$FRAMES1" == "$FRAMES2" ]]; then
    echo "  Frame counts match."
else
    echo "  [NOTE] Frame counts differ or could not be read. Frame-by-frame ordinal"
    echo "         comparison may reflect different capture boundaries."
fi
echo "  First starting timecode : $TC1"
echo "  Second starting timecode: $TC2"
echo "  First recorded date     : $DATE1"
echo "  Second recorded date    : $DATE2"

echo ""
echo "--- 5. Decoded video frame identity ---"
if [[ "$DV_IDENTICAL" == true ]]; then
    VIDEO_IDENTICAL=true
    DIFFERING_FRAMES=0
    echo "  Skipped redundant full decode: identical DV payloads guarantee identical"
    echo "  decoded video, embedded audio, timecode, and DV auxiliary data."
else
    echo "  Decoding and hashing every video frame (this can take several minutes)..."
    write_frame_hashes "$FILE1" "$WORK_DIR/first.frames"
    write_frame_hashes "$FILE2" "$WORK_DIR/second.frames"

    HASHED_FRAMES1=$(wc -l < "$WORK_DIR/first.frames")
    HASHED_FRAMES2=$(wc -l < "$WORK_DIR/second.frames")
    PAIRED_FRAMES=$(( HASHED_FRAMES1 < HASHED_FRAMES2 ? HASHED_FRAMES1 : HASHED_FRAMES2 ))

    paste "$WORK_DIR/first.frames" "$WORK_DIR/second.frames" |
        awk -F'\t' '
            $1 != $3 || $2 != $4 {
                different++
                if (different <= 20) {
                    printf "    frame %s: first=%s second=%s\n", $1, $2, $4
                }
            }
        ' > "$WORK_DIR/first_differences.txt"

    DIFFERING_FRAMES=$(paste "$WORK_DIR/first.frames" "$WORK_DIR/second.frames" |
        awk -F'\t' '$1 != $3 || $2 != $4 {different++} END {print different+0}')

    if (( HASHED_FRAMES1 != HASHED_FRAMES2 )); then
        DIFFERING_FRAMES=$(( DIFFERING_FRAMES + (HASHED_FRAMES1 > HASHED_FRAMES2 ? HASHED_FRAMES1 - HASHED_FRAMES2 : HASHED_FRAMES2 - HASHED_FRAMES1) ))
    fi

    echo "  Decoded frames: first=$HASHED_FRAMES1 second=$HASHED_FRAMES2 paired=$PAIRED_FRAMES"
    if (( DIFFERING_FRAMES == 0 )); then
        VIDEO_IDENTICAL=true
        echo "  RESULT: Every decoded video frame is identical."
        echo "          The DV payload difference is outside visible decoded video"
        echo "          (for example audio, timecode, auxiliary packs, or DV bytes)."
    else
        VIDEO_IDENTICAL=false
        echo "  RESULT: $DIFFERING_FRAMES frame positions differ or are unpaired."
        if [[ -s "$WORK_DIR/first_differences.txt" ]]; then
            echo "  First differing paired frames (maximum 20 shown):"
            cat "$WORK_DIR/first_differences.txt"
        fi
        if [[ "$TC1" != "$TC2" || ( -n "$FRAMES1" && -n "$FRAMES2" && "$FRAMES1" != "$FRAMES2" ) ]]; then
            echo "  [CAUTION] Starting timecodes or frame counts differ. Widespread ordinal"
            echo "            mismatches may be caused by different capture boundaries rather"
            echo "            than damaged pictures at every reported position."
        fi
    fi
fi

echo ""
separator
echo "FINAL ASSESSMENT"
if [[ "$FILES_IDENTICAL" == true ]]; then
    echo "  EXACT DUPLICATES: The two files are byte-for-byte identical."
    echo "  No further frame comparison is needed."
elif [[ "$DV_IDENTICAL" == true ]]; then
    echo "  LOSSLESS DV MATCH: Containers differ, but their extracted DV payloads"
    echo "  are identical. avi_to_dv.sh preserved the stream correctly."
    echo "  No further frame comparison is needed."
elif [[ "$VIDEO_IDENTICAL" == true ]]; then
    echo "  VISIBLE VIDEO MATCH: DV payloads differ, but all decoded video frames"
    echo "  are identical. Investigate audio/timecode/auxiliary metadata if relevant."
else
    echo "  VIDEO DIFFERENCES FOUND: Decoded frames differ."
    echo "  Next steps:"
    printf '    %q %q %q\n' "$(dirname "$0")/compare_frames.sh" "$FILE1" "$FILE2"
    echo "    Then inspect reported regions with dual_compare.sh or render_video_comparison.sh."
    echo "  If nearly every frame differs, align the two transfers first; independent"
    echo "  capture boundaries make ordinal frame comparison misleading."
fi
separator
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
