#!/usr/bin/env bash
# vhs_quality.sh
# Usage: ./vhs_quality.sh [--sample SECONDS] [--no-histogram] [--histogram-only] [--correction-cmd] <session_dir_a> [session_dir_b]
#
# Each argument is a capture session directory produced by capture_passthrough.sh
# or capture_tape.sh.  The directory must contain exactly one video file
# (.dv, .avi, .mpg, .mp4, or .mkv) and should contain the dvgrab .log file
# of the same base name.  The video file and
# .log file are resolved automatically; no need to specify file paths directly.
#
# If multiple .dv files are found (should not happen for VCR sessions — the VCR
# is never paused) a warning is emitted and the first file (segment 001) is used.
# If the dvgrab .log is absent the integrity check falls back to frame-count
# arithmetic with a note; all other analysis proceeds normally.
#
# With ONE directory: produces a single-capture report focused on brightness
# calibration metrics (mean_yavg, widespread_clip, highlight_var, YMAX and
# YAVG distributions).  Useful for confirming whether a Hauppauge brightness
# setting is attenuating the signal correctly before committing to a full
# 37-minute capture.
#
# With TWO directories: analyses both captures independently, aligns them by
# audio peak, and produces a side-by-side report plus paired-frame analysis.
#
# Options:
#   --sample SECONDS   Analyse only the first SECONDS seconds of each file.
#                      Useful for a quick indicative result before committing
#                      to a full run (37 min DV ≈ 15-25 min; 120s sample ≈ 1 min).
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
#   a_stats.log         - per-frame signalstats for capture A
#   a_aligned.log       - trimmed/aligned log (two-file mode only)
#   dropouts_a.txt      - frames flagged as dropouts in A
#   psnrf_a.log         - PSNRf inter-field dips with timecodes for mpv seeking
#   audio_metrics_a.txt - per-window RMS log used for Hi-Fi crackle detection
#   report.txt          - quality report including luma histogram bright-end summary
#   luma_hist_a.txt     - full luma histogram for A (skipped with --no-histogram)
#   [two-session mode only:]
#   b_stats.log, b_aligned.log, dropouts_b.txt, paired_frames.txt
#   psnrf_b.log         - PSNRf inter-field dips for capture B
#   audio_metrics_b.txt - per-window RMS log for capture B
#   luma_hist_b.txt     - full luma histogram for B (skipped with --no-histogram)

