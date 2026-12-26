#!/bin/bash
# ==============================================================================
# Script Name: encode_distribution_copy.sh
# Description: Re-encodes a full video file to yuv420p (required for broad
#              player compatibility -- most hardware decoders and TVs do not
#              support yuv444p) at CRF 20 by default. Generic: works on
#              any input file, not specific to any one source.
#
#              Audio is copied through as-is whenever the source codec is
#              compatible with the output container (MP4 cannot hold PCM --
#              ffmpeg will fail outright if asked to copy pcm_s16le/pcm_s24le
#              etc. into an .mp4, since that is a real container limitation,
#              not a flag this script could work around). When the source
#              audio is PCM, it is re-encoded to AAC at 192k stereo instead --
#              effectively transparent for spoken-word/conversational audio,
#              and a large size reduction versus carrying PCM through every
#              distribution copy. If your source audio is something else MP4
#              already supports (AAC, MP3, AC3), it is copied unchanged.
#
#              SAR (sample aspect ratio) is detected from the source and
#              applied to the output via fix_sar.py, since a full re-encode
#              does not carry SAR through automatically the way a stream
#              copy would. Requires fix_sar.py to be found alongside this
#              script or on PATH -- if missing, the encode still completes
#              but SAR is left unset on the output (a warning is printed).
#
# Usage:
#   ./encode_distribution_copy.sh [options] <input> [output]
#
#   <input>    Source video file (any pix_fmt/codec ffmpeg can decode).
#   [output]   Output path. Default: <input-stem>_crfN.mp4 alongside the
#              input file.
#
# Options:
#   --crf N                 x264 CRF value. Default: 20.
#   --preset NAME           x264 preset. Default: slow.
#   Source colour metadata is preserved by default; missing tags stay
#   unspecified. --smpte170m explicitly labels known NTSC SD material. It
#   changes metadata only, without converting the picture's colour space.
#   An RGB source is converted to YUV with the BT.709 matrix from 1280 wide
#   or over 576 lines and SMPTE 170M below (SMPTE 170M with --smpte170m),
#   labelled with that matrix; its primaries and transfer are kept.
#   --help, -h               Show this help.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# fix_sar.py is used as the final step to detect and apply the source's SAR
# to the new MP4 (see SAR_ARGS below). Resolved relative to this script's own
# location first (the common case -- both scripts living in the same repo),
# falling back to PATH. Not a hard dependency: if it can't be found, SAR
# handling is skipped with a clear warning rather than failing the whole
# encode over a secondary step.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIX_SAR_PY=""
for _candidate in "${SCRIPT_DIR}/fix_sar.py" "$(command -v fix_sar.py || true)"; do
    if [[ -n "$_candidate" && -f "$_candidate" ]]; then
        FIX_SAR_PY="$_candidate"
        break
    fi
done

usage() {
    cat <<'EOF'
Usage:
  encode_distribution_copy.sh [OPTIONS] INPUT [OUTPUT]

Description:
  Encode a broadly compatible yuv420p H.264 distribution copy.
  Preserve source colour metadata by default, including BT.709 HD tags.
  Missing colour metadata stays unspecified; no colour standard is guessed.
  An RGB source is converted with the BT.709 matrix from 1280 wide or over
  576 lines and SMPTE 170M below, labelled with that matrix; its primaries
  and transfer are kept.
  OUTPUT defaults to INPUT's directory, as <input-stem>_crf20.mp4 at CRF 20.
  The source is kept; an existing output is refused.

Options:
  --crf N                 Set the x264 CRF value (default: 20).
  --preset NAME           Set the x264 preset (default: slow).
  --smpte170m             Label known NTSC SD material as SMPTE 170M.
                          Metadata only: does not convert the colour space.
  --aac                   Re-encode the audio as AAC 192k stereo even when the
                          container could carry a copy. Output audio starts at
                          the first presented video frame; a source whose audio
                          starts earlier or later (a DVD recorder's MPEG-PS)
                          needs the audio decoded to move it, so a bitstream
                          copy of such a source is refused without this.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
fi
[[ $# -gt 0 ]] || { usage >&2; exit 2; }

INPUT_FILE=""
OUTPUT_FILE=""
CRF_VALUE=20
PRESET="slow"
APPLY_COLOR_TAGS=false
FORCE_AAC=false

# An optional positional [output] may appear before the remaining --flags --
# anything not starting with "--" and not yet consumed is taken as it.
while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --crf)
            [[ -n "${2:-}" ]] || { echo "[ERROR] --crf requires a value" >&2; exit 2; }
            CRF_VALUE="$2"; shift 2 ;;
        --preset)
            [[ -n "${2:-}" ]] || { echo "[ERROR] --preset requires a value" >&2; exit 2; }
            PRESET="$2"; shift 2 ;;
        --smpte170m) APPLY_COLOR_TAGS=true; shift ;;
        --aac) FORCE_AAC=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)              usage; exit 0 ;;
        --*) echo "[ERROR] Unknown argument: $1" >&2
             printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
             exit 2 ;;
        *)
            if [[ -z "$INPUT_FILE" ]]; then
                INPUT_FILE="$1"
                shift
            elif [[ -n "$OUTPUT_FILE" ]]; then
                echo "[ERROR] Unexpected extra argument: $1" >&2
                printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
                exit 2
            else
                OUTPUT_FILE="$1"
                shift
            fi
            ;;
    esac
