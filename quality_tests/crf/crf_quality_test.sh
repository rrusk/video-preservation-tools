#!/usr/bin/env bash
# Extract an optional lossless test segment, generate several distribution CRF
# outputs, and compare them by exact frame ordinal with VMAF, PSNR, and SSIM.

{
main() {
set -euo pipefail

VERSION="1.0.0"
ORIGINAL_ARGS=("$@")

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }
abspath() { printf '%s\n' "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
usage() { cat <<'EOF'
Usage: crf_quality_test.sh VIDEO [OPTIONS]

Options:
  --start TIME          Extract a segment beginning at TIME.
  --duration SECONDS    Segment length (default: 30 with --start).
  --crfs LIST           Comma-separated CRFs (default: 16,18,20,23).
  --mask PIXELS         Bottom mask before encoding (default: 0; 8 covers an
                        analog tape's head-switching noise).
  --preset NAME         x264 preset for test encodes (default: slow).
  --output-dir DIR      Test workspace (default: preservation work directory).
  --ffmpeg PATH         VMAF FFmpeg executable or installation directory.
  -h, --help            Show help.
  -V, --version         Show the version and exit.

Without --start, VIDEO is treated as an already-extracted test clip.
EOF
}

START=""; DURATION=""; CRFS="16,18,20,23"
MASK=0; PRESET=slow; OUTPUT_DIR=""
FFMPEG=${FFMPEG_VMAF:-ffmpeg}
INPUT=""
while (( $# )); do
    case "$1" in
        --start|--duration|--crfs|--mask|--preset|--output-dir|--ffmpeg)
            (( $# >= 2 )) || die "$1 requires a value"
            case "$1" in
                --start) START=$2;; --duration) DURATION=$2;; --crfs) CRFS=$2;;
                --mask) MASK=$2;; --preset) PRESET=$2;;
                --output-dir) OUTPUT_DIR=$2;; --ffmpeg) FFMPEG=$2;;
            esac; shift 2;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0;;
        -*) usage_error "unknown option: $1";;
        *) [[ -z "$INPUT" ]] || die "unexpected argument: $1"; INPUT=$1; shift;;
    esac
done
[[ -n "$INPUT" && -f "$INPUT" ]] || die "input video not found: ${INPUT:-missing}"
INPUT=$(abspath "$INPUT")
[[ "$CRFS" =~ ^[0-9]+(,[0-9]+)*$ ]] || die "--crfs must be comma-separated integers"
[[ "$MASK" =~ ^[0-9]+$ ]] || die "--mask must be a non-negative integer"
[[ -z "$START" || -z "$DURATION" || "$DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "invalid --duration"
[[ -z "$START" || -n "$DURATION" ]] || DURATION=30
if [[ -d "$FFMPEG" ]]; then [[ -x "$FFMPEG/bin/ffmpeg" ]] && FFMPEG="$FFMPEG/bin/ffmpeg" || FFMPEG="$FFMPEG/ffmpeg"; fi
if [[ "$FFMPEG" != */* ]]; then FFMPEG=$(command -v "$FFMPEG" || true); fi
[[ -x "$FFMPEG" ]] || die "FFmpeg not found: $FFMPEG"
FFPROBE=$(dirname "$FFMPEG")/ffprobe
[[ -x "$FFPROBE" ]] || die "matching ffprobe not found: $FFPROBE"
"$FFMPEG" -hide_banner -filters 2>/dev/null | grep -E '[[:space:]]libvmaf[[:space:]]' >/dev/null || die "selected FFmpeg lacks libvmaf"

CODEC=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$INPUT")
FIELD=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=field_order -of default=nw=1:nk=1 "$INPUT")
STAMP=$(date +%Y%m%d_%H%M%S)
STEM=$(basename "${INPUT%.*}")
SAFE_START=${START//[:.]/-}
# shellcheck source=../../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
RUN_DIR="$(run_root "$PRESERVATION_ROOT")/$(run_make_id "crf-${STEM}")"
OUTPUT_DIR=${OUTPUT_DIR:-$RUN_DIR/artifacts}
[[ ! -e "$OUTPUT_DIR" ]] || die "output directory already exists: $OUTPUT_DIR"
run_create "$RUN_DIR" >/dev/null || exit 1
run_manifest_init "$RUN_DIR" quality "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$INPUT")" || exit 1
run_record_artifact "$RUN_DIR" "$OUTPUT_DIR" || exit 1
run_begin_log "$RUN_DIR" || exit 1
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd)
{
    printf 'key\tvalue\n'
    printf 'input\t%s\nstart\t%s\nduration\t%s\nmask\t%s\npreset\t%s\nffmpeg\t%s\n' \
        "$INPUT" "${START:-clip}" "${DURATION:-full-clip}" "$MASK" "$PRESET" "$FFMPEG"
} > "$OUTPUT_DIR/run_metadata.tsv"

TEST_INPUT=$INPUT
if [[ -n "$START" ]]; then
    TEST_INPUT=$OUTPUT_DIR/source_segment.mkv
    printf 'Extracting lossless segment at %s for %ss...\n' "$START" "$DURATION"
    AUDIO_COUNT=$("$FFPROBE" -v error -select_streams a -show_entries stream=index -of default=nw=1:nk=1 "$INPUT" | wc -l)
    EXTRACT_AUDIO=()
    if (( AUDIO_COUNT > 0 )); then
        EXTRACT_AUDIO=(-map 0:a:0 -af asetpts=PTS-STARTPTS -c:a pcm_s16le)
    fi
    "$FFMPEG" -hide_banner -loglevel warning -stats -y -ss "$START" -i "$INPUT" -t "$DURATION" \
        -map 0:v:0 "${EXTRACT_AUDIO[@]}" -map_metadata -1 -vf setpts=PTS-STARTPTS \
        -c:v ffv1 -level 3 -g 1 -fps_mode passthrough "$TEST_INPUT"
fi

probe() {
    local f=$1 raw n d a b r g
    P_W=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=width -of default=nw=1:nk=1 "$f")
    P_H=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=height -of default=nw=1:nk=1 "$f")
    raw=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$f")
    P_N=$("$FFPROBE" -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$f")
    [[ "$raw" =~ ^[0-9]+/[1-9][0-9]*$ && "$P_N" =~ ^[0-9]+$ ]] || die "cannot probe frame contract: $f"
    n=${raw%/*}; d=${raw#*/}; a=$n; b=$d
    while (( b )); do r=$((a%b)); a=$b; b=$r; done; g=$a
    P_RATE=$((n/g))/$((d/g))

}

DEINT=""
case "$CODEC:$FIELD" in
    dvvideo:*|*:bb|*:bt) DEINT="format=yuv444p,bwdif=mode=1:parity=bff:deint=all,";;
    *:tt|*:tb) DEINT="format=yuv444p,bwdif=mode=1:parity=tff:deint=all,";;
