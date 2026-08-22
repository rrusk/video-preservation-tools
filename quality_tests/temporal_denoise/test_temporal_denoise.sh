#!/bin/bash
# ==============================================================================
# Script Name: test_temporal_denoise.sh
# Description: Generates short comparison clips at different hqdn3d temporal
#              denoise strengths, for judging flicker reduction vs. motion
#              smearing before committing a value to enhance_video.sh's
#              profile table.
#
#              Deinterlace, spatial denoise, and sharpen are held fixed at one
#              profile's settings (mirroring enhance_video.sh's PROFILES_60FPS
#              table) so temporal strength is the only thing that varies
#              between output clips -- a fair, single-axis comparison.
#
#              This is a throwaway testing tool, not a replacement for
#              enhance_video.sh: it does not write a final archival file, has
#              no resume/state tracking, and intentionally skips
#              enhance_video.sh's full 4-tier interlace detection (idet,
#              frame-flag scan) in favour of the same fast, reliable shortcuts
#              that cover this project's actual sources -- see "Interlace
#              detection" below.
#
# Usage:
#   ./test_temporal_denoise.sh <source_video> [options]
#
# Options:
#   --start TIME         Seek position before sampling (mm:ss or hh:mm:ss).
#                         Default: 0. Pick a timestamp where you have already
#                         seen visible flicker in the source -- the file start
#                         is often tape leader/blank and not representative.
#   --duration SEC        Clip length in seconds. Default: 30.
#   --values "A B C ..."  Space-separated list of temporal hqdn3d values to
#                         test, e.g. "2.5 4 5". Each value is used for BOTH
#                         the luma and chroma temporal parameters (matching
#                         enhance_video.sh's hi8dv/vhsdv profiles, which use
#                         the same value for both). Default: "2.5 4 5.5"
#                         (2.5 reproduces the current hi8dv/vhsdv 60fps
#                         profile value as a baseline for comparison).
#   --spatial LUMA:CHROMA  Spatial hqdn3d values to hold fixed while temporal
#                         varies. Default: 2:3 (enhance_video.sh's hi8dv
#                         60fps profile spatial values).
#   --unsharp AMOUNT      unsharp=3:3:AMOUNT to hold fixed. Default: 0.15
#                         (enhance_video.sh's standard profile value).
#                         Use 0 to omit the unsharp pass entirely.
#   --crf N               x264 CRF for the test clips. Default: 16.
#                         Test clips are throwaway -- this only needs to be
#                         low enough that compression artifacts don't get
#                         confused with denoise artifacts during comparison.
#   --output-dir DIR      Where to write clips. Default: ./temporal_test
#   --mode0               Use bwdif mode=0 (~30fps) instead of the default
#                         mode=1 (~60fps), matching enhance_video.sh's flag.
#   --help, -h             Show this help.
#   -V, --version          Show the version and exit.
# END-HELP
#
# Interlace detection (deliberately simplified vs. enhance_video.sh):
#   1. DV codec (codec name starts with "dv") -- BFF assumed (NTSC standard).
#      Mirrors enhance_video.sh's own Tier-1 shortcut; covers this project's
#      actual Hi8/DV camcorder sources without needing the full chain.
#   2. ffprobe stream field_order -- used if explicitly progressive/tff/bff.
#   3. Anything else (unknown field_order on a non-DV codec) -- ABORTS with
#      an explicit message rather than guessing. This script is for quick,
#      throwaway A/B comparisons; a wrong parity guess would silently bias
#      every clip the same way and make the comparison meaningless rather
#      than just lower-quality, so it is treated as a hard stop, not a
#      best-effort fallback the way enhance_video.sh's idet last resort is.
#
# Output:
#   <output-dir>/<stem>_t<VALUE>.mp4 for each value in --values, all from the
#   same source segment, all identical except for the temporal hqdn3d value --
#   ready to load side-by-side into dual_compare.sh --aligned for comparison.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ------------------------------------------------------------------------------
# Dependency Preflight
# ------------------------------------------------------------------------------
_MISSING=0
for _cmd in ffmpeg ffprobe bc; do
    if ! command -v "$_cmd" >/dev/null 2>&1; then
        echo "[ERROR] Required command not found: $_cmd"
        _MISSING=1
    fi
