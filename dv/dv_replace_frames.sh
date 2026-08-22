#!/usr/bin/env bash
# Replace an exact frame interval in raw NTSC DV without re-encoding.
# Full-frame mode replaces video/audio/metadata; video-only mode replaces only
# video DIF blocks and retains the original frame's audio and metadata blocks.

{
VERSION="1.0.0"

FPS_NUM=30000
FPS_DEN=1001
FRAME_BYTES=120000

usage() {
    cat <<'EOF'
Usage:
  dv_replace_frames.sh --original FILE --donor FILE --glitch-time TIME [OPTIONS]

Required:
  --original FILE       Two-hour capture containing the damaged frames.
  --donor FILE          Short clean recapture containing the same material.
  --glitch-time TIME    Approximate glitch position in original (seconds,
                        MM:SS, or HH:MM:SS).
  --mode MODE           video-only (default) replaces video DIF blocks while
                        preserving original audio and metadata. full-frame
                        replaces complete DV frames, including
                        audio and timecode.

Alignment:
  --donor-time TIME     Approximate matching position in the donor. Required
                        for interactive alignment; short recaptures normally
                        have a different timeline from the original.
  --offset SECONDS      Confirmed offset: original is SECONDS ahead of donor.
                        Supplying this skips the interactive blink alignment.
  --blink-frames N      Alignment window size (default: 90 frames).
  --no-open             Do not try to open the generated HTML automatically.

Replacement range:
  --start-frame N       First damaged original frame, zero based and inclusive.
  --end-frame N         Last damaged original frame, zero based and inclusive.
                        If omitted, the script prompts after alignment and also
                        accepts offsets relative to the displayed centre frame.

Output:
  --output FILE         Repaired raw .dv output (default: ORIGINAL_repaired.dv).
  --work-dir DIR        Alignment, preview, and repair-record directory.
  --yes                 Skip the final write confirmation (not alignment/range prompts).

Offset convention matches blink_compare.sh:
  donor_time = original_time - offset

Neither input is ever modified. Only raw NTSC 720x480 DV is repaired; DV AVI
inputs are first stream-copied to raw DV inside --work-dir.

The repaired output inherits the original file's modification time. After a
successful repair, temporary comparator JPEG/HTML files are removed; the
alignment JSON, repair record, preview, and frame checksums are retained.

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.
EOF
}

main() {
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BLINK_SCRIPT="${SCRIPT_DIR}/../compare/blink_compare.sh"
HELPER="${SCRIPT_DIR}/dv_replace_frames.py"

ORIGINAL="" DONOR="" GLITCH_TIME="" DONOR_TIME="" MODE="video-only"
OFFSET="" START_FRAME="" END_FRAME="" OUTPUT="" WORK_DIR=""
BLINK_FRAMES=90 NO_OPEN=false YES=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --original) ORIGINAL=${2:-}; shift 2 ;;
        --donor) DONOR=${2:-}; shift 2 ;;
        --glitch-time) GLITCH_TIME=${2:-}; shift 2 ;;
        --donor-time) DONOR_TIME=${2:-}; shift 2 ;;
        --mode) MODE=${2:-}; shift 2 ;;
        --offset) OFFSET=${2:-}; shift 2 ;;
        --start-frame) START_FRAME=${2:-}; shift 2 ;;
        --end-frame) END_FRAME=${2:-}; shift 2 ;;
        --output) OUTPUT=${2:-}; shift 2 ;;
        --work-dir) WORK_DIR=${2:-}; shift 2 ;;
        --blink-frames) BLINK_FRAMES=${2:-}; shift 2 ;;
        --no-open) NO_OPEN=true; shift ;;
        --yes) YES=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[ERROR] Unknown argument: $1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
done

for cmd in dd ffmpeg ffprobe python3; do
    command -v "$cmd" >/dev/null || { echo "[ERROR] Missing command: $cmd" >&2; exit 1; }
