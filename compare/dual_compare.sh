#!/usr/bin/env bash
# ==============================================================================
# dual_compare.sh
# Integrated three-phase video comparison tool for Hi8 DV vs DVD source files.
#
# Phase 1 — Internal audio peak detection
#   Estimates the time offset between two captures by finding matching audio
#   transients. Shows the result for confirmation before proceeding.
#
# Phase 2 — Frame-accurate alignment (blink_compare.sh)
#   Launches an interactive HTML blink/diff comparator at the audio peak
#   position (or a user-specified time) for single-frame offset fine-tuning.
#   Polls for alignment.json saved by the comparator, then confirms before
#   proceeding to playback.
#
# Phase 3 — Synchronized side-by-side playback (mpv + Lua IPC)
#   Launches both videos in adjacent mpv windows, locked together by the
#   confirmed offset. Transport controls operate both windows simultaneously.
#   Captures drift against each other by a few frames per hour, so the offset
#   is modelled from every calibration point in alignment.json (offset_points:
#   one per blink Save Offset, one per S press in playback) and seeks follow
#   that model; S saves the live nudged offset as a new point at the current
#   position, so drift corrections accumulate across sessions.
#   Left video audio plays in the left channel, right video in the right
#   channel — with headphones, differences between the two sources are
#   immediately audible as events in one ear only.
#   To swap left/right, reverse the order of input files on the command line.
#
# Usage:
#   dual_compare.sh [OPTIONS] <left_input> <right_input>
#
#   Inputs may be raw video files (.dv, .avi, .mpg, .mkv, .mp4) or DVD ISO
#   images (.iso). ISO inputs are mounted in /tmp, extracted as MPEG-2
#   beside the source ISO (same convention as dvd_extract.sh), then
#   unmounted — nothing is left in /tmp.
#
# Options:
#   --aligned           Declare that both inputs are already time-aligned
#                       (same start point, zero offset). Uses alignment.json
#                       with offset=0 if one does not yet exist, then jumps
#                       straight to phase 3. Ideal for comparing an original
#                       capture against an upscaled or processed version.
#                       A copy whose source is found is aligned from it
#                       instead (below), and that alignment is the one kept.
#                       When the pair has no saved session (and --debug is not
#                       given), nothing is written under the compare directory:
#                       the comparison runs in a temporary folder, and on
#                       quitting it asks whether to save where playback
#                       stopped, which is then offered on the next run.
#   --no-save           With --aligned: save nothing, ask nothing, and leave
#                       any saved session for the pair unused. For tools that
#                       walk through many pairs (review_dropped_frame_clips.sh).
#   --resume DIR        Skip phases 1 & 2, read alignment.json from DIR,
#                       go straight to phase 3.
#                       Either way, a sidecar alignment -- either input's
#                       <stem>.annotations/alignment.json describing these two
#                       files -- is copied into the session first, so it is
#                       the alignment used (lib/alignment_sidecar.py). An
#                       enhanced or upscaled copy uses its source's: the
#                       sidecar of the files the inputs were made from is
#                       moved onto them, by where each input's pictures sit
#                       on its source (measured once, a few seconds a file;
#                       lib/derivative_timeline.py). Two copies of one source,
#                       or a copy and its source, are aligned by that alone.
#   --start TIME        Start playback at TIME in the left file (mm:ss or
#                       hh:mm:ss). Used with --resume or --aligned.
#   --left-label LABEL  Display label for left input (default: filename stem)
#   --right-label LABEL Display label for right input (default: filename stem)
#   --blink PATH        Path to blink_compare.sh (default: compare/ subdirectory)
#   --blink-frames N    Number of frames extracted for the phase-2 blink
#                       comparator (default: 60). Increase when the default
#                       window does not contain a clean alignment point.
#   --video-aspect W:H  Override the display aspect ratio on both mpv windows
#                       (passed as --video-aspect-override). Useful when
#                       comparing chunk files that lack SAR/DAR container
#                       metadata. Example: --video-aspect 4:3  (NTSC Hi8/DV)
#   --diff              Real-time pixel diff mode. Single full-screen mpv window
#                       showing blend difference between both inputs via
#                       --lavfi-complex. Grey=identical (grainextract default).
#                       Nudge (z/x/Z/X) re-launches with adjusted frame offset.
#   --blend-mode MODE   Blend mode for --diff: grainextract (default) or difference.
#
# Phase 3 controls (mpv):
#   Space       Pause / resume both
#   Left/Right  Seek back / forward 5 seconds in both. Temporarily pauses
#               both while seeking, then restores prior playback.
#   Down/Up     Seek back / forward 1 minute in both (same pause discipline)
#   PgDn/PgUp           Seek back / forward 5 minutes in both
#   Shift+PgDn/Shift+PgUp  Seek back / forward 10 minutes in both
#   , / .       Step one frame back / forward in both
#   z / x       Nudge right video back / forward 1 frame (fine alignment)
#   Z / X       Nudge right video back / forward 2 seconds (coarse, crosses GOP)
#   S           Save the live offset into alignment.json at this position
#   =           Re-sync the right video to the drift model's offset here
#   t           Toggle half speed (0.5x) / normal on both
#   a           Mute / unmute this window only
#   m / M       Mute both / Unmute both
#   q           Quit both windows
#
# Dependencies: mpv, ffmpeg, ffprobe, python3, xdg-open, socat, sudo (ISO mount);
#               NumPy (python3-numpy) to align an enhanced copy by its source
#
# Session directory: named from input filename stems joined with _vs_
#   e.g. compare_capture_vs_dvd_transfer/
#   An --aligned comparison makes it only when the user saves where playback
#   stopped; until then it plays from a temporary folder.
#   When only the directory for the same two files in the opposite order
#   exists, the script offers to exchange left and right so it is reused.
#   When the right file has no frame index (MPEG-PS/TS, raw streams) and the
#   left has one, it offers to exchange them so nudging lands on the indexed
#   file; a session saved for the old order is mirrored into the new one.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"  # logged at mpv startup for diagnosis

# readlink -f resolves through symlinks first, so this still finds the real
# script directory (and therefore its compare/ subdirectory below)
# when invoked via a symlink, e.g. from ~/bin -- not just when run directly
# from the directory the script actually lives in.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# ------------------------------------------------------------------------------
# Defaults
# ------------------------------------------------------------------------------
ALIGNED=""         # set to 1 with --aligned to skip phases 1 & 2 with offset=0
RESUME_DIR=""
START_TIME="0"
LEFT_LABEL_OVERRIDE=""
RIGHT_LABEL_OVERRIDE=""
BLINK_SCRIPT="${SCRIPT_DIR}/blink_compare.sh"
# Comparison sessions have their own root, separate from the processing runs
# in non-ai/. It may be a symlink to another disk. A comparison is not an
# enclosing processing run, so it carries no run.* manifest (see
# docs/output-layout.md, "Viewing and comparison sessions").
PRESERVATION_ROOT="${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}"
COMPARE_DIR="${PRESERVATION_ROOT}/comparisons"
COMPARE_EXPLICIT=false
PEAK_WINDOW=60
BLINK_FRAMES=60     # frames extracted for phase-2 blink comparator; raise with --blink-frames if
                    # the default window is too narrow to find a clean alignment point
SOFTWARE_RENDER=""  # set to 1 with --software-render to use x11 vo (safe with CUDA pipelines)
REALIGN_THRESHOLD=15  # minutes from last calibration before offering blink realign on resume
DISPLAY_SCREEN=""   # xrandr output name to place mpv windows on (e.g. HDMI-1, DP-1);
                    # default is the primary display.  Use --screen to override.
NO_DEINTERLACE=""   # set to 1 with --no-deinterlace to suppress automatic bwdif filter
VIDEO_ASPECT=""     # set with --video-aspect W:H to override display aspect ratio on both
DIFF_MODE=""        # set to 1 with --diff for single-window real-time blend diff mode
BLEND_MODE="grainextract"  # blend filter mode: grainextract (grey=identical) or difference
DEBUG_MODE=""       # set by --debug; writes detailed playback/relaunch state
NO_SAVE=""          # set by --no-save; an --aligned comparison that saves nothing and asks nothing

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
usage() {
    cat << 'EOF'
Usage:
  dual_compare.sh [OPTIONS] LEFT RIGHT

Description:
  Align and compare two videos using synchronized playback or a pixel-difference
  view. LEFT and RIGHT retain those display roles throughout the session.

Arguments:
  LEFT                  Video displayed on the left.
  RIGHT                 Video displayed on the right and adjusted by nudges.

Options:
  --aligned           Skip phases 1 & 2; treat inputs as time-aligned (offset=0).
                      Uses a zero-offset alignment if absent, then plays.
                      Ideal for original vs upscaled/processed comparisons.
                      A copy whose source is found is aligned from it instead.
                      With no saved session for the pair (and no --debug),
                      nothing is written under the compare directory; on
                      quitting it asks whether to save where playback stopped.
                      Interruptions or failed saves retain the temporary session
                      for recovery; its path is printed in the terminal.
  --no-save           With --aligned: save nothing and ask nothing. A saved
                      session for the pair is not used either. For tools that
                      walk through many pairs.
  --resume DIR        Skip phases 1 & 2, read existing alignment.json from DIR
                      Either way, when either input's <stem>.annotations/
                      alignment.json describes these two files, the session's
                      alignment.json is a copy of it, taken again whenever it
                      changes (the old copy kept as alignment.json.prev); saves
                      go to the copy, never to the annotations folder.
                      DIR may not be an annotations folder itself.
                      An input made from another file (an enhanced copy in its
                      run's videos/, or in a subfolder of its source's folder)
                      uses the sidecar of the files they were made from, moved
                      onto their timelines; two copies of one source, or a copy
                      and its source, are aligned by where each sits on it.
                      Each copy is matched against its source once (seconds).
  --start TIME        Start playback at TIME (mm:ss or hh:mm:ss), use with
                      --resume or --aligned
  --compare-dir DIR   Base directory for session output. Default:
                      $VIDEO_PRESERVATION_ROOT/comparisons, or
                      ~/VideoPreservation/comparisons when unset.
                      An explicit DIR must exist and be writable, except
                      with --no-save, which does not use session storage.
  --left-label LABEL  Display label for left input
  --right-label LABEL Display label for right input
  --software-render       Use x11 software rendering (no GPU). Safe to run alongside
                          CUDA pipelines. Default is GPU rendering (--vo=gpu).
  --no-deinterlace        Suppress automatic bwdif deinterlacing. By default each
                          input is probed and field-rate bwdif (mode=1) is applied
                          with detected field parity when interlacing is found.
                          This matches a progressive ~60fps derivative to its DV
                          source. Use this flag to inspect the raw interlaced signal.
  --diff                  Real-time pixel diff mode. Launches a single full-screen
                          mpv window toggled with Tab between synchronized LEFT|RIGHT
                          panes and the blend difference. Grey = identical pixels in
                          grainextract; black = identical in difference mode.
                          Playback and seek controls work normally.
                          Nudge (z/x/Z/X) re-launches mpv with an adjusted frame
                          offset applied to the right input stream. Combines with
                          --aligned and --resume for session management.
                          grainextract is the default blend mode (grey=identical);
                          use --blend-mode difference for black=identical display.
  --blend-mode MODE       Blend filter mode for --diff. Default: grainextract.
                          Options: grainextract (grey=identical, deviations ±bright)
                                   difference   (black=identical, deviations bright)
  --debug                 Write detailed seek, frame, pause, and diff-relaunch
                          diagnostics to the comparison session directory.
                          Errors, such as an offset that could not be saved,
                          are written to its mpv_dual.log either way.
  --video-aspect W:H      Override the source display aspect ratio in applicable
                          mpv views. Useful when comparing chunk
                          files that lack SAR/DAR container metadata (e.g. raw
                          pipeline chunks before video_processing/fix_sar.py has been applied).
                          Example: --video-aspect 4:3  (NTSC Hi8/DV, SAR 8:9)
  --screen NAME           xrandr output name to place mpv windows on (e.g. HDMI-1,
                          DP-1, DP-2). Default: primary display. Run 'xrandr' to
                          list connected outputs and their names.
  --realign-threshold N   Minutes from the nearest saved calibration point before
                          offering to realign on resume. Default: 15. Set 0 to
                          always prompt.
  --blink-frames N        Number of frames extracted for phase-2 blink comparator.
                          Default: 60. Increase when the default window is too
                          narrow to find a clean alignment point.
  -h, --help              Show this help and exit.
  -V, --version           Show the script version and exit.

Phase 3 controls:
  Space   Pause/resume both    Left/Right   Seek ±5s in both
  Down/Up Seek ±1min in both   PgDn/PgUp Seek ±5min
                               Shift+PgDn/PgUp Seek ±10min
  , / .   Step one frame       z / x        Nudge right ±1 frame (fine)
          Dual seeks pause both while settling, then restore prior playback.
  Z / X   Nudge right ±2s      a       Mute/unmute this window
  m / M   Mute both / Unmute   t       Half speed / normal on both
  S       Save live offset to alignment.json at this position (paused)
  =       Re-sync right view to the drift model here, discarding nudges
  q       Quit both

Alignment: every blink Save Offset and every S press adds a calibration point
       to alignment.json; playback and seeks follow the drift model over them.

Audio: left video → left ear (mono mix), right video → right ear (mono mix).
       To swap left/right, reverse the order of input files.
       With headphones, differences between sources are audible in one ear.

Examples:
  dual_compare.sh original.dv processed.mp4
  dual_compare.sh --aligned --diff original.dv processed.mp4
  dual_compare.sh --resume SESSION_DIR --start 01:30:00 left.mpg right.dv

Dependencies:
  mpv, ffmpeg, ffprobe, python3, and xdg-open. Synchronized dual-window mode
  also requires socat. Aligning an enhanced copy by its source uses NumPy
  (python3-numpy); without it the copy is aligned in the session instead.
EOF
}

