#!/usr/bin/env bash
# Create one non-AI distribution MP4 from the DV recordings in a day directory.
# Source-file boundaries become embedded chapters named from recording times.

VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage: create_daily_dv_distribution.sh [OPTIONS] DAY_DIR
       create_daily_dv_distribution.sh [OPTIONS] --input-root DIR

Create chaptered, non-AI distribution MP4s from Digital8 captures.

With DAY_DIR, the supported DV captures directly inside it become one day's
MP4, ordered by the recording timestamp in each filename, regardless of tape
ID. Accepted filenames are dv.*.avi, dv.*.dv, and the raw
TAPE_ID_YYYY.MM.DD_HH-MM-SS.dv names written by capture_tape.sh (dots between
clock fields and numeric segment suffixes are also accepted).
For both containers, the embedded DV frame payload is
extracted and joined before it is decoded. Its interleaved audio is therefore
kept on the same DV frames as its pictures; an AVI wrapper's separate audio
stream and timestamps do not participate in assembly.

With --input-root, the tree is searched recursively and every capture is
placed on the day the camcorder recorded it, read from the DV subcode on the
tape. One MP4 is written per day into the run. Use --dry-run first to check
the grouping before encoding anything.

Options:
      --run-dir DIR       Write into an existing run directory instead of
                           creating one. Used by a batch driver that owns the
                           run; the manifest is then the driver's to finish.
      --run-id ID         Name the run explicitly. Default:
                           <YYYYMMDD-HHMMSS>_dv-<day>, or _dv-recursive with
                           --input-root.
  -o, --output FILE       Output MP4. Default: <run>/videos/<day>.mp4 under
                           ~/VideoPreservation/non-ai. Names one file, so it is
                           not accepted with --input-root; use --output-dir.
      --log FILE          Write the complete run log to FILE. Default:
                           <run>/run.log.
      --input-root DIR    Search DIR recursively for supported DV captures and
                          group them by resolved recording time. Within each
                          day, captures play in recording-time order.
                          Mutually exclusive with DAY_DIR.
      --group-by WHAT     How captures are divided into days, with
                          --input-root:
                            recording-time  each capture's own resolved
                                            recording time (default)
                            directory       the enclosing YYYYMMDD[_Description]
                                            directory, so an archive already
                                            sorted by hand keeps its sorting
      --time-source WHAT  Which timestamp is authoritative:
                            auto     the capture filename, cross-checked
                                     against the DV subcode (default)
                            subcode  the camcorder's DV subcode; a missing or
                                     conflicting subcode is an anomaly
      --on-anomaly WHAT   What to do when the filename and the DV subcode
                          disagree, or neither gives a time:
                            ask             prompt (default; with no terminal
                                            the run stops rather than guessing)
                            use-filename    the filename time
                            prefer-subcode  the tape time where it can be read
                            skip            leave those captures out
                            abort           stop
      --day YYYYMMDD      With --input-root, encode only this day. Repeatable.
      --crf N             H.264 CRF. Default: 20.
      --preset NAME       x264 preset. Default: slower.
      --audio-bitrate N   AAC bitrate. Default: 192k.
      --threads N         Maximum FFmpeg/x264 threads. Default: half of the
                          available logical CPUs, with a minimum of 4.
      --mode0             Frame-rate deinterlacing (~29.97 fps) instead of the
                          default field-rate deinterlacing (~59.94 fps).
      --mask N            Black out N bottom source pixels. Default: 0.
      --dry-run           Probe inputs and show the complete plan without encoding.
  -y, --yes               Do not ask for confirmation.
  -f, --force             Replace an existing output after a successful encode.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

The source files must have matching DV video and audio stream layouts. A day
with incompatible sample rates, or whose files disagree on layout, is rejected
rather than silently altering an unexpected stream.

DV's 12-bit four-channel mode records two stereo pairs, the second normally an
unused dub track of digital silence. Such files are accepted when exactly one
pair carries audio, and that pair is used; the choice is reported. A file with
content on more than one pair, or none, is rejected rather than guessed at.

Examples:
  create_daily_dv_distribution.sh /archive/Digital8/20060422
  create_daily_dv_distribution.sh --dry-run /archive/Digital8/20060422
  create_daily_dv_distribution.sh --crf 21 --yes ./20060422
EOF
}