{
VERSION="1.0.0"

main() {
set -euo pipefail

ORIGINAL_ARGS=("$@")
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../../lib/run_lib.sh" || exit 1

# ------------------------------------------------------------------------------
# Arguments
# ------------------------------------------------------------------------------
SAMPLE_DURATION=""      # empty = full file; set to seconds string if --sample given
RUN_HISTOGRAM=1         # 1 = run by default; 0 = skip (--no-histogram)
HISTOGRAM_ONLY=0        # 1 = skip Steps 1-6, run only integrity check + histogram
SHOW_CORRECTION_CMD=0   # 1 = emit ffmpeg correction command (--correction-cmd)

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] <session_dir_a> [session_dir_b]

Each argument is a capture session directory produced by capture_passthrough.sh
or capture_tape.sh, containing one .dv file and the dvgrab .log of the same
base name.  Files are resolved automatically from the directory.

With ONE directory : single-capture brightness calibration report.
With TWO directories: side-by-side comparison with paired-frame analysis.

Options:
  --sample SECONDS    Analyse only the first SECONDS seconds of each file.
                      Useful for a quick indicative result before a full run.
                      (37 min DV ≈ 15-25 min analysis; 120s sample ≈ 1 min.)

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

Output is written to a timestamped subdirectory inside session_dir_a.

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
# resolve_session DIR LABEL
# Resolves a capture session directory to its video file and dvgrab .log file.
# Sets the caller's video file and DVGRAB_LOG variables (via echo; caller uses
# read to capture).  Prints warnings for unexpected conditions but only exits
# on hard errors (no supported video file found).
#
# Supported extensions: .dv (raw DV), .avi, .mpg, .mp4, .mkv
#
# Expected directory contents (from capture_passthrough.sh / capture_tape.sh):
#   SESSION/SESSION001.dv   — raw DV stream (single file for VCR sessions)
#   SESSION/SESSION.log     — dvgrab progress and integrity log
# For non-DV sources (e.g. DVD rips) no .log file is expected; the integrity
# check will fall back to frame-count arithmetic only.
# ------------------------------------------------------------------------------
resolve_session() {
    local DIR="$1"
    local LABEL="$2"

    [[ -d "$DIR" ]] || { echo "[ERROR] Capture $LABEL: not a directory: $DIR" >&2; exit 1; }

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
            exit 1
            ;;
        1)  ;;
        *)
            echo "[ERROR] Capture $LABEL: ${#video_files[@]} video files found in $DIR" >&2
            echo "        Only one video file is expected per session directory." >&2
            echo "        If you trimmed the capture, remove the untrimmed original first." >&2
            echo "        Files found:" >&2
            for f in "${video_files[@]}"; do echo "          $f" >&2; done
            # Signal error via stdout token: exit 1 inside process
            # substitution may not propagate to the parent shell.
            printf "ERROR\tERROR\n"
            exit 1
            ;;
    esac

    if (( ${#log_files[@]} == 0 )); then
        mapfile -t log_files < <(python3 "$RUN_MANIFEST_TOOL" source-logs "$(run_root)" "${video_files[0]}" 2>/dev/null)
    fi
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

# Resolve session directories into .dv paths and dvgrab log paths.
{ read -r A DVGRAB_LOG_A; } < <(resolve_session "$1" "A")
[ "$A" = "ERROR" ] && exit 1
B=""
DVGRAB_LOG_B=""
if [ "$#" -ge 2 ]; then
    { read -r B DVGRAB_LOG_B; } < <(resolve_session "$2" "B")
    [ "$B" = "ERROR" ] && exit 1
fi

# SINGLE_MODE=1 when only one capture is provided.  Steps that require two
# files (audio alignment, B signalstats, log trimming, paired analysis) are
# skipped entirely.  The report is a single-column brightness calibration
# summary rather than a side-by-side comparison.
SINGLE_MODE=0
[ -z "$B" ] && SINGLE_MODE=1

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

run_start quality "vhs-quality-$(basename "${A%.*}")" "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$A" "${B:-}")" || exit 1
W="$RUN_DIR/artifacts"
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
# motion and genuine glitches on typical VHS footage. Lower to 10 if dropouts
# are being missed on low-contrast content; raise to 30 to be more selective.
DROPOUT_YAVG_DEV_MIN=20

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
# bright reflective surface visible in the lower half). We measure the
# variance of YAVG across those frames: a VCR
# that clips highlights produces near-constant YAVG on hot frames (variance
# near zero); a VCR with headroom shows genuine texture variation (higher
# variance).  Adjust upward if your content is uniformly very bright.
HIGHLIGHT_YHIGH_THRESHOLD=210

# Multiplier (K) for Hi-Fi audio crackle detection.  A 0.1-second window is
# flagged as a crackle burst when its RMS energy exceeds:
#   mean_rms + K x stddev_rms
# Music has strong transients, so K=3.0 avoids false positives from
# musical peaks while still catching the broader, denser noise bursts that
# characterise VHS Hi-Fi head dropout.  Raise to 3.5 if legitimate musical
# peaks are being miscounted; lower to 2.5 on quiet speech-only content.
AUDIO_CRACKLE_K=3.0

# PSNRf threshold (dB) for inter-field artifact detection.  PSNRf measures
# the Peak Signal-to-Noise Ratio between the odd and even fields of each
# interlaced frame.  During normal playback the two fields are highly similar
# and PSNRf stays well above this threshold (typically 40-60 dB on clean VHS).
# A head clog, TBC line-repeat, or partial tape contact failure makes the
# fields diverge — PSNRf drops sharply at that frame.  Frames below this
# threshold are logged to psnrf_a.log / psnrf_b.log with their timestamps.
# 30 dB is a conservative floor: genuine field divergence from analog artifacts
# produces dips well below 30 dB while normal scene motion (which causes only
# minor inter-field differences) stays comfortably above it.
PSNRF_DIP_THRESHOLD=30

# ------------------------------------------------------------------------------
# Helper: compute_audio_metrics INFILE OUTFILE LABEL
# Extracts per-window (0.1s) RMS levels from INFILE using ffmpeg astats, then
# uses Python to compute aggregate Hi-Fi crackle metrics.  Results are written
# as key=value lines to stdout (captured by the caller) AND the raw per-window
# RMS log is saved to OUTFILE for offline inspection.
#
# Metrics produced:
#   audio_rms_mean        - mean RMS level across all windows (dBFS)
#   audio_rms_stddev      - stddev of per-window RMS expressed as dB above mean
#   audio_crackle_windows - windows where RMS > mean + K*stddev (Hi-Fi dropout)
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
    fh.write("VHS Hi-Fi audio quality -- per-window RMS log\n")
    fh.write(f"  Window size    : 0.1s (asetnsamples=4410 at 44100 Hz, reset=1)\n")
    fh.write(f"  Total windows  : {n}\n")
    fh.write(f"  Crackle K      : {crackle_k}\n")
    fh.write(f"  Mean RMS       : {to_db(mean_rms):.2f} dBFS\n")
    fh.write(f"  Crackle thresh : {to_db(threshold):.2f} dBFS "
             f"(mean + {crackle_k}*stddev)\n")
    fh.write(f"\n")
    fh.write(f"{'PTS (s)':>10}  {'RMS (dBFS)':>12}  {'RMS_L (dBFS)':>14}  {'RMS_R (dBFS)':>14}  {'Flag':>7}\n")
    fh.write(f"{'-------':>10}  {'----------':>12}  {'------------':>14}  {'------------':>14}  {'----':>7}\n")
    for i, (pts_t, l, r, _pk, _dcl, _dcr, _pkl, _pkr) in enumerate(windows):
        l_db = to_db(l or 0.0)
        r_db = to_db(r) if (has_stereo and r is not None) else float('nan')
        r_str = f"{r_db:14.2f}" if not (r_db != r_db) else f"{'N/A':>14}"
        flag = "CRACKLE" if rms_vals[i] > threshold else ""
        fh.write(f"{pts_t:10.3f}  {to_db(rms_vals[i]):12.2f}  {l_db:14.2f}  {r_str}  {flag:>7}\n")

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
    # accumulation for the same reason as the signalstats crop above — VHS head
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
# Helper: compute_psnrf INFILE OUTFILE LABEL
# Measures inter-field PSNRf (Peak Signal-to-Noise Ratio between the odd and
# even fields of each interlaced frame) for luma only.
#
# Method: split the luma plane, separate top/bottom fields, run psnr between
# them.  ffmpeg's psnr filter writes one stats line per frame to stats_file.
#
# A healthy interlaced VHS capture has both fields highly correlated (same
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
# The crop=720:472:0:0 applied in Step 2 is NOT applied here: the psnr filter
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
    #   n:N mse_avg:M mse_y:Y mse_u:U mse_v:V psnr_avg:P psnr_y:Y ... pts_time:T
    # We capture only the luma PSNRf (psnr_y) and pts_time for each frame.
    #
    # Filter graph explanation:
    #   extractplanes=y        — extract only the Y (luma) plane; ignore chroma
    #   split[f][g]            — duplicate the luma stream
    #   [f]field=top[top]      — odd lines (field 1)
    #   [g]field=bottom[bot]   — even lines (field 2)
    #   [top][bot]psnr=...     — compute per-frame PSNR between the two fields
    #
    # stats_file=- routes frame stats to stdout; -f null - discards video output.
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
    awk -v threshold="$PSNRF_DIP_THRESHOLD" -v outfile="$OUTFILE" '
    BEGIN {
        n = 0; sum_psnr = 0; dips = 0; min_psnr = 9999
        print "PSNRf inter-field dips (psnr_y < " threshold " dB):" > outfile
    }
    {
        # Each psnr stats line is space-separated key:value pairs.
        psnr_y = ""; pts = ""; frame_n = ""
        for (i = 1; i <= NF; i++) {
            split($i, kv, ":")
            if (kv[1] == "psnr_y")   psnr_y  = kv[2] + 0
            if (kv[1] == "pts_time") pts      = kv[2] + 0
            if (kv[1] == "n")        frame_n  = kv[2] + 0
        }
        if (psnr_y == "" || psnr_y <= 0) next

        n++
        sum_psnr += psnr_y
        if (psnr_y < min_psnr) min_psnr = psnr_y

        if (psnr_y < threshold) {
            dips++
            # Format timestamp as HH:MM:SS.mmm for direct mpv seeking.
            h = int(pts / 3600)
            m = int((pts % 3600) / 60)
            s = pts % 60
            printf "frame=%-6d  time=%02d:%02d:%06.3f  psnr_y=%6.2f dB\n",
                frame_n, h, m, s, psnr_y > outfile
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
        elif python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)" \
            "${PEAK_A}" "${PEAK_B}"; then
            OFFSET_FRAMES=$(python3 -c \
                "import sys; print(round(abs(float(sys.argv[1]) - float(sys.argv[2])) * float(sys.argv[3])))" \
                "${PEAK_A}" "${PEAK_B}" "${FPS_A}")
            SKIP_A=$OFFSET_FRAMES
            SKIP_B=0
            echo "  A has more content before peak (${PEAK_A}s vs ${PEAK_B}s); A log will be trimmed by ${OFFSET_FRAMES} frames at ${FPS_A} fps."
        else
            OFFSET_FRAMES=$(python3 -c \
                "import sys; print(round(abs(float(sys.argv[1]) - float(sys.argv[2])) * float(sys.argv[3])))" \
                "${PEAK_A}" "${PEAK_B}" "${FPS_B}")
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
# analysis.  VHS head switching noise appears in the bottom ~8 lines and causes
# spurious YDIF spikes, elevated YMAX, and inflated dropout counts if not masked.
# Do NOT remove or simplify this crop — without it quality metrics are corrupted
# by head switching artefacts that are not representative of picture content.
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

# ------------------------------------------------------------------------------
# Step 2b: Audio quality metrics (Hi-Fi crackle detection)
# ------------------------------------------------------------------------------
# Runs on the original (un-trimmed) files so the full tape duration is assessed.
# Audio alignment is not required — each capture is measured independently.
# Results are stored as key=value strings in AAM_A / AAM_B and written to
# audio_metrics_a.txt / audio_metrics_b.txt in the output directory.
# ------------------------------------------------------------------------------
echo ""
echo "[2b/6] Analysing audio quality (Hi-Fi crackle detection, K=${AUDIO_CRACKLE_K})..."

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

# ------------------------------------------------------------------------------
# Step 2c: PSNRf inter-field analysis
# ------------------------------------------------------------------------------
# Computes per-frame PSNR between the odd and even fields of each interlaced
# frame (luma only).  A healthy VHS capture has both fields highly correlated;
# head clogs, TBC line-repeat artifacts, and partial tape contact failures
# cause field divergence — a PSNRf dip — that the YDIF-based dropout detector
# (Step 4) may miss because the damage is field-level rather than frame-level.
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
get_psnrf() { echo "$2" | grep "^$1=" | cut -d= -f2; }

PSNRF_MEAN_A=$(get_psnrf psnrf_mean "$PSNRF_A")
PSNRF_MIN_A=$(get_psnrf  psnrf_min  "$PSNRF_A")
PSNRF_DIPS_A=$(get_psnrf psnrf_dips "$PSNRF_A")

if [ "$SINGLE_MODE" -eq 0 ]; then
    PSNRF_MEAN_B=$(get_psnrf psnrf_mean "$PSNRF_B")
    PSNRF_MIN_B=$(get_psnrf  psnrf_min  "$PSNRF_B")
    PSNRF_DIPS_B=$(get_psnrf psnrf_dips "$PSNRF_B")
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
# Detection logic (ported from detect_dropouts_v2.py, YDIF-spike mode):
#
# A genuine single-frame dropout or brightness spike produces TWO consecutive
# high-YDIF frames:
#   frame N:   high YDIF  — bad frame differs from the previous good frame
#   frame N+1: high YDIF  — return to normal differs from the bad frame
#   frame N+2: normal YDIF — content has settled
#
# A scene cut produces only ONE high-YDIF frame (content changes and stays
# changed), so the two-consecutive requirement suppresses scene cuts without
# needing YMIN/YMAX checks.
#
# An additional YAVG-deviation check suppresses fast camera motion: motion
# has high YDIF but YAVG stays within the normal scene range.  A genuine
# dropout causes an abrupt whole-frame luma excursion visible as a large
# deviation from the neighbouring frames' YAVG.
#
# Output format: FRAME  TIME(HH:MM:SS.mmm)  YDIF  YMIN  YMAX  YAVG
# ------------------------------------------------------------------------------
echo ""
echo "[4/6] Detecting dropouts (YDIF threshold: ${DROPOUT_YDIF_THRESHOLD}, YAVG dev min: ${DROPOUT_YAVG_DEV_MIN})..."

extract_dropouts() {
    local LOG="$1"
    local OUT="$2"
    awk -v thresh="$DROPOUT_YDIF_THRESHOLD" \
        -v yavg_dev_min="$DROPOUT_YAVG_DEV_MIN" '
        # Collect per-frame signalstats into parallel arrays indexed by
        # frame sequence number (0-based).  We need a three-frame window
        # (N-1, N, N+1) to apply the two-consecutive-spike test, so we
        # buffer all frames and do a second pass in END.
        /^frame:/ {
            if (cur_frame != "") {
                # Store completed frame data.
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
            # Flush last frame.
            if (cur_frame != "") {
                f_num[idx]  = cur_frame
                f_ydif[idx] = ydif  + 0
                f_ymin[idx] = ymin  + 0
                f_ymax[idx] = ymax  + 0
                f_yavg[idx] = yavg  + 0
                idx++
            }

            # Two-consecutive-spike test over the buffered frames.
            # i is the candidate bad frame; i-1 and i+1 are its neighbours.
            # Skip i=0 (YDIF[0]=0, no previous frame) and the last frame
            # (no i+1 to check).
            for (i = 1; i < idx - 1; i++) {
                if (f_ydif[i] >= thresh && f_ydif[i+1] >= thresh) {
                    # Require return to normal on frame i+2 (suppresses
                    # sustained high-YDIF runs such as scene transitions).
                    if (i + 2 < idx && f_ydif[i+2] >= thresh)
                        continue
                    # YAVG deviation from neighbours: suppress motion artefacts.
                    prev_yavg = f_yavg[i-1]
                    next_yavg = f_yavg[i+1]
                    neighbour_avg = (prev_yavg + next_yavg) / 2.0
                    dev = f_yavg[i] - neighbour_avg
                    if (dev < 0) dev = -dev
                    if (dev < yavg_dev_min)
                        continue
                    t = f_num[i] / 29.97
                    h = int(t / 3600); m = int((t % 3600) / 60); s = t % 60
                    printf "frame=%-6d  time=%02d:%02d:%06.3f  YDIF=%-7.2f  YMIN=%-4d  YMAX=%-4d  YAVG=%-7.3f\n",
                        f_num[i], h, m, s, f_ydif[i], f_ymin[i], f_ymax[i], f_yavg[i]
                    # Advance past the return frame to avoid double-counting.
                    i++
                }
            }
        }
    ' "$LOG" > "$OUT"
    echo "  $(wc -l < "$OUT") dropout/spike frames found → $OUT"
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
                # A clipping VCR produces near-constant YAVG on these frames
                # (variance → 0); a VCR with headroom shows real variation.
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

# ------------------------------------------------------------------------------
# Helper: _emit_optimal_cmd LABEL INFILE MEAN_YAVG MEAN_UAVG MEAN_VAVG
#                            CHROMA_RANGE SILENT_CH CAST_DESC
#                            HARD_CLIP_FRAMES TOTAL_FRAMES
#
# Computes and emits a ready-to-run ffmpeg command based on all available
# signal metrics.  Called unconditionally in the report (no flag required).
#
# Parameters derived from metrics:
#
#   Luma (gamma):
#     gamma = log(mean_yavg/255) / log(128/255)
#     When mean_yavg is close to 128 (115-145) no luma adjustment is emitted.
#     Above 145: gamma < 1 (compress bright signal).
#     Below 115: gamma > 1 (lift dark signal).
#     Full 0-255 range — no 16/235 anchoring.
#
#   Colour (gamma_r / gamma_b via eq filter):
#     V (Cr) deviation from 128 affects red: gamma_r = 1 + (128-V)/128 * 0.5
#     U (Cb) deviation from 128 affects blue: gamma_b = 1 + (128-U)/128 * 0.5
#     Skipped when chroma_bias < 4 (noise-level deviations).
#
#   Saturation:
#     If mean chroma bandwidth < 50, modestly boost saturation toward 1.3.
#     Saturation is not boosted past 1.5 to avoid over-saturation artefacts.
#
#   Audio:
#     L-silent / L-weak  → duplicate R to both channels
#     R-silent / R-weak  → duplicate L to both channels
#     none / both-silent → no audio filter
#
#   Warning level (embedded in generated script):
#     0 — no warning: dark tape (gamma > 1) or hot tape with no clipping
#     1 — caution:    hot tape (gamma < 1) with some clipping (<=10%)
#     2 — not advised: hot tape (gamma < 1) with heavy clipping (>10%)
#     Clipping that is already baked into the capture cannot be recovered
#     by any post-processing.  The warning is shown prominently in the
#     generated script and level 2 requires an explicit "yes" to proceed.
#
# Uses the ffmpeg eq filter (YUV-native, 4.x compatible).  Output file
# is named with _adjusted suffix.
# ------------------------------------------------------------------------------
_emit_optimal_cmd() {
    local label="$1" infile="$2" mean_yavg="$3" mean_uavg="$4" mean_vavg="$5"
    local chroma_range="$6" silent_ch="$7" cast_desc="${8:-unknown}"
    local hard_clip_frames="${9:-0}" total_frames="${10:-1}"

    # Compute clip percentage now; warn_level is finalised later once
    # gamma is known (after the awk parameter block below).
    local clip_pct warn_level
    clip_pct=$(awk -v h="$hard_clip_frames" -v t="$total_frames" \
        'BEGIN{printf "%.1f", (t>0)?100*h/t:0}')
    warn_level=0

    local base outfile codec video_codec container_ext
    base="${infile%.*}"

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
        video_codec="-c:v ffv1 -level 3 -coder 1 -context 1"
        container_ext="mkv"
    else
        video_codec="-c:v libx264 -crf 16 -preset slower"
        container_ext="mkv"
    fi
    outfile="${base}_adjusted.${container_ext}"

    # Compute all adjustment parameters in a single awk invocation.
    local params
    params=$(awk -v yavg="$mean_yavg" -v uavg="$mean_uavg" -v vavg="$mean_vavg" \
                 -v crng="$chroma_range" \
    'BEGIN {
        # --- Luma gamma ---
        # Maps mean_yavg to 128 via a smooth power curve over 0-255.
        # gamma = log(mean_yavg/255) / log(128/255)
        # Values near 128 (115-145): no adjustment needed.
        LOG_TARGET = log(128/255)   # log(0.502) ≈ -0.689
        if (yavg > 0 && yavg < 115) {
            gamma = log(yavg/255) / LOG_TARGET
            need_luma = 1
        } else if (yavg > 145) {
            gamma = log(yavg/255) / LOG_TARGET
            need_luma = 1
        } else {
            gamma = 1.0
            need_luma = 0
        }
        # Clamp to eq filter range (0.1-10.0).
        if (gamma < 0.1) gamma = 0.1
        if (gamma > 10)  gamma = 10

        # --- Colour correction ---
        # V (Cr) deviation drives red; U (Cb) deviation drives blue.
        # Positive correction = boost that channel (gamma > 1 in eq lifts midtones).
        chroma_bias = sqrt((uavg-128)^2 + (vavg-128)^2)
        if (chroma_bias >= 4) {
            gamma_r = 1.0 + (128-vavg)/128 * 0.5
            gamma_b = 1.0 + (128-uavg)/128 * 0.5
            # Clamp to 0.5-2.0 (conservative; avoids overcorrection).
            if (gamma_r < 0.5) gamma_r = 0.5
            if (gamma_r > 2.0) gamma_r = 2.0
            if (gamma_b < 0.5) gamma_b = 0.5
            if (gamma_b > 2.0) gamma_b = 2.0
            need_colour = 1
        } else {
            gamma_r = 1.0; gamma_b = 1.0
            need_colour = 0
        }

        # --- Saturation ---
        if (crng > 0 && crng < 50) {
            sat = 1.0 + (50-crng)/50 * 0.6
            if (sat > 1.5) sat = 1.5
            need_sat = 1
        } else {
            sat = 1.0
            need_sat = 0
        }

        printf "gamma=%.3f\n",   gamma
        printf "gamma_r=%.3f\n", gamma_r
        printf "gamma_b=%.3f\n", gamma_b
        printf "sat=%.3f\n",     sat
        printf "need_luma=%d\n", need_luma
        printf "need_colour=%d\n",need_colour
        printf "need_sat=%d\n",  need_sat
    }')

    local gamma gamma_r gamma_b sat need_luma need_colour
    gamma=$(    echo "$params" | grep '^gamma='   | grep -v gamma_r | grep -v gamma_b | cut -d= -f2)
    gamma_r=$(  echo "$params" | grep '^gamma_r=' | cut -d= -f2)
    gamma_b=$(  echo "$params" | grep '^gamma_b=' | cut -d= -f2)
    sat=$(      echo "$params" | grep '^sat='     | cut -d= -f2)
    need_luma=$(echo "$params" | grep '^need_luma='   | cut -d= -f2)
    need_colour=$(echo "$params"|grep '^need_colour=' | cut -d= -f2)

    # Now that gamma is known, finalise warn_level.
    # Only hot tapes (gamma < 1, mean_yavg > 145) need a warning; lifting
    # a dark tape is generally safe and appropriate.
    warn_level=0
    if awk -v g="$gamma" 'BEGIN{exit !(g+0 < 1.0)}'; then
        if awk -v p="$clip_pct" 'BEGIN{exit !(p+0 > 10.0)}'; then
            warn_level=2   # hot tape, heavy clipping — not advised
        elif awk -v h="$hard_clip_frames" 'BEGIN{exit !(h+0 > 0)}'; then
            warn_level=1   # hot tape, some clipping — correction is cosmetic
        fi
    fi

    # Build audio filter string from silent-channel classification.
    local af_arg=""
    case "${silent_ch:-none}" in
        L-silent|L-weak)  af_arg="pan=stereo|c0=c1|c1=c1" ;;
        R-silent|R-weak)  af_arg="pan=stereo|c0=c0|c1=c0" ;;
    esac

    # Derive audio routing mode for the generated script from af_arg.
    local audio_mode="stereo"
    [ "$af_arg" = "pan=stereo|c0=c1|c1=c1" ] && audio_mode="right"
    [ "$af_arg" = "pan=stereo|c0=c0|c1=c0" ] && audio_mode="left"

    # Script path sits next to the input file.
    local script_path="${base}_adjust.sh"
    local script_name
    script_name=$(basename "$script_path")

    # ------------------------------------------------------------------
    # Write the adjustment script.
    # Dynamic values (parameters, paths, computed metrics) are written
    # with printf so outer-shell variables expand at generation time.
    # All static boilerplate (functions, argument parser, show_summary,
    # and main body) is written with a single-quoted heredoc so ${VAR}
    # tokens reach the generated script literally and expand only when
    # that script actually runs.
    # ------------------------------------------------------------------
    {
        printf '#!/usr/bin/env bash\n'
        printf '# =============================================================\n'
        printf '#  VHS Adjustment Script — generated by vhs_quality.sh\n'
        printf '#  Source    : %q\n' "$infile"
        printf '#  Colour cast: %q\n' "$cast_desc"
        printf '#  Generated : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '# =============================================================\n'
        printf '#  Edit the parameters below, or pass --help for full guidance.\n'
        printf '#  Run:              bash %q\n' "$script_name"
        printf '#  Preview 60 s:     SAMPLE=1 bash %q\n' "$script_name"
        printf '#  Override a value: bash %q --gamma 1.8\n' "$script_name"
        printf '# =============================================================\n'
        printf '\n'
        printf '# --- GAMMA (mid-tone brightness — the main brightness control) ---\n'
        printf '#\n'
        printf '#   Acts like the Picture/Gamma dial on a camera viewfinder or\n'
        printf '#   the backlight/gamma control on a calibrated monitor.\n'
        printf '#   Lifts mid-tones via a smooth power curve over the full\n'
        printf '#   0-255 luma range; blacks and highlights are affected less\n'
        printf '#   than a plain brightness shift would.\n'
        printf '#\n'
        printf '#   1.0   = no change\n'
        printf '#   1.500 = conservative lift (current default — start here)\n'
        printf '#   %.3f = computed value that maps mean luma %.1f -> 128\n' \
            "$gamma" "$mean_yavg"
        printf '#           (may look too bright; blacks will appear grey)\n'
        printf '#   >2.5  = very aggressive; only for extremely dark material\n'
        printf '#\n'
        printf 'GAMMA=1.500\n'
        printf '\n'
        printf '# --- GAMMA_WEIGHT (protect highlights from being over-lifted) ----\n'
        printf '#\n'
        printf '#   1.0 = apply GAMMA uniformly everywhere (full correction)\n'
        printf '#   0.8 = correction tapers off near already-bright areas\n'
        printf '#   Reduce if highlights look washed out after adjusting GAMMA.\n'
        printf '#\n'
        printf 'GAMMA_WEIGHT=1.0\n'
        printf '\n'
        printf '# --- BRIGHTNESS (additive black-level shift, range -1.0 to +1.0) -\n'
        printf '#\n'
        printf '#   Like the Brightness knob on a monitor: shifts the entire\n'
        printf '#   signal up or down by the same amount at every level.\n'
        printf '#   0.0 = no change.  Use GAMMA instead for a more natural look.\n'
        printf '#\n'
        printf 'BRIGHTNESS=0.0\n'
        printf '\n'
        printf '# --- CONTRAST (tonal range, range 0.5 to 2.0) -------------------\n'
        printf '#\n'
        printf '#   Like the Contrast knob: widens or narrows the tonal range\n'
        printf '#   around the mid-point.  1.0 = no change.  1.1 = slightly\n'
        printf '#   punchier.  Useful after GAMMA lift makes the image look flat.\n'
        printf '#\n'
        printf 'CONTRAST=1.0\n'
        printf '\n'
        printf '# --- SATURATION (colour intensity, range 0.0 to 3.0) ------------\n'
        printf '#\n'
        printf '#   Like the Colour/Saturation knob on a television.\n'
        printf '#   1.0 = no change.  >1.0 = more vivid.  <1.0 = towards grey.\n'
        printf '#   Computed from chroma bandwidth %.1f (healthy signal ~75).\n' \
            "$chroma_range"
        printf '#\n'
        printf 'SATURATION=%.3f\n' "$sat"
        printf '\n'
        printf '# --- COLOUR_R (red/cyan tint balance, range 0.5 to 2.0) ---------\n'
        printf '#\n'
        printf '#   Like the red end of a Tint or White Balance control.\n'
        printf '#   >1.0 = warmer / more red.  <1.0 = cooler / more cyan.\n'
        printf '#   Detected colour cast: %s\n' "$cast_desc"
        printf '#\n'
        printf 'COLOUR_R=%.3f\n' "$gamma_r"
        printf '\n'
        printf '# --- COLOUR_B (blue/yellow tint balance, range 0.5 to 2.0) ------\n'
        printf '#\n'
        printf '#   >1.0 = more blue.  <1.0 = warmer / more yellow-orange.\n'
        printf '#\n'
        printf 'COLOUR_B=%.3f\n' "$gamma_b"
        printf '\n'
        printf '# --- AUDIO (channel routing) -------------------------------------\n'
        printf '#\n'
        printf '#   "stereo"  — keep both channels unchanged\n'
        printf '#   "left"    — copy left channel to both L and R outputs\n'
        printf '#   "right"   — copy right channel to both L and R outputs\n'
        printf '#   Detected: %s\n' "${silent_ch:-none}"
        printf '#\n'
        printf 'AUDIO=%q\n' "$audio_mode"
        printf '\n'
        printf '# --- PATHS -------------------------------------------------------\n'
        printf 'INPUT=%q\n'       "$infile"
        printf 'OUTPUT=%q\n'      "$outfile"
        printf '\n'
        printf '# --- OUTPUT CODEC ------------------------------------------------\n'
        printf '#   Change only if you need a different output format.\n'
        printf 'VIDEO_CODEC="%s"\n' "$video_codec"
        printf '\n'
        printf '# --- EMBEDDED COMPUTED VALUES (used by --help and summary) -------\n'
        printf '#   Set at generation time; do not edit.\n'
        printf '_COMPUTED_GAMMA=%.3f\n'    "$gamma"
        printf '_SOURCE_MEAN_YAVG=%.1f\n' "$mean_yavg"
        printf '_CAST_DESC=%q\n'         "$cast_desc"
        printf '_CHROMA_BANDWIDTH=%.1f\n'  "$chroma_range"
        printf '_SILENT_CH=%q\n'         "${silent_ch:-none}"
        printf '_WARN_LEVEL=%d\n'          "$warn_level"
        printf '_WARN_CLIP_PCT=%s\n'       "$clip_pct"
        printf '_WARN_CLIP_FRAMES=%s\n'    "$hard_clip_frames"
        # Static boilerplate — single-quoted heredoc so ${VAR} tokens
        # are written literally and expand when the generated script runs.
        cat << 'SCRIPTEOF'

# =============================================================
#  No user-serviceable parts below
# =============================================================
set -euo pipefail

SCRIPT_NAME="$(basename "$0")"

# _fcmp A OP B — float comparison.  Returns 0 (true) if the comparison holds.
# Operators: >  <  >=  <=  !=  ==
_fcmp() {
    awk -v a="$1" -v op="$2" -v b="$3" 'BEGIN{
        if (op==">")  exit !(a+0 > b+0)
        if (op=="<")  exit !(a+0 < b+0)
        if (op==">=") exit !(a+0 >= b+0)
        if (op=="<=") exit !(a+0 <= b+0)
        if (op=="!=") exit !(a+0 != b+0)
        if (op=="==") exit !(a+0 == b+0)
        exit 1
    }'
}

# show_warning — displays a prominent advisory when the adjustment is
# not recommended or can only have cosmetic effect.  Called before
# show_summary so it is always seen first.
show_warning() {
    [ "$_WARN_LEVEL" -eq 0 ] && return
    if [ "$_WARN_LEVEL" -ge 2 ]; then
        printf "\n"
        printf "=== WARNING: ADJUSTMENT NOT RECOMMENDED ============================\n"
        printf "\n"
        printf "  Input  : %s\n" "$INPUT"
        printf "  Output : %s\n" "$OUTPUT"
        printf "\n"
        printf "  This tape has %s%% of frames hard-clipped at Y=255 and a\n" \
            "$_WARN_CLIP_PCT"
        printf "  hot signal (mean YAVG %s, target 128).\n" "$_SOURCE_MEAN_YAVG"
        printf "\n"
        printf "  Gamma correction CANNOT recover clipped pixels -- the signal\n"
        printf "  above Y=255 was never captured and is permanently lost.\n"
        printf "  Running this script will only darken midtones cosmetically;\n"
        printf "  it will not improve actual image quality.\n"
        printf "\n"
        printf "  For a heavily clipped tape the best option is usually to\n"
        printf "  preserve the capture as-is rather than apply a correction\n"
        printf "  that cannot fix the underlying problem.\n"
        printf "\n"
        printf "===================================================================\n"
    else
        printf "\n"
        printf "=== Note: cosmetic correction only ================================\n"
        printf "\n"
        printf "  Input  : %s\n" "$INPUT"
        printf "  Output : %s\n" "$OUTPUT"
        printf "\n"
        printf "  This tape has %s%% of frames hard-clipped at Y=255 with a hot\n" \
            "$_WARN_CLIP_PCT"
        printf "  signal (mean YAVG %s).  Gamma correction will darken midtones\n" \
            "$_SOURCE_MEAN_YAVG"
        printf "  but cannot recover any clipped pixels.\n"
        printf "===================================================================\n"
    fi
}

usage() {
    cat <<USAGEEOF
Usage: bash ${SCRIPT_NAME} [OPTIONS]

Applies video and audio corrections to the captured DV file.
Edit the parameters at the top of the script, or override them on the
command line without editing the file.

Quick start:
  SAMPLE=1 bash ${SCRIPT_NAME}          Preview 60 s from the 30 s mark.
  bash ${SCRIPT_NAME} --dry-run         Show the ffmpeg command without running it.
  bash ${SCRIPT_NAME}                   Process the full file.
  bash ${SCRIPT_NAME} --gamma 1.8       Try a different gamma without editing.

Options:
  --gamma N         Override GAMMA         (current ${GAMMA}, computed ${_COMPUTED_GAMMA})
  --gamma-weight N  Override GAMMA_WEIGHT  (current ${GAMMA_WEIGHT})
  --brightness N    Override BRIGHTNESS    (current ${BRIGHTNESS})
  --contrast N      Override CONTRAST      (current ${CONTRAST})
  --saturation N    Override SATURATION    (current ${SATURATION})
  --colour-r N      Override COLOUR_R      (current ${COLOUR_R})
  --colour-b N      Override COLOUR_B      (current ${COLOUR_B})
  --audio MODE      Override AUDIO         (current ${AUDIO}: stereo/left/right)
  -y, --yes         Skip ordinary confirmation, including output replacement.
                    Level-2 warnings still require an explicit 'yes'.
  --dry-run         Print the ffmpeg command without running it.
  --reverse         Apply the INVERSE of all corrections to undo a previous
                    pass.  Only valid on the output of exactly ONE prior run
                    without --reverse.  Prompts for explicit confirmation
                    regardless of --yes.  Audio routing is reset to stereo
                    since a discarded channel cannot be recovered.
  -h, --help        Show this help.

Failed or interrupted work is retained as .unverified and may be incomplete.
If that name exists, the new file stays in its private .in-progress directory.
The error names its location; inspect or remove it manually. There is no
automatic resume of an adjustment's partial output.

Parameters (edit at the top of the script):

  GAMMA         Mid-tone brightness via power curve.  1.0 = no change.
                  ${_COMPUTED_GAMMA} = computed to map mean luma ${_SOURCE_MEAN_YAVG} to 128.
                  Start conservative (1.500) to avoid over-brightening.
                  Range: 0.1 - 10.0
                  Still too dark?     Increase toward ${_COMPUTED_GAMMA}.
                  Too bright?         Decrease toward 1.0.
                  Blacks look grey?   Decrease GAMMA or reduce GAMMA_WEIGHT.

  GAMMA_WEIGHT  How much GAMMA eases off near bright areas.
                  1.0 = apply correction everywhere (default).
                  0.8 = taper off near already-bright pixels.
                  Range: 0.0 - 1.0

  BRIGHTNESS    Additive shift applied equally at every luma level.
                  0.0 = no change (default).  Use GAMMA for a more natural look.
                  Range: -1.0 - +1.0

  CONTRAST      Tonal range around the midpoint.  1.0 = no change.
                  1.1 = slightly punchier after a GAMMA lift looks flat.
                  Range: 0.5 - 2.0

  SATURATION    Colour intensity.  1.0 = no change.
                  ${SATURATION} = computed from chroma bandwidth ${_CHROMA_BANDWIDTH} (healthy ~75).
                  Range: 0.0 - 3.0
                  Colours look unnatural?  Reduce toward 1.0.

  COLOUR_R      Red/cyan tint.  >1.0 = warmer/redder; <1.0 = cooler/cyan.
                  ${COLOUR_R} = corrects detected cast: ${_CAST_DESC}.
                  Range: 0.5 - 2.0
                  Still too warm/orange?  Decrease further.
                  Looks cold/blue?        Increase toward 1.0.

  COLOUR_B      Blue/yellow tint.  >1.0 = more blue; <1.0 = more amber.
                  ${COLOUR_B} = correction for the above cast.
                  Range: 0.5 - 2.0

  AUDIO         Channel routing.
                  "stereo" -- keep both channels as captured.
                  "left"   -- copy left channel to both L and R outputs.
                  "right"  -- copy right channel to both L and R outputs.
                  Detected at capture: ${_SILENT_CH}.

USAGEEOF
}

# Parse arguments.  Command-line values override the script defaults above.
CONFIRM=1   # 1 = ask before running; 0 = run immediately
DRY_RUN=0   # 1 = print the ffmpeg command without running it
REVERSE=0   # 1 = apply inverse of all parameters to undo a previous pass

while [[ $# -gt 0 ]]; do
    case "$1" in
        --gamma)                  GAMMA="$2";         shift 2 ;;
        --gamma-weight)           GAMMA_WEIGHT="$2";  shift 2 ;;
        --brightness)             BRIGHTNESS="$2";    shift 2 ;;
        --contrast)               CONTRAST="$2";      shift 2 ;;
        --saturation)             SATURATION="$2";    shift 2 ;;
        --colour-r|--color-r)     COLOUR_R="$2";      shift 2 ;;
        --colour-b|--color-b)     COLOUR_B="$2";      shift 2 ;;
        --audio)                  AUDIO="$2";         shift 2 ;;
        -y|--yes)                 CONFIRM=0;          shift ;;
        --dry-run)                DRY_RUN=1; CONFIRM=0; shift ;;
        --reverse)                REVERSE=1;          shift ;;
        -h|--help)                usage; exit 0 ;;
        *)  printf "Unknown option: %s\n" "$1" >&2
            printf "Run with --help for usage.\n" >&2
            exit 1 ;;
    esac
