#!/bin/bash
# dvd_remove_segment.sh -- Cut one or more damaged or foreign-content-spliced
# segments out of an MP4 and rejoin the surrounding good content into a single
# continuous, frame-accurate file.
#
# Input should be a deinterlaced, freshly-timestamped scan copy produced by
# dvd_extract.sh and dvd_transcode.sh: a source damaged enough to confuse a
# player's seek logic often cannot be marked directly.
#
# Every cut re-encodes, so cut points are frame-accurate rather than
# keyframe-snapped: mark them right at the edges of the bad content, with no
# safety margin.
#
# See dvd_preservation/README.md for the interactive marking keys, the
# corruption policy, how to recover from a failed run, and how to shift chapter
# timestamps afterwards.
#
# Usage:
#   dvd_remove_segment.sh [OPTIONS] <input_video> [<cut_start> <cut_end> ...]
#
# Arguments:
#   <input_video>              A clean H.264/AAC MP4 scan copy, freshly
#                              timestamped and deinterlaced -- what
#                              dvd_transcode.sh produces. MPEG-PS is NOT
#                              supported: v2.0.0 deliberately dropped it along
#                              with the +genpts, byte-concatenation and
#                              elementary-stream remux workflow, and every cut
#                              and the concat-filter join now re-encode.
#   <cut_start> <cut_end> ...  One or more START END pairs, HH:MM:SS(.mmm) or
#                              seconds. Each pair marks a region to REMOVE.
#                              Pairs must be increasing and non-overlapping;
#                              this is validated before anything is cut.
#                              Omit them to mark interactively in mpv.
#
# Options:
#   -o, --output FILE   Output path. Default: <input_stem>_fixed.<ext>
#                       Never overwrites the input.
#   --crf N             H.264 CRF for every re-encode. Default: 16. Match the
#                       CRF the input was encoded at, so removing a bad region
#                       does not also reduce quality elsewhere.
#   --preset NAME       H.264 preset. Default: medium.
#                       ultrafast fast medium slow slower veryslow
#   --threads N         ffmpeg codec threads. Default: half the logical cores,
#                       minimum 4, leaving room for a concurrent encode.
#   --seek-hint TIME    Interactive marking: open mpv already seeked to TIME.
#   --candidates FILE   Interactive marking: load "start end" pairs to jump
#                       between with Page Up/Down. Navigation only -- it never
#                       marks or skips anything. Auto-detected from
#                       <stem>_corruption_marks.txt when the input looks like
#                       dvd_rescue_encode.sh's scan output.
#   --candidate-lead N  Seconds before each candidate to seek to, for context.
#                       Default: 10. Treat where you land as a place to scrub
#                       from, not an exact edge.
#   --no-candidates     Skip the --candidates auto-detection.
#   --marks-file FILE   Load previously-marked pairs instead of marking or
#                       passing them on the command line. One "start end" pair
#                       per line in plain seconds -- the format this script
#                       writes to <input_stem>_marks.txt after every marking
#                       session. Cannot be combined with cut arguments.
#   -h, --help          Show this help and exit.
#   -V, --version       Show the version and exit.
#
# Output:
#   <output>  The rejoined file, with every marked region removed.
#   A run log (<output_stem>_remove_segment.log) recording each cut pair, the
#   actual total removed duration, and an XXH64 hash.
#
# The automated checks catch data corruption; they cannot confirm the unwanted
# content is gone, because wrong content is perfectly valid data. Scrub across
# every new join point yourself.
#
# Dependencies:
#   Required: ffmpeg, python3
#   Optional: xxhash (output integrity), mpv (interactive marking)
#