{
main() {
    set -euo pipefail

    die() {
        printf '[ERROR] %s\n' "$*" >&2
        exit 1
    }
    usage_error() {
        printf '[ERROR] %s\n' "$*" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2
    }
    require_value() {
        (( $# >= 2 )) || usage_error "$1 requires a value"
    }

    # Peak level below which an audio stream counts as carrying nothing. DV's
    # unused dub track is digital silence and measures around -91 dB, so -60
    # leaves a wide margin over any stream with real content while staying far
    # below the level of genuinely quiet recorded audio.
    local silence_floor_db=-60
    # Describe the audio pairs carried inside a capture's DV video packets.
    # One frame is enough for the DV demuxer to expose their formats. Reading
    # the AVI audio streams here would make the wrapper authoritative again.
    probe_embedded_audio() {
        local file=$1
        ffmpeg -v error -nostdin -i "$file" -map 0:v:0 -frames:v 1 \
            -c:v copy -an -sn -dn -f data - |
            ffprobe -v error -f dv -show_streams -of json - |
            python3 -c '
import json, sys
audio = [s for s in json.load(sys.stdin).get("streams", [])
         if s.get("codec_type") == "audio"]
print(len(audio))
for a in audio:
    channels = a.get("channels")
    layout = a.get("channel_layout") or ""
    if layout in ("", "unknown"):
        layout = {1: "mono", 2: "stereo"}.get(
            channels, f"{channels}ch" if channels else "")
    print("|".join(str(x) for x in (
        a.get("codec_name", ""), a.get("sample_rate", ""),
        channels or "", layout)))
'
    }

    # True when an audio pair embedded in the DV frames has any content above
    # the silence floor. The whole pair is scanned rather than a sample: a dub
    # track can be silent for minutes and then not be. The first ffmpeg copies
    # only DV video-packet payloads; the second demuxes audio from those frames.
    embedded_audio_stream_has_sound() {
        local file=$1 rel=$2 peak
        peak=$(ffmpeg -v error -nostdin -i "$file" -map 0:v:0 \
            -c:v copy -an -sn -dn -f data - |
            ffmpeg -hide_banner -nostdin -f dv -i - -map "0:a:$rel" \
            -af volumedetect -f null - 2>&1 |
            sed -n 's/.*max_volume: *\(-\?[0-9.]*\) dB.*/\1/p' | tail -1)
        [[ -n "$peak" ]] || die "could not measure embedded DV audio level: $file (a:$rel)"
        awk -v p="$peak" -v f="$silence_floor_db" 'BEGIN { exit (p > f) ? 0 : 1 }'
    }

    # Presentation span of one audio stream, from its packet PTS and duration.
    # This is used only as a final gross-integrity gate: the AAC encoder may add
    # codec padding, but it must not turn a few seconds of embedded DV audio
    # into minutes because two container time bases were accidentally joined.
    audio_packet_span() {
        local file=$1 stream=$2
        ffprobe -v error -select_streams "$stream" -show_packets \
            -show_entries packet=pts_time,duration_time -of csv=p=0 "$file" |
            awk -F, '
                $1 != "" && $1 != "N/A" {
                    start = $1 + 0
                    duration = ($2 == "" || $2 == "N/A") ? 0 : $2 + 0
                    end = start + duration
                    if (!seen || start < first) first = start
                    if (!seen || end > last) last = end
                    seen = 1
                }
                END {
                    if (!seen) exit 1
                    printf "%.9f\n", last - first
                }'
    }

    local -a original_args=("$@")
    local -a day_filter=()
    local input_root=""
    local script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    # shellcheck source=../lib/run_lib.sh
    source "${script_dir}/../lib/run_lib.sh" || die "could not load lib/run_lib.sh"
    # shellcheck source=../lib/capture_grouping.sh
    source "${script_dir}/../lib/capture_grouping.sh" || \
        die "could not load lib/capture_grouping.sh"
    CAP_FORMAT=dv
    local time_source_label=auto

    local preservation_root
    preservation_root=$(run_preservation_root)
    local run_dir="" run_id="" log_file=""
    local owns_run=true
    local output_file="" output_dir_override=""
    local crf=20
    local preset="slower"
    local audio_bitrate="192k"
    # Half the machine by default, as create_daily_avchd_distribution.sh does:
    # a day is a long encode and leaving cores free keeps the box usable. Left
    # to itself x264 takes about 1.5x the physical cores.
    local logical_cpus threads
    logical_cpus=$(nproc)
    threads=$(( logical_cpus / 2 ))
    (( threads >= 4 )) || threads=4
    local deint_mode=1
    local mask=0
    local dry_run=false
    local assume_yes=false
    local force=false
    local day_dir=""

    while (( $# > 0 )); do
        case "$1" in
            -o|--output)
                require_value "$@"; output_file="$2"; shift 2 ;;
            --output-dir) require_value "$@"; output_dir_override=$2; shift 2 ;;
            --output-dir=*) output_dir_override=${1#*=}; shift ;;
            --output=*) output_file="${1#*=}"; shift ;;
            --input-root)
                require_value "$@"; input_root="$2"; shift 2 ;;
            --input-root=*) input_root="${1#*=}"; shift ;;
            --group-by)
                require_value "$@"
                case "$2" in
                    recording-time|directory) CAP_GROUP_BY="$2" ;;
                    *) usage_error "--group-by must be recording-time or directory" ;;
                esac; shift 2 ;;
            --group-by=*)
                case "${1#*=}" in
                    recording-time|directory) CAP_GROUP_BY="${1#*=}" ;;
                    *) usage_error "--group-by must be recording-time or directory" ;;
                esac; shift ;;
            --time-source)
                require_value "$@"
                case "$2" in
                    auto)    CAP_TIME_SOURCE=auto; time_source_label=auto ;;
                    subcode) CAP_TIME_SOURCE=embedded; time_source_label=subcode ;;
                    *) usage_error "--time-source must be auto or subcode" ;;
                esac; shift 2 ;;
            --time-source=*)
                case "${1#*=}" in
                    auto)    CAP_TIME_SOURCE=auto; time_source_label=auto ;;
                    subcode) CAP_TIME_SOURCE=embedded; time_source_label=subcode ;;
                    *) usage_error "--time-source must be auto or subcode" ;;
                esac; shift ;;
            --on-anomaly)
                require_value "$@"
                case "$2" in
                    prefer-subcode)              CAP_ON_ANOMALY=prefer-embedded ;;
                    ask|use-filename|skip|abort) CAP_ON_ANOMALY="$2" ;;
                    *) usage_error "--on-anomaly must be ask, use-filename, prefer-subcode, skip or abort" ;;
                esac; shift 2 ;;
            --on-anomaly=*)
                case "${1#*=}" in
                    prefer-subcode)              CAP_ON_ANOMALY=prefer-embedded ;;
                    ask|use-filename|skip|abort) CAP_ON_ANOMALY="${1#*=}" ;;
                    *) usage_error "--on-anomaly must be ask, use-filename, prefer-subcode, skip or abort" ;;
                esac; shift ;;
            --day)
                require_value "$@"
                [[ "$2" =~ ^[0-9]{8}$ ]] || usage_error "--day must be YYYYMMDD: $2"
                day_filter+=("$2"); shift 2 ;;
            --day=*)
                [[ "${1#*=}" =~ ^[0-9]{8}$ ]] || usage_error "--day must be YYYYMMDD: ${1#*=}"
                day_filter+=("${1#*=}"); shift ;;
            --run-dir)
                require_value "$@"; run_dir="$2"; shift 2 ;;
            --run-dir=*) run_dir="${1#*=}"; shift ;;
            --run-id)
                require_value "$@"; run_id="$2"; shift 2 ;;
            --run-id=*) run_id="${1#*=}"; shift ;;
            --log)
                require_value "$@"; log_file="$2"; shift 2 ;;
            --log=*) log_file="${1#*=}"; shift ;;
            --crf)
                require_value "$@"; crf="$2"; shift 2 ;;
            --crf=*) crf="${1#*=}"; shift ;;
            --preset)
                require_value "$@"; preset="$2"; shift 2 ;;
            --preset=*) preset="${1#*=}"; shift ;;
            --audio-bitrate)
                require_value "$@"; audio_bitrate="$2"; shift 2 ;;
            --audio-bitrate=*) audio_bitrate="${1#*=}"; shift ;;
            --threads)
                require_value "$@"; threads="$2"; shift 2 ;;
            --threads=*) threads="${1#*=}"; shift ;;
            --mode0) deint_mode=0; shift ;;
            --mask)
                require_value "$@"; mask="$2"; shift 2 ;;
            --mask=*) mask="${1#*=}"; shift ;;
            --dry-run) dry_run=true; shift ;;
            -y|--yes) assume_yes=true; shift ;;
            -f|--force) force=true; shift ;;
            -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
            -h|--help) usage; exit 0 ;;
            --)
                shift
                (( $# == 1 )) || usage_error "exactly one DAY_DIR is required"
                [[ -z "$day_dir" ]] || usage_error "unexpected argument: $1"
                day_dir="$1"; shift ;;
            -*) usage_error "unknown option: $1" ;;
            *)
                [[ -z "$day_dir" ]] || usage_error "unexpected argument: $1"
                day_dir="$1"; shift ;;
        esac
    done

    [[ -n "$day_dir" || -n "$input_root" ]] || \
        usage_error "DAY_DIR or --input-root is required"
    [[ "$crf" =~ ^([0-9]|[1-4][0-9]|5[0-1])$ ]] || usage_error "--crf must be from 0 through 51"
    [[ "$mask" =~ ^[0-9]+$ ]] || usage_error "--mask must be a non-negative integer"
    (( mask % 2 == 0 )) || usage_error "--mask must be even for YUV 4:2:0 output"
    [[ "$audio_bitrate" =~ ^[0-9]+[kKmM]?$ ]] || usage_error "invalid --audio-bitrate: $audio_bitrate"
    [[ "$threads" =~ ^[1-9][0-9]*$ ]] || usage_error "--threads must be a positive integer"
    case "$preset" in
        ultrafast|superfast|veryfast|faster|fast|medium|slow|slower|veryslow|placebo) ;;
        *) usage_error "invalid --preset: $preset" ;;
    esac

    local command_name
    for command_name in ffmpeg ffprobe python3; do
        command -v "$command_name" >/dev/null 2>&1 || \
            die "required command not found: $command_name"
    done

    # Two ways in. A day directory is the classic form: the operator has already
    # decided which captures belong together and the directory name is the day.
    # An input root decides that from the tape instead, which is what makes a
    # tree nobody has sorted -- or one sorted by a filename that disagrees with
    # the camcorder -- usable without moving any files first.
    local day_name="" run_label=""
    if [[ -n "$input_root" ]]; then
        [[ -z "$day_dir" ]] || usage_error "give DAY_DIR or --input-root, not both"
        [[ -d "$input_root" ]] || die "input root not found: $input_root"
        if [[ -L "$input_root" && ! -e "$input_root" ]]; then
            die "input root is a broken symbolic link: $input_root"
        fi
        input_root=$(realpath "$input_root")
        run_label="dv-recursive"
    else
        [[ -n "$day_dir" ]] || usage_error "DAY_DIR or --input-root is required"
        (( ${#day_filter[@]} == 0 )) || usage_error "--day applies to --input-root"
        [[ -d "$day_dir" ]] || die "day directory not found: $day_dir"
        day_dir=$(realpath "$day_dir")
        day_name=$(basename -- "$day_dir")
        [[ "$day_name" =~ ^[0-9]{8}([_-].*)?$ ]] || \
            die "day directory name must begin with YYYYMMDD: $day_name"
        run_label="dv-${day_name}"
    fi

    local output_fps_label
    if (( deint_mode == 1 )); then
        output_fps_label="60fps"
    else
        output_fps_label="30fps"
    fi
    if [[ -z "$run_dir" ]]; then
        [[ -n "$run_id" ]] || run_id=$(run_make_id "$run_label")
        run_validate_id "$run_id" || exit 2
    run_dir="$(run_root "$preservation_root")/${run_id}"
    fi
    run_dir=$(readlink -m "$run_dir")
    preview_run=""
    if $dry_run; then
        if [[ -n "$input_root" ]]; then
            # A grouping plan is kept, not previewed and thrown away: two plans
            # are meant to be compared. Both settings are in the name because
            # both change which day a capture lands in -- --group-by directly,
            # and --time-source by deciding whether the filename or the tape
            # supplies the time that --group-by recording-time then groups on --
            # so neither may quietly replace the other. Anything else, including
            # a different --input-root, replaces the plan for its grouping and
            # time source; run.json inside records which command produced it.
            run_dir="${TMPDIR:-/tmp}/dv-day-plan-${CAP_GROUP_BY}-${time_source_label}"
            if [[ -e $run_dir ]]; then
                # A predictable name is the feature, and it is also what makes
                # it possible for something else to be sitting on this path.
                # Replace only what is recognisably a previous plan: a directory
                # that is empty or holds a run.json. Merging into a stale one is
                # not an option, because an earlier archive's sources and
                # exclusions would accumulate into this plan.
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
    local videos_dir
    videos_dir="${output_dir_override:-$(run_videos_dir "$run_dir")}"
    # In recursive mode the output name is not known until the captures have
    # been grouped, so each day names its own file inside the loop below. An
    # explicit --output names a single file and so belongs to a single day.
    if [[ -n "$input_root" ]]; then
        [[ -z "$output_file" ]] || \
            usage_error "--output names one file; with --input-root use --output-dir"
    elif [[ -z "$output_file" ]]; then
        output_file="${videos_dir}/${day_name}.mp4"
    fi
    [[ -z "$output_file" ]] || output_file=$(readlink -m "$output_file")
    if [[ -z "$log_file" ]]; then
        if $owns_run || [[ -n "$input_root" ]]; then
            log_file=$(run_log_path "$run_dir")
        else
            log_file="$(run_logs_dir "$run_dir")/${day_name}.log"
        fi
    fi
    log_file=$(readlink -m "$log_file")
    mkdir -p -- "$(dirname -- "$log_file")"
    exec > >(tee -a "$log_file") 2>&1
    printf 'Run:     %s\n' "$(basename -- "$run_dir")"
    printf 'Started: %s\n' "$(date --iso-8601=seconds)"
    printf 'Log:     %s\n' "$log_file"
    if $owns_run; then
        run_manifest_init "$run_dir" distribution "${0##*/}" "$preservation_root" \
            "${original_args[@]}" || die "could not write run manifest"
        run_manifest_set "$run_dir" settings "$(VPT_SETTING_DAY="$day_dir" VPT_SETTING_OUTPUT="$output_file" python3 -c '
import json, sys, os
print(json.dumps({"input": os.environ["VPT_SETTING_DAY"], "output": os.environ["VPT_SETTING_OUTPUT"], "kind": "dv", "source": "dv-original", "crf": int(sys.argv[1]),
                  "preset": sys.argv[2], "audio_bitrate": sys.argv[3],
                  "deinterlace_mode": int(sys.argv[4])}, sort_keys=True))' \
            "$crf" "$preset" "$audio_bitrate" "$deint_mode")" || \
            die "could not record run settings"
    fi
    run_manifest_append "$run_dir" sources \
        "$(run_json_string "${input_root:-$day_dir}")" || \
        die "could not record run source"

    # Which days this invocation will build, and which captures go into each.
    local -a day_labels=()
    if [[ -n "$input_root" ]]; then
        local -a discovered=()
        mapfile -d '' discovered < <(cap_discover "$input_root")
        (( ${#discovered[@]} > 0 )) || die "no supported DV capture files found under $input_root"
        printf 'Discovered %d capture(s) under %s\n' "${#discovered[@]}" "$input_root"
        cap_group_captures "$input_root" "${discovered[@]}" || exit 1
        # The plan and the manifest describing it live together, in the run
        # directory of a real run and in the plan directory of a dry run.
        local plan_tree="$run_dir/day-tree.txt"
        local plan_tsv="$run_dir/day-plan.tsv"
        cap_print_plan "$plan_tree" "$plan_tsv" || exit 1
        if (( ${#day_filter[@]} > 0 )); then
            local wanted keep
            for wanted in "${day_filter[@]}"; do
                keep=""
                for day_name in "${CAP_DAYS[@]}"; do
                    [[ ${day_name:0:8} == "$wanted" ]] && { keep=$day_name; break; }
                done
                [[ -n "$keep" ]] || die "--day $wanted is not among the discovered days"
                day_labels+=("$keep")
            done
        else
            day_labels=("${CAP_DAYS[@]}")
        fi
    else
        day_labels=("$day_name")
    fi

    if $dry_run && [[ -n "$input_root" ]]; then
        printf '\nDry-run results were written to: %s\n' "$run_dir"
        printf '  Day tree:  %s   (diff this against another plan)\n' "$plan_tree"
        printf '  Day plan:  %s   (the same, with the evidence)\n' "$plan_tsv"
        printf '  Manifest:  %s\n' "$(run_manifest "$run_dir")"
        printf 'A plan, not a resumable run: a real run probes the sources again.\n'
        printf 'Re-run without --dry-run to build %d day(s).\n' "${#day_labels[@]}"
        exit 0
    fi

    local day_index=0
    for day_name in "${day_labels[@]}"; do
        day_index=$(( day_index + 1 ))
        local -a source_files=()
        if [[ -n "$input_root" ]]; then
            mapfile -t source_files < <(cap_captures_for_day "$day_name")
            output_file=$(readlink -m "${videos_dir}/${day_name}.mp4")
            printf '\n=== [%d/%d] %s: %d capture(s) ===\n' \
                "$day_index" "${#day_labels[@]}" "$day_name" "${#source_files[@]}"
        else
            mapfile -d '' source_files < <(cap_discover "$day_dir" 1 | cap_sort_by_filename_time)
        fi
        (( ${#source_files[@]} > 0 )) || die "no supported DV capture files found for $day_name"

        # cleanup() reads run_work_root, work_dir and temp_output, so these
        # are globals. When set -e ends the script inside a function, bash
        # leaves the function, and its locals, before it runs the EXIT trap;
        # only an explicit exit runs the trap with them still in scope.
        declare -g run_work_root work_dir
        run_work_root=$(run_work_dir "$run_dir")
        mkdir -p -- "$run_work_root" || die "could not create work area: $run_work_root"
        work_dir=$(mktemp -d "${run_work_root}/daily_dv_distribution.XXXXXX")
        declare -g temp_output=""
        cleanup() {
            local status=$?
            trap - EXIT INT TERM
            [[ -z ${preview_run:-} ]] || rm -rf -- "$preview_run"
            [[ -z "${temp_output:-}" || ! -e "$temp_output" ]] || rm -f -- "$temp_output"
            [[ -z "${work_dir:-}" ]] || rm -rf -- "$work_dir"
            [[ -z "${run_work_root:-}" ]] || rmdir -- "$run_work_root" 2>/dev/null || true
            exit "$status"
        }
        trap cleanup EXIT INT TERM

        local embedded_dv="$work_dir/assembled.dv"
        local metadata_file="$work_dir/chapters.ffmetadata"
        local chapter_table="$work_dir/chapters.tsv"
        printf 'FFMETADATA1\n' > "$metadata_file"
        : > "$chapter_table"

        local reference_signature=""
        local reference_audio_signature=""
        local reference_file=""
        local reference_sar=""
        local day_audio_rel=""
        local cumulative_us=0
        local chapter_count=0
        local source_video_frames=0
        local -a source_frame_counts=()
        local source_file
        for source_file in "${source_files[@]}"; do
            local probe_json
            probe_json=$(ffprobe -v error -show_streams -show_format -of json "$source_file") || \
                die "ffprobe failed: $source_file"

            local probe_values
            probe_values=$(python3 /dev/fd/3 "$source_file" 3<<'PY' <<<"$probe_json"
import json, sys
path = sys.argv[1]
data = json.load(sys.stdin)
streams = data.get("streams", [])
video = [s for s in streams if s.get("codec_type") == "video"]
if len(video) != 1:
    raise SystemExit(f"{path}: expected one video stream, found {len(video)}")
v = video[0]
duration = data.get("format", {}).get("duration") or v.get("duration")
if not duration or float(duration) <= 0:
    raise SystemExit(f"{path}: no usable duration")
print("|".join(str(x) for x in (
    v.get("codec_name", ""), v.get("width", ""), v.get("height", ""),
    v.get("pix_fmt", ""), v.get("r_frame_rate", ""))))
print(v.get("sample_aspect_ratio") or "1:1")
print(f"{float(duration):.6f}")
PY
    ) || die "incompatible or unreadable streams in: $source_file"

            local video_signature sar _duration
            video_signature=$(sed -n '1p' <<< "$probe_values")
            sar=$(sed -n '2p' <<< "$probe_values")
            _duration=$(sed -n '3p' <<< "$probe_values")
            [[ "$video_signature" == dvvideo\|* ]] || die "not a DV video stream: $source_file"

            local embedded_audio_values audio_count
            embedded_audio_values=$(probe_embedded_audio "$source_file") || \
                die "could not inspect audio embedded in DV frames: $source_file"
            audio_count=$(sed -n '1p' <<< "$embedded_audio_values")
            [[ "$audio_count" =~ ^[1-9][0-9]*$ ]] || \
                die "no audio is embedded in the DV frames: $source_file"

            # DV's 12-bit four-channel mode exposes two stereo pairs, the second
            # normally an unused dub track of digital silence. Picking one blindly is
            # how a day ends up mute, so a multi-stream file is accepted only when
            # exactly one pair actually carries audio -- and that pair is the one
            # used. Anything else (several with content, or none) is still refused
            # rather than guessed at.
            local chosen_rel=0 rel
            if (( audio_count > 1 )); then
                chosen_rel=""
                for (( rel = 0; rel < audio_count; rel++ )); do
                    if embedded_audio_stream_has_sound "$source_file" "$rel"; then
                        [[ -z "$chosen_rel" ]] || die \
    "$source_file: $audio_count audio streams and more than one carries audio; refusing to choose"
                        chosen_rel=$rel
                    fi
                done
                [[ -n "$chosen_rel" ]] || die \
    "$source_file: $audio_count audio streams and none carries audio above ${silence_floor_db} dB"
                printf '  [audio] %s: %s streams, using a:%s (others silent)\n' \
                    "$(basename -- "$source_file")" "$audio_count" "$chosen_rel"
            fi
            # Signature covers the chosen embedded DV audio pair, so a day mixing
            # layouts is still caught. The raw DV assembled below has one stream
            # layout for the whole day, so every capture must use the same pair.
            local audio_signature
            audio_signature=$(sed -n "$((2 + chosen_rel))p" <<< "$embedded_audio_values")
            local signature="${video_signature}|${audio_signature}"
            if [[ -z "$day_audio_rel" ]]; then
                day_audio_rel=$chosen_rel
            elif [[ "$day_audio_rel" != "$chosen_rel" ]]; then
                die "$source_file: audio stream index differs within day (a:$chosen_rel vs a:$day_audio_rel)"
            fi
            local file_video_frames
            file_video_frames=$(ffprobe -v error -select_streams v:0 -count_packets \
                -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$source_file")
            [[ "$file_video_frames" =~ ^[0-9]+$ ]] || die "could not count DV frames: $source_file"
            (( file_video_frames > 0 )) || die "DV capture has no frames: $source_file"
            source_frame_counts+=("$file_video_frames")
            source_video_frames=$(( source_video_frames + file_video_frames ))
            if [[ -z "$reference_signature" ]]; then
                reference_signature="$signature"
                reference_audio_signature="$audio_signature"
                reference_sar="$sar"
                reference_file="$source_file"
            elif [[ "$signature" != "$reference_signature" || "$sar" != "$reference_sar" ]]; then
                # Name both files. The reference is simply whichever file sorted
                # first, so "expected" does not mean "correct" -- when one file is
                # the odd one out it is as likely to be the reference as not, and
                # an error naming only the second file sends the reader to the
                # wrong one.
                printf '[ERROR] Stream layout differs within day.\n' >&2
                printf '  Reference (first file in the day):\n    %s\n' "$reference_file" >&2
                printf '      %s | SAR %s\n' "$reference_signature" "$reference_sar" >&2
                printf '  Differs:\n    %s\n' "$source_file" >&2
                printf '      %s | SAR %s\n' "$signature" "$sar" >&2
                printf '  Fields: codec|width|height|pix_fmt|fps|acodec|rate|channels|layout\n' >&2
                # Point at the field that actually differs, so the reader does not
                # have to diff two long pipe-delimited strings by eye.
                awk -F'|' -v a="$reference_signature" -v b="$signature" \
                    -v ra="$reference_sar" -v rb="$sar" '
                    BEGIN {
                        split("codec width height pix_fmt fps acodec rate channels layout", name, " ")
                        na = split(a, fa, "|"); nb = split(b, fb, "|")
                        n = (na > nb) ? na : nb
                        for (i = 1; i <= n; i++)
                            if (fa[i] != fb[i])
                                printf "  Differing field: %s (%s vs %s)\n",
                                    (name[i] ? name[i] : "field " i),
                                    (fa[i] == "" ? "<unset>" : fa[i]),
                                    (fb[i] == "" ? "<unset>" : fb[i])
                        if (ra != rb) printf "  Differing field: SAR (%s vs %s)\n", ra, rb
                    }' >&2
                printf '  Check both files with:\n' >&2
                printf '    ffprobe -v error -select_streams a:0 -show_entries \\\n' >&2
                printf '      stream=codec_name,sample_rate,channels,channel_layout \\\n' >&2
                printf '      -of default=nw=1 FILE\n' >&2
                die "$source_file"
            fi

            # Chapter boundaries are frame boundaries in the raw DV stream. A
            # wrapper's format duration can include a different time base or an
            # independently muxed audio stream, so it is not the timeline that
            # this assembly presents.
            local duration_us
            duration_us=$(awk -F'|' -v n="$file_video_frames" \
                -v signature="$video_signature" '
                BEGIN {
                    split(signature, fields, "|")
                    split(fields[5], rate, "/")
                    if (rate[1] <= 0 || rate[2] <= 0) exit 1
                    printf "%.0f", n * rate[2] / rate[1] * 1000000
                }') || die "could not derive DV duration from frame count: $source_file"
            # The chapter label is the time the capture was recorded. In recursive
            # mode that time has already been resolved from the tape and the
            # filename together, and it is what decided the day, so the label must
            # be the same value; deriving it from the name again could disagree
            # with the grouping the operator just approved.
            local title
            if [[ -n ${CAP_RESOLVED[$source_file]:-} ]]; then
                title=${CAP_RESOLVED[$source_file]}
            elif [[ ${source_file##*/} =~ ^${CAP_DV_CAPTURE_NAME_REGEX}$ ]]; then
                title=$(cap_datetime_from_filename "${source_file##*/}")
            else
            title=$(python3 - "$(basename -- "$source_file")" <<'PY'
import re, sys
name = sys.argv[1]
m = re.match(r"^dv\.(\d{8})[-_](\d{6})", name)
if m:
    d, t = m.groups()
    print(f"{d[:4]}-{d[4:6]}-{d[6:]} {t[:2]}:{t[2:4]}:{t[4:]}")
else:
    m = re.match(r"^dv\.(\d{8})-(\d{4})", name)
    if not m:
        raise SystemExit(f"cannot derive chapter title from {name}")
    d, t = m.groups()
    print(f"{d[:4]}-{d[4:6]}-{d[6:]} {t[:2]}:{t[2:]}")
PY
    ) || die "cannot derive recording time from $(basename -- "$source_file")"
            fi
            printf '%s\t%s\t%s\n' "$cumulative_us" "$duration_us" "$title" >> "$chapter_table"
            cumulative_us=$(( cumulative_us + duration_us ))
            (( chapter_count++ )) || true
    done

    while IFS=$'\t' read -r start_us duration_us title; do
        local end_us=$(( start_us + duration_us ))
        local escaped_title=${title//\\/\\\\}
        escaped_title=${escaped_title//;/\\;}
        escaped_title=${escaped_title//#/\\#}
        escaped_title=${escaped_title//=/\\=}
        printf '\n[CHAPTER]\nTIMEBASE=1/1000000\nSTART=%s\nEND=%s\ntitle=%s\n' \
            "$start_us" "$end_us" "$escaped_title" >> "$metadata_file"
    done < "$chapter_table"

    local total_duration
    total_duration=$(awk -v us="$cumulative_us" 'BEGIN {printf "%.3f", us / 1000000}')
    # ffmpeg forces the first picture whose time is at or after each time
    # given, compared exactly. Each clip's start is given half an output
    # picture early, so the picture forced is the one nearest the start: the
    # clip's first picture. A start rounded up to the microsecond, as about
    # half of them are, would otherwise force the picture after it.
    local half_picture
    half_picture=$(awk -v signature="$reference_signature" -v deint_mode="$deint_mode" 'BEGIN {
        split(signature, fields, "|"); split(fields[5], rate, "/")
        printf "%.9f", rate[2] / rate[1] / (deint_mode == 1 ? 4 : 2)
    }')
    local force_keyframes
    force_keyframes=$(awk -F '\t' -v half="$half_picture" \
        'NR > 1 {printf "%s%.6f", sep, $1/1000000 - half; sep=","}' "$chapter_table")
    local sar_filter=${reference_sar/:/\/}
    local video_filter="setpts=PTS-STARTPTS,bwdif=mode=${deint_mode}:parity=1:deint=all"
    (( mask == 0 )) || video_filter+=",drawbox=y=ih-${mask}:h=${mask}:color=black:t=fill"
    # setparams labels the pictures SMPTE 170M without changing them, and
    # libx264 writes the labels it finds on the pictures. ffmpeg's output
    # -colorspace would convert the picture to that matrix instead, and its
    # -color_primaries and -color_trc are not written by libx264.
    video_filter+=",setsar=${sar_filter},format=yuv420p"
    video_filter+=",setparams=color_primaries=smpte170m:color_trc=smpte170m:colorspace=smpte170m"

    printf '\nDaily DV distribution plan\n'
    printf '  Source day:     %s\n' "$day_dir"
    printf '  Source files:   %d\n' "${#source_files[@]}"
    printf '  Duration:       %ss\n' "$total_duration"
    printf '  Chapters:       %d (one per source recording)\n' "$chapter_count"
    printf '  Output:         %s\n' "$output_file"
    printf '  Video:          H.264 CRF %s, preset %s, yuv420p\n' "$crf" "$preset"
    printf '  CPU threads:    %d of %d available logical CPUs\n' "$threads" "$logical_cpus"
    printf '  Deinterlace:    bwdif mode=%d (%s)\n' "$deint_mode" "$output_fps_label"
    printf '  Scale:          none (source dimensions retained)\n'
    printf '  SAR:            %s (preserved)\n' "$reference_sar"
    printf '  Bottom mask:    %dpx\n' "$mask"
    printf '  Assembly:       concatenate embedded DV frame payloads\n'
    printf '  Audio:          AAC %s (from embedded DV stream a:%s)\n' "$audio_bitrate" "$day_audio_rel"
    printf '  AI processing:  none\n\n'

    if [[ "$dry_run" == true ]]; then
        printf 'Chapter plan:\n'
        while IFS=$'\t' read -r start_us _ title; do
            awk -v us="$start_us" -v title="$title" 'BEGIN {
                s=us/1000000; h=int(s/3600); m=int((s-h*3600)/60); x=s-h*3600-m*60;
                printf "  %02d:%02d:%06.3f  %s\n", h, m, x, title
            }'
        done < "$chapter_table"
        exit 0
    fi

    [[ ! -e "$output_file" || "$force" == true ]] || \
        die "output already exists (use --force to replace it): $output_file"
    if [[ "$assume_yes" == false ]]; then
        [[ -t 0 ]] || die "confirmation requires a terminal; use --yes"
        printf 'Create this distribution MP4? [y/N] '
        local answer
        read -r answer </dev/tty
        [[ "$answer" =~ ^[Yy]$ ]] || { printf 'Cancelled.\n'; exit 0; }
    fi

    # AVI DV stores a DV frame as the video packet payload. That frame already
    # contains its audio DIF blocks; the AVI audio stream is a separately
    # exposed copy with its own packetization and time base. Joining the AVI
    # streams through the concat demuxer therefore loses the frame lock, and a
    # mixed raw-DV/AVI day can acquire hours of bogus audio. Write the video
    # packet payloads verbatim instead. This also makes raw .dv and DV-in-AVI
    # identical inputs to the one decode below.
    : > "$embedded_dv"
    local raw_frame_bytes="" source_index before_size after_size appended_bytes frame_bytes
    for (( source_index = 0; source_index < ${#source_files[@]}; source_index++ )); do
        source_file=${source_files[$source_index]}
        before_size=$(stat -c %s "$embedded_dv") || die "could not measure embedded-DV work file"
        if ! ffmpeg -v error -nostdin -i "$source_file" -map 0:v:0 \
            -c:v copy -an -sn -dn -f data - >> "$embedded_dv"; then
            die "could not extract embedded DV frames: $source_file"
        fi
        after_size=$(stat -c %s "$embedded_dv") || die "could not measure embedded-DV work file"
        appended_bytes=$(( after_size - before_size ))
        (( appended_bytes > 0 )) || die "embedded DV extraction was empty: $source_file"
        (( appended_bytes % source_frame_counts[source_index] == 0 )) || \
            die "embedded DV extraction is not a whole number of equal-sized frames: $source_file"
        frame_bytes=$(( appended_bytes / source_frame_counts[source_index] ))
        [[ "$frame_bytes" == 120000 || "$frame_bytes" == 144000 ]] || \
            die "unexpected embedded DV frame size (${frame_bytes} bytes): $source_file"
        if [[ -z "$raw_frame_bytes" ]]; then
            raw_frame_bytes=$frame_bytes
        elif [[ "$frame_bytes" != "$raw_frame_bytes" ]]; then
            die "$source_file: embedded DV frame size differs within day ($frame_bytes vs $raw_frame_bytes)"
        fi
    done

    local embedded_frames embedded_audio_signature
    embedded_frames=$(ffprobe -v error -f dv -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$embedded_dv")
    [[ "$embedded_frames" =~ ^[0-9]+$ && "$embedded_frames" -eq "$source_video_frames" ]] || \
        die "embedded DV verification failed: expected $source_video_frames frames, found ${embedded_frames:-unknown}"
    embedded_audio_signature=$(ffprobe -v error -f dv -select_streams "a:${day_audio_rel}" \
        -show_entries stream=codec_name,sample_rate,channels,channel_layout -of json "$embedded_dv" |
        python3 -c '
import json, sys
streams = json.load(sys.stdin).get("streams", [])
if len(streams) != 1:
    raise SystemExit(1)
a = streams[0]
channels = a.get("channels")
layout = a.get("channel_layout") or ""
if layout in ("", "unknown"):
    layout = {1: "mono", 2: "stereo"}.get(channels, f"{channels}ch" if channels else "")
print("|".join(str(x) for x in (
    a.get("codec_name", ""), a.get("sample_rate", ""), channels or "", layout)))
') || die "embedded DV audio stream a:$day_audio_rel is absent or unreadable"
    [[ "$embedded_audio_signature" == "$reference_audio_signature" ]] || \
        die "embedded DV audio differs from the probed source layout ($embedded_audio_signature vs $reference_audio_signature)"

    # FFmpeg's own timestamps for DV sound count samples, and leave it up to
    # one DV frame from its picture. Each frame's sound is timed from that
    # frame instead, so clips recorded with different audio clocks each keep
    # their own timing (lib/dv_sound_timing.py).
    local dv_sound_tool dv_sound_filter dv_sound_status=0 dv_sound_note
    local dv_sound_index="$work_dir/dv_sound_counts.npz"
    dv_sound_tool="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd)/dv_sound_timing.py"
    dv_sound_filter=$(python3 "$dv_sound_tool" plan --audio-stream "$day_audio_rel" \
        --index "$dv_sound_index" -- "$embedded_dv" \
        2>"$work_dir/dv_sound_plan.log") || dv_sound_status=$?
    dv_sound_note=$(<"$work_dir/dv_sound_plan.log")
    case $dv_sound_status in
        0) printf 'DV sound: every sample kept, timed from the DV frame that holds it.\n' ;;
        3) printf "DV sound: FFmpeg's timestamps kept, and not checked picture by picture: %s\n" "$dv_sound_note" ;;
        *) die "could not read the DV sound: $dv_sound_note" ;;
    esac

    mkdir -p -- "$(dirname -- "$output_file")"
    temp_output=$(mktemp "$(dirname -- "$output_file")/.daily_distribution.XXXXXX.mp4")
    local -a ffmpeg_command=(
        ffmpeg -hide_banner -nostdin -y -fflags +genpts
        -f dv -i "$embedded_dv"
        -f ffmetadata -i "$metadata_file"
        -map 0:v:0 -map "0:a:${day_audio_rel}" -map_metadata 1 -map_chapters 1
        -vf "$video_filter"
        -c:v libx264 -threads "$threads" -crf "$crf" -preset "$preset"
        -c:a aac -b:a "$audio_bitrate"
        -movflags +faststart
    )
    [[ -z "$dv_sound_filter" ]] || ffmpeg_command+=( -af "$dv_sound_filter" )
    [[ -z "$force_keyframes" ]] || ffmpeg_command+=( -force_key_frames "$force_keyframes" )
    ffmpeg_command+=( "$temp_output" )

    "${ffmpeg_command[@]}"

    local actual_chapters actual_codec actual_audio actual_audio_rate actual_audio_channels
    local actual_sar actual_pix_fmt actual_rate actual_frames expected_frames
    actual_chapters=$(ffprobe -v error -show_chapters -of csv=p=0 "$temp_output" | wc -l)
    actual_codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$temp_output")
    actual_audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$temp_output")
    actual_audio_rate=$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of default=nw=1:nk=1 "$temp_output")
    actual_audio_channels=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of default=nw=1:nk=1 "$temp_output")
    actual_sar=$(ffprobe -v error -select_streams v:0 -show_entries stream=sample_aspect_ratio -of default=nw=1:nk=1 "$temp_output")
    actual_pix_fmt=$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of default=nw=1:nk=1 "$temp_output")
    local actual_colour
    actual_colour=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$temp_output" | paste -sd, -)
    actual_rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of default=nw=1:nk=1 "$temp_output")
    actual_frames=$(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$temp_output")
    # Stored pictures and presented pictures are different counts. An MP4 edit
    # list can leave a sample outside the presented window: it stays in the
    # file and -count_packets still sees it, so a packet count alone cannot
    # tell a complete day from one short of pictures. This decode is taken
    # after chapters, which -map_chapters wrote in the same ffmpeg call above,
    # so no metadata step follows it.
    local decoded_frames
    decoded_frames=$(ffprobe -v error -select_streams v:0 -count_frames \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$temp_output")
    expected_frames=$source_video_frames
    (( deint_mode == 0 )) || expected_frames=$(( source_video_frames * 2 ))
    local expected_audio_rate expected_audio_channels
    IFS='|' read -r _ expected_audio_rate expected_audio_channels _ \
        <<< "$reference_audio_signature"
    [[ "$actual_chapters" -eq "$chapter_count" ]] || die "chapter verification failed: expected $chapter_count, found $actual_chapters"
    [[ "$actual_codec" == h264 ]] || die "video verification failed: expected h264, found $actual_codec"
    [[ "$actual_audio" == aac ]] || die "audio verification failed: expected aac, found $actual_audio"
    [[ "$actual_audio_rate" == "$expected_audio_rate" ]] || \
        die "audio sample-rate verification failed: expected $expected_audio_rate, found $actual_audio_rate"
    [[ "$actual_audio_channels" == "$expected_audio_channels" ]] || \
        die "audio channel verification failed: expected $expected_audio_channels, found $actual_audio_channels"
    [[ "$actual_pix_fmt" == yuv420p ]] || die "pixel-format verification failed: expected yuv420p, found $actual_pix_fmt"
    [[ "$actual_colour" == smpte170m,smpte170m,smpte170m ]] || \
        die "colour verification failed: expected smpte170m for matrix, transfer and primaries, found ${actual_colour:-none}"
    [[ "$actual_sar" == "$reference_sar" ]] || die "SAR verification failed: expected $reference_sar, found $actual_sar"
    [[ "$actual_frames" =~ ^[0-9]+$ && "$actual_frames" -eq "$expected_frames" ]] || \
        die "frame-count verification failed: expected $expected_frames, found ${actual_frames:-unknown}"
    [[ "$decoded_frames" =~ ^[0-9]+$ && "$decoded_frames" -eq "$actual_frames" ]] || \
        die "decoded-picture verification failed: $actual_frames stored, ${decoded_frames:-unknown} decode"
    if (( deint_mode == 1 )); then
        awk -F/ -v rate="$actual_rate" 'BEGIN {split(rate,a,"/"); r=a[1]/a[2]; exit !(r > 59.8 && r < 60.1)}' || \
            die "frame-rate verification failed: expected approximately 59.94, found $actual_rate"
    else
        awk -F/ -v rate="$actual_rate" 'BEGIN {split(rate,a,"/"); r=a[1]/a[2]; exit !(r > 29.8 && r < 30.1)}' || \
            die "frame-rate verification failed: expected approximately 29.97, found $actual_rate"
    fi
    # Each clip after the first starts on a keyframe: the picture nearest its
    # chapter start, so within half an output picture of it, with 2 ms more
    # for timestamp rounding.
    if [[ -n "$force_keyframes" ]]; then
        local keyframe_tolerance missing_keyframes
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

    local embedded_audio_span output_audio_span audio_tolerance audio_difference
    embedded_audio_span=$(audio_packet_span "$embedded_dv" "a:${day_audio_rel}") || \
        die "could not measure embedded DV audio span"
    output_audio_span=$(audio_packet_span "$temp_output" a:0) || \
        die "could not measure delivered AAC audio span"
    # AAC can carry encoder priming and final-block fill. Allow two AAC blocks
    # plus one source DV frame; anything larger is a timeline failure, not
    # codec padding. This catches both the near-empty and multi-hour results
    # produced when raw-DV and AVI packet time bases were concatenated.
    audio_tolerance=$(awk -F'|' -v sample_rate="$expected_audio_rate" \
        -v signature="$reference_signature" '
        BEGIN {
            split(signature, fields, "|")
            split(fields[5], rate, "/")
            printf "%.9f", 2 * 1024 / sample_rate + rate[2] / rate[1]
        }')
    audio_difference=$(awk -v a="$embedded_audio_span" -v b="$output_audio_span" \
        'BEGIN {d=a-b; if (d < 0) d=-d; printf "%.9f", d}')
    awk -v difference="$audio_difference" -v tolerance="$audio_tolerance" \
        'BEGIN {exit !(difference <= tolerance)}' || \
        die "audio-span verification failed: embedded DV ${embedded_audio_span}s, output ${output_audio_span}s (difference ${audio_difference}s; allowed ${audio_tolerance}s)"
    printf 'Audio span OK: embedded DV %ss, output %ss (difference %ss).\n' \
        "$embedded_audio_span" "$output_audio_span" "$audio_difference"
    if [[ -n "$dv_sound_filter" ]]; then
        python3 "$dv_sound_tool" check --pictures-per-frame "$(( deint_mode + 1 ))" \
            --audio-stream "$day_audio_rel" --index "$dv_sound_index" -- "$temp_output" "$embedded_dv" || \
            die "a picture's sound is not in place: $output_file"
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
    done

    if $owns_run; then
        run_manifest_finish "$run_dir" || die "could not finalise run manifest"
    fi
    printf 'Finished: %s\n' "$(date --iso-8601=seconds)"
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
