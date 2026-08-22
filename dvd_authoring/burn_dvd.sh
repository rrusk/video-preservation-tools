#!/usr/bin/env bash

{
VERSION="1.0.0"

main() {
set -euo pipefail

# ==============================================================================
# burn_dvd.sh
# Write a DVD-Video ISO to disc at 4x speed.
#
# Usage: ./burn_dvd.sh <isofile>
# ==============================================================================

# ==============================
# ARGUMENT CHECK
# ==============================
usage() {
    cat <<'EOF'
Usage:
  burn_dvd.sh ISO

Description:
  Write a DVD-Video ISO to the first available DVD burner at 4x speed.

Options:
  --device DEVICE  Write to this drive instead of the first one discovered.
                   Discovery is the default; name a device when more than one
                   drive is attached or automatic discovery is unsuitable.
  -h, --help  Show this help and exit.
  -V, --version Show the version and exit.

After burning, use verify_dvd.sh ISO to compare the disc with its source.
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

if [[ "${ISO,,}" != *.iso ]]; then
    echo "[WARNING] File does not have a .iso extension: $ISO"
    read -r -p "Continue anyway? [y/N] " REPLY
    [[ "$REPLY" =~ ^[Yy]$ ]] || exit 1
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

check_dep growisofs "sudo apt install dvd+rw-tools"

# ==============================
# DETECT DVD BURNER
# ==============================
if [[ -n "$DEVICE" ]]; then
    [[ -e "$DEVICE" ]] || { echo "[ERROR] No such device: $DEVICE"; exit 1; }
    echo "→ DVD burner: $DEVICE (from --device)"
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
        echo "[WARNING] Could not confirm a DVD burner via udevadm — falling back to /dev/sr0"
        DEVICE="/dev/sr0"
    else
        echo "[ERROR] No optical drive found."
        exit 1
    fi
fi

echo "→ DVD burner: $DEVICE"
fi

# ==============================
# PRE-FLIGHT SUMMARY
# ==============================
ISO_SIZE=$(du -h "$ISO" | cut -f1)
echo "→ ISO file:   $ISO ($ISO_SIZE)"
echo ""
echo "⚠️  This will permanently write to the disc in $DEVICE."
read -r -p "Insert a blank DVD and press Enter when ready, or Ctrl+C to abort... "

# ==============================
# BURN
# ==============================
echo ""
echo "=== BURNING ==="
echo "→ Running: growisofs -dvd-compat -speed=4 -use-the-force-luke=notray -Z ${DEVICE}=${ISO}"
echo ""

# -use-the-force-luke=notray suppresses the automatic tray eject that growisofs
# performs after finalising the disc. Without it the drive ejects and must be
# manually reloaded before verification, which also leaves the tray exposed.
growisofs -dvd-compat -speed=4 -use-the-force-luke=notray -Z "${DEVICE}=${ISO}"

echo ""
echo "=== BURN COMPLETE ==="
echo ""
echo "Disc has been finalised. The tray was not ejected."
echo "Verify the burn whenever you are ready with:"
echo "  ./verify_dvd.sh \"$ISO\""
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
