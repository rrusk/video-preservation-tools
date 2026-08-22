#!/bin/bash
# dvd_fix_mpg_mtime.sh -- Set the mtime of already-extracted .mpg files to the
# mtime of their source VOBs, read directly from the .ISO.
#
# dvd_extract.sh stamps its own extractions this way; this gives the same
# time to an .mpg extracted some other way.
#
# Every content VOB is scanned and the newest timestamp wins. The ISO is parsed
# in-process, so there is nothing to mount and nothing to clean up.
#
# See dvd_preservation/README.md for why every VOB is scanned rather than a
# representative one, and why the isoinfo fallback is deliberately second-best.
#
# .mpg matching: for an ISO stem such as "19960525_19961117", matches
# "<stem>.mpg" and any "<stem>_*.mpg" in the same directory, so a trimmed
# derivative inherits the mtime of the file it came from. The underscore is
# required, so a stem that is a bare prefix of another cannot match by accident.
#
# Usage:
#   dvd_fix_mpg_mtime.sh [OPTIONS] <file.ISO> [<file2.ISO> ...]
#
# Arguments:
#   <file.ISO> ...    One or more .iso/.ISO files; shell globbing handles
#                     multiple discs, e.g. dvd_fix_mpg_mtime.sh *.ISO
#
# Options:
#   --set-iso-mtime   Also set each .ISO file's own mtime to the ISO9660 PVD
#                     Creation Date. That is disc authoring time, not source
#                     recording time, so it is off by default. Discs with an
#                     all-zero creation date are skipped with a warning.
#   -n, --dry-run     Print what would be touched without touching anything.
#   -h, --help        Show this help and exit.
#   -V, --version     Show the version and exit.
#
# Dependencies:
#   Required: python3 (standard library only; no pip packages)
#   Optional: genisoimage, for the isoinfo last-resort fallback
#

