#!/usr/bin/env bash
# Resolve when each capture was recorded, and group captures into days.
#
# A capture carries its recording moment twice: in the filename the capture or
# transfer software wrote, and in the recording the camera itself wrote. Only
# the second can reveal footage left on a reused tape, or a clip whose name was
# assigned later. Both are read, and a disagreement is reported rather than
# resolved silently.
#
# Two formats, one policy. Digital8 keeps the camera's time in the DV subcode
# and is read by dv_recording_time.py; Sony AVCHD keeps it in DateTimeOriginal
# and is read by exiftool. Everything after that reading -- which evidence wins,
# what counts as an anomaly, how days are formed and how a plan is presented --
# is identical, and is written once here so a capture cannot land on a different
# day depending on which tool asked.
#
# The policy is the AI pipeline's upscale_dv_batch.sh, whose option names and
# defaults these tools share.
#
# Configure through the CAP_* variables below before calling cap_group_captures.
# Progress and warnings go through log(); a caller that has its own definition
# keeps it, and one that does not gets a plain printf, so this can be sourced by
# a tool that never adopted a logging convention.

# This is a sourced library; direct execution only exposes its identity/help.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
# Column 0: the conformance check anchors its version scan to the line start.
VERSION="1.0.0"
    case ${1:-} in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION" ;;
        -h|--help|'')
            printf 'Usage: source lib/capture_grouping.sh\n'
            printf 'Recording-time resolution and day grouping for DV and AVCHD captures.\n'
            printf '  -V, --version  Print the version.\n' ;;
        *) printf "[ERROR] unknown option: %s\n" "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
    exit 0
fi

[[ -n ${CAP_GROUPING_SOURCED:-} ]] && return 0
CAP_GROUPING_SOURCED=1

if ! declare -F log >/dev/null 2>&1; then
    log() { printf '%s\n' "$*"; }
fi

CAP_GROUPING_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CAP_DV_TIME_TOOL="$CAP_GROUPING_DIR/dv_recording_time.py"

# Which format is being grouped: "dv" or "avchd". It selects how captures are
# discovered, how a filename time is parsed, and how the camera's own time is
# read. Callers set it before calling cap_group_captures.
: "${CAP_FORMAT:=dv}"

# Native Digital8 captures from capture_tape.sh: a tape ID, the camcorder's
# recording timestamp, and an optional numeric segment suffix. Accept dashes
# or dots between the clock fields. Keep discovery and time
# parsing on the same pattern, without accepting arbitrary analog .dv files.
CAP_DV_CAPTURE_NAME_REGEX='.+_([0-9]{4})\.([0-9]{2})\.([0-9]{2})_([0-9]{2})[-.]([0-9]{2})[-.]([0-9]{2})([.-]?[0-9]+)?\.dv'
CAP_DV_SOURCE_NAME_REGEX="(dv\..*\.(avi|dv)|${CAP_DV_CAPTURE_NAME_REGEX})"

# cap_kind_of_root ROOT -- the kind of recordings a by-day tree holds, read
# from the files in its day directories: AVCHD .MTS clips, or DV captures
# named as the daily producers expect. Prints avchd or dv. With both, neither,
# or no such directory, says so on stderr and returns 1, so the caller can ask
# for --kind.
cap_kind_of_root() {
    local root=$1 avchd dv
    if [[ ! -d $root ]]; then
        printf '[ERROR] input root is not a directory: %s\n' "$root" >&2
        return 1
    fi
    avchd=$(find -L "$root" -mindepth 2 -maxdepth 2 -iname '*.mts' -print -quit 2>/dev/null)
    dv=$(find -L "$root" -mindepth 2 -maxdepth 2 -regextype posix-extended \
        -regex ".*/${CAP_DV_SOURCE_NAME_REGEX}" ! -name '.in-progress-*' -print -quit 2>/dev/null)
    if [[ -n $avchd && -z $dv ]]; then
        printf 'avchd\n'
    elif [[ -n $dv && -z $avchd ]]; then
        printf 'dv\n'
    elif [[ -n $avchd ]]; then
        printf '[ERROR] %s holds both AVCHD clips and DV captures; give --kind avchd or --kind dv\n' "$root" >&2
        return 1
    else
        printf '[ERROR] no AVCHD clips or DV captures in the day directories of %s; give --kind avchd or --kind dv\n' "$root" >&2
        return 1
    fi
}

# The two words that differ between the formats when a message names the
# camera's own record of the time. Everything else reads the same.
cap_set_format_wording() {
    case $CAP_FORMAT in
        dv)    CAP_EMBEDDED_TERM=subcode;  CAP_SOURCE_NOUN=tape ;;
        avchd) CAP_EMBEDDED_TERM=metadata; CAP_SOURCE_NOUN=camera ;;
        *)     log "ERROR: unknown capture format: $CAP_FORMAT" >&2; return 1 ;;
    esac
}