# Reads an offset in seconds from the terminal, re-asking until it is one.
#
# The answer used to be pasted straight into a `python3 -c` program as
# `float('$manual_off')`, so a typo aborted the run with a Python traceback and
# a crafted answer ran as code. Validating with the shared option-validator
# would be wrong here: that exits 2 and points at --help, which is no way to
# treat a typo at a prompt half an hour into a session. This re-asks instead,
# and gives up only when the answer stream is exhausted.
#
# The grammar is the finite decimal one used everywhere in these tools: no
# exponent, no leading whitespace, no nan or inf, and a leading sign allowed
# because an offset is legitimately negative.
read_offset() {  # read_offset <prompt>; echoes the value, non-zero if abandoned
    local prompt="$1" answer
    while true; do
        printf '%s' "$prompt" >&2
        read -r answer </dev/tty || return 1
        if [[ "$answer" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]; then
            printf '%s\n' "$answer"
            return 0
        fi
        printf '  [ERROR] Not a number of seconds: %s\n' "$answer" >&2
        printf '  Enter a value such as 1.5, -0.75 or 0.\n' >&2
    done
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

INPUT_ARGS=()
while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --aligned)      ALIGNED=1;                shift   ;;
        --resume)       (( $# >= 2 )) || usage_error "--resume requires a directory"; RESUME_DIR="$2"; shift 2 ;;
        --start)        (( $# >= 2 )) || usage_error "--start requires a time"; START_TIME="$2"; shift 2 ;;
        --compare-dir)  (( $# >= 2 )) || usage_error "--compare-dir requires a directory"; COMPARE_DIR="$2"; COMPARE_EXPLICIT=true; shift 2 ;;
        --left-label)   (( $# >= 2 )) || usage_error "--left-label requires a label"; LEFT_LABEL_OVERRIDE="$2"; shift 2 ;;
        --right-label)  (( $# >= 2 )) || usage_error "--right-label requires a label"; RIGHT_LABEL_OVERRIDE="$2"; shift 2 ;;
        --blink)            (( $# >= 2 )) || usage_error "--blink requires a path"; BLINK_SCRIPT="$2"; shift 2 ;;
        --software-render)      SOFTWARE_RENDER=1;                shift   ;;
        --no-deinterlace)       NO_DEINTERLACE=1;                 shift   ;;
        --video-aspect)         (( $# >= 2 )) || usage_error "--video-aspect requires W:H"; VIDEO_ASPECT="$2"; shift 2 ;;
        --diff)                 DIFF_MODE=1;                      shift   ;;
        --blend-mode)           (( $# >= 2 )) || usage_error "--blend-mode requires a mode"; BLEND_MODE="$2"; shift 2 ;;
        --debug)                DEBUG_MODE=1;                     shift   ;;
        --no-save)              NO_SAVE=1;                        shift   ;;
        --screen)               (( $# >= 2 )) || usage_error "--screen requires a display name"; DISPLAY_SCREEN="$2"; shift 2 ;;
        --realign-threshold)    (( $# >= 2 )) || usage_error "--realign-threshold requires a number"; REALIGN_THRESHOLD="$2"; shift 2 ;;
        --blink-frames)         (( $# >= 2 )) || usage_error "--blink-frames requires a number"; BLINK_FRAMES="$2"; shift 2 ;;
        --help|-h)      usage; exit 0 ;;
        --version|-V)   printf 'dual_compare.sh %s\n' "$VERSION"; exit 0 ;;
        --) shift; INPUT_ARGS+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *)  INPUT_ARGS+=("$1"); shift ;;
    esac
done

(( ${#INPUT_ARGS[@]} == 2 )) || usage_error "exactly two input files are required"
if [[ -n "$NO_SAVE" ]]; then
    [[ -n "$ALIGNED" ]] || usage_error "--no-save is for --aligned comparisons"
    [[ -z "$RESUME_DIR" ]] || usage_error "--no-save cannot be used with --resume, which names a session to save into"
    [[ -z "$DEBUG_MODE" ]] || usage_error "--no-save cannot be used with --debug, which writes its logs to a session"
fi

LEFT_RAW="${INPUT_ARGS[0]}"
RIGHT_RAW="${INPUT_ARGS[1]}"

# ------------------------------------------------------------------------------
# Dependency checks
# ------------------------------------------------------------------------------
check_dep() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "[ERROR] Required tool not found: $1"
        echo "        Install with: sudo apt install $2"
        exit 1
    fi
}

check_dep mpv       mpv
check_dep ffmpeg    ffmpeg
check_dep ffprobe   ffmpeg
check_dep python3   python3
check_dep xdg-open  xdg-utils
if [[ -z "$DIFF_MODE" ]]; then
    check_dep socat socat
fi

if [[ -z "$RESUME_DIR" ]]; then
    # Only needed for phases 1 & 2
    if [[ ! -x "$BLINK_SCRIPT" ]]; then
        echo "[ERROR] blink_compare.sh not found or not executable: $BLINK_SCRIPT"
        echo "        Use --blink PATH to specify its location."
        exit 1
    fi
fi

# ------------------------------------------------------------------------------
# Helper: check_alignment_json
# Checks SESSION_DIR and ~/Downloads/ for alignment.json, moves if found in
# Downloads. Used both in phase 2 polling and after realign on resume.
# ------------------------------------------------------------------------------
check_alignment_json() {
    # A freshly downloaded alignment.json wins over an existing session file
    # when it is NEWER (same rule as the resume-path realign check further
    # below).  Without this, re-running alignment in a session directory
    # that still holds an alignment.json silently ignores the browser save:
    # the poll short-circuits on the stale session file, the old offset is
    # "confirmed", and cleanup() then deletes the fresh download on exit.
    local dl="${HOME}/Downloads/alignment.json"
    if [[ -f "$dl" && ( ! -f "$ALIGNMENT_JSON" || "$dl" -nt "$ALIGNMENT_JSON" ) ]]; then
        mv "$dl" "$ALIGNMENT_JSON"
        echo "  Moved alignment.json from ~/Downloads/ to session directory."
    fi
    [[ -f "$ALIGNMENT_JSON" ]]
}

# ------------------------------------------------------------------------------
# Helper: retire_stale_alignment
# Renames the session alignment.json to alignment.json.prev before a
# re-run of phases 1 & 2, so the Phase 2 poll genuinely waits for the new
# browser save (and a forgotten Save Offset click is caught by the poll's
# timeout menu instead of silently reusing the old offset).  The old file
# is kept as .prev rather than deleted, for manual recovery.
# ------------------------------------------------------------------------------
retire_stale_alignment() {
    if [[ -f "$ALIGNMENT_JSON" ]]; then
        mv "$ALIGNMENT_JSON" "${ALIGNMENT_JSON}.prev"
        echo "  Previous alignment kept as $(basename "$ALIGNMENT_JSON").prev"
    fi
}

# ------------------------------------------------------------------------------
# Helper: discard_blink_dir
# Removes the align_<time>/ directory blink_compare.sh generated for this
# run.  It holds only the extracted frame JPEGs and the viewer page that
# loads them on demand, so it must survive until the browser's offset has
# been adopted into alignment.json -- and is worthless after that.  Also
# called from cleanup(), so an aborted run does not leave it behind.
# ------------------------------------------------------------------------------
BLINK_WORK_DIR=""   # align_<time>/ generated by this run; empty when none
discard_blink_dir() {
    if [[ -n "$BLINK_WORK_DIR" && -d "$BLINK_WORK_DIR" && ! -L "$BLINK_WORK_DIR" ]]; then
        rm -rf -- "$BLINK_WORK_DIR"
        echo "  Removed blink working files: $(basename "$BLINK_WORK_DIR")/"
    fi
    BLINK_WORK_DIR=""
}

# ------------------------------------------------------------------------------
# Helper: confirm_continue
# Prompts after important steps. Reads from /dev/tty.
# ------------------------------------------------------------------------------
confirm_continue() {
    local prompt="$1"
    local answer
    printf "\n  %s [y/N] " "$prompt"
    read -r answer </dev/tty
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        echo "  Aborting."
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# Helper: ask_y_or_n PROMPT
# Returns 0 for y and 1 for n. Only y or n is an answer; anything else,
# including a bare Enter, asks again. Ctrl-C aborts. Input that closes before
# an answer stops the script with an error, never counted as either answer.
# ------------------------------------------------------------------------------
ask_y_or_n() {
    local answer
    stty sane </dev/tty 2>/dev/null || true   # mpv may leave the terminal raw
    # Discard keys typed during playback before displaying the save question.
    python3 -c 'import os, termios
try:
    fd = os.open("/dev/tty", os.O_RDWR)
    try: termios.tcflush(fd, termios.TCIFLUSH)
    finally: os.close(fd)
except OSError:
    pass' 2>/dev/null || true
    while true; do
        printf '%s (y/n): ' "$1"
        if ! read -r answer </dev/tty; then
            echo ""
            echo "[ERROR] Input closed before y or n was answered." >&2
            exit 1
        fi
        case "$answer" in
            y|Y) return 0 ;;
            n|N) return 1 ;;
        esac
        echo "  Please answer y or n."
    done
}

# ------------------------------------------------------------------------------
# Temporary sessions
# An --aligned comparison of a pair with no saved session plays from a
# temporary folder (SESSION_TEMP=1), so nothing is written under COMPARE_DIR
# unless the user asks for it when the comparison ends. SAVED_SESSION_DIR is
# the folder the pair's session would have, made only by
# offer_to_save_session, which keeps the files a later run reads.
# ------------------------------------------------------------------------------
SESSION_TEMP=""
SAVED_SESSION_DIR=""
SAVED_SESSION_FILES=(alignment.json alignment_source.json resume.json)
ALIGNMENT_AT_START=""
SESSION_DISCARD=""  # set only after an explicit decision or a successful save
SAVE_STAGE=""       # unpublished copy, removed on error or interruption

# Use one definition of useful work for the save prompt and error recovery.
# Positions are on the reference timeline; tolerate timestamp/frame rounding.
position_changed() {
    [[ -n "${RESUME_JSON:-}" && -f "$RESUME_JSON" ]] || return 1
    python3 - "$RESUME_JSON" "${START_SECS:-0}" "${RIGHT_FPS_DECIMAL:-30}" <<'PYPOS'
import json, math, sys
try:
    pos = float(json.load(open(sys.argv[1]))["position_secs"])
    start, fps = map(float, sys.argv[2:])
    changed = math.isfinite(pos) and abs(pos - start) > 0.001 + 0.5 / fps
except (OSError, ValueError, KeyError, TypeError, ZeroDivisionError):
    changed = False
sys.exit(0 if changed else 1)
PYPOS
}

offsets_changed() {
    [[ -n "$ALIGNMENT_AT_START" && -f "${ALIGNMENT_JSON:-}" ]] \
        && [[ "$(alignment_digest)" != "$ALIGNMENT_AT_START" ]]
}

# Reconstruct playback with the current roles and settings. Paths and labels
# are shell-quoted when printed, including labels containing shell syntax.
build_replay_command() {
    REPLAY_COMMAND=("$SCRIPT_DIR/dual_compare.sh" --aligned)
    # An explicit directory must exist; the default may still be absent
    # after declining a save. Preserve the caller's choice between them.
    if $COMPARE_EXPLICIT; then REPLAY_COMMAND+=(--compare-dir "$COMPARE_DIR"); fi
    local has_labels=""
    if [[ "$LEFT_LABEL" != "$(stem "$LEFT_FILE")" ]]; then
        REPLAY_COMMAND+=(--left-label "$LEFT_LABEL")
        has_labels=1
    fi
    if [[ "$RIGHT_LABEL" != "$(stem "$RIGHT_FILE")" ]]; then
        REPLAY_COMMAND+=(--right-label "$RIGHT_LABEL")
        has_labels=1
    fi
    # Even an explicit default label suppresses automatic input swapping.
    if [[ -z "$has_labels" && ( -n "$LEFT_LABEL_OVERRIDE" || -n "$RIGHT_LABEL_OVERRIDE" ) ]]; then
        REPLAY_COMMAND+=(--left-label "$LEFT_LABEL")
    fi
    # Blink and realignment settings do not apply to this --aligned replay.
    if [[ -n "$DIFF_MODE" ]]; then
        REPLAY_COMMAND+=(--diff)
        [[ "$BLEND_MODE" == grainextract ]] || REPLAY_COMMAND+=(--blend-mode "$BLEND_MODE")
    fi
    [[ -z "$SOFTWARE_RENDER" ]] || REPLAY_COMMAND+=(--software-render)
    [[ -z "$NO_DEINTERLACE" ]] || REPLAY_COMMAND+=(--no-deinterlace)
    [[ -z "$VIDEO_ASPECT" ]] || REPLAY_COMMAND+=(--video-aspect "$VIDEO_ASPECT")
    [[ -z "$DISPLAY_SCREEN" ]] || REPLAY_COMMAND+=(--screen "$DISPLAY_SCREEN")
    if [[ -n "${1:-}" ]]; then REPLAY_COMMAND+=(--start "$1"); fi
    REPLAY_COMMAND+=(-- "$LEFT_FILE" "$RIGHT_FILE")
}

print_replay_command() {
    build_replay_command "${1:-}"
    printf '%q ' "${REPLAY_COMMAND[@]}"
    printf '\n'
}

remove_temporary_session() {
    if [[ -n "$SESSION_TEMP" && -n "${SESSION_DIR:-}" && -d "$SESSION_DIR" && ! -L "$SESSION_DIR" ]]; then
        if [[ -n "$NO_SAVE" || -n "$SESSION_DISCARD" ]] || { ! position_changed && ! offsets_changed; }; then
            rm -rf -- "$SESSION_DIR"
        else
            echo "" >&2
            echo "  Session retained for recovery: $SESSION_DIR" >&2
            echo "  Keep it in the pair's folder before temporary-file cleanup:" >&2
            printf '  test ! -e %q && test ! -L %q && mkdir -p -- %q && cp -r -T -- %q %q\n' \
                "$SAVED_SESSION_DIR" "$SAVED_SESSION_DIR" "$COMPARE_DIR" \
                "$SESSION_DIR" "$SAVED_SESSION_DIR" >&2
            echo "  After the copy succeeds, resume with:" >&2
            printf '  ' >&2
            print_replay_command >&2
            echo "  If the destination already exists, inspect it before copying; it is not overwritten." >&2
        fi
    fi
}

alignment_digest() {
    if [[ -f "$ALIGNMENT_JSON" ]]; then sha256sum <"$ALIGNMENT_JSON"; fi
}

# Says where playback stopped and asks whether to keep it. Yes makes the
# pair's session folder holding the alignment that was played (offsets saved
# with S included) and the stopped position, so the next run of the pair
# offers to resume there. No explicitly discards it. Interruptions, closed
# input, and failed saves retain the temporary folder for recovery.
offer_to_save_session() {
    [[ -n "$SESSION_TEMP" && -z "$NO_SAVE" ]] || return 0
    local stopped_tc="" offsets_saved="" file
    if [[ -f "$RESUME_JSON" ]]; then
        stopped_tc=$(python3 -c '
import json, sys
print(json.load(open(sys.argv[1])).get("position_tc", ""))
' "$RESUME_JSON" 2>/dev/null || true)
    fi
    offsets_changed && offsets_saved=1
    echo ""
    if ! position_changed && [[ -z "$offsets_saved" ]]; then
        echo "  Nothing to save: playback did not leave the start and no offset was saved."
        SESSION_DISCARD=1
        return 0
    fi
    if [[ -n "$stopped_tc" ]]; then
        echo "  Stopped at ${stopped_tc}."
    fi
    if [[ -n "$offsets_saved" ]]; then
        echo "  Offsets were saved with S during this comparison; saving keeps them too."
    fi
    if ! ask_y_or_n "  Save this so the next run of these two files can start there?"; then
        SESSION_DISCARD=1
        echo "  Nothing saved."
        if [[ -n "$stopped_tc" ]]; then
            printf '  To start there anyway: '
            print_replay_command "$stopped_tc"
        fi
        return 0
    fi
    if ! $COMPARE_EXPLICIT; then mkdir -p -- "$COMPARE_DIR" || true; fi
    if [[ ! -d "$COMPARE_DIR" ]]; then
        echo "[ERROR] Compare directory not found: $COMPARE_DIR -- nothing saved." >&2
        return 1
    fi
    # Build the complete session beside its destination. A failed copy or
    # signal cannot leave an empty/partial pair folder that looks saved.
    SAVE_STAGE=$(mktemp -d "$COMPARE_DIR/.dual_compare_save_XXXXXX") || return 1
    for file in "${SAVED_SESSION_FILES[@]}"; do
        if [[ -f "$SESSION_DIR/$file" ]]; then
            if ! cp -p -- "$SESSION_DIR/$file" "$SAVE_STAGE/"; then
                rm -rf -- "$SAVE_STAGE"
                SAVE_STAGE=""
                echo "[ERROR] Save incomplete; original session retained at $SESSION_DIR" >&2
                return 1
            fi
        fi
    done
    if ! mv -T -n -- "$SAVE_STAGE" "$SAVED_SESSION_DIR" || [[ -d "$SAVE_STAGE" ]]; then
        rm -rf -- "$SAVE_STAGE"
        SAVE_STAGE=""
        echo "[ERROR] Could not publish $SAVED_SESSION_DIR; existing destination left unchanged." >&2
        return 1
    fi
    SAVE_STAGE=""
    SESSION_DISCARD=1
    echo "  Saved: $SAVED_SESSION_DIR"
}

# ------------------------------------------------------------------------------
# Helper: parse time string to seconds (mm:ss, hh:mm:ss, or raw seconds)
# ------------------------------------------------------------------------------
# Reports a time value this script cannot read. Kept separate because
# parse_time rejects a malformed component before python3 sees it and also
# checks for an empty result afterwards, and both paths owe the same advice.
time_format_error() {
    echo "[ERROR] Could not parse time value: '$1'" >&2
    echo "        Expected a number of seconds, MM:SS, or HH:MM:SS" >&2
    echo "        (e.g. 45.2, 1:06:11, or 01:06:11.000) -- not a" >&2
    echo "        placeholder like 'TIME' copied verbatim from a" >&2
    echo "        printed example." >&2
}

parse_time() {
    local T="$1"
    local PARTS
    local RESULT
    IFS=':' read -ra PARTS <<< "$T"
    # Components are checked here and then passed as arguments, never
    # interpolated into the source: a component containing a quote would
    # otherwise close the string literal and the rest of it would run as code.
    # The check belongs in this function rather than at each call site because
    # most callers are interactive answers, not command-line options, and an
    # answer typed at a prompt reaches exactly the same interpreter.
    local INDEX PART PATTERN
    for INDEX in "${!PARTS[@]}"; do
        PART="${PARTS[$INDEX]}"
        # The patterns accept the finite decimal time forms this tool
        # supports, including the historically accepted .5, 45., leading-zero
        # and signed spellings. They are NARROWER than int() and float():
        # those also read +5, 1e3, leading whitespace, 1_0, and -- the reason
        # this is a narrowing worth making -- nan and inf, which parsed
        # cleanly before and carried the words "nan" and "inf" straight into
        # the seek arithmetic downstream. Anything the patterns admit is
        # something int()/float() will convert, so a value that gets past this
        # point cannot raise instead of returning; the converse does not hold,
        # and is deliberate.
        # A leading sign is allowed deliberately: a negative time is refused
        # further down, by a guard that can say which of -t and the offset
        # produced it. Rejecting it here would replace that with a generic
        # format complaint, which is a worse message for the same input.
        if (( INDEX + 1 == ${#PARTS[@]} )); then
            PATTERN='^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$'
        else
            PATTERN='^-?[0-9]+$'
        fi
        [[ "$PART" =~ $PATTERN ]] || { time_format_error "$T"; exit 1; }
    done
    case ${#PARTS[@]} in
        1) RESULT=$(python3 -c 'import sys; print(float(sys.argv[1]))' \
               "${PARTS[0]}") ;;
        2) RESULT=$(python3 -c 'import sys; print(int(sys.argv[1]) * 60 + float(sys.argv[2]))' \
               "${PARTS[0]}" "${PARTS[1]}") ;;
        3) RESULT=$(python3 -c 'import sys; print(int(sys.argv[1]) * 3600 + int(sys.argv[2]) * 60 + float(sys.argv[3]))' \
               "${PARTS[0]}" "${PARTS[1]}" "${PARTS[2]}") ;;
        *)
            time_format_error "$T"
            exit 1
            ;;
    esac
    # Validate: a bad value (e.g. the literal word "TIME" -- the placeholder
    # text this script itself prints in --resume hints, which is easy to
    # copy-paste verbatim instead of substituting the real timecode) used to
    # reach python3, whose failure the 2>/dev/null discarded; RESULT was then
    # empty and an empty START_SECS propagated silently into downstream
    # position math, sending playback to a wrong position with no visible
    # error (confirmed directly in dv_annotate.sh, which shares this function).
    # The component check above now rejects such a value before python3 runs,
    # and this stays as the backstop for anything that check does not model.
    if [[ -z "$RESULT" ]]; then
        time_format_error "$T"
        exit 1
    fi
    echo "$RESULT"
}

# ------------------------------------------------------------------------------
# Helper: format seconds to HH:MM:SS.mmm
# ------------------------------------------------------------------------------
format_tc() {
    # sys.argv, not interpolation: this helper is called with prompt-derived
    # and file-derived seconds, which must never become program text.
    python3 -c "
import sys
s = float(sys.argv[1])
h = int(s/3600); m = int((s%3600)/60); sec = s%60
print(f'{h:02d}:{m:02d}:{sec:06.3f}')
" "$1"
}

# ------------------------------------------------------------------------------
# Helper: get filename stem (no path, no extension)
# ------------------------------------------------------------------------------
stem() {
    basename -- "$1" | sed 's/\.[^.]*$//'
}

# ------------------------------------------------------------------------------
# Helper: audio peak detection
# Finds the loudest transient within PEAK_WINDOW seconds of START in FILE.
# Prints absolute timestamp in seconds, or NOT_FOUND.
# ------------------------------------------------------------------------------
find_peak() {
    local FILE="$1"
    local START="${2:-0}"
    # Checked here, before the temporary file and before ffmpeg: START is what
    # -ss receives, so validating it after the decode would not prevent handing
    # ffmpeg a nonsense seek, and the NOT_FOUND return above would skip the
    # check entirely whenever no peak was found. It is an optional second
    # argument every current caller omits, so it is the literal 0 today; the
    # interface exists, and a future internal caller is what this guards.
    if [[ ! "$START" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
        echo "NOT_FOUND"
        return 0
    fi

    local TMPFILE
    TMPFILE=$(mktemp "${TMPDIR:-/tmp}/dual_peak_XXXXXX.txt")

    ffmpeg -ss "$START" -t "$PEAK_WINDOW" -i "$FILE" \
        -map 0:a:0 \
        -af "aresample=44100,astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.Overall.Peak_level:file=${TMPFILE}" \
        -vn -f null - 2>/dev/null || true

    local PEAK_TIME
    PEAK_TIME=$(awk '
        /pts_time:/ { split($0,a,"pts_time:"); pts=a[2] }
        /lavfi.astats.Overall.Peak_level=/ {
            split($0,a,"="); val=a[2]
            if (val=="-inf") next
            val=val+0
            if (!found || val>max_val) { max_val=val; max_pts=pts; found=1 }
        }
        END { if (found) print max_pts; else print "NOT_FOUND" }
    ' "$TMPFILE")

    rm -f "$TMPFILE"

    if [[ -z "$PEAK_TIME" || "$PEAK_TIME" == "NOT_FOUND" ]]; then
        echo "NOT_FOUND"
        return 0
    fi

    # PEAK_TIME is scraped from ffmpeg's ametadata output. Anything that is not
    # a number means the scrape found something unexpected, which is the same
    # answer as finding no peak -- and is a far better one than the traceback
    # the interpolated form produced for a value like "N/A".
    if [[ ! "$PEAK_TIME" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
        echo "NOT_FOUND"
        return 0
    fi

    # Both values are passed as arguments, never as source text: PEAK_TIME comes
    # from parsing another tool's output and START crosses a function boundary,
    # so neither belongs inside the program.
    python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 3))' \
        "$START" "$PEAK_TIME"
}

# Convert the diff viewer's signed displacement from this run's start into
# the reference timeline used by resume.json, including backward seeks to zero.
finalize_diff_resume() {
    if [[ -n "${DIFF_RESUME_FILE:-}" && -f "$DIFF_RESUME_FILE" ]]; then
        python3 - "$DIFF_RESUME_FILE" "$START_SECS" "$RESUME_JSON" <<'PY'
import json, sys
relay, start, out = sys.argv[1], float(sys.argv[2]), sys.argv[3]
try:
    with open(relay, encoding="utf-8") as fh:
        pos = max(0, start + float(json.load(fh).get("position_secs", 0)))
except (OSError, ValueError, TypeError, AttributeError):
    sys.exit(0)
if pos >= 0:
    h, m, s = int(pos // 3600), int(pos % 3600 // 60), pos % 60
    with open(out, "w", encoding="utf-8") as fh:
        fh.write('{"position_secs":%.3f,"position_tc":"%02d:%02d:%06.3f"}\n' % (pos, h, m, s))
PY
        rm -f -- "$DIFF_RESUME_FILE"
    fi
}

cleanup() {
    trap '' INT TERM HUP
    local pid
    for pid in "${LEFT_PID:-}" "${RIGHT_PID:-}" "${DIFF_PID:-}" "${VLC_LEFT_PID:-}" "${VLC_RIGHT_PID:-}"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    finalize_diff_resume || true
    if [[ -n "$SAVE_STAGE" ]]; then rm -rf -- "$SAVE_STAGE"; fi
    remove_temporary_session
    # Remove any alignment.json left in ~/Downloads by the browser.  If the
    # script exits before check_alignment_json() moves it to the session dir,
    # this prevents it from silently interfering with a later run.
    rm -f "${HOME}/Downloads/alignment.json"
    discard_blink_dir
    # Phase-3 temporaries (may be unset if we exit before Phase 3).
    [[ -n "${DIFF_ACTION_FILE:-}" ]] && rm -f "$DIFF_ACTION_FILE"
    [[ -n "${LUA_SCRIPT:-}"       ]] && rm -f "$LUA_SCRIPT"
    [[ -n "${OFFSET_HELPER:-}"    ]] && rm -f "$OFFSET_HELPER"
    [[ -n "${LEFT_LABEL_FILE:-}"  ]] && rm -f "$LEFT_LABEL_FILE"
    [[ -n "${RIGHT_LABEL_FILE:-}" ]] && rm -f "$RIGHT_LABEL_FILE"
    [[ -n "${LEFT_SOCKET:-}"      ]] && rm -f "$LEFT_SOCKET"  2>/dev/null || true
    [[ -n "${RIGHT_SOCKET:-}"     ]] && rm -f "$RIGHT_SOCKET" 2>/dev/null || true
    stty sane 2>/dev/null || true  # restore terminal if mpv left it in raw mode
}
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ==============================================================================
# MAIN
# ==============================================================================

echo ""
echo "============================================="
echo "  dual_compare.sh"
echo "============================================="

# ------------------------------------------------------------------------------
# Resolve inputs — extract ISOs if needed
# ------------------------------------------------------------------------------
echo ""
echo "[Setup] Resolving inputs..."

# Keep fresh aligned sessions temporary, but validate the intended storage
# before interpreting a missing session as a new pair. A default root may be
# absent; its nearest existing ancestor must be a usable directory, and no
# component may be a dangling storage symlink. --no-save does not use storage.
COMPARE_DIR_MAY_WAIT=""
[[ -n "$ALIGNED" && -z "$RESUME_DIR" && -z "$DEBUG_MODE" ]] && COMPARE_DIR_MAY_WAIT=1
if [[ -z "$NO_SAVE" ]]; then
    python3 - "$COMPARE_DIR" "$COMPARE_EXPLICIT" <<'PYDIR' || exit 1
import os, sys
from pathlib import Path
path = Path(os.path.abspath(sys.argv[1]))
for component in reversed((path, *path.parents)):
    if os.path.lexists(component) and not component.is_dir():
        sys.exit(f"[ERROR] Compare directory not found or unusable: {component}")
if sys.argv[2] == "true" and not path.is_dir():
    sys.exit(f"[ERROR] Compare directory not found: {path}")
ancestor = path
while not ancestor.exists():
    ancestor = ancestor.parent
if not os.access(ancestor, os.W_OK | os.X_OK):
    sys.exit(f"[ERROR] Compare directory is not writable: {ancestor}")
PYDIR
fi
if [[ -z "$COMPARE_DIR_MAY_WAIT" ]] && ! $COMPARE_EXPLICIT; then mkdir -p -- "$COMPARE_DIR" || exit 1; fi
COMPARE_DIR=$(realpath -m -- "$COMPARE_DIR")

resolve_input() {
    # Sets RESOLVED_INPUT global — avoids $() subshell which swallows sudo prompt
    local INPUT="$1"
    local SIDE="$2"
    if [[ "${INPUT,,}" == *.iso ]]; then
        echo "  ${SIDE}: ISO image detected — extracting MPEG-2..."
        local ISO_STEM ISO_DIR
        ISO_STEM=$(stem "$INPUT")
        # Extracted beside the ISO itself (not under COMPARE_DIR), matching
        # dvd_extract.sh's convention -- one location for "the mpg extracted
        # from this disc" regardless of which tool did the extracting.
        ISO_DIR=$(cd "$(dirname -- "$INPUT")" && pwd)
        local MPG_OUT="${ISO_DIR}/${ISO_STEM}.mpg"

        if [[ -f "$MPG_OUT" ]]; then
            echo ""
            echo "  Existing extraction found: $MPG_OUT"
            echo "  Size: $(du -h "$MPG_OUT" | cut -f1)"
            if [[ -n "$RESUME_DIR" || -n "$NO_SAVE" ]]; then
                echo "  Reusing existing extraction."
                RESOLVED_INPUT="$MPG_OUT"
                return 0
            fi
            printf "  Reuse it? [Y/n] "
            local answer
            read -r answer </dev/tty
            if [[ ! "$answer" =~ ^[Nn]$ ]]; then
                RESOLVED_INPUT="$MPG_OUT"
                return 0
            fi
        fi

        local MOUNT_POINT
        MOUNT_POINT=$(mktemp -d /tmp/dvd_mount_XXXXXX)

        echo ""
        echo "  Mounting ISO: $INPUT"
        echo "  Mount point:  $MOUNT_POINT  (will be removed after extraction)"
        echo "  Output:       $MPG_OUT"

        trap "sudo umount '$MOUNT_POINT' 2>/dev/null; rmdir '$MOUNT_POINT' 2>/dev/null" EXIT

        sudo mount -o loop,ro "$INPUT" "$MOUNT_POINT"

        local VOBS
        mapfile -t VOBS < <(ls "$MOUNT_POINT"/VIDEO_TS/VTS_*_[1-9]*.VOB 2>/dev/null || true)

        if [[ ${#VOBS[@]} -eq 0 ]]; then
            sudo umount "$MOUNT_POINT"
            rmdir "$MOUNT_POINT"
            trap - EXIT
            echo "[ERROR] No content VOB files found in $INPUT"
            exit 1
        fi

        echo "  VOB segments: ${#VOBS[@]}"

        cat "${VOBS[@]}" | ffmpeg -y -i - \
            -map 0:v:0 -map 0:a:0 \
            -vcodec copy -acodec copy \
            "$MPG_OUT" 2>/dev/null

        sudo umount "$MOUNT_POINT"
        rmdir "$MOUNT_POINT"
        trap - EXIT

        echo "  Extracted: $(du -h "$MPG_OUT" | cut -f1)"
        RESOLVED_INPUT="$MPG_OUT"
    else
        if [[ ! -f "$INPUT" ]]; then
            echo "[ERROR] File not found: $INPUT"
            exit 1
        fi
        RESOLVED_INPUT="$INPUT"
    fi
}

RESOLVED_INPUT=""
resolve_input "$LEFT_RAW" "Left"
LEFT_FILE="$RESOLVED_INPUT"

resolve_input "$RIGHT_RAW" "Right"
RIGHT_FILE="$RESOLVED_INPUT"

# Resolve both to absolute paths. The ISO-extraction branch in
# resolve_input() above already produces an absolute path (it derives
# the extraction directory from `cd "$(dirname "$INPUT")" && pwd`), but
# the plain-file branch just keeps whatever form was given on the command
# line -- if that was relative (e.g. a bare filename typed from inside the
# data directory), every printed path derived from LEFT_FILE/RIGHT_FILE
# (most importantly the --resume command shown at exit) would only be
# valid when re-run from that same directory. realpath -m is idempotent on
# an already-absolute path, so it's safe to apply to both unconditionally
# rather than needing to track which branch each went through.
LEFT_FILE=$(realpath -m -- "$LEFT_FILE")
RIGHT_FILE=$(realpath -m -- "$RIGHT_FILE")

# Labels
get_default_label() { stem "$1"; }
LEFT_LABEL="${LEFT_LABEL_OVERRIDE:-$(get_default_label "$LEFT_FILE")}"
RIGHT_LABEL="${RIGHT_LABEL_OVERRIDE:-$(get_default_label "$RIGHT_FILE")}"

# ------------------------------------------------------------------------------
# Helper: exchange_inputs REASON
# Swaps the left and right inputs (files and labels).  A session saved for
# the previous ordering is carried over: copied to the directory for the
# new ordering and its alignment.json mirrored for the exchanged sides --
# the offset (left - right) changes sign, and every calibration point moves
# from the old left timeline to the old right one, which is the new left.
# resume.json needs nothing: its position is on the timeline whose event
# came earlier, the same physical file either way round.
# ------------------------------------------------------------------------------
exchange_inputs() {
    local reason="$1"
    local old_dir new_dir old_align tmp
    old_dir="${COMPARE_DIR}/compare_$(stem "$LEFT_FILE")_vs_$(stem "$RIGHT_FILE")"
    new_dir="${COMPARE_DIR}/compare_$(stem "$RIGHT_FILE")_vs_$(stem "$LEFT_FILE")"

    tmp="$LEFT_FILE";  LEFT_FILE="$RIGHT_FILE";   RIGHT_FILE="$tmp"
    tmp="$LEFT_LABEL"; LEFT_LABEL="$RIGHT_LABEL"; RIGHT_LABEL="$tmp"

    # --no-save leaves saved sessions unused and writes none.
    [[ -z "$NO_SAVE" ]] || return 0
    if [[ -d "$old_dir" && ! -d "$new_dir" ]]; then
        echo "  [$reason] Migrating session from old ordering to new..."
        cp -r "$old_dir" "$new_dir"
        old_align="${new_dir}/alignment.json"
        if [[ -f "$old_align" ]]; then
            python3 - "$old_align" "$LEFT_LABEL" "$RIGHT_LABEL" "$reason" << 'PYEOF'
import json, sys
path, new_left, new_right, reason = sys.argv[1:5]
with open(path) as f:
    d = json.load(f)
# offset = left_time - right_time, so a point at old-left time s sits at
# old-right time s - offset; with the sides exchanged that is its new left
# time, and the offset there is -offset.  The scalar and aligned_at_secs
# form one such point.
old_offset = float(d.get('offset', 0))
for p in d.get('offset_points') or []:
    off = float(p.get('offset', 0))
    p['secs'] = round(float(p.get('secs', 0)) - off, 6)
    p['offset'] = round(-off, 6)
d['offset'] = round(-old_offset, 6)
if 'aligned_at_secs' in d:
    d['aligned_at_secs'] = round(float(d['aligned_at_secs']) - old_offset, 6)
for a, b in (('left_label', 'right_label'), ('left_file', 'right_file'),
             ('left_file_size', 'right_file_size')):
    if a in d or b in d:
        d[a], d[b] = d.get(b), d.get(a)
d['left_label']  = new_left
d['right_label'] = new_right
d['note'] = (d.get('note', '') + f' [{reason}: left/right exchanged, offsets negated]').strip()
with open(path, 'w') as f:
    json.dump(d, f, indent=2)
n = len(d.get('offset_points') or [])
print(f"  Updated alignment.json: offset negated to {d['offset']:.6f}s, "
      f"{n} calibration point(s) moved to the new left timeline, labels swapped.")
PYEOF
        fi
        echo "  [$reason] Session migrated to: $new_dir"
    elif [[ -d "$old_dir" && -d "$new_dir" ]]; then
        echo "  [$reason] Sessions exist for both orderings; using $new_dir"
    fi
}

# ------------------------------------------------------------------------------
# Auto-swap: blink_compare.sh's nudge controls act on the RIGHT file (see
# "RIGHT FRAME NUDGE" in its generated HTML), and raw DV's intra-only,
# fixed-size frames make that nudging frame-exact with no decoding from a
# keyframe at all, which no GOP-encoded file can match (and one in a
# container without a frame index cannot step backwards at all -- see the
# index check below). So when exactly one input is raw DV, it's moved to
# the right regardless of command-line order, so nudging lands on
# frame-exact material.
#
# When BOTH or NEITHER file is DV there's no codec-level reason to prefer
# either side, so command-line order is left alone. An earlier version of
# this swapped on file duration instead (shorter file assumed to be the
# "processed" one), but that heuristic doesn't hold once both inputs are
# already-processed/enhanced outputs -- it silently flips which file is
# "left" and "right" (and therefore the sign of the confirmed offset) with
# no codec-level justification, which is confusing when reading the offset
# back out of alignment.json. Removed in favour of no swap in that case.
#
# Only applied when no label overrides were given (user explicitly swapped
# via labels means they know what they want).
# ------------------------------------------------------------------------------
if [[ -z "$LEFT_LABEL_OVERRIDE" && -z "$RIGHT_LABEL_OVERRIDE" ]]; then
    is_dv() {
        local CODEC
        CODEC=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_name \
            -of default=noprint_wrappers=1:nokey=1 "$1" 2>/dev/null || echo "unknown")
        [[ "$CODEC" == "dvvideo" ]]
    }
    if is_dv "$LEFT_FILE" && ! is_dv "$RIGHT_FILE"; then
        echo "  [Auto-swap] Left is raw DV (frame-exact); swapping so it lands on the right for nudging."
        exchange_inputs "Auto-swap"
    fi
fi

# ------------------------------------------------------------------------------
# Containers without a frame index -- MPEG program and transport streams and
# raw elementary streams -- are seeked by byte estimation, and mpv's demuxer
# lands after the target: seeks arrive late and frame-back-step cannot move
# backwards at all.  MP4/MOV sample tables, Matroska cues, AVI's index and
# raw DV's fixed frame size all seek to the exact frame.  Phase 3's z/x
# nudges step the RIGHT window, so an un-indexed file there cannot be
# nudged back and alignment cannot be held; when the left file is indexed
# and the right is not, offer to exchange them.  --resume pins a session
# in its saved orientation, so the warning is only printed there.
# ------------------------------------------------------------------------------
lacks_index() {
    local fmt
    fmt=$(ffprobe -v error -show_entries format=format_name \
        -of default=noprint_wrappers=1:nokey=1 "$1" 2>/dev/null || echo "unknown")
    case "${fmt%%,*}" in
        mpeg|mpegts|mpegvideo|h264|hevc|m4v) return 0 ;;
    esac
    return 1
}
if lacks_index "$RIGHT_FILE" && ! lacks_index "$LEFT_FILE"; then
    echo ""
    echo "  [WARN] The right view [$RIGHT_LABEL] is in a container with no frame index:"
    echo "         its window cannot step back a frame, so z/x nudging will not be"
    echo "         able to hold alignment.  The left view [$LEFT_LABEL] can."
    if [[ -n "$NO_SAVE" ]]; then
        echo "         --no-save keeps the given order without asking."
    elif [[ -n "$RESUME_DIR" ]]; then
        echo "         --resume keeps this session's orientation; to change it, run"
        echo "         again without --resume with the inputs in the other order."
    else
        printf "  Exchange them so the indexed file is on the right? [Y/n] "
        read -r index_answer </dev/tty
        if [[ ! "$index_answer" =~ ^[Nn]$ ]]; then
            exchange_inputs "Index swap"
        else
            echo "  Keeping the given order."
        fi
    fi
fi

# ------------------------------------------------------------------------------
# A session directory is named for its (left, right) pair, so the same two
# files given in the other order would start a second session from scratch.
# When only the reversed pair's directory exists, offer to exchange the
# inputs and reuse it as it is: alignment.json, resume.json and the drift
# model all describe that ordering, and nothing has been probed from either
# side yet, so the exchange is the same as typing the files the other way
# round.  --resume names its directory explicitly and is left alone.
# ------------------------------------------------------------------------------
if [[ -z "$RESUME_DIR" && -z "$NO_SAVE" ]]; then
    FORWARD_SESSION_DIR="${COMPARE_DIR}/compare_$(stem "$LEFT_FILE")_vs_$(stem "$RIGHT_FILE")"
    REVERSED_SESSION_DIR="${COMPARE_DIR}/compare_$(stem "$RIGHT_FILE")_vs_$(stem "$LEFT_FILE")"
    if [[ ! -d "$FORWARD_SESSION_DIR" && -d "$REVERSED_SESSION_DIR" ]]; then
        echo ""
        echo "  A saved session exists for these inputs in the opposite order:"
        echo "    $REVERSED_SESSION_DIR"
        printf "  Exchange left/right to reuse it (left: %s, right: %s)? [Y/n] " \
            "$RIGHT_LABEL" "$LEFT_LABEL"
        read -r reverse_answer </dev/tty
        if [[ ! "$reverse_answer" =~ ^[Nn]$ ]]; then
            _TMP_FILE="$LEFT_FILE";   LEFT_FILE="$RIGHT_FILE";   RIGHT_FILE="$_TMP_FILE"
            _TMP_LABEL="$LEFT_LABEL"; LEFT_LABEL="$RIGHT_LABEL"; RIGHT_LABEL="$_TMP_LABEL"
            echo "  Inputs exchanged; reusing $REVERSED_SESSION_DIR"
        elif [[ -n "$COMPARE_DIR_MAY_WAIT" ]]; then
            echo "  Keeping the given order."
        else
            echo "  Keeping the given order; a new session will be created."
        fi
    fi
fi

echo ""
echo "  Left  : $LEFT_FILE"
echo "  Right : $RIGHT_FILE"
echo "  Labels: [$LEFT_LABEL] vs [$RIGHT_LABEL]"

# ------------------------------------------------------------------------------
# Actual frame rate of the RIGHT file. Probed once, up front, and reused
# everywhere a frame count is derived from a time offset: the Phase 1/Phase 2
# "~N frames" display labels below, and later the dual-mpv sync Lua script's
# nudge_right() frame_period (see DUAL_RIGHT_FPS). DV/Hi8 sources are
# 29.97fps NTSC, but GAN-upscaled outputs this tool commonly compares are
# re-encoded at 60fps, and DVD/MPEG-2 sources may differ again — a fixed
# 29.97 assumption misreports frame counts here and, worse, silently
# desyncs the fine-nudge bookkeeping later on.
# ------------------------------------------------------------------------------
RIGHT_FPS_RAW=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=r_frame_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$RIGHT_FILE" 2>/dev/null || echo "30000/1001")
RIGHT_FPS_DECIMAL=$(python3 -c "
import sys
from fractions import Fraction
print(round(float(Fraction(sys.argv[1])), 6))
" "${RIGHT_FPS_RAW}")

# ------------------------------------------------------------------------------
# Interlace detection — probe each input and apply field-rate bwdif in mpv when
# needed. Field-rate output preserves both fields' temporal samples and matches
# a progressive 59.94fps derivative made from NTSC DV.
# --no-deinterlace suppresses this for diagnostic inspection of raw signal.
# ------------------------------------------------------------------------------
probe_deinterlace_filter() {
    local FILE="$1"
    local CODEC FIELD_ORDER FRAME_FLAGS INTERLACED_SUM INTERLACED_COUNT
    local TFF_SUM TFF_COUNT BFF_SUM
    CODEC=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || echo "unknown")
    # dvvideo is always interlaced (NTSC BFF); ffprobe reports field_order as
    # "unknown" for raw DV files so codec_name must be checked explicitly.
    if [[ "$CODEC" == "dvvideo" ]]; then
        echo "bwdif=mode=1:parity=1:deint=all"
        return
    fi
    FIELD_ORDER=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=field_order \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || echo "unknown")
    case "$FIELD_ORDER" in
        tt|tb)       echo "bwdif=mode=1:parity=0:deint=all"; return ;;
        bb|bt)       echo "bwdif=mode=1:parity=1:deint=all"; return ;;
        progressive) echo ""; return ;;
    esac

    # Containers sometimes omit field_order. Fall back to decoded frame flags
    # so non-DV interlaced files with incomplete metadata are not displayed raw.
    FRAME_FLAGS=$(ffprobe -v error -select_streams v:0 -show_frames \
        -read_intervals "%+#50" \
        -show_entries frame=interlaced_frame,top_field_first \
        -of default=noprint_wrappers=1 "$FILE" 2>/dev/null || true)
    INTERLACED_SUM=$(awk -F= '$1=="interlaced_frame" {s+=$2} END {print s+0}' <<< "$FRAME_FLAGS")
    INTERLACED_COUNT=$(awk -F= '$1=="interlaced_frame" {n++} END {print n+0}' <<< "$FRAME_FLAGS")
    if (( INTERLACED_COUNT > 0 && INTERLACED_SUM > 0 )); then
        TFF_SUM=$(awk -F= '$1=="top_field_first" {s+=$2} END {print s+0}' <<< "$FRAME_FLAGS")
        TFF_COUNT=$(awk -F= '$1=="top_field_first" {n++} END {print n+0}' <<< "$FRAME_FLAGS")
        BFF_SUM=$(( TFF_COUNT - TFF_SUM ))
        if (( TFF_SUM > BFF_SUM )); then
            echo "bwdif=mode=1:parity=0:deint=all"
        else
            echo "bwdif=mode=1:parity=1:deint=all"
        fi
    else
        echo ""
    fi
}

LEFT_VF=""
RIGHT_VF=""

if [[ -z "$NO_DEINTERLACE" ]]; then
    LEFT_VF=$(probe_deinterlace_filter "$LEFT_FILE")
    RIGHT_VF=$(probe_deinterlace_filter "$RIGHT_FILE")
fi

# ------------------------------------------------------------------------------
# Demuxer preroll for an un-indexed input (see lacks_index above).  Its
# demuxer lands after a seek target, so an exact seek arrives late -- a DVD
# MPEG-2 program stream measured 0.2-0.5 s -- and frame-back-step, which
# seeks for the previous frame, cannot move at all.  --hr-seek-demuxer-offset
# makes mpv ask the demuxer for this many seconds before the target and
# decode forward to it, after which seeks and back-steps land on the exact
# frame.  One second was enough on the measured stream; two leaves margin,
# and decoding two seconds of SD MPEG-2 per seek is not perceptible.
# Indexed inputs get no preroll: on a 60 fps H.264 file it would mean
# re-decoding a hundred or more frames per step for no gain.
# ------------------------------------------------------------------------------
UNINDEXED_SEEK_PREROLL=2
LEFT_SEEK_PREROLL=""
RIGHT_SEEK_PREROLL=""
lacks_index "$LEFT_FILE"  && LEFT_SEEK_PREROLL="$UNINDEXED_SEEK_PREROLL"
lacks_index "$RIGHT_FILE" && RIGHT_SEEK_PREROLL="$UNINDEXED_SEEK_PREROLL"

# ------------------------------------------------------------------------------
# Session directory — named from input stems, lives under COMPARE_DIR
# ------------------------------------------------------------------------------
LEFT_STEM=$(stem "$LEFT_FILE")
RIGHT_STEM=$(stem "$RIGHT_FILE")
trap cleanup EXIT

# One directory per (left, right) pair, named for both files and reused across
# runs so a comparison keeps its own alignment.json and resume.json and offers
# to resume; a fresh directory per invocation would hide that saved state.
# alignment.json and the other session files live directly in this directory --
# no artifacts/ wrapper (see docs/output-layout.md).
if [[ -n "$RESUME_DIR" ]]; then
    SESSION_DIR="$RESUME_DIR"
else
    SESSION_DIR="${COMPARE_DIR}/compare_${LEFT_STEM}_vs_${RIGHT_STEM}"
    # An --aligned pair with no saved session plays from a temporary folder;
    # the session folder is made only if the user saves where they stopped.
    # --debug writes its logs to the session folder, so it makes one as
    # other comparisons do.
    if [[ -n "$COMPARE_DIR_MAY_WAIT" && ( -n "$NO_SAVE" || ! -d "$SESSION_DIR" ) ]]; then
        SAVED_SESSION_DIR="$SESSION_DIR"
        SESSION_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dual_compare_XXXXXX")
        SESSION_TEMP=1
        echo ""
        if [[ -n "$NO_SAVE" ]]; then
            echo "  [Session] --no-save: nothing is saved, and no saved session is used."
        else
            echo "  [Session] No saved session for these two files. Nothing is written under"
            echo "            $COMPARE_DIR"
            echo "            unless you choose to save where you stopped when the comparison ends."
        fi
    fi
fi
# A session saves into its alignment.json; in a media's annotations folder
# that file is the sidecar itself, so a session may not be one -- refused
# before anything here reads or moves what is in it.
SIDECAR_TOOL="${SCRIPT_DIR}/../lib/alignment_sidecar.py"
python3 "$SIDECAR_TOOL" session-folder "$SESSION_DIR" || exit 1
mkdir -p "$SESSION_DIR"

ALIGNMENT_JSON="${SESSION_DIR}/alignment.json"

# ------------------------------------------------------------------------------
# The pair's alignment kept beside the media -- either input's
# <stem>.annotations/alignment.json, where build_dropout_findings.py
# --copy-alignments installs the corrected alignment of a DVD and its DV capture -- is where
# every session starts: the session's alignment.json becomes a copy of it,
# taken again whenever it has changed, so playback follows the alignment the
# archive holds.  Saves in the session go to the copy, never to the sidecar.
# Inputs made from other files -- enhanced copies of the DVD or the capture --
# start from their sources' sidecar moved onto their timelines.
# With no sidecar for them, a session alignment that records a size either
# file no longer has is retired to alignment.json.prev and the alignment is
# measured again: a trimmed or rebuilt file is another timeline
# (lib/alignment_sidecar.py prepare).
# ------------------------------------------------------------------------------
SESSION_HAD_ALIGNMENT=""
[[ -f "$ALIGNMENT_JSON" ]] && SESSION_HAD_ALIGNMENT=1
python3 "$SIDECAR_TOOL" prepare "$SESSION_DIR" "$LEFT_FILE" "$RIGHT_FILE" || exit 1
# A --resume session whose alignment was just retired has nothing to resume:
# it stays the session, and the alignment is measured again in it.
if [[ -n "$RESUME_DIR" && -n "$SESSION_HAD_ALIGNMENT" && ! -f "$ALIGNMENT_JSON" ]]; then
    RESUME_DIR=""
fi

# ==============================================================================
# ALIGNED MODE — both inputs share the same start point (offset = 0).
# Creates alignment.json if absent, then falls into the normal resume path.
# ==============================================================================
if [[ -n "$ALIGNED" ]]; then
    if [[ ! -f "$ALIGNMENT_JSON" ]]; then
        echo ""
        echo "[Aligned] Writing zero-offset alignment.json..."
        # Labels and the output path are arbitrary text and are passed as
        # arguments; an apostrophe in either used to end a string literal and
        # abort the run before the record was written.
        python3 -c '
import json, sys
left_label, right_label, note, out = sys.argv[1:5]
d = {
    "offset":      0,
    "left_label":  left_label,
    "right_label": right_label,
    "aligned_at":  "00:00:00.000",
    "note":        note,
}
with open(out, "w") as handle:
    json.dump(d, handle, indent=2)
print("  Written:", out)
' "$LEFT_LABEL" "$RIGHT_LABEL" 'created by --aligned flag (inputs declared pre-aligned)' "$ALIGNMENT_JSON"
    else
        echo ""
        echo "[Aligned] Existing alignment.json found — using it as-is."
        echo "  $ALIGNMENT_JSON"
    fi
    # Hand off to the resume path
    RESUME_DIR="$SESSION_DIR"
fi
# What the comparison starts from, so offer_to_save_session can tell whether
# an offset was saved with S since.
ALIGNMENT_AT_START=$(alignment_digest)

# Set to true when the auto-resume prompt, Phase 2, or --aligned has already
# committed a start time, so Phase 3's resume prompt does not fire again.
# Must be initialised before the auto-resume block below that may set it.
START_TIME_COMMITTED=false

# ==============================================================================
# RESUME MODE — skip phases 1 & 2
# ==============================================================================
# Trigger either via explicit --resume DIR flag, or by auto-detecting an
# existing alignment.json in the session directory.  resume.json (saved
# playback position) is optional — if present it is offered as a default
# start time, but the user can also choose the beginning or any other time
# without re-running phases 1 & 2.
RESUME_JSON="${SESSION_DIR}/resume.json"

if [[ -z "$RESUME_DIR" && -f "$ALIGNMENT_JSON" ]]; then
    # Read saved playback position if available
    AUTO_RESUME_TC=""
    if [[ -f "$RESUME_JSON" ]]; then
        AUTO_RESUME_TC=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('position_tc', ''))
" "${RESUME_JSON}" 2>/dev/null || true)
    fi

    echo ""
    echo "  Saved session detected."
    echo "    Alignment : $ALIGNMENT_JSON"
    if [[ -n "$AUTO_RESUME_TC" ]]; then
        echo "    Position  : $AUTO_RESUME_TC"
        echo ""
        echo "  Options:"
        echo "    y       — resume from $AUTO_RESUME_TC"
        echo "    s       — start from beginning (use saved alignment)"
        echo "    TIME    — start at TIME in left file (e.g. 45:00 or 1:02:15)"
        echo "    n       — ignore saved alignment, re-run phases 1 & 2"
        printf "  Choice [y/s/TIME/n]: "
    else
        echo ""
        echo "  Options:"
        echo "    y       — start from beginning (use saved alignment)"
        echo "    TIME    — start at TIME in left file (e.g. 45:00 or 1:02:15)"
        echo "    n       — ignore saved alignment, re-run phases 1 & 2"
        printf "  Choice [y/TIME/n]: "
    fi

    read -r auto_resume_answer </dev/tty

    if [[ "$auto_resume_answer" =~ ^[Nn]$ ]]; then
        retire_stale_alignment   # then fall through to phases 1 & 2
    else
        RESUME_DIR="$SESSION_DIR"
        # Determine start time from the answer:
        #   y / Enter (with saved position) → resume from saved position
        #   s / y / Enter (no saved position) → start from beginning
        #   anything else → parse as a time
        if [[ -n "$AUTO_RESUME_TC" && ( "$auto_resume_answer" =~ ^[Yy]$ || -z "$auto_resume_answer" ) ]]; then
            START_TIME="$AUTO_RESUME_TC"
        elif [[ "$auto_resume_answer" =~ ^[Ss]$ || \
                ( -z "$AUTO_RESUME_TC" && ( "$auto_resume_answer" =~ ^[Yy]$ || -z "$auto_resume_answer" ) ) ]]; then
            START_TIME="0"
        else
            START_TIME=$(parse_time "$auto_resume_answer") || {
                echo "[ERROR] Could not parse time: $auto_resume_answer"
                exit 1
            }
        fi
        # Mark committed so the Phase 3 resume prompt does not fire again
        START_TIME_COMMITTED=true
    fi
fi

if [[ -n "$RESUME_DIR" ]]; then
    echo ""
    echo "[Resume] Reading alignment from $ALIGNMENT_JSON..."

    if [[ ! -f "$ALIGNMENT_JSON" ]]; then
        echo "[ERROR] alignment.json not found in $RESUME_DIR"
        echo "        Run without --resume to complete phases 1 and 2 first."
        exit 1
    fi

    CONFIRMED_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGNMENT_JSON}")
    CONFIRMED_LEFT_LABEL=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('left_label', ''))
" "${ALIGNMENT_JSON}" 2>/dev/null || echo "$LEFT_LABEL")
    CONFIRMED_RIGHT_LABEL=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('right_label', ''))
" "${ALIGNMENT_JSON}" 2>/dev/null || echo "$RIGHT_LABEL")

    [[ -n "$CONFIRMED_LEFT_LABEL"  ]] && LEFT_LABEL="$CONFIRMED_LEFT_LABEL"
    [[ -n "$CONFIRMED_RIGHT_LABEL" ]] && RIGHT_LABEL="$CONFIRMED_RIGHT_LABEL"

    echo "  Confirmed offset : ${CONFIRMED_OFFSET}s"
    echo "  Left label       : $LEFT_LABEL"
    echo "  Right label      : $RIGHT_LABEL"
    echo "  Start time       : $START_TIME"

    # Fall through to phase 3 section at bottom of script
    SKIP_TO_PLAYBACK=true
else
    SKIP_TO_PLAYBACK=false
fi

# ==============================================================================
# PHASE 1 — Audio peak detection
# ==============================================================================
# ------------------------------------------------------------------------------
# Offset helper: the alignment.json point model, shared by the resume-time
# realign, Phase 3 startup and the mpv Lua's S key.
#
# alignment.json carries offset_points, one {secs, offset} per calibration
# (secs on the left file's timeline): blink Save Offset appends one, and S
# in Phase 3 appends the live nudged offset at the current position.  The
# offset for any position is modelled from them: points within
# CLUSTER_RADIUS of each other are averaged into nodes, nodes are joined
# piecewise-linearly with the end segments extrapolated -- but only where
# the three nodes nearest the position confirm a straight line to within
# one frame; elsewhere the nearest node's flat offset is used.  The Lua
# drift model in the side-by-side player mirrors this exactly; keep the
# two in sync.  Frame period for the tolerances comes from DUAL_RIGHT_FPS.
#
# Points blink_compare.sh saved before its extraction fix carry neither
# extraction_revision nor saved_by, and are ignored whenever any trusted
# point exists.
#
#   model   JSON SCALAR SECS               modelled offset at SECS
#                                          (SCALAR when there are no points)
#   flat    JSON                           "secs:offset;..." for the Lua model
#   nearest JSON SECS                      seconds from SECS to the nearest point
#   save    JSON LEFT_SECS OFFSET VERSION  append a point at LEFT_SECS, replacing
#                                          any within 5 s, and update the scalar
# ------------------------------------------------------------------------------
OFFSET_HELPER=$(mktemp "${TMPDIR:-/tmp}/dual_offset_XXXXXX.py")
cat > "$OFFSET_HELPER" << 'PYEOF'
import datetime, json, os, sys

CLUSTER_RADIUS = 60.0
FRAME_PERIOD = 1.0 / float(os.environ.get("DUAL_RIGHT_FPS") or 29.97)


def load(path):
    try:
        return json.load(open(path))
    except Exception:
        return {}


def trusted_points(d):
    raw = d.get("offset_points") or []
    good = [p for p in raw
            if p.get("extraction_revision") == "fixed-target-preroll-v2"
            or p.get("saved_by")]
    return good or raw


def nodes_of(points):
    pts = sorted({(round(float(p["secs"]), 6), round(float(p["offset"]), 6))
                  for p in points})
    nodes = []
    i = 0
    while i < len(pts):
        j = i + 1
        lo = hi = pts[i][1]
        while j < len(pts) and pts[j][0] - pts[i][0] <= CLUSTER_RADIUS:
            lo2, hi2 = min(lo, pts[j][1]), max(hi, pts[j][1])
            if hi2 - lo2 > FRAME_PERIOD:
                break
            lo, hi = lo2, hi2
            j += 1
        chunk = pts[i:j]
        nodes.append((sum(s for s, _ in chunk) / len(chunk),
                      sum(o for _, o in chunk) / len(chunk)))
        i = j
    return nodes


def model(nodes, t, scalar):
    n = len(nodes)
    if n == 0:
        return scalar
    if n == 1:
        return nodes[0][1]
    nearest = min(nodes, key=lambda nd: abs(nd[0] - t))
    if n < 3:
        return nearest[1]
    a, b, c = sorted(sorted(nodes, key=lambda nd: abs(nd[0] - t))[:3])
    if c[0] <= a[0]:
        return nearest[1]
    predicted_b = a[1] + (c[1] - a[1]) * (b[0] - a[0]) / (c[0] - a[0])
    if abs(b[1] - predicted_b) > FRAME_PERIOD:
        return nearest[1]
    lo = 0
    while lo < n - 2 and t > nodes[lo + 1][0]:
        lo += 1
    (s0, o0), (s1, o1) = nodes[lo], nodes[lo + 1]
    return o0 + (o1 - o0) * (t - s0) / (s1 - s0) if s1 > s0 else o0


def save(path, lsecs, off, version):
    d = load(path)
    d["offset"] = round(off, 6)
    pts = [p for p in (d.get("offset_points") or [])
           if abs(float(p.get("secs", 0)) - lsecs) > 5.0]
    pts.append({"secs": round(lsecs, 6), "offset": round(off, 6),
                "saved_at": datetime.datetime.now(datetime.timezone.utc)
                .strftime("%Y-%m-%dT%H:%M:%SZ"),
                "saved_by": "dual_compare.sh " + version + " mpv-nudge"})
    pts.sort(key=lambda p: float(p["secs"]))
    d["offset_points"] = pts
    h, m, sec = int(lsecs // 3600), int(lsecs % 3600 // 60), lsecs % 60
    d["aligned_at"] = "%02d:%02d:%09.6f" % (h, m, sec)
    d["aligned_at_secs"] = round(lsecs, 6)
    d["aligned_by"] = "dual_compare.sh"
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(d, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)


# A malformed point in a hand-edited file degrades the read operations to
# the pointless answer rather than aborting the launch that asked.
op, path = sys.argv[1], sys.argv[2]
if op == "model":
    d = load(path)
    try:
        print(round(model(nodes_of(trusted_points(d)), float(sys.argv[4]),
                          float(sys.argv[3])), 6))
    except Exception:
        print(round(float(sys.argv[3]), 6))
elif op == "flat":
    try:
        pts = sorted({round(float(p["secs"]), 6): round(float(p["offset"]), 6)
                      for p in trusted_points(load(path))}.items())
        print(";".join("%.6f:%.6f" % so for so in pts))
    except Exception:
        print("")
elif op == "nearest":
    d = load(path)
    t = float(sys.argv[3])
    try:
        secs = [float(p["secs"]) for p in trusted_points(d)]
    except Exception:
        secs = []
    secs = secs or [float(d.get("aligned_at_secs", 0) or 0)]
    print(round(min(abs(x - t) for x in secs), 3))
elif op == "save":
    save(path, float(sys.argv[3]), float(sys.argv[4]), sys.argv[5])
else:
    sys.exit("offset helper: unknown operation " + op)
PYEOF

if [[ "$SKIP_TO_PLAYBACK" == false ]]; then

echo ""
echo "============================================="
echo "  Phase 1: Audio peak detection"
echo "============================================="
echo ""

PHASE1_DONE=false
MANUAL_OFFSET=""
MANUAL_LEFT_TIME=""
MANUAL_RIGHT_TIME=""

# Ask for the position of one matching event in each file and derive the
# coarse alignment from those two concrete timestamps.  The viewer only needs
# to report where the same event occurs on each video's own timeline.
enter_matching_event_times() {
    local left_input right_input

    echo ""
    echo "  Find one unmistakable event present in both videos, then note the"
    echo "  timestamp shown by each player for that event."
    echo ""
    echo "  LEFT VIEW : ${LEFT_LABEL}"
    echo "              ${LEFT_FILE}"
    echo "  RIGHT VIEW: ${RIGHT_LABEL}"
    echo "              ${RIGHT_FILE}"
    echo ""
    printf "  Event time in LEFT view  (e.g. 10 or 01:23.500): "
    read -r left_input </dev/tty
    printf "  Event time in RIGHT view (e.g. 15 or 01:28.500): "
    read -r right_input </dev/tty

    MANUAL_LEFT_TIME=$(parse_time "$left_input") || {
        echo "  [ERROR] Could not parse LEFT event time: $left_input" >&2
        return 1
    }
    MANUAL_RIGHT_TIME=$(parse_time "$right_input") || {
        echo "  [ERROR] Could not parse RIGHT event time: $right_input" >&2
        return 1
    }
    MANUAL_OFFSET=$(python3 -c \
        "import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))" \
        "${MANUAL_LEFT_TIME}" "${MANUAL_RIGHT_TIME}")

    echo ""
    echo "  Matching event positions:"
    echo "    LEFT view : $(format_tc "$MANUAL_LEFT_TIME") (${MANUAL_LEFT_TIME}s)"
    echo "    RIGHT view: $(format_tc "$MANUAL_RIGHT_TIME") (${MANUAL_RIGHT_TIME}s)"
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)' "${MANUAL_LEFT_TIME}" "${MANUAL_RIGHT_TIME}"; then
        echo "    The event occurs $(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${MANUAL_RIGHT_TIME}" "${MANUAL_LEFT_TIME}")s earlier on the LEFT timeline."
    elif python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)' "${MANUAL_RIGHT_TIME}" "${MANUAL_LEFT_TIME}"; then
        echo "    The event occurs $(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))' "${MANUAL_LEFT_TIME}" "${MANUAL_RIGHT_TIME}")s earlier on the RIGHT timeline."
    else
        echo "    The event occurs at the same time on both timelines."
    fi
    echo ""
}

