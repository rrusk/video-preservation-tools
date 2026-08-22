#!/usr/bin/env bash
# EXAMPLE: build or update this collection's dropout findings tree, one
# folder per capture, from every source of findings the collection has.
#
# The tool is capture/QualityChecks/Dropouts/build_dropout_findings.py; what
# this script adds is where this collection keeps things:
#
#   - the captures: every .dv in the captures folder and every donor the
#     settings name, less the files that are copies of a capture rather
#     than a playback of their own (COPIES: the same playback converted or
#     trimmed again, a repaired copy)
#   - other captures of the same tape (DONORS), compared both ways: any
#     capture of a tape can be a donor for any other, so each is built with
#     the others as its donors and a defect in either is looked for in the
#     other; a capture that starts later in the tape than the others -- a
#     fragment -- has its start in STARTS, which places it for each of them
#   - the DVD transfers, each paired with its capture by the DVD's
#     <pair>.annotations/alignment.json (the DV is the alignment's right
#     file); a capture is judged against one DVD
#   - hand-recorded moments in <capture>.annotations/glitches.tsv beside the
#     capture they were marked on -- for two tapes an earlier trim or
#     reconvert of the capture the DVD is aligned to
#   - extra scans kept under the tree's _inputs/ as <tape>.<name>.json (a
#     window scanned around a note, the events of an old view script), each
#     with a "note" naming what it answers
#
# The folders holding them, and the tables, are settings, kept in an
# uncommitted build_hi8_dropout_findings_settings_wrapper.sh beside this
# script. No DVD is needed: a capture without one is judged from itself and
# from its other captures. Everything the build leaves out -- a file that is
# not a capture of its own, a DVD with no capture to judge or whose capture
# another DVD already pairs with, a capture with nothing to build from yet --
# is listed, with why, before anything is built.
#
# Usage:
#   build_hi8_dropout_findings.sh [OPTIONS] [TAPE ...]
#
# Options:
#   --scan                Scan each tape throughout, not only around its
#                         sources (about 25 minutes for a two-hour tape, and
#                         10 to 15 more to judge what it finds; kept and
#                         reused). Both steps print their progress.
#   --rescan              Scan again even where a scan is already kept.
#   --all-events          Judge every event of a scan, not one per cluster.
#   --include-all         List the events the DVD shows the same pictures for.
#   --dry-run             Show what would be built, and how, and what is left
#                         out; build nothing.
#   -h, --help            Show this help and exit.
#   -V, --version         Show the version and exit.
#
# A TAPE is a capture's name without .dv. With no tape, every capture with
# something to build from is (re)built -- glitch marks, or a scan or other
# input kept in the tree -- and with --scan or --rescan every capture;
# --scan adds a full-tape scan for each (about 25 minutes for a two-hour
# tape, measured, and 10 to 15 more to judge what it finds; kept under
# _inputs/ and reused afterwards); --all-events judges every event of a scan
# rather than one per cluster. A rebuild keeps the reviews written into
# findings.tsv and the ticks in REVIEW_PLAN.md, and replaces a tape's folder
# only once its rebuild has succeeded. The tree is
# $VIDEO_PRESERVATION_ROOT/dropout_detections (~/VideoPreservation by default).
#
# With DECISION_RECORD set, the build ends by comparing the tree with that
# record of review decisions (DECISION_CHECK.md in the tree): every decided
# item whose proposal or verdict changed or that was not found again, and
# every new item that proposes something.
#
# The alignment of a tape with a DVD changes only by blink comparison
# (capture/QualityChecks/Dropouts/blink_align.py); the build proposes points
# to blink and uses what the blinks installed.

