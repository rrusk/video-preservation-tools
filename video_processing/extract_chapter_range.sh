#!/usr/bin/env bash
# ==============================================================================
# Script Name: extract_chapter_range.sh
# Description: Extract the span covering a range of chapters from a chaptered
#              MP4 and write it as a standalone MP4 that keeps those chapters,
#              renumbered and rebased to the new start.
#
#              Written for the two-hour Hi8 distribution MP4s, where a tape
#              spans many months and only a few chapters interest any one
#              relative. Chapters are the unit of selection precisely because
#              they are already the editorial description of the tape: naming
#              the range by chapter title needs no timestamps and no second
#              pass over the video to find them.
#
# Cut policy
# ----------
# The extract is a pure stream copy: no re-encode, no generation loss, and a
# two-hour source yields a segment in seconds rather than in an hour of x264.
#
# A stream copy can only begin on a keyframe, so the start is snapped FORWARD:
# the first keyframe no earlier than half a video frame before the mark is
# selected. A keyframe inside that half-frame tolerance is the keyframe of the
# frame the mark falls within, so it is treated as being at the mark; anything
# earlier is passed over for the next one.
#
# Which way the interval between keyframe and mark goes depends on which of
# those two cases applies. A keyframe after the mark discards the material
# between them; one inside the tolerance, and so slightly before, includes it.
# That included span is always less than one frame.
#
# The tolerance is what makes the tool usable on the daily distribution
# encodes, whose forced keyframes land within a millisecond either side of a
# mark. Demanding a keyframe strictly at or after the mark would reject one
# sitting 0.3 ms early and jump a whole GOP forward instead -- trading a
# fraction of one frame for several seconds of the recipient's material.
#
# So no WHOLE frame of the preceding chapter is carried in; at most part of
# the frame containing the mark is.
#
# How much that costs depends on the mark, not on the tape, and the two cases
# differ by more than an order of magnitude:
#
#   at a scene change      ~0.035 s (two frames). x264's scenecut detector
#                          places a keyframe at the same discontinuity the
#                          chapter marks, so the two nearly coincide.
#   inside a continuous
#   take                   ~2 s. A chapter that labels a new activity, song or
#                          participant within one shot has no discontinuity for
#                          the encoder to have keyed on, so the next keyframe is
#                          wherever keyint happened to put it.
#
# Extraction boundaries are normally the first kind: material cut for someone
# else almost always begins where unrelated footage ends and theirs starts.
# So the usual cost is two frames, not two seconds.
#
# Measured over one Hi8 tape's 29 marks: 9 at scene changes, median snap
# 0.035 s; 20 within continuous takes, median 1.977 s.
#
# The daily distribution encoders are a separate case again: both
# create_daily_dv_distribution.sh and create_daily_avchd_distribution.sh pass
# -force_key_frames built from the chapter table, so 78% of their marks sit
# exactly on a keyframe and snap to zero. The remaining 22% miss by a median
# 2.4 s, x264 having declined a forced keyframe where one already sat within
# its lookahead. This tool needs to know none of that: it measures the actual
# snap for the file in hand and reports it.
#
# Snapping BACKWARD is the default's opposite error and is offered as
# --snap back: equally lossless, but it prepends up to a full GOP of the
# PREVIOUS chapter -- exactly the unrelated material the recipient was not
# meant to see, which is usually worse here than losing two frames of theirs.
#
# --snap-warn defaults to 1 second, deliberately calibrated for cut-aligned
# extraction rather than chosen as a round number. A scene-change mark snaps
# about two frames, so the warning stays silent on the normal case; a mark
# inside a continuous take snaps a second or two and trips it, which is the
# right moment to ask whether that boundary was meant as a cut at all.
#
# It is not silent on the exception. A scene change can fall just after a
# keyframe the encoder had already placed, leaving the next one a full GOP
# away: one mark in the measured tape sat at a genuine scene cut and still
# snapped 3.8 s. That is precisely what the warning is for, and why the
# threshold is not lowered until it never fires. When it does fire, the
# alternatives are --snap back or selecting the preceding chapter.
#
# The end is packet-accurate rather than frame-exact: ffmpeg stops copying at
# the first packet whose decode timestamp reaches the end of the last selected
# chapter, so B-frame reordering can drop the final frame or two. Those frames
# sit at the boundary with the chapter that was deliberately excluded, so the
# loss is inaudible and invisible in practice, and it is the price of not
# re-encoding the tail.
#
# Audio is weaker than video at both ends, and cannot be made stronger by a
# stream copy. AAC packets carry their own timestamps and do not align with
# video keyframes, so a packet starting slightly before the selected keyframe
# can be carried in, and the final packet can straddle the next chapter's
# start. Measured on a synthetic case, audio began about 10 ms before the first
# video frame. "Contains nothing from the preceding chapter" is therefore true
# of the pictures and only approximately true of the sound. Where the point of
# the cut is to exclude unrelated or private material, check the result by ear:
# exact audiovisual boundaries need the boundary packets re-encoded.
#
# Containers and the start check
# ------------------------------
# Only MP4 input is cut. ffmpeg 4.4 moves an input seek back by 3/23 s in any
# container that does not seek by presentation time (Matroska, MPEG program and
# transport streams) whenever the video has reordered frames, so a copy asked
# to start on a keyframe starts on the one before it, carrying up to a GOP of
# the preceding chapter (222 frames on a real Digital8 MKV). The container is
# read from the file, never from its name; --list still reads anything.
#
# The MP4 demuxer selects the last keyframe at or before the time it is given,
# but it finds it on the decode timeline, converting the presentation time it
# was given with one offset for the whole stream. Where timestamps are rounded
# to the millisecond, as in an MP4 remuxed from Matroska, a keyframe's own
# offset can fall short of that stream offset (33 ms against 33.375 ms in a
# real remux), and asking for the keyframe's exact time selects the keyframe
# before it. The copy is therefore asked to start half a frame after the chosen
# keyframe: far enough to absorb that rounding, never far enough to reach the
# next keyframe. The end is unchanged: the copy still stops at the planned end.
#
# Nothing is written until the result is checked by content; rebased output
# timestamps cannot show where a copy began, since one that began a GOP early
# still starts at 0 and on a keyframe. One packet is not enough either:
# identical pictures (black, a title card) encode to identical keyframes. So
# the output's leading video packets, up to 2000, are compared in decode order
# with the source's, from every keyframe within 300 s of the chosen one that
# carries the same first packet. The run must match at exactly one place, and
# that place must be the chosen keyframe: a match elsewhere is refused naming
# where the copy began, and matches at several places are refused because the
# start cannot be established. The record's start is that one place's time,
# with the number of packets compared. The length must match the plan within 0.25 s:
# the end is packet-accurate (B-frame reordering can drop the last frame or
# two), the last audio packet can run past the last picture, and the container
# rounds; the 11 AI extracts of one collection ran 0.04 to 0.10 s over plan.
# The length check alone could not catch a wrong start, since a GOP can be as
# short as two frames; the packet check does.
#
# Chapters
# --------
# An MP4 chapter track is a real track: ffprobe reports it as a bin_data
# stream, and copying it would carry the SOURCE timeline into a file that no
# longer starts there. The extract is therefore muxed with no chapters at all,
# and the retained chapters are written afterwards with MP4Box, rebased so the
# first one starts at 0. The first retained chapter is placed at 0 in both
# snap directions: it names the material the segment opens with, whichever
# side of the mark the copy actually began. ffmpeg's own chapter writing is not used, for the
# reason recorded in chapters/libexec/apply.sh: MP4Box is the one that has
# proven to produce chapters these players actually read.
#
# Timestamps are checked against chapters/libexec/chapter_bounds.py, the same
# shared rule every other chapter writer in this repository uses, so a chapter
# can never be written at or past the end of the segment.
#
# Usage:
#   extract_chapter_range.sh --list INPUT
#   extract_chapter_range.sh [OPTIONS] --from CHAPTER --to CHAPTER INPUT
#
# Exit codes:
#   0  — segment written, or a plan/list printed
#   1  — processing failure
#   2  — command-line or environment error
# ==============================================================================