launch_vlc_for_event_times() {
    if ! command -v vlc >/dev/null 2>&1; then
        echo "  [ERROR] VLC is not installed. Install it with: sudo apt install vlc" >&2
        return 1
    fi

    echo ""
    echo "  Launching two independent, clearly labelled VLC views:"
    echo ""
    echo "    LEFT VIEW  = ${LEFT_LABEL}"
    echo "                 ${LEFT_FILE}"
    echo "    RIGHT VIEW = ${RIGHT_LABEL}"
    echo "                 ${RIGHT_FILE}"
    echo ""
    vlc --no-one-instance --input-title-format="LEFT VIEW — ${LEFT_LABEL}" \
        "$LEFT_FILE" &
    VLC_LEFT_PID=$!
    sleep 1
    vlc --no-one-instance --input-title-format="RIGHT VIEW — ${RIGHT_LABEL}" \
        "$RIGHT_FILE" &
    VLC_RIGHT_PID=$!

    enter_matching_event_times
}

while [[ "$PHASE1_DONE" == false ]]; do

    if [[ -n "$MANUAL_OFFSET" ]]; then
        # User entered offset manually — accept immediately, no re-confirmation needed
        RAW_OFFSET="$MANUAL_OFFSET"
        PEAK_LEFT="${MANUAL_LEFT_TIME:-manual}"
        PEAK_RIGHT="${MANUAL_RIGHT_TIME:-manual}"
        COARSE_OFFSET="$RAW_OFFSET"
        DEFAULT_ALIGN_TIME="${MANUAL_LEFT_TIME:-30}"
        echo "  Using the matching-event timestamps entered above."
        break
    else
        echo "  Analysing left file  : $LEFT_FILE"
        PEAK_LEFT=$(find_peak "$LEFT_FILE")
        echo "  Left peak            : ${PEAK_LEFT}s"
        echo ""
        echo "  Analysing right file : $RIGHT_FILE"
        PEAK_RIGHT=$(find_peak "$RIGHT_FILE")
        echo "  Right peak           : ${PEAK_RIGHT}s"

        if [[ "$PEAK_LEFT" == "NOT_FOUND" || "$PEAK_RIGHT" == "NOT_FOUND" ]]; then
            echo ""
            echo "  [WARN] Audio peak detection failed for one or both files."
            echo "  Options:"
            echo "    m  — enter where the same event occurs in each video"
            echo "    v  — open clearly labelled VLC views, then enter the event times"
            echo "    q  — quit"
            printf "  Choice [m/v/q]: "
            read -r choice </dev/tty
            case "$choice" in
                m|M)
                    enter_matching_event_times || continue
                    ;;
                v|V)
                    launch_vlc_for_event_times || continue
                    ;;
                q|Q) echo "  Quitting."; exit 0 ;;
                *)   echo "  Unknown choice."; continue ;;
            esac
            continue
        fi

        RAW_OFFSET=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 3))' "${PEAK_LEFT}" "${PEAK_RIGHT}")
    fi

    # Display offset in human-readable form
    ABS_OFFSET=$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${RAW_OFFSET}")
    OFFSET_TC=$(format_tc "$ABS_OFFSET")
    OFFSET_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${RAW_OFFSET}" "${RIGHT_FPS_DECIMAL}")

    echo ""
    echo "  ┌─────────────────────────────────────────┐"
    echo "  │  Matching event positions:"
    echo "  │    LEFT : $(format_tc "$PEAK_LEFT")"
    echo "  │    RIGHT: $(format_tc "$PEAK_RIGHT")"
    echo "  │  Timeline difference: ${ABS_OFFSET}s"
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) > 0 else 1)' "${RAW_OFFSET}"; then
        echo "  │  The matching event is later on the LEFT timeline."
    elif python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)' "${RAW_OFFSET}"; then
        echo "  │  The matching event is later on the RIGHT timeline."
    else
        echo "  │  The matching event has the same timestamp in both."
    fi
    echo "  │  (~${OFFSET_FRAMES} frames at ${RIGHT_FPS_DECIMAL}fps)"
    echo "  └─────────────────────────────────────────┘"
    echo ""
    echo "  Does this look reasonable?"
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) == 0 else 1)' "${RAW_OFFSET}" 2>/dev/null; then
        echo "    y — yes, files are in sync (will offer to skip blink comparator)"
    else
        echo "    y — yes, proceed to frame alignment"
    fi
    echo "    m — enter where the same event occurs in each video"
    echo "    v — open clearly labelled VLC views, then enter the event times"
    echo "    q — quit"
    printf "  Choice [y/m/v/q]: "
    read -r choice </dev/tty

    case "$choice" in
        y|Y)
            PHASE1_DONE=true
            COARSE_OFFSET="$RAW_OFFSET"
            DEFAULT_ALIGN_TIME="$PEAK_LEFT"  # audio peak position in left file
            ;;
        m|M)
            enter_matching_event_times || continue
            ;;
        v|V)
            launch_vlc_for_event_times || continue
            ;;
        q|Q) echo "  Quitting."; exit 0 ;;
        *)   echo "  Unknown choice, please try again." ;;
    esac