done

[[ -n "$INPUT_FILE" ]] || { usage >&2; exit 2; }

if [[ ! -f "$INPUT_FILE" ]]; then
    echo "[ERROR] Input file not found: $INPUT_FILE" >&2
    exit 1
fi

for _cmd in ffmpeg ffprobe; do
    command -v "$_cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required command not found: $_cmd" >&2
        exit 1
    }
done
# fix_sar.py reads an MKV source's display size with mkvmerge when ffprobe does
# not report it, and refuses to set a ratio it cannot establish. Checked here,
# before the encode, rather than after it.
if [[ -n "$FIX_SAR_PY" && "${INPUT_FILE,,}" == *.mkv ]] && ! command -v mkvmerge >/dev/null 2>&1; then
    echo "[ERROR] Required command not found: mkvmerge (sudo apt install mkvtoolnix)," \
        "needed to read the MKV source's pixel aspect" >&2
    exit 1
fi

if [[ ! "$CRF_VALUE" =~ ^[0-9]+$ ]] || (( CRF_VALUE < 0 || CRF_VALUE > 51 )); then
    echo "[ERROR] <crf> must be an integer 0-51 (got: '$CRF_VALUE')." >&2
    exit 1
fi

if [[ -z "$OUTPUT_FILE" ]]; then
    INPUT_DIR=$(dirname "$INPUT_FILE")
    BASE_NAME=$(basename "$INPUT_FILE")
    FILE_STEM="${BASE_NAME%.*}"
    OUTPUT_FILE="${INPUT_DIR}/${FILE_STEM}_crf${CRF_VALUE}.mp4"
fi

if [[ -e "$OUTPUT_FILE" ]]; then
    echo "[ERROR] Output already exists, refusing to overwrite: $OUTPUT_FILE" >&2
    exit 1
fi

# The destination name is visible while ffmpeg writes it. If encoding or any
# subsequent verification fails, remove that incomplete file so a retry is not
# blocked by something indistinguishable from a finished distribution copy.
OUTPUT_COMPLETE=false
cleanup_partial_output() {
    if [[ $OUTPUT_COMPLETE != true && -e $OUTPUT_FILE ]]; then
        rm -f -- "$OUTPUT_FILE"
    fi
    return 0
}
trap cleanup_partial_output EXIT
trap 'exit 1' HUP INT TERM

SOURCE_PIX_FMT=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=pix_fmt \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" 2>/dev/null || echo "unknown")
SOURCE_COLOUR=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=color_space,color_transfer,color_primaries \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" | paste -sd, -)

# An RGB or palette source has no YUV matrix to carry over.
SOURCE_IS_RGB=false
if ffprobe -v error -show_pixel_formats \
        -show_entries pixel_format=name:pixel_format_flags=rgb,palette -of flat |
        awk -F= -v fmt="\"$SOURCE_PIX_FMT\"" '
            $1 ~ /\.name$/ { mine = ($2 == fmt); next }
            mine && $1 ~ /\.flags\.(rgb|palette)$/ && $2 == 1 { found = 1 }
            END { exit !found }'; then
    SOURCE_IS_RGB=true
fi

