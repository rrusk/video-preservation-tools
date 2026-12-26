#!/usr/bin/env bash
# ==============================================================================
# Script Name: build_daily_distributions.sh
# Description: Drive create_daily_avchd_distribution.sh or
#              create_daily_dv_distribution.sh across every recording day,
#              skipping days that already have a distribution output.
#
# The per-day producers take one DAY_DIR each and deliberately know nothing
# about the tree around them. This wrapper supplies that missing sweep: it
# enumerates the day directories under an input root, decides which are still
# outstanding, and runs the matching producer on each one.
#
# The kinds (avchd, dv), how a tree's kind is read, and the rule that an
# output is matched by its day prefix are all taken from
# check_daily_distribution.sh so that the producer, the sweep, and the audit
# agree on which days exist and which are done.
#
# Nothing is encoded without --yes. The default run is a plan, because a single
# day at the producers' default --preset slower is a long encode and a whole
# tree of them is longer still.
#
# A sweep runs unattended for hours, so it includes the operational machinery
# long batch jobs need for the same reason: a recorded settings signature that
# refuses to resume a tree under different encoding settings, a stop mechanism
# that ends the run at a day boundary instead of mid-encode, and a batch log
# that outlives the terminal.
#
# NOTE: The body is wrapped in main() so bash parses it as one unit before
# execution. The guarded call ends with exit $? so bash never resumes reading
# this file afterward; together these make mid-run edits harmless.
#
# Usage:
#   build_daily_distributions.sh --input-root DIR [--kind avchd|dv] [OPTIONS]
#   build_daily_distributions.sh --help
#
# Exit codes:
#   0  — every outstanding day encoded (or a plan was printed)
#   1  — at least one day failed
#   2  — usage or environment error, or a refused configuration change
#   3  — stopped cleanly at a day boundary before finishing
# ==============================================================================

VERSION="1.0.0"

