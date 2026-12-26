#!/bin/bash
# ==============================================================================
# Script Name: check_daily_distribution.sh
# Description: Sanity-check the non-AI daily distribution MP4s produced by
#              create_daily_avchd_distribution.sh and
#              create_daily_dv_distribution.sh.
#
# This is the non-AI counterpart of pipeline_tools/check_daily_ai_distribution.sh and
# applies the same checks that carry over from the AI pipeline:
#
#   - Iterates the SOURCE days, not the outputs, so an entirely unprocessed
#     day is detected rather than silently absent.
#   - Frontier logic: a day with no output but with later days done is a GAP
#     (skipped out of order); a day beyond the latest output is PENDING.
#   - Every source clip must appear as a chapter, matched by the title the
#     producing script derives from the clip's filename timestamp.
#   - Chapters must appear in source order.
#   - Whole-day duration must match the summed source durations.
#   - Every chapter segment must match its own source clip's duration, which
#     catches a short clip that a whole-day tolerance would hide.
#
# Checks added for the non-AI pipelines specifically:
#
#   - *.unverified.*.mp4 files are reported. create_daily_avchd_distribution.sh
#     preserves a completed-but-rejected encode under that name, so its
#     presence means a day finished encoding and then failed verification.
#   - Output codec/layout is confirmed (h264 + aac), since these outputs are
#     the deliverable and are not re-encoded downstream.
#   - Sources may be symlinks (the Sony by-day tree is symlinks into the AVCHD
#     STREAM directory), so all source reads follow links.
#   - Outputs may carry a descriptive suffix added after production, e.g.
#     20111223-Visiting_Grandparents.mp4, so outputs are matched by day prefix.
#
# Exit codes:
#   0  — every produced day passed; no gaps
#   1  — a chapter, duration, segment, format, or gap check failed
#   2  — usage or configuration error
#
# Usage:
#   check_daily_distribution.sh --input-root DIR [--kind avchd|dv] [OPTIONS]
#   check_daily_distribution.sh --help
#
# Requirements: ffprobe (ffmpeg package), python3, bash >= 4.
# ==============================================================================

{
VERSION="1.0.0"

main() {
set -euo pipefail

# shellcheck source=../lib/run_lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || {
    printf '[ERROR] could not load lib/run_lib.sh\n' >&2; exit 1; }
PRESERVATION_ROOT=$(run_preservation_root)
# shellcheck source=../lib/capture_grouping.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/capture_grouping.sh" || exit 1
KIND=""
INPUT_ROOT=""
OUTPUT_ROOT=""
RUN_DIR=""
DAY_FILTER=()
SEGMENT_TOLERANCE="0.100"
QUIET=false

usage() {
    cat <<EOF
Usage: $0 --input-root DIR [OPTIONS]

Verify the non-AI daily distribution MP4s against their source clips.

Required:
  --input-root DIR      Root holding per-day source subdirectories.

Options:
  --kind KIND           avchd (.MTS clips) or dv (Digital8 .avi or .dv).
                        Default: read from the files in the day directories;
                        needed only when a tree holds both or neither.
  --run-dir DIR         The run to audit; its videos/ holds the day MP4s.
                        Default: the newest run of this kind under
                        \$PRESERVATION_ROOT/non-ai.
  --output-root DIR     Audit a plain directory of day MP4s instead of a run.
                        Use this to check a copy on an external device, where
                        the videos may have been lifted out of a run.
                        \$PRESERVATION_ROOT is the VIDEO_PRESERVATION_ROOT
                        environment variable, or $HOME/VideoPreservation
                        when it is not set.
  --day YYYYMMDD[_Loc]  Check only this day. May be repeated. Disables
                        frontier-based gap detection.
  --segment-tolerance S Per-chapter duration tolerance in seconds
                        (default: $SEGMENT_TOLERANCE).
  --quiet               Print only problems and the summary.
  --help, -h            Show this help.
  -V, --version         Show the version and exit.

Examples:
  $0 --input-root ~/sony-by-day
  $0 --input-root ~/sony-by-day --day 20101023
  $0 --input-root ~/digital8-by-day --quiet
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kind)              KIND="${2:-}";              shift 2 ;;
        --input-root)        INPUT_ROOT="${2:-}";        shift 2 ;;
        --output-root)       OUTPUT_ROOT="${2:-}";       shift 2 ;;
        --run-dir)           RUN_DIR="${2:-}";           shift 2 ;;
        --day)               DAY_FILTER+=("${2:-}");     shift 2 ;;
        --segment-tolerance) SEGMENT_TOLERANCE="${2:-}"; shift 2 ;;
        --quiet)             QUIET=true;                 shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        --help|-h)           usage; exit 0 ;;
        *) echo "Error: Unknown argument: '$1'" >&2; printf "Try '%s --help' for more information.
