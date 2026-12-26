#!/bin/bash
# Version: 1.0.0
# convert_chaptered_container.sh — Convert a chaptered MKV to MP4, or a
# chaptered MP4 to MKV, preserving chapters via a stream-copy remux (no
# re-encode of video or audio in either direction).
#
# Direction is auto-detected from the input file's extension:
#   input .mkv  ->  output .mp4   (ffmpeg stream copy + MP4Box chapters;
#                                   the MKV's pixel aspect is written to the
#                                   MP4 container tag and the H.264 header
#                                   by video_processing/fix_sar.py)
#   input .mp4  ->  output .mkv   (mkvmerge remux; chapters carried over
#                                   directly from the MP4 container, no
#                                   separate chapter-extraction step needed)
#
# Both directions are pure container remuxes -- the video and audio
# streams themselves are never decoded or re-encoded, only repackaged.
# This is the same operation dvd_enhance_ai.sh already performs going
# MKV->MP4 (ffmpeg -c copy + MP4Box -chap); this script adds the reverse
# direction and auto-detects which way to go from the input extension.
#
# CHAPTER NAME CHECK: a file can have chapter MARKS (timestamps) with no
# chapter NAMES at all, or with names that are just placeholder text
# (e.g. raw timestamps like "00:19:35", or edit_chapter_names.py's
# "Figure 1", "Figure 2", ...) rather than real titles. Mark-only output
# is still technically "chapters preserved" but is rarely what you
# actually want carried forward silently. Before converting, this script
# checks whether real chapter names are present and warns -- with a
# y/n prompt -- before proceeding if they are not. Use --force to skip
# the prompt (e.g. for scripted/batch use).
#
# Usage:
#   ./convert_chaptered_container.sh [OPTIONS] <input.mkv|input.mp4>
#
# Options:
#   -o, --output FILE  Output path. Default: <input_stem>.mkv or
#                      <input_stem>.mp4 (whichever is the opposite of the
#                      input), in the same directory as the input.
#   --force            Skip the chapter-names-missing confirmation prompt
#                      and proceed anyway.
#   -h, --help         Show this help and exit.
#
# Output file collisions:
#   This script never overwrites an existing file. If the default (or
#   -o) output path already exists, a timestamp is appended to the
#   filename (e.g. <stem>_20260623_143022.mkv) so the existing file is
#   left untouched. The timestamp is appended ONLY when needed to avoid
#   a collision -- a fresh output path is never renamed pre-emptively.
#
# Output:
#   <output>           The converted, chaptered file.
#   A run log (<output_stem>_convert.log) recording the conversion
#   direction, chapter name check result, and an XXH64 hash of the
#   finished file -- the same provenance convention used elsewhere in
#   this pipeline (dvd_transcode.sh, dvd_add_chapters.sh, etc).
#
# Dependencies (all available via apt):
#   MKV -> MP4 : ffmpeg            (stream copy)
#                gpac               (MP4Box -- chapter muxing, pixel aspect)
#                mkvtoolnix         (mkvextract -- chapter names; mkvmerge --
#                                    a display size ffprobe does not report)
#   MP4 -> MKV : mkvtoolnix         (mkvmerge -- reads MP4 chapters natively)
#   Either way : python3            (chapter inspection/name-check, OGM<->MP4Box conversion)
#   Optional   : xxhash             (xxhsum -- output integrity verification)
#

{
SCRIPT_VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    cat <<'EOF'
Usage:
  convert_chaptered_container.sh [OPTIONS] INPUT

Description:
  Remux chaptered MKV to MP4 or chaptered MP4 to MKV without re-encoding.
  The direction is selected from the input extension.

Options:
  -o, --output FILE  Set the output path.
      --force        Continue when chapter names are absent.
  -h, --help         Show this help and exit.
  -V, --version      Show the version and exit.

Existing output files are preserved by adding a timestamp to the new name.
EOF
}

