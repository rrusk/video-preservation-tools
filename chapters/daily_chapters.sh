#!/usr/bin/env bash
# Edit, compare, or transfer chapters embedded in equivalent daily videos.
# Temporary annotation files are used only to drive the existing visual editor.

VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage:
  daily_chapters.sh [OPTIONS] edit VIDEO
  daily_chapters.sh [OPTIONS] copy SOURCE TARGET
  daily_chapters.sh [OPTIONS] compare LEFT RIGHT

Commands:
  edit      Extract VIDEO's embedded chapters, edit them while viewing VIDEO,
            and write the edited chapters back into the same container.
  copy      Copy embedded chapters from SOURCE to TARGET without re-encoding.
  compare   Compare embedded chapter times and titles without changing files.

Options:
      --tolerance SEC  Maximum duration difference accepted by copy.
                       Default: 1.0 second.
      --dry-run        With copy, verify and show what would be transferred.
      --silence-threshold DB
                       Peak level at or below which an audio track is reported
                       as silent. Default: -90 (the 16-bit noise floor).
  -y, --yes            Apply edit/copy results without confirmation.
  -f, --force          Permit copy when durations differ beyond the tolerance.
  -h, --help           Show this help and exit.
  -V, --version        Show the version and exit.

Supported containers are MP4 and MKV. Video and audio streams are never
re-encoded. MP4 changes require a lossless container remux; MKV chapter
metadata is updated in place. A successful edit leaves no annotations beside
the video. If an edited session is interrupted or fails before verified
application, a *.daily-chapters-recovery.annotations directory is retained
beside the video so the chapter work cannot disappear with temporary cleanup.

Because every rename is written straight into that directory, edit requires the
directory holding VIDEO to be writable: durability of an in-progress edit takes
precedence over being able to edit a video on a read-only archive. Copy such a
video to writable storage first, edit it there, and copy it back. A session
interrupted before any rename is recognized on the next run as an abandoned
unchanged session, reported, and removed rather than offered as a recovery.
MKV chapter updates are made in place, so an MKV itself must also be writable;
that permission is checked before the viewer opens. MP4 is replaced atomically,
so its directory permission, rather than its existing file mode, controls the
write.

Chapters reach the container through one implementation, shared with the rest
of the toolkit: chapters.sh apply, which uses MP4Box for MP4 and mkvpropedit
for MKV, validates every mark against the media duration, and confirms the
video, audio, and subtitle streams survived before publishing. Data streams
are deliberately outside that check, because an MP4's outgoing chapter track
is itself a data stream and is expected to disappear -- an unrelated
timed-data track in some other MP4 would not be protected by it. This tool
does not write chapter metadata itself.

Before handing the file over it reports the stream layout, and when a file
carries more than one audio track it names any that are digitally silent, so a
dub or placeholder track is visible rather than assumed. Nothing is dropped: a
chapter edit is metadata work, and removing an audio track is a separate,
deliberate operation.

Examples:
  daily_chapters.sh edit 20060422_distribution_60fps_crf20.mp4
  daily_chapters.sh copy 20060422_distribution.mp4 20060422_enhanced.mkv
  daily_chapters.sh compare 20060422_distribution.mp4 20060422_enhanced.mkv