# "auto" keeps the capture filename as the usual label when its timestamp agrees
# with the camera's own record. "embedded" makes the camera's timestamp
# authoritative, even when the filename also carries a plausible time. Tools
# spell the second value for their format -- subcode for DV, metadata for
# AVCHD -- and map it to "embedded" before calling in.
: "${CAP_TIME_SOURCE:=auto}"
# "recording-time" uses the time resolved for the capture itself and needs
# nothing of the directory layout. "directory" uses the enclosing
# YYYYMMDD[_Description] directory, so an archive already sorted by hand keeps
# its sorting and the descriptive part survives into the day video's name.
# Recording times are resolved under both, because chapter labels and within-day
# ordering come from them.
: "${CAP_GROUP_BY:=recording-time}"
# What to do when the filename and the camera's own time disagree, or neither
# yields a time. "prefer-embedded" is spelled prefer-subcode or prefer-metadata
# by the tools, and mapped here.
# "ask" prompts; with no terminal and no explicit value the run stops rather
# than guessing on someone's archive.
: "${CAP_ON_ANOMALY:=ask}"
# An hour. Digital8 capture software stamps the filename when the transfer
# starts, which can trail the camcorder clock by a long way on a tape that is
# cued and reviewed first; a difference beyond this is worth a human look.
: "${CAP_PROBE_TOLERANCE_SEC:=3600}"

declare -gA CAP_PROBE_DT=() CAP_PROBE_DETAIL=() CAP_PROBE_NOTE=()
declare -gA CAP_RESOLVED=() CAP_EXCLUDED=() CAP_SOURCE_DAY=()
declare -ga CAP_DAYS=()
declare -ga CAP_ANOMALY_FILE=() CAP_ANOMALY_KIND=()
declare -ga CAP_ANOMALY_NAME_DT=() CAP_ANOMALY_PROBE_DT=()
declare -ga CAP_ANOMALY_DETAIL=() CAP_ANOMALY_NOTE=()
CAP_EMBEDDED_READABLE=0
CAP_EMBEDDED_UNREADABLE=0

cap_datetime_from_filename() {
    # cap_datetime_from_filename <basename>
    # Prints "YYYY-MM-DD HH:MM:SS", or nothing when the name carries no
    # recognisable date-time. A camcorder's own clip name -- 00217.MTS -- has
    # none, which is why the camera's recorded time is the only source for an
    # untransformed AVCHD tree.
    local base=$1 d t
    case $CAP_FORMAT in
        avchd) [[ $base =~ ^sony\.([0-9]{8})-([0-9]{6})\. ]] || return 0 ;;
        *)
            if [[ $base =~ ^${CAP_DV_CAPTURE_NAME_REGEX}$ ]]; then
                printf '%s-%s-%s %s:%s:%s\n' \
                    "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" \
                    "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}" "${BASH_REMATCH[6]}"
                return 0
            elif [[ $base =~ ^dv\.([0-9]{8})[-_]([0-9]{6}) ]]; then
                :
            elif [[ $base =~ ^dv\.([0-9]{8})[-_]([0-9]{4})[^0-9] ]]; then
                # Short form with no seconds; second 00 is assumed.
                d=${BASH_REMATCH[1]}; t=${BASH_REMATCH[2]}
                printf '%s-%s-%s %s:%s:00\n' "${d:0:4}" "${d:4:2}" "${d:6:2}" \
                    "${t:0:2}" "${t:2:2}"
                return 0
            else
                return 0
            fi
            ;;
    esac
    d=${BASH_REMATCH[1]}; t=${BASH_REMATCH[2]}
    printf '%s-%s-%s %s:%s:%s\n' "${d:0:4}" "${d:4:2}" "${d:6:2}" \
        "${t:0:2}" "${t:2:2}" "${t:4:2}"
}

cap_sort_by_filename_time() {
    # Read NUL-separated paths or basenames and return them in filename-time
    # order. The pathname breaks ties deterministically. Keep NUL delimiters
    # throughout so whitespace in a name cannot change the ordering or path.
    local capture recorded_at
    while IFS= read -r -d '' capture; do
        recorded_at=$(cap_datetime_from_filename "${capture##*/}")
        printf '%s\t%s\0' "$recorded_at" "$capture"
    done | LC_ALL=C sort -z | cut -z -f2-
}

cap_datetime_to_epoch() {
    # Prints seconds since the epoch, or nothing when the value is not a real
    # calendar time. An unset camcorder clock writes dates that parse as text
    # but are not valid times, so this is a validity test as much as a
    # conversion.
    local dt=$1 epoch
    [[ -n $dt ]] || return 1
    epoch=$(date -d "$dt" +%s 2>/dev/null) || return 1
    printf '%s\n' "$epoch"
}

