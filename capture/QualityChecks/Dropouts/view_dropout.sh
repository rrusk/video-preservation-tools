#!/usr/bin/env bash
# ==============================================================================
# view_dropout.sh
#
# Extract a short clip for visual inspection of a dropout event, then play
# it in mpv.
#
# Supports both raw DV files (.dv) and MKV files (.mkv).
#
# For .dv files the clip is extracted via dd byte-offset (instant, no seek
# error) since raw NTSC DV frames are exactly 120000 bytes each.
#
# For .mkv (and any other format) the clip is extracted via ffmpeg -ss/-t,
# with the output written as a .mkv file to preserve the codec.
#
# Two timestamp modes:
#
#   Default (centred):  timestamp is the event centre; the clip window is
#                       centred on it, starting DURATION/2 seconds before.
#                       Used by single-event DV view scripts.
#
#   --seek mode:        timestamp is the clip start seek point; the full
#                       DURATION is extracted from that point forward.
#                       Used by merged view scripts where lead-in/lead-out
#                       are already baked into the seek point and duration.
#
# Playback speed can be reduced with --slow (half speed) or --speed RATE
# for any rate (e.g. 0.25 for quarter speed).  Speed can also be adjusted
# live in mpv with [ and ] keys.
#
# The timestamp can be copied directly from VLC's time display.
#
# Usage:
#   view_dropout.sh [--seek] [--slow | --speed RATE] <file.dv|file.mkv> <timestamp> [duration_seconds] [events]
#
#   --seek            Treat timestamp as clip start, not event centre
#   --slow            Play at half speed (equivalent to --speed 0.5)
#   --speed RATE      Play at RATE speed (e.g. 0.25 for quarter speed)
#   timestamp         HH:MM:SS or plain seconds (e.g. "01:56:41" or "7001")
#   duration_seconds  Optional. Seconds of footage to extract (default: 10)
#                     In default mode the window is centred on the timestamp.
#                     In --seek mode the full duration starts at the timestamp.
#   events            Optional comma-separated offset:type list for mpv title
#                     e.g. "+10.2s:spike,+24.8s:flash+blank"
#
# Examples:
#   view_dropout.sh capture.dv 01:56:41
#   view_dropout.sh capture.dv 01:56:41 20
#   view_dropout.sh --slow capture.dv 01:56:41 20
#   view_dropout.sh --speed 0.25 capture.dv 01:56:41 20
#   view_dropout.sh --seek enhanced/capture.mkv 01:03:44 35 '+10.0s:spike,+18.8s:flash+blank'
#
# Output:
#   /tmp/dropout_clip_<timestamp>.dv   — for DV input
#   /tmp/dropout_clip_<timestamp>.mkv  — for MKV/other input
#
# mpv controls:
#   Space      pause / resume
#   .          step forward one frame (when paused)
#   ,          step backward one frame (when paused)
#   Left/Right seek back / forward 5s
#   [ / ]      decrease / increase playback speed (0.1x steps)
#   s          toggle slow speed on/off (returns to normal speed on second press)
#   b          bookmark current frame -> $DROPOUT_BOOKMARK_LOG (default ./dropout_bookmarks.tsv)
#   q          quit
#
# Dependencies: ffmpeg, mpv
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