{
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
SCRIPT_VERSION="1.0.0"
INPUT_VIDEO=""
OUTPUT_FILE=""
# Cuts and the concat-filter join both re-encode, so these defaults match
# the quality the scan-copy input is itself expected to have been made at.
# Re-encoding through a cut is only an even trade against the existing file
# if it does not quietly downgrade quality below what was deliberately
# chosen when the scan copy was created. Override with --crf/--preset.
CRF=16
PRESET="medium"
# Match video_upscale_pipeline.py's default: leave half the logical CPUs
# available for concurrent work, with a four-thread floor on small hosts.
# The same split as video_upscale_pipeline.py, so this script does not
# claim every core while an upscale run is in progress.
CPU_COUNT=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[[ "$CPU_COUNT" =~ ^[1-9][0-9]*$ ]] || CPU_COUNT=4
THREADS=$((CPU_COUNT / 2))
[[ $THREADS -lt 4 ]] && THREADS=4
# CUT_STARTS/CUT_ENDS: parallel arrays, one entry per region to remove,
# populated either from command-line pairs, --marks-file, or interactive
# mpv marking.
CUT_STARTS=()
CUT_ENDS=()
# KEPT_SEGS: one file per region of the source that survives the cut(s) --
# always (number of cut pairs + 1) entries: before pair 1, between pair 1
# and pair 2, ..., after the last pair.
KEPT_SEGS=()
FFMPEG_LOG=""
LUA_SCRIPT=""
MARKS_FILE=""
SAVED_MARKS_FILE=""
SCRIPT_SUCCEEDED=false

cleanup() {
    local f
    # On a clean run, every temp file has already been removed by the code
    # that produced it, as soon as it was no longer needed -- this is just
    # a backstop for the success path.
    #
    # On a FAILED run, marking and cutting may have already done real,
    # time-consuming work (an interactive mpv session, or several minutes
    # of ffmpeg re-encoding on a long source) that would be expensive to
    # redo. Rather than silently deleting that work via this EXIT trap
    # (confirmed directly on an earlier version of this script: an
    # unhandled codec at the final remux step discarded a completed
    # marking session and every already-cut kept segment with no way to
    # recover either), the kept segments are left on disk on failure, with
    # their location printed so the run can be resumed without re-marking
    # or re-cutting. The marks file (see below) is always real and
    # persistent, never part of this cleanup.
    if [[ "$SCRIPT_SUCCEEDED" == true ]]; then
        for f in "${KEPT_SEGS[@]:-}"; do
            [[ -n "$f" && -f "$f" ]] && rm -f "$f"
        done
    elif [[ ${#KEPT_SEGS[@]} -gt 0 ]]; then
        echo "" >&2
        echo "[INFO] Failed before finishing -- preserving already-cut kept" >&2
        echo "       segments instead of deleting them:" >&2
        for f in "${KEPT_SEGS[@]:-}"; do
            [[ -n "$f" && -f "$f" ]] && echo "         $f" >&2
        done
        if [[ -n "$SAVED_MARKS_FILE" && -f "$SAVED_MARKS_FILE" ]]; then
            echo "       Marks saved to: $SAVED_MARKS_FILE" >&2
        fi
        echo "       These are NOT deleted automatically -- remove them" >&2
        echo "       by hand once no longer needed." >&2
    fi
    [[ -n "$FFMPEG_LOG" && -f "$FFMPEG_LOG" ]] && rm -f "$FFMPEG_LOG"
    [[ -n "$LUA_SCRIPT" && -f "$LUA_SCRIPT" ]] && rm -f "$LUA_SCRIPT"
    [[ -n "$MARKS_FILE" && -f "$MARKS_FILE" ]] && rm -f "$MARKS_FILE"
    # Without this, cleanup()'s own exit status is whatever its last
    # incidental command happened to return -- confirmed directly that a
    # bare [[ ]] test evaluating false (e.g. MARKS_FILE empty, the normal
    # case for command-line cut points) becomes THIS function's exit
    # status, which becomes the EXIT trap's status, which becomes the
    # ENTIRE SCRIPT's final exit code even on complete success. Any
    # caller checking $? -- exactly what the bail-out-on-corruption
    # behavior above depends on -- would see a false failure.
    return 0
}
trap cleanup EXIT

# ==============================================================================
# Source corruption detection -- same mechanism as dvd_transcode.sh and
# dvd_add_chapters.sh, used here on the cut segments themselves: if a chosen
# cut point didn't fully clear the bad region, the same ffmpeg warnings will
# fire on segment creation, telling you immediately rather than after a
# wasted encode.
#
# These patterns deliberately do NOT include generic timestamp-bookkeeping
# messages (non-monotonic DTS, "queue input is backward in time", "out of
# order", etc.) or the generic "error submitting packet" phrase, both
# confirmed to also fire on completely healthy multi-segment content purely
# from a segment boundary, with no actual corruption present.
# ==============================================================================
CORRUPTION_PATTERNS='error decoding|error while decoding|exponent [0-9]+ is out-of-range|expacc [0-9]+ is out-of-range|invalid data found|corrupt(ed)? (frame|packet|picture)|packet corrupt|corrupt (input|decoded)|invalid nal unit size|missing picture in access unit|channel element .* is not allocated|error splitting the input into nal units'

check_for_source_corruption() {
    # $1: path to a captured ffmpeg log to scan. Returns via the globals
    # CORRUPTION_HIT (true/false) and CORRUPTION_TIMESTAMP.
    local first_line
    CORRUPTION_HIT=false
    CORRUPTION_TIMESTAMP=""
    if grep -qiE "$CORRUPTION_PATTERNS" "$1" 2>/dev/null; then
        CORRUPTION_HIT=true
        # Approximate position: nearest preceding ffmpeg progress "time="
        # checkpoint before the first matching line -- not exact, but
        # narrows the search to a specific window instead of nothing.
        # Relative to the START OF THIS PARTICULAR FFMPEG RUN'S OUTPUT,
        # which resets to zero at a seek point.
        #
        # The `|| true` on both pipelines is required, not cosmetic --
        # confirmed directly (reproduced and fixed a real crash here): if
        # the corruption appears before ANY time= checkpoint has been
        # printed yet (a short segment can fail before its first
        # progress line), the grep -oE below matches nothing and exits
        # non-zero: under this script's `set -e -o pipefail`, that
        # silently killed the entire script right here, before the
        # corruption could even be reported to the user. CORRUPTION_TIMESTAMP
        # staying empty in that case is the correct, honest result, same
        # as dvd_rescue_encode.sh's UNCERTAIN case -- not a bug to
        # paper over, just not one that should crash the script outright.
        first_line=$(grep -niE "$CORRUPTION_PATTERNS" "$1" 2>/dev/null | head -1 | cut -d: -f1 || true)
        if [[ -n "$first_line" ]]; then
            CORRUPTION_TIMESTAMP=$(head -n "$first_line" "$1" \
                | grep -oE 'time=[0-9][0-9:.]*' | tail -1 | cut -d= -f2 || true)
        fi
    fi
}

# A number, or not a number. Used wherever a probe result has to be told apart
# from an absence before it is allowed into arithmetic.
is_seconds() { [[ $1 =~ ^-?[0-9]+([.][0-9]+)?$ ]]; }

hms_to_seconds() {
    # $1: HH:MM:SS(.mmm) string. Echoes the equivalent in plain seconds.
    # Used to translate a segment-relative corruption timestamp back into
    # a position in the original source.
    local h m s
    IFS=: read -r h m s <<< "$1"
    awk -v h="$h" -v m="$m" -v s="$s" \
        'BEGIN { printf "%.3f", h*3600 + m*60 + s }'
}

seconds_to_hms() {
    # $1: plain seconds. Echoes HH:MM:SS.mmm -- the inverse of
    # hms_to_seconds.
    # -v, not interpolation: the caller's seconds reach awk as data, spelled
    # the way hms_to_seconds already spells it.
    awk -v s="$1" 'BEGIN {
        h = int(s/3600); s -= h*3600
        m = int(s/60); s -= m*60
        printf "%02d:%02d:%06.3f", h, m, s
    }'
}

# ==============================================================================
# Argument parsing
# ==============================================================================
_NEXT=""
SEEK_HINT=""
MARKS_FILE_ARG=""
CANDIDATES_FILE_ARG=""
CANDIDATE_LEAD="10"
NO_CANDIDATES=0
while [[ $# -gt 0 ]]; do
    if [[ -n "$_NEXT" ]]; then
        case "$_NEXT" in
            output) OUTPUT_FILE="$1" ;;
            seek_hint) SEEK_HINT="$1" ;;
            marks_file) MARKS_FILE_ARG="$1" ;;
            candidates) CANDIDATES_FILE_ARG="$1" ;;
            candidate_lead) CANDIDATE_LEAD="$1" ;;
            crf) CRF="$1" ;;
            preset) PRESET="$1" ;;
            threads) THREADS="$1" ;;
        esac
        _NEXT=""
        shift
        continue
    fi
    case "$1" in
        -o|--output)     _NEXT="output" ;;
        --seek-hint)      _NEXT="seek_hint" ;;
        --marks-file)     _NEXT="marks_file" ;;
        --candidates)      _NEXT="candidates" ;;
        --candidate-lead)  _NEXT="candidate_lead" ;;
        --no-candidates)   NO_CANDIDATES=1 ;;
        --crf)            _NEXT="crf" ;;
        --preset)         _NEXT="preset" ;;
        --threads)        _NEXT="threads" ;;
        -h|--help)   usage 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"; exit 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run with --help for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT_VIDEO" ]]; then
                INPUT_VIDEO="$1"
            elif [[ ${#CUT_STARTS[@]} -eq ${#CUT_ENDS[@]} ]]; then
                CUT_STARTS+=("$1")
            else
                CUT_ENDS+=("$1")
            fi ;;
    esac
    shift
done

if [[ -n "$MARKS_FILE_ARG" ]]; then
    if [[ ${#CUT_STARTS[@]} -gt 0 ]]; then
        echo "[ERROR] --marks-file cannot be combined with cut_start/cut_end"
        echo "        arguments on the command line -- use one or the other."
        exit 1
    fi
    if [[ ! -f "$MARKS_FILE_ARG" ]]; then
        echo "[ERROR] --marks-file not found: $MARKS_FILE_ARG"
        exit 1
    fi
    while read -r _ms _me; do
        [[ -z "$_ms" ]] && continue
        CUT_STARTS+=("$_ms")
        CUT_ENDS+=("$_me")
    done < "$MARKS_FILE_ARG"
    echo "--- Loaded ${#CUT_STARTS[@]} region(s) from --marks-file ---"
    echo "  $MARKS_FILE_ARG"
    echo ""
fi

# Auto-detect --candidates from dvd_rescue_encode.sh's own default naming
# (<input_stem>_scan.mp4 / <input_stem>_corruption_marks.txt -- both share
# the SAME stem, the ORIGINAL .mpg's, not the scan file's own). If
# INPUT_VIDEO looks like that scan output (ends in _scan before the
# extension), strip that suffix and look for the matching marks file
# alongside it. Same auto-detect-a-companion-file precedent as
# dvd_enhance_ai.sh's chapter-file matching -- --candidates given
# explicitly always wins, and --no-candidates opts out entirely.
if [[ -z "$CANDIDATES_FILE_ARG" && $NO_CANDIDATES -eq 0 && -n "$INPUT_VIDEO" ]]; then
    _video_stem="${INPUT_VIDEO%.*}"
    _guess_stem="${_video_stem%_scan}"
    _guess="${_guess_stem}_corruption_marks.txt"
    if [[ -f "$_guess" ]]; then
        CANDIDATES_FILE_ARG="$_guess"
        echo "--- Auto-detected --candidates from dvd_rescue_encode.sh naming ---"
        echo "  $CANDIDATES_FILE_ARG"
        echo "  (pass --candidates explicitly to use a different file, or"
        echo "   --no-candidates to skip navigation entirely)"
        echo ""
    fi
fi

if [[ -n "$CANDIDATES_FILE_ARG" ]]; then
    if [[ ! -f "$CANDIDATES_FILE_ARG" ]]; then
        echo "[ERROR] --candidates not found: $CANDIDATES_FILE_ARG"
        exit 1
    fi
    if [[ ${#CUT_STARTS[@]} -gt 0 ]]; then
        echo "[WARN] --candidates has no effect here: cut points were already"
        echo "       given (command line or --marks-file), so no interactive"
        echo "       marking session will run for it to guide."
        echo ""
    fi
fi
if ! [[ "$CANDIDATE_LEAD" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "[ERROR] --candidate-lead must be a non-negative number, got: $CANDIDATE_LEAD"
    exit 1
fi

if [[ -z "$INPUT_VIDEO" ]]; then
    echo "[ERROR] <input_video> is required."
    echo "Run with --help for usage."
    exit 1
fi

# MPEG-PS is refused here, before marking or cutting. Seeking into a program
# stream lands mid-frame and ffmpeg reports one "Error while decoding" for the
# audio, which CORRUPTION_PATTERNS then -- correctly -- treats as source
# corruption. Letting the run get that far reports ordinary MP2 seek behaviour
# as a damaged source, which sends the operator looking for a fault that is not
# there. The refusal names the transcode that produces a supported input.
if [[ -f "$INPUT_VIDEO" ]] && command -v ffprobe >/dev/null 2>&1; then
    INPUT_FORMAT=$(ffprobe -v error -show_entries format=format_name \
        -of default=noprint_wrappers=1:nokey=1 "$INPUT_VIDEO" 2>/dev/null || true)
    if [[ "$INPUT_FORMAT" == *mpeg* && "$INPUT_FORMAT" != *mp4* ]]; then
        echo "[ERROR] MPEG-PS input is not supported. Transcode it to a freshly" >&2
        echo "        timestamped H.264/AAC MP4 scan copy first:" >&2
        echo "          dvd_preservation/dvd_transcode.sh $INPUT_VIDEO" >&2
        exit 1
    fi
fi
if [[ ${#CUT_STARTS[@]} -ne ${#CUT_ENDS[@]} ]]; then
    echo "[ERROR] Got ${#CUT_STARTS[@]} cut_start value(s) but ${#CUT_ENDS[@]}"
    echo "        cut_end value(s) -- provide complete START END pairs, or"
    echo "        omit all of them (to mark pairs interactively in mpv"
    echo "        instead)."
    exit 1
fi
if ! [[ "$CRF" =~ ^[0-9]+$ ]] || [[ "$CRF" -lt 0 || "$CRF" -gt 51 ]]; then
    echo "[ERROR] --crf must be an integer 0-51 (got: $CRF)"
    exit 1
fi
if ! [[ "$THREADS" =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] --threads must be a positive integer (got: $THREADS)"
    exit 1
fi

# ==============================================================================
# Dependency check
# ==============================================================================
echo "--- Checking dependencies ---"
HAVE_FFMPEG=0;  command -v ffmpeg  >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_FFPROBE=0; command -v ffprobe >/dev/null 2>&1 && HAVE_FFPROBE=1
HAVE_PYTHON3=0; command -v python3 >/dev/null 2>&1 && HAVE_PYTHON3=1
HAVE_XXHSUM=0;  command -v xxhsum  >/dev/null 2>&1 && HAVE_XXHSUM=1
HAVE_MPV=0;     command -v mpv     >/dev/null 2>&1 && HAVE_MPV=1

[[ $HAVE_FFMPEG  -eq 1 ]] && echo "  [OK]   ffmpeg          -- segment cut/rejoin (required)" \
    || echo "  [MISS] ffmpeg          -- sudo apt install ffmpeg"
[[ $HAVE_FFPROBE -eq 1 ]] && echo "  [OK]   ffprobe         -- duration measurement (required)" \
    || echo "  [MISS] ffprobe         -- sudo apt install ffmpeg"
[[ $HAVE_PYTHON3 -eq 1 ]] && echo "  [OK]   python3         -- timestamp parsing (required)" \
    || echo "  [MISS] python3         -- sudo apt install python3"
[[ $HAVE_XXHSUM  -eq 1 ]] && echo "  [OK]   xxhsum          -- integrity verification (xxhash)" \
    || echo "  [----] xxhsum          -- optional: sudo apt install xxhash"
[[ $HAVE_MPV     -eq 1 ]] && echo "  [OK]   mpv             -- interactive cut-point marking" \
    || echo "  [----] mpv             -- optional, only for interactive marking"
echo ""

MISSING=()
[[ $HAVE_FFMPEG  -eq 0 ]] && MISSING+=(ffmpeg)
[[ $HAVE_FFPROBE -eq 0 ]] && MISSING+=(ffmpeg)
[[ $HAVE_PYTHON3 -eq 0 ]] && MISSING+=(python3)
if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "[ERROR] Required packages missing: ${MISSING[*]}"
    exit 1
fi
if [[ ${#CUT_STARTS[@]} -eq 0 && $HAVE_MPV -eq 0 ]]; then
    echo "[ERROR] No cut_start/cut_end pairs given, and mpv is not installed"
    echo "        for interactive marking. Either install mpv:"
    echo "          sudo apt install mpv"
    echo "        or provide one or more START END pairs explicitly on the"
    echo "        command line, or load previously-saved pairs with"
    echo "        --marks-file."
    exit 1
fi

# ==============================================================================
# Validate input
# ==============================================================================
if [[ ! -f "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Input video not found: $INPUT_VIDEO"
    exit 1
fi

# ==============================================================================
# Interactive cut-point marking (triggered when no cut_start/cut_end pairs
# were given on the command line or via --marks-file) -- opens INPUT_VIDEO
# in mpv with a small script attached that binds [ and ] to mark the
# current playback position as the start/end of one region to remove. Any
# number of regions can be marked in this single viewing -- scrub normally
# with the documented controls, mark as many i/o pairs as needed, then quit (q
# or close the window) to hand them all back to this script. No IPC needed
# on this side: mpv runs in the foreground exactly as the user would
# normally use it, and the script just writes the accumulated list of
# pairs to a file as they happen, read back once mpv exits.
#
# Marks INPUT_VIDEO directly -- confirmed directly that mpv plays and
# scrubs a real scan-copy MP4 (clean, single-container, freshly timestamped)
# without any pre-normalization needed. Raw multi-VOB MPEG-PS is not a
# supported input and would require timestamp normalization before scrubbing.
# ==============================================================================
if [[ ${#CUT_STARTS[@]} -eq 0 ]]; then
    LUA_SCRIPT=$(mktemp /tmp/dvd_remove_segment_mark_XXXXXX.lua)
    MARKS_FILE=$(mktemp /tmp/dvd_remove_segment_marks_XXXXXX.txt)
    cat > "$LUA_SCRIPT" << 'LUAEOF'
-- dvd_remove_segment.sh interactive cut-point marking.
-- i starts a new region at the current position, o closes it (completing
-- a pair). Any number of pairs can be marked in one viewing. c clears the
-- in-progress (not yet closed) mark; d deletes the most recently COMPLETED
-- pair, to redo it. g/G jump back to the in-progress region's start/end,
-- to recheck it before closing. Page Up/Down jump to the next/previous known
-- candidate from --candidates, if one was given -- navigation only, does
-- not mark or decide anything by itself. h toggles this help plus the full
-- list of marked pairs. Pairs are written to the file named by the
-- DVD_REMOVE_SEGMENT_MARKS_FILE environment variable on every change, so
-- they survive however mpv is closed.

local marks_file = os.getenv("DVD_REMOVE_SEGMENT_MARKS_FILE")
local candidates_file = os.getenv("DVD_REMOVE_SEGMENT_CANDIDATES_FILE")
local candidate_lead = tonumber(os.getenv("DVD_REMOVE_SEGMENT_CANDIDATE_LEAD")) or 10
local pairs = {}       -- completed {start, end} pairs, in mark order
local pending_start = nil  -- in-progress region's start, until o closes it

local candidates = {}  -- 1-based {start=, ["end"]=}, loaded from --candidates
local candidate_idx = 0  -- 0 = not yet navigated to any candidate

if candidates_file and candidates_file ~= "" then
    local f = io.open(candidates_file, "r")
    if f then
        for line in f:lines() do
            local s, e = line:match("^([%d.]+)%s+([%d.]+)")
            if s then
                table.insert(candidates, {start = tonumber(s), ["end"] = tonumber(e)})
            end
        end
        f:close()
    end
end
-- Sync candidate_idx to 1 up front so Page Up/Down starts from the
-- right place -- the ACTUAL initial seek is done by mpv's own --start=
-- flag (computed in bash from this same file), not here, since seeking
-- from top-level script code before the file has finished loading is
-- unreliable; this is just a plain variable assignment, not a seek.
if #candidates > 0 then candidate_idx = 1 end

local function write_marks()
    local f = io.open(marks_file, "w")
    if f then
        for _, p in ipairs(pairs) do
            f:write(string.format("%.3f %.3f\n", p[1], p[2]))
        end
        f:close()
    end
end

local function fmt(t)
    if t == nil then return "(not set)" end
    local h = math.floor(t / 3600)
    local m = math.floor((t % 3600) / 60)
    local s = t % 60
    return string.format("%02d:%02d:%06.3f", h, m, s)
end

local help_visible = false

local function status_text()
    local lines = {}
    for i, p in ipairs(pairs) do
        table.insert(lines, string.format("%d: %s - %s", i, fmt(p[1]), fmt(p[2])))
    end
    if pending_start ~= nil then
        table.insert(lines, string.format("(in progress) %s - ...", fmt(pending_start)))
    end
    if #lines == 0 then
        table.insert(lines, "(no regions marked yet)")
    end
    if #candidates > 0 then
        table.insert(lines, string.format("Candidate %d of %d (PgUp/PgDn to navigate)",
            candidate_idx, #candidates))
    end
    table.insert(lines, "i mark in   o mark out   c clear pending")
    table.insert(lines, "arrows seek   Shift+PgDn/PgUp 10min   ,/. frame")
    table.insert(lines, "d delete last pair   g/G recheck pending   h toggle help   q done")
    return table.concat(lines, "\n")
end

local function show_status()
    if help_visible then
        local text = status_text():gsub("\\", "/"):gsub("{", "(")
        text = text:gsub("}", ")"):gsub("\n", "\\N")
        mp.set_osd_ass(1280, 720,
            "{\\an7\\pos(20,20)\\fs22\\bord2}" .. text)
    else
        mp.osd_message(status_text(), 5)
    end
end

local function toggle_help()
    help_visible = not help_visible
    if help_visible then
        show_status()
    else
        mp.set_osd_ass(1280, 720, "")
    end
end

local function goto_candidate(i)
    if #candidates == 0 then
        mp.osd_message("No --candidates file loaded -- nothing to jump to.", 3)
        return
    end
    if i < 1 then
        mp.osd_message("Already at the first candidate.", 2)
        i = 1
    elseif i > #candidates then
        mp.osd_message("Already at the last candidate.", 2)
        i = #candidates
    end
    candidate_idx = i
    local c = candidates[candidate_idx]
    local seek = c.start - candidate_lead
    if seek < 0 then seek = 0 end
    mp.commandv("seek", seek, "absolute+exact")
    local warn = ""
    if c.start == 0 then
        warn = "\n[WARN] Reported start is 0.000 -- possible START-UNCERTAIN" ..
               " region (see dvd_rescue_encode.sh); true start could be" ..
               " anywhere before the reported end."
    end
    mp.osd_message(string.format(
        "Candidate %d of %d: %s - %s  (seek %s, %.1fs lead)%s",
        candidate_idx, #candidates, fmt(c.start), fmt(c["end"]), fmt(seek),
        candidate_lead, warn), 6)
end

mp.add_forced_key_binding("PGUP", "next-candidate", function() goto_candidate(candidate_idx + 1) end)
mp.add_forced_key_binding("PGDWN", "prev-candidate", function() goto_candidate(candidate_idx - 1) end)

mp.add_forced_key_binding("i", "mark-region-start", function()
    pending_start = mp.get_property_number("time-pos")
    show_status()
end)

mp.add_forced_key_binding("o", "mark-region-end", function()
    if pending_start == nil then
        mp.osd_message("No region start marked yet -- press i first.", 3)
        return
    end
    local pending_end = mp.get_property_number("time-pos")
    if pending_end <= pending_start then
        mp.osd_message("End must be after start -- not adding this pair.", 3)
        return
    end
    table.insert(pairs, {pending_start, pending_end})
    pending_start = nil
    write_marks()
    show_status()
end)

mp.add_forced_key_binding("c", "clear-pending-mark", function()
    pending_start = nil
    show_status()
end)

mp.add_forced_key_binding("d", "delete-last-pair", function()
    if #pairs > 0 then
        table.remove(pairs)
        write_marks()
    end
    show_status()
end)

mp.add_forced_key_binding("g", "recheck-pending-start", function()
    if pending_start then mp.commandv("seek", pending_start, "absolute+exact") end
    show_status()
end)

mp.add_forced_key_binding("G", "recheck-pending-end", function()
    mp.commandv("seek", mp.get_property_number("time-pos"), "absolute+exact")
    show_status()
end)

local function rel_seek(seconds)
    mp.commandv("seek", tostring(seconds), "relative+exact")
end
mp.add_forced_key_binding("SPACE", "mark-pause", function()
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
end)
mp.add_forced_key_binding("LEFT", "mark-back5", function() rel_seek(-5) end)
mp.add_forced_key_binding("RIGHT", "mark-fwd5", function() rel_seek(5) end)
mp.add_forced_key_binding("DOWN", "mark-back60", function() rel_seek(-60) end)
mp.add_forced_key_binding("UP", "mark-fwd60", function() rel_seek(60) end)
mp.add_forced_key_binding("Shift+PGDWN", "mark-back600", function() rel_seek(-600) end)
mp.add_forced_key_binding("Shift+PGUP", "mark-fwd600", function() rel_seek(600) end)
mp.add_forced_key_binding(",", "mark-frame-back", function() mp.commandv("frame-back-step") end)
mp.add_forced_key_binding(".", "mark-frame-fwd", function() mp.commandv("frame-step") end)
mp.add_forced_key_binding("h", "toggle-help", toggle_help)
mp.add_forced_key_binding("q", "mark-quit", function() mp.commandv("quit") end)

write_marks()
show_status()
LUAEOF

    echo "--- Marking cut points in mpv ---"
    echo "  i marks region start   o marks region end   c clears pending"
    echo "  d deletes the last completed pair   g/G rechecks the pending mark"
    if [[ -n "$CANDIDATES_FILE_ARG" ]]; then
        echo "  PgUp/PgDn jumps to the next/previous known candidate from --candidates"
    fi
    echo "  Navigate with arrows, Shift+PgDn/PgUp, and ,/.; mark as many regions as needed,"
    echo "  then quit (q) when done."

    # --candidates, when given, decides the initial position itself (first
    # candidate's start, minus --candidate-lead) and takes priority over
    # --seek-hint -- computed here in bash (not Lua) so it can reuse the
    # same mpv --start= flag the plain --seek-hint path already relies on,
    # rather than seeking from script code before the file has loaded.
    EFFECTIVE_START="$SEEK_HINT"
    if [[ -n "$CANDIDATES_FILE_ARG" ]]; then
        _first_cand_start=$(awk 'NF>=2 { print $1; exit }' "$CANDIDATES_FILE_ARG")
        if [[ -n "$_first_cand_start" ]]; then
            EFFECTIVE_START=$(awk -v s="$_first_cand_start" -v g="$CANDIDATE_LEAD" \
                'BEGIN { v = s - g; if (v < 0) v = 0; printf "%.3f", v }')
            echo "  Starting at candidate 1 of --candidates (${CANDIDATE_LEAD}s lead):" \
                 "$(seconds_to_hms "$EFFECTIVE_START")"
        fi
    elif [[ -n "$SEEK_HINT" ]]; then
        echo "  Starting at --seek-hint: $SEEK_HINT"
    fi
    echo ""

    export DVD_REMOVE_SEGMENT_MARKS_FILE="$MARKS_FILE"
    export DVD_REMOVE_SEGMENT_CANDIDATES_FILE="$CANDIDATES_FILE_ARG"
    export DVD_REMOVE_SEGMENT_CANDIDATE_LEAD="$CANDIDATE_LEAD"
    if [[ -n "$EFFECTIVE_START" ]]; then
        mpv --script="$LUA_SCRIPT" --start="$EFFECTIVE_START" \
            --no-input-default-bindings --osc=no --input-conf=/dev/null "$INPUT_VIDEO"
    else
        mpv --script="$LUA_SCRIPT" --no-input-default-bindings \
            --osc=no --input-conf=/dev/null "$INPUT_VIDEO"
    fi
    unset DVD_REMOVE_SEGMENT_MARKS_FILE DVD_REMOVE_SEGMENT_CANDIDATES_FILE \
          DVD_REMOVE_SEGMENT_CANDIDATE_LEAD

    if [[ -f "$MARKS_FILE" ]]; then
        while read -r _ms _me; do
            [[ -z "$_ms" ]] && continue
            CUT_STARTS+=("$_ms")
            CUT_ENDS+=("$_me")
        done < "$MARKS_FILE"
    fi
    rm -f "$LUA_SCRIPT" "$MARKS_FILE"
    LUA_SCRIPT=""; MARKS_FILE=""

    if [[ ${#CUT_STARTS[@]} -eq 0 ]]; then
        echo ""
        echo "[INFO] No regions were marked -- exiting without making any"
        echo "       changes."
        exit 0
    fi
    echo ""
    echo "  Marked ${#CUT_STARTS[@]} region(s):"
    for _i in "${!CUT_STARTS[@]}"; do
        echo "    $((_i+1)): $(seconds_to_hms "${CUT_STARTS[$_i]}") -" \
             "$(seconds_to_hms "${CUT_ENDS[$_i]}")"
    done
    echo ""

    # Saved to a real, persistent file (not a mktemp one cleanup() would
    # remove) immediately, before any cutting starts -- marking an mpv
    # session is real, time-consuming work, and a later failure should
    # never cost having to re-mark from scratch. Named after INPUT_VIDEO
    # since OUTPUT_FILE's default isn't decided until after this point
    # (-o may not be given).
    SAVED_MARKS_FILE="${INPUT_VIDEO%.*}_marks.txt"
    {
        for _i in "${!CUT_STARTS[@]}"; do
            echo "${CUT_STARTS[$_i]} ${CUT_ENDS[$_i]}"
        done
    } > "$SAVED_MARKS_FILE"
    echo "  Marks saved to: $SAVED_MARKS_FILE"
    echo ""
fi

# Parse/validate every cut_start/cut_end pair as either HH:MM:SS(.mmm) or
# plain seconds, confirm start < end within each pair, and confirm pairs
# are in increasing, non-overlapping order (each pair's end before the
# next pair's start). Done in Python for robust parsing rather than
# fragile shell/awk timestamp arithmetic.
CUT_SECONDS=$(python3 - "${CUT_STARTS[@]}" -- "${CUT_ENDS[@]}" << 'PYEOF'
import sys

def parse(raw):
    raw = raw.strip()
    if ":" in raw:
        parts = raw.split(":")
        if len(parts) != 3:
            return None
        try:
            h, m, s = int(parts[0]), int(parts[1]), float(parts[2])
        except ValueError:
            return None
        return h * 3600 + m * 60 + s
    try:
        return float(raw)
    except ValueError:
        return None

args = sys.argv[1:]
sep = args.index("--")
start_strs = args[:sep]
end_strs = args[sep + 1:]

pairs = []
for start_raw, end_raw in zip(start_strs, end_strs):
    start = parse(start_raw)
    end = parse(end_raw)
    if start is None:
        print(f"ERROR:Could not parse cut_start: {start_raw!r}")
        sys.exit(1)
    if end is None:
        print(f"ERROR:Could not parse cut_end: {end_raw!r}")
        sys.exit(1)
    if start < 0:
        print("ERROR:cut_start must not be negative")
        sys.exit(1)
    if end <= start:
        print(f"ERROR:cut_end ({end}s) must be after cut_start ({start}s)")
        sys.exit(1)
    pairs.append((start, end))

for i in range(1, len(pairs)):
    if pairs[i][0] < pairs[i - 1][1]:
        print(f"ERROR:Pair {i+1} (start {pairs[i][0]}s) overlaps or precedes "
              f"pair {i} (end {pairs[i-1][1]}s) -- pairs must be given in "
              f"increasing, non-overlapping order")
        sys.exit(1)

print(" ".join(f"{s:.6f},{e:.6f}" for s, e in pairs))
PYEOF
) || true
if [[ "$CUT_SECONDS" == ERROR:* ]]; then
    echo "[ERROR] ${CUT_SECONDS#ERROR:}"
    exit 1
fi
CUT_START_SECS=()
CUT_END_SECS=()
for _pair in $CUT_SECONDS; do
    CUT_START_SECS+=("${_pair%,*}")
    CUT_END_SECS+=("${_pair#*,}")
done
NUM_CUTS=${#CUT_START_SECS[@]}
TOTAL_REQUESTED_REMOVED=$(awk -v starts_list="${CUT_START_SECS[*]}" \
    -v ends_list="${CUT_END_SECS[*]}" -v num_cuts="${NUM_CUTS}" 'BEGIN {
    total = 0
    split(starts_list, starts, " ")
    split(ends_list, ends, " ")
    for (i = 1; i <= num_cuts; i++) total += ends[i] - starts[i]
    printf "%.3f", total
}')

INPUT_STEM="${INPUT_VIDEO%.*}"
INPUT_EXT="${INPUT_VIDEO##*.}"
if [[ -z "$OUTPUT_FILE" ]]; then
    OUTPUT_FILE="${INPUT_STEM}_fixed.${INPUT_EXT}"
fi
if [[ "$OUTPUT_FILE" == "$INPUT_VIDEO" ]]; then
    echo "[ERROR] Output would overwrite the input.  Use -o to choose a"
    echo "        different path; the original is never modified in place."
    exit 1
fi
if [[ -f "$OUTPUT_FILE" ]]; then
    read -p "  $OUTPUT_FILE already exists. Overwrite? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        exit 0
    fi
fi

echo "--- Plan ---"
echo "  Input         : $INPUT_VIDEO"
echo "  Removing      : ${NUM_CUTS} region(s), ${TOTAL_REQUESTED_REMOVED}s total requested"
for _i in "${!CUT_START_SECS[@]}"; do
    echo "    $((_i+1)): $(seconds_to_hms "${CUT_START_SECS[$_i]}")s -" \
         "$(seconds_to_hms "${CUT_END_SECS[$_i]}")s"
done
echo "  Output        : $OUTPUT_FILE"
echo "  Encode        : libx264 crf=$CRF preset=$PRESET, aac audio" \
     "(applies to every cut and the final join)"
echo "  FFmpeg threads: $THREADS (decode and encode)"
echo ""

# ==============================================================================
# Disk space check -- kept segments and the final output briefly coexist
# (kept segments are deleted only after the join succeeds), so the working
# directory needs roughly the input size again at any single point in time.
# Re-encoded segments are typically similar in size to an equivalent slice
# of the input at the same CRF, so this is an approximation, not exact.
# ==============================================================================
INPUT_BYTES=$(du -b "$INPUT_VIDEO" 2>/dev/null | cut -f1 || echo 0)
AVAIL_BYTES=$(df --output=avail -B1 "$(dirname "$OUTPUT_FILE")" 2>/dev/null \
    | tail -1 | tr -d ' ' || echo 0)
if [[ "$AVAIL_BYTES" -gt 0 && "$INPUT_BYTES" -gt 0 ]]; then
    NEED_BYTES=$(awk -v bytes="$INPUT_BYTES" 'BEGIN { printf "%.0f", bytes * 2 }')
    NEED_GB=$(awk -v need_bytes="$NEED_BYTES" 'BEGIN { printf "%.1f", need_bytes / 1073741824 }')
    AVAIL_GB=$(awk -v bytes="$AVAIL_BYTES" 'BEGIN { printf "%.1f", bytes / 1073741824 }')
    if [[ "$AVAIL_BYTES" -lt "$NEED_BYTES" ]]; then
        echo "[ERROR] Insufficient disk space."
        echo "        Estimated needed: ~${NEED_GB}GB  |  Available: ${AVAIL_GB}GB"
        exit 1
    fi
fi

# ==============================================================================
# Cut every kept segment (everything outside all the marked regions). Every
# cut RE-ENCODES (libx264/aac, matching trim.sh) rather than stream-copying
# -- confirmed directly that this makes cut points frame-accurate (within
# a single frame interval of the request), unlike a stream copy, which can
# only start a segment on a keyframe. With N cut pairs there are N+1 kept
# segments: before pair 1, between each consecutive pair, and after the
# last pair. Each removed region itself is also cut, purely to measure its
# real duration -- it is not part of the output.
# ==============================================================================
REMOVED_SEG_FILES=()

cut_clip() {
    # $1: seek start (seconds, or "" for the very start of the file)
    # $2: duration (seconds, or "" to run to the end of the file)
    # $3: output path
    # Shared by every per-segment cut below so the encode parameters can
    # only drift out of sync with each other by editing one place.
    local start="$1" dur="$2" out="$3"
    local args=(-y)
    [[ -n "$start" ]] && args+=(-ss "$start")
    args+=(-threads "$THREADS")
    args+=(-i "$INPUT_VIDEO")
    [[ -n "$dur" ]] && args+=(-t "$dur")
    # Each independently encoded kept segment must begin at timestamp zero;
    # otherwise CFR encoding can synthesize lead frames before concat.
    args+=(-vf setpts=PTS-STARTPTS -af asetpts=PTS-STARTPTS)
    args+=(-c:v libx264 -threads "$THREADS" -crf "$CRF" -preset "$PRESET" -c:a aac "$out")
    ffmpeg "${args[@]}"
}

for ((i = 0; i < NUM_CUTS; i++)); do
    KEPT_START_SEC="0"
    [[ $i -gt 0 ]] && KEPT_START_SEC="${CUT_END_SECS[$((i-1))]}"
    KEPT_END_SEC="${CUT_START_SECS[$i]}"
    KEPT_DUR_SEC=$(awk -v kept_end_sec="$KEPT_END_SEC" -v kept_start_sec="$KEPT_START_SEC" 'BEGIN { printf "%.6f", kept_end_sec - kept_start_sec }')

    # A cut starting at 0, or two cuts that meet, leaves nothing to keep here.
    # Encoding it anyway produced a stream-less file, and the concat filter
    # then failed with "matches no streams" -- after every other segment had
    # already been encoded. Skip it: there is no content in a zero-length span.
    if awk -v kept_dur_sec="$KEPT_DUR_SEC" 'BEGIN { exit !(kept_dur_sec <= 0.000001) }'; then
        echo "--- Kept segment $((i+1))/$((NUM_CUTS+1)) is empty" \
             "(${KEPT_START_SEC}s - ${KEPT_END_SEC}s) -- nothing to keep, skipping ---"
        echo ""
        continue
    fi

    SEG_FILE=$(mktemp "$(dirname "$OUTPUT_FILE")/.dvd_remove_segment_K${i}_XXXXXX.mp4")
    KEPT_SEGS+=("$SEG_FILE")

    echo "--- Cutting kept segment $((i+1))/$((NUM_CUTS+1))" \
         "(${KEPT_START_SEC}s - ${KEPT_END_SEC}s) ---"
    FFMPEG_LOG=$(mktemp /tmp/dvd_remove_segment_ffmpeg_XXXXXX.log)
    if [[ $i -eq 0 ]]; then
        cut_clip "" "$KEPT_END_SEC" "$SEG_FILE" 2>&1 | tee "$FFMPEG_LOG"
    else
        cut_clip "$KEPT_START_SEC" "$KEPT_DUR_SEC" "$SEG_FILE" 2>&1 | tee "$FFMPEG_LOG"
    fi
    check_for_source_corruption "$FFMPEG_LOG"
    if [[ "$CORRUPTION_HIT" == true ]]; then
        echo ""
        echo "[ERROR] ffmpeg reported timestamp/decode issues while cutting"
        echo "        kept segment $((i+1)) -- this script expects a source"
        echo "        already known to be clean outside the marked regions"
        echo "        (e.g. a dvd_rescue_encode.sh scan copy). A hit here"
        echo "        means either a cut point is still inside (or too close"
        echo "        to) a bad region, or there is an UNMARKED bad region"
        echo "        this script was never told about."
        if [[ -n "$CORRUPTION_TIMESTAMP" ]]; then
            # This segment's own ffmpeg run resets its timeline to 0 at
            # KEPT_START_SEC.
            SEG_REL_SEC=$(hms_to_seconds "$CORRUPTION_TIMESTAMP")
            ORIG_POS_SEC=$(awk -v kept_start_sec="$KEPT_START_SEC" -v seg_rel_sec="$SEG_REL_SEC" 'BEGIN { printf "%.3f", kept_start_sec + seg_rel_sec }')
            ORIG_POS_HMS=$(seconds_to_hms "$ORIG_POS_SEC")
            echo "        Approximate position: ${ORIG_POS_HMS} in the" \
                 "original source (kept segment $((i+1)))"
        fi
        echo "        Re-scan with dvd_rescue_encode.sh, or widen the"
        echo "        relevant cut_start/cut_end, before retrying."
        SAVED_LOG="${OUTPUT_FILE%.*}_cut_failure.log"
        cp -f "$FFMPEG_LOG" "$SAVED_LOG"
        echo "        Full ffmpeg log: $SAVED_LOG"
        rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
        exit 1
    fi
    rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
    echo ""

    echo "--- Cutting removed region $((i+1)) itself, to measure it" \
         "(${CUT_START_SECS[$i]}s - ${CUT_END_SECS[$i]}s) ---"
    REQUESTED_REMOVED_I=$(awk -v cut_end="${CUT_END_SECS[$i]}" \
        -v cut_start="${CUT_START_SECS[$i]}" \
        'BEGIN { printf "%.6f", cut_end - cut_start }')
    REMOVED_FILE=$(mktemp "$(dirname "$OUTPUT_FILE")/.dvd_remove_segment_R${i}_XXXXXX.mp4")
    REMOVED_SEG_FILES+=("$REMOVED_FILE")
    FFMPEG_LOG=$(mktemp /tmp/dvd_remove_segment_ffmpeg_XXXXXX.log)
    cut_clip "${CUT_START_SECS[$i]}" "$REQUESTED_REMOVED_I" "$REMOVED_FILE" \
        2>&1 | tee "$FFMPEG_LOG"
    rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
    echo ""
done

# Final kept segment: from the last cut's end to the end of the file.
LAST_CUT_END_SEC="${CUT_END_SECS[$((NUM_CUTS-1))]}"
# Same case at the other end: a final cut running to (or past) the end of the
# source leaves no trailing content.
SRC_DUR_SEC=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$INPUT_VIDEO" 2>/dev/null) || true
# An unreadable source duration is not a zero-length source. Treated as 0 --
# which is what `${SRC_DUR_SEC:-0}` did for an empty value, and what `awk -v`
# now also does for "N/A" -- FINAL_KEPT_DUR comes out negative, the branch
# below decides the trailing span is empty, and the content after the last cut
# is DROPPED from the output while the operator is told it was empty. That is
# a content decision made on no information, so it refuses instead.
if ! is_seconds "$SRC_DUR_SEC"; then
    echo ""
    echo "[ERROR] Could not read the source duration, so whether any content"
    echo "        follows the last cut end (${LAST_CUT_END_SEC}s) cannot be"
    echo "        determined. Refusing rather than silently dropping a trailing"
    echo "        segment. Check the source with:"
    echo "        ffprobe -v error -show_format \"$INPUT_VIDEO\""
    exit 1
fi
FINAL_KEPT_DUR=$(awk -v src_dur_sec="$SRC_DUR_SEC" -v last_cut_end_sec="$LAST_CUT_END_SEC" 'BEGIN { printf "%.6f", src_dur_sec - last_cut_end_sec }')
if awk -v final_kept_dur="$FINAL_KEPT_DUR" 'BEGIN { exit !(final_kept_dur <= 0.000001) }'; then
    echo "--- Final kept segment is empty (${LAST_CUT_END_SEC}s onward)" \
         "-- nothing to keep, skipping ---"
    echo ""
    SKIP_FINAL_KEPT=true
else
    SKIP_FINAL_KEPT=false
fi

if ! $SKIP_FINAL_KEPT; then
SEG_FILE=$(mktemp "$(dirname "$OUTPUT_FILE")/.dvd_remove_segment_K${NUM_CUTS}_XXXXXX.mp4")
KEPT_SEGS+=("$SEG_FILE")
echo "--- Cutting kept segment $((NUM_CUTS+1))/$((NUM_CUTS+1))" \
     "(${LAST_CUT_END_SEC}s onward) ---"
FFMPEG_LOG=$(mktemp /tmp/dvd_remove_segment_ffmpeg_XXXXXX.log)
cut_clip "$LAST_CUT_END_SEC" "" "$SEG_FILE" 2>&1 | tee "$FFMPEG_LOG"
check_for_source_corruption "$FFMPEG_LOG"
if [[ "$CORRUPTION_HIT" == true ]]; then
    echo ""
    echo "[ERROR] ffmpeg reported timestamp/decode issues while cutting"
    echo "        the final kept segment -- this script expects a source"
    echo "        already known to be clean outside the marked regions"
    echo "        (e.g. a dvd_rescue_encode.sh scan copy). A hit here"
    echo "        means either the last cut_end is still inside (or too"
    echo "        close to) a bad region, or there is an UNMARKED bad"
    echo "        region this script was never told about."
    if [[ -n "$CORRUPTION_TIMESTAMP" ]]; then
        SEG_REL_SEC=$(hms_to_seconds "$CORRUPTION_TIMESTAMP")
        ORIG_POS_SEC=$(awk -v last_cut_end_sec="$LAST_CUT_END_SEC" -v seg_rel_sec="$SEG_REL_SEC" 'BEGIN { printf "%.3f", last_cut_end_sec + seg_rel_sec }')
        ORIG_POS_HMS=$(seconds_to_hms "$ORIG_POS_SEC")
        echo "        Approximate position: ${ORIG_POS_HMS} in the original" \
             "source (final kept segment)"
    fi
    echo "        Re-scan with dvd_rescue_encode.sh, or widen the"
    echo "        relevant cut_start/cut_end, before retrying."
    SAVED_LOG="${OUTPUT_FILE%.*}_cut_failure.log"
    cp -f "$FFMPEG_LOG" "$SAVED_LOG"
    echo "        Full ffmpeg log: $SAVED_LOG"
    rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
    exit 1
fi
rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
fi   # SKIP_FINAL_KEPT

# Everything cannot be removed: with no kept segment there is no output.
if ((${#KEPT_SEGS[@]} == 0)); then
    echo "[ERROR] The requested cuts remove the entire file; nothing would remain." >&2
    exit 2
fi

# ==============================================================================
# Measure each kept segment's duration. Every segment here is freshly
# re-encoded (never stream-copied), so ffprobe's container-level duration
# metadata is reliable -- confirmed directly: a re-encoded clip's
# format=duration matched its real frame count exactly in testing, unlike
# the multi-VOB MPEG-PS case this script does not support.
# ==============================================================================
# A duration ffprobe cannot read is an ABSENCE, not a zero. ffprobe exits 0
# while printing nothing, or "N/A", for such a file, so the old `|| echo 0`
# never fired and the absence reached the arithmetic below as an empty string.
# While values were interpolated into the awk program text that was at least
# loud -- it made the program malformed. Passing them with `awk -v` turned the
# same absence into a strnum worth 0, which is silent and plausible: two
# unreadable durations agree with each other, and the duration check would
# have reported [OK] having compared nothing with nothing.
#
# So an unusable duration is returned as the empty string, and every caller
# that verifies or sizes something takes its documented unavailable path
# instead. dvd_extract.sh's check_vob_bitrate_sanity is the model: no usable
# duration there is an explicitly inconclusive result, not a numeric zero.
get_duration() {
    local d
    d=$(ffprobe -v error -show_entries format=duration \
        -of default=nokey=1:noprint_wrappers=1 "$1" 2>/dev/null) || true
    if is_seconds "$d"; then printf '%s\n' "$d"; fi
    return 0
}

# Tracked separately, because an unreadable KEPT duration and an unreadable
# REMOVED duration invalidate different conclusions. Lumping them together
# would have reported the output's duration as unverifiable because a segment
# that was thrown away could not be measured.
KEPT_DURS_COMPLETE=true
REMOVED_DURS_COMPLETE=true
KEPT_SEG_DURS=()
for seg in "${KEPT_SEGS[@]}"; do
    _seg_dur=$(get_duration "$seg")
    [[ -n "$_seg_dur" ]] || { KEPT_DURS_COMPLETE=false; _seg_dur=0; }
    KEPT_SEG_DURS+=("$_seg_dur")
done
ACTUAL_REMOVED=$(awk "BEGIN { printf \"%.3f\", 0 }")
for removed_file in "${REMOVED_SEG_FILES[@]}"; do
    _dur=$(get_duration "$removed_file")
    [[ -n "$_dur" ]] || { REMOVED_DURS_COMPLETE=false; _dur=0; }
    ACTUAL_REMOVED=$(awk -v actual_removed="$ACTUAL_REMOVED" -v _dur="$_dur" 'BEGIN { printf "%.3f", actual_removed + _dur }')
    rm -f "$removed_file"
done
REMOVED_SEG_FILES=()
NEW_DURATION=$(awk -v durs_list="${KEPT_SEG_DURS[*]}" \
    -v num_segs="${#KEPT_SEG_DURS[@]}" 'BEGIN {
    total = 0
    split(durs_list, d, " ")
    for (i = 1; i <= num_segs; i++) total += d[i]
    printf "%.3f", total
}')

# A cut_end just short of the true end of the file shows up here as a
# near-empty final kept segment. Indexed from the end rather than by
# $NUM_CUTS: an empty span is now skipped rather than encoded, so there is no
# longer one kept segment per cut. Skipped entirely when the trailing span was
# empty and deliberately dropped above -- that is the handled case, not this one.
LAST_KEPT_DUR="${KEPT_SEG_DURS[-1]}"
# An unreadable segment duration reaches this test as 0, which looks exactly
# like a genuinely empty trailing segment -- and the refusal below then blames
# the cut position for something that is really a measurement failure. Say
# which it actually is.
if ! $SKIP_FINAL_KEPT && [[ "$KEPT_DURS_COMPLETE" != true ]]; then
    echo ""
    echo "[ERROR] Could not read the duration of at least one kept segment."
    echo "        Whether the segment after the last cut holds content cannot"
    echo "        be determined, and the delivered duration could not be"
    echo "        verified either. Refusing rather than guessing at zero."
    exit 1
fi
if ! $SKIP_FINAL_KEPT && awk -v last_kept_dur="$LAST_KEPT_DUR" 'BEGIN { exit !(last_kept_dur < 0.5) }'; then
    echo ""
    echo "[ERROR] Segment after the last cut is empty (${LAST_KEPT_DUR}s) --"
    echo "        the last cut_end (${LAST_CUT_END_SEC}s) appears to be at"
    echo "        or past the end of the source. Nothing would remain after"
    echo "        that cut."
    exit 1
fi

# ==============================================================================
# Join -- ffmpeg's concat FILTER (re-encoding across each join), the exact
# approach already confirmed working by hand in trim.sh on a real
# damaged-DVD scan copy. NOT the byte-level `cat` method (confirmed broken
# for MP4: each segment is an independent container with its own moov atom,
# so concatenating raw bytes does not produce a valid single file) and NOT
# the concat DEMUXER (stream-copy based, untested here).
# ==============================================================================
echo ""
echo "--- Joining segments ---"
CONCAT_INPUTS=()
CONCAT_FILTER_INPUTS=""
for seg in "${KEPT_SEGS[@]}"; do
    CONCAT_INPUTS+=(-threads "$THREADS" -i "$seg")
done
# Video and audio are concatenated in SEPARATE chains, not one combined
# concat=v=1:a=1. The segments are cut by time, so each one's audio ends
# wherever the codec's framing puts it rather than on the video frame
# boundary; a combined concat reconciles that mismatch by REPEATING a video
# frame at the junction. Measured with per-frame markers: three kept pieces
# through a combined concat produced 43 frames for a 42-frame result, the
# third piece's first frame appearing twice, deterministically. Separate
# chains produce exactly 42, and emit the same number of audio samples as the
# combined form did -- the fix costs nothing on the audio side, it only stops
# the audio's raggedness from displacing video frames.
CONCAT_AUDIO_INPUTS=""
for ((_i = 0; _i < ${#KEPT_SEGS[@]}; _i++)); do
    CONCAT_FILTER_INPUTS+="[${_i}:v:0]"
    CONCAT_AUDIO_INPUTS+="[${_i}:a:0]"
done
ffmpeg -y "${CONCAT_INPUTS[@]}" \
    -filter_complex "${CONCAT_FILTER_INPUTS}concat=n=${#KEPT_SEGS[@]}:v=1:a=0[v];${CONCAT_AUDIO_INPUTS}concat=n=${#KEPT_SEGS[@]}:v=0:a=1[a]" \
    -map "[v]" -map "[a]" \
    -c:v libx264 -threads "$THREADS" -crf "$CRF" -preset "$PRESET" -c:a aac \
    "$OUTPUT_FILE"
for seg in "${KEPT_SEGS[@]}"; do
    rm -f "$seg"
done
KEPT_SEGS=()

# Corruption check -- a SEPARATE, genuine decode-and-discard pass over the
# finished output, since the join above could in principle still produce
# a file that decodes badly even though no error was printed during the
# encode itself.
echo ""
echo "--- Verifying decoded content is clean ---"
FFMPEG_LOG=$(mktemp /tmp/dvd_remove_segment_ffmpeg_XXXXXX.log)
ffmpeg -threads "$THREADS" -i "$OUTPUT_FILE" -f null - 2>&1 | tee "$FFMPEG_LOG" | tail -5
check_for_source_corruption "$FFMPEG_LOG"
if [[ "$CORRUPTION_HIT" == true ]]; then
    echo ""
    echo "[ERROR] ffmpeg reported timestamp/decode issues in the finished,"
    echo "        rejoined output -- every individual cut looked clean on"
    echo "        its own, so this means the JOIN itself introduced a"
    echo "        problem at one of the seams. This output is NOT usable"
    echo "        as-is."
    if [[ -n "$CORRUPTION_TIMESTAMP" ]]; then
        JOINED_POS_SEC=$(hms_to_seconds "$CORRUPTION_TIMESTAMP")
        # The output file's own timeline is the kept segments end-to-end,
        # in order. Walk cumulative kept-segment durations to find which
        # segment the joined-timeline position falls in, then map back to
        # the original source: segment 0 maps 1:1; every later segment K
        # maps by subtracting the cumulative duration of segments before
        # it and adding that segment's own start point in the original
        # source (the previous cut pair's end, or 0 for segment 0).
        SEG_IDX=0
        CUM_DUR=0
        for ((_k = 0; _k <= NUM_CUTS; _k++)); do
            _this_dur="${KEPT_SEG_DURS[$_k]}"
            if awk -v joined_pos_sec="$JOINED_POS_SEC" -v cum_dur="$CUM_DUR" -v _this_dur="$_this_dur" -v _k="$_k" -v num_cuts="$NUM_CUTS" 'BEGIN { exit !(joined_pos_sec < cum_dur + _this_dur || _k == num_cuts) }'; then
                SEG_IDX=$_k
                break
            fi
            CUM_DUR=$(awk -v cum_dur="$CUM_DUR" -v _this_dur="$_this_dur" 'BEGIN { printf "%.6f", cum_dur + _this_dur }')
        done
        SEG_ORIG_START="0"
        [[ $SEG_IDX -gt 0 ]] && SEG_ORIG_START="${CUT_END_SECS[$((SEG_IDX-1))]}"
        ORIG_POS_SEC=$(awk -v joined_pos_sec="$JOINED_POS_SEC" -v cum_dur="$CUM_DUR" -v seg_orig_start="$SEG_ORIG_START" 'BEGIN { printf "%.3f", \
            joined_pos_sec - cum_dur + seg_orig_start }')
        ORIG_POS_HMS=$(seconds_to_hms "$ORIG_POS_SEC")
        echo "        Approximate position: ${ORIG_POS_HMS} in the original" \
             "source (kept segment $((SEG_IDX+1)) of $((NUM_CUTS+1)))"
    fi
    SAVED_LOG="${OUTPUT_FILE%.*}_join_failure.log"
    cp -f "$FFMPEG_LOG" "$SAVED_LOG"
    echo "        Full ffmpeg log: $SAVED_LOG"
    rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""
    rm -f "$OUTPUT_FILE"
    exit 1
fi
rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""

# ==============================================================================
# Duration sanity check -- direct confirmation that the delivered output
# has the expected duration, rather than just assuming the join worked.
# ==============================================================================
EXPECTED_DURATION="$NEW_DURATION"
OUTPUT_DURATION=$(get_duration "$OUTPUT_FILE")
DURATION_OK=true
# Three states, not two. "Could not check" must never be delivered as a pass:
# with an unreadable duration on either side the comparison has no content,
# and 0 - 0 is within tolerance.
DURATION_VERIFIED=true
if [[ "$KEPT_DURS_COMPLETE" != true || -z "$OUTPUT_DURATION" ]]; then
    DURATION_VERIFIED=false
    DURATION_DELTA="unavailable"
else
    DURATION_DELTA=$(awk -v got="$OUTPUT_DURATION" -v want="$EXPECTED_DURATION" \
        'BEGIN { printf "%.3f", got - want }')
    if awk -v duration_delta="$DURATION_DELTA" 'BEGIN { exit !(duration_delta > 2 || duration_delta < -2) }'; then
        DURATION_OK=false
    fi
fi
echo ""
echo "--- Confirming output duration ---"
echo "  Expected (sum of all kept segments, measured independently): ${EXPECTED_DURATION}s"
echo "  Delivered file's actual duration:                            ${OUTPUT_DURATION:-unavailable}"
if [[ "$DURATION_VERIFIED" != true ]]; then
    echo "  [----] Duration could NOT be verified: at least one segment, or the"
    echo "         delivered file itself, reported no usable duration. This is"
    echo "         not a pass -- nothing was actually compared."
elif [[ "$DURATION_OK" == true ]]; then
    echo "  [OK]"
else
    echo "  [WARN] Off by ${DURATION_DELTA}s -- more than expected from a" \
         "frame-accurate re-encode. Investigate before trusting this output."
fi

# ==============================================================================
# Integrity hash
# ==============================================================================
FINAL_HASH=""
if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo ""
    echo "--- Integrity verification (XXH64) ---"
    FINAL_HASH=$(xxhsum -H3 "$OUTPUT_FILE" 2>/dev/null | awk '{print $NF}' || echo "")
    [[ -n "$FINAL_HASH" ]] && echo "  XXH64: $FINAL_HASH  $OUTPUT_FILE"
fi
FINAL_SIZE_H=$(du -h "$OUTPUT_FILE" 2>/dev/null | cut -f1 || echo "?")

# ==============================================================================
# Run log
# ==============================================================================
LOG_FILE="${OUTPUT_FILE%.*}_remove_segment.log"
RUN_DATE=$(date -u "+%Y-%m-%d %H:%M:%S UTC")
HOST=$(hostname -s 2>/dev/null || echo "unknown")
DELTA=$(awk -v actual_removed="$ACTUAL_REMOVED" -v total_requested_removed="$TOTAL_REQUESTED_REMOVED" 'BEGIN { printf "%.3f", actual_removed - total_requested_removed }')

{
    echo "=================================================="
    echo "  dvd_remove_segment.sh run log"
    echo "=================================================="
    if [[ "$DURATION_OK" == false ]]; then
        echo "  !!!! WARNING: REVIEW NEEDED -- SEE BELOW !!!!"
        echo "=================================================="
    fi
    echo "  Script version : $SCRIPT_VERSION"
    echo "  Run date       : $RUN_DATE"
    echo "  Host           : $HOST"
    echo "--------------------------------------------------"
    echo "  Input"
    echo "    File         : $INPUT_VIDEO"
    echo "--------------------------------------------------"
    echo "  Encode"
    echo "    CRF / preset : $CRF / $PRESET  (libx264 + aac, every cut and the join)"
    echo "--------------------------------------------------"
    echo "  Cut -- ${NUM_CUTS} region(s)"
    for _i in "${!CUT_START_SECS[@]}"; do
        echo "    $((_i+1)): $(seconds_to_hms "${CUT_START_SECS[$_i]}")s -" \
             "$(seconds_to_hms "${CUT_END_SECS[$_i]}")s"
    done
    echo "    Requested total: ${TOTAL_REQUESTED_REMOVED}s"
    echo "    Actual removed : ${ACTUAL_REMOVED}s  (delta from requested: ${DELTA}s)"
    echo "--------------------------------------------------"
    echo "  Output"
    echo "    File         : $OUTPUT_FILE"
    echo "    Duration     : ${NEW_DURATION}s"
    echo "    Size         : $FINAL_SIZE_H"
    if [[ -n "$FINAL_HASH" ]]; then
        echo "    XXH64        : $FINAL_HASH"
    fi
    if [[ "$DURATION_OK" == false ]]; then
        echo "--------------------------------------------------"
        echo "  !! Output duration (${OUTPUT_DURATION}s) does not match the"
        echo "     expected total (${EXPECTED_DURATION}s, delta ${DURATION_DELTA}s)."
        echo "     Verify directly:"
        echo "       ffmpeg -i $OUTPUT_FILE -f null - 2>&1 | tail -3"
    fi
    echo "=================================================="
} > "$LOG_FILE"

echo ""
echo "========================================="
echo "  Segment removal complete"
echo "========================================="
echo "  Output         : $OUTPUT_FILE  ($FINAL_SIZE_H)"
if [[ -n "$FINAL_HASH" ]]; then
    echo "  XXH64          : $FINAL_HASH"
fi
echo "  Requested removed (total) : ${TOTAL_REQUESTED_REMOVED}s"
echo "  Actual removed (total)     : ${ACTUAL_REMOVED}s"
if [[ "$REMOVED_DURS_COMPLETE" != true ]]; then
    echo "  [----] Removed-duration check could NOT run: a segment reported no"
    echo "         usable duration, so the total above is incomplete."
elif awk -v delta="$DELTA" 'BEGIN { exit !(delta > 0.5 || delta < -0.5) }'; then
    echo "  [WARN] Actual removed duration differs from requested by"
    echo "         ${DELTA}s -- more than expected from a frame-accurate"
    echo "         re-encode. Spot-check every join point before trusting this."
fi
echo "  Log                : $LOG_FILE"
echo ""

if [[ "$DURATION_OK" == false || "$DURATION_VERIFIED" != true ]]; then
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "  !!  WARNING: REVIEW NEEDED BEFORE USING THIS OUTPUT               !!"
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "    See the run log for details: $LOG_FILE"
    if [[ "$DURATION_VERIFIED" != true ]]; then
        echo "    Output duration could not be verified at all -- a duration was"
        echo "    unreadable, so no comparison was made. Check this manually."
    else
        echo "    Output duration did not match the expected total -- investigate"
        echo "    before trusting this result."
    fi
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
else
    echo "  No data-corruption signatures found on any cut or the rejoined"
    echo "  file (decode/timestamp errors, etc) -- every cut and the final"
    echo "  join were each verified clean as they happened; this script"
    echo "  exits immediately on any hit rather than delivering a result"
    echo "  with corruption still present."
    echo ""
    echo "  This does NOT confirm the bad content is actually gone -- that"
    echo "  check only catches damaged DATA, not unwanted-but-otherwise-valid"
    echo "  CONTENT still being present. Confirm visually before trusting this:"
    echo "    mpv $OUTPUT_FILE"
    echo "  Scrub across every new join point (${NUM_CUTS} of them) and"
    echo "  confirm each one cuts straight from good content to good"
    echo "  content, with nothing else in between."
    echo ""
    echo "  Once confirmed, retime chapters after EACH cut. In"
    echo "  edit_chapter_names.py, working from the first cut onward (later"
    echo "  shifts are cumulative -- apply them in order):"
    echo "    --goto <first chapter after the cut> --video $OUTPUT_FILE"
    echo "    > o"
    echo "    (Enter to accept the default range, then enter the negative"
    echo "    of that region's actual removed duration, from the run log)"
    echo ""
fi

# Reached only if every step above completed (success OR a detected-but-
# handled corruption/duration warning, both of which still produced a
# real, complete output file) -- NOT reached on any earlier exit 1 or
# unhandled error, which is exactly when cleanup() should preserve
# in-progress work instead of deleting it. See cleanup() above.
SCRIPT_SUCCEEDED=true

} # end main

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