done

# Audio filter derived from AUDIO setting.
case "$AUDIO" in
    left)   AF="pan=stereo|c0=c0|c1=c0" ;;
    right)  AF="pan=stereo|c0=c1|c1=c1" ;;
    *)      AF="" ;;
esac

# ------------------------------------------------------------------
# Reverse mode: invert each parameter to undo a previous pass.
#   gamma        inverts as 1/gamma   (power curve inverse)
#   gamma_r/b    invert as reciprocal
#   saturation   inverts as reciprocal
#   contrast     inverts as reciprocal (symmetric around midpoint)
#   brightness   inverts as negation   (additive, so subtract)
#   gamma_weight has no clean inverse  → reset to 1.0
#   audio        cannot be reversed    → reset to stereo
#
# NOTE: only valid when the input was produced by exactly one
# forward pass.  DV re-encoding loses a small amount of precision
# each pass, so the inverse will not perfectly restore the original
# but will be very close on 8-bit content.
# ------------------------------------------------------------------
if [ "$REVERSE" -eq 1 ]; then
    # Show the original values alongside what the inverse will be.
    printf "\n"
    printf "=== REVERSE MODE ====================================================\n"
    printf "\n"
    printf "  Input  : %s\n" "$INPUT"
    printf "  Output : %s\n" "$OUTPUT"
    printf "\n"
    printf "  This applies the INVERSE of the correction parameters.\n"
    printf "  It is only valid when the input was produced by exactly ONE\n"
    printf "  prior run of this script WITHOUT --reverse.\n"
    printf "\n"
    printf "  If the input has been corrected more than once, the inverse\n"
    printf "  will not restore the original signal.\n"
    printf "\n"
    printf "  Audio routing CANNOT be reversed — once a channel was\n"
    printf "  discarded, the original stereo content is gone.  AUDIO will\n"
    printf "  be set to stereo regardless of the original setting.\n"
    printf "\n"
    printf "  %-16s %-12s  %s\n"   "Parameter" "Forward" "Inverse"
    printf "  %-16s %-12s  %s\n"   "---------" "-------" "-------"
    printf "  %-16s %-12s  %s\n"   "GAMMA"      "$GAMMA" \
        "$(awk -v g="$GAMMA" 'BEGIN{printf "%.3f", 1.0/g}')"
    printf "  %-16s %-12s  %s\n"   "GAMMA_WEIGHT" "$GAMMA_WEIGHT" "1.000 (reset)"
    if _fcmp "$BRIGHTNESS" "!=" "0.0"; then
        printf "  %-16s %-12s  %s\n" "BRIGHTNESS" "$BRIGHTNESS" \
            "$(awk -v b="$BRIGHTNESS" 'BEGIN{printf "%.4f", -b}')"
    fi
    if _fcmp "$CONTRAST" "!=" "1.0"; then
        printf "  %-16s %-12s  %s\n" "CONTRAST" "$CONTRAST" \
            "$(awk -v c="$CONTRAST" 'BEGIN{printf "%.3f", 1.0/c}')"
    fi
    if _fcmp "$SATURATION" "!=" "1.0"; then
        printf "  %-16s %-12s  %s\n" "SATURATION" "$SATURATION" \
            "$(awk -v s="$SATURATION" 'BEGIN{printf "%.3f", 1.0/s}')"
    fi
    if _fcmp "$COLOUR_R" "!=" "1.0"; then
        printf "  %-16s %-12s  %s\n" "COLOUR_R" "$COLOUR_R" \
            "$(awk -v r="$COLOUR_R" 'BEGIN{printf "%.3f", 1.0/r}')"
    fi
    if _fcmp "$COLOUR_B" "!=" "1.0"; then
        printf "  %-16s %-12s  %s\n" "COLOUR_B" "$COLOUR_B" \
            "$(awk -v b="$COLOUR_B" 'BEGIN{printf "%.3f", 1.0/b}')"
    fi
    printf "  %-16s %-12s  %s\n" "AUDIO" "$AUDIO" "stereo (reset)"
    printf "\n"
    # Reverse confirmation is NOT bypassable by --yes; the risk of
    # accidentally reversing the wrong file is too high.
    printf "  Has the input been processed exactly ONCE without --reverse?\n"
    printf "  [y/N]: "
    read -r _rev_ans </dev/tty
    case "$_rev_ans" in
        [Yy]|[Yy][Ee][Ss]) printf "\n" ;;
        *) printf "Aborted.\n"; exit 0 ;;
    esac

    # Apply the inverse values.
    GAMMA=$(awk -v g="$GAMMA" 'BEGIN{printf "%.3f", 1.0/g}')
    GAMMA_WEIGHT=1.0
    BRIGHTNESS=$(awk -v b="$BRIGHTNESS" 'BEGIN{printf "%.4f", -b}')
    CONTRAST=$(awk -v c="$CONTRAST" 'BEGIN{printf "%.3f", 1.0/c}')
    SATURATION=$(awk -v s="$SATURATION" 'BEGIN{printf "%.3f", 1.0/s}')
    COLOUR_R=$(awk -v r="$COLOUR_R" 'BEGIN{printf "%.3f", 1.0/r}')
    COLOUR_B=$(awk -v b="$COLOUR_B" 'BEGIN{printf "%.3f", 1.0/b}')
    AUDIO="stereo"
    AF=""
    OUTPUT="${OUTPUT%.*}_reversed.${OUTPUT##*.}"
    printf "===================================================================\n"
    printf "\n"
