#!/usr/bin/env bash
# ==============================================================================
# probe_x264_settings.sh — report the actual video encode parameters of a
# finished MKV (or other container), as written to disk — not what any
# pipeline script's source code says it intends to write.
#
# Usage:
#   ./probe_x264_settings.sh <video_file>
#
# Reports (via ffprobe): codec name, profile, pixel format, bit rate,
# resolution, and declared field order for the first video stream. If field
# order is absent, the script checks decoded frame flags and then runs idet on
# 500 frames so that it reports the best available scan-type determination,
# rather than presenting "unknown" as the final answer. Works for any codec
# ffprobe can read, with two known codec-specific gaps:
#   - field_order reports 'unknown' for DV regardless of the true field
#     order, since the AVI/raw-DV container stores no such metadata (DV on
#     NTSC is always BFF in practice).
#   - bit_rate reports 'N/A' at the per-stream level for many MPEG-PS
#     (.mpg/.vob-derived DVD) sources, which commonly lack that header field
#     entirely; the script falls back to the container/format-level bit_rate
#     in that case, labeled as such (it is an overall figure including audio,
#     not a video-only one).
#
# Reports (via mediainfo --Full, if installed): the encoder-embedded settings
# string. This is x264-SPECIFIC — only x264 embeds its own invocation
# (including the real CRF/CRQ value used) into the stream as an SEI message.
# Other codecs (DV, MPEG-2, etc.) have no equivalent mechanism, so finding
# nothing there is the correct, expected result for a non-x264 file, not a
# sign anything is wrong — the script says so explicitly rather than just
# printing "not found" with no context.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage:
  probe_x264_settings.sh VIDEO_FILE

Description:
  Report stored codec, aspect-ratio, scan-type, and x264 settings metadata.

Options:
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.
EOF
}