done
if [[ "$_MISSING" -eq 1 ]]; then
    exit 1
fi

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
usage() {
    awk 'NR<2 {next} /^# END-HELP/ {exit} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
}

if [[ "$#" -eq 0 || "$1" == "--help" || "$1" == "-h" ]]; then
    usage
    exit 0
fi

# Answered here, not in the option loop below: the loop only runs after the
# positional source file has been consumed, and the guard beneath this rejects
# every leading option.
if [[ "$1" == "-V" || "$1" == "--version" ]]; then
    printf '%s %s\n' "${0##*/}" "$VERSION"
    exit 0
fi

case "${1:-}" in
    -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac
SOURCE_INPUT="$1"
shift

START_TIME="0"
DURATION_SEC="30"
TEMPORAL_VALUES="2.5 4 5.5"
SPATIAL_LUMA="2"
SPATIAL_CHROMA="3"
UNSHARP_AMOUNT="0.15"
CRF_VALUE="16"
OUTPUT_DIR="./temporal_test"
BWDIF_MODE="1"

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --start)      START_TIME="$2";      shift 2 ;;
        --duration)   DURATION_SEC="$2";    shift 2 ;;
        --values)     TEMPORAL_VALUES="$2"; shift 2 ;;
        --spatial)
            SPATIAL_LUMA="${2%%:*}"
            SPATIAL_CHROMA="${2##*:}"
            shift 2
            ;;
        --unsharp)    UNSHARP_AMOUNT="$2";  shift 2 ;;
        --crf)        CRF_VALUE="$2";       shift 2 ;;
        --output-dir) OUTPUT_DIR="$2";      shift 2 ;;
        --mode0)      BWDIF_MODE="0";       shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)    usage; exit 0 ;;
        *) echo "[ERROR] Unknown argument: $1"; usage; exit 1 ;;
    esac
done

if [[ ! -f "$SOURCE_INPUT" ]]; then
    echo "[ERROR] Source file not found: $SOURCE_INPUT"
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

# ------------------------------------------------------------------------------
# Interlace detection (simplified -- see header)
# ------------------------------------------------------------------------------
SOURCE_CODEC=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 "$SOURCE_INPUT" 2>/dev/null || echo "unknown")

PARITY="-1"
IS_INTERLACED=false
FIELD_ORDER_LABEL="Progressive"

if [[ "$SOURCE_CODEC" == dv* ]]; then
    IS_INTERLACED=true
    PARITY="1"
    FIELD_ORDER_LABEL="Interlaced BFF (DV codec, NTSC assumed)"
else
    FIELD_ORDER_RAW=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=field_order \
        -of default=noprint_wrappers=1:nokey=1 "$SOURCE_INPUT" 2>/dev/null || echo "unknown")
    case "$FIELD_ORDER_RAW" in
        progressive|unknown|"")
            IS_INTERLACED=false
            FIELD_ORDER_LABEL="Progressive (field_order=$FIELD_ORDER_RAW)"
            ;;
        tt|tb)
            IS_INTERLACED=true
            PARITY="0"
            FIELD_ORDER_LABEL="Interlaced TFF (field_order=$FIELD_ORDER_RAW)"
            ;;
        bb|bt)
            IS_INTERLACED=true
            PARITY="1"
            FIELD_ORDER_LABEL="Interlaced BFF (field_order=$FIELD_ORDER_RAW)"
            ;;
        *)
            echo "[ERROR] Could not determine field order for non-DV source"
            echo "        (codec: $SOURCE_CODEC, field_order: $FIELD_ORDER_RAW)."
            echo "        This script only handles DV-codec sources (Tier 1"
            echo "        shortcut) or sources with explicit field_order"
            echo "        metadata (Tier 2) -- see header comment. Use"
            echo "        video_processing/enhance_video.sh directly for its full detection chain,"
            echo "        or pass a pre-deinterlaced source to this script."
            exit 1
            ;;
    esac
