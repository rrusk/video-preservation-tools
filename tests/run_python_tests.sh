#!/usr/bin/env bash
# Run the Python tests in tests/python, one test file at a time.
# Version: 1.0.0
#
# A test file whose tests all passed is recorded with what it depended on:
# every repository file it opened -- the tools it imports or runs, the test
# file itself -- the Python interpreter, and the installed Python packages the
# tests can load. A file whose record still matches is not run again. See
# tests/lib/pass_records.sh.
#
# Each file runs in its own pytest process. Inside one process a module that
# an earlier file imported is not opened again, so a later file that relies
# on it would be recorded without it.
#
# pytest runs each file through a symlink in a scratch folder, from a scratch
# working directory. In place, pytest would list every folder from the root
# down to the file to collect it, and python3 -m, or any python3 - or -c a
# tested tool runs, would put the working directory on the import path; every
# file would then depend on the listings of the root, tests/ and tests/python/,
# and a new script in any of them would rerun them all. A folder listing in a
# record is therefore one the test or a tool it ran made. pytest reads no
# conftest.py or configuration from the repository, so the runner refuses to
# run while one exists.
#
# Usage: tests/run_python_tests.sh [-v|--verbose] [--only PATTERN] [--exclude PATTERN]
#                                  [--rerun-python] [--require-deps]
#   -v, --verbose   Name every test rather than printing a dot for each.
#   --only PATTERN  Run only test files whose path contains PATTERN.
#   --exclude PATTERN
#                   Leave out test files whose path contains PATTERN, and name
#                   them. --only P and --exclude P together cover every file
#                   once, which is how CI runs the suite as parallel jobs.
#   --rerun-python  Run every test file, including those unchanged since they
#                   last passed.
#   --require-deps  Fail when pytest is missing or a test is skipped, rather
#                   than skipping. pytest exits 0 on skips, so without this a
#                   machine missing an optional module passes having omitted
#                   those tests. Use for a release check.
#   -V, --version   Print version and exit.