{
main() {
set -euo pipefail

# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
# shellcheck source=../lib/capture_grouping.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/capture_grouping.sh" || exit 1

usage() {
    cat <<EOF
Usage: ${0##*/} --input-root DIR [OPTIONS]

Build one daily distribution MP4 for every recording day that does not have
one yet, by running the per-day producer for the recordings' kind.

Options:
  --input-root DIR      Required. Root holding the YYYYMMDD day directories.
  --kind KIND           avchd (.MTS clips) or dv (Digital8 .avi or .dv).
                        Default: read from the files in the day directories;
                        needed only when a tree holds both or neither.
  --run-dir DIR         The run directory to build into: it holds the day
                        videos, the per-day logs, this sweep's own log, the
                        resume ledger, and the STOP file. Default: the newest
                        unfinished sweep of this kind, resumed, or a new
                        \$PRESERVATION_ROOT/non-ai/<YYYYMMDD-HHMMSS>_<kind>-batch.
  --run-id ID           Name a new run explicitly instead of resuming.
                        \$PRESERVATION_ROOT is the VIDEO_PRESERVATION_ROOT
                        environment variable, or $HOME/VideoPreservation
                        when it is not set.
  --day YYYYMMDD        Restrict the sweep to this day. Repeatable.
  --redo                Encode days that already have an output, passing
                        --force to the producer so it replaces the output.
  --keep-going          Continue after a day fails instead of stopping.
  --limit N             Encode at most N days this run.
  --no-probe            Skip the encode-settings probe in the plan (below).
  --accept-settings-change  Record the current settings as this output root's
                        new signature instead of refusing to resume. See below.
  -y, --yes             Actually encode. Without it, only the plan is printed.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Encoding options. These are passed to the per-day producer unchanged, and
apply to every day in the sweep:
  --crf N               H.264 constant rate factor. Both kinds.
  --preset NAME         x264 preset. Both kinds.
  --audio-bitrate N     AAC bitrate. Both kinds.
  --threads N           Maximum FFmpeg/x264 threads. Both kinds. Both
                        producers default to half the machine's logical
                        CPUs, with a minimum of 4.
  --mode0               Frame-rate deinterlacing instead of the default
                        field-rate. Both kinds.
  --surround            Preserve 5.1 audio instead of downmixing to stereo.
                        --kind avchd only.
  --mask N              Black out N bottom source pixels. --kind dv only.

  Their defaults belong to the producer, not to this script; a plan run
  reports the values that will actually be used. Run the producer's own
  --help for the full description of any of them.

  An option belonging to one kind, given for a tree of the other, is an error
  rather than a silent no-op, so a sweep never quietly encodes with settings
  it appeared to accept. --threads is excluded from the settings signature
  described below, so varying it between runs of one sweep is not treated as
  a settings change.

Days are considered done when the output root holds a non-unverified .mp4
beginning with the day's YYYYMMDD. That prefix rule is what allows a finished
output to be renamed descriptively — 20111223-Visiting_Grandparents.mp4 — without the
sweep offering to encode it again.

A day whose only output is an *.unverified.* file is reported and skipped: the
producer preserves an encode that completed and then failed verification, and
that needs a look rather than an automatic retry.

Encode settings in the plan:
  A plan run asks the producer itself what settings it would use, by running
  its --dry-run against the first pending day, and reports the resolved
  values — CRF, preset, deinterlace mode and output frame rate, audio, and
  the output path. Those come from the producer rather than being restated
  here, so the plan cannot drift from what the encode actually does. The same
  settings apply to every day in the sweep. The probe reads that one day's
  files, which takes a moment; --no-probe skips it.

Settings signature:
  The encoding settings of the first run against an output root are recorded
  in the log root. A later run whose settings differ is refused, because the
  sweep's skip rule reads only whether an output exists, not what produced it:
  half a tree at one CRF and half at another would otherwise accumulate inside
  what looks like one consistent batch. Either match the recorded settings,
  sweep into a different --run-dir, or pass --accept-settings-change to
  record the new ones deliberately. A plan run only warns, since it writes
  nothing. --threads is excluded from the signature: it is a machine-local
  resource knob, not an output setting.

Stopping a long sweep:
  Creating a file named STOP at the top of the run directory ends the run once
  the day in progress has finished, leaving that day complete:

      touch $PRESERVATION_ROOT/non-ai/<run-id>/STOP

  The path in use is printed at the start of every run and in the plan, so it
  does not have to be reconstructed mid-sweep. The file is consumed when it takes effect, so it
  need not be removed afterwards.

  Ctrl+C also stops at a day boundary, but reaches the running encode as
  well, so the day in progress is abandoned and re-encoded on the next run.
  The STOP file is the better choice for a sweep under tmux or screen.

  Either way the completed days stand, the run exits 3, and a plain re-run
  resumes with the remaining days.

Examples:
  ${0##*/} --input-root ~/digital8-by-day             # plan the sweep
  ${0##*/} --input-root ~/digital8-by-day --yes --limit 1
                                              # encode the first pending day
  ${0##*/} --input-root ~/digital8-by-day --yes --keep-going
  ${0##*/} --input-root ~/sony-by-day --yes --threads 5
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 2; }
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}
require_value() { (( $# >= 2 )) || usage_error "$1 requires a value"; }

local -a original_args=("$@")
local kind="" input_root="" run_dir="" run_id=""
local redo=false keep_going=false limit=0 assume_yes=false accept_change=false
local probe=true
local -a only_days=() passthrough=() avchd_only=() dv_only=()

while (( $# )); do
    case $1 in
        --kind) require_value "$@"; kind=$2; shift 2 ;;
        --kind=*) kind=${1#*=}; shift ;;
        --input-root) require_value "$@"; input_root=$2; shift 2 ;;
        --input-root=*) input_root=${1#*=}; shift ;;
        --run-dir) require_value "$@"; run_dir=$2; shift 2 ;;
        --run-dir=*) run_dir=${1#*=}; shift ;;
        --run-id) require_value "$@"; run_id=$2; shift 2 ;;
        --run-id=*) run_id=${1#*=}; shift ;;
        --day) require_value "$@"; only_days+=("$2"); shift 2 ;;
        --day=*) only_days+=("${1#*=}"); shift ;;
        --redo) redo=true; shift ;;
        --keep-going) keep_going=true; shift ;;
        --limit) require_value "$@"; limit=$2; shift 2 ;;
        --limit=*) limit=${1#*=}; shift ;;
        --no-probe) probe=false; shift ;;
        --accept-settings-change) accept_change=true; shift ;;
        -y|--yes) assume_yes=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;

        # Producer options common to both kinds.
        --crf|--preset|--audio-bitrate)
            require_value "$@"; passthrough+=("$1" "$2"); shift 2 ;;
        --crf=*|--preset=*|--audio-bitrate=*)
            passthrough+=("$1"); shift ;;
        --mode0) passthrough+=("$1"); shift ;;

        # Producer options belonging to one kind only. Collected separately so
        # they can be rejected against the wrong --kind, which may appear later
        # on the command line than the option itself.
        --threads) require_value "$@"; passthrough+=("$1" "$2"); shift 2 ;;
        --threads=*) passthrough+=("$1"); shift ;;
        --surround) avchd_only+=("$1"); shift ;;
        --mask) require_value "$@"; dv_only+=("$1" "$2"); shift 2 ;;
        --mask=*) dv_only+=("$1"); shift ;;

        -*) usage_error "unknown option: $1" ;;
        *) usage_error "unexpected argument: $1 (days are selected with --day)" ;;
    esac
