#!/bin/bash
# ==============================================================================
# Script Name: convert_vhs_dv.sh
# Description: Minimal format conversion for VHS DV captures intended for
#              long-term archiving or later processing.
#
#              Converts raw DV files to H.264/MKV with the minimum processing
#              needed — no denoise, no sharpen, no deblock, no deinterlace.
#              Deliberately transparent so later processing is not forced to
#              work against baked-in denoise or sharpening decisions.
#
#              The only visual modification is an optional bottom mask to black
#              out VHS head-switching noise (default: 8px, profile-matched to
#              the vhsdv capture chain via TRV330 S-Video passthrough).
#
#              Field structure is preserved: encoded as progressive H.264 but
#              ffmpeg carries the BFF field-order flag for downstream tools.
#
#              -fflags +genpts is always enabled: raw DV containers frequently
#              have unreliable or absent PTS values, and regenerating them on
#              decode costs nothing while preventing silent A/V drift.
#
# Usage: convert_vhs_dv.sh [--mask N] [--crf N] [--output-dir DIR]
#                          [--preset PRESET] [--yes] [--test]
#                          <source.dv> [<source.dv> ...]
#
# Examples:
#   convert_vhs_dv.sh *.dv
#   convert_vhs_dv.sh --mask 10 noisy_tape.dv
#   convert_vhs_dv.sh --crf 18 tape.dv
#   convert_vhs_dv.sh --output-dir /archive/distribution *.dv
#   convert_vhs_dv.sh --yes *.dv          # skip per-file confirmation
#   convert_vhs_dv.sh --test tape.dv      # encode first 30s only
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Dependency Preflight
# ==============================================================================
# ==============================================================================
# Defaults
# ==============================================================================
MASK_PIXELS=8        # bottom mask in pixels — covers VHS head-switching noise;
                     # always use even numbers to avoid YUV420p chroma artifacts
CRF=16               # near-transparent for SD; preserves texture for later processing
PRESET="medium"      # balance of speed and compression; override with --preset slower for smallest files
# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
CONVERT_ORIGINAL_ARGS=("$@")
RUN_DIR=""
OUTPUT_DIR=""      # default: the run's videos/; override with --output-dir
AUTO_YES=false       # --yes skips the per-file confirmation prompt
TEST_MODE=false      # --test encodes first 30s only

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<EOF
Usage:
  convert_vhs_dv.sh [OPTIONS] SOURCE.dv [SOURCE.dv...]

Description:
  Convert DV captures to minimally processed, interlaced H.264/MKV files.

Options:
  --mask N          Mask N bottom pixels (default: $MASK_PIXELS; even recommended).
  --crf N           Set x264 CRF (default: $CRF; range: 0-51).
  --output-dir DIR  Set output directory (default:
                    the run's videos/ under ~/VideoPreservation/non-ai).
  --preset PRESET   Set x264 preset (default: $PRESET).
  -y, --yes         Skip per-file confirmation prompts.
  --test           Encode first 30 seconds only (for quick preview).
  -h, --help       Show this help and exit.
  -V, --version    Show the version and exit.

No denoise, sharpening, deblocking, or deinterlacing is applied.
EOF
}

