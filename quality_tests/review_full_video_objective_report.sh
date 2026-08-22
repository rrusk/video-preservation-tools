#!/usr/bin/env bash
# Review the sections with the greatest paired VMAF difference using the
# original encoded files directly in labelled side-by-side and wipe views.

{
main() {
set -euo pipefail

VERSION="1.0.0"

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }
usage() { cat <<'EOF'
Usage: review_full_video_objective_report.sh [OPTIONS] REPORT_DIR

Description:
  Plays the ranked sections from a full-video objective report using the
  original encoded files. Views are explicitly labelled; this is not a blind
  test. Each section loops until you change view, advance, or quit.

Arguments:
  REPORT_DIR            Directory containing review_sections.tsv.

Options:
  --pair N              Candidate pair to review (default: 1).
  --category NAME       difference (default), motion, or detail.
  --count N             Number of ranked sections (default: 0 = all).
  --view MODE           both (default), side, or wipe.
  --speed RATE          Playback speed (default: 1).
  --software-render     Use CPU decoding and X11 video output.
  -h, --help            Show help.
  -V, --version         Show the version and exit.

Controls:
  Space                 Pause or resume.
  r or Home             Replay the ranked section.
  s                     Show side-by-side view.
  w                     Show animated-wipe view.
  n or Enter            Next ranked section.
  p or Backspace        Previous ranked section.
  q or Esc              Quit.

Examples:
  review_full_video_objective_report.sh REPORT_DIR
  review_full_video_objective_report.sh --category motion REPORT_DIR
  review_full_video_objective_report.sh --count 10 --view wipe REPORT_DIR

Dependencies:
  mpv
EOF
}

REPORT_DIR=""
PAIR=1
CATEGORY=difference
COUNT=0
VIEW=both
SPEED=1
SOFTWARE_RENDER=false
while (( $# )); do
    case "$1" in
        --pair|--category|--count|--view|--speed)
            (( $# >= 2 )) || usage_error "$1 requires a value"
            case "$1" in
                --pair) PAIR=$2 ;; --category) CATEGORY=$2 ;; --count) COUNT=$2 ;;
                --view) VIEW=$2 ;; --speed) SPEED=$2 ;;
            esac
            shift 2 ;;
        --software-render) SOFTWARE_RENDER=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -*) usage_error "unknown option: $1" ;;
        *) [[ -z "$REPORT_DIR" ]] || usage_error "only one report directory may be given"
           REPORT_DIR=$1; shift ;;
    esac
done

[[ -n "$REPORT_DIR" ]] || usage_error "REPORT_DIR is required"
[[ "$PAIR" =~ ^[1-9][0-9]*$ ]] || usage_error "--pair must be a positive integer"
[[ "$CATEGORY" == difference || "$CATEGORY" == motion || "$CATEGORY" == detail ]] || \
    usage_error "--category must be difference, motion, or detail"
[[ "$COUNT" =~ ^[0-9]+$ ]] || usage_error "--count must be a non-negative integer"
[[ "$VIEW" == both || "$VIEW" == side || "$VIEW" == wipe ]] || usage_error "--view must be both, side, or wipe"
[[ "$SPEED" =~ ^(0*[.][0-9]+|[1-9][0-9]*([.][0-9]+)?)$ ]] || usage_error "--speed must be positive"
command -v mpv >/dev/null || die "mpv is required"
REPORT_DIR=$(readlink -f "$REPORT_DIR")
SECTIONS=$REPORT_DIR/review_sections.tsv
[[ -f "$SECTIONS" ]] || die "review sections not found: $SECTIONS"

WORK_DIR=$(mktemp -d /tmp/full-video-objective-review.XXXXXX)
trap 'rm -rf -- "$WORK_DIR"' EXIT INT TERM
ROWS=$WORK_DIR/rows.tsv
awk -F '\t' -v category="$CATEGORY" -v pair="$PAIR" \
    'NR > 1 && $1 == category && $2 == pair' "$SECTIONS" > "$ROWS"
TOTAL=$(wc -l < "$ROWS")
(( TOTAL > 0 )) || die "category $CATEGORY, pair $PAIR has no ranked sections"
if (( COUNT > 0 && COUNT < TOTAL )); then TOTAL=$COUNT; fi
mapfile -t REVIEW_ROWS < <(head -n "$TOTAL" "$ROWS")

ACTION_FILE=$WORK_DIR/action
LUA_FILE=$WORK_DIR/review.lua
cat > "$LUA_FILE" <<'LUA'
local action_file = os.getenv("OBJECTIVE_REVIEW_ACTION_FILE")
local segment_start = tonumber(os.getenv("OBJECTIVE_REVIEW_START") or "0")
local current_view = os.getenv("OBJECTIVE_REVIEW_VIEW") or "side"
local function finish(action)
    local file = io.open(action_file, "w")
    if file then file:write(action, "\n"); file:close() end
    mp.command("quit")
