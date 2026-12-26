#!/bin/bash
#
# dvd_rescue_encode.sh — Re-encode an MPG that dvd_extract.sh has
# already flagged as corrupt, producing a playable deinterlaced scan copy
# AND a list of every region where corruption was detected during that
# encode, in one pass.
#
# Note: despite the name, this does not just locate corruption — it always
# produces a real, deliverable-quality re-encode as a side effect of doing
# so (see "Why a re-encode" below). The marks file is what actually
# records the locations; the video output is the scan copy.
#
# When to use this:
#   Only after dvd_extract.sh's --check-corruption/--verify has already
#   flagged a source as corrupt and dvd_transcode.sh can't get through it
#   cleanly. Not a general-purpose checker — running it on a known-clean
#   .mpg just wastes a full re-encode. This finds DATA corruption (decode
#   errors, timestamp issues), not valid-but-wrong content like a cleanly
#   spliced-in foreign scene — see dvd_splice_scan.sh for that.
#
# Why a re-encode, not a plain decode-and-discard scan:
#   A plain `ffmpeg -i ... -f null -` scan can genuinely stall on some
#   damage (decoder stuck, no error line, no progress — confirmed on a
#   real disc). Once stalled there's no way to know where the damage
#   ends. A full re-encode (bwdif + libx264 + aac) has been confirmed to
#   get through the same damage as a byproduct of encoding, without
#   stalling — so this script reuses that instead of inventing a new scan
#   mechanism.
#
# Why the scan copy is usually the deliverable, not a throwaway:
#   A source damaged enough to need this script can't be processed by
#   dvd_transcode.sh's normal profile system at all, so there's often no
#   better version ever produced. CRF defaults to 16 (at/above
#   dvd_transcode.sh's own default of 18) accordingly.
#
# Honest limit: confirmed to survive the demuxer-desync defect class seen
# so far, but NOT verified against every possible cause of a decoder
# stall (e.g. truly unreadable physical sectors may behave differently).
# A clean run is good evidence, not proof, that no stall risk remains.
#
# Region timing accuracy: reported start times can be earlier than the
# true position (demuxer read-ahead + uneven -stats_period checkpoints) —
# each region's report includes its own checkpoint-gap uncertainty
# window; the script's closing summary explains how to use it. Always
# confirm every region by eye in mpv before cutting anything with
# dvd_remove_segment.sh.
#