# ==============================================================================
# Defaults
# ==============================================================================
INPUT_FILE=""
OUTPUT_FILE=""
FORCE=false
FFMPEG_LOG=""
MP4_CHAP_TMP=""
OGM_TMP=""

cleanup() {
    [[ -n "$FFMPEG_LOG"   && -f "$FFMPEG_LOG"   ]] && rm -f "$FFMPEG_LOG"
    [[ -n "$MP4_CHAP_TMP" && -f "$MP4_CHAP_TMP" ]] && rm -f "$MP4_CHAP_TMP"
    [[ -n "$OGM_TMP"      && -f "$OGM_TMP"      ]] && rm -f "$OGM_TMP"
    return 0
}
trap cleanup EXIT

# ==============================================================================
# Argument parsing
# ==============================================================================
_NEXT=""
while [[ $# -gt 0 ]]; do
    if [[ -n "$_NEXT" ]]; then
        case "$_NEXT" in
            output) OUTPUT_FILE="$1" ;;
        esac
        _NEXT=""
        shift
        continue
    fi
    case "$1" in
        -o|--output)  _NEXT="output" ;;
        --force)      FORCE=true ;;
        -h|--help)    usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"; exit 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run with --help for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            if [[ -z "$INPUT_FILE" ]]; then
                INPUT_FILE="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                exit 1
            fi ;;
    esac
    shift
done

if [[ -z "$INPUT_FILE" ]]; then
    echo "[ERROR] <input.mkv|input.mp4> is required."
    echo "Run with --help for usage."
    exit 1
fi
if [[ ! -f "$INPUT_FILE" ]]; then
    echo "[ERROR] Input file not found: $INPUT_FILE"
    exit 1
fi

INPUT_EXT="${INPUT_FILE##*.}"
INPUT_EXT="${INPUT_EXT,,}"   # lowercase

case "$INPUT_EXT" in
    mkv) DIRECTION="mkv2mp4"; OUTPUT_EXT="mp4" ;;
    mp4) DIRECTION="mp42mkv"; OUTPUT_EXT="mkv" ;;
    *)
        echo "[ERROR] Unsupported input extension '.$INPUT_EXT'. Expected .mkv or .mp4."
        exit 1 ;;
esac

# ==============================================================================
# Dependency pre-flight check
#
# Only the tools relevant to the detected direction are required; the
# other direction's tools are shown for completeness but not enforced.
# ==============================================================================
echo ""
echo "========================================="
echo "  convert_chaptered_container.sh -- dependency check"
echo "========================================="
echo ""

HAVE_FFMPEG=0;    command -v ffmpeg    >/dev/null 2>&1 && HAVE_FFMPEG=1
HAVE_FFPROBE=0;   command -v ffprobe   >/dev/null 2>&1 && HAVE_FFPROBE=1
HAVE_MP4BOX=0;    command -v MP4Box    >/dev/null 2>&1 && HAVE_MP4BOX=1
HAVE_MKVMERGE=0;  command -v mkvmerge  >/dev/null 2>&1 && HAVE_MKVMERGE=1
HAVE_MKVEXTRACT=0; command -v mkvextract >/dev/null 2>&1 && HAVE_MKVEXTRACT=1
HAVE_PYTHON3=0;   command -v python3   >/dev/null 2>&1 && HAVE_PYTHON3=1
HAVE_XXHSUM=0;    command -v xxhsum    >/dev/null 2>&1 && HAVE_XXHSUM=1