VERSION="1.0.0"

{
main() {
set -euo pipefail

local program="${0##*/}"

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARNING] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "$program" >&2
    exit 2
}

usage() {
    cat <<EOF
Usage:
  ${program} --list INPUT
  ${program} [OPTIONS] --from CHAPTER --to CHAPTER INPUT
  ${program} [OPTIONS] --range FROM TO [--range FROM TO ...] INPUT

Description:
  Extract the span covering a range of chapters from a chaptered MP4 and write
  it as a standalone MP4 that keeps those chapters, rebased to the new start.
  The video and audio are stream-copied, so the extract is quick and lossless.

  Plan with --dry-run and --max-snap before extracting, and check the first and
  last seconds by sight and sound before passing the result on: the video
  boundaries are frame-accurate, the audio boundaries only approximate.

  Only MP4 is read and written: in other containers ffmpeg's stream-copy seek
  can start a whole GOP early. Every extract is checked before it is written:
  its leading video packets must occur in the source exactly once, starting at
  the keyframe chosen, and its length must match the plan within 0.25 s.

  A stream copy can only begin on a keyframe, so the start is snapped to one.
  By default it snaps forward, usually discarding whatever lies between the
  mark and that keyframe; a keyframe within half a frame before the mark is
  the frame the mark falls within, and is kept instead. At a scene change --
  the usual extraction boundary -- the distance is about two frames, because
  the encoder keyed on the same discontinuity. For a mark inside a continuous
  take it is a second or two. --snap back makes the opposite trade, keeping
  all of the first chapter but prepending the tail of the one before it.
  Either way the distance is reported.

Arguments:
  INPUT                   Chaptered MP4 to extract from. Other containers are
                          refused (--list reads any); remux one to MP4 first,
                          e.g. ffmpeg -i IN.mkv -map 0:v -map 0:a -c copy IN.mp4,
                          then keep its pixel aspect with the fix_sar.py beside
                          this script: fix_sar.py --source=IN.mkv IN.mp4

Options:
  -l, --list              List the chapters of INPUT and exit.
      --from CHAPTER      First chapter to keep. A 1-based chapter number, or
                          text matching one chapter title (case-insensitive;
                          a whole title wins over a partial match).
                          Default: the first chapter.
      --to CHAPTER        Last chapter to keep, inclusive. Same forms as
                          --from. Default: the last chapter.
      --range FROM TO     Keep one inclusive range. Repeat to combine
                          discontinuous ranges while omitting chapters between
                          them. Cannot be combined with --from or --to.
  -o, --output FILE       Write to FILE instead of a name derived from the
                          source stem and the chapter titles. FILE must end
                          in .mp4: the extract is always an MP4.
      --output-dir DIR    Directory for the derived name (default: the current
                          directory). Ignored when --output is given.
      --snap DIRECTION    forward (default) starts at the first keyframe no
                          earlier than half a video frame before the mark,
                          usually discarding the start of the first chapter;
                          a keyframe inside that tolerance is the frame the
                          mark falls within and is kept. back starts at the
                          last keyframe at or before the mark, prepending the
                          tail of the previous chapter instead.
      --snap-warn SECONDS Warn when the snap moves the start by more than
                          SECONDS (default: 1). Calibrated for cut-aligned
                          extraction: silent at a scene change, which snaps
                          about two frames, and loud for a mark inside a
                          continuous take.
      --max-snap SECONDS  Refuse the extract when the snap would move the
                          start by more than SECONDS. Unset by default.
      --dry-run           Report the plan, including the snap, and write
                          nothing.
  -f, --force             Replace an existing output file.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

Examples:
  See what a tape contains:
    ${program} --list tape.mp4

  One chapter, by name:
    ${program} --from 'First Dance' --to 'First Dance' tape.mp4

  A run of chapters, into a named file:
    ${program} --from 'Opening Song' --to Finale -o for-grandma.mp4 tape.mp4

  Everything from a chapter to the end of the tape:
    ${program} --from 12 --output-dir ~/Distribution tape.mp4

  Combine discontinuous ranges, omitting chapters 5 and 8:
    ${program} --range 4 4 --range 6 7 --range 9 11 -o family.mp4 tape.mp4

  Check the plan first:
    ${program} --from 3 --to 9 --dry-run tape.mp4

  Keep all of a chapter, accepting a few seconds of the previous one:
    ${program} --from 11 --to 11 --snap back tape.mp4

Dependencies:
  ffmpeg, ffprobe, MP4Box (gpac), python3
EOF
}

local list_only=false dry_run=false force=false
local from_spec="" to_spec="" output="" output_dir="."
local snap_warn=1 max_snap="" snap_direction="forward" input=""
local -a ranges=()

