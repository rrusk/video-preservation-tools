#!/usr/bin/env bash
# Compare the decoded video frames in two media files using SHA-256 hashes.

{
main() {
set -euo pipefail

VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage:
  compare_frames.sh [OPTIONS] FIRST SECOND

Description:
  Decode the first video stream in each file and report frame positions whose
  pixels differ. Container metadata and compressed packets are not compared.

Arguments:
  FIRST                 First video.
  SECOND                Second video.

Options:
  --report FILE  Write mismatches to FILE. If omitted, a timestamped report is
                 created in the current directory only when differences exist.
  -h, --help     Show this help.
  -V, --version  Show the version and exit.

Exit status:
  0  all decoded frames are identical
  1  decoded frames differ
  2  usage, dependency, input, or decoding error
EOF
}

report=""
declare -a inputs=()
while (( $# > 0 )); do
    case "$1" in
        --report)
            (( $# >= 2 )) || { echo "[ERROR] --report requires a path." >&2; exit 2; }
            report=$2
            shift 2
            ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            inputs+=("$@")
            break
            ;;
        -*)
            echo "[ERROR] Unknown option: $1" >&2
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
        *)
            inputs+=("$1")
            shift
            ;;
    esac
done

if (( ${#inputs[@]} != 2 )); then
    usage >&2
    exit 2
fi

for command_name in ffmpeg awk mktemp; do
    command -v "$command_name" >/dev/null 2>&1 || {
        echo "[ERROR] Required command not found: $command_name" >&2
        exit 2
    }
done

video1=${inputs[0]}
video2=${inputs[1]}
for video in "$video1" "$video2"; do
    [[ -f $video ]] || { echo "[ERROR] File not found: $video" >&2; exit 2; }
done

if [[ -n $report && -e $report ]]; then
    echo "[ERROR] Report already exists; refusing to overwrite: $report" >&2
    exit 2
fi

work_dir=$(mktemp -d /tmp/compare-frames.XXXXXX) || {
    echo "[ERROR] Could not create a temporary directory." >&2
    exit 2
}
trap 'rm -rf -- "$work_dir"' EXIT

hash_frames() {
    local input=$1
    local framehash=$2
    local normalized=$3

    if ! ffmpeg -hide_banner -loglevel error -i "$input" -map 0:v:0 \
        -f framehash -hash sha256 -y "$framehash"; then
        echo "[ERROR] Could not decode video frames from: $input" >&2
        return 1
    fi

    # framehash columns are stream, DTS, PTS, duration, size, hash. Add a
    # sequential frame number so mismatches remain understandable even when
    # timestamps are discontinuous or the two files contain different counts.
    awk -F',' '
        BEGIN { OFS="\t"; frame=0 }
        !/^#/ {
            for (i=1; i<=NF; i++) {
                sub(/^[[:space:]]+/, "", $i)
                sub(/[[:space:]]+$/, "", $i)
            }
            print frame++, $3, $6
        }
    ' "$framehash" > "$normalized"
}

echo "Hashing decoded frames:"
echo "  First:  $video1"
hash_frames "$video1" "$work_dir/first.framehash" "$work_dir/first.tsv" || exit 2
echo "  Second: $video2"
hash_frames "$video2" "$work_dir/second.framehash" "$work_dir/second.tsv" || exit 2

temp_report="$work_dir/differences.tsv"
printf 'frame\tfirst_pts\tsecond_pts\tfirst_sha256\tsecond_sha256\n' > "$temp_report"

awk -F'\t' -v OFS='\t' '
    NR == FNR {
        first_pts[$1]=$2
        first_hash[$1]=$3
        first_seen[$1]=1
        if ($1 > max_first) max_first=$1
        next
    }
    {
        second_seen[$1]=1
        if (!($1 in first_seen)) {
            print $1, "MISSING", $2, "MISSING", $3
        } else if (first_hash[$1] != $3) {
            print $1, first_pts[$1], $2, first_hash[$1], $3
        }
    }
    END {
        for (frame=0; frame<=max_first; frame++) {
            if ((frame in first_seen) && !(frame in second_seen)) {
                print frame, first_pts[frame], "MISSING", first_hash[frame], "MISSING"
            }
        }
    }
' "$work_dir/first.tsv" "$work_dir/second.tsv" >> "$temp_report"

first_count=$(wc -l < "$work_dir/first.tsv")
second_count=$(wc -l < "$work_dir/second.tsv")
difference_count=$(( $(wc -l < "$temp_report") - 1 ))

echo "Frame counts: first=$first_count, second=$second_count"
if (( difference_count == 0 )); then
    echo "[OK] All decoded video frames are identical."
    exit 0
fi

if [[ -z $report ]]; then
    report="frame_differences_$(date +%Y%m%d_%H%M%S).tsv"
fi
report_dir=$(dirname "$report")
[[ -d $report_dir ]] || {
    echo "[ERROR] Report directory does not exist: $report_dir" >&2
    exit 2
}
cp -- "$temp_report" "$report"

echo "[REVIEW] $difference_count decoded frame position(s) differ."
echo "Report: $report"
echo "First mismatches:"
sed -n '1,11p' "$report"
exit 1
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
