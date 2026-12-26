#!/usr/bin/env bash
# ==============================================================================
# dv_annotate.sh
# Watch a DV capture and mark glitches and chapters on its own timeline.
#
# With one .dv the capture plays alone in one window (annotate_alone, below):
# the marking keys and the files they write are the same as side by side, and
# nothing is aligned.
#
# With a second video of the same tape -- an older DVD transfer, another
# capture, or an enhanced copy -- the two play side by side. An independent
# second capture, such as a DVD made years earlier on different equipment,
# shows which dropouts and glitches are new and which were already on the
# tape: defects from tape degradation, a marginal deck, or a bad pass show up
# in one capture but not the other. Since the capture is being watched end to
# end for problems anyway, chapters are marked in the same pass rather than in
# a second full viewing later.
#
# Derived from dual_compare.sh: it keeps the three-phase alignment engine
# (audio-peak offset detection -> blink -> alignment.json) and the
# synchronized two-mpv playback, and adds the timeline marking described
# above. This tool makes that marking cheap and the records exact.
#
# Differences from dual_compare.sh:
#   * The DV is ALWAYS the right player, regardless of argument order, with
#     no override. The enhanced videos are built from the DV, so marks are
#     keyed to DV time, and the frame-exact z/x nudge must act on the DV --
#     nudging the DVD/.mpg file instead is unreliable, since its GOP
#     structure means a single-frame nudge can land on a boundary that
#     doesn't correspond to an actual one-frame shift.
#   * Two mark keys, each pausing BOTH players so they stay frame-aligned while
#     you type a note in the terminal, both recorded on the DV timeline:
#         g  glitch  -> glitches.tsv (8-col dropout_bookmarks.tsv shape, so
#                       examine_bookmarks.py replays it unchanged)
#         c  chapter -> chapters_raw.tsv (raw DV times) and chapters.txt
#                       (mkvmerge OGM-simple, sorted; apply to the enhanced
#                       MKV with: mkvmerge --chapters chapters.txt ...)
#     Canonical files live beside the DV file itself, in
#     <DV_DIR>/<DV_STEM>.annotations/ -- the same convention dv_trim.sh uses
#     for trim_record.json. There is no session-dir copy and no mirroring:
#     this is the only copy, since chapters/glitches are a property of the DV
#     file (always marked AFTER any trimming, against its own timeline), not
#     of any particular DV-vs-DVD comparison session.
#   * S saves the current live offset (after z/x/Z/X nudges) into alignment.json
#     as the scalar offset plus an {secs,offset} point, so drift corrections
#     accumulate piecewise for the DV-vs-DVD side-by-side comparison itself.
#     This offset is unrelated to chapters -- it never rebases
#     chapters_raw.tsv, which stays on the DV's own timeline throughout.
#
# Phase 1 — Audio peak detection (inlined find_peak() function, below)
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
#   Left video audio plays in the left channel, right video in the right
#   channel — with headphones, differences between the two sources are
#   immediately audible as events in one ear only.
#   The DV is always placed on the right regardless of argument order, with
#   no override (see Usage above).
#
# Usage:
#   dv_annotate.sh [OPTIONS] <capture.dv>
#   dv_annotate.sh [OPTIONS] <input> <input>
#
#   Given one .dv, it plays in one window. Given two inputs, it plays them
#   side by side in adjacent windows -- a left window and a right window --
#   so you can compare them while marking chapters and glitches on the DV's
#   timeline. The rest of this header describes the two-video session.
#
#   Exactly one of the two inputs must be a .dv file -- that one always ends
#   up in the RIGHT window (frame-exact nudging only acts on that window),
#   regardless of which order you type the two arguments in. The other
#   input is a reference capture of the same tape (e.g. a 2008 DVD
#   transfer) to watch alongside the new DV capture, so defects specific to
#   one capture or the other (tape degradation, a marginal deck, a bad
#   pass) are visible by comparison rather than invisible when viewed
#   alone. Watching the two together also means the comparison pass and
#   the chapter-marking pass are the same viewing -- no separate side-by-
#   side review is needed afterward, halving the manual viewing time versus
#   doing them apart. It can be a DVD transfer as a raw .mpg/.mpeg, a DVD
#   ISO image (.iso), or another video file (.avi, .mkv, .mp4).
#
#   Order does not matter -- both of these do the same thing:
#     dv_annotate.sh capture.dv capture_2008.iso
#     dv_annotate.sh capture_2008.iso capture.dv
#   (the script reorders them itself, printing "[DV-right] ... swapping").
#   There is no option to override this: frame-exact nudging only works
#   correctly on the DV, since the DVD/.mpg file's GOP structure makes a
#   reliable single-frame nudge impossible on it.
#
#   ISO inputs are mounted via udisksctl (no sudo), the content VOBs are
#   concatenated to MPEG-2 beside the source ISO (same convention as
#   dvd_extract.sh -- one location for "the mpg extracted from this disc"
#   regardless of which tool did the extracting), then unmounted — nothing
#   is left mounted afterward.
#
# Options:
#   --aligned           Declare that both inputs are already time-aligned
#                       (same start point, zero offset). Creates alignment.json
#                       with offset=0 if one does not yet exist, then jumps
#                       straight to phase 3. Ideal for comparing an original
#                       capture against an upscaled or processed version.
#                       A copy whose source is found is aligned from it
#                       instead (below), and that alignment is the one kept.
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
#                       hh:mm:ss). Used with --resume to continue a session.
#   --left-label LABEL  Display label for left input (default: filename stem)
#   --right-label LABEL Display label for right input (default: filename stem)
#   --blink PATH        Path to blink_compare.sh (default: compare/ alongside
#                       the dv/ directory containing this script)
#   --blink-frames N    Number of frames extracted for the phase-2 blink
#                       comparator (default: 60). Increase when the default
#                       window does not contain a clean alignment point.
#
# Phase 3 controls (mpv):
#   Space       Pause / resume both.  On resume, reconciles any pending
#               DV-hunt state first (see , . below).  While mid MPEG-inspect
#               (< >, below), Space instead plays/pauses the MPEG ALONE --
#               the DV stays frozen -- so you can actually watch the MPEG
#               scan by at speed looking for a glitch, rather than being
#               limited to single-frame </> stepping.  Marking a note (g/c)
#               never auto-resumes playback; it only reconciles alignment
#               if needed and leaves both paused, so a series of marks can
#               be taken back-to-back without playback drifting between them.
#   Left/Right  Seek back / forward 5 seconds in both.  Temporarily pauses
#               both while they settle, then restores prior playback.  While mid
#               MPEG-inspect (< >, below), seeks the MPEG ALONE instead --
#               the practical way to get past a GOP boundary that </>
#               can't reliably back up over (see below).
#   Down/Up     Seek back / forward 1 minute in both
#   Shift+PgDn/Shift+PgUp  Seek back / forward 10 minutes in both
#   , / .       Step the DV back / forward one frame, hunting for a chapter
#               or glitch point.  The MPEG is left completely frozen -- step
#               back and forth as much as needed; the MPEG is reconciled
#               with a single seek only when you resume (Space).
#   < / >       Step the MPEG back / forward one frame to check whether a
#               DV-visible glitch is also present in the MPEG capture.  The
#               DV is never touched.  Backward stepping across a GOP
#               boundary is unreliable (an mpv/ffmpeg decoder limitation on
#               GOP-encoded MPEG-2, not fixable here) -- use Left to jump back
#               a few seconds with a normal seek instead (GOP boundaries
#               aren't a problem for seeking, only for frame-back-step),
#               then fine-tune with </> or by playing (Space).  'r'
#               restores the MPEG to its pre-inspection position -- the
#               position while inspecting is never used for anything else.
#   r           Restore the MPEG to where MPEG-inspect (< >) started, and
#               return Space to its normal dual-pause/resume meaning.
#   z / x       Nudge right video back / forward 1 frame (fine alignment)
#   Z / X       Nudge right video back / forward 2 seconds (coarse, crosses GOP)
#   =           Re-sync to the drift model's offset (reloaded fresh from
#               alignment.json each press, so mid-session 'S' saves count):
#               hold the DV, snap the DVD back to it, and reset the offset
#               bookkeeping.  Prompts for confirmation first if this would
#               discard more than half a frame of accumulated
#               nudge/frame-step adjustment that was never saved with 'S'.
#   t           Toggle half speed (0.5x) / normal on both players
#   g           Mark a glitch at the current DV time (pauses both, prompts note)
#   c           Mark a chapter at the current DV time (pauses both, prompts title)
#   e           Edit the title of the chapter containing the current DV time
#   Delete      Delete the chapter containing the current DV time (confirms)
#   PgUp/PgDn   Jump to the previous / next chapter and remain paused
#   S / s       Save current offset to alignment.json (after nudging out drift;
#               requires pause -- refuses while playing)
#   a           Mute / unmute this window only
#   m / M       Mute both / Unmute both
#   q           Quit both windows
#
# The full keybinding reference is always visible in each window's title
# bar (see update_title() below) -- not duplicated in-video, since the
# title bar never overlaps picture content the way an on-screen overlay
# can on sources with no black letterbox margin.
#
# mpv's built-in default key/mouse bindings, the on-screen controller (OSC,
# the hoverable mouse UI), and any personal ~/.config/mpv/input.conf are all
# disabled for both Phase 3 windows -- only the bindings listed above do
# anything.  This is deliberate: an accidental mouse-wheel volume change is
# harmless, but an accidental OSC seekbar click or an unbound key's default
# seek/fullscreen/etc. action fires on whichever single window has focus,
# with nothing here to notice or correct for it -- silent desync, same
# class of problem as the sync-critical keys below being forced overrides.
#
# Dependencies: mpv, ffmpeg, ffprobe, python3, xdg-open, socat, udisksctl (ISO mount);
#               NumPy (python3-numpy) to align an enhanced copy by its source
#
# Session directory: named from input filename stems joined with _vs_
#   e.g. compare_dvd_transfer_vs_capture/
# ==============================================================================

# The outer brace group forces Bash to parse the main() definition, its
# invocation, and the end of the file before executing anything inside it.
# This matters when the installed script is replaced during a long session:
# after main() returns, Bash has no unread script text at a stale file offset.
# Atomic file replacement is still preferred, but an in-place rewrite can no
# longer make this invocation interpret fragments of the new file as commands.
{
main() {
ORIGINAL_ARGS=("$@")
set -euo pipefail

SCRIPT_VERSION="1.0.0"
ALIGNMENT_PROVENANCE_REVISION="resume-left-v4-fixed-target-preroll"

# Derived from dual_compare.sh. SCRIPT_VERSION (above) is the single
# version string used everywhere -- terminal banner, alignment.json's
# saved_by field, and the mpv-startup log line -- rather than tracking a
# separate constant here that could drift out of sync with it.

# readlink -f resolves through symlinks first, so this still finds the real
# script directory when invoked via a symlink, e.g. from ~/bin -- not just
# when run directly from wherever the script actually lives.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# blink_compare.sh lives in the compare/ directory alongside this script's
# dv/ directory. If that relationship changes, --blink PATH overrides this
# default explicitly.
UTILS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ------------------------------------------------------------------------------
# Defaults
# ------------------------------------------------------------------------------
ALIGNED=""         # set to 1 with --aligned to skip phases 1 & 2 with offset=0
RESUME_DIR=""
START_TIME="0"
HOLD_RIGHT_AT_START=""
LEFT_LABEL_OVERRIDE=""
RIGHT_LABEL_OVERRIDE=""
BLINK_SCRIPT="${UTILS_DIR}/compare/blink_compare.sh"
# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
COMPARE_DIR="$(run_root "$PRESERVATION_ROOT")"
COMPARE_EXPLICIT=false
PEAK_WINDOW=60
BLINK_FRAMES=60     # frames extracted for phase-2 blink comparator; raise with --blink-frames if
                    # the default window is too narrow to find a clean alignment point
SOFTWARE_RENDER=""  # set to 1 with --software-render to use x11 vo (safe with CUDA pipelines)
REALIGN_THRESHOLD=15  # minutes from last calibration before offering blink realign on resume
DISPLAY_SCREEN=""   # xrandr output name to place mpv windows on (e.g. HDMI-1, DP-1);
                    # default is the primary display.  Use --screen to override.
NO_DEINTERLACE=""   # set to 1 with --no-deinterlace to suppress automatic bwdif filter
DEBUG_MODE=""       # set to 1 with --debug: keep the session's terminal output
                    # (run.log), every player event in the player log, and,
                    # side by side, the verbose offset/sync lines. Otherwise the
                    # player log holds errors only: nothing reads the rest.
MPEG_HR_SEEK_PREROLL=15 # match blink's fixed target-relative decoder history

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
usage() {
    cat << 'EOF'
Usage:
  dv_annotate.sh [OPTIONS] CAPTURE.dv
  dv_annotate.sh [OPTIONS] INPUT INPUT

Description:
  Watch a DV capture and mark glitches and chapters on its own timeline,
  in one viewing. The marks are kept beside the DV, in
  <stem>.annotations/ (glitches.tsv, chapters_raw.tsv, chapters.txt).

  Given one .dv file, it plays in a single window.

  Given a second video of the same tape as well, the two play side by
  side in adjacent windows, so a defect in one copy but not the other
  shows up by comparison. The second video can be an older transfer
  (a DVD .mpg/.mpeg or .iso image), another capture, or an enhanced copy
  of the DV (.avi, .mkv, .mp4). Exactly one input must be the .dv; it
  always ends up in the RIGHT window (frame-exact nudging only acts on
  that window), whichever order the two are given in:
    dv_annotate.sh capture.dv capture_2008.iso
    dv_annotate.sh capture_2008.iso capture.dv

Arguments:
  CAPTURE.dv          The DV capture to watch and mark.
  INPUT INPUT         One DV capture and one other video of the same tape.
                      The DV is always displayed on the right and annotated
                      in its own timeline.

Options:
  --resume DIR        Continue the session in DIR. With one DV, playback starts
                      where that session stopped (--start TIME starts
                      somewhere else). With two videos, skip phases 1 & 2 and
                      read the existing alignment.json from DIR.
                      Whenever either input's <stem>.annotations/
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
  --start TIME        Start playback at TIME (seconds, mm:ss or hh:mm:ss); with
                      two videos, use with --resume.
  --compare-dir DIR   Base directory for session output. Default:
                      $VIDEO_PRESERVATION_ROOT/non-ai, or
                      ~/VideoPreservation/non-ai when the environment
                      variable is unset. The root or this child may be a symlink.
  --software-render       Use x11 software rendering (no GPU). Safe to run alongside
                          CUDA pipelines. Default is GPU rendering (--vo=gpu).
  --no-deinterlace        Suppress automatic bwdif deinterlacing. By default each
                          input is probed and bwdif is applied when interlacing is
                          detected, matching normal viewer behaviour. Use this flag
                          to inspect the raw interlaced signal.
  --screen NAME           xrandr output name to place mpv windows on (e.g. HDMI-1,
                          DP-1, DP-2). Default: primary display. Run 'xrandr' to
                          list connected outputs and their names.
  --debug                 Keep logs for diagnosing a problem: the session's
                          terminal output (run.log in its run folder), each key
                          press in the player log and, side by side, detailed
                          offset and sync lines. Without it, the player log
                          (mpv_annotate.log, or mpv_dual.log side by side)
                          holds only errors, such as a mark or offset that
                          could not be saved, and exists only if there were any.
  -h, --help              Show this help and exit.
  -V, --version           Show the script version and exit.

Options for two videos (refused with one DV):
  --aligned           Skip phases 1 & 2; treat inputs as time-aligned (offset=0).
                      Writes alignment.json if absent, then jumps to playback.
                      Ideal for original vs upscaled/processed comparisons.
                      A copy whose source is found is aligned from it instead.
  --left-label LABEL  Display label for left input
  --right-label LABEL Display label for right input
  --realign-threshold N   Minutes from last blink calibration before offering to
                          realign on resume. Default: 15. Set 0 to always prompt.
  --blink-frames N        Number of frames extracted for phase-2 blink comparator.
                          Default: 60. Increase when the default window is too
                          narrow to find a clean alignment point.

Controls with one DV:
  Space   Pause/resume
  Left/Right   Seek ±5s    Down/Up   Seek ±1min    Shift+PgDn/PgUp  Seek ±10min
  , / .   Step one frame back / forward
  t       Toggle half speed (0.5x) / normal
  g       Mark a glitch at the current time (prompts for a note)
  c       Mark a chapter at the current time (prompts for a title)
  e       Edit the current chapter title    Delete   Delete current chapter
  PgUp/PgDn  Jump to previous/next chapter and remain paused
  Marking (g/c) never auto-resumes playback -- stays paused for the next mark
  a       Mute/unmute    m / M   Mute / Unmute
  h       Toggle concise on-screen help
  q       Quit
  The keys that align or inspect against a second video (z/x, Z/X, =, S,
  </>, r) only say so.

Controls with two videos:
  Space   Pause/resume both (MPEG-only play/pause while mid MPEG-inspect)
  Left/Right   Seek ±5s in both    Down/Up   Seek ±1min in both
  Shift+PgDn/PgUp  Seek ±10min in both
          (dual seeks pause while settling, then restore prior playback)
  , / .   DV-hunt ±1 frame (MPEG frozen, reconciled on resume)
  < / >   MPEG-inspect ±1 frame (DV untouched); Space to actually play it
  Navigation keys seek MPEG alone during inspect -- use Left/Right to skip a GOP
  r       Restore MPEG after inspect, return Space to normal
  z / x   Nudge DV ±1 frame     Z / X   Nudge DV ±2s (coarse)
  =       Re-sync to drift model (confirms first if it would discard nudges)
  t       Toggle half speed (0.5x) / normal on both players
  g       Mark a glitch at the current DV time (prompts for a note)
  c       Mark a chapter at the current DV time (prompts for a title)
  e       Edit the current chapter title    Delete   Delete current chapter
  PgUp/PgDn  Jump to previous/next chapter and remain paused
  Marking (g/c) never auto-resumes playback -- stays paused for the next mark
  S / s   Save current offset to alignment.json (after nudging out drift;
          requires pause -- refuses while playing)
  a       Mute/unmute this window only      m / M   Mute both / Unmute both
  h       Toggle concise on-screen help
  q       Quit both

  (This full reference is also shown in each window's title bar at all
  times -- see window title.)

Audio: left video → left ear (mono mix), right video → right ear (mono mix).
       The DV is always on the right (frame-exact nudging only works on it).
       With headphones, differences between sources are audible in one ear.

Examples:
  dv_annotate.sh capture.dv
  dv_annotate.sh --resume SESSION_DIR capture.dv
  dv_annotate.sh reference.mpg capture.dv
  dv_annotate.sh --resume SESSION_DIR --start 01:30:00 reference.mpg capture.dv

Dependencies:
  mpv, ffmpeg, ffprobe, python3 and zenity. Two videos also need xdg-open,
  socat, and udisksctl when an ISO input is used. Aligning an enhanced copy
  by its source uses NumPy (python3-numpy); without it the copy is aligned
  in the session instead.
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
START_GIVEN=false
PAIR_OPTIONS=()     # options that act on a second video; refused with one input
while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --aligned)      ALIGNED=1; PAIR_OPTIONS+=("$1"); shift   ;;
        --resume)       (( $# >= 2 )) || usage_error "--resume requires a directory"; RESUME_DIR="$2"; shift 2 ;;
        --start)        (( $# >= 2 )) || usage_error "--start requires a time"; START_TIME="$2"; START_GIVEN=true; shift 2 ;;
        --compare-dir)  (( $# >= 2 )) || usage_error "--compare-dir requires a directory"; COMPARE_DIR="$2"; COMPARE_EXPLICIT=true; shift 2 ;;
        --left-label)   (( $# >= 2 )) || usage_error "--left-label requires a label"; LEFT_LABEL_OVERRIDE="$2"; PAIR_OPTIONS+=("$1"); shift 2 ;;
        --right-label)  (( $# >= 2 )) || usage_error "--right-label requires a label"; RIGHT_LABEL_OVERRIDE="$2"; PAIR_OPTIONS+=("$1"); shift 2 ;;
        --blink)            (( $# >= 2 )) || usage_error "--blink requires a path"; BLINK_SCRIPT="$2"; PAIR_OPTIONS+=("$1"); shift 2 ;;
        --software-render)      SOFTWARE_RENDER=1;                shift   ;;
        --no-deinterlace)       NO_DEINTERLACE=1;                 shift   ;;
        --debug)                DEBUG_MODE=1;                     shift   ;;
        --screen)               (( $# >= 2 )) || usage_error "--screen requires a display name"; DISPLAY_SCREEN="$2"; shift 2 ;;
        --realign-threshold)    (( $# >= 2 )) || usage_error "--realign-threshold requires a number"; REALIGN_THRESHOLD="$2"; PAIR_OPTIONS+=("$1"); shift 2 ;;
        --blink-frames)         (( $# >= 2 )) || usage_error "--blink-frames requires a number"; BLINK_FRAMES="$2"; PAIR_OPTIONS+=("$1"); shift 2 ;;
        --help|-h)      usage; exit 0 ;;
        --version|-V)   printf 'dv_annotate.sh %s\n' "$SCRIPT_VERSION"; exit 0 ;;
        --) shift; INPUT_ARGS+=("$@"); break ;;
        -*) usage_error "unknown option: $1" ;;
        *)  INPUT_ARGS+=("$1"); shift ;;
    esac
done

# One .dv plays alone in one window; a .dv and a second video of the same tape
# play side by side.
ALONE=""
case ${#INPUT_ARGS[@]} in
    1) ALONE=1 ;;
    2) ;;
    *) usage_error "give one .dv capture, or a .dv capture and a second video of the same tape" ;;
esac

if [[ -n "$ALONE" ]]; then
    (( ${#PAIR_OPTIONS[@]} == 0 )) \
        || usage_error "${PAIR_OPTIONS[0]} works with a second video; with one .dv there is nothing to align or label against"
    if [[ "${INPUT_ARGS[0],,}" != *.dv ]]; then
        echo "[ERROR] A single input must be a .dv capture." >&2
        echo "        dv_annotate.sh marks chapters and glitches on a DV capture's" >&2
        echo "        own timeline. Given: ${INPUT_ARGS[0]}" >&2
        echo "        To compare it with a DV capture of the same tape, give both files." >&2
        exit 1
    fi
fi

LEFT_RAW="${INPUT_ARGS[0]}"
RIGHT_RAW="${INPUT_ARGS[1]:-}"

# ------------------------------------------------------------------------------
# Exactly one input must be a .dv file -- DV always on the right, no override.
#
# This script's whole purpose is marking chapters/glitches on a DV capture's
# own timeline by comparing it against a reference (DVD .mpg/.mpeg, .iso, or
# other video file). Without a .dv input there is no DV timeline to record
# against, and with two .dv inputs there's no reference to compare against
# -- both are hard errors, not warnings, since continuing would silently
# produce annotations that don't mean what this tool's other scripts
# (dv_trim.sh, chapters.sh) expect them to mean.
#
# Marks are recorded on the DV timeline (the enhanced videos are built from the
# DV), and the frame-exact z/x nudge acts on the right video, so the DV must be
# the right input no matter which order the two files were given on the command
# line.  Detect the .dv argument and, if it landed on the left, swap the pair so
# DVD/.iso/.mpg -> left and .dv -> right.  Everything downstream (audio-peak
# detection, blink, alignment.json offset = LEFT - RIGHT, playback) then stays
# consistent with DVD-left / DV-right.
#
# There is deliberately no override for the DV-right placement itself: nudge_
# right() always nudges whichever file sits in the right pane, with no
# conditional logic based on which input is the DV. Nudging the DVD/.mpg file
# instead of the DV is not just unnecessary but actively wrong -- the mpg's
# GOP structure means a frame-by-frame nudge can land on a frame boundary
# that doesn't correspond to a real single-frame shift, so the one thing the
# nudge keys exist for only works correctly when the DV is on the right.
# ------------------------------------------------------------------------------
if [[ -n "$ALONE" ]]; then
    :   # checked above: the one input is the .dv
elif [[ "${LEFT_RAW,,}" == *.dv && "${RIGHT_RAW,,}" == *.dv ]]; then
    echo "[ERROR] Both inputs are .dv files." >&2
    echo "        dv_annotate.sh annotates one .dv capture against a non-DV" >&2
    echo "        reference (DVD .mpg/.mpeg, .iso, or other video file)." >&2
    echo "        Given: $LEFT_RAW and $RIGHT_RAW" >&2
    exit 1
elif [[ "${LEFT_RAW,,}" == *.dv && "${RIGHT_RAW,,}" != *.dv ]]; then
    echo "  [DV-right] .dv given as left input — swapping so DV is on the right."
    TMP_RAW="$LEFT_RAW"; LEFT_RAW="$RIGHT_RAW"; RIGHT_RAW="$TMP_RAW"
elif [[ "${LEFT_RAW,,}" != *.dv && "${RIGHT_RAW,,}" != *.dv ]]; then
    echo "[ERROR] Neither input is a .dv file." >&2
    echo "        dv_annotate.sh marks chapters and glitches on a DV capture's" >&2
    echo "        own timeline -- without a .dv input there is no DV timeline" >&2
    echo "        to record them against, so this script refuses to run." >&2
    echo "        Given: $LEFT_RAW and $RIGHT_RAW" >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Dependency checks
#
# All required tools are checked upfront and ALL failures are reported together
# (not just the first one found), so a single run tells you everything you need
# to install. There is no quiet/degraded fallback for a missing tool anywhere
# in this script: socat and zenity are both hard requirements here, since the
# Lua IPC (socat) and mark-note popups (zenity) are central to phase 3, not
# optional extras.
# ------------------------------------------------------------------------------
MISSING_DEPS=()
check_dep() {
    if ! command -v "$1" >/dev/null 2>&1; then
        MISSING_DEPS+=("$1 (sudo apt install $2)")
    fi
}

check_dep mpv       mpv
check_dep ffmpeg    ffmpeg
check_dep ffprobe   ffmpeg
check_dep python3   python3
check_dep zenity    zenity
# xdg-open shows the blink comparator and socat carries the two windows' IPC;
# one window has nothing to align and no peer to reach.
if [[ -z "$ALONE" ]]; then
    check_dep xdg-open  xdg-utils
    check_dep socat     socat
fi

# Sibling script: blink_compare.sh is required for phases 1 & 2 (initial
# alignment). Not needed when resuming a session, since --resume skips
# straight to phase 3 with an existing alignment.json, nor for one .dv,
# which has nothing to align.
if [[ -z "$ALONE" && -z "$RESUME_DIR" && ! -x "$BLINK_SCRIPT" ]]; then
    MISSING_DEPS+=("blink_compare.sh not found or not executable: $BLINK_SCRIPT (use --blink PATH)")
fi

if [[ "${#MISSING_DEPS[@]}" -gt 0 ]]; then
    echo "[ERROR] Missing required tool(s):"
    for dep in "${MISSING_DEPS[@]}"; do
        echo "        - $dep"
    done
    exit 1
fi

# ------------------------------------------------------------------------------
# Helper: check_alignment_json
# Checks SESSION_DIR and ~/Downloads/ for alignment.json, moves if found in
# Downloads. Used both in phase 2 polling and after realign on resume.
#
# The browser-side blink comparator writes alignment.json itself (via a
# download), so it has no way to know LEFT_FILE/RIGHT_FILE's sizes -- those
# are patched in immediately after adoption so every adoption path (this
# function, and the duplicate inline Downloads check further below) ends up
# with a size-stamped file, which the staleness guard near SESSION_DIR (and
# any future run of this script) depends on to detect a post-trim reuse.
# ------------------------------------------------------------------------------
stamp_alignment_file_sizes() {
    python3 -c "
import json, os, sys
path = sys.argv[1]
try:
    d = json.load(open(path))
    try:
        d['left_file_size'] = os.path.getsize(sys.argv[2])
    except OSError:
        pass
    try:
        d['right_file_size'] = os.path.getsize(sys.argv[3])
    except OSError:
        pass
    tmp = path + '.tmp'
    json.dump(d, open(tmp, 'w'), indent=2)
    os.replace(tmp, path)
except Exception:
    pass
" "${ALIGNMENT_JSON}" "${LEFT_FILE}" "${RIGHT_FILE}" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Helper: merge_alignment_from INCOMING
# Adopt a browser-saved alignment.json (blink's Save Offset download) into
# the session file by MERGE, not wholesale replacement.  The browser file
# is a snapshot of the alignment state at the moment its blink page was
# generated: adopting it verbatim resurrects offset_points that were since
# replaced and erases points saved since -- any still-open older blink tab
# can silently do both with one click.  Merge rule: the session file's
# accumulated points are the base; the incoming file contributes only its
# measurement (offset + aligned_at*), which replaces any point within 5s
# and is appended with provenance stamps.  No session file -> plain move.
merge_alignment_from() {
    local incoming="$1"
    if [[ ! -f "$ALIGNMENT_JSON" ]]; then
        mv "$incoming" "$ALIGNMENT_JSON"
        echo "  [merge] No existing session file — adopted incoming directly."
        return
    fi
    python3 - "$incoming" "$ALIGNMENT_JSON" "$SCRIPT_VERSION" \
        "$ALIGNMENT_PROVENANCE_REVISION" << 'PYEOF' && rm -f "$incoming"
import sys, json, datetime
inc_path, ses_path, ver, revision = sys.argv[1:]
inc = json.load(open(inc_path))
ses = json.load(open(ses_path))

# --- Before snapshot ---
pts_before = ses.get("offset_points") or []
print("  [merge] Incoming offset=%.4f at secs=%.3f" % (
    float(inc.get("offset", 0)), float(inc.get("aligned_at_secs", 0))), flush=True)
print("  [merge] BEFORE: %d point(s):" % len(pts_before), flush=True)
for p in sorted(pts_before, key=lambda p: float(p.get("secs", 0))):
    print("       %8.1fs  offset=%.4f  %s" % (
        float(p.get("secs", 0)), float(p.get("offset", 0)),
        p.get("saved_by", "")), flush=True)

lsecs = float(inc.get("aligned_at_secs", 0))
off = round(float(inc.get("offset", 0)), 6)
for k in ("offset", "aligned_at", "aligned_at_secs", "aligned_by"):
    if k in inc:
        ses[k] = inc[k]
pts = ses.get("offset_points") or []
pts = [p for p in pts if abs(float(p.get("secs", 0)) - lsecs) > 5.0]
pts.append({"secs": round(lsecs, 6), "offset": round(off, 6),
            "saved_at": datetime.datetime.now(datetime.timezone.utc)
                        .strftime("%Y-%m-%dT%H:%M:%SZ"),
            "saved_by": "blink merge " + ver + " " + revision})
pts.sort(key=lambda p: p["secs"])
ses["offset_points"] = pts

# --- After snapshot ---
print("  [merge] AFTER:  %d point(s):" % len(pts), flush=True)
for p in pts:
    print("       %8.1fs  offset=%.4f  %s" % (
        float(p.get("secs", 0)), float(p.get("offset", 0)),
        p.get("saved_by", "")), flush=True)

json.dump(ses, open(ses_path, "w"), indent=2)
PYEOF
}

check_alignment_json() {
    # A freshly downloaded alignment.json wins over an existing session file
    # when it is NEWER (same rule as the resume-path realign check further
    # below).  Without this, re-running alignment in a session directory
    # that still holds an alignment.json silently ignores the browser save:
    # the poll short-circuits on the stale session file, the old offset is
    # "confirmed", and cleanup() then deletes the fresh download on exit.
    local dl="${HOME}/Downloads/alignment.json"
    if [[ -f "$dl" && ( ! -f "$ALIGNMENT_JSON" || "$dl" -nt "$ALIGNMENT_JSON" ) ]]; then
        merge_alignment_from "$dl"
        stamp_alignment_file_sizes
        echo "  Merged alignment.json from ~/Downloads/ into session file."
    fi
    [[ -f "$ALIGNMENT_JSON" ]]
}

# ------------------------------------------------------------------------------
# Helper: retire_stale_alignment
# Renames the session alignment.json to alignment.json.prev before a
# re-run of phases 1 & 2, so the Phase 2 poll genuinely waits for the new
# browser save (and a forgotten Save Offset click is caught by the poll's
# 30s timeout menu instead of silently reusing the old offset).  The old
# file is kept as .prev rather than deleted, for manual recovery.
# ------------------------------------------------------------------------------
retire_stale_alignment() {
    if [[ -f "$ALIGNMENT_JSON" ]]; then
        mv "$ALIGNMENT_JSON" "${ALIGNMENT_JSON}.prev"
        echo "  Previous alignment kept as $(basename "$ALIGNMENT_JSON").prev"
    fi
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
    # empty and an empty START_SECS propagated silently into the LEFT_START/
    # RIGHT_START math, sending playback to a wrong position with no visible
    # error -- confirmed directly: this was the actual cause of a session
    # where a typed "--start TIME" silently landed playback away from the
    # real resume point instead of failing loudly.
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

# Return the first video stream's average frame rate as a decimal.  Offset
# distances shown in frames must follow the actual input rate rather than an
# assumed NTSC rate. For DV it is r_frame_rate: FFmpeg reports a raw DV
# stream's average rate as its 1/60000 time base, and DV runs at a constant
# rate.
probe_fps_decimal() {
    local FILE="$1" RATE
    RATE=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name,r_frame_rate,avg_frame_rate \
        -of default=noprint_wrappers=1 "$FILE" 2>/dev/null |
        awk -F= '{ v[$1] = $2 }
            END { print (v["codec_name"] == "dvvideo" ? v["r_frame_rate"] : v["avg_frame_rate"]) }' \
        || true)
    [[ -n "$RATE" && "$RATE" != "0/0" ]] || return 1
    awk -v rate="$RATE" 'BEGIN {
        split(rate, p, "/")
        if (p[2] == 0) exit 1
        printf "%.9f", p[1] / p[2]
    }'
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
    TMPFILE=$(mktemp /tmp/dual_peak_XXXXXX.txt)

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
    python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))' \
        "$START" "$PEAK_TIME"
}

# ------------------------------------------------------------------------------
# Write helper.
#
# The Lua mark handlers (in mpv) take the note via a zenity popup, then invoke
# this helper to write the record. Keeping the writers here -- rather than in
# Lua -- reuses the tested bash/python logic and keeps all file formats in
# one place. Paths are read from the environment (exported onto the mpv
# launch below and inherited through io.popen), so the helper body needs no
# shell-expansion and is emitted with a quoted heredoc.
#
# Usage:  dv_write.sh glitch  <dv_secs> <note>
#         dv_write.sh chapter <dv_secs> <title>
#         dv_write.sh edit    <dv_secs> <new_title>
#         dv_write.sh delete  <dv_secs>
#         dv_write.sh offset  <left_secs> <offset>
# ------------------------------------------------------------------------------
make_write_helper() {
    WRITE_HELPER=$(mktemp /tmp/dv_annotate_write_XXXXXX.sh)
    cat > "$WRITE_HELPER" << 'HELPEREOF'
#!/usr/bin/env bash
# Generated by dv_annotate.sh — writes annotation records from the mpv Lua.
# All output paths come from the environment (DV_ANN_*).
set -euo pipefail

secs_to_tc() {
    python3 -c "
import sys
s=float(sys.argv[1]); h=int(s//3600); m=int((s%3600)//60); x=s%60
print(f'{h:02d}:{m:02d}:{x:06.3f}')" "$1"
}

write_glitch() {
    local secs="$1" note="$2" tc now
    tc=$(secs_to_tc "$secs")
    now=$(date '+%Y-%m-%d %H:%M:%S')
    if [[ ! -f "$DV_ANN_GLITCH_TSV" ]]; then
        printf 'recorded_at\tlabel\tsource_file\tposition\tposition_seconds\tevent_type\tevent_delta_s\tnote\n' \
            > "$DV_ANN_GLITCH_TSV"
    fi
    printf '%s\t%s\t%s\t%s\t%.6f\t%s\t%s\t%s\n' \
        "$now" "$DV_ANN_DV_STEM" "$DV_ANN_DV_FILE" "$tc" "$secs" "manual" "-" "$note" \
        >> "$DV_ANN_GLITCH_TSV"
}

write_chapter() {
    local secs="$1" title="$2" tc
    tc=$(secs_to_tc "$secs")
    if [[ ! -f "$DV_ANN_CHAPTERS_RAW" ]]; then
        printf 'dv_secs\ttc\ttitle\n' > "$DV_ANN_CHAPTERS_RAW"
    fi
    printf '%s\t%s\t%s\n' "$secs" "$tc" "$title" >> "$DV_ANN_CHAPTERS_RAW"
    python3 - "$DV_ANN_CHAPTERS_RAW" "$DV_ANN_CHAPTERS_TXT" << 'PYEOF'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3:
            continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs // 3600); m = int((secs % 3600) // 60); s = secs % 60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PYEOF
}

modify_chapter() {
    local mode="$1" secs="$2" title="${3:-}"
    python3 - "$mode" "$secs" "$title" \
        "$DV_ANN_CHAPTERS_RAW" "$DV_ANN_CHAPTERS_TXT" << 'PYEOF'
import os, sys
mode, target, title, raw, out = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        parts = line.rstrip("\n").split("\t", 2)
        if len(parts) == 3:
            rows.append([float(parts[0]), parts[1], parts[2]])
matches = [i for i, row in enumerate(rows) if abs(row[0] - target) < 0.001]
if not matches:
    raise SystemExit("chapter timestamp not found")
i = matches[0]
if mode == "edit":
    rows[i][2] = title
elif mode == "delete":
    del rows[i]
else:
    raise SystemExit("unknown chapter modification")
rows.sort(key=lambda row: row[0])
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, chapter_title in rows:
        f.write(f"{secs:.6f}\t{tc}\t{chapter_title}\n")
os.replace(tmp, raw)
tmp = out + ".tmp"
with open(tmp, "w") as f:
    for n, (secs, _tc, chapter_title) in enumerate(rows, 1):
        h = int(secs // 3600); m = int((secs % 3600) // 60); s = secs % 60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (n, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (n, chapter_title))
os.replace(tmp, out)
PYEOF
}

save_offset_to_alignment() {
    python3 - "$DV_ANN_ALIGNMENT_JSON" "$1" "$2" "$DV_ANN_LEFT_FILE" "$DV_ANN_RIGHT_FILE" << 'PYEOF'
import sys, json, os, datetime
path, lsecs, off = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
left_file, right_file = sys.argv[4], sys.argv[5]
try:
    d = json.load(open(path))
except Exception:
    d = {}

# --- Before snapshot (to console, not log) ---
pts_before = d.get("offset_points") or []
n_before = len(pts_before)
print("  [S] Save offset %.4f at left=%.3f" % (off, lsecs), flush=True)
if pts_before:
    print("  [S] BEFORE: %d point(s):" % n_before, flush=True)
    for p in sorted(pts_before, key=lambda p: float(p.get("secs", 0))):
        print("       %8.1fs  offset=%.4f  %s" % (
            float(p.get("secs", 0)), float(p.get("offset", 0)),
            p.get("saved_by", "")), flush=True)
else:
    print("  [S] BEFORE: 0 points", flush=True)

# Keep the scalar fallback in sync with every saved calibration.  Resume-time
# blink setup uses the point model when possible, but this remains authoritative
# for older/single-point alignment files and other consumers of alignment.json.
d["offset"] = round(off, 6)
pts = list(pts_before)
# Replace any point within 5s of this position rather than accumulating
# near-duplicates from repeated 'S' presses in one fine-tuning session
# (same rule blink_compare.sh applies in its Save Offset handler).
pts = [p for p in pts if abs(float(p.get("secs", 0)) - lsecs) > 5.0]
# saved_at/saved_by record when and by which tool each point was measured,
# so points from before a bug fix (or from a different tool) can be
# identified and re-verified later.  The drift model reads only
# secs/offset and ignores these keys.
pts.append({"secs": round(lsecs, 6), "offset": round(off, 6),
            "saved_at": datetime.datetime.now(datetime.timezone.utc)
                        .strftime("%Y-%m-%dT%H:%M:%SZ"),
            "saved_by": "dv_annotate.sh " + os.environ.get("SCRIPT_VERSION", "unknown")})
pts.sort(key=lambda p: p["secs"])
d["offset_points"] = pts

# --- After snapshot ---
print("  [S] AFTER:  %d point(s):" % len(pts), flush=True)
for p in pts:
    print("       %8.1fs  offset=%.4f  %s" % (
        float(p.get("secs", 0)), float(p.get("offset", 0)),
        p.get("saved_by", "")), flush=True)

h = int(lsecs // 3600); m = int((lsecs % 3600) // 60); s = lsecs % 60
d["aligned_at"] = "%02d:%02d:%09.6f" % (h, m, s)
d["aligned_at_secs"] = round(lsecs, 6)
# Keep top-level provenance consistent with the save that just happened;
# leaving a stale "blink_compare.sh" here misattributes S-saved offsets.
d["aligned_by"] = "dv_annotate.sh"
# Recorded so a later run can tell whether either file has been trimmed
# (re-sized) since this alignment was saved -- see the staleness guard
# around SESSION_DIR in the main script.
try:
    d["left_file_size"] = os.path.getsize(left_file)
except OSError:
    pass
try:
    d["right_file_size"] = os.path.getsize(right_file)
except OSError:
    pass
tmp = path + ".tmp"
json.dump(d, open(tmp, "w"), indent=2)
os.replace(tmp, path)
PYEOF
}

case "${1:-}" in
    glitch)  write_glitch  "$2" "$3" ;;
    chapter) write_chapter "$2" "$3" ;;
    edit)    modify_chapter edit "$2" "$3" ;;
    delete)  modify_chapter delete "$2" ;;
    offset)  save_offset_to_alignment "$2" "$3" ;;
    *) echo "dv_write: unknown command '${1:-}'" >&2; exit 2 ;;
esac
HELPEREOF
    chmod +x "$WRITE_HELPER"
}

