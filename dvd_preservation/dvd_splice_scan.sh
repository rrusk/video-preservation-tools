#!/bin/bash
# dvd_splice_scan.sh -- Screen a video for candidate foreign-content splice
# points: places where the visual content changes abruptly AND the audio
# character changes abruptly at close to the same moment.
#
# This is a screening tool, not a detector. It narrows a long video down to a
# short list of timestamps worth checking by eye in mpv, rather than scrubbing
# the whole file cold. Expect some false positives: both signals are
# heuristics, which is why a candidate is only HIGH-CONFIDENCE when both agree.
#
# It looks for a different defect from the corruption scan in dvd_extract.sh
# and dvd_transcode.sh: a clean splice of valid-but-wrong footage decodes
# perfectly, so a decode-error scan cannot see it.
#
# See dvd_preservation/README.md for how the two signals work, why both must
# agree, how --audio-ratio was calibrated, and why aspectralstats is not used.
#
# Usage:
#   dvd_splice_scan.sh [OPTIONS] <input_video>
#
# Options:
#   --scene-threshold N   Scene-cut sensitivity, 0.0-1.0. Default: 0.3
#                         Lower = more visual candidates and more false
#                         positives; higher = only the starkest changes.
#   --audio-window SEC    Audio analysis window length, greater than 0.
#                         Default: 1.0
#                         Shorter localizes a change more precisely but is
#                         noisier; longer is steadier but blurs the moment.
#   --audio-ratio N       Flag a window when its zero-crossing rate differs
#                         from the preceding ~10s median by this multiple.
#                         Default and enforced floor: 3.0. A smaller value is
#                         refused rather than silently raised to the floor.
#   --match-window SEC    How close a visual and an audio hit must be to
#                         count as one HIGH-CONFIDENCE candidate. Default: 2.0
#   -o, --output FILE     Report path. Default: <input_stem>_splice_scan.txt
#   -h, --help            Show this help and exit.
#   -V, --version         Show the version and exit.
#
# Output:
#   A text report listing HIGH-CONFIDENCE candidates (both signals agree --
#   check these first) and, separately, the raw single-signal hits for
#   reference when the high-confidence list comes up empty.
#
# Dependencies:
#   Required: ffmpeg, python3
#

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    sed -n '2,/^set -euo/{ /^set -euo/d; s/^# \{0,1\}//; p }' "$0"
    exit "${1:-0}"
}

# ==============================================================================
# Defaults
# ==============================================================================
INPUT_VIDEO=""
OUTPUT_FILE=""
SCENE_THRESHOLD="0.3"
AUDIO_WINDOW="1.0"
AUDIO_RATIO="3.0"
MATCH_WINDOW="2.0"

# ==============================================================================
# Argument parsing
# ==============================================================================
# Every one of these values is interpolated into an awk or ffmpeg expression
# further down, so a value that is not a number is a way to run code, not
# merely a way to get a wrong answer. They are checked here, once, before
# anything is built out of them.
usage_error() {  # usage_error <message>
    printf '[ERROR] %s\n' "$1" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# Syntax and domain are checked together. Syntax alone still lets through
# values the tool cannot act on -- an audio window of 0 used to pass parsing,
# start a scan, and fail several seconds later -- and values outside a
# documented range that were then silently clamped, so the printed plan
# disagreed with what actually ran.
require_number() {  # require_number <option> <value> <min> <max|-> <min-exclusive>
    local option="$1" value="$2" min="$3" max="$4" exclusive="$5"
    [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || \
        usage_error "$option requires a non-negative number, got: $value"
    local bound_phrase="at least"
    [[ "$exclusive" == 1 ]] && bound_phrase="greater than"
    awk -v v="$value" -v lo="$min" -v ex="$exclusive" \
        'BEGIN { exit !(ex == "1" ? v > lo : v >= lo) }' || \
        usage_error "$option must be $bound_phrase $min, got: $value"
    [[ "$max" == - ]] || awk -v v="$value" -v hi="$max" 'BEGIN { exit !(v <= hi) }' || \
        usage_error "$option must be at most $max, got: $value"
}

_NEXT=""
while [[ $# -gt 0 ]]; do
    if [[ -n "$_NEXT" ]]; then
        case "$_NEXT" in
            output) OUTPUT_FILE="$1" ;;
            scene_threshold) require_number --scene-threshold "$1" 0 1 ""
                             SCENE_THRESHOLD="$1" ;;
            audio_window)    require_number --audio-window "$1" 0 - 1
                             AUDIO_WINDOW="$1" ;;
            # 3.0 is the floor the analysis clamps to; refusing a smaller value
            # is more honest than accepting one and reporting it in the plan
            # while silently using 3.
            audio_ratio)     require_number --audio-ratio "$1" 3 - ""
                             AUDIO_RATIO="$1" ;;
            match_window)    require_number --match-window "$1" 0 - ""
                             MATCH_WINDOW="$1" ;;
        esac
        _NEXT=""
        shift
        continue
    fi
    case "$1" in
        -o|--output)         _NEXT="output" ;;
        --scene-threshold)    _NEXT="scene_threshold" ;;
        --audio-window)       _NEXT="audio_window" ;;
        --audio-ratio)        _NEXT="audio_ratio" ;;
        --match-window)       _NEXT="match_window" ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)   usage 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run with --help for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT_VIDEO" ]]; then
                INPUT_VIDEO="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                exit 1
            fi ;;
    esac
    shift