{
main() {
set -uo pipefail

VERSION="1.0.0"
VERBOSE=false
ONLY=""
EXCLUDE=""
RERUN=false
REQUIRE_DEPS=false

while (($#)); do
    case $1 in
        -v|--verbose) VERBOSE=true; shift ;;
        --only) [[ $# -ge 2 ]] || { echo "[ERROR] --only requires a pattern" >&2; exit 2; }
                ONLY=$2; shift 2 ;;
        --exclude) [[ $# -ge 2 ]] || { echo "[ERROR] --exclude requires a pattern" >&2; exit 2; }
                EXCLUDE=$2; shift 2 ;;
        --rerun-python) RERUN=true; shift ;;
        --require-deps) REQUIRE_DEPS=true; shift ;;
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

if ! python3 -c 'import pytest' 2>/dev/null; then
    if $REQUIRE_DEPS; then
        printf '[ERROR] pytest is not installed; make the test environment with tests/setup_env.sh.\n' >&2
        exit 1
    fi
    printf 'pytest is not installed; the Python tests were skipped. Make the test environment with tests/setup_env.sh.\n'
    exit 0
fi

mapfile -t FILES < <(find tests/python -maxdepth 1 -name 'test_*.py' | LC_ALL=C sort \
    | { [[ -n $ONLY ]] && grep -F -- "$ONLY" || cat; })
if [[ -n $ONLY && ${#FILES[@]} -eq 0 ]]; then
    echo "[ERROR] --only '$ONLY' matched no test files." >&2
    exit 2
fi
LEFT_OUT=()
if [[ -n $EXCLUDE && ${#FILES[@]} -gt 0 ]]; then
    mapfile -t LEFT_OUT < <(printf '%s\n' "${FILES[@]}" | grep -F -- "$EXCLUDE")
    mapfile -t FILES < <(printf '%s\n' "${FILES[@]}" | grep -vF -- "$EXCLUDE")
    if ((${#FILES[@]} == 0)); then
        echo "[ERROR] --exclude '$EXCLUDE' left no test files to run." >&2
        exit 2
    fi
fi
if ((${#LEFT_OUT[@]})); then
    printf 'Left out by --exclude %s: %s\n\n' "$EXCLUDE" "${LEFT_OUT[*]#tests/python/}"
fi

# pytest would not read these from the scratch folder the files run from.
unread=()
for dir in . tests tests/python; do
    [[ -e $dir/conftest.py ]] && unread+=("$dir/conftest.py")
    [[ -e $dir/pytest.ini ]] && unread+=("$dir/pytest.ini")
    for config in pyproject.toml tox.ini setup.cfg; do
        grep -qsE '^\[(pytest|tool:pytest|tool\.pytest\.ini_options)\]' "$dir/$config" \
            && unread+=("$dir/$config")
    done
done
if ((${#unread[@]})); then
    printf '[ERROR] pytest runs each file from a scratch folder here and would not read %s.\n' \
        "${unread[*]#./}" >&2
    printf '        Put those settings in the tests themselves, or in this runner.\n' >&2
    exit 1
fi

TMPROOT=$(mktemp -d) || { echo "[ERROR] no temporary directory" >&2; exit 1; }
# Each test file is linked at its own relative path, so pytest names its tests
# as it would in place; -c pins an empty configuration, and importlib mode
# leaves tests/python off the import path.
STAGE=$TMPROOT/stage
mkdir -p -- "$STAGE/tests/python" "$TMPROOT/pytest" "$TMPROOT/work" \
    || { echo "[ERROR] no scratch folder" >&2; exit 1; }
for f in "${FILES[@]}"; do ln -s -- "$ROOT/$f" "$STAGE/$f"; done
printf '[pytest]\n' >"$TMPROOT/pytest/pytest.ini"
printf 'import sys\n\nimport pytest\n\nsys.exit(pytest.main(sys.argv[1:]))\n' >"$TMPROOT/pytest/run_pytest.py"
# shellcheck source=tests/lib/pass_records.sh
source "$ROOT/tests/lib/pass_records.sh"
trap 'pr_stop; rm -rf "$TMPROOT"' EXIT
pr_start python-passes.tsv "$ROOT" "$TMPROOT/marks"

# Every file shares these inputs. The Python environment (pr_python_lines)
# catches an upgraded numpy or pytest, which no file under the repository
# would show.
python_env=$(pr_python_lines)
# And the machinery that runs and records them: a changed runner, record
# keeper or file watcher could pass what it no longer tests.
runner=$(cat "${BASH_SOURCE[0]}" "$ROOT/tests/lib/pass_records.sh" "$ROOT/tests/watch_file_access.py" \
    | sha256sum | cut -c1-64)
fixed=$(printf '%s\nrunner\ttests\t%s\n%s' "$python_env" "$runner" "$(pr_tool_lines python3)")

# -q prints a dot per test and a percentage per line; every failure is
# reported in full, and -rs gives the reason for every skip. -u keeps the dots
# from waiting in a pipe buffer. The cache provider is off: no run reads its
# cache.
pytest_args=(-q --no-header -rs -p no:cacheprovider)
$VERBOSE && pytest_args=(-v --no-header -rs -p no:cacheprovider)
pytest_args+=(-c "$TMPROOT/pytest/pytest.ini" --rootdir "$STAGE" --import-mode=importlib)

failed=0; passed=0; reused=0; tests_passed=0
declare -a FAILURES=()
n=0
for f in "${FILES[@]}"; do
    n=$((n + 1))
    if ! $RERUN && pr_unchanged "$f" "$fixed"; then
        count=$(pr_results "$f" | awk -F '\t' '$1 == "passed" { print $2 }')
        printf '  [%2d/%2d] %-44s unchanged (%s passed before)\n' "$n" "${#FILES[@]}" "${f#tests/python/}" "${count:-?}"
        reused=$((reused + 1)); tests_passed=$((tests_passed + ${count:-0}))
        continue
    fi
    printf '  [%2d/%2d] %s\n' "$n" "${#FILES[@]}" "${f#tests/python/}"
    log="$TMPROOT/log"
    pr_begin
    ( cd "$TMPROOT/work" && python3 -u "$TMPROOT/pytest/run_pytest.py" "${pytest_args[@]}" "$STAGE/$f" ) 2>&1 \
        | tee "$log" | sed -u 's/^/          /'
    rc=${PIPESTATUS[0]}
    opened=$(pr_opened) || opened=''
    count=$(grep -oE '[0-9]+ passed' "$log" | tail -1 | cut -d' ' -f1)
    skipped=$(grep -oE '[0-9]+ skipped' "$log" | tail -1 | cut -d' ' -f1)
    if ((rc != 0)); then
        failed=$((failed + 1)); FAILURES+=("$f -- pytest exited $rc")
        pr_forget "$f"
    elif [[ -n $skipped ]]; then
        # A skip is not a pass of the skipped test, so the file is never
        # recorded and runs again next time.
        pr_forget "$f"
        if $REQUIRE_DEPS; then
            failed=$((failed + 1)); FAILURES+=("$f -- $skipped test(s) skipped on this machine")
        else
            passed=$((passed + 1)); tests_passed=$((tests_passed + ${count:-0}))
        fi
    else
        passed=$((passed + 1)); tests_passed=$((tests_passed + ${count:-0}))
        if [[ -n $opened ]]; then
            mapfile -t paths < <(printf '%s\n' "$f" "$opened" | grep -v '^$' | LC_ALL=C sort -u)
            pr_record "$f" "$fixed" "$(printf 'passed\t%s' "${count:-0}")" "${paths[@]}"
        fi
    fi
done

printf '\nSummary\n  test files passed  %d\n  test files failed  %d\n' "$passed" "$failed"
printf '  unchanged          %d (passed before with these exact inputs; --rerun-python runs them)\n' "$reused"
printf '  tests passed       %d\n' "$tests_passed"
if ((${#LEFT_OUT[@]})); then
    printf '  left out           %d (--exclude %s; run separately)\n' "${#LEFT_OUT[@]}" "$EXCLUDE"
fi
if ((failed)); then
    printf '\n%d failure(s):\n' "$failed"
    printf '  - %s\n' "${FAILURES[@]}"
    if $REQUIRE_DEPS && printf '%s\n' "${FAILURES[@]}" | grep -q 'skipped on this machine'; then
        printf '\nFor a publication check every test must run: install what the\n'
        printf 'skipped tests need, or remove them. Skips are fine during development.\n'
    fi
    exit 1
fi
printf '\nAll Python tests passed.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
