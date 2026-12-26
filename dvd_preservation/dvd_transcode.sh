#!/bin/bash
# Version: 1.0.0
# dvd_transcode.sh — Convert a DVD-extracted video to H.264 MP4 or MKV.
# Chapters are handled separately by dvd_add_chapters.sh.
#
# Usage:
#   ./dvd_transcode.sh [OPTIONS] <input_video>
#
# Default:
#   Create a source-resolution MP4 with H.264 video (CRF 20, preset slower),
#   AAC 192k audio, and bwdif mode=1 deinterlacing to field rate (~60fps). No
#   prefiltering, masking, or scaling is applied. These are enhance_video.sh's
#   defaults too.
#
# Options:
#   --profile NAME    Prefilter: none, balanced, aggressive, halo, or dv
#                     (default: none).
#   --deinterlace     Produce progressive output (default).
#   --interlaced      Retain interlacing with profile none; copy source audio.
#                     Cannot be combined with a named filtering profile.
#   --mode0           One progressive frame per field pair (~30fps). Smaller
#                     output, less-smooth motion.
#   --mode1           One progressive frame per field (~60fps; default).
#                     Preserves field-rate motion. When both are given, the
#                     last one applies.
#   --mask N          Black out the bottom N source pixels (default: 8 with
#                     balanced, aggressive, or halo; 0 with none or dv).
#   --scale N         Lanczos scale factor; named profiles only (default: 1).
#   --sharpen         Add an extra sharpening pass; named profiles only.
#   --dar W:H         Override detected display aspect ratio (example: 16:9).
#   --crf N           H.264 quality (default: 20; lower is higher quality).
#   --preset NAME     x264 preset (default: slower).
#   --audio-stream N  Select the 0-based ffmpeg audio stream (default: 0).
#   --aac             Encode AAC 192k even with --interlaced, where the source
#                     audio is otherwise stream-copied. Output audio starts at
#                     the first presented video frame; a DVD recorder opens
#                     its audio before that, and a bitstream copy cannot be
#                     cut there, so --interlaced on such a source needs --aac.
#   -o, --output FILE Set the output path (default: a new preservation run's
#                     videos/<input_stem>.mp4 or .mkv).
#   --force           Replace existing requested outputs after encoding and
#                     validation succeed. Otherwise existing outputs are refused.
#   --mp4-only        Produce MP4 only (default).
#   --mkv-only        Produce MKV only.
#   --both            Keep both MP4 and MKV outputs.
#   --test            Process only the first 30 seconds.
#   -h, --help        Show this help.
#   -V, --version     Show the version and exit.
#
# Publication:
#   Encode and remux into temporary files beside the destination. Publish each
#   completed file atomically after checks pass. Interrupted/failed encodes
#   leave existing outputs intact. Completed files that fail validation are
#   kept as .unverified in the new run's videos/ directory, never at the requested
#   final path. --force does not bypass checks or the pre-flight confirmation.
#
# Examples:
#   # Default conversion: field-rate (~60fps) progressive MP4 with AAC
#   ./dvd_transcode.sh input.mpg
#
#   # Smaller output at ~30fps, one frame per field pair
#   ./dvd_transcode.sh --mode0 input.mpg
#
#   # Apply balanced cleanup (which masks the bottom 8 pixels) and keep both
#   # containers
#   ./dvd_transcode.sh --profile balanced --both input.mpg
#
#   # Preview the first 30 seconds using the second audio stream
#   ./dvd_transcode.sh --test --audio-stream 1 input.mpg
#
#   # Retain interlacing and copy the source audio
#   ./dvd_transcode.sh --interlaced input.mpg
#
# See DVD_PRESERVATION_WORKFLOW.md for profile details and the complete workflow.
#

{
# Keep execution inside main() so bash reads the complete script before running
# it; replacing this file cannot alter an encode already in progress.

main() {
set -euo pipefail

ORIGINAL_ARGS=("$@")

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    sed -n '2,/^set -euo/{ /^set -euo/d; s/^# \{0,1\}//; p }' "$0"
    exit 0
}

# ==============================================================================
# Defaults
# ==============================================================================
SCRIPT_VERSION="1.0.0"
SCALE_FACTOR=1      # default: source resolution; use --scale 2 for 2x Lanczos upscale
PROFILE="none"      # default: no prefilter
PROFILE_EXPLICITLY_SET=false
DEINTERLACE=true    # default: progressive bwdif output with AAC audio
BWDIF_MODE=1        # default: field rate (~60fps); --mode0 gives ~30fps
MASK_PIXELS=0       # set from the profile after parsing unless --mask is given
MASK_EXPLICITLY_SET=false
SHARPEN=false
DAR_OVERRIDE=""
CRF=20
PRESET="slower"
OUTPUT_STEM=""  # output filename stem (no extension)
OUTPUT_MODE="mp4only"  # both | mp4only | mkvonly
TEST_MODE=false
INPUT_VIDEO=""
FORCE_AAC=false  # --aac: encode AAC where --interlaced would stream-copy
FORCE_OUTPUT=false
STAGE_DIR=""
AUDIO_STREAM=0   # 0-based, matches ffmpeg's 0:a:N numbering (may differ
                 # from mediainfo's "Audio #N" labels -- see --help)

# ==============================================================================
# Source corruption detection
#
# A VOB/PS source can contain a genuinely corrupted or foreign-content-spliced
# region (broken AC3 frames, literal decode failures). ffmpeg's reaction
# during the encode is to silently patch around it and keep going rather
# than fail outright -- the result encodes, but content and chapter
# positions after the affected point can be wrong. This was caught by hand
# once already; its ffmpeg log included these exact messages at the failure
# point.
#
# These patterns deliberately do NOT include generic timestamp-bookkeeping
# messages (non-monotonic DTS, "queue input is backward in time", "out of
# order", etc.) or the generic "error submitting packet" phrase. Direct
# testing showed all of those also fire on a completely healthy, normal
# multi-segment .mpg -- e.g. any ordinary multi-VOB dvd_extract.sh output --
# purely from the structural segment boundary itself, with no actual
# corruption present. Anchoring on them produced false positives on
# perfectly normal files. The patterns below were confirmed present in the
# real corruption incident and absent from every clean file tested,
# including clean multi-segment ones processed through this exact pipeline.
#
# 'expacc ... is out-of-range' was added after a real disc's corruption
# log used that wording rather than 'exponent', for what is otherwise the
# same underlying AC3 decode error.
# ==============================================================================
CORRUPTION_PATTERNS='error decoding|error while decoding|exponent [0-9]+ is out-of-range|expacc [0-9]+ is out-of-range|invalid data found|corrupt(ed)? (frame|packet|picture)|packet corrupt|corrupt (input|decoded)'
SOURCE_CORRUPTION_DETECTED=false
SOURCE_CORRUPTION_LOG=""
FFMPEG_LOG=""
cleanup() {
    local status=$?
    if [[ -n "$FFMPEG_LOG" && -f "$FFMPEG_LOG" ]]; then
        if (( status != 0 )) && [[ -n ${RUN_DIR:-} && -d $RUN_DIR/artifacts ]]; then
            chmod 0644 -- "$FFMPEG_LOG" || true
            mv -f -- "$FFMPEG_LOG" "$RUN_DIR/artifacts/ffmpeg_failure.log" || true
            printf '  Encode log: %s/artifacts/ffmpeg_failure.log\n' "$RUN_DIR" >&2
        else
            rm -f -- "$FFMPEG_LOG" || true
        fi
    fi
    [[ -z "$STAGE_DIR" ]] || rm -rf -- "$STAGE_DIR" || true
    return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check_for_source_corruption() {
    # $1: path to a captured ffmpeg log to scan
    local logfile="$1"
    if grep -qiE "$CORRUPTION_PATTERNS" "$logfile" 2>/dev/null; then
        SOURCE_CORRUPTION_DETECTED=true
        SOURCE_CORRUPTION_LOG="$logfile"
    fi
}

print_corruption_warning() {
    # Loud, hard-to-miss banner -- printed once right after detection and
    # again in the final summary, so it cannot be scrolled past unnoticed.
    echo ""
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "  !!  WARNING: SOURCE CORRUPTION DETECTED DURING ENCODE             !!"
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "    ffmpeg reported timestamp/decode errors while encoding"
    echo "    $INPUT_VIDEO -- this usually means real data corruption or a"
    echo "    foreign-content splice in the source, not a benign quirk."
    echo "    Content and chapter positions after the affected point may be"
    echo "    WRONG even though this script completed without exiting."
    if [[ -n "$SOURCE_CORRUPTION_LOG" ]]; then
        echo "    Full ffmpeg log saved: $SOURCE_CORRUPTION_LOG"
    fi
    echo "    See dvd_remove_segment.sh if a foreign clip needs cutting out."
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
}

# ==============================================================================
# Argument parsing
# ==============================================================================
_NEXT=""
while [[ $# -gt 0 ]]; do
    if [[ -n "$_NEXT" ]]; then
        case "$_NEXT" in
            profile)  PROFILE="$1"; PROFILE_EXPLICITLY_SET=true ;;
            mask)     MASK_PIXELS="$1"; MASK_EXPLICITLY_SET=true ;;
            dar)      DAR_OVERRIDE="$1" ;;
            crf)      CRF="$1"          ;;
            preset)   PRESET="$1"       ;;
            output)   OUTPUT_STEM="$1"  ;;
            scale)    SCALE_FACTOR="$1"  ;;
            audio_stream) AUDIO_STREAM="$1" ;;
        esac
        _NEXT=""
        shift
        continue
    fi
    case "$1" in
        --mp4-only)          OUTPUT_MODE="mp4only" ;;
        --mkv-only)          OUTPUT_MODE="mkvonly" ;;
        --both)              OUTPUT_MODE="both" ;;
        --scale)             _NEXT="scale"       ;;
        --mode0)             BWDIF_MODE=0        ;;
        --mode1)             BWDIF_MODE=1        ;;
        --deinterlace)       DEINTERLACE=true    ;;
        --interlaced)        DEINTERLACE=false   ;;
        --sharpen)           SHARPEN=true        ;;
        --test)              TEST_MODE=true      ;;
        --profile)           _NEXT="profile"     ;;
        --mask)              _NEXT="mask"        ;;
        --dar)               _NEXT="dar"         ;;
        --crf)               _NEXT="crf"         ;;
        --preset)            _NEXT="preset"      ;;
        --audio-stream)      _NEXT="audio_stream" ;;
        --aac)               FORCE_AAC=true      ;;
        --force)             FORCE_OUTPUT=true   ;;
        -o|--output)         _NEXT="output"      ;;
        -h|--help)           usage               ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"; exit 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run with --help for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT_VIDEO" ]]; then
                INPUT_VIDEO="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                echo "Run with --help for usage."
                exit 1
            fi ;;
    esac
    shift
done

if [[ -z "$INPUT_VIDEO" ]]; then
    echo "[ERROR] <input_video> is required."
    echo "Run with --help for usage."
    exit 1
fi

