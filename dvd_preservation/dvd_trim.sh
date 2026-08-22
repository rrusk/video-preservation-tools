#!/usr/bin/env bash
# Version: 1.0.0
#
# Current design
# --------------
# - --start is stream-copy only and therefore GOP-rounded. By default it
#   starts at the GOP containing the requested first wanted frame. Optional
#   modifiers select the previous or next GOP.
# - --end is frame-exact. The script stream-copies the main body, re-encodes
#   only the short final span, then verifies the splice.
# - Start and end are handled in one timestamp-normalization and segment pass.
# - Split points are verified against an independent packet-level keyframe
#   scan. If ffmpeg lands on the wrong GOP, the measured error is used for one
#   retry; otherwise the script aborts without replacing the source.
# - trim_record.json records requested and actual boundaries, start policy,
#   and the start offset needed to align a frame-exact DV trim.
#
# Approaches deliberately not used
# --------------------------------
# - Frame-exact start splicing was rejected. This source uses open GOPs, so a
#   copied GOP can reveal backward-referenced B-frames only after it is joined
#   to a re-encoded lead-in, causing duplicate frames and backward timestamps.
# - Searching for a later closed GOP was not viable on the tested DVD stream:
#   only the first GOP in the entire file was explicitly closed.
# - Probing a copied segment by itself was insufficient because its decoded
#   frame set changed after concatenation supplied new decoder state.
# - Direct input seeking with "-ss ... -c copy" is avoided for indexless
#   MPEG-PS because it can begin mid-GOP.
# - A two-stage start/end workflow is unnecessary with GOP-rounded start and
#   doubled the full-file processing time.
#
# ==============================================================================
#
# Script Name: dvd_trim.sh
# Description: Trims the start and/or end of a DVD-derived MPEG-2 file (e.g.
#              from dvd_extract.sh) using stream copy (no re-encode, no
#              quality loss) wherever possible.
#
#              DVD MPEG-2 uses long GOPs (IBBPBBP...), so a lossless cut can
#              only land on an I-frame (keyframe/GOP) boundary. --start is
#              GOP-rounded, not frame-exact: it retains from the GOP
#              containing the requested first wanted frame (or the
#              preceding/following GOP with --start-previous-gop/--start-
#              next-gop), performing no re-encode on that side. --end is
#              frame-accurate: it lands on the exact requested last frame
#              by re-encoding only the short
#              span from the nearest keyframe and splicing it onto the
#              stream-copied majority of the cut. Use
#              extract_mpg_boundary_frames.sh (--window for a decoded-frame
#              inspection range around an approximate --center) to find cut
#              points.
#
#              How cuts are made: direct "-ss ... -c copy" input seeking is
#              unsafe for indexless MPEG-PS and can begin mid-GOP. The script
#              instead makes one sequential segment-muxer pass, verifies each
#              split against an independent keyframe scan, and retries once
#              with the measured correction if ffmpeg lands off target.
#
#              VOB-splice timestamp normalization: dvd_extract.sh joins VOBs
#              with raw `cat`, so internal timestamps can restart near zero.
#              Before scanning, this script performs a stream-copy
#              `-fflags +genpts` pass to create one continuous timeline. The
#              pass reads the whole file to produce a continuous timeline.
#              Known limitation: a cut landing very close to an INTERNAL VOB
#              boundary (not the whole file's start/end) can occasionally
#              fail verification and abort rather than complete -- fail-
#              safe, not fail-corrupt. Nudge --start/--end by a second or
#              two if this happens; it's rare and unrelated to normal usage.
#
#              Output naming: <stem>_trimmed.<ext> alongside the untouched
#              input, not an in-place rename -- avoids colliding with a
#              fresh dvd_extract.sh re-run silently overwriting a trim.
#
#              At least one of --start or --end must be given.
#
#              Timestamps: unlike dv_trim.sh's zero-based DV output, this
#              script keeps the ORIGINAL file's absolute timestamps rather
#              than rebasing to zero -- normal for VOB-derived MPEG-2 (real
#              DVDs rarely start at pts 0 either), and lets every trim be
#              verified exactly against the source. As a convenience,
#              --start 0 is accepted as an alias for the first real raw PTS.
#
# Usage:
#   ./dvd_trim.sh [--start TIME] [--end END_TIME] [--no-save-trimmed] <input.mpg>
#
# Arguments: (see usage()/--help below for full detail)
#   --start TIME         GOP-rounded (not frame-exact); retains from the GOP
#                       containing the requested frame by default.
#   --end END_TIME       Frame-accurate tail trim.
#   --no-save-trimmed   Don't save discarded start/end preview segment(s).
#   --skip-decode-check Skip the full decode sanity pass (on by default).
#   input               Source MPEG-2 (.mpg/.vob) file, e.g. raw output of
#                       dvd_extract.sh.
#
# Trim record (trim_record.json):
#   Every successful trim writes a JSON record to
#     <dir>/<stem>.annotations/trim_record.json
#   (the ".annotations" subdirectory is created if absent, same convention
#   dv_trim.sh and dv_annotate.sh use). Fields: source_file,
#   original_size_bytes, original_duration_secs, requested_start_secs,
#   actual_start_secs, frame_exact_start, start_policy,
#   wanted_frame_offset_secs, wanted_frame_offset_frames,
#   requested_end_secs, actual_end_secs, frame_exact_end,
#   trimmed_duration_secs, trimmed_at. The requested_*/actual_* pair makes
#   the outward-rounding slack at each end explicit and recoverable later
#   without re-deriving it from the file. start_policy records which GOP
#   --start retained (containing_gop/previous_gop/next_gop, or null if no
#   --start was given); wanted_frame_offset_*
#   records the gap (in seconds and frames) between the requested first
#   wanted frame and the GOP boundary actually retained, for aligning a
#   frame-exact DV trim against this MPG.
#
# Examples:
#   Trim start only:
#     ./dvd_trim.sh --start 0:08 tape03.mpg
#
#   Trim end only:
#     ./dvd_trim.sh --end 1:12:40 tape03.mpg
#
#   Trim both ends:
#     ./dvd_trim.sh --start 0:08 --end 1:12:40 tape03.mpg
#
#   Trim and suppress saving of the discarded segments:
#     ./dvd_trim.sh --start 0:08 --end 1:12:40 --no-save-trimmed tape03.mpg
#

# ==============================================================================

