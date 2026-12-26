#!/usr/bin/env bash
# ==============================================================================
# chapters.sh apply — add canonical chapter marks to an MKV or MP4.
#
# Locates chapters.txt (already in mkvmerge OGM format) in <stem>.annotations/
# and writes them to either the supplied MKV/MP4 itself or a matching video in
# the enhanced/ subdirectory using the appropriate tool:
#   - MKV: mkvpropedit
#   - MP4: MP4Box (proven working, unlike ffmpeg's chapter handling)
#
# Re-running after chapters.sh text-edit is safe: the chapter track is replaced
# wholesale, so there is no accumulation or duplication.
#
# Works on either timeline this pipeline cares about: a DV file's own
# chapters, or an extracted/trimmed DVD mpg's chapters -- both are stored the
# same way, in <media_dir>/<stem>.annotations/chapters.txt.
#
# An existing MKV or MP4 is the target automatically. For a source file or an
# annotations directory, videos are found via
# <enhanced-dir>/<stem>*.{mkv,mp4}. When multiple epochs exist, the user chooses.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

DIALOG="zenity"

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log() { printf '[INFO] %s\n' "$*"; }

usage() {
    cat <<'EOF'
Usage:
  chapters.sh apply [OPTIONS] MEDIA [CHAPTER_FILE]

Description:
  Apply chapters to an MKV or MP4. Without CHAPTER_FILE, chapters are read from
  MEDIA.annotations. With CHAPTER_FILE, MEDIA must be the target MKV or MP4 and
  the file may be OGM format or a plain "Title MM:SS" list.

Arguments:
  MEDIA                   Media path, annotations directory, or bare stem.
  CHAPTER_FILE            Optional standalone chapter list.

Options:
      --dir DIR           Resolve a bare media stem in DIR.
      --enhanced-dir DIR  Search DIR instead of using a supplied MKV/MP4 or
                          the default enhanced/ directory.
      --format FORMAT     Restrict target format to mkv or mp4.
      --dry-run           Show the selected target and chapters without writing.
      --keep-timeline     Apply an MPG's marks as written. By default marks
                          from <stem>.annotations beside <stem>.mpg are moved
                          earlier by the MPG's audio lead-in, because they are
                          container time and a derivative made from the MPG
                          starts at its first picture. Keep them for a target
                          that preserved the lead-in.
  -y, --yes               Apply without displaying the confirmation dialog.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

Examples:
  chapters.sh apply capture.dv
  chapters.sh apply finished-video.mp4
  chapters.sh apply video.mkv chapters.txt
  chapters.sh apply video.mp4 chapters.txt
  chapters.sh apply --dry-run transfer.mpg
  chapters.sh apply --format mp4 --enhanced-dir exports capture.dv

Dependencies:
  python3, zenity, mkvpropedit for MKV, and MP4Box plus ffprobe for MP4
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ------------------------------------------------------------------------------
# Arguments.
# ------------------------------------------------------------------------------
DIR_OVERRIDE=""
ENHANCED_DIR_OVERRIDE=""
DRY_RUN=0
KEEP_TIMELINE=0
INPUT=""
CHAPTER_FILE=""
FORCE_FORMAT=""
ASSUME_YES=0
POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)             (( $# >= 2 )) || usage_error "--dir requires a directory"; DIR_OVERRIDE="$2"; shift 2 ;;
        --dir=*)           DIR_OVERRIDE="${1#*=}"; shift ;;
        --enhanced-dir)    (( $# >= 2 )) || usage_error "--enhanced-dir requires a directory"; ENHANCED_DIR_OVERRIDE="$2"; shift 2 ;;
        --enhanced-dir=*)  ENHANCED_DIR_OVERRIDE="${1#*=}"; shift ;;
        --format)          (( $# >= 2 )) || usage_error "--format requires mkv or mp4"; FORCE_FORMAT="$2"; shift 2 ;;
        --format=*)        FORCE_FORMAT="${1#*=}"; shift ;;
        --dry-run)         DRY_RUN=1; shift ;;
        --keep-timeline)   KEEP_TIMELINE=1; shift ;;
        -y|--yes)          ASSUME_YES=1; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)         usage; exit 0 ;;
        --)                shift; POSITIONAL+=("$@"); break ;;
        -*)                usage_error "unknown option: $1" ;;
        *)                 POSITIONAL+=("$1"); shift ;;
    esac
done

