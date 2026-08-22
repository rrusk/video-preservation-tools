#!/usr/bin/env bash
# Audit the audio layout of DV captures without decoding the media.
#
# The original check_audio_sample_rate.sh examined only the first audio stream,
# and audit_archive_sample_rates.sh searched one particular archive via locate.
# This replacement reports every audio stream and accepts files or directories.

{
main() {
set -uo pipefail

VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage:
  audit_dv_audio.sh [OPTIONS] [FILE|DIRECTORY ...]

Description:
  Report the codec, sample rate, bit depth, and channel layout of every audio
stream visible to ffprobe. Directories are searched recursively for .dv and
.avi files. Any media format supported by ffprobe may be supplied explicitly.
With no paths, the current directory is searched.

This is an audio-layout metadata audit. It does not decode the entire audio
track or certify that the audio, video, or DV bitstream is free of corruption.

A capture is marked REVIEW when it has no visible audio stream, more than one
audio stream, or an audio stream whose sample rate is not 48000 Hz. In
particular, this identifies captures made with a camcorder's 32 kHz/two-stream
audio mode, which can break scripts that assume one 48 kHz stream.

  By default, only files requiring review and files that could not be probed are
printed. Use --all to include the details for files that pass the audit.

  --drift reads each file's AAUX packs to the end (no decoding) and reports how
far its audio would drift from the picture if played as one continuous stream,
as a DV2 AVI's separate PCM track or an audio export is. Audio inside the DV
plays frame by frame and does not drift; a camcorder's unlocked audio clock
makes a continuous track run early or late by tenths of a second over a tape.

Options:
      --all             Include files that pass the audit.
      --drift           Also report each file's audio drift (reads the whole file).
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Exit status:
  0  all files have one 48 kHz audio stream
  1  one or more files require review
  2  usage, dependency, filesystem, or ffprobe error, or a file whose drift
     could not be read
EOF
}

show_all=0
show_drift=0
declare -a inputs=()
while (( $# > 0 )); do
    case "$1" in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)
            usage
            exit 0
            ;;
        --all)
            show_all=1
            ;;
        --drift)
            show_drift=1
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
            ;;
    esac
    shift
done

