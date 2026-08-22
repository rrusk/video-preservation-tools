#!/bin/bash
# ==============================================================================
# Script Name: capture_tape.sh
# Version: 1.0.0
# Developed with a Sony Digital8 camcorder and tested with common Linux
# FireWire controllers. See README.md for model capabilities and limitations.
# ==============================================================================
# CONFIGURATION:
# CAPTURE_ROOT defaults below the common preservation root. The common root or
# capture directory may be a symlink to the actual storage location.
#
# To set up on a new machine:
#   ln -s /path/to/actual/storage ~/VideoPreservation
#
# Examples:
#   VIDEO_PRESERVATION_ROOT=/mnt/video-preservation
#
# Override at runtime with: -o /path/to/output
# Do NOT use relative paths (./captures) as dvgrab will fail to create files.
# ==============================================================================
#
# NOTE: The body is wrapped in main() so bash parses it as one unit before
# execution. The guarded call ends with exit $? so bash never resumes reading
# this file afterward; together these make mid-run edits harmless.
# ==============================================================================

{
VERSION="1.0.0"

# ==============================================================================
# Configuration
# Placed outside main() so they are visible to usage() help text at any point.
# ==============================================================================
# Default capture root.
PRESERVATION_ROOT="${VIDEO_PRESERVATION_ROOT:-${HOME}/VideoPreservation}"
CAPTURE_ROOT="${PRESERVATION_ROOT}/captures"

# How often to emit a progress line to the console and log during capture.
# This is used to bracket damaged-frame warnings with an approximate tape
# position, since Hi8 timecodes are garbage and cannot be used directly.
# Value is in seconds. At 29.97fps NTSC: 60s = ~1798 frames.
# Increase to reduce log verbosity; decrease for finer position resolution.
PROGRESS_INTERVAL_SEC=60

# ==============================================================================
# main() -- entire script body
# bash reads and parses this function completely before executing it, so any
# edits made to this file after the script starts are safely ignored.
# ==============================================================================
main() {
set -uo pipefail

# ==============================================================================
# Usage / Help
# ==============================================================================
usage() {
    local program=${0##*/}
    cat <<EOF
Usage:
  ${program} [OPTIONS] TAPE_ID [DESCRIPTION]

Description:
  Capture a native Digital8 or analog Video8/Hi8 tape over FireWire.
  With no arguments, show this help.

Arguments:
  TAPE_ID         Short, unique tape identifier.
  DESCRIPTION     Optional filename context.

Options:
  -o OUTPUT_DIR   Capture root (default: ${CAPTURE_ROOT}).
  -t hi8|dv       Tape type (default: hi8).
  -h, --help      Show this help and exit.
  -V, --version   Show the version and exit.

Examples:
  ${program} -t dv tape-07
  ${program} -t hi8 hi8-1998-2000 "Family tape"

Dependencies:
  dvgrab, ffprobe, bc, gawk, and stdbuf (coreutils)

See README.md for setup, workflows, output naming, and operational notes.
EOF
}

if (( $# == 0 )); then
    usage
    exit 0
fi
for argument in "$@"; do
    if [[ $argument == -h || $argument == --help ]]; then usage; exit 0; fi
    # Answered in the same scan as --help: getopts below never sees a long
    # option, and the scan runs before any dependency check.
    if [[ $argument == -V || $argument == --version ]]; then
        printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0
    fi
done

# ==============================================================================
# 1. Argument Parsing
# ==============================================================================
TAPE_TYPE="hi8"   # default; override with -t dv

while getopts ":o:t:h" opt; do
    case $opt in
        o)
            CAPTURE_ROOT="$OPTARG"
            ;;
        t)
            TAPE_TYPE="$OPTARG"
            if [[ "$TAPE_TYPE" != "hi8" && "$TAPE_TYPE" != "dv" ]]; then
                echo "[ERROR] -t must be 'hi8' or 'dv' (got: $TAPE_TYPE)"
                usage
                exit 1
            fi
            ;;
        h) usage; exit 0 ;;
        \?)
            echo "[ERROR] Unknown option: -$OPTARG"
            usage
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        :)
            echo "[ERROR] Option -$OPTARG requires an argument."
            usage
            exit 1
            ;;
    esac
done
shift $((OPTIND - 1))

if [ "$#" -lt 1 ]; then
    echo "[ERROR] TAPE_ID is required."
    usage
    exit 1
fi

TAPE_ID="$1"
EXTRA_DESC="${2:-}"

# Dependencies are checked once the arguments are read, so a mistyped option
# is reported as a usage error even where they are missing.
for cmd in dvgrab ffprobe bc gawk stdbuf; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required command not found: $cmd" >&2
        echo "        Install it and retry." >&2
        exit 1
    }
done

