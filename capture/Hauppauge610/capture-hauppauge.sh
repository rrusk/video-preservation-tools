#!/usr/bin/env bash
# capture-hauppauge.sh
# Usage: capture-hauppauge.sh [OPTIONS] [--svideo|--composite] [--output-dir DIR] <SOURCE_ID> [DESCRIPTION]
#
# Captures from a Hauppauge USB-Live2 (cx231xx) device to a lossless FFV1/MKV
# file with a simultaneous live monitor window.
#
# Output naming follows capture_passthrough.sh conventions:
#   OUTPUT_DIR/SOURCE_ID[_DESCRIPTION]_TIMESTAMP/
#       SOURCE_ID[_DESCRIPTION]_TIMESTAMP_INPUT[_bBRIGHTNESS][_cCONTRAST]...mkv
#
# Every run establishes all supported controls. Values read back from the
# device, rather than merely requested values, determine the status display and
# filename suffix.
#
# Arguments:
#   SOURCE_ID      Required on command line or prompted interactively.
#                  Short identifier for the tape, e.g. "VHS" or "VHS_Tape_01".
#                  Spaces are converted to underscores.
#   DESCRIPTION    Optional additional context, e.g. tape title.
#                  Spaces are converted to underscores.
#                  If SOURCE_ID is not provided on the command line both
#                  SOURCE_ID and DESCRIPTION are prompted interactively.
#
# Options:
#   --svideo          Use the S-Video input (Hauppauge input 1).
#   --composite       Use the Composite input (Hauppauge input 0).
#                     If neither is specified the script prompts interactively.
#
#   --brightness N    Luma level at the ADC (0-255, default 129).
#                     129 is the cx231xx hardware default.  Lower values
#                     attenuate the signal going into the ADC, recovering
#                     highlight headroom when the VCR output is running hot.
#                     Use vhs_quality.sh --sample 120 to compare captures at
#                     different values and choose the one that minimises
#                     widespread_clip without crushing shadows.
#
#   --contrast N      Luma range compression (0-95, default 35).
#                     If brightness is reduced, a small contrast increase may
#                     be needed to maintain tonal separation.
#
#   --saturation N    Chroma richness (0-100, default 40).
#                     Adjust if colours appear washed out or oversaturated.
#
#   --hue N           Chroma phase offset in tenths of a degree (-2000 to
#                     +2000, default 0).  Adjust if vhs_quality.sh shows a
#                     consistent U/V chroma bias.  Small steps (100) make
#                     noticeable changes — adjust carefully.
#
#   --gamma N         Midtone response curve (100-300, default 140).
#                     Affects shadow and highlight compression.  Leave at
#                     default unless brightness/contrast alone cannot correct
#                     shadow crush or highlight compression.
#
#   --sharpness N     Edge enhancement (0-70, default 5).
#                     Default is already low which is correct for archival.
#                     Do not increase unless content is unusually soft.
#
#   --output-dir DIR  Root directory under which the capture subdirectory is
#                     created. Defaults to the common preservation root's
#                     captures directory. Created if absent.
#
# Controls that differ from their hardware defaults are embedded in the output
# filename so captures at different settings sort and compare without renaming.

usage() {
    cat <<'EOF'
Usage:
  capture-hauppauge.sh [OPTIONS] SOURCE_ID [DESCRIPTION]

Description:
  Capture Hauppauge USB-Live2 video and audio to a lossless FFV1/PCM MKV while
  displaying a live monitor.

Options:
      --svideo          Select S-Video input.
      --composite       Select composite input.
      --brightness N    Brightness, 0-255.
      --contrast N      Contrast, 0-95.
      --saturation N    Saturation, 0-100.
      --hue N           Hue, -2000 to 2000.
      --gamma N         Gamma, 100-300.
      --sharpness N     Sharpness, 0-70.
      --output-dir DIR  Capture root (default:
                        ~/VideoPreservation/captures).
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Dependencies:
  v4l2-ctl, arecord, ffmpeg, ffplay, and ffprobe
EOF
}

