#!/usr/bin/env bash
# hi8_quality.sh
# Usage: ./hi8_quality.sh [OPTIONS] <session_dir_a_or_file> [session_dir_b_or_file]
#
# Each argument is a capture session directory produced by capture_passthrough.sh
# or capture_tape.sh.  The directory must contain exactly one DV video file
# (.dv or .avi) captured via Digital8 camcorder FireWire passthrough and should
# contain the dvgrab .log file of the same base name.  The video file and
# .log file are resolved automatically; no need to specify file paths directly.
#
# If multiple .dv files are found a warning is emitted and the first file
# (segment 001) is used.  If the dvgrab .log is absent the integrity check
# falls back to frame-count arithmetic; all other analysis proceeds normally.
#
# With ONE directory: produces a single-capture report focused on brightness
# calibration metrics (mean_yavg, widespread_clip, highlight_var, YMAX and
# YAVG distributions).  Useful for confirming that the camcorder's AGC is
# placing the signal in the expected range before committing to a full run.
#
# With TWO captures: analyses both independently and produces a side-by-side
# report plus paired-frame analysis.  --alignment should be used when a visual
# dual_compare.sh alignment exists; otherwise the script falls back to its less
# reliable automatic audio-peak alignment.
# The paired VREP and dropout coincidence analysis is the primary diagnostic:
# events appearing in both captures point to tape damage; events in only one
# point to a head or tracking problem on that specific camcorder.
#
# Options:
#   --sample SECONDS   Analyse only the first SECONDS seconds of each file.
#                      Useful for a quick indicative result before committing
#                      to a full run (2 hr tape ≈ 45-75 min; 120s sample ≈ 1 min).
#                      The report header notes that results are from a sample.
#                      Omit for a full-length analysis.
#
#   --no-histogram     Skip the full pixel-level luma histogram.  The histogram
#                      is run by default as it provides the most complete picture
#                      of clipping behaviour and requires numpy (python3-numpy).
#                      Use --no-histogram for a faster run when you only need
#                      the signalstats metrics and do not need pixel distribution.
#
#   --histogram-only   Run ONLY the integrity check and pixel histogram —
#                      skip all signalstats processing (Steps 1-6).  Use
#                      when you only need to determine whether clipping is
#                      correctable (signal headroom exists) or not (hard ADC
#                      ceiling), without waiting for a full quality analysis.
#                      Runtime is approximately half that of a full run
#                      (one ffmpeg decode pass only).
#
#   --correction-cmd   Off by default.  When specified, appends a ready-to-run
#                      ffmpeg brightness correction command to the report.
#                      The command emitted depends on what the analysis finds:
#                        Dark signal (mean_yavg < 128, mean_ymax well below 255):
#                          Linear scale up — lossless when headroom exists; the
#                          genuinely useful case.
#                        Widespread clipping (YHIGH >= threshold):
#                          Highlight rolloff toward 250 — cosmetic only; clipping
#                          at Y=255 is permanent information loss.
#                        Bright but not clipping (mean_yavg > 128, no widespread
#                          clip): linear scale down — cosmetic preference only.
#                      Consult the luma histogram before applying any command.
#
# Dependencies: ffmpeg (with signalstats, astats, ametadata, extractplanes
#               filters), ffprobe, awk, python3 with numpy (for histogram;
#               install: sudo apt install python3-numpy)
#
# Output directory: placed inside session_dir_a (single-session mode)
#   a_stats.log         - per-frame signalstats for camcorder A
#   a_aligned.log       - trimmed/aligned log (two-file mode only)
#   dropouts_a.txt      - frames flagged as dropouts in A
#   audio_metrics_a.txt - per-window RMS log for AFM audio analysis
#   psnrf_a.log         - PSNRf inter-field dips with timecodes for mpv seeking
#   report.txt          - quality report including luma histogram bright-end summary
#   luma_hist_a.txt     - full luma histogram for A (skipped with --no-histogram)
#   [two-session mode only:]
#   b_stats.log, b_aligned.log, dropouts_b.txt, paired_frames.txt
#   audio_metrics_b.txt - per-window RMS log for camcorder B
#   psnrf_b.log         - PSNRf inter-field dips for camcorder B
#   luma_hist_b.txt     - full luma histogram for B (skipped with --no-histogram)

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ------------------------------------------------------------------------------
# Arguments
# ------------------------------------------------------------------------------
SAMPLE_DURATION=""      # empty = full file; set to seconds string if --sample given
RUN_HISTOGRAM=1         # 1 = run by default; 0 = skip (--no-histogram)
HISTOGRAM_ONLY=0        # 1 = skip Steps 1-6, run only integrity check + histogram
SHOW_CORRECTION_CMD=0   # 1 = emit ffmpeg correction command (--correction-cmd)
ALIGNMENT_FILE=""       # dual_compare.sh alignment.json; empty = audio alignment
ALIGNMENT_OFFSET_SECONDS=""

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] CAPTURE_A [CAPTURE_B]

CAPTURE_A and CAPTURE_B may be video files or capture-session directories.
A session directory should contain one video and may contain its dvgrab log;
the files are resolved automatically.

With ONE capture : single-capture brightness calibration report.
With TWO captures: side-by-side comparison with paired-frame analysis.
  The paired VREP and dropout coincidence analysis is the primary diagnostic:
  events in both captures = tape damage; events in only one = head or tracking
  problem on that specific camcorder.

Options:
  --sample SECONDS    Analyse only the first SECONDS seconds of each file.
                      Useful for a quick indicative result before a full run.
                      (2 hr tape ≈ 45-75 min analysis; 120s sample ≈ 1 min.)

  --alignment FILE    Use a dual_compare.sh alignment.json for paired analysis.
                      The file names are verified against captures A and B.
                      This bypasses automatic audio-peak alignment and checks
                      the selected frame offset at intervals across the video.

  --no-histogram      Skip the luma pixel histogram (requires python3-numpy).
                      Use when you only need signalstats metrics.

  --histogram-only    Run only the integrity check and pixel histogram,
                      skipping all signalstats processing (Steps 1-6).
                      Approximately half the runtime of a full run.

  --correction-cmd    Off by default.  When specified, appends a ready-to-run
                      ffmpeg brightness correction command to the report.
                      The command emitted depends on what the analysis finds:
                        Dark signal (mean_yavg < 128, headroom available):
                          linear scale up — lossless, the useful case.
                        Widespread clipping detected:
                          highlight rolloff toward 250 — cosmetic only;
                          clipping at Y=255 is permanent information loss.
                        Bright but not clipping:
                          linear scale down — cosmetic preference only.
                      Consult the luma histogram before applying any command.

  -h, --help          Show this help and exit.
  -V, --version       Show the version and exit.

Single-capture output is written beside CAPTURE_A. Two-capture output is
written to a timestamped directory under the current directory.

Dependencies:
  ffmpeg (with signalstats, astats, ametadata, extractplanes filters)
  ffprobe, awk, python3, python3-numpy (numpy required for histogram)
  Install numpy with: sudo apt install python3-numpy
EOF
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --sample)
            if [[ -z "${2:-}" ]] || [[ ! "${2}" =~ ^[0-9]+$ ]]; then
                echo "[ERROR] --sample requires a positive integer (seconds)."
                exit 1
            fi
            SAMPLE_DURATION="$2"
            shift 2
            ;;
        --no-histogram)
            RUN_HISTOGRAM=0
            shift
            ;;
        --histogram-only)
            RUN_HISTOGRAM=1
            HISTOGRAM_ONLY=1
            shift
            ;;
        --correction-cmd)
            SHOW_CORRECTION_CMD=1
            shift
            ;;
        --alignment)
            if [[ -z "${2:-}" ]]; then
                echo "[ERROR] --alignment requires an alignment.json path."
                exit 1
            fi
            ALIGNMENT_FILE="$2"
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            usage
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            break
            ;;
    esac
done

if [ "$#" -lt 1 ]; then
    usage
    exit 1
fi

# ------------------------------------------------------------------------------
# resolve_session PATH LABEL
# Resolves a capture session to its video file and dvgrab .log file.
# PATH may be either:
#   A directory — the existing behaviour: must contain exactly one supported
#                 video file at the top level, and optionally a .log file.
#   A file path — a direct path to a supported video file.  The .log is
#                 looked up as <stem>.log beside the file.  This allows old
#                 captures that are not in a tidy session directory to be
#                 passed directly without creating wrapper directories.
#
# Sets the caller's video file and DVGRAB_LOG variables (via echo; caller uses
# read to capture).  Prints warnings for unexpected conditions but only exits
# on hard errors (no supported video file found).
#
# Supported extensions: .dv (raw DV), .avi, .mpg, .mp4, .mkv
#
# Expected directory contents (from capture_passthrough.sh / capture_tape.sh):
#   SESSION/SESSION001.dv   — raw DV stream (single file for camcorder sessions)
#   SESSION/SESSION.log     — dvgrab progress and integrity log
# For non-DV sources (e.g. DVD rips) no .log file is expected; the integrity
# check will fall back to frame-count arithmetic only.
# ------------------------------------------------------------------------------
resolve_session() {
    local DIR="$1"
    local LABEL="$2"

    # --- Direct file path mode ---
    # If PATH is a regular file with a supported extension, use it directly.
    # The .log is searched beside the file; absence is handled gracefully.
    if [[ -f "$DIR" ]]; then
        local ext="${DIR##*.}"
        case "$ext" in
            dv|avi|mpg|mp4|mkv) ;;
            *)
                echo "[ERROR] Capture $LABEL: not a supported video file: $DIR" >&2
                echo "        Supported extensions: .dv .avi .mpg .mp4 .mkv" >&2
                exit 1 ;;
        esac
        local stem="${DIR%.*}"
        local log_file=""
        if [[ -f "${stem}.log" ]]; then
            log_file="${stem}.log"
        else
            echo "[WARN]  Capture $LABEL: no dvgrab .log found beside $DIR" >&2
            echo "        Integrity check will use frame-count arithmetic only." >&2
        fi
        printf '%s\t%s\n' "$DIR" "$log_file"
        return
    fi

    # --- Directory mode (original behaviour) ---
    [[ -d "$DIR" ]] || { echo "[ERROR] Capture $LABEL: not a directory or file: $DIR" >&2; exit 1; }

    local -a video_files log_files
    # Accept .dv, .avi, .mpg, .mp4, and .mkv; sort for deterministic order.
    mapfile -t video_files < <(find "$DIR" -maxdepth 1 \
        \( -name "*.dv" -o -name "*.avi" -o -name "*.mpg" \
           -o -name "*.mp4" -o -name "*.mkv" \) | sort)
    mapfile -t log_files < <(find "$DIR" -maxdepth 1 -name "*.log" | sort)

    case "${#video_files[@]}" in
        0)
            echo "[ERROR] Capture $LABEL: no supported video file found in $DIR" >&2
            echo "        Supported extensions: .dv .avi .mpg .mp4 .mkv" >&2
            echo "        To use a file directly, pass its full path instead of a directory." >&2
            exit 1
            ;;
        1)  ;;
        *)
            echo "[ERROR] Capture $LABEL: ${#video_files[@]} video files found in $DIR" >&2
            echo "        Only one video file is expected per session directory." >&2
            echo "        To target a specific file, pass its full path directly:" >&2
            for f in "${video_files[@]}"; do echo "          $f" >&2; done
            # Signal error via stdout token: exit 1 inside process
            # substitution may not propagate to the parent shell.
            printf "ERROR\tERROR\n"
            exit 1
            ;;
    esac

    case "${#log_files[@]}" in
        0)
            echo "[WARN]  Capture $LABEL: no dvgrab .log found in $DIR" >&2
            echo "        Integrity check will use frame-count arithmetic only." >&2
            ;;
        1)  ;;
        *)
            echo "[WARN]  Capture $LABEL: ${#log_files[@]} .log files found in $DIR — using first: ${log_files[0]}" >&2
            ;;
    esac

    # Return resolved paths via stdout as two tab-separated fields.
    printf '%s\t%s\n' "${video_files[0]}" "${log_files[0]:-}"
}

# Resolve session directories into video paths and dvgrab log paths.  Restrict
# IFS to the tab delimiter emitted by resolve_session; the default shell IFS
# would split valid filenames containing spaces (for example DVD titles).
{ IFS=$'\t' read -r A DVGRAB_LOG_A; } < <(resolve_session "$1" "A")
[ "$A" = "ERROR" ] && exit 1
B=""
DVGRAB_LOG_B=""
if [ "$#" -ge 2 ]; then
    { IFS=$'\t' read -r B DVGRAB_LOG_B; } < <(resolve_session "$2" "B")
    [ "$B" = "ERROR" ] && exit 1
fi

# SINGLE_MODE=1 when only one capture is provided.  Steps that require two
# files (audio alignment, B signalstats, log trimming, paired analysis) are
# skipped entirely.  The report is a single-column brightness calibration
# summary rather than a side-by-side comparison.
SINGLE_MODE=0
[ -z "$B" ] && SINGLE_MODE=1
A_NAME=$(basename "$A")
B_NAME=""
[[ -z "$B" ]] || B_NAME=$(basename "$B")

if [[ -n "$ALIGNMENT_FILE" ]]; then
    [[ "$SINGLE_MODE" -eq 0 ]] || {
        echo "[ERROR] --alignment requires two captures." >&2
        exit 1
    }
    [[ -f "$ALIGNMENT_FILE" ]] || {
        echo "[ERROR] Alignment file not found: $ALIGNMENT_FILE" >&2
        exit 1
    }
    ALIGNMENT_FILE=$(realpath "$ALIGNMENT_FILE")
fi

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Output directory naming:
#   Single-file: placed inside the video's own directory with a simple
#                timestamp name so it is self-contained alongside the source.
#                e.g. capture_A/hi8_quality_20260428_181145/
#   Two-file:    placed in the current working directory, named after
#                both file stems to make the comparison self-documenting.
#                e.g. capture_A_vs_capture_B_quality_20260428_094641/
if [ "$SINGLE_MODE" -eq 1 ]; then
    # Place output directory inside the session directory (or beside the file
    # if a direct file path was passed as the argument).
    _base_dir=""
    if [[ -f "$1" ]]; then
        _base_dir="$(dirname "$1")"
    else
        _base_dir="$1"
    fi
    W="${_base_dir}/hi8_quality_${TIMESTAMP}"
else
    A_STEM=$(basename "${A%.*}")
    B_STEM=$(basename "${B%.*}")
    # Truncate stems to keep the directory name manageable.
    A_SHORT="${A_STEM:0:30}"
    B_SHORT="${B_STEM:0:30}"
    W="${A_SHORT}_vs_${B_SHORT}_quality_${TIMESTAMP}"
fi
mkdir -p "$W"
# Remove the output directory on unexpected exit if it is still empty.
# Prevents leaving behind an empty directory when the script aborts early.
trap '[ -d "$W" ] && [ -z "$(ls -A "$W")" ] && rmdir "$W" && echo "[INFO] Removed empty output directory: $W" >&2' EXIT

# ------------------------------------------------------------------------------
# Tuning parameters
# ------------------------------------------------------------------------------

# Search window for audio peak detection (seconds from start of each file).
PEAK_WINDOW=60

# A frame is flagged as a dropout if its YDIF exceeds this threshold.
# YDIF is the mean absolute luma difference from the previous frame.
# On stable footage typical values are 1-4; a dropout typically spikes to
# 20+ depending on severity.  Adjust if your footage has fast motion.
DROPOUT_YDIF_THRESHOLD=20

# Minimum YAVG deviation (from the mean of the neighbouring frames) required
# before a two-consecutive-YDIF-spike event is classified as a dropout.
# Camera pans and fast motion produce high YDIF but YAVG stays within the
# normal scene range.  A genuine dropout or brightness spike causes an abrupt
# whole-frame luma excursion.  20 luma units gives good separation between
# motion and genuine glitches on typical Hi8 family content.  Lower to 10 if
# dropouts are being missed on low-contrast content; raise to 30 to be more
# selective on high-motion material.
DROPOUT_YAVG_DEV_MIN=20

# PSNRf threshold (dB) for inter-field artifact detection.  PSNRf measures
# the Peak Signal-to-Noise Ratio between the odd and even fields of each
# interlaced frame.  During normal playback the two fields are highly similar
# and PSNRf stays well above this threshold (typically 40-60 dB on clean Hi8).
# A head clog, TBC line-repeat, or partial tape contact failure makes the
# fields diverge — PSNRf drops sharply at that frame.  Frames below this
# threshold are logged to psnrf_a.log / psnrf_b.log with their timestamps.
# The reasoning behind 30 dB, which is a hypothesis and not yet a measurement:
# genuine field divergence from analogue artefacts should produce dips well
# below it, while normal scene motion causes only minor inter-field differences
# and should stay above. Whether that separation actually holds on real tape is
# the open question below.
# UNCALIBRATED. 30 dB and "higher is better" have not been checked against real
# Hi8 captures; this was a starting value, not a measured one. A dip therefore
# means "these frames differ between fields more than most", not "this is
# damage". Calibration is deliberately parked until representative real Hi8
# captures can be labelled and checked for separation between known damage,
# normal motion, and clean static scenes. The metric itself, its timestamps and
# its unavailable-analysis fallback are tested and are not in question.
PSNRF_DIP_THRESHOLD=30

# A frame is flagged as widespread-clipping if its YHIGH (75th-percentile
# luma) meets or exceeds this threshold.  YHIGH>=230 means at least 25%
# of the frame is at or near the 8-bit ceiling - genuine pervasive clipping
# rather than an isolated specular highlight (which drives YMAX to 255
# while leaving YHIGH well below this level).  Adjust downward (e.g. 210)
# for footage with less extreme highlights.
CLIP_YHIGH_THRESHOLD=230

# A frame is included in highlight-texture analysis if its YHIGH (75th-
# percentile luma) meets or exceeds this threshold.  Using YHIGH rather than
# YAVG catches frames where highlights occupy only part of the frame (e.g. a
# bright window or outdoor background visible in part of the scene), which is
# common in mixed-lighting family footage.  We measure the variance of YAVG
# across those frames: a camcorder that clips highlights produces near-constant
# YAVG on hot frames (variance near zero); a camcorder with headroom shows
# genuine texture variation (higher variance).  Adjust upward if your content
# is uniformly very bright.
HIGHLIGHT_YHIGH_THRESHOLD=210

# Multiplier (K) for AFM audio carrier-distortion detection.  A 0.1-second
# window is flagged when its RMS energy exceeds:
#   mean_rms + K x stddev_rms
# This catches AFM carrier distortion events — brief high-energy noise bursts
# caused by partial head contact failure during playback — which are rare but
# real.  It does NOT detect dropout-as-silence (AFM dropouts that cause
# muting), which are indistinguishable from genuine quiet passages on a tape
# recorded over many months.  K=3.0 works well for family content with a
# typical mix of speech and ambient sound.  Raise to 3.5 on loud content
# with strong transients; lower to 2.5 on very quiet content.
AUDIO_CRACKLE_K=3.0

