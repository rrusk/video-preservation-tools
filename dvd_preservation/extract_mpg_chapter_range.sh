#!/usr/bin/env bash
# Script Name: extract_mpg_chapter_range.sh
# Description: Extract an inclusive reviewed chapter range from a DVD-derived
#              MPEG program stream, preserving MPEG-2/AC-3 wherever possible.

{
main() {
set -euo pipefail

VERSION="1.0.0"
program="${0##*/}"

usage() {
    cat <<'EOF'
Usage:
  extract_mpg_chapter_range.sh [OPTIONS] --from CHAPTER --to CHAPTER INPUT.mpg

Description:
  Extract an inclusive range from INPUT's reviewed
  <stem>.annotations/chapters_raw.tsv. The MPG is normalized and trimmed by
  dvd_trim.sh: the start is losslessly GOP-rounded and the selected final frame
  is retained by re-encoding only the short tail from its preceding keyframe.

  Chapter times are player-relative. They are translated to the MPEG stream's
  absolute PTS before trimming. Retained sidecar chapters are rebased for the
  output, and an extraction record preserves requested and actual boundaries.

Arguments:
  INPUT.mpg               Reviewed DVD-derived MPEG program stream.

Options:
      --from CHAPTER      First chapter, by 1-based number or title match.
      --to CHAPTER        Last chapter, inclusive. Defaults to --from.
      --start-policy P    containing (default), previous, or next GOP.
  -o, --output FILE       Output MPG path. Default derives from source/title.
      --output-dir DIR    Directory for the derived output (default: current).
      --skip-decode-check Skip dvd_trim's full output decode check.
      --dry-run           Resolve chapters and print exact trim times only.
  -f, --force             Replace an existing output and annotations directory.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

Examples:
  extract_mpg_chapter_range.sh --from 4 --to 4 tape.mpg
  extract_mpg_chapter_range.sh --from 'Picnic' --to 'Picnic' tape.mpg
  extract_mpg_chapter_range.sh --from 4 --to 6 --start-policy previous tape.mpg

Dependencies:
  dvd_trim.sh, ffprobe, python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "$program" >&2
    exit 2
}
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log() { printf '[INFO] %s\n' "$*"; }

from_spec=""
to_spec=""
start_policy="containing"
output=""
output_dir="."
dry_run=false
force=false
decode_check=true
input=""

while (( $# > 0 )); do
    case "$1" in
        --from) (( $# >= 2 )) || usage_error "--from requires a chapter"; from_spec="$2"; shift 2 ;;
        --from=*) from_spec="${1#*=}"; shift ;;
        --to) (( $# >= 2 )) || usage_error "--to requires a chapter"; to_spec="$2"; shift 2 ;;
        --to=*) to_spec="${1#*=}"; shift ;;
        --start-policy) (( $# >= 2 )) || usage_error "--start-policy requires a value"; start_policy="$2"; shift 2 ;;
        --start-policy=*) start_policy="${1#*=}"; shift ;;
        -o|--output) (( $# >= 2 )) || usage_error "$1 requires a file"; output="$2"; shift 2 ;;
        --output=*) output="${1#*=}"; shift ;;
        --output-dir) (( $# >= 2 )) || usage_error "--output-dir requires a directory"; output_dir="$2"; shift 2 ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --skip-decode-check) decode_check=false; shift ;;
        --dry-run) dry_run=true; shift ;;
        -f|--force) force=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "$program" "$VERSION"; exit 0 ;;
        --) shift; (( $# == 1 )) || usage_error "exactly one INPUT is required"; input="$1"; shift ;;
        -*) usage_error "Unknown option: $1" ;;
        *) [[ -z "$input" ]] || usage_error "unexpected argument: $1"; input="$1"; shift ;;
    esac
done

[[ -n "$from_spec" ]] || usage_error "--from is required"
[[ -n "$to_spec" ]] || to_spec="$from_spec"
[[ -n "$input" ]] || usage_error "INPUT.mpg is required"
[[ -f "$input" ]] || die "input not found: $input"
case "${input##*.}" in mpg|MPG|mpeg|MPEG|vob|VOB) ;; *) usage_error "INPUT must be an MPG, MPEG, or VOB file" ;; esac
case "$start_policy" in containing|previous|next) ;; *) usage_error "--start-policy must be containing, previous, or next" ;; esac

for dep in ffprobe python3 realpath; do
    command -v "$dep" >/dev/null 2>&1 || die "$dep not found"