{
VERSION="1.0.0"

main() {
set -euo pipefail

ORIGINAL_ARGS=("$@")

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<EOF
dvd_rescue_encode.sh -- re-encode + locate corruption regions in an MPG

Usage:
  dvd_rescue_encode.sh [OPTIONS] <input_mpg>

Only run this on a source dvd_extract.sh has already flagged as corrupt;
see the header comment for why (re-encode approach, honest limits).

Options:
  -o, --output FILE     Scan-copy output path (default: the new run's
                        videos/<input_stem>_scan.mp4)
  --marks-file FILE     Corruption marks-file path, same format
                        dvd_remove_segment.sh --marks-file expects
                        (default: the new run's artifacts/corruption_marks.txt)
  --crf N               libx264 CRF (default: 16)
  --preset NAME         libx264 preset (default: medium)
  --deinterlace MODE    bwdif mode, 0 or 1 (default: 1 = 60fps field-rate;
                        use 0 for an already-progressive source)
  --audio-stream N      Source audio stream to use, 0-based (default: 0).
                        Matches dvd_transcode.sh's --audio-stream exactly --
                        dvd_extract.sh prints a ready-to-use value per
                        language for both scripts; confirm with
                        ffmpeg -i <input_mpg> if unsure which N you want.
  --keep-log FILE       Save the raw encode log instead of discarding it
                        (useful if a result looks wrong and you want to
                        see the actual ffmpeg output that produced it)
  -h, --help            Show this help and exit
  -V, --version         Show the version and exit.

Output:
  By default a new run is created under
  \$VIDEO_PRESERVATION_ROOT/non-ai/, or ~/VideoPreservation/non-ai/ when unset.
  The tool prints the actual scan-copy and marks paths before encoding.

  <output>              Re-encoded, deinterlaced scan copy -- typically
                        THE deliverable for a source this damaged, edited
                        via dvd_remove_segment.sh and distributed as-is.
  <marks-file>          Detected corruption regions' start/end, in the
                        OUTPUT file's own timeline. Directly usable with:
                          dvd_remove_segment.sh --marks-file <marks-file> <output>

Every reported region is a candidate -- confirm each by eye in mpv before
cutting anything; the printed summary explains the start-time uncertainty.
EOF
    exit "${1:-0}"
}
# ==============================================================================
# Defaults
# ==============================================================================
INPUT_VIDEO=""
OUTPUT_FILE=""
MARKS_FILE_OUT=""
CRF=16
PRESET="medium"
DEINTERLACE_MODE=1
AUDIO_STREAM=0   # 0-based, matches dvd_transcode.sh's --audio-stream exactly

# Corruption signatures. Starts from the same set used elsewhere in this
# pipeline (dvd_extract.sh, dvd_transcode.sh, dvd_remove_segment.sh), with
# additions confirmed necessary by direct testing against a deliberately
# corrupted file: ffmpeg's actual demuxer/decoder messages frequently say
# "corrupt" (Packet corrupt, corrupt input packet, corrupt decoded frame),
# not "corrupted" -- the existing shared pattern's "corrupted
# (frame|packet|picture)" clause matched NONE of these real messages.
# This divergence from the other scripts' pattern is deliberate for now,
# not an oversight -- the other scripts have not yet been re-tested
# against this specific gap.
CORRUPTION_PATTERNS='error decoding|error while decoding|exponent [0-9]+ is out-of-range|expacc [0-9]+ is out-of-range|invalid data found|corrupt(ed)? (frame|packet|picture)|packet corrupt|corrupt (input|decoded)'

ENCODE_LOG=""
cleanup() {
    [[ -n "$ENCODE_LOG" && -f "$ENCODE_LOG" ]] && rm -f "$ENCODE_LOG"
    # Without this, cleanup()'s exit status is whatever its last incidental
    # command returned -- a bare [[ ]] test evaluating false (the normal case
    # when ENCODE_LOG is unset, e.g. --help) becomes this function's status,
    # then the EXIT trap's, then the entire script's, so even a successful run
    # reports failure.
    return 0
}
trap cleanup EXIT

# ==============================================================================
# Argument parsing
# ==============================================================================
_NEXT=""
KEEP_LOG_PATH=""
while [[ $# -gt 0 ]]; do
    if [[ -n "$_NEXT" ]]; then
        case "$_NEXT" in
            output) OUTPUT_FILE="$1" ;;
            marks_file) MARKS_FILE_OUT="$1" ;;
            crf) CRF="$1" ;;
            preset) PRESET="$1" ;;
            deinterlace) DEINTERLACE_MODE="$1" ;;
            audio_stream) AUDIO_STREAM="$1" ;;
            keep_log) KEEP_LOG_PATH="$1" ;;
        esac
        _NEXT=""
        shift
        continue
    fi
    case "$1" in
        -o|--output)       _NEXT="output" ;;
        --marks-file)        _NEXT="marks_file" ;;
        --crf)               _NEXT="crf" ;;
        --preset)             _NEXT="preset" ;;
        --deinterlace)        _NEXT="deinterlace" ;;
        --audio-stream)        _NEXT="audio_stream" ;;
        --keep-log)            _NEXT="keep_log" ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)   usage 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Usage: dvd_rescue_encode.sh [OPTIONS] <input_mpg>  (--help for details)"
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT_VIDEO" ]]; then
                INPUT_VIDEO="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                echo "Usage: dvd_rescue_encode.sh [OPTIONS] <input_mpg>  (--help for details)"
                exit 1
            fi ;;
    esac
    shift
done