MPV_CONF=""
MPV_INPUT=""
LUA_SCRIPT=""
BMARK_CAP=""
CLIP=""
cleanup() {
    [[ -z "$MPV_CONF" ]] || rm -f -- "$MPV_CONF"
    [[ -z "$MPV_INPUT" ]] || rm -f -- "$MPV_INPUT"
    [[ -z "$LUA_SCRIPT" ]] || rm -f -- "$LUA_SCRIPT"
    [[ -z "$BMARK_CAP" ]] || rm -f -- "$BMARK_CAP"
    [[ -z "$CLIP" ]] || rm -f -- "$CLIP"
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage:
  view_dropout.sh [OPTIONS] FILE TIMESTAMP [DURATION [EVENTS]]

Description:
  Extract and inspect a short clip around a suspected dropout, with optional
  event markers and bookmark recording.

Options:
      --seek           Treat TIMESTAMP as clip start instead of event center.
      --label TEXT     Viewer and bookmark label.
      --slow           Start at half speed.
      --speed RATE     Initial playback speed.
  -h, --help           Show this help and exit.
  -V, --version        Show the version and exit.

Controls:
  Space pause; arrows seek; comma/period frame step; brackets adjust speed;
  s toggles slow speed; b bookmarks; h toggles help; q quits.

Dependencies:
  ffmpeg, mpv, and python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# Parse optional flags before positional arguments; order of --seek and
# --slow/--speed relative to each other does not matter.
SEEK_MODE=0
MPV_SPEED=""
LABEL=""           # optional human-readable tag (e.g. source stem) for title/log
while [[ "${1:-}" == --* || "${1:-}" == "-h" || "${1:-}" == "-V" ]]; do
    case "${1:-}" in
        --seek)
            SEEK_MODE=1
            shift
            ;;
        --label)
            [[ -z "${2:-}" ]] && { echo "[ERROR] --label requires a value"; exit 1; }
            LABEL="$2"
            shift 2
            ;;
        --slow)
            MPV_SPEED="0.5"
            shift
            ;;
        --speed)
            [[ -z "${2:-}" ]] && { echo "[ERROR] --speed requires a value"; exit 1; }
            MPV_SPEED="$2"
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage; exit 0
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