Dependencies:
  edit requires flock (provided by the util-linux package) to prevent two
  viewers from editing the same recovery sidecar at once. A lock is released
  automatically after the complete editing process tree exits, including
  after an interruption or SIGKILL.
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
    require_command() {
        command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
    }
    container_type() {
        local extension=${1##*.}
        case "${extension,,}" in
            mp4|m4v) printf 'mp4\n' ;;
            mkv) printf 'mkv\n' ;;
            *) return 1 ;;
        esac
    }
    media_duration() {
        ffprobe -v error -show_entries format=duration \
            -of default=noprint_wrappers=1:nokey=1 "$1"
    }
    extract_chapters() {
        local media=$1 raw=$2 ogm=$3
        python3 - "$media" "$raw" "$ogm" <<'PY'
import json
import subprocess
import sys

media, raw_path, ogm_path = sys.argv[1:4]
probe = subprocess.run(
    ["ffprobe", "-v", "error", "-show_chapters", "-of", "json", media],
    check=True, capture_output=True, text=True)
chapters = []
for number, chapter in enumerate(json.loads(probe.stdout).get("chapters", []), 1):
    try:
        seconds = float(chapter["start_time"])
    except (KeyError, TypeError, ValueError):
        continue
    tags = chapter.get("tags") or {}
    title = tags.get("title") or tags.get("TITLE") or f"Chapter {number}"
    title = str(title).replace("\t", " ").replace("\r", " ").replace("\n", " ")
    chapters.append((seconds, title))
chapters.sort(key=lambda item: item[0])

with open(raw_path, "w", encoding="utf-8") as raw:
    raw.write("dv_secs\ttc\ttitle\n")
    for seconds, title in chapters:
        hours = int(seconds // 3600)
        minutes = int((seconds % 3600) // 60)
        remainder = seconds % 60
        raw.write(
            f"{seconds:.6f}\t{hours:02d}:{minutes:02d}:{remainder:06.3f}\t{title}\n")

with open(ogm_path, "w", encoding="utf-8") as ogm:
    for number, (seconds, title) in enumerate(chapters, 1):
        hours = int(seconds // 3600)
        minutes = int((seconds % 3600) // 60)
        remainder = seconds % 60
        ogm.write(f"CHAPTER{number:02d}={hours:02d}:{minutes:02d}:{remainder:06.3f}\n")
        ogm.write(f"CHAPTER{number:02d}NAME={title}\n")
PY
    }
    chapter_count() {
        awk -F '\t' 'NR > 1 && NF >= 3 {count++} END {print count+0}' "$1"
    }
    show_chapters() {
        local raw=$1
        awk -F '\t' 'NR > 1 && NF >= 3 {printf "  %3d  %-12s  %s\n", NR-1, $2, $3}' "$raw"
    }
    chapters_equal() {
        local left=$1 right=$2
        python3 - "$left" "$right" <<'PY'
import sys

def load(path):
    rows = []
    with open(path, encoding="utf-8") as source:
        next(source, None)
        for line in source:
            fields = line.rstrip("\n").split("\t", 2)
            if len(fields) == 3:
                rows.append((float(fields[0]), fields[2]))
    return rows

left, right = map(load, sys.argv[1:3])
if len(left) != len(right):
    raise SystemExit(1)
for (left_time, left_title), (right_time, right_title) in zip(left, right):
    # Titles are compared without surrounding whitespace. A chapter title in an
    # MP4 text track comes back trimmed no matter what was written, so a title
    # that differs only there is not a difference the container can hold: a
    # strict comparison would fail verification of a write that was correct,
    # and would report a whitespace-only edit as a change worth applying.
    if abs(left_time - right_time) > 0.001 or left_title.strip() != right_title.strip():
        raise SystemExit(1)
PY
    }
    verify_applied_chapters() {
        local media=$1 expected_raw=$2 verify_raw=$3 verify_ogm=$4
        extract_chapters "$media" "$verify_raw" "$verify_ogm"
        chapters_equal "$expected_raw" "$verify_raw" || \
            die "chapter verification failed after updating: $media"
    }
    stream_counts() {  # stream_counts <media> -> "<video> <audio> <other>"
        ffprobe -v error -show_entries stream=codec_type -of default=nw=1:nk=1 "$1" |
            awk '$0 == "video" {v++} $0 == "audio" {a++} \
                 $0 != "video" && $0 != "audio" {o++} \
                 END {printf "%d %d %d", v+0, a+0, o+0}'
    }
    # Peak level of one audio track, in dB. volumedetect reports -91.0 dB for
    # all-zero samples (the 16-bit noise floor), so a threshold just above that
    # separates a genuinely silent track from quiet content. A track with no
    # decodable samples prints nothing and is reported as silent by exit status.
    audio_peak_db() {  # audio_peak_db <media> <audio ordinal>
        local peak
        peak=$(ffmpeg -hide_banner -nostdin -v info -i "$1" -map "0:a:$2" \
            -af volumedetect -f null - 2>&1 |
            sed -n 's/.*max_volume: \(-\?[0-9.]*\) dB.*/\1/p' | tail -n 1)
        [[ -n "$peak" ]] || return 1
        printf '%s\n' "$peak"
    }
    # What is in the file, said out loud before it is handed to the writer.
    # Silence is only measured when there is more than one audio track: that is
    # the case where a dub or placeholder track can hide, and it keeps the
    # ordinary single-track file free of a full audio decode it cannot act on.
    report_streams() {  # report_streams <media>
        local media=$1 counts video_count audio_count other_count
        counts=$(stream_counts "$media")
        read -r video_count audio_count other_count <<<"$counts"
        (( video_count > 0 )) || die "no video stream in: $media"
        printf '  Streams:         %d video, %d audio, %d other\n' \
            "$video_count" "$audio_count" "$other_count"
        (( audio_count > 1 )) || return 0
        local ordinal=0 peak
        while (( ordinal < audio_count )); do
            if ! peak=$(audio_peak_db "$media" "$ordinal"); then
                printf '  Silent audio:    track %d (no audible samples)\n' \
                    "$((ordinal + 1))"
            elif awk -v p="$peak" -v t="$silence_threshold" \
                    'BEGIN {exit !(p <= t)}'; then
                printf '  Silent audio:    track %d (%s dB)\n' \
                    "$((ordinal + 1))" "$peak"
            fi
            ordinal=$((ordinal + 1))
        done
    }
    # Chapters reach the container through exactly one implementation. Writing
    # them a second way here is precisely how this tool drifted: it grew an
    # FFmpeg remux while the rest of the toolkit had already settled on MP4Box
    # for MP4, with bounds checking, stream verification, and atomic publish
    # that this file had no equivalent of.
    apply_chapters() {
        local target=$1 raw=$2 ogm=$3
        local verify_raw="$work_dir/verify_raw.tsv"
        local verify_ogm="$work_dir/verify_chapters.txt"
        report_streams "$target"
        "$script_dir/chapters.sh" apply --yes "$target" "$ogm" || \
            die "chapter application failed: $target"
        # The shared writer validates its own work. This second reading proves
        # the marks in the published file are the ones this session edited.
        verify_applied_chapters "$target" "$raw" "$verify_raw" "$verify_ogm"
    }
    confirm_apply() {
        local prompt=$1 default=${2:-no}
        if [[ "$assume_yes" == true ]]; then
            return 0
        fi
        [[ -t 0 ]] || die "confirmation requires a terminal; use --yes"
        if [[ "$default" == yes ]]; then
            printf '%s [Y/n] ' "$prompt"
        else
            printf '%s [y/N] ' "$prompt"
        fi
        local answer
        read -r answer </dev/tty
        [[ -z "$answer" && "$default" == yes ]] && return 0
        [[ "$answer" =~ ^[Yy]$ ]]
    }
    confirm_discard_edits() {
        local video_name=$1 answer
        printf 'Type DISCARD to permanently discard all chapter edits to %s: ' \
            "$video_name"
        read -r answer </dev/tty
        [[ "$answer" == DISCARD ]]
    }
    # An incomplete sidecar can hold real work: a SIGKILL during extraction, or
    # any other abnormal failure, leaves one behind. Deciding it is expendable
    # is the operator's call and stays manual for that reason -- but recovering
    # from a state this tool created must not require reading this script, so
    # name both artifacts rather than describing them.
    # The lock is inherited by everything the session starts, which is what
    # keeps a sidecar protected while a viewer outlives its wrapper. The cost is
    # that a process which outlived the whole session holds it too, so say how
    # to get unstuck rather than leaving an unopenable sidecar with no remedy.
    die_session_active() {
        local video_path=$1 directory=$2 media=$3
        {
            printf '[ERROR] Another chapter edit session is active for this video:\n'
            printf '  video:     %s\n' "$video_path"
            printf '  directory: %s\n' "$directory"
            printf '  symlink:   %s\n' "$media"
            printf 'That session is still writing into its recovery sidecar. Finish or close\n'
            printf 'its viewer, then run this command again. If no such session is running, a\n'
            printf 'process outlived it and still holds the lock: inspect that directory, and\n'
            printf 'once you are sure it holds no work you need, remove it and its symlink.\n'
        } >&2
        exit 1
    }
    die_incomplete_recovery() {
        local directory=$1 media=$2
        {
            printf '[ERROR] Incomplete chapter recovery exists:\n'
            printf '  directory: %s\n' "$directory"
            printf '  symlink:   %s\n' "$media"
            printf 'Inspect it before continuing. If it contains no work you need, remove that\n'
            printf 'directory and its matching recovery-media symlink, then run this command again.\n'
        } >&2
        exit 1
    }

    local tolerance="1.0"
    local silence_threshold="-90"
    local dry_run=false
    local assume_yes=false
    local force=false
    local command=""
    local -a operands=()

    while (( $# > 0 )); do
        case "$1" in
            --tolerance)
                require_value "$@"; tolerance="$2"; shift 2 ;;
            --tolerance=*) tolerance="${1#*=}"; shift ;;
            --silence-threshold)
                require_value "$@"; silence_threshold="$2"; shift 2 ;;
            --silence-threshold=*) silence_threshold="${1#*=}"; shift ;;
            --dry-run) dry_run=true; shift ;;
            -y|--yes) assume_yes=true; shift ;;
            -f|--force) force=true; shift ;;
            -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
            -h|--help) usage; exit 0 ;;
            --) shift; operands+=("$@"); break ;;
            -*) usage_error "unknown option: $1" ;;
            edit|copy|compare)
                [[ -z "$command" ]] || usage_error "multiple commands supplied"
                command="$1"; shift ;;
            *) operands+=("$1"); shift ;;
        esac
    done

    [[ "$tolerance" =~ ^[0-9]+([.][0-9]+)?$ ]] || \
        usage_error "--tolerance must be a non-negative number"
    [[ "$silence_threshold" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || \
        usage_error "--silence-threshold must be a number in dB"
    [[ -n "$command" ]] || usage_error "a command is required: edit, copy, or compare"
    case "$command" in
        edit) (( ${#operands[@]} == 1 )) || usage_error "edit requires exactly one VIDEO" ;;
        copy|compare) (( ${#operands[@]} == 2 )) || usage_error "$command requires exactly two videos" ;;
    esac
    [[ "$command" == copy || "$dry_run" == false ]] || \
        usage_error "--dry-run is only valid with copy"

    require_command ffprobe
    require_command python3

    local operand
    for operand in "${operands[@]}"; do
        [[ -f "$operand" ]] || die "video not found: $operand"
        container_type "$operand" >/dev/null || die "unsupported container (expected MP4 or MKV): $operand"
    done

    # cleanup() and preserve_edited_sidecar() read script_dir, work_dir and
    # the edit-session state below, so these are globals. When set -e ends
    # the script inside a function, bash leaves the function, and its locals,
    # before it runs the EXIT trap; only an explicit exit runs the trap with
    # them still in scope.
    declare -g script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    local chapters_cmd="$script_dir/chapters.sh"
    declare -g work_dir
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/daily_chapters.XXXXXX")
    # Edit-session state used by cleanup as well as the normal path. Editing
    # happens in a persistent sidecar beside the video from the outset; /tmp
    # contains verification scratch only. This keeps every completed rename
    # durable even if the process is killed before the viewer returns.
    declare -g edit_video="" original_raw="" working_raw="" working_ogm=""
    declare -g recovery_dir="" recovery_media="" edit_finalized=false
    # This distinguishes an incomplete sidecar made by this invocation from
    # one found at startup. The former cannot contain user edits because the
    # viewer has not opened yet, so cleanup may remove it; the latter must
    # remain untouched for diagnosis.
    declare -g recovery_created=false
    # A recovery directory is a fixed path derived from the video, so two edits
    # of the same video would otherwise share one sidecar. The lock is held for
    # the life of the session on a file inside that directory: the kernel drops
    # it when this process exits, however it exits, so a SIGKILL leaves the
    # recovery unlocked and legible to the next run without a stale-pid dance.
    local lock_fd="" lock_file=""
    hold_session_lock() {  # 0 when this process now holds it, 1 when another does
        # No 2>/dev/null here: on an exec with no command the redirection
        # applies to this shell for the rest of the run, which would silence
        # every later diagnostic.
        exec {lock_fd}>"$lock_file" || return 1
        flock -n "$lock_fd" && return 0
        exec {lock_fd}>&-
        lock_fd=""
        return 1
    }
    release_session_lock() {
        [[ -n "$lock_fd" ]] || return 0
        exec {lock_fd}>&-
        lock_fd=""
    }
    # session_live becomes true only once the sidecar and its media symlink are
    # both complete, which is the first moment an edit can exist. Before that
    # there is nothing to preserve, so a failure to create the sidecar must not
    # be reported as endangered work or hold the temporary directory open.
    declare -g session_live=false
    preserve_edited_sidecar() {
        [[ "$session_live" == true && "$edit_finalized" == false ]] || return 0
        if [[ ! -d "$recovery_dir" || ! -f "$original_raw" || \
              ! -f "$working_raw" || ! -f "$working_ogm" ]]; then
            printf '[ERROR] Live chapter recovery is incomplete; nothing will be removed:\n  %s\n' \
                "$recovery_dir" >&2
            return 1
        fi
        printf 'Edited chapters preserved for recovery: %s\n' "$recovery_dir" >&2
        printf 'To apply this recovery later:\n  ' >&2
        printf '%q ' "$script_dir/chapters.sh" apply --yes \
            "$edit_video" "$recovery_dir/chapters.txt" >&2
        printf '\n' >&2
    }
    cleanup() {
        local status=$?
        trap - EXIT INT TERM
        if [[ "$recovery_created" == true && "$session_live" == false ]]; then
            [[ -z "$recovery_media" || ! -L "$recovery_media" ]] || rm -f -- "$recovery_media"
            [[ -z "$recovery_dir" || ! -d "$recovery_dir" ]] || rm -rf -- "$recovery_dir"
        fi
        if ! preserve_edited_sidecar; then
            status=1
            printf '[ERROR] Temporary working files retained because no persistent recovery could be made: %s\n' \
                "$work_dir" >&2
            exit "$status"
        fi
        [[ -z "${work_dir:-}" ]] || rm -rf -- "$work_dir"
        exit "$status"
    }
    # Convert signals to an explicit failing exit first; the EXIT trap then
    # performs the same recovery-aware cleanup with a meaningful status.
    # Calling cleanup directly from a TERM trap inherits the status of the
    # interrupted command (often zero) and can misreport interruption as
    # success.
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ "$command" == edit ]]; then
        [[ -x "$chapters_cmd" ]] || die "chapter command not executable: $chapters_cmd"
        # Only the edit path keeps a live sidecar, so only it needs the lock.
        require_command flock
        local video=${operands[0]}
        video=$(realpath "$video")
        edit_video=$video
        local extension=${video##*.}
        # MKV chapter metadata is edited in place by mkvpropedit. Refuse before
        # creating a recovery or opening the viewer when that eventual write
        # cannot succeed. MP4 takes a different path: a verified replacement is
        # renamed over it, for which the containing directory is authoritative.
        if [[ "${extension,,}" == mkv && ! -w "$video" ]]; then
            die "MKV is not writable; chapter application would fail after editing: $video"
        fi
        # Include the original extension in the recovery stem so equivalent
        # foo.mp4 and foo.mkv files beside one another cannot claim the same
        # pending sidecar.
        local recovery_base="${video}.daily-chapters-recovery"
        recovery_media="${recovery_base}.${extension,,}"
        recovery_dir="${recovery_base}.annotations"
        original_raw="$recovery_dir/original.tsv"
        working_raw="$recovery_dir/chapters_raw.tsv"
        working_ogm="$recovery_dir/chapters.txt"
        lock_file="$recovery_dir/session.lock"

        remove_recovery() {
            [[ -z "$recovery_media" || ! -L "$recovery_media" ]] || rm -f -- "$recovery_media"
            [[ -z "$recovery_dir" || ! -d "$recovery_dir" ]] || rm -rf -- "$recovery_dir"
        }

        local have_recovery=false
        if [[ -e "$recovery_dir" || -e "$recovery_media" || -L "$recovery_media" ]]; then
            [[ -d "$recovery_dir" && -f "$original_raw" && \
               -f "$working_raw" && -f "$working_ogm" ]] || \
                die_incomplete_recovery "$recovery_dir" "$recovery_media"
            if [[ -e "$recovery_media" && ! -L "$recovery_media" ]]; then
                die "recovery media path is not a symlink: $recovery_media"
            fi
            if [[ -L "$recovery_media" && $(readlink -f -- "$recovery_media") != "$video" ]]; then
                die "recovery media symlink points at a different video: $recovery_media"
            fi
            # A live session holds this lock. Its viewer may not have made its
            # first rename yet, which makes its sidecar look exactly like an
            # abandoned one -- removing it there would delete the directory the
            # other viewer is still writing into.
            hold_session_lock || die_session_active "$video" "$recovery_dir" "$recovery_media"
            have_recovery=true
            # An unlocked sidecar that still matches what it extracted belongs
            # to a session that ended before any rename. There is no decision to
            # put to the user: nothing would be lost or gained by keeping it, so
            # say what it was and start clean.
            if cmp -s -- "$original_raw" "$working_raw"; then
                printf 'Abandoned unchanged session found; no edits were recorded in it.\n'
                printf 'Removing it and starting a new session: %s\n' "$recovery_dir"
                remove_recovery
                release_session_lock
                have_recovery=false
            fi
        fi

        if [[ "$have_recovery" == true ]]; then
            [[ -L "$recovery_media" ]] || ln -s -- "$video" "$recovery_media"
            session_live=true

            printf 'Pending chapter recovery found: %s\n' "$recovery_dir"
            if [[ "$assume_yes" == true ]]; then
                printf 'Applying the pending recovery because --yes was supplied.\n'
                apply_chapters "$video" "$working_raw" "$working_ogm"
                edit_finalized=true
                remove_recovery
                printf 'Updated and verified from recovery: %s\n' "$video"
                exit 0
            fi
            [[ -t 0 ]] || die "pending chapter recovery requires a terminal; use --yes to apply it"
            local recovery_answer
            while true; do
                printf 'Resume editing, apply now, or permanently discard it? [R/a/DISCARD] '
                read -r recovery_answer </dev/tty
                case "$recovery_answer" in
                    ""|[Rr]) break ;;
                    [Aa])
                        apply_chapters "$video" "$working_raw" "$working_ogm"
                        edit_finalized=true
                        remove_recovery
                        printf 'Updated and verified from recovery: %s\n' "$video"
                        exit 0
                        ;;
                    DISCARD)
                        edit_finalized=true
                        remove_recovery
                        printf 'Pending recovery discarded; the video was not modified.\n'
                        exit 0
                        ;;
                    *) printf 'Recovery was not discarded. Choose R, a, or type DISCARD.\n' ;;
                esac
            done
            printf 'Resuming the pending chapter recovery.\n'
        else
            # Create the durable sidecar before the viewer starts. Extraction
            # writes both files completely or the recovery remains for
            # inspection; it is never replaced by a later edit invocation.
            if ! mkdir -- "$recovery_dir" 2>/dev/null; then
                [[ ! -d "$recovery_dir" ]] || \
                    die "another chapter edit session started for this video; run this command again: $video"
                die "cannot create the recovery sidecar; the directory holding the video must be writable: $recovery_dir"
            fi
            recovery_created=true
            hold_session_lock || die_session_active "$video" "$recovery_dir" "$recovery_media"
            extract_chapters "$video" "$working_raw" "$working_ogm"
            cp -- "$working_raw" "$original_raw"
            ln -s -- "$video" "$recovery_media"
            session_live=true
        fi
        local count
        count=$(chapter_count "$working_raw")
        if (( count == 0 )); then
            edit_finalized=true
            remove_recovery
            die "no embedded chapters found in: $video"
        fi

        printf 'Editing %d embedded chapter(s) in: %s\n' "$count" "$video"
        printf 'Live recovery sidecar: %s\n' "$recovery_dir"
        # This wrapper owns the verified write-back below. Suppress the generic
        # viewer's apply question so the user is not asked two similar prompts
        # that require opposite answers.
        local review_status
        set +e
        "$chapters_cmd" viewer-edit --defer-apply=quiet "$recovery_media"
        review_status=$?
        set -e

        if chapters_equal "$original_raw" "$working_raw"; then
            if (( review_status != 0 )); then
                die "chapter viewer exited with status $review_status; recovery retained at $recovery_dir"
            fi
            edit_finalized=true
            remove_recovery
            printf 'No chapter changes were made.\n'
            exit 0
        fi
        # The viewer edited the persistent recovery directly. Validate it
        # before presenting or applying it; cleanup will retain it on failure.
        preserve_edited_sidecar
        if (( review_status != 0 )); then
            printf '[WARNING] Chapter viewer exited with status %d after saving edits; continuing with the recovered chapters.\n' \
                "$review_status" >&2
        fi
        printf '\nEdited chapters:\n'
        show_chapters "$working_raw"
        while ! confirm_apply \
            "Apply these chapters to $(basename -- "$video")?" yes; do
            if confirm_discard_edits "$(basename -- "$video")"; then
                edit_finalized=true
                remove_recovery
                printf 'Discard confirmed; the video was not modified.\n'
                exit 0
            fi
            printf 'Discard was not confirmed; your edits are still pending.\n'
        done
        apply_chapters "$video" "$working_raw" "$working_ogm"
        edit_finalized=true
        remove_recovery
        printf 'Updated and verified: %s\n' "$video"
        exit 0
    fi

    local left=${operands[0]} right=${operands[1]}
    left=$(realpath "$left")
    right=$(realpath "$right")
    local left_raw="$work_dir/left.tsv" left_ogm="$work_dir/left.txt"
    local right_raw="$work_dir/right.tsv" right_ogm="$work_dir/right.txt"
    extract_chapters "$left" "$left_raw" "$left_ogm"
    extract_chapters "$right" "$right_raw" "$right_ogm"

    local left_duration right_duration duration_delta
    left_duration=$(media_duration "$left") || die "could not read duration: $left"
    right_duration=$(media_duration "$right") || die "could not read duration: $right"
    duration_delta=$(awk -v a="$left_duration" -v b="$right_duration" \
        'BEGIN {d=a-b; if (d<0) d=-d; printf "%.3f", d}')

    if [[ "$command" == compare ]]; then
        python3 - "$left" "$left_raw" "$right" "$right_raw" "$left_duration" "$right_duration" <<'PY'
import sys

def load(path):
    rows = []
    with open(path, encoding="utf-8") as source:
        next(source, None)
        for line in source:
            fields = line.rstrip("\n").split("\t", 2)
            if len(fields) == 3:
                rows.append((float(fields[0]), fields[1], fields[2]))
    return rows

left_name, left_path, right_name, right_path, left_duration, right_duration = sys.argv[1:7]
left, right = load(left_path), load(right_path)
print(f"Left:      {left_name}")
print(f"Right:     {right_name}")
print(f"Durations: {float(left_duration):.3f}s / {float(right_duration):.3f}s "
      f"(delta {abs(float(left_duration)-float(right_duration)):.3f}s)")
print(f"Chapters:  {len(left)} / {len(right)}")
print()
print("  #   Left time     Right time    Delta       Titles")
for index in range(max(len(left), len(right))):
    l = left[index] if index < len(left) else None
    r = right[index] if index < len(right) else None
    lt = l[1] if l else "--"
    rt = r[1] if r else "--"
    delta = f"{r[0]-l[0]:+.3f}s" if l and r else "--"
    ltitle = l[2] if l else "<missing>"
    rtitle = r[2] if r else "<missing>"
    titles = ltitle if ltitle == rtitle else f"{ltitle} | {rtitle}"
    print(f"{index+1:3d}  {lt:12}  {rt:12}  {delta:10}  {titles}")
PY
        exit 0
    fi

    local source_count
    source_count=$(chapter_count "$left_raw")
    (( source_count > 0 )) || die "source contains no embedded chapters: $left"
    local within_tolerance
    within_tolerance=$(awk -v d="$duration_delta" -v t="$tolerance" \
        'BEGIN {print (d <= t) ? "yes" : "no"}')
    if [[ "$within_tolerance" != yes && "$force" == false ]]; then
        die "duration difference ${duration_delta}s exceeds ${tolerance}s; verify timelines or use --force"
    fi

    printf 'Chapter transfer plan\n'
    printf '  Source:          %s\n' "$left"
    printf '  Target:          %s\n' "$right"
    printf '  Chapters:        %d\n' "$source_count"
    printf '  Source duration: %ss\n' "$left_duration"
    printf '  Target duration: %ss\n' "$right_duration"
    printf '  Duration delta:  %ss%s\n' "$duration_delta" \
        "$([[ "$within_tolerance" == yes ]] && printf ' (within tolerance)' || printf ' (forced)')"
    printf '  Media encoding:  unchanged\n\n'
    show_chapters "$left_raw"
    if [[ "$dry_run" == true ]]; then
        exit 0
    fi
    if ! confirm_apply "Replace the target's embedded chapters?"; then
        printf 'Cancelled; the target was not modified.\n'
        exit 0
    fi
    apply_chapters "$right" "$left_raw" "$left_ogm"
    printf 'Transferred and verified %d chapter(s): %s\n' "$source_count" "$right"
    trap - EXIT INT TERM
    rm -rf -- "$work_dir"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # Parse the complete command before an interactive or remux operation begins.
