#!/usr/bin/env bash
# ==============================================================================
# chapters.sh viewer-edit — chapter-aware media player for reviewing and editing
# chapter marks in-context, without leaving mpv.
#
# Presents a zenity chapter-selection menu, plays the media from the chosen
# chapter, then returns to the menu so you can jump to any other chapter.
# With --new, it can instead initialize annotations from embedded MP4 chapters
# or open an unchaptered video at the beginning so the first mark can be added.
#
# The overlay names the chapter the current frame belongs to, and within ten
# seconds of a mark shows that mark's time and the distance to it in frames,
# counting to 0 on the mark's own frame -- so backing up and stepping forward
# tells you exactly when you have reached it.
#
# In-mpv keys:
#   Page Up    next chapter
#   Page Down  previous chapter (smart: restarts current if > 2 s in, else goes back)
#   a   add chapter at current position (prompts for title)
#   r   rename chapter at current position (pre-filled with current title)
#   d   delete chapter at current position (asks for confirmation)
#   m   move chapter at current position to current playback time
#   [ ] playback speed -/+10%; { } halve/double; Backspace normal (mpv's defaults)
#
# All edit operations (a/r/d/m) pause playback, prompt via zenity, write the
# change atomically to chapters_raw.tsv, regenerate chapters.txt, and reload
# the in-memory chapter table — no mpv restart needed.
#
# Works on either timeline this pipeline cares about: a DV file's own
# chapters, or an extracted/trimmed DVD mpg's chapters -- both are stored the
# same way, in <media_dir>/<stem>.annotations/chapters_raw.tsv.
#
# For precision retime by typed timestamp, or for editing without mpv (e.g.
# media file on a slow drive), use chapters.sh text-edit instead.
# To add chapters to the MKV or MP4: chapters.sh apply <media_path>
#
# Raw .dv files are deinterlaced automatically for display. Other media is
# passed to mpv without forcing deinterlacing.
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  chapters.sh viewer-edit [OPTIONS] MEDIA

Description:
  Review and edit chapter marks while viewing MEDIA in mpv. MEDIA may be an
  existing video path or a bare filename stem resolved with --dir.

Options:
      --dir DIR     Resolve a bare media stem in DIR.
      --new         Create a new chapter set. Embedded MP4/M4V chapters are
                    imported when present; existing annotations are preserved.
      --defer-apply Save annotation edits without offering to apply them to
                    MEDIA, and print the command for applying them later.
      --defer-apply=quiet
                    Also omit the later-apply command. Intended for a calling
                    workflow that applies and verifies the result itself.
  -h, --help        Show this help and exit.
  -V, --version     Show the script version and exit.

Supported media:
  DV, MPG, MPEG, MKV, MP4, and M4V. DV video is deinterlaced for display.

Examples:
  chapters.sh viewer-edit capture.dv
  chapters.sh viewer-edit --new family-video.mp4
  chapters.sh viewer-edit --dir /archive/captures capture-name
EOF
}

# Pre-parse the complete executable body before beginning this potentially
# long interactive session. Replacing the installed script while it is running
# cannot then make Bash read a mixture of old and new top-level commands.
{
main() {
set -euo pipefail

VERSION="1.0.0"
DIALOG="zenity"

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ------------------------------------------------------------------------------
# Arguments.
# ------------------------------------------------------------------------------
DIR_OVERRIDE=""
NEW_CHAPTERS=false
DEFER_APPLY=false
DEFER_APPLY_HINT=true
INPUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)
            (( $# >= 2 )) || usage_error "--dir requires a directory"
            DIR_OVERRIDE="$2"; shift 2
            ;;
        --dir=*)   DIR_OVERRIDE="${1#*=}"; shift ;;
        --new)     NEW_CHAPTERS=true; shift ;;
        --defer-apply) DEFER_APPLY=true; shift ;;
        --defer-apply=quiet)
            DEFER_APPLY=true; DEFER_APPLY_HINT=false; shift ;;
        --defer-apply=*) usage_error "--defer-apply accepts only '=quiet'" ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --)
            shift
            (( $# == 1 )) || usage_error "exactly one MEDIA argument is required"
            [[ -z "$INPUT" ]] || usage_error "unexpected argument: $1"
            INPUT="$1"
            shift
            ;;
        -*)        usage_error "unknown option: $1" ;;
        *)
            [[ -z "$INPUT" ]] || usage_error "unexpected argument: $1"
            INPUT="$1"; shift
            ;;
    esac
done
[[ -n "$INPUT" ]] || usage_error "MEDIA is required"
[[ -t 0 ]] || die "viewer-edit requires an interactive terminal"
command -v "$DIALOG" >/dev/null 2>&1 || die "zenity not found (sudo apt install zenity)"
command -v mpv       >/dev/null 2>&1 || die "mpv not found"
command -v python3   >/dev/null 2>&1 || die "python3 not found (sudo apt install python3)"
command -v ffprobe   >/dev/null 2>&1 || die "ffprobe not found (sudo apt install ffmpeg)"

# ------------------------------------------------------------------------------
# Resolve the media file to play and its <stem>.annotations/ directory.
#
# Accepts:
#   1. A path to an existing media file -- used directly as DV_FILE.
#   2. A bare stem -- requires --dir, then tries known extensions in order.
#
# A playable file is mandatory (unlike chapters.sh text-edit, which can work from
# just an .annotations dir, since it doesn't need mpv).
# ------------------------------------------------------------------------------
MEDIA_EXTENSIONS=(dv mpg mpeg mkv mp4 m4v)

if [[ -f "$INPUT" ]]; then
    DV_FILE="$INPUT"
else
    MEDIA_BASE=$(basename -- "$INPUT")
    MEDIA_STEM="${MEDIA_BASE%.*}"
    [[ -n "$MEDIA_STEM" ]] || die "could not determine a media stem from: $INPUT"
    [[ -n "$DIR_OVERRIDE" ]] || die "'$INPUT' is not an existing file -- pass --dir DIR"

    DV_FILE=""
    for ext in "${MEDIA_EXTENSIONS[@]}"; do
        CANDIDATE="${DIR_OVERRIDE%/}/${MEDIA_STEM}.${ext}"
        if [[ -f "$CANDIDATE" ]]; then
            DV_FILE="$CANDIDATE"
            break
        fi
    done
    [[ -n "$DV_FILE" ]] || \
        die "no ${MEDIA_STEM}.{${MEDIA_EXTENSIONS[*]// /,}} found in ${DIR_OVERRIDE}"
fi

MEDIA_DIR=$(dirname -- "$DV_FILE")
MEDIA_BASE=$(basename -- "$DV_FILE")
MEDIA_STEM="${MEDIA_BASE%.*}"
ANNOTATIONS_DIR="${MEDIA_DIR}/${MEDIA_STEM}.annotations"
CHAPTERS_RAW="${ANNOTATIONS_DIR}/chapters_raw.tsv"
CHAPTERS_TXT="${ANNOTATIONS_DIR}/chapters.txt"

# Chapter navigation and editing must use the displayed video's actual frame
# grid. In particular, the deinterlaced Digital8, Hi8, and AVCHD distribution
# files are 60000/1001 fps, while their DV sources are 30000/1001 fps.
FRAME_RATE=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=avg_frame_rate,r_frame_rate \
    -of default=noprint_wrappers=1:nokey=1 -- "$DV_FILE" |
    awk -F/ '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 > 0 && $2 > 0 {
        if ($1 != 0) { print $1 "/" $2; exit }
    }')
[[ "$FRAME_RATE" =~ ^([0-9]+)/([0-9]+)$ ]] || \
    die "could not determine video frame rate for: $DV_FILE"
FRAME_RATE_NUM="${BASH_REMATCH[1]}"
FRAME_RATE_DEN="${BASH_REMATCH[2]}"
(( FRAME_RATE_NUM > 0 && FRAME_RATE_DEN > 0 )) || \
    die "invalid video frame rate '$FRAME_RATE' for: $DV_FILE"

MPV_VIDEO_OPTIONS=()
MPV_START_OPTIONS=()
if [[ "${MEDIA_BASE##*.}" == "dv" || "${MEDIA_BASE##*.}" == "DV" ]]; then
    MPV_VIDEO_OPTIONS+=(--deinterlace=yes)
fi

if [[ "$NEW_CHAPTERS" == false && ! -e "$CHAPTERS_RAW" && ! -e "$CHAPTERS_TXT" ]]; then
    printf '[INFO] No chapter annotations found for: %s\n' "$MEDIA_BASE"
    [[ -t 0 ]] || die "annotations are missing; use --new when running non-interactively"
    printf "Create a new chapter set now? [y/N] "
    read -r CREATE_ANSWER </dev/tty
    if [[ "$CREATE_ANSWER" =~ ^[Yy]$ ]]; then
        NEW_CHAPTERS=true
    else
        die "no chapter annotations created"
    fi
fi