# ==============================================================================
# Pre-filter profile definitions
#
# Two variants per profile: 30fps and 60fps at the profile filter's input.
# The 60fps variants halve temporal hqdn3d values because consecutive field-rate
# frames are closer in time and need less inter-frame smoothing.
#
# Pre-filter profiles for DVD MPEG-2 sources.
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
# ==============================================================================
declare -A PROFILES_30FPS=() PROFILES_60FPS=() PROFILE_DESCRIPTIONS=()

# Transparent transcode: no filtering, no deinterlacing, source resolution.
# The filter chain is set to format=yuv420p only; bwdif is skipped entirely.
# The TV or player handles deinterlacing at playback time.
PROFILE_DESCRIPTIONS["none"]="No prefilter. Interlaced sources are deinterlaced with bwdif (field rate unless --mode0) and AAC; use --interlaced for MBAFF with source audio copied."

PROFILES_30FPS["balanced"]="hqdn3d=2:2:6:6,unsharp=3:3:0.2"
PROFILES_60FPS["balanced"]="hqdn3d=2:2:3:3,unsharp=3:3:0.2"
PROFILE_DESCRIPTIONS["balanced"]="Standard DVD: moderate denoise, temporal stability."

PROFILES_30FPS["aggressive"]="hqdn3d=3:3:6:6,unsharp=3:3:0.6"
PROFILES_60FPS["aggressive"]="hqdn3d=3:3:3:3,unsharp=3:3:0.6"
PROFILE_DESCRIPTIONS["aggressive"]="Strong spatial denoise. Heavy noise or low-bitrate DVD."

PROFILES_30FPS["halo"]="hqdn3d=4:4:8:8"
PROFILES_60FPS["halo"]="hqdn3d=4:4:4:4"
PROFILE_DESCRIPTIONS["halo"]="Heavy denoise to suppress ringing/ghosting around dark edges. No unsharp."

# Digitally-originated DVD: DV, DVCAM, or DVCPRO camera source, never analog.
# Minimal spatial denoise (1.5:1.5) preserves genuine digital detail that would
# be smeared by the higher values in balanced/aggressive.  Temporal at 4:4
# (halved to 2:2 at 60fps) handles any residual inter-frame flicker without
# touching real motion detail.
# Gentle sharpening (0.15) compensates for mild denoise softening without
# over-sharpening a source that is already sharp.
PROFILES_30FPS["dv"]="hqdn3d=1.5:1.5:4:4,unsharp=3:3:0.15"
PROFILES_60FPS["dv"]="hqdn3d=1.5:1.5:2:2,unsharp=3:3:0.15"
PROFILE_DESCRIPTIONS["dv"]="Digitally-originated DVD (DV/DVCAM/DVCPRO): minimal spatial denoise, gentle sharpen."


# Validate an explicitly supplied profile before the full ffprobe pass.
# Otherwise the default remains "none".
VALID_PROFILES=("none" "balanced" "aggressive" "halo" "dv")
if [[ "$PROFILE_EXPLICITLY_SET" == true ]]; then
    PROFILE_VALID=false
    for p in "${VALID_PROFILES[@]}"; do
        [[ "$PROFILE" == "$p" ]] && PROFILE_VALID=true && break
    done
    if [[ "$PROFILE_VALID" == false ]]; then
        echo "[ERROR] Unknown profile '$PROFILE'."
        echo "        Valid: ${VALID_PROFILES[*]}"
        exit 1
    fi
fi

# Named profiles are progressive filter chains and always include bwdif.
# Refuse --interlaced instead of silently ignoring it and then selecting a
# denoise variant for a cadence different from the one the chain produces.
if [[ "$DEINTERLACE" == false && "$PROFILE" != "none" ]]; then
    printf '[ERROR] --interlaced cannot be combined with --profile %s; use --profile none or remove --interlaced.\n' \
        "$PROFILE" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi

# Bottom mask per profile, as in enhance_video.sh: the cleanup profiles black
# out the head-switching noise at the foot of an analog picture; none and dv
# leave the picture whole.
if ! [[ "$MASK_PIXELS" =~ ^[0-9]+$ ]]; then
    printf "[ERROR] --mask requires a non-negative whole number of pixels, not '%s'.\n" "$MASK_PIXELS" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi
if [[ "$MASK_EXPLICITLY_SET" == false ]]; then
    case "$PROFILE" in
        balanced|aggressive|halo) MASK_PIXELS=8 ;;
        *)                        MASK_PIXELS=0 ;;
    esac
fi

# Validate CRF
if ! [[ "$CRF" =~ ^[0-9]+$ ]] || (( CRF > 51 )); then
    echo "[ERROR] CRF must be an integer 0-51 (recommended: 16-20 for archival SD)."
    exit 1
fi

# Validate preset
case "$PRESET" in
    ultrafast|superfast|veryfast|faster|fast|medium|slow|slower|veryslow) ;;
    *)
        echo "[ERROR] Unknown preset '$PRESET'."
        echo "        Valid: ultrafast fast medium slow slower veryslow"
        exit 1 ;;
esac