# ------------------------------------------------------------------------------
# Helper: compute_audio_metrics INFILE OUTFILE LABEL
# Extracts per-window (0.1s) RMS levels from INFILE using ffmpeg astats, then
# uses Python to compute aggregate AFM audio metrics.  Results are written
# as key=value lines to stdout (captured by the caller) AND the raw per-window
# RMS log is saved to OUTFILE for offline inspection.
#
# Metrics produced:
#   audio_rms_mean        - mean RMS level across all windows (dBFS)
#   audio_rms_stddev      - stddev of per-window RMS expressed as dB above mean
#   audio_crackle_windows - windows where RMS > mean + K*stddev (AFM distortion)
#   audio_total_windows   - total 0.1s windows analysed
#   audio_peak_max        - maximum instantaneous peak level (dBFS)
#   audio_dc_L            - mean DC offset left channel (linear, from astats)
#   audio_dc_R            - mean DC offset right channel (linear, from astats)
#   audio_level_imbalance - |mean_rms_L - mean_rms_R| in dB; >1 dB is notable
#   audio_has_stereo      - 1 if two audio channels found, 0 if mono
#
# Filter chain rationale:
#   aresample=44100        — normalise to 44100 Hz regardless of source rate
#   asetnsamples=4410      — force exactly 4410 samples per frame (= 0.1s)
#   astats=metadata=1:reset=1
#                          — reset=1 resets per-frame; with asetnsamples=4410
#                            each "frame" is exactly 0.1s.  reset= counts
#                            frames, NOT samples, so reset=4410 would be wrong.
#   ametadata=print:file=  — write metadata to a named temp file, NOT file=-,
#                            because -f null - already owns stdout and file=-
#                            would silently discard all output.
# ------------------------------------------------------------------------------
compute_audio_metrics() {
    local INFILE="$1"
    local OUTFILE="$2"
    local LABEL="$3"

    # Self-contained duration flag so this function works regardless of
    # whether the global DURATION_FLAG has been set yet (e.g. --histogram-only).
    local DURATION_ARGS=()
    [ -n "$SAMPLE_DURATION" ] && DURATION_ARGS=(-t "$SAMPLE_DURATION")

    echo "  $LABEL: $INFILE"

    local TMPFILE PYSCRIPT
    TMPFILE=$(mktemp /tmp/vhs_audio_XXXXXX.txt)
    PYSCRIPT=$(mktemp /tmp/vhs_audio_XXXXXX.py)

    cat > "$PYSCRIPT" << 'PYEOF'
import sys, math, re

outfile   = sys.argv[1]
crackle_k = float(sys.argv[2])

# Each entry: (pts_time, rms_L_lin, rms_R_lin, peak_all_lin,
#              dc_L, dc_R, peak_L_lin, peak_R_lin)
windows = []

pts      = None
rms_l    = None   # lavfi.astats.1.RMS_level  (dBFS string -> linear)
rms_r    = None   # lavfi.astats.2.RMS_level
peak_all = None   # lavfi.astats.Overall.Peak_level
dc_l     = 0.0    # lavfi.astats.1.DC_offset  (linear, already on -1..1 scale)
dc_r     = 0.0    # lavfi.astats.2.DC_offset
peak_l   = None   # lavfi.astats.1.Peak_level
peak_r   = None   # lavfi.astats.2.Peak_level

def db_to_linear(db_str):
    """Convert a dBFS string to linear amplitude; return None for -inf/errors."""
    s = db_str.strip()
    if s in ("-inf", "inf", "nan", ""):
        return None
    try:
        db = float(s)
        return 0.0 if db < -200 else 10.0 ** (db / 20.0)
    except ValueError:
        return None

for line in sys.stdin:
    line = line.rstrip()

    m = re.match(r'frame:\d+\s+pts:\d+\s+pts_time:([\d.]+)', line)
    if m:
        # Flush the completed previous window.
        if pts is not None and rms_l is not None:
            windows.append((pts, rms_l, rms_r, peak_all or 0.0,
                            dc_l, dc_r, peak_l, peak_r))
        pts = float(m.group(1))
        rms_l = rms_r = peak_all = peak_l = peak_r = None
        dc_l = dc_r = 0.0
        continue

    # Per-channel RMS (dBFS).
    m = re.match(r'lavfi\.astats\.1\.RMS_level=(.*)', line)
    if m:
        rms_l = db_to_linear(m.group(1))
        continue
    m = re.match(r'lavfi\.astats\.2\.RMS_level=(.*)', line)
    if m:
        rms_r = db_to_linear(m.group(1))
        continue

    # Overall peak level (dBFS) — used for audio_peak_max.
    m = re.match(r'lavfi\.astats\.Overall\.Peak_level=(.*)', line)
    if m:
        v = db_to_linear(m.group(1))
        if v is not None:
            peak_all = v
        continue

    # Per-channel peak level — used for silent-channel detection.
    m = re.match(r'lavfi\.astats\.1\.Peak_level=(.*)', line)
    if m:
        v = db_to_linear(m.group(1))
        if v is not None:
            peak_l = v
        continue
    m = re.match(r'lavfi\.astats\.2\.Peak_level=(.*)', line)
    if m:
        v = db_to_linear(m.group(1))
        if v is not None:
            peak_r = v
        continue

    # DC offset per channel (linear, already on -1..1 scale from astats).
    m = re.match(r'lavfi\.astats\.1\.DC_offset=(.*)', line)
    if m:
        try:
            dc_l = float(m.group(1))
        except ValueError:
            pass
        continue
    m = re.match(r'lavfi\.astats\.2\.DC_offset=(.*)', line)
    if m:
        try:
            dc_r = float(m.group(1))
        except ValueError:
            pass
        continue

# Flush last window.
if pts is not None and rms_l is not None:
    windows.append((pts, rms_l, rms_r, peak_all or 0.0,
                    dc_l, dc_r, peak_l, peak_r))

n = len(windows)
if n == 0:
    # No audio stream — emit safe zeros so the report section still renders.
    for key in ("audio_rms_mean", "audio_rms_stddev", "audio_peak_max",
                "audio_dc_L", "audio_dc_R", "audio_level_imbalance",
                "audio_rms_L", "audio_rms_R",
                "audio_peak_L", "audio_peak_R"):
        print(f"{key}=0.000")
    print("audio_crackle_windows=0")
    print("audio_total_windows=0")
    print("audio_has_stereo=0")
    print("audio_silent_channel=none")
    sys.exit(0)

has_stereo = 1 if any(w[2] is not None for w in windows) else 0

# Combined (L+R)/2 RMS per window, or just L for mono.
rms_vals = []
for (_, l, r, _pk, _dcl, _dcr, _pkl, _pkr) in windows:
    l = l or 0.0
    rms_vals.append((l + r) / 2.0 if (has_stereo and r is not None) else l)

mean_rms   = sum(rms_vals) / n
var_rms    = sum((v - mean_rms) ** 2 for v in rms_vals) / n
stddev_rms = math.sqrt(var_rms) if var_rms > 0 else 0.0

threshold     = mean_rms + crackle_k * stddev_rms
crackle_count = sum(1 for v in rms_vals if v > threshold)
peak_max      = max(w[3] for w in windows)

# Mean DC offset per channel across all windows.
mean_dc_l = sum(w[4] for w in windows) / n
mean_dc_r = sum(w[5] for w in windows) / n if has_stereo else 0.0

def to_db(v):
    """Linear amplitude to dBFS; returns -99.0 for silence."""
    return 20.0 * math.log10(v) if v > 0 else -99.0

# Level imbalance: difference between per-channel mean RMS in dB.
# Also derive per-channel peak and a silent-channel classification.
# A channel is considered silent when its mean RMS is below -60 dBFS
# (noise floor territory) AND its peak never exceeds -40 dBFS.
SILENT_THRESH_RMS  = -60.0   # dBFS mean RMS below which a channel is silent
SILENT_THRESH_PEAK = -40.0   # dBFS peak below which a channel is silent
if has_stereo:
    l_vals = [w[1] for w in windows if w[1] is not None]
    r_vals = [w[2] for w in windows if w[2] is not None]
    mean_l = sum(l_vals) / len(l_vals) if l_vals else 0.0
    mean_r = sum(r_vals) / len(r_vals) if r_vals else 0.0
    imbalance_db = abs(20.0 * math.log10(mean_l / mean_r)) \
        if mean_l > 0 and mean_r > 0 else 0.0

    # Per-channel peak across all windows.
    pl_vals = [w[6] for w in windows if w[6] is not None]
    pr_vals = [w[7] for w in windows if w[7] is not None]
    peak_l_max = max(pl_vals) if pl_vals else 0.0
    peak_r_max = max(pr_vals) if pr_vals else 0.0

    rms_l_db   = to_db(mean_l)
    rms_r_db   = to_db(mean_r)
    peak_l_db  = to_db(peak_l_max)
    peak_r_db  = to_db(peak_r_max)

    # Classify channel status from per-channel mean RMS and peak.
    # Three tiers:
    #   silent   : mean RMS < -60 dBFS AND peak < -40 dBFS
    #              (channel carried no signal at all)
    #   weak     : mean RMS < -50 dBFS OR imbalance >= 10 dB on this side
    #              (channel is present but substantially lower than the other;
    #               includes tapes where one channel was only active briefly)
    #   active   : everything else
    # The weak threshold is intentionally generous so a tape where one channel
    # carries only a short music intro (raising its peak above the silence
    # threshold) is still identified as the weaker channel.
    SILENT_THRESH_RMS  = -60.0   # dBFS: channel carried no signal
    SILENT_THRESH_PEAK = -40.0   # dBFS: channel peak never left noise floor
    WEAK_THRESH_RMS    = -50.0   # dBFS: channel substantially below the other

    def channel_status(rms_db, peak_db, other_rms_db):
        """Return 'silent', 'weak', or 'active'."""
        if rms_db < SILENT_THRESH_RMS and peak_db < SILENT_THRESH_PEAK:
            return "silent"
        if rms_db < WEAK_THRESH_RMS:
            return "weak"
        # Also flag as weak if this channel is more than 10 dB below the other.
        if other_rms_db > -90.0 and (other_rms_db - rms_db) > 10.0:
            return "weak"
        return "active"

    status_l = channel_status(rms_l_db, peak_l_db, rms_r_db)
    status_r = channel_status(rms_r_db, peak_r_db, rms_l_db)

    if status_l == "silent" and status_r == "silent":
        silent_channel = "both-silent"
    elif status_l == "silent":
        silent_channel = "L-silent"
    elif status_r == "silent":
        silent_channel = "R-silent"
    elif status_l == "weak" and status_r == "active":
        silent_channel = "L-weak"
    elif status_r == "weak" and status_l == "active":
        silent_channel = "R-weak"
    else:
        silent_channel = "none"
else:
    mean_l = mean_r = imbalance_db = 0.0
    rms_l_db = rms_r_db = peak_l_db = peak_r_db = 0.0
    silent_channel = "none"

# Stddev expressed as dB above mean (how many dB a 1-sigma burst rises).
rms_stddev_db = to_db(mean_rms + stddev_rms) - to_db(mean_rms) \
    if mean_rms > 0 and stddev_rms > 0 else 0.0

# Write per-window RMS log for offline inspection.
with open(outfile, "w") as fh:
    fh.write("Hi8 AFM audio quality -- per-window RMS log\n")
    fh.write(f"  Window size    : 0.1s (asetnsamples=4410 at 44100 Hz, reset=1)\n")
    fh.write(f"  Total windows  : {n}\n")
    fh.write(f"  Distortion K   : {crackle_k}\n")
    fh.write(f"  Mean RMS       : {to_db(mean_rms):.2f} dBFS\n")
    fh.write(f"  Distort thresh : {to_db(threshold):.2f} dBFS "
             f"(mean + {crackle_k}*stddev)\n")
    fh.write(f"\n")
    fh.write(f"{'PTS (s)':>10}  {'RMS (dBFS)':>12}  {'RMS_L (dBFS)':>14}  {'RMS_R (dBFS)':>14}  {'Flag':>10}\n")
    fh.write(f"{'-------':>10}  {'----------':>12}  {'------------':>14}  {'------------':>14}  {'----':>10}\n")
    for i, (pts_t, l, r, _pk, _dcl, _dcr, _pkl, _pkr) in enumerate(windows):
        l_db = to_db(l or 0.0)
        r_db = to_db(r) if (has_stereo and r is not None) else float('nan')
        r_str = f"{r_db:14.2f}" if not (r_db != r_db) else f"{'N/A':>14}"
        flag = "DISTORTION" if rms_vals[i] > threshold else ""
        fh.write(f"{pts_t:10.3f}  {to_db(rms_vals[i]):12.2f}  {l_db:14.2f}  {r_str}  {flag:>10}\n")

# Emit key=value to stdout for the calling shell to capture.
print(f"audio_rms_mean={to_db(mean_rms):.3f}")
print(f"audio_rms_stddev={rms_stddev_db:.3f}")
print(f"audio_crackle_windows={crackle_count}")
print(f"audio_total_windows={n}")
print(f"audio_peak_max={to_db(peak_max):.3f}")
print(f"audio_dc_L={mean_dc_l:.6f}")
print(f"audio_dc_R={mean_dc_r:.6f}")
print(f"audio_level_imbalance={imbalance_db:.3f}")
print(f"audio_has_stereo={has_stereo}")
print(f"audio_rms_L={rms_l_db:.3f}")
print(f"audio_rms_R={rms_r_db:.3f}")
print(f"audio_peak_L={peak_l_db:.3f}")
print(f"audio_peak_R={peak_r_db:.3f}")
print(f"audio_silent_channel={silent_channel}")
PYEOF

    # aresample=44100     — normalise sample rate to 44100 Hz
    # asetnsamples=4410   — force exactly 4410 samples/frame = 0.1s/window
    # astats=metadata=1:reset=1
    #                     — emit stats per frame; reset=1 = reset each frame
    # ametadata=print:file=${TMPFILE}
    #                     — write to named file; file=- would conflict with
    #                       -f null - which already owns stdout
    # -vn                 — skip video decoding
    # || true             — suppress set -e on files with no audio stream
    # shellcheck disable=SC2086
    ffmpeg -i "$INFILE" "${DURATION_ARGS[@]}" \
        -vn \
        -af "aresample=44100,asetnsamples=4410,astats=metadata=1:reset=1,ametadata=print:file=${TMPFILE}" \
        -f null - 2>/dev/null || true

    python3 "$PYSCRIPT" "$OUTFILE" "$AUDIO_CRACKLE_K" < "$TMPFILE"

    rm -f "$PYSCRIPT" "$TMPFILE"
}

# ------------------------------------------------------------------------------
# Helper: confirm_continue
# Prompts the user after a non-fatal failure.  Reads from /dev/tty so the
# prompt works even when stdin is redirected.  Exits on anything but y/Y.
# ------------------------------------------------------------------------------
confirm_continue() {
    local reason="$1"
    echo ""
    echo "  [WARN] ${reason}"
    printf "  Continue anyway? [y/N] "
    local answer
    read -r answer </dev/tty
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        echo "  Aborting."
        exit 1
    fi
    echo ""
}

# ------------------------------------------------------------------------------
# Helper: check_integrity INFILE ACTUAL_FRAMES LABEL DVGRAB_LOG
# Primary method: if DVGRAB_LOG is provided, counts "damaged frame" lines
# reported by dvgrab — these are authoritative FireWire transport failures.
# Fallback (no log): for raw .dv files uses file size / 120000 (exact, no
# decoding needed); for other containers uses duration × fps from ffprobe.
# The fallback is unreliable in two-file mode after alignment trimming and
# is labelled as an estimate in that case.
# Tolerance of 5 frames applies to the fallback path only.
# ------------------------------------------------------------------------------
# check_integrity sets these globals so the report can include the specific count.
INTEGRITY_A_DROPS=0
INTEGRITY_B_DROPS=0

check_integrity() {
    local INFILE="$1"
    local ACTUAL="$2"
    local LABEL="$3"
    local DVGRAB_LOG="${4:-}"
    # Name of the global variable to populate with the drop count.
    # "Capture A" -> INTEGRITY_A_DROPS, "Capture B" -> INTEGRITY_B_DROPS.
    local DROP_VAR
    case "$LABEL" in
        *" A"*) DROP_VAR="INTEGRITY_A_DROPS" ;;
        *" B"*) DROP_VAR="INTEGRITY_B_DROPS" ;;
        *)      DROP_VAR="" ;;
    esac

    # --- Primary: dvgrab log ---
    if [[ -n "$DVGRAB_LOG" && -f "$DVGRAB_LOG" ]]; then
        local DROP_COUNT
        # Sum all lines from grep -c (handles multi-segment logs), strip CR.
        DROP_COUNT=$(grep -c "damaged frame" "$DVGRAB_LOG" 2>/dev/null \
            | tr -d '\r' | awk '{s+=$1} END{print s+0}')
        [ -n "$DROP_VAR" ] && printf -v "$DROP_VAR" '%s' "$DROP_COUNT"
        if [ "$DROP_COUNT" -eq 0 ]; then
            echo "  ${LABEL}: OK — no damaged frames in dvgrab log"
        else
            echo "  ${LABEL}: WARNING — ${DROP_COUNT} damaged frame(s) reported by dvgrab (FireWire transport errors)"
        fi
        return 0
    fi

    # --- Fallback: frame-count arithmetic ---
    echo "  ${LABEL}: (no dvgrab log — using frame-count estimate)"
    local TOLERANCE=5
    local ext EXPECTED MISSING
    ext="${INFILE##*.}"

    if [[ "${ext,,}" == "dv" ]]; then
        # Raw DV: fixed frame size of 120,000 bytes per NTSC frame.
        # File size / 120000 gives exact frame count with no decoding needed.
        # Any remainder indicates a partial frame (truncated capture).
        local FILESIZE REMAINDER
        FILESIZE=$(stat -c%s "$INFILE" 2>/dev/null || echo "0")
        REMAINDER=$(( FILESIZE % 120000 ))
        EXPECTED=$(( FILESIZE / 120000 ))

        if [ "$EXPECTED" -eq 0 ]; then
            echo "  ${LABEL}: expected frame count unavailable (could not stat file)"
            return 0
        fi

        if [ "$REMAINDER" -ne 0 ]; then
            echo "  ${LABEL}: WARNING — file size ${FILESIZE} is not a multiple of 120000 bytes"
            echo "  ${LABEL}: Partial frame at end of file — capture may have been truncated."
        fi
    else
        # MKV/AVI: nb_frames from container index, falling back to duration × fps.
        #
        # LIMITATION: Cannot detect duplicate frames (capture device repeating a
        # frame to fill a gap caused by USB buffer overrun).  Duplicated frames
        # leave the container frame count correct while silently degrading the
        # capture.  The signalstats YDIF metric will show anomalously low
        # inter-frame differences on duplicated frame pairs.
        local DURATION FPS
        DURATION=$(ffprobe -v error -select_streams v:0 \
            -show_entries format=duration \
            -of default=noprint_wrappers=1:nokey=1 "$INFILE" 2>/dev/null || echo "0")
        FPS=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=r_frame_rate \
            -of default=noprint_wrappers=1:nokey=1 "$INFILE" 2>/dev/null || echo "0/1")

        EXPECTED=$(awk -v d="$DURATION" -v f="$FPS" 'BEGIN {
            split(f, a, "/")
            if (a[2]+0 > 0) printf "%d", int(d * a[1] / a[2] + 0.5)
            else print "0"
        }')

        if [ "$EXPECTED" -eq 0 ] 2>/dev/null; then
            echo "  ${LABEL}: expected frame count unavailable (ffprobe could not read duration)"
            return 0
        fi
    fi

    # In sample mode ACTUAL is the number decoded from only the requested
    # interval, so compare it with that interval rather than the full file.
    if [[ -n "$SAMPLE_DURATION" ]]; then
        local SAMPLE_FPS SAMPLE_EXPECTED
        SAMPLE_FPS=$(probe_fps_decimal "$INFILE" || true)
        if [[ -n "$SAMPLE_FPS" ]]; then
            SAMPLE_EXPECTED=$(awk -v d="$SAMPLE_DURATION" -v f="$SAMPLE_FPS" \
                'BEGIN {printf "%d", int(d*f+0.5)}')
            (( SAMPLE_EXPECTED < EXPECTED )) && EXPECTED=$SAMPLE_EXPECTED
        fi
    fi

    MISSING=$(( EXPECTED - ACTUAL ))

    if [ "$MISSING" -le "$TOLERANCE" ]; then
        echo "  ${LABEL}: OK — ${ACTUAL} frames decoded, ${EXPECTED} expected (diff=${MISSING})"
        return 0
    else
        [ -n "$DROP_VAR" ] && printf -v "$DROP_VAR" '%s' "$MISSING"
        echo "  ${LABEL}: WARNING — ${ACTUAL} frames decoded, ${EXPECTED} expected — ${MISSING} frames missing"
        echo "  ${LABEL}: Possible dropped frames. Provide the dvgrab log for authoritative drop detection."
        return 1
    fi
}

# ------------------------------------------------------------------------------
# Helper: compute_psnrf INFILE OUTFILE LABEL
# Measures inter-field PSNRf (Peak Signal-to-Noise Ratio between the odd and
# even fields of each interlaced frame) for luma only.
#
# Method: split the luma plane, separate top/bottom fields, run psnr between
# them.  ffmpeg's psnr filter writes one stats line per frame to stats_file.
#
# A healthy interlaced Hi8 capture has both fields highly correlated (same
# tape content, decoded by the same head pass) and PSNRf stays well above
# PSNRF_DIP_THRESHOLD dB.  When a head clog, partial tape contact failure, or
# TBC line-repeat artifact corrupts one field, the two fields diverge and
# PSNRf drops sharply.  This detects subtle per-field degradation that does
# not produce a whole-frame YDIF spike (and is therefore missed by the main
# dropout detector).
#
# Output format (OUTFILE): one line per frame below PSNRF_DIP_THRESHOLD:
#   n:N  mse_avg:M  psnr_avg:P  pts_time:T
#   followed by a summary section at the end.
#
# The crop applied elsewhere is NOT applied here: the psnr filter
# graph uses extractplanes+field on the original decoded frames.  Head
# switching noise is in the bottom 8 lines but those lines are present in both
# fields and correlate well between them, so they do not inflate the dip count.
# Removing them would require an extra filter stage that complicates the graph
# without changing the diagnostic outcome.
#
# Respects SAMPLE_DURATION if set.
# ------------------------------------------------------------------------------
compute_psnrf() {
    local INFILE="$1"
    local OUTFILE="$2"
    local LABEL="$3"

    local DURATION_ARGS=()
    [ -n "$SAMPLE_DURATION" ] && DURATION_ARGS=(-t "$SAMPLE_DURATION")

    echo "  $LABEL: $INFILE"

    # psnr stats_file=- writes one line per frame to stdout in the form:
    #   n:N mse_avg:M mse_y:Y mse_u:U mse_v:V psnr_avg:P psnr_y:Y psnr_u:U psnr_v:V
    #
    # There is no pts_time field. An earlier version of this parser looked for
    # one and silently reported every dip at 00:00:00.000, which made the log
    # useless for the one thing it is for -- seeking to the frame. The time is
    # therefore derived from the frame number and the source frame rate, which
    # is exact here because the field filters emit one output frame per input
    # frame.
    #
    # Filter graph explanation:
    #   extractplanes=y        — extract only the Y (luma) plane; ignore chroma
    #   split[f][g]            — duplicate the luma stream
    #   [f]field=top[top]      — odd lines (field 1)
    #   [g]field=bottom[bot]   — even lines (field 2)
    #   [top][bot]psnr=...     — compute per-frame PSNR between the two fields
    #
    # stats_file=- routes frame stats to stdout; -f null - discards video output.
    # Needed to turn frame numbers into timestamps; probed once per file.
    local FPS_RAW FPS
    FPS_RAW=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
        -of default=nw=1:nk=1 "$INFILE" 2>/dev/null) || FPS_RAW=""
    FPS=$(awk -v r="$FPS_RAW" 'BEGIN {
        n = split(r, a, "/")
        printf "%.9f", (n == 2 && a[2] + 0 != 0) ? a[1] / a[2] : 0
    }')

    # shellcheck disable=SC2086
    local RAW_STATS
    RAW_STATS=$(ffmpeg -i "$INFILE" "${DURATION_ARGS[@]}" \
        -vf "extractplanes=y,split[f][g];[f]field=top[top];[g]field=bottom[bot];[top][bot]psnr=stats_file=-" \
        -f null - 2>/dev/null) || true

    if [ -z "$RAW_STATS" ]; then
        echo "  [WARN] PSNRf: no output from ffmpeg for $LABEL — skipping."
        printf "PSNRf analysis unavailable (ffmpeg produced no output).\n" > "$OUTFILE"
        return
    fi

    # Parse the raw stats in one awk pass.
    #
    # awk writes two kinds of output:
    #   - Per-frame dip lines (psnr_y < threshold) → OUTFILE via print > outfile
    #   - Summary section                           → OUTFILE via print > outfile
    #   - key=value metrics                         → stdout (for shell capture)
    #
    # Using awk's print > outfile redirection keeps the two output streams
    # cleanly separate without a second parse pass.
    awk -v threshold="$PSNRF_DIP_THRESHOLD" -v outfile="$OUTFILE" -v fps="$FPS" '
    BEGIN {
        n = 0; sum_psnr = 0; dips = 0; min_psnr = 9999
        print "PSNRf inter-field dips (psnr_y < " threshold " dB):" > outfile
    }
    {
        # Each psnr stats line is space-separated key:value pairs.
        psnr_y = ""; frame_n = ""
        for (i = 1; i <= NF; i++) {
            split($i, kv, ":")
            if (kv[1] == "psnr_y")   psnr_y  = kv[2] + 0
            if (kv[1] == "n")        frame_n  = kv[2] + 0
        }
        # Frame numbers start at 1, so the first frame is at time zero.
        pts = (fps > 0 && frame_n != "") ? (frame_n - 1) / fps : -1
        if (psnr_y == "" || psnr_y <= 0) next

        n++
        sum_psnr += psnr_y
        if (psnr_y < min_psnr) min_psnr = psnr_y

        if (psnr_y < threshold) {
            dips++
            # Format timestamp as HH:MM:SS.mmm for direct mpv seeking. A
            # frame rate that could not be read leaves the time unknown, and
            # saying so beats printing a fabricated 00:00:00.000.
            if (pts < 0) {
                printf "frame=%-6d  time=unavailable      psnr_y=%6.2f dB\n",
                    frame_n, psnr_y > outfile
            } else {
                h = int(pts / 3600)
                m = int((pts % 3600) / 60)
                s = pts % 60
                printf "frame=%-6d  time=%02d:%02d:%06.3f  psnr_y=%6.2f dB\n",
                    frame_n, h, m, s, psnr_y > outfile
            }
        }
    }
    END {
        mean_psnr = (n > 0) ? sum_psnr / n : 0
        actual_min = (n > 0) ? min_psnr : 0
        printf "\n--- PSNRf summary ---\n"                      > outfile
        printf "Frames analysed : %d\n",       n               > outfile
        printf "Mean PSNRf      : %.2f dB\n",  mean_psnr       > outfile
        printf "Min  PSNRf      : %.2f dB\n",  actual_min      > outfile
        printf "Dips below %ddB : %d frames\n", threshold, dips > outfile
        # key=value to stdout for the calling shell.
        printf "psnrf_mean=%.3f\npsnrf_min=%.3f\npsnrf_dips=%d\n",
            mean_psnr, actual_min, dips
    }
    ' <<< "$RAW_STATS"
}

