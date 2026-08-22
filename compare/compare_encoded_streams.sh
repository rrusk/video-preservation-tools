#!/usr/bin/env bash
# Compare encoded video/audio packet payloads in two media files.
# Matching hashes demonstrate that remuxing or chapter edits did not re-encode
# the media, even when whole-file sizes and checksums differ.
usage() {
    cat <<'EOF'
Usage:
  compare_encoded_streams.sh [OPTIONS] FIRST SECOND

Description:
  Hash compressed video and audio packet payloads to verify that remuxing or
  metadata edits did not re-encode either stream.

Arguments:
  FIRST                 First media file.
  SECOND                Second media file.

Options:
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Exit status:
  0  Encoded payload hashes match.
  1  Payload hashes differ or processing failed.
  2  Command-line error.

Dependencies:
  ffmpeg, ffprobe, and stat
EOF
}

VERSION="1.0.0"

{
main() {
    set -euo pipefail
    TMP_DIR=""

    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        return 0
    fi
    if [[ "${1:-}" == "-V" || "${1:-}" == "--version" ]]; then
        printf '%s %s\n' "${0##*/}" "$VERSION"
        return 0
    fi
    [[ "${1:-}" != "--" ]] || shift
    if [[ $# -ne 2 ]]; then
        echo "[ERROR] Exactly two input files are required." >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        return 2
    fi

    for cmd in ffmpeg ffprobe stat; do
        command -v "$cmd" >/dev/null 2>&1 || {
            echo "[ERROR] Required command not found: $cmd" >&2
            return 2
        }
    done

    local file_a="$1" file_b="$2"
    [[ -f "$file_a" ]] || { echo "[ERROR] File not found: $file_a" >&2; return 2; }
    [[ -f "$file_b" ]] || { echo "[ERROR] File not found: $file_b" >&2; return 2; }
    file_a=$(realpath "$file_a")
    file_b=$(realpath "$file_b")

    TMP_DIR=$(mktemp -d /tmp/compare_encoded_streams.XXXXXX)
    cleanup() {
        local status=$?
        trap - EXIT
        [[ -z "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR"
        exit "$status"
    }
    trap cleanup EXIT

    hash_streams() {
        local input="$1" output="$2"
        if ! ffmpeg -v error -i "$input" \
                -map 0:v:0 -map '0:a:0?' -c copy \
                -f streamhash -hash sha256 - >"$output"; then
            echo "[ERROR] FFmpeg could not hash streams in: $input" >&2
            return 2
        fi
        [[ -s "$output" ]] || {
            echo "[ERROR] FFmpeg produced no stream hashes for: $input" >&2
            return 2
        }
    }

    chapter_count() {
        ffprobe -v error -show_entries chapter=id -of csv=p=0 "$1" 2>/dev/null \
            | awk 'NF { n++ } END { print n+0 }'
    }

    stream_summary() {
        ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_name,width,height,pix_fmt,avg_frame_rate,duration_ts,nb_frames \
            -of default=noprint_wrappers=1 "$1" 2>/dev/null
        ffprobe -v error -select_streams a:0 \
            -show_entries stream=codec_name,sample_rate,channels,duration_ts,nb_frames \
            -of default=noprint_wrappers=1 "$1" 2>/dev/null || true
    }

    echo "Hashing encoded streams (this reads both files completely)..."
    hash_streams "$file_a" "$TMP_DIR/a.hash" || return 2
    hash_streams "$file_b" "$TMP_DIR/b.hash" || return 2

    local size_a size_b chapters_a chapters_b
    size_a=$(stat -c%s "$file_a")
    size_b=$(stat -c%s "$file_b")
    chapters_a=$(chapter_count "$file_a")
    chapters_b=$(chapter_count "$file_b")

    echo ""
    echo "File A: $file_a"
    echo "  Size:     $size_a bytes"
    echo "  Chapters: $chapters_a"
    sed 's/^/  /' "$TMP_DIR/a.hash"
    echo ""
    echo "File B: $file_b"
    echo "  Size:     $size_b bytes"
    echo "  Chapters: $chapters_b"
    sed 's/^/  /' "$TMP_DIR/b.hash"
    echo ""

    if cmp -s "$TMP_DIR/a.hash" "$TMP_DIR/b.hash"; then
        echo "PASS: Encoded video/audio packet payloads are identical."
        if [[ "$size_a" != "$size_b" ]]; then
            local delta
            delta=$(( size_a > size_b ? size_a - size_b : size_b - size_a ))
            echo "      Container sizes differ by $delta bytes; this is not re-encoding loss."
        fi
        return 0
    fi

    echo "FAIL: Encoded stream payload hashes differ."
    echo ""
    echo "Hash differences:"
    diff -u "$TMP_DIR/a.hash" "$TMP_DIR/b.hash" || true
    echo ""
    echo "Stream metadata for diagnosis:"
    echo "--- File A ---"
    stream_summary "$file_a" | sed 's/^/  /'
    echo "--- File B ---"
    stream_summary "$file_b" | sed 's/^/  /'
    return 1
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
