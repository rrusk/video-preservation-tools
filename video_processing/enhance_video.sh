#!/bin/bash
# ==============================================================================
# Script Name: enhance_video.sh
# Description: All-in-one deterministic video enhancement for VHS, Hi8, and
#              DV sources. Handles raw captures directly — no prior preparation
#              step needed.
#
#              Combines robust source handling (deinterlacing, field-order
#              detection, DV codec quirks, broken
#              timestamp repair, bottom mask) with enhancement profiles tuned
#              for a final kept output rather than AI upscaler input.
#
#              Provides a fully deterministic alternative to AI enhancement:
#              deinterlace, denoise, sharpen, and Lanczos upscale in a single
#              pass with no neural network involvement.
#
#              All source probing is done inline via ffprobe/ffmpeg — there is
#              no dependency on probe_video.py or any other external script.
#
#              Supports raw DV/Hi8 AVI captures, DVD MPEG-2, and progressive
#              digital files with fully automatic scan-type detection.
#
# Conventional profiles vs. AI-oriented profiles:
#   AI profiles can rely on a model for perceived detail. Here the filter chain
#   IS the final product, so:
#     - Spatial denoise can be stronger where the source warrants it
#     - Sharpening is explicit because no model adds perceived detail
#     - Temporal values in 60fps variants remain halved (same reasoning as the
#       pipeline: field-rate frames are closer in time and need less smoothing)
#
# Interlace detection priority (mirrors probe_video.py):
#   1. DV codec shortcut — always BFF on NTSC; ffprobe cannot read field order
#      from AVI container headers for DV streams and returns 'unknown'.
#   2. ffprobe stream=field_order — authoritative for MPEG-2/DVD and most
#      MP4/MKV sources where the container stores this metadata.
#   3. ffprobe frame flags — checks first 50 frames for interlaced_frame=1.
#      Reliable structural check independent of container metadata.
#   4. ffmpeg idet filter — pixel-level heuristic, last resort only.
#      Prints a clear message when used; ambiguous results (15-20% interlace
#      ratio) abort with instructions rather than silently defaulting.
#
# Broken timestamp detection:
#   Duration is resolved via a 4-tier chain (stream -> format -> packet count
#   -> frame count). Sources with unrealistic durations (> 24h or missing)
#   have -fflags +genpts enabled to regenerate PTS on decode.
#   If all four tiers fail the script aborts — there is no silent fallback.
#
# Exit status contract:
#   0  encode and verification completed successfully
#   2  command-line or non-interactive confirmation error
#   3  user declined the interactive preflight confirmation
#   other nonzero values indicate encode or verification failure
#
# Unverified-output recovery:
#   Once ffmpeg finishes, a failed or interrupted verification preserves the
#   completed encode as <output>.unverified. Review the reported failed check.
#   A complete manual decode can be repeated with:
#     ffmpeg -v error -xerror -i <output>.unverified \
#       -map 0:v:0 -map '0:a:0?' -f null -
#   Also confirm the stream, frame-count, A/V origin and A/V duration checks
#   that this run did not complete. `--verify-existing` repeats every check
#   without encoding. Manual rechecks leave the file at its existing path;
#   batch recovery quarantines normally named candidates if checks fail or
#   are interrupted. Callers may restore the original extension only after
#   verification succeeds.
#
# NOTE: The body is wrapped in main() so bash parses it as one unit before
#       execution. The guarded call ends with exit $? so bash never resumes
#       reading this file afterward; together these make mid-run edits harmless.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Dependency Preflight
# Checked first so the script fails fast with a clear message rather than
# mid-run. nproc is optional: without it the thread count falls back to 4.
# ==============================================================================
_MISSING=0
for _cmd in ffmpeg ffprobe bc awk; do
    if ! command -v "$_cmd" >/dev/null 2>&1; then
        echo "[ERROR] Required command not found: $_cmd"
        echo "        Install it and retry."
        _MISSING=1
    fi
done
if [[ "$_MISSING" -eq 1 ]]; then
    exit 1
fi

if ! command -v nproc >/dev/null 2>&1; then
    echo "[WARNING] nproc not found — thread count will default to 4."
    echo "          Install coreutils to suppress this warning."
fi

# ==============================================================================
# Configuration
# ==============================================================================
# Default output root. VIDEO_PRESERVATION_ROOT or any child may be a symlink.
# Override at runtime with: -o /path/to/output
# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
RUN_DIR=""
RUN_ID=""
ORIGINAL_ARGS=("$@")

# --- 1. Argument Check ---
if [ "$#" -eq 0 ] || [[ "$1" == "--help" ]] || [[ "$1" == "-h" ]]; then
    echo "Usage: $0 <source_video> [mask_pixels] [options]"
    echo ""
    echo "Arguments:"
    echo "  source_video         Path to the raw AVI, MKV, MP4, or MPG file."
    echo "  mask_pixels          (Optional) Pixels to black out at the bottom edge."
    echo "                       Use for head-switching noise on VHS/Hi8 tapes."
    echo "                       Default: 0, or 8 with a tape's cleanup profile."
    echo "                       *** Always use EVEN numbers (8, 10, 12). ***"
    echo "                       Odd values cause YUV420p chroma alignment artifacts."
    echo ""
    echo "Description:"
    echo "  With no options this makes a copy to watch or share: native size, each"
    echo "  field deinterlaced to its own picture (~60fps), no picture cleanup, no"
    echo "  bottom mask, and H.264 CRF 20 with AAC sound in an MP4. Every setting"
    echo "  below overrides one of these; a tape's cleanup profile also masks 8px."
    echo ""
    echo "Options:"
    echo "  --profile PROFILE    Cleanup profile (default: none). See below."
    echo "  --scale N            Lanczos upscale factor (default: 1, native size)."
    echo "                       Common values: 1 (native), 2, 4 (4K displays)."
    echo "                       No AI — purely geometric. DAR is auto-detected and"
    echo "                       preserved regardless of scale factor."
    echo "  --sharpen            Apply an additional unsharp pass (unsharp=3:3:0.3) after"
    echo "                       all other filters. Most profiles already include a"
    echo "                       conservative unsharp=3:3:0.15 pass; --sharpen adds a"
    echo "                       second pass on top, bringing effective strength to ~0.45."
    echo "                       Use only if the profile's built-in sharpening is"
    echo "                       insufficient. Exception: the halo profile has no built-in"
    echo "                       unsharp — --sharpen adds the only pass, so use with care."
    echo "  --dar W:H            Override the auto-detected display aspect ratio."
    echo "                       DAR is normally inferred automatically from resolution"
    echo "                       and SAR metadata (e.g. 720x480 NTSC -> 4:3 or 16:9)."
    echo "                       Use this only if auto-detection picks the wrong value."
    echo "                       Does not crop or stretch pixels; sets the DAR flag"
    echo "                       that players honour. Example: --dar 16:9"
    echo "  --mode0              Use bwdif mode=0 (frame-rate output: ~30fps)."
    echo "                       Default is mode=1 (field-rate output: ~60fps)."
    echo ""
    echo "                       mode=1 (default): each interlaced field becomes its own"
    echo "                       progressive frame (~60fps), preserving full temporal"
    echo "                       resolution. Best for fast motion."
    echo ""
    echo "                       mode=0 (--mode0): combines both fields into one"
    echo "                       full-resolution progressive frame (~30fps). Lower"
    echo "                       CPU cost and smaller output file."
    echo ""
    echo "  --preset PRESET      x264 encoding preset (default: slower). Valid values:
                       ultrafast superfast veryfast faster fast medium
                       slow slower veryslow placebo
                       Affects encode speed and file size only — not visual
                       quality at fixed CRF. Use fast or veryfast for quick
                       test runs; slower or veryslow for archival encodes.
  --threads N          libx264 encoder thread count (default: half of logical CPU"
    echo "                       cores, minimum 4)."
    echo "                       Use --threads 0 to let libx264 auto-detect (all cores)."
    echo "  --run-dir DIR        Use or resume this run directory."
    echo "  --run-id ID          Name the run under the preservation root."
    echo "  --output-dir DIR     Output directory (default:"
    echo "                       the run's videos/ under ~/VideoPreservation/non-ai)."
    echo "                       Created automatically if it does not exist."
    echo "                       The common root or this directory may be a symlink."
    echo "  --crf N              x264 quality level (default: 20)."
    echo "                       Lower = higher quality and larger file."
    echo "                       14   perceptually lossless for most SD sources."
    echo "                       16   near-transparent; for archival watchable copies."
    echo "                       18   higher fidelity than the default, larger files."
    echo "                       20   default; the tested setting for copies to watch."
    echo "                       23   compact copy; prioritizes size over preservation-level"
    echo "                            fidelity. Denoised analog video may still look cleaner"
    echo "                            than the noisy source."
    echo "  --audio aac|pcm      Sound in the output (default: aac)."
    echo "                       aac  AAC 192k in an MP4, which most players accept."
    echo "                       pcm  A PCM source's sound kept losslessly in an MKV;"
    echo "                            refused for a source whose sound is not PCM."
    echo "                       Output audio starts at the first presented video frame."
    echo "                       Source audio that starts earlier (a DVD recorder's"
    echo "                       lead-in, an MP2/AC-3 encoder's delay) is trimmed there,"
    echo "                       later audio is padded with silence; with pcm the PCM is"
    echo "                       re-encoded losslessly for that."
    echo "  --chapter-keyframes FILE"
    echo "                       Force H.264 keyframes at every non-zero chapter time"
    echo "                       in an OGM chapters.txt file during this encode. This"
    echo "                       adds no encode pass and is intended for reviewed MPG"
    echo "                       sidecar chapters before later lossless extraction."
    echo "  --verify-existing FILE"
    echo "                       Resume verification of a completed encode"
    echo "                       without encoding it again. All normal source/profile"
    echo "                       options must match those used for the original encode."
    echo "                       Manual rechecks leave the file at its existing path."
    echo "                       Batch recovery renames unchecked outputs to .unverified."
    echo "  --settings-in-name   Inside a run, name the output as --output-dir does,"
    echo "                       <stem>_<profile>_<rate>_crf<N>_mask<M>_<time>, for a copy"
    echo "                       that will be filed without its run.json. The profile"
    echo "                       part is left out when no cleanup profile is applied."
    echo "  --test               Process only the first 30 seconds for quick preview."
    echo "  -y, --yes            Accept the preflight summary without prompting."
    echo "                       Required when standard input is not a terminal."
    echo "  --60fps              Force the 60fps profile variant. Normally selected"
    echo "                       automatically for field-rate bwdif output or an"
    echo "                       already-progressive source above 45fps."
    echo "  -h, --help           Show this help and exit."
    echo "  -V, --version        Show the version and exit."
    echo ""
    echo "Verification recovery:"
    echo "  A completed encode whose verification fails or is interrupted is retained"
    echo "  as <output>.unverified. Review the failed check, repeat a full decode with:"
    echo "    ffmpeg -v error -xerror -i <output>.unverified \\"
    echo "      -map 0:v:0 -map '0:a:0?' -f null -"
    echo "  Confirm stream, frame-count, and A/V duration checks before renaming it back."
    echo ""
    echo "How to select mask_pixels:"
    echo "  1. Play your video in VLC and look at the bottom edge."
    echo "  2. If you see a flickering/static line (head-switching noise), estimate height."
    echo "  3. Typical values for Hi8/VHS are 8, 10, or 12 pixels."
    echo "  4. CRITICAL: Always use an EVEN number to maintain YUV420p color alignment."
    echo ""
    echo "Profiles (--profile):"
    echo "  none                 Default. No picture cleanup. Deinterlacing, pixel-format"
    echo "                       conversion, optional mask, and encoding only: a fair"
    echo "                       non-AI reference."
    echo ""
    echo "  balanced             Hi8/S-Video -> DVD (~4.6Mbps)."
    echo "                       Moderate denoise, temporal stability."
    echo ""
    echo "  aggressive           Heavy noise, composite-in captures, low-bitrate DVD."
    echo "                       Strong spatial denoise."
    echo "                       Use when balanced leaves visible noise."
    echo ""
    echo "  dvd_hq               High-bitrate (~8Mbps) DVD capture of analog tape."
    echo "                       Lighter hqdn3d grain/chroma denoise than balanced;"
    echo "                       intended for comparison against balanced on HQ MPG."
    echo ""
    echo "  halo                 White ghost lines / ringing around dark edges."
    echo "                       Heavy denoise suppresses ringing. Do not combine"
    echo "                       with --sharpen — it would reintroduce edge artifacts."
    echo ""
    echo "  dv                   MiniDV / Digital8 / DV AVI sources."
    echo "                       Light-moderate denoise and gentle sharpening."
    echo ""
    echo "  hi8dv                Hi8 tape via Digital8/FireWire DV capture."
    echo "                       No MPEG-2 artifacts (DVD authoring step bypassed)."
    echo "                       Moderate denoise targeting tape grain."
    echo ""
    echo "  vhsdv                VHS via camcorder passthrough (S-Video input)."
    echo "                       Stronger chroma spatial denoise vs hi8dv for VHS"
    echo "                       color-under noise. Same temporal values."
    echo ""
    echo "  vhsdv_composite      VHS via camcorder passthrough (composite input)."
    echo "                       Elevated chroma spatial denoise targets dot crawl and"
    echo "                       cross-colour from comb filter luma/chroma separation."
    echo ""
    echo "Examples:"
    echo "  $0 video.mkv                                # native-size ~60fps MP4, CRF 20"
    echo "  $0 tape.dv 8                                # an analog tape: mask 8px head-switching noise"
    echo "  $0 tape.dv 10                               # a wider band of noise"
    echo "  $0 tape.dv --crf 23                         # smaller copy"
    echo "  $0 tape.dv --audio pcm                      # keep the DV's PCM sound, in an MKV"
    echo "  $0 tape.avi --profile vhsdv"
    echo "  $0 tape.avi --scale 2                       # 2x upscale"
    echo "  $0 tape.mkv --profile dv --crf 16"
    echo "  $0 tape.mpg --profile balanced --chapter-keyframes tape.annotations/chapters.txt"
    echo "  $0 tape.avi --profile aggressive --test"
    echo "  $0 tape.avi --dar 16:9                      # override widescreen DV if mis-detected"
    echo "  $0 tape.avi --mode0                         # ~30fps output, lower CPU cost"
    exit 0
fi

# The first positional is the input; reject a mistyped option here rather than
# letting it become a filename that fails later with a confusing message.
case "${1:-}" in
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help) ;;
    -*) printf '[ERROR] The video file must come first, before any option (got %s).\n' "$1" >&2
        printf '  Usage: %s <source_video> [mask_pixels] [options]\n' "${0##*/}" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac

# --- 2. Argument Parsing ---
# SOURCE_INPUT is always the first positional argument.
# shift moves past it so the remaining args can be parsed without risk of
# misinterpreting a numeric filename (e.g. 12345.avi) as a mask value.
SOURCE_INPUT="$1"
shift

MASK_PIXELS=0
MASK_EXPLICITLY_SET=false
PROFILE="none"  # default: no picture cleanup; choose one with --profile
SCALE_FACTOR=1  # default: native size; --scale N upscales with Lanczos
SHARPEN=false   # opt-in; profiles already include unsharp=3:3:0.15 (except halo)
DAR_OVERRIDE=""
BWDIF_MODE=1    # default: field-rate output (~60fps); --mode0 sets this to 0 (~30fps)
CRF_VALUE=20    # default: the tested viewing-copy setting; lower keeps more detail
THREADS=""      # default: auto (half logical cores, min 4); override with --threads N
AUDIO_MODE="aac"  # --audio aac (default: AAC in MP4) or pcm (PCM sound in MKV)
ASSUME_YES=false
TEST_MODE=false
FORCE_60FPS=false
PRESET="slower"         # default; override with --preset PRESET (ultrafast,superfast,veryfast,faster,fast,medium,slow,slower,veryslow)
OUTPUT_DIR_OVERRIDE=""  # default: the run's videos/; override with --output-dir PATH
SETTINGS_IN_NAME=false  # --settings-in-name: name the output as --output-dir does
_NEXT_IS_RUN_DIR=false
_NEXT_IS_RUN_ID=false
CHAPTER_KEYFRAME_FILE="" # optional reviewed OGM chapter list for forced H.264 keyframes
VERIFY_EXISTING=""       # completed output whose interrupted/failed verification should resume

_NEXT_IS_PROFILE=false
_NEXT_IS_AUDIO=false
_NEXT_IS_DAR=false
_NEXT_IS_CRF=false
_NEXT_IS_SCALE=false
_NEXT_IS_THREADS=false
_NEXT_IS_OUTPUT_DIR=false
_NEXT_IS_PRESET=false
_NEXT_IS_CHAPTER_KEYFRAMES=false
_NEXT_IS_VERIFY_EXISTING=false

for arg in "$@"; do
    if [[ "$_NEXT_IS_PROFILE" == true ]]; then
        PROFILE="$arg"
        _NEXT_IS_PROFILE=false
    elif [[ "$_NEXT_IS_AUDIO" == true ]]; then
        AUDIO_MODE="$arg"
        _NEXT_IS_AUDIO=false
    elif [[ "$_NEXT_IS_DAR" == true ]]; then
        DAR_OVERRIDE="$arg"
        _NEXT_IS_DAR=false
    elif [[ "$_NEXT_IS_CRF" == true ]]; then
        CRF_VALUE="$arg"
        _NEXT_IS_CRF=false
    elif [[ "$_NEXT_IS_SCALE" == true ]]; then
        if ! [[ "$arg" =~ ^[0-9]+$ ]] || (( arg < 1 )); then
            echo "Error: --scale requires a positive integer (e.g. --scale 2)."
            exit 1
        fi
        SCALE_FACTOR="$arg"
        _NEXT_IS_SCALE=false
    elif [[ "$_NEXT_IS_THREADS" == true ]]; then
        if ! [[ "$arg" =~ ^[0-9]+$ ]]; then
            echo "Error: --threads requires a non-negative integer (e.g. --threads 8, or --threads 0 for auto)."
            exit 1
        fi
        THREADS="$arg"
        _NEXT_IS_THREADS=false
    elif [[ "$_NEXT_IS_OUTPUT_DIR" == true ]]; then
        OUTPUT_DIR_OVERRIDE="$arg"
        _NEXT_IS_OUTPUT_DIR=false
_NEXT_IS_PRESET=false
    elif [[ "$_NEXT_IS_RUN_DIR" == true ]]; then
        RUN_DIR="$arg"
        _NEXT_IS_RUN_DIR=false
    elif [[ "$_NEXT_IS_RUN_ID" == true ]]; then
        RUN_ID="$arg"
        _NEXT_IS_RUN_ID=false
    elif [[ "$_NEXT_IS_CHAPTER_KEYFRAMES" == true ]]; then
        CHAPTER_KEYFRAME_FILE="$arg"
        _NEXT_IS_CHAPTER_KEYFRAMES=false
    elif [[ "$_NEXT_IS_VERIFY_EXISTING" == true ]]; then
        VERIFY_EXISTING="$arg"
        _NEXT_IS_VERIFY_EXISTING=false
    elif [[ "$arg" == "--profile" ]]; then
        _NEXT_IS_PROFILE=true
    elif [[ "$arg" == "--audio" ]]; then
        _NEXT_IS_AUDIO=true
    elif [[ "$arg" == "--dar" ]]; then
        _NEXT_IS_DAR=true
    elif [[ "$arg" == "--crf" ]]; then
        _NEXT_IS_CRF=true
    elif [[ "$arg" == "--scale" ]]; then
        _NEXT_IS_SCALE=true
    elif [[ "$arg" == "--threads" ]]; then
        _NEXT_IS_THREADS=true
    elif [[ "$arg" == "--output-dir" ]]; then
        _NEXT_IS_OUTPUT_DIR=true
    elif [[ "$arg" == "--run-dir" ]]; then
        _NEXT_IS_RUN_DIR=true
    elif [[ "$arg" == "--run-id" ]]; then
        _NEXT_IS_RUN_ID=true
    elif [[ "$arg" == "--chapter-keyframes" ]]; then
        _NEXT_IS_CHAPTER_KEYFRAMES=true
    elif [[ "$arg" == "--verify-existing" ]]; then
        _NEXT_IS_VERIFY_EXISTING=true
    elif [[ "$arg" =~ ^[0-9]+$ ]]; then
        MASK_PIXELS="$arg"
        MASK_EXPLICITLY_SET=true
    elif [[ "$arg" == "--sharpen" ]]; then
        SHARPEN=true
    elif [[ "$arg" == "--yes" || "$arg" == "-y" ]]; then
        ASSUME_YES=true
    elif [[ "$arg" == "--settings-in-name" ]]; then
        SETTINGS_IN_NAME=true
    elif [[ "$arg" == "--test" ]]; then
        TEST_MODE=true
    elif [[ "$arg" == "--60fps" ]]; then
        FORCE_60FPS=true
    elif [[ "$arg" == "--mode0" ]]; then
        BWDIF_MODE=0
    elif [[ "$_NEXT_IS_PRESET" == true ]]; then
        PRESET="$arg"
        _NEXT_IS_PRESET=false
    elif [[ "$arg" == "--preset" ]]; then
        _NEXT_IS_PRESET=true
    else
        printf '[ERROR] Unknown option: %s\n' "$arg" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2
    fi
done

if [[ $_NEXT_IS_RUN_DIR == true || $_NEXT_IS_RUN_ID == true || $_NEXT_IS_OUTPUT_DIR == true ]]; then
    printf "[ERROR] Path option requires a value.\nTry '%s --help'.\n" "${0##*/}" >&2
    exit 2
fi
if [[ "$_NEXT_IS_CHAPTER_KEYFRAMES" == true ]]; then
    echo "[ERROR] --chapter-keyframes requires an OGM chapters.txt file." >&2
    exit 2
fi
if [[ "$_NEXT_IS_VERIFY_EXISTING" == true ]]; then
    echo "[ERROR] --verify-existing requires a completed output file." >&2
    exit 2
fi
if [[ "$_NEXT_IS_AUDIO" == true || ( "$AUDIO_MODE" != aac && "$AUDIO_MODE" != pcm ) ]]; then
    printf "[ERROR] --audio requires 'aac' or 'pcm'%s.\n" \
        "$([[ "$_NEXT_IS_AUDIO" == true ]] || printf ", not '%s'" "$AUDIO_MODE")" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi
if [[ -n "$VERIFY_EXISTING" && ! -s "$VERIFY_EXISTING" ]]; then
    echo "[ERROR] Existing output is missing or empty: $VERIFY_EXISTING" >&2
    exit 1
fi

# --- 3. Thread Count Resolution ---
# Default to half of logical CPU cores, minimum 4. --threads 0 passes through
# to libx264 as auto-detect (all cores).
# --threads N overrides the auto-detected value for concurrent-run scenarios.
if [[ -n "$THREADS" ]]; then
    # User override: 0 means libx264 auto (all cores), any N > 0 is explicit.
    THREADS_CMD="$THREADS"
    if [[ "$THREADS" -eq 0 ]]; then
        THREADS_LABEL="auto (libx264 default — all cores; --threads 0)"
    else
        THREADS_LABEL="$THREADS (--threads override)"
    fi
else
    _cpu_count=$(nproc 2>/dev/null || echo 4)
    THREADS_CMD=$(( _cpu_count / 2 ))
    (( THREADS_CMD < 4 )) && THREADS_CMD=4
    THREADS_LABEL="${THREADS_CMD} (auto: half of ${_cpu_count} logical cores, min 4)"
fi

# --- 3b. Preset Validation ---
# Preset affects encode speed and file size only, not visual quality at fixed CRF.
_VALID_PRESETS="ultrafast superfast veryfast faster fast medium slow slower veryslow placebo"
if [[ ! " $_VALID_PRESETS " =~ " $PRESET " ]]; then
    echo "Error: --preset value '$PRESET' is not a valid x264 preset." >&2
    echo "       Valid values: $_VALID_PRESETS" >&2
    exit 1
fi
PRESET_CMD="$PRESET"
if [[ "$PRESET" == "slower" ]]; then
    PRESET_LABEL="slower (default)"
else
    PRESET_LABEL="${PRESET} (--preset override)"
fi

# --- 4. Validate CRF ---
# Catches non-integer values (e.g. '--crf fast') before ffmpeg sees them,
# and warns when the value seems unreasonable for a kept archival output.
# Hard error above 51 (x264 maximum). Warnings are informational only.
if ! [[ "$CRF_VALUE" =~ ^[0-9]+$ ]]; then
    echo "Error: --crf requires a whole number (got: '$CRF_VALUE')." >&2
    exit 1
fi
if (( CRF_VALUE > 51 )); then
    echo "Error: CRF $CRF_VALUE is out of range — x264 maximum is 51." >&2
    exit 1
fi
# Shown with the preflight summary, next to the prompt it should inform.
CRF_WARNING=""
if (( CRF_VALUE > 20 )); then
    CRF_WARNING="⚠️  WARNING: CRF $CRF_VALUE prioritizes smaller files over preservation-level fidelity.
    On noisy analog sources, denoising may still make the result look cleaner
    than the original. Use CRF 16 or 14 when preservation fidelity is the priority."
elif (( CRF_VALUE < 12 )); then
    CRF_WARNING="⚠️  WARNING: CRF $CRF_VALUE is very low — files will be very large with
    negligible quality benefit over CRF 12–14 on SD source material."
fi

# --- 5. Validate Profile ---
# Each profile has two variants: 30fps (default) and 60fps (bwdif mode=1 masters).
#
# These profiles produce finished conventional encodes rather than inputs for
# neural enhancement. Lanczos scaling supplies some perceived sharpness, while
# --sharpen adds a conservative unsharp=3:3:0.3 pass when requested. Spatial
# denoise can therefore be stronger than it would be before detail synthesis.
# Temporal values in 60fps variants are halved because consecutive field-rate
# frames are closer in time and need less smoothing.
#
# Filter parameter reference:
#   hqdn3d=luma_sp:chroma_sp:luma_tmp:chroma_tmp
#     luma_sp / chroma_sp:   spatial (within-frame) denoise strength
#     luma_tmp / chroma_tmp: temporal (between-frame) denoise strength
#
# No profile deblocks or deinterlaces a second time. FFmpeg's pp deblocking
# got no quantiser values from the decoder here, so it ran at its weakest
# setting and changed the picture by a few levels at most; FFmpeg 8 no longer
# has it. bwdif, ahead of the profile in the chain, is the only deinterlacer.

declare -A PROFILES_30FPS=()
declare -A PROFILES_60FPS=()
declare -A PROFILE_DESCRIPTIONS=()
# none: preserve the decoded picture apart from required deinterlacing,
# yuv420p conversion, and any requested bottom mask. This is the default, and
# the non-AI reference a cleanup profile or an AI copy is compared with.
PROFILES_30FPS["none"]=""
PROFILES_60FPS["none"]=""
PROFILE_DESCRIPTIONS["none"]="No denoise, sharpening, or scaling profile filters."

# balanced: luma_sp lowered 3->2.5 to match pipeline; unsharp=3:3:0.15 added back.
# Lanczos handles high-frequency sharpness but unsharp recovers local contrast in
# shadows that lanczos does not address, matching pipeline tonal depth more closely.
PROFILES_30FPS["balanced"]="hqdn3d=2.5:3:6:6,unsharp=3:3:0.15"
PROFILES_60FPS["balanced"]="hqdn3d=2.5:3:3:3,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["balanced"]="Moderate denoise, temporal stability. Hi8/S-Video -> DVD."

# dvd_hq: comparison profile for high-bitrate DVD-recorder captures. At about
# 8Mbps, MPEG blocking should be much less prominent than in the lower-bitrate
# source balanced targets, so it uses lighter spatial and temporal hqdn3d
# strengths than balanced. Keep the established cadence rule: temporal
# strengths at field rate are half their frame-rate counterparts.
PROFILES_30FPS["dvd_hq"]="hqdn3d=1.5:2:3:3,unsharp=3:3:0.15"
PROFILES_60FPS["dvd_hq"]="hqdn3d=1.5:2:1.5:1.5,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["dvd_hq"]="Light analog-grain denoise. High-bitrate (~8Mbps) DVD MPG."

