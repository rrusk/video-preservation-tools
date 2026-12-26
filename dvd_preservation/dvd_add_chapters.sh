#!/usr/bin/env bash
# dvd_add_chapters.sh — Add chapter markers to an upscaled MKV or MP4 file
# using chapter timestamps previously extracted from a DVD or ISO image.
#
# This script is the companion to dvd_extract.sh, which produces the chapter
# files at extraction time, and to dvd_transcode.sh, which performs the video
# transcode with no chapter handling of its own.  Keeping chapter injection
# fully separate means:
#   - it is independently repeatable without remounting the disc or
#     re-running dvd_extract.sh
#   - it never requires re-running the (slow) dvd_transcode.sh transcode --
#     a chapter timing or naming fix is always a near-instant follow-up step
#   - it doubles as a fast chapter-position preview tool on the raw .mpg
#     (pure stream copy -- no re-encode at all) before committing to the
#     slower dvd_transcode.sh pass
#   - the extraction and upscaling workflows remain cleanly distinct
#
# A run log (<final_output_stem>_chapters_added.log) is written next to the
# final output on every successful run, recording the inputs, the resolved
# offset, and an XXH64 hash of the finished file -- the same provenance
# convention dvd_transcode.sh uses for its own outputs.
#
# Usage:
#   ./dvd_add_chapters.sh [OPTIONS] <video_file> <chapter_source>
#
#   <video_file>      Upscaled .mkv or .mp4 file to receive chapter markers, or
#                     a .mpg file for testing (remuxed to .mkv with chapters).
#
#   <chapter_source>  One of:
#     *.txt           OGM/Matroska chapter file produced by dvdxchap
#                     (e.g. <name>_chapters.txt from dvd_extract.sh).
#     *.py            lsdvd Python output file produced by dvd_extract.sh, used as a
#                     fallback when no OGM file is available.
#     *.iso           ISO image — script mounts it, runs dvdxchap/lsdvd, and
#                     injects chapters in one step.
#     <directory>     Mounted DVD directory containing VIDEO_TS/ — same as ISO.
#
# Options:
#   -t, --title N     DVD title number to extract chapters from when the
#                     chapter source is an ISO or directory (default: 1).
#   -n, --names FILE  Plain-text file of chapter titles, one per line, in
#                     chapter order.  The line count must exactly match the
#                     number of chapters in the OGM file.  Each line replaces
#                     the corresponding CHAPTERnnNAME value.  Lines are used
#                     as-is; leading/trailing whitespace is stripped.
#   -o, --output FILE Write the chaptered MP4 to a different path instead of
#                     overwriting <video_file> in place, leaving the original
#                     untouched.  Ignored for MKV (always in-place; mkvpropedit
#                     has no equivalent "write elsewhere" mode).
#   --offset SECS     Add a fixed time offset (in seconds, decimal) to all
#                     chapter timestamps before injection.  Use this to correct
#                     chapter alignment on previously encoded files where the
#                     VOB pre-roll offset was not accounted for at encode time.
#                     If the OGM file contains a # CHAPTER_PTS_OFFSET= comment
#                     (written by dvd_extract.sh), that value is used
#                     automatically and --offset is not needed.
#   -h, --help        Show this help and exit.
#
# Behaviour by container:
#
#   MKV — mkvpropedit injects chapters in-place: no remux, no quality loss,
#         instant regardless of file size.  The input file is modified directly.
#
#   MP4 — mp4box requires a remux, so the result is written to a hidden temp
#         file in the same directory as the target (ensuring the final move
#         is a true same-filesystem atomic rename) and then moved over
#         <video_file> itself, restoring its original permissions -- the
#         same in-place outcome as the MKV path, by default.  Pass --output
#         to write to a different path instead and leave the original alone.
#         The OGM chapter format from dvdxchap is converted to mp4box simple
#         format automatically.
#
# Dependencies (all available via apt):
#   MKV path : mkvtoolnix  (mkvpropedit)
#   MP4 path : gpac        (mp4box)
#   ISO/dir  : ogmtools    (dvdxchap)   — primary chapter source
#              lsdvd                    — fallback / JSON inspection
#   ISO mount: sudo (for mount -o loop,ro)
#   Optional : xxhash      (xxhsum)     — output integrity verification
#
# Examples:
#   # Inject chapters into an MKV using the OGM file from dvd_extract.sh
#   ./dvd_add_chapters.sh video.mkv video_chapters.txt
#
#   # Same, but for an MP4 (in-place, same as the MKV case by default)
#   ./dvd_add_chapters.sh video.mp4 video_chapters.txt
#
#   # MP4 only: write to a new file instead, leaving the original untouched
#   ./dvd_add_chapters.sh -o video_chaptered.mp4 video.mp4 video_chapters.txt
#
#   # Chapter source is an ISO instead of a pre-extracted .txt file: the
#   # script mounts it, runs dvdxchap itself, and injects in one step.
#   # dvdxchap names each chapter after its own timestamp (e.g. "00:04:05"),
#   # so pair with -n for meaningful chapter titles instead.
#   ./dvd_add_chapters.sh -n titles.txt video.mkv disc.iso
#
#   # Most common -n case: an OGM file already extracted by dvd_extract.sh
#   # (so timestamps -- and any # CHAPTER_PTS_OFFSET= comment -- are already
#   # correct), but its CHAPTERnnNAME= values are still just raw timestamps
#   # or generic placeholders (e.g. edit_chapter_names.py's "Figure 1",
#   # "Figure 2", ...). -n swaps in real titles by POSITION ONLY -- line 1
#   # of titles.txt becomes CHAPTER01NAME, line 2 becomes CHAPTER02NAME, and
#   # so on, regardless of what the OGM file's own names currently say.
#   # titles.txt must have exactly as many non-blank lines as the OGM file
#   # has chapters, in the same order, or the script refuses to proceed
#   # rather than apply a misaligned, partially-wrong set of names.
#   ./dvd_add_chapters.sh -n video_titles.txt video.mkv video_chapters.txt
#

