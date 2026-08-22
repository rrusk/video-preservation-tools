#!/usr/bin/env bash
# Unified public interface for chapter viewing, editing, and application.

{
main() {
set -euo pipefail

VERSION="1.0.0"

local script_dir command
script_dir="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'EOF'
Usage:
  chapters.sh COMMAND [OPTIONS] MEDIA [CHAPTER_FILE]
  chapters.sh [VIEWER_OPTIONS] MEDIA

Commands:
  viewer-edit   View the media and edit chapters interactively in mpv.
  text-edit     Edit existing chapter titles and times without playing media.
  apply         Apply annotation chapters to an MKV or MP4. With CHAPTER_FILE,
                apply that standalone list to either container.

Run 'chapters.sh COMMAND --help' for command-specific options and examples.
When COMMAND is omitted, viewer-edit is used.

Examples:
  chapters.sh viewer-edit capture.dv
  chapters.sh capture.dv
  chapters.sh viewer-edit --new video.mp4
  chapters.sh text-edit capture.dv
  chapters.sh apply finished-video.mp4
  chapters.sh apply video.mkv chapters.txt
  chapters.sh apply video.mp4 chapters.txt

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

(( $# > 0 )) || { usage; exit 2; }
command="$1"
shift

case "$command" in
    viewer-edit) exec "$script_dir/libexec/viewer.sh" "$@" ;;
    text-edit)   exec "$script_dir/libexec/text.sh" "$@" ;;
    apply)       exec "$script_dir/libexec/apply.sh" "$@" ;;
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help|help) usage ;;
    *) exec "$script_dir/libexec/viewer.sh" "$command" "$@" ;;
esac
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