# aggressive: luma_sp lowered 4->3 to match pipeline; unsharp=3:3:0.15 added back.
PROFILES_30FPS["aggressive"]="hqdn3d=3:4:6:6,unsharp=3:3:0.15"
PROFILES_60FPS["aggressive"]="hqdn3d=3:4:3:3,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["aggressive"]="Strong spatial denoise. Heavy noise or composite captures."

# halo: spatial/temporal unchanged from pipeline; unsharp deliberately omitted.
# Adding unsharp after heavy denoise would reintroduce the edge artifacts this
# profile exists to suppress. Do not add unsharp here — use --sharpen only if
# you have verified the halo is fully gone in a --test run.
PROFILES_30FPS["halo"]="hqdn3d=4:4:8:8"
PROFILES_60FPS["halo"]="hqdn3d=4:4:4:4"
PROFILE_DESCRIPTIONS["halo"]="Heavy denoise to suppress ringing/ghosting around dark edges."

# dv: luma_sp lowered 2.5->2 to match pipeline; unsharp=3:3:0.15 added back.
# DV sources are genuinely sharp — test for ringing before using on clean footage.
PROFILES_30FPS["dv"]="hqdn3d=2:2.5:4:4,unsharp=3:3:0.15"
PROFILES_60FPS["dv"]="hqdn3d=2:2.5:2:2,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["dv"]="Light-moderate denoise. MiniDV/Digital8/DV AVI."

# hi8dv: luma_sp lowered 3->2 to match pipeline; unsharp=3:3:0.15 added back.
PROFILES_30FPS["hi8dv"]="hqdn3d=2:3:5:5,unsharp=3:3:0.15"
PROFILES_60FPS["hi8dv"]="hqdn3d=2:3:2.5:2.5,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["hi8dv"]="Moderate denoise targeting tape grain. Hi8 via Digital8/FireWire DV capture."

# vhsdv: luma_sp lowered 3->2.5, chroma_sp lowered 3.5->3 to match pipeline;
# unsharp=3:3:0.15 added back for shadow tonal depth.
PROFILES_30FPS["vhsdv"]="hqdn3d=2.5:3:5:5,unsharp=3:3:0.15"
PROFILES_60FPS["vhsdv"]="hqdn3d=2.5:3:2.5:2.5,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["vhsdv"]="Stronger chroma spatial denoise for VHS color-under noise. VHS via camcorder S-Video passthrough."

# vhsdv_composite: luma_sp lowered 3->2.5, chroma_sp lowered 4->3.5 to match
# pipeline; unsharp=3:3:0.15 added back for shadow tonal depth.
# The 0.5 chroma_sp gap vs vhsdv is preserved — composite genuinely needs more
# chroma smoothing than S-Video due to comb filter dot crawl and cross-colour.
PROFILES_30FPS["vhsdv_composite"]="hqdn3d=2.5:3.5:5:5,unsharp=3:3:0.15"
PROFILES_60FPS["vhsdv_composite"]="hqdn3d=2.5:3.5:2.5:2.5,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["vhsdv_composite"]="Elevated chroma spatial denoise for dot crawl/cross-colour from composite comb filter. VHS via camcorder composite passthrough."

VALID_PROFILES=("none" "balanced" "dvd_hq" "aggressive" "halo" "dv" "hi8dv" "vhsdv" "vhsdv_composite")
PROFILE_VALID=false
for p in "${VALID_PROFILES[@]}"; do
    [[ "$PROFILE" == "$p" ]] && PROFILE_VALID=true && break
done
if [[ "$PROFILE_VALID" == false ]]; then
    echo "Error: Unknown profile '$PROFILE'."
    echo "Valid profiles: ${VALID_PROFILES[*]}"
    exit 1
fi

# Build a human-readable sharpening label for the pre-flight summary.
# Both $PROFILE (validated above) and $SHARPEN (set during argument parsing)
# are known here, well before probing or FPS detection runs.
# halo carries no built-in unsharp; all other profiles include unsharp=3:3:0.15.
# --sharpen appends a further unsharp=3:3:0.3 pass on top.
if [[ "$PROFILE" == "halo" || "$PROFILE" == "none" ]]; then
    if [[ "$SHARPEN" == true ]]; then
        SHARPEN_LABEL="unsharp=3:3:0.3 (--sharpen only; profile has no built-in unsharp)"
    else
        SHARPEN_LABEL="none (profile has no built-in unsharp)"
    fi
else
    if [[ "$SHARPEN" == true ]]; then
        SHARPEN_LABEL="unsharp=3:3:0.15 (profile) + unsharp=3:3:0.3 (--sharpen)"
    else
        SHARPEN_LABEL="unsharp=3:3:0.15 (profile built-in)"
    fi
fi

# --- 6. Profile-Based Default Mask ---
# Head-switching noise at the bottom edge is an analog tape artifact present on
# VHS, Hi8, and any other analog tape source. It is absent on native digital
# sources (MiniDV/Digital8 footage recorded digitally) because there is no
# analog tape head transition to produce it.
#
# When the user has not explicitly provided a mask value, apply a profile-based
# default. A cleanup profile names its source: 'dv' covers a native digital
# recording, and every other cleanup profile an analog tape somewhere in the
# signal chain. 'none' names no source, so it removes no picture: the video may
# be from a digital camera, where the bottom rows are real picture.
#
# Default mask by profile:
#   none, dv           -> 0  (no tape named, or a native digital recording)
#   all other profiles -> 8  (analog tape source — head-switching noise expected)
#
# The user can always override by providing an explicit mask value on the
# command line: 8 for an analog tape copied without a cleanup profile, or 0
# for a tape source whose bottom edge is clean.

declare -A PROFILE_DEFAULT_MASK=()
PROFILE_DEFAULT_MASK["balanced"]=8
PROFILE_DEFAULT_MASK["dvd_hq"]=8
PROFILE_DEFAULT_MASK["none"]=0
PROFILE_DEFAULT_MASK["aggressive"]=8
PROFILE_DEFAULT_MASK["halo"]=8
PROFILE_DEFAULT_MASK["dv"]=0
PROFILE_DEFAULT_MASK["hi8dv"]=8
PROFILE_DEFAULT_MASK["vhsdv"]=8
PROFILE_DEFAULT_MASK["vhsdv_composite"]=8

if [[ "$MASK_EXPLICITLY_SET" == false ]]; then
    MASK_PIXELS="${PROFILE_DEFAULT_MASK[$PROFILE]}"
    MASK_SOURCE="profile default (use an explicit value to override)"
else
    MASK_SOURCE="user specified"
fi

# --- 7. Odd Mask Warning ---
# Odd mask values split 2x2 YUV420p chroma blocks, producing green/purple fringing.
if (( MASK_PIXELS % 2 != 0 )); then
    echo -e "\n⚠️  WARNING: Mask ($MASK_PIXELS) is an odd number."
    echo "    This can cause green/purple lines due to YUV420p chroma alignment."
    echo "    Recommend using $((MASK_PIXELS + 1)) instead."
fi

# --- 8. ISO Guard ---
if [[ "${SOURCE_INPUT,,}" == *.iso ]]; then
    echo -e "\n[!] ERROR: Cannot process .ISO files directly."
    echo "    1. Mount the ISO (e.g., open it in your file manager)."
    echo "    2. Extract content VOBs: run dvd_extract.sh on the ISO (handles menu VOB exclusion)."
    echo "       Or manually: 'cat VIDEO_TS/VTS_*_[1-9]*.VOB > master.mpg'"
    echo "       Note: VTS_*_0.VOB files are menu/navigation VOBs — exclude them."
    echo "    3. Run this script on the resulting .mpg file."
    exit 1
fi

