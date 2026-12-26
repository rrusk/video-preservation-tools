#!/usr/bin/env bash
# Generate small synthetic media fixtures for functional smoke tests.
# Version: 1.0.0

{
main() {
set -euo pipefail

VERSION="1.0.0"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
OUTPUT_DIR="$SCRIPT_DIR/generated"

usage() {
    cat <<'EOF'
Usage: generate_fixtures.sh [--output-dir DIR]

Description:
  Generate short synthetic MP4, MKV, MPEG-2, and NTSC DV inputs plus chapter
  text. Existing fixture files in the output directory are replaced.

Options:
  --output-dir DIR  Destination (default: tests/fixtures/generated).
  -h, --help        Show this help and exit.
  -V, --version     Show the version and exit.

Dependencies:
  ffmpeg and ffprobe; libx264, MPEG-2, DV, AAC, MP2, and PCM encoders
EOF
}

while (($#)); do
    case $1 in
        --output-dir)
            (($# >= 2)) || { printf '[ERROR] --output-dir requires a value\n' >&2; exit 2; }
            OUTPUT_DIR=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        *)
            printf '[ERROR] Unknown option: %s\n' "$1" >&2
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2
            ;;
    esac
done

for command_name in ffmpeg ffprobe; do
    command -v "$command_name" >/dev/null 2>&1 || {
        printf '[ERROR] Required command not found: %s\n' "$command_name" >&2
        exit 1
    }
done

encoder_list=$(ffmpeg -hide_banner -encoders 2>/dev/null | awk 'NF >= 2 {print $2}')
for encoder_name in libx264 mpeg2video dvvideo aac mp2 pcm_s16le; do
    if ! grep -Fxq -- "$encoder_name" <<<"$encoder_list"; then
        printf '[ERROR] Required FFmpeg encoder is unavailable: %s\n' \
            "$encoder_name" >&2
        exit 1
    fi
done

OUTPUT_PARENT=$(dirname -- "$OUTPUT_DIR")
mkdir -p -- "$OUTPUT_PARENT"
WORK_DIR=$(mktemp -d "$OUTPUT_PARENT/.fixture-build.XXXXXX") || {
    printf '[ERROR] Could not create fixture staging directory\n' >&2
    exit 1
}
cleanup() { rm -rf -- "$WORK_DIR"; }
trap cleanup EXIT HUP INT TERM

printf 'Generating progressive H.264/AAC fixture...\n'
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=2' \
    -f lavfi -i 'sine=frequency=1000:sample_rate=48000:duration=2' \
    -map 0:v:0 -map 1:a:0 -c:v libx264 -preset ultrafast -crf 28 \
    -pix_fmt yuv420p -c:a aac -b:a 128k -ac 2 -frames:v 60 \
    "$WORK_DIR/progressive.mp4"

# Interlaced fixtures for the PSNRf inter-field check. The metric compares a
# frame's two fields against each other, so what matters is not the picture but
# whether the fields AGREE. The clean fixture's fields come from one progressive
# picture and therefore agree closely; the damaged one has alternate lines
# displaced horizontally over a known window, which is what a dropped or
# mistracked field looks like to the metric.
#
# 720x480 is not cosmetic: hi8_quality.sh crops to 720:472 for Hi8/DV geometry,
# and a smaller frame makes that crop fail with a message blaming the
# signalstats filter.
printf 'Generating interlaced field-quality fixtures...\n'
for variant in clean damaged; do
    if [ "$variant" = clean ]; then
        FIELD_VF='setfield=tff'
    else
        # Frames 30-44 (1.0-1.5 s at 29.97) get every other line shifted 60 px.
        FIELD_VF="setfield=tff,geq=lum='if(between(T,1.0,1.5), if(mod(Y,2), lum(X,Y), lum(mod(X+60,W),Y)), lum(X,Y))':cb='cb(X,Y)':cr='cr(X,Y)'"
    fi
    ffmpeg -hide_banner -loglevel error -y \
        -f lavfi -i 'testsrc2=size=720x480:rate=30000/1001:duration=2' \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=2' \
        -map 0:v:0 -map 1:a:0 -vf "$FIELD_VF" \
        -c:v ffv1 -c:a pcm_s16le -ac 2 \
        "$WORK_DIR/fields_${variant}.mkv"
done

printf 'Generating interlaced MPEG-2/MP2 fixture...\n'
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'testsrc2=size=720x480:rate=30000/1001:duration=1' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
    -map 0:v:0 -map 1:a:0 -vf 'setfield=tff' -flags +ildct+ilme \
    -c:v mpeg2video -b:v 2500k -maxrate 6000k -bufsize 1835k \
    -c:a mp2 -b:a 192k -ac 2 -frames:v 30 -f mpeg \
    "$WORK_DIR/interlaced.mpg"

printf 'Generating multi-GOP interlaced MPEG-2 fixture...\n'
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'testsrc2=size=720x480:rate=30000/1001' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000' \
    -map 0:v:0 -map 1:a:0 -vf 'setfield=tff' -flags +ildct+ilme \
    -c:v mpeg2video -g 15 -b:v 2500k -maxrate 6000k -bufsize 1835k \
    -c:a mp2 -b:a 192k -ac 2 -frames:v 150 -f mpeg \
    "$WORK_DIR/interlaced_long.mpg"

# Matroska stores a random SegmentUID and a writing date, so without bitexact
# output this fixture differs on every run. The flags must follow the inputs to
# apply to the output rather than to an input.
printf 'Generating Matroska fixture...\n'
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'testsrc2=size=320x240:rate=30' \
    -f lavfi -i 'sine=frequency=1000:sample_rate=48000' \
    -map 0:v:0 -map 1:a:0 -c:v libx264 -preset ultrafast -crf 28 \
    -pix_fmt yuv420p -c:a aac -b:a 128k -ac 2 -frames:v 60 \
    -fflags +bitexact -flags:v +bitexact -flags:a +bitexact \
    "$WORK_DIR/progressive.mkv"

printf 'Generating NTSC DV/PCM fixture...\n'
ffmpeg -hide_banner -loglevel error -y -threads 1 \
    -f lavfi -i 'testsrc2=size=720x480:rate=30000/1001' \
    -f lavfi -i 'sine=frequency=880:sample_rate=48000' \
    -map 0:v:0 -map 1:a:0 -vf 'format=yuv411p,setfield=bff' \
    -c:v dvvideo -pix_fmt yuv411p -c:a pcm_s16le -ar 48000 -ac 2 \
    -t 1.001 -f dv "$WORK_DIR/ntsc.dv"

cat >"$WORK_DIR/chapters.ogm.txt" <<'EOF'
CHAPTER01=00:00:00.000
CHAPTER01NAME=Opening pattern
CHAPTER02=00:00:01.000
CHAPTER02NAME=Second pattern
EOF

cat >"$WORK_DIR/chapter_names.txt" <<'EOF'
Opening pattern
Second pattern
EOF

validate_fixture() {
    local fixture=$1 expected_video=$2 expected_audio=$3 expected_frames=$4
    local actual_video actual_audio actual_channels actual_frames

    actual_video=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name -of default=nw=1:nk=1 "$WORK_DIR/$fixture")
    actual_audio=$(ffprobe -v error -select_streams a:0 \
        -show_entries stream=codec_name -of default=nw=1:nk=1 "$WORK_DIR/$fixture")
    actual_channels=$(ffprobe -v error -select_streams a:0 \
        -show_entries stream=channels -of default=nw=1:nk=1 "$WORK_DIR/$fixture")
    actual_frames=$(ffprobe -v error -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$WORK_DIR/$fixture")

    [[ $actual_video == "$expected_video" ]] || {
        printf '[ERROR] %s video codec: expected %s, found %s\n' \
            "$fixture" "$expected_video" "$actual_video" >&2
        return 1
    }
    [[ $actual_audio == "$expected_audio" ]] || {
        printf '[ERROR] %s audio codec: expected %s, found %s\n' \
            "$fixture" "$expected_audio" "$actual_audio" >&2
        return 1
    }
    [[ $actual_channels == 2 ]] || {
        printf '[ERROR] %s audio: expected stereo, found %s channel(s)\n' \
            "$fixture" "$actual_channels" >&2
        return 1
    }
    [[ $actual_frames == "$expected_frames" ]] || {
        printf '[ERROR] %s frame count: expected %s, found %s\n' \
            "$fixture" "$expected_frames" "$actual_frames" >&2
        return 1
    }
}

validate_fixture progressive.mp4 h264 aac 60
validate_fixture progressive.mkv h264 aac 60
validate_fixture interlaced.mpg mpeg2video mp2 30
validate_fixture interlaced_long.mpg mpeg2video mp2 150
validate_fixture ntsc.dv dvvideo pcm_s16le 30
validate_fixture fields_clean.mkv ffv1 pcm_s16le 60
validate_fixture fields_damaged.mkv ffv1 pcm_s16le 60

# The field fixtures are only useful if the metric actually separates them, so
# the separation is asserted here rather than assumed by the tests that use
# them. A generator that quietly produced two identical files would otherwise
# make those tests pass for the wrong reason.
psnrf_min() {
    ffmpeg -hide_banner -loglevel error -i "$WORK_DIR/$1" \
        -vf 'extractplanes=y,split[f][g];[f]field=top[top];[g]field=bottom[bot];[top][bot]psnr=stats_file=-' \
        -f null - 2>/dev/null \
        | awk '{ for (i = 1; i <= NF; i++) { split($i, kv, ":")
                     if (kv[1] == "psnr_y" && (m == "" || kv[2] + 0 < m)) m = kv[2] + 0 } }
                END { printf "%.2f", (m == "" ? -1 : m) }'
}
clean_min=$(psnrf_min fields_clean.mkv)
damaged_min=$(psnrf_min fields_damaged.mkv)
awk -v c="$clean_min" -v d="$damaged_min" 'BEGIN { exit !(c > 25 && d < 20 && c - d > 10) }' || {
    printf '[ERROR] field fixtures do not separate: clean min %s dB, damaged min %s dB\n' \
        "$clean_min" "$damaged_min" >&2
    exit 1
}

# The long MPEG-2 fixture exists to exercise GOP-boundary logic, so its GOP
# count is the property worth asserting, not just its length.
keyframes=$(ffprobe -v error -select_streams v:0 -show_frames \
    -show_entries frame=key_frame -of default=nw=1:nk=1 "$WORK_DIR/interlaced_long.mpg" \
    2>/dev/null | grep -c '^1')
if (( keyframes < 5 )); then
    printf '[ERROR] interlaced_long.mpg has %s keyframe(s); expected several GOPs\n' \
        "$keyframes" >&2
    exit 1
fi

# Do not expose a partially generated set. The marker is removed before the
# short install phase and written only after every validated file is in place.
mkdir -p -- "$OUTPUT_DIR"
rm -f -- "$OUTPUT_DIR/.complete"
for fixture in progressive.mp4 progressive.mkv interlaced.mpg \
        interlaced_long.mpg ntsc.dv fields_clean.mkv fields_damaged.mkv \
        chapters.ogm.txt chapter_names.txt; do
    mv -f -- "$WORK_DIR/$fixture" "$OUTPUT_DIR/$fixture"
done
( cd "$OUTPUT_DIR" && sha256sum -- progressive.mp4 progressive.mkv interlaced.mpg \
    interlaced_long.mpg ntsc.dv fields_clean.mkv fields_damaged.mkv \
    chapters.ogm.txt chapter_names.txt ) \
    >"$OUTPUT_DIR/.sha256"
printf 'fixture-set 1.2.0\n' >"$OUTPUT_DIR/.complete"

printf '\nGenerated fixtures in %s\n' "$OUTPUT_DIR"
du -h -- "$OUTPUT_DIR"/*
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