end
local function replay() mp.commandv("seek", tostring(segment_start), "absolute+exact") end
mp.add_forced_key_binding("n", "objective-next-n", function() finish("next") end)
mp.add_forced_key_binding("ENTER", "objective-next-enter", function() finish("next") end)
mp.add_forced_key_binding("p", "objective-previous-p", function() finish("previous") end)
mp.add_forced_key_binding("BS", "objective-previous-bs", function() finish("previous") end)
mp.add_forced_key_binding("s", "objective-side", function()
    if current_view ~= "side" then finish("side") end
end)
mp.add_forced_key_binding("w", "objective-wipe", function()
    if current_view ~= "wipe" then finish("wipe") end
end)
mp.add_forced_key_binding("r", "objective-replay-r", replay)
mp.add_forced_key_binding("HOME", "objective-replay-home", replay)
mp.add_forced_key_binding("q", "objective-quit-q", function() finish("quit") end)
mp.add_forced_key_binding("ESC", "objective-quit-esc", function() finish("quit") end)
LUA

index=0
if [[ "$VIEW" == wipe ]]; then current_view=wipe; else current_view=side; fi
while (( index < TOTAL )); do
    IFS=$'\t' read -r category pair rank start duration mean_score secondary_score peak_score \
        left_label right_label left_file right_file <<< "${REVIEW_ROWS[index]}"
    [[ -f "$left_file" && -f "$right_file" ]] || die "ranked input file is missing"
    end=$(awk -v start="$start" -v duration="$duration" 'BEGIN {
        n=split(start, p, ":"); seconds=p[n]+p[n-1]*60; if (n == 3) seconds+=p[1]*3600;
        printf "%.3f", seconds+duration
    }')
    start_seconds=$(awk -v start="$start" 'BEGIN {
        n=split(start, p, ":"); seconds=p[n]+p[n-1]*60; if (n == 3) seconds+=p[1]*3600;
        printf "%.3f", seconds
    }')
    frame_count=$(awk -v duration="$duration" 'BEGIN {printf "%d", duration*60000/1001+0.5}')
    (( frame_count > 1 )) || die "invalid section duration at rank $rank"
    last_frame=$((frame_count - 1))
    left_display=$left_label
    right_display=$right_label
    if [[ "$left_label" =~ _crf([0-9]+)_ ]]; then left_display="CRF ${BASH_REMATCH[1]}"; fi
    if [[ "$right_label" =~ _crf([0-9]+)_ ]]; then right_display="CRF ${BASH_REMATCH[1]}"; fi
    controls="Space pause | s side | w wipe | n/p section | r replay | q quit"

    if [[ "$current_view" == side ]]; then
        # These are full-length, already aligned inputs. Preserve their source
        # timestamps so mpv's absolute --start and A/B loop positions remain
        # on the same timeline; resetting PTS here makes a late --start appear
        # to be beyond the filtered stream.
        graph="[vid1][vid2]hstack=inputs=2[vo]"
        title="Rank ${rank}/${TOTAL} @ ${start} | SIDE: left ${left_display}, right ${right_display} | ${controls}"
    else
        select="if(lte(X\,W*N/${last_frame})\,A\,B)"
        graph="[vid1][vid2]blend=c0_expr='if(gte(Y\,H-20)*lt(abs(X-W*N/${last_frame})\,5)\,235\,${select})':c1_expr='if(gte(Y\,H-10)*lt(abs(X-W*N/${last_frame})\,3)\,128\,${select})':c2_expr='if(gte(Y\,H-10)*lt(abs(X-W*N/${last_frame})\,3)\,128\,${select})'[vo]"
        title="Rank ${rank}/${TOTAL} @ ${start} | WIPE: ${left_display} reveals over ${right_display} | ${controls}"
    fi
    if [[ "$category" == difference ]]; then
        metric_text="mean |delta VMAF| ${mean_score}, signed delta ${secondary_score}, peak ${peak_score}"
    elif [[ "$category" == motion ]]; then
        metric_text="mean motion2 ${mean_score}, peak ${peak_score}"
    else
        metric_text="mean spatial information ${mean_score}, mean luma ${secondary_score}, peak ${peak_score}"
    fi
    printf '\n%s, pair %s, rank %s/%s at %s: %s\n' \
        "$category" "$pair" "$rank" "$TOTAL" "$start" "$metric_text"
    printf '  View: %s  LEFT/A: %s  RIGHT/B: %s\n' "$current_view" "$left_label" "$right_label"
    printf '  s=side  w=wipe  n=next  p=previous  r=replay  q=quit\n'
    : > "$ACTION_FILE"
    RENDER_ARGS=(--vo=gpu --hwdec=auto-safe)
    [[ "$SOFTWARE_RENDER" != true ]] || RENDER_ARGS=(--vo=x11 --hwdec=no)
    OBJECTIVE_REVIEW_ACTION_FILE=$ACTION_FILE OBJECTIVE_REVIEW_START=$start_seconds \
        OBJECTIVE_REVIEW_VIEW=$current_view mpv \
        --no-config --audio=no --pause=no --keep-open=no --force-window=yes \
        --geometry=95%x90% --video-unscaled=no --osd-level=1 --speed="$SPEED" \
        --start="$start_seconds" --ab-loop-a="$start_seconds" --ab-loop-b="$end" \
        "${RENDER_ARGS[@]}" --title="$title" --script="$LUA_FILE" \
        --external-file="$right_file" --lavfi-complex="$graph" "$left_file" || true
    action=$(<"$ACTION_FILE")
    case "$action" in
        side) current_view=side ;;
        wipe) current_view=wipe ;;
        next) ((index += 1)); [[ "$VIEW" != wipe ]] || current_view=wipe ;;
        previous) if (( index > 0 )); then ((index -= 1)); fi ;;
        *) break ;;
    esac
done
printf '\nReview finished.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