{
SCRIPT_VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Defaults
# ==============================================================================
DVD_TITLE=1          # which DVD title to extract chapters from (--title)
NAMES_FILE=""        # optional chapter names file (--names)
OUTPUT_FILE=""       # MP4 output path (--output); derived from input if empty
CHAPTER_SOURCE=""    # positional arg 2
VIDEO_FILE=""        # positional arg 1
OFFSET_OVERRIDE=""   # --offset: explicit timestamp offset in seconds
MP4_TMP_VIDEO=""      # set during the MP4 remux step; cleaned up on any exit
FFMPEG_LOG=""          # set during the mpg branch's ffmpeg call; cleaned up if unused
MPG_TMP_VIDEO=""       # repaired MPG->MKV candidate; published only after validation
CHAP_XML=""            # generated Matroska chapter XML

# ==============================================================================
# Source corruption detection
#
# A VOB/PS source can contain a genuinely corrupted or foreign-content-spliced
# region (broken AC3 frames, literal decode failures). ffmpeg's reaction
# during a stream-copy/remux is to silently patch around it and keep going
# rather than fail outright -- the result plays, but chapter positions and
# playback after the affected point can be wrong. This was caught by hand
# once already; its ffmpeg log included these exact
# messages at the failure point.
#
# These patterns deliberately do NOT include generic timestamp-bookkeeping
# messages (non-monotonic DTS, "queue input is backward in time", "out of
# order", etc.) or the generic "error submitting packet" phrase. Direct
# testing showed all of those also fire on a completely healthy, normal
# multi-segment .mpg -- e.g. any ordinary multi-VOB dvd_extract.sh output --
# purely from the structural segment boundary itself, with no actual
# corruption present. Anchoring on them produced false positives on
# perfectly normal files. The patterns below were confirmed present in the
# real corruption incident and absent from every clean file tested,
# including clean multi-segment ones processed through this exact pipeline.
# ==============================================================================
CORRUPTION_PATTERNS='error decoding|error while decoding|exponent [0-9]+ is out-of-range|expacc [0-9]+ is out-of-range|invalid data found|corrupt(ed)? (frame|packet|picture)|packet corrupt|corrupt (input|decoded)'
SOURCE_CORRUPTION_DETECTED=false
SOURCE_CORRUPTION_LOG=""

check_for_source_corruption() {
    # $1: path to a captured ffmpeg log to scan
    local logfile="$1"
    if grep -qiE "$CORRUPTION_PATTERNS" "$logfile" 2>/dev/null; then
        SOURCE_CORRUPTION_DETECTED=true
        SOURCE_CORRUPTION_LOG="$logfile"
    fi
}

print_corruption_warning() {
    # Loud, hard-to-miss banner -- printed once right after detection and
    # again in the final summary, so it cannot be scrolled past unnoticed.
    echo ""
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "  !!  WARNING: SOURCE CORRUPTION DETECTED DURING CONVERSION         !!"
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "    ffmpeg reported timestamp/decode errors while processing"
    echo "    $VIDEO_FILE -- this usually means real data corruption or a"
    echo "    foreign-content splice in the source, not a benign quirk."
    echo "    Chapters and playback after the affected point may be WRONG"
    echo "    even though this script completed without exiting."
    if [[ -n "$SOURCE_CORRUPTION_LOG" ]]; then
        echo "    Full ffmpeg log saved: $SOURCE_CORRUPTION_LOG"
    fi
    echo "    See dvd_remove_segment.sh if a foreign clip needs cutting out."
    echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
}

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  dvd_add_chapters.sh [OPTIONS] VIDEO_FILE CHAPTER_SOURCE

Description:
  Add chapters from an OGM file, lsdvd output, DVD directory, or ISO to an
  MKV, MP4, or MPG-derived output without re-encoding its media streams.

Options:
  -t, --title N     Select DVD title number (default: 1).
  -n, --names FILE  Replace chapter names from a one-title-per-line file.
  -o, --output FILE Write MP4 output to a new path instead of replacing it.
      --offset SECS Add a fixed offset to all chapter timestamps.
  -h, --help        Show this help and exit.
  -V, --version     Show the version and exit.

MKV input is edited in place. MP4 input is replaced atomically unless --output
is used. OGM files from dvd_extract.sh supply their saved offset automatically.
EOF
}

# ==============================================================================
# Argument parsing
# ==============================================================================
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--title|-n|--names|-o|--output|--offset)
            [[ -n "${2:-}" ]] || { echo "[ERROR] $1 requires a value" >&2; exit 2; }
            case "$1" in
                -t|--title) DVD_TITLE="$2" ;;
                -n|--names) NAMES_FILE="$2" ;;
                -o|--output) OUTPUT_FILE="$2" ;;
                --offset) OFFSET_OVERRIDE="$2" ;;
            esac
            shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        -V|--version)
            printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            printf "Try '%s --help' for more information.
" "${0##*/}" >&2; exit 2 ;;
        *)
            if [[ -z "$VIDEO_FILE" ]]; then
                VIDEO_FILE="$1"
            elif [[ -z "$CHAPTER_SOURCE" ]]; then
                CHAPTER_SOURCE="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                usage >&2; exit 2
            fi
            shift ;;
    esac
done

if [[ -z "$VIDEO_FILE" || -z "$CHAPTER_SOURCE" ]]; then
    echo "[ERROR] Both <video_file> and <chapter_source> are required."
    echo ""
    usage >&2
    exit 2
fi

# ==============================================================================
# Dependency pre-flight check
#
# Tools are probed first; the full status table is printed before any decision.
# Only tools relevant to the actual operation need to be present, but the table
# shows everything so the user knows the complete picture up front.
# ==============================================================================
echo ""
echo "========================================="
echo "  dvd_add_chapters.sh — dependency check"
echo "========================================="
echo ""

HAVE_FFMPEG=0
command -v ffmpeg      >/dev/null 2>&1 && HAVE_FFMPEG=1

HAVE_MKVPROPEDIT=0
command -v mkvpropedit >/dev/null 2>&1 && HAVE_MKVPROPEDIT=1

HAVE_MKVMERGE=0
command -v mkvmerge    >/dev/null 2>&1 && HAVE_MKVMERGE=1

HAVE_MP4BOX=0
command -v MP4Box      >/dev/null 2>&1 && HAVE_MP4BOX=1

HAVE_DVDXCHAP=0
command -v dvdxchap    >/dev/null 2>&1 && HAVE_DVDXCHAP=1

HAVE_LSDVD=0
command -v lsdvd       >/dev/null 2>&1 && HAVE_LSDVD=1

HAVE_XXHSUM=0
command -v xxhsum      >/dev/null 2>&1 && HAVE_XXHSUM=1

if [[ $HAVE_FFMPEG -eq 1 ]]; then
    echo "  [OK]   ffmpeg          — MPG remux to MKV (required for .mpg input)"
else
    echo "  [MISS] ffmpeg          — MPG remux to MKV (required for .mpg input)"
    echo "                           sudo apt install ffmpeg"
fi

if [[ $HAVE_MKVPROPEDIT -eq 1 ]]; then
    echo "  [OK]   mkvpropedit     — MKV in-place chapter injection (mkvtoolnix)"
else
    echo "  [MISS] mkvpropedit     — MKV in-place chapter injection"
    echo "                           sudo apt install mkvtoolnix"
fi

if [[ $HAVE_MKVMERGE -eq 1 ]]; then
    echo "  [OK]   mkvmerge        — MPG/MKV chapter muxing (mkvtoolnix)"
else
    echo "  [MISS] mkvmerge        — MPG/MKV chapter muxing"
    echo "                           Required when input is .mpg (remux to MKV)."
    echo "                           sudo apt install mkvtoolnix"
fi

if [[ $HAVE_MP4BOX -eq 1 ]]; then
    echo "  [OK]   MP4Box          — MP4 chapter muxing (gpac)"
else
    echo "  [MISS] MP4Box          — MP4 chapter muxing"
    echo "                           install_gpac.sh, at the top of this repository"
fi

if [[ $HAVE_DVDXCHAP -eq 1 ]]; then
    echo "  [OK]   dvdxchap        — DVD chapter extraction from ISO/dir (ogmtools)"