# ==============================================================================
# 2. Validate CAPTURE_ROOT
# ==============================================================================
if [ ! -e "$CAPTURE_ROOT" ]; then
    # Resolve the configured capture root before prompting, so the
    # message is useful whether it is a plain directory or a broken symlink.
    echo "[WARNING] CAPTURE_ROOT does not exist: $CAPTURE_ROOT"
    if [ -L "$CAPTURE_ROOT" ]; then
        echo "          This is a broken symlink. Fix it with:"
        echo "            ln -sf /path/to/actual/storage $CAPTURE_ROOT"
        exit 1
    fi
    read -r -p "          Create it now? (y/n): " _CREATE
    if [[ "$_CREATE" =~ ^[Yy]$ ]]; then
        mkdir -p "$CAPTURE_ROOT" || {
            echo "[ERROR] Failed to create: $CAPTURE_ROOT"
            exit 1
        }
        echo "[INFO] Created: $CAPTURE_ROOT"
        echo "       Consider making this a symlink to your actual storage:"
        echo "         rmdir $CAPTURE_ROOT"
        echo "         ln -s /path/to/actual/storage $CAPTURE_ROOT"
    else
        echo "Aborted. Create the directory or symlink and retry."
        exit 1
    fi
fi
if [ ! -d "$CAPTURE_ROOT" ]; then
    echo "[ERROR] CAPTURE_ROOT exists but is not a directory: $CAPTURE_ROOT"
    exit 1
fi
if [ ! -w "$CAPTURE_ROOT" ]; then
    echo "[ERROR] CAPTURE_ROOT is not writable: $CAPTURE_ROOT"
    _parent=$(dirname "$CAPTURE_ROOT")
    echo "        Check permissions with: ls -la \"$_parent\""
    exit 1
fi