done  # while PHASE1_DONE == false

# When the confirmed offset is exactly zero the files are already in sync and
# there is nothing for the blink comparator to tune.  Offer to write
# alignment.json directly and jump to Phase 3, mirroring --aligned behaviour.
if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) == 0 else 1)' "${COARSE_OFFSET}" 2>/dev/null; then
    echo ""
    echo "  Offset is 0 — files are already in sync."
    echo "  Skip the blink comparator and go straight to playback?"
    echo "    y — yes, write alignment.json and proceed to Phase 3"
    echo "    n — no, run the blink comparator anyway (Phase 2)"
    printf "  Choice [Y/n]: "
    read -r skip_phase2 </dev/tty
    if [[ ! "$skip_phase2" =~ ^[Nn]$ ]]; then
        echo ""
        echo "[Aligned] Writing zero-offset alignment.json..."
        # Labels and the output path are arbitrary text and are passed as
        # arguments; an apostrophe in either used to end a string literal and
        # abort the run before the record was written.
        python3 -c '
import json, sys
left_label, right_label, note, out = sys.argv[1:5]
d = {
    "offset":      0,
    "left_label":  left_label,
    "right_label": right_label,
    "aligned_at":  "00:00:00.000",
    "note":        note,
}
with open(out, "w") as handle:
    json.dump(d, handle, indent=2)
print("  Written:", out)
' "$LEFT_LABEL" "$RIGHT_LABEL" 'offset confirmed as 0 in Phase 1; blink comparator skipped' "$ALIGNMENT_JSON"
        CONFIRMED_OFFSET="0"
        CONFIRMED_LEFT_LABEL="$LEFT_LABEL"
        CONFIRMED_RIGHT_LABEL="$RIGHT_LABEL"
        SKIP_TO_PLAYBACK=true
    fi
fi

# ==============================================================================
# PHASE 2 — Frame-accurate alignment via blink comparator
# ==============================================================================
if [[ "$SKIP_TO_PLAYBACK" == false ]]; then
echo ""
echo "============================================="
echo "  Phase 2: Frame-accurate alignment"
echo "============================================="

ALIGN_TC=$(format_tc "$DEFAULT_ALIGN_TIME")
echo ""
echo "  Default alignment position: ${DEFAULT_ALIGN_TIME}s (${ALIGN_TC})"
if [[ "$PEAK_LEFT" == "manual" ]]; then
    echo "  (Offset was entered manually; using ${DEFAULT_ALIGN_TIME}s as a default.)"
else
    echo "  This is the audio peak position in the left file."
fi
echo ""
echo "  Use this position? A visually distinctive moment (sharp edges,"
echo "  motion, text) gives a cleaner diff than a static wide shot."
echo ""
echo "    y       — use ${ALIGN_TC}"
echo "    TIME    — enter a different time (e.g. 5:30 or 1:02:15)"
echo "    q       — quit"
printf "  Choice [y/TIME/q]: "
read -r choice </dev/tty

case "$choice" in
    y|Y|"")
        ALIGN_TIME="$DEFAULT_ALIGN_TIME"
        ;;
    q|Q)
        echo "  Quitting."
        exit 0
        ;;
    *)
        # Treat as a time string
        ALIGN_TIME=$(parse_time "$choice") || {
            echo "[ERROR] Could not parse time: $choice"
            exit 1
        }
        ;;
esac

ALIGN_TC=$(format_tc "$ALIGN_TIME")
BLINK_DIR="${SESSION_DIR}/align_$(echo "$ALIGN_TC" | tr ':.' '_')"

echo ""
echo "  Alignment time   : ${ALIGN_TC}"
echo "  Coarse offset    : ${COARSE_OFFSET}s"
echo "  Blink output dir : $BLINK_DIR"
echo ""

# Pre-flight: verify that the alignment time is valid for both videos.
#
# blink_compare.sh requires:
#   L_START (= ALIGN_TIME)                 >= 0  — always true here
#   R_START (= ALIGN_TIME - COARSE_OFFSET) >= 0  — fails when the same event's
#                                                    LEFT timestamp is later by
#                                                    more than ALIGN_TIME
#
# When R_START would be negative the right video's alignment point falls
# before its beginning.  Rather than letting blink_compare.sh abort with an
# error deep in the run, catch it here where we can offer a retry with a
# later alignment time instead of quitting entirely.
R_START_CHECK=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[2]) - float(sys.argv[1]), 6))' "${COARSE_OFFSET}" "${ALIGN_TIME}")
while python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)' "${R_START_CHECK}"; do
    MIN_ALIGN=$(python3 -c 'import sys; print(round(float(sys.argv[1]), 3))' "${COARSE_OFFSET}")
    echo "  [WARN] The right video's alignment point would be before its beginning."
    echo "         Alignment time : ${ALIGN_TC}  (${ALIGN_TIME}s)"
    echo "         Timeline difference: ${COARSE_OFFSET}s"
    echo "         The matching event has a later timestamp in the LEFT video."
    echo "         Right start    : ${R_START_CHECK}s  — negative, invalid"
    echo ""
    echo "         Choose an alignment time >= ${MIN_ALIGN}s so the right video"
    echo "         has content at that position."
    echo ""
    echo "    TIME    — enter a later alignment time"
    echo "    q       — quit"
    printf "  Choice [TIME/q]: "
    read -r retry_choice </dev/tty
    case "$retry_choice" in
        q|Q) echo "  Quitting."; exit 0 ;;
        *)
            ALIGN_TIME=$(parse_time "$retry_choice") || {
                echo "[ERROR] Could not parse time: $retry_choice"
                exit 1
            }
            ALIGN_TC=$(format_tc "$ALIGN_TIME")
            BLINK_DIR="${SESSION_DIR}/align_$(echo "$ALIGN_TC" | tr ':.' '_')"
            R_START_CHECK=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[2]) - float(sys.argv[1]), 6))' "${COARSE_OFFSET}" "${ALIGN_TIME}")
            echo "  Updated alignment time: ${ALIGN_TC}  → right start: ${R_START_CHECK}s"
            echo ""
            ;;
    esac
done

# This directory is generated entirely by dual_compare.sh for one alignment
# point. An interrupted run may leave it behind, and blink_compare.sh
# intentionally refuses to overwrite output on its own. Replace only this
# generated alignment directory so the same session and alignment time can be
# run again (for example, with a larger --blink-frames value).
if [[ -d "$BLINK_DIR" && ! -L "$BLINK_DIR" ]]; then
    echo "  Replacing previous blink output for ${ALIGN_TC}."
    rm -rf -- "$BLINK_DIR"
elif [[ -e "$BLINK_DIR" || -L "$BLINK_DIR" ]]; then
    echo "[ERROR] Blink output path exists but is not a regular directory: $BLINK_DIR" >&2
    exit 1
fi

# Warn if a stale alignment.json is sitting in ~/Downloads.  The browser
# always saves there; if one is already present it will be renamed to
# "alignment (1).json" (or similar) and check_alignment_json() will never
# find it.  Prompt the user to remove it before the browser session begins.
DOWNLOADS_JSON="${HOME}/Downloads/alignment.json"
if [[ -f "$DOWNLOADS_JSON" ]]; then
    echo "  [WARN] ~/Downloads/alignment.json already exists."
    echo "         When the browser saves a new file with the same name it may"
    echo "         be renamed (e.g. 'alignment (1).json') and won't be picked"
    echo "         up automatically."
    echo ""
    printf "  Delete ~/Downloads/alignment.json now? [Y/n] "
    read -r dl_answer </dev/tty
    if [[ ! "$dl_answer" =~ ^[Nn]$ ]]; then
        rm -f "$DOWNLOADS_JSON"
        echo "  Deleted."
    else
        echo "  [WARN] Keeping existing file — you may need to move the saved"
        echo "         alignment.json manually if the browser renames it."
    fi
    echo ""
fi

