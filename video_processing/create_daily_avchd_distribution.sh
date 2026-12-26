#!/usr/bin/env bash
# Create one chaptered distribution MP4 from a day of Sony AVCHD recordings.

usage() {
    cat <<'EOF'
Usage: create_daily_avchd_distribution.sh [OPTIONS] DAY_DIR
       create_daily_avchd_distribution.sh [OPTIONS] --input-root DIR

Create chaptered H.264/AAC MP4s from Sony AVCHD clips. Each camera clip
becomes a chapter named "YYYY-MM-DD HH:MM:SS".

With DAY_DIR, the sony.YYYYMMDD-HHMMSS.NNNNN.MTS links in it become one day's
MP4, ordered by filename.

With --input-root, the tree is searched recursively and every clip is placed on
the day the camera recorded it, read from DateTimeOriginal in the clip itself.
That works on an untransformed BDMV/STREAM directory of 00000.MTS clips as well
as on a by-day tree of links. One MP4 is written per day. Use --dry-run first
to check the grouping before encoding anything.

Options:
      --run-dir DIR       Write into an existing run directory instead of
                           creating one. Used by a batch driver that owns the
                           run; the manifest is then the driver's to finish.
      --run-id ID         Name the run explicitly. Default:
                           <YYYYMMDD-HHMMSS>_sony-avchd-<day>.
  -o, --output FILE       Output MP4. Default: <run>/videos/<day>.mp4 under
                           ~/VideoPreservation/non-ai.
      --log FILE          Write the complete run log to FILE. Default:
                           <run>/run.log.
      --input-root DIR    Search DIR recursively for .MTS clips and group them
                           into days. Mutually exclusive with DAY_DIR.
      --group-by WHAT     How clips are divided into days, with --input-root:
                            recording-time  each clip's own recorded time
                                            (default)
                            directory       the enclosing YYYYMMDD[_Description]
                                            directory, which is what a tree
                                            built by sony_avchd_by_day.sh is
      --time-source WHAT  Which timestamp is authoritative:
                            metadata  the camera's DateTimeOriginal (default;
                                      the only source a 00000.MTS clip has)
                            auto      the filename, cross-checked against
                                      DateTimeOriginal
      --on-anomaly WHAT   What to do when the filename and the camera's
                          recorded time disagree, or neither gives a time:
                            ask             prompt (default; with no terminal
                                            the run stops rather than guessing)
                            use-filename    the filename time
                            prefer-metadata the camera's time where it is
                                            readable
                            skip            leave those clips out
                            abort           stop
      --day YYYYMMDD      With --input-root, encode only this day. Repeatable.
      --crf N             H.264 CRF (default: 20).
      --preset NAME       x264 preset (default: slower).
      --threads N         Maximum FFmpeg/x264 threads. Default: half of the
                           available logical CPUs, with a minimum of 4.
      --audio-bitrate N   AAC bitrate (default: 192k stereo; 384k surround).
      --surround          Preserve 5.1 channels instead of stereo downmixing.
      --mode0             Output 29.97p instead of field-rate 59.94p.
      --dry-run           Probe inputs and display the complete plan.
  -y, --yes               Do not ask for confirmation.
  -f, --force             Replace an existing output after successful encoding.
  -h, --help              Show this help.
  -V, --version           Show the version and exit.

Both 1920x1080 square-pixel and 1440x1080 anamorphic inputs are normalized to
1920x1080 square-pixel output. This also handles a day containing both modes.
EOF
}

{
main() {
set -euo pipefail

VERSION="1.0.0"

original_args=("$@")

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }
require_value() { (( $# >= 2 )) || usage_error "$1 requires a value"; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/run_lib.sh
source "${script_dir}/../lib/run_lib.sh" || die "could not load lib/run_lib.sh"

# shellcheck source=../lib/capture_grouping.sh
source "${script_dir}/../lib/capture_grouping.sh" || \
    die "could not load lib/capture_grouping.sh"
# A camcorder's own clip name carries no time, so the camera's recorded time is
# the default authority here; --time-source auto is for a by-day tree of links
# whose names do carry one.
CAP_FORMAT=avchd
CAP_TIME_SOURCE=embedded
time_source_label=metadata
input_root=""
day_filter=()

preservation_root=$(run_preservation_root)
run_dir=""
run_id=""
owns_run=true
output_file=""
log_file=""
crf=20
preset=slower
logical_cpus=$(nproc)
threads=$((logical_cpus / 2))
(( threads >= 4 )) || threads=4
audio_bitrate=""
surround=false
deint_mode=1
dry_run=false
assume_yes=false
force=false
day_dir=""

while (( $# )); do
    case $1 in
        -o|--output) require_value "$@"; output_file=$2; shift 2 ;;
        --output=*) output_file=${1#*=}; shift ;;
        --run-dir) require_value "$@"; run_dir=$2; shift 2 ;;
        --run-dir=*) run_dir=${1#*=}; shift ;;
        --run-id) require_value "$@"; run_id=$2; shift 2 ;;
        --run-id=*) run_id=${1#*=}; shift ;;
        --log) require_value "$@"; log_file=$2; shift 2 ;;
        --log=*) log_file=${1#*=}; shift ;;
        --crf) require_value "$@"; crf=$2; shift 2 ;;
        --crf=*) crf=${1#*=}; shift ;;
        --preset) require_value "$@"; preset=$2; shift 2 ;;
        --preset=*) preset=${1#*=}; shift ;;
        --threads) require_value "$@"; threads=$2; shift 2 ;;
        --threads=*) threads=${1#*=}; shift ;;
        --audio-bitrate) require_value "$@"; audio_bitrate=$2; shift 2 ;;
        --audio-bitrate=*) audio_bitrate=${1#*=}; shift ;;
        --surround) surround=true; shift ;;
        --mode0) deint_mode=0; shift ;;
        --input-root) require_value "$@"; input_root=$2; shift 2 ;;
        --input-root=*) input_root=${1#*=}; shift ;;
        --group-by|--group-by=*)
            if [[ $1 == --group-by ]]; then require_value "$@"; _v=$2; shift 2
            else _v=${1#*=}; shift; fi
            case $_v in
                recording-time|directory) CAP_GROUP_BY=$_v ;;
                *) usage_error "--group-by must be recording-time or directory" ;;
            esac ;;
        --time-source|--time-source=*)
            if [[ $1 == --time-source ]]; then require_value "$@"; _v=$2; shift 2
            else _v=${1#*=}; shift; fi
            case $_v in
                auto)     CAP_TIME_SOURCE=auto; time_source_label=auto ;;
                metadata) CAP_TIME_SOURCE=embedded; time_source_label=metadata ;;
                *) usage_error "--time-source must be auto or metadata" ;;
            esac ;;
        --on-anomaly|--on-anomaly=*)
            if [[ $1 == --on-anomaly ]]; then require_value "$@"; _v=$2; shift 2
            else _v=${1#*=}; shift; fi
            case $_v in
                prefer-metadata)             CAP_ON_ANOMALY=prefer-embedded ;;
                ask|use-filename|skip|abort) CAP_ON_ANOMALY=$_v ;;
                *) usage_error "--on-anomaly must be ask, use-filename, prefer-metadata, skip or abort" ;;
            esac ;;
        --day|--day=*)
            if [[ $1 == --day ]]; then require_value "$@"; _v=$2; shift 2
            else _v=${1#*=}; shift; fi
            [[ $_v =~ ^[0-9]{8}$ ]] || usage_error "--day must be YYYYMMDD: $_v"
            day_filter+=("$_v") ;;
        --dry-run) dry_run=true; shift ;;
        -y|--yes) assume_yes=true; shift ;;
        -f|--force) force=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        -*) usage_error "unknown option: $1" ;;
        *) [[ -z $day_dir ]] || usage_error "unexpected argument: $1"; day_dir=$1; shift ;;
    esac