{
main() {
set -euo pipefail

SCRIPT_VERSION="1.0.0"

# ==============================================================================
# Usage
# ==============================================================================
usage() {
    sed -n '2,/^set -euo/{ /^set -euo/d; s/^# \{0,1\}//; p }' "$0"
    exit 0
}

# ==============================================================================
# Embedded ISO9660 directory-record parser. Nothing is mounted: the Primary
# Volume Descriptor lives at a fixed location (LBA 16 / byte offset 32768) on
# every ISO9660 disc and names the root directory's own extent. Walking that
# extent's directory records locates VIDEO_TS; walking ITS extent finds every
# VTS_NN_[1-9]*.VOB entry, each carrying a 7-byte recording date/time field
# (year/month/day/hour/minute/second plus a signed GMT offset in 15-minute
# units) -- full second precision, the same bytes a mounted filesystem driver
# would expose. The GMT-offset byte is decoded, not assumed to be UTC; this was
# confirmed against a disc authored under America/Los_Angeles with a source file
# touched to a known -0700 timestamp. Total bytes read per disc: the PVD sector
# plus the root and VIDEO_TS directory extents, a few KB whether the disc holds
# 500MB or 4.3GB, because VOB content is never opened. Invoked as:
#   python3 - vob-max  <iso>   -> prints "<epoch>\t<filename>" for the
#                                  newest content VOB on the disc
#   python3 - pvd-date <iso>   -> prints "<epoch>" for the PVD Creation
#                                  Date, or nothing if that field is unset
# Both exit 0 on success (including "found nothing valid" for pvd-date,
# which is a legitimate disc state, not an error) and non-zero on a
# genuine parse failure, so the caller can fall back to isoinfo -l.
# Passed no interpolated shell values -- argv only -- per the same
# injection-avoidance rule dvd_extract.sh's own embedded Python follows.
# ==============================================================================
run_iso9660_parser() {
    # $1: mode ("vob-max" or "pvd-date"); $2: path to the .iso file.
    python3 - "$1" "$2" <<'PYEOF'
import sys
import struct
import calendar
import datetime
import re

SECTOR = 2048
VOB_RE = re.compile(rb'^VTS_(\d{2})_([1-9]\d*)\.VOB(;\d+)?$', re.IGNORECASE)


def read_dir_records(data):
    """Yield (name, is_dir, lba, size, date_bytes) for each entry in a
    directory extent's raw bytes. A directory record never spans a
    logical-sector boundary (ECMA-119): a zero length byte means "skip
    to the next sector", not "stop"."""
    total = len(data)
    for block_start in range(0, total, SECTOR):
        pos = block_start
        block_end = min(block_start + SECTOR, total)
        while pos < block_end:
            reclen = data[pos]
            if reclen == 0:
                break
            rec = data[pos:pos + reclen]
            len_fi = rec[32]
            name = rec[33:33 + len_fi]
            lba = struct.unpack_from('<I', rec, 2)[0]
            size = struct.unpack_from('<I', rec, 10)[0]
            date_bytes = rec[18:25]
            is_dir = bool(rec[25] & 0x02)
            yield name, is_dir, lba, size, date_bytes
            pos += reclen


def decode_dir_datetime(b7):
    """Decode a directory record's 7-byte recording date/time (ECMA-119
    9.1.5) to a Unix epoch (UTC). Returns None if unset (all-zero)."""
    if b7 == b'\x00' * 7:
        return None
    year = 1900 + b7[0]
    month, day, hour, minute, second = b7[1], b7[2], b7[3], b7[4], b7[5]
    offset_raw = b7[6]
    gmt_offset = offset_raw - 256 if offset_raw >= 128 else offset_raw
    try:
        naive = datetime.datetime(year, month, day, hour, minute, second)
    except ValueError:
        return None
    utc = naive - datetime.timedelta(minutes=15 * gmt_offset)
    return calendar.timegm(utc.timetuple())


def read_pvd(f):
    f.seek(16 * SECTOR)
    pvd = f.read(SECTOR)
    if len(pvd) < SECTOR or pvd[0:1] != b'\x01' or pvd[1:6] != b'CD001':
        raise ValueError('not a valid ISO9660 Primary Volume Descriptor')
    return pvd


def read_extent(f, lba, size):
    f.seek(lba * SECTOR)
    return f.read(size)


def find_video_ts(root_data):
    for name, is_dir, lba, size, _ in read_dir_records(root_data):
        if is_dir and name.upper() == b'VIDEO_TS':
            return lba, size
    return None


def cmd_vob_max(iso_path):
    with open(iso_path, 'rb') as f:
        pvd = read_pvd(f)
        root_rec = pvd[156:156 + 34]
        root_lba = struct.unpack_from('<I', root_rec, 2)[0]
        root_size = struct.unpack_from('<I', root_rec, 10)[0]
        root_data = read_extent(f, root_lba, root_size)

        video_ts = find_video_ts(root_data)
        if video_ts is None:
            sys.stderr.write('no VIDEO_TS directory found\n')
            return 1
        vts_data = read_extent(f, *video_ts)

        best_epoch = None
        best_name = None
        for name, is_dir, _, _, date_bytes in read_dir_records(vts_data):
            if is_dir:
                continue
            if not VOB_RE.match(name):
                continue
            epoch = decode_dir_datetime(date_bytes)
            if epoch is None:
                continue
            if best_epoch is None or epoch > best_epoch:
                best_epoch = epoch
                best_name = name.split(b';')[0].decode('ascii', 'replace')

        if best_epoch is None:
            sys.stderr.write('no content VOBs with a usable date found\n')
            return 1
        print(f'{best_epoch}\t{best_name}')
        return 0


def cmd_pvd_date(iso_path):
    with open(iso_path, 'rb') as f:
        pvd = read_pvd(f)
    field = pvd[813:813 + 17]
    digits = field[0:16]
    offset_raw = field[16]
    if digits == b'0' * 16:
        return 0  # unset -- a legitimate disc state, not an error
    text = digits.decode('ascii')
    year, month, day = int(text[0:4]), int(text[4:6]), int(text[6:8])
    hour, minute, second = int(text[8:10]), int(text[10:12]), int(text[12:14])
    gmt_offset = offset_raw - 256 if offset_raw >= 128 else offset_raw
    try:
        naive = datetime.datetime(year, month, day, hour, minute, second)
    except ValueError:
        sys.stderr.write('PVD creation date field is not a valid date\n')
        return 1
    utc = naive - datetime.timedelta(minutes=15 * gmt_offset)
    print(calendar.timegm(utc.timetuple()))
    return 0


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ('vob-max', 'pvd-date'):
        sys.stderr.write('usage: iso9660_parse {vob-max|pvd-date} <iso>\n')
        return 2
    mode, iso_path = sys.argv[1], sys.argv[2]
    try:
        if mode == 'vob-max':
            return cmd_vob_max(iso_path)
        return cmd_pvd_date(iso_path)
    except (OSError, ValueError, struct.error) as exc:
        sys.stderr.write(f'{exc}\n')
        return 1


sys.exit(main())
PYEOF
}

# ==============================================================================
# Argument parsing
# ==============================================================================
SET_ISO_MTIME=0
DRY_RUN=0
ISOS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --set-iso-mtime)
            SET_ISO_MTIME=1; shift ;;
        -n|--dry-run)
            DRY_RUN=1; shift ;;
        -h|--help)
            usage ;;
        -V|--version)
            printf '%s %s\n' "${0##*/}" "$SCRIPT_VERSION"
            exit 0
            ;;
        -*)
            echo "[ERROR] Unknown option: $1"
            echo "Run with --help for usage."
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)
            ISOS+=("$1"); shift ;;
    esac