done
[[ -f "$HELPER" ]] || { echo "[ERROR] Missing helper: $HELPER" >&2; exit 1; }
[[ -f "$BLINK_SCRIPT" ]] || { echo "[ERROR] Missing comparator: $BLINK_SCRIPT" >&2; exit 1; }
[[ -f "$ORIGINAL" ]] || { echo "[ERROR] Original not found: $ORIGINAL" >&2; exit 1; }
[[ -f "$DONOR" ]] || { echo "[ERROR] Donor not found: $DONOR" >&2; exit 1; }
[[ -n "$GLITCH_TIME" ]] || { echo "[ERROR] --glitch-time is required" >&2; exit 1; }
if [[ -z "$OFFSET" && -z "$DONOR_TIME" ]]; then
    echo "[ERROR] --donor-time is required unless --offset is supplied." >&2
    echo "        Give the approximate position of the matching scene in the donor." >&2
    exit 1
fi
[[ "$MODE" == "full-frame" || "$MODE" == "video-only" ]] || {
    echo "[ERROR] --mode must be full-frame or video-only" >&2; exit 1;
}
[[ "$BLINK_FRAMES" =~ ^[1-9][0-9]*$ ]] || { echo "[ERROR] Invalid --blink-frames" >&2; exit 1; }
if [[ -n "$START_FRAME" || -n "$END_FRAME" ]]; then
    [[ "$START_FRAME" =~ ^[0-9]+$ && "$END_FRAME" =~ ^[0-9]+$ ]] || {
        echo "[ERROR] --start-frame and --end-frame must be supplied together" >&2; exit 1;
    }
fi

ORIGINAL=$(realpath "$ORIGINAL")
DONOR=$(realpath "$DONOR")
timestamp=$(date +%Y%m%d_%H%M%S)
original_dir=$(dirname "$ORIGINAL")
original_stem=$(basename "${ORIGINAL%.*}")
WORK_DIR=${WORK_DIR:-"${original_dir}/${original_stem}.dv-repair_${timestamp}"}
mkdir -p "$WORK_DIR"
WORK_DIR=$(realpath "$WORK_DIR")

# Comparator frames/HTML are transient even when a run is aborted or fails.
# Remove an otherwise-empty automatically generated work directory as well.
cleanup_transient_artifacts() {
    local status=$?
    if [[ -n "${ALIGN_DIR:-}" && -d "$ALIGN_DIR" ]]; then
        rm -rf -- "$ALIGN_DIR"
    fi
    # An unpublished staging file is an unverified repair. Interruption or any
    # failure after the helper wrote it must not leave something at, or next
    # to, the final path that could later be mistaken for a finished repair.
    if [[ -n "${STAGED_OUTPUT:-}" && -e "$STAGED_OUTPUT" ]]; then
        rm -f -- "$STAGED_OUTPUT"
    fi
    # The record describes a repair that was published. Until the output is,
    # there is no such repair: leaving the record behind would both claim a
    # completed repair that never happened and, because the early guard treats
    # its presence as proof of one, block the obvious retry.
    if [[ -n "${STAGED_RECORD:-}" && -e "$STAGED_RECORD" ]]; then
        rm -f -- "$STAGED_RECORD"
    fi
    rmdir "$WORK_DIR" 2>/dev/null || true
    return "$status"
}
trap cleanup_transient_artifacts EXIT

OUTPUT=${OUTPUT:-"${original_dir}/${original_stem}_repaired.dv"}
OUTPUT=$(realpath -m "$OUTPUT")
[[ ! -e "$OUTPUT" ]] || { echo "[ERROR] Output already exists: $OUTPUT" >&2; exit 1; }

# The helper also refuses to overwrite an existing record, but only once it is
# invoked -- after alignment, the range prompts, and the write confirmation.
# Refuse here instead, before any of that work is asked of the operator.
RECORD="${WORK_DIR}/repair_record.json"
[[ ! -e "$RECORD" ]] || {
    echo "[ERROR] Repair record already exists: $RECORD" >&2
    echo "        That work directory belongs to a completed repair." >&2
    exit 1
}

