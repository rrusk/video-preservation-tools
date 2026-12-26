#!/usr/bin/env bash
# Recover DVD menu chapter labels that exist in rendered menu video.
#
# DVD-Video stores no chapter names as text: menu labels are drawn into the
# menu VOB's picture. This script renders the distinct menu screens of each
# disc into a contact sheet and emits a transcription skeleton whose chapter
# start times come from the IFO, so only the names need to be typed by hand.
#
# This technique cannot recover text that exists only in DVD subpicture/button
# overlays. Such discs need review in a navigation-aware DVD player.

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() { printf '[ERROR] %s\n' "$*" >&2; printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2; }

usage() { cat <<'EOF'
Usage: extract_dvd_menu_labels.sh [OPTIONS] --dvd-dir DIR

Options:
  --dvd-dir DIR       Directory containing DVD-Video ISO images (required).
  --output-dir DIR    Where the TSV and contact sheets are written. Default:
                      DIR/menu-label-analysis beneath --dvd-dir.
  --audit-file FILE   Optional provenance JSON. Discs identified there as an
                      automatic 5-minute chapter grid are skipped.
  --only PATTERN      Process only ISOs whose name matches this glob.
  --all               Do not skip automatic 5-minute grids from --audit-file.
  --max-frames N      Distinct menu frames kept per disc (default: 16).
  --work-dir DIR      Scratch directory for extracted VOBs.
  --no-merge          Discard existing menu_label values instead of carrying
                      them forward. Destroys hand-typed names; rarely wanted.
  --dry-run           List what would be processed and exit.
  -h, --help          Show this help.
  -V, --version       Show the version and exit.

Outputs, under --output-dir:
  DVD_Menu_Labels.tsv        one row per chapter, menu_label left blank
  DVD_Menu_Labels.tsv.bak    previous file, kept whenever labels were merged
  DVD_Menu_Labels/DISC.jpg   contact sheet of that disc's menu screens

Re-running is safe: hand-typed menu_label values are matched back by
disc/title/chapter and rewritten into the new file.

Scope and limitations:
  * Inputs must be readable, unencrypted DVD-Video ISO images.
  * Standard VIDEO_TS.VOB and VTS_nn_0.VOB menu domains are inspected.
  * Text composited into menu video is captured. Text or highlights present
    only in DVD subpicture/button overlays may not appear in contact sheets.
EOF
}

{
main() {
set -euo pipefail

VERSION="1.0.0"
ORIGINAL_ARGS=("$@")

DVD_DIR=""
OUTPUT_DIR=""
AUDIT=""
ONLY=""
ALL=0
MAX_FRAMES=16
WORK_DIR=""
DRY_RUN=0
MERGE=1

while (( $# )); do
    case $1 in
        --dvd-dir|--output-dir|--audit-file|--only|--max-frames|--work-dir)
            (( $# >= 2 )) || die "$1 requires a value"
            case $1 in
                --dvd-dir) DVD_DIR=$2;; --output-dir) OUTPUT_DIR=$2;;
                --audit-file) AUDIT=$2;; --only) ONLY=$2;;
                --max-frames) MAX_FRAMES=$2;; --work-dir) WORK_DIR=$2;;
            esac; shift 2;;
        --all) ALL=1; shift;;
        --no-merge) MERGE=0; shift;;
        --dry-run) DRY_RUN=1; shift;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0;;
        *) usage_error "unknown option: $1";;
    esac
done

[[ -n $DVD_DIR ]] || die "--dvd-dir is required"
[[ -d $DVD_DIR ]] || die "DVD directory not found: $DVD_DIR"
DVD_DIR=$(realpath -- "$DVD_DIR")
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../lib/run_lib.sh" || exit 1
[[ -z $AUDIT || -f $AUDIT ]] || die "audit file not found: $AUDIT"
[[ $MAX_FRAMES =~ ^[1-9][0-9]*$ ]] || die "--max-frames must be a positive integer"
for t in isoinfo lsdvd ffmpeg montage python3 realpath; do
    command -v "$t" >/dev/null || die "required tool not found: $t"
done