fi

# Video filter: all adjustments in one pass via the eq filter.
# eq is YUV-native in ffmpeg 4.x -- no colour-space round-trip.
VF="eq=gamma=${GAMMA}:gamma_weight=${GAMMA_WEIGHT}"
VF="${VF}:brightness=${BRIGHTNESS}:contrast=${CONTRAST}"
VF="${VF}:gamma_r=${COLOUR_R}:gamma_b=${COLOUR_B}"
VF="${VF}:saturation=${SATURATION}"

# Optional seek/duration for sample mode.
SEEK=""
if [ "${SAMPLE:-0}" = "1" ]; then
    SEEK="-ss 30 -t 60"
    OUTPUT="${OUTPUT%.*}_sample.${OUTPUT##*.}"
fi

# ------------------------------------------------------------------
# Pre-flight summary: plain-English description of every adjustment,
# with concrete advice for iterating toward the desired look.
# ------------------------------------------------------------------
show_summary() {
    printf "\n"
    printf "=== Adjustment summary ============================================\n"
    printf "\n"
    printf "  Input  : %s\n" "$INPUT"
    printf "  Output : %s\n" "$OUTPUT"
    [ "${SAMPLE:-0}" = "1" ] && \
        printf "  Mode   : SAMPLE -- 60 s from the 30 s mark only\n"
    [ "$REVERSE" -eq 1 ] && \
        printf "  Mode   : REVERSE -- applying inverse correction\n"
    [ "$_WARN_LEVEL" -ge 2 ] && \
        printf "  Mode   : WARNING -- correction not recommended (see above)\n"
    [ "$_WARN_LEVEL" -eq 1 ] && \
        printf "  Mode   : CAUTION -- correction is cosmetic only (clipping present)\n"
    printf "\n"

    # --- Brightness ---
    printf "  Brightness   GAMMA=%s" "$GAMMA"
    if _fcmp "$GAMMA" ">" "1.0"; then
        printf "  -- mid-tones lifted"
        if _fcmp "$GAMMA" "<" "$_COMPUTED_GAMMA"; then
            printf " (conservative; computed is %s)\n" "$_COMPUTED_GAMMA"
        else
            printf " (at or above computed value)\n"
        fi
        printf "    Source mean luma was %s; target 128.\n" "$_SOURCE_MEAN_YAVG"
        printf "    -> Still too dark?      Increase GAMMA toward %s.\n" \
            "$_COMPUTED_GAMMA"
        printf "    -> Too bright?          Decrease GAMMA toward 1.0.\n"
        printf "    -> Blacks look grey?    Decrease GAMMA or set GAMMA_WEIGHT=0.85.\n"
    elif _fcmp "$GAMMA" "<" "1.0"; then
        printf "  -- mid-tones darkened\n"
        printf "    -> Too dark?  Increase GAMMA toward 1.0 or higher.\n"
    else
        printf "  -- no change\n"
    fi
    if _fcmp "$GAMMA_WEIGHT" "!=" "1.0"; then
        printf "  Highlight protection  GAMMA_WEIGHT=%s\n" "$GAMMA_WEIGHT"
        printf "    Correction tapers off near already-bright areas.\n"
    fi
    printf "\n"

    # --- Colour ---
    if _fcmp "$COLOUR_R" "!=" "1.0" || _fcmp "$COLOUR_B" "!=" "1.0"; then
        printf "  Colour       COLOUR_R=%s  COLOUR_B=%s\n" "$COLOUR_R" "$COLOUR_B"
        printf "    Corrects: %s\n" "$_CAST_DESC"
        if _fcmp "$COLOUR_R" "<" "1.0"; then
            printf "    Red reduced and blue boosted to counteract the warm/orange cast.\n"
        elif _fcmp "$COLOUR_R" ">" "1.0"; then
            printf "    Red boosted to counteract a cool/blue cast.\n"
        fi
        printf "    -> Still too warm?      Decrease COLOUR_R further.\n"
        printf "    -> Looks too cold/blue? Increase COLOUR_R toward 1.0.\n"
        printf "\n"
    fi

    # --- Saturation ---
    if _fcmp "$SATURATION" "!=" "1.0"; then
        printf "  Saturation   SATURATION=%s" "$SATURATION"
        if _fcmp "$SATURATION" ">" "1.0"; then
            printf "  -- colours boosted (chroma bandwidth %s; healthy ~75)\n" \
                "$_CHROMA_BANDWIDTH"
        else
            printf "  -- colours reduced\n"
        fi
        printf "    -> Colours look unnatural?  Reduce toward 1.0.\n"
        printf "\n"
    fi

    # --- Brightness / Contrast extras ---
    if _fcmp "$BRIGHTNESS" "!=" "0.0"; then
        printf "  Brightness offset  BRIGHTNESS=%s\n" "$BRIGHTNESS"
        printf "    Additive shift at every luma level.\n"
        printf "\n"
    fi
    if _fcmp "$CONTRAST" "!=" "1.0"; then
        printf "  Contrast     CONTRAST=%s" "$CONTRAST"
        if _fcmp "$CONTRAST" ">" "1.0"; then
            printf "  -- tonal range widened (punchier look)\n"
        else
            printf "  -- tonal range compressed\n"
        fi
        printf "\n"
    fi

    # --- Audio ---
    case "$AUDIO" in
        right)
            printf "  Audio        AUDIO=right -- right channel copied to both L and R.\n"
            printf "    Detected at capture: %s (right channel had the signal).\n" \
                "$_SILENT_CH"
            printf "    -> To keep original channels: change AUDIO=stereo.\n" ;;
        left)
            printf "  Audio        AUDIO=left -- left channel copied to both L and R.\n"
            printf "    -> To keep original channels: change AUDIO=stereo.\n" ;;
        *)
            printf "  Audio        AUDIO=stereo -- both channels kept as captured.\n" ;;
    esac

    printf "\n"
    printf "  Iterate tip:  SAMPLE=1 bash %q --gamma 1.8\n" "$SCRIPT_NAME"
    printf "  processes only 60 s so you can compare values quickly.\n"
    printf "\n"
    printf "===================================================================\n"
}

