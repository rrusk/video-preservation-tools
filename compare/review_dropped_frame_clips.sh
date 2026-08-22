#!/usr/bin/env bash
# Review paired *_WORKING.mp4 / *_COMPLETE.mp4 dropped-frame clips in order.
{
main() {
set -euo pipefail

VERSION="1.0.0"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DUAL_COMPARE="$SCRIPT_DIR/dual_compare.sh"
SOFTWARE_RENDER=false
SCREEN=""
BLEND_MODE="grainextract"
DIFF_MODE=false
FROM_FRAME=0
DRY_RUN=false
INPUTS=()

usage() {
    cat <<'EOF'
Usage:
  review_dropped_frame_clips.sh [OPTIONS] CLIP_DIR

Description:
  Walk through capture*_WORKING.mp4 / capture*_COMPLETE.mp4 pairs in capture
  order using dual_compare.sh's ordinary aligned dual-window viewer. Press q
  to close the current pair and advance to the next; Ctrl-C stops.

Arguments:
  CLIP_DIR                 One per-video directory produced with
                           render_dropped_frames.py --clips.

Options:
  --from FRAME             Begin at this capture frame or the next one.
  --blend-mode MODE        grainextract (default) or difference.
  --diff                   Use the optional single-window side-by-side/difference
                           viewer instead of the ordinary dual-window viewer.
  --screen NAME            Place the comparison viewer on this xrandr output.
  --software-render        Use software rather than GPU rendering.
  --dual-compare PATH      Alternate dual_compare.sh implementation.
  --dry-run                Print the ordered comparisons without launching mpv.
  -h, --help               Show this help and exit.
  -V, --version            Show the version and exit.

Controls:
  Space                    Pause or resume.
  , / .                    Step backward or forward one frame while paused.
  m / M                    Mute both / unmute both.
  q                        Quit this pair and advance to the next.
  Ctrl-C                   Stop reviewing.

Audio:
  WORKING is mixed to the left ear and COMPLETE to the right ear. Headphones
  make clicks, skips, or other differences easier to localize.

Examples:
  review_dropped_frame_clips.sh dropped_frames/tape
  review_dropped_frame_clips.sh --diff CLIP_DIR
  review_dropped_frame_clips.sh --software-render --from 87643 CLIP_DIR
  review_dropped_frame_clips.sh --dry-run CLIP_DIR

Dependencies:
  dual_compare.sh and its mpv, ffmpeg, ffprobe, python3, and xdg-open dependencies.
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

while (($#)); do
    case $1 in
        --from)
            (($# >= 2)) || usage_error "--from requires a frame number"
            [[ $2 =~ ^[0-9]+$ ]] || usage_error "--from must be zero or greater"
            FROM_FRAME=$2; shift 2 ;;
        --blend-mode)
            (($# >= 2)) || usage_error "--blend-mode requires a value"
            [[ $2 == grainextract || $2 == difference ]] \
                || usage_error "--blend-mode must be grainextract or difference"
            BLEND_MODE=$2; shift 2 ;;
        --diff) DIFF_MODE=true; shift ;;
        --screen)
            (($# >= 2)) || usage_error "--screen requires a name"
            SCREEN=$2; shift 2 ;;
        --software-render) SOFTWARE_RENDER=true; shift ;;
        --dual-compare)
            (($# >= 2)) || usage_error "--dual-compare requires a path"
            DUAL_COMPARE=$2; shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --) shift; INPUTS+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

((${#INPUTS[@]} == 1)) || usage_error "exactly one CLIP_DIR is required"
CLIP_DIR=${INPUTS[0]}
[[ -d $CLIP_DIR ]] || { printf '[ERROR] Clip directory not found: %s\n' "$CLIP_DIR" >&2; exit 1; }
[[ -x $DUAL_COMPARE ]] \
    || { printf '[ERROR] dual_compare.sh is not executable: %s\n' "$DUAL_COMPARE" >&2; exit 1; }

shopt -s nullglob
complete_clips=("$CLIP_DIR"/capture*_COMPLETE.mp4)
working_clips=("$CLIP_DIR"/capture*_WORKING.mp4)
shopt -u nullglob
((${#complete_clips[@]})) \
    || { printf '[ERROR] No capture*_COMPLETE.mp4 clips found in: %s\n' "$CLIP_DIR" >&2; exit 1; }

declare -A expected_working=()
for complete in "${complete_clips[@]}"; do
    expected_working[${complete%_COMPLETE.mp4}_WORKING.mp4]=1
done
for working in "${working_clips[@]}"; do
    [[ -n ${expected_working[$working]-} ]] \
        || { printf '[ERROR] COMPLETE partner missing for: %s\n' "$working" >&2; exit 1; }
done

selected=()
for complete in "${complete_clips[@]}"; do
    base=${complete##*/capture}
    frame=${base%%_*}
    ((10#$frame >= FROM_FRAME)) || continue
    working=${complete%_COMPLETE.mp4}_WORKING.mp4
    [[ -f $working ]] \
        || { printf '[ERROR] WORKING partner missing for: %s\n' "$complete" >&2; exit 1; }
    selected+=("$complete")
done
((${#selected[@]})) \
    || { printf '[ERROR] No clip pairs at or after capture frame %d\n' "$FROM_FRAME" >&2; exit 1; }

# These generated pairs always start at offset zero, and a walk through them
# keeps nothing: --no-save leaves unused any comparison session that happens
# to share their basenames, saves none, and asks nothing between pairs.
printf 'Dropped-frame clip review: %d pair(s)\n' "${#selected[@]}"
printf '  WORKING audio: left ear    COMPLETE audio: right ear\n'
printf '  q advances to the next pair; Ctrl-C stops the sequence.\n'
$DIFF_MODE && printf '  Tab toggles side-by-side/difference view.\n'
printf '\n'

number=0
for complete in "${selected[@]}"; do
    number=$((number + 1))
    working=${complete%_COMPLETE.mp4}_WORKING.mp4
    base=${complete##*/capture}
    frame=${base%%_*}
    printf '[%d/%d] capture frame %s\n' "$number" "${#selected[@]}" "$frame"
    printf '  WORKING  %s\n' "$working"
    printf '  COMPLETE %s\n' "$complete"
    if $DRY_RUN; then
        continue
    fi
    command=(
        "$DUAL_COMPARE" --aligned --no-save
        --left-label "WORKING — gap" --right-label "COMPLETE — recovered frame"
    )
    $DIFF_MODE && command+=(--diff --blend-mode "$BLEND_MODE")
    $SOFTWARE_RENDER && command+=(--software-render)
    [[ -z $SCREEN ]] || command+=(--screen "$SCREEN")
    command+=("$working" "$complete")
    "${command[@]}"
    printf '\n'
done

printf 'Review complete: %d pair(s).\n' "${#selected[@]}"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # parse the complete script before executing main
