#!/usr/bin/env bash
# ==============================================================================
# Script Name: batch_enhance_video.sh
# Description: Wrapper around enhance_video.sh for VHS, Hi8-over-DV, and native
#              Digital8 tape distribution copies.
#
#              Every output-policy choice is explicit. Source type selects the
#              cleanup profile:
#
#                vhs
#                  Profile:  vhsdv — stronger chroma denoise for VHS color-under
#                            noise from an S-Video camcorder passthrough capture
#
#                hi8
#                  Profile:  hi8dv — moderate tape-grain denoise and full
#                            deblock for Hi8 captured through Digital8/FireWire DV
#
#                digital8
#                  Profile:  dv — light-moderate denoise, full DV deblock/dering,
#                            and gentle sharpening for native Digital8 recordings
#
#              hi8dv and vhsdv default to an 8px bottom mask. Native Digital8
#              uses the dv profile's 0px default because it has no analog
#              head-switching band. Override with --mask N when needed.
#
#              Every mark in <stem>.annotations/chapters.txt beside each source
#              is forced as an H.264 keyframe and embedded in the output, as
#              batch_denoise_dvd_mpg.sh does. Every source's list is checked
#              before the first encode; --no-chapters encodes without them.
#
#              Each file pauses at enhance_video.sh's preflight summary. Answer
#              'y' to encode or 'n' to skip it before any output is created.
#              Default filenames identify the source; the run records settings.
#
# Usage: batch_enhance_video.sh --source-type vhs|hi8|digital8
#                             [--scale 1|2] [--frame-rate 30|60] [--crf N]
#                             [--audio aac|pcm] [--mask N] [--no-chapters]
#                             [--output-dir DIR] [--settings-in-name] [-y|--yes]
#                             <source.dv> [<source.dv> ...]
#
#              Interactive runs pause at each preflight summary. Unattended
#              runs (cron, nohup, or redirected stdin) must pass --yes; without
#              it, enhance_video.sh fails loudly instead of silently skipping.
#
# Examples:
#   batch_enhance_video.sh --source-type hi8 family_tape.dv
#   batch_enhance_video.sh --source-type hi8 --frame-rate 30 --audio pcm \
#       family_tape.dv
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Defaults
# ==============================================================================
SOURCE_TYPE=""      # required: vhs | hi8 | digital8; the file cannot show it
SCALE_FACTOR="1"    # 1 (native) | 2
FRAME_RATE="60"     # 60 (field rate) | 30 (frame rate)
CRF_VALUE="20"      # x264 CRF 0..51
AUDIO_MODE="aac"    # aac | pcm
MASK_OVERRIDE=""    # empty = let enhance_video.sh use the profile default
ADD_CHAPTERS=true   # false = --no-chapters
# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
# shellcheck source=../lib/encoded_chapters.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/encoded_chapters.sh" || {
    printf '[ERROR] could not load lib/encoded_chapters.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
BATCH_ORIGINAL_ARGS=("$@")
RUN_DIR=""
RUN_ID=""
OUTPUT_DIR_ARG=""   # empty = use the common distribution output directory
ASSUME_YES=false
SETTINGS_IN_NAME=false  # true = --settings-in-name

# Path to enhance_video.sh — assumed to be on PATH or in the same directory.
# Override here if it lives elsewhere:
#   ENHANCE_SCRIPT="/path/to/enhance_video.sh"
# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  batch_enhance_video.sh [OPTIONS] SOURCE.dv [SOURCE.dv...]

Description:
  Batch VHS, Hi8-over-DV, or native Digital8 tapes through enhance_video.sh.
  Only the source type must be given: it chooses the cleanup profile and the
  bottom mask, and the file cannot show whether its tape was analog. The other
  settings default to native size, field rate, CRF 20 and AAC sound.

  Every mark in <stem>.annotations/chapters.txt beside each source is forced
  as an H.264 keyframe and then embedded in the output, whose audio is checked
  again afterwards. Every source's list is checked before the first encode.
  If only the chapter step fails, the same command adds the chapters without
  encoding again. An encode that failed a check is kept as .unverified, and
  the same command checks it again rather than encoding it; delete the file to
  encode that source again.
  Completed sources are recorded in the run manifest; their temporary state
  files are removed. Failed sources retain the state needed to resume.

Options:
  --source-type vhs  VHS captured through DV. Uses the vhsdv profile.
  --source-type hi8  Analog Hi8 captured through Digital8/FireWire DV. Uses
                     the hi8dv profile.
  --source-type digital8
                     Native Digital8 recording. Uses the dv profile; its
                     default bottom mask is 0px.
  --scale N          Output scale: 1 (native dimensions, the default) or 2 (2x).
  --frame-rate N     Deinterlacing rate: 60 (the default) or 30. These select
                     field-rate or frame-rate output respectively; NTSC DV
                     produces approximately 59.94 or 29.97 fps.
  --crf N            x264 CRF from 0 through 51 (default: 20). Lower is higher
                     fidelity and larger output; 16, 20, and 23 are useful
                     reference points.
  --audio aac        Encode AAC at 192 kbps in an MP4 container (the default).
  --audio pcm        Preserve the source PCM audio in an MKV container.
  --mask N           Override the selected profile's bottom mask.
  --no-chapters      Encode without chapters. Nothing is looked for beside
                     the sources, and the run says so.
  --run-dir DIR      Continue or create a run at DIR.
  --run-id ID        Set the run id under the preservation root.
  --output-dir DIR   Override the video directory (external to the run).
  --settings-in-name In the run's videos/, name each copy as --output-dir does,
                     <stem>_<profile>_<rate>_crf<N>_mask<M>_<time>, for copies
                     that will be filed without their run.json.
  -y, --yes          Accept each preflight summary without prompting. Required
                     for cron, nohup, or other runs without terminal input.
  -h, --help         Show this help and exit.
  -V, --version      Show the version and exit.