(( ${#POSITIONAL[@]} >= 1 && ${#POSITIONAL[@]} <= 2 )) || \
    usage_error "MEDIA and an optional CHAPTER_FILE are required"
INPUT="${POSITIONAL[0]}"
if (( ${#POSITIONAL[@]} == 2 )); then CHAPTER_FILE="${POSITIONAL[1]}"; fi
if [[ -n "$FORCE_FORMAT" ]]; then
    FORCE_FORMAT="${FORCE_FORMAT,,}"
    [[ "$FORCE_FORMAT" == "mkv" || "$FORCE_FORMAT" == "mp4" ]] || \
        usage_error "--format must be mkv or mp4"
fi
command -v python3       >/dev/null 2>&1 || die "python3 not found"
if (( ASSUME_YES == 0 && DRY_RUN == 0 )); then
    command -v "$DIALOG" >/dev/null 2>&1 || die "zenity not found (sudo apt install zenity)"
fi

# ------------------------------------------------------------------------------
# Resolve <media_dir>/<stem>.annotations/ (same logic as chapters.sh text-edit).
#
# Accepts, in order:
#   1. A path that already points at a "*.annotations" directory.
#   2. A path to an existing media file -- its own dir/stem are used.
#   3. A bare stem (file need not exist) -- requires --dir.
# A playable media file is NOT required here (unlike chapters.sh viewer-edit):
# applying only needs to know where chapters.txt and enhanced/ live,
# both of which are derivable from dir+stem alone.
# ------------------------------------------------------------------------------
DIRECT_TARGET=""
if [[ -d "$INPUT" && "$INPUT" == *.annotations ]]; then
    ANNOTATIONS_DIR="${INPUT%/}"
    MEDIA_DIR=$(dirname -- "$ANNOTATIONS_DIR")
    MEDIA_STEM=$(basename -- "$ANNOTATIONS_DIR")
    MEDIA_STEM="${MEDIA_STEM%.annotations}"
elif [[ -f "$INPUT" ]]; then
    MEDIA_DIR=$(dirname -- "$INPUT")
    MEDIA_BASE=$(basename -- "$INPUT")
    MEDIA_STEM="${MEDIA_BASE%.*}"
    ANNOTATIONS_DIR="${MEDIA_DIR}/${MEDIA_STEM}.annotations"
    INPUT_EXT="${MEDIA_BASE##*.}"
    INPUT_EXT="${INPUT_EXT,,}"
    if [[ "$INPUT_EXT" == "mkv" || "$INPUT_EXT" == "mp4" ]]; then
        DIRECT_TARGET="$INPUT"
    fi
else
    MEDIA_BASE=$(basename -- "$INPUT")
    MEDIA_STEM="${MEDIA_BASE%.*}"
    [[ -n "$MEDIA_STEM" ]] || die "could not determine a media stem from: $INPUT"
    [[ -n "$DIR_OVERRIDE" ]] || die "'$INPUT' is not an existing file or .annotations dir -- pass --dir DIR"
    MEDIA_DIR="${DIR_OVERRIDE%/}"
    ANNOTATIONS_DIR="${MEDIA_DIR}/${MEDIA_STEM}.annotations"
fi

CHAPTERS_TXT="${ANNOTATIONS_DIR}/chapters.txt"
CHAPTERS_RAW="${ANNOTATIONS_DIR}/chapters_raw.tsv"
DV_SOURCE="${MEDIA_DIR}/${MEDIA_STEM}.dv"
MPG_SOURCE=""
for ext in mpg mpeg; do
    [[ -f "${MEDIA_DIR}/${MEDIA_STEM}.${ext}" ]] && MPG_SOURCE="${MEDIA_DIR}/${MEDIA_STEM}.${ext}"
done

if [[ -n "$CHAPTER_FILE" ]]; then
    [[ -n "$DIRECT_TARGET" ]] || die "with CHAPTER_FILE, MEDIA must be an existing MKV or MP4"
    [[ -f "$CHAPTER_FILE" ]] || die "chapter file not found: $CHAPTER_FILE"
    log "Chapter file: $CHAPTER_FILE"
    CHAPTER_PARENT="$(dirname -- "$CHAPTER_FILE")"
    CHAPTER_PARENT_NAME="$(basename -- "$CHAPTER_PARENT")"
    if [[ "$CHAPTER_PARENT_NAME" == *.annotations ]]; then
        CHAPTER_MEDIA_STEM="${CHAPTER_PARENT_NAME%.annotations}"
        DV_SOURCE="$(dirname -- "$CHAPTER_PARENT")/${CHAPTER_MEDIA_STEM}.dv"
        MPG_SOURCE=""
        for ext in mpg mpeg; do
            [[ -f "$(dirname -- "$CHAPTER_PARENT")/${CHAPTER_MEDIA_STEM}.${ext}" ]] \
                && MPG_SOURCE="$(dirname -- "$CHAPTER_PARENT")/${CHAPTER_MEDIA_STEM}.${ext}"
        done
    fi
else
    [[ -f "$CHAPTERS_TXT" ]] || die "no chapters.txt in $ANNOTATIONS_DIR — nothing to apply"
    [[ -f "$CHAPTERS_RAW" ]] || die "no chapters_raw.tsv in $ANNOTATIONS_DIR"
    log "Annotations : $ANNOTATIONS_DIR"
fi

# ------------------------------------------------------------------------------
# Resolve target location. An explicit search directory takes precedence; an
# existing MKV/MP4 is otherwise the direct target; other inputs use enhanced/.
# ------------------------------------------------------------------------------
if [[ -n "$ENHANCED_DIR_OVERRIDE" ]]; then
    ENHANCED_DIR="$ENHANCED_DIR_OVERRIDE"
elif [[ -n "$DIRECT_TARGET" ]]; then
    ENHANCED_DIR="$MEDIA_DIR"
else
    ENHANCED_DIR="${MEDIA_DIR}/enhanced"
fi

[[ -d "$ENHANCED_DIR" ]] || die "target directory not found: $ENHANCED_DIR"

log "Target dir  : $ENHANCED_DIR"
log "Stem        : $MEDIA_STEM"

# ------------------------------------------------------------------------------
# Find the upscaled video(s) — both MKV and MP4.
#
# Video names follow the pattern <stem>_..._maskN_<YYYYMMDD_HHMMSS>_....{mkv,mp4}.
# The embedded timestamp makes lexicographic sort == chronological sort, so the
# last entry in a sorted list is the most recent epoch.
# When multiple epochs exist the user is shown the list and can choose, with the
# most recent pre-selected at the top.
# ------------------------------------------------------------------------------
if [[ -n "$DIRECT_TARGET" && -z "$ENHANCED_DIR_OVERRIDE" ]]; then
    ALL_MATCHES=( "$DIRECT_TARGET" )
else
    shopt -s nullglob
    MKV_MATCHES=( "${ENHANCED_DIR}/${MEDIA_STEM}"*.mkv )
    MP4_MATCHES=( "${ENHANCED_DIR}/${MEDIA_STEM}"*.mp4 )
    ALL_MATCHES=()
    # daily_chapters.sh leaves a *.daily-chapters-recovery.* symlink beside a
    # video while a chapter edit is pending, and a pending edit outlives the
    # session that started it. Offering it as a target would write chapters
    # through a second name for a video whose own edits are still unapplied.
    for CANDIDATE in "${MKV_MATCHES[@]}" "${MP4_MATCHES[@]}"; do
        case "${CANDIDATE##*/}" in *.daily-chapters-recovery.*) continue ;; esac
        ALL_MATCHES+=( "$CANDIDATE" )
    done
    unset CANDIDATE
    shopt -u nullglob
fi

if [[ "${#ALL_MATCHES[@]}" -eq 0 ]]; then
    die "no MKV or MP4 matching ${MEDIA_STEM} in ${ENHANCED_DIR}"
fi

# Sort newest-looking names first without treating spaces, tabs, or newlines as
# separators. Embedded timestamps make this chronological for normal outputs.
mapfile -d '' -t ALL_SORTED < <(printf '%s\0' "${ALL_MATCHES[@]}" | sort -zr)

# Filter by format if forced
if [[ -n "$FORCE_FORMAT" ]]; then
    case "$FORCE_FORMAT" in
        mkv)
            FILTERED=()
            for f in "${ALL_SORTED[@]}"; do
                [[ "$f" == *.mkv ]] && FILTERED+=("$f")
            done
            ALL_SORTED=("${FILTERED[@]}")
            ;;
        mp4)
            FILTERED=()
            for f in "${ALL_SORTED[@]}"; do
                [[ "$f" == *.mp4 ]] && FILTERED+=("$f")
            done
            ALL_SORTED=("${FILTERED[@]}")
            ;;
    esac
    if [[ "${#ALL_SORTED[@]}" -eq 0 ]]; then
        die "no ${FORCE_FORMAT} files matching ${MEDIA_STEM}*.${FORCE_FORMAT} in ${ENHANCED_DIR}"
    fi
fi

TARGET_VIDEO=""
if [[ "${#ALL_SORTED[@]}" -eq 1 ]]; then
    TARGET_VIDEO="${ALL_SORTED[0]}"
else
    # Multiple epochs — list most-recent-first and let the user pick.
    VIDEO_ARGS=()
    for f in "${ALL_SORTED[@]}"; do VIDEO_ARGS+=( "$(basename -- "$f")" ); done
    VIDEO_CHOICE=$("$DIALOG" --list \
        --title="Multiple video epochs for ${MEDIA_STEM}" \
        --text="Choose the video to apply chapters to (most recent first):" \
        --width=900 --height=360 \
        --column="Video file" \
        "${VIDEO_ARGS[@]}" 2>/dev/null) \
        || die "cancelled"
    [[ -n "$VIDEO_CHOICE" ]] || die "cancelled"
    TARGET_VIDEO="${ENHANCED_DIR}/${VIDEO_CHOICE}"
fi

TARGET_EXT="${TARGET_VIDEO##*.}"
TARGET_BASENAME="$(basename -- "$TARGET_VIDEO")"
log "Video       : $TARGET_BASENAME (format: $TARGET_EXT)"

# Canonical DV annotations use the DV timeline. Refuse to apply them to a
# target with a materially different duration; checking only whether the last
# chapter fits can miss truncation after that chapter.
if [[ -f "$DV_SOURCE" ]]; then
    command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found (sudo apt install ffmpeg)"
    log "DV source   : $(basename -- "$DV_SOURCE")"
    if ! python3 - "$DV_SOURCE" "$TARGET_VIDEO" <<'PY'
import subprocess
import sys

source, target = sys.argv[1:]


def duration(path):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", path],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or "unknown ffprobe error"
        raise ValueError(f"could not read duration for {path}: {detail}")
    try:
        value = float(result.stdout.strip())
    except ValueError as exc:
        raise ValueError(f"invalid duration for {path}: {result.stdout.strip()!r}") from exc
    if value <= 0:
        raise ValueError(f"invalid duration for {path}: {value}")
    return value


try:
    source_duration = duration(source)
    target_duration = duration(target)
except ValueError as exc:
    print(f"[ERROR] DV/target duration check failed: {exc}", file=sys.stderr)
    raise SystemExit(2)

difference = target_duration - source_duration
print(
    f"  Duration check: DV {source_duration:.3f}s, target {target_duration:.3f}s, "
    f"difference {difference:+.3f}s"
)
if abs(difference) > 0.100:
    print(
        "[ERROR] Target duration differs from its annotation DV by more than "
        f"100 ms ({difference:+.3f}s).",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY
    then
        die "DV/target duration sanity check failed; chapters were not applied"
    fi
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/chapters-apply.XXXXXX")
MP4_TMP_VIDEO=""
cleanup() {
    local status=$?
    trap - EXIT
    rm -rf -- "$WORK_DIR"
    [[ -z "$MP4_TMP_VIDEO" ]] || rm -f -- "$MP4_TMP_VIDEO"
    exit "$status"
}
trap cleanup EXIT

# Normalize an explicitly supplied list to the same OGM representation used by
# the annotation workflow. Existing OGM files are accepted without conversion.
if [[ -n "$CHAPTER_FILE" ]]; then
    NORMALIZED_CHAPTERS="$WORK_DIR/chapters.ogm.txt"
    if grep -Eq '^CHAPTER[0-9]+=' "$CHAPTER_FILE"; then
        cp -- "$CHAPTER_FILE" "$NORMALIZED_CHAPTERS"
    else
        CONVERTER="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/convert.py"
        [[ -f "$CONVERTER" ]] || die "companion converter not found: $CONVERTER"
        python3 "$CONVERTER" "$CHAPTER_FILE" -o "$NORMALIZED_CHAPTERS"
    fi
    [[ -s "$NORMALIZED_CHAPTERS" ]] || die "chapter file contains no usable chapters"
    CHAPTERS_TXT="$NORMALIZED_CHAPTERS"
fi

# An MPEG program stream's marks are container time: mpv's time-pos on the
# MPG counts from the container start, where the audio begins, and the first
# picture comes a fraction of a second later. Every derivative this
# collection makes from an MPG -- the batch encodes, prepare_video.sh's
# masters and what the AI pipeline makes of them -- starts at that first
# picture, so a mark applied as written lands late by exactly the lead-in:
# two to twenty output frames, depending on the disc. The marks are moved
# earlier by the lead-in here, the same rebase enhance_video.sh performs for
# the batch. A mark inside the lead-in names the start and becomes zero.
if [[ -n "$MPG_SOURCE" && "$KEEP_TIMELINE" -eq 0 ]]; then
    command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found (sudo apt install ffmpeg)"
    command -v ffmpeg  >/dev/null 2>&1 || die "ffmpeg not found (sudo apt install ffmpeg)"
    log "MPG source  : $(basename -- "$MPG_SOURCE")"
    REBASED_CHAPTERS="$WORK_DIR/chapters.rebased.txt"
    LIBEXEC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    if ! python3 - "$LIBEXEC_DIR" "$MPG_SOURCE" "$TARGET_VIDEO" "$CHAPTERS_TXT" "$REBASED_CHAPTERS" <<'PY'
import re
import subprocess
import sys

libexec, mpg, target, chapters, out = sys.argv[1:]
sys.path.insert(0, libexec)
import cut_scan  # noqa: E402

origin = cut_scan.frame_origin(mpg)
video_secs = cut_scan.duration(mpg)  # the container, from its start
stream = subprocess.run(
    ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
     "stream=duration", "-of", "default=noprint_wrappers=1:nokey=1", mpg],
    check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
try:
    video_secs = float(stream)
except ValueError:
    video_secs -= origin
target_secs = cut_scan.duration(target)
difference = target_secs - video_secs
print(f"  Duration check: MPG pictures {video_secs:.3f}s, target {target_secs:.3f}s, "
      f"difference {difference:+.3f}s")
if abs(difference) > 0.5:
    print("[ERROR] Target duration differs from the MPG's picture stream by more than "
          f"500 ms ({difference:+.3f}s); is this the right MPG's derivative?",
          file=sys.stderr)
    raise SystemExit(1)


def parse(text):
    h, m, sec = text.split(":")
    return int(h) * 3600 + int(m) * 60 + float(sec)


def fmt(secs):
    return "%02d:%02d:%06.3f" % (secs // 3600, secs // 60 % 60, secs % 60)


lines = []
moved = 0
for line in open(chapters, encoding="utf-8").read().splitlines():
    match = re.match(r"^(CHAPTER\d+)=(\d+:\d+:\d+(?:\.\d+)?)$", line)
    if match:
        secs = max(0.0, parse(match.group(2)) - origin)
        line = f"{match.group(1)}={fmt(secs)}"
        moved += 1
    lines.append(line)
open(out, "w", encoding="utf-8").write("\n".join(lines) + "\n")
print(f"  Timeline: MPG marks are container time; the target starts at the first "
      f"picture, {origin:.6f}s later -- {moved} mark(s) moved earlier by that "
      f"(--keep-timeline applies them as written)")
PY
    then
        die "MPG timeline rebase failed; chapters were not applied"
    fi
    CHAPTERS_TXT="$REBASED_CHAPTERS"
fi

# Validate the normalized OGM timestamps against the exact target that will be
# modified. Do this before --dry-run reports success or the confirmation dialog
# is shown, so planning and application have the same refusal contract.
BOUNDS_CHECKER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/chapter_bounds.py"
[[ -f "$BOUNDS_CHECKER" ]] || die "companion bounds checker not found: $BOUNDS_CHECKER"
python3 "$BOUNDS_CHECKER" "$TARGET_VIDEO" "$CHAPTERS_TXT" \
    || die "chapter bounds validation failed; chapters were not applied"

# Format-specific note shown in the confirmation dialog.
# MKV: mkvpropedit rewrites only the Chapters element in-place — instantaneous.
# MP4: the moov atom (which contains chapters alongside the sample index) must
#      be resized and rewritten; MP4Box stream-copies A/V into a new container
#      file, then replaces the original.  No re-encode; no quality change.
case "$TARGET_EXT" in
    mkv) FORMAT_NOTE="(MKV: in-place edit — fast, safe to re-run)" ;;
    mp4|MP4) FORMAT_NOTE="(MP4: full container remux required — A/V streams are stream-copied, no quality loss; original replaced on success)" ;;
    *) FORMAT_NOTE="" ;;
esac

# ------------------------------------------------------------------------------
# Show chapter list and ask for confirmation.
#
# Using zenity --list (rows per chapter) rather than embedding the chapter list
# in --text: --text with a mix of literal \n escapes and actual newlines from a
# shell variable renders inconsistently across zenity/GTK versions.  A list
# dialog is consistent every run and matches the style of the other tools.
# ------------------------------------------------------------------------------
mapfile -t CHAP_LINES < <(python3 - "$CHAPTERS_TXT" <<'PY'
import re
import sys

entries = {}
order = []
with open(sys.argv[1], encoding="utf-8") as source:
    for line in source:
        match = re.match(r"CHAPTER(\d+)(NAME)?=(.*)", line.rstrip("\n"))
        if not match:
            continue
        number, is_name, value = match.groups()
        if number not in entries:
            entries[number] = {}
            order.append(number)
        entries[number]["title" if is_name else "time"] = value.strip()

for index, number in enumerate(order, 1):
    timestamp = entries[number].get("time", "00:00:00.000")
    title = entries[number].get("title", f"Chapter {index:02d}")
    print(f"{index}\t{timestamp}\t{title}")
PY
)
CHAPTER_COUNT="${#CHAP_LINES[@]}"
(( CHAPTER_COUNT > 0 )) || die "chapter file contains no usable chapters"

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY RUN — would apply ${CHAPTER_COUNT} chapter(s) to:"
    log "  $TARGET_BASENAME"
    for ln in "${CHAP_LINES[@]}"; do
        IFS=$'\t' read -r n tc title <<<"$ln"
        printf "  %02d  %s  %s\n" "$n" "$tc" "$title"
    done
    exit 0
fi

case "$TARGET_EXT" in
    mkv) command -v mkvpropedit >/dev/null 2>&1 || die "mkvpropedit not found (sudo apt install mkvtoolnix)" ;;
    mp4|MP4)
        command -v MP4Box >/dev/null 2>&1 || die "MP4Box not found (install it with install_gpac.sh, at the top of this repository)"
        command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found (sudo apt install ffmpeg)"
        ;;
    *) die "unsupported file format: $TARGET_EXT (only mkv and mp4 are supported)" ;;