# Discs whose chapters are the recorder's automatic 5-minute grid carry no
# information. Skip them unless --all, using the existing provenance audit.
declare -A SKIP=()
if [[ -n $AUDIT && $ALL -eq 0 ]]; then
    while IFS= read -r f; do SKIP[$f]=1; done < <(
        python3 -c '
import json,sys
for r in json.load(open(sys.argv[1]))["records"]:
    if r.get("chapter_pattern") == "auto-5min":
        print(r["file"])
' "$AUDIT")
fi

mapfile -t ISOS < <(find "$DVD_DIR" -maxdepth 1 -type f \( -name '*.iso' -o -name '*.ISO' \) -printf '%f\n' | sort)
(( ${#ISOS[@]} )) || die "no ISO images found in $DVD_DIR"

SELECTED=()
for iso in "${ISOS[@]}"; do
    # --only is intentionally a shell glob, not a literal filename.
    # shellcheck disable=SC2053
    [[ -z $ONLY || $iso == $ONLY ]] || continue
    [[ -z ${SKIP[$iso]:-} ]] || continue
    SELECTED+=("$iso")
done
(( ${#SELECTED[@]} )) || die "no discs selected (all filtered out)"

# A dry run creates nothing, not even the run directory a real run writes into.
if (( DRY_RUN )); then
    if [[ -n $OUTPUT_DIR ]]; then
        OUTPUT_DIR=$(realpath -m -- "$OUTPUT_DIR")
    else
        OUTPUT_DIR="$(run_root)/<new run>/artifacts"
    fi
    printf 'Would process %d disc(s):\n' "${#SELECTED[@]}"
    printf '  %s\n' "${SELECTED[@]}"
    printf 'TSV:            %s\nContact sheets: %s\n' \
        "$OUTPUT_DIR/DVD_Menu_Labels.tsv" "$OUTPUT_DIR/DVD_Menu_Labels"
    exit 0
fi

run_start dvd menu-labels "${0##*/}" "${ORIGINAL_ARGS[@]}" || exit 1
run_manifest_set "$RUN_DIR" sources "$(run_json_array "$DVD_DIR")" || exit 1
[[ -n $OUTPUT_DIR ]] || OUTPUT_DIR="$RUN_DIR/artifacts"
run_record_artifact "$RUN_DIR" "$OUTPUT_DIR" || exit 1
mkdir -p "$RUN_DIR/work"
OUTPUT_DIR=$(realpath -m -- "$OUTPUT_DIR")

if [[ -n $WORK_DIR ]]; then
    mkdir -p "$WORK_DIR"; CLEAN_WORK=0
else
    WORK_DIR=$(mktemp -d "$RUN_DIR/work/dvd-menu-labels.XXXXXX"); CLEAN_WORK=1
fi
trap '(( CLEAN_WORK )) && rm -rf -- "$WORK_DIR"; rmdir "$RUN_DIR/work" 2>/dev/null || true' EXIT

SHEET_DIR=$OUTPUT_DIR/DVD_Menu_Labels
REPORT=$OUTPUT_DIR/DVD_Menu_Labels.tsv

mkdir -p "$SHEET_DIR"

# Hand-typed menu_label values are the expensive part of this file and the
# only column the script cannot regenerate, so a re-run carries them forward
# by default. They are keyed by disc/title/chapter rather than row position,
# so adding or reordering discs cannot shift a label onto another chapter.
declare -A PRESERVED=()
carried=0
if (( MERGE )) && [[ -f $REPORT ]]; then
    while IFS=$'\x1f' read -r -d '' p_disc p_title p_chapter p_label; do
        [[ -n $p_label ]] || continue
        PRESERVED["$p_disc|$p_title|$p_chapter"]=$p_label
    done < <(awk -F'\t' '
        NR > 1 && $1 != "" && $7 != "" { printf "%s\x1f%s\x1f%s\x1f%s%c", $1, $3, $4, $7, 0 }
    ' "$REPORT")
    if (( ${#PRESERVED[@]} )); then
        cp -p "$REPORT" "$REPORT.bak"
        printf 'Merging %d existing menu_label value(s); previous file saved as %s\n' \
            "${#PRESERVED[@]}" "$REPORT.bak"
    fi
    # --only rebuilds the whole file from one disc, which would delete every
    # other disc's rows and the labels typed into them. Keep the untouched
    # discs' rows verbatim and re-append them after the run.
    ORIG=$WORK_DIR/previous_report.tsv
    cp -p "$REPORT" "$ORIG"
fi

printf 'disc\tvolume_label\ttitle\tchapter\tstart\tduration\tmenu_label\tnotes\n' > "$REPORT"

for iso in "${SELECTED[@]}"; do
    printf '\n=== %s ===\n' "$iso"
    path=$DVD_DIR/$iso
    stem=${iso%.*}
    label=$(isoinfo -d -i "$path" 2>/dev/null | sed -n 's/^Volume id: *//p' | head -1)
    label=${label:-unknown}

    # Chapter start offsets: lsdvd reports lengths, so accumulate them. Chapter
    # numbers restart inside each title, so the title must be carried alongside
    # them and the offset clock reset at every title boundary -- otherwise a
    # multi-title disc emits duplicate chapter numbers whose start times run on
    # from the previous title and point into the wrong footage.
    chapters=$(lsdvd -c "$path" 2>/dev/null | python3 -c '
import sys, re
t = 0.0
title = 1
for line in sys.stdin:
    mt = re.match(r"Title: (\d+),", line.strip())
    if mt:
        title = int(mt.group(1)); t = 0.0
        continue
    m = re.search(r"Chapter: (\d+), Length: (\d+):(\d+):(\d+)\.(\d+)", line)
    if not m: continue
    n = int(m.group(1))
    dur = int(m.group(2))*3600 + int(m.group(3))*60 + int(m.group(4)) + int(m.group(5))/1000
    h, rem = divmod(int(t), 3600); mi, s = divmod(rem, 60)
    print(f"{title}\t{n}\t{h:02d}:{mi:02d}:{s:02d}\t{dur:.3f}")
    t += dur
')
    n_chapters=$(printf '%s' "$chapters" | grep -c . || true)

    note=""

    # Menu screens live in VIDEO_TS.VOB (VMGM) and/or VTS_nn_0.VOB (VTSM).
    mapfile -t menus < <(isoinfo -i "$path" -f 2>/dev/null \
        | grep -E '/(VIDEO_TS|VTS_[0-9]+_0)\.VOB;1$' || true)
    sheet=""
    if (( ${#menus[@]} == 0 )); then
        note=${note:+$note; }"no menu VOB on disc"
        printf '  no menu VOB — chapters are unnamed\n'
    else
        frame_dir=$WORK_DIR/$stem; rm -rf "$frame_dir"; mkdir -p "$frame_dir"
        for m in "${menus[@]}"; do
            tag=$(basename "$m" | tr -d ';1' | tr '.' '_')
            vob=$WORK_DIR/menu.vob
            isoinfo -i "$path" -x "$m" > "$vob" 2>/dev/null || continue
            [[ -s $vob ]] || continue
            # Sample evenly across the WHOLE menu VOB. A multi-page menu stores
            # its later pages further into the VOB, so taking the first N
            # seconds silently captures only page 1. Near-duplicates are then
            # dropped; a motion menu's animated thumbnails defeat some of that,
            # so redundant copies of one page are expected and harmless. What
            # matters is that every page appears somewhere on the sheet.
            # Menu VOBs understate container duration -- a two-page menu often
            # reports only its first page, so sampling by that figure silently
            # captures page 1 alone. The decoded frame count is authoritative,
            # but -count_frames segfaults on some VOBs, so it is guarded and
            # falls back to twice the container duration: over-estimating costs
            # only a sparser sheet, while under-estimating loses whole pages.
            counted=$(ffprobe -v error -select_streams v:0 -count_frames \
                -show_entries stream=nb_read_frames,r_frame_rate -of default=nw=1:nk=1 \
                "$vob" 2>/dev/null | paste -sd, - || true)
            container=$(ffprobe -v error -show_entries format=duration \
                -of csv=p=0 "$vob" 2>/dev/null || true)
            dur=$(PROBE_COUNTED="$counted" PROBE_CONTAINER="$container" python3 -c '
import os
counted, container = os.environ["PROBE_COUNTED"], os.environ["PROBE_CONTAINER"]
try:
    rate, frames = counted.strip().split(",")
    n, d = rate.split("/")
    v = int(frames) / (int(n) / int(d))
    if v > 0:
        print(f"{v:.3f}"); raise SystemExit
except Exception:
    pass
try:
    print(f"{float(container) * 2:.3f}")
except Exception:
    print("0")
')
            [[ $dur =~ ^[0-9]+([.][0-9]+)?$ ]] || dur=0
            # A still menu is a handful of frames; the fps filter emits nothing
            # for a stream shorter than one output interval, so bypass it.
            if (( $(printf '%.0f' "$dur") < 2 )); then
                vf="scale=480:-1"
            else
                rate=$(python3 -c \
                    "import sys; print(f'{int(sys.argv[1])/float(sys.argv[2]):.6f}')" \
                    "$MAX_FRAMES" "$dur")
                vf="fps=$rate,mpdecimate=hi=64*36:lo=64*20:frac=0.4,scale=480:-1"
            fi
            ffmpeg -v error -y -i "$vob" -vf "$vf" \
                -vsync vfr -frames:v "$MAX_FRAMES" -q:v 3 \
                "$frame_dir/${tag}_%03d.jpg" 2>/dev/null || true
            rm -f "$vob"
        done
        mapfile -t frames < <(find "$frame_dir" -name '*.jpg' | sort | head -n "$MAX_FRAMES")
        if (( ${#frames[@]} )); then
            sheet=$SHEET_DIR/$stem.jpg
            montage "${frames[@]}" -tile 3x -geometry '+4+4' \
                -background '#202020' -bordercolor '#606060' -border 1 \
                -label '%f' -fill white -pointsize 12 "$sheet" 2>/dev/null \
                || montage "${frames[@]}" -tile 3x -geometry '+4+4' "$sheet"
            printf '  %d menu screen(s) -> %s\n' "${#frames[@]}" "$sheet"
        else
            note=${note:+$note; }"menu VOB present but no frames decoded"
            printf '  menu VOB present but no frames decoded\n'
        fi
    fi

    if (( n_chapters == 0 )); then
        printf '%s\t%s\t\t\t\t\t\t%s\n' "$iso" "$label" \
            "${note:-no chapters reported by lsdvd}" >> "$REPORT"
        continue
    fi
    kept=0
    while IFS=$'\t' read -r title num start dur; do
        [[ -n $num ]] || continue
        menu_label=${PRESERVED["$iso|$title|$num"]:-}
        [[ -n $menu_label ]] && kept=$((kept + 1))
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$iso" "$label" "$title" "$num" "$start" "$dur" "$menu_label" "$note" >> "$REPORT"
    done <<< "$chapters"
    carried=$((carried + kept))
    if (( kept )); then
        printf '  %d chapter row(s) written (%d label(s) carried forward)\n' "$n_chapters" "$kept"
    else
        printf '  %d chapter row(s) written\n' "$n_chapters"
    fi
done

# Re-append rows for discs this run did not process, then order the whole file
# by disc/title/chapter so a partial run cannot reshuffle it.
if [[ -n ${ORIG:-} && -f ${ORIG:-} ]]; then
    declare -A PROCESSED=()
    for iso in "${SELECTED[@]}"; do PROCESSED[$iso]=1; done
    retained=0
    declare -A RETAINED_DISCS=()
    while IFS= read -r line; do
        disc=${line%%$'\t'*}
        [[ $disc == disc || -z $disc ]] && continue
        [[ -z ${PROCESSED[$disc]:-} ]] || continue
        printf '%s\n' "$line" >> "$REPORT"
        RETAINED_DISCS[$disc]=1
        retained=$((retained + 1))
    done < "$ORIG"
    (( retained )) && printf 'Retained %d row(s) for %d disc(s) not processed this run.\n' \
        "$retained" "${#RETAINED_DISCS[@]}"
    { head -n 1 "$REPORT"; tail -n +2 "$REPORT" | sort -t$'\t' -k1,1 -k3,3n -k4,4n; } \
        > "$REPORT.sorted" && mv "$REPORT.sorted" "$REPORT"
fi

printf '\nTranscription skeleton: %s\nContact sheets:         %s\n' "$REPORT" "$SHEET_DIR"
if (( ${#PRESERVED[@]} )); then
    # Count from the finished file: labels also arrive on rows retained
    # verbatim for discs this run skipped, which the per-disc tally never saw.
    carried=$(awk -F'\t' 'NR > 1 && $7 != "" { n++ } END { print n + 0 }' "$REPORT")
    printf 'Carried forward %d of %d existing menu_label value(s).\n' \
        "$carried" "${#PRESERVED[@]}"
    # A label whose chapter no longer exists would vanish silently, so say so
    # while the backup is still one command away from being restored.
    if (( carried < ${#PRESERVED[@]} )); then
        printf '[WARN] %d label(s) had no matching disc/title/chapter and were dropped.\n' \
            "$(( ${#PRESERVED[@]} - carried ))" >&2
        printf '[WARN] The previous file is intact at %s\n' "$REPORT.bak" >&2
    fi
fi
printf 'Fill in the menu_label column from each disc contact sheet.\n'
run_manifest_finish "$RUN_DIR" || exit 1
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # Complete parsing before long extraction and rendering begins.