done

# An option whose value never arrived -- "input.mpg --audio-window" -- would
# otherwise be dropped silently and the default used in its place.
[[ -z "$_NEXT" ]] || usage_error "--${_NEXT//_/-} requires a value"

if [[ -z "$INPUT_VIDEO" ]]; then
    echo "[ERROR] <input_video> is required."
    echo "Run with --help for usage."
    exit 1
fi
if [[ ! -f "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Input video not found: $INPUT_VIDEO"
    exit 1
fi

INPUT_STEM="${INPUT_VIDEO%.*}"
if [[ -z "$OUTPUT_FILE" ]]; then
    OUTPUT_FILE="${INPUT_STEM}_splice_scan.txt"
fi

# ==============================================================================
# Dependency check
# ==============================================================================
echo "--- Checking dependencies ---"
HAVE_FFMPEG=0;  command -v ffmpeg  >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_PYTHON3=0; command -v python3 >/dev/null 2>&1 && HAVE_PYTHON3=1
[[ $HAVE_FFMPEG  -eq 1 ]] && echo "  [OK]   ffmpeg          -- scene/audio analysis (required)" \
    || echo "  [MISS] ffmpeg          -- sudo apt install ffmpeg"
[[ $HAVE_PYTHON3 -eq 1 ]] && echo "  [OK]   python3         -- candidate matching (required)" \
    || echo "  [MISS] python3         -- sudo apt install python3"
echo ""
if [[ $HAVE_FFMPEG -eq 0 || $HAVE_PYTHON3 -eq 0 ]]; then
    echo "[ERROR] Required packages missing."
    exit 1
fi

echo "--- Plan ---"
echo "  Input            : $INPUT_VIDEO"
echo "  Scene threshold   : $SCENE_THRESHOLD"
echo "  Audio window      : ${AUDIO_WINDOW}s"
echo "  Audio ratio       : $AUDIO_RATIO"
echo "  Match window      : +/- ${MATCH_WINDOW}s"
echo "  Report            : $OUTPUT_FILE"
echo ""

# ==============================================================================
# Visual scan -- scene-cut candidate timestamps.
#
# select='gt(scene,N)' assigns every frame a 0..1 "scene" score (how much
# the picture changed from the previous frame) and passes through only
# frames above the threshold; showinfo then prints each passed frame's
# exact pts_time. This is a long-standing, widely available part of
# ffmpeg's select filter, not a recent addition.
#
# NOTE this is a heuristic, not a reliable detector on its own -- ffmpeg's
# built-in scene-cut scoring is widely reported to miss real cuts and flag
# false ones depending on content (motion, lighting, camera work). That
# unreliability is exactly why this script never trusts it alone; see the
# cross-check step below.
# ==============================================================================
echo "--- Scanning for visual scene changes ---"
VISUAL_LOG=$(mktemp /tmp/dvd_splice_scan_visual_XXXXXX.log)
ffmpeg -i "$INPUT_VIDEO" -vf "select='gt(scene,${SCENE_THRESHOLD})',showinfo" \
    -f null - 2>&1 | tee "$VISUAL_LOG" | grep -c "pts_time" || true
VISUAL_TIMES=$(grep -oE "pts_time:[0-9.]+" "$VISUAL_LOG" | cut -d: -f2 || true)
VISUAL_COUNT=$(echo "$VISUAL_TIMES" | grep -c . || true)
rm -f "$VISUAL_LOG"
echo "  Found $VISUAL_COUNT visual scene-change candidate(s)."
echo ""

# ==============================================================================
# Audio scan -- windows where Zero_crossings_rate departs sharply from the
# recent rolling average, as a proxy for "the music/audio character just
# changed." See header for why Zero_crossings_rate (astats, old/stable)
# was used instead of aspectralstats (frequency-domain, but ffmpeg 5.0+
# only -- confirmed not available on a 4.4.2 system).
# ==============================================================================
echo "--- Scanning for audio character changes ---"
AUDIO_LOG=$(mktemp /tmp/dvd_splice_scan_audio_XXXXXX.log)
ffmpeg -i "$INPUT_VIDEO" -af \
    "asetnsamples=n=$(awk -v w="$AUDIO_WINDOW" 'BEGIN{printf "%d", 44100*w}'),astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.1.Zero_crossings_rate" \
    -f null - 2>&1 | tee "$AUDIO_LOG" >/dev/null
AUDIO_ZCR_SEQ=$(grep "Zero_crossings_rate" "$AUDIO_LOG" | sed -E 's/.*Zero_crossings_rate=([0-9.]+).*/\1/' || true)
rm -f "$AUDIO_LOG"
AUDIO_COUNT_RAW=$(echo "$AUDIO_ZCR_SEQ" | grep -c . || true)
echo "  Captured $AUDIO_COUNT_RAW audio window(s)."
echo ""

# ==============================================================================
# Cross-check and report -- done in Python for straightforward sequence
# processing (rolling average, ratio test, nearest-match search) rather
# than fragile shell arithmetic over two potentially large lists.
# ==============================================================================
echo "--- Cross-checking visual and audio candidates ---"
REPORT=$(python3 - "$AUDIO_WINDOW" "$AUDIO_RATIO" "$MATCH_WINDOW" "$INPUT_VIDEO" \
    <<PYEOF
import sys

audio_window = float(sys.argv[1])
audio_ratio = float(sys.argv[2])
match_window = float(sys.argv[3])
input_video = sys.argv[4]

visual_raw = """$VISUAL_TIMES"""
audio_raw = """$AUDIO_ZCR_SEQ"""

visual_times = sorted(float(t) for t in visual_raw.split() if t.strip())

zcr = [float(v) for v in audio_raw.split() if v.strip()]
# Drop the final window: it is very likely a short, partial window (the
# file's last fraction of a second, not a full audio_window's worth of
# samples) -- confirmed directly that this produces a spurious, sharp
# "change" at end-of-stream that is purely an edge artifact, not a real
# audio transition.
if len(zcr) > 1:
    zcr = zcr[:-1]

# Flag windows whose value differs sharply from a PAST block's median,
# with a dead-zone gap between the past block and the current point so a
# transition in progress never contaminates its own baseline.
#
# This replaces an earlier short-rolling-average approach, confirmed
# directly (against real programme audio, not synthetic test tones)
# to be unworkable: real music's Zero_crossings_rate swings across nearly
# its whole observed range from one musical phrase to another (in the
# calibration source, stdev was over 80% of the mean), so a
# short, fast-adapting average chased ordinary musical variation almost
# as eagerly as it caught genuine splices, firing hundreds of times.
#
# A longer past-block median is far less reactive to brief musical
# variation, and comparing against a ratio threshold (>=3x or <=1/3, not
# the old 1.8x) only fires on the kind of stark, sustained level change a
# genuinely different audio source produces -- confirmed directly against
# a real splice that produces roughly a 15-20x swing, comfortably clear
# of this threshold while ordinary phrase-to-phrase music variation is
# not.
import statistics

block_windows = max(3, int(round(10.0 / audio_window)))   # ~10s of audio_window-sized windows
gap_windows = max(1, int(round(2.0 / audio_window)))       # ~2s dead zone
flag_ratio = max(audio_ratio, 3.0)

audio_hits = []
for i in range(block_windows + gap_windows, len(zcr)):
    past = zcr[max(0, i - block_windows - gap_windows):i - gap_windows]
    if len(past) < 3:
        continue
    past_med = statistics.median(past)
    cur = zcr[i]
    if past_med <= 0.01:
        continue
    ratio = cur / past_med
    if ratio >= flag_ratio or ratio <= 1.0 / flag_ratio:
        audio_hits.append(i * audio_window)

# Merge audio hits that are close together into single events -- a
# sustained change can still flag for several consecutive windows right
# at its onset before settling into the new, now-stable level.
merged_audio = []
for t in audio_hits:
    if merged_audio and t - merged_audio[-1] <= audio_window * (gap_windows + 2):
        continue
    merged_audio.append(t)

# Cross-check: pair up visual and audio hits by GLOBAL closest-distance
# first (not a greedy left-to-right scan over visual hits), so a visual
# hit doesn't claim a distant audio hit just because it happened to be
# considered first, leaving a closer, more correct pairing for a
# different visual hit unmatched. Confirmed directly that the naive
# greedy version mismatched an ordinary visual-only cut against an
# unrelated audio change from a different, nearby real event.
all_pairs = []
for vi, vt in enumerate(visual_times):
    for ai, at in enumerate(merged_audio):
        d = abs(at - vt)
        if d <= match_window:
            all_pairs.append((d, vi, ai))
all_pairs.sort()

used_visual = set()
used_audio = set()
high_confidence = []
for d, vi, ai in all_pairs:
    if vi in used_visual or ai in used_audio:
        continue
    used_visual.add(vi)
    used_audio.add(ai)
    high_confidence.append((visual_times[vi], merged_audio[ai]))

def fmt(s):
    h = int(s // 3600); m = int((s % 3600) // 60); sec = s % 60
    return f"{h:02d}:{m:02d}:{sec:06.3f}"

lines = []
lines.append("=" * 60)
lines.append("  dvd_splice_scan.sh report")
lines.append("=" * 60)
lines.append(f"  Input: {input_video}")
lines.append("")
lines.append(f"  HIGH-CONFIDENCE candidates (visual + audio agree): {len(high_confidence)}")
lines.append("  Check these first in mpv -- most likely splice points.")
lines.append("-" * 60)
if high_confidence:
    for vt, at in sorted(high_confidence):
        lines.append(f"    ~{fmt(vt)}  (visual cut at {fmt(vt)}, audio change at {fmt(at)})")
else:
    lines.append("    (none -- see single-signal candidates below; the")
    lines.append("     defect may be subtler than either signal alone, or")
    lines.append("     --match-window may need widening)")
lines.append("")
lines.append(f"  Visual-only candidates (scene cut, no nearby audio change): {len(visual_times) - len(high_confidence)}")
lines.append("  Usually ordinary content (camera angle, new figure) -- low priority.")
lines.append("-" * 60)
shown = 0
for vt in visual_times:
    if not any(abs(vt - hv) < 0.001 for hv, _ in high_confidence):
        lines.append(f"    ~{fmt(vt)}")
        shown += 1
        if shown >= 40:
            lines.append(f"    ... ({len(visual_times) - len(high_confidence) - 40} more, truncated)")
            break
lines.append("")
lines.append(f"  Audio-only candidates (audio change, no nearby visual cut): {len(merged_audio) - len(high_confidence)}")
lines.append("  Could be a music transition with no camera cut -- worth a")
lines.append("  quick listen if the high-confidence list is empty.")
lines.append("-" * 60)
shown = 0
for at in merged_audio:
    if not any(abs(at - ha) < 0.001 for _, ha in high_confidence):
        lines.append(f"    ~{fmt(at)}")
        shown += 1
        if shown >= 40:
            lines.append(f"    ... ({len(merged_audio) - len(high_confidence) - 40} more, truncated)")
            break
lines.append("=" * 60)

print("\n".join(lines))
PYEOF
)

echo "$REPORT" | tee "$OUTPUT_FILE"
echo ""
echo "Report saved to: $OUTPUT_FILE"
echo ""
echo "This is a screening aid, not a detector -- it narrows down where to"
echo "look, it does not confirm a defect is present or absent. Confirm any"
echo "candidate by eye in mpv before treating it as real:"
echo "  mpv --start=<candidate time, minus a few seconds> $INPUT_VIDEO"

} # end main

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