cap_probe_all() {
    # cap_probe_all <file>...
    #
    # Reads the camera's own recording time out of every capture in one pass.
    # One process for the whole set, not one per capture: an archive is
    # hundreds of files, and the difference is seconds against minutes.
    local -a files=("$@")
    (( ${#files[@]} > 0 )) || return 0
    case $CAP_FORMAT in
        avchd) cap_probe_all_avchd "${files[@]}" ;;
        *)     cap_probe_all_dv "${files[@]}" ;;
    esac
}

cap_probe_all_avchd() {
    # AVCHD keeps the recording time in DateTimeOriginal, which exiftool reads
    # directly. A clip whose tag is missing or unreadable simply produces no
    # value, and the resolution policy treats that as it treats an unreadable
    # subcode.
    local -a files=("$@")
    command -v exiftool >/dev/null 2>&1 || {
        log "ERROR: required command not found: exiftool" >&2
        return 1
    }
    local line path value exif_format
    # A real tab: exiftool's -p format is taken literally, so a written \t
    # arrives as two characters and every value is read as part of the path.
    exif_format=$'$FilePath\t$DateTimeOriginal'

    # exiftool prints $FilePath resolved, so for a by-day tree of links into a
    # camcorder's STREAM directory it reports the target rather than the link it
    # was handed. Results are therefore keyed back to the paths the caller knows
    # about, through one realpath call for the whole set rather than one per
    # clip.
    local -A by_resolved=()
    local -a resolved=()
    mapfile -t resolved < <(realpath -- "${files[@]}" 2>/dev/null)
    local i
    for i in "${!files[@]}"; do
        by_resolved["${resolved[$i]:-${files[$i]}}"]=${files[$i]}
    done

    while IFS= read -r line; do
        path=${line%%$'\t'*}
        value=${line#*$'\t'}
        [[ -n $path ]] || continue
        [[ $value == "$path" || $value == "-" ]] && value=""
        path=${by_resolved[$path]:-$path}
        CAP_PROBE_DT["$path"]=$value
        CAP_PROBE_DETAIL["$path"]=""
        CAP_PROBE_NOTE["$path"]=""
        if [[ -n $value ]]; then
            (( CAP_EMBEDDED_READABLE++ )) || true
        else
            (( CAP_EMBEDDED_UNREADABLE++ )) || true
        fi
    done < <(printf '%s\n' "${files[@]}" |
             exiftool -q -q -s3 -p "$exif_format" \
                 -d '%Y-%m-%d %H:%M:%S' -@ - 2>/dev/null)
}

cap_probe_all_dv() {
    # dv_recording_time.py parses the DV packs directly from each file's head
    # and reports every metadata source it found, so a capture whose sources
    # contradict each other is visible rather than silently resolved.
    local -a files=("$@")
    [[ -x $CAP_DV_TIME_TOOL || -f $CAP_DV_TIME_TOOL ]] || {
        log "ERROR: DV subcode reader not found: $CAP_DV_TIME_TOOL" >&2
        return 1
    }
    local line path rest after_value value sources note
    while IFS= read -r line; do
        # IFS=$'\t' alone is not enough: tab is an IFS *whitespace* character,
        # so bash collapses runs of it and drops the empty middle column that a
        # conflict row carries ("path<TAB><TAB>disagree:..."). The conflict text
        # would then be stored as a recording time and the conflict branch could
        # never fire. Splitting explicitly keeps the columns.
        path=${line%%$'\t'*}
        rest=${line#*$'\t'}
        value=${rest%%$'\t'*}
        if [[ $rest == *$'\t'* ]]; then
            after_value=${rest#*$'\t'}
            sources=${after_value%%$'\t'*}
            if [[ $after_value == *$'\t'* ]]; then
                note=${after_value#*$'\t'}
            else
                note=""
            fi
        else
            sources=""; note=""
        fi
        [[ -n $path ]] || continue
        CAP_PROBE_DT["$path"]=$value
        CAP_PROBE_DETAIL["$path"]=$sources
        CAP_PROBE_NOTE["$path"]=$note
        if [[ -n $value ]]; then
            (( CAP_EMBEDDED_READABLE++ )) || true
        else
            (( CAP_EMBEDDED_UNREADABLE++ )) || true
        fi
        if [[ $note == recovered_after_* ]]; then
            # The recovery note is the first ";" part; the date-pack parts
            # after it are not part of the frame number.
            local recovery_note=${note%%;*}
            local recovery_frame=${recovery_note##*:} recovery_cause=${recovery_note#recovered_after_}
            recovery_cause=${recovery_cause%_head:*}
            log "  WARNING: ${path##*/}: $recovery_cause first-frame $CAP_EMBEDDED_TERM;"
            log "           all populated sources agree at frame $recovery_frame."
        fi
    done < <(printf '%s\0' "${files[@]}" | python3 "$CAP_DV_TIME_TOOL" --from-stdin)
}

cap_resolve_one() {
    # cap_resolve_one <file>
    # Fills CAP_RESOLVED for the capture, or records an anomaly for review.
    local file=$1 base=${1##*/}
    local name_dt probe_dt probe_detail probe_note kind="" name_epoch probe_epoch delta
    name_dt=$(cap_datetime_from_filename "$base")
    probe_dt=${CAP_PROBE_DT[$file]:-}
    probe_detail=${CAP_PROBE_DETAIL[$file]:-}
    probe_note=${CAP_PROBE_NOTE[$file]:-}

    # A later timestamp following an empty head does not describe the capture
    # start. When the filename supplies that start, force an explicit review and
    # use it as the fallback even under the subcode-preferred policy.
    if [[ $probe_note == recovered_after_missing_head:* && -n $name_dt ]]; then
        kind=late_embedded
    elif [[ $CAP_TIME_SOURCE == embedded ]]; then
        if [[ -z $probe_dt ]]; then
            if [[ $probe_detail == disagree:* ]]; then kind=embedded_conflict
            else kind=no_embedded_time; fi
        elif [[ -z $name_dt ]]; then
            # A filename timestamp is optional in subcode mode. This is what
            # makes a flat tree of opaque capture names useful.
            CAP_RESOLVED["$file"]=$probe_dt
            return 0
        else
            name_epoch=$(cap_datetime_to_epoch "$name_dt") || name_epoch=""
            probe_epoch=$(cap_datetime_to_epoch "$probe_dt") || probe_epoch=""
            if [[ -z $probe_epoch ]]; then kind=no_embedded_time
            elif [[ -z $name_epoch ]]; then kind=invalid_filename_time
            elif [[ ${name_dt:0:10} != "${probe_dt:0:10}" ]]; then kind=different_day
            else
                delta=$(( name_epoch > probe_epoch ? name_epoch - probe_epoch
                                                   : probe_epoch - name_epoch ))
                if (( delta > CAP_PROBE_TOLERANCE_SEC )); then kind=far_apart
                else CAP_RESOLVED["$file"]=$probe_dt; return 0; fi
            fi
        fi
    elif [[ -z $name_dt && -z $probe_dt ]]; then
        if [[ $probe_detail == disagree:* ]]; then kind=embedded_conflict
        else kind=no_time; fi
    elif [[ -z $name_dt ]]; then
        # Auto mode keeps a missing filename visible rather than silently
        # changing which evidence is authoritative.
        kind=name_unparsed
    elif [[ -z $probe_dt ]]; then
        if [[ $probe_detail == disagree:* ]]; then kind=embedded_conflict
        elif ! name_epoch=$(cap_datetime_to_epoch "$name_dt"); then
            kind=invalid_filename_time
        else CAP_RESOLVED["$file"]=$name_dt; return 0; fi
    else
        name_epoch=$(cap_datetime_to_epoch "$name_dt") || name_epoch=""
        probe_epoch=$(cap_datetime_to_epoch "$probe_dt") || probe_epoch=""
        if [[ -z $name_epoch && -n $probe_epoch ]]; then kind=invalid_filename_time
        elif [[ -z $name_epoch || -z $probe_epoch ]]; then kind=no_time
        elif [[ ${name_dt:0:10} != "${probe_dt:0:10}" ]]; then kind=different_day
        else
            delta=$(( name_epoch > probe_epoch ? name_epoch - probe_epoch
                                               : probe_epoch - name_epoch ))
            if (( delta > CAP_PROBE_TOLERANCE_SEC )); then kind=far_apart
            else
                # Agreement. The filename is authoritative.
                CAP_RESOLVED["$file"]=$name_dt
                return 0
            fi
        fi
    fi

    CAP_ANOMALY_FILE+=("$file")
    CAP_ANOMALY_KIND+=("$kind")
    CAP_ANOMALY_NAME_DT+=("$name_dt")
    CAP_ANOMALY_PROBE_DT+=("$probe_dt")
    CAP_ANOMALY_DETAIL+=("$probe_detail")
    CAP_ANOMALY_NOTE+=("$probe_note")
    # A provisional resolution, so a "continue" decision has something to use.
    if [[ $kind == late_embedded && -n $name_dt ]]; then
        CAP_RESOLVED["$file"]=$name_dt
    elif [[ $CAP_TIME_SOURCE == embedded && -n $probe_dt ]]; then
        CAP_RESOLVED["$file"]=$probe_dt
    elif [[ -n $name_dt ]]; then
        CAP_RESOLVED["$file"]=$name_dt
    elif [[ -n $probe_dt ]]; then
        CAP_RESOLVED["$file"]=$probe_dt
    fi
    return 0
}

cap_describe_anomaly() {
    # cap_describe_anomaly <index> -- one human-readable block for the report.
    local i=$1
    local file=${CAP_ANOMALY_FILE[$i]} kind=${CAP_ANOMALY_KIND[$i]}
    local name_dt=${CAP_ANOMALY_NAME_DT[$i]} probe_dt=${CAP_ANOMALY_PROBE_DT[$i]}
    local detail=${CAP_ANOMALY_DETAIL[$i]} note=${CAP_ANOMALY_NOTE[$i]}
    printf '  %s\n' "${file##*/}"
    printf '    source directory: %s\n' "$(dirname -- "$file")"
    case $kind in
        different_day)
            printf '    %-13s : %s\n' 'filename says' "$name_dt"
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" "$probe_dt"
            printf '    A different calendar day. On tape this is usually footage\n'
            printf '    left from an earlier recording; otherwise the name was\n'
            printf '    assigned from something other than the recording itself.\n'
            ;;
        far_apart)
            printf '    %-13s : %s\n' 'filename says' "$name_dt"
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" "$probe_dt"
            printf '    Same day, but more than %d minute(s) apart.\n' \
                "$(( CAP_PROBE_TOLERANCE_SEC / 60 ))"
            ;;
        late_embedded)
            # The recovery note is the first ";" part; date-pack parts follow it.
            local recovery_note=${note%%;*}
            printf '    %-16s: %s\n' 'filename says' "$name_dt"
            printf '    %-16s: %s  (frame %s)\n' "$CAP_SOURCE_NOUN first valid" \
                "$probe_dt" "${recovery_note##*:}"
            printf '    The first frame has no usable %s. A later value is\n' "$CAP_EMBEDDED_TERM"
            printf '    evidence for the recording day, but not the capture start.\n'
            printf '    The filename time will be used as the fallback.\n'
            ;;
        name_unparsed)
            printf '    %-13s : (no recognisable date-time)\n' 'filename says'
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" "$probe_dt"
            printf '    The %s time can be used; the filename cannot.\n' "$CAP_SOURCE_NOUN"
            ;;
        invalid_filename_time)
            printf '    %-13s : %s (not a valid calendar time)\n' 'filename says' "$name_dt"
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" \\
                "${probe_dt:-(no usable $CAP_EMBEDDED_TERM time)}"
            ;;
        embedded_conflict)
            printf '    %-13s : %s\n' 'filename says' "${name_dt:-(no recognisable date-time)}"
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" "${detail#disagree:}"
            printf '    The %s contradicts itself, so no single recorded time\n' "$CAP_EMBEDDED_TERM"
            printf '    can be trusted for this capture.\n'
            ;;
        no_embedded_time)
            printf '    %-13s : %s\n' 'filename says' "${name_dt:-(no recognisable date-time)}"
            printf '    %-13s : (no usable %s time)\n' "$CAP_SOURCE_NOUN says" "$CAP_EMBEDDED_TERM"
            printf '    It cannot be placed in a plan derived strictly from the\n'
            printf '    %s without an override.\n' "$CAP_EMBEDDED_TERM"
            ;;
        no_time)
            printf '    %-13s : (no recognisable date-time)\n' 'filename says'
            printf '    %-13s : (no usable %s time)\n' "$CAP_SOURCE_NOUN says" "$CAP_EMBEDDED_TERM"
            printf '    Neither source gives a time, so it cannot be assembled.\n'
            ;;
        *)
            printf '    %-13s : %s\n' 'filename says' "${name_dt:-(none)}"
            printf '    %-13s : %s\n' "$CAP_SOURCE_NOUN says" "${probe_dt:-(none)}"
            ;;
    esac
}