done

local script_dir producer day_pattern source_desc
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Where the recordings are cannot be guessed; what they are can be read.
[[ -n $input_root ]] || usage_error "--input-root DIR is required: the root holding the YYYYMMDD day directories"
if [[ -z $kind ]]; then
    kind=$(cap_kind_of_root "$input_root") || {
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }
fi

case $kind in
    avchd)
        producer="${script_dir}/create_daily_avchd_distribution.sh"
        day_pattern='^[0-9]{8}$'
        source_preopts=()
        source_test=(-name '*.MTS')
        source_desc='sony.YYYYMMDD-HHMMSS.NNNNN.MTS'

        (( ${#dv_only[@]} == 0 )) || usage_error "${dv_only[0]} applies to --kind dv, not avchd"
        passthrough+=(${avchd_only[@]+"${avchd_only[@]}"})
        ;;
    dv)
        producer="${script_dir}/create_daily_dv_distribution.sh"
        # The DV producer accepts a descriptive suffix on the day directory.
        day_pattern='^[0-9]{8}([_-].*)?$'
        source_preopts=(-regextype posix-extended)
        source_test=(-regex ".*/${CAP_DV_SOURCE_NAME_REGEX}" ! -name '.in-progress-*')
        source_desc='supported Digital8 .avi or .dv'

        (( ${#avchd_only[@]} == 0 )) || usage_error "${avchd_only[0]} applies to --kind avchd, not dv"
        passthrough+=(${dv_only[@]+"${dv_only[@]}"})
        ;;
    *)  usage_error "--kind must be avchd or dv, not '$kind'" ;;
esac

[[ $limit =~ ^[0-9]+$ ]] || usage_error "--limit must be a non-negative integer"
[[ -x $producer ]] || die "producer not found or not executable: $producer"

# A root may legitimately be a symlink to wherever the media currently lives.
# realpath accepts a missing final component, so a broken link would otherwise
# resolve cleanly and present as a valid but empty archive — the sweep would
# report nothing to do and exit successfully having silently found nothing.
check_root() {
    local path=$1 label=$2
    if [[ -L $path && ! -e $path ]]; then
        printf '[ERROR] %s is a broken symbolic link: %s\n' "$label" "$path" >&2
        printf '        Link target: %s\n' "$(readlink -- "$path")" >&2
        exit 2
    fi
}

check_root "$input_root" "input root"
[[ -e $input_root ]] || die "input root does not exist: $input_root"
[[ -d $input_root ]] || die "input root is not a directory: $input_root"
[[ -r $input_root && -x $input_root ]] || die "input root is not readable: $input_root"
input_root=$(realpath -- "$input_root")

# Include source selection and all producer arguments in resume identity.
local run_settings
run_settings=$(python3 -c 'import json,sys
kind,root,days=sys.argv[1:4]
options={"crf":"20","preset":"slower","audio-bitrate":"192k","deinterlace_mode":1}
if kind=="dv": options["mask"]="0"
else: options["surround"]=False
args=iter(sys.argv[4:])
for arg in args:
    key,sep,value=arg.partition("=")
    if key=="--mode0": options["deinterlace_mode"]=0; continue
    if key=="--surround": options["surround"]=True; continue
    if not sep: value=next(args)
    if key!="--threads": options[key.removeprefix("--")]=value
if options.get("surround") and not any(a.startswith("--audio-bitrate") for a in sys.argv[4:]): options["audio-bitrate"]="384k"
print(json.dumps({"kind":kind,"input_root":root,"days":sorted(json.loads(days)),"encoding":options},sort_keys=True))' "$kind" "$input_root" "$(run_json_array "${only_days[@]}")" "${passthrough[@]}")

# The sweep is one run: every day it encodes, every per-day log, its own batch
# log, its resume ledger and its stop file live under a single run id, so a
# finished sweep is copied to an external device in one command. An interrupted
# sweep continues into its existing run rather than opening a second one beside
# it, which is why the run is adopted rather than always created.
if [[ -z $run_dir ]]; then
    if [[ -z $run_id ]]; then
        run_dir=$(run_find_adoptable "$(run_root "$PRESERVATION_ROOT")" distribution \
            "$run_settings" \
            2>/dev/null) || run_dir=""
        [[ -z $run_dir ]] || printf 'Resuming unfinished sweep: %s\n' "$(basename -- "$run_dir")"
    fi
    if [[ -z $run_dir ]]; then
        [[ -n $run_id ]] || run_id=$(run_make_id "${kind}-batch")
        run_validate_id "$run_id" || exit 2
        run_dir="$(run_root "$PRESERVATION_ROOT")/${run_id}"
    fi
fi
run_dir=$(realpath -m -- "$run_dir")
local output_root
output_root=$(run_videos_dir "$run_dir")
# A plan writes nothing, so it must not bring a run directory into existence
# either: an empty run left behind by a plan would be adopted by the next sweep
# and would misreport what has been done.
if $assume_yes; then
    run_create "$run_dir" >/dev/null || die "could not create run directory: $run_dir"
    mkdir -p -- "$output_root" || die "could not create videos directory: $output_root"
fi

local day
for day in ${only_days[@]+"${only_days[@]}"}; do
    [[ $day =~ ^[0-9]{8} ]] || usage_error "--day must begin with YYYYMMDD: $day"
done

local log_root
log_root=$(run_logs_dir "$run_dir")
if $assume_yes; then
    mkdir -p -- "$log_root" || die "could not create logs directory: $log_root"
fi

local batch_log stop_file settings_file state_dir
batch_log=$(run_log_path "$run_dir")
# STOP sits at the top of the run directory beside run.log because it is typed
# by hand; a path inside state/ would be longer to type for no gain.
stop_file="${run_dir%/}/STOP"
state_dir=$(run_state_dir "$run_dir")
if $assume_yes; then
    mkdir -p -- "$state_dir" || die "could not create state directory: $state_dir"
fi
settings_file="${state_dir%/}/settings-${kind}"

if $assume_yes; then
    run_manifest_init "$run_dir" distribution "${0##*/}" "$PRESERVATION_ROOT" \
        "${original_args[@]}" || die "could not write run manifest"
    VPT_ALLOW_SETTINGS_CHANGE="$accept_change" run_manifest_set "$run_dir" settings \
        "$run_settings" || \
        die "could not record run settings"
    run_manifest_append "$run_dir" sources "$(run_json_string "$input_root")" || \
        die "could not record run source"
fi

# ------------------------------------------------------------------------------
# Logging
# ------------------------------------------------------------------------------
# Everything goes to the terminal and to the batch log. The per-day logs record
# one producer run each; this one records the sweep itself — the plan, the
# skips, the order, and the summary — which is what scrolls out of reach or
# dies with the terminal on a multi-hour run.
#
# cleanup_tee reads tee_pid, so it is a global. When set -e ends the script
# inside a function, bash leaves the function, and its locals, before it runs
# the EXIT trap; only an explicit exit runs the trap with them still in scope.
declare -g tee_pid=""
if $assume_yes; then
    # The terminal sends SIGINT/SIGTERM to the whole foreground process group,
    # including this logging process. Keep it alive long enough to drain the
    # wrapper's stop message and summary after the producer is interrupted.
    exec > >({ trap '' INT TERM; exec tee -a "$batch_log"; }) 2>&1
    tee_pid=$!
fi

cleanup_tee() {
    # Let tee drain before the shell exits, or the terminal is left with the
    # buffer unread and typed input not echoed.
    exec 1>&- 2>&- || true
    if [[ -n $tee_pid ]]; then
        wait "$tee_pid" 2>/dev/null || true
    fi
    stty sane 2>/dev/null || true
}
trap cleanup_tee EXIT

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# ------------------------------------------------------------------------------
# Graceful stop
# ------------------------------------------------------------------------------
# Checked at every day boundary, so a stop never lands in the middle of an
# encode and leaves a partial output for the next run to puzzle over.
local stop_requested=false
handle_stop_signal() {
    if [[ $stop_requested == false ]]; then
        printf '\n'
        log "STOP requested. Finishing the current day, then exiting."
        log "  Note: Ctrl+C also reached the running encode, so this day will"
        log "  be re-encoded on the next run. Use 'touch $stop_file' instead"
        log "  to let the current day complete first."
        stop_requested=true
    fi
}
trap handle_stop_signal SIGINT SIGTERM

check_stop() {
    [[ $stop_requested == true ]] && return 0
    if [[ -f $stop_file ]]; then
        rm -f -- "$stop_file"
        log "STOP file detected and removed: $stop_file"
        stop_requested=true
        return 0
    fi
    return 1
}

# A STOP left behind by a previous run would stop this one before it started.
if [[ -f $stop_file ]]; then
    rm -f -- "$stop_file"
    log "Removed stale STOP file from a previous run: $stop_file"
fi

# ------------------------------------------------------------------------------
# Settings signature
# ------------------------------------------------------------------------------
# The skip rule reads only whether an output exists for a day, never what
# settings produced it — deliberately, so a descriptively renamed output still
# counts. The cost is that resuming a tree with different settings would
# silently leave half of it at one CRF and half at another, and for AVCHD,
# whose output is a bare YYYYMMDD.mp4 with no settings in the name, nothing on
# disk would record that it happened. The signature is what makes that visible.
# --threads is deliberately excluded: it is a machine-local resource knob, not
# an output setting. Varying it between runs — fewer threads on a working day,
# more overnight — is legitimate and must not read as a settings change.
local -a signature_args=()
local skip_next=false arg
for arg in ${passthrough[@]+"${passthrough[@]}"}; do
    if $skip_next; then skip_next=false; continue; fi
    case $arg in
        --threads) skip_next=true; continue ;;
        --threads=*) continue ;;
    esac
    signature_args+=("$arg")
done

local current_settings
current_settings=$(printf 'kind=%s input=%s output=%s producer_args=%s' \
    "$kind" "$input_root" "$output_root" \
    "${signature_args[*]-}")

check_settings() {
    local stored=""
    [[ -f $settings_file ]] && stored=$(cat -- "$settings_file")

    if [[ -z $stored ]]; then
        $assume_yes && printf '%s\n' "$current_settings" > "$settings_file"
        return 0
    fi
    [[ $stored == "$current_settings" ]] && return 0

    if $accept_change; then
        log "Recording changed settings for this output root (--accept-settings-change):"
        log "  Previous: $stored"
        log "  Now:      $current_settings"
        $assume_yes && printf '%s\n' "$current_settings" > "$settings_file"
        return 0
    fi

    if ! $assume_yes; then
        printf '\n[WARNING] this output root was last swept under different settings:\n'
        printf '  Recorded:  %s\n' "$stored"
        printf '  Requested: %s\n' "$current_settings"
        printf '  Encoding with --yes will be refused until the settings match or\n'
        printf '  --accept-settings-change is given. Continuing with the plan.\n'
        return 0
    fi

    printf '\n[ERROR] this output root was last swept under different settings:\n' >&2
    printf '  Recorded:  %s\n' "$stored" >&2
    printf '  Requested: %s\n' "$current_settings" >&2
    printf '\n' >&2
    printf '  Days already done are skipped on the strength of an output file\n' >&2
    printf '  existing, with no check of what produced it. Continuing would mix\n' >&2
    printf '  two sets of encoding settings inside one apparent batch.\n' >&2
    printf '\n  Options:\n' >&2
    printf '    1. Match the recorded settings above, or\n' >&2
    printf '    2. Sweep into a different --run-dir, or\n' >&2
    printf '    3. Pass --accept-settings-change to record the new settings.\n' >&2
    printf '       Existing outputs are left as they are; only days still\n' >&2
    printf '       pending get the new settings. Use --redo as well to rebuild\n' >&2
    printf '       the whole tree consistently.\n' >&2
    printf '  Signature file: %s\n' "$settings_file" >&2
    exit 2
}

check_settings

# ------------------------------------------------------------------------------
# Day discovery and classification
# ------------------------------------------------------------------------------
# A day is done when a non-unverified .mp4 in the output root begins with its
# eight-digit id. The id rather than the full directory name, so that a day
# directory carrying a descriptive suffix still matches its output.
find_output() {
    [[ -d $output_root ]] || return 0
    find -L "$output_root" -maxdepth 1 -type f -name "${1}*.mp4" \
        ! -name '*.unverified.*' 2>/dev/null | sort | head -1
}
find_unverified() {
    [[ -d $output_root ]] || return 0
    find -L "$output_root" -maxdepth 1 -type f -name "${1}*.unverified.*" \
        2>/dev/null | sort | head -1
}

local -a day_dirs=() ignored_dirs=()
local d name
while IFS= read -r d; do
    [[ -n $d ]] || continue
    name=$(basename -- "$d")
    # Reported rather than passed over in silence: the AVCHD producer requires a
    # bare YYYYMMDD, so a directory named 20111224_bad would otherwise vanish
    # from the sweep entirely instead of being visibly declined.
    [[ $name =~ $day_pattern ]] || { ignored_dirs+=("$name"); continue; }
    if (( ${#only_days[@]} )); then
        local wanted=false want
        for want in "${only_days[@]}"; do
            [[ $name == "$want" || $name == "$want"[_-]* ]] && { wanted=true; break; }
        done
        $wanted || continue
    fi
    day_dirs+=("$d")
done < <(find -L "$input_root" -mindepth 1 -maxdepth 1 -type d -print | sort)

(( ${#day_dirs[@]} )) || die "no day directories matching $day_pattern under $input_root"

local -a pending=() done_days=() unverified_days=() empty_days=()
local day_dir day_id existing unverified
for day_dir in "${day_dirs[@]}"; do
    name=$(basename -- "$day_dir")
    day_id=${name:0:8}

    # A day with no source files is not pending work; it is a tree that needs
    # explaining. Report it rather than handing the producer a certain failure.
    if [[ -z $(find -L "$day_dir" -maxdepth 1 "${source_preopts[@]}" -type f \
        "${source_test[@]}" -print -quit 2>/dev/null) ]]; then
        empty_days+=("$name")
        continue
    fi

    unverified=$(find_unverified "$day_id")
    if [[ -n $unverified ]]; then
        unverified_days+=("$name")
        continue
    fi

    existing=$(find_output "$day_id")
    if [[ -n $existing ]] && ! $redo; then
        done_days+=("$name")
        continue
    fi
    pending+=("$day_dir")
done

log "Daily distribution sweep (--kind $kind)"
log "  Input root:   $input_root"
log "  Run:          $(basename -- "$run_dir")"
log "  Run directory: $run_dir"
log "  Sources:      $source_desc"
log "  Day dirs:     ${#day_dirs[@]}"
log "  Already done: ${#done_days[@]}"
log "  To encode:    ${#pending[@]}"
(( ${#passthrough[@]} )) && log "  Producer args: ${passthrough[*]}"

if (( ${#ignored_dirs[@]} )); then
    printf '\nIgnored, directory name is not a %s day (%s):\n' \
        "$kind" "$([[ $kind == avchd ]] && echo 'YYYYMMDD' || echo 'YYYYMMDD or YYYYMMDD_suffix')"
    printf '  %s\n' "${ignored_dirs[@]}"
fi
if (( ${#empty_days[@]} )); then
    printf '\nSkipped, no %s files:\n' "$source_desc"
    printf '  %s\n' "${empty_days[@]}"
fi
if (( ${#unverified_days[@]} )); then
    printf '\nSkipped, an earlier encode failed verification (investigate before retrying):\n'
    printf '  %s\n' "${unverified_days[@]}"
fi

if (( ${#pending[@]} == 0 )); then
    printf '\nNothing to encode.\n'
    if $assume_yes && (( ${#unverified_days[@]} == 0 )); then run_manifest_finish "$run_dir"; fi
    (( ${#unverified_days[@]} == 0 )) || exit 1
    exit 0
fi

local pending_before_limit=${#pending[@]}
if (( limit > 0 )) && (( ${#pending[@]} > limit )); then
    pending=("${pending[@]:0:limit}")
    log "  Limited to:   $limit"
fi

printf '\nPending days:\n'
for day_dir in "${pending[@]}"; do
    printf '  %s\n' "$(basename -- "$day_dir")"
done

local -a producer_args=(-y)
$redo && producer_args+=(-f)
producer_args+=(--run-dir "$run_dir")
producer_args+=(${passthrough[@]+"${passthrough[@]}"})

if ! $assume_yes; then
    # The encoding settings are the producer's to resolve, not this script's to
    # restate: CRF, preset, deinterlace mode and the resulting frame rate, and
    # the audio layout all have defaults that live there. Asking the producer
    # for its own plan keeps the two from drifting apart, at the cost of one
    # day's worth of probing. The settings are identical for every day in the
    # sweep, so probing the first pending day answers for all of them.
    if $probe; then
        local probe_day probe_name
        probe_day=${pending[0]}
        probe_name=$(basename -- "$probe_day")
        printf '\nProbed %s to report what this run would do:\n' "$probe_name"

        # Captured before filtering rather than piped into it. The filter stops
        # at the chapter listing, and stopping mid-pipe would close the pipe
        # under the producer, leaving it killed by SIGPIPE and — with pipefail
        # set — a successful probe indistinguishable from a failed one.
        local probe_out="" probe_status=0
        probe_out=$(VPT_PARENT_RUN="$run_dir" "$producer" "${producer_args[@]}" --dry-run "$probe_day" 2>&1) \
            || probe_status=$?

        if (( probe_status == 0 )); then
            # The producer reports one block mixing two different kinds of
            # value: the encoding settings, which this sweep applies uniformly
            # to every day, and facts read from the day it probed. Presented in
            # that order the settings are what a reader sees first, and the day
            # becomes an illustration rather than the headline. Lines are
            # classified by their label and reprinted intact, so nothing is
            # restated here and a label this script does not recognise is shown
            # rather than dropped.
            printf '%s\n' "$probe_out" | awk -v n="${#pending[@]}" -v day="$probe_name" '
                function emit(title, arr, count,   i) {
                    if (count == 0) return
                    printf "\n%s\n", title
                    for (i = 1; i <= count; i++) printf "%s\n", arr[i]
                }
                { raw_line = $0; sub(/^[[:space:]]+/, "  ", raw_line)
                  if (raw_line !~ /^[[:space:]]*$/) raw[++rn] = raw_line }
                /^[[:space:]]*\[audio\]/ {
                    line = $0; sub(/^[[:space:]]+/, "  ", line)
                    notes[++nn] = line; next
                }
                match($0, /^[[:space:]]*([A-Za-z][A-Za-z ]*):[[:space:]]/) {
                    label = $0
                    sub(/^[[:space:]]*/, "", label); sub(/:.*$/, "", label)
                    line = $0; sub(/^[[:space:]]+/, "  ", line)

                    if (label == "Audio") {
                        # "AAC 192k (from source stream a:0)" is a setting and a
                        # per-day fact in one line; split it so each lands under
                        # the heading that is true of it.
                        if (match(line, / \(.*\)[[:space:]]*$/)) {
                            detail = substr(line, RSTART + 2, RLENGTH - 3)
                            sub(/ \(.*\)[[:space:]]*$/, "", line)
                            settings[++sn] = line
                            perday[++pn] = sprintf("  Audio source:   %s", detail)
                        } else settings[++sn] = line
                        next
                    }
                    if (label ~ /^(Video|Deinterlace|Scale|Bottom mask|Colorimetry|CPU threads|AI processing)$/) {
                        settings[++sn] = line; next
                    }
                    if (label ~ /^(Source day|Source files|Input sizes|Duration|Chapters|Output|Log|SAR)$/) {
                        perday[++pn] = line; next
                    }
                    other[++on] = line; next
                }
                END {
                    # Classification depends on the producer\047s labels. If it
                    # reports in some other shape entirely, show what it said
                    # rather than a heading with nothing under it.
                    if (sn == 0 && pn == 0 && on == 0) {
                        print "\n  The producer reported this, in a shape this script could not"
                        print "  split into settings and per-day values:"
                        for (i = 1; i <= rn; i++) printf "  %s\n", raw[i]
                        exit
                    }
                    if (n == 1)
                        emit("Encoding settings for this run:", settings, sn)
                    else
                        emit(sprintf("Encoding settings — the same for all %d days below:", n), settings, sn)
                    emit("Other values reported by the producer:", other, on)

                    if (n == 1)
                        emit(sprintf("Values read from %s'"'"'s own files:", day), perday, pn)
                    else
                        emit(sprintf("Example — %s, the first day. Each day is read separately, so\nthese differ from day to day:", day), perday, pn)
                    emit("  Audio streams found in this day:", notes, nn)
                }
            '
        else
            printf '  Could not probe %s (exit %d). The day list above still stands;\n' \
                "$probe_name" "$probe_status"
            printf '  this day would fail the same way in a real run:\n'
            printf '%s\n' "$probe_out" | sed '/^[[:space:]]*$/d;s/^/    /'
        fi
    fi

    printf '\nThis is a plan only. One run per pending day, reading the day\n'
    printf 'directory named last. The first would be:\n\n'
    printf '  %s' "${producer##*/}"
    printf ' %q' "${producer_args[@]}"
    printf ' %q\n' "${pending[0]}"
    if (( ${#pending[@]} > 1 )); then
        printf '\nthen the same command for each of the other %d listed above.\n' \
            "$(( ${#pending[@]} - 1 ))"
    fi
    if (( ${#pending[@]} == 1 )); then
        printf '\nIts output file is written directly into\n  %s\n' "$output_root"
    else
        printf '\nAll %d output files are written directly into\n  %s\n' \
            "${#pending[@]}" "$output_root"
    fi
    printf 'as one MP4 per day; no subdirectories are created.\n'
    printf '\nRe-run with --yes to encode. Once running, stop it cleanly with\n\n'
    printf '  touch %q\n\n' "$stop_file"
    printf 'which ends the sweep after the day in progress finishes, leaving that\n'
    printf 'day complete. Ctrl+C stops sooner but abandons the day being encoded.\n'
    printf 'Either way the finished days stand and a plain re-run resumes.\n'
    exit 0
fi

# ------------------------------------------------------------------------------
# Encode
# ------------------------------------------------------------------------------
fmt_duration() {
    local total=$1 h m s
    h=$(( total / 3600 )); m=$(( (total % 3600) / 60 )); s=$(( total % 60 ))
    if (( h > 0 )); then printf '%dh %02dm %02ds' "$h" "$m" "$s"
    elif (( m > 0 )); then printf '%dm %02ds' "$m" "$s"
    else printf '%ds' "$s"; fi
}


# Stated at the start of every real run, not only in the plan: this is the one
# place a reader is certain to be looking when they later want it stopped, and
# it lands in sweep.log where it survives the terminal.
printf '\n'
log "To stop cleanly after the day in progress finishes, run:"
log "    touch $stop_file"
log "Ctrl+C stops sooner but abandons the day being encoded. Finished days"
log "stand either way, and a plain re-run resumes."

local encoded=0 failed=0 index=0 total_pending=${#pending[@]}
local elapsed_total=0
local -a failed_days=()
local log_file status started finished elapsed avg remaining eta

for day_dir in "${pending[@]}"; do
    if check_stop; then
        log "Stopping at the day boundary; $(( total_pending - index )) day(s) left unstarted."
        break
    fi

    name=$(basename -- "$day_dir")
    index=$(( index + 1 ))
    log_file="${log_root%/}/${name}.log"

    printf '\n'
    log "=== [$index/$total_pending] $name ==="
    log "Log: $log_file"

    # Estimated from this run's own completed days rather than a stored model:
    # the days differ in length, but after a couple of them the average is a
    # good enough answer to "can I leave this running overnight".
    if (( encoded > 0 )); then
        avg=$(( elapsed_total / encoded ))
        remaining=$(( avg * (total_pending - index + 1) ))
        eta=$(date -d "+${remaining} seconds" '+%a %H:%M' 2>/dev/null || echo 'unknown')
        log "Average $(fmt_duration "$avg")/day so far; ~$(fmt_duration "$remaining") left (ETA $eta)"
    fi

    started=$(date +%s)
    status=0
    # Both producers write their own per-day log inside the run, so their output
    # is captured once by the tool that produced it. What reaches here still
    # flows to the terminal and to the sweep's own log.
    VPT_PARENT_RUN="$run_dir" "$producer" "${producer_args[@]}" "$day_dir" 2>&1 || status=$?
    finished=$(date +%s)
    elapsed=$(( finished - started ))

    # SIGINT/SIGTERM reaches the foreground producer as well as this wrapper.
    # Its non-zero status means this day was abandoned, not that the sweep's
    # ordinary failure policy should override the documented stopped status.
    if $stop_requested; then
        log "[ABANDONED] $name after $(fmt_duration "$elapsed"); it will be retried"
        break
    fi

    if (( status == 0 )); then
        encoded=$(( encoded + 1 ))
        elapsed_total=$(( elapsed_total + elapsed ))
        log "[OK] $name in $(fmt_duration "$elapsed")"
    else
        failed=$(( failed + 1 ))
        failed_days+=("$name")
        log "[FAILED] $name (exit $status) after $(fmt_duration "$elapsed"), see $log_file"
        if ! $keep_going; then
            log "Stopping. Re-run with --keep-going to continue past failures."
            break
        fi
    fi
done

printf '\n'
if $stop_requested; then
    log "Sweep stopped cleanly before completion (--kind $kind)"
else
    log "Sweep complete (--kind $kind)"
fi
log "  Encoded: $encoded of $total_pending pending"
log "  Failed:  $failed"
(( failed )) && log "  Failed days: ${failed_days[*]}"
(( encoded )) && log "  Total encode time: $(fmt_duration "$elapsed_total")"
log "  Run: $run_dir"
log "Audit the results with:"
log "  ${script_dir}/check_daily_distribution.sh --kind $kind --input-root $(printf '%q' "$input_root") --run-dir $(printf '%q' "$run_dir")"
log "Save it with:"
log "  rsync -a $run_dir /media/<destination>/"

if (( failed == 0 && encoded == pending_before_limit && ${#unverified_days[@]} == 0 )) && ! $stop_requested; then
    run_manifest_finish "$run_dir" || die "could not finalise run manifest"
fi

(( failed == 0 )) || exit 1
$stop_requested && exit 3
exit 0

}

# Sourced rather than run, the tool defines its functions and does nothing, so
# the tests can exercise them without starting a sweep.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # Complete parsing before a long sweep begins.