if [[ $HAVE_FFMPEG -eq 1 ]]; then echo "  [OK]   ffmpeg          -- MKV->MP4 stream copy"
else                               echo "  [MISS] ffmpeg          -- sudo apt install ffmpeg"; fi
if [[ $HAVE_FFPROBE -eq 1 ]]; then echo "  [OK]   ffprobe         -- chapter inspection (either direction)"
else                                echo "  [MISS] ffprobe         -- sudo apt install ffmpeg"; fi
if [[ $HAVE_MP4BOX -eq 1 ]]; then echo "  [OK]   MP4Box          -- MP4 chapter muxing (gpac)"
else                               echo "  [MISS] MP4Box          -- install_gpac.sh, at the top of this repository"; fi
if [[ $HAVE_MKVMERGE -eq 1 ]]; then echo "  [OK]   mkvmerge        -- MP4->MKV remux + chapters; MKV display size (mkvtoolnix)"
else                                 echo "  [MISS] mkvmerge        -- sudo apt install mkvtoolnix"; fi
if [[ $HAVE_MKVEXTRACT -eq 1 ]]; then echo "  [OK]   mkvextract      -- MKV chapter name check (mkvtoolnix)"
else                                   echo "  [MISS] mkvextract      -- sudo apt install mkvtoolnix"; fi
if [[ $HAVE_PYTHON3 -eq 1 ]]; then echo "  [OK]   python3         -- chapter parsing"
else                                echo "  [MISS] python3         -- sudo apt install python3"; fi
if [[ $HAVE_XXHSUM -eq 1 ]]; then echo "  [OK]   xxhsum          -- integrity verification (xxhash)"
else                                echo "  [----] xxhsum          -- optional: sudo apt install xxhash"; fi
echo ""

MISSING=()
NEED_MP4BOX=0
[[ $HAVE_PYTHON3 -eq 0 ]] && MISSING+=(python3)
if [[ "$DIRECTION" == "mkv2mp4" ]]; then
    [[ $HAVE_FFMPEG    -eq 0 ]] && MISSING+=(ffmpeg)
    [[ $HAVE_FFPROBE   -eq 0 ]] && MISSING+=(ffmpeg)
    [[ $HAVE_MP4BOX    -eq 0 ]] && NEED_MP4BOX=1
    [[ $HAVE_MKVEXTRACT -eq 0 ]] && MISSING+=(mkvtoolnix)
    [[ $HAVE_MKVMERGE  -eq 0 ]] && MISSING+=(mkvtoolnix)
else
    [[ $HAVE_MKVMERGE  -eq 0 ]] && MISSING+=(mkvtoolnix)
    [[ $HAVE_FFPROBE   -eq 0 ]] && MISSING+=(ffmpeg)
