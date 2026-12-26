#!/bin/bash
#
# dvd_extract.sh — Extract MPEG-2 video from a DVD or mounted ISO image,
# with the disc's chapter timestamps from the IFO metadata for later use
# when muxing another output into MKV/MP4.
#
# What it does:
#   - Lists the disc's title sets and runs a fast, metadata-only ffprobe
#     bitrate sanity check on every VOB (catches VOBs with bad duration
#     metadata, which decode cleanly but imply an impossible bitrate).
#   - Concatenates the chosen title set's VOBs into one stream-copied
#     .mpg (lossless, no re-encode); stamps its mtime from the newest
#     source VOB so downstream tools see original recording time, not
#     extraction time.
#   - With --virtual-title: lists logical titles on the disc and uses
#     IFO-aware cell-chain extraction so other titles are not appended.
#   - Extracts the disc's chapters as OGM/Matroska chapter files via lsdvd
#     and dvdxchap for dvd_add_chapters.sh, mkvmerge, or mkvpropedit, unless
#     they are a recorder's fixed-interval grid (see below).
#   - With --verify / --check-corruption: fully decodes the source once
#     (output discarded) to catch real decode-error/corruption signatures,
#     independent of the metadata-only bitrate check above.
#
# Assumptions:
#   - Input is either a mounted DVD directory (contains VIDEO_TS/) or a
#     .iso, which this script mounts itself (udisksctl, falling back to
#     sudo mount -o loop,ro).
#   - A DVD recorder marks chapters at a fixed interval (often every five
#     minutes) whatever was recorded. Such a grid says nothing about the
#     content, so it is dropped; authored chapters are kept.
#   - No re-encoding happens anywhere in this script; extraction is always
#     a stream copy/remux, with a validated audio re-encode fallback for the
#     supported recording-boundary defect.
#
# Known limitations:
#   - The bitrate sanity check is metadata-only and cannot see genuine
#     decode errors, and --verify/--check-corruption cannot see metadata-
#     only duration bugs; the two checks are deliberately independent and
#     neither substitutes for the other.
#   - Only an exact grid is recognised: every interval between marks, apart
#     from a shorter first one, the same whole number of minutes within
#     0.75 s. Irregular automatic marks are kept like authored ones.
#

{
SCRIPT_VERSION="1.0.0"

main() {
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ORIGINAL_ARGS=("$@")

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<EOF
dvd_extract.sh v$SCRIPT_VERSION -- extract MPEG-2 video from a DVD or ISO

Usage:
  dvd_extract.sh [OPTIONS] <dvd_mount_point_or_iso>

Arguments:
  <dvd_mount_point_or_iso>  Mounted DVD dir (contains VIDEO_TS/), or .iso path

Options:
  -o, --output-dir DIR   Output directory (default: beside the ISO;
                          run videos/ directory for mounted DVD input)
  --needed-through SEC   Saved trim endpoint; may exclude a later timestamp reset
                          while retaining a one-second guard (batch use).
  --virtual-title        Inspect logical DVD titles on the disc, show
                          their durations, and ask which one to extract. Uses
                          IFO navigation instead of concatenating the whole VTS.
                          Off by default; requires lsdvd and mplayer.
  --allow-anomalies      Retain raw extraction without timestamp/bit repairs;
                         warn on failed audio checks and mark output unverified.
  --verify               Fully decode the extracted .mpg once afterward to
                          check for corruption (also offered interactively
                          if not passed)
  --check-corruption     On multi-title-set discs, decode every title set
                          before you choose one, to flag a damaged copy
  -h, --help             Show this help and exit
  -V, --version          Show the version and exit.

Output (written to <output-dir>):
  <name>.mpg                     Concatenated MPEG-2 stream (stream copy)
  <name>.annotations/audio_timing.json  Verified audio packet timing
  <name>_title_NN_chapters.txt   OGM chapters [not for a recorder's fixed grid]
  <name>_lsdvd.py                Disc structure dump [when lsdvd can read it]

Apply chapters to another video:
  MKV, in place : mkvpropedit output.mkv --chapters <name>_title_01_chapters.txt
  MKV, at mux   : mkvmerge -o output.mkv --chapters <name>_title_01_chapters.txt input.mkv
  MP4 or MPG    : dvd_add_chapters.sh output.mp4 <name>_title_01_chapters.txt

Dependencies (apt):
  Required : ffmpeg, ffprobe, python3
  Virtual title: lsdvd, mplayer
  Chapters : ogmtools (dvdxchap), lsdvd, mkvtoolnix, gpac (MP4Box)
  ISO mount: udisksctl (udisks2); falls back to sudo mount -o loop,ro
  Optional : xxhash (xxhsum)
EOF
}
# ==============================================================================
# Source corruption detection -- same patterns as dvd_transcode.sh and
# dvd_add_chapters.sh, confirmed (via direct testing across all three) to be
# present in a real corruption incident and absent from every clean file
# tried, including normal clean multi-VOB sources. Deliberately narrower
# than a first attempt that also matched generic timestamp-bookkeeping
# messages every multi-segment .mpg produces normally; see those scripts
# for the false-positive testing this was calibrated against.
#
# This deliberately excludes ffmpeg's generic "Error submitting packet to
# decoder" phrase -- prior testing on dvd_transcode.sh found it firing on a
# completely healthy, normal multi-segment .mpg purely from the structural
# VOB segment boundary itself, with no actual corruption present. It is a
# real corruption symptom too (confirmed during a synthetic single-VOB
# test while developing dvd_extract.sh's --check-corruption), but anchoring
# on it directly reintroduces that known false-positive risk on any
# multi-segment disc, which is the common case, not the exception -- so it
# stays excluded here despite being a real gap in some narrow cases.
#
# 'expacc ... is out-of-range' was added after a real disc's corruption
# log used that wording rather than 'exponent', for what is otherwise the
# same underlying AC3 decode error; confirmed absent from every clean
# file tested before adding.
# ==============================================================================
CORRUPTION_PATTERNS='error decoding|error while decoding|exponent [0-9]+ is out-of-range|expacc [0-9]+ is out-of-range|invalid data found|corrupt(ed)? (frame|packet|picture)|packet corrupt|corrupt (input|decoded)'

check_for_source_corruption() {
    # $1: path to a captured ffmpeg log to scan. Returns via the global
    # CORRUPTION_HIT (true/false).
    CORRUPTION_HIT=false
    if grep -qiE "$CORRUPTION_PATTERNS" "$1" 2>/dev/null; then
        CORRUPTION_HIT=true
    fi
}

print_corruption_warning() {
    # Uses the globals KNOWN_BAD_SOURCE/KNOWN_BAD_REASON/SELECTED_VTS (set
    # once title-set selection finishes) when available, so this reads the
    # same whether corruption was already known before extraction or only
    # surfaced during the post-extraction verify pass.
    echo ""
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "  !!  SOURCE CORRUPTION -- DO NOT PROCESS OR CHAPTER THIS FILE YET  !!"
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    if [[ "${KNOWN_BAD_SOURCE:-0}" -eq 1 ]]; then
        echo "    $(basename "$OUTPUT_FILE") (VTS_${SELECTED_VTS}) ${KNOWN_BAD_REASON}"
        echo "    before extraction even ran (see warning(s) above) -- the"
        echo "    extracted .mpg will not decode/play cleanly."
    else
        echo "    ffmpeg reported timestamp/decode errors while decoding"
        echo "    $(basename "$OUTPUT_FILE") -- this usually means real data"
        echo "    corruption in the source, not a benign quirk."
    fi
    if [[ -n "${CORRUPTION_LOG:-}" ]]; then
        echo "    Full ffmpeg log saved: $CORRUPTION_LOG"
    fi
    echo "    NEXT STEP: run dvd_rescue_encode.sh on this .mpg before anything"
    echo "    else (transcoding, editing, or chaptering) -- it re-encodes"
    echo "    through the damage and marks exactly where it is. Once that's"
    echo "    done, dvd_remove_segment.sh can cut out any marked bad region."
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
}

# ==============================================================================
# VOB-level bitrate sanity check -- a DIFFERENT signal from
# check_for_source_corruption above, added because a real, confirmed defect
# class produces ZERO decode-error signatures at all: a VOB whose
# ffprobe-reported duration is simply wrong (far too short for its real
# file size), which decodes fully and cleanly start to finish, but makes
# the implied bitrate (file_size*8/duration) impossibly high for genuine
# DVD content.
#
# Confirmed on a real disc: a 1.07GB VOB segment reported a 44.5s duration
# and a resulting ~192 Mbps implied bitrate -- about 18x the hard DVD-spec
# ceiling -- while the SAME segment, watched live during a full decode-
# and-discard pass elsewhere in this script, actually advanced past 80
# minutes before finishing. Decode-error detection found nothing wrong
# because nothing WAS wrong at the data level; only the container's own
# duration metadata was bad. No amount of CORRUPTION_PATTERNS tuning can
# ever catch this -- it is not a decode error, it is a metadata
# inconsistency, so it needs its own, structurally different check.
#
# Unlike the opt-in, full-decode --check-corruption pass, this check is
# ffprobe metadata only -- no decoding at all -- so it is near-instant and
# runs UNCONDITIONALLY as part of the title-set listing every disc gets,
# including a single-title disc where there is no alternative to
# recommend instead. It directly informs which title set is recommended
# below, independent of whether the much slower decode-error check ever
# ran.
#
# DVD_MAX_BITRATE_BPS is the hard spec ceiling for combined video+audio+
# subpicture (10.08 Mbps), confirmed against the DVD-Video specification
# and corroborated by multiple independent industry sources -- not a
# soft, contestable threshold. DVD_MAX_BITRATE_MARGIN allows headroom
# above that for measurement noise (a real disc's actual peak bitrate can
# briefly exceed its own average) without weakening the check's ability
# to catch a result that is off by an order of magnitude, which is what
# this defect actually looks like every time it has been observed.
# ==============================================================================
DVD_MAX_BITRATE_BPS=10080000
DVD_MAX_BITRATE_MARGIN=1.5   # allow up to 1.5x the spec ceiling before flagging

check_vob_bitrate_sanity() {
    # $1: path to a single VOB file.
    # Returns via the globals BITRATE_SANITY_OK (true/false) and
    # BITRATE_SANITY_MBPS (the implied bitrate in Mbps, for reporting).
    # This function's OWN exit status is irrelevant -- callers read the
    # globals, not $? -- so every early exit below is an explicit
    # `return 0`, never a bare `return`. Confirmed by a real, reproduced
    # crash (full bash -x trace on the actual disc) that a bare `return`
    # inherits the exit status of whatever test/command ran immediately
    # before it; here that was a failing [[ ]] (status 1), and since this
    # function is called as a plain statement -- not inside an if/while --
    # that non-zero status, under this script's set -e, silently
    # terminated the ENTIRE SCRIPT the moment a VOB's duration could not
    # be determined from either ffprobe source. An inconclusive result is
    # not a failure and must never look like one to the caller.
    local vob="$1" size dur fmt_dur implied_bps
    BITRATE_SANITY_OK=true
    BITRATE_SANITY_MBPS=""

    size=$(stat -c %s "$vob" 2>/dev/null) || { return 0; }
    [[ -z "$size" || "$size" -le 0 ]] && return 0

    # Duration lookup mirrors probe_video.py's own fallback order: stream
    # duration first (most specific), then container format duration --
    # deliberately NOT falling further back to a file-size-based estimate
    # the way probe_video.py does for its OWN duration display, since that
    # fallback would make this check circular (it exists specifically to
    # catch file-size/duration disagreement, so it cannot use file size to
    # produce the duration it is checking against).
    # `|| true` for the same reason every early exit below is an explicit
    # `return 0`: ffprobe exits non-zero on a VOB it cannot open at all, and
    # an unguarded assignment takes that status as the statement's own. Under
    # this script's set -e, with this function called as a plain statement,
    # that terminated the entire extraction on exactly the damaged disc the
    # check exists to describe. An unreadable VOB is inconclusive, not fatal.
    dur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration \
        -of default=nokey=1:noprint_wrappers=1 "$vob" 2>/dev/null) || true
    if [[ -z "$dur" || "$dur" == "N/A" ]] || awk -v dur="$dur" 'BEGIN { exit !(dur <= 0) }'; then
        fmt_dur=$(ffprobe -v error -show_entries format=duration \
            -of default=nokey=1:noprint_wrappers=1 "$vob" 2>/dev/null) || true
        if [[ -n "$fmt_dur" && "$fmt_dur" != "N/A" ]] && awk -v fmt_dur="$fmt_dur" 'BEGIN { exit !(fmt_dur > 0) }'; then
            dur="$fmt_dur"
        else
            # No usable duration at all from either source -- cannot
            # compute an implied bitrate, so there is nothing this check
            # can say. Not the same as a clean result; just inconclusive
            # -- and NOT a script failure (see note above `local` -- this
            # exact path is what the real crash traced back to).
            return 0
        fi
    fi

    implied_bps=$(awk -v bytes="$size" -v seconds="$dur" \
        'BEGIN { printf "%.0f", bytes * 8 / seconds }')
    BITRATE_SANITY_MBPS=$(awk -v implied_bps="$implied_bps" 'BEGIN { printf "%.1f", implied_bps / 1000000 }')
    if awk -v implied_bps="$implied_bps" -v dvd_max_bitrate_bps="$DVD_MAX_BITRATE_BPS" -v dvd_max_bitrate_margin="$DVD_MAX_BITRATE_MARGIN" 'BEGIN { exit !(implied_bps > dvd_max_bitrate_bps * dvd_max_bitrate_margin) }'; then
        BITRATE_SANITY_OK=false
    fi
    return 0
}

# ==============================================================================
# Argument parsing
# Must happen before the dependency check so --help exits cleanly without
# running the probe loop or printing the dependency table.
# ==============================================================================
OUTPUT_DIR=""   # default: ISO parent directory; run videos/ for mounted DVDs
INPUT=""
ALLOW_ANOMALIES=0
VERIFY=0            # --verify: post-extraction source corruption check
CHECK_CORRUPTION=0  # --check-corruption: pre-selection per-title-set corruption check
NEEDED_THROUGH=""
VIRTUAL_TITLE_MODE=0 # --virtual-title: prompt for a logical title on the disc

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output-dir)
            [[ -n "${2:-}" ]] || { echo "[ERROR] $1 requires a value" >&2; exit 2; }
            OUTPUT_DIR="$2"; shift 2 ;;
        --needed-through)
            [[ ${2:-} =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "[ERROR] --needed-through requires seconds" >&2; exit 2; }
            [[ "$2" =~ [1-9] ]] || { echo "[ERROR] --needed-through must be positive" >&2; exit 2; }
            NEEDED_THROUGH="$2"; shift 2 ;;
        --virtual-title)
            VIRTUAL_TITLE_MODE=1; shift ;;
        --allow-anomalies)
            ALLOW_ANOMALIES=1; shift ;;
        --verify)
            VERIFY=1; shift ;;
        --check-corruption)
            CHECK_CORRUPTION=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        -V|--version)
            printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Usage: dvd_extract.sh [OPTIONS] <dvd_mount_point_or_iso>  (--help for details)"
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT" ]]; then
                INPUT="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                echo "Usage: dvd_extract.sh [OPTIONS] <dvd_mount_point_or_iso>  (--help for details)"
                exit 1
            fi
            shift ;;
    esac