echo "  Running blink_compare.sh..."

BLINK_WORK_DIR="$BLINK_DIR"
"$BLINK_SCRIPT" \
    -t "$ALIGN_TC" \
    -o "$COARSE_OFFSET" \
    -r 1 \
    -n "$BLINK_FRAMES" \
    -d "$BLINK_DIR" \
    -l "$LEFT_LABEL" \
    -L "$RIGHT_LABEL" \
    -j "$SESSION_DIR" \
    "$LEFT_FILE" \
    "$RIGHT_FILE"

echo ""
echo "  Opening blink comparator in browser..."
xdg-open "${BLINK_DIR}/index.html" 2>/dev/null &

echo ""
echo "  ┌─────────────────────────────────────────────────────┐"
echo "  │  In the browser:                                    │"
echo "  │  1. Switch to DIFF mode (D key)                     │"
echo "  │  2. Nudge with < and > until the diff is darkest    │"
echo "  │  3. Click 'Save Offset' to write alignment.json     │"
echo "  │     (browser saves to ~/Downloads/alignment.json)   │"
echo "  │  4. Return here and press Enter to continue         │"
echo "  └─────────────────────────────────────────────────────┘"
echo ""
printf "  Press Enter when you have saved the offset in the browser..."
read -r </dev/tty

# Poll for alignment.json using check_alignment_json() defined above
POLL_COUNT=0
while ! check_alignment_json && (( POLL_COUNT < 30 )); do
    sleep 1
    POLL_COUNT=$(( POLL_COUNT + 1 ))
done

if [[ ! -f "$ALIGNMENT_JSON" ]]; then
    echo ""
    echo "  [WARN] alignment.json not found after waiting."
    echo "  Options:"
    echo "    r — retry (wait another 30 seconds)"
    echo "    m — enter confirmed offset manually"
    echo "    q — quit"
    printf "  Choice [r/m/q]: "
    read -r choice </dev/tty
    case "$choice" in
        r|R)
            POLL_COUNT=0
            while ! check_alignment_json && (( POLL_COUNT < 30 )); do
                sleep 1
                POLL_COUNT=$(( POLL_COUNT + 1 ))
            done
            ;;
        m|M)
            manual_off=$(read_offset "  Enter confirmed offset (seconds): ") || {
                echo "  [ERROR] No offset given; alignment not recorded." >&2
                exit 1
            }
            python3 -c '
import json, sys
offset, left_label, right_label, aligned_at, out = sys.argv[1:6]
d = {"offset": float(offset), "left_label": left_label,
     "right_label": right_label, "aligned_at": aligned_at}
with open(out, "w") as handle:
    json.dump(d, handle, indent=2)
' "$manual_off" "$LEFT_LABEL" "$RIGHT_LABEL" "$ALIGN_TC" "$ALIGNMENT_JSON"
            ;;
        q|Q) echo "  Quitting."; exit 0 ;;
    esac
fi

if [[ ! -f "$ALIGNMENT_JSON" ]]; then
    echo "[ERROR] alignment.json still not found. Cannot proceed to playback."
    exit 1
fi

CONFIRMED_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGNMENT_JSON}")
discard_blink_dir

CONFIRMED_TC=$(format_tc "$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${CONFIRMED_OFFSET}")")
CONFIRMED_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${CONFIRMED_OFFSET}" "${RIGHT_FPS_DECIMAL}")

echo ""
echo "  ┌─────────────────────────────────────────┐"
echo "  │  Confirmed offset : ${CONFIRMED_OFFSET}s"
echo "  │  (~${CONFIRMED_FRAMES} frames at ${RIGHT_FPS_DECIMAL}fps)"
echo "  │  Saved to: $ALIGNMENT_JSON"
echo "  └─────────────────────────────────────────┘"
echo ""
echo "  Proceed to synchronized playback?"
echo "    y       — yes, start from beginning"
echo "    TIME    — yes, start at TIME in left file (e.g. 45:00)"
echo "    q       — quit (alignment saved, resume later with --resume)"
printf "  Choice [y/TIME/q]: "
read -r choice </dev/tty

case "$choice" in
    y|Y)
        START_TIME="0"
        START_TIME_COMMITTED=true
        ;;
    q|Q)
        echo ""
        echo "  Alignment saved. Resume later with:"
        echo "  dual_compare.sh --resume $SESSION_DIR \\"
        echo "    --start TIME \\"
        echo "    \"$LEFT_FILE\" \"$RIGHT_FILE\""
        exit 0
        ;;
    *)
        START_TIME=$(parse_time "$choice") || {
            echo "[ERROR] Could not parse time: $choice"
            exit 1
        }
        START_TIME_COMMITTED=true
        ;;
esac

fi  # SKIP_TO_PLAYBACK == false (Phase 2)

fi  # SKIP_TO_PLAYBACK == false (outer: Phases 1+2)

# ==============================================================================
# PHASE 3 — Synchronized side-by-side playback
# ==============================================================================
echo ""
echo "============================================="
echo "  Phase 3: Synchronized playback"
echo "============================================="
echo ""
if [[ -z "$NO_DEINTERLACE" ]]; then
    if [[ -n "$LEFT_VF" ]]; then
        echo "  [Deinterlace] Left  : interlaced — field-rate bwdif applied (${LEFT_VF})"
    else
        echo "  [Deinterlace] Left  : progressive — no filter"
    fi
    if [[ -n "$RIGHT_VF" ]]; then
        echo "  [Deinterlace] Right : interlaced — field-rate bwdif applied (${RIGHT_VF})"
    else
        echo "  [Deinterlace] Right : progressive — no filter"
    fi
else
    echo "  [Deinterlace] Disabled (--no-deinterlace)"
fi
# --diff plays both inputs in one mpv with its own preroll; these apply to
# the two side-by-side windows.
if [[ -z "$DIFF_MODE" && -n "$LEFT_SEEK_PREROLL" ]]; then
    echo "  [Seek] Left  : no frame index — ${LEFT_SEEK_PREROLL}s demuxer preroll for exact seeks"
fi
if [[ -z "$DIFF_MODE" && -n "$RIGHT_SEEK_PREROLL" ]]; then
    echo "  [Seek] Right : no frame index — ${RIGHT_SEEK_PREROLL}s demuxer preroll for exact seeks"
fi
# Read confirmed offset if coming via resume path
if [[ -z "${CONFIRMED_OFFSET:-}" ]]; then
    CONFIRMED_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGNMENT_JSON}")
fi

# ------------------------------------------------------------------------------
# Resume prompt — check for saved position in session directory.
# RESUME_JSON is set before the resume-mode block above; RESUMED_FROM_JSON
# tracks whether resume.json actually provided the start time (for the
# realign offer below).
# ------------------------------------------------------------------------------
RESUMED_FROM_JSON=false

if [[ -f "$RESUME_JSON" && "$START_TIME" == "0" && "$START_TIME_COMMITTED" != true ]]; then
    RESUME_TC=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('position_tc', ''))
" "${RESUME_JSON}" 2>/dev/null || true)
    if [[ -n "$RESUME_TC" ]]; then
        echo ""
        printf "  Resume from %s? [Y/n/hh:mm:ss] " "$RESUME_TC"
        read -r resume_answer </dev/tty
        if [[ "$resume_answer" =~ ^[Nn]$ ]]; then
            printf "  Start time (hh:mm:ss or mm:ss, blank=beginning): "
            read -r manual_time </dev/tty
            if [[ -n "$manual_time" ]]; then
                START_TIME=$(parse_time "$manual_time") || {
                    echo "[ERROR] Could not parse time: $manual_time"
                    exit 1
                }
            else
                START_TIME="0"
            fi
            # An explicit answer must override both resume.json and the
            # diff-mode position saved separately in diff_resume.json.
            START_TIME_COMMITTED=true
        elif [[ -n "$resume_answer" && ! "$resume_answer" =~ ^[Yy]$ ]]; then
            # User typed a time directly instead of Y/N
            START_TIME=$(parse_time "$resume_answer") || {
                echo "[ERROR] Could not parse time: $resume_answer"
                exit 1
            }
            START_TIME_COMMITTED=true
        else
            START_TIME="$RESUME_TC"
            RESUMED_FROM_JSON=true
        fi
    fi
fi

# Offer blink realign if resume.json provided the start time (either via
# --resume or auto-detected), and the resume position is far enough from the
# nearest calibration point to warrant re-checking alignment.
if [[ ( -n "$RESUME_DIR" || "$RESUMED_FROM_JSON" == true ) \
      && -n "$BLINK_SCRIPT" && -x "$BLINK_SCRIPT" \
      && "$REALIGN_THRESHOLD" -gt 0 && "$START_TIME" != "0" \
      && -z "$ALIGNED" \
      && "${CONFIRMED_OFFSET:-1}" != "0" ]]; then
    RESUME_SECS=$(python3 -c "
import re, sys
t = sys.argv[1]
parts = [float(x) for x in re.split('[:,]', t)]
if len(parts)==3: print(parts[0]*3600+parts[1]*60+parts[2])
elif len(parts)==2: print(parts[0]*60+parts[1])
else: print(parts[0])
" "${START_TIME}" 2>/dev/null || echo "0")
    DRIFT_MINS=$(python3 -c "
import sys
print(float(sys.argv[1]) / 60)
" "$(DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" python3 "$OFFSET_HELPER" nearest "$ALIGNMENT_JSON" "$RESUME_SECS")" 2>/dev/null || echo "0")
    NEEDS_REALIGN=$(python3 -c "
import sys
print('yes' if float(sys.argv[1]) >= float(sys.argv[2]) else 'no')
" "${DRIFT_MINS}" "${REALIGN_THRESHOLD}" 2>/dev/null || echo "no")
    if [[ "$NEEDS_REALIGN" == "yes" ]]; then
        echo ""
        printf "  Nearest saved calibration is %.1f minutes from the resume point. Run blink comparator to realign? [Y/n] " "$DRIFT_MINS"
        read -r realign_answer </dev/tty
        if [[ ! "$realign_answer" =~ ^[Nn]$ ]]; then
            echo ""
            echo "  Running blink comparator at resume position..."
            BLINK_OUT_DIR="${SESSION_DIR}/align_$(echo "$START_TIME" | tr ':.' '_')"
            # Check for stale alignment.json in ~/Downloads/ before launching
            # blink comparator — browser will save as alignment(1).json if one
            # already exists there, which the script won't find.
            if [[ -f "${HOME}/Downloads/alignment.json" ]]; then
                echo ""
                echo "  [WARN] ~/Downloads/alignment.json already exists."
                echo "         If not deleted, the browser will save the new one as alignment(1).json"
                echo "         and the script won't find it."
                printf "  Delete the stale ~/Downloads/alignment.json? [Y/n] "
                read -r stale_answer </dev/tty
                if [[ ! "$stale_answer" =~ ^[Nn]$ ]]; then
                    rm "${HOME}/Downloads/alignment.json"
                    echo "  Deleted stale ~/Downloads/alignment.json"
                else
                    echo "  [WARN] Keeping stale file. After Save Offset, manually move"
                    echo "         ~/Downloads/alignment(1).json to $ALIGNMENT_JSON"
                fi
            fi
            # Seed the comparator with the drift model's offset at the resume
            # position rather than the scalar, which is only the last save.
            BLINK_SEED_OFFSET=$(DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" python3 "$OFFSET_HELPER" \
                model "$ALIGNMENT_JSON" "$CONFIRMED_OFFSET" "$RESUME_SECS")
            BLINK_WORK_DIR="$BLINK_OUT_DIR"
            "$BLINK_SCRIPT" \
                -t "$START_TIME" \
                -o "$BLINK_SEED_OFFSET" \
                -r 1 -n 60 \
                -d "$BLINK_OUT_DIR" \
                -l "$LEFT_LABEL" -L "$RIGHT_LABEL" \
                -j "$SESSION_DIR" \
                "$LEFT_FILE" "$RIGHT_FILE"
            echo ""
            echo "  Opening blink comparator in browser..."
            xdg-open "${BLINK_OUT_DIR}/index.html" 2>/dev/null &
            echo ""
            echo "  Fine-tune alignment, click Save Offset, then press Enter..."
            read -r </dev/tty
            # Pick up updated alignment.json from ~/Downloads/ only if it is
            # newer than the existing session file — avoids picking up stale
            # files left from previous sessions.
            DOWNLOADS_JSON="${HOME}/Downloads/alignment.json"
            if [[ -f "$DOWNLOADS_JSON" ]]; then
                if [[ "$DOWNLOADS_JSON" -nt "$ALIGNMENT_JSON" ]]; then
                    mv "$DOWNLOADS_JSON" "$ALIGNMENT_JSON"
                    echo "  Moved updated alignment.json from ~/Downloads/"
                else
                    echo "  [WARN] ~/Downloads/alignment.json is older than session file — ignoring."
                    echo "         If you just saved it, click Save Offset again and press Enter."
                    read -r </dev/tty
                    if [[ -f "$DOWNLOADS_JSON" && "$DOWNLOADS_JSON" -nt "$ALIGNMENT_JSON" ]]; then
                        mv "$DOWNLOADS_JSON" "$ALIGNMENT_JSON"
                        echo "  Moved updated alignment.json from ~/Downloads/"
                    fi
                fi
            fi
            # Re-read the updated offset
            CONFIRMED_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGNMENT_JSON}")
            echo "  Updated offset: ${CONFIRMED_OFFSET}s"
            discard_blink_dir
        fi
    fi
fi

START_SECS=$(parse_time "$START_TIME")

# Use START_SECS on whichever file has the earlier matching-event timestamp,
# then seek farther into the other file by the timeline difference.  Both
# views consequently begin on the same tape content.
#
# START_OFFSET = left_event_time - right_event_time at the start position,
# from the drift model over alignment.json's offset_points (see
# OFFSET_HELPER); with no points it is the scalar CONFIRMED_OFFSET.
# START_SECS is on the unadjusted view's timeline rather than the left's;
# evaluating the model there errs by slope*offset, sub-millisecond at
# these drift rates.
#   Positive: event is later on LEFT  → left starts at START_SECS + offset
#                                        right starts at START_SECS
#   Negative: event is later on RIGHT → left starts at START_SECS
#                                        right starts at START_SECS + |offset|
START_OFFSET=$(DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" python3 "$OFFSET_HELPER" \
    model "$ALIGNMENT_JSON" "$CONFIRMED_OFFSET" "$START_SECS")
# Calibration points for the Lua drift model, "leftsecs:offset;...";
# empty when alignment.json has none, and the Lua then holds START_OFFSET.
OFFSET_POINTS_FLAT=$(DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" python3 "$OFFSET_HELPER" \
    flat "$ALIGNMENT_JSON")
ABS_OFFSET=$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${START_OFFSET}")

if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 0 else 1)' "${START_OFFSET}"; then
    # The same event has a later timestamp in the left file, so seek farther
    # into the left timeline to show the same content in both views.
    LEFT_START=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 3))' "${START_SECS}" "${ABS_OFFSET}")
    RIGHT_START="$START_SECS"
    REFERENCE_SIDE="RIGHT"
else
    # The same event has a later timestamp in the right file, so seek farther
    # into the right timeline to show the same content in both views.
    LEFT_START="$START_SECS"
    RIGHT_START=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 3))' "${START_SECS}" "${ABS_OFFSET}")
    REFERENCE_SIDE="LEFT"
fi

LEFT_START_TC=$(format_tc "$LEFT_START")
RIGHT_START_TC=$(format_tc "$RIGHT_START")

echo ""
echo "  Left  [$LEFT_LABEL]  starts at : ${LEFT_START_TC}"
echo "  Right [$RIGHT_LABEL] starts at : ${RIGHT_START_TC}"
if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) != 0 else 1)' "${START_OFFSET}" 2>/dev/null; then
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) > 0 else 1)' "${START_OFFSET}"; then
        OFFSET_DESC="same event is ${ABS_OFFSET}s later on the LEFT timeline"
    else
        OFFSET_DESC="same event is ${ABS_OFFSET}s later on the RIGHT timeline"
    fi
else
    OFFSET_DESC="no offset — both start at same position"
    REFERENCE_SIDE="either"
