#!/bin/bash

# ==========================================================
# reauthor_dvd_iso.sh
# Re-author a DVD ISO with new chapter positions.
#
# Extracts VOB content from an existing DVD ISO (no re-encode),
# authors a new DVD structure with updated chapters, and
# produces a new ISO file.
#
# The source ISO video quality is preserved exactly — this is
# a pure stream copy operation. No ffmpeg encode is performed.
#
# NOTE: main() and its guarded call sit in one outer group, so bash parses
# the whole file before running any of it, and mid-run edits are harmless.
# ==========================================================

{
VERSION="1.0.0"

usage() {
    cat <<EOF
Usage: ${0##*/} input.iso [options]
Options:
  --chapter-file FILE     Path to a chapter definition file (recommended).
                          Format: one chapter per line — time then title,
                          separated by one or more spaces or a tab.
                          Lines starting with # and blank lines are ignored.
                          Do not include the opening chapter at 00:00:00 —
                          it is added automatically.
                          Time format: HH:MM:SS or plain seconds.
                          Times are relative to the video as it plays
                          (i.e. relative to the content in the ISO).
                          Example file:
                            # Programme chapters
                            00:04:32  Introduction
                            00:11:15  Segment 1
                            00:19:40  Segment 2
                            00:28:05  Closing
  --chapters N            Divide into N equally-spaced chapters.
                          Used when --chapter-file is not provided.
  --output FILE           Output ISO path (default: input_reauthored.iso)
  --force                 Overwrite existing output without prompting.
  -y, --yes               Proceed without the confirmation prompts. Does not
                          imply --force: an existing output is still refused
                          unless --force is given as well.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$1" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

main() {
set -euo pipefail

# --help and --version are answered before anything else, including the
# dependency checks further down.
case "${1:-}" in
    -h|--help)    usage; exit 0 ;;
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
esac

# Previously this read $1 directly, so running the script with no arguments
# died with "unbound variable" instead of reporting the missing input.
(( $# >= 1 )) || usage_error "input.iso is required"
# The first argument is positional, so an unrecognised option would otherwise
# be accepted as an ISO path and fail later as a missing file.
[[ ${1} == -* ]] && usage_error "unknown option: $1"
INPUT_ISO="$1"

shift

# ==============================
# PARSE OPTIONAL ARGS
# ==============================
CHAPTER_FILE=""
TARGET_CHAPTERS=""
OUTPUT_ISO=""
FORCE=false
ASSUME_YES=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --chapter-file)
            CHAPTER_FILE="$2"; shift 2 ;;
        --chapters)
            TARGET_CHAPTERS="$2"; shift 2 ;;
        --output)
            OUTPUT_ISO="$2"; shift 2 ;;
        --force)
            FORCE=true; shift ;;
        -y|--yes)
            ASSUME_YES=true; shift ;;
        *)
            usage_error "unknown option: $1" ;;
    esac
done

# ==============================
# DEPENDENCY CHECK
# ==============================
check_dep() {
    if ! command -v "$1" &>/dev/null; then
        echo "[ERROR] Required tool not found: $1"
        echo "        Install with: $2"
        exit 1
    fi
}

check_dep dvdauthor   "sudo apt install dvdauthor"
check_dep genisoimage "sudo apt install genisoimage"
check_dep ffprobe     "sudo apt install ffmpeg"
check_dep bc          "sudo apt install bc"
check_dep isoinfo     "sudo apt install genisoimage"

echo "→ All dependencies found."

# ==============================
# INPUT VALIDATION
# ==============================
if [[ ! -f "$INPUT_ISO" ]]; then
    echo "[ERROR] ISO file not found: $INPUT_ISO"
    exit 1
fi

if [[ "${INPUT_ISO,,}" != *.iso ]]; then
    echo "[WARNING] Input does not have a .iso extension: $INPUT_ISO"
    if [[ "$ASSUME_YES" != true ]]; then
        read -r -p "Continue anyway? [y/N] " REPLY
        [[ "$REPLY" =~ ^[Yy]$ ]] || exit 1
    fi
fi

# Default output filename
if [[ -z "$OUTPUT_ISO" ]]; then
    OUTPUT_ISO="${INPUT_ISO%.iso}_reauthored.iso"
fi

