#!/usr/bin/env bash
# Put an encode's chapters into its output, the same way for every batch.
#
# enhance_video.sh --chapter-keyframes forces a keyframe at every chapter mark
# and writes the marks, moved onto the output's timeline, with the run's
# artifacts. That list is what gets embedded, not the reviewed file: reviewed
# marks count from the source's container start and the output from its first
# picture, and a DVD recorder's MPEG-PS opens its audio before its picture.
#
# MP4Box rewrites the file enhance_video.sh verified, so the audio of the file
# delivered is checked again, against the same video origin and source.
# mkvpropedit edits an MKV in place and leaves its streams as they were
# verified, so an MKV has nothing to check again.

# This is a sourced library; direct execution only exposes its identity/help.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
# Column 0: the conformance check anchors its version scan to the line start.
VERSION="1.0.0"
    case ${1:-} in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION" ;;
        -h|--help|'')
            printf 'Usage: source lib/encoded_chapters.sh\n'
            printf "Embed an encode's chapters in its output and check its audio again.\n"
            printf '  -V, --version  Print the version.\n' ;;
        *) printf "[ERROR] unknown option: %s\n" "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
    exit 0
fi

[[ -n ${ENCODED_CHAPTERS_SOURCED:-} ]] && return 0
ENCODED_CHAPTERS_SOURCED=1

ENCODED_CHAPTERS_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ENCODED_CHAPTERS_TOOL="$ENCODED_CHAPTERS_LIB_DIR/../chapters/chapters.sh"

# embed_encoded_chapters TRANSCRIPT OUTPUT SOURCE encoded|copied [CHAPTERS ORIGIN GENPTS]
#
# TRANSCRIPT is what enhance_video.sh printed for OUTPUT; the last run in it is
# the one read. The fourth argument says how OUTPUT's audio was made, as for
# av_sync_check.py --audio. Sets ENCODED_CHAPTER_LIST to the list it embedded.
# Saved chapter/timing arguments take precedence over transcript metadata.
# Returns 0 with the chapters embedded and the audio holding, 1 when they could
# not be embedded, and 2 when they were but audio verification failed or
# could not complete.
embed_encoded_chapters() {
    local transcript=$1 output=$2 source=$3 audio=$4 origin=${6:-} genpts=${7:-} audio_stream
    local -a sync_args
    ENCODED_CHAPTER_LIST=${5:-}
    if [[ -z "$ENCODED_CHAPTER_LIST" && -f "$transcript" ]]; then
        ENCODED_CHAPTER_LIST=$(sed -n 's/^   Chapters: //p' "$transcript" | tail -1)
    fi
    [[ -n $ENCODED_CHAPTER_LIST ]] || {
        printf '[ERROR] enhance_video.sh did not report the rebased chapter list for: %s\n' "$source" >&2
        return 1
    }
    [[ -f $ENCODED_CHAPTER_LIST ]] || {
        printf '[ERROR] rebased chapter list not found: %s\n' "$ENCODED_CHAPTER_LIST" >&2
        return 1
    }
    "$ENCODED_CHAPTERS_TOOL" apply --yes "$output" "$ENCODED_CHAPTER_LIST" || return 1

    [[ $output == *.mp4 ]] || return 0
    if ! audio_stream=$(ffprobe -v error -select_streams a:0 -show_entries stream=index -of default=nw=1:nk=1 "$output"); then
        printf "[ERROR] could not probe the chaptered output's audio: %s\n" "$output" >&2
        return 2
    fi
    [[ -n $audio_stream ]] || return 0
    if [[ -z "$origin" && -f "$transcript" ]]; then
        origin=$(sed -nE 's/^  A\/V start:  video ([+-]?[0-9]+([.][0-9]+)?)s \(first presented frame\).*/\1/p' "$transcript" | tail -1)
    fi
    [[ -n $origin ]] || {
        printf '[ERROR] enhance_video.sh did not report the video origin for: %s\n' "$source" >&2
        return 2
    }
    sync_args=(--video-origin "$origin" --audio "$audio")
    if [[ "$genpts" == true ]] || { [[ -z "$genpts" && -f "$transcript" ]] && grep -q 'enabling PTS regeneration (+genpts)' "$transcript"; }; then
        sync_args+=(--genpts)
    fi
    python3 "$ENCODED_CHAPTERS_LIB_DIR/av_sync_check.py" "${sync_args[@]}" -- "$output" "$source" || return 2
}
