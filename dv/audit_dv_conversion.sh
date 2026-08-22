#!/usr/bin/env bash
# Compare captured AVI files against the raw DV converted from them, and report
# any that disagree on frame count.
#
# Read-only: nothing is written, moved, or deleted.

{
VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage: audit_dv_conversion.sh [OPTIONS] AVI_DIR [DV_DIR]

Compare each capture AVI against the raw .dv converted from it and report any
disagreement in frame count. Nothing is written; this only reports.

Arguments:
  AVI_DIR               Directory holding the capture .avi files.
  DV_DIR                Directory holding the .dv files. Defaults to AVI_DIR.

Options:
      --log-dir DIR     Capture logs, used as a third independent count. A log
                        is matched to a capture by its stem.
      --quiet           Print only the files that disagree, and the summary.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Exits 0 when every comparable pair agrees, 1 when any does not, and 2 on a
usage error.

How the counts are obtained, and why
------------------------------------
AVI: ffprobe's nb_frames, read from the container index. This is about a
second even for a 25 GB file. Do NOT substitute -count_packets: it demuxes the
whole file for the same answer.

DV: arithmetic on the file size. A raw DV stream is a fixed number of bytes per
frame -- 120,000 for NTSC and 144,000 for PAL, with no variable-length frames --
so the size IS the frame count, and a remainder means the file is truncated
mid-frame. Probing the .dv instead would be slower and no more accurate.

Capture log: the frame total dvgrab reported when the capture ended. This is
independent of both files and is the only one of the three that reflects what
the tape actually delivered.

Two things this deliberately does not do
----------------------------------------
It does not locate WHERE a difference is. Frame-accurate extraction from a
large AVI is not as simple as it looks: `ffmpeg -ss` does not reliably land on
the frame index requested (it disagreed with itself on files that match), and
parsing the AVI idx1 index gives only the first RIFF segment, so it silently
under-counts every OpenDML file -- which is every capture over 2 GB. Comparing
a fixed prefix by piping the DV stream does work, and is the right basis if
localisation is ever needed.

It does not treat a difference as damage, and the asymmetry matters:

  Matching counts are strong evidence the conversion was lossless. Spot checks
  by exact byte offset have confirmed matching pairs to be identical frame for
  frame, not merely equal in number.

  Differing counts prove much less. The commonest cause by far is that the two
  files are not a source/output pair -- the .dv has been trimmed, or was made
  from a different capture pass of the same tape. Every difference investigated
  so far has had that explanation rather than lost frames. Check the capture
  log, the mtimes, and whether an untrimmed counterpart exists under another
  name before concluding anything was lost.
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$1" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

main() {
set -euo pipefail

LOG_DIR=""
QUIET=0
POSITIONAL=()

while (($#)); do
    case $1 in
        --log-dir) [[ -n ${2:-} ]] || usage_error "--log-dir requires a directory"
                   LOG_DIR=$2; shift 2 ;;
        --quiet)   QUIET=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --)        shift; POSITIONAL+=("$@"); break ;;
        -*)        usage_error "unknown option: $1" ;;
        *)         POSITIONAL+=("$1"); shift ;;
    esac
done