to_seconds() {
    python3 - "$1" <<'PY'
import sys
p=sys.argv[1].split(':')
try:
    if len(p)==1: v=float(p[0])
    elif len(p)==2: v=int(p[0])*60+float(p[1])
    elif len(p)==3: v=int(p[0])*3600+int(p[1])*60+float(p[2])
    else: raise ValueError
    if v < 0: raise ValueError
    print(f"{v:.9f}")
except ValueError:
    raise SystemExit(f"invalid non-negative time: {sys.argv[1]}")
PY
}

normalize_dv() {
    local input="$1" label="$2" ext codec output
    ext=${input##*.}
    codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 "$input" 2>/dev/null)
    [[ "$codec" == "dvvideo" ]] || { echo "[ERROR] $label is not DV video: $input" >&2; exit 1; }
    if [[ "${ext,,}" == "dv" ]]; then
        echo "$input"
        return
    fi
    output="${WORK_DIR}/${label}.dv"
    if [[ ! -f "$output" ]]; then
        echo "Stream-copying $label to raw DV: $output" >&2
        # The same extraction as avi_to_dv.sh: the data muxer writes the DV
        # packets unchanged, keeping the audio embedded in each frame and the
        # original subcode/VAUX. "-f dv" would regenerate both.
        ffmpeg -hide_banner -loglevel warning -y -i "$input" \
            -map 0:v:0 -c:v copy -an -f data "$output"
    fi
    echo "$output"
}

validate_raw_dv() {
    local file="$1" label="$2" size width height fps
    size=$(stat -c%s "$file")
    (( size > 0 && size % FRAME_BYTES == 0 )) || {
        echo "[ERROR] $label size is not a multiple of $FRAME_BYTES: $size" >&2; exit 1;
    }
    width=$(ffprobe -v error -select_streams v:0 -show_entries stream=width \
        -of default=noprint_wrappers=1:nokey=1 "$file")
    height=$(ffprobe -v error -select_streams v:0 -show_entries stream=height \
        -of default=noprint_wrappers=1:nokey=1 "$file")
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
        -of default=noprint_wrappers=1:nokey=1 "$file")
    [[ "$width" == 720 && "$height" == 480 && "$fps" == "30000/1001" ]] || {
        echo "[ERROR] $label must be NTSC 720x480 DV at 30000/1001; found ${width}x${height} $fps" >&2
        exit 1
    }
}

ORIGINAL_DV=$(normalize_dv "$ORIGINAL" original)
DONOR_DV=$(normalize_dv "$DONOR" donor)
validate_raw_dv "$ORIGINAL_DV" Original
validate_raw_dv "$DONOR_DV" Donor

# Browser downloads are named alignment.json, alignment(1).json, etc. Remove
# stale files only when their embedded absolute paths prove that they belong to
# this exact input pair. Never touch another comparison's alignment data.
remove_matching_downloads() {
    python3 - "$ORIGINAL_DV" "$DONOR_DV" "${HOME}/Downloads" <<'PY'
import glob, json, os, sys
left, right, downloads = sys.argv[1:]
removed = []
for path in glob.glob(os.path.join(downloads, "alignment*.json")):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
        if (os.path.realpath(data.get("left_file", "")) == os.path.realpath(left) and
                os.path.realpath(data.get("right_file", "")) == os.path.realpath(right)):
            os.remove(path)
            removed.append(path)
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        pass
for path in removed:
    print(f"Removed stale matching browser download: {path}")
PY
}
remove_matching_downloads

