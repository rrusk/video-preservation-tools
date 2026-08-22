#!/usr/bin/env bash
# ==============================================================================
# Script Name: sony_avchd_by_day.sh
# Description: Build a by-day view of an AVCHD camcorder's clips as relative
#              symlinks named for their embedded recording timestamp.
#
# A camcorder hard drive copied directly (rather than through the vendor's
# transfer utility) arrives as a flat STREAM directory of clips numbered in
# recording order — 00000.MTS, 00001.MTS, and so on — with no dates in the
# filenames. Every clip does carry its own recording time in the AVCHD stream
# as DateTimeOriginal, so grouping by day is a mechanical transform that needs
# no inference.
#
# This script performs that transform without touching the originals: the
# AVCHD tree stays byte-identical and intact, and the by-day tree is built
# entirely from relative symlinks. It is incremental and idempotent — correct
# links are kept, and nothing is ever copied, moved, renamed, or deleted.
#
# Link names follow the convention the downstream tools require:
#
#     sony.YYYYMMDD-HHMMSS.NNNNN.MTS
#
# where NNNNN is the camera's original clip number. create_daily_avchd_
# distribution.sh derives each chapter title from that timestamp, and
# check_daily_distribution.sh matches the same pattern when auditing, so a
# differently named link will be skipped by both.
#
# Usage:
#   sony_avchd_by_day.sh [OPTIONS]
#   sony_avchd_by_day.sh --help
#
# Requirements: exiftool, realpath (coreutils), bash >= 4.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

ORIGINAL_ARGS=("$@")

# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
SOURCE_DIR=""    # required: where the clips are cannot be guessed
TARGET_ROOT=""   # required: likewise where the per-day links belong
DRY_RUN=false

usage() {
    cat <<EOF
Usage: $0 --source DIR --target DIR [OPTIONS]

Group AVCHD camcorder clips by recording day using relative symlinks. Source
files are never copied, moved, renamed, or deleted.

Options:
  --source DIR    Required. Flat directory of .MTS clips, normally the
                  camera's AVCHD/BDMV/STREAM directory.
  --target DIR    Required. Root to build the per-day subdirectories under.
  --dry-run       Report the links that would be created and make no changes.
  --help, -h      Show this help.
  -V, --version   Show the version and exit.

Examples:
  $0 --source /media/CAMERA/AVCHD/BDMV/STREAM --target ~/sony-by-day --dry-run
  $0 --source /media/CAMERA/AVCHD/BDMV/STREAM --target ~/sony-by-day

Dependencies: exiftool, realpath.
EOF
}

while (($#)); do
    case $1 in
        --dry-run) DRY_RUN=true; shift ;;
        --source)
            [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for --source" >&2
                                echo "Try '$0 --help' for more information." >&2; exit 2; }
            SOURCE_DIR=$2; shift 2 ;;
        --target)
            [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for --target" >&2
                                echo "Try '$0 --help' for more information." >&2; exit 2; }
            TARGET_ROOT=$2; shift 2 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *)
            echo "[ERROR] Unknown argument: '$1'" >&2
            echo "Try '$0 --help' for more information." >&2
            exit 2 ;;
    esac