(( ${#inputs[@]} > 0 )) || inputs=(".")

if ! command -v ffprobe >/dev/null 2>&1; then
    echo "[ERROR] Required dependency 'ffprobe' was not found." >&2
    exit 2
fi
drift_tool="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd)/dv_audio_drift.py"
if (( show_drift )); then
    command -v python3 >/dev/null 2>&1 || {
        echo "[ERROR] Required dependency 'python3' (for --drift) was not found." >&2
        exit 2
    }
    [[ -f $drift_tool ]] || { echo "[ERROR] --drift needs $drift_tool" >&2; exit 2; }
fi

declare -a files=()
declare -A seen=()
input_errors=0

add_file() {
    local file=$1
    if [[ -z ${seen["$file"]+present} ]]; then
        files+=("$file")
        seen["$file"]=1
    fi
}

for input in "${inputs[@]}"; do
    if [[ -f $input ]]; then
        add_file "$input"
    elif [[ -d $input ]]; then
        while IFS= read -r -d '' file; do
            add_file "$file"
        done < <(find "$input" -type f \( -iname '*.dv' -o -iname '*.avi' \) -print0 | sort -z)
    else
        echo "[ERROR] File or directory not found: $input" >&2
        input_errors=1
    fi
done

if (( ${#files[@]} == 0 )); then
    echo "[ERROR] No files to audit." >&2
    exit 2
fi

files_ok=0
files_review=0
probe_errors=0
drift_errors=0

probe_diagnostics=$(mktemp)
trap 'rm -f -- "$probe_diagnostics"' EXIT

echo "Audio layout audit (metadata only)"
echo "  This does not validate full-file audio content or DV bitstream integrity."

for file in "${files[@]}"; do
    : > "$probe_diagnostics"
    if ! audio_info=$(ffprobe -v error -select_streams a \
        -show_entries stream=index,codec_name,sample_rate,channels,channel_layout,bits_per_sample,bits_per_raw_sample \
        -of compact=p=0:nk=0 -- "$file" 2>"$probe_diagnostics"); then
        echo
        echo "ERROR: $file"
        echo "  ffprobe could not inspect this file."
        if [[ -s $probe_diagnostics ]]; then
            echo "  ffprobe diagnostics:"
            sed 's/^/    /' "$probe_diagnostics"
        fi
        ((probe_errors++))
        continue
    fi

    if [[ -s $probe_diagnostics ]]; then
        echo
        echo "FFPROBE DIAGNOSTICS: $file"
        echo "  These messages are not included in the audio-layout OK/REVIEW result."
        echo "  DV decoder messages can indicate video or DV bitstream damage."
        sed 's/^/    /' "$probe_diagnostics"
    fi

    mapfile -t streams < <(printf '%s\n' "$audio_info" | sed '/^$/d')
    stream_count=${#streams[@]}
    declare -a findings=()

    if (( stream_count == 0 )); then
        findings+=("no audio stream is visible to ffprobe")
    elif (( stream_count > 1 )); then
        findings+=("$stream_count audio streams are present; verify that consumers handle all of them")
    fi

    declare -a stream_reports=()
    audio_number=0
    for stream in "${streams[@]}"; do
        index="?"
        codec="unknown"
        rate="unknown"
        channels="unknown"
        layout="unknown"
        bits="unknown"
        raw_bits="unknown"

        IFS='|' read -ra fields <<< "$stream"
        for field in "${fields[@]}"; do
            key=${field%%=*}
            value=${field#*=}
            case "$key" in
                index) index=$value ;;
                codec_name) codec=$value ;;
                sample_rate) rate=$value ;;
                channels) channels=$value ;;
                channel_layout) layout=$value ;;
                bits_per_sample) bits=$value ;;
                bits_per_raw_sample) raw_bits=$value ;;
            esac
        done

        if [[ $bits == 0 || $bits == N/A || $bits == unknown ]]; then
            bits=$raw_bits
        fi
        if [[ $bits == 0 || $bits == N/A || $bits == unknown ]]; then
            bits="unspecified"
        fi
        [[ $layout == unknown || $layout == N/A ]] && layout="unspecified"

        printf -v stream_report \
            '    a:%d (stream %s): codec=%s, rate=%s Hz, bits=%s, channels=%s, layout=%s' \
            "$audio_number" "$index" "$codec" "$rate" "$bits" "$channels" "$layout"
        stream_reports+=("$stream_report")

        if [[ $rate != 48000 ]]; then
            if [[ $rate == 32000 ]]; then
                findings+=("audio a:$audio_number uses 32 kHz rather than 48 kHz")
            else
                findings+=("audio a:$audio_number uses ${rate} Hz rather than 48000 Hz")
            fi
        fi
        ((audio_number++))
    done

    if (( ${#findings[@]} == 0 )); then
        ((files_ok++))
        if (( show_all )); then
            echo
            echo "OK: $file"
            echo "  Audio streams: $stream_count"
            printf '%s\n' "${stream_reports[@]}"
        fi
    else
        echo
        echo "REVIEW: $file"
        echo "  Audio streams: $stream_count"
        if (( ${#stream_reports[@]} > 0 )); then
            printf '%s\n' "${stream_reports[@]}"
        fi
        for finding in "${findings[@]}"; do
            echo "    - $finding"
        done
        ((files_review++))
    fi

    if (( show_drift )); then
        echo
        echo "DRIFT: $file"
        # The helper names the file on its first line, already given above.
        if ! python3 "$drift_tool" -- "$file" | tail -n +2; then
            ((drift_errors++))
        fi
    fi
done

echo
echo "Summary (audio layout metadata only):"
echo "  ${#files[@]} file(s), $files_ok OK, $files_review REVIEW, $probe_errors probe error(s)"
if (( files_ok > 0 && ! show_all )); then
    echo "  Details for $files_ok OK file(s) were omitted; use --all to display them."
fi
echo "  OK does not certify full-file audio content or DV bitstream integrity."

if (( show_drift )); then
    echo "  Drift read for $(( ${#files[@]} - probe_errors - drift_errors )) file(s); $drift_errors could not be read."
fi

if (( input_errors > 0 || probe_errors > 0 || drift_errors > 0 )); then
    exit 2
elif (( files_review > 0 )); then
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