" "${0##*/}" >&2; exit 2 ;;
    esac
done

# Where the recordings are cannot be guessed; what they are can be read.
if [[ -z "$INPUT_ROOT" ]]; then
    echo "Error: --input-root DIR is required: the root holding the per-day source directories" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
fi
if [[ -z "$KIND" ]]; then
    KIND=$(cap_kind_of_root "$INPUT_ROOT") || {
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }
fi

case "$KIND" in
    avchd)
        # Mirror create_daily_avchd_distribution.sh's own matcher exactly: it
        # accepts any case of the extension and requires the full timestamped
        # structure. A glob of sony.*.MTS would both miss a lowercase .mts the
        # producer would have encoded, and count loosely named files it skips.
        SOURCE_PREOPTS=(-regextype posix-extended)
        SOURCE_TEST=(-regex '.*/sony\.[0-9]{8}-[0-9]{6}\.[0-9]+\.[Mm][Tt][Ss]')
        SOURCE_DESC='sony.YYYYMMDD-HHMMSS.NNNNN.MTS (any extension case)'

        ;;
    dv)
        # Match the producer's supported DV filename patterns exactly.
        SOURCE_PREOPTS=(-regextype posix-extended)
        SOURCE_TEST=(-regex ".*/${CAP_DV_SOURCE_NAME_REGEX}" ! -name '.in-progress-*')
        SOURCE_DESC='supported Digital8 .avi or .dv'

        ;;
    *)   echo "Error: --kind must be avchd or dv, not '$KIND'" >&2; exit 2 ;;
esac