done

if [[ ${#ISOS[@]} -eq 0 ]]; then
    echo "[ERROR] No .ISO file(s) specified."
    echo "Run with --help for usage."
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "[ERROR] python3 is required but not found."
    exit 1
fi

HAVE_ISOINFO=0
if command -v isoinfo >/dev/null 2>&1; then
    HAVE_ISOINFO=1
fi

TOUCHED_COUNT=0
FAILED_ISOS=()

# ==============================================================================
# Set an ISO's own mtime to its PVD Creation Date (--set-iso-mtime only)
# ==============================================================================
set_iso_creation_mtime() {
    local iso="$1" out epoch

    if out=$(run_iso9660_parser pvd-date "$iso" 2>/dev/null) && [[ -n "$out" ]]; then
        epoch="$out"
    elif [[ $HAVE_ISOINFO -eq 1 ]]; then
        # Fallback: isoinfo -debug -d is the only way this isoinfo build
        # prints the Creation Date field at all -- isoinfo -d alone omits
        # it.
        local dbg line y m d hms
        if ! dbg=$(isoinfo -debug -d -i "$iso" 2>/dev/null); then
            echo "  [WARN] Could not read PVD info -- skipping ISO mtime."
            return
        fi
        line=$(grep -P '^Creation Date:' <<<"$dbg" || true)
        if [[ -z "$line" ]]; then
            echo "  [WARN] No Creation Date field reported -- skipping ISO mtime."
            return
        fi
        read -r _ _ y m d hms <<<"$line"
        if [[ -z "$y" || "$y" == "0000" ]]; then
            echo "  [WARN] ISO reports no creation date (0000-00-00) -- skipping ISO mtime."
            return
        fi
        hms="${hms%.*}"
        if ! epoch=$(date -d "${y}-${m}-${d} ${hms}" +%s 2>/dev/null); then
            echo "  [WARN] Could not parse ISO creation date -- skipping."
            return
        fi
    else
        echo "  [WARN] ISO reports no creation date (or it could not be read) -- skipping ISO mtime."
        return
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  [DRY-RUN] Would set ISO mtime to $(date -d "@${epoch}" '+%Y-%m-%d %H:%M:%S'): $(basename "$iso")"
    else
        touch -d "@${epoch}" "$iso"
        echo "  [OK] ISO mtime set to $(date -d "@${epoch}" '+%Y-%m-%d %H:%M:%S'): $(basename "$iso")"
    fi
}

# ==============================================================================
# Determine an ISO's content-domain timestamp.
#
# Primary path (full second precision, true max across every content
# VOB): the embedded iso9660_parse "vob-max" mode -- see the parser's own
# header comment above for exactly what it reads.
#
# Fallback path (date-only): if python3's parse fails outright (e.g. a
# non-standard disc with no plain ISO9660 root where expected), and
# isoinfo is available, scan isoinfo -l's directory listing for content
# VOBs (VTS_NN_[1-9]*.VOB) instead, which yields date-only precision.
#
# Sets on success (return 0): NEWEST_EPOCH, NEWEST_SOURCE (file basename,
# for reporting), NEWEST_PRECISION ("full" or "date-only").
# Returns 1 if nothing usable was found by either path.
# ==============================================================================
get_disc_timestamp() {
    local iso="$1"
    local out epoch fname listing line datestr

    NEWEST_EPOCH=0
    NEWEST_SOURCE=""
    NEWEST_PRECISION=""

    if out=$(run_iso9660_parser vob-max "$iso" 2>/dev/null) && [[ -n "$out" ]]; then
        IFS=$'\t' read -r epoch fname <<<"$out"
        if [[ "$epoch" =~ ^[0-9]+$ ]]; then
            NEWEST_EPOCH="$epoch"
            NEWEST_SOURCE="$fname"
            NEWEST_PRECISION="full"
            return 0
        fi
    fi

    if [[ $HAVE_ISOINFO -ne 1 ]]; then
        return 1
    fi

    # Fallback: date-only, from the content-VOB directory listing.
    if ! listing=$(isoinfo -l -i "$iso" 2>/dev/null); then
        return 1
    fi
    while IFS= read -r line; do
        fname=$(grep -oP 'VTS_[0-9]{2}_[1-9][0-9]*\.VOB(?=;[0-9]+)' <<<"$line") || continue
        datestr=$(grep -oP '[A-Za-z]{3}\s+[0-9]{1,2}\s+[0-9]{4}(?=\s+\[)' <<<"$line") || continue
        epoch=$(date -d "$datestr" +%s 2>/dev/null) || continue
        if [[ $epoch -gt $NEWEST_EPOCH ]]; then
            NEWEST_EPOCH=$epoch
            NEWEST_SOURCE="$fname"
            NEWEST_PRECISION="date-only"
        fi
    done < <(grep -P 'VTS_[0-9]{2}_[1-9][0-9]*\.VOB;[0-9]+' <<<"$listing" || true)

    [[ -n "$NEWEST_PRECISION" ]]
}

# ==============================================================================
# Process one ISO: find its newest content-VOB date, apply it to matching
# .mpg files, optionally set the ISO's own mtime too.
# ==============================================================================
process_iso() {
    local iso="$1"
    local dir stem
    local -a matched_files=()

    if [[ ! -f "$iso" ]]; then
        echo "[WARN] Not a file, skipping: $iso"
        FAILED_ISOS+=("$iso")
        return
    fi

    dir="$(dirname -- "$iso")"
    stem="$(basename -- "$iso")"
    stem="${stem%.[Ii][Ss][Oo]}"

    echo "--- ${stem} ---"

    if ! get_disc_timestamp "$iso"; then
        if [[ $HAVE_ISOINFO -eq 1 ]]; then
            echo "  [WARN] No usable content-VOB structure found -- native parse"
            echo "         failed and the isoinfo -l fallback found nothing either"
            echo "         (likely not a valid ISO9660 / DVD-Video image) -- skipping."
        else
            echo "  [WARN] No usable content-VOB structure found -- native parse"
            echo "         failed, and isoinfo (sudo apt install genisoimage) is not"
            echo "         installed to fall back to -- skipping."
        fi
        FAILED_ISOS+=("$iso")
        return
    fi

    if [[ "$NEWEST_PRECISION" == "full" ]]; then
        echo "  Newest content VOB: $(date -d "@${NEWEST_EPOCH}" '+%Y-%m-%d %H:%M:%S') (from ${NEWEST_SOURCE})"
    else
        echo "  Newest VOB date: $(date -d "@${NEWEST_EPOCH}" '+%Y-%m-%d') (from ${NEWEST_SOURCE}; date-only fallback, see header)"
    fi

    # nullglob only drops entries that were actual glob patterns and
    # matched nothing; "${dir}/${stem}.mpg" has no glob metacharacters (it
    # is a literal path once $stem is substituted), so nullglob does NOT
    # drop it just because the file is missing -- it has to be checked
    # explicitly, or a not-yet-extracted disc's ISO would falsely report
    # "touched" a plain-stem .mpg that was never created.
    [[ -f "${dir}/${stem}.mpg" ]] && matched_files+=( "${dir}/${stem}.mpg" )
    shopt -s nullglob
    matched_files+=( "${dir}/${stem}"_*.mpg )
    shopt -u nullglob

    if [[ ${#matched_files[@]} -eq 0 ]]; then
        echo "  [INFO] No matching .mpg file(s) found -- nothing to touch."
    else
        local f
        for f in "${matched_files[@]}"; do
            if [[ $DRY_RUN -eq 1 ]]; then
                echo "  [DRY-RUN] Would touch: $(basename "$f")"
            else
                touch -d "@${NEWEST_EPOCH}" "$f"
                echo "  [OK] Touched: $(basename "$f")"
            fi
            TOUCHED_COUNT=$((TOUCHED_COUNT + 1))
        done
    fi

    if [[ $SET_ISO_MTIME -eq 1 ]]; then
        set_iso_creation_mtime "$iso"
    fi
}

for iso in "${ISOS[@]}"; do
    process_iso "$iso"
done

echo ""
echo "========================================="
echo "  dvd_fix_mpg_mtime.sh version: $SCRIPT_VERSION"
echo "  ISOs processed : ${#ISOS[@]}"
echo "  .mpg files touched: $TOUCHED_COUNT$( [[ $DRY_RUN -eq 1 ]] && echo ' (dry-run -- nothing actually changed)' )"
if [[ ${#FAILED_ISOS[@]} -gt 0 ]]; then
    echo "  Skipped (no usable VOB data): ${#FAILED_ISOS[@]}"
    for f in "${FAILED_ISOS[@]}"; do
        echo "    - $(basename "$f")"
    done
fi
echo "========================================="
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