cap_exclude() {
    CAP_EXCLUDED["$1"]=$2
    unset "CAP_RESOLVED[$1]"
}

cap_resolve_anomalies() {
    # Report every anomaly, then apply CAP_ON_ANOMALY. Returns non-zero when the
    # decision is to stop.
    local n=${#CAP_ANOMALY_FILE[@]} i
    (( n > 0 )) || return 0
    log ""
    log "Recording-time anomalies: $n capture(s)"
    for (( i = 0; i < n; i++ )); do
        while IFS= read -r line; do log "$line"; done < <(cap_describe_anomaly "$i")
    done
    log ""
    log "The recording time labels a chapter; chapter positions come from"
    log "measured durations, so a wrong label misnames a chapter but does not"
    log "misplace it. Files with no time at all cannot be assembled."

    local decision=$CAP_ON_ANOMALY
    if [[ $decision == ask ]]; then
        # Open the terminal rather than testing -r on it: the device node can
        # exist and pass a permission test while having no controlling terminal
        # behind it, in which case every read and write fails. The redirection
        # is inside a group so its own failure message is suppressed.
        if { exec 3<>/dev/tty; } 2>/dev/null; then
            local reply="" default_choice=f
            [[ $CAP_TIME_SOURCE == embedded ]] && default_choice=p
            log ""
            printf '  [f] use the filename time   [p] use the %s time\n' \
                "$CAP_SOURCE_NOUN" >&3
            printf '  [s] skip these files        [a] abort\n' >&3
            printf '  Choice [f/p/s/a, default %s]: ' "$default_choice" >&3
            if read -r reply <&3; then
                case ${reply,,} in
                    f)  decision=use-filename ;;
                    p)  decision=prefer-embedded ;;
                    s)  decision=skip ;;
                    a)  decision=abort ;;
                    '') if [[ $default_choice == p ]]; then decision=prefer-embedded
                        else decision=use-filename; fi ;;
                    *)  log "  Unrecognised choice '$reply' -- aborting."
                        decision=abort ;;
                esac
            else
                decision=abort   # EOF on the terminal
            fi
            exec 3>&-
            log "  Chose: $decision"
        else
            # Non-interactive and no explicit policy. Stopping here costs the
            # probe and nothing else; proceeding would mean silently guessing.
            log "ERROR: anomalies found, no terminal to ask, and --on-anomaly" >&2
            log "       was not given. Re-run with --on-anomaly to proceed." >&2
            return 1
        fi
    fi

    case $decision in
        abort)
            log "Aborting before any processing, as requested."
            return 1
            ;;
        skip)
            for (( i = 0; i < n; i++ )); do
                cap_exclude "${CAP_ANOMALY_FILE[$i]}" \
                    "filename and tape disagree, or neither gives a time"
                log "  Skipping: ${CAP_ANOMALY_FILE[$i]##*/}"
            done
            ;;
        prefer-embedded)
            # "prefer", not "use": the tape wins where it can, but a late
            # subcode deliberately takes the filename, and the filename fallback
            # is barred under --time-source subcode, where an unset camcorder
            # clock writing 1970-01-01 beside a plausible filename is exactly
            # the evidence that mode exists to refuse.
            for (( i = 0; i < n; i++ )); do
                local f=${CAP_ANOMALY_FILE[$i]}
                if [[ ${CAP_ANOMALY_KIND[$i]} == late_embedded && -n ${CAP_ANOMALY_NAME_DT[$i]} ]]; then
                    CAP_RESOLVED["$f"]=${CAP_ANOMALY_NAME_DT[$i]}
                elif [[ -n ${CAP_ANOMALY_PROBE_DT[$i]} ]]; then
                    CAP_RESOLVED["$f"]=${CAP_ANOMALY_PROBE_DT[$i]}
                elif [[ $CAP_TIME_SOURCE != embedded && -n ${CAP_ANOMALY_NAME_DT[$i]} ]]; then
                    CAP_RESOLVED["$f"]=${CAP_ANOMALY_NAME_DT[$i]}
                else
                    cap_exclude "$f" "no usable $CAP_EMBEDDED_TERM time"
                    log "  Skipping: ${f##*/} (no usable tape time)"
                fi
            done
            ;;
        use-filename)
            for (( i = 0; i < n; i++ )); do
                local f=${CAP_ANOMALY_FILE[$i]}
                if [[ -n ${CAP_ANOMALY_NAME_DT[$i]} ]]; then
                    CAP_RESOLVED["$f"]=${CAP_ANOMALY_NAME_DT[$i]}
                elif [[ -n ${CAP_ANOMALY_PROBE_DT[$i]} ]]; then
                    CAP_RESOLVED["$f"]=${CAP_ANOMALY_PROBE_DT[$i]}
                else
                    cap_exclude "$f" "neither filename nor tape gives a time"
                    log "  Skipping: ${f##*/} (no usable time)"
                fi
            done
            ;;
        *)
            log "ERROR: unknown --on-anomaly value: $decision" >&2
            return 1
            ;;
    esac
    return 0
}

