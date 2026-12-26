#!/usr/bin/env bash
# Measure test coverage for the Python tools, and for the shell tools when a
# shell coverage tool is available.
# Version: 1.0.0
#
# Python coverage uses coverage.py, which instruments imported modules. Shell
# coverage needs kcov: bash has no built-in instrumentation, and kcov works by
# reading the DEBUG trap, so it reports line coverage without modifying the
# scripts. Neither is required -- each is reported as unavailable and skipped.
#
# Usage: tests/run_coverage.sh [--html] [--fail-under N]
#   --html          Also write an HTML report under tests/coverage-html/.
#   --fail-under N  Exit non-zero if Python line coverage is below N percent.
#   -h, --help      Show this help and exit.
#   -V, --version   Show the version and exit.

{
main() {
set -uo pipefail

VERSION="1.0.0"
HTML=false
FAIL_UNDER=""

while (($#)); do
    case $1 in
        --html) HTML=true; shift ;;
        --fail-under) (($# >= 2)) || { echo "[ERROR] --fail-under requires a number" >&2; exit 2; }
                      FAIL_UNDER=$2; shift 2 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) awk 'NR<3{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) printf '[ERROR] Unknown option: %s\n' "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2 ;;
    esac
done

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1
# The test environment from tests/setup_env.sh, when there is one.
# shellcheck source=tests/lib/python_env.sh
source "$ROOT/tests/lib/python_env.sh"
use_repo_venv "$ROOT"
status=0

# ---------------------------------------------------------------- python
printf '=== Python coverage ===\n'
missing=()
command -v python3 >/dev/null 2>&1 || missing+=(python3)
python3 -c 'import coverage' 2>/dev/null || missing+=("coverage.py")
python3 -c 'import pytest' 2>/dev/null || missing+=("pytest")

if ((${#missing[@]})); then
    printf '  Skipped: not installed: %s\n' "${missing[*]}"
    printf '  Make the test environment with tests/setup_env.sh, then add these to it:\n      .venv/bin/python -m pip install coverage pytest-cov\n'
else
    # --cov targets the tool directories, not tests/, so the figure describes
    # the tools rather than the test code measuring them.
    cov_args=(--cov=. --cov-report=term-missing:skip-covered)
    $HTML && cov_args+=(--cov-report="html:tests/coverage-html")
    [[ -n $FAIL_UNDER ]] && cov_args+=(--cov-fail-under="$FAIL_UNDER")
    python3 -m pytest tests/python -q \
        --cov-config=tests/.coveragerc "${cov_args[@]}" || status=1
fi

# ---------------------------------------------------------------- shell
printf '\n=== Shell coverage ===\n'
if command -v kcov >/dev/null 2>&1; then
    out="$ROOT/tests/coverage-shell"
    rm -rf "$out"; mkdir -p "$out"
    # kcov instruments through the DEBUG trap, which fires once per executed
    # line, so the functional suite runs many times slower under it than on its
    # own. Say so first, and let the suite write straight to the terminal
    # instead of discarding its output: a silent multi-minute run is
    # indistinguishable from a hang.
    # kcov instruments bash by enabling xtrace and pointing BASH_XTRACEFD at a
    # descriptor of its own. Scripts that the suite invokes as children inherit
    # the setting but not the descriptor, so fragments of their trace output
    # land on stderr and interleave with this report. It is kcov noise, not a
    # failure in the tools; the suite's own pass/fail lines remain accurate.
    printf '  Running the functional suite under kcov. Stray xtrace fragments\n'
    printf '  interleaved below are a kcov artifact, not test output.\n\n'
    # The suite must be named directly here. Wrapping it in "bash -c" makes
    # kcov trace the wrapper instead, and the report comes back empty.
    kcov --include-path="$ROOT" --exclude-path="$ROOT/tests,$ROOT/.git" \
        "$out" ./tests/run_functional_tests.sh --rerun-functional || status=1
    printf '\n'
    if [[ -f $out/index.html ]]; then
        printf '  Report: %s/index.html\n' "$out"
    else
        printf '  kcov produced no report\n'; status=1
    fi
else
    printf '  Skipped: kcov is not installed.\n'
    printf '  kcov gives line coverage for Bash without modifying the scripts.\n'
    printf '  Install with: sudo apt install kcov\n'
    printf '  Then rerun; a report appears under tests/coverage-shell/.\n'
fi

exit "$status"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