done

[[ -n $day_dir || -n $input_root ]] || usage_error "DAY_DIR or --input-root is required"
[[ $crf =~ ^([0-9]|[1-4][0-9]|5[0-1])$ ]] || usage_error "--crf must be from 0 through 51"
[[ $threads =~ ^[1-9][0-9]*$ ]] || usage_error "--threads must be a positive integer"
case $preset in
    ultrafast|superfast|veryfast|faster|fast|medium|slow|slower|veryslow|placebo) ;;
    *) usage_error "invalid --preset: $preset" ;;
esac
[[ -z $audio_bitrate || $audio_bitrate =~ ^[0-9]+[kKmM]?$ ]] || usage_error "invalid --audio-bitrate: $audio_bitrate"
for command_name in ffmpeg ffprobe python3 realpath; do
    command -v "$command_name" >/dev/null 2>&1 || die "required command not found: $command_name"
done

# Two ways in. A day directory is the classic form: sony_avchd_by_day.sh has
# already grouped the clips and named the directory for the day. An input root
# decides that from each clip's own recorded time instead, which is what makes
# an untransformed BDMV/STREAM directory usable without building links first.
day_name=""
run_label=""
if [[ -n $input_root ]]; then
    [[ -z $day_dir ]] || usage_error "give DAY_DIR or --input-root, not both"
    if [[ -L $input_root && ! -e $input_root ]]; then
        die "input root is a broken symbolic link: $input_root"
    fi
    [[ -d $input_root ]] || die "input root not found: $input_root"
    input_root=$(realpath -- "$input_root")
    run_label="sony-avchd-recursive"
