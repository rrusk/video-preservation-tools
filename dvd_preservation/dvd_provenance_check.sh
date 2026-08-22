#!/usr/bin/env bash
# dvd_provenance_check.sh
#
# Gathers provenance and structural-integrity evidence for a DVD-Video
# ISO image (VIDEO_TS/ + optional VIDEO_RM/ DVD-VR sibling dir). Mounts
# the ISO itself, runs the checks, then unmounts and cleans up --
# mirroring dvd_extract.sh's mounting approach so the two scripts behave
# consistently against the same ISO files.
#
# This consolidates an investigation that established, for one disc:
#   - manufacturer string "FUNAI" and DVD-VR mode signature embedded in
#     VIDEO_RM.IFO, indicating a Funai-made DVD-VR recorder, later
#     finalized to DVD-Video
#   - an embedded disc-label string (e.g. a date range) in VIDEO_RM.IFO
#   - a duplicate-title artifact in VTS_01_0.IFO (two PGCs pointing at
#     identical VOB content) verified by byte-for-byte md5sum
#   - systematic Cell Address Table (C_ADT) corruption that DVD-aware
#     tools (lsdvd, dvdbackup) tolerate but generic demuxers (ffprobe)
#     reject outright
#   - GOP timecode continuity across split VOBs, confirming one
#     uninterrupted recording session rather than multiple splices
#
# Only checks that previously produced real information are kept.
# Checks against a physical optical drive (isoinfo /dev/sr0, udevadm
# on the drive) were dropped: this script mounts and inspects an ISO
# file, not a disc in a tray.
#
# Usage:
#   ./dvd_provenance_check.sh <path/to/disc.iso>
#
# Requires: mediainfo, lsdvd, dvdbackup, ffprobe (ffmpeg package),
#           udisksctl (udisks2) or sudo, util-linux (lsblk/blkid/
#           findmnt). Missing analysis tools are skipped with a
#           warning rather than aborting the whole run; mounting
#           itself requires either udisksctl or sudo to succeed at all.
#
# Output: a single report file, written to the directory this script
#         is run from (not the ISO's directory), named
#         <ISO_basename>_<timestamp>.log
#