{
SCRIPT_VERSION="1.0.0"

# ------------------------------------------------------------------------------
# Usage
# ------------------------------------------------------------------------------
usage() {
    echo "Usage: $0 [--start TIME] [--start-previous-gop|--start-next-gop] [--end TIME]"
    echo "          [--no-save-trimmed] [--skip-decode-check] <input.mpg>"
    echo "  --allow-anomalies: approximate stream-copy cut to *_trimmed_unverified.mpg;"
    echo "    writes warning/decode logs; no exact-boundary or audio timing guarantee."
    echo "  Audio packets and their source A/V offset are verified before publication."
    echo "  Output uses 512-byte MPEG-PS packets; audio is copied through the tail."
    echo "  At least one of --start or --end is required."
    echo "  Times: HH:MM:SS, MM:SS, or seconds (decimals allowed)."
    echo ""
    echo "  --start TIME"
    echo "      Not frame-exact. By default, starts at the GOP containing the"
    echo "      requested first wanted frame (GOP N). This minimizes retained"
    echo "      non-content header and performs no video re-encoding. Because DVD"
    echo "      MPEG-2 often uses open GOPs, some leading pictures in GOP N can"
    echo "      depend on GOP N-1. Inspect the trimmed opening; if wanted frames"
    echo "      are missing, damaged, frozen, or reordered, rerun with"
    echo "      --start-previous-gop. If retaining header is worse than losing"
    echo "      some opening content, use --start-next-gop instead."
    echo "      TIME uses raw PTS; 0 is accepted as an alias for the beginning."
    echo ""
    echo "  --start-previous-gop"
    echo "      Modifier for --start. Starts at GOP N-1 instead of GOP N, retaining"
    echo "      the preceding reference GOP. This is more conservative but normally"
    echo "      leaves roughly one additional GOP of non-content lead-in."
    echo ""
    echo "  --start-next-gop"
    echo "      Modifier for --start. Starts at GOP N+1 instead of GOP N. This"
    echo "      intentionally discards the remainder of GOP N, including any wanted"
    echo "      opening frames in it, to avoid retaining the GOP containing the"
    echo "      requested boundary. Because GOP N+1 may itself be open, its earliest"
    echo "      dependent pictures can also be dropped by a decoder. Inspect the"
    echo "      result. Mutually exclusive with --start-previous-gop."
    echo ""
    echo "  --end TIME"
    echo "      Frame-exact. TIME is the PTS of the LAST frame to retain. The script"
    echo "      stream-copies through the preceding keyframe, re-encodes only the"
    echo "      short final span, and appends it."
    echo ""
    echo "  --start and --end are handled in one normalization/segment workflow;"
    echo "  only the short exact tail is re-encoded."
    echo ""
    echo "  Discarded start/end previews are saved by default. Use"
    echo "  --no-save-trimmed to suppress them. A full decode sanity check runs by"
    echo "  default; --skip-decode-check omits it for faster iteration."
    echo ""
    echo "  Boundary selection: use extract_mpg_boundary_frames.sh."
    echo "    --start: PTS of the FIRST frame showing wanted content."
    echo "    --end:   PTS of the LAST frame showing wanted content."
    echo "  -h, --help Show this help and exit."
    echo "  -V, --version Show the version and exit."
    echo ""
    echo "Examples:"
    echo "  $0 --start 1.934767 --end 7400.025467 tape03.mpg"
    echo "  $0 --start 1.934767 --start-previous-gop --end 7400.025467 tape03.mpg"
    echo "  $0 --start 1.934767 --start-next-gop --end 7400.025467 tape03.mpg"
    echo "  $0 --end 7400.025467 tape03.mpg"
}

# ------------------------------------------------------------------------------
# Seam decision: what to do about the video packet count of a spliced result.
#
# The tail-out used to be built with one padding frame unconditionally, because
# the concat demuxer was recorded here as dropping a frame at the join. Where it
# does not drop one, that pad survives as a DUPLICATED frame in the output --
# observed directly: a 47-frame retained span published 48 frames with the seam
# frame twice. The old check accepted "sum or sum-1" of the two pieces, and
# because the pieces already contained the pad, a correct drop and an incorrect
# non-drop both verified clean.
#
# So the splice is now attempted UNPADDED first and the result is measured
# rather than assumed. This function is the whole decision, kept pure and
# defined before any argument handling so tests can source the script and call
# it directly -- the drop-and-recover branch cannot be reached where the join
# drops nothing, as it does here, and that branch is exactly the one another
# environment could need.
#
#   expected  front packets + UNPADDED tail packets, computed once
#   observed  video packets in the spliced result
#
# Prints one of: accept | retry | refuse
# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
# Seconds arithmetic, always emitted with a fixed decimal count.
#
# awk's bare `print` uses OFMT, which defaults to "%.6g" -- six SIGNIFICANT
# digits, not six decimal places. The fractional precision it keeps therefore
# SHRINKS as the timestamp grows, and the rounding error grows with it. Measured
# on computed sums:
#
#     6362.799767  prints 6362.8    error 0.000233s  0.007 frames
#     6362.823134  prints 6362.82   error 0.003134s  0.094 frames
#    12345.649999  prints 12345.6   error 0.049999s  1.498 frames
#
# At five integer digits -- roughly 2.8 hours and up -- the worst rounding
# approaches 0.05s, about one and a half NTSC frames, which is enough to change
# which frame an exact boundary includes. Below that it is sub-frame. It is not
# a wholesale loss of the fraction; that needs values far larger than any tape.
# Fixed-decimal output makes the arithmetic deterministic at every magnitude,
# which is the contract a seek needs. Every media fixture in this suite is a few
# seconds long, so nothing here can exercise the range where it matters.
# dv_trim.sh's to_seconds carries the same warning.
#
# These are defined before any argument handling so they can be sourced and
# tested directly at values no fixture can reach.
# ------------------------------------------------------------------------------
add_seconds() {  # add_seconds <a> <b>
    awk -v a="$1" -v b="$2" 'BEGIN { printf "%.6f", a + b }'
}

subtract_seconds_floor() {  # subtract_seconds_floor <a> <b>; never below zero
    awk -v a="$1" -v b="$2" 'BEGIN { v = a - b; printf "%.6f", (v < 0 ? 0 : v) }'
}

# Last keyframe strictly before a threshold, as "<index> <timestamp>", or two
# empty fields when there is none. Formatted explicitly: END_KF feeds every seek
# in this tool, and a field passed through untouched only prints verbatim until
# some future edit does arithmetic on it, at which point OFMT "%.6g" rounds it
# by more as the timestamp grows. Defined up here so it can be tested at
# magnitudes no fixture in the suite reaches.
keyframe_before() {  # keyframe_before <threshold> ; keyframe list on stdin
    awk -v t="$1" '
        { if ($1 < t) { idx = NR - 1; val = $1 } }
        END {
            if (idx == "")
                print "", ""
            else
                printf "%d %.6f\n", idx, val + 0
        }
    '
}

seam_verdict() {
    local expected="$1" observed="$2"
    if [[ "$observed" == "$expected" ]]; then
        printf 'accept\n'
    elif [[ "$observed" == $((expected - 1)) ]]; then
        printf 'retry\n'
    else
        printf 'refuse\n'
    fi
}


# Everything from here on acts on a command line, so it is all main()'s:
# sourcing this file defines the pure helpers above and runs none of it.
main() {
# Inside main() on purpose: sourcing this file to reach the pure helpers above
# must not leave errexit and friends set in the caller's shell.
set -euo pipefail

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
START_EXACT_TIME=""
START_PREVIOUS_GOP=false
START_NEXT_GOP=false
END_EXACT_TIME=""
INPUT=""
SAVE_TRIMMED=true
DECODE_CHECK=true
ALLOW_ANOMALIES=false

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --start)
            [[ -z "${2:-}" ]] && { echo "[ERROR] --start requires a time value."; exit 1; }
            START_EXACT_TIME="$2"
            shift 2
            ;;
        --start-exact)
            echo "[ERROR] --start-exact is no longer supported." >&2
            echo "        Use --start for GOP N, or add --start-previous-gop for GOP N-1." >&2
            exit 1
            ;;
        --start-previous-gop)
            START_PREVIOUS_GOP=true
            shift
            ;;
        --start-next-gop)
            START_NEXT_GOP=true
            shift
            ;;
        --end)
            [[ -z "${2:-}" ]] && { echo "[ERROR] $1 requires a time value."; exit 1; }
            END_EXACT_TIME="$2"
            shift 2
            ;;
        --no-save-trimmed)
            SAVE_TRIMMED=false
            shift
            ;;
        --allow-anomalies)
            ALLOW_ANOMALIES=true
            shift
            ;;
        --skip-decode-check)
            DECODE_CHECK=false
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -V|--version)
            printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            usage
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            if [[ -z "$INPUT" ]]; then
                INPUT="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                usage
                exit 1
            fi
            shift
            ;;
    esac
done

echo "dvd_trim.sh version ${SCRIPT_VERSION}"

# ------------------------------------------------------------------------------
# Dependency check
# ------------------------------------------------------------------------------
AUDIO_TIMING="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/dvd_audio_timing.py"
[[ -r "$AUDIO_TIMING" ]] || { echo "[ERROR] Missing helper: $AUDIO_TIMING" >&2; exit 1; }
for cmd in ffmpeg ffprobe gawk python3; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required tool not found: $cmd"
        exit 1
    }
done

if [[ -z "$START_EXACT_TIME" && -z "$END_EXACT_TIME" ]]; then
    echo "[ERROR] At least one of --start or --end must be specified."
    usage
    exit 1
fi

if [[ "$START_PREVIOUS_GOP" == true && -z "$START_EXACT_TIME" ]]; then
    echo "[ERROR] --start-previous-gop requires --start TIME." >&2
    exit 1
fi
if [[ "$START_NEXT_GOP" == true && -z "$START_EXACT_TIME" ]]; then
    echo "[ERROR] --start-next-gop requires --start TIME." >&2
    exit 1
fi
if [[ "$START_PREVIOUS_GOP" == true && "$START_NEXT_GOP" == true ]]; then
    echo "[ERROR] --start-previous-gop and --start-next-gop are mutually exclusive." >&2
    exit 1
fi

if [[ -z "$INPUT" ]]; then
    echo "[ERROR] No input file specified."
    usage
    exit 1
fi

[[ -f "$INPUT" ]] || { echo "[ERROR] File not found: $INPUT"; exit 1; }

if [[ "$ALLOW_ANOMALIES" == true ]]; then
    if [[ "$START_PREVIOUS_GOP" == true || "$START_NEXT_GOP" == true ]]; then
        echo "[ERROR] GOP policy options cannot be used with approximate --allow-anomalies trimming." >&2
        exit 2
    fi
    exec python3 "${AUDIO_TIMING%/*}/dvd_best_effort_trim.py" "$INPUT" \
        --start "${START_EXACT_TIME:-0}" --end "$END_EXACT_TIME"
fi

TRUE_ORIGINAL_INPUT="$INPUT"

# ------------------------------------------------------------------------------
# Helper: convert HH:MM:SS or MM:SS or raw seconds to fractional seconds.
# ------------------------------------------------------------------------------
to_seconds() {
    local T="$1"
    gawk -v t="$T" 'BEGIN {
        n = split(t, a, ":")
        if (n == 3) printf "%.6f", a[1]*3600 + a[2]*60 + a[3]
        else if (n == 2) printf "%.6f", a[1]*60 + a[2]
        else printf "%.6f", t + 0
    }'
}

# ------------------------------------------------------------------------------
# Fail-fast content-range validation.
#
# MPEG-PS format/stream duration metadata cannot be trusted here: raw VOB
# concatenations can reset timestamps and advertise only their final segment.
# Counting video packets is still a fast, decode-free sequential read and gives
# the real frame count; DVD video is constant-frame-rate, so (packets-1)/fps is
# the timestamp of the final content frame. Do this before creating a workdir or
# running the much more expensive normalization pass.
# ------------------------------------------------------------------------------
read -r CONTENT_PACKET_COUNT CONTENT_FPS CONTENT_FIRST_FRAME <<<"$(ffprobe -v error \
    -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets,avg_frame_rate,start_time \
    -of default=noprint_wrappers=1 "$INPUT" 2>/dev/null | \
    awk -F= '
        $1=="nb_read_packets" {n=$2}
        $1=="avg_frame_rate"  {split($2,a,"/"); if (a[2]+0 != 0) f=a[1]/a[2]}
        $1=="start_time"      {s=$2}
        # Fixed decimals, not bare print: `+ 0` makes these computed values, so
        # OFMT "%.6g" applies. avg_frame_rate is the one that bites here --
        # 30000/1001 prints as "29.97", which moves CONTENT_LAST_FRAME by 0.0072s
        # (0.216 frames) over a two-hour tape and shifts the range this validation
        # accepts. start_time truncates the same way once a stream begins at a
        # large PTS.
        END {printf "%d %.9f %.6f", n+0, f+0, (s=="N/A" || s=="" ? 0 : s+0)}')"

if [[ ! "$CONTENT_PACKET_COUNT" =~ ^[0-9]+$ ]] || (( CONTENT_PACKET_COUNT < 1 )) \
   || ! awk -v f="${CONTENT_FPS:-0}" 'BEGIN {exit !(f>0)}'; then
    echo "[ERROR] Cannot determine the video's content range from its packet count." >&2
    echo "        No trim work was started." >&2
    exit 1
fi

# Boundary-frame extraction reports raw PTS, and all later GOP matching in this
# script also uses raw PTS. Include the video stream's non-zero starting PTS in
# this early range check. The former zero-based check happened to work except
# near EOF, where a valid raw PTS could exceed (packet_count-1)/fps by roughly
# the stream-start offset and be rejected before normalization began.
CONTENT_LAST_FRAME=$(awk -v s="$CONTENT_FIRST_FRAME" -v n="$CONTENT_PACKET_COUNT" -v f="$CONTENT_FPS" \
    'BEGIN {printf "%.6f", s + (n-1)/f}')
CONTENT_DURATION=$(awk -v n="$CONTENT_PACKET_COUNT" -v f="$CONTENT_FPS" \
    'BEGIN {printf "%.6f", n/f}')
