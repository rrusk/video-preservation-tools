#!/usr/bin/env bash
# Build one contact sheet per recording day from a Sony AVCHD tree, so the days
# can be identified by eye and described in Sony_Day_Inventory.txt.
#
# Frames are decoded from the .MTS clips themselves rather than from the
# thumbnails cached in AVF_INFO/AVIN0001.INT. That store holds 481 images for
# 477 clips plus 7 stills, so its image-to-clip mapping cannot be confirmed;
# decoding each clip guarantees every tile is the clip its label names.

{
main() {
set -euo pipefail

VERSION="1.0.0"

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }

usage() { cat <<'EOF'
Usage: sony_day_contact_sheets.sh --stream-dir DIR [OPTIONS]

Options:
  --stream-dir DIR      Required. AVCHD STREAM directory holding the .MTS clips.
  --output-dir DIR      Where the per-day sheets are written
                        (default: the run's artifacts/ under
                        $PRESERVATION_ROOT/non-ai).
                        $PRESERVATION_ROOT is the VIDEO_PRESERVATION_ROOT
                        environment variable, or $HOME/VideoPreservation when
                        it is not set.
  --only DAY            Rebuild a single day (YYYYMMDD).
  --frames-per-clip N   Frames sampled from each clip (default: 1).
  --tile-width PX       Width of each tile (default: 320).
  --columns N           Tiles per row (default: 6).
  --force               Overwrite sheets that already exist.
  -h, --help            Show this help.
  -V, --version         Show the version and exit.

Each tile is labelled with its clip number and recording time, so a tile can be
traced straight back to a file. Sheets are named YYYYMMDD.jpg.
EOF
}

# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
ORIGINAL_ARGS=("$@")
STREAM_DIR=""   # required: where the clips are cannot be guessed
OUTPUT_DIR=""   # default: the run's artifacts/, resolved after parsing
ONLY=""
FRAMES=1
TILE_W=320
COLUMNS=6
FORCE=0

while (( $# )); do
    case $1 in
        --stream-dir|--output-dir|--only|--frames-per-clip|--tile-width|--columns)
            (( $# >= 2 )) || die "$1 requires a value"
            case $1 in
                --stream-dir) STREAM_DIR=$2;; --output-dir) OUTPUT_DIR=$2;;
                --only) ONLY=$2;; --frames-per-clip) FRAMES=$2;;
                --tile-width) TILE_W=$2;; --columns) COLUMNS=$2;;
            esac; shift 2;;
        --force) FORCE=1; shift;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0;;
        *) usage_error "unknown option: $1";;
    esac
done

[[ -n $STREAM_DIR ]] || usage_error "--stream-dir DIR is required"
[[ -d $STREAM_DIR ]] || die "stream directory not found: $STREAM_DIR"
[[ $FRAMES =~ ^[1-9][0-9]*$ ]] || die "--frames-per-clip must be a positive integer"
[[ $TILE_W =~ ^[1-9][0-9]*$ ]] || die "--tile-width must be a positive integer"
[[ $COLUMNS =~ ^[1-9][0-9]*$ ]] || die "--columns must be a positive integer"
[[ -z $ONLY || $ONLY =~ ^[0-9]{8}$ ]] || die "--only must be YYYYMMDD"
for t in exiftool ffmpeg ffprobe montage convert; do
    command -v "$t" >/dev/null || die "required tool not found: $t"
done

# Contact sheets are a run's artifacts: images rather than video, kept beside
# the manifest that says which stream directory they were built from, so the
# set can be copied and understood on its own.
RUN_DIR="$(run_root "$PRESERVATION_ROOT")/$(run_make_id contact-sheets)"
run_create "$RUN_DIR" >/dev/null || die "could not create run"
run_manifest_init "$RUN_DIR" index "${0##*/}" "$PRESERVATION_ROOT" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$STREAM_DIR")" || exit 1
run_begin_log "$RUN_DIR" || exit 1
[[ -n $OUTPUT_DIR ]] || OUTPUT_DIR=$(run_artifacts_dir "$RUN_DIR")
run_record_artifact "$RUN_DIR" "$OUTPUT_DIR" || exit 1
mkdir -p "$RUN_DIR/work"
mkdir -p "$OUTPUT_DIR"
WORK_DIR=$(mktemp -d "$RUN_DIR/work/sony-sheets.XXXXXX")
trap 'rm -rf -- "$WORK_DIR"; rmdir "$RUN_DIR/work" 2>/dev/null || true' EXIT

# Day, clip and start time come from the timestamp embedded in each stream.
# Filesystem mtimes are 7 hours out on this material and put 16 clips on the
# wrong day, so they must not be used here either.
printf 'Reading embedded recording timestamps...\n'
exiftool -q -m -T -FileName -DateTimeOriginal -Duration# "$STREAM_DIR"/*.MTS 2>/dev/null \
    | awk -F'\t' '$2 != "" && $2 != "-" {
        day = substr($2,1,4) substr($2,6,2) substr($2,9,2)
        print day "\t" $1 "\t" substr($2,12,8) "\t" $3
    }' | sort > "$WORK_DIR/clips.tsv"