# ------------------------------------------------------------------------------
# Helper: compute_histogram INFILE OUTFILE LABEL
# Decodes raw luma from INFILE, counts pixel values 0-255 with numpy,
# and writes the formatted histogram to OUTFILE.
# Respects SAMPLE_DURATION if set.
# ------------------------------------------------------------------------------
compute_histogram() {
    local INFILE="$1"
    local OUTFILE="$2"
    local LABEL="$3"

    local DURATION_ARGS=()
    [ -n "$SAMPLE_DURATION" ] && DURATION_ARGS=(-t "$SAMPLE_DURATION")

    echo "  $LABEL: $INFILE"

    # Write the Python histogram script to a temp file so the pipe + heredoc
    # interaction inside a function does not silently produce empty output.
    local PYSCRIPT
    PYSCRIPT=$(mktemp /tmp/vhs_hist_XXXXXX.py)
    cat > "$PYSCRIPT" << 'PYEOF'
import sys, numpy as np

outfile  = sys.argv[1]
hist     = np.zeros(256, dtype=np.int64)
buf_size = 4 * 1024 * 1024   # 4 MB chunks — avoids reading entire file into RAM

stdin = sys.stdin.buffer
while True:
    chunk = stdin.read(buf_size)
    if not chunk:
        break
    arr  = np.frombuffer(chunk, dtype=np.uint8)
    hist += np.bincount(arr, minlength=256)

total = int(hist.sum())

with open(outfile, "w") as fh:
    fh.write("Luma pixel histogram (Y=0-255, all pixels all frames)\n")
    fh.write(f"Total pixels counted: {total:,}\n")
    fh.write("\n")
    fh.write("Note: a spike at one value with near-zero neighbours indicates\n")
    fh.write("ADC clipping or quantisation.  A smooth rolloff at the bright\n")
    fh.write("end indicates genuine signal gradation with headroom.\n")
    fh.write("\n")
    fh.write(f"{'Y':>3}  {'Count':>17}  {'Pct':>6}  Bar (each # = 0.5%)\n")
    fh.write(f"{'---':>3}  {'---':>17}  {'---':>6}  --------------------\n")
    for v in range(256):
        count = int(hist[v])
        pct   = 100.0 * count / total if total else 0.0
        bar   = "#" * min(50, int(pct / 0.5))
        fh.write(f"{v:3d}  {count:17,}  {pct:6.2f}%  {bar}\n")

print(f"    Written: {outfile}")
PYEOF

    # extractplanes=y extracts the Y (luma) plane directly without any
    # colour range conversion.  The previous 'format=gray' filter applied
    # a studio-swing→full-range rescale (×255/219 ≈ 1.164) which caused
    # systematic gaps every 7 values in the histogram output — certain luma
    # values were never produced by the integer arithmetic of the rescaling.
    # extractplanes=y passes Y bytes through unchanged, giving a true 1:1
    # histogram of the actual encoded luma values.
    #
    # IMPORTANT: crop=720:472:0:0 removes the bottom 8 lines before histogram
    # accumulation for the same reason as the signalstats crop above — head
    # switching noise in the bottom lines would inflate the histogram at extreme
    # luma values and distort the bright-end distribution.
    # Do NOT remove this crop.
    # shellcheck disable=SC2086
    ffmpeg -i "$INFILE" "${DURATION_ARGS[@]}" \
        -vf "crop=720:472:0:0,extractplanes=y" \
        -f rawvideo -pix_fmt gray - 2>/dev/null \
    | python3 "$PYSCRIPT" "$OUTFILE"

    rm -f "$PYSCRIPT"
}

# ------------------------------------------------------------------------------
# Helper: find_peak FILE [START]
# Finds the timestamp (seconds) of the loudest audio transient within
# PEAK_WINDOW seconds of START in FILE.  Prints the absolute timestamp,
# or "NOT_FOUND" if no non-silent peak exists.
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
    TMPFILE=$(mktemp /tmp/vhs_peak_XXXXXX.txt)

    # astats/ametadata writes one Peak_level value per frame to TMPFILE.
    # stderr is suppressed; || true prevents set -e from firing on a
    # non-zero ffmpeg exit (e.g. truncated file).
    ffmpeg -ss "$START" -t "$PEAK_WINDOW" -i "$FILE" \
        -af "aresample=44100,astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.Overall.Peak_level:file=${TMPFILE}" \
        -vn -f null - 2>/dev/null || true

    local PEAK_TIME
    PEAK_TIME=$(awk '
        /pts_time:/ {
            split($0, a, "pts_time:")
            pts = a[2]
        }
        /lavfi.astats.Overall.Peak_level=/ {
            split($0, a, "=")
            val = a[2]
            if (val == "-inf") next
            val = val + 0
            if (!found || val > max_val) {
                max_val = val
                max_pts  = pts
                found    = 1
            }
        }
        END { if (found) print max_pts; else print "NOT_FOUND" }
    ' "$TMPFILE")

    rm -f "$TMPFILE"

    if [ -z "$PEAK_TIME" ] || [ "$PEAK_TIME" = "NOT_FOUND" ]; then
        echo "NOT_FOUND"
        return 0
    fi

    # Absolute timestamp = window start + relative peak time.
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

# Return the first video stream's actual average frame rate as a decimal.
# Alignment trims are measured in frames, so converting the audio time offset
# must use the rate of the specific log being trimmed rather than assuming
# NTSC 29.97 fps. For DV it is r_frame_rate: FFmpeg reports a raw DV stream's
# average rate as its 1/60000 time base, and DV runs at a constant rate.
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
# Step 1: Audio peak detection → frame offset  (two-file mode only)
# ------------------------------------------------------------------------------

# --histogram-only: skip Steps 1-6, run integrity check and histogram only.
if [ "$HISTOGRAM_ONLY" -eq 1 ]; then
    echo ""
    echo "========================================"
    echo "  HISTOGRAM-ONLY MODE"
    echo "========================================"
    if [ "$SINGLE_MODE" -eq 1 ]; then
        echo "  Capture : $A"
    else
        echo "  Capture A : $A"
        echo "  Capture B : $B"
    fi
    [ -n "$SAMPLE_DURATION" ] && echo "  *** SAMPLE MODE: first ${SAMPLE_DURATION}s only ***"
    echo ""

    # Check numpy before starting the expensive decode.
    if ! python3 -c "import numpy" 2>/dev/null; then
        echo "[ERROR] numpy is required for histogram computation."
        echo "        Install with: sudo apt install python3-numpy"
        exit 1
    fi

    # Integrity check: use ffprobe frame count directly (no signalstats log).
    # get_frame_count INFILE — returns the expected frame count.
    # For raw DV: file size / 120000 (exact, instantaneous, no ffprobe needed).
    # For other formats: nb_frames from container index, falling back to
    # duration * fps if not stored.
    get_frame_count() {
        local INFILE="$1"
        local ext="${INFILE##*.}"
        if [[ "${ext,,}" == "dv" ]]; then
            local FILESIZE
            FILESIZE=$(stat -c%s "$INFILE" 2>/dev/null || echo "0")
            echo $(( FILESIZE / 120000 ))
            return
        fi
        # Non-DV: try stored nb_frames first, fall back to duration*fps.
        local NB
        NB=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=nb_frames \
            -of default=noprint_wrappers=1:nokey=1 \
            "$INFILE" 2>/dev/null || echo "")
        if [[ "$NB" =~ ^[0-9]+$ ]] && [ "$NB" -gt 0 ]; then
            echo "$NB"
            return
        fi
        local DURATION FPS
        DURATION=$(ffprobe -v error -select_streams v:0 \
            -show_entries format=duration \
            -of default=noprint_wrappers=1:nokey=1 "$INFILE" 2>/dev/null || echo "0")
        FPS=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=r_frame_rate \
            -of default=noprint_wrappers=1:nokey=1 "$INFILE" 2>/dev/null || echo "0/1")
        awk -v d="$DURATION" -v f="$FPS" 'BEGIN {
            split(f, a, "/")
            if (a[2]+0 > 0) printf "%d", int(d * a[1] / a[2] + 0.5)
            else print "0"
        }'
    }

    echo "[1/2] Checking capture integrity..."
    FA=$(get_frame_count "$A")
    check_integrity "$A" "$FA" "Capture A" "$DVGRAB_LOG_A" || true
    if [ "$SINGLE_MODE" -eq 0 ]; then
        FB=$(get_frame_count "$B")
        check_integrity "$B" "$FB" "Capture B" "$DVGRAB_LOG_B" || true
    fi

    echo ""
    echo "[2/2] Computing luma pixel histogram..."
    compute_histogram "$A" "$W/luma_hist_a.txt" "Capture A"
    if [ "$SINGLE_MODE" -eq 0 ]; then
        compute_histogram "$B" "$W/luma_hist_b.txt" "Capture B"
    fi

    echo ""
    echo "Dark-end distribution (Y=0-35):"
    echo ""
    echo "--- Capture A ---"
    awk 'NR>6 && $1+0 <= 35 {print}' "$W/luma_hist_a.txt"
    if [ "$SINGLE_MODE" -eq 0 ]; then
        echo ""
        echo "--- Capture B ---"
        awk 'NR>6 && $1+0 <= 35 {print}' "$W/luma_hist_b.txt"
    fi
    echo ""
    echo "Bright-end distribution (Y=220-255):"
    echo ""
    echo "--- Capture A ---"
    awk 'NR>6 && $1+0 >= 220 {print}' "$W/luma_hist_a.txt"
    if [ "$SINGLE_MODE" -eq 0 ]; then
        echo ""
        echo "--- Capture B ---"
        awk 'NR>6 && $1+0 >= 220 {print}' "$W/luma_hist_b.txt"
    fi
    echo ""
    echo "Full histogram : $W/luma_hist_a.txt"
    [ "$SINGLE_MODE" -eq 0 ] && echo "               : $W/luma_hist_b.txt"
    echo ""
    echo "Done."
    exit 0
fi
PEAK_A="N/A"
PEAK_B="N/A"
OFFSET_FRAMES=0
SKIP_A=0
SKIP_B=0

if [ "$SINGLE_MODE" -eq 0 ]; then
echo ""
echo "Capture key:"
echo "  A = $A_NAME"
echo "  B = $B_NAME"
echo ""
if [[ -n "$ALIGNMENT_FILE" ]]; then
    echo "[1/6] Loading visually confirmed alignment..."

    # dual_compare.sh stores offset as left_time - right_time.  Reorient it
    # when capture A/B were supplied in the opposite order from left/right.
    # Positive A-B means A contains more material before the matching event;
    # negative means B does.
    alignment_values=$(python3 - "$ALIGNMENT_FILE" "$A" "$B" <<'PYEOF'
import json, os, sys

path, capture_a, capture_b = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    left = os.path.realpath(data["left_file"])
    right = os.path.realpath(data["right_file"])
    offset = float(data["offset"])
except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
    print(f"[ERROR] Invalid alignment.json: {exc}", file=sys.stderr)
    sys.exit(2)

a = os.path.realpath(capture_a)
b = os.path.realpath(capture_b)
if (a, b) == (left, right):
    oriented = offset
    order = "same"
elif (a, b) == (right, left):
    oriented = -offset
    order = "reversed"
else:
    print("[ERROR] alignment.json does not describe the selected captures.", file=sys.stderr)
    print(f"        JSON left : {left}", file=sys.stderr)
    print(f"        JSON right: {right}", file=sys.stderr)
    print(f"        Capture A : {a}", file=sys.stderr)
    print(f"        Capture B : {b}", file=sys.stderr)
    sys.exit(2)

print(f"{oriented:.9f}\t{data.get('aligned_at_secs', 'N/A')}\t{order}")
PYEOF
    ) || exit 1

    IFS=$'\t' read -r ALIGNMENT_OFFSET_SECONDS ALIGNMENT_AT ALIGNMENT_ORDER <<< "$alignment_values"
    FPS_A=$(probe_fps_decimal "$A" || true)
    FPS_B=$(probe_fps_decimal "$B" || true)
    [[ -n "$FPS_A" && -n "$FPS_B" ]] || {
        echo "[ERROR] Could not determine both frame rates for alignment.json." >&2
        exit 1
    }

    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 0 else 1)' "${ALIGNMENT_OFFSET_SECONDS}"; then
        OFFSET_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${ALIGNMENT_OFFSET_SECONDS}" "${FPS_A}")
        SKIP_A=$OFFSET_FRAMES
        SKIP_B=0
    else
        OFFSET_FRAMES=$(python3 -c 'import sys; print(round(abs(float(sys.argv[1])) * float(sys.argv[2])))' "${ALIGNMENT_OFFSET_SECONDS}" "${FPS_B}")
        SKIP_A=0
        SKIP_B=$OFFSET_FRAMES
    fi

    PEAK_A="not used"
    PEAK_B="not used"
    echo "  Alignment file : $ALIGNMENT_FILE"
    echo "  Confirmed at   : ${ALIGNMENT_AT}s"
    echo "  A-B offset     : ${ALIGNMENT_OFFSET_SECONDS}s (${OFFSET_FRAMES} frames)"
    echo "  Applied skips  : A=${SKIP_A} frames, B=${SKIP_B} frames"
    [[ "$ALIGNMENT_ORDER" == "same" ]] || echo "  Input order    : reversed from alignment.json (offset reoriented)"
else
echo "[1/6] Audio peak detection..."

if command -v python3 >/dev/null 2>&1; then
    PEAK_A=$(find_peak "$A")
    PEAK_B=$(find_peak "$B")

    echo "  Peak A: ${PEAK_A}s"
    echo "  Peak B: ${PEAK_B}s"

    if [ "$PEAK_A" != "NOT_FOUND" ] && [ "$PEAK_B" != "NOT_FOUND" ]; then
        FPS_A=$(probe_fps_decimal "$A" || true)
        FPS_B=$(probe_fps_decimal "$B" || true)
        if [ -z "$FPS_A" ] || [ -z "$FPS_B" ]; then
            confirm_continue "Could not determine one or both video frame rates. Per-frame logs will NOT be time-aligned."
            SKIP_A=0
            SKIP_B=0
        # Whichever file has its peak later in the file has more content before
        # the peak and must be trimmed so both logs start at the same tape position.
        # Convert the time difference using the frame rate of the log being trimmed.
        elif python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); sys.exit(0 if num(sys.argv[1]) >= num(sys.argv[2]) else 1)' "${PEAK_A}" "${PEAK_B}"; then
            OFFSET_FRAMES=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(abs(num(sys.argv[1]) - num(sys.argv[2])) * num(sys.argv[3])))' "${PEAK_A}" "${PEAK_B}" "${FPS_A}")
            SKIP_A=$OFFSET_FRAMES
            SKIP_B=0
            echo "  A has more content before peak (${PEAK_A}s vs ${PEAK_B}s); A log will be trimmed by ${OFFSET_FRAMES} frames at ${FPS_A} fps."
        else
            OFFSET_FRAMES=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(abs(num(sys.argv[1]) - num(sys.argv[2])) * num(sys.argv[3])))' "${PEAK_A}" "${PEAK_B}" "${FPS_B}")
            SKIP_A=0
            SKIP_B=$OFFSET_FRAMES
            echo "  B has more content before peak (${PEAK_B}s vs ${PEAK_A}s); B log will be trimmed by ${OFFSET_FRAMES} frames at ${FPS_B} fps."
        fi
    else
        confirm_continue "Peak detection failed (silent or unreadable audio in one or both files). Per-frame logs will NOT be time-aligned."
        SKIP_A=0
        SKIP_B=0
    fi
else
    confirm_continue "python3 not found; audio peak detection is unavailable. Per-frame logs will NOT be time-aligned."
    SKIP_A=0
    SKIP_B=0
fi
fi
else
    echo ""
    echo "[1/6] Audio peak detection... skipped (single-file mode)"
fi

# ------------------------------------------------------------------------------
# Step 2: Per-frame signalstats extraction
# ------------------------------------------------------------------------------
# signalstats outputs per-frame metadata via the metadata=print filter.
# Each frame produces a block written to stdout (file=-) in the form:
#   frame:N    pts:N    pts_time:T
#   lavfi.signalstats.YMIN=16
#   lavfi.signalstats.YMAX=235
#   lavfi.signalstats.YDIF=2.31
#   ... (one key per line)
#
# Note: YSTDDEV/USTDDEV/VSTDDEV are NOT available in this filter.
# Spatial luma range is approximated from YHIGH-YLOW (inter-quartile spread).
# Chroma noise is measured via UDIF/VDIF (temporal) and UAVG/VAVG variance.
# Additional fields captured:
#   VREP  - vertical repetition: how much each line resembles the one above.
#           High VREP = smeared/repeated lines (head clog, poor tape contact).
#   UMAX/UMIN/VMAX/VMIN - per-frame chroma range; (UMAX-UMIN + VMAX-VMIN)/2
#           measures chroma bandwidth.  S-Video should outperform composite
#           here; a deficit reveals internal processing or cabling problems.
#   Highlight texture variance - variance of YAVG on frames where YHIGH
#           exceeds HIGHLIGHT_YHIGH_THRESHOLD.  Near-zero variance = clipping
#           has compressed all texture out of bright frames.  Higher variance
#           = genuine tonal gradation is preserved in the highlights.
# ------------------------------------------------------------------------------
echo ""
if [ -n "$SAMPLE_DURATION" ]; then
    echo "[2/6] Extracting per-frame signalstats (sample: first ${SAMPLE_DURATION}s)..."
    DURATION_ARGS=(-t "$SAMPLE_DURATION")
else
    echo "[2/6] Extracting per-frame signalstats (full file)..."
    DURATION_ARGS=()
fi

echo "  Capture A: $A"
# shellcheck disable=SC2086
# IMPORTANT: crop=720:472:0:0 removes the bottom 8 lines of each frame before
# analysis.  Head switching noise appears in the bottom ~8 lines of DV-encoded
# content and causes spurious YDIF spikes, elevated YMAX, and inflated dropout
# counts if not masked.  Do NOT remove or simplify this crop — without it quality
# metrics are corrupted by head switching artefacts that are not representative
# of picture content.
ffmpeg -i "$A" "${DURATION_ARGS[@]}" \
    -vf "crop=720:472:0:0,signalstats,metadata=print:file=-" \
    -f null - 2>/dev/null \
    | grep -E "(^frame:|lavfi\.signalstats\.)" > "$W/a_stats.log" || true

if [ ! -s "$W/a_stats.log" ]; then
    echo "[ERROR] No signalstats output for capture A. Check that ffmpeg supports the signalstats filter."
    exit 1
fi

if [ "$SINGLE_MODE" -eq 0 ]; then
echo "  Capture B: $B"
# shellcheck disable=SC2086
# IMPORTANT: crop=720:472:0:0 — see capture A comment above.
ffmpeg -i "$B" "${DURATION_ARGS[@]}" \
    -vf "crop=720:472:0:0,signalstats,metadata=print:file=-" \
    -f null - 2>/dev/null \
    | grep -E "(^frame:|lavfi\.signalstats\.)" > "$W/b_stats.log" || true

if [ ! -s "$W/b_stats.log" ]; then
    echo "[ERROR] No signalstats output for capture B. Check that ffmpeg supports the signalstats filter."
    exit 1
fi
fi

# When alignment.json supplies the frame relationship, independently test that
# relationship in windows distributed from the beginning to the end of the
# analysed material.  This is deliberately based on several signalstats
# features rather than encoded pixels: independent analog-to-DV conversions
# will never be pixel-identical, while their scene brightness, chroma and
# temporal-change signatures should still correlate strongly at the right lag.
ALIGNMENT_CHECK_RESULT="NOT_RUN"
if [[ "$SINGLE_MODE" -eq 0 && -n "$ALIGNMENT_FILE" ]]; then
    echo ""
    echo "[Alignment check] Cross-correlating distributed content windows..."
    expected_delta=$(( SKIP_B - SKIP_A ))
    python3 - "$W/a_stats.log" "$W/b_stats.log" "$expected_delta" \
        "$W/alignment_check.txt" "${SAMPLE_DURATION:-}" "$A_NAME" "$B_NAME" <<'PYEOF'
import math
import sys

log_a, log_b, expected_s, output, sample_duration, name_a, name_b = sys.argv[1:]
expected = int(expected_s)       # corresponding B frame minus A frame
radius = 10
feature_names = ("YAVG", "YLOW", "YHIGH", "UAVG", "VAVG", "YDIF", "UDIF", "VDIF")