# Resolve input mistakes before probing or creating a processing run. Relative
# paths are interpreted from the caller's directory, not this script's.
if [[ ! -f "$SOURCE_INPUT" || ! -r "$SOURCE_INPUT" ]]; then
    if [[ ! -e "$SOURCE_INPUT" ]]; then
        printf '[ERROR] Input file not found: %s\n' "$SOURCE_INPUT" >&2
    elif [[ ! -f "$SOURCE_INPUT" ]]; then
        printf '[ERROR] Input path is not a regular file: %s\n' "$SOURCE_INPUT" >&2
    else
        printf '[ERROR] Input file is not readable: %s\n' "$SOURCE_INPUT" >&2
    fi
    printf '  Working directory: %s\n' "$PWD" >&2
    if [[ "$SOURCE_INPUT" != /* ]]; then
        printf '  Relative input paths are resolved from this directory.\n' >&2
        local input_name
        input_name=$(basename -- "$SOURCE_INPUT")
        if [[ -f "./$input_name" && -r "./$input_name" ]]; then
            printf '  A file with that name exists here. Use this input path: ' >&2
            printf '%q\n' "./$input_name" >&2
        else
            printf '  Check the path, or provide the full path to the video file.\n' >&2
        fi
    fi
    exit 1
fi

# --- 9. Probe: Codec, Dimensions, FPS, Pixel Format, Field Order, SAR ---
echo ""
echo "--- Step 1: Probing source ---"

# Keep ffprobe's diagnostics and add context before errexit can end the
# script. Optional probes below retain their own fallbacks for missing fields.
probe_source() {
    local description=$1
    shift
    if ffprobe -v error "$@" "$SOURCE_INPUT"; then
        return 0
    fi
    printf '[ERROR] ffprobe failed while reading %s.\n' "$description" >&2
    printf '  Input file: %s\n  Working directory: %s\n' "$SOURCE_INPUT" "$PWD" >&2
    return 1
}

# Individual ffprobe calls per field work on raw .dv files without any special
# format hints. A single JSON probe with grep/sed parsing
# is avoided because fields like duration are absent in raw DV containers,
# causing set -e to exit silently on empty variables.

SOURCE_CODEC=$(probe_source 'the video codec' -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1)

if [[ -z "$SOURCE_CODEC" ]]; then
    printf '[ERROR] No video stream found in input file: %s\n' "$SOURCE_INPUT" >&2
    printf '  Choose a video file; this input cannot be enhanced.\n' >&2
    exit 1
fi

SRC_WIDTH=$(probe_source 'the video width' -select_streams v:0 \
    -show_entries stream=width \
    -of default=noprint_wrappers=1:nokey=1)

SRC_HEIGHT=$(probe_source 'the video height' -select_streams v:0 \
    -show_entries stream=height \
    -of default=noprint_wrappers=1:nokey=1)

PIX_FMT=$(probe_source 'the pixel format' -select_streams v:0 \
    -show_entries stream=pix_fmt \
    -of default=noprint_wrappers=1:nokey=1)

STREAM_FPS=$(probe_source 'the frame rate' -select_streams v:0 \
    -show_entries stream=r_frame_rate \
    -of default=noprint_wrappers=1:nokey=1)

# Stream-level duration — absent in raw DV containers; handled gracefully
# in the timestamp detection section via format-level and packet-count fallbacks.
STREAM_DUR=$(probe_source 'the video duration' -select_streams v:0 \
    -show_entries stream=duration \
    -of default=noprint_wrappers=1:nokey=1)

FIELD_ORDER_RAW=$(probe_source 'the field order' -select_streams v:0 \
    -show_entries stream=field_order \
    -of default=noprint_wrappers=1:nokey=1)

SRC_SAR=$(probe_source 'the pixel aspect ratio' -select_streams v:0 \
    -show_entries stream=sample_aspect_ratio \
    -of default=noprint_wrappers=1:nokey=1)

AUDIO_FORMAT=$(probe_source 'the audio codec' -select_streams a:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1)

# Where the audio begins on the source's presentation timeline, and its
# sample rate. The A/V origin section below compares this start with the
# first presented video frame.
SOURCE_AUDIO_START=$(ffprobe -v error -select_streams a:0 \
    -show_entries stream=start_time \
    -of default=noprint_wrappers=1:nokey=1 \
    "$SOURCE_INPUT" 2>/dev/null || true)
SOURCE_AUDIO_RATE=$(ffprobe -v error -select_streams a:0 \
    -show_entries stream=sample_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$SOURCE_INPUT" 2>/dev/null || true)
FORMAT_START=$(ffprobe -v error \
    -show_entries format=start_time \
    -of default=noprint_wrappers=1:nokey=1 \
    "$SOURCE_INPUT" 2>/dev/null || true)

# Validate minimum required fields before proceeding.
if [[ -z "$SRC_WIDTH" || -z "$SRC_HEIGHT" || -z "$STREAM_FPS" ]]; then
    echo "[!] ERROR: ffprobe returned incomplete metadata for: $SOURCE_INPUT"
    echo "    codec=$SOURCE_CODEC  width=${SRC_WIDTH:-empty}  height=${SRC_HEIGHT:-empty}  fps=${STREAM_FPS:-empty}"
    exit 1
fi

# Evaluate FPS fraction (e.g. "30000/1001" -> 29.970)
SOURCE_FPS_FLOAT=$(echo "$STREAM_FPS" | awk -F'/' \
    '{ if (NF==2 && $2!=0) printf "%.3f", $1/$2; else printf "%.3f", $1 }')

echo "  $SOURCE_CODEC ${SRC_WIDTH}x${SRC_HEIGHT} ${PIX_FMT:-unknown}, $STREAM_FPS fps, audio ${AUDIO_FORMAT:-none}, SAR ${SRC_SAR:-not set}"

# --- 10. Broken Timestamp Detection ---
# Hauppauge and some AVI muxers write absurd DTS values that produce durations
# > 24 hours. MKV stream duration is often simply absent (0). Both require
# falling through to a better duration source and trigger +genpts on encode.
#
# Duration resolution priority (mirrors probe_video.py check_bitrate_health):
#   1. Stream-level duration  — fast; reliable for AVI/MP4 with intact headers
#   2. Format-level duration  — fast; reliable for MKV and most other containers
#   3. Packet count           — fast; no decoding, reads index only
#   4. Frame count            — last resort; decodes every frame, slow on large files
#
# If all four tiers fail the script aborts — there is no silent fallback.
# +genpts is enabled whenever the stream-level duration was absent or unrealistic,
# regardless of which later tier successfully resolved the duration.

echo ""
echo "--- Step 2: Checking timestamps ---"

FFLAGS=""
BROKEN_DURATION=false
NEEDS_GENPTS=false

# Tier 1: stream-level duration
DURATION_SEC=""
if [[ -n "$STREAM_DUR" && "$STREAM_DUR" != "N/A" ]]; then
    IS_UNREALISTIC=$(echo "$STREAM_DUR" | awk '{ print ($1 <= 0 || $1 > 86400) ? "yes" : "no" }')
    if [[ "$IS_UNREALISTIC" == "no" ]]; then
        DURATION_SEC="$STREAM_DUR"
        echo "  Duration:   ${DURATION_SEC}s  (stream-level)"
    else
        BROKEN_DURATION=true
        NEEDS_GENPTS=true
        echo "  [WARN] Stream-level duration is unrealistic ($STREAM_DUR s) — trying format level."
    fi
else
    BROKEN_DURATION=true
    NEEDS_GENPTS=true
    echo "  [WARN] Stream-level duration absent — trying format level."
fi

# Tier 2: format-level duration (MKV stores it here, not in the stream)
if [[ "$BROKEN_DURATION" == true ]]; then
    FMT_DUR=$(probe_source 'the container duration' \
        -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1)
    IS_UNREALISTIC=$(echo "${FMT_DUR:-0}" | awk '{ print ($1 <= 0 || $1 > 86400) ? "yes" : "no" }')
    if [[ -n "$FMT_DUR" && "$FMT_DUR" != "N/A" && "$IS_UNREALISTIC" == "no" ]]; then
        DURATION_SEC="$FMT_DUR"
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (format/container level)"
    else
        echo "  [WARN] Format-level duration also unreliable — trying packet count."
    fi
fi

# Tier 3: packet count (reads index, no decoding)
if [[ "$BROKEN_DURATION" == true ]]; then
    PKT_COUNT=$(ffprobe -v error \
        -select_streams v:0 \
        -count_packets \
        -show_entries stream=nb_read_packets \
        -of default=nw=1:nk=1 \
        "$SOURCE_INPUT" 2>/dev/null || true)
    if [[ "$PKT_COUNT" =~ ^[0-9]+$ ]] && (( PKT_COUNT > 0 )); then
        DURATION_SEC=$(echo "$PKT_COUNT $SOURCE_FPS_FLOAT" | awk '{ printf "%.3f", $1 / $2 }')
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (estimated from $PKT_COUNT packets)"
    else
        echo "  [WARN] Packet count unavailable — falling back to full frame decode (slow)."
    fi
fi

# Tier 4: frame count — decodes every frame; slow on long files
if [[ "$BROKEN_DURATION" == true ]]; then
    echo "  [WARN] Counting frames to determine duration (may take several minutes)..."
    FRAME_COUNT=$(ffprobe -v error \
        -count_frames \
        -select_streams v:0 \
        -show_entries stream=nb_read_frames \
        -of default=nw=1:nk=1 \
        "$SOURCE_INPUT" 2>/dev/null || true)
    if [[ "$FRAME_COUNT" =~ ^[0-9]+$ ]] && (( FRAME_COUNT > 0 )); then
        DURATION_SEC=$(echo "$FRAME_COUNT $SOURCE_FPS_FLOAT" | awk '{ printf "%.3f", $1 / $2 }')
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (estimated from $FRAME_COUNT frames)"
    fi
fi

if [[ "$BROKEN_DURATION" == true ]]; then
    echo ""
    echo "[!] ERROR: Could not determine video duration through any available method."
    echo "    The file may be corrupt or have a completely broken container."
    echo "    Try: ffprobe -v error -show_format -show_streams \"$SOURCE_INPUT\""
    exit 1
fi

if [[ "$NEEDS_GENPTS" == true ]]; then
    FFLAGS="-fflags +genpts"
    echo "  [INFO] Broken/missing stream timestamps — enabling PTS regeneration (+genpts)."
fi

# --- A/V origin ---
# The output timeline starts at the first presented video frame: the filter
# chain rebases the video to it with setpts=PTS-STARTPTS, and chapter marks
# are measured from it. ffmpeg on its own rebases every stream to the
# container start instead. In a DVD recorder's MPEG-PS that is the audio
# stream, which opens some tenths of a second before the first picture (a
# lead-in dvd_trim.sh keeps), so an audio track left to ffmpeg's rebase plays
# late by exactly that lead. Section 13 chooses the audio treatment from the
# offset measured here, and the post-encode verification confirms it.
#
# The origin is the first frame the decoder emits, probed with the encode's
# own flags: an open GOP's leading B-frames are skipped, so the stream's
# start_time metadata can name a frame that is never presented.
VIDEO_ORIGIN=$(ffprobe -v error $FFLAGS -select_streams v:0 \
    -show_entries frame=best_effort_timestamp_time -of default=nw=1:nk=1 \
    -read_intervals '%+#60' "$SOURCE_INPUT" 2>/dev/null \
    | grep -m1 -E '^[0-9]+([.][0-9]+)?$' || true)
[[ "$VIDEO_ORIGIN" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo ""
    echo "[!] ERROR: Could not determine the timestamp of the first presented video frame."
    echo "    The output timeline starts there and the audio is aligned to it."
    echo "    Try: ffprobe -v error -select_streams v:0 -show_frames -read_intervals '%+#60' \"$SOURCE_INPUT\""
    exit 1
}
[[ "$FORMAT_START" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || FORMAT_START=0
# Player time -- mpv's time-pos, ffmpeg's -ss, the reviewed chapter marks --
# counts from the container start; the output counts from the first presented
# frame. Anything placed on the output timeline moves earlier by this much,
# which is also where a leading audio track is cut in ffmpeg's rebased input
# timeline (container start = 0).
OUTPUT_ORIGIN_SHIFT=$(awk -v origin="$VIDEO_ORIGIN" -v start="$FORMAT_START" \
    'BEGIN { printf "%.6f", origin - start }')
AUDIO_LEAD=""
AUDIO_TRIM_START="$OUTPUT_ORIGIN_SHIFT"
if [[ -n "$AUDIO_FORMAT" ]]; then
    [[ "$SOURCE_AUDIO_START" =~ ^-?[0-9]+([.][0-9]+)?$ && "$SOURCE_AUDIO_RATE" =~ ^[1-9][0-9]*$ ]] || {
        echo ""
        echo "[!] ERROR: Could not determine where the source audio starts"
        echo "    (start ${SOURCE_AUDIO_START:-unknown}, sample rate ${SOURCE_AUDIO_RATE:-unknown})."
        echo "    Without it the audio cannot be aligned to the first presented video frame."
        exit 1
    }
    # Positive when the audio starts before the first frame.
    AUDIO_LEAD=$(awk -v origin="$VIDEO_ORIGIN" -v audio="$SOURCE_AUDIO_START" \
        'BEGIN { printf "%.6f", origin - audio }')
    AV_START_NOTE=$(awk -v lead="$AUDIO_LEAD" 'BEGIN {
        if (lead > 0.001) printf "audio leads by %.6fs", lead;
        else if (lead < -0.001) printf "audio lags by %.6fs", -lead;
        else printf "together (offset %.6fs)", lead }')
    echo "  A/V start:  video ${VIDEO_ORIGIN}s (first presented frame), audio ${SOURCE_AUDIO_START}s — ${AV_START_NOTE}"
fi

# --- 11. Interlace and Field Order Detection ---
# Priority mirrors probe_video.py detect_interlace():
#   1. DV codec shortcut
#   2. ffprobe stream field_order metadata
#   3. ffprobe frame-level interlaced_frame flags (first 50 frames)
#   4. ffmpeg idet pixel-level heuristic (last resort — slow)
#
# Ambiguous idet results (15-20% interlace ratio) abort with instructions
# rather than silently defaulting to either progressive or interlaced.

echo ""
echo "--- Step 3: Detecting scan type and field order ---"

IS_INTERLACED=false
PARITY="-1"
FIELD_ORDER="Unknown"
FIELD_ORDER_UC="${FIELD_ORDER_RAW^^}"

IS_DV_SOURCE=false
if [[ "$SOURCE_CODEC" == dv* ]]; then
    # DV from FireWire capture is always BFF on NTSC regardless of what ffprobe
    # reports. The AVI container does not store field order metadata for DV
    # streams, causing ffprobe to return 'unknown'. Shortcut here to avoid
    # misleading fallthrough to later detection tiers.
    IS_DV_SOURCE=true
    IS_INTERLACED=true
    PARITY="1"
    FIELD_ORDER="Interlaced BFF (Bottom Field First — DV/NTSC, codec-based detection)"
    echo "  [Tier 1] DV codec detected ($SOURCE_CODEC) — BFF assumed (NTSC standard)."
    echo "  [INFO]   'AC EOB marker' warnings during encode are normal for DV tape"
    echo "           leader frames and will stop after the first few seconds."

elif [[ "$FIELD_ORDER_UC" == "PROGRESSIVE" ]]; then
    IS_INTERLACED=false
    PARITY="-1"
    FIELD_ORDER="Progressive"
    echo "  [Tier 2] ffprobe field_order: Progressive"

elif [[ "$FIELD_ORDER_UC" == "TT" ]]; then
    IS_INTERLACED=true
    PARITY="0"
    FIELD_ORDER="Interlaced TFF (Top Field First — ffprobe stream metadata)"
    echo "  [Tier 2] ffprobe field_order: TFF (Top Field First)"

elif [[ "$FIELD_ORDER_UC" == "BB" || "$FIELD_ORDER_UC" == "BT" ]]; then
    IS_INTERLACED=true
    PARITY="1"
    FIELD_ORDER="Interlaced BFF (Bottom Field First — ffprobe stream metadata)"
    echo "  [Tier 2] ffprobe field_order: BFF (Bottom Field First)"

else
    # Tier 2 was inconclusive. Proceed through tiers 3 and 4.
    echo "  [Tier 2] ffprobe field_order: '${FIELD_ORDER_RAW:-unknown}' — trying frame flags."
    echo "  [Tier 3] Checking interlaced_frame flags on first 50 frames..."

    FRAME_FLAGS=$(ffprobe -v error \
        -select_streams v:0 \
        -show_frames \
        -read_intervals "%+#50" \
        "$SOURCE_INPUT" 2>/dev/null || true)

    INTERLACED_SUM=$(echo "$FRAME_FLAGS" | grep "interlaced_frame=" | \
        awk -F= '{s+=$2} END {print s+0}')
    INTERLACED_COUNT=$(echo "$FRAME_FLAGS" | grep -c "interlaced_frame=" || true)

    TIER3_RESOLVED=false

    if [[ "$INTERLACED_COUNT" -gt 0 && "$INTERLACED_SUM" -eq 0 ]]; then
        IS_INTERLACED=false
        PARITY="-1"
        FIELD_ORDER="Progressive (frame-flag detection — 0/$INTERLACED_COUNT frames interlaced)"
        echo "  [Tier 3] Result: Progressive (0/$INTERLACED_COUNT frames flagged interlaced)"
        TIER3_RESOLVED=true

    elif [[ "$INTERLACED_COUNT" -gt 0 && "$INTERLACED_SUM" -gt 0 ]]; then
        TFF_SUM=$(echo "$FRAME_FLAGS" | grep "top_field_first=" | \
            awk -F= '{s+=$2} END {print s+0}')
        TFF_COUNT=$(echo "$FRAME_FLAGS" | grep -c "top_field_first=" || true)

        if [[ "$TFF_COUNT" -gt 0 ]]; then
            BFF_SUM=$(( TFF_COUNT - TFF_SUM ))
            IS_INTERLACED=true
            TIER3_RESOLVED=true
            if (( TFF_SUM > BFF_SUM )); then
                PARITY="0"
                FIELD_ORDER="Interlaced TFF (Top Field First — frame-flag detection)"
                echo "  [Tier 3] Result: Interlaced TFF ($TFF_SUM TFF / $BFF_SUM BFF of $TFF_COUNT frames)"
            else
                PARITY="1"
                FIELD_ORDER="Interlaced BFF (Bottom Field First — frame-flag detection)"
                echo "  [Tier 3] Result: Interlaced BFF ($BFF_SUM BFF / $TFF_SUM TFF of $TFF_COUNT frames)"
            fi
        else
            echo "  [Tier 3] Interlaced frames detected but top_field_first absent — falling through to idet."
        fi
    else
        echo "  [Tier 3] No interlaced_frame flags present — falling through to idet."
    fi

    # Tier 4: idet pixel-level heuristic — reached only when tiers 1-3 are inconclusive.
    if [[ "$TIER3_RESOLVED" == false ]]; then
        echo "  [Tier 4] Running idet on first 500 frames (pixel-level analysis — may take a moment)..."

        IDET_OUTPUT=$(ffmpeg -i "$SOURCE_INPUT" \
            -filter:v idet \
            -frames:v 500 \
            -an -f null - 2>&1 || true)

        IDET_LINE=$(echo "$IDET_OUTPUT" | grep "Multi frame detection:" | tail -1)

        if [[ -z "$IDET_LINE" ]]; then
            echo ""
            echo "[!] ERROR: idet filter produced no usable output."
            echo "    The file may be corrupt or unreadable by ffmpeg."
            echo "    Try: ffmpeg -i \"$SOURCE_INPUT\" -filter:v idet -frames:v 50 -an -f null -"
            exit 1
        fi

        IDET_TFF=$(echo  "$IDET_LINE" | grep -oP 'TFF:\s*\K[0-9]+')
        IDET_BFF=$(echo  "$IDET_LINE" | grep -oP 'BFF:\s*\K[0-9]+')
        IDET_PROG=$(echo "$IDET_LINE" | grep -oP 'Progressive:\s*\K[0-9]+')
        IDET_TOTAL=$(( IDET_TFF + IDET_BFF + IDET_PROG ))

        echo "  [Tier 4] idet: TFF=$IDET_TFF  BFF=$IDET_BFF  Progressive=$IDET_PROG  Total=$IDET_TOTAL"

        if (( IDET_TOTAL == 0 )); then
            echo ""
            echo "[!] ERROR: idet returned all-zero counts."
            echo "    The file may have no decodable frames in the first 500."
            echo "    Try playing the file in VLC to confirm it is readable."
            exit 1
        fi

        IDET_INTERLACE_RATIO=$(echo "$IDET_TFF $IDET_BFF $IDET_TOTAL" | \
            awk '{ printf "%.4f", ($1 + $2) / $3 }')

        # Thresholds mirror probe_video.py:
        #   < 15%  -> progressive (field artifacts are codec noise in a clean source)
        #   15-20% -> ambiguous — abort rather than guess wrong
        #   > 20%  -> interlaced
        IS_PROGRESSIVE_IDET=$(echo "$IDET_INTERLACE_RATIO" | \
            awk '{ print ($1 < 0.15) ? "yes" : "no" }')
        IS_AMBIGUOUS_IDET=$(echo "$IDET_INTERLACE_RATIO" | \
            awk '{ print ($1 >= 0.15 && $1 <= 0.20) ? "yes" : "no" }')

        if [[ "$IS_PROGRESSIVE_IDET" == "yes" ]]; then
            IS_INTERLACED=false
            PARITY="-1"
            FIELD_ORDER="Progressive (idet: interlace ratio ${IDET_INTERLACE_RATIO}, below 15% threshold)"
            echo "  [Tier 4] Result: Progressive (ratio ${IDET_INTERLACE_RATIO} < 0.15)"

        elif [[ "$IS_AMBIGUOUS_IDET" == "yes" ]]; then
            echo ""
            echo "[!] ERROR: idet result is ambiguous (interlace ratio ${IDET_INTERLACE_RATIO}, in the 15-20% grey zone)."
            echo "    Cannot safely determine whether this source is interlaced or progressive."
            echo ""
            echo "    To diagnose:"
            echo "      Play the file in VLC and look for comb teeth (alternating horizontal"
            echo "      lines) on fast-moving edges. Combing = interlaced; smooth = progressive."
            echo ""
            echo "    To proceed:"
            echo "      If interlaced: the source is likely NTSC analog (VHS/Hi8/DV)."
            echo "        Re-run with the same arguments — the script will use bwdif with"
            echo "        parity auto-detect if field order cannot be determined upstream."
            echo "        If you know the field order, open an issue with your ffprobe output."
            echo "      If progressive: the idet hits are likely compression artifacts."
            echo "        The source does not need deinterlacing."
            exit 1

        else
            # ratio > 20% -> interlaced
            IS_INTERLACED=true
            if (( IDET_TFF > IDET_BFF )); then
                PARITY="0"
                FIELD_ORDER="Interlaced TFF (Top Field First — idet: TFF=$IDET_TFF BFF=$IDET_BFF)"
                echo "  [Tier 4] Result: Interlaced TFF (ratio ${IDET_INTERLACE_RATIO})"
            else
                PARITY="1"
                FIELD_ORDER="Interlaced BFF (Bottom Field First — idet: BFF=$IDET_BFF TFF=$IDET_TFF)"
                echo "  [Tier 4] Result: Interlaced BFF (ratio ${IDET_INTERLACE_RATIO})"
            fi
        fi
    fi
fi

# --- 12. Filter-Cadence Profile Variant Selection ---
# hqdn3d runs after bwdif, so select from the cadence entering hqdn3d rather
# than from the source stream rate alone. Field-rate deinterlacing doubles a
# 29.97i/25i source before the profile filter. Progressive sources above 45fps
# already arrive at field rate. --60fps remains an explicit override.
USE_60FPS_PROFILE=false
if [[ "$FORCE_60FPS" == true ]]; then
    USE_60FPS_PROFILE=true
    echo ""
    echo "  [INFO] --60fps flag: using 60fps profile variant."
elif [[ "$IS_INTERLACED" == true && "$BWDIF_MODE" -eq 1 ]]; then
    USE_60FPS_PROFILE=true
    echo ""
    echo "  [INFO] Field-rate bwdif output: using 60fps profile variant."
elif (( $(echo "$SOURCE_FPS_FLOAT > 45" | bc -l) )); then
    USE_60FPS_PROFILE=true
    echo ""
    echo "  [INFO] Source FPS ($SOURCE_FPS_FLOAT) > 45 — auto-selecting 60fps profile variant."
fi

if [[ "$PROFILE" == "none" ]]; then
    PREFILTER_VF=""
    FPS_LABEL="no cleanup filters"
elif [[ "$USE_60FPS_PROFILE" == true ]]; then
    PREFILTER_VF="${PROFILES_60FPS[$PROFILE]}"
    FPS_LABEL="60fps hqdn3d variant"
else
    PREFILTER_VF="${PROFILES_30FPS[$PROFILE]}"
    FPS_LABEL="30fps hqdn3d variant"
fi

# --- 13. Audio Strategy ---
# --audio aac (the default) encodes AAC 192k in an MP4. --audio pcm keeps a
# PCM source's sound in an MKV, since MP4 cannot carry PCM; any other sound
# would have to be decoded, which is not what keeping it means, so it is
# refused before anything is created.
if [[ "$AUDIO_MODE" == aac ]]; then
    AUDIO_CMD="-c:a aac -b:a 192k"
    AUDIO_PLAN="CONVERT (AAC 192k)"
    CONTAINER="mp4"
elif [[ "$AUDIO_FORMAT" == pcm* ]]; then
    AUDIO_CMD="-c:a copy"
    AUDIO_PLAN="LOSSLESS (PCM preserved bit-for-bit — output container: .mkv)"
    CONTAINER="mkv"
elif [[ -z "$AUDIO_FORMAT" ]]; then
    AUDIO_CMD="-c:a copy"
    AUDIO_PLAN="NONE (the source has no audio)"
    CONTAINER="mp4"
else
    echo "[ERROR] --audio pcm keeps PCM sound, and this source's sound is ${AUDIO_FORMAT}." >&2
    echo "        Use --audio aac (the default) to encode it as AAC." >&2
    exit 1
fi

# --- 13b. Audio Origin ---
# Both output streams begin at the first presented video frame. A leading
# audio track (a DVD recorder's lead-in, an MP2 encoder's delay samples) is
# cut at that frame: the dropped samples have no picture. A lagging track is
# padded with silence up to it. Either needs the audio decoded, so with
# --audio pcm the PCM is re-encoded as the same PCM codec, which keeps every
# retained sample bit-for-bit.
AUDIO_FILTER=""
AUDIO_FILTER_ARGS=()
AUDIO_ORIGIN_OUT=""
if [[ -n "$AUDIO_FORMAT" ]]; then
    if awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead > 0.001) }'; then
        AUDIO_FILTER="atrim=start=${AUDIO_TRIM_START},asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_OUT="source audio starts ${AUDIO_LEAD}s before the first frame; that audio-only lead-in is dropped and the rest is aligned to the picture"
    elif awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead < -0.001) }'; then
        PAD_SAMPLES=$(awk -v lead="$AUDIO_LEAD" -v rate="$SOURCE_AUDIO_RATE" \
            'BEGIN { printf "%d", -lead * rate + 0.5 }')
        AUDIO_FILTER="adelay=${PAD_SAMPLES}S:all=1,asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_OUT="source audio starts ${AUDIO_LEAD#-}s after the first frame; ${PAD_SAMPLES} samples of silence pad the gap"
    else
        AUDIO_ORIGIN_OUT="audio and video start together (offset ${AUDIO_LEAD}s)"
    fi
    if [[ -n "$AUDIO_FILTER" && "$AUDIO_MODE" == pcm ]]; then
        AUDIO_CMD="-c:a $AUDIO_FORMAT"
        AUDIO_PLAN="LOSSLESS (${AUDIO_FORMAT} re-encoded as ${AUDIO_FORMAT} from the video origin — output container: .mkv)"
    fi
    [[ -z "$AUDIO_FILTER" ]] || AUDIO_FILTER_ARGS=(-af "$AUDIO_FILTER")
fi

# --- 14. DAR (Display Aspect Ratio) Auto-Detection ---
#
# Priority:
#   1. --dar override (user always wins)
#   2. SAR metadata from container, if set and non-trivial
#      SAR 8:9   -> NTSC 4:3  (720x480 -> display 640x480)
#      SAR 32:27 -> NTSC 16:9 (720x480 -> display 853x480)
#      SAR 16:15 -> PAL 4:3   (720x576 -> display 768x576)
#      SAR 64:45 -> PAL 16:9  (720x576 -> display 1024x576)
#   3. Resolution heuristics for formats where SAR is absent (e.g. raw DV AVI)
#      720x480 / 704x480 / 352x480 -> 4:3 NTSC default
#      720x576 / 704x576 / 352x576 -> 4:3 PAL default
#      352x240 / 352x288            -> 4:3 VCD/half-D1
#      Anything else                -> square pixels assumed
#
# --scale N multiplies pixel dimensions but does not change the display aspect
# ratio — the same DAR value is correct at any scale factor.

echo ""
echo "--- Step 4: Detecting display aspect ratio ---"

DAR=""
DAR_SOURCE=""

gcd() {
    local a=$1 b=$2
    while (( b )); do local t=$b; b=$(( a % b )); a=$t; done
    echo "$a"
}

if [[ -n "$DAR_OVERRIDE" ]]; then
    DAR="$DAR_OVERRIDE"
    DAR_SOURCE="user override (--dar)"

elif [[ -n "$SRC_SAR" && "$SRC_SAR" != "N/A" && "$SRC_SAR" != "0:1" && "$SRC_SAR" != "1:1" ]]; then
    SAR_NUM=$(echo "$SRC_SAR" | cut -d: -f1)
    SAR_DEN=$(echo "$SRC_SAR" | cut -d: -f2)
    DISPLAY_W=$(( SRC_WIDTH * SAR_NUM / SAR_DEN ))
    G=$(gcd "$DISPLAY_W" "$SRC_HEIGHT")
    DAR="$(( DISPLAY_W / G )):$(( SRC_HEIGHT / G ))"
    DAR_SOURCE="SAR metadata (${SRC_SAR} -> display ${DISPLAY_W}x${SRC_HEIGHT})"

else
    case "${SRC_WIDTH}x${SRC_HEIGHT}" in
        720x480|704x480|352x480)
            DAR="4:3"
            DAR_SOURCE="resolution heuristic (NTSC 4:3 default; use --dar 16:9 to override for widescreen DV)"
            ;;
        720x576|704x576|352x576)
            DAR="4:3"
            DAR_SOURCE="resolution heuristic (PAL 4:3 default; use --dar 16:9 to override for widescreen)"
            ;;
        352x240|352x288)
            DAR="4:3"
            DAR_SOURCE="resolution heuristic (VCD/half-D1 4:3)"
            ;;
        *)
            DAR=""
            DAR_SOURCE="square pixels assumed (no SAR metadata, no matching heuristic)"
            ;;
    esac
fi

if [[ -n "$DAR" ]]; then
    DAR_CMD="-aspect $DAR"
    DAR_LABEL="$DAR  ($DAR_SOURCE)"
else
    DAR_CMD=""
    DAR_LABEL="not set — square pixels  ($DAR_SOURCE)"
fi
echo "  DAR: $DAR_LABEL"

# --- 15. Lanczos Upscale and Optional Sharpen ---
# Scale and sharpen are kept separate from PREFILTER_VF so they can be
# appended AFTER the drawbox mask in the filter chain (step 16).
# This ensures drawbox operates at source resolution and the mask value refers
# to source pixels regardless of scale factor.
# If scale were inside PREFILTER_VF it would run before drawbox, causing the
# mask to cover only source-resolution pixels on an already-upscaled frame.
UPSCALE_LABEL=""
POSTFILTER_VF=""
if [[ "$SCALE_FACTOR" -gt 1 ]]; then
    POSTFILTER_VF="scale=iw*${SCALE_FACTOR}:ih*${SCALE_FACTOR}:flags=lanczos"
    UPSCALE_LABEL="_${SCALE_FACTOR}x"
fi
if [[ "$SHARPEN" == true ]]; then
    if [[ -n "$POSTFILTER_VF" ]]; then
        POSTFILTER_VF="${POSTFILTER_VF},unsharp=3:3:0.3"
    else
        POSTFILTER_VF="unsharp=3:3:0.3"
    fi
fi

# --- 16. Path and Filename Setup ---
BASE_NAME=$(basename "$SOURCE_INPUT")
FILE_STEM="${BASE_NAME%.*}"
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")

# Describe the encoded frame rate explicitly. bwdif mode=1 emits one output
# frame per field, so an interlaced 30000/1001 source becomes 60000/1001.
OUTPUT_FPS_RATIONAL="$STREAM_FPS"
if [[ "$IS_INTERLACED" == true && "$BWDIF_MODE" -eq 1 ]]; then
    OUTPUT_FPS_RATIONAL=$(python3 - "$STREAM_FPS" <<'PYEOF'
from fractions import Fraction
import sys
print(Fraction(sys.argv[1]) * 2)
PYEOF
)
fi
OUTPUT_FPS_FLOAT=$(awk -F/ '{ if (NF == 2 && $2 != 0) printf "%.3f", $1/$2; else printf "%.3f", $1 }' \
    <<< "$OUTPUT_FPS_RATIONAL")

# A settings name shows the cleanup profile when one is applied. "none"
# applies none, so it adds no label; the other parts of the name state the
# scale, frame rate, CRF and mask.
PROFILE_LABEL=""
if [[ "$PROFILE" != "none" ]]; then
    PROFILE_LABEL="_${PROFILE}"
fi

# One run, one directory: the enhanced video, the log describing how it was
# made, and the manifest live together under a run id, so the result can be
# copied to an external device in one command. --output-dir still decides where
# the video itself lands, for a caller placing it somewhere of its own.
if [[ -z "$RUN_DIR" ]]; then
    [[ -n "$RUN_ID" ]] || RUN_ID=$(run_make_id "enhance-${FILE_STEM}")
    run_validate_id "$RUN_ID" || exit 2
    RUN_DIR="$(run_root "$PRESERVATION_ROOT")/${RUN_ID}"
fi
RUN_DIR=$(realpath -m -- "$RUN_DIR")
RUN_CREATED_HERE=false
[[ -d "$RUN_DIR" ]] || RUN_CREATED_HERE=true
run_create "$RUN_DIR" >/dev/null || { echo "[ERROR] could not create run directory: $RUN_DIR"; exit 1; }
OWNS_RUN=true
[[ ${VPT_PARENT_RUN:-} != "$RUN_DIR" ]] || OWNS_RUN=false

# Declining the preflight prompt is not a run. Only a run this invocation
# created and owns is removed; a --run-dir being resumed, or a parent batch's
# run, is left exactly as found.
discard_unstarted_run() {
    $OWNS_RUN && $RUN_CREATED_HERE || return 0
    run_discard_unstarted "$RUN_DIR" && echo "[INFO] Removed the unused run directory: $RUN_DIR"
}
if $OWNS_RUN; then
    run_begin_log "$RUN_DIR" || exit 1
    run_manifest_init "$RUN_DIR" enhance "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
    run_manifest_set "$RUN_DIR" settings "$(python3 -c 'import json,sys; print(json.dumps(dict(zip(["profile","scale","crf","mask","deinterlace_mode","audio","preset","test"],sys.argv[1:]))))' "$PROFILE" "$SCALE_FACTOR" "$CRF_VALUE" "$MASK_PIXELS" "$BWDIF_MODE" "$AUDIO_PLAN" "$PRESET_CMD" "$TEST_MODE")" || exit 1
fi
run_manifest_append "$RUN_DIR" sources "$(run_json_string "$SOURCE_INPUT")" || {
    echo "[ERROR] could not record run source"; exit 1; }

# The common root or output directory may be a symlink — validate it the
# same way capture_passthrough.sh validates CAPTURE_ROOT.
if [[ -n "$OUTPUT_DIR_OVERRIDE" ]]; then
    OUTPUT_DIR="$OUTPUT_DIR_OVERRIDE"
else
    OUTPUT_DIR=$(run_videos_dir "$RUN_DIR")
fi

if [ ! -e "$OUTPUT_DIR" ]; then
    if [ -L "$OUTPUT_DIR" ]; then
        echo "[ERROR] Output directory is a broken symlink: $OUTPUT_DIR"
        echo "        Fix with: ln -sf /path/to/actual/storage $OUTPUT_DIR"
        exit 1
    fi
    mkdir -p "$OUTPUT_DIR" || {
        echo "[ERROR] Failed to create output directory: $OUTPUT_DIR"
        exit 1
    }
    echo "[INFO] Created output directory: $OUTPUT_DIR"
fi

if [ ! -d "$OUTPUT_DIR" ]; then
    echo "[ERROR] Output path exists but is not a directory: $OUTPUT_DIR"
    exit 1
fi

if [ ! -w "$OUTPUT_DIR" ]; then
    echo "[ERROR] Output directory is not writable: $OUTPUT_DIR"
    exit 1
fi

if [[ "$IS_INTERLACED" == true ]]; then
    DEINT_LABEL="_$([ "$BWDIF_MODE" -eq 0 ] && echo "30fps" || echo "60fps")"
else
    DEINT_LABEL=""
fi

if [[ "$TEST_MODE" == true ]]; then
    OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}${PROFILE_LABEL}${UPSCALE_LABEL}${DEINT_LABEL}_crf${CRF_VALUE}_mask${MASK_PIXELS}_TEST.${CONTAINER}"
    LIMIT_CMD="-t 30"
    TEST_LABEL=" (TEST MODE: 30s)"
else
    OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}${PROFILE_LABEL}${UPSCALE_LABEL}${DEINT_LABEL}_crf${CRF_VALUE}_mask${MASK_PIXELS}_${TIMESTAMP}.${CONTAINER}"
    LIMIT_CMD=""
    TEST_LABEL=""
fi
if [[ -z "$OUTPUT_DIR_OVERRIDE" && "$SETTINGS_IN_NAME" != true ]]; then
    OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}.${CONTAINER}"
    [[ "$TEST_MODE" != true ]] || OUTPUT_FILE="${OUTPUT_DIR}/${FILE_STEM}_TEST.${CONTAINER}"
fi
if [[ -n "$VERIFY_EXISTING" ]]; then
    OUTPUT_FILE="$(realpath -- "$VERIFY_EXISTING")"
    if [[ "$OUTPUT_FILE" -ef "$SOURCE_INPUT" ]]; then
        echo "[ERROR] Existing output must differ from the source capture: $SOURCE_INPUT" >&2
        exit 1
    fi
fi

# --- 17. Build Filter Chain ---
# Order: deinterlace -> format=yuv420p -> profile filters -> mask -> scale -> sharpen
#
# bwdif must precede format=yuv420p — it operates on the interlaced field
# structure and must see the original pixel format.
# format=yuv420p normalises before the denoise chain.
# drawbox runs at source resolution (before scale).
# This means the mask value always refers to source pixels: 8px on a 480-line
# source stays 8px of black on 480 lines before being upscaled to 16px of black
# on 960 lines, correctly covering the full noise band at output resolution.
# scale and sharpen (POSTFILTER_VF) are appended last.
#
# For progressive sources bwdif is omitted; the chain starts with format=yuv420p.

if [[ "$IS_INTERLACED" == true ]]; then
    FILTER_CHAIN="setpts=PTS-STARTPTS,bwdif=mode=${BWDIF_MODE}:parity=${PARITY}:deint=0,format=yuv420p"
else
    FILTER_CHAIN="setpts=PTS-STARTPTS,format=yuv420p"
fi

if [[ -n "$PREFILTER_VF" ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},${PREFILTER_VF}"
fi

if [[ "$MASK_PIXELS" -gt 0 ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},drawbox=y=ih-${MASK_PIXELS}:h=${MASK_PIXELS}:color=black:t=fill"
fi

if [[ -n "$POSTFILTER_VF" ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},${POSTFILTER_VF}"
fi

# Convert reviewed OGM chapter marks into the comma-separated seconds list
# accepted by ffmpeg's -force_key_frames. The marks are player time (they were
# reviewed against mpv's time-pos, which counts from the container start); the
# output counts from the first presented frame, so each mark moves earlier by
# OUTPUT_ORIGIN_SHIFT -- zero for raw DV, the audio lead-in for a DVD
# recorder's MPEG-PS. A mark at or before the first frame needs no option:
# every H.264 stream already starts with a keyframe. The rebased marks are
# also kept as an OGM list, written with the run's artifacts once the output
# is verified, for whatever embeds chapters in the output: those times match
# its timeline, the reviewed file's do not.
CHAPTER_KEYFRAME_TIMES=""
CHAPTER_KEYFRAME_COUNT=0
CHAPTER_REBASED_OGM=""
CHAPTER_REBASED_FILE=""
FORCE_KEYFRAME_ARGS=()
if [[ -n "$CHAPTER_KEYFRAME_FILE" ]]; then
    [[ -f "$CHAPTER_KEYFRAME_FILE" ]] || {
        echo "[ERROR] Chapter keyframe file not found: $CHAPTER_KEYFRAME_FILE" >&2
        exit 1
    }
    if ! grep -qE '^CHAPTER[0-9]+=' "$CHAPTER_KEYFRAME_FILE"; then
        echo "[ERROR] No OGM chapter timestamps found in: $CHAPTER_KEYFRAME_FILE" >&2
        exit 1
    fi
    # One pass validates and rebases; its first line is the keyframe list at
    # full precision, the rest the OGM list at the format's millisecond
    # precision. Both come from the same shifted values.
    CHAPTER_REBASED_OGM=$(awk -F= -v duration="$DURATION_SEC" -v shift="$OUTPUT_ORIGIN_SHIFT" \
        -v test_mode="$([[ "$TEST_MODE" == true ]] && echo 1 || echo 0)" '
        /^CHAPTER[0-9]+=/ {
            n=split($2,a,":")
            if (n != 3 || a[1] !~ /^[0-9]+$/ || a[2] !~ /^[0-9]+$/ ||
                a[3] !~ /^[0-9]+([.][0-9]+)?$/) {
                printf "[ERROR] Malformed OGM chapter timestamp: %s\n", $0 > "/dev/stderr"
                bad=1; next
            }
            t=a[1]*3600+a[2]*60+a[3]-shift
            if (t >= duration) {
                printf "[ERROR] Chapter time %s is %.6fs past the last frame (output duration %.6fs).\n", $2, t-duration, duration > "/dev/stderr"
                bad=1; next
            }
            if (t < 0) t=0
            if (t > 0 && (!test_mode || t <= 30)) {
                if (!seen[sprintf("%.6f",t)]++) value[++count]=sprintf("%.6f",t)
            }
            # The first frame can carry one chapter. A later mark inside the
            # lead-in would duplicate it, so it is dropped and the rest
            # renumbered; an embedder requires strictly increasing times.
            match($1, /[0-9]+/); number=substr($1, RSTART, RLENGTH)
            if (t == 0 && kept > 0) { dropped[number]=1; next }
            renumbered[number]=++kept
            ms=int(t*1000+0.5)
            lines[++n_lines]=sprintf("CHAPTER%02d=%02d:%02d:%02d.%03d", kept, int(ms/3600000), int(ms/60000)%60, int(ms/1000)%60, ms%1000)
            next
        }
        /^CHAPTER[0-9]+NAME=/ {
            match($1, /[0-9]+/); number=substr($1, RSTART, RLENGTH)
            if (number in dropped) next
            if (number in renumbered) lines[++n_lines]=sprintf("CHAPTER%02dNAME=%s", renumbered[number], substr($0, index($0, "=")+1))
            else lines[++n_lines]=$0
            next
        }
        END {
            if (bad) exit 1
            for (i=1;i<=count;i++) printf "%s%s", (i==1?"":","), value[i]
            printf "\n"
            for (i=1;i<=n_lines;i++) print lines[i]
        }' "$CHAPTER_KEYFRAME_FILE") || exit 1
    CHAPTER_KEYFRAME_TIMES="${CHAPTER_REBASED_OGM%%$'\n'*}"
    CHAPTER_REBASED_OGM="${CHAPTER_REBASED_OGM#*$'\n'}"
    if [[ -n "$CHAPTER_KEYFRAME_TIMES" ]]; then
        CHAPTER_KEYFRAME_COUNT=$(( $(tr -cd ',' <<< "$CHAPTER_KEYFRAME_TIMES" | wc -c) + 1 ))
        # ffmpeg forces the first picture whose time is at or after each time
        # given, compared exactly. Each mark is given half an output picture
        # early, so the picture forced is the one nearest the mark: the one
        # the verification after the encode looks for. A mark given as is
        # would force the next picture whenever it fell just after one, as a
        # picture's own time printed to microseconds does.
        FORCE_KEYFRAME_TIMES=$(awk -v marks="$CHAPTER_KEYFRAME_TIMES" -v rate="$OUTPUT_FPS_RATIONAL" 'BEGIN {
            n = split(rate, r, "/"); fps = (n == 2 ? r[1] / r[2] : r[1])
            count = split(marks, mark, ",")
            for (i = 1; i <= count; i++) {
                t = mark[i] - 0.5 / fps; if (t < 0) t = 0
                printf "%s%.6f", (i == 1 ? "" : ","), t
            }
        }')
        FORCE_KEYFRAME_ARGS=( -force_key_frames "$FORCE_KEYFRAME_TIMES" )
    fi
fi

# --- 18. Pre-Flight Summary ---
# The one screen the prompt is answered from: what the source is, what will be
# made from it, and how. The steps above are the detection trail (which tier
# decided the scan type, where the duration came from); nothing is decided
# here, only stated -- including the output pixel format, which otherwise
# appears only as format=yuv420p inside the filter chain.
chroma_of() {
    case "$1" in
        yuv411p*)                 echo "4:1:1" ;;
        yuv420p*|yuvj420p*|nv12*) echo "4:2:0" ;;
        yuv422p*|yuvj422p*|nv16*) echo "4:2:2" ;;
        yuv444p*|yuvj444p*)       echo "4:4:4" ;;
        gray*)                    echo "no chroma" ;;
        *)                        echo "chroma ?" ;;
    esac
}
OUT_W=$(( SRC_WIDTH * SCALE_FACTOR ))
OUT_H=$(( SRC_HEIGHT * SCALE_FACTOR ))
SRC_SCAN="${FIELD_ORDER%% (*}"
SCAN_NOTE="${FIELD_ORDER#"$SRC_SCAN"}"; SCAN_NOTE="${SCAN_NOTE# (}"; SCAN_NOTE="${SCAN_NOTE%)}"
if [[ -z "$AUDIO_FORMAT" ]]; then
    AUDIO_OUT="none (the source has no audio)"
elif [[ "$AUDIO_MODE" == aac ]]; then
    AUDIO_OUT="AAC 192 kb/s (converted from ${AUDIO_FORMAT})"
elif [[ -n "$AUDIO_FILTER" ]]; then
    AUDIO_OUT="${AUDIO_FORMAT} re-encoded as ${AUDIO_FORMAT} (lossless) from the video origin"
else
    AUDIO_OUT="${AUDIO_FORMAT} copied bit-for-bit"
fi
if [[ "$CONTAINER" == mp4 ]]; then CONTAINER_OUT="MP4, +faststart"; else CONTAINER_OUT="MKV"; fi
if [[ -n "$DAR_CMD" ]]; then OUT_ASPECT="DAR $DAR ($DAR_SOURCE)"; else OUT_ASPECT="$DAR_SOURCE"; fi
if [[ "$IS_INTERLACED" == true ]]; then
    OUT_SCAN="progressive (deinterlaced)"
    if [[ "$BWDIF_MODE" -eq 1 ]]; then
        DEINT_OUT="bwdif mode=1, field-rate: ${SOURCE_FPS_FLOAT} -> ${OUTPUT_FPS_FLOAT} fps, parity ${SRC_SCAN#Interlaced }  [${SCAN_NOTE}]"
    else
        DEINT_OUT="bwdif mode=0, frame-rate: ${OUTPUT_FPS_FLOAT} fps, parity ${SRC_SCAN#Interlaced }  [${SCAN_NOTE}]"
    fi
else
    OUT_SCAN="progressive"
    DEINT_OUT="not needed (source is progressive${SCAN_NOTE:+: $SCAN_NOTE})"
fi

echo ""
echo "========================================="
echo "       PRE-FLIGHT SUMMARY${TEST_LABEL}"
echo "========================================="
echo "Source File:   $SOURCE_INPUT"
echo "  Video:       $SOURCE_CODEC ${SRC_WIDTH}x${SRC_HEIGHT} ${PIX_FMT:-unknown} ($(chroma_of "${PIX_FMT:-}") chroma), ${SOURCE_FPS_FLOAT} fps, ${SRC_SCAN}, SAR ${SRC_SAR:-not set}"
echo "  Audio:       ${AUDIO_FORMAT:-none}"
echo "  Duration:    ${DURATION_SEC} s"
echo "Output File:   $OUTPUT_FILE"
[[ -z "$VERIFY_EXISTING" ]] || echo "  Operation:   resume verification (no encode)"
echo "  Video:       H.264 ${OUT_W}x${OUT_H} yuv420p (4:2:0 chroma), ${OUTPUT_FPS_FLOAT} fps ${OUT_SCAN}, ${OUT_ASPECT}"
echo "  Encoder:     libx264 CRF $CRF_VALUE, preset $PRESET_LABEL, threads $THREADS_LABEL"
echo "  Audio:       $AUDIO_OUT"
echo "  Container:   $CONTAINER_OUT"
echo "-----------------------------------------"
echo "Deinterlace:   $DEINT_OUT"
echo "Profile:       $PROFILE ($FPS_LABEL)  —  ${PROFILE_DESCRIPTIONS[$PROFILE]}"
echo "Bottom mask:   ${MASK_PIXELS} px  ($MASK_SOURCE)"
echo "Upscale:       $([ "$SCALE_FACTOR" -gt 1 ] && echo "${SCALE_FACTOR}x lanczos -> ${OUT_W}x${OUT_H}" || echo "none")"
echo "Sharpen:       $SHARPEN_LABEL"
[[ -z "$AUDIO_ORIGIN_OUT" ]] || echo "A/V origin:    $AUDIO_ORIGIN_OUT"
if [[ -n "$CHAPTER_KEYFRAME_FILE" ]]; then
    echo "Chapter keys:  ${CHAPTER_KEYFRAME_COUNT} forced from $CHAPTER_KEYFRAME_FILE"
    if awk -v shift="$OUTPUT_ORIGIN_SHIFT" 'BEGIN { exit !(shift > 0.0005) }'; then
        echo "Chapter marks: moved ${OUTPUT_ORIGIN_SHIFT}s earlier: player time counts from the container start (${FORMAT_START}s), the output from the first presented frame (${VIDEO_ORIGIN}s)"
    fi
fi
if [[ -n "$FFLAGS" ]]; then
    echo "PTS repair:    enabled (+genpts — broken/missing stream timestamps)"
fi
echo "Filter chain:  $FILTER_CHAIN"
[[ -z "$AUDIO_FILTER" ]] || echo "Audio filter:  $AUDIO_FILTER"
echo "========================================="
[[ -z "$CRF_WARNING" ]] || { echo ""; echo "$CRF_WARNING"; }
if [[ "$IS_INTERLACED" == true ]]; then
    echo ""
    echo "  ⚠️  WARNING: Deinterlacing is CPU-intensive. This will take a while."
fi
echo ""
ACTION_WORD=encode
[[ -z "$VERIFY_EXISTING" ]] || ACTION_WORD=verify
if [[ "$ASSUME_YES" == true ]]; then
    echo "Ready to ${ACTION_WORD}? yes (--yes)"
else
    if [[ ! -t 0 ]]; then
        echo "[ERROR] Cannot request ${ACTION_WORD} confirmation because standard input is not a terminal." >&2
        echo "        Re-run interactively or pass --yes to accept the preflight summary." >&2
        discard_unstarted_run
        exit 2
    fi
    read -p "Ready to ${ACTION_WORD}? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        discard_unstarted_run
        exit 3
    fi
fi

# --- 19. Encode ---
echo ""
if [[ -n "$VERIFY_EXISTING" ]]; then
    echo "--- Step 5: Resumed verification ---"
else
    echo "--- Step 5: Encoding ---"
fi
echo "Output: $OUTPUT_FILE"
echo ""

# Never leave a partial or unverified file looking like a validated output.
# A signal before ffmpeg finishes removes the genuinely truncated file. Once
# ffmpeg succeeds, a later validation failure preserves the completed encode
# with an .unverified suffix so it can be inspected. Cleanup is disarmed only
# after every post-encode validation succeeds.
OUTPUT_VERIFIED=false
OUTPUT_STARTED=false
ENCODE_COMPLETED=false
RECHECK_NORMAL_OUTPUT=false
# Batch recovery adopts normal candidates for cleanup; manual rechecks and
# retained candidates stay put.
if [[ -n "$VERIFY_EXISTING" && -n ${VPT_ENCODE_RECOVERY_STATE:-} ]] \
    && [[ ! ${OUTPUT_FILE##*/} =~ \.unverified(\.[0-9]{8}_[0-9]{6}(\.[0-9]+)?)?$ ]]; then
    RECHECK_NORMAL_OUTPUT=true