# ------------------------------------------------------------------------------
# Load existing mark times (DV timeline) for the red on-screen marker overlay.
#
# Marks from earlier runs live in the DV's own <DV_STEM>.annotations/ files;
# read their DV times (glitches.tsv position_seconds + chapters_raw.tsv
# dv_secs) so the overlay can flag them on resume.  Marks made live this
# session are added to the overlay by the Lua itself.  Result is a
# ';'-joined sorted list passed to the players (DUAL_MARKS side by side,
# SOLO_MARKS for one DV); the DV compares directly, the DVD side maps each
# time through the live offset.
# ------------------------------------------------------------------------------
load_mark_times() {
    python3 - "$GLITCH_TSV" "$CHAPTERS_RAW" << 'PYEOF'
import sys, os
times = []
for path, col in ((sys.argv[1], "position_seconds"), (sys.argv[2], "dv_secs")):
    if not os.path.exists(path):
        continue
    with open(path) as f:
        header = f.readline().rstrip("\n").split("\t")
        try:
            idx = header.index(col)
        except ValueError:
            continue
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) > idx:
                try:
                    times.append(float(p[idx]))
                except ValueError:
                    pass
print(";".join("%.6f" % t for t in sorted(set(times))))
PYEOF
}

# set_mpv_placed sets MPV_PLACED, the command that starts an mpv whose
# --geometry position is honoured. A Wayland compositor places every window
# itself and ignores that position. When an X display is also present
# (XWayland), mpv starts without WAYLAND_DISPLAY, so it opens X11 windows,
# which GNOME places where --geometry asks. env execs mpv, so $! is still
# mpv's own process.
set_mpv_placed() {
    MPV_PLACED=(mpv)
    if [[ -n "${WAYLAND_DISPLAY:-}" && -n "${DISPLAY:-}" ]]; then
        MPV_PLACED=(env -u WAYLAND_DISPLAY mpv)
    elif [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
        echo "  Windows: placed by the desktop; a Wayland session without XWayland gives no way to position them"
    fi
}

# Get screen dimensions and top-left origin for window placement.
# If --screen NAME was given, use that xrandr output; otherwise use the primary.
# xrandr output lines look like:
#   DP-2 connected 1920x1080+3840+0 (normal left inverted right x axis y axis)
# We capture WxH and the +X+Y origin so the mpv windows land on the right monitor.
screen_geometry() {
    python3 - "$DISPLAY_SCREEN" << 'PYEOF'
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
}

# ------------------------------------------------------------------------------
# One .dv: a single window for marking glitches and chapters on the capture's
# own timeline. The keys and the annotation files are those of a side-by-side
# session; there is no second video, so nothing is aligned. The session folder
# holds the saved position (resume.json), the key reference and the player's
# log; the marks live beside the DV, as they always do.
# ------------------------------------------------------------------------------
annotate_alone_cleanup() {
    local status=$?
    if (( status == 0 )) && [[ -n "${SESSION_RUN:-}" ]]; then
        run_manifest_finish "$SESSION_RUN" || true
    fi
    [[ -n "${LUA_SCRIPT:-}"   ]] && rm -f "$LUA_SCRIPT"
    [[ -n "${WRITE_HELPER:-}" ]] && rm -f "$WRITE_HELPER"
    [[ -n "${PLAYER_PID:-}"   ]] && kill "$PLAYER_PID" 2>/dev/null || true
    stty sane 2>/dev/null || true  # restore terminal if mpv left it in raw mode
}

annotate_alone() {
    local start_secs=0 start_note="" saved vf="" win_w win_h win_x
    trap annotate_alone_cleanup EXIT

    if [[ ! -f "$LEFT_RAW" ]]; then
        echo "[ERROR] DV capture not found: $LEFT_RAW" >&2
        return 1
    fi
    if ! $COMPARE_EXPLICIT; then mkdir -p -- "$COMPARE_DIR" || return 1; fi
    if [[ ! -d "$COMPARE_DIR" ]]; then
        echo "[ERROR] Compare directory not found: $COMPARE_DIR" >&2
        echo "  Use --compare-dir PATH to choose where the session folder goes." >&2
        return 1
    fi

    DV_FILE=$(realpath -m -- "$LEFT_RAW")
    DV_STEM=$(stem "$DV_FILE")
    DV_DIR=$(dirname -- "$DV_FILE")
    DV_ANNOTATIONS_DIR="${DV_DIR}/${DV_STEM}.annotations"
    GLITCH_TSV="${DV_ANNOTATIONS_DIR}/glitches.tsv"
    CHAPTERS_RAW="${DV_ANNOTATIONS_DIR}/chapters_raw.tsv"
    CHAPTERS_TXT="${DV_ANNOTATIONS_DIR}/chapters.txt"

    # Everything is checked before the session's run folder is made, so a
    # refused start leaves nothing behind. The marks are written beside the
    # DV: its folder must take them.
    if [[ -e "$DV_ANNOTATIONS_DIR" ]] && [[ ! -d "$DV_ANNOTATIONS_DIR" || ! -w "$DV_ANNOTATIONS_DIR" ]] \
       || [[ ! -e "$DV_ANNOTATIONS_DIR" && ! -w "$DV_DIR" ]]; then
        echo "[ERROR] The marks are kept beside the DV, in" >&2
        echo "          $DV_ANNOTATIONS_DIR" >&2
        echo "        and that cannot be written there (a read-only drive?)." >&2
        echo "        Copy the DV to a writable folder, or make this one writable," >&2
        echo "        and run again. Nothing was started." >&2
        return 1
    fi

    # The session folder is chosen as for two videos: --resume DIR, else a
    # stable name under an explicit --compare-dir, else a new run's artifacts.
    SESSION_DIR="${COMPARE_DIR}/annotate_${DV_STEM}"
    if [[ -n "$RESUME_DIR" ]]; then
        if [[ ! -d "$RESUME_DIR" ]]; then
            echo "[ERROR] --resume: no such session folder: $RESUME_DIR" >&2
            return 1
        fi
        if [[ -f "$RESUME_DIR/alignment.json" ]]; then
            echo "[ERROR] $RESUME_DIR is a side-by-side session: it holds alignment.json." >&2
            echo "        Give both of its videos to resume it." >&2
            return 1
        fi
        SESSION_DIR="$RESUME_DIR"
    fi
    python3 "${SCRIPT_DIR}/../lib/alignment_sidecar.py" session-folder "$SESSION_DIR" || return 1
    if [[ -n "$RESUME_DIR" && -f "$RESUME_DIR/../run.json" ]]; then
        SESSION_RUN=$(realpath -- "$RESUME_DIR/..")
    else
        SESSION_RUN="$(run_root "$PRESERVATION_ROOT")/$(run_make_id "annotate-${DV_STEM}")"
        if ! $COMPARE_EXPLICIT && [[ -z "$RESUME_DIR" ]]; then
            SESSION_DIR="$SESSION_RUN/artifacts"
        fi
    fi
    RESUME_JSON="${SESSION_DIR}/resume.json"

    # Where to start: --start, else where the last session in this folder
    # stopped, else the beginning.
    if $START_GIVEN; then
        start_secs=$(parse_time "$START_TIME")
        if [[ "$start_secs" == -* ]]; then
            echo "[ERROR] --start must not be negative: $START_TIME" >&2
            return 1
        fi
    elif [[ -f "$RESUME_JSON" ]]; then
        saved=$(python3 -c '
import json, sys
try:
    print(float(json.load(open(sys.argv[1]))["position_secs"]))
except Exception:
    print("")
' "$RESUME_JSON" 2>/dev/null || true)
        if [[ "$saved" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            start_secs=$saved
            start_note="  Resuming at $(format_tc "$start_secs"), where the last session in
  this folder stopped (--start TIME starts somewhere else)."
        fi
    fi

    run_create "$SESSION_RUN" >/dev/null || return 1
    run_manifest_init "$SESSION_RUN" annotation "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || return 1
    run_manifest_set "$SESSION_RUN" sources "$(run_json_array "$DV_FILE")" || return 1
    run_record_artifact "$SESSION_RUN" "$SESSION_DIR" || return 1
    if [[ -n "$DEBUG_MODE" ]]; then run_begin_log "$SESSION_RUN" || return 1; fi
    mkdir -p -- "$SESSION_DIR" "$DV_ANNOTATIONS_DIR"
    [[ -z "$start_note" ]] || printf '%s\n' "$start_note"

    # A DV picture is always interlaced (see probe_interlaced).
    [[ -n "$NO_DEINTERLACE" ]] || vf="bwdif"

    # One window, 4:3, the screen's full height less the taskbar, centred.
    read -r SCREEN_W SCREEN_H SCREEN_X SCREEN_Y < <(screen_geometry)
    set_mpv_placed
    win_h=$(( SCREEN_H - 60 ))
    win_w=$(( win_h * 4 / 3 ))
    (( win_w <= SCREEN_W )) || win_w=$SCREEN_W
    win_x=$(( SCREEN_X + (SCREEN_W - win_w) / 2 ))

    MARKS_DATA=$(load_mark_times)
    make_write_helper

    LUA_SCRIPT=$(mktemp /tmp/dv_annotate_alone_XXXXXX.lua)
    cat > "$LUA_SCRIPT" << 'LUAEOF'
-- dv_annotate_alone.lua
-- Loaded by dv_annotate.sh for one .dv: a single window for marking glitches
-- and chapters on the capture's own timeline. The keys and the files written
-- are those of a side-by-side session; a key that acts on a second video only
-- says so.

local label        = os.getenv("SOLO_LABEL")          or "DV"
local write_helper = os.getenv("SOLO_WRITE_HELPER")   or ""
local dialog       = os.getenv("SOLO_DIALOG")         or "zenity"
local resume_file  = os.getenv("SOLO_RESUME_FILE")    or ""
local log_file     = os.getenv("SOLO_LOG_FILE")       or ""
local debug_log    = (os.getenv("SOLO_DEBUG") or "") ~= ""
local chapters_raw = os.getenv("DV_ANN_CHAPTERS_RAW") or ""
local glitches_tsv = os.getenv("DV_ANN_GLITCH_TSV")   or ""
local script_ver   = os.getenv("SCRIPT_VERSION")      or "unknown"

-- The overlay turns red within RED_WINDOW seconds of a mark.
local RED_WINDOW = 0.5
local marks = {}
for tok in string.gmatch(os.getenv("SOLO_MARKS") or "", "[^;]+") do
    local v = tonumber(tok)
    if v then marks[#marks + 1] = v end
end
local chapter_cache, chapter_cache_at = {}, -1
local help_visible = false
local muted = false

-- The player log. Errors are always written to it, so without --debug it
-- exists only when something failed; dlog's event trace is added with --debug.
local function write_log(msg)
    if log_file == "" then return end
    local f = io.open(log_file, "a")
    if f then
        f:write(string.format("[%s][solo] %s\n", os.date("%H:%M:%S"), msg))
        f:close()
    end
end

local function dlog(msg)
    if debug_log then write_log(msg) end
end

-- An error is also printed in the terminal.
local function elog(msg)
    write_log("ERROR: " .. msg)
    mp.msg.error(msg)
end

local function trim(s)
    return (s:gsub("^%s*(.-)%s*$", "%1"))
end

-- Shell single-quote every dynamic field passed to io.popen/os.execute, so
-- note text cannot break or inject into the command.
local function shq(s)
    return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
end

-- A single-line entry dialog; the trimmed text, "" on Cancel or Escape.
local function ask_text(title, prompt, initial)
    local initial_arg = ""
    if initial and initial ~= "" then
        initial_arg = " --entry-text=" .. shq(initial)
    end
    local h = io.popen(string.format("%s --entry --title=%s --text=%s%s 2>/dev/null",
        shq(dialog), shq(title), shq(prompt), initial_arg))
    if not h then return "" end
    local out = h:read("*a") or ""
    h:close()
    return trim(out)
end

-- A Yes/No dialog; true only on Yes. zenity --question prints nothing, so its
-- exit status is echoed and read back.
local function ask_confirm(title, prompt)
    local h = io.popen(string.format("%s --question --no-wrap --title=%s --text=%s 2>/dev/null; echo $?",
        shq(dialog), shq(title), shq(prompt)))
    if not h then return false end
    local out = h:read("*a") or ""
    h:close()
    return out:match("(%d+)%s*$") == "0"
end

-- Run the write helper: helper <kind> <arg2> <arg3>. Returns true, or false
-- and what the helper printed on stderr.
local function run_helper(kind, a2, a3)
    if write_helper == "" then return false, "no write helper" end
    local h = io.popen(string.format("%s %s %s %s 2>&1 >/dev/null; echo \"status:$?\"",
        shq(write_helper), shq(kind), shq(tostring(a2)), shq(tostring(a3 or ""))))
    if not h then return false, "could not run the write helper" end
    local out = h:read("*a") or ""
    h:close()
    if out:match("status:(%d+)%s*$") == "0" then return true end
    local why = trim((out:gsub("status:%d+%s*$", "")))
    return false, (why ~= "" and why or "the write helper failed")
end

-- The chapter list, read afresh: marks made this session count at once.
local function load_chapters()
    local chapters = {}
    if chapters_raw == "" then return chapters end
    local f = io.open(chapters_raw, "r")
    if not f then return chapters end
    f:read("*l") -- header
    for line in f:lines() do
        local secs, tc, title = line:match("^([^\t]+)\t([^\t]*)\t(.*)$")
        secs = tonumber(secs)
        if secs then
            chapters[#chapters + 1] = {secs=secs, tc=tc or "", title=title or ""}
        end
    end
    f:close()
    table.sort(chapters, function(a, b) return a.secs < b.secs end)
    return chapters
end

local function current_chapter(chapters, pos)
    local idx = nil
    for i, chapter in ipairs(chapters) do
        if chapter.secs <= pos + 0.0005 then idx = i else break end
    end
    return idx
end

-- Rebuild the overlay's mark list from glitches.tsv and chapters_raw.tsv.
local function reload_marks()
    local refreshed = {}
    local f = io.open(glitches_tsv, "r")
    if f then
        local header = f:read("*l") or ""
        local position_col, n = nil, 0
        for name in (header .. "\t"):gmatch("([^\t]*)\t") do
            n = n + 1
            if name == "position_seconds" then position_col = n end
        end
        if position_col then
            for line in f:lines() do
                local col = 0
                for value in (line .. "\t"):gmatch("([^\t]*)\t") do
                    col = col + 1
                    if col == position_col then
                        local secs = tonumber(value)
                        if secs then refreshed[#refreshed + 1] = secs end
                        break
                    end
                end
            end
        end
        f:close()
    end
    chapter_cache = load_chapters()
    chapter_cache_at = mp.get_time()
    for _, chapter in ipairs(chapter_cache) do
        refreshed[#refreshed + 1] = chapter.secs
    end
    marks = refreshed
end

local function update_title()
    mp.set_property("title", label .. (muted and "  [MUTED]" or "") ..
        "  [Space=pause  arrows=seek  ,/.=frame  t=½speed  g=glitch  c=chapter" ..
        "  e=edit  Del=delete  PgUp/PgDn=chapters  h=help  q=quit]")
end

local function near_mark(t)
    if not t then return false end
    for _, e in ipairs(marks) do
        if math.abs(t - e) <= RED_WINDOW then return true end
    end
    return false
end

-- Bottom-left status: frame number, speed, a red MARK near a mark, and the
-- current chapter. mpv's own OSD shows time and duration at top-left.
local function draw_overlay()
    local cw = mp.get_property_number("dwidth") or 720
    local ch = mp.get_property_number("dheight") or 480
    if help_visible then
        local help = [[Space pause | arrows seek | Shift+PgDn/PgUp 10min | ,/. frame\N
g glitch | c add chapter | e edit | Del delete\N
PgUp/PgDn previous/next chapter | t half speed\N
a mute | m/M mute/unmute | h hide help | q quit]]
        mp.set_osd_ass(cw, ch, string.format(
            [[{\an1\pos(20,%d)\fs12\bord3\shad1\3c&H000000&\4c&H000000&\1c&HFFFFFF&}%s]],
            ch - 20, help))
        return
    end
    local t   = mp.get_property_number("time-pos")
    local fr  = mp.get_property_number("estimated-frame-number")
    local sp  = mp.get_property_number("speed") or 1.0
    local red = near_mark(t)
    -- The chapter list is reread at most once a second; edits reset the clock.
    local now = mp.get_time()
    if now - chapter_cache_at >= 1 then
        chapter_cache = load_chapters()
        chapter_cache_at = now
    end
    local chapter_text = ""
    local idx = t and current_chapter(chapter_cache, t)
    if idx then
        local title = chapter_cache[idx].title:gsub("\\", "/"):gsub("{", "("):gsub("}", ")")
        chapter_text = string.format("  chapter %d/%d  %s", idx, #chapter_cache, title)
    elseif #chapter_cache > 0 then
        chapter_text = string.format("  before chapter 1/%d", #chapter_cache)
    end
    local text = string.format("frame %s  %.2fx%s%s",
        fr and string.format("%d", fr) or "-", sp, red and "  ● MARK" or "", chapter_text)
    mp.set_osd_ass(cw, ch, string.format(
        [[{\an1\pos(20,%d)\fs14\bord3\shad1\3c&H000000&\4c&H000000&\b%d\1c%s}%s]],
        ch - 20, red and 1 or 0, red and "&H0000FF&" or "&HFFFFFF&", text))
end

local function pause()
    mp.set_property_bool("pause", true)
end

local function toggle_pause()
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
end

local function seek(delta)
    mp.commandv("seek", tostring(delta), "relative+exact")
end

local function step(dir)
    mp.commandv(dir < 0 and "frame-back-step" or "frame-step")
end

local function cycle_speed()
    local ns = ((mp.get_property_number("speed") or 1.0) > 0.75) and 0.5 or 1.0
    mp.set_property_number("speed", ns)
    mp.osd_message(string.format("Speed %.2fx", ns), 1)
end

local function set_mute(value)
    muted = value
    mp.set_property_bool("mute", muted)
    update_title()
    mp.osd_message(muted and "Muted" or "Unmuted", 1)
end

-- g and c: pause, take the note or title, record it at the current DV time.
-- Playback stays paused, so a series of marks can be taken back to back.
local function do_mark(kind)
    pause()
    local pos = mp.get_property_number("time-pos")
    if kind == "chapter" and (pos == nil or pos < 0) then
        mp.osd_message("Chapter before DV start — not recorded", 3)
        return
    end
    if pos == nil then pos = 0 end
    local tcosd = mp.get_property_osd("time-pos") or ""
    local text = ask_text("dv_annotate — " .. kind, string.format("%s @ %s (DV):",
        kind == "chapter" and "Chapter title" or "Glitch note", tcosd))
    if text == "" then
        mp.osd_message(kind:upper() .. " mark discarded", 2)
        return
    end
    local ok, why = run_helper(kind, string.format("%.6f", pos), text)
    if not ok then
        local file = (kind == "chapter") and chapters_raw or glitches_tsv
        mp.osd_message(string.format("%s NOT recorded — could not write %s", kind:upper(), file), 6)
        elog(string.format("%s @ DV %.3f not recorded in %s: %s (note: %s)", kind, pos, file, why, text))
        return
    end
    marks[#marks + 1] = pos
    chapter_cache_at = -1
    dlog(string.format("mark %s @ DV %.3f: %s", kind, pos, text))
    mp.osd_message(string.format("%s recorded @ %s", kind:upper(), tcosd), 2)
end

-- PgUp/PgDn: the start of the previous or next chapter, then stay paused.
local function navigate_chapter(direction)
    local chapters = load_chapters()
    if #chapters == 0 then
        mp.osd_message("No chapters recorded", 2)
        return
    end
    local current = current_chapter(chapters, mp.get_property_number("time-pos") or 0)
    local target
    if direction > 0 then
        target = current and (current + 1) or 1
        if target > #chapters then target = nil end
    else
        target = current and (current - 1) or nil
    end
    if not target or target < 1 then
        mp.osd_message(direction > 0 and "No next chapter" or "No previous chapter", 2)
        return
    end
    local chapter = chapters[target]
    pause()
    mp.commandv("seek", string.format("%.6f", chapter.secs), "absolute+exact")
    mp.osd_message(string.format("Chapter %d/%d — %s", target, #chapters, chapter.title), 3)
    dlog(string.format("chapter-nav: %d/%d DV=%.6f title=%s",
        target, #chapters, chapter.secs, chapter.title))
end

-- e and Delete act on the chapter containing the current DV time.
local function edit_current_chapter()
    pause()
    local chapters = load_chapters()
    local idx = current_chapter(chapters, mp.get_property_number("time-pos") or 0)
    if not idx then
        mp.osd_message("No current chapter", 2)
        return
    end
    local chapter = chapters[idx]
    local title = ask_text("dv_annotate — edit chapter",
        string.format("Chapter %d @ %s:", idx, chapter.tc), chapter.title)
    if title == "" then
        mp.osd_message("Chapter edit discarded", 2)
        return
    end
    local ok, why = run_helper("edit", string.format("%.6f", chapter.secs), title)
    if not ok then
        mp.osd_message("Chapter NOT renamed — could not write " .. chapters_raw, 6)
        elog(string.format("chapter %d not renamed in %s: %s (title: %s)", idx, chapters_raw, why, title))
        return
    end
    reload_marks()
    mp.osd_message(string.format("Chapter %d renamed", idx), 2)
    dlog(string.format("chapter-edit: %d DV=%.6f title=%s", idx, chapter.secs, title))
end

local function delete_current_chapter()
    pause()
    local chapters = load_chapters()
    local idx = current_chapter(chapters, mp.get_property_number("time-pos") or 0)
    if not idx then
        mp.osd_message("No current chapter", 2)
        return
    end
    local chapter = chapters[idx]
    if not ask_confirm("dv_annotate — delete chapter", string.format(
            "Delete chapter %d @ %s?\n\n%s", idx, chapter.tc, chapter.title)) then
        mp.osd_message("Chapter deletion cancelled", 2)
        return
    end
    local ok, why = run_helper("delete", string.format("%.6f", chapter.secs), "")
    if not ok then
        mp.osd_message("Chapter NOT deleted — could not write " .. chapters_raw, 6)
        elog(string.format("chapter %d not deleted from %s: %s", idx, chapters_raw, why))
        return
    end
    reload_marks()
    mp.osd_message(string.format("Chapter %d deleted", idx), 2)
    dlog(string.format("chapter-delete: %d DV=%.6f title=%s", idx, chapter.secs, chapter.title))
end

local function toggle_help()
    help_visible = not help_visible
    draw_overlay()
end

-- Forced bindings: mpv's defaults are off (--no-input-default-bindings), and
-- only these keys act. Every key press is logged before its action runs.
local function key(k, name, fn)
    mp.add_forced_key_binding(k, name, function()
        dlog("key: " .. k)
        fn()
    end)
end

key("space",       "solo-pause",        toggle_pause)
key("LEFT",        "solo-seek-back5s",  function() seek(-5)   end)
key("RIGHT",       "solo-seek-fwd5s",   function() seek(5)    end)
key("DOWN",        "solo-seek-back1m",  function() seek(-60)  end)
key("UP",          "solo-seek-fwd1m",   function() seek(60)   end)
key("Shift+PGDWN", "solo-seek-back10m", function() seek(-600) end)
key("Shift+PGUP",  "solo-seek-fwd10m",  function() seek(600)  end)
key("PGUP",        "solo-chapter-prev", function() navigate_chapter(-1) end)
key("PGDWN",       "solo-chapter-next", function() navigate_chapter(1)  end)
key(",",           "solo-frame-back",   function() step(-1) end)
key(".",           "solo-frame-fwd",    function() step(1)  end)
key("t",           "solo-speed-toggle", cycle_speed)
key("g",           "solo-mark-glitch",  function() do_mark("glitch")  end)
key("c",           "solo-mark-chapter", function() do_mark("chapter") end)
key("e",           "solo-edit-chapter", edit_current_chapter)
key("DEL",         "solo-delete-chapter", delete_current_chapter)
key("a",           "solo-mute-toggle",  function() set_mute(not muted) end)
key("m",           "solo-mute",         function() set_mute(true)  end)
key("M",           "solo-unmute",       function() set_mute(false) end)
key("h",           "solo-help",         toggle_help)
key("q",           "solo-quit",         function() mp.commandv("quit") end)

-- The keys that align or inspect against a second video.
for i, k in ipairs({"z", "x", "Z", "X", "=", "S", "<", ">", "r"}) do
    key(k, "solo-pair-only-" .. i, function()
        mp.osd_message(k .. " works against a second video -- this session has only the DV", 3)
    end)
end

-- Saved position: every 60 seconds, a minute back for a run-up, and the exact
-- position on quit. time-pos is gone once mpv unloads the file, so the last
-- position seen is kept.
local last_pos = nil
local function write_resume(rollback)
    if resume_file == "" or not last_pos then return end
    local p = math.max(0, last_pos - (rollback or 0))
    local f = io.open(resume_file, "w")
    if f then
        f:write(string.format('{"position_secs":%.6f,"position_tc":"%02d:%02d:%09.6f"}\n',
            p, math.floor(p / 3600), math.floor((p % 3600) / 60), p % 60))
        f:close()
    end
end
mp.observe_property("time-pos", "number", function(_, pos)
    if pos and pos > 0 then last_pos = pos end
end)
mp.add_periodic_timer(60, function() write_resume(60) end)
mp.register_event("shutdown", function() write_resume(0) end)

dlog(string.format("startup v%s: one window, %s", script_ver, label))

mp.register_event("file-loaded", function()
    update_title()
    mp.observe_property("time-pos", "number", draw_overlay)
    mp.observe_property("speed", "number", draw_overlay)
    draw_overlay()
end)
LUAEOF

    echo ""
    echo "  DV    : $DV_FILE"
    echo "  Window: ${win_w}x${win_h} at +${win_x}+${SCREEN_Y}${DISPLAY_SCREEN:+ ($DISPLAY_SCREEN)}"
    [[ -n "$MARKS_DATA" ]] && echo "  Loaded $(printf '%s' "$MARKS_DATA" | tr ';' '\n' | grep -c .) existing mark(s) for the overlay."
    echo ""

    SOLO_LABEL="$DV_STEM" \
    SOLO_MARKS="$MARKS_DATA" \
    SOLO_RESUME_FILE="$RESUME_JSON" \
    SOLO_LOG_FILE="${SESSION_DIR}/mpv_annotate.log" \
    SOLO_DEBUG="${DEBUG_MODE:-}" \
    SOLO_WRITE_HELPER="$WRITE_HELPER" \
    SOLO_DIALOG="zenity" \
    DV_ANN_DV_FILE="$DV_FILE" \
    DV_ANN_DV_STEM="$DV_STEM" \
    DV_ANN_GLITCH_TSV="$GLITCH_TSV" \
    DV_ANN_CHAPTERS_RAW="$CHAPTERS_RAW" \
    DV_ANN_CHAPTERS_TXT="$CHAPTERS_TXT" \
    SCRIPT_VERSION="$SCRIPT_VERSION" \
    "${MPV_PLACED[@]}" \
        ${SOFTWARE_RENDER:+--vo=x11} \
        --script="$LUA_SCRIPT" \
        --title="$DV_STEM" \
        --geometry="${win_w}x${win_h}+${win_x}+${SCREEN_Y}" \
        --osd-font-size=14 \
        --start="$start_secs" \
        --hr-seek=yes \
        --keep-open=yes \
        ${vf:+--vf=$vf} \
        --pause \
        --no-input-default-bindings \
        --osc=no \
        --input-conf=/dev/null \
        "$DV_FILE" &
    PLAYER_PID=$!

    # Let mpv's startup lines print before this summary.
    sleep 1
    echo "  The DV is open, paused at $(format_tc "$start_secs"). Press Space to play."
    echo "  Marking (records on the DV timeline):"
    echo "    g = glitch    c = add chapter    e = edit chapter    Delete = delete chapter"
    echo "    PgUp/PgDn = previous/next chapter"
    echo "  The keys are in the window's title bar; h shows them on the picture."
    echo ""
    echo "  Annotations (beside the DV file):"
    echo "    $GLITCH_TSV"
    echo "    $CHAPTERS_TXT  (+ chapters_raw.tsv)"
    echo ""

    SESSION_INFO_FILE="${SESSION_DIR}/session_info.txt"
    cat > "$SESSION_INFO_FILE" << INFOEOF
dv_annotate.sh session info (one DV, one window)
Written: $(date)

Key bindings
============
Playback:
  Space       Pause / resume
  Left/Right  Seek back / forward 5 seconds
  Down/Up     Seek back / forward 1 minute
  Shift+PgDn/PgUp  Seek back / forward 10 minutes
  , / .       Step one frame back / forward
  t           Half speed / normal speed

Audio:
  a           Mute / unmute
  m / M       Mute / unmute

Marking (records on the DV timeline):
  g           Mark a glitch
  c           Add a chapter
  e           Edit the title of the current chapter
  Delete      Delete the current chapter after confirmation
  The current chapter is the chapter interval containing the current time.
  Playback stays paused after marking, editing, deleting or navigating.

Navigation:
  PgUp/PgDn   Previous / next chapter
  h           Show / hide the keys on the picture
  q           Quit
  Ctrl+C      (in terminal) Close the window

z/x, Z/X, =, S, </> and r align or inspect against a second video; give
dv_annotate.sh a second video of the same tape to use them.

Resume command
==============
dv_annotate.sh --resume $(printf '%q' "$SESSION_DIR") $(printf '%q' "$DV_FILE")

It starts where you stopped: the position is saved to resume.json when you
quit, and every 60 seconds (a minute back) while you watch. --start TIME
starts somewhere else.

Annotations (beside the DV file)
=================================
$GLITCH_TSV
$CHAPTERS_TXT  (+ chapters_raw.tsv)

Other files
===========
Position  : $RESUME_JSON
Player log: ${SESSION_DIR}/mpv_annotate.log
            (errors, if any; every key press too with --debug)
INFOEOF

    wait "$PLAYER_PID" 2>/dev/null || true
    PLAYER_PID=""

    saved=""
    if [[ -f "$RESUME_JSON" ]]; then
        saved=$(python3 -c '
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("position_tc", ""))
except Exception:
    print("")
' "$RESUME_JSON" 2>/dev/null || true)
    fi
    echo ""
    echo "  Session ended."
    [[ -f "$CHAPTERS_TXT" ]] && echo "  Chapters : $CHAPTERS_TXT  (+ chapters_raw.tsv)"
    [[ -f "$GLITCH_TSV"   ]] && echo "  Glitches : $GLITCH_TSV"
    echo ""
    if [[ -n "$saved" ]]; then
        echo "  To continue from $saved, where you stopped:"
    else
        echo "  No position was saved. To start this DV again:"
    fi
    printf '  dv_annotate.sh --resume %q %q\n' "$SESSION_DIR" "$DV_FILE"
    echo ""
    echo "  Keys and this command are also in:"
    echo "    $SESSION_INFO_FILE"
}

# ==============================================================================
# MAIN
# ==============================================================================

echo ""
echo "============================================="
echo "  dv_annotate.sh  (build $SCRIPT_VERSION)"
echo "============================================="

# One .dv: one window, nothing to align (annotate_alone, above).
if [[ -n "$ALONE" ]]; then
    annotate_alone
    return
fi

# ------------------------------------------------------------------------------
# Resolve inputs — extract ISOs if needed
# ------------------------------------------------------------------------------
echo ""
echo "[Setup] Resolving inputs..."

# Validate COMPARE_DIR upfront -- catches a dangling symlink (e.g. unmounted
# storage) before any work begins, rather than failing confusingly partway
# through. Needed for alignment.json / session bookkeeping later in the
# script; the extracted mpg itself (see resolve_input below) no longer
# depends on this directory -- it lives beside its source ISO instead.
if ! $COMPARE_EXPLICIT; then mkdir -p -- "$COMPARE_DIR" || exit 1; fi
if [[ ! -d "$COMPARE_DIR" ]]; then
    echo "[ERROR] Compare directory not found: $COMPARE_DIR"
    echo "  Create the common preservation root and comparison directory,"
    echo "  or make either path a symlink to the actual storage location."
    echo "  Common root: $PRESERVATION_ROOT"
    echo "  Or use --compare-dir PATH to specify a different location."
    exit 1
fi

resolve_input() {
    # Sets RESOLVED_INPUT global (rather than echoing it) so this can run
    # inside set -e without a $() subshell masking an early exit/return.
    local INPUT="$1"
    local SIDE="$2"
    if [[ "${INPUT,,}" == *.iso ]]; then
        echo "  ${SIDE}: ISO image detected — extracting MPEG-2..."
        local ISO_STEM ISO_DIR
        ISO_STEM=$(stem "$INPUT")
        # Extracted beside the ISO itself (not under COMPARE_DIR), matching
        # dvd_extract.sh's convention -- one location for "the mpg extracted
        # from this disc" regardless of which tool did the extracting, so
        # there's never a question of which directory to look in.
        ISO_DIR=$(cd "$(dirname -- "$INPUT")" && pwd)
        local MPG_OUT="${ISO_DIR}/${ISO_STEM}.mpg"

        if [[ -f "$MPG_OUT" ]]; then
            echo ""
            echo "  Existing extraction found: $MPG_OUT"
            echo "  Size: $(du -h "$MPG_OUT" | cut -f1)"
            if [[ -n "$RESUME_DIR" ]]; then
                echo "  Reusing (resume mode)."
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

        # ----------------------------------------------------------------------
        # Mount via udisksctl only — same mechanism a desktop file manager
        # uses, no sudo and no password prompt. There is deliberately no
        # sudo-mount fallback: if udisksctl is missing or fails, this is a
        # hard error so the failure is never silent (consistent with the
        # rest of this script's dependency handling).
        # ----------------------------------------------------------------------
        if ! command -v udisksctl >/dev/null 2>&1; then
            echo "[ERROR] udisksctl not found (sudo apt install udisks2)"
            echo "        Required to mount ISO images without sudo."
            exit 1
        fi

        echo ""
        echo "  Mounting ISO: $INPUT"

        local setup_out setup_err loop_dev
        setup_err=$(mktemp)
        if ! setup_out=$(udisksctl loop-setup -f "$INPUT" -r 2>"$setup_err"); then
            echo "[ERROR] udisksctl loop-setup failed: $(tr -d '\n' < "$setup_err")"
            rm -f "$setup_err"
            exit 1
        fi
        rm -f "$setup_err"
        loop_dev=$(echo "$setup_out" | grep -oP '/dev/loop\d+')
        if [[ -z "$loop_dev" ]]; then
            echo "[ERROR] loop-setup succeeded but its output could not be parsed: $setup_out"
            exit 1
        fi

        local mount_out mount_err mount_point
        mount_err=$(mktemp)
        if ! mount_out=$(udisksctl mount -b "$loop_dev" 2>"$mount_err"); then
            echo "[ERROR] udisksctl mount failed: $(tr -d '\n' < "$mount_err")"
            rm -f "$mount_err"
            udisksctl loop-delete -b "$loop_dev" >/dev/null 2>&1 || true
            exit 1
        fi
        rm -f "$mount_err"
        mount_point=$(echo "$mount_out" | grep -oP ' at \K.*$')
        if [[ -z "$mount_point" || ! -d "$mount_point" ]]; then
            echo "[ERROR] mount succeeded but its output could not be parsed: $mount_out"
            udisksctl unmount -b "$loop_dev" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$loop_dev" >/dev/null 2>&1 || true
            exit 1
        fi
        echo "  Mount point:  $mount_point  (via udisksctl, no sudo)"
        echo "  Output:       $MPG_OUT"

        trap "udisksctl unmount -b '$loop_dev' >/dev/null 2>&1; udisksctl loop-delete -b '$loop_dev' >/dev/null 2>&1" EXIT

        # ----------------------------------------------------------------------
        # VOB discovery and concatenation.
        #
        # _0.VOB files are menu/navigation VOBs and are excluded by the
        # [1-9]*.VOB glob. When more than one title set (VTS_NN) is present,
        # they are NOT concatenated together: mixing VOBs from different
        # title sets registers a new stream PID at each boundary, producing
        # phantom audio/subtitle streams. This is a structural requirement
        # for a valid concatenation, not a corruption/quality check — with
        # only one title set there is nothing to choose and it proceeds
        # automatically; with more than one, the choice is asked rather than
        # guessed.
        #
        # Concatenation is a plain `cat`, not ffmpeg: VOBs are already valid
        # MPEG-2 Program Stream with AC-3 in private stream packets, and
        # ffmpeg's default .mpg muxer writes MPEG-1 PS, which does not
        # support AC-3 — re-muxing through ffmpeg here would silently break
        # the audio. A byte concatenation needs no re-mux and is exact.
        # ----------------------------------------------------------------------
        local video_ts="$mount_point/VIDEO_TS"
        if [[ ! -d "$video_ts" ]]; then
            echo "[ERROR] VIDEO_TS directory not found at '$video_ts'"
            exit 1
        fi

        local vts_nums
        mapfile -t vts_nums < <(
            ls "$video_ts"/VTS_*_[1-9]*.VOB 2>/dev/null \
            | sed 's|.*/VTS_\([0-9][0-9]*\)_.*|\1|' \
            | sort -un
        )

        if [[ ${#vts_nums[@]} -eq 0 ]]; then
            echo "[ERROR] No content VOB files found in '$video_ts'"
            echo "        (menu-only _0.VOB files are excluded by design)"
            exit 1
        fi

        local selected_vts
        if [[ ${#vts_nums[@]} -eq 1 ]]; then
            selected_vts="${vts_nums[0]}"
        else
            echo ""
            echo "  Multiple title sets found on this disc:"
            for nn in "${vts_nums[@]}"; do
                echo "    VTS_${nn}"
            done
            printf "  Which title set to extract? [%s] " "${vts_nums[*]}"
            read -r selected_vts </dev/tty
            if [[ ! " ${vts_nums[*]} " == *" $selected_vts "* ]]; then
                echo "[ERROR] Invalid title set: $selected_vts"
                exit 1
            fi
        fi

        local VOBS
        mapfile -t VOBS < <(ls "$video_ts"/VTS_"${selected_vts}"_[1-9]*.VOB 2>/dev/null || true)

        if [[ ${#VOBS[@]} -eq 0 ]]; then
            echo "[ERROR] No content VOB files found for VTS_${selected_vts} in '$video_ts'"
            exit 1
        fi

        echo "  Title set:    VTS_${selected_vts} (${#VOBS[@]} segment(s))"

        cat "${VOBS[@]}" > "$MPG_OUT"

        udisksctl unmount -b "$loop_dev" >/dev/null 2>&1 || true
        udisksctl loop-delete -b "$loop_dev" >/dev/null 2>&1 || true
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
# MPG_OUT from `cd "$(dirname "$INPUT")" && pwd`), but the plain-file
# branch just keeps whatever form was given on the command line -- if that
# was relative (e.g. a bare filename typed from inside the data
# directory), every printed path derived from LEFT_FILE/RIGHT_FILE (most
# importantly the --resume command shown at exit and in session_info.txt)
# would only be valid when re-run from that same directory. realpath -m is
# idempotent on an already-absolute path, so it's safe to apply to both
# unconditionally rather than needing to track which branch each went
# through.
LEFT_FILE=$(realpath -m -- "$LEFT_FILE")
RIGHT_FILE=$(realpath -m -- "$RIGHT_FILE")
ALIGNMENT_FPS=$(probe_fps_decimal "$RIGHT_FILE" || true)

# Labels
get_default_label() { stem "$1"; }
LEFT_LABEL="${LEFT_LABEL_OVERRIDE:-$(get_default_label "$LEFT_FILE")}"
RIGHT_LABEL="${RIGHT_LABEL_OVERRIDE:-$(get_default_label "$RIGHT_FILE")}"

echo ""
echo "  Left  : $LEFT_FILE"
echo "  Right : $RIGHT_FILE"
echo "  Labels: [$LEFT_LABEL] vs [$RIGHT_LABEL]"

# ------------------------------------------------------------------------------
# Interlace detection — probe each input and apply bwdif in mpv when needed.
# ffprobe reports field_order from the container/stream header; values other
# than "progressive" and "unknown" indicate interlaced content.
# --no-deinterlace suppresses this for diagnostic inspection of raw signal.
# ------------------------------------------------------------------------------
probe_interlaced() {
    local FILE="$1"
    local CODEC FIELD_ORDER
    CODEC=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || echo "unknown")
    # dvvideo is always interlaced (NTSC BFF); ffprobe reports field_order as
    # "unknown" for raw DV files so codec_name must be checked explicitly.
    if [[ "$CODEC" == "dvvideo" ]]; then
        echo "true"
        return
    fi
    FIELD_ORDER=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=field_order \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null || echo "unknown")
    case "$FIELD_ORDER" in
        progressive|unknown|"") echo "false" ;;
        *)                       echo "true"  ;;
    esac
}

LEFT_VF=""
RIGHT_VF=""

if [[ -z "$NO_DEINTERLACE" ]]; then
    LEFT_INTERLACED=$(probe_interlaced "$LEFT_FILE")
    RIGHT_INTERLACED=$(probe_interlaced "$RIGHT_FILE")
    [[ "$LEFT_INTERLACED"  == "true" ]] && LEFT_VF="bwdif"
    [[ "$RIGHT_INTERLACED" == "true" ]] && RIGHT_VF="bwdif"
fi

# ------------------------------------------------------------------------------
# Session directory — named from input stems, lives under COMPARE_DIR
# ------------------------------------------------------------------------------
LEFT_STEM=$(stem "$LEFT_FILE")
RIGHT_STEM=$(stem "$RIGHT_FILE")
SESSION_DIR="${COMPARE_DIR}/compare_${LEFT_STEM}_vs_${RIGHT_STEM}"

if [[ -n "$RESUME_DIR" ]]; then
    SESSION_DIR="$RESUME_DIR"
fi
# A session saves into its alignment.json; in a media's annotations folder
# that file is the sidecar itself, so a session may not be one -- refused
# before anything here reads or moves what is in it.
SIDECAR_TOOL="${SCRIPT_DIR}/../lib/alignment_sidecar.py"
python3 "$SIDECAR_TOOL" session-folder "$SESSION_DIR" || exit 1

# Blink comparator directories contain only generated HTML and JPEG frames.
# Once an alignment has been adopted they have no archival value; alignment.json
# is the durable result. Restrict deletion to deterministic align_* children of
# this exact session so cleanup can never reach input video or annotations.
cleanup_blink_comparators() {
    local dir
    local -a dirs=()
    shopt -s nullglob
    dirs=( "$SESSION_DIR"/align_* )
    shopt -u nullglob
    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        rm -rf -- "$dir"
    done
    if (( ${#dirs[@]} > 0 )); then
        echo "  Cleaned up ${#dirs[@]} generated blink comparator director$( (( ${#dirs[@]} == 1 )) && echo y || echo ies )."
    fi
}

# MPEG program streams assembled from more than one recording can contain a
# hard PTS reset at a join. mpv then reports time-pos jumping back toward zero;
# synchronized comparison is unsafe on that non-monotonic timeline. Repair is
# deliberately not performed here: the preserved MPG should be fixed once by
# the DVD preservation tool rather than hidden behind a comparison-only copy.
PTS_RESET_INFO=$(ffprobe -v error -select_streams v:0 \
    -show_entries packet=pts_time -of default=nw=1:nk=1 "$LEFT_FILE" 2>/dev/null | \
    awk '
        $1 != "N/A" {
            current = $1 + 0
            if (have_previous && current < previous - 1 && first == "")
                first = sprintf("%.6f -> %.6f", previous, current)
            previous = current
            have_previous = 1
        }
        END { print first }
    ')

if [[ -n "$PTS_RESET_INFO" ]]; then
    REPAIR_SCRIPT=$(realpath -m -- "${SCRIPT_DIR}/../dvd_preservation/dvd_repair_timestamps.sh")
    echo "" >&2
    echo "[ERROR] Reference video has a backward timestamp reset:" >&2
    echo "        $PTS_RESET_INFO" >&2
    echo "        mpv cannot provide a reliable comparison timeline for this file." >&2
    echo "" >&2
    echo "Repair it losslessly in place, then rerun dv_annotate.sh:" >&2
    printf '  %q %q\n' "$REPAIR_SCRIPT" "$LEFT_FILE" >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Staleness guard: a session dir keyed by these two stems may be left over
# from BEFORE either file was trimmed (dv_trim.sh / a future mpg-trim step).
# Reusing that session's alignment.json post-trim would silently apply an
# offset computed against a different (longer, untrimmed) timeline -- the
# resume/reuse prompt further below has no way to know that on its own.
#
# dv_trim.sh preserves the original capture's mtime on trimmed output (so
# the tape's real recording date survives), so mtime can't be used to spot
# a trim. File SIZE always changes when frames are removed, so that is the
# fingerprint recorded alongside alignment.json (see save_offset_to_alignment
# and the Phase-2 writers below) and checked here.
#
# A mismatch means the saved alignment no longer describes these files as
# they exist now. Rather than offer a confusing "resume anyway?" prompt,
# the entire session dir is renamed aside (timestamped) and a fresh one
# created in its place -- nothing is deleted, but nothing stale can be
# accidentally reused either. This runs unconditionally, whether SESSION_DIR
# came from the default stem-based name or an explicit --resume DIR.
# ------------------------------------------------------------------------------
STALE_ALIGNMENT_JSON="${SESSION_DIR}/alignment.json"
ARCHIVED_ALIGNMENT_SEED=""
if [[ -f "$STALE_ALIGNMENT_JSON" ]]; then
    SAVED_LEFT_SIZE=$(python3 -c "
import json, sys
try:
    print(json.load(open(sys.argv[1])).get('left_file_size', ''))
except Exception:
    print('')
" "${STALE_ALIGNMENT_JSON}" 2>/dev/null || true)
    SAVED_RIGHT_SIZE=$(python3 -c "
import json, sys
try:
    print(json.load(open(sys.argv[1])).get('right_file_size', ''))
except Exception:
    print('')
" "${STALE_ALIGNMENT_JSON}" 2>/dev/null || true)
    CURRENT_LEFT_SIZE=$(stat -c%s "$LEFT_FILE" 2>/dev/null || echo "")
    CURRENT_RIGHT_SIZE=$(stat -c%s "$RIGHT_FILE" 2>/dev/null || echo "")

    # Only judge staleness when the saved record actually has sizes to compare
    # against (older alignment.json files written before this check existed
    # won't have them -- treat those as not-stale rather than always archiving).
    if [[ -n "$SAVED_LEFT_SIZE" && -n "$SAVED_RIGHT_SIZE" ]] && \
       [[ "$SAVED_LEFT_SIZE" != "$CURRENT_LEFT_SIZE" || "$SAVED_RIGHT_SIZE" != "$CURRENT_RIGHT_SIZE" ]]; then
        ARCHIVE_DIR="${SESSION_DIR}.pre_trim_$(date +%Y%m%d_%H%M%S)"
        echo ""
        echo "  [NOTICE] Saved alignment in $SESSION_DIR no longer matches these"
        echo "           files' sizes (left/right likely trimmed since it was saved)."
        echo "           Archiving the old session and starting fresh:"
        echo "             $SESSION_DIR"
        echo "           ->  $ARCHIVE_DIR"
        mv "$SESSION_DIR" "$ARCHIVE_DIR"
        ARCHIVED_ALIGNMENT_SEED="${ARCHIVE_DIR}/alignment.json"
        echo ""
        # A --resume DIR pointing at content that just got archived away no
        # longer makes sense to honour -- fall through to phases 1 & 2 fresh.
        RESUME_DIR=""
    fi
fi

if [[ -n "$RESUME_DIR" && -f "$RESUME_DIR/../run.json" ]]; then
    SESSION_RUN=$(realpath -- "$RESUME_DIR/..")
elif $COMPARE_EXPLICIT || [[ -n "$RESUME_DIR" ]]; then
    SESSION_RUN="$(run_root "$PRESERVATION_ROOT")/$(run_make_id "compare-${LEFT_STEM}")"
else
    SESSION_RUN="$(run_root "$PRESERVATION_ROOT")/$(run_make_id "compare-${LEFT_STEM}")"
    SESSION_DIR="$SESSION_RUN/artifacts"
fi
run_create "$SESSION_RUN" >/dev/null || exit 1
run_manifest_init "$SESSION_RUN" comparison "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$SESSION_RUN" sources "$(run_json_array "$LEFT_FILE" "$RIGHT_FILE")" || exit 1
run_record_artifact "$SESSION_RUN" "$SESSION_DIR" || exit 1
if [[ -n "$DEBUG_MODE" ]]; then run_begin_log "$SESSION_RUN" || exit 1; fi
mkdir -p "$SESSION_DIR"

ALIGNMENT_JSON="${SESSION_DIR}/alignment.json"

# The pair's alignment kept beside the media -- either input's
# <stem>.annotations/alignment.json, where build_dropout_findings.py
# --copy-alignments installs the corrected alignment of a DVD and its DV capture -- is where
# every session starts: the session's alignment.json becomes a copy of it,
# taken again whenever it has changed, so the side-by-side follows the
# alignment the archive holds.  S and blink saves go to the copy, never to the
# sidecar.  Inputs made from other files -- enhanced copies of the DVD or the
# capture -- start from their sources' sidecar moved onto their timelines.
# A session alignment that records a size either file no longer has is
# retired to alignment.json.prev (lib/alignment_sidecar.py prepare).
SESSION_HAD_ALIGNMENT=""
[[ -f "$ALIGNMENT_JSON" ]] && SESSION_HAD_ALIGNMENT=1
python3 "$SIDECAR_TOOL" prepare "$SESSION_DIR" "$LEFT_FILE" "$RIGHT_FILE" || exit 1
# A --resume session whose alignment was just retired has nothing to resume:
# it stays the session, and the alignment is measured again in it.
if [[ -n "$RESUME_DIR" && -n "$SESSION_HAD_ALIGNMENT" && ! -f "$ALIGNMENT_JSON" ]]; then
    RESUME_DIR=""
fi

# A size change invalidates direct resume, but the archived alignment is still
# valuable as a provisional seed for the blink comparator. This is especially
# useful after a lossless timestamp repair: early matching content and its
# offset normally remain unchanged. Reusing it only as a Phase 2 seed is also
# safe for a genuinely trimmed file because the user still confirms the frames
# visually before a new alignment is written.
ALIGNMENT_SEED_JSON="${ARCHIVED_ALIGNMENT_SEED:-}"
if [[ -z "$ALIGNMENT_SEED_JSON" && ! -f "$ALIGNMENT_JSON" ]]; then
    shopt -s nullglob
    _seed_candidates=( "${SESSION_DIR}.pre_trim_"*/alignment.json )
    shopt -u nullglob
    if (( ${#_seed_candidates[@]} > 0 )); then
        ALIGNMENT_SEED_JSON=$(ls -1t -- "${_seed_candidates[@]}" 2>/dev/null | head -n 1 || true)
    fi
fi
if [[ -n "$ALIGNMENT_SEED_JSON" && -f "$ALIGNMENT_SEED_JSON" ]]; then
    _seed_matches=$(python3 - "$ALIGNMENT_SEED_JSON" "$LEFT_FILE" "$RIGHT_FILE" <<'PYEOF'
import json, os, sys
try:
    data = json.load(open(sys.argv[1]))
    left_ok = os.path.realpath(data.get("left_file", "")) == os.path.realpath(sys.argv[2])
    right_ok = os.path.realpath(data.get("right_file", "")) == os.path.realpath(sys.argv[3])
    print("yes" if left_ok and right_ok else "no")
except Exception:
    print("no")
PYEOF
)
    [[ "$_seed_matches" == "yes" ]] || ALIGNMENT_SEED_JSON=""
fi

# ------------------------------------------------------------------------------
# Annotation outputs.
#
# Marks are recorded on the DV (right) timeline and live in a single
# canonical location beside the DV file itself:
#   <DV_DIR>/<DV_STEM>.annotations/
# This directory (not the compare_*/session dir) is the source of truth for
# everything chapter- and glitch-related -- it is the same convention
# dv_trim.sh uses for trim_record.json, so all DV-side annotation files for
# one tape live in one place regardless of which tool wrote them. There is
# no mirror/copy step: this IS the only copy. (alignment.json remains in the
# compare_*/session dir, since it is a property of one DV-vs-DVD pairing,
# not of the DV file alone -- but the extracted DVD .mpg itself now lives
# beside the ISO it came from, NOT in the session dir; see dvd_extract.sh /
# dv_trim.sh for that side.)
#
#   glitches.tsv      - 8-column dropout_bookmarks.tsv shape; examine_bookmarks.py
#                       replays it unchanged (source = DV, event_type = manual).
#   chapters_raw.tsv  - dv_secs <tab> tc <tab> title; source of truth for
#                       chapter marks on this DV file's own timeline.
#   chapters.txt      - mkvmerge OGM-simple chapters, re-sorted by time on every
#                       mark; apply to the enhanced MKV with mkvmerge --chapters.
# ------------------------------------------------------------------------------
DV_FILE="$RIGHT_FILE"                 # DV is always the right input (enforced above)
# Resolve to an absolute path immediately, before deriving anything else
# from it. Without this, a relative DV_FILE (e.g. a bare filename, which
# dirname turns into ".") only produces correct annotation paths when this
# script happens to be invoked from the same directory as the DV file --
# which isn't guaranteed, since dv_annotate.sh itself typically lives
# elsewhere (e.g. ~/bin) and can be invoked with a relative argument from
# any cwd. realpath -m resolves without requiring the file to already
# exist (DV_FILE is guaranteed to exist by this point, but -m keeps this
# robust either way) and without resolving symlinks away from the path
# actually given.
DV_FILE=$(realpath -m -- "$DV_FILE")
DV_STEM=$(stem "$DV_FILE")
DV_DIR=$(dirname -- "$DV_FILE")
DV_ANNOTATIONS_DIR="${DV_DIR}/${DV_STEM}.annotations"
mkdir -p "$DV_ANNOTATIONS_DIR"

GLITCH_TSV="${DV_ANNOTATIONS_DIR}/glitches.tsv"
CHAPTERS_RAW="${DV_ANNOTATIONS_DIR}/chapters_raw.tsv"
CHAPTERS_TXT="${DV_ANNOTATIONS_DIR}/chapters.txt"

make_write_helper

# ==============================================================================
# ALIGNED MODE — both inputs share the same start point (offset = 0).
# Creates alignment.json if absent, then falls into the normal resume path.
# ==============================================================================
if [[ -n "$ALIGNED" ]]; then
    if [[ ! -f "$ALIGNMENT_JSON" ]]; then
        echo ""
        echo "[Aligned] Writing zero-offset alignment.json..."
        python3 -c '
import json, os, sys
left_label, right_label, left_file, right_file, out = sys.argv[1:6]
d = {
    "offset":      0,
    "left_label":  left_label,
    "right_label": right_label,
    "aligned_at":  "00:00:00.000",
    "note":        "created by --aligned flag (inputs declared pre-aligned)",
}
for key, path in (("left_file_size", left_file), ("right_file_size", right_file)):
    try:
        d[key] = os.path.getsize(path)
    except OSError:
        pass
with open(out, "w") as handle:
    json.dump(d, handle, indent=2)
print("  Written:", out)
' "$LEFT_LABEL" "$RIGHT_LABEL" "$LEFT_FILE" "$RIGHT_FILE" "$ALIGNMENT_JSON"
    else
        echo ""
        echo "[Aligned] Existing alignment.json found — using it as-is."
        echo "  $ALIGNMENT_JSON"
    fi
    # Hand off to the resume path
    RESUME_DIR="$SESSION_DIR"
fi

# ==============================================================================
# RESUME MODE — skip phases 1 & 2
# ==============================================================================
# Trigger either via explicit --resume DIR flag, or by auto-detecting both
# alignment.json and resume.json in the session directory (i.e. a previous
# run completed phases 1 & 2 and wrote a saved position).
RESUME_JSON="${SESSION_DIR}/resume.json"
if [[ ! -f "$RESUME_JSON" && -n "${ALIGNMENT_SEED_JSON:-}" ]]; then
    _archived_resume="$(dirname -- "$ALIGNMENT_SEED_JSON")/resume.json"
    if [[ -f "$_archived_resume" ]]; then
        _saved_seed_right_size=$(python3 - "$ALIGNMENT_SEED_JSON" <<'PYEOF'
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("right_file_size", ""))
except Exception:
    print("")
PYEOF
)
        _current_right_size=$(stat -c%s "$RIGHT_FILE" 2>/dev/null || true)
        if [[ -n "$_saved_seed_right_size" && "$_saved_seed_right_size" == "$_current_right_size" ]]; then
            cp -- "$_archived_resume" "$RESUME_JSON"
            echo "  Restored archived DV resume position: $(python3 - "$RESUME_JSON" <<'PYEOF'
import json, sys
print(json.load(open(sys.argv[1])).get("position_tc", "unknown"))
PYEOF
)"
        fi
    fi
fi
BEGIN_MODE=""   # set to 1 when the user chooses "start from the beginning";
                # suppresses the Phase 3 resume prompt so START_TIME stays 0
FORCE_BLINK_REALIGN=""  # set when the startup menu explicitly requests blink

if [[ -z "$RESUME_DIR" && -f "$ALIGNMENT_JSON" ]]; then
    AUTO_RESUME_TC=""
    AUTO_TIME_SIDE=$(python3 -c "
import json, sys
offset = float(json.load(open(sys.argv[1])).get('offset', 0))
print('RIGHT' if offset >= 0 else 'LEFT')
" "${ALIGNMENT_JSON}" 2>/dev/null || echo "RIGHT")
    if [[ -f "$RESUME_JSON" ]]; then
        AUTO_RESUME_TC=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('position_tc', ''))
" "${RESUME_JSON}" 2>/dev/null || true)
        # If the newest blink alignment was made at this resume location, use
        # the exact RIGHT/DV frame saved by blink rather than the older resume
        # sample. Around an edit boundary even a few tenths of a second can be
        # on the other side of the cut and visibly follow a different offset.
        read -r _resume_adjusted_tc _resume_adjustment < <(python3 - \
            "$ALIGNMENT_JSON" "$RESUME_JSON" <<'PYEOF'
import json, sys
alignment = json.load(open(sys.argv[1]))
resume = json.load(open(sys.argv[2]))
left = alignment.get("aligned_at_secs")
offset = alignment.get("offset")
old = resume.get("position_secs")
if left is None or offset is None or old is None:
    print("none 0")
else:
    right = max(0.0, float(left) - float(offset))
    delta = right - float(old)
    # resume.json's periodic safety write deliberately stores a 60-second
    # run-up. Accept that normal rollback (plus seek landing tolerance) when
    # deciding whether this blink point was made for the saved resume area.
    if abs(delta) <= 65.0:
        h = int(right // 3600); m = int((right % 3600) // 60); s = right % 60
        print(f"{h:02d}:{m:02d}:{s:09.6f} {delta:.6f}")
    else:
        print("none 0")
PYEOF
)
        if [[ "$_resume_adjusted_tc" != "none" ]]; then
            echo "  Adjusting resume to the nearby blink-confirmed DV frame:"
            echo "    Saved position : $AUTO_RESUME_TC"
            echo "    Confirmed frame: $_resume_adjusted_tc (${_resume_adjustment}s difference)"
            AUTO_RESUME_TC="$_resume_adjusted_tc"
            HOLD_RIGHT_AT_START=1
        fi
    fi
    echo ""
    echo "  Saved alignment detected."
    echo "    Alignment : $ALIGNMENT_JSON"
    if [[ -n "$AUTO_RESUME_TC" ]]; then
        # Both alignment and a saved position exist: resume, beginning, or realign.
        # Resume and beginning both REUSE the saved offset — no re-alignment.
        echo "    Position  : $AUTO_RESUME_TC"
        echo ""
        echo "  How would you like to start?"
        echo "    r    — resume from $AUTO_RESUME_TC   (default)"
        echo "    b    — start from the beginning    (reuse this alignment)"
        echo "    TIME — start at TIME on the ${AUTO_TIME_SIDE} timeline (e.g. 51:30 or 1:02:15)"
        echo "    c    — blink-compare at $AUTO_RESUME_TC (seed from saved offsets)"
        echo "    a    — re-run alignment from scratch"
        printf "  Choice [r/b/TIME/c/a]: "
        read -r start_choice </dev/tty
        case "$start_choice" in
            [Bb])   RESUME_DIR="$SESSION_DIR"; START_TIME="0"; BEGIN_MODE=1; HOLD_RIGHT_AT_START="" ;;
            [Cc])   RESUME_DIR="$SESSION_DIR"; START_TIME="$AUTO_RESUME_TC"; FORCE_BLINK_REALIGN=1 ;;
            [Aa])   retire_stale_alignment ;;  # RESUME_DIR stays empty -> Phase 1
            [0-9]*) RESUME_DIR="$SESSION_DIR"; START_TIME="$start_choice"; HOLD_RIGHT_AT_START="" ;;
            *)      RESUME_DIR="$SESSION_DIR"; START_TIME="$AUTO_RESUME_TC" ;;
        esac
    else
        # Alignment exists but no saved position yet: beginning or realign.
        echo ""
        echo "  No saved position yet.  Start from the beginning using this"
        echo "  alignment, or re-run alignment from scratch?"
        echo "    b    — start from the beginning    (reuse this alignment, default)"
        echo "    TIME — start at TIME on the ${AUTO_TIME_SIDE} timeline (e.g. 51:30 or 1:02:15)"
        echo "    a    — re-run alignment from scratch"
        printf "  Choice [b/TIME/a]: "
        read -r start_choice </dev/tty
        case "$start_choice" in
            [Aa])   retire_stale_alignment ;;  # RESUME_DIR stays empty -> Phase 1
            [0-9]*) RESUME_DIR="$SESSION_DIR"; START_TIME="$start_choice" ;;
            *)      RESUME_DIR="$SESSION_DIR"; START_TIME="0"; BEGIN_MODE=1 ;;
        esac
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
# cleanup() is defined here (before first use) so the EXIT trap covers all
# phases.  Phase-3 variables are guarded with :- so early exits are safe.
cleanup() {
    local session_status=$?
    if (( session_status == 0 )); then run_manifest_finish "$SESSION_RUN" || true; fi
    # Remove any alignment.json left in ~/Downloads by the browser.  If the
    # script exits before check_alignment_json() moves it to the session dir,
    # this prevents it from silently interfering with a later run.
    rm -f "${HOME}/Downloads/alignment.json"
    # Phase-3 temporaries (may be unset if we exit before Phase 3).
    [[ -n "${LUA_SCRIPT:-}"       ]] && rm -f "$LUA_SCRIPT"
    [[ -n "${LEFT_LABEL_FILE:-}"  ]] && rm -f "$LEFT_LABEL_FILE"
    [[ -n "${RIGHT_LABEL_FILE:-}" ]] && rm -f "$RIGHT_LABEL_FILE"
    [[ -n "${LEFT_SOCKET:-}"      ]] && rm -f "$LEFT_SOCKET"  2>/dev/null || true
    [[ -n "${RIGHT_SOCKET:-}"     ]] && rm -f "$RIGHT_SOCKET" 2>/dev/null || true
    [[ -n "${MARK_REQ:-}"         ]] && rm -f "$MARK_REQ"     2>/dev/null || true
    [[ -n "${WRITE_HELPER:-}"     ]] && rm -f "$WRITE_HELPER" 2>/dev/null || true
    [[ -n "${LEFT_PID:-}"         ]] && kill "$LEFT_PID"  2>/dev/null || true
    [[ -n "${RIGHT_PID:-}"        ]] && kill "$RIGHT_PID" 2>/dev/null || true
    [[ -n "${EVENT_LEFT_PID:-}"    ]] && kill "$EVENT_LEFT_PID"  2>/dev/null || true
    [[ -n "${EVENT_RIGHT_PID:-}"   ]] && kill "$EVENT_RIGHT_PID" 2>/dev/null || true
    stty sane 2>/dev/null || true  # restore terminal if mpv left it in raw mode
}
trap cleanup EXIT

if [[ "$SKIP_TO_PLAYBACK" == false ]]; then

echo ""
echo "============================================="
if [[ -n "${ALIGNMENT_SEED_JSON:-}" ]]; then
    echo "  Phase 1: Archived alignment recovery"
else
    echo "  Phase 1: Audio peak detection"
fi
echo "============================================="
echo ""

PHASE1_DONE=false
MANUAL_OFFSET=""
MANUAL_LEFT_TIME=""
MANUAL_RIGHT_TIME=""
ALIGNMENT_SOURCE="audio peak"

if [[ -n "${ALIGNMENT_SEED_JSON:-}" ]]; then
    ALIGNMENT_SOURCE="archived alignment"
    read -r MANUAL_OFFSET MANUAL_LEFT_TIME < <(python3 - "$ALIGNMENT_SEED_JSON" <<'PYEOF'
import json, sys
data = json.load(open(sys.argv[1]))
offset = float(data.get("offset", 0))
points = data.get("offset_points") or []
corrected = [p for p in points
             if p.get("extraction_revision") == "fixed-target-preroll-v2"
             or str(p.get("saved_by", "")).endswith("resume-left-v4-fixed-target-preroll")]
if corrected:
    points = corrected
if points:
    point = max(points, key=lambda item: float(item.get("secs", 0)))
    offset = float(point.get("offset", offset))
    left_time = float(point.get("secs", 0))
else:
    left_time = float(data.get("aligned_at_secs", 30))
print(f"{offset:.6f} {left_time:.6f}")
PYEOF
)
    MANUAL_RIGHT_TIME=$(python3 -c \
        "import sys; print(max(0, round(float(sys.argv[1]) - float(sys.argv[2]), 6)))" \
        "${MANUAL_LEFT_TIME}" "${MANUAL_OFFSET}")
    echo "  Reusing archived alignment as a provisional frame-alignment seed:"
    echo "    Source: $ALIGNMENT_SEED_JSON"
    echo "    LEFT : $(format_tc "$MANUAL_LEFT_TIME")"
    echo "    RIGHT: $(format_tc "$MANUAL_RIGHT_TIME")"
    echo "    Timeline difference: ${MANUAL_OFFSET}s"
    echo "  The blink comparator will still require visual confirmation."
    echo ""
fi

# Ask for one matching event's timestamp in each video. Concrete LEFT and
# RIGHT positions are easier to verify than a signed, directional offset.
enter_matching_event_times() {
    local left_input right_input parsed

    echo ""
    echo "  Find one unmistakable event present in both videos, then note the"
    echo "  timestamp shown by each player for that event."
    echo ""
    echo "  LEFT VIEW : ${LEFT_LABEL}"
    echo "              ${LEFT_FILE}"
    echo "  RIGHT VIEW: ${RIGHT_LABEL}"
    echo "              ${RIGHT_FILE}"
    echo ""
    while true; do
        printf "  Event time in LEFT view  (e.g. 10 or 01:23.500): "
        read -r left_input </dev/tty
        if [[ -n "$left_input" ]] && parsed=$(parse_time "$left_input"); then
            MANUAL_LEFT_TIME=$parsed
            break
        fi
        echo "  [ERROR] Enter a valid LEFT event time; it cannot be blank." >&2
    done
    while true; do
        printf "  Event time in RIGHT view (e.g. 15 or 01:28.500): "
        read -r right_input </dev/tty
        if [[ -n "$right_input" ]] && parsed=$(parse_time "$right_input"); then
            MANUAL_RIGHT_TIME=$parsed
            break
        fi
        echo "  [ERROR] Enter a valid RIGHT event time; it cannot be blank." >&2
    done
    MANUAL_OFFSET=$(python3 -c \
        "import sys; print(round(float(sys.argv[1]) - float(sys.argv[2]), 6))" \
        "${MANUAL_LEFT_TIME}" "${MANUAL_RIGHT_TIME}")
    ALIGNMENT_SOURCE="entered matching event"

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

launch_event_time_viewers() {
    local viewer_log="${SESSION_DIR}/event_time_viewers.log"

    echo ""
    echo "  Launching two independent, clearly labelled mpv views:"
    echo ""
    echo "    LEFT VIEW  = ${LEFT_LABEL}"
    echo "                 ${LEFT_FILE}"
    echo "    RIGHT VIEW = ${RIGHT_LABEL}"
    echo "                 ${RIGHT_FILE}"
    echo ""
    echo "  Viewer diagnostics: $viewer_log"
    # VLC's displayed position is not reliable after seeking in some MPEG
    # program streams: on a real trimmed DVD capture it displayed 00:45 while
    # showing content from about 00:28. blink_compare correctly decoded 00:45,
    # making a visually matched VLC timestamp appear roughly 17 seconds wrong.
    # Use mpv's high-resolution seek with a GOP preroll, the same strategy used
    # by phase 3, so the time shown here and the frame extracted by blink_compare
    # refer to the same decoded timeline position.
    mpv --no-config --pause --force-window=yes --keep-open=yes --osd-level=3 \
        --hr-seek=yes --hr-seek-demuxer-offset="$MPEG_HR_SEEK_PREROLL" \
        --title="LEFT VIEW — ${LEFT_LABEL}" \
        "$LEFT_FILE" </dev/null >>"$viewer_log" 2>&1 &
    EVENT_LEFT_PID=$!
    sleep 1
    mpv --no-config --pause --force-window=yes --keep-open=yes --osd-level=3 \
        --hr-seek=yes --hr-seek-demuxer-offset="$MPEG_HR_SEEK_PREROLL" \
        --title="RIGHT VIEW — ${RIGHT_LABEL}" \
        "$RIGHT_FILE" </dev/null >>"$viewer_log" 2>&1 &
    EVENT_RIGHT_PID=$!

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
        if [[ "$ALIGNMENT_SOURCE" == "archived alignment" ]]; then
            echo "  Using the archived calibration shown above as the provisional seed."
        else
            echo "  Using the matching-event timestamps entered above."
        fi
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
            echo "    v  — open clearly labelled accurate-seek views, then enter the event times"
            echo "    q  — quit"
            printf "  Choice [m/v/q]: "
            read -r choice </dev/tty
            case "$choice" in
                m|M)
                    enter_matching_event_times || continue
                    ;;
                v|V)
                    launch_event_time_viewers || continue
                    ;;
                q|Q) echo "  Quitting."; exit 0 ;;
                *)   echo "  Unknown choice."; continue ;;
            esac
            continue
        fi

        RAW_OFFSET=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[1]) - num(sys.argv[2]), 6))' "${PEAK_LEFT}" "${PEAK_RIGHT}")
    fi

    # Display offset in human-readable form
    ABS_OFFSET=$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${RAW_OFFSET}")
    OFFSET_TC=$(format_tc "$ABS_OFFSET")
    if [[ -n "$ALIGNMENT_FPS" ]]; then
        OFFSET_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${RAW_OFFSET}" "${ALIGNMENT_FPS}")
    else
        OFFSET_FRAMES="unknown"
    fi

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
        echo "  │  The matching event has the same timestamp in both videos."
    fi
    if [[ -n "$ALIGNMENT_FPS" ]]; then
        echo "  │  (~${OFFSET_FRAMES} frames at ${ALIGNMENT_FPS}fps)"
    else
        echo "  │  (frame distance unavailable: input FPS could not be read)"
    fi
    echo "  └─────────────────────────────────────────┘"
    echo ""
    echo "  Does this look reasonable?"
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) == 0 else 1)' "${RAW_OFFSET}" 2>/dev/null; then
        echo "    y — yes, coarse timestamps match; proceed to frame alignment"
    else
        echo "    y — yes, proceed to frame alignment"
    fi
    echo "    m — enter matching event positions instead"
    echo "    v — open clearly labelled accurate-seek views, then enter event positions"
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
            launch_event_time_viewers || continue
            ;;
        q|Q) echo "  Quitting."; exit 0 ;;
        *)   echo "  Unknown choice, please try again." ;;
    esac

done  # while PHASE1_DONE == false

# A coarse offset of exactly zero still does not prove frame alignment. The
# matching event may have been entered only to the nearest displayed second,
# as in the manual-viewer workflow, so Phase 2 must still blink-confirm it.
# --aligned is the explicit, intentional path for bypassing visual alignment.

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
case "$ALIGNMENT_SOURCE" in
    "archived alignment")
        echo "  This is the latest calibration point recovered from the archived session."
        ;;
    "entered matching event")
        echo "  This is the matching event position entered for the left view."
        ;;
    *)
        echo "  This is the audio peak position in the left file."
        ;;
esac

RESUME_BLINK_RIGHT=""
RESUME_BLINK_LEFT=""
if [[ -f "$RESUME_JSON" ]]; then
    RESUME_BLINK_RIGHT=$(python3 - "$RESUME_JSON" <<'PYEOF'
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("position_secs", ""))
except Exception:
    print("")
PYEOF
)
    if [[ -n "$RESUME_BLINK_RIGHT" ]]; then
        RESUME_BLINK_LEFT=$(python3 -c \
            "import sys; print(max(0, round(float(sys.argv[1]) + float(sys.argv[2]), 6)))" \
            "${RESUME_BLINK_RIGHT}" "${COARSE_OFFSET}")
    fi
fi
echo ""
echo "  Use this position? A visually distinctive moment (sharp edges,"
echo "  motion, text) gives a cleaner diff than a static wide shot."
echo ""
echo "    y       — use ${ALIGN_TC}"
if [[ -n "$RESUME_BLINK_LEFT" ]]; then
    echo "    r       — blink-compare at saved DV resume $(format_tc "$RESUME_BLINK_RIGHT")"
    echo "              (provisional LEFT position $(format_tc "$RESUME_BLINK_LEFT"))"
fi
echo "    TIME    — enter a different time (e.g. 5:30 or 1:02:15)"
echo "    q       — quit"
if [[ -n "$RESUME_BLINK_LEFT" ]]; then
    printf "  Choice [y/r/TIME/q]: "
else
    printf "  Choice [y/TIME/q]: "
fi
read -r choice </dev/tty

case "$choice" in
    y|Y|"")
        ALIGN_TIME="$DEFAULT_ALIGN_TIME"
        ;;
    r|R)
        if [[ -n "$RESUME_BLINK_LEFT" ]]; then
            ALIGN_TIME="$RESUME_BLINK_LEFT"
        else
            echo "[ERROR] No saved resume position is available."
            exit 1
        fi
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
#   R_START (= ALIGN_TIME - COARSE_OFFSET) >= 0
# This fails when the matching event's timestamp is later on the LEFT timeline
# by more than ALIGN_TIME.
#
# When R_START would be negative the right video's alignment point falls
# before its beginning.  Rather than letting blink_compare.sh abort with an
# error deep in the run, catch it here where we can offer a retry with a
# later alignment time instead of quitting entirely.
R_START_CHECK=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(num(sys.argv[2]) - float(sys.argv[1]), 6))' "${COARSE_OFFSET}" "${ALIGN_TIME}")
while python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)' "${R_START_CHECK}"; do
    MIN_ALIGN=$(python3 -c 'import sys; print(round(float(sys.argv[1]), 6))' "${COARSE_OFFSET}")
    echo "  [WARN] The right video's alignment point would be before its beginning."
    echo "         Alignment time : ${ALIGN_TC}  (${ALIGN_TIME}s)"
    echo "         Coarse offset  : ${COARSE_OFFSET}s"
    echo "         The matching event is later on the LEFT timeline."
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

# A comparator directory contains only generated HTML and JPEGs. Reuse it when
# the prior extraction completed, which is the normal case after Ctrl+C at the
# browser prompt. If extraction was interrupted, remove the incomplete output
# and rebuild it at the same deterministic path instead of accumulating retry
# directories. The path guard prevents cleanup outside this session.
REUSE_BLINK=false
if [[ -d "$BLINK_DIR" ]]; then
    LEFT_FRAME_COUNT=0
    RIGHT_FRAME_COUNT=0
    if [[ -d "$BLINK_DIR/frames_left" ]]; then
        LEFT_FRAME_COUNT=$(find "$BLINK_DIR/frames_left" -maxdepth 1 -type f -name 'frame_*.jpg' -printf . | wc -c)
    fi
    if [[ -d "$BLINK_DIR/frames_right" ]]; then
        RIGHT_FRAME_COUNT=$(find "$BLINK_DIR/frames_right" -maxdepth 1 -type f -name 'frame_*.jpg' -printf . | wc -c)
    fi

    if [[ -s "$BLINK_DIR/index.html" && "$LEFT_FRAME_COUNT" -gt 0 && \
          "$LEFT_FRAME_COUNT" -eq "$RIGHT_FRAME_COUNT" ]]; then
        REUSE_BLINK=true
        echo "  Reusing complete blink comparator (${LEFT_FRAME_COUNT} frame pairs)."
    else
        case "$BLINK_DIR" in
            "$SESSION_DIR"/align_*)
                echo "  Removing incomplete blink comparator: $BLINK_DIR"
                rm -rf -- "$BLINK_DIR"
                ;;
            *)
                echo "[ERROR] Refusing to remove unexpected comparator path: $BLINK_DIR" >&2
                exit 1
                ;;
        esac
    fi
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

if [[ "$REUSE_BLINK" == true ]]; then
    echo "  Using existing blink comparator: $BLINK_DIR"
else
    echo "  Running blink_compare.sh..."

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
fi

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
import json, os, sys
offset, left_label, right_label, aligned_at, left_file, right_file, out = sys.argv[1:8]
d = {"offset": float(offset), "left_label": left_label,
     "right_label": right_label, "aligned_at": aligned_at}
for key, path in (("left_file_size", left_file), ("right_file_size", right_file)):
    try:
        d[key] = os.path.getsize(path)
    except OSError:
        pass
with open(out, "w") as handle:
    json.dump(d, handle, indent=2)
' "$manual_off" "$LEFT_LABEL" "$RIGHT_LABEL" "$ALIGN_TC" \
  "$LEFT_FILE" "$RIGHT_FILE" "$ALIGNMENT_JSON"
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

CONFIRMED_TC=$(format_tc "$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${CONFIRMED_OFFSET}")")
if [[ -n "$ALIGNMENT_FPS" ]]; then
    CONFIRMED_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${CONFIRMED_OFFSET}" "${ALIGNMENT_FPS}")
else
    CONFIRMED_FRAMES="unknown"
fi

echo ""
echo "  ┌─────────────────────────────────────────┐"
echo "  │  Confirmed offset : ${CONFIRMED_OFFSET}s"
if [[ -n "$ALIGNMENT_FPS" ]]; then
    echo "  │  (~${CONFIRMED_FRAMES} frames at ${ALIGNMENT_FPS}fps)"
else
    echo "  │  (frame distance unavailable: input FPS could not be read)"
fi
echo "  │  Saved to: $ALIGNMENT_JSON"
echo "  └─────────────────────────────────────────┘"
# alignment.json is now authoritative; discard all old generated comparators,
# including abandoned attempts at other timestamps.
cleanup_blink_comparators
echo ""
echo "  Proceed to synchronized playback?"
PHASE2_RESUME_TC=""
if [[ -f "$RESUME_JSON" ]]; then
    PHASE2_RESUME_TC=$(python3 - "$RESUME_JSON" <<'PYEOF'
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("position_tc", ""))
except Exception:
    print("")
PYEOF
)
fi
if [[ -n "$PHASE2_RESUME_TC" ]]; then
    read -r _phase2_aligned_right _phase2_delta < <(python3 - \
        "$ALIGNMENT_JSON" "$RESUME_JSON" <<'PYEOF'
import json, sys
alignment = json.load(open(sys.argv[1]))
resume = json.load(open(sys.argv[2]))
left = alignment.get("aligned_at_secs")
offset = alignment.get("offset")
old = resume.get("position_secs")
if left is None or offset is None or old is None:
    print("none 0")
else:
    right = max(0.0, float(left) - float(offset))
    delta = right - float(old)
    # Include the normal 60-second periodic resume rollback.
    print(f"{right:.6f} {delta:.6f}" if abs(delta) <= 65.0 else "none 0")
PYEOF
)
    if [[ "$_phase2_aligned_right" != "none" ]]; then
        PHASE2_RESUME_TC=$(format_tc "$_phase2_aligned_right")
        HOLD_RIGHT_AT_START=1
        echo "  Resume adjusted by ${_phase2_delta}s to the blink-confirmed DV frame."
    fi
fi
if [[ -n "$PHASE2_RESUME_TC" ]]; then
    echo "    r       — resume DV from $PHASE2_RESUME_TC (default)"
fi
echo "    y       — start from beginning"
echo "    TIME    — yes, start at TIME in left file (e.g. 45:00)"
echo "    q       — quit (alignment saved, resume later with --resume)"
if [[ -n "$PHASE2_RESUME_TC" ]]; then
    printf "  Choice [r/y/TIME/q]: "
else
    printf "  Choice [y/TIME/q]: "
fi
read -r choice </dev/tty

case "$choice" in
    r|R|"")
        if [[ -n "$PHASE2_RESUME_TC" ]]; then
            START_TIME="$PHASE2_RESUME_TC"
        else
            START_TIME="0"
            BEGIN_MODE=1
        fi
        ;;
    y|Y)
        START_TIME="0"
        BEGIN_MODE=1
        HOLD_RIGHT_AT_START=""
        ;;
    q|Q)
        echo ""
        echo "  Alignment saved. Resume later with:"
        echo "  dv_annotate.sh --resume $SESSION_DIR \\"
        echo "    --start TIME \\"
        echo "    \"$LEFT_FILE\" \"$RIGHT_FILE\""
        exit 0
        ;;
    *)
        START_TIME=$(parse_time "$choice") || {
            echo "[ERROR] Could not parse time: $choice"
            exit 1
        }
        HOLD_RIGHT_AT_START=""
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
    if [[ "$LEFT_VF" == "bwdif" ]]; then
        echo "  [Deinterlace] Left  : interlaced — bwdif applied"
    else
        echo "  [Deinterlace] Left  : progressive — no filter"
    fi
    if [[ "$RIGHT_VF" == "bwdif" ]]; then
        echo "  [Deinterlace] Right : interlaced — bwdif applied"
    else
        echo "  [Deinterlace] Right : progressive — no filter"
    fi