local -a positional=()
while (( $# > 0 )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "$program" "$VERSION"; exit 0 ;;
        -l|--list) list_only=true; shift ;;
        --from) [[ $# -ge 2 ]] || usage_error "--from requires a value"
                from_spec="$2"; shift 2 ;;
        --from=*) from_spec="${1#*=}"; shift ;;
        --to) [[ $# -ge 2 ]] || usage_error "--to requires a value"
              to_spec="$2"; shift 2 ;;
        --to=*) to_spec="${1#*=}"; shift ;;
        --range) [[ $# -ge 3 && $2 != -* && $3 != -* ]] \
                     || usage_error "--range requires FROM and TO before the next option"
                 ranges+=( "$2" "$3" ); shift 3 ;;
        -o|--output) [[ $# -ge 2 ]] || usage_error "--output requires a value"
                     output="$2"; shift 2 ;;
        --output=*) output="${1#*=}"; shift ;;
        --output-dir) [[ $# -ge 2 ]] || usage_error "--output-dir requires a value"
                      output_dir="$2"; shift 2 ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --snap) [[ $# -ge 2 ]] || usage_error "--snap requires a value"
                snap_direction="$2"; shift 2 ;;
        --snap=*) snap_direction="${1#*=}"; shift ;;
        --snap-warn) [[ $# -ge 2 ]] || usage_error "--snap-warn requires a value"
                     snap_warn="$2"; shift 2 ;;
        --snap-warn=*) snap_warn="${1#*=}"; shift ;;
        --max-snap) [[ $# -ge 2 ]] || usage_error "--max-snap requires a value"
                    max_snap="$2"; shift 2 ;;
        --max-snap=*) max_snap="${1#*=}"; shift ;;
        --dry-run) dry_run=true; shift ;;
        -f|--force) force=true; shift ;;
        --) shift; while (( $# > 0 )); do positional+=("$1"); shift; done ;;
        -?*) usage_error "Unknown option: $1" ;;
        *) positional+=("$1"); shift ;;
    esac
done