done
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dvd_trim="${script_dir}/dvd_trim.sh"
[[ -x "$dvd_trim" ]] || die "dvd_trim.sh not found beside this script"

input_abs="$(realpath -- "$input")"
input_dir="$(dirname -- "$input_abs")"
input_base="$(basename -- "$input_abs")"
input_stem="${input_base%.*}"
annotations="${input_dir}/${input_stem}.annotations"
chapters_raw="${annotations}/chapters_raw.tsv"
[[ -f "$chapters_raw" ]] || die "reviewed chapters not found: $chapters_raw"
seed_record="${annotations}/chapter_seed_record.json"
if [[ -f "$seed_record" ]]; then
    seed_status=$(python3 - "$seed_record" <<'PY'
import json, sys
try:
    print(str(json.load(open(sys.argv[1], encoding="utf-8")).get("review_status", "")).upper())
except (OSError, ValueError, TypeError):
    print("")
PY
)
    if [[ "$seed_status" == "UNREVIEWED" ]]; then
        printf '[WARN] MPG chapters are seeded but marked UNREVIEWED: %s\n' "$seed_record" >&2
        printf '[WARN] Review and correct chapter placement before creating a deliverable.\n' >&2
    fi
fi

work_dir="$(mktemp -d)" || die "could not create a working directory"
cleanup() {
    local exit_status=$?
    rm -rf -- "$work_dir"
    trap - EXIT
    exit "$exit_status"
}
trap cleanup EXIT
plan="$work_dir/plan.tsv"
selected="$work_dir/selected.tsv"

python3 - "$chapters_raw" "$from_spec" "$to_spec" "$plan" "$selected" <<'PY'
import sys

source, from_spec, to_spec, plan, selected = sys.argv[1:]
rows = []
with open(source, encoding="utf-8") as handle:
    header = next(handle, "")
    if not header.startswith("dv_secs"):
        raise SystemExit("[ERROR] chapters_raw.tsv has no dv_secs header")
    for line in handle:
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 3:
            rows.append((float(parts[0]), parts[2]))
if not rows:
    raise SystemExit("[ERROR] chapter table is empty")
if any(rows[index][0] <= rows[index - 1][0] for index in range(1, len(rows))):
    raise SystemExit("[ERROR] chapter times must be strictly increasing in file order")

def resolve(spec, role):
    if spec.isdigit():
        number = int(spec)
        if not 1 <= number <= len(rows):
            raise SystemExit(f"[ERROR] {role} chapter {number} is outside 1-{len(rows)}")
        return number - 1
    needle = spec.casefold().strip()
    exact = [i for i, (_, title) in enumerate(rows) if title.casefold().strip() == needle]
    matches = exact or [i for i, (_, title) in enumerate(rows) if needle in title.casefold()]
    if not matches:
        raise SystemExit(f"[ERROR] no chapter title matches {role}: {spec!r}")
    if len(matches) > 1:
        details = ", ".join(f"{i+1}:{rows[i][1]}" for i in matches)
        raise SystemExit(f"[ERROR] ambiguous {role} {spec!r}; matches {details}")
    return matches[0]

first = resolve(from_spec, "--from")
last = resolve(to_spec, "--to")
if last < first:
    raise SystemExit("[ERROR] --to precedes --from")
start = rows[first][0]
to_eof = last == len(rows) - 1
end = rows[last + 1][0] if not to_eof else -1.0
with open(plan, "w", encoding="utf-8") as handle:
    handle.write(f"{first+1}\t{last+1}\t{start:.6f}\t{end:.6f}\t{int(to_eof)}\t{rows[first][1]}\t{rows[last][1]}\n")
with open(selected, "w", encoding="utf-8") as handle:
    for seconds, title in rows[first:last+1]:
        handle.write(f"{seconds:.6f}\t{title}\n")
PY

IFS=$'\t' read -r from_number to_number relative_start relative_end to_eof from_title to_title <"$plan"
video_start=$(ffprobe -v error -select_streams v:0 -show_entries stream=start_time \
    -of default=nw=1:nk=1 -- "$input_abs" | head -1)