done
for required in "--source:$SOURCE_DIR" "--target:$TARGET_ROOT"; do
    [[ -n ${required#*:} ]] || {
        echo "[ERROR] ${required%%:*} DIR is required" >&2
        echo "Try '$0 --help' for more information." >&2
        exit 2
    }
done

for tool in exiftool realpath; do
    command -v "$tool" >/dev/null || {
        echo "[ERROR] Required command not found: $tool" >&2
        exit 1
    }
done

[[ -d "$SOURCE_DIR" ]] || {
    echo "[ERROR] Source directory does not exist: $SOURCE_DIR" >&2
    exit 1
}

RUN_DIR=""
if ! $DRY_RUN; then
    RUN_DIR="$(run_root "$PRESERVATION_ROOT")/$(run_make_id sony-by-day)"
    run_create "$RUN_DIR" >/dev/null || exit 1
    run_manifest_init "$RUN_DIR" index "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
    run_manifest_set "$RUN_DIR" sources "$(run_json_array "$SOURCE_DIR")" || exit 1
    run_record_artifact "$RUN_DIR" "$TARGET_ROOT" || exit 1
    run_begin_log "$RUN_DIR" || exit 1
fi

# Resolve both ends before computing the link bodies. Either may itself be a
# symlink into another filesystem (see docs/output-layout.md), and a relative
# link computed from an unresolved path would point somewhere that does not
# exist when followed from the day directory.
SOURCE_DIR=$(realpath -- "$SOURCE_DIR")
if [[ -e "$TARGET_ROOT" ]]; then
    [[ -d "$TARGET_ROOT" ]] || {
        echo "[ERROR] Target exists but is not a directory: $TARGET_ROOT" >&2
        exit 1
    }
    TARGET_ROOT=$(realpath -- "$TARGET_ROOT")
else
    target_parent=$(realpath -- "$(dirname -- "$TARGET_ROOT")")
    TARGET_ROOT="$target_parent/$(basename -- "$TARGET_ROOT")"
fi

echo "[INFO] Source clips: $SOURCE_DIR"
echo "[INFO] By-day root:  $TARGET_ROOT"
$DRY_RUN && echo "[INFO] Dry run — no links will be created."

scanned=0
created=0
existing=0
conflicts=0
metadata_errors=0

while IFS= read -r -d '' source_file; do
    ((scanned += 1))

    recorded_at=$(exiftool -q -q -s3 -DateTimeOriginal -d '%Y%m%d-%H%M%S' -- "$source_file")
    if [[ ! $recorded_at =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
        echo "[WARNING] No usable DateTimeOriginal: $source_file" >&2
        ((metadata_errors += 1))
        continue
    fi

    day=${recorded_at%-*}
    clock=${recorded_at#*-}
    source_name=$(basename -- "$source_file")
    clip_number=${source_name%.*}
    day_dir="$TARGET_ROOT/$day"
    link_path="$day_dir/sony.$day-$clock.$clip_number.MTS"
    # The day directory does not exist on the first run, and must remain absent
    # in --dry-run mode. Resolve the prospective path lexically so relative
    # link planning works without creating the destination first.
    relative_target=$(realpath -m --relative-to="$day_dir" -- "$source_file")

    if [[ -L "$link_path" ]]; then
        if [[ $(readlink -- "$link_path") == "$relative_target" ]]; then
            ((existing += 1))
        else
            echo "[WARNING] Conflict: $link_path points to $(readlink -- "$link_path")" >&2
            ((conflicts += 1))
        fi
        continue
    fi
    if [[ -e "$link_path" ]]; then
        echo "[WARNING] Conflict: non-symlink already exists: $link_path" >&2
        ((conflicts += 1))
        continue
    fi

    if $DRY_RUN; then
        printf 'Would link: %s -> %s\n' "$link_path" "$relative_target"
    else
        mkdir -p -- "$day_dir"
        ln -s -- "$relative_target" "$link_path"
    fi
    ((created += 1))
done < <(find "$SOURCE_DIR" -maxdepth 1 -type f -iname '*.mts' -print0 | sort -z)

printf 'Scanned:              %d video(s)\n' "$scanned"
if $DRY_RUN; then
    printf 'Would create:         %d link(s)\n' "$created"
else
    printf 'Created:              %d link(s)\n' "$created"
fi
printf 'Already current:      %d link(s)\n' "$existing"
printf 'Conflicts:            %d\n' "$conflicts"
printf 'Metadata errors:      %d\n' "$metadata_errors"

if ((conflicts > 0 || metadata_errors > 0)); then
    echo "[ERROR] Review the conflicts or metadata errors listed above." >&2
    exit 1
fi

[[ -z $RUN_DIR ]] || run_manifest_finish "$RUN_DIR"

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
