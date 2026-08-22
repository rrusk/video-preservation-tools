#!/bin/bash
# ==============================================================================
# Script Name: play_dv.sh
# Description: Quick-look playback of a raw DV file with correct
#              deinterlacing applied automatically, so you don't have to
#              remember mpv's --vf=bwdif=mode=1:parity=1:deint=0 syntax every
#              time you want to scrub a tape to find a test location.
#
#              DV from FireWire/Digital8 capture is always BFF on NTSC
#              regardless of what (if anything) the container reports --
#              the same shortcut already used by video_processing/enhance_video.sh and
#              dual_compare.sh's probe_interlaced(). This script only
#              recognises that one case; it does not attempt the fuller
#              field-order detection chain those scripts use for non-DV
#              sources (DVD, VHS captures, etc.) -- see Scope below.
#
# Scope:
#   Detects DV by file extension (.dv, case-insensitive) OR by codec name
#   (dvvideo, via ffprobe) -- whichever the input actually is, so a DV
#   stream in a non-.dv container (e.g. .avi) is still caught correctly.
#   Anything else is passed to mpv with mpv's own plain --deinterlace flag
#   (yadif, no parity control) rather than guessing a parity this script
#   has no reliable way to determine for a non-DV source -- see
#   video_processing/enhance_video.sh's probe_video.py-mirrored detection chain if you need
#   correct parity on a non-DV file.
#
# Usage:
#   ./play_dv.sh <file> [mpv-options...]
#   Any extra arguments are passed through to mpv verbatim (e.g. --start=5:00).
#
# Dependencies: mpv, ffprobe
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  dv_play.sh [OPTIONS] FILE [MPV_OPTION ...]

Description:
  Play DV with field-rate BFF deinterlacing and a controlled mpv key map.
  Additional arguments after FILE are passed directly to mpv.

Arguments:
  FILE                  Video to play.
  MPV_OPTION            Additional mpv option, such as --start=5:00.

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Controls:
  Space pause; arrows seek; Page Up/Down chapters; comma/period frame step;
  d deinterlace; m mute; f fullscreen; h toggle help; q quit.

Dependencies:
  mpv and ffprobe
EOF
}

{
main() {
set -euo pipefail

VERSION="1.0.0"

if [[ ${1:-} == -V || ${1:-} == --version ]]; then
    printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then usage; exit 0; fi
[[ "${1:-}" != "--" ]] || shift
if [[ $# -eq 0 ]]; then
    echo "[ERROR] FILE is required." >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi
if [[ "$1" == -* ]]; then
    echo "[ERROR] Unknown option before FILE: $1" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi

if ! command -v mpv >/dev/null 2>&1; then
    echo "[ERROR] mpv not found." >&2
    exit 1
fi
if ! command -v ffprobe >/dev/null 2>&1; then
    echo "[ERROR] ffprobe not found." >&2
    exit 1
fi

FILE="$1"
shift

if [[ ! -f "$FILE" ]]; then
    echo "[ERROR] File not found: $FILE" >&2
    exit 1
fi

# Quick-look playback still uses an explicit, predictable input map. Keep the
# standard mpv meanings for supported controls while excluding undocumented
# defaults, personal input.conf bindings, and the OSC seek bar.
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dv_play.XXXXXX")
MPV_INPUT="$WORK_DIR/input.conf"
HELP_LUA="$WORK_DIR/help.lua"
cleanup() {
    local status=$?
    trap - EXIT
    rm -rf -- "$WORK_DIR"
    exit "$status"
}
trap cleanup EXIT
cat > "$MPV_INPUT" <<'EOF'
SPACE cycle pause
LEFT seek -5
RIGHT seek 5
DOWN seek -60
UP seek 60
PGUP add chapter 1
PGDWN add chapter -1
Shift+PGUP seek 600
Shift+PGDWN seek -600
, frame-back-step
. frame-step
[ multiply speed 1/1.1
] multiply speed 1.1
{ multiply speed 0.5
} multiply speed 2.0
BS set speed 1.0
d cycle deinterlace
m cycle mute
9 add volume -2
0 add volume 2
f cycle fullscreen
i script-binding stats/display-stats
h script-message dv-play-toggle-help
q quit
EOF
cat > "$HELP_LUA" <<'EOF'
local help_visible = false

mp.register_script_message("dv-play-toggle-help", function()
    help_visible = not help_visible
    if help_visible then
        mp.set_osd_ass(1280, 720, [[{\an7\pos(20,20)\fs24\bord2}
Space pause/resume\NArrows seek    PgUp/PgDn chapter    Shift+Pg 10 minutes\N
,/. frame step    [/] speed    d deinterlace    m mute\N
f fullscreen    i statistics    h hide help    q quit]])
    else
        mp.set_osd_ass(1280, 720, "")
    end
end)
EOF

MPV_CONTROL_OPTIONS=(
    --no-input-default-bindings
    --osc=no
    --input-conf="$MPV_INPUT"
    --script="$HELP_LUA"
)

IS_DV=false

# Extension check first -- cheap, and catches the common case without
# needing ffprobe at all.
case "${FILE,,}" in
    *.dv) IS_DV=true ;;
esac

# Codec check second -- catches a DV stream in a non-.dv container (e.g. an
# .avi captured via dvgrab), and is also the authoritative check if the
# extension was something unexpected. Only runs if the extension check
# didn't already settle it, since ffprobe has a real (if small) cost.
if [[ "$IS_DV" == false ]]; then
    CODEC=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || echo "unknown")
    if [[ "$CODEC" == dv* ]]; then
        IS_DV=true
    fi
fi

if [[ "$IS_DV" == true ]]; then
    echo "[play_dv] DV source detected -- playing with bwdif BFF deinterlace."
    mpv "${MPV_CONTROL_OPTIONS[@]}" --vf=bwdif=mode=1:parity=1:deint=0 "$FILE" "$@"
else
    echo "[play_dv] Not a DV source -- playing with mpv's plain --deinterlace"
    echo "          (no parity control; for correct parity on a non-DV"
    echo "          interlaced source, use video_processing/enhance_video.sh's detection"
    echo "          chain or dual_compare.sh instead of this quick-look tool)."
    mpv "${MPV_CONTROL_OPTIONS[@]}" --deinterlace=yes "$FILE" "$@"
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