[[ "$video_start" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || die "could not determine MPG video stream start_time"
format_start=$(ffprobe -v error -show_entries format=start_time \
    -of default=nw=1:nk=1 -- "$input_abs" | head -1)
[[ "$format_start" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || die "could not determine MPG container start_time"
frame_rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate \
    -of default=nw=1:nk=1 -- "$input_abs" | head -1)
[[ "$frame_rate" =~ ^[0-9]+/[1-9][0-9]*$ ]] || die "could not determine MPG video frame rate"
frame_duration=$(awk -F/ -v rate="$frame_rate" \
    'BEGIN {split(rate,a,"/"); printf "%.9f", a[2]/a[1]}')
# Player-relative chapter marks count from the container's format start: that
# is mpv's time-pos zero, against which the marks were reviewed, and ffmpeg's
# -ss origin. In a DVD recorder's MPEG-PS the first video frame comes some
# tenths of a second later (the audio opens first), so a mark translated from
# the video stream start would name a frame that many frames late. A mark
# that lands at or before the first video frame -- the reviewed zero, or one
# inside the audio-only lead-in -- takes dvd_trim.sh's documented --start 0
# alias, which resolves to the first real video PTS; the raw container start
# itself precedes the picture and would be refused.
raw_start=$(awk -v t="$relative_start" -v s="$format_start" -v v="$video_start" \
    'BEGIN { p=t+s; if (p <= v) printf "0.000000"; else printf "%.6f", p }')
raw_end=""
relative_last_frame=""
if (( ! to_eof )); then
    # Chapter marks identify the first frame of a chapter. dvd_trim.sh --end
    # is inclusive, so pass the preceding CFR frame rather than retaining the
    # first frame of the omitted next chapter.
    relative_last_frame=$(awk -v t="$relative_end" -v d="$frame_duration" \
        'BEGIN {printf "%.6f", t-d}')
    raw_end=$(awk -v t="$relative_last_frame" -v s="$format_start" \
        'BEGIN {printf "%.6f", t+s}')
    awk -v e="$raw_end" -v v="$video_start" 'BEGIN { exit !(e >= v) }' \
        || die "the selected range ends before the first video frame (raw PTS ${raw_end}s, first frame ${video_start}s)"
fi

slug=$(python3 - "$from_title" "$to_title" "$from_number" "$to_number" <<'PY'
import re, sys
first, last, fn, ln = sys.argv[1:]
def clean(value, fallback):
    return (re.sub(r"[^0-9A-Za-z]+", "_", value).strip("_")[:48] or fallback)
parts=[clean(first, "chapter"+fn)]
if fn != ln: parts += ["to", clean(last, "chapter"+ln)]
print("_".join(parts))
PY
)
if [[ -z "$output" ]]; then
    output="${output_dir%/}/${input_stem}_${slug}.mpg"
fi
output_parent="$(dirname -- "$output")"
[[ -d "$output_parent" ]] || die "output directory does not exist: $output_parent"
output_abs="$(realpath -m -- "$output")"
[[ "$output_abs" != "$input_abs" ]] || die "output would overwrite the input"
output_annotations="${output_abs%.*}.annotations"
if [[ -e "$output_abs" || -e "$output_annotations" ]]; then
    $force || die "output or annotations already exist (use --force): $output_abs"
fi

log "Source:       $input_abs"
log "Chapters:     ${from_number}-${to_number} (${from_title} -> ${to_title})"
log "MPG timeline: ${relative_start}s -> $([[ -n "$raw_end" ]] && echo "${relative_last_frame}s inclusive (next chapter begins ${relative_end}s)" || echo EOF)"
log "Raw PTS:      ${raw_start}s -> $([[ -n "$raw_end" ]] && echo "${raw_end}s" || echo EOF)"
log "Start policy: ${start_policy} GOP"
log "Output:       $output_abs"
$dry_run && { log "Dry run: nothing was written."; exit 0; }

# A symlink avoids copying a multi-gigabyte source merely to control where
# dvd_trim.sh writes its staged output and annotations.
old_work_dir="$work_dir"
old_selected="$selected"
stage_root="$(mktemp -d "${output_parent}/.extract_mpg_chapters.XXXXXX")"
# Repoint the existing EXIT trap immediately, so even a failed copy cannot
# leak the output-directory staging tree.
work_dir="$stage_root"
selected="$work_dir/selected.tsv"
cp -- "$old_selected" "$selected"
rm -rf -- "$old_work_dir"
stage_input="$work_dir/source.mpg"
ln -s -- "$input_abs" "$stage_input"
trim_args=( --start "$raw_start" --no-save-trimmed )
[[ -n "$raw_end" ]] && trim_args+=( --end "$raw_end" )
case "$start_policy" in
    previous) trim_args+=( --start-previous-gop ) ;;
    next) trim_args+=( --start-next-gop ) ;;
esac
$decode_check || trim_args+=( --skip-decode-check )

"$dvd_trim" "${trim_args[@]}" "$stage_input"
stage_output="$work_dir/source_trimmed.mpg"
stage_record="$work_dir/source_trimmed.annotations/trim_record.json"
[[ -s "$stage_output" && -s "$stage_record" ]] || die "dvd_trim.sh did not produce its verified output and record"

stage_annotations="$work_dir/published.annotations"
mkdir -p -- "$stage_annotations"

python3 - "$selected" "$stage_record" "$input_abs" "$output_abs" \
    "$stage_annotations" "$video_start" "$format_start" "$relative_start" "$relative_last_frame" \
    "$relative_end" \
    "$from_number" "$to_number" <<'PY'
import datetime, json, os, sys

(selected, trim_record_path, source, output, annotations, input_start, input_format_start,
 requested_start, requested_end, exclusive_end, first_number, last_number) = sys.argv[1:]
with open(trim_record_path, encoding="utf-8") as handle:
    trim = json.load(handle)
input_start = float(input_start)
# dvd_trim.sh keeps absolute timestamps and dvd_audio_timing.py keeps the
# source's audio/video start offset, so the output's container start sits the
# same distance before its first frame as the source's does. A mark therefore
# moves by exactly the distance the first frame moved: the trim's actual start
# measured from the source's video start.
actual_relative_start = float(trim["actual_start_secs"]) - input_start
rows=[]
with open(selected, encoding="utf-8") as handle:
    for line in handle:
        seconds, title = line.rstrip("\n").split("\t", 1)
        rows.append((float(seconds), title))
rebased=[(max(0.0, seconds-actual_relative_start), title) for seconds,title in rows]
rebased[0]=(0.0, rebased[0][1])

def hms(value):
    return "%02d:%02d:%06.3f" % (value//3600, value//60%60, value%60)

raw_path=os.path.join(annotations, "chapters_raw.tsv")
txt_path=os.path.join(annotations, "chapters.txt")
with open(raw_path, "w", encoding="utf-8") as raw, open(txt_path, "w", encoding="utf-8") as txt:
    raw.write("dv_secs\ttc\ttitle\n")
    for number,(seconds,title) in enumerate(rebased,1):
        raw.write(f"{seconds:.6f}\t{hms(seconds)}\t{title}\n")
        txt.write(f"CHAPTER{number:02d}={hms(seconds)}\nCHAPTER{number:02d}NAME={title}\n")

trim["source_file"] = os.path.abspath(source)
trim["original_size_bytes"] = os.path.getsize(source)
with open(os.path.join(annotations, "trim_record.json"), "w", encoding="utf-8") as handle:
    json.dump(trim, handle, indent=2); handle.write("\n")
record={
    "source_file": os.path.abspath(source), "output_file": os.path.abspath(output),
    "chapter_time_origin": "format_start_time",
    "format_start_time": float(input_format_start),
    "video_stream_start_time": input_start,
    "first_chapter_number": int(first_number), "last_chapter_number": int(last_number),
    "chapter_titles": [title for _,title in rows],
    "requested_start_secs": float(requested_start),
    "selected_last_frame_secs": None if requested_end == "" else float(requested_end),
    "range_end_exclusive_secs": None if float(exclusive_end) < 0 else float(exclusive_end),
    "actual_start_secs": actual_relative_start,
    "start_policy": trim.get("start_policy"),
    "frame_exact_end": trim.get("frame_exact_end"),
    "extracted_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
}
with open(os.path.join(annotations, "extract_record.json"), "w", encoding="utf-8") as handle:
    json.dump(record, handle, indent=2, ensure_ascii=False); handle.write("\n")
PY
chmod 0644 -- "$stage_annotations"/* "$stage_output"

# Publish only after media, sidecars, and provenance have all been built. The
# MPG moves last, so a final-looking media file never appears without records.
$force && rm -f -- "$output_abs"
mkdir -p -- "$output_annotations"
for sidecar in "$stage_annotations"/*; do
    mv -f -- "$sidecar" "$output_annotations/"
done
rmdir -- "$stage_annotations"
mv -- "$stage_output" "$output_abs"

log "Wrote:  $output_abs"
log "Chapters and records: $output_annotations"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