# --force is permission to replace an ISO file, not to treat a directory or
# other non-regular object as one. mv would otherwise place the staged image
# inside an existing directory and falsely report that directory as the ISO.
if [[ -e "$OUTPUT_ISO" && ! -f "$OUTPUT_ISO" ]]; then
    echo "[ERROR] Output exists but is not a regular file: $OUTPUT_ISO" >&2
    exit 1
fi

# ==============================
# OUTPUT OVERWRITE CHECK
# ==============================
confirm_overwrite() {
    local FILE="$1"
    if [[ -e "$FILE" ]]; then
        if [[ "$FORCE" == true ]]; then
            echo "→ --force: overwriting $FILE"
        elif [[ "$ASSUME_YES" == true ]]; then
            echo "[ERROR] Output already exists: $FILE" >&2
            echo "        Use --force to replace it." >&2
            exit 1
        else
            read -r -p "Output already exists: $FILE — overwrite? [y/N] " REPLY
            if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
                echo "Aborting. Use --force to overwrite without prompting."
                exit 1
            fi
        fi
    fi
}

confirm_overwrite "$OUTPUT_ISO"

# ==============================
# WORKING DIRECTORIES
# ==============================
WORK_DIR=$(mktemp -d --suffix=_reauthor)
MOUNT_DIR="$WORK_DIR/mount"
VOB_DIR="$WORK_DIR/vobs"
DVD_DIR="$WORK_DIR/dvd"
COMBINED_VOB="$WORK_DIR/combined.vob"

mkdir -p "$MOUNT_DIR" "$VOB_DIR" "$DVD_DIR"

# Cleanup handler — runs on exit (normal or error) to ensure
# the ISO is always unmounted and temp files removed.
ISO_TMP=""
cleanup() {
    local status=$?
    echo ""
    echo "=== CLEANING UP ==="
    if mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
        sudo umount "$MOUNT_DIR" 2>/dev/null || true
        echo "→ Unmounted ISO"
    fi
    rm -rf "$WORK_DIR"
    echo "→ Removed temporary working directory"
    # An ISO that was still being written is removed rather than left where a
    # complete one belongs.
    if (( status != 0 )) && [[ -n "$ISO_TMP" ]]; then
        rm -f -- "$ISO_TMP"
        echo "→ Removed the unfinished ISO"
    fi
}
trap cleanup EXIT

# ==============================
# MOUNT ISO
# ==============================
echo ""
echo "=== MOUNTING ISO ==="
echo "→ Mounting: $INPUT_ISO"

# Mount read-only; requires sudo for loop device access.
sudo mount -o loop,ro "$INPUT_ISO" "$MOUNT_DIR"
echo "→ Mounted at: $MOUNT_DIR"

# ==============================
# LOCATE AND VALIDATE VOBs
# ==============================
echo ""
echo "=== LOCATING VOBs ==="

VIDEO_TS="$MOUNT_DIR/VIDEO_TS"
if [[ ! -d "$VIDEO_TS" ]]; then
    echo "[ERROR] No VIDEO_TS directory found — is this a DVD-Video ISO?"
    exit 1
fi

# Find content VOBs across all title sets, excluding menu/navigation VOBs.
# VTS_*_0.VOB files are menu/control VOBs — they often carry a different audio
# stream layout and contain no video content.
# The glob VTS_*_[1-9]*.VOB selects content segments (_1, _2, ..., _10, ...)
# from all title sets (VTS_01, VTS_02, ...) and handles two-digit segment numbers.
mapfile -t VOB_FILES < <(find "$VIDEO_TS" -maxdepth 1 -name "VTS_*_[1-9]*.VOB" | sort)