# ==============================================================================
# 3. Configuration & Sanitization
# ==============================================================================
# Sanitize: printf avoids the trailing newline that echo appends, which tr
# was converting to a trailing underscore and causing double-underscore filenames.
SAFE_ID=$(printf '%s' "$TAPE_ID" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')
SAFE_DESC=$(printf '%s' "$EXTRA_DESC" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')

# Capture date disambiguates repeat captures of the same tape (e.g. after a head clog)
SESSION_DATE=$(date +%Y%m%d_%H%M)

# Build BASE_NAME, only including SAFE_DESC if it is non-empty
if [[ -n "$SAFE_DESC" ]]; then
    BASE_NAME="${SAFE_ID}_${SAFE_DESC}_${SESSION_DATE}"
else
    BASE_NAME="${SAFE_ID}_${SESSION_DATE}"
fi

OUTPUT_DIR="${CAPTURE_ROOT}/${BASE_NAME}"
LOG_FILE="${OUTPUT_DIR}/${BASE_NAME}.log"
DATE_REPORT="${OUTPUT_DIR}/${BASE_NAME}.dates.txt"

# ==============================================================================
# 4. Pre-flight: Directory Collision Check
# SESSION_DATE makes this unlikely, but protects against same-minute re-runs
# ==============================================================================
mkdir -p "$OUTPUT_DIR"
# find is more reliable than ls -A for non-empty check -- handles odd filenames
# and avoids word-splitting on the subshell output.
if [ "$(find "$OUTPUT_DIR" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    echo "[WARNING] Output directory is not empty: $OUTPUT_DIR"
    echo "          A previous capture may exist. Continuing will mix files."
    read -r -p "Continue anyway? (y/n): " CONTINUE
    if [[ ! "$CONTINUE" =~ ^[Yy]$ ]]; then
        echo "Aborted. Remove or rename $OUTPUT_DIR and retry."
        exit 2
    fi
fi

# ==============================================================================
# 5. Hardware Pre-Check
# ==============================================================================
if ! ls /dev/fw* &>/dev/null && ! ls /dev/raw1394 &>/dev/null; then
    echo "[ERROR] FireWire device node not found. Is the camcorder powered on and in VTR mode?"
    exit 1
fi


echo "========================================================="
echo "ARCHIVAL INGEST: $BASE_NAME  [capture_tape.sh 1.0.0]"
echo "Output:  $OUTPUT_DIR"
echo "---------------------------------------------------------"
echo "CHECKLIST:"
echo " - Tape rewound to start point?"
echo " - Destination drive has ~35GB free?"
echo "---------------------------------------------------------"
read -r -p "Begin automated playback and capture? (y/n): " PROCEED
if [[ ! "$PROCEED" =~ ^[Yy]$ ]]; then
    echo "Capture aborted by user."
    exit 2
fi

# Write session header to log now that the user has confirmed capture.
# The awk pipeline appends to this file via tee -a.
{
    echo "capture_tape.sh 1.0.0"
    echo "Session: $BASE_NAME"
    echo "Started: $(date)"
    echo "Tape type: $TAPE_TYPE"
    echo "---------------------------------------------------------"
} > "$LOG_FILE"

# ==============================================================================
# 6. Flag Configuration (Bash Array)
# ==============================================================================
if [[ "$TAPE_TYPE" == "dv" ]]; then
    # Digital8: --timestamp names each file using the filming date embedded
    # in the DV stream so files sort chronologically by when content was filmed.
    # --autosplit splits on timecode discontinuities, producing one file per
    # recording session. --size 0 is required to suppress dvgrab's default
    # 1GB size limit, which would otherwise split files mid-segment regardless
    # of timecode boundaries.
    FLAGS=(
        --format raw     # Raw DV stream -- seeks cleanly in VLC, trims
                         # instantly with dd, no AVI container overhead.
        --size 0         # Disable 1GB size-based splitting; let --autosplit
                         # handle splits on timecode discontinuities only
        --timestamp      # Name files using embedded DV recording date
        --autosplit      # Split on signal loss or timecode jumps
        --opendml        # Support files >4GB
        --showstatus
        # --noavc        # Uncomment if camera mechanical control hangs
    )
else
    # Hi8 analog: no valid internal timecodes, so use a single large file
    # named with the capture session date.
    FLAGS=(
        --format raw     # Raw DV stream -- seeks cleanly in VLC, trims
                         # instantly with dd, no AVI container overhead
        --size 0         # Single large file; no size-based splitting
        --autosplit      # Split ONLY on signal loss or timecode jumps
        --opendml        # Support files >4GB (essential for 120min tapes)
        --showstatus     # Emit continuous progress lines; filtered below to one
                         # per PROGRESS_INTERVAL_SEC so damaged-frame warnings
                         # can be bracketed by approximate tape position.
                         # Without this, dvgrab only prints a status line at the
                         # very end of capture (when --size 0 closes the file).
        # --noavc        # Uncomment if camera mechanical control hangs
    )
fi

echo "---------------------------------------------------------"
echo ">>> INITIALIZING DVGRAB..."
echo ">>> COMMANDING CAMERA TO PLAY..."
echo ">>> (If tape doesn't move in 5s, press PLAY on camera)."
echo ">>> Press Ctrl+C to stop. Then press STOP on the camera."
echo "---------------------------------------------------------"

# ==============================================================================
# 7. Execution & Logging
# ==============================================================================
# PROGRESS_INTERVAL_SEC converted to a frame count at NTSC 29.97fps.
# Integer arithmetic using exact NTSC ratio 1001/30000.
PROGRESS_FRAMES=$(( PROGRESS_INTERVAL_SEC * 2997 / 100 ))

# Output file prefix passed to dvgrab and awk.
# For Digital8: use only SAFE_ID so dvgrab appends the filming date directly,
# giving files like "dv_1997.08.03_14.23.11.dv" that sort by content date.
# The capture session date is preserved in OUTPUT_DIR for provenance.
# For Hi8: use the full BASE_NAME including session date.
if [[ "$TAPE_TYPE" == "dv" ]]; then
    OUTPUT_FILE_PREFIX="$OUTPUT_DIR/.in-progress-${SAFE_ID}_"
    echo "[MODE] Digital8 -- files named by filming date, split by segment."
else
    OUTPUT_FILE_PREFIX="$OUTPUT_DIR/.in-progress-${BASE_NAME}"
    echo "[MODE] Analog Hi8 -- single file, named by capture session date."
fi

# Seconds without frame progress before a stall warning is emitted.
# Overridable so the stall path can be exercised without a two-minute wait;
# a real capture never sets it, and the default is unchanged.
STALL_TIMEOUT_SEC=${STALL_TIMEOUT_SEC:-120}

# dvgrab --showstatus uses \r to overwrite the terminal line in place,
# producing a stream of \r-separated records with no \n between them.
# RS="\r" in awk BEGIN makes it correctly split on carriage returns
# before any rule runs -- split($0,...,"\r") failed because the entire
# stream arrived as one \n-terminated blob.
#
# IMPORTANT -- WHY WE SPLIT ON \n INSIDE EACH RECORD:
#   dvgrab occasionally emits a \n-terminated filename announcement
#   (e.g. when opening a new autosplit segment) mixed into its otherwise
#   \r-delimited status stream. This creates a single \r-record that
#   contains TWO logical lines joined by \n:
#
#     "/path/to/new_segment.dv":\n   123 frames timecode ... date ...
#
#   Applying record-level gsub and regex operations to the whole combined
#   blob can make the frame-count regex fail, causing
#   last_printed to never advance past the first segment and progress
#   output to silently stop for the remainder of the tape.
#
#   Split each \r-record on \n into sublines and process each subline
#   independently. The filename announcement and
#   the frame-count line are now handled as separate events. All other
#   behaviour (stall detection, bitrate, Hi8 timecode warning, damage
#   deduplication) remains record-oriented.
#
# Other features:
#   - Progress sampled every PROGRESS_INTERVAL_SEC with tape position
#   - Real-time bitrate summed across all segment files (autosplit-safe)
#   - Stall detection: warns if frame count unchanged for STALL_TIMEOUT_SEC
#   - Damage warnings and lifecycle messages pass through immediately
#
# stdbuf -oL forces line-buffering on dvgrab's stdout so \r-terminated
# records reach awk promptly rather than accumulating in a block buffer.
#
# || true ensures the script continues to the Audit even if dvgrab
# exits non-zero (normal on tape end).
stdbuf -oL dvgrab "${FLAGS[@]}" "$OUTPUT_FILE_PREFIX" 2>&1 \
| gawk -v interval="$PROGRESS_FRAMES" \
      -v outfile_prefix="$OUTPUT_FILE_PREFIX" \
      -v output_dir="$OUTPUT_DIR" \
      -v stall_sec="$STALL_TIMEOUT_SEC" \
      -v tape_type="$TAPE_TYPE" '
    BEGIN {
        RS = "\r"
        last_printed        = -1
        last_frame_seen     = -1
        last_progress_time  = systime()
        capture_start_time  = systime()
        hi8_valid_tc_warned = 0
        last_fname          = ""
        prev_segments_mib   = 0
        last_size_mib       = 0
        segment_start_time  = 0   # wall clock when current segment opened
        segment_start_mib   = 0   # prev_segments_mib at start of current segment
    }
    {
        # RS="\r" splits on carriage returns before any rule runs.
        # Each record may still contain \n-embedded sublines (see comment
        # above). Split the record into sublines and handle each one
        # independently so that filename announcements and frame-count
        # lines in the same record are both processed correctly.
        n = split($0, sublines, "\n")
        for (i = 1; i <= n; i++) {
            line = sublines[i]

            # Strip control characters (including BEL 0x07 that dvgrab
            # prefixes to damage warnings) and leading/trailing whitespace.
            gsub(/[\x00-\x1F]/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if (line == "") continue

            # Suppress the boilerplate explanation line that dvgrab emits
            # after every damage warning -- it adds no information.
            if (line == "This means that there were missing or invalid FireWire packets.") continue

            # ------------------------------------------------------------------
            # Critical lines: wrap errors and warnings in a visible banner.
            # Lifecycle messages (Capture Start/Stop, Autosplit) pass through
            # without a banner as they are informational, not alerts.
            # Deduplication uses a stable key with timecode/date stripped so
            # that BEL prefix differences and garbage timestamp variations
            # do not cause the same logical warning to appear multiple times.
            # ------------------------------------------------------------------
            # Match against the line WITHOUT the quoted output path. dvgrab
            # embeds the full output filename in its segment announcements, so
            # a tape whose ID or description contains one of these words -- and
            # "damaged", "missing", "invalid" and "error" are the natural names
            # for a problem tape -- made every announcement match here and never
            # reach segment detection or progress handling below. The result was
            # a silent loss of progress output and NEW SEGMENT announcements on
            # exactly the tapes that need them most.
            scan = line
            gsub(/"[^"]*"/, "", scan)
            if (scan ~ /(damaged|missing|invalid|[Ee]rror|Warning:|Autosplit|Capture Start|Capture Stop)/) {
                if (scan ~ /(damaged|missing|invalid|[Ee]rror|Warning:)/) {
                    key = line
                    gsub(/ timecode [^ ]+/, "", key)
                    gsub(/ date [0-9.]+[[:space:]]+[0-9:]+/, "", key)
                    if (!(key in warned)) {
                        warned[key] = 1
                        print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                        print "!!! " line
                        print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                        fflush()
                    }
                } else {
                    # Emit closing segment summary before Capture Stop message
                    if (tape_type == "dv" && line ~ /Capture Stop/ && last_fname != "") {
                        seg_elapsed = now - segment_start_time
                        # Size comes from stat on the just-closed file, not
                        # from the running progress counter. The counter is
                        # per-segment, but the last status record before a
                        # close need not be the one that was sampled, so only
                        # the file on disk gives this segment an exact size.
                        seg_path = output_dir "/" last_fname
                        seg_bytes = 0
                        cmd = "stat -c%s \"" seg_path "\" 2>/dev/null"
                        if ((cmd | getline seg_bytes) > 0 && seg_bytes > 0) {
                            seg_mib = sprintf("%.2f", seg_bytes / 1048576)
                            if (seg_elapsed > 0)
                                seg_mbps = sprintf("%.2f", (seg_bytes * 8) / seg_elapsed / 1000000)
                            else
                                seg_mbps = "N/A"
                        } else {
                            seg_mib = last_size_mib
                            seg_mbps = "N/A"
                        }
                        close(cmd)
                        print ">>> SEGMENT DONE: " last_fname " | " seg_mib " MiB | " seg_mbps " Mbps"
                        fflush()
                    }
                    print line; fflush()
                }
                continue
            }

            # ------------------------------------------------------------------
            # Detect when dvgrab opens a new file because --autosplit fired.
            # This runs in BOTH modes, but it does not mean the same thing in
            # each:
            #   dv  -- a split is an ordinary boundary between recordings on
            #          the tape, announced neutrally.
            #   hi8 -- an analog Video8/Hi8 tape has no timecode discontinuities
            #          to split on, so --autosplit can only fire on signal loss.
            #          Playback runs continuously and is never paused on
            #          purpose, so a split is a fault and is raised as one.
            # Either way the counter resets below are required: dvgrab restarts
            # both the frame count and the MiB total with the new file, and
            # without resetting the sampling state progress stops silently for
            # the whole of every segment after the first.
            # This check runs before the frame-count check so that a line
            # containing both a filename and a frame count (which dvgrab emits
            # on the very first frame of a new segment) correctly announces the
            # new file AND is then also processed for progress below.
            # ------------------------------------------------------------------
            if (line ~ /\.dv":/) {
                fname = line
                gsub(/.*\//, "", fname)
                gsub(/".*/, "", fname)
                if (fname != last_fname && fname != "") {
                    if (last_fname != "") {
                        # The previous segment file is now fully closed.
                        # Use stat on the exact filename for accurate final size,
                        # and wall-clock time since that segment opened for duration.
                        seg_elapsed = now - segment_start_time
                        # Size comes from stat on the just-closed file, not
                        # from the running progress counter. The counter is
                        # per-segment, but the last status record before a
                        # close need not be the one that was sampled, so only
                        # the file on disk gives this segment an exact size.
                        seg_path = output_dir "/" last_fname
                        seg_bytes = 0
                        cmd = "stat -c%s \"" seg_path "\" 2>/dev/null"
                        if ((cmd | getline seg_bytes) > 0 && seg_bytes > 0) {
                            seg_mib = sprintf("%.2f", seg_bytes / 1048576)
                            if (seg_elapsed > 0)
                                seg_mbps = sprintf("%.2f", (seg_bytes * 8) / seg_elapsed / 1000000)
                            else
                                seg_mbps = "N/A"
                        } else {
                            seg_mib = last_size_mib
                            seg_mbps = "N/A"
                        }
                        close(cmd)
                        print ">>> SEGMENT DONE: " last_fname " | " seg_mib " MiB | " seg_mbps " Mbps"
                        prev_segments_mib += last_size_mib
                        if (tape_type != "dv") {
                            print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                            print "!!! SIGNAL INTERRUPTED: dvgrab opened a new file."
                            print "!!!   closed: " last_fname
                            print "!!!   opened: " fname
                            print "!!! An analog Hi8 capture should produce ONE file."
                            print "!!! Content between these files was NOT captured."
                            print "!!! Check playback, tracking, heads, and cabling."
                            print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                        }
                    }
                    last_printed      = -1
                    segment_start_time = now
                    segment_start_mib  = prev_segments_mib
                    if (tape_type == "dv") {
                        print "---------------------------------------------------------"
                        print ">>> NEW SEGMENT: " fname
                        print "---------------------------------------------------------"
                    }
                    fflush()
                    last_fname = fname
                }
                if (line !~ /frames/) continue
            }

            # ------------------------------------------------------------------
            # Progress lines: extract frame count, apply stall detection
            # and interval sampling, annotate with position and bitrate.
            # Timecode and date fields are stripped on Hi8 analog tapes
            # because they are always garbage (e.g. 45:85:85.45, 2067.02.15)
            # and add no useful information to the output.
            # ------------------------------------------------------------------
            if (match(line, /([0-9]+)[[:space:]]+frames/, m)) {
                frame_count = m[1]
                now = systime()

                # Start the wall clock on the very first frame, not at awk
                # BEGIN. BEGIN runs before dvgrab finds the device and waits
                # for DV signal -- including that pre-capture delay in
                # elapsed_sec inflates the denominator and deflates bitrate.
                if (last_frame_seen < 0) {
                    capture_start_time = now
                    segment_start_time = now
                }

                # Stall detection: == avoids false positives when dvgrab
                # briefly repeats a frame count at segment boundaries.
                if (last_frame_seen >= 0 && frame_count == last_frame_seen) {
                    if (now - last_progress_time >= stall_sec) {
                        printf "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\n"
                        printf "!!! WARNING: Capture stalled -- no frame progress for ~%ds\n", now - last_progress_time
                        printf "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\n"
                        fflush()
                        last_progress_time = now
                    }
                } else {
                    last_progress_time = now
                }
                last_frame_seen = frame_count

                # If running in Hi8 mode but the tape has valid timecodes,
                # warn once that Digital8 mode (-t dv) would be more appropriate.
                if (tape_type == "hi8" && !hi8_valid_tc_warned) {
                    if (line ~ /timecode ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]\./) {
                        print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                        print "!!! WARNING: Valid timecodes detected on this tape."
                        print "!!! This may be a Digital8 tape. Re-capture with -t dv"
                        print "!!! to split files by filming date for chronological sorting."
                        print "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                        fflush()
                        hi8_valid_tc_warned = 1
                    }
                }

                # Record the size on every status record, in both modes, not
                # only on the sampled ones. This is the figure banked when a
                # segment closes, and the last record before a split usually
                # does NOT cross the sampling interval -- banking a stale
                # reading undercounts the closed segment from then on. It was
                # also never tracked at all in hi8 mode, so nothing could be
                # banked there once hi8 gained segment handling.
                if (match(line, /([0-9.]+) MiB/, sz)) last_size_mib = sz[1] + 0

                # Sample at interval, always print first line
                if (last_printed < 0 || frame_count - last_printed >= interval) {
                    # total_sec: frame-derived tape position, used for the
                    # DV timecode display and Hi8 elapsed-position display.
                    # It resets at segment boundaries so must NOT be used
                    # as the bitrate denominator in multi-segment captures.
                    total_sec = int(frame_count * 1001 / 30000)
                    h  = int(total_sec / 3600)
                    m_ = int((total_sec % 3600) / 60)
                    s  = total_sec % 60

                    # Wall-clock elapsed time used as the bitrate denominator.
                    # frame_count resets to zero at each autosplit segment
                    # boundary, so total_sec derived from it underestimates
                    # the true elapsed time once a second segment is open,
                    # causing the reported bitrate to collapse. Wall-clock
                    # time is monotonically increasing and correctly reflects
                    # the full capture duration across all segments.
                    elapsed_sec = now - capture_start_time

                    if (tape_type == "dv") {
                        # For Digital8: timecodes are valid so use them directly
                        # as the position reference. Include the current segment
                        # filename so the operator can see which file is being
                        # written without waiting for the next NEW SEGMENT banner.
                        # The MiB figure is read straight from the status
                        # line rather than by calling stat, which avoids all
                        # shell glob quoting issues. It is NOT cumulative
                        # across segments -- dvgrab restarts it with each
                        # autosplit file -- so anything summing across a
                        # capture has to bank the closed segment first; see
                        # prev_segments_mib above. In dv mode this branch only
                        # displays the figure, so the reset does not affect it.
                        size_mib = "?"
                        tc = "?"
                        if (match(line, /([0-9.]+) MiB/, a))  size_mib = a[1]
                        if (match(line, /timecode ([0-9:]+\.[0-9]+)/, a)) tc = a[1]
                        printf "[PROGRESS %s | %s | %s MiB]\n", tc, last_fname, size_mib
                    } else {
                        # For Hi8: strip garbage timecode/date. The dvgrab
                        # MiB value restarts with each autosplit file, so the
                        # running total is the banked size of closed segments
                        # plus the open one -- reading it raw made the rate
                        # collapse after a split, which is precisely when the
                        # operator most needs a figure to trust.
                        hi8_size_mib = "?"
                        if (match(line, /([0-9.]+) MiB/, a)) hi8_size_mib = a[1]
                        bitrate_mbps = "N/A"
                        if (elapsed_sec > 5 && hi8_size_mib != "?")
                            bitrate_mbps = sprintf("%.2f", ((prev_segments_mib + hi8_size_mib) * 1048576 * 8) / elapsed_sec / 1000000)
                        clean = line
                        if (clean ~ /timecode [0-9]{2}:[8-9][0-9]:[8-9][0-9]/) {
                            gsub(/ timecode [^ ]+/, "", clean)
                            gsub(/ date [0-9]+\.[0-9]+\.[0-9]+ [0-9:]+/, "", clean)
                        }
                        printf "[PROGRESS ~%d:%02d:%02d | %s Mbps] %s\n", h, m_, s, bitrate_mbps, clean
                    }
                    fflush()
                    last_printed = frame_count
                }
                continue
            }

            # Pass through everything else (device init messages, etc.)
            print line; fflush()
        }
    }
' | tee -a "$LOG_FILE" || true

# ==============================================================================
# 8. Post-Capture Integrity Audit
# ==============================================================================
# For Hi8 there is normally one file (two if dvgrab autosplit on signal loss).
# For Digital8 there can be dozens of segment files. We audit every file,
# accumulate total duration and size, flag any individual file whose bitrate
# is suspiciously low, and print a combined summary at the end.
# ==============================================================================
printf '\a'
echo "---------------------------------------------------------"
echo "RUNNING DATA INTEGRITY AUDIT..."

# nullglob prevents the glob literal being passed as a filename if no .dv
# files exist. The array then reliably holds zero or more actual paths.
shopt -s nullglob
DV_FILES=("$OUTPUT_DIR"/.in-progress-*.dv)
shopt -u nullglob

if [ "${#DV_FILES[@]}" -eq 0 ]; then
    echo "[ERROR] No DV file was generated. Check $LOG_FILE" | tee -a "$LOG_FILE"
    exit 1
fi

# Accumulators for the combined summary
TOTAL_DURATION_SEC=0
TOTAL_SIZE_BYTES=0
WARN_COUNT=0
FFPROBE_FALLBACK_NOTED=0

if ! {
    UNREADABLE_COUNT=0
    echo "DATA INTEGRITY AUDIT: $BASE_NAME"
    echo "Generated: $(date)"
    echo "Files: ${#DV_FILES[@]}"
    echo "---------------------------------------------------------"

    # Sort files lexicographically -- DV segment filenames embed the filming
    # date (dv_YYYY.MM.DD_HH-MM-SS.dv) so lex order == chronological order.
    # Hi8 files use a session-date prefix and a numeric suffix (001, 002...)
    # which also sorts correctly lexicographically.
    for AVI_FILE in $(printf '%s\n' "${DV_FILES[@]}" | sort); do

        # Extract only duration= and bit_rate= lines, discarding dvvideo
        # decoder warnings (AC EOB marker, Concealing bitstream errors) that
        # appear at the start of analog Hi8 tapes due to garbage timecode in
        # the tape leader.
        STATS=$(ffprobe -v error -show_entries format=duration,bit_rate \
            -of default=noprint_wrappers=1 "$AVI_FILE" 2>&1 \
            | grep -E '^(duration|bit_rate)')

        BITRATE=$(echo "$STATS" | grep "^bit_rate" | cut -d= -f2 || echo "N/A")
        DURATION=$(echo "$STATS" | grep "^duration" | cut -d= -f2 || echo "0")

        BITRATE="${BITRATE:-N/A}"
        DURATION="${DURATION:-0}"
        if [[ "$DURATION" == "0" || "$DURATION" == "N/A" ]]; then
            (( UNREADABLE_COUNT++ )) || true
        fi

        FILE_SIZE=$(stat -c%s "$AVI_FILE")
        TOTAL_SIZE_BYTES=$(( TOTAL_SIZE_BYTES + FILE_SIZE ))

        # Guard: ffprobe often returns N/A for bit_rate on DV/AVI containers.
        # Fall back to manual calculation from file size and duration.
        if [[ "$BITRATE" == "N/A" || "$BITRATE" == "0" ]]; then
            if [[ "$DURATION" == "0" || "$DURATION" == "N/A" ]]; then
                BITRATE_MBPS="0"
            else
                BITRATE=$(echo "scale=0; ($FILE_SIZE * 8) / $DURATION" | bc)
                BITRATE_MBPS=$(echo "scale=2; $BITRATE / 1000000" | bc)
                if [[ "$FFPROBE_FALLBACK_NOTED" -eq 0 ]]; then
                    echo "[INFO] Bitrate calculated from file size (ffprobe returned N/A -- normal for DV)."
                    FFPROBE_FALLBACK_NOTED=1
                fi
            fi
        else
            BITRATE_MBPS=$(echo "scale=2; $BITRATE / 1000000" | bc)
        fi

        # Accumulate valid durations into total
        if [[ "$DURATION" != "0" && "$DURATION" != "N/A" ]]; then
            DURATION_INT=${DURATION%.*}
            TOTAL_DURATION_SEC=$(( TOTAL_DURATION_SEC + DURATION_INT ))
            DURATION_HMS=$(printf '%d:%02d:%02d' \
                $((DURATION_INT / 3600)) \
                $(((DURATION_INT % 3600) / 60)) \
                $((DURATION_INT % 60)))
        else
            DURATION_HMS="?"
        fi

        # Per-file line: flag low-bitrate files inline with [!!!]
        # DV NTSC standard is ~25 Mbps video + ~1.5 Mbps PCM audio = ~28.5 Mbps total.
        # Below 28.0 Mbps suggests dropped frames or a degraded stream.
        if [[ "$BITRATE_MBPS" == "0" ]]; then
            printf "  [???] %-45s  duration=%-9s  bitrate=unknown\n" \
                "$(basename "$AVI_FILE")" "$DURATION_HMS"
            (( WARN_COUNT++ )) || true
        elif (( $(echo "$BITRATE_MBPS < 28.0" | bc -l) )); then
            printf "  [!!!] %-45s  duration=%-9s  bitrate=%s Mbps  LOW\n" \
                "$(basename "$AVI_FILE")" "$DURATION_HMS" "$BITRATE_MBPS"
            (( WARN_COUNT++ )) || true
        else
            printf "  [OK]  %-45s  duration=%-9s  bitrate=%s Mbps\n" \
                "$(basename "$AVI_FILE")" "$DURATION_HMS" "$BITRATE_MBPS"
        fi
    done

    echo "---------------------------------------------------------"

    # Combined summary
    TOTAL_HMS=$(printf '%d:%02d:%02d' \
        $((TOTAL_DURATION_SEC / 3600)) \
        $(((TOTAL_DURATION_SEC % 3600) / 60)) \
        $((TOTAL_DURATION_SEC % 60)))
    TOTAL_GiB=$(echo "scale=2; $TOTAL_SIZE_BYTES / 1073741824" | bc)
    # Overall bitrate from totals (more stable than averaging per-file rates)
    if [[ "$TOTAL_DURATION_SEC" -gt 0 ]]; then
        OVERALL_MBPS=$(echo "scale=2; ($TOTAL_SIZE_BYTES * 8) / $TOTAL_DURATION_SEC / 1000000" | bc)
    else
        OVERALL_MBPS="N/A"
    fi

    echo "Total duration: ${TOTAL_HMS}  |  Total size: ${TOTAL_GiB} GiB  |  Overall bitrate: ${OVERALL_MBPS} Mbps"
    echo ""

    # On a Digital8 tape several files are the expected result: --autosplit
    # follows timecode discontinuities, so each file is one recording. An
    # analog Video8/Hi8 tape has no such discontinuities to follow, so a split
    # there can only mean the DV signal stopped -- tracking or signal loss, a
    # transport problem, a cable interruption, or the end of the recorded
    # portion reached early. Playback runs continuously and is never paused on
    # purpose, so this is a fault. Every file is audited above and published
    # below; none is discarded, because what is missing lies between them.
    if [[ "$TAPE_TYPE" != "dv" && "${#DV_FILES[@]}" -gt 1 ]]; then
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo "!!! CAPTURE INTERRUPTED: dvgrab autosplit into ${#DV_FILES[@]} files."
        echo "!!! A clean analog Hi8 capture produces exactly one file."
        echo "!!! The DV signal stopped and restarted at least once."
        echo "!!! Likely causes: tracking or signal loss, worn tape or heads,"
        echo "!!! a transport fault, or a FireWire or A/V cable interruption."
        echo "!!! All ${#DV_FILES[@]} files are kept -- content is missing BETWEEN them."
        echo "!!! Review the boundaries and re-capture the affected span."
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo ""
    fi

    if [[ "$WARN_COUNT" -eq 0 ]]; then
        echo "[SUCCESS] All ${#DV_FILES[@]} file(s) passed integrity check."
        # Each file being individually sound says nothing about what was lost
        # between them, so never let that read as an all-clear after a split.
        if [[ "$TAPE_TYPE" != "dv" && "${#DV_FILES[@]}" -gt 1 ]]; then
            echo "          Each file is intact, but the capture is NOT complete -- see above."
        fi
    else
        echo "[!!!] WARNING: ${WARN_COUNT} file(s) flagged above. Check $LOG_FILE for dropped frames."
    fi
    echo "---------------------------------------------------------"

    (( UNREADABLE_COUNT == 0 ))

} | tee -a "$LOG_FILE"; then
    echo "[ERROR] Integrity audit failed; in-progress DV files were not published." | tee -a "$LOG_FILE" >&2
    exit 1
fi

# ==============================================================================
# 9. Recording Date Analysis
# ==============================================================================
# For Digital8: filming dates are embedded in the DV filenames by dvgrab
# (e.g. test_2012.12.25_06-58-41.dv) so we extract them directly from the
# filenames -- no log parsing needed and no awk-emitted date lines required.
#
# For Hi8: filenames use the capture session date, not the filming date, so
# we fall back to the log which contains raw dvgrab status lines. On analog
# Hi8 all dates will be garbage (e.g. 2067) and are filtered out -- expected.
# ==============================================================================
echo "---------------------------------------------------------"
echo "ANALYSING RECORDING DATES..."

if [[ "$TAPE_TYPE" == "dv" ]]; then
    # Extract YYYY.MM.DD from DV filenames. DV filenames use the filming
    # date from the DV stream directly so no year filtering is needed --
    # the dates are trustworthy unlike Hi8 timecodes.
    VALID_DATES=$(printf '%s\n' "${DV_FILES[@]}" \
        | grep -oE '[0-9]{4}\.[0-9]{2}\.[0-9]{2}' \
        | sort -u)

    if [[ -n "$VALID_DATES" ]]; then
        DATE_COUNT=$(echo "$VALID_DATES" | wc -l)
        {
            echo "RECORDING DATE REPORT: $BASE_NAME"
            echo "Generated: $(date)"
            echo "---------------------------------------------------------"
            echo "Unique recording dates found on tape:"
            echo "$VALID_DATES" | while read -r d; do echo "  $d"; done
            echo ""
            echo "Total unique dates: $DATE_COUNT"
            echo "---------------------------------------------------------"
        } | tee "$DATE_REPORT"
    else
        echo "[WARNING] Digital8 mode but no valid recording dates found in filenames."
        echo "          The DV stream may have incomplete timecode data."
    fi

else
    # Hi8: extract dates from log (all will likely be garbage and filtered out)
    if [ -f "$LOG_FILE" ]; then
        VALID_DATES=$(grep -oE 'date [0-9]{4}\.[0-9]{2}\.[0-9]{2}' "$LOG_FILE" \
            | cut -d' ' -f2 \
            | awk -F. '$1 >= 1980 && $1 <= 2010' \
            | sort -u)

        if [[ -n "$VALID_DATES" ]]; then
            DATE_COUNT=$(echo "$VALID_DATES" | wc -l)
            FIRST_STAMP=$(grep -oE 'date [0-9]{4}\.[0-9]{2}\.[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' "$LOG_FILE" \
                | cut -d' ' -f2-3 \
                | awk -F'[. ]' '$1 >= 1980 && $1 <= 2010' | head -1)
            LAST_STAMP=$(grep -oE 'date [0-9]{4}\.[0-9]{2}\.[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' "$LOG_FILE" \
                | cut -d' ' -f2-3 \
                | awk -F'[. ]' '$1 >= 1980 && $1 <= 2010' | tail -1)
            {
                echo "RECORDING DATE REPORT: $BASE_NAME"
                echo "Generated: $(date)"
                echo "---------------------------------------------------------"
                echo "Unique recording dates found on tape:"
                echo "$VALID_DATES" | while read -r d; do echo "  $d"; done
                echo ""
                echo "Total unique dates: $DATE_COUNT"
                echo "First valid timestamp: $FIRST_STAMP"
                echo "Last valid timestamp:  $LAST_STAMP"
                echo "---------------------------------------------------------"
                echo "NOTE: Dates outside 1980-2010 were filtered as garbage timecode."
                echo "      If your tape predates 1980 or postdates 2010, edit the"
                echo "      year range filter in the script."
            } | tee "$DATE_REPORT"
        else
            echo "[INFO] No valid recording dates found in log."
            echo "       This is expected for analog Hi8 tapes -- they have no internal"
            echo "       clock, so dvgrab reports garbage timecodes (e.g. 2067) which"
            echo "       are correctly filtered out. Your capture is not affected."
            echo "[INFO] No valid recording dates found (analog Hi8 -- expected)." >> "$LOG_FILE"
        fi
    else
        echo "[WARNING] Log file not found. Cannot analyse recording dates."
    fi
fi

promote_captured_dv() {
    local captured final
    for captured in "${DV_FILES[@]}"; do
        final="$(dirname -- "$captured")/${captured##*/.in-progress-}"
        mv -f -- "$captured" "$final"
    done
}

promote_captured_dv

echo "---------------------------------------------------------"
echo "Done."
echo "Log:         $LOG_FILE"
if [ -f "$DATE_REPORT" ]; then
    echo "Date report: $DATE_REPORT"
fi

} # end main()

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