{
main() {
set -euo pipefail

VERSION="1.0.0"

# ---- SETTINGS: where a collection keeps things ------------------------------
# The defaults below describe the shape, not any particular machine. Put the
# real ones in build_hi8_dropout_findings_settings_wrapper.sh beside this
# script: it is sourced when present and is not committed, so archive mount
# points stay off the record.
TREE="${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/dropout_detections"
CAPTURES="$HOME/Videos/Hi8/DV"      # the DV captures
DVDS="$HOME/Videos/Hi8/DVDs"        # the DVD transfers and their .annotations
# Marks made on a capture other than the one the DVD is aligned to, by
# capture name, for example [tape1_new_trim]=tape1.
declare -A MARKED_ON=()
# Other captures of the same tape (absolute paths, space-separated), named
# once, from either side: the captures of a tape are compared both ways,
# each built with the others as its donors. A defect not shown to be on the
# tape that another capture is clean at is a splice, not a recapture.
# Two captures of one tape are independent playbacks whichever deck made them.
declare -A DONORS=()
# Files beside the captures that are copies of a capture rather than a
# playback of their own, each with why: the same playback converted or
# trimmed again, a repaired copy. A copy carries its capture's playback
# damage on the same frames, so as a donor for that capture it would make a
# playback defect look like the tape's -- the conclusion that rules out a
# recapture. Copies are never built, and never made a donor of a capture the
# donor table brings in; a donor DONORS names explicitly stays one -- a copy
# of one capture is still another playback to a different capture. A
# capture whose marks a later trim or conversion reads (MARKED_ON) is a copy
# without being named here.
declare -A COPIES=()
# Where a capture starts on its tape, in seconds, for one that does not start
# where the tape's other captures do: a fragment captured from the middle.
# Each donor is searched at its start less the start of the capture being
# built, so one entry serves both directions; a capture not listed starts
# at 0.
declare -A STARTS=()
# A record of review decisions (decision_record.py snapshot): when set, every
# build ends by comparing the tree with it and writing DECISION_CHECK.md.
DECISION_RECORD=""
SETTINGS="$(dirname "${BASH_SOURCE[0]}")/build_hi8_dropout_findings_settings_wrapper.sh"
# shellcheck source=/dev/null
[[ -f "$SETTINGS" ]] && source "$SETTINGS"
# -----------------------------------------------------------------------------

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TOOL="$REPO/capture/QualityChecks/Dropouts/build_dropout_findings.py"

usage() {
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

SCAN=()
SCANNING=false
DRY_RUN=false
INCLUDE=()
TAPES=()
for arg in "$@"; do
    case "$arg" in
        --scan|--rescan) SCAN+=("$arg"); SCANNING=true ;;
        --all-events) SCAN+=("$arg") ;;
        --include-all) INCLUDE+=("$arg") ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) echo "${0##*/} $VERSION"; exit 0 ;;
        -*) usage_error "unknown option: $arg" ;;
        *) TAPES+=("$arg") ;;
    esac
done

[[ -d "$CAPTURES" ]] || {
    printf '[ERROR] the captures (%s) are not there.\n' "$CAPTURES" >&2
    printf '        These are settings: put this collection'"'"'s folders in\n        %s\n' "$SETTINGS" >&2
    exit 2
}

# Everything left out, each with why; listed before anything is built.
LEFT_OUT=()

# stem -> why a file beside the captures is not a capture of its own.
declare -A WHY_NOT=()
for stem in "${!COPIES[@]}"; do
    WHY_NOT["$stem"]=${COPIES[$stem]}
done
for stem in "${!MARKED_ON[@]}"; do
    earlier=${MARKED_ON[$stem]}
    [[ -n ${WHY_NOT[$earlier]:-} ]] || WHY_NOT["$earlier"]="an earlier trim or conversion of $stem, which reads its marks"
done

