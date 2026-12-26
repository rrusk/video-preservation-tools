#!/usr/bin/env bash
# Review two CRF encodes of the lowest-scoring samples from a CRF quality run.

{
main() {
set -euo pipefail

VERSION="1.0.0"

SCRIPT_NAME=${0##*/}
RESULTS_DIR=""
LEFT_CRF=20
RIGHT_CRF=23
RANK_CRF=23
COUNT=5
BLIND=0
WIPE=0
TRIALS=10
BLIND_RESULTS=""
SOFTWARE_RENDER=0
PLAYBACK_SPEED=1

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS] RESULTS_DIR

Shows two encodes side by side in mpv, starting with the samples having the
lowest VMAF at the ranking CRF. Each segment loops until you advance it.

Options:
  --left-crf N     CRF shown on the left (default: 20)
  --right-crf N    CRF shown on the right (default: 23)
  --rank-crf N     Rank samples by this CRF's VMAF (default: 23)
  --count N        Review the N lowest-scoring samples (default: 5; 0 = all)
  --blind          Hide CRF assignments and collect A/B/no-difference responses
  --wipe           Blind full-frame movable wipe instead of side-by-side display
  --trials N       Blind trials per sample (default: 10; requires --blind)
  --results-file F Save blind assignments and responses to F
  --software-render Use CPU decoding and X11 software video output
  --speed RATE      Playback speed multiplier (default: 1; try 0.5)
  -h, --help       Show this help
  -V, --version    Show the version and exit.

mpv controls:
  Space            Pause/resume both videos
  r or Home        Replay the current segment from its first frame
  n or Enter       Advance to the next sample
  p or Backspace   Return to the previous sample
  q or Esc         End the review

Blind-mode controls:
  1                A (left) looks better
  2                B (right) looks better
  0                No detectable difference
  Left / Right     Move wipe boundary 5% (--wipe)

Example:
  $SCRIPT_NAME /tmp/hi8-crf-sweep
EOF
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }

while (($#)); do
    case $1 in
        --left-crf)  (($# >= 2)) || die "$1 requires a value"; LEFT_CRF=$2; shift 2 ;;
        --right-crf) (($# >= 2)) || die "$1 requires a value"; RIGHT_CRF=$2; shift 2 ;;
        --rank-crf)  (($# >= 2)) || die "$1 requires a value"; RANK_CRF=$2; shift 2 ;;
        --count)     (($# >= 2)) || die "$1 requires a value"; COUNT=$2; shift 2 ;;
        --blind)     BLIND=1; shift ;;
        --wipe)      WIPE=1; shift ;;
        --trials)    (($# >= 2)) || die "$1 requires a value"; TRIALS=$2; shift 2 ;;
        --results-file) (($# >= 2)) || die "$1 requires a value"; BLIND_RESULTS=$2; shift 2 ;;
        --software-render) SOFTWARE_RENDER=1; shift ;;
        --speed)      (($# >= 2)) || die "$1 requires a value"; PLAYBACK_SPEED=$2; shift 2 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)   usage; exit 0 ;;
        --)          shift; break ;;
        -*)          usage_error "unknown option: $1" ;;
        *)           [[ -z $RESULTS_DIR ]] || die "only one results directory may be given"
                     RESULTS_DIR=$1; shift ;;
    esac
done

[[ -n $RESULTS_DIR ]] || { usage >&2; exit 2; }
[[ $LEFT_CRF =~ ^[0-9]+$ ]] || die "--left-crf must be an integer"
[[ $RIGHT_CRF =~ ^[0-9]+$ ]] || die "--right-crf must be an integer"
[[ $RANK_CRF =~ ^[0-9]+$ ]] || die "--rank-crf must be an integer"
[[ $COUNT =~ ^[0-9]+$ ]] || die "--count must be a non-negative integer"
[[ $TRIALS =~ ^[1-9][0-9]*$ ]] || die "--trials must be a positive integer"
[[ $PLAYBACK_SPEED =~ ^(0*[.][0-9]+|[1-9][0-9]*([.][0-9]+)?)$ ]] || die "--speed must be a positive number"
((BLIND == 1)) || [[ $TRIALS == 10 && -z $BLIND_RESULTS ]] || die "--trials and --results-file require --blind"
((WIPE == 0 || BLIND == 1)) || die "--wipe requires --blind"
command -v mpv >/dev/null || die "mpv is required"
if ((WIPE == 1)); then command -v ffprobe >/dev/null || die "ffprobe is required for --wipe"; fi

RESULTS_DIR=$(readlink -f "$RESULTS_DIR")
[[ -d $RESULTS_DIR ]] || die "results directory does not exist: $RESULTS_DIR"

WORK_DIR=$(mktemp -d /tmp/crf-visual-review.XXXXXX)
trap 'rm -rf -- "$WORK_DIR"' EXIT INT TERM
RANKED_FILE=$WORK_DIR/ranked.tsv
ACTION_FILE=$WORK_DIR/action
LUA_FILE=$WORK_DIR/review.lua

# Format: VMAF, sample directory. Ignore incomplete/failed sample directories.
while IFS= read -r -d '' result_file; do
    sample_dir=${result_file%/results.tsv}
    sample_name=${sample_dir##*/}
    [[ $sample_name != *.failed-* ]] || continue
    left_file=$sample_dir/crf$LEFT_CRF/distribution.mp4
    right_file=$sample_dir/crf$RIGHT_CRF/distribution.mp4
    [[ -f $left_file && -f $right_file ]] || continue
    score=$(awk -F '\t' -v crf="$RANK_CRF" 'NR > 1 && $1 == crf { print $2; exit }' "$result_file")
    [[ $score =~ ^[0-9]+([.][0-9]+)?$ ]] || continue
    printf '%s\t%s\n' "$score" "$sample_dir"
done < <(find "$RESULTS_DIR" -mindepth 2 -maxdepth 2 -type f -name results.tsv -print0) \
    | sort -n -k1,1 > "$RANKED_FILE"

TOTAL=$(wc -l < "$RANKED_FILE")
((TOTAL > 0)) || die "no complete CRF $LEFT_CRF/$RIGHT_CRF sample pairs with CRF $RANK_CRF metrics found"
if ((COUNT > 0 && COUNT < TOTAL)); then
    TOTAL_SAMPLES=$COUNT
else
    TOTAL_SAMPLES=$TOTAL
fi
TOTAL=$TOTAL_SAMPLES
if ((BLIND == 1)); then TOTAL=$((TOTAL_SAMPLES * TRIALS)); fi

cat > "$LUA_FILE" <<'LUA'
local action_file = os.getenv("CRF_REVIEW_ACTION_FILE")
local blind = os.getenv("CRF_REVIEW_BLIND") == "1"
local wipe = os.getenv("CRF_REVIEW_WIPE") == "1"

local function finish(action)
    local file = io.open(action_file, "w")
    if file then
        file:write(action, "\n")
        file:close()
    end
    mp.command("quit")
end

local function replay()
    mp.commandv("seek", "0", "absolute+exact")
end

mp.add_forced_key_binding("n", "review-next-n", function() finish("next") end)
mp.add_forced_key_binding("ENTER", "review-next-enter", function() finish("next") end)
mp.add_forced_key_binding("p", "review-previous-p", function() finish("previous") end)
mp.add_forced_key_binding("BS", "review-previous-bs", function() finish("previous") end)
mp.add_forced_key_binding("r", "review-replay-r", replay)
mp.add_forced_key_binding("HOME", "review-replay-home", replay)
mp.add_forced_key_binding("q", "review-quit-q", function() finish("quit") end)
mp.add_forced_key_binding("ESC", "review-quit-esc", function() finish("quit") end)
if blind then
    mp.add_forced_key_binding("1", "review-vote-a", function() finish("vote_a") end)
    mp.add_forced_key_binding("2", "review-vote-b", function() finish("vote_b") end)
    mp.add_forced_key_binding("0", "review-vote-same", function() finish("no_difference") end)
end
if wipe then
    local function move_wipe(direction)
        local duration = mp.get_property_number("duration", 0)
        if duration <= 0 then return end
        local delta = duration * 0.05
        if direction == "left" then delta = -delta end
        mp.commandv("seek", tostring(delta), "relative+exact")
    end
    mp.add_forced_key_binding("LEFT", "review-wipe-left", function() move_wipe("left") end)
    mp.add_forced_key_binding("RIGHT", "review-wipe-right", function() move_wipe("right") end)
end
LUA

mapfile -t SAMPLE_ROWS < <(head -n "$TOTAL_SAMPLES" "$RANKED_FILE")
if ((BLIND == 1)); then
    if [[ -z $BLIND_RESULTS ]]; then
        BLIND_RESULTS=$RESULTS_DIR/blind-review-$(date +%Y%m%d_%H%M%S).tsv
    fi
    [[ -d $(dirname "$BLIND_RESULTS") ]] || die "blind-results parent directory does not exist"
    BLIND_WORK_RESULTS=$WORK_DIR/blind-results.tsv
    printf 'trial\tsample\tleft_crf\tright_crf\tresponse\tselected_crf\tcrf20_selected\n' > "$BLIND_WORK_RESULTS"
    printf '\nBlind review: assignments remain hidden until all trials finish.\n'

    # Balance left/right placement within each sample, then shuffle it. For an
    # odd trial count, continue parity across sample boundaries so --trials 1
    # alternates sides instead of putting LEFT_CRF on the left for every
    # sample. This prevents a screening pass from silently becoming unbalanced.
    BLIND_SWAPS=()
    for ((sample_number = 0; sample_number < TOTAL_SAMPLES; sample_number++)); do
        sample_swaps=()
        for ((trial = 0; trial < TRIALS; trial++)); do
            sample_swaps+=("$(((sample_number * TRIALS + trial) % 2))")
        done
        for ((trial = TRIALS - 1; trial > 0; trial--)); do
            swap_with=$((RANDOM % (trial + 1)))
            swap_value=${sample_swaps[trial]}
            sample_swaps[trial]=${sample_swaps[swap_with]}
            sample_swaps[swap_with]=$swap_value
        done
        BLIND_SWAPS+=("${sample_swaps[@]}")
    done
fi

index=0
quit_review=0
while ((index < TOTAL)); do
    if ((BLIND == 1)); then
        sample_index=$((index / TRIALS))
    else
        sample_index=$index
    fi
    IFS=$'\t' read -r score sample_dir <<< "${SAMPLE_ROWS[sample_index]}"
    sample=${sample_dir##*/}
    displayed_left_crf=$LEFT_CRF
    displayed_right_crf=$RIGHT_CRF
    if ((BLIND == 1 && BLIND_SWAPS[index] == 1)); then
        displayed_left_crf=$RIGHT_CRF
        displayed_right_crf=$LEFT_CRF
    fi
    left_file=$sample_dir/crf$displayed_left_crf/distribution.mp4
    right_file=$sample_dir/crf$displayed_right_crf/distribution.mp4
    left_score=$(awk -F '\t' -v crf="$LEFT_CRF" 'NR > 1 && $1 == crf { print $2; exit }' "$sample_dir/results.tsv")
    right_score=$(awk -F '\t' -v crf="$RIGHT_CRF" 'NR > 1 && $1 == crf { print $2; exit }' "$sample_dir/results.tsv")

    if ((BLIND == 1)); then
        printf '\nBlind trial %d/%d: %s\n' "$((index + 1))" "$TOTAL" "$sample"
        printf '  A=left, B=right. Assignments hidden.\n'
        if ((WIPE == 1)); then
            printf '  Space=pause  r/Home=replay  Left/Right=move wipe  1=A better  2=B better  0=no difference  q=quit\n'
            window_title="Blind wipe $((index + 1))/$TOTAL: A left of line | B right of line"
        else
            printf '  Space=pause  r/Home=replay  1=A better  2=B better  0=no difference  q=quit\n'
            window_title="Blind trial $((index + 1))/$TOTAL: A (LEFT) | B (RIGHT)"
        fi
    else
        printf '\nSample %d/%d: %s\n' "$((index + 1))" "$TOTAL" "$sample"
        printf '  Left:  CRF %s (VMAF %s)\n' "$LEFT_CRF" "$left_score"
        printf '  Right: CRF %s (VMAF %s)\n' "$RIGHT_CRF" "$right_score"
        printf '  Space=pause  r/Home=replay  n/Enter=next  p/Backspace=previous  q/Esc=quit\n'
        window_title="${sample}: LEFT CRF ${LEFT_CRF} | RIGHT CRF ${RIGHT_CRF}"
    fi

    if ((WIPE == 1)); then
        wipe_frames=$(ffprobe -v error -select_streams v:0 -count_packets \
            -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$left_file")
        [[ $wipe_frames =~ ^[0-9]+$ && $wipe_frames -gt 1 ]] || die "cannot count wipe frames: $left_file"
        wipe_last_frame=$((wipe_frames - 1))
        # Same proven frame-driven blend used by render_video_comparison.sh:
        # the boundary advances from x=0 to x=W as decoded frame N advances.
        # A small neutral-white tick at the bottom shows wipe position without
        # drawing a line through the comparison itself. Component expressions
        # use studio-range YUV white (Y=235, Cb/Cr=128).
        wipe_select="if(lte(X\,W*N/${wipe_last_frame})\,A\,B)"
        filter_graph="[vid1]setpts=PTS-STARTPTS[left];[vid2]setpts=PTS-STARTPTS[right];[left][right]blend=c0_expr='if(gte(Y\,H-20)*lt(abs(X-W*N/${wipe_last_frame})\,5)\,235\,${wipe_select})':c1_expr='if(gte(Y\,H-10)*lt(abs(X-W*N/${wipe_last_frame})\,3)\,128\,${wipe_select})':c2_expr='if(gte(Y\,H-10)*lt(abs(X-W*N/${wipe_last_frame})\,3)\,128\,${wipe_select})'[vo]"
    else
        filter_graph="[vid1]setpts=PTS-STARTPTS[left];[vid2]setpts=PTS-STARTPTS[right];[left][right]hstack=inputs=2[vo]"
    fi

    : > "$ACTION_FILE"
    RENDER_ARGS=(--vo=gpu --hwdec=auto-safe)
    if ((SOFTWARE_RENDER == 1)); then
        RENDER_ARGS=(--vo=x11 --hwdec=no)
    fi
    CRF_REVIEW_ACTION_FILE=$ACTION_FILE CRF_REVIEW_BLIND=$BLIND CRF_REVIEW_WIPE=$WIPE mpv \
        --no-config \
        --loop-file=inf \
        --keep-open=no \
        --audio=no \
        --osd-level=1 \
        --osd-on-seek=bar \
        --force-window=yes \
        --geometry=95%x90% \
        --video-unscaled=no \
        --speed="$PLAYBACK_SPEED" \
        "${RENDER_ARGS[@]}" \
        --title="$window_title" \
        --script="$LUA_FILE" \
        --external-file="$right_file" \
        --lavfi-complex="$filter_graph" \
        "$left_file" || true

    action=$(<"$ACTION_FILE")

    if ((BLIND == 1)); then
        selected_crf=""
        crf20_selected=""
        case $action in
            vote_a) selected_crf=$displayed_left_crf ;;
            vote_b) selected_crf=$displayed_right_crf ;;
            no_difference) selected_crf=none ;;
            *) quit_review=1; break ;;
        esac
        if [[ $selected_crf == 20 ]]; then crf20_selected=yes
        elif [[ $selected_crf == none ]]; then crf20_selected=not_applicable
        else crf20_selected=no
        fi
        printf '%d\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$((index + 1))" "$sample" "$displayed_left_crf" "$displayed_right_crf" \
            "$action" "$selected_crf" "$crf20_selected" >> "$BLIND_WORK_RESULTS"
        index=$((index + 1))
        continue
    fi
    case $action in
        next)     ((index += 1)) ;;
        previous) if ((index > 0)); then index=$((index - 1)); fi ;;
        *)        break ;;
    esac
done

if ((BLIND == 1)); then
    completed=$(awk 'END {print NR-1}' "$BLIND_WORK_RESULTS")
    chose_20=$(awk -F '\t' 'NR > 1 && $6 == 20 {n++} END {print n+0}' "$BLIND_WORK_RESULTS")
    chose_23=$(awk -F '\t' 'NR > 1 && $6 == 23 {n++} END {print n+0}' "$BLIND_WORK_RESULTS")
    no_difference=$(awk -F '\t' 'NR > 1 && $6 == "none" {n++} END {print n+0}' "$BLIND_WORK_RESULTS")
    mv "$BLIND_WORK_RESULTS" "$BLIND_RESULTS"
    printf '\nBlind review finished. Assignments revealed in: %s\n' "$BLIND_RESULTS"
    printf 'Responses: CRF 20 selected %d, CRF 23 selected %d, no difference %d (%d trials completed).\n' \
        "$chose_20" "$chose_23" "$no_difference" "$completed"
else
    printf '\nReview finished.\n'
fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