{
VERSION="1.0.0"

main() {
# Treat unset variables as errors; deliberately not -e, since we want to keep
# going and report partial results if one check fails (e.g. a tool isn't
# installed, or a malformed IFO trips a parser). The mount/unmount logic below
# still checks its own critical steps explicitly.
set -u

usage() {
    cat <<'EOF'
Usage:
  dvd_provenance_check.sh DISC.iso

Description:
  Mount a DVD-Video ISO read-only and write a provenance and structural report.
  Missing optional analysis tools are reported and skipped.

Options:
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.
EOF
}

case "${1:-}" in
    -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
        printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
        exit 2 ;;
esac
[[ $# -eq 1 ]] || { usage >&2; exit 2; }

INPUT="$1"

if [[ ! -f "${INPUT}" ]]; then
    echo "[ERROR] ISO file not found: ${INPUT}" >&2
    exit 1
fi

if [[ "${INPUT,,}" != *.iso ]]; then
    echo "[ERROR] Expected a .iso file: ${INPUT}" >&2
    exit 1
fi

# Report goes wherever this script was invoked from, named after the
# ISO itself plus a timestamp -- independent of the ISO's own location
# or the (possibly auto-chosen) mount point's name.
ISO_STEM="$(basename "${INPUT}")"; ISO_STEM="${ISO_STEM%.[Ii][Ss][Oo]}"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
REPORT="${PWD}/${ISO_STEM}_${TIMESTAMP}.log"

# --- ISO mounting (same approach as dvd_extract.sh) -------------------
#
# Two methods, tried in order:
#   1. udisksctl (no sudo) -- the same mechanism a desktop file manager
#      uses to mount removable media/ISO images via the udisks2 D-Bus
#      daemon and its polkit rules for the active console user.
#   2. sudo mount -o loop,ro (fallback) -- used automatically if
#      udisksctl is missing, or if it runs but fails (e.g. headless
#      box, SSH-only login, no active polkit session).
#
# Whichever method mounted it, the mount point and method are recorded
# so cleanup_mount can tear down the right way on exit.

MOUNT_POINT=""
MOUNTED_ISO=0
MOUNT_METHOD=""   # "udisks" or "sudo" -- which path actually mounted it
LOOP_DEVICE=""    # set only for the udisks path, needed to tear it down

cleanup_mount() {
    # An EXIT trap's own return status becomes the script's exit status, so
    # this has to hand back the status it was entered with. Without it the
    # final conditional below decided the exit code: it is false whenever
    # there was no temporary file to remove, which is the successful case.
    local status=$?
    if [[ ${MOUNTED_ISO} -eq 1 ]]; then
        if [[ "${MOUNT_METHOD}" == "udisks" ]]; then
            udisksctl unmount -b "${LOOP_DEVICE}" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "${LOOP_DEVICE}" >/dev/null 2>&1 || true
        elif [[ -n "${MOUNT_POINT}" ]]; then
            sudo umount "${MOUNT_POINT}" 2>/dev/null || true
            rmdir "${MOUNT_POINT}" 2>/dev/null || true
        fi
    fi
    [[ -n "${WORKDIR:-}" && -d "${WORKDIR:-}" ]] && rm -rf "${WORKDIR}"
    return "$status"
}
trap cleanup_mount EXIT
# A bare `trap ... EXIT` only fires when the script actually reaches its
# end or calls `exit` -- it does NOT by itself make Ctrl-C (SIGINT) stop
# the whole script early. Without an explicit INT/TERM handler, bash's
# default behaviour is to interrupt only the current foreground command
# (e.g. a `sleep` or a long-running external tool) and then continue on
# to the next line, silently running every remaining check anyway.
# Confirmed by direct test: sending SIGINT mid-run continued straight
# through to a normal, complete report rather than stopping. Trapping
# INT/TERM and exiting explicitly makes Ctrl-C behave as expected (stop
# now), while still going through cleanup_mount via the EXIT trap that
# an explicit `exit` triggers.
trap 'exit 130' INT
trap 'exit 143' TERM

mount_iso_via_udisks() {
    # $1: path to the .iso file. Sets MOUNT_POINT and LOOP_DEVICE and
    # returns 0 on success; returns 1 (leaving both unset) on any
    # failure, so the caller can fall back to sudo mount cleanly.
    UDISKS_FAIL_REASON=""

    if ! command -v udisksctl >/dev/null 2>&1; then
        UDISKS_FAIL_REASON="udisksctl is not installed (sudo apt install udisks2)"
        return 1
    fi

    local setup_out setup_err
    setup_err=$(mktemp)
    if ! setup_out=$(udisksctl loop-setup -f "$1" -r 2>"${setup_err}"); then
        UDISKS_FAIL_REASON="loop-setup failed: $(tr -d '\n' < "${setup_err}")"
        rm -f "${setup_err}"
        return 1
    fi
    rm -f "${setup_err}"
    # Expected: "Mapped file <path> as /dev/loopN."
    LOOP_DEVICE=$(echo "${setup_out}" | grep -oP '/dev/loop\d+')
    if [[ -z "${LOOP_DEVICE}" ]]; then
        UDISKS_FAIL_REASON="loop-setup succeeded but its output could not be parsed: ${setup_out}"
        return 1
    fi

    local mount_out mount_err
    mount_err=$(mktemp)
    if ! mount_out=$(udisksctl mount -b "${LOOP_DEVICE}" 2>"${mount_err}"); then
        UDISKS_FAIL_REASON="mount failed: $(tr -d '\n' < "${mount_err}")"
        rm -f "${mount_err}"
        udisksctl loop-delete -b "${LOOP_DEVICE}" >/dev/null 2>&1 || true
        LOOP_DEVICE=""
        return 1
    fi
    rm -f "${mount_err}"
    # Expected: "Mounted /dev/loopN at <mount_point>." -- note the
    # trailing period udisksctl appends as part of its sentence; strip
    # it so MOUNT_POINT doesn't end up with a literal "." suffix.
    MOUNT_POINT=$(echo "${mount_out}" | grep -oP ' at \K.*$' | sed 's/\.$//')
    if [[ -z "${MOUNT_POINT}" || ! -d "${MOUNT_POINT}" ]]; then
        UDISKS_FAIL_REASON="mount succeeded but its output could not be parsed: ${mount_out}"
        udisksctl unmount -b "${LOOP_DEVICE}" >/dev/null 2>&1 || true
        udisksctl loop-delete -b "${LOOP_DEVICE}" >/dev/null 2>&1 || true
        LOOP_DEVICE=""
        MOUNT_POINT=""
        return 1
    fi
    return 0
}

echo "Mounting ISO: ${INPUT}"
if mount_iso_via_udisks "${INPUT}"; then
    MOUNT_METHOD="udisks"
    echo "Mount point:  ${MOUNT_POINT}  (via udisksctl, no sudo)"
else
    echo "  [INFO] udisksctl mount failed; falling back to sudo mount."
    echo "         Reason: ${UDISKS_FAIL_REASON:-unknown}"
    MOUNT_POINT=$(mktemp -d /tmp/dvd_provenance_mount_XXXXXX)
    sudo mount -o loop,ro "${INPUT}" "${MOUNT_POINT}"
    MOUNT_METHOD="sudo"
    echo "Mount point:  ${MOUNT_POINT}"
fi
MOUNTED_ISO=1

if [[ ! -d "${MOUNT_POINT}/VIDEO_TS" ]]; then
    echo "[ERROR] ${MOUNT_POINT}/VIDEO_TS not found. Is this a DVD-Video ISO?" >&2
    exit 1
fi

VIDEO_TS_DIR="${MOUNT_POINT}/VIDEO_TS"
VIDEO_RM_DIR="${MOUNT_POINT}/VIDEO_RM"   # sibling of VIDEO_TS, not nested under it

# --- Helpers -------------------------------------------------------------

section() {
    # Print a section header to the report.
    {
        echo
        echo "================================================================"
        echo "== $1"
        echo "================================================================"
    } >> "${REPORT}"
}

run() {
    # Log and execute a command, redirecting its combined output to the
    # report. Continues even if the command fails or doesn't exist, so
    # one missing tool doesn't abort the whole investigation.
    local desc="$1"
    shift
    {
        echo
        echo "---- ${desc} ----"
        echo "\$ $*"
    } >> "${REPORT}"

    if ! command -v "$1" >/dev/null 2>&1; then
        echo "[skipped: '$1' not installed]" >> "${REPORT}"
        return
    fi

    "$@" >> "${REPORT}" 2>&1
}

run_piped() {
    # Like run(), but for a literal shell pipeline (e.g. "strings ... |
    # head -100") given as a single pre-quoted string, so the echoed
    # command line matches what's actually executed.
    local desc="$1" cmdline="$2" first_word
    first_word="${cmdline%% *}"
    {
        echo
        echo "---- ${desc} ----"
        echo "\$ ${cmdline}"
    } >> "${REPORT}"

    if ! command -v "${first_word}" >/dev/null 2>&1; then
        echo "[skipped: '${first_word}' not installed]" >> "${REPORT}"
        return
    fi

    eval "${cmdline}" >> "${REPORT}" 2>&1
}

# --- Begin report ---------------------------------------------------------

{
    echo "DVD provenance / integrity report"
    echo "ISO source  : ${INPUT}"
    echo "Mount point : ${MOUNT_POINT}  (via ${MOUNT_METHOD})"
    echo "Generated   : $(date)"
} > "${REPORT}"

# --- 1. Directory inventory ------------------------------------------------

section "Directory inventory"
run "Full recursive listing" ls -latR "${MOUNT_POINT}"

# --- 2. Filesystem / loop device identification ----------------------------
#
# Identifies whether the source media was likely DVD-RAM/DVD-RW (UDF,
# often with packet-writing traits) and which loop device the ISO is
# mounted on, without assuming a fixed loop number.

section "Filesystem and loop device"

MOUNT_LINE="$(mount | grep -F "${MOUNT_POINT}")"
{
    echo
    echo "---- mount entry for ${MOUNT_POINT} ----"
    echo "${MOUNT_LINE}"
} >> "${REPORT}"

# Use --mountpoint (exact match) rather than --target (nearest match
# walking up the tree), so this only reports a device when MOUNT_POINT
# is itself a real mount point -- not the device backing some parent
# directory it happens to live under.
LOOP_DEV="$(findmnt -n -o SOURCE --mountpoint "${MOUNT_POINT}" 2>/dev/null)"
if [[ -n "${LOOP_DEV}" && -e "${LOOP_DEV}" ]]; then
    run "lsblk filesystem info for ${LOOP_DEV}" lsblk -f "${LOOP_DEV}"
    run "blkid for ${LOOP_DEV}" blkid "${LOOP_DEV}"
else
    {
        echo
        echo "[skipped: ${MOUNT_POINT} is not itself a mount point, or its"
        echo " backing device could not be resolved -- nothing to report here]"
    } >> "${REPORT}"
fi

# --- 3. VIDEO_RM (DVD-VR) provenance strings -------------------------------
#
# VIDEO_RM is a DVD-VR Real-Time recording management directory written
# by stand-alone DVD recorders; it sits alongside VIDEO_TS, not under it.
# VIDEO_RM.IFO has been found to carry a manufacturer string (e.g. FUNAI)
# and an embedded disc-label string, both as plain ASCII fragments in an
# otherwise binary file.

section "VIDEO_RM (DVD-VR) provenance"

if [[ -d "${VIDEO_RM_DIR}" ]]; then
    run "strings: VIDEO_RM.IFO" strings -n 4 "${VIDEO_RM_DIR}/VIDEO_RM.IFO"
    run_piped "strings: VIDEO_RM.DAT (first 100 matches)" \
        "strings -n 4 '${VIDEO_RM_DIR}/VIDEO_RM.DAT' | head -100"
    run_piped "xxd: VIDEO_RM.IFO header (first 40 lines)" \
        "xxd '${VIDEO_RM_DIR}/VIDEO_RM.IFO' | head -40"
    run "cmp: VIDEO_RM.IFO vs VIDEO_RM.BUP" \
        cmp "${VIDEO_RM_DIR}/VIDEO_RM.IFO" "${VIDEO_RM_DIR}/VIDEO_RM.BUP"
else
    {
        echo
        echo "[No VIDEO_RM directory present at ${VIDEO_RM_DIR} -- this disc may"
        echo " not have been recorded in DVD-VR mode, or VR data was stripped"
        echo " during finalization.]"
    } >> "${REPORT}"
fi

# --- 4. VIDEO_TS provenance strings ----------------------------------------

section "VIDEO_TS provenance strings"
run "strings: VIDEO_TS.IFO" strings -n 4 "${VIDEO_TS_DIR}/VIDEO_TS.IFO"
run "strings: VTS_01_0.IFO" strings -n 4 "${VIDEO_TS_DIR}/VTS_01_0.IFO"

# --- 5. mediainfo --Full on every file -------------------------------------
#
# Equivalent to the original:
#   for i in */*; do echo $i; mediainfo --Full $i; done
# run from inside the mount point. Reproduced here with an explicit
# path so the script works regardless of cwd.

section "mediainfo --Full (all files)"
if command -v mediainfo >/dev/null 2>&1; then
    (
        cd "${MOUNT_POINT}" || exit 1
        for f in */*; do
            {
                echo
                echo "---- ${f} ----"
            } >> "${REPORT}"
            mediainfo --Full "$f" >> "${REPORT}" 2>&1
        done
    )
else
    echo "[skipped: 'mediainfo' not installed]" >> "${REPORT}"
fi

# --- 6. IFO/BUP backup-copy comparison --------------------------------------
#
# Where a .BUP exists alongside an .IFO, an identical cmp result means
# any corruption in the .IFO was baked in at finalization time (both
# copies match), rather than being damage to one copy only.

section "IFO vs BUP comparison"
run "cmp: VIDEO_TS.IFO vs VIDEO_TS.BUP" \
    cmp "${VIDEO_TS_DIR}/VIDEO_TS.IFO" "${VIDEO_TS_DIR}/VIDEO_TS.BUP"
run "cmp: VTS_01_0.IFO vs VTS_01_0.BUP" \
    cmp "${VIDEO_TS_DIR}/VTS_01_0.IFO" "${VIDEO_TS_DIR}/VTS_01_0.BUP"

# --- 7. lsdvd structural summary --------------------------------------------
#
# lsdvd parses the IFO more leniently than ffprobe; CHECK_VALUE warnings
# from libdvdread on the Cell Address Table are expected on a disc with
# this kind of finalization-time corruption and are tolerated rather
# than fatal. The count is captured for reference.

section "lsdvd structural summary"
run "lsdvd -v (verbose title/chapter/cell structure)" lsdvd -v "${MOUNT_POINT}"

if command -v lsdvd >/dev/null 2>&1; then
    CHECK_VALUE_COUNT="$(lsdvd -v "${MOUNT_POINT}" 2>&1 | grep -c CHECK_VALUE)"
    {
        echo
        echo "---- CHECK_VALUE warning count ----"
        echo "${CHECK_VALUE_COUNT} occurrences of 'CHECK_VALUE failed' from libdvdread"
        echo "(non-fatal; reflects Cell Address Table entries lsdvd tolerates)"
    } >> "${REPORT}"
fi

# --- 8. dvdbackup structural info -------------------------------------------
#
# Independent third parser, cross-checks mediainfo/lsdvd's title and
# chapter counts.

section "dvdbackup structural info"
run "dvdbackup -I (disc info dump)" dvdbackup -i "${MOUNT_POINT}" -I

# --- 9. ffprobe on the title-set IFO (expected to fail) ---------------------
#
# ffprobe is stricter than libdvdread/lsdvd and is expected to reject
# this IFO outright given the C_ADT corruption above. This is recorded
# as a documented, expected failure -- useful to know which tools are
# safe to rely on for sanity-checking discs with similar damage.

section "ffprobe on VTS_01_0.IFO (expected to fail on damaged C_ADT)"
run "ffprobe -hide_banner VTS_01_0.IFO" \
    ffprobe -hide_banner "${VIDEO_TS_DIR}/VTS_01_0.IFO"

# --- 10. Optional: duplicate-title byte-level verification ------------------
#
# Disc-specific and slow (extracts full titles, ~1-4 GB each), so this
# is opt-in via DVD_CHECK_TITLES="1 3" rather than run automatically.
# Set to whichever title numbers mediainfo/lsdvd/dvdbackup reported as
# having identical chapter/cell counts, to confirm with md5sum whether
# they are byte-for-byte the same underlying VOB content (as found
# previously: Title 1 and Title 3 were identical, a finalization-time
# duplicate-PGC artifact, not separately recorded content).
#
#   DVD_CHECK_TITLES="1 3" ./dvd_provenance_check.sh /path/to/disc.iso

section "Optional: duplicate-title byte-level verification"

if [[ -n "${DVD_CHECK_TITLES:-}" ]]; then
    if ! command -v dvdbackup >/dev/null 2>&1; then
        echo "[skipped: 'dvdbackup' not installed]" >> "${REPORT}"
    else
        WORKDIR="$(mktemp -d)"
        {
            echo
            echo "Comparing titles: ${DVD_CHECK_TITLES}"
            echo "Working directory: ${WORKDIR}"
        } >> "${REPORT}"

        for title in ${DVD_CHECK_TITLES}; do
            run "dvdbackup -t ${title} (extract title ${title})" \
                dvdbackup -i "${MOUNT_POINT}" -o "${WORKDIR}/title${title}" \
                    -t "${title}" -n "title${title}" -v
        done

        {
            echo
            echo "---- md5sum of extracted VOBs per title ----"
        } >> "${REPORT}"
        for title in ${DVD_CHECK_TITLES}; do
            find "${WORKDIR}/title${title}" -type f -name '*.VOB' -exec md5sum {} \; \
                >> "${REPORT}" 2>&1
        done

        # WORKDIR is removed by cleanup_mount on exit, not here -- so it
        # is still present (and visible to a person watching the report
        # appear) for the brief window between the md5sum step above and
        # script exit, and so a Ctrl-C mid-extraction still gets cleaned
        # up via the same trap rather than leaking a temp directory.
    fi
else
    {
        echo
        echo "[skipped: set DVD_CHECK_TITLES=\"<n> <m>\" to compare two title"
        echo " numbers byte-for-byte, e.g. DVD_CHECK_TITLES=\"1 3\". Identify"
        echo " candidate duplicate titles from matching chapter/cell counts"
        echo " in the mediainfo, lsdvd, or dvdbackup -I output above.]"
    } >> "${REPORT}"
fi

# --- 11. GOP timecode continuity across split VOBs --------------------------
#
# DVD-Video splits a single recording into multiple ~1GB VOB files at
# the filesystem level. Comparing each VOB's "Time code of first frame"
# (from the MPEG GOP header, via mediainfo) against the predicted end
# time of the previous VOB confirms whether the VOBs represent one
# continuous recording session or separate, spliced-together events.

section "GOP timecode continuity across VTS_01_*.VOB"

if command -v mediainfo >/dev/null 2>&1; then
    {
        echo
        echo "VOB                 First-frame timecode   Duration (ms)"
    } >> "${REPORT}"
    for vob in "${VIDEO_TS_DIR}"/VTS_01_*.VOB; do
        [[ -e "${vob}" ]] || continue
        info="$(mediainfo --Full "${vob}" 2>/dev/null)"
        tc="$(grep "Time code of first frame" <<< "${info}" | head -1 | awk -F': ' '{print $2}')"
        dur="$(grep "^Duration " <<< "${info}" | head -1 | awk -F': ' '{print $2}')"
        printf '%-20s%-24s%s\n' "$(basename "${vob}")" "${tc:-n/a}" "${dur:-n/a}" \
            >> "${REPORT}"
    done
    {
        echo
        echo "Compare each VOB's first-frame timecode to the previous VOB's"
        echo "start time + duration; a close match (within ~1s) across all"
        echo "splits indicates one uninterrupted recording session."
    } >> "${REPORT}"
else
    echo "[skipped: 'mediainfo' not installed]" >> "${REPORT}"
fi

# --- Done --------------------------------------------------------------

echo "Report written to: ${REPORT}"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