total=$(wc -l < "$WORK_DIR/clips.tsv")
(( total )) || die "no clips with an embedded timestamp found in $STREAM_DIR"
mapfile -t DAYS < <(cut -f1 "$WORK_DIR/clips.tsv" | sort -u)
printf 'Found %d clips across %d day(s).\n' "$total" "${#DAYS[@]}"

built=0
skipped=0
for day in "${DAYS[@]}"; do
    [[ -z $ONLY || $day == "$ONLY" ]] || continue
    sheet=$OUTPUT_DIR/$day.jpg
    if [[ -e $sheet && $FORCE -eq 0 ]]; then
        printf '  %s  exists, skipping (use --force)\n' "$day"
        skipped=$((skipped + 1))
        continue
    fi

    tile_dir=$WORK_DIR/$day; rm -rf "$tile_dir"; mkdir -p "$tile_dir"
    ARGS=()
    n_clips=0
    # Retain fractional seconds until after the day total is calculated.
    # Truncating every clip first can understate a many-clip day by seconds.
    day_millis=0
    while IFS=$'\t' read -r d name start dur; do
        [[ $d == "$day" ]] || continue
        n_clips=$((n_clips + 1))
        stem=${name%.*}
        secs=${dur%%.*}; [[ $secs =~ ^[0-9]+$ ]] || secs=0
        millis=$(awk -v duration="$dur" 'BEGIN {
            if (duration ~ /^[0-9]+([.][0-9]+)?$/) printf "%.0f", duration * 1000
            else print 0
        }')
        day_millis=$((day_millis + millis))
        for ((i = 0; i < FRAMES; i++)); do
            # Sample inside the clip, never at 0 (AVCHD clips often open on a
            # part-black frame) and never past the end of a very short clip.
            pos=$(( secs * (i * 2 + 1) / (FRAMES * 2) ))
            (( pos < 1 )) && pos=0
            (( secs > 2 && pos < 1 )) && pos=1
            out=$tile_dir/$(printf '%s_%02d' "$stem" "$i").jpg
            # 1080i source: deinterlace before scaling or every tile combs.
            # -nostdin is essential: this loop is fed by `read` from clips.tsv,
            # and ffmpeg would otherwise consume the remaining rows as its own
            # stdin, silently dropping clips from the sheet.
            ffmpeg -nostdin -v error -y -ss "$pos" -i "$STREAM_DIR/$name" -frames:v 1 \
                -vf "yadif=0:0:0,scale=${TILE_W}:-1" -q:v 4 "$out" 2>/dev/null \
                || ffmpeg -nostdin -v error -y -i "$STREAM_DIR/$name" -frames:v 1 \
                    -vf "yadif=0:0:0,scale=${TILE_W}:-1" -q:v 4 "$out" 2>/dev/null || true
            [[ -s $out ]] || continue
            if (( FRAMES > 1 )); then
                ARGS+=(-label "${stem}  ${start}  +${pos}s")
            else
                ARGS+=(-label "${stem}  ${start}")
            fi
            ARGS+=("$out")
        done
    done < "$WORK_DIR/clips.tsv"

    if (( ${#ARGS[@]} == 0 )); then
        printf '  %s  no frames decoded, skipped\n' "$day"
        continue
    fi

    day_secs=$((day_millis / 1000))
    h=$((day_secs / 3600)); m=$(((day_secs % 3600) / 60)); s=$((day_secs % 60))
    noun=clips; (( n_clips == 1 )) && noun=clip
    title=$(printf '%s   %d %s   %d:%02d:%02d' "$day" "$n_clips" "$noun" "$h" "$m" "$s")
    # Narrow the grid for a short day, or montage pads the canvas out to the
    # full column count and a one-clip day becomes a mostly empty sheet.
    n_tiles=$(( ${#ARGS[@]} / 2 ))
    cols=$COLUMNS
    (( n_tiles < cols )) && cols=$n_tiles
    montage "${ARGS[@]}" \
        -tile "${cols}x" -geometry '+4+4' \
        -background '#1c1c1c' -fill '#e8e8e8' -pointsize 13 \
        -bordercolor '#4a4a4a' -border 1 \
        "$WORK_DIR/grid.jpg"
    # Caption the sheet so a printed or detached copy still identifies its day.
    convert "$WORK_DIR/grid.jpg" \
        -background '#1c1c1c' -fill '#ffffff' -pointsize 22 \
        label:"$title" +swap -gravity center -append \
        -quality 88 "$sheet"
    printf '  %s  %d clips -> %s\n' "$day" "$n_clips" "$sheet"
    built=$((built + 1))
done

printf '\n%d sheet(s) built' "$built"
(( skipped )) && printf ', %d already present' "$skipped"
if [[ -n $RUN_DIR ]]; then
    run_manifest_finish "$RUN_DIR" || printf '[WARN] could not finalise run manifest\n' >&2
    printf '\nRun:    %s\n' "$RUN_DIR"
fi
printf '\nSheets: %s\n' "$OUTPUT_DIR"
printf 'Describe each day in Sony_Day_Inventory.txt; sheet names match its first column.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