{
main() {
set -euo pipefail

VERSION="1.0.0"

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# Validate the command line before probing hardware so `--help`, unknown
# options, and missing option values behave predictably even when the capture
# device is disconnected.
preflight_args=("$@")
preflight_index=0
while (( preflight_index < ${#preflight_args[@]} )); do
    argument="${preflight_args[$preflight_index]}"
    case "$argument" in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        --brightness|--contrast|--saturation|--hue|--gamma|--sharpness|--output-dir)
            (( preflight_index + 1 < ${#preflight_args[@]} )) || usage_error "$argument requires a value"
            preflight_index=$((preflight_index + 2))
            ;;
        --svideo|--composite) preflight_index=$((preflight_index + 1)) ;;
        --) break ;;
        -*) usage_error "unknown option: $argument" ;;
        *) preflight_index=$((preflight_index + 1)) ;;
    esac
done

# ------------------------------------------------------------------------------
# Helper: confirm_continue REASON
# Prints a prominent warning and prompts the user to continue or abort.
# Reads from /dev/tty so the prompt works even when stdin is redirected.
# Exits on anything but y/Y.
# ------------------------------------------------------------------------------
confirm_continue() {
    local reason="$1"
    echo ""
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "  WARNING: ${reason}"
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    printf "  Continue anyway? [y/N] "
    local answer
    read -r answer </dev/tty
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        echo "  Aborting."
        exit 1
    fi
    echo ""
}

# --- 1. Dependency Check ---
MISSING_PKGS=()
type v4l2-ctl >/dev/null 2>&1 || MISSING_PKGS+=("v4l-utils")
type arecord  >/dev/null 2>&1 || MISSING_PKGS+=("alsa-utils")
type ffmpeg   >/dev/null 2>&1 || MISSING_PKGS+=("ffmpeg")
type ffplay   >/dev/null 2>&1 || MISSING_PKGS+=("ffmpeg (ffplay)")
type ffprobe  >/dev/null 2>&1 || MISSING_PKGS+=("ffmpeg (ffprobe)")

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo "Error: Missing required tools: ${MISSING_PKGS[*]}"
    echo "Please run: sudo apt update && sudo apt install v4l-utils alsa-utils ffmpeg"
    exit 1
fi

# --- 2. Robust Hardware Detection ---
# Finds the video node specifically for Hauppauge hardware
VIDEO_DEV=$(v4l2-ctl --list-devices 2>/dev/null | grep -iA 5 "Hauppauge" | grep -o "/dev/video[0-9]\+" | head -n 1 || true)

# Detects audio via the manufacturer name or the specific chipset driver
AUDIO_CARD=$(arecord -l 2>/dev/null | grep -iE "Hauppauge|Cx231xx" | head -n 1 | cut -d' ' -f2 | tr -d ':' || true)

if [ -z "$VIDEO_DEV" ] || [ -z "$AUDIO_CARD" ]; then
    echo "Error: Hauppauge hardware not fully detected."
    echo "Video: ${VIDEO_DEV:-NOT FOUND} | Audio Card: ${AUDIO_CARD:-NOT FOUND}"
    exit 1
fi

AUDIO_DEV="hw:${AUDIO_CARD},0"

# --- 3. Argument Parsing ---
# V4L2 control defaults match cx231xx hardware defaults exactly.
# These are the expected USB-Live2 defaults. Every value is applied on every
# run so settings retained from a previous capture cannot leak into this one.
BRIGHTNESS=129   # range 0-255
CONTRAST=35      # range 0-95
SATURATION=40    # range 0-100
HUE=0            # range -2000 to +2000 (tenths of a degree)
GAMMA=140        # range 100-300
SHARPNESS=5      # range 0-70

# Track which controls were explicitly requested so a rejected adjustment can
# be distinguished from failure while resetting an expected default.
declare -A CTRL_SET=( [brightness]=0 [contrast]=0 [saturation]=0
                      [hue]=0 [gamma]=0 [sharpness]=0 )

# Default output root: matches the other capture tools.
PRESERVATION_ROOT="${VIDEO_PRESERVATION_ROOT:-${HOME}/VideoPreservation}"
OUTPUT_DIR="${PRESERVATION_ROOT}/captures"

# Input selection: empty means prompt the user interactively.
# INPUT_NUM is the V4L2 input index (0=Composite, 1=S-Video).
INPUT_NUM=""
INPUT_LABEL=""

# Tape identification: SOURCE_ID required, DESCRIPTION optional.
SOURCE_ID=""
EXTRA_DESC=""

# ------------------------------------------------------------------------------
# Helper: validate_int NAME VALUE MIN MAX
# Checks that VALUE is an integer within [MIN, MAX].  Exits on failure.
# Handles negative values (e.g. hue range -2000 to +2000).
# ------------------------------------------------------------------------------
validate_int() {
    local name="$1" val="$2" min="$3" max="$4"
    if [[ ! "$val" =~ ^-?[0-9]+$ ]] || (( val < min || val > max )); then
        usage_error "--${name} requires an integer in the range ${min} to ${max}"
    fi
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --brightness)
            [[ $# -ge 2 ]] || usage_error "--brightness requires a value"
            validate_int brightness "$2" 0 255
            BRIGHTNESS="$2"; CTRL_SET[brightness]=1; shift 2 ;;
        --contrast)
            [[ $# -ge 2 ]] || usage_error "--contrast requires a value"
            validate_int contrast "$2" 0 95
            CONTRAST="$2"; CTRL_SET[contrast]=1; shift 2 ;;
        --saturation)
            [[ $# -ge 2 ]] || usage_error "--saturation requires a value"
            validate_int saturation "$2" 0 100
            SATURATION="$2"; CTRL_SET[saturation]=1; shift 2 ;;
        --hue)
            [[ $# -ge 2 ]] || usage_error "--hue requires a value"
            validate_int hue "$2" -2000 2000
            HUE="$2"; CTRL_SET[hue]=1; shift 2 ;;
        --gamma)
            [[ $# -ge 2 ]] || usage_error "--gamma requires a value"
            validate_int gamma "$2" 100 300
            GAMMA="$2"; CTRL_SET[gamma]=1; shift 2 ;;
        --sharpness)
            [[ $# -ge 2 ]] || usage_error "--sharpness requires a value"
            validate_int sharpness "$2" 0 70
            SHARPNESS="$2"; CTRL_SET[sharpness]=1; shift 2 ;;
        --output-dir)
            if [[ -z "${2:-}" ]]; then
                usage_error "--output-dir requires a directory path"
            fi
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --svideo)
            [[ -z "$INPUT_NUM" || "$INPUT_NUM" -eq 1 ]] || usage_error "--svideo and --composite are mutually exclusive"
            INPUT_NUM=1
            INPUT_LABEL="svideo"
            shift
            ;;
        --composite)
            [[ -z "$INPUT_NUM" || "$INPUT_NUM" -eq 0 ]] || usage_error "--svideo and --composite are mutually exclusive"
            INPUT_NUM=0
            INPUT_LABEL="composite"
            shift
            ;;
        -h|--help)
            usage; exit 0
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            if [[ -z "$SOURCE_ID" ]]; then
                SOURCE_ID="$1"
            elif [[ -z "$EXTRA_DESC" ]]; then
                EXTRA_DESC="$1"
            else
                echo "Error: unexpected argument: $1"
                exit 1
            fi
            shift
            ;;
    esac
done

# Query the attached driver so runtime defaults and ranges, rather than only
# the expected cx231xx values above, govern this capture. An explicit request
# must fit both the documented safety range and the live driver range. An
# unspecified control is reset to the default reported by this device.
CONTROL_LIST=$(v4l2-ctl -d "$VIDEO_DEV" --list-ctrls 2>/dev/null || true)
if [[ -z "$CONTROL_LIST" ]]; then
    echo "Error: could not query V4L2 controls from $VIDEO_DEV."
    exit 1
fi

load_control_metadata() {
    local name="$1" variable="$2" explicitly_set="$3" expected_default="$4"
    local line min max default selected

    line=$(printf '%s\n' "$CONTROL_LIST" | awk -v name="$name" '$1 == name {print; exit}')
    min=$(printf '%s\n' "$line" | sed -n 's/.*min=\(-\{0,1\}[0-9]\+\).*/\1/p')
    max=$(printf '%s\n' "$line" | sed -n 's/.*max=\(-\{0,1\}[0-9]\+\).*/\1/p')
    default=$(printf '%s\n' "$line" | sed -n 's/.*default=\(-\{0,1\}[0-9]\+\).*/\1/p')

    if [[ ! "$min" =~ ^-?[0-9]+$ || ! "$max" =~ ^-?[0-9]+$ ||
          ! "$default" =~ ^-?[0-9]+$ ]]; then
        echo "Error: could not determine ${name} range/default from $VIDEO_DEV."
        echo "Driver entry: ${line:-NOT FOUND}"
        exit 1
    fi

    printf -v "${variable}_MIN" '%s' "$min"
    printf -v "${variable}_MAX" '%s' "$max"
    printf -v "${variable}_DEFAULT" '%s' "$default"

    if [[ "$explicitly_set" -eq 1 ]]; then
        selected="${!variable}"
        if (( selected < min || selected > max )); then
            echo "Error: --${name}=${selected} is outside the attached driver's range ${min} to ${max}."
            exit 1
        fi
    else
        printf -v "$variable" '%s' "$default"
    fi

    if [[ "$default" != "$expected_default" ]]; then
        echo "WARNING: ${name} driver default is ${default}; expected ${expected_default}."
    fi
}

load_control_metadata brightness BRIGHTNESS "${CTRL_SET[brightness]}" 129
load_control_metadata contrast CONTRAST "${CTRL_SET[contrast]}" 35
load_control_metadata saturation SATURATION "${CTRL_SET[saturation]}" 40
load_control_metadata hue HUE "${CTRL_SET[hue]}" 0
load_control_metadata gamma GAMMA "${CTRL_SET[gamma]}" 140
load_control_metadata sharpness SHARPNESS "${CTRL_SET[sharpness]}" 5

# Sanitise: convert spaces to underscores, strip non-alphanumeric characters.
# Matches capture_passthrough.sh sanitisation logic.
SAFE_ID=$(printf '%s' "$SOURCE_ID" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')
SAFE_DESC=$(printf '%s' "$EXTRA_DESC" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')

# Create output root if needed and verify it is writable.
if [[ ! -d "$OUTPUT_DIR" ]]; then
    mkdir -p "$OUTPUT_DIR" || {
        echo "Error: could not create output root: $OUTPUT_DIR"
        exit 1
    }
    echo "Created output root: $OUTPUT_DIR"
fi
if [[ ! -w "$OUTPUT_DIR" ]]; then
    echo "Error: output root is not writable: $OUTPUT_DIR"
    exit 1
fi

echo "--------------------------------------------------------"
echo "HAUPPAUGE CAPTURE SYSTEM"
echo "Detected:    Video=$VIDEO_DEV | Audio=$AUDIO_DEV"
echo "Requested controls:"
echo "  Brightness: $BRIGHTNESS | Contrast:  $CONTRAST | Saturation: $SATURATION"
echo "  Hue:        $HUE | Gamma: $GAMMA | Sharpness: $SHARPNESS"
echo "Driver ranges/defaults:"
echo "  Brightness: $BRIGHTNESS_MIN..$BRIGHTNESS_MAX (default $BRIGHTNESS_DEFAULT)"
echo "  Contrast:   $CONTRAST_MIN..$CONTRAST_MAX (default $CONTRAST_DEFAULT)"
echo "  Saturation: $SATURATION_MIN..$SATURATION_MAX (default $SATURATION_DEFAULT)"
echo "  Hue:        $HUE_MIN..$HUE_MAX (default $HUE_DEFAULT)"
echo "  Gamma:      $GAMMA_MIN..$GAMMA_MAX (default $GAMMA_DEFAULT)"
echo "  Sharpness:  $SHARPNESS_MIN..$SHARPNESS_MAX (default $SHARPNESS_DEFAULT)"
echo "Output root: $(realpath "$OUTPUT_DIR")"
echo "--------------------------------------------------------"

# --- 4. Tape Identification ---
# If SOURCE_ID was not supplied on the command line, prompt interactively.
# This mirrors capture_passthrough.sh which requires SOURCE_ID as a positional
# argument; here we accept it on the command line or via prompt for flexibility.
if [[ -z "$SAFE_ID" ]]; then
    printf "Tape SOURCE_ID (e.g. VHS or VHS_Tape_01): "
    read -r _raw_id </dev/tty
    SAFE_ID=$(printf '%s' "$_raw_id" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')
    if [[ -z "$SAFE_ID" ]]; then
        echo "Error: SOURCE_ID is required."
        exit 1
    fi
    printf "Description (optional, e.g. Workshop_Tape_1 — press Enter to skip): "
    read -r _raw_desc </dev/tty
    SAFE_DESC=$(printf '%s' "$_raw_desc" | tr '[:space:]' '_' | tr -cd '[:alnum:]_-')
    echo ""
fi

# --- 5. Input Selection ---
# If not specified on the command line, prompt the user now before the
# duration prompt so all configuration is confirmed before any hardware
# initialisation happens.
if [[ -z "$INPUT_NUM" ]]; then
    echo "Select video input:"
    echo "  1) S-Video    (use when VCR has a separate S-Video output)"
    echo "  2) Composite  (use when VCR has only composite, or S-Video clips)"
    printf "Choice [1/2]: "
    local_choice=""
    read -r local_choice </dev/tty
    case "$local_choice" in
        1)
            INPUT_NUM=1
            INPUT_LABEL="svideo"
            ;;
        2)
            INPUT_NUM=0
            INPUT_LABEL="composite"
            ;;
        *)
            echo "Error: please enter 1 for S-Video or 2 for Composite."
            exit 1
            ;;
    esac
    echo ""
fi
echo "Input:      ${INPUT_LABEL} (V4L2 input ${INPUT_NUM})"
echo "--------------------------------------------------------"

# --- 6. Duration Prompt ---
# Accepts friendly formats: bare seconds (120), or h/m/s combinations
# (10s, 39m, 1h, 1h30m, 1h30m45s).  Converts to integer seconds for ffmpeg -t.
echo "Enter duration (e.g., 10s, 39m, 1h30m, 2h) [default 10s]: "
read -r DUR_INPUT </dev/tty
DUR_INPUT=${DUR_INPUT:-10s}

# Parse into total seconds by matching each h/m/s component independently.
# Sequential =~ matches each reuse BASH_REMATCH cleanly without nested group
# index confusion.
DUR_SECS=0
if [[ "$DUR_INPUT" =~ ^[0-9]+$ ]]; then
    # Bare integer — treat as seconds.
    DUR_SECS="$DUR_INPUT"
elif [[ "$DUR_INPUT" =~ ^([0-9]+h)?([0-9]+m)?([0-9]+s?)?$ ]] \
     && [[ "$DUR_INPUT" =~ [hms] ]]; then
    [[ "$DUR_INPUT" =~ ([0-9]+)h ]] && DUR_SECS=$(( DUR_SECS + BASH_REMATCH[1] * 3600 ))
    [[ "$DUR_INPUT" =~ ([0-9]+)m ]] && DUR_SECS=$(( DUR_SECS + BASH_REMATCH[1] * 60  ))
    [[ "$DUR_INPUT" =~ ([0-9]+)s ]] && DUR_SECS=$(( DUR_SECS + BASH_REMATCH[1]       ))
else
    echo "Error: unrecognised duration '${DUR_INPUT}'."
    echo "Use seconds (120), or combine h/m/s (39m, 1h30m, 2h, 90s)."
    exit 1
fi

if (( DUR_SECS <= 0 )); then
    echo "Error: duration must be greater than zero."
    exit 1
fi

# Human-readable label for the banner.
DUR_LABEL="${DUR_INPUT}"

# --- 7. Hardware Initialization ---
if ! v4l2-ctl -d "$VIDEO_DEV" -i "$INPUT_NUM" >/dev/null 2>&1; then
    echo "Error: failed to select ${INPUT_LABEL} input ${INPUT_NUM} on $VIDEO_DEV."
    exit 1
fi
if ! v4l2-ctl -d "$VIDEO_DEV" -s ntsc >/dev/null 2>&1; then
    echo "Error: failed to set the NTSC video standard on $VIDEO_DEV."
    exit 1
fi

# Set a control and replace the requested variable with the value read back
# from the device. Read-back values are the capture audit record.
apply_and_read_ctrl() {
    local name="$1" requested="$2" variable="$3" explicitly_set="$4"
    local actual

    if ! v4l2-ctl -d "$VIDEO_DEV" --set-ctrl="${name}=${requested}" 2>/dev/null; then
        if [[ "$explicitly_set" -eq 1 ]]; then
            confirm_continue "${name}=${requested} was rejected by the driver. The actual value will be read back and recorded."
        else
            echo "WARNING: could not reset ${name} to expected default ${requested}."
        fi
    fi

    actual=$(v4l2-ctl -d "$VIDEO_DEV" --get-ctrl="$name" 2>/dev/null \
        | awk -F: 'NF >= 2 {gsub(/[[:space:]]/, "", $2); print $2; exit}' || true)
    if [[ ! "$actual" =~ ^-?[0-9]+$ ]]; then
        echo "Error: could not read back the actual ${name} control from $VIDEO_DEV."
        exit 1
    fi
    if [[ "$actual" != "$requested" ]]; then
        echo "WARNING: requested ${name}=${requested}, device reports ${actual}."
    fi
    printf -v "$variable" '%s' "$actual"
}

apply_and_read_ctrl brightness "$BRIGHTNESS" BRIGHTNESS "${CTRL_SET[brightness]}"
apply_and_read_ctrl contrast "$CONTRAST" CONTRAST "${CTRL_SET[contrast]}"
apply_and_read_ctrl saturation "$SATURATION" SATURATION "${CTRL_SET[saturation]}"
apply_and_read_ctrl hue "$HUE" HUE "${CTRL_SET[hue]}"
apply_and_read_ctrl gamma "$GAMMA" GAMMA "${CTRL_SET[gamma]}"
apply_and_read_ctrl sharpness "$SHARPNESS" SHARPNESS "${CTRL_SET[sharpness]}"

# Build the filename suffix from values actually reported by the device.
# Format: _bBRIGHTNESS_cCONTRAST_sSATURATION_hHUE_gGAMMA_shSHARPNESS
# Only non-default values are included to keep filenames concise.
CTRL_SUFFIX=""
[[ "$BRIGHTNESS" -ne "$BRIGHTNESS_DEFAULT" ]] && CTRL_SUFFIX+="_b${BRIGHTNESS}"
[[ "$CONTRAST"   -ne "$CONTRAST_DEFAULT"   ]] && CTRL_SUFFIX+="_c${CONTRAST}"
[[ "$SATURATION" -ne "$SATURATION_DEFAULT" ]] && CTRL_SUFFIX+="_s${SATURATION}"
[[ "$HUE"        -ne "$HUE_DEFAULT"        ]] && CTRL_SUFFIX+="_h${HUE}"
[[ "$GAMMA"      -ne "$GAMMA_DEFAULT"      ]] && CTRL_SUFFIX+="_g${GAMMA}"
[[ "$SHARPNESS"  -ne "$SHARPNESS_DEFAULT"  ]] && CTRL_SUFFIX+="_sh${SHARPNESS}"

echo "Hardware initialised."
echo "Actual controls read from device:"
echo "  Brightness: $BRIGHTNESS | Contrast:  $CONTRAST | Saturation: $SATURATION"
echo "  Hue:        $HUE | Gamma: $GAMMA | Sharpness: $SHARPNESS"
echo ""
echo "--------------------------------------------------------"
echo "  Start VCR playback now."
echo "  Wait for the JVC video calibration to complete (~7s)."
echo "  Then press Enter to begin recording."
echo "--------------------------------------------------------"
read -r < /dev/tty

# Timestamp is taken here so the filename reflects when recording actually
# starts, not when the script was launched.
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Build BASE_NAME matching capture_passthrough.sh convention:
#   SOURCE_ID[_DESCRIPTION]_TIMESTAMP
# Then append the Hauppauge input and any non-default read-back controls.
if [[ -n "$SAFE_DESC" ]]; then
    BASE_NAME="${SAFE_ID}_${SAFE_DESC}_${TIMESTAMP}"
else
    BASE_NAME="${SAFE_ID}_${TIMESTAMP}"
fi

CAPTURE_DIR="${OUTPUT_DIR}/${BASE_NAME}"
mkdir -p "$CAPTURE_DIR" || {
    echo "Error: could not create capture directory: $CAPTURE_DIR"
    exit 1
}
FINAL_OUTPUT_FILE="${CAPTURE_DIR}/${BASE_NAME}_${INPUT_LABEL}${CTRL_SUFFIX}.mkv"
OUTPUT_FILE="${CAPTURE_DIR}/.${BASE_NAME}_${INPUT_LABEL}${CTRL_SUFFIX}.in-progress.mkv"
CAPTURE_PUBLISHED=false

# Never leave an interrupted or failed recording under the normal archival
# filename. Preserve any bytes that may be recoverable, but label them
# explicitly incomplete so later workflows cannot mistake them for a capture
# that passed the codec/readability checks below.
cleanup_capture() {
    local status=$?
    trap - EXIT INT TERM
    if [[ "$CAPTURE_PUBLISHED" != true && -e "$OUTPUT_FILE" ]]; then
        local incomplete="${FINAL_OUTPUT_FILE%.mkv}.incomplete.mkv"
        mv -f -- "$OUTPUT_FILE" "$incomplete"
        printf 'Preserved incomplete capture: %s\n' "$incomplete" >&2
    fi
    exit "$status"
}
trap cleanup_capture EXIT INT TERM

# --- 8. Action: Starting Combined Capture & Monitor ---
# Using rawvideo for master archive and NUT pipe for live monitoring
# Removed -nodb and -alwaysontop to avoid the ESM parsing errors
echo "ACTION: Starting Lossless FFV1 Capture for ${DUR_LABEL} (${DUR_SECS}s)..."
echo "FILE:   $FINAL_OUTPUT_FILE"
echo "EXIT:   Press 'q' in the monitor window to stop"
echo "--------------------------------------------------------"

# Using FFV1 version 3 for archival stability.
# Archive is written as FFV1 lossless to the MKV file.
# The NUT pipe to ffplay provides the live monitor with audio.
# 2026-05-06: -pix_fmt yuyv422 -> yuv422p. yuyv422 is a packed V4L2 capture
#             format, not an archival format. yuv422p is the correct planar
#             4:2:2 representation — the conversion is lossless (no chroma
#             discarded) and yuv422p is handled correctly by all downstream
#             pipeline tools and ffprobe.
set +e
ffmpeg -hide_banner -loglevel error \
       -f v4l2 -thread_queue_size 2048 -video_size 720x480 -i "$VIDEO_DEV" \
       -f alsa -thread_queue_size 2048 -i "$AUDIO_DEV" \
       -t "$DUR_SECS" \
       -c:v ffv1 -level 3 -coder 1 -context 1 -pix_fmt yuv422p \
       -c:a pcm_s16le \
       -f tee -map 0:v -map 1:a \
       "$OUTPUT_FILE|[f=nut]pipe:1" | ffplay -i - -window_title "RECORDING MONITOR" -autoexit
PIPELINE_STATUS=("${PIPESTATUS[@]}")
set -e
FFMPEG_STATUS="${PIPELINE_STATUS[0]}"
FFPLAY_STATUS="${PIPELINE_STATUS[1]}"

# --- 9. Terminal Completion Alert ---
CAPTURE_VALID=false
if [[ -s "$OUTPUT_FILE" ]] && \
   ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
       -of default=noprint_wrappers=1:nokey=1 "$OUTPUT_FILE" 2>/dev/null | grep -qx ffv1 && \
   ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
       -of default=noprint_wrappers=1:nokey=1 "$OUTPUT_FILE" 2>/dev/null | grep -q '^pcm_'; then
    CAPTURE_VALID=true
fi

if [[ "$CAPTURE_VALID" == true ]]; then
    mv -f -- "$OUTPUT_FILE" "$FINAL_OUTPUT_FILE"
    CAPTURE_PUBLISHED=true
    SIZE=$(du -h "$FINAL_OUTPUT_FILE" | cut -f1)
    echo -e "\a"
    echo "********************************************************"
    echo "             CAPTURE FINISHED SUCCESSFULLY             "
    echo "********************************************************"
    echo "FILE: $FINAL_OUTPUT_FILE ($SIZE)"
    if [[ "$FFMPEG_STATUS" -ne 0 || "$FFPLAY_STATUS" -ne 0 ]]; then
        echo "NOTE: capture/monitor exited early (ffmpeg=$FFMPEG_STATUS, ffplay=$FFPLAY_STATUS)."
        echo "      The recorded MKV is readable, but verify its ending and duration."
    fi
    echo "NEXT: Run 'vhs_quality.sh $OUTPUT_FILE'"
    echo "********************************************************"
else
    echo -e "\a"
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "                ERROR: CAPTURE FAILED                  "
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "ffmpeg status: $FFMPEG_STATUS | ffplay status: $FFPLAY_STATUS"
    echo "Output is missing or does not contain readable FFV1 video and PCM audio."
    exit 1
fi
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