(( ${#POSITIONAL[@]} >= 1 && ${#POSITIONAL[@]} <= 2 )) \
    || usage_error "AVI_DIR is required, and at most one DV_DIR may follow it"

AVI_DIR=${POSITIONAL[0]}
DV_DIR=${POSITIONAL[1]:-$AVI_DIR}
[[ -d $AVI_DIR ]] || usage_error "not a directory: $AVI_DIR"
[[ -d $DV_DIR  ]] || usage_error "not a directory: $DV_DIR"
[[ -z $LOG_DIR || -d $LOG_DIR ]] || usage_error "not a directory: $LOG_DIR"

command -v ffprobe >/dev/null 2>&1 || { echo "[ERROR] ffprobe is required" >&2; exit 1; }

# The frame total dvgrab printed when the capture ended. Progress lines carry
# running totals in the same shape, so the LAST one is the one that counts.
capture_log_frames() {
    local stem=$1 log
    [[ -n $LOG_DIR ]] || return 0
    # Capture logs are named <session>_<captured>.log, where <session> is the
    # media stem with "hi8_" dropped and the date separator as "_". Match that
    # prefix exactly: a loose glob picks up the neighbouring session's log and
    # reports its frame count against this file, which is worse than reporting
    # nothing at all.
    local key=${stem#hi8_}
    key=${key//-/_}
    local matches=()
    for log in "$LOG_DIR"/"${key}"_*.log; do
        [[ -f $log ]] && matches+=("$log")
    done
    # Exactly one, or say nothing: two candidates means the name is ambiguous
    # and guessing between them would put an unverifiable number in the report.
    (( ${#matches[@]} == 1 )) || return 0
    # Prefer the capture summary's own "Duration: H:MM:SS (N.NNNNNNs)" line and
    # convert it, rather than the last "N frames" text in the log. Progress
    # lines, damaged-frame reports and per-file announcements all carry a frame
    # count in the same shape, and which of them lands last varies by log --
    # picking the wrong one silently reports a number that looks authoritative.
    local secs
    secs=$(grep -oE 'Duration:[^(]*\(([0-9]+\.[0-9]+)s\)' "${matches[0]}" \
           | tail -1 | grep -oE '[0-9]+\.[0-9]+') || true
    if [[ -n ${secs:-} ]]; then
        awk -v s="$secs" -v fb="$frame_bytes" \
            'BEGIN { printf "%d", s * (fb == 144000 ? 25 : 30000/1001) + 0.5 }'
        return 0
    fi
}

printf '%-46s %10s %10s %10s %s\n' 'CAPTURE' 'AVI' 'DV' 'DIFF' 'RESULT'
printf '%-46s %10s %10s %10s %s\n' '-------' '---' '--' '----' '------'

total=0; matched=0; mismatched=0; uncomparable=0
shopt -s nullglob
for avi in "$AVI_DIR"/*.avi "$AVI_DIR"/*.AVI; do
    stem=$(basename -- "$avi"); stem=${stem%.*}
    total=$((total + 1))
    # A directory of conversions can hold both the full one and a trimmed
    # derivative under the same stem. Prefer the untrimmed name: pairing the
    # capture against a trimmed file reports a shortfall that is not loss, and
    # that misreading is exactly what this tool exists to avoid.
    dv="$DV_DIR/$stem.dv"
    dv_note=""
    if [[ -f "$DV_DIR/${stem}_original.dv" ]]; then
        dv="$DV_DIR/${stem}_original.dv"
        dv_note="  [paired with ${stem}_original.dv]"
    fi

    if [[ ! -f $dv ]]; then
        uncomparable=$((uncomparable + 1))
        (( QUIET )) || printf '%-46s %10s %10s %10s %s\n' \
            "$stem" '-' '-' '-' 'no matching .dv'
        continue
    fi

    avi_frames=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=nb_frames -of default=nw=1:nk=1 "$avi" 2>/dev/null) || true
    height=$(ffprobe -v error -select_streams v:0 -show_entries stream=height \
        -of default=nw=1:nk=1 "$avi" 2>/dev/null) || true
    frame_bytes=120000
    [[ $height == 576 ]] && frame_bytes=144000

    dv_bytes=$(stat -c%s "$dv")
    dv_frames=$(( dv_bytes / frame_bytes ))
    remainder=$(( dv_bytes % frame_bytes ))

    if [[ ! $avi_frames =~ ^[0-9]+$ ]]; then
        uncomparable=$((uncomparable + 1))
        (( QUIET )) || printf '%-46s %10s %10s %10s %s\n' \
            "$stem" '?' "$dv_frames" '-' 'AVI frame count unreadable'
        continue
    fi

    log_frames=$(capture_log_frames "$stem" || true)
    note="$dv_note"
    [[ -n $log_frames ]] && note="$note  (capture log: $log_frames)"
    # The conversion tools copy the source mtime onto the output, so a pair
    # whose mtimes differ was probably not produced from this capture at all.
    # That is a different problem from lost frames and is worth saying so.
    if [[ $(stat -c%Y "$avi") != $(stat -c%Y "$dv") ]]; then
        note="$note  [mtime differs -- may not be this capture's output]"
    fi

    if (( remainder != 0 )); then
        mismatched=$((mismatched + 1))
        printf '%-46s %10s %10s %10s %s\n' "$stem" "$avi_frames" "$dv_frames" \
            "$(( dv_frames - avi_frames ))" \
            "TRUNCATED mid-frame (${remainder} bytes over)$note"
    elif (( dv_frames == avi_frames )); then
        matched=$((matched + 1))
        (( QUIET )) || printf '%-46s %10s %10s %10s %s\n' \
            "$stem" "$avi_frames" "$dv_frames" 0 "match$note"
    else
        mismatched=$((mismatched + 1))
        printf '%-46s %10s %10s %10s %s\n' "$stem" "$avi_frames" "$dv_frames" \
            "$(( dv_frames - avi_frames ))" "DIFFERS$note"
    fi
done
shopt -u nullglob

echo ""
echo "  AVI files:     $total"
echo "  Matching:      $matched"
echo "  Differing:     $mismatched"
echo "  Not comparable: $uncomparable"

# Having compared nothing is not a pass. A verification tool that exits 0 after
# checking zero files reads as a clean result, and the likeliest way to get here
# is a mistyped directory that happens to exist -- a sibling, a parent, a stale
# path. Both arguments can be wrong independently, so they are reported apart.
if (( total == 0 )); then
    echo ""
    echo "[ERROR] no .avi files in $AVI_DIR -- nothing was compared." >&2
    echo "        Check the directory name; an empty result is not a pass." >&2
    exit 2
fi
if (( matched + mismatched == 0 )); then
    echo ""
    echo "[ERROR] found $total AVI file(s) but none had a .dv to compare against" >&2
    echo "        in $DV_DIR -- nothing was verified. Check that directory name." >&2
    exit 2
fi

if (( mismatched > 0 )); then
    echo ""
    echo "  A difference is not by itself damage. Check the capture log for the"
    echo "  frame total the capture actually reported, and the processing history"
    echo "  for a later trim or a regenerated file, before treating it as loss."
    exit 1
fi
exit 0

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
