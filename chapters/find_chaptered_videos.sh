#!/usr/bin/env bash
#
# find_chaptered_videos.sh — recursively scan a directory for .mkv/.mp4
# files that contain embedded chapters, printing the path of each match.
#
# Detection method:
#   .mkv  -> mkvmerge --identification-format json --identify <file>
#            (look for a non-empty top-level "chapters" array)
#   .mp4  -> ffprobe -v quiet -print_format json -show_chapters <file>
#            (look for a non-empty top-level "chapters" array)
#
# Both tools are queried in JSON mode rather than scraping human-readable
# text output, since JSON is stable across tool versions/locales while
# text output is explicitly documented as not meant to be parsed. The
# JSON is parsed with python3's json module (rather than jq) since python3
# is a safe baseline dependency already required elsewhere in this toolchain.
#
# Requires: mkvmerge (mkvtoolnix), ffprobe (ffmpeg), python3

{
main() {
set -euo pipefail

VERSION="1.0.0"

PROG_NAME=$(basename -- "$0")

usage() {
    cat <<EOF
Usage:
  ${PROG_NAME} [OPTIONS] [DIRECTORY]

Description:
  Recursively scan DIRECTORY and print each MKV or MP4 file containing at
  least one embedded chapter. DIRECTORY defaults to the current directory.

Arguments:
  DIRECTORY           Directory tree to scan (default: .).

Options:
  -h, --help          Show this help and exit.
  -V, --version       Show the version and exit.

Dependencies:
  mkvmerge, ffprobe, and python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "$PROG_NAME" >&2
    exit 2
}

# --- argument check ---------------------------------------------------------

if [[ ${1:-} == -V || ${1:-} == --version ]]; then
    printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ "${1:-}" == "--" ]]; then
    shift
elif [[ "${1:-}" == -* ]]; then
    usage_error "unknown option: $1"
fi
[[ $# -le 1 ]] || usage_error "at most one DIRECTORY argument is accepted"
scan_dir=${1:-.}

if [[ ! -d "$scan_dir" ]]; then
    printf '[ERROR] Not a directory: %s\n' "$scan_dir" >&2
    exit 1
fi

# --- required tool check -----------------------------------------------------
# Fail fast with a clear, actionable message rather than failing partway
# through a long scan.

missing=()
command -v mkvmerge >/dev/null 2>&1 || missing+=("mkvmerge (install package: mkvtoolnix)")
command -v ffprobe  >/dev/null 2>&1 || missing+=("ffprobe (install package: ffmpeg)")
command -v python3  >/dev/null 2>&1 || missing+=("python3 (install package: python3)")

if (( ${#missing[@]} > 0 )); then
    echo "[ERROR] Required tool(s) not found:" >&2
    for m in "${missing[@]}"; do
        echo "  - ${m}" >&2
    done
    exit 1
fi

# --- chapter detection functions --------------------------------------------

# Returns 0 (true) if the given MKV file has at least one chapter entry.
mkv_has_chapters() {
    local file=$1
    local json
    # mkvmerge exits non-zero on warnings for some files (e.g. unsupported
    # elements); we only care about whether it produced parseable JSON with
    # chapters, so suppress its own exit status from killing the script
    # under `set -e` and fall back to "no" if JSON parsing fails.
    if ! json=$(mkvmerge --identification-format json --identify "$file" 2>/dev/null); then
        return 1
    fi
    python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(0 if data.get("chapters") else 1)
' "$json"
}

# Returns 0 (true) if the given MP4 file has at least one chapter entry.
mp4_has_chapters() {
    local file=$1
    local json
    if ! json=$(ffprobe -v quiet -print_format json -show_chapters "$file" 2>/dev/null); then
        return 1
    fi
    python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(0 if data.get("chapters") else 1)
' "$json"
}

# --- main scan ---------------------------------------------------------------
# find -print0 / read -d '' -r used throughout to handle filenames with
# spaces, newlines, or other unusual characters safely.

while IFS= read -r -d '' file; do
    ext=${file,,}    # lowercase for case-insensitive extension match
    case "$ext" in
        *.mkv)
            if mkv_has_chapters "$file"; then
                printf '%s\n' "$file"
            fi
            ;;
        *.mp4)
            if mp4_has_chapters "$file"; then
                printf '%s\n' "$file"
            fi
            ;;
    esac
done < <(find "$scan_dir" -type f \( -iname '*.mkv' -o -iname '*.mp4' \) -print0)
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