done

if [[ -z "$INPUT" ]]; then
    echo "[ERROR] No input specified."
    echo "Usage: dvd_extract.sh [OPTIONS] <dvd_mount_point_or_iso>  (--help for details)"
    exit 1
fi

# Test runs shorten the one-minute stall detector through this environment
# override. Keep it data, not an unchecked shell-arithmetic expression.
VERIFY_STALL_SEC=${DVD_VERIFY_STALL_SEC:-60}
if [[ ! $VERIFY_STALL_SEC =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] DVD_VERIFY_STALL_SEC must be a positive integer." >&2
    exit 2
fi

# ==============================================================================
# Dependency pre-flight check
#
# All tools are probed first and the full status table is printed before any
# decision is made -- the user sees the complete picture in one pass.
#
# Tool tiers:
#   CRITICAL  -- ffmpeg/ffprobe: hard abort if missing.
#   IMPORTANT -- chapter/muxing tools: extraction still produces a .mpg without
#                them, but chapter files and next-step commands will be absent.
#                User is shown the full missing list and asked once.
#   OPTIONAL  -- xxhsum: silently skipped if absent.
# ==============================================================================
echo ""
echo "========================================="
echo "  dvd_extract.sh -- dependency check"
echo "========================================="
echo ""

HAVE_FFMPEG=0;      command -v ffmpeg      >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_FFPROBE=0;     command -v ffprobe     >/dev/null 2>&1 && HAVE_FFPROBE=1
HAVE_DVDXCHAP=0;    command -v dvdxchap   >/dev/null 2>&1 && HAVE_DVDXCHAP=1
HAVE_LSDVD=0;       command -v lsdvd      >/dev/null 2>&1 && HAVE_LSDVD=1
HAVE_MPLAYER=0;     command -v mplayer    >/dev/null 2>&1 && HAVE_MPLAYER=1
HAVE_MKVTOOLNIX=0
if command -v mkvmerge >/dev/null 2>&1 && command -v mkvpropedit >/dev/null 2>&1; then
    HAVE_MKVTOOLNIX=1
fi
HAVE_MP4BOX=0;      command -v MP4Box     >/dev/null 2>&1 && HAVE_MP4BOX=1
HAVE_XXHSUM=0;      command -v xxhsum     >/dev/null 2>&1 && HAVE_XXHSUM=1

if [[ $HAVE_FFMPEG     -eq 1 ]]; then echo "  [OK]   ffmpeg          -- video extraction (required)"
else                                   echo "  [MISS] ffmpeg          -- video extraction (required)"
                                       echo "                           sudo apt install ffmpeg"; fi
if [[ $HAVE_FFPROBE    -eq 1 ]]; then echo "  [OK]   ffprobe         -- timestamp continuity validation (required)"
else                                   echo "  [MISS] ffprobe         -- timestamp continuity validation (required)"
                                       echo "                           sudo apt install ffmpeg"; fi

# Chapter tools: the disc's chapters are read whenever these are installed.
if [[ $HAVE_DVDXCHAP   -eq 1 ]]; then echo "  [OK]   dvdxchap        -- OGM/Matroska chapter extraction (ogmtools)"
else                                   echo "  [MISS] dvdxchap        -- OGM/Matroska chapter extraction"
                                       echo "                           Produces chapter timestamps consumed directly"
                                       echo "                           by mkvmerge and mkvpropedit; no conversion needed."
                                       echo "                           sudo apt install ogmtools"; fi

if [[ $HAVE_LSDVD      -eq 1 ]]; then echo "  [OK]   lsdvd           -- disc structure / title count / audio languages (lsdvd)"
else                                   echo "  [MISS] lsdvd           -- disc structure / title count / audio languages"
                                       echo "                           Reports how many titles are on the disc so"
                                       echo "                           all titles get their own chapter file, and"
                                       echo "                           which audio stream is which language when a"
                                       echo "                           title has more than one."
                                       echo "                           sudo apt install lsdvd"; fi

if [[ $HAVE_MKVTOOLNIX -eq 1 ]]; then echo "  [OK]   mkvtoolnix      -- MKV chapter muxing (mkvmerge + mkvpropedit)"
else                                   echo "  [MISS] mkvtoolnix      -- MKV chapter muxing"
                                       echo "                           mkvpropedit: inject chapters in-place, no remux."
                                       echo "                           mkvmerge:    mux chapters during encode."
                                       echo "                           sudo apt install mkvtoolnix"; fi

if [[ $HAVE_MP4BOX     -eq 1 ]]; then echo "  [OK]   MP4Box          -- MP4 chapter muxing (gpac)"
else                                   echo "  [MISS] MP4Box          -- MP4 chapter muxing"
                                       echo "                           Required to add chapters to MP4 output."
                                       echo "                           Note: MP4 chapter insertion always requires"
                                       echo "                           a remux pass (new file); MKV does not."
                                       echo "                           install_gpac.sh, at the top of this repository"; fi

if [[ $VIRTUAL_TITLE_MODE -eq 1 ]]; then
    [[ $HAVE_LSDVD -eq 1 ]] \
        && echo "  [OK]   lsdvd           -- virtual-title discovery" \
        || echo "  [MISS] lsdvd           -- virtual-title discovery (sudo apt install lsdvd)"
    [[ $HAVE_MPLAYER -eq 1 ]] \
        && echo "  [OK]   mplayer          -- IFO-aware virtual-title extraction" \
        || echo "  [MISS] mplayer          -- IFO-aware extraction (sudo apt install mplayer)"
fi

if [[ $HAVE_XXHSUM     -eq 1 ]]; then echo "  [OK]   xxhsum          -- XXH64 integrity verification (xxhash)"
else                                   echo "  [----] xxhsum          -- XXH64 integrity verification (optional)"
                                       echo "                           sudo apt install xxhash"; fi

echo ""

# Hard abort if the FFmpeg tools are missing.
if [[ $HAVE_FFMPEG -eq 0 || $HAVE_FFPROBE -eq 0 ]]; then
    echo "[ERROR] ffmpeg and ffprobe are required. Aborting."
    exit 1
fi

if [[ $VIRTUAL_TITLE_MODE -eq 1 && ( $HAVE_LSDVD -eq 0 || $HAVE_MPLAYER -eq 0 ) ]]; then
    echo "[ERROR] --virtual-title requires both lsdvd and mplayer. Aborting."
    exit 1
fi

# The disc's chapters need dvdxchap (ogmtools); lsdvd finds every title.
# Without them the video is still extracted, so this warns rather than asks.
MISSING_PKGS=()
if [[ $HAVE_DVDXCHAP -eq 0 ]]; then MISSING_PKGS+=(ogmtools); fi
if [[ $HAVE_LSDVD -eq 0 ]]; then MISSING_PKGS+=(lsdvd); fi
if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    echo "  [WARNING] Without ${MISSING_PKGS[*]}, the disc's chapters cannot all be read;"
    echo "            the .mpg is still extracted. Install: sudo apt install ${MISSING_PKGS[*]}"
    echo ""
fi

# ==============================================================================
# Output directory
# ==============================================================================
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
run_start dvd dvd-extract "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$INPUT")" || exit 1
if [[ -z $OUTPUT_DIR ]]; then
    if [[ "${INPUT,,}" == *.iso ]]; then
        OUTPUT_DIR=$(dirname -- "$INPUT")
    else
        OUTPUT_DIR="$RUN_DIR/videos"
    fi
fi
run_record_artifact "$RUN_DIR" "$OUTPUT_DIR" || exit 1
if [[ ! -d "$OUTPUT_DIR" ]]; then
    echo "Creating output directory: $OUTPUT_DIR"
    mkdir -p "$OUTPUT_DIR"
fi

# ==============================================================================
# ISO detection and mounting
#
# If the argument is a .iso file, mount it. Two methods, tried in order:
#
#   1. udisksctl (no sudo) -- the same mechanism a desktop file manager
#      (GNOME Files, Dolphin, etc.) uses to mount removable media and
#      ISO images without a password prompt, via the udisks2 D-Bus
#      daemon and its polkit rules for the active console user. This is
#      tried first specifically so the script does not ask for sudo in
#      the common case where the desktop session already permits
#      passwordless mounting.
#   2. sudo mount -o loop,ro (fallback) -- used automatically if
#      udisksctl is missing, or if it runs but fails (e.g. no active
#      polkit session: a headless box, SSH-only login, or a desktop
#      environment whose polkit rules don't cover loop-mounted ISOs).
#
# Whichever method mounted it, the mount point and method are recorded
# so cleanup_mount can tear down the right way on exit -- udisksctl's
# mount point is not one we choose (it picks /media/$USER/<label> or
# similar), unlike the fallback's own mktemp -d point.
#
# If the argument is already a directory, use it directly -- no mount
# of any kind is attempted.
# ==============================================================================
MOUNT_POINT=""
MOUNTED_ISO=0
MOUNT_METHOD=""   # "udisks" or "sudo" -- which path actually mounted it
LOOP_DEVICE=""    # set only for the udisks path, needed to tear it down

cleanup_mount() {
    # An EXIT trap's own status becomes the script's exit status, so this has
    # to hand back the status it was entered with. Without that, the last
    # incidental test below decided the exit code: on a clean --verify run the
    # log has already been removed, that test is false, and a completely
    # successful extraction exited 1.
    local status=$?
    [[ -z ${EXTRACTION_STAGE:-} ]] || rm -rf -- "$EXTRACTION_STAGE"
    if [[ $MOUNTED_ISO -eq 1 ]]; then
        if [[ "$MOUNT_METHOD" == "udisks" ]]; then
            udisksctl unmount -b "$LOOP_DEVICE" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$LOOP_DEVICE" >/dev/null 2>&1 || true
        elif [[ -n "$MOUNT_POINT" ]]; then
            sudo umount "$MOUNT_POINT" 2>/dev/null || true
            rmdir  "$MOUNT_POINT" 2>/dev/null || true
        fi
    fi
    [[ -n "${VERIFY_LOG:-}" && -f "${VERIFY_LOG:-}" ]] && rm -f "$VERIFY_LOG"
    return "$status"
}
trap cleanup_mount EXIT

mount_iso_via_udisks() {
    # $1: path to the .iso file. Sets MOUNT_POINT and LOOP_DEVICE and
    # returns 0 on success; returns 1 (leaving both unset) on any
    # failure, so the caller can fall back to sudo mount cleanly.
    # On failure, UDISKS_FAIL_REASON is set to udisksctl's own stderr
    # output (or a one-line explanation if the tool is simply missing),
    # so the caller can report *why* it's falling back -- "command not
    # found" and "not authorized" point to different fixes.
    UDISKS_FAIL_REASON=""

    if ! command -v udisksctl >/dev/null 2>&1; then
        UDISKS_FAIL_REASON="udisksctl is not installed (sudo apt install udisks2)"
        return 1
    fi

    local setup_out setup_err
    setup_err=$(mktemp)
    if ! setup_out=$(udisksctl loop-setup -f "$1" -r 2>"$setup_err"); then
        UDISKS_FAIL_REASON="loop-setup failed: $(tr -d '\n' < "$setup_err")"
        rm -f "$setup_err"
        return 1
    fi
    rm -f "$setup_err"
    # Expected: "Mapped file <path> as /dev/loopN."
    LOOP_DEVICE=$(echo "$setup_out" | grep -oP '/dev/loop\d+')
    if [[ -z "$LOOP_DEVICE" ]]; then
        UDISKS_FAIL_REASON="loop-setup succeeded but its output could not be parsed: $setup_out"
        return 1
    fi

    local mount_out mount_err
    mount_err=$(mktemp)
    if ! mount_out=$(udisksctl mount -b "$LOOP_DEVICE" 2>"$mount_err"); then
        UDISKS_FAIL_REASON="mount failed: $(tr -d '\n' < "$mount_err")"
        rm -f "$mount_err"
        udisksctl loop-delete -b "$LOOP_DEVICE" >/dev/null 2>&1 || true
        LOOP_DEVICE=""
        return 1
    fi
    rm -f "$mount_err"
    # Expected: "Mounted /dev/loopN at <mount_point>"
    MOUNT_POINT=$(echo "$mount_out" | grep -oP ' at \K.*$')
    if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT" ]]; then
        UDISKS_FAIL_REASON="mount succeeded but its output could not be parsed: $mount_out"
        udisksctl unmount -b "$LOOP_DEVICE" >/dev/null 2>&1 || true
        udisksctl loop-delete -b "$LOOP_DEVICE" >/dev/null 2>&1 || true
        LOOP_DEVICE=""
        MOUNT_POINT=""
        return 1
    fi
    return 0
}