(( $# >= 2 && $# <= 4 )) || usage_error "FILE, TIMESTAMP, and at most DURATION and EVENTS are required"

for cmd in ffmpeg mpv python3; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "[ERROR] Required command not found: $cmd" >&2; exit 1; }
done

INPUT="$1"
TIMESTAMP="$2"
DURATION="${3:-10}"
# TIMESTAMP and DURATION both end up inside python3 -c expressions below, so a
# value that is not a time or a number is a way to run code rather than a way to
# get the wrong clip. Confirmed by execution before this check existed: a
# DURATION shaped to the surrounding arithmetic ran, and a TIMESTAMP containing
# a quote closed the string literal it was pasted into.
[[ "$TIMESTAMP" =~ ^[0-9]+(:[0-5]?[0-9])?(:[0-5]?[0-9])?([.][0-9]+)?$ ]] || \
    usage_error "TIMESTAMP must be seconds, MM:SS or HH:MM:SS, got: $TIMESTAMP"
[[ "$DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]] && \
    awk -v v="$DURATION" 'BEGIN { exit !(v > 0) }' || \
    usage_error "DURATION must be a positive number of seconds, got: $DURATION"
EVENTS="${4:-}"   # optional comma-separated "+Xs:type" tokens for mpv title
FPS="29.97"
DV_FRAME_BYTES=120000

if [[ ! -f "$INPUT" ]]; then
    echo "[ERROR] File not found: $INPUT"
    exit 1
fi

# Detect input format by extension (lowercase)
INPUT_EXT="${INPUT##*.}"
INPUT_EXT="${INPUT_EXT,,}"

# If no explicit --label was given, derive one from the input filename so the
# viewer always identifies the video being reviewed (the file is already known
# here -- it is what gets written to the bookmark log). Prefer the source stem
# (the part before _maskN_) when present, otherwise the name without extension.
# CRF is an encoding setting rather than source identity, so omit a trailing
# _crfN token from the derived label as well.
if [[ -z "$LABEL" ]]; then
    _base="$(basename "$INPUT")"
    if [[ "$_base" == *_mask[0-9]*_* ]]; then
        LABEL="${_base%%_mask[0-9]*_*}"
        LABEL="${LABEL%_crf[0-9]*}"
    else
        LABEL="${_base%.*}"
    fi
fi

# ------------------------------------------------------------------------------
# Convert timestamp to seconds.  Accepts HH:MM:SS, MM:SS, or plain seconds.
# ------------------------------------------------------------------------------
CENTER_SEC=$(python3 -c '
import sys
parts = sys.argv[1].split(":")
if len(parts) == 3:
    print(int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2]))
elif len(parts) == 2:
    print(int(parts[0]) * 60 + float(parts[1]))
else:
    print(float(parts[0]))
' "$TIMESTAMP")

# Start half the duration before the timestamp (centred mode), or directly
# at the timestamp (seek mode).  Both are clamped to 0.
if [[ "$SEEK_MODE" -eq 1 ]]; then
    START_SEC=$(python3 -c 'import sys; print(max(0.0, float(sys.argv[1])))' "$CENTER_SEC")
else
    START_SEC=$(python3 -c \
        'import sys; print(max(0.0, float(sys.argv[1]) - float(sys.argv[2]) / 2))' \
        "$CENTER_SEC" "$DURATION")
fi
START_FRAME=$(python3 -c 'import sys; print(int(float(sys.argv[1]) * float(sys.argv[2])))' \
    "$START_SEC" "$FPS")
FRAME_COUNT=$(python3 -c 'import sys; print(int(float(sys.argv[1]) * float(sys.argv[2])) + 1)' \
    "$DURATION" "$FPS")

# ------------------------------------------------------------------------------
# Output clip: named by sanitized timestamp; extension matches input format.
# ------------------------------------------------------------------------------
TS_SAFE=$(echo "$TIMESTAMP" | tr ':.' '__')
if [[ "$INPUT_EXT" == "dv" ]]; then
    CLIP="/tmp/dropout_clip_${TS_SAFE}.dv"
else
    CLIP="/tmp/dropout_clip_${TS_SAFE}.mkv"
fi

echo "Input:      $INPUT"
[[ -n "$LABEL" ]] && echo "Video:      $LABEL"
echo "Timestamp:  $TIMESTAMP  (~${CENTER_SEC}s)"
if [[ "$SEEK_MODE" -eq 1 ]]; then
    echo "Window:     ${DURATION}s from seek point ${START_SEC}s"
else
    echo "Window:     ${DURATION}s centred on event (start: ${START_SEC}s)"
fi
if [[ "$INPUT_EXT" == "dv" ]]; then
    echo "Frames:     ${FRAME_COUNT} frames starting at frame ${START_FRAME}"
fi
echo "Clip:       $CLIP"
echo ""

# ------------------------------------------------------------------------------
# Extract the clip.
#
# DV:  dd byte-offset extraction — raw NTSC DV frames are exactly 120000 bytes
#      each and are independently decodable, so dd with bs=120000 lands on
#      frame N instantly with no seek estimation error.
#
# MKV (and other formats): ffmpeg -ss (input seek for speed) + -t (duration).
#      -avoid_negative_ts make_zero ensures clean PTS in the output clip.
#      Stream copy (-c copy) avoids re-encoding so the clip is produced
#      quickly and the original quality is preserved.
# ------------------------------------------------------------------------------
if [[ "$INPUT_EXT" == "dv" ]]; then
    dd if="$INPUT" bs=$DV_FRAME_BYTES skip="$START_FRAME" count="$FRAME_COUNT" \
        of="$CLIP" 2>/dev/null
else
    ffmpeg -y -loglevel error \
        -ss "$START_SEC" \
        -i "$INPUT" \
        -t "$DURATION" \
        -c copy \
        -avoid_negative_ts make_zero \
        "$CLIP"

    # Stream copy can only start at a keyframe, so the clip may begin up to
    # several seconds before START_SEC.  Two probes give the exact correction:
    #
    #   SOURCE_KF  — PTS of the keyframe ffmpeg seeked to in the source
    #   CLIP_START — PTS of the first frame in the extracted clip
    #                (non-zero because -avoid_negative_ts make_zero shifts
    #                 by the most-negative PTS, not necessarily to 0.000)
    #
    # Total offset to add to nominal event offsets:
    #   clip_offset = (START_SEC - SOURCE_KF) - CLIP_START
    SOURCE_KF=$(ffprobe -v error \
        -read_intervals "${START_SEC}%+#1" \
        -select_streams v:0 \
        -show_entries frame=best_effort_timestamp_time \
        -of default=noprint_wrappers=1:nokey=1 \
        "$INPUT" 2>/dev/null | head -1 || true)

    CLIP_START=$(ffprobe -v error \
        -read_intervals "%+#1" \
        -select_streams v:0 \
        -show_entries frame=best_effort_timestamp_time \
        -of default=noprint_wrappers=1:nokey=1 \
        "$CLIP" 2>/dev/null | head -1 || true)

    if [[ -n "$SOURCE_KF" && -n "$CLIP_START" && -n "$EVENTS" ]]; then
        EVENTS=$(python3 -c "
import re, sys
# float(), not interpolation: source_kf and clip_start are ffprobe's, and a
# container that reports anything but a number must fail here as a value
# error, not be pasted into the program as one.
source_kf  = float(sys.argv[1])
clip_start = float(sys.argv[2])
start_sec  = float(sys.argv[3])
clip_offset = (start_sec - source_kf) - clip_start
tokens = sys.argv[4].split(',')
out = []
for t in tokens:
    m = re.match(r'\+([0-9.]+)s:(.*)', t)
    if m:
        new_sec = float(m.group(1)) + clip_offset
        out.append(f'+{new_sec:.1f}s:{m.group(2)}')
    else:
        out.append(t)
print(','.join(out))
" "${SOURCE_KF}" "${CLIP_START}" "${START_SEC}" "${EVENTS}")
    elif [[ -n "$EVENTS" ]]; then
        # One or both probes failed; offsets could not be corrected.
        EVENTS="(approx) ${EVENTS}"
    fi
fi

if [[ -n "$EVENTS" ]]; then
    # Pretty-print corrected event offsets (one per line for readability)
    echo "Events:     $(echo "$EVENTS" | tr ',' '\n' | sed 's/^/            /' | sed '1s/^            //')"
fi
echo "Controls:"
echo "  Space        pause / resume"
echo "  . / ,        step forward / backward one frame (when paused)"
echo "  Left / Right seek back / forward 5s"
echo "  Up / Down    seek back / forward 1 minute"
echo "  Shift+PgDn/PgUp seek back / forward 10 minutes"
echo "  [ / ]        decrease / increase playback speed (0.1x steps)"
echo "  s            toggle slow speed / normal speed"
echo "  b            bookmark current frame (logs position + nearest event; prompts for a note on quit)"
echo "  h            show controls"
echo "  q            quit"
echo ""
echo "OSD shows: position in milliseconds and frame number"
[[ -n "$MPV_SPEED" ]] && echo "Playback speed: ${MPV_SPEED}x"
echo "Opening in mpv..."

# --pause starts paused for orientation before playback.
# --hr-seek=yes enables frame-accurate seeking.
# --osd-level=2 shows position and duration on screen.
# --osd-fractions shows millisecond-accurate position rather than whole seconds.
# --keep-open=yes holds the last frame rather than closing on EOF.
# Write a temporary mpv config to set osd-status-msg and the speed-toggle
# key binding without bash interfering with mpv's ${property} expansion syntax.
#
# The 's' key binding cycles between slow speed (SLOW_SPEED) and normal
# (1.0).  It uses a script-message to an input.conf cycle-values command
# which is the idiomatic mpv way to toggle between two discrete values.
SLOW_SPEED="${MPV_SPEED:-0.5}"   # slow speed used by 's' toggle
MPV_CONF=$(mktemp /tmp/mpv_conf_XXXXXX.conf)
# The on-screen readout (label + position/frame) is drawn by a small Lua
# overlay (see below) so it can turn red near a flagged defect, and so mpv's
# large built-in OSD timer can be turned off (osd-level=0) to keep the picture
# clear. Nothing OSD-related is needed in this config file.
: > "$MPV_CONF"

# Write a separate input.conf for the key binding — mpv --include only
# accepts an mpv.conf-style file, not an input.conf, so the binding goes
# via --input-conf instead.
# ------------------------------------------------------------------------------
# Bookmark support.
#
# Pressing 'b' in mpv records the CURRENT frame's position -- mapped back to an
# absolute timestamp in the ORIGINAL source file -- to a tab-separated log so a
# flagged bad frame can be revisited later. The log path is taken from
# $DROPOUT_BOOKMARK_LOG, defaulting to dropout_bookmarks.tsv in the current
# working directory (where you run the script from).
#
# Mechanism (works on mpv 0.34.1): the 'b' binding uses print-text to emit the
# raw time-pos to mpv's stdout, which is captured to a temp file. After mpv
# exits, each captured position is converted to an absolute source time and
# appended to the log. mpv only knows the clip-relative time-pos, so:
#   DV  : abs = START_SEC + t                  (dd extraction is frame-aligned)
#   MKV : abs = SOURCE_KF + (t - CLIP_START)   (inverse of the -ss/-c copy +
#         avoid_negative_ts make_zero extraction; falls back to START_SEC + t
#         if the keyframe probes were unavailable)
# ------------------------------------------------------------------------------
BOOKMARK_LOG="${DROPOUT_BOOKMARK_LOG:-$PWD/dropout_bookmarks.tsv}"
if [[ ! -f "$BOOKMARK_LOG" ]]; then
    printf 'recorded_at\tlabel\tsource_file\tposition\tposition_seconds\tevent_type\tevent_delta_s\tnote\n' \
        > "$BOOKMARK_LOG"
fi
BMARK_CAP=$(mktemp /tmp/mpv_bmark_XXXXXX.txt)

MPV_INPUT=$(mktemp /tmp/mpv_input_XXXXXX.conf)
cat > "$MPV_INPUT" << MPVINPUT
SPACE cycle pause
LEFT seek -5
RIGHT seek 5
DOWN seek -60
UP seek 60
Shift+PGDWN seek -600
Shift+PGUP seek 600
, frame-back-step
. frame-step
[ multiply speed 1/1.1
] multiply speed 1.1
{ multiply speed 0.5
} multiply speed 2.0
BS set speed 1.0
s cycle-values speed ${SLOW_SPEED} 1.0
b print-text "@@BM \${=time-pos}" ; show-text "Bookmarked \${time-pos}" 1500
h script-message vdred-toggle-help
q quit
MPVINPUT

# Reformat events string for the mpv title: "+10.2s:flash+blank" -> "flash+blank @+10.2s"
TITLE_EVENTS=""
if [[ -n "$EVENTS" ]]; then
    TITLE_EVENTS=$(python3 -c "
import re, sys
tokens = sys.argv[1].split(',')
parts = []
for t in tokens:
    m = re.match(r'\+([0-9.]+)s:(.*)', t.strip())
    if m:
        parts.append(f'{m.group(2)} @+{m.group(1)}s')
    else:
        parts.append(t)
print('  |  '.join(parts))
" "${EVENTS}")
fi

# ------------------------------------------------------------------------------
# On-screen readout via a small Lua overlay.
#
# Draws a compact top-left line "<label>  <pos> / <dur>  frame <n>" that turns
# red (bold, with a marker) whenever the playback position is within
# RED_WINDOW seconds of a detected event, so a one- or two-frame defect is easy
# to catch while stepping. Event offsets are the same (clip-relative) values
# used for the title. Parameters are passed via --script-opts (no escaping
# headaches); the script file itself is static.
# ------------------------------------------------------------------------------
RED_WINDOW=0.5
# Semicolon-separated list of event offsets (seconds) for --script-opts, which
# cannot contain commas. Empty when no events were supplied.
LUA_EVENTS=""
if [[ -n "$EVENTS" ]]; then
    LUA_EVENTS=$(python3 -c "
import re, sys
nums = []
for t in sys.argv[1].split(','):
    m = re.match(r'\+([0-9.]+)s:', t.strip())
    if m:
        nums.append(m.group(1))
print(';'.join(nums))
" "${EVENTS}")
fi

LUA_SCRIPT=$(mktemp /tmp/mpv_vdred_XXXXXX.lua)
cat > "$LUA_SCRIPT" << 'LUAEOF'
-- view_dropout readout overlay: compact line, red near a flagged defect.
local options = require 'mp.options'
local opts = { label = "", events = "", window = 0.5 }
options.read_options(opts, "vdred")

local events = {}
local help_visible = false
for tok in string.gmatch(opts.events, "[^;]+") do
    local v = tonumber(tok)
    if v then events[#events + 1] = v end
end

local function fmt(t)
    if not t then return "--:--:--.---" end
    if t < 0 then t = 0 end
    local h = math.floor(t / 3600)
    local m = math.floor((t % 3600) / 60)
    local s = t - h * 3600 - m * 60
    return string.format("%02d:%02d:%06.3f", h, m, s)
end

local function near(t)
    if not t then return false end
    for _, e in ipairs(events) do
        if math.abs(t - e) <= opts.window then return true end
    end
    return false
end

local function draw()
    if help_visible then
        mp.set_osd_ass(1280, 720, [[{\an7\pos(20,20)\fs24\bord2}
Space pause/resume\NArrows seek    Shift+Pg 10 minutes    ,/. frame step\N
[/] and {/} speed    s slow toggle    b bookmark\N
h hide help    q quit]])
        return
    end
    local t = mp.get_property_number("time-pos")
    local dur = mp.get_property_number("duration")
    local fr = mp.get_property_number("estimated-frame-number")
    local frs = fr and string.format("%d", fr) or "-"
    local red = near(t)
    local col = red and "&H0000FF&" or "&HFFFFFF&"   -- ASS colour = BBGGRR
    local sp = mp.get_property_number("speed") or 1.0
    local text = string.format("%s / %s  frame %s  %.2fx",
        fmt(t), fmt(dur), frs, sp)
    -- \an7 top-left, fixed 1280x720 coord space, bold + thicker border in red.
    local ass = string.format(
        "{\\an7\\pos(20,20)\\fs28\\bord2\\b%d\\1c%s}%s",
        red and 1 or 0, col, text)
    mp.set_osd_ass(1280, 720, ass)
end

mp.observe_property("time-pos", "number", draw)
mp.observe_property("estimated-frame-number", "number", draw)
mp.observe_property("speed", "number", draw)
mp.register_event("file-loaded", draw)
mp.register_script_message("vdred-toggle-help", function()
    help_visible = not help_visible
    draw()
end)
LUAEOF

mpv --pause --hr-seek=yes --keep-open=yes \
    --osd-level=0 \
    --no-input-default-bindings \
    --osc=no \
    --include="$MPV_CONF" \
    --input-conf="$MPV_INPUT" \
    --script="$LUA_SCRIPT" \
    --script-opts="vdred-label=${LABEL},vdred-events=${LUA_EVENTS},vdred-window=${RED_WINDOW}" \
    --window-scale=2.0 \
    ${MPV_SPEED:+--speed="$MPV_SPEED"} \
    --title="${LABEL:+[${LABEL}]  }dropout@${TIMESTAMP}${TITLE_EVENTS:+  |  ${TITLE_EVENTS}}" \
    "$CLIP" > "$BMARK_CAP"

rm -f "$MPV_CONF" "$MPV_INPUT" "$LUA_SCRIPT"

# ------------------------------------------------------------------------------
# Flush any bookmarks captured during the session to the log.
#
# For each captured "@@BM <clip-relative-seconds>" line:
#   1. Convert to an absolute source timestamp (DV: START_SEC + t;
#      MKV: SOURCE_KF + (t - CLIP_START)).
#   2. Attach the nearest detected event's type and the time delta to it,
#      using the events passed on the command line (offsets are relative to the
#      seek point, so event_abs = START_SEC + offset).
#   3. Skip duplicates -- a row with the same source_file and position already
#      in the log (collapses double 'b' presses and re-runs of the same frame).
#   4. Prompt once per new bookmark for an optional free-text note.
# ------------------------------------------------------------------------------
if [[ -s "$BMARK_CAP" ]] && grep -q '^@@BM ' "$BMARK_CAP"; then
    NOW=$(date +%Y-%m-%dT%H:%M:%S)
    recorded=0
    skipped=0
    while read -r _tag t _rest; do
        [[ "$_tag" == "@@BM" ]] || continue

        # Convert clip time -> absolute source time, format, and find the
        # nearest command-line event (type + delta). One small python call.
        read -r pos secs etype edelta < <(python3 - \
            "$t" "$INPUT_EXT" "$START_SEC" "${SOURCE_KF:-}" "${CLIP_START:-}" \
            "$EVENTS" <<'PY'
import re
import sys

t = float(sys.argv[1])
mode = sys.argv[2]
start = float(sys.argv[3])
kf = sys.argv[4]
cs = sys.argv[5]
events = sys.argv[6]

if mode == "dv":
    abs_sec = start + t
elif kf and cs:
    abs_sec = float(kf) + (t - float(cs))
else:
    abs_sec = start + t
if abs_sec < 0:
    abs_sec = 0.0

h = int(abs_sec // 3600)
m = int((abs_sec % 3600) // 60)
s = abs_sec - h * 3600 - m * 60
pos = f"{h:02d}:{m:02d}:{s:06.3f}"

# Nearest event: offsets in the events string are relative to the seek point.
etype, edelta = "-", "-"
best = None
for tok in events.split(","):
    mobj = re.match(r"\+([0-9.]+)s:(.*)", tok.strip())
    if not mobj:
        continue
    ev_abs = start + float(mobj.group(1))
    d = abs(abs_sec - ev_abs)
    if best is None or d < best:
        best, etype, edelta = d, mobj.group(2), f"{abs_sec - ev_abs:+.3f}"

print(pos, f"{abs_sec:.3f}", etype, edelta)
PY
        )

        # Dedup: same source + position already logged?
        if awk -F'\t' -v s="$INPUT" -v p="$pos" \
            '$3 == s && $4 == p { found = 1 } END { exit(found ? 0 : 1) }' \
            "$BOOKMARK_LOG"; then
            echo "Bookmark $pos already logged -- skipped."
            skipped=$((skipped + 1))
            continue
        fi

        # Optional note (Enter to skip). Read from the terminal, which is free
        # now that mpv has exited. Tolerate the absence of a usable tty.
        note=""
        if [[ -e /dev/tty ]]; then
            { printf 'Note for bookmark %s [%s]: ' "$pos" "$etype" \
                > /dev/tty; } 2>/dev/null || true
            IFS= read -r note < /dev/tty 2>/dev/null || note=""
            note=${note//$'\t'/ }   # keep the TSV intact
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$NOW" "$LABEL" "$INPUT" "$pos" "$secs" "$etype" "$edelta" "$note" \
            >> "$BOOKMARK_LOG"
        recorded=$((recorded + 1))
    done < <(grep '^@@BM ' "$BMARK_CAP")
    echo "Bookmarks:  recorded $recorded, skipped $skipped -> $BOOKMARK_LOG"
fi
rm -f "$BMARK_CAP"

# Clean up clip after mpv exits.  The clip is only needed for the viewing
# session; the source DV file is unchanged.
rm -f "$CLIP"
echo "Clip removed: $CLIP"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