fi

# ------------------------------------------------------------------------------
# Build the fixed (non-temporal) portion of the filter chain
# ------------------------------------------------------------------------------
if [[ "$IS_INTERLACED" == true ]]; then
    DEINT_VF="bwdif=mode=${BWDIF_MODE}:parity=${PARITY}:deint=0,format=yuv420p"
else
    DEINT_VF="format=yuv420p"
fi

if (( $(echo "$UNSHARP_AMOUNT > 0" | bc -l) )); then
    UNSHARP_VF=",unsharp=3:3:${UNSHARP_AMOUNT}"
else
    UNSHARP_VF=""
fi

BASE_NAME=$(basename "$SOURCE_INPUT")
FILE_STEM="${BASE_NAME%.*}"

# ------------------------------------------------------------------------------
# Pre-flight summary
# ------------------------------------------------------------------------------
echo ""
echo "========================================="
echo "  test_temporal_denoise.sh"
echo "========================================="
echo "Source:        $SOURCE_INPUT"
echo "Codec:         $SOURCE_CODEC"
echo "Field order:   $FIELD_ORDER_LABEL"
echo "Sample:        start=$START_TIME  duration=${DURATION_SEC}s"
echo "Spatial fixed: hqdn3d luma=${SPATIAL_LUMA} chroma=${SPATIAL_CHROMA}"
echo "Unsharp fixed: ${UNSHARP_AMOUNT}"
echo "CRF:           $CRF_VALUE"
echo "Output dir:    $OUTPUT_DIR"
echo "Temporal values to test: $TEMPORAL_VALUES"
echo "-----------------------------------------"
for t in $TEMPORAL_VALUES; do
    echo "  t=${t}  ->  hqdn3d=${SPATIAL_LUMA}:${SPATIAL_CHROMA}:${t}:${t}"
done
echo "========================================="
echo ""
# Intentional word-splitting of the space-separated --values string into a
# real array, purely to get an accurate count for this prompt (the generation
# loop below uses the original unquoted $TEMPORAL_VALUES the same way, by
# design).
# shellcheck disable=SC2206
_value_count_arr=( $TEMPORAL_VALUES )
read -p "Generate ${#_value_count_arr[@]} test clip(s)? (y/n): " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

# ------------------------------------------------------------------------------
# Generate one clip per temporal value
# ------------------------------------------------------------------------------
for t in $TEMPORAL_VALUES; do
    FILTER_CHAIN="${DEINT_VF},hqdn3d=${SPATIAL_LUMA}:${SPATIAL_CHROMA}:${t}:${t}${UNSHARP_VF}"
    OUT_FILE="${OUTPUT_DIR}/${FILE_STEM}_t${t}.mp4"

    echo ""
    echo "--- Encoding t=${t} -> $OUT_FILE ---"
    echo "    Filter: $FILTER_CHAIN"

    ffmpeg -y -ss "$START_TIME" -t "$DURATION_SEC" -i "$SOURCE_INPUT" \
        -vf "$FILTER_CHAIN" \
        -c:v libx264 -crf "$CRF_VALUE" -preset fast \
        -pix_fmt yuv420p \
        -an \
        -movflags +faststart \
        "$OUT_FILE"

    echo "  > Done: $OUT_FILE"
done

echo ""
echo "✅ All clips generated in $OUTPUT_DIR"
echo ""
echo "Compare side-by-side, e.g.:"
first_val=$(echo "$TEMPORAL_VALUES" | awk '{print $1}')
second_val=$(echo "$TEMPORAL_VALUES" | awk '{print $2}')
if [[ -n "$second_val" ]]; then
    echo "  dual_compare.sh --aligned \\"
    echo "    \"${OUTPUT_DIR}/${FILE_STEM}_t${first_val}.mp4\" \\"
    echo "    \"${OUTPUT_DIR}/${FILE_STEM}_t${second_val}.mp4\""
fi

} # end main
# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