fi
if [[ ${#MISSING[@]} -gt 0 || $NEED_MP4BOX -eq 1 ]]; then
    if [[ ${#MISSING[@]} -gt 0 ]]; then
        # Deduplicate (e.g. ffmpeg may be required for two different reasons).
        mapfile -t MISSING < <(printf '%s\n' "${MISSING[@]}" | sort -u)
        echo "[ERROR] Required packages missing: ${MISSING[*]}"
        echo "        sudo apt install ${MISSING[*]}"
    fi
    if [[ $NEED_MP4BOX -eq 1 ]]; then
        echo "[ERROR] MP4Box is missing: install it with install_gpac.sh, at the top of this repository."
    fi
    exit 1
fi
FIX_SAR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/video_processing/fix_sar.py"
if [[ "$DIRECTION" == "mkv2mp4" && ! -f "$FIX_SAR" ]]; then
    echo "[ERROR] fix_sar.py not found: $FIX_SAR"
    exit 1
fi

# ==============================================================================
# Resolve output path, avoiding any collision with an existing file.
#
# A timestamp suffix is appended ONLY if the chosen path already exists --
# never pre-emptively. This script never overwrites an existing file.
# ==============================================================================
INPUT_STEM="${INPUT_FILE%.*}"
if [[ -z "$OUTPUT_FILE" ]]; then
    OUTPUT_FILE="${INPUT_STEM}.${OUTPUT_EXT}"
else
    # -o was given: strip any extension the user may have included and
    # use the correct one for the detected direction.
    OUTPUT_FILE="${OUTPUT_FILE%.*}.${OUTPUT_EXT}"
fi

if [[ -e "$OUTPUT_FILE" ]]; then
    TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
    OUT_STEM="${OUTPUT_FILE%.*}"
    OUTPUT_FILE="${OUT_STEM}_${TIMESTAMP}.${OUTPUT_EXT}"
    echo "[INFO] Default output path already exists -- writing to:"
    echo "       $OUTPUT_FILE"
    echo ""
fi

if [[ "$OUTPUT_FILE" == "$INPUT_FILE" ]]; then
    echo "[ERROR] Output would overwrite the input. Use -o to choose a different path."
    exit 1
fi

# ==============================================================================
# Chapter inspection -- counts chapter marks and checks whether any
# carry a real (non-empty, non-placeholder) name, for BOTH containers.
#
# "Placeholder" names are deliberately treated the same as missing names
# for this check: a chapter list of raw timestamps (e.g. "00:19:35") or
# edit_chapter_names.py's own queued placeholder labels (e.g. "Figure 1",
# "Figure 2", ...) is exactly the case this warning exists to catch --
# marks are present, but nothing meaningful has been typed in yet.
# ==============================================================================
echo "--- Inspecting chapters in $INPUT_FILE ---"

CHAPTER_COUNT=0
NAMED_COUNT=0

if [[ "$DIRECTION" == "mkv2mp4" ]]; then
    # mkvextract prints chapters in Matroska's simple OGM-like format
    # when asked for "chapters" with no further flags: CHAPTERxx=<time>
    # / CHAPTERxxNAME=<name> pairs, the same shape used throughout this
    # pipeline's other scripts (dvd_extract.sh, dvd_add_chapters.sh).
    OGM_TMP=$(mktemp /tmp/convert_chaptered_container_XXXXXX.txt)
    mkvextract "$INPUT_FILE" chapters --simple "$OGM_TMP" 2>/dev/null || true
    if [[ -s "$OGM_TMP" ]]; then
        CHAPTER_COUNT=$(grep -c '^CHAPTER[0-9]*=' "$OGM_TMP" 2>/dev/null || echo 0)
        NAMED_COUNT=$(python3 - "$OGM_TMP" << 'PYEOF'
import re, sys

PLACEHOLDER_RE = re.compile(r'^(figure\s*\d+|chapter\s*\d+|\d{1,2}:\d{2}:\d{2}([.:]\d+)?)$',
                             re.IGNORECASE)
named = 0
with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
    for line in f:
        m = re.match(r'^CHAPTER\d+NAME=(.*)$', line.rstrip("\n"))
        if not m:
            continue
        name = m.group(1).strip()
        if name and not PLACEHOLDER_RE.match(name):
            named += 1
print(named)
PYEOF
        )
    fi
else
    # ffprobe's chapter JSON gives both count and any "title" tag in one
    # call -- MP4Box-format MP4 chapters surface as a per-chapter "title"
    # tag here, same as MKV's NAME does in mkvextract's output above.
    CHAP_JSON_TMP=$(mktemp /tmp/convert_chaptered_container_json_XXXXXX.json)
    ffprobe -v error -show_chapters -of json "$INPUT_FILE" > "$CHAP_JSON_TMP" 2>/dev/null || echo '{}' > "$CHAP_JSON_TMP"
    CHAPTER_COUNT=$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1])).get('chapters', [])))" "$CHAP_JSON_TMP" 2>/dev/null || echo 0)
    NAMED_COUNT=$(python3 - "$CHAP_JSON_TMP" << 'PYEOF'
import json, re, sys

PLACEHOLDER_RE = re.compile(r'^(figure\s*\d+|chapter\s*\d+|\d{1,2}:\d{2}:\d{2}([.:]\d+)?)$',
                             re.IGNORECASE)
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except (json.JSONDecodeError, OSError):
    data = {}
named = 0
for ch in data.get("chapters", []):
    name = (ch.get("tags", {}) or {}).get("title", "").strip()
    if name and not PLACEHOLDER_RE.match(name):
        named += 1
print(named)
PYEOF
    )
    rm -f "$CHAP_JSON_TMP"
fi

echo "  Chapter marks found : $CHAPTER_COUNT"
echo "  With a real name    : $NAMED_COUNT"
echo ""

if [[ "$CHAPTER_COUNT" -gt 0 && "$NAMED_COUNT" -eq 0 ]]; then
    echo "  [WARN] Chapter marks are present, but none have a real chapter"
    echo "         name (only placeholder/timestamp-style labels, or no"
    echo "         name at all). The conversion will carry these marks"
    echo "         over exactly as-is -- nameless chapters in, nameless"
    echo "         chapters out."
    echo ""
    if [[ "$FORCE" == false ]]; then
        read -p "  Proceed anyway? (y/n): " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "Cancelled. Consider running edit_chapter_names.py against this"
            echo "file's chapter source first, or dvd_add_chapters.sh --names."
            exit 0
        fi
    else
        echo "  --force given -- proceeding without confirmation."
    fi
    echo ""
elif [[ "$CHAPTER_COUNT" -eq 0 ]]; then
    echo "  [INFO] No chapter marks found at all -- the converted file will"
    echo "         have none either. This is not an error, just FYI."
    echo ""
fi

# ==============================================================================
# Conversion
# ==============================================================================
echo "--- Converting ($DIRECTION) ---"
echo "  Input:  $INPUT_FILE"
echo "  Output: $OUTPUT_FILE"
echo ""

if [[ "$DIRECTION" == "mkv2mp4" ]]; then
    # A stream copy carries the MKV's display size into the MP4 container tag
    # at most, never into the H.264 header, and drops it when ffprobe cannot
    # read it. fix_sar.py takes the ratio from the MKV, with mkvmerge for what
    # ffprobe misses, and sets both: Chrome reads only the container tag and
    # Firefox only the header.
    set_mp4_pixel_aspect() {
        if ! python3 "$FIX_SAR" --source="$INPUT_FILE" -- "$1"; then
            rm -f -- "$1"
            echo "[ERROR] The pixel aspect could not be set; no output was written." >&2
            exit 1
        fi
    }

    # Stream copy MKV -> MP4 (no re-encode), then inject chapters via
    # MP4Box -- the exact approach dvd_enhance_ai.sh uses for its own
    # MKV->MP4 step. The OGM chapter data already extracted above
    # (OGM_TMP) is reused here rather than re-extracting it.
    TMP_NOCHAP=$(mktemp "$(dirname "$OUTPUT_FILE")/.convert_chaptered_container_XXXXXX.mp4")
    FFMPEG_LOG=$(mktemp /tmp/convert_chaptered_container_ffmpeg_XXXXXX.log)
    ffmpeg -y -i "$INPUT_FILE" \
        -map 0:v:0 -map 0:a:0 \
        -c copy \
        -movflags +faststart \
        "$TMP_NOCHAP" 2>&1 | tee "$FFMPEG_LOG"
    rm -f "$FFMPEG_LOG"; FFMPEG_LOG=""

    if [[ "$CHAPTER_COUNT" -gt 0 && -s "$OGM_TMP" ]]; then
        # Convert OGM (CHAPTERxx=/CHAPTERxxNAME=) to MP4Box's simple
        # "HH:MM:SS.mmm Name" format.
        MP4_CHAP_TMP=$(mktemp /tmp/convert_chaptered_container_mp4chap_XXXXXX.txt)
        python3 - "$OGM_TMP" "$MP4_CHAP_TMP" << 'PYEOF'
import re, sys

with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
    lines = f.read().strip().splitlines()

entries, order = {}, []
for line in lines:
    m = re.match(r'CHAPTER(\d+)(NAME)?=(.*)', line)
    if not m:
        continue
    num, is_name, val = m.group(1), m.group(2), m.group(3).strip()
    if num not in entries:
        entries[num] = {}
        order.append(num)
    entries[num]['name' if is_name else 'time'] = val

with open(sys.argv[2], 'w', encoding="utf-8") as f:
    for num in order:
        t = entries[num].get('time', '00:00:00.000')
        n = entries[num].get('name', f'Chapter {int(num):02d}')
        f.write(f'{t} {n}\n')
PYEOF
        FINAL_TMP=$(mktemp "$(dirname "$OUTPUT_FILE")/.convert_chaptered_container_chap_XXXXXX.mp4")
        MP4Box -add "$TMP_NOCHAP" -chap "$MP4_CHAP_TMP" -new "$FINAL_TMP"
        rm -f "$TMP_NOCHAP" "$MP4_CHAP_TMP"; MP4_CHAP_TMP=""
        set_mp4_pixel_aspect "$FINAL_TMP"
        chmod 0644 -- "$FINAL_TMP"
        mv -f "$FINAL_TMP" "$OUTPUT_FILE"
    else
        set_mp4_pixel_aspect "$TMP_NOCHAP"
        chmod 0644 -- "$TMP_NOCHAP"
        mv -f "$TMP_NOCHAP" "$OUTPUT_FILE"
    fi

else
    # mkvmerge reads MP4 chapter atoms directly -- no separate chapter
    # extraction or conversion step needed. Stream copy is mkvmerge's
    # default behaviour (it never re-encodes).
    mkvmerge -o "$OUTPUT_FILE" "$INPUT_FILE"
fi

echo ""
echo "  Converted: $OUTPUT_FILE ($(du -h "$OUTPUT_FILE" | cut -f1))"

# ==============================================================================
# Integrity hash and run log
# ==============================================================================
FINAL_HASH=""
if [[ $HAVE_XXHSUM -eq 1 ]]; then
    echo ""
    echo "--- Integrity verification (XXH64) ---"
    FINAL_HASH=$(xxhsum -H64 "$OUTPUT_FILE" 2>/dev/null | awk '{print $1}' || echo "")
    [[ -n "$FINAL_HASH" ]] && echo "  XXH64: $FINAL_HASH  $OUTPUT_FILE"
fi

LOG_FILE="${OUTPUT_FILE%.*}_convert.log"
{
    echo "=================================================="
    echo "  convert_chaptered_container.sh run log"
    echo "=================================================="
    echo "  Script version : $SCRIPT_VERSION"
    echo "  Run date       : $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "  Host           : $(hostname -s 2>/dev/null || echo unknown)"
    echo "--------------------------------------------------"
    echo "  Direction      : $DIRECTION"
    echo "  Input          : $INPUT_FILE"
    echo "  Output         : $OUTPUT_FILE"
    echo "  Output size    : $(du -h "$OUTPUT_FILE" | cut -f1)"
    [[ -n "$FINAL_HASH" ]] && echo "  Output XXH64   : $FINAL_HASH"
    echo "--------------------------------------------------"
    echo "  Chapter marks  : $CHAPTER_COUNT"
    echo "  With real name : $NAMED_COUNT"
    if [[ "$CHAPTER_COUNT" -gt 0 && "$NAMED_COUNT" -eq 0 ]]; then
        echo "  [NOTE] Proceeded with no real chapter names present" \
             "($([ "$FORCE" == true ] && echo "--force" || echo "user confirmed"))."
    fi
    echo "=================================================="
} > "$LOG_FILE"

echo ""
echo "========================================="
echo "  Conversion complete"
echo "========================================="
echo "  Output : $OUTPUT_FILE"
[[ -n "$FINAL_HASH" ]] && echo "  XXH64  : $FINAL_HASH"
echo "  Log    : $LOG_FILE"
echo ""
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