else
    echo "  [MISS] dvdxchap        — DVD chapter extraction from ISO/dir"
    echo "                           Required when <chapter_source> is an ISO or"
    echo "                           directory rather than a pre-extracted .txt file."
    echo "                           sudo apt install ogmtools"
fi

if [[ $HAVE_LSDVD -eq 1 ]]; then
    echo "  [OK]   lsdvd           — DVD structure fallback / JSON (lsdvd)"
else
    echo "  [MISS] lsdvd           — DVD structure fallback / JSON"
    echo "                           sudo apt install lsdvd"
fi

if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo "  [OK]   xxhsum          — output integrity verification (xxhash)"
else
    echo "  [----] xxhsum          — optional: sudo apt install xxhash"
fi

echo ""

# Determine which tools are actually required for this specific invocation,
# then check availability and collect any gaps before prompting once.
EXT="${VIDEO_FILE##*.}"
EXT="${EXT,,}"   # lowercase

SOURCE_EXT="${CHAPTER_SOURCE##*.}"
SOURCE_EXT="${SOURCE_EXT,,}"

MISSING_PKGS=()
NEED_MP4BOX=0

# Container-specific requirement
if [[ "$EXT" == "mkv" && $HAVE_MKVPROPEDIT -eq 0 ]]; then
    MISSING_PKGS+=(mkvtoolnix)
fi
if [[ "$EXT" == "mpg" && ($HAVE_FFMPEG -eq 0 || $HAVE_MKVPROPEDIT -eq 0) ]]; then
    [[ $HAVE_FFMPEG      -eq 0 ]] && MISSING_PKGS+=(ffmpeg)
    [[ $HAVE_MKVPROPEDIT -eq 0 ]] && MISSING_PKGS+=(mkvtoolnix)
fi
if [[ "$EXT" == "mp4" && $HAVE_MP4BOX -eq 0 ]]; then
    NEED_MP4BOX=1
fi

# Source-specific requirement (ISO or directory needs a chapter extractor)
if [[ "$SOURCE_EXT" == "iso" || -d "$CHAPTER_SOURCE" ]]; then
    if [[ $HAVE_DVDXCHAP -eq 0 && $HAVE_LSDVD -eq 0 ]]; then
        MISSING_PKGS+=(ogmtools lsdvd)
    elif [[ $HAVE_DVDXCHAP -eq 0 ]]; then
        MISSING_PKGS+=(ogmtools)
    fi
fi