fi
cleanup_unverified_output() {
    local status=$1
    trap - EXIT INT TERM
    # Ctrl-C also stops any tee this output runs through, and ffmpeg finishes a
    # playable file on the same signal. A message to that dead pipe must not
    # end this function with the truncated file still in place.
    trap '' PIPE
    set +e
    if [[ ( "$OUTPUT_STARTED" == true || "$RECHECK_NORMAL_OUTPUT" == true ) \
        && "$OUTPUT_VERIFIED" != true && -e "$OUTPUT_FILE" ]]; then
        echo ""
        if [[ "$ENCODE_COMPLETED" == true || "$RECHECK_NORMAL_OUTPUT" == true ]]; then
            local unverified_file=${RECOVERY_KEPT_PATH:-}
            [[ -n "$unverified_file" && ! -e "$unverified_file" && ! -L "$unverified_file" ]] \
                || unverified_file=$(run_unverified_path "$OUTPUT_FILE")
            if [[ -n ${VPT_ENCODE_RECOVERY_STATE:-} ]] && ! run_save_encode_state \
                "$VPT_ENCODE_RECOVERY_STATE" unverified "$unverified_file" \
                "${VPT_ENCODE_RECOVERY_OUTPUT:-$OUTPUT_FILE}" "$OUTPUT_FILE"; then
                echo "[ERROR] Could not save recovery state; retaining the unchecked output anyway." >&2
            fi
            if mv -- "$OUTPUT_FILE" "$unverified_file"; then
                echo "[PRESERVED] Validation did not complete; output renamed to: $unverified_file" >&2
            else
                echo "[ERROR] Could not retain output under its unverified name: $OUTPUT_FILE" >&2
            fi
        else
            echo "[CLEANUP] Removing incomplete output: $OUTPUT_FILE" >&2
            rm -f -- "$OUTPUT_FILE"
        fi
    fi
    exit "$status"
}
trap 'cleanup_unverified_output $?' EXIT
trap 'cleanup_unverified_output 130' INT
trap 'cleanup_unverified_output 143' TERM