case "${1:-}" in
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac
[[ $# -eq 1 ]] || { usage >&2; exit 2; }
FILE="$1"

[[ -f "$FILE" ]] || die "file not found: $FILE"
command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found (sudo apt install ffmpeg)"

echo "File: $FILE"
echo ""
echo "--- ffprobe (video stream 0) ---"
# 2>/dev/null: some decoders (DV's "AC EOB marker is absent" / "Concealing
# bitstream errors" being the confirmed case) emit decoder-level warnings to
# stderr that are not suppressed by -v error, since they come from libavcodec
# directly rather than through ffprobe's own log-level-controlled output.
# Without this redirect those lines interleave with -- and have been observed
# to actually corrupt -- the stdout field output below. They are harmless
# (cosmetic tape-leader/DV-decode noise), so discarding them here is correct;
# if you need to see them for actual troubleshooting, drop the redirect.
PROBE_OUT=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,profile,pix_fmt,width,height,bit_rate,r_frame_rate,field_order,sample_aspect_ratio,display_aspect_ratio \
    -of default=noprint_wrappers=1 \
    "$FILE" 2>/dev/null)
echo "$PROBE_OUT"

CODEC_NAME=$(echo "$PROBE_OUT" | grep -oP '(?<=^codec_name=).*')
FIELD_ORDER=$(echo "$PROBE_OUT" | grep -oP '(?<=^field_order=).*')
STREAM_BIT_RATE=$(echo "$PROBE_OUT" | grep -oP '(?<=^bit_rate=).*')
WIDTH=$(echo "$PROBE_OUT" | grep -oP '(?<=^width=).*')
HEIGHT=$(echo "$PROBE_OUT" | grep -oP '(?<=^height=).*')
SAR=$(echo "$PROBE_OUT" | grep -oP '(?<=^sample_aspect_ratio=).*')
DECLARED_DAR=$(echo "$PROBE_OUT" | grep -oP '(?<=^display_aspect_ratio=).*')

# Independently derive DAR = width × SAR / height. This makes a stale or
# incorrect aspect-ratio declaration visible instead of merely echoing it.
if [[ "$SAR" =~ ^([0-9]+):([0-9]+)$ ]] && (( BASH_REMATCH[1] > 0 && BASH_REMATCH[2] > 0 )); then
    SAR_NUM=${BASH_REMATCH[1]}
    SAR_DEN=${BASH_REMATCH[2]}
    DAR_NUM=$((WIDTH * SAR_NUM))
    DAR_DEN=$((HEIGHT * SAR_DEN))
    gcd() {
        local a=$1 b=$2 remainder
        while (( b != 0 )); do
            remainder=$((a % b))
            a=$b
            b=$remainder
        done
        echo "$a"
    }
    DAR_GCD=$(gcd "$DAR_NUM" "$DAR_DEN")
    DAR_NUM=$((DAR_NUM / DAR_GCD))
    DAR_DEN=$((DAR_DEN / DAR_GCD))
    CALCULATED_DAR="${DAR_NUM}:${DAR_DEN}"
    echo "calculated_display_aspect_ratio=${CALCULATED_DAR} (width x SAR / height)"
    FAMILIAR_DAR=$(awk -v numerator="$DAR_NUM" -v denominator="$DAR_DEN" 'BEGIN {
        split("1:1 5:4 4:3 3:2 16:10 16:9 1.85:1 2.35:1 2.39:1", labels, " ")
        split("1/1 5/4 4/3 3/2 16/10 16/9 1.85/1 2.35/1 2.39/1", values, " ")
        actual = numerator / denominator
        best_diff = 1e9
        for (i = 1; i <= length(labels); i++) {
            split(values[i], parts, "/")
            candidate = parts[1] / parts[2]
            diff = (actual > candidate ? actual - candidate : candidate - actual) / candidate * 100
            if (diff < best_diff) {
                best_diff = diff
                best_label = labels[i]
            }
        }
        if (best_diff <= 1.0 && best_diff > 0.000001)
            printf "%s %.3f", best_label, best_diff
    }')
    if [[ -n "$FAMILIAR_DAR" ]]; then
        read -r FAMILIAR_LABEL FAMILIAR_DIFFERENCE <<<"$FAMILIAR_DAR"
        echo "familiar_display_aspect_ratio~=${FAMILIAR_LABEL} (${FAMILIAR_DIFFERENCE}% difference)"
    fi
    if [[ "$DECLARED_DAR" =~ ^([0-9]+):([0-9]+)$ ]]; then
        DECLARED_DAR_NUM=${BASH_REMATCH[1]}
        DECLARED_DAR_DEN=${BASH_REMATCH[2]}
        if (( DAR_NUM * DECLARED_DAR_DEN != DECLARED_DAR_NUM * DAR_DEN )); then
            echo "WARNING: ffprobe display_aspect_ratio=${DECLARED_DAR} disagrees with calculated DAR=${CALCULATED_DAR}" >&2
        fi
    fi
else
    echo "calculated_display_aspect_ratio=unknown (sample_aspect_ratio is unavailable)"
fi

# field_order is only stream metadata. Older MPEG-4 Part 2 files and several
# containers often omit it even when the encoded frames are interlaced. In
# that case, inspect codec-level frame flags; if those are also unavailable or
# contradictory, use idet's pixel-level analysis as a final fallback.
if [[ "$CODEC_NAME" == dv* ]]; then
    echo "detected_scan_type=interlaced"
    echo "detected_field_order=BFF (DV/NTSC codec convention)"
    echo "detection_source=codec convention"
elif [[ "$FIELD_ORDER" == "progressive" ]]; then
    echo "detected_scan_type=progressive"
    echo "detection_source=stream metadata"
elif [[ "$FIELD_ORDER" == "tt" ]]; then
    echo "detected_scan_type=interlaced"
    echo "detected_field_order=TFF"
    echo "detection_source=stream metadata"
elif [[ "$FIELD_ORDER" == "bb" ]]; then
    echo "detected_scan_type=interlaced"
    echo "detected_field_order=BFF"
    echo "detection_source=stream metadata"
elif [[ "$FIELD_ORDER" == "tb" || "$FIELD_ORDER" == "bt" ]]; then
    # These values say coded and displayed field order differ. Reducing either
    # to a plain TFF/BFF label would discard meaningful metadata.
    echo "detected_scan_type=interlaced"
    echo "detected_field_order=${FIELD_ORDER} (mixed coded/display field order)"
    echo "detection_source=stream metadata"
else
    FRAME_FLAGS=$(ffprobe -v error -select_streams v:0 -show_frames \
        -show_entries frame=interlaced_frame,top_field_first \
        -read_intervals '%+#50' -of csv=p=0 "$FILE" 2>/dev/null || true)
    FRAME_TOTAL=$(awk -F, 'NF >= 1 && $1 ~ /^[01]$/ {n++} END {print n+0}' <<<"$FRAME_FLAGS")
    FRAME_INTERLACED=$(awk -F, 'NF >= 1 && $1 == 1 {n++} END {print n+0}' <<<"$FRAME_FLAGS")

    if (( FRAME_TOTAL > 0 && FRAME_INTERLACED == 0 )); then
        echo "detected_scan_type=progressive"
        echo "detection_source=decoded frame flags (${FRAME_TOTAL}/${FRAME_TOTAL} progressive)"
    elif (( FRAME_TOTAL > 0 && FRAME_INTERLACED * 2 > FRAME_TOTAL )); then
        TFF_COUNT=$(awk -F, '$1 == 1 && $2 == 1 {n++} END {print n+0}' <<<"$FRAME_FLAGS")
        BFF_COUNT=$(awk -F, '$1 == 1 && $2 == 0 {n++} END {print n+0}' <<<"$FRAME_FLAGS")
        echo "detected_scan_type=interlaced"
        if (( TFF_COUNT > BFF_COUNT )); then
            echo "detected_field_order=TFF"
        elif (( BFF_COUNT > TFF_COUNT )); then
            echo "detected_field_order=BFF"
        else
            echo "detected_field_order=unknown"
        fi
        echo "detection_source=decoded frame flags (${FRAME_INTERLACED}/${FRAME_TOTAL} interlaced)"
    else
        echo "Analyzing 500 frames with idet because field metadata/frame flags are inconclusive..." >&2
        IDET_OUT=$(ffmpeg -hide_banner -v info -i "$FILE" -filter:v idet \
            -frames:v 500 -an -f null - 2>&1 || true)
        IDET_COUNTS=$(sed -nE \
            's/.*Multi frame detection: TFF:[[:space:]]*([0-9]+) BFF:[[:space:]]*([0-9]+) Progressive:[[:space:]]*([0-9]+).*/\1 \2 \3/p' \
            <<<"$IDET_OUT" | tail -n1)
        if [[ "$IDET_COUNTS" =~ ^([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
            TFF=${BASH_REMATCH[1]}
            BFF=${BASH_REMATCH[2]}
            PROG=${BASH_REMATCH[3]}
            TOTAL=$((TFF + BFF + PROG))
            INTERLACED=$((TFF + BFF))
            if (( TOTAL == 0 )); then
                echo "detected_scan_type=undetermined"
            elif (( INTERLACED * 100 < TOTAL * 15 )); then
                echo "detected_scan_type=progressive"
            elif (( INTERLACED * 100 > TOTAL * 20 )); then
                echo "detected_scan_type=interlaced"
                if (( TFF > BFF )); then
                    echo "detected_field_order=TFF"
                else
                    echo "detected_field_order=BFF"
                fi
            else
                echo "detected_scan_type=mostly progressive (weak field artifacts)"
            fi
            echo "detection_source=idet (TFF=${TFF}, BFF=${BFF}, progressive=${PROG})"
        else
            echo "detected_scan_type=undetermined"
            echo "detection_source=idet produced no usable result"
        fi
    fi
fi

# MPEG-PS (.mpg/.vob-derived DVD sources) commonly has no per-stream bit_rate
# in the header at all -- confirmed: ffprobe reports stream=bit_rate as N/A
# for such files even though a perfectly good overall figure is available at
# the container/format level (format=bit_rate). MP4/MKV muxers (the usual
# x264 case) normally populate the stream-level field directly, so this
# fallback only fires when the more specific value genuinely is not there.
if [[ "$STREAM_BIT_RATE" == "N/A" || -z "$STREAM_BIT_RATE" ]]; then
    FORMAT_BIT_RATE=$(ffprobe -v error -show_entries format=bit_rate \
        -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null)
    if [[ -n "$FORMAT_BIT_RATE" && "$FORMAT_BIT_RATE" != "N/A" ]]; then
        echo "overall_bit_rate=${FORMAT_BIT_RATE}  (container/format-level; no per-stream"
        echo "    figure available -- typical for MPEG-PS/.mpg sources, this is the"
        echo "    overall file rate including audio, not video alone)"
    fi
fi

if [[ "$FIELD_ORDER" == "unknown" || -z "$FIELD_ORDER" ]] && [[ "$CODEC_NAME" == dv* ]]; then
    echo ""
    echo "(field_order=unknown is expected for DV: the AVI/raw-DV container stores no"
    echo " field-order metadata for ffprobe to read, regardless of the true value. DV"
    echo " on NTSC is always BFF in practice -- this is a codec-level convention, not"
    echo " something this specific file's container declares.)"
fi

echo ""
if command -v mediainfo >/dev/null 2>&1; then
    echo "--- mediainfo --Full (x264 encoding settings, if embedded) ---"
    # The "Encoding settings" field is where x264 specifically embeds its
    # actual invocation (including the real CRF/CRQ value used). This is an
    # x264 convention, not a general container/codec feature -- DV, MPEG-2,
    # and most other codecs have no equivalent field at all, regardless of
    # quality or how the file was produced.
    if mediainfo --Full "$FILE" | grep -i -A1 "Encoding settings"; then
        :
    elif [[ "$CODEC_NAME" == "h264" ]]; then
        echo "(no 'Encoding settings' field found, despite an h264 stream -- the file may"
        echo " have been stream-copied/remuxed rather than encoded by x264 directly, or"
        echo " encoded by a different H.264 encoder that does not embed this string.)"
    else
        echo "(no 'Encoding settings' field -- expected: codec is '$CODEC_NAME', not x264/h264."
        echo " This codec has no equivalent self-reported settings mechanism; ffprobe's"
        echo " fields above are the most detail available for this file.)"
    fi
else
    echo "--- mediainfo not installed — skipping encoder-settings check ---"
    echo "    Install with: sudo apt install mediainfo"
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