else
    echo "  [Deinterlace] Disabled (--no-deinterlace)"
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

if [[ -f "$RESUME_JSON" && "$START_TIME" == "0" && -z "${BEGIN_MODE:-}" ]]; then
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
                START_TIME="$manual_time"
            fi
        elif [[ -n "$resume_answer" && ! "$resume_answer" =~ ^[Yy]$ ]]; then
            # User typed a time directly instead of Y/N
            START_TIME="$resume_answer"
            RESUMED_FROM_JSON=true
        else
            START_TIME="$RESUME_TC"
            RESUMED_FROM_JSON=true
        fi
    fi
fi

# Offer blink realign if resume.json provided the start time (either via
# --resume or auto-detected), and the resume position is far enough from the
# last calibration point to warrant re-checking alignment.
# A threshold of 0 deliberately means "always offer realignment" (as stated
# by --help), not "disable realignment". This is used by checkpoint-driven
# workflows that require a fresh blink comparison rather than merely opening
# side-by-side playback with the current drift estimate. A confirmed scalar
# offset of exactly zero is also a valid calibration and must not suppress it.
if [[ ( -n "$RESUME_DIR" || "$RESUMED_FROM_JSON" == true ) \
      && -n "$BLINK_SCRIPT" && -x "$BLINK_SCRIPT" \
      && "$START_TIME" != "0" \
      && -z "$ALIGNED" ]]; then
    ALIGNED_AT_SECS=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('aligned_at_secs', 0))
