#!/usr/bin/env bash
# EXAMPLE: encode one Hi8 capture as a chaptered non-AI distribution copy with
# the settings this collection's completed Hi8 runs used.
#
# This is the whole job:
#
#   batch_enhance_video.sh --source-type hi8 --scale 1 --frame-rate 60 \
#       --crf 23 --audio aac --mask 8 --settings-in-name [--yes] SOURCE
#
# i.e. the hi8dv profile with an 8-pixel bottom mask, native size, bwdif
# field-rate (~60fps), x264 CRF 23 at the slower preset, AAC 192k in MP4, and
# every mark in <stem>.annotations/chapters.txt forced as a keyframe and
# embedded. The batch makes its own run directory,
# ~/VideoPreservation/non-ai/<timestamp>_enhance-batch-hi8/, and writes
# videos/<stem>_hi8dv_60fps_crf23_mask8_<ts>.mp4 into it, the name the collection
# files a copy under, with run.json recording these settings
# (docs/output-layout.md).
#
# Copy and edit the SETTINGS block for another collection; nothing else is
# collection-specific. enhance_tape_distribution.sh, beside this script, is
# the same policy applied to a whole collection with skip logic.

{
VERSION="1.0.0"

# ---- SETTINGS: this collection's Hi8 distribution policy --------------------
SOURCE_TYPE=hi8    # selects the hi8dv profile
MASK=8             # bottom mask in pixels: head-switching noise on Hi8
SCALE=1
FRAME_RATE=60      # 60 = field-rate bwdif (~60fps); 30 = frame-rate
CRF=23
AUDIO=aac          # aac (MP4) or pcm (MKV)
# -----------------------------------------------------------------------------

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

usage() {
    cat <<'EOF'
Usage:
  enhance_hi8_tape.sh [OPTIONS] SOURCE

Description:
  Encode one Hi8 capture as a native-resolution distribution copy with
  batch_enhance_video.sh, using this collection's fixed Hi8 settings: 8-pixel
  bottom mask, hi8dv profile, 1x, field-rate 60fps, CRF 23, AAC, and the
  chapters in <stem>.annotations/chapters.txt beside SOURCE. The copy is
  written to ~/VideoPreservation/non-ai/<timestamp>_enhance-batch-hi8/videos/
  with run.json recording the settings.

Arguments:
  SOURCE                Hi8 capture (.dv or .avi).

Options:
  --yes                 Skip the preflight prompt, for unattended use.
  --dry-run             Print the command; run nothing.
  --no-chapters         Passed to batch_enhance_video.sh: encode without
                        chapters, for a capture that has no list.
  --batch PATH          batch_enhance_video.sh to call (default: the copy in
                        the repository containing this script).
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Examples:
  enhance_hi8_tape.sh --yes /archive/Hi8/hi8_tape1_repaired.dv
  enhance_hi8_tape.sh --dry-run hi8_1994_summer.dv

Dependencies:
  batch_enhance_video.sh (and through it enhance_video.sh)
EOF
}

main() {
    set -euo pipefail

    local batch="" dry_run=false yes=false no_chapters=false source=""
    while (($#)); do
        case $1 in
            -h|--help)    usage; exit 0 ;;
            -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
            --yes|-y)     yes=true; shift ;;
            --dry-run)    dry_run=true; shift ;;
            --no-chapters) no_chapters=true; shift ;;
            --batch)      (($# >= 2)) || usage_error "--batch requires a path"
                          batch=$2; shift 2 ;;
            --)           shift; (($#)) || break
                          [[ -z $source ]] || usage_error "unexpected extra argument: $1"
                          source=$1; shift; (($# == 0)) || usage_error "unexpected extra argument: $1" ;;
            -*)           usage_error "unknown option: $1" ;;
            *)            [[ -z $source ]] || usage_error "unexpected extra argument: $1"
                          source=$1; shift ;;
        esac
    done
    [[ -n $source ]] || usage_error "SOURCE is required"
    [[ -f $source ]] || { printf '[ERROR] Not a file: %s\n' "$source" >&2; exit 2; }

    local script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    [[ -n $batch ]] || batch="$script_dir/../video_processing/batch_enhance_video.sh"
    [[ -x $batch ]] || { printf '[ERROR] batch_enhance_video.sh not found or not executable: %s\n' "$batch" >&2; exit 2; }
    batch=$(realpath -- "$batch")

    local -a cmd=("$batch" --source-type "$SOURCE_TYPE" --scale "$SCALE"
                  --frame-rate "$FRAME_RATE" --crf "$CRF" --audio "$AUDIO"
                  --mask "$MASK" --settings-in-name)
    [[ $no_chapters == false ]] || cmd+=(--no-chapters)
    [[ $yes == false ]] || cmd+=(--yes)
    cmd+=("$(realpath -- "$source")")

    printf '  %q' "${cmd[0]}"; printf ' %q' "${cmd[@]:1}"; printf '\n'
    if [[ $dry_run == true ]]; then
        printf 'Dry run: nothing started.\n'
        exit 0
    fi
    "${cmd[@]}"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