if [[ "${INPUT,,}" == *.iso ]]; then
    if [[ ! -f "$INPUT" ]]; then
        echo "[ERROR] ISO file not found: $INPUT"
        exit 1
    fi

    echo "Mounting ISO: $INPUT"
    if mount_iso_via_udisks "$INPUT"; then
        MOUNT_METHOD="udisks"
        echo "Mount point:  $MOUNT_POINT  (via udisksctl, no sudo)"
    else
        echo "  [INFO] udisksctl mount failed; falling back to sudo mount."
        echo "         Reason: ${UDISKS_FAIL_REASON:-unknown}"
        MOUNT_POINT=$(mktemp -d /tmp/dvd_mount_XXXXXX)
        sudo mount -o loop,ro "$INPUT" "$MOUNT_POINT"
        MOUNT_METHOD="sudo"
        echo "Mount point:  $MOUNT_POINT"
    fi
    MOUNTED_ISO=1
    DVD_MOUNT="$MOUNT_POINT"
    # Strip .iso / .ISO extension (case-insensitive) from the stem.
    ISO_STEM=$(basename "$INPUT"); ISO_STEM="${ISO_STEM%.[Ii][Ss][Oo]}"
elif [[ -d "$INPUT" ]]; then
    DVD_MOUNT="$INPUT"
    ISO_STEM=$(basename "$DVD_MOUNT")
else
    echo "[ERROR] Argument must be a .iso file or a mounted DVD directory: $INPUT"
    exit 1
fi

VIDEO_TS="$DVD_MOUNT/VIDEO_TS"
if [[ ! -d "$VIDEO_TS" ]]; then
    echo "[ERROR] VIDEO_TS directory not found at '$VIDEO_TS'"
    exit 1
fi

# ==============================================================================
# VOB discovery -- content segments only, per title set
#
# VTS_xx_0.VOB files are menu/navigation VOBs.  They often carry a different
# audio stream layout and contain no video content.
#
# Mixing content VOBs from different title sets (VTS_01, VTS_02, ...) into a
# single cat | ffmpeg pipeline causes ffmpeg's MPEG-PS demuxer to register a
# new stream PID each time a title-set boundary is crossed, producing dozens of
# phantom audio/subtitle streams in the output.  The fix is to extract one
# title set at a time.
#
# When only one title set is present, proceed automatically.
# When multiple title sets are present, display each set with its VOB files and
# total size, then ask the user which to extract.
# ==============================================================================

# Enumerate all title set numbers present (VTS_NN_[1-9]*.VOB -> NN).
mapfile -t ALL_VTS_NUMS < <(
    find "$VIDEO_TS" -maxdepth 1 -type f -name 'VTS_*_[1-9]*.VOB' -printf '%f\n' \
    | sed 's|VTS_\([0-9][0-9]*\)_.*|\1|' \
    | sort -un
)

