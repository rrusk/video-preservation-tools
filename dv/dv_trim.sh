#!/usr/bin/env bash
# ==============================================================================
# Script Name: dv_trim.sh
# Description: Trims the start and/or end of a DV or MKV file using stream
#              copy (no re-encode, no quality loss).
#
#              If the input is a DV1 AVI file it is automatically converted
#              to a raw .dv file first (original .avi is left untouched).
#
#              For dvgrab-style _YYYYMMDD_HHMM001 files the trimmed output is
#              written without the 001 suffix and the original is left untouched.
#              For other files the original is renamed to
#              <stem>_original_TIMESTAMP.<ext> and the trimmed file takes its name.
#
#              At least one of --start or --end must be specified.
#
# Usage:
#   ./dv_trim.sh [--start START_TIME] [--end END_TIME] <input>
#
# Arguments:
#   --start START_TIME  Discard everything before this point.
#                       Accepts HH:MM:SS, MM:SS, or raw seconds (decimals ok).
#   --end   END_TIME    For DV: the frame at (or nearest to) this time is the
#                       LAST frame kept; everything after it is discarded.
#                       Round-to-nearest-frame -- no need to pick a value
#                       between two frames, just use the last good frame's
#                       own pts directly (e.g. from
#                       extract_boundary_frames.sh's table).
#                       For MKV/AVI: discards everything after this point
#                       (ffmpeg -t semantics, not frame-exact).
#                       Always measured from the START of the original file
#                       (not from --start). Accepts HH:MM:SS, MM:SS, or raw
#                       seconds (decimals ok).
#   input               Source DV (.dv), DV-in-AVI (.avi), or FFV1/MKV (.mkv)
#                       file.
#
# Trim record (trim_record.json):
#   Every successful trim writes a JSON record to
#     <dir>/<final_stem>.annotations/trim_record.json
#   (the ".annotations" subdirectory is created if absent). Fields:
#     source_file, original_size_bytes, original_duration_secs, start_secs,
#     end_secs, trimmed_duration_secs, trimmed_at.  start_secs/end_secs are
#     null when that bound was not given.  original_size_bytes is used by the
#     already-trimmed safety check to confirm a candidate _original_ file
#     really is the original before offering to revert it.
#
# Examples:
#   Trim start only:
#     ./dv_trim.sh --start 0:08 capture.dv
#
#   Trim end only:
#     ./dv_trim.sh --end 1:23:45 capture.dv
#
#   Trim both ends:
#     ./dv_trim.sh --start 0:08 --end 1:23:45 capture.dv
#     ./dv_trim.sh --start 8.0 --end 5025.3 capture.mkv
#
# Notes:
#   - --end is always relative to the start of the original file, not to
#     --start.  If both are given, ffmpeg receives -ss START and
#     -t (END - START) so the output duration is END minus START.
#   - Stream copy preserves the original codec and quality exactly.
#   - For AVI input the DV stream is extracted to raw .dv before trimming;
#     the original .avi is left untouched.
#   - The discarded start/end segment(s) are always written alongside the
#     input as <stem>_trim_preview_start.<ext> and/or
#     <stem>_trim_preview_end.<ext>. They are the only record of what left
#     the file, so writing them is not optional.
#     If a preview clip already exists it is overwritten.
# ==============================================================================

{
main() {
set -euo pipefail

VERSION="1.0.0"

# ------------------------------------------------------------------------------
# Dependency check
# ------------------------------------------------------------------------------
for cmd in ffmpeg ffprobe gawk; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "[ERROR] Required tool not found: $cmd"
        exit 1
    }
done

# ------------------------------------------------------------------------------
# Usage
# ------------------------------------------------------------------------------
usage() {
    echo "Usage: $0 [--start START_TIME] [--end END_TIME] <input>"
    echo "  At least one of --start or --end is required."
    echo "  Times: HH:MM:SS, MM:SS, or seconds (decimals ok)."
    echo ""
    echo "  --end is measured from the start of the original file."
    echo "  -h, --help Show this help and exit."
    echo "  -V, --version Show the version and exit."
    echo "  The discarded start/end segment(s) are always written as"
    echo "  <stem>_trim_preview_start.<ext> / <stem>_trim_preview_end.<ext>"
    echo "  so you can verify exactly what was cut. They are the only"
    echo "  record of what left the file."
    echo ""
    echo "Examples:"
    echo "  $0 --start 0:08 capture.dv"
    echo "  $0 --end 1:23:45 capture.dv"
    echo "  $0 --start 0:08 --end 1:23:45 capture.mkv"
}

# ------------------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------------------
START_TIME=""
END_TIME=""
INPUT=""

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --start)
            [[ -z "${2:-}" ]] && { echo "[ERROR] --start requires a time value."; exit 1; }
            START_TIME="$2"
            shift 2
            ;;
        --end)
            [[ -z "${2:-}" ]] && { echo "[ERROR] --end requires a time value."; exit 1; }
            END_TIME="$2"
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            usage
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            if [[ -z "$INPUT" ]]; then
                INPUT="$1"
            else
                echo "[ERROR] Unexpected argument: $1"
                usage
                exit 1
            fi
            shift
            ;;
    esac
done

# Validate: at least one trim point required
if [[ -z "$START_TIME" && -z "$END_TIME" ]]; then
    echo "[ERROR] At least one of --start or --end must be specified."
    usage
    exit 1
fi

# Validate: input file required
if [[ -z "$INPUT" ]]; then
    echo "[ERROR] No input file specified."
    usage
    exit 1
fi

[[ -f "$INPUT" ]] || { echo "[ERROR] File not found: $INPUT"; exit 1; }

# Capture the TRUE original file's path now, before any AVI-to-DV conversion
# below reassigns $INPUT to point at a freshly-created intermediate. This is
# the actual capture file whose mtime (the real recording date) must end up
# on the final trimmed output -- captured here so it survives regardless of
# which path (AVI conversion or direct DV/MKV) the rest of the script takes.
TRUE_ORIGINAL_INPUT="$INPUT"

