#!/usr/bin/env bash
# EXAMPLE: encode a collection's tape captures as non-AI distribution copies,
# skipping the ones already done wherever they have since been filed.
#
# The settings are one collection's, not a recommendation:
#
#   naming        hi8*  Hi8 analog via Digital8/FireWire      hi8 profile, mask 8
#                 vhs*  VHS via camcorder S-Video passthrough vhs profile, mask 8
#                 dv.YYYYMMDD-HHMMSS.*  Digital8 native       digital8, mask 0
#   encode        native size, bwdif field-rate (~60fps), x264 CRF 23 slower,
#                 AAC 192k in MP4 -- batch_enhance_video.sh's fixed policy --
#                 with every source's chapters forced as keyframes and embedded.
#   output        docs/output-layout.md: the batch writes into
#                 ~/VideoPreservation/non-ai/<run-id>/videos/, each copy named
#                 with its settings (<stem>_hi8dv_60fps_crf23_mask8_<ts>.mp4),
#                 the name the collection files it under, without its run.json.
#   filing        a run under non-ai/ or under a --completed-dir counts when its
#                 settings match this policy and it has finished: until then a
#                 copy may still be waiting for its chapters, and running the
#                 same captures again continues that run. A copy filed out of
#                 its run is found by name in enhanced/non-ai/ beside the capture.
#   captures      with none named, DEFAULT_SOURCES from the uncommitted
#                 enhance_tape_distribution_settings_wrapper.sh beside this
#                 script, since which of a tape's captures is the current one
#                 cannot be told from a filename.
#
# batch_enhance_video.sh infers nothing from filenames and only skips work
# completed in its own run. Both are right for a general tool, and both are
# why this wrapper exists: the naming convention is how the signal path was
# written down, and a copy saved out of its run is still done.
#
# Copy and edit this for another collection. The SETTINGS block, the case
# statement in classify() and the settings file are the only collection-specific
# parts.