if [[ ${#VOB_FILES[@]} -eq 0 ]]; then
    echo "[ERROR] No content VOBs found in $VIDEO_TS"
    echo "        (menu-only _0.VOB files are excluded by design)"
    exit 1
fi

echo "→ Found ${#VOB_FILES[@]} content VOB(s):"
for VOB in "${VOB_FILES[@]}"; do
    SIZE=$(du -h "$VOB" | cut -f1)
    echo "   $VOB ($SIZE)"
done

# ==============================
# CONCATENATE VOBs
# ==============================
echo ""
echo "=== CONCATENATING VOBs ==="
echo "→ Output: $COMBINED_VOB"

cat "${VOB_FILES[@]}" > "$COMBINED_VOB"

COMBINED_SIZE=$(du -h "$COMBINED_VOB" | cut -f1)
echo "→ Combined VOB: $COMBINED_SIZE"

# ==============================
# PROBE DURATION
# ==============================
echo ""
echo "=== PROBING ==="

DURATION=$(ffprobe -v error -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$COMBINED_VOB")

DURATION_INT=$(printf "%.0f" "$DURATION")

# Format duration as HH:MM:SS for display
DURATION_H=$(( DURATION_INT / 3600 ))
DURATION_M=$(( (DURATION_INT % 3600) / 60 ))
DURATION_S=$(( DURATION_INT % 60 ))
echo "→ Content duration: $(printf "%02d:%02d:%02d" $DURATION_H $DURATION_M $DURATION_S) (${DURATION_INT}s)"

# ==============================
# TIME CONVERSION HELPER
# ==============================
to_seconds() {
    local T="$1"
    if [[ "$T" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "$T"
    else
        echo "$T" | awk -F: '{ if (NF==3) print ($1*3600)+($2*60)+$3; else print ($1*60)+$2 }'
    fi
}

# ==============================
# CHAPTER GENERATION
# ==============================
echo ""
echo "=== CHAPTERS ==="

CHAPTER_TITLES=()
CHAPTER_TITLES+=("Introduction")

if [[ -n "$CHAPTER_FILE" ]]; then
    if [[ ! -f "$CHAPTER_FILE" ]]; then
        echo "[ERROR] Chapter file not found: $CHAPTER_FILE"
        exit 1
    fi

    echo "→ Reading chapters from: $CHAPTER_FILE"

    CHAPTER_TIMES="0"
    LINE_NUM=0
    PARSE_ERRORS=0

    while IFS= read -r LINE; do
        LINE_NUM=$(( LINE_NUM + 1 ))

        # Strip leading whitespace, skip blank lines and comments
        LINE=$(echo "$LINE" | sed 's/^[[:space:]]*//')
        [[ -z "$LINE" || "$LINE" == \#* ]] && continue

        # Split on first run of whitespace: first token = time, rest = title
        TIME_TOKEN=$(echo "$LINE" | awk '{print $1}')
        TITLE_TOKEN=$(echo "$LINE" | sed 's/^[^[:space:]]*[[:space:]]*//' | sed 's/[[:space:]]*$//')

        # Validate time token format
        if ! [[ "$TIME_TOKEN" =~ ^[0-9]{1,2}:[0-9]{2}:[0-9]{2}$ ||
                "$TIME_TOKEN" =~ ^[0-9]{1,2}:[0-9]{2}$ ||
                "$TIME_TOKEN" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            echo "[ERROR] Line $LINE_NUM: invalid time format '${TIME_TOKEN}'"
            echo "        Expected HH:MM:SS, MM:SS, or seconds. Full line: $LINE"
            PARSE_ERRORS=$(( PARSE_ERRORS + 1 ))
            continue
        fi

        # Validate title is not empty
        if [[ -z "$TITLE_TOKEN" || "$TITLE_TOKEN" == "$TIME_TOKEN" ]]; then
            echo "[ERROR] Line $LINE_NUM: missing chapter title after time '${TIME_TOKEN}'"
            PARSE_ERRORS=$(( PARSE_ERRORS + 1 ))
            continue
        fi

        ENTRY_SEC=$(to_seconds "$TIME_TOKEN")

        # Times are relative to the ISO content — no trim offset to subtract
        if (( $(echo "$ENTRY_SEC > 0" | bc -l) )) && \
           (( $(echo "$ENTRY_SEC < $DURATION" | bc -l) )); then
            CHAPTER_TIMES="$CHAPTER_TIMES,$(printf "%.0f" "$ENTRY_SEC")"
            CHAPTER_TITLES+=("$TITLE_TOKEN")
            echo "  + $(printf "%.0f" "$ENTRY_SEC")s — $TITLE_TOKEN"
        else
            echo "  ⚠ Skipping '$TIME_TOKEN' (${ENTRY_SEC}s) — outside content duration (${DURATION_INT}s)"
        fi
    done < "$CHAPTER_FILE"

    if (( PARSE_ERRORS > 0 )); then
        echo ""
        echo "[ERROR] $PARSE_ERRORS error(s) found in $CHAPTER_FILE — aborting."
        echo "        Please correct the file and re-run."
        exit 1
    fi

    CHAPTER_COUNT=$(echo "$CHAPTER_TIMES" | tr -cd ',' | wc -c)
    if (( CHAPTER_COUNT < 1 )); then
        echo ""
        echo "[ERROR] No valid chapters loaded from $CHAPTER_FILE."
        echo "        Check that times fall within the content duration (${DURATION_INT}s)."
        exit 1
    fi

elif [[ -n "$TARGET_CHAPTERS" ]] && (( TARGET_CHAPTERS > 1 )); then
    INTERVAL=$(( DURATION_INT / TARGET_CHAPTERS ))
    echo "→ Generating $TARGET_CHAPTERS equally-spaced chapters (interval: ${INTERVAL}s)"
    CHAPTER_TIMES="0"
    i=$INTERVAL
    while (( i < DURATION_INT )); do
        CHAPTER_TIMES="$CHAPTER_TIMES,$i"
        i=$(( i + INTERVAL ))
    done

else
    echo "[ERROR] No chapter strategy specified."
    echo "        Provide --chapter-file or --chapters N."
    exit 1
fi

echo "→ Chapter times: $CHAPTER_TIMES"

# ==============================
# PRE-FLIGHT SUMMARY
# ==============================
echo ""
echo "========================================="
echo "         RE-AUTHOR SUMMARY"
echo "========================================="
echo "Source ISO:    $INPUT_ISO"
echo "Output ISO:    $OUTPUT_ISO"
echo "Duration:      $(printf "%02d:%02d:%02d" $DURATION_H $DURATION_M $DURATION_S)"
echo "Chapters:      $CHAPTER_TIMES"
echo "========================================="
echo ""
# Re-authoring is long enough to be worth confirming interactively, but a
# scripted run has no one to answer. --yes is that path; it does not imply
# --force, so an existing output is still protected.
if [[ "$ASSUME_YES" == true ]]; then
    echo "Proceeding with re-authoring (--yes)."
else
    read -r -p "Proceed with re-authoring? [y/N] " REPLY
    [[ "$REPLY" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }
fi

# ==============================
# AUTHOR DVD
# ==============================
echo ""
echo "=== AUTHORING DVD ==="

# Note: dvdauthor/DVD-Video IFO files do not support chapter title strings.
# Chapter positions are embedded correctly. Titles are printed at completion
# for reference when adding named chapters to an MKV archive.
VIDEO_FORMAT=NTSC dvdauthor -o "$DVD_DIR" -t -c "$CHAPTER_TIMES" "$COMBINED_VOB"
VIDEO_FORMAT=NTSC dvdauthor -o "$DVD_DIR" -T

# ==============================
# CREATE ISO
# ==============================
echo ""
echo "=== CREATING ISO ==="

# Derive volume label from source ISO filename stem
VOL_LABEL=$(basename "${INPUT_ISO%.iso}" | tr '[:lower:]' '[:upper:]' | tr ' ' '_' | cut -c1-32)

# Published by rename: the ISO at the final path is complete or absent.
ISO_TMP=$(mktemp "$(dirname -- "$OUTPUT_ISO")/.reauthor_dvd_iso_XXXXXX.iso")
genisoimage -dvd-video -V "$VOL_LABEL" -o "$ISO_TMP" "$DVD_DIR"
# mktemp stages at 0600. An ISO is meant to be read, copied and burned by
# whoever handles the disc, so the mode is set deliberately before the
# rename rather than inherited from the staging file.
chmod 644 -- "$ISO_TMP"
mv -f -- "$ISO_TMP" "$OUTPUT_ISO"
ISO_TMP=""

# ==============================
# DONE
# (cleanup runs automatically via trap)
# ==============================
echo ""
echo "=== DONE ==="
echo "ISO ready: $OUTPUT_ISO"

if [[ -n "$CHAPTER_FILE" ]]; then
    echo ""
    echo "Chapter titles from $CHAPTER_FILE:"
    for i in "${!CHAPTER_TITLES[@]}"; do
        echo "  Chapter $((i+1)): ${CHAPTER_TITLES[$i]}"
    done
    echo ""
    echo "→ To embed these titles in your MKV archive, use mkvtoolnix-gui"
    echo "  or mkvpropedit: https://mkvtoolnix.download/doc/mkvpropedit.html"
fi

} # end main
# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