VIDEO_FILTER="setpts=PTS-STARTPTS"
EXPECTED_COLOUR=$SOURCE_COLOUR
COLOUR_PLAN="source metadata preserved; missing tags stay unspecified"
# Without an override, FFmpeg carries the decoded frames' colour properties
# through setpts and libx264. Never relabel HD as SD or guess untagged input.
#
# An RGB source has no matrix to keep: the conversion to yuv420p chooses one,
# and the output must carry the label of the one it used. It is the matrix
# players assume for unlabelled video of that size, BT.709 from 1280 wide or
# over 576 lines and SMPTE 170M below, or SMPTE 170M with --smpte170m. The
# source's primaries and transfer are kept.
if [[ "$SOURCE_IS_RGB" == true ]]; then
    read -r SOURCE_WIDTH SOURCE_HEIGHT < <(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width,height -of default=nw=1:nk=1 "$INPUT_FILE" | paste -sd' ' -)
    [[ "$SOURCE_WIDTH" =~ ^[0-9]+$ && "$SOURCE_HEIGHT" =~ ^[0-9]+$ ]] || {
        echo "[ERROR] Could not read the source's frame size." >&2; exit 1;
    }
    RGB_MATRIX=smpte170m
    if [[ "$APPLY_COLOR_TAGS" != true ]] && (( SOURCE_WIDTH >= 1280 || SOURCE_HEIGHT > 576 )); then
        RGB_MATRIX=bt709
    fi
    # scale names its BT.601 matrix bt470bg, the same coefficients as SMPTE
    # 170M; setparams gives the matrix the name chosen here.
    VIDEO_FILTER+=",scale=out_color_matrix=$RGB_MATRIX:out_range=limited,format=yuv420p"
    VIDEO_FILTER+=",setparams=colorspace=$RGB_MATRIX"
    EXPECTED_COLOUR="$RGB_MATRIX,${SOURCE_COLOUR#*,}"
    COLOUR_PLAN="RGB converted with the $RGB_MATRIX matrix; primaries and transfer preserved"
fi
# setparams labels the pictures without changing them, and libx264 writes the
# labels it finds on the pictures. ffmpeg's output -colorspace would convert
# the picture to that matrix instead, and its -color_primaries and -color_trc
# are not written by libx264.
if [[ "$APPLY_COLOR_TAGS" == true ]]; then
    VIDEO_FILTER+=",setparams=color_primaries=smpte170m:color_trc=smpte170m:colorspace=smpte170m"
    EXPECTED_COLOUR=smpte170m,smpte170m,smpte170m
    COLOUR_PLAN="smpte170m tags applied (--smpte170m)"
    [[ "$SOURCE_IS_RGB" != true ]] || COLOUR_PLAN="RGB converted with the smpte170m matrix; smpte170m tags applied (--smpte170m)"
fi

SOURCE_AUDIO_CODEC=$(ffprobe -v error -select_streams a:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" 2>/dev/null || echo "")

# MP4 cannot hold PCM (or several other codecs) -- ffmpeg fails outright if
# asked to stream-copy pcm_s16le etc. into an .mp4 ("Could not find tag for
# codec ... in stream, codec not currently supported in container"). Re-encode
# only when the source codec is actually incompatible; anything MP4 already
# supports (aac, mp3, ac3, ...) is copied unchanged to avoid a pointless
# quality-costing re-encode.
AUDIO_NEEDS_REENCODE=false
case "$SOURCE_AUDIO_CODEC" in
    pcm_*|"")
        AUDIO_NEEDS_REENCODE=true
        ;;
esac
[[ "$FORCE_AAC" != true ]] || AUDIO_NEEDS_REENCODE=true

# Both output streams begin at the first presented video frame: the filter
# chain rebases the video there with setpts=PTS-STARTPTS, while ffmpeg alone
# rebases the audio to the container start. In a DVD recorder's MPEG-PS the
# audio opens some tenths of a second before the first picture, so an audio
# track left on ffmpeg's rebase plays late by exactly that lead. A leading
# track is cut at the first frame, a lagging one padded with silence; either
# needs the audio decoded, so a bitstream copy of such a source is refused.
# The origin is the first frame the decoder emits (an open GOP's leading
# B-frames are skipped, so start_time metadata can name a frame never shown).
VIDEO_ORIGIN=$(ffprobe -v error -select_streams v:0 \
    -show_entries frame=best_effort_timestamp_time -of default=nw=1:nk=1 \
    -read_intervals '%+#60' "$INPUT_FILE" 2>/dev/null \
    | grep -m1 -E '^[0-9]+([.][0-9]+)?$' || true)
