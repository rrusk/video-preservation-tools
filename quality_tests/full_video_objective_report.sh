#!/usr/bin/env bash
# Measure complete Hi8 distribution encodes against the equivalently processed
# DV source and retain machine-readable libvmaf data plus an HTML summary.

{
main() {
set -euo pipefail

VERSION="1.0.0"
ORIGINAL_ARGS=("$@")

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}
abspath() { printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")"; }
tsv_value() {
    local file=$1 key=$2
    awk -F '\t' -v key="$key" '$1 == key { print substr($0, length($1) + 2); found=1; exit } END { if (!found) exit 1 }' \
        "$file"
}

usage() { cat <<'EOF'
Usage: full_video_objective_report.sh [OPTIONS] SOURCE_DV ENCODED...

Description:
  Measures one or more complete Hi8 distribution encodes against SOURCE_DV.
  The source is processed in memory with the current field-rate hi8dv
  chain, including the bottom mask, before VMAF, SSIM, and PSNR measurement.
  Each libvmaf JSON log is retained and a static HTML report is generated.
  A separate reference-only pass ranks sustained spatial detail while excluding
  dark windows whose mean studio-range luma is below 55.

Arguments:
  SOURCE_DV             Original interlaced Hi8 DV capture.
  ENCODED               One or more 59.94p outputs made from SOURCE_DV.

Options:
  --output-dir DIR      Report directory. By default, create a timestamped
                        directory under ~/VideoPreservation/non-ai.
  --mask PIXELS         Bottom mask applied to the reference (default: 8).
  --parity NAME         Source field order: bff or tff (default: bff).
  --ffmpeg PATH         VMAF FFmpeg executable or installation directory
                        (default: FFMPEG_VMAF, then /opt/ffmpeg-vmaf/.../ffmpeg,
                        then ffmpeg on PATH).
  --resume              Reuse complete JSON measurements in --output-dir.
  --render-only DIR     Regenerate DIR/report.html entirely from its retained
                        metadata, manifest, JSON, and detail TSV. Performs no
                        video probes, packet counts, decoding, or measurement.
  -h, --help            Show help.
  -V, --version         Show the version and exit.

Examples:
  ./full_video_objective_report.sh source.dv crf20.mp4 crf23.mp4

  ./full_video_objective_report.sh --output-dir "$HOME/VideoPreservation/non-ai/vacation-crf" \
      /captures/vacation.dv /outputs/vacation-crf20.mp4 /outputs/vacation-crf23.mp4

  ./full_video_objective_report.sh --resume --output-dir REPORT_DIR \
      /captures/vacation.dv /outputs/vacation-crf20.mp4 /outputs/vacation-crf23.mp4

  ./full_video_objective_report.sh --render-only REPORT_DIR

Dependencies:
  Bash, FFmpeg with libvmaf, matching ffprobe, and Python 3.
EOF
}

# The hi8dv profile's field-rate chain, as enhance_video.sh applies it. The
# run metadata records it, so --resume reuses only measurements made with
# this chain and --render-only describes the chain that was measured.
REFERENCE_CHAIN="hqdn3d=2:3:2.5:2.5,unsharp=3:3:0.15"
FORMAT_VERSION=2
OUTPUT_DIR=""
MASK=8
PARITY=bff
RESUME=false
RENDER_ONLY=""
FFMPEG=${FFMPEG_VMAF:-}
POSITIONAL=()

while (( $# )); do
    case "$1" in
        --output-dir|--mask|--parity|--ffmpeg|--render-only)
            (( $# >= 2 )) || usage_error "$1 requires a value"
            case "$1" in
                --output-dir) OUTPUT_DIR=$2 ;;
                --mask) MASK=$2 ;;
                --parity) PARITY=$2 ;;
                --ffmpeg) FFMPEG=$2 ;;
                --render-only) RENDER_ONLY=$2 ;;
            esac
            shift 2
            ;;
        --resume) RESUME=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -*) usage_error "unknown option: $1" ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RENDERER=$SCRIPT_DIR/libexec/render_full_video_objective_report.py