{
VERSION="1.0.0"

# ---- SETTINGS: this collection's distribution policy ------------------------
SCALE=1            # 1 = native 720x480; 2 = 2x upscale
FRAME_RATE=60      # 60 = field-rate bwdif (~60fps); 30 = frame-rate
CRF=23
AUDIO=aac          # aac (MP4) or pcm (MKV)
FILED_SUBDIR=enhanced/non-ai   # where copies are filed beside captures; "" to disable
# -----------------------------------------------------------------------------

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

usage() {
    cat <<'EOF'
Usage:
  enhance_tape_distribution.sh [OPTIONS] [SOURCE...]

Description:
  Encode tape captures as native-resolution distribution copies with
  batch_enhance_video.sh, using the settings this collection's completed runs
  used. Each capture's source type and bottom mask come from its filename.
  Captures whose finished copy already exists -- in any run directory or
  filed beside the capture -- are skipped, so the same glob can be rerun
  after adding or repairing a tape and only the new work happens.

Arguments:
  SOURCE                Capture (.dv or .avi). All sources in one call must
                        be of the same type; run once per type otherwise.
                        With none, DEFAULT_SOURCES from
                        enhance_tape_distribution_settings_wrapper.sh beside
                        this script.

Options:
  --completed-dir DIR   Also look for finished copies in DIR itself and in
                        DIR/*/videos/, so DIR may be an archive root holding
                        saved run directories. Repeatable.
  --output-dir DIR      Passed to batch_enhance_video.sh: write the videos
                        here instead of into the run directory.
  --no-chapters         Passed to batch_enhance_video.sh: encode without
                        chapters. Otherwise every capture needs its
                        <stem>.annotations/chapters.txt, and the batch stops
                        before its first encode if one is missing.
  --force               Encode even when a finished copy exists.
  --batch PATH          batch_enhance_video.sh to call (default: the copy in
                        the repository containing this script).
  --dry-run             Print the plan and the command; run nothing.
  --yes                 Pass --yes to the batch, for unattended use. Without
                        it each capture pauses at its preflight summary.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Naming conventions this example knows (edit classify() for your own):
  hi8*                  Hi8 analog via Digital8 FireWire   type hi8, mask 8
  vhs*                  VHS via camcorder passthrough      type vhs, mask 8
  dv.YYYYMMDD-HHMMSS.*  Digital8 native capture            type digital8, mask 0

  A name matching none of these is refused rather than guessed at: the wrong
  mask either leaves head-switching noise in the copy or blacks out picture.

Where the videos go:
  The batch writes into $VIDEO_PRESERVATION_ROOT/non-ai/<run-id>/videos/
  (default ~/VideoPreservation/non-ai), one run for the whole batch, with
  run.json, run.log, logs/ and state/ beside it. Each copy is named with its
  settings, <stem>_<profile>[_2x]_<60|30>fps_crf<N>_mask<M>_<ts>.mp4, so it
  keeps them when filed without its run.json. --output-dir is passed through
  for the cases the batch documents; the run then records the videos as
  external references.

Where finished copies are looked for:
  Run directories: every run under non-ai/ and under each --completed-dir.
  A run counts when its run.json settings match this policy (profile, scale,
  frame rate, CRF, audio, mask) and its videos list names the capture's copy,
  present and non-empty. A batch run counts once it has finished; until then
  its captures stay pending, and running the same captures again continues it,
  skipping what it completed and finishing a copy still waiting for chapters.
  A run made with --no-chapters does not count unless --no-chapters is given.
  Filed copies: each --completed-dir itself and <capture dir>/enhanced/non-ai/,
  by that settings name, unless an unfinished run holds the file.
  A repaired capture has its own stem (..._repaired.dv), so it is pending
  until its own copy exists; retiring the superseded copy is a separate
  decision.

Examples:
  enhance_tape_distribution.sh --dry-run
  enhance_tape_distribution.sh --yes
  enhance_tape_distribution.sh --yes /archive/Hi8/hi8_tape1_repaired.dv
  enhance_tape_distribution.sh --completed-dir /media/archive/non-ai dv.20070101-120000.avi

Exit status:
  0  Nothing pending, or the batch completed.
  1  batch_enhance_video.sh reported a failure.
  2  Usage error, unrecognised capture name, mixed source types, or a
     missing dependency.

Dependencies:
  batch_enhance_video.sh (and through it enhance_video.sh), python3, find,
  realpath
EOF
}

# classify NAME -> prints "type mask" or nothing when the name is unknown.
classify() {
    case $1 in
        hi8*)                              echo "hi8 8" ;;
        vhs*)                              echo "vhs 8" ;;
        dv.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].*)
                                           echo "digital8 0" ;;
        *)                                 return 0 ;;
    esac
}

# The profile label enhance_video.sh puts in the output name, per source type.
profile_for() {
    case $1 in
        hi8) echo hi8dv ;;
        vhs) echo vhsdv ;;
        digital8) echo dv ;;
    esac
}

main() {
    set -euo pipefail

    local batch="" dry_run=false force=false yes=false no_chapters=false output_dir=""
    local -a completed_dirs=() sources=()
    while (($#)); do
        case $1 in
            -h|--help)        usage; exit 0 ;;
            -V|--version)     printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
            --completed-dir)  (($# >= 2)) || usage_error "--completed-dir requires a directory"
                              completed_dirs+=("$2"); shift 2 ;;
            --output-dir)     (($# >= 2)) || usage_error "--output-dir requires a directory"
                              output_dir=$2; shift 2 ;;
            --batch)          (($# >= 2)) || usage_error "--batch requires a path"
                              batch=$2; shift 2 ;;
            --no-chapters)    no_chapters=true; shift ;;
            --force)          force=true; shift ;;
            --dry-run)        dry_run=true; shift ;;
            --yes|-y)         yes=true; shift ;;
            --)               shift; sources+=("$@"); break ;;
            -*)               usage_error "unknown option: $1" ;;
            *)                sources+=("$1"); shift ;;
        esac
    done
    local script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    local settings="$script_dir/enhance_tape_distribution_settings_wrapper.sh"
    if ((${#sources[@]} == 0)) && [[ -f $settings ]]; then
        # shellcheck source=/dev/null
        source "$settings"
        sources=("${DEFAULT_SOURCES[@]}")
    fi
    ((${#sources[@]})) || usage_error "at least one SOURCE is required"

    [[ -n $batch ]] || batch="$script_dir/../video_processing/batch_enhance_video.sh"
    [[ -x $batch ]] || { printf '[ERROR] batch_enhance_video.sh not found or not executable: %s\n' "$batch" >&2; exit 2; }
    batch=$(realpath -- "$batch")
    for cmd in find realpath python3; do
        command -v "$cmd" >/dev/null 2>&1 || { printf '[ERROR] Required command not found: %s\n' "$cmd" >&2; exit 2; }
    done
    # shellcheck source=../lib/run_lib.sh
    source "$script_dir/../lib/run_lib.sh" || { printf '[ERROR] lib/run_lib.sh not found beside this repository copy\n' >&2; exit 2; }

    # Classify every source before doing anything, so one unknown name stops
    # the whole call rather than surfacing after hours of encoding.
    local src name cls type mask common_type="" common_mask=""
    local -a unknown=()
    for src in "${sources[@]}"; do
        [[ -f $src ]] || { printf '[ERROR] Not a file: %s\n' "$src" >&2; exit 2; }
        name=$(basename -- "$src")
        cls=$(classify "$name")
        if [[ -z $cls ]]; then unknown+=("$name"); continue; fi
        read -r type mask <<<"$cls"
        if [[ -z $common_type ]]; then common_type=$type; common_mask=$mask
        elif [[ $type != "$common_type" ]]; then
            printf '[ERROR] Mixed source types in one call: %s is %s, %s is %s. Run once per type.\n' \
                "${sources[0]##*/}" "$common_type" "$name" "$type" >&2
            exit 2
        fi
    done
    if ((${#unknown[@]})); then
        printf '[ERROR] Capture name matches no known convention; refusing to guess its mask:\n' >&2
        printf '        %s\n' "${unknown[@]}" >&2
        exit 2
    fi

    local profile scale_label="" ext
    profile=$(profile_for "$common_type")
    (( SCALE == 1 )) || scale_label="_${SCALE}x"
    [[ $AUDIO == pcm ]] && ext=mkv || ext=mp4

    # Every place a finished copy may be. Run directories are checked through
    # their run.json; loose directories by filename.
    local -a run_dirs=() flat_dirs=()
    local run_dir d
    for run_dir in "$(run_root)"/*/; do
        [[ -f ${run_dir}run.json ]] && run_dirs+=("${run_dir%/}")
    done
    for d in "${completed_dirs[@]}"; do
        [[ -d $d ]] || { printf '[ERROR] --completed-dir is not a directory: %s\n' "$d" >&2; exit 2; }
        d=$(realpath -- "$d")
        flat_dirs+=("$d")
        for run_dir in "$d"/*/; do
            [[ -f ${run_dir}run.json ]] && run_dirs+=("${run_dir%/}")
        done
    done

    # Copies held by a run that has not finished. One may still be waiting for
    # its chapters, and a run can write straight into a filing folder, so a
    # finished-looking name there proves nothing until the run says so.
    local -A unfinished=()
    local copy
    if ((${#run_dirs[@]})); then
        while IFS= read -r -d '' copy; do
            unfinished[$copy]=1
        done < <(python3 - "${run_dirs[@]}" <<'PY'
import json, os, sys
for run in sys.argv[1:]:
    try:
        with open(os.path.join(run, "run.json"), encoding="utf-8") as fh:
            rec = json.load(fh)
    except (OSError, ValueError):
        continue
    if rec.get("finished"):
        continue
    for entry in rec.get("videos") or []:
        path = entry.get("path") if isinstance(entry, dict) else entry
        if path:
            sys.stdout.write(os.path.realpath(os.path.join(run, path)) + "\0")
PY
        )
    fi

    # find_filed DIR PATTERN -> prints a finished copy in DIR, or nothing.
    find_filed() {
        local candidate
        while IFS= read -r -d '' candidate; do
            [[ -z ${unfinished[$(realpath -- "$candidate")]:-} ]] || continue
            printf '%s\n' "$candidate"
            return 0
        done < <(find "$1" -maxdepth 1 -type f -size +0c -name "$2" -print0 2>/dev/null)
    }

    # find_in_runs STEM EXT -> prints the finished video's path, or nothing.
    # Settings are compared as batch_enhance_video.sh and enhance_video.sh
    # record them: the batch stores frame_rate 60|30 and audio aac|pcm, the
    # encoder stores deinterlace_mode 1|0 and its audio plan text.
    find_in_runs() {
        ((${#run_dirs[@]})) || return 0
        python3 - "$1" "$2" "$3" "$profile" "$SCALE" "$FRAME_RATE" "$CRF" "$AUDIO" "$common_mask" \
            "$no_chapters" "${run_dirs[@]}" <<'PY'
import fnmatch, json, os, sys
stem, ext, pattern, profile, scale, fps, crf, audio, mask, no_chapters = sys.argv[1:11]
want_mode = "1" if fps == "60" else "0"
video = f"{stem}.{ext}"
for run in sys.argv[11:]:
    try:
        with open(os.path.join(run, "run.json"), encoding="utf-8") as fh:
            rec = json.load(fh)
    except (OSError, ValueError):
        continue
    s = rec.get("settings") or {}
    if (s.get("profile") != profile or str(s.get("scale")) != scale
            or str(s.get("crf")) != crf or str(s.get("mask")) != mask):
        continue
    if "frame_rate" in s:
        if str(s["frame_rate"]) != fps: continue
    elif str(s.get("deinterlace_mode")) != want_mode:
        continue
    if audio not in str(s.get("audio", "")).lower():
        continue
    chapters = s.get("chapters")
    if chapters == "none" and no_chapters == "false":
        continue
    if chapters not in (None, "none") and not rec.get("finished"):
        continue
    for entry in rec.get("videos") or []:
        path = entry.get("path") if isinstance(entry, dict) else entry
        name = os.path.basename(path) if path else ""
        if name != video and not fnmatch.fnmatchcase(name, pattern):
            continue
        full = path if os.path.isabs(path) else os.path.join(run, path)
        if os.path.isfile(full) and os.path.getsize(full) > 0:
            print(full); sys.exit(0)
PY
    }

    printf 'Policy:  %s profile, mask %s, %sx, %sfps, CRF %s, %s -> .%s\n' \
        "$profile" "$common_mask" "$SCALE" "$FRAME_RATE" "$CRF" "$AUDIO" "$ext"
    if [[ -n $output_dir ]]; then
        printf 'Videos:  %s/\n' "$output_dir"
    else
        printf 'Videos:  %s/<run-id>/videos/\n' "$(run_root)"
    fi
    printf 'Looking in %d run director%s under %s' "${#run_dirs[@]}" \
        "$( ((${#run_dirs[@]} == 1)) && echo y || echo ies)" "$(run_root)"
    ((${#completed_dirs[@]} == 0)) || printf ' and %d --completed-dir' "${#completed_dirs[@]}"
    [[ -z $FILED_SUBDIR ]] || printf ', plus %s/ beside each capture' "$FILED_SUBDIR"
    printf '\n\n'

    local -a pending=()
    local stem pattern found filed
    for src in "${sources[@]}"; do
        name=$(basename -- "$src"); stem=${name%.*}
        pattern="${stem}_${profile}${scale_label}_${FRAME_RATE}fps_crf${CRF}_mask${common_mask}_*.${ext}"
        found=$(find_in_runs "$stem" "$ext" "$pattern")
        filed=""
        [[ -z $FILED_SUBDIR ]] || filed="$(dirname -- "$(realpath -- "$src")")/$FILED_SUBDIR"
        for d in "${flat_dirs[@]}" "$filed"; do
            [[ -n $found ]] && break
            [[ -d $d ]] || continue
            found=$(find_filed "$d" "$pattern")
        done
        if [[ -n $found && $force == false ]]; then
            printf '[DONE]    %s\n          %s\n' "$name" "$found"
        else
            [[ -n $found ]] && printf '[FORCE]   %s (copy exists: %s)\n' "$name" "$found" \
                            || printf '[PENDING] %s\n' "$name"
            pending+=("$(realpath -- "$src")")
        fi
    done
    printf '\n%d of %d pending.\n' "${#pending[@]}" "${#sources[@]}"
    ((${#pending[@]})) || exit 0

    local -a cmd=("$batch" --source-type "$common_type" --scale "$SCALE"
                  --frame-rate "$FRAME_RATE" --crf "$CRF" --audio "$AUDIO"
                  --mask "$common_mask" --settings-in-name)
    [[ -z $output_dir ]] || cmd+=(--output-dir "$output_dir")
    [[ $no_chapters == false ]] || cmd+=(--no-chapters)
    [[ $yes == false ]] || cmd+=(--yes)
    cmd+=("${pending[@]}")

    printf '\nCommand:\n'
    printf '  %q' "${cmd[0]}"; printf ' %q' "${cmd[@]:1}"; printf '\n'
    if [[ $dry_run == true ]]; then
        printf '\nDry run: nothing started.\n'
        exit 0
    fi
    printf '\n'
    "${cmd[@]}"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