# ffmpeg argument order notes:
#   $FFLAGS (+genpts) is placed BEFORE -i as an input option: it regenerates
#     PTS on decode for sources with broken timestamps.
#   $LIMIT_CMD (-t 30) is placed AFTER -i as an output option. An input -t
#     counts each stream from its own first timestamp, so audio that leads
#     the picture would end that much early once -af trims the lead-in, and
#     audio padded up to a late start would run past the picture. On the
#     output both streams count from the first picture, and ffmpeg stops
#     reading the source once both have their 30 s.
#   -threads 0 lets libx264 auto-detect the optimal thread count for the host.
#   -preset $PRESET_CMD: controls encode speed vs file size. No effect on quality at fixed CRF.
#   -movflags +faststart is MP4-specific but harmless on MKV (ignored silently).
#   -map 0:v:0 -map '0:a:0?' encodes the streams this run probed. Without it
#     ffmpeg picks the "best" of each -- the default-flagged or highest-channel
#     audio -- so a source with a second audio track would be described by a:0's
#     format and start time (AUDIO_FORMAT, SOURCE_AUDIO_START) while a
#     different track was encoded, and every check below would still pass. The
#     '?' keeps a source with no audio working.
#   -af $AUDIO_FILTER (section 13b) aligns the audio to the first presented
#     video frame, the same origin -vf's setpts=PTS-STARTPTS gives the video.
#     For raw DV it instead times each frame's sound from that frame
#     (lib/dv_sound_timing.py): FFmpeg's own timestamps for it count samples,
#     and leave sound up to one DV frame from its picture.
DV_SOUND_TIMED=false
DV_SOUND_INDEX="$RUN_DIR/work/dv_sound_counts.npz"
DV_SOUND_ARGS=(--index "$DV_SOUND_INDEX")
[[ "$TEST_MODE" != true ]] || DV_SOUND_ARGS+=(--frames 1000)
if [[ "$SOURCE_CODEC" == dv* && -n "$AUDIO_FORMAT" && -z "$AUDIO_FILTER" ]]; then
    mkdir -p -- "$RUN_DIR/work"
    echo "DV sound:      reading the sample count of every DV frame..."
    DV_SOUND_STATUS=0
    DV_SOUND_PLAN=$(python3 "$RUN_LIB_DIR/dv_sound_timing.py" plan "${DV_SOUND_ARGS[@]}" -- "$SOURCE_INPUT" \
        2>"$RUN_DIR/work/dv_sound_plan.log") || DV_SOUND_STATUS=$?
    DV_SOUND_NOTE=$(<"$RUN_DIR/work/dv_sound_plan.log")
    rm -f -- "$RUN_DIR/work/dv_sound_plan.log"
    case $DV_SOUND_STATUS in
        0)
            DV_SOUND_TIMED=true
            AUDIO_FILTER_ARGS=(-af "$DV_SOUND_PLAN")
            [[ "$AUDIO_MODE" != pcm ]] || AUDIO_CMD="-c:a $AUDIO_FORMAT"
            echo "DV sound:      every sample kept, timed from the DV frame that holds it"
            ;;
        3) echo "DV sound:      FFmpeg's timestamps kept, and not checked picture by picture: $DV_SOUND_NOTE" ;;
        *)
            printf '%s\n' "$DV_SOUND_NOTE" >&2
            exit 1
            ;;
    esac
    rmdir -- "$RUN_DIR/work" 2>/dev/null || true