DETAIL_ANALYZER=$SCRIPT_DIR/libexec/analyze_full_video_detail.py
[[ -f "$RENDERER" ]] || die "report renderer not found: $RENDERER"

if [[ -n "$RENDER_ONLY" ]]; then
    (( ${#POSITIONAL[@]} == 0 )) || usage_error "--render-only accepts no video arguments"
    [[ -z "$OUTPUT_DIR" && "$RESUME" == false ]] || \
        usage_error "--render-only cannot be combined with --output-dir or --resume"
    [[ -d "$RENDER_ONLY" ]] || die "report directory not found: $RENDER_ONLY"
    command -v python3 >/dev/null || die "Python 3 not found"
    OUTPUT_DIR=$(cd "$RENDER_ONLY" && pwd)
    RUN_METADATA=$OUTPUT_DIR/run_metadata.tsv
    MANIFEST=$OUTPUT_DIR/measurements.tsv
    DETAIL_DATA=$OUTPUT_DIR/detail_activity.tsv
    [[ -f "$RUN_METADATA" ]] || die "run metadata not found: $RUN_METADATA"
    [[ -f "$MANIFEST" ]] || die "measurement manifest not found: $MANIFEST"
    [[ -s "$DETAIL_DATA" ]] || die "detail analysis not found: $DETAIL_DATA"
    format=$(tsv_value "$RUN_METADATA" format_version) || format=missing
    [[ "$format" == "$FORMAT_VERSION" ]] || \
        die "run metadata is format ${format}, not ${FORMAT_VERSION}; measure again into a new directory"
    REFERENCE_CHAIN=$(tsv_value "$RUN_METADATA" reference_chain) || die "reference chain missing from run metadata"
    SOURCE=$(tsv_value "$RUN_METADATA" source) || die "source missing from run metadata"
    SOURCE_W=$(tsv_value "$RUN_METADATA" source_width) || die "source width missing from run metadata"
    SOURCE_H=$(tsv_value "$RUN_METADATA" source_height) || die "source height missing from run metadata"
    MASK=$(tsv_value "$RUN_METADATA" mask) || die "mask missing from run metadata"
    PARITY=$(tsv_value "$RUN_METADATA" parity) || die "parity missing from run metadata"
    TARGET_RATE=$(tsv_value "$RUN_METADATA" target_rate) || die "target rate missing from run metadata"
    FFMPEG=$(tsv_value "$RUN_METADATA" ffmpeg) || die "FFmpeg missing from run metadata"
    printf '[INFO] Rendering from retained measurements; video probing and measurement skipped.\n'
    python3 "$RENDERER" --source "$SOURCE" --manifest "$MANIFEST" \
        --output "$OUTPUT_DIR/report.html" --mask "$MASK" --parity "$PARITY" \
        --source-width "$SOURCE_W" --source-height "$SOURCE_H" --ffmpeg "$FFMPEG" \
        --rate "$TARGET_RATE" --detail-data "$DETAIL_DATA" --detail-rate 2 --chain "$REFERENCE_CHAIN"
    chmod 0644 "$OUTPUT_DIR/report.html" "$OUTPUT_DIR/review_sections.tsv"
    printf '[INFO] Complete HTML report: %s\n' "$OUTPUT_DIR/report.html"
    exit 0
fi

(( ${#POSITIONAL[@]} >= 2 )) || usage_error "SOURCE_DV and at least one ENCODED file are required"
[[ "$MASK" =~ ^[0-9]+$ ]] || usage_error "--mask must be a non-negative integer"
[[ "$PARITY" == bff || "$PARITY" == tff ]] || usage_error "--parity must be bff or tff"

SOURCE=${POSITIONAL[0]}
CANDIDATES=("${POSITIONAL[@]:1}")
[[ -f "$SOURCE" ]] || die "source not found: $SOURCE"
SOURCE=$(abspath "$SOURCE")
for i in "${!CANDIDATES[@]}"; do
    [[ -f "${CANDIDATES[$i]}" ]] || die "encoded file not found: ${CANDIDATES[$i]}"
    CANDIDATES[$i]=$(abspath "${CANDIDATES[$i]}")
done

if [[ -z "$FFMPEG" ]]; then
    SITE_FFMPEG=/opt/ffmpeg-vmaf/ffmpeg-n7.1-latest-linux64-gpl-7.1/bin/ffmpeg
    if [[ -x "$SITE_FFMPEG" ]]; then FFMPEG=$SITE_FFMPEG; else FFMPEG=ffmpeg; fi
fi
if [[ -d "$FFMPEG" ]]; then
    if [[ -x "$FFMPEG/bin/ffmpeg" ]]; then FFMPEG=$FFMPEG/bin/ffmpeg; else FFMPEG=$FFMPEG/ffmpeg; fi
fi
if [[ "$FFMPEG" != */* ]]; then FFMPEG=$(command -v "$FFMPEG" || true); fi
[[ -x "$FFMPEG" ]] || die "FFmpeg not found: ${FFMPEG:-missing}"
FFPROBE=$(dirname "$FFMPEG")/ffprobe
[[ -x "$FFPROBE" ]] || die "matching ffprobe not found: $FFPROBE"
command -v python3 >/dev/null || die "Python 3 not found"
FILTER_LIST=$("$FFMPEG" -hide_banner -filters 2>/dev/null) || \
    die "could not query filters from selected FFmpeg: $FFMPEG"
[[ "$FILTER_LIST" =~ [[:space:]]libvmaf[[:space:]] ]] || \
    die "selected FFmpeg lacks libvmaf: $FFMPEG"

SOURCE_CODEC=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$SOURCE")
[[ "$SOURCE_CODEC" == dvvideo ]] || die "SOURCE_DV must contain DV video (found: ${SOURCE_CODEC:-unknown})"
SOURCE_W=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=width -of default=nw=1:nk=1 "$SOURCE")
SOURCE_H=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=height -of default=nw=1:nk=1 "$SOURCE")
count_video_frames() {
    local file=$1 declared
    declared=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=nb_frames \
        -of default=nw=1:nk=1 "$file")
    if [[ "$declared" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$declared"
        return
    fi
    printf '[INFO] Container has no frame count; scanning packets: %s\n' "$file" >&2
    "$FFPROBE" -v error -count_packets -select_streams v:0 \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$file"
}

SOURCE_FORMAT=$("$FFPROBE" -v error -show_entries format=format_name -of csv=p=0 "$SOURCE")
SOURCE_SIZE=$(stat -c %s "$SOURCE")
if [[ "$SOURCE_FORMAT" == dv && $((SOURCE_SIZE % 120000)) -eq 0 ]]; then
    # NTSC raw DV uses exactly 120000 bytes per stored interlaced frame.
    SOURCE_FRAMES=$((SOURCE_SIZE / 120000))
else
    SOURCE_FRAMES=$(count_video_frames "$SOURCE")
fi
[[ "$SOURCE_FRAMES" =~ ^[0-9]+$ ]] || die "could not count source frames"
EXPECTED_FRAMES=$((SOURCE_FRAMES * 2))

FIRST=${CANDIDATES[0]}
TARGET_W=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=width -of default=nw=1:nk=1 "$FIRST")
TARGET_H=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=height -of default=nw=1:nk=1 "$FIRST")
TARGET_RATE=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$FIRST")
[[ "$TARGET_RATE" == "60000/1001" ]] || die "encoded files must be 60000/1001 fps (found $TARGET_RATE)"
(( TARGET_W % SOURCE_W == 0 && TARGET_H % SOURCE_H == 0 && TARGET_W / SOURCE_W == TARGET_H / SOURCE_H )) || \
    die "encoded dimensions ${TARGET_W}x${TARGET_H} are not an integer scale of source ${SOURCE_W}x${SOURCE_H}"

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
run_start quality "objective-$(basename "${SOURCE%.*}")" "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$SOURCE" "${CANDIDATES[@]}")" || exit 1
[[ -n $OUTPUT_DIR ]] || OUTPUT_DIR="$RUN_DIR/artifacts"
run_record_artifact "$RUN_DIR" "$OUTPUT_DIR" || exit 1
OUTPUT_EXISTED=false
[[ -e "$OUTPUT_DIR" ]] && OUTPUT_EXISTED=true
if [[ "$OUTPUT_EXISTED" == true && "$RESUME" != true ]]; then
    die "output directory already exists: $OUTPUT_DIR (use a new directory or --resume)"
fi
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd)

[[ -f "$DETAIL_ANALYZER" ]] || die "detail analyzer not found: $DETAIL_ANALYZER"
MANIFEST=$OUTPUT_DIR/measurements.tsv
RUN_METADATA=$OUTPUT_DIR/run_metadata.tsv

metadata_value() {
    local key=$1
    tsv_value "$RUN_METADATA" "$key"
}

if [[ "$OUTPUT_EXISTED" == true && "$RESUME" == true ]]; then
    [[ -f "$RUN_METADATA" ]] || \
        die "cannot resume: run metadata is missing from $OUTPUT_DIR"
    declare -A EXPECTED_METADATA=(
        [format_version]="$FORMAT_VERSION"
        [reference_chain]="$REFERENCE_CHAIN"
        [source]="$SOURCE"
        [source_frames]="$SOURCE_FRAMES"
        [source_width]="$SOURCE_W"
        [source_height]="$SOURCE_H"
        [mask]="$MASK"
        [parity]="$PARITY"
        [target_width]="$TARGET_W"
        [target_height]="$TARGET_H"
        [target_rate]="$TARGET_RATE"
        [ffmpeg]="$FFMPEG"
    )
    for key in "${!EXPECTED_METADATA[@]}"; do
        actual=$(metadata_value "$key" || true)
        [[ "$actual" == "${EXPECTED_METADATA[$key]}" ]] || \
            die "cannot resume: $key is '${actual:-missing}', requested '${EXPECTED_METADATA[$key]}'"
    done
else
    {
        printf 'key\tvalue\n'
        printf 'format_version\t%s\nreference_chain\t%s\n' "$FORMAT_VERSION" "$REFERENCE_CHAIN"
        printf 'source\t%s\nsource_frames\t%s\n' "$SOURCE" "$SOURCE_FRAMES"
        printf 'source_width\t%s\nsource_height\t%s\n' "$SOURCE_W" "$SOURCE_H"
        printf 'mask\t%s\nparity\t%s\n' "$MASK" "$PARITY"
        printf 'target_width\t%s\ntarget_height\t%s\ntarget_rate\t%s\n' \
            "$TARGET_W" "$TARGET_H" "$TARGET_RATE"
        printf 'ffmpeg\t%s\n' "$FFMPEG"
    } > "$RUN_METADATA"
fi
if [[ ! -e "$MANIFEST" || "$RESUME" != true ]]; then
    printf 'label\tencoded\tjson\tbytes\tframes\n' > "$MANIFEST"
fi

printf '[INFO] Source: %s\n' "$SOURCE"
printf '[INFO] Source frames: %s; expected field-rate frames: %s\n' "$SOURCE_FRAMES" "$EXPECTED_FRAMES"
printf '[INFO] Reference chain: bwdif mode=1, hi8dv 60fps, mask=%spx, scale=%sx\n' \
    "$MASK" "$((TARGET_W / SOURCE_W))"
printf '[INFO] Report directory: %s\n' "$OUTPUT_DIR"

for index in "${!CANDIDATES[@]}"; do
    candidate=${CANDIDATES[$index]}
    width=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=width -of default=nw=1:nk=1 "$candidate")
    height=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=height -of default=nw=1:nk=1 "$candidate")
    rate=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$candidate")
    frames=$(count_video_frames "$candidate")
    [[ "$width:$height:$rate" == "$TARGET_W:$TARGET_H:$TARGET_RATE" ]] || \
        die "candidate contract differs from first encoded file: $candidate"
    [[ "$frames" == "$EXPECTED_FRAMES" ]] || \
        die "frame-count mismatch: $candidate has $frames frames; expected $EXPECTED_FRAMES"

    label=$(basename "$candidate")
    json=$OUTPUT_DIR/$(printf '%02d' "$((index + 1))")_metrics.json
    recorded_candidate=$(awk -F '\t' -v json="$json" 'NR > 1 && $3 == json { print $2; exit }' "$MANIFEST")
    json_tail=""
    [[ ! -s "$json" ]] || json_tail=$(tail -c 65536 "$json")
    if [[ "$RESUME" == true && "$recorded_candidate" == "$candidate" && \
          "$json_tail" == *'"pooled_metrics"'* && "$json_tail" == *'"vmaf"'* && \
          "$json_tail" =~ \}[[:space:]]*$ ]]; then
        printf '[INFO] Reusing complete measurement: %s\n' "$json"
    else
        rm -f -- "$json"
        printf '[INFO] Measuring %s (%s of %s)...\n' "$label" "$((index + 1))" "${#CANDIDATES[@]}"
        FILTER="[0:v]setpts=N/(${TARGET_RATE}*TB),format=yuv420p[dist];"
        FILTER+="[1:v]setpts=PTS-STARTPTS,bwdif=mode=1:parity=${PARITY}:deint=0,format=yuv420p,"
        FILTER+="$REFERENCE_CHAIN"
        (( MASK == 0 )) || FILTER+=",drawbox=y=ih-${MASK}:h=${MASK}:color=black:t=fill"
        if [[ "$TARGET_W:$TARGET_H" != "$SOURCE_W:$SOURCE_H" ]]; then
            FILTER+=",scale=${TARGET_W}:${TARGET_H}:flags=lanczos"
        fi
        FILTER+=",setpts=N/(${TARGET_RATE}*TB),format=yuv420p[ref];"
        FILTER+="[dist][ref]libvmaf=log_fmt=json:log_path=${json}:n_threads=8:feature=name=psnr|name=float_ssim"
        "$FFMPEG" -hide_banner -loglevel warning -stats -i "$candidate" -i "$SOURCE" \
            -filter_complex "$FILTER" -an -f null -
    fi
    bytes=$(stat -c %s "$candidate")
    # Replace this candidate's row so --resume remains idempotent.
    awk -F '\t' -v path="$candidate" 'NR == 1 || $2 != path' "$MANIFEST" > "$MANIFEST.tmp"
    mv "$MANIFEST.tmp" "$MANIFEST"
    printf '%s\t%s\t%s\t%s\t%s\n' "$label" "$candidate" "$json" "$bytes" "$frames" >> "$MANIFEST"
done

DETAIL_DATA=$OUTPUT_DIR/detail_activity.tsv
DETAIL_RATE=2
if [[ "$RESUME" == true && -s "$DETAIL_DATA" ]] && \
    [[ $(awk 'END {print NR-1}' "$DETAIL_DATA") -gt 0 ]]; then
    printf '[INFO] Reusing complete spatial-detail analysis: %s\n' "$DETAIL_DATA"
else
    printf '[INFO] Measuring spatial detail and mean luma on the processed reference...\n'
    python3 "$DETAIL_ANALYZER" "$SOURCE" --output "$DETAIL_DATA" --ffmpeg "$FFMPEG" \
        --mask "$MASK" --parity "$PARITY" --sample-rate "$DETAIL_RATE" --chain "$REFERENCE_CHAIN"
fi

python3 "$RENDERER" --source "$SOURCE" --manifest "$MANIFEST" \
    --output "$OUTPUT_DIR/report.html" --mask "$MASK" --parity "$PARITY" \
    --source-width "$SOURCE_W" --source-height "$SOURCE_H" --ffmpeg "$FFMPEG" \
    --rate "$TARGET_RATE" --detail-data "$DETAIL_DATA" --detail-rate "$DETAIL_RATE" \
    --chain "$REFERENCE_CHAIN"
chmod 0644 "$OUTPUT_DIR/report.html" "$OUTPUT_DIR/review_sections.tsv" \
    "$DETAIL_DATA" "$MANIFEST" "$RUN_METADATA" "$OUTPUT_DIR"/*_metrics.json
printf '[INFO] Complete HTML report: %s\n' "$OUTPUT_DIR/report.html"

run_manifest_finish "$RUN_DIR" || exit 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
