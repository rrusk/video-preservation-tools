#!/usr/bin/env bash
# Conformance tests for the video preservation tools.
# Version: 1.0.0
#
# These are interface and hygiene tests. They check that every script obeys the
# contract in docs/SCRIPT_CONVENTIONS.md and that nothing unpublishable has
# crept in. They deliberately do NOT test media processing: that needs real
# captures, a GPU, and hours of runtime, and belongs in a separate suite.
#
# Every check runs against a real invocation, so a script that does work before
# parsing its arguments -- printing a banner, checking dependencies, prompting
# -- is caught here rather than by a user.
#
# A script whose checks all passed is recorded with what they depended on:
# its own content and mode, every repository file it opened while being
# checked (a sourced library, say), this suite's code, and the tools used. A
# script whose record still matches is not checked again; its recorded results
# are reported instead. See tests/lib/pass_records.sh.
#
# Usage: tests/run_tests.sh [-v|--verbose] [--only PATTERN] [--rerun-conformance]
#   --rerun-conformance  Check every script again, including those unchanged
#                        since they last passed.
#   -V, --version        Print version and exit.

{
main() {
set -uo pipefail

VERSION="1.0.0"
VERBOSE=false
ONLY=""
RERUN=false

while (($#)); do
    case $1 in
        -v|--verbose) VERBOSE=true; shift ;;
        --rerun-conformance) RERUN=true; shift ;;
        --only) [[ $# -ge 2 ]] || { echo "[ERROR] --only requires a pattern" >&2; exit 2; }
                ONLY=$2; shift 2 ;;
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

PASS=0; FAIL=0; SKIP=0
declare -a FAILURES=()

# Most checks here run once per file, so listing all 500-odd of them would bury
# the result. Instead each check is tallied under a label and the section
# reports one line per label: how many files passed it, and how many were
# skipped and why. A run therefore states what was tested rather than only how
# many assertions happened to succeed.
declare -a GROUP_ORDER=()
declare -A GROUP_OK=() GROUP_SKIP=() GROUP_WHY=()

group() {  # group <label> -- register first use so output keeps source order
    # Tested with ${...+x} rather than [[ -v arr[$k] ]]: inside [[ ]] bash
    # parses "<" and ">" in the subscript as operators, so a label containing
    # them never matches and every call registers a fresh group.
    [[ -n ${GROUP_OK[$1]+x} ]] && return 0
    GROUP_ORDER+=("$1"); GROUP_OK[$1]=0; GROUP_SKIP[$1]=0; GROUP_WHY[$1]=""
}

# While a script is being checked, what it passed and skipped is collected
# so that its record can report the same results without checking it again.
# Each is numbered: records are kept sorted, and the tallies list checks in
# the order they first ran.
CAPTURE=false
CAPTURED=''
CAPTURE_N=0
capture() {  # capture <label> <outcome>
    CAPTURE_N=$((CAPTURE_N + 1))
    CAPTURED+=$(printf '%02d %s\t%s' "$CAPTURE_N" "$1" "$2")$'\n'
}
pass() {  # pass <label> [subject]
    PASS=$((PASS+1)); group "$1"; GROUP_OK[$1]=$(( ${GROUP_OK[$1]} + 1 ))
    $CAPTURE && capture "$1" pass
    $VERBOSE && printf '  [pass] %s%s\n' "$1" "${2:+: $2}"
    return 0
}

skip() {  # skip <label> <reason> [subject]
    SKIP=$((SKIP+1)); group "$1"; GROUP_SKIP[$1]=$(( ${GROUP_SKIP[$1]} + 1 ))
    $CAPTURE && capture "$1" "skip:$2"
    # Reasons repeat across files; keep one of each so the line stays short.
    [[ ${GROUP_WHY[$1]} != *"$2"* ]] && \
        GROUP_WHY[$1]="${GROUP_WHY[$1]}${GROUP_WHY[$1]:+, }$2"
    $VERBOSE && printf '  [skip] %s%s (%s)\n' "$1" "${3:+: $3}" "$2"
    return 0
}

fail() {  # fail <label> <detail>
    FAIL=$((FAIL+1)); group "$1"; FAILURES+=("$1 -- $2")
    # A failure inside a progress line starts on its own line.
    ((PROGRESS_COL)) && { printf '\n'; PROGRESS_COL=0; }
    printf '  [FAIL] %s -- %s\n' "$1" "$2"
    return 0
}

# Print the tally for the section just finished, then start the next one.
flush_groups() {
    local label ok sk
    for label in "${GROUP_ORDER[@]}"; do
        ok=${GROUP_OK[$label]}; sk=${GROUP_SKIP[$label]}
        if ((sk)); then
            printf '  %-44s %3d ok, %d skipped (%s)\n' "$label" "$ok" "$sk" "${GROUP_WHY[$label]}"
        elif ((ok + sk == 1)); then
            # A whole-repository check runs once; "1 ok" would read oddly.
            printf '  %-44s  ok\n' "$label"
        else
            printf '  %-44s %3d ok\n' "$label" "$ok"
        fi
    done
    GROUP_ORDER=(); GROUP_OK=(); GROUP_SKIP=(); GROUP_WHY=()
}

section() { flush_groups; printf '\n%s\n' "$1"; }

# A per-file loop can run for half a minute, and its tallies print only once
# it ends. A dot per file, with a count at the end of each line, shows it
# moving; plain lines rather than an in-place counter, so a log captured
# through tee stays readable. -v already prints every check, so it gets none.
PROGRESS_N=0; PROGRESS_TOTAL=0; PROGRESS_COL=0
progress_start() { PROGRESS_N=0; PROGRESS_TOTAL=$1; PROGRESS_COL=0; }
progress_tick() {
    $VERBOSE && return 0
    PROGRESS_N=$((PROGRESS_N + 1))
    ((PROGRESS_COL)) || printf '  '
    printf '.'; PROGRESS_COL=$((PROGRESS_COL + 1))
    if ((PROGRESS_COL == 50 || PROGRESS_N == PROGRESS_TOTAL)); then
        printf '%*s [%*d/%d]\n' $((50 - PROGRESS_COL)) '' \
            ${#PROGRESS_TOTAL} "$PROGRESS_N" "$PROGRESS_TOTAL"
        PROGRESS_COL=0
    fi
    return 0
}

# Tracked files only: an untracked scratch file is not part of the release.
# git ls-files reads the index, so a file deleted but not yet staged still
# appears there; test what is actually on disk and report the rest separately.
tracked() {
    git ls-files ${1:+"$1"} \
        | { [[ -n $ONLY ]] && grep -- "$ONLY" || cat; } \
        | while IFS= read -r f; do [[ -f $f ]] && printf '%s\n' "$f"; done
}
mapfile -t SHELL_SCRIPTS < <(tracked '*.sh')
mapfile -t PY_SCRIPTS    < <(tracked '*.py')
mapfile -t TEXT_FILES    < <(tracked)
mapfile -t GONE          < <(git ls-files --deleted)

# A pattern that matches nothing must not look like a clean run: a mistyped
# --only would otherwise report success having checked nothing at all.
if [[ -n $ONLY && ${#TEXT_FILES[@]} -eq 0 ]]; then
    echo "[ERROR] --only '$ONLY' matched no tracked files." >&2
    exit 2
fi

# Running a script with --help executes it. Cap the runtime so a script that
# waits for input fails the test instead of hanging the suite, and close stdin
# so an interactive read gets EOF immediately.
run() { timeout 10 bash "$@" </dev/null 2>&1; }

# ---------------------------------------------------------------- repository
section "Repository"

[[ -f LICENSE ]] && pass "LICENSE present" \
                 || fail "LICENSE present" "missing, and it is required before publishing"

# Informational rather than a failure: work in progress is normal, but before
# publishing every intended file should be tracked.
if ((${#GONE[@]})); then
    printf '  [note] tracked but deleted, staged removal pending: %s\n' "${GONE[*]}"
fi

untracked=$(git ls-files --others --exclude-standard)
if [[ -n $untracked ]]; then
    printf '  [note] untracked (not yet part of the repository): %s\n' "$(tr '\n' ' ' <<<"$untracked")"
else
    pass "no untracked files"
fi

# ---------------------------------------------------------------- hygiene
section "File hygiene (${#TEXT_FILES[@]} tracked files)"

bad_ws=(); bad_crlf=(); bad_nl=()
for f in "${TEXT_FILES[@]}"; do
    grep -Iq . "$f" 2>/dev/null || continue          # skip binaries
    grep -qP '[ \t]+$' "$f" 2>/dev/null && bad_ws+=("$f")
    grep -qP '\r$'    "$f" 2>/dev/null && bad_crlf+=("$f")
    [[ -s $f && $(tail -c1 "$f" | od -An -c | tr -d ' \n') != '\n' ]] && bad_nl+=("$f")
done
((${#bad_ws[@]}))   && fail "no trailing whitespace"      "${bad_ws[*]}"   || pass "no trailing whitespace"
((${#bad_crlf[@]})) && fail "no CRLF line endings"        "${bad_crlf[*]}" || pass "no CRLF line endings"
((${#bad_nl[@]}))   && fail "every file ends in a newline" "${bad_nl[*]}"  || pass "every file ends in a newline"

# ---------------------------------------------------------------- documentation
# Every relative link and anchor must lead to something the repository
# publishes; tests/check_doc_links.py says how each target is resolved. It
# runs every time: a record keyed on these files would miss a target that was
# renamed or newly ignored.
mapfile -t MD_FILES < <(tracked '*.md')
section "Documentation links (${#MD_FILES[@]} Markdown files)"

if ((${#MD_FILES[@]} == 0)); then
    skip "links and anchors resolve" "no Markdown files match --only"
elif links_out=$(python3 tests/check_doc_links.py -- "${MD_FILES[@]}" 2>&1); then
    pass "links and anchors resolve"
    printf '  %s\n' "$(tail -n1 <<<"$links_out")"
else
    fail "links and anchors resolve" "$(tail -n1 <<<"$links_out")"
    sed '$d; s/^/    /' <<<"$links_out"
fi

# ---------------------------------------------------------------- shell
section "Shell scripts (${#SHELL_SCRIPTS[@]})"

have_shellcheck=false
command -v shellcheck >/dev/null 2>&1 && have_shellcheck=true


# shellcheck source=tests/lib/pass_records.sh
source "$ROOT/tests/lib/pass_records.sh"
MARKS_DIR=$(mktemp -d) || { echo "[ERROR] no temporary directory" >&2; exit 1; }
trap 'pr_stop; rm -rf "$MARKS_DIR"' EXIT
pr_start conformance-passes.tsv "$ROOT" "$MARKS_DIR"
suite_hash=$(cat "${BASH_SOURCE[0]}" "$ROOT/tests/lib/pass_records.sh" "$PR_POLICY_FILE" \
    | sha256sum | cut -c1-64)
tool_lines=$(pr_tool_lines bash shellcheck python3 awk grep timeout)
reused=0

progress_start ${#SHELL_SCRIPTS[@]}
for f in "${SHELL_SCRIPTS[@]}"; do
    progress_tick
    fixed=$(printf 'check\trun_tests.sh\t%s\nmode\t%s\t%s\n%s' \
        "$suite_hash" "$f" "$(stat -c %a -- "$f")" "$tool_lines")
    if ! $RERUN && pr_unchanged "$f" "$fixed"; then
        while IFS=$'\t' read -r label outcome; do
            label=${label#* }
            case $outcome in
                pass) pass "$label" "$f" ;;
                skip:*) skip "$label" "${outcome#skip:}" "$f" ;;
            esac
        done < <(pr_results "$f")
        reused=$((reused + 1))
        continue
    fi
    CAPTURE=true; CAPTURED=''; CAPTURE_N=0; fails_before=$FAIL
    pr_begin
    bash -n "$f" 2>/dev/null && pass "parses (bash -n)" "$f" \
                             || fail "parses (bash -n)" "$f: syntax error"

    head -1 "$f" | grep -q '^#!' && pass "has a shebang" "$f" \
                                 || fail "has a shebang" "$f: first line is not #!"
    [[ -x $f ]] && pass "executable" "$f" || fail "executable" "$f: not executable"

    if $have_shellcheck; then
        if out=$(shellcheck -S error "$f" 2>&1) && [[ -z $out ]]; then
            pass "shellcheck (severity error)" "$f"
        else
            fail "shellcheck (severity error)" "$f: $(head -2 <<<"$out" | tr '\n' ' ')"
        fi
    else
        skip "shellcheck (severity error)" "shellcheck not installed" "$f"
    fi

    # A script may legitimately parse no options -- a compatibility shim that
    # forwards to another tool, say. But "no --help anywhere in the file" is
    # also exactly what an unfinished script looks like, so skipping on that
    # alone lets the omission excuse itself: the scripts most likely to be
    # non-compliant are the ones silently exempted. The exemption must
    # therefore be declared, with a line of the form
    #     # conformance: no-option-parsing -- <why>
    # A script with neither --help nor that marker fails rather than skips.
    if grep -q -- '--help' "$f"; then
        parses_options=true; declared_shim=false
    elif grep -qE '^# conformance: no-option-parsing( |$)' "$f"; then
        parses_options=false; declared_shim=true
    else
        parses_options=false; declared_shim=false
    fi

    # --help must print to stdout and exit 0 before any other work.
    if $parses_options; then
        help_out=$(run "$f" --help); rc=$?
        if ((rc == 0)) && [[ -n $help_out ]]; then
            pass "--help exits 0 with output" "$f"
        else
            fail "--help exits 0 with output" \
                 "$f: exited $rc$( ((rc==124)) && echo ' (timed out -- work before parsing?)')"
        fi
    elif $declared_shim; then
        skip "--help exits 0 with output" "declared no-option-parsing" "$f"
    else
        fail "--help exits 0 with output" \
             "$f: no --help, and no '# conformance: no-option-parsing' marker"
    fi

    # SCRIPT_CONVENTIONS.md: "Use exit 2 for command-line errors and print
    # Try 'script --help' for more information." Driving a rejected option is
    # the one way to execute a script's real argument parsing without needing
    # its inputs, its hardware, or any of its dependencies being useful.
    if $parses_options; then
        rej=$(run "$f" --definitely-not-an-option); rrc=$?
        if ((rrc == 2)); then
            pass "unknown option exits 2" "$f"
        else
            fail "unknown option exits 2" "$f: exited $rrc"
        fi
        # A passing hint check used to record nothing at all, so the contract
        # looked half-tested. Record both outcomes.
        if ((rrc == 2)); then
            if grep -qF -- "--help' for more information" <<<"$rej"; then
                pass "unknown option prints the --help hint" "$f"
            else
                fail "unknown option prints the --help hint" "$f: hint absent"
            fi
        else
            skip "unknown option prints the --help hint" "exit code was not 2" "$f"
        fi
    elif $declared_shim; then
        skip "unknown option exits 2" "declared no-option-parsing" "$f"
        skip "unknown option prints the --help hint" "declared no-option-parsing" "$f"
    else
        fail "unknown option exits 2" \
             "$f: no option parsing, and no declaring marker"
        fail "unknown option prints the --help hint" \
             "$f: no option parsing, and no declaring marker"
    fi

    # An EXIT trap installed as a FUNCTION hands its return status to the
    # script: `trap cleanup EXIT` where cleanup ends in a false test makes a
    # completely successful run exit non-zero. (An inline `trap '...' EXIT`
    # command does not do this -- bash discards its status -- so only the
    # function form is checked.) Reproduced three times in this repository, and
    # always on the success path, because the last statement in these cleanups
    # is typically "remove the temporary file if there is one" and there
    # usually is not.
    trapfns=$(python3 - "$f" <<'TRAPCHECK'
import re, sys
src = open(sys.argv[1], encoding="utf-8", errors="replace").read()

def body(name):
    m = re.search(r'^\s*' + re.escape(name) + r'\(\)\s*\{', src, re.M)
    if not m:
        return None
    i = m.end(); depth = 1; j = i
    while j < len(src) and depth:
        if src[j] == '{': depth += 1
        elif src[j] == '}': depth -= 1
        j += 1
    return src[i:j - 1]

bad = []
for m in re.finditer(r'^\s*trap\s+([A-Za-z_][A-Za-z0-9_]*)\s+((?:[A-Z]+\s*)+)$', src, re.M):
    name = m.group(1)
    if 'EXIT' not in m.group(2):
        continue
    b = body(name)
    if b is None:
        continue
    lines = [l.strip() for l in b.split('\n') if l.strip() and not l.strip().startswith('#')]
    if not lines:
        continue
    last = lines[-1]
    # Ends in something that always succeeds, or explicitly returns: fine.
    if re.match(r'^(return\b|exit\b|true\b|:\s*$|fi\b|done\b|esac\b)', last):
        continue
    # A test followed by && can be false, and that becomes the script's exit
    # status. A test followed by || cannot: it succeeds, or the right-hand
    # command runs and supplies its own status. A bare test is false whenever
    # it is false, so it counts too.
    if re.match(r'^\[\[?.*\]\]?\s*&&', last) or re.match(r'^\[\[?.*\]\]?\s*$', last):
        bad.append(name + ": " + last[:60])
print(" | ".join(bad))
TRAPCHECK
)
    if [[ -n ${trapfns// /} ]]; then
        fail "EXIT trap functions preserve the exit status" \
             "$f: $trapfns -- a false test here becomes the script exit status"
    else
        pass "EXIT trap functions preserve the exit status" "$f"
    fi

    # mktemp creates its file 0600. Several tools stage a generated artefact
    # with mktemp and publish it with mv, which carries that private mode onto
    # the published file -- and, when the target already existed, silently
    # downgrades it. Recorded in the history for the chapter writers, and found
    # again in the DVD tools' corruption and verification logs, which are the
    # evidence a person or a later tool has to read.
    #
    # Flags a variable assigned from mktemp (not mktemp -d) that is later
    # published with mv, unless the same variable is also chmod'd somewhere.
    # Textual presence is not enough on its own: the chmod has to come BEFORE
    # the rename, or the published file is briefly -- and on failure
    # permanently -- 0600. The offsets are compared for that reason.
    unchmodded=$(python3 - "$f" <<'MODECHECK'
import re, sys
src = open(sys.argv[1], encoding="utf-8", errors="replace").read()
bad = []
for var in sorted(set(re.findall(r'(\w+)=\$\(mktemp(?! -d)', src))):
    pub = re.search(r'mv\s+(?:-f\s+|--\s+|-f\s+--\s+)?"?\$\{?' + var + r'\}?"?\s', src)
    if not pub:
        continue
    mods = [m.start() for m in re.finditer(r'chmod[^\n]*\$\{?' + var + r'\b', src)]
    if not mods:
        bad.append(var + " (never chmodded)")
    elif min(mods) > pub.start():
        bad.append(var + " (chmodded only after the mv)")
print(", ".join(bad))
MODECHECK
)
    if [[ -n ${unchmodded// /} ]]; then
        fail "published temporary files carry a deliberate mode" \
             "$f: $unchmodded -- staged with mktemp (0600) and published by mv"
    else
        pass "published temporary files carry a deliberate mode" "$f"
    fi

    # A reproduced crash during development: "declare -A NAME"
    # rather than "declare -A NAME=()". Under set -u a bash associative array
    # that is declared but never assigned is treated as unset the moment it is
    # read, killing the script on a branch that happens not to populate it.
    # One declare can introduce several names -- "declare -A A B C" leaves all
    # three unset, and "declare -A A=() B" leaves only the second exposed. Match
    # any name on the line that is not followed by "=", rather than assuming a
    # single-name declaration.
    bare_arrays=$(awk '
        /^[[:space:]]*declare[[:space:]]+-A[[:space:]]/ {
            sub(/#.*/, "")          # a trailing comment is not a variable name
            for (i = 3; i <= NF; i++)
                if ($i !~ /=/ && $i ~ /^[A-Za-z_][A-Za-z0-9_]*$/) printf "%s ", $i
        }' "$f")
    if [[ -n ${bare_arrays// /} ]]; then
        fail "associative arrays are initialised" \
             "$f: ${bare_arrays}-- each needs =() so set -u cannot treat it as unset"
    else
        pass "associative arrays are initialised" "$f"
    fi

    # A maintained version must answer -V and --version with just the version.
    # Every tool in this repository is versioned. There is no conditional
    # branch here any more: a script without a version is a defect, not a
    # variant, and a skip would let it go unnoticed.
    if grep -qE '^(SCRIPT_)?VERSION="' "$f"; then
        declared=$(grep -oE '^(SCRIPT_)?VERSION="[^"$][^"]*"' "$f" | head -1 | cut -d'"' -f2)
        [[ $declared == 1.0.0 ]] && pass "declares version 1.0.0" "$f" \
            || fail "declares version 1.0.0" "$f: declares '$declared'"
    else
        fail "declares version 1.0.0" "$f: declares no version"
    fi

    # The output is a contract, not just a successful exit: "<program> <version>"
    # on exactly one line, so callers can parse it.
    for flag in -V --version; do
        v_out=$(run "$f" "$flag"); rc=$?
        if ((rc == 0)) && [[ $v_out == "${f##*/} 1.0.0" ]]; then
            pass "$flag prints '<program> <version>'" "$f"
        else
            fail "$flag prints '<program> <version>'" \
                 "$f: exited $rc with $(printf '%q' "$v_out")"
        fi
    done

    # An option users cannot discover is not really offered.
    if $parses_options; then
        if grep -qE '^[[:space:]]*-V, --version' <<<"$(run "$f" --help)"; then
            pass "--help documents -V, --version" "$f"
        else
            fail "--help documents -V, --version" "$f: not listed in help output"
        fi
    elif $declared_shim; then
        skip "--help documents -V, --version" "declared no-option-parsing" "$f"
    else
        fail "--help documents -V, --version" \
             "$f: no --help, and no declaring marker"
    fi

    CAPTURE=false
    if opened=$(pr_opened) && ((FAIL == fails_before)); then
        mapfile -t paths < <(printf '%s\n' "$f" "$opened" | grep -v '^$' | LC_ALL=C sort -u)
        pr_record "$f" "$fixed" "${CAPTURED%$'\n'}" "${paths[@]}"
    else
        pr_forget "$f"
    fi
done
((reused)) && printf '  %d of %d unchanged since all their checks passed; results reused (--rerun-conformance checks them again)\n' \
    "$reused" "${#SHELL_SCRIPTS[@]}"

# ---------------------------------------------------------------- python
section "Python scripts (${#PY_SCRIPTS[@]})"

# The Python tools get the same interface contract as the shell tools, but it
# is asserted in tests/python (pytest), not here: those checks need to import
# each module and inspect its call sites, which is native in Python and awkward
# in shell. Saying so keeps this section from reading as though Python were
# barely tested.
printf '  %s\n' "interface contract for these is asserted by tests/python"

for f in "${PY_SCRIPTS[@]}"; do
    if python3 -m py_compile "$f" 2>/dev/null; then pass "compiles (py_compile)" "$f"
    else fail "compiles (py_compile)" "$f: py_compile failed"; fi
done
find . -name '__pycache__' -type d -not -path './.git/*' -exec rm -rf {} + 2>/dev/null

# ---------------------------------------------------------------- summary
section "Summary"
printf '  passed  %d\n  failed  %d\n  skipped %d\n' "$PASS" "$FAIL" "$SKIP"
if ((FAIL)); then
    printf '\n%d failure(s):\n' "$FAIL"
    printf '  - %s\n' "${FAILURES[@]}"
    exit 1
fi
printf '\nAll checks passed.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