Examples:
  Hi8 at the defaults: native size, field rate, CRF 20, AAC/MP4:
    batch_enhance_video.sh --source-type hi8 family_tape.dv

  The same at approximately 30 fps, keeping the PCM sound in an MKV:
    batch_enhance_video.sh --source-type hi8 --frame-rate 30 --audio pcm \
      family_tape.dv

  A smaller VHS copy:
    batch_enhance_video.sh --source-type vhs --crf 23 tape.dv

  2x Digital8 encode at CRF 16 written to an explicit directory:
    batch_enhance_video.sh --source-type digital8 --scale 2 --crf 16 \
      --output-dir /archive/distribution tape.dv
EOF
}

# ==============================================================================
# Argument Parsing
# ==============================================================================
SOURCES=()

# Command-line errors: exit 2, on stderr, with a pointer to --help rather than
# the whole of it. Every rejected argument goes through here so the script
# cannot answer one kind of mistake differently from another -- it used to exit
# 2 for an unknown option but 1 for an unknown VALUE, and printed both to
# stdout, where a caller checking stderr saw nothing.
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source-type)
            shift
            [[ $# -gt 0 ]] || usage_error "--source-type requires an argument: vhs, hi8, or digital8"
            SOURCE_TYPE="$1"
            [[ "$SOURCE_TYPE" == "vhs" || "$SOURCE_TYPE" == "hi8" || "$SOURCE_TYPE" == "digital8" ]] \
                || usage_error "--source-type must be 'vhs', 'hi8', or 'digital8', not '$SOURCE_TYPE'"
            ;;
        --scale)
            shift
            [[ $# -gt 0 ]] || usage_error "--scale requires an argument: 1 or 2"
            SCALE_FACTOR="$1"
            [[ "$SCALE_FACTOR" == "1" || "$SCALE_FACTOR" == "2" ]] \
                || usage_error "--scale must be '1' or '2', not '$SCALE_FACTOR'"
            ;;
        --frame-rate)
            shift
            [[ $# -gt 0 ]] || usage_error "--frame-rate requires an argument: 30 or 60"
            FRAME_RATE="$1"
            [[ "$FRAME_RATE" == "30" || "$FRAME_RATE" == "60" ]] \
                || usage_error "--frame-rate must be '30' or '60', not '$FRAME_RATE'"
            ;;
        --crf)
            shift
            [[ $# -gt 0 ]] || usage_error "--crf requires an integer from 0 through 51"
            CRF_VALUE="$1"
            [[ "$CRF_VALUE" =~ ^[0-9]+$ ]] \
                || usage_error "--crf requires an integer from 0 through 51, not '$CRF_VALUE'"
            (( 10#$CRF_VALUE <= 51 )) \
                || usage_error "--crf must be from 0 through 51, not '$CRF_VALUE'"
            CRF_VALUE=$((10#$CRF_VALUE))
            ;;
        --audio)
            shift
            [[ $# -gt 0 ]] || usage_error "--audio requires an argument: pcm or aac"
            AUDIO_MODE="$1"
            [[ "$AUDIO_MODE" == "pcm" || "$AUDIO_MODE" == "aac" ]] \
                || usage_error "--audio must be 'pcm' or 'aac', not '$AUDIO_MODE'"
            ;;
        --mask)
            shift
            [[ $# -gt 0 ]] || usage_error "--mask requires a numeric argument"
            [[ "$1" =~ ^[0-9]+$ ]] \
                || usage_error "--mask requires a non-negative integer, not '$1'"
            MASK_OVERRIDE="$1"
            ;;
        --no-chapters)
            ADD_CHAPTERS=false
            ;;
        --settings-in-name)
            SETTINGS_IN_NAME=true
            ;;
        --run-dir|--run-id)
            option=$1; shift
            [[ $# -gt 0 ]] || usage_error "$option requires a value"
            if [[ $option == --run-dir ]]; then RUN_DIR=$1; else RUN_ID=$1; fi
            ;;
        --output-dir)
            shift
            [[ $# -gt 0 ]] || usage_error "--output-dir requires a directory argument"
            OUTPUT_DIR_ARG="$1"
            ;;
        --yes|-y)
            ASSUME_YES=true
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)
            usage; exit 0
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            SOURCES+=("$1")
            ;;
    esac
    shift
done

# Deliberately not the full usage text: the conventions call for a pointer,
# and dumping the help over a mistake buries the error that caused it.
if [[ ${#SOURCES[@]} -eq 0 ]]; then
    usage_error "at least one SOURCE.dv is required"
fi
[[ -n "$SOURCE_TYPE" ]] || usage_error "--source-type is required: vhs, hi8, or digital8"

ENHANCE_SCRIPT="${VIDEO_PRESERVATION_ENHANCE_VIDEO:-$(dirname "${BASH_SOURCE[0]}")/enhance_video.sh}"
if [[ ! -x "$ENHANCE_SCRIPT" ]]; then
    ENHANCE_SCRIPT="$(command -v enhance_video.sh || true)"
fi
[[ -n "$ENHANCE_SCRIPT" ]] || {
    echo "[ERROR] enhance_video.sh not found next to this script or on PATH" >&2
    exit 1
}

# ==============================================================================
# Chapter Lists
# ==============================================================================
# <stem>.annotations/chapters.txt beside SOURCE.
chapter_list_for() {
    local name=${1##*/}
    printf '%s/%s.annotations/chapters.txt\n' "$(dirname -- "$1")" "${name%.*}"
}

# A missing list stops the batch here rather than hours into it. The lists'
# hash joins the run's settings, so a run is not continued with marks other
# than the ones its finished files were encoded with.
CHAPTERS_SETTING=none
if [[ "$ADD_CHAPTERS" == true ]]; then
    CHAPTER_LISTS=()
    MISSING_LISTS=()
    for SOURCE in "${SOURCES[@]}"; do
        [[ -f "$SOURCE" ]] || continue
        CHAPTER_LIST=$(chapter_list_for "$SOURCE")
        if [[ -s "$CHAPTER_LIST" ]]; then
            CHAPTER_LISTS+=("$CHAPTER_LIST")
        else
            MISSING_LISTS+=("$CHAPTER_LIST")
        fi
    done
    if (( ${#MISSING_LISTS[@]} > 0 )); then
        printf '[ERROR] No chapter list for %d of %d source(s):\n' "${#MISSING_LISTS[@]}" "${#SOURCES[@]}" >&2
        printf '  %s\n' "${MISSING_LISTS[@]}" >&2
        printf 'Nothing was encoded. Add the lists, or pass --no-chapters to encode without chapters.\n' >&2
        exit 1
    fi
    CHAPTER_WRITER=MP4Box
    [[ "$AUDIO_MODE" == "aac" ]] || CHAPTER_WRITER=mkvpropedit
    command -v "$CHAPTER_WRITER" >/dev/null 2>&1 || {
        echo "[ERROR] $CHAPTER_WRITER not found; it embeds the chapters. Pass --no-chapters to encode without them." >&2
        exit 1
    }
    [[ -x "$ENCODED_CHAPTERS_TOOL" ]] || {
        echo "[ERROR] chapters.sh not found: $ENCODED_CHAPTERS_TOOL" >&2
        exit 1
    }
    if (( ${#CHAPTER_LISTS[@]} > 0 )); then
        CHAPTERS_SETTING=$(sha256sum -- "${CHAPTER_LISTS[@]}" | sha256sum | cut -d' ' -f1)
    fi
fi

# ==============================================================================
# Explicit Output Settings
# ==============================================================================
SCALE_ARGS=(--scale "$SCALE_FACTOR")
CRF_ARGS=(--crf "$CRF_VALUE")
if [[ "$FRAME_RATE" == "30" ]]; then
    MODE_ARGS=(--mode0)
else
    MODE_ARGS=() # bwdif mode=1 (~60fps for NTSC DV) is enhance_video.sh's default
fi
AUDIO_ARGS=(--audio "$AUDIO_MODE")  # enhance_video.sh takes the same aac|pcm
SETTINGS_DESC="${SCALE_FACTOR}x, CRF ${CRF_VALUE}, ~${FRAME_RATE}fps, ${AUDIO_MODE}"
if [[ "$ADD_CHAPTERS" == true ]]; then
    CHAPTERS_DESC="forced as keyframes and embedded, from <stem>.annotations/chapters.txt"
else
    CHAPTERS_DESC="none (--no-chapters)"
fi

# Select the source-specific filter profile.
# Hi8 must not inherit VHS color-under treatment, and native Digital8 uses the
# lighter DV profile rather than an analog-tape profile.
if [[ "$SOURCE_TYPE" == "hi8" ]]; then
    PROFILE="hi8dv"
elif [[ "$SOURCE_TYPE" == "digital8" ]]; then
    PROFILE="dv"
else
    PROFILE="vhsdv"
fi
PROFILE_ARGS=(--profile "$PROFILE")
PRESET_ARGS=(--preset slower)

# ==============================================================================
# Build Optional Args
# ==============================================================================
OPTIONAL_ARGS=()
if [[ -n "$MASK_OVERRIDE" ]]; then
    # Passed as positional arg (second arg to enhance_video.sh), not a flag.
    # Stored here and injected after the source filename below.
    : # handled in the loop
fi
if [[ -n "$OUTPUT_DIR_ARG" ]]; then
    OPTIONAL_ARGS+=("--output-dir" "$OUTPUT_DIR_ARG")
fi
if [[ "$SETTINGS_IN_NAME" == true ]]; then
    OPTIONAL_ARGS+=("--settings-in-name")
fi
if [[ "$ASSUME_YES" == true ]]; then
    OPTIONAL_ARGS+=("--yes")
fi

# ==============================================================================
# Completion Records
# ==============================================================================
# The manifest keeps the durable source/output association, so completed
# sources need no hashed markers, even while other tapes still need recovery.
# Write it before removing state: a failed write must leave recovery possible.
# An empty state folder left behind is harmless, so failing to remove it is
# reported without failing a source that is otherwise complete.
record_completed_output() {
    python3 "$RUN_MANIFEST_TOOL" record-output "$RUN_DIR" "$SOURCE_ABS" "$OUTPUT_FILE" || return 1
    rm -f -- "$RUN_DIR/state/$SOURCE_KEY.output" \
        "$RUN_DIR/state/$SOURCE_KEY.encoded" "$RUN_DIR/state/$SOURCE_KEY.recovery.json" || return 1
    if [[ -d "$RUN_DIR/state" ]] && ! rmdir --ignore-fail-on-non-empty -- "$RUN_DIR/state"; then
        echo "[WARN] Could not remove the state folder: $RUN_DIR/state"
    fi
    return 0
}

# ==============================================================================
# Chapters In The Output
# ==============================================================================
# Transcript fallback for runs without a per-source recovery record.
kept_output() {
    local kept
    [[ -f "$TRANSCRIPT" ]] || return 0
    kept=$(sed -n 's/^\[PRESERVED\] Validation did not complete; output renamed to: //p' "$TRANSCRIPT" | tail -1)
    [[ ( "$kept" == *.unverified || "$kept" == *.unverified.* ) && -s "$kept" ]] || return 0
    printf '%s\n' "$kept"
}

# Embeds the chapters of the encode named by OUTPUT_FILE. The encode is recorded
# first, so a chapter step that fails is retried without encoding again. An
# output that fails the audio check is kept as .unverified, as enhance_video.sh
# keeps one that fails its own checks, and recorded the same way.
add_output_chapters() {
    local audio=copied embed_status=0 rename_status=0 chapter_file="" origin="" genpts="" kept
    local -a metadata
    if [[ -z "$OUTPUT_FILE" || ! -s "$OUTPUT_FILE" ]]; then
        echo "[FAIL] enhance_video.sh did not report its output for: $SOURCE"
        return 1
    fi
    printf '%s\n' "$OUTPUT_FILE" > "$ENCODED_STATE"
    [[ "$AUDIO_MODE" != "aac" ]] || audio=encoded
    if [[ -f "$RECOVERY_STATE" ]]; then
        mapfile -d '' -t metadata < <(run_read_encode_metadata "$RECOVERY_STATE")
        if (( ${#metadata[@]} != 4 )); then
            echo "[FAIL] Could not read recovery metadata: $RECOVERY_STATE"
            return 1
        fi
        chapter_file=${metadata[0]} origin=${metadata[1]} genpts=${metadata[2]}
    fi
    embed_encoded_chapters "$TRANSCRIPT" "$OUTPUT_FILE" "$SOURCE_ABS" "$audio" "$chapter_file" "$origin" "$genpts" || embed_status=$?
    case $embed_status in
        0)  return 0 ;;
        2)  kept=$(run_unverified_path "$OUTPUT_FILE")
            run_save_encode_state "$RECOVERY_STATE" unverified "$kept" "$OUTPUT_FILE" "$OUTPUT_FILE" \
                || echo "[ERROR] Could not save recovery state; retaining the unchecked output anyway."
            run_rename_video "$RUN_DIR" "$OUTPUT_FILE" "$kept" || rename_status=$?
            # A moved file needs recovery state even if updating its manifest
            # failed. Record the location only once the file is actually there.
            if [[ ! -e "$OUTPUT_FILE" && -s "$kept" ]]; then
                echo "[PRESERVED] Validation did not complete; output renamed to: $kept" >> "$TRANSCRIPT" || return 1
                rm -f -- "$ENCODED_STATE"
            fi
            if (( rename_status != 0 )); then
                if [[ ! -e "$OUTPUT_FILE" && -s "$kept" ]]; then
                    echo "[ERROR] Output kept as $kept, but its manifest update failed."
                else
                    echo "[ERROR] Could not rename the unchecked output: $OUTPUT_FILE"
                fi
                return 1
            fi
            echo "[FAIL] The chaptered output's audio verification failed or could not complete; kept as: $kept"
            ;;
        *)  echo "[FAIL] Chapters were not embedded for: $SOURCE"
            echo "       The encode is kept: $OUTPUT_FILE"
            echo "       The same command adds them without encoding again."
            ;;
    esac
    return 1
}

# The record is written before moving a verified file. If only the manifest
# update fails, the next invocation repairs that entry without encoding again.
restore_verified_output() {
    if [[ "$KEPT_FILE" != "$RECOVERY_FINAL" ]]; then
        if [[ -e "$RECOVERY_FINAL" || -L "$RECOVERY_FINAL" ]]; then
            echo "[ERROR] Recovery destination already exists: $RECOVERY_FINAL"
            return 1
        fi
        run_save_encode_state "$RECOVERY_STATE" verified "$KEPT_FILE" "$RECOVERY_FINAL" "$RECOVERY_FINAL" || return 1
        run_rename_video "$RUN_DIR" "$KEPT_FILE" "$RECOVERY_FINAL" || {
            echo "[ERROR] Could not restore the verified name or update its manifest: $RECOVERY_FINAL"
            return 1
        }
    else
        run_update_video_path "$RUN_DIR" "$RECOVERY_RECORDED" "$RECOVERY_FINAL" || {
            echo "[ERROR] Could not update the verified output's manifest: $RECOVERY_FINAL"
            return 1
        }
    fi
    OUTPUT_FILE=$RECOVERY_FINAL
    printf '%s\n' "$OUTPUT_FILE" > "$ENCODED_STATE"
}

# ==============================================================================
# Process Each Source File
# ==============================================================================
TOTAL=${#SOURCES[@]}
PASS=0
FAIL=0
CANCELLED=0
FAILED_FILES=()

# A relative operand names a different source after chdir; resume identity uses
# absolute paths and file identity so it cannot silently reuse that other run.
SOURCE_IDENTITIES=$(python3 -c 'import json,os,sys
items=[]
for path in sys.argv[1:]:
    path=os.path.realpath(path)
    try:
        stat=os.stat(path); identity=[path,stat.st_size,stat.st_mtime_ns]
    except OSError:
        identity=[path,None,None]
    items.append(identity)
print(json.dumps(items))' "${SOURCES[@]}")
[[ -z $OUTPUT_DIR_ARG ]] || OUTPUT_DIR_ARG=$(realpath -m -- "$OUTPUT_DIR_ARG")
BATCH_SETTINGS=$(python3 -c 'import json,sys; print(json.dumps(dict(zip(["source_type","profile","scale","frame_rate","crf","audio","mask","chapters","settings_in_name","output_dir","sources"],sys.argv[1:]))))' "$SOURCE_TYPE" "$PROFILE" "$SCALE_FACTOR" "$FRAME_RATE" "$CRF_VALUE" "$AUDIO_MODE" "$MASK_OVERRIDE" "$CHAPTERS_SETTING" "$SETTINGS_IN_NAME" "$OUTPUT_DIR_ARG" "$SOURCE_IDENTITIES")
if [[ -z $RUN_DIR && -z $RUN_ID ]]; then
    RUN_DIR=$(run_find_adoptable "$(run_root)" enhance "$BATCH_SETTINGS") || RUN_DIR=""
fi
# One run for the whole batch: each file's video and log land in it and the
# manifest names them, so the batch is one directory to copy and to verify.
if [[ -z "$RUN_DIR" ]]; then
    [[ -n "$RUN_ID" ]] || RUN_ID=$(run_make_id "enhance-batch-${SOURCE_TYPE}")
    run_validate_id "$RUN_ID" || exit 2
    RUN_DIR="$(run_root "$PRESERVATION_ROOT")/$RUN_ID"
fi
RUN_DIR=$(realpath -m -- "$RUN_DIR")
RUN_CREATED_HERE=false
[[ -d "$RUN_DIR" ]] || RUN_CREATED_HERE=true
run_create "$RUN_DIR" >/dev/null || { echo "[ERROR] could not create run directory: $RUN_DIR"; exit 1; }
run_begin_log "$RUN_DIR" || exit 1
run_manifest_init "$RUN_DIR" enhance "${0##*/}" "$PRESERVATION_ROOT" \
    "${BATCH_ORIGINAL_ARGS[@]}" || { echo "[ERROR] could not write run manifest"; exit 1; }
OLD_SETTINGS=$(run_manifest_get "$RUN_DIR" settings)
[[ $OLD_SETTINGS == '{}' || $OLD_SETTINGS == "$BATCH_SETTINGS" ]] || { echo '[ERROR] Run settings differ; choose a new run.' >&2; exit 1; }
run_manifest_set "$RUN_DIR" settings "$BATCH_SETTINGS" || exit 1

echo "========================================"
echo "  batch_enhance_video.sh"
echo "  Run:     $(basename -- "$RUN_DIR")"
echo "  Source:  $SOURCE_TYPE ($PROFILE profile)"
echo "  Settings: $SETTINGS_DESC"
echo "  Chapters: $CHAPTERS_DESC"
echo "  Files:   $TOTAL"
echo "========================================"
echo ""

# Check retained outputs before any source can recreate a missing mount's folders.
OUTPUT_STORAGE_UNAVAILABLE=false
for recovery_check in "$RUN_DIR"/state/*.recovery.json; do
    [[ -f "$recovery_check" ]] || continue
    mapfile -d '' -t storage_file < <(run_read_encode_state "$recovery_check")
    mapfile -d '' -t storage_meta < <(run_read_encode_metadata "$recovery_check")
    if (( ${#storage_file[@]} == 4 && ${#storage_meta[@]} == 4 )) \
        && [[ -z ${storage_file[1]} && ${storage_meta[3]} == unavailable ]]; then
        echo "[ERROR] Recorded output storage is unavailable: ${storage_file[3]}"
        echo "        Recovery records will be kept and no encodes started."
        OUTPUT_STORAGE_UNAVAILABLE=true
        break
    fi
done

for SOURCE in "${SOURCES[@]}"; do
    if [[ "$OUTPUT_STORAGE_UNAVAILABLE" == true ]]; then
        echo "[FAIL] Output storage is unavailable; skipping: $SOURCE"
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE")
        continue
    fi
    if [[ ! -f "$SOURCE" ]]; then
        echo "[SKIP] Not a file: $SOURCE"
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE (not found)")
        continue
    fi
    # The comparison command changes to dual_compare.sh's directory, so its
    # source operand must not depend on the batch process's working directory.
    SOURCE_ABS=$(realpath -- "$SOURCE")

    SOURCE_KEY=$(printf '%s' "$SOURCE_ABS" | sha256sum | cut -d' ' -f1)
    OUTPUT_FILE=""
    # An explicit recovery record takes precedence over earlier completion.
    if [[ ! -f "$RUN_DIR/state/$SOURCE_KEY.recovery.json" ]]; then
        OUTPUT_FILE=$(python3 "$RUN_MANIFEST_TOOL" source-output "$RUN_DIR" "$SOURCE_ABS") || OUTPUT_FILE=""
        # Adopt completed markers from older runs before cleaning them up.
        if [[ -z "$OUTPUT_FILE" && -f "$RUN_DIR/state/$SOURCE_KEY.output" ]]; then
            IFS= read -r OUTPUT_FILE < "$RUN_DIR/state/$SOURCE_KEY.output"
            [[ -s "$OUTPUT_FILE" ]] || OUTPUT_FILE=""
        fi
    fi
    if [[ -n "$OUTPUT_FILE" ]]; then
        if ! record_completed_output; then
            echo "[FAIL] Could not record the completed output or clean its state for: $SOURCE"
            (( FAIL++ )) || true
            FAILED_FILES+=("$SOURCE")
            continue
        fi
        (( PASS++ )) || true
        echo "[SKIP] Already completed in this run: $SOURCE"
        continue
    fi
    mkdir -p -- "$RUN_DIR/state"
    echo "----------------------------------------"
    echo "Processing: $SOURCE"
    echo "----------------------------------------"

    # Build the full argument list for enhance_video.sh.
    # Mask override is positional (second arg); omitting it lets enhance_video.sh
    # apply the selected source profile's default automatically.
    if [[ -n "$MASK_OVERRIDE" ]]; then
        ENHANCE_ARGS=("$SOURCE" "$MASK_OVERRIDE"
            "${PROFILE_ARGS[@]}" "${SCALE_ARGS[@]}" "${MODE_ARGS[@]}"
            "${CRF_ARGS[@]}" "${AUDIO_ARGS[@]}" "${PRESET_ARGS[@]}" "${OPTIONAL_ARGS[@]}")
    else
        ENHANCE_ARGS=("$SOURCE"
            "${PROFILE_ARGS[@]}" "${SCALE_ARGS[@]}" "${MODE_ARGS[@]}"
            "${CRF_ARGS[@]}" "${AUDIO_ARGS[@]}" "${PRESET_ARGS[@]}" "${OPTIONAL_ARGS[@]}")
    fi
    if [[ "$ADD_CHAPTERS" == true ]]; then
        ENHANCE_ARGS+=(--chapter-keyframes "$(chapter_list_for "$SOURCE")")
    fi

    # Every file in the batch writes into the batch's own run, so the run holds
    # the whole batch: its videos, each file's log, and one manifest naming
    # them. --output-dir still redirects the videos themselves if the caller
    # wants them somewhere of its own.
    ENHANCE_ARGS+=(--run-dir "$RUN_DIR")

    # Logs and recovery records are keyed by the source's full path: two
    # captures in different folders can share a name. Completed encodes are
    # reused for verification or the remaining chapter/publication steps.
    mkdir -p -- "$RUN_DIR/logs"
    TRANSCRIPT="$RUN_DIR/logs/$(basename -- "$SOURCE").${SOURCE_KEY:0:12}.log"
    ENCODED_STATE="$RUN_DIR/state/$SOURCE_KEY.encoded"
    RECOVERY_STATE="$RUN_DIR/state/$SOURCE_KEY.recovery.json"
    RECOVERY_PHASE="" RECOVERY_PATH="" RECOVERY_FINAL="" RECOVERY_RECORDED=""
    RECOVERY_CHAPTERS="" RECOVERY_ORIGIN=""
    if [[ -f "$RECOVERY_STATE" ]]; then
        mapfile -d '' -t recovery_info < <(run_read_encode_state "$RECOVERY_STATE")
        if (( ${#recovery_info[@]} != 4 )); then
            echo "[ERROR] Unreadable recovery record; no encode started: $RECOVERY_STATE"
            (( FAIL++ )) || true
            FAILED_FILES+=("$SOURCE")
            continue
        fi
        RECOVERY_PHASE=${recovery_info[0]} RECOVERY_PATH=${recovery_info[1]}
        RECOVERY_FINAL=${recovery_info[2]} RECOVERY_RECORDED=${recovery_info[3]}
        mapfile -d '' -t recovery_metadata < <(run_read_encode_metadata "$RECOVERY_STATE")
        if (( ${#recovery_metadata[@]} != 4 )); then
            echo "[FAIL] Unreadable recovery metadata; no encode started: $RECOVERY_STATE"
            (( FAIL++ )) || true
            FAILED_FILES+=("$SOURCE")
            continue
        fi
        RECOVERY_CHAPTERS=${recovery_metadata[0]} RECOVERY_ORIGIN=${recovery_metadata[1]}
        if [[ -z "$RECOVERY_PATH" ]]; then
            if [[ ${recovery_metadata[3]} == unavailable ]]; then
                echo "[FAIL] Output storage is unavailable for: $RECOVERY_RECORDED"
                echo "       Recovery record kept; no encode started: $RECOVERY_STATE"
                (( FAIL++ )) || true
                FAILED_FILES+=("$SOURCE")
                continue
            fi
            RECOVERY_PATH=$(kept_output)
            if [[ -n "$RECOVERY_PATH" ]]; then
                echo "[INFO] Using the retained output named by the transcript: $RECOVERY_PATH"
                RECOVERY_PHASE=unverified
            else
                echo "[INFO] Recorded output is missing: $RECOVERY_RECORDED"
                echo "       Removing recovery record and starting a new encode: $RECOVERY_STATE"
                if ! rm -f -- "$RECOVERY_STATE"; then
                    echo "[FAIL] Could not remove the missing output's recovery record: $RECOVERY_STATE"
                    (( FAIL++ )) || true
                    FAILED_FILES+=("$SOURCE")
                    continue
                fi
                RECOVERY_PHASE="" RECOVERY_FINAL="" RECOVERY_RECORDED=""
            fi
        fi
        if [[ "$RECOVERY_PHASE" == verified && "$ADD_CHAPTERS" == true ]] \
            && [[ -z "$RECOVERY_ORIGIN" || ! -s "$RECOVERY_CHAPTERS" ]]; then
            echo "[INFO] Recovery lacks chapter metadata; checking the retained encode to rebuild it: $RECOVERY_PATH"
            RECOVERY_PHASE=unverified
        fi
    fi
    OUTPUT_FILE=""
    if [[ -z "$RECOVERY_PHASE" && -f "$ENCODED_STATE" ]]; then
        IFS= read -r OUTPUT_FILE < "$ENCODED_STATE"
        [[ -s "$OUTPUT_FILE" ]] || OUTPUT_FILE=""
    fi

    # The child persists recovery independently of tee before verification.
    STATUS=0
    KEPT_FILE=""
    RECOVERY_RENAME_FAILED=false
    if [[ "$RECOVERY_PHASE" == verified ]]; then
        KEPT_FILE=$RECOVERY_PATH
        echo "Already verified; completing publication: $KEPT_FILE"
        restore_verified_output || { STATUS=1; RECOVERY_RENAME_FAILED=true; }
        if (( STATUS == 0 )) && [[ "$ADD_CHAPTERS" == true ]]; then
            echo "Already encoded; adding its chapters: $OUTPUT_FILE"
        fi
    elif [[ -n "$OUTPUT_FILE" ]]; then
        echo "Already encoded; adding its chapters: $OUTPUT_FILE"
    else
        KEPT_FILE=$RECOVERY_PATH
        if [[ -z "$KEPT_FILE" ]]; then
            KEPT_FILE=$(kept_output)
            if [[ -n "$KEPT_FILE" ]]; then
                if [[ "$KEPT_FILE" == *.unverified ]]; then
                    RECOVERY_FINAL=${KEPT_FILE%.unverified}
                else
                    RECOVERY_FINAL=${KEPT_FILE%.unverified.*}
                fi
            fi
        fi
        if [[ -n "$KEPT_FILE" ]]; then
            if [[ "$KEPT_FILE" != "$RECOVERY_FINAL" ]] && [[ -e "$RECOVERY_FINAL" || -L "$RECOVERY_FINAL" ]]; then
                echo "[ERROR] Recovery destination already exists: $RECOVERY_FINAL"
                echo "        The existing file and kept encode are unchanged: $KEPT_FILE"
                echo "        Resolve the destination conflict before retrying; verification was not started."
                (( FAIL++ )) || true
                FAILED_FILES+=("$SOURCE")
                continue
            fi
            if ! run_save_encode_state "$RECOVERY_STATE" unverified "$KEPT_FILE" "$RECOVERY_FINAL"; then
                echo "[FAIL] Could not save recovery state for: $SOURCE"
                echo "       The retained output and record are kept: $KEPT_FILE"
                (( FAIL++ )) || true
                FAILED_FILES+=("$SOURCE")
                continue
            fi
            echo "Already encoded; checking it again: $KEPT_FILE"
            ENHANCE_ARGS+=(--verify-existing "$KEPT_FILE")
        fi
        set +e
        VPT_PARENT_RUN="$RUN_DIR" VPT_ENCODE_RECOVERY_STATE="$RECOVERY_STATE" \
            VPT_ENCODE_RECOVERY_OUTPUT="$RECOVERY_FINAL" \
            "$ENHANCE_SCRIPT" "${ENHANCE_ARGS[@]}" 2>&1 | tee -a "$TRANSCRIPT"
        STATUS=${PIPESTATUS[0]}
        set -e
        if (( STATUS == 0 )); then
            OUTPUT_FILE=$(sed -n 's/^.*Done! Output: //p' "$TRANSCRIPT" | tail -1)
        fi
        if (( STATUS == 0 )) && [[ -n "$KEPT_FILE" ]]; then
            RECOVERY_RECORDED=${RECOVERY_RECORDED:-$KEPT_FILE}
            if ! run_save_encode_state "$RECOVERY_STATE" verified "$KEPT_FILE" "$RECOVERY_FINAL" "$RECOVERY_FINAL"; then
                echo "[ERROR] Could not record the verified output for: $SOURCE"
                STATUS=1
                RECOVERY_RENAME_FAILED=true
            else
                restore_verified_output || { STATUS=1; RECOVERY_RENAME_FAILED=true; }
            fi
        fi
    fi

    if (( STATUS == 0 )) && [[ "$ADD_CHAPTERS" == true ]] && ! add_output_chapters; then
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE")
        echo "       Continuing with remaining files..."
    elif (( STATUS == 0 )); then
        if ! record_completed_output; then
            echo "[FAIL] Could not record the completed output or clean its state for: $SOURCE"
            echo "       Verified output kept: $OUTPUT_FILE"
            (( FAIL++ )) || true
            FAILED_FILES+=("$SOURCE")
            continue
        fi
        (( PASS++ )) || true
        echo "[OK] Completed: $SOURCE"

        # enhance_video.sh lives in video_processing; dual_compare.sh is in
        # the sibling compare directory.
        PROCESSING_DIR="$(dirname "$(realpath "$ENHANCE_SCRIPT")")"
        UTILS_DIR="$(cd "${PROCESSING_DIR}/.." && pwd)"
        COMPARE_DIR="${UTILS_DIR}/compare"

        echo ""
        echo "  To compare source vs output in dual_compare.sh:"
        echo "  ------------------------------------------------"
        echo "  cd \"$COMPARE_DIR\" && ./dual_compare.sh --aligned \\"
        echo "      \"$SOURCE_ABS\" \\"
        echo "      \"$OUTPUT_FILE\""
        echo ""
    elif (( STATUS == 3 )); then
        (( CANCELLED++ )) || true
        echo "[SKIP] Cancelled before encoding: $SOURCE"
    else
        (( FAIL++ )) || true
        FAILED_FILES+=("$SOURCE")
        if [[ "$RECOVERY_RENAME_FAILED" == true ]]; then
            echo "[FAIL] Verification completed, but publishing or updating its manifest failed for: $SOURCE"
            echo "       Inspect these paths and the run manifest before retrying: $KEPT_FILE and $RECOVERY_FINAL"
        else
            echo "[FAIL] enhance_video.sh returned an error for: $SOURCE"
        fi
        if [[ -n "$KEPT_FILE" && "$RECOVERY_RENAME_FAILED" == false ]]; then
            # Verification may have quarantined a normally named candidate.
            mapfile -d '' -t recovery_info < <(run_read_encode_state "$RECOVERY_STATE")
            if (( ${#recovery_info[@]} == 4 )) && [[ -n ${recovery_info[1]} ]]; then
                KEPT_FILE=${recovery_info[1]}
            elif [[ ! -s "$KEPT_FILE" ]]; then
                KEPT_FILE=$(kept_output)
            fi
            if [[ -n "$KEPT_FILE" ]]; then
                echo "       The kept encode is at: $KEPT_FILE"
                echo "       The same command checks it again; delete it to encode this tape again."
            else
                echo "       Could not locate the kept encode; inspect the recovery record: $RECOVERY_STATE"
            fi
        fi
        echo "       Continuing with remaining files..."
    fi

    echo ""
done

# A declined or failed source may never have written a recovery record.
# Remove an empty state directory, leaving any other tool's records intact.
# An empty folder left behind is harmless, so a failure here is reported and
# the summary below still names every source that failed.
if [[ -d "$RUN_DIR/state" ]] && ! rmdir --ignore-fail-on-non-empty -- "$RUN_DIR/state"; then
    echo "[WARN] Could not remove the state folder: $RUN_DIR/state"
fi

# ==============================================================================
# Summary
# ==============================================================================
echo "========================================"
echo "  Done."
echo "  Processed: $PASS / $TOTAL succeeded"
[[ "$CANCELLED" -eq 0 ]] || echo "  Cancelled: $CANCELLED"
if [[ "$FAIL" -gt 0 ]]; then
    echo "  Failed:    $FAIL"
    for f in "${FAILED_FILES[@]}"; do
        echo "    - $f"
    done
fi
# A batch in which every file was declined at its preflight prompt did no work,
# and a run this invocation created for it is not a record of anything. An
# adopted run keeps its earlier results; a batch with a failure keeps its logs.
if (( PASS == 0 && FAIL == 0 )) && $RUN_CREATED_HERE && run_discard_unstarted "$RUN_DIR"; then
    echo "  Run:       removed; nothing was encoded"
else
    echo "  Run:       $RUN_DIR"
    echo "  Save it:   rsync -a $RUN_DIR /media/<destination>/"
fi
echo "========================================"

# A batch with failures stays unfinished, so its manifest says the directory is
# not yet a complete record of what was asked for.
if (( FAIL == 0 && CANCELLED == 0 )); then
    run_manifest_finish "$RUN_DIR" || { echo "[ERROR] could not finalise run manifest"; return 1; }
fi

# The summary's own echo is the last command, so without this the batch reports
# failures and still exits 0 -- and a caller that checks the status, or a CI
# step, reads a batch with failed files as a clean run.
(( FAIL == 0 ))
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