fi
OFFSET_POINT_COUNT=$(( $(printf '%s' "$OFFSET_POINTS_FLAT" | tr -cd ';' | wc -c) + ( ${#OFFSET_POINTS_FLAT} > 0 ) ))
echo "  Offset: ${START_OFFSET}s  (${OFFSET_DESC})"
if (( OFFSET_POINT_COUNT > 1 )); then
    echo "  Drift model: ${OFFSET_POINT_COUNT} calibration points in alignment.json (scalar offset ${CONFIRMED_OFFSET}s)"
fi
echo ""
echo "  Controls (click either window for keyboard focus):"
echo ""
echo "  Playback:"
echo "    Space       Pause / resume both"
echo "    Left/Right  Seek back / forward 5 seconds in both"
echo "    Down/Up     Seek back / forward 1 minute in both"
echo "    PgDn/PgUp          Seek back / forward 5 minutes in both"
echo "    Shift+PgDn/PgUp  Seek back / forward 10 minutes in both"
echo "    , / .       Step one frame back / forward in both"
echo "    z / x       Nudge right view ±1 frame — fine alignment"
echo "    Z / X       Seek right view ±2 seconds — coarse alignment (crosses GOP)"
echo "                (live only, until saved with S)"
echo "    S           Save the live offset into alignment.json at this position"
echo "                (pause first; seeks then follow the updated drift model)"
echo "    =           Re-sync right view to the drift model here, discarding nudges"
echo "    t           Toggle half speed (0.5x) / normal on both"
echo ""
echo "  Audio:"
echo "    a           Mute / unmute this window only"
echo "    m           Mute both simultaneously"
echo "    M           Unmute both simultaneously"
echo "    Left video  → left ear (full mono mix of both channels)"
echo "    Right video → right ear (full mono mix of both channels)"
echo "    Tip: to swap left/right, reverse the order of input files"
echo ""
echo "  Navigation:"
echo "    q           Quit both windows"
echo "    Ctrl+C      (in terminal) Kill both windows"
echo ""
if [[ -n "$NO_SAVE" ]]; then
    echo "  --no-save: playback state is discarded when this run ends."
elif [[ -n "$SESSION_TEMP" ]]; then
    echo "  Position tracked for this run; saving at exit enables resume on the next launch."
else
    echo "  Position saved to ${RESUME_JSON} every 60s — resume prompt on next launch"
fi
echo ""

# Get screen dimensions and top-left origin for window placement.
# If --screen NAME was given, use that xrandr output; otherwise use the primary.
# xrandr output lines look like:
#   DP-2 connected 1920x1080+3840+0 (normal left inverted right x axis y axis)
# We capture WxH and the +X+Y origin so both mpv windows land on the right monitor.
read -r SCREEN_W SCREEN_H SCREEN_X SCREEN_Y < <(python3 - "$DISPLAY_SCREEN" << 'PYEOF'
import subprocess, re, sys

target = sys.argv[1] if len(sys.argv) > 1 else ''  # empty -> use primary

try:
    out = subprocess.check_output(['xrandr'], text=True)
except Exception:
    print('3840 2160 0 0')
    sys.exit()

primary_result = None
target_result  = None

for line in out.split('\n'):
    if ' connected' not in line:
        continue
    # Match geometry: WxH+X+Y (present when a mode is active)
    m = re.search(r'(\d+)x(\d+)\+(\d+)\+(\d+)', line)
    if not m:
        continue
    w, h, x, y = m.group(1), m.group(2), m.group(3), m.group(4)
    name = line.split()[0]
    if target and name == target:
        target_result = (w, h, x, y)
        break                          # exact match — stop searching
    if 'primary' in line and primary_result is None:
        primary_result = (w, h, x, y)
    if primary_result is None:         # first connected output as fallback
        primary_result = (w, h, x, y)

if target and target_result is None:
    print(f'Warning: --screen {target} not found in xrandr output; using primary',
          file=sys.stderr)

result = target_result or primary_result or ('3840', '2160', '0', '0')
print(*result)
PYEOF
)

# Each window gets half the screen width, full height minus taskbar
WIN_W=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(int(num(sys.argv[1])) // 2)' "${SCREEN_W}")
WIN_H=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(int(num(sys.argv[1])) - 60)' "${SCREEN_H}")  # leave room for taskbar
# Absolute X positions on the target screen
LEFT_X="$SCREEN_X"
RIGHT_X=$(python3 -c "
import sys
print(int(sys.argv[1]) + int(sys.argv[2]))" "${SCREEN_X}" "${WIN_W}")

# A Wayland compositor places every window itself and ignores the position
# in --geometry. When an X display is also present (XWayland), mpv starts
# without WAYLAND_DISPLAY, so it opens X11 windows, which GNOME places where
# --geometry asks. env execs mpv, so $! is still mpv's own process.
MPV_PLACED=(mpv)
if [[ -n "${WAYLAND_DISPLAY:-}" && -n "${DISPLAY:-}" ]]; then
    MPV_PLACED=(env -u WAYLAND_DISPLAY mpv)
fi

echo "  Screen: ${SCREEN_W}x${SCREEN_H} at +${SCREEN_X}+${SCREEN_Y}${DISPLAY_SCREEN:+ ($DISPLAY_SCREEN)}"
echo "  Each window: ${WIN_W}x${WIN_H}"
if [[ -n "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
    echo "  Windows: placed by the desktop; a Wayland session without XWayland gives no way to position them"
fi
echo ""

# ==============================================================================
# DIFF MODE — single full-screen mpv window: side-by-side and diff blend
# ==============================================================================
# Two views cycled with Tab:
#   side  — synchronized LEFT | RIGHT panes (initial view)
#   diff  — real-time blend difference
#
# Both views share the same playback position. View switches and nudges both
# re-launch mpv (mpv cannot change --lavfi-complex at runtime), preserving
# position via the diff_resume.json file. Both sources remain visible in the
# side-by-side view, so alignment nudges are meaningful in either view.
#
# mpv's --lavfi-complex uses vid1/vid2 (1-indexed, not [0:v]/[1:v]):
#   vid1 = LEFT_FILE (main input)
#   vid2 = RIGHT_FILE (--external-file)
# The output pad must be named [vo].
# ==============================================================================
if [[ -n "$DIFF_MODE" ]]; then

    # Validate blend mode
    case "$BLEND_MODE" in
        grainextract|difference) ;;
        *)
            echo "[ERROR] Unknown --blend-mode '$BLEND_MODE'."
            echo "        Valid options: grainextract  difference"
            exit 1
            ;;
    esac

    # Detect resolution of both inputs — blend requires matching dimensions,
    # so left is scaled to match right when they differ (see the diff-view
    # filter construction below).
    LEFT_W=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width -of default=noprint_wrappers=1:nokey=1 \
        "$LEFT_FILE" 2>/dev/null || echo "0")
    LEFT_H=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=height -of default=noprint_wrappers=1:nokey=1 \
        "$LEFT_FILE" 2>/dev/null || echo "0")
    RIGHT_W=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width -of default=noprint_wrappers=1:nokey=1 \
        "$RIGHT_FILE" 2>/dev/null || echo "0")
    RIGHT_H=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=height -of default=noprint_wrappers=1:nokey=1 \
        "$RIGHT_FILE" 2>/dev/null || echo "0")

    # Full-screen: one window, full width
    DIFF_WIN_W="$SCREEN_W"
    DIFF_WIN_H=$(python3 -c "
import sys
print(int(sys.argv[1]) - 60)" "${SCREEN_H}")

    # Offset accumulator: starts at CONFIRMED_OFFSET from alignment.json.
    # Positive = right stream is delayed relative to left.
    DIFF_NUDGE=0  # accumulated nudge on top of RIGHT_START; starts at 0

    # Action file: Lua writes an action string here before quitting mpv so the
    # shell wrapper knows what to do next. Actions:
    #   NUDGE:N       — nudge right stream by N frames, then re-launch same view
    #   VIEW:name     — switch to named view (right/left/diff)
    #   (empty)       — clean quit
    DIFF_ACTION_FILE=$(mktemp "${TMPDIR:-/tmp}/diff_action_XXXXXX")
    DIFF_RESUME_FILE="${SESSION_DIR}/diff_resume.json"
    DIFF_DEBUG_LOG="${SESSION_DIR}/diff_debug.log"
    if [[ -n "$DEBUG_MODE" ]]; then
        printf '\n=== diff debug session %s ===\n' "$(date --iso-8601=seconds)" >> "$DIFF_DEBUG_LOG"
        echo "  Debug log: $DIFF_DEBUG_LOG"
    fi

    # diff_resume.json carries the position from one mpv launch to the next
    # within this run (Tab/nudge relaunches), measured from LEFT_START/
    # RIGHT_START.  The run's start is already in those, so one left by an
    # earlier run would be added on top of it; it is cleared here, and where
    # the run stopped is kept in resume.json when it ends.
    rm -f "$DIFF_RESUME_FILE"

    LUA_SCRIPT=$(mktemp "${TMPDIR:-/tmp}/dual_diff_XXXXXX.lua")

    # Start with both sources visible; Tab switches to the difference image.
    DIFF_VIEW="side"

    cat > "$LUA_SCRIPT" << 'DIFFLUAEOF'
-- dual_diff.lua
-- Handles side/diff switching, seek, nudge, help, and quit.
-- Communicates back to the shell wrapper via DIFF_ACTION_FILE.

local action_file    = os.getenv("DIFF_ACTION_FILE")  or ""
local resume_file    = os.getenv("DIFF_RESUME_FILE")  or ""
local current_view   = os.getenv("DIFF_VIEW")         or "side"
local diff_offset    = os.getenv("DIFF_OFFSET_LABEL") or "0"
local left_label     = os.getenv("DIFF_LEFT_LABEL")   or "LEFT"
local right_label    = os.getenv("DIFF_RIGHT_LABEL")  or "RIGHT"
local left_seek_base = tonumber(os.getenv("DIFF_LEFT_SEEK_BASE") or "0")
local debug_log      = os.getenv("DIFF_DEBUG_LOG")     or ""
local help_visible   = true
local navigation_since_load = false
-- The property disappears when mpv unloads the file (window close/shutdown).
-- Keep the most recent observation, including zero, for the final save.
local last_pos = nil
mp.observe_property("time-pos", "number", function(_, pos)
    if pos and pos >= 0 then last_pos = pos end
end)
local function current_pos()
    return mp.get_property_number("time-pos") or last_pos
end

local function debug_state(event, detail)
    if debug_log == "" then return end
    local f = io.open(debug_log, "a")
    if not f then return end
    local function num(name)
        local value = mp.get_property_number(name)
        return value and string.format("%.9f", value) or "nil"
    end
    f:write(string.format(
        "%s lua event=%s view=%s detail=%s pause=%s time_pos=%s video_pts=%s frame=%s seek_base=%.9f offset=%s\n",
        os.date("!%Y-%m-%dT%H:%M:%SZ"), event, current_view,
        tostring(detail or ""), tostring(mp.get_property_bool("pause")),
        num("time-pos"), num("video-pts"), num("estimated-frame-number"),
        left_seek_base, diff_offset))
    f:close()
end

local view_cycle = { side = "diff", diff = "side" }
local view_names = { side = "SIDE BY SIDE", diff = "DIFF" }

local function help_text()
    local vl = view_names[current_view] or current_view
    local first
    if current_view == "diff" then
        first = string.format("[%s]  %s vs %s  |  offset: %ss\n", vl, left_label, right_label, diff_offset)
    else
        first = string.format("[%s]  LEFT: %s  |  RIGHT: %s  |  offset: %ss\n",
            vl, left_label, right_label, diff_offset)
    end
    return first ..
        "----------------------------------\n" ..
        "Tab       Switch view\n" ..
        "Space     Pause / resume\n" ..
        "Left/Right   Seek -/+5 seconds\n" ..
        "Down/Up      Seek -/+1 minute\n" ..
        "PgDn/PgUp          Seek -/+5 minutes\n" ..
        "Shift+PgDn/PgUp  Seek -/+10 minutes\n" ..
        ", / .     Step one frame\n" ..
        "z / x     Nudge right +/-1 frame (relaunches paused)\n" ..
        "Z / X     Nudge right +/-2 seconds (relaunches paused)\n" ..
        "h         Toggle this help\n" ..
        "q         Quit"
end

local function show_help() mp.osd_message(help_text(), 99999); help_visible = true end
local function hide_help() mp.osd_message("", 0); help_visible = false end
local function toggle_help() if help_visible then hide_help() else show_help() end end

local function save_resume(pos)
    -- Position zero is a valid nudge/relaunch anchor. The shell-side nudge
    -- handler reads this file immediately after mpv quits; suppressing the
    -- write at startup made the first nudge crash with FileNotFoundError.
    if resume_file == "" or not pos then return end
    -- pos is the current view's master timeline; left_seek_base
    -- (DIFF_SEEK_BASE) converts it to the shared content position
    -- (right-file content time, 0 = first content frame).
    -- This is a displacement from the launch start, so backward seeks must
    -- remain negative until the shell adds START_SECS on the reference timeline.
    local content_pos = pos - left_seek_base
    local h = math.floor(content_pos / 3600)
    local m = math.floor((content_pos % 3600) / 60)
    local s = content_pos % 60
    local f = io.open(resume_file, "w")
    if f then
        f:write(string.format('{"position_secs":%.6f,"position_tc":"%02d:%02d:%09.6f"}\n',
            content_pos, h, m, s))
        f:close()
    end
end

local function write_action(action)
    debug_state("action-before-save", action)
    save_resume(current_pos())
    debug_state("action-after-save", action)
    if action_file ~= "" then
        local f = io.open(action_file, "w")
        if f then f:write(action); f:close() end
    end
    mp.commandv("quit")
end

mp.register_event("file-loaded", function()
    show_help()
    mp.add_timeout(0.25, function() debug_state("file-loaded-settled", "") end)
end)
mp.register_event("shutdown", function()
    debug_state("shutdown", "")
    save_resume(current_pos())
end)
mp.add_periodic_timer(60, function() save_resume(current_pos()) end)

-- Navigation (all views)
-- Relative seek.  In the diff view every seek forces the left leg to
-- re-decode EFFECTIVE_OFFSET seconds of video before the first blended
-- frame can exist (mpv seeks both demuxers to the same target, but the
-- setpts-shifted left stream needs frames from target+offset), so the
-- picture freezes for a moment after each press.  Announce the seek so
-- it doesn't look dropped — double-pressing queues seeks and overshoots.
local function rel_seek(secs)
    navigation_since_load = true
    mp.commandv("seek", tostring(secs), "relative+exact")
    mp.osd_message(string.format("seek %+ds — re-aligning streams…", secs), 2)
end
mp.add_forced_key_binding("SPACE", "diff-pause", function()
    navigation_since_load = true
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
end)
mp.add_forced_key_binding("LEFT",   "diff-seek-b5",    function() rel_seek(-5)   end)
mp.add_forced_key_binding("RIGHT",  "diff-seek-f5",    function() rel_seek(5)    end)
mp.add_forced_key_binding("DOWN",   "diff-seek-b60",   function() rel_seek(-60)  end)
mp.add_forced_key_binding("UP",     "diff-seek-f60",   function() rel_seek(60)   end)
mp.add_forced_key_binding("PGDWN",  "diff-seek-b300",  function() rel_seek(-300) end)
mp.add_forced_key_binding("PGUP",   "diff-seek-f300",  function() rel_seek(300)  end)
mp.add_forced_key_binding("Shift+PGDWN", "diff-seek-b600", function() rel_seek(-600) end)
mp.add_forced_key_binding("Shift+PGUP",  "diff-seek-f600", function() rel_seek(600)  end)
mp.add_forced_key_binding(",", "diff-frame-back", function()
    navigation_since_load = true
    mp.commandv("frame-back-step")
end)
mp.add_forced_key_binding(".", "diff-frame-fwd", function()
    navigation_since_load = true
    mp.commandv("frame-step")
end)

-- View switch and help (all views)
mp.add_forced_key_binding("TAB", "diff-switch-view", function()
    write_action("VIEW:" .. (view_cycle[current_view] or "side"))
end)
mp.add_forced_key_binding("h", "diff-help", toggle_help)

-- Nudge is meaningful in both views because both sources are visible.
local function nudge_action(frames)
    write_action("NUDGE:" .. tostring(frames) .. ":" ..
        (navigation_since_load and "1" or "0"))
end
mp.add_forced_key_binding("z", "diff-nudge-b1", function() nudge_action(-1) end)
mp.add_forced_key_binding("x", "diff-nudge-f1", function() nudge_action(1) end)
mp.add_forced_key_binding("Z", "diff-nudge-b2s", function()
    local fps = mp.get_property_number("estimated-vf-fps") or 59.94
    nudge_action(-math.floor(2 * fps))
end)
mp.add_forced_key_binding("X", "diff-nudge-f2s", function()
    local fps = mp.get_property_number("estimated-vf-fps") or 59.94
    nudge_action(math.floor(2 * fps))
end)

-- Quit
mp.add_forced_key_binding("q", "diff-quit", function()
    save_resume(current_pos())
    mp.commandv("quit")
end)
DIFFLUAEOF

    echo "============================================="
    echo "  DIFF MODE  (blend: $BLEND_MODE)"
    echo "============================================="
    echo ""
    echo "  Left  : $LEFT_LABEL"
    echo "  Right : $RIGHT_LABEL"
    echo ""
    echo "  Initial view: SIDE BY SIDE (LEFT | RIGHT)"
    echo "  Tab toggles:  side-by-side ↔ diff"
    echo ""
    echo "  Controls:"
    echo "    Tab         Switch view"
    echo "    Space       Pause / resume"
    echo "    Left/Right  Seek ±5 seconds"
    echo "    Down/Up     Seek ±1 minute"
    echo "    PgDn/PgUp          Seek ±5 minutes"
    echo "    Shift+PgDn/PgUp  Seek ±10 minutes"
    echo "    , / .       Step one frame"
    echo "    z / x       Nudge right ±1 frame; relaunch paused"
    echo "    Z / X       Nudge right ±2 seconds; relaunch paused"
    echo "    h           Toggle on-screen help"
    echo "    q           Quit"
    echo ""
    echo "  Alignment: left offset ${LEFT_START}s, right offset ${RIGHT_START}s"
    echo ""

    # Nudge accumulates adjustments to LEFT_START (the left stream's setpts offset).
    # Starts at 0 — base alignment already encoded in LEFT_START/RIGHT_START.
    DIFF_NUDGE=0
    DIFF_NUDGE_FRAMES=0
    DIFF_CONTENT_ANCHOR=""
    # A nudge quits and relaunches mpv because lavfi-complex cannot be changed
    # in place. The replacement instance must open paused: otherwise playback
    # advances during the relaunch and makes a one-frame adjustment look like
    # a multi-second jump.
    NEXT_LAUNCH_PAUSED=""

    # Square-pixel width used for each side-by-side pane. Respect an explicit
    # W:H override; otherwise derive display width from each frame's SAR.
    if [[ -n "$VIDEO_ASPECT" ]]; then
        SIDE_ASPECT_W="${VIDEO_ASPECT%%:*}"
        SIDE_ASPECT_H="${VIDEO_ASPECT##*:}"
        SIDE_WIDTH_EXPR="trunc(ih*${SIDE_ASPECT_W}/${SIDE_ASPECT_H}/2)*2"
    else
        SIDE_WIDTH_EXPR="trunc(iw*sar/2)*2"
    fi

    # Main loop: re-launch mpv after each action until user quits. Both views
    # use the same two-input alignment math; only the final presentation filter
    # changes between hstack and blend.
    # Position is always tracked in RIGHT-FILE timeline (content time, starts at 0).
    while true; do
        > "$DIFF_ACTION_FILE"

        # Current right-file content position (starts at 0 = first content frame)
        if [[ -f "$DIFF_RESUME_FILE" ]]; then
            RESUME_POS=$(python3 -c "
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print(round(d.get('position_secs', 0), 6))
except:
    print(0)
" "${DIFF_RESUME_FILE}")
        else
            RESUME_POS=0
        fi

        # Current left-file position and right-file position
        LEFT_POS=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]) + float(sys.argv[3]), 6))' "${LEFT_START}" "${RESUME_POS}" "${DIFF_NUDGE}")
        RIGHT_POS=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))' "${RIGHT_START}" "${RESUME_POS}")

        case "$DIFF_VIEW" in
            side)
                # Align both inputs exactly as in the diff view, convert each
                # anamorphic frame to square-pixel display dimensions, then
                # stack LEFT | RIGHT. Keeping both sources in one graph avoids
                # the ambiguity and limited usefulness of separate views.
                EFFECTIVE_OFFSET=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]) + float(sys.argv[3]), 6))' "${LEFT_START}" "${RIGHT_START}" "${DIFF_NUDGE}")
                LEFT_OUT="vid1"
                RIGHT_OUT="vid2"
                LAVFI_PARTS=""
                if [[ -n "$LEFT_VF" ]]; then
                    LAVFI_PARTS="${LAVFI_PARTS}[vid1]${LEFT_VF}[ldv];"
                    LEFT_OUT="ldv"
                fi
                if [[ -n "$RIGHT_VF" ]]; then
                    LAVFI_PARTS="${LAVFI_PARTS}[vid2]${RIGHT_VF}[rdv];"
                    RIGHT_OUT="rdv"
                fi
                LAVFI_PARTS="${LAVFI_PARTS}[${LEFT_OUT}]scale=${RIGHT_W}:${RIGHT_H}:flags=bicubic,format=yuv420p[lnorm];"
                LAVFI_PARTS="${LAVFI_PARTS}[${RIGHT_OUT}]scale=${RIGHT_W}:${RIGHT_H}:flags=bicubic,format=yuv420p[rnorm];"
                LAVFI_PARTS="${LAVFI_PARTS}[lnorm]setpts=PTS-($EFFECTIVE_OFFSET/TB)[lshifted];"
                # iw*sar converts stored pixels to their displayed width (for
                # NTSC DV, 720 * 8/9 = 640). setsar=1 prevents a later global
                # aspect override from squeezing the combined 1280x480 image.
                LAVFI_PARTS="${LAVFI_PARTS}[lshifted]scale=w='${SIDE_WIDTH_EXPR}':h=ih:flags=bicubic,setsar=1[lside];"
                LAVFI_PARTS="${LAVFI_PARTS}[rnorm]scale=w='${SIDE_WIDTH_EXPR}':h=ih:flags=bicubic,setsar=1[rside];"
                DIFF_LAVFI="${LAVFI_PARTS}[lside][rside]hstack=inputs=2[vo]"
                DIFF_TITLE="SIDE BY SIDE — LEFT: ${LEFT_LABEL}  |  RIGHT: ${RIGHT_LABEL}  (Tab=diff  h=help)"
                DIFF_MAIN="$LEFT_FILE"
                DIFF_EXT="$RIGHT_FILE"
                DIFF_SINGLE_VF=""
                DIFF_POS="$RIGHT_POS"
                DIFF_SEEK_BASE="$RIGHT_START"
                DIFF_VIDEO_ASPECT=""
                ;;
            diff)
                # Both files share the same player --start=RIGHT_POS timeline
                # (mpv seeks BOTH demuxers to the same file time).  Left
                # (vid1) is shifted inside the lavfi graph by
                # setpts=PTS-(EFFECTIVE_OFFSET/TB) so at player time T the
                # blend pairs left content T+EFFECTIVE_OFFSET with right
                # content T.  The shift must be the pure alignment delta
                # LEFT_START-RIGHT_START: both STARTs also carry the session
                # start time, which cancels here.  Using LEFT_START alone
                # over-shifted the left leg by START_TIME whenever the
                # session started anywhere but 00:00, blending two
                # different scenes in the diff while separately decoded views
                # appeared to start at the requested file positions.
                # Nudge adjusts EFFECTIVE_OFFSET and re-launches.
                EFFECTIVE_OFFSET=$(python3 -c 'import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]) + float(sys.argv[3]), 6))' "${LEFT_START}" "${RIGHT_START}" "${DIFF_NUDGE}")
                LEFT_OUT="vid1"
                RIGHT_OUT="vid2"
                LAVFI_PARTS=""
                if [[ -n "$LEFT_VF" ]]; then
                    LAVFI_PARTS="${LAVFI_PARTS}[vid1]${LEFT_VF}[ldv];"
                    LEFT_OUT="ldv"
                fi
                if [[ -n "$RIGHT_VF" ]]; then
                    LAVFI_PARTS="${LAVFI_PARTS}[vid2]${RIGHT_VF}[rdv];"
                    RIGHT_OUT="rdv"
                fi
                # Normalize both legs before blend even when their advertised
                # source dimensions match. mpv can briefly expose a 64x64
                # placeholder while an external stream initializes or
                # reconfigures after a seek. Fixed-size scale outputs prevent
                # that transient input from reconfiguring and terminating the
                # blend graph. Explicit yuv420p also makes conversion from a
                # DV yuv411p source deterministic on both sides.
                LAVFI_PARTS="${LAVFI_PARTS}[${LEFT_OUT}]scale=${RIGHT_W}:${RIGHT_H}:flags=bicubic,format=yuv420p[lnorm];"
                LAVFI_PARTS="${LAVFI_PARTS}[${RIGHT_OUT}]scale=${RIGHT_W}:${RIGHT_H}:flags=bicubic,format=yuv420p[rnorm];"
                LEFT_OUT="lnorm"
                RIGHT_OUT="rnorm"
                LAVFI_PARTS="${LAVFI_PARTS}[${LEFT_OUT}]setpts=PTS-($EFFECTIVE_OFFSET/TB)[lshifted];"
                LEFT_OUT="lshifted"
                # The difference operation must run in RGB. In YUV, equal U/V
                # samples subtract to zero, but neutral chroma is 128; the
                # resulting Y=0,U=0,V=0 picture is green instead of black.
                # RGB subtraction gives R=G=B=0 for equal pixels, as viewers
                # expect. grainextract intentionally remains in YUV, where its
                # 128 bias represents no difference as neutral middle gray.
                if [[ "$BLEND_MODE" == "difference" ]]; then
                    LAVFI_PARTS="${LAVFI_PARTS}[${LEFT_OUT}]format=gbrp[lblend];"
                    LAVFI_PARTS="${LAVFI_PARTS}[${RIGHT_OUT}]format=gbrp[rblend];"
                    LEFT_OUT="lblend"
                    RIGHT_OUT="rblend"
                fi
                # blend's first positional option is c0_mode (one plane only),
                # not all_mode, so apply the operation to every component.
                DIFF_LAVFI="${LAVFI_PARTS}[${LEFT_OUT}][${RIGHT_OUT}]blend=all_mode=${BLEND_MODE}[vo]"
                DIFF_TITLE="DIFF [${BLEND_MODE}] ${LEFT_LABEL} vs ${RIGHT_LABEL}  offset: ${EFFECTIVE_OFFSET}s  (Tab=switch  h=help)"
                DIFF_MAIN="$LEFT_FILE"
                DIFF_EXT="$RIGHT_FILE"
                DIFF_SINGLE_VF=""
                DIFF_POS="$RIGHT_POS"
                DIFF_SEEK_BASE="$RIGHT_START"
                DIFF_VIDEO_ASPECT="$VIDEO_ASPECT"
                ;;
        esac

        if [[ -n "$DEBUG_MODE" ]]; then
            printf '%s shell launch view=%s resume=%s left_pos=%s right_pos=%s mpv_start=%s seek_base=%s effective_offset=%s nudge_frames=%s nudge_secs=%s paused=%s\n' \
                "$(date --iso-8601=seconds)" "$DIFF_VIEW" "$RESUME_POS" \
                "$LEFT_POS" "$RIGHT_POS" "$DIFF_POS" "$DIFF_SEEK_BASE" \
                "${EFFECTIVE_OFFSET:-n/a}" "$DIFF_NUDGE_FRAMES" "$DIFF_NUDGE" \
                "${NEXT_LAUNCH_PAUSED:-no}" >> "$DIFF_DEBUG_LOG"
        fi

        # Give exact seeking enough decoded material to prime both inputs of
        # the setpts/blend graph. Without this demuxer preroll, restarting at
        # an exact target can expose whichever frame each decoder happens to
        # produce first, visibly losing alignment after Tab or a nudge.
        DIFF_HR_SEEK_OFFSET=$(python3 -c \
            "import sys; print(round(max(2.0, abs(float(sys.argv[1])) + 1.0), 6))" \
            "${EFFECTIVE_OFFSET:-0}")

        DIFF_ACTION_FILE="$DIFF_ACTION_FILE" \
        DIFF_RESUME_FILE="$DIFF_RESUME_FILE" \
        DIFF_DEBUG_LOG="${DEBUG_MODE:+$DIFF_DEBUG_LOG}" \
        DIFF_VIEW="$DIFF_VIEW" \
        DIFF_BLEND_MODE="$BLEND_MODE" \
        DIFF_OFFSET_LABEL="${EFFECTIVE_OFFSET:-0}" \
        DIFF_LEFT_LABEL="$LEFT_LABEL" \
        DIFF_RIGHT_LABEL="$RIGHT_LABEL" \
        DIFF_LEFT_SEEK_BASE="$DIFF_SEEK_BASE" \
        "${MPV_PLACED[@]}" \
            ${SOFTWARE_RENDER:+--vo=x11} \
            --title="$DIFF_TITLE" \
            --geometry="${DIFF_WIN_W}x${DIFF_WIN_H}+${SCREEN_X}+${SCREEN_Y}" \
            --start="$DIFF_POS" \
            --hr-seek=yes \
            --hr-seek-demuxer-offset="$DIFF_HR_SEEK_OFFSET" \
            ${NEXT_LAUNCH_PAUSED:+--pause=yes} \
            --keep-open=yes \
            --osd-font-size=28 \
            --no-input-default-bindings \
            --osc=no \
            --input-conf=/dev/null \
            ${DIFF_SINGLE_VF:+--vf=$DIFF_SINGLE_VF} \
            ${DIFF_LAVFI:+--lavfi-complex="$DIFF_LAVFI"} \
            --script="$LUA_SCRIPT" \
            ${DIFF_VIDEO_ASPECT:+--video-aspect-override=$DIFF_VIDEO_ASPECT} \
            "$DIFF_MAIN" \
            ${DIFF_EXT:+--external-file="$DIFF_EXT"} &
        DIFF_PID=$!
        MPV_STATUS=0
        wait "$DIFF_PID" || MPV_STATUS=$?
        DIFF_PID=""
        (( MPV_STATUS == 0 )) || exit "$MPV_STATUS"

        # Pause applies to the launch that just ended. A subsequent nudge sets
        # it again for its own replacement instance; other relaunches retain
        # their normal behavior.
        NEXT_LAUNCH_PAUSED=""

        ACTION=$(cat "$DIFF_ACTION_FILE" 2>/dev/null || echo "")
        if [[ -n "$DEBUG_MODE" ]]; then
            printf '%s shell exit action=%s resume_json=%s\n' \
                "$(date --iso-8601=seconds)" "${ACTION:-QUIT}" \
                "$(tr -d '\n' < "$DIFF_RESUME_FILE" 2>/dev/null || echo missing)" \
                >> "$DIFF_DEBUG_LOG"
        fi
        if [[ -z "$ACTION" ]]; then
            break
        fi

        ACTION_TYPE="${ACTION%%:*}"
        ACTION_ARG="${ACTION#*:}"

        case "$ACTION_TYPE" in
            VIEW)
                DIFF_VIEW="$ACTION_ARG"
                DIFF_CONTENT_ANCHOR=""
                echo "  Switched to: $DIFF_VIEW view"
                ;;
            NUDGE)
                NUDGE_FRAMES_ARG="${ACTION_ARG%%:*}"
                NAVIGATED_ARG="${ACTION_ARG#*:}"
                # The first nudge after navigation adopts the viewed position.
                # Later nudge-only relaunches keep that anchor: lavfi advances
                # mpv's time-pos while priming offset inputs even when paused.
                if [[ -z "$DIFF_CONTENT_ANCHOR" || "$NAVIGATED_ARG" == 1 ]]; then
                    DIFF_CONTENT_ANCHOR=$(python3 - "$DIFF_RESUME_FILE" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        value = float(json.load(fh).get('position_secs', 0))
except (FileNotFoundError, json.JSONDecodeError, OSError, TypeError, ValueError):
    value = 0.0
print(f"{value:.6f}")
PY
                    )
                    if [[ -n "$DEBUG_MODE" ]]; then
                        printf '%s shell anchor=captured value=%s navigated=%s\n' \
                            "$(date --iso-8601=seconds)" "$DIFF_CONTENT_ANCHOR" \
                            "$NAVIGATED_ARG" >> "$DIFF_DEBUG_LOG"
                    fi
                else
                    CORRUPTED_RESUME=$(tr -d '\n' < "$DIFF_RESUME_FILE")
                    python3 - "$DIFF_RESUME_FILE" "$DIFF_CONTENT_ANCHOR" <<'PY'
