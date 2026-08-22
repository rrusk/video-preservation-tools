#!/usr/bin/env bash
#
# extract_chapters.sh - Walk a directory tree and build a single text
# document listing the chapter markers (timestamp + title) found in
# every .mp4/.m4v/.mkv file, as reported by `mediainfo --Full`.
#
# Output format (plain text), one block per file:
#
#   ==========================================================
#   /full/path/to/video.mp4
#   ==========================================================
#   00:00:00.000  Prelude
#   00:00:14.515  16) V-6
#   ...
#
# Files with no chapter menu are still listed, with a note saying so,
# so the report doubles as a completeness check across the archive.
#
# Requires: mediainfo (https://mediaarea.net/en/MediaInfo)
#
{
main() {
set -euo pipefail

VERSION="1.0.0"

# ---------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------
output_file="chapters_report.txt"
extensions="mp4,m4v,mkv"
sort_by_suffix=0
sort_pattern=""
default_sort_pattern='[A-Za-z]+[0-9]+$'
force=0

usage() {
    cat <<'EOF'
Usage:
  extract_chapters_from_videos.sh [OPTIONS] [DIRECTORY]

Description:
  Build one text report containing the embedded chapter timestamps and titles
  from supported videos below DIRECTORY. Files without chapters are included.
  DIRECTORY defaults to the current directory.

Arguments:
  DIRECTORY                 Directory tree to scan (default: .).

Options:
  -o, --output FILE         Output report (default: ./chapters_report.txt).
  -e, --extensions LIST     Comma-separated extensions without dots
                            (default: mp4,m4v,mkv).
  -s, --sort-suffix         Sort sibling files by a trailing letter-and-number
                            suffix such as VV160.
  -S, --sort-pattern REGEX  Sort siblings by the trailing digits matched by
                            the supplied extended regular expression.
  -f, --force               Replace an existing output report.
  -h, --help                Show this help and exit.
  -V, --version             Show the version and exit.

Examples:
  extract_chapters_from_videos.sh archive/
  extract_chapters_from_videos.sh -o chapters.txt -s archive/
  extract_chapters_from_videos.sh --sort-pattern 'VV[0-9]+' archive/

Dependencies:
  mediainfo
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ---------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------
POSITIONAL=()
while (( $# )); do
    case "$1" in
        -o|--output)
            (( $# >= 2 )) || usage_error "$1 requires a file"
            output_file="$2"; shift 2 ;;
        -e|--extensions)
            (( $# >= 2 )) || usage_error "$1 requires a list"
            extensions="$2"; shift 2 ;;
        -s|--sort-suffix)
            sort_by_suffix=1; sort_pattern="$default_sort_pattern"; shift ;;
        -S|--sort-pattern)
            (( $# >= 2 )) || usage_error "$1 requires a regular expression"
            sort_by_suffix=1; sort_pattern="$2"; shift 2 ;;
        -f|--force) force=1; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; POSITIONAL+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done

(( ${#POSITIONAL[@]} <= 1 )) || usage_error "at most one DIRECTORY argument is accepted"

root_dir="${POSITIONAL[0]:-.}"

if [[ ! -d "$root_dir" ]]; then
    printf '[ERROR] Not a directory: %s\n' "$root_dir" >&2
    exit 1
fi

if ! command -v mediainfo >/dev/null 2>&1; then
    echo "[ERROR] Required tool not found: mediainfo (sudo apt install mediainfo)" >&2
    exit 1
fi

output_dir=$(dirname -- "$output_file")
output_base=$(basename -- "$output_file")
[[ -d "$output_dir" ]] || { printf '[ERROR] Output directory does not exist: %s\n' "$output_dir" >&2; exit 1; }
if [[ -e "$output_file" && "$force" -ne 1 ]]; then
    printf '[ERROR] Output already exists: %s (use --force to replace it)\n' "$output_file" >&2
    exit 1
fi

# ---------------------------------------------------------------------
# Build the `find` -iname expression from the extension list, e.g.
# "mp4,m4v,mkv" -> ( -iname "*.mp4" -o -iname "*.m4v" -o -iname "*.mkv" )
# ---------------------------------------------------------------------
IFS=',' read -r -a ext_array <<< "$extensions"
find_expr=()
for ext in "${ext_array[@]}"; do
    if [[ ${#find_expr[@]} -gt 0 ]]; then
        find_expr+=(-o)
    fi
    find_expr+=(-iname "*.${ext}")
done

# ---------------------------------------------------------------------
# Parse the "Menu" section of `mediainfo --Full` output for one file
# and print "HH:MM:SS.mmm<TAB>Title" lines, one chapter per line.
#
# mediainfo --Full sections are separated by blank lines and look like:
#
#     General
#     Complete name                  : foo.mp4
#     ...
#     <blank line>
#     Menu
#     Menu For                       : 1,2
#     00:00:00.000                   : Prelude
#     00:00:14.515                   : 16) V-6
#     <blank line>
#
# We extract only lines inside the "Menu" block whose key matches a
# timestamp pattern, and skip non-timestamp keys such as "Menu For".
# ---------------------------------------------------------------------
parse_chapters() {
    local file="$1"

    mediainfo --Full -- "$file" 2>/dev/null | awk '
        BEGIN { in_menu = 0 }
        # A blank line ends whatever section we were in.
        /^[[:space:]]*$/ { in_menu = 0; next }
        # Section header lines have no " : " separator and start at
        # column 1 with no leading whitespace (e.g. "General", "Menu").
        /^[A-Za-z]/ && $0 !~ / : / {
            in_menu = ($0 ~ /^Menu([[:space:]]|$)/)
            next
        }
        in_menu {
            # Split on the first " : " to get key/value.
            sep = index($0, " : ")
            if (sep == 0) next
            key = substr($0, 1, sep - 1)
            val = substr($0, sep + 3)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
            # Only emit lines whose key is a timestamp HH:MM:SS.mmm
            if (key ~ /^[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$/) {
                print key "\t" val
            }
        }
    '
}

# ---------------------------------------------------------------------
# Extract the numeric sort key from a filename's suffix, per the active
# -s/-S pattern. The pattern is matched against the filename with its
# extension removed (the "stem"), so a $ anchor in the pattern lines up
# with the end of the meaningful name rather than the end of the raw
# filename. Prints the digit run found, or nothing if the pattern
# doesn't match (caller treats "no match" as sort-last).
# ---------------------------------------------------------------------
suffix_sort_key() {
    local name="$1"
    local stem="${name%.*}"
    local match

    # Match the pattern against the filename stem (extension stripped),
    # so a pattern anchored with $ lines up with "end of the meaningful
    # name" rather than "end of string including the extension".
    match="$(grep -E -o "$sort_pattern" <<< "$stem" | tail -n 1)" || true
    [[ -z "$match" ]] && return 0

    # Keep only the trailing run of digits from the match as the key.
    if [[ "$match" =~ ([0-9]+)$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
    return 0
}

# ---------------------------------------------------------------------
# Main: walk the tree, write the combined report.
# ---------------------------------------------------------------------
tmp_file="$(mktemp "${output_dir%/}/.${output_base}.XXXXXX")"
cleanup() {
    local status=$?
    trap - EXIT
    rm -f -- "$tmp_file"
    exit "$status"
}
trap cleanup EXIT

file_count=0
chapter_file_count=0

{
    printf 'Chapter report for: %s\n' "$root_dir"
    printf 'Generated: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf 'Extensions scanned: %s\n' "$extensions"
    if [[ "$sort_by_suffix" -eq 1 ]]; then
        printf 'Sort order: numeric suffix, pattern: %s\n' "$sort_pattern"
    fi
    printf '\n'
} > "$tmp_file"

# Collect matching files (NUL-delimited, alphabetically sorted) into an
# array first, so we can optionally re-order them by suffix before the
# per-file rendering pass below.
video_files=()
while IFS= read -r -d '' video_file; do
    video_files+=("$video_file")
done < <(find "$root_dir" -type f \( "${find_expr[@]}" \) -print0 | sort -z)

if [[ "$sort_by_suffix" -eq 1 ]]; then
    # Build "dirname<TAB>bucket<TAB>sortkey<TAB>original_index" lines and
    # sort by dirname first (so the directory tree's relative order is
    # preserved exactly as before), then by bucket/sortkey within each
    # directory. This means suffix sorting only ever reorders files
    # against their siblings in the same directory -- it never moves a
    # file from one subdirectory's group into another's.
    #
    # Using the array index (rather than the filename) as the payload
    # avoids any ambiguity from tabs/newlines that might appear in a
    # directory or file name.
    keyed_lines=()
    for i in "${!video_files[@]}"; do
        dir="$(dirname -- "${video_files[$i]}")"
        key="$(suffix_sort_key "$(basename -- "${video_files[$i]}")")"
        if [[ -z "$key" ]]; then
            # Sort-last bucket within this directory: prefix 1, so it
            # sorts after all matched files (prefix 0) that share the
            # same directory, preserving original order within the
            # bucket via the index itself.
            keyed_lines+=("$dir	1	9999999999	$i")
        else
            keyed_lines+=("$dir	0	$key	$i")
        fi
    done

    sorted_files=()
    while IFS=$'\t' read -r _dir _bucket _key idx; do
        sorted_files+=("${video_files[$idx]}")
    done < <(printf '%s\n' "${keyed_lines[@]}" | sort -t $'\t' -k1,1 -k2,2n -k3,3n)

    video_files=("${sorted_files[@]}")
fi

for video_file in "${video_files[@]}"; do
    file_count=$((file_count + 1))

    {
        printf '==========================================================\n'
        printf '%s\n' "$video_file"
        printf '==========================================================\n'
    } >> "$tmp_file"

    chapters="$(parse_chapters "$video_file")"

    if [[ -n "$chapters" ]]; then
        chapter_file_count=$((chapter_file_count + 1))
        # Reformat tab-separated "timestamp<TAB>title" into aligned
        # "timestamp  title" lines.
        printf '%s\n' "$chapters" | awk -F'\t' '{ printf "%s  %s\n", $1, $2 }' >> "$tmp_file"
    else
        printf '(no chapter menu found)\n' >> "$tmp_file"
    fi

    printf '\n' >> "$tmp_file"
done

{
    printf '==========================================================\n'
    printf 'Summary: %d file(s) scanned, %d with chapter menus\n' \
        "$file_count" "$chapter_file_count"
} >> "$tmp_file"

chmod 0644 -- "$tmp_file"
mv -f -- "$tmp_file" "$output_file"
trap - EXIT

printf '[INFO] Wrote report for %d file(s) (%d with chapters) to: %s\n' \
    "$file_count" "$chapter_file_count" "$output_file"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