fi

if [[ -z "$VERIFY_EXISTING" ]]; then
    if [[ -z $OUTPUT_DIR_OVERRIDE && -e $OUTPUT_FILE ]]; then
        echo "[ERROR] Output already exists in this run: $OUTPUT_FILE" >&2
        exit 1
    fi
    OUTPUT_STARTED=true
    ffmpeg -y $FFLAGS -i "$SOURCE_INPUT" $LIMIT_CMD \
        -map 0:v:0 -map '0:a:0?' \
        -vf "$FILTER_CHAIN" \
        $DAR_CMD \
        -c:v libx264 -threads "$THREADS_CMD" -crf "$CRF_VALUE" -preset "$PRESET_CMD" \
        -pix_fmt yuv420p \
        "${FORCE_KEYFRAME_ARGS[@]}" \
        -movflags +faststart \
        $AUDIO_CMD \
        "${AUDIO_FILTER_ARGS[@]}" \
        "$OUTPUT_FILE"
    ENCODE_COMPLETED=true
else
    echo "Resuming verification without re-encoding: $OUTPUT_FILE"
fi

# Persist the completed encode before any lengthy verification. Cleanup can
# update this record even when a foreground-job signal has stopped tee.
if [[ -n ${VPT_ENCODE_RECOVERY_STATE:-} ]]; then
    RECOVERY_KEPT_PATH=""
    if [[ "$OUTPUT_STARTED" == true || "$RECHECK_NORMAL_OUTPUT" == true ]]; then
        RECOVERY_KEPT_PATH=$(run_unverified_path "$OUTPUT_FILE")
    fi
    run_save_encode_state "$VPT_ENCODE_RECOVERY_STATE" unverified "$OUTPUT_FILE" \
        "${VPT_ENCODE_RECOVERY_OUTPUT:-$OUTPUT_FILE}" "$RECOVERY_KEPT_PATH" || exit 1
fi

OUTPUT_VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$OUTPUT_FILE")
[[ "$OUTPUT_VIDEO_FRAMES" =~ ^[0-9]+$ ]] || { echo "[ERROR] Could not count output video frames." >&2; exit 1; }
if [[ "$TEST_MODE" == false ]]; then
    if [[ "$SOURCE_CODEC" == dv* && "$SOURCE_INPUT" == *.dv ]]; then
        SOURCE_BYTES=$(stat -L -c %s "$SOURCE_INPUT")
        (( SOURCE_BYTES % 120000 == 0 )) || { echo "[ERROR] Raw NTSC DV size is not frame-aligned." >&2; exit 1; }
        SOURCE_VIDEO_FRAMES=$(( SOURCE_BYTES / 120000 ))
    else
        # Compressed containers can contain packets that do not produce a
        # decoded picture (for example, damaged/recovery MPEG-2 packets). bwdif
        # receives decoded frames, not packets, so packet_count*2 can falsely
        # reject a complete field-rate encode. Count decoded source frames for
        # every non-raw-DV input; the output is still checked by packet count
        # because each encoded H.264 packet represents exactly one frame.
        SOURCE_VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_frames \
            -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$SOURCE_INPUT")
    fi
    [[ "$SOURCE_VIDEO_FRAMES" =~ ^[0-9]+$ ]] || { echo "[ERROR] Could not count source video frames." >&2; exit 1; }
    FRAME_MULTIPLIER=1
    [[ "$IS_INTERLACED" == true && "$BWDIF_MODE" -eq 1 ]] && FRAME_MULTIPLIER=2
    EXPECTED_VIDEO_FRAMES=$(( SOURCE_VIDEO_FRAMES * FRAME_MULTIPLIER ))
    [[ "$OUTPUT_VIDEO_FRAMES" -eq "$EXPECTED_VIDEO_FRAMES" ]] || {
        echo "[ERROR] Frame-count verification failed: expected $EXPECTED_VIDEO_FRAMES, found $OUTPUT_VIDEO_FRAMES." >&2
        exit 1
    }
    echo "Frame count:   verified ($OUTPUT_VIDEO_FRAMES)"