import json, sys
path, value = sys.argv[1], float(sys.argv[2])
h = int(value // 3600)
m = int((value % 3600) // 60)
s = value % 60
data = {"position_secs": value,
        "position_tc": f"{h:02d}:{m:02d}:{s:09.6f}"}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, separators=(",", ":"))
    fh.write("\n")
PY
                    if [[ -n "$DEBUG_MODE" ]]; then
                        printf '%s shell anchor=restored value=%s discarded_resume=%s\n' \
                            "$(date --iso-8601=seconds)" "$DIFF_CONTENT_ANCHOR" \
                            "$CORRUPTED_RESUME" >> "$DIFF_DEBUG_LOG"
                    fi
                fi
                RIGHT_FPS=$(ffprobe -v error -select_streams v:0 \
                    -show_entries stream=r_frame_rate \
                    -of default=noprint_wrappers=1:nokey=1 \
                    "$RIGHT_FILE" 2>/dev/null || echo "60000/1001")
                FRAME_SECS=$(python3 -c "
import sys
from fractions import Fraction
fps = Fraction(sys.argv[1])
print(round(int(sys.argv[2]) / float(fps), 6))
" "${RIGHT_FPS}" "${NUDGE_FRAMES_ARG}")
                DIFF_NUDGE=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))' "${DIFF_NUDGE}" "${FRAME_SECS}")
                DIFF_NUDGE_FRAMES=$(( DIFF_NUDGE_FRAMES + NUDGE_FRAMES_ARG ))
                NEXT_LAUNCH_PAUSED=1
                echo "  Nudge: ${NUDGE_FRAMES_ARG} frame(s); accumulated: ${DIFF_NUDGE_FRAMES} frame(s) (${DIFF_NUDGE}s) — relaunching paused at anchor ${DIFF_CONTENT_ANCHOR}s"
                ;;
            *)
                echo "  [WARN] Unknown action: $ACTION"
                break
                ;;
        esac
    done
    echo "  Diff session ended."
    finalize_diff_resume
    if [[ -z "$SESSION_TEMP" && -f "$RESUME_JSON" ]]; then
        echo "  Resume position saved to: $RESUME_JSON"
    fi
    offer_to_save_session
    exit 0
fi


# ==============================================================================
# SIDE-BY-SIDE MODE — two synchronized mpv windows with Lua IPC
# Both instances connect to each other's IPC socket and mirror all
# transport commands. The swap toggle exchanges window titles and the
# IPC roles so the user always sees correct labels.
# ------------------------------------------------------------------------------
LUA_SCRIPT=$(mktemp "${TMPDIR:-/tmp}/dual_sync_XXXXXX.lua")
LEFT_SOCKET=$(mktemp -u /tmp/mpv_left_XXXXXX)
RIGHT_SOCKET=$(mktemp -u /tmp/mpv_right_XXXXXX)

# RIGHT_FPS_RAW / RIGHT_FPS_DECIMAL were already probed right after inputs
# were resolved (see above) and are reused here via DUAL_RIGHT_FPS below.

# Write the label files so the Lua script can read them
LEFT_LABEL_FILE=$(mktemp "${TMPDIR:-/tmp}/mpv_llabel_XXXXXX.txt")
RIGHT_LABEL_FILE=$(mktemp "${TMPDIR:-/tmp}/mpv_rlabel_XXXXXX.txt")
echo "$LEFT_LABEL"  > "$LEFT_LABEL_FILE"
echo "$RIGHT_LABEL" > "$RIGHT_LABEL_FILE"

cat > "$LUA_SCRIPT" << LUAEOF
-- dual_sync.lua
-- Loaded by both mpv instances. Each instance reads SIDE from an env var
-- to know whether it is "left" or "right", then connects to the peer's
-- IPC socket and mirrors transport commands.
--
-- Audio: left instance pans audio to left ear (mono mix), right to right ear.

local side        = os.getenv("DUAL_SIDE")        or "left"
local peer_sock   = os.getenv("DUAL_PEER_SOCK")   or ""
local left_label  = os.getenv("DUAL_LEFT_LABEL")  or "LEFT"
local right_label = os.getenv("DUAL_RIGHT_LABEL") or "RIGHT"
local offset_secs = tonumber(os.getenv("DUAL_OFFSET") or "0")
local log_file    = os.getenv("DUAL_LOG_FILE") or ""
local debug_log   = (os.getenv("DUAL_DEBUG_LOG") or "") ~= ""
local script_ver  = os.getenv("DUAL_VERSION")  or "unknown"
-- Fallback: derive log path from DUAL_RESUME_FILE (same directory, always set)
if log_file == "" then
    local rf = os.getenv("DUAL_RESUME_FILE") or ""
    if rf ~= "" then
        log_file = rf:gsub("/resume%.json$", "/mpv_dual.log")
    end
end

-- The player log, shared by both instances; each line is prefixed with [side]
-- so left and right messages can be distinguished.  io.open in append mode
-- is safe for two concurrent writers on Linux (writes < PIPE_BUF are atomic).
-- Errors are always written to it, so without --debug it exists only when
-- something failed; dlog's event trace is added with --debug.
local function write_log(msg)
    if log_file == "" then return end
    local f = io.open(log_file, "a")
    if f then
        local t = os.date("%H:%M:%S")
        f:write(string.format("[%s][%s] %s\n", t, side, msg))
        f:close()
    end
end

local function dlog(msg)
    if debug_log then write_log(msg) end
end

-- An error goes to the terminal as well: a temporary session's folder, and
-- the log in it, is removed when the comparison ends unsaved.
local function elog(msg)
    write_log("ERROR: " .. msg)
    mp.msg.error(msg)
end

-- Anchor-based seek state (left instance only).
--
-- anchor_left / anchor_right track the actual playback position, updated
-- continuously from the time-pos observer during normal playback and reset
-- explicitly after coarse jumps and nudges.
--
-- seek_fine ([/]) adds fine_disp_secs to the anchor and seeks both windows
-- absolutely.  fine_disp_secs resets to 0 after each seek so the *next*
-- press starts from the position mpv actually landed at (via the observer),
-- not from a stale accumulated value.  This prevents the "snap to start"
-- failure that occurs when the anchor is never updated during free playback.
--
-- seek_coarse_jump ({/}) seeks absolutely from anchor + fine_disp_secs + delta
-- then resets fine_disp_secs so subsequent [/] seeks start from the new position.
local anchor_left       = tonumber(os.getenv("DUAL_LEFT_START")  or "0")
local anchor_right      = tonumber(os.getenv("DUAL_RIGHT_START") or "0")
local fine_disp_secs    = 0   -- pending displacement added on next [/] seek
local dual_seek_resume_pending = false
local dual_seek_generation = 0

-- Constant offset between right and left start positions.
-- right_minus_left = RIGHT_START - LEFT_START.  A negative value means the
-- aligned starting timestamp is farther into the left file; a positive value
-- means it is farther into the right file.
-- Used by the time-pos observer to derive anchor_right from anchor_left
-- without depending on the sign convention of offset_secs.
local right_minus_left = anchor_right - anchor_left
-- Track mute state
local my_muted = false

-- frame_period must match the RIGHT file's actual frame rate: nudge_right()
-- steps the right window by exactly one of ITS frames, and every step's
-- worth of time gets folded into offset_secs/anchor_right below. A stale
-- 29.97fps assumption on a 59.94fps (or other) right file makes each nudge
-- silently miscount the elapsed time by the fps ratio, which then desyncs
-- every subsequent seek -- not just an off-by-one on the nudge itself.
local right_fps       = tonumber(os.getenv("DUAL_RIGHT_FPS")) or 29.97
local frame_period    = 1.0 / right_fps

-- Drift model over alignment.json's offset_points, mirroring the shell's
-- offset helper exactly (keep the two in sync): points within
-- CLUSTER_RADIUS of each other are averaged into nodes; nodes are joined
-- piecewise-linearly, end segments extrapolated, but only where the three
-- nodes nearest t confirm a straight line to within one frame -- an offset
-- tolerance, so it is automatically stricter on closely spaced points,
-- where the same offset noise implies a wilder slope.  Elsewhere the
-- nearest node's flat offset is used.  With no points at all the model is
-- the launch offset, DUAL_OFFSET, which the shell already derived the
-- same way.
local CLUSTER_RADIUS = 60
local launch_offset  = offset_secs
local offset_nodes   = {}

-- Parses the "secs:offset;secs:offset;..." the shell exports as
-- DUAL_OFFSET_POINTS (and the offset helper's flat output after an S
-- save) and clusters it into nodes.
local function build_offset_nodes(flat)
    local pts = {}
    for tok in string.gmatch(flat or "", "[^;]+") do
        local sec, off = tok:match("^(%-?[%d%.]+):(%-?[%d%.]+)")
        if sec and off then pts[#pts + 1] = { secs = tonumber(sec), off = tonumber(off) } end
    end
    table.sort(pts, function(a, b) return a.secs < b.secs end)
    local nodes = {}
    local i = 1
    while i <= #pts do
        local j, ss, so = i + 1, pts[i].secs, pts[i].off
        local lo, hi = pts[i].off, pts[i].off
        while j <= #pts and pts[j].secs - pts[i].secs <= CLUSTER_RADIUS do
            local lo2, hi2 = math.min(lo, pts[j].off), math.max(hi, pts[j].off)
            if hi2 - lo2 > frame_period then break end
            lo, hi = lo2, hi2
            ss, so = ss + pts[j].secs, so + pts[j].off
            j = j + 1
        end
        local cnt = j - i
        nodes[#nodes + 1] = { secs = ss / cnt, off = so / cnt }
        i = j
    end
    return nodes
end
offset_nodes = build_offset_nodes(os.getenv("DUAL_OFFSET_POINTS") or "")

-- The node nearest t by raw time distance, before or after it.
local function nearest_node(t)
    local best, best_d = offset_nodes[1], math.huge
    for i = 1, #offset_nodes do
        local d = math.abs(offset_nodes[i].secs - t)
        if d < best_d then best, best_d = offset_nodes[i], d end
    end
    return best
end

-- True when the three nodes nearest t put the middle one within one frame
-- of the line through the outer two.  Fewer than three nodes can never
-- confirm a slope.
local function reasonably_straight(t)
    local n = #offset_nodes
    if n < 3 then return false end
    local idx = {}
    for i = 1, n do idx[i] = i end
    table.sort(idx, function(a, b)
        return math.abs(offset_nodes[a].secs - t) < math.abs(offset_nodes[b].secs - t)
    end)
    local p = { offset_nodes[idx[1]], offset_nodes[idx[2]], offset_nodes[idx[3]] }
    table.sort(p, function(a, b) return a.secs < b.secs end)
    local A, B, C = p[1], p[2], p[3]
    if C.secs <= A.secs then return false end
    local predicted_B = A.off + (C.off - A.off) * (B.secs - A.secs) / (C.secs - A.secs)
    return math.abs(B.off - predicted_B) <= frame_period
end

-- Calibrated offset (left = right + offset) at left-file time t.
local function model_offset(t)
    local n = #offset_nodes
    if n == 0 or not t then return launch_offset end
    if n == 1 then return offset_nodes[1].off end
    if not reasonably_straight(t) then return nearest_node(t).off end
    local lo = 1
    while lo < n - 1 and t > offset_nodes[lo + 1].secs do lo = lo + 1 end
    local a, b = offset_nodes[lo], offset_nodes[lo + 1]
    if b.secs <= a.secs then return a.off end
    return a.off + (b.off - a.off) * (t - a.secs) / (b.secs - a.secs)
end

-- Deliberate z/x/Z/X nudging since the last S save or = re-sync, as an
-- offset in seconds.  Seeks add it to the modelled offset at the new
-- position, so a nudge survives navigation.  It is tracked explicitly
-- rather than read back as offset_secs - model_offset(here): only seeks
-- and nudges move the right window relative to the left, so during free
-- playback the live offset stays put while the modelled one drifts, and
-- that difference is drift the model already knows about -- a seek should
-- correct it, not carry it along as if it were a nudge.
local nudge_resid = 0

-- Adopt a new left/right relationship after a seek lands both windows.
local function set_offset(new_off)
    offset_secs      = new_off
    right_minus_left = -new_off
end

local function my_label()
    return (side == "left") and left_label or right_label
end

local function peer_label()
    return (side == "left") and right_label or left_label
end

-- Update window title with mute state
local function update_title()
    local mute_hint = my_muted and "  [MUTED]" or ""
    mp.set_property("title",
        my_label() .. mute_hint ..
        "  [Space=pause  Left/Right=5s  Down/Up=1min  PgDn/PgUp=5min  Shift+PgDn/PgUp=10min  h=all-controls  q=quit]")
end

-- Send a JSON IPC command to the peer socket via socat
local function send_peer(cmd_json)
    if peer_sock == "" then return end
    local handle = io.popen(string.format(
        "echo '%s' | socat - UNIX-CONNECT:%s 2>/dev/null",
        cmd_json, peer_sock
    ))
    if handle then handle:close() end
end

-- Preserve alignment when synchronized seeks are used during playback.
-- Both views must be stationary while their independent demuxers land; if
-- either continues advancing, that transient movement can look like a real
-- offset change. Rapid repeated seeks share the original playback state and
-- only the newest seek is allowed to resume the pair.
local function begin_dual_seek()
    if not mp.get_property_bool("pause") then
        dual_seek_resume_pending = true
    end
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
    dual_seek_generation = dual_seek_generation + 1
    return dual_seek_generation
end

local function finish_dual_seek(gen)
    mp.add_timeout(0.25, function()
        if gen ~= dual_seek_generation then return end
        if dual_seek_resume_pending then
            dual_seek_resume_pending = false
            mp.set_property_bool("pause", false)
            send_peer('{"command":["set_property","pause",false]}')
            dlog("dual seek settled; restored prior playing state")
        end
    end)
end

-- Seek both windows to a position expressed in left-file time.
-- Left window seeks to secs directly.
-- Right window seeks to secs minus the modelled offset there (plus any
-- unsaved nudge), so the pair lands on the same tape content wherever the
-- drift model says that is.
-- Resets both accumulators so subsequent [/]{/} seeks stay drift-free from here.
local function seek_absolute_both(secs)
    if side == "left" then
        local new_off    = model_offset(secs) + nudge_resid
        local right_secs = math.max(0, secs - new_off)
        mp.commandv("seek", tostring(secs), "absolute+exact")
        send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_secs))
        set_offset(new_off)
        anchor_left      = secs
        anchor_right     = right_secs
        fine_disp_secs   = 0
    else
        -- Right instance: seek to secs (already offset-adjusted by caller)
        mp.commandv("seek", tostring(secs), "absolute+exact")
    end
end

-- seek_fine: [/] keys, ±5s steps.
-- Seeks both windows to (anchor + fine_disp_secs + delta) absolutely.
-- anchor_left/right are kept current by the time-pos observer, so this
-- always seeks relative to the actual current playback position regardless
-- of how long free playback has been running.
-- fine_disp_secs is reset to 0 after each seek so the observer can update
-- the anchor cleanly before the next keypress.
-- Right instance forwards to left via script-message since left owns the anchor.
local function seek_fine(delta)
    if side == "right" then
        send_peer(string.format(
            '{"command":["script-message","dual-seek-fine","%d"]}', delta))
        return
    end
    local seek_gen = begin_dual_seek()
    local left_target  = math.max(0, anchor_left + fine_disp_secs + delta)
    local new_off      = model_offset(left_target) + nudge_resid
    local right_target = math.max(0, left_target - new_off)
    dlog(string.format(
        "seek_fine(%+d): anchor_L=%.3f anchor_R=%.3f fine_disp=%.3f offset=%.3f -> L=%.3f R=%.3f offset=%.4f",
        delta, anchor_left, anchor_right, fine_disp_secs, offset_secs,
        left_target, right_target, new_off))
    mp.commandv("seek", tostring(left_target), "absolute+exact")
    send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
    set_offset(new_off)
    fine_disp_secs = 0
    anchor_left  = left_target
    anchor_right = right_target
    finish_dual_seek(seek_gen)
end

-- seek_coarse_jump: {/} keys, ±300s steps.
-- Uses absolute seeks from the current anchor, same discipline as seek_fine.
-- After each jump the anchor is updated to the targets just sent, so the next
-- {/} press builds from there.  fine_disp_secs is also reset so [/] fine
-- seeks are measured from the new position.
-- Clamped to [0, duration-1] so seeking past end or before start does not
-- quit the player.
local function seek_coarse_jump(delta)
    if side == "right" then
        send_peer(string.format(
            '{"command":["script-message","dual-seek-coarse","%d"]}', delta))
        return
    end
    local seek_gen = begin_dual_seek()
    local duration     = mp.get_property_number("duration") or math.huge
    local left_target  = math.max(0, math.min(anchor_left + fine_disp_secs + delta, duration - 1))
    local new_off      = model_offset(left_target) + nudge_resid
    local right_target = math.max(0, math.min(left_target - new_off, duration - 1))
    dlog(string.format(
        "seek_coarse(%+d): anchor_L=%.3f anchor_R=%.3f fine_disp=%.3f offset=%.3f duration=%.3f -> L=%.3f R=%.3f offset=%.4f",
        delta, anchor_left, anchor_right, fine_disp_secs, offset_secs,
        duration, left_target, right_target, new_off))
    mp.commandv("seek", tostring(left_target), "absolute+exact")
    send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
    set_offset(new_off)
    anchor_left    = left_target
    anchor_right   = right_target
    fine_disp_secs = 0
    finish_dual_seek(seek_gen)
end

-- Frame step both.
-- Both instances execute the step independently (same pattern as seek_both).
local function frame_step_both(dir)
    if dir > 0 then
        mp.commandv("frame-step")
        send_peer('{"command":["frame-step"]}')
    else
        mp.commandv("frame-back-step")
        send_peer('{"command":["frame-back-step"]}')
    end
end

-- Pause/resume both
local function pause_both()
    local paused = mp.get_property_bool("pause")
    mp.set_property_bool("pause", not paused)
    local cmd = string.format('{"command":["set_property","pause",%s]}',
        (not paused) and "true" or "false")
    send_peer(cmd)
end

-- Quit both
local function quit_both()
    send_peer('{"command":["quit"]}')
    mp.commandv("quit")
end

-- Toggle mute on this window only
local function toggle_my_mute()
    my_muted = not my_muted
    mp.set_property_bool("mute", my_muted)
    update_title()
    mp.osd_message(my_label() .. (my_muted and " — MUTED" or " — unmuted"), 2)
end

-- Mute both
local function mute_both()
    my_muted = true
    mp.set_property_bool("mute", true)
    update_title()
    send_peer('{"command":["script-message","dual-set-mute","true"]}')
    mp.osd_message("Both muted", 2)
end

-- Unmute both
local function unmute_both()
    my_muted = false
    mp.set_property_bool("mute", false)
    update_title()
    send_peer('{"command":["script-message","dual-set-mute","false"]}')
    mp.osd_message("Both unmuted", 2)
end

-- Nudge right video only by one frame, adjusting the running offset.
-- Only the left instance drives this to avoid double-nudging.
-- Pauses both, steps the right video, resumes both.
-- Changes only the live offset; S writes it to alignment.json.
-- Resets the seek anchor so subsequent [/]{/} seeks stay aligned from this frame.
local function nudge_right(dir)
    if side == "left" then
        mp.set_property_bool("pause", true)
        send_peer('{"command":["set_property","pause",true]}')
        if dir > 0 then
            send_peer('{"command":["frame-step"]}')
        else
            send_peer('{"command":["frame-back-step"]}')
        end
        -- Re-pause peer since frame-step unpauses momentarily
        mp.add_timeout(0.1, function()
            send_peer('{"command":["set_property","pause",true]}')
        end)
        -- The right window just moved dir*frame_period; left is unchanged.
        -- offset_secs means "left = right + offset", so stepping the right
        -- FORWARD makes the offset SMALLER: subtract.  right_minus_left
        -- (= -offset_secs) absorbs the same shift, or the next [/]{/} seek
        -- recomputes anchor_right from the stale pre-nudge relationship and
        -- silently undoes this nudge.  All updated immediately (not in the
        -- timeout) so a fast seek cannot race against stale bookkeeping.
        offset_secs      = offset_secs      - (dir * frame_period)
        right_minus_left = right_minus_left + (dir * frame_period)
        anchor_right     = anchor_right     + (dir * frame_period)
        nudge_resid      = nudge_resid      - (dir * frame_period)
        -- Re-calibrate the anchor from the actual position once the
        -- frame-step has settled.
        mp.add_timeout(0.15, function()
            local pos = mp.get_property_number("time-pos")
            if pos then
                anchor_left  = pos
                anchor_right = pos + right_minus_left
                fine_disp_secs   = 0
                dlog(string.format(
                    "nudge_right(%+d): new offset=%.4f anchor_L=%.3f anchor_R=%.3f",
                    dir, offset_secs, anchor_left, anchor_right))
            end
        end)
        update_title()
        mp.osd_message(string.format(
            "Right-view nudge %s 1 frame (z/x=fine  Z/X=coarse 2s)",
            dir > 0 and "▶" or "◀"), 2)
    else
        send_peer(string.format(
            '{"command":["script-message","dual-nudge-right","%d"]}', dir))
    end