def parse(path):
    rows, row = [], None
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if line.startswith("frame:"):
                if row is not None:
                    rows.append(row)
                row = {}
            elif row is not None and line.startswith("lavfi.signalstats."):
                key, _, value = line.strip().partition("=")
                try:
                    row[key.rsplit(".", 1)[-1]] = float(value)
                except ValueError:
                    pass
    if row is not None:
        rows.append(row)
    return rows

def pearson(xs, ys):
    n = min(len(xs), len(ys))
    if n < 30:
        return None
    mx = sum(xs[:n]) / n
    my = sum(ys[:n]) / n
    dx = [x - mx for x in xs[:n]]
    dy = [y - my for y in ys[:n]]
    vx = sum(x*x for x in dx)
    vy = sum(y*y for y in dy)
    if vx < 1e-9 or vy < 1e-9:
        return None
    return sum(x*y for x, y in zip(dx, dy)) / math.sqrt(vx*vy)

def score_window(a, b, a0, delta, length):
    b0 = a0 + delta
    if a0 < 0 or b0 < 0 or a0 + length > len(a) or b0 + length > len(b):
        return None
    scores = []
    for name in feature_names:
        xs = [r.get(name, 0.0) for r in a[a0:a0+length]]
        ys = [r.get(name, 0.0) for r in b[b0:b0+length]]
        value = pearson(xs, ys)
        if value is not None:
            scores.append(value)
    return sum(scores) / len(scores) if scores else None