show_warning
show_summary

if [ "$DRY_RUN" -eq 1 ]; then
    printf "\n"
    printf "=== Dry run -- ffmpeg command that would execute ===================\n"
    printf "\n"
    if [ -n "$AF" ]; then
        # shellcheck disable=SC2086
        printf "  ffmpeg %s\\\n    -i %q \\\n    -vf %q -vsync 0 \\\n    -af %q -c:a flac \\\n    %s \\\n    %q\n" \
            "${SEEK:+$SEEK }" "$INPUT" "$VF" "$AF" "$VIDEO_CODEC" "$OUTPUT"
    else
        # shellcheck disable=SC2086
        printf "  ffmpeg %s\\\n    -i %q \\\n    -vf %q -vsync 0 \\\n    -c:a copy %s \\\n    %q\n" \
            "${SEEK:+$SEEK }" "$INPUT" "$VF" "$VIDEO_CODEC" "$OUTPUT"
    fi
    printf "\n"
    printf "===================================================================\n"
    printf "\n"
    exit 0
fi

if [[ "$INPUT" -ef "$OUTPUT" ]] || [[ -d "$OUTPUT" ]]; then
    printf '[ERROR] Output must be a file distinct from the input: %s\n' "$OUTPUT" >&2
    exit 1
fi
if [[ -e "$OUTPUT" || -L "$OUTPUT" ]]; then
    printf 'Existing output will be replaced only after verification: %s\n' "$OUTPUT"