(( ${#positional[@]} == 1 )) || usage_error "exactly one INPUT is required"
input="${positional[0]}"
[[ -f $input ]] || die "input not found: $input"
if (( ${#ranges[@]} > 0 )) && [[ -n $from_spec || -n $to_spec ]]; then
    usage_error "--range cannot be combined with --from or --to"
fi
if [[ -n $output && ${output,,} != *.mp4 ]]; then
    usage_error "--output must end in .mp4 (the extract is always an MP4): $output"
fi

local is_number='^[0-9]+(\.[0-9]+)?$'
[[ $snap_warn =~ $is_number ]] || usage_error "--snap-warn must be a number of seconds"
[[ -z $max_snap || $max_snap =~ $is_number ]] \
    || usage_error "--max-snap must be a number of seconds"
[[ $snap_direction == forward || $snap_direction == back ]] \
    || usage_error "--snap must be 'forward' or 'back', not '$snap_direction'"

# Dependencies are checked after argument parsing so --help and --version work
# on a machine that has none of them.
local dep
for dep in ffmpeg ffprobe python3; do
    command -v "$dep" >/dev/null 2>&1 \
        || { printf '[ERROR] %s not found (sudo apt install ffmpeg)\n' "$dep" >&2; exit 2; }
done
if ! $list_only && ! $dry_run; then
    command -v MP4Box >/dev/null 2>&1 \
        || { printf '[ERROR] MP4Box not found (install it with install_gpac.sh, at the top of this repository)\n' >&2; exit 2; }
fi

# The bounds rule is shared, not reimplemented: the wording of the refusal has
# to be identical wherever this repository writes chapters. Found beside this
# checkout or on PATH, never by assuming a particular tree layout.
local script_dir bounds_checker=""
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
local candidate
for candidate in "${script_dir}/../chapters/libexec/chapter_bounds.py" \
                 "$(command -v chapter_bounds.py || true)"; do
    if [[ -n $candidate && -f $candidate ]]; then bounds_checker="$candidate"; break; fi
done

# Deliberately not "local": the EXIT trap fires after main has returned, and
# a local would be out of scope by then -- under set -u that turns a
# successful run into an unbound-variable failure after the output is already
# written.
WORK_DIR="$(mktemp -d)" || die "could not create a working directory"
trap '[[ -n ${WORK_DIR:-} ]] && rm -rf -- "$WORK_DIR"' EXIT

# Listing describes the input, independent of any selection options. Keep it
# ahead of the --range path so --list can never accidentally perform extracts.
ffprobe -v error -show_chapters -show_entries format=duration -of json -- "$input" \
    >"$WORK_DIR/probe.json" 2>"$WORK_DIR/probe.err" \
    || die "could not read $input: $(tr '\n' ' ' <"$WORK_DIR/probe.err")"

if $list_only; then
    python3 - "$WORK_DIR/probe.json" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
chapters = data.get("chapters", [])
if not chapters:
    sys.exit("[ERROR] the input has no chapters")

def hms(seconds):
    seconds = max(0.0, float(seconds))
    return "%02d:%02d:%06.3f" % (seconds // 3600, seconds // 60 % 60, seconds % 60)

print("%3s  %-12s %-12s %-10s %s" % ("#", "start", "end", "length", "title"))
for number, chapter in enumerate(chapters, 1):
    start, end = float(chapter["start_time"]), float(chapter["end_time"])
    print("%3d  %-12s %-12s %-10s %s" % (
        number, hms(start), hms(end), hms(end - start),
        chapter.get("tags", {}).get("title", "")))
PY
    exit 0
fi

# Only the MP4 demuxer seeks a stream copy to the keyframe asked for; see
# "Containers and the start check" above. Read from the file, not its name.
local input_format
input_format=$(ffprobe -v error -show_entries format=format_name \
    -of default=nw=1:nk=1 -- "$input") || die "could not read $input"
[[ $input_format == "mov,mp4,m4a,3gp,3g2,mj2" ]] \
    || usage_error "$input is not an MP4 (ffprobe reads it as ${input_format:-unknown}):" \
        "only MP4 can be cut exactly. Remux it to MP4 first:" \
        "ffmpeg -i IN -map 0:v -map '0:a?' -c copy OUT.mp4, then keep its pixel aspect" \
        "with the fix_sar.py beside this script: fix_sar.py --source=IN OUT.mp4"

# start_by_content <extract> <chosen keyframe time as ffprobe prints it>
# Where in the source the extract begins, established by content; see
# "Containers and the start check". Prints "<time>\t<packets compared>\t<md5 of
# the first packet>" when the extract's leading packets occur exactly once in
# the source, at the chosen keyframe; otherwise prints why not and fails.
start_by_content() {
    python3 - "$input" "$1" "$2" <<'PY'
import subprocess
import sys

source, extract, chosen = sys.argv[1:]
LIMIT = 2000     # leading packets of the extract compared, at most
WINDOW = 300.0   # seconds either side of the chosen keyframe searched


def fail(message):
    print(message)
    sys.exit(1)


def packets(path, interval):
    """(time as printed, is_keyframe, MD5 of the data), in decode order. An
    absolute interval end, because ffprobe measures a "+length" from wherever
    its seek lands."""
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-read_intervals", interval,
         "-show_entries", "packet=pts_time,flags,data_hash", "-show_data_hash", "MD5",
         "-of", "csv=p=0", "--", path], capture_output=True, text=True)
    if result.returncode:
        fail(f"could not read the video packets of {path}")
    rows = []
    for line in result.stdout.splitlines():
        fields = line.split(",")
        rows.append((fields[0], fields[1].startswith("K"), fields[2]))
    return rows


lead = packets(extract, f"%+#{LIMIT}")
if not lead:
    fail("the extract has no video packets")
times = [float(t) for t, _, _ in lead if t not in ("", "N/A")]
span = max(times) - min(times) if times else 0.0
at = float(chosen)
source_rows = packets(source, f"{max(0.0, at - WINDOW):.6f}%{at + WINDOW + span:.6f}")
chosen_at = [i for i, (t, key, _) in enumerate(source_rows) if key and t == chosen]
if len(chosen_at) != 1:
    fail(f"the chosen keyframe at {chosen}s was not found in the source")

wanted = [digest for _, _, digest in lead]
count = len(wanted)
places = [i for i, (_, key, digest) in enumerate(source_rows)
          if key and digest == wanted[0]
          and [d for _, _, d in source_rows[i:i + count]] == wanted]
if places == chosen_at:
    print(f"{chosen}\t{count}\t{wanted[0].removeprefix('MD5:')}")
    sys.exit(0)
if not places:
    fail(f"the extract's first {count} video packets match no run of packets in the"
         f" source within {WINDOW:.0f} s of the chosen keyframe at {chosen}s")
if len(places) == 1:
    found = source_rows[places[0]][0]
    fail(f"the copy began at the source keyframe at {found}s, not the chosen one at"
         f" {chosen}s ({float(found) - at:+.3f} s)")
listed = ", ".join(f"{source_rows[i][0]}s" for i in places)
fail(f"the extract's first {count} video packets occur at {len(places)} places in the"
     f" source ({listed}); where it begins cannot be established")
PY
}
first_picture_md5() {  # first_picture_md5 <file>: its first video frame, decoded
    ffmpeg -v error -nostdin -i "$1" -map 0:v:0 -frames:v 1 -f framemd5 - 2>/dev/null \
        | awk -F, '!/^#/ && !n++ { gsub(/ /, "", $6); print $6 }'
}
video_packet_count() {  # video_packet_count <file>
    ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets \
        -of default=nw=1:nk=1 -- "$1"
}

# ------------------------------------------------------ discontinuous ranges
# Reuse the thoroughly validated single-range path for each requested span,
# then concatenate those lossless extracts and rebuild one combined chapter
# table. This keeps keyframe selection, bounds checking, and title resolution
# identical between contiguous and discontinuous operation.
if (( ${#ranges[@]} > 0 )); then
    local input_stem output_parent script_path part_count range_index range_from range_to part
    local count written_chapters expected_chapters record_dir output_duration
    local -a part_files=() part_records=() child_common=()

    # Resolve every range before creating any part. Besides giving title
    # matches the same ambiguity rules as the single-range path, this refuses
    # reordered/overlapping selections before expensive extraction begins.
    python3 - "$WORK_DIR/probe.json" "${ranges[@]}" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
chapters = data.get("chapters", [])
specs = sys.argv[2:]
if not chapters:
    raise SystemExit("[ERROR] the input has no chapters")

def title(chapter):
    return (chapter.get("tags") or {}).get("title", "")

def resolve(spec, role):
    if spec.isdigit():
        number = int(spec)
        if not 1 <= number <= len(chapters):
            raise SystemExit(f"[ERROR] {role} chapter {number} is outside 1-{len(chapters)}")
        return number
    needle = spec.casefold().strip()
    exact = [i + 1 for i, chapter in enumerate(chapters)
             if title(chapter).casefold().strip() == needle]
    matches = exact or [i + 1 for i, chapter in enumerate(chapters)
                        if needle in title(chapter).casefold()]
    if not matches:
        raise SystemExit(f"[ERROR] no chapter title matches {role}: {spec!r}")
    if len(matches) > 1:
        details = ", ".join(f"{i}:{title(chapters[i-1])}" for i in matches)
        raise SystemExit(f"[ERROR] ambiguous {role} {spec!r}; matches {details}")
    return matches[0]

previous = 0
for index in range(0, len(specs), 2):
    first = resolve(specs[index], "--range FROM")
    last = resolve(specs[index + 1], "--range TO")
    if last < first:
        raise SystemExit("[ERROR] --range TO precedes FROM")
    if first <= previous:
        raise SystemExit(
            "[ERROR] discontinuous ranges must be chronological and non-overlapping; "
            f"chapter {first} follows chapter {previous}")
    previous = last
PY

    if [[ -z $output ]]; then
        input_stem="$(basename -- "${input%.*}")"
        output="${output_dir%/}/${input_stem}_selected_chapters.mp4"
    fi
    output_parent="$(dirname -- "$output")"
    [[ -d $output_parent ]] || die "output directory does not exist: $output_parent"
    if [[ -e $output && $force == false ]]; then
        die "output already exists (use --force to replace): $output"
    fi
    [[ "$(readlink -f -- "$output" || true)" != "$(readlink -f -- "$input")" ]] \
        || die "the output would overwrite the input: $input"

    script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"
    part_count=$(( ${#ranges[@]} / 2 ))
    log "Combining $part_count discontinuous chapter ranges."
    child_common=( --snap "$snap_direction" --snap-warn "$snap_warn" )
    [[ -z $max_snap ]] || child_common+=( --max-snap "$max_snap" )

    for ((range_index=0; range_index<part_count; range_index++)); do
        range_from="${ranges[$((range_index * 2))]}"
        range_to="${ranges[$((range_index * 2 + 1))]}"
        part="$WORK_DIR/part_$((range_index + 1)).mp4"
        log "Range $((range_index + 1))/$part_count: $range_from through $range_to"
        if $dry_run; then
            "$script_path" "${child_common[@]}" --from "$range_from" --to "$range_to" \
                --dry-run -o "$part" "$input"
        else
            "$script_path" "${child_common[@]}" --from "$range_from" --to "$range_to" \
                -o "$part" "$input"
            part_files+=( "$part" )
            part_records+=( "${part%.*}.annotations/extract_record.json" )
        fi
    done

    log "Output:      $output"
    if $dry_run; then
        log "Dry run: all ranges resolved; nothing was written."
        exit 0
    fi

    : >"$WORK_DIR/concat.txt"
    for part in "${part_files[@]}"; do
        printf "file '%s'\n" "$part" >>"$WORK_DIR/concat.txt"
    done

    log "Concatenating the selected ranges without re-encoding..."
    ffmpeg -hide_banner -nostdin -v error -y \
        -f concat -safe 0 -i "$WORK_DIR/concat.txt" \
        -map 0:v:0 -map '0:a?' -map_metadata 0 -map_chapters -1 \
        -c copy -avoid_negative_ts make_zero "$WORK_DIR/combined.mp4" \
        || die "ffmpeg could not concatenate the selected ranges"

    # The concat demuxer advances each part by its container duration, so the
    # same durations are used for chapter offsets. Container rounding can move
    # a join by roughly a frame and accumulate across many ranges; the final
    # bounds/decode checks protect validity, but chapter navigation has that
    # inherent stream-copy precision limit.
    python3 - "$WORK_DIR/chapters.mp4box" "$WORK_DIR/chapters.ogm" \
        "${part_files[@]}" <<'PY'
import json
import subprocess
import sys

output, ogm_output, *parts = sys.argv[1:]
offset = 0.0
entries = []
for part in parts:
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-show_chapters", "-show_entries",
         "format=duration", "-of", "json", part],
        check=True, text=True, stdout=subprocess.PIPE,
    )
    data = json.loads(result.stdout)
    chapters = data.get("chapters", [])
    if not chapters:
        raise SystemExit(f"[ERROR] intermediate range has no chapters: {part}")
    for chapter in chapters:
        entries.append((
            offset + float(chapter["start_time"]),
            (chapter.get("tags") or {}).get("title", ""),
        ))
    offset += float(data["format"]["duration"])

def hms(seconds):
    return "%02d:%02d:%06.3f" % (
        seconds // 3600, seconds // 60 % 60, seconds % 60)

with open(output, "w", encoding="utf-8") as handle:
    for start, title in entries:
        handle.write(f"{hms(start)} {title}\n")
with open(ogm_output, "w", encoding="utf-8") as handle:
    for number, (start, title) in enumerate(entries, 1):
        handle.write(f"CHAPTER{number:02d}={hms(start)}\n")
        handle.write(f"CHAPTER{number:02d}NAME={title}\n")
PY

    log "Writing the combined chapters..."
    MP4Box -quiet -add "$WORK_DIR/combined.mp4" -chap "$WORK_DIR/chapters.mp4box" \
        -new "$WORK_DIR/final.mp4" || die "MP4Box could not write the combined chapters"

    expected_chapters=0
    for part in "${part_files[@]}"; do
        count=$(ffprobe -v error -show_entries chapter=id -of csv=p=0 -- "$part" |
            grep -c . || true)
        (( expected_chapters += count ))
    done
    written_chapters=$(ffprobe -v error -show_entries chapter=id -of csv=p=0 \
        -- "$WORK_DIR/final.mp4" | grep -c . || true)
    (( written_chapters == expected_chapters )) || \
        die "expected $expected_chapters chapters in the output, found $written_chapters"
    if [[ -n $bounds_checker ]]; then
        python3 "$bounds_checker" "$WORK_DIR/final.mp4" "$WORK_DIR/chapters.ogm" \
            || die "the rebased chapters do not fit the combined output"
    else
        warn "chapter_bounds.py not found; combined chapter bounds were not checked"
    fi
    if [[ -n $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
            -of default=nw=1:nk=1 -- "$input") ]]; then
        [[ -n $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
            -of default=nw=1:nk=1 -- "$WORK_DIR/final.mp4") ]] || die "the audio stream was lost"
    fi
    ffmpeg -v error -xerror -i "$WORK_DIR/final.mp4" -f null - >/dev/null 2>&1 \
        || die "the combined output does not decode cleanly"

    # Each range's start was established by content as it was cut. The join
    # must keep every one of their video packets, begin with the first range's
    # first picture -- compared decoded, because the concat demuxer rewrites
    # H.264 packet framing (in-band parameter sets) -- and run as long as the
    # ranges together, within 0.25 s.
    local parts_packets=0
    for part in "${part_files[@]}"; do
        (( parts_packets += $(video_packet_count "$part") ))
    done
    (( $(video_packet_count "$WORK_DIR/final.mp4") == parts_packets )) \
        || die "the combined output does not hold the ${parts_packets} video packets" \
            "of its ranges; nothing was written"
    [[ $(first_picture_md5 "$WORK_DIR/final.mp4") == "$(first_picture_md5 "${part_files[0]}")" ]] \
        || die "the combined output does not begin with the first range's first picture;" \
            "nothing was written"
    output_duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 \
        -- "$WORK_DIR/final.mp4")
    local parts_duration=0
    for part in "${part_files[@]}"; do
        parts_duration=$(awk -v t="$parts_duration" -v d="$(ffprobe -v error \
            -show_entries format=duration -of csv=p=0 -- "$part")" \
            'BEGIN { printf "%.6f", t + d }')
    done
    awk -v f="$output_duration" -v p="$parts_duration" \
        'BEGIN { d = f - p; if (d < 0) d = -d; exit !(d <= 0.25) }' \
        || die "the combined output is ${output_duration}s long, but its ranges total" \
            "${parts_duration}s (more than 0.25 s apart); nothing was written"

    chmod 0644 "$WORK_DIR/final.mp4"
    mv -f -- "$WORK_DIR/final.mp4" "$output"
    record_dir="${output_parent}/$(basename -- "${output%.*}").annotations"
    mkdir -p -- "$record_dir"
    python3 - "$record_dir/extract_record.json" "$input" "$output" "$output_duration" \
        "$parts_duration" "$parts_packets" "${part_records[@]}" <<'PY'
import datetime
import json
import os
import sys

(record_path, source, output, output_duration, parts_duration, parts_packets,
 *part_records) = sys.argv[1:]
ranges = []
titles = []
for path in part_records:
    with open(path, encoding="utf-8") as handle:
        part = json.load(handle)
    ranges.append({
        "first_chapter_number": part["first_chapter_number"],
        "last_chapter_number": part["last_chapter_number"],
        "first_chapter_title": part["first_chapter_title"],
        "last_chapter_title": part["last_chapter_title"],
        "requested_start_secs": part["requested_start_secs"],
        "actual_start_secs": part["actual_start_secs"],
        "snap_direction": part["snap_direction"],
        "snap_distance_secs": part["snap_distance_secs"],
        "requested_end_secs": part["requested_end_secs"],
        "planned_duration_secs": part["planned_duration_secs"],
        "output_duration_secs": part["output_duration_secs"],
        "first_video_packet_md5": part["first_video_packet_md5"],
        "start_verified_packets": part["start_verified_packets"],
    })
    titles.extend(part["chapter_titles"])

with open(record_path, "w", encoding="utf-8") as handle:
    json.dump({
        "source_file": os.path.abspath(source),
        "output_file": os.path.abspath(output),
        "discontinuous": True,
        "ranges": ranges,
        "chapter_titles": titles,
        "planned_duration_secs": round(sum(r["planned_duration_secs"] for r in ranges), 6),
        "ranges_duration_secs": float(parts_duration),
        "ranges_video_packets": int(parts_packets),
        "output_duration_secs": float(output_duration),
        "extracted_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    }, handle, indent=2, ensure_ascii=False)
    handle.write("\n")
PY
    chmod 0644 "$record_dir/extract_record.json"
    log "Wrote $output ($written_chapters chapters from $part_count ranges)"
    log "Record: $record_dir/extract_record.json"
    exit 0
fi

# Resolving the range is one Python step because the ambiguity report -- which
# titles a partial match hit -- is the useful part of the error, and building
# it in shell would mean parsing the same JSON twice.
python3 - "$WORK_DIR/probe.json" "$from_spec" "$to_spec" \
        "$WORK_DIR/plan.tsv" "$WORK_DIR/selected.tsv" "$program" <<'PY'
import json
import sys

probe_path, from_spec, to_spec, plan_path, selected_path, program = sys.argv[1:]


def usage_error(*lines):
    """A chapter that cannot be resolved is a command-line error, so it exits
    2 like every other one in this repository. The pointer is --list rather
    than --help: the chapter titles are what the caller actually needs to
    see, and --help cannot show them."""
    for line in lines:
        print(line, file=sys.stderr)
    print("Run '%s --list INPUT' to see the chapters." % program, file=sys.stderr)
    raise SystemExit(2)

data = json.load(open(probe_path, encoding="utf-8"))
chapters = data.get("chapters", [])
if not chapters:
    sys.exit("[ERROR] the input has no chapters; there is no range to select")

titles = [c.get("tags", {}).get("title", "") for c in chapters]


def resolve(spec, default_index, role):
    """A chapter number or a title match, as a 0-based index."""
    if not spec:
        return default_index
    if spec.isdigit():
        number = int(spec)
        if not 1 <= number <= len(chapters):
            usage_error("[ERROR] %s chapter %d is out of range; the input has %d chapters"
                        % (role, number, len(chapters)))
        return number - 1
    needle = spec.casefold().strip()
    exact = [i for i, t in enumerate(titles) if t.casefold().strip() == needle]
    if len(exact) == 1:
        return exact[0]
    # A whole title that appears twice is genuinely ambiguous; report it as
    # such rather than silently taking the first.
    partial = exact or [i for i, t in enumerate(titles) if needle in t.casefold()]
    if not partial:
        usage_error("[ERROR] no chapter title matches %s: %r" % (role, spec))
    if len(partial) > 1:
        lines = ["[ERROR] %s matches %d chapters: %r" % (role, len(partial), spec)]
        lines += ["        %3d  %s" % (i + 1, titles[i]) for i in partial]
        lines.append("        Give a chapter number, or more of the title.")
        usage_error(*lines)
    return partial[0]


first = resolve(from_spec, 0, "--from")
last = resolve(to_spec, len(chapters) - 1, "--to")
if last < first:
    usage_error("[ERROR] --to chapter %d precedes --from chapter %d" % (last + 1, first + 1))

start = float(chapters[first]["start_time"])
end = float(chapters[last]["end_time"])
duration = float(data.get("format", {}).get("duration", 0) or 0)
# Copying to EOF is not the same as copying to a computed duration: a
# container duration rounded down by a millisecond would clip the last frames
# of the final chapter for no reason.
to_eof = last == len(chapters) - 1

with open(plan_path, "w", encoding="utf-8") as handle:
    handle.write("%d\t%d\t%.6f\t%.6f\t%d\t%s\t%s\t%.6f\n" % (
        first + 1, last + 1, start, end, int(to_eof),
        titles[first].replace("\t", " "), titles[last].replace("\t", " "), duration))

with open(selected_path, "w", encoding="utf-8") as handle:
    for chapter in chapters[first:last + 1]:
        handle.write("%.6f\t%s\n" % (
            float(chapter["start_time"]),
            chapter.get("tags", {}).get("title", "").replace("\t", " ")))
PY

local from_number to_number requested_start range_end to_eof from_title to_title source_duration
IFS=$'\t' read -r from_number to_number requested_start range_end to_eof \
    from_title to_title source_duration <"$WORK_DIR/plan.tsv"

# ------------------------------------------------------------------ the snap
local fps frame_duration
fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
    -of default=nw=1:nk=1 -- "$input")
frame_duration=$(awk -v r="$fps" 'BEGIN {
    n = split(r, a, "/"); rate = (n == 2 && a[2] + 0 != 0) ? a[1] / a[2] : 0
    if (rate <= 0) rate = 30
    printf "%.6f", 1 / rate
}')

# A chapter mark can sit a hair off the keyframe it was meant to name, so
# half a frame either way counts as landing on it rather than as a snap.
local tolerance
tolerance=$(awk -v f="$frame_duration" 'BEGIN { printf "%.6f", f / 2 }')

keyframes_in() {  # keyframes_in <read-start> <window-seconds>
    ffprobe -v error -read_intervals "${1}%+${2}" -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 -- "$input" 2>/dev/null \
        | awk -F, '$2 ~ /^K/ { print $1 }'
}

# Both directions widen their search rather than assuming a GOP length: these
# encodes use keyint=250 with scenecut, but the tool has to work on a source
# whose keyframes are minutes apart without silently producing the wrong cut.
local actual_start="" window read_start limit
if [[ $snap_direction == forward ]]; then
    limit=$(awk -v s="$requested_start" -v t="$tolerance" \
        'BEGIN { v = s - t; if (v < 0) v = 0; printf "%.6f", v }')
    for window in 10 60 300; do
        actual_start=$(keyframes_in "$limit" "$window" \
            | awk -v s="$limit" '$1 + 0 >= s { print; exit }' || true)
        [[ -n $actual_start ]] && break
    done
    [[ -n $actual_start ]] || die "no keyframe at, or within half a frame before," \
        "chapter ${from_number} (${requested_start}s) or after it;" \
        "a stream copy cannot start there. Try --snap back."
else
    limit=$(awk -v s="$requested_start" -v t="$tolerance" \
        'BEGIN { printf "%.6f", s + t }')
    for window in 15 60 300; do
        read_start=$(awk -v s="$requested_start" -v w="$window" \
            'BEGIN { v = s - w; if (v < 0) v = 0; printf "%.6f", v }')
        # The last keyframe at or before the mark, so the whole chapter
        # survives; awk keeps the newest match rather than stopping at the
        # first, because the interval is read forwards.
        actual_start=$(keyframes_in "$read_start" "$(awk -v w="$window" \
            'BEGIN { printf "%.6f", w + 1 }')" \
            | awk -v e="$limit" '$1 + 0 <= e { k = $1 } END { if (k != "") print k }' || true)
        [[ -n $actual_start ]] && break
    done
    [[ -n $actual_start ]] || die "no keyframe at or before chapter ${from_number}" \
        "(${requested_start}s); a stream copy cannot start there"
fi

# The selected keyframe's own timestamp is what everything downstream uses:
# the seek, the duration, the chapter rebasing and the record.
#
# It used to be replaced by the chapter mark whenever the two were within half
# a frame, on the reasoning that no real snap had happened. That was wrong, and
# silently so. "-ss T -i FILE -c copy" seeks to the keyframe at or BEFORE T, so
# asking for a mark that sits a fraction of a millisecond before its keyframe
# sent ffmpeg back to the previous one -- a whole GOP of the preceding chapter,
# with the output still starting on a keyframe and passing every check. It was
# most likely on the best-aligned input there is: the daily distribution
# encoders force a keyframe at each mark, landing within a millisecond either
# side, so roughly half of those extractions were exposed.
#
# Tolerance now affects only how the movement is reported.
local snap_distance snap_effect same_frame=false
snap_distance=$(awk -v a="$actual_start" -v s="$requested_start" -v t="$tolerance" \
    'BEGIN { d = a - s; if (d < 0) d = -d; if (d <= t) d = 0; printf "%.3f", d }')
# A movement inside the tolerance is not a discard of zero seconds; it is the
# keyframe of the frame the mark falls within. Saying "discards 0.000s" would
# imply an exact landing the format cannot offer.
awk -v a="$actual_start" -v s="$requested_start" -v t="$tolerance" \
    'BEGIN { d = a - s; if (d < 0) d = -d; exit !(d <= t) }' && same_frame=true
if $same_frame; then
    snap_effect="aligned within the same frame as the mark"
elif [[ $snap_direction == forward ]]; then
    snap_effect="discards ${snap_distance}s of the first chapter"
else
    snap_effect="prepends ${snap_distance}s of the preceding chapter"
fi

awk -v a="$actual_start" -v e="$range_end" 'BEGIN { exit !(a < e) }' \
    || die "the chosen keyframe (${actual_start}s) is at or past the end of the selected range (${range_end}s)"

if [[ -n $max_snap ]] && awk -v d="$snap_distance" -v m="$max_snap" 'BEGIN { exit !(d > m) }'; then
    die "the ${snap_direction} snap would move the start by ${snap_distance}s, over the --max-snap limit of ${max_snap}s"
fi

local segment_duration
segment_duration=$(awk -v a="$actual_start" -v e="$range_end" \
    'BEGIN { printf "%.6f", e - a }')

# ------------------------------------------------------------------- output
if [[ -z $output ]]; then
    output=$(python3 - "$input" "$output_dir" "$from_title" "$to_title" \
             "$from_number" "$to_number" <<'PY'
import os
import re
import sys

source, output_dir, from_title, to_title, from_number, to_number = sys.argv[1:]

stem = os.path.splitext(os.path.basename(source))[0]


def slug(title, fallback):
    text = re.sub(r"[^0-9A-Za-z]+", "_", title).strip("_")
    return text[:48] or fallback


parts = [stem, slug(from_title, "chapter%s" % from_number)]
if from_number != to_number:
    parts += ["to", slug(to_title, "chapter%s" % to_number)]
name = "_".join(parts)
# Long as these source stems are, the name still has to fit: 255 bytes is the
# filesystem limit, and the chapter titles are the half worth keeping.
name = name[:200] if len(name) <= 200 else stem[:96] + "_" + "_".join(parts[1:])[:100]
print(os.path.join(output_dir, name + ".mp4"))
PY
    )
fi

local output_parent
output_parent="$(dirname -- "$output")"
[[ -d $output_parent ]] || die "output directory does not exist: $output_parent"
if [[ -e $output ]] && ! $force; then
    die "output already exists (use --force to replace): $output"
fi
[[ "$(readlink -f -- "$output" || true)" != "$(readlink -f -- "$input")" ]] \
    || die "the output would overwrite the input: $input"

# ------------------------------------------------------------------- report
local chapter_count
chapter_count=$(( to_number - from_number + 1 ))
log "Source:      $input"
log "Chapters:    ${from_number}-${to_number} of the source (${chapter_count} retained)"
log "  first:     ${from_title}"
log "  last:      ${to_title}"
log "Requested:   ${requested_start}s to ${range_end}s of ${source_duration}s"
log "Keyframe:    starting at ${actual_start}s, snapped ${snap_direction} (${snap_effect})"
log "Length:      ${segment_duration}s"
log "Streams:     video and audio stream-copied; chapters rewritten from 0"
log "Output:      $output"

if awk -v d="$snap_distance" -v w="$snap_warn" 'BEGIN { exit !(d > w) }'; then
    warn "the ${snap_direction} keyframe snap ${snap_effect}," \
         "more than the ${snap_warn}s threshold"
    if [[ $snap_direction == forward ]]; then
        warn "to keep all of '${from_title}', use --snap back or select the preceding chapter"
    else
        warn "to exclude the preceding chapter, use the default --snap forward"
    fi
fi

if $dry_run; then
    log "Dry run: nothing was written."
    exit 0
fi

# ------------------------------------------------------------------ extract
# Asked for half a frame after the keyframe, ending where planned; see
# "Containers and the start check".
local seek_point copy_duration
seek_point=$(awk -v a="$actual_start" -v t="$tolerance" 'BEGIN { printf "%.6f", a + t }')
copy_duration=$(awk -v s="$seek_point" -v e="$range_end" 'BEGIN { printf "%.6f", e - s }')

local segment="$WORK_DIR/segment.mp4"
local -a ffmpeg_command=(
    ffmpeg -hide_banner -nostdin -v error -y
    -ss "$seek_point" -i "$input"
)
# Copying to EOF drops -t entirely; see the note where to_eof is decided.
(( to_eof )) || ffmpeg_command+=( -t "$copy_duration" )
ffmpeg_command+=(
    -map 0:v:0 -map "0:a?"
    -map_metadata 0 -map_chapters -1
    -c copy -avoid_negative_ts make_zero
    -- "$segment"
)

log "Copying the segment..."
"${ffmpeg_command[@]}" || die "ffmpeg could not extract the segment"
[[ -s $segment ]] || die "ffmpeg produced no segment"

local first_key
first_key=$(ffprobe -v error -select_streams v:0 -read_intervals '%+#1' \
    -show_entries frame=key_frame -of default=nw=1:nk=1 -- "$segment" | head -1)
[[ $first_key == 1 ]] \
    || die "the segment does not begin on a keyframe; refusing to publish it"


# ------------------------------------------------------------------ chapters
python3 - "$WORK_DIR/selected.tsv" "$actual_start" \
        "$WORK_DIR/chapters.ogm" "$WORK_DIR/chapters.mp4box" <<'PY'
import sys

selected_path, offset, ogm_path, mp4box_path = sys.argv[1:]
offset = float(offset)

entries = []
with open(selected_path, encoding="utf-8") as handle:
    for line in handle:
        start, _, title = line.rstrip("\n").partition("\t")
        # The first retained chapter names the material the segment opens
        # with, so it belongs at 0 even though the copy began a keyframe
        # later. Clamping is only ever applied to that one chapter.
        entries.append((max(0.0, float(start) - offset), title))

if not entries:
    sys.exit("[ERROR] no chapters were selected")
entries[0] = (0.0, entries[0][1])

for (earlier, _), (later, title) in zip(entries, entries[1:]):
    if later <= earlier:
        sys.exit("[ERROR] chapter %r would not advance the timeline after rebasing" % title)


def hms(seconds):
    return "%02d:%02d:%06.3f" % (seconds // 3600, seconds // 60 % 60, seconds % 60)


with open(ogm_path, "w", encoding="utf-8") as handle:
    for number, (start, title) in enumerate(entries, 1):
        handle.write("CHAPTER%02d=%s\n" % (number, hms(start)))
        handle.write("CHAPTER%02dNAME=%s\n" % (number, title))

with open(mp4box_path, "w", encoding="utf-8") as handle:
    for start, title in entries:
        handle.write("%s %s\n" % (hms(start), title))
PY

if [[ -n $bounds_checker ]]; then
    python3 "$bounds_checker" "$segment" "$WORK_DIR/chapters.ogm" \
        || die "the rebased chapters do not fit the segment"
else
    warn "chapter_bounds.py not found beside this script or on PATH;" \
         "the rebased chapters were not checked against the segment length"
fi

log "Writing chapters..."
MP4Box -quiet -add "$segment" -chap "$WORK_DIR/chapters.mp4box" -new "$WORK_DIR/final.mp4" \
    || die "MP4Box could not write the chapters"

# ------------------------------------------------------------------- verify
local written_chapters
written_chapters=$(ffprobe -v error -show_entries chapter=id \
    -of csv=p=0 -- "$WORK_DIR/final.mp4" | grep -c . || true)
(( written_chapters == chapter_count )) \
    || die "expected ${chapter_count} chapters in the output, found ${written_chapters}"

if [[ -n $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 -- "$input") ]]; then
    [[ -n $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 -- "$WORK_DIR/final.mp4") ]] || die "the audio stream was lost"
fi

# The start, by content; see "Containers and the start check". The recorded
# start is the time of the one place in the source the output was found to
# begin at.
local start_check measured_start verified_packets output_md5
start_check=$(start_by_content "$WORK_DIR/final.mp4" "$actual_start") \
    || die "${start_check:-the start of the extract could not be checked}; nothing was written"
IFS=$'\t' read -r measured_start verified_packets output_md5 <<<"$start_check"

# The length, against the plan, within 0.25 s.
local planned_duration final_duration
planned_duration=$(awk -v e="$range_end" -v d="$source_duration" -v a="$actual_start" \
    -v eof="$to_eof" 'BEGIN { printf "%.6f", (eof ? d : e) - a }')
final_duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 \
    -- "$WORK_DIR/final.mp4")
awk -v f="$final_duration" -v p="$planned_duration" \
    'BEGIN { d = f - p; if (d < 0) d = -d; exit !(d <= 0.25) }' \
    || die "the extract is ${final_duration}s long, but ${planned_duration}s was planned" \
        "(more than 0.25 s apart); nothing was written"

chmod 0644 "$WORK_DIR/final.mp4"
mv -f -- "$WORK_DIR/final.mp4" "$output"

# A record beside the output, the way dvd_trim.sh records a trim: the snap is
# the one number nobody can recover from the finished file afterwards.
local record_dir
record_dir="${output_parent}/$(basename -- "${output%.*}").annotations"
mkdir -p -- "$record_dir"
python3 - "$record_dir/extract_record.json" "$input" "$output" \
        "$from_number" "$to_number" "$from_title" "$to_title" \
        "$requested_start" "$measured_start" "$snap_distance" "$snap_direction" "$range_end" \
        "$final_duration" "$WORK_DIR/selected.tsv" "$planned_duration" "$output_md5" \
        "$verified_packets" <<'PY'
import datetime
import json
import os
import sys

(record, source, output, first, last, first_title, last_title,
 requested_start, actual_start, snap_distance, snap_direction, range_end,
 duration, selected, planned_duration, first_packet_md5, verified_packets) = sys.argv[1:]

titles = [line.rstrip("\n").partition("\t")[2]
          for line in open(selected, encoding="utf-8")]

with open(record, "w", encoding="utf-8") as handle:
    json.dump({
        "source_file": os.path.abspath(source),
        "output_file": os.path.abspath(output),
        "first_chapter_number": int(first),
        "last_chapter_number": int(last),
        "first_chapter_title": first_title,
        "last_chapter_title": last_title,
        "chapter_titles": titles,
        "requested_start_secs": float(requested_start),
        "actual_start_secs": float(actual_start),
        "snap_direction": snap_direction,
        "snap_distance_secs": float(snap_distance),
        "requested_end_secs": float(range_end),
        "planned_duration_secs": float(planned_duration),
        "output_duration_secs": float(duration),
        "first_video_packet_md5": first_packet_md5.removeprefix("MD5:"),
        "start_verified_packets": int(verified_packets),
        "extracted_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    }, handle, indent=2, ensure_ascii=False)
    handle.write("\n")
PY
chmod 0644 "$record_dir/extract_record.json"

log "Wrote $output (${final_duration}s, ${written_chapters} chapters; begins with the chosen keyframe)"
log "Record: ${record_dir}/extract_record.json"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