a = parse(log_a)
b = parse(log_b)
usable = min(len(a), len(b)) - abs(expected) - radius
window = min(900, max(180, usable // 20))   # about 6-30 seconds for NTSC DV
window_count = min(12, max(3, usable // max(window, 1)))
span = max(0, usable - window - radius * 2)
anchors = [radius + round(i * span / max(window_count - 1, 1))
           for i in range(window_count)]

rows = []
for anchor in anchors:
    candidates = []
    for delta in range(expected - radius, expected + radius + 1):
        value = score_window(a, b, anchor, delta, window)
        if value is not None:
            candidates.append((value, delta))
    if not candidates:
        rows.append((anchor, None, None, None))
        continue
    candidates.sort(reverse=True)
    best_score, best_delta = candidates[0]
    expected_score = next((s for s, d in candidates if d == expected), None)
    rows.append((anchor, best_delta, best_score, expected_score))

# A score below 0.75 usually means a static/faded window whose aggregate
# signalstats do not contain enough variation to resolve a frame lag reliably.
informative = [r for r in rows if r[2] is not None and r[2] >= 0.75]
mismatches = [r for r in informative if abs(r[1] - expected) > 1]
boundary = [r for r in informative if abs(r[1] - expected) == radius]
if len(informative) < 3:
    result = "INCONCLUSIVE"
elif mismatches or boundary:
    result = "WARNING"
else:
    result = "PASS"

with open(output, "w", encoding="utf-8") as fh:
    fh.write("Alignment Consistency Check\n")
    fh.write(f"  A = {name_a}\n")
    fh.write(f"  B = {name_b}\n")
    fh.write("  Method: distributed cross-correlation of per-frame signalstats\n")
    fh.write(f"  Expected relationship: B frame = A frame + {expected}\n")
    fh.write(f"  Search range: {expected-radius} to {expected+radius} frames\n")
    fh.write(f"  Windows: {len(rows)} x {window} frames")
    if sample_duration:
        fh.write(f" (limited by --sample {sample_duration})")
    fh.write("\n\n")
    fh.write("  A time       Best B-A   Score   Expected-score   Assessment\n")
    fh.write("  ----------   --------   -----   --------------   ----------\n")
    for anchor, delta, score, expected_score in rows:
        seconds = anchor / 29.97002997
        hh = int(seconds // 3600)
        mm = int(seconds % 3600 // 60)
        ss = seconds % 60
        tc = f"{hh:02d}:{mm:02d}:{ss:06.3f}"
        if score is None:
            fh.write(f"  {tc}   {'N/A':>8}   {'N/A':>5}   {'N/A':>14}   inconclusive\n")
            continue
        assessment = "consistent" if abs(delta-expected) <= 1 else "OFFSET CHANGED"
        if score < 0.75:
            assessment = "weak content signature"
        ex_text = "N/A" if expected_score is None else f"{expected_score:.3f}"
        fh.write(f"  {tc}   {delta:>+8d}   {score:5.3f}   {ex_text:>14}   {assessment}\n")
    fh.write("\n")
    fh.write(f"  Informative windows: {len(informative)} / {len(rows)}\n")
    fh.write(f"  Result: {result}\n")
    if result == "PASS":
        fh.write("  The supplied offset appears consistent across the analysed video.\n")
    elif result == "WARNING":
        fh.write("  The best frame relationship changes in one or more windows.\n")
        fh.write("  Paired metrics after the first change may not compare matching content.\n")
    else:
        fh.write("  Too few windows contained a strong signature to validate alignment.\n")

print(f"  Expected B-A frame relationship: {expected:+d}")
for anchor, delta, score, _ in rows:
    if score is not None and score >= 0.75:
        print(f"  {anchor/29.97002997:8.1f}s: best {delta:+d} frames (score {score:.3f})")
print(f"  Result: {result}")
print(f"  Details: {output}")
print(f"RESULT={result}")
PYEOF
    ALIGNMENT_CHECK_RESULT=$(awk '/^  Result:/{print $2}' "$W/alignment_check.txt" | tail -n 1)
    if [[ "$ALIGNMENT_CHECK_RESULT" == "WARNING" ]]; then
        confirm_continue "Alignment changes across the video. Paired results after a change may be invalid."
    elif [[ "$ALIGNMENT_CHECK_RESULT" == "INCONCLUSIVE" ]]; then
        echo "  [WARN] Alignment could not be validated in enough windows; paired results require visual caution."
    fi
fi

# ------------------------------------------------------------------------------
# Step 2b: Audio quality metrics (AFM carrier-distortion detection)
# ------------------------------------------------------------------------------
# Runs on the original (un-trimmed) files so the full tape duration is assessed.
# Audio alignment is not required — each camcorder is measured independently.
# Results are stored as key=value strings in AAM_A / AAM_B and written to
# audio_metrics_a.txt / audio_metrics_b.txt in the output directory.
#
# Note: AFM dropout-as-silence is NOT detected here.  On a tape recorded over
# many months with long quiet passages, silence-based dropout detection produces
# an excessive number of false positives.  Since Hi8 AFM audio is depth-
# multiplexed below the video signal, clean video is also a strong indicator
# that the underlying AFM layer is intact.  The video dropout detector (Step 4)
# already captures the cases that matter most.
# ------------------------------------------------------------------------------
echo ""
echo "[2b/6] Analysing audio quality (AFM carrier-distortion detection, K=${AUDIO_CRACKLE_K})..."

AAM_A=$(compute_audio_metrics "$A" "$W/audio_metrics_a.txt" "Capture A")
if [ "$SINGLE_MODE" -eq 0 ]; then
    AAM_B=$(compute_audio_metrics "$B" "$W/audio_metrics_b.txt" "Capture B")
fi

# get_audio KEY METRICS_STRING — extract a named audio metric value.
# Mirrors the get() helper used for video metrics.
get_audio() { echo "$2" | grep "^$1=" | cut -d= -f2; }

# Extract A audio metrics (always needed).
AU_RMS_A=$(get_audio audio_rms_mean        "$AAM_A")
AU_SD_A=$(get_audio  audio_rms_stddev      "$AAM_A")
AU_CRK_A=$(get_audio audio_crackle_windows "$AAM_A")
AU_TOT_A=$(get_audio audio_total_windows   "$AAM_A")
AU_PK_A=$(get_audio  audio_peak_max        "$AAM_A")
AU_DCL_A=$(get_audio audio_dc_L            "$AAM_A")
AU_DCR_A=$(get_audio audio_dc_R            "$AAM_A")
AU_IMB_A=$(get_audio audio_level_imbalance "$AAM_A")
AU_ST_A=$(get_audio  audio_has_stereo      "$AAM_A")
AU_RMS_L_A=$(get_audio audio_rms_L         "$AAM_A")
AU_RMS_R_A=$(get_audio audio_rms_R         "$AAM_A")
AU_PK_L_A=$(get_audio  audio_peak_L        "$AAM_A")
AU_PK_R_A=$(get_audio  audio_peak_R        "$AAM_A")
AU_SILCH_A=$(get_audio audio_silent_channel "$AAM_A")

if [ "$SINGLE_MODE" -eq 0 ]; then
    AU_RMS_B=$(get_audio audio_rms_mean        "$AAM_B")
    AU_SD_B=$(get_audio  audio_rms_stddev      "$AAM_B")
    AU_CRK_B=$(get_audio audio_crackle_windows "$AAM_B")
    AU_TOT_B=$(get_audio audio_total_windows   "$AAM_B")
    AU_PK_B=$(get_audio  audio_peak_max        "$AAM_B")
    AU_IMB_B=$(get_audio audio_level_imbalance "$AAM_B")
    AU_ST_B=$(get_audio  audio_has_stereo      "$AAM_B")
    AU_RMS_L_B=$(get_audio audio_rms_L         "$AAM_B")
    AU_RMS_R_B=$(get_audio audio_rms_R         "$AAM_B")
    AU_PK_L_B=$(get_audio  audio_peak_L        "$AAM_B")
    AU_PK_R_B=$(get_audio  audio_peak_R        "$AAM_B")
    AU_SILCH_B=$(get_audio audio_silent_channel "$AAM_B")
fi

# skip_frames LOG SKIP OUTFILE
# Strips the first SKIP frame blocks from LOG and writes the rest to OUTFILE.
skip_frames() {
    local LOG="$1"
    local SKIP="$2"
    local OUT="$3"
    if [ "$SKIP" -eq 0 ]; then
        cp "$LOG" "$OUT"
        return
    fi
    local START_LINE
    START_LINE=$(grep -n "^frame:" "$LOG" \
        | awk -v skip="$SKIP" -F: 'NR == skip+1 {print $1}')
    if [ -z "$START_LINE" ]; then
        : > "$OUT"
    else
        tail -n "+${START_LINE}" "$LOG" > "$OUT"
    fi
}

count_frames() {
    grep -c "^frame:" "$1" 2>/dev/null || echo 0
}

# ------------------------------------------------------------------------------
# Step 2c: PSNRf inter-field analysis
# ------------------------------------------------------------------------------
# Computes per-frame PSNR between the odd and even fields of each interlaced
# frame (luma only).  A healthy Hi8 capture has both fields highly correlated;
# head clogs, tracking failures, and partial tape contact cause field
# divergence -- a PSNRf dip -- that the YDIF-based dropout detector (Step 4)
# may miss because the damage is field-level rather than frame-level.
#
# Output: psnrf_a.log / psnrf_b.log in the output directory.
# Each file lists frames where psnr_y < PSNRF_DIP_THRESHOLD dB with their
# timecodes (HH:MM:SS.mmm), suitable for direct use as mpv seek targets.
# A summary section at the end of each file gives mean, min, and dip count.
#
# The shell variables PSNRF_A / PSNRF_B hold the key=value summary metrics
# (psnrf_mean, psnrf_min, psnrf_dips) for inclusion in the report.
# ------------------------------------------------------------------------------
echo ""
echo "[2c/6] Computing PSNRf inter-field analysis (threshold: ${PSNRF_DIP_THRESHOLD} dB)..."

PSNRF_A=$(compute_psnrf "$A" "$W/psnrf_a.log" "Capture A")
if [ "$SINGLE_MODE" -eq 0 ]; then
    PSNRF_B=$(compute_psnrf "$B" "$W/psnrf_b.log" "Capture B")
fi

# Extract PSNRf summary metrics for the report.
#
# Must not fail the run. The script is under "set -euo pipefail", so a grep
# that matches nothing takes the whole pipeline down with it, and the
# assignment that calls this would abort the script silently at that line.
# That is exactly what happens when analysis produced no metrics -- the case
# the caller already handles by reporting N/A. Absence is answered with an
# empty string, and the caller decides what to print.
get_psnrf() {
    local value
    value=$(printf '%s\n' "$2" | grep "^$1=" | cut -d= -f2) || value=""
    printf '%s' "$value"
}

PSNRF_MEAN_A=$(get_psnrf psnrf_mean "$PSNRF_A")
PSNRF_MIN_A=$(get_psnrf  psnrf_min  "$PSNRF_A")
PSNRF_DIPS_A=$(get_psnrf psnrf_dips "$PSNRF_A")

if [ "$SINGLE_MODE" -eq 0 ]; then
    PSNRF_MEAN_B=$(get_psnrf psnrf_mean "$PSNRF_B")
    PSNRF_MIN_B=$(get_psnrf  psnrf_min  "$PSNRF_B")
    PSNRF_DIPS_B=$(get_psnrf psnrf_dips "$PSNRF_B")
fi

# ------------------------------------------------------------------------------
# Step 3: Align logs  (two-file mode only)
# In single-file mode no aligned log is created; ALIGNED_A points directly
# to a_stats.log so downstream steps need no special-casing.
# ------------------------------------------------------------------------------
if [ "$SINGLE_MODE" -eq 0 ]; then
echo ""
echo "[3/6] Aligning logs (SKIP_A=${SKIP_A} frames, SKIP_B=${SKIP_B} frames)..."

skip_frames "$W/a_stats.log" "$SKIP_A" "$W/a_aligned.log"
skip_frames "$W/b_stats.log" "$SKIP_B" "$W/b_aligned.log"

count_frames() {
    grep -c "^frame:" "$1" 2>/dev/null || echo 0
}

FRAMES_A=$(count_frames "$W/a_aligned.log")
FRAMES_B=$(count_frames "$W/b_aligned.log")

if [ "$FRAMES_A" -ne "$FRAMES_B" ]; then
    if [ "$FRAMES_A" -lt "$FRAMES_B" ]; then
        SHORTER="$FRAMES_A"
        LONGER_LOG="$W/b_aligned.log"
        echo "  A is shorter ($FRAMES_A frames); trimming B to match."
    else
        SHORTER="$FRAMES_B"
        LONGER_LOG="$W/a_aligned.log"
        echo "  B is shorter ($FRAMES_B frames); trimming A to match."
    fi
    TRIM_LINE=$(grep -n "^frame:" "$LONGER_LOG" \
        | awk -v n="$SHORTER" -F: 'NR == n+1 {print $1}')
    if [ -n "$TRIM_LINE" ]; then
        TRIM_LINE=$((TRIM_LINE - 1))
        head -n "$TRIM_LINE" "$LONGER_LOG" > "${LONGER_LOG}.tmp" \
            && mv "${LONGER_LOG}.tmp" "$LONGER_LOG"
    fi
fi

ALIGNED_A="$W/a_aligned.log"
ALIGNED_B="$W/b_aligned.log"

else
    echo ""
    echo "[3/6] Aligning logs... skipped (single-file mode)"
    # In single-file mode there is nothing to align or trim, so no separate
    # aligned log is created.  Point ALIGNED_A directly at a_stats.log.
    ALIGNED_A="$W/a_stats.log"
fi

# ------------------------------------------------------------------------------
# Step 4: Dropout / spike detection
#
# Two complementary detectors run against each aligned signalstats log:
#
# YDIF-spike detector (ported from detect_dropouts_v2.py, YDIF-spike mode):
#   A genuine single-frame dropout or brightness spike produces TWO consecutive
#   high-YDIF frames (bad frame vs previous, then return frame vs bad).
#   A scene cut produces only ONE high-YDIF frame; the two-consecutive
#   requirement suppresses cuts without YMIN/YMAX checks.
#   An additional YAVG-deviation check suppresses fast camera motion.
#
# Flash+blank detector (ported from detect_dropouts_v2.py, YAVG mode):
#   Detects multi-frame signal loss via whole-frame mean luma (YAVG):
#     Flash frames:  YAVG > FLASH_THRESHOLD (FM carrier overload)
#     Blank frames:  YAVG < BLANK_THRESHOLD (TRV330 blue mute / signal loss)
#   flash+blank = flash (≤MAX_FLASH_FRAMES) followed by a genuine blank.
#   blank-only  = sub-threshold blank without a preceding flash.
#   Flash-only events (no blank) are suppressed as scene content.
#   This catches real TRV330 dropouts that the YDIF detector misses because
#   the signal loss is a sustained YAVG event, not a single-frame YDIF spike.
#
# Output format: FRAME  TIME(HH:MM:SS.mmm)  YDIF  YMIN  YMAX  YAVG  TYPE
# ------------------------------------------------------------------------------
FLASH_THRESHOLD=140   # YAVG above this = flash frame (FM carrier overload)
BLANK_THRESHOLD=50    # YAVG below this = blank frame (signal loss / blue mute)
MAX_FLASH_FRAMES=10   # max consecutive flash frames; more = sustained bright content
FLASH_MERGE_GAP=5     # merge flash+blank events within this many frames
FLASH_MIN_FRAMES=3    # minimum frames for a flash+blank event

echo ""
echo "[4/6] Detecting dropouts (YDIF threshold: ${DROPOUT_YDIF_THRESHOLD}, YAVG dev min: ${DROPOUT_YAVG_DEV_MIN}; flash/blank YAVG ${FLASH_THRESHOLD}/${BLANK_THRESHOLD})..."

extract_dropouts() {
    local LOG="$1"
    local OUT="$2"
    awk -v thresh="$DROPOUT_YDIF_THRESHOLD" \
        -v yavg_dev_min="$DROPOUT_YAVG_DEV_MIN" \
        -v flash="$FLASH_THRESHOLD" \
        -v blank="$BLANK_THRESHOLD" \
        -v max_flash="$MAX_FLASH_FRAMES" \
        -v merge_gap="$FLASH_MERGE_GAP" \
        -v min_frames="$FLASH_MIN_FRAMES" '
        # Collect per-frame signalstats into parallel arrays.
        /^frame:/ {
            if (cur_frame != "") {
                f_num[idx]  = cur_frame
                f_ydif[idx] = ydif  + 0
                f_ymin[idx] = ymin  + 0
                f_ymax[idx] = ymax  + 0
                f_yavg[idx] = yavg  + 0
                idx++
            }
            split($1, a, ":")
            cur_frame = a[2]
            ydif = 0; ymin = ""; ymax = ""; yavg = ""
        }
        /^lavfi\.signalstats\.YDIF=/  { split($0, a, "="); ydif = a[2] + 0 }
        /^lavfi\.signalstats\.YMIN=/  { split($0, a, "="); ymin = a[2] + 0 }
        /^lavfi\.signalstats\.YMAX=/  { split($0, a, "="); ymax = a[2] + 0 }
        /^lavfi\.signalstats\.YAVG=/  { split($0, a, "="); yavg = a[2] + 0 }
        END {
            if (cur_frame != "") {
                f_num[idx]  = cur_frame
                f_ydif[idx] = ydif  + 0
                f_ymin[idx] = ymin  + 0
                f_ymax[idx] = ymax  + 0
                f_yavg[idx] = yavg  + 0
                idx++
            }

            # --- YDIF-spike detector ---
            # Two-consecutive-spike test; i is the candidate bad frame.
            for (i = 1; i < idx - 1; i++) {
                if (f_ydif[i] >= thresh && f_ydif[i+1] >= thresh) {
                    if (i + 2 < idx && f_ydif[i+2] >= thresh)
                        continue
                    prev_yavg    = f_yavg[i-1]
                    next_yavg    = f_yavg[i+1]
                    neighbour_avg = (prev_yavg + next_yavg) / 2.0
                    dev = f_yavg[i] - neighbour_avg
                    if (dev < 0) dev = -dev
                    if (dev < yavg_dev_min)
                        continue
                    t = f_num[i] / 29.97
                    h = int(t / 3600); m = int((t % 3600) / 60); s = t % 60
                    printf "frame=%-6d  time=%02d:%02d:%06.3f  YDIF=%-7.2f  YMIN=%-4d  YMAX=%-4d  YAVG=%-7.3f  type=spike\n",
                        f_num[i], h, m, s, f_ydif[i], f_ymin[i], f_ymax[i], f_yavg[i]
                    i++
                }
            }

            # --- Flash+blank (YAVG-mode) detector ---
            # Mark anomalous frames
            for (i = 0; i < idx; i++)
                anom[i] = (f_yavg[i] > flash || f_yavg[i] < blank) ? 1 : 0

            # Merge short gaps between anomalous runs
            i = 0
            while (i < idx) {
                if (anom[i] == 1) {
                    j = i
                    while (j < idx && anom[j] == 1) j++
                    gap_end = j
                    while (gap_end < idx && anom[gap_end] == 0) gap_end++
                    if (gap_end < idx && (gap_end - j) <= merge_gap)
                        for (k = j; k < gap_end; k++) anom[k] = 1
                    i = j
                } else { i++ }
            }

            # Collect runs and classify
            i = 0
            while (i < idx) {
                if (anom[i] == 1) {
                    start = i
                    while (i < idx && anom[i] == 1) i++
                    end = i - 1
                    fc = end - start + 1
                    if (fc >= min_frames) {
                        flash_count = 0; has_blank = 0
                        peak_yavg = 0; min_yavg = 999
                        for (k = start; k <= end; k++) {
                            if (f_yavg[k] > flash) flash_count++
                            if (f_yavg[k] < blank) has_blank = 1
                            if (f_yavg[k] > peak_yavg) peak_yavg = f_yavg[k]
                            if (f_yavg[k] < min_yavg)  min_yavg  = f_yavg[k]
                        }
                        if (has_blank) {
                            etype = (flash_count > 0 && flash_count <= max_flash) \
                                ? "flash+blank" : "blank"
                            t = f_num[start] / 29.97
                            h = int(t / 3600); m = int((t % 3600) / 60); s = t % 60
                            printf "frame=%-6d  time=%02d:%02d:%06.3f  YDIF=%-7s  YMIN=%-4s  YMAX=%-4s  YAVG=%-7.3f  type=%s  frames=%d\n",
                                f_num[start], h, m, s, "n/a", "n/a", "n/a", min_yavg, etype, fc
                        }
                        # flash-only (no blank): suppress
                    }
                } else { i++ }
            }
        }
    ' "$LOG" > "$OUT"
    echo "  $(wc -l < "$OUT") dropout/spike/flash+blank frames found → $OUT"
}

extract_dropouts "$ALIGNED_A" "$W/dropouts_a.txt"
if [ "$SINGLE_MODE" -eq 0 ]; then
    extract_dropouts "$ALIGNED_B" "$W/dropouts_b.txt"
fi

# ------------------------------------------------------------------------------
# Step 5: Compute summary metrics and write report
# ------------------------------------------------------------------------------
# For each aligned log compute:
#   - Total frames
#   - Mean and stddev of YDIF        (temporal luma noise)
#   - Mean UDIF, VDIF                (temporal chroma noise)
#   - Mean YHIGH-YLOW                (spatial luma detail proxy)
#   - Chroma bias: sqrt((Uavg-128)²+(Vavg-128)²)  (composite colour bleed)
#   - Luma clip count                (YMIN<=16 or YMAX=255)
#   Note: dropout count is taken from dropouts_a/b.txt (computed in Step 4).
# ------------------------------------------------------------------------------
echo ""
echo "[5/6] Computing quality metrics and writing report..."

compute_metrics() {
    local LOG="$1"
    awk -v clip_yhigh="$CLIP_YHIGH_THRESHOLD" \
        -v hi_yhigh="$HIGHLIGHT_YHIGH_THRESHOLD" '
        BEGIN {
            # Explicitly initialise all accumulators and counters to zero.
            # awk defaults uninitialised variables to 0/empty, but explicit
            # initialisation guards against any future awk implementation
            # differences and makes the intent clear.
            n = 0
            sum_ydif = 0;  sum_ydif2 = 0
            sum_udif = 0;  sum_vdif  = 0
            sum_yspread = 0
            sum_uavg = 0;  sum_vavg  = 0
            sum_yavg = 0;  sum_ymax  = 0
            clips = 0
            true_clips = 0; widespread_clips = 0; below_black = 0
            n_clip = 0;    n_noclip = 0
            sum_ydif_clip = 0;    sum_ydif_noclip = 0
            sum_yhigh_clip = 0;   sum_ylow_clip = 0
            sum_yavg_clip = 0;    sum_yspread_noclip = 0
            ymax_trueclip = 0;    ymax_superwhite = 0
            ymax_high = 0;        ymax_midhigh = 0
            ymax_midlow = 0;      ymax_low = 0
            yavg_bright = 0;      yavg_midhigh = 0
            yavg_midlow = 0;      yavg_dark = 0
            sum_vrep = 0;         sum_chroma_range = 0
            hl_n = 0;  hl_sum = 0;  hl_sum2 = 0
        }
        /^frame:/ {
            # On seeing a new frame header, flush the signalstats that
            # were accumulated for the PREVIOUS frame.  YDIF is a
            # frame-to-frame difference so skip it on the first frame.
            # All other stats use current-frame values and are always valid.
            if (n > 0) {
                ydif_val = ydif + 0
                sum_ydif  += ydif_val;  sum_ydif2 += ydif_val * ydif_val

                udif_val  = udif  + 0;  vdif_val  = vdif  + 0
                # Spatial luma spread: inter-quartile range YHIGH-YLOW.
                yspread   = (yhigh + 0) - (ylow + 0)
                uavg_val  = uavg  + 0;  vavg_val  = vavg  + 0
                ymin_val  = ymin  + 0;  ymax_val  = ymax  + 0
                yavg_val  = yavg  + 0;  yhigh_val = yhigh + 0
                ylow_val  = ylow  + 0

                sum_udif    += udif_val;  sum_vdif    += vdif_val
                sum_yspread += yspread;   sum_uavg    += uavg_val
                sum_vavg    += vavg_val;  sum_yavg    += yavg_val
                sum_ymax    += ymax_val

                # 8-bit luma range: 0-255.  For captured DV:
                # is_true_clip: YMAX=255, the hard ceiling — no higher value
                #   can exist; pixels at this value are indistinguishable from
                #   each other (information lost).
                # is_below_black: YMIN<16 — strictly below the nominal DV
                #   black level.  Values 0-15 can occur from tape noise or
                #   AGC pushing the signal below the black floor.
                #   Values of exactly 16 are legal DV black and are fine.
                # is_any_clip: either of the above.
                is_true_clip       = (ymax_val >= 255)
                is_below_black     = (ymin_val < 16)
                is_any_clip        = (is_true_clip || is_below_black)
                # is_widespread_clip: YHIGH>=clip_yhigh means 25%+ of the
                # frame is at or above nominal white.  The ymax_val >= 250
                # guard avoids false positives where YHIGH is elevated by
                # dense midtone content without genuine near-ceiling signal.
                is_widespread_clip = (yhigh_val >= clip_yhigh && ymax_val >= 250)

                if (is_any_clip)        clips++
                if (is_true_clip)       true_clips++
                if (is_below_black)     below_black++
                if (is_widespread_clip) widespread_clips++

                # Clip-conditioned stats split on YHIGH threshold.
                # Accumulate YHIGH histogram (bucket width 5) on clipping frames
                # to derive a data-driven curves knee for post-processing.
                if (is_widespread_clip) {
                    n_clip++
                    sum_ydif_clip   += ydif_val
                    sum_yhigh_clip  += yhigh_val
                    sum_ylow_clip   += ylow_val
                    sum_yavg_clip   += yavg_val
                    bucket = int(yhigh_val / 5) * 5
                    yhigh_hist[bucket]++
                } else {
                    n_noclip++
                    sum_ydif_noclip    += ydif_val
                    sum_yspread_noclip += yspread
                }

                # YMAX distribution buckets — all values 0-255 are valid
                # displayable signal.  The only hard boundary is 255 itself,
                # where 8-bit encoding is exhausted and adjacent values are
                # indistinguishable (information lost).
                #   true clip   : YMAX = 255         (8-bit ceiling; info lost)
                #   bright      : 236 <= YMAX < 255  (very bright but not clipped)
                #   high        : 200 <= YMAX <= 235
                #   mid-high    : 175 <= YMAX < 200
                #   mid-low     : 128 <= YMAX < 175
                #   low         : YMAX < 128
                if      (ymax_val >= 255) ymax_trueclip++
                else if (ymax_val >= 236) ymax_superwhite++
                else if (ymax_val >= 200) ymax_high++
                else if (ymax_val >= 175) ymax_midhigh++
                else if (ymax_val >= 128) ymax_midlow++
                else                      ymax_low++

                # YAVG distribution buckets.
                if      (yavg_val >= 160) yavg_bright++
                else if (yavg_val >= 128) yavg_midhigh++
                else if (yavg_val >=  96) yavg_midlow++
                else                      yavg_dark++

                # VREP: vertical line repetition.  High values indicate head
                # clog, tape damage, or signal smearing.  Accumulated for mean.
                # Chroma range: mean half-sum of U and V excursion per frame.
                # (UMAX-UMIN + VMAX-VMIN)/2.  Higher = more chroma bandwidth
                # retained.  S-Video should show a wider range than composite.
                sum_vrep         += vrep + 0
                sum_chroma_range += ((umax+0)-(umin+0)+(vmax+0)-(vmin+0))/2

                # Highlight texture: variance of YAVG on frames whose YHIGH
                # (75th-percentile luma) exceeds hi_yhigh.  Measures whether
                # tonal gradation survives in highlight-dominated frames.
                # A clipping camcorder compresses all detail toward a flat
                # ceiling, yielding near-zero variance; a camcorder with
                # headroom shows real variation.
                if (yhigh_val >= hi_yhigh) {
                    hl_n++
                    hl_sum  += yavg_val
                    hl_sum2 += yavg_val * yavg_val
                }
            }
            n++
            ydif=""; udif=""; vdif=""
            yhigh=""; ylow=""; ymin=""; ymax=""
            uavg=""; vavg=""; yavg=""
            vrep=""; umax=""; umin=""; vmax=""; vmin=""
        }
        /^lavfi\.signalstats\.YDIF=/  { split($0,a,"="); ydif  = a[2] }
        /^lavfi\.signalstats\.UDIF=/  { split($0,a,"="); udif  = a[2] }
        /^lavfi\.signalstats\.VDIF=/  { split($0,a,"="); vdif  = a[2] }
        /^lavfi\.signalstats\.YHIGH=/ { split($0,a,"="); yhigh = a[2] }
        /^lavfi\.signalstats\.YLOW=/  { split($0,a,"="); ylow  = a[2] }
        /^lavfi\.signalstats\.YMIN=/  { split($0,a,"="); ymin  = a[2] }
        /^lavfi\.signalstats\.YMAX=/  { split($0,a,"="); ymax  = a[2] }
        /^lavfi\.signalstats\.UAVG=/  { split($0,a,"="); uavg  = a[2] }
        /^lavfi\.signalstats\.VAVG=/  { split($0,a,"="); vavg  = a[2] }
        /^lavfi\.signalstats\.YAVG=/  { split($0,a,"="); yavg  = a[2] }
        /^lavfi\.signalstats\.VREP=/  { split($0,a,"="); vrep  = a[2] }
        /^lavfi\.signalstats\.UMAX=/  { split($0,a,"="); umax  = a[2] }
        /^lavfi\.signalstats\.UMIN=/  { split($0,a,"="); umin  = a[2] }
        /^lavfi\.signalstats\.VMAX=/  { split($0,a,"="); vmax  = a[2] }
        /^lavfi\.signalstats\.VMIN=/  { split($0,a,"="); vmin  = a[2] }
        END {
            # Flush the last frame — its field values were populated but
            # no subsequent frame: header triggered the flush block above.
            if (n > 0) {
                ydif_val = ydif + 0
                sum_ydif  += ydif_val;  sum_ydif2 += ydif_val * ydif_val

                udif_val  = udif+0;     vdif_val  = vdif+0
                yspread   = (yhigh+0) - (ylow+0)
                uavg_val  = uavg+0;     vavg_val  = vavg+0
                ymin_val  = ymin+0;     ymax_val  = ymax+0
                yavg_val  = yavg+0;     yhigh_val = yhigh+0
                ylow_val  = ylow+0

                sum_udif+=udif_val; sum_vdif+=vdif_val
                sum_yspread+=yspread; sum_uavg+=uavg_val
                sum_vavg+=vavg_val; sum_yavg+=yavg_val; sum_ymax+=ymax_val

                is_true_clip       = (ymax_val >= 255)
                is_below_black     = (ymin_val < 16)
                is_any_clip        = (is_true_clip || is_below_black)
                is_widespread_clip = (yhigh_val >= clip_yhigh && ymax_val >= 250)

                if (is_any_clip)        clips++
                if (is_true_clip)       true_clips++
                if (is_below_black)     below_black++
                if (is_widespread_clip) widespread_clips++

                if (is_widespread_clip) {
                    n_clip++
                    sum_ydif_clip+=ydif_val; sum_yhigh_clip+=yhigh_val
                    sum_ylow_clip+=ylow_val; sum_yavg_clip+=yavg_val
                    bucket=int(yhigh_val/5)*5; yhigh_hist[bucket]++
                } else {
                    n_noclip++
                    sum_ydif_noclip+=ydif_val; sum_yspread_noclip+=yspread
                }

                if      (ymax_val>=255) ymax_trueclip++
                else if (ymax_val>=236) ymax_superwhite++
                else if (ymax_val>=200) ymax_high++
                else if (ymax_val>=175) ymax_midhigh++
                else if (ymax_val>=128) ymax_midlow++
                else                    ymax_low++

                if      (yavg_val>=160) yavg_bright++
                else if (yavg_val>=128) yavg_midhigh++
                else if (yavg_val>=96)  yavg_midlow++
                else                    yavg_dark++

                sum_vrep+=vrep+0
                sum_chroma_range+=((umax+0)-(umin+0)+(vmax+0)-(vmin+0))/2

                if (yhigh_val>=hi_yhigh) {
                    hl_n++; hl_sum+=yavg_val; hl_sum2+=yavg_val*yavg_val
                }
            }

            if (n == 0) { print "NO_DATA"; exit }

            mean_ydif    = sum_ydif    / n
            mean_udif    = sum_udif    / n
            mean_vdif    = sum_vdif    / n
            mean_yspread = sum_yspread / n
            mean_uavg    = sum_uavg    / n
            mean_vavg    = sum_vavg    / n
            mean_yavg    = sum_yavg    / n
            mean_ymax    = sum_ymax    / n

            chroma_bias = sqrt((mean_uavg - 128)^2 + (mean_vavg - 128)^2)

            var_ydif = (sum_ydif2 / n) - (mean_ydif * mean_ydif)
            sd_ydif  = (var_ydif > 0) ? sqrt(var_ydif) : 0

            mean_ydif_clip      = (n_clip   > 0) ? sum_ydif_clip   / n_clip   : 0
            mean_ydif_noclip    = (n_noclip > 0) ? sum_ydif_noclip / n_noclip : 0
            mean_yhigh_clip     = (n_clip   > 0) ? sum_yhigh_clip  / n_clip   : 0
            mean_ylow_clip      = (n_clip   > 0) ? sum_ylow_clip   / n_clip   : 0
            mean_yavg_clip      = (n_clip   > 0) ? sum_yavg_clip   / n_clip   : 0
            mean_yspread_noclip = (n_noclip > 0) ? sum_yspread_noclip / n_noclip : 0

            # Curves knee: 10th-percentile of YHIGH histogram on clipping frames.
            # This is where tonal gradation starts being compressed toward the
            # ceiling — the natural point to begin highlight rolloff.
            # Clamped to 160-210 so the knee is always well below the 8-bit
            # ceiling (255), ensuring a meaningful compression slope above it.
            curves_knee = 0
            if (n_clip > 0) {
                target = int(n_clip * 0.10)
                cumulative = 0
                for (b = 0; b <= 255; b += 5) {
                    if (b in yhigh_hist) cumulative += yhigh_hist[b]
                    if (cumulative >= target) { curves_knee = b; break }
                }
                if (curves_knee < 160) curves_knee = 160
                if (curves_knee > 210) curves_knee = 210
            }

            linear_scale = (mean_yavg > 0) ? 128 / mean_yavg : 1

            mean_vrep        = sum_vrep        / n
            mean_chroma_range = sum_chroma_range / n

            # Highlight texture variance: variance of YAVG on hot frames.
            # Uses the Var(X) = E[X²] - E[X]² identity to avoid a second pass.
            if (hl_n > 1) {
                hl_mean = hl_sum / hl_n
                highlight_var = (hl_sum2 / hl_n) - (hl_mean * hl_mean)
            } else {
                highlight_var = 0
            }

            printf "frames=%d\n",               n
            printf "mean_ydif=%.3f\n",           mean_ydif
            printf "sd_ydif=%.3f\n",             sd_ydif
            printf "mean_udif=%.3f\n",           mean_udif
            printf "mean_vdif=%.3f\n",           mean_vdif
            printf "mean_yspread=%.3f\n",        mean_yspread
            printf "mean_yavg=%.3f\n",           mean_yavg
            printf "mean_ymax=%.3f\n",           mean_ymax
            printf "chroma_bias=%.3f\n",         chroma_bias
            printf "clips=%d\n",                 clips+0
            printf "true_clips=%d\n",            true_clips+0
            printf "widespread_clips=%d\n",      widespread_clips+0
            printf "below_black_frames=%d\n",    below_black+0
            printf "n_clip=%d\n",                n_clip+0
            printf "n_noclip=%d\n",              n_noclip+0
            printf "mean_ydif_clip=%.3f\n",      mean_ydif_clip
            printf "mean_ydif_noclip=%.3f\n",    mean_ydif_noclip
            printf "mean_yhigh_clip=%.3f\n",     mean_yhigh_clip
            printf "mean_ylow_clip=%.3f\n",      mean_ylow_clip
            printf "mean_yavg_clip=%.3f\n",      mean_yavg_clip
            printf "mean_yspread_noclip=%.3f\n", mean_yspread_noclip
            printf "mean_uavg=%.3f\n",            mean_uavg
            printf "mean_vavg=%.3f\n",            mean_vavg
            printf "linear_scale=%.4f\n",        linear_scale
            printf "curves_knee=%d\n",           curves_knee+0
            printf "ymax_trueclip=%d\n",         ymax_trueclip+0
            printf "ymax_superwhite=%d\n",       ymax_superwhite+0
            printf "ymax_high=%d\n",             ymax_high+0
            printf "ymax_midhigh=%d\n",          ymax_midhigh+0
            printf "ymax_midlow=%d\n",           ymax_midlow+0
            printf "ymax_low=%d\n",              ymax_low+0
            printf "yavg_bright=%d\n",           yavg_bright+0
            printf "yavg_midhigh=%d\n",          yavg_midhigh+0
            printf "yavg_midlow=%d\n",           yavg_midlow+0
            printf "yavg_dark=%d\n",             yavg_dark+0
            printf "mean_vrep=%.3f\n",           mean_vrep
            printf "mean_chroma_range=%.3f\n",   mean_chroma_range
            printf "highlight_var=%.3f\n",       highlight_var
            printf "highlight_n=%d\n",           hl_n+0
        }
    ' "$LOG"
}

MA=$(compute_metrics "$ALIGNED_A")
if [ "$SINGLE_MODE" -eq 0 ]; then
    MB=$(compute_metrics "$ALIGNED_B")
fi

# Pull individual values out of the key=value output.
get() { echo "$1" | grep "^$2=" | cut -d= -f2; }

# Extract A metrics (always needed).
FA=$(get "$MA" frames)
YDA=$(get "$MA" mean_ydif);    SDA=$(get "$MA" sd_ydif)
UDA=$(get "$MA" mean_udif);    VDA=$(get "$MA" mean_vdif)
YSA=$(get "$MA" mean_yspread); YAA=$(get "$MA" mean_yavg)
YMA=$(get "$MA" mean_ymax);    CBA=$(get "$MA" chroma_bias)
# Dropout count comes from the already-computed dropout file so the
# two-consecutive-spike logic only lives in one place (extract_dropouts).
DOA=$(wc -l < "$W/dropouts_a.txt")
TCLA=$(get "$MA" true_clips);  WCLA=$(get "$MA" widespread_clips)
BBLA=$(get "$MA" below_black_frames)
NCA=$(get "$MA" n_clip);       NNCA=$(get "$MA" n_noclip)
YDCA=$(get "$MA" mean_ydif_clip);     YDNA=$(get "$MA" mean_ydif_noclip)
YHCA=$(get "$MA" mean_yhigh_clip);    YLCA=$(get "$MA" mean_ylow_clip)
YAVGCA=$(get "$MA" mean_yavg_clip)
YSNA=$(get "$MA" mean_yspread_noclip)
SCLA=$(get "$MA" linear_scale);       KNEA=$(get "$MA" curves_knee)
YVBRA=$(get "$MA" yavg_bright);  YVMHA=$(get "$MA" yavg_midhigh)
YVMLA=$(get "$MA" yavg_midlow);  YVDA=$(get "$MA"  yavg_dark)
YMTCA=$(get "$MA" ymax_trueclip);  YMSWA=$(get "$MA" ymax_superwhite)
YMHA=$(get "$MA"  ymax_high);      YMMHA=$(get "$MA" ymax_midhigh)
YMMLA=$(get "$MA" ymax_midlow);    YMLA=$(get "$MA"  ymax_low)
VREPA=$(get "$MA" mean_vrep);      CRNGA=$(get "$MA" mean_chroma_range)
HLVA=$(get "$MA"  highlight_var);  HLNA=$(get "$MA"  highlight_n)
UAVGA=$(get "$MA" mean_uavg);      VAVGA=$(get "$MA" mean_vavg)

# Derive a human-readable colour cast description from mean U (Cb) and V (Cr).
# Studio-swing neutral is 128 for both channels.  U>128 = blue push,
# U<128 = orange/yellow push; V>128 = red/magenta push, V<128 = cyan/green push.
# A threshold of 3 luma units suppresses noise-level deviations.
cast_description() {
    awk -v u="$1" -v v="$2" 'BEGIN {
        du = u - 128;  dv = v - 128
        thresh = 3
        u_word = (du >  thresh) ? "blue"   : \
                 (du < -thresh) ? "orange" : ""
        v_word = (dv >  thresh) ? "red"    : \
                 (dv < -thresh) ? "cyan"   : ""
        # Diagonal combinations produce named colours.
        if      (u_word == "blue"   && v_word == "red" )  cast = "magenta"
        else if (u_word == "orange" && v_word == "cyan")  cast = "green"
        else if (u_word == "blue"   && v_word == "cyan")  cast = "blue-cyan"
        else if (u_word == "orange" && v_word == "red" )  cast = "red-orange"
        else if (u_word != "")  cast = u_word
        else if (v_word != "")  cast = v_word
        else                    cast = "neutral"
        # Magnitude: distance from (128,128) in UV plane.
        mag = sqrt(du*du + dv*dv)
        strength = (mag < 3)  ? "negligible" : \
                   (mag < 8)  ? "slight"     : \
                   (mag < 16) ? "moderate"   : "strong"
        printf "%s %s (U=%.1f V=%.1f)", strength, cast, u, v
    }'
}
CASTA=$(cast_description "$UAVGA" "$VAVGA")

if [ "$SINGLE_MODE" -eq 0 ]; then
    # Extract B metrics (two-file mode only).
    FB=$(get "$MB" frames)
    YDB=$(get "$MB" mean_ydif);    SDB=$(get "$MB" sd_ydif)
    UDB=$(get "$MB" mean_udif);    VDB=$(get "$MB" mean_vdif)
    YSB=$(get "$MB" mean_yspread); YAB=$(get "$MB" mean_yavg)
    YMB=$(get "$MB" mean_ymax);    CBB=$(get "$MB" chroma_bias)
    DOB=$(wc -l < "$W/dropouts_b.txt")
    TCLB=$(get "$MB" true_clips);  WCLB=$(get "$MB" widespread_clips)
    BBLB=$(get "$MB" below_black_frames)
    NCB=$(get "$MB" n_clip);       NNCB=$(get "$MB" n_noclip)
    YDCB=$(get "$MB" mean_ydif_clip);     YDNB=$(get "$MB" mean_ydif_noclip)
    YHCB=$(get "$MB" mean_yhigh_clip);    YLCB=$(get "$MB" mean_ylow_clip)
    YAVGCB=$(get "$MB" mean_yavg_clip)
    YSNB=$(get "$MB" mean_yspread_noclip)
    SCLB=$(get "$MB" linear_scale);       KNEB=$(get "$MB" curves_knee)
    YVBRB=$(get "$MB" yavg_bright);  YVMHB=$(get "$MB" yavg_midhigh)
    YVMLB=$(get "$MB" yavg_midlow);  YVDB=$(get "$MB"  yavg_dark)
    YMTCB=$(get "$MB" ymax_trueclip);  YMSWB=$(get "$MB" ymax_superwhite)
    YMHB=$(get "$MB"  ymax_high);      YMMHB=$(get "$MB" ymax_midhigh)
    YMMLB=$(get "$MB" ymax_midlow);    YMLB=$(get "$MB"  ymax_low)
    VREPB=$(get "$MB" mean_vrep);      CRNGB=$(get "$MB" mean_chroma_range)
    HLVB=$(get "$MB"  highlight_var);  HLNB=$(get "$MB"  highlight_n)
    UAVGB=$(get "$MB" mean_uavg);      VAVGB=$(get "$MB" mean_vavg)
    CASTB=$(cast_description "$UAVGB" "$VAVGB")

    # winner A B lower|higher - prints "A", "B", or "=" indicating which is better.
    winner() {
        awk -v a="$1" -v b="$2" -v prefer="$3" 'BEGIN {
            if (prefer == "lower") {
                if (a < b) print "A"; else if (b < a) print "B"; else print "="
            } else {
                if (a > b) print "A"; else if (b > a) print "B"; else print "="
            }
        }'
    }

    W_YDIF=$(winner "$YDA" "$YDB" lower)
    W_SDIF=$(winner "$SDA" "$SDB" lower)
    W_UDIF=$(winner "$UDA" "$UDB" lower)
    W_VDIF=$(winner "$VDA" "$VDB" lower)
    W_YSTD=$(winner "$YSA" "$YSB" higher)
    W_YAVG=$(winner "$YAA" "$YAB" lower)
    W_YMAX=$(winner "$YMA" "$YMB" lower)
    W_CBIAS=$(winner "$CBA" "$CBB" lower)
    W_DROP=$(winner "$DOA" "$DOB" lower)
    # Higher mean PSNRf is better (fields agree); fewer dips is better.
    W_PSNRF_MEAN=$(winner "${PSNRF_MEAN_A:-0}" "${PSNRF_MEAN_B:-0}" higher)
    W_PSNRF_DIPS=$(winner "${PSNRF_DIPS_A:-0}" "${PSNRF_DIPS_B:-0}" lower)
    W_TCLIP=$(winner "$TCLA" "$TCLB" lower)
    W_WCLIP=$(winner "$WCLA" "$WCLB" lower)
    W_BBL=$(winner   "$BBLA" "$BBLB" lower)
    W_YMTC=$(winner "$YMTCA"  "$YMTCB"  lower)
    W_YMSW=$(winner "$YMSWA"  "$YMSWB"  lower)
    W_YVBR=$(winner "$YVBRA"  "$YVBRB"  lower)
    W_VREP=$(winner "$VREPA" "$VREPB" lower)
    W_CRNG=$(winner "$CRNGA" "$CRNGB" higher)
    W_HLV=$(winner "$HLVA"  "$HLVB"  higher)
    W_YDCA=$(winner "$YDCA"  "$YDCB"  lower)
    W_YDNA=$(winner "$YDNA"  "$YDNB"  lower)
    W_YHCA=$(winner "$YHCA"  "$YHCB"  higher)
    W_YLCA=$(winner "$YLCA"  "$YLCB"  lower)
    W_YSNA=$(winner "$YSNA"  "$YSNB"  higher)
fi

# Emits a ready-to-run ffmpeg command for the --correction-cmd flag.
# Handles two cases:
#
#   Highlight rolloff (KNEE > 0, widespread clipping detected):
#     Compresses luma above the knee toward 250, leaving everything below
#     the knee untouched.  250 is chosen as the target because it gives
#     the gradient room to breathe without imposing any broadcast-standard
#     ceiling (all values 0-255 are valid; 255 is the only hard limit).
#     slope = (250 - knee) / (255 - knee)
#     output = knee + (val - knee) * slope   for val > knee
#     Maps: val=knee -> knee, val=255 -> 250.
#     NOTE: this is cosmetic only — clipping at Y=255 is permanent loss.
#
#   Linear brightness scale (SCALE != 1, no widespread clipping):
#     Scales all luma values proportionally.  Full 0-255 range is used —
#     no broadcast black/white anchoring.
#     Formula: clip(round(val * scale), 0, 255)
#
#     scale > 1  (mean_yavg < 128, signal is dark):
#       The genuinely useful case.  Signal headroom exists — no pixels are
#       near 255 — so scaling up brings the image to a normal viewing level
#       without clipping.  Safe when mean_ymax is well below 255.
#
#     scale < 1  (mean_yavg > 128, signal is bright but not clipping):
#       Signal is bright but intact.  Scaling down is a preference choice,
#       not a quality improvement.  Only warranted if the signal is
#       subjectively too bright and the histogram confirms no hard clipping.
#
# Output codec and container are chosen based on the input codec:
#   DV (dvvideo)  : -c:v dvvideo, .mkv extension
#   FFV1 in MKV   : -c:v ffv1 -level 3, .mkv extension
#   Other         : -c:v libx264 -crf 16 -preset slower, .mkv extension
# ------------------------------------------------------------------------------
_emit_cmd() {
    local label="$1" infile="$2" knee="$3" scale="$4"

    local base outfile codec video_codec container_ext
    base="${infile%.*}"

    # Detect input video codec to select appropriate output codec.
    codec=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 \
        "$infile" 2>/dev/null || echo "unknown")

    if [[ "$codec" == "dvvideo" ]]; then
        # DV input: re-encode as DV, in Matroska. A .dv output would send the
        # audio through FFmpeg's DV muxer, which drops pictures when it runs
        # short, and an .avi would part the audio from its frames.
        video_codec="-c:v dvvideo"
        container_ext="mkv"
    elif [[ "$codec" == "ffv1" ]]; then
        # FFV1/MKV input: re-encode as FFV1 lossless, keep MKV container.
        video_codec="-c:v ffv1 -level 3 -coder 1 -context 1"
        container_ext="mkv"
    else
        # Unknown/other: high-quality x264 in MKV as a safe fallback.
        video_codec="-c:v libx264 -crf 16 -preset slower"
        container_ext="mkv"
    fi
    outfile="${base}_corrected.${container_ext}"

    if [ "$knee" -gt 0 ] 2>/dev/null; then
        local slope
        # Target 250: compresses knee-255 to knee-250.  All values remain
        # in the full 0-255 range; no broadcast-standard ceiling is imposed.
        # knee is _emit_cmd's third parameter, fed from this tool's own metrics
        # file rather than from the command line -- the audit's "cli" label for
        # it is a false positive from the positional-parameter pattern. Passed
        # with -v regardless: the value crosses a file boundary, so it is data.
        slope=$(awk -v k="$knee" 'BEGIN{printf "%.6f", (250-k)/(255-k)}')
        printf "  %s highlight rolloff (knee=%d, 255->250):\n" "$label" "$knee"
        printf "  ffmpeg -i %q -vf \"lutyuv=y='if(gt(val\\,%d)\\,%d+((val-%d)*%s)\\,val)'\" %s -c:a copy %q\n" \
            "$infile" "$knee" "$knee" "$knee" "$slope" "$video_codec" "$outfile"
        printf "\n"
    elif awk -v s="$scale" 'BEGIN{exit !(s < 0.99 || s > 1.01)}'; then
        # Proportional scale over the full 0-255 range.  No broadcast
        # black/white anchoring — val=0 stays at 0, result clipped to 255.
        # scale > 1: signal is dark — scaling up is the genuinely useful case.
        # scale < 1: signal is bright but not clipping — cosmetic preference only.
        if awk -v s="$scale" 'BEGIN{exit !(s > 1.01)}'; then
            printf "  %s linear brightness scale up (dark signal, headroom available):\n" "$label"
        else
            printf "  %s linear brightness scale down (bright signal, no clipping):\n" "$label"
        fi
        printf "  ffmpeg -i %q -vf \"lutyuv=y='clip(round(val*%s)\\,0\\,255)'\" %s -c:a copy %q\n" \
            "$infile" "$scale" "$video_codec" "$outfile"
        printf "\n"
    fi
}

echo ""
echo "[5b] Checking capture integrity..."
INTEGRITY_A_OK=0
INTEGRITY_ACTUAL_A=$(count_frames "$W/a_stats.log")
check_integrity "$A" "$INTEGRITY_ACTUAL_A" "Capture A" "$DVGRAB_LOG_A" || INTEGRITY_A_OK=1
if [ "$SINGLE_MODE" -eq 0 ]; then
    INTEGRITY_B_OK=0
    INTEGRITY_ACTUAL_B=$(count_frames "$W/b_stats.log")
    check_integrity "$B" "$INTEGRITY_ACTUAL_B" "Capture B" "$DVGRAB_LOG_B" || INTEGRITY_B_OK=1
fi


if [ "$SINGLE_MODE" -eq 1 ]; then

# ------------------------------------------------------------------------------
# Single-file report: brightness calibration focus
# ------------------------------------------------------------------------------
{
printf "========================================\n"
printf "  HI8 CAPTURE QUALITY REPORT (SINGLE)\n"
printf "========================================\n"
printf "\n"
printf "  Camcorder : %s\n" "$A"
printf "\n"
if [ -n "$SAMPLE_DURATION" ]; then
    printf "  *** SAMPLE MODE: first %ss only - results are indicative ***\n" "$SAMPLE_DURATION"
    printf "\n"
fi
printf "  Frames analysed : %s\n" "$FA"
printf "  Duration        : %s\n" "$(awk -v f="$FA" 'BEGIN {
    total = f / 29.97
    h = int(total / 3600)
    m = int((total % 3600) / 60)
    s = total % 60
    printf "%dh%02dm%04.1fs", h, m, s
}')"
if [ "$INTEGRITY_A_OK" -eq 1 ]; then
    printf "  *** WARNING: %s dropped/damaged frame(s) detected — capture may be incomplete ***\n" \
        "${INTEGRITY_A_DROPS:-unknown}"
fi
printf "\n"

# --- Brightness calibration summary ---
printf "Brightness Calibration\n"
printf "  Target: mean_yavg ~128-132.  Hi8 camcorder AGC should place most\n"
printf "  content in this range.  Significant deviation may indicate AGC\n"
printf "  hunting (rapidly changing lighting) or underexposed indoor scenes.\n"
printf "  widespread_clip should be well below the total frame count.\n"
printf "  highlight_var > 0 indicates texture survives in bright frames.\n"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "Mean brightness        (YAVG)"        "$YAA"
printf "%-42s %10s\n" "Mean peak luma         (YMAX mean)"   "$YMA"
printf "%-42s %10s\n" "Widespread clip frames (YHIGH>=${CLIP_YHIGH_THRESHOLD})" "$WCLA"
printf "%-42s %10s\n" "Hard clip frames       (YMAX=255)"    "$TCLA"
printf "%-42s %10s\n" "Highlight texture var  (YHIGH>=${HIGHLIGHT_YHIGH_THRESHOLD}, n=${HLNA})" "$HLVA"
printf "%-42s %10s\n" "Dropout/spike frames  (YDIF>${DROPOUT_YDIF_THRESHOLD})" "$DOA"
printf "%-42s %10s\n" "Mean PSNRf             (dB)"              "${PSNRF_MEAN_A:-N/A}"
printf "%-42s %10s\n" "Min  PSNRf             (dB)"              "${PSNRF_MIN_A:-N/A}"
printf "%-42s %10s\n" "Dips below ${PSNRF_DIP_THRESHOLD} dB (field divergence)" \
    "${PSNRF_DIPS_A:-N/A}"
printf "\n"

# --- YMAX distribution ---
printf "YMAX Distribution (frames per luma bucket)\n"
printf "  All values 0-255 are valid displayable signal.  255 is the only\n"
printf "  hard boundary: 8-bit encoding is exhausted and adjacent values become\n"
printf "  indistinguishable (information lost).  A spike at 255 with near-zero\n"
printf "  neighbours at 253-254 indicates ADC clipping.  A smooth rolloff to\n"
printf "  255 is genuine bright signal with no loss.\n"
printf "\n"
printf "%-42s %10s\n" "Bucket" "Frames"
printf "%-42s %10s\n" "------" "------"
printf "%-42s %10s\n" "  Hard clip   (YMAX = 255)"          "$YMTCA"
printf "%-42s %10s\n" "  Bright      (236 <= YMAX < 255)"   "$YMSWA"
printf "%-42s %10s\n" "  High        (200 <= YMAX <= 235)"  "$YMHA"
printf "%-42s %10s\n" "  Mid-high    (175 <= YMAX < 200)"   "$YMMHA"
printf "%-42s %10s\n" "  Mid-low     (128 <= YMAX < 175)"   "$YMMLA"
printf "%-42s %10s\n" "  Low         (YMAX < 128)"          "$YMLA"
printf "\n"

# --- YAVG distribution ---
printf "YAVG Distribution (frames per brightness bucket)\n"
printf "  If the Bright bucket (YAVG>=160) is large the overall signal is\n"
printf "  hot.  With camcorder AGC active most frames should sit in the\n"
printf "  Mid-high or Mid-low buckets; a large Dark bucket suggests the\n"
printf "  AGC was struggling with consistently low-light conditions.\n"
printf "\n"
printf "%-42s %10s\n" "Bucket" "Frames"
printf "%-42s %10s\n" "------" "------"
printf "%-42s %10s\n" "  Bright   (YAVG >= 160)"        "$YVBRA"
printf "%-42s %10s\n" "  Mid-high (128 <= YAVG < 160)"  "$YVMHA"
printf "%-42s %10s\n" "  Mid-low  ( 96 <= YAVG < 128)"  "$YVMLA"
printf "%-42s %10s\n" "  Dark     (YAVG < 96)"           "$YVDA"
printf "\n"

# --- Clip-conditioned ---
printf "Clip-Conditioned Statistics\n"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "  Clipping frames"                             "$NCA"
printf "%-42s %10s\n" "  Non-clipping frames"                         "$NNCA"
printf "%-42s %10s\n" "  Below-black frames  (YMIN < 16)" \
    "${BBLA} ($(awk -v b="$BBLA" -v t="$FA" \
        'BEGIN{printf "%.1f%%", (t>0)?100*b/t:0}'))"
# For dark captures (mean YAVG < 96) a high below-black count is expected:
# low overall luma means many frames naturally contain pixels near or
# below Y=16 (the nominal DV black floor).  The metric is most
# informative on captures where sub-black content is unusual.
if awk -v y="$YAA" -v b="$BBLA" -v t="$FA" \
    'BEGIN{exit !( y < 96 && t > 0 && 100*b/t > 80 )}'; then
    printf "  (Note: high below-black %% is normal for dark captures\n"
    printf "   with mean YAVG %.1f; YMIN < 16 triggers on any single\n" "$YAA"
    printf "   dark pixel per frame, not systematic black crushing.)\n"
fi
printf "%-42s %10s\n" "  YDIF on clipping frames"                     "$YDCA"
printf "%-42s %10s\n" "  YDIF on non-clipping frames"                 "$YDNA"
printf "%-42s %10s\n" "  YHIGH on clipping frames (sub-ceil detail)"  "$YHCA"
printf "%-42s %10s\n" "  YLOW  on clipping frames (shadow floor)"     "$YLCA"
printf "%-42s %10s\n" "  YAVG  on clipping frames (mean brightness)"  "$YAVGCA"
printf "%-42s %10s\n" "  Spatial detail on non-clipping frames"       "$YSNA"
printf "\n"

# --- Signal metrics ---
printf "Signal Metrics\n"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "Temporal luma noise    (YDIF mean)"        "$YDA"
printf "%-42s %10s\n" "Temporal luma noise    (YDIF stddev)"      "$SDA"
printf "%-42s %10s\n" "Temporal chroma noise  (UDIF mean)"        "$UDA"
printf "%-42s %10s\n" "Temporal chroma noise  (VDIF mean)"        "$VDA"
printf "%-42s %10s\n" "Spatial luma detail    (YHIGH-YLOW)"       "$YSA"
printf "%-42s %10s\n" "Chroma bias            (UV dist from 128)" "$CBA"
printf "%-42s %10s\n" "Colour cast            (UV direction)"     "$CASTA"
printf "%-42s %10s\n" "Chroma bandwidth       (UV range mean)"    "$CRNGA"
printf "%-42s %10s\n" "Vertical line repeat   (VREP mean)"        "$VREPA"
printf "\n"

# --- Audio quality (Hi8 AFM) ---
printf "Audio Quality\n"
printf "  Hi8 AFM audio.  Carrier-distortion windows flagged when RMS exceeds\n"
printf "  mean + %.1f x stddev; each = ~0.1s of high-energy noise burst caused\n" \
    "$AUDIO_CRACKLE_K"
printf "  by partial AFM head contact failure during playback.  AFM dropout-\n"
printf "  as-silence is not detected — it is indistinguishable from genuine\n"
printf "  quiet passages on a tape recorded over many months.\n"
printf "  L/R imbalance > 1 dB suggests one AFM head on this camcorder is\n"
printf "  worn or partially clogged; per-channel levels show which head.\n"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "Mean RMS level         (dBFS)"          "$AU_RMS_A"
printf "%-42s %10s\n" "RMS stddev             (dB above mean)" "$AU_SD_A"
printf "%-42s %10s\n" "Peak level             (dBFS)"          "$AU_PK_A"
printf "%-42s %10s\n" "Distortion windows     (of ${AU_TOT_A} total)" \
    "${AU_CRK_A} ($(awk -v c="$AU_CRK_A" -v t="$AU_TOT_A" \
        'BEGIN{printf "%.2f%%", (t>0)?100*c/t:0}'))"
if [ "${AU_ST_A:-0}" -eq 1 ]; then
    printf "%-42s %10s\n" "L/R level imbalance    (dB)"         "$AU_IMB_A"
    printf "%-42s %10s\n" "Mean RMS level L / R   (dBFS)"       "${AU_RMS_L_A} / ${AU_RMS_R_A}"
    printf "%-42s %10s\n" "Peak level L / R       (dBFS)"       "${AU_PK_L_A} / ${AU_PK_R_A}"
    printf "%-42s %10s\n" "Weak/silent AFM channel"             "${AU_SILCH_A:-none}"
    printf "%-42s %10s\n" "DC offset L / R"                     "${AU_DCL_A} / ${AU_DCR_A}"
    # DC offset interpretation: linear scale on -1..1.  Values >0.001
    # (roughly -60 dBFS) may cause an audible click/thump at playback
    # start/stop and indicate a DC bias in the capture chain.
    # Pre-computed to avoid quote-nesting issues inside the report block
    # and ternary-return awk compatibility problems on some builds.
    DC_INTERP_A=$(awk -v l="${AU_DCL_A:-0}" -v r="${AU_DCR_A:-0}" '
        function interp(v,   a) {
            a = (v < 0) ? -v : v
            if (a < 0.0001) return "negligible"
            if (a < 0.001)  return "slight"
            return "notable-check chain"
        }
        BEGIN { printf "%s / %s", interp(l), interp(r) }')
    printf "%-42s %10s\n" "DC offset interpretation" "${DC_INTERP_A}"
else
    printf "%-42s %10s\n" "L/R level imbalance    (dB)"         "N/A (mono)"
fi
printf "\n"

# --- Post-processing (--correction-cmd path, clipping-specific) ---
printf "Post-Processing Guidance\n"
printf "  Widespread clip frames (YHIGH>=${CLIP_YHIGH_THRESHOLD}): %s\n" "$WCLA"
printf "  Hard clip frames (YMAX=255): %s\n" "$TCLA"
printf "\n"
if [ "$SHOW_CORRECTION_CMD" -eq 1 ]; then
    printf "Post-Processing Correction Command\n"
    printf "  Rolloff (if shown): clipping at Y=255 is permanent information\n"
    printf "  loss; the rolloff cannot restore it.  It compresses values near\n"
    printf "  255 toward 250, reducing codec stacking artefacts on re-encode,\n"
    printf "  but is purely cosmetic.  Verify the histogram first.\n"
    printf "  Linear scale up (if shown): signal is dark with headroom to\n"
    printf "  spare — scaling up is lossless and the genuinely useful case.\n"
    printf "  Linear scale down (if shown): signal is bright but intact —\n"
    printf "  cosmetic preference only; no quality improvement.\n"
    printf "\n"
    printf "  Linear scale factor: %s\n" "$SCLA"
    printf "\n"
    _emit_cmd "Capture:" "$A" "$KNEA" "$SCLA"
fi

printf "========================================\n"
} > "$W/report.txt"

else

# ------------------------------------------------------------------------------
# Two-file report: side-by-side comparison
# ------------------------------------------------------------------------------
{
printf "========================================\n"
printf "  HI8 CAPTURE QUALITY REPORT\n"
printf "========================================\n"
printf "\n"
printf "  Video A : %s\n" "$A"
printf "  Video B : %s\n" "$B"
printf "\n"
printf "  COLUMN KEY\n"
printf "    A = %s\n" "$A_NAME"
printf "    B = %s\n" "$B_NAME"
printf "\n"
if [ -n "$SAMPLE_DURATION" ]; then
    printf "  *** SAMPLE MODE: first %ss only - results are indicative ***\n" "$SAMPLE_DURATION"
    printf "\n"
fi
if [[ -n "$ALIGNMENT_FILE" ]]; then
    printf "  Alignment source: %s\n" "$ALIGNMENT_FILE"
    printf "  Confirmed at    : %ss\n" "$ALIGNMENT_AT"
    printf "  A-B offset      : %ss\n" "$ALIGNMENT_OFFSET_SECONDS"
    printf "  Applied skips   : A=%d frames, B=%d frames\n" "$SKIP_A" "$SKIP_B"
    printf "  Consistency     : %s\n" "$ALIGNMENT_CHECK_RESULT"
else
    printf "  Audio peak A    : %ss\n"   "$PEAK_A"
    printf "  Audio peak B    : %ss\n"   "$PEAK_B"
    printf "  Alignment offset: %d frames (%.3fs)\n" \
        "$OFFSET_FRAMES" \
        "$(awk -v f="$OFFSET_FRAMES" 'BEGIN {printf "%.3f", f/29.97}')"
fi
printf "  Aligned frames  : A=%s (%s)  B=%s (%s)\n" "$FA" \
    "$(awk -v f="$FA" 'BEGIN { t=f/29.97; h=int(t/3600); m=int((t%3600)/60); s=t%60; printf "%dh%02dm%04.1fs",h,m,s }')" \
    "$FB" \
    "$(awk -v f="$FB" 'BEGIN { t=f/29.97; h=int(t/3600); m=int((t%3600)/60); s=t%60; printf "%dh%02dm%04.1fs",h,m,s }')"
if [ "${INTEGRITY_A_OK:-0}" -eq 1 ]; then
    printf "  *** WARNING: Capture A — %s dropped/damaged frame(s) detected ***\n" \
        "${INTEGRITY_A_DROPS:-unknown}"
fi
if [ "${INTEGRITY_B_OK:-0}" -eq 1 ]; then
    printf "  *** WARNING: Capture B — %s dropped/damaged frame(s) detected ***\n" \
        "${INTEGRITY_B_DROPS:-unknown}"
fi
if [ "$FRAMES_A" -ne "$FRAMES_B" ]; then
    SHORTER_DUR=$(awk -v f="$SHORTER" 'BEGIN {
        m = int(f/29.97/60); s = f/29.97 - m*60
        printf "%dm%04.1fs", m, s
    }')
    printf "  Trimmed to      : %d frames (%s) — shorter capture limits comparison\n" \
        "$SHORTER" "$SHORTER_DUR"
fi
printf "\n"
printf "%-42s %8s %8s %6s\n" "Metric" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "Temporal luma noise    (YDIF mean)" \
    "$YDA" "$YDB" "$W_YDIF"
printf "%-42s %8s %8s %6s\n" \
    "Temporal luma noise    (YDIF stddev)" \
    "$SDA" "$SDB" "$W_SDIF"
printf "%-42s %8s %8s %6s\n" \
    "Temporal chroma noise  (UDIF mean)" \
    "$UDA" "$UDB" "$W_UDIF"
printf "%-42s %8s %8s %6s\n" \
    "Temporal chroma noise  (VDIF mean)" \
    "$VDA" "$VDB" "$W_VDIF"
printf "%-42s %8s %8s %6s\n" \
    "Spatial luma detail    (YHIGH-YLOW)" \
    "$YSA" "$YSB" "$W_YSTD"
printf "%-42s %8s %8s %6s\n" \
    "Mean brightness        (YAVG)" \
    "$YAA" "$YAB" "$W_YAVG"
printf "%-42s %8s %8s %6s\n" \
    "Mean peak luma         (YMAX mean)" \
    "$YMA" "$YMB" "$W_YMAX"
printf "%-42s %8s %8s %6s\n" \
    "Chroma bias            (UV dist from 128)" \
    "$CBA" "$CBB" "$W_CBIAS"
printf "%-42s\n" "Colour cast            (UV direction)"
printf "  A: %s\n" "$CASTA"
printf "  B: %s\n" "$CASTB"
printf "%-42s %8s %8s %6s\n" \
    "Dropout/spike frames  (YDIF>${DROPOUT_YDIF_THRESHOLD})" \
    "$DOA" "$DOB" "$W_DROP"
printf "%-42s %8s %8s %6s\n" \
    "Mean PSNRf             (dB)" \
    "${PSNRF_MEAN_A:-N/A}" "${PSNRF_MEAN_B:-N/A}" "$W_PSNRF_MEAN"
printf "%-42s %8s %8s %6s\n" \
    "Min  PSNRf             (dB)" \
    "${PSNRF_MIN_A:-N/A}" "${PSNRF_MIN_B:-N/A}" ""
printf "%-42s %8s %8s %6s\n" \
    "  Dips below ${PSNRF_DIP_THRESHOLD} dB (field divergence)" \
    "${PSNRF_DIPS_A:-N/A}" "${PSNRF_DIPS_B:-N/A}" "$W_PSNRF_DIPS"
printf "%-42s %8s %8s %6s\n" \
    "Hard clip frames       (YMAX=255)" \
    "$TCLA" "$TCLB" "$W_TCLIP"
printf "%-42s %8s %8s %6s\n" \
    "Widespread clip frames (YHIGH>=${CLIP_YHIGH_THRESHOLD})" \
    "$WCLA" "$WCLB" "$W_WCLIP"
printf "%-42s %8s %8s %6s\n" \
    "Vertical line repeat   (VREP mean)" \
    "$VREPA" "$VREPB" "$W_VREP"
printf "%-42s %8s %8s %6s\n" \
    "Chroma bandwidth       (UV range mean)" \
    "$CRNGA" "$CRNGB" "$W_CRNG"
printf "%-42s %8s %8s %6s\n" \
    "Highlight texture var  (YHIGH>=${HIGHLIGHT_YHIGH_THRESHOLD}, n=A:${HLNA}/B:${HLNB})" \
    "$HLVA" "$HLVB" "$W_HLV"
printf "\n"
printf "YMAX Distribution (frames per luma bucket)\n"
printf "  All values 0-255 are valid displayable signal.  255 is the only\n"
printf "  hard boundary: 8-bit encoding is exhausted and adjacent values become\n"
printf "  indistinguishable (information lost).  A spike at 255 with near-zero\n"
printf "  neighbours at 253-254 indicates ADC clipping.  A smooth rolloff is\n"
printf "  genuine bright signal with no loss.\n"
printf "\n"
printf "%-42s %8s %8s %6s\n" "Bucket" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "  Hard clip   (YMAX = 255)" \
    "$YMTCA" "$YMTCB" "$W_YMTC"
printf "%-42s %8s %8s %6s\n" \
    "  Bright      (236 <= YMAX < 255)" \
    "$YMSWA" "$YMSWB" "$W_YMSW"
printf "%-42s %8s %8s %6s\n" \
    "  High        (200 <= YMAX <= 235)" \
    "$YMHA" "$YMHB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Mid-high    (175 <= YMAX < 200)" \
    "$YMMHA" "$YMMHB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Mid-low     (128 <= YMAX < 175)" \
    "$YMMLA" "$YMMLB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Low         (YMAX < 128)" \
    "$YMLA" "$YMLB" ""
printf "\n"
printf "YAVG Distribution (frames per brightness bucket)\n"
printf "  A whole-frame brightness lift shifts all buckets upward.\n"
printf "  If only the bright bucket differs, the excess is in highlights.\n"
printf "\n"
printf "%-42s %8s %8s %6s\n" "Bucket" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "  Bright     (YAVG >= 160)" \
    "$YVBRA" "$YVBRB" "$W_YVBR"
printf "%-42s %8s %8s %6s\n" \
    "  Mid-high   (128 <= YAVG < 160)" \
    "$YVMHA" "$YVMHB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Mid-low    ( 96 <= YAVG < 128)" \
    "$YVMLA" "$YVMLB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Dark       (YAVG < 96)" \
    "$YVDA" "$YVDB" ""
printf "\n"
printf "Clip-Conditioned Statistics\n"
printf "  Metrics computed separately for clipping vs non-clipping frames.\n"
printf "  Isolates clipping artefact inflation from genuine signal noise.\n"
printf "\n"
printf "%-42s %8s %8s %6s\n" "Metric" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "  Clipping frames" \
    "$NCA" "$NCB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Non-clipping frames" \
    "$NNCA" "$NNCB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Below-black frames   (YMIN < 16)" \
    "${BBLA} ($(awk -v b="$BBLA" -v t="$FA" 'BEGIN{printf "%.1f%%",(t>0)?100*b/t:0}'))" \
    "${BBLB} ($(awk -v b="$BBLB" -v t="$FB" 'BEGIN{printf "%.1f%%",(t>0)?100*b/t:0}'))" \
    "$W_BBL"
printf "%-42s %8s %8s %6s\n" \
    "  YDIF on clipping frames" \
    "$YDCA" "$YDCB" "$W_YDCA"
printf "%-42s %8s %8s %6s\n" \
    "  YDIF on non-clipping frames" \
    "$YDNA" "$YDNB" "$W_YDNA"
printf "%-42s %8s %8s %6s\n" \
    "  YHIGH on clipping frames (sub-ceil detail)" \
    "$YHCA" "$YHCB" "$W_YHCA"
printf "%-42s %8s %8s %6s\n" \
    "  YLOW  on clipping frames (shadow floor)" \
    "$YLCA" "$YLCB" "$W_YLCA"
printf "%-42s %8s %8s %6s\n" \
    "  YAVG  on clipping frames (mean brightness)" \
    "$YAVGCA" "$YAVGCB" ""
printf "%-42s %8s %8s %6s\n" \
    "  Spatial detail on non-clipping frames" \
    "$YSNA" "$YSNB" "$W_YSNA"
printf "\n"

# Audio Quality — side-by-side; fewer distortion windows and lower imbalance = better.
W_CRK=$(winner "$AU_CRK_A" "$AU_CRK_B" lower)
W_IMB=$(winner "$AU_IMB_A" "$AU_IMB_B" lower)
printf "Audio Quality\n"
printf "  Hi8 AFM audio.  Carrier-distortion windows flagged when RMS exceeds\n"
printf "  mean + %.1f x stddev; each = ~0.1s of high-energy noise burst.\n" \
    "$AUDIO_CRACKLE_K"
printf "  AFM dropout-as-silence is not detected — indistinguishable from\n"
printf "  genuine quiet passages on a tape recorded over many months.\n"
printf "  L/R imbalance > 1 dB suggests one AFM head on that camcorder is\n"
printf "  worn or partially clogged; per-channel levels identify which head.\n"
printf "\n"
printf "%-42s %8s %8s %6s\n" "Metric" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "  Mean RMS level  (dBFS)" \
    "$AU_RMS_A" "$AU_RMS_B" ""
printf "%-42s %8s %8s %6s\n" \
    "  RMS stddev      (dB above mean)" \
    "$AU_SD_A" "$AU_SD_B" ""
printf "%-42s %8s %8s %6s\n" \
    "  Peak level      (dBFS)" \
    "$AU_PK_A" "$AU_PK_B" ""
printf "%-42s %8s %8s %6s\n" \
    "  Distortion windows (of A:${AU_TOT_A} / B:${AU_TOT_B})" \
    "${AU_CRK_A} ($(awk -v c="$AU_CRK_A" -v t="$AU_TOT_A" 'BEGIN{printf "%.2f%%",(t>0)?100*c/t:0}'))" \
    "${AU_CRK_B} ($(awk -v c="$AU_CRK_B" -v t="$AU_TOT_B" 'BEGIN{printf "%.2f%%",(t>0)?100*c/t:0}'))" \
    "$W_CRK"
if [ "${AU_ST_A:-0}" -eq 1 ] || [ "${AU_ST_B:-0}" -eq 1 ]; then
    printf "%-42s %8s %8s %6s\n" \
        "  L/R imbalance   (dB)" \
        "$AU_IMB_A" "$AU_IMB_B" "$W_IMB"
    printf "%-42s\n" "  Mean RMS L / R  (dBFS)"
    printf "  A: L=%s  R=%s\n" "$AU_RMS_L_A" "$AU_RMS_R_A"
    printf "  B: L=%s  R=%s\n" "$AU_RMS_L_B" "$AU_RMS_R_B"
    printf "%-42s\n" "  Peak L / R      (dBFS)"
    printf "  A: L=%s  R=%s\n" "$AU_PK_L_A" "$AU_PK_R_A"
    printf "  B: L=%s  R=%s\n" "$AU_PK_L_B" "$AU_PK_R_B"
    printf "  Weak/silent AFM ch A: %s    B: %s\n" \
        "${AU_SILCH_A:-none}" "${AU_SILCH_B:-none}"
fi
printf "\n"

printf "Post-Processing Guidance\n"
printf "%-42s %8s %8s\n" "Metric" "A" "B"
printf "%-42s %8s %8s\n" "------" "-" "-"
printf "%-42s %8s %8s\n" \
    "  Widespread clip frames (YHIGH>=${CLIP_YHIGH_THRESHOLD})" \
    "$WCLA" "$WCLB"
printf "%-42s %8s %8s\n" \
    "  Hard clip frames (YMAX=255)" \
    "$TCLA" "$TCLB"
printf "\n"
if [ "$SHOW_CORRECTION_CMD" -eq 1 ]; then
    printf "Post-Processing Correction Command\n"
    printf "  Rolloff (if shown): clipping at Y=255 is permanent information\n"
    printf "  loss; the rolloff cannot restore it.  It compresses values near\n"
    printf "  255 toward 250, reducing codec stacking artefacts on re-encode,\n"
    printf "  but is purely cosmetic.  Verify the histogram first.\n"
    printf "  Linear scale up (if shown): signal is dark with headroom to\n"
    printf "  spare — scaling up is lossless and the genuinely useful case.\n"
    printf "  Linear scale down (if shown): signal is bright but intact —\n"
    printf "  cosmetic preference only; no quality improvement.\n"
    printf "\n"
    printf "%-42s %8s %8s\n" \
        "  Linear scale factor" \
        "$SCLA" "$SCLB"
    printf "\n"
    _emit_cmd "Capture A:" "$A" "$KNEA" "$SCLA"
    _emit_cmd "Capture B:" "$B" "$KNEB" "$SCLB"
fi
printf "  Temporal luma noise (YDIF): mean absolute luma change frame-to-\n"
printf "  frame. Lower = less noise and fewer dropouts from the camcorder.\n"
printf "  Hi8 produces lower YDIF than VHS on equivalent content due to\n"
printf "  its higher horizontal resolution and better head contact.\n"
printf "\n"
printf "  Temporal chroma noise (UDIF/VDIF): frame-to-frame chroma change.\n"
printf "  Both camcorders output equivalent Y/C separation (Hi8 is always\n"
printf "  S-Video equivalent), so UDIF/VDIF differences reflect head wear\n"
printf "  or tape contact quality rather than format differences.\n"
printf "\n"
printf "  Spatial luma detail (YHIGH-YLOW): inter-quartile luma range within\n"
printf "  each frame. Higher means more tonal detail retained.  Hi8 should\n"
printf "  score noticeably higher than VHS on the same content (~400 TVL\n"
printf "  vs ~240 TVL); a low score suggests head wear or poor tracking.\n"
printf "\n"
printf "  Mean brightness (YAVG): average luma level across all frames.\n"
printf "  Both camcorders should have similar YAVG on the same tape since\n"
printf "  the signal originates from the same recording.  A significantly\n"
printf "  higher value in one capture suggests that camcorder is applying\n"
printf "  playback-side gain or its AGC circuit is running hotter.\n"
printf "\n"
printf "  Mean peak luma (YMAX mean): average of per-frame maximum luma.\n"
printf "  A high value confirms highlights are being pushed toward\n"
printf "  clipping, corroborating what YAVG suggests about brightness.\n"
printf "\n"
printf "  Chroma bias (UV distance from neutral 128): lower = more accurate\n"
printf "  colour reproduction.  A difference between camcorders on the same\n"
printf "  tape indicates one playback chain has a colour balance offset.\n"
printf "\n"
printf "  Dropout/spike frames: single-frame glitches detected by two\n"
printf "  consecutive high-YDIF frames plus a YAVG deviation check.\n"
printf "  Scene cuts (one high-YDIF frame) and camera motion (high YDIF\n"
printf "  but stable YAVG) are suppressed.  Flash+blank events (FM carrier\n"
printf "  overload flash followed by TRV330 blue mute/signal loss) are\n"
printf "  detected separately via YAVG thresholds and also listed.\n"
printf "  See dropouts_a.txt for detail.\n"
printf "\n"
printf "  Hard clip frames (YMAX=255): frames where at least one pixel has\n"
printf "  hit the ADC ceiling.  Check the luma histogram: a spike at 255\n"
printf "  with near-zero neighbours indicates genuine information loss.\n"
printf "  A smooth rolloff to 255 means the signal is bright but intact.\n"
printf "\n"
printf "  Widespread clip (YHIGH>=%d): frames where the 75th-percentile\n" \
    "$CLIP_YHIGH_THRESHOLD"
printf "  luma exceeds this threshold — at least 25%% of the frame is very\n"
printf "  bright.  Used to compare signal headroom between the two camcorders.\n"
printf "  A large A-only vs B-only difference identifies the camcorder with\n"
printf "  less headroom.  Does NOT indicate post-processing is needed unless\n"
printf "  the histogram confirms a hard ADC spike at 255.\n"
printf "  Adjust CLIP_YHIGH_THRESHOLD in the script if needed.\n"
printf "\n"
printf "  Vertical line repeat (VREP): signalstats measure of how much each\n"
printf "  line resembles the one above it.  For Hi8 with two camcorders this\n"
printf "  is THE primary head-health diagnostic:\n"
printf "    Both spike on the same frame = tape damage at that point\n"
printf "    (both camcorders see the same problem on the same track).\n"
printf "    One camcorder spikes alone = head clog, worn head, or tracking\n"
printf "    problem on that specific camcorder — not a tape quality issue.\n"
printf "  See the Paired-Frame Analysis section for coincidence counts.\n"
printf "\n"
printf "  Chroma bandwidth (UV range): mean of (UMAX-UMIN + VMAX-VMIN)/2\n"
printf "  per frame.  Measures colour excursion retained during playback.\n"
printf "  Both camcorders should produce similar chroma bandwidth on the\n"
printf "  same tape; a deficit in one points to a playback-path issue such\n"
printf "  as a worn chroma head or a signal-processing difference.\n"
printf "\n"
printf "  Highlight texture variance: variance of YAVG on frames where\n"
printf "  YHIGH >= %d (i.e. the 75th-percentile luma is in the bright\n" \
    "$HIGHLIGHT_YHIGH_THRESHOLD"
printf "  zone).  A camcorder that clips highlights compresses all detail\n"
printf "  toward a flat ceiling, yielding near-zero variance.  A camcorder\n"
printf "  with headroom shows genuine tonal variation even on bright frames.\n"
printf "  The frame count n is shown so you can judge statistical reliability;\n"
printf "  few qualifying frames = treat result as indicative only.\n"
printf "  Adjust HIGHLIGHT_YHIGH_THRESHOLD in the script if needed.\n"
printf "\n"
printf "  PSNRf inter-field: PSNR between odd and even fields (luma only).\n"
printf "  Complements the YDIF-based dropout detector by catching artifacts\n"
printf "  that corrupt only one field of an interlaced pair -- head clogs,\n"
printf "  tracking failures, and partial tape contact that produce\n"
printf "  inter-field divergence without a whole-frame YDIF spike.\n"
printf "  Dips shared by both captures on the same frame = tape-level field\n"
printf "  damage.  Dips in only one capture = head or contact problem on that\n"
printf "  camcorder.  Timecodes are in psnrf_a.log / psnrf_b.log.  Adjust\n"
printf "  PSNRF_DIP_THRESHOLD in the script if needed (default: %d dB).\n" \
    "$PSNRF_DIP_THRESHOLD"
printf "\n"
printf "  Clip-conditioned YDIF: noise measured separately on widespread-\n"
printf "  clipping vs non-clipping frames.  Overall YDIF is inflated when\n"
printf "  clipping frames are common.  YDIF on non-clipping frames is the\n"
printf "  cleaner noise indicator and enables fairer camcorder comparison.\n"
printf "\n"
printf "  YHIGH on clipping frames: mean 75th-percentile luma on frames\n"
printf "  that show widespread clipping.  A higher value means more tonal\n"
printf "  gradation survives below the 255 ceiling.  Combined with the\n"
printf "  curves knee this shows whether post-processing will help.\n"
printf "\n"
printf "  YLOW on clipping frames: mean 25th-percentile luma on clipping\n"
printf "  frames.  A lower value means shadows are preserved in the same\n"
printf "  frames where highlights are clipping - wider dynamic range.\n"
printf "\n"
printf "  Spatial detail on non-clipping frames: YHIGH-YLOW on frames\n"
printf "  that did not show widespread clipping.  Gives a cleaner detail\n"
printf "  comparison uncontaminated by clipping artefacts.\n"
printf "\n"
printf "  Post-processing correction commands use lutyuv=y (ffmpeg 4.x\n"
printf "  compatible).  Three cases:\n"
printf "  Rolloff: compresses luma above the knee toward 250.  Clipping at\n"
printf "  Y=255 is permanent information loss — the rolloff cannot restore\n"
printf "  it.  Reduces codec stacking artefacts on re-encode but is purely\n"
printf "  cosmetic.  Verify the histogram: a spike at Y=255 with near-zero\n"
printf "  neighbours at 253-254 confirms hard ADC clipping; a smooth rolloff\n"
printf "  to 255 means the signal is intact.  Knee derived from the 10th-\n"
printf "  percentile of the YHIGH histogram on clipping frames.\n"
printf "  Linear scale up: signal is dark (mean_yavg < 128) with no pixels\n"
printf "  near 255 — the genuinely useful case.  Scaling up is lossless\n"
printf "  when headroom exists; verify mean_ymax is well below 255 first.\n"
printf "  Linear scale down: signal is bright but not clipping — cosmetic\n"
printf "  preference only, not a quality improvement.\n"
printf "\n"
printf "  YMAX distribution: frame counts bucketed by per-frame peak luma.\n"
printf "  All values 0-255 are valid displayable signal.  Only 255 itself\n"
printf "  represents information loss (8-bit ceiling exhausted).  Values\n"
printf "  in the Bright bucket (236-254) are bright but not clipped; no\n"
printf "  correction is needed for those values.\n"
printf "\n"
printf "  YAVG distribution: frame counts bucketed by per-frame mean luma.\n"
printf "  Compares where the overall brightness mass sits.  If the bright\n"
printf "  bucket (YAVG>=160) differs between camcorders but the dark and\n"
printf "  mid-low buckets are similar, the brightness difference is confined\n"
printf "  to highlight-dominated frames.  If all buckets shift together,\n"
printf "  one camcorder is applying a whole-signal lift during playback.\n"
printf "\n"
printf "  AFM distortion windows: count of 0.1s windows where the combined\n"
printf "  L+R RMS energy exceeds mean + %.1f * stddev.  Each flagged window\n" \
    "$AUDIO_CRACKLE_K"
printf "  represents ~0.1s of high-energy carrier-distortion noise caused\n"
printf "  by partial AFM head contact failure.  A small count on a long tape\n"
printf "  is normal — brief loud sounds (clapping, shouting, door slams) can\n"
printf "  occasionally cross the threshold.  A high or clustered count points\n"
printf "  to a genuine AFM head contact problem on that camcorder.\n"
printf "  AFM dropout-as-silence is not detected — it is indistinguishable\n"
printf "  from genuine quiet passages on a tape recorded over many months.\n"
printf "  See audio_metrics_a.txt / audio_metrics_b.txt for timestamped\n"
printf "  window-level detail.  Adjust AUDIO_CRACKLE_K in the script if\n"
printf "  needed.  L/R imbalance > 1 dB suggests one AFM head is weaker.\n"
printf "\n"
printf "========================================\n"
} > "$W/report.txt"

fi  # end SINGLE_MODE branch

# Report is printed once at the end of Step 7 (after histogram is appended
# if --histogram was requested).  Do not cat here.

if [[ "$SINGLE_MODE" -eq 0 && -n "$ALIGNMENT_FILE" && -s "$W/alignment_check.txt" ]]; then
    {
        printf "\n========================================\n"
        sed 's/^/  /' "$W/alignment_check.txt"
        printf "========================================\n"
    } >> "$W/report.txt"
fi

# ------------------------------------------------------------------------------
# Step 6: Paired-frame analysis  (two-file mode only)
# ------------------------------------------------------------------------------
if [ "$SINGLE_MODE" -eq 1 ]; then
    echo ""
    echo "[6/6] Paired-frame analysis... skipped (single-file mode)"
else
# Reads both aligned logs simultaneously in Python, processing frames in
# lockstep (frame N in A corresponds to frame N in B — same tape content).
# Produces:
#   - A summary section appended to report.txt with aggregate paired metrics:
#       * YAVG difference distribution (fixed offset vs content-correlated)
#       * Clipping coincidence breakdown (both / A-only / B-only / neither)
#       * Differential YDIF (noise isolated from shared scene motion)
#       * VREP coincidence (tape damage vs single-VCR head/tracking problem)
#   - paired_frames.txt: one row per frame where |YAVG_A - YAVG_B| exceeds
#     PAIRED_YAVG_DIFF_THRESHOLD, with per-frame values for targeted visual QC.
#
# Thresholds used (all tunable at the top of this script):
#   CLIP_YHIGH_THRESHOLD      — widespread-clip gate (shared with Steps 4-5)
#   PAIRED_YAVG_DIFF_THRESHOLD — minimum |YAVG_A - YAVG_B| to log a frame
#   PAIRED_VREP_THRESHOLD      — VREP spike level for coincidence analysis
# ------------------------------------------------------------------------------

# Minimum |YAVG_A - YAVG_B| (luma units, 0-255 scale) for a frame to be
# written to paired_frames.txt.  Frames below this threshold are considered
# well-matched and are not individually logged.  Raise to reduce log volume
# on footage with a bright overall signal; lower to catch subtle divergence.
PAIRED_YAVG_DIFF_THRESHOLD=5

# VREP level above which a frame is considered a VREP spike for the purpose
# of coincidence analysis.  signalstats VREP is a percentage (0-100).
# Values above ~10 typically indicate visible line repetition artefacts.
PAIRED_VREP_THRESHOLD=10

echo ""
echo "[6/6] Paired-frame analysis..."

python3 - <<PYEOF
import sys, math

LOG_A       = "$ALIGNED_A"
LOG_B       = "$ALIGNED_B"
REPORT      = "$W/report.txt"
PAIRED_OUT  = "$W/paired_frames.txt"
A_NAME      = """$A_NAME"""
B_NAME      = """$B_NAME"""
CLIP_YHIGH  = $CLIP_YHIGH_THRESHOLD
YAVG_DIFF_T = $PAIRED_YAVG_DIFF_THRESHOLD
VREP_T      = $PAIRED_VREP_THRESHOLD

# ------------------------------------------------------------------
# parse_frames(path) -> generator of dict per frame
# Each dict contains the numeric values of every signalstats key
# present in the log for that frame, plus 'framenum'.
# ------------------------------------------------------------------
def parse_frames(path):
    frame = {}
    with open(path) as fh:
        for line in fh:
            line = line.rstrip()
            if line.startswith("frame:"):
                if frame:
                    yield frame
                # "frame:N    pts:..."  — extract N from first token
                frame = {"framenum": int(line.split()[0].split(":")[1])}
            elif line.startswith("lavfi.signalstats."):
                # "lavfi.signalstats.KEY=VALUE"
                key, _, val = line.partition("=")
                short = key.split(".")[-1]   # e.g. "YAVG"
                try:
                    frame[short] = float(val)
                except ValueError:
                    pass
    if frame:
        yield frame

# ------------------------------------------------------------------
# Accumulators for paired statistics
# ------------------------------------------------------------------
n_paired = 0          # total paired frames processed

# YAVG difference: A - B per frame
yavg_diff_sum  = 0.0
yavg_diff_sum2 = 0.0
yavg_diff_pos  = 0    # frames where A > B (A brighter)
yavg_diff_neg  = 0    # frames where B > A (B brighter)
yavg_diff_eq   = 0    # frames within 1 luma unit (matched)

# Clipping coincidence (widespread clip gate = CLIP_YHIGH)
clip_both  = 0    # both captures clip on this frame
clip_a_only = 0   # only A clips  → A's signal path has less headroom
clip_b_only = 0   # only B clips  → B's signal path has less headroom
clip_none  = 0    # neither clips → content below clip threshold

# Differential YDIF: (YDIF_A - YDIF_B) isolates path noise from scene motion.
# Computed only on non-clipping frames (matched content, no clip inflation).
ydif_diff_sum  = 0.0
ydif_diff_sum2 = 0.0
n_ydif_noclip  = 0

# VREP coincidence: spike in both = tape damage; spike in one = VCR problem.
vrep_both   = 0
vrep_a_only = 0
vrep_b_only = 0

# Divergent-frame log lines (written to paired_frames.txt)
divergent = []

# ------------------------------------------------------------------
# Main lockstep loop
# ------------------------------------------------------------------
gen_a = parse_frames(LOG_A)
gen_b = parse_frames(LOG_B)

for fa, fb in zip(gen_a, gen_b):
    n_paired += 1

    yavg_a = fa.get("YAVG", 0.0)
    yavg_b = fb.get("YAVG", 0.0)
    diff   = yavg_a - yavg_b

    yavg_diff_sum  += diff
    yavg_diff_sum2 += diff * diff

    if   diff >  1.0: yavg_diff_pos += 1
    elif diff < -1.0: yavg_diff_neg += 1
    else:             yavg_diff_eq  += 1

    # Clipping coincidence
    clip_a = fa.get("YHIGH", 0.0) >= CLIP_YHIGH
    clip_b = fb.get("YHIGH", 0.0) >= CLIP_YHIGH
    if   clip_a and clip_b:  clip_both   += 1
    elif clip_a:             clip_a_only += 1
    elif clip_b:             clip_b_only += 1
    else:                    clip_none   += 1

    # Differential YDIF on non-clipping frames only
    if not clip_a and not clip_b:
        dd = fa.get("YDIF", 0.0) - fb.get("YDIF", 0.0)
        ydif_diff_sum  += dd
        ydif_diff_sum2 += dd * dd
        n_ydif_noclip  += 1

    # VREP coincidence
    vrep_a = fa.get("VREP", 0.0) >= VREP_T
    vrep_b = fb.get("VREP", 0.0) >= VREP_T
    if   vrep_a and vrep_b: vrep_both   += 1
    elif vrep_a:            vrep_a_only += 1
    elif vrep_b:            vrep_b_only += 1

    # Log frames where the captures diverge meaningfully
    if abs(diff) >= YAVG_DIFF_T:
        divergent.append(
            "frame=%-6d  YAVG_A=%-6.1f  YAVG_B=%-6.1f  diff=%-+6.1f"
            "  YHIGH_A=%-5.1f  YHIGH_B=%-5.1f  clip_A=%-3s  clip_B=%-3s"
            "  VREP_A=%-5.1f  VREP_B=%-5.1f" % (
                fa["framenum"],
                yavg_a, yavg_b, diff,
                fa.get("YHIGH", 0), fb.get("YHIGH", 0),
                "YES" if clip_a else "no", "YES" if clip_b else "no",
                fa.get("VREP", 0),  fb.get("VREP", 0),
            )
        )

# ------------------------------------------------------------------
# Derived statistics
# ------------------------------------------------------------------
if n_paired == 0:
    print("  [WARN] No paired frames found — logs may be empty or mismatched.")
    sys.exit(0)

yavg_mean_diff = yavg_diff_sum / n_paired
yavg_var_diff  = (yavg_diff_sum2 / n_paired) - (yavg_mean_diff ** 2)
yavg_sd_diff   = math.sqrt(max(yavg_var_diff, 0.0))

if n_ydif_noclip > 0:
    ydif_mean_diff = ydif_diff_sum / n_ydif_noclip
    ydif_var_diff  = (ydif_diff_sum2 / n_ydif_noclip) - (ydif_mean_diff ** 2)
    ydif_sd_diff   = math.sqrt(max(ydif_var_diff, 0.0))
else:
    ydif_mean_diff = ydif_sd_diff = 0.0

# A near-zero mean with low SD = paths are matched in brightness.
# A non-zero mean = one path is consistently brighter (AGC/level difference).
# A near-zero mean with high SD = paths diverge content-dependently (clipping).
if abs(yavg_mean_diff) < 1.0 and yavg_sd_diff < 2.0:
    brightness_interp = "paths well-matched; no systematic level difference"
elif abs(yavg_mean_diff) >= 2.0 and yavg_sd_diff < abs(yavg_mean_diff):
    which = "A" if yavg_mean_diff > 0 else "B"
    brightness_interp = ("capture %s is consistently brighter — "
                         "possible AGC or level difference") % which
else:
    which = "A" if yavg_mean_diff > 0 else "B"
    brightness_interp = ("divergence is content-correlated — "
                         "capture %s clips more on bright frames") % which

# ------------------------------------------------------------------
# Write paired_frames.txt
# ------------------------------------------------------------------
with open(PAIRED_OUT, "w") as fh:
    fh.write("Paired-frame divergence log\n")
    fh.write("A = %s\n" % A_NAME)
    fh.write("B = %s\n" % B_NAME)
    fh.write("Frames where |YAVG_A - YAVG_B| >= %d\n" % YAVG_DIFF_T)
    fh.write("Use these frame numbers with ffmpeg -vf select or a NLE to\n")
    fh.write("jump directly to the divergent content for visual QC.\n")
    fh.write("  ffmpeg -i FILE -vf \"select='eq(n\\,FRAMENUM)'\" -vsync 0 frame.png\n")
    fh.write("\n")
    fh.write("%-6s  %-8s  %-8s  %-7s  %-7s  %-7s  %-7s  %-7s  %-7s  %-7s\n" % (
        "frame", "YAVG_A", "YAVG_B", "diff",
        "YHIGH_A", "YHIGH_B", "clip_A", "clip_B", "VREP_A", "VREP_B"))
    fh.write("-" * 85 + "\n")
    for line in divergent:
        fh.write(line + "\n")
    fh.write("\n%d divergent frames out of %d paired frames (%.1f%%)\n" % (
        len(divergent), n_paired, 100.0 * len(divergent) / n_paired))

print("  %d divergent frames logged → %s" % (len(divergent), PAIRED_OUT))

# ------------------------------------------------------------------
# Append paired analysis section to report.txt
# ------------------------------------------------------------------
W42 = "%-42s"
def row(label, va, vb, better=""):
    print((W42 + " %8s %8s %6s") % (label, va, vb, better))

def pct(n, total):
    return ("%.1f%%" % (100.0 * n / total)) if total else "0.0%"

with open(REPORT, "a") as fh:
    import sys as _sys
    _sys.stdout = fh

    print("")
    print("========================================")
    print("  PAIRED-FRAME ANALYSIS")
    print("  (frame N in A matched to frame N in B)")
    print("========================================")
    print("")
    print("  A = %s" % A_NAME)
    print("  B = %s" % B_NAME)
    print("")
    print("  Paired frames analysed : %d" % n_paired)
    print("  Divergence threshold   : |YAVG_A - YAVG_B| >= %d" % YAVG_DIFF_T)
    print("  Divergent frames logged: %d (%.1f%%)" % (
        len(divergent), 100.0 * len(divergent) / n_paired))
    print("")

    # --- YAVG difference ---
    print("YAVG Difference (A minus B, per paired frame)")
    print("  Mean ~0 + low SD  = paths match in brightness.")
    print("  Mean offset       = one VCR runs consistently brighter (AGC/level).")
    print("  Mean ~0 + high SD = content-correlated divergence (clipping on")
    print("  bright frames pulls one capture up while the other holds detail).")
    print("")
    print((W42 + " %8s") % ("Metric", "Value"))
    print((W42 + " %8s") % ("------", "-----"))
    print((W42 + " %8.3f") % ("  Mean YAVG diff (A-B)", yavg_mean_diff))
    print((W42 + " %8.3f") % ("  StdDev YAVG diff",     yavg_sd_diff))
    print((W42 + " %8d")   % ("  Frames A brighter (diff > +1)", yavg_diff_pos))
    print((W42 + " %8d")   % ("  Frames B brighter (diff < -1)", yavg_diff_neg))
    print((W42 + " %8d")   % ("  Frames matched   (|diff| <= 1)", yavg_diff_eq))
    print((W42 + " %8s")   % ("  Interpretation", ""))
    print("    %s" % brightness_interp)
    print("")

    # --- Clipping coincidence ---
    better_aonly = "B" if clip_a_only > clip_b_only else ("A" if clip_b_only > clip_a_only else "=")
    print("Clipping Coincidence (YHIGH >= %d)" % CLIP_YHIGH)
    print("  'Both clip'   = content is too bright for either VCR; unavoidable.")
    print("  'A-only clip' = A's signal path has less headroom than B.")
    print("  'B-only clip' = B's signal path has less headroom than A.")
    print("  Fewer A-only or B-only frames = that path handles highlights better.")
    print("")
    print((W42 + " %8s %8s") % ("Metric", "Frames", "Pct"))
    print((W42 + " %8s %8s") % ("------", "------", "---"))
    print((W42 + " %8d %8s") % ("  Both clip",   clip_both,   pct(clip_both,   n_paired)))
    print((W42 + " %8d %8s") % ("  A-only clip", clip_a_only, pct(clip_a_only, n_paired)))
    print((W42 + " %8d %8s") % ("  B-only clip", clip_b_only, pct(clip_b_only, n_paired)))
    print((W42 + " %8d %8s") % ("  Neither clip",clip_none,   pct(clip_none,   n_paired)))
    if clip_a_only != clip_b_only:
        worse  = "A" if clip_a_only > clip_b_only else "B"
        excess = abs(clip_a_only - clip_b_only)
        print("  → Capture %s clips alone on %d more frames — signal path headroom deficit." % (worse, excess))
    else:
        print("  → A-only and B-only counts equal — no clear headroom winner.")
    print("")

    # --- Differential YDIF ---
    print("Differential YDIF on non-clipping frames (A minus B)")
    print("  Both captures see the same scene motion so YDIF_A - YDIF_B")
    print("  cancels the motion component, leaving only the path noise")
    print("  difference.  Computed on %d non-clipping frames." % n_ydif_noclip)
    print("  Mean > 0 = A noisier; Mean < 0 = B noisier.")
    print("  SD measures consistency; high SD = noise is intermittent.")
    print("")
    print((W42 + " %8s") % ("Metric", "Value"))
    print((W42 + " %8s") % ("------", "-----"))
    print((W42 + " %8.3f") % ("  Mean diff-YDIF (A-B)", ydif_mean_diff))
    print((W42 + " %8.3f") % ("  StdDev diff-YDIF",     ydif_sd_diff))
    if n_ydif_noclip > 0:
        if abs(ydif_mean_diff) < 0.3:
            print("  → Noise floors are comparable on non-clipping frames.")
        else:
            noisier = "A" if ydif_mean_diff > 0 else "B"
            print("  → Capture %s has a higher noise floor on clean frames." % noisier)
    print("")

    # --- VREP coincidence ---
    print("VREP Coincidence (VREP >= %.0f%%)" % VREP_T)
    print("  VREP spikes in both captures on the same frame = tape damage")
    print("  at that point (both VCRs see the same problem).")
    print("  Spikes in only one capture = head clog or tracking problem")
    print("  on that specific VCR, not a tape quality issue.")
    print("")
    print((W42 + " %8s %8s") % ("Metric", "Frames", "Pct"))
    print((W42 + " %8s %8s") % ("------", "------", "---"))
    print((W42 + " %8d %8s") % ("  Both spike",   vrep_both,   pct(vrep_both,   n_paired)))
    print((W42 + " %8d %8s") % ("  A-only spike", vrep_a_only, pct(vrep_a_only, n_paired)))
    print((W42 + " %8d %8s") % ("  B-only spike", vrep_b_only, pct(vrep_b_only, n_paired)))
    if vrep_a_only > 5 or vrep_b_only > 5:
        worse = "A" if vrep_a_only > vrep_b_only else "B"
        print("  → Capture %s has more solo VREP spikes — check head/tracking." % worse)
    else:
        print("  → VREP spikes are shared or negligible — tape quality rather than VCR.")
    print("")
    print("  Divergent frame detail: %s" % PAIRED_OUT)
    print("========================================")

    _sys.stdout = _sys.__stdout__

PYEOF

# Report is printed once at the end of Step 7.  Do not cat here.
echo ""
echo "Full per-frame logs : $W/a_stats.log  $W/b_stats.log"
echo "Aligned logs        : $W/a_aligned.log  $W/b_aligned.log"
echo "Dropout detail      : $W/dropouts_a.txt  $W/dropouts_b.txt"
echo "Divergent frames    : $W/paired_frames.txt"
echo "Report              : $W/report.txt"

fi  # end two-file mode Step 6

# ------------------------------------------------------------------------------
# Step 7: Full pixel luma histogram  (--histogram only)
# ------------------------------------------------------------------------------
# Requires a second ffmpeg decode pass — see compute_histogram() helper above.
# Written to luma_hist_a.txt (and luma_hist_b.txt in two-file mode).
# ------------------------------------------------------------------------------

if [ "$RUN_HISTOGRAM" -eq 1 ]; then
    echo ""
    echo "[7/7] Computing luma pixel histogram..."

    # Check numpy is available before starting the expensive decode.
    if ! python3 -c "import numpy" 2>/dev/null; then
        confirm_continue "numpy not found — luma histogram requires it. Install with: sudo apt install python3-numpy. Use --no-histogram to skip the histogram and avoid this dependency."
        RUN_HISTOGRAM=0
    fi
fi

if [ "$RUN_HISTOGRAM" -eq 1 ]; then
    compute_histogram "$A" "$W/luma_hist_a.txt" "Capture A"
    if [ "$SINGLE_MODE" -eq 0 ]; then
        compute_histogram "$B" "$W/luma_hist_b.txt" "Capture B"
    fi

    # Append histogram to report for reference.
    {
        echo ""
        echo "========================================"
        echo "  LUMA PIXEL HISTOGRAM"
        echo "  (see luma_hist_a.txt / luma_hist_b.txt for full 0-255 range)"
        echo "========================================"
        echo ""
        echo "Dark-end distribution (Y=0-35):"
        echo "  A spike at Y=0 may indicate noise pushed below the DV black floor."
        echo "  Values Y=0-15 can occur from tape noise or AGC; they are captured"
        echo "  signal and are displayable, but indicate the signal dipped below"
        echo "  the nominal DV black level (Y=16).  Y=16 is nominal DV black."
        echo ""
        printf "%-4s  %-17s  %-6s\n" "Y" "Count (A)" "Pct (A)"
        printf "%-4s  %-17s  %-6s\n" "---" "---------" "-------"
        awk 'NR>6 && $1+0 <= 35 {printf "%-4s  %-17s  %-6s\n", $1, $2, $3}' \
            "$W/luma_hist_a.txt"
        if [ "$SINGLE_MODE" -eq 0 ] && [ -f "$W/luma_hist_b.txt" ]; then
            echo ""
            printf "%-4s  %-17s  %-6s\n" "Y" "Count (B)" "Pct (B)"
            printf "%-4s  %-17s  %-6s\n" "---" "---------" "-------"
            awk 'NR>6 && $1+0 <= 35 {printf "%-4s  %-17s  %-6s\n", $1, $2, $3}' \
                "$W/luma_hist_b.txt"
        fi
        echo ""
        echo "Bright-end distribution (Y=220-255):"
        echo ""
        printf "%-4s  %-17s  %-6s\n" "Y" "Count (A)" "Pct (A)"
        printf "%-4s  %-17s  %-6s\n" "---" "---------" "-------"
        awk 'NR>6 && $1+0 >= 220 {printf "%-4s  %-17s  %-6s\n", $1, $2, $3}' \
            "$W/luma_hist_a.txt"
        if [ "$SINGLE_MODE" -eq 0 ] && [ -f "$W/luma_hist_b.txt" ]; then
            echo ""
            printf "%-4s  %-17s  %-6s\n" "Y" "Count (B)" "Pct (B)"
            printf "%-4s  %-17s  %-6s\n" "---" "---------" "-------"
            awk 'NR>6 && $1+0 >= 220 {printf "%-4s  %-17s  %-6s\n", $1, $2, $3}' \
                "$W/luma_hist_b.txt"
        fi
    } >> "$W/report.txt"
else
    echo ""
    echo "Tip: re-run with --no-histogram to skip the pixel luma distribution"
    echo "     if you only need the signalstats metrics."
fi

# Print the complete report (with histogram appended if requested) exactly once.
cat "$W/report.txt"

echo ""
if [ "$SINGLE_MODE" -eq 1 ]; then
    echo "Per-frame log  : $W/a_stats.log"
    echo "Dropout detail : $W/dropouts_a.txt"
    echo "Audio metrics  : $W/audio_metrics_a.txt"
    echo "Report         : $W/report.txt"
    [ "$RUN_HISTOGRAM" -eq 1 ] && echo "Luma histogram : $W/luma_hist_a.txt"
else
    echo "Full per-frame logs : $W/a_stats.log  $W/b_stats.log"
    echo "Aligned logs        : $W/a_aligned.log  $W/b_aligned.log"
    echo "Dropout detail      : $W/dropouts_a.txt  $W/dropouts_b.txt"
    echo "Audio metrics       : $W/audio_metrics_a.txt  $W/audio_metrics_b.txt"
    echo "Divergent frames    : $W/paired_frames.txt"
    echo "Report              : $W/report.txt"
    if [ "$RUN_HISTOGRAM" -eq 1 ]; then
        echo "Luma histograms     : $W/luma_hist_a.txt  $W/luma_hist_b.txt"
    fi
fi
echo ""
echo "Done."
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