# Validate --audio-stream format here; the actual stream-count check
# against the real source happens after probing in Step 1 below, since
# that count isn't known until ffprobe has run.
if ! [[ "$AUDIO_STREAM" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] --audio-stream must be a non-negative integer (0-based), got: '$AUDIO_STREAM'"
    exit 1
fi

# Validate scale factor
if ! [[ "$SCALE_FACTOR" =~ ^[0-9]+$ ]] || (( SCALE_FACTOR < 1 )); then
    echo "[ERROR] --scale requires a positive integer (e.g. --scale 2)."
    exit 1
fi

# Odd mask sanity check (splits 2x2 YUV420p chroma blocks -> color fringing)
if (( MASK_PIXELS % 2 != 0 )); then
    echo ""
    echo "[WARN] Mask ($MASK_PIXELS) is odd. This can cause green/purple chroma fringing."
    echo "       Recommend using $(( MASK_PIXELS + 1 )) instead."
fi

# ==============================================================================
# Dependency check
# ==============================================================================
echo ""
echo "========================================="
echo "  dvd_transcode.sh -- dependency check"
echo "========================================="
echo ""

HAVE_FFMPEG=0;      command -v ffmpeg      >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_FFPROBE=0;     command -v ffprobe     >/dev/null 2>&1 && HAVE_FFPROBE=1
HAVE_MKVMERGE=0;    command -v mkvmerge    >/dev/null 2>&1 && HAVE_MKVMERGE=1
HAVE_PYTHON3=0;     command -v python3     >/dev/null 2>&1 && HAVE_PYTHON3=1
HAVE_XXHSUM=0;      command -v xxhsum      >/dev/null 2>&1 && HAVE_XXHSUM=1

[[ $HAVE_FFMPEG      -eq 1 ]] && echo "  [OK]   ffmpeg          -- video encoding (required)" \
    || { echo "  [MISS] ffmpeg          -- sudo apt install ffmpeg"; }
[[ $HAVE_FFPROBE     -eq 1 ]] && echo "  [OK]   ffprobe         -- source probing (required)" \
    || { echo "  [MISS] ffprobe         -- sudo apt install ffmpeg"; }
[[ $HAVE_MKVMERGE    -eq 1 ]] && echo "  [OK]   mkvmerge        -- MKV container remux (mkvtoolnix)" \
    || { echo "  [MISS] mkvmerge        -- sudo apt install mkvtoolnix"; }
[[ $HAVE_PYTHON3     -eq 1 ]] && echo "  [OK]   python3         -- DAR/probe helper scripts" \
    || { echo "  [MISS] python3         -- sudo apt install python3"; }
[[ $HAVE_XXHSUM      -eq 1 ]] && echo "  [OK]   xxhsum          -- integrity verification (xxhash)" \
    || { echo "  [----] xxhsum          -- optional: sudo apt install xxhash"; }

echo ""

MISSING=()
[[ $HAVE_FFMPEG      -eq 0 ]] && MISSING+=(ffmpeg)
[[ $HAVE_FFPROBE     -eq 0 ]] && MISSING+=(ffprobe)
[[ $HAVE_MKVMERGE    -eq 0 ]] && MISSING+=(mkvtoolnix)
[[ $HAVE_PYTHON3     -eq 0 ]] && MISSING+=(python3)

if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "[ERROR] Required packages missing: ${MISSING[*]}"
    echo "        sudo apt install ${MISSING[*]}"
    exit 1
fi

# ==============================================================================
# Validate file inputs
# ==============================================================================
if [[ ! -f "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Input video not found: $INPUT_VIDEO"
    exit 1
fi

# ==============================================================================
# Step 1 — Probe source
#
# Individual ffprobe calls per field, avoiding a single JSON call with grep
# parsing which silently exits under set -e when fields are absent (e.g.
# stream duration is absent in raw MPEG program streams from VOB concatenation).
# ==============================================================================
echo "--- Step 1: Probing source ---"

SOURCE_CODEC=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

if [[ -z "$SOURCE_CODEC" ]]; then
    echo "[ERROR] ffprobe found no video stream in: $INPUT_VIDEO"
    exit 1
fi

SRC_WIDTH=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=width \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

SRC_HEIGHT=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=height \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

PIX_FMT=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=pix_fmt \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

STREAM_FPS=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=r_frame_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

STREAM_DUR=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=duration \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

FIELD_ORDER_RAW=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=field_order \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

SRC_SAR=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=sample_aspect_ratio \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

AUDIO_STREAM_COUNT=$(ffprobe -v error -select_streams a \
    -show_entries stream=index \
    -of default=nw=1:nk=1 \
    "$INPUT_VIDEO" 2>/dev/null | wc -l)

if (( AUDIO_STREAM_COUNT == 0 )); then
    echo "[WARN] ffprobe found no audio streams in: $INPUT_VIDEO"
elif (( AUDIO_STREAM >= AUDIO_STREAM_COUNT )); then
    echo "[ERROR] --audio-stream $AUDIO_STREAM is out of range:" \
         "source has $AUDIO_STREAM_COUNT audio stream(s) (valid: 0-$((AUDIO_STREAM_COUNT - 1)))."
    echo "        Check actual track order with:  ffmpeg -i \"$INPUT_VIDEO\""
    echo "        (lists one 'Stream #0:N[0x8X]' line per audio stream, in 0:a:N order)"
    exit 1
fi

AUDIO_FORMAT=$(ffprobe -v error -select_streams "a:${AUDIO_STREAM}" \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null)

if [[ -z "$SRC_WIDTH" || -z "$SRC_HEIGHT" || -z "$STREAM_FPS" ]]; then
    echo "[ERROR] ffprobe returned incomplete metadata."
    echo "        codec=${SOURCE_CODEC}  width=${SRC_WIDTH:-empty}  height=${SRC_HEIGHT:-empty}  fps=${STREAM_FPS:-empty}"
    exit 1
fi

SOURCE_FPS_FLOAT=$(echo "$STREAM_FPS" | awk -F'/' \
    '{ if (NF==2 && $2!=0) printf "%.3f", $1/$2; else printf "%.3f", $1 }')

echo "  Codec:      $SOURCE_CODEC"
echo "  Resolution: ${SRC_WIDTH}x${SRC_HEIGHT}"
echo "  Pixel fmt:  ${PIX_FMT:-unknown}"
echo "  FPS:        $STREAM_FPS ($SOURCE_FPS_FLOAT)"
echo "  Audio:      ${AUDIO_FORMAT:-none}  (stream $AUDIO_STREAM of $AUDIO_STREAM_COUNT, 0-based)"
if (( AUDIO_STREAM_COUNT > 1 )); then
    echo "              [NOTE] $AUDIO_STREAM_COUNT audio streams present -- verify stream $AUDIO_STREAM" \
         "is the one you want: run 'ffmpeg -i \"$INPUT_VIDEO\"' and check the audio Stream lines."
fi
echo "  SAR:        ${SRC_SAR:-not set}"

# Probe source bitrate here (not deferred to disk-space check) so it is
# available for the pre-flight profile advisory below.
SRC_BITRATE_BPS=$(ffprobe -v error \
    -show_entries format=bit_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$INPUT_VIDEO" 2>/dev/null || echo 0)
SRC_BITRATE_MBPS=$(awk -v src_bitrate_bps="$SRC_BITRATE_BPS" 'BEGIN { printf "%.1f", src_bitrate_bps / 1000000 }')
echo "  Bitrate:    ${SRC_BITRATE_MBPS} Mbps"

# ==============================================================================
# Step 2 — Broken timestamp detection (4-tier)
#
# VOB-concatenated MPEG program streams frequently have absent or unrealistic
# stream-level durations.  +genpts is enabled whenever the stream-level
# duration is missing or unrealistic, regardless of which later tier resolves
# the actual duration for display purposes.
#
# Tier priority (matches enhance_video.sh):
#   1. Stream-level duration
#   2. Format/container-level duration
#   3. Packet count (no decoding, reads index only)
#   4. Frame count  (full decode -- slow on large files)
# ==============================================================================
echo ""
echo "--- Step 2: Checking timestamps ---"

FFLAGS=""
BROKEN_DURATION=false
NEEDS_GENPTS=false
DURATION_SEC=""

# Tier 1
if [[ -n "$STREAM_DUR" && "$STREAM_DUR" != "N/A" ]]; then
    IS_UNREALISTIC=$(echo "$STREAM_DUR" | \
        awk '{ print ($1 <= 0 || $1 > 86400) ? "yes" : "no" }')
    if [[ "$IS_UNREALISTIC" == "no" ]]; then
        DURATION_SEC="$STREAM_DUR"
        echo "  Duration:   ${DURATION_SEC}s  (stream-level)"
    else
        BROKEN_DURATION=true; NEEDS_GENPTS=true
        echo "  [WARN] Stream-level duration unrealistic (${STREAM_DUR}s) -- trying format level."
    fi
else
    BROKEN_DURATION=true; NEEDS_GENPTS=true
    echo "  [WARN] Stream-level duration absent -- trying format level."
fi

# Tier 2
if [[ "$BROKEN_DURATION" == true ]]; then
    FMT_DUR=$(ffprobe -v error \
        -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT_VIDEO" 2>/dev/null)
    IS_UNREALISTIC=$(echo "${FMT_DUR:-0}" | \
        awk '{ print ($1 <= 0 || $1 > 86400) ? "yes" : "no" }')
    if [[ -n "$FMT_DUR" && "$FMT_DUR" != "N/A" && "$IS_UNREALISTIC" == "no" ]]; then
        DURATION_SEC="$FMT_DUR"
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (format/container level)"
    else
        echo "  [WARN] Format-level duration also unreliable -- trying packet count."
    fi
fi

# Tier 3
if [[ "$BROKEN_DURATION" == true ]]; then
    PKT_COUNT=$(ffprobe -v error \
        -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets \
        -of default=nw=1:nk=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    if [[ "$PKT_COUNT" =~ ^[0-9]+$ ]] && (( PKT_COUNT > 0 )); then
        DURATION_SEC=$(echo "$PKT_COUNT $SOURCE_FPS_FLOAT" | \
            awk '{ printf "%.3f", $1 / $2 }')
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (estimated from $PKT_COUNT packets)"
    else
        echo "  [WARN] Packet count unavailable -- falling back to full frame decode (slow)."
    fi
fi

# Tier 4
if [[ "$BROKEN_DURATION" == true ]]; then
    echo "  [WARN] Counting frames (may take several minutes)..."
    FRAME_COUNT=$(ffprobe -v error \
        -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames \
        -of default=nw=1:nk=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    if [[ "$FRAME_COUNT" =~ ^[0-9]+$ ]] && (( FRAME_COUNT > 0 )); then
        DURATION_SEC=$(echo "$FRAME_COUNT $SOURCE_FPS_FLOAT" | \
            awk '{ printf "%.3f", $1 / $2 }')
        BROKEN_DURATION=false
        echo "  Duration:   ${DURATION_SEC}s  (estimated from $FRAME_COUNT frames)"
    fi
fi

if [[ "$BROKEN_DURATION" == true ]]; then
    echo ""
    echo "[ERROR] Could not determine video duration through any available method."
    echo "        The file may be corrupt.  Try:"
    echo "        ffprobe -v error -show_format -show_streams \"$INPUT_VIDEO\""
    exit 1
fi

if [[ "$NEEDS_GENPTS" == true ]]; then
    FFLAGS="-fflags +genpts"
    echo "  [INFO] Broken/missing stream timestamps -- enabling PTS regeneration (+genpts)."
fi

# MPEG program streams (.mpg/.vob) from VOB concatenation frequently have
# non-monotonic AC3 audio timestamps even when the video stream duration looks
# clean.  Force +genpts for all MPEG-PS sources.
INPUT_EXT="${INPUT_VIDEO##*.}"; INPUT_EXT="${INPUT_EXT,,}"
if [[ "$INPUT_EXT" == "mpg" || "$INPUT_EXT" == "mpeg" || "$INPUT_EXT" == "vob" ]]; then
    if [[ -z "$FFLAGS" ]]; then
        FFLAGS="-fflags +genpts"
        echo "  [INFO] MPEG-PS source (.${INPUT_EXT}) -- enabling +genpts for audio timestamp repair."
    fi
fi

# --- A/V origin ---
# The output timeline starts at the first presented video frame: the filter
# chain rebases the video to it with setpts=PTS-STARTPTS. ffmpeg on its own
# rebases every stream to the container start instead. In a DVD recorder's
# MPEG-PS that is the audio stream, which opens some tenths of a second
# before the first picture, so an audio track left to ffmpeg's rebase plays
# late by exactly that lead. Step 6 chooses the audio treatment from the
# offset measured here, and the sanity checks after the encode confirm it.
#
# The origin is the first frame the decoder emits, probed with the encode's
# own flags: an open GOP's leading B-frames are skipped, so the stream's
# start_time metadata can name a frame that is never presented.
VIDEO_ORIGIN=$(ffprobe -v error $FFLAGS -select_streams v:0 \
    -show_entries frame=best_effort_timestamp_time -of default=nw=1:nk=1 \
    -read_intervals '%+#60' "$INPUT_VIDEO" 2>/dev/null \
    | grep -m1 -E '^[0-9]+([.][0-9]+)?$' || true)
[[ "$VIDEO_ORIGIN" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo "[ERROR] Could not determine the timestamp of the first presented video frame."
    echo "        The output timeline starts there and the audio is aligned to it."
    echo "        Try: ffprobe -v error -select_streams v:0 -show_frames -read_intervals '%+#60' \"$INPUT_VIDEO\""
    exit 1
}
FORMAT_START=$(ffprobe -v error -show_entries format=start_time \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_VIDEO" 2>/dev/null || true)
[[ "$FORMAT_START" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || FORMAT_START=0
# Where the first frame sits in ffmpeg's rebased input timeline (container
# start = 0): the cut point for a leading audio track.
AUDIO_TRIM_START=$(awk -v origin="$VIDEO_ORIGIN" -v start="$FORMAT_START" \
    'BEGIN { printf "%.6f", origin - start }')
AUDIO_LEAD=""
if (( AUDIO_STREAM_COUNT > 0 )); then
    SOURCE_AUDIO_START=$(ffprobe -v error -select_streams "a:${AUDIO_STREAM}" \
        -show_entries stream=start_time -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    SOURCE_AUDIO_RATE=$(ffprobe -v error -select_streams "a:${AUDIO_STREAM}" \
        -show_entries stream=sample_rate -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    [[ "$SOURCE_AUDIO_START" =~ ^-?[0-9]+([.][0-9]+)?$ && "$SOURCE_AUDIO_RATE" =~ ^[1-9][0-9]*$ ]] || {
        echo "[ERROR] Could not determine where audio stream $AUDIO_STREAM starts" \
             "(start ${SOURCE_AUDIO_START:-unknown}, sample rate ${SOURCE_AUDIO_RATE:-unknown})."
        echo "        Without it the audio cannot be aligned to the first presented video frame."
        exit 1
    }
    # Positive when the audio starts before the first frame.
    AUDIO_LEAD=$(awk -v origin="$VIDEO_ORIGIN" -v audio="$SOURCE_AUDIO_START" \
        'BEGIN { printf "%.6f", origin - audio }')
    AV_START_NOTE=$(awk -v lead="$AUDIO_LEAD" 'BEGIN {
        if (lead > 0.001) printf "audio leads by %.6fs", lead;
        else if (lead < -0.001) printf "audio lags by %.6fs", -lead;
        else printf "together (offset %.6fs)", lead }')
    echo "  A/V start:  video ${VIDEO_ORIGIN}s (first presented frame), audio ${SOURCE_AUDIO_START}s -- ${AV_START_NOTE}"
fi

# ==============================================================================
# Step 3 — Scan type and field order detection
#
# Detection priority (matches enhance_video.sh and prepare_video.sh):
#   1. DV codec shortcut -- always BFF on NTSC; AVI container lacks field order
#   2. ffprobe stream field_order metadata
#   3. ffprobe frame-level interlaced_frame flags (first 50 frames)
#   4. ffmpeg idet pixel-level heuristic (last resort)
#
# Ambiguous idet results (15-20% interlace ratio) abort with instructions
# rather than silently guessing wrong field order.
# ==============================================================================
IS_INTERLACED=false
PARITY="-1"
FIELD_ORDER="Progressive"

echo ""
echo "--- Step 3: Detecting scan type and field order ---"

    FIELD_ORDER_UC="${FIELD_ORDER_RAW^^}"
    IS_DV_SOURCE=false

    if [[ "$SOURCE_CODEC" == dv* ]]; then
        # DV from FireWire is always BFF on NTSC; ffprobe returns 'unknown' for
        # DV AVI containers which do not store field order metadata.
        IS_DV_SOURCE=true
        IS_INTERLACED=true
        PARITY="1"
        FIELD_ORDER="Interlaced BFF (DV/NTSC -- codec-based detection)"
        echo "  [Tier 1] DV codec ($SOURCE_CODEC) -- BFF assumed (NTSC standard)."
        echo "  [INFO]   'AC EOB marker' warnings during encode are normal for DV"
        echo "           tape leader frames and stop after the first few seconds."

    elif [[ "$FIELD_ORDER_UC" == "PROGRESSIVE" ]]; then
        IS_INTERLACED=false
        FIELD_ORDER="Progressive"
        echo "  [Tier 2] ffprobe field_order: Progressive"

    elif [[ "$FIELD_ORDER_UC" == "TT" ]]; then
        IS_INTERLACED=true
        PARITY="0"
        FIELD_ORDER="Interlaced TFF (Top Field First -- ffprobe stream metadata)"
        echo "  [Tier 2] ffprobe field_order: TFF"

    elif [[ "$FIELD_ORDER_UC" == "BB" || "$FIELD_ORDER_UC" == "BT" ]]; then
        IS_INTERLACED=true
        PARITY="1"
        FIELD_ORDER="Interlaced BFF (Bottom Field First -- ffprobe stream metadata)"
        echo "  [Tier 2] ffprobe field_order: BFF"

    else
        echo "  [Tier 2] ffprobe field_order: '${FIELD_ORDER_RAW:-unknown}' -- trying frame flags."
        echo "  [Tier 3] Checking interlaced_frame flags on first 50 frames..."

        FRAME_FLAGS=$(ffprobe -v error \
            -select_streams v:0 -show_frames \
            -read_intervals "%+#50" \
            "$INPUT_VIDEO" 2>/dev/null || true)

        INTERLACED_SUM=$(echo "$FRAME_FLAGS" | \
            grep "interlaced_frame=" | awk -F= '{s+=$2} END {print s+0}')
        INTERLACED_COUNT=$(echo "$FRAME_FLAGS" | \
            grep -c "interlaced_frame=" || true)

        TIER3_RESOLVED=false

        if [[ "$INTERLACED_COUNT" -gt 0 && "$INTERLACED_SUM" -eq 0 ]]; then
            IS_INTERLACED=false
            FIELD_ORDER="Progressive (frame-flag detection)"
            echo "  [Tier 3] Progressive (0/$INTERLACED_COUNT frames flagged interlaced)"
            TIER3_RESOLVED=true

        elif [[ "$INTERLACED_COUNT" -gt 0 && "$INTERLACED_SUM" -gt 0 ]]; then
            TFF_SUM=$(echo "$FRAME_FLAGS" | \
                grep "top_field_first=" | awk -F= '{s+=$2} END {print s+0}')
            TFF_COUNT=$(echo "$FRAME_FLAGS" | grep -c "top_field_first=" || true)

            if [[ "$TFF_COUNT" -gt 0 ]]; then
                BFF_SUM=$(( TFF_COUNT - TFF_SUM ))
                IS_INTERLACED=true
                TIER3_RESOLVED=true
                if (( TFF_SUM > BFF_SUM )); then
                    PARITY="0"
                    FIELD_ORDER="Interlaced TFF (frame-flag detection)"
                    echo "  [Tier 3] TFF ($TFF_SUM TFF / $BFF_SUM BFF of $TFF_COUNT frames)"
                else
                    PARITY="1"
                    FIELD_ORDER="Interlaced BFF (frame-flag detection)"
                    echo "  [Tier 3] BFF ($BFF_SUM BFF / $TFF_SUM TFF of $TFF_COUNT frames)"
                fi
            else
                echo "  [Tier 3] Interlaced frames detected but top_field_first absent -- falling through to idet."
            fi
        else
            echo "  [Tier 3] No interlaced_frame flags -- falling through to idet."
        fi

        # Tier 4: idet pixel-level heuristic
        if [[ "$TIER3_RESOLVED" == false ]]; then
            echo "  [Tier 4] Running idet on first 500 frames..."

            IDET_OUTPUT=$(ffmpeg -i "$INPUT_VIDEO" \
                -filter:v idet -frames:v 500 -an -f null - 2>&1 || true)
            IDET_LINE=$(echo "$IDET_OUTPUT" | \
                grep "Multi frame detection:" | tail -1)

            if [[ -z "$IDET_LINE" ]]; then
                echo "[ERROR] idet produced no output. File may be corrupt."
                exit 1
            fi

            IDET_TFF=$(echo  "$IDET_LINE" | grep -oP 'TFF:\s*\K[0-9]+')
            IDET_BFF=$(echo  "$IDET_LINE" | grep -oP 'BFF:\s*\K[0-9]+')
            IDET_PROG=$(echo "$IDET_LINE" | grep -oP 'Progressive:\s*\K[0-9]+')
            IDET_TOTAL=$(( IDET_TFF + IDET_BFF + IDET_PROG ))

            echo "  [Tier 4] idet: TFF=$IDET_TFF BFF=$IDET_BFF Progressive=$IDET_PROG"

            if (( IDET_TOTAL == 0 )); then
                echo "[ERROR] idet returned all-zero counts. File may have no decodable frames."
                exit 1
            fi

            IDET_RATIO=$(echo "$IDET_TFF $IDET_BFF $IDET_TOTAL" | \
                awk '{ printf "%.4f", ($1 + $2) / $3 }')

            IS_PROG_IDET=$(echo  "$IDET_RATIO" | awk '{ print ($1 < 0.15) ? "yes" : "no" }')
            IS_AMBIG_IDET=$(echo "$IDET_RATIO" | \
                awk '{ print ($1 >= 0.15 && $1 <= 0.20) ? "yes" : "no" }')

            if [[ "$IS_PROG_IDET" == "yes" ]]; then
                IS_INTERLACED=false
                FIELD_ORDER="Progressive (idet: ratio ${IDET_RATIO} < 0.15)"
                echo "  [Tier 4] Progressive (ratio ${IDET_RATIO})"

            elif [[ "$IS_AMBIG_IDET" == "yes" ]]; then
                echo ""
                echo "[ERROR] idet result is ambiguous (ratio ${IDET_RATIO}, in the 15-20% grey zone)."
                echo "        Play the file in VLC and look for comb teeth on fast-moving"
                echo "        edges. Combing = interlaced; smooth edges = progressive."
                exit 1

            else
                IS_INTERLACED=true
                if (( IDET_TFF > IDET_BFF )); then
                    PARITY="0"
                    FIELD_ORDER="Interlaced TFF (idet: ratio ${IDET_RATIO})"
                    echo "  [Tier 4] TFF (ratio ${IDET_RATIO})"
                else
                    PARITY="1"
                    FIELD_ORDER="Interlaced BFF (idet: ratio ${IDET_RATIO})"
                    echo "  [Tier 4] BFF (ratio ${IDET_RATIO})"
                fi
            fi
        fi
    fi

# ==============================================================================
# Step 4 — Select 30fps or 60fps profile variant
#
# The profile runs after bwdif. Select from the cadence entering the profile:
# mode=1 doubles an interlaced source to field rate, while progressive sources
# above 45fps already arrive at field rate.
# ==============================================================================
USE_60FPS_PROFILE=false
if [[ "$IS_INTERLACED" == true && "$BWDIF_MODE" -eq 1 ]] || \
        (( $(echo "$SOURCE_FPS_FLOAT > 45" | bc -l) )); then
    USE_60FPS_PROFILE=true
fi

if [[ "$PROFILE" == "none" ]]; then
    PREFILTER_VF=""
    FPS_VARIANT="n/a (transparent transcode)"
elif [[ "$USE_60FPS_PROFILE" == true ]]; then
    PREFILTER_VF="${PROFILES_60FPS[$PROFILE]}"
    FPS_VARIANT="60fps variant (halved temporal hqdn3d — effective filter cadence)"
else
    PREFILTER_VF="${PROFILES_30FPS[$PROFILE]}"
    FPS_VARIANT="30fps variant (effective filter cadence)"
fi

# ==============================================================================
# Step 5 — DAR (Display Aspect Ratio) auto-detection
#
# Priority (matches enhance_video.sh):
#   1. --dar override
#   2. SAR metadata from container
#   3. Resolution heuristics (720x480 NTSC -> 4:3 default)
# ==============================================================================
echo ""
echo "--- Step 4: Detecting display aspect ratio ---"

DAR=""
DAR_SOURCE=""
DAR_CMD=""

gcd() { local a=$1 b=$2; while (( b )); do local t=$b; b=$(( a%b )); a=$t; done; echo "$a"; }

if [[ -n "$DAR_OVERRIDE" ]]; then
    DAR="$DAR_OVERRIDE"
    DAR_SOURCE="user override (--dar)"

elif [[ -n "$SRC_SAR" && "$SRC_SAR" != "N/A" && \
        "$SRC_SAR" != "0:1" && "$SRC_SAR" != "1:1" ]]; then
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
            DAR_SOURCE="resolution heuristic (NTSC 4:3 default; --dar 16:9 to override)" ;;
        720x576|704x576|352x576)
            DAR="4:3"
            DAR_SOURCE="resolution heuristic (PAL 4:3 default; --dar 16:9 to override)" ;;
        352x240|352x288)
            DAR="4:3"
            DAR_SOURCE="resolution heuristic (VCD/half-D1 4:3)" ;;
        *)
            DAR_SOURCE="square pixels assumed (no SAR metadata, no matching heuristic)" ;;
    esac
fi

if [[ -n "$DAR" ]]; then
    DAR_CMD="-aspect $DAR"
    echo "  DAR: $DAR  ($DAR_SOURCE)"
else
    echo "  DAR: not set  ($DAR_SOURCE)"
fi

# ==============================================================================
# Step 6 — Audio strategy
#
# Interlaced preservation mode (profile=none plus --interlaced):
#   Stream-copy the source audio (AC3) losslessly.  This avoids the
#   non-monotonic DTS timestamp warnings that occur when transcoding AC3 to
#   AAC from MPEG-PS sources, and preserves the original audio quality.
#
# Default deinterlace mode or any named profile:
#   Transcode to AAC 192k while retaining the selected stream's channel layout.
#   AAC is broadly supported on consumer
#   devices.  The timestamp issues are acceptable in these modes since the
#   output is a processed/filtered encode in any case.
# ==============================================================================
if [[ "$PROFILE" == "none" && "$IS_INTERLACED" == true && "$DEINTERLACE" == false && "$FORCE_AAC" != true ]]; then
    # Stream-copy audio only when the user explicitly requests preservation
    # of interlacing. The default progressive MP4 uses AAC for compatibility.
    AUDIO_CMD="-c:a copy"
    AUDIO_PLAN="AC3 stream copy (lossless — avoids MPEG-PS timestamp warnings)"
else
    AUDIO_CMD="-c:a aac -b:a 192k"
    AUDIO_PLAN="AAC 192k (transcoded from ${AUDIO_FORMAT:-unknown}; channel layout retained)"
fi

# Both output streams begin at the first presented video frame. A leading
# audio track (a DVD recorder's lead-in, an MP2/AC-3 encoder's delay samples)
# is cut at that frame: the dropped samples have no picture. A lagging track
# is padded with silence up to it. Either needs the audio decoded, so a
# bitstream copy, which can only start on a packet boundary, is refused
# rather than carried into the output with its offset.
AUDIO_FILTER=""
AUDIO_FILTER_ARGS=()
AUDIO_ORIGIN_PLAN=""
if (( AUDIO_STREAM_COUNT > 0 )); then
    if awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead > 0.001) }'; then
        AUDIO_FILTER="atrim=start=${AUDIO_TRIM_START},asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_PLAN="source audio starts ${AUDIO_LEAD}s before the first frame; that audio-only lead-in is dropped and the rest is aligned to the picture"
    elif awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead < -0.001) }'; then
        PAD_SAMPLES=$(awk -v lead="$AUDIO_LEAD" -v rate="$SOURCE_AUDIO_RATE" \
            'BEGIN { printf "%d", -lead * rate + 0.5 }')
        AUDIO_FILTER="adelay=${PAD_SAMPLES}S:all=1,asetpts=PTS-STARTPTS"
        AUDIO_ORIGIN_PLAN="source audio starts ${AUDIO_LEAD#-}s after the first frame; ${PAD_SAMPLES} samples of silence pad the gap"
    else
        AUDIO_ORIGIN_PLAN="audio and video start together (offset ${AUDIO_LEAD}s)"
    fi
    if [[ -n "$AUDIO_FILTER" && "$AUDIO_CMD" == "-c:a copy" ]]; then
        AV_OFFSET_WORD=before
        [[ "$AUDIO_LEAD" != -* ]] || AV_OFFSET_WORD=after
        echo "[ERROR] Source audio starts ${AUDIO_LEAD#-}s ${AV_OFFSET_WORD} the first video frame, and a bitstream"
        echo "        copy of ${AUDIO_FORMAT:-the audio} can only start on a packet boundary, so the copied track"
        echo "        cannot be aligned to the picture. Add --aac to re-encode the audio; the offset is"
        echo "        then corrected to the sample."
        exit 1
    fi
    [[ -z "$AUDIO_FILTER" ]] || AUDIO_FILTER_ARGS=(-af "$AUDIO_FILTER")
fi

# ==============================================================================
# Step 7 — Build video filter chain
#
# Chain order:
#   [bwdif]  ->  format=yuv420p  ->  profile filters  ->  [drawbox mask]
#   ->  [--sharpen]
#
# bwdif must precede format=yuv420p; it operates on the original interlaced
# field structure and must see the original pixel format.
# format=yuv420p normalises before the profile's denoise and sharpening.
# drawbox runs at source resolution so mask_pixels always refers to source
# pixels, regardless of any upstream scaling.
# ==============================================================================

# Build sharpening label for the summary
if [[ "$PROFILE" == "none" ]]; then
    SHARPEN_LABEL="none (transparent transcode)"
elif [[ "$PROFILE" == "halo" ]]; then
    if [[ "$SHARPEN" == true ]]; then
        SHARPEN_LABEL="unsharp=3:3:0.3 (--sharpen only; halo has no built-in unsharp)"
    else
        SHARPEN_LABEL="none (halo profile -- unsharp deliberately omitted)"
    fi
else
    if [[ "$SHARPEN" == true ]]; then
        SHARPEN_LABEL="profile built-in + unsharp=3:3:0.3 (--sharpen)"
    else
        SHARPEN_LABEL="profile built-in"
    fi
fi

# For profile=none, FIELD_ORDER_CMD, INTERLACED_ENCODE_CMD and
# MKVMERGE_FIELD_ORDER are not used — output is progressive after bwdif.
# Initialised empty so they are always defined for the ffmpeg invocation.
FIELD_ORDER_CMD=""
INTERLACED_ENCODE_CMD=""
MKVMERGE_FIELD_ORDER=""

if [[ "$PROFILE" == "none" ]]; then
    if [[ "$IS_INTERLACED" == true && "$DEINTERLACE" == false ]]; then
        # Default: genuine interlaced H.264 encode (MBAFF).
        # format=yuv420p only — no deinterlacing.
        # x264 interlaced mode set via INTERLACED_ENCODE_CMD.
        # Field order signalled via -x264-params bff/tff=1 and MKV track header.
        FILTER_CHAIN="format=yuv420p"
        if [[ "$PARITY" == "1" ]]; then
            INTERLACED_ENCODE_CMD="-x264-params bff=1"
            MKVMERGE_FIELD_ORDER="--field-order 0:6"
            DEINT_DESC="none (interlaced H.264 MBAFF — BFF, x264-params bff=1)"
        else
            INTERLACED_ENCODE_CMD="-x264-params tff=1"
            MKVMERGE_FIELD_ORDER="--field-order 0:1"
            DEINT_DESC="none (interlaced H.264 MBAFF — TFF, x264-params tff=1)"
        fi
    elif [[ "$IS_INTERLACED" == true && "$DEINTERLACE" == true ]]; then
        FILTER_CHAIN="bwdif=mode=${BWDIF_MODE}:parity=${PARITY}:deint=0,format=yuv420p"
        if [[ "$BWDIF_MODE" -eq 1 ]]; then
            DEINT_DESC="bwdif mode=1 (field-rate ~60fps — progressive output)"
        else
            DEINT_DESC="bwdif mode=0 (frame-rate ~30fps — progressive output)"
        fi
    else
        # Progressive source: format=yuv420p only.
        FILTER_CHAIN="format=yuv420p"
        DEINT_DESC="none (source is progressive)"
    fi
elif [[ "$IS_INTERLACED" == true ]]; then
    if [[ "$BWDIF_MODE" -eq 1 ]]; then
        DEINT_DESC="bwdif mode=1 (field-rate ~60fps)"
    else
        DEINT_DESC="bwdif mode=0 (frame-rate ~30fps)"
    fi
    FILTER_CHAIN="bwdif=mode=${BWDIF_MODE}:parity=${PARITY}:deint=0,format=yuv420p,${PREFILTER_VF}"
else
    DEINT_DESC="none (progressive)"
    FILTER_CHAIN="format=yuv420p,${PREFILTER_VF}"
fi

# Dedicated output-fps figure for the pre-flight summary -- DEINT_DESC above
# buries the number mid-sentence, easy to skim past; this gives one
# unambiguous value to check before confirming the encode.
if [[ "$IS_INTERLACED" == true && "$BWDIF_MODE" -eq 1 ]]; then
    OUTPUT_FPS=$(awk -v source_fps_float="$SOURCE_FPS_FLOAT" 'BEGIN { printf "%.2f", source_fps_float * 2 }')
    OUTPUT_FPS_LABEL="${OUTPUT_FPS} fps progressive  (bwdif mode=1, field-rate -- doubled from source)"
elif [[ "$PROFILE" == "none" && "$IS_INTERLACED" == true && "$DEINTERLACE" == false ]]; then
    OUTPUT_FPS="$SOURCE_FPS_FLOAT"
    OUTPUT_FPS_LABEL="${OUTPUT_FPS} fps interlaced  (genuine interlaced H.264, NOT progressive)"
else
    OUTPUT_FPS="$SOURCE_FPS_FLOAT"
    OUTPUT_FPS_LABEL="${OUTPUT_FPS} fps progressive"
fi

if [[ "$MASK_PIXELS" -gt 0 ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},drawbox=y=ih-${MASK_PIXELS}:h=${MASK_PIXELS}:color=black:t=fill"
fi

if [[ "$PROFILE" != "none" && "$SHARPEN" == true ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},unsharp=3:3:0.3"
fi

# Lanczos upscale -- appended last so drawbox mask covers source pixels
# at source resolution before the frame is scaled up.
# Scale is ignored when profile=none (transparent transcode).
SCALE_LABEL="none (source resolution)"
if [[ "$PROFILE" == "none" && "$SCALE_FACTOR" -gt 1 ]]; then
    echo "  [WARN] --scale $SCALE_FACTOR ignored: scaling requires --profile to be set."
    SCALE_FACTOR=1
fi
if [[ "$SCALE_FACTOR" -gt 1 ]]; then
    FILTER_CHAIN="${FILTER_CHAIN},scale=iw*${SCALE_FACTOR}:ih*${SCALE_FACTOR}:flags=lanczos"
    OUT_W=$(( SRC_WIDTH  * SCALE_FACTOR ))
    OUT_H=$(( SRC_HEIGHT * SCALE_FACTOR ))
    SCALE_LABEL="${SCALE_FACTOR}x Lanczos  (${OUT_W}x${OUT_H} output pixels)"
fi

# Prevent repaired/non-zero DVD PTS from becoming synthetic CFR lead frames.
FILTER_CHAIN="setpts=PTS-STARTPTS,${FILTER_CHAIN}"

# ==============================================================================
# Output filename
# ==============================================================================
INPUT_STEM="${INPUT_VIDEO%.*}"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
run_start dvd "dvd-$(basename "$INPUT_STEM")" "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$INPUT_VIDEO")" || exit 1
mkdir -p "$RUN_DIR/videos" "$RUN_DIR/artifacts"
if [[ -z "$OUTPUT_STEM" ]]; then
    OUTPUT_STEM="$RUN_DIR/videos/$(basename "$INPUT_STEM")"
else
    # -o was given: strip any extension the user may have included.
    OUTPUT_STEM="${OUTPUT_STEM%.*}"
fi
MP4_FILE="${OUTPUT_STEM}.mp4"
MKV_FILE="${OUTPUT_STEM}.mkv"
LOG_FILE="${OUTPUT_STEM}_enhance.log"
OUTPUT_FILE="$MP4_FILE"

TEST_LABEL=""
LIMIT_CMD=""
if [[ "$TEST_MODE" == true ]]; then
    # An output option, placed after -i: it cuts the clip once audio and
    # picture both count from the first picture (see the encode notes).
    LIMIT_CMD="-t 30"
    TEST_LABEL=" (TEST MODE -- 30s)"
    OUTPUT_STEM="${INPUT_STEM}_TEST"
    MP4_FILE="${OUTPUT_STEM}.mp4"
    MKV_FILE="${OUTPUT_STEM}.mkv"
    LOG_FILE="${OUTPUT_STEM}_enhance.log"
    OUTPUT_FILE="$MP4_FILE"  # reset for test mode
fi

# Only requested deliverables participate in collision checks. In MKV-only
# mode the intermediate MP4 must never touch a sibling MP4 someone kept.
FINAL_MP4_FILE="$MP4_FILE"
FINAL_MKV_FILE="$MKV_FILE"
declare -a REQUESTED_OUTPUTS=() PRODUCED_OUTPUTS=()
[[ "$OUTPUT_MODE" == "mkvonly" ]] || REQUESTED_OUTPUTS+=("$FINAL_MP4_FILE")
[[ "$OUTPUT_MODE" == "mp4only" ]] || REQUESTED_OUTPUTS+=("$FINAL_MKV_FILE")
check_output_paths() {
    local destination
    for destination in "${REQUESTED_OUTPUTS[@]}"; do
        if [[ -e "$destination" && "$destination" -ef "$INPUT_VIDEO" ]]; then
            printf '[ERROR] Output would replace the input: %s\n' "$destination" >&2
            return 1
        fi
        if [[ -d "$destination" ]]; then
            printf '[ERROR] Output path is a directory: %s\n' "$destination" >&2
            return 1
        fi
        if [[ -e "$destination" || -L "$destination" ]] && ! $FORCE_OUTPUT; then
            printf '[ERROR] Output already exists (use --force to replace it): %s\n' "$destination" >&2
            return 1
        fi
    done
}
# A refusal here precedes any work, so the run created above records nothing.
check_output_paths || { run_discard_unstarted "$RUN_DIR" || true; exit 1; }
if [[ "$OUTPUT_MODE" == "mkvonly" ]]; then OUTPUT_FILE="$FINAL_MKV_FILE"; fi

# ==============================================================================
# Pre-flight summary and confirmation
# ==============================================================================
echo ""
echo "========================================="
echo "  PRE-FLIGHT SUMMARY${TEST_LABEL}"
echo "========================================="
echo "  Source:      $INPUT_VIDEO"
echo "    Codec:     $SOURCE_CODEC"
echo "    Size:      ${SRC_WIDTH}x${SRC_HEIGHT}  |  Pixel fmt: ${PIX_FMT:-unknown}"
echo "    Duration:  ${DURATION_SEC}s  |  FPS: $STREAM_FPS"
echo "  Output:      $OUTPUT_FILE"
echo "  Producing:   $OUTPUT_MODE"
  if [[ "$OUTPUT_MODE" != "mkvonly" ]]; then echo "  MP4: $MP4_FILE"; fi
  if [[ "$OUTPUT_MODE" != "mp4only" ]]; then echo "  MKV: $MKV_FILE"; fi
echo "-----------------------------------------"
echo "  Deinterlace: $DEINT_DESC  |  $FIELD_ORDER"
echo "  Output FPS:  $OUTPUT_FPS_LABEL"
echo "  Profile:     $PROFILE"
if [[ "$PROFILE" == "none" && "$IS_INTERLACED" == true && "$DEINTERLACE" == true ]]; then
    echo "               Deinterlace only: bwdif mode=${BWDIF_MODE}, ${OUTPUT_FPS}fps progressive, AAC 192k."
elif [[ "$PROFILE" == "none" && "$IS_INTERLACED" == true && "$FORCE_AAC" == true ]]; then
    echo "               Interlaced H.264 (MBAFF) with AAC 192k audio (--interlaced --aac)."
elif [[ "$PROFILE" == "none" && "$IS_INTERLACED" == true ]]; then
    echo "               Interlaced H.264 (MBAFF) with source audio copied (--interlaced)."
else
    echo "               ${PROFILE_DESCRIPTIONS[$PROFILE]}"
fi
echo "  Sharpen:     $SHARPEN_LABEL"
  echo "  Scale:       $SCALE_LABEL"
echo "  Bottom mask: ${MASK_PIXELS}px"
echo "  DAR:         ${DAR:-not set}  ($DAR_SOURCE)"
echo "  Audio:       $AUDIO_PLAN"
echo "  Audio stream: $AUDIO_STREAM (0-based; source has $AUDIO_STREAM_COUNT audio stream(s))"
[[ -z "$AUDIO_ORIGIN_PLAN" ]] || echo "  A/V origin:  $AUDIO_ORIGIN_PLAN"
[[ -z "$AUDIO_FILTER" ]] || echo "  Audio filter: $AUDIO_FILTER"
echo "  H.264:       CRF $CRF  |  preset $PRESET  |  -threads 0"
[[ -n "$FFLAGS" ]] && echo "  PTS repair:  enabled (+genpts)"
echo "-----------------------------------------"
echo "  Filter chain: $FILTER_CHAIN"
echo "========================================="
echo ""

# Profile advisory based on source bitrate.
#
# The right profile depends on the original source material, not just the DVD
# format.  Bitrate is the most reliable indicator available at this stage:
#   >= 6 Mbps: near-ceiling NTSC DVD — very little MPEG-2 compression damage.
#              balanced/aggressive over-filter; dv is the better fit for
#              digitally-originated content.
#   <  6 Mbps: typical consumer-authored or low-budget DVD — macroblocking
#              and inter-frame noise are real; balanced or aggressive are
#              appropriate; dv under-filters.
#
# These are advisory only — the user confirmed the profile above and may have
# good reason to override (e.g. a noisy analog source on a high-bitrate disc).
# This only applies to a named profile; profile=none applies no filter to
# over- or under-apply.
if [[ "$PROFILE" != "none" && "$SRC_BITRATE_BPS" -gt 0 ]]; then
    # The inner quotes used to sit inside a double-quoted shell string, so awk
    # received the bare words yes and no -- uninitialised variables, both
    # empty. IS_HIGH_BITRATE was therefore always the empty string and neither
    # advisory below had ever been printed. Passing the value with -v fixes the
    # quoting and removes the interpolation in one change.
    IS_HIGH_BITRATE=$(
        awk -v bitrate="$SRC_BITRATE_BPS" \
            'BEGIN { print (bitrate >= 6000000) ? "yes" : "no" }'
    )
    if [[ "$IS_HIGH_BITRATE" == "yes" && ( "$PROFILE" == "balanced" || "$PROFILE" == "aggressive" ) ]]; then
        echo "  [WARN] Source bitrate is ${SRC_BITRATE_MBPS} Mbps (near NTSC DVD ceiling)."
        echo "         The '$PROFILE' profile is tuned for lower-bitrate or analog-origin"
        echo "         sources and may over-filter this clean signal, softening genuine detail."
        echo "         If this disc was shot on DV/DVCAM/DVCPRO (never analog), consider:"
        echo "           --profile dv"
        echo ""
    elif [[ "$IS_HIGH_BITRATE" == "no" && "$PROFILE" == "dv" ]]; then
        echo "  [WARN] Source bitrate is ${SRC_BITRATE_MBPS} Mbps."
        echo "         The 'dv' profile applies minimal filtering suited to clean high-bitrate"
        echo "         digitally-originated discs.  At this bitrate MPEG-2 macroblocking may"
        echo "         be present; consider --profile balanced if the source has analog origin."
        echo ""
    fi
fi

read -p "  Ready to encode? (y/n): " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    run_discard_unstarted "$RUN_DIR" || true
    exit 0
fi

# ==============================================================================
# Disk space check
#
# Estimates required space from source bitrate x duration, with a scale
# multiplier and 10% buffer.  Both MP4 and MKV are counted (the MKV is a
# remux of the finished MP4 -- no extra temp copy needed).
# Aborts rather than silently failing partway through a long encode.
# ==============================================================================
echo ""
echo "--- Checking disk space ---"

# SRC_BITRATE_BPS already probed in Step 1 and available here.

# x264 at the default CRF 20 typically produces well under the source DVD
# bitrate; the estimate allows the source bitrate plus 10%.
# Scale factor increases output resolution (and bitrate) roughly linearly;
# use a conservative 1.5x multiplier per scale doubling.
SCALE_MULT=1
if   [[ "$SCALE_FACTOR" -eq 2 ]]; then SCALE_MULT=2
elif [[ "$SCALE_FACTOR" -ge 4 ]]; then SCALE_MULT=4
fi

# ffprobe reports no format=bit_rate for some sources and exits 0 doing it, so
# SRC_BITRATE_BPS can be empty or "N/A". Passed with `awk -v` that is 0, which
# makes the estimate 0 bytes -- and an estimate of zero always fits, so the
# disk-space check below silently approved every encode it could not size.
# An estimate that cannot be computed is stated as unavailable instead.
EST_MP4_BYTES=""
if [[ -n "$SRC_BITRATE_BPS" && "$SRC_BITRATE_BPS" != "N/A" ]]; then
    EST_MP4_BYTES=$(awk -v src_bitrate_bps="$SRC_BITRATE_BPS" -v duration_sec="$DURATION_SEC" -v scale_mult="$SCALE_MULT" 'BEGIN { printf "%.0f", \
        (src_bitrate_bps / 8) * duration_sec * scale_mult * 1.1 }')
fi

# MKV: same streams, negligible container overhead -- a remux of the
# finished MP4, no separate temp copy.
if [[ -z "$EST_MP4_BYTES" ]]; then
    EST_TOTAL_BYTES=""
elif [[ "$OUTPUT_MODE" == "mp4only" || "$OUTPUT_MODE" == "mkvonly" ]]; then
    EST_TOTAL_BYTES="$EST_MP4_BYTES"
else
    # both: MP4 + MKV
    EST_TOTAL_BYTES=$(awk -v est_mp4_bytes="$EST_MP4_BYTES" 'BEGIN { printf "%.0f", est_mp4_bytes * 2 }')
fi

AVAIL_BYTES=$(df --output=avail -B1 "$(dirname "$MP4_FILE")" 2>/dev/null \
    | tail -1 | tr -d ' ' || echo 0)

AVAIL_GB=$(awk -v bytes="$AVAIL_BYTES" 'BEGIN { printf "%.1f", bytes / 1073741824 }')

if [[ -z "$EST_TOTAL_BYTES" ]]; then
    echo "  Estimated needed: unavailable (source bitrate unreadable)" \
         " |  Available: ${AVAIL_GB}GB"
    echo "  [----] Disk-space check skipped -- the encode may still run out."
else
    EST_GB=$(awk -v est_total_bytes="$EST_TOTAL_BYTES" 'BEGIN { printf "%.1f", est_total_bytes / 1073741824 }')
    echo "  Estimated needed: ~${EST_GB}GB  |  Available: ${AVAIL_GB}GB"
fi

if [[ -n "$EST_TOTAL_BYTES" ]] && (( AVAIL_BYTES > 0 )) && \
   awk -v need="$EST_TOTAL_BYTES" -v avail="$AVAIL_BYTES" \
        'BEGIN { exit (need <= avail) ? 1 : 0 }'; then
    echo ""
    echo "[ERROR] Insufficient disk space."
    echo "        Estimated: ~${EST_GB}GB  |  Available: ${AVAIL_GB}GB"
    echo "        Use -o to write to a different filesystem, or free up space."
    exit 1
fi

# ==============================================================================
# Encode
#
# ffmpeg argument notes:
#   $FFLAGS (+genpts) is placed BEFORE -i as an input option.
#   $LIMIT_CMD (-t 30) is placed AFTER -i as an output option. An input -t
#   counts each stream from its own first timestamp, so audio that leads the
#   picture would end that much early once -af trims the lead-in, and audio
#   padded up to a late start would run past the picture. On the output both
#   streams count from the first picture, and ffmpeg stops reading the
#   source once both have their 30 s.
#   -threads 0 lets libx264 auto-detect optimal thread count for the host CPU.
#   -pix_fmt yuv420p ensures consistent output pixel format.
#   -movflags +faststart moves the MP4 index to the front of the file,
#   enabling playback before the full file is available (streaming, USB copy).
# ==============================================================================
echo ""
echo "--- Encoding ---"
echo "  Output: $OUTPUT_FILE"
echo ""

# Keep candidates on the destination filesystem for atomic publication. The
# final names remain untouched throughout encoding, remuxing and verification.
STAGE_DIR=$(mktemp -d -- "$(dirname -- "$FINAL_MP4_FILE")/.dvd_transcode.XXXXXX")
MP4_FILE="$STAGE_DIR/video.mp4"
MKV_FILE="$STAGE_DIR/video.mkv"
OUTPUT_FILE="$MP4_FILE"

# shellcheck disable=SC2086
FFMPEG_LOG=$(mktemp /tmp/dvd_enhance_ffmpeg_XXXXXX.log)
ffmpeg -y $FFLAGS -i "$INPUT_VIDEO" $LIMIT_CMD \
    -map 0:v:0 -map "0:a:${AUDIO_STREAM}" \
    -vf "$FILTER_CHAIN" \
    $DAR_CMD \
    $FIELD_ORDER_CMD \
    $INTERLACED_ENCODE_CMD \
    -c:v libx264 -threads 0 -crf "$CRF" -preset "$PRESET" \
    -pix_fmt yuv420p \
    -movflags +faststart \
    $AUDIO_CMD \
    "${AUDIO_FILTER_ARGS[@]}" \
    "$OUTPUT_FILE" 2>&1 | tee "$FFMPEG_LOG"
check_for_source_corruption "$FFMPEG_LOG"
if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
    SAVED_LOG="${OUTPUT_STEM}_ffmpeg_warnings.log"
    # mktemp creates its file 0600. This log is the evidence a person or a
    # later tool has to read, so it is published deliberately readable
    # rather than inheriting the private mode of the scratch file.
    chmod 0644 -- "$FFMPEG_LOG"
    mv -f "$FFMPEG_LOG" "$SAVED_LOG"
    SOURCE_CORRUPTION_LOG="$SAVED_LOG"
    print_corruption_warning
else
    rm -f "$FFMPEG_LOG"
fi

echo ""
echo "  Encoded candidate: $(du -h "$MP4_FILE" | cut -f1); checking before publication."

# ==============================================================================
# Sanity checks
#
# 1. Video duration: output must match source within 2 output frames.
# 2. Audio against picture: starts with the first presented frame, carries
#                    its encoder delay, ends where the source's does; each to
#                    one output picture.
# 3. Field order:    when FIELD_ORDER_CMD is set, verify the H.264 stream
#                    carries the expected field_order metadata.
#
# All checks run against the MP4 (primary encode output).
# Skipped in test mode (30s clip — duration mismatch is expected).
# ==============================================================================
SANITY_PASS=true
if [[ "$TEST_MODE" != true ]]; then
    echo ""
    echo "--- Sanity checks ---"

    # 1. Video duration
    OUT_VID_DUR=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=duration \
        -of default=noprint_wrappers=1:nokey=1 \
        "$MP4_FILE" 2>/dev/null || echo 0)
    # Fall back to container duration if stream duration is absent
    if [[ -z "$OUT_VID_DUR" || "$OUT_VID_DUR" == "N/A" ]]; then
        OUT_VID_DUR=$(ffprobe -v error \
            -show_entries format=duration \
            -of default=noprint_wrappers=1:nokey=1 \
            "$MP4_FILE" 2>/dev/null || echo 0)
    fi
    # The same guard the audio check below already applies, and for the same
    # reason. The container fallback above can itself yield "" or "N/A", and
    # once these values are passed with `awk -v` rather than interpolated, an
    # unreadable duration is a strnum worth 0 instead of a malformed program:
    # 0 - 0 is 0.0, which is <= 2.0, and the check reported
    # "[OK] Video duration matches source within tolerance" having compared
    # nothing at all. An unavailable duration is skipped and said to be
    # skipped; it is never delivered as a pass.
    if [[ -n "$DURATION_SEC" && "$DURATION_SEC" != "N/A" && \
          -n "$OUT_VID_DUR" && "$OUT_VID_DUR" != "N/A" ]]; then
        # Two output frames: the deinterlacer may add or drop one at each end.
        VID_DUR_TOL=$(awk -v fps="$OUTPUT_FPS" 'BEGIN { printf "%.6f", 2 / fps }')
        VID_DUR_DIFF=$(awk -v duration_sec="$DURATION_SEC" -v out_vid_dur="$OUT_VID_DUR" 'BEGIN { d=duration_sec - out_vid_dur; \
            if (d<0) d=-d; printf "%.3f", d }')
        VID_DUR_OK=$(awk -v d="$VID_DUR_DIFF" -v t="$VID_DUR_TOL" 'BEGIN { print (d <= t) ? "yes" : "no" }')
        printf "  Video duration  source:  %10.3fs\n" "$DURATION_SEC"
        printf "  Video duration  output:  %10.3fs\n" "$OUT_VID_DUR"
        printf "  Video duration  delta:   %10.3fs  (tolerance %.3fs = 2 frames at %s fps)\n" "$VID_DUR_DIFF" "$VID_DUR_TOL" "$OUTPUT_FPS"
        if [[ "$VID_DUR_OK" == "yes" ]]; then
            echo "  [OK] Video duration matches source within tolerance."
        else
            echo "  [FAIL] Video duration differs from source by ${VID_DUR_DIFF}s (more than 2 frames)."
            echo "         Verify playback before distributing."
            SANITY_PASS=false
        fi
    else
        echo "  [----] Video duration check skipped (duration unavailable)."
        echo "         This is not a pass -- the output duration is unverified."
        SANITY_PASS=false
    fi

    # 2. Audio against picture, each held to one output picture
    # (lib/av_sync_check.py): the programme audio starts with the first
    # presented frame, the container discards the delay the audio carries,
    # and the audio ends where the source's does, measured from that frame --
    # trimmed, padded or left alone, the source's last sample keeps its
    # distance from it. The source side reads the stream selected via
    # --audio-stream; the output only ever carries that one stream, as a:0.
    AV_SYNC_ARGS=(--video-origin "$VIDEO_ORIGIN" --audio encoded --source-stream "$AUDIO_STREAM")
    [[ "$AUDIO_CMD" != "-c:a copy" ]] || AV_SYNC_ARGS[3]=copied
    [[ -z "$FFLAGS" ]] || AV_SYNC_ARGS+=(--genpts)
    if python3 "$RUN_LIB_DIR/av_sync_check.py" "${AV_SYNC_ARGS[@]}" -- "$MP4_FILE" "$INPUT_VIDEO" 2>&1 \
            | sed 's/^/  /'; then
        echo "  [OK] Audio keeps to the picture: it starts with the first presented frame and ends where the source's does."
    else
        echo "  [FAIL] Audio does not keep to the picture (above)."
        echo "         Verify audio sync before distributing."
        SANITY_PASS=false
    fi

    if [[ "$SANITY_PASS" == true ]]; then
        echo ""
        echo "  Duration checks passed."
    fi
fi

# ==============================================================================
# MKV production
#
# mkvmerge remuxes the finished MP4 -- no re-encode, near-instant.
# No chapters here either; run dvd_add_chapters.sh against either output
# afterward if you want chapters.
# ==============================================================================
if [[ "$OUTPUT_MODE" != "mp4only" ]]; then
    echo ""
    echo "--- Producing MKV (mkvmerge remux, no re-encode) ---"
    echo "  Candidate: $MKV_FILE"
    mkvmerge -o "$MKV_FILE" $MKVMERGE_FIELD_ORDER "$MP4_FILE"
    echo "  Size: $(du -h "$MKV_FILE" | cut -f1)"

    # The remux is a deliverable of its own, so its audio is checked as the
    # MP4's was. mkvmerge writes no AAC delay; it starts the picture that much
    # later instead, which keeps the programme sound with the picture.
    if [[ "$TEST_MODE" != true ]]; then
        echo ""
        echo "--- MKV audio check ---"
        if python3 "$RUN_LIB_DIR/av_sync_check.py" "${AV_SYNC_ARGS[@]}" -- "$MKV_FILE" "$INPUT_VIDEO" 2>&1 \
                | sed 's/^/  /'; then
            echo "  [OK] The MKV's audio keeps to the picture."
        else
            echo "  [FAIL] The MKV's audio does not keep to the picture (above)."
            echo "         Verify audio sync before distributing."
            SANITY_PASS=false
        fi
    fi

    # Field order check — must run after mkvmerge has written the MKV
    # with --field-order so the track header is present to probe.
    # Uses mkvinfo to read the MKV container FieldOrder element directly,
    # since ffprobe reads the H.264 bitstream interlaced flag instead which
    # reflects how x264 encoded the frames (progressively), not the container
    # signalling that tells players to deinterlace at playback time.
    if [[ "$TEST_MODE" != true && -n "$FIELD_ORDER_CMD" ]]; then
        echo ""
        echo "--- Field order check ---"
        EXPECTED_FIELD_ORDER_VAL="6"   # mkvinfo value for BFF
        EXPECTED_FIELD_ORDER_DESC="bottom field displayed first, bottom field stored first"
        if [[ "$PARITY" == "0" ]]; then
            EXPECTED_FIELD_ORDER_VAL="1"
            EXPECTED_FIELD_ORDER_DESC="top field displayed first, top field stored first"
        fi
        OUT_FIELD_ORDER_LINE=$(mkvinfo "$MKV_FILE" 2>/dev/null | grep "Field order:" || true)
        OUT_FIELD_ORDER_VAL=$(echo "$OUT_FIELD_ORDER_LINE" | grep -oP 'Field order: \K[0-9]+' || true)
        echo "  Expected: $EXPECTED_FIELD_ORDER_VAL ($EXPECTED_FIELD_ORDER_DESC)"
        if [[ -n "$OUT_FIELD_ORDER_VAL" ]]; then
            echo "  Output:   $OUT_FIELD_ORDER_VAL  ($(echo "$OUT_FIELD_ORDER_LINE" | sed 's/.*Field order: //'))"
            if [[ "$OUT_FIELD_ORDER_VAL" == "$EXPECTED_FIELD_ORDER_VAL" ]]; then
                echo "  [OK] Field order metadata is correct."
                OUT_FIELD_ORDER="$EXPECTED_FIELD_ORDER_VAL"  # for log
            else
                echo "  [WARN] Field order is $OUT_FIELD_ORDER_VAL, expected $EXPECTED_FIELD_ORDER_VAL."
                echo "         Consumer devices may not auto-deinterlace correctly."
                SANITY_PASS=false
                OUT_FIELD_ORDER="$OUT_FIELD_ORDER_VAL"  # for log
            fi
        else
            echo "  [WARN] No Field order element found in MKV track header."
            echo "         Consumer devices may not auto-deinterlace correctly."
            SANITY_PASS=false
            OUT_FIELD_ORDER="missing"  # for log
        fi
    fi
fi

# ==============================================================================
# Integrity verification (optional)
# ==============================================================================
# Collect xxhash values if available (used in both terminal summary and log)
MP4_HASH=""; MKV_HASH=""
if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo ""
    echo "--- Integrity verification (XXH64) ---"
    if [[ "$OUTPUT_MODE" != "mkvonly" && -f "$MP4_FILE" ]]; then
        MP4_HASH=$(xxhsum -H64 "$MP4_FILE" | awk '{print $1}')
        echo "  XXH64: $MP4_HASH  $(basename "$MP4_FILE")"
    fi
    if [[ "$OUTPUT_MODE" != "mp4only" && -f "$MKV_FILE" ]]; then
        MKV_HASH=$(xxhsum -H64 "$MKV_FILE" | awk '{print $1}')
        echo "  XXH64: $MKV_HASH  $(basename "$MKV_FILE")"
    fi
fi

# All candidates have been encoded and checked before replacing anything.
# No-clobber rename protects a destination created during the encode. With
# --force, rename replaces the old file atomically instead.
publish_output() {
    local candidate=$1 destination=$2
    chmod 0644 -- "$candidate" || return 1
    if $FORCE_OUTPUT; then
        mv -fT -- "$candidate" "$destination" || return 1
    else
        mv -nT -- "$candidate" "$destination" || return 1
        if [[ -e "$candidate" ]]; then
            printf '[ERROR] Could not publish output; destination may have appeared during encoding: %s\n' "$destination" >&2
            return 1
        fi
    fi
    PRODUCED_OUTPUTS+=("$destination")
}
if [[ "$SANITY_PASS" == true ]]; then
    check_output_paths || exit 1
    if [[ "$OUTPUT_MODE" != "mkvonly" ]]; then
        publish_output "$MP4_FILE" "$FINAL_MP4_FILE" || exit 1
    fi
    if [[ "$OUTPUT_MODE" != "mp4only" ]]; then
        publish_output "$MKV_FILE" "$FINAL_MKV_FILE" || exit 1
    fi
    MP4_FILE="$FINAL_MP4_FILE"
    MKV_FILE="$FINAL_MKV_FILE"
else
    # Retain completed but unverified candidates under this run, not over an
    # existing chaptered deliverable. Interrupted encodes are cleaned up.
    if [[ "$OUTPUT_MODE" != "mkvonly" ]]; then
        unverified="$RUN_DIR/videos/$(basename -- "$FINAL_MP4_FILE").unverified"
        chmod 0644 -- "$MP4_FILE"
        mv -fT -- "$MP4_FILE" "$unverified"
        MP4_FILE="$unverified"
    fi
    if [[ "$OUTPUT_MODE" != "mp4only" ]]; then
        unverified="$RUN_DIR/videos/$(basename -- "$FINAL_MKV_FILE").unverified"
        chmod 0644 -- "$MKV_FILE"
        mv -fT -- "$MKV_FILE" "$unverified"
        MKV_FILE="$unverified"
    fi
fi

# Remove the private intermediate MP4 in MKV-only mode before finalising the
# manifest: run_manifest_finish discovers every file below the run's videos/.
rm -rf -- "$STAGE_DIR"
STAGE_DIR=""

echo ""
echo "========================================="
echo "  Encode complete"
echo "========================================="
if [[ "$OUTPUT_MODE" != "mkvonly" && -f "$MP4_FILE" ]]; then
    echo "  MP4: $MP4_FILE  ($(du -h "$MP4_FILE" | cut -f1))"
fi
if [[ "$OUTPUT_MODE" != "mp4only" && -f "$MKV_FILE" ]]; then
    echo "  MKV: $MKV_FILE  ($(du -h "$MKV_FILE" | cut -f1))"
fi
echo ""
if [[ "$SANITY_PASS" == true ]]; then
    echo "  All sanity checks passed."
else
    echo "  [FAIL] One or more sanity checks failed -- review the checks above."
    echo "         The outputs are kept for inspection; this run exits 1."
fi
echo ""
# Pre-compute output file sizes for the log (avoids set -e failures with
# filenames containing spaces inside the {} heredoc subshells).
MP4_SIZE_H=""; MP4_SIZE_B=""; MKV_SIZE_H=""; MKV_SIZE_B=""
# Ensure field order log variables are defined even when FIELD_ORDER_CMD is empty
: "${EXPECTED_FIELD_ORDER_VAL:=}"
: "${OUT_FIELD_ORDER:=}"
if [[ "$OUTPUT_MODE" != "mkvonly" && -f "$MP4_FILE" ]]; then
    MP4_SIZE_H=$(du -h "$MP4_FILE" | cut -f1)
    MP4_SIZE_B=$(du -b "$MP4_FILE" | cut -f1)
fi
if [[ "$OUTPUT_MODE" != "mp4only" && -f "$MKV_FILE" ]]; then
    MKV_SIZE_H=$(du -h "$MKV_FILE" | cut -f1)
    MKV_SIZE_B=$(du -b "$MKV_FILE" | cut -f1)
fi

# ==============================================================================
# Run log
#
# Written to <output_stem>_enhance.log alongside the output files so that
# provenance is self-contained with the encoded video.  Records every
# parameter that affects output quality so the encode can be reproduced or
# compared later.  Appends rather than overwrites so --test runs followed by
# a full run accumulate in one file.
# ==============================================================================
{
    echo "=================================================="
    echo "  dvd_transcode.sh run log"
    echo "=================================================="
    if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
        echo "  !!!! WARNING: SOURCE CORRUPTION DETECTED -- SEE BELOW !!!!"
        echo "=================================================="
    fi
    echo "  Script version : $SCRIPT_VERSION"
    echo "  Run date       : $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "  Host           : $(hostname)"
    echo "--------------------------------------------------"
    echo "  Source"
    echo "    File         : $INPUT_VIDEO"
    echo "    Codec        : $SOURCE_CODEC"
    echo "    Resolution   : ${SRC_WIDTH}x${SRC_HEIGHT}  pixel fmt: ${PIX_FMT:-unknown}"
    echo "    FPS          : $STREAM_FPS ($SOURCE_FPS_FLOAT)"
    echo "    Duration     : ${DURATION_SEC}s"
    echo "    Bitrate      : ${SRC_BITRATE_MBPS} Mbps"
    echo "    Audio        : ${AUDIO_FORMAT:-unknown}"
    echo "    Audio stream : $AUDIO_STREAM (0-based; source had $AUDIO_STREAM_COUNT audio stream(s))"
    echo "    Field order  : $FIELD_ORDER"
    if [[ -n "$FFLAGS" ]]; then
        echo "    PTS repair   : enabled (+genpts -- broken/missing stream timestamps)"
    fi
    echo "--------------------------------------------------"
    echo "  Encode parameters"
    if [[ "$PROFILE" == "none" ]]; then
        echo "    Profile      : $PROFILE  (transparent transcode)"
    else
        echo "    Profile      : $PROFILE  ($FPS_VARIANT)"
    fi
    echo "    Output FPS   : $OUTPUT_FPS_LABEL"
    echo "    Filter chain : $FILTER_CHAIN"
    echo "    Deinterlace  : $DEINT_DESC"
    if [[ -n "$INTERLACED_ENCODE_CMD" ]]; then
        echo "    x264 interlace: $INTERLACED_ENCODE_CMD / $MKVMERGE_FIELD_ORDER (MKV track header)"
    fi
    if [[ "$PROFILE" == "none" && "$DEINTERLACE" == true ]]; then
        echo "    Deinterlace  : bwdif mode=${BWDIF_MODE} progressive output"
    elif [[ "$PROFILE" == "none" && "$DEINTERLACE" == false ]]; then
        echo "    Deinterlace  : disabled by --interlaced"
    fi
    echo "    Scale        : $SCALE_LABEL"
    echo "    Bottom mask  : ${MASK_PIXELS}px"
    echo "    DAR          : ${DAR:-not set}  ($DAR_SOURCE)"
    echo "    Sharpen      : $SHARPEN_LABEL"
    echo "    CRF          : $CRF"
    echo "    Preset       : $PRESET"
    echo "    Threads      : 0 (libx264 auto)"
    echo "    Audio out    : $AUDIO_PLAN"
    if [[ "$TEST_MODE" == true ]]; then
        echo "    Mode         : TEST (30s clip only)"
    fi
    echo "--------------------------------------------------"
    echo "  Output"
    if [[ "$OUTPUT_MODE" != "mkvonly" && -f "$MP4_FILE" ]]; then
        echo "    MP4          : $MP4_FILE"
        echo "    MP4 size     : $MP4_SIZE_H  ($MP4_SIZE_B bytes)"
        if [[ -n "$MP4_HASH" ]]; then
            echo "    MP4 XXH64    : $MP4_HASH"
        fi
    fi
    if [[ "$OUTPUT_MODE" != "mp4only" && -f "$MKV_FILE" ]]; then
        echo "    MKV          : $MKV_FILE"
        echo "    MKV size     : $MKV_SIZE_H  ($MKV_SIZE_B bytes)"
        if [[ -n "$MKV_HASH" ]]; then
            echo "    MKV XXH64    : $MKV_HASH"
        fi
    fi
    echo "--------------------------------------------------"
    echo "  Sanity checks"
    if [[ "$TEST_MODE" == true ]]; then
        echo "    Skipped      : test mode (30s clip)"
    else
        echo "    Video dur    : source=${DURATION_SEC}s  output=${OUT_VID_DUR}s  delta=${VID_DUR_DIFF}s  $([ "$VID_DUR_OK" = yes ] && echo '[OK]' || echo '[WARN]')"
        if [[ -n "${EXPECTED_AUD_END:-}" ]]; then
            echo "    Audio start  : output=${OUT_AUD_START}s  (first presented frame = 0)  $([ "$AUD_START_OK" = yes ] && echo '[OK]' || echo '[WARN]')"
            echo "    Audio end    : output=${OUT_AUD_END}s  expected=${EXPECTED_AUD_END}s  delta=${AUD_END_DIFF}s  $([ "$AUD_END_OK" = yes ] && echo '[OK]' || echo '[WARN]')"
        else
            echo "    Audio place. : skipped (packet timestamps unavailable)"
        fi
        if [[ -n "$FIELD_ORDER_CMD" ]]; then
            echo "    Field order  : expected=${EXPECTED_FIELD_ORDER_VAL}  output=${OUT_FIELD_ORDER}  $([ "$OUT_FIELD_ORDER" = "$EXPECTED_FIELD_ORDER_VAL" ] && echo '[OK]' || echo '[WARN]')"
        fi
        if [[ "$SANITY_PASS" == true ]]; then
            echo "    Result       : all checks passed"
        else
            echo "    Result       : one or more checks failed -- review warnings above"
        fi
    fi
    if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
        echo "--------------------------------------------------"
        echo "  !! SOURCE CORRUPTION DETECTED during encode !!"
        echo "     ffmpeg reported timestamp/decode errors -- content and"
        echo "     chapter positions after the affected point may be wrong."
        if [[ -n "$SOURCE_CORRUPTION_LOG" ]]; then
            echo "     Full ffmpeg log: $SOURCE_CORRUPTION_LOG"
        fi
        echo "     See dvd_remove_segment.sh to cut out a foreign-content splice."
    fi
    echo "=================================================="
    echo ""
} >> "$LOG_FILE"

echo "  Log: $LOG_FILE"
echo ""
if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
    print_corruption_warning
fi

for produced in "${PRODUCED_OUTPUTS[@]}"; do
    run_manifest_append "$RUN_DIR" videos "$(run_json_string "$produced")" || exit 1
done
# A failed sanity check is a failed run, whatever was written: the manifest
# stays unfinished and the exit status says so, instead of a warning scrolling
# past above a "Done".
[[ "$SANITY_PASS" == true ]] || exit 1
run_manifest_finish "$RUN_DIR" || exit 1

} # end main
# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
