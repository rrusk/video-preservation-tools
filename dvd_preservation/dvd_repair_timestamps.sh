#!/usr/bin/env bash
# Repair a VOB-concatenated MPEG program stream whose timestamps restart at a
# DVD title boundary.  Video, audio, and compatible subtitle streams are copied
# without re-encoding when possible; a verified boundary fallback re-encodes audio.

{
SCRIPT_VERSION="1.0.0"

main() {
set -euo pipefail

usage() {
    cat <<'EOF'
dvd_repair_timestamps.sh — make a timestamp-reset DVD MPG seekable/playable

Usage:
  dvd_repair_timestamps.sh INPUT.mpg

The input is replaced atomically after the repaired temporary file passes
video-duration and audio-continuity validation. The original remains untouched
on failure. No backup or failed candidate is retained.

Options:
  -h, --help  Show this help.
  -V, --version Show the version and exit.

Normally a lossless stream remux. If audio validation fails, the supported
single-reset/duplicate-picture boundary repair is attempted: it preserves video
payloads, adds one picture interval and leading boundary silence, and re-encodes
AC-3 audio. Other patterns are refused. The repair is recorded in annotations.

Normal path:
  video       MPEG-2 copied unchanged
  audio       AC-3/MP2/etc. copied unchanged
  container   rebuilt as MPEG-2 program stream with 512-byte packets
  chapters    not read or added
EOF
}

INPUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"; exit 0 ;;
        -*) echo "[ERROR] Unknown option: $1" >&2; printf "Try '%s --help' for more information.
" "${0##*/}" >&2; exit 2 ;;
        *)
            [[ -z "$INPUT" ]] || { echo "[ERROR] Only one input is allowed" >&2; exit 2; }
            INPUT="$1"; shift ;;
    esac
done

[[ -n "$INPUT" ]] || { usage >&2; exit 2; }
[[ -f "$INPUT" ]] || { echo "[ERROR] Input not found: $INPUT" >&2; exit 1; }
command -v ffmpeg >/dev/null 2>&1 || { echo "[ERROR] ffmpeg is required" >&2; exit 1; }
command -v ffprobe >/dev/null 2>&1 || { echo "[ERROR] ffprobe is required" >&2; exit 1; }

AUDIO_TIMING="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/dvd_audio_timing.py"
[[ -r "$AUDIO_TIMING" ]] || { echo "[ERROR] Missing helper: $AUDIO_TIMING" >&2; exit 1; }
BOUNDARY_REPAIR="${AUDIO_TIMING%/*}/dvd_boundary_repair.py"
[[ -r "$BOUNDARY_REPAIR" ]] || { echo "[ERROR] Missing helper: $BOUNDARY_REPAIR" >&2; exit 1; }
command -v python3 >/dev/null || { echo "[ERROR] python3 is required" >&2; exit 1; }

INPUT=$(realpath "$INPUT")
INPUT_DIR=$(dirname "$INPUT")
INPUT_BASE=$(basename "$INPUT")
OUTPUT="$INPUT"
WORK_DIR="$INPUT_DIR"

TEMP_OUTPUT=$(mktemp "${WORK_DIR}/.dvd_repair_timestamps_XXXXXX.mpg")
BOUNDARY_OUTPUT="${TEMP_OUTPUT}.boundary.mpg"
BOUNDARY_REPORT="${TEMP_OUTPUT}.boundary.json"
FFMPEG_LOG=$(mktemp /tmp/dvd_repair_timestamps_XXXXXX.log)
cleanup() {
    # An EXIT trap's own return status becomes the script's exit status, so
    # this has to hand back the status it was entered with. Without it the
    # final conditional below decided the exit code: it is false whenever
    # there was no temporary file to remove, which is the successful case.
    local status=$?
    [[ -n "${TEMP_OUTPUT:-}" && -f "$TEMP_OUTPUT" ]] && rm -f -- "$TEMP_OUTPUT"
    [[ -n "${FFMPEG_LOG:-}" && -f "$FFMPEG_LOG" ]] && rm -f -- "$FFMPEG_LOG"
    rm -f -- "$BOUNDARY_OUTPUT" "$BOUNDARY_REPORT"
    return "$status"
}
trap cleanup EXIT

echo "============================================="
echo "  DVD MPG timestamp repair  v${SCRIPT_VERSION}"
echo "============================================="
echo "  Input : $INPUT"
echo "  Output: replace input after successful validation"
echo "  Method: stream copy first; validated recording-boundary fallback if needed"
echo ""

# The MPEG-2 PS muxer is essential: the generic .mpg muxer targets MPEG-1
# program streams and is not the correct container for DVD AC-3 audio.
set +e
ffmpeg -hide_banner -y \
    -fflags +genpts \
    -i "$INPUT" \
    -map 0:v:0 -map '0:a?' -map '0:s?' \
    -c copy \
    -avoid_negative_ts make_zero \
    -packetsize 512 -f vob \
    "$TEMP_OUTPUT" 2>&1 | tee "$FFMPEG_LOG"
FFMPEG_STATUS=${PIPESTATUS[0]}
set -e
if (( FFMPEG_STATUS != 0 )); then
    echo "[ERROR] FFmpeg failed; the original file was not changed." >&2
    exit 1
fi

# A broken concatenation can contain 2h10m of packets while its final reset PTS
# advertises only 7m08s.  Refuse replacement unless the repaired container's
# reported duration agrees with a packet-count duration estimate.
validate_duration() {
read -r PACKET_COUNT FPS <<<"$(ffprobe -v error -select_streams v:0 \
    -count_packets -show_entries stream=nb_read_packets,avg_frame_rate \
    -of default=noprint_wrappers=1 "$TEMP_OUTPUT" | \
    awk -F= '
        $1=="nb_read_packets" {n=$2}
        $1=="avg_frame_rate"  {split($2,a,"/"); if (a[2]+0 != 0) f=a[1]/a[2]}
        END {print n+0, f+0}')"

REPORTED_DURATION=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$TEMP_OUTPUT" 2>/dev/null || true)

VALIDATION=$(awk -v n="$PACKET_COUNT" -v fps="$FPS" -v reported="${REPORTED_DURATION:-0}" 'BEGIN {
    estimated = (fps > 0) ? n / fps : 0
    ratio = (estimated > 0) ? reported / estimated : 0
    printf "%.3f %.3f %.6f %s", reported, estimated, ratio,
           (n > 0 && fps > 0 && ratio >= 0.98 && ratio <= 1.02) ? "ok" : "fail"
}')
read -r REPORTED_DURATION ESTIMATED_DURATION DURATION_RATIO VALIDATION_STATUS <<<"$VALIDATION"

echo ""
echo "--- Validation ---"
echo "  Video packets      : $PACKET_COUNT"
echo "  Reported duration  : ${REPORTED_DURATION}s"
echo "  Packet estimate    : ${ESTIMATED_DURATION}s"
echo "  Duration ratio     : $DURATION_RATIO"

if [[ "$VALIDATION_STATUS" != "ok" ]]; then
    echo "[ERROR] Timestamp repair did not produce a trustworthy duration." >&2
    echo "        Original unchanged; temporary output will be removed." >&2
    exit 1
fi

}
validate_duration

if ! python3 "$AUDIO_TIMING" check "$TEMP_OUTPUT"; then
    echo "  Attempting the verified DVD recording-boundary fallback..."
    python3 "$BOUNDARY_REPAIR" \
        "$INPUT" "$TEMP_OUTPUT" --output "$BOUNDARY_OUTPUT" --report "$BOUNDARY_REPORT"
    mv -f -- "$BOUNDARY_OUTPUT" "$TEMP_OUTPUT"
    python3 "$AUDIO_TIMING" check "$TEMP_OUTPUT"
    validate_duration
fi

# Preserve the archival file's mode and DVD-derived modification time before
# atomically installing the validated replacement.
chmod --reference="$INPUT" "$TEMP_OUTPUT"
touch --reference="$INPUT" "$TEMP_OUTPUT"
mv -f -- "$TEMP_OUTPUT" "$OUTPUT"
TEMP_OUTPUT=""
if [[ -f "$BOUNDARY_REPORT" ]]; then
    mkdir -p "${INPUT%.*}.annotations"
    mv -f -- "$BOUNDARY_REPORT" "${INPUT%.*}.annotations/audio_boundary_repair.json"
fi
rm -f -- "$FFMPEG_LOG"
FFMPEG_LOG=""

echo "  [OK] Repaired MPG passed validation."
echo ""
echo "  Replaced: $INPUT_BASE"
echo "  Expected playable duration: ${REPORTED_DURATION}s"

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