if [[ ${#ALL_VTS_NUMS[@]} -eq 0 ]]; then
    echo "[ERROR] No content VOB files found in '$VIDEO_TS'"
    echo "        (menu-only _0.VOB files are excluded by design)"
    exit 1
fi

# Display per-title-set breakdown so the user can identify the main content.
echo "--- VOB title sets ---"
echo ""
declare -A VTS_SIZE_MAP=()        # VTS_NN -> human-readable total size
declare -A VTS_COUNT_MAP=()       # VTS_NN -> number of content VOB segments
declare -A VTS_BITRATE_BAD_MAP=() # VTS_NN -> 1 if any VOB segment failed the
                                # bitrate sanity check below, unset otherwise
# NOTE: the "=()" here is required, not stylistic. Under "set -u" (which
# this script uses), a bash associative array that is declared but never
# has a key assigned to it is treated as unset the moment its length is
# read via "${#arr[@]}" -- even though the array is perfectly valid and
# simply empty. VTS_BITRATE_BAD_MAP hits this in the common case (no VOB
# segment fails the bitrate sanity check, so it never gets a key), which
# is what produced the "VTS_BITRATE_BAD_MAP: unbound variable" error.
# Explicitly initializing with "=()" marks the array as populated-empty
# rather than merely declared, which avoids the bug. Confirmed by direct
# test against bash 5.2.21. VTS_SIZE_MAP/VTS_COUNT_MAP are not actually
# at risk (every iteration of the loop below assigns both unconditionally
# for each of the already-guaranteed-nonempty ALL_VTS_NUMS), but are
# initialized the same way for consistency and to stay safe against any
# future code path that reads their length before the loop runs.

for nn in "${ALL_VTS_NUMS[@]}"; do
    mapfile -t _vobs < <(ls "$VIDEO_TS"/VTS_"${nn}"_[1-9]*.VOB 2>/dev/null || true)
    _count=${#_vobs[@]}
    # du -ch prints a grand total as the last line; extract just that value.
    _size=$(du -ch "${_vobs[@]}" 2>/dev/null | tail -1 | cut -f1)
    VTS_SIZE_MAP["$nn"]="$_size"
    VTS_COUNT_MAP["$nn"]="$_count"
    echo "  VTS_${nn}:  ${_count} segment(s),  total ${_size}"
    for v in "${_vobs[@]}"; do
        _vsz=$(du -h "$v" | cut -f1)
        echo "            $(basename "$v")  (${_vsz})"
        # Bitrate sanity check -- ffprobe metadata only, no decode, so
        # near-instant; runs unconditionally for every segment of every
        # title set (including a single-title disc), unlike the much
        # more expensive full-decode corruption check further below,
        # which stays opt-in. See check_vob_bitrate_sanity's own comment
        # above for the real defect class this catches that decode-error
        # detection structurally cannot.
        check_vob_bitrate_sanity "$v"
        if [[ "$BITRATE_SANITY_OK" == false ]]; then
            VTS_BITRATE_BAD_MAP["$nn"]=1
            echo "              [WARN] implied bitrate ${BITRATE_SANITY_MBPS} Mbps" \
                 "exceeds the DVD spec ceiling (~10 Mbps) by more than" \
                 "${DVD_MAX_BITRATE_MARGIN}x -- this segment's own duration" \
                 "metadata is almost certainly wrong, not a real" \
                 "high-bitrate encode."
        fi
    done
    echo ""
done

if [[ ${#VTS_BITRATE_BAD_MAP[@]} -gt 0 ]]; then
    echo "  +-------------------------------------------------------------------+"
    echo "  |  WARNING: one or more title sets have VOB segments with          |"
    echo "  |  internally inconsistent size/duration/bitrate metadata          |"
    echo "  |  (see [WARN] lines above). This usually means a structural       |"
    echo "  |  problem in that segment's data, not a real encoding choice --   |"
    echo "  |  the extracted .mpg's own duration may end up wrong too, and     |"
    echo "  |  dvd_rescue_encode.sh is the right next step for that title      |"
    echo "  |  set once extracted.                                            |"
    echo "  +-------------------------------------------------------------------+"
    echo ""
fi

# ==============================================================================
# Pre-selection corruption check (--check-corruption only)
#
# Decodes each title set's concatenated VOBs fully (same mechanism as
# --verify: audio and video both decoded, output discarded, scanned for
# CORRUPTION_PATTERNS) before the selection prompt below, so a damaged
# title set is known about at the point the choice is actually made --
# rather than discovering it only after extracting, encoding, and
# chaptering the wrong one. Only runs when more than one title set exists;
# with just one there is no selection to inform.
#
# This decodes every title set on the disc, not just the one eventually
# extracted -- proportionally slower than --verify, but still a small
# fraction of the runtime a human would spend watching for the same
# problem. A plain "first few seconds" shortcut was deliberately not used
# here: seeking into a VOB with ffmpeg's -ss can itself trigger the same
# decoder error this check looks for, on perfectly healthy files (a false
# positive confirmed directly while developing this), and corruption can
# begin anywhere in a title set's runtime, not necessarily near the
# start -- so a full, unseeked decode is the only reliable way to do this.
# ==============================================================================
declare -A VTS_CORRUPTION_MAP=()   # VTS_NN -> "clean" | "corrupt" | "skipped"
# "=()" for the same reason as VTS_SIZE_MAP/VTS_COUNT_MAP/VTS_BITRATE_BAD_MAP
# above. Not currently at risk in practice -- every read of this map below
# uses "${VTS_CORRUPTION_MAP[$nn]:-}" (a keyed lookup with a default), never
# "${#VTS_CORRUPTION_MAP[@]}" (a length check), and only the latter form
# triggers the bug -- but this stays empty whenever corruption checking is
# skipped (single title set, or declined interactively), so it is
# initialized the same defensive way in case that changes later.

# When multiple title sets exist and --check-corruption was not passed on
# the command line, offer it interactively right before the decision it
# actually informs, rather than only being available if requested
# upfront. A "no" here behaves exactly as if the flag had never existed.
if [[ $CHECK_CORRUPTION -eq 0 && ${#ALL_VTS_NUMS[@]} -gt 1 ]]; then
    echo "  This disc has multiple title sets. Checking each one for source"
    echo "  corruption takes one full decode pass per title set (no output"
    echo "  written), with progress printing live as each one runs. Speed"
    echo "  depends on this machine's free CPU -- on an otherwise-idle"
    echo "  system this is much faster than watching the content yourself,"
    echo "  but with other ffmpeg jobs already running (check"
    echo "  'ps -ef | grep ffmpeg' if unsure) it competes for the same CPU"
    echo "  and can take a good deal longer than that."
    echo "  If a title set's decode ever stops advancing entirely (a real"
    echo "  stall, not just slow), this is detected automatically -- it is"
    echo "  killed and that title set is marked corrupt after 60 seconds of"
    echo "  no progress, so this will not hang indefinitely even on a badly"
    echo "  damaged title set."
    printf "  Check all title sets for corruption before choosing? [y/N] "
    read -r _check_answer </dev/tty
    if [[ "$_check_answer" =~ ^[Yy]$ ]]; then
        CHECK_CORRUPTION=1
    fi
    echo ""
fi

if [[ $CHECK_CORRUPTION -eq 1 && ${#ALL_VTS_NUMS[@]} -gt 1 ]]; then
    echo "--- Pre-selection corruption check ---"
    echo ""
    for nn in "${ALL_VTS_NUMS[@]}"; do
        mapfile -t _vobs < <(ls "$VIDEO_TS"/VTS_"${nn}"_[1-9]*.VOB 2>/dev/null || true)
        if [[ ${#_vobs[@]} -eq 0 ]]; then
            VTS_CORRUPTION_MAP["$nn"]="skipped"
            continue
        fi
        echo "  Checking VTS_${nn} (${VTS_COUNT_MAP[$nn]} segment(s), ${VTS_SIZE_MAP[$nn]})..."
        _check_log=$(mktemp /tmp/dvd_extract_checkvts_XXXXXX.log)
        set +e
        cat "${_vobs[@]}" 2>/dev/null \
            | ffmpeg -fflags +genpts -stats_period 1 -i - -f null - > "$_check_log" 2>&1 &
        _ffmpeg_pid=$!
        tail -n +1 -f "$_check_log" &
        _tail_pid=$!
        # Poll the growing log for two different things, neither of which
        # waits for ffmpeg to finish naturally:
        #   1. A corruption pattern appears -- stop immediately, no reason
        #      to keep decoding the rest of the title set.
        #   2. ffmpeg's own progress (its "time=" field) stops advancing
        #      for too long while the process is still alive -- a genuine
        #      stall, confirmed directly on a real disc: the decoder can
        #      get stuck on certain damage without ever printing a
        #      matching error line and without exiting, even with
        #      -err_detect explode. Watching wall-clock time alone is not
        #      enough to tell a real stall apart from a merely slow,
        #      CPU-contended decode, so this tracks whether the reported
        #      time= value itself is still changing, not just elapsed time.
        _last_progress_time=""
        _stall_seconds=0
        # No advancement in ffmpeg's own time= for this long -> treat as stuck.
        # Overridable so the stall path can be exercised without a minute of
        # waiting; a real check never sets it, and the default is unchanged.
        _stall_limit=$VERIFY_STALL_SEC
        _stalled=0
        while kill -0 "$_ffmpeg_pid" 2>/dev/null; do
            if grep -qiE "$CORRUPTION_PATTERNS" "$_check_log" 2>/dev/null; then
                kill "$_ffmpeg_pid" 2>/dev/null
                break
            fi
            _current_progress_time=$(grep -oP 'time=\K[0-9:.]+' "$_check_log" 2>/dev/null | tail -1)
            if [[ -n "$_current_progress_time" && "$_current_progress_time" == "$_last_progress_time" ]]; then
                _stall_seconds=$((_stall_seconds + 1))
                if [[ $_stall_seconds -ge $_stall_limit ]]; then
                    echo ""
                    echo "    [WARN] No decode progress for ${_stall_limit}s (stuck at" \
                         "time=${_current_progress_time}) -- killing and treating as corrupt."
                    kill -9 "$_ffmpeg_pid" 2>/dev/null
                    _stalled=1
                    break
                fi
            else
                _stall_seconds=0
                _last_progress_time="$_current_progress_time"
            fi
            sleep 1
        done
        wait "$_ffmpeg_pid" 2>/dev/null
        sleep 0.2   # let tail catch up with whatever ffmpeg wrote last
        kill "$_tail_pid" 2>/dev/null
        wait "$_tail_pid" 2>/dev/null
        set -e
        check_for_source_corruption "$_check_log"
        if [[ "$_stalled" -eq 1 ]]; then
            VTS_CORRUPTION_MAP["$nn"]="corrupt"
            _check_log_saved="${OUTPUT_DIR}/${ISO_STEM}_VTS_${nn}_corruption_check.log"
            # mktemp creates its file 0600. This log is the evidence a person or a
            # later tool has to read, so it is published deliberately readable
            # rather than inheriting the private mode of the scratch file.
            chmod 0644 -- "$_check_log"
            mv -f "$_check_log" "$_check_log_saved"
            echo "    [WARN] Treated as corrupt due to stalled decode -- log saved:" \
                 "$(basename "$_check_log_saved")"
        elif [[ "$CORRUPTION_HIT" == true ]]; then
            VTS_CORRUPTION_MAP["$nn"]="corrupt"
            _check_log_saved="${OUTPUT_DIR}/${ISO_STEM}_VTS_${nn}_corruption_check.log"
            # mktemp creates its file 0600. This log is the evidence a person or a
            # later tool has to read, so it is published deliberately readable
            # rather than inheriting the private mode of the scratch file.
            chmod 0644 -- "$_check_log"
            mv -f "$_check_log" "$_check_log_saved"
            echo "    [WARN] Corruption signatures found -- stopped early, log saved:" \
                 "$(basename "$_check_log_saved")"
        else
            VTS_CORRUPTION_MAP["$nn"]="clean"
            rm -f "$_check_log"
            echo "    [OK] No corruption signatures found."
        fi
    done
    echo ""

    # Summary table, only if anything was actually found -- a disc where
    # every title set is clean does not need a recap of that.
    _any_corrupt=0
    for nn in "${ALL_VTS_NUMS[@]}"; do
        [[ "${VTS_CORRUPTION_MAP[$nn]:-}" == "corrupt" ]] && _any_corrupt=1
    done
    if [[ $_any_corrupt -eq 1 ]]; then
        echo "  +-------------------------------------------------------------------+"
        echo "  |  CORRUPTION CHECK SUMMARY                                          |"
        echo "  +-------------------------------------------------------------------+"
        for nn in "${ALL_VTS_NUMS[@]}"; do
            status="${VTS_CORRUPTION_MAP[$nn]:-skipped}"
            printf "    VTS_%-3s %s\n" "$nn" "$status"
        done
        echo "  Avoid selecting a title set marked 'corrupt' below unless you" \
             "specifically"
        echo "  want to investigate or repair it (see dvd_remove_segment.sh)."
        echo ""
    fi
fi

# Single title set -- proceed automatically, no prompt needed.
SELECTED_VTS=""
if [[ ${#ALL_VTS_NUMS[@]} -eq 1 ]]; then
    SELECTED_VTS="${ALL_VTS_NUMS[0]}"
    echo "  Single title set (VTS_${SELECTED_VTS}) -- proceeding automatically."
    if [[ -n "${VTS_BITRATE_BAD_MAP[$SELECTED_VTS]:-}" ]]; then
        echo "  [WARN] See the bitrate sanity warning(s) above -- proceeding"
        echo "         anyway, since there is no other title set to choose."
        echo "         dvd_rescue_encode.sh is the right next step once"
        echo "         this is extracted."
    fi
    echo ""
else
    # Multiple title sets -- the largest is usually the main content; flag it.
    # If --check-corruption ran and found the largest one corrupt while a
    # smaller one is clean, recommend the clean one instead -- size alone
    # is a worse signal than known corruption status once that's available.
    LARGEST_VTS=""
    LARGEST_BYTES=0
    for nn in "${ALL_VTS_NUMS[@]}"; do
        mapfile -t _vobs < <(ls "$VIDEO_TS"/VTS_"${nn}"_[1-9]*.VOB 2>/dev/null || true)
        _bytes=$(du -cb "${_vobs[@]}" 2>/dev/null | tail -1 | cut -f1)
        if (( _bytes > LARGEST_BYTES )); then
            LARGEST_BYTES="$_bytes"
            LARGEST_VTS="$nn"
        fi
    done

    DEFAULT_VTS="$LARGEST_VTS"
    DEFAULT_REASON="largest"
    if [[ "${VTS_CORRUPTION_MAP[$LARGEST_VTS]:-}" == "corrupt" ]]; then
        for nn in "${ALL_VTS_NUMS[@]}"; do
            if [[ "${VTS_CORRUPTION_MAP[$nn]:-}" == "clean" ]]; then
                DEFAULT_VTS="$nn"
                DEFAULT_REASON="clean (largest title set, VTS_${LARGEST_VTS}, failed the corruption check above)"
                break
            fi
        done
    elif [[ -n "${VTS_BITRATE_BAD_MAP[$LARGEST_VTS]:-}" ]]; then
        # Decode-error check may not have run at all (it is opt-in), but
        # the bitrate sanity check above always runs -- on its own, it is
        # enough to steer the recommendation away from the largest title
        # set if that one's VOB metadata looked inconsistent.
        for nn in "${ALL_VTS_NUMS[@]}"; do
            if [[ -z "${VTS_BITRATE_BAD_MAP[$nn]:-}" ]]; then
                DEFAULT_VTS="$nn"
                DEFAULT_REASON="passed the bitrate sanity check (largest title set, VTS_${LARGEST_VTS}, did not -- see warning above)"
                break
            fi
        done
    fi

    echo "  Multiple title sets found.  Concatenating VOBs from different title"
    echo "  sets produces phantom audio/subtitle streams in the output .mpg."
    echo "  Select the title set whose content you want to extract."
    echo ""
    if [[ "$DEFAULT_VTS" == "$LARGEST_VTS" ]]; then
        echo "  The largest title set is VTS_${LARGEST_VTS} (most likely the main content)."
    else
        echo "  Recommended: VTS_${DEFAULT_VTS} -- ${DEFAULT_REASON}."
    fi
    echo ""

    while true; do
        printf "  Enter title set number to extract [default: %s]: " "$DEFAULT_VTS"
        read -r _input </dev/tty
        # Accept empty (use default) or a number matching one of the discovered sets.
        if [[ -z "$_input" ]]; then
            SELECTED_VTS="$DEFAULT_VTS"
            break
        fi
        # Validate: must be one of the discovered title set numbers.
        _valid=0
        for nn in "${ALL_VTS_NUMS[@]}"; do
            if [[ "$_input" == "$nn" || "$_input" == "0$nn" ]]; then
                SELECTED_VTS="$nn"
                _valid=1
                break
            fi
        done
        if [[ "$_valid" -eq 1 ]]; then
            break
        fi
        echo "  [ERROR] '$_input' is not a recognised title set number."
        echo "          Valid choices: ${ALL_VTS_NUMS[*]}"
    done
    echo ""
    echo "  Selected: VTS_${SELECTED_VTS}"
    if [[ "${VTS_CORRUPTION_MAP[$SELECTED_VTS]:-}" == "corrupt" ]]; then
        echo ""
        echo "  [WARN] VTS_${SELECTED_VTS} failed the corruption check above."
        echo "         Proceeding anyway -- the resulting .mpg will likely have the"
        echo "         same decode errors. See dvd_remove_segment.sh if this is a"
        echo "         splice that can be cut out, or pick a different title set."
    fi
    if [[ -n "${VTS_BITRATE_BAD_MAP[$SELECTED_VTS]:-}" ]]; then
        echo ""
        echo "  [WARN] VTS_${SELECTED_VTS} had a VOB segment with implausible"
        echo "         size/duration/bitrate metadata (see warning(s) above)."
        echo "         Proceeding anyway -- the extracted .mpg's own duration may"
        echo "         end up wrong too. dvd_rescue_encode.sh is the right"
        echo "         next step once extracted."
    fi
    echo ""
fi

# Known-bad source tracking -- true when SELECTED_VTS already failed one of
# the pre-extraction checks above (bitrate/duration sanity, or the opt-in
# pre-selection corruption check). Read further below to skip the
# post-extraction verify pass entirely on a title set already known to be
# bad: decoding it again just to reconfirm what's already known wastes time
# and buries the one actionable message (run dvd_rescue_encode.sh) under a
# full ffmpeg banner + stream-mapping dump.
KNOWN_BAD_SOURCE=0
KNOWN_BAD_REASON=""
if [[ "${VTS_CORRUPTION_MAP[$SELECTED_VTS]:-}" == "corrupt" ]]; then
    KNOWN_BAD_SOURCE=1
    KNOWN_BAD_REASON="failed the pre-selection corruption check"
elif [[ -n "${VTS_BITRATE_BAD_MAP[$SELECTED_VTS]:-}" ]]; then
    KNOWN_BAD_SOURCE=1
    KNOWN_BAD_REASON="had a VOB segment with implausible bitrate/duration metadata"
fi

# ==============================================================================
# Optional logical/virtual-title selection
#
# A VTS is only a physical title set; it may contain several logical DVD titles
# (PGC/cell chains). Raw VOB concatenation extracts all of them. This opt-in
# mode uses lsdvd only for the fast IFO listing, then mplayer's libdvdread path
# to follow the chosen title's cells. It stays disabled by default so ordinary
# one-title home-video discs keep the current maximum-speed `cat` path.
# ==============================================================================
VIRTUAL_TITLE_NUM=""
VIRTUAL_TITLE_DURATION=""
if [[ $VIRTUAL_TITLE_MODE -eq 1 ]]; then
    echo "--- Logical DVD titles ---"
    echo ""
    _virtual_lsdvd=$(mktemp /tmp/dvd_extract_virtual_titles_XXXXXX.py)
    if ! timeout 30 lsdvd -c -Oy "$DVD_MOUNT" > "$_virtual_lsdvd" 2>/dev/null; then
        rm -f "$_virtual_lsdvd"
        echo "[ERROR] lsdvd could not read the logical-title table within 30 seconds." >&2
        echo "        Re-run without --virtual-title for raw VTS extraction." >&2
        exit 1
    fi

    mapfile -t _virtual_rows < <(python3 - "$_virtual_lsdvd" <<'PYEOF'
import ast, re, sys
src = open(sys.argv[1], errors="replace").read()
lines = src.splitlines()
body = []
started = False
for line in lines:
    if re.match(r'^\w+\s*=\s*\{', line):
        started = True
    if started:
        body.append(line)
if not body:
    raise SystemExit(0)
src = re.sub(r'^\s*\w+\s*=\s*', '', '\n'.join(body), count=1).strip()
try:
    data = ast.literal_eval(src)
except Exception:
    raise SystemExit(0)
tracks = data.get("track", [])
if isinstance(tracks, dict):
    tracks = [tracks]
for t in tracks:
    ix = int(t.get("ix", 0))
    if ix <= 0:
        continue
    length = float(t.get("length", 0) or 0)
    chapters = int(t.get("chapter_count", len(t.get("chapter", []) or [])) or 0)
    print(f"{ix}\t{length:.6f}\t{chapters}")
PYEOF
)
    rm -f "$_virtual_lsdvd"

    if [[ ${#_virtual_rows[@]} -eq 0 ]]; then
        echo "[ERROR] lsdvd returned no parseable logical titles." >&2
        echo "        Re-run without --virtual-title for raw VTS extraction." >&2
        exit 1
    fi

    echo "  Title   Duration     Chapters"
    echo "  -----   -----------  --------"
    _virtual_default=""
    _virtual_longest=-1
    for row in "${_virtual_rows[@]}"; do
        IFS=$'\t' read -r _vn _vd _vc <<<"$row"
        _vhms=$(python3 - "$_vd" <<'PYEOF'
import sys
s=float(sys.argv[1]); h=int(s//3600); m=int((s%3600)//60); s=int(s%60)
print(f"{h:02d}:{m:02d}:{s:02d}")
PYEOF
)
        printf "  %5s   %11s  %8s\n" "$_vn" "$_vhms" "$_vc"
        if awk -v a="$_vd" -v b="$_virtual_longest" 'BEGIN {exit !(a>b)}'; then
            _virtual_longest="$_vd"
            _virtual_default="$_vn"
        fi
    done
    echo ""
    echo "  The longest title is the default. Duplicate-looking entries are shown"
    echo "  separately because DVD navigation can reuse cells in different orders."
    while true; do
        printf "  Logical title to extract [default: %s]: " "$_virtual_default"
        read -r _virtual_choice </dev/tty
        [[ -z "$_virtual_choice" ]] && _virtual_choice="$_virtual_default"
        _virtual_valid=0
        for row in "${_virtual_rows[@]}"; do
            IFS=$'\t' read -r _vn _vd _vc <<<"$row"
            if [[ "$_virtual_choice" == "$_vn" ]]; then
                VIRTUAL_TITLE_NUM="$_vn"
                VIRTUAL_TITLE_DURATION="$_vd"
                _virtual_valid=1
                break
            fi
        done
        [[ $_virtual_valid -eq 1 ]] && break
        echo "  [ERROR] Choose one of the title numbers listed above."
    done
    echo "  Selected logical title: ${VIRTUAL_TITLE_NUM}"
    echo ""
fi

# Build the final VOBS array from the selected title set only.
mapfile -t VOBS < <(ls "$VIDEO_TS"/VTS_"${SELECTED_VTS}"_[1-9]*.VOB 2>/dev/null || true)
NUM_VOBS=${#VOBS[@]}

# Sanity check -- should not happen given the discovery above, but guard anyway.
if [[ $NUM_VOBS -eq 0 ]]; then
    echo "[ERROR] No content VOB files found for VTS_${SELECTED_VTS} in '$VIDEO_TS'"
    exit 1
fi

# ==============================================================================
# Output filenames (all rooted under OUTPUT_DIR)
# ==============================================================================
OUTPUT_FILE="${OUTPUT_DIR}/${ISO_STEM}.mpg"
CHAPTER_PY="${OUTPUT_DIR}/${ISO_STEM}_lsdvd.py"
# OGM chapter files use this stem; title number and suffix appended in the loop.
CHAPTER_STEM="${OUTPUT_DIR}/${ISO_STEM}"

echo "========================================="
echo "  DVD Extraction"
echo "========================================="
echo "  Source:       $DVD_MOUNT"
echo "  Title set:    VTS_${SELECTED_VTS} (${NUM_VOBS} segment(s),"\
     "${VTS_SIZE_MAP[$SELECTED_VTS]} -- menu VOBs excluded)"
if [[ -n "$VIRTUAL_TITLE_NUM" ]]; then
    echo "  Logical title: ${VIRTUAL_TITLE_NUM} (${VIRTUAL_TITLE_DURATION}s; IFO-aware extraction)"
fi
echo "  Output dir:   $OUTPUT_DIR"
echo "  Output MPG:   $(basename "$OUTPUT_FILE")"
echo "========================================="
echo ""

# ==============================================================================
# Chapter extraction from IFO metadata
#
# Strategy:
#   1. lsdvd determines how many titles the disc has (fast -- IFO reads only).
#      This runs before dvdxchap so we know how many OGM files to produce.
#   2. dvdxchap is run for every title, producing one OGM file per title.
#      OGM (plain text HH:MM:SS.mmm) is the most flexible interchange format:
#      direct input to mkvmerge/mkvpropedit, and converted to MP4Box format
#      automatically by dvd_add_chapters.sh.
#   3. If the disc has more than one title the user is warned and a title
#      table (number, duration, chapter count) is printed.
#
# Both tools run before the slow VOB extraction so chapter files are available
# immediately even if the ffmpeg step is interrupted.
#
# lsdvd 0.17 -Oy output format (current Ubuntu/Debian package):
#   lsdvd = { 'track': [...], 'title': 'disc title string', ... }
#   - Variable name has NO $ prefix (unlike Perl -Op output).
#   - Top-level key for the title list is 'track' (confusingly, 'title' holds
#     the disc title string, not the track list).
#   - lsdvd also writes libdvdread noise lines to stdout before the dict;
#     these are stripped before eval().
#   - Single-title disc may emit 'track' as a dict rather than a one-item list.
# ==============================================================================
echo "--- Chapter extraction ---"
echo ""

NUM_TITLES=0
CHAPTERS_OK=0

if [[ $HAVE_LSDVD -eq 1 ]]; then
    if lsdvd -c -a -Oy "$DVD_MOUNT" > "$CHAPTER_PY" 2>/dev/null \
            && [[ -s "$CHAPTER_PY" ]]; then

        TITLE_INFO=$(python3 - "$CHAPTER_PY" <<'PYEOF'
import sys, re

with open(sys.argv[1]) as f:
    src = f.read()

# lsdvd -Oy writes libdvdread diagnostic lines to stdout before the dict.
# Strip every line that does not start with the assignment or whitespace
# belonging to the dict, then strip the bare "lsdvd = " assignment prefix
# so Python can eval() the dict literal directly.
# The key for the title list is 'track'; 'title' holds the disc title string.
lines = src.splitlines()
dict_lines = []
in_dict = False
for line in lines:
    if re.match(r'^\w+\s*=\s*\{', line):
        in_dict = True
    if in_dict:
        dict_lines.append(line)
src = '\n'.join(dict_lines)
src = re.sub(r'^\s*\w+\s*=\s*', '', src, count=1).strip()

try:
    data = eval(src)    # safe: our own lsdvd output on a local file
    # 'track' holds the list of titles; 'title' is the disc title string.
    # eval() succeeding does not mean the result has the shape expected:
    # anything starting "= {" parses, including a set literal, and calling
    # .get() on that raised outside this guard. The traceback then reached the
    # console and the non-zero exit took the whole extraction with it -- the
    # run ended with no output at all, and said nothing about why.
    tracks = data.get("track", [])
    if not isinstance(tracks, list):
        tracks = [tracks]   # single-title disc: lsdvd emits a dict, not a list
except Exception:
    print("0")          # signal parse failure; caller checks for 0
    sys.exit(0)

print(len(tracks))      # line 1: total title count
for i, t in enumerate(tracks, 1):
    try:
        chapters = t.get("chapter", [])
        if not isinstance(chapters, list):
            chapters = [chapters]
        chaps  = len(chapters)
        length = float(t.get("length", 0.0))
        h      = int(length // 3600)
        m      = int((length % 3600) // 60)
        s      = length % 60
        print(f"{i}\t{h:02d}:{m:02d}:{s:05.2f}\t{chaps}")
    except Exception:
        # One title's malformed data should not silently drop every
        # title after it -- still print one row, so the count of detail
        # lines matches the total printed above, with an obviously
        # unusable duration the caller's "longest title" comparison will
        # never pick over a real one.
        print(f"{i}\t00:00:00.00\t?")
PYEOF
        ) || true
        # `|| true` for the same reason the helper prints "0" on failure: an
        # unguarded assignment adopts the helper's exit status, and under this
        # script's set -e that ends the run. A title listing that cannot be
        # produced is a known-unknown the code below already handles.

        NUM_TITLES=$(echo "$TITLE_INFO" | head -1)

        # NUM_TITLES should always be a plain integer (the Python helper
        # above already signals its own parse failures by printing "0").
        # Guard against anything else too -- e.g. an uncaught exception
        # in that helper printing a traceback instead of a clean number,
        # which would otherwise make the arithmetic comparison below
        # fatal under set -u/set -e rather than a handled "unknown" case
        # like an ordinary parse failure already is.
        if ! [[ "$NUM_TITLES" =~ ^[0-9]+$ ]]; then
            NUM_TITLES=0
        fi

        if [[ "$NUM_TITLES" -eq 0 ]]; then
            echo "  [WARN] lsdvd's output could not be parsed; title count unknown."
            echo "         Raw output saved for inspection: $(basename "$CHAPTER_PY")"
        else
            echo "  lsdvd: $NUM_TITLES title(s) found on disc."

            if [[ $NUM_TITLES -gt 1 ]]; then
                echo ""
                echo "  +-------------------------------------------------------------------+"
                echo "  |  WARNING: This disc contains multiple titles.                     |"
                echo "  |  A separate OGM chapter file will be produced for each title.     |"
                echo "  |  Verify which title(s) correspond to the content you extracted.   |"
                echo "  |  Use dvd_add_chapters.sh --title N to select the correct one.     |"
                echo "  +-------------------------------------------------------------------+"
                echo ""

                # Identify the longest title -- almost always the main content.
                LONGEST_TITLE=$(echo "$TITLE_INFO" | tail -n +2 \
                    | awk -F'\t' 'BEGIN{max=0; lt=0}
                        { split($2,a,":"); secs=a[1]*3600+a[2]*60+a[3];
                          if(secs>max){max=secs; lt=$1} }
                        END{print lt}')

                echo "  Title   Duration     Chapters  Note"
                echo "  ------  -----------  --------  ----"
                echo "$TITLE_INFO" | tail -n +2 \
                    | while IFS=$'\t' read -r tnum dur chaps; do
                        note=""
                        [[ "$tnum" == "$LONGEST_TITLE" ]] && note="<-- longest (likely main content)"
                        printf "  %-6s  %-11s  %-8s  %s\n" "$tnum" "$dur" "$chaps" "$note"
                    done
                echo ""
            fi

            # Warn when title 1 is very short (< 2 min) -- a common DVD layout
            # puts a brief intro or menu as title 1 with the main content later.
            if [[ $NUM_TITLES -gt 1 ]]; then
                TITLE1_DUR=$(echo "$TITLE_INFO" | awk -F'\t' 'NR==2{print $2}')
                TITLE1_SECS=$(echo "$TITLE1_DUR" | awk -F':' '{printf "%d", $1*3600+$2*60+$3}')
                if [[ "$TITLE1_SECS" -lt 120 ]]; then
                    echo "  [WARN] Title 1 is only ${TITLE1_DUR} -- likely a short intro or menu."
                    echo "         The main content is probably a higher-numbered title."
                    echo "         Use the chapter file for that title when adding chapters"
                    echo "         to your intended output."
                    echo ""
                fi
            fi

            # --------------------------------------------------------------
            # Audio language reporting (only shown when a title has more
            # than one audio stream -- the common single-track case needs
            # no callout). Reuses the same lsdvd dict already captured
            # above; no extra disc read.
            #
            # IMPORTANT: lsdvd's 'streamid' (0x80/0x81/...) identifies the
            # language reliably, but it is NOT always the same as ffmpeg's
            # 0:a:N selection index. ffmpeg numbers audio streams in the
            # order it finds them in the file (packet order); lsdvd's
            # streamid reflects the DVD's substream ID, which on some
            # discs is assigned in a different order than the packets
            # actually appear in the VOBs. The two orderings usually
            # match, but have been observed to disagree on real discs.
            # So: report the language/streamid mapping here (reliable),
            # but tell the user to do the final ffmpeg index confirmation
            # themselves with `ffmpeg -i` on the extracted .mpg, which
            # shows the true 0:a:N order directly.
            # --------------------------------------------------------------
            AUDIO_INFO=$(python3 - "$CHAPTER_PY" <<'PYEOF'
import sys, re

try:
    with open(sys.argv[1]) as f:
        src = f.read()

    lines = src.splitlines()
    dict_lines = []
    in_dict = False
    for line in lines:
        if re.match(r'^\w+\s*=\s*\{', line):
            in_dict = True
        if in_dict:
            dict_lines.append(line)
    src = '\n'.join(dict_lines)
    src = re.sub(r'^\s*\w+\s*=\s*', '', src, count=1).strip()

    data = eval(src)    # safe: our own lsdvd output on a local file

    tracks = data.get("track", [])
    if not isinstance(tracks, list):
        tracks = [tracks]

    for i, t in enumerate(tracks, 1):
        audio = t.get("audio", [])
        if not isinstance(audio, list):
            audio = [audio]
        if len(audio) < 2:
            continue   # single (or no) audio stream -- nothing to flag
        for a in audio:
            print(
                f"{i}\t{a.get('ix', '?')}\t{a.get('langcode', '??')}\t"
                f"{a.get('language', 'unknown')}\t{a.get('streamid', '0x??')}"
            )
except Exception:
    # Any failure here (missing file, malformed dict, unexpected field
    # shape) -- print nothing rather than letting a traceback reach the
    # calling shell, where every consumer expects either empty output or
    # clean tab-separated rows.
    pass
PYEOF
            )

            if [[ -n "$AUDIO_INFO" ]]; then
                echo "  Multiple audio streams found (per lsdvd; matched to the actual"
                echo "  extracted 0:a:N order further below, once the title set"
                echo "  selected above has been extracted):"
                echo ""
                echo "  Title  lsdvd#  Lang  Language    StreamID"
                echo "  -----  ------  ----  ----------  --------"
                echo "$AUDIO_INFO" | while IFS=$'\t' read -r tnum aix lcode lname sid; do
                    printf "  %-5s  %-6s  %-4s  %-10s  %s\n" "$tnum" "$aix" "$lcode" "$lname" "$sid"
                done
                echo ""
            fi
        fi

    else
        echo "  [WARN] lsdvd could not read disc structure; title count unknown."
        rm -f "$CHAPTER_PY"
    fi
else
    echo "  [--] lsdvd not available; title count unknown."
fi

# --------------------------------------------------------------------------
# Step 2 -- dvdxchap: extract one OGM file per title
#
# If lsdvd did not determine a title count, attempt title 1 only.
# dvdxchap exits non-zero for invalid title numbers, so the loop is safe.
# --------------------------------------------------------------------------
if [[ $HAVE_DVDXCHAP -eq 1 ]]; then
    if [[ $NUM_TITLES -gt 0 ]]; then
        TITLE_RANGE=$(seq 1 "$NUM_TITLES")
    else
        # lsdvd unavailable or failed -- try title 1 only.
        TITLE_RANGE="1"
    fi

    for T in $TITLE_RANGE; do
        OGM_FILE="${CHAPTER_STEM}_title_$(printf '%02d' "$T")_chapters.txt"
        if dvdxchap -t "$T" "$DVD_MOUNT" > "$OGM_FILE" 2>/dev/null \
                && [[ -s "$OGM_FILE" ]]; then
            NUM_CHAP=$(grep -c '^CHAPTER[0-9]*=' "$OGM_FILE" 2>/dev/null || echo 0)

            # Replace generic "Chapter NN" names with human-readable cumulative
            # timestamps (e.g. "00:02:43") so the chapter list is useful when
            # scrubbing in a media player.  The timestamp IS the chapter marker
            # position, making it the most informative name available since DVDs
            # do not store chapter title strings.
            python3 - "$OGM_FILE" << 'INNERPY'
import sys, re

path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()

out = []
for line in lines:
    # Timestamp lines: CHAPTER01=HH:MM:SS.mmm  -- keep as-is
    if re.match(r'CHAPTER\d+=', line):
        out.append(line)
    # Name lines: replace "Chapter NN" with the timestamp from the preceding line
    elif re.match(r'CHAPTER\d+NAME=', line):
        # Find the timestamp from the most recent timestamp line
        ts_line = next((l for l in reversed(out) if re.match(r'CHAPTER\d+=', l)), None)
        if ts_line:
            ts = ts_line.split('=', 1)[1].strip()
            # Trim to HH:MM:SS (drop sub-second fraction for readability)
            ts_short = ts[:8]
            num = re.match(r'CHAPTER(\d+)NAME=', line).group(1)
            out.append(f'CHAPTER{num}NAME={ts_short}\n')
        else:
            out.append(line)
    else:
        out.append(line)

with open(path, 'w') as f:
    f.writelines(out)
INNERPY

            echo "  [OK] Title $T: $NUM_CHAP chapter(s) -> $(basename "$OGM_FILE")"
            CHAPTERS_OK=1
        else
            echo "  [--] Title $T: no chapters found (skipped)."
            rm -f "$OGM_FILE"
        fi
    done

    if [[ $CHAPTERS_OK -eq 0 ]]; then
        echo ""
        echo "  [WARN] dvdxchap produced no chapter files."
        echo "         The disc may have no chapter marks, or the title number differs."
        if [[ -f "$CHAPTER_PY" ]]; then
            echo "         Inspect disc structure: cat $(basename "$CHAPTER_PY")"
        fi
    fi
else
    echo "  [--] dvdxchap not available; no OGM chapter files produced."
fi

echo ""

# ==============================================================================
# VOB concatenation
#
# VOB files are already valid MPEG-2 Program Stream with AC-3 in private stream
# packets -- a plain byte concatenation is all that is needed.  ffmpeg is not
# used here because:
#
#   - The title-set selection above guarantees all VOBs come from one VTS_NN
#     set, so there are no phantom streams from mixed title sets.
#   - The _0.VOB menu file is excluded by the [1-9]*.VOB glob, so there is no
#     stream-layout mismatch at the start of the stream.
#   - ffmpeg's default .mpg muxer writes MPEG-1 PS, which does not support
#     AC-3 audio, causing players to fail to decode audio.  Avoiding ffmpeg
#     avoids that muxer confusion entirely.
#
# The result is byte-identical to the source VOB content.
# ==============================================================================
echo "--- Extracting video ---"
TIMESTAMPS_REPAIRED=0
AUDIO_TIMING="$SCRIPT_DIR/dvd_audio_timing.py"
[[ -r "$AUDIO_TIMING" ]] || { echo "[ERROR] Missing helper: $AUDIO_TIMING" >&2; exit 1; }
command -v python3 >/dev/null || { echo "[ERROR] Required tool not found: python3" >&2; exit 1; }
FINAL_OUTPUT_FILE="$OUTPUT_FILE"
EXTRACTION_STAGE=$(mktemp -d "${OUTPUT_DIR}/.dvd_extract_work.XXXXXX")
OUTPUT_FILE="$EXTRACTION_STAGE/extracted.mpg"
if [[ -n "$VIRTUAL_TITLE_NUM" ]]; then
    echo "  Following logical title ${VIRTUAL_TITLE_NUM}'s IFO cell chain."
    echo "  Unreferenced titles/cells in VTS_${SELECTED_VTS} will not be appended."
    echo ""
    rm -f -- "$OUTPUT_FILE"
    if ! mplayer -noconfig all -really-quiet -nocache \
        -dvd-device "$DVD_MOUNT" \
        -dumpstream -dumpfile "$OUTPUT_FILE" \
        "dvd://${VIRTUAL_TITLE_NUM}"; then
        echo "[ERROR] mplayer failed to extract logical title ${VIRTUAL_TITLE_NUM}." >&2
        rm -f -- "$OUTPUT_FILE"
        exit 1
    fi
    if [[ ! -s "$OUTPUT_FILE" ]]; then
        echo "[ERROR] Logical-title extraction produced an empty file." >&2
        rm -f -- "$OUTPUT_FILE"
        exit 1
    fi

    # Rebuild the dumped title's MPEG-PS index/timestamps in place. This is a
    # lossless stream remux (MPEG-2 video and DVD audio copied unchanged), and
    # validates reported duration against the complete video packet count.
    if [[ ! -x "$SCRIPT_DIR/dvd_repair_timestamps.sh" ]]; then
        echo "[ERROR] Required sibling script is missing or not executable:" >&2
        echo "        $SCRIPT_DIR/dvd_repair_timestamps.sh" >&2
        exit 1
    fi
    if (( ALLOW_ANOMALIES == 0 )); then
        "$SCRIPT_DIR/dvd_repair_timestamps.sh" "$OUTPUT_FILE"
        TIMESTAMPS_REPAIRED=1
    fi

    _virtual_actual_duration=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$OUTPUT_FILE" 2>/dev/null || echo 0)
    _virtual_duration_diff=$(awk -v a="${_virtual_actual_duration:-0}" \
        -v e="$VIRTUAL_TITLE_DURATION" 'BEGIN {d=a-e; if(d<0)d=-d; printf "%.3f",d}')
    echo "  Logical-title duration check: expected ${VIRTUAL_TITLE_DURATION}s," \
         "got ${_virtual_actual_duration}s (difference ${_virtual_duration_diff}s)."
    if awk -v d="$_virtual_duration_diff" 'BEGIN {exit !(d>15)}'; then
        echo "  [WARN] Extracted duration differs from lsdvd by more than 15 seconds." >&2
        echo "         The disc may have malformed/unfinalized IFO metadata; inspect" >&2
        echo "         the result before continuing." >&2
    fi
else
    echo "  Input VOBs:"
    for vob in "${VOBS[@]}"; do
        echo "    $(basename "$vob")"
    done
    echo ""
    cat "${VOBS[@]}" > "$OUTPUT_FILE"
fi

if (( ALLOW_ANOMALIES == 0 )); then
# Only reviewed packet fingerprints are eligible for a coded-video bit repair.
# Other discs return immediately without a scan or modification.
python3 "$SCRIPT_DIR/dvd_video_bit_repair.py" "$OUTPUT_FILE" \
    --source-name "$ISO_STEM" --output "$EXTRACTION_STAGE/video_fixed.mpg" \
    --report "$EXTRACTION_STAGE/video_bit_repair.json"
if [[ -f "$EXTRACTION_STAGE/video_bit_repair.json" ]]; then
    mv -f -- "$EXTRACTION_STAGE/video_fixed.mpg" "$OUTPUT_FILE"
fi

# A replayed trim can end before unwanted appended recordings. Limit only
# when the complete first timestamp reset is safely beyond the requested span.
if [[ -n "$NEEDED_THROUGH" && "$TIMESTAMPS_REPAIRED" == 0 ]]; then
    python3 "$SCRIPT_DIR/dvd_extraction_scope.py" "$OUTPUT_FILE" \
        --needed-through "$NEEDED_THROUGH" --output "$EXTRACTION_STAGE/prefix.mpg" \
        --report "$EXTRACTION_STAGE/extraction_scope.json"
    if [[ -f "$EXTRACTION_STAGE/extraction_scope.json" ]]; then
        mv -f -- "$EXTRACTION_STAGE/prefix.mpg" "$OUTPUT_FILE"
    fi
fi

# A plain concatenation can cross a DVD title/cell boundary whose timestamps
# restart near zero. Detect that condition in the completed stream and repair
# the MPG once, in place, before it is exposed to players or comparison tools.
# dvd_repair_timestamps.sh uses a temporary file only for atomic replacement;
# it does not retain a second copy.
if (( TIMESTAMPS_REPAIRED == 0 )); then
    _pts_reset=$(ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time -of default=nw=1:nk=1 "$OUTPUT_FILE" 2>/dev/null | \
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
    if [[ -n "$_pts_reset" ]]; then
        echo ""
        echo "  Timestamp reset detected: $_pts_reset"
        echo "  Repairing extracted MPG timestamps (stream copy first; verified boundary fallback if needed)..."
        if [[ ! -x "$SCRIPT_DIR/dvd_repair_timestamps.sh" ]]; then
            echo "[ERROR] Required sibling script is missing or not executable:" >&2
            echo "        $SCRIPT_DIR/dvd_repair_timestamps.sh" >&2
            exit 1
        fi
        "$SCRIPT_DIR/dvd_repair_timestamps.sh" "$OUTPUT_FILE"
    else
        echo "  Video timestamp reset check: OK"
    fi
fi

else
    echo "[WARN] --allow-anomalies: retaining raw extracted packets; automatic repairs bypassed." >&2
fi

# Audio continuity is independent of video timestamp resets and decode success.
# Publish only after all audio streams have passed the complete packet scan.
if ! python3 "$AUDIO_TIMING" check "$OUTPUT_FILE" --report "$EXTRACTION_STAGE/audio_timing.json"; then
    (( ALLOW_ANOMALIES == 1 )) || exit 1
    echo "[WARN] Audio timing validation failed; retaining UNVERIFIED output by request." >&2
fi
chmod 0644 "$OUTPUT_FILE"
mv -- "$OUTPUT_FILE" "$FINAL_OUTPUT_FILE"
OUTPUT_FILE="$FINAL_OUTPUT_FILE"
mkdir -p "${OUTPUT_FILE%.*}.annotations"
if [[ -f "$EXTRACTION_STAGE/audio_timing.json" ]]; then
    cp "$EXTRACTION_STAGE/audio_timing.json" "${OUTPUT_FILE%.*}.annotations/audio_timing.json"
fi
if (( ALLOW_ANOMALIES == 1 )); then
    printf '%s\n' '{"status":"unverified","override":"--allow-anomalies","automatic_repairs":false,"warning":"Raw DVD packets retained; audio/video timing and completeness are not guaranteed."}' > "${OUTPUT_FILE%.*}.annotations/anomaly_override.json"
    echo "[WARN] Output is UNVERIFIED; see annotations/anomaly_override.json." >&2
fi
if [[ -f "$EXTRACTION_STAGE/video_bit_repair.json" ]]; then
    cp "$EXTRACTION_STAGE/video_bit_repair.json" "${OUTPUT_FILE%.*}.annotations/video_bit_repair.json"
fi
if [[ -f "$EXTRACTION_STAGE/extraction_scope.json" ]]; then
    cp "$EXTRACTION_STAGE/extraction_scope.json" "${OUTPUT_FILE%.*}.annotations/extraction_scope.json"
fi
if [[ -f "$EXTRACTION_STAGE/extracted.annotations/audio_boundary_repair.json" ]]; then
    cp "$EXTRACTION_STAGE/extracted.annotations/audio_boundary_repair.json" \
        "${OUTPUT_FILE%.*}.annotations/audio_boundary_repair.json"
fi

# Stamp the extracted .mpg with the newest source VOB's mtime rather than
# leaving it at extraction time. All VOBs in a VTS are normally written
# together, but ISOs assembled/re-copied by third-party tools can carry
# slightly different per-file mtimes, so take the max rather than assuming
# the first or last VOB in the array is representative.
_newest_vob_mtime=""
for vob in "${VOBS[@]}"; do
    _vob_mtime=$(stat -c %Y "$vob")
    if [[ -z "$_newest_vob_mtime" || "$_vob_mtime" -gt "$_newest_vob_mtime" ]]; then
        _newest_vob_mtime="$_vob_mtime"
    fi
done
touch -d "@${_newest_vob_mtime}" "$OUTPUT_FILE"

echo ""
echo "  Extracted: $(basename "$OUTPUT_FILE") ($(du -h "$OUTPUT_FILE" | cut -f1))"

# ==============================================================================
# Chapter timestamp offset calculation, and pruning to the selected title set
#
# dvdxchap timestamps come from the IFO metadata which describes chapter
# positions relative to the DVD title's logical start.  However, the raw VOB
# concatenation captures the full VTS content including any pre-roll frames
# before the title's logical start, making the extracted MPG slightly longer
# than what the IFO reports.
#
# The offset is:
#   extracted_duration - lsdvd_title_duration
#
# This value must be added to all chapter timestamps in dvd_transcode.sh so
# that chapters align with the actual video content in the encoded output.
# It is written as a metadata comment at the top of each OGM chapter file:
#   # CHAPTER_PTS_OFFSET=<seconds>
#
# dvd_transcode.sh reads this comment and applies the offset automatically.
#
# Pruning: when the disc has more than one title set, dvdxchap (above) has
# no way to target a specific VTS -- only a DVD-Video title number -- so it
# always produces one OGM file per title on the whole disc, not just the
# title set actually selected and extracted. Rather than work out the
# title-to-titleset correspondence from disc structure (lsdvd does not
# expose it; getting it right in general would need a separate dependency),
# this loop already computes, per title, how close that title's lsdvd
# duration is to the actual extracted MPG's duration -- the one DVD-Video
# title whose content was just concatenated into $OUTPUT_FILE is the one
# whose duration will be closest to MPG_DURATION (typically within a few
# seconds, for pre-roll; an unrelated title's duration is generally off by
# much more). The closest match is kept; OGM files for every other title
# are deleted, so only the chapter file for the title actually extracted
# remains. With only one title on the disc, there is nothing to prune.
# ==============================================================================
if [[ -f "$CHAPTER_PY" ]]; then

    # Probe the actual extracted MPG duration
    MPG_DURATION=$(ffprobe -v error \
        -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 \
        "$OUTPUT_FILE" 2>/dev/null || echo "0")

    if [[ -n "$MPG_DURATION" && "$MPG_DURATION" != "0" ]]; then
        # Process each OGM chapter file individually, matching its title number
        # to the lsdvd data to get the correct per-title duration.
        # offset = MPG_duration - lsdvd_title_duration
        # A positive offset means the MPG contains pre-roll before the title
        # logical start; chapter timestamps need to be shifted forward by this.
        mapfile -t OGM_CHAPTER_FILES < <(
            ls "${CHAPTER_STEM}_title_"*"_chapters.txt" 2>/dev/null || true
        )

        TITLE_DIFFS=()   # "tnum:ogm_path:abs_diff" per title, filled below

        for ogm in "${OGM_CHAPTER_FILES[@]}"; do
            TNUM=$(basename "$ogm" | grep -oP 'title_\K[0-9]+' | sed 's/^0*//')
            [[ -z "$TNUM" ]] && continue

            LSDVD_TITLE_DUR=$(python3 - "$CHAPTER_PY" "$TNUM" << 'PYEOF'
import sys, re

# Parse the lsdvd Python dict literal, stripping the leading "lsdvd = "
# assignment and any libdvdread diagnostic lines before it.
try:
    with open(sys.argv[1]) as f:
        src = f.read()
    tnum = int(sys.argv[2])
    lines = src.splitlines()
    dict_lines = []; in_dict = False
    for line in lines:
        if re.match(r'^\w+\s*=\s*\{', line): in_dict = True
        if in_dict: dict_lines.append(line)
    src = '\n'.join(dict_lines)
    src = re.sub(r'^\s*\w+\s*=\s*', '', src, count=1).strip()
    data = eval(src)   # safe: our own lsdvd output on a local file

    # Find the title matching tnum by its 1-based ix field and return its duration.
    tracks = data.get("track", [])
    if not isinstance(tracks, list): tracks = [tracks]
    for t in tracks:
        if int(t.get("ix", 0)) == tnum:
            print(f"{float(t.get('length', 0.0)):.6f}"); sys.exit(0)
    print("0")
except Exception:
    # Any failure here (missing file, malformed dict, unexpected field
    # shape) -- print a plain "0" rather than letting a traceback reach
    # the calling shell, where it would corrupt the awk arithmetic this
    # value feeds into further down.
    print("0")
PYEOF
            )

            CHAPTER_OFFSET=$(awk -v mpg="$MPG_DURATION" -v lsdvd_dur="$LSDVD_TITLE_DUR" 'BEGIN {
                diff = mpg - lsdvd_dur
                if (diff < 0) diff = 0
                printf "%.6f", diff
            }')

            TMPOGM=$(mktemp)
            echo "# CHAPTER_PTS_OFFSET=${CHAPTER_OFFSET}" > "$TMPOGM"
            # Filter libdvdread diagnostic lines from the OGM content
            grep -v '^libdvdread:' "$ogm" >> "$TMPOGM"
            # mktemp made the replacement 0600. This rewrites a chapter file
            # that already exists and is already readable, so it must not
            # quietly downgrade it -- carry the target's own mode across.
            chmod --reference="$ogm" "$TMPOGM" 2>/dev/null || chmod 0644 -- "$TMPOGM"
            mv "$TMPOGM" "$ogm"

            if awk -v offset="$CHAPTER_OFFSET" 'BEGIN { exit (offset > 0.01) ? 0 : 1 }'; then
                echo "  [INFO] Title $TNUM chapter PTS offset: ${CHAPTER_OFFSET}s" \
                     "(MPG ${MPG_DURATION}s vs lsdvd title ${LSDVD_TITLE_DUR}s)"
            fi

            # Record this title's duration distance from the extracted
            # MPG -- abs(MPG_DURATION - LSDVD_TITLE_DUR), unclamped
            # (unlike CHAPTER_OFFSET above, where a negative diff is
            # floored at 0). The title actually contained in the
            # extracted VTS should have the smallest such distance,
            # typically a fraction of a second (pre-roll); evaluated
            # for all titles after the loop, once every distance is
            # known, rather than incrementally.
            ABS_DIFF=$(awk -v mpg="$MPG_DURATION" -v lsdvd_dur="$LSDVD_TITLE_DUR" 'BEGIN {
                d = mpg - lsdvd_dur
                if (d < 0) d = -d
                printf "%.6f", d
            }')
            TITLE_DIFFS+=("$(printf '%s\t%s\t%s' "$TNUM" "$ogm" "$ABS_DIFF")")
        done

        # Prune: when more than one OGM file was produced, only the
        # best-matching title's file is for the title set actually
        # extracted; the rest belong to other title sets on the disc and
        # are removed so they cannot be mistaken for the right one.
        if [[ ${#OGM_CHAPTER_FILES[@]} -gt 1 && ${#TITLE_DIFFS[@]} -gt 0 ]]; then
            # Find the smallest duration distance, and every title within
            # TIE_MARGIN seconds of it -- the same sub-second scale as the
            # pre-roll noise this offset mechanism already accounts for.
            # An unrelated title's duration is normally off by whole
            # seconds or more, so anything this close to the best match
            # cannot be confidently told apart from it by duration alone.
            TIE_MARGIN=0.1
            mapfile -t TIE_GROUP < <(
                python3 -c "
import sys
# argv[1] is the margin; the title records follow it.
margin = float(sys.argv[1])
entries = []
for item in sys.argv[2:]:
    tnum, ogm, diff = item.split('\t')
    entries.append((tnum, ogm, float(diff)))
best = min(d for _, _, d in entries)
for tnum, ogm, d in entries:
    if d <= best + margin:
        print(f'{tnum}\t{ogm}\t{d:.6f}')
" "$TIE_MARGIN" "${TITLE_DIFFS[@]}"
            )

            echo ""
            if [[ ${#TIE_GROUP[@]} -eq 1 ]]; then
                IFS=$'\t' read -r KEEP_TNUM KEEP_OGM KEEP_DIFF <<< "${TIE_GROUP[0]}"
                echo "  [INFO] Disc has multiple titles; keeping the chapter file for" \
                     "title $KEEP_TNUM (closest duration match to the extracted MPG," \
                     "${KEEP_DIFF}s difference) and removing the others."

                # On most discs, DVD-Video title number and VTS number line
                # up 1:1 (title N lives in VTS_N). That is not guaranteed --
                # a single VTS can contain more than one title -- so flag
                # it whenever the matched title number does not equal the
                # selected VTS number, since that is exactly the case where
                # assuming title N == VTS N would have picked the wrong
                # chapter file.
                _selected_vts_num=$((10#$SELECTED_VTS))
                if [[ "$KEEP_TNUM" != "$_selected_vts_num" ]]; then
                    echo ""
                    echo "  *** NOTE: title number does not match title set number ***"
                    echo "      Selected title set: VTS_${SELECTED_VTS}   Matched (kept) title: ${KEEP_TNUM}"
                    echo "      This is normal on some discs -- a title set can contain more than"
                    echo "      one title. The chapter file kept was still selected correctly, by"
                    echo "      matching duration against the extracted video, not by assuming the"
                    echo "      title and title set numbers are the same."
                fi

                for ogm in "${OGM_CHAPTER_FILES[@]}"; do
                    [[ "$ogm" != "$KEEP_OGM" ]] && rm -f "$ogm"
                done
            else
                # Genuine ambiguity: more than one title's duration matches
                # the extracted MPG too closely to tell apart. Keep every
                # tied candidate rather than guess, and remove only the
                # titles that are clearly unrelated (outside the tie
                # margin). Matching durations do not guarantee matching
                # chapter timestamps -- these are typically two separately
                # authored chapter tracks for the same program (e.g. one
                # per language/title-set), and their chapter boundaries
                # can differ by more than a trivial rounding amount even
                # when overall duration matches to the millisecond. The
                # actual per-chapter timestamp spread is computed and
                # reported below rather than just told apart.
                echo "  *** Multiple titles match the extracted video's duration too" \
                     "closely to tell apart: ***"
                KEEP_OGMS=()
                KEEP_TNUM=""
                _selected_vts_num=$((10#$SELECTED_VTS))
                for entry in "${TIE_GROUP[@]}"; do
                    IFS=$'\t' read -r tnum ogm diff <<< "$entry"
                    nchap=$(grep -c '^CHAPTER[0-9]*=' "$ogm" 2>/dev/null || echo 0)
                    echo "      Title $tnum -- ${diff}s diff, $nchap chapter(s) -- $(basename "$ogm")"
                    KEEP_OGMS+=("$ogm")
                    # Prefer whichever tied title's number matches the
                    # selected title set, as the more relevant reference
                    # for audio-language matching below -- e.g. if titles
                    # 1 and 2 are tied and VTS_02 was selected, title 2's
                    # language list is the one that actually applies, not
                    # whichever title happened to sort first.
                    if [[ "$tnum" == "$_selected_vts_num" ]]; then
                        KEEP_TNUM="$tnum"
                    elif [[ -z "$KEEP_TNUM" ]]; then
                        KEEP_TNUM="$tnum"
                    fi
                done
                echo "      All of the above were kept; every other title's chapter file"
                echo "      was removed as clearly unrelated."

                # Compare chapter timestamps pairwise across the kept
                # files, when there are exactly two (the common case for
                # this tie) and their chapter counts match -- otherwise
                # a direct per-chapter comparison is not meaningful.
                if [[ ${#KEEP_OGMS[@]} -eq 2 ]]; then
                    NCHAP_0=$(grep -c '^CHAPTER[0-9]*=' "${KEEP_OGMS[0]}" 2>/dev/null || echo 0)
                    NCHAP_1=$(grep -c '^CHAPTER[0-9]*=' "${KEEP_OGMS[1]}" 2>/dev/null || echo 0)
                    if [[ "$NCHAP_0" -eq "$NCHAP_1" ]]; then
                        MAX_TS_INFO=$(python3 -c "
import re, sys

def read_timestamps(path):
    out = {}
    with open(path) as f:
        for line in f:
            m = re.match(r'CHAPTER(\d+)=(\d+):(\d+):(\d+\.\d+)', line)
            if m:
                n, h, mi, s = m.groups()
                out[int(n)] = (int(h), int(mi), float(s))
    return out

def to_seconds(hms):
    h, mi, s = hms
    return h * 3600 + mi * 60 + s

def fmt(hms):
    h, mi, s = hms
    return f'{h:02d}:{mi:02d}:{s:06.3f}'

a = read_timestamps(sys.argv[1])
b = read_timestamps(sys.argv[2])
common = set(a) & set(b)
if not common:
    print('0.000\t0\t-\t-')
else:
    n, delta = max(
        ((n, abs(to_seconds(a[n]) - to_seconds(b[n]))) for n in common),
        key=lambda pair: pair[1],
    )
    print(f'{delta:.3f}\t{n}\t{fmt(a[n])}\t{fmt(b[n])}')
" "${KEEP_OGMS[0]}" "${KEEP_OGMS[1]}")
                        IFS=$'\t' read -r MAX_TS_DELTA MAX_TS_CHAPTER MAX_TS_A MAX_TS_B <<< "$MAX_TS_INFO"
                        echo "      Chapter counts match ($NCHAP_0 each); largest single chapter"
                        echo "      timestamp difference between the two files: ${MAX_TS_DELTA}s," \
                             "at chapter $MAX_TS_CHAPTER"
                        echo "      ($(basename "${KEEP_OGMS[0]}"): $MAX_TS_A" \
                             " vs $(basename "${KEEP_OGMS[1]}"): $MAX_TS_B)"
                        if awk -v delta="$MAX_TS_DELTA" 'BEGIN { exit (delta > 0.5) ? 0 : 1 }'; then
                            echo "      That is large enough to matter -- these are not simply two"
                            echo "      copies of the same chapter track. Check chapter $MAX_TS_CHAPTER" \
                                 "against the video itself"
                            echo "      (or compare with: diff" \
                                 "$(basename "${KEEP_OGMS[0]}") $(basename "${KEEP_OGMS[1]}"))"
                            echo "      and keep whichever file's marks land where you expect."
                        else
                            echo "      That is small enough (sub-second) that either file should"
                            echo "      place chapters acceptably close to the same points."
                        fi
                    else
                        echo "      Chapter counts differ ($NCHAP_0 vs $NCHAP_1) -- these are not"
                        echo "      simply two copies of the same chapter track. Check the disc"
                        echo "      (e.g. dvd_add_chapters.sh --title N, or play each title in a"
                        echo "      player) to confirm which is correct before using either."
                    fi
                else
                    echo "      Compare chapter counts and timestamps between the files above,"
                    echo "      or check the disc directly, to decide which is correct."
                fi

                for ogm in "${OGM_CHAPTER_FILES[@]}"; do
                    _keep=0
                    for keep in "${KEEP_OGMS[@]}"; do
                        [[ "$ogm" == "$keep" ]] && _keep=1 && break
                    done
                    [[ "$_keep" -eq 0 ]] && rm -f "$ogm"
                done
            fi
        fi
    fi
fi

# ==============================================================================
# Drop a recorder's fixed-interval chapter grid
#
# A DVD recorder marks chapters at a fixed interval (often every five
# minutes) whatever was recorded; authored chapters follow the content.
# A set is a grid when every interval between its marks, apart from a
# shorter first one, is the same whole number of minutes within 0.75 s,
# the drift authored NTSC points show from landing on legal GOP boundaries.
# The first interval may be shorter because a recorder's counter can run on
# across a title boundary. dvd_provenance_audit.py calls the five-minute
# case auto-5min by the same measure. Two marks show no pattern and are kept.
# ==============================================================================
GRID_NOTES=()
mapfile -t OGM_CHAPTER_FILES < <(
    ls "${CHAPTER_STEM}_title_"*"_chapters.txt" 2>/dev/null || true
)
for ogm in "${OGM_CHAPTER_FILES[@]}"; do
    GRID_MINUTES=$(python3 - "$ogm" <<'PYEOF'
import re
import statistics
import sys

times = []
with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
    for line in handle:
        mark = re.match(r"CHAPTER\d+=(\d+):(\d+):(\d+(?:\.\d+)?)\s*$", line)
        if mark:
            hours, minutes, seconds = mark.groups()
            times.append(int(hours) * 3600 + int(minutes) * 60 + float(seconds))
gaps = [later - earlier for earlier, later in zip(times, times[1:])]
if len(gaps) >= 2:
    step = statistics.median(gaps[1:])
    whole = round(step / 60)
    if (whole >= 1 and abs(step - whole * 60) <= 0.75
            and all(abs(gap - step) <= 0.75 for gap in gaps[1:])
            and gaps[0] <= step + 0.75):
        print(whole)
PYEOF
    )
    if [[ -n "$GRID_MINUTES" ]]; then
        GRID_NOTES+=("$(basename "$ogm"): marks every ${GRID_MINUTES} min, the recorder's automatic grid")
        echo "  [INFO] $(basename "$ogm"): chapter marks every ${GRID_MINUTES} min are a recorder's" \
             "automatic grid, not authored chapters; dropped."
        rm -f -- "$ogm"
    fi
done

# ==============================================================================
# Audio stream resolution (only when more than one audio stream was found)
#
# AUDIO_INFO (gathered before extraction, from lsdvd) gives each audio
# stream's language and DVD substream ID (StreamID, e.g. 0x80) -- reliable
# for language, but StreamID order does not always match ffmpeg's own
# 0:a:N selection order, which follows packet order in the VOB and can
# differ from the substream ID's own numeric order on some discs.
#
# Now that $OUTPUT_FILE actually exists, ffmpeg -i can be run on it
# directly to read the true 0:a:N order, rather than asking the user to
# run that command themselves and work out the mapping by hand. Each
# audio line ffmpeg prints includes its substream ID in brackets (e.g.
# "Stream #0:3[0x80]: Audio: ..."); position among audio-only lines
# (0-indexed) is the 0:a:N value dvd_transcode.sh's --audio-stream expects.
# ==============================================================================
if [[ -n "${AUDIO_INFO:-}" ]]; then
    # Reference title for the language list: the one selected during
    # pruning above if chapters were extracted (KEEP_TNUM), otherwise
    # the lowest title number AUDIO_INFO has data for.
    REF_TNUM="${KEEP_TNUM:-}"
    if [[ -z "$REF_TNUM" ]]; then
        REF_TNUM=$(echo "$AUDIO_INFO" | head -1 | cut -f1)
    fi

    _ffmpeg_probe_log=$(mktemp)
    set +e
    timeout -s KILL 10 ffmpeg -i "$OUTPUT_FILE" < /dev/null > "$_ffmpeg_probe_log" 2>&1
    _probe_exit=$?
    set -e
    mapfile -t FFMPEG_AUDIO_LINES < <(
        grep -oP 'Stream #0:\d+\[0x[0-9a-fA-F]+\]: Audio:.*' "$_ffmpeg_probe_log"
    )

    if [[ ${#FFMPEG_AUDIO_LINES[@]} -eq 0 ]]; then
        echo ""
        if [[ $_probe_exit -eq 137 ]]; then
            echo "  [WARN] Could not determine ffmpeg's audio stream order automatically --"
            echo "         the probe (ffmpeg -i, no decode, just reading headers -- normally"
            echo "         well under a second) did not finish within 10s. This points at"
            echo "         something genuinely wrong rather than ordinary load: check"
            echo "         'ps -ef | grep ffmpeg' for anything still attached to this file,"
            echo "         and consider whether the file itself may be the problem."
        else
            echo "  [WARN] Could not determine ffmpeg's audio stream order automatically"
            echo "         (ffmpeg -i produced no recognisable audio lines for" \
                 "$(basename "$OUTPUT_FILE"))."
        fi
        echo ""
        echo "  What is already known, from lsdvd (title $REF_TNUM), is the language"
        echo "  for each StreamID -- just not yet which --audio-stream N that StreamID"
        echo "  corresponds to in this extracted file:"
        echo ""
        while IFS=$'\t' read -r tnum aix lcode lname sid; do
            [[ "$tnum" != "$REF_TNUM" ]] && continue
            echo "    $lname ($lcode), StreamID $sid"
        done <<< "$AUDIO_INFO"
        echo ""
        echo "  To finish the mapping yourself, run:"
        echo "    ffmpeg -i $(basename "$OUTPUT_FILE")"
        echo "  which lists one 'Stream #0:N[0x8X]' line per audio stream, in 0:a:N"
        echo "  order -- match each [0x8X] bracket to a StreamID above to find its N,"
        echo "  then pass it as: dvd_transcode.sh $(basename "$OUTPUT_FILE") --audio-stream N"
        rm -f "$_ffmpeg_probe_log"
    else
        rm -f "$_ffmpeg_probe_log"
        echo ""
        echo "  --- Resolving audio stream for dvd_transcode.sh --audio-stream ---"
        echo "  ffmpeg's actual 0:a:N order in $(basename "$OUTPUT_FILE"):"
        N=0
        declare -A STREAMID_TO_N=()
        for line in "${FFMPEG_AUDIO_LINES[@]}"; do
            sid=$(echo "$line" | grep -oP '\[0x\K[0-9a-fA-F]+(?=\])')
            STREAMID_TO_N["0x${sid}"]="$N"
            echo "    0:a:$N -- [0x${sid}]"
            N=$((N + 1))
        done

        echo ""
        echo "  Matched to title $REF_TNUM's languages (lsdvd StreamID -> ffmpeg 0:a:N):"
        FOUND_ANY=0
        while IFS=$'\t' read -r tnum aix lcode lname sid; do
            [[ "$tnum" != "$REF_TNUM" ]] && continue
            mapped_n="${STREAMID_TO_N[$sid]:-}"
            if [[ -n "$mapped_n" ]]; then
                echo "    $lname ($lcode), StreamID $sid -> --audio-stream $mapped_n"
                FOUND_ANY=1
            else
                echo "    $lname ($lcode), StreamID $sid -> [not found in ffmpeg's audio list]"
            fi
        done <<< "$AUDIO_INFO"

        if [[ "$FOUND_ANY" -eq 1 ]]; then
            echo ""
            echo "  Ready-to-run commands:"
            while IFS=$'\t' read -r tnum aix lcode lname sid; do
                [[ "$tnum" != "$REF_TNUM" ]] && continue
                mapped_n="${STREAMID_TO_N[$sid]:-}"
                [[ -z "$mapped_n" ]] && continue
                echo "    dvd_transcode.sh $(basename "$OUTPUT_FILE") --audio-stream $mapped_n" \
                     " # $lname ($lcode)"
            done <<< "$AUDIO_INFO"
        else
            echo ""
            echo "  [WARN] None of title $REF_TNUM's StreamIDs were found in ffmpeg's audio"
            echo "         list above -- the disc's substream IDs may not be the standard"
            echo "         0x80/0x81/... range this script expects. Check manually:"
            echo "           ffmpeg -i $(basename "$OUTPUT_FILE")"
        fi
    fi
fi

# ==============================================================================
# Integrity verification (optional -- requires xxhash)
# ==============================================================================
if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo ""
    echo "--- Integrity verification (XXH64) ---"
    HASH=$(xxhsum -H64 "$OUTPUT_FILE" | awk '{print $1}')
    echo "  XXH64: $HASH"
    echo "  File:  $(basename "$OUTPUT_FILE")"
fi

# ==============================================================================
# Source corruption check (optional -- requires --verify)
#
# A single decode-and-discard pass over the whole extracted .mpg: both
# streams are fully decoded (matching how a real downstream consumer like
# dvd_add_chapters.sh would eventually process it -- corruption specifically
# shows up in the AC3 decoder, so a plain stream copy wouldn't exercise the
# path that actually catches it) but nothing is written anywhere. No
# chapter file is needed; this is purely a source-data-integrity question,
# independent of chaptering.
# ==============================================================================
CORRUPTION_DETECTED=0
CORRUPTION_LOG=""

# A title set already known bad (see KNOWN_BAD_SOURCE above) gains nothing
# from a full decode-and-discard pass -- it would only reconfirm what the
# pre-extraction checks already found, at the cost of a slow ffmpeg pass
# whose banner/stream-mapping output has nothing to do with the actual
# problem. Skip straight to the single, clear final statement instead.
if [[ $KNOWN_BAD_SOURCE -eq 1 ]]; then
    CORRUPTION_DETECTED=1
    echo ""
    echo "  Skipping post-extraction verification: VTS_${SELECTED_VTS} ${KNOWN_BAD_REASON}"
    echo "  before extraction even ran (see warning(s) above). Decoding it again"
    echo "  here would only reconfirm a problem that is already known."
elif [[ $VERIFY -eq 0 ]] && ( exec </dev/tty ) 2>/dev/null; then
    # If --verify was not passed on the command line, offer it interactively
    # now that extraction has actually produced a file to check -- a "no"
    # here behaves exactly as if the flag had never existed. With no terminal
    # to ask (a pipeline, cron, a test harness) the offer is simply skipped.
    # The guard opens /dev/tty rather than testing it: with no controlling
    # terminal the node still exists and still passes -r, and only the open
    # itself fails. It runs in a subshell so the probe cannot disturb this
    # shell's own descriptors.
    # The extraction has already succeeded and its output is on disk, so
    # failing to open /dev/tty must not turn that into a failed run.
    echo ""
    echo "  Extraction finished. Verifying the source now decodes the full"
    echo "  .mpg once (audio and video, output discarded) and checks for the"
    echo "  same corruption signatures dvd_transcode.sh and dvd_add_chapters.sh"
    echo "  watch for. Speed depends on this machine's free CPU at the time --"
    echo "  on an otherwise-idle system, typically a small fraction of the"
    echo "  video's own runtime; with other ffmpeg jobs already competing for"
    echo "  CPU (check 'ps -ef | grep ffmpeg' if unsure), it can take a good"
    echo "  deal longer. Progress prints live below if you proceed. If the"
    echo "  decode ever stops advancing entirely (a real stall, not just"
    echo "  slow), it is killed and treated as corrupt after 60 seconds of"
    echo "  no progress, so this will not hang indefinitely."
    printf "  Verify the extracted source now? [y/N] "
    read -r _verify_answer </dev/tty
    if [[ "$_verify_answer" =~ ^[Yy]$ ]]; then
        VERIFY=1
    fi
fi

if [[ $KNOWN_BAD_SOURCE -eq 0 && $VERIFY -eq 1 ]]; then
    echo ""
    echo "--- Verifying source (decoding fully, output discarded) ---"
    VERIFY_LOG=$(mktemp /tmp/dvd_extract_verify_XXXXXX.log)
    set +e
    ffmpeg -fflags +genpts -stats_period 1 -i "$OUTPUT_FILE" -f null - < /dev/null > "$VERIFY_LOG" 2>&1 &
    _verify_pid=$!
    tail -n +1 -f "$VERIFY_LOG" &
    _verify_tail_pid=$!
    # Stop as soon as corruption is confirmed, OR as soon as ffmpeg's own
    # progress stalls for too long with the process still alive -- a
    # genuine stall confirmed directly on a real disc, where the decoder
    # got stuck without ever printing a matching error line and without
    # exiting, even with -err_detect explode. Wall-clock time alone
    # cannot tell a real stall apart from a slow, CPU-contended decode,
    # so this tracks whether ffmpeg's reported time= value is still
    # advancing, not just how long the process has been running.
    _last_progress_time=""
    _stall_seconds=0
    # Seconds without decode progress before the verify pass is killed and the
    # source treated as corrupt. Overridable so the stall path can be exercised
    # without a minute of waiting; a real extraction never sets it, and the
    # default is unchanged.
    _stall_limit=$VERIFY_STALL_SEC
    _verify_stalled=0
    while kill -0 "$_verify_pid" 2>/dev/null; do
        if grep -qiE "$CORRUPTION_PATTERNS" "$VERIFY_LOG" 2>/dev/null; then
            kill "$_verify_pid" 2>/dev/null
            break
        fi
        _current_progress_time=$(grep -oP 'time=\K[0-9:.]+' "$VERIFY_LOG" 2>/dev/null | tail -1)
        if [[ -n "$_current_progress_time" && "$_current_progress_time" == "$_last_progress_time" ]]; then
            _stall_seconds=$((_stall_seconds + 1))
            if [[ $_stall_seconds -ge $_stall_limit ]]; then
                echo ""
                echo "  [WARN] No decode progress for ${_stall_limit}s (stuck at" \
                     "time=${_current_progress_time}) -- killing and treating as corrupt."
                kill -9 "$_verify_pid" 2>/dev/null
                _verify_stalled=1
                break
            fi
        else
            _stall_seconds=0
            _last_progress_time="$_current_progress_time"
        fi
        sleep 1
    done
    wait "$_verify_pid" 2>/dev/null
    sleep 0.2
    kill "$_verify_tail_pid" 2>/dev/null
    wait "$_verify_tail_pid" 2>/dev/null
    set -e
    check_for_source_corruption "$VERIFY_LOG"
    if [[ "$_verify_stalled" -eq 1 ]]; then
        CORRUPTION_DETECTED=1
        CORRUPTION_LOG="${OUTPUT_FILE%.*}_verify_warnings.log"
        # mktemp creates its file 0600. This log is the evidence a person or a
        # later tool has to read, so it is published deliberately readable
        # rather than inheriting the private mode of the scratch file.
        chmod 0644 -- "$VERIFY_LOG"
        mv -f "$VERIFY_LOG" "$CORRUPTION_LOG"
        echo "  [WARN] Treated as corrupt due to stalled decode -- log saved:" \
             "$(basename "$CORRUPTION_LOG")"
    elif [[ "$CORRUPTION_HIT" == true ]]; then
        CORRUPTION_DETECTED=1
        CORRUPTION_LOG="${OUTPUT_FILE%.*}_verify_warnings.log"
        # mktemp creates its file 0600. This log is the evidence a person or a
        # later tool has to read, so it is published deliberately readable
        # rather than inheriting the private mode of the scratch file.
        chmod 0644 -- "$VERIFY_LOG"
        mv -f "$VERIFY_LOG" "$CORRUPTION_LOG"
        echo "  [WARN] Corruption signatures found -- see final statement below."
    else
        rm -f "$VERIFY_LOG"
        echo "  [OK] No data-corruption signatures found."
        echo "       (This does not confirm chapter/figure content is"
        echo "       correct, only that the source data decodes cleanly.)"
    fi
fi

# ==============================================================================
# Post-extraction summary and next-step guidance
# ==============================================================================

# Collect OGM files actually produced (glob under OUTPUT_DIR).
mapfile -t OGM_FILES < <(
    ls "${CHAPTER_STEM}_title_"*"_chapters.txt" 2>/dev/null || true
)

echo ""
echo "========================================="
echo "  Extraction complete"
echo "========================================="
echo "  dvd_extract.sh version: $SCRIPT_VERSION"
echo "  Output dir: $OUTPUT_DIR"
echo "  MPG:   $(basename "$OUTPUT_FILE")"
for ogm in "${OGM_FILES[@]}"; do
    echo "  OGM:   $(basename "$ogm")"
done
[[ -f "$CHAPTER_PY" ]] && echo "  lsdvd: $(basename "$CHAPTER_PY")"

# The post-extraction workflow below assumes the .mpg actually decodes and
# plays. On a known-corrupt source that assumption is false, so
# skip straight to the rescue-encode statement instead of a workflow the
# user would just have to abandon partway through.
if [[ $CORRUPTION_DETECTED -eq 1 ]]; then
    print_corruption_warning
elif [[ ${#OGM_FILES[@]} -gt 0 ]]; then
    echo ""
    echo "  Next steps -- add chapters to another output:"
    echo "  (Pass the OGM file for the title that matches your video.)"
    for ogm in "${OGM_FILES[@]}"; do
        TNUM=$(basename "$ogm" | grep -oP 'title_\K[0-9]+')
        NCHAP=$(grep -c '^CHAPTER[0-9]*=' "$ogm" 2>/dev/null || echo 0)
        echo ""
        echo "  Title $TNUM ($NCHAP chapter(s)) -- $(basename "$ogm")"
        if [[ $HAVE_MKVTOOLNIX -eq 1 ]]; then
            echo "    MKV in-place : mkvpropedit output.mkv --chapters $(basename "$ogm")"
            echo "    MKV at mux   : mkvmerge -o out.mkv --chapters $(basename "$ogm") input.mkv"
        fi
        echo "    via script   : dvd_add_chapters.sh output.mkv $(basename "$ogm")"
        echo "    via script   : dvd_add_chapters.sh output.mp4 $(basename "$ogm")"
    done
else
    echo ""
    echo "  No OGM chapter files were produced."
    for note in "${GRID_NOTES[@]}"; do
        echo "  Dropped $note."
    done
    echo "  Chapters must be added manually to the desired output."
    [[ -f "$CHAPTER_PY" ]] && echo "  Inspect disc structure: cat $(basename "$CHAPTER_PY")"
    [[ $HAVE_MKVTOOLNIX -eq 0 ]] && echo "  Install mkvtoolnix : sudo apt install mkvtoolnix"
    [[ $HAVE_MP4BOX     -eq 0 ]] && echo "  Install MP4Box     : install_gpac.sh, at the top of this repository"
fi

echo ""
run_manifest_finish "$RUN_DIR" || exit 1

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