# stem -> path of every capture built as its own subject.
declare -A CAPTURE=()
for dv in "$CAPTURES"/*.dv; do
    [[ -f "$dv" ]] || continue
    stem=$(basename "${dv%.dv}")
    if [[ -n ${WHY_NOT[$stem]:-} ]]; then
        LEFT_OUT+=("$stem.dv: ${WHY_NOT[$stem]}")
    else
        CAPTURE["$stem"]=$dv
    fi
done

# stem -> the other captures of its tape, its donors. A capture DONORS names
# keeps the donors given there. Each donor it names is a capture too: it is
# built as well, with the rest of that group as its donors, so every pair of
# captures is compared both ways.
declare -A PEERS=()
for key in "${!DONORS[@]}"; do
    read -r -a given <<<"${DONORS[$key]}"
    PEERS["$key"]=${DONORS[$key]}
    members=("${CAPTURE[$key]:-$CAPTURES/$key.dv}" "${given[@]}")
    for path in "${given[@]}"; do
        stem=$(basename "${path%.dv}")
        [[ -z ${WHY_NOT[$stem]:-} ]] || continue
        if [[ ! -f $path ]]; then
            LEFT_OUT+=("$path: not found (a donor of $key)")
            continue
        fi
        CAPTURE["$stem"]=$path
        for other in "${members[@]}"; do
            o=$(basename "${other%.dv}")
            [[ $o != "$stem" && -z ${WHY_NOT[$o]:-} ]] || continue
            PEERS["$stem"]="${PEERS[$stem]:+${PEERS[$stem]} }$other"
        done
    done
done

# capture -> its DVD transfer's alignment: the working alignment.json blinks
# have built, falling back to the read-only DVD archive until the tree has
# one. The tool chooses between the two: a working file holding points with
# no blink behind them is not built against (it says so, and
# blink_align.py --points settles those points). build_dropout_findings.py
# --copy-alignments later copies the working files back to that archive. Only the annotations folder named after
# its own DVD counts: a backup or an earlier pairing beside it must not win.
# A capture is judged against one DVD: where several pair with it, the one
# the tree already has a working alignment for, else the first by name. A
# collection with no DVD transfers leaves DVDS unset or empty.
declare -A ALIGN=() ARCHIVE_ALIGN=() PAIRED=()
if [[ -n ${DVDS:-} ]]; then
    for mpg in "$DVDS"/*.mpg; do
        [[ -f "$mpg" ]] || continue
        name=$(basename "$mpg")
        al="${mpg%.mpg}.annotations/alignment.json"
        if [[ ! -f "$al" ]]; then
            LEFT_OUT+=("$name: no alignment.json beside it, so no capture to judge against it")
            continue
        fi
        IFS=$'\t' read -r left right < <(python3 -c 'import json,sys,os; d=json.load(open(sys.argv[1])); print(os.path.basename(d.get("left_file","")), d.get("right_file",""), sep="\t")' "$al")
        if [[ $left != "$name" || $right != *.dv ]]; then
            LEFT_OUT+=("$name: its alignment.json pairs ${left:-nothing} with ${right:-nothing}")
            continue
        fi
        stem=$(basename "${right%.dv}")
        if [[ -z ${CAPTURE[$stem]:-} ]]; then
            LEFT_OUT+=("$name: pairs with $stem.dv, ${WHY_NOT[$stem]:-which is not among the captures}")
            continue
        fi
        PAIRED["$stem"]+="$name"$'\n'
    done
    for stem in "${!PAIRED[@]}"; do
        mapfile -t names < <(printf '%s' "${PAIRED[$stem]}")
        chosen=${names[0]}
        for name in "${names[@]}"; do
            [[ -f "$TREE/alignment/${name%.mpg}.alignment.json" ]] && { chosen=$name; break; }
        done
        for name in "${names[@]}"; do
            [[ $name == "$chosen" ]] \
                || LEFT_OUT+=("$name: $stem.dv is judged against another DVD, $chosen (one DVD per capture)")
        done
        ARCHIVE_ALIGN["$stem"]="$DVDS/${chosen%.mpg}.annotations/alignment.json"
        ALIGN["$stem"]=$(python3 "$TOOL" --root "$TREE" --alignment-in-use "${ARCHIVE_ALIGN[$stem]}") \
            || { echo "[ERROR] could not choose the alignment for $stem" >&2; exit 1; }
    done
fi

# The marks for a capture: beside it, or beside the earlier trim or
# conversion they were made on.
marks_of() {
    local stem=$1
    printf '%s/%s.annotations/glitches.tsv\n' "$(dirname "${CAPTURE[$stem]}")" "${MARKED_ON[$stem]:-$stem}"
}

if [[ ${#TAPES[@]} -eq 0 ]]; then
    mapfile -t stems < <(printf '%s\n' "${!CAPTURE[@]}" | sort)
    for stem in "${stems[@]}"; do
        if $SCANNING || [[ -f $(marks_of "$stem") ]] || compgen -G "$TREE/_inputs/$stem.*.json" >/dev/null; then
            TAPES+=("$stem")
        else
            LEFT_OUT+=("$stem.dv: nothing to build from yet -- no marks and no kept scan; --scan scans it")
        fi
    done
else
    for stem in "${TAPES[@]}"; do
        [[ -n ${CAPTURE[$stem]:-} ]] && continue
        printf '[ERROR] %s is not a capture to build: %s\n' "$stem" \
            "${WHY_NOT[$stem]:-there is no $stem.dv among the captures or their donors}" >&2
        exit 2
    done
fi

if ((${#LEFT_OUT[@]})); then
    printf 'Left out (%d):\n' "${#LEFT_OUT[@]}"
    printf '%s\n' "${LEFT_OUT[@]}" | sort | sed 's/^/  /'
    echo
fi
[[ ${#TAPES[@]} -gt 0 ]] || { echo "nothing to build: no capture has marks or a kept scan; --scan scans them all"; exit 1; }

mapfile -t TAPES < <(printf '%s\n' "${TAPES[@]}" | sort -u)
for stem in "${TAPES[@]}"; do
    dv=${CAPTURE[$stem]}
    args=(--root "$TREE" --dv "$dv" "${SCAN[@]}" "${INCLUDE[@]}")
    if [[ -n ${ALIGN[$stem]:-} ]]; then
        args+=(--alignment "${ALIGN[$stem]}" --archive-alignment "${ARCHIVE_ALIGN[$stem]}")
    fi
    marks=$(marks_of "$stem")
    if [[ -f $marks ]]; then
        args+=(--marks "$marks")
        [[ -z ${MARKED_ON[$stem]:-} ]] || args+=(--marks-capture "$(dirname "$dv")/${MARKED_ON[$stem]}.dv")
    fi
    declare -A seen=()
    read -r -a peers <<<"${PEERS[$stem]:-}"
    for donor in "${peers[@]}"; do
        [[ -f $donor && -z ${seen[$donor]:-} ]] || continue
        seen["$donor"]=1
        args+=(--donor "$donor")
        from=${STARTS[$(basename "${donor%.dv}")]:-0} to=${STARTS[$stem]:-0}
        [[ $from == "$to" ]] \
            || args+=(--donor-start "$(awk -v a="$from" -v b="$to" 'BEGIN { printf "%.6f", a - b }')")
    done
    others="${#seen[@]} other capture(s) of the tape"
    if [[ -n ${ALIGN[$stem]:-} ]]; then
        note=$( ((${#seen[@]} == 0)) || printf '  (also compared with %s)' "$others")
    elif ((${#seen[@]} == 0)); then
        note="  (no DVD transfer: judged from the capture alone)"
    else
        note="  (no DVD transfer: judged against the $others)"
    fi
    unset seen
    for extra in "$TREE/_inputs/$stem".*.json; do
        [[ -f "$extra" ]] || continue
        case "$extra" in *.scan.json|*.mark_*.json|*.donor_*.json|*.building) continue ;; esac
        args+=(--events "$extra")
    done
    echo "== $stem$note"
    if $DRY_RUN; then
        printf '   %s\n' "$(printf '%q ' python3 "$TOOL" "${args[@]}")"
        continue
    fi
    python3 "$TOOL" "${args[@]}"
done
if $DRY_RUN; then
    echo "Dry run: nothing built."
    exit 0
fi
python3 "$TOOL" --root "$TREE" --write-plans
if [[ -n "$DECISION_RECORD" ]]; then
    # 1 means differences to look at, which the check reports; only 2 and
    # up mean the check itself failed.
    rc=0
    python3 "$REPO/capture/QualityChecks/Dropouts/decision_record.py" compare \
        --record "$DECISION_RECORD" --root "$TREE" || rc=$?
    (( rc <= 1 )) || exit "$rc"
fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
