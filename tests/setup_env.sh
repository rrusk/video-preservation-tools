#!/usr/bin/env bash
# setup_env.sh: make or update the test environment, .venv at the repository
# root.
#
# .venv sees python3's own packages, so the tests use the numpy, OpenCV and
# Pillow the tools use (Ubuntu's, README.md). pip adds the test tools in
# requirements-dev.txt and updates them and itself to the latest versions.
# Then it downloads the Chromium the browser tests use and checks the result.
# The test runners use .venv by themselves (tests/lib/python_env.sh).

{
VERSION="1.0.0"

usage() {
    cat <<'EOF'
Usage: tests/setup_env.sh

Description:
  Makes the test environment, .venv at the repository root, or updates it.
  .venv sees python3's own packages, so the tests use the numpy, OpenCV and
  Pillow the tools use: on Ubuntu, python3-numpy, python3-opencv and
  python3-pil. pip adds the test tools in requirements-dev.txt and brings them
  and itself to their latest versions. It also downloads Playwright's
  Chromium to ~/.cache/ms-playwright for the browser tests, lists the
  versions and checks that Chromium starts. Run it again to update.

  When python3 belongs to an active environment, it uses the Python that
  environment was made from. When .venv was made by a Python that is gone, is
  another version or is another installation, or cannot see python3's own
  packages, it asks before making it again.

Options:
  -h, --help     show this help and exit
  -V, --version  show the version and exit

Dependencies:
  python3 3.10 or later with its venv module, numpy, OpenCV and Pillow (on
  Ubuntu: sudo apt install python3-venv python3-numpy python3-opencv
  python3-pil), and internet access
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$1" >&2
    printf "Try 'setup_env.sh --help' for more information.\n" >&2
    exit 2
}

error() {
    printf '[ERROR] %s\n' "$1" >&2
}

# Prints the Python that python3 is or, when python3 belongs to an active
# environment, the Python that environment was made from. .venv is made from
# it and sees its packages, whatever environment is active.
base_python() {
    python3 -c '
import os, sys
if sys.prefix == sys.base_prefix:
    print(sys.executable)
else:
    print(os.path.join(sys.base_prefix, "bin", "python%d.%d" % sys.version_info[:2]))
' 2>/dev/null
}

# Prints the installation the Python at $1 belongs to (its base prefix, the
# same for an environment made from it), or fails.
python_installation() {
    "$1" -c 'import os, sys; print(os.path.realpath(sys.base_prefix))' 2>/dev/null
}

# Prints the major.minor version of the Python at $1, or fails.
python_version() {
    "$1" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null
}

# Prints, one per line, the Ubuntu package for each of the tools' modules that
# the Python at $1 does not find, or fails.
missing_tool_packages() {
    "$1" -c '
import importlib.util, sys
for pair in sys.argv[1:]:
    module, package = pair.split("=")
    if importlib.util.find_spec(module) is None:
        print(package)
' numpy=python3-numpy cv2=python3-opencv PIL=python3-pil 2>/dev/null
}

ask_yes_no() {
    local answer
    while true; do
        printf '%s [y/n] ' "$1"
        if ! IFS= read -r answer; then
            printf '\n'
            return 1
        fi
        case $answer in
            y) return 0 ;;
            n) return 1 ;;
        esac
        printf 'Please answer y or n.\n'
    done
}

is_environment() {
    [[ -d $1 && ! -L $1 && -f $1/pyvenv.cfg ]]
}

sees_own_packages() {
    grep -qxE 'include-system-site-packages *= *true' -- "$1/pyvenv.cfg"
}

