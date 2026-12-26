#!/usr/bin/env bash
# Apply current Hi8 DV-capture annotations to matching distribution videos.

{
main() {
set -Eeuo pipefail

VERSION="1.0.0"

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHAPTERS_COMMAND="$SCRIPT_DIR/chapters.sh"

usage() {
    cat <<'EOF'
Usage:
  hi8dv_batch_apply_chapters.sh --target-dir DIR [--annotations-root DIR]
                                  [--target-prefix PREFIX]

Apply chapters from ANNOTATIONS_ROOT/<stem>.annotations/chapters.txt to every
matching TARGET_DIR/<stem>*.mp4 or TARGET_DIR/<stem>*.mkv whose embedded
chapters do not already match. ANNOTATIONS_ROOT defaults to the current
directory. TARGET_DIR is required. File formats are detected automatically,
and a target directory may contain both MP4 and MKV files. If annotation stems
overlap, the longest matching stem is used.

With --target-prefix, only MP4/MKV basenames beginning with PREFIX are
considered. This is useful when TARGET_DIR also contains unrelated videos.

Annotation sets without a target video are reported and skipped. Targets with
timelines incompatible with their corresponding ANNOTATIONS_ROOT/<stem>.dv are
also reported and skipped. Any other error stops the batch immediately.

Options:
      --target-prefix PREFIX
                        Restrict targets by basename prefix (for example hi8_).
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.
EOF
}

die() {
    printf '[ERROR] %s\n' "$*" >&2
    print_summary "FAILED"
    exit 1
}

log() { printf '[INFO] %s\n' "$*"; }

ANNOTATIONS_ROOT="$PWD"
TARGET_DIR=""
TARGET_PREFIX=""
while (( $# > 0 )); do
    case "$1" in
        --annotations-root)
            (( $# >= 2 )) || { printf '[ERROR] --annotations-root requires a directory\n' >&2; usage >&2; exit 2; }
            ANNOTATIONS_ROOT="$2"
            shift 2
            ;;
        --annotations-root=*)
            ANNOTATIONS_ROOT="${1#*=}"
            shift
            ;;
        --target-dir)
            (( $# >= 2 )) || { printf '[ERROR] --target-dir requires a directory\n' >&2; usage >&2; exit 2; }
            TARGET_DIR="$2"
            shift 2
            ;;
        --target-dir=*)
            TARGET_DIR="${1#*=}"
            shift
            ;;
        --target-prefix)
            (( $# >= 2 )) || { printf '[ERROR] --target-prefix requires a value\n' >&2; usage >&2; exit 2; }
            TARGET_PREFIX="$2"
            shift 2
            ;;
        --target-prefix=*)
            TARGET_PREFIX="${1#*=}"
            shift
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '[ERROR] Unknown argument: %s\n' "$1" >&2
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
    esac
done

[[ -n "$TARGET_DIR" ]] || { printf '[ERROR] --target-dir is required\n' >&2; usage >&2; exit 2; }
[[ "$TARGET_PREFIX" != */* ]] || { printf '[ERROR] --target-prefix must be a basename prefix, not a path\n' >&2; exit 2; }
ANNOTATIONS_ROOT="${ANNOTATIONS_ROOT%/}"
TARGET_DIR="${TARGET_DIR%/}"

[[ -d "$ANNOTATIONS_ROOT" ]] || { printf '[ERROR] Annotations root not found: %s\n' "$ANNOTATIONS_ROOT" >&2; exit 1; }
[[ -d "$TARGET_DIR" ]] || { printf '[ERROR] Target directory not found: %s\n' "$TARGET_DIR" >&2; exit 1; }
[[ -x "$CHAPTERS_COMMAND" ]] || { printf '[ERROR] Chapter command is not executable: %s\n' "$CHAPTERS_COMMAND" >&2; exit 1; }
command -v ffprobe >/dev/null 2>&1 || { printf '[ERROR] ffprobe not found (sudo apt install ffmpeg)\n' >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { printf '[ERROR] python3 not found\n' >&2; exit 1; }

declare -a TARGETS=()
declare -a CHAPTER_FILES=()
declare -a DV_SOURCES=()
declare -a STATES=()
declare -a SKIPPED_ANNOTATIONS=()
declare -a SKIPPED_VIDEOS=()
declare -A SELECTED_ANNOTATIONS=()

TOTAL_TARGETS=0
MAPPED=0
UP_TO_DATE=0
UPDATED=0
SKIPPED=0
SKIPPED_VIDEO_COUNT=0
PENDING=0
CURRENT_TARGET=""
SUMMARY_PRINTED=0

print_summary() {
    local outcome="$1"
    (( SUMMARY_PRINTED == 0 )) || return 0
    SUMMARY_PRINTED=1
    printf '\nBatch summary: %s\n' "$outcome"
    printf '  Target video files:          %d\n' "$TOTAL_TARGETS"
    printf '  Mapped to annotations:       %d\n' "$MAPPED"
    printf '  Already current:             %d\n' "$UP_TO_DATE"
    printf '  Updated and validated:       %d\n' "$UPDATED"
    printf '  Pending when stopped:        %d\n' "$PENDING"
    printf '  Target videos skipped:       %d\n' "$SKIPPED_VIDEO_COUNT"
    printf '  Annotation sets skipped:     %d\n' "$SKIPPED"
    if (( ${#SKIPPED_VIDEOS[@]} > 0 )); then
        printf '  Skipped target videos:\n'
        printf '    %s\n' "${SKIPPED_VIDEOS[@]}"
    fi
    if (( ${#SKIPPED_ANNOTATIONS[@]} > 0 )); then
        printf '  Skipped annotation sets:\n'
        printf '    %s\n' "${SKIPPED_ANNOTATIONS[@]}"
    fi
    if [[ -n "$CURRENT_TARGET" && "$outcome" == "FAILED" ]]; then
        printf '  Failed target:               %s\n' "$CURRENT_TARGET"
    fi
}

unexpected_error() {
    local status=$?
    local line="$1"
    trap - ERR
    printf '[ERROR] Unexpected command failure at line %s (status %d).\n' "$line" "$status" >&2
    print_summary "FAILED"
    exit "$status"
}
trap 'unexpected_error "$LINENO"' ERR

chapters_match() {
    local video="$1"
    local chapter_file="$2"
    local dv_source="$3"
    python3 - "$video" "$chapter_file" "$dv_source" <<'PY'
import json
import re
import subprocess
import sys

video_path, chapter_path, dv_path = sys.argv[1:]
pattern = re.compile(r"^CHAPTER(\d+)(NAME)?=(.*)$")
entries = {}
order = []

try:
    with open(chapter_path, encoding="utf-8") as source:
        for line_number, raw_line in enumerate(source, 1):
            line = raw_line.rstrip("\r\n")
            if not line:
                continue
            match = pattern.match(line)
            if not match:
                raise ValueError(f"line {line_number} is not valid OGM chapter syntax")
            number, is_name, value = match.groups()
            if number not in entries:
                entries[number] = {}
                order.append(number)
            field = "title" if is_name else "time"
            if field in entries[number]:
                raise ValueError(f"chapter {number} has more than one {field}")
            entries[number][field] = value.strip()

    if not order:
        raise ValueError("chapter file contains no chapters")

    expected = []
    previous_start = -1.0
    for number in order:
        entry = entries[number]
        if "time" not in entry or "title" not in entry:
            raise ValueError(f"chapter {number} is missing a time or title")
        timestamp = entry["time"]
        time_match = re.fullmatch(r"(\d+):(\d+):(\d+)\.(\d+)", timestamp)
        if not time_match:
            raise ValueError(f"chapter {number} has invalid time {timestamp!r}")
        hours, minutes, seconds, fraction = time_match.groups()
        if int(minutes) >= 60 or int(seconds) >= 60:
            raise ValueError(f"chapter {number} has invalid time {timestamp!r}")
        start = (
            int(hours) * 3600
            + int(minutes) * 60
            + int(seconds)
            + int(fraction.ljust(3, "0")[:3]) / 1000.0
        )
        if start <= previous_start:
            raise ValueError("chapter times are not strictly increasing")
        previous_start = start
        expected.append((start, entry["title"]))

    def probe(path, show_chapters=False):
        command = ["ffprobe", "-v", "error", "-show_format", "-of", "json"]
        if show_chapters:
            command.append("-show_chapters")
        command.append(path)
        result = subprocess.run(
            command, check=False, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True,
        )
        if result.returncode != 0:
            detail = result.stderr.strip() or "unknown ffprobe error"
            raise ValueError(f"ffprobe could not read {path}: {detail}")
        return json.loads(result.stdout)

    video_probe = probe(video_path, show_chapters=True)
    dv_probe = probe(dv_path)
    duration = float(video_probe["format"]["duration"])
    dv_duration = float(dv_probe["format"]["duration"])
    duration_difference = duration - dv_duration
    if abs(duration_difference) > 0.100:
        print(
            f"SKIP: target duration {duration:.3f}s differs from DV duration "
            f"{dv_duration:.3f}s by {duration_difference:+.3f}s (limit ±0.100s)"
        )
        raise SystemExit(3)
    if expected[-1][0] > duration + 0.002:
        print(
            f"SKIP: last chapter starts at {expected[-1][0]:.3f}s, "
            f"beyond video duration {duration:.3f}s"
        )
        raise SystemExit(3)

    actual = video_probe.get("chapters", [])
    if len(actual) != len(expected):
        print(f"MISMATCH: expected {len(expected)} chapters, found {len(actual)}")
        raise SystemExit(1)

    for index, ((expected_start, expected_title), chapter) in enumerate(zip(expected, actual), 1):
        actual_start = float(chapter["start_time"])
        actual_title = chapter.get("tags", {}).get("title", "")
        if abs(actual_start - expected_start) > 0.002:
            print(
                f"MISMATCH: chapter {index} start is {actual_start:.6f}, "
                f"expected {expected_start:.3f}"
            )
            raise SystemExit(1)
        if actual_title != expected_title:
            print(
                f"MISMATCH: chapter {index} title is {actual_title!r}, "
                f"expected {expected_title!r}"
            )
            raise SystemExit(1)

    print(f"MATCH: {len(expected)} chapters")
except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError) as exc:
    print(f"ERROR: {exc}", file=sys.stderr)
    raise SystemExit(2)
PY
}

# daily_chapters.sh leaves a *.daily-chapters-recovery.* symlink and
# annotations directory beside a video while an edit is pending, and a pending
# edit can outlive the session that started it. Neither is a batch target: the
# symlink is a second name for a video already in this list, and the directory
# belongs to that one interrupted session rather than to the DV annotations.
shopt -s nullglob
target_videos=()
annotation_dirs=()
for candidate in "$TARGET_DIR"/"$TARGET_PREFIX"*.mp4 \
                 "$TARGET_DIR"/"$TARGET_PREFIX"*.mkv; do
    case "${candidate##*/}" in *.daily-chapters-recovery.*) continue ;; esac
    target_videos+=( "$candidate" )
done
for candidate in "$ANNOTATIONS_ROOT"/*.annotations; do
    case "${candidate##*/}" in *.daily-chapters-recovery.*) continue ;; esac
    annotation_dirs+=( "$candidate" )
done
unset candidate
shopt -u nullglob
TOTAL_TARGETS=${#target_videos[@]}
(( TOTAL_TARGETS > 0 )) || die "No MP4 or MKV files found in $TARGET_DIR"

has_mp4=0
has_mkv=0
for target in "${target_videos[@]}"; do
    case "$target" in
        *.mp4) has_mp4=1 ;;
        *.mkv) has_mkv=1 ;;
    esac
done
(( has_mp4 == 0 )) || command -v MP4Box >/dev/null 2>&1 || die "MP4Box not found (install it with install_gpac.sh, at the top of this repository)"
(( has_mkv == 0 )) || command -v mkvpropedit >/dev/null 2>&1 || die "mkvpropedit not found (sudo apt install mkvtoolnix)"

log "Preflighting $TOTAL_TARGETS target video file(s)..."

# Map from each target rather than claiming targets one annotation set at a
# time. A revised source name can extend an earlier one (for example,
# capture_new_trim versus capture). Both are syntactic prefix matches for an
# encoded filename, but the longest matching stem is the specific source that
# produced it.
for target in "${target_videos[@]}"; do
    target_name="$(basename -- "$target")"
    best_annotations=""
    best_stem=""

    for annotations in "${annotation_dirs[@]}"; do
        chapter_file="$annotations/chapters.txt"
        [[ -f "$chapter_file" ]] || continue
        stem="$(basename -- "$annotations")"
        stem="${stem%.annotations}"
        if [[ "$target_name" == "${stem}.mp4" || "$target_name" == "${stem}.mkv" ||
              "$target_name" == "${stem}_"*.mp4 || "$target_name" == "${stem}_"*.mkv ]]; then
            if (( ${#stem} > ${#best_stem} )); then
                best_annotations="$annotations"
                best_stem="$stem"
            fi
        fi
    done

    [[ -n "$best_annotations" ]] || \
        die "Target video has no matching annotations/chapters.txt: $target"

    chapter_file="$best_annotations/chapters.txt"
    dv_source="$ANNOTATIONS_ROOT/${best_stem}.dv"
    [[ -f "$dv_source" ]] || die "Matching DV source not found for target video: $dv_source"

    SELECTED_ANNOTATIONS["$best_annotations"]=1
    TARGETS+=( "$target" )
    CHAPTER_FILES+=( "$chapter_file" )
    DV_SOURCES+=( "$dv_source" )
    (( ++MAPPED ))
done

for annotations in "${annotation_dirs[@]}"; do
    [[ -f "$annotations/chapters.txt" ]] || continue
    [[ -n "${SELECTED_ANNOTATIONS[$annotations]:-}" ]] && continue
    stem="$(basename -- "$annotations")"
    SKIPPED_ANNOTATIONS+=( "${stem%.annotations}" )
    (( ++SKIPPED ))
done

(( MAPPED == TOTAL_TARGETS )) || die "Internal mapping error: mapped $MAPPED of $TOTAL_TARGETS target video files"

for index in "${!TARGETS[@]}"; do
    target="${TARGETS[$index]}"
    chapter_file="${CHAPTER_FILES[$index]}"
    dv_source="${DV_SOURCES[$index]}"
    comparison=""
    if comparison=$(chapters_match "$target" "$chapter_file" "$dv_source"); then
        STATES+=( "current" )
        (( ++UP_TO_DATE ))
        log "Current: $(basename -- "$target") ($comparison)"
    else
        status=$?
        if (( status == 1 )); then
            STATES+=( "update" )
            (( ++PENDING ))
            log "Needs update: $(basename -- "$target") ($comparison)"
        elif (( status == 3 )); then
            STATES+=( "skip" )
            (( ++SKIPPED_VIDEO_COUNT ))
            SKIPPED_VIDEOS+=( "$(basename -- "$target"): ${comparison#SKIP: }" )
            log "Skipping incompatible timeline: $(basename -- "$target") (${comparison#SKIP: })"
        else
            die "Preflight validation failed for $target"
        fi
    fi
done

log "Preflight complete: $UP_TO_DATE current, $PENDING to update, $SKIPPED_VIDEO_COUNT target video(s) skipped, $SKIPPED annotation set(s) skipped."

for index in "${!TARGETS[@]}"; do
    [[ "${STATES[$index]}" == "update" ]] || continue
    CURRENT_TARGET="${TARGETS[$index]}"
    chapter_file="${CHAPTER_FILES[$index]}"
    dv_source="${DV_SOURCES[$index]}"
    log "Updating: $(basename -- "$CURRENT_TARGET")"
    if ! "$CHAPTERS_COMMAND" apply --yes "$CURRENT_TARGET" "$chapter_file"; then
        die "Chapter application failed; batch stopped immediately"
    fi
    comparison=""
    if ! comparison=$(chapters_match "$CURRENT_TARGET" "$chapter_file" "$dv_source"); then
        die "Post-application chapter comparison failed: ${comparison:-no details available}"
    fi
    (( ++UPDATED ))
    PENDING=$((PENDING - 1))
    log "Completed: $(basename -- "$CURRENT_TARGET") ($comparison)"
    CURRENT_TARGET=""
done

print_summary "SUCCESS"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