# ------------------------------------------------------------------------------
# Helper: convert HH:MM:SS or MM:SS or raw seconds to fractional seconds.
# Used to compute the -t duration when both --start and --end are given.
# ------------------------------------------------------------------------------
to_seconds() {
    local T="$1"
    # NOTE: must use printf with a fixed decimal count, not gawk's bare
    # print -- print's default OFMT is "%.6g" (6 SIGNIFICANT digits, not 6
    # decimal places), which silently truncates precision on any value over
    # 999 seconds. Confirmed by direct test: 6362.789767 (a frame-exact pts
    # from extract_boundary_frames.sh, used directly as --end per its own
    # documented workflow) was being truncated to 6362.79 -- 4 decimal
    # places of precision lost, more than 10x a single frame duration
    # (~0.0334s). On a long tape this can shift the computed frame index
    # across a frame boundary, picking the wrong frame even though the
    # value passed on the command line was exact.
    gawk -v t="$T" 'BEGIN {
        n = split(t, a, ":")
        if (n == 3) printf "%.6f", a[1]*3600 + a[2]*60 + a[3]
        else if (n == 2) printf "%.6f", a[1]*60 + a[2]
        else printf "%.6f", t + 0
    }'
}

# ------------------------------------------------------------------------------
# Helper: run "ffmpeg ... -c copy <output>" with the same live progress
# formatting used for both the AVI->DV conversion and the main trim, so the
# trim preview clips get identical console output.  Takes the
# output path last; all preceding arguments are passed to ffmpeg as-is.
# ------------------------------------------------------------------------------
run_ffmpeg_copy() {
    local output="${*: -1}"
    local args=( "${@:1:$#-1}" )
    # -y: overwrite an existing preview clip from a prior run non-interactively.
    # Without it, ffmpeg blocks on a "Overwrite? [y/N]" stdin prompt that never
    # gets answered (stdin isn't a terminal here), hanging the script.
    stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats -y \
        "${args[@]}" -c copy "$output" 2>&1 | gawk '
        BEGIN { RS = "\r" }
        {
            n = split($0, sublines, "\n")
            for (i = 1; i <= n; i++) {
                line = sublines[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                if (line == "") continue
                if (line ~ /^frame=/) { printf "\r  %s", line; fflush() }
                else                  { printf "\n  %s\n", line; fflush() }
            }
        }'
    echo ""
}

# ------------------------------------------------------------------------------
# Helper: build the -i/-ss/-t arguments for a copy-cut of $1 (source file)
# covering [START_SECS, END_SECS) where either bound may be empty (meaning
# "from the beginning" / "to EOF"). Applies the same DV-vs-other -ss
# placement rule as the main trim below (output-seek for raw .dv, for frame
# accuracy; input-seek otherwise, for speed) so a trim preview clip
# is cut with the exact same seek semantics as the real trim -- it shows
# exactly what was discarded, not an approximation.
#
# Usage: build_seek_args SRC START_SECS END_SECS
# Result left in the SEEK_ARGS array.
# ------------------------------------------------------------------------------
build_seek_args() {
    local src="$1" start_secs="$2" end_secs="$3"
    local src_ext="${src##*.}"
    SEEK_ARGS=()
    if [[ "${src_ext,,}" == "dv" ]]; then
        SEEK_ARGS+=( -i "$src" )
        [[ -n "$start_secs" ]] && SEEK_ARGS+=( -ss "$start_secs" )
    else
        [[ -n "$start_secs" ]] && SEEK_ARGS+=( -ss "$start_secs" )
        SEEK_ARGS+=( -i "$src" )
    fi
    if [[ -n "$end_secs" ]]; then
        if [[ -n "$start_secs" ]]; then
            local dur
            dur=$(gawk -v s="$start_secs" -v e="$end_secs" 'BEGIN { printf "%.6f", e - s }')
            SEEK_ARGS+=( -t "$dur" )
        else
            SEEK_ARGS+=( -t "$end_secs" )
        fi
    fi
}

    # ------------------------------------------------------------------------------
    # AVI input handling: extract DV stream to raw .dv before trimming.
    # Raw .dv seeks cleanly in VLC; AVI remuxing via ffmpeg rebuilds the index
    # and inflates the output.  The original .avi is left untouched.
    # ------------------------------------------------------------------------------
    WAS_AVI_INPUT=false
    ext="${INPUT##*.}"
    if [[ "${ext,,}" == "avi" ]]; then
        WAS_AVI_INPUT=true
        codec=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_name \
            -of default=noprint_wrappers=1:nokey=1 \
            "$INPUT")
        if [[ "$codec" != "dvvideo" ]]; then
            echo "[ERROR] $INPUT does not contain a DV stream (codec: ${codec:-unknown})."
            echo "        Only DV1/DV2 AVI files are supported."
            exit 1
        fi

        DV_INPUT="${INPUT%.*}.dv"
        if [[ -e "$DV_INPUT" ]]; then
            echo "[ERROR] Converted file already exists: $DV_INPUT"
            echo "        Remove or rename it before running this script."
            exit 1
        fi

        echo "AVI input detected -- converting to raw DV first..."
        echo "  Source : $INPUT ($(stat -L -c%s "$INPUT") bytes)"
        echo "  Output : $DV_INPUT"

        AVI_SOURCE_FRAMES=$(ffprobe -v error -select_streams v:0 -count_packets \
            -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$INPUT" 2>/dev/null) || true
        [[ "$AVI_SOURCE_FRAMES" =~ ^[0-9]+$ ]] && (( AVI_SOURCE_FRAMES > 0 )) || {
            echo "[ERROR] Could not count the DV frames in: $INPUT" >&2
            echo "        Refusing to convert without a number to verify against." >&2
            exit 1
        }
        echo "  Frames : $AVI_SOURCE_FRAMES to convert"

        # The same extraction as avi_to_dv.sh: the DV packets are written
        # unchanged by the data muxer, never by "-f dv". The DV muxer rewrites
        # subcode/VAUX even under -c copy, and without -map it also takes a
        # DV2 AVI's separate PCM track and rebuilds every audio block from it,
        # losing the audio embedded in each frame alongside its picture.
        stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats \
            -i "$INPUT" -map 0:v:0 -c:v copy -an -f data \
            "$DV_INPUT" 2>&1 | gawk '
            BEGIN { RS = "\r" }
            {
                n = split($0, sublines, "\n")
                for (i = 1; i <= n; i++) {
                    line = sublines[i]
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                    if (line == "") continue
                    if (line ~ /^frame=/) { printf "\r  %s", line; fflush() }
                    else                  { printf "\n  %s\n", line; fflush() }
                }
            }'
        echo ""

        # Same verification as avi_to_dv.sh, for the same reason: this is the
        # same operation, and a conversion that silently drops frames would
        # then be trimmed and published as if it were the whole recording.
        # 120,000 bytes per NTSC frame, 144,000 for PAL, no exceptions.
        CONV_FRAME_BYTES=120000
        CONV_HEIGHT=$(ffprobe -v error -select_streams v:0 -show_entries stream=height \
            -of default=nw=1:nk=1 "$DV_INPUT" 2>/dev/null) || true
        [[ "$CONV_HEIGHT" == 576 ]] && CONV_FRAME_BYTES=144000
        CONV_BYTES=$(stat -c%s "$DV_INPUT" 2>/dev/null) || CONV_BYTES=0
        if (( CONV_BYTES % CONV_FRAME_BYTES != 0 )); then
            rm -f -- "$DV_INPUT"
            echo "[ERROR] Converted DV is ${CONV_BYTES} bytes, not a whole number" >&2
            echo "        of ${CONV_FRAME_BYTES}-byte frames -- truncated mid-frame." >&2
            echo "        Incomplete output removed: $DV_INPUT" >&2
            exit 1
        fi
        CONV_FRAMES=$(( CONV_BYTES / CONV_FRAME_BYTES ))
        if (( CONV_FRAMES != AVI_SOURCE_FRAMES )); then
            rm -f -- "$DV_INPUT"
            echo "[ERROR] Conversion changed the frame count:" >&2
            echo "        $AVI_SOURCE_FRAMES in, $CONV_FRAMES out" \
                 "($(( AVI_SOURCE_FRAMES - CONV_FRAMES )) lost)." >&2
            echo "        Incomplete output removed: $DV_INPUT" >&2
            exit 1
        fi
        echo "  Conversion complete: ${CONV_FRAMES} frames, matching the AVI exactly."
        INPUT="$DV_INPUT"
    fi

    # ------------------------------------------------------------------------------
    # Run the main trim.
    #
    # For raw .dv input: use dd with bs=120000 (one NTSC DV frame per block).
    # DV frames are exactly 120,000 bytes with no exceptions, so frame boundaries
    # are trivially computable from byte offsets -- no demuxing or decoding
    # needed at all. dd reads sequentially and is bounded only by HDD throughput,
    # significantly faster than ffmpeg's DV demuxer which decodes audio headers
    # to find frame boundaries even with -c copy.
    #
    # Frame index math:
    #   start_frame = round(START_SECS * 30000/1001)  -- nearest frame
    #   end_frame   = round(END_SECS   * 30000/1001) + 1  -- exclusive bound
    #                 past the nearest frame to END_SECS
    #   count       = end_frame - start_frame
    #
    # Both bounds round to NEAREST, not floor/ceiling -- DV is all-intra, so
    # every frame is independently addressable by exact byte offset and
    # there's no GOP/keyframe-snapping ambiguity the way there was with
    # ffmpeg's -ss/-t on MPEG-2. The operator hands this the LAST GOOD
    # frame's own pts for --end (read straight off
    # extract_boundary_frames.sh's table, same as --start) -- no midpoint or
    # floor/ceiling logic needed. See the actual computation below for the
    # authoritative version of this; this comment previously described an
    # earlier floor-based/midpoint approach that no longer matches the code.
    #
    # For MKV/AVI: ffmpeg stream copy as before (containers handle seek points
    # correctly via index; frame size is not fixed so dd can't be used).
    # ------------------------------------------------------------------------------
    # Compute START_SECS and END_SECS unconditionally here -- needed both for
    # the dd frame-index math below (DV path) and for the FFMPEG_ARGS block
    # (MKV/AVI path), and also by the preview-clip and verification sections.
    if [[ -n "$START_TIME" ]]; then
        START_SECS=$(to_seconds "$START_TIME")
    fi
    if [[ -n "$END_TIME" ]]; then
        END_SECS=$(to_seconds "$END_TIME")
    fi

    # ------------------------------------------------------------------------------
    # Determine output filenames.
    #
    # dvgrab names files with a _YYYYMMDD_HHMM001 suffix (the trailing "001" is a
    # segment counter).  When the input matches that pattern the trimmed file is
    # written directly to the name without the "001", and the original is left
    # untouched -- it already has the unique timestamped name dvgrab gave it.
    #
    # For any other input the existing behaviour applies: the original is renamed
    # to <stem>_original_TIMESTAMP.<ext> and the trimmed file takes the original
    # name.
    # ------------------------------------------------------------------------------
    dir=$(dirname "$INPUT")
    base=$(basename "$INPUT")
    stem="${base%.*}"
    ext="${base##*.}"
    TEMP="${dir}/${stem}_trimming.${ext}"

    if [[ "$stem" =~ _[0-9]{8}_[0-9]{4}001$ ]]; then
        # dvgrab-style name: write trimmed file without the 001 segment suffix.
        # The original file is left in place with its existing name.
        TARGET="${dir}/${stem%001}.${ext}"
        ORIGINAL=""
    else
        # Generic input: rename original and overwrite with trimmed file.
        TIMESTAMP=$(date +%Y%m%d_%H%M%S)
        ORIGINAL="${dir}/${stem}_original_${TIMESTAMP}.${ext}"
        TARGET="${dir}/${stem}.${ext}"

        # Safety check: if a previous trim of this file already exists (i.e. a
        # file matching <stem>_original_*.<ext> is present alongside the input),
        # the input is already a trimmed copy. Offer to revert it (restoring the
        # true original) so the trim can be redone, verifying via the recorded
        # original_size_bytes in trim_record.json that the candidate file really
        # is the original and not some other file that happens to match the glob.
        if compgen -G "${dir}/${stem}_original_*.${ext}" > /dev/null 2>&1; then
            ORIG_CANDIDATES=( "${dir}/${stem}_original_"*".${ext}" )
            TRIM_RECORD_CHECK="${dir}/${stem}.annotations/trim_record.json"

            echo "[WARN] A previous trim of this file already exists:" >&2
            for f in "${ORIG_CANDIDATES[@]}"; do
                echo "         $f ($(stat -c%s "$f") bytes)" >&2
            done

            # Read expected original size from trim_record.json if present.
            EXPECTED_SIZE=""
            if [[ -f "$TRIM_RECORD_CHECK" ]]; then
                # Not indented, and the path is passed as an argument. Python
                # takes leading whitespace as an indent error, so an indented
                # -c body fails before it runs -- and with stderr discarded the
                # only symptom was an empty result, which reads as "no record
                # found" and made the revert offer below unreachable.
                EXPECTED_SIZE=$(python3 -c '
import json, sys
try:
    r = json.load(open(sys.argv[1]))
    v = r.get("original_size_bytes")
    print(v if v is not None else "")
except Exception:
    print("")
' "$TRIM_RECORD_CHECK" 2>/dev/null)
            fi

            # Identify which candidate matches the recorded size (there should
            # only ever be one, but check all to be safe).
            REVERT_FROM=""
            for f in "${ORIG_CANDIDATES[@]}"; do
                CANDIDATE_SIZE=$(stat -c%s "$f")
                if [[ -n "$EXPECTED_SIZE" && "$CANDIDATE_SIZE" == "$EXPECTED_SIZE" ]]; then
                    REVERT_FROM="$f"
                    break
                fi
            done

            if [[ -z "$REVERT_FROM" ]]; then
                if [[ -n "$EXPECTED_SIZE" ]]; then
                    echo "[ERROR] No candidate _original_ file matches the recorded" >&2
                    echo "        original size (${EXPECTED_SIZE} bytes) from trim_record.json." >&2
                    echo "        Cannot safely revert. Restore the original manually." >&2
                else
                    echo "[ERROR] No trim_record.json found -- cannot verify which" >&2
                    echo "        _original_ file is the true original." >&2
                    echo "        Restore the original manually, then re-run." >&2
                fi
                exit 1
            fi

            REVERT_SIZE=$(stat -c%s "$REVERT_FROM")
            echo "" >&2
            echo "  Found original: $REVERT_FROM" >&2
            echo "  Recorded size:  ${EXPECTED_SIZE} bytes" >&2
            echo "  Actual size:    ${REVERT_SIZE} bytes  [MATCH]" >&2
            echo "" >&2
            printf "Revert to original and redo trim? [y/N] " >&2
            read -r REVERT_ANSWER </dev/tty
            if [[ "${REVERT_ANSWER,,}" != "y" ]]; then
                echo "Aborted." >&2
                exit 1
            fi

            echo "Reverting: $REVERT_FROM -> $INPUT" >&2
            mv "$REVERT_FROM" "$INPUT"
            # Remove the old trim_record.json so it reflects the new trim only.
            rm -f "$TRIM_RECORD_CHECK"
            echo "Reverted. Proceeding with trim..." >&2
        fi
    fi

    echo "Input:    $INPUT ($(stat -L -c%s "$INPUT") bytes)"
    [[ -n "$START_TIME" ]] && echo "Start:    $START_TIME"
    [[ -n "$END_TIME"   ]] && echo "End:      $END_TIME"
    echo "Started:  $(date)"

    if [[ "${ext,,}" == "dv" ]]; then
        # DV path: pure byte copy via dd, no ffmpeg demuxer/decoder involved.
        DV_FRAME_SIZE=120000
        DV_FPS_NUM=30000
        DV_FPS_DEN=1001

        # Compute start/end frame indices.
        #
        # --end TIME means: keep the frame whose pts is at (or nearest to) TIME,
        # inclusive, and discard everything after it. This is just round-to-
        # nearest-frame -- no floor/ceiling/midpoint logic needed, because DV is
        # all-intra: every frame is independently addressable by exact byte
        # offset, so there's no GOP/keyframe-snapping ambiguity the way there
        # was with ffmpeg's -ss/-t. The operator reads a frame's own pts
        # directly off extract_boundary_frames.sh's table (the LAST GOOD frame's
        # own pts, not a midpoint between it and the next frame) and passes that
        # straight to --end.
        #
        # last_frame_to_keep = round(end_secs * fps)
        # end_frame (exclusive upper bound for dd count) = last_frame_to_keep + 1
        DD_ARGS=$(gawk \
            -v start_secs="${START_SECS:-0}" \
            -v end_secs="${END_SECS:-}" \
            -v fps_num="$DV_FPS_NUM" \
            -v fps_den="$DV_FPS_DEN" \
            'BEGIN {
                fps = fps_num / fps_den
                start_frame = int(start_secs * fps + 0.5)   # round to nearest

                if (end_secs == "") {
                    # No --end: copy from start_frame to EOF (count="" means all).
                    printf "skip=%d", start_frame
                } else {
                    last_frame_to_keep = int(end_secs * fps + 0.5)  # round to nearest
                    end_frame = last_frame_to_keep + 1               # exclusive bound

                    count = end_frame - start_frame
                    if (count <= 0) {
                        print "ERROR"
                        exit 1
                    }
                    printf "skip=%d count=%d", start_frame, count
                }
            }')

        if [[ "$DD_ARGS" == "ERROR" ]]; then
            echo "[ERROR] --end resolves to no frames after --start." >&2
            exit 1
        fi

        DD_SKIP=$(echo  "$DD_ARGS" | gawk '{print $1}' | cut -d= -f2)
        DD_COUNT=$(echo "$DD_ARGS" | gawk '{print $2}' | cut -d= -f2)

        # Compute expected output size for progress context: with --end, it's
        # exactly DD_COUNT frames; without --end, it's (total_frames - DD_SKIP).
        SOURCE_BYTES=$(stat -L -c%s "$INPUT")
        # A raw DV stream is a whole number of fixed-size frames, so a
        # remainder here means the source itself is truncated mid-frame. That
        # is worth stopping for: trimming a damaged file produces a smaller
        # damaged file, and the arithmetic below would silently round the
        # partial frame away.
        if (( SOURCE_BYTES % DV_FRAME_SIZE != 0 )); then
            echo "[ERROR] $INPUT is ${SOURCE_BYTES} bytes, not a whole number of" >&2
            echo "        ${DV_FRAME_SIZE}-byte DV frames. The source is truncated" >&2
            echo "        mid-frame; trimming it would carry that damage forward." >&2
            exit 1
        fi
        SOURCE_FRAMES=$(( SOURCE_BYTES / DV_FRAME_SIZE ))

        # dd is silent about reading past the end: "count=N" beyond EOF copies
        # whatever is there and exits 0, so a --end past the end of the file
        # would quietly produce fewer frames than asked for. Check the bounds
        # before copying rather than discovering it afterwards.
        if (( DD_SKIP >= SOURCE_FRAMES )); then
            echo "[ERROR] --start is at or past the end of the file:" >&2
            echo "        frame $DD_SKIP of $SOURCE_FRAMES." >&2
            exit 1
        fi
        if [[ -n "$DD_COUNT" ]] && (( DD_SKIP + DD_COUNT > SOURCE_FRAMES )); then
            echo "[ERROR] --end is past the end of the file: frames" >&2
            echo "        $DD_SKIP..$(( DD_SKIP + DD_COUNT - 1 )) requested," >&2
            echo "        but the file holds $SOURCE_FRAMES ($(( SOURCE_FRAMES - 1 )) is the last)." >&2
            exit 1
        fi

        if [[ -n "$DD_COUNT" ]]; then
            EXPECTED_OUT_BYTES=$(( DD_COUNT * DV_FRAME_SIZE ))
        else
            EXPECTED_OUT_BYTES=$(( (SOURCE_FRAMES - DD_SKIP) * DV_FRAME_SIZE ))
        fi
        echo "  dd: bs=${DV_FRAME_SIZE} skip=${DD_SKIP}${DD_COUNT:+ count=${DD_COUNT}}"
        echo "  Source: $(stat -L -c%s "$INPUT") bytes -- Output target: ${EXPECTED_OUT_BYTES} bytes"

        if [[ -n "$DD_COUNT" ]]; then
            dd if="$INPUT" of="$TEMP" bs="$DV_FRAME_SIZE" \
                skip="$DD_SKIP" count="$DD_COUNT" status=progress 2>&1
        else
            dd if="$INPUT" of="$TEMP" bs="$DV_FRAME_SIZE" \
                skip="$DD_SKIP" status=progress 2>&1
        fi
        echo ""

        # The expected size was already known before the copy; confirm it
        # rather than only printing it. dd reports success on a short read, so
        # its exit status alone does not establish that every frame arrived.
        ACTUAL_OUT_BYTES=$(stat -c%s "$TEMP" 2>/dev/null) || ACTUAL_OUT_BYTES=0
        if (( ACTUAL_OUT_BYTES != EXPECTED_OUT_BYTES )); then
            rm -f -- "$TEMP"
            echo "[ERROR] Trimmed output is ${ACTUAL_OUT_BYTES} bytes," >&2
            echo "        expected ${EXPECTED_OUT_BYTES}" \
                 "($(( (EXPECTED_OUT_BYTES - ACTUAL_OUT_BYTES) / DV_FRAME_SIZE )) frame(s) short)." >&2
            echo "        Incomplete output removed; the source is untouched." >&2
            exit 1
        fi
        OUTPUT_FRAMES=$(( ACTUAL_OUT_BYTES / DV_FRAME_SIZE ))
        echo "  Verified: ${OUTPUT_FRAMES} frames written," \
             "frames ${DD_SKIP}..$(( DD_SKIP + OUTPUT_FRAMES - 1 )) of ${SOURCE_FRAMES}"
    else
        # MKV/AVI path: ffmpeg stream copy as before.
        FFMPEG_ARGS=()
        [[ -n "${START_SECS:-}" ]] && FFMPEG_ARGS+=( -ss "$START_TIME" )
        FFMPEG_ARGS+=( -i "$INPUT" )

        if [[ -n "${END_SECS:-}" ]]; then
            if [[ -n "${START_SECS:-}" ]]; then
                DURATION=$(gawk -v s="$START_SECS" -v e="$END_SECS" 'BEGIN {
                    d = e - s
                    if (d <= 0) { print "ERROR"; exit 1 }
                    printf "%.6f", d
                }')
                if [[ "$DURATION" == "ERROR" ]]; then
                    echo "[ERROR] --end ($END_TIME) must be after --start ($START_TIME)."
                    exit 1
                fi
                FFMPEG_ARGS+=( -t "$DURATION" )
            else
                FFMPEG_ARGS+=( -t "$END_TIME" )
            fi
        fi

        FFMPEG_ARGS+=( -c copy )

        stdbuf -eL ffmpeg -hide_banner -loglevel warning -stats \
            "${FFMPEG_ARGS[@]}" \
            "$TEMP" 2>&1 | gawk '
            BEGIN { RS = "\r" }
            {
                n = split($0, sublines, "\n")
                for (i = 1; i <= n; i++) {
                    line = sublines[i]
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                    if (line == "") continue
                    if (line ~ /^frame=/) { printf "\r  %s", line; fflush() }
                    else                  { printf "\n  %s\n", line; fflush() }
                }
            }'
        echo ""
    fi

    # ------------------------------------------------------------------------------
    # Verify the trimmed output before touching the original or promoting the
    # temp file into place. set -euo pipefail already halts the script if ffmpeg
    # itself exits non-zero (confirmed: pipefail correctly propagates ffmpeg's
    # exit status through the gawk progress-formatting pipe above) -- but it does
    # NOT catch ffmpeg exiting 0 while still producing an empty, truncated, or
    # wrong-duration file. Given this script's whole purpose is operating on the
    # only copy of irreplaceable tape captures, and the next two lines either
    # rename the original out of the way or overwrite the canonical filename
    # outright, a silently-bad trim must never reach that point unverified.
    # ------------------------------------------------------------------------------
    if [[ ! -s "$TEMP" ]]; then
        echo "[ERROR] Trim produced an empty or missing file: $TEMP" >&2
        echo "        Original file is untouched. Nothing was renamed or overwritten." >&2
        rm -f "$TEMP"
        exit 1
    fi

    if ! ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_type \
            -of default=noprint_wrappers=1:nokey=1 \
            "$TEMP" 2>/dev/null | grep -q video; then
        echo "[ERROR] Trimmed output has no readable video stream: $TEMP" >&2
        echo "        Original file is untouched. Nothing was renamed or overwritten." >&2
        rm -f "$TEMP"
        exit 1
    fi

    TRIMMED_DUR=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$TEMP" 2>/dev/null)
    if [[ -z "$TRIMMED_DUR" ]]; then
        echo "[ERROR] Could not read duration from trimmed output: $TEMP" >&2
        echo "        Original file is untouched. Nothing was renamed or overwritten." >&2
        rm -f "$TEMP"
        exit 1
    fi

    # Original (pre-trim) duration of $INPUT -- needed both for the gross-error
    # sanity check below and for the trim_record.json sidecar written further
    # down, so it is computed unconditionally here rather than only on the
    # --start-only path that previously needed it.
    SOURCE_DUR=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$INPUT" 2>/dev/null)
    # Capture original size before any rename -- $INPUT still points at the
    # true original here (for AVI inputs, TRUE_ORIGINAL_INPUT is the .avi which
    # was never moved, so we use that instead to get the right file's size).
    if [[ "$WAS_AVI_INPUT" == true ]]; then
        SOURCE_SIZE=$(stat -L -c%s "$TRUE_ORIGINAL_INPUT" 2>/dev/null || echo "null")
    else
        SOURCE_SIZE=$(stat -L -c%s "$INPUT" 2>/dev/null || echo "null")
    fi

    # Verify the trimmed output duration.
    #
    # For DV: dd copies an exact number of frames (DD_COUNT), each exactly
    # 120,000 bytes, so the expected duration is DD_COUNT * 1001/30000 to
    # floating-point precision. Any deviation means something went wrong with
    # the dd invocation -- treat as a hard error with no tolerance.
    #
    # For MKV/AVI: ffmpeg's -t/-ss rounding can introduce small differences
    # (a frame or two), so a 2s tolerance is used to catch gross errors only.
    if [[ "${ext,,}" == "dv" ]]; then
        # For DV: dd copies an exact number of frames, each exactly 120,000 bytes,
        # so expected duration is exact. Any deviation is a hard error.
        if [[ -n "$DD_COUNT" ]]; then
            EXACT_FRAMES="$DD_COUNT"
        else
            # --start only, no --end: dd copied to EOF. Derive exact frame count
            # from the output file size -- no estimation needed.
            TEMP_SIZE=$(stat -c%s "$TEMP")
            EXACT_FRAMES=$(( TEMP_SIZE / 120000 ))
        fi
        EXPECTED_DUR=$(gawk -v n="$EXACT_FRAMES" \
            'BEGIN { printf "%.6f", n * 1001/30000 }')
        DUR_OK=$(gawk -v a="$TRIMMED_DUR" -v e="$EXPECTED_DUR" \
            'BEGIN { d = a - e; if (d < 0) d = -d; print (d < 0.001) ? "yes" : "no" }')
        if [[ "$DUR_OK" != "yes" ]]; then
            echo "[ERROR] Trimmed DV output duration does not match exact frame count." >&2
            echo "        Expected exactly: ${EXPECTED_DUR}s  Actual: ${TRIMMED_DUR}s" >&2
            echo "        Original file is untouched. Nothing was renamed or overwritten." >&2
            rm -f "$TEMP"
            exit 1
        fi
    else
        # MKV/AVI: compute approximate expected duration; allow 2s tolerance for
        # ffmpeg seek/duration rounding.
        EXPECTED_DUR=""
        if [[ -n "$START_TIME" && -n "$END_TIME" ]]; then
            EXPECTED_DUR=$(gawk -v s="$START_SECS" -v e="$END_SECS" \
                'BEGIN { printf "%.6f", e - s }')
        elif [[ -n "$END_TIME" ]]; then
            EXPECTED_DUR=$(to_seconds "$END_TIME")
        elif [[ -n "$START_TIME" ]]; then
            if [[ -n "$SOURCE_DUR" ]]; then
                EXPECTED_DUR=$(gawk -v s="$SOURCE_DUR" -v st="$START_SECS" \
                    'BEGIN { d = s - st; print (d > 0 ? d : 0) }')
            fi
        fi
        if [[ -n "$EXPECTED_DUR" ]]; then
            DUR_OK=$(gawk -v a="$TRIMMED_DUR" -v e="$EXPECTED_DUR" \
                'BEGIN { d = a - e; if (d < 0) d = -d; print (d <= 2.0) ? "yes" : "no" }')
            if [[ "$DUR_OK" != "yes" ]]; then
                echo "[ERROR] Trimmed output duration looks wrong." >&2
                echo "        Expected approx: ${EXPECTED_DUR}s  Actual: ${TRIMMED_DUR}s" >&2
                echo "        Original file is untouched. Nothing was renamed or overwritten." >&2
                rm -f "$TEMP"
                exit 1
            fi
        fi
    fi

    if [[ "${ext,,}" == "dv" ]]; then
        echo "  > Verified: trimmed output is readable, duration ${TRIMMED_DUR}s" \
             "(expected exactly ${EXPECTED_DUR}s, ${EXACT_FRAMES} frames)."
    else
        echo "  > Verified: trimmed output is readable, duration ${TRIMMED_DUR}s" \
             "(expected ~${EXPECTED_DUR:-unknown}s)."
    fi

    # ------------------------------------------------------------------------------
    # Trim preview clips: cut and save exactly what was discarded, so it can be
    # viewed to resolve ambiguity about whether a timestamp picked in mpv landed
    # before, on, or after the actual cut frame. Always written: they are the
    # only record of what left the file, and once the trim is published the
    # removed frames exist nowhere else.
    #
    # Trim preview clips: cut and save exactly what was discarded.
    #
    # For .dv: dd byte copy, same as the main trim -- no demuxing or decoding,
    # bounded only by HDD throughput. Frame indices are already computed:
    #   start preview: frames [0, DD_SKIP)          -- dd count=DD_SKIP
    #   end preview:   frames [DD_SKIP+DD_COUNT, EOF) -- dd skip=DD_SKIP+DD_COUNT
    #
    # For MKV/AVI: ffmpeg stream copy via build_seek_args/run_ffmpeg_copy as
    # before (frame size is not fixed so dd cannot be used).
    #
    # Run against $INPUT before the original is touched below.
    # ------------------------------------------------------------------------------
    echo "Saving discarded segment(s) for review..."
    if [[ "${ext,,}" == "dv" ]]; then
        # DV: pure dd byte copy for both preview clips.
        if [[ -n "$START_TIME" ]]; then
            PREVIEW_START="${dir}/${stem}_trim_preview_start.${ext}"
            echo "  Discarded start -> $PREVIEW_START"
            dd if="$INPUT" of="$PREVIEW_START" bs="$DV_FRAME_SIZE" \
                count="$DD_SKIP" status=progress 2>&1
            echo ""
        fi
        if [[ -n "$END_TIME" ]]; then
            PREVIEW_END="${dir}/${stem}_trim_preview_end.${ext}"
            END_FRAME=$(( DD_SKIP + DD_COUNT ))
            echo "  Discarded end   -> $PREVIEW_END"
            dd if="$INPUT" of="$PREVIEW_END" bs="$DV_FRAME_SIZE" \
                skip="$END_FRAME" status=progress 2>&1
            echo ""
        fi
    else
        # MKV/AVI: ffmpeg stream copy.
        if [[ -n "$START_TIME" ]]; then
            PREVIEW_START="${dir}/${stem}_trim_preview_start.${ext}"
            build_seek_args "$INPUT" "" "$START_SECS"
            echo "  Discarded start -> $PREVIEW_START"
            run_ffmpeg_copy "${SEEK_ARGS[@]}" "$PREVIEW_START"
        fi
        if [[ -n "$END_TIME" ]]; then
            PREVIEW_END="${dir}/${stem}_trim_preview_end.${ext}"
            build_seek_args "$INPUT" "$END_SECS" ""
            echo "  Discarded end   -> $PREVIEW_END"
            run_ffmpeg_copy "${SEEK_ARGS[@]}" "$PREVIEW_END"
        fi
    fi

    if [[ -n "$ORIGINAL" ]]; then
        mv "$INPUT" "$ORIGINAL"
    fi
    mv "$TEMP" "$TARGET"

    # Preserve the original capture's mtime on the trimmed file, so the tape's
    # actual recording date stays attached to it rather than being replaced by
    # "whenever this trim happened to run". touch -r copies mtime (and atime)
    # exactly, including sub-second precision.
    #
    # Reference path: TRUE_ORIGINAL_INPUT, captured at the very start before any
    # AVI-to-DV conversion or rename happened, so it always points at the actual
    # original capture file -- not at a freshly-converted intermediate (which
    # would itself have a "just now" mtime) and not at a path that may have
    # already been renamed away by the time this runs.
    #
    #   - AVI input: TRUE_ORIGINAL_INPUT is the .avi, left untouched by this
    #     script the whole time (per its documented behaviour) -- still at its
    #     original path with its original mtime.
    #   - Generic DV/MKV, non-dvgrab-pattern name: TRUE_ORIGINAL_INPUT is the
    #     same file that was just renamed to $ORIGINAL above -- it no longer
    #     exists at its old path, so $ORIGINAL is used instead.
    #   - dvgrab-pattern name (ORIGINAL empty): TRUE_ORIGINAL_INPUT was never
    #     moved at all -- still valid directly.
    # Reference path: prefer $ORIGINAL when set -- in the generic (non-dvgrab)
    # case $TARGET is the SAME path string as the original input, so checking
    # whether TRUE_ORIGINAL_INPUT still exists on disk is not reliable: a file
    # exists there again immediately after mv "$TEMP" "$TARGET", but it is now
    # the freshly-trimmed file, not the original (confirmed by direct test --
    # this was a real bug in an earlier version of this fix, caught because the
    # trimmed file's mtime came back as "just now" instead of the preserved date).
    # $ORIGINAL is unambiguous: it is the path the true original was deliberately
    # renamed to, so if it is set, that is always the correct reference.
    # Reference path for mtime preservation. WAS_AVI_INPUT is checked FIRST and
    # takes priority over $ORIGINAL: when the run started from an AVI, the true
    # original is always TRUE_ORIGINAL_INPUT (the untouched .avi) regardless of
    # what $ORIGINAL holds -- in that case $ORIGINAL refers to the renamed
    # CONVERTED INTERMEDIATE (the .dv made from the AVI), not the true original.
    # Confirmed by direct test: without this priority order, an AVI input
    # incorrectly inherited the freshly-converted .dv's mtime ("just now") rather
    # than the true .avi's actual capture date, because $ORIGINAL pointed at the
    # wrong file.
    #
    # For non-AVI input, $ORIGINAL (when set) is unambiguous: it is the path the
    # true original was deliberately renamed to. When $ORIGINAL is empty
    # (dvgrab-pattern case), the true original was never moved, so
    # TRUE_ORIGINAL_INPUT is still valid directly.
    if [[ "$WAS_AVI_INPUT" == true && -f "$TRUE_ORIGINAL_INPUT" ]]; then
        MTIME_REF="$TRUE_ORIGINAL_INPUT"
    elif [[ -n "$ORIGINAL" ]]; then
        MTIME_REF="$ORIGINAL"
    elif [[ -f "$TRUE_ORIGINAL_INPUT" ]]; then
        MTIME_REF="$TRUE_ORIGINAL_INPUT"
    else
        echo "[WARN] Could not locate a reference file to preserve mtime from." >&2
        echo "       Trimmed file's mtime reflects when the trim ran, not the" >&2
        echo "       original capture date." >&2
        MTIME_REF=""
    fi
    if [[ -n "$MTIME_REF" ]]; then
        touch -r "$MTIME_REF" "$TARGET"
    fi

    # ------------------------------------------------------------------------------
    # Trim record (trim_record.json).
    #
    # Written into <dir>/<final_stem>.annotations/ beside the trimmed output,
    # where <final_stem> is TARGET's own stem (not $stem -- in the dvgrab case
    # the "001" suffix was stripped going from $stem to TARGET, and the record
    # belongs with the file as it now exists, not as it was named before the
    # trim). This directory is also where dv_annotate.sh will later write
    # chapters_raw.tsv / chapters.txt / glitches.tsv for this same DV file, so
    # the ".annotations" suffix is a deliberate, shared convention -- not
    # specific to this script.
    #
    # start_secs / end_secs are recorded as plain seconds (None/null when that
    # bound was not given) rather than the original HH:MM:SS-or-similar strings,
    # so a later reader never needs to re-parse a flexible time format -- it can
    # do "trimmed_dv_secs = original_dv_secs - start_secs" directly.
    #
    # This is a record for reference; nothing downstream rebases timestamps from
    # it automatically (chapter marking happens after trimming, against the
    # already-trimmed file's own timeline) -- but should that assumption ever
    # change, the raw numbers are here rather than needing to be reconstructed.
    # ------------------------------------------------------------------------------
    TARGET_DIR=$(dirname "$TARGET")
    TARGET_BASE=$(basename "$TARGET")
    TARGET_STEM="${TARGET_BASE%.*}"
    ANNOTATIONS_DIR="${TARGET_DIR}/${TARGET_STEM}.annotations"
    TRIM_RECORD="${ANNOTATIONS_DIR}/trim_record.json"

    mkdir -p "$ANNOTATIONS_DIR"

    START_SECS_JSON="null"
    [[ -n "$START_TIME" ]] && START_SECS_JSON=$(to_seconds "$START_TIME")
    END_SECS_JSON="null"
    [[ -n "$END_TIME" ]] && END_SECS_JSON=$(to_seconds "$END_TIME")
    SOURCE_DUR_JSON="${SOURCE_DUR:-null}"

    python3 - "$TRIM_RECORD" "$TRUE_ORIGINAL_INPUT" "$SOURCE_DUR_JSON" \
        "$START_SECS_JSON" "$END_SECS_JSON" "$TRIMMED_DUR" "$SOURCE_SIZE" <<- 'PYEOF'
import sys, json, os

path, source_file, orig_dur, start_secs, end_secs, trimmed_dur, orig_size = sys.argv[1:8]

def num_or_none(s):
    if s == "null" or s == "":
        return None
    return float(s)

def int_or_none(s):
    if s == "null" or s == "":
        return None
    return int(s)

record = {
    "source_file": source_file,
    "original_size_bytes": int_or_none(orig_size),
    "original_duration_secs": num_or_none(orig_dur),
    "start_secs": num_or_none(start_secs),
    "end_secs": num_or_none(end_secs),
    "trimmed_duration_secs": num_or_none(trimmed_dur),
    "trimmed_at": __import__("datetime").datetime.now().isoformat(timespec="seconds"),
}

tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(record, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
	PYEOF

    echo "Finished: $(date)"
    echo "Trimmed:  $TARGET"
    [[ -n "$MTIME_REF" ]] && echo "  mtime preserved from: $MTIME_REF"
    [[ -n "$ORIGINAL" ]] && echo "Original: $ORIGINAL"
    [[ -n "${PREVIEW_START:-}" ]] && echo "Discarded start saved: $PREVIEW_START"
    [[ -n "${PREVIEW_END:-}" ]] && echo "Discarded end saved:   $PREVIEW_END"
    echo "Trim record: $TRIM_RECORD"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