if [[ "$NEW_CHAPTERS" == true ]]; then
    [[ ! -e "$CHAPTERS_RAW" && ! -e "$CHAPTERS_TXT" ]] || \
        die "chapter annotations already exist in $ANNOTATIONS_DIR; omit --new to review them"
    mkdir -p "$ANNOTATIONS_DIR"

    MEDIA_EXT="${MEDIA_BASE##*.}"
    MEDIA_EXT="${MEDIA_EXT,,}"
    if [[ "$MEDIA_EXT" == "mp4" || "$MEDIA_EXT" == "m4v" ]]; then
        command -v ffprobe >/dev/null 2>&1 || \
            die "ffprobe not found (sudo apt install ffmpeg)"
        python3 - "$CHAPTERS_RAW" "$CHAPTERS_TXT" "$DV_FILE" <<'PY'
import json, subprocess, sys

raw_path, txt_path, media_path = sys.argv[1:4]
probe = subprocess.run(
    ["ffprobe", "-v", "error", "-show_chapters", "-of", "json", media_path],
    check=True, capture_output=True, text=True)
data = json.loads(probe.stdout)
rows = []
for number, chapter in enumerate(data.get("chapters", []), 1):
    try:
        secs = float(chapter["start_time"])
    except (KeyError, TypeError, ValueError):
        continue
    tags = chapter.get("tags") or {}
    title = tags.get("title") or tags.get("TITLE") or f"Chapter {number}"
    title = str(title).replace("\t", " ").replace("\r", " ").replace("\n", " ")
    rows.append((secs, title))
rows.sort(key=lambda row: row[0])

