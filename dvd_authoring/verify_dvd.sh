#!/usr/bin/env bash

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# verify_dvd.sh
# Verify a burned DVD disc matches its source ISO using MD5 checksum.
#
# Usage: ./verify_dvd.sh <isofile>
#
# Run this after burn_dvd.sh.
# ==============================================================================

# ==============================
# ARGUMENT CHECK
# ==============================
usage() {
    cat <<'EOF'
Usage:
  verify_dvd.sh ISO

Description:
  Compare a source ISO with the DVD currently in the first available drive.

Options:
  --device DEVICE  Read this drive instead of the first one discovered.
                   Discovery is the default; name a device when more than one
                   drive is attached or automatic discovery is unsuitable.
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.
EOF
}

DEVICE=""
ISO=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        --device) [[ $# -ge 2 && -n $2 && $2 != -* ]] \
                      || { printf '[ERROR] --device requires a path\n' >&2; exit 2; }
                  DEVICE="$2"; shift 2 ;;
        --device=*) DEVICE="${1#*=}"
                    [[ -n $DEVICE ]] \
                        || { printf '[ERROR] --device requires a path\n' >&2; exit 2; }
                    shift ;;
        -*) printf '[ERROR] Unknown option: %s\n' "$1" >&2
            printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
            exit 2 ;;
        *)  [[ -z "$ISO" ]] || { usage >&2; exit 2; }
            ISO="$1"; shift ;;
    esac
done
[[ -n "$ISO" ]] || { usage >&2; exit 2; }

if [[ ! -f "$ISO" ]]; then
    echo "[ERROR] File not found: $ISO"
    exit 1
fi

# ==============================
# DEPENDENCY CHECK
# ==============================
check_dep() {
    if ! command -v "$1" &>/dev/null; then
        echo "[ERROR] Required tool not found: $1"
        echo "        Install with: $2"
        exit 1
    fi
}

check_dep isosize "sudo apt install util-linux"
check_dep md5sum  "sudo apt install coreutils"
check_dep dd      "sudo apt install coreutils"
check_dep eject   "sudo apt install eject"

# ==============================
# DETECT DVD DRIVE
# ==============================
if [[ -n "$DEVICE" ]]; then
    [[ -e "$DEVICE" ]] || { echo "[ERROR] No such device: $DEVICE"; exit 1; }
    echo "→ DVD drive:  $DEVICE (from --device)"
else
for DEV in /dev/sr*; do
    if [[ ! -e "$DEV" ]]; then
        continue
    fi
    if udevadm info --query=property --name="$DEV" 2>/dev/null | grep -q "ID_CDROM_DVD=1"; then
        DEVICE="$DEV"
        break
    fi
done

if [[ -z "$DEVICE" ]]; then
    if [[ -e /dev/sr0 ]]; then
        echo "[WARNING] Could not confirm a DVD drive via udevadm — falling back to /dev/sr0"
        DEVICE="/dev/sr0"
    else
        echo "[ERROR] No optical drive found."
        exit 1
    fi
fi

echo "→ DVD drive:  $DEVICE"
fi
echo "→ ISO file:   $ISO"
echo ""

# ==============================
# USER PROMPT: EJECT / RELOAD
# ==============================
echo "Before verification, the disc should be freshly loaded."
read -r -p "Eject and reload the DVD now? [Y/n] " REPLY
REPLY=${REPLY:-Y}

if [[ "$REPLY" =~ ^[Yy]$ ]]; then
    echo "→ Ejecting tray..."
    eject "$DEVICE" || true
    echo "→ Please reinsert/close the tray, then press Enter to continue..."
    read -r
else
    echo "→ Skipping eject/reload at user request."
fi

# ==============================
# WAIT FOR MEDIUM
# ==============================
# Poll until the drive reports a readable medium, with a timeout.
echo ""
echo "→ Waiting for disc to be ready..."
MAX_WAIT=60
WAITED=0
until isosize "$DEVICE" &>/dev/null; do
    if (( WAITED >= MAX_WAIT )); then
        echo "[ERROR] Drive not ready after ${MAX_WAIT}s. Is the disc inserted and finalised?"
        exit 1
    fi
    sleep 2
    WAITED=$(( WAITED + 2 ))
done
echo "→ Disc is ready."
echo ""

# ==============================
# VERIFY
# ==============================
echo "=== VERIFYING ==="
echo "→ Computing MD5 of source ISO..."
ISO_MD5=$(md5sum "$ISO" | awk '{print $1}')
echo "   Source:  $ISO_MD5"

echo "→ Reading back from disc (this may take a few minutes)..."
SECTOR_COUNT=$(isosize -d 2048 "$DEVICE")
DISC_MD5=$(dd if="$DEVICE" bs=2048 count="$SECTOR_COUNT" status=progress 2>/dev/null | md5sum | awk '{print $1}')
echo "   Disc:    $DISC_MD5"

echo ""
if [[ "$ISO_MD5" == "$DISC_MD5" ]]; then
    echo "✅ Verification PASSED — disc matches ISO exactly."
else
    echo "❌ Verification FAILED — disc does not match ISO."
    echo "   The burn may be corrupt. Try a different disc or check the drive."
    exit 1
fi

echo ""
echo "=== DONE ==="
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