[[ "$VIDEO_ORIGIN" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo "[ERROR] Could not determine the timestamp of the first presented video frame." >&2
    echo "        The output timeline starts there and the audio is aligned to it." >&2
    exit 1
}
FORMAT_START=$(ffprobe -v error -show_entries format=start_time \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" 2>/dev/null || true)
[[ "$FORMAT_START" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || FORMAT_START=0
AUDIO_FILTER=""
AUDIO_ORIGIN_OUT=""
if [[ -n "$SOURCE_AUDIO_CODEC" ]]; then
    SOURCE_AUDIO_START=$(ffprobe -v error -select_streams a:0 -show_entries stream=start_time \
        -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" 2>/dev/null || true)
    SOURCE_AUDIO_RATE=$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate \
        -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" 2>/dev/null || true)
    [[ "$SOURCE_AUDIO_START" =~ ^-?[0-9]+([.][0-9]+)?$ && "$SOURCE_AUDIO_RATE" =~ ^[1-9][0-9]*$ ]] || {
        echo "[ERROR] Could not determine where the source audio starts (start ${SOURCE_AUDIO_START:-unknown}, sample rate ${SOURCE_AUDIO_RATE:-unknown})." >&2
        exit 1
    }
    # Positive when the audio starts before the first frame; the cut point
    # is where that frame sits in ffmpeg's rebased input timeline.
    AUDIO_LEAD=$(awk -v origin="$VIDEO_ORIGIN" -v audio="$SOURCE_AUDIO_START" \
        'BEGIN { printf "%.6f", origin - audio }')
    AUDIO_TRIM_START=$(awk -v origin="$VIDEO_ORIGIN" -v start="$FORMAT_START" \
        'BEGIN { printf "%.6f", origin - start }')
    if awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead > 0.001) }'; then
        AUDIO_FILTER="atrim=start=${AUDIO_TRIM_START},asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_OUT="source audio starts ${AUDIO_LEAD}s before the first frame; that audio-only lead-in is dropped"
    elif awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead < -0.001) }'; then
        PAD_SAMPLES=$(awk -v lead="$AUDIO_LEAD" -v rate="$SOURCE_AUDIO_RATE" \
            'BEGIN { printf "%d", -lead * rate + 0.5 }')
        AUDIO_FILTER="adelay=${PAD_SAMPLES}S:all=1,asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_OUT="source audio starts ${AUDIO_LEAD#-}s after the first frame; ${PAD_SAMPLES} samples of silence pad the gap"
    else
        AUDIO_ORIGIN_OUT="audio and video start together (offset ${AUDIO_LEAD}s)"
    fi
    if [[ -n "$AUDIO_FILTER" && "$AUDIO_NEEDS_REENCODE" != true ]]; then
        AV_OFFSET_WORD=before
        [[ "$AUDIO_LEAD" != -* ]] || AV_OFFSET_WORD=after
        echo "[ERROR] Source audio starts ${AUDIO_LEAD#-}s ${AV_OFFSET_WORD} the first video frame, and a bitstream" >&2
        echo "        copy of ${SOURCE_AUDIO_CODEC} can only start on a packet boundary, so the copied track" >&2
        echo "        cannot be aligned to the picture. Pass --aac to re-encode the audio; the offset" >&2
        echo "        is then corrected to the sample." >&2
        exit 1
    fi
fi

echo "========================================="
echo "  encode_distribution_copy.sh"
echo "========================================="
echo "Input:          $INPUT_FILE"
echo "Input pix_fmt:  $SOURCE_PIX_FMT"
echo "Output:         $OUTPUT_FILE"
echo "CRF:            $CRF_VALUE"
echo "Preset:         $PRESET"
echo "Output pix_fmt: yuv420p (required for player compatibility)"
echo "Colorimetry:    $COLOUR_PLAN"
if [[ -z "$SOURCE_AUDIO_CODEC" ]]; then
    echo "Audio:          none detected"
elif [[ "$AUDIO_NEEDS_REENCODE" == true ]]; then
    echo "Audio:          $SOURCE_AUDIO_CODEC -> AAC 192k stereo (MP4 cannot hold $SOURCE_AUDIO_CODEC)"
else
    echo "Audio:          $SOURCE_AUDIO_CODEC, copied as-is (no re-encode)"
fi
[[ -z "$AUDIO_ORIGIN_OUT" ]] || echo "A/V origin:     $AUDIO_ORIGIN_OUT"
[[ -z "$AUDIO_FILTER" ]] || echo "Audio filter:   $AUDIO_FILTER"
if [[ -n "$FIX_SAR_PY" ]]; then
    echo "SAR:            will auto-detect from source and apply via fix_sar.py after encoding"
else
    echo "SAR:            fix_sar.py not found -- SAR will NOT be set on the output (see warning below)"
fi
echo "========================================="
echo ""
read -r -p "Proceed? (y/n): " -n 1 REPLY
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

AUDIO_ARGS=(-c:a copy)
if [[ "$AUDIO_NEEDS_REENCODE" == true && -n "$SOURCE_AUDIO_CODEC" ]]; then
    AUDIO_ARGS=(-c:a aac -b:a 192k -ac 2)
fi
[[ -z "$AUDIO_FILTER" ]] || AUDIO_ARGS+=(-af "$AUDIO_FILTER")

ffmpeg -i "$INPUT_FILE" \
    -map 0:v:0 -map 0:a:0? \
    -vf "$VIDEO_FILTER" \
    -c:v libx264 -preset "$PRESET" -crf "$CRF_VALUE" -pix_fmt yuv420p \
    "${AUDIO_ARGS[@]}" \
    -movflags +faststart \
    "$OUTPUT_FILE"

SOURCE_VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$INPUT_FILE")
OUTPUT_VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$OUTPUT_FILE")
[[ "$SOURCE_VIDEO_FRAMES" =~ ^[0-9]+$ && "$OUTPUT_VIDEO_FRAMES" =~ ^[0-9]+$ ]] || {
    echo "[ERROR] Could not verify video frame counts." >&2; exit 1;
}
[[ "$OUTPUT_VIDEO_FRAMES" -eq "$SOURCE_VIDEO_FRAMES" ]] || {
    echo "[ERROR] Frame-count verification failed: expected $SOURCE_VIDEO_FRAMES, found $OUTPUT_VIDEO_FRAMES." >&2; exit 1;
}
echo "Frame count:   verified ($OUTPUT_VIDEO_FRAMES)"

# ------------------------------------------------------------------------------
# SAR correction: this is a full re-encode (-c:v libx264, not -c:v copy), so
# the source's SAR is NOT carried through automatically -- ffmpeg does not
# propagate container-level display-dimensions metadata across a pixel
# re-encode the way a stream copy would. Detected directly from the original
# INPUT_FILE (not the new output) via fix_sar.py's --source mode, which
# already handles the case this project specifically ran into: ffprobe's
# sample_aspect_ratio does not reflect Matroska's DisplayWidth/DisplayHeight,
# so a plain ffprobe-based check on an .mkv source would wrongly report no
# SAR to apply. See fix_sar.py's get_mkv_sar_from_mkvmerge() docstring.
# ------------------------------------------------------------------------------
if [[ -n "$FIX_SAR_PY" ]]; then
    echo ""
    echo "--- Checking source SAR and applying to output ---"
    python3 "$FIX_SAR_PY" "$OUTPUT_FILE" --source "$INPUT_FILE"
else
    echo ""
    echo "⚠️  WARNING: fix_sar.py not found (looked alongside this script and"
    echo "   on PATH). SAR was NOT set on $OUTPUT_FILE."
    echo "   If the source has non-square pixels (e.g. NTSC 4:3, SAR 8:9),"
    echo "   the output will display at the wrong aspect ratio until fixed"
    echo "   manually, e.g.: fix_sar.py --sar 8:9 \"$OUTPUT_FILE\""
fi

# Colour labels on the file as delivered, after the SAR edit: matrix,
# transfer and primaries, as the source has them or as --smpte170m sets them.
OUTPUT_COLOUR=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=color_space,color_transfer,color_primaries \
    -of default=noprint_wrappers=1:nokey=1 "$OUTPUT_FILE" | paste -sd, -)
[[ "$OUTPUT_COLOUR" == "$EXPECTED_COLOUR" ]] || {
    echo "[ERROR] Colour verification failed: expected $EXPECTED_COLOUR, found ${OUTPUT_COLOUR:-none}." >&2; exit 1;
}
echo ""
echo "Colorimetry:   verified ($OUTPUT_COLOUR)"

# Audio against picture, on the file as delivered (after the SAR edit), each
# held to one output picture: the programme audio starts with the first
# picture, the container discards the delay the audio carries, and the audio
# ends where the source's does, measured from the video origin.
if [[ -n "$SOURCE_AUDIO_CODEC" ]]; then
    echo ""
    AV_SYNC_MODE=copied
    [[ "${AUDIO_ARGS[1]}" == copy ]] || AV_SYNC_MODE=encoded
    python3 "${SCRIPT_DIR}/../lib/av_sync_check.py" --video-origin "$VIDEO_ORIGIN" --audio "$AV_SYNC_MODE" \
        -- "$OUTPUT_FILE" "$INPUT_FILE" || exit 1
fi

echo ""
echo "✅ Done: $OUTPUT_FILE"
OUTPUT_COMPLETE=true
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