esac

VF="setpts=PTS-STARTPTS,${DEINT}"
(( MASK == 0 )) || VF+="drawbox=y=ih-${MASK}:h=${MASK}:color=black:t=fill,"
VF+="format=yuv420p"
REFERENCE=$OUTPUT_DIR/lossless_distribution_reference.mkv
"$FFMPEG" -hide_banner -loglevel warning -stats -y -i "$TEST_INPUT" -map 0:v:0 -map_metadata -1 -an -vf "$VF" \
    -c:v ffv1 -level 3 -g 1 -fps_mode passthrough "$REFERENCE"

IFS=, read -r -a CRF_VALUES <<<"$CRFS"
declare -A RESULT=()
for crf in "${CRF_VALUES[@]}"; do
    (( crf >= 0 && crf <= 51 )) || die "CRF out of range: $crf"
    CRF_DIR=$OUTPUT_DIR/crf$crf; mkdir -p "$CRF_DIR"
    RESULT[$crf]=$CRF_DIR/distribution.mp4
    # setparams labels the pictures SMPTE 170M without changing them, so each
    # encode is measured against the same pixels as the reference. ffmpeg's
    # output -colorspace would convert the picture to that matrix instead, and
    # its -color_primaries and -color_trc are not written by libx264.
    "$FFMPEG" -hide_banner -loglevel warning -stats -y -i "$TEST_INPUT" -map 0:v:0 -map_metadata -1 -an \
        -vf "$VF,setparams=color_primaries=smpte170m:color_trc=smpte170m:colorspace=smpte170m" \
        -c:v libx264 -preset "$PRESET" -crf "$crf" -pix_fmt yuv420p \
        -movflags +faststart -fps_mode passthrough "${RESULT[$crf]}"
done

probe "$REFERENCE"; R_W=$P_W; R_H=$P_H; R_RATE=$P_RATE; R_N=$P_N
printf '\n%-6s %-10s %-11s %-10s %-12s\n' CRF VMAF 'PSNR(dB)' SSIM Bytes
printf '%-6s %-10s %-11s %-10s %-12s\n' --- ---- -------- ---- -----
REPORT=$OUTPUT_DIR/results.tsv
printf 'crf\tvmaf\tpsnr_db\tssim\tbytes\tfile\n' > "$REPORT"
for crf in "${CRF_VALUES[@]}"; do
    target=${RESULT[$crf]}; probe "$target"
    [[ "$P_W:$P_H:$P_RATE:$P_N" == "$R_W:$R_H:$R_RATE:$R_N" ]] || die "frame contract mismatch for CRF $crf: reference $R_W x $R_H $R_RATE $R_N frames; target $P_W x $P_H $P_RATE $P_N"
    metrics=$("$FFMPEG" -hide_banner -i "$target" -i "$REFERENCE" -filter_complex \
        "[0:v]setpts=N/(${R_RATE}*TB),split=3[tv0][tp0][ts0];[1:v]setpts=N/(${R_RATE}*TB),split=3[rv0][rp0][rs0];[tv0]format=yuv420p[tv];[rv0]format=yuv420p[rv];[tp0]format=yuv444p[tp];[rp0]format=yuv444p[rp];[ts0]format=yuv444p[ts];[rs0]format=yuv444p[rs];[tp][rp]psnr=shortest=1[p];[p]nullsink;[ts][rs]ssim=shortest=1[s];[s]nullsink;[tv][rv]libvmaf=shortest=1[v]" \
        -map '[v]' -an -f null - 2>&1)
    vmaf=$(grep -oP 'VMAF score: \K[0-9.]+' <<<"$metrics" | tail -1)
    psnr=$(grep -oP 'PSNR.*average:\K(?:[0-9.]+|inf)' <<<"$metrics" | tail -1)
    ssim=$(grep -oP 'SSIM.*All:\K(?:[0-9.]+|inf)' <<<"$metrics" | tail -1)
    [[ -n "$vmaf" && -n "$psnr" && -n "$ssim" ]] || die "metric extraction failed for CRF $crf"
    bytes=$(stat -c %s "$target")
    printf '%-6s %-10s %-11s %-10s %-12s\n' "$crf" "$vmaf" "$psnr" "$ssim" "$bytes"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$crf" "$vmaf" "$psnr" "$ssim" "$bytes" "$target" >> "$REPORT"
done
printf '\nResults: %s\nReference: %s (%sx%s, %s fps, %s frames)\n' "$OUTPUT_DIR" "$REFERENCE" "$R_W" "$R_H" "$R_RATE" "$R_N"

run_manifest_finish "$RUN_DIR" || exit 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
