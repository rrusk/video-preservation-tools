#!/usr/bin/env bash
# Byte-compare two raw DV files frame by frame and list only the frames that
# differ, with the DIF sections (video, audio, subcode, VAUX, header) touched.

{
usage() {
    cat <<'EOF'
Usage:
  compare_dv_frame_bytes.sh [OPTIONS] FIRST SECOND

Description:
  Compare two raw DV files byte for byte and report only the frames that
  differ. Nothing is decoded: raw DV is a sequence of fixed-size frames
  (120000 bytes for 525/60, 144000 for 625/50) with a fixed DIF block layout,
  so every differing byte offset maps to a frame and to a section within it.
  Each reported frame shows how many bytes differ and how many 80-byte DIF
  blocks differ in each section, which distinguishes a video-only frame
  repair from a remux that rewrote audio or timecode on every frame.

  Use compare_frames.sh instead to compare decoded pictures, which ignores
  audio, timecode, and auxiliary data.

Arguments:
  FIRST                 Raw .dv file (not AVI-wrapped).
  SECOND                Raw .dv file of the same standard.

Options:
  --max N               Stop after listing N differing frames.
  --report FILE         Also write the differing frames to FILE as TSV.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Output:
  One line per differing frame: frame index, time at the standard's frame
  rate, differing bytes, and differing DIF blocks per section, for example
    50307  00:27:58.577  61712 bytes  video:1350 audio:0 subcode:0 vaux:0 header:0
  Frames present in only one file are reported by count.

Exit status:
  0  Every frame is byte-identical and both files have the same length.
  1  At least one frame differs, or the files have different lengths.
  2  Usage, dependency, or input error.

Dependencies:
  cmp, awk, od, and stat
EOF
}

VERSION="1.0.0"

main() {
    set -euo pipefail
    TMP_DIR=""

    local max="" report="" inputs=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --max)
                [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || {
                    echo "[ERROR] --max requires a positive integer." >&2; return 2; }
                max=$2; shift 2 ;;
            --report)
                [[ $# -ge 2 ]] || { echo "[ERROR] --report requires a path." >&2; return 2; }
                report=$2; shift 2 ;;
            -h|--help) usage; return 0 ;;
            -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; return 0 ;;
            --) shift; inputs+=("$@"); break ;;
            -*)
                echo "[ERROR] Unknown option: $1" >&2
                printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
                return 2 ;;
            *) inputs+=("$1"); shift ;;
        esac
    done
    if [[ ${#inputs[@]} -ne 2 ]]; then
        echo "[ERROR] Exactly two input files are required." >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        return 2
    fi
    for cmd in cmp awk od stat; do
        command -v "$cmd" >/dev/null 2>&1 || {
            echo "[ERROR] Required command not found: $cmd" >&2; return 2; }
    done

    local first="${inputs[0]}" second="${inputs[1]}"
    if [[ -n "$report" && -e "$report" ]]; then
        echo "[ERROR] Report already exists; refusing to overwrite: $report" >&2
        return 2
    fi
    [[ -f "$first" ]] || { echo "[ERROR] File not found: $first" >&2; return 2; }
    [[ -f "$second" ]] || { echo "[ERROR] File not found: $second" >&2; return 2; }

    # The first DIF block of a raw DV frame is the header block (section type
    # 0 in the top three bits of byte 0); bit 7 of byte 3 is DSF, 0 for
    # 525/60 and 1 for 625/50.
    dv_standard() {
        local file="$1" b0 b3
        read -r b0 b3 < <(od -An -tu1 -N4 "$file" | awk '{print $1, $4}')
        [[ -n "${b0:-}" && -n "${b3:-}" && $(( b0 >> 5 )) -eq 0 ]] || {
            echo "[ERROR] Not a raw DV stream (no DIF header block): $file" >&2
            return 2
        }
        if (( b3 & 0x80 )); then echo "625/50 144000 25 1"
        else echo "525/60 120000 30000 1001"; fi
    }
    local std_a std_b
    std_a=$(dv_standard "$first") || return 2
    std_b=$(dv_standard "$second") || return 2
    [[ "$std_a" == "$std_b" ]] || {
        echo "[ERROR] DV standards differ: $first is ${std_a%% *}, $second is ${std_b%% *}" >&2
        return 2
    }
    local standard frame_bytes fps_num fps_den
    read -r standard frame_bytes fps_num fps_den <<<"$std_a"

    local size_a size_b
    size_a=$(stat -c %s "$first")
    size_b=$(stat -c %s "$second")
    for pair in "$first:$size_a" "$second:$size_b"; do
        if (( ${pair##*:} % frame_bytes )); then
            echo "[ERROR] ${pair%:*}: size ${pair##*:} is not a multiple of $frame_bytes bytes" >&2
            return 2
        fi
    done
    local frames_a=$(( size_a / frame_bytes )) frames_b=$(( size_b / frame_bytes ))
    local common=$(( size_a < size_b ? size_a : size_b ))

    echo "First:    $first ($frames_a frames)"
    echo "Second:   $second ($frames_b frames)"
    echo "Standard: $standard, $frame_bytes bytes per frame"
    echo "Comparing $(( common / frame_bytes )) common frames..."

    TMP_DIR=$(mktemp -d /tmp/compare_dv_frame_bytes.XXXXXX)
    cleanup() {
        local status=$?
        trap - EXIT
        [[ -z "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR"
        exit "$status"
    }
    trap cleanup EXIT
    local listing="$TMP_DIR/listing"

    if [[ -n "$report" ]]; then
        printf 'frame\ttime\tbytes\tvideo\taudio\tsubcode\tvaux\theader\n' > "$report"
    fi

    # cmp -l prints one line per differing byte: 1-based offset, then the two
    # octal values. awk folds those into per-frame, per-section counts using
    # the fixed DIF layout: each sequence is 150 blocks of 80 bytes -- header,
    # 2 subcode, 3 VAUX, then nine groups of one audio block and 15 video
    # blocks. A block is counted once no matter how many of its bytes differ.
    # awk exits early once --max frames are listed; cmp then stops on SIGPIPE.
    set +e
    cmp -l -n "$common" -- "$first" "$second" \
        | awk -v fb="$frame_bytes" -v max="${max:-0}" -v num="$fps_num" -v den="$fps_den" \
              -v report="$report" '
        BEGIN { frame = -1 }
        function flush(   secs, h, m, s) {
            if (frame < 0) return
            secs = frame * den / num
            h = int(secs / 3600); m = int(secs / 60) % 60; s = secs - int(secs / 60) * 60
            printf "%d  %02d:%02d:%06.3f  %d bytes  video:%d audio:%d subcode:%d vaux:%d header:%d\n",
                   frame, h, m, s, bytes, n["video"], n["audio"], n["subcode"], n["vaux"], n["header"]
            if (report != "")
                printf "%d\t%02d:%02d:%06.3f\t%d\t%d\t%d\t%d\t%d\t%d\n", frame, h, m, s, bytes,
                       n["video"], n["audio"], n["subcode"], n["vaux"], n["header"] >> report
            listed++
            frame = -1; bytes = 0; split("", n); split("", seen)
        }
        {
            off = $1 - 1
            f = int(off / fb)
            if (f != frame) {
                flush()
                if (max && listed >= max) { truncated = 1; exit }
                frame = f
            }
            bytes++
            blk = int((off % fb) / 80)
            if (!(blk in seen)) {
                seen[blk] = 1
                pos = blk % 150
                if (pos == 0) sec = "header"
                else if (pos <= 2) sec = "subcode"
                else if (pos <= 5) sec = "vaux"
                else if ((pos - 6) % 16 == 0) sec = "audio"
                else sec = "video"
                n[sec]++
            }
        }
        END {
            if (!truncated) flush()
            printf "#listed=%d truncated=%d\n", listed + 0, truncated + 0
        }' > "$listing"
    local cmp_status=${PIPESTATUS[0]} awk_status=${PIPESTATUS[1]}
    set -e

    local listed truncated
    read -r listed truncated < <(awk -F'[= ]' '/^#listed=/ {print $2, $4}' "$listing")
    (( awk_status == 0 )) && [[ -n "${listed:-}" ]] || {
        echo "[ERROR] Frame comparison failed (awk exit $awk_status)." >&2; return 2; }
    # cmp exits 0 when identical, 1 when bytes differ, and dies of SIGPIPE
    # (128+13) once awk stops reading after --max. Anything else is an error.
    case "$cmp_status" in
        0|1) ;;
        141) (( truncated )) || { echo "[ERROR] cmp was interrupted." >&2; return 2; } ;;
        *) echo "[ERROR] cmp failed with exit $cmp_status." >&2; return 2 ;;
    esac
    grep -v '^#' "$listing" || true

    local status=0
    echo ""
    if (( listed == 0 )); then
        echo "Differing frames: none"
    else
        echo "Differing frames: $listed$( (( truncated )) && echo " (listing stopped at --max $max)")"
        status=1
    fi
    if (( frames_a != frames_b )); then
        if (( frames_a > frames_b )); then
            echo "Only in first:    $(( frames_a - frames_b )) frames ($frames_b..$(( frames_a - 1 )))"
        else
            echo "Only in second:   $(( frames_b - frames_a )) frames ($frames_a..$(( frames_b - 1 )))"
        fi
        status=1
    fi
    [[ -z "$report" ]] || echo "Report:           $report"
    return "$status"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