main() {
    set -euo pipefail
    while (($#)); do
        case $1 in
            -h | --help)
                usage
                return 0
                ;;
            -V | --version)
                printf 'setup_env.sh %s\n' "$VERSION"
                return 0
                ;;
            -*) usage_error "Unknown option: $1" ;;
            *) usage_error "Unexpected argument: $1" ;;
        esac
    done

    local root venv base want have reason missing installation made_from
    root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
    venv=$root/.venv

    if ! command -v python3 >/dev/null 2>&1; then
        error "python3 is not installed."
        return 1
    fi
    if ! base=$(base_python); then
        error "python3 did not run."
        return 1
    fi
    if [[ ! -x $base ]]; then
        error "python3 belongs to an environment made from $base, which is gone."
        return 1
    fi
    if [[ $base != "$(command -v python3)" ]]; then
        printf '[INFO] python3 belongs to an active environment; using the Python it was made from, %s\n' "$base"
    fi
    if ! want=$(python_version "$base") || ! installation=$(python_installation "$base"); then
        error "$base did not run."
        return 1
    fi
    if ((${want%%.*} < 3 || (${want%%.*} == 3 && ${want#*.} < 10))); then
        error "python3 is $want; the tests need Python 3.10 or later."
        return 1
    fi
    if ! missing=$(missing_tool_packages "$base"); then
        error "python3 could not look for numpy, OpenCV and Pillow."
        return 1
    fi
    if [[ -n $missing ]]; then
        error "python3 lacks packages the tools use, which the tests use too. On Ubuntu: sudo apt install ${missing//$'\n'/ }"
        return 1
    fi

    if [[ -L $venv ]]; then
        error "$venv is a link, which setup_env.sh never makes; it was left alone."
        return 1
    fi
    if [[ -e $venv ]] && ! is_environment "$venv"; then
        error "$venv is not a Python environment (it has no pyvenv.cfg); it was left alone."
        return 1
    fi
    if [[ -e $venv ]]; then
        have=$(python_version "$venv/bin/python") || have=''
        reason=''
        if [[ -z $have ]]; then
            reason="the Python that made it no longer runs"
        elif [[ $have != "$want" ]]; then
            reason="it was made by Python $have, and python3 is now $want"
        elif ! made_from=$(python_installation "$venv/bin/python") || [[ $made_from != "$installation" ]]; then
            reason="it was made from the Python in ${made_from:-an unknown place}, and python3 is the one in $installation"
        elif ! sees_own_packages "$venv"; then
            reason="it cannot see python3's own packages, which the tools use"
        fi
        if [[ -n $reason ]]; then
            printf '[INFO] .venv has to be made again: %s.\n' "$reason"
            if [[ ! -t 0 ]]; then
                error "Run setup_env.sh in a terminal, where it can ask before removing .venv."
                return 1
            fi
            if ! ask_yes_no "Remove .venv and make it again with Python $want?"; then
                printf 'Verdict: nothing was changed; .venv is as it was.\n'
                return 1
            fi
            # Look again: the question may have waited a long time.
            if ! is_environment "$venv"; then
                error "$venv changed while the question waited; nothing was removed."
                return 1
            fi
            rm -rf -- "$venv"
            printf '[INFO] Removed .venv.\n'
        fi
    fi

    if [[ ! -e $venv ]]; then
        printf '[INFO] Making .venv with Python %s\n' "$want"
        if ! "$base" -m venv --system-site-packages -- "$venv"; then
            error "python3 could not make .venv. On Ubuntu, install its venv module: sudo apt install python3-venv"
            return 1
        fi
    fi

    printf '\n=== Updating pip ===\n'
    if ! "$venv/bin/python" -m pip install --disable-pip-version-check --upgrade pip; then
        error "pip could not update itself; see its messages above."
        return 1
    fi

    printf '\n=== Installing or updating requirements-dev.txt ===\n'
    if ! "$venv/bin/python" -m pip install --disable-pip-version-check --upgrade \
        --upgrade-strategy eager -r "$root/requirements-dev.txt"; then
        error "pip could not install requirements-dev.txt; see its messages above."
        return 1
    fi

    printf '\n=== Downloading Chromium for the browser tests ===\n'
    if ! "$venv/bin/python" -m playwright install chromium; then
        error "Playwright could not download Chromium; see its messages above."
        return 1
    fi

    printf '\n=== Checking the environment ===\n'
    if ! "$venv/bin/python" - "$root/requirements-dev.txt" <<'EOF'; then
import importlib
import os
import re
import sys
from importlib import metadata

from playwright.sync_api import sync_playwright

venv = os.path.realpath(sys.prefix) + os.sep
for module in ("numpy", "cv2", "PIL"):
    loaded = importlib.import_module(module)
    path = os.path.realpath(loaded.__file__)
    where = os.path.dirname(path)
    if os.path.basename(path).startswith("__init__."):  # a package, not a single file
        where = os.path.dirname(where)
    if (where + os.sep).startswith(venv):
        sys.exit(f"[ERROR] {module} is installed in .venv, where it hides the copy the tools "
                 "use. Remove .venv and run setup_env.sh again.")
    print(f"[OK]   {module} {loaded.__version__}, the tools' own, from {where}")
with open(sys.argv[1], encoding="utf-8") as requirements:
    for line in requirements:
        name = re.match(r"\s*([A-Za-z0-9][A-Za-z0-9._-]*)", line.split("#", 1)[0])
        if name:
            print(f"[OK]   {name.group(1)} {metadata.version(name.group(1))}")
with sync_playwright() as p:
    browser = p.chromium.launch(headless=True)
    browser.new_page().goto("about:blank")
    print(f"[OK]   chromium {browser.version} starts")
    browser.close()
EOF
        error "The environment check failed; see the messages above."
        return 1
    fi

    printf '\nVerdict: .venv is ready, with Python %s and the versions above.\n' "$want"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