" "${ALIGNMENT_JSON}" 2>/dev/null || echo "0")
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
print(abs(float(sys.argv[1]) - float(sys.argv[2])) / 60)
" "${RESUME_SECS}" "${ALIGNED_AT_SECS}" 2>/dev/null || echo "0")
    NEEDS_REALIGN=$(python3 -c "
import sys
print('yes' if float(sys.argv[1]) >= float(sys.argv[2]) else 'no')
" "${DRIFT_MINS}" "${REALIGN_THRESHOLD}" 2>/dev/null || echo "no")
    if [[ "$NEEDS_REALIGN" == "yes" || -n "$FORCE_BLINK_REALIGN" ]]; then
        realign_answer=""
        if [[ -z "$FORCE_BLINK_REALIGN" ]]; then
            echo ""
            printf "  Last alignment was %.1f minutes from resume point. Run blink comparator to realign? [Y/n] " "$DRIFT_MINS"
            read -r realign_answer </dev/tty
        fi
        if [[ ! "$realign_answer" =~ ^[Nn]$ ]]; then
            echo ""
            echo "  Running blink comparator at resume position..."
            BLINK_OUT_DIR="${SESSION_DIR}/align_$(echo "$START_TIME" | tr ':.' '_')"
            # Seed the comparator from the saved calibration nearest the resume
            # position.  With three locally consistent nodes, interpolate the
            # same piecewise-linear drift model used for playback startup;
            # otherwise use the nearest saved point.  The scalar offset is only
            # a fallback for alignment files without usable offset_points.
            BLINK_INITIAL_OFFSET=$(python3 - "$ALIGNMENT_JSON" "$CONFIRMED_OFFSET" "$RESUME_SECS" << 'PYEOF'
import sys, json
path, scalar, start = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
CLUSTER_RADIUS = 60.0
STRAIGHTNESS_TOLERANCE = 1.0 / 29.97
CLUSTER_OFFSET_TOLERANCE = STRAIGHTNESS_TOLERANCE
off = scalar
try:
    raw = json.load(open(path)).get('offset_points') or []
    corrected = [p for p in raw
                 if p.get('extraction_revision') == 'fixed-target-preroll-v2'
                 or str(p.get('saved_by', '')).endswith('resume-left-v4-fixed-target-preroll')]
    if corrected: raw = corrected
    pts = sorted({(round(float(p['secs']), 6), round(float(p['offset']), 6))
                  for p in raw})
    nodes = []
    i = 0
    while i < len(pts):
        j = i + 1
        min_off = max_off = pts[i][1]
        while j < len(pts) and pts[j][0] - pts[i][0] <= CLUSTER_RADIUS:
            candidate_min = min(min_off, pts[j][1])
            candidate_max = max(max_off, pts[j][1])
            if candidate_max - candidate_min > CLUSTER_OFFSET_TOLERANCE:
                break
            min_off, max_off = candidate_min, candidate_max
            j += 1
        chunk = pts[i:j]
        nodes.append((sum(s for s, _ in chunk) / len(chunk),
                      sum(o for _, o in chunk) / len(chunk)))
        i = j
    if len(nodes) == 1:
        off = nodes[0][1]
    elif len(nodes) >= 2:
        nearest = min(nodes, key=lambda nd: abs(nd[0] - start))
        straight = False
        if len(nodes) >= 3:
            nearest3 = sorted(nodes, key=lambda nd: abs(nd[0] - start))[:3]
            a, b, c = sorted(nearest3, key=lambda nd: nd[0])
            if c[0] > a[0]:
                predicted = a[1] + (c[1] - a[1]) * (b[0] - a[0]) / (c[0] - a[0])
                straight = abs(b[1] - predicted) <= STRAIGHTNESS_TOLERANCE
        if straight:
            lo = 0
            while lo < len(nodes) - 2 and start > nodes[lo + 1][0]:
                lo += 1
            (s0, o0), (s1, o1) = nodes[lo], nodes[lo + 1]
            off = o0 + (o1 - o0) * (start - s0) / (s1 - s0) if s1 > s0 else o0
        else:
            off = nearest[1]
except Exception:
    pass
print(round(off, 6))
PYEOF
)
            echo "  Initial offset from saved calibrations: ${BLINK_INITIAL_OFFSET}s"
            # --start on a resumed comparison is expressed on the unadjusted
            # playback timeline: RIGHT/DV when the offset is non-negative,
            # LEFT/MPG when it is negative. blink_compare.sh -t is always a
            # LEFT/MPG timestamp. Convert before extraction so its saved
            # aligned_at_secs remains on the documented left-file timeline.
            # For a non-negative offset, the paired DV frame remains exactly
            # RESUME_SECS; for a negative offset START_TIME is already left.
            BLINK_LEFT_SECS=$(python3 - "$RESUME_SECS" "$BLINK_INITIAL_OFFSET" <<'PYEOF'
import sys
start, offset = map(float, sys.argv[1:])
print(round(start + offset, 6) if offset >= 0 else round(start, 6))
PYEOF
)
            echo "  Blink LEFT/MPG position: ${BLINK_LEFT_SECS}s"
            # A prior run may have been interrupted while its browser was open.
            # Rebuild this deterministic path because frame count, extraction
            # logic, or the initial model may have changed since that attempt.
            if [[ -d "$BLINK_OUT_DIR" ]]; then
                case "$BLINK_OUT_DIR" in
                    "$SESSION_DIR"/align_*)
                        echo "  Removing previous blink comparator at this checkpoint."
                        rm -rf -- "$BLINK_OUT_DIR"
                        ;;
                    *)
                        echo "[ERROR] Refusing to remove unexpected comparator path: $BLINK_OUT_DIR" >&2
                        exit 1
                        ;;
                esac
            fi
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
            "$BLINK_SCRIPT" \
                -t "$BLINK_LEFT_SECS" \
                -o "$BLINK_INITIAL_OFFSET" \
                -r 1 -n "$BLINK_FRAMES" \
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
            REALIGN_ADOPTED=false
            if [[ -f "$DOWNLOADS_JSON" ]]; then
                if [[ "$DOWNLOADS_JSON" -nt "$ALIGNMENT_JSON" ]]; then
                    merge_alignment_from "$DOWNLOADS_JSON"
                    stamp_alignment_file_sizes
                    REALIGN_ADOPTED=true
                    echo "  Merged updated alignment.json from ~/Downloads/"
                else
                    echo "  [WARN] ~/Downloads/alignment.json is older than session file — ignoring."
                    echo "         If you just saved it, click Save Offset again and press Enter."
                    read -r </dev/tty
                    if [[ -f "$DOWNLOADS_JSON" && "$DOWNLOADS_JSON" -nt "$ALIGNMENT_JSON" ]]; then
                        merge_alignment_from "$DOWNLOADS_JSON"
                        stamp_alignment_file_sizes
                        REALIGN_ADOPTED=true
                        echo "  Merged updated alignment.json from ~/Downloads/"
                    fi
                fi
            fi
            if [[ "$REALIGN_ADOPTED" != true ]]; then
                echo "[ERROR] No new alignment was adopted; keeping the comparator files for retry." >&2
                exit 1
            fi
            # Re-read the updated offset
            CONFIRMED_OFFSET=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d['offset'])