esac

CHAPTER_REVIEW="$WORK_DIR/chapter_review.txt"
printf '%-4s  %-15s  %s\n' "#" "Time" "Title" >"$CHAPTER_REVIEW"
printf '%-4s  %-15s  %s\n' "---" "---------------" "-----" >>"$CHAPTER_REVIEW"
for ln in "${CHAP_LINES[@]}"; do
    IFS=$'\t' read -r n tc title <<<"$ln"
    printf '%-4s  %-15s  %s\n' "$n" "$tc" "$title" >>"$CHAPTER_REVIEW"
done

# Give each chapter a visible text row when the display is tall enough. Keep
# room for the title, explanatory text, and buttons, and cap the result below
# the full display height. The text view remains scrollable for unusually long
# chapter lists or when display dimensions cannot be queried.
DIALOG_HEIGHT=$((CHAPTER_COUNT * 24 + 190))
(( DIALOG_HEIGHT >= 420 )) || DIALOG_HEIGHT=420
SCREEN_HEIGHT=""
if command -v xdpyinfo >/dev/null 2>&1; then
    SCREEN_HEIGHT=$(xdpyinfo 2>/dev/null | awk '
        /dimensions:/ {
            split($2, dimensions, "x")
            print dimensions[2]
            exit
        }
    ' || true)
fi
if [[ "$SCREEN_HEIGHT" =~ ^[0-9]+$ ]] && (( SCREEN_HEIGHT > 240 )); then
    MAX_DIALOG_HEIGHT=$((SCREEN_HEIGHT - 120))
    (( DIALOG_HEIGHT <= MAX_DIALOG_HEIGHT )) || DIALOG_HEIGHT=$MAX_DIALOG_HEIGHT
else
    (( DIALOG_HEIGHT <= 900 )) || DIALOG_HEIGHT=900
fi

if (( ASSUME_YES == 0 )); then
    "$DIALOG" --text-info \
        --title="chapters — confirm" \
        --text="Apply all ${CHAPTER_COUNT} chapters to $TARGET_BASENAME?\n${FORMAT_NOTE}" \
        --filename="$CHAPTER_REVIEW" \
        --ok-label="Apply" \
        --cancel-label="Cancel" \
        --width=820 --height="$DIALOG_HEIGHT" \
        2>/dev/null || die "cancelled"
fi

# ------------------------------------------------------------------------------
# Apply based on file format.
# ------------------------------------------------------------------------------
log "Applying ${CHAPTER_COUNT} chapter(s)..."

add_chapters_mkv() {
    local target="$1"
    local chapters="$2"
    mkvpropedit "$target" --chapters "$chapters"
}

add_chapters_mp4() {
    local target="$1"
    local chapters="$2"
    # Convert OGM chapters to MP4Box simple format (HH:MM:SS.mmm Chapter Name)
    # This is the proven-working format from dvd_add_chapters.sh
    local mp4_chap_tmp="$WORK_DIR/chapters_mp4.txt"

    python3 - "$chapters" "$mp4_chap_tmp" <<'PY'
import sys, re

def parse_ts(ts):
    """Parse HH:MM:SS.mmm -> total seconds as float."""
    m = re.match(r'(\d+):(\d+):(\d+)\.(\d+)', ts)
    if not m:
        return 0.0
    h, mn, s, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
    ms_val = int(ms.ljust(3, '0')[:3])
    return h * 3600 + mn * 60 + s + ms_val / 1000.0

def format_ts_mp4(secs):
    """Format total seconds as HH:MM:SS.mmm for MP4Box."""
    secs = max(0.0, secs)
    h = int(secs // 3600)
    secs -= h * 3600
    mn = int(secs // 60)
    secs -= mn * 60
    s = int(secs)
    ms = round((secs - s) * 1000)
    return f'{h:02d}:{mn:02d}:{s:02d}.{ms:03d}'

# Parse OGM chapters.txt format: CHAPTERxx=timestamp and CHAPTERxxNAME=title
with open(sys.argv[1]) as f:
    lines = f.read().strip().splitlines()

entries = {}
order = []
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

# Write MP4Box simple format
with open(sys.argv[2], 'w') as f:
    for num in order:
        raw_t = entries[num].get('time', '00:00:00.000')
        t = format_ts_mp4(parse_ts(raw_t))
        n = entries[num].get('name', f'Chapter {int(num):02d}')
        f.write(f'{t} {n}\n')
PY

    if [ ! -s "$mp4_chap_tmp" ]; then
        rm -f "$mp4_chap_tmp"
        die "failed to convert chapters to MP4Box format"
    fi

    # Show the chapter list that will be applied
    echo ""
    echo "  Chapter list to apply:"
    while IFS= read -r line; do
        printf "    %s\n" "$line"
    done < "$mp4_chap_tmp"
    echo ""

    # Use MP4Box to add chapters (proven working approach from dvd_add_chapters.sh)
    log "Muxing chapters with MP4Box (remux required)..."

    # MP4Box requires a remux - write to temp file in same directory for atomic rename
    MP4_TMP_VIDEO=$(mktemp "$(dirname -- "$target")/.add_chapters_tmp_XXXXXX.mp4")

    # Run MP4Box with progress visible (just like dvd_add_chapters.sh)
    if ! MP4Box -add "$target" -chap "$mp4_chap_tmp" -new "$MP4_TMP_VIDEO"; then
        rm -f "$mp4_chap_tmp" "$MP4_TMP_VIDEO"
        die "MP4Box chapter addition failed"
    fi

    log "Validating remuxed MP4 before replacing the original..."
    if ! python3 - "$target" "$MP4_TMP_VIDEO" "$mp4_chap_tmp" <<'PY'
import collections
import json
import re
import subprocess
import sys

source_path, candidate_path, chapter_path = sys.argv[1:]


def probe(path):
    result = subprocess.run(
        [
            "ffprobe", "-v", "error", "-show_format", "-show_streams",
            "-show_chapters", "-of", "json", path,
        ],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or "unknown ffprobe error"
        raise ValueError(f"ffprobe could not read {path}: {detail}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise ValueError(f"ffprobe returned invalid JSON for {path}: {exc}") from exc


def media_streams(probe_data):
    # A chapter representation may itself add a data stream. Compare the media
    # streams whose preservation matters and whose count should not change.
    retained_types = {"video", "audio", "subtitle"}
    return collections.Counter(
        (stream.get("codec_type"), stream.get("codec_name"))
        for stream in probe_data.get("streams", [])
        if stream.get("codec_type") in retained_types
    )


def duration(probe_data, path):
    try:
        return float(probe_data["format"]["duration"])
    except (KeyError, TypeError, ValueError) as exc:
        raise ValueError(f"ffprobe did not report a valid duration for {path}") from exc


expected = []
timestamp_pattern = re.compile(r"^(\d+):(\d+):(\d+)\.(\d+)\s+(.*)$")
with open(chapter_path, encoding="utf-8") as chapter_file:
    for line_number, raw_line in enumerate(chapter_file, 1):
        line = raw_line.rstrip("\r\n")
        if not line:
            continue
        match = timestamp_pattern.match(line)
        if not match:
            raise ValueError(
                f"invalid generated chapter at line {line_number}: {line!r}"
            )
        hours, minutes, seconds, fraction, title = match.groups()
        start = (
            int(hours) * 3600
            + int(minutes) * 60
            + int(seconds)
            + int(fraction.ljust(3, "0")[:3]) / 1000.0
        )
        expected.append((start, title))

source = probe(source_path)
candidate = probe(candidate_path)

source_streams = media_streams(source)
candidate_streams = media_streams(candidate)
if candidate_streams != source_streams:
    raise ValueError(
        "media stream inventory changed: "
        f"source={dict(source_streams)}, candidate={dict(candidate_streams)}"
    )

source_duration = duration(source, source_path)
candidate_duration = duration(candidate, candidate_path)
if abs(candidate_duration - source_duration) > 0.050:
    raise ValueError(
        "duration changed by more than 50 ms: "
        f"source={source_duration:.6f}, candidate={candidate_duration:.6f}"
    )

actual_chapters = candidate.get("chapters", [])
if len(actual_chapters) != len(expected):
    raise ValueError(
        f"chapter count mismatch: expected {len(expected)}, "
        f"found {len(actual_chapters)}"
    )

for index, ((expected_start, expected_title), actual) in enumerate(
    zip(expected, actual_chapters), 1
):
    try:
        actual_start = float(actual["start_time"])
    except (KeyError, TypeError, ValueError) as exc:
        raise ValueError(f"chapter {index} has no valid start time") from exc
    actual_title = actual.get("tags", {}).get("title", "")
    if abs(actual_start - expected_start) > 0.002:
        raise ValueError(
            f"chapter {index} start mismatch: expected {expected_start:.3f}, "
            f"found {actual_start:.6f}"
        )
    if actual_title != expected_title:
        raise ValueError(
            f"chapter {index} title mismatch: expected {expected_title!r}, "
            f"found {actual_title!r}"
        )

print(
    f"Validated {len(expected)} chapter(s), {sum(source_streams.values())} "
    f"media stream(s), duration {candidate_duration:.3f} seconds."
)
PY
    then
        rm -f "$mp4_chap_tmp" "$MP4_TMP_VIDEO"
        MP4_TMP_VIDEO=""
        die "remuxed MP4 validation failed; original was not changed"
    fi

    rm -f "$mp4_chap_tmp"

    # mktemp creates the replacement 0600.  Restore the original file's
    # mode so chaptering never silently tightens permissions on a target
    # that other users or group members were able to read.
    chmod --reference="$target" "$MP4_TMP_VIDEO"

    # Replace original with temp file.  mv should never fail here (same
    # directory => same filesystem => atomic rename), but guard anyway so
    # the temp file is not orphaned if something unexpected goes wrong.
    if ! mv -f "$MP4_TMP_VIDEO" "$target"; then
        rm -f "$MP4_TMP_VIDEO"
        die "failed to replace $target with remuxed file"
    fi

    log "MP4 chapters applied successfully"
}

# Surrounding whitespace in a chapter title is never meaningful, and the two
# writers disagree about it: MP4 discards a leading or trailing run, while MKV
# keeps a leading one. Trimming here, once, before either writer sees the file,
# is what makes a stored title independent of the container it lands in and of
# what a future MP4Box or mkvtoolnix decides to do with padding. The MP4
# converter below trims too; doing it here makes the guarantee the writers'
# shared contract rather than one path's private habit.
TRIMMED_CHAPTERS="$WORK_DIR/chapters.trimmed.txt"
python3 - "$CHAPTERS_TXT" "$TRIMMED_CHAPTERS" <<'TRIM' || die "failed to normalize chapter titles"
import re
import sys

source, destination = sys.argv[1:3]
with open(source, encoding="utf-8") as chapters, \
     open(destination, "w", encoding="utf-8") as trimmed:
    for line in chapters:
        match = re.match(r"(CHAPTER\d+NAME=)(.*)", line.rstrip("\n"))
        if match:
            trimmed.write(f"{match.group(1)}{match.group(2).strip()}\n")
        elif line.endswith("\n"):
            trimmed.write(line)
        else:
            trimmed.write(line + "\n")
TRIM
CHAPTERS_TXT="$TRIMMED_CHAPTERS"

# Apply based on format
case "$TARGET_EXT" in
    mkv)
        add_chapters_mkv "$TARGET_VIDEO" "$CHAPTERS_TXT"
        ;;
    mp4|MP4)
        add_chapters_mp4 "$TARGET_VIDEO" "$CHAPTERS_TXT"
        ;;
    *)
        die "unsupported file format: $TARGET_EXT (only mkv and mp4 are supported)"
        ;;
esac

log "Done: chapters written to $TARGET_BASENAME"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