GLITCH_SECS=$(to_seconds "$GLITCH_TIME")
if [[ -n "$DONOR_TIME" ]]; then DONOR_SECS=$(to_seconds "$DONOR_TIME"); else DONOR_SECS=""; fi
CENTRE_FRAME=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(float(sys.argv[1]) * num(sys.argv[2]) / num(sys.argv[3])))' "${GLITCH_SECS}" "${FPS_NUM}" "${FPS_DEN}")

if [[ -z "$OFFSET" ]]; then
    INITIAL_OFFSET=$(python3 -c \
        "import sys; print(f'{float(sys.argv[1])-float(sys.argv[2]):.6f}')" \
        "$GLITCH_SECS" "$DONOR_SECS")
    ALIGN_DIR="${WORK_DIR}/alignment"
    mkdir -p "$ALIGN_DIR"
    ALIGNMENT_STARTED_AT=$(date +%s)
    echo ""
    echo "Generating blink/diff alignment around original ${GLITCH_SECS}s (frame ~$CENTRE_FRAME)."
    bash "$BLINK_SCRIPT" -t "$GLITCH_SECS" -o "$INITIAL_OFFSET" -r 1 \
        -n "$BLINK_FRAMES" -d "$ALIGN_DIR" -j "$ALIGN_DIR" \
        -l Original -L Recapture "$ORIGINAL_DV" "$DONOR_DV"
    if [[ "$NO_OPEN" == false ]] && command -v xdg-open >/dev/null; then
        xdg-open "${ALIGN_DIR}/index.html" >/dev/null 2>&1 || true
    fi
    echo ""
    echo "In the comparator, use blink/diff and nudge until clean frames align."
    echo "Click Save Offset; the browser normally downloads alignment.json to ~/Downloads."
    echo "Press Enter to find that download automatically, or enter an offset/path."
    printf "Confirmed offset, path, or Enter to auto-detect: "
    read -r alignment_answer </dev/tty
    if [[ "$alignment_answer" == \~/* ]]; then
        alignment_answer="${HOME}/${alignment_answer:2}"
    fi

    alignment_file=""
    if [[ -n "$alignment_answer" && -f "$alignment_answer" ]]; then
        alignment_file="$alignment_answer"
    elif [[ -z "$alignment_answer" ]]; then
        alignment_file=$(python3 - "$ALIGNMENT_STARTED_AT" "$ORIGINAL_DV" "$DONOR_DV" \
            "${ALIGN_DIR}/alignment.json" "${HOME}/Downloads" <<'PY'
import glob, json, os, sys
started, left, right, local, downloads = sys.argv[1:]
started = int(started)
candidates = [local] + glob.glob(os.path.join(downloads, "alignment*.json"))
valid = []
for path in candidates:
    try:
        if not os.path.isfile(path) or int(os.path.getmtime(path)) < started:
            continue
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
        if (os.path.realpath(data["left_file"]) == os.path.realpath(left) and
                os.path.realpath(data["right_file"]) == os.path.realpath(right) and
                isinstance(data["offset"], (int, float))):
            valid.append((os.path.getmtime(path), path))
    except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError):
        pass
if valid:
    print(max(valid)[1])
PY
        )
        [[ -n "$alignment_file" ]] || {
            echo "[ERROR] No fresh matching alignment*.json found in ~/Downloads." >&2
            echo "        Save it in the comparator, then enter its path." >&2
            exit 1
        }
        echo "Using browser download: $alignment_file"
    fi

    if [[ -n "$alignment_file" ]]; then
        OFFSET=$(python3 - "$alignment_file" "$ORIGINAL_DV" "$DONOR_DV" <<'PY'
import json, os, sys
path, left, right = sys.argv[1:]
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)
if os.path.realpath(data.get("left_file", "")) != os.path.realpath(left):
    raise SystemExit("[ERROR] alignment.json left_file does not match the original")
if os.path.realpath(data.get("right_file", "")) != os.path.realpath(right):
    raise SystemExit("[ERROR] alignment.json right_file does not match the donor")
print(float(data["offset"]))
PY
        )
        if [[ $(realpath "$alignment_file") != "${WORK_DIR}/alignment.json" ]]; then
            case $(realpath "$alignment_file") in
                "${HOME}/Downloads/"alignment*.json)
                    mv "$alignment_file" "${WORK_DIR}/alignment.json"
                    echo "Moved browser download to: ${WORK_DIR}/alignment.json"
                    ;;
                *) cp -f "$alignment_file" "${WORK_DIR}/alignment.json" ;;
            esac
        fi
        # Remove browser-renamed duplicates for this pair, without affecting
        # alignment files produced by any other blink-compare workflow.
        remove_matching_downloads
    else
        OFFSET="$alignment_answer"
    fi
fi
python3 -c 'import sys; float(sys.argv[1])' "${OFFSET}" >/dev/null 2>&1 || { echo "[ERROR] Invalid offset: $OFFSET" >&2; exit 1; }

FRAME_SHIFT=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(round(float(sys.argv[1]) * num(sys.argv[2]) / num(sys.argv[3])))' "${OFFSET}" "${FPS_NUM}" "${FPS_DEN}")
echo ""
echo "Confirmed offset: $OFFSET seconds"
echo "Original centre:  frame $CENTRE_FRAME"
echo "Frame mapping:    donor_frame = original_frame - ($FRAME_SHIFT)"

if [[ -z "$START_FRAME" ]]; then
    echo "Use the comparator centre as frame $CENTRE_FRAME. Step frame-by-frame to"
    echo "identify the inclusive damaged range. Enter an absolute frame number, or"
    echo "a signed centre-relative value such as -1, 0, or +2."
    printf "First damaged frame: "
    read -r start_answer </dev/tty
    printf "Last damaged frame:  "
    read -r end_answer </dev/tty
    resolve_frame() {
        local value="$1"
        if [[ "$value" == 0 || "$value" == +0 || "$value" == -0 ]]; then echo "$CENTRE_FRAME";
        elif [[ "$value" =~ ^[+-][0-9]+$ ]]; then echo $(( CENTRE_FRAME + value ));
        elif [[ "$value" =~ ^[0-9]+$ ]]; then echo "$value";
        else echo "[ERROR] Invalid frame: $value" >&2; exit 1; fi
    }
    START_FRAME=$(resolve_frame "$start_answer")
    END_FRAME=$(resolve_frame "$end_answer")
fi
(( START_FRAME >= 0 && END_FRAME >= START_FRAME )) || { echo "[ERROR] Invalid replacement range" >&2; exit 1; }
DONOR_START=$(( START_FRAME - FRAME_SHIFT ))
COUNT=$(( END_FRAME - START_FRAME + 1 ))
(( DONOR_START >= 0 )) || { echo "[ERROR] Mapped donor frame is negative" >&2; exit 1; }

echo ""
echo "Repair plan"
echo "  Mode:       $MODE"
echo "  Original:   frames $START_FRAME..$END_FRAME ($COUNT frames)"
echo "  Donor:      frames $DONOR_START..$((DONOR_START + COUNT - 1))"
echo "  Output:     $OUTPUT"
if [[ "$MODE" == full-frame ]]; then
    echo "  Payload:    donor video, audio, timecode, and auxiliary metadata"
else
    echo "  Payload:    donor video DIF blocks only; original audio/metadata retained"
fi
if [[ "$YES" == false ]]; then
    printf "Write repaired DV? [y/N] "
    read -r answer </dev/tty
    [[ "${answer,,}" == y ]] || { echo "Aborted."; exit 0; }
fi

# Staged beside the final path, not inside --work-dir, so publication is a
# rename within one directory and therefore atomic: the output either does not
# exist or is the fully verified repair. Nothing observes a partial one.
STAGED_OUTPUT="$(dirname -- "$OUTPUT")/.in-progress-$(basename -- "$OUTPUT")"
[[ ! -e "$STAGED_OUTPUT" ]] || {
    echo "[ERROR] A staged repair already exists: $STAGED_OUTPUT" >&2
    echo "        Another run may be in progress. Remove it if not." >&2
    STAGED_OUTPUT=""   # not ours to delete on the way out
    exit 1
}
# The record is staged alongside the output and published with it, for the
# same reason: a record on its own asserts that a repair happened.
STAGED_RECORD="${WORK_DIR}/.in-progress-repair_record.json"
rm -f -- "$STAGED_RECORD"
python3 "$HELPER" --original "$ORIGINAL_DV" --donor "$DONOR_DV" \
    --output "$STAGED_OUTPUT" --original-start "$START_FRAME" --original-end "$END_FRAME" \
    --donor-start "$DONOR_START" --mode "$MODE" --record "$STAGED_RECORD"

# Decode a small region spanning both boundaries. -xerror makes corrupt DV
# frames fatal; framemd5 provides a durable decoded-video verification artifact.
PREVIEW_START=$(( START_FRAME > 60 ? START_FRAME - 60 : 0 ))
PREVIEW_COUNT=$(( COUNT + 120 ))
PREVIEW_SECS=$(python3 -c 'import sys; num=lambda s: float(s) if "." in s else int(s); print(num(sys.argv[1])*num(sys.argv[2])/num(sys.argv[3]))' "${PREVIEW_START}" "${FPS_DEN}" "${FPS_NUM}")
ffmpeg -hide_banner -loglevel error -xerror -ss "$PREVIEW_SECS" -i "$STAGED_OUTPUT" \
    -frames:v "$PREVIEW_COUNT" -an -f framemd5 "${WORK_DIR}/repaired_region.framemd5"
# The preview is the repaired DV's own frames, byte for byte: FFmpeg's DV muxer
# would drop a picture if the audio around the splice ran short.
dd if="$STAGED_OUTPUT" of="${WORK_DIR}/repaired_preview.dv" bs="$FRAME_BYTES" \
    skip="$PREVIEW_START" count="$PREVIEW_COUNT" status=none

# The source mtime represents capture time, not the time this repaired copy was
# written. Apply it after verification/preview reads so it remains authoritative.
touch -m --reference="$ORIGINAL" "$STAGED_OUTPUT"

# Finish the record while both artefacts are still staged. The helper recorded
# the path it was given, but the durable record must name the final repair.
# Doing this before publication means a JSON/read/write failure still leaves no
# final-looking output behind.
python3 - "$STAGED_RECORD" "$OUTPUT" <<'PY'
import json, os, sys
staged, output = sys.argv[1:]
with open(staged, encoding="utf-8") as fh:
    data = json.load(fh)
data["output"] = output
tmp = staged + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
    fh.flush()
    os.fsync(fh.fileno())
os.replace(tmp, staged)
PY

# Verified and fully described: publish the media, then its record. These are
# necessarily two renames, but no fallible rendering remains between them.
mv -- "$STAGED_OUTPUT" "$OUTPUT"
STAGED_OUTPUT=""
mv -- "$STAGED_RECORD" "$RECORD"
STAGED_RECORD=""

# Extracted JPEGs and the generated HTML are only needed during interactive
# alignment. Keep the compact alignment.json, but discard comparator payloads.
if [[ -n "${ALIGN_DIR:-}" && -d "$ALIGN_DIR" ]]; then
    rm -rf -- "$ALIGN_DIR"
fi

echo ""
echo "Repair complete and verified."
echo "  Repaired DV: $OUTPUT"
echo "  Preview:     ${WORK_DIR}/repaired_preview.dv"
echo "  Record:      $RECORD"
echo "  Frame MD5:   ${WORK_DIR}/repaired_region.framemd5"
echo "  Output mtime preserved from original: $(stat -c '%y' "$OUTPUT")"
echo "Inspect the preview at both splice boundaries before replacing any source."

} # end main

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