[[ "$SEGMENT_TOLERANCE" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo "Error: --segment-tolerance must be a non-negative number" >&2; exit 2; }

for tool in ffprobe python3; do
    command -v "$tool" &>/dev/null || {
        echo "Error: Required tool not found in PATH: $tool" >&2
        [[ "$tool" == ffprobe ]] && echo "       ffprobe is part of the ffmpeg package" >&2
        exit 2
    }
done

[[ -d "$INPUT_ROOT"  ]] || { echo "Error: INPUT_ROOT does not exist: $INPUT_ROOT" >&2; exit 2; }
# A run holds its day videos in videos/. With neither a run nor an explicit
# directory named, the newest run of this kind is audited, and which one that
# was is reported, because "the latest run" is not a stable thing to quote in a
# later conversation about what was checked.
if [[ -z "$OUTPUT_ROOT" ]]; then
    if [[ -z "$RUN_DIR" ]]; then
        RUN_DIR=$(run_find_latest "$(run_root "$PRESERVATION_ROOT")" distribution \
            "kind=$KIND" 2>/dev/null) || RUN_DIR=""
        [[ -n "$RUN_DIR" ]] || {
            echo "Error: no run of kind $KIND found under $(run_root "$PRESERVATION_ROOT")" >&2
            echo "       name one with --run-dir, or audit a plain directory with --output-root" >&2
            exit 2; }
    fi
    [[ -d "$RUN_DIR" ]] || { echo "Error: run directory does not exist: $RUN_DIR" >&2; exit 2; }
    OUTPUT_ROOT=$(run_videos_dir "$RUN_DIR")
fi
[[ -d "$OUTPUT_ROOT" ]] || { echo "Error: OUTPUT_ROOT does not exist: $OUTPUT_ROOT" >&2; exit 2; }
INPUT_ROOT=$(realpath "$INPUT_ROOT")
OUTPUT_ROOT=$(realpath "$OUTPUT_ROOT")

say() { $QUIET || echo "$@"; }

# --- helpers ------------------------------------------------------------------

# Chapter rows as start_time<TAB>title, in container order. JSON avoids
# ffprobe's delimiter escaping ambiguity and keeps spaces in titles.
get_chapter_rows() {
    ffprobe -v error -show_chapters -of json "$1" 2>/dev/null |
        python3 -c '
import json, sys
for c in json.load(sys.stdin).get("chapters", []):
    start = c.get("start_time", "")
    title = c.get("tags", {}).get("title", "")
    print(f"{start}\t{title}")
'
}

probe_duration() {
    ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$1" 2>/dev/null
}

# Both producing scripts derive the chapter title from the clip filename:
#   sony.YYYYMMDD-HHMMSS.NNNNN.MTS  ->  "YYYY-MM-DD HH:MM:SS"
#   dv.YYYYMMDD[-_]HHMMSS.avi       ->  "YYYY-MM-DD HH:MM:SS"
#   dv.YYYYMMDD-HHMM.avi            ->  "YYYY-MM-DD HH:MM"   (older short form)
#   TAPE_ID_YYYY.MM.DD_HH-MM-SS.dv  ->  "YYYY-MM-DD HH:MM:SS"
source_to_chapter_name() {
    local base="$1"
    if [[ "$base" =~ ^sony\.([0-9]{8})-([0-9]{6})\. ]]; then
        local d="${BASH_REMATCH[1]}" t="${BASH_REMATCH[2]}"
        echo "${d:0:4}-${d:4:2}-${d:6:2} ${t:0:2}:${t:2:2}:${t:4:2}"
    elif [[ "$base" =~ ^dv\.([0-9]{8})[-_]([0-9]{6}) ]]; then
        local d="${BASH_REMATCH[1]}" t="${BASH_REMATCH[2]}"
        echo "${d:0:4}-${d:4:2}-${d:6:2} ${t:0:2}:${t:2:2}:${t:4:2}"
    elif [[ "$base" =~ ^dv\.([0-9]{8})-([0-9]{4}) ]]; then
        local d="${BASH_REMATCH[1]}" t="${BASH_REMATCH[2]}"
        echo "${d:0:4}-${d:4:2}-${d:6:2} ${t:0:2}:${t:2:2}"
    elif [[ "$base" =~ ^${CAP_DV_CAPTURE_NAME_REGEX}$ ]]; then
        cap_datetime_from_filename "$base"
    else
        return 1
    fi
}

# Produced outputs for a day. A descriptive suffix may have been added after
# production (20111223-Visiting_Grandparents.mp4), so match on the day prefix and
# exclude the preserved-but-rejected encodes, which are handled separately.
# -L resolves symlinks, so a *.daily-chapters-recovery.* symlink left beside a
# video by a pending daily_chapters.sh edit would otherwise be counted as a
# second produced video for the day.
find_day_outputs() {
    find -L "$OUTPUT_ROOT" -maxdepth 1 -type f -name "${1}*.mp4" \
        ! -name '*.unverified.*' ! -name '*.daily-chapters-recovery.*' \
        2>/dev/null | sort
}
find_day_unverified() {
    find -L "$OUTPUT_ROOT" -maxdepth 1 -type f -name "${1}*.unverified.*" \
        ! -name '*.daily-chapters-recovery.*' 2>/dev/null | sort
}

report_other_files() {
    local day="$1" dir="$2" f
    while IFS= read -r f; do
        echo "NOTE  [$day] Other file (not an input to this pipeline): $(basename "$f")"
    done < <(find -L "$dir" -maxdepth 1 "${SOURCE_PREOPTS[@]}" -type f \
        ! \( "${SOURCE_TEST[@]}" \) 2>/dev/null | sort)
}

# --- counters -----------------------------------------------------------------
total_days=0; ok_days=0; fail_days=0
chapter_fail_days=0; dur_ok_days=0; dur_fail_days=0
segment_fail_days=0; segment_files_checked=0; segment_files_failed=0
format_fail_days=0
gap_days=0; pending_days=0; empty_days=0
total_files=0; missing_chapters=0; errors=0
gap_day_names=(); reprocess_days=(); unverified_days=(); empty_day_names=()
missing_output_days=()

if [[ ${#DAY_FILTER[@]} -gt 0 ]]; then
    day_list=("${DAY_FILTER[@]}")
    use_frontier=false
else
    mapfile -t day_list < <(
        find -L "$INPUT_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' |
            awk '/^[0-9]{8}([^0-9].*)?$/' | sort
    )
    use_frontier=true
fi

# Frontier: the latest day that has a produced output. Days at or before it
# with no output were skipped; days after it simply have not been reached.
frontier="00000000"
if $use_frontier; then
    while IFS= read -r out_file; do
        base=$(basename "$out_file")
        [[ "$base" =~ ^([0-9]{8}) ]] || continue
        key="${BASH_REMATCH[1]}"
        (( 10#$key > 10#$frontier )) && frontier="$key"
    done < <(find -L "$OUTPUT_ROOT" -maxdepth 1 -type f -name '*.mp4' ! -name '*.unverified.*' 2>/dev/null)
    say "Processing frontier: ${frontier} (latest produced day)"
    say ""
fi

for day_name in "${day_list[@]}"; do
    (( total_days++ )) || true
    day_key="${day_name:0:8}"
    in_dir="${INPUT_ROOT}/${day_name}"

    if [[ ! -d "$in_dir" ]]; then
        echo "WARN  [$day_name] Source directory not found: $in_dir"
        (( errors++ )) || true
        continue
    fi

    mapfile -d '' src_files < <(
        find -L "$in_dir" -maxdepth 1 "${SOURCE_PREOPTS[@]}" -type f \
            "${SOURCE_TEST[@]}" -printf '%f\0' |
            if [[ $KIND == dv ]]; then cap_sort_by_filename_time; else sort -z; fi
    )
    if [[ ${#src_files[@]} -eq 0 ]]; then
        echo "OTHER [$day_name] No $SOURCE_DESC source files; needs a separate workflow."
        report_other_files "$day_name" "$in_dir"
        empty_day_names+=("$day_name")
        (( empty_days++ )) || true
        (( errors++ )) || true
        continue
    fi

    mapfile -t unverified < <(find_day_unverified "$day_key")
    if [[ ${#unverified[@]} -gt 0 ]]; then
        echo "UNVER [$day_name] Completed encode(s) failed verification and were preserved:"
        printf "        %s\n" "${unverified[@]##*/}"
        unverified_days+=("$day_name")
        (( errors++ )) || true
    fi

    mapfile -t outputs < <(find_day_outputs "$day_key")
    if [[ ${#outputs[@]} -eq 0 ]]; then
        if $use_frontier; then
            if (( 10#$day_key <= 10#$frontier )); then
                echo "GAP   [$day_name] No output but later days are done — possible skip."
                (( gap_days++ )) || true
                gap_day_names+=("$day_name")
                (( errors++ )) || true
            else
                say "PEND  [$day_name] Beyond processing frontier — not yet reached."
                (( pending_days++ )) || true
            fi
        else
            # An explicitly requested day is being asked about directly, so a
            # missing output is the answer to the question, not a day that has
            # merely not been reached yet. It must fail.
            echo "NOOUT [$day_name] No distribution MP4 found."
            missing_output_days+=("$day_name")
            (( errors++ )) || true
        fi
        continue
    fi
    if [[ ${#outputs[@]} -gt 1 ]]; then
        echo "WARN  [$day_name] Multiple outputs found — manual inspection needed:"
        printf "        %s\n" "${outputs[@]##*/}"
        (( errors++ )) || true
    fi
    output="${outputs[0]}"

    # --- chapters -------------------------------------------------------------
    mapfile -t chapter_rows < <(get_chapter_rows "$output")
    chapter_starts=(); chapter_titles=()
    for row in "${chapter_rows[@]}"; do
        chapter_starts+=( "${row%%$'\t'*}" )
        chapter_titles+=( "${row#*$'\t'}" )
    done

    chapter_check_ok=true
    if [[ ${#chapter_titles[@]} -eq 0 ]]; then
        echo "WARN  [$day_name] No chapters found in: $(basename "$output")"
        chapter_check_ok=false
    fi

    declare -A chapter_set=()
    for ch in "${chapter_titles[@]}"; do chapter_set["$ch"]=1; done

    day_missing=0
    for src in "${src_files[@]}"; do
        (( total_files++ )) || true
        expected=$(source_to_chapter_name "$src") || {
            echo "WARN  [$day_name] Cannot parse timestamp from filename: $src"
            chapter_check_ok=false
            (( errors++ )) || true
            continue
        }
        if [[ -z "${chapter_set[$expected]+_}" ]]; then
            echo "MISS  [$day_name] Missing chapter: '$expected'  ($src)"
            (( day_missing++ )) || true
            (( missing_chapters++ )) || true
        fi
    done
    unset chapter_set

    if [[ $day_missing -gt 0 ]]; then
        echo "FAIL  [$day_name] $day_missing / ${#src_files[@]} source files missing from chapters."
        chapter_check_ok=false
    fi
    $chapter_check_ok && say "OK    [$day_name] All ${#src_files[@]} source files present in chapters."
    $chapter_check_ok || { (( chapter_fail_days++ )) || true; (( errors++ )) || true; }
    report_other_files "$day_name" "$in_dir"

    # --- output format --------------------------------------------------------
    # These files are the deliverable and are not re-encoded downstream, so a
    # wrong codec or a missing audio stream matters as much as a missing chapter.
    format_check_ok=true
    v_codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 "$output" 2>/dev/null)
    a_codec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 "$output" 2>/dev/null)
    if [[ "$v_codec" != h264 || "$a_codec" != aac ]]; then
        echo "FMT   [$day_name] Unexpected layout: video='${v_codec:-none}' audio='${a_codec:-none}' (expected h264/aac)."
        format_check_ok=false
        (( format_fail_days++ )) || true
        (( errors++ )) || true
    fi

    # --- durations ------------------------------------------------------------
    duration_check_ok=false
    segment_check_ok=true
    src_total=$(
        for src in "${src_files[@]}"; do probe_duration "${in_dir}/${src}"; done |
            awk '{ s += $1 } END { printf "%.6f\n", s }'
    )
    out_dur=$(probe_duration "$output")

    if [[ -n "$src_total" && -n "$out_dur" ]]; then
        # Same allowance as the AI checker: 100 ms per clip plus 100 ms for
        # final assembly rounding.
        tol=$(awk -v n="${#src_files[@]}" 'BEGIN { printf "%.1f", n * 0.1 + 0.1 }')
        delta=$(awk -v a="$out_dur" -v b="$src_total" \
            'BEGIN { d = a - b; if (d < 0) d = -d; printf "%.3f", d }')
        if awk -v d="$delta" -v t="$tol" 'BEGIN { exit (d <= t) ? 0 : 1 }'; then
            say "DUR   [$day_name] Duration OK: source ${src_total}s  output ${out_dur}s  delta ${delta}s  (tolerance ${tol}s)"
            duration_check_ok=true
            (( dur_ok_days++ )) || true
        else
            echo "DUR   [$day_name] Duration MISMATCH: source ${src_total}s  output ${out_dur}s  delta ${delta}s  (tolerance ${tol}s)"
            (( dur_fail_days++ )) || true
            (( errors++ )) || true
        fi

        # Per-segment durations. A whole-day tolerance grows with clip count and
        # can hide one short clip; chapter boundaries expose each clip's own
        # retained duration.
        if [[ ${#chapter_starts[@]} -ne ${#src_files[@]} ]]; then
            echo "SEGD  [$day_name] Cannot compare segments: ${#chapter_starts[@]} chapters for ${#src_files[@]} source files."
            segment_check_ok=false
        else
            for i in "${!src_files[@]}"; do
                src="${src_files[$i]}"
                expected=$(source_to_chapter_name "$src") || expected=""
                actual="${chapter_titles[$i]}"
                (( segment_files_checked++ )) || true
                if [[ "$actual" != "$expected" ]]; then
                    echo "SEGD  [$day_name] Segment $((i + 1)) order mismatch: '$actual', expected '$expected'."
                    segment_check_ok=false
                    (( segment_files_failed++ )) || true
                    continue
                fi
                s_dur=$(probe_duration "${in_dir}/${src}")
                seg_start="${chapter_starts[$i]}"
                if (( i + 1 < ${#chapter_starts[@]} )); then
                    seg_end="${chapter_starts[$((i + 1))]}"
                else
                    seg_end="$out_dur"
                fi
                if [[ -z "$s_dur" || -z "$seg_start" || -z "$seg_end" ]]; then
                    echo "SEGD  [$day_name] Could not measure segment for $src."
                    segment_check_ok=false
                    (( segment_files_failed++ )) || true
                    continue
                fi
                seg_dur=$(awk -v e="$seg_end" -v s="$seg_start" 'BEGIN { printf "%.6f", e - s }')
                seg_delta=$(awk -v a="$seg_dur" -v b="$s_dur" \
                    'BEGIN { d = a - b; if (d < 0) d = -d; printf "%.3f", d }')
                if ! awk -v d="$seg_delta" -v t="$SEGMENT_TOLERANCE" \
                        'BEGIN { exit (d <= t) ? 0 : 1 }'; then
                    echo "SEGD  [$day_name] Segment duration MISMATCH: $src source ${s_dur}s, assembled ${seg_dur}s, delta ${seg_delta}s (tolerance ${SEGMENT_TOLERANCE}s)."
                    segment_check_ok=false
                    (( segment_files_failed++ )) || true
                fi
            done
        fi
        if $segment_check_ok; then
            say "SEGD  [$day_name] All ${#src_files[@]} segment durations OK (tolerance ${SEGMENT_TOLERANCE}s each)."
        else
            (( segment_fail_days++ )) || true
            (( errors++ )) || true
        fi
    else
        echo "WARN  [$day_name] Could not determine duration for comparison."
        (( dur_fail_days++ )) || true
        (( errors++ )) || true
    fi

    if $chapter_check_ok && $duration_check_ok && $segment_check_ok && $format_check_ok; then
        (( ok_days++ )) || true
    else
        (( fail_days++ )) || true
        reasons=()
        $chapter_check_ok  || reasons+=( "chapters" )
        $duration_check_ok || reasons+=( "whole-day duration" )
        $segment_check_ok  || reasons+=( "segment duration" )
        $format_check_ok   || reasons+=( "output format" )
        reason_text="${reasons[0]}"
        for r in "${reasons[@]:1}"; do reason_text+=", $r"; done
        reprocess_days+=( "$day_name ($reason_text)" )
    fi
done

echo ""
echo "========================================================"
echo "Distribution check complete (--kind $KIND)."
echo "  Sources: $INPUT_ROOT"
[[ -z "$RUN_DIR" ]] || echo "  Run:     $(basename -- "$RUN_DIR")"
echo "  Outputs: $OUTPUT_ROOT"
echo ""
echo "  Days (from source):"
printf "    %-27s %s\n" "Examined:" "$total_days"
printf "    %-27s %s\n" "OK (all checks):" "$ok_days"
printf "    %-27s %s\n" "Failed produced:" "$fail_days"
if [[ ${#reprocess_days[@]} -gt 0 ]]; then
    echo "    REPROCESS REQUIRED:"
    printf "      %s\n" "${reprocess_days[@]}"
fi
printf "    %-27s %s\n" "Failed chapters:" "$chapter_fail_days"
printf "    %-27s %s\n" "Failed output format:" "$format_fail_days"
printf "    %-27s %s\n" "Gaps:" "$gap_days"
[[ ${#gap_day_names[@]} -gt 0 ]] && printf "      Gap day:           %s\n" "${gap_day_names[@]}"
printf "    %-27s %s\n" "Unverified encodes:" "${#unverified_days[@]}"
[[ ${#unverified_days[@]} -gt 0 ]] && printf "      Unverified day:    %s\n" "${unverified_days[@]}"
printf "    %-27s %s\n" "Other-media days:" "$empty_days"
[[ ${#empty_day_names[@]} -gt 0 ]] && printf "      Other-media day:   %s\n" "${empty_day_names[@]}"
printf "    %-27s %s\n" "Missing (requested):" "${#missing_output_days[@]}"
[[ ${#missing_output_days[@]} -gt 0 ]] && printf "      Missing day:       %s\n" "${missing_output_days[@]}"
printf "    %-27s %s\n" "Pending (not reached):" "$pending_days"
echo ""
echo "  Source clips ($SOURCE_DESC):"
echo "    Total checked:       $total_files"
echo "    Missing from output: $missing_chapters"
echo ""
echo "  Duration checks:"
echo "    Whole days:          $dur_ok_days passed, $dur_fail_days failed"
echo "    Source segments:     $((segment_files_checked - segment_files_failed)) passed, $segment_files_failed failed across $segment_fail_days day(s)"
echo "========================================================"

[[ $errors -gt 0 ]] && exit 1
exit 0

}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