with open(raw_path, "w", encoding="utf-8") as raw:
    raw.write("dv_secs\ttc\ttitle\n")
    for secs, title in rows:
        h = int(secs // 3600)
        m = int((secs % 3600) // 60)
        s = secs % 60
        raw.write(f"{secs:.6f}\t{h:02d}:{m:02d}:{s:06.3f}\t{title}\n")

with open(txt_path, "w", encoding="utf-8") as out:
    for number, (secs, title) in enumerate(rows, 1):
        h = int(secs // 3600)
        m = int((secs % 3600) // 60)
        s = secs % 60
        out.write(f"CHAPTER{number:02d}={h:02d}:{m:02d}:{s:06.3f}\n")
        out.write(f"CHAPTER{number:02d}NAME={title}\n")

PY
        IMPORTED_COUNT=$(awk -F '\t' 'NR > 1 && NF >= 3 {n++} END {print n+0}' "$CHAPTERS_RAW")
        if (( IMPORTED_COUNT > 0 )); then
            echo "Imported $IMPORTED_COUNT embedded chapter(s) from $MEDIA_BASE."
        else
            echo "No embedded chapters found; starting a new empty chapter set."
        fi
    else
        printf 'dv_secs\ttc\ttitle\n' > "$CHAPTERS_RAW"
        : > "$CHAPTERS_TXT"
        echo "Created a new empty chapter set."
    fi
else
    [[ -f "$CHAPTERS_RAW" ]] || \
        die "no chapters_raw.tsv in $ANNOTATIONS_DIR (use --new to create it)"
fi

# A newly initialized chapter set is precision work from the first frame.
# Keep every launch in this invocation paused, including an imported chapter
# selected from the picker, until the user explicitly presses Space.
if [[ "$NEW_CHAPTERS" == true ]]; then
    MPV_START_OPTIONS+=(--pause)
fi

echo "Media file  : $DV_FILE"
echo "Annotations : $ANNOTATIONS_DIR"
echo "Deinterlace : $([[ ${#MPV_VIDEO_OPTIONS[@]} -gt 0 ]] && echo yes || echo no)"
echo "Frame rate  : ${FRAME_RATE_NUM}/${FRAME_RATE_DEN}"
echo "Version     : $VERSION"

# ------------------------------------------------------------------------------
# Generate temp helper scripts.  Each is called via utils.subprocess from the
# Lua with args as an argv table (no shell involved, no quoting issues).
# Paths are passed via REVIEW_CHAP_FILE / REVIEW_CHAP_TXT env vars.
# A shared log helper writes to <annotations_dir>/review_chapters.log.
# ------------------------------------------------------------------------------
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/review_chapters.XXXXXX")
cp -- "$CHAPTERS_RAW" "$WORK_DIR/chapters_raw.initial"
if [[ -f "$CHAPTERS_TXT" ]]; then
    cp -- "$CHAPTERS_TXT" "$WORK_DIR/chapters_txt.initial"
else
    : > "$WORK_DIR/chapters_txt.initial"
fi
WRITE_HELPER="$WORK_DIR/write.sh"
RENAME_HELPER="$WORK_DIR/rename.sh"
DELETE_HELPER="$WORK_DIR/delete.sh"
MOVE_HELPER="$WORK_DIR/move.sh"
LUA="$WORK_DIR/review.lua"
cleanup() {
    local status=$?
    trap - EXIT
    rm -rf -- "$WORK_DIR"
    exit "$status"
}
trap cleanup EXIT

# --- write helper (a key): append new chapter row ----------------------------
cat > "$WRITE_HELPER" << 'HELPEREOF'
#!/usr/bin/env bash
# Args: $1=secs(float)  $2=title
# Env:  REVIEW_CHAP_FILE  REVIEW_CHAP_TXT
set -euo pipefail
secs="$1"; title="$2"
log_file="${REVIEW_CHAP_FILE%chapters_raw.tsv}review_chapters.log"
log() { printf '%s  write: %s\n' "$(date +'%H:%M:%S')" "$*" >> "$log_file"; }
log "secs=${secs} title=${title}"

tc=$(python3 - "$secs" <<'PY'
import sys
s = float(sys.argv[1])
h = int(s // 3600); m = int((s % 3600) // 60); x = s % 60
print(f'{h:02d}:{m:02d}:{x:06.3f}')
PY
)
[[ ! -f "$REVIEW_CHAP_FILE" ]] && printf 'dv_secs\ttc\ttitle\n' > "$REVIEW_CHAP_FILE"
printf '%s\t%s\t%s\n' "$secs" "$tc" "$title" >> "$REVIEW_CHAP_FILE"
log "appended tc=${tc}"

tmp="${REVIEW_CHAP_TXT}.tmp"
python3 - "$REVIEW_CHAP_FILE" "$tmp" << 'PY'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3: continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs//3600); m = int((secs%3600)//60); s = secs%60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PY
if cmp -s "$tmp" "$REVIEW_CHAP_TXT" 2>/dev/null; then rm -f "$tmp"
else mv -f "$tmp" "$REVIEW_CHAP_TXT"; fi
log "done"
HELPEREOF

# --- rename helper (r key): rewrite title of chapter at index ----------------
cat > "$RENAME_HELPER" << 'HELPEREOF'
#!/usr/bin/env bash
# Args: $1=idx(1-based time-sorted)  $2=new_title
# Env:  REVIEW_CHAP_FILE  REVIEW_CHAP_TXT
set -euo pipefail
idx="$1"; new_title="$2"
log_file="${REVIEW_CHAP_FILE%chapters_raw.tsv}review_chapters.log"
log() { printf '%s  rename: %s\n' "$(date +'%H:%M:%S')" "$*" >> "$log_file"; }
log "idx=${idx} new_title=${new_title}"

python3 - "$REVIEW_CHAP_FILE" "$idx" "$new_title" << 'PY'
import sys, os
raw, idx, new_title = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 3:
            # Keep the original secs STRING, not just its float value --
            # rename never changes timing, so every row's stored precision
            # (which can exceed 3 decimals -- see the "a"/"m" helpers'
            # %.6f writes) must survive unchanged. Sort by the float value
            # without discarding the string used to write it back out.
            rows.append([parts[0], parts[1], parts[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit(f"index {idx} out of range (have {len(rows)} chapters)")
rows[idx - 1][2] = new_title
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY

tmp="${REVIEW_CHAP_TXT}.tmp"
python3 - "$REVIEW_CHAP_FILE" "$tmp" << 'PY'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3: continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs//3600); m = int((secs%3600)//60); s = secs%60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PY
if cmp -s "$tmp" "$REVIEW_CHAP_TXT" 2>/dev/null; then rm -f "$tmp"
else mv -f "$tmp" "$REVIEW_CHAP_TXT"; fi
log "done"
HELPEREOF

# --- delete helper (d key): remove chapter at index --------------------------
cat > "$DELETE_HELPER" << 'HELPEREOF'
#!/usr/bin/env bash
# Args: $1=idx(1-based time-sorted)
# Env:  REVIEW_CHAP_FILE  REVIEW_CHAP_TXT
set -euo pipefail
idx="$1"
log_file="${REVIEW_CHAP_FILE%chapters_raw.tsv}review_chapters.log"
log() { printf '%s  delete: %s\n' "$(date +'%H:%M:%S')" "$*" >> "$log_file"; }
log "idx=${idx}"

python3 - "$REVIEW_CHAP_FILE" "$idx" << 'PY'
import sys, os
raw, idx = sys.argv[1], int(sys.argv[2])
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 3:
            # Keep the original secs STRING (not a reformatted float) so
            # deleting one chapter doesn't truncate every surviving row's
            # stored precision -- see the rename helper for the same fix.
            rows.append([parts[0], parts[1], parts[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit(f"index {idx} out of range (have {len(rows)} chapters)")
del rows[idx - 1]
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY

tmp="${REVIEW_CHAP_TXT}.tmp"
python3 - "$REVIEW_CHAP_FILE" "$tmp" << 'PY'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3: continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs//3600); m = int((secs%3600)//60); s = secs%60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PY
if cmp -s "$tmp" "$REVIEW_CHAP_TXT" 2>/dev/null; then rm -f "$tmp"
else mv -f "$tmp" "$REVIEW_CHAP_TXT"; fi
log "done"
HELPEREOF

# --- move helper (m key): update secs+tc of chapter at index -----------------
cat > "$MOVE_HELPER" << 'HELPEREOF'
#!/usr/bin/env bash
# Args: $1=idx(1-based time-sorted)  $2=new_secs(float)
# Env:  REVIEW_CHAP_FILE  REVIEW_CHAP_TXT
set -euo pipefail
idx="$1"; new_secs="$2"
log_file="${REVIEW_CHAP_FILE%chapters_raw.tsv}review_chapters.log"
log() { printf '%s  move: %s\n' "$(date +'%H:%M:%S')" "$*" >> "$log_file"; }
log "idx=${idx} new_secs=${new_secs}"

python3 - "$REVIEW_CHAP_FILE" "$idx" "$new_secs" << 'PY'
import sys, os
raw, idx, new_secs = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 3:
            # Keep the original secs STRING for rows we're not touching --
            # only the moved row's secs actually changes. See the rename
            # helper for why round-tripping every row through a float
            # reformat silently truncates stored precision.
            rows.append([parts[0], parts[1], parts[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit(f"index {idx} out of range (have {len(rows)} chapters)")
h = int(new_secs//3600); m = int((new_secs%3600)//60); s = new_secs%60
new_tc = "%02d:%02d:%06.3f" % (h, m, s)
# The moved row's secs is a genuinely new value -- write it at the same
# precision the "a" (add) helper uses (%.6f), not the 3-decimal precision
# that was silently truncating frame-accurate chapter points on every move.
rows[idx - 1][0] = "%.6f" % new_secs
rows[idx - 1][1] = new_tc
rows.sort(key=lambda r: float(r[0]))   # re-sort: move may change order
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY

tmp="${REVIEW_CHAP_TXT}.tmp"
python3 - "$REVIEW_CHAP_FILE" "$tmp" << 'PY'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3: continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs//3600); m = int((secs%3600)//60); s = secs%60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PY
if cmp -s "$tmp" "$REVIEW_CHAP_TXT" 2>/dev/null; then rm -f "$tmp"
else mv -f "$tmp" "$REVIEW_CHAP_TXT"; fi
log "done"
HELPEREOF

# The helper paths are regular files inside the private work directory. Make
# them executable only after all four heredocs have created their files.
chmod +x "$WRITE_HELPER" "$RENAME_HELPER" "$DELETE_HELPER" "$MOVE_HELPER"

# ------------------------------------------------------------------------------
# Generate the mpv Lua script.
# Quoted heredoc so all backslashes are literal.
# All env vars are read via os.getenv() inside Lua.
# ------------------------------------------------------------------------------
cat > "$LUA" << 'LUAEOF'
-- chapters.sh viewer-edit Lua — navigation and in-context chapter editing
--
-- Environment variables (set by the shell on the mpv launch):
--   REVIEW_CHAP_FILE    path to chapters_raw.tsv
--   REVIEW_CHAP_TXT     path to chapters.txt
--   REVIEW_WRITE_HELPER   helper: append new chapter   (a key)
--   REVIEW_RENAME_HELPER  helper: rename chapter        (r key)
--   REVIEW_DELETE_HELPER  helper: delete chapter        (d key)
--   REVIEW_MOVE_HELPER    helper: move chapter to here  (m key)
--   REVIEW_FPS_NUM        displayed video frame-rate numerator
--   REVIEW_FPS_DEN        displayed video frame-rate denominator
--
-- Keys:
--   n   next chapter
--   p   previous chapter (smart)
--   a   add chapter at current position
--   r   rename chapter at current position
--   d   delete chapter at current position
--   m   move chapter at current position to current playback time

local utils         = require 'mp.utils'
local chap_file     = os.getenv("REVIEW_CHAP_FILE")    or ""
local chap_txt      = os.getenv("REVIEW_CHAP_TXT")     or ""
local write_helper  = os.getenv("REVIEW_WRITE_HELPER") or ""
local rename_helper = os.getenv("REVIEW_RENAME_HELPER") or ""
local delete_helper = os.getenv("REVIEW_DELETE_HELPER") or ""
local move_helper   = os.getenv("REVIEW_MOVE_HELPER")  or ""
local fps_num       = tonumber(os.getenv("REVIEW_FPS_NUM")) or 30000
local fps_den       = tonumber(os.getenv("REVIEW_FPS_DEN")) or 1001
local chapters      = {}
local last_mtime    = 0

-- Debug log written beside chapters_raw.tsv.
local log_file = chap_file:gsub("chapters_raw%.tsv$", "review_chapters.log")
local function log(msg)
    local f = io.open(log_file, "a")
    if f then
        f:write(os.date("%H:%M:%S") .. "  lua: " .. msg .. "\n")
        f:close()
    end
end

-- Load and sort chapters from chapters_raw.tsv.
-- Called at startup, after every write, and by the periodic mtime check.
local function load_chapters()
    chapters = {}
    local f = io.open(chap_file, "r")
    if not f then return end
    f:read("*l")    -- skip header
    for line in f:lines() do
        line = line:gsub("\r", "")
        local secs, tc, title = line:match("([^\t]+)\t([^\t]+)\t(.*)")
        secs = tonumber(secs)
        if secs then
            chapters[#chapters + 1] = { secs=secs, tc=tc, title=title }
        end
    end
    f:close()
    table.sort(chapters, function(a, b) return a.secs < b.secs end)
end

-- Use the media's probed frame timebase. This is 30000/1001 for NTSC DV and
-- normally 60000/1001 for field-rate-deinterlaced distribution MP4 files.
-- Used to snap any
-- tracked position (known_pos) onto the exact frame mpv's own seek will
-- actually land on -- without this, known_pos could drift away from what's
-- really displayed when starting from an imprecise, not-yet-snapped
-- stored chapter value (e.g. a chapter still flagged by the snap tool):
-- nudging from an imprecise base compounds the SAME imprecision into
-- known_pos rather than correcting it, so pressing 'm' after nudging away
-- from such a chapter would write a value still off by the original gap,
-- just relocated to the wrong frame -- confirmed by direct simulation.
-- Defined ahead of CHAPTER_EPSILON below since that epsilon is now sized
-- directly off this frame duration.
local FRAME_SECS = fps_den / fps_num
local function frame_index(t)
    return math.floor(t * fps_num / fps_den + 0.5)
end
local function nearest_frame_secs(t)
    return frame_index(t) * fps_den / fps_num
end

-- Return the 1-based index of the chapter whose first DV frame is <= the
-- displayed DV frame, or 0 before the first chapter. Compare integer frame
-- numbers rather than floating timestamps: chapters_raw.tsv stores only six
-- decimals, so a full-frame timestamp epsilon made some previous frames count
-- as part of the new chapter and require two ',' presses to cross a boundary.
-- Snapping both sides to frame numbers also handles older unsnapped chapter
-- timestamps consistently with seek_to() and frame_step().
local function chapter_at(t)
    local t_frame = frame_index(t)
    for i = 1, #chapters do
        if t_frame < frame_index(chapters[i].secs) then return i - 1 end
    end
    return #chapters
end

-- pending_idx: the chapter index of a seek we've just issued but that mpv
-- hasn't confirmed landing on yet (cleared by the playback-restart handler
-- below). Used instead of re-deriving the chapter from time-pos on every
-- Page Up/Down press, in case time-pos or the displayed frame lag the seek target
-- for any reason -- see the diagnostics below; the exact mechanism on this
-- DV content is still unconfirmed (DV is intra-frame only, so the GOP
-- decode-catchup explanation that fits interframe-coded MPEG doesn't apply
-- here and was the wrong call).
local pending_idx = nil

-- known_pos: our own tracked "current position" for consecutive frame-step
-- presses, since a fresh mp.get_property_number("time-pos") read immediately
-- after our own seek can race and return the STALE pre-seek value if the
-- next key is pressed quickly -- confirmed directly in review_chapters.log:
-- alternating frame-step presses showing zero net displacement regardless
-- of direction, and rc-move computing a near-zero delta right after a real
-- multi-press nudge sequence, because it read time-pos before the last
-- nudge's seek had actually committed. Set by frame_step() to the target it
-- just asked mpv to seek to (not re-derived from a property read), and
-- invalidated (nil) by any OTHER navigation action so it never goes stale
-- outside of a tight nudge sequence.
local known_pos = nil
local preroll_target = nil
local preroll_restore_mute = nil
local preroll_restore_speed = nil
local review_start_idx = tonumber(os.getenv("REVIEW_START_IDX"))

local function draw_preroll_overlay()
    local label = review_start_idx and string.format("Preparing chapter %d...", review_start_idx)
        or "Preparing chapter..."
    mp.set_osd_ass(1280, 720,
        "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H000000&\\p1}" ..
        "m 0 0 l 1280 0 1280 720 0 720{\\p0}" ..
        "{\\an5\\pos(640,360)\\fs34\\1c&HFFFFFF&}" .. label)
end

-- internal_seek: true for the brief window between us issuing our own
-- "seek" command (seek_to() / frame_step()) and mpv confirming it via the
-- "seeking" property observer below. Lets that observer tell an external
-- seek (progress-bar click/drag, mouse wheel, native mpv seek keys -- any
-- of which change time-pos while we stay paused) apart from our own
-- commanded one -- confirmed as the cause of "d" deleting the wrong
-- chapter: those external seeks update the on-screen overlay correctly
-- (it always does a live time-pos read), but never touched known_pos,
-- which kept pointing at wherever the last Page Up/Down/frame-step had landed. The
-- "d"/"r"/"m" handlers read known_pos first, so they silently acted on
-- that stale position instead of the one actually shown on screen.
local internal_seek = false
local help_visible = false

-- Invalidate known_pos the instant playback actually resumes: nothing else
-- was clearing it when real, independent playback moved the position (e.g.
-- unpausing to play forward for a while, then re-pausing to nudge) -- so
-- frame_step() kept computing its baseline from a value that could be
-- seconds stale, and every nudge landed back near wherever known_pos was
-- last set regardless of how far the video had actually played. Confirmed
-- directly in review_chapters.log: live time-pos climbing steadily across
-- presses (playback advancing) while known_pos-derived base stayed fixed.
-- Once known_pos is nil, frame_step() and rc-move both fall back to a
-- fresh time-pos read, which is reliable once playback has genuinely
-- settled (the read-race only applied to OUR OWN just-issued seeks).
mp.observe_property("pause", "bool", function(name, val)
    if val == false and known_pos then
        log(string.format("pause observer: playback resumed, invalidating known_pos=%s",
            tostring(known_pos)))
        known_pos = nil
    end
end)

-- restore_pause_state: the a/r/d/m handlers all force pause=yes on entry
-- (so a dialog can't be answered while the video keeps playing underneath
-- it), then need to leave pause exactly as it was found on every exit path
-- -- success, cancel, or a guard clause. Unconditionally forcing pause=no
-- on exit (the previous pattern) silently resumed playback even when the
-- person was already paused before ever pressing the key, which is the
-- normal state during careful frame-by-frame review -- confirmed directly
-- from a report of playback resuming after a no-op move attempt.
local function restore_pause_state(was_paused)
    mp.set_property("pause", was_paused and "yes" or "no")
end

-- Forward-declared: the real definition lives further down (needs chapters/
-- chapter_at etc. already set up), but seek_to() below needs to call it
-- directly -- Lua's lexical scoping means a local defined later isn't
-- visible to code written earlier in the file, so it's declared here and
-- assigned there.
local draw_overlay

-- Seek to chapter <idx> (clamped) and flash its name in the OSD.
-- "absolute+exact" is the modern combined-flags form; --input-cmdlist on
-- this box confirms the older separate-args form (target, "absolute",
-- "exact") was ALSO being interpreted correctly here (legacy=Choice slot),
-- so this change is a syntax modernization, not a fix by itself.
local function seek_to(idx)
    if #chapters == 0 then return end
    if idx < 1 then idx = 1 end
    if idx > #chapters then idx = #chapters end
    pending_idx = idx
    local c = chapters[idx]
    local was_paused = mp.get_property_bool("pause", false)
    internal_seek = true   -- tells the "seeking" observer not to treat this as external
    mp.commandv("seek", tostring(c.secs), "absolute+exact")

    -- known_pos = the TRUE frame mpv will land on, not the raw stored
    -- c.secs: mpv's exact seek always snaps to the nearest real frame
    -- regardless of what we ask for, so if c.secs isn't itself frame-exact
    -- (a chapter still flagged by snap_chapters_to_frame.py), tracking the
    -- raw request instead of the true landing point would let that same
    -- imprecision compound into every subsequent nudge or move -- confirmed
    -- by direct simulation. This also gives frame_step() and rc-move a
    -- correct baseline immediately after a chapter jump, instead of
    -- falling back to a fresh time-pos read that can race (see known_pos
    -- comment above).
    known_pos = nearest_frame_secs(c.secs)

    log(string.format(
        "seek_to: idx=%d target_secs=%.6f was_paused=%s post-seek time-pos=%s seeking=%s",
        idx, c.secs, tostring(was_paused),
        tostring(mp.get_property_number("time-pos")),
        tostring(mp.get_property_bool("seeking"))))

    -- No pause-pulse here (deliberately removed): unpausing to "let a seek
    -- settle" means real-time playback runs for however long the Lua event
    -- round-trip takes before it manages to re-pause -- confirmed directly
    -- as the cause of Page Up/Down landing a frame or so PAST a chapter's true start
    -- while paused. The original "stuck on the previous frame" symptom this
    -- was meant to fix was very likely our own time-pos read race (now
    -- fixed via known_pos), not a real mpv limitation -- DV's exact seeks
    -- don't need decode catch-up to land correctly, paused or not.
    local ok, err = pcall(draw_overlay, known_pos)
    if not ok then mp.msg.error(err) end

    -- No mp.osd_message() here: the persistent overlay (draw_overlay, via
    -- the time-pos observer) already shows chapter/title/timecode at the
    -- same top-left position and updates the instant the seek lands. A
    -- flash message with near-identical text was stacking on top of it,
    -- which is what caused the doubled/overlapping OSD text.
end

-- current_chapter_idx: authoritative "what chapter are we on" used by Page Up/Down.
-- Prefers pending_idx (our own just-issued seek target) over chapter_at()
-- so rapid Page Up/Down presses advance from where we told mpv to go, not from a
-- time-pos/frame that may not yet reflect it. Falls back to known_pos (our
-- own tracked position, not subject to the confirmed time-pos read race)
-- before a live property read, which is only trusted when nothing has been
-- tracked at all (free playback, manual scrubbing, startup).
local function current_chapter_idx()
    if pending_idx then return pending_idx end
    return chapter_at(known_pos or mp.get_property_number("time-pos") or 0)
end

-- Clear pending_idx once mpv confirms the seek actually landed and playback
-- resumed, so chapter_at(time-pos) becomes authoritative again for any
-- navigation not driven by our own seek_to() (manual scrubbing, etc).
mp.register_event("playback-restart", function()
    log(string.format(
        "playback-restart fired: pending_idx=%s known_pos=%s time-pos=%s pause=%s",
        tostring(pending_idx), tostring(known_pos),
        tostring(mp.get_property_number("time-pos")),
        tostring(mp.get_property_bool("pause"))))
    pending_idx = nil
    -- Our own seek (if this restart was for one) has now landed, so the
    -- next "seeking" event -- whatever triggers it -- must be re-evaluated
    -- from scratch; default back to "assume external" until seek_to()/
    -- frame_step() next set this true for a seek they're about to issue.
    internal_seek = false
end)

mp.observe_property("seeking", "bool", function(name, val)
    log(string.format(
        "seeking observer fired: val=%s time-pos=%s pause=%s internal_seek=%s known_pos=%s",
        tostring(val), tostring(mp.get_property_number("time-pos")),
        tostring(mp.get_property_bool("pause")), tostring(internal_seek),
        tostring(known_pos)))

    -- A seek starting that we did NOT just issue ourselves (progress-bar
    -- click/drag, mouse wheel, native mpv seek keys, etc.) means known_pos
    -- no longer describes where playback actually is. Leaving it set would
    -- let the a/r/d/m handlers silently act on that stale position instead
    -- of the one the overlay is showing (the overlay is always a live
    -- time-pos read, so it's already correct) -- confirmed as the cause of
    -- "d" deleting the wrong chapter. Falling back to nil here means those
    -- handlers re-derive from a fresh time-pos read instead.
    if val == true and not internal_seek then
        log("seeking observer: external seek detected, invalidating known_pos")
        known_pos = nil
    end
end)

-- Update the title bar chapter count and key reference.
local function update_title()
    mp.set_property("title", string.format(
        "chapters: %d chapters  [PgUp/PgDn=chapter  arrows=seek  ,/.=frame  a=add  r=rename  d=delete  m=move  h=help  q=quit]",
        #chapters))
end

-- Call a helper script via utils.subprocess with direct execve (no shell).
-- Returns true on success, false + logs error on failure.
local function run_helper(name, helper_path, args)
    local full_args = { helper_path }
    for _, v in ipairs(args) do full_args[#full_args + 1] = v end
    local res = utils.subprocess({
        args = full_args,
        env = {
            "REVIEW_CHAP_FILE=" .. chap_file,
            "REVIEW_CHAP_TXT="  .. chap_txt,
            "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
        },
        cancellable = false,
        capture_stdout = true,
        capture_stderr = true,
    })
    log(string.format("%s: status=%s stdout=%q stderr=%q",
        name, tostring(res.status),
        tostring(res.stdout), tostring(res.stderr)))
    if res.status ~= 0 then
        local errmsg = ((res.stderr or "") .. (res.stdout or "")):gsub("%s+$", "")
        mp.osd_message("ERROR in " .. name .. ": " .. errmsg, 6)
        return false
    end
    return true
end

-- Format seconds as HH:MM:SS.mmm string.
local function fmt_tc(t)
    local h = math.floor(t / 3600)
    local m = math.floor((t % 3600) / 60)
    local s = t % 60
    return string.format("%02d:%02d:%06.3f", h, m, s)
end

-- zenity's --question/--error/--warning/--info support --no-markup, but
-- --list does not (confirmed directly against the installed binary via
-- zenity --help-list). XML-escaping "&" as "&amp;" was tried first on the
-- assumption --list also parsed Pango markup, but confirmed NOT to: with
-- no markup parsing happening, the escape sequence itself is what gets
-- displayed, literally, instead of being converted back to "&". Simplest
-- fix that's correct regardless of whether any given dialog parses markup:
-- don't escape it, just substitute the character. Display-only -- this
-- never touches the actual stored chapters[idx].title.
-- Quote a string for sh: single quotes, with any single quote inside
-- written as '\'' . Lua's %q escapes for Lua, not for a shell -- a title
-- such as "Grandma's 80th" put inside a shell-quoted --text='...' ends the
-- quote at its apostrophe, zenity never runs, and the edit is dropped.
local function shq(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function sanitize_for_display(s)
    -- Always pad with spaces: "&" is often used with no surrounding spaces
    -- (e.g. "R&D"), where a bare substitution would produce "RandD". Padding
    -- unconditionally means titles that already had spaces around "&" (e.g.
    -- "Pat & Sam") get doubled spaces, so collapse those afterward, and
    -- trim in case "&" was at the very start or end of the title.
    s = s:gsub("&", " and ")
    s = s:gsub("%s%s+", " ")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

-- After any write: reload chapter table and refresh title bar.
local function refresh()
    load_chapters()
    update_title()
    -- Redraw the persistent overlay immediately: without this, a rename/
    -- add/delete/move only updates the title bar, and the on-screen
    -- [idx/total] title text stays exactly as it was rendered before the
    -- edit -- nothing else re-triggers draw_overlay() until the next
    -- genuine seek (Page Up/Down/frame-step), since playback position itself
    -- hasn't moved. known_pos (if set) is our authoritative position,
    -- same override pattern used by seek_to()/frame_step(); falls back to
    -- a live read when nothing is tracked.
    local ok, err = pcall(draw_overlay, known_pos)
    if not ok then mp.msg.error(err) end
end

-- ------------------------------------------------------------------------------
-- Key bindings: navigation
-- ------------------------------------------------------------------------------

local function relative_seek(delta)
    local base = known_pos or mp.get_property_number("time-pos") or 0
    local duration = mp.get_property_number("duration") or math.huge
    local target = math.max(0, math.min(base + delta, duration))
    pending_idx = nil
    known_pos = target
    internal_seek = true
    mp.commandv("seek", string.format("%.6f", target), "absolute+exact")
    local ok, err = pcall(draw_overlay, target)
    if not ok then mp.msg.error(err) end
end

local function show_help()
    help_visible = not help_visible
    local ok, err = pcall(draw_overlay)
    if not ok then mp.msg.error(err) end
end

mp.add_forced_key_binding("PGUP", "rc-next", function()
    local idx = current_chapter_idx()
    local t   = known_pos or mp.get_property_number("time-pos") or 0
    log(string.format("rc-next: t=%.3f pending=%s idx=%d -> target=%d",
        t, tostring(pending_idx), idx, idx + 1))
    seek_to(idx + 1)
end)

mp.add_forced_key_binding("PGDWN", "rc-prev", function()
    local idx = current_chapter_idx()
    local t   = known_pos or mp.get_property_number("time-pos") or 0
    local target
    if idx > 0 and (t - chapters[idx].secs) > 2 then
        target = idx        -- restart current chapter
    else
        target = idx - 1    -- go back one
    end
    log(string.format("rc-prev: t=%.3f pending=%s idx=%d -> target=%d",
        t, tostring(pending_idx), idx, target))
    seek_to(target)
end)

mp.add_forced_key_binding("SPACE", "rc-pause", function()
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
end)
mp.add_forced_key_binding("LEFT", "rc-seek-back5", function() relative_seek(-5) end)
mp.add_forced_key_binding("RIGHT", "rc-seek-fwd5", function() relative_seek(5) end)
mp.add_forced_key_binding("DOWN", "rc-seek-back60", function() relative_seek(-60) end)
mp.add_forced_key_binding("UP", "rc-seek-fwd60", function() relative_seek(60) end)
mp.add_forced_key_binding("Shift+PGDWN", "rc-seek-back600", function() relative_seek(-600) end)
mp.add_forced_key_binding("Shift+PGUP", "rc-seek-fwd600", function() relative_seek(600) end)
-- Playback speed, exactly as mpv binds it by default: [ and ] slow down
-- and speed up by ten percent, { and } halve and double, Backspace resets.
-- Watching a scene change arrive at a quarter speed is how a mark's frame
-- is found without stepping through every frame to it.
local function set_speed(factor, absolute)
    local speed = absolute or (mp.get_property_number("speed", 1.0) * factor)
    speed = math.max(0.01, math.min(100.0, speed))
    mp.set_property_number("speed", speed)
    mp.osd_message(string.format("Speed x%.2f", speed), 2)
    local ok, err = pcall(draw_overlay)
    if not ok then mp.msg.error(err) end
end
mp.add_forced_key_binding("[", "rc-speed-slower", function() set_speed(1 / 1.1) end)
mp.add_forced_key_binding("]", "rc-speed-faster", function() set_speed(1.1) end)
mp.add_forced_key_binding("{", "rc-speed-half",   function() set_speed(0.5) end)
mp.add_forced_key_binding("}", "rc-speed-double", function() set_speed(2.0) end)
mp.add_forced_key_binding("BS", "rc-speed-reset", function() set_speed(nil, 1.0) end)
mp.add_forced_key_binding("h", "rc-help", show_help)
mp.add_forced_key_binding("q", "rc-quit", function() mp.commandv("quit") end)

-- ------------------------------------------------------------------------------
-- Key bindings: editing
-- All follow the same pattern:
--   1. Capture current time-pos and chapter index.
--   2. Pause playback.
--   3. Prompt via zenity (cancel -> silent resume, no write).
--   4. Call the appropriate helper.
--   5. Reload chapter table.
--   6. Resume playback.
-- ------------------------------------------------------------------------------

-- a: add a new chapter at the current playback position.
-- No duplicate detection — use d to remove accidental duplicates.
mp.add_forced_key_binding("a", "rc-add", function()
    local t = known_pos or mp.get_property_number("time-pos")
    if not t then log("rc-add: no time-pos"); return end
    local was_paused = mp.get_property_bool("pause", false)
    mp.set_property("pause", "yes")
    log(string.format("rc-add: t=%.3f", t))

    local ph    = io.popen(string.format(
        "zenity --entry --title='Add chapter' --text='Title at %s:' --entry-text=''",
        fmt_tc(t)))
    local title = ph and ph:read("*l") or ""
    local ok    = ph and ph:close()
    log(string.format("rc-add: zenity ok=%s title=%q", tostring(ok), title))

    if not ok or title == "" then
        restore_pause_state(was_paused); return
    end

    if run_helper("write", write_helper, { string.format("%.6f", t), title }) then
        refresh()
        local idx = chapter_at(t)
        mp.osd_message(
            string.format("Added [%d/%d]: %s", idx, #chapters, title), 4)
    end
    restore_pause_state(was_paused)
end)

-- r: rename the chapter at the current playback position.
-- The zenity entry is pre-filled with the current title so minor edits are easy.
mp.add_forced_key_binding("r", "rc-rename", function()
    local t = known_pos or mp.get_property_number("time-pos")
    if not t then log("rc-rename: no time-pos"); return end
    local idx = chapter_at(t)
    if idx == 0 then
        mp.osd_message("No chapter at current position", 3); return
    end
    local cur_title = chapters[idx].title
    local was_paused = mp.get_property_bool("pause", false)
    mp.set_property("pause", "yes")
    log(string.format("rc-rename: idx=%d cur=%q", idx, cur_title))

    local ph = io.popen(string.format(
        "zenity --entry --title='Rename chapter %d' --text='New title:' --entry-text=%s",
        idx, shq(cur_title)))
    local new_title = ph and ph:read("*l") or ""
    local ok        = ph and ph:close()
    log(string.format("rc-rename: zenity ok=%s new_title=%q", tostring(ok), new_title))

    -- Discard blank or unchanged (consistent with chapters.sh text-edit).
    if not ok or new_title == "" or new_title == cur_title then
        restore_pause_state(was_paused); return
    end

    if run_helper("rename", rename_helper,
            { tostring(idx), new_title }) then
        refresh()
        mp.osd_message(
            string.format("Renamed [%d/%d]: %s", idx, #chapters, new_title), 4)
    end
    restore_pause_state(was_paused)
end)

-- d: delete the chapter at the current playback position.
-- Requires confirmation via zenity --question.
mp.add_forced_key_binding("d", "rc-delete", function()
    -- Diagnostic: log known_pos, a live time-pos read, and pending_idx
    -- side by side BEFORE deciding which one to use. The overlay is always
    -- a live read, so if known_pos disagrees with live_t here by more than
    -- a frame or two, that's the smoking gun for why the confirm dialog
    -- doesn't match what's on screen -- and the surrounding draw_overlay/
    -- seeking-observer log lines around this timestamp will show exactly
    -- when known_pos last diverged from reality.
    local live_t = mp.get_property_number("time-pos")
    local t = known_pos or live_t
    log(string.format(
        "rc-delete: known_pos=%s live_time-pos=%s pending_idx=%s used_t=%s",
        tostring(known_pos), tostring(live_t), tostring(pending_idx), tostring(t)))
    if not t then log("rc-delete: no time-pos"); return end
    local idx = chapter_at(t)
    if idx == 0 then
        mp.osd_message("No chapter at current position", 3); return
    end
    local cur_title = chapters[idx].title
    local cur_tc    = chapters[idx].tc
    local was_paused = mp.get_property_bool("pause", false)
    mp.set_property("pause", "yes")
    log(string.format("rc-delete: idx=%d title=%q", idx, cur_title))

    local confirm_cmd = string.format(
        "zenity --question --no-markup --title='Delete chapter %d' --text=%s",
        idx, shq(string.format("Delete chapter %d: %s at %s?\n\nThis cannot be undone.",
                               idx, cur_title, cur_tc)))
    local ph  = io.popen(confirm_cmd)
    local ok  = ph and ph:close()   -- true=OK(0), nil/false=Cancel(1)
    log(string.format("rc-delete: confirm ok=%s", tostring(ok)))

    if not ok then
        restore_pause_state(was_paused); return
    end

    if run_helper("delete", delete_helper, { tostring(idx) }) then
        refresh()
        mp.osd_message(
            string.format("Deleted chapter: %s (%s)", cur_title, cur_tc), 4)
    end
    restore_pause_state(was_paused)
end)

-- m: move the chapter at the current playback position to the current time.
-- "Current position" means the chapter whose start <= t; the chapter is then
-- updated to start exactly at t instead.  Useful for nudging a misplaced mark
-- after watching it play.
mp.add_forced_key_binding("m", "rc-move", function()
    -- Prefer known_pos (our own tracked position from the last frame_step)
    -- over a fresh time-pos read: confirmed racy immediately after a rapid
    -- nudge sequence -- reading a plain Lua variable has no such race,
    -- since it was set synchronously by our own last frame_step call.
    local t = known_pos or mp.get_property_number("time-pos")
    if not t then log("rc-move: no time-pos"); return end
    log(string.format("rc-move: using %s position t=%.6f",
        known_pos and "tracked" or "live", t))

    -- chapter_at(t) alone can't tell which chapter is meant to be retimed:
    -- if the true boundary should be EARLIER than what's currently stored,
    -- t sits just before the NEXT chapter's stored start, so chapter_at(t)
    -- returns the PREVIOUS chapter -- exactly backwards from what's wanted.
    -- Offer both neighbors and let the person pick explicitly, defaulting
    -- the radio selection to whichever one's current stored start is
    -- nearer to t (usually the right one, per the person's own workflow).
    local at = chapter_at(t)
    local candidates = {}
    if at >= 1 then candidates[#candidates + 1] = at end
    if at + 1 <= #chapters then candidates[#candidates + 1] = at + 1 end

    if #candidates == 0 then
        mp.osd_message("No chapter at current position", 3); return
    end

    local was_paused = mp.get_property_bool("pause", false)
    mp.set_property("pause", "yes")

    local idx
    if #candidates == 1 then
        idx = candidates[1]
    else
        local a, b   = candidates[1], candidates[2]
        local da, db = math.abs(t - chapters[a].secs), math.abs(t - chapters[b].secs)
        local a_nearer = da <= db
        local list_cmd = string.format(
            "zenity --list --radiolist --title='Move which chapter?' "
            .. "--text='Current position %s is near a chapter boundary.\n"
            .. "Which chapter are you retiming?' "
            .. "--width=560 --height=220 "
            .. "--column='' --column='#' --column='Title' --column='Current start' "
            .. "--print-column=2 "
            .. "%s %d %s %s "
            .. "%s %d %s %s",
            fmt_tc(t),
            a_nearer and "TRUE" or "FALSE", a,
            shq(sanitize_for_display(chapters[a].title)), shq(chapters[a].tc),
            a_nearer and "FALSE" or "TRUE", b,
            shq(sanitize_for_display(chapters[b].title)), shq(chapters[b].tc))
        log(string.format(
            "rc-move: picker t=%.6f cand_a=%d(d=%.3fs) cand_b=%d(d=%.3fs) default=%d",
            t, a, da, b, db, a_nearer and a or b))
        local ph  = io.popen(list_cmd)
        local sel = ph and ph:read("*l")
        local ok  = ph and ph:close()
        log(string.format("rc-move: picker ok=%s sel=%s", tostring(ok), tostring(sel)))
        if not ok or not sel or sel == "" then
            restore_pause_state(was_paused); return
        end
        idx = tonumber(sel)
        if not idx then
            restore_pause_state(was_paused); return
        end
    end

    local cur_title = chapters[idx].title
    local cur_tc    = chapters[idx].tc
    local new_tc    = fmt_tc(t)
    local delta_ms  = (t - chapters[idx].secs) * 1000.0
    log(string.format("rc-move: idx=%d from=%s to=%s delta=%+.3fms", idx, cur_tc, new_tc, delta_ms))

    -- A genuine nudge is ~33ms (one DV frame) or more -- if t is already
    -- (near enough to) the chapter's current stored position, from/to would
    -- render identically at fmt_tc's 3-decimal display, which looks like a
    -- confirmable move but isn't one. Most likely cause: 'm' was pressed
    -- right after 'n', before any ,/. nudge. Say so plainly instead of
    -- offering a no-op confirm dialog.
    if math.abs(delta_ms) < 0.5 then
        mp.osd_message(string.format(
            "Already at chapter %d's current position (%s) -- nudge with , or . first",
            idx, cur_tc), 4)
        restore_pause_state(was_paused); return
    end

    local confirm_cmd = string.format(
        "zenity --question --no-markup --title='Move chapter %d' --text=%s",
        idx, shq(string.format("Move %s\nfrom %s\n  to %s  (%+.1f ms)?",
                               cur_title, cur_tc, new_tc, delta_ms)))
    local ph  = io.popen(confirm_cmd)
    local ok  = ph and ph:close()   -- true=OK(0), nil/false=Cancel(1)
    log(string.format("rc-move: confirm ok=%s", tostring(ok)))

    if not ok then
        restore_pause_state(was_paused); return
    end

    if run_helper("move", move_helper,
            { tostring(idx), string.format("%.6f", t) }) then
        refresh()
        mp.osd_message(
            string.format("Moved [%d/%d]: %s -> %s",
                idx, #chapters, cur_tc, new_tc), 4)
    end
    restore_pause_state(was_paused)
end)

-- ------------------------------------------------------------------------------
-- Periodic reload: pick up external edits (e.g. from dv_annotate.sh) by
-- polling chapters_raw.tsv mtime every 2 s.
-- ------------------------------------------------------------------------------
local function maybe_reload()
    -- mp.utils.file_info passes the path directly and does not invoke a
    -- shell. The previous `stat -c %Y " .. chap_file` command broke on
    -- spaces and treated '&' in a filename as a shell control operator.
    local info = utils.file_info(chap_file)
    local mtime = (info and tonumber(info.mtime)) or 0
    if mtime > last_mtime then
        last_mtime = mtime
        load_chapters()
        update_title()
    end
end

mp.add_periodic_timer(2, maybe_reload)

-- ------------------------------------------------------------------------------
-- Persistent overlay: [idx/total]  title  |  timecode / duration
-- Red highlight within 1 s of any chapter boundary.
-- ASS in a long-bracket literal so backslashes are literal (no Lua escaping).
-- Wrapped in pcall so overlay errors don't kill the observer.
-- ------------------------------------------------------------------------------
draw_overlay = function(override_t)
    if help_visible then
        local help_ass = [[{\an7\pos(20,20)\fs24\bord2\1c&HFFFFFF&}
Space  pause/resume\N
Left/Right  seek -/+5 seconds    Down/Up  seek -/+1 minute\N
Shift+PgDn/PgUp  seek -/+10 minutes    ,/.  frame step\N
[ ]  speed -/+10%    { }  half/double speed    Backspace  normal speed\N
PgUp/PgDn  next/previous chapter\N
a  add    r  rename    d  delete    m  move\N
h  hide help    q  quit]]
        mp.set_osd_ass(1280, 720, help_ass)
        return
    end

    -- override_t lets frame_step()/seek_to() pass their own just-computed
    -- target directly, bypassing a property read that's confirmed racy
    -- immediately after our own seeks. The passive time-pos observer below
    -- calls this with no argument, so genuine external position changes
    -- (playback, manual scrubbing) still get a live, correct read --
    -- known_pos must NOT be used as a blanket default here, since it
    -- doesn't track those.
    local t   = override_t or mp.get_property_number("time-pos")
    local dur = mp.get_property_number("duration")
    if not t then mp.set_osd_ass(1280, 720, ""); return end

    local function tc(s)
        if not s or s < 0 then s = 0 end
        return string.format("%02d:%02d:%06.3f",
            math.floor(s/3600), math.floor((s%3600)/60), s%60)
    end

    local idx   = chapter_at(t)
    local title = (idx > 0) and chapters[idx].title or "(before first chapter)"
    local chnum = (idx > 0) and string.format("%d/%d", idx, #chapters) or "-/-"

    -- Diagnostic: log every single render with exactly what drove it, so a
    -- "wrong title until it plays for a while" report can be traced to a
    -- specific call and a specific stale value, instead of guessed at.
    -- live_t is fetched unconditionally (even when override_t is used) so
    -- the log shows the GAP between our own tracked/override position and
    -- whatever mpv itself currently reports, at the exact moment of render.
    local live_t = mp.get_property_number("time-pos")
    log(string.format(
        "draw_overlay: source=%s used_t=%.6f live_time-pos=%s seeking=%s "
        .. "pending_idx=%s known_pos=%s -> idx=%d title=%q",
        override_t and "override" or "live", t, tostring(live_t),
        tostring(mp.get_property_bool("seeking")),
        tostring(pending_idx), tostring(known_pos), idx, title))

    local near = false
    for _, c in ipairs(chapters) do
        if math.abs(t - c.secs) <= 1.0 then near = true; break end
    end

    -- The nearest mark and the distance to it in frames, so a reviewer who
    -- backed up to step forward knows when the mark's own frame arrives:
    -- "mark 00:53:55.072  -12 frames" counts up to 0 on that frame.
    local nearest, nearest_gap = nil, nil
    for _, c in ipairs(chapters) do
        local gap = t - c.secs
        if not nearest or math.abs(gap) < math.abs(nearest_gap) then
            nearest, nearest_gap = c, gap
        end
    end
    local mark_line = ""
    if nearest and math.abs(nearest_gap) <= 10.0 then
        local frames = nearest_gap / FRAME_SECS
        local rounded = math.floor(frames + 0.5)
        mark_line = string.format([[\N{\fs20\b0\1c%s}mark %s  %+d frame%s]],
            (rounded == 0) and "&H0000FF&" or "&HFFFFFF&",
            tc(nearest.secs), rounded, (math.abs(rounded) == 1) and "" or "s")
    end

    local speed = mp.get_property_number("speed", 1.0)
    local speed_note = (math.abs(speed - 1.0) > 0.001) and string.format("  x%.2f", speed) or ""

    local col  = near and "&H0000FF&" or "&HFFFFFF&"  -- ASS BBGGRR: red or white
    local bold = near and 1 or 0
    local ass  = string.format(
        [[{\an7\pos(20,20)\fs26\bord2\b%d\1c%s}[%s]  %s\N{\fs20\b0\1c&HFFFFFF&}%s / %s%s%s]],
        bold, col, chnum, title, tc(t), tc(dur), speed_note, mark_line)
    mp.set_osd_ass(1280, 720, ass)
end

mp.observe_property("time-pos", "number", function(name, val)
    log(string.format("time-pos observer fired: val=%s", tostring(val)))
    local ready_idx = nil
    if preroll_target and val and val >= preroll_target then
        local target = preroll_target
        preroll_target = nil
        mp.set_property("pause", "yes")
        if preroll_restore_mute ~= nil then
            mp.set_property_bool("mute", preroll_restore_mute)
            preroll_restore_mute = nil
        end
        if preroll_restore_speed ~= nil then
            mp.set_property_number("speed", preroll_restore_speed)
            preroll_restore_speed = nil
        end
        known_pos = nil
        ready_idx = review_start_idx
        log(string.format("preroll reached target %.6f at %.6f", target, val))
    elseif preroll_target then
        draw_preroll_overlay()
        return
    end
    local ok, err = pcall(draw_overlay)
    if not ok then mp.msg.error(err) end
    if ready_idx then
        mp.osd_message(string.format("Chapter %d ready", ready_idx), 3)
    end
end)

-- ------------------------------------------------------------------------------
-- Fast frame-stepping for DV's fixed-size, intra-only frames.
--
-- mpv's built-in frame-back-step (default "," binding) uses a generic,
-- codec-agnostic backward-decode emulation (seek back, decode forward into a
-- queue, replay in reverse) regardless of whether the format could do better
-- -- per mpv's own manual: "for intra-only codecs [backward playback is]
-- trivially backward playable... mpv won't be efficient in this case,
-- because it uses its generic backward playback algorithm". That's the
-- multi-second lag between stepping and the chapter overlay catching up.
--
-- DV doesn't need any of that: every frame is independently decodable and
-- ffmpeg's DV demuxer computes seek targets by direct byte-offset
-- arithmetic (frame_size * frame_number, confirmed against libavformat/
-- dv.c), not a keyframe search -- a plain exact relative seek of one frame
-- duration is exactly as cheap backward as forward. Override both
-- directions with that instead of mpv's frame-step commands.
--
-- Must be defined after draw_overlay/the time-pos observer above (Lua's
-- lexical scoping) so the explicit draw_overlay() call below is in scope.
-- That explicit call matters: the overlay was found to lag one step behind
-- the actual frame when left to the passive time-pos observer alone (its
-- callback apparently doesn't fire in lockstep with every relative seek
-- while paused) -- forcing a redraw right after the seek, using our own
-- known-good state, removes the dependency on that observer's timing.
local function frame_step(delta, log_prefix)
    local was_paused = mp.get_property_bool("pause", false)

    -- The exact one-frame seek below is valid only for intra-frame DV. On an
    -- inter-frame codec such as MPEG-2, mpv can briefly expose the requested
    -- timestamp while seeking, then settle back on the same decodable frame
    -- when playback-restart fires. That makes ,/. appear to move and snap
    -- straight back. Let mpv decode through its native frame-step machinery
    -- for every non-DV codec; it is slower backward, but the displayed frame
    -- remains authoritative and can be saved with m.
    if mp.get_property("video-format", "") ~= "dvvideo" then
        known_pos = nil
        pending_idx = nil
        internal_seek = false
        local command = delta < 0 and "frame-back-step" or "frame-step"
        mp.commandv(command)
        log(string.format("%s: native %s for video-format=%s was_paused=%s",
            log_prefix, command, mp.get_property("video-format", "unknown"),
            tostring(was_paused)))
        return
    end

    -- Use our own tracked position as the baseline, not a fresh time-pos
    -- read -- confirmed racy immediately after our own seeks (see known_pos
    -- comment above). Falls back to a live read only when nothing has been
    -- tracked yet (first nudge after landing via Page Up/Down/file-load/m).
    local base = known_pos or mp.get_property_number("time-pos") or 0
    -- Snap to the true nearest frame, not just base+delta: if base itself
    -- wasn't frame-exact (e.g. landed on a chapter still flagged by
    -- snap_chapters_to_frame.py), a raw addition would compound that same
    -- imprecision into every subsequent nudge instead of correcting it --
    -- confirmed by direct simulation to persist at the SAME magnitude even
    -- after nudging away from an imprecise chapter's stored start.
    local target = nearest_frame_secs(base + delta)
    known_pos = target
    internal_seek = true   -- tells the "seeking" observer not to treat this as external
    mp.commandv("seek", string.format("%.6f", target), "absolute+exact")
    log(string.format(
        "%s: base=%.6f target=%.6f was_paused=%s post-seek time-pos=%s seeking=%s",
        log_prefix, base, target, tostring(was_paused),
        tostring(mp.get_property_number("time-pos")),
        tostring(mp.get_property_bool("seeking"))))
    local ok, err = pcall(draw_overlay, target)
    if not ok then mp.msg.error(err) end
end

mp.add_forced_key_binding(",", "rc-frame-back", function() frame_step(-FRAME_SECS, "rc-frame-back") end)
mp.add_forced_key_binding(".", "rc-frame-fwd",  function() frame_step( FRAME_SECS, "rc-frame-fwd")  end)

-- ------------------------------------------------------------------------------
-- File-loaded: initialise everything and show a startup OSD.
-- ------------------------------------------------------------------------------
mp.register_event("file-loaded", function()
    log("file-loaded: chap_file="     .. chap_file)
    log("file-loaded: write_helper="  .. write_helper)
    log("file-loaded: rename_helper=" .. rename_helper)
    log("file-loaded: delete_helper=" .. delete_helper)
    log("file-loaded: move_helper="   .. move_helper)
    load_chapters()
    last_mtime = 0   -- let maybe_reload record a baseline on the first tick
    update_title()
    log("file-loaded: chapters=" .. tostring(#chapters))

    if #chapters == 0 then
        mp.osd_message("No chapters yet — paused; press a to add the first chapter", 6)
        return
    end
    mp.osd_message(string.format(
        "%d chapters  [PgUp/PgDn=chapter  arrows=seek  a=add  r=rename  d=delete  m=move  h=help]",
        #chapters), 3)

    -- --start= (on the mpv command line) gets us NEAR the intended chapter
    -- fast, without decoding from frame 0 -- but --start= never routes
    -- through seek_to(), so do one authoritative seek_to() here too, using
    -- the same explicit-overlay-render path as Page Up/Down, instead of relying on
    -- --start= alone (which never set known_pos, pending_idx, or the
    -- overlay consistently with everything else in this script).
    local start_secs = tonumber(os.getenv("REVIEW_START_SECS")) or 0
    local start_idx  = chapter_at(start_secs)
    log(string.format("file-loaded: start_secs=%.6f -> chapter_at=%d", start_secs, start_idx))
    local duration = mp.get_property_number("duration", 0)
    if duration > 0 and start_secs >= duration then
        mp.msg.error(string.format(
            "requested chapter start %.6f is at or beyond duration %.6f", start_secs, duration))
        mp.osd_message("Chapter time is beyond the end of this video", 6)
        seek_to(math.max(start_idx, 1))
    elseif mp.get_property("video-format", "") ~= "dvvideo" and start_secs > 0 then
        -- Inter-frame video needs decoded history for frame-back-step. The
        -- command line started a few seconds early; play that short preroll
        -- silently and pause on the first frame at the selected chapter.
        preroll_target = start_secs
        preroll_restore_mute = mp.get_property_bool("mute", false)
        preroll_restore_speed = mp.get_property_number("speed", 1.0)
        mp.set_property_bool("mute", true)
        mp.set_property_number("speed", 4.0)
        draw_preroll_overlay()
        mp.set_property("pause", "no")
        log(string.format("file-loaded: decoding native-step preroll to %.6f", start_secs))
    else
        seek_to(math.max(start_idx, 1))
    end

    -- No trailing draw_overlay() call here (deliberately removed): seek_to()
    -- above already renders the overlay correctly via its own override_t
    -- (the exact chapter target, not a property read). A second, argument-
    -- less call here would re-read time-pos live immediately after our own
    -- seek -- exactly the window confirmed racy elsewhere in this script --
    -- and could silently overwrite the correct render with a stale one.
end)
LUAEOF

# ------------------------------------------------------------------------------
# list_chapters: emit one line per chapter for the zenity picker.
# Format: "<idx>\t<tc>\t<title>"  time-sorted.
# Re-reads chapters_raw.tsv each iteration so newly-added chapters appear.
# ------------------------------------------------------------------------------
list_chapters() {
    python3 - "$CHAPTERS_RAW" <<'PY'
import sys
rows = []
with open(sys.argv[1]) as f:
    next(f, None)
    for line in f:
        line = line.replace("\r", "")
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            rows.append((float(p[0]), p[1], p[2]))
rows.sort(key=lambda r: r[0])
for i, (secs, tc, title) in enumerate(rows, 1):
    print("%d\t%s\t%s" % (i, tc, title))
PY
}

# Size the chapter picker for its contents instead of launching every new
# Zenity process at a fixed 480px height. Zenity does not retain a user's
# manual resize, so the requested size must be supplied on every launch.
# Show every row when it fits, while leaving space for the desktop panels and
# window decorations. Fall back to a conventional 1080px display if xrandr is
# unavailable or cannot identify a connected display.
chapter_picker_height() {
    local chapter_count="$1"
    local display_height=1080
    local line geometry=""

    if command -v xrandr >/dev/null 2>&1; then
        # Prefer the primary display. If none is marked primary, use the first
        # connected display with a geometry in the current xrandr layout.
        while IFS= read -r line; do
            if [[ "$line" == *" connected primary "* &&
                  "$line" =~ ([0-9]+)x([0-9]+)\+ ]]; then
                display_height="${BASH_REMATCH[2]}"
                geometry=found
                break
            fi
        done < <(xrandr --current 2>/dev/null || true)

        if [[ -z "$geometry" ]]; then
            while IFS= read -r line; do
                if [[ "$line" == *" connected "* &&
                      "$line" =~ ([0-9]+)x([0-9]+)\+ ]]; then
                    display_height="${BASH_REMATCH[2]}"
                    break
                fi
            done < <(xrandr --current 2>/dev/null || true)
        fi
    fi

    local desired=$((190 + chapter_count * 30))
    local maximum=$((display_height - 160))
    (( maximum < 480 )) && maximum=480
    (( desired < 480 )) && desired=480
    (( desired > maximum )) && desired=$maximum
    printf '%d\n' "$desired"
}

# ------------------------------------------------------------------------------
# Main loop: zenity chapter picker -> mpv -> repeat.
# Chapters added or edited inside mpv appear in the picker on the next round.
# ------------------------------------------------------------------------------
EMPTY_LAUNCH_DONE=false
while true; do
    mapfile -t LINES < <(list_chapters)
    if [[ "${#LINES[@]}" -eq 0 ]]; then
        # An empty --new set has no picker row from which to launch. Open once
        # at the beginning so `a` can create the first chapter. If mpv closes
        # without adding one, exit rather than reopening it indefinitely.
        if [[ "$EMPTY_LAUNCH_DONE" == true ]]; then
            echo "No chapters were added."
            break
        fi
        START_SECS=0
        EMPTY_LAUNCH_DONE=true
        echo "Opening at the beginning; press 'a' to add the first chapter."
    else
        ROW_ARGS=()
        for ln in "${LINES[@]}"; do
            IFS=$'\t' read -r n tc title <<<"$ln"
            ROW_ARGS+=("$n" "$tc" "$title")
        done
        PICKER_HEIGHT=$(chapter_picker_height "${#LINES[@]}")

        SEL=$("$DIALOG" --list \
            --title="Chapters — ${MEDIA_STEM}" \
            --text="Pick a chapter to start playback, or close to exit.\nEdit keys active inside mpv: a=add  r=rename  d=delete  m=move" \
            --width=900 --height="$PICKER_HEIGHT" \
            --column="#" --column="Time" --column="Title" \
            --print-column=1 \
            "${ROW_ARGS[@]}" 2>/dev/null) || break

        [[ -n "$SEL" ]] || break

        # Resolve the selected chapter at the precision stored in
        # chapters_raw.tsv so mpv does not land just before its boundary.
        START_SECS=$(python3 - "$CHAPTERS_RAW" "$SEL" <<'PY'
import sys
raw, idx = sys.argv[1], int(sys.argv[2])
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            rows.append((float(p[0]),))
rows.sort()
print("%.6f" % rows[idx - 1][0] if 1 <= idx <= len(rows) else "0")
PY
        )
    fi

    # Launch mpv.  All helper paths and chapter file paths are passed as
    # environment variables; the Lua reads them via os.getenv(). REVIEW_START_SECS
    # lets the Lua route the initial chapter landing through seek_to() itself
    # (see the file-loaded handler) instead of relying solely on --start=,
    # which never went through seek_to()'s pause-pulse workaround -- that gap
    # is exactly why "always lands at the end of the previous chapter" could
    # happen on literally every chapter opened from the picker while paused,
    # regardless of how precisely --start= itself was computed.
    LAUNCH_START_SECS=$(python3 - "$START_SECS" <<'PY'
import sys
print(f"{max(0.0, float(sys.argv[1]) - 3.0):.6f}")
PY
    )
    REVIEW_CHAP_FILE="$CHAPTERS_RAW" \
    REVIEW_CHAP_TXT="${ANNOTATIONS_DIR}/chapters.txt" \
    REVIEW_WRITE_HELPER="$WRITE_HELPER" \
    REVIEW_RENAME_HELPER="$RENAME_HELPER" \
    REVIEW_DELETE_HELPER="$DELETE_HELPER" \
    REVIEW_MOVE_HELPER="$MOVE_HELPER" \
    REVIEW_START_SECS="$START_SECS" \
    REVIEW_START_IDX="$SEL" \
    REVIEW_FPS_NUM="$FRAME_RATE_NUM" \
    REVIEW_FPS_DEN="$FRAME_RATE_DEN" \
    mpv \
        --script="$LUA" \
        --start="$LAUNCH_START_SECS" \
        --osd-level=0 \
        --no-input-default-bindings \
        --osc=no \
        --input-conf=/dev/null \
        "${MPV_START_OPTIONS[@]}" \
        "${MPV_VIDEO_OPTIONS[@]}" \
        --title="chapters: ${MEDIA_STEM}" \
        "$DV_FILE" || true
done

MEDIA_EXT="${MEDIA_BASE##*.}"
MEDIA_EXT="${MEDIA_EXT,,}"
ANNOTATIONS_CHANGED=false
if ! cmp -s -- "$CHAPTERS_RAW" "$WORK_DIR/chapters_raw.initial" ||
   ! cmp -s -- "$CHAPTERS_TXT" "$WORK_DIR/chapters_txt.initial"; then
    ANNOTATIONS_CHANGED=true
fi

if [[ "$ANNOTATIONS_CHANGED" == true ]]; then
    echo "Chapter annotations saved; the media file has not yet been changed."
    SCRIPT_DIR=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    APPLY_COMMAND=("$SCRIPT_DIR/../chapters.sh" apply)
    if [[ "$DEFER_APPLY" == true ]]; then
        echo "Chapter application deferred to the calling workflow."
        if [[ "$DEFER_APPLY_HINT" == true ]]; then
            printf 'For standalone use, apply before this session exits with:\n  '
            printf '%q ' "${APPLY_COMMAND[@]}" "$DV_FILE"
            printf '\n'
        fi
    elif [[ "$MEDIA_EXT" == "mp4" || "$MEDIA_EXT" == "mkv" ]]; then
        printf 'Apply the edited chapters to %s now? [y/N] ' "$MEDIA_BASE"
        read -r APPLY_ANSWER </dev/tty
        if [[ "$APPLY_ANSWER" =~ ^[Yy]$ ]]; then
            "${APPLY_COMMAND[@]}" --yes "$DV_FILE"
        else
            printf 'Not applied. To apply later, run:\n  '
            printf '%q ' "${APPLY_COMMAND[@]}" "$DV_FILE"
            printf '\n'
        fi
    else
        echo "This media format does not support direct chapter application by this viewer."
    fi
else
    echo "Done. No chapter changes were made."
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