CONTENT_DURATION_TC=$(awk -v total="$CONTENT_DURATION" 'BEGIN {
    h=int(total/3600); total-=h*3600; m=int(total/60); total-=m*60
    printf "%02d:%02d:%06.3f", h, m, total
}')

START_REQUEST_SECS_EARLY=""
END_REQUEST_SECS_EARLY=""
[[ -n "$START_EXACT_TIME" ]] && START_REQUEST_SECS_EARLY=$(to_seconds "$START_EXACT_TIME")
[[ -n "$END_EXACT_TIME" ]] && END_REQUEST_SECS_EARLY=$(to_seconds "$END_EXACT_TIME")

# Preserve the conventional `--start 0` spelling for "from the beginning."
# MPEG-PS commonly begins at a positive raw PTS, so zero names no actual frame
# in the raw-PTS coordinate system used by boundary extraction and GOP scans.
# Resolve the alias to the first real video PTS now; downstream selection and
# trim_record.json then describe an actual frame rather than a fictitious 0.
if [[ -n "$START_REQUEST_SECS_EARLY" ]] && \
   awk -v t="$START_REQUEST_SECS_EARLY" -v first="$CONTENT_FIRST_FRAME" \
       'BEGIN {exit !(t==0 && first>0)}'; then
    echo "[NOTE] --start 0 means the beginning; using first raw video PTS ${CONTENT_FIRST_FRAME}s." >&2
    START_EXACT_TIME="$CONTENT_FIRST_FRAME"
    START_REQUEST_SECS_EARLY="$CONTENT_FIRST_FRAME"
fi

range_error() {
    local option="$1" entered="$2" seconds="$3"
    echo "[ERROR] ${option} ${entered} (${seconds}s) is beyond the video content." >&2
    echo "        Valid raw-PTS frame range: ${CONTENT_FIRST_FRAME} through ${CONTENT_LAST_FRAME}s" >&2
    echo "        Content duration:  ${CONTENT_DURATION_TC} (${CONTENT_DURATION}s," >&2
    echo "                           ${CONTENT_PACKET_COUNT} video frames at ${CONTENT_FPS} fps)" >&2
    echo "        No trim work was started." >&2
    exit 1
}

range_error_before_start() {
    local option="$1" entered="$2" seconds="$3"
    echo "[ERROR] ${option} ${entered} (${seconds}s) is before the video content." >&2
    echo "        Valid raw-PTS frame range: ${CONTENT_FIRST_FRAME} through ${CONTENT_LAST_FRAME}s" >&2
    echo "        No trim work was started." >&2
    exit 1
}

if [[ -n "$START_REQUEST_SECS_EARLY" ]] && \
   awk -v t="$START_REQUEST_SECS_EARLY" -v first="$CONTENT_FIRST_FRAME" \
       'BEGIN {exit !(t<first)}'; then
    range_error_before_start "--start" "$START_EXACT_TIME" "$START_REQUEST_SECS_EARLY"
elif [[ -n "$START_REQUEST_SECS_EARLY" ]] && \
   awk -v t="$START_REQUEST_SECS_EARLY" -v last="$CONTENT_LAST_FRAME" \
       'BEGIN {exit !(t>last)}'; then
    range_error "--start" "$START_EXACT_TIME" "$START_REQUEST_SECS_EARLY"
fi
if [[ -n "$END_REQUEST_SECS_EARLY" ]] && \
   awk -v t="$END_REQUEST_SECS_EARLY" -v first="$CONTENT_FIRST_FRAME" \
       'BEGIN {exit !(t<first)}'; then
    range_error_before_start "--end" "$END_EXACT_TIME" "$END_REQUEST_SECS_EARLY"
elif [[ -n "$END_REQUEST_SECS_EARLY" ]] && \
   awk -v t="$END_REQUEST_SECS_EARLY" -v last="$CONTENT_LAST_FRAME" \
       'BEGIN {exit !(t>last)}'; then
    range_error "--end" "$END_EXACT_TIME" "$END_REQUEST_SECS_EARLY"
fi
if [[ -n "$START_REQUEST_SECS_EARLY" && -n "$END_REQUEST_SECS_EARLY" ]] && \
   awk -v s="$START_REQUEST_SECS_EARLY" -v e="$END_REQUEST_SECS_EARLY" \
       'BEGIN {exit !(s>=e)}'; then
    echo "[ERROR] --start ${START_EXACT_TIME} must be before --end ${END_EXACT_TIME}." >&2
    echo "        No trim work was started." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Helper: list every keyframe pts (seconds) in $1, one per line, in order.
#
# Uses PACKET-level data (pts_time,flags), not frame-level decode
# (-skip_frame nokey) -- confirmed on a real disc that frame-level scanning
# returned malformed pts for every keyframe, while packet-level data (no
# decode needed) was clean. -of csv=p=0 emits a trailing comma even for two
# fields; tr ',' ' ' (not tr -d) turns it into whitespace for awk.
#
# Filters out entries with a malformed/missing pts_time (confirmed possible
# even at the packet level, e.g. near a corrupted region) -- an unfiltered
# "N/A" reaching downstream comparisons produced a real wrong-cut bug.
# ------------------------------------------------------------------------------
scan_keyframes() {
    local raw valid raw_count valid_count invalid_count
    raw=$(ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 "$1" \
        | tr ',' ' ' \
        | awk '$2 ~ /K/ { print $1 }')
    valid=$(grep -E '^[0-9]+(\.[0-9]+)?$' <<< "$raw" || true)
    raw_count=$([[ -z "$raw" ]] && echo 0 || wc -l <<< "$raw")
    valid_count=$([[ -z "$valid" ]] && echo 0 || wc -l <<< "$valid")
    invalid_count=$((raw_count - valid_count))
    if [[ "$invalid_count" -gt 0 ]]; then
        echo "[WARN] Skipped ${invalid_count} keyframe-flagged packet(s) with a blank/malformed" \
             "pts value -- this can indicate corrupted or truncated data near where they occur." >&2
    fi
    echo "$valid"
}

# ------------------------------------------------------------------------------
# Helper: return the keyframe pts at 0-based index $2 within newline-separated
# keyframe list $1. Used to look up the "preceding keyframe" for the segment
# split-time compensation described in the header.
# ------------------------------------------------------------------------------
nth_keyframe() {
    local list="$1" idx="$2"
    sed -n "$((idx + 1))p" <<< "$list"
}