" "${ALIGNMENT_JSON}")
            echo "  Updated offset: ${CONFIRMED_OFFSET}s"
            cleanup_blink_comparators
        fi
    fi
fi

START_SECS=$(parse_time "$START_TIME")

# START_SECS is interpreted on the timeline whose starting timestamp is not
# adjusted by the offset. The other view starts at the corresponding timestamp
# so both show the same tape content.
#
# CONFIRMED_OFFSET = left_peak_time - right_peak_time
#   Positive: left starts at START_SECS + offset; right at START_SECS
#   Negative: left starts at START_SECS; right at START_SECS + |offset|
# Offset at the starting position from the cluster-averaged piecewise-linear
# drift model over offset_points (measured drift is not globally linear, so
# points within 60s are averaged into nodes, nodes joined piecewise, end
# segments extrapolated) -- but ONLY where the 3 nodes nearest START_SECS
# actually confirm a straight line; otherwise falls back to the single
# nearest node's flat offset.  Mirrors reasonably_straight()/model_offset()
# in the Lua script below exactly (same CLUSTER_RADIUS, same frame-based
# straightness tolerance, same 3-nearest-node check) -- this computation was
# the one place that check was never ported to after being added to the Lua
# side, so a fresh launch could compute a different, less-trustworthy
# initial offset than the live model would give for the same position; keep
# the two in sync going forward.  Falls back to the flat CONFIRMED_OFFSET
# with fewer than one node. START_SECS uses the unadjusted view's timeline;
# evaluating the model there rather than in left time errs by slope*offset
# (sub-millisecond at these drift rates), which is ignorable.
START_OFFSET=$(python3 - "$ALIGNMENT_JSON" "$CONFIRMED_OFFSET" "$START_SECS" << 'PYEOF'
import sys, json
path, scalar, start = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
CLUSTER_RADIUS = 60.0
FRAME_PERIOD = 1.0 / 29.97
STRAIGHTNESS_TOLERANCE = FRAME_PERIOD
CLUSTER_OFFSET_TOLERANCE = FRAME_PERIOD
off = scalar
try:
    raw = json.load(open(path)).get('offset_points') or []
    corrected = [p for p in raw
                 if p.get('extraction_revision') == 'fixed-target-preroll-v2'
                 or str(p.get('saved_by', '')).endswith('resume-left-v4-fixed-target-preroll')]
    if corrected: raw = corrected
    pts = sorted({(round(float(p['secs']), 6), round(float(p['offset']), 6))
                  for p in raw})
    nodes = []
    i = 0
    while i < len(pts):
        j = i + 1
        min_off = max_off = pts[i][1]
        while j < len(pts) and pts[j][0] - pts[i][0] <= CLUSTER_RADIUS:
            candidate_min = min(min_off, pts[j][1])
            candidate_max = max(max_off, pts[j][1])
            if candidate_max - candidate_min > CLUSTER_OFFSET_TOLERANCE:
                break
            min_off, max_off = candidate_min, candidate_max
            j += 1
        chunk = pts[i:j]
        nodes.append((sum(s for s, _ in chunk) / len(chunk),
                      sum(o for _, o in chunk) / len(chunk)))
        i = j
    n = len(nodes)
    if n == 1:
        off = nodes[0][1]
    elif n >= 2:
        # nearest_node(): single closest node by raw time-distance to start.
        nearest = min(nodes, key=lambda nd: abs(nd[0] - start))
        # reasonably_straight(): 3 nodes nearest start (by time-distance),
        # sorted chronologically; middle one must fall within
        # STRAIGHTNESS_TOLERANCE of the line through the two outer ones.
        straight = False
        if n >= 3:
            nearest3 = sorted(nodes, key=lambda nd: abs(nd[0] - start))[:3]
            a, b, c = sorted(nearest3, key=lambda nd: nd[0])
            if c[0] > a[0]:
                predicted_b = a[1] + (c[1] - a[1]) * (b[0] - a[0]) / (c[0] - a[0])
                straight = abs(b[1] - predicted_b) <= STRAIGHTNESS_TOLERANCE
        if not straight:
            off = nearest[1]
        else:
            lo = 0
            while lo < n - 2 and start > nodes[lo + 1][0]:
                lo += 1
            (s0, o0), (s1, o1) = nodes[lo], nodes[lo + 1]
            off = o0 + (o1 - o0) * (start - s0) / (s1 - s0) if s1 > s0 else o0
except Exception:
    pass
print(round(off, 6))
PYEOF
)

# Calibration points for the Lua drift model, flattened to "leftsecs:offset;..."
# (same ;-token convention as DUAL_MARKS).  Empty when alignment.json has
# fewer than two points -- the Lua side then degrades to the flat offset.
OFFSET_POINTS_FLAT=$(python3 -c "
import json, sys
try:
    pts = json.load(open(sys.argv[1])).get('offset_points') or []
    corrected = [p for p in pts
                 if p.get('extraction_revision') == 'fixed-target-preroll-v2'
                 or str(p.get('saved_by', '')).endswith('resume-left-v4-fixed-target-preroll')]
    if corrected: pts = corrected
    m = sorted({round(float(p['secs']),6): round(float(p['offset']),6) for p in pts}.items())
    print(';'.join('%g:%g' % (s,o) for s,o in m) if len(m) >= 2 else '')
except Exception:
    print('')
" "${ALIGNMENT_JSON}" 2>/dev/null || echo "")

ABS_OFFSET=$(python3 -c 'import sys; print(abs(float(sys.argv[1])))' "${START_OFFSET}")

if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 0 else 1)' "${START_OFFSET}"; then
    LEFT_START=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))' "${START_SECS}" "${ABS_OFFSET}")
    RIGHT_START="$START_SECS"
    START_TIME_DESC="the RIGHT view [$RIGHT_LABEL]"
else
    LEFT_START="$START_SECS"
    RIGHT_START=$(python3 -c 'import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))' "${START_SECS}" "${ABS_OFFSET}")
    START_TIME_DESC="the LEFT view [$LEFT_LABEL]"
fi

LEFT_START_TC=$(format_tc "$LEFT_START")
RIGHT_START_TC=$(format_tc "$RIGHT_START")

echo ""
echo "  Left  [$LEFT_LABEL]  starts at : ${LEFT_START_TC}"
echo "  Right [$RIGHT_LABEL] starts at : ${RIGHT_START_TC}"
if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) != 0 else 1)' "${CONFIRMED_OFFSET}" 2>/dev/null; then
    OFFSET_DESC="${ABS_OFFSET}s between the displayed timestamps"
else
    OFFSET_DESC="same timestamp in both views"
fi
echo "  Timeline difference at start: ${OFFSET_DESC}"
echo ""
echo "  Controls (click either window for keyboard focus):"
echo ""
echo "  Playback:"
echo "    Space       Pause / resume both"
echo "    Left/Right  Seek back / forward 5 seconds in both"
echo "    Down/Up     Seek back / forward 1 minute in both"
echo "    Shift+PgDn/PgUp  Seek back / forward 10 minutes in both"
echo "    , / .       Step one frame back / forward in both"
echo "    z / x       Nudge right (DV) ±1 frame — fine alignment"
echo "    Z / X       Seek right (DV) ±2 seconds — coarse alignment (crosses GOP)"
echo "                (none of these modify alignment.json)"
echo ""
echo "  Audio:"
echo "    a           Mute / unmute this window only"
echo "    m           Mute both simultaneously"
echo "    M           Unmute both simultaneously"
echo "    Left video  → left ear (full mono mix of both channels)"
echo "    Right video → right ear (full mono mix of both channels)"
echo "    Note: the DV is always on the right (frame-exact nudging only works on it)"
echo ""
echo "  Navigation:"
echo "    q           Quit both windows"
echo "    Ctrl+C      (in terminal) Kill both windows"
echo ""
echo "  Position saved to ${RESUME_JSON} every 60s — resume prompt on next launch"
echo ""

read -r SCREEN_W SCREEN_H SCREEN_X SCREEN_Y < <(screen_geometry)
set_mpv_placed