fi

if [ "$_WARN_LEVEL" -ge 2 ]; then
    # Level-2 warnings require explicit confirmation even with --yes.
    printf "This adjustment is NOT recommended (see warning above).\n"
    printf "Type 'yes' to proceed anyway, or anything else to abort: "
    read -r _ans </dev/tty
    case "$_ans" in
        yes|YES|Yes) printf "\n" ;;
        *) printf "Aborted.\n"; exit 0 ;;
    esac
elif [ "$CONFIRM" -eq 1 ]; then
    printf "Proceed? [y/N]: "
    read -r _ans </dev/tty
    case "$_ans" in
        [Yy]|[Yy][Ee][Ss]) printf "\n" ;;
        *) printf "Aborted.\n"; exit 0 ;;
    esac
fi

# Stage beside the destination so publishing is one rename on the same
# filesystem. The private directory keeps the final extension for FFmpeg's
# format selection, without letting it open or truncate an earlier result.
STAGING_DIR=$(mktemp -d -- "${OUTPUT}.in-progress.XXXXXX")
STAGED_OUTPUT="$STAGING_DIR/${OUTPUT##*/}"
ADJUSTMENT_PID=""
ADJUSTMENT_STARTING=false
ADJUSTMENT_STOP=0

# Waiting on an asynchronous child lets traps stop it promptly. The same
# lifetime tracking covers the encode and the reference/output decodes.
run_adjustment_command() {
    local status=0
    ADJUSTMENT_STARTING=true
    "$@" &
    ADJUSTMENT_PID=$!
    ADJUSTMENT_STARTING=false
    [ "$ADJUSTMENT_STOP" -eq 0 ] || stop_adjustment "$ADJUSTMENT_STOP"
    wait "$ADJUSTMENT_PID" || status=$?
    ADJUSTMENT_PID=""
    return "$status"
}

stop_adjustment() {
    local status=$1
    if [[ "$ADJUSTMENT_STARTING" == true ]]; then
        # The launch must register its child before a pending stop can reap it.
        [ "$ADJUSTMENT_STOP" -ne 0 ] || ADJUSTMENT_STOP=$status
        return
    fi
    trap '' INT TERM
    if [[ -n "$ADJUSTMENT_PID" ]]; then
        # Asynchronous jobs may inherit ignored INT; TERM stops either tool.
        kill -s TERM "$ADJUSTMENT_PID" 2>/dev/null || true
        wait "$ADJUSTMENT_PID" 2>/dev/null || true
        ADJUSTMENT_PID=""
    fi
    exit "$status"
}

finish_adjustment() {
    local status=$? kept
    trap - EXIT
    if [[ -f "$STAGED_OUTPUT" ]]; then
        # Leaving an unpublished file is a failure, whatever ended the run.
        [ "$status" -ne 0 ] || status=1
        kept="$OUTPUT.unverified"
        # Keep earlier failed work too. The private directory provides a
        # unique fallback name if a previous .unverified already exists.
        if [[ -e "$kept" || -L "$kept" ]]; then
            kept="$STAGED_OUTPUT.unverified"
        fi
        if mv -T -- "$STAGED_OUTPUT" "$kept"; then
            printf '[ERROR] Unverified output kept as: %s\n' "$kept" >&2
        else
            printf '[ERROR] Unverified output remains at: %s\n' "$STAGED_OUTPUT" >&2
        fi
    fi
    rm -f -- "$STAGING_DIR/input.count" "$STAGING_DIR/output.count" "$STAGING_DIR/reference.progress"
    rmdir -- "$STAGING_DIR" 2>/dev/null || true
    exit "$status"
}
trap finish_adjustment EXIT
trap 'stop_adjustment 130' INT
trap 'stop_adjustment 143' TERM

FFMPEG_STATUS=0
# shellcheck disable=SC2086 # SEEK and VIDEO_CODEC intentionally word-split
if [ -n "$AF" ]; then
    run_adjustment_command ffmpeg -nostdin -n $SEEK -i "$INPUT" -vf "$VF" -vsync 0 -af "$AF" -c:a flac $VIDEO_CODEC "$STAGED_OUTPUT" || FFMPEG_STATUS=$?
else
    run_adjustment_command ffmpeg -nostdin -n $SEEK -i "$INPUT" -vf "$VF" -vsync 0 -c:a copy $VIDEO_CODEC "$STAGED_OUTPUT" || FFMPEG_STATUS=$?
fi
if [ "$FFMPEG_STATUS" -ne 0 ]; then
    printf '[ERROR] ffmpeg exited %s.\n' "$FFMPEG_STATUS" >&2
    exit "$FFMPEG_STATUS"
fi