end

-- Coarse seek of right (MPEG-2) window only by 2 seconds.
-- Crosses GOP boundaries where frame-by-frame nudge gets stuck.
-- Resets the seek anchor so subsequent [/]{/} seeks stay aligned from here.
local function coarse_right(dir)
    if side == "left" then
        mp.set_property_bool("pause", true)
        send_peer('{"command":["set_property","pause",true]}')
        send_peer(string.format(
            '{"command":["seek",%d,"relative+exact"]}', dir * 2))
        mp.add_timeout(0.2, function()
            send_peer('{"command":["set_property","pause",true]}')
        end)
        -- Same sign convention and race-free bookkeeping as nudge_right()
        -- (see comments there): right moved dir*2, so offset (left - right)
        -- shrinks and right_minus_left grows by the same amount, immediately.
        offset_secs      = offset_secs      - (dir * 2)
        right_minus_left = right_minus_left + (dir * 2)
        anchor_right     = anchor_right     + (dir * 2)
        nudge_resid      = nudge_resid      - (dir * 2)
        -- Re-calibrate the anchor from the actual position once the seek settles.
        mp.add_timeout(0.25, function()
            local pos = mp.get_property_number("time-pos")
            if pos then
                anchor_left  = pos
                anchor_right = pos + right_minus_left
                fine_disp_secs   = 0
                dlog(string.format(
                    "coarse_right(%+d): new offset=%.4f anchor_L=%.3f anchor_R=%.3f",
                    dir * 2, offset_secs, anchor_left, anchor_right))
            end
        end)
        update_title()
        mp.osd_message(string.format(
            "Right-view coarse %s 2s (z/x=fine  Z/X=coarse 2s)",
            dir > 0 and "▶▶" or "◀◀"), 2)
    else
        send_peer(string.format(
            '{"command":["script-message","dual-coarse-right","%d"]}', dir))
    end
end

-- Run the shell's offset helper (see OFFSET_HELPER there) against the
-- session's alignment.json.  Returns its stdout, or nil and why it failed.
local offset_helper  = os.getenv("DUAL_OFFSET_HELPER")  or ""
local alignment_path = os.getenv("DUAL_ALIGNMENT_JSON") or ""
local function run_offset_helper(...)
    if offset_helper == "" or alignment_path == "" then
        return nil, "no offset helper or alignment.json for this session"
    end
    local r = mp.command_native({
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { "python3", offset_helper, ... } })
    if not r or r.status ~= 0 then
        local why = r and ((r.stderr or "") ~= "" and r.stderr or r.error_string) or ""
        why = (why or ""):gsub("%s+$", "")
        return nil, (why ~= "" and why or "the offset helper failed")
    end
    return r.stdout or ""
end

-- Rebuild the drift model from alignment.json as it is on disk now, so a
-- point saved with S a moment ago shapes every later seek this session.
local function reload_offset_nodes()
    local flat = run_offset_helper("flat", alignment_path)
    if flat == nil then return false end
    offset_nodes = build_offset_nodes((flat:gsub("%s+", "")))
    return true
end

-- S: persist the live offset into alignment.json as a calibration point at
-- the current left position.  Owned by the left instance; a right-window
-- press forwards here.  Read time-pos at the moment of the save: anchor_left
-- is only advanced by the observer and seeks, so it can lag right after
-- launch.  Requires pause so the position and offset are what is on screen.
local function save_offset()
    if side ~= "left" then
        send_peer('{"command":["script-message","dual-save-offset"]}')
        return
    end
    if not mp.get_property_bool("pause") then
        mp.osd_message("Pause first (Space) -- offset not saved while playing", 2)
        return
    end
    local pos = mp.get_property_number("time-pos")
    if not pos then
        mp.osd_message("Position unavailable -- offset not saved", 2)
        return
    end
    local out, why = run_offset_helper("save", alignment_path,
        string.format("%.6f", pos), string.format("%.6f", offset_secs), script_ver)
    if out == nil then
        elog(string.format("offset not saved to %s: left=%.3f offset=%.4f: %s",
            alignment_path, pos, offset_secs, why))
        mp.osd_message("Offset NOT saved -- alignment.json unwritable? (see mpv_dual.log)", 4)
        return
    end
    launch_offset = offset_secs
    reload_offset_nodes()
    -- The rebuilt model passes through the saved offset here, except for
    -- what clustering with a neighbouring point averaged away (under a
    -- frame); keep that remainder so the next seek reproduces exactly
    -- what was on screen when S was pressed.
    nudge_resid = offset_secs - model_offset(pos)
    dlog(string.format("save-offset: left=%.3f offset=%.4f nodes=%d resid=%.4f",
        pos, offset_secs, #offset_nodes, nudge_resid))
    mp.osd_message(string.format(
        "Offset %.4fs saved to alignment.json at %s (%d calibration node%s)",
        offset_secs, mp.get_property_osd("time-pos") or "?", #offset_nodes,
        #offset_nodes == 1 and "" or "s"), 3)
end

-- =: snap the right view back onto the drift model at the current position,
-- discarding live nudging and any drift accumulated during free playback.
-- The left view holds still (it owns the anchor and the resume timeline);
-- the right seeks to left - model_offset(left), and the bookkeeping is
-- reset so later seeks carry no residual.  Both end paused so the match
-- can be checked; Space resumes.  More than half a frame of unsaved nudge
-- is easy to lose by mistake, so the first press only warns: press =
-- again within 3 s to discard it, or S to keep it.
local resync_armed_until = 0
local function resync()
    if side ~= "left" then
        send_peer('{"command":["script-message","dual-resync"]}')
        return
    end
    local pos = mp.get_property_number("time-pos")
    if not pos then return end
    local target_off = model_offset(pos)
    local now        = mp.get_time()
    if math.abs(nudge_resid) > frame_period / 2 and now > resync_armed_until then
        resync_armed_until = now + 3
        mp.osd_message(string.format(
            "= again within 3 s to discard %+.1f frames of unsaved nudge (S saves it)",
            nudge_resid / frame_period), 3)
        return
    end
    resync_armed_until = 0
    local moved = target_off - offset_secs
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
    local right_target = math.max(0, pos - target_off)
    send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
    set_offset(target_off)
    nudge_resid    = 0
    anchor_left    = pos
    anchor_right   = right_target
    fine_disp_secs = 0
    update_title()
    dlog(string.format("resync: left=%.3f model_offset=%.4f moved=%+.1f frames",
        pos, target_off, moved / frame_period))
    mp.osd_message(string.format("Re-synced to drift model: offset %.4fs (%+.1f frames)",
        target_off, moved / frame_period), 3)
end

-- t: half speed / normal on both players, forced equal on every press.
local function cycle_speed()
    local cur = mp.get_property_number("speed") or 1.0
    local ns  = (cur > 0.75) and 0.5 or 1.0
    mp.set_property("speed", ns)
    send_peer(string.format('{"command":["set_property","speed",%.3f]}', ns))
    mp.osd_message(string.format("Speed %.2fx", ns), 1)
end

-- Key bindings.
-- All dual-control keys use add_forced_key_binding to fully override mpv's
-- built-in bindings.  Without "force", mpv's default handler fires alongside
-- the Lua handler, causing the focused window to seek/step independently and
-- drift out of sync with its peer.  ([ and ] are the most damaging case:
-- mpv's built-in fires an independent relative seek on the focused window
-- only, immediately undoing the offset-aware absolute seek we sent to both.)
--
-- Every keypress is logged via dlog so there is a complete audit trail.
-- The log line is written before the action so the key is always recorded
-- even if the handler errors.
local function key(k, name, fn)
    mp.add_forced_key_binding(k, name, function()
        dlog("key: " .. k)
        fn()
    end)
end

local help_visible = false
local function toggle_help()
    help_visible = not help_visible
    if help_visible then
        -- osd-width/osd-height can report the video's 720x480 canvas and
        -- make ASS text enormous in a 4K window. get_osd_size() returns the
        -- actual drawable window dimensions used to scale the overlay.
        local osd_width, osd_height = mp.get_osd_size()
        mp.set_osd_ass(osd_width, osd_height, [[{\an7\pos(16,16)\fs18\bord1}
ALL CONTROLS\N
Space pause | Left/Right seek -/+5s | Down/Up seek -/+1min\N
PgDn/PgUp seek -/+5min | Shift+PgDn/PgUp seek -/+10min\N
,/. step frame | t half speed\N
z/x nudge right -/+1 frame | Z/X nudge right -/+2s\N
S save offset to alignment.json (paused) | = re-sync to drift model\N
a mute view | m/M mute/unmute both | h close help | q quit]])
    else
        mp.set_osd_ass(1280, 720, "")
    end
end

key("space", "dual-pause",      pause_both)
key("LEFT",  "dual-seek-back5s",  function() seek_fine(-5)          end)
key("RIGHT", "dual-seek-fwd5s",   function() seek_fine(5)           end)
key("DOWN",  "dual-seek-back1m",  function() seek_coarse_jump(-60)  end)
key("UP",    "dual-seek-fwd1m",   function() seek_coarse_jump(60)   end)
key("PGDWN", "dual-seek-back5m",  function() seek_coarse_jump(-300) end)
key("PGUP",  "dual-seek-fwd5m",   function() seek_coarse_jump(300)  end)
key("Shift+PGDWN", "dual-seek-back10m", function() seek_coarse_jump(-600) end)
key("Shift+PGUP",  "dual-seek-fwd10m",  function() seek_coarse_jump(600)  end)
key(",",     "dual-frame-back", function() frame_step_both(-1)    end)
key(".",     "dual-frame-fwd",  function() frame_step_both(1)     end)
key("h",     "dual-help",       toggle_help)
key("q",     "dual-quit",       quit_both)
key("a",     "dual-mute-this",  toggle_my_mute)
key("m",     "dual-mute-both",  mute_both)
key("M",     "dual-unmute-both",unmute_both)
key("z",     "dual-nudge-back", function() nudge_right(-1)  end)
key("x",     "dual-nudge-fwd",  function() nudge_right(1)   end)
key("Z",     "dual-coarse-back",function() coarse_right(-1) end)
key("X",     "dual-coarse-fwd", function() coarse_right(1)  end)
key("S",     "dual-save-offset",save_offset)
key("=",     "dual-resync",     resync)
key("t",     "dual-speed",      cycle_speed)

-- Peer messages
mp.register_script_message("dual-set-mute", function(val)
    my_muted = (val == "true")
    mp.set_property_bool("mute", my_muted)
    update_title()
end)

-- Seek forwarding: right instance forwards to left instance which owns the anchor
mp.register_script_message("dual-seek-fine", function(delta)
    if side == "left" then seek_fine(tonumber(delta)) end
end)
mp.register_script_message("dual-seek-coarse", function(delta)
    if side == "left" then seek_coarse_jump(tonumber(delta)) end
end)

-- Nudge forwarding: right instance forwards to left instance
mp.register_script_message("dual-nudge-right", function(dir)
    if side == "left" then nudge_right(tonumber(dir)) end
end)

mp.register_script_message("dual-coarse-right", function(dir)
    if side == "left" then coarse_right(tonumber(dir)) end
end)

-- Offset persistence and re-sync: right instance forwards to left
mp.register_script_message("dual-save-offset", function()
    if side == "left" then save_offset() end
end)
mp.register_script_message("dual-resync", function()
    if side == "left" then resync() end
end)

-- Init
mp.register_event("file-loaded", function()
    update_title()
    mp.osd_message(my_label() .. " — paired with " .. peer_label(), 3)
    dlog(string.format("startup v%s: side=%s offset=%.3f right_minus_left=%.3f anchor_L=%.3f anchor_R=%.3f model_nodes=%d",
        script_ver, side, offset_secs, right_minus_left, anchor_left, anchor_right, #offset_nodes))

    -- Anchor tracking: keep anchor_left/right current during free playback.
    -- Only the left instance owns the anchor; right forwards seeks to left.
    if side == "left" then
        mp.observe_property("time-pos", "number", function(_, pos)
            if pos and pos >= 0 then
                anchor_left  = pos
                anchor_right = pos + right_minus_left
            end
        end)
    end

    -- Position tracking: left instance writes resume.json every 60 seconds
    -- and again on quit, so short sessions are never lost.
    -- Resume position is stored on the timeline whose matching event had the
    -- earlier timestamp.  At the next launch that value is used directly for
    -- that file, while the timeline difference is added to the other file.
    if side == "left" then
        local resume_file = os.getenv("DUAL_RESUME_FILE") or ""
        if resume_file ~= "" then
            -- last_pos_secs: continuously updated from the time-pos observer so
            -- it is available even after mpv has unloaded the file (at which
            -- point mp.get_property_number("time-pos") returns nil).
            local last_pos_secs = nil

            mp.observe_property("time-pos", "number", function(_, pos)
                if pos and pos >= 0 then last_pos_secs = pos end
            end)

            -- write_resume: write resume.json from last_pos_secs.
            -- rollback_secs: subtract this many seconds so the next session
            -- gets a run-up to re-establish alignment (0 = save exact position).
            local function write_resume(rollback_secs)
                local pos = last_pos_secs
                if pos and pos >= 0 then
                    -- Convert the observed left-file position to the resume
                    -- reference timeline described above.  When offset_secs is
                    -- non-negative, the matching event's timestamp was later
                    -- in the left file, so subtract that difference to obtain
                    -- the corresponding right-file timestamp.  Otherwise the
                    -- left-file timestamp is already the reference value.
                    local reference_pos
                    if offset_secs >= 0 then
                        reference_pos = math.max(0, pos - offset_secs)
                    else
                        reference_pos = pos
                    end
                    reference_pos = math.max(0, reference_pos - (rollback_secs or 0))
                    local h = math.floor(reference_pos / 3600)
                    local m = math.floor((reference_pos % 3600) / 60)
                    local s = reference_pos % 60
                    local tc = string.format("%02d:%02d:%06.3f", h, m, s)
                    local f = io.open(resume_file, "w")
                    if f then
                        f:write(string.format(
                            '{"position_secs":%.3f,"position_tc":"%s"}\n',
                            reference_pos, tc))
                        f:close()
                    end
                end
            end
            -- Periodic save: 60s rollback gives a run-up on next resume.
            mp.add_periodic_timer(60, function() write_resume(60) end)
            -- On quit: save exact position — no rollback needed since we know
            -- precisely where playback stopped.  Uses last_pos_secs rather than
            -- querying time-pos, which is nil once mpv has unloaded the file.
            mp.register_event("shutdown", function() write_resume(0) end)
        end
    end
end)

LUAEOF

# Clean up temp files on exit
LEFT_PID=""
RIGHT_PID=""

echo "  Launching synchronized players..."
echo "  (socat is used for IPC — install with: sudo apt install socat)"
echo ""

# --no-input-default-bindings / --osc=no / --input-conf=/dev/null (both
# instances, below): mpv's built-in default bindings cover far more than
# the keys this script uses -- mouse wheel (volume), mouse clicks
# (pause/fullscreen/sub-cycle), and every unbound key (arrows, f, 9/0,
# etc.).  The Lua "force" bindings in the dual-sync script only override
# mpv's default for the SPECIFIC keys this script binds; anything else
# mpv knows a default action for still fires normally, on whichever single
# window has focus, with no way for the other instance or the offset/anchor
# bookkeeping to know it happened. The OSC (on-screen controller, mpv's
# separate hoverable mouse UI with its own seekbar/volume-slider/play-
# button) is not part of "default bindings" and needs --osc=no on its own.
# A personal ~/.config/mpv/input.conf, if one exists, is also ignored here
# (--input-conf=/dev/null) so that only this script's own bindings are ever
# live in these two windows. Same lockdown pattern as dv_annotate.sh's
# Phase 3 dual-sync launch, for the same reason: an accidental mouse-wheel
# volume change is harmless, but an accidental OSC seekbar click or an
# unbound key's default seek fires on one window with nothing here to
# notice or correct for it -- silent desync.

# Launch left mpv — pan audio to left channel only
# mpv 0.34.1 requires lavfi wrapper for pan filter
DUAL_SIDE=left \
DUAL_PEER_SOCK="$RIGHT_SOCKET" \
DUAL_LEFT_LABEL="$LEFT_LABEL" \
DUAL_RIGHT_LABEL="$RIGHT_LABEL" \
DUAL_OFFSET="$START_OFFSET" \
DUAL_OFFSET_POINTS="$OFFSET_POINTS_FLAT" \
DUAL_OFFSET_HELPER="$OFFSET_HELPER" \
DUAL_ALIGNMENT_JSON="$ALIGNMENT_JSON" \
DUAL_LEFT_START="$LEFT_START" \
DUAL_RIGHT_START="$RIGHT_START" \
DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" \
DUAL_RESUME_FILE="$RESUME_JSON" \
DUAL_LOG_FILE="${SESSION_DIR}/mpv_dual.log" \
DUAL_DEBUG_LOG="${DEBUG_MODE:-}" \
DUAL_VERSION="$VERSION" \
"${MPV_PLACED[@]}" \
    ${SOFTWARE_RENDER:+--vo=x11} \
    --input-ipc-server="$LEFT_SOCKET" \
    --script="$LUA_SCRIPT" \
    --title="${LEFT_LABEL}" \
    --geometry="${WIN_W}x${WIN_H}+${LEFT_X}+${SCREEN_Y}" \
    --start="$LEFT_START" \
    --hr-seek=yes \
    ${LEFT_SEEK_PREROLL:+--hr-seek-demuxer-offset=$LEFT_SEEK_PREROLL} \
    --keep-open=yes \
    --af="lavfi=[pan=stereo|FL=0.5*FL+0.5*FR|FR=0]" \
    ${LEFT_VF:+--vf=$LEFT_VF} \
    ${VIDEO_ASPECT:+--video-aspect-override=$VIDEO_ASPECT} \
    --pause \
    --osd-font-size=24 \
    --no-input-default-bindings \
    --osc=no \
    --input-conf=/dev/null \
    "$LEFT_FILE" &
LEFT_PID=$!

sleep 1

# Launch right mpv — pan audio to right channel only
DUAL_SIDE=right \
DUAL_PEER_SOCK="$LEFT_SOCKET" \
DUAL_LEFT_LABEL="$LEFT_LABEL" \
DUAL_RIGHT_LABEL="$RIGHT_LABEL" \
DUAL_OFFSET="$START_OFFSET" \
DUAL_OFFSET_POINTS="$OFFSET_POINTS_FLAT" \
DUAL_OFFSET_HELPER="$OFFSET_HELPER" \
DUAL_ALIGNMENT_JSON="$ALIGNMENT_JSON" \
DUAL_LEFT_START="$LEFT_START" \
DUAL_RIGHT_START="$RIGHT_START" \
DUAL_RIGHT_FPS="$RIGHT_FPS_DECIMAL" \
DUAL_RESUME_FILE="$RESUME_JSON" \
DUAL_LOG_FILE="${SESSION_DIR}/mpv_dual.log" \
DUAL_DEBUG_LOG="${DEBUG_MODE:-}" \
DUAL_VERSION="$VERSION" \
"${MPV_PLACED[@]}" \
    ${SOFTWARE_RENDER:+--vo=x11} \
    --input-ipc-server="$RIGHT_SOCKET" \
    --script="$LUA_SCRIPT" \
    --title="${RIGHT_LABEL}" \
    --geometry="${WIN_W}x${WIN_H}+${RIGHT_X}+${SCREEN_Y}" \
    --start="$RIGHT_START" \
    --hr-seek=yes \
    ${RIGHT_SEEK_PREROLL:+--hr-seek-demuxer-offset=$RIGHT_SEEK_PREROLL} \
    --keep-open=yes \
    --af="lavfi=[pan=stereo|FL=0|FR=0.5*FL+0.5*FR]" \
    ${RIGHT_VF:+--vf=$RIGHT_VF} \
    ${VIDEO_ASPECT:+--video-aspect-override=$VIDEO_ASPECT} \
    --pause \
    --osd-font-size=24 \
    --no-input-default-bindings \
    --osc=no \
    --input-conf=/dev/null \
    "$RIGHT_FILE" &
RIGHT_PID=$!

# Brief pause so mpv's own startup messages (codec/AO/VO lines, initial
# status) have a moment to finish printing before this script writes its
# own summary to the same terminal -- without this, the two can interleave
# mid-line (confirmed directly in dv_annotate.sh, which shares this launch
# pattern: "...at start position." immediately followed by a stray
# "0.000" from mpv's own paused-status line landing on the same terminal
# row). Not a hard guarantee since mpv's exact startup timing varies, but
# it meaningfully reduces how often this is visible.
sleep 1

echo "  Both players launched and paused at start position."
echo "  Press Space in either window to begin playback."
echo ""
if [[ -z "$DEBUG_MODE" ]]; then
    :   # mpv_dual.log then holds errors only, also shown in the terminal
elif [[ -n "$SESSION_TEMP" ]]; then
    echo "  Live debug log (temporary): tail -f ${SESSION_DIR}/mpv_dual.log"
    echo ""
else
    echo "  Debug log: tail -f ${SESSION_DIR}/mpv_dual.log"
    echo ""
fi
if [[ -n "$NO_SAVE" ]]; then
    :
elif [[ -n "$SESSION_TEMP" ]]; then
    echo "  When you quit, you will be asked whether to save where you stopped."
else
    echo "  To resume this session later:"
    echo "  dual_compare.sh --resume $SESSION_DIR \\"
    echo "    --start TIME \\"
    echo "    \"$LEFT_FILE\" \"$RIGHT_FILE\""
    echo "  (TIME is measured on the ${REFERENCE_SIDE} timeline; the other start time is calculated.)"
fi
echo ""

# Wait for both to exit
wait $LEFT_PID  2>/dev/null || true
wait $RIGHT_PID 2>/dev/null || true
LEFT_PID=""
RIGHT_PID=""

echo ""
if [[ -n "$SESSION_TEMP" ]]; then
    echo "  Session ended."
    offer_to_save_session
else
    echo "  Session ended. Alignment is at:"
    echo "  $ALIGNMENT_JSON"
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