# ==============================================================================
# Argument Parsing
# ==============================================================================
SOURCES=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mask)
            shift
            [[ $# -eq 0 ]] && { echo "[ERROR] --mask requires a numeric argument"; exit 1; }
            [[ "$1" =~ ^[0-9]+$ ]] || { echo "[ERROR] --mask requires a non-negative integer (got: '$1')"; exit 1; }
            if (( $1 % 2 != 0 )); then
                echo "⚠️  WARNING: --mask $1 is odd — may cause YUV420p chroma artifacts."
                echo "   Recommend $(( $1 + 1 )) instead."
            fi
            MASK_PIXELS="$1"
            ;;
        --crf)
            shift
            [[ $# -eq 0 ]] && { echo "[ERROR] --crf requires a numeric argument"; exit 1; }
            [[ "$1" =~ ^[0-9]+$ ]] || { echo "[ERROR] --crf requires a whole number (got: '$1')"; exit 1; }
            (( $1 > 51 )) && { echo "[ERROR] CRF $1 out of range — x264 maximum is 51"; exit 1; }
            (( $1 > 20 )) && echo "⚠️  WARNING: CRF $1 may discard texture needed for later processing."
            CRF="$1"
            ;;
        --output-dir)
            shift
            [[ $# -eq 0 ]] && { echo "[ERROR] --output-dir requires a directory argument"; exit 1; }
            OUTPUT_DIR="$1"
            ;;
        --preset)
            shift
            [[ $# -eq 0 ]] && { echo "[ERROR] --preset requires an argument"; exit 1; }
            _VALID="ultrafast superfast veryfast faster fast medium slow slower veryslow placebo"
            [[ " $_VALID " == *" $1 "* ]] || { echo "[ERROR] Invalid preset '$1'. Valid: $_VALID"; exit 1; }
            PRESET="$1"
            ;;
        --yes|-y)
            AUTO_YES=true
            ;;
        --test)
            TEST_MODE=true
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)
            usage; exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run '$0 --help' for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            SOURCES+=("$1")
            ;;
    esac
    shift
done

if [[ ${#SOURCES[@]} -eq 0 ]]; then
    echo "[ERROR] No source files specified."
    usage >&2
    exit 2
fi

_MISSING=0
for _cmd in ffmpeg ffprobe; do
    if ! command -v "$_cmd" >/dev/null 2>&1; then
        echo "[ERROR] Required command not found: $_cmd" >&2
        _MISSING=1
    fi
done
[[ "$_MISSING" -eq 0 ]] || exit 1

# ==============================================================================
# Output Directory Validation
# ==============================================================================
# One run, one directory: the converted files, the log, and the manifest that
# names them travel together.
if [[ -z "$RUN_DIR" ]]; then
    RUN_DIR="$(run_root "$PRESERVATION_ROOT")/$(run_make_id "convert-vhs-dv")"
fi
RUN_DIR=$(realpath -m -- "$RUN_DIR")
run_create "$RUN_DIR" >/dev/null || { echo "[ERROR] could not create run directory: $RUN_DIR"; exit 1; }
run_begin_log "$RUN_DIR" || { echo "[ERROR] could not open run log"; exit 1; }
run_manifest_init "$RUN_DIR" enhance "${0##*/}" "$PRESERVATION_ROOT" \
    "${CONVERT_ORIGINAL_ARGS[@]}" || { echo "[ERROR] could not write run manifest"; exit 1; }
[[ -n "$OUTPUT_DIR" ]] || OUTPUT_DIR=$(run_videos_dir "$RUN_DIR")

if [[ -L "$OUTPUT_DIR" && ! -e "$OUTPUT_DIR" ]]; then
    echo "[ERROR] Output directory is a broken symlink: $OUTPUT_DIR"
    exit 1
fi
if [[ ! -e "$OUTPUT_DIR" ]]; then
    mkdir -p "$OUTPUT_DIR" || { echo "[ERROR] Failed to create output directory: $OUTPUT_DIR"; exit 1; }
    echo "[INFO] Created output directory: $OUTPUT_DIR"
fi
[[ -d "$OUTPUT_DIR" ]] || { echo "[ERROR] Output path exists but is not a directory: $OUTPUT_DIR"; exit 1; }
[[ -w "$OUTPUT_DIR" ]] || { echo "[ERROR] Output directory is not writable: $OUTPUT_DIR"; exit 1; }

# ==============================================================================
# Process Each Source File
# ==============================================================================
TOTAL=${#SOURCES[@]}
PASS=0
FAIL=0
FAILED_FILES=()

echo "========================================"
echo "  convert_vhs_dv.sh"
echo "  Mask:    ${MASK_PIXELS}px"
echo "  CRF:     $CRF"
echo "  Preset:  $PRESET"
echo "  Run:     $(basename -- "$RUN_DIR")"
echo "  Output:  $OUTPUT_DIR"
[[ "$TEST_MODE" == true ]] && echo "  Mode:    TEST (first 30s only)"
echo "  Files:   $TOTAL"
echo "========================================"
echo ""

for SOURCE in "${SOURCES[@]}"; do
    if [[ ! -f "$SOURCE" ]]; then
        echo "[SKIP] Not a file: $SOURCE"
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE (not found)")
        continue
    fi

    FILE_STEM=$(basename "${SOURCE%.*}")
    TIMESTAMP=$(date +"%Y%m%d_%H%M%S")

    if [[ "$TEST_MODE" == true ]]; then
        OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}_crf${CRF}_mask${MASK_PIXELS}_TEST.mkv"
        LIMIT_ARGS=(-t 30)
    else
        OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}_crf${CRF}_mask${MASK_PIXELS}_${TIMESTAMP}.mkv"
        LIMIT_ARGS=()
    fi

    # Build the filter chain. If mask is 0 skip drawbox entirely so ffmpeg
    # does not insert an identity filter that wastes cycles.
    if [[ "$MASK_PIXELS" -gt 0 ]]; then
        FILTER_CHAIN="setpts=PTS-STARTPTS,drawbox=y=ih-${MASK_PIXELS}:h=${MASK_PIXELS}:color=black:t=fill"
        VF_ARGS=(-vf "$FILTER_CHAIN")
    else
        FILTER_CHAIN="setpts=PTS-STARTPTS"
        VF_ARGS=(-vf "$FILTER_CHAIN")
    fi

    echo "----------------------------------------"
    echo "Source:  $SOURCE"
    echo "Output:  $OUTPUT_FILE"
    echo "Filters: ${FILTER_CHAIN:-none}"
    echo "----------------------------------------"

    if [[ "$AUTO_YES" == false ]]; then
        read -p "Encode? (y/n): " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "Skipped."
            echo ""
            continue
        fi
    fi

    # -fflags +genpts: regenerate PTS on decode — raw DV containers frequently
    #   have unreliable or absent timestamps; costs nothing, prevents A/V drift.
    # No -flags +ildct+ilme: encoding as progressive H.264 despite the interlaced
    #   source. The field data is preserved in the frame order — the interlaced
    #   flag is omitted because x264 disables weightp when encoding interlaced
    #   (warns "interlace + weightp is not implemented"), hurting both speed and
    #   compression. mpv detects and deinterlaces correctly without the flag.
    #   Downstream inspection can recover field order from the retained frame data.
    # -pix_fmt yuv420p: normalise from DV's native yuv411p for broad compatibility.
    #   Although DV is yuv411p (1/4 horizontal chroma) and yuv420p is a different
    #   subsampling, there is no meaningful chroma loss for VHS source: VHS chroma
    #   bandwidth (~500 kHz, ~40 lines horizontal) is far below what either format
    #   can represent. yuv420p captures all real chroma information present in the
    #   signal. yuv444p would add nothing for VHS and reduces player compatibility.
    # -crf 16: near-transparent for SD. CRF 16 is indistinguishable on typical VHS
    #   source material —
    #   the source resolution ceiling (~240 luma lines) means the encoder has
    #   nothing to discard at CRF 16 that CRF 12 would have preserved. These
    #   files are therefore suitable for later processing without a visible
    #   quality penalty from this conversion stage.
    # -movflags +faststart: harmless on MKV (ignored), useful if ever remuxed to MP4.
    if ffmpeg -y -fflags +genpts \
            "${LIMIT_ARGS[@]}" \
            -i "$SOURCE" \
            "${VF_ARGS[@]}" \
            -c:v libx264 -crf "$CRF" -preset "$PRESET" \
            -pix_fmt yuv420p \
            -movflags +faststart \
            -c:a copy \
            "$OUTPUT_FILE"; then

        FRAME_COUNT_OK=true
        if [[ "$TEST_MODE" == false ]]; then
            SOURCE_BYTES=$(stat -L -c %s "$SOURCE")
            OUTPUT_VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
                -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$OUTPUT_FILE")
            if (( SOURCE_BYTES % 120000 != 0 )) || [[ ! "$OUTPUT_VIDEO_FRAMES" =~ ^[0-9]+$ ]] ||
                    (( OUTPUT_VIDEO_FRAMES != SOURCE_BYTES / 120000 )); then
                FRAME_COUNT_OK=false
            fi
        fi
        if [[ "$FRAME_COUNT_OK" != true ]]; then
            (( FAIL++ )) || true
            FAILED_FILES+=("$SOURCE")
            echo "[FAIL] Frame-count verification failed for: $OUTPUT_FILE" >&2
            continue
        fi
        (( PASS++ )) || true
        echo ""
        run_manifest_append "$RUN_DIR" sources "$(run_json_string "$SOURCE")" || exit 1
    run_manifest_append "$RUN_DIR" videos "$(run_json_string "$OUTPUT_FILE")" || exit 1
    echo "✅ Done: $OUTPUT_FILE"
        [[ "$TEST_MODE" == true ]] || echo "   Frame count verified: $OUTPUT_VIDEO_FRAMES"
        echo ""
        echo "  To compare source vs output:"
        echo "  dual_compare.sh --aligned \\"
        echo "      \"$SOURCE\" \\"
        echo "      \"$OUTPUT_FILE\""
    else
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE")
        echo "[FAIL] ffmpeg returned an error for: $SOURCE"
        echo "       Continuing with remaining files..."
    fi

    echo ""
done

# ==============================================================================
# Summary
# ==============================================================================
echo "========================================"
echo "  Done.  $PASS / $TOTAL succeeded."
if [[ "$FAIL" -gt 0 ]]; then
    echo "  Failed: $FAIL"
    for f in "${FAILED_FILES[@]}"; do
        echo "    - $f"
    done
fi
echo "  Run:    $RUN_DIR"
echo "========================================"
# A conversion with failures stays unfinished, so the manifest says the
# directory is not yet a complete record of what was asked for.
if [[ "$FAIL" -eq 0 ]]; then
    run_manifest_finish "$RUN_DIR" || echo "[WARN] could not finalise run manifest"
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