if [[ ${#MISSING_PKGS[@]} -gt 0 || $NEED_MP4BOX -eq 1 ]]; then
    if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
        echo "  The following packages are required for this operation but are missing:"
        for pkg in "${MISSING_PKGS[@]}"; do
            echo "    - $pkg"
        done
        echo ""
        echo "  Install:"
        echo "    sudo apt install ${MISSING_PKGS[*]}"
        echo ""
    fi
    if [[ $NEED_MP4BOX -eq 1 ]]; then
        echo "  MP4Box is required for this operation but is missing."
        echo "  Install it with install_gpac.sh, at the top of this repository."
        echo ""
    fi
    echo "Exiting. Install what is missing above and re-run."
    exit 1
fi

# ==============================================================================
# Validate video file
# ==============================================================================
if [[ ! -f "$VIDEO_FILE" ]]; then
    echo "[ERROR] Video file not found: $VIDEO_FILE"
    exit 1
fi

if [[ "$EXT" != "mkv" && "$EXT" != "mp4" && "$EXT" != "mpg" ]]; then
    echo "[ERROR] Unsupported video format '.$EXT'. Supported: .mkv, .mp4, .mpg"
    exit 1
fi

# ==============================================================================
# Resolve chapter source → OGM chapter file
#
# Four cases:
#   .txt  — already OGM format from dvdxchap; use directly.
#   .py  — lsdvd Python output; convert to OGM format via awk.
#   .iso  — mount, run dvdxchap (or lsdvd fallback), unmount.
#   dir   — run dvdxchap (or lsdvd fallback) directly.
# ==============================================================================
MOUNT_POINT=""
MOUNTED_ISO=0
TEMP_OGM=""      # set if we create a temporary OGM file that should be cleaned up

cleanup() {
    # Capture the status first and restore it on the way out. An EXIT trap
    # returns the status of its own last command, and the final test here is
    # false whenever no temporary file was created -- so every successful run
    # exited 1, reporting failure after writing the chapters correctly.
    local status=$?
    if [[ $MOUNTED_ISO -eq 1 && -n "$MOUNT_POINT" ]]; then
        sudo umount "$MOUNT_POINT" 2>/dev/null || true
        rmdir "$MOUNT_POINT" 2>/dev/null || true
    fi
    [[ -n "$TEMP_OGM" && -f "$TEMP_OGM" ]] && rm -f "$TEMP_OGM"
    [[ -n "$CHAP_XML" && -f "$CHAP_XML" ]] && rm -f "$CHAP_XML"
    [[ -n "$MP4_TMP_VIDEO" && -f "$MP4_TMP_VIDEO" ]] && rm -f "$MP4_TMP_VIDEO"
    [[ -n "$MPG_TMP_VIDEO" && -f "$MPG_TMP_VIDEO" ]] && rm -f "$MPG_TMP_VIDEO"
    [[ -n "$FFMPEG_LOG" && -f "$FFMPEG_LOG" ]] && rm -f "$FFMPEG_LOG"
    return "$status"
}
trap cleanup EXIT

OGM_FILE=""   # the OGM chapter file we will ultimately consume

echo "--- Resolving chapter source ---"

case "$SOURCE_EXT" in

    txt)
        # Pre-extracted OGM file from dvdxchap — use directly.
        if [[ ! -f "$CHAPTER_SOURCE" ]]; then
            echo "[ERROR] Chapter file not found: $CHAPTER_SOURCE"
            exit 1
        fi
        OGM_FILE="$CHAPTER_SOURCE"
        NUM_CHAP=$(grep -c '^CHAPTER[0-9]*=' "$OGM_FILE" 2>/dev/null || echo 0)
        echo "  OGM chapter file: $OGM_FILE ($NUM_CHAP chapters)"
        ;;

    py)
        # lsdvd Python output (.py) from dvd_extract.sh — convert to OGM format.
        # lsdvd -Oy emits a Python dict literal assigned to $lsdvd.
        # We strip the assignment and eval() the dict, then extract chapter timestamps.
        if [[ ! -f "$CHAPTER_SOURCE" ]]; then
            echo "[ERROR] lsdvd Python output file not found: $CHAPTER_SOURCE"
            exit 1
        fi
        echo "  lsdvd Python output: $CHAPTER_SOURCE — converting to OGM format..."
        TEMP_OGM=$(mktemp /tmp/dvd_chapters_XXXXXX.txt)
        python3 - "$CHAPTER_SOURCE" "$DVD_TITLE" "$TEMP_OGM" <<'PYEOF'
import sys, re

src_path  = sys.argv[1]
title_num = int(sys.argv[2])
out_path  = sys.argv[3]

with open(src_path) as f:
    src = f.read()

# lsdvd -Oy writes libdvdread diagnostic lines to stdout before the dict.
# Strip them, then remove the bare assignment prefix so we can eval() the dict.
# 'track' holds the title list; 'title' is just the disc title string.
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
data = eval(src)  # safe: our own lsdvd output on a local file

tracks = data.get("track", [])
if not isinstance(tracks, list):
    tracks = [tracks]

if not tracks:
    print("[ERROR] No tracks found.", file=sys.stderr); sys.exit(1)

if title_num < 1 or title_num > len(tracks):
    print(f"[ERROR] Title {title_num} not found; disc has {len(tracks)} title(s).",
          file=sys.stderr); sys.exit(1)

track    = tracks[title_num - 1]
chapters = track.get("chapter", [])
if not isinstance(chapters, list):
    chapters = [chapters]

if not chapters:
    print("[ERROR] No chapters in title.", file=sys.stderr); sys.exit(1)

lines = []
for i, ch in enumerate(chapters, start=1):
    secs = float(ch.get("startcell", 0))
    h    = int(secs // 3600)
    m    = int((secs % 3600) // 60)
    s    = secs % 60
    ts   = f"{h:02d}:{m:02d}:{s:06.3f}"
    lines.append(f"CHAPTER{i:02d}={ts}")
    lines.append(f"CHAPTER{i:02d}NAME=Chapter {i:02d}")

with open(out_path, "w") as f:
    f.write("\n".join(lines) + "\n")

print(f"  Converted {len(chapters)} chapter(s) to OGM format.")
PYEOF
        OGM_FILE="$TEMP_OGM"
        NUM_CHAP=$(grep -c '^CHAPTER[0-9]*=' "$OGM_FILE" 2>/dev/null || echo 0)
        echo "  Converted: $NUM_CHAP chapter(s)"
        ;;

    iso|*)
        # ISO file or mounted directory — run dvdxchap or lsdvd.
        DVD_DIR=""
        if [[ "$SOURCE_EXT" == "iso" ]]; then
            if [[ ! -f "$CHAPTER_SOURCE" ]]; then
                echo "[ERROR] ISO file not found: $CHAPTER_SOURCE"
                exit 1
            fi
            MOUNT_POINT=$(mktemp -d /tmp/dvd_mount_XXXXXX)
            echo "  Mounting ISO: $CHAPTER_SOURCE"
            sudo mount -o loop,ro "$CHAPTER_SOURCE" "$MOUNT_POINT"
            MOUNTED_ISO=1
            DVD_DIR="$MOUNT_POINT"
        elif [[ -d "$CHAPTER_SOURCE" ]]; then
            DVD_DIR="$CHAPTER_SOURCE"
            echo "  Using DVD directory: $DVD_DIR"
        else
            echo "[ERROR] Cannot interpret chapter source: $CHAPTER_SOURCE"
            echo "        Expected: .txt, .py, .iso, or a directory."
            exit 1
        fi

        TEMP_OGM=$(mktemp /tmp/dvd_chapters_XXXXXX.txt)

        if [[ $HAVE_DVDXCHAP -eq 1 ]]; then
            echo "  Running dvdxchap -t $DVD_TITLE ..."
            if dvdxchap -t "$DVD_TITLE" "$DVD_DIR" > "$TEMP_OGM" 2>/dev/null \
                    && [[ -s "$TEMP_OGM" ]]; then
                NUM_CHAP=$(grep -c '^CHAPTER[0-9]*=' "$TEMP_OGM" 2>/dev/null || echo 0)
                echo "  dvdxchap: $NUM_CHAP chapter(s) found."
                OGM_FILE="$TEMP_OGM"
            else
                echo "  [WARN] dvdxchap found no chapters for title $DVD_TITLE."
                echo "         Check the title number with: lsdvd -c $DVD_DIR"
                rm -f "$TEMP_OGM"; TEMP_OGM=""
            fi
        fi

        # lsdvd fallback — only reached if dvdxchap failed or is absent.
        if [[ -z "$OGM_FILE" && $HAVE_LSDVD -eq 1 ]]; then
            echo "  Falling back to lsdvd..."
            PY_TMP=$(mktemp /tmp/dvd_lsdvd_XXXXXX.py)
            if lsdvd -c -Oy "$DVD_DIR" > "$PY_TMP" 2>/dev/null \
                    && [[ -s "$PY_TMP" ]]; then
                TEMP_OGM=$(mktemp /tmp/dvd_chapters_XXXXXX.txt)
                python3 - "$PY_TMP" "$DVD_TITLE" "$TEMP_OGM" <<'PYEOF'
import sys, re

src_path  = sys.argv[1]
title_num = int(sys.argv[2])
out_path  = sys.argv[3]

with open(src_path) as f:
    src = f.read()

# lsdvd -Oy writes libdvdread diagnostic lines to stdout before the dict.
# Strip them, then remove the bare assignment prefix so we can eval() the dict.
lines = src.splitlines()
dict_lines = []
in_dict = False
for line in lines:
    if re.match(r'^\w+\s*=\s*\{', line):
        in_dict = True
    if in_dict:
        dict_lines.append(line)
src = '\n'.join(dict_lines)
src  = re.sub(r'^\s*\w+\s*=\s*', '', src, count=1).strip()
data = eval(src)  # safe: our own lsdvd output on a local file

tracks = data.get("track", [])
if not isinstance(tracks, list):
    tracks = [tracks]

if not tracks:
    print("[ERROR] No tracks in lsdvd output.", file=sys.stderr); sys.exit(1)

if title_num < 1 or title_num > len(tracks):
    print(f"[ERROR] Title {title_num} not found; disc has {len(tracks)} title(s).",
          file=sys.stderr); sys.exit(1)

track    = tracks[title_num - 1]
chapters = track.get("chapter", [])
if not isinstance(chapters, list):
    chapters = [chapters]

if not chapters:
    print("[ERROR] No chapters in title.", file=sys.stderr); sys.exit(1)

lines = []
for i, ch in enumerate(chapters, start=1):
    secs = float(ch.get("startcell", 0))
    h    = int(secs // 3600)
    m    = int((secs % 3600) // 60)
    s    = secs % 60
    ts   = f"{h:02d}:{m:02d}:{s:06.3f}"
    lines.append(f"CHAPTER{i:02d}={ts}")
    lines.append(f"CHAPTER{i:02d}NAME=Chapter {i:02d}")

with open(out_path, "w") as f:
    f.write("\n".join(lines) + "\n")

print(f"  Converted {len(chapters)} chapter(s) to OGM format.")
PYEOF
                OGM_FILE="$TEMP_OGM"
                NUM_CHAP=$(grep -c '^CHAPTER[0-9]*=' "$OGM_FILE" 2>/dev/null || echo 0)
                echo "  lsdvd fallback: $NUM_CHAP chapter(s)."
            fi
            rm -f "$PY_TMP"
        fi

        if [[ -z "$OGM_FILE" ]]; then
            echo "[ERROR] Could not extract any chapter information from: $CHAPTER_SOURCE"
            exit 1
        fi
        ;;
esac

if [[ ! -s "$OGM_FILE" ]]; then
    echo "[ERROR] OGM chapter file is empty: $OGM_FILE"
    exit 1
fi

# ==============================================================================
# Apply chapter name replacements (--names FILE)
#
# If a names file was supplied, read it line by line and replace the
# CHAPTERnnNAME= values in the OGM file in order.  The names file must
# contain exactly as many non-empty lines as there are chapters.
#
# The substitution writes to a temporary copy of the OGM so the original
# file (which the caller may want to keep unmodified) is never changed.
# ==============================================================================
if [[ -n "$NAMES_FILE" ]]; then
    if [[ ! -f "$NAMES_FILE" ]]; then
        echo "[ERROR] Names file not found: $NAMES_FILE"
        exit 1
    fi

    # Count chapters in OGM and names in file (ignoring blank lines).
    OGM_CHAP_COUNT=$(grep -c '^CHAPTER[0-9]*NAME=' "$OGM_FILE" 2>/dev/null || echo 0)
    NAMES_COUNT=$(grep -c '[^[:space:]]' "$NAMES_FILE" 2>/dev/null || echo 0)

    if [[ "$OGM_CHAP_COUNT" -ne "$NAMES_COUNT" ]]; then
        echo "[ERROR] Chapter count mismatch:"
        echo "        OGM file has $OGM_CHAP_COUNT chapter(s)."
        echo "        Names file has $NAMES_COUNT line(s)."
        echo "        They must match exactly."
        exit 1
    fi

    echo "--- Applying chapter names ---"
    echo "  Names file:    $NAMES_FILE  ($NAMES_COUNT name(s))"
    echo "  OGM (source):  $OGM_FILE"

    NAMED_OGM=$(mktemp /tmp/dvd_named_ogm_XXXXXX.txt)
    # Register for cleanup alongside any other temp files.
    # (The cleanup trap already handles TEMP_OGM; add this one explicitly.)
    trap 'rm -f "$NAMED_OGM" 2>/dev/null; '"$(trap -p EXIT | sed "s/trap -- '//;s/' EXIT//")" EXIT

    python3 - "$OGM_FILE" "$NAMES_FILE" "$NAMED_OGM" << 'INNERPY'
import sys, re

ogm_path   = sys.argv[1]
names_path = sys.argv[2]
out_path   = sys.argv[3]

with open(ogm_path) as f:
    ogm_lines = f.readlines()

with open(names_path) as f:
    # Strip whitespace; skip blank lines.
    names = [ln.strip() for ln in f if ln.strip()]

name_iter = iter(names)
out = []
for line in ogm_lines:
    if re.match(r'CHAPTER\d+NAME=', line):
        num   = re.match(r'(CHAPTER\d+NAME)=', line).group(1)
        title = next(name_iter)
        out.append(f'{num}={title}\n')
    else:
        out.append(line)

with open(out_path, 'w') as f:
    f.writelines(out)

print(f'  Applied {len(names)} chapter name(s).')
INNERPY

    # Show the resulting chapter list for confirmation.
    echo ""
    echo "  Chapter list after applying names:"
    grep '^CHAPTER[0-9]*' "$NAMED_OGM" | paste - - | while IFS=$'\t' read -r ts name; do
        printf "    %s  |  %s\n" "$ts" "$name"
    done
    echo ""

    # Use the named copy for injection; leave original OGM untouched.
    OGM_FILE="$NAMED_OGM"
fi

echo ""

# ==============================================================================
# Resolve chapter timestamp offset
#
# Priority:
#   1. --offset <secs> on the command line (explicit override)
#   2. # CHAPTER_PTS_OFFSET=<secs> comment in the OGM file header
#      (written by dvd_extract.sh to record the VOB pre-roll offset)
#   3. 0.0 (no adjustment)
#
# This allows dvd_add_chapters.sh to correct chapter alignment on previously
# encoded files where the offset was not applied at encode time.
# ==============================================================================
CHAPTER_OFFSET="0"
if [[ -n "$OFFSET_OVERRIDE" ]]; then
    CHAPTER_OFFSET="$OFFSET_OVERRIDE"
    echo "  [INFO] Chapter timestamp offset: ${CHAPTER_OFFSET}s (--offset)"
else
    OGM_HEADER_OFFSET=$(grep '^# CHAPTER_PTS_OFFSET=' "$OGM_FILE" \
        | head -1 | cut -d= -f2 || true)
    if [[ -n "$OGM_HEADER_OFFSET" && "$OGM_HEADER_OFFSET" != "0.000000" ]]; then
        CHAPTER_OFFSET="$OGM_HEADER_OFFSET"
        echo "  [INFO] Chapter timestamp offset: ${CHAPTER_OFFSET}s (from OGM header)"
    fi
fi

# ==============================================================================
# Convert OGM chapter file to Matroska XML
#
# mkvmerge and mkvpropedit identify chapter format by file extension and
# content.  Passing a .txt file can fail on older mkvmerge versions (e.g.
# v65) even when the content is valid OGM.  Matroska XML (.xml) is
# unambiguous and accepted by all mkvtoolnix versions.
# MP4Box uses its own format and is handled separately below.
#
# Chapter timestamps are shifted by CHAPTER_OFFSET (if non-zero) to correct
# for VOB pre-roll captured before the DVD title's logical start.
# ==============================================================================
# A chapter at or past the end of the media can never be reached. Validate the
# offset-adjusted timestamps that will actually be written. MPEG program
# streams are checked later against their timestamp-repaired temporary MKV,
# because supported VOB-derived inputs can report an unreliable duration before
# that repair.
BOUNDS_CHECKER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/chapters/libexec/chapter_bounds.py"
if [[ ! -f "$BOUNDS_CHECKER" ]]; then
    echo "[ERROR] companion bounds checker not found: $BOUNDS_CHECKER" >&2
    exit 1
fi
if [[ "$EXT" != mpg ]] && \
   ! python3 "$BOUNDS_CHECKER" "$VIDEO_FILE" "$OGM_FILE" --offset "$CHAPTER_OFFSET"; then
    echo "[ERROR] No chapters were written to $VIDEO_FILE." >&2
    exit 1
fi

CHAP_XML=$(mktemp /tmp/dvd_chapters_XXXXXX.xml)
python3 - "$OGM_FILE" "$CHAP_XML" "$CHAPTER_OFFSET" << 'XMLPY'
import sys, re

def parse_ts(ts):
    """Parse HH:MM:SS.mmm -> total seconds as float."""
    m = re.match(r'(\d+):(\d+):(\d+)\.(\d+)', ts)
    if not m:
        return 0.0
    h, mn, s, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
    ms_val = int(ms.ljust(3, '0')[:3])
    return h * 3600 + mn * 60 + s + ms_val / 1000.0

def format_ts(secs):
    """Format total seconds as HH:MM:SS.nnnnnnnnn (Matroska nanosecond precision)."""
    secs = max(0.0, secs)
    h = int(secs // 3600)
    secs -= h * 3600
    mn = int(secs // 60)
    secs -= mn * 60
    s = int(secs)
    ns = round((secs - s) * 1e9)
    return f'{h:02d}:{mn:02d}:{s:02d}.{ns:09d}'

offset = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0

# Parse OGM; skip comment lines (# ...) and blank lines.
with open(sys.argv[1]) as f:
    lines = f.read().strip().splitlines()

entries = {}
order   = []
for line in lines:
    m = re.match(r'CHAPTER(\d+)(NAME)?=(.*)', line)
    if not m:
        continue
    num, is_name, val = m.group(1), m.group(2), m.group(3).strip()
    if num not in entries:
        entries[num] = {}
        order.append(num)
    if is_name:
        entries[num]['name'] = val
    else:
        entries[num]['time'] = val

xml = ['<?xml version="1.0" encoding="UTF-8"?>',
       '<!DOCTYPE Chapters SYSTEM "matroskachapters.dtd">',
       '<Chapters><EditionEntry>']
for num in order:
    raw_t = entries[num].get('time', '00:00:00.000')
    adjusted = parse_ts(raw_t) + offset
    t = format_ts(adjusted)
    n = entries[num].get('name', f'Chapter {int(num):02d}')
    xml.append(f'  <ChapterAtom>')
    xml.append(f'    <ChapterTimeStart>{t}</ChapterTimeStart>')
    xml.append(f'    <ChapterDisplay><ChapterString>{n}</ChapterString></ChapterDisplay>')
    xml.append(f'  </ChapterAtom>')
xml.append('</EditionEntry></Chapters>')

with open(sys.argv[2], 'w') as f:
    f.write('\n'.join(xml) + '\n')
XMLPY

# ==============================================================================
# Inject chapters into the video file
# ==============================================================================
echo "--- Adding chapters ---"
echo "  Video:    $VIDEO_FILE"
echo "  Chapters: $OGM_FILE"
echo ""

# Counted before any branch runs, because the MKV path edits in place: after
# mkvpropedit there is no "before" left to compare against. Packets, not decoded
# pictures, so this costs no decode.
#
# Comparing a packet count against a decoded-picture count assumes one packet
# carries one picture. That holds for the inputs these paths are built and
# tested for -- H.264 or MPEG-2 video in MP4, MKV or MPEG-PS, one coded frame
# per packet. It is not a property of those codecs in general: field-paired or
# multi-picture packetisations would break the comparison, and an input of that
# shape is outside what this script is verified against.
PRE_PACKETS=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$VIDEO_FILE" 2>/dev/null)
# Set by each branch to the count its operation is expected to preserve, or left
# empty where the operation may legitimately change it.
EXPECT_PACKETS=""

case "$EXT" in

    mkv)
        # mkvpropedit modifies the MKV container in-place.
        # No remux: the video/audio streams are not touched.
        # Uses Matroska XML for unambiguous format detection.
        echo "  MKV: injecting chapters in-place with mkvpropedit..."
        mkvpropedit "$VIDEO_FILE" --chapters "$CHAP_XML"
        rm -f "$CHAP_XML"
        echo ""
        echo "  Done. Chapters written to: $VIDEO_FILE"
        FINAL_OUTPUT="$VIDEO_FILE"
        EXPECT_PACKETS="$PRE_PACKETS"   # in-place edit: nothing may be lost
        ;;

    mp4)
        # MP4Box requires a remux -- mp4box cannot edit chapters in place
        # the way mkvpropedit does for MKV. Default target is the
        # original filename itself (matching the MKV path's in-place
        # behavior): the remux is written to a hidden temp file in the
        # SAME DIRECTORY as the target (so the final rename is a true
        # atomic same-filesystem mv, not a cross-filesystem copy), then
        # moved over the target and its original permissions restored.
        # Pass --output to write to a different path instead and leave
        # the original untouched.
        # Uses MP4Box's own simple text format (HH:MM:SS.mmm Chapter
        # Name), converted from the OGM file via a small Python helper.
        MP4_TARGET="${OUTPUT_FILE:-$VIDEO_FILE}"
        IN_PLACE=false
        [[ "$MP4_TARGET" == "$VIDEO_FILE" ]] && IN_PLACE=true

        ORIG_MODE=""
        if [[ "$IN_PLACE" == true ]]; then
            ORIG_MODE=$(stat -c '%a' "$VIDEO_FILE" 2>/dev/null || echo "")
        fi

        MP4_CHAP_TMP=$(mktemp /tmp/dvd_chapters_mp4_XXXXXX.txt)
        # Convert OGM to MP4Box simple format (HH:MM:SS.mmm Chapter Name),
        # applying the chapter offset to each timestamp.
        python3 - "$OGM_FILE" "$MP4_CHAP_TMP" "$CHAPTER_OFFSET" << 'MP4PY'
import sys, re

def parse_ts(ts):
    m = re.match(r'(\d+):(\d+):(\d+)\.(\d+)', ts)
    if not m: return 0.0
    h, mn, s, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
    return h * 3600 + mn * 60 + s + int(ms.ljust(3,'0')[:3]) / 1000.0

def format_ts_mp4(secs):
    secs = max(0.0, secs)
    h = int(secs // 3600); secs -= h * 3600
    mn = int(secs // 60); secs -= mn * 60
    s = int(secs)
    ms = round((secs - s) * 1000)
    return f'{h:02d}:{mn:02d}:{s:02d}.{ms:03d}'

offset = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0
with open(sys.argv[1]) as f: lines = f.read().strip().splitlines()
entries = {}; order = []
for line in lines:
    m = re.match(r'CHAPTER(\d+)(NAME)?=(.*)', line)
    if not m: continue
    num, is_name, val = m.group(1), m.group(2), m.group(3).strip()
    if num not in entries: entries[num] = {}; order.append(num)
    entries[num]['name' if is_name else 'time'] = val
with open(sys.argv[2], 'w') as f:
    for num in order:
        raw_t = entries[num].get('time', '00:00:00.000')
        t = format_ts_mp4(parse_ts(raw_t) + offset)
        n = entries[num].get('name', f'Chapter {int(num):02d}')
        f.write(f'{t} {n}\n')
MP4PY

        MP4_TMP_VIDEO=$(mktemp "$(dirname "$MP4_TARGET")/.dvd_add_chapters_tmp_XXXXXX.mp4")
        echo "  MP4: muxing chapters with MP4Box (remux required)..."
        MP4Box -add "$VIDEO_FILE" -chap "$MP4_CHAP_TMP" -new "$MP4_TMP_VIDEO"
        rm -f "$MP4_CHAP_TMP" "$CHAP_XML"

        # mktemp created the replacement 0600. Set the mode on the staged file
        # before publishing, so the target is never briefly private and a new
        # output is not left unreadable: in place it carries the mode it is
        # replacing, and otherwise a deliberate readable default.
        #
        # A failure here stops before the rename rather than being swallowed.
        # `|| true` would publish the mktemp file at 0600 -- exactly the defect
        # this is here to prevent -- and would do it silently. Refusing leaves
        # the target untouched and the staged file for cleanup() to remove, so
        # the run can simply be repeated.
        if [[ -n "$ORIG_MODE" ]]; then
            chmod "$ORIG_MODE" "$MP4_TMP_VIDEO" || {
                echo "[ERROR] Could not set mode $ORIG_MODE on the staged MP4;" \
                     "refusing to publish it with mktemp's private mode." >&2
                exit 1
            }
        else
            chmod 0644 -- "$MP4_TMP_VIDEO" || {
                echo "[ERROR] Could not make the staged MP4 readable;" \
                     "refusing to publish it with mktemp's private mode." >&2
                exit 1
            }
        fi
        # Last guard: whatever the chmod reported, the file about to become the
        # published output must actually be readable beyond its owner.
        _staged_mode=$(stat -c '%a' "$MP4_TMP_VIDEO" 2>/dev/null || echo 000)
        [[ $_staged_mode == *[4-7][0-7] || $_staged_mode == *[0-7][4-7] ]] || {
            echo "[ERROR] Staged MP4 is mode $_staged_mode, readable only by its" \
                 "owner; refusing to publish it." >&2
            exit 1
        }
        mv -f "$MP4_TMP_VIDEO" "$MP4_TARGET"
        MP4_TMP_VIDEO=""   # moved -- nothing left for cleanup() to remove

        echo ""
        if [[ "$IN_PLACE" == true ]]; then
            echo "  Done. Chapters written to: $MP4_TARGET"
        else
            echo "  Done. Chapters written to: $MP4_TARGET"
            echo "  Original file unchanged:   $VIDEO_FILE"
        fi
        FINAL_OUTPUT="$MP4_TARGET"
        EXPECT_PACKETS="$PRE_PACKETS"   # -add is a stream copy: nothing may be lost
        ;;

    mpg)
        # MPEG-2 program stream: transcode to MKV via ffmpeg, then inject
        # chapters in-place with mkvpropedit.
        #
        # Why not stream copy throughout:
        #   VOB concatenation produces non-monotonous DTS and no reliable
        #   container duration.  Stream-copying into MKV inherits these broken
        #   timestamps, resulting in a near-zero reported duration and a file
        #   that exits immediately on playback.
        #
        # Fixes applied:
        #   -fflags +genpts  -- regenerate PTS from scratch, discarding the
        #                       broken VOB timestamps entirely.
        #   -vcodec copy     -- video bitstream unchanged; only timestamps fixed.
        #   -acodec aac      -- transcode AC3 to AAC 192k.  AAC is universally
        #                       supported (VLC, mpv, browsers, TVs) and avoids
        #                       the AC3 S/PDIF passthrough issues with VLC.
        #                       Original AC3 is preserved in the source .mpg.
        #
        # Output filename replaces .mpg with .mkv.
        VIDEO_STEM="${VIDEO_FILE%.*}"
        if [[ -z "$OUTPUT_FILE" ]]; then
            OUTPUT_FILE="${VIDEO_STEM}.mkv"
        fi
        MPG_TMP_VIDEO=$(mktemp "$(dirname -- "$OUTPUT_FILE")/.dvd_add_chapters_mpg_XXXXXX.mkv")
        echo "  MPG: transcoding to MKV with timestamp repair (ffmpeg)..."
        echo "       Video: stream copy  |  Audio: AC3 -> AAC 192k"
        echo "  Output: $OUTPUT_FILE"
        FFMPEG_LOG=$(mktemp /tmp/dvd_add_chapters_ffmpeg_XXXXXX.log)
        ffmpeg -y -fflags +genpts -i "$VIDEO_FILE" \
            -map 0:v:0 -map 0:a:0 \
            -vcodec copy -acodec aac -b:a 192k \
            "$MPG_TMP_VIDEO" 2>&1 | tee "$FFMPEG_LOG"
        check_for_source_corruption "$FFMPEG_LOG"
        if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
            SAVED_LOG="${OUTPUT_FILE%.*}_ffmpeg_warnings.log"
            # mktemp creates its file 0600. This log is the evidence a person or a
            # later tool has to read, so it is published deliberately readable
            # rather than inheriting the private mode of the scratch file.
            chmod 0644 -- "$FFMPEG_LOG"
            mv -f "$FFMPEG_LOG" "$SAVED_LOG"
            SOURCE_CORRUPTION_LOG="$SAVED_LOG"
            print_corruption_warning
        else
            rm -f "$FFMPEG_LOG"
        fi
        if ! python3 "$BOUNDS_CHECKER" "$MPG_TMP_VIDEO" "$OGM_FILE" --offset "$CHAPTER_OFFSET"; then
            echo "[ERROR] No chapters were written; the timestamp-repaired output was discarded." >&2
            exit 1
        fi
        # Inject into the repaired candidate, then publish it in one rename.
        # A bounds refusal therefore cannot replace an existing output or
        # leave a final-looking unchaptered MKV behind.
        mkvpropedit "$MPG_TMP_VIDEO" --chapters "$CHAP_XML"
        if [[ -e "$OUTPUT_FILE" ]]; then
            chmod --reference="$OUTPUT_FILE" "$MPG_TMP_VIDEO"
        else
            chmod --reference="$VIDEO_FILE" "$MPG_TMP_VIDEO"
        fi
        mv -f -- "$MPG_TMP_VIDEO" "$OUTPUT_FILE"
        MPG_TMP_VIDEO=""
        rm -f "$CHAP_XML"
        CHAP_XML=""
        echo ""
        echo "  Done. MKV with chapters: $OUTPUT_FILE"
        echo "  Original MPG unchanged:  $VIDEO_FILE"
        FINAL_OUTPUT="$OUTPUT_FILE"
        # Not enforced here, and deliberately not called verified either.
        # Video is -vcodec copy, so the count is expected to carry across; a
        # shortfall is a real loss of pictures, not a normal outcome. But
        # -vcodec copy never decodes the damaged frames this branch exists for,
        # and +genpts discarding a packet is no evidence that the picture was
        # unrecoverable -- so failing the run would refuse recoveries that may
        # be the best available result, while passing it silently would report
        # preservation nobody established. A shortfall is therefore surfaced as
        # output requiring review, and the corruption scan above says what was
        # damaged -- not that every omission was necessary.
        EXPECT_PACKETS=""
        ;;
esac

# ==============================================================================
# Presentation check on the chaptered deliverable
#
# Chapter insertion is the last thing that touches the file, so this is the only
# place the delivered result can be checked. It matters most on the MP4 path,
# where MP4Box remuxes: an edit list can place samples outside the presented
# window, and they then stay in the file, still counted by -count_packets, while
# a player never shows them. No decode error is raised either -- the only way to
# see it is to count the pictures that actually emerge and compare.
#
# -vsync 0 states that the count is of pictures decoded rather than of pictures
# a muxer chose to emit; frame-rate synchronisation may otherwise duplicate or
# drop to reach an output rate. (-fps_mode passthrough is the newer spelling and
# is rejected by ffmpeg 4.4.)
# ==============================================================================
echo ""
echo "Verifying the chaptered output presents every picture..."
FINAL_PACKETS=$(ffprobe -v error -select_streams v:0 -count_packets \
    -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$FINAL_OUTPUT" 2>/dev/null)
CHAPTER_PROGRESS=$(mktemp "${TMPDIR:-/tmp}/dvd_chapters_decode_XXXXXX")
if ! ffmpeg -v error -xerror -progress "$CHAPTER_PROGRESS" -i "$FINAL_OUTPUT" \
        -map 0:v:0 -map '0:a:0?' -vsync 0 -f null - 2>/dev/null; then
    rm -f "$CHAPTER_PROGRESS"
    echo "[ERROR] The chaptered output failed a full decode: $FINAL_OUTPUT" >&2
    exit 1
fi
FINAL_DECODED=$(awk -F= '/^frame=/ {n=$2} END {print n+0}' "$CHAPTER_PROGRESS")
rm -f "$CHAPTER_PROGRESS"
# A missing, empty or malformed report yields 0 here, which is never valid for a
# file that just had chapters written into it -- so it fails rather than passes.
if [[ ! "$FINAL_PACKETS" =~ ^[0-9]+$ || ! "$FINAL_DECODED" =~ ^[0-9]+$ ]] \
   || (( FINAL_DECODED == 0 )); then
    echo "[ERROR] Could not count pictures in the chaptered output: $FINAL_OUTPUT" >&2
    exit 1
fi
if (( FINAL_DECODED != FINAL_PACKETS )); then
    echo "[ERROR] The chaptered output stores $FINAL_PACKETS pictures but only" \
         "$FINAL_DECODED decode:" >&2
    echo "        $(( FINAL_PACKETS - FINAL_DECODED )) hidden by presentation metadata." >&2
    exit 1
fi
# Equal stored and decoded counts alone do not prove preservation: an operation
# that lost a packet together with its picture leaves them equal and short. The
# stream-copy branches therefore also hold the output to the count taken before
# they ran.
if [[ -n "$EXPECT_PACKETS" ]]; then
    if [[ ! "$EXPECT_PACKETS" =~ ^[0-9]+$ ]]; then
        echo "[ERROR] Could not count pictures in the input before chaptering;" \
             "cannot confirm the output preserved them." >&2
        exit 1
    fi
    if (( FINAL_PACKETS != EXPECT_PACKETS )); then
        echo "[ERROR] The chaptered output holds $FINAL_PACKETS pictures;" \
             "the input held $EXPECT_PACKETS." >&2
        echo "        A chapter operation must not add or remove pictures." >&2
        exit 1
    fi
    echo "  Pictures: $FINAL_DECODED decoded, matches $FINAL_PACKETS stored and" \
         "$EXPECT_PACKETS before chaptering"
else
    # Not enforced: see the branch that cleared EXPECT_PACKETS. A shortfall is
    # reported as recovered output requiring review, never as preservation
    # verified -- nothing here establishes that the missing pictures were
    # unrecoverable.
    if [[ "$PRE_PACKETS" =~ ^[0-9]+$ ]] && (( FINAL_PACKETS != PRE_PACKETS )); then
        echo "  Pictures: $FINAL_DECODED decoded, matches $FINAL_PACKETS stored;" \
             "the source held $PRE_PACKETS." >&2
        echo "  [REVIEW] $(( PRE_PACKETS - FINAL_PACKETS )) source picture(s) are not in" \
             "the output. This is a recovered result, not verified preservation:" >&2
        echo "           check the corruption log before treating it as complete." >&2
    elif [[ "$PRE_PACKETS" =~ ^[0-9]+$ ]]; then
        echo "  Pictures: $FINAL_DECODED decoded, matches $FINAL_PACKETS stored and" \
             "$PRE_PACKETS in the source"
    else
        echo "  Pictures: $FINAL_DECODED decoded, matches $FINAL_PACKETS stored" \
             "(source count unavailable -- preservation not established)"
    fi
fi

# ==============================================================================
# Integrity hash and run log
#
# Records the same provenance information as dvd_transcode.sh: inputs, resolved
# offset, output file, and an XXH64 hash of the final chaptered file.
# The log sits next to the output file with a _chapters_added.log suffix.
# xxhsum is optional -- the log is still written if it is absent.
# ==============================================================================
FINAL_STEM="${FINAL_OUTPUT%.*}"
LOG_FILE="${FINAL_STEM}_chapters_added.log"
RUN_DATE=$(date -u "+%Y-%m-%d %H:%M:%S UTC")
HOST=$(hostname -s 2>/dev/null || echo "unknown")
NUM_CHAPTERS=$(grep -c '^CHAPTER[0-9]*NAME=' "$OGM_FILE" 2>/dev/null || echo 0)

FINAL_HASH=""
if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo ""
    echo "--- Integrity verification (XXH64) ---"
    FINAL_HASH=$(xxhsum -H3 "$FINAL_OUTPUT" 2>/dev/null \
        | awk '{print $NF}' || echo "")
    if [[ -n "$FINAL_HASH" ]]; then
        echo "  XXH64: $FINAL_HASH  $FINAL_OUTPUT"
    fi
fi

FINAL_SIZE_H=$(du -h  "$FINAL_OUTPUT" 2>/dev/null | cut -f1 || echo "?")
FINAL_SIZE_B=$(du -b  "$FINAL_OUTPUT" 2>/dev/null | cut -f1 || echo "?")

{
    echo "=================================================="
    echo "  dvd_add_chapters.sh run log"
    echo "=================================================="
    if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
        echo "  !!!! WARNING: SOURCE CORRUPTION DETECTED -- SEE BELOW !!!!"
        echo "=================================================="
    fi
    echo "  Script version : $SCRIPT_VERSION"
    echo "  Run date       : $RUN_DATE"
    echo "  Host           : $HOST"
    echo "--------------------------------------------------"
    echo "  Inputs"
    echo "    Video file   : $VIDEO_FILE"
    echo "    Chapter file : $CHAPTER_SOURCE"
    if [[ -n "$NAMES_FILE" ]]; then
        echo "    Names file   : $NAMES_FILE"
    fi
    echo "--------------------------------------------------"
    echo "  Chapters"
    echo "    Count        : $NUM_CHAPTERS"
    if [[ "$CHAPTER_OFFSET" != "0" && "$CHAPTER_OFFSET" != "0.0" ]]; then
        echo "    PTS offset   : +${CHAPTER_OFFSET}s applied to all chapter timestamps"
    fi
    echo "--------------------------------------------------"
    echo "  Output"
    echo "    File         : $FINAL_OUTPUT"
    echo "    Size         : $FINAL_SIZE_H  ($FINAL_SIZE_B bytes)"
    if [[ -n "$FINAL_HASH" ]]; then
        echo "    XXH64        : $FINAL_HASH"
    fi
    if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
        echo "--------------------------------------------------"
        echo "  !! SOURCE CORRUPTION DETECTED during conversion !!"
        echo "     ffmpeg reported timestamp/decode errors -- chapters and"
        echo "     playback after the affected point may be wrong."
        if [[ -n "$SOURCE_CORRUPTION_LOG" ]]; then
            echo "     Full ffmpeg log: $SOURCE_CORRUPTION_LOG"
        fi
        echo "     See dvd_remove_segment.sh to cut out a foreign-content splice."
    fi
    echo "=================================================="
} > "$LOG_FILE"

echo ""
echo "========================================="
echo "  Chapter injection complete"
echo "========================================="
echo "  Output : $FINAL_OUTPUT  ($FINAL_SIZE_H)"
if [[ -n "$FINAL_HASH" ]]; then
    echo "  XXH64  : $FINAL_HASH"
fi
echo "  Log    : $LOG_FILE"
echo ""
if [[ "$SOURCE_CORRUPTION_DETECTED" == true ]]; then
    print_corruption_warning
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