fi

# --- 20. Post-Encode Integrity Validation ---
# These checks are intentionally performed before reporting success. Metadata
# and packet-duration checks are inexpensive compared with the encode. The full
# decode adds a sequential read and decode pass, but catches damaged packets or
# truncated streams that an indexed packet count alone cannot detect. This is
# appropriate for outputs that may replace much larger source captures.
[[ -s "$OUTPUT_FILE" ]] || {
    echo "[ERROR] Output file is missing or empty: $OUTPUT_FILE" >&2
    exit 1
}

OUTPUT_VIDEO_STREAMS=$(ffprobe -v error -select_streams v \
    -show_entries stream=index -of default=nw=1:nk=1 "$OUTPUT_FILE" | awk 'NF { count++ } END { print count+0 }')
OUTPUT_AUDIO_STREAMS=$(ffprobe -v error -select_streams a \
    -show_entries stream=index -of default=nw=1:nk=1 "$OUTPUT_FILE" | awk 'NF { count++ } END { print count+0 }')
[[ "$OUTPUT_VIDEO_STREAMS" -eq 1 ]] || {
    echo "[ERROR] Stream verification failed: expected 1 video stream, found $OUTPUT_VIDEO_STREAMS." >&2
    exit 1
}
if [[ -n "$AUDIO_FORMAT" ]]; then
    [[ "$OUTPUT_AUDIO_STREAMS" -ge 1 ]] || {
        echo "[ERROR] Stream verification failed: source has audio but output does not." >&2
        exit 1
    }
else
    [[ "$OUTPUT_AUDIO_STREAMS" -eq 0 ]] || {
        echo "[ERROR] Stream verification failed: source has no audio but output has $OUTPUT_AUDIO_STREAMS audio stream(s)." >&2
        exit 1
    }
fi

readarray -t OUTPUT_VIDEO_META < <(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,width,height,pix_fmt \
    -of default=nw=1:nk=1 "$OUTPUT_FILE")
[[ "${OUTPUT_VIDEO_META[0]:-}" == "h264" ]] || {
    echo "[ERROR] Codec verification failed: expected h264, found ${OUTPUT_VIDEO_META[0]:-unknown}." >&2
    exit 1
}
[[ "${OUTPUT_VIDEO_META[1]:-}" -eq $(( SRC_WIDTH * SCALE_FACTOR )) && \
   "${OUTPUT_VIDEO_META[2]:-}" -eq $(( SRC_HEIGHT * SCALE_FACTOR )) ]] || {
    echo "[ERROR] Dimension verification failed: expected $(( SRC_WIDTH * SCALE_FACTOR ))x$(( SRC_HEIGHT * SCALE_FACTOR ))." >&2
    exit 1
}
[[ "${OUTPUT_VIDEO_META[3]:-}" == "yuv420p" ]] || {
    echo "[ERROR] Pixel-format verification failed: expected yuv420p, found ${OUTPUT_VIDEO_META[3]:-unknown}." >&2
    exit 1
}

OUTPUT_DURATION=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration \
    -of default=nw=1:nk=1 "$OUTPUT_FILE")
if [[ ! "$OUTPUT_DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    # Matroska commonly omits stream duration. Use the last video packet end
    # rather than the container duration, which may instead reflect a longer
    # audio stream and falsely reject a frame-complete video encode.
    OUTPUT_DURATION=$(ffprobe -v error -select_streams v:0 -show_packets \
        -show_entries packet=pts_time,duration_time -of csv=p=0 "$OUTPUT_FILE" | \
        awk -F, '$1 ~ /^[0-9.-]+$/ { d=($2 ~ /^[0-9.]+$/ ? $2 : 0); end=$1+d } END { if (end!="") printf "%.6f", end }')
fi
[[ "$OUTPUT_DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo "[ERROR] Could not determine output video duration." >&2
    exit 1
}
DURATION_TOLERANCE=$(awk -v fps="$OUTPUT_FPS_FLOAT" 'BEGIN { t=2/fps; if (t<0.10) t=0.10; printf "%.6f", t }')
EXPECTED_DURATION="$DURATION_SEC"
if [[ "$TEST_MODE" == true ]]; then
    EXPECTED_DURATION=$(awk -v duration="$DURATION_SEC" 'BEGIN { print (duration < 30 ? duration : 30) }')
fi
awk -v source="$EXPECTED_DURATION" -v output="$OUTPUT_DURATION" -v tolerance="$DURATION_TOLERANCE" \
    'BEGIN { difference=source-output; if (difference<0) difference=-difference; exit !(difference<=tolerance) }' || {
    echo "[ERROR] Duration verification failed: expected=${EXPECTED_DURATION}s output=${OUTPUT_DURATION}s tolerance=${DURATION_TOLERANCE}s." >&2
    exit 1
}

AV_SYNC_REPORT=""
if [[ "$OUTPUT_AUDIO_STREAMS" -gt 0 ]]; then
    # Audio against picture, each held to one output picture: the programme
    # audio starts with the first picture, the container discards the delay
    # the audio carries, and the audio ends where the source's does, measured
    # from the video origin (lib/av_sync_check.py). A -t 30 test clip cuts
    # each stream at its own packet boundary, so its audio end is compared
    # with its own picture end instead.
    AV_SYNC_ARGS=(--video-origin "$VIDEO_ORIGIN" --audio encoded)
    [[ "$AUDIO_CMD" != "-c:a copy" ]] || AV_SYNC_ARGS=(--video-origin "$VIDEO_ORIGIN" --audio copied)
    [[ -z "$FFLAGS" ]] || AV_SYNC_ARGS+=(--genpts)
    [[ "$TEST_MODE" != true ]] || AV_SYNC_ARGS+=(--clip)
    AV_SYNC_REPORT=$(python3 "$RUN_LIB_DIR/av_sync_check.py" "${AV_SYNC_ARGS[@]}" -- "$OUTPUT_FILE" "$SOURCE_INPUT") || {
        [[ -z "$AV_SYNC_REPORT" ]] || printf '%s\n' "$AV_SYNC_REPORT" >&2
        exit 1
    }
    # Those checks place the two ends. For raw DV, whose frames say which sound
    # belongs to which picture, every picture between them is placed as well.
    if [[ "$DV_SOUND_TIMED" == true ]]; then
        DV_SOUND_CHECK=(--pictures-per-frame 1)
        [[ "$IS_INTERLACED" != true || "$BWDIF_MODE" -ne 1 ]] || DV_SOUND_CHECK=(--pictures-per-frame 2)
        [[ "$TEST_MODE" != true ]] || DV_SOUND_CHECK+=(--clip)
        DV_SOUND_REPORT=$(python3 "$RUN_LIB_DIR/dv_sound_timing.py" check "${DV_SOUND_CHECK[@]}" \
            "${DV_SOUND_ARGS[@]}" -- "$OUTPUT_FILE" "$SOURCE_INPUT") || exit 1
        AV_SYNC_REPORT+=$'\n'"$DV_SOUND_REPORT"
        rm -f -- "$DV_SOUND_INDEX"
    fi
fi

echo "Streams:       verified (${OUTPUT_VIDEO_STREAMS} video, ${OUTPUT_AUDIO_STREAMS} audio)"
echo "Duration:      verified (expected ${EXPECTED_DURATION}s, output ${OUTPUT_DURATION}s)"
[[ -z "$AV_SYNC_REPORT" ]] || printf '%s\n' "$AV_SYNC_REPORT"
if [[ -n "$CHAPTER_KEYFRAME_TIMES" ]]; then
    OUTPUT_KEYFRAME_TIMES=$(ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 "$OUTPUT_FILE" \
        | awk -F, '$2 ~ /K/ && $1 ~ /^[0-9]+([.][0-9]+)?$/ {print $1}')
    KEYFRAME_TOLERANCE=$(awk -v fps="$OUTPUT_FPS_FLOAT" 'BEGIN {printf "%.6f", 0.5/fps+0.002}')
    MISSING_FORCED_KEYS=""
    while IFS= read -r requested_key; do
        [[ -n "$requested_key" ]] || continue
        if ! awk -v wanted="$requested_key" -v tolerance="$KEYFRAME_TOLERANCE" '
            {d=$1-wanted; if(d<0)d=-d; if(d<=tolerance) found=1}
            END {exit !found}' <<< "$OUTPUT_KEYFRAME_TIMES"; then
            MISSING_FORCED_KEYS+=" ${requested_key}s"
        fi
    done < <(tr ',' '\n' <<< "$CHAPTER_KEYFRAME_TIMES")
    [[ -z "$MISSING_FORCED_KEYS" ]] || {
        echo "[ERROR] Forced chapter keyframe verification failed at:${MISSING_FORCED_KEYS}" >&2
        exit 1
    }
    echo "Chapter keys:  verified (${CHAPTER_KEYFRAME_COUNT} mark(s), ±${KEYFRAME_TOLERANCE}s)"
fi
echo "Full decode:   verifying all output packets..."
# The decode has to report HOW MANY pictures emerged, not just that it hit no
# error. An MP4 edit list can place a sample outside the presented window: the
# sample stays in the file, ffprobe -count_packets still counts it, and the
# decode raises nothing -- so a file short of pictures passes both this check
# and the packet count above. -progress records the frame total from this same
# decode, so the count costs nothing beyond a temporary file.
#
# -vsync 0 states that the count is of pictures decoded, not of pictures a
# muxer chose to emit: frame-rate synchronisation is free to duplicate or drop
# to reach an output rate, and a count taken through it would not be the
# quantity being checked. (-fps_mode passthrough is the newer spelling and is
# rejected by ffmpeg 4.4, which this repository targets.)
mkdir -p -- "$RUN_DIR/work"
DECODE_PROGRESS=$(mktemp "$RUN_DIR/work/enhance_decode.XXXXXX")
ffmpeg -v error -xerror -progress "$DECODE_PROGRESS" -i "$OUTPUT_FILE" \
    -map 0:v:0 -map '0:a:0?' -vsync 0 -f null - || {
    rm -f "$DECODE_PROGRESS"
    echo "[ERROR] Full output decode verification failed: $OUTPUT_FILE" >&2
    exit 1
}
DECODED_PICTURES=$(awk -F= '/^frame=/ {n=$2} END {print n+0}' "$DECODE_PROGRESS")
rm -f "$DECODE_PROGRESS"
# A missing, empty or malformed progress report must fail the check rather than
# pass it: awk yields 0 for all three, and 0 decoded pictures is never valid for
# an output this script has just encoded and frame-counted.
if [[ ! "$DECODED_PICTURES" =~ ^[0-9]+$ ]] || (( DECODED_PICTURES == 0 )); then
    echo "[ERROR] Could not count decoded output pictures: $OUTPUT_FILE" >&2
    exit 1
fi
if (( DECODED_PICTURES != OUTPUT_VIDEO_FRAMES )); then
    echo "[ERROR] Output stores $OUTPUT_VIDEO_FRAMES pictures but only $DECODED_PICTURES decode:" >&2
    echo "        $(( OUTPUT_VIDEO_FRAMES - DECODED_PICTURES )) hidden by presentation metadata." >&2
    exit 1
fi
echo "Full decode:   verified ($DECODED_PICTURES pictures decoded, matches stored)"

OUTPUT_VERIFIED=true
rmdir -- "$RUN_DIR/work" 2>/dev/null || true
trap - EXIT INT TERM

echo ""
run_manifest_append "$RUN_DIR" videos "$(python3 -c '
import json, os, sys
run_dir, path = sys.argv[1], sys.argv[2]
rel = os.path.relpath(path, run_dir)
print(json.dumps({"path": rel if not rel.startswith("..") else path}))' \
    "$RUN_DIR" "$OUTPUT_FILE")" || echo "[WARN] could not record run video"
if [[ -n "$CHAPTER_REBASED_OGM" ]]; then
    CHAPTER_REBASED_FILE=${VPT_ENCODE_RECOVERY_OUTPUT:-$OUTPUT_FILE}
    CHAPTER_REBASED_FILE=${CHAPTER_REBASED_FILE##*/}
    if [[ -z ${VPT_ENCODE_RECOVERY_OUTPUT:-} ]] \
        && [[ "$CHAPTER_REBASED_FILE" =~ ^(.*)\.unverified(\.[0-9]{8}_[0-9]{6}(\.[0-9]+)?)?$ ]]; then
        CHAPTER_REBASED_FILE=${BASH_REMATCH[1]}
    fi
    CHAPTER_REBASED_FILE="$(run_artifacts_dir "$RUN_DIR")/${CHAPTER_REBASED_FILE%.*}.chapters.txt"
    mkdir -p -- "$(run_artifacts_dir "$RUN_DIR")"
    printf '%s\n' "$CHAPTER_REBASED_OGM" > "$CHAPTER_REBASED_FILE"
    run_record_artifact "$RUN_DIR" "$CHAPTER_REBASED_FILE" || echo "[WARN] could not record the chapter artifact"
fi
if $OWNS_RUN; then run_manifest_finish "$RUN_DIR" || exit 1; fi
if [[ -n ${VPT_ENCODE_RECOVERY_STATE:-} ]]; then
    RECOVERY_GENPTS=false
    [[ "$FFLAGS" != *+genpts* ]] || RECOVERY_GENPTS=true
    run_save_encode_state "$VPT_ENCODE_RECOVERY_STATE" verified "$OUTPUT_FILE" \
        "${VPT_ENCODE_RECOVERY_OUTPUT:-$OUTPUT_FILE}" "" "$CHAPTER_REBASED_FILE" "$VIDEO_ORIGIN" "$RECOVERY_GENPTS" || exit 1
fi
echo "✅ Done! Output: $OUTPUT_FILE"
[[ -z "$CHAPTER_REBASED_FILE" ]] || echo "   Chapters: $CHAPTER_REBASED_FILE"
echo "   Run: $RUN_DIR"

} # end main
# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