# Count decoded pictures: a packet need not contain one picture. Samples
# compare against the same seek and duration used for the encode, with frame
# duplication disabled in the reference decode.
count_pictures() {
    run_adjustment_command ffprobe -v error -select_streams v:0 -count_frames \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$1" > "$2" || : > "$2"
}
is_a_count() {
    case "$1" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ "$1" -gt 0 ]
}
if [ "${SAMPLE:-0}" = "1" ]; then
    # The input options select the real window. Only this counting sink gets
    # ordinal timestamps, so timestamp steps cannot cause null-muxer alarms.
    # shellcheck disable=SC2086 # SEEK is the encode's seek/duration options
    run_adjustment_command ffmpeg -nostdin -v error $SEEK -i "$INPUT" \
        -map 0:v:0 -an -vsync 0 -progress "$STAGING_DIR/reference.progress" \
        -vf setpts=N/TB -f null - \
        || : > "$STAGING_DIR/reference.progress"
    PICTURES_IN=$(awk -F= '
        $1=="frame" {n=$2} $0=="progress=end" {done=1} END {if (done) print n}' "$STAGING_DIR/reference.progress")
else
    count_pictures "$INPUT" "$STAGING_DIR/input.count"
    PICTURES_IN=$(< "$STAGING_DIR/input.count")
fi
count_pictures "$STAGED_OUTPUT" "$STAGING_DIR/output.count"
PICTURES_OUT=$(< "$STAGING_DIR/output.count")
if ! is_a_count "$PICTURES_IN" || ! is_a_count "$PICTURES_OUT" \
    || [ "$PICTURES_IN" != "$PICTURES_OUT" ]; then
    printf '[ERROR] %s pictures in, %s out.\n' \
        "${PICTURES_IN:-unknown}" "${PICTURES_OUT:-unknown}" >&2
    exit 1
fi
printf 'Verified: %s pictures, matching the source.\n' "$PICTURES_OUT"
if ! mv -fT -- "$STAGED_OUTPUT" "$OUTPUT" || [[ -e "$STAGED_OUTPUT" ]]; then
    printf '[ERROR] Could not publish the verified output: %s\n' "$OUTPUT" >&2
    exit 1
fi
SCRIPTEOF
    } > "$script_path"
    chmod +x "$script_path"

    # ------------------------------------------------------------------
    # Print the report summary section (stdout → report.txt).
    # ------------------------------------------------------------------
    printf "Recommended Adjustments\n"
    if [ "$warn_level" -eq 2 ]; then
        printf "  *** WARNING: Running the adjustment script is NOT recommended. ***\n"
        printf "  This tape has %.1f%% of frames with hard clipping (Y=255) and a\n" \
            "$clip_pct"
        printf "  hot signal (mean YAVG %.1f, target 128).  Gamma correction\n" \
            "$mean_yavg"
        printf "  cannot recover clipped pixels — that information was never\n"
        printf "  captured.  The correction will only darken midtones cosmetically\n"
        printf "  without improving actual image quality.  Consider preserving\n"
        printf "  the capture as-is.\n"
        printf "\n"
    elif [ "$warn_level" -eq 1 ]; then
        printf "  Note: tape is bright (mean YAVG %.1f) with %.1f%% of frames\n" \
            "$mean_yavg" "$clip_pct"
        printf "  hard-clipped at Y=255.  Gamma correction will darken midtones\n"
        printf "  but cannot recover clipped pixels.  Script provided for\n"
        printf "  reference; results are cosmetic rather than a quality fix.\n"
        printf "\n"
    fi
    printf "  Adjustment script: %s\n" "$script_path"
    printf "  Run sample first : SAMPLE=1 bash %q\n" "$(basename "$script_path")"
    printf "  Help and options : bash %q --help\n" "$(basename "$script_path")"
    printf "\n"
    printf "  Computed starting values (GAMMA is intentionally conservative):\n"
    printf "  %-22s %s\n" "Mean YAVG:" "${mean_yavg}  →  128 target"
    if [ "$need_luma" -eq 1 ]; then
        printf "  %-22s %.3f  (script default 1.500; %.3f hits target exactly)\n" \
            "GAMMA:" 1.500 "$gamma"
    else
        printf "  %-22s %s\n" "GAMMA:" "1.0 (no lift needed)"
    fi
    printf "  %-22s %.3f\n"    "SATURATION:"  "$sat"
    if [ "$need_colour" -eq 1 ]; then
        printf "  %-22s %.3f  %.3f  (%s)\n" \
            "COLOUR_R / COLOUR_B:" "$gamma_r" "$gamma_b" "$cast_desc"
    fi
    printf "  %-22s %s  (detected: %s)\n" \
        "AUDIO:" "$audio_mode" "${silent_ch:-none}"
    printf "\n"
}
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
check_integrity "$A" "$FA" "Capture A" "$DVGRAB_LOG_A" || INTEGRITY_A_OK=1
if [ "$SINGLE_MODE" -eq 0 ]; then
    INTEGRITY_B_OK=0
    check_integrity "$B" "$FB" "Capture B" "$DVGRAB_LOG_B" || INTEGRITY_B_OK=1
fi


if [ "$SINGLE_MODE" -eq 1 ]; then