# Each window gets half the screen width, full height minus taskbar
WIN_W=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(int(num(sys.argv[1])) // 2)' "${SCREEN_W}")
WIN_H=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(int(num(sys.argv[1])) - 60)' "${SCREEN_H}")  # leave room for taskbar
# Absolute X positions on the target screen
LEFT_X="$SCREEN_X"
RIGHT_X=$(python3 -c "
import sys
print(int(sys.argv[1]) + int(sys.argv[2]))" "${SCREEN_X}" "${WIN_W}")

echo "  Screen: ${SCREEN_W}x${SCREEN_H} at +${SCREEN_X}+${SCREEN_Y}${DISPLAY_SCREEN:+ ($DISPLAY_SCREEN)}"
echo "  Each window: ${WIN_W}x${WIN_H}"
echo ""

# ------------------------------------------------------------------------------
# Lua IPC script — written to a temp file, loaded by both mpv instances.
# Both instances connect to each other's IPC socket and mirror all
# transport commands. The swap toggle exchanges window titles and the
# IPC roles so the user always sees correct labels.
# ------------------------------------------------------------------------------
LUA_SCRIPT=$(mktemp /tmp/dual_sync_XXXXXX.lua)
LEFT_SOCKET=$(mktemp -u /tmp/mpv_left_XXXXXX)
RIGHT_SOCKET=$(mktemp -u /tmp/mpv_right_XXXXXX)

# Write the label files so the Lua script can read them
LEFT_LABEL_FILE=$(mktemp /tmp/mpv_llabel_XXXXXX.txt)
RIGHT_LABEL_FILE=$(mktemp /tmp/mpv_rlabel_XXXXXX.txt)
echo "$LEFT_LABEL"  > "$LEFT_LABEL_FILE"
echo "$RIGHT_LABEL" > "$RIGHT_LABEL_FILE"

cat > "$LUA_SCRIPT" << 'LUAEOF'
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
local hold_right_at_start = os.getenv("DUAL_HOLD_RIGHT_AT_START") == "1"
-- saved_offset is the alignment.json flat offset, used by model_offset() ONLY
-- as the fallback when there are zero calibration nodes (see model_offset
-- below).  offset_secs is the LIVE offset (z/x/Z/X nudges mutate it).
--
-- IMPORTANT: once real blink-comparator offset_points exist (the normal
-- case), model_offset() ignores saved_offset entirely and evaluates the
-- drift curve instead -- so '=' does NOT "return to the most recently saved
-- alignment" the way the name suggests; it returns to whatever the drift
-- curve says.  'S' does write into offset_points (see save_offset_to_
-- alignment in the shell, and save_offset() below), and do_resync_left()
-- reloads offset_nodes from alignment.json fresh on every '=' press (see
-- reload_offset_nodes() below), so a mid-session 'S' save IS reflected the
-- next time '=' is pressed -- no restart needed.  What it does NOT reflect
-- is z/x/Z/X nudges or frame-steps that were never saved with 'S'; the
-- confirmation guard in do_resync_left() exists for exactly that gap.
local saved_offset = tonumber(os.getenv("DUAL_OFFSET") or "0")

-- Drift model from alignment.json's offset_points (exported by the shell
-- as "leftsecs:offset;...").  Measured drift on these tapes is NOT globally
-- linear (it can rise then fall on one tape), so a single fitted line
-- misrepresents it.  Instead: points within CLUSTER_RADIUS seconds are
-- averaged into one calibration node only while their offsets agree within
-- one frame (individual measurements carry ~±1 frame of noise, so repeated
-- 'S' presses near one position tighten the node rather than kink the curve).
-- Conflicting nearby blink points must remain separate: averaging two real
-- points 29.5s apart that differed by ten frames caused Phase 3 to launch
-- exactly ten frames away from the newly confirmed alignment. Nodes are
-- joined piecewise-linearly --
-- but ONLY where 3 nearby nodes actually confirm a straight line (see
-- reasonably_straight() below); elsewhere the model falls back to the
-- single nearest node's flat offset.  Mirrors the START_OFFSET python in
-- the shell -- keep the two in sync.
local CLUSTER_RADIUS = 60
local frame_period    = 1.0 / 29.97  -- seconds per frame
local CLUSTER_OFFSET_TOLERANCE = frame_period

-- How far the middle of the 3 calibration nodes nearest t may deviate from
-- the straight line through its two neighbors before the model distrusts
-- the slope implied by them.  This is an offset-time tolerance, not a
-- slope tolerance, and that's deliberate: the same absolute offset noise
-- (~subframe to ~1 frame after clustering) has to be spread over less time
-- when the two points defining a slope are close together, so a fixed
-- offset tolerance is automatically STRICTER on closely-spaced points --
-- exactly the "closer together, more an error impacts the slope" case a
-- raw slope-difference threshold would fail to penalize.
local STRAIGHTNESS_TOLERANCE = frame_period

-- Parses the same "secs:offset;secs:offset;..." format the shell exports as
-- DUAL_OFFSET_POINTS, and clusters it into nodes.  Pulled out into its own
-- function (rather than inline at startup, the original shape) so
-- reload_offset_nodes() below can rebuild the model from a fresh read of
-- alignment.json at '=' time using the exact same logic, instead of only
-- ever seeing the snapshot taken when the script launched.
local function build_offset_nodes(flat)
    local pts = {}
    for tok in string.gmatch(flat or "", "[^;]+") do
        local s, o = tok:match("^(%-?[%d%.]+):(%-?[%d%.]+)$")
        if s and o then pts[#pts + 1] = { secs = tonumber(s), off = tonumber(o) } end
    end
    table.sort(pts, function(a, b) return a.secs < b.secs end)
    local nodes = {}
    local i = 1
    while i <= #pts do
        local j, ss, so = i + 1, pts[i].secs, pts[i].off
        local min_off, max_off = pts[i].off, pts[i].off
        while j <= #pts and pts[j].secs - pts[i].secs <= CLUSTER_RADIUS do
            local candidate_min = math.min(min_off, pts[j].off)
            local candidate_max = math.max(max_off, pts[j].off)
            if candidate_max - candidate_min > CLUSTER_OFFSET_TOLERANCE then break end
            min_off, max_off = candidate_min, candidate_max
            ss = ss + pts[j].secs
            so = so + pts[j].off
            j = j + 1
        end
        local cnt = j - i
        nodes[#nodes + 1] = { secs = ss / cnt, off = so / cnt }
        i = j
    end
    return nodes
end

local offset_nodes = build_offset_nodes(os.getenv("DUAL_OFFSET_POINTS") or "")

-- The single calibration node nearest t in time -- nearest by raw distance,
-- so a node AFTER t can win over one before it if it's closer.  Used both
-- as the low-confidence fallback in model_offset() and to pick the 3
-- nearest nodes for reasonably_straight() below.
local function nearest_node(t)
    local best, best_d = offset_nodes[1], math.huge
    for i = 1, #offset_nodes do
        local d = math.abs(offset_nodes[i].secs - t)
        if d < best_d then best, best_d = offset_nodes[i], d end
    end
    return best
end

-- True if the drift curve is locally linear enough near t to trust a
-- slope: takes the 3 calibration nodes nearest t in time, fits a line
-- through the two outer ones, and checks how far the middle one falls
-- from it.  Needs 3 distinct nodes to judge at all -- with fewer (0, 1, or
-- 2), there is no independent third point to confirm a slope against, so
-- it can never be judged trustworthy; model_offset() falls back to
-- nearest_node() in that case too.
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
    return math.abs(B.off - predicted_B) <= STRAIGHTNESS_TOLERANCE
end

local function model_offset(t)
    local n = #offset_nodes
    if n == 0 or not t then return saved_offset end
    if n == 1 then return offset_nodes[1].off end
    if not reasonably_straight(t) then
        -- Fewer than 3 nodes exist, or the 3 nearest t don't confirm a
        -- straight line: don't trust a slope here, use the flat offset of
        -- whichever single calibration node is nearest t (before or after).
        return nearest_node(t).off
    end
    -- Pick the segment containing t; end segments extend outward
    -- (extrapolation with the end segment's slope).
    local lo = 1
    while lo < n - 1 and t > offset_nodes[lo + 1].secs do lo = lo + 1 end
    local a, b = offset_nodes[lo], offset_nodes[lo + 1]
    if b.secs <= a.secs then return a.off end
    return a.off + (b.off - a.off) * (t - a.secs) / (b.secs - a.secs)
end

-- Red marker overlay: DV times of existing marks (this session adds more live).
-- RIGHT (DV) compares its time-pos directly; LEFT (DVD) maps each through the
-- live offset (DVD time = DV time + offset_secs) so the cue lands on the
-- matching DVD frame.  Reused from view_dropout.sh (mp.set_osd_ass + near()).
local marks = {}
for tok in string.gmatch(os.getenv("DUAL_MARKS") or "", "[^;]+") do
    local v = tonumber(tok)
    if v then marks[#marks + 1] = v end
end
local RED_WINDOW = 0.5
local write_helper = os.getenv("DUAL_WRITE_HELPER") or ""
local dialog       = os.getenv("DUAL_DIALOG")       or "zenity"
local chapters_raw = os.getenv("DV_ANN_CHAPTERS_RAW") or ""
local glitches_tsv = os.getenv("DV_ANN_GLITCH_TSV") or ""
local load_chapters
local chapter_cache = {}
local chapter_cache_at = -1
local help_visible = false
local log_file    = os.getenv("DUAL_LOG_FILE") or ""
local debug_log   = (os.getenv("DUAL_DEBUG") or "") ~= ""
local script_ver  = os.getenv("SCRIPT_VERSION") or "unknown"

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

-- An error is also printed in the terminal.
local function elog(msg)
    write_log("ERROR: " .. msg)
    mp.msg.error(msg)
end

-- Verbose sync-state logger: writes a full state snapshot on every offset
-- mutation when --debug is active.  Each line records the event, both
-- anchors, offset_secs, right_minus_left, fine_disp_secs, the model
-- prediction at anchor_left, and the residual (offset_secs - model).
-- Grep the log for "SYNC:" to extract just these lines.
local debug_sync = (os.getenv("DUAL_DEBUG") or "") ~= ""
local function dsync(event)
    -- Offset state (anchor_left, offset_secs, etc.) only exists on the left
    -- instance; calling this on the right crashes on nil format arguments and
    -- kills the entire Lua script — including all key bindings registered
    -- after the crash point (z/x nudge, S save, etc.).
    if side ~= "left" then return end
    if not debug_sync or log_file == "" then return end
    local f = io.open(log_file, "a")
    if f then
        local t = os.date("%H:%M:%S")
        -- Guard every value: observers can fire before state locals are in
        -- scope (mp.observe_property fires immediately on registration when
        -- the property already has a value, e.g. --pause at startup).
        local al  = anchor_left      or -1
        local ar  = anchor_right     or -1
        local os_ = offset_secs      or 0
        local rml = right_minus_left or 0
        local fd  = fine_disp_secs   or 0
        local m   = model_offset(al ~= -1 and al or 0)
        f:write(string.format(
            "[%s][%s] SYNC: %-20s aL=%.3f aR=%.3f off=%.4f rml=%.4f fine=%.3f model=%.4f resid=%+.4f\n",
            t, side, event, al, ar, os_, rml, fd, m, os_ - m))
        f:close()
    end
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
-- Preserve the pre-seek playback state across rapid repeated [/]{/} presses.
-- The most recent seek restores playback only after both views have settled.
local dual_seek_resume_pending = false

-- Constant offset between right and left start positions.
-- right_minus_left = RIGHT_START - LEFT_START.
-- Used by the time-pos observer to derive anchor_right from anchor_left
-- without depending on the sign convention of offset_secs.
local right_minus_left = anchor_right - anchor_left

-- DV-only hunt state (left instance only -- see step_dv_only()/
-- reconcile_dv_hunt() below).  True while ,/. has stepped the DV (right)
-- to look for a chapter/glitch point without having reconciled the MPEG
-- (left), which is left completely frozen during the hunt.
local dv_hunt_pending = false
-- Reconciliation is asynchronous: MPEG seeks, reports where it really
-- landed, then DV chases that measured position. If Space is pressed while
-- this is underway, resume_after_reconcile defers playback until both sides
-- have settled instead of racing the correction.
local reconcile_in_progress = false
local resume_after_reconcile = false

-- MPEG-only inspect state (left instance only -- see step_mpeg_only()/
-- restore_mpeg_inspect() below).  True while </> has stepped the MPEG
-- (left) to check whether a DV-visible glitch is also present in the
-- MPEG capture, without moving the DV.  mpeg_inspect_anchor holds the
-- MPEG position to snap back to when inspection ends.
local mpeg_inspect_pending = false
local mpeg_inspect_anchor  = nil
-- Track mute state
local my_muted = false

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
        "  [Space=pause  ,/.=DV-hunt  </>=MPEG-inspect  r=restore  arrows=seek  " ..
        "z/x=nudge  Z/X=coarse  ==resync  S=save-offset" ..
        "  t=½speed  g=glitch  c=chapter  e=edit  Del=delete  PgUp/PgDn=chapters  q=quit]")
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

-- Synchronized seeks must measure both landing positions while neither view
-- is advancing.  Otherwise the 0.2s DV chase-settle interval can be mistaken
-- for a real offset change when [/] or {/} is pressed during playback.
local function pause_for_dual_seek()
    if not mp.get_property_bool("pause") then
        dual_seek_resume_pending = true
    end
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
end

local function finish_dual_seek_pause()
    if not dual_seek_resume_pending then return end
    dual_seek_resume_pending = false
    mp.set_property_bool("pause", false)
    send_peer('{"command":["set_property","pause",false]}')
    dlog("dual seek settled; restored prior playing state")
end

-- ============================================================================
-- CRITICAL: mpv's "seek" command takes exactly TWO arguments after the
-- target: <target> <flags>, where <flags> is a SINGLE string, combining
-- target-type (absolute/relative/...) and precision (exact/keyframes) with
-- "+" -- e.g. "absolute+exact", NOT "absolute", "exact" as separate
-- arguments/array elements.  This was silently wrong throughout this file
-- for a long time: passing them separately doesn't error, it just fails to
-- apply "exact" precision, silently falling back to keyframe-only seeking.
-- On DV (intra-frame, every frame IS a keyframe) this is indistinguishable
-- from exact seeking, so it looked completely fine on the DV side -- but on
-- GOP-encoded MPEG-2 (keyframes only every N frames, 15 frames = 0.5005s at
-- 29.97fps on standard DVD-Video encoding) every affected seek silently
-- snapped to the nearest GOP boundary instead of the requested frame.  This
-- was the actual cause of a multi-session debugging saga where [/] seemed
-- to lose sync after repeated presses -- every seek-settle-timing fix tried
-- along the way (fixed delay, position-stability polling, the
-- playback-restart event) was chasing a symptom, because the seek was
-- always landing exactly where it was actually (wrongly) told to go.
-- If you add a new seek command anywhere in this file, use one combined
-- flags string: mp.commandv("seek", target, "absolute+exact") locally, or
-- '{"command":["seek",target,"absolute+exact"]}' over the peer socket.
-- ============================================================================

-- Query a numeric property from the peer over the same IPC socket.
-- mpv replies on the connection and socat relays it back to us.
-- Returns nil on any failure (peer gone, timeout, unparsable reply) so
-- callers can fall back to derived values.
local function query_peer_number(prop)
    if peer_sock == "" then return nil end
    local handle = io.popen(string.format(
        "echo '{\"command\":[\"get_property\",\"%s\"]}' | socat -t 0.3 - UNIX-CONNECT:%s 2>/dev/null",
        prop, peer_sock))
    if not handle then return nil end
    local out = handle:read("*a") or ""
    handle:close()
    local val = out:match('"data"%s*:%s*(%-?[%d%.]+)')
    return val and tonumber(val) or nil
end

-- Waits for the LOCAL instance's next seek to genuinely complete (mpv's
-- playback-restart event -- see below for why), then calls cb() with no
-- arguments; the caller reads whatever properties it needs at that point.
-- Returns a generation stamp so a multi-stage continuation (see
-- seek_fine()/seek_coarse_jump() below) can check it hasn't been
-- superseded by a newer seek at each stage, not just the first.
--
-- This only ever waits for the LOCAL (left) side, by design -- see the
-- chase pattern in seek_fine()/seek_coarse_jump() for why.  In short:
-- RIGHT (DV) reliably lands wherever it's told, essentially always within
-- milliseconds. LEFT (MPEG-2, GOP-encoded) formerly landed 0.3-0.5s late
-- even with correct "absolute+exact" flags: the demuxer selected the GOP
-- after the requested frame. Fixed delays and progressively better settle
-- detection could not correct that because they only measured the already
-- wrong landing. mpv's --hr-seek-demuxer-offset exists for exactly this
-- failure; the LEFT process now gets a one-second preroll so it seeks an
-- earlier GOP and decodes forward. Tests on both affected DVD MPGs reduced
-- the error to 0.001-0.008s. Keep this measured-landing chase as a fallback
-- for other containers/demuxers and for the remaining sub-frame discrepancy.
local pending_settle_cb  = nil
local pending_settle_gen = 0
local settle_generation  = 0

mp.register_event("playback-restart", function()
    if pending_settle_cb and pending_settle_gen == settle_generation then
        local cb = pending_settle_cb
        pending_settle_cb = nil
        cb()
    end
end)

local function wait_for_local_settle(cb)
    settle_generation  = settle_generation + 1
    local my_gen        = settle_generation
    pending_settle_gen  = my_gen
    pending_settle_cb   = cb
    -- Safety net: playback-restart should always fire for a real seek, but
    -- don't hang forever (e.g. if the seek is a no-op because the target
    -- equals the current position) -- fall back after 1.5s.
    mp.add_timeout(1.5, function()
        if pending_settle_gen == my_gen and pending_settle_cb then
            local cb2 = pending_settle_cb
            pending_settle_cb = nil
            cb2()
        end
    end)
    return my_gen
end

-- Shared chase helper: seek MPEG (left) toward `target`, measure where it
-- ACTUALLY landed, then seek the frame-accurate DV (right) to preserve the
-- trusted live offset. This is the same strategy used successfully by [/]
-- and {/}: MPEG cannot reliably land on an exact requested frame, whereas DV
-- can. Keeping DV fixed and accepting MPEG's residual seek error previously
-- left the pictures 0.1-0.5s apart after chapter marks even though the log
-- misleadingly reported the internal offset as "unchanged".
--
local function seek_mpeg_and_reconcile(target, r_hint, event_name, on_done)
    local desired_offset = offset_secs
    mp.commandv("seek", tostring(target), "absolute+exact")
    local my_gen
    my_gen = wait_for_local_settle(function()
        local l_real = mp.get_property_number("time-pos") or target
        local r_target = math.max(0, l_real - desired_offset)
        send_peer(string.format(
            '{"command":["seek",%.6f,"absolute+exact"]}', r_target))
        dlog(string.format(
            "%s MPEG settled at L=%.3f (requested %.3f) -> DV chasing to R=%.3f for offset=%.4f",
            event_name, l_real, target, r_target, desired_offset))
        local function finish_chase(r_real)
            local actual_offset = l_real - r_real
            local residual = actual_offset - desired_offset
            anchor_left       = l_real
            anchor_right      = r_real
            right_minus_left  = -desired_offset
            offset_secs       = desired_offset
            fine_disp_secs    = 0
            update_title()
            dlog(string.format(
                "%s settled: anchor_L=%.3f anchor_R=%.3f desired_offset=%.4f actual_L-R=%.4f residual=%+.2f_frames",
                event_name, l_real, r_real, desired_offset, actual_offset,
                residual / frame_period))
            dsync(event_name)
            if on_done then on_done(l_real, r_real) end
        end
        mp.add_timeout(0.2, function()
            if my_gen ~= settle_generation then return end
            local r_real = query_peer_number("time-pos") or r_target
            local residual = (l_real - r_real) - desired_offset
            if math.abs(residual) > frame_period / 2 then
                dlog(string.format(
                    "%s DV chase residual=%+.2f_frames; retrying R=%.3f",
                    event_name, residual / frame_period, r_target))
                send_peer(string.format(
                    '{"command":["seek",%.6f,"absolute+exact"]}', r_target))
                mp.add_timeout(0.2, function()
                    if my_gen ~= settle_generation then return end
                    finish_chase(query_peer_number("time-pos") or r_target)
                end)
            else
                finish_chase(r_real)
            end
        end)
    end)
end

-- Seek both windows to a position expressed in left-file time.
-- Left window seeks to secs directly.
-- Right window seeks to secs + right_minus_left (RIGHT_START - LEFT_START),
-- which is correct for either sign of the timeline difference.
-- Resets both accumulators so subsequent [/]{/} seeks stay drift-free from here.
local function seek_absolute_both(secs)
    if side == "left" then
        local resid = offset_secs - model_offset(anchor_left)
        mp.commandv("seek", tostring(secs), "absolute+exact")
        -- Chase, same as seek_fine()/seek_coarse_jump(): wait for MPEG to
        -- genuinely settle, measure where it REALLY landed, and only then
        -- compute and issue DV's target from that -- never from `secs`
        -- itself.  See the long comment on wait_for_local_settle() for why.
        local my_gen
        my_gen = wait_for_local_settle(function()
            local l_real = mp.get_property_number("time-pos") or secs
            local new_off      = model_offset(l_real) + resid
            local right_target = math.max(0, l_real - new_off)
            send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
            mp.add_timeout(0.2, function()
                if my_gen ~= settle_generation then return end  -- superseded
                local r_real = query_peer_number("time-pos") or right_target
                anchor_left       = l_real
                anchor_right      = r_real
                right_minus_left  = r_real - l_real
                offset_secs       = -right_minus_left
                fine_disp_secs    = 0
                update_title()
                dlog(string.format(
                    "seek_absolute settled: anchor_L=%.3f anchor_R=%.3f offset=%.4f (requested L=%.3f)",
                    l_real, r_real, offset_secs, secs))
                dsync("seek_absolute")
            end)
        end)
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
    if mpeg_inspect_pending then
        -- MPEG-only coarse seek while inspecting.  A normal seek (unlike
        -- frame-back-step) handles backward movement through GOP-encoded
        -- MPEG-2 just fine -- it's specifically frame-back-step's
        -- single-frame decode-from-keyframe algorithm that's unreliable
        -- on GOP content, not seeking in general.  This is the practical
        -- way to get past a GOP boundary </> can't reliably cross: jump
        -- back a few seconds here, then fine-tune with </> or by actually
        -- playing (Space).  The DV is never touched, and this doesn't
        -- affect mpeg_inspect_anchor -- 'r'/resume still restores to
        -- wherever inspection originally started.
        local target = math.max(0, (mp.get_property_number("time-pos") or anchor_left) + delta)
        mp.commandv("seek", tostring(target), "absolute+exact")
        update_title()
        return
    end
    pause_for_dual_seek()
    local current_left = mp.get_property_number("time-pos") or anchor_left
    local left_target  = math.max(0, current_left + fine_disp_secs + delta)
    -- Captured before any bookkeeping below overwrites anchor_left/
    -- offset_secs: how far the user's live (nudge-adjusted) offset
    -- currently differs from the calibrated model, carried forward onto
    -- wherever LEFT actually ends up.
    local resid = offset_secs - model_offset(current_left)
    fine_disp_secs = 0
    anchor_left = left_target  -- provisional; corrected once settled below
    dlog(string.format(
        "seek_fine(%+d) requested L=%.3f (chase: DV seeks to match wherever MPEG actually lands)",
        delta, left_target))
    mp.commandv("seek", tostring(left_target), "absolute+exact")

    -- Chase: wait for LEFT (MPEG) to genuinely settle, measure its REAL
    -- landing position, and only THEN compute and issue RIGHT's (DV's)
    -- target -- from that real position, never from left_target.  See the
    -- long comment on wait_for_local_settle() above for why: this file's
    -- MPEG side has a confirmed, persistent landing imprecision that no
    -- pre-seek prediction can account for, while DV reliably lands
    -- wherever it's told.  Generation-guarded at both stages (the initial
    -- wait and the nested DV-settle wait below) so a newer [/] press
    -- issued before this one finishes can't have a now-stale continuation
    -- overwrite fresher state.
    local my_gen
    my_gen = wait_for_local_settle(function()
        local l_real = mp.get_property_number("time-pos") or left_target
        local new_off      = model_offset(l_real) + resid
        local right_target = math.max(0, l_real - new_off)
        send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
        dlog(string.format(
            "seek_fine(%+d) MPEG settled at L=%.3f (requested %.3f) -> DV chasing to R=%.3f",
            delta, l_real, left_target, right_target))
        -- DV reliably lands within milliseconds of almost any target (see
        -- wait_for_local_settle()'s comment) -- a short fixed wait is safe
        -- here specifically because of that, unlike the fixed-delay
        -- approach that failed for MPEG earlier in this file's history.
        mp.add_timeout(0.2, function()
            if my_gen ~= settle_generation then return end  -- superseded
            local r_real = query_peer_number("time-pos") or right_target
            anchor_left       = l_real
            anchor_right      = r_real
            right_minus_left  = r_real - l_real
            offset_secs       = -right_minus_left
            update_title()
            dlog(string.format(
                "seek_fine(%+d) settled: anchor_L=%.3f anchor_R=%.3f offset=%.4f",
                delta, l_real, r_real, offset_secs))
            dsync("seek_fine")
            finish_dual_seek_pause()
        end)
    end)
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
    if mpeg_inspect_pending then
        local duration = mp.get_property_number("duration") or math.huge
        local target = math.max(0, math.min(
            (mp.get_property_number("time-pos") or anchor_left) + delta,
            duration - 1))
        mp.commandv("seek", tostring(target), "absolute+exact")
        update_title()
        return
    end
    pause_for_dual_seek()
    local duration     = mp.get_property_number("duration") or math.huge
    local current_left = mp.get_property_number("time-pos") or anchor_left
    local left_target  = math.max(0, math.min(current_left + fine_disp_secs + delta, duration - 1))
    local resid = offset_secs - model_offset(current_left)
    fine_disp_secs = 0
    anchor_left = left_target  -- provisional; corrected once settled below
    dlog(string.format(
        "seek_coarse(%+d) requested L=%.3f duration=%.3f (chase: DV seeks to match wherever MPEG actually lands)",
        delta, left_target, duration))
    mp.commandv("seek", tostring(left_target), "absolute+exact")
    -- Same chase discipline as seek_fine() -- see there and the long
    -- comment on wait_for_local_settle() for why: seek LEFT, measure where
    -- it REALLY landed, then compute and issue RIGHT's target from that,
    -- never from a pre-seek prediction.
    local my_gen
    my_gen = wait_for_local_settle(function()
        local l_real = mp.get_property_number("time-pos") or left_target
        local new_off      = model_offset(l_real) + resid
        local right_target = math.max(0, l_real - new_off)
        send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
        dlog(string.format(
            "seek_coarse(%+d) MPEG settled at L=%.3f (requested %.3f) -> DV chasing to R=%.3f",
            delta, l_real, left_target, right_target))
        mp.add_timeout(0.2, function()
            if my_gen ~= settle_generation then return end  -- superseded
            local r_real = query_peer_number("time-pos") or right_target
            anchor_left       = l_real
            anchor_right      = r_real
            right_minus_left  = r_real - l_real
            offset_secs       = -right_minus_left
            update_title()
            dlog(string.format(
                "seek_coarse(%+d) settled: anchor_L=%.3f anchor_R=%.3f offset=%.4f",
                delta, l_real, r_real, offset_secs))
            dsync("seek_coarse")
            finish_dual_seek_pause()
        end)
    end)
end

-- DV-only hunt (,/.): step the DV (right) alone; the MPEG (left) is left
-- completely frozen -- no frame-step is ever sent to it, so there is
-- nothing for a GOP-inaccurate MPEG frame-back-step to corrupt no matter
-- how many times you step back and forth.  offset_secs/anchors are NOT
-- touched here; reconcile_dv_hunt() (below) does one absolute MPEG seek
-- when playback actually resumes.  Owned by the left instance (same
-- convention as nudge_right()/coarse_right()), which forwards the physical
-- Executed on the right (DV) instance only: the actual frame-step.
-- Defined before step_dv_only() since the right-side branch there now
-- calls it directly.
local function do_dv_step(dir)
    if dir > 0 then
        mp.commandv("frame-step")
    else
        mp.commandv("frame-back-step")
    end
    -- Re-pause since frame-step unpauses momentarily (same as nudge_right()).
    mp.add_timeout(0.1, function()
        mp.set_property_bool("pause", true)
    end)
end

-- DV-only hunt (,/.): step the DV (right) alone; the MPEG (left) is left
-- completely frozen -- no frame-step is ever sent to it, so there is
-- nothing for a GOP-inaccurate MPEG frame-back-step to corrupt no matter
-- how many times you step back and forth.  offset_secs/anchors are NOT
-- touched here; reconcile_dv_hunt() (below) does one absolute MPEG seek
-- when playback actually resumes.
--
-- Unlike most dual-control functions in this file (nudge_right,
-- step_mpeg_only, etc.), the physical actor here (right/DV, which owns the
-- frame-step) and the state owner (left, which tracks dv_hunt_pending and
-- does the eventual reconcile on resume) are DIFFERENT instances.  So each
-- side acts locally for its own part and separately tells the other what
-- happened, rather than forwarding everything to one owner that relays a
-- single shared message back out -- a message name that one side's handler
-- guards by side would silently drop if the other side sent it instead.
local function step_dv_only(dir)
    if side == "right" then
        do_dv_step(dir)                                    -- physically step
        send_peer('{"command":["script-message","dv-hunt-mark",""]}')
        return
    end
    -- side == "left": forward the physical step to the DV instance (which
    -- owns it), and track locally that a hunt is in progress.
    if mpeg_inspect_pending then
        mp.osd_message("Finish MPEG inspect first (r or Space)", 2)
        return
    end
    mp.set_property_bool("pause", true)   -- hold the MPEG exactly here
    send_peer(string.format(
        '{"command":["script-message","dv-do-step","%d"]}', dir))
    dv_hunt_pending = true
    update_title()
end

-- Reconcile after a DV-only hunt: one absolute MPEG seek to the DV's
-- current position plus the LIVE offset.  Deliberately uses offset_secs,
-- not model_offset() -- the live offset already reflects any z/x/Z/X
-- nudging done this session; model_offset() would silently discard that
-- (see the saved_offset comment and the '=' confirmation guard above for
-- why the model can't be trusted to reflect recent work).
local function reconcile_dv_hunt()
    if reconcile_in_progress then return end
    local r_now = query_peer_number("time-pos") or anchor_right
    local l_target = math.max(0, r_now + offset_secs)
    reconcile_in_progress = true
    seek_mpeg_and_reconcile(l_target, r_now, "dv_hunt_reconcile",
        function()
            dv_hunt_pending = false
            reconcile_in_progress = false
            if resume_after_reconcile then
                resume_after_reconcile = false
                mp.set_property_bool("pause", false)
                send_peer('{"command":["set_property","pause",false]}')
                dlog("dv_hunt_reconcile: deferred resume completed")
            end
        end)
end

-- MPEG-only inspect (</>): step the MPEG (left) alone, to check whether a
-- DV-visible glitch is also present in the MPEG capture.  The DV (right) is
-- never touched.  The first press after a clean state snapshots the current
-- MPEG position; restore_mpeg_inspect() (below, via 'r' or automatically on
-- resume) snaps back to it.  The measured position while inspecting is
-- NEVER treated as new truth -- unlike the DV hunt, there is no
-- reconciliation step, only a restore, so GOP frame-back-step inaccuracy
-- here is harmless.
local function step_mpeg_only(dir)
    if side ~= "left" then
        send_peer(string.format(
            '{"command":["script-message","dv-mpeg-step","%d"]}', dir))
        return
    end
    if dv_hunt_pending then
        mp.osd_message("Finish DV hunt first (resume with Space)", 2)
        return
    end
    if not mpeg_inspect_pending then
        mpeg_inspect_anchor  = mp.get_property_number("time-pos") or anchor_left
        mpeg_inspect_pending = true
    end
    mp.set_property_bool("pause", true)
    if dir > 0 then
        mp.commandv("frame-step")
    else
        mp.commandv("frame-back-step")
    end
    mp.add_timeout(0.1, function()
        mp.set_property_bool("pause", true)
    end)
    update_title()
end

-- Snap the MPEG back to where inspection started.  Runs on the left
-- instance; callable directly ('r' key, from either window) or from
-- do_resume_both() as a safety net if the user forgets and hits Space.
local function restore_mpeg_inspect()
    if side ~= "left" then
        send_peer('{"command":["script-message","dv-mpeg-restore",""]}')
        return
    end
    if not mpeg_inspect_pending then return end
    local target = mpeg_inspect_anchor
    local r_now   = query_peer_number("time-pos") or anchor_right
    mpeg_inspect_pending = false
    mpeg_inspect_anchor  = nil
    mp.osd_message("MPEG restored to alignment position", 2)
    seek_mpeg_and_reconcile(target, r_now, "mpeg_inspect_restore")
end

-- Pause/resume both.
--
-- Reconciliation (reconcile_dv_hunt / restore_mpeg_inspect) must run on the
-- left instance, which owns the offset/anchor bookkeeping -- but Space can
-- be pressed in either window.  So the actual pause/resume mutation is
-- centralized in do_pause_both()/do_resume_both() (left only); a press in
-- the right window forwards to left, which re-reads its OWN current state
-- and decides what to do -- rather than the right window computing a
-- "resume"/"pause" hint from ITS OWN pause property and sending that:
-- during MPEG-inspect free-play (see below) the DV's pause state stops
-- reflecting what's actually being toggled (the MPEG's), so a hint based on
-- it would be wrong as soon as the MPEG's play state diverges from the DV's.
local function do_pause_both()
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
end

local function do_resume_both()
    if reconcile_in_progress then
        resume_after_reconcile = true
        mp.osd_message("Finishing alignment before resume...", 2)
        return
    end
    -- MPEG-inspect always restores first: whatever it was checking should
    -- never be left as the resume position.  DV-hunt reconciliation follows.
    if mpeg_inspect_pending then restore_mpeg_inspect() end
    if dv_hunt_pending then
        resume_after_reconcile = true
        reconcile_dv_hunt()
        mp.osd_message("Finishing alignment before resume...", 2)
        return
    end
    mp.set_property_bool("pause", false)
    send_peer('{"command":["set_property","pause",false]}')
end

-- Play/pause the MPEG alone; the DV is never touched.  Single-frame </>
-- stepping is impractical for scanning more than a handful of frames (and
-- backward stepping on GOP-encoded MPEG-2 is unreliable well before that;
-- that limitation is in mpv/ffmpeg's decoder, not fixable here) -- this is
-- for actually watching the MPEG play at speed to spot a glitch, then
-- pausing again.  Available whenever mpeg_inspect_pending is set (see
-- step_mpeg_only()); 'r' restores to the pre-inspect position and clears
-- mpeg_inspect_pending, after which Space reverts to the normal dual toggle.
local function toggle_mpeg_only_play()
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
    update_title()
end

-- The single decision point for every Space press, regardless of which
-- window it came from -- see pause_both() below.  Always runs on the left
-- instance, and always re-reads left's own current state rather than
-- trusting a hint forwarded from the right.
local function handle_pause_toggle()
    if mpeg_inspect_pending then
        toggle_mpeg_only_play()
        return
    end
    if mp.get_property_bool("pause") then do_resume_both() else do_pause_both() end
end

local function pause_both()
    if side == "left" then
        handle_pause_toggle()
    else
        send_peer('{"command":["script-message","dv-pause-toggle",""]}')
    end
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

local alignment_json = ""  -- not used: blink comparator offset is authoritative

-- Nudge right video only by one frame, adjusting the running offset.
-- Only the left instance drives this to avoid double-nudging.
-- Pauses both, steps the right video, resumes both.
-- Does NOT modify alignment.json — the blink comparator offset is authoritative.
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
        -- The right (DV) window just moved dir*frame_period; left is unchanged.
        -- offset_secs means "left = right + offset" (see startup, '=' resync,
        -- and mark-cue math), so stepping the right FORWARD makes the offset
        -- SMALLER: subtract.  (Adding here was a sign bug: every 'S' then
        -- saved an offset wrong by twice the nudge, and '='/next-session
        -- restored that wrong value.)
        offset_secs      = offset_secs      - (dir * frame_period)
        -- right_minus_left (= -offset_secs) must absorb the same shift, or
        -- the next [/]{/} seek recomputes anchor_right from the stale
        -- pre-nudge relationship and silently undoes this nudge.  Both are
        -- updated immediately (not in the timeout below) so a seek pressed
        -- within the settle window cannot race against stale bookkeeping.
        right_minus_left = right_minus_left + (dir * frame_period)
        anchor_right     = anchor_right     + (dir * frame_period)
        -- Re-calibrate from MEASURED positions once the frame-step settles.
        -- Deriving anchor_right as pos+right_minus_left assumes the right
        -- window is exactly where the bookkeeping says; in reality pause
        -- propagation latency and seek landing differences leave it a frame
        -- or three away, and the user's nudge corrects the REAL windows.
        -- Trusting the derivation here injected that residual back into the
        -- next [/]{/} seek.  Querying the peer's actual time-pos (reliable
        -- only while paused, which nudging guarantees) trues the bookkeeping
        -- to what the user just aligned by eye.
        mp.add_timeout(0.15, function()
            local l = mp.get_property_number("time-pos")
            local r = mp.get_property_bool("pause")
                      and query_peer_number("time-pos") or nil
            if l and r then
                right_minus_left = r - l
                offset_secs      = -right_minus_left
                anchor_left, anchor_right = l, r
            elseif l then
                -- Peer unreadable or playing: fall back to derivation.
                anchor_left  = l
                anchor_right = l + right_minus_left
            end
            fine_disp_secs = 0
            dlog(string.format(
                "nudge_right(%+d): new offset=%.4f anchor_L=%.3f anchor_R=%.3f",
                dir, offset_secs, anchor_left, anchor_right))
        end)
        update_title()
        mp.osd_message(string.format(
            "DVD nudge %s 1 frame (z/x=fine  Z/X=coarse 2s)",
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
        -- Re-calibrate from MEASURED positions once the seek settles —
        -- same rationale as nudge_right(): true the bookkeeping to the
        -- real window positions rather than trusting the derivation.
        mp.add_timeout(0.25, function()
            local l = mp.get_property_number("time-pos")
            local r = mp.get_property_bool("pause")
                      and query_peer_number("time-pos") or nil
            if l and r then
                right_minus_left = r - l
                offset_secs      = -right_minus_left
                anchor_left, anchor_right = l, r
            elseif l then
                anchor_left  = l
                anchor_right = l + right_minus_left
            end
            fine_disp_secs = 0
            dlog(string.format(
                "coarse_right(%+d): new offset=%.4f anchor_L=%.3f anchor_R=%.3f",
                dir * 2, offset_secs, anchor_left, anchor_right))
        end)
        update_title()
        mp.osd_message(string.format(
            "DVD coarse %s 2s (z/x=fine  Z/X=coarse 2s)",
            dir > 0 and "▶▶" or "◀◀"), 2)
    else
        send_peer(string.format(
            '{"command":["script-message","dual-coarse-right","%d"]}', dir))
    end
end

-- Dialog helpers (zenity), needed by do_resync_left()'s confirmation guard
-- just below and by the mark-note popup (do_mark) further down.  Placed here
-- -- ahead of both callers -- rather than nearer do_mark, since Lua locals
-- must be declared before any function that closes over them in the same
-- chunk.
local function trim(s)
    return (s:gsub("^%s*(.-)%s*$", "%1"))
end

-- Shell single-quote: wrap in '...' and escape embedded single quotes as '\''.
-- Used for every dynamic field passed to io.popen/os.execute (note text, paths,
-- timecodes) so arbitrary note content cannot break or inject into the command.
-- Single quotes disable ALL shell interpretation, unlike Lua's %q (which quotes
-- for Lua and leaves $, backticks, etc. live inside the resulting double quotes).
local function shq(s)
    return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
end

-- Pop up a single-line entry dialog; return the trimmed text ("" on cancel).
local function ask_text(title, prompt, initial)
    local initial_arg = ""
    if initial and initial ~= "" then
        initial_arg = " --entry-text=" .. shq(initial)
    end
    local cmd = string.format(
        "%s --entry --title=%s --text=%s%s 2>/dev/null",
        shq(dialog), shq(title), shq(prompt), initial_arg)
    local h = io.popen(cmd)
    if not h then return "" end
    local out = h:read("*a") or ""
    h:close()
    return trim(out)
end

-- Pop up a Yes/No confirmation dialog; return true only on Yes ("OK").
-- zenity --question prints nothing to stdout, so (unlike ask_text) this
-- cannot key on returned text -- the exit code is the only signal.  Rather
-- than trust io.popen/os.execute's version-specific exit-code reporting
-- (explicitly avoided elsewhere in this file, see ask_text above), the exit
-- code is captured explicitly with a trailing `echo $?` and parsed from the
-- command's own output.
local function ask_confirm(title, prompt)
    local cmd = string.format(
        "%s --question --no-wrap --title=%s --text=%s 2>/dev/null; echo $?",
        shq(dialog), shq(title), shq(prompt))
    local h = io.popen(cmd)
    if not h then return false end
    local out = h:read("*a") or ""
    h:close()
    return out:match("(%d+)%s*$") == "0"
end

-- Path to alignment.json, for reload_offset_nodes() below.  Exported to
-- both instances as DV_ANN_ALIGNMENT_JSON already (used by save_offset()'s
-- write_helper calls), so no new plumbing is needed.
local alignment_json_path = os.getenv("DV_ANN_ALIGNMENT_JSON") or ""

-- Re-read alignment.json and rebuild offset_nodes from what's on disk RIGHT
-- NOW, instead of the snapshot taken at script launch.  Runs the identical
-- JSON parse/dedup as the shell's OFFSET_POINTS_FLAT at Phase 3 startup
-- (kept in sync -- see there), through build_offset_nodes() (also shared
-- with startup), so an 'S' save made minutes or hours ago in this same
-- session is picked up without needing --resume.
--
-- Only called from '=' (infrequent, per the user), so a python3 spawn here
-- is cheap.  On any failure (no path, python3 error, file unreadable, or
-- fewer than 2 points on disk) offset_nodes is left untouched -- keeping a
-- known-good in-memory model beats replacing it with nothing.
local function reload_offset_nodes()
    if alignment_json_path == "" then return false end
    local cmd = string.format(
        "python3 -c \"" ..
        "import json\n" ..
        "try:\n" ..
        "    pts = json.load(open(%s)).get('offset_points') or []\n" ..
        "    corrected = [p for p in pts if p.get('extraction_revision') == 'fixed-target-preroll-v2' or str(p.get('saved_by', '')).endswith('resume-left-v4-fixed-target-preroll')]\n" ..
        "    pts = corrected or pts\n" ..
        "    m = sorted({round(float(p['secs']),6): round(float(p['offset']),6) for p in pts}.items())\n" ..
        "    print(';'.join('%%g:%%g' %% (s,o) for s,o in m) if len(m) >= 2 else '')\n" ..
        "except Exception:\n" ..
        "    print('')\n" ..
        "\" 2>/dev/null",
        shq(alignment_json_path))
    local h = io.popen(cmd)
    if not h then return false end
    local flat = trim(h:read("*a") or "")
    h:close()
    if flat == "" then return false end
    offset_nodes = build_offset_nodes(flat)
    return true
end

-- Re-sync to the saved offset ('=' key).
--
-- Drift accumulates because z/x/Z/X nudges change offset_secs but leave
-- right_minus_left (used by the seek/observer math) at its launch value, so
-- the two players can creep apart with no way back.  Re-sync HOLDS the DV
-- (right) exactly where it is -- it is the frame-exact reference you are looking
-- at -- and snaps the DVD (left) to DV_time + saved_offset, then resets all the
-- offset bookkeeping to the saved relationship so subsequent seeks stay correct.
-- Both end paused so you can confirm the match, then Space resumes.
--
-- The right instance owns the authoritative DV time, so '=' is performed there
-- (a left-window press forwards over the peer socket); the right then forwards
-- its time-pos to the left, which does the actual DVD seek and state reset.
local function do_resync_left(r_now)
    -- Pull in any calibration saved since launch before evaluating the
    -- model, so the confirmation guard below compares against current
    -- reality, not a stale snapshot.
    local reloaded = reload_offset_nodes()
    -- Snap to the drift model's offset at this position (falls back to the
    -- flat saved_offset with <2 calibration points).  Evaluating the model
    -- at DV time instead of DVD time errs by b*offset (~sub-millisecond).
    local off      = model_offset(r_now)
    -- Guard: model_offset() only reflects blink-comparator calibration known
    -- at script startup (see the saved_offset comment above) -- it knows
    -- nothing about z/x/Z/X nudges or frame-step corrections made since.
    -- Snapping to it silently throws those away.  Only bother the user when
    -- there's something real to lose -- residuals under half a frame are
    -- noise, not accumulated work.
    local residual = offset_secs - off
    if math.abs(residual) > frame_period / 2 then
        local ok = ask_confirm("dv_annotate — confirm re-sync", string.format(
            "Re-sync will replace the current offset (%.3fs) with the " ..
            "calibration model's offset (%.3fs) at this position -- a " ..
            "difference of %.1f frames.\n\n" ..
            "This discards any nudge/frame-step fine adjustments made " ..
            "since the drift model was last calibrated (an 'S' save this " ..
            "session does NOT update the model until you restart with " ..
            "--resume).\n\nContinue and discard the difference?",
            offset_secs, off, residual / frame_period))
        if not ok then
            mp.osd_message("Re-sync cancelled -- offset unchanged", 3)
            dlog(string.format(
                "resync: cancelled by user, residual=%.4f (%.1f frames)",
                residual, residual / frame_period))
            return
        end
    end
    local l_target = math.max(0, r_now + off)
    right_minus_left = -off
    offset_secs      = off           -- discard accumulated nudge drift
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
    -- A successful '=' already reconciles MPEG-to-DV; clear any pending
    -- DV-hunt so do_resume_both() doesn't redo it with a now-redundant seek.
    -- Also clear MPEG-inspect state: '=' is about to overwrite the MPEG
    -- position with its own absolute seek, so a stale inspect anchor would
    -- point 'r' (or the next < / >) at the wrong place afterward.
    dv_hunt_pending      = false
    mpeg_inspect_pending = false
    mpeg_inspect_anchor  = nil
    update_title()
    mp.osd_message(string.format(
        "Re-synced to %s offset %.3fs — paused (Space to resume)",
        reloaded and "reloaded model" or "saved", off), 3)
    dlog(string.format("resync: reloaded=%s r_now=%.3f model_offset=%.3f",
        tostring(reloaded), r_now, off))
    seek_mpeg_and_reconcile(l_target, r_now, "resync")
end

-- Read the DV time on the right and forward it to the left to apply the snap.
local function resync_from_right()
    mp.set_property_bool("pause", true)       -- hold the DV in place
    local r_now = mp.get_property_number("time-pos") or anchor_right
    mp.osd_message("Re-syncing DVD to DV...", 2)
    send_peer(string.format(
        '{"command":["script-message","dv-resync","%.6f"]}', r_now))
end

local function resync()
    if side == "right" then
        resync_from_right()
    else
        -- left window pressed: ask the right to drive the re-sync
        send_peer('{"command":["script-message","dv-resync-req"]}')
    end
end

-- Red on-screen marker overlay (ported from view_dropout.sh).
--
-- Draws a compact top-left readout (frame number / speed) that turns red
-- with a "MARK" tag whenever playback is within RED_WINDOW of a mark.
-- Time/duration are deliberately NOT duplicated here -- mpv's own native
-- OSD already shows those; see draw_overlay() below for why.
-- On the DV (right) the marks are exact; on the DVD (left) each mark T is
-- mapped to DVD time T + offset_secs using the LIVE offset, so the cue tracks
-- the current alignment (and stays honest after '=' re-sync).

-- Is the current position within RED_WINDOW of any mark?  On the left, compare
-- against the offset-mapped mark time; on the right, against the mark directly.
local function near_mark(t)
    if not t then return false end
    -- Left maps each DV mark through the drift model at the mark's own
    -- position (plus the user's current residual nudge), so cues land
    -- correctly across the whole tape instead of only near the position
    -- where the live offset was last calibrated.
    local resid = (side == "left") and (offset_secs - model_offset(t)) or 0
    for _, e in ipairs(marks) do
        local target = (side == "left") and (e + model_offset(e) + resid) or e
        if math.abs(t - target) <= RED_WINDOW then return true end
    end
    return false
end

local function draw_overlay()
    local t   = mp.get_property_number("time-pos")
    local fr  = mp.get_property_number("estimated-frame-number")
    local frs = fr and string.format("%d", fr) or "-"
    local sp  = mp.get_property_number("speed") or 1.0
    local red = near_mark(t)
    local col = red and "&H0000FF&" or "&HFFFFFF&"   -- ASS colour = BBGGRR
    local tag = red and "  ● MARK" or ""
    -- Time/duration are deliberately left OUT here -- mpv's own native OSD
    -- (level 1, on by default) already shows those, and custom OSD always
    -- renders on top of, not instead of, the builtin OSD (confirmed via
    -- mpv's input.rst and by direct screenshot showing both stacked/
    -- smeared together). Frame number, speed, and the mark-proximity
    -- highlight are NOT shown by mpv's native OSD, so those stay here.
    --
    -- Canvas size: use the actual video's display dimensions (dwidth/
    -- dheight) rather than a hardcoded guess (this project mixes 720x480
    -- DV/DVD captures with whatever other formats get compared against
    -- them). Falls back to 720x480 (this project's most common source
    -- resolution) if the properties aren't available yet (e.g. very first
    -- draw before the file has finished loading).
    local cw = mp.get_property_number("dwidth") or 720
    local ch = mp.get_property_number("dheight") or 480
    if help_visible then
        local help = [[Space pause | arrows seek | Shift+PgDn/PgUp 10min\N
,/. DV hunt | </> MPEG inspect | r restore\N
z/x fine align | Z/X coarse | c add | e edit | Del delete\N
PgUp/PgDn previous/next chapter | g glitch | s save offset\N
a mute view | m/M mute both | h hide help | q quit]]
        local ass = string.format(
            [[{\an1\pos(20,%d)\fs12\bord3\shad1\3c&H000000&\4c&H000000&\1c&HFFFFFF&}%s]],
            ch - 20, help)
        mp.set_osd_ass(cw, ch, ass)
        return
    end

    -- Refresh the small chapter list at most once per second. The overlay is
    -- redrawn for every time-pos update, so reading chapters_raw.tsv on every
    -- video frame would be needless I/O. Editing operations invalidate this
    -- cache immediately (see reload_marks()).
    local now = mp.get_time()
    if load_chapters and now - chapter_cache_at >= 1 then
        chapter_cache = load_chapters()
        chapter_cache_at = now
    end
    local dv_t = t
    if dv_t and side == "left" then
        local resid = offset_secs - model_offset(anchor_left)
        dv_t = dv_t - model_offset(dv_t) - resid
    end
    local chapter_idx = nil
    if dv_t then
        for i, chapter in ipairs(chapter_cache) do
            if chapter.secs <= dv_t + 0.0005 then chapter_idx = i else break end
        end
    end
    local chapter_text = ""
    if chapter_idx then
        local title = chapter_cache[chapter_idx].title
        title = title:gsub("\\", "/"):gsub("{", "("):gsub("}", ")")
        chapter_text = string.format("  chapter %d/%d  %s",
            chapter_idx, #chapter_cache, title)
    elseif #chapter_cache > 0 then
        chapter_text = string.format("  before chapter 1/%d", #chapter_cache)
    end
    local text = string.format("frame %s  %.2fx%s%s", frs, sp, tag, chapter_text)
    -- Bottom-left, clear of mpv's own native top-left time/duration OSD.
    -- The normal view stays compact; h temporarily replaces this same
    -- overlay with help and a second h restores the status immediately.
    -- Heavy outline (\bord) + drop shadow (\shad), both in solid black, so
    -- this small readout stays legible against the picture itself, since
    -- bottom-left still sits over picture content on edge-to-edge sources.
    local ass = string.format(
        [[{\an1\pos(20,%d)\fs14\bord3\shad1\3c&H000000&\4c&H000000&\b%d\1c%s}%s]],
        ch - 20, red and 1 or 0, col, text)
    mp.set_osd_ass(cw, ch, ass)
end

-- Half-speed toggle ('s'), applied to both players so they stay in step.
-- Mirrors view_dropout.sh's slow-motion review; forced equal on every press.
local function cycle_speed()
    local cur = mp.get_property_number("speed") or 1.0
    local ns  = (cur > 0.75) and 0.5 or 1.0
    mp.set_property("speed", ns)
    send_peer(string.format('{"command":["set_property","speed",%.3f]}', ns))
    mp.osd_message(string.format("Speed %.2fx", ns), 1)
end

-- Annotation marks (dv_annotate.sh).
--
-- All marks are recorded on the DV timeline, and the DV is always the RIGHT
-- instance, so the right instance owns glitch/chapter marking; save-offset is
-- owned by the left instance (it holds the live offset).  A key pressed in the
-- "wrong" window is forwarded via script-message, mirroring the nudge/seek
-- forwarding already used here.
--
-- trim(), shq(), ask_text(), and ask_confirm() (used by the note popup
-- below, and by do_resync_left()'s confirmation guard further up) are
-- defined earlier in the file, just before do_resync_left, since Lua
-- locals must be declared before any function that closes over them.
--
-- The note is taken with a zenity entry popup (no terminal needed, so the
-- playback windows can be as large as you like).  Both players are paused
-- first so they stay frame-aligned while you type,
-- and resumed afterwards.  Discard rule: zenity prints the text on OK and
-- nothing on Cancel/Escape, so we key purely on the returned text -- empty
-- after trimming means discard (covers Cancel, Escape, and a blank entry),
-- which avoids depending on io.popen's version-specific exit-code reporting.

local function pause_both_for_mark()
    mp.set_property_bool("pause", true)
    send_peer('{"command":["set_property","pause",true]}')
end

-- Reconcile any pending DV-hunt/MPEG-inspect state WITHOUT resuming
-- playback.  Left instance only -- see reconcile_after_mark() below.
local function reconcile_pending()
    if mpeg_inspect_pending then restore_mpeg_inspect() end
    if dv_hunt_pending then reconcile_dv_hunt() end
    update_title()
end

-- Runs after a mark-note popup closes.  Deliberately does NOT resume
-- playback -- marking a series of glitches back-to-back is much harder if
-- playback resumes on its own between each one, drifting the position
-- before the next mark can be taken; a manual Space is required.  It DOES
-- still reconcile any pending DV-hunt/MPEG-inspect state (via
-- reconcile_pending(), left instance only, so this forwards there), since
-- the MPEG may otherwise be left exactly where a DV-hunt froze it while the
-- DV has since moved on to the just-recorded mark's position -- leaving
-- both frozen but visibly misaligned would be worse than resolving it
-- immediately and staying paused.
local function reconcile_after_mark()
    send_peer('{"command":["script-message","dv-reconcile-only",""]}')
end

-- Run the write helper: helper <kind> <arg2> <arg3>. Returns true, or false
-- and what the helper printed on stderr.
local function run_helper(kind, a2, a3)
    if write_helper == "" then return false, "no write helper" end
    local h = io.popen(string.format("%s %s %s %s 2>&1 >/dev/null; echo \"status:$?\"",
        shq(write_helper), shq(kind), shq(tostring(a2)), shq(tostring(a3 or ""))))
    if not h then return false, "could not run the write helper" end
    local out = h:read("*a") or ""
    h:close()
    if out:match("status:(%d+)%s*$") == "0" then return true end
    local why = trim((out:gsub("status:%d+%s*$", "")))
    return false, (why ~= "" and why or "the write helper failed")
end

-- kind: "glitch" or "chapter".  Runs on the right (DV) instance.
local function do_mark(kind)
    if side ~= "right" then
        send_peer(string.format(
            '{"command":["script-message","dv-mark","%s"]}', kind))
        return
    end
    pause_both_for_mark()
    local pos = mp.get_property_number("time-pos")
    -- Chapters must land on the DV timeline (DV 0 = first DV frame).  Before
    -- the DV has started (pos nil) or at negative DV time, a chapter cannot map
    -- onto the enhanced MKV, so it is refused before the popup opens.  Glitches
    -- are still allowed there (a DVD-only head-region defect is worth noting).
    if kind == "chapter" and (pos == nil or pos < 0) then
        mp.osd_message("Chapter before DV start — not recorded", 3)
        reconcile_after_mark()
        return
    end
    if pos == nil then pos = 0 end
    local label  = (kind == "chapter") and "Chapter title" or "Glitch note"
    local tcosd  = mp.get_property_osd("time-pos") or ""
    local text = ask_text("dv_annotate — " .. kind,
        string.format("%s @ %s (DV):", label, tcosd))
    if text == "" then
        mp.osd_message(kind:upper() .. " mark discarded", 2)
        reconcile_after_mark()
        return
    end
    local ok, why = run_helper(kind, string.format("%.6f", pos), text)
    if not ok then
        local file = (kind == "chapter") and chapters_raw or glitches_tsv
        mp.osd_message(string.format("%s NOT recorded — could not write %s", kind:upper(), file), 6)
        elog(string.format("%s @ DV %.3f not recorded in %s: %s (note: %s)", kind, pos, file, why, text))
        reconcile_after_mark()
        return
    end
    marks[#marks + 1] = pos   -- show the new mark in the overlay immediately
    send_peer(string.format(
        '{"command":["script-message","dv-add-mark","%.6f"]}', pos))
    dlog(string.format("mark %s @ DV %.3f: %s", kind, pos, text))
    mp.osd_message(string.format("%s recorded @ %s", kind:upper(), tcosd), 2)
    reconcile_after_mark()
end

-- Read the canonical chapter list on every operation. This deliberately does
-- not cache the file: chapters added, edited, or deleted during this session
-- must immediately affect navigation in both windows.
load_chapters = function()
    local chapters = {}
    if chapters_raw == "" then return chapters end
    local f = io.open(chapters_raw, "r")
    if not f then return chapters end
    f:read("*l") -- header
    for line in f:lines() do
        local secs, tc, title = line:match("^([^\t]+)\t([^\t]*)\t(.*)$")
        secs = tonumber(secs)
        if secs then
            chapters[#chapters + 1] = {secs=secs, tc=tc or "", title=title or ""}
        end
    end
    f:close()
    table.sort(chapters, function(a, b) return a.secs < b.secs end)
    return chapters
end

local function current_chapter(chapters, pos)
    local idx = nil
    for i, chapter in ipairs(chapters) do
        if chapter.secs <= pos + 0.0005 then idx = i else break end
    end
    return idx
end

local function reload_marks()
    local refreshed = {}
    local f = io.open(glitches_tsv, "r")
    if f then
        local header = f:read("*l") or ""
        local position_col = nil
        local n = 0
        for name in (header .. "\t"):gmatch("([^\t]*)\t") do
            n = n + 1
            if name == "position_seconds" then position_col = n end
        end
        if position_col then
            for line in f:lines() do
                local col = 0
                for value in (line .. "\t"):gmatch("([^\t]*)\t") do
                    col = col + 1
                    if col == position_col then
                        local secs = tonumber(value)
                        if secs then refreshed[#refreshed + 1] = secs end
                        break
                    end
                end
            end
        end
        f:close()
    end
    for _, chapter in ipairs(load_chapters()) do
        refreshed[#refreshed + 1] = chapter.secs
    end
    marks = refreshed
    chapter_cache = load_chapters()
    chapter_cache_at = mp.get_time()
end

-- Chapter navigation is owned by the left instance because it owns the live
-- alignment model. The requested target is expressed on the DV timeline;
-- seek_absolute_both then places both views at the aligned event.
local function navigate_chapter(direction)
    if side ~= "left" then
        send_peer(string.format(
            '{"command":["script-message","dv-chapter-nav","%d"]}', direction))
        return
    end
    local chapters = load_chapters()
    if #chapters == 0 then
        mp.osd_message("No chapters recorded", 2)
        send_peer('{"command":["show-text","No chapters recorded",2000]}')
        return
    end
    local pos = query_peer_number("time-pos") or anchor_right
    local current = current_chapter(chapters, pos)
    local target
    if direction > 0 then
        target = current and (current + 1) or 1
        if target > #chapters then target = nil end
    else
        target = current and (current - 1) or nil
    end
    if not target or target < 1 then
        local message = direction > 0 and "No next chapter" or "No previous chapter"
        mp.osd_message(message, 2)
        send_peer(string.format('{"command":["show-text",%q,2000]}', message))
        return
    end
    local chapter = chapters[target]
    pause_both_for_mark()
    mpeg_inspect_pending = false
    mpeg_inspect_anchor = nil
    dv_hunt_pending = false
    -- Solve left_time - live_offset(left_time) = requested_DV_time. The
    -- offset model is expressed on the left timeline and may drift, so simply
    -- adding the offset at the old playback position would miss the requested
    -- chapter after a long jump. A few fixed-point iterations converge well
    -- within a frame for the gradual drift measured by this workflow.
    local resid = offset_secs - model_offset(anchor_left)
    local left_target = chapter.secs + offset_secs
    for _ = 1, 4 do
        left_target = chapter.secs + model_offset(left_target) + resid
    end
    seek_absolute_both(math.max(0, left_target))
    local message = string.format("Chapter %d/%d — %s", target, #chapters, chapter.title)
    mp.osd_message(message, 3)
    -- Keep user-entered titles out of send_peer(): its IPC command is passed
    -- through a shell single-quoted string, so an apostrophe in a title would
    -- otherwise break the command. The controlling view shows the full title;
    -- the peer still shows the unambiguous chapter number.
    send_peer(string.format(
        '{"command":["show-text","Chapter %d/%d",3000]}', target, #chapters))
    dlog(string.format("chapter-nav: %d/%d DV=%.6f title=%s",
        target, #chapters, chapter.secs, chapter.title))
end

local function edit_current_chapter()
    if side ~= "right" then
        send_peer('{"command":["script-message","dv-chapter-edit",""]}')
        return
    end
    pause_both_for_mark()
    local chapters = load_chapters()
    local pos = mp.get_property_number("time-pos") or 0
    local idx = current_chapter(chapters, pos)
    if not idx then
        mp.osd_message("No current chapter", 2)
        reconcile_after_mark()
        return
    end
    local chapter = chapters[idx]
    local title = ask_text("dv_annotate — edit chapter",
        string.format("Chapter %d @ %s:", idx, chapter.tc), chapter.title)
    if title == "" then
        mp.osd_message("Chapter edit discarded", 2)
        reconcile_after_mark()
        return
    end
    local ok, why = run_helper("edit", string.format("%.6f", chapter.secs), title)
    if not ok then
        mp.osd_message("Chapter NOT renamed — could not write " .. chapters_raw, 6)
        elog(string.format("chapter %d not renamed in %s: %s (title: %s)", idx, chapters_raw, why, title))
        reconcile_after_mark()
        return
    end
    reload_marks()
    send_peer('{"command":["script-message","dv-reload-marks",""]}')
    mp.osd_message(string.format("Chapter %d renamed", idx), 2)
    dlog(string.format("chapter-edit: %d DV=%.6f title=%s", idx, chapter.secs, title))
    reconcile_after_mark()
end

local function delete_current_chapter()
    if side ~= "right" then
        send_peer('{"command":["script-message","dv-chapter-delete",""]}')
        return
    end
    pause_both_for_mark()
    local chapters = load_chapters()
    local pos = mp.get_property_number("time-pos") or 0
    local idx = current_chapter(chapters, pos)
    if not idx then
        mp.osd_message("No current chapter", 2)
        reconcile_after_mark()
        return
    end
    local chapter = chapters[idx]
    if not ask_confirm("dv_annotate — delete chapter", string.format(
            "Delete chapter %d @ %s?\n\n%s", idx, chapter.tc, chapter.title)) then
        mp.osd_message("Chapter deletion cancelled", 2)
        reconcile_after_mark()
        return
    end
    local ok, why = run_helper("delete", string.format("%.6f", chapter.secs), "")
    if not ok then
        mp.osd_message("Chapter NOT deleted — could not write " .. chapters_raw, 6)
        elog(string.format("chapter %d not deleted from %s: %s", idx, chapters_raw, why))
        reconcile_after_mark()
        return
    end
    reload_marks()
    send_peer('{"command":["script-message","dv-reload-marks",""]}')
    mp.osd_message(string.format("Chapter %d deleted", idx), 2)
    dlog(string.format("chapter-delete: %d DV=%.6f title=%s",
        idx, chapter.secs, chapter.title))
    reconcile_after_mark()
end

-- Persist the current live offset into alignment.json. Owned by the left
-- instance; a right-window press forwards here. Read time-pos at the moment
-- of the save: anchor_left records the last synchronized seek and is not
-- advanced continuously during ordinary playback, so using it here can save
-- an otherwise-correct offset against a stale position near session startup.
-- No text needed, so no popup -- the keypress is the confirmation.
local function save_offset()
    if side ~= "left" then
        send_peer('{"command":["script-message","dv-save-offset"]}')
        return
    end
    if not mp.get_property_bool("pause") then
        mp.osd_message("Pause first -- offset not saved while playing", 2)
        dlog("save-offset: refused, not paused")
        return
    end
    local current_left = mp.get_property_number("time-pos")
    if not current_left then
        mp.osd_message("Current position unavailable -- offset not saved", 2)
        dlog("save-offset: refused, current left time-pos unavailable")
        return
    end
    local ok, why = run_helper("offset", string.format("%.6f", current_left),
        string.format("%.6f", offset_secs))
    if not ok then
        mp.osd_message("Offset NOT saved -- alignment.json unwritable? (see mpv_dual.log)", 4)
        elog(string.format("offset not saved to %s: left=%.3f offset=%.4f: %s",
            alignment_json_path, current_left, offset_secs, why))
        return
    end
    saved_offset = offset_secs   -- '=' now snaps back to this newly saved offset
    dlog(string.format("save-offset: left=%.3f offset=%.4f",
        current_left, offset_secs))
    mp.osd_message(string.format(
        "Offset %.4fs saved to alignment.json", offset_secs), 3)
end

-- Key bindings.
-- All dual-control keys use add_forced_key_binding to fully override mpv's
-- built-in bindings.  Without "force", mpv's default handler fires alongside
-- the Lua handler, causing the focused window to seek/step independently and
-- drift out of sync with its peer.  ([ and ] are the most damaging case:
-- mpv's built-in fires an independent relative seek on the focused window
-- only, immediately undoing the offset-aware absolute seek we sent to both.)
--
-- With --debug, every keypress is logged via dlog so there is a complete audit trail.
-- The log line is written before the action so the key is always recorded
-- even if the handler errors.
local function key(k, name, fn)
    mp.add_forced_key_binding(k, name, function()
        dlog("key: " .. k)
        fn()
    end)
end

local function toggle_help()
    help_visible = not help_visible
    draw_overlay()
end

key("space", "dual-pause",      pause_both)
key("LEFT",  "dual-seek-back5s",  function() seek_fine(-5)          end)
key("RIGHT", "dual-seek-fwd5s",   function() seek_fine(5)           end)
key("DOWN",  "dual-seek-back1m",  function() seek_coarse_jump(-60)  end)
key("UP",    "dual-seek-fwd1m",   function() seek_coarse_jump(60)   end)
key("Shift+PGDWN", "dual-seek-back10m", function() seek_coarse_jump(-600) end)
key("Shift+PGUP",  "dual-seek-fwd10m",  function() seek_coarse_jump(600)  end)
key("PGUP",  "dv-chapter-prev", function() navigate_chapter(-1) end)
key("PGDWN", "dv-chapter-next", function() navigate_chapter(1) end)
key(",",     "dv-hunt-back",    function() step_dv_only(-1)       end)
key(".",     "dv-hunt-fwd",     function() step_dv_only(1)        end)
key("h",     "dual-help",       toggle_help)
key("<",     "dv-mpeg-back",    function() step_mpeg_only(-1)     end)
key(">",     "dv-mpeg-fwd",     function() step_mpeg_only(1)      end)
key("r",     "dv-mpeg-restore",restore_mpeg_inspect)
key("q",     "dual-quit",       quit_both)
key("a",     "dual-mute-this",  toggle_my_mute)
key("m",     "dual-mute-both",  mute_both)
key("M",     "dual-unmute-both",unmute_both)
key("z",     "dual-nudge-back", function() nudge_right(-1)  end)
key("x",     "dual-nudge-fwd",  function() nudge_right(1)   end)
key("Z",     "dual-coarse-back",function() coarse_right(-1) end)
key("X",     "dual-coarse-fwd", function() coarse_right(1)  end)
key("g",     "dv-mark-glitch",  function() do_mark("glitch")  end)
key("c",     "dv-mark-chapter", function() do_mark("chapter") end)
key("e",     "dv-edit-chapter", edit_current_chapter)
key("DEL",   "dv-delete-chapter", delete_current_chapter)
key("S",     "dv-save-offset",  save_offset)
key("=",     "dv-resync",       resync)
key("t",     "dv-speed-toggle", cycle_speed)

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

-- DV-hunt step: left instance forwards the physical step to the right
-- (DV-owning) instance -- see step_dv_only().
mp.register_script_message("dv-do-step", function(dir)
    if side == "right" then do_dv_step(tonumber(dir)) end
end)

-- DV-hunt mark: right instance steps itself directly (see step_dv_only())
-- and uses this to tell left to freeze the MPEG and track dv_hunt_pending,
-- since left owns that state and the eventual reconcile on resume.
mp.register_script_message("dv-hunt-mark", function()
    if side ~= "left" then return end
    mp.set_property_bool("pause", true)
    dv_hunt_pending = true
    update_title()
end)

-- MPEG-inspect step/restore forwarding: right instance forwards to left,
-- which owns the MPEG (left) window -- see step_mpeg_only()/
-- restore_mpeg_inspect().
mp.register_script_message("dv-mpeg-step", function(dir)
    if side == "left" then step_mpeg_only(tonumber(dir)) end
end)
mp.register_script_message("dv-mpeg-restore", function()
    if side == "left" then restore_mpeg_inspect() end
end)

-- Pause/resume forwarding: right instance forwards the request (not a
-- hint) so the left instance -- which owns dv_hunt_pending/
-- mpeg_inspect_pending and its own authoritative pause state -- decides
-- what to do.  See pause_both()/handle_pause_toggle() above.
mp.register_script_message("dv-pause-toggle", function()
    if side == "left" then handle_pause_toggle() end
end)

-- Reconcile-without-resuming forwarding: right instance forwards here
-- after a mark-note popup closes -- see reconcile_after_mark()/
-- reconcile_pending() above.
mp.register_script_message("dv-reconcile-only", function()
    if side == "left" then reconcile_pending() end
end)

-- Nudge forwarding: right instance forwards to left instance
mp.register_script_message("dual-nudge-right", function(dir)
    if side == "left" then nudge_right(tonumber(dir)) end
end)

mp.register_script_message("dual-coarse-right", function(dir)
    if side == "left" then coarse_right(tonumber(dir)) end
end)

-- Annotation forwarding: a mark pressed in the left (DVD) window forwards to
-- the right (DV) instance which owns the DV timeline; save-offset forwards to
-- the left instance which owns the live offset.
mp.register_script_message("dv-mark", function(kind)
    if side == "right" then do_mark(kind) end
end)
mp.register_script_message("dv-chapter-nav", function(direction)
    if side == "left" then navigate_chapter(tonumber(direction) or 0) end
end)
mp.register_script_message("dv-chapter-edit", function()
    if side == "right" then edit_current_chapter() end
end)
mp.register_script_message("dv-chapter-delete", function()
    if side == "right" then delete_current_chapter() end
end)
mp.register_script_message("dv-reload-marks", reload_marks)
mp.register_script_message("dv-save-offset", function()
    if side == "left" then save_offset() end
end)

-- Re-sync forwarding.  '=' in the left window asks the right to drive it;
-- the right forwards its held DV time here for the left to apply.
mp.register_script_message("dv-resync-req", function()
    if side == "right" then resync_from_right() end
end)
mp.register_script_message("dv-resync", function(r)
    if side == "left" then do_resync_left(tonumber(r)) end
end)

-- Overlay sync: when the DV records a mark, the DVD side adds it to its overlay
-- list (it maps through the offset at draw time).
mp.register_script_message("dv-add-mark", function(t)
    local v = tonumber(t)
    if v then marks[#marks + 1] = v end
end)

-- Startup log line: deliberately a plain top-level statement, NOT inside
-- the file-loaded event handler below.  This session's own log proves the
-- old placement was unreliable: an old function name (frame_step_both,
-- pre-DV-hunt) and a new one (resync: reloaded=, from the alignment.json
-- live-reload work) appear only a few hundred lines apart, meaning a real
-- restart happened between them -- yet no startup line was logged for it.
-- The likely cause: file-loaded fired, but something earlier in that async
-- handler (title/OSD, most likely) threw, silently aborting the rest of
-- the callback before it reached the dlog call.  A plain top-level
-- statement has no such dependency -- Lua runs it exactly once,
-- synchronously, as the script loads, before any event can even fire.
dlog(string.format("startup v%s: side=%s offset=%.3f right_minus_left=%.3f anchor_L=%.3f anchor_R=%.3f",
    script_ver, side, offset_secs, right_minus_left, anchor_left, anchor_right))

-- Runs fn(); on error, logs it instead of letting mpv swallow it silently.
-- See the file-loaded handler below: each section is wrapped separately so
-- a failure in one (e.g. title/OSD) can't cascade into skipping another
-- (e.g. the resume.json writer) the way a single unguarded block would.
local function safe_call(label, fn)
    local ok, err = pcall(fn)
    if not ok then
        dlog("file-loaded: " .. label .. " ERROR: " .. tostring(err))
    end
end

-- Init
mp.register_event("file-loaded", function()
    safe_call("title/osd", function()
        update_title()
        mp.osd_message(my_label() .. " — paired with " .. peer_label(), 3)
    end)

    safe_call("overlay", function()
        -- Red marker overlay: redraw on position/speed change (and once now).
        mp.observe_property("time-pos", "number", draw_overlay)
        mp.observe_property("speed", "number", draw_overlay)
        draw_overlay()
    end)

    safe_call("anchor-tracking", function()
        -- Anchor tracking: keep anchor_left/right current during free
        -- playback.  Only the left instance owns the anchor; right
        -- forwards seeks to left.
        if side == "left" then
            mp.observe_property("time-pos", "number", function(_, pos)
                if pos and pos >= 0 then
                    anchor_left  = pos
                    anchor_right = pos + right_minus_left
                end
            end)
        end
    end)

    safe_call("startup-reconcile", function()
        -- The initial --start= CLI seek this instance was launched with goes
        -- through mpv's own seek machinery just like every other left-side
        -- seek in this file -- so it is subject to the same GOP-boundary
        -- landing imprecision documented on wait_for_local_settle() above.
        -- It is NOT exempt just because it happens before any runtime Lua
        -- seek call exists. Reconcile once here, the same "wait for genuine
        -- settle, measure where LEFT really landed, chase RIGHT to match"
        -- discipline seek_fine() uses, instead of trusting DUAL_LEFT_START/
        -- DUAL_RIGHT_START (and the startup dlog line above, which only
        -- ever reflects the REQUESTED targets) as if they were where
        -- playback actually landed.
        if side == "left" then
            wait_for_local_settle(function()
                local l_real = mp.get_property_number("time-pos") or anchor_left
                local right_target = math.max(0, l_real - model_offset(l_real))
                -- RIGHT is spawned ~1s after LEFT (see the shell's `sleep 1`
                -- between the two mpv launches), but LEFT's own settle can
                -- easily finish inside that gap -- confirmed live: both the
                -- "startup" and "startup-reconcile settled" dlog lines below
                -- landed in the SAME second LEFT's script loaded, a full
                -- second before RIGHT even logged its own startup line.
                -- send_peer() fails completely silently on a socket that
                -- doesn't exist yet (see its definition above), so firing
                -- it immediately here would lose the correction with no
                -- symptom at all. Poll with query_peer_number (also safe on
                -- a missing socket) until the peer actually answers before
                -- sending anything, then verify the seek landed instead of
                -- trusting a fixed wait.
                local attempts_left = 25  -- ~5s at 0.2s/attempt; RIGHT's own
                                           -- mpv+codec startup, not just the
                                           -- 1s spawn stagger, has to finish
                local function try_send()
                    if query_peer_number("time-pos") == nil then
                        attempts_left = attempts_left - 1
                        if attempts_left <= 0 then
                            dlog("startup-reconcile: peer never became reachable, giving up")
                            return
                        end
                        mp.add_timeout(0.2, try_send)
                        return
                    end
                    if hold_right_at_start then
                        -- Let MPEG settle wherever its GOP seek can actually
                        -- land, then put DV on the exact visually matching
                        -- frame selected in blink. Do not translate MPEG's
                        -- timestamp landing error into an equal DV movement:
                        -- that is precisely what broke alignment at this edit.
                        local dv_match = tonumber(os.getenv("DUAL_RIGHT_START") or "0")
                        send_peer(string.format(
                            '{"command":["seek",%.6f,"absolute+exact"]}', dv_match))
                        mp.add_timeout(0.2, function()
                            local r_real = query_peer_number("time-pos") or dv_match
                            anchor_left       = l_real
                            anchor_right      = r_real
                            right_minus_left  = r_real - l_real
                            offset_secs       = -right_minus_left
                            update_title()
                            dlog(string.format(
                                "startup positioned DV for actual MPEG landing: MPEG L=%.3f DV R=%.3f live_offset=%.4f",
                                l_real, r_real, offset_secs))
                            dsync("startup-position-dv-to-blink-match")
                        end)
                        return
                    end
                    send_peer(string.format('{"command":["seek",%.6f,"absolute+exact"]}', right_target))
                    -- DV reliably lands within milliseconds of almost any
                    -- target once it's actually up (see
                    -- wait_for_local_settle()'s comment) -- a short fixed
                    -- wait is safe here for the same reason it is in
                    -- seek_fine(), now that we know the peer is listening.
                    mp.add_timeout(0.2, function()
                        local r_real = query_peer_number("time-pos") or right_target
                        anchor_left       = l_real
                        anchor_right      = r_real
                        right_minus_left  = r_real - l_real
                        offset_secs       = -right_minus_left
                        update_title()
                        dlog(string.format(
                            "startup-reconcile settled: anchor_L=%.3f anchor_R=%.3f offset=%.4f (target R=%.3f)",
                            l_real, r_real, offset_secs, right_target))
                        dsync("startup-reconcile")
                    end)
                end
                try_send()
            end)
        end
    end)

    safe_call("debug-startup-dump", function()
        -- One-shot startup state dump when --debug active
        if debug_sync then
            local startup_done = false
            mp.observe_property("time-pos", "number", function(_, pos)
                if pos and not startup_done then
                    startup_done = true
                    dsync("STARTUP")
                end
            end)
        end
    end)

    safe_call("resume-tracking", function()
        -- Position tracking: left instance writes resume.json every 60
        -- seconds and again on quit, so short sessions are never lost.
        -- The left instance writes the resume position using the same
        -- timeline basis accepted by --start: RIGHT time for a non-negative
        -- offset, otherwise LEFT time.
        if side == "left" then
            local resume_file = os.getenv("DUAL_RESUME_FILE") or ""
            if resume_file ~= "" then
                -- last_pos_secs: continuously updated from the time-pos
                -- observer so it is available even after mpv has unloaded
                -- the file (at which point mp.get_property_number
                -- ("time-pos") returns nil).
                local last_pos_secs = nil

                mp.observe_property("time-pos", "number", function(_, pos)
                    if pos and pos > 0 then last_pos_secs = pos end
                end)

                -- write_resume: write resume.json from last_pos_secs.
                -- rollback_secs: subtract this many seconds so the next
                -- session gets a run-up to re-establish alignment (0 =
                -- save exact position).
                local function write_resume(rollback_secs)
                    local pos = last_pos_secs
                    if pos and pos > 0 then
                        -- Convert left-file position to the --start timeline.
                        local resume_pos
                        if offset_secs >= 0 then
                            resume_pos = math.max(0, pos - offset_secs)
                        else
                            resume_pos = pos
                        end
                        resume_pos = math.max(0, resume_pos - (rollback_secs or 0))
                        local h = math.floor(resume_pos / 3600)
                        local m = math.floor((resume_pos % 3600) / 60)
                        local s = resume_pos % 60
                        local tc = string.format("%02d:%02d:%09.6f", h, m, s)
                        local f = io.open(resume_file, "w")
                        if f then
                            f:write(string.format(
                                '{"position_secs":%.6f,"position_tc":"%s"}\n',
                                resume_pos, tc))
                            f:close()
                        end
                    end
                end
                -- Periodic save: 60s rollback gives a run-up on next resume.
                mp.add_periodic_timer(60, function() write_resume(60) end)
                -- On quit: save exact position — no rollback needed since
                -- we know precisely where playback stopped.  Uses
                -- last_pos_secs rather than querying time-pos, which is
                -- nil once mpv has unloaded the file.
                mp.register_event("shutdown", function() write_resume(0) end)
            end
        end
    end)
end)

LUAEOF

# Clean up temp files on exit
LEFT_PID=""
RIGHT_PID=""

echo "  Launching synchronized players..."
echo ""

MARKS_DATA=$(load_mark_times)
[[ -n "$MARKS_DATA" ]] && echo "  Loaded $(printf '%s' "$MARKS_DATA" | tr ';' '\n' | grep -c .) existing mark(s) for overlay."

# Launch left mpv — pan audio to left channel only
# mpv 0.34.1 requires lavfi wrapper for pan filter
#
# Window borders/title bar are kept ON (i.e. --no-border is NOT used).
# --no-border was tried to fix window overlap from --geometry not
# accounting for decorations, but per direct user observation the
# decorated windows still overlap on this GNOME/X11 setup regardless --
# the geometry mismatch is a window-manager-level issue this script can't
# reliably fix from the mpv side. Given that, the title bar's own space is
# worth keeping: it shows the keybinding reference (see update_title()
# below) in a location that was never competing with the picture for
# space, unlike an in-video OSD overlay, and is visible continuously with
# no toggle needed.
# --osd-font-size=14: mpv's default (55) is sized for a single full-screen
# window. --osd-scale-by-window=yes (mpv's default) means the EFFECTIVE
# rendered size scales up with actual window pixel width, not just the
# number passed here -- 28 still rendered very large at this project's
# typical half-4K window width (confirmed by direct screenshot). 14 is a
# further reduction.
#
# Note on the custom overlay (draw_overlay() below): mpv's own native OSD
# (time/pause status, level 1, visible by default) and the script's custom
# mp.set_osd_ass overlay render independently and simultaneously -- custom
# OSD always draws on top of, not instead of, the builtin OSD. Confirmed by
# direct screenshot: both showed time/frame/speed text at once, smeared
# together, when both rendered at top-left. --osd-level=0 would suppress
# the duplicate, but it ALSO suppresses mp.osd_message (used throughout
# this script for mute/mark/speed confirmations -- show-text's
# <level> argument defaults to the same osd-level gate), which would be a
# real regression, not a fix. Instead, draw_overlay() shows only frame
# number, speed, and the mark-proximity highlight (none of which mpv has a
# native equivalent for) at bottom-left, clear of mpv's own native OSD,
# which stays at top-left showing time/duration. The persistent title bar
# carries a compact key reminder; h temporarily replaces the bottom status
# overlay with the complete help and toggles directly back to status.
#
# --no-input-default-bindings / --osc=no / --input-conf=/dev/null (both
# instances, below): mpv's built-in default bindings cover far more than
# the keys this script uses -- mouse wheel (volume), mouse clicks
# (pause/fullscreen/sub-cycle), and every unbound key (arrows, f, 9/0,
# etc.).  The Lua "force" bindings above only override mpv's default for
# the SPECIFIC keys this script binds (see the key() comment near the
# bindings block); anything else mpv knows a default action for still
# fires normally, on whichever single window has focus, with no way for
# the other instance or the offset/anchor bookkeeping to know it happened.
# The OSC (on-screen controller, mpv's separate hoverable mouse UI with its
# own seekbar/volume-slider/play-button) is not part of "default bindings"
# and needs --osc=no on its own.  A personal ~/.config/mpv/input.conf, if
# one exists, is also ignored here (--input-conf=/dev/null) so that only
# this script's own bindings are ever live in these two windows -- remove
# that one flag if you rely on personal bindings and are willing to keep
# them collision-free with this script's key set.
DUAL_SIDE=left \
DUAL_PEER_SOCK="$RIGHT_SOCKET" \
DUAL_LEFT_LABEL="$LEFT_LABEL" \
DUAL_RIGHT_LABEL="$RIGHT_LABEL" \
DUAL_OFFSET="$START_OFFSET" \
DUAL_OFFSET_POINTS="$OFFSET_POINTS_FLAT" \
DUAL_DEBUG="${DEBUG_MODE:-}" \
DUAL_LEFT_START="$LEFT_START" \
DUAL_RIGHT_START="$RIGHT_START" \
DUAL_HOLD_RIGHT_AT_START="${HOLD_RIGHT_AT_START:-}" \
DUAL_RESUME_FILE="$RESUME_JSON" \
DUAL_LOG_FILE="${SESSION_DIR}/mpv_dual.log" \
DUAL_WRITE_HELPER="$WRITE_HELPER" \
DUAL_DIALOG="zenity" \
DUAL_MARKS="$MARKS_DATA" \
DV_ANN_WRITE_HELPER="$WRITE_HELPER" \
DV_ANN_DV_FILE="$DV_FILE" \
DV_ANN_DV_STEM="$DV_STEM" \
DV_ANN_GLITCH_TSV="$GLITCH_TSV" \
DV_ANN_CHAPTERS_RAW="$CHAPTERS_RAW" \
DV_ANN_CHAPTERS_TXT="$CHAPTERS_TXT" \
DV_ANN_ALIGNMENT_JSON="$ALIGNMENT_JSON" \
DV_ANN_LEFT_FILE="$LEFT_FILE" \
DV_ANN_RIGHT_FILE="$RIGHT_FILE" \
SCRIPT_VERSION="$SCRIPT_VERSION" \
"${MPV_PLACED[@]}" \
    ${SOFTWARE_RENDER:+--vo=x11} \
    --input-ipc-server="$LEFT_SOCKET" \
    --script="$LUA_SCRIPT" \
    --title="${LEFT_LABEL}" \
    --geometry="${WIN_W}x${WIN_H}+${LEFT_X}+${SCREEN_Y}" \
    --osd-font-size=14 \
    --start="$LEFT_START" \
    --hr-seek=yes \
    --hr-seek-demuxer-offset="$MPEG_HR_SEEK_PREROLL" \
    --keep-open=yes \
    --af="lavfi=[pan=stereo|FL=0.5*FL+0.5*FR|FR=0]" \
    ${LEFT_VF:+--vf=$LEFT_VF} \
    --pause \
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
DUAL_DEBUG="${DEBUG_MODE:-}" \
DUAL_LEFT_START="$LEFT_START" \
DUAL_RIGHT_START="$RIGHT_START" \
DUAL_HOLD_RIGHT_AT_START="${HOLD_RIGHT_AT_START:-}" \
DUAL_RESUME_FILE="$RESUME_JSON" \
DUAL_LOG_FILE="${SESSION_DIR}/mpv_dual.log" \
DUAL_WRITE_HELPER="$WRITE_HELPER" \
DUAL_DIALOG="zenity" \
DUAL_MARKS="$MARKS_DATA" \
DV_ANN_WRITE_HELPER="$WRITE_HELPER" \
DV_ANN_DV_FILE="$DV_FILE" \
DV_ANN_DV_STEM="$DV_STEM" \
DV_ANN_GLITCH_TSV="$GLITCH_TSV" \
DV_ANN_CHAPTERS_RAW="$CHAPTERS_RAW" \
DV_ANN_CHAPTERS_TXT="$CHAPTERS_TXT" \
DV_ANN_ALIGNMENT_JSON="$ALIGNMENT_JSON" \
DV_ANN_LEFT_FILE="$LEFT_FILE" \
DV_ANN_RIGHT_FILE="$RIGHT_FILE" \
SCRIPT_VERSION="$SCRIPT_VERSION" \
"${MPV_PLACED[@]}" \
    ${SOFTWARE_RENDER:+--vo=x11} \
    --input-ipc-server="$RIGHT_SOCKET" \
    --script="$LUA_SCRIPT" \
    --title="${RIGHT_LABEL}" \
    --geometry="${WIN_W}x${WIN_H}+${RIGHT_X}+${SCREEN_Y}" \
    --osd-font-size=14 \
    --start="$RIGHT_START" \
    --hr-seek=yes \
    --keep-open=yes \
    --af="lavfi=[pan=stereo|FL=0|FR=0.5*FL+0.5*FR]" \
    ${RIGHT_VF:+--vf=$RIGHT_VF} \
    --pause \
    --no-input-default-bindings \
    --osc=no \
    --input-conf=/dev/null \
    "$RIGHT_FILE" &
RIGHT_PID=$!

# Brief pause so mpv's own startup messages (codec/AO/VO lines, initial
# status) have a moment to finish printing before this script writes its
# own summary to the same terminal -- without this, the two can interleave
# mid-line (observed directly: "...at start position." immediately
# followed by a stray "0.000" from mpv's own paused-status line landing on
# the same terminal row). Not a hard guarantee since mpv's exact startup
# timing varies, but it meaningfully reduces how often this is visible.
sleep 1

echo "  Both players launched and paused at start position."
echo "  Press Space in either window to begin playback."
echo "  The full keybinding reference is shown in each window's title bar."
echo ""
echo "  Marking (records on the DV timeline):"
echo "    g = glitch    c = add chapter    e = edit chapter    Delete = delete chapter"
echo "    PgUp/PgDn = previous/next chapter    S = save current offset"
echo "  Chapter operations use the chapter containing the current DV position."
echo "  Both players remain paused after marking, editing, deleting, or navigating."
echo ""
echo "  Annotations (beside the DV file):"
echo "    $GLITCH_TSV"
echo "    $CHAPTERS_TXT  (+ chapters_raw.tsv)"
echo ""
if [[ -n "$DEBUG_MODE" ]]; then
    echo "  Debug log: tail -f ${SESSION_DIR}/mpv_dual.log"
    echo ""
fi
echo "  To resume this session later:"
echo "  dv_annotate.sh --resume $SESSION_DIR \\"
echo "    --start TIME \\"
echo "    \"$LEFT_FILE\" \"$RIGHT_FILE\""
echo "  (TIME is interpreted as a timestamp in ${START_TIME_DESC}."
echo "  The corresponding timestamp for the other view is calculated automatically.)"
echo ""

# ------------------------------------------------------------------------------
# Persistent session-info file: keybindings + resume command, written to
# SESSION_DIR alongside alignment.json, resume.json and mpv_dual.log.
#
# The terminal printout above scrolls off-screen fast (mpeg2/ac3 decode
# warnings on marginal DVD rips can run to hundreds of lines), so anyone
# coming back to a paused session -- possibly much later, in a fresh
# terminal with no scrollback -- has nowhere reliable to find the resume
# command or the key bindings. This file is that reliable place.
# Overwritten each launch, so it always reflects the current session's
# actual paths/offset rather than a stale earlier run's.
# ------------------------------------------------------------------------------
SESSION_INFO_FILE="${SESSION_DIR}/session_info.txt"
cat > "$SESSION_INFO_FILE" << INFOEOF
dv_annotate.sh session info
Written: $(date)

Key bindings
============
Playback:
  Space       Pause / resume both
  Left/Right  Seek back / forward 5 seconds in both
  Down/Up     Seek back / forward 1 minute in both
  Shift+PgDn/PgUp  Seek back / forward 10 minutes in both
  , / .       Step one frame back / forward in both
  z / x       Nudge right (DV) ±1 frame — fine alignment
  Z / X       Seek right (DV) ±2 seconds — coarse alignment (crosses GOP)
              (none of these modify alignment.json)

Audio:
  a           Mute / unmute this window only
  m           Mute both simultaneously
  M           Unmute both simultaneously
  Left video  → left ear (full mono mix of both channels)
  Right video → right ear (full mono mix of both channels)
  Note: the DV is always on the right (frame-exact nudging only works on it)

Marking (records on the DV timeline):
  g           Mark a glitch
  c           Add a chapter
  e           Edit the title of the current chapter
  Delete      Delete the current chapter after confirmation
  S           Save current offset to alignment.json
  The current chapter is the chapter interval containing the current DV time.
  Both players remain paused after annotation operations.

Navigation:
  PgUp/PgDn   Previous / next chapter; remain paused after the jump
  q           Quit both windows
  Ctrl+C      (in terminal) Kill both windows

Resume command
===============
dv_annotate.sh --resume $SESSION_DIR \\
    --start TIME \\
    "$LEFT_FILE" "$RIGHT_FILE"

(TIME is interpreted as a timestamp in ${START_TIME_DESC}.
The corresponding timestamp for the other view is calculated automatically.
Position is also auto-saved to resume.json every 60s -- re-running
dv_annotate.sh with the same two original input files (no --resume needed)
will detect it and offer to resume automatically.)

Annotations (beside the DV file)
=================================
$GLITCH_TSV
$CHAPTERS_TXT  (+ chapters_raw.tsv)

Other files
===========
Alignment : $ALIGNMENT_JSON
Position  : $RESUME_JSON
Player log: ${SESSION_DIR}/mpv_dual.log
            (errors, if any; every key press and sync detail too with --debug)
INFOEOF
echo "  Session info (controls + resume command) saved to:"
echo "    $SESSION_INFO_FILE"
echo ""

# ------------------------------------------------------------------------------
# Wait for playback to end.
#
# Marking is handled entirely inside mpv now (zenity popup + the write
# helper), so the parent shell just waits for the two players. There is no
# mirroring step to run on exit -- write_glitch/write_chapter write directly
# to the single canonical copy beside the DV file, so there is nothing to
# reconcile here.
# ------------------------------------------------------------------------------
wait "$RIGHT_PID" 2>/dev/null || true   # DV player
kill "$LEFT_PID" 2>/dev/null || true    # close the DVD player if still up
wait "$LEFT_PID" 2>/dev/null || true

echo ""
echo "  Session ended."
echo "  Alignment : $ALIGNMENT_JSON"
[[ -f "$CHAPTERS_TXT" ]] && echo "  Chapters  : $CHAPTERS_TXT  (+ chapters_raw.tsv)"
[[ -f "$GLITCH_TSV"   ]] && echo "  Glitches  : $GLITCH_TSV"
echo ""

# Read the actual saved position from resume.json -- the Lua side writes
# this synchronously on the "shutdown" event (write_resume(0)) before mpv's
# process actually exits, and the wait calls above block until that
# process has terminated, so by this point the file reflects the position
# at quit time (or the last 60s periodic save at worst). Printing the real
# value here means there's nothing to figure out or guess at -- the printed
# command can be used exactly as shown.
RESUME_TC=""
if [[ -f "$RESUME_JSON" ]]; then
    RESUME_TC=$(python3 -c "
import json, sys
try:
    print(json.load(open(sys.argv[1])).get('position_tc', ''))
except Exception:
    print('')
" "${RESUME_JSON}" 2>/dev/null)
fi

echo "  To resume this session later:"
echo "  dv_annotate.sh --resume $SESSION_DIR \\"
if [[ -n "$RESUME_TC" ]]; then
    echo "    --start $RESUME_TC \\"
else
    echo "    --start TIME \\"
fi
echo "    \"$LEFT_FILE\" \"$RIGHT_FILE\""
if [[ -n "$RESUME_TC" ]]; then
    echo "  ($RESUME_TC is where you left off on ${START_TIME_DESC}."
    echo "  The corresponding timestamp for the other view is calculated automatically.)"
else
    echo "  (No saved position yet. TIME is interpreted as a timestamp in"
    echo "  ${START_TIME_DESC}; the other view's timestamp is calculated automatically.)"
fi
echo "  Position is also auto-saved to resume.json every 60s -- re-running"
echo "  dv_annotate.sh with the same two original input files, no --resume"
echo "  needed, will detect it and offer to resume automatically."
echo ""
echo "  Full reference (controls + this same resume command) saved to:"
echo "    $SESSION_INFO_FILE"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