# ------------------------------------------------------------------------------
# Helper: find the 0-based index of $2 within keyframe list $1 (epsilon
# match, 0.0005s -- ffprobe's pts_time decimal formatting can vary slightly
# across builds even for the same underlying timestamp).
# ------------------------------------------------------------------------------
find_keyframe_index() {
    local list="$1" val="$2"
    awk -v v="$val" '{ d = $1 - v; if (d < 0) d = -d; if (d < 0.0005) { print NR - 1; exit } }' <<< "$list"
}

    dir=$(dirname "$INPUT")
    base=$(basename "$INPUT")
    stem="${base%.*}"
    ext="${base##*.}"
    TARGET="${dir}/${stem}_trimmed.${ext}"

    # <stem>_trimmed.<ext> alongside the untouched input -- not an in-place
    # rename (see header for why). Existing output is overwritten.
    if [[ -f "$TARGET" ]]; then
        echo "[NOTE] $TARGET already exists and will be overwritten." >&2
    fi

    echo "Input:    $INPUT ($(stat -c%s "$INPUT") bytes)"
    [[ -n "$START_EXACT_TIME" ]] && echo "Start:      $START_EXACT_TIME"
    [[ -n "$END_EXACT_TIME"   ]] && echo "End (exact): $END_EXACT_TIME"
    [[ "$SAVE_TRIMMED" == false ]] && echo "Save-trimmed: disabled"
    echo "Started:  $(date)"

    WORKDIR=$(mktemp -d "${dir}/.dvd_trim_work.XXXXXX")
    cleanup() { rm -rf "$WORKDIR"; }
    trap cleanup EXIT

    if ! python3 "$AUDIO_TIMING" check "$INPUT"; then
        echo "[WARN] Source audio timing is irregular; normalized and retained output must still pass validation." >&2
    fi

    # MPEG-PS packets are 512 bytes to avoid AC-3 timestamp ambiguity when
    # FFmpeg 4.4 splits audio frames across larger PES payloads. This is a
    # processing MPG, not a DVD sector image. Every retained stage is checked.
    # Normalize timestamps before scanning. dvd_extract.sh joins VOBs with
    # raw `cat`, so internal PTS values can restart near zero and mislead a
    # packet-level keyframe scan. This stream-copy `-fflags +genpts` pass
    # creates one continuous timeline in a full read/write pass.
    echo "Normalizing timestamps across VOB segment boundaries (one full read/write pass)..."
    NORM_INPUT="${WORKDIR}/normalized.${ext}"
    # -fflags +genpts is an input-side (demuxer) option, so it belongs
    # before -i.
    NORM_ARGS=( -fflags +genpts -i "$INPUT" -c copy -packetsize 512 -f vob )
    NORM_ARGS+=( "$NORM_INPUT" )
    stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats -y \
        "${NORM_ARGS[@]}" 2>&1 | gawk '
        BEGIN { RS = "\r" }
        {
            n = split($0, sublines, "\n")
            for (i = 1; i <= n; i++) {
                line = sublines[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                if (line == "") continue
                if (line ~ /^frame=/) { printf "\r  %s", line; fflush() }
                else                  { printf "\n  %s\n", line; fflush() }
            }
        }'
    echo ""
    [[ ! -s "$NORM_INPUT" ]] && {
        echo "[ERROR] Timestamp normalization pass produced an empty file." >&2
        echo "        Original file is untouched." >&2
        exit 1
    }
    python3 "$AUDIO_TIMING" check "$NORM_INPUT"


    echo "Scanning keyframes (keyframe-only decode, not a full pass)..."
    KEYFRAMES=$(scan_keyframes "$NORM_INPUT")
    [[ -z "$KEYFRAMES" ]] && {
        echo "[ERROR] No keyframes found -- is this a valid MPEG-2 video stream?" >&2
        exit 1
    }
    FIRST_KF=$(nth_keyframe "$KEYFRAMES" 0)
    START_KF="$FIRST_KF"
    START_KF_IDX=0

    # --start: no-reencode GOP rounding. Find the GOP containing the
    # requested first wanted frame (greatest keyframe <= requested time).
    # By default retain from that GOP (N), minimizing non-content header.
    # With --start-previous-gop, retain from N-1 so open-GOP leading pictures
    # keep their preceding reference GOP. The default is intentionally an
    # inspect-and-retry tradeoff, not a guarantee for every open-GOP stream.
    START_REQUEST_SECS=""
    if [[ -n "$START_EXACT_TIME" ]]; then
        START_REQUEST_SECS=$(to_seconds "$START_EXACT_TIME")
        read -r CONTAINING_KF_IDX CONTAINING_KF <<< "$(awk -v t="$START_REQUEST_SECS" '
            { if ($1 <= t) { idx = NR - 1; val = $1 } }
            END { if (val == "") print "0", first; else print idx, val }
        ' first="$FIRST_KF" <<< "$KEYFRAMES")"
        [[ -z "$CONTAINING_KF_IDX" ]] && CONTAINING_KF_IDX=0
        if [[ "$START_PREVIOUS_GOP" == true ]]; then
            if [[ "$CONTAINING_KF_IDX" -gt 0 ]]; then
                START_KF_IDX=$((CONTAINING_KF_IDX - 1))
            else
                START_KF_IDX=0
            fi
            START_POLICY="previous_gop"
        elif [[ "$START_NEXT_GOP" == true ]]; then
            START_KF_IDX=$((CONTAINING_KF_IDX + 1))
            START_POLICY="next_gop"
        else
            START_KF_IDX=$CONTAINING_KF_IDX
            START_POLICY="containing_gop"
        fi
        START_KF=$(nth_keyframe "$KEYFRAMES" "$START_KF_IDX")
        if [[ -z "$START_KF" ]]; then
            if [[ "$START_POLICY" == "next_gop" ]]; then
                echo "[ERROR] --start-next-gop requested, but no following GOP exists after" >&2
                echo "        the GOP containing ${START_REQUEST_SECS}s." >&2
            else
                echo "[ERROR] Could not resolve selected start GOP index ${START_KF_IDX}." >&2
            fi
            exit 1
        fi
        RETAINED_HEADER=$(awk -v a="$START_REQUEST_SECS" -v b="$START_KF" 'BEGIN { printf "%.6f", a-b }')
        echo "  Start: requested ${START_REQUEST_SECS}s; containing GOP starts ${CONTAINING_KF}s"
        if [[ "$START_POLICY" == "previous_gop" ]]; then
            echo "         --start-previous-gop: retaining from GOP N-1 at ${START_KF}s"
            echo "         retained lead-in before requested frame: ${RETAINED_HEADER}s (no start re-encode)"
        elif [[ "$START_POLICY" == "next_gop" ]]; then
            DISCARDED_OPENING=$(awk -v a="$START_REQUEST_SECS" -v b="$START_KF" 'BEGIN { printf "%.6f", b-a }')
            echo "         --start-next-gop: starting at GOP N+1 at ${START_KF}s"
            echo "         requested opening intentionally discarded: ${DISCARDED_OPENING}s (plus any undecodable open-GOP leading pictures)"
        else
            echo "         default: retaining from containing GOP N at ${START_KF}s"
            echo "         inspect opening; rerun with --start-previous-gop if open-GOP damage or loss appears"
            echo "         retained lead-in before requested frame: ${RETAINED_HEADER}s (no start re-encode)"
        fi
    fi

    END_SECS=""
    END_KF=""
    END_KF_IDX=""

    # --end is frame-exact. END_KF is the preceding keyframe, where the
    # lossless cut stops; the
    # gap (TAILOUT_DUR) is re-encoded and APPENDED. Strict "<" (not "<="):
    # the kept segment "ends BEFORE END_KF", so if the target landed
    # exactly on a keyframe, "<=" would degenerate the tail-out to zero
    # duration and silently drop the target frame.
    EXACT_END=false
    TAILOUT_DUR="0"
    if [[ -n "$END_EXACT_TIME" ]]; then
        EXACT_END=true
        END_SECS=$(to_seconds "$END_EXACT_TIME")
        read -r END_KF_IDX END_KF <<< "$(keyframe_before "$END_SECS" <<< "$KEYFRAMES")"
        if [[ -z "$END_KF" ]]; then
            echo "[ERROR] --end ${END_SECS}s is at or before the first keyframe" \
                 "-- nothing to keep." >&2
            exit 1
        fi
        TAILOUT_DUR=$(awk -v a="$END_SECS" -v b="$END_KF" 'BEGIN { printf "%.6f", a - b }')
        echo "  End (exact): ${END_SECS}s -> splicing from keyframe ${END_KF}s" \
             "(re-encoding ${TAILOUT_DUR}s tail-out)"
    fi

    # Build segment split-time requests and cut, with adaptive retry.
    # The segment muxer's split-landing behavior isn't a fixed, guaranteed
    # property of ffmpeg -- confirmed by direct testing it can vary by how
    # many splits are requested together, so a single calibration split
    # tested in isolation was tried and disproven. Instead: attempt with a
    # starting guess (offset 1, the commonly observed case), verify the
    # actual landing via packet-level keyframe flag and exact pts, and if
    # off, compute the exact correction from the real observed landing and
    # retry once. Refuses (original untouched) if the retry also misses.
    OFFSET_START=1
    OFFSET_END=1
    MAX_ATTEMPTS=2

    for ATTEMPT in $(seq 1 "$MAX_ATTEMPTS"); do
        SPLIT_TIMES=()
        N_SPLITS_BEFORE_KEPT=0
        if [[ "$START_KF_IDX" -gt 0 ]]; then
            START_SPLIT_IDX=$((START_KF_IDX - OFFSET_START))
            [[ "$START_SPLIT_IDX" -lt 0 ]] && START_SPLIT_IDX=0
            SPLIT_TIMES+=( "$(nth_keyframe "$KEYFRAMES" "$START_SPLIT_IDX")" )
            N_SPLITS_BEFORE_KEPT=1
        fi
        if [[ -n "$END_KF_IDX" ]]; then
            END_SPLIT_IDX=$((END_KF_IDX - OFFSET_END))
            [[ "$END_SPLIT_IDX" -lt 0 ]] && END_SPLIT_IDX=0
            SPLIT_TIMES+=( "$(nth_keyframe "$KEYFRAMES" "$END_SPLIT_IDX")" )
        fi

        if [[ "${#SPLIT_TIMES[@]}" -eq 0 ]]; then
            # Requested bounds don't actually require dropping anything (e.g.
            # --start before the first keyframe and --end past the last one).
            echo "[ERROR] Requested --start/--end don't require trimming anything" \
                 "(both resolve to the file's existing bounds)." >&2
            exit 1
        fi

        SPLIT_ARG=$(IFS=,; echo "${SPLIT_TIMES[*]}")
        [[ "$ATTEMPT" -gt 1 ]] && echo "Retrying with a measured correction (attempt ${ATTEMPT} of ${MAX_ATTEMPTS})..."
        echo "Cutting via segment muxer (single sequential pass, no seeking)..."
        rm -f "${WORKDIR}"/seg_*."${ext}"
        stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats -y \
            -i "$NORM_INPUT" -c copy -copyts \
            -f segment -segment_format vob -segment_format_options packetsize=512 -segment_times "$SPLIT_ARG" -reset_timestamps 0 \
            "${WORKDIR}/seg_%04d.${ext}" 2>&1 | gawk '
            BEGIN { RS = "\r" }
            {
                n = split($0, sublines, "\n")
                for (i = 1; i <= n; i++) {
                    line = sublines[i]
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                    if (line == "") continue
                    if (line ~ /^frame=/) { printf "\r  %s", line; fflush() }
                    else                  { printf "\n  %s\n", line; fflush() }
                }
            }'
        echo ""

        mapfile -t SEGMENTS < <(ls "${WORKDIR}"/seg_*."${ext}" 2>/dev/null | sort)
        if [[ "${#SEGMENTS[@]}" -eq 0 ]]; then
            echo "[ERROR] Segment cut produced no output files." >&2
            exit 1
        fi

        # Kept segment is at N_SPLITS_BEFORE_KEPT (0 if no --start split, else 1).
        KEPT_IDX="$N_SPLITS_BEFORE_KEPT"
        if [[ "$KEPT_IDX" -ge "${#SEGMENTS[@]}" ]]; then
            echo "[ERROR] Expected a kept segment at index ${KEPT_IDX} but only" \
                 "${#SEGMENTS[@]} segment(s) were produced." >&2
            exit 1
        fi
        KEPT_SEGMENT="${SEGMENTS[$KEPT_IDX]}"

        # Verify the kept segment's first packet is a genuine keyframe at
        # exactly the expected pts before trusting the cut.
        # -read_intervals "%+#1" (not piping through "head -1") avoids a
        # SIGPIPE-under-pipefail abort. tr ',' ' ' (not tr -d) turns the
        # pts_time,flags separator into whitespace without merging fields.
        ACTUAL_FIRST=$(ffprobe -v error -select_streams v:0 -read_intervals "%+#1" \
            -show_entries packet=pts_time,flags -of csv=p=0 "$KEPT_SEGMENT" \
            | tr ',' ' ')
        ACTUAL_FIRST_PTS=$(awk '{print $1}' <<< "$ACTUAL_FIRST")
        ACTUAL_FIRST_FLAGS=$(awk '{print $2}' <<< "$ACTUAL_FIRST")

        START_OK="yes"
        if [[ "$N_SPLITS_BEFORE_KEPT" -eq 1 ]]; then
            if [[ "$ACTUAL_FIRST_FLAGS" != *K* ]]; then
                echo "[ERROR] Kept segment does not start on a keyframe (flags: ${ACTUAL_FIRST_FLAGS})." >&2
                echo "        Refusing to proceed -- this would produce a corrupted trim." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi
            MATCH_OK=$(awk -v a="$ACTUAL_FIRST_PTS" -v b="$START_KF" \
                'BEGIN { d = a - b; if (d < 0) d = -d; print (d < 0.001) ? "yes" : "no" }')
            [[ "$MATCH_OK" != "yes" ]] && START_OK="no"
        fi

        # Confirm the NEXT segment starts exactly at END_KF -- equivalent to
        # confirming the kept segment ends exactly there.
        END_OK="yes"
        if [[ -n "$END_KF" ]]; then
            NEXT_IDX=$((KEPT_IDX + 1))
            if [[ "$NEXT_IDX" -ge "${#SEGMENTS[@]}" ]]; then
                echo "[ERROR] Expected a discarded trailing segment at index ${NEXT_IDX}" \
                     "but only ${#SEGMENTS[@]} segment(s) were produced." >&2
                exit 1
            fi
            NEXT_FIRST=$(ffprobe -v error -select_streams v:0 -read_intervals "%+#1" \
                -show_entries packet=pts_time,flags -of csv=p=0 "${SEGMENTS[$NEXT_IDX]}" \
                | tr ',' ' ')
            NEXT_FIRST_PTS=$(awk '{print $1}' <<< "$NEXT_FIRST")
            MATCH_OK=$(awk -v a="$NEXT_FIRST_PTS" -v b="$END_KF" \
                'BEGIN { d = a - b; if (d < 0) d = -d; print (d < 0.001) ? "yes" : "no" }')
            [[ "$MATCH_OK" != "yes" ]] && END_OK="no"
        fi

        if [[ "$START_OK" == "yes" && "$END_OK" == "yes" ]]; then
            [[ "$N_SPLITS_BEFORE_KEPT" -eq 1 ]] && \
                echo "  > Verified: kept segment starts on a genuine keyframe at ${ACTUAL_FIRST_PTS}s (exact match)."
            [[ -n "$END_KF" ]] && \
                echo "  > Verified: kept segment ends exactly at ${END_KF}s (next segment confirmed at exact match)."
            break
        fi

        if [[ "$ATTEMPT" -eq "$MAX_ATTEMPTS" ]]; then
            [[ "$START_OK" == "no" ]] && echo "[ERROR] Kept segment starts at ${ACTUAL_FIRST_PTS}s, expected exactly ${START_KF}s (after ${MAX_ATTEMPTS} attempts)." >&2
            [[ "$END_OK" == "no" ]] && echo "[ERROR] Discarded trailing segment starts at ${NEXT_FIRST_PTS}s, expected exactly ${END_KF}s (after ${MAX_ATTEMPTS} attempts)." >&2
            echo "        Refusing to proceed -- the cut did not land where computed." >&2
            echo "        Original file is untouched." >&2
            exit 1
        fi

        # Compute the EXACT correction for the next attempt from the real
        # observed landing, rather than guessing again.
        if [[ "$START_OK" == "no" ]]; then
            ACTUAL_START_IDX=$(find_keyframe_index "$KEYFRAMES" "$ACTUAL_FIRST_PTS")
            if [[ -z "$ACTUAL_START_IDX" ]]; then
                echo "[ERROR] Kept segment starts at ${ACTUAL_FIRST_PTS}s, which isn't a keyframe" \
                     "this script scanned -- cannot compute a correction." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi
            DELTA=$((ACTUAL_START_IDX - START_KF_IDX))
            OFFSET_START=$((OFFSET_START + DELTA))
            echo "  (start landed ${DELTA} keyframe(s) off target -- retrying with corrected offset)" >&2
        fi
        if [[ "$END_OK" == "no" ]]; then
            ACTUAL_END_IDX=$(find_keyframe_index "$KEYFRAMES" "$NEXT_FIRST_PTS")
            if [[ -z "$ACTUAL_END_IDX" ]]; then
                echo "[ERROR] Discarded trailing segment starts at ${NEXT_FIRST_PTS}s, which isn't a" \
                     "keyframe this script scanned -- cannot compute a correction." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi
            DELTA=$((ACTUAL_END_IDX - END_KF_IDX))
            OFFSET_END=$((OFFSET_END + DELTA))
            echo "  (end landed ${DELTA} keyframe(s) off target -- retrying with corrected offset)" >&2
        fi
    done

    python3 "$AUDIO_TIMING" check "$KEPT_SEGMENT"

    # ------------------------------------------------------------------------------
    # --end: re-encode the short tail-out span and splice it onto the
    # kept segment, which currently ends exactly at END_KF (the verified
    # split point from the retry loop above).
    # ------------------------------------------------------------------------------
    NEED_SPLICE=false
    [[ "$EXACT_END" == true ]] && NEED_SPLICE=true

    if [[ "$NEED_SPLICE" == true ]]; then
        # Probe the source's actual video/audio parameters ONCE, shared by
        # whichever of lead-in/tail-out is needed -- an interlaced NTSC DVD
        # source spliced against a mismatched field order or frame rate
        # would show a visible flip or judder right at the join.
        V_WIDTH=$(ffprobe -v error -select_streams v:0 -show_entries stream=width \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        V_HEIGHT=$(ffprobe -v error -select_streams v:0 -show_entries stream=height \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        V_FRAMERATE=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        V_FIELD_ORDER=$(ffprobe -v error -select_streams v:0 -show_entries stream=field_order \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        A_CODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        A_RATE=$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        A_CHANNELS=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        A_BITRATE=$(ffprobe -v error -select_streams a:0 -show_entries stream=bit_rate \
            -of csv=p=0 "$NORM_INPUT" | tr -d \,)
        [[ -z "$A_BITRATE" || "$A_BITRATE" == "N/A" ]] && A_BITRATE="192k"

        # Map field_order to the interlace flags ffmpeg's mpeg2video
        # encoder expects. tt/tb and bb/bt are the two real interlaced
        # cases; anything else (progressive, or an unrecognized value) is
        # left unflagged rather than guessed -- this mapping is NOT yet
        # confirmed against real footage, so check the splice point(s) for
        # field-order artifacts before trusting the cut.
        INTERLACE_ARGS=()
        case "$V_FIELD_ORDER" in
            tt|tb) INTERLACE_ARGS=( -flags +ildct+ilme -top 1 ) ;;
            bb|bt) INTERLACE_ARGS=( -flags +ildct+ilme -top 0 ) ;;
            progressive) ;;
            *) echo "[WARN] Unrecognized field_order '${V_FIELD_ORDER}' -- re-encoding" \
                    "without explicit interlace flags. Check the splice point(s) for" \
                    "field-order artifacts before trusting this cut." >&2 ;;
        esac

        # The concat demuxer silently drops one frame at the join between
        # two independently-muxed pieces. FRAME_DUR lets the tail-out
        # build below pad its video start by exactly one frame so that
        # dropped frame is a spare, not real content -- verified via
        # checksums that this closes the gap exactly (no loss, no
        # duplication).
        FRAME_DUR=$(awk -F/ -v fr="$V_FRAMERATE" 'BEGIN {
            split(fr, a, "/"); print (a[1] > 0) ? a[2]/a[1] : 0.033367
        }')

        # Built as a function so the splice can be attempted unpadded first and
        # rebuilt with the historical one-frame overlap only if the join is
        # actually measured to drop a frame. pad_frames is 0 or 1.
        build_tailout() {
            local pad_frames="$1"
            echo "Building frame-exact tail-out (re-encoding ${TAILOUT_DUR}s, ${END_KF}s -> ${END_SECS}s)..."

            # trim's "end" is exclusive, so a small epsilon past END_SECS
            # keeps the target frame itself from being excluded.
            TAIL_INCLUDE_EPSILON=0.01
            tailout_end_boundary=$(add_seconds "$END_SECS" "$TAIL_INCLUDE_EPSILON")

            # Pad the VIDEO start boundary back by one frame -- tail-out is
            # the SECOND piece at this seam (after KEPT_SEGMENT), so it's
            # KEPT_SEGMENT's own last frame that a concat silently drops.
            # Since KEPT_SEGMENT is a stream copy we can't pad directly,
            # tail-out instead re-encodes one extra frame of overlap to
            # spare, verified via checksums to close the gap exactly.
            #
            # AUDIO gets its own, UNPADDED start at END_KF exactly --
            # confirmed by direct testing (a real content-count deficit,
            # not just the expected single-frame seam behavior) that
            # applying the same video-frame-duration offset to audio was
            # wrong: AC-3 frames are a fixed 32ms, video frames are
            # ~33.367ms (NTSC) -- different grids, so shifting the audio
            # trim back by one VIDEO frame doesn't land on a real AC-3
            # frame boundary, and produced a genuine, confirmed decode
            # error and frame-count loss on real footage, not a benign
            # rounding artifact.
            tailout_video_start=$(subtract_seconds_floor "$END_KF" \
                "$(awk -v d="$FRAME_DUR" -v n="$pad_frames" 'BEGIN { printf "%.6f", n * d }')")

            # 10s, not 2s -- see the matching lead-in comment above: a
            # short preroll can land the coarse seek inside an AC-3
            # packet, producing a one-time decoder resync warning
            # unrelated to the actual retained content. Confirmed by
            # direct reasoning on a real run: the warning appeared ~2s
            # before the retained window even started. Still cheap
            # regardless of overall file length.
            TAILOUT_SEEK_MARGIN=10.0
            tailout_seek=$(subtract_seconds_floor "$tailout_video_start" "$TAILOUT_SEEK_MARGIN")
            TAILOUT_RAW="${WORKDIR}/tailout_raw.${ext}"
            TAILOUT_LOG="${WORKDIR}/tailout_build.log"

            # Synchronous redirect (not tee via process substitution --
            # confirmed by direct testing that produces a real race, the
            # subsequent grep sometimes running before the async tee has
            # finished writing and missing a real error). set +e/-e around
            # the call so the exit code is captured explicitly rather than
            # letting errexit abort before the checks below run.
            set +e
            ffmpeg -hide_banner -loglevel warning -y -copyts -ss "$tailout_seek" -i "$NORM_INPUT" \
                -vf "trim=start=${tailout_video_start}:end=${tailout_end_boundary},setpts=PTS-STARTPTS" \
                -af "atrim=start=${END_KF}:end=${tailout_end_boundary},asetpts=PTS-STARTPTS" \
                -c:v mpeg2video -q:v 2 -pix_fmt yuv420p \
                -s "${V_WIDTH}x${V_HEIGHT}" -r "$V_FRAMERATE" "${INTERLACE_ARGS[@]}" \
                -c:a "$A_CODEC" -ar "$A_RATE" -ac "$A_CHANNELS" -b:a "$A_BITRATE" \
                -packetsize 512 -f vob "$TAILOUT_RAW" 2>"$TAILOUT_LOG"
            TAILOUT_FFMPEG_EXIT=$?
            set -e
            cat "$TAILOUT_LOG" >&2

            if [[ "$TAILOUT_FFMPEG_EXIT" -ne 0 ]]; then
                echo "[ERROR] ffmpeg exited with status ${TAILOUT_FFMPEG_EXIT} while building" \
                     "the tail-out (see log above)." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi

            # NOT fatal by itself -- confirmed by direct reasoning that a
            # coarse -ss on MPEG-PS (no seek index) can land inside an
            # AC-3 packet and produce exactly this message as a one-time
            # decoder resync artifact, seconds before the retained window
            # even begins, with ffmpeg recovering and producing a correct
            # result afterward. This grep can't tell that apart from a
            # real error affecting the retained content -- the splice
            # seam check below can, since it verifies the actual output,
            # so this only warns and defers to that.
            if grep -qiE 'error while decoding|invalid data found' "$TAILOUT_LOG"; then
                echo "[WARN] ffmpeg reported a decoder synchronization error while seeking" \
                     "to the tail-out source window. Accepting the result only if the" \
                     "splice seam and full-decode checks below pass." >&2
            fi

            [[ ! -s "$TAILOUT_RAW" ]] && {
                echo "[ERROR] Frame-exact tail-out re-encode produced an empty file." >&2
                echo "        Original file is untouched." >&2
                exit 1
            }

            TAILOUT_DUR_EXPECTED=$(awk -v d="$TAILOUT_DUR" -v f="$FRAME_DUR" -v n="$pad_frames" \
                'BEGIN { printf "%.6f", d + n * f }')
            TAILOUT_DUR_ACTUAL=$(ffprobe -v error -show_entries format=duration \
                -of default=noprint_wrappers=1:nokey=1 "$TAILOUT_RAW" 2>/dev/null)
            TAILOUT_DIFF=$(awk -v a="${TAILOUT_DUR_ACTUAL:-0}" -v b="$TAILOUT_DUR_EXPECTED" \
                'BEGIN { d = a - b; if (d < 0) d = -d; print d }')
            if awk -v d="$TAILOUT_DIFF" 'BEGIN { exit !(d > 0.05) }'; then
                echo "[WARN] Tail-out duration is ${TAILOUT_DUR_ACTUAL}s, expected ~${TAILOUT_DUR_EXPECTED}s --" \
                     "review the spliced result carefully before trusting it." >&2
            fi
            echo "  > Tail-out re-encoded: ${TAILOUT_DUR_ACTUAL}s (frame-exact through ${END_SECS}s," \
                 "$( (( pad_frames > 0 )) && printf '+1 padding frame, retrying a seam that dropped one' || printf 'unpadded' ))"
        }

        # Append the tail-out with the concat demuxer. MPEG-PS/VOB streams
        # have stable MPEG stream IDs but not stable ffprobe stream indexes:
        # whichever packet appears first may make one piece audio-first and
        # another video-first. A plain concat manifest matches by index and
        # can consequently route tail video into the audio stream (and audio
        # into video), producing buffer-underflow warnings and silently
        # dropping the entire tail. Declare the streams by exact MPEG ID so
        # each piece is matched by identity instead. Raw `cat` is not used;
        # it has separately been observed to lose content at this seam.
        # FRONT_SEGMENT is just KEPT_SEGMENT under a name that also made
        # sense when a start-side lead-in could be prepended to it first;
        # kept as-is since it's still the correct piece1 for the arithmetic
        # check below.
        FRONT_SEGMENT="$KEPT_SEGMENT"
        # Also a function: the adaptive splice below may run it twice, once with
        # the unpadded tail and once with a padded rebuild.
        splice_tailout() {
            FRONT_VIDEO_ID=$(ffprobe -v error -select_streams v:0 \
                -show_entries stream=id -of default=nw=1:nk=1 "$FRONT_SEGMENT" \
                | head -n1 | tr -d ',[:space:]')
            FRONT_AUDIO_ID=$(ffprobe -v error -select_streams a:0 \
                -show_entries stream=id -of default=nw=1:nk=1 "$FRONT_SEGMENT" \
                | head -n1 | tr -d ',[:space:]')
            TAIL_VIDEO_ID=$(ffprobe -v error -select_streams v:0 \
                -show_entries stream=id -of default=nw=1:nk=1 "$TAILOUT_RAW" \
                | head -n1 | tr -d ',[:space:]')
            TAIL_AUDIO_ID=$(ffprobe -v error -select_streams a:0 \
                -show_entries stream=id -of default=nw=1:nk=1 "$TAILOUT_RAW" \
                | head -n1 | tr -d ',[:space:]')

            if [[ -z "$FRONT_VIDEO_ID" || -z "$FRONT_AUDIO_ID" ||
                  "$FRONT_VIDEO_ID" != "$TAIL_VIDEO_ID" ||
                  "$FRONT_AUDIO_ID" != "$TAIL_AUDIO_ID" ]]; then
                echo "[ERROR] Cannot splice the exact tail because MPEG stream IDs do not match:" >&2
                echo "        kept video/audio: ${FRONT_VIDEO_ID:-missing} / ${FRONT_AUDIO_ID:-missing}" >&2
                echo "        tail video/audio: ${TAIL_VIDEO_ID:-missing} / ${TAIL_AUDIO_ID:-missing}" >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi

            CONCAT_LIST="${WORKDIR}/concat_tailout.txt"
            printf 'ffconcat version 1.0\n' > "$CONCAT_LIST"
            printf 'stream\nexact_stream_id %s\n' "$FRONT_VIDEO_ID" >> "$CONCAT_LIST"
            printf 'stream\nexact_stream_id %s\n' "$FRONT_AUDIO_ID" >> "$CONCAT_LIST"
            printf "file '%s'\n" "$(realpath "$FRONT_SEGMENT")" >> "$CONCAT_LIST"
            printf "file '%s'\n" "$(realpath "$TAILOUT_RAW")" >> "$CONCAT_LIST"
            SPLICED="${WORKDIR}/spliced.${ext}"
            ffmpeg -hide_banner -loglevel warning -y -copyts \
                -f concat -safe 0 -i "$CONCAT_LIST" \
                -map 0:v:0 -map 0:a:0 -c copy -packetsize 512 -f vob "$SPLICED"
            # An `if`, not `[[ ... ]] && { ... }`: this is the function's last
            # command, and a false test there would make the function itself
            # return non-zero and abort the run under `set -e` -- the same
            # shell-idiom trap the conformance suite checks for elsewhere.
            if [[ ! -s "$SPLICED" ]]; then
                echo "[ERROR] Concatenating the tail-out with the kept segment produced an empty file." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi
        }

        # Adaptive splice. The tail is built WITHOUT padding first and the join
        # is measured; the historical one-frame overlap is rebuilt only if this
        # FFmpeg's concat demuxer actually drops a frame. Padding first and
        # hoping made the pad indistinguishable from content when no drop
        # occurred -- a duplicated frame in the published trim.
        seam_video_packets() {
            ffprobe -v error -select_streams v:0 -count_packets \
                -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$1"
        }
        if [[ "$EXACT_END" == true ]]; then
            build_tailout 0
            SEAM_TAIL_UNPADDED=$(seam_video_packets "$TAILOUT_RAW")
            SEAM_FRONT=$(seam_video_packets "$FRONT_SEGMENT")
            # Computed ONCE, from the unpadded pieces. Recomputing it from a
            # padded tail on the retry would restore the original blind spot,
            # where a pad that was never dropped still added up.
            SEAM_EXPECTED=$(( SEAM_FRONT + SEAM_TAIL_UNPADDED ))
            splice_tailout
            SEAM_OBSERVED=$(seam_video_packets "$SPLICED")

            case "$(seam_verdict "$SEAM_EXPECTED" "$SEAM_OBSERVED")" in
                accept)
                    echo "  > Seam verified: unpadded seam preserved all frames" \
                         "(${SEAM_OBSERVED} video frames)"
                    ;;
                retry)
                    echo "  > One-frame seam drop detected; rebuilding the tail with the" \
                         "historical one-frame overlap..."
                    build_tailout 1
                    SEAM_TAIL_PADDED=$(seam_video_packets "$TAILOUT_RAW")
                    if [[ "$SEAM_TAIL_PADDED" != $((SEAM_TAIL_UNPADDED + 1)) ]]; then
                        echo "[ERROR] The padded tail-out is ${SEAM_TAIL_PADDED} frame(s)," \
                             "expected exactly one more than the unpadded" \
                             "${SEAM_TAIL_UNPADDED}." >&2
                        echo "        Refusing to splice a tail that changed by more than the pad." >&2
                        echo "        Original file is untouched." >&2
                        exit 1
                    fi
                    splice_tailout
                    SEAM_OBSERVED=$(seam_video_packets "$SPLICED")
                    if [[ "$SEAM_OBSERVED" != "$SEAM_EXPECTED" ]]; then
                        echo "[ERROR] Padded retry produced ${SEAM_OBSERVED} video frame(s)," \
                             "expected ${SEAM_EXPECTED}." >&2
                        echo "        Original file is untouched." >&2
                        exit 1
                    fi
                    echo "  > Seam verified: one-frame seam drop detected; padded retry" \
                         "verified (${SEAM_OBSERVED} video frames)"
                    ;;
                *)
                    echo "[ERROR] Splice seam produced ${SEAM_OBSERVED} video frame(s)," \
                         "expected ${SEAM_EXPECTED} (front ${SEAM_FRONT} +" \
                         "tail ${SEAM_TAIL_UNPADDED})." >&2
                    echo "        Only a single dropped frame is a known, recoverable seam" \
                         "behaviour; this is not that." >&2
                    echo "        Original file is untouched." >&2
                    exit 1
                    ;;
            esac
        else
            SPLICED="$FRONT_SEGMENT"
        fi
        KEPT_SEGMENT="$SPLICED"

        # Splice seam verification: whole-piece frame-count arithmetic
        # between the two spliced pieces and the result. Refuses to
        # proceed on any mismatch rather than deliver an unverified cut.

        # Whole-piece frame-count arithmetic check, used for the tail-out
        # (append) seam instead of the windowed check above. Confirmed by
        # direct testing that the windowed check can false-positive here
        # specifically: AC-3 audio frames don't align to the requested cut
        # point, so a naive time-windowed reference count doesn't respect
        # the same audio-frame-boundary constraint the actual trim does,
        # and can show one fewer complete audio frame than the reference
        # window even when the spliced output's content is fully,
        # verifiably correct -- confirmed via this exact arithmetic on a
        # real reproduction: the two pieces' own frame counts summed to
        # exactly the spliced output's total even when the windowed check
        # reported a mismatch. Whole-file counts sidestep the absolute-
        # timestamp-labeling issues the windowed check depends on
        # (already confirmed unreliable for the concat-demuxer-based
        # append direction), at the cost of not localizing where a
        # problem is -- acceptable, since the full-decode pass further
        # below re-verifies the whole output regardless.
        #
        # Uses -count_packets (demux-only), NOT -count_frames (which
        # forces a full decode) -- piece1 here is FRONT_SEGMENT, which for
        # an end-only run (no --start) is the ENTIRE kept portion
        # of the source, potentially hours long. A full decode just to
        # count frames would badly violate this feature's "small, bounded
        # cost" premise. Confirmed via direct comparison that packet and
        # frame counts match exactly for this pipeline's MPEG-2/AC-3
        # content (one packet per frame in practice), so this loses no
        # real precision while being substantially cheaper.
        check_splice_arithmetic() {
            local piece1="$1" piece2="$2" spliced="$3" seam_label="$4"
            local p1_v p2_v spliced_v sum_v p1_a p2_a spliced_a sum_a problems=""

            p1_v=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$piece1")
            p2_v=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$piece2")
            spliced_v=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$spliced")
            p1_a=$(ffprobe -v error -select_streams a:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$piece1")
            p2_a=$(ffprobe -v error -select_streams a:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$piece2")
            spliced_a=$(ffprobe -v error -select_streams a:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$spliced")

            sum_v=$((p1_v + p2_v))
            sum_a=$((p1_a + p2_a))
            echo "  Frame-count check (${seam_label}): video ${p1_v}+${p2_v}=${sum_v} vs spliced" \
                 "${spliced_v}, audio ${p1_a}+${p2_a}=${sum_a} vs spliced ${spliced_a}"

            # Video: tight tolerance (sum or sum-1) -- matches the
            # already-confirmed single-frame drop possible at any
            # cat/concat seam. Anything beyond that is treated as real
            # loss and refused.
            # Video is pinned to the expectation computed from the UNPADDED
            # pieces above, not to a sum of whatever pieces the retry left
            # behind. The old test accepted sum or sum-1, which with a padded
            # tail admitted both a real drop and a pad that was never dropped.
            if [[ "$spliced_v" -ne "$SEAM_EXPECTED" ]]; then
                problems+="VIDEO_COUNT_MISMATCH: expected ${SEAM_EXPECTED} frame(s) from the unpadded pieces, spliced output has ${spliced_v}
"
            fi
            # Audio: wider tolerance (sum, sum-1, or sum-2) -- confirmed
            # by direct testing that AC-3's fixed 32ms frame grid not
            # aligning to the requested cut point can legitimately leave
            # up to a couple fewer complete audio frames than a naive
            # count would suggest, without any real loss.
            if [[ "$spliced_a" -lt $((sum_a - 2)) || "$spliced_a" -gt "$sum_a" ]]; then
                problems+="AUDIO_COUNT_MISMATCH: pieces sum to ${sum_a} frame(s), spliced output has ${spliced_a} (tolerance: $((sum_a - 2)) to ${sum_a})
"
            fi

            if [[ -n "$(tr -d '[:space:]' <<< "$problems")" ]]; then
                echo "[ERROR] Splice verification failed at the ${seam_label} seam:" >&2
                echo "$problems" | grep . >&2
                echo "        Refusing to proceed -- the splice did not verify cleanly." >&2
                echo "        Original file is untouched." >&2
                exit 1
            fi
            echo "  > Splice verified (${seam_label}): frame counts consistent (within the" \
                 "known seam-drop tolerance)"
        }

        if [[ "$EXACT_END" == true ]]; then
            check_splice_arithmetic "$FRONT_SEGMENT" "$TAILOUT_RAW" "$SPLICED" "end"
            # The tail's temporary audio serves only the video splice. Deliver
            # one continuous, bit-identical packet range from the source, so
            # encoder delay and container padding cannot create an audio seam.
            AUDIO_END=$(add_seconds "$END_SECS" "$FRAME_DUR")
            python3 "$AUDIO_TIMING" restore --source "$NORM_INPUT" \
                --front "$FRONT_SEGMENT" --video "$SPLICED" --end "$AUDIO_END" \
                --output "${WORKDIR}/audio_verified.${ext}" \
                --report "${WORKDIR}/audio_timing.json"
            KEPT_SEGMENT="${WORKDIR}/audio_verified.${ext}"
        fi
    fi

    if [[ ! -f "${WORKDIR}/audio_timing.json" ]]; then
        python3 "$AUDIO_TIMING" check "$KEPT_SEGMENT" --report "${WORKDIR}/audio_timing.json"
    fi

    # Full video+audio decode pass on the kept segment -- the only check that
    # actually decodes the trimmed output rather than just inspecting boundary
    # packets. Audio is deliberately included: tail-out construction can print
    # an AC-3 resynchronization warning after its coarse seek, and packet-count
    # arithmetic proves packet presence but not that those packets decode.
    # On by default; skippable for faster iteration once trusted.
    if [[ "$DECODE_CHECK" == true ]]; then
        DECODE_ERRORS=$(ffmpeg -v error -i "$KEPT_SEGMENT" \
            -map 0:v:0 -map 0:a:0 -f null - 2>&1) || {
            echo "[ERROR] Kept segment failed to decode cleanly:" >&2
            echo "$DECODE_ERRORS" >&2
            echo "        Original file is untouched." >&2
            exit 1
        }
        # The null muxer can report collisions after decoded timestamps are
        # rescaled. Packet-level audio validation above remains authoritative.
        if grep -qF 'non monotonically increasing dts' <<< "$DECODE_ERRORS"; then
            echo "[WARN] Null-muxer DTS diagnostic; retained audio packet timing passed validation." >&2
        fi
        OTHER_DECODE_ERRORS=$(grep -vF 'non monotonically increasing dts' <<< "$DECODE_ERRORS" || true)
        [[ -n "$OTHER_DECODE_ERRORS" ]] && {
            echo "[WARN] Decoder reported the following on the kept segment's video/audio streams:" >&2
            echo "$OTHER_DECODE_ERRORS" >&2
            echo "       (non-fatal -- continuing, but review the output)." >&2
        }
    else
        echo "  (skipping full decode check per --skip-decode-check)"
    fi

    if [[ ! -s "$KEPT_SEGMENT" ]]; then
        echo "[ERROR] Kept segment is empty." >&2
        exit 1
    fi

    TRIMMED_DUR=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$KEPT_SEGMENT" 2>/dev/null)
    # SOURCE_DUR is read from $NORM_INPUT, not raw $INPUT -- $INPUT's own
    # format=duration metadata has the same VOB-splice bug as the keyframe
    # scan (confirmed by direct test: it reports something close to just the
    # LAST VOB segment's own duration, not the true total), so only the
    # normalized copy's duration is trustworthy here.
    SOURCE_DUR=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$NORM_INPUT" 2>/dev/null)
    SOURCE_SIZE=$(stat -c%s "$INPUT" 2>/dev/null || echo "null")

    echo "  > Kept segment duration: ${TRIMMED_DUR}s"

    # ------------------------------------------------------------------------------
    # Save discarded segment(s) for review -- natural byproducts of the same
    # segment pass, so they show exactly what was removed at no extra cost.
    # ------------------------------------------------------------------------------
    PREVIEW_START=""
    PREVIEW_END=""
    if [[ "$SAVE_TRIMMED" == true ]]; then
        echo "Saving discarded segment(s) for review..."

        # --start is GOP-rounded, not frame-exact, so the discarded segment
        # genuinely is just the preceding GOP(s) -- nothing exact to build
        # here, unlike the frame-exact tail-out preview below.
        if [[ "$N_SPLITS_BEFORE_KEPT" -eq 1 ]]; then
            PREVIEW_START="${dir}/${stem}_trim_preview_start.${ext}"
            cp "${SEGMENTS[0]}" "$PREVIEW_START"
            echo "  Discarded start (keyframe-rounded) -> $PREVIEW_START"
        fi

        if [[ -n "$END_KF" ]]; then
            PREVIEW_END="${dir}/${stem}_trim_preview_end.${ext}"
            DISCARD_END_OK=false
            if [[ "$EXACT_END" == true ]]; then
                # Bounded 5s window near the cut, not the full discarded
                # trailer -- unlike the start side, this can legitimately be
                # hours of remaining footage, and re-encoding all of it just
                # for a preview would defeat the point.
                DISCARD_END_PREVIEW_WINDOW=5.0
                discard_end_preview_start=$(add_seconds "$END_SECS" "$TAIL_INCLUDE_EPSILON")
                discard_end_preview_stop=$(add_seconds "$discard_end_preview_start" \
                    "$DISCARD_END_PREVIEW_WINDOW")
                discard_end_preview_seek=$(subtract_seconds_floor "$discard_end_preview_start" \
                    "$TAILOUT_SEEK_MARGIN")
                DISCARD_END_RAW="${WORKDIR}/discard_end_raw.${ext}"
                ffmpeg -hide_banner -loglevel warning -y -copyts -ss "$discard_end_preview_seek" \
                    -i "$NORM_INPUT" \
                    -vf "trim=start=${discard_end_preview_start}:end=${discard_end_preview_stop},setpts=PTS-STARTPTS" \
                    -af "atrim=start=${discard_end_preview_start}:end=${discard_end_preview_stop},asetpts=PTS-STARTPTS" \
                    -c:v mpeg2video -q:v 2 -pix_fmt yuv420p \
                    -s "${V_WIDTH}x${V_HEIGHT}" -r "$V_FRAMERATE" "${INTERLACE_ARGS[@]}" \
                    -c:a "$A_CODEC" -ar "$A_RATE" -ac "$A_CHANNELS" -b:a "$A_BITRATE" \
                    -packetsize 512 -f vob "$DISCARD_END_RAW" || true
                if [[ -s "$DISCARD_END_RAW" ]]; then
                    cp "$DISCARD_END_RAW" "$PREVIEW_END"
                    echo "  Discarded end (first ${DISCARD_END_PREVIEW_WINDOW}s past the cut," \
                         "frame-exact) -> $PREVIEW_END"
                    DISCARD_END_OK=true
                else
                    echo "[WARN] Could not build the frame-exact discard-end preview -- falling" \
                         "back to the keyframe-rounded one below for review." >&2
                fi
            fi

            if [[ "$DISCARD_END_OK" == false ]]; then
                # All remaining segments after the kept one make up the
                # trailer; concatenate them if the split logic ever
                # produces more than one (it won't with at most 2 split
                # requests, but this stays correct regardless). This is
                # the fallback if the bounded frame-exact preview build
                # above failed.
                TRAIL_SEGMENTS=( "${SEGMENTS[@]:$((KEPT_IDX + 1))}" )
                if [[ "${#TRAIL_SEGMENTS[@]}" -eq 1 ]]; then
                    cp "${TRAIL_SEGMENTS[0]}" "$PREVIEW_END"
                else
                    CONCAT_LIST="${WORKDIR}/concat_trail.txt"
                    : > "$CONCAT_LIST"
                    for f in "${TRAIL_SEGMENTS[@]}"; do
                        echo "file '$(realpath "$f")'" >> "$CONCAT_LIST"
                    done
                    ffmpeg -hide_banner -loglevel warning -y -copyts \
                        -f concat -safe 0 -i "$CONCAT_LIST" -c copy -packetsize 512 -f vob "$PREVIEW_END"
                fi
                echo "  Discarded end -> $PREVIEW_END"
                if [[ "$EXACT_END" == true ]]; then
                    echo "    NOTE: this file is keyframe-rounded and still contains" \
                         "~${TAILOUT_DUR}s of real, KEPT content, so seeing content in it" \
                         "here is not by itself evidence of a dropped frame."
                fi
            fi
        fi
    fi

    cp "$KEPT_SEGMENT" "$TARGET"
    mkdir -p "${TARGET%.*}.annotations"
    cp "${WORKDIR}/audio_timing.json" "${TARGET%.*}.annotations/audio_timing.json"
    if [[ -f "${INPUT%.*}.annotations/video_bit_repair.json" ]]; then
        cp "${INPUT%.*}.annotations/video_bit_repair.json" "${TARGET%.*}.annotations/video_bit_repair.json"
    fi
    if [[ -f "${INPUT%.*}.annotations/extraction_scope.json" ]]; then
        cp "${INPUT%.*}.annotations/extraction_scope.json" "${TARGET%.*}.annotations/extraction_scope.json"
    fi
    if [[ -f "${INPUT%.*}.annotations/audio_boundary_repair.json" ]]; then
        cp "${INPUT%.*}.annotations/audio_boundary_repair.json" \
            "${TARGET%.*}.annotations/audio_boundary_repair.json"
    fi

    # Preserve the original capture's mtime (the true digitization/DVD-burn
    # date) on the trimmed file. Read directly from $INPUT, which -- unlike
    # dv_trim.sh's in-place rename scheme -- is never touched or renamed by
    # this script.
    touch -r "$INPUT" "$TARGET"

    # ------------------------------------------------------------------------------
    # Start alignment against a frame-exact trim of the same content.
    #
    # The useful alignment value is the selected first wanted frame minus the
    # GOP boundary at which this MPG actually starts. Positive means the MPG
    # retains that much lead-in before the wanted frame. Negative means the
    # chosen start policy begins after the wanted frame and deliberately removes
    # opening wanted content. No attempt is made to infer frame identity from
    # rebased output timestamps because that produces misleading
    # contradictions.
    # ------------------------------------------------------------------------------
    WANTED_FRAME_OFFSET_SECS="null"
    WANTED_FRAME_OFFSET_FRAMES="null"

    if [[ -n "${START_REQUEST_SECS:-}" ]]; then
        VIDEO_RATE=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=avg_frame_rate \
            -of default=noprint_wrappers=1:nokey=1 "$TARGET" \
            | head -n1 | tr -d '[:space:],' || true)

        readarray -t START_ALIGN_VALUES < <(python3 - \
            "$START_REQUEST_SECS" "$START_KF" "$VIDEO_RATE" <<-'PYALIGN'
import sys

requested = float(sys.argv[1])
actual = float(sys.argv[2])
rate = sys.argv[3].strip()
try:
    n, d = rate.split('/', 1)
    fps = float(n) / float(d)
    if fps <= 0:
        raise ValueError
except Exception:
    fps = 30000 / 1001

offset = requested - actual
print(f"{offset:.6f}")
print(int(round(offset * fps)))
PYALIGN
        )
        WANTED_FRAME_OFFSET_SECS="${START_ALIGN_VALUES[0]}"
        WANTED_FRAME_OFFSET_FRAMES="${START_ALIGN_VALUES[1]}"

        echo "Start:"
        echo "  requested first wanted frame: ${START_REQUEST_SECS}s"
        echo "  MPG starts at GOP:            ${START_KF}s"

        if awk -v x="$WANTED_FRAME_OFFSET_SECS" 'BEGIN { exit !(x >= 0) }'; then
            echo "  retained lead-in:             ${WANTED_FRAME_OFFSET_SECS}s (${WANTED_FRAME_OFFSET_FRAMES} frames)"
            echo "Alignment:"
            echo "  frame-exact DV frame 0 matches MPG frame ${WANTED_FRAME_OFFSET_FRAMES}."
        else
            REMOVED_SECS=$(awk -v x="$WANTED_FRAME_OFFSET_SECS" 'BEGIN { printf "%.6f", -x }')
            REMOVED_FRAMES=$(( -WANTED_FRAME_OFFSET_FRAMES ))
            echo "  opening content removed:      ${REMOVED_SECS}s (${REMOVED_FRAMES} frames)"
            echo "Alignment:"
            echo "  MPG begins ${REMOVED_FRAMES} frames after frame-exact DV frame 0."
        fi
    fi

    # ------------------------------------------------------------------------------
    # Trim record (trim_record.json), same shared ".annotations" convention
    # dv_trim.sh and dv_annotate.sh use.
    # ------------------------------------------------------------------------------
    TARGET_DIR=$(dirname "$TARGET")
    TARGET_BASE=$(basename "$TARGET")
    TARGET_STEM="${TARGET_BASE%.*}"
    ANNOTATIONS_DIR="${TARGET_DIR}/${TARGET_STEM}.annotations"
    TRIM_RECORD="${ANNOTATIONS_DIR}/trim_record.json"
    mkdir -p "$ANNOTATIONS_DIR"

    # --start is GOP-rounded. requested_start_secs records the selected
    # first wanted frame; actual_start_secs records the retained GOP boundary.
    # start_policy records whether GOP N, GOP N-1, or GOP N+1 was used.
    REQ_START_JSON="null"
    ACT_START_JSON="$START_KF"
    if [[ -n "${START_REQUEST_SECS:-}" ]]; then
        REQ_START_JSON="$START_REQUEST_SECS"
    fi

    # With --end, the actual end is END_SECS itself thanks to the re-encoded
    # tail-out. Without an end request, the recorded end remains null.
    REQ_END_JSON="null"; [[ -n "$END_SECS" ]] && REQ_END_JSON="$END_SECS"
    if [[ "$EXACT_END" == true ]]; then
        ACT_END_JSON="$END_SECS"
    else
        ACT_END_JSON="null"; [[ -n "$END_KF" ]] && ACT_END_JSON="$END_KF"
    fi

    SOURCE_DUR_JSON="${SOURCE_DUR:-null}"
    # --start is never frame-exact (no --start-exact mode exists since
    # 2.0.0); frame_exact_start is always false.
    EXACT_START_JSON="false"
    EXACT_END_JSON=$([[ "$EXACT_END" == true ]] && echo "true" || echo "false")

    START_POLICY_JSON="${START_POLICY:-none}"

    python3 - "$TRIM_RECORD" "$TRUE_ORIGINAL_INPUT" "$SOURCE_DUR_JSON" \
        "$REQ_START_JSON" "$ACT_START_JSON" "$REQ_END_JSON" "$ACT_END_JSON" \
        "$TRIMMED_DUR" "$SOURCE_SIZE" "$EXACT_START_JSON" "$EXACT_END_JSON" \
        "$START_POLICY_JSON" "$WANTED_FRAME_OFFSET_SECS" \
        "$WANTED_FRAME_OFFSET_FRAMES" <<- 'PYEOF'
import sys, json, os

path, source_file, orig_dur, req_start, act_start, req_end, act_end, \
    trimmed_dur, orig_size, exact_start, exact_end, start_policy, \
    wanted_offset_s, wanted_offset_frames = sys.argv[1:15]

def num_or_none(s):
    if s == "null" or s == "":
        return None
    return float(s)

def int_or_none(s):
    if s == "null" or s == "":
        return None
    return int(s)

record = {
    "source_file": source_file,
    "original_size_bytes": int_or_none(orig_size),
    "original_duration_secs": num_or_none(orig_dur),
    "requested_start_secs": num_or_none(req_start),
    "actual_start_secs": num_or_none(act_start),
    "frame_exact_start": (exact_start == "true"),
    "start_policy": (None if start_policy == "none" else start_policy),
    "wanted_frame_offset_secs": num_or_none(wanted_offset_s),
    "wanted_frame_offset_frames": int_or_none(wanted_offset_frames),
    "requested_end_secs": num_or_none(req_end),
    "actual_end_secs": num_or_none(act_end),
    "frame_exact_end": (exact_end == "true"),
    "trimmed_duration_secs": num_or_none(trimmed_dur),
    "trimmed_at": __import__("datetime").datetime.now().isoformat(timespec="seconds"),
}

tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(record, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
	PYEOF

    echo "Finished: $(date)"
    echo "Trimmed:  $TARGET"
    echo "  mtime preserved from: $INPUT"
    echo "Input (untouched): $INPUT"
    [[ -n "$PREVIEW_START" ]] && echo "Discarded start saved (keyframe-rounded): $PREVIEW_START"
    [[ -n "$PREVIEW_END"   ]] && echo "Discarded end saved:                      $PREVIEW_END"
    echo "Trim record: $TRIM_RECORD"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