cap_day_directory_for_source() {
    # cap_day_directory_for_source <file> <input_root>
    # Prints the nearest enclosing YYYYMMDD[_Description] directory name.
    # Nearest rather than "the child of the input root", because a capture may
    # sit deeper; the closest dated directory answers the question. The input
    # root itself is examined too, so a root that is itself a day directory
    # works. Prints nothing and returns 1 when there is none.
    local dir=$1 root=$2 name
    dir=$(dirname -- "$dir")
    while :; do
        name=${dir##*/}
        if [[ $name =~ ^[0-9]{8}([_-].*)?$ ]]; then
            printf '%s\n' "$name"
            return 0
        fi
        [[ $dir == "$root" || $dir != */* ]] && return 1
        dir=$(dirname -- "$dir")
    done
}

cap_discover() {
    # cap_discover <root> [maxdepth] -- print captures, NUL-separated.
    # -L so a tree assembled from symlinks is searched as the operator sees it,
    # which is exactly what a by-day tree of links into a camcorder's STREAM
    # directory is.
    local -a depth_options=()
    [[ $# -lt 2 ]] || depth_options=(-maxdepth "$2")
    case $CAP_FORMAT in
        avchd) find -L "$1" "${depth_options[@]}" -type f -iname '*.MTS' -print0 ;;
        *)     find -L "$1" "${depth_options[@]}" -regextype posix-extended -type f \
                   ! -name '.in-progress-*' \
                   -regex ".*/${CAP_DV_SOURCE_NAME_REGEX}" -print0 ;;
    esac
}

cap_group_captures() {
    # cap_group_captures <input_root> <file>...
    #
    # Resolves a recording time for every capture, applies the anomaly policy,
    # and assigns each capture to a day. Fills CAP_SOURCE_DAY and CAP_DAYS.
    local root=$1; shift
    local -a files=("$@")
    (( ${#files[@]} > 0 )) || return 0

    cap_set_format_wording || return 1
    cap_probe_all "${files[@]}" || return 1
    local f
    for f in "${files[@]}"; do
        cap_resolve_one "$f" || return 1
    done
    cap_resolve_anomalies || return 1

    local -A seen_days=() day_date_owner=()
    local -a ungrouped=()
    local resolved day_key dir_date
    for f in "${files[@]}"; do
        [[ -z ${CAP_EXCLUDED[$f]+x} ]] || continue
        resolved=${CAP_RESOLVED[$f]:-}
        if [[ -z $resolved ]]; then
            log "ERROR: neither resolved nor excluded: $f" >&2
            return 1
        fi
        [[ $resolved =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})\  ]] || {
            log "ERROR: invalid resolved recording time '$resolved': $f" >&2
            return 1
        }
        day_key="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"

        if [[ $CAP_GROUP_BY == directory ]]; then
            # The directory name in full, suffix included, so a day assembled
            # from 20070414_Lakeside is written as 20070414_Lakeside.mp4.
            local dir_key
            if ! dir_key=$(cap_day_directory_for_source "$f" "$root"); then
                ungrouped+=("$f")
                continue
            fi
            dir_date=${dir_key:0:8}
            if [[ -n ${day_date_owner[$dir_date]+x} \
                  && ${day_date_owner[$dir_date]} != "$dir_key" ]]; then
                log "ERROR: two day directories carry the date $dir_date:" >&2
                log "         ${day_date_owner[$dir_date]}" >&2
                log "         $dir_key" >&2
                log "       The day video is named from the date alone, so the" >&2
                log "       two would overwrite each other. Merge them, or" >&2
                log "       group by recording time: --group-by recording-time" >&2
                return 1
            fi
            day_date_owner["$dir_date"]=$dir_key
            if [[ $day_key != "$dir_date" ]]; then
                log "  WARNING: ${f##*/} is filed under $dir_key but was recorded elsewhere:"
                log "           directory says: $dir_date"
                log "           $CAP_SOURCE_NOUN says     : ${CAP_PROBE_DT[$f]:-(no usable $CAP_EMBEDDED_TERM time)}"
                log "           chapter label : $resolved"
            fi
            day_key=$dir_key
        fi

        CAP_SOURCE_DAY["$f"]=$day_key
        seen_days["$day_key"]=1
    done

    if (( ${#ungrouped[@]} > 0 )); then
        log "ERROR: --group-by directory, but ${#ungrouped[@]} capture(s) sit under no" >&2
        log "       YYYYMMDD[_Description] directory below $root:" >&2
        for f in "${ungrouped[@]}"; do log "         $f" >&2; done
        log "       Group by recording time instead: --group-by recording-time" >&2
        return 1
    fi

    mapfile -t CAP_DAYS < <(printf '%s\n' "${!seen_days[@]}" | sort)
    return 0
}

cap_captures_for_day() {
    # cap_captures_for_day <day> -- the day's captures, in recording order.
    # Ordered by resolved time rather than by name, because the whole point of
    # grouping by recording time is that names need not order the day.
    local day=$1 f
    for f in "${!CAP_SOURCE_DAY[@]}"; do
        [[ ${CAP_SOURCE_DAY[$f]} == "$day" ]] || continue
        printf '%s\t%s\n' "${CAP_RESOLVED[$f]}" "$f"
    done | sort | cut -f2-
}

cap_print_plan() {
    # cap_print_plan <tree_txt> <plan_tsv>
    #
    # Two artifacts. day-tree.txt is the plan as a person reads it and is what
    # two plans are compared with: plain text, one line per day and per capture,
    # so `diff` reports the captures that actually moved.
    #
    # The day is named by its eight-digit date under both groupings, never by
    # the directory's descriptive name. A day appearing as 20070414 in one plan
    # and 20070414_Lakeside in the other would mark every day as changed and bury
    # the captures that actually moved.
    #
    # day-plan.tsv is the same grouping with the evidence behind it -- both
    # timestamps, which metadata sources agreed, and why anything was excluded.
    local tree_txt=$1 plan_tsv=$2
    local tree_inline_max=60 day_inline_max=10
    local day f total=0

    : > "$tree_txt" || { log "ERROR: could not write $tree_txt" >&2; return 1; }
    for day in "${CAP_DAYS[@]}"; do
        local -a day_files=()
        mapfile -t day_files < <(cap_captures_for_day "$day")
        total=$(( total + ${#day_files[@]} ))
        printf '%s (%d capture(s))\n' "${day:0:8}" "${#day_files[@]}" >> "$tree_txt"
        local last=$(( ${#day_files[@]} - 1 )) i
        for i in "${!day_files[@]}"; do
            if (( i == last )); then
                printf '└── %s\n' "${day_files[$i]##*/}" >> "$tree_txt"
            else
                printf '├── %s\n' "${day_files[$i]##*/}" >> "$tree_txt"
            fi
        done
    done

    # A full archive is around 99 days of some 780 captures, so printing every
    # capture scrolls the plan off the screen and buries the warnings above it.
    # Past a screenful the console gets one line per day, and past ten days the
    # first and last five, which bounds the archive's span -- a stray 1970 or
    # 2038 day from an unset camcorder clock sorts to one end or the other, and
    # that is the one thing worth catching by eye. The elided middle stays in
    # the file along with every capture.
    if [[ $CAP_GROUP_BY == directory ]]; then
        log "Days to process: ${#CAP_DAYS[@]} (grouped by dated source directory)"
    else
        log "Days to process: ${#CAP_DAYS[@]} (grouped by resolved recording time)"
    fi
    log "Captures: $total"
    local tree_lines line
    tree_lines=$(wc -l < "$tree_txt")
    if (( tree_lines <= tree_inline_max )); then
        while IFS= read -r line; do log "$line"; done < "$tree_txt"
    else
        local -a day_lines=()
        while IFS= read -r line; do
            [[ $line == [0-9]* ]] && day_lines+=("$line")
        done < "$tree_txt"
        local day_count=${#day_lines[@]}
        if (( day_count <= day_inline_max )); then
            for line in "${day_lines[@]}"; do log "$line"; done
        else
            local head_n=$(( day_inline_max / 2 ))
            local tail_n=$(( day_inline_max - head_n ))
            local elided=$(( day_count - head_n - tail_n )) i
            for (( i = 0; i < head_n; i++ )); do log "${day_lines[$i]}"; done
            log "  ... $elided more day(s) ..."
            for (( i = day_count - tail_n; i < day_count; i++ )); do log "${day_lines[$i]}"; done
        fi
        log ""
        log "  All $day_count day(s) and $total capture(s) are listed in"
        log "  $tree_txt"
    fi

    {
        printf 'day\trecorded_at\tfilename_time\tcamera_time\tsources\tnote\tstatus\tpath\n'
        for day in "${CAP_DAYS[@]}"; do
            while IFS= read -r f; do
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                    "$day" "${CAP_RESOLVED[$f]}" \
                    "$(cap_datetime_from_filename "${f##*/}")" \
                    "${CAP_PROBE_DT[$f]:-}" "${CAP_PROBE_DETAIL[$f]:-}" \
                    "${CAP_PROBE_NOTE[$f]:-}" included "$f"
            done < <(cap_captures_for_day "$day")
        done
        for f in "${!CAP_EXCLUDED[@]}"; do
            printf '\t\t%s\t%s\t%s\t%s\texcluded: %s\t%s\n' \
                "$(cap_datetime_from_filename "${f##*/}")" \
                "${CAP_PROBE_DT[$f]:-}" "${CAP_PROBE_DETAIL[$f]:-}" \
                "${CAP_PROBE_NOTE[$f]:-}" "${CAP_EXCLUDED[$f]}" "$f"
        done
    } > "$plan_tsv"
}