if [[ -z "$INPUT_VIDEO" ]]; then
    echo "[ERROR] <input_mpg> is required."
    echo "Usage: dvd_rescue_encode.sh [OPTIONS] <input_mpg>  (--help for details)"
    exit 1
fi
if [[ ! -f "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Input video not found: $INPUT_VIDEO"
    exit 1
fi

# Validate --audio-stream format here, matching dvd_transcode.sh's own
# check exactly; the actual stream-count check against the real source
# happens just before the encode below, once ffprobe can look at it.
if ! [[ "$AUDIO_STREAM" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] --audio-stream must be a non-negative integer (0-based), got: '$AUDIO_STREAM'"
    exit 1
fi

INPUT_STEM="${INPUT_VIDEO%.*}"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
run_start dvd "dvd-$(basename "$INPUT_STEM")" "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$INPUT_VIDEO")" || exit 1
mkdir -p "$RUN_DIR/videos" "$RUN_DIR/artifacts"
[[ -n "$OUTPUT_FILE" ]] || OUTPUT_FILE="$RUN_DIR/videos/$(basename "$INPUT_STEM")_scan.mp4"
[[ -n "$MARKS_FILE_OUT" ]] || MARKS_FILE_OUT="$RUN_DIR/artifacts/corruption_marks.txt"
run_record_artifact "$RUN_DIR" "$MARKS_FILE_OUT" || exit 1


if [[ "$OUTPUT_FILE" == "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Output would overwrite the input."
    exit 1
fi

# ==============================================================================
# Dependency check
# ==============================================================================
echo "--- Checking dependencies ---"
HAVE_FFMPEG=0;  command -v ffmpeg  >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_PYTHON3=0; command -v python3 >/dev/null 2>&1 && HAVE_PYTHON3=1
[[ $HAVE_FFMPEG  -eq 1 ]] && echo "  [OK]   ffmpeg          -- encode + scan (required)" \
    || echo "  [MISS] ffmpeg          -- sudo apt install ffmpeg"
[[ $HAVE_PYTHON3 -eq 1 ]] && echo "  [OK]   python3         -- log parsing (required)" \
    || echo "  [MISS] python3         -- sudo apt install python3"
echo ""
if [[ $HAVE_FFMPEG -eq 0 || $HAVE_PYTHON3 -eq 0 ]]; then
    echo "[ERROR] Required packages missing."
    exit 1
fi

seconds_to_hms() {
    # -v, not interpolation: the caller's seconds reach awk as data, spelled
    # the way hms_to_seconds already spells it.
    awk -v s="$1" 'BEGIN {
        h = int(s/3600); s -= h*3600
        m = int(s/60); s -= m*60
        printf "%02d:%02d:%06.3f", h, m, s
    }'
}

# Cross-check --audio-stream against the real source, matching
# dvd_transcode.sh's own check exactly (same ffprobe call, same message
# style), so the two tools behave identically for the same input/flag.
AUDIO_STREAM_COUNT=$(ffprobe -v error -select_streams a \
    -show_entries stream=index \
    -of default=nw=1:nk=1 \
    "$INPUT_VIDEO" 2>/dev/null | wc -l)
if (( AUDIO_STREAM_COUNT == 0 )); then
    echo "[WARN] ffprobe found no audio streams in: $INPUT_VIDEO"
elif (( AUDIO_STREAM >= AUDIO_STREAM_COUNT )); then
    echo "[ERROR] --audio-stream $AUDIO_STREAM is out of range:" \
         "source has $AUDIO_STREAM_COUNT audio stream(s) (valid: 0-$((AUDIO_STREAM_COUNT - 1)))."
    echo "        Check actual track order with:  ffmpeg -i \"$INPUT_VIDEO\""
    echo "        (lists one 'Stream #0:N[0x8X]' line per audio stream, in 0:a:N order)"
    exit 1
fi

# Both output streams begin at the first presented video frame: the filter
# chain rebases the video there with setpts=PTS-STARTPTS, while ffmpeg alone
# rebases the audio to the container start. In a DVD recorder's MPEG-PS the
# audio opens some tenths of a second before the first picture, so an audio
# track left on ffmpeg's rebase plays late by exactly that lead. A leading
# track is cut at the first frame, a lagging one padded with silence. A
# source damaged enough for this tool may not yield the timestamps to
# measure the offset; the encode then proceeds on ffmpeg's rebase and the
# plan says so.
AUDIO_FILTER_ARGS=()
AUDIO_ORIGIN_PLAN="unknown (source start timestamps unreadable): audio left on ffmpeg's container-start rebase"
VIDEO_ORIGIN=$(ffprobe -v error -select_streams v:0 \
    -show_entries frame=best_effort_timestamp_time -of default=nw=1:nk=1 \
    -read_intervals '%+#60' "$INPUT_VIDEO" 2>/dev/null \
    | grep -m1 -E '^[0-9]+([.][0-9]+)?$' || true)
FORMAT_START=$(ffprobe -v error -show_entries format=start_time \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_VIDEO" 2>/dev/null || true)
[[ "$FORMAT_START" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || FORMAT_START=0
if (( AUDIO_STREAM_COUNT > 0 )) && [[ "$VIDEO_ORIGIN" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    SOURCE_AUDIO_START=$(ffprobe -v error -select_streams "a:${AUDIO_STREAM}" \
        -show_entries stream=start_time -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    SOURCE_AUDIO_RATE=$(ffprobe -v error -select_streams "a:${AUDIO_STREAM}" \
        -show_entries stream=sample_rate -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT_VIDEO" 2>/dev/null || true)
    if [[ "$SOURCE_AUDIO_START" =~ ^-?[0-9]+([.][0-9]+)?$ && "$SOURCE_AUDIO_RATE" =~ ^[1-9][0-9]*$ ]]; then
        # Positive when the audio starts before the first frame; the cut
        # point is where that frame sits in ffmpeg's rebased input timeline.
        AUDIO_LEAD=$(awk -v origin="$VIDEO_ORIGIN" -v audio="$SOURCE_AUDIO_START" \
            'BEGIN { printf "%.6f", origin - audio }')
        AUDIO_TRIM_START=$(awk -v origin="$VIDEO_ORIGIN" -v start="$FORMAT_START" \
            'BEGIN { printf "%.6f", origin - start }')
        if awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead > 0.001) }'; then
            AUDIO_FILTER_ARGS=(-af "atrim=start=${AUDIO_TRIM_START},asetpts=PTS-STARTPTS")
            AUDIO_ORIGIN_PLAN="source audio starts ${AUDIO_LEAD}s before the first frame (video ${VIDEO_ORIGIN}s, audio ${SOURCE_AUDIO_START}s); that audio-only lead-in is dropped"
        elif awk -v lead="$AUDIO_LEAD" 'BEGIN { exit !(lead < -0.001) }'; then
            PAD_SAMPLES=$(awk -v lead="$AUDIO_LEAD" -v rate="$SOURCE_AUDIO_RATE" \
                'BEGIN { printf "%d", -lead * rate + 0.5 }')
            AUDIO_FILTER_ARGS=(-af "adelay=${PAD_SAMPLES}S:all=1,asetpts=PTS-STARTPTS")
            AUDIO_ORIGIN_PLAN="source audio starts ${AUDIO_LEAD#-}s after the first frame; ${PAD_SAMPLES} samples of silence pad the gap"
        else
            AUDIO_ORIGIN_PLAN="audio and video start together (offset ${AUDIO_LEAD}s)"
        fi
    fi
fi

echo "--- Plan ---"
echo "  Input            : $INPUT_VIDEO"
echo "  Scan copy output  : $OUTPUT_FILE"
echo "  Marks file         : $MARKS_FILE_OUT"
echo "  Audio stream       : $AUDIO_STREAM (0-based; source has" \
     "$AUDIO_STREAM_COUNT audio stream(s))"
echo "  A/V origin         : $AUDIO_ORIGIN_PLAN"
echo "  Encode            : libx264 crf=$CRF preset=$PRESET," \
     "bwdif mode=$DEINTERLACE_MODE, aac audio${AUDIO_FILTER_ARGS[1]:+ (-af ${AUDIO_FILTER_ARGS[1]})}"
if [[ -n "$KEEP_LOG_PATH" ]]; then
    echo "  Raw log            : $KEEP_LOG_PATH (kept)"
else
    echo "  Raw log            : (discarded after analysis -- use --keep-log to save)"
fi
echo ""

# ==============================================================================
# Single full-file re-encode, instrumented. -stats_period 1 forces frequent
# progress updates; the log is captured to a real file (not just piped to
# tee) so it can be re-parsed cleanly afterward without depending on
# capturing live stdout/stderr timing.
#
# IMPORTANT: ffmpeg's own progress display overwrites itself in place using
# carriage returns (\r), NOT newlines, between updates -- confirmed
# directly that this means a naive newline-based line count drastically
# UNDERCOUNTS how many real progress checkpoints actually occurred (an
# 8-second test encode showed only 2 "lines" by newline count but 12 real
# updates once \r was treated as a separator). The parsing below accounts
# for this explicitly.
# ==============================================================================
echo "--- Encoding + scanning (this can take a while on a long file) ---"
ENCODE_LOG=$(mktemp /tmp/dvd_rescue_encode_XXXXXX.log)
set +e
ffmpeg -y -i "$INPUT_VIDEO" -fflags +genpts -avoid_negative_ts make_zero \
    -map 0:v:0 -map "0:a:${AUDIO_STREAM}" \
    -vf "setpts=PTS-STARTPTS,bwdif=mode=${DEINTERLACE_MODE},format=yuv420p" \
    -c:v libx264 -crf "$CRF" -preset "$PRESET" -c:a aac "${AUDIO_FILTER_ARGS[@]}" \
    -stats_period 1 "$OUTPUT_FILE" > "$ENCODE_LOG" 2>&1
ENCODE_STATUS=$?
set -e
echo ""
if [[ $ENCODE_STATUS -ne 0 ]]; then
    echo "[ERROR] ffmpeg exited with status $ENCODE_STATUS -- encode did not"
    echo "        complete. Full log:"
    tail -20 "$ENCODE_LOG"
    SAVED_LOG="${OUTPUT_FILE%.*}_encode_failure.log"
    cp -f "$ENCODE_LOG" "$SAVED_LOG"
    echo "        Full log saved to: $SAVED_LOG"
    exit 1
fi
echo "  Encode finished: $OUTPUT_FILE"
echo ""

# Audio against picture (lib/av_sync_check.py), each to one output picture,
# reported rather than fatal: damage can remove audio, and a scan copy whose
# audio does not keep to its picture is still the candidate this tool exists
# to produce, for checking by eye. Without a measured video origin there is
# nothing to hold the audio to, and the report says so.
if (( AUDIO_STREAM_COUNT > 0 )); then
    echo "--- A/V check ---"
    if [[ "$VIDEO_ORIGIN" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        if ! python3 "$RUN_LIB_DIR/av_sync_check.py" --video-origin "$VIDEO_ORIGIN" --audio encoded \
                --source-stream "$AUDIO_STREAM" -- "$OUTPUT_FILE" "$INPUT_VIDEO" 2>&1 | sed 's/^/  /'; then
            echo "  [WARN] The scan copy's audio does not keep to its picture (above). Damage can remove"
            echo "         audio, so this is reported, not fatal: check sync by eye before using the copy."
        fi
    else
        echo "  [WARN] Not checked: the source's first presented frame could not be read, so the audio"
        echo "         was left on ffmpeg's container-start rebase. Check sync by eye before using the copy."
    fi
    echo ""
fi

# ==============================================================================
# Parse the captured log for corruption regions. Same start/end-bracketing
# logic confirmed by direct testing earlier (clean-burst-clean, multiple
# bursts in one pass, killed-mid-burst, pure-stall-with-no-matching-line
# all produced correct results against synthetic logs matching this
# pipeline's own real corruption-pattern output) -- but applied here to
# a SINGLE continuous log covering the WHOLE file in one pass, since
# there is no restart/resume step in this design at all.
# ==============================================================================
echo "--- Analyzing log for corruption regions ---"
REPORT=$(python3 - "$ENCODE_LOG" "$CORRUPTION_PATTERNS" << 'PYEOF'
import re
import sys

log_path, patterns = sys.argv[1:3]
pattern_re = re.compile(patterns, re.IGNORECASE)
time_re = re.compile(r"time=([0-9:.]+)")

def parse_time(t_str):
    if t_str.strip().upper() == "N/A":
        return None
    try:
        h, mi, s = t_str.split(":")
        return int(h) * 3600 + int(mi) * 60 + float(s)
    except ValueError:
        return None

# ffmpeg's progress display updates in place using \r between checkpoints,
# not \n -- split on BOTH so every real checkpoint and every real log line
# (warnings, errors -- which do end in actual \n) is seen as its own
# "line" for this analysis, in the correct original order.
with open(log_path, errors="replace") as f:
    raw = f.read()
lines = re.split(r"[\r\n]", raw)

last_seen_time = 0.0
prev_seen_time = 0.0   # the checkpoint before last_seen_time, to compute
                        # the size of the gap a region's start falls inside
have_real_checkpoint = False   # has a real (non-N/A) time= ever been seen?
in_burst = False
regions = []          # list of [start, end, start_is_uncertain, start_gap]
current_start = None
current_start_uncertain = False
current_start_gap = 0.0

for line in lines:
    if not line:
        continue
    is_match = bool(pattern_re.search(line))
    m = time_re.search(line)

    if is_match:
        if not in_burst:
            current_start = last_seen_time
            # If no real progress checkpoint was ever observed before
            # this burst started (confirmed directly: a fast/buffered
            # encode can print only "time=N/A" and then hit a corruption
            # burst before any real elapsed-time value appears at all),
            # 0.0 is not a measurement -- it is "unknown, defaulted to
            # the start of the file." Flag this rather than report it as
            # if it were precise.
            current_start_uncertain = not have_real_checkpoint
            # The true start of the damage could be anywhere between the
            # PREVIOUS checkpoint and this one -- -stats_period 1 does
            # NOT reliably deliver 1-second-granularity checkpoints on a
            # real encode (confirmed directly: gaps of 15-24s between
            # checkpoints occurred repeatedly throughout an otherwise
            # ordinary file, not just near corruption), so this gap size
            # is reported per-region rather than assumed small.
            current_start_gap = max(0.0, last_seen_time - prev_seen_time)
        in_burst = True
        continue

    if m:
        t = parse_time(m.group(1))
        if t is not None:
            have_real_checkpoint = True
            if in_burst:
                # First clean, non-match time= checkpoint since the most
                # recent match -- close this region. Both last_seen_time
                # AND prev_seen_time must be set to t here, not just one
                # of them -- confirmed directly that leaving
                # last_seen_time stale (at its PRE-burst value) caused
                # the very next normal checkpoint to compute prev_seen_time
                # from that stale value instead of from this burst's own
                # close time, corrupting the next region's reported start
                # gap with leftover data from before this burst even
                # started.
                regions.append([current_start, t, current_start_uncertain, current_start_gap])
                in_burst = False
                current_start = None
                current_start_uncertain = False
                current_start_gap = 0.0
                prev_seen_time = t
                last_seen_time = t
            else:
                prev_seen_time = last_seen_time
                last_seen_time = t

# If still inside a burst when the log ends, close with the last known
# time as a fallback -- this likely undercounts the true region's
# extent slightly, since no clean checkpoint was ever observed after it.
if in_burst and current_start is not None:
    regions.append([current_start, max(current_start, last_seen_time),
                     current_start_uncertain, current_start_gap])

lines_out = []
lines_out.append(f"REGIONS:{len(regions)}")
for start, end, uncertain, gap in regions:
    flag = "UNCERTAIN" if uncertain else "OK"
    lines_out.append(f"{start:.3f} {end:.3f} {flag} {gap:.3f}")
print("\n".join(lines_out))
PYEOF
)

REGION_COUNT=$(echo "$REPORT" | head -1 | cut -d: -f2)
echo "  Found $REGION_COUNT corruption region(s)."
echo ""

if [[ -n "$KEEP_LOG_PATH" ]]; then
    cp -f "$ENCODE_LOG" "$KEEP_LOG_PATH"
    echo "  Raw encode log saved: $KEEP_LOG_PATH"
    echo ""
fi
rm -f "$ENCODE_LOG"; ENCODE_LOG=""

# ==============================================================================
# Write marks file and human-readable summary. The marks file itself stays
# strict "start end" pairs only (dvd_remove_segment.sh --marks-file expects
# exactly that format) -- the UNCERTAIN/OK flag is stripped before writing
# it, and surfaced only in the human-readable summary instead.
# ==============================================================================
if [[ "$REGION_COUNT" -eq 0 ]]; then
    echo "--- Results ---"
    echo "  No corruption signatures found during the encode."
    echo "  (This does not rule out a content-only defect like a foreign-"
    echo "  content splice, or a stall-class defect this encode happened"
    echo "  not to hit -- see the header notes on this script's limits.)"
    rm -f "$MARKS_FILE_OUT" 2>/dev/null || true
else
    echo "$REPORT" | tail -n +2 | awk '{print $1, $2}' > "$MARKS_FILE_OUT"
    echo "--- Results ---"
    echo "  Found $REGION_COUNT corruption region(s):"
    _i=0
    HAVE_UNCERTAIN=0
    while read -r rs re flag gap; do
        _i=$((_i + 1))
        if [[ "$flag" == "UNCERTAIN" ]]; then
            HAVE_UNCERTAIN=1
            echo "    $_i: $(seconds_to_hms "$rs") - $(seconds_to_hms "$re")" \
                 " [START UNCERTAIN -- see note below]"
        else
            echo "    $_i: $(seconds_to_hms "$rs") - $(seconds_to_hms "$re")" \
                 " (start checkpoint gap: ${gap}s -- true start could be" \
                 "up to this much earlier)"
        fi
    done < <(echo "$REPORT" | tail -n +2)
    if [[ $HAVE_UNCERTAIN -eq 1 ]]; then
        echo ""
        echo "  [NOTE] One or more regions are marked START UNCERTAIN: no real"
        echo "         encode progress checkpoint was ever observed before the"
        echo "         corruption was detected (the encoder can buffer enough"
        echo "         frames internally that the corruption hits before the"
        echo "         first real time= value prints at all). The reported"
        echo "         start for those regions defaulted to 0.000 and should"
        echo "         NOT be trusted -- find the real start by eye in mpv."
    fi
    echo ""
    echo "  Marks file written: $MARKS_FILE_OUT"
    echo "  (times are positions in $OUTPUT_FILE, the new scan copy --"
    echo "   not the original $INPUT_VIDEO)"
    echo "  Use directly with dvd_remove_segment.sh:"
    echo "    dvd_remove_segment.sh --marks-file $MARKS_FILE_OUT $OUTPUT_FILE"
fi
echo ""
echo "IMPORTANT: confirm every region by eye in mpv on $OUTPUT_FILE before"
echo "cutting anything -- these are candidates from decode-error detection"
echo "during the encode, not a frame-exact measurement. Confirmed by direct"
echo "testing that the reported START can be EARLIER than the true position"
echo "by as much as the region's own reported checkpoint gap -- when"
echo "checking a region in mpv, scrub BACKWARD from the reported start by"
echo "that gap amount, not just confirm the exact number shown."

run_manifest_append "$RUN_DIR" videos "$(run_json_string "$OUTPUT_FILE")" || exit 1
run_manifest_finish "$RUN_DIR" || exit 1

} # end main

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