# ------------------------------------------------------------------------------
# Single-file report: brightness calibration focus
# ------------------------------------------------------------------------------
{
printf "========================================\n"
printf "  VHS CAPTURE QUALITY REPORT (SINGLE)\n"
printf "========================================\n"
printf "\n"
printf "  Capture : %s\n" "$A"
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
printf "  Target: mean_yavg ~128-132 for headroom on bright VHS content.\n"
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
printf "  hot.  A well-attenuated capture should have most frames in the\n"
printf "  Mid-high or Mid-low buckets.\n"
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
# For dark tapes (mean YAVG < 96) a high below-black count is expected:
# low overall luma means many frames naturally contain pixels near or
# below Y=16 (the nominal DV black floor).  The metric is most
# informative on bright tapes where sub-black content is unusual.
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

# --- Audio quality (Hi-Fi crackle detection) ---
printf "Audio Quality\n"
printf "  VHS Hi-Fi crackle detection: 0.1s windows flagged when RMS exceeds\n"
printf "  mean + %.1f x stddev.  Each flagged window = ~0.1s of audible noise.\n" \
    "$AUDIO_CRACKLE_K"
printf "  Level imbalance > 1 dB suggests one Hi-Fi head is degraded.\n"
printf "  A channel is silent when mean RMS < -60 dBFS and peak < -40 dBFS.\n"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "Mean RMS level         (dBFS)"          "$AU_RMS_A"
printf "%-42s %10s\n" "RMS stddev             (dB above mean)" "$AU_SD_A"
printf "%-42s %10s\n" "Peak level             (dBFS)"          "$AU_PK_A"
printf "%-42s %10s\n" "Crackle windows        (of ${AU_TOT_A} total)" \
    "${AU_CRK_A} ($(awk -v c="$AU_CRK_A" -v t="$AU_TOT_A" \
        'BEGIN{printf "%.2f%%", (t>0)?100*c/t:0}'))"
if [ "${AU_ST_A:-0}" -eq 1 ]; then
    printf "%-42s %10s\n" "L/R level imbalance    (dB)"         "$AU_IMB_A"
    printf "%-42s %10s\n" "Mean RMS level L / R   (dBFS)"       "${AU_RMS_L_A} / ${AU_RMS_R_A}"
    printf "%-42s %10s\n" "Peak level L / R       (dBFS)"       "${AU_PK_L_A} / ${AU_PK_R_A}"
    printf "%-42s %10s\n" "Silent channel"                      "${AU_SILCH_A:-none}"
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

# --- Recommended adjustments (always emitted) ---
_emit_optimal_cmd "Suggested command:" "$A" "$YAA" "$UAVGA" "$VAVGA" \
    "$CRNGA" "${AU_SILCH_A:-none}" "$CASTA" "$TCLA" "$FA"

# --- PSNRf inter-field analysis ---
printf "PSNRf Inter-Field Analysis\n"
printf "  PSNRf measures Peak Signal-to-Noise Ratio between the odd and even\n"
printf "  fields of each interlaced frame (luma only).  On a clean VHS capture\n"
printf "  both fields are highly correlated (decoded from the same head pass)\n"
printf "  and PSNRf stays well above %d dB.  A head clog, TBC line-repeat, or\n" \
    "$PSNRF_DIP_THRESHOLD"
printf "  partial tape contact failure causes field divergence — a PSNRf dip —\n"
printf "  that the YDIF-based dropout detector may miss when the damage is\n"
printf "  field-level rather than whole-frame.  Timecodes for dips below\n"
printf "  %d dB are in psnrf_a.log for direct use as mpv seek targets.\n" \
    "$PSNRF_DIP_THRESHOLD"
printf "\n"
printf "%-42s %10s\n" "Metric" "Value"
printf "%-42s %10s\n" "------" "-----"
printf "%-42s %10s\n" "Mean PSNRf             (dB)"              "${PSNRF_MEAN_A:-N/A}"
printf "%-42s %10s\n" "Min  PSNRf             (dB)"              "${PSNRF_MIN_A:-N/A}"
printf "%-42s %10s\n" "Dips below ${PSNRF_DIP_THRESHOLD} dB (field divergence)" \
    "${PSNRF_DIPS_A:-N/A}"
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
printf "  VHS CAPTURE QUALITY REPORT\n"
printf "========================================\n"
printf "\n"
printf "  Capture A : %s\n" "$A"
printf "  Capture B : %s\n" "$B"
printf "\n"
if [ -n "$SAMPLE_DURATION" ]; then
    printf "  *** SAMPLE MODE: first %ss only - results are indicative ***\n" "$SAMPLE_DURATION"
    printf "\n"
fi
printf "  Audio peak A    : %ss\n"   "$PEAK_A"
printf "  Audio peak B    : %ss\n"   "$PEAK_B"
printf "  Alignment offset: %d frames (%.3fs)\n" \
    "$OFFSET_FRAMES" \
    "$(awk -v f="$OFFSET_FRAMES" 'BEGIN {printf "%.3f", f/29.97}')"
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

# Audio Quality — side-by-side; fewer crackle windows and lower imbalance = better.
W_CRK=$(winner "$AU_CRK_A" "$AU_CRK_B" lower)
W_IMB=$(winner "$AU_IMB_A" "$AU_IMB_B" lower)
printf "Audio Quality\n"
printf "  VHS Hi-Fi crackle detection: 0.1s windows flagged when RMS exceeds\n"
printf "  mean + %.1f x stddev.  Each flagged window = ~0.1s of audible noise.\n" \
    "$AUDIO_CRACKLE_K"
printf "  Level imbalance > 1 dB suggests one Hi-Fi head is degraded.\n"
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
    "  Crackle windows (of A:${AU_TOT_A} / B:${AU_TOT_B})" \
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
    printf "  Silent channel A: %s    B: %s\n" \
        "${AU_SILCH_A:-none}" "${AU_SILCH_B:-none}"
fi
printf "\n"

# --- PSNRf inter-field analysis ---
W_PSNRF_MEAN=$(winner "${PSNRF_MEAN_A:-0}" "${PSNRF_MEAN_B:-0}" higher)
W_PSNRF_DIPS=$(winner "${PSNRF_DIPS_A:-0}" "${PSNRF_DIPS_B:-0}" lower)
printf "PSNRf Inter-Field Analysis\n"
printf "  PSNRf measures PSNR between odd and even fields of each interlaced\n"
printf "  frame (luma only).  Both fields should be highly correlated on a clean\n"
printf "  capture; head clogs, TBC line-repeat artifacts, and partial tape contact\n"
printf "  failures cause field divergence — a dip below %d dB — that the YDIF\n" \
    "$PSNRF_DIP_THRESHOLD"
printf "  dropout detector can miss when the damage is field-level.  In two-file\n"
printf "  mode, dips shared by both captures point to tape-level field damage;\n"
printf "  dips in only one capture point to a head/contact problem on that VCR.\n"
printf "  Timecodes for all dips are in psnrf_a.log / psnrf_b.log.\n"
printf "\n"
printf "%-42s %8s %8s %6s\n" "Metric" "A" "B" "Better"
printf "%-42s %8s %8s %6s\n" "------" "-" "-" "------"
printf "%-42s %8s %8s %6s\n" \
    "  Mean PSNRf  (dB)" \
    "${PSNRF_MEAN_A:-N/A}" "${PSNRF_MEAN_B:-N/A}" "$W_PSNRF_MEAN"
printf "%-42s %8s %8s %6s\n" \
    "  Min  PSNRf  (dB)" \
    "${PSNRF_MIN_A:-N/A}" "${PSNRF_MIN_B:-N/A}" ""
printf "%-42s %8s %8s %6s\n" \
    "  Dips below ${PSNRF_DIP_THRESHOLD} dB (field divergence)" \
    "${PSNRF_DIPS_A:-N/A}" "${PSNRF_DIPS_B:-N/A}" "$W_PSNRF_DIPS"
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
_emit_optimal_cmd "Capture A suggested command:" "$A" "$YAA" "$UAVGA" "$VAVGA" \
    "$CRNGA" "${AU_SILCH_A:-none}" "$CASTA" "$TCLA" "$FA"
_emit_optimal_cmd "Capture B suggested command:" "$B" "$YAB" "$UAVGB" "$VAVGB" \
    "$CRNGB" "${AU_SILCH_B:-none}" "$CASTB" "$TCLB" "$FB"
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
printf "  frame. Lower = less noise and fewer dropouts from the VCR.\n"
printf "\n"
printf "  Temporal chroma noise (UDIF/VDIF): frame-to-frame chroma change.\n"
printf "  S-Video keeps luma/chroma separate so should score lower than\n"
printf "  composite on stable scenes.\n"
printf "\n"
printf "  Spatial luma detail (YHIGH-YLOW): inter-quartile luma range within\n"
printf "  each frame. Higher means more tonal detail retained.\n"
printf "\n"
printf "  Mean brightness (YAVG): average luma level across all frames.\n"
printf "  A significantly higher value in one capture indicates that VCR\n"
printf "  is outputting a boosted signal - consistent with a VCR not in\n"
printf "  Edit mode applying internal processing. This lifts midtones but\n"
printf "  compresses highlight headroom, causing detail loss in bright\n"
printf "  areas such as a bright reflective surface.\n"
printf "\n"
printf "  Mean peak luma (YMAX mean): average of per-frame maximum luma.\n"
printf "  A high value confirms highlights are being pushed toward\n"
printf "  clipping, corroborating what YAVG suggests about brightness.\n"
printf "\n"
printf "  Chroma bias (UV distance from neutral 128): composite dot crawl\n"
printf "  and colour bleed shift U/V averages away from neutral. Lower =\n"
printf "  more accurate colour reproduction.\n"
printf "\n"
printf "  Dropout/spike frames: single-frame glitches detected by two\n"
printf "  consecutive high-YDIF frames plus a YAVG deviation check.\n"
printf "  Scene cuts (one high-YDIF frame) and camera motion (high YDIF\n"
printf "  but stable YAVG) are suppressed.  See dropouts_a.txt for detail.\n"
printf "\n"
printf "  Hard clip frames (YMAX=255): frames where at least one pixel has\n"
printf "  hit the ADC ceiling.  Check the luma histogram: a spike at 255\n"
printf "  with near-zero neighbours indicates genuine information loss.\n"
printf "  A smooth rolloff to 255 means the signal is bright but intact.\n"
printf "\n"
printf "  Widespread clip (YHIGH>=%d): frames where the 75th-percentile\n" \
    "$CLIP_YHIGH_THRESHOLD"
printf "  luma exceeds this threshold — at least 25%% of the frame is very\n"
printf "  bright.  Used to compare signal path headroom between two VCRs.\n"
printf "  A large difference between A-only and B-only counts identifies\n"
printf "  the deck with less headroom.  Does NOT indicate the signal needs\n"
printf "  post-processing correction unless the histogram confirms a hard\n"
printf "  ADC spike at 255.\n"
printf "  Adjust CLIP_YHIGH_THRESHOLD in the script if needed.\n"
printf "\n"
printf "  Vertical line repeat (VREP): signalstats measure of how much\n"
printf "  each line resembles the one above it.  A high mean VREP indicates\n"
printf "  head clog, tape damage, or signal smearing causing repeated lines.\n"
printf "  If one VCR has elevated VREP it suggests a tracking or head\n"
printf "  contact problem rather than a signal path quality difference.\n"
printf "\n"
printf "  Chroma bandwidth (UV range): mean of (UMAX-UMIN + VMAX-VMIN)/2\n"
printf "  per frame.  Measures how much colour excursion is retained.\n"
printf "  S-Video separates luma/chroma on the cable and should produce a\n"
printf "  wider range than composite.  A narrower range on the S-Video path\n"
printf "  points to internal chroma processing or an unexpected cabling issue.\n"
printf "\n"
printf "  Highlight texture variance: variance of YAVG on frames where\n"
printf "  YHIGH >= %d (i.e. the 75th-percentile luma is in the bright\n" \
    "$HIGHLIGHT_YHIGH_THRESHOLD"
printf "  zone).  A VCR that clips highlights compresses all detail toward\n"
printf "  a flat ceiling, yielding near-zero variance.  A VCR with headroom\n"
printf "  shows genuine tonal variation even on the brightest frames.  The\n"
printf "  frame count n is shown so you can judge statistical reliability;\n"
printf "  few qualifying frames = treat result as indicative only.\n"
printf "  Adjust HIGHLIGHT_YHIGH_THRESHOLD in the script if needed.\n"
printf "\n"
printf "  Clip-conditioned YDIF: noise measured separately on widespread-\n"
printf "  clipping vs non-clipping frames.  Overall YDIF is inflated when\n"
printf "  clipping frames are common.  YDIF on non-clipping frames is the\n"
printf "  cleaner noise indicator and enables fairer VCR comparison.\n"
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
printf "  Compares where the overall brightness mass sits. If the bright\n"
printf "  bucket (YAVG>=160) differs between captures but the dark and\n"
printf "  mid-low buckets are similar, the brightness difference is\n"
printf "  confined to highlight-dominated frames (e.g. reflections from\n"
printf "  bright surfaces). If all buckets shift together, the VCR is applying\n"
printf "  a whole-signal lift rather than just boosting highlights.\n"
printf "\n"
printf "  Audio crackle windows: count of 0.1s windows where the combined\n"
printf "  L+R RMS energy exceeds mean + %.1f * stddev.  Each flagged window\n" \
    "$AUDIO_CRACKLE_K"
printf "  represents approximately 0.1s of audible Hi-Fi dropout noise.\n"
printf "  A low count (<5) on a 37-minute tape is normal (music transients\n"
printf "  occasionally cross the threshold).  A high count — especially if\n"
printf "  concentrated in one region — indicates Hi-Fi head dropout or clog\n"
printf "  on that deck.  See audio_metrics_a.txt / audio_metrics_b.txt for\n"
printf "  timestamped window-level detail to locate the affected region.\n"
printf "  Adjust AUDIO_CRACKLE_K in the script if music peaks cause false\n"
printf "  positives (raise to 3.5) or soft crackle is being missed (lower\n"
printf "  to 2.5).  L/R imbalance > 1 dB suggests one Hi-Fi head is weaker.\n"
printf "\n"
printf "  PSNRf inter-field: PSNR between odd and even fields (luma only).\n"
printf "  Complements the YDIF-based dropout detector by catching artifacts\n"
printf "  that corrupt only one field of an interlaced pair — head clogs,\n"
printf "  TBC line-repeat artifacts, and partial tape contact failures that\n"
printf "  produce inter-field divergence without a whole-frame YDIF spike.\n"
printf "  Dips shared by both captures on the same frame = tape-level field\n"
printf "  damage.  Dips in only one capture = head/contact problem on that VCR.\n"
printf "  Timecodes are in psnrf_a.log / psnrf_b.log.  Adjust\n"
printf "  PSNRF_DIP_THRESHOLD in the script if needed (default: %d dB).\n" \
    "$PSNRF_DIP_THRESHOLD"
printf "========================================\n"
} > "$W/report.txt"

fi  # end SINGLE_MODE branch

# Report is printed once at the end of Step 7 (after histogram is appended
# if --histogram was requested).  Do not cat here.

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
    echo "PSNRf dips     : $W/psnrf_a.log"
    echo "Audio metrics  : $W/audio_metrics_a.txt"
    echo "Report         : $W/report.txt"
    [ "$RUN_HISTOGRAM" -eq 1 ] && echo "Luma histogram : $W/luma_hist_a.txt"
else
    echo "Full per-frame logs : $W/a_stats.log  $W/b_stats.log"
    echo "Aligned logs        : $W/a_aligned.log  $W/b_aligned.log"
    echo "Dropout detail      : $W/dropouts_a.txt  $W/dropouts_b.txt"
    echo "PSNRf dips          : $W/psnrf_a.log  $W/psnrf_b.log"
    echo "Audio metrics       : $W/audio_metrics_a.txt  $W/audio_metrics_b.txt"
    echo "Divergent frames    : $W/paired_frames.txt"
    echo "Report              : $W/report.txt"
    if [ "$RUN_HISTOGRAM" -eq 1 ]; then
        echo "Luma histograms     : $W/luma_hist_a.txt  $W/luma_hist_b.txt"
    fi
fi
echo ""
echo "Done."
run_manifest_finish "$RUN_DIR" || exit 1

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
