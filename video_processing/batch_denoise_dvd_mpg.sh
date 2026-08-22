#!/usr/bin/env bash
# Batch reviewed DVD-MPG captures into chaptered, denoised sharing MP4s.

{
main() {
set -euo pipefail

VERSION="1.0.0"
program="${0##*/}"
original_args=("$@")
run_dir=""
run_id=""

usage() {
    cat <<'EOF'
Usage:
  batch_denoise_dvd_mpg.sh [--run-dir DIR] [OPTIONS] INPUT_DIR

Description:
  Encode every *_trimmed.mpg in INPUT_DIR as an H.264/AAC MP4: by default at
  native resolution, field rate (about 59.94 fps), and CRF 23, with the
  profile's bottom mask. Captures averaging at least 7 Mb/s use dvd_hq;
  lower-bitrate captures use balanced; --profile names one for every file
  instead. The options below change the rest. Every reviewed chapter is
  forced as an H.264 keyframe and then embedded in the resulting MP4, on the
  output's timeline: the reviewed marks count from the MPG's container start,
  the MP4 from its first frame, and enhance_video.sh moves them accordingly.

  The complete input set is checked before encoding starts. Each MPG requires
  its chapters, <stem>.annotations/chapters.txt. A set seeded from a DV capture
  (seed_mpg_chapters.sh) also has <stem>.annotations/chapter_seed_record.json,
  and is encoded only once that record says review_status=REVIEWED; a set
  marked on the MPG itself (chapters.sh viewer-edit) has no record.

  Completion records under RUN_DIR/state/dvd_mpg_batch_records, one
  <stem>.json per source, make the command safe to resume. A completed
  output is skipped while its MPG metadata and chapter file remain
  unchanged. A run keeps the settings it was started with: other settings
  start a new run, and --run-dir naming a run started with other settings is
  refused. A matching `.unverified` completed encode is re-verified and
  chaptered without encoding again. Each source's complete encoder output is
  kept as RUN_DIR/logs/<stem>.log, failed attempts included; run.log holds
  the whole batch.

Arguments:
  INPUT_DIR              Directory containing the reviewed *_trimmed.mpg files.

Options:
      --profile NAME     Use one enhance_video.sh profile for every file:
                         balanced, dvd_hq, aggressive, halo, dv, or none
                         (default: chosen from each file's bitrate, as above).
      --scale N          1 (native, default) or 2 (Lanczos 2x).
      --frame-rate N     60 (one picture per field, default) or 30 (one per
                         field pair: smaller, less-smooth motion).
      --crf N            H.264 quality, 0-51 (default: 23; lower is better and
                         larger).
      --mask N           Black out the bottom N pixels (default: the profile's,
                         8 for balanced, dvd_hq, aggressive and halo, 0 for dv
                         and none).
      --run-dir DIR      Continue or create a run directory.
      --run-id ID        Name the run under the preservation root.
      --output-dir DIR   Override the run videos/ destination.
      --only NAME        Encode only the inputs whose file name matches NAME:
                         a file name or stem (20020712_20020824_trimmed), or
                         a glob (2002*). Repeatable. The other files are left
                         alone, neither encoded nor counted.
      --dry-run          Preflight and show the work without encoding.
      --force            Re-encode files that have current completion records.
      --continue-on-failure
                         Continue after per-file encoding or verification
                         failures, record them, and fail the final summary.
  -y, --yes              Accept every enhance_video.sh preflight summary.
  -h, --help             Show this help and exit.
  -V, --version          Show the version and exit.

Examples:
  video_processing/batch_denoise_dvd_mpg.sh --yes \
    --output-dir /archive/Hi8/DVD-MP4 \
    /archive/Hi8/DVDs

  # Higher quality, every file with the aggressive profile
  video_processing/batch_denoise_dvd_mpg.sh --profile aggressive --crf 20 \
    /archive/VHS/DVDs
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "$program" >&2
    exit 2
}
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log() { printf '[INFO] %s\n' "$*"; }

output_dir=""
input_dir=""
dry_run=false
force=false
assume_yes=false
continue_failures=false
only=()
profile_override=""
scale=1
frame_rate=60
crf=23
mask=""

while (( $# > 0 )); do
    case "$1" in
        --only) (( $# >= 2 )) || usage_error '--only requires NAME'; only+=("$2"); shift 2 ;;
        --only=*) only+=("${1#*=}"); shift ;;
        --profile)
            (( $# >= 2 )) || usage_error '--profile requires NAME: balanced, dvd_hq, aggressive, halo, dv, or none'
            case "$2" in
                balanced|dvd_hq|aggressive|halo|dv|none) profile_override=$2 ;;
                *) usage_error "--profile must be balanced, dvd_hq, aggressive, halo, dv, or none, not '$2'" ;;
            esac
            shift 2 ;;
        --scale)
            (( $# >= 2 )) || usage_error '--scale requires 1 or 2'
            [[ $2 == 1 || $2 == 2 ]] || usage_error "--scale must be '1' or '2', not '$2'"
            scale=$2; shift 2 ;;
        --frame-rate)
            (( $# >= 2 )) || usage_error '--frame-rate requires 30 or 60'
            [[ $2 == 30 || $2 == 60 ]] || usage_error "--frame-rate must be '30' or '60', not '$2'"
            frame_rate=$2; shift 2 ;;
        --crf)
            (( $# >= 2 )) || usage_error '--crf requires an integer from 0 through 51'
            if ! [[ $2 =~ ^[0-9]+$ ]] || (( 10#$2 > 51 )); then
                usage_error "--crf requires an integer from 0 through 51, not '$2'"
            fi
            crf=$((10#$2)); shift 2 ;;
        --mask)
            (( $# >= 2 )) || usage_error '--mask requires a number of pixels'
            [[ $2 =~ ^[0-9]+$ ]] || usage_error "--mask requires a non-negative integer, not '$2'"
            mask=$((10#$2)); shift 2 ;;
        --run-dir) (( $# >= 2 )) || usage_error '--run-dir requires DIR'; run_dir=$2; shift 2 ;;
        --run-id) (( $# >= 2 )) || usage_error '--run-id requires ID'; run_id=$2; shift 2 ;;
        --output-dir) (( $# >= 2 )) || usage_error "--output-dir requires a directory"; output_dir="$2"; shift 2 ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --dry-run) dry_run=true; shift ;;
        --force) force=true; shift ;;
        --continue-on-failure) continue_failures=true; shift ;;
        -y|--yes) assume_yes=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "$program" "$VERSION"; exit 0 ;;
        --) shift; (( $# == 1 )) || usage_error "exactly one INPUT_DIR is required"; input_dir="$1"; shift ;;
        -*) usage_error "unknown option: $1" ;;
        *) [[ -z "$input_dir" ]] || usage_error "unexpected argument: $1"; input_dir="$1"; shift ;;
    esac
done

[[ -n "$input_dir" ]] || usage_error "INPUT_DIR is required"

[[ -d "$input_dir" ]] || die "input directory not found: $input_dir"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
enhance="${VIDEO_PRESERVATION_ENHANCE_VIDEO:-$script_dir/enhance_video.sh}"
[[ -x "$enhance" ]] || die "enhance_video.sh not found: $enhance"
command -v python3 >/dev/null 2>&1 || die "python3 not found"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"
command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found"
command -v tee >/dev/null 2>&1 || die "tee not found"

input_dir="$(realpath -- "$input_dir")"
source "$repo_root/lib/run_lib.sh" || exit 1
# shellcheck source=../lib/encoded_chapters.sh
source "$repo_root/lib/encoded_chapters.sh" || exit 1
[[ -x "$ENCODED_CHAPTERS_TOOL" ]] || die "chapters.sh not found: $ENCODED_CHAPTERS_TOOL"
preservation_root=$(run_preservation_root)
# Everything that shapes an output but the profile, which each file's record
# carries; a run is adopted, and a record trusted, only with the same settings.
settings_text="scale=$scale fps=$frame_rate crf=$crf audio=aac${mask:+ mask=$mask}"
run_settings=$(python3 -c 'import json,sys; print(json.dumps({"entry":"dvd-mpg-batch","input":sys.argv[1],"output":sys.argv[2],"profile":sys.argv[3],"policy":sys.argv[4]}))' \
    "$input_dir" "$output_dir" "${profile_override:-by-bitrate}" "$settings_text")
if [[ -z $run_dir && -z $run_id ]]; then
    run_dir=$(run_find_adoptable "$(run_root)" enhance "$run_settings") || run_dir=""
fi
if [[ -z $run_dir ]]; then
    [[ -n $run_id ]] || run_id=$(run_make_id dvd-mpg-batch)
    run_validate_id "$run_id" || exit 2
    run_dir="$(run_root)/$run_id"
fi
run_dir=$(realpath -m -- "$run_dir")
# A run keeps the settings it was started with. A named run made with others is
# refused here, before the plan or anything written, dry run or not.
if [[ -f $run_dir/run.json ]]; then
    recorded=$(run_manifest_get "$run_dir" settings) || recorded="{}"
    python3 - "$recorded" "$run_settings" <<'PY' || die "--run-dir $run_dir was started with other settings; run without --run-dir to start a new run, or give that run's settings"
import json, sys
recorded, wanted = (json.loads(text) for text in sys.argv[1:])
if recorded and recorded != wanted:
    for key in sorted(set(recorded) | set(wanted)):
        if recorded.get(key) != wanted.get(key):
            print(f"[ERROR] {key}: the run has {recorded.get(key)!r}, this command {wanted.get(key)!r}", file=sys.stderr)
    sys.exit(1)
PY
fi
[[ -n $output_dir ]] || output_dir="$run_dir/videos"

if [[ -e "$output_dir" ]]; then
    [[ -d "$output_dir" ]] || die "output path is not a directory: $output_dir"
    output_dir="$(realpath -- "$output_dir")"
else
    output_parent="$(dirname -- "$output_dir")"
    output_dir=$(realpath -m -- "$output_dir")
fi

mapfile -d '' inputs < <(find "$input_dir" -maxdepth 1 -type f -name '*_trimmed.mpg' -print0 | sort -z)
(( ${#inputs[@]} > 0 )) || die "no *_trimmed.mpg files found in: $input_dir"
found_count=${#inputs[@]}
if (( ${#only[@]} > 0 )); then
    selected=()
    for input in "${inputs[@]}"; do
        base="$(basename -- "$input")"
        for pattern in "${only[@]}"; do
            # A name, a stem, a path to the file, or a glob on the file name.
            # shellcheck disable=SC2254
            case "$base" in
                "$pattern"|"$pattern".mpg|"$(basename -- "$pattern")"|$pattern) selected+=("$input"); break ;;
            esac
        done
    done
    (( ${#selected[@]} > 0 )) \
        || die "--only ${only[*]} matched none of the $found_count *_trimmed.mpg files in: $input_dir"
    inputs=("${selected[@]}")
fi

# Print one machine-readable row per input while validating JSON and files.
# The full batch is rejected before its first expensive encode if any record is
# missing or has not completed chapter review.
plan_file="$(mktemp)"
cleanup() {
    rm -f -- "$plan_file"
    if [[ -n ${run_log:-} ]]; then
        # Closing the pipe and waiting makes the persistent tee finish before
        # the batch returns. Without this, an immediate reader can observe a
        # valid but not-yet-flushed tail of the log.
        exec 1>&- 2>&-
        if [[ -n ${run_log_tee_pid:-} ]]; then
            wait "$run_log_tee_pid" || true
        fi
    fi
}
trap cleanup EXIT

for input in "${inputs[@]}"; do
    stem="${input%.*}"
    annotations="${stem}.annotations"
    chapters="$annotations/chapters.txt"
    record="$annotations/chapter_seed_record.json"
    [[ -s "$chapters" ]] || die "chapter sidecar missing or empty: $chapters"
    # No record: the marks were made on the MPG itself, not seeded from a DV,
    # so there is no draft awaiting review. A seeded set waits for REVIEWED.
    if [[ -f "$record" ]]; then
        status=$(python3 - "$record" <<'PY'
import json, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8")).get("review_status", "")
except (OSError, ValueError) as exc:
    raise SystemExit(f"invalid chapter seed record {sys.argv[1]}: {exc}")
print(value)
PY
        ) || die "could not read review status: $record"
        [[ "$status" == "REVIEWED" ]] || die "chapters are not REVIEWED ($status): $record"
    fi
    probe=$(ffprobe -v error -show_entries format=duration,size,bit_rate \
        -of json -- "$input") || die "could not probe bitrate: $input"
    avg_bitrate=$(python3 -c '
import json, sys
d = json.load(sys.stdin).get("format", {})
try:
    rate = float(d.get("bit_rate") or 0)
except (TypeError, ValueError):
    rate = 0
if rate <= 0:
    try:
        duration = float(d["duration"])
        size = float(d["size"])
        rate = size * 8 / duration
    except (KeyError, TypeError, ValueError, ZeroDivisionError):
        raise SystemExit(1)
if rate <= 0:
    raise SystemExit(1)
print(round(rate))
' <<<"$probe") || die "ffprobe supplied no usable average bitrate or size/duration: $input"
    profile=balanced
    (( avg_bitrate >= 7000000 )) && profile=dvd_hq
    [[ -z $profile_override ]] || profile=$profile_override
    printf '%s\t%s\t%s\t%s\n' "$input" "$chapters" "$profile" "$avg_bitrate" >>"$plan_file"
done

if ! $dry_run; then
    mkdir -p -- "$output_dir"
    run_create "$run_dir" >/dev/null || exit 1
    run_manifest_init "$run_dir" enhance "${0##*/}" "$preservation_root" "${original_args[@]}" || exit 1
    run_manifest_set "$run_dir" settings "$run_settings" || exit 1
    run_manifest_set "$run_dir" sources "$(run_json_array "${inputs[@]}")" || exit 1
    logs_dir="$run_dir/logs"
    mkdir -p -- "$logs_dir"
    run_log="$run_dir/run.log"
    exec > >(tee -a "$run_log") 2>&1
    run_log_tee_pid=$!
    printf '[INFO] Persistent batch log: %s\n' "$run_log"
fi
records_dir="$run_dir/state/dvd_mpg_batch_records"

printf 'DVD MPG batch plan\n'
printf '  Input directory : %s\n' "$input_dir"
printf '  Output directory: %s\n' "$output_dir"
printf '  Reviewed inputs : %d\n' "${#inputs[@]}"
(( ${#only[@]} == 0 )) || printf '  Selection       : --only %s  (%d of %d files)\n' "${only[*]}" "${#inputs[@]}" "$found_count"
if [[ -n $profile_override ]]; then
    printf '  Profile         : %s for every file (--profile)\n' "$profile_override"
else
    printf '  Profile         : balanced below 7 Mb/s; dvd_hq at or above 7 Mb/s\n'
fi
if [[ $frame_rate == 60 ]]; then rate_text='field rate (~60 fps)'; else rate_text='frame rate (~30 fps)'; fi
if [[ -n $mask ]]; then mask_text="$mask px"; else mask_text="the profile's"; fi
printf '  Settings        : scale %s, %s, CRF %s, AAC, bottom mask %s\n' \
    "$scale" "$rate_text" "$crf" "$mask_text"
printf '  Chapter policy  : force and embed every reviewed chapter\n\n'

# An output whose verification failed, kept as .unverified: recorded so the
# next run resumes its verification instead of encoding again, and counted.
defer_verification_failure() {  # OUTPUT ENHANCE_EXIT_STATUS FAILED_CHECK
    python3 - "$batch_record" "$input" "$input_size" "$input_mtime" \
        "$chapters" "$chapters_sha" "$1" "$profile" "$avg_bitrate" "$run_log" "$2" "$3" "$policy" <<'PY'
import datetime, json, os, sys, tempfile
path, source, size, mtime, chapters, chapter_hash, output, profile, bitrate, log, rc, failed, policy = sys.argv[1:]
row = {
    "schema_version": 1,
    "status": "verification_failed",
    "input": source,
    "input_size": int(size),
    "input_mtime": int(mtime),
    "chapters": chapters,
    "chapters_sha256": chapter_hash,
    "output": output,
    "profile": profile,
    "input_average_bitrate": int(bitrate),
    "policy": policy,
    "batch_log": log,
    "enhance_exit_status": int(rc),
    "failed_check": failed,
    "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
}
fd, temporary = tempfile.mkstemp(prefix=".record-", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(row, stream, indent=2)
        stream.write("\n")
    os.replace(temporary, path)
except BaseException:
    try: os.unlink(temporary)
    except FileNotFoundError: pass
    raise
PY
    verification_failures=$((verification_failures + 1))
    verification_failure_outputs+=("$1")
    printf '[WARN] Deferred verification failure; continuing batch: %s\n' "$1" >&2
}

completed=0
skipped=0
verification_failures=0
verification_failure_outputs=()
encoding_failures=0
encoding_failure_inputs=()
index=0
while IFS=$'\t' read -r -u 3 input chapters profile avg_bitrate; do
    index=$((index + 1))
    base="$(basename -- "$input")"
    stem="${base%.*}"
    # One record per source, named after it: the inputs come from a single
    # directory, so the stem is unique within a run, and the record carries the
    # full path, which the skip check below compares before trusting it.
    batch_record="$records_dir/${stem}.json"
    policy="$profile $settings_text chapter_keyframes=all"

    input_size=$(stat -c '%s' -- "$input")
    input_mtime=$(stat -c '%Y' -- "$input")
    chapters_sha=$(sha256sum -- "$chapters" | cut -d' ' -f1)

    current_output=""
    recovery_output=""
    if [[ -f "$batch_record" ]] && ! $force; then
        record_output=$(python3 - "$batch_record" "$input" "$input_size" "$input_mtime" "$chapters_sha" "$profile" "$policy" <<'PY'
import json, os, sys
try:
    row = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    raise SystemExit(0)
if (row.get("status") in {"complete", "verification_failed"}
        and row.get("input") == sys.argv[2]
        and row.get("input_size") == int(sys.argv[3])
        and row.get("input_mtime") == int(sys.argv[4])
        and row.get("chapters_sha256") == sys.argv[5]
        and row.get("profile") == sys.argv[6]
        and row.get("policy") == sys.argv[7]
        and os.path.isfile(row.get("output", ""))):
    print(f'{row["status"]}\t{row["output"]}')
PY
        )
        case "$record_output" in
            $'complete\t'*) current_output="${record_output#*$'\t'}" ;;
            $'verification_failed\t'*) recovery_output="${record_output#*$'\t'}" ;;
        esac
    fi

    if [[ -n "$current_output" ]]; then
        printf '[%d/%d] SKIP %s\n' "$index" "${#inputs[@]}" "$base"
        printf '         completed output: %s\n' "$current_output"
        skipped=$((skipped + 1))
        continue
    fi

    printf '[%d/%d] %s\n' "$index" "${#inputs[@]}" "$base"
    printf '         profile: %s (average input bitrate %.3f Mb/s)\n' \
        "$profile" "$(python3 -c 'import sys; print(int(sys.argv[1])/1000000)' "$avg_bitrate")"
    if $dry_run; then
        if [[ -n "$recovery_output" ]]; then
            printf '         would resume verification and embed chapters: %s\n' "$recovery_output"
        else
            printf '         would encode, force chapter keyframes, and embed chapters\n'
        fi
        continue
    fi

    mkdir -p -- "$records_dir"
    # Everything enhance_video.sh prints for this source, kept as its own
    # record beside run.log; an attempt after a failure overwrites it.
    transcript="$logs_dir/${stem}.log"
    # enhance_video.sh takes the mask as a bare number after the input.
    args=( "$input" )
    [[ -z $mask ]] || args+=( "$mask" )
    args+=(
        --profile "$profile"
        --scale "$scale"
        --crf "$crf"
        --audio aac
    )
    if [[ $frame_rate == 30 ]]; then args+=( --mode0 ); else args+=( --60fps ); fi
    args+=(
        --chapter-keyframes "$chapters"
        --output-dir "$output_dir"
        --run-dir "$run_dir"
    )
    $assume_yes && args+=( --yes )
    [[ -z "$recovery_output" ]] || args+=( --verify-existing "$recovery_output" )

    set +e
    VPT_PARENT_RUN="$run_dir" "$enhance" "${args[@]}" 2>&1 | tee "$transcript"
    encode_rc=${PIPESTATUS[0]}
    set -e
    if (( encode_rc != 0 )); then
        if [[ -n "$recovery_output" ]]; then
            if $continue_failures; then
                verification_failures=$((verification_failures + 1))
                verification_failure_outputs+=("$recovery_output")
                printf '[WARN] Deferred resumed-verification failure; continuing batch: %s\n' \
                    "$recovery_output" >&2
                continue
            fi
            die "resumed verification failed for $recovery_output (exit $encode_rc)"
        fi
        preserved_output=$(sed -n \
            's/^\[PRESERVED\] Validation did not complete; output renamed to: //p' \
            "$transcript" | tail -1)
        if $continue_failures && [[ -n "$preserved_output" && -f "$preserved_output" ]]; then
            preserved_output="$(realpath -- "$preserved_output")"
            defer_verification_failure "$preserved_output" "$encode_rc" "enhance_video.sh verification"
            continue
        fi
        if $continue_failures; then
            python3 - "$batch_record" "$input" "$input_size" "$input_mtime" \
                "$chapters" "$chapters_sha" "$profile" "$avg_bitrate" \
                "$run_log" "$encode_rc" "$policy" <<'PY'
import datetime, json, os, sys, tempfile
path, source, size, mtime, chapters, chapter_hash, profile, bitrate, log, rc, policy = sys.argv[1:]
row = {
    "schema_version": 1,
    "status": "encoding_failed",
    "input": source,
    "input_size": int(size),
    "input_mtime": int(mtime),
    "chapters": chapters,
    "chapters_sha256": chapter_hash,
    "output": None,
    "profile": profile,
    "input_average_bitrate": int(bitrate),
    "policy": policy,
    "batch_log": log,
    "enhance_exit_status": int(rc),
    "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
}
fd, temporary = tempfile.mkstemp(prefix=".record-", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(row, stream, indent=2)
        stream.write("\n")
    os.replace(temporary, path)
except BaseException:
    try: os.unlink(temporary)
    except FileNotFoundError: pass
    raise
PY
            encoding_failures=$((encoding_failures + 1))
            encoding_failure_inputs+=("$input")
            printf '[WARN] Deferred encoding failure (exit %d); continuing batch: %s\n' \
                "$encode_rc" "$input" >&2
            continue
        fi
        die "encode failed for $input (exit $encode_rc)"
    fi

    encoded_output=$(sed -n 's/^.*Done! Output: //p' "$transcript" | tail -1)
    [[ -n "$encoded_output" ]] || die "enhance_video.sh succeeded but did not report its output for: $input"
    [[ -f "$encoded_output" ]] || die "reported output not found: $encoded_output"
    encoded_output="$(realpath -- "$encoded_output")"

    if [[ -n "$recovery_output" ]]; then
        case "$encoded_output" in
            *.unverified) verified_output="${encoded_output%.unverified}" ;;
            *) die "recovered output lacks .unverified suffix: $encoded_output" ;;
        esac
        [[ ! -e "$verified_output" ]] || die "cannot recover because verified output already exists: $verified_output"
        run_rename_video "$run_dir" "$encoded_output" "$verified_output" || exit 1
        encoded_output="$verified_output"
        log "Recovered verified encode without re-encoding: $encoded_output"
    fi

    # Save the encoded state before MP4Box runs. If chapter muxing is
    # interrupted, the record names the already-encoded file for diagnosis;
    # only status=complete is eligible for an automatic skip.
    python3 - "$batch_record" "$input" "$input_size" "$input_mtime" \
        "$chapters" "$chapters_sha" "$encoded_output" encoded "$profile" "$avg_bitrate" "$policy" <<'PY'
import datetime, json, os, sys, tempfile
path, source, size, mtime, chapters, chapter_hash, output, status, profile, bitrate, policy = sys.argv[1:]
row = {
    "schema_version": 1,
    "status": status,
    "input": source,
    "input_size": int(size),
    "input_mtime": int(mtime),
    "chapters": chapters,
    "chapters_sha256": chapter_hash,
    "output": output,
    "profile": profile,
    "input_average_bitrate": int(bitrate),
    "policy": policy,
    "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
}
fd, tmp = tempfile.mkstemp(prefix=".record-", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(row, stream, indent=2)
        stream.write("\n")
    os.replace(tmp, path)
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    raise
PY

    embed_status=0
    embed_encoded_chapters "$transcript" "$encoded_output" "$input" encoded || embed_status=$?
    if (( embed_status == 2 )); then
        # Kept as .unverified, as enhance_video.sh keeps an output that
        # fails its checks, so a deferred failure resumes from it.
        run_rename_video "$run_dir" "$encoded_output" "$encoded_output.unverified" || exit 1
        $continue_failures \
            || die "the chaptered output's audio verification failed or could not complete; kept as: $encoded_output.unverified"
        defer_verification_failure "$encoded_output.unverified" 0 "chaptered output audio"
        continue
    fi
    (( embed_status == 0 )) || die "chapters were not embedded for: $input"

    python3 - "$batch_record" "$ENCODED_CHAPTER_LIST" <<'PY'
import datetime, json, os, sys, tempfile
path, applied = sys.argv[1:]
with open(path, encoding="utf-8") as stream:
    row = json.load(stream)
row["status"] = "complete"
row["chapters_applied"] = applied
row["updated_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
fd, tmp = tempfile.mkstemp(prefix=".record-", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(row, stream, indent=2)
        stream.write("\n")
    os.replace(tmp, path)
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    raise
PY
    completed=$((completed + 1))
    run_manifest_append "$run_dir" videos "$(run_json_string "$encoded_output")" || exit 1
    log "Complete, chaptered output: $encoded_output"
done 3<"$plan_file"

printf '\nBatch summary\n'
if $dry_run; then
    printf '  planned   %d\n' "$(( ${#inputs[@]} - skipped ))"
else
    printf '  completed %d\n' "$completed"
fi
printf '  skipped   %d\n' "$skipped"
printf '  verification failures deferred %d\n' "$verification_failures"
printf '  encoding failures deferred     %d\n' "$encoding_failures"
if (( verification_failures > 0 )); then
    printf '\n[ERROR] Completed the queue with deferred verification failures:\n' >&2
    printf '  %s\n' "${verification_failure_outputs[@]}" >&2
fi
if (( encoding_failures > 0 )); then
    printf '\n[ERROR] Completed the queue with deferred encoding failures:\n' >&2
    printf '  %s\n' "${encoding_failure_inputs[@]}" >&2
fi
if (( verification_failures > 0 || encoding_failures > 0 )); then
    printf '[ERROR] Inspect the failure records and persistent batch log before recovery.\n' >&2
    return 1
fi
if ! $dry_run; then run_manifest_finish "$run_dir" || exit 1; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