else
    (( ${#day_filter[@]} == 0 )) || usage_error "--day applies to --input-root"
    [[ -d $day_dir ]] || die "day directory not found: $day_dir"
    day_dir=$(realpath -- "$day_dir")
    day_name=$(basename -- "$day_dir")
    [[ $day_name =~ ^[0-9]{8}$ ]] || die "day directory name must be YYYYMMDD: $day_name"
    run_label="sony-avchd-${day_name}"
fi

if $surround; then
    output_channels=6
    audio_layout="5.1 AAC"
    [[ -n $audio_bitrate ]] || audio_bitrate=384k
else
    output_channels=2
    audio_layout="stereo AAC"
    [[ -n $audio_bitrate ]] || audio_bitrate=192k
fi
if (( deint_mode == 1 )); then
    output_rate=60000/1001
    output_fps_label=60fps
else
    output_rate=30000/1001
    output_fps_label=30fps
fi
# One run, one directory: the video, the log, the manifest, and the transient
# work all live under the run id, so the finished day can be copied to an
# external device in one command and read there without this repository. A
# batch driver passes --run-dir to put its days in the run it already owns; the
# manifest is then the driver's to initialise and finish.
if [[ -z $run_dir ]]; then
    [[ -n $run_id ]] || run_id=$(run_make_id "$run_label")
    run_validate_id "$run_id" || exit 2
    run_dir="$(run_root "$preservation_root")/${run_id}"
fi
run_dir=$(realpath -m -- "$run_dir")
preview_run=""
if $dry_run; then
    if [[ -n $input_root ]]; then
        # A grouping plan is kept, not previewed and thrown away: two plans are
        # meant to be compared. Both settings are in the name because both
        # change which day a clip lands in, so neither may quietly replace the
        # other. Anything else, including a different --input-root, replaces the
        # plan for its grouping and time source; run.json inside records which
        # command produced it.
        run_dir="${TMPDIR:-/tmp}/avchd-day-plan-${CAP_GROUP_BY}-${time_source_label}"
        if [[ -e $run_dir ]]; then
            # Replace only what is recognisably a previous plan: a directory
            # that is empty or holds a run.json. Merging into a stale one would
            # accumulate an earlier archive's sources into this plan.
            if [[ ! -d $run_dir ]] \
               || { [[ ! -f "${run_dir}/run.json" ]] \
                    && [[ -n $(ls -A -- "$run_dir" 2>/dev/null) ]]; }; then
                die "$run_dir exists and is not a previous dry-run plan.
       Move it aside, or set TMPDIR to plan somewhere else."
            fi
            rm -rf -- "$run_dir" || die "could not replace the previous plan at $run_dir"
        fi
    else
        preview_run=$(mktemp -d "${TMPDIR:-/tmp}/vpt-plan.XXXXXX")
        run_dir=$preview_run
    fi
    log_file="$run_dir/run.log"
fi
run_create "$run_dir" >/dev/null || die "could not create run directory: $run_dir"
owns_run=true
[[ ${VPT_PARENT_RUN:-} != "$run_dir" ]] || owns_run=false
videos_dir=$(run_videos_dir "$run_dir")
# In recursive mode the output name is not known until the clips have been
# grouped, so each day names its own file in the loop below.
if [[ -n $input_root ]]; then
    [[ -z $output_file ]] || \
        usage_error "--output names one file; with --input-root use --output-dir"
elif [[ -z $output_file ]]; then
    output_file="${videos_dir}/${day_name}.mp4"
fi
[[ -z $output_file ]] || output_file=$(realpath -m -- "$output_file")
# A driver-owned run holds several days, so each day's log is named for its day.
# A run of its own has one log, and naming it for the day would only repeat what
# the run directory already says.
if [[ -z $log_file ]]; then
    if $owns_run || [[ -n $input_root ]]; then
        log_file=$(run_log_path "$run_dir")
    else
        log_file="$(run_logs_dir "$run_dir")/${day_name}.log"
    fi
fi
log_file=$(realpath -m -- "$log_file")
mkdir -p -- "$(dirname -- "$log_file")"
exec > >(tee -a "$log_file") 2>&1
printf 'Run:     %s\n' "$(basename -- "$run_dir")"
printf 'Started: %s\n' "$(date --iso-8601=seconds)"
if $owns_run; then
    run_manifest_init "$run_dir" distribution "${0##*/}" "$preservation_root" \
        "${original_args[@]}" || die "could not write run manifest"
    run_manifest_set "$run_dir" settings "$(VPT_SETTING_DAY="$day_dir" VPT_SETTING_OUTPUT="$output_file" python3 -c '
import json, sys, os
print(json.dumps({"input": os.environ["VPT_SETTING_DAY"], "output": os.environ["VPT_SETTING_OUTPUT"], "kind": "avchd", "source": "sony-avchd", "crf": int(sys.argv[1]),
                  "preset": sys.argv[2], "audio_bitrate": sys.argv[3],
                  "channels": int(sys.argv[4]), "deinterlace_mode": int(sys.argv[5])},
                 sort_keys=True))' "$crf" "$preset" "$audio_bitrate" \
        "$output_channels" "$deint_mode")" || die "could not record run settings"
fi
run_manifest_append "$run_dir" sources "$(run_json_string "${input_root:-$day_dir}")" || \
    die "could not record run source"
printf 'Command:'
printf ' %q' "$0" "${original_args[@]}"
printf '\nLog: %s\n' "$log_file"

# Which days this invocation will build, and which clips go into each.
day_labels=()
if [[ -n $input_root ]]; then
    mapfile -d '' discovered < <(cap_discover "$input_root")
    (( ${#discovered[@]} > 0 )) || die "no .MTS clips found under $input_root"
    printf 'Discovered %d clip(s) under %s\n' "${#discovered[@]}" "$input_root"
    cap_group_captures "$input_root" "${discovered[@]}" || exit 1
    plan_tree="$run_dir/day-tree.txt"
    plan_tsv="$run_dir/day-plan.tsv"
    cap_print_plan "$plan_tree" "$plan_tsv" || exit 1
    if (( ${#day_filter[@]} > 0 )); then
        for wanted in "${day_filter[@]}"; do
            keep=""
            for candidate in "${CAP_DAYS[@]}"; do
                [[ ${candidate:0:8} == "$wanted" ]] && { keep=$candidate; break; }
            done
            [[ -n $keep ]] || die "--day $wanted is not among the discovered days"
            day_labels+=("$keep")
        done
    else
        day_labels=("${CAP_DAYS[@]}")
    fi
    if $dry_run; then
        printf '\nDry-run results were written to: %s\n' "$run_dir"
        printf '  Day tree:  %s   (diff this against another plan)\n' "$plan_tree"
        printf '  Day plan:  %s   (the same, with the evidence)\n' "$plan_tsv"
        printf '  Manifest:  %s\n' "$(run_manifest "$run_dir")"
        printf 'A plan, not a resumable run: a real run probes the clips again.\n'
        printf 'Re-run without --dry-run to build %d day(s).\n' "${#day_labels[@]}"
        exit 0
    fi
else
    day_labels=("$day_name")
fi

day_index=0
for day_name in "${day_labels[@]}"; do
day_index=$(( day_index + 1 ))
source_files=()
if [[ -n $input_root ]]; then
    mapfile -t source_files < <(cap_captures_for_day "$day_name")
    output_file=$(realpath -m -- "${videos_dir}/${day_name}.mp4")
    printf '\n=== [%d/%d] %s: %d clip(s) ===\n' \
        "$day_index" "${#day_labels[@]}" "$day_name" "${#source_files[@]}"
else
    mapfile -d '' source_files < <(
        find -L "$day_dir" -maxdepth 1 -type f -regextype posix-extended \
            -regex '.*/sony\.[0-9]{8}-[0-9]{6}\.[0-9]+\.[Mm][Tt][Ss]' -print0 | sort -z
    )
fi
(( ${#source_files[@]} > 0 )) || die "no Sony MTS clips found for $day_name"

run_work_root=$(run_work_dir "$run_dir")
mkdir -p -- "$run_work_root" || die "could not create work area: $run_work_root"
work_dir=$(mktemp -d "${run_work_root}/daily_avchd_distribution.XXXXXX")
# Rejoining filesystem-spanned pieces writes a copy of the whole recording,
# which is gigabytes where the rest of the run's work holds kilobytes of lists
# and logs. It shares the run's work area, so it is removed with the run and
# sits on whatever filesystem the run directory is on. Created only if a day
# needs it.
join_root="$run_work_root"
join_dir=""
temp_output=""
encode_complete=false
cleanup() {
    status=$?
    trap - EXIT INT TERM
        [[ -z ${preview_run:-} ]] || rm -rf -- "$preview_run"
    if [[ -n ${temp_output:-} && -e $temp_output ]]; then
        if (( status != 0 )) && ${encode_complete:-false}; then
            output_extension=""
            output_stem=$output_file
            if [[ $output_file == *.* ]]; then
                output_extension=.${output_file##*.}
                output_stem=${output_file%.*}
            fi
            unverified_output="${output_stem}.unverified.$(date +%Y%m%d_%H%M%S).$$${output_extension}"
            chmod 0644 -- "$temp_output"
            mv -- "$temp_output" "$unverified_output"
            temp_output=""
            printf 'Preserved completed but unverified output: %s\n' "$unverified_output" >&2
        else
            rm -f -- "$temp_output"
        fi
    fi
    [[ -z ${work_dir:-} ]] || rm -rf -- "$work_dir"
    [[ -z ${join_dir:-} ]] || rm -rf -- "$join_dir"
    [[ -z ${run_work_root:-} ]] || rmdir -- "$run_work_root" 2>/dev/null || true
    exit "$status"
}
trap cleanup EXIT INT TERM

# A recording that outgrows the camera card's file-size limit is stored as
# several MTS pieces sharing one unbroken timeline, and its audio and video
# split points do not coincide: the tail of one piece has its sound at the head
# of the next. Each such run is rejoined into the recording it belongs to before
# any per-clip timestamp handling, which is what keeps that sound with its
# picture and stops the gap being padded with silence. Pieces are identified by
# timeline continuity corroborated by the recording clock in the file name; a
# size threshold does not identify them, and an independent clip cannot match
# because every one of them restarts its timeline near the same origin.
printf 'Grouping source files into continuous recordings...\n'
recording_spans="$work_dir/short_audio.txt"
recorded_map="$work_dir/recorded.tsv"
: > "$recorded_map"
for source_file in "${source_files[@]}"; do
    [[ -n ${CAP_RESOLVED[$source_file]:-} ]] || continue
    printf '%s\t%s\n' "$source_file" "${CAP_RESOLVED[$source_file]}" >> "$recorded_map"
done
mapfile -t recording_groups < <(python3 - "$recording_spans" "$recorded_map" "${source_files[@]}" <<'PY'
import json, re, subprocess, sys

CLOCK_TOLERANCE = 10.0      # the file name records whole seconds
# The join and shortfall tolerances are not constants: a real join is exact to
# the frame, and audio can only end on a codec frame, so both are measured
# from each file's own packet durations (one video frame; one video frame plus
# one audio frame) rather than assumed for a frame rate and codec.


def probe(path):
    def run(args):
        return subprocess.run(["ffprobe", "-v", "error"] + args + [path],
                              capture_output=True, text=True).stdout

    def packets(stream, interval):
        out = run(["-select_streams", stream, "-read_intervals", interval,
                   "-show_entries", "packet=pts_time,duration_time", "-of", "csv=p=0"])
        vals = []
        for line in out.splitlines():
            parts = line.strip().split(",")
            try:
                vals.append((float(parts[0]), float(parts[1])))
            except (IndexError, ValueError):
                continue
        return vals

    try:
        duration = float(run(["-show_entries", "format=duration", "-of", "csv=p=0"]).strip())
    except ValueError:
        return None
    # Seeking past the end returns whichever packet the seek lands on, so a
    # window before the end is read and its latest packet taken.
    window = "%.3f%%+#4000" % max(0.0, duration - 15.0)
    edges = {}
    for stream, key in (("v:0", "v"), ("a:0", "a")):
        head, tail = packets(stream, "%+#40"), packets(stream, window)
        if not head or not tail:
            return None
        edges["first_" + key] = min(p for p, _ in head)
        edges["end_" + key] = max(p + d for p, d in tail)
        edges["packet_" + key] = max(d for _, d in head + tail)
    edges["duration"] = duration
    return edges


def clock(path):
    # The recorded time when one is known -- a camcorder's own 00217.MTS name
    # has no clock in it -- and otherwise the clock in a by-day link name.
    recorded = RECORDED.get(path)
    if recorded:
        m = re.search(r"(\d{2}):(\d{2}):(\d{2})$", recorded)
        if m:
            h, mi, sec = (int(x) for x in m.groups())
            return h * 3600 + mi * 60 + sec
    m = re.search(r"sony\.[0-9]{8}-([0-9]{2})([0-9]{2})([0-9]{2})\.", path)
    if not m:
        return None
    h, mi, sec = (int(x) for x in m.groups())
    return h * 3600 + mi * 60 + sec


report_path = sys.argv[1]
RECORDED = {}
try:
    with open(sys.argv[2], encoding="utf-8") as fh:
        for line in fh:
            path, _, value = line.rstrip("\n").partition("\t")
            if path and value:
                RECORDED[path] = value
except OSError:
    pass
paths = sys.argv[3:]
info = {p: probe(p) for p in paths}
groups = [[paths[0]]] if paths else []
for prev, nxt in zip(paths, paths[1:]):
    a, b = info[prev], info[nxt]
    continues = False
    if a and b:
        frame = max(a["packet_v"], b["packet_v"])
        timeline = (abs(b["first_v"] - a["end_v"]) <= frame and
                    abs(b["first_a"] - a["end_a"]) <= frame)
        ca, cb = clock(prev), clock(nxt)
        metadata = (ca is not None and cb is not None and
                    abs((cb - ca) - a["duration"]) <= CLOCK_TOLERANCE)
        continues = timeline and metadata
    if continues:
        groups[-1].append(nxt)
    else:
        groups.append([nxt])
# Completeness belongs to the recording, not the file. A piece of a spanned
# recording legitimately ends with picture whose sound sits in the next piece,
# so only the rejoined whole can say whether any audio is really missing.
with open(report_path, "w") as fh:
    for g in groups:
        head, tail = info[g[0]], info[g[-1]]
        if not head or not tail:
            continue
        video_span = tail["end_v"] - head["first_v"]
        audio_span = tail["end_a"] - head["first_a"]
        shortfall_tolerance = tail["packet_v"] + tail["packet_a"]
        if video_span - audio_span > shortfall_tolerance:
            fh.write("%s\t%.3f\t%.3f\t%.0f\n"
                     % (g[0].rsplit("/", 1)[-1], video_span, audio_span,
                        (video_span - audio_span) * 1000))

for g in groups:
    print("\t".join(g))
PY
) || die "could not group source files into recordings"
(( ${#recording_groups[@]} > 0 )) || die "could not group source files into recordings"

reassembled_files=()
recording_index=0
spanned_recordings=0
for group_line in "${recording_groups[@]}"; do
    IFS=$'\t' read -r -a group_pieces <<< "$group_line"
    if (( ${#group_pieces[@]} == 1 )); then
        reassembled_files+=("${group_pieces[0]}")
        continue
    fi
    recording_index=$((recording_index + 1))
    spanned_recordings=$((spanned_recordings + 1))
    if [[ -z $join_dir ]]; then
        mkdir -p -- "$join_root" || die "could not create work area: $join_root"
        join_dir=$(mktemp -d "${join_root}/daily_avchd_join.XXXXXX") || \
            die "could not create work area under $join_root"
    fi
    recording_dir="$join_dir/recording_${recording_index}"
    mkdir -p -- "$recording_dir"
    # The pieces are one MPEG-TS stream cut in two, carrying the same PIDs and
    # consecutive timestamps, so appending them restores the original bytes and
    # timestamps exactly. Re-muxing would renumber the timeline instead.
    joined_file="$recording_dir/$(basename -- "${group_pieces[0]}")"
    cat -- "${group_pieces[@]}" > "$joined_file" || \
        die "could not rejoin filesystem-spanned pieces into $joined_file"
    printf '  Rejoined %d pieces into one recording: %s\n' \
        "${#group_pieces[@]}" "$(basename -- "${group_pieces[0]}")"
    for piece in "${group_pieces[@]}"; do
        printf '    %s\n' "$(basename -- "$piece")"
    done
    reassembled_files+=("$joined_file")
done
if (( spanned_recordings > 0 )); then
    printf '  %d recording(s) rejoined; %d clip(s) total\n' \
        "$spanned_recordings" "${#reassembled_files[@]}"
else
    printf '  No filesystem-spanned recordings found; %d clip(s)\n' "${#reassembled_files[@]}"
fi
source_files=("${reassembled_files[@]}")
if [[ -s $recording_spans ]]; then
    while IFS=$'\t' read -r recording_name video_span audio_span shortfall_ms; do
        printf '  [REVIEW] %s: audio covers %ss of %ss picture (%s ms short)\n' \
            "$recording_name" "$audio_span" "$video_span" "$shortfall_ms"
    done < "$recording_spans"
else
    printf '  Audio covers the full picture of every recording\n'
fi

concat_file="$work_dir/inputs.ffconcat"
metadata_file="$work_dir/chapters.ffmetadata"
chapter_table="$work_dir/chapters.tsv"
printf 'ffconcat version 1.0\n' > "$concat_file"
printf 'FFMETADATA1\n' > "$metadata_file"
: > "$chapter_table"

cumulative_us=0
chapter_count=0
resolution_summary=""
for source_file in "${source_files[@]}"; do
    source_name=$(basename -- "$source_file")
    # The chapter label is when the clip was recorded. In recursive mode that is
    # already resolved from the camera's own record, and it is what decided the
    # day, so the label must be the same value; a camcorder's 00217.MTS name
    # carries no time to derive it from in any case.
    if [[ -n ${CAP_RESOLVED[$source_file]:-} ]]; then
        recording_day=${CAP_RESOLVED[$source_file]:0:4}${CAP_RESOLVED[$source_file]:5:2}${CAP_RESOLVED[$source_file]:8:2}
        recording_time=${CAP_RESOLVED[$source_file]:11:2}${CAP_RESOLVED[$source_file]:14:2}${CAP_RESOLVED[$source_file]:17:2}
    else
        [[ $source_name =~ ^sony\.([0-9]{8})-([0-9]{6})\.([0-9]+)\.[Mm][Tt][Ss]$ ]] || \
            die "unexpected filename: $source_name"
        recording_day=${BASH_REMATCH[1]}
        recording_time=${BASH_REMATCH[2]}
        [[ $recording_day == "$day_name" ]] || die "$source_name does not match day $day_name"
    fi

    # Some filesystem-spanned AVCHD pieces begin before the next repeated SPS;
    # ffprobe still returns complete stream metadata but emits decoder chatter.
    probe=$(ffprobe -v error -show_streams -show_format -of json "$source_file" 2>/dev/null) || \
        die "ffprobe failed: $source_file"
    values=$(python3 /dev/fd/3 "$source_file" 3<<'PY' <<<"$probe"
import json, sys
p = sys.argv[1]
d = json.load(sys.stdin)
v = [s for s in d.get("streams", []) if s.get("codec_type") == "video"]
a = [s for s in d.get("streams", []) if s.get("codec_type") == "audio"]
if len(v) != 1 or len(a) != 1:
    raise SystemExit(f"{p}: expected exactly one video and one audio stream")
v, a = v[0], a[0]
width, height = v.get("width"), v.get("height")
sar = v.get("sample_aspect_ratio") or "unknown"
if v.get("codec_name") != "h264" or height != 1080 or (width, sar) not in ((1920, "1:1"), (1440, "4:3")):
    raise SystemExit(f"{p}: unsupported video layout: {v.get('codec_name')} {width}x{height} SAR {sar}")
if v.get("field_order") not in ("tt", "tb"):
    raise SystemExit(f"{p}: expected top-field-first interlacing, found {v.get('field_order')}")
if a.get("codec_name") != "ac3" or a.get("sample_rate") != "48000" or a.get("channels") != 6:
    raise SystemExit(f"{p}: expected AC-3 5.1 at 48 kHz")
duration = d.get("format", {}).get("duration") or v.get("duration")
if not duration or float(duration) <= 0:
    raise SystemExit(f"{p}: no usable duration")
print(f"{width}x{height}")
print(f"{float(duration):.6f}")
PY
) || die "unsupported or unreadable streams in: $source_file"
    resolution=$(sed -n '1p' <<< "$values")
    duration=$(sed -n '2p' <<< "$values")
    [[ " $resolution_summary " == *" $resolution "* ]] || resolution_summary+="${resolution_summary:+, }$resolution"

    escaped_path=${source_file//\'/\'\\\'\'}
    printf "file '%s'\n" "$escaped_path" >> "$concat_file"
    duration_us=$(awk -v d="$duration" 'BEGIN {printf "%.0f", d*1000000}')
    title="${recording_day:0:4}-${recording_day:4:2}-${recording_day:6:2} ${recording_time:0:2}:${recording_time:2:2}:${recording_time:4:2}"
    printf '%s\t%s\t%s\n' "$cumulative_us" "$duration_us" "$title" >> "$chapter_table"
    cumulative_us=$((cumulative_us + duration_us))
    ((chapter_count += 1))
done

while IFS=$'\t' read -r start_us duration_us title; do
    end_us=$((start_us + duration_us))
    printf '\n[CHAPTER]\nTIMEBASE=1/1000000\nSTART=%s\nEND=%s\ntitle=%s\n' \
        "$start_us" "$end_us" "$title" >> "$metadata_file"
done < "$chapter_table"

total_duration=$(awk -v us="$cumulative_us" 'BEGIN {printf "%.3f", us/1000000}')
# ffmpeg forces the first picture whose time is at or after each time given,
# compared exactly. Each clip's start is given half an output picture early,
# so the picture forced is the one nearest the start. A clip's container
# duration need not end on a picture, so a start given as is could force the
# picture after the nearest one.
half_picture=$(awk -v rate="$output_rate" 'BEGIN {split(rate, r, "/"); printf "%.9f", r[2] / r[1] / 2}')
force_keyframes=$(awk -F '\t' -v half="$half_picture" \
    'NR>1 {printf "%s%.6f", sep, $1/1000000 - half; sep=","}' "$chapter_table")
# setparams labels the pictures BT.709 without changing them, and libx264
# writes the labels it finds on the pictures. ffmpeg's output -colorspace
# would convert the picture to that matrix instead, which for an unlabelled
# source means from BT.601, and its -color_primaries and -color_trc are not
# written by libx264.
video_filter="setpts=PTS-STARTPTS,bwdif=mode=${deint_mode}:parity=tff:deint=all,scale=1920:1080:flags=lanczos,setsar=1,format=yuv420p"
video_filter+=",setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709"
filter_complex=""
concat_inputs=""
for ((input_index=0; input_index < ${#source_files[@]}; input_index++)); do
    filter_complex+="[${input_index}:v:0]${video_filter}[v${input_index}];"
    filter_complex+="[${input_index}:a:0]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a${input_index}];"
    concat_inputs+="[v${input_index}][a${input_index}]"
done
filter_complex+="${concat_inputs}concat=n=${#source_files[@]}:v=1:a=1[vout][aout]"

printf '\nDaily Sony AVCHD distribution plan\n'
printf '  Source day:     %s\n' "$day_dir"
printf '  Source files:   %d\n' "${#source_files[@]}"
printf '  Input sizes:    %s\n' "$resolution_summary"
printf '  Duration:       %ss\n' "$total_duration"
printf '  Chapters:       %d (one per camera clip)\n' "$chapter_count"
printf '  Output:         %s\n' "$output_file"
printf '  Log:            %s\n' "$log_file"
printf '  Video:          1920x1080 H.264, CRF %s, preset %s, yuv420p\n' "$crf" "$preset"
printf '  CPU threads:    %d of %d available logical CPUs\n' "$threads" "$logical_cpus"
printf '  Deinterlace:    top-field-first bwdif mode=%d (%s)\n' "$deint_mode" "$output_fps_label"
printf '  Colorimetry:    BT.709\n'
printf '  Audio:          %s at %s\n\n' "$audio_layout" "$audio_bitrate"

if $dry_run; then
    printf 'Chapter plan:\n'
    while IFS=$'\t' read -r start_us _ title; do
        awk -v us="$start_us" -v title="$title" 'BEGIN {
            s=us/1000000; h=int(s/3600); m=int((s-h*3600)/60); x=s-h*3600-m*60;
            printf "  %02d:%02d:%06.3f  %s\n", h,m,x,title
        }'
    done < "$chapter_table"
    exit 0
fi

[[ ! -e $output_file || $force == true ]] || die "output exists (use --force): $output_file"
if ! $assume_yes; then
    [[ -t 0 ]] || die "confirmation requires a terminal; use --yes"
    read -r -p 'Create this distribution MP4? [y/N] ' answer </dev/tty
    [[ $answer =~ ^[Yy]$ ]] || { printf 'Cancelled.\n'; exit 0; }
fi

mkdir -p -- "$(dirname -- "$output_file")"
temp_output=$(mktemp "$(dirname -- "$output_file")/.daily_sony_distribution.XXXXXX.mp4")
# The HDR-SR12 MPEG-TS stream contains one video packet per interlaced field.
# Counting packets is therefore both exact and far faster than decoding every
# source frame in a separate pre-pass. ffprobe may repeat the value through the
# MPEG-TS program table, so consume only its first result.
printf 'Counting source video packets for frame verification...\n'
source_packet_probe=$(ffprobe -v error -f concat -safe 0 -i "$concat_file" \
    -select_streams v:0 -count_packets -show_entries stream=nb_read_packets \
    -of default=nw=1:nk=1 2>/dev/null) || die "could not count source video packets"
source_packets=$(sed -n '1p' <<< "$source_packet_probe")
[[ $source_packets =~ ^[0-9]+$ ]] || die "could not count source video packets"
ffmpeg_command=(
    ffmpeg -hide_banner -nostdin -y -fflags +genpts
)
for source_file in "${source_files[@]}"; do
    ffmpeg_command+=( -i "$source_file" )
done
metadata_input_index=${#source_files[@]}
ffmpeg_command+=(
    -f ffmetadata -i "$metadata_file"
    -filter_complex "$filter_complex"
    -map '[vout]' -map '[aout]'
    -map_metadata "$metadata_input_index" -map_chapters "$metadata_input_index"
    -c:v libx264 -threads "$threads" -crf "$crf" -preset "$preset" -profile:v high -level:v 4.2
    -c:a aac -b:a "$audio_bitrate" -ac "$output_channels"
    -movflags +faststart
    # Where a clip's timestamps leave a gap before the next, constant frame
    # rate repeats the last picture to fill it. Without this, FFmpeg gives that
    # picture the longer duration instead, and the MP4 is no longer constant
    # rate. The frame-count check below allows the repeats as boundary padding.
    -fps_mode cfr
)
[[ -z $force_keyframes ]] || ffmpeg_command+=( -force_key_frames "$force_keyframes" )
ffmpeg_command+=( "$temp_output" )
ffmpeg_diagnostics="$work_dir/ffmpeg.stderr"
if ! "${ffmpeg_command[@]}" 2>&1 | tee "$ffmpeg_diagnostics"; then
    die "FFmpeg encoding failed"
fi
encode_complete=true

actual_chapters=$(ffprobe -v error -show_entries chapter=id -of csv=p=0 "$temp_output" | wc -l)
actual_video=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,width,height,sample_aspect_ratio,pix_fmt,avg_frame_rate \
    -of default=nw=1:nk=1 "$temp_output" | paste -sd, -)
actual_audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,channels -of default=nw=1:nk=1 "$temp_output" | paste -sd, -)
actual_colour=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=color_space,color_transfer,color_primaries \
    -of default=nw=1:nk=1 "$temp_output" | paste -sd, -)
actual_frames=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$temp_output")
if (( deint_mode == 1 )); then
    source_derived_frames=$source_packets
else
    (( source_packets % 2 == 0 )) || die "odd source field-packet count: $source_packets"
    source_derived_frames=$((source_packets / 2))
fi
# MPEG-TS format durations include small timestamp tails at clip boundaries.
# FFmpeg's constant-frame-rate MP4 output may fill those tails with a repeated
# frame to retain the source/audio timeline. Require every source-derived frame,
# but permit no more than the duration-implied ceiling and two padding frames
# per source clip. This catches actual loss and unbounded duplication without
# rejecting legitimate CFR boundary padding (reported by FFmpeg as dup=N).
timeline_ceiling=$(awk -v us="$cumulative_us" -v rate="$output_rate" 'BEGIN {
    split(rate, r, "/"); frames=(us/1000000)*(r[1]/r[2]); print int(frames+0.5)
}')
# Source durations are rounded to microseconds, while FFmpeg makes its CFR
# decision from the original timestamps.  Permit the single endpoint frame
# that can straddle the rounded duration; all other padding remains bounded by
# the per-clip allowance below.
timeline_ceiling=$((timeline_ceiling + 1))
padding_ceiling=$((source_derived_frames + chapter_count * 2))
(( timeline_ceiling < source_derived_frames )) && timeline_ceiling=$source_derived_frames
(( timeline_ceiling < padding_ceiling )) && padding_ceiling=$timeline_ceiling
[[ $actual_chapters -eq $chapter_count ]] || die "chapter verification failed: expected $chapter_count, found $actual_chapters"
[[ $actual_video == h264,1920,1080,1:1,yuv420p,"$output_rate" ]] || die "video verification failed: $actual_video"
[[ $actual_colour == bt709,bt709,bt709 ]] || \
    die "colour verification failed: expected bt709 for matrix, transfer and primaries, found ${actual_colour:-none}"
[[ $actual_audio == aac,"$output_channels" ]] || die "audio verification failed: $actual_audio"
[[ $actual_frames =~ ^[0-9]+$ ]] || die "could not count output frames"
# Each clip after the first starts on a keyframe: the picture nearest its
# chapter start, so within half an output picture of it, with 2 ms more
# for timestamp rounding.
if [[ -n "$force_keyframes" ]]; then
    keyframe_tolerance=$(awk -v half="$half_picture" 'BEGIN {printf "%.6f", half + 0.002}')
    missing_keyframes=$(awk -F '[,\t]' -v tolerance="$keyframe_tolerance" '
        FILENAME == ARGV[1] { if ($2 ~ /K/ && $1 ~ /^[0-9]+([.][0-9]+)?$/) key[++n] = $1; next }
        FNR > 1 {
            start = $1 / 1000000; found = 0
            for (i = 1; i <= n && !found; i++) { d = key[i] - start; if (d < 0) d = -d; found = (d <= tolerance) }
            if (!found) printf " %.6fs", start
        }' <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags \
            -of csv=p=0 "$temp_output") "$chapter_table")
    [[ -z "$missing_keyframes" ]] || \
        die "keyframe verification failed: no keyframe within ${keyframe_tolerance}s of the clip start(s) at${missing_keyframes}"
    printf 'Clip keyframes OK: %d clip start(s), each within %ss.\n' "$((chapter_count - 1))" "$keyframe_tolerance"
fi
needs_decode_check=false
decode_check_reason=""
if (( actual_frames < source_derived_frames || actual_frames > padding_ceiling )); then
    needs_decode_check=true
    decode_check_reason="packet-based frame check did not match"
fi
if grep -Eqi 'non-existing PPS|decode_slice_header error|no frame!|Missing reference picture|error while decoding|corrupt decoded frame' \
        "$ffmpeg_diagnostics"; then
    needs_decode_check=true
    if [[ -n $decode_check_reason ]]; then
        decode_check_reason+="; decoder errors were also reported"
    else
        decode_check_reason="decoder errors were reported even though the aggregate frame count matched"
    fi
fi
if $needs_decode_check; then
    printf 'Counting decodable source frames: %s...\n' "$decode_check_reason"
    decoded_source_frames=0
    nominal_source_frames=0
    for source_file in "${source_files[@]}"; do
        decode_probe=$(ffprobe -v quiet -select_streams v:0 -count_packets -count_frames \
            -show_entries stream=nb_read_packets,nb_read_frames \
            -of default=nw=1 -- "$source_file") || \
            die "could not count decodable frames: $source_file"
        clip_packets=$(sed -n 's/^nb_read_packets=//p' <<< "$decode_probe" | sed -n '1p')
        clip_decoded=$(sed -n 's/^nb_read_frames=//p' <<< "$decode_probe" | sed -n '1p')
        [[ $clip_packets =~ ^[0-9]+$ && $clip_decoded =~ ^[0-9]+$ ]] || \
            die "invalid decoded-frame count for: $source_file"
        if (( deint_mode == 1 )); then
            clip_nominal=$clip_packets
            clip_decoded_output=$((clip_decoded * 2))
        else
            clip_nominal=$((clip_packets / 2))
            clip_decoded_output=$clip_decoded
        fi
        nominal_source_frames=$((nominal_source_frames + clip_nominal))
        decoded_source_frames=$((decoded_source_frames + clip_decoded_output))
        if (( clip_decoded_output < clip_nominal )); then
            printf '  Decode loss: %s: %d nominal, %d decodable output frames (%d unavailable)\n' \
                "$(basename -- "$source_file")" "$clip_nominal" "$clip_decoded_output" \
                "$((clip_nominal - clip_decoded_output))"
        fi
    done
    # With damaged/missing opening pictures, CFR timestamp repair can legitimately
    # fill more than the normal per-clip boundary allowance.  The source timeline
    # remains the hard ceiling, while successfully decoded pictures are the floor.
    decoded_padding_ceiling=$timeline_ceiling
    (( decoded_padding_ceiling < decoded_source_frames )) && decoded_padding_ceiling=$decoded_source_frames
    if (( actual_frames >= decoded_source_frames && actual_frames <= decoded_padding_ceiling )); then
        unavailable_frames=$((nominal_source_frames - decoded_source_frames))
        if (( unavailable_frames > 0 )); then
            printf 'WARNING: %d nominal source frame(s) were not decodable; validating against %d decodable frames.\n' \
                "$unavailable_frames" "$decoded_source_frames"
        fi
        source_derived_frames=$decoded_source_frames
        padding_ceiling=$decoded_padding_ceiling
    else
        die "frame-count verification failed: packet expectation ${source_derived_frames}-${padding_ceiling}, decoded expectation ${decoded_source_frames}-${decoded_padding_ceiling}, found $actual_frames"
    fi
fi
padding_frames=$((actual_frames - source_derived_frames))
if (( padding_frames > 0 )); then
    printf 'Frame count: verified (%d source-derived + %d CFR boundary-padding = %d)\n' \
        "$source_derived_frames" "$padding_frames" "$actual_frames"
else
    printf 'Frame count: verified (%d; no boundary padding)\n' "$actual_frames"
fi

chmod 0644 -- "$temp_output"
mv -f -- "$temp_output" "$output_file"
temp_output=""
printf 'Created and verified: %s\n' "$output_file"
run_manifest_append "$run_dir" videos "$(python3 -c '
import json, os, sys
run_dir, path, chapters = sys.argv[1], sys.argv[2], sys.argv[3]
print(json.dumps({"path": os.path.relpath(path, run_dir),
                  "detail": "%s chapter(s)" % chapters}))' \
    "$run_dir" "$output_file" "$chapter_count")" || die "could not record run video"
rm -rf -- "$work_dir"
work_dir=""
[[ -z $join_dir ]] || rm -rf -- "$join_dir"
join_dir=""
done

if $owns_run; then
    run_manifest_finish "$run_dir" || die "could not finalise run manifest"
fi
printf 'Finished: %s\n' "$(date --iso-8601=seconds)"
printf 'Log: %s\n' "$log_file"
trap - EXIT INT TERM
rmdir -- "$run_work_root" 2>/dev/null || true
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # Complete parsing before a long encode begins.
