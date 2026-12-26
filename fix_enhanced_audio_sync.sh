#!/usr/bin/env bash
# Detect a constant leading-frame offset between a DV source and its enhanced
# MP4, then optionally compensate by timestamp-shifting the MP4 audio during a
# stream-copy remux. Neither encoded stream is re-encoded.

{
main() {
set -euo pipefail

VERSION="1.0.0"
SAMPLE_SECONDS=12
MAX_SHIFT=5
MIN_MARGIN=0.010
# Floor each consensus window must clear on its own. --min-margin governs the
# direct path only; without a floor here, unanimity among three essentially
# tied windows would qualify as evidence.
CONSENSUS_MIN_MARGIN=0.002
# The offset this script corrects comes from a general FFmpeg behaviour, not
# from any one pipeline: when a constant-frame-rate encode is fed input whose
# first decoded frame carries a positive PTS, the output synchronizer treats
# the gap between zero and that PTS as missing time and fills it by duplicating
# leading pictures. Audio is muxed from its own timeline at zero and is not
# padded, so the finished file plays audio ahead of the matching video by the
# duration of those duplicates. Prepending setpts=PTS-STARTPTS to the encode's
# filter chain removes the gap and prevents it.
#
# Positive input PTS arises easily: stream-copy segmentation of an MP4 hands a
# segment its container's edit-list/encoder-delay offset, and MPEG program
# streams need not begin at zero. Files corrected here were off by 0.033s at
# 59.94fps -- exactly two frame intervals, hence two duplicates. Whether any
# given source belongs to this script's timing contract is a separate
# question; see the SOURCE_MULTIPLIER note further down.
#
# Totals cannot establish how many encodes in a chain were affected, because
# additional duplicates and dropped pictures could cancel. The SSIM scan below
# confirms the leading offset at the file head only; it does not inspect or
# repair possible discontinuities further in.
#
# A file can also carry leading duplicates *and* separately differ by a picture
# elsewhere, so its total delta need not equal its leading offset -- measured
# here as +1 against a leading offset of +2, meaning a net deficit of one
# picture whose location and composition were never established. The count
# check exists to catch SSIM false positives, so it is loosened rather than
# removed: deltas within this many frames of the SSIM result are accepted as
# unlocated frame-count variance.
COUNT_DIVERGENCE_TOLERANCE=2
APPLY=false
OUTPUT=""
BATCH_DIR=""
SOURCE_DIR=""
README_FILE=""
REPLACE=false
ALLOW_NONZERO_AUDIO_START=false

usage() {
    cat <<'EOF'
Usage:
  fix_enhanced_audio_sync.sh [OPTIONS] SOURCE_DV ENHANCED_MP4
  fix_enhanced_audio_sync.sh [OPTIONS] --batch ENHANCED_DIR

By default the script only analyzes and recommends an audio offset. Use
--apply to create a corrected stream-copy remux after a confident match.

In batch mode every ENHANCED_DIR/*.mp4 is paired with its source and analyzed
in turn; --apply additionally remuxes each confident match, and --replace then
swaps the corrected file over the original in place. Files already aligned
(offset 0), without a matching source, or failing a confidence check are
reported and left untouched.

Pairing is by content, not naming convention: the source whose filename stem is
the longest prefix of the derived filename wins. MP4 only -- the analysis needs
a reported frame count, which Matroska frequently omits.

A match is accepted either on SSIM margin alone, or on frame-count agreement
confirmed by three consecutive windows. Everything else is refused. The
analysis assumes field-rate deinterlacing (bwdif mode=1) of an interlaced
source; anything outside that contract is rejected rather than mis-corrected.

See docs/fix_enhanced_audio_sync.md for how the two acceptance paths differ and why.

Options:
  --apply             Create the corrected MP4; analysis alone is the default.
  --output FILE       Output path for --apply. Default: INPUT_audio-sync.mp4
  --batch DIR         Process every enhanced MP4 in DIR (see above).
  --source-dir DIR    Where batch mode looks for source recordings (.dv, .avi,
                      .mpg, .mpeg, .mov, .mkv).
                      Default: the parent of the --batch directory.
  --replace           Requires --apply. After verifying the corrected file,
                      replace the original in place, keeping its filename and
                      mode. Works in both modes; in single-file mode it cannot
                      be combined with --output. The original is never removed
                      until its replacement verifies against it.
  --readme FILE       Batch log written on --replace, appended if it already
                      exists. Default: ENHANCED_DIR/README_audio-sync.md
  --allow-nonzero-audio-start
                      Apply the shift even when the file's audio does not start
                      at zero and does not already match the recommended shift.
                      Without it such a file is refused as ambiguous, since a
                      non-zero start may be encoder priming or an edit list
                      rather than an applied correction.
  --sample-seconds N  Analyze the first N seconds (default: 12).
  --max-shift N       Test frame offsets from -N through +N (default: 5).
  --min-margin N      SSIM lead over the second-best offset required by the
                      DIRECT acceptance path only (default: .010). It does not
                      bound the count+window-agreement path below, which can
                      accept a result this threshold rejected.
  --consensus-min-margin N
                      Floor each window must clear individually on the
                      count+window-agreement path (default: .002). Stops three
                      essentially tied windows from counting as agreement.
  --count-divergence-tolerance N
                      Allowed disagreement, in frames, between the total
                      frame-count delta and the SSIM leading offset before the
                      result is rejected (default: 2). Covers files that carry
                      leading duplicate pictures and separately differ by a
                      picture elsewhere, at a location this check does not
                      determine. Pass 0 to require exact agreement.
  -h, --help          Show this help.
  -V, --version       Show the version.

Offset convention:
  Positive frames mean the enhanced video has that many leading pictures.
  The correction delays its audio by frames / enhanced_fps seconds.
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }

# ---------------------------------------------------------------------------
# Batch mode
# ---------------------------------------------------------------------------
# Implemented as a layer that re-invokes this script once per pair rather than
# by refactoring the analysis into functions, so single-file behaviour is
# untouched by anything below. The loop consumes the machine-readable RESULT
# line the single-file path emits.

# Find the source a derived file came from, by matching against the sources that
# actually exist rather than by parsing the derived name. Encoders append their
# own suffixes (mask, timestamp, profile, codec, CRF...) in project-specific
# combinations, so any split-on-a-marker rule only fits the archive it was
# written for. A derived file conventionally begins with its source's stem, so
# the source whose stem is the longest matching prefix is the right one; the
# longest wins so that "20040508" never shadows "20040508_part2".
find_source_for() {
    local dir=$1 base=${2##*/} best="" best_len=0 cand stem
    base=${base%_audio-sync.mp4}
    base=${base%.*}
    for cand in "$dir"/*; do
        [[ -f $cand ]] || continue
        case "${cand,,}" in *.dv|*.avi|*.mpg|*.mpeg|*.mov|*.mkv) ;; *) continue ;; esac
        stem=${cand##*/}; stem=${stem%.*}
        # The prefix must end on a name boundary, or "clip.avi" would claim
        # "clipboard_enhanced.mp4". Encoders append their suffixes after a
        # separator, so require the stem to be followed by one or by nothing.
        [[ $base == "$stem" || $base == "$stem"[_.-]* ]] || continue
        if (( ${#stem} > best_len )); then
            best=$cand
            best_len=${#stem}
        fi
    done
    [[ -n $best ]] && printf '%s\n' "$best"
}

# Gate for replacing an original in place. Stream-copy must preserve the video
# stream exactly and move audio to the requested offset; anything else means
# the remux did something unintended and the original stays.
verify_synced_copy() {
    # expected_start is the ORIGINAL audio start plus the delay: -itsoffset
    # shifts existing timestamps rather than assigning absolute ones, so a file
    # that legitimately started non-zero lands past the delay, not at it.
    local orig=$1 synced=$2 delay=$3 fps=$4 expected_start=$5
    local o_frames o_dur s_frames s_dur s_astart o_size s_size
    IFS=, read -r o_frames o_dur < <(ffprobe -v error -select_streams v:0 \
        -show_entries stream=nb_frames,duration -of default=nw=1:nk=1 "$orig" | paste -sd, -)
    IFS=, read -r s_frames s_dur < <(ffprobe -v error -select_streams v:0 \
        -show_entries stream=nb_frames,duration -of default=nw=1:nk=1 "$synced" | paste -sd, -)
    s_astart=$(ffprobe -v error -select_streams a:0 \
        -show_entries stream=start_time -of default=nw=1:nk=1 "$synced")
    o_size=$(stat -Lc %s "$orig"); s_size=$(stat -Lc %s "$synced")
    if [[ "$o_frames" != "$s_frames" ]]; then
        echo "     video frame count changed: $o_frames -> $s_frames"; return 1
    fi
    python3 - "$s_astart" "$expected_start" "$fps" "$o_dur" "$s_dur" "$o_size" "$s_size" <<'PY'
import sys
astart, expected, fps, odur, sdur, osize, ssize = sys.argv[1:8]
astart, expected, fps = float(astart), float(expected), float(fps)
half_frame = 0.5 / fps
if abs(astart - expected) > half_frame:
    print(f"     audio start_time {astart}s is not the expected {expected}s")
    raise SystemExit(1)
if abs(float(odur) - float(sdur)) > 1.0 / fps:
    print(f"     video duration changed: {odur}s -> {sdur}s")
    raise SystemExit(1)
if int(ssize) < int(osize) * 0.99:
    print(f"     output is {int(ssize)} bytes vs original {int(osize)}")
    raise SystemExit(1)
PY
}

# Created with a header on first use, appended to thereafter.
readme_append() {
    local file=$1 line=$2
    if [[ ! -f $file ]]; then
        {
            echo "# Audio-sync corrections"
            echo
            echo "Files in this directory whose audio timestamps were shifted to compensate"
            echo "for leading duplicate pictures, which a constant-frame-rate encode inserts"
            echo "when its input begins at a positive PTS. Each correction is a stream-copy"
            echo "remux against the source recording; video streams are unchanged."
            echo "Generated by fix_enhanced_audio_sync.sh --batch --replace."
            echo
            echo "| date | source | count delta | ssim offset | shift (s) | action |"
            echo "|---|---|---|---|---|---|"
        } > "$file"
    fi
    printf '%s\n' "$line" >> "$file"
}

run_batch() {
    local dir=${BATCH_DIR%/}
    [[ -d $dir ]] || die "batch directory not found: $dir"
    local srcdir=${SOURCE_DIR:-$(dirname "$dir")}
    [[ -d $srcdir ]] || die "source directory not found: $srcdir"
    local readme=${README_FILE:-$dir/README_audio-sync.md}

    local -a pending=() f
    for f in "$dir"/*.mp4; do
        [[ -e $f ]] || continue
        # *.daily-chapters-recovery.mp4 is a symlink daily_chapters.sh leaves
        # beside a video while a chapter edit is pending; the real video is
        # already in this glob under its own name.
        case "$f" in
            *_audio-sync.mp4|*.partial.mp4|*.daily-chapters-recovery.mp4) continue ;;
        esac
        pending+=("$f")
    done
    (( ${#pending[@]} )) || die "no candidate .mp4 files in $dir"

    local total=${#pending[@]} idx=0
    local -a rows=() skips=() action=()
    local stamp; stamp=$(date '+%Y-%m-%d %H:%M:%S %Z')
    echo "Batch: $total candidate file(s) in $dir"
    echo "Sources: $srcdir"
    if [[ $APPLY == true ]]; then
        echo "Mode: apply$( [[ $REPLACE == true ]] && echo " + replace originals in place" )"
    else
        echo "Mode: analysis only (no files will be written)"
    fi

    for f in "${pending[@]}"; do
        idx=$((idx+1))
        local base dv synced out rc off delay confident cdelta fps rline astart state basis
        base=$(basename "$f")
        dv=$(find_source_for "$srcdir" "$f")
        echo
        echo "=============================================================="
        echo "[$idx/$total] $base"
        echo "=============================================================="
        if [[ -z $dv ]]; then
            echo "  SKIP: no source in $srcdir whose name prefixes this file"
            skips+=("$base -- no source found")
            continue
        fi
        echo "  Source: $(basename "$dv")"
        synced="${f%.mp4}_audio-sync.mp4"


        # A pre-existing corrected file is validated against a fresh analysis
        # rather than trusted or blindly overwritten.
        local preexisting=false
        [[ -e $synced ]] && preexisting=true

        rc=0
        if [[ $APPLY == true && $preexisting == false ]]; then
            out=$("$0" --apply --sample-seconds "$SAMPLE_SECONDS" --max-shift "$MAX_SHIFT" \
                --min-margin "$MIN_MARGIN" \
                --count-divergence-tolerance "$COUNT_DIVERGENCE_TOLERANCE" \
                --consensus-min-margin "$CONSENSUS_MIN_MARGIN" \
                $( [[ $ALLOW_NONZERO_AUDIO_START == true ]] && printf %s --allow-nonzero-audio-start ) \
                "$dv" "$f" 2>&1) || rc=$?
        else
            [[ $preexisting == true ]] && echo "  Existing $(basename "$synced") found; validating it."
            out=$("$0" --sample-seconds "$SAMPLE_SECONDS" --max-shift "$MAX_SHIFT" \
                --min-margin "$MIN_MARGIN" \
                --count-divergence-tolerance "$COUNT_DIVERGENCE_TOLERANCE" \
                --consensus-min-margin "$CONSENSUS_MIN_MARGIN" \
                $( [[ $ALLOW_NONZERO_AUDIO_START == true ]] && printf %s --allow-nonzero-audio-start ) \
                "$dv" "$f" 2>&1) || rc=$?
        fi
        printf '%s\n' "$out" | sed 's/^/  /'

        rline=$(printf '%s\n' "$out" | sed -n 's/^RESULT //p' | tail -1)
        if [[ -z $rline ]]; then
            echo "  SKIP: analysis produced no result (exit $rc)"
            skips+=("$base -- analysis failed (exit $rc)")
            continue
        fi
        off=${rline#*shift=};       off=${off%% *}
        delay=${rline#*delay=};     delay=${delay%% *}
        confident=${rline#*confident=}; confident=${confident%% *}
        cdelta=${rline#*count_delta=};  cdelta=${cdelta%% *}
        fps=${rline#*fps=};         fps=${fps%% *}
        astart=${rline#*audio_start=}; astart=${astart%% *}
        state=${rline#*state=};     state=${state%% *}
        basis=${rline#*basis=};     basis=${basis%% *}

        case "$state" in
            unconfident)
                echo "  SKIP: confidence checks failed; leaving original untouched"
                if (( off != 0 )); then
                    action+=("$base|$dv|not confident (offset $off)")
                else
                    skips+=("$base -- not confident (offset $off)")
                fi
                continue ;;
            aligned)
                echo "  OK: already aligned, nothing to do"; continue ;;
            corrected)
                echo "  OK: audio already at ${astart}s, matching the ${delay}s shift; already corrected"
                continue ;;
            ambiguous)
                echo "  SKIP: audio starts at ${astart}s, neither zero nor the ${delay}s shift;"
                echo "        refusing to guess (see --allow-nonzero-audio-start)"
                action+=("$base|$dv|ambiguous audio start ${astart}s"); continue ;;
        esac
        if [[ $APPLY == false ]]; then
            echo "  Would shift audio by ${delay}s (offset $off)"
            rows+=("$base|$cdelta|$off|$delay|would apply")
            continue
        fi
        if [[ ! -e $synced ]]; then
            echo "  SKIP: expected $synced was not created"
            skips+=("$base -- remux produced no output")
            continue
        fi

        echo "  Verifying corrected copy..."
        local expected_start
        expected_start=$(python3 -c 'import sys; print(repr(float(sys.argv[1]) + float(sys.argv[2])))' "$astart" "$delay")
        if ! verify_synced_copy "$f" "$synced" "$delay" "$fps" "$expected_start"; then
            # The rejected remux is provably not what was asked for, and these
            # files run to gigabytes; leaving them behind during a long batch
            # risks filling the volume. The failure reason is printed above.
            rm -f -- "$synced"
            echo "  SKIP: verification failed; original left in place, rejected copy removed"
            skips+=("$base -- verification failed")
            continue
        fi
        echo "  Verified."

        local act="created $(basename "$synced")" action_note=""
        if [[ $REPLACE == true ]]; then
            chmod --reference="$f" "$synced" 2>/dev/null || true
            mv -f "$synced" "$f"
            act="replaced in place"
            echo "  Replaced original in place."
        fi
        [[ $preexisting == true ]] && act="$act (from pre-existing corrected file)"
        # Must track CONFIDENCE_BASIS exactly; a stale literal here silently
        # drops the tag rather than failing, so the README stops recording how
        # a correction was accepted.
        [[ "$basis" == count+window-agreement ]] &&
            action_note=" [count+window-agreement]" || action_note=""
        rows+=("$base|$cdelta|$off|$delay|${act}${action_note}")
        if [[ $REPLACE == true ]]; then
            readme_append "$readme" "| $stamp | $(basename "$dv") | $cdelta | $off | $delay | ${act}${action_note} |"
        fi
    done

    echo
    echo "=============================================================="
    echo "Batch summary"
    echo "=============================================================="
    echo "Processed: ${#rows[@]}   Skipped: ${#skips[@]}   Candidates: $total"
    local r
    for r in "${rows[@]}"; do printf '  OK   %s\n' "${r//|/  }"; done
    for r in "${skips[@]}"; do printf '  SKIP %s\n' "$r"; done
    [[ $REPLACE == true && ${#rows[@]} -gt 0 ]] && echo "README: $readme"
    if (( ${#action[@]} )); then
        echo
        echo "=============================================================="
        echo "ACTION REQUIRED -- ${#action[@]} file(s) have a possible offset requiring review"
        echo "=============================================================="
        # Reproduce the exact invocation: same non-default tuning, and every
        # path %q-quoted so names with spaces or shell metacharacters paste
        # safely. Without this the printed command silently differs from the
        # run that produced the finding.
        local -a a_opts=()
        (( SAMPLE_SECONDS == 12 )) || a_opts+=( --sample-seconds "$SAMPLE_SECONDS" )
        (( MAX_SHIFT == 5 )) || a_opts+=( --max-shift "$MAX_SHIFT" )
        [[ "$MIN_MARGIN" == 0.010 ]] || a_opts+=( --min-margin "$MIN_MARGIN" )
        [[ "$CONSENSUS_MIN_MARGIN" == 0.002 ]] || \
            a_opts+=( --consensus-min-margin "$CONSENSUS_MIN_MARGIN" )
        (( COUNT_DIVERGENCE_TOLERANCE == 2 )) || \
            a_opts+=( --count-divergence-tolerance "$COUNT_DIVERGENCE_TOLERANCE" )
        [[ "$ALLOW_NONZERO_AUDIO_START" == true ]] && a_opts+=( --allow-nonzero-audio-start )
        for r in "${action[@]}"; do
            local a_base=${r%%|*} a_rest=${r#*|} a_src a_why
            a_src=${a_rest%%|*}; a_why=${a_rest#*|}
            printf '  %s\n    reason: %s\n' "$a_base" "$a_why"
            printf '    inspect: %q' "$0"
            (( ${#a_opts[@]} )) && printf ' %q' "${a_opts[@]}"
            printf ' \\\n      %q \\\n      %q\n' "$a_src" "$dir/$a_base"
        done
        return 1
    fi
    (( ${#skips[@]} == 0 ))
}

ARGS=()
while (( $# )); do
    case "$1" in
        --apply) APPLY=true; shift ;;
        --output) (( $# >= 2 )) || die "--output requires a path"; OUTPUT="$2"; shift 2 ;;
        --sample-seconds) (( $# >= 2 )) || die "--sample-seconds requires a value"; SAMPLE_SECONDS="$2"; shift 2 ;;
        --max-shift) (( $# >= 2 )) || die "--max-shift requires a value"; MAX_SHIFT="$2"; shift 2 ;;
        --min-margin) (( $# >= 2 )) || die "--min-margin requires a value"; MIN_MARGIN="$2"; shift 2 ;;
        --consensus-min-margin) (( $# >= 2 )) || die "--consensus-min-margin requires a value"; CONSENSUS_MIN_MARGIN="$2"; shift 2 ;;
        --count-divergence-tolerance) (( $# >= 2 )) || die "--count-divergence-tolerance requires a value"; COUNT_DIVERGENCE_TOLERANCE="$2"; shift 2 ;;
        --batch) (( $# >= 2 )) || die "--batch requires a directory"; BATCH_DIR="$2"; shift 2 ;;
        --source-dir) (( $# >= 2 )) || die "--source-dir requires a directory"; SOURCE_DIR="$2"; shift 2 ;;
        --readme) (( $# >= 2 )) || die "--readme requires a path"; README_FILE="$2"; shift 2 ;;
        --replace) REPLACE=true; shift ;;
        --allow-nonzero-audio-start) ALLOW_NONZERO_AUDIO_START=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) echo "fix_enhanced_audio_sync.sh $VERSION"; exit 0 ;;
        --) shift; ARGS+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *) ARGS+=("$1"); shift ;;
    esac
done

if [[ $REPLACE == true ]]; then
    [[ $APPLY == true ]] || die "--replace requires --apply"
    [[ -n $BATCH_DIR || -z $OUTPUT ]] || die "--replace and --output are mutually exclusive"
fi
if [[ -n $BATCH_DIR ]]; then
    (( ${#ARGS[@]} == 0 )) || die "--batch takes no positional arguments"
    [[ -z $OUTPUT ]] || die "--output is not meaningful with --batch"
    for tool in ffmpeg ffprobe python3; do
        command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
    done
    run_batch
    exit $?
fi

(( ${#ARGS[@]} == 2 )) || die "SOURCE_DV and ENHANCED_MP4 are required"
SOURCE=${ARGS[0]}
ENHANCED=${ARGS[1]}
[[ -f "$SOURCE" ]] || die "source not found: $SOURCE"
[[ -f "$ENHANCED" ]] || die "enhanced file not found: $ENHANCED"
[[ "$MAX_SHIFT" =~ ^[0-9]+$ ]] && (( MAX_SHIFT > 0 )) || die "--max-shift must be a positive integer"
[[ "$COUNT_DIVERGENCE_TOLERANCE" =~ ^[0-9]+$ ]] || die "--count-divergence-tolerance must be a non-negative integer"

for tool in ffmpeg ffprobe python3; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
# Do not use grep -q here under pipefail: an early successful grep exit can
# give FFmpeg SIGPIPE and make the whole pipeline look like a failed match.
ffmpeg -hide_banner -filters 2>/dev/null | grep -E '[[:space:]]ssim[[:space:]]' >/dev/null ||
    die "this FFmpeg lacks the ssim filter"

IFS=, read -r SOURCE_CODEC SOURCE_W SOURCE_H SOURCE_FIELD SOURCE_RATE < <(
    ffprobe -v error -select_streams v:0 -show_entries \
        stream=codec_name,width,height,avg_frame_rate,field_order \
        -of default=nw=1:nk=1 "$SOURCE" | paste -sd, -
)
IFS=, read -r ENH_CODEC ENH_RATE ENH_VIDEO_FRAMES < <(
    ffprobe -v error -select_streams v:0 -show_entries \
        stream=codec_name,avg_frame_rate,nb_frames \
        -of default=nw=1:nk=1 "$ENHANCED" | paste -sd, -
)
ENH_DURATION=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$ENHANCED")
[[ "$ENH_DURATION" =~ ^[0-9.]+$ ]] || ENH_DURATION=0
IFS=, read -r ENH_AUDIO_CODEC ENH_AUDIO_START < <(ffprobe -v error -select_streams a:0 \
    -show_entries stream=codec_name,start_time -of default=nw=1:nk=1 "$ENHANCED" | paste -sd, -)
[[ -n "$ENH_AUDIO_CODEC" ]] || die "enhanced file has no audio stream"
[[ "$ENH_AUDIO_START" =~ ^-?[0-9.]+$ ]] || ENH_AUDIO_START=0

FPS=$(python3 - "$ENH_RATE" <<'PY'
from fractions import Fraction
import sys
rate = Fraction(sys.argv[1])
if rate <= 0:
    raise SystemExit("invalid enhanced frame rate")
print(f"{float(rate):.12f}")
PY
)

# Timing contract. The comparison below reconstructs what the derived file
# should look like, and that reconstruction assumes the derived file was made
# by field-rate deinterlacing (bwdif mode=1) of an interlaced source: two
# output pictures per source packet, hence SOURCE_MULTIPLIER=2. A progressive
# source, a frame-rate (mode=0) deinterlace, a frame-rate conversion, or any
# other cadence change breaks that assumption -- the reconstruction will not
# align and the run is rejected by the confidence checks rather than
# mis-corrected. An interlaced source left at multiplier 1 is likewise only
# comparable if the derived file kept the source cadence.
SOURCE_FILTER=""
SOURCE_MULTIPLIER=1
case "${SOURCE_FIELD:-unknown}" in
    bb|bff) SOURCE_FILTER="bwdif=mode=1:parity=bff:deint=all,"; SOURCE_MULTIPLIER=2 ;;
    tt|tff) SOURCE_FILTER="bwdif=mode=1:parity=tff:deint=all,"; SOURCE_MULTIPLIER=2 ;;
esac
if [[ "$SOURCE_CODEC" == "dvvideo" && "$SOURCE_MULTIPLIER" -eq 1 ]]; then
    # Raw DV commonly reports field_order=unknown because the elementary
    # stream has no container field-order metadata. NTSC DV is bottom-field
    # first by definition of the format, so assume that rather than guessing.
    SOURCE_FILTER="bwdif=mode=1:parity=bff:deint=all,"
    SOURCE_MULTIPLIER=2
fi
if [[ "$SOURCE_CODEC" == "dvvideo" && "$SOURCE" == *.dv ]]; then
    # Raw DV has no container index, so frame count comes from the fixed frame
    # size. 120000 bytes is NTSC DV; PAL is 144000, and a PAL file whose frame
    # count happens to be a multiple of five would divide evenly here and give a
    # silently wrong answer. Gate on the declared cadence instead: NTSC DV is
    # 30000/1001 and PAL is 25, and the DV header carries it, so this costs one
    # header read. (Counting packets to cross-check would also work but means
    # reading the whole file -- over seven minutes on a 24GB capture, before any
    # SSIM work has started.)
    [[ "$SOURCE_RATE" == "30000/1001" ]] || die \
"raw .dv declares ${SOURCE_RATE} fps, not NTSC 30000/1001; the 120000-byte frame size does not apply"
    SOURCE_BYTES=$(stat -Lc %s "$SOURCE")
    (( SOURCE_BYTES % 120000 == 0 )) || die "raw NTSC DV size is not divisible by 120000 bytes/frame"
    SOURCE_VIDEO_FRAMES=$(( SOURCE_BYTES / 120000 * SOURCE_MULTIPLIER ))
else
    SOURCE_PACKETS=$(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$SOURCE")
    [[ "$SOURCE_PACKETS" =~ ^[0-9]+$ ]] || die "could not count source video packets"
    SOURCE_VIDEO_FRAMES=$(( SOURCE_PACKETS * SOURCE_MULTIPLIER ))
fi
[[ "$ENH_VIDEO_FRAMES" =~ ^[0-9]+$ ]] || die "enhanced MP4 does not report nb_frames"
COUNT_DELTA=$(( ENH_VIDEO_FRAMES - SOURCE_VIDEO_FRAMES ))

echo "Source:   $SOURCE"
echo "Enhanced: $ENHANCED"
echo "Cadence:  ${FPS} fps"
echo "Frames:   source(post-filter)=$SOURCE_VIDEO_FRAMES enhanced=$ENH_VIDEO_FRAMES delta=$(printf '%+d' "$COUNT_DELTA")"
echo
echo "Scanning leading content offsets with SSIM (${SAMPLE_SECONDS}s from frame zero)..."

RESULTS=$(mktemp)
trap 'rm -f "$RESULTS"' EXIT

# Score every candidate offset over one time window and print "shift margin".
# Windowing exists for the consensus fallback below: the window is applied after
# the setpts renumbering, so both branches are cut at the same content position
# regardless of container timestamps, and decoding still starts at zero (cheap
# at these lengths, and immune to keyframe-seek drift that -ss would introduce).
scan_window() {
    local win_start=$1 win_len=$2 window="" shift SCORE
    if (( win_start > 0 )); then
        window="trim=start=${win_start}:duration=${win_len},setpts=PTS-STARTPTS,"
    fi
    : > "$RESULTS"
    for (( shift=-MAX_SHIFT; shift<=MAX_SHIFT; shift++ )); do
        local LEFT_TRIM="" RIGHT_TRIM=""
        if (( shift > 0 )); then
            LEFT_TRIM="trim=start_frame=${shift},"
        elif (( shift < 0 )); then
            RIGHT_TRIM="trim=start_frame=$((-shift)),"
        fi
        SCORE=$(ffmpeg -hide_banner -loglevel info \
            -i "$ENHANCED" -i "$SOURCE" \
            -filter_complex \
            "[0:v]${LEFT_TRIM}setpts=N/(${FPS}*TB),${window}scale=${SOURCE_W}:${SOURCE_H}:flags=bicubic,setsar=1,format=yuv420p[left];\
[1:v]${SOURCE_FILTER}${RIGHT_TRIM}setpts=N/(${FPS}*TB),${window}setsar=1,format=yuv420p[right];\
[left][right]ssim" \
            -t "$(( win_start + win_len ))" -an -f null - 2>&1 |
            sed -n 's/.*SSIM.*All:\([^ ]*\).*/\1/p' | tail -n 1)
        [[ -n "$SCORE" ]] || die "SSIM comparison failed at shift $shift (window ${win_start}s)"
        printf '%d %.9f\n' "$shift" "$SCORE" >> "$RESULTS"
        # Progress goes to stderr: stdout is the function's result line, which
        # the caller reads with a command substitution.
        (( win_start == 0 )) && printf '  shift %+d: %.6f\n' "$shift" "$SCORE" >&2
    done
    local w_shift w_best w_second
    read -r w_shift w_best < <(sort -k2,2gr "$RESULTS" | sed -n '1p')
    read -r _ w_second < <(sort -k2,2gr "$RESULTS" | sed -n '2p')
    python3 - "$w_shift" "$w_best" "$w_second" <<'PY'
import sys
print(f"{sys.argv[1]} {float(sys.argv[2]):.9f} {float(sys.argv[2]) - float(sys.argv[3]):.9f}")
PY
}

read -r BEST_SHIFT BEST_SCORE MARGIN < <(scan_window 0 "$SAMPLE_SECONDS")

DELAY=$(python3 - "$BEST_SHIFT" "$FPS" <<'PY'
import sys
print(f"{int(sys.argv[1]) / float(sys.argv[2]):.9f}")
PY
)
CONFIDENT=$(python3 - "$MARGIN" "$MIN_MARGIN" <<'PY'
import sys
print("yes" if float(sys.argv[1]) >= float(sys.argv[2]) else "no")
PY
)
CONFIDENCE_BASIS=margin

# Second acceptance path: count + window agreement. A thin margin means the
# neighbouring offsets scored almost as well, which happens on footage where
# adjacent frames are nearly identical -- a static shot, a slow pan -- and says
# little on its own about whether the winner is stable. Asking again over
# different content discriminates somewhat: a winner that survives every window
# is better supported than one that moves.
#
# Read the result for exactly what it is. This path does NOT honour
# --min-margin: once the direct check fails, acceptance rests on exact
# frame-count agreement plus unanimity across the windows, each clearing only
# CONSENSUS_MIN_MARGIN. A strict --min-margin therefore does not bound it.
#
# Nor is unanimity strong evidence by itself. All three windows are
# --sample-seconds long and consecutive, so that one option changes both how
# much content is sampled and where -- and the verdict with it: on near-static
# footage observed here, three 4s windows agreed on an offset that three 12s
# windows split 4:3 across a wider scan. Treat exact frame-count agreement as
# the substantive evidence and window unanimity as supporting only.
#
# Attempted solely when the frame-count delta independently agrees with the
# offset, so it widens nothing on files where the two measurements disagree.
if [[ "$CONFIDENT" != yes ]] && (( BEST_SHIFT != 0 )) && (( COUNT_DELTA == BEST_SHIFT )); then
    CONSENSUS_TOTAL=$(python3 -c 'import sys; print(int(float(sys.argv[1]) // float(sys.argv[2])))' \
        "$ENH_DURATION" "$SAMPLE_SECONDS")
    if (( CONSENSUS_TOTAL >= 3 )); then
        echo
        echo "Margin ${MARGIN} is under ${MIN_MARGIN}, but the frame-count delta agrees with"
        echo "offset $(printf '%+d' "$BEST_SHIFT"). Re-checking two further windows; all must agree"
        echo "and each must clear the consensus floor ${CONSENSUS_MIN_MARGIN}."
        CONSENSUS_TOTAL_USED=3
        CONSENSUS_OK=yes
        margin_clears() {
            python3 -c 'import sys; raise SystemExit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' \
                "$1" "$CONSENSUS_MIN_MARGIN"
        }
        margin_clears "$MARGIN" || {
            CONSENSUS_OK=no
            printf '  window 0s-%ss: margin %.6f is under the consensus floor %s\n' \
                "$SAMPLE_SECONDS" "$MARGIN" "$CONSENSUS_MIN_MARGIN"
        }
        for w in 1 2; do
            read -r W_SHIFT W_SCORE W_MARGIN < <(scan_window $(( w * SAMPLE_SECONDS )) "$SAMPLE_SECONDS")
            printf '  window %ss-%ss: best %+d (SSIM %.6f, margin %.6f)\n' \
                "$(( w * SAMPLE_SECONDS ))" "$(( (w+1) * SAMPLE_SECONDS ))" "$W_SHIFT" "$W_SCORE" "$W_MARGIN"
            (( W_SHIFT == BEST_SHIFT )) || CONSENSUS_OK=no
            margin_clears "$W_MARGIN" || {
                CONSENSUS_OK=no
                printf '    (margin under the consensus floor %s)\n' "$CONSENSUS_MIN_MARGIN"
            }
        done
        if [[ "$CONSENSUS_OK" == yes ]]; then
            CONFIDENT=yes
            CONFIDENCE_BASIS=count+window-agreement
            echo "  Accepted on count+window agreement: the frame-count delta and all"
            echo "  ${CONSENSUS_TOTAL_USED} windows select $(printf '%+d' "$BEST_SHIFT"). This did not satisfy --min-margin"
            echo "  (${MIN_MARGIN}); it is a separate, weaker basis. See --help."
        else
            echo "  Not accepted: the windows do not agree, or one fell under the consensus floor."
        fi
    else
        echo
        echo "Margin ${MARGIN} is under ${MIN_MARGIN}; file is too short for multi-window confirmation."
    fi
fi

echo
echo "Best content offset: $(printf '%+d' "$BEST_SHIFT") frame(s), SSIM=$BEST_SCORE"
echo "Second-best margin:  $MARGIN (required: $MIN_MARGIN)"
COUNT_DIVERGENCE=$(( COUNT_DELTA - BEST_SHIFT ))
(( COUNT_DIVERGENCE < 0 )) && COUNT_DIVERGENCE=$(( -COUNT_DIVERGENCE ))
if (( COUNT_DELTA == BEST_SHIFT )); then
    echo "Frame-count sanity: PASS (delta $(printf '%+d' "$COUNT_DELTA") matches content offset)"
elif (( COUNT_DIVERGENCE <= COUNT_DIVERGENCE_TOLERANCE )); then
    echo "Frame-count sanity: PASS (delta $(printf '%+d' "$COUNT_DELTA") vs content offset $(printf '%+d' "$BEST_SHIFT"); ${COUNT_DIVERGENCE} frame(s) of unlocated variance, within tolerance $COUNT_DIVERGENCE_TOLERANCE)"
    echo "[NOTE] Totals differ from the leading offset by ${COUNT_DIVERGENCE} frame(s), so past the head"
    echo "       the file runs a net ${COUNT_DIVERGENCE} picture(s) off; this check neither locates that"
    echo "       nor separates drops from duplicates. The audio shift follows the SSIM"
    echo "       leading offset, which is what sync depends on, and does not repair it."
else
    CONFIDENT=no
    echo "Frame-count sanity: FAIL (delta $(printf '%+d' "$COUNT_DELTA") vs content offset $(printf '%+d' "$BEST_SHIFT"); ${COUNT_DIVERGENCE} frame(s) apart, tolerance $COUNT_DIVERGENCE_TOLERANCE)"
    echo "[WARN] Total frame counts and SSIM alignment disagree by more than the"
    echo "       tolerance allows; refusing to apply an audio offset."
fi
echo "Recommended audio timestamp shift: ${DELAY}s"
if [[ "$BEST_SHIFT" -eq "$MAX_SHIFT" || "$BEST_SHIFT" -eq $((-MAX_SHIFT)) ]]; then
    CONFIDENT=no
    echo "[WARN] Best result is at the scan boundary; increase --max-shift."
fi
# Classify the file's existing audio start against the shift just measured.
# A correction moves audio to (original start + delay), so on a second run the
# same leading duplicates are still present, SSIM reports the same offset, and
# the only thing distinguishing "already corrected" from "needs correcting" is
# where the audio actually sits. Treating any non-zero start as corrected would
# be wrong: AAC encoder priming, MP4 edit lists and preserved source timing all
# produce a legitimately non-zero start on an uncorrected file. So test against
# both landmarks and refuse anything that matches neither.
STATE=pending
HALF_FRAME=$(python3 -c 'import sys; print(0.5 / float(sys.argv[1]))' "$FPS")
# Delay implied by the frame-count delta alone. Used to recognise an already
# corrected file when SSIM cannot confirm anything: on footage whose frames are
# nearly identical the offset never becomes confident, so a file corrected by an
# explicit count-supported override would otherwise be re-flagged forever.
COUNT_DELAY=$(python3 -c 'import sys; print(repr(int(sys.argv[1]) / float(sys.argv[2])))' \
    "$COUNT_DELTA" "$FPS")
AUDIO_CLASS=$(python3 - "$ENH_AUDIO_START" "$DELAY" "$HALF_FRAME" <<'PY'
import sys
start, delay, tol = (float(x) for x in sys.argv[1:4])
if abs(start) <= tol:
    print("zero")
elif abs(start - delay) <= tol:
    print("shifted")
else:
    print("other")
PY
)
if [[ "$CONFIDENT" != yes ]]; then
    # No confident SSIM result, so SSIM is not used as evidence either way.
    # If the audio already sits where the frame-count delta says a correction
    # would put it, the file has been corrected; say so rather than demanding
    # review on every future audit.
    if (( COUNT_DELTA != 0 )) && python3 -c \
        'import sys; raise SystemExit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) <= float(sys.argv[3]) else 1)' \
        "$ENH_AUDIO_START" "$COUNT_DELAY" "$HALF_FRAME"; then
        STATE=corrected
    else
        STATE=unconfident
    fi
elif (( BEST_SHIFT == 0 )); then
    STATE=aligned
elif [[ "$AUDIO_CLASS" == shifted ]]; then
    STATE=corrected
elif [[ "$AUDIO_CLASS" == other ]]; then
    if [[ "$ALLOW_NONZERO_AUDIO_START" == true ]]; then
        STATE=pending
    else
        STATE=ambiguous
    fi
fi

# Machine-readable summary for --batch and for external callers. Emitted before
# any exit path below so every outcome, including a refusal, reports one.
printf 'RESULT shift=%+d delay=%s confident=%s basis=%s count_delta=%+d divergence=%d fps=%s audio_start=%s state=%s\n' \
    "$BEST_SHIFT" "$DELAY" "$CONFIDENT" "$CONFIDENCE_BASIS" "$COUNT_DELTA" "$COUNT_DIVERGENCE" "$FPS" \
    "$ENH_AUDIO_START" "$STATE"

# "Already corrected" is decided before the confidence gate, deliberately. A file
# corrected through a count-supported override never becomes SSIM-confident --
# that is why the override was needed -- so gating this on confidence would make
# --apply exit 2 on it forever and leave the mode non-idempotent.
if [[ "$STATE" == corrected ]]; then
    if [[ "$CONFIDENT" == yes ]]; then
        echo "Audio already sits at ${ENH_AUDIO_START}s, matching the ${DELAY}s shift this"
        echo "offset calls for: already corrected. No remux."
    else
        echo "SSIM is inconclusive here, but audio sits at ${ENH_AUDIO_START}s, matching the"
        echo "${COUNT_DELAY}s implied by the +${COUNT_DELTA}-frame count delta: already"
        echo "corrected. No remux."
    fi
    exit 0
fi
if [[ "$CONFIDENT" != yes ]]; then
    echo "[WARN] One or more confidence checks failed."
    [[ "$APPLY" == false ]] || exit 2
fi
case "$STATE" in
    ambiguous)
        echo "[WARN] Audio starts at ${ENH_AUDIO_START}s, which is neither zero nor the"
        echo "       ${DELAY}s shift this offset calls for. That can mean encoder priming,"
        echo "       an edit list, preserved source timing -- or a partly-applied"
        echo "       correction. Refusing to guess; pass --allow-nonzero-audio-start to"
        echo "       shift it by ${DELAY}s regardless."
        [[ "$APPLY" == false ]] || exit 3 ;;
esac
if [[ "$APPLY" == false ]]; then
    echo "Analysis only. Re-run with --apply after reviewing the result."
    exit 0
fi
if (( BEST_SHIFT == 0 )); then
    echo "No leading content mismatch detected; no remux is needed."
    exit 0
fi

if [[ -z "$OUTPUT" ]]; then
    OUTPUT="${ENHANCED%.*}_audio-sync.mp4"
fi
[[ "$OUTPUT" != "$ENHANCED" ]] || die "output must not overwrite the input"
[[ ! -e "$OUTPUT" ]] || die "output already exists: $OUTPUT"
[[ "$OUTPUT" == *.mp4 ]] || die "output filename must end in .mp4"
PARTIAL="${OUTPUT%.mp4}.partial.mp4"
[[ ! -e "$PARTIAL" ]] || die "partial output already exists: $PARTIAL"

echo
echo "Remuxing with audio timestamp shift ${DELAY}s (stream copy; no re-encoding)..."
if ! ffmpeg -hide_banner -y \
    -i "$ENHANCED" -itsoffset "$DELAY" -i "$ENHANCED" \
    -map 0:v:0 -map 1:a:0 -map '0:s?' -map '0:d?' \
    -map_metadata 0 -map_chapters 0 -c copy -movflags +faststart "$PARTIAL"; then
    rm -f -- "$PARTIAL"
    die "FFmpeg remux failed"
fi
mv "$PARTIAL" "$OUTPUT"

IFS=, read -r OUT_VIDEO_CODEC OUT_VIDEO_FRAMES < <(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,nb_frames -of default=nw=1:nk=1 "$OUTPUT" | paste -sd, -)
IFS=, read -r OUT_AUDIO_CODEC OUT_AUDIO_START < <(ffprobe -v error -select_streams a:0 \
    -show_entries stream=codec_name,start_time -of default=nw=1:nk=1 "$OUTPUT" | paste -sd, -)
[[ "$OUT_VIDEO_CODEC" == "$ENH_CODEC" && "$OUT_VIDEO_FRAMES" == "$ENH_VIDEO_FRAMES" ]] ||
    die "output video stream verification failed"
[[ "$OUT_AUDIO_CODEC" == "$ENH_AUDIO_CODEC" ]] || die "output audio codec verification failed"

echo "Created: $OUTPUT"
echo "Verified video: $OUT_VIDEO_CODEC, $OUT_VIDEO_FRAMES frames (stream copied)"
echo "Verified audio: $OUT_AUDIO_CODEC, start_time=${OUT_AUDIO_START}s (stream copied)"

if [[ "$REPLACE" == true ]]; then
    # Same gate the batch layer applies: the original is only removed once the
    # replacement has been checked against it, never on the strength of the
    # remux exiting zero.
    EXPECTED_START=$(python3 -c 'import sys; print(repr(float(sys.argv[1]) + float(sys.argv[2])))' \
        "$ENH_AUDIO_START" "$DELAY")
    verify_synced_copy "$ENHANCED" "$OUTPUT" "$DELAY" "$FPS" "$EXPECTED_START" ||
        die "verification failed; original left in place, corrected copy kept at $OUTPUT"
    chmod --reference="$ENHANCED" "$OUTPUT" 2>/dev/null || true
    mv -f "$OUTPUT" "$ENHANCED"
    echo "Replaced original in place: $ENHANCED"
fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
