#!/usr/bin/env bash
# Functional smoke tests driven by the synthetic media fixtures.
# Version: 1.0.0
#
# Where run_tests.sh checks that scripts present a correct interface, this
# suite checks that they do the right thing to real media. Each test runs a
# tool against generated fixtures and asserts a property of the output, not
# merely that the exit status was zero.
#
# Fixtures are required. Generate them with:
#   ./tests/fixtures/generate_fixtures.sh
# Without a complete fixture set every test is skipped and the suite exits 0, so
# a clone without ffmpeg is not treated as a failure. That default makes the
# suite unusable as a release gate on its own, so --require-fixtures turns a
# missing or stale set into a failure. The prepublication helper uses it.
#
# Every test gets its own working directory containing fresh copies of the
# fixtures it needs. Some tools deliberately replace their input in place, so
# sharing a directory between tests would let one silently corrupt another's
# source.
#
# Every test that passes is recorded with what it depended on: the repository
# files it opened while it ran (observed, not declared), its own body and the
# suite helpers it calls, the fixture set, and the commands it declares. A
# test whose record still matches is not rerun, so after editing a few tools
# only the tests that read them run. A test with no record -- new, last
# failed, or never run on this machine -- always runs.
#
# Usage: tests/run_functional_tests.sh [options]
#   --only PATTERN      Run only tests whose names contain PATTERN.
#   --rerun-functional  Also rerun tests whose inputs are unchanged since they
#                       last passed. The records live in $VPT_TEST_CACHE_DIR,
#                       by default
#                       ${XDG_CACHE_HOME:-~/.cache}/video-preservation-tools.
#                       Real-archive tests are not affected.
#   --local             Also run the real-archive tests in tests/local/,
#                       reusing their recorded passes. Off unless named: they
#                       read this machine's real archive, which is large,
#                       private, and absent from a clone, and a run whose
#                       passes are not recorded takes an hour or more.
#   --rerun-local       The same, ignoring their recorded passes (implies
#                       --local).
#   --full-archive      Also run the exhaustive audits, which read the entire
#                       archive and take hours (implies --local).
#   --require-fixtures  Fail instead of skipping when fixtures are unusable.
#   --require-deps      Fail instead of skipping when a declared command is
#                       missing, and fail any test that cannot exercise a
#                       subcase in the current environment. Use for a release
#                       check, where "skipped" must not read as "passed".
#   -V, --version       Print version and exit.
#
# Environment:
#   VPT_KEEP_TMP=1      Keep the working directory, with every test's inputs
#                       and outputs, and print its path on exit.

{
main() {
set -uo pipefail

VERSION="1.0.0"
VERBOSE=false
ONLY=""
REQUIRE_FIXTURES=false
REQUIRE_DEPS=false
RUN_LOCAL=false
FULL_ARCHIVE=false
CHANGED_ONLY=true

while (($#)); do
    case $1 in
        -v|--verbose) VERBOSE=true; shift ;;
        --require-fixtures) REQUIRE_FIXTURES=true; shift ;;
        --require-deps) REQUIRE_DEPS=true; shift ;;
        --local) RUN_LOCAL=true; shift ;;
        # tests/local/real_archive.sh reads this to bypass its own records.
        --rerun-local) RUN_LOCAL=true; export VPT_FORCE_REAL_TESTS=true; shift ;;
        --full-archive) RUN_LOCAL=true; FULL_ARCHIVE=true; shift ;;
        --rerun-functional) CHANGED_ONLY=false; shift ;;
        --only) [[ $# -ge 2 ]] || { echo "[ERROR] --only requires a pattern" >&2; exit 2; }
                ONLY=$2; shift 2 ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) awk 'NR<3{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) printf '[ERROR] Unknown option: %s\n' "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2 ;;
    esac
done

# kcov replaces the traced script's stdout with a pipe it consumes for its own
# bookkeeping, so under coverage this report would vanish entirely -- including
# the pass/fail summary, leaving a long silent run indistinguishable from a
# hang. kcov marks the traced shell with KCOV_BASH_COMMAND; when it is set,
# report on stderr, which it leaves alone.
if [[ -n ${KCOV_BASH_COMMAND-} ]]; then
    exec 1>&2
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
FIXTURES="$ROOT/tests/fixtures/generated"
cd "$ROOT" || exit 1
# The test environment from tests/setup_env.sh, when there is one.
# shellcheck source=tests/lib/python_env.sh
source "$ROOT/tests/lib/python_env.sh"
use_repo_venv "$ROOT"

PASS=0; FAIL=0; SKIP=0; RUN=0; UNCHANGED=0
declare -a FAILURES=()

# Local tests exercise this machine's real archive, which cannot be committed:
# the material is private and far too large, and its paths belong to one
# machine. tests/local/ is gitignored, so a clone has none and the suite is
# unchanged by their absence. See tests/README.md for the contract.
#
# --local selects them. A caller that does not ask for them does not get them,
# whatever happens to be on disk, so no caller has to hide the directory to
# run the portable suite alone. Within them, a test named "full archive
# audit: ..." reads the entire archive for hours and needs --full-archive.
declare -a LOCAL_SUITES=()
if $RUN_LOCAL && [[ -d $ROOT/tests/local ]]; then
    mapfile -t LOCAL_SUITES < <(find "$ROOT/tests/local" -maxdepth 1 -type f \
        -name '*.sh' | sort)
fi

# Counted from the declarations below so the progress indicator cannot drift
# out of step when tests are added or removed. Local suites are counted the
# same way, or their tests would run past the end of the total.
declared_tests() {
    grep -h '^run_test ' "${BASH_SOURCE[0]}"
    ((${#LOCAL_SUITES[@]})) || return 0
    if $FULL_ARCHIVE; then
        grep -h '^run_test ' "${LOCAL_SUITES[@]}"
    else
        grep -h '^run_test ' "${LOCAL_SUITES[@]}" | grep -v "^run_test 'full archive audit"
    fi
}
TOTAL=$(declared_tests | grep -cF -- "$ONLY")

# A pattern that matches nothing must not look like a clean run. Without this,
# a mistyped --only ran the fixture guard alone and reported success, so a
# focused test could appear green while never executing.
if [[ -n $ONLY && $TOTAL -eq 0 ]]; then
    echo "[ERROR] --only '$ONLY' matched no tests." >&2
    echo "        Available:" >&2
    declared_tests | sed -E "s/^run_test +'([^']*)'.*/          \1/" >&2
    $RUN_LOCAL || echo "        (tests/local is not listed; add --local)" >&2
    exit 2
fi

TMPROOT=$(mktemp -d) || { echo "[ERROR] no temporary directory" >&2; exit 1; }
# VPT_KEEP_TMP=1 keeps every test's working directory for inspection -- the
# inputs a test built and everything its tools wrote -- and names it on exit.
if [[ ${VPT_KEEP_TMP-} == 1 ]]; then
    trap 'pr_stop; printf "Kept the working directory: %s\n" "$TMPROOT" >&2' EXIT
else
    trap 'pr_stop; rm -rf "$TMPROOT"' EXIT
fi

# Every tool that writes durable output creates a run directory under the
# preservation root, so the suite gives the whole run its own root. Without
# this a test that names its output with -o would still deposit run manifests
# and logs in the operator's real ~/VideoPreservation. A test that needs to
# inspect the layout overrides this with its own root.
export VIDEO_PRESERVATION_ROOT="$TMPROOT/preservation"
mkdir -p "$VIDEO_PRESERVATION_ROOT"
export TMPDIR="$TMPROOT/tmp"
mkdir -p "$TMPDIR"

# The fixture set is only usable when the generator finished: a partial set
# would produce failures that look like tool bugs.
# A set generated before new fixtures were added would fail tests that need
# them, in a way that looks like a tool regression. Require the current set.
EXPECTED_SET='fixture-set 1.2.0'
FIXTURES_READY=false
if [[ ! -f "$FIXTURES/.complete" ]]; then
    printf 'Fixtures: absent or incomplete -- run ./tests/fixtures/generate_fixtures.sh\n'
elif [[ $(cat "$FIXTURES/.complete") != "$EXPECTED_SET" ]]; then
    printf 'Fixtures: stale (%s, expected %s) -- rerun ./tests/fixtures/generate_fixtures.sh\n' \
        "$(cat "$FIXTURES/.complete")" "$EXPECTED_SET"
else
    FIXTURES_READY=true
    printf 'Fixtures: %s (%s)\n' "$FIXTURES" "$EXPECTED_SET"
fi

# The fixture-integrity check at the end of this file is an assertion too, and
# it counts toward the pass tally, so the announced total must include it. It
# only runs when there are fixtures to check.
$FIXTURES_READY && TOTAL=$((TOTAL + 1))


if ! $FIXTURES_READY && $REQUIRE_FIXTURES; then
    printf '[ERROR] --require-fixtures was given but the fixture set is unusable.\n' >&2
    printf '        Run ./tests/fixtures/generate_fixtures.sh first.\n' >&2
    exit 1
fi

want() { [[ -z $ONLY || $1 == *"$ONLY"* ]]; }

# workdir <name> <fixture>... -> prints a private directory holding copies
workdir() {
    local name=$1; shift
    local d="$TMPROOT/$name"
    mkdir -p "$d"
    local f
    for f in "$@"; do cp -- "$FIXTURES/$f" "$d/"; done
    printf '%s\n' "$d"
}

duration() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null; }

# Hash of one 120000-byte NTSC DV frame, for frame-exact comparisons.
dvframe() { dd if="$1" bs=120000 skip="$2" count=1 status=none | sha256sum | cut -d' ' -f1; }

sar() { ffprobe -v error -select_streams v:0 -show_entries stream=sample_aspect_ratio \
    -of default=nw=1:nk=1 "$1" 2>/dev/null; }
dar() { ffprobe -v error -select_streams v:0 -show_entries stream=display_aspect_ratio \
    -of default=nw=1:nk=1 "$1" 2>/dev/null; }

# Hash of the video packets alone. Container metadata edits must not change
# this; a remux that re-encoded or reordered packets would.
# A stream copy of raw DV into AVI gives the frame rate (-r 30000/1001, or 25
# for PAL). FFmpeg reads raw DV with a 1/60000 time base, and without -r the
# AVI muxer writes it at 1/600, with 19 empty index entries between frames.
vhash() { ffmpeg -v error -i "$1" -map 0:v -c copy -f md5 - 2>/dev/null; }

frames() { ffprobe -v error -count_frames -select_streams v:0 \
    -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$1" 2>/dev/null; }
vcodec() { ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name -of default=nw=1:nk=1 "$1" 2>/dev/null; }
astream() { ffprobe -v error -select_streams a:0 \
    -show_entries stream=codec_name,channels -of default=nw=1:nk=1 "$1" 2>/dev/null | paste -sd, -; }

# A missing external tool is an environment fact, not a defect in the script
# under test, so it skips. Each test declares what it needs; nothing runs until
# every declared command is present.
missing_deps() {
    local c missing=()
    for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
    (( ${#missing[@]} )) && printf '%s' "${missing[*]}"
    return 0
}

# ---------------------------------------------------------------- pass records
# A pass is recorded with the test's code, the fixture manifest, each declared
# command, and each repository file and directory it opened (see
# tests/lib/pass_records.sh). Each run recomputes those signatures and skips a
# test whose inputs all match. Recording happens on every run, whatever is
# selected, so a full run leaves every record current.
# shellcheck source=tests/lib/pass_records.sh
source "$ROOT/tests/lib/pass_records.sh"
pr_start functional-passes.tsv "$ROOT" "$TMPROOT/marks"
IN_LOCAL_SUITE=false
if $PR_RECORDING; then
    printf 'Pass records: %s\n' "$PR_FILE"
else
    printf 'Pass records: not written (python3 or inotify unavailable)\n'
fi
if $CHANGED_ONLY && [[ ! -s $PR_FILE ]]; then
    printf 'No pass records yet: every selected test runs and is recorded.\n'
fi

# The hash covers the test function and every suite function it reaches, so
# editing a shared helper reruns the tests that call it. declare -f prints the
# parsed function, so a comment-only edit does not count as a change.
RUNNER_HASH=''
PYTHON_ENV=''
runner_hash() {  # run_test and every function it reaches (code_hash), with the record keeping
    [[ -n $RUNNER_HASH ]] || RUNNER_HASH=$({ code_hash run_test
        cat "$ROOT/tests/lib/pass_records.sh" "$ROOT/tests/watch_file_access.py"; } | sha256sum | cut -c1-64)
    printf '%s' "$RUNNER_HASH"
}
code_hash() {  # code_hash <function>
    local -A seen=()
    local -a queue=("$1")
    local f w body all=''
    while ((${#queue[@]})); do
        f=${queue[0]}; queue=("${queue[@]:1}")
        [[ -n ${seen[$f]+x} ]] && continue
        seen[$f]=1
        body=$(declare -f -- "$f") || continue
        all+=$body$'\n'
        while IFS= read -r w; do
            [[ -z ${seen[$w]+x} ]] && declare -F -- "$w" >/dev/null && queue+=("$w")
        done < <(grep -oE '[A-Za-z_][A-Za-z0-9_]*' <<<"$body" | LC_ALL=C sort -u)
    done
    sha256sum <<<"$all" | cut -c1-64
}

# fixed_lines <function> <deps,comma,separated> -- every input of a test
# other than the files it opened.
fixed_lines() {
    printf 'test\t%s\t%s\n' "$1" "$(code_hash "$1")"
    # The machinery that runs and records the test: a changed run_test, cache
    # or file watcher could report a pass for what it no longer runs.
    runner_hash >/dev/null
    printf 'runner\ttests\t%s\n' "$RUNNER_HASH"
    printf 'fixtures\t.sha256\t%s\n' \
        "$(sha256sum <"$FIXTURES/.sha256" 2>/dev/null | cut -c1-64)"
    # The Python modules the tools import: a test that checks for one, or
    # runs a tool that needs it, is only as good as the copy it ran with.
    printf '%s\n' "${PYTHON_ENV:-$(pr_python_lines)}"
    pr_tool_lines ${2//,/ }
}


# Several of these tests encode video and take tens of seconds. Announce the
# test before running it and flush the line, so a slow run shows which tool is
# working rather than an unexplained silence; the verdict and elapsed time
# complete the same line afterwards.
run_test() {  # run_test <name> <deps,comma,separated> <function>
    local name=$1 deps=$2 fn=$3
    $IN_LOCAL_SUITE && ! $FULL_ARCHIVE && [[ $name == 'full archive audit'* ]] && return 0
    want "$name" || return 0
    # Local suites keep their own record of real-archive passes, keyed on
    # inputs this one cannot see, so they are neither selected nor recorded
    # here.
    local recordable=true
    $IN_LOCAL_SUITE && recordable=false
    if $CHANGED_ONLY && $recordable && pr_unchanged "$name" "$(fixed_lines "$fn" "$deps")"; then
        UNCHANGED=$((UNCHANGED+1))
        $VERBOSE && printf '  [--] %-56s unchanged\n' "$name"
        return 0
    fi
    RUN=$((RUN+1))
    local absent
    absent=$(missing_deps ${deps//,/ })
    # When unchanged tests are skipped, how many will run is known only as
    # each test is reached, so the count has no total.
    if $CHANGED_ONLY; then
        printf '  [%2d] %-56s ' "$RUN" "$name"
    else
        printf '  [%2d/%2d] %-50s ' "$RUN" "$TOTAL" "$name"
    fi
    if [[ -n $absent ]]; then
        # In release mode a missing tool is a failure: a publication check that
        # skips its way to green proves nothing about the machine it ran on.
        if $REQUIRE_DEPS; then
            FAIL=$((FAIL+1)); FAILURES+=("$name -- required command(s) not installed: $absent")
            printf 'FAIL  (needs %s)\n' "$absent"; return 0
        fi
        SKIP=$((SKIP+1)); printf 'skip  (needs %s)\n' "$absent"; return 0
    fi
    if ! $FIXTURES_READY; then
        SKIP=$((SKIP+1)); printf 'skip  (no fixtures)\n'; return 0
    fi
    local out rc start elapsed watched=false
    if $PR_RECORDING && $recordable; then
        watched=true
        pr_begin
    fi
    start=${EPOCHREALTIME/[.,]/}
    # Tests must never touch the terminal. ffmpeg reads stdin for its
    # interactive keys, and a process group that reads the controlling
    # terminal while not in the foreground is stopped with SIGTTIN -- which
    # looks exactly like a hang, and which "timeout" cannot clear because a
    # stopped process does not act on SIGTERM. Handing every test /dev/null
    # removes the terminal read entirely. Tests that must supply input pipe
    # it in themselves, which overrides this redirection.
    out=$("$fn" 2>&1 </dev/null); rc=$?
    elapsed=$(( (${EPOCHREALTIME/[.,]/} - start) / 1000 ))
    # A pass is recorded with what it opened; any other outcome removes the
    # record, so the test runs next time whatever has changed. A skip leaves
    # the record alone: nothing ran to confirm or refute it.
    if $watched; then
        local opened
        if ((rc == 0)) && opened=$(pr_opened); then
            local -a paths=()
            [[ -n $opened ]] && mapfile -t paths <<<"$opened"
            pr_record "$name" "$(fixed_lines "$fn" "$deps")" '' "${paths[@]}"
        elif ((rc != 77)); then
            [[ $rc == 0 ]] || pr_opened >/dev/null
            pr_forget "$name"
        fi
    fi

    if ((rc == 0)); then
        PASS=$((PASS+1))
        printf 'ok    %5d.%03ds\n' $((elapsed / 1000)) $((elapsed % 1000))
        $VERBOSE && [[ -n $out ]] && printf '%s\n' "$out" | sed 's/^/          /'
    elif ((rc == 78)); then
        # Machine-local tests may reuse a recorded pass when the exact test,
        # production code, tool versions and archive inputs are unchanged.
        # This is a pass backed by previous work, not an unavailable-test skip.
        PASS=$((PASS+1))
        printf 'cached %s\n' "${out:-previous identical run passed}"
    elif ((rc == 77)); then
        # Runtime dependencies that are not executable commands (for example,
        # Python modules) cannot be represented in missing_deps(). A test may
        # return the conventional automake "skip" status 77 with a reason.
        # Release mode deliberately promotes that dynamic skip to failure.
        if $REQUIRE_DEPS; then
            FAIL=$((FAIL+1)); FAILURES+=("$name -- ${out:-optional runtime dependency unavailable}")
            printf 'FAIL  %5d.%03ds\n' $((elapsed / 1000)) $((elapsed % 1000))
            printf '%s\n' "${out:-optional runtime dependency unavailable}" | sed 's/^/          /'
        else
            SKIP=$((SKIP+1))
            printf 'skip  (%s)\n' "${out:-optional runtime dependency unavailable}"
        fi
    else
        FAIL=$((FAIL+1)); FAILURES+=("$name -- ${out:-assertion failed}")
        printf 'FAIL  %5d.%03ds\n' $((elapsed / 1000)) $((elapsed % 1000))
        printf '%s\n' "${out:-assertion failed}" | sed 's/^/          /'
    fi
    return 0
}

# Drive save/resume prompts after they appear, rather than preloading the tty.
# This also lets tests put unrelated playback keys ahead of the save prompt.
run_prompted_comparison() {  # ANSWERS COMMAND [ARGS...]
    local answers=$1; shift
    python3 - "$answers" "$@" <<'PYPTY'
import errno, os, pty, re, select, signal, sys, time
answers = iter(sys.argv[1].encode().decode("unicode_escape").splitlines())
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
ahead = os.environ.get("VPT_TEST_TYPEAHEAD", "")
if ahead:
    os.write(fd, ahead.encode().decode("unicode_escape").encode())
pending = b""
prompt = re.compile(rb"\(y/n\): |Resume from [^\r\n]*\? \[Y/n/hh:mm:ss\] ")
deadline = time.monotonic() + 60
try:
    while True:
        if time.monotonic() > deadline:
            os.kill(pid, signal.SIGKILL)
            raise RuntimeError("comparison did not finish or asked an unexpected question")
        if not select.select([fd], [], [], 0.1)[0]:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        os.write(1, chunk)
        pending += chunk
        while (match := prompt.search(pending)):
            pending = pending[match.end():]
            answer = next(answers, None)
            if answer is None:
                raise RuntimeError("unexpected extra comparison prompt")
            os.write(fd, answer.encode() + b"\n")
finally:
    os.close(fd)
_, status = os.waitpid(pid, 0)
code = os.waitstatus_to_exitcode(status)
sys.exit(code if code >= 0 else 128 - code)
PYPTY
}

# ---------------------------------------------------------------- probing
# probe_video.py drives AI-preparation decisions elsewhere, so its scan-type
# verdict matters more than its exit status.
t_probe_progressive() {
    local d; d=$(workdir probe_prog progressive.mp4)
    local out; out=$(timeout 60 "$ROOT/probe_video.py" "$d/progressive.mp4" 2>/dev/null)
    grep -q 'Scan Type:.*Progressive' <<<"$out" || { echo "expected Progressive"; return 1; }
}
t_probe_interlaced_tff() {
    local d; d=$(workdir probe_tff interlaced.mpg)
    local out; out=$(timeout 60 "$ROOT/probe_video.py" "$d/interlaced.mpg" 2>/dev/null)
    grep -q 'Scan Type:.*Interlaced (TFF' <<<"$out" || { echo "expected Interlaced TFF"; return 1; }
}
t_probe_dv_bff() {
    local d; d=$(workdir probe_bff ntsc.dv)
    local out; out=$(timeout 60 "$ROOT/probe_video.py" "$d/ntsc.dv" 2>/dev/null)
    grep -q 'Scan Type:.*Interlaced (BFF' <<<"$out" || { echo "expected Interlaced BFF"; return 1; }
}

# dvd_transcode.sh warns when a named profile is likely wrong for the source's
# bitrate: 'balanced'/'aggressive' may over-filter a clean high-bitrate disc,
# and 'dv' under-filters a low-bitrate one. Neither warning had ever been
# printed. The threshold test was written as
#
#     awk "BEGIN { print ($SRC_BITRATE_BPS >= 6000000) ? "yes" : "no" }"
#
# whose inner quotes are inside a double-quoted shell string, so awk saw the
# bare words yes and no -- uninitialised variables, both empty. Every later
# comparison against "yes" or "no" failed and both advisories were unreachable.
#
# The bitrate is supplied by a pass-through ffprobe stub rather than by
# building fixtures of a given size: the threshold is an exact integer
# comparison, and no encoder hits a chosen format bit_rate exactly. Everything
# else the tool probes still reaches the real ffprobe.
t_dvd_transcode_bitrate_advisory() {
    local d; d=$(workdir dvd_bitrate interlaced.mpg); mkdir -p "$d/bin"
    local tool="$ROOT/dvd_preservation/dvd_transcode.sh"

    # The real binary is resolved here, before the stub is ever on PATH, and
    # passed in by absolute path. Re-resolving it inside the stub would find
    # the stub itself, and hard-coding a search path would break wherever
    # ffprobe lives outside /usr/bin -- /usr/local/bin and Homebrew both.
    local real_ffprobe; real_ffprobe=$(command -v ffprobe) \
        || { echo "ffprobe not found"; return 1; }

    cat >"$d/bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
for argument in "$@"; do
    if [[ $argument == format=bit_rate ]]; then
        printf '%s\n' "$FAKE_BITRATE"
        exit 0
    fi
done
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$d/bin/ffprobe"

    local bitrate profile expected out
    while IFS='|' read -r bitrate profile expected <&3; do
        out=$(cd "$d" && printf 'n' | PATH="$d/bin:$PATH" FAKE_BITRATE="$bitrate" \
            REAL_FFPROBE="$real_ffprobe" \
            timeout 180 "$tool" --profile "$profile" --mode0 --test \
            "$d/interlaced.mpg" 2>&1)
        case "$expected" in
            over-filter)
                grep -q 'may over-filter this clean signal' <<<"$out" \
                    || { echo "$bitrate/$profile: the over-filter advisory is missing"
                         return 1; } ;;
            under-filter)
                grep -q 'macroblocking may' <<<"$out" \
                    || { echo "$bitrate/$profile: the under-filter advisory is missing"
                         return 1; } ;;
            silent)
                if grep -qE 'may over-filter this clean signal|macroblocking may' <<<"$out"; then
                    echo "$bitrate/$profile: an advisory was printed but none is due"
                    return 1
                fi ;;
        esac
    done 3<<CASES
9800000|balanced|over-filter
6000001|aggressive|over-filter
6000000|balanced|over-filter
5999999|balanced|silent
5999999|dv|under-filter
6000000|dv|silent
CASES
}

# The alignment-JSON writers built their whole program by interpolation:
# labels, file paths, the output filename, a timecode and an offset all landed
# inside Python string literals. Two consequences, and the ordinary one is the
# worse of them:
#
#   -l "Grandma's birthday"   ended the string literal, and the run died with a
#                             SyntaxError before any alignment record existed
#   -l "x' + str(...) + 'y"   executed, demonstrated against blink_survey.sh
#
# A label is a family name or a tape title and a path is whatever the disc says;
# both are arbitrary text and neither can be validated into safety. So all six
# writers pass every field as an argument. Only the numeric field is checked,
# and that happens where it is read, not here.
#
# Each label below must survive intact: the assertion is that the JSON value
# equals the text supplied, byte for byte, not merely that the tool did not
# crash. Storing the payload verbatim as a label is the correct outcome.
t_alignment_json_values_are_data() {
    local d; d=$(workdir alignment_json progressive.mp4 progressive.mkv ntsc.dv)
    cp "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin"
    local stub
    # The viewers are stubs, so there is nothing to wait for: the tools pause
    # a second after launching each viewer for a real window to settle, which
    # was over half this test's time across its 21 runs.
    for stub in mpv vlc xdg-open zenity sleep; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/$stub"
    done
    chmod +x "$d/bin"/*

    local label description case_dir marker out found
    while IFS='|' read -r description label <&3; do
        case_dir=$(mktemp -d "$d/case.XXXXXX")
        marker="$case_dir/EXECUTED"
        label=${label//@MARKER@/$marker}
        # Real newlines cannot travel in the case table; @NL@ stands in.
        label=${label//@NL@/$'\n'}

        mkdir -p "$case_dir/cmp"
        out=$(cd "$case_dir" && PATH="$d/bin:$PATH" timeout 180 \
            "$ROOT/compare/blink_survey.sh" -a -t 0 -o 0 -l "$label" \
            -d "$case_dir/survey" "$d/progressive.mp4" "$d/right.mp4" 2>&1 </dev/null)
        [[ ! -e $marker ]] \
            || { echo "blink_survey: a $description label executed"; return 1; }
        [[ -f "$case_dir/survey/alignment.json" ]] \
            || { echo "blink_survey: a $description label produced no record: $out"
                 return 1; }
        found=$(python3 -c 'import json, sys
print(json.load(open(sys.argv[1]))["left_label"])' \
            "$case_dir/survey/alignment.json")
        [[ $found == "$label" ]] \
            || { echo "blink_survey: a $description label came back as ${found@Q}"
                 return 1; }

        # --debug makes dual_compare's normally temporary alignment persistent;
        # these cases exercise JSON encoding, independently of the save prompt.
        local tool left right
        local -a record_args
        while IFS='|' read -r tool left right <&4; do
            rm -rf "$case_dir/cmp"; mkdir -p "$case_dir/cmp"
            record_args=()
            [[ "$tool" != compare/dual_compare.sh ]] || record_args+=(--debug)
            out=$(cd "$case_dir" && PATH="$d/bin:$PATH" timeout 180 \
                "$ROOT/$tool" --aligned "${record_args[@]}" --compare-dir "$case_dir/cmp" \
                --left-label "$label" "$d/$left" "$d/$right" 2>&1 </dev/null)
            [[ ! -e $marker ]] \
                || { echo "${tool##*/}: a $description label executed"; return 1; }
            found=$(find "$case_dir/cmp" -name alignment.json -print -quit)
            [[ -n $found ]] \
                || { echo "${tool##*/}: a $description label produced no record: $out"
                     return 1; }
            found=$(python3 -c 'import json, sys
print(json.load(open(sys.argv[1]))["left_label"])' "$found")
            [[ $found == "$label" ]] \
                || { echo "${tool##*/}: a $description label came back as ${found@Q}"
                     return 1; }
        done 4<<TOOLS
compare/dual_compare.sh|progressive.mp4|right.mp4
dv/dv_annotate.sh|ntsc.dv|progressive.mkv
TOOLS
    done 3<<LABELS
apostrophe|Grandma's birthday
double quote|She said "hello"
backslash|back\\slash and C:\\path
unicode and emoji|Ünïcode — émoji 🎞
embedded newline|line one@NL@line two
dollar and backtick|\$HOME and \`id\`
injection payload|x' + str(__import__('os').system('touch @MARKER@')) + 'y
LABELS
}

# manual_off is typed at "Enter confirmed offset (seconds)" and went straight
# into float('...') inside two of those writers -- unvalidated, so a typo
# aborted the run with a traceback and a crafted answer ran as code. It is read
# through read_offset now, which re-asks rather than exiting: the shared option
# validator exits 2 and points at --help, which is the wrong response to a typo
# half an hour into a session.
#
# WHAT THIS COVERS AND WHAT IT DOES NOT. The re-asking loop reads from
# /dev/tty, and driving that needs a terminal; feeding answers to a pty ahead of
# the first read had them flushed before the loop started, so the loop itself is
# NOT exercised here. What is exercised is the grammar it admits, lifted from
# each copy of the function so the two cannot drift apart, and that is what a
# widening would break. That the value then travels as an argument rather than
# as source is covered by the alignment-json test above, where an injection
# payload is stored verbatim as a label.
# dual_compare.sh models the offset at any position from alignment.json's
# offset_points, through a helper it writes from a heredoc. Lift that helper
# as it is in the script, not a copy, and check the rules the drift model
# rests on: interpolation only where three neighbouring nodes agree on a
# straight line, the nearest node's flat offset elsewhere, legacy blink
# points ignored once a trusted point exists, and S-saves that replace a
# point within 5 s, keep the scalar in step and write atomically.
lift_offset_helper() {  # lift_offset_helper <dest.py>
    awk '/^cat > "\$OFFSET_HELPER" << '"'"'PYEOF'"'"'$/{f=1; next} /^PYEOF$/{f=0} f' \
        "$ROOT/compare/dual_compare.sh" > "$1"
    [[ -s $1 ]]
}

t_dual_offset_model_helper() {
    local d; d=$(workdir dual_offset_model)
    lift_offset_helper "$d/helper.py" \
        || { echo "the offset helper could not be lifted from dual_compare.sh"; return 1; }
    local h="$d/helper.py" j="$d/alignment.json" out
    export DUAL_RIGHT_FPS=59.94   # one frame = 16.7 ms, the tolerance below
    model() { python3 "$h" model "$j" "$1" "$2"; }
    near() { python3 -c 'import sys; sys.exit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) <= float(sys.argv[3]) else 1)' "$1" "$2" "${3:-0.0005}"; }

    # No points: the scalar, and the flat form is empty.
    echo '{"offset": 0.25, "aligned_at_secs": 30}' > "$j"
    near "$(model 0.25 5000)" 0.25 \
        || { echo "no points: expected the scalar, got $(model 0.25 5000)"; return 1; }
    [[ -z $(python3 "$h" flat "$j") ]] \
        || { echo "no points: flat output should be empty"; return 1; }
    [[ $(python3 "$h" nearest "$j" 5000) == 4970.0 ]] \
        || { echo "no points: nearest should fall back to aligned_at_secs"; return 1; }

    # Three collinear points: interpolated between, extrapolated beyond, and
    # the scalar plays no part.
    cat > "$j" <<'JSON'
{"offset": 9, "offset_points": [
  {"secs": 0,    "offset": 0.400, "extraction_revision": "fixed-target-preroll-v2"},
  {"secs": 2000, "offset": 0.300, "saved_by": "dual_compare.sh 1.0.0 mpv-nudge"},
  {"secs": 4000, "offset": 0.200, "saved_by": "dual_compare.sh 1.0.0 mpv-nudge"}]}
JSON
    near "$(model 9 1000)" 0.35 && near "$(model 9 3000)" 0.25 && near "$(model 9 6000)" 0.10 \
        || { echo "collinear points: got $(model 9 1000) $(model 9 3000) $(model 9 6000), expected 0.35 0.25 0.10"; return 1; }

    # Bend the middle point by three frames: the line is no longer trusted,
    # and the nearest node's own offset is used instead of a slope.
    python3 - "$j" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["offset_points"][1]["offset"] = 0.350
json.dump(d, open(sys.argv[1], "w"))
PY
    near "$(model 9 1000)" 0.400 && near "$(model 9 1500)" 0.350 && near "$(model 9 6000)" 0.200 \
        || { echo "bent middle point: got $(model 9 1000) $(model 9 1500) $(model 9 6000), expected the nearest node each time"; return 1; }

    # Points within 60 s and a frame of each other are one node; a legacy
    # blink point (no provenance) is ignored once any trusted point exists,
    # but stands alone when it is all there is.
    cat > "$j" <<'JSON'
{"offset": 9, "offset_points": [
  {"secs": 100, "offset": 5.0},
  {"secs": 1000, "offset": 0.300, "extraction_revision": "fixed-target-preroll-v2"},
  {"secs": 1030, "offset": 0.310, "saved_by": "dual_compare.sh 1.0.0 mpv-nudge"}]}
JSON
    near "$(model 9 100)" 0.305 \
        || { echo "legacy point beside trusted ones: got $(model 9 100), expected the trusted node 0.305"; return 1; }
    [[ $(python3 "$h" flat "$j") == "1000.000000:0.300000;1030.000000:0.310000" ]] \
        || { echo "flat: expected the two trusted points at full precision, got $(python3 "$h" flat "$j")"; return 1; }
    echo '{"offset": 9, "offset_points": [{"secs": 100, "offset": 5.0}]}' > "$j"
    near "$(model 9 100)" 5.0 \
        || { echo "a lone legacy point should still be used"; return 1; }

    # S-save: appends a stamped point, replaces one within 5 s, updates the
    # scalar and aligned_at, and leaves no temporary behind.
    cat > "$j" <<'JSON'
{"offset": 0.367026, "aligned_at_secs": 0, "aligned_by": "blink_compare.sh",
 "offset_points": [{"secs": 0, "offset": 0.367026, "extraction_revision": "fixed-target-preroll-v2"}]}
JSON
    python3 "$h" save "$j" 1662.03 0.2502 1.0.0 \
        && python3 "$h" save "$j" 5100.375 0.0334 1.0.0 \
        && python3 "$h" save "$j" 5103.0 0.0300 1.0.0 \
        || { echo "save failed"; return 1; }
    out=$(python3 - "$j" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(" ".join("%g:%g" % (p["secs"], p["offset"]) for p in d["offset_points"]),
      d["offset"], d["aligned_at_secs"], d["aligned_by"], d["offset_points"][-1]["saved_by"])
PY
)
    [[ $out == "0:0.367026 1662.03:0.2502 5103:0.03 0.03 5103.0 dual_compare.sh dual_compare.sh 1.0.0 mpv-nudge" ]] \
        || { echo "after three saves: $out"; return 1; }
    [[ ! -e $j.tmp ]] || { echo "save left alignment.json.tmp behind"; return 1; }
    near "$(model 9 3000)" 0.1646 0.0005 \
        || { echo "saved points do not interpolate: got $(model 9 3000) at 3000 s"; return 1; }
    [[ $(python3 "$h" nearest "$j" 5040) == 63.0 ]] \
        || { echo "nearest: expected 63.0 s to the 5103 s point, got $(python3 "$h" nearest "$j" 5040)"; return 1; }
    unset DUAL_RIGHT_FPS
}

# The side-by-side player carries its own copy of the model in Lua so seeks
# need no subprocess. Render the Lua the way the shell does (its heredoc is
# unquoted), lift the model block, and check it returns the same offset as
# the helper at many positions over seeded random point sets -- clustered,
# bent, and sparse alike. A drift between the two would make playback land
# somewhere other than where the shell said it started.
t_dual_offset_model_lua_mirrors_helper() {
    local d; d=$(workdir dual_offset_lua)
    lift_offset_helper "$d/helper.py" \
        || { echo "the offset helper could not be lifted from dual_compare.sh"; return 1; }
    { printf 'cat << LUAEOF\n'
      awk '/^cat > "\$LUA_SCRIPT" << LUAEOF$/{f=1; next} /^LUAEOF$/{f=0} f' \
          "$ROOT/compare/dual_compare.sh"
      printf 'LUAEOF\n'; } > "$d/render.sh"
    bash "$d/render.sh" > "$d/dual_sync.lua"
    awk '/^local CLUSTER_RADIUS = 60$/{f=1} /^local nudge_resid = 0$/{f=0} f' \
        "$d/dual_sync.lua" > "$d/model.lua"
    grep -q '^local function model_offset' "$d/model.lua" \
        || { echo "the Lua model block could not be lifted from the rendered script"; return 1; }
    cat > "$d/harness.lua" <<'LUA'
local flat, right_fps, scalar = arg[1], tonumber(arg[2]), tonumber(arg[3])
local frame_period, offset_secs = 1.0 / right_fps, scalar
os.getenv = function(k) if k == "DUAL_OFFSET_POINTS" then return flat end end
LUA
    cat "$d/model.lua" >> "$d/harness.lua"
    printf 'for i = 4, #arg do io.write(string.format("%%.6f\\n", model_offset(tonumber(arg[i])))) end\n' \
        >> "$d/harness.lua"
    python3 - "$d" <<'PY'
import json, os, random, subprocess, sys
d = sys.argv[1]; random.seed(7); bad = 0; n_checks = 0
for case in range(120):
    fps = random.choice([29.97, 59.94, 25.0]); pts = []
    base, slope = random.uniform(-2, 2), random.uniform(-2e-4, 2e-4)
    for _ in range(random.choice([0, 1, 2, 3, 3, 4, 6, 9])):
        secs = random.uniform(0, 7200); off = base + slope * secs + random.gauss(0, 0.5 / fps)
        if random.random() < 0.15: off += random.choice([-1, 1]) * random.uniform(0.05, 0.5)
        pts.append({"secs": round(secs, 3), "offset": round(off, 6), "saved_by": "test"})
        if random.random() < 0.3:
            pts.append({"secs": round(secs + random.uniform(-50, 50), 3),
                        "offset": round(off + random.gauss(0, 0.3 / fps), 6), "saved_by": "test"})
    scalar = round(random.uniform(-1, 1), 6)
    json.dump({"offset": scalar, "offset_points": pts}, open(f"{d}/case.json", "w"))
    env = dict(os.environ, DUAL_RIGHT_FPS=str(fps))
    run = lambda *a: subprocess.run(list(a), env=env, capture_output=True, text=True, check=True).stdout
    flat = run("python3", f"{d}/helper.py", "flat", f"{d}/case.json").strip()
    ts = [random.uniform(-100, 7500) for _ in range(6)]
    py = [run("python3", f"{d}/helper.py", "model", f"{d}/case.json", str(scalar), str(t)).strip() for t in ts]
    lua = run("texlua", f"{d}/harness.lua", flat, str(fps), str(scalar), *map(str, ts)).split()
    for t, a, b in zip(ts, py, lua):
        n_checks += 1
        if abs(float(a) - float(b)) > 1e-5:
            bad += 1; print(f"case {case} t={t:.1f}: helper {a} lua {b} points {flat}")
print(f"{n_checks} positions compared")
sys.exit(1 if bad else 0)
PY
}

t_read_offset_grammar() {
    local d; d=$(workdir read_offset)
    local tool pattern description value verdict

    for tool in compare/dual_compare.sh dv/dv_annotate.sh; do
        # The regex as it actually appears in the function, not a copy of it.
        pattern=$(awk '/^read_offset\(\) \{/,/^\}/' "$ROOT/$tool" \
            | sed -n 's/.*=~ \(\^[^ ]*\$\) \]\].*/\1/p')
        [[ -n $pattern ]] \
            || { echo "${tool##*/}: read_offset's pattern could not be located"
                 return 1; }
        while IFS='|' read -r description value verdict <&3; do
            if [[ $value =~ $pattern ]]; then
                [[ $verdict == accept ]] \
                    || { echo "${tool##*/}: $description '$value' was accepted"
                         return 1; }
            else
                [[ $verdict == refuse ]] \
                    || { echo "${tool##*/}: $description '$value' was refused"
                         return 1; }
            fi
        done 3<<CASES
whole seconds|0|accept
fractional|1.5|accept
negative offset|-0.75|accept
leading point|.5|accept
trailing point|45.|accept
leading zero|08|accept
placeholder|TIME|refuse
a bare sign|-|refuse
exponent|1e3|refuse
explicit plus|+5|refuse
not finite|inf|refuse
not a number|nan|refuse
python payload|0'),__import__('os').system('x')|refuse
CASES
    done
}

# dvd_transcode applies named profiles after bwdif, so the temporal denoise
# variant must follow the post-deinterlace cadence, and its defaults are
# enhance_video.sh's. These preflight runs are cancelled before encoding; their
# assembled filter chains and stated settings are the assertion.
t_dvd_transcode_profile_cadence() {
    local d; d=$(workdir dvd_profile_cadence interlaced.mpg)
    local tool="$ROOT/dvd_preservation/dvd_transcode.sh"
    local source="$d/interlaced.mpg"
    local out rc

    out=$(printf 'n' | "$tool" --profile balanced --mode0 --test "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dvd_transcode mode0 preflight failed: $out"; return 1; }
    grep -qF 'bwdif=mode=0' <<<"$out" \
        || { echo "mode0 preflight omitted bwdif mode 0: $out"; return 1; }
    grep -qF 'hqdn3d=2:2:6:6' <<<"$out" \
        || { echo "mode0 did not select the 30fps profile variant: $out"; return 1; }

    out=$(printf 'n' | "$tool" --profile balanced --mode1 --test "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dvd_transcode mode1 preflight failed: $out"; return 1; }
    grep -qF 'bwdif=mode=1' <<<"$out" \
        || { echo "mode1 preflight omitted bwdif mode 1: $out"; return 1; }
    grep -qF 'hqdn3d=2:2:3:3' <<<"$out" \
        || { echo "mode1 did not select the 60fps profile variant: $out"; return 1; }
    grep -qF 'drawbox=y=ih-8:h=8' <<<"$out" \
        || { echo "balanced did not mask the bottom 8 pixels by default: $out"; return 1; }

    # The defaults are enhance_video.sh's: field rate, CRF 20, preset slower,
    # and the bottom mask only with a cleanup profile.
    out=$(printf 'n' | "$tool" --test "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dvd_transcode default preflight failed: $out"; return 1; }
    grep -qF 'bwdif=mode=1' <<<"$out" \
        || { echo "the default is not field rate: $out"; return 1; }
    grep -qF 'CRF 20  |  preset slower' <<<"$out" \
        || { echo "the default is not CRF 20 with preset slower: $out"; return 1; }
    grep -qF 'drawbox' <<<"$out" && { echo "profile none masked the picture: $out"; return 1; }
    out=$(printf 'n' | "$tool" --profile dv --test "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dvd_transcode dv preflight failed: $out"; return 1; }
    grep -qF 'drawbox' <<<"$out" && { echo "profile dv masked the picture: $out"; return 1; }
    out=$(printf 'n' | "$tool" --mask 6 --test "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dvd_transcode --mask preflight failed: $out"; return 1; }
    grep -qF 'drawbox=y=ih-6:h=6' <<<"$out" \
        || { echo "--mask 6 with profile none was not applied: $out"; return 1; }
    out=$("$tool" --mask x "$source" 2>&1); rc=$?
    (( rc == 2 )) && grep -qF -- "--mask requires a non-negative whole number of pixels, not 'x'" <<<"$out" \
        || { echo "a non-numeric --mask was not refused as a usage error ($rc): $out"; return 1; }

    out=$("$tool" --interlaced --profile balanced "$source" 2>&1); rc=$?
    (( rc == 2 )) || { echo "conflicting --interlaced/profile options exited $rc: $out"; return 1; }
    grep -qF -- '--interlaced cannot be combined with --profile balanced' <<<"$out" \
        || { echo "profile conflict was not explained: $out"; return 1; }
    grep -qF -- "Try 'dvd_transcode.sh --help'" <<<"$out" \
        || { echo "profile conflict omitted the --help pointer: $out"; return 1; }
}

t_dvd_transcode_publication() {
    local d; d=$(workdir dvd_transcode_publication progressive.mp4)
    local tool="$ROOT/dvd_preservation/dvd_transcode.sh"
    local output="$d/copy with spaces.mp4" mkv="$d/copy with spaces.mkv"
    local out rc fault real_ffmpeg real_ffprobe unverified
    real_ffmpeg=$(command -v ffmpeg)
    real_ffprobe=$(command -v ffprobe)
    printf 'existing chaptered MP4\n' > "$output"
    printf 'existing chaptered MKV\n' > "$mkv"
    cp -- "$output" "$d/original-mp4"
    cp -- "$mkv" "$d/original-mkv"

    out=$(VIDEO_PRESERVATION_ROOT="$d/root" "$tool" "$d/progressive.mp4" \
        -o "$output" --both </dev/null 2>&1); rc=$?
    (( rc != 0 )) && [[ $out == *'use --force'* ]] || {
        echo "existing outputs were not refused before confirmation: $out"; return 1;
    }
    cmp -s "$output" "$d/original-mp4" && cmp -s "$mkv" "$d/original-mkv" || return 1
    [[ -z $(find "$d/root" -name run.json -print -quit 2>/dev/null) ]] || {
        echo "a refused encode left a run behind"; return 1;
    }
    # Declining at the prompt records nothing either.
    out=$(printf 'n\n' | VIDEO_PRESERVATION_ROOT="$d/declined-root" "$tool" \
        "$d/progressive.mp4" -o "$d/declined.mp4" --preset ultrafast 2>&1) || {
        echo "declining the prompt failed: $out"; return 1;
    }
    [[ -z $(find "$d/declined-root" -name run.json -print -quit 2>/dev/null) ]] || {
        echo "a declined encode left a run behind: $out"; return 1;
    }

    # Fail or interrupt after writing a partial candidate. Neither may touch
    # the old deliverables, even when replacement was explicitly requested.
    mkdir -p "$d/fault-tools"
    cat > "$d/fault-tools/ffmpeg" <<'SH'
#!/usr/bin/env bash
if [[ " $* " == *' -c:v libx264 '* ]]; then
    printf 'partial encode\n' > "${@: -1}"
    if [[ $ENCODE_FAULT == interrupt ]]; then kill -TERM "$PPID"; fi
    exit 73
fi
exec "$REAL_FFMPEG" "$@"
SH
    chmod +x "$d/fault-tools/ffmpeg"
    for fault in fail interrupt; do
        out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/root" \
            REAL_FFMPEG="$real_ffmpeg" ENCODE_FAULT="$fault" PATH="$d/fault-tools:$PATH" \
            "$tool" "$d/progressive.mp4" -o "$output" --both --force --preset ultrafast 2>&1); rc=$?
        (( rc != 0 )) || { echo "$fault encode passed: $out"; return 1; }
        cmp -s "$output" "$d/original-mp4" && cmp -s "$mkv" "$d/original-mkv" || {
            echo "$fault encode changed an existing deliverable"; return 1;
        }
        [[ -z $(find "$d" -type d -name '.dvd_transcode.*' -print -quit) ]] || {
            echo "$fault encode left a staging directory"; return 1;
        }
    done

    # A remux failure after a complete MP4 encode must not publish either file.
    rm -- "$d/fault-tools/ffmpeg"
    cat > "$d/fault-tools/mkvmerge" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == -o ]]; then
    printf 'partial remux\n' > "$2"
    exit 73
fi
exec "$REAL_MKVMERGE" "$@"
SH
    chmod +x "$d/fault-tools/mkvmerge"
    out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/root" \
        REAL_MKVMERGE="$(command -v mkvmerge)" PATH="$d/fault-tools:$PATH" \
        "$tool" "$d/progressive.mp4" -o "$output" --both --force --preset ultrafast 2>&1); rc=$?
    (( rc != 0 )) || { echo "partial remux passed: $out"; return 1; }
    cmp -s "$output" "$d/original-mp4" && cmp -s "$mkv" "$d/original-mkv" || {
        echo "failed remux replaced a deliverable"; return 1;
    }
    rm -- "$d/fault-tools/mkvmerge"

    # Fail validation after a real encode. Keep evidence outside final names.
    cat > "$d/fault-tools/ffprobe" <<'SH'
#!/usr/bin/env bash
if [[ " $* " == *'.dvd_transcode.'* && " $* " == *' -show_entries stream=duration '* ]]; then
    printf '999\n'
    exit 0
fi
exec "$REAL_FFPROBE" "$@"
SH
    chmod +x "$d/fault-tools/ffprobe"
    out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/root" \
        REAL_FFPROBE="$real_ffprobe" PATH="$d/fault-tools:$PATH" \
        "$tool" "$d/progressive.mp4" -o "$output" --force --preset ultrafast 2>&1); rc=$?
    (( rc != 0 )) || { echo "bad validation passed: $out"; return 1; }
    cmp -s "$output" "$d/original-mp4" && cmp -s "$mkv" "$d/original-mkv" || {
        echo "failed validation replaced a deliverable"; return 1;
    }
    unverified=$(find "$d/root" -name '*.mp4.unverified' -print -quit)
    [[ -n $unverified ]] || { echo "failed validation discarded the complete candidate: $out"; return 1; }
    ffprobe -v error "$unverified" || return 1

    # Successful --force publishes both complete containers, with readable modes.
    out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/root" "$tool" \
        "$d/progressive.mp4" -o "$output" --both --force --preset ultrafast 2>&1) || {
        echo "forced replacement failed: $out"; return 1;
    }
    ffprobe -v error "$output" && ffprobe -v error "$mkv" || return 1
    [[ $(stat -c %a "$output") == 644 && $(stat -c %a "$mkv") == 644 ]] || {
        echo "published outputs inherited private staging permissions"; return 1;
    }

    # MKV-only must not use or alter the existing sibling MP4 as an intermediate.
    cp -- "$output" "$d/kept-mp4"
    rm -- "$mkv"
    out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/mkv-root" "$tool" \
        "$d/progressive.mp4" -o "$mkv" --mkv-only --preset ultrafast 2>&1) || {
        echo "MKV-only failed beside an existing MP4: $out"; return 1;
    }
    cmp -s "$output" "$d/kept-mp4" || { echo "MKV-only altered its sibling MP4"; return 1; }
    ffprobe -v error "$mkv" || return 1
    [[ -z $(find "$d" -type d -name '.dvd_transcode.*' -print -quit) ]] || {
        echo "successful encode left staging directories"; return 1;
    }
    python3 - "$d/mkv-root" "$mkv" <<'PY' || return 1
import json, pathlib, sys
manifests = list(pathlib.Path(sys.argv[1]).rglob('run.json'))
assert len(manifests) == 1, manifests
assert json.loads(manifests[0].read_text())['videos'] == [sys.argv[2]]
PY

    # The default destination puts staging below the run itself. The completed
    # manifest must not discover a disposable intermediate or removed temp file.
    out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/default-root" "$tool" \
        "$d/progressive.mp4" --mkv-only --preset ultrafast 2>&1) || {
        echo "default MKV-only publication failed: $out"; return 1;
    }
    python3 - "$d/default-root" <<'PY' || return 1
import json, pathlib, sys
manifest, = pathlib.Path(sys.argv[1]).rglob('run.json')
data = json.loads(manifest.read_text())
assert data['finished'], data
media = set()
for entry in data['videos']:
    value = entry['path'] if isinstance(entry, dict) else entry
    path = manifest.parent / value
    assert path.is_file(), entry
    if path.suffix in {'.mp4', '.mkv'}:
        assert path.name == 'progressive.mkv', entry
        media.add(path.name)
assert media == {'progressive.mkv'}, data
assert not list(manifest.parent.rglob('.dvd_transcode.*'))
PY
}

# dvd_transcode.sh and dvd_rescue_encode.sh rebase the video to its first
# presented frame; a DVD recorder opens its audio before that frame, so audio
# left on ffmpeg's container-start rebase plays late by the lead. The fixture
# is an interlaced MPEG-PS whose tone begins at the instant of the first
# frame, 0.3 s after its audio starts: --interlaced (audio stream copy) is
# refused with the --aac remedy and creates nothing; --interlaced --aac and
# the default mode open loud, with the placement checks passing; the rescue
# encoder states the treatment in its plan and its scan copy opens loud too.
t_dvd_tools_audio_origin() {
    local d; d=$(workdir dvd_audio_origin)
    ffmpeg -v error -y -f lavfi -i 'aevalsrc=if(gte(t\,0.3)\,0.5*sin(2*PI*1000*t)\,0):s=48000:d=3' \
        -itsoffset 0.3 -f lavfi -i 'testsrc2=size=320x240:rate=30000/1001:duration=2.7' \
        -map 1:v -map 0:a -vsync 0 -vf 'setfield=tff' -flags +ildct+ilme -c:v mpeg2video -b:v 2M -g 15 \
        -c:a ac3 -b:a 192k -f vob "$d/lead.mpg" || { echo "could not build the fixture"; return 1; }
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=field_order -of default=nw=1:nk=1 "$d/lead.mpg") == tt ]] \
        || { echo "fixture is not flagged interlaced"; return 1; }
    opening_level() {   # mean level of the first 60 ms of audio, in dB
        ffmpeg -i "$1" -t 0.06 -map 0:a -af volumedetect -f null - 2>&1 | sed -n 's/.*mean_volume: \(-\?[0-9.]*\) dB/\1/p'
    }
    local out rc output level root="$d/root"
    mkdir -p "$root"

    out=$(cd "$d" && printf 'y\n' | VIDEO_PRESERVATION_ROOT="$root" "$ROOT/dvd_preservation/dvd_transcode.sh" \
        --interlaced lead.mpg 2>&1); rc=$?
    (( rc != 0 )) || { echo "--interlaced stream copy of leading audio was accepted: $out"; return 1; }
    grep -q 'Source audio starts 0.3[0-9]*s before the first video frame, and a bitstream' <<<"$out" \
        || { echo "copy refusal not explained: $out"; return 1; }
    grep -q 'Add --aac' <<<"$out" || { echo "copy refusal lacks the remedy: $out"; return 1; }
    [[ -z $(ls -A "$root" 2>/dev/null) ]] || { echo "refusal left a run directory"; return 1; }

    out=$(cd "$d" && printf 'y\n' | VIDEO_PRESERVATION_ROOT="$root" "$ROOT/dvd_preservation/dvd_transcode.sh" \
        --interlaced --aac --preset ultrafast --crf 30 lead.mpg 2>&1) \
        || { echo "--interlaced --aac encode failed: $out"; return 1; }
    grep -q '^  A/V start:  video 0.8[0-9]*s (first presented frame), audio 0.500000s -- audio leads by 0.3[0-9]*s' <<<"$out" \
        || { echo "lead not reported at probe time: $out"; return 1; }
    grep -q '^  Audio filter: atrim=start=0.3[0-9]*,asetpts=PTS-STARTPTS$' <<<"$out" \
        || { echo "audio filter not shown: $out"; return 1; }
    grep -q '^  A/V origin:    verified (audio starts at 0.000000s, with the picture at 0.000000s; limit [0-9.]* ms = 1 picture at ' <<<"$out" \
        || { echo "audio start not checked: $out"; return 1; }
    grep -q '^  A/V delay:     verified (1024 leading samples discarded: the AAC encoder.s delay)' <<<"$out" \
        || { echo "encoder delay not checked: $out"; return 1; }
    grep -q '^  A/V duration:  verified (audio ends at [0-9.]*s, 0.00[0-9]*s \(early\|late\) against the expected [0-9.]*s = source audio end [0-9.]*s - video origin 0.8[0-9]*s' <<<"$out" \
        || { echo "audio end not checked against the source: $out"; return 1; }
    grep -q '^  \[OK\] Audio keeps to the picture' <<<"$out" || { echo "audio check not passed: $out"; return 1; }
    output=$(find "$root" -name 'lead.mp4' -print -quit)
    [[ -n $output ]] || { echo "no MP4 produced: $out"; return 1; }
    level=$(opening_level "$output")
    awk -v l="$level" 'BEGIN { exit !(l > -20) }' \
        || { echo "--interlaced --aac output opens with ${level} dB: audio is late"; return 1; }

    rm -rf "$root"; mkdir -p "$root"
    out=$(cd "$d" && printf 'y\n' | VIDEO_PRESERVATION_ROOT="$root" "$ROOT/dvd_preservation/dvd_transcode.sh" \
        --mode0 --preset ultrafast --crf 30 lead.mpg 2>&1) \
        || { echo "default encode failed: $out"; return 1; }
    grep -q 'All sanity checks passed' <<<"$out" || { echo "default encode did not pass its checks: $out"; return 1; }
    output=$(find "$root" -name 'lead.mp4' -print -quit)
    level=$(opening_level "$output")
    awk -v l="$level" 'BEGIN { exit !(l > -20) }' \
        || { echo "default output opens with ${level} dB: audio is late"; return 1; }

    rm -rf "$root"; mkdir -p "$root"
    out=$(cd "$d" && VIDEO_PRESERVATION_ROOT="$root" "$ROOT/dvd_preservation/dvd_rescue_encode.sh" \
        --preset ultrafast --crf 30 lead.mpg 2>&1) || { echo "rescue encode failed: $out"; return 1; }
    grep -q '^  A/V origin         : source audio starts 0.3[0-9]*s before the first frame' <<<"$out" \
        || { echo "rescue plan does not state the treatment: $out"; return 1; }
    output=$(find "$root" -name 'lead_scan.mp4' -print -quit)
    [[ -n $output ]] || { echo "no scan copy produced: $out"; return 1; }
    # -avoid_negative_ts make_zero keeps the AAC start-up block and starts the
    # picture that much later, so the programme sound still starts with it.
    grep -q '^  A/V delay:     verified (none of the 1024 delay samples discarded, and the picture starts' <<<"$out" \
        || { echo "rescue scan copy's delay not checked: $out"; return 1; }
    grep -q '^  A/V duration:  verified' <<<"$out" || { echo "rescue scan copy's audio end not checked: $out"; return 1; }
    level=$(opening_level "$output")
    awk -v l="$level" 'BEGIN { exit !(l > -20) }' \
        || { echo "rescue scan copy opens with ${level} dB: audio is late"; return 1; }
    return 0
}

# ---------------------------------------------------------------- DV editing
# dv_split promises frame-boundary, byte-for-byte copies. Rejoining the parts
# is the assertion that actually proves it.
t_dv_split_lossless() {
    local d; d=$(workdir dv_split ntsc.dv)
    ( cd "$d" && timeout 60 "$ROOT/dv/dv_split.sh" --time 0.5 ntsc.dv >/dev/null 2>&1 ) \
        || { echo "dv_split failed"; return 1; }
    [[ -f $d/ntsc_part1.dv && -f $d/ntsc_part2.dv ]] || { echo "parts not produced"; return 1; }
    local a b total
    a=$(frames "$d/ntsc_part1.dv"); b=$(frames "$d/ntsc_part2.dv"); total=$(frames "$d/ntsc.dv")
    (( a + b == total )) || { echo "frames $a + $b != $total"; return 1; }
    cat "$d/ntsc_part1.dv" "$d/ntsc_part2.dv" > "$d/rejoined.dv"
    cmp -s "$d/ntsc.dv" "$d/rejoined.dv" || { echo "rejoined parts are not byte-identical"; return 1; }
    # Both parts keep the capture's file time, which says when the tape was
    # digitised; the split is not a new capture.
    touch -d '2001-02-03 04:05:06.789' "$d/ntsc.dv"
    rm -f -- "$d/ntsc_part1.dv" "$d/ntsc_part2.dv"
    ( cd "$d" && timeout 60 "$ROOT/dv/dv_split.sh" --time 0.5 ntsc.dv >/dev/null 2>&1 ) \
        || { echo "dv_split failed on the second run"; return 1; }
    local part
    for part in ntsc_part1.dv ntsc_part2.dv; do
        [[ $(stat -c %y "$d/$part") == "$(stat -c %y "$d/ntsc.dv")" ]] \
            || { echo "$part has the split's time, not the capture's: $(stat -c %y "$d/$part")"; return 1; }
    done
}

# dv_trim replaces its input, keeps a timestamped original alongside, and
# always writes the discarded segment(s).
#
# Writing the discarded segments is not optional and there is no flag to
# suppress it: they are the only record of what left the file. Once the trim
# is published the removed frames exist nowhere else, so a run that produced
# no preview would make the cut unreviewable -- which is the whole reason the
# operation is worth performing carefully.
t_dv_trim_keeps_original() {
    local d; d=$(workdir dv_trim ntsc.dv)
    local before; before=$(frames "$d/ntsc.dv")
    ( cd "$d" && timeout 60 "$ROOT/dv/dv_trim.sh" --start 0.2 ntsc.dv >/dev/null 2>&1 ) \
        || { echo "dv_trim failed"; return 1; }
    local after; after=$(frames "$d/ntsc.dv")
    (( after < before )) || { echo "not trimmed: $before -> $after frames"; return 1; }
    compgen -G "$d/ntsc_original_*.dv" >/dev/null \
        || { echo "no timestamped original retained"; return 1; }
    local kept; kept=$(frames "$(compgen -G "$d/ntsc_original_*.dv" | head -1)")
    (( kept == before )) || { echo "retained original has $kept frames, expected $before"; return 1; }

    # The discarded head must be written, and must be exactly the frames that
    # are no longer in the output -- not merely a file of some size.
    local preview="$d/ntsc_trim_preview_start.dv"
    [[ -f $preview ]] || { echo "the discarded head was not saved for review"; return 1; }
    local cut_frames=$(( before - after ))
    [[ $(( $(stat -c%s "$preview") / 120000 )) -eq $cut_frames ]] \
        || { echo "the saved head is $(( $(stat -c%s "$preview") / 120000 )) frames, expected $cut_frames"; return 1; }
    # And it must be the actual discarded bytes: the head of the original.
    local orig; orig=$(compgen -G "$d/ntsc_original_*.dv" | head -1)
    [[ $(head -c $(( cut_frames * 120000 )) "$orig" | sha256sum) == $(sha256sum <"$preview") ]] \
        || { echo "the saved head is not the bytes that were removed"; return 1; }

    cp -- "$orig" "$d/linked-target.dv"
    ln -s linked-target.dv "$d/linked.dv"
    local target_before; target_before=$(sha256sum "$d/linked-target.dv")
    (cd "$d" && timeout 60 "$ROOT/dv/dv_trim.sh" --start 0.2 linked.dv >/dev/null 2>&1) \
        || { echo "trimming a linked DV source failed"; return 1; }
    [[ $(frames "$d/linked.dv") == "$after" ]] \
        && [[ $(sha256sum "$d/linked-target.dv") == "$target_before" ]] \
        || { echo "linked trim changed the source or produced the wrong frame count"; return 1; }

    # There is no way to turn this off.
    local out rc
    out=$( cd "$d" && timeout 60 "$ROOT/dv/dv_trim.sh" --start 0.2 --no-save-trimmed ntsc.dv 2>&1 ); rc=$?
    (( rc != 0 )) || { echo "a flag to suppress the discarded segments was accepted"; return 1; }
    grep -qF 'Unknown option' <<<"$out" \
        || { echo "suppressing the previews failed for some other reason: $(head -1 <<<"$out")"; return 1; }
}

# ---------------------------------------------------------------- comparison
# The exact-cut-frame tool behind dv_trim.sh's --start/--end. Its whole reason
# for existing is that mpv's OSD is a couple of frames loose, so the pts values
# it prints must be exact and must belong to real frames: a table that is close
# is worse than no table, because dv_trim.sh takes it literally.
t_extract_boundary_frames() {
    local d; d=$(workdir boundary_frames ntsc.dv)
    local tool="$ROOT/dv/extract_boundary_frames.sh"
    local before; before=$(sha256sum <"$d/ntsc.dv")

    local out rc
    out=$( cd "$d" && timeout 60 "$tool" --center 0.5 --frames 5 ntsc.dv 2>&1 ); rc=$?
    (( rc == 0 )) || { echo "extraction failed: $out"; return 1; }

    # The disposable output directory is named in the tool's own help, so the
    # test asserts the documented location rather than guessing.
    local frames="/tmp/boundary_frames"
    [[ $(find "$frames" -maxdepth 1 -name 'frame_*.png' | wc -l) -eq 5 ]] \
        || { echo "expected 5 extracted frames"; return 1; }
    local first; first=$(ls "$frames"/frame_*.png | head -n 1)
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of default=nw=1:nk=1 "$first" | paste -sd, -) == '720,480' ]] \
        || { echo "an extracted frame is not a full NTSC DV frame"; return 1; }

    # The requested centre lands on a real frame, and the rows step by exactly
    # one NTSC frame. Both are what make a pts safe to hand to dv_trim.sh.
    # The requested centre must BE the centre row, not merely appear somewhere in
    # the window, and it must be a real frame's exact pts.
    grep -Eq '^frame_0003\.png[[:space:]]+0\.500500[[:space:]]' <<<"$out" \
        || { echo "the centre row is not the requested frame's exact pts: $out"; return 1; }
    # One NTSC frame is 1001/30000 = 0.033366667 s. Printing rounds to six
    # places, so consecutive differences can only be 0.033366 or 0.033367; a
    # band wider than that rounding would accept a real cadence error, which is
    # exactly what this table must never contain.
    awk '/^frame_[0-9]+\.png/ {
             if (prev != "") { d = $2 - prev; if (d < 0.0333655 || d > 0.0333675) bad = 1 }
             prev = $2
         }
         END { exit bad ? 1 : 0 }' <<<"$out" \
        || { echo "rows are not exactly one NTSC frame apart"; return 1; }

    # It reports; it must never touch the capture it read.
    [[ $(sha256sum <"$d/ntsc.dv") == "$before" ]] \
        || { echo "the capture was modified"; return 1; }

    out=$( cd "$d" && timeout 60 "$tool" --frames 5 ntsc.dv 2>&1 ); rc=$?
    (( rc == 2 )) || { echo "a missing --center exited $rc, expected 2"; return 1; }
    out=$( cd "$d" && timeout 60 "$tool" --center 0.5 absent.dv 2>&1 ); rc=$?
    (( rc != 0 )) || { echo "a missing input was accepted"; return 1; }
}

t_compare_dv_identical() {
    local d; d=$(workdir cmp_same ntsc.dv)
    local out; out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/ntsc.dv" "$d/ntsc.dv" 2>&1)
    grep -q 'byte-for-byte identical' <<<"$out" || { echo "no identical verdict"; return 1; }

    # Wrapping raw DV in AVI changes the file/container bytes but must leave the
    # extracted DV payload identical. This is the tool's central distinction.
    ffmpeg -v error -y -i "$d/ntsc.dv" -map 0 -r 30000/1001 -c copy "$d/wrapped.avi" \
        || { echo "could not build AVI-wrapped DV"; return 1; }
    out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/ntsc.dv" "$d/wrapped.avi" 2>&1) \
        || { echo "raw-DV versus AVI comparison failed"; return 1; }
    grep -q 'Files differ at the container/file level' <<<"$out" \
        || { echo "container difference was not reported"; return 1; }
    grep -q 'Extracted DV payloads are byte-for-byte identical' <<<"$out" \
        || { echo "identical DV payload was not recognized across containers"; return 1; }
    grep -q 'LOSSLESS DV MATCH' <<<"$out" \
        || { echo "no lossless cross-container verdict"; return 1; }
}
# compare_dv_data.sh and render_dropped_frames.py read the DV stream through
# the data muxer, which, unlike the DV muxer, writes packets of any codec. So
# each has to check the codec itself: without that, an H.264 file compared
# with itself reported "AVI-to-DV stream-copy verification PASSED".
# audit_dv_audio.sh --drift: each file's audio drift, read from its AAUX packs.
# The fixture's audio keeps to the picture (FFmpeg writes exact counts); a
# file with no DV audio packs cannot be read and fails the audit.
t_audit_dv_audio_drift() {
    local d; d=$(workdir audit_drift ntsc.dv progressive.mkv)
    local tool="$ROOT/dv/audit_dv_audio.sh" failures=() out rc
    out=$("$tool" --drift "$d/ntsc.dv" 2>&1); rc=$?
    (( rc == 0 )) || failures+=("--drift on a DV failed (exit $rc): $out")
    grep -qF "DRIFT: $d/ntsc.dv" <<<"$out" || failures+=("no drift section for the DV: $out")
    grep -qF "48000 Hz, keeps to the picture" <<<"$out" || failures+=("the fixture's exact counts were not recognised: $out")
    grep -qF "+0.0 ms at the end" <<<"$out" || failures+=("the fixture's offset was not zero: $out")
    out=$("$tool" "$d/ntsc.dv" 2>&1); rc=$?
    grep -q "DRIFT" <<<"$out" && failures+=("drift was read without --drift")
    out=$("$tool" --drift "$d/progressive.mkv" 2>&1); rc=$?
    (( rc == 2 )) && grep -qF "could not be read" <<<"$out" && grep -qF "not a DV stream (video codec 'h264'" <<<"$out" \
        || failures+=("video that is not DV did not fail the drift read as not DV (exit $rc): $out")
    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# verify_dv_against_avi.py: the check an AVI is deleted on. It must pass a DV
# cut from the AVI however it was trimmed or split, catch any picture or audio
# change, ignore the subcode the DV muxer regenerates, name every AVI frame no
# DV holds, and allow a repaired frame only for the file it names, only where
# just its picture differs, and never where no repair shows.
t_verify_dv_against_avi() {
    local d; d=$(workdir verify_dv_avi ntsc.dv progressive.mkv)
    local tool="$ROOT/dv/verify_dv_against_avi.py" failures=() out rc
    ffmpeg -v error -y -i "$d/ntsc.dv" -map 0:v:0 -r 30000/1001 -c copy "$d/src.avi" \
        || { echo "could not build the DV AVI fixture"; return 1; }
    local n=$(( $(stat -c%s "$d/ntsc.dv") / 120000 ))
    (( n >= 20 )) || { echo "fixture too short: $n frames"; return 1; }
    local cut=$(( n / 2 ))
    dd if="$d/ntsc.dv" of="$d/trimmed.dv" bs=120000 skip=5 status=none
    dd if="$d/ntsc.dv" of="$d/part1.dv" bs=120000 count="$cut" status=none
    dd if="$d/ntsc.dv" of="$d/part2.dv" bs=120000 skip="$cut" status=none
    dd if="$d/ntsc.dv" of="$d/one.dv" bs=120000 skip=5 count=1 status=none
    flip() {  # flip FILE FRAME OFFSET_IN_FRAME OUT
        cp -- "$1" "$4"
        python3 -c 'import sys; p,f,o=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]); b=bytearray(open(p,"rb").read()); b[f*120000+o]^=1; open(p,"wb").write(b)' \
            "$4" "$2" "$3"
    }
    expect() {  # expect LABEL RC PATTERN -- ARGS...
        local label=$1 want=$2 pattern=$3; shift 4
        out=$("$tool" "$@" 2>&1); rc=$?
        (( rc == want )) || failures+=("$label: exit $rc, expected $want: $(tail -2 <<<"$out")")
        grep -qE -- "$pattern" <<<"$out" || failures+=("$label: output lacked /$pattern/: $(tail -2 <<<"$out")")
    }
    expect "a whole unwrap" 0 "PASS  AVI: all $n frames are in the DVs" -- "$d/src.avi" "$d/ntsc.dv"
    expect "a split, in order" 0 "PASS  part2.dv: $(( n - cut )) frames, starting at AVI frame $cut" -- \
        "$d/src.avi" "$d/part1.dv" "$d/part2.dv"
    # A trimmed head exists only in the AVI: named, and a failure unless accepted.
    # The fixture is a moving test pattern with a tone: its head has picture and sound.
    expect "a head trim" 1 "FAIL  AVI: $n frames; in no DV, so only in the AVI: head 0-4 \(5 frames: 0 flat, 0 silent; picture or sound at 0-4\)" -- \
        "$d/src.avi" "$d/trimmed.dv"
    expect "a head trim, accepted" 0 "PASS  AVI: $n frames; in no DV, accepted: head 0-4" -- \
        --accept-uncovered "$d/src.avi" "$d/trimmed.dv"
    expect "one frame of the AVI" 1 "FAIL  AVI: .*head 0-4 .*tail 6-$(( n - 1 ))" -- "$d/src.avi" "$d/one.dv"
    # A tail of blank picture and digital silence is described as such.
    ffmpeg -v error -y -f lavfi -i "color=c=gray:s=720x480:r=30000/1001" -f lavfi -i "anullsrc=r=48000:cl=stereo" \
        -t 0.3337 -c:v dvvideo -pix_fmt yuv411p -c:a pcm_s16le -f dv "$d/flat.dv" \
        && cat "$d/ntsc.dv" "$d/flat.dv" >"$d/long.dv" \
        && ffmpeg -v error -y -f dv -i "$d/long.dv" -map 0:v:0 -r 30000/1001 -c copy "$d/long.avi" \
        || failures+=("could not build the flat-tail fixture")
    local m=$(( $(stat -c%s "$d/flat.dv") / 120000 ))
    expect "a flat silent tail" 0 "tail $n-$(( n + m - 1 )) \($m frames: $m flat, $m silent; all flat and silent\)" -- \
        --accept-uncovered "$d/long.avi" "$d/ntsc.dv"
    # Offsets within a frame: block 1 is subcode, block 6 audio, block 100 video.
    flip "$d/ntsc.dv" 3 $(( 1 * 80 + 40 )) "$d/subcode.dv"
    expect "a subcode change" 0 "PASS  subcode.dv" -- "$d/src.avi" "$d/subcode.dv"
    flip "$d/ntsc.dv" 3 $(( 100 * 80 + 40 )) "$d/picture.dv"
    expect "a picture change" 1 "FAIL  picture.dv: frames differing in video 1 \(first: 3\)" -- \
        "$d/src.avi" "$d/picture.dv"
    expect "an allowed repair" 0 "frame\(s\) 3 differ in video only, as allowed" -- \
        --allow-frames "$d/picture.dv=3" "$d/src.avi" "$d/picture.dv"
    expect "an allowed repair that is not there" 1 "FAIL  ntsc.dv: allowed frame\(s\) 3 match the AVI" -- \
        --allow-frames "$d/ntsc.dv=3" "$d/src.avi" "$d/ntsc.dv"
    flip "$d/ntsc.dv" 3 $(( 6 * 80 + 40 )) "$d/audio.dv"
    expect "an audio change" 1 "FAIL  audio.dv: frames differing in audio 1" -- "$d/src.avi" "$d/audio.dv"
    expect "an allowed frame's audio" 1 "FAIL  audio.dv: .*frames differing in audio 1" -- \
        --allow-frames "$d/audio.dv=3" "$d/src.avi" "$d/audio.dv"
    # Two files of one name: an allowance belongs to the path it names.
    mkdir -p "$d/a" "$d/b"
    cp -- "$d/part1.dv" "$d/a/part.dv"
    flip "$d/part2.dv" 1 $(( 100 * 80 + 40 )) "$d/b/part.dv"
    expect "an allowance for another file of the same name" 1 "FAIL  part.dv: frames differing in video 1" -- \
        --allow-frames "$d/a/part.dv=1" "$d/src.avi" "$d/a/part.dv" "$d/b/part.dv"
    head -c $(( 3 * 120000 + 7 )) "$d/ntsc.dv" >"$d/truncated.dv"
    expect "a truncated DV" 1 "FAIL  truncated.dv: not a whole number of frames" -- "$d/src.avi" "$d/truncated.dv"
    expect "DVs listed out of order" 1 "FAIL  part1.dv: not found in the AVI" -- "$d/src.avi" "$d/part2.dv" "$d/part1.dv"
    expect "video that is not DV" 1 "expected 'dvvideo'" -- "$d/progressive.mkv" "$d/ntsc.dv"
    expect "an allowance for a file not given" 2 "not one of the DVs given" -- \
        --allow-frames "$d/other.dv=3" "$d/src.avi" "$d/ntsc.dv"
    # A read that fails after the last frame, or leaves a packet out, hands back
    # frames that all match; neither may pass. The stubs stand in for ffmpeg's
    # read of the AVI only.
    mkdir -p "$d/fail_bin" "$d/drop_bin"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      printf '[[ " $* " == *" -f data "* ]] || exec "$REAL" "$@"\n"$REAL" "$@"; exit 1\n'; } >"$d/fail_bin/ffmpeg"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      printf '[[ " $* " == *" -f data "* ]] || exec "$REAL" "$@"\n"$REAL" "$@" | head -c %d\n' $(( (n - 1) * 120000 )); } >"$d/drop_bin/ffmpeg"
    chmod +x "$d/fail_bin/ffmpeg" "$d/drop_bin/ffmpeg"
    out=$(PATH="$d/fail_bin:$PATH" "$tool" "$d/src.avi" "$d/ntsc.dv" 2>&1); rc=$?
    (( rc == 1 )) && grep -qF 'FAIL  AVI: ffmpeg exited 1 while reading the AVI' <<<"$out" \
        && grep -qF 'FAIL  ntsc.dv: not verified' <<<"$out" && ! grep -q '^PASS' <<<"$out" \
        || failures+=("a failed AVI read passed: $out")
    out=$(PATH="$d/drop_bin:$PATH" "$tool" --accept-uncovered "$d/src.avi" "$d/part1.dv" 2>&1); rc=$?
    (( rc == 1 )) && grep -qF "FAIL  AVI: read $(( n - 1 )) frames, but the AVI's index holds $n" <<<"$out" \
        || failures+=("an AVI read short by a frame passed: $out")
    # The source's frame count must be known: from a container's index, or a
    # raw DV's size. A container without one fails closed.
    expect "a raw DV as the source" 0 "PASS  AVI: all $cut frames are in the DVs" -- "$d/part1.dv" "$d/part1.dv"
    ffmpeg -v error -y -i "$d/ntsc.dv" -map 0:v:0 -c copy "$d/src.mkv" \
        || failures+=("could not build the DV-in-MKV fixture")
    if [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of default=nw=1:nk=1 "$d/src.mkv") == N/A ]]; then
        expect "a source with no frame count" 1 "FAIL  AVI: its frame count is not recorded" -- "$d/src.mkv" "$d/ntsc.dv"
    else
        failures+=("the MKV fixture records a frame count, so the fail-closed case is not exercised")
    fi
    out=$("$tool" --accept-uncovered --json "$d/result.json" "$d/src.avi" "$d/trimmed.dv" 2>&1); rc=$?
    [[ $rc == 0 ]] && python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))
u = r["uncovered"]
assert [(x["first"], x["last"], x["where"]) for x in u] == [(0, 4, "head")] and r["uncovered_accepted"]
assert u[0]["frames"] == 5 and u[0]["flat"] == 0 and u[0]["active"] == [0, 4]
assert r["dvs"][0]["avi_start"] == 5 and r["dvs"][0]["compared"] == r["dvs"][0]["dv_frames"]' \
        "$d/result.json" || failures+=("--json did not record the result: $out")
    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

t_dv_readers_refuse_non_dv() {
    local d; d=$(workdir dv_readers_non_dv progressive.mkv ntsc.dv)
    local failures=() out rc
    out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/progressive.mkv" "$d/progressive.mkv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("compare_dv_data.sh accepted H.264 as DV")
    grep -qF "expected 'dvvideo'" <<<"$out" || failures+=("compare_dv_data.sh did not name the codec")
    grep -qF 'verification PASSED' <<<"$out" && failures+=("compare_dv_data.sh reported a DV verification for H.264")
    out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/ntsc.dv" "$d/progressive.mkv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("compare_dv_data.sh accepted H.264 as the second input")
    out=$(cd "$ROOT/dv" && timeout 120 python3 -c '
import sys, render_dropped_frames as r
r.read_from_capture(sys.argv[1], [0], 120000)' "$d/progressive.mkv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("render_dropped_frames.py read H.264 as DV frames")
    grep -qF "expected 'dvvideo'" <<<"$out" || failures+=("render_dropped_frames.py did not name the codec")
    out=$(cd "$ROOT/dv" && timeout 120 python3 -c '
import sys, render_dropped_frames as r
print(len(r.read_from_capture(sys.argv[1], [0], 120000)))' "$d/ntsc.dv" 2>&1); rc=$?
    [[ $rc == 0 && $out == 1 ]] || failures+=("render_dropped_frames.py no longer reads real DV: $out")
    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}
t_compare_dv_different() {
    local d; d=$(workdir cmp_diff ntsc.dv)
    ( cd "$d" && timeout 60 "$ROOT/dv/dv_split.sh" --time 0.5 ntsc.dv >/dev/null 2>&1 )
    local out; out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/ntsc.dv" "$d/ntsc_part1.dv" 2>&1)
    # Assert the PAYLOAD verdict, not the word "differ": the cross-container
    # case also reports a container-level difference while the DV payload is
    # identical, so a bare match would pass even if the payload comparison
    # wrongly reported these two as the same.
    grep -q 'Extracted DV payloads differ' <<<"$out" \
        || { echo "payload difference not reported"; return 1; }
}
t_compare_streams_identical() {
    local d; d=$(workdir str_same progressive.mp4)
    timeout 120 "$ROOT/compare/compare_encoded_streams.sh" \
        "$d/progressive.mp4" "$d/progressive.mp4" >/dev/null 2>&1 \
        || { echo "identical files reported as differing"; return 1; }
}
t_compare_streams_reencoded() {
    local d; d=$(workdir str_diff progressive.mp4)
    ffmpeg -hide_banner -loglevel error -y -i "$d/progressive.mp4" \
        -c:v libx264 -preset ultrafast -crf 35 -c:a copy "$d/reencoded.mp4" 2>/dev/null
    if timeout 120 "$ROOT/compare/compare_encoded_streams.sh" \
        "$d/progressive.mp4" "$d/reencoded.mp4" >/dev/null 2>&1; then
        echo "re-encoded stream reported as identical"; return 1
    fi
}

# compare_dv_frame_bytes maps byte offsets to frames and DIF sections without
# decoding, so the tests corrupt known blocks and assert the exact listing:
# frame 7 gets three video blocks (one of them at three bytes) and one audio
# block; frame 20 gets its header, one subcode, and one VAUX block. Frame 0 is
# included because an uninitialised frame index would silently drop it.
t_compare_dv_frame_bytes_identical() {
    local d; d=$(workdir dvbytes_same ntsc.dv)
    local out; out=$(timeout 120 "$ROOT/compare/compare_dv_frame_bytes.sh" \
        "$d/ntsc.dv" "$d/ntsc.dv" 2>&1) \
        || { echo "identical files did not exit 0"; return 1; }
    grep -q '^Differing frames: none' <<<"$out" || { echo "identical files not reported as such"; return 1; }
}
t_compare_dv_frame_bytes_differing() {
    local d; d=$(workdir dvbytes_diff ntsc.dv)
    python3 - "$d/ntsc.dv" "$d/altered.dv" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read())
def poke(frame, block, count=1):
    for i in range(count):
        data[frame * 120000 + block * 80 + 10 + i] ^= 0xFF
poke(0, 7)                       # video block in sequence 0
poke(7, 7, 3); poke(7, 8); poke(7, 9)   # three video blocks
poke(7, 6)                       # the audio block preceding them
poke(20, 0); poke(20, 1); poke(20, 3)   # header, subcode, VAUX
open(sys.argv[2], "wb").write(data)
PY
    local out rc
    out=$(timeout 120 "$ROOT/compare/compare_dv_frame_bytes.sh" --report "$d/report.tsv" \
        "$d/ntsc.dv" "$d/altered.dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "expected exit 1, got $rc"; return 1; }
    local listed; listed=$(grep -E '^[0-9]+  ' <<<"$out" | awk '{print $1}' | paste -sd,)
    [[ "$listed" == "0,7,20" ]] || { echo "listed frames '$listed', expected 0,7,20"; return 1; }
    grep -q '^7  00:00:00.234  6 bytes  video:3 audio:1 subcode:0 vaux:0 header:0$' <<<"$out" \
        || { echo "frame 7 section counts wrong"; return 1; }
    grep -q '^20  00:00:00.667  3 bytes  video:0 audio:0 subcode:1 vaux:1 header:1$' <<<"$out" \
        || { echo "frame 20 section counts wrong"; return 1; }
    grep -q '^Differing frames: 3$' <<<"$out" || { echo "summary count wrong"; return 1; }
    [[ $(grep -c -v '^frame' "$d/report.tsv") -eq 3 ]] || { echo "report.tsv row count wrong"; return 1; }
    # --max stops the listing early and says so.
    out=$(timeout 120 "$ROOT/compare/compare_dv_frame_bytes.sh" --max 1 \
        "$d/ntsc.dv" "$d/altered.dv" 2>&1) && { echo "--max run did not exit 1"; return 1; }
    grep -q '^Differing frames: 1 (listing stopped at --max 1)$' <<<"$out" \
        || { echo "--max truncation not reported"; return 1; }
}
t_compare_dv_frame_bytes_length() {
    local d; d=$(workdir dvbytes_len ntsc.dv)
    head -c $((120000 * 25)) "$d/ntsc.dv" > "$d/short.dv"
    local out rc
    out=$(timeout 120 "$ROOT/compare/compare_dv_frame_bytes.sh" "$d/ntsc.dv" "$d/short.dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "expected exit 1 for unequal lengths, got $rc"; return 1; }
    grep -q '^Differing frames: none' <<<"$out" || { echo "common frames should be identical"; return 1; }
    grep -q '^Only in first:    5 frames (25..29)$' <<<"$out" || { echo "extra frames not reported"; return 1; }
}

# compare_reencode.sh judges whether two encodes of one source differ only
# around a repair. Two x264 encodes of the interlaced fixture, identical except
# that one paints the top of output frame 45, must differ from x264's lookahead
# before that frame to the end of the GOP after its own, all but the IDR
# between them, and nowhere else; a window that excludes part of that range
# must fail; declining a prompt exits 3.
t_compare_reencode_window() {
    local d; d=$(workdir reencode interlaced_long.mpg)
    local common=(-c:v libx264 -preset veryfast -crf 23 -threads 4 -g 30 -c:a aac -b:a 96k)
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -vf "bwdif=mode=1,format=yuv420p" "${common[@]}" "$d/old.mp4" \
        || { echo "could not make the reference encode"; return 1; }
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" \
        -vf "bwdif=mode=1,drawbox=y=0:h=100:color=red:t=fill:enable='eq(n\\,45)',format=yuv420p" \
        "${common[@]}" "$d/new.mp4" || { echo "could not make the altered encode"; return 1; }
    local out rc
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.7508 --window 40:60 \
        --psnr-crop 720:380:0:100 --work-dir "$d/pass" "$d/old.mp4" "$d/new.mp4" 2>&1); rc=$?
    (( rc == 0 )) || { echo "expected PASS (exit 0), got $rc: $out"; return 1; }
    grep -q '^x264 SEI:  identical' <<<"$out" || { echo "identical SEI not recognised: $out"; return 1; }
    grep -q '^Audio:     1 stream(s), every compressed payload identical' <<<"$out" || { echo "identical audio not recognised"; return 1; }
    grep -q '^Window:    all differing frames lie within 5..105 (00:00:00.083 to 00:00:01.752)$' <<<"$out" || { echo "window verdict wrong: $out"; return 1; }
    # Which frames a lossy re-encode changes depends on the machine: x264 can
    # encode the same input differently elsewhere. So these lines are checked
    # for their form and for agreeing with each other; the lossless pair
    # below checks exact frames.
    python3 - "$out" <<'PY' || return 1
import re, sys
out = sys.argv[1]
def secs(tc):
    h, m, s = tc.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)
def at(frame, tc):
    return abs(secs(tc) - frame * 1001 / 60000) <= 0.0005 + 1e-9
line = re.search(r"^Ranges:    (.*)$", out, re.M)
ranges = []
for item in line.group(1).split(", ") if line else []:
    run = re.fullmatch(r"(\d+)-(\d+) \((\S+) to (\S+)\)", item)
    one = re.fullmatch(r"(\d+) \((\S+)\)", item)
    if run and at(int(run.group(1)), run.group(3)) and at(int(run.group(2)), run.group(4)):
        ranges.append((int(run.group(1)), int(run.group(2))))
    elif one and at(int(one.group(1)), one.group(2)):
        ranges.append((int(one.group(1)),) * 2)
    else:
        raise SystemExit(f"range {item!r} is not frames with their viewing times: " + out)
if not ranges or any(b < a for a, b in ranges) or any(n[0] <= p[1] + 1 for p, n in zip(ranges, ranges[1:])):
    raise SystemExit("the ranges are missing, overlap or are out of order: " + out)
if not any(a <= 45 <= b for a, b in ranges) or ranges[0][0] < 5 or ranges[-1][1] > 105:
    raise SystemExit("the ranges do not hold the repair inside the window: " + out)
count = sum(b - a + 1 for a, b in ranges)
if not re.search(rf"^Frames:    {count} differ, spanning {ranges[0][0]}\.\.{ranges[-1][1]} ", out, re.M):
    raise SystemExit("the Frames line does not match the ranges: " + out)
# The PSNR crop leaves out the painted rows, so a frame that differs only
# there measures as identical.
m = re.search(r"^Measured:  101 frames; (\d+) identical; (\d+) differ$", out, re.M)
if not m or int(m.group(1)) + int(m.group(2)) != 101 or not 1 <= int(m.group(2)) <= count:
    raise SystemExit("the PSNR pass did not cover the window: " + out)
m = re.search(rf"^Inside:    {m.group(2)} differing frame\(s\) between (\S+) and (\S+); "
              r"lowest [0-9.]+ dB at (\S+) \(frame (\d+)\)", out, re.M)
named = [(int(m.group(4)), m.group(3))] if m else []
if m:
    named += [(round(secs(tc) * 60000 / 1001), tc) for tc in m.group(1, 2)]
if not named or not all(at(f, tc) and any(a <= f <= b for a, b in ranges) for f, tc in named):
    raise SystemExit("the PSNR line does not name differing frames at their viewing times: " + out)
PY
    # Lossless encodes change exactly the painted frames on any machine, so
    # this pair checks the ranges themselves: a run of frames and a single one.
    local lossless=(-c:v libx264 -preset veryfast -qp 0 -threads 4 -g 30 -c:a aac -b:a 96k)
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -vf "bwdif=mode=1,format=yuv420p" \
        "${lossless[@]}" "$d/lossless_old.mp4" \
        && ffmpeg -v error -y -i "$d/interlaced_long.mpg" \
            -vf "bwdif=mode=1,drawbox=y=0:h=100:color=red:t=fill:enable='between(n\\,44\\,46)+eq(n\\,50)',format=yuv420p" \
            "${lossless[@]}" "$d/lossless_new.mp4" \
        || { echo "could not make the lossless encodes"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.7508 --window 40:60 \
        --work-dir "$d/lossless" "$d/lossless_old.mp4" "$d/lossless_new.mp4" 2>&1); rc=$?
    (( rc == 0 )) || { echo "expected PASS (exit 0) for the lossless pair, got $rc: $out"; return 1; }
    grep -q '^Frames:    4 differ, spanning 44..50 = 00:00:00.734 to 00:00:00.851 (7 positions, 0.1 s)$' <<<"$out" \
        && grep -q '^Ranges:    44-46 (00:00:00.734 to 00:00:00.767), 50 (00:00:00.834)$' <<<"$out" \
        && grep -q '^Measured:  101 frames; 97 identical; 4 differ$' <<<"$out" \
        || { echo "the lossless pair's differing frames are not 44-46 and 50 with their times: $out"; return 1; }
    [[ -s $d/pass/summary.txt && -s $d/pass/frames.tsv && -s $d/pass/psnr.log ]] || { echo "reports missing"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.7508 --window 2:2 \
        --work-dir "$d/fail" "$d/old.mp4" "$d/new.mp4" 2>&1); rc=$?
    (( rc == 1 )) || { echo "expected FAIL (exit 1) for a too-small window, got $rc"; return 1; }
    grep -q 'OUTSIDE 43..47' <<<"$out" || { echo "frames outside the window not reported: $out"; return 1; }
    # The default window must reach the second IDR after a repair: with x264's
    # own 250-frame GOPs, a repair can change frames to the end of the GOP
    # after its own, more than 400 frames later. Lossless 900-frame encodes
    # changed at the repair (frame 50) and 410 frames after it pass without
    # --window; one changed 610 frames after it does not. A generated source
    # keeps every frame; a looped one loses frames at the seams.
    local lossless_gop=(-c:v libx264 -preset veryfast -qp 0 -threads 4 -c:a aac -b:a 96k) late
    local long_src=(-f lavfi -i "testsrc2=size=720x480:rate=60000/1001:duration=15"
        -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=15")
    ffmpeg -v error -y "${long_src[@]}" -vf "format=yuv420p" \
        "${lossless_gop[@]}" "$d/long_old.mp4" || { echo "could not make the 900-frame encode"; return 1; }
    for late in 460 660; do
        ffmpeg -v error -y "${long_src[@]}" \
            -vf "drawbox=y=0:h=100:color=red:t=fill:enable='eq(n\\,50)+eq(n\\,$late)',format=yuv420p" \
            "${lossless_gop[@]}" "$d/long_new_$late.mp4" || { echo "could not make the 900-frame encode changed at $late"; return 1; }
    done
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.8342 \
        --work-dir "$d/default_window" "$d/long_old.mp4" "$d/long_new_460.mp4" 2>&1); rc=$?
    (( rc == 0 )) && grep -q '^Ranges:    50 (00:00:00.834), 460 (00:00:07.674)$' <<<"$out" \
        || { echo "the default window refused a change 410 frames after the repair (exit $rc): $out"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.8342 \
        --work-dir "$d/default_window_late" "$d/long_old.mp4" "$d/long_new_660.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q '^Window:    1 differing frame(s) OUTSIDE 0..650 ' <<<"$out" \
        || { echo "the default window accepted a change 610 frames after the repair (exit $rc): $out"; return 1; }
    out=$(printf 'n\n' | timeout 120 script -qec \
        "$ROOT/compare/compare_reencode.sh --work-dir $d/stop $d/old.mp4 $d/new.mp4" /dev/null 2>&1); rc=$?
    (( rc == 3 )) || { echo "declining the prompt should exit 3, got $rc: $out"; return 1; }
    grep -q 'Stopped before step 2' <<<"$out" || { echo "stop not reported"; return 1; }
    timeout 120 "$ROOT/compare/compare_reencode.sh" --work-dir "$d/notty" "$d/old.mp4" "$d/new.mp4" </dev/null >/dev/null 2>&1
    (( $? == 2 )) || { echo "no terminal without --yes should exit 2"; return 1; }
    # Enter at every [Y/n] prompt runs all four steps; ffmpeg must not eat the
    # terminal input meant for a later prompt.
    out=$(printf '\n\n\n' | timeout 300 script -qec \
        "$ROOT/compare/compare_reencode.sh --repair-time 0.7508 --window 40:60 --work-dir $d/enter $d/old.mp4 $d/new.mp4" \
        /dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "Enter through every prompt should PASS, got $rc: $out"; return 1; }
    grep -q 'Step 4:    done' <<<"$out" || { echo "step 4 did not run after the prompts"; return 1; }
    # Different encoder settings: step 3 is skipped, the full-file PSNR is
    # offered defaulting to No, and the result is FAIL whichever way.
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" \
        -vf "bwdif=mode=1,drawbox=y=0:h=100:color=red:t=fill:enable='eq(n\\,45)',format=yuv420p" \
        -c:v libx264 -preset faster -crf 23 -threads 4 -g 30 -c:a aac -b:a 96k "$d/new_faster.mp4" \
        || { echo "could not make the differently-set encode"; return 1; }
    out=$(printf '\n\n' | timeout 120 script -qec \
        "$ROOT/compare/compare_reencode.sh --work-dir $d/mismatch_stop $d/old.mp4 $d/new_faster.mp4" /dev/null 2>&1); rc=$?
    (( rc == 3 )) || { echo "default No at the mismatch prompt should exit 3, got $rc: $out"; return 1; }
    grep -q 'x264 SEI:  DIFFER' <<<"$out" || { echo "SEI difference not reported"; return 1; }
    grep -q 'Step 3: decoded frame identity === skipped' <<<"$out" || { echo "step 3 not skipped on mismatch"; return 1; }
    grep -q '\[y/N\]' <<<"$out" || { echo "mismatch prompt should default to No"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.7508 --window 40:60 \
        --work-dir "$d/mismatch_full" "$d/old.mp4" "$d/new_faster.mp4" 2>&1); rc=$?
    (( rc == 1 )) || { echo "mismatch with --yes should exit 1, got $rc: $out"; return 1; }
    grep -q '^=== Step 4: PSNR over frames 0..299 ' <<<"$out" || { echo "full-file PSNR not run on mismatch: $out"; return 1; }
    grep -q '^Outside:   199 differing' <<<"$out" || { echo "outside-window statistics missing: $out"; return 1; }
    grep -q '^Result:    FAIL -- encoder settings differ' <<<"$out" || { echo "mismatch result wording wrong"; return 1; }
    # Audio must match in count, payload and placement, not just stream 0's
    # bytes: a second track dropped or re-encoded, and audio shifted 226 ms by
    # a remux that leaves every byte of it unchanged, must each fail.
    ffmpeg -v error -y -i "$d/old.mp4" -i "$d/old.mp4" -map 0:v -map 0:a -map 1:a -c copy "$d/two.mp4" \
        && ffmpeg -v error -y -i "$d/old.mp4" -i "$d/old.mp4" -map 0:v -map 0:a -map 1:a -c:v copy -c:a:0 copy \
            -c:a:1 aac -b:a:1 64k "$d/two_changed.mp4" \
        && ffmpeg -v error -y -i "$d/old.mp4" -itsoffset 0.226 -i "$d/old.mp4" -map 0:v -map 1:a -c copy "$d/shifted.mp4" \
        || { echo "could not build the audio variants"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --work-dir "$d/count" "$d/two.mp4" "$d/old.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q 'DIFFER: old has 2 stream(s), new has 1' <<<"$out" \
        || { echo "dropped second audio track not caught (exit $rc): $out"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --work-dir "$d/changed" "$d/two.mp4" "$d/two_changed.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q '^  stream 1: old ' <<<"$out" \
        || { echo "re-encoded second audio track not caught (exit $rc): $out"; return 1; }
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --work-dir "$d/shift" "$d/old.mp4" "$d/shifted.mp4" 2>&1); rc=$?
    (( rc == 1 )) || { echo "226 ms audio shift passed (exit $rc): $out"; return 1; }
    grep -q 'every compressed payload identical' <<<"$out" || { echo "shifted audio payload should hash identical"; return 1; }
    grep -q '^Timing:    stream 0: .* DIFFER (tolerance' <<<"$out" || { echo "audio placement change not reported: $out"; return 1; }
    grep -q '^Frames:    every decoded frame is identical' <<<"$out" || { echo "video should be identical in the shift case"; return 1; }
    # The stats path is filter syntax; a ':' in the work directory must not break it.
    out=$(timeout 300 "$ROOT/compare/compare_reencode.sh" --yes --repair-time 0.7508 --window 40:60 \
        --work-dir "$d/report:colon" "$d/old.mp4" "$d/new.mp4" 2>&1); rc=$?
    (( rc == 0 )) && [[ -s "$d/report:colon/psnr.log" ]] \
        || { echo "work directory containing ':' broke the PSNR pass (exit $rc): $out"; return 1; }
    return 0
}

# The A/V duration check must reject audio that ends more than one picture
# early (16.7 ms: this source encodes at its 59.94 field rate). The expected end is the source's last audio sample measured from the
# video origin, the report shows that arithmetic and the limit, and the
# untampered output still passes. A 40 ms shortfall is inside an allowance of
# two AAC packets plus 10 ms (52.7 ms), so a check with one would miss it.
t_enhance_video_av_shortfall_rejected() {
    local d; d=$(workdir av_short ntsc.dv)
    mkdir -p "$d/out"
    "$ROOT/video_processing/enhance_video.sh" "$d/ntsc.dv" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/out" --yes >/dev/null 2>&1 \
        || { echo "reference encode failed"; return 1; }
    local good; good=$(find "$d/out" -maxdepth 1 -name '*.mp4' -print -quit)
    [[ -n $good ]] || { echo "reference encode produced no MP4"; return 1; }
    ffmpeg -v error -y -i "$good" -map 0:v -map 0:a -c:v copy -af atrim=end=0.961 -c:a aac -b:a 192k \
        -f mp4 "$d/out/short.mp4.unverified" 2>/dev/null || { echo "could not build the tampered output"; return 1; }
    local out rc
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/ntsc.dv" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/out" --verify-existing "$d/out/short.mp4.unverified" --yes 2>&1); rc=$?
    (( rc != 0 )) || { echo "40 ms audio shortfall was accepted: $out"; return 1; }
    grep -q 'A/V duration verification failed: audio ends at 0.961000s, 0.040000s early against the expected 1.001000s (source audio end 1.001000s - video origin 0.000000s)' <<<"$out" \
        || { echo "shortfall not reported as an A/V failure: $out"; return 1; }
    grep -q 'limit 16.7 ms early, 38.0 ms late = 1 picture at 59.940 fps + 1 AAC block of 21.3 ms late' <<<"$out" \
        || { echo "limit derivation not shown: $out"; return 1; }
    cp -- "$good" "$d/out/good.mp4.unverified"
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/ntsc.dv" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/out" --verify-existing "$d/out/good.mp4.unverified" --yes 2>&1) \
        || { echo "untampered output failed verification: $out"; return 1; }
    grep -q '^A/V origin:    verified (audio starts at 0.000000s, with the picture at 0.000000s; limit 16.7 ms = 1 picture at 59.940 fps)' <<<"$out" \
        || { echo "origin line missing: $out"; return 1; }
    grep -q '^A/V delay:     verified (1024 leading samples discarded: the AAC encoder.s delay)' <<<"$out" \
        || { echo "delay line missing: $out"; return 1; }
    grep -q '^A/V duration:  verified (audio ends at 1.001000s, 0.000000s late against the expected 1.001000s = source audio end 1.001000s - video origin 0.000000s; limit 16.7 ms early, 38.0 ms late' <<<"$out" \
        || { echo "verified line lacks the derivation: $out"; return 1; }
    return 0
}

# A DVD recorder opens its audio before the first picture, and MP2 and AAC
# encoders place their delay samples ahead of it: the audio starts earlier
# than the video on the source's own timeline. The video is rebased to its
# first presented frame, so audio left on ffmpeg's container-start rebase
# plays late by the lead. The fixture's tone begins at the instant of the
# first frame, and the check is on content: the first 60 ms of output audio
# must be loud, where an unaligned track would be silent. An output built
# with the audio left to ffmpeg is then rejected by --verify-existing,
# --audio pcm on the AC-3 sound is refused before any run directory exists,
# and audio that starts after the video is padded up to it.
t_enhance_video_audio_origin() {
    local d; d=$(workdir audio_origin)
    # -vsync 0 keeps the video's late start: the vob muxer would otherwise
    # pad it back to the audio start with duplicate frames.
    ffmpeg -v error -y -f lavfi -i 'aevalsrc=if(gte(t\,0.3)\,0.5*sin(2*PI*1000*t)\,0):s=48000:d=3' \
        -itsoffset 0.3 -f lavfi -i 'testsrc2=size=320x240:rate=30000/1001:duration=2.7' \
        -map 1:v -map 0:a -vsync 0 -c:v mpeg2video -b:v 2M -g 15 -c:a ac3 -b:a 192k \
        -f vob "$d/lead.mpg" || { echo "could not build the leading-audio fixture"; return 1; }
    local audio_start video_origin
    audio_start=$(ffprobe -v error -select_streams a:0 -show_entries stream=start_time -of default=nw=1:nk=1 "$d/lead.mpg")
    video_origin=$(ffprobe -v error -select_streams v:0 -show_entries frame=best_effort_timestamp_time \
        -of default=nw=1:nk=1 -read_intervals '%+#30' "$d/lead.mpg" | grep -m1 -E '^[0-9]')
    awk -v a="$audio_start" -v v="$video_origin" 'BEGIN { exit !(v - a > 0.29 && v - a < 0.32) }' \
        || { echo "fixture lead is not ~0.3 s: audio $audio_start video $video_origin"; return 1; }
    local out rc output
    mkdir -p "$d/aac"
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/lead.mpg" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/aac" --yes 2>&1) \
        || { echo "leading-audio encode failed: $out"; return 1; }
    grep -q '^  A/V start:  video [0-9.]*s (first presented frame), audio [0-9.]*s — audio leads by 0.3[0-9]*s' <<<"$out" \
        || { echo "lead not reported at probe time: $out"; return 1; }
    grep -q '^A/V origin:    source audio starts 0.3[0-9]*s before the first frame; that audio-only lead-in is dropped' <<<"$out" \
        || { echo "treatment not stated in the preflight: $out"; return 1; }
    grep -q '^Audio filter:  atrim=start=0.3[0-9]*,asetpts=PTS-STARTPTS$' <<<"$out" \
        || { echo "audio filter not shown: $out"; return 1; }
    grep -q '^A/V origin:    verified (audio starts at 0.000000s' <<<"$out" \
        || { echo "origin not verified: $out"; return 1; }
    grep -q '^A/V duration:  verified (audio ends at [0-9.]*s, 0.00[0-9]*s \(early\|late\) against the expected [0-9.]*s = source audio end [0-9.]*s - video origin [0-9.]*s' <<<"$out" \
        || { echo "end not verified against the source: $out"; return 1; }
    output=$(find "$d/aac" -maxdepth 1 -name '*.mp4' -print -quit)
    [[ -n $output ]] || { echo "no MP4 produced"; return 1; }
    local level
    level=$(ffmpeg -i "$output" -t 0.06 -map 0:a -af volumedetect -f null - 2>&1 | sed -n 's/.*mean_volume: \(-\?[0-9.]*\) dB/\1/p')
    [[ -n $level ]] || { echo "could not measure the output's opening level"; return 1; }
    awk -v l="$level" 'BEGIN { exit !(l > -20) }' \
        || { echo "output opens with ${level} dB: the tone at the first frame is missing, audio is late"; return 1; }
    [[ $(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$output") == 81 ]] \
        || { echo "video frame count changed"; return 1; }

    # Chapter marks are player time from the container start. On this source
    # the first frame is 0.3 s later, so a reviewed mark at 1.500 belongs at
    # 1.194 on the output timeline: the forced keyframe lands on the first
    # frame at or after it, the rebased list written with the run's artifacts
    # says 00:00:01.194, a mark inside the audio-only lead-in folds into the
    # first chapter, and the run manifest records the list.
    local root="$d/chapter_root" chapters_out
    mkdir -p "$root" "$d/chapters"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Start\nCHAPTER02=00:00:00.200\nCHAPTER02NAME=Lead-in\nCHAPTER03=00:00:01.500\nCHAPTER03NAME=Middle\n' >"$d/marks.txt"
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$ROOT/video_processing/enhance_video.sh" "$d/lead.mpg" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --chapter-keyframes "$d/marks.txt" --output-dir "$d/chapters" --yes 2>&1) \
        || { echo "chaptered leading-audio encode failed: $out"; return 1; }
    grep -q '^Chapter marks: moved 0.3[0-9]*s earlier: player time counts from the container start (0.500000s), the output from the first presented frame (0.8[0-9]*s)' <<<"$out" \
        || { echo "chapter rebase not stated: $out"; return 1; }
    grep -q '^Chapter keys:  verified (1 mark(s)' <<<"$out" || { echo "rebased keyframe not verified: $out"; return 1; }
    chapters_out=$(sed -n 's/^   Chapters: //p' <<<"$out")
    [[ -f $chapters_out ]] || { echo "rebased chapter list not written: $out"; return 1; }
    [[ $chapters_out == "$root"/non-ai/*/artifacts/*.chapters.txt ]] \
        || { echo "rebased chapter list is not a run artifact: $chapters_out"; return 1; }
    [[ $(cat "$chapters_out") == $'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Start\nCHAPTER02=00:00:01.194\nCHAPTER02NAME=Middle' ]] \
        || { echo "rebased chapter list is wrong: $(cat "$chapters_out")"; return 1; }
    grep -qF '"path": "artifacts/' "$root"/non-ai/*/run.json || { echo "chapter list not recorded in run.json"; return 1; }
    output=$(find "$d/chapters" -maxdepth 1 -name '*.mp4' -print -quit)
    ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags -of csv=p=0 "$output" \
        | awk -F, '$2 ~ /K/ && $1 > 0.5 { d = $1 - 1.194367; if (d < 0) d = -d; if (d < 0.034) found = 1 } END { exit !found }' \
        || { echo "no forced keyframe near 1.194 s on the output timeline"; return 1; }

    # The same encode with the audio left to ffmpeg's rebase: the whole
    # source audio is present, so the track ends 0.3 s after the video, and
    # the source-anchored end check names the lead.
    ffmpeg -v error -y -i "$d/lead.mpg" -map 0:v:0 -map 0:a:0 -vf 'setpts=PTS-STARTPTS,format=yuv420p' \
        -c:v libx264 -preset ultrafast -crf 30 -c:a aac -b:a 192k -movflags +faststart \
        -f mp4 "$d/aac/unaligned.mp4.unverified" || { echo "could not build the unaligned output"; return 1; }
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/lead.mpg" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/aac" --verify-existing "$d/aac/unaligned.mp4.unverified" --yes 2>&1); rc=$?
    (( rc != 0 )) || { echo "an output with late audio was verified: $out"; return 1; }
    grep -q 'A/V duration verification failed: audio ends at [0-9.]*s, 0.3[0-9]*s late against the expected [0-9.]*s (source audio end [0-9.]*s - video origin [0-9.]*s)' <<<"$out" \
        || { echo "late audio not reported as an A/V failure naming the lead: $out"; return 1; }
    [[ -f "$d/aac/unaligned.mp4.unverified" ]] || { echo "rejected output was not preserved"; return 1; }

    # --audio pcm keeps PCM sound; the MPG's AC-3 is not PCM, so it is refused
    # before any run directory is created.
    root="$d/copy_root"; mkdir -p "$root" "$d/copy"
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$ROOT/video_processing/enhance_video.sh" "$d/lead.mpg" \
        --profile none --scale 1 --crf 30 --preset ultrafast --audio pcm --output-dir "$d/copy" --yes 2>&1); rc=$?
    (( rc != 0 )) || { echo "--audio pcm accepted AC-3 sound: $out"; return 1; }
    grep -q '^\[ERROR\] --audio pcm keeps PCM sound, and this source.s sound is ac3\.' <<<"$out" \
        || { echo "pcm refusal not explained: $out"; return 1; }
    grep -q 'Use --audio aac' <<<"$out" || { echo "pcm refusal lacks the remedy: $out"; return 1; }
    [[ -z $(ls -A "$root" 2>/dev/null) ]] || { echo "refusal left a run directory: $(ls -R "$root")"; return 1; }
    [[ -z $(ls -A "$d/copy") ]] || { echo "refusal left output: $(ls "$d/copy")"; return 1; }

    # Audio that starts after the first frame is padded with silence up to
    # it: the opening is silent and the tone arrives at its source offset.
    ffmpeg -v error -y -itsoffset 0.3 -f lavfi -i 'sine=frequency=1000:sample_rate=48000:duration=2.4' \
        -f lavfi -i 'testsrc2=size=320x240:rate=30000/1001:duration=2.7' \
        -map 1:v -map 0:a -vsync 0 -c:v mpeg2video -b:v 2M -g 15 -c:a ac3 -b:a 192k \
        -f vob "$d/lag.mpg" || { echo "could not build the lagging-audio fixture"; return 1; }
    mkdir -p "$d/lag"
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/lag.mpg" --profile none --scale 1 --crf 30 \
        --preset ultrafast --audio aac --output-dir "$d/lag" --yes 2>&1) \
        || { echo "lagging-audio encode failed: $out"; return 1; }
    grep -q '^A/V origin:    source audio starts 0.2[0-9]*s after the first frame; [0-9]* samples of silence pad the gap' <<<"$out" \
        || { echo "padding not stated in the preflight: $out"; return 1; }
    grep -q '^Audio filter:  adelay=[0-9]*S:all=1,asetpts=PTS-STARTPTS$' <<<"$out" \
        || { echo "padding filter not shown: $out"; return 1; }
    grep -q '^A/V duration:  verified' <<<"$out" || { echo "padded end not verified: $out"; return 1; }
    output=$(find "$d/lag" -maxdepth 1 -name '*.mp4' -print -quit)
    level=$(ffmpeg -i "$output" -t 0.25 -map 0:a -af volumedetect -f null - 2>&1 | sed -n 's/.*max_volume: \(-\?[0-9.]*\) dB/\1/p')
    awk -v l="$level" 'BEGIN { exit !(l < -80) }' \
        || { echo "padded opening peaks at ${level} dB, expected silence"; return 1; }
    level=$(ffmpeg -ss 0.30 -i "$output" -t 0.06 -map 0:a -af volumedetect -f null - 2>&1 | sed -n 's/.*mean_volume: \(-\?[0-9.]*\) dB/\1/p')
    awk -v l="$level" 'BEGIN { exit !(l > -30) }' \
        || { echo "tone missing at its source offset: ${level} dB"; return 1; }
    return 0
}

# Every cleanup profile's filter chain, in both tools and at both rates, runs
# on the installed FFmpeg. Only some profiles have an encode test of their own,
# so a filter this FFmpeg lacks would otherwise go unnoticed in the others.
t_profile_chains_run() {
    local d; d=$(workdir profile_chains)
    local tool line name chain count=0 failures=()
    local pattern='^PROFILES_(30|60)FPS\["([a-z0-9_]+)"\]="(.*)"$'
    for tool in video_processing/enhance_video.sh dvd_preservation/dvd_transcode.sh; do
        while IFS= read -r line; do
            [[ $line =~ $pattern ]] || continue
            name="${tool##*/} ${BASH_REMATCH[2]} at ${BASH_REMATCH[1]} fps"
            chain=${BASH_REMATCH[3]}
            [[ -n $chain ]] || continue
            count=$((count + 1))
            ffmpeg -v error -nostdin -f lavfi -i 'testsrc2=size=64x48:rate=30' -frames:v 3 \
                -vf "format=yuv420p,$chain" -f null - 2>"$d/err" \
                || failures+=("$name ($chain): $(head -n 1 "$d/err")")
        done <"$ROOT/$tool"
    done
    (( count >= 24 )) || { echo "found $count profile chains, expected the 24 the two tools define"; return 1; }
    (( ${#failures[@]} == 0 )) || { printf '%s\n' "${failures[@]}"; return 1; }
}

# The objective report measures against enhance_video.sh's field-rate hi8dv
# chain, and its copy has to match the profile.
t_objective_report_reference_chain() {
    local report profile
    report=$(sed -n 's/^REFERENCE_CHAIN="\(.*\)"$/\1/p' "$ROOT/quality_tests/full_video_objective_report.sh")
    profile=$(sed -n 's/^PROFILES_60FPS\["hi8dv"\]="\(.*\)"$/\1/p' "$ROOT/video_processing/enhance_video.sh")
    [[ -n $report && $report == "$profile" ]] \
        || { echo "the report's reference chain '$report' is not enhance_video.sh's 60 fps hi8dv chain '$profile'"; return 1; }
}

# make_offset_audio_mpg DIR builds two 32 s MPGs in DIR: lead.mpg, whose
# audio starts 0.3 s before the first picture, and lag.mpg, whose audio starts
# after it (the vob muxer places it about 0.27 s later).
make_offset_audio_mpg() {
    ffmpeg -v error -y -f lavfi -i 'sine=frequency=1000:sample_rate=48000:duration=32.3' \
        -itsoffset 0.3 -f lavfi -i 'testsrc2=size=160x120:rate=30000/1001:duration=32' \
        -map 1:v -map 0:a -vsync 0 -c:v mpeg2video -b:v 1M -g 15 -c:a ac3 -b:a 192k \
        -f vob "$1/lead.mpg" || { echo "could not build the leading-audio fixture"; return 1; }
    ffmpeg -v error -y -itsoffset 0.3 -f lavfi -i 'sine=frequency=1000:sample_rate=48000:duration=31.7' \
        -f lavfi -i 'testsrc2=size=160x120:rate=30000/1001:duration=32' \
        -map 1:v -map 0:a -vsync 0 -c:v mpeg2video -b:v 1M -g 15 -c:a ac3 -b:a 192k \
        -f vob "$1/lag.mpg" || { echo "could not build the lagging-audio fixture"; return 1; }
}

# clip_audio_matches_picture LABEL FILE succeeds when FILE holds a 30 s clip,
# its picture within 0.1 s of 30 s and its audio within 0.1 s of the picture.
clip_audio_matches_picture() {
    local video audio
    video=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=nw=1:nk=1 "$2")
    audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=duration -of default=nw=1:nk=1 "$2")
    awk -v v="$video" -v a="$audio" 'BEGIN { d = v - a; if (d < 0) d = -d; exit !(v > 29.9 && v < 30.1 && d < 0.1) }' \
        || { echo "$1: clip audio lasts ${audio}s against ${video}s of picture, for a 30 s clip"; return 1; }
}

# A --test clip cuts 30 s from a longer source. Audio that starts before the
# first picture has that lead-in trimmed, and audio that starts after it is
# padded with silence up to it; either way the clip's audio must run to the
# clip's picture end, not stop short of it or run past it.
t_enhance_video_test_clip_audio_offset() {
    local d; d=$(workdir test_clip_offset)
    make_offset_audio_mpg "$d" || return 1
    local kind treatment out output
    for kind in lead lag; do
        treatment='0.3[0-9]*s before the first frame; that audio-only lead-in is dropped'
        [[ $kind == lead ]] || treatment='0.2[0-9]*s after the first frame; [0-9]* samples of silence pad the gap'
        mkdir -p "$d/$kind"
        out=$("$ROOT/video_processing/enhance_video.sh" "$d/$kind.mpg" --profile none --scale 1 --crf 30 \
            --preset ultrafast --audio aac --test --output-dir "$d/$kind" --yes 2>&1) \
            || { echo "$kind: test clip failed: $out"; return 1; }
        grep -q "^A/V origin:    source audio starts $treatment" <<<"$out" \
            || { echo "$kind: audio treatment not stated: $out"; return 1; }
        grep -q '^A/V duration:  verified (.*preview clip' <<<"$out" \
            || { echo "$kind: clip end not verified: $out"; return 1; }
        output=$(find "$d/$kind" -maxdepth 1 -name '*_TEST.mp4' -print -quit)
        [[ -n $output ]] || { echo "$kind: no test MP4 produced"; return 1; }
        clip_audio_matches_picture "$kind" "$output" || return 1
    done
    return 0
}

# The same for dvd_transcode.sh, whose test mode does not run the A/V checks:
# the clip, which --test writes as NAME_TEST.mp4 beside -o NAME.mp4, is
# measured here directly.
t_dvd_transcode_test_clip_audio_offset() {
    local d; d=$(workdir dvd_transcode_test_clip_offset)
    make_offset_audio_mpg "$d" || return 1
    local kind out
    for kind in lead lag; do
        out=$(printf 'y\n' | VIDEO_PRESERVATION_ROOT="$d/root" "$ROOT/dvd_preservation/dvd_transcode.sh" \
            "$d/$kind.mpg" --profile none --crf 30 --preset ultrafast --test -o "$d/$kind.mp4" 2>&1) \
            || { echo "$kind: test clip failed: $out"; return 1; }
        [[ -f $d/${kind}_TEST.mp4 ]] || { echo "$kind: no test MP4 produced: $out"; return 1; }
        clip_audio_matches_picture "$kind" "$d/${kind}_TEST.mp4" || return 1
    done
    return 0
}

# Declining the preflight prompt must not leave a run directory behind: the
# run was created for an encode that never started. The same holds when the
# prompt cannot be asked (stdin not a terminal, no --yes). A run that already
# existed -- resumed with --run-dir, or adopted by a batch -- is left as found.
enhance_args() { printf '%s\n' "$1" 8 --profile hi8dv --scale 1 --crf 23 --audio aac; }
t_enhance_video_cancel_removes_run() {
    local d; d=$(workdir enh_cancel ntsc.dv)
    local root="$d/root"; mkdir -p "$root"
    cp -- "$d/ntsc.dv" "$d/hi8_test.dv"
    local out rc
    out=$(printf 'n\n' | VIDEO_PRESERVATION_ROOT="$root" timeout 120 script -qec \
        "$ROOT/video_processing/enhance_video.sh $d/hi8_test.dv 8 --profile hi8dv --scale 1 --crf 23 --audio aac" \
        /dev/null 2>&1); rc=$?
    (( rc == 3 )) || { echo "expected exit 3 on cancel, got $rc: $out"; return 1; }
    grep -q 'Cancelled' <<<"$out" || { echo "no cancel message"; return 1; }
    grep -q 'Removed the unused run directory' <<<"$out" || { echo "removal not reported"; return 1; }
    [[ -z $(ls -A "$root/non-ai" 2>/dev/null) ]] || { echo "run directory left behind: $(ls "$root/non-ai")"; return 1; }
    # Refused without a terminal: same outcome, exit 2.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 "$ROOT/video_processing/enhance_video.sh" \
        "$d/hi8_test.dv" 8 --profile hi8dv --scale 1 --crf 23 --audio aac </dev/null 2>&1); rc=$?
    (( rc == 2 )) || { echo "expected exit 2 without a terminal, got $rc"; return 1; }
    [[ -z $(ls -A "$root/non-ai" 2>/dev/null) ]] || { echo "run directory left behind after refusal"; return 1; }
    # A pre-existing --run-dir is not this invocation's to remove.
    mkdir -p "$root/non-ai/existing_run"
    printf 'n\n' | VIDEO_PRESERVATION_ROOT="$root" timeout 120 script -qec \
        "$ROOT/video_processing/enhance_video.sh $d/hi8_test.dv 8 --profile hi8dv --scale 1 --crf 23 --audio aac --run-dir $root/non-ai/existing_run" \
        /dev/null >/dev/null 2>&1
    [[ -d $root/non-ai/existing_run ]] || { echo "resumed run directory was removed"; return 1; }
    return 0
}
t_batch_enhance_cancel_removes_run() {
    local d; d=$(workdir batch_cancel ntsc.dv)
    local root="$d/root"; mkdir -p "$root"
    cp -- "$d/ntsc.dv" "$d/hi8_test.dv"
    local out
    out=$(printf 'n\n' | VIDEO_PRESERVATION_ROOT="$root" timeout 120 script -qec \
        "$ROOT/video_processing/batch_enhance_video.sh --no-chapters --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --mask 8 $d/hi8_test.dv" \
        /dev/null 2>&1)
    grep -q 'Cancelled before encoding' <<<"$out" || { echo "cancel not reported: $out"; return 1; }
    grep -q 'Run:       removed; nothing was encoded' <<<"$out" || { echo "removal not reported"; return 1; }
    grep -q 'Save it:' <<<"$out" && { echo "save hint printed for a removed run"; return 1; }
    [[ -z $(ls -A "$root/non-ai" 2>/dev/null) ]] || { echo "batch run directory left behind: $(ls "$root/non-ai")"; return 1; }
    return 0
}

# The one-tape example is a fixed batch_enhance_video.sh command; --dry-run
# must print exactly it.
t_examples_enhance_hi8_tape_command() {
    local d; d=$(workdir ex_one ntsc.dv)
    cp -- "$d/ntsc.dv" "$d/hi8_test.dv"
    local out rc
    out=$(timeout 120 "$ROOT/examples/enhance_hi8_tape.sh" --dry-run --yes "$d/hi8_test.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "dry run exited $rc: $out"; return 1; }
    grep -q -- "/batch_enhance_video.sh --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --mask 8 --settings-in-name --yes $d/hi8_test.dv\$" <<<"$out" \
        || { echo "command differs from the fixed policy: $out"; return 1; }
    out=$(timeout 120 "$ROOT/examples/enhance_hi8_tape.sh" --dry-run --no-chapters "$d/hi8_test.dv" 2>&1)
    grep -q -- "--settings-in-name --no-chapters $d/hi8_test.dv\$" <<<"$out" \
        || { echo "--no-chapters was not passed on: $out"; return 1; }
    grep -q '^Dry run: nothing started.$' <<<"$out" || { echo "dry run did not stop"; return 1; }
    timeout 120 "$ROOT/examples/enhance_hi8_tape.sh" --dry-run "$d/hi8_test.dv" "$d/ntsc.dv" >/dev/null 2>&1 \
        && { echo "second operand accepted"; return 1; }
    return 0
}

# The examples wrapper decides what to encode before batch_enhance_video.sh
# runs, so --dry-run is the whole contract. Inside a run directory a copy is
# videos/<stem>.mp4 and the settings live in run.json, so a batch-style run, a
# standalone enhance_video.sh run, and a run saved under a --completed-dir root
# must each be recognised, a run with different settings and a cancelled run
# with no video must not, a pre-layout loose copy is matched by its name, a
# repaired stem is pending, and an unknown name is refused.
t_examples_enhance_tape_distribution_plan() {
    local d; d=$(workdir ex_plan ntsc.dv)
    local root="$d/root" cap="$d/captures"
    mkdir -p "$cap/enhanced/non-ai" "$root/non-ai" "$d/archive"
    local n
    for n in a_loose b_batchrun c_standalone d_savedrun e_wrongcrf f_cancelled g_repaired \
             h_named i_waiting j_unchaptered k_waiting_filed l_filed_twice; do
        cp -- "$d/ntsc.dv" "$cap/hi8_$n.dv"
    done
    mv -- "$cap/hi8_g_repaired.dv" "$cap/hi8_a_loose_repaired.dv"
    echo x > "$cap/enhanced/non-ai/hi8_a_loose_hi8dv_60fps_crf23_mask8_20260828_011602.mp4"
    # make_run DIR STEM SETTINGS-JSON [with-video]
    make_run() {
        mkdir -p "$1/videos"
        [[ ${4:-yes} == no ]] || echo x > "$1/videos/$2.mp4"
        python3 - "$1" "$2" "$3" "${4:-yes}" <<'PY'
import json, sys
run, stem, settings, with_video = sys.argv[1:]
rec = {"settings": json.loads(settings), "sources": [f"/captures/{stem}.dv"],
       "videos": [{"path": f"videos/{stem}.mp4"}] if with_video == "yes" else []}
json.dump(rec, open(f"{run}/run.json", "w"))
PY
    }
    local batch='{"source_type":"hi8","profile":"hi8dv","scale":"1","frame_rate":"60","crf":"23","audio":"aac","mask":"8"}'
    local alone='{"profile":"hi8dv","scale":"1","crf":"23","mask":"8","deinterlace_mode":"1","audio":"CONVERT (Forced AAC - 192k lossy)","preset":"-preset slower","test":"false"}'
    make_run "$root/non-ai/20260901-000000_enhance-batch-hi8" hi8_b_batchrun "$batch"
    make_run "$root/non-ai/20260902-000000_enhance-hi8_c_standalone" hi8_c_standalone "$alone"
    make_run "$d/archive/20260815-120000_enhance-batch-hi8" hi8_d_savedrun "$batch"
    make_run "$root/non-ai/20260903-000000_enhance-batch-hi8" hi8_e_wrongcrf "${batch/\"23\"/\"16\"}"
    make_run "$root/non-ai/20260904-000000_enhance-batch-hi8" hi8_f_cancelled "$batch" no
    # make_named_run DIR STEM CHAPTERS-SETTING FINISHED: a copy under its settings name.
    make_named_run() {
        mkdir -p "$1/videos"
        local name="$2_hi8dv_60fps_crf23_mask8_20261103_120000.mp4"
        echo x > "$1/videos/$name"
        python3 - "$1" "$name" "$batch" "$3" "$4" <<'PY'
import json, sys
run, name, settings, chapters, finished = sys.argv[1:]
settings = dict(json.loads(settings), chapters=chapters)
json.dump({"settings": settings, "finished": finished or None, "videos": [{"path": f"videos/{name}"}]},
          open(f"{run}/run.json", "w"))
PY
    }
    make_named_run "$root/non-ai/20260905-000000_enhance-batch-hi8" hi8_h_named 0123abcd 2026-11-03T00:00:00Z
    make_named_run "$root/non-ai/20260906-000000_enhance-batch-hi8" hi8_i_waiting 0123abcd ""
    make_named_run "$root/non-ai/20260907-000000_enhance-batch-hi8" hi8_j_unchaptered none 2026-11-03T00:00:00Z
    # make_external_run DIR COPY...: an unfinished batch run holding copies outside itself.
    make_external_run() {
        mkdir -p "$1"
        python3 - "$batch" "$@" <<'PY'
import json, sys
settings, run, *copies = sys.argv[1:]
json.dump({"settings": dict(json.loads(settings), chapters="0123abcd"), "finished": None,
           "videos": [{"path": copy} for copy in copies]}, open(f"{run}/run.json", "w"))
PY
    }
    local filed="$cap/enhanced/non-ai"
    echo x > "$filed/hi8_k_waiting_filed_hi8dv_60fps_crf23_mask8_20261103_120000.mp4"
    echo x > "$filed/hi8_l_filed_twice_hi8dv_60fps_crf23_mask8_20261001_120000.mp4"
    echo x > "$filed/hi8_l_filed_twice_hi8dv_60fps_crf23_mask8_20261103_120000.mp4"
    make_external_run "$root/non-ai/20260908-000000_enhance-batch-hi8" \
        "$filed/hi8_k_waiting_filed_hi8dv_60fps_crf23_mask8_20261103_120000.mp4" \
        "$filed/hi8_l_filed_twice_hi8dv_60fps_crf23_mask8_20261103_120000.mp4"
    local out rc
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 "$ROOT/examples/enhance_tape_distribution.sh" \
        --dry-run --completed-dir "$d/archive" "$cap"/hi8_*.dv 2>&1); rc=$?
    (( rc == 0 )) || { echo "dry run exited $rc: $out"; return 1; }
    for n in a_loose b_batchrun c_standalone d_savedrun h_named; do
        grep -q "^\[DONE\]    hi8_$n.dv\$" <<<"$out" || { echo "hi8_$n.dv not recognised as done: $out"; return 1; }
    done
    grep -A1 '^\[DONE\]    hi8_l_filed_twice.dv$' <<<"$out" | grep -q 'mask8_20261001_120000.mp4$' \
        || { echo "an unfinished run's copy was taken for the finished one beside it: $out"; return 1; }
    grep -q '^\[DONE\]    hi8_l_filed_twice.dv$' <<<"$out" || { echo "hi8_l_filed_twice.dv not recognised as done: $out"; return 1; }
    for n in e_wrongcrf f_cancelled a_loose_repaired i_waiting j_unchaptered k_waiting_filed; do
        grep -q "^\[PENDING\] hi8_$n.dv\$" <<<"$out" || { echo "hi8_$n.dv should be pending: $out"; return 1; }
    done
    grep -q '^6 of 12 pending.$' <<<"$out" || { echo "pending count wrong: $out"; return 1; }
    grep -q -- '--source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --mask 8 --settings-in-name ' <<<"$out" \
        || { echo "batch command lacks the policy"; return 1; }
    local cmdline; cmdline=$(grep 'batch_enhance_video.sh' <<<"$out")
    grep -q 'hi8_b_batchrun.dv' <<<"$cmdline" && { echo "completed capture was passed to the batch"; return 1; }
    grep -q '^Dry run: nothing started.$' <<<"$out" || { echo "dry run did not stop"; return 1; }
    grep -q -- '--no-chapters' <<<"$cmdline" && { echo "--no-chapters added unasked"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 "$ROOT/examples/enhance_tape_distribution.sh" \
        --dry-run --no-chapters "$cap/hi8_e_wrongcrf.dv" "$cap/hi8_j_unchaptered.dv" 2>&1)
    grep -q -- '--settings-in-name --no-chapters ' <<<"$out" || { echo "--no-chapters was not passed on: $out"; return 1; }
    grep -q '^\[DONE\]    hi8_j_unchaptered.dv$' <<<"$out" \
        || { echo "a --no-chapters run did not count for --no-chapters: $out"; return 1; }
    # An unrecognised name is refused before any plan is printed.
    cp -- "$d/ntsc.dv" "$cap/mystery.dv"
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 "$ROOT/examples/enhance_tape_distribution.sh" \
        --dry-run "$cap/hi8_a_loose.dv" "$cap/mystery.dv" 2>&1) && { echo "unknown name accepted"; return 1; }
    grep -q 'mystery.dv' <<<"$out" || { echo "refusal does not name the file"; return 1; }
    grep -q 'PENDING' <<<"$out" && { echo "plan printed despite refusal"; return 1; }
    return 0
}

# Nothing is named but the captures, and that is the whole interface: the same
# command finishes a chapter step that failed without encoding again, does nothing
# once the run has finished, and finds the copy again by name after it is filed.
t_examples_enhance_tape_distribution_rerun() {
    local d; d=$(workdir ex_rerun ntsc.dv)
    local root="$d/root" tool="$ROOT/examples/enhance_tape_distribution.sh" out rc copy
    cp -- "$d/ntsc.dv" "$d/hi8_tape.dv"
    mkdir -p -- "$d/hi8_tape.annotations" "$d/tools"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Inside\n' \
        >"$d/hi8_tape.annotations/chapters.txt"
    printf '#!/bin/sh\nexit 1\n' >"$d/tools/MP4Box"
    chmod +x "$d/tools/MP4Box"
    out=$(PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed chapter step reported success: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "the same command exited $rc: $out"; return 1; }
    grep -q '^\[PENDING\] hi8_tape.dv$' <<<"$out" || { echo "a copy without chapters counted as done: $out"; return 1; }
    grep -qF 'Already encoded; adding its chapters:' <<<"$out" || { echo "the chapter step was not finished: $out"; return 1; }
    copy=$(find "$root/non-ai" -type f -path '*/videos/hi8_tape_hi8dv_60fps_crf23_mask8_*.mp4')
    [[ -n $copy && $(wc -l <<<"$copy") -eq 1 ]] || { echo "copies under the filed name: $copy"; return 1; }
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$copy" | wc -l) -eq 2 ]] \
        || { echo "the copy has no chapters"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc == 0 )) && grep -q '^0 of 1 pending.$' <<<"$out" || { echo "the finished run was not recognised: $out"; return 1; }
    [[ $(find "$root/non-ai" -mindepth 1 -maxdepth 1 -type d | wc -l) -eq 1 ]] || { echo "more than one run was made"; return 1; }
    mkdir -p -- "$d/enhanced/non-ai"
    mv -- "$copy" "$d/enhanced/non-ai/"
    rm -rf -- "$root/non-ai"
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --dry-run "$d/hi8_tape.dv" 2>&1)
    grep -q '^0 of 1 pending.$' <<<"$out" || { echo "the filed copy was not found: $out"; return 1; }
}

# A copy written straight into the filing folder has its finished name before it
# has its chapters, so the name proves nothing while its run is unfinished.
t_examples_enhance_tape_distribution_filing_folder_output() {
    local d; d=$(workdir ex_filing ntsc.dv)
    local root="$d/root" tool="$ROOT/examples/enhance_tape_distribution.sh" filing="$d/enhanced/non-ai" out rc
    cp -- "$d/ntsc.dv" "$d/hi8_tape.dv"
    mkdir -p -- "$d/hi8_tape.annotations" "$d/tools" "$filing"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Inside\n' \
        >"$d/hi8_tape.annotations/chapters.txt"
    printf '#!/bin/sh\nexit 1\n' >"$d/tools/MP4Box"
    chmod +x "$d/tools/MP4Box"
    out=$(PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes --output-dir "$filing" "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed chapter step reported success: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes --output-dir "$filing" "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "the same command exited $rc: $out"; return 1; }
    grep -q '^\[PENDING\] hi8_tape.dv$' <<<"$out" || { echo "a copy without chapters counted as done: $out"; return 1; }
    grep -qF 'Already encoded; adding its chapters:' <<<"$out" || { echo "the chapter step was not finished: $out"; return 1; }
    [[ $(find "$filing" -name '*.mp4' | wc -l) -eq 1 ]] || { echo "copies: $(ls "$filing")"; return 1; }
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$filing"/*.mp4 | wc -l) -eq 2 ]] \
        || { echo "the copy has no chapters"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes --output-dir "$filing" "$d/hi8_tape.dv" 2>&1)
    grep -q '^0 of 1 pending.$' <<<"$out" || { echo "the finished copy was not recognised: $out"; return 1; }
}

# The one command again after an encode failed a check: the wrapper leaves the
# tape pending, the batch finishes it from the kept file, and then nothing is left.
t_examples_enhance_tape_distribution_kept_encode() {
    local d; d=$(workdir ex_kept ntsc.dv)
    local root="$d/root" tool="$ROOT/examples/enhance_tape_distribution.sh" out rc
    cp -- "$d/ntsc.dv" "$d/hi8_tape.dv"
    mkdir -p -- "$d/hi8_tape.annotations" "$d/tools"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Inside\n' \
        >"$d/hi8_tape.annotations/chapters.txt"
    cat >"$d/tools/ffprobe" <<'STUB'
#!/usr/bin/env bash
args=" $* "
last=${!#}
if [[ $args == *' -select_streams v:0 '* && $args == *' -show_entries stream=duration '* \
        && $last == */non-ai/*/videos/* ]]; then
    printf '999.000000\n'
else
    exec "$REAL_FFPROBE" "$@"
fi
STUB
    chmod +x "$d/tools/ffprobe"
    out=$(REAL_FFPROBE="$(command -v ffprobe)" PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" \
        "$tool" --yes "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "the forced failure passed: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes "$d/hi8_tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "the same command exited $rc: $out"; return 1; }
    grep -q '^\[PENDING\] hi8_tape.dv$' <<<"$out" || { echo "the kept encode counted as done: $out"; return 1; }
    grep -qF 'Already encoded; checking it again:' <<<"$out" || { echo "the kept encode was not used: $out"; return 1; }
    [[ $(find "$root/non-ai" -type f -path '*/videos/*' | wc -l) -eq 1 ]] || { echo "more than one file in videos/"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$tool" --yes "$d/hi8_tape.dv" 2>&1)
    grep -q '^0 of 1 pending.$' <<<"$out" || { echo "the finished run was not recognised: $out"; return 1; }
}

# With no capture named, the settings file beside the script names them. Without
# one there is nothing to go on, and the script says so.
t_examples_enhance_tape_distribution_default_sources() {
    local d; d=$(workdir ex_defaults ntsc.dv)
    local repo="$d/repo" out rc
    mkdir -p -- "$repo/examples" "$d/captures"
    cp -- "$ROOT/examples/enhance_tape_distribution.sh" "$repo/examples/"
    ln -s "$ROOT/lib" "$repo/lib"
    ln -s "$ROOT/video_processing" "$repo/video_processing"
    cp -- "$d/ntsc.dv" "$d/captures/hi8_tape.dv"
    out=$("$repo/examples/enhance_tape_distribution.sh" --dry-run 2>&1); rc=$?
    (( rc == 2 )) && grep -qF 'at least one SOURCE is required' <<<"$out" || { echo "no settings, no capture: exited $rc: $out"; return 1; }
    printf 'DEFAULT_SOURCES=("%s"/hi8_*.dv)\n' "$d/captures" >"$repo/examples/enhance_tape_distribution_settings_wrapper.sh"
    out=$("$repo/examples/enhance_tape_distribution.sh" --dry-run 2>&1); rc=$?
    (( rc == 0 )) || { echo "the settings' captures failed: $out"; return 1; }
    grep -q '^\[PENDING\] hi8_tape.dv$' <<<"$out" || { echo "the settings' captures were not used: $out"; return 1; }
}

# find_offset estimates corresponding event times from audio rather than merely
# passing an offset through to another tool. Two short PCM fixtures place the
# same isolated impulse 375 ms apart. PCM avoids encoder-delay ambiguity. Both
# files share FFmpeg's analysis-frame grid, so the absolute timestamps quantize
# by about 42 ms but most of that error cancels in the subtraction; sliding the
# impulse across a full frame produced at most 13 ms differential error. The
# 25 ms bound retains roughly 2x headroom without weakening the offset check to
# a full analysis-frame interval.
t_find_audio_offset_impulse() {
    local d="$TMPROOT/audio_offset"; mkdir -p "$d"
    local left="$d/left.mkv" right="$d/right.mkv"
    ffmpeg -v error -y \
        -f lavfi -i 'color=c=black:s=160x120:r=30:d=3' \
        -f lavfi -i 'aevalsrc=if(between(t\,1.000\,1.002)\,0.95\,0):s=48000:d=3' \
        -map 0:v -map 1:a -c:v ffv1 -c:a pcm_s16le "$left" \
        || { echo "could not build the left impulse fixture"; return 1; }
    ffmpeg -v error -y \
        -f lavfi -i 'color=c=black:s=160x120:r=30:d=3' \
        -f lavfi -i 'aevalsrc=if(between(t\,1.375\,1.377)\,0.95\,0):s=48000:d=3' \
        -map 0:v -map 1:a -c:v ffv1 -c:a pcm_s16le "$right" \
        || { echo "could not build the right impulse fixture"; return 1; }

    local out offset
    out=$("$ROOT/find_offset.sh" -s 0.5 -S 0.75 -d 1.5 "$left" "$right" 2>&1) \
        || { echo "audio offset measurement failed: $out"; return 1; }
    grep -qF 'Window: 0.5s to 2.0s' <<<"$out" \
        || { echo "left fractional search window was reported incorrectly"; return 1; }
    grep -qF 'Window: 0.75s to 2.25s' <<<"$out" \
        || { echo "right fractional search window was reported incorrectly"; return 1; }
    offset=$(sed -n 's/.*Computed offset (LEFT - RIGHT): \([-0-9.]*\)s/\1/p' <<<"$out")
    python3 - "$offset" <<'PY' || { echo "measured offset ${offset:-missing}s, expected -0.375s"; return 1; }
import sys
raise SystemExit(0 if abs(float(sys.argv[1]) - (-0.375)) <= 0.025 else 1)
PY

    # Reversing the inputs must reverse the sign, not merely rediscover the
    # same absolute separation.
    out=$("$ROOT/find_offset.sh" -d 3 "$right" "$left" 2>&1) \
        || { echo "reversed audio offset measurement failed: $out"; return 1; }
    offset=$(sed -n 's/.*Computed offset (LEFT - RIGHT): \([-0-9.]*\)s/\1/p' <<<"$out")
    python3 - "$offset" <<'PY' || { echo "reversed offset ${offset:-missing}s, expected +0.375s"; return 1; }
import sys
raise SystemExit(0 if abs(float(sys.argv[1]) - 0.375) <= 0.025 else 1)
PY

    # Invalid windows are command-line errors and must fail before analysis.
    out=$("$ROOT/find_offset.sh" -d 0 "$left" "$right" 2>&1); local rc=$?
    (( rc == 2 )) || { echo "zero-duration window exited $rc, expected 2"; return 1; }
    grep -qF -- '-d must be greater than zero' <<<"$out" \
        || { echo "zero-duration refusal was not explained"; return 1; }
}

# The dropout detector is deliberately heuristic, so test both a canonical
# signal-loss shape and normal content that resembles one half of it. A brief
# white overload followed by six black frames must be one flash+blank event;
# sustained white and ordinary dark-gray scenes must not become candidates.
t_dropout_yavg_matrix() {
    local d="$TMPROOT/dropout_yavg"; mkdir -p "$d"
    ffmpeg -v error -y \
        -f lavfi -i 'color=c=gray:s=160x120:r=30:d=1' \
        -f lavfi -i 'color=c=white:s=160x120:r=30:d=0.066667' \
        -f lavfi -i 'color=c=black:s=160x120:r=30:d=0.2' \
        -f lavfi -i 'color=c=gray:s=160x120:r=30:d=1' \
        -filter_complex '[0:v][1:v][2:v][3:v]concat=n=4:v=1:a=0[v]' \
        -map '[v]' -c:v ffv1 "$d/dropout.mkv" \
        || { echo "could not build the flash+blank fixture"; return 1; }
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out
    out=$(python3 "$detector" --no-view-script "$d/dropout.mkv" 2>&1) \
        || { echo "dropout detector failed: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "canonical signal loss did not produce exactly one event: $out"; return 1; }
    grep -qE '00:00:01\.000 +0\.267s +8 +235\.0 +16\.0 +flash\+blank' <<<"$out" \
        || { echo "signal-loss range or classification is wrong: $out"; return 1; }

    local colour
    for colour in white gray; do
        ffmpeg -v error -y -f lavfi \
            -i "color=c=$colour:s=160x120:r=30:d=1" -c:v ffv1 "$d/$colour.mkv" \
            || { echo "could not build the $colour false-positive control"; return 1; }
        out=$(python3 "$detector" --no-view-script "$d/$colour.mkv" 2>&1) \
            || { echo "dropout detector failed on $colour control: $out"; return 1; }
        grep -qF 'No dropout events detected.' <<<"$out" \
            || { echo "sustained $colour content was reported as a dropout: $out"; return 1; }
    done
}

# A tape-track dropout damages one field: one head pass. The field-disparity
# detector must report a frame whose even lines are streaked in one band and
# stay silent when both fields carry the same streaks (they still agree) or
# when nothing is damaged. Built on the interlaced NTSC DV fixture so the
# measurement runs on real DV framing, not a synthetic pattern.
t_dropout_field_disparity_matrix() {
    local d; d=$(workdir dropout_field ntsc.dv)
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out
    ffmpeg -v error -y -i "$d/ntsc.dv" -pix_fmt yuv411p -f rawvideo "$d/src.yuv" \
        || { echo "could not decode the DV fixture"; return 1; }
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)
rng = np.random.default_rng(7)
streak = rng.integers(0, 256, size=(24, W), dtype=np.uint8)   # 24 even rows of band 1 (rows 48..95)
for name, rows in (("one_field", range(48, 96, 2)), ("both_fields", range(48, 96, 1))):
    v = raw.copy()
    y = v[15 * fs:15 * fs + W * H].reshape(H, W)
    for r in rows:
        y[r] = streak[(r - 48) // 2]      # rows 2n and 2n+1 share a line: both fields alike
    v.tofile(f"{d}/{name}.yuv")
PY
    local name
    for name in one_field both_fields; do
        ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/$name.yuv" \
            -c:v dvvideo -f rawvideo "$d/$name.dv" || { echo "could not encode $name"; return 1; }
    done
    out=$(python3 "$detector" --no-view-script --field-bands 10 "$d/one_field.dv" 2>&1) \
        || { echo "detector failed on the one-field defect: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "one-field band defect did not produce exactly one event: $out"; return 1; }
    grep -qE '00:00:00\.50[0-9] +0\.033s +1 +[0-9.]+ +[0-9.]+ +field \(even lines, band 2/10\)' <<<"$out" \
        || { echo "field event is not the single damaged frame at 0.5 s, even lines, band 2: $out"; return 1; }
    for name in both_fields ntsc; do
        out=$(python3 "$detector" --no-view-script --field-bands 10 "$d/$name.dv" 2>&1) \
            || { echo "detector failed on $name: $out"; return 1; }
        grep -qF 'No dropout events detected.' <<<"$out" \
            || { echo "$name should produce no field event: $out"; return 1; }
    done
    # The dump names the damaged band as hot with a large jump on that frame.
    out=$(python3 "$detector" --no-view-script --field-bands 10 --field-dump "$d/one_field.dv" 2>/dev/null)
    awk '$1 == 15 { exit !($0 ~ / b1 /) }' <<<"$out" \
        || { echo "dump does not name band 1 as hot on frame 15: $out"; return 1; }
    # Damaging the odd lines instead must name the odd field.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)
streak = np.random.default_rng(7).integers(0, 256, size=(24, W), dtype=np.uint8)
y = raw[15 * fs:15 * fs + W * H].reshape(H, W)
for r in range(49, 97, 2):
    y[r] = streak[(r - 49) // 2]
raw.tofile(f"{d}/odd_field.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/odd_field.yuv" \
        -c:v dvvideo -f rawvideo "$d/odd_field.dv" || { echo "could not encode odd_field"; return 1; }
    out=$(python3 "$detector" --no-view-script --field-bands 10 "$d/odd_field.dv" 2>&1) \
        || { echo "detector failed on the odd-field defect: $out"; return 1; }
    grep -qE 'field \(odd lines, band 2/10\)' <<<"$out" \
        || { echo "odd-field damage not labelled as odd lines: $out"; return 1; }
    return 0
}

# The line detector must find a single damaged scan line -- what most of the
# collection's recorded glitches are -- and a wider streak, name the field,
# and stay silent on the clean fixture. Damage is planted in the even field
# only: one line pair at row 200 of frame 40 with a chroma streak (the
# signature of the faintest real one, luma barely over its median), and rows
# 60-90 of frame 60 in luma. The moving fixture supplies real motion and
# real combing for the gates to reject.
t_dropout_line_matrix() {
    local d; d=$(workdir dropout_line interlaced_long.mpg)
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -frames:v 90 -pix_fmt yuv411p -f rawvideo "$d/src.yuv" \
        || { echo "could not decode the motion fixture"; return 1; }
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; cw = W // 4; fs = W * H + 2 * cw * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)
bad = raw.copy()
rng = np.random.default_rng(3)
# frame 40: one even line, luma nudged, chroma streaked (a coloured hairline)
y = bad[40 * fs:40 * fs + W * H].reshape(H, W)
y[200] = np.clip(y[200].astype(int) + 24, 0, 255)
u = bad[40 * fs + W * H:40 * fs + W * H + cw * H].reshape(H, cw)
v = bad[40 * fs + W * H + cw * H:41 * fs].reshape(H, cw)
u[200] = 60; v[200] = 200
# frame 60: even rows 60-90, luma garbage
y = bad[60 * fs:60 * fs + W * H].reshape(H, W)
for r in range(60, 91, 2):
    y[r] = rng.integers(0, 256, size=W, dtype=np.uint8)
bad.tofile(f"{d}/bad.yuv")
PY
    local v
    for v in bad src; do
        ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/$v.yuv" \
            -c:v dvvideo -f rawvideo "$d/$v.dv" || { echo "could not encode $v"; return 1; }
    done
    out=$(python3 "$detector" --no-view-script --no-yavg --lines "$d/bad.dv" 2>&1) \
        || { echo "line detector failed: $out"; return 1; }
    grep -qE '00:00:01\.33[0-9] +0\.033s +1 +[0-9.]+ +[0-9.]+ +line \(even field, rows 200-201, chroma [0-9]+\)' <<<"$out" \
        || { echo "one-line chroma defect at frame 40 not reported as even rows 200-201: $out"; return 1; }
    grep -qE '00:00:02\.00[0-9] +0\.033s +1 +[0-9.]+ +[0-9.]+ +line \(even field, rows 60-91, chroma [0-9]+\)' <<<"$out" \
        || { echo "streak at frame 60 not reported as even rows 60-91: $out"; return 1; }
    [[ $(grep -cE ' line \(' <<<"$out") -eq 2 ]] || { echo "expected exactly two line events: $out"; return 1; }
    out=$(python3 "$detector" --no-view-script --no-yavg --lines "$d/src.dv" 2>&1) \
        || { echo "line detector failed on the clean fixture: $out"; return 1; }
    grep -q ' line (' <<<"$out" && { echo "clean fixture produced a line event: $out"; return 1; }
    return 0
}

# judge_dropouts.py must say "on DVD" when the second transfer carries the
# same defect and "DV only" when it does not. Three seconds of the moving
# fixture give each event a second of picture either side, and two defects
# are planted in the middle -- a one-field band streak (frame 45) and five
# black frames (50-54). MPEG-2 "DVD" transfers are made with and without them,
# tied to the DV by a zero-offset alignment. The pictures beside the events
# are identical, so the alignment check must pass in both cases.
t_dropout_classify_against_dvd() {
    local d; d=$(workdir classify_dvd interlaced_long.mpg)
    local dir="$ROOT/capture/QualityChecks/Dropouts"
    # Real motion, not a repeated clip: the alignment check compares the
    # aligned moment against moments two seconds away, which a periodic
    # fixture would match equally well.
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -frames:v 90 -pix_fmt yuv411p -f rawvideo "$d/src.yuv" \
        || { echo "could not decode the motion fixture"; return 1; }
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)               # 90 frames
streak = np.random.default_rng(7).integers(0, 256, size=(24, W), dtype=np.uint8)
bad = raw.copy()
y = bad[45 * fs:45 * fs + W * H].reshape(H, W)
for r in range(48, 96, 2):
    y[r] = streak[(r - 48) // 2]
for f in range(50, 55):
    bad[f * fs:f * fs + W * H] = 16          # five black frames
bad.tofile(f"{d}/bad.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/bad.yuv" \
        -c:v dvvideo -f rawvideo "$d/bad.dv" || { echo "could not encode the damaged DV"; return 1; }
    local v
    for v in bad src; do
        ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/$v.yuv" \
            -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_$v.mpg" \
            || { echo "could not encode the $v MPEG-2 transfer"; return 1; }
        printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' \
            "$d/dvd_$v.mpg" "$d/bad.dv" > "$d/align_$v.json"
    done
    local out
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --field-bands 10 \
        --events-json "$d/events.json" "$d/bad.dv" 2>&1) || { echo "detector failed: $out"; return 1; }
    grep -qF 'Detected 2 event(s)' <<<"$out" || { echo "expected a field and a blank event: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/events.json" \
        --alignment "$d/align_bad.json" --json "$d/verdict_bad.json" --stills "$d/stills" \
        --worklist "$d/worklist.tsv" 2>&1) \
        || { echo "classifier failed on the damaged DVD: $out"; return 1; }
    grep -qE '^Summary:   2 on DVD$' <<<"$out" || { echo "defects present on the DVD not recognised: $out"; return 1; }
    # Every action line carries the DV and DVD times; the field event gets a
    # repair action with its field and rows, and stills of both captures.
    grep -qE '^  repair    #1   DV 00:00:01\.50[0-9] \(frame 45\), DVD 00:00:01\.50[0-9]: single-field fill, even lines, band 2/10 \(rows 47-93\)' <<<"$out" \
        || { echo "repair action line wrong: $out"; return 1; }
    grep -qE '^  accept    #2   DV 00:00:01\.66[0-9] \(frame 50-54\), DVD ' <<<"$out" \
        || { echo "accept action line lacks times/frames: $out"; return 1; }
    # The blank is judged by the pictures either side of it: the last good
    # frame before and the first good after are found on the DVD, with the
    # DVD's five black frames between them.
    grep -qE 'break: DV last good 00:00:01\.63[0-9] \(f49\), first good 00:00:01\.83[0-9] \(f55\), 5 frames between \(5 flat\); DVD last good 00:00:01\.63[0-9], first good 00:00:01\.83[0-9], 5 frames between \(5 black\)' <<<"$out" \
        || { echo "break analysis did not anchor the blank on the good frames either side: $out"; return 1; }
    [[ -s "$d/stills/bad_00-00-01.502_field.png" && -s "$d/stills/bad_00-00-01.502_field_rows.png" && -s "$d/stills/bad_00-00-01.668_blank.png" ]] \
        || { echo "stills not written: $(ls "$d/stills" 2>&1)"; return 1; }
    [[ $(grep -c -v '^[#i]' "$d/worklist.tsv") -eq 2 ]] || { echo "worklist row count wrong"; return 1; }
    # The queue is ordered by severity (the 5-frame blank outranks the
    # streak), carries an empty review column, names stills relative to its
    # own directory, and ends with the frame the still shows.
    [[ $(grep -v '^[#i]' "$d/worklist.tsv" | head -1 | cut -f1) == 2 ]] || { echo "worklist not ordered by severity: $(cat "$d/worklist.tsv")"; return 1; }
    grep -qE '^1	repair	on DVD		00:00:01\.50[0-9]	45	1	field	even	47-93	[0-9]+	00:00:01\.50[0-9]			stills/bad_00-00-01\.50[0-9]_field\.png;stills/bad_00-00-01\.50[0-9]_field_rows\.png	45$' "$d/worklist.tsv" \
        || { echo "worklist row is not the review-queue form: $(cat "$d/worklist.tsv")"; return 1; }
    python3 -c "import json,sys; r=json.load(open(sys.argv[1]))['results']; sys.exit(0 if all(not p.startswith('/') for x in r for p in x['stills']) else 1)" "$d/verdict_bad.json" \
        || { echo "JSON still paths are not relative"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/events.json" \
        --alignment "$d/align_src.json" 2>&1) \
        || { echo "classifier failed on the clean DVD: $out"; return 1; }
    grep -qE '^Summary:   2 DV only$' <<<"$out" || { echo "defects absent from the DVD not recognised: $out"; return 1; }
    # A recapture action says what is left if the recapture is damaged
    # there too: the single-field fill for a one-field event, an edit for
    # a whole-frame one (the same text goes on the still's banner).
    grep -qE '^  recapture #1   DV 00:00:01\.50[0-9] \(frame 45\), DVD 00:00:01\.50[0-9]: field, 1 frame\(s\), absent from the DVD, so a recapture may be clean here; if not, single-field fill in this capture: even lines, rows 47-93$' <<<"$out" \
        || { echo "recapture action lacks the fallback field fill: $out"; return 1; }
    grep -qE '^  recapture #2   .*: blank, 5 frame\(s\), absent from the DVD, so a recapture may be clean here; if not, no field to fill \(blank, whole frame, 5 frame\(s\)\): an edit' <<<"$out" \
        || { echo "recapture action for a whole-frame event lacks its fallback: $out"; return 1; }
    grep -qE '5 frames between \(5 flat\); DVD last good 00:00:01\.63[0-9], first good 00:00:01\.83[0-9], 5 frames between \(5 picture\)' <<<"$out" \
        || { echo "the clean DVD's pictures across the DV's blank not reported: $out"; return 1; }
    grep -q 'misaligned' <<<"$out" && { echo "identical transfers reported as misaligned: $out"; return 1; }
    python3 -c "import json,sys; r=json.load(open(sys.argv[1]))['results']; sys.exit(0 if r and all(x['alignment']=='ok' for x in r) else 1)" "$d/verdict_bad.json" \
        || { echo "alignment check did not pass on identical content: $(cat "$d/verdict_bad.json")"; return 1; }
    # The same streak found by the line scan is judged on the DVD line by
    # line: present in the damaged transfer (a single-field repair, with the
    # measured rows, and a rows still of both captures magnified 2x for a
    # 48-row streak), absent from the clean one.
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --lines \
        --events-json "$d/lines.json" "$d/bad.dv" 2>&1) || { echo "line scan failed: $out"; return 1; }
    grep -qE 'line \(even field, rows 48-95' <<<"$out" || { echo "line scan did not report the streak: $out"; return 1; }
    rm -rf "$d/stills"
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/lines.json" \
        --alignment "$d/align_bad.json" --stills "$d/stills" 2>&1) \
        || { echo "classifier failed on line events: $out"; return 1; }
    grep -qE '^Summary:   2 on DVD$' <<<"$out" || { echo "line event on the DVD not recognised: $out"; return 1; }
    grep -qE '^  repair    #1   DV 00:00:01\.50[0-9] \(frame 45\), DVD 00:00:01\.50[0-9]: single-field fill, even lines, rows 48-95;' <<<"$out" \
        || { echo "line repair action wrong: $out"; return 1; }
    [[ -s "$d/stills/bad_00-00-01.502_line.png" && -s "$d/stills/bad_00-00-01.502_line_rows.png" ]] \
        || { echo "line stills not written: $(ls "$d/stills" 2>&1)"; return 1; }
    [[ $(ffprobe -v error -show_entries stream=width -of default=nw=1:nk=1 "$d/stills/bad_00-00-01.502_line_rows.png") -eq 1440 ]] \
        || { echo "rows still of a 48-row streak is not at 2x"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/lines.json" \
        --alignment "$d/align_src.json" 2>&1) \
        || { echo "classifier failed on line events against the clean DVD: $out"; return 1; }
    grep -qE '^Summary:   2 DV only$' <<<"$out" || { echo "line event absent from the DVD not recognised: $out"; return 1; }
    # A dense stretch -- three streaks within the cluster window -- gets a
    # verdict of its own under --all-events from the balance of its events.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)
streak = np.random.default_rng(11).integers(0, 256, size=(24, W), dtype=np.uint8)
for f in (20, 45, 70):
    y = raw[f * fs:f * fs + W * H].reshape(H, W)
    for r in range(48, 96, 2):
        y[r] = streak[(r - 48) // 2]
raw.tofile(f"{d}/stretch.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/stretch.yuv" \
        -c:v dvvideo -f rawvideo "$d/stretch.dv" || { echo "could not encode the stretch DV"; return 1; }
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/stretch.yuv" \
        -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_stretch.mpg" || { echo "could not encode the stretch MPEG-2"; return 1; }
    for v in stretch src; do
        printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' \
            "$d/dvd_$v.mpg" "$d/stretch.dv" > "$d/align_stretch_$v.json"
    done
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --lines \
        --events-json "$d/stretch.json" "$d/stretch.dv" 2>&1) || { echo "line scan failed on the stretch: $out"; return 1; }
    grep -qF 'Line events: 3 in 1 cluster(s)' <<<"$out" || { echo "stretch not clustered: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --all-events --events "$d/stretch.json" \
        --alignment "$d/align_stretch_stretch.json" 2>&1) \
        || { echo "classifier failed on the stretch: $out"; return 1; }
    grep -qE '^  00:00:00\.66[0-9]-00:00:02\.3[0-9]{2} +3 +3 +0 +0  tape region' <<<"$out" \
        || { echo "stretch on the DVD not judged a tape region: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --all-events --events "$d/stretch.json" \
        --alignment "$d/align_stretch_src.json" 2>&1) \
        || { echo "classifier failed on the stretch against the clean DVD: $out"; return 1; }
    grep -qE '^  00:00:00\.66[0-9]-00:00:02\.3[0-9]{2} +3 +0 +3 +0  playback' <<<"$out" \
        || { echo "stretch absent from the DVD not judged a playback fault: $out"; return 1; }
    # A field damaged across the whole frame lifts every DVD line, so no line
    # stands out of the frame; the frame stands out of the window instead.
    # The corruption is smooth (one field inverted and displaced) so DV
    # keeps the other field intact. An overbright frame is a spike.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8)
y = raw[45 * fs:45 * fs + W * H].reshape(H, W)
for r in range(0, 472, 2):
    y[r] = 255 - np.roll(y[r], 60)
y = raw[20 * fs:20 * fs + W * H].reshape(H, W)
y[:] = np.minimum(255, y.astype(np.int16) + 120).astype(np.uint8)
raw.tofile(f"{d}/whole.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/whole.yuv" \
        -c:v dvvideo -f rawvideo "$d/whole.dv" || { echo "could not encode the whole-field DV"; return 1; }
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/whole.yuv" \
        -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_whole.mpg" || { echo "could not encode the whole-field MPEG-2"; return 1; }
    for v in whole src; do
        printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' \
            "$d/dvd_$v.mpg" "$d/whole.dv" > "$d/align_whole_$v.json"
    done
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --lines \
        --events-json "$d/whole.json" "$d/whole.dv" 2>&1) || { echo "line scan failed on the whole field: $out"; return 1; }
    grep -qE 'line \(even field, rows 0-471' <<<"$out" || { echo "whole-field damage not reported as one line event: $out"; return 1; }
    grep -qE ' spike$' <<<"$out" || { echo "overbright frame not reported as a spike: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/whole.json" \
        --alignment "$d/align_whole_whole.json" 2>&1) \
        || { echo "classifier failed on the whole field: $out"; return 1; }
    grep -qE '^Summary:   2 on DVD$' <<<"$out" || { echo "whole-field damage on the DVD not recognised: $out"; return 1; }
    grep -qE 'DVD frame \+0 from the mapped time: field disparity [0-9.]+ across the frame' <<<"$out" \
        || { echo "whole-field damage not judged by the frame rule: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/whole.json" \
        --alignment "$d/align_whole_src.json" 2>&1) \
        || { echo "classifier failed on the whole field against the clean DVD: $out"; return 1; }
    grep -qE '^Summary:   2 DV only$' <<<"$out" || { echo "whole-field damage absent from the DVD not recognised: $out"; return 1; }
    # At a recording break the offset steps: the DV loses ten frames (50-59)
    # where the DVD's recorder muted for three and dropped seven frames of
    # time. A streak on the tape 15 frames after the break is then 7 frames
    # earlier on the DVD than the zero-offset alignment says -- beyond the
    # six-frame search -- so it reads "on DVD" only if the break's anchors
    # correct the model before the streak is judged, with both anchors
    # added (the one the model already agrees with too) so the correction
    # is a step at the break and not a ramp from the start of the file.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8).reshape(90, fs)
streak = np.random.default_rng(7).integers(0, 256, size=(24, W), dtype=np.uint8)
y = raw[75, :W * H].reshape(H, W)
for r in range(48, 96, 2):
    y[r] = streak[(r - 48) // 2]
dv = raw.copy()
dv[50:60, :W * H] = 16
dv.tofile(f"{d}/step.yuv")
mute = raw[50:53].copy(); mute[:, :W * H] = 16
np.concatenate([raw[:50], mute, raw[60:]]).tofile(f"{d}/dvd_step.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/step.yuv" \
        -c:v dvvideo -f rawvideo "$d/step.dv" || { echo "could not encode the stepped DV"; return 1; }
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/dvd_step.yuv" \
        -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_step.mpg" || { echo "could not encode the stepped MPEG-2"; return 1; }
    printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' "$d/dvd_step.mpg" "$d/step.dv" > "$d/align_step.json"
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --field-bands 10 \
        --events-json "$d/step.json" "$d/step.dv" 2>&1) || { echo "detector failed on the stepped DV: $out"; return 1; }
    grep -qF 'Detected 2 event(s)' <<<"$out" || { echo "expected the break and the streak after it: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/step.json" \
        --alignment "$d/align_step.json" --alignment-out "$d/align_step_out.json" 2>&1) \
        || { echo "classifier failed on the stepped pair: $out"; return 1; }
    grep -q '^Alignment: 2 point(s) added at break anchors before the events are judged$' <<<"$out" \
        || { echo "the break's two anchors were not added before judging: $out"; return 1; }
    grep -qE '^Summary:   2 on DVD$' <<<"$out" || { echo "the streak beyond the break was not found on the DVD: $out"; return 1; }
    grep -qE '^  repair    #2   DV 00:00:02\.50[0-9] \(frame 75\), DVD 00:00:02\.26[0-9]: single-field fill, even lines, band 2/10' <<<"$out" \
        || { echo "the streak was not mapped by the stepped model (DVD frame 68): $out"; return 1; }
    python3 - "$d/align_step_out.json" <<'PY' || { echo "the update does not hold the break's two anchors: $(cat "$d/align_step_out.json")"; return 1; }
import json, sys
pts = [(round(p["secs"], 2), round(p["offset"], 2)) for p in json.load(open(sys.argv[1]))["offset_points"]]
sys.exit(0 if pts == [(1.63, 0.0), (1.77, -0.23)] else 1)
PY
    # A static scene on the DVD across the DV's blank: every frame repeats
    # the last good picture at thumbnail scale (a frame-hold candidate) but
    # carries fresh noise at full resolution, so the hold is rejected and
    # the frames counted as pictures -- and the map in the still's title
    # must say so too, not keep the candidates' h.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8).reshape(90, fs)
rng = np.random.default_rng(5)
for f in range(50, 60):
    raw[f] = raw[49]
    y = raw[f, :W * H].astype(np.int16)
    raw[f, :W * H] = np.clip(y + rng.integers(-6, 7, size=y.shape), 0, 255).astype(np.uint8)
raw.tofile(f"{d}/dvd_still.yuv")
PY
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/dvd_still.yuv" \
        -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_still.mpg" || { echo "could not encode the static-scene MPEG-2"; return 1; }
    printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' "$d/dvd_still.mpg" "$d/step.dv" > "$d/align_still.json"
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/step.json" \
        --alignment "$d/align_still.json" --json "$d/verdict_still.json" 2>&1) \
        || { echo "classifier failed on the static-scene pair: $out"; return 1; }
    grep -qE '10 frames between \(10 flat\); DVD last good 00:00:01\.63[0-9], first good 00:00:02\.00[0-9], 10 frames between \(10 picture\)' <<<"$out" \
        || { echo "a static scene with tape noise was taken for a frame hold: $out"; return 1; }
    python3 -c "import json,sys; b=json.load(open(sys.argv[1]))['results'][0]['break']; sys.exit(0 if b['dvd_map']=='aaaaaaaaaa' else 1)" "$d/verdict_still.json" \
        || { echo "rejected frame holds still mapped as h: $(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['results'][0]['break']['dvd_map'])" "$d/verdict_still.json")"; return 1; }
    # A dark scene the detector takes for a blank (ten frames at a third of
    # their brightness, no flat frame), on a pair whose transfers differ by
    # 3% of each frame at every frame (one carries sparkle the other does
    # not): the same-picture check must not fail it on a fixed 2% when the
    # good frames beside the event differ by that much themselves -- the
    # DVD carries the same dark pictures, so the verdict is same picture.
    # With a block of garbage on one event frame (30 rows, over the good
    # frames' allowance) the pictures are not the same.
    python3 - "$d" <<'PY'
import sys, numpy as np
d = sys.argv[1]; W, H = 720, 480; fs = W * H + 2 * (W // 4) * H
raw = np.fromfile(f"{d}/src.yuv", dtype=np.uint8).reshape(90, fs)
dark = raw.copy()
for f in range(50, 60):
    dark[f, :W * H] = (raw[f, :W * H].astype(np.float32) * 0.35).astype(np.uint8)
dark.tofile(f"{d}/dark.yuv")
rng = np.random.default_rng(9)
dvd = dark.copy()
for f in range(90):
    y = dvd[f, :W * H]
    idx = rng.choice(W * H, size=int(0.03 * W * H), replace=False)
    y[idx] = np.minimum(255, y[idx].astype(np.int16) + 60).astype(np.uint8)
dvd.tofile(f"{d}/dvd_dark.yuv")
y = dark[52, :W * H].reshape(H, W)              # a frame the check samples
y[200:230] = rng.integers(0, 256, size=(30, W), dtype=np.uint8)
dark.tofile(f"{d}/dark_block.yuv")
PY
    for v in dark dark_block; do
        ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/$v.yuv" \
            -c:v dvvideo -f rawvideo "$d/$v.dv" || { echo "could not encode the dark-scene DV ($v)"; return 1; }
        printf '{"left_file": "%s", "right_file": "%s", "offset": 0.0}\n' "$d/dvd_dark.mpg" "$d/$v.dv" > "$d/align_$v.json"
    done
    ffmpeg -v error -y -f rawvideo -pix_fmt yuv411p -s 720x480 -r 30000/1001 -i "$d/dvd_dark.yuv" \
        -c:v mpeg2video -q:v 2 -an -f mpeg "$d/dvd_dark.mpg" || { echo "could not encode the sparkled MPEG-2"; return 1; }
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --field-bands 10 \
        --events-json "$d/dark.json" "$d/dark.dv" 2>&1) || { echo "detector failed on the dark scene: $out"; return 1; }
    grep -qE '00:00:01\.66[0-9] +0\.334s +10 +[0-9.]+ +[0-9.]+ +blank$' <<<"$out" || { echo "the dark scene was not read as a ten-frame blank: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/dark.json" \
        --alignment "$d/align_dark.json" 2>&1) || { echo "classifier failed on the dark scene: $out"; return 1; }
    grep -qE '^Summary:   1 same picture$' <<<"$out" || { echo "a dark scene carried by both transfers was not judged the same picture: $out"; return 1; }
    grep -qE 'the DV.s frames through the event are all on the DVD \(at most [23]\.[0-9]% of a frame differs; the good frames beside it differ by 2\.[0-9]%, so up to [34]\.[0-9]% passes\)' <<<"$out" \
        || { echo "the same-picture allowance was not taken from the good frames beside the event: $out"; return 1; }
    out=$(python3 "$dir/detect_dropouts.py" --no-view-script --field-bands 10 \
        --events-json "$d/dark_block.json" "$d/dark_block.dv" 2>&1) || { echo "detector failed on the dark scene with a block: $out"; return 1; }
    grep -qE '00:00:01\.66[0-9] +0\.334s +10 +[0-9.]+ +[0-9.]+ +blank$' <<<"$out" || { echo "the dark scene with a block was not read as one ten-frame blank: $out"; return 1; }
    out=$(python3 "$dir/judge_dropouts.py" --events "$d/dark_block.json" \
        --alignment "$d/align_dark_block.json" 2>&1) || { echo "classifier failed on the dark scene with a block: $out"; return 1; }
    grep -qE '^Summary:.*same picture' <<<"$out" && { echo "a block of garbage on an event frame was passed as the same picture: $out"; return 1; }
    # The check may fail by measurement or stop before it measures -- here
    # the block changes the frame enough that no DVD frame of the window
    # correlates with it -- but either way it says which, and quotes the
    # allowance. Reporting a measurement that was never taken is the bug
    # this guards: "0.0% of a frame differs" reads as perfect agreement.
    grep -qE 'not the same pictures \((([0-9.]+% of a frame differs)|(DV frame [0-9]+ [a-z ]+(no DVD frame of the window \(best correlation [0-9.]+, 0\.9 needed\)|flat, so it is on no picture))); the good frames beside it differ by 2\.[0-9]%, so up to [34]\.[0-9]% passes\)' <<<"$out" \
        || { echo "the failed same-picture check is not reported with its allowance: $out"; return 1; }
    grep -qF 'not the same pictures (0.0% of a frame differs' <<<"$out" \
        && { echo "a comparison that never ran was reported as 0.0% differing: $out"; return 1; }
    return 0
}

# Pin both YDIF signatures and their guard rails. One bad frame creates exactly
# two high transitions; alternating corrupt frames create a sustained run. A
# scene cut has only one transition, while low-contrast alternation can clear a
# deliberately low YDIF threshold but must still fail both corruption guards.
t_dropout_ydif_matrix() {
    local d="$TMPROOT/dropout_ydif"; mkdir -p "$d"
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out

    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30),235,126)':cb=128:cr=128" \
        -c:v ffv1 "$d/spike.mkv" \
        || { echo "could not build the single-frame YDIF fixture"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-view-script "$d/spike.mkv" 2>&1) \
        || { echo "dropout detector failed on the YDIF spike: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "single-frame corruption did not produce exactly one event: $out"; return 1; }
    grep -qE '00:00:01\.000 +0\.033s +1 +235\.0 +235\.0 +spike' <<<"$out" \
        || { echo "single-frame YDIF range or classification is wrong: $out"; return 1; }

    # Unlike the earlier constant controls, this has the reportable
    # flash-plus-blank shape but is shorter than the three-frame minimum.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30),235,if(eq(N,31),16,126))':cb=128:cr=128" \
        -c:v ffv1 "$d/short_yavg.mkv" \
        || { echo "could not build the short YAVG near-miss"; return 1; }
    out=$(python3 "$detector" --no-ydif --no-view-script "$d/short_yavg.mkv" 2>&1) \
        || { echo "dropout detector failed on the short-flash control: $out"; return 1; }
    grep -qF 'No dropout events detected.' <<<"$out" \
        || { echo "a two-frame flash/blank bypassed the YAVG minimum-length guard: $out"; return 1; }

    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(between(N,30,35),if(mod(N,2),235,16),126)':cb=128:cr=128" \
        -c:v ffv1 "$d/corrupt.mkv" \
        || { echo "could not build the sustained YDIF fixture"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-view-script "$d/corrupt.mkv" 2>&1) \
        || { echo "dropout detector failed on sustained corruption: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "sustained corruption did not produce exactly one event: $out"; return 1; }
    grep -qE '00:00:01\.000 +0\.233s +7 +235\.0 +16\.0 +corrupt' <<<"$out" \
        || { echo "sustained YDIF range or classification is wrong: $out"; return 1; }

    # A single frame that differs spatially but not in average luma produces
    # the full two-transition spike signature, so only the YAVG-deviation guard
    # rejects it. That is what separates a corrupt frame from camera motion:
    # a glitch causes an abrupt luma excursion, a moving pattern does not.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30),if(mod(floor(X/8)+floor(Y/8),2),16,236),126)':cb=128:cr=128" \
        -c:v ffv1 "$d/pattern.mkv" \
        || { echo "could not build the equal-luma spike control"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-view-script "$d/pattern.mkv" 2>&1) \
        || { echo "dropout detector failed on the equal-luma control: $out"; return 1; }
    grep -qF 'No dropout events detected.' <<<"$out" \
        || { echo "a frame whose luma matches its neighbours was reported as a spike: $out"; return 1; }

    # One lasting level change is a scene cut: only its first transition is
    # high, so it must not be mistaken for the two-transition spike signature.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(gte(N,30),235,126)':cb=128:cr=128" \
        -c:v ffv1 "$d/cut.mkv" \
        || { echo "could not build the scene-cut control"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-view-script "$d/cut.mkv" 2>&1) \
        || { echo "dropout detector failed on the scene-cut control: $out"; return 1; }
    grep -qF 'No dropout events detected.' <<<"$out" \
        || { echo "a single scene-cut transition was reported as corruption: $out"; return 1; }

    # This run clears the supplied threshold (5) but peaks far below 60 and
    # has luma stdev below 10, so neither corruption guard admits it.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(between(N,30,35),if(mod(N,2),132,120),126)':cb=128:cr=128" \
        -c:v ffv1 "$d/motion.mkv" \
        || { echo "could not build the guarded-motion control"; return 1; }
    out=$(python3 "$detector" --no-yavg --ydif-threshold 5 --no-view-script \
        "$d/motion.mkv" 2>&1) \
        || { echo "dropout detector failed on the guarded-motion control: $out"; return 1; }
    grep -qF 'No dropout events detected.' <<<"$out" \
        || { echo "a modest sustained YDIF run bypassed both corruption guards: $out"; return 1; }
}

# Exercise the complete row-band decode path with a localized transient, then
# isolate each algorithmic guard with synthetic per-band metric series. A
# single silent video cannot prove which of several gates rejected it.
t_dropout_row_band_matrix() {
    local d="$TMPROOT/dropout_rows"; mkdir -p "$d"
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out

    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30)*between(Y,30,59),235,126)':cb=128:cr=128" \
        -c:v ffv1 "$d/band.mkv" \
        || { echo "could not build the localized row-band fixture"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-ydif --rows 4 \
        --row-crop-bottom 0 --no-view-script "$d/band.mkv" 2>&1) \
        || { echo "dropout detector failed on the row-band fixture: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "localized row defect did not produce exactly one event: $out"; return 1; }
    grep -qE '00:00:01\.000 +0\.067s +2 +109\.0 +109\.0 +band' <<<"$out" \
        || { echo "row-band range or classification is wrong: $out"; return 1; }

    python3 - "$detector" <<'PY' \
        || { echo "one or more row-band detector guards are ineffective"; return 1; }
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("detect_dropouts", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Read the shipped defaults rather than restating them. A duplicated copy
# would keep testing the old values after a default changed, so relaxing a
# guard in the constants would leave every control below still passing.
DEFAULTS = dict(ratio=mod.ROW_RATIO_DEFAULT, floor=mod.ROW_FLOOR_DEFAULT,
                min_frames=mod.ROW_MIN_FRAMES_DEFAULT, jump=mod.ROW_JUMP_DEFAULT,
                baseline_win=mod.ROW_BASELINE_WIN_DEFAULT,
                return_frac=mod.ROW_RETURN_FRAC_DEFAULT)

# Each control sits just inside a guard, so a default moved past it would make
# that control vacuous instead of failing. Assert the margins the fixtures
# below rely on.
assert DEFAULTS["floor"] > 5.0, f"floor default {DEFAULTS['floor']} no longer excludes the 5.0 quiet control"
assert DEFAULTS["ratio"] > 1.0, f"ratio default {DEFAULTS['ratio']} no longer distinguishes one band from a flash"
assert DEFAULTS["jump"] > 1.25, f"jump default {DEFAULTS['jump']} no longer rejects the 40->50 busy control"
assert 0.0 < DEFAULTS["return_frac"] < 1.0, f"return_frac default {DEFAULTS['return_frac']} is not a fraction of the run peak"
assert DEFAULTS["min_frames"] == 1, f"minimum-run default is {DEFAULTS['min_frames']}, expected 1 frame"

def detect(bands, **overrides):
    args = dict(DEFAULTS)
    args.update(overrides)
    return mod.detect_row_band_events(bands, **args)

def empty():
    return [[0.0] * 40 for _ in range(4)]

# Canonical two-transition local defect.
local = empty()
local[1][20:22] = [100.0, 100.0]
events = detect(local)
assert len(events) == 1 and events[0]["start_frame"] == 20
assert events[0]["frame_count"] == 2 and events[0]["hot_band"] == 1

# Absolute floor: spatially and temporally isolated, but too quiet.
quiet = empty()
quiet[1][20:22] = [5.0, 5.0]
assert not detect(quiet), "absolute floor admitted a quiet excursion"
assert detect(quiet, floor=0.0), "floor control never reaches an event"

# Spatial ratio: a full-frame flash raises all bands together.
flash = empty()
for band in flash:
    band[20:22] = [100.0, 100.0]
assert not detect(flash), "spatial ratio admitted a full-frame flash"
assert detect(flash, ratio=0.0), "spatial-ratio control never reaches an event"

# Temporal jump: a band already busy at 40 does not make a 50-unit spike.
busy = empty()
busy[1][0:20] = [40.0] * 20
busy[1][20:22] = [50.0, 50.0]
assert not detect(busy), "temporal jump admitted an already-busy band"
assert detect(busy, jump=0.0), "temporal-jump control never reaches an event"

# Return gate: a newly hot band that stays hot is motion onset, not a transient.
sustained = empty()
sustained[1][20:] = [100.0] * 20
assert not detect(sustained), "return gate admitted a band that stayed hot"
assert detect(sustained, return_frac=2.0), "return control never reaches an event"

# Minimum run: one flagged transition is shorter than a two-frame requirement.
short = empty()
short[1][20] = 100.0
assert not detect(short, min_frames=2), "minimum run admitted a short event"
assert detect(short, min_frames=1), "minimum-run control never reaches an event"

# End of the window: a run reaching the last decoded frame has nothing after
# it to return to baseline in, so the return gate cannot be applied at all.
# Untested is not passed -- reading the absent frames as quiet would hand a
# pan at the end of a scan the one piece of evidence that tells it from a
# dropout, and hand it perfect confirmation.
tail = empty()
tail[1][38:40] = [100.0, 100.0]
assert not detect(tail), "return gate confirmed a run with no frames after it"
inside = empty()
inside[1][36:38] = [100.0, 100.0]
assert detect(inside), "control: the same run with frames after it is an event"

# The field-disparity detector applies the same gates to |even - odd| within
# the frame, and has the same end of window.
def field(bands, **overrides):
    args = dict(ratio=mod.FIELD_RATIO_DEFAULT, floor=mod.FIELD_FLOOR_DEFAULT,
                min_frames=mod.FIELD_MIN_FRAMES_DEFAULT, jump=mod.FIELD_JUMP_DEFAULT,
                baseline_win=mod.FIELD_BASELINE_WIN_DEFAULT,
                return_frac=mod.FIELD_RETURN_FRAC_DEFAULT)
    args.update(overrides)
    return mod.detect_field_disparity_events(bands, **args)

f_tail = empty()
f_tail[1][38:40] = [100.0, 100.0]
assert not field(f_tail), "field return gate confirmed a run with no frames after it"
f_inside = empty()
f_inside[1][36:38] = [100.0, 100.0]
assert field(f_inside), "control: the same field run with frames after it is an event"
PY
}

# The series are the record every later question is answered from: what each
# pass measured at every moment, not only the moments it objected to. That
# only works if a row says which frame of the file it is and when -- audio
# windows are not video frames and cannot be read as them -- and if the
# documented colon duration reaches the export, where a float() of
# "00:00:01" is a crash. The DV recording times are a read of fixed-size DV
# frames, so they are asked only of DV.
t_dropout_series_export() {
    local d; d=$(workdir dropout_series ntsc.dv interlaced.mpg)
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out

    python3 "$detector" --audio --no-view-script "$d/ntsc.dv" >/dev/null 2>&1 \
        && { echo "--audio was accepted with nowhere to write the figures"; return 1; }

    out=$(python3 "$detector" --lines --rows 4 --row-spatial --field-bands 4 --audio \
        --duration 00:00:01 --series "$d/series" --no-view-script "$d/ntsc.dv" 2>&1) \
        || { echo "detector failed with --series and a colon duration: $out"; return 1; }
    grep -qF "not a raw DV stream" <<<"$out" \
        && { echo "the raw DV fixture was not recognised: $out"; return 1; }

    # DV in a container reports the same codec, and its frames sit behind
    # container headers where the fixed-size arithmetic would walk off.
    ffmpeg -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$d/wrapped.avi" \
        || { echo "could not wrap the DV fixture in an AVI"; return 1; }
    out=$(python3 "$detector" --no-yavg --no-ydif --duration 00:00:01 \
        --series "$d/avi_series" --no-view-script "$d/wrapped.avi" 2>&1) \
        || { echo "detector failed on DV in an AVI: $out"; return 1; }
    grep -qF "not a raw DV stream; skipped" <<<"$out" \
        || { echo "DV inside a container was read as a raw DV stream: $out"; return 1; }
    [[ -f "$d/avi_series/dv_recording_time.tsv.gz" ]] \
        && { echo "DV inside a container produced a recording-time series"; return 1; }

    out=$(python3 "$detector" --no-yavg --no-ydif --duration 00:00:01 \
        --series "$d/mpg_series" --no-view-script "$d/interlaced.mpg" 2>&1) \
        || { echo "detector failed on the MPG with --series: $out"; return 1; }
    grep -qF "not a raw DV stream; skipped" <<<"$out" \
        || { echo "the DV-only recording-time read was attempted on an MPG: $out"; return 1; }
    [[ -f "$d/mpg_series/dv_recording_time.tsv.gz" ]] \
        && { echo "an MPG produced a DV recording-time series"; return 1; }

    out=$(python3 "$detector" --lines --rows 4 --field-bands 4 --start-time 00:00:00.500 \
        --duration 00:00:00.300 --series "$d/seek_series" --no-view-script "$d/ntsc.dv" 2>&1) \
        || { echo "detector failed with a seek and --series: $out"; return 1; }

    python3 - "$d" <<'PY'
import gzip, pathlib, sys
d = sys.argv[1]

def series(path):
    with gzip.open(path, "rt", encoding="utf-8") as fh:
        head = fh.readline().rstrip("\n").split("\t")
        return head, [dict(zip(head, line.rstrip("\n").split("\t"))) for line in fh]

head, rows = series(f"{d}/series/frame_metrics.tsv.gz")
assert "frame" in head and "secs" in head, f"frame metrics are not addressable: {head}"
assert len(rows) > 25, f"one second of NTSC produced {len(rows)} rows of frame metrics"
assert "YAVG" in head and "checksum" in head, f"the measurements are missing: {head}"
frames = [int(r["frame"]) for r in rows]
secs = [float(r["secs"]) for r in rows]
assert frames == list(range(frames[0], frames[0] + len(frames))), "frame numbers are not consecutive"
assert frames[0] == 0 and abs(secs[0]) < 1e-6, f"the series does not start at the start: {frames[0]}, {secs[0]}"
gaps = [b - a for a, b in zip(secs, secs[1:])]
assert all(abs(g - 1 / 29.97) < 1e-3 for g in gaps), f"timestamps are not one frame apart: {gaps[:4]}"

# Every table, not only this one: a series that cannot be addressed cannot
# be read against another series, an event, or a second scan of the tape.
written = sorted(p.name for p in pathlib.Path(f"{d}/series").glob("*.tsv.gz"))
assert written == ["audio.tsv.gz", "dv_recording_time.tsv.gz", "field_bands.tsv.gz",
                   "frame_metrics.tsv.gz", "line_summary.tsv.gz", "row_bands.tsv.gz",
                   "row_bands_sobel.tsv.gz", "whole_frame.tsv.gz"], written
for name in written:
    head, table = series(f"{d}/series/{name}")
    if name == "audio.tsv.gz":
        assert "secs" in head, f"{name} is not time-addressable: {head}"
        continue
    assert "frame" in head and "secs" in head, f"{name} is not addressable: {head}"
    assert table, f"{name} has no rows"
    numbers = [int(r["frame"]) for r in table]
    assert numbers == sorted(set(numbers)), f"{name} frame numbers are not increasing: {numbers[:4]}"
    assert numbers[0] >= 0 and float(table[0]["secs"]) >= 0.0, f"{name} starts before the file"

# The tables of one scan line up: the same row of each is the same frame.
per_frame = ["row_bands.tsv.gz", "row_bands_sobel.tsv.gz", "field_bands.tsv.gz",
             "whole_frame.tsv.gz", "frame_metrics.tsv.gz"]
firsts = {n: int(series(f"{d}/series/{n}")[1][0]["frame"]) for n in per_frame}
assert len(set(firsts.values())) == 1, f"the series do not start at the same frame: {firsts}"

# A seek moves both columns, in every table: they address the file, not the
# decode. Half a second of 29.97 is frame 15.
_, seeked = series(f"{d}/seek_series/frame_metrics.tsv.gz")
assert abs(float(seeked[0]["secs"]) - 0.5) < 0.05, f"seek not carried into the series: {seeked[0]['secs']}"
assert int(seeked[0]["frame"]) == 15, f"seek not carried into the frame numbers: {seeked[0]['frame']}"
for name in ("line_summary.tsv.gz", "row_bands.tsv.gz", "field_bands.tsv.gz", "whole_frame.tsv.gz"):
    _, table = series(f"{d}/seek_series/{name}")
    assert int(table[0]["frame"]) >= 15, f"{name} numbers frames from the decode, not the file: {table[0]['frame']}"
    assert float(table[0]["secs"]) >= 0.49, f"{name} times rows from the decode, not the file: {table[0]['secs']}"

# Audio windows are not video frames; each carries the time it covers.
head, rows = series(f"{d}/series/audio.tsv.gz")
assert "secs" in head, f"audio series is not time-addressable: {head}"
assert any(k.startswith("astats.") for k in head), f"audio was not measured: {head}"
times = [float(r["secs"]) for r in rows]
assert times == sorted(times) and times[0] >= 0.0, "audio timestamps are not in order"
PY
}

# Encoded-payload and decoded-frame comparisons answer deliberately different
# questions. Build variants that differ in exactly one dimension and make each
# tool accept or reject only the dimensions in its documented scope.
t_comparison_dimension_matrix() {
    local d; d=$(workdir compare_matrix progressive.mkv chapters.ogm.txt)
    local src="$d/progressive.mkv" failures=()

    # Container and chapter metadata change, encoded packets do not.
    cp -- "$src" "$d/metadata.mkv"
    mkvpropedit "$d/metadata.mkv" --chapters "$d/chapters.ogm.txt" >/dev/null 2>&1 \
        || { echo "could not add comparison metadata"; return 1; }
    ffmpeg -v error -y -i "$src" -map 0 -c copy "$d/remux.mp4" \
        || { echo "could not build remuxed comparison"; return 1; }

    # Change audio only while stream-copying video, then video only while
    # stream-copying audio. These prove the encoded comparator checks both.
    ffmpeg -v error -y -i "$src" -map 0 -c:v copy -af volume=0.5 -c:a aac "$d/audio_changed.mkv" \
        || { echo "could not build audio-only difference"; return 1; }
    ffmpeg -v error -y -i "$src" -map 0 -vf hue=s=0 -c:v libx264 -preset ultrafast \
        -c:a copy "$d/video_changed.mkv" \
        || { echo "could not build video-only difference"; return 1; }

    local pair rc
    for pair in metadata.mkv remux.mp4; do
        timeout 120 "$ROOT/compare/compare_encoded_streams.sh" "$src" "$d/$pair" \
            >/dev/null 2>&1 \
            || failures+=("encoded comparator rejected metadata/container-only change: $pair")
    done
    for pair in audio_changed.mkv video_changed.mkv; do
        timeout 120 "$ROOT/compare/compare_encoded_streams.sh" "$src" "$d/$pair" \
            >/dev/null 2>&1
        rc=$?
        (( rc == 1 )) \
            || failures+=("encoded comparator returned $rc for payload change $pair, expected 1")
    done

    # Decoded video is identical across metadata, remux and audio-only changes.
    # An explicit report path must remain absent when there is no mismatch.
    for pair in metadata.mkv remux.mp4 audio_changed.mkv; do
        local report="$d/${pair}.frames.tsv"
        timeout 120 "$ROOT/compare/compare_frames.sh" --report "$report" "$src" "$d/$pair" \
            >/dev/null 2>&1 \
            || failures+=("frame comparator rejected unchanged decoded video: $pair")
        [[ ! -e $report ]] \
            || failures+=("frame comparator wrote a difference report for identical video: $pair")
    done

    # Lossless synthetic streams make it possible to alter exactly frame 7;
    # unlike an H.264 re-encode, neighbouring frames cannot drift as collateral.
    ffmpeg -v error -y -f lavfi -i 'testsrc2=size=160x120:rate=10:duration=2' \
        -an -c:v ffv1 "$d/frames_base.mkv" \
        || { echo "could not build lossless frame baseline"; return 1; }
    ffmpeg -v error -y -f lavfi -i 'testsrc2=size=160x120:rate=10:duration=2' \
        -vf "drawbox=x=0:y=0:w=24:h=24:color=white:t=fill:enable='eq(n,7)'" \
        -an -c:v ffv1 "$d/frame7_changed.mkv" \
        || { echo "could not build one-frame difference"; return 1; }
    local exact_report="$d/one-frame.tsv"
    timeout 120 "$ROOT/compare/compare_frames.sh" --report "$exact_report" \
        "$d/frames_base.mkv" "$d/frame7_changed.mkv" >/dev/null 2>&1
    rc=$?
    (( rc == 1 )) || failures+=("one-frame difference returned $rc, expected 1")
    [[ -s $exact_report ]] || failures+=("one-frame difference produced no report")
    if [[ -s $exact_report ]]; then
        [[ $(wc -l <"$exact_report") -eq 2 ]] \
            || failures+=("one-frame report contains $(( $(wc -l <"$exact_report") - 1 )) mismatches, expected 1")
        awk -F'\t' 'NR==2 {exit !($1==7)}' "$exact_report" \
            || failures+=("one-frame report did not identify frame 7")
    fi

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

t_render_comparison_layouts() {
    local d="$TMPROOT/render_compare"; mkdir -p "$d"
    ffmpeg -v error -y -f lavfi -i 'color=red:size=160x120:rate=30:duration=1' \
        -an -c:v libx264 -pix_fmt yuv420p "$d/red.mp4" \
        || { echo "could not build red input"; return 1; }
    ffmpeg -v error -y -f lavfi -i 'color=blue:size=160x120:rate=30:duration=1' \
        -an -c:v libx264 -pix_fmt yuv420p "$d/blue.mp4" \
        || { echo "could not build blue input"; return 1; }

    timeout 120 "$ROOT/compare/render_video_comparison.sh" -d 0.8 -z 1 \
        "$d/red.mp4" "$d/blue.mp4" "$d/side.mp4" >/dev/null 2>&1 \
        || { echo "side-by-side render failed"; return 1; }
    timeout 120 "$ROOT/compare/render_video_comparison.sh" -w -d 0.8 -z 1 \
        "$d/red.mp4" "$d/blue.mp4" "$d/wipe.mp4" >/dev/null 2>&1 \
        || { echo "wipe render failed"; return 1; }

    local side_dims wipe_dims
    side_dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of default=nw=1:nk=1 "$d/side.mp4" | paste -sd x -)
    wipe_dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of default=nw=1:nk=1 "$d/wipe.mp4" | paste -sd x -)
    [[ $side_dims == 320x120 ]] || { echo "side-by-side dimensions are $side_dims, expected 320x120"; return 1; }
    [[ $wipe_dims == 160x144 ]] \
        || { echo "wipe dimensions are $wipe_dims, expected 160x144 including its 24px marker band"; return 1; }

    # Average each half of the side-by-side frame and identify its dominant
    # channel. This proves LEFT and RIGHT were not swapped or duplicated.
    crop_colour() { # crop_colour <x>
        ffmpeg -v error -ss 0.2 -i "$d/side.mp4" -frames:v 1 \
            -vf "crop=160:120:$1:0,format=rgb24" -f rawvideo - 2>/dev/null \
            | python3 -c 'import sys
d=sys.stdin.buffer.read(); n=len(d)//3
if not n: raise SystemExit(1)
m=(sum(d[0::3])/n,sum(d[1::3])/n,sum(d[2::3])/n)
print("rgb"[max(range(3),key=lambda i:m[i])])'
    }
    [[ $(crop_colour 0) == r ]] || { echo "left pane is not the red LEFT input"; return 1; }
    [[ $(crop_colour 160) == b ]] || { echo "right pane is not the blue RIGHT input"; return 1; }

    for file in "$d/side.mp4" "$d/wipe.mp4"; do
        [[ -z $(astream "$file") ]] || { echo "comparison render unexpectedly contains audio: $file"; return 1; }
        ffmpeg -v error -xerror -i "$file" -f null - >/dev/null 2>&1 \
            || { echo "comparison render does not decode: $file"; return 1; }
    done
}

# Interactive comparison cannot be visually judged here, but its launch
# contract can be tested with real media and recording stubs for GUI programs.
# When the two inputs run at different frame rates, blink_compare.sh must
# sample both strips at one rate: pair i on each side is then the same
# elapsed time from its start, so an offset read off any pair is the same
# offset. A 60 fps copy of the 30 fps fixture has identical content at every
# instant, so every pair must match once the strips are on one clock -- and
# the 30 fps side must show each of its frames twice.
t_blink_mixed_frame_rates() {
    local d; d=$(workdir blink_mixed_fps progressive.mp4)
    ffmpeg -v error -y -i "$d/progressive.mp4" -vf fps=60 -an \
        -c:v libx264 -preset ultrafast -crf 12 -pix_fmt yuv420p "$d/right60.mp4" \
        || { echo "could not make a 60 fps copy of the fixture"; return 1; }
    local blink="$d/blink" out
    out=$(timeout 120 "$ROOT/compare/blink_compare.sh" -t 1.0 -o 0 -n 20 -r 1 \
        -d "$blink" "$d/progressive.mp4" "$d/right60.mp4" 2>&1) \
        || { echo "mixed-rate blink comparison failed: $out"; return 1; }
    grep -qF 'Both strips are sampled at 60/1' <<<"$out" \
        || { echo "the common (higher) rate was not chosen: $out"; return 1; }
    grep -qF 'the left side' <<<"$out" \
        || { echo "the slower side was not identified"; return 1; }
    [[ $(find "$blink/frames_left" -name '*.jpg' -printf . | wc -c) -eq 20 \
       && $(find "$blink/frames_right" -name '*.jpg' -printf . | wc -c) -eq 20 ]] \
        || { echo "both strips should hold 20 frames"; return 1; }
    grep -qF 'const FRAME_PERIOD = 0.016667' "$blink/index.html" \
        || { echo "the nudge period in the HTML is not one 60 fps frame"; return 1; }
    # Every pair matches: the lowest per-pair PSNR across the strip stays high.
    local worst
    worst=$(ffmpeg -v error -i "$blink/frames_left/frame_%04d.jpg" -i "$blink/frames_right/frame_%04d.jpg" \
        -lavfi 'psnr=stats_file=-' -f null - 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i ~ /^psnr_avg:/){split($i,a,":"); v=a[2]; if(v=="inf") v=99; if(min==""||v+0<min) min=v+0}} END{print min}')
    [[ -n $worst ]] && python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) > 35 else 1)' "$worst" \
        || { echo "pairs drift apart across the strip: worst PSNR ${worst:-none} dB"; return 1; }
    # The 30 fps side repeats each frame: odd and even strip frames pair up.
    cmp -s "$blink/frames_left/frame_0001.jpg" "$blink/frames_left/frame_0002.jpg" \
        && ! cmp -s "$blink/frames_left/frame_0002.jpg" "$blink/frames_left/frame_0003.jpg" \
        || { echo "the slower side's frames are not repeated in pairs"; return 1; }
}

# Save Offset records the offset of the pair on screen minus the nudge, so the
# centre pair must be exactly the pair whose offset the page holds. Asked for
# a time between frames, on an MPEG whose timestamps start at 0.523 s as a
# DVD's do, the strips once centred on the frame after the nearest one and
# the page kept the requested offset: matches made by eye were saved a frame
# low. The centre frames must be the ones the page names, by picture.
t_blink_centre_pair_is_the_saved_one() {
    local d; d=$(workdir blink_centre interlaced_long.mpg)
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -target ntsc-dv -an "$d/capture.dv" \
        || { echo "could not make the DV"; return 1; }
    local out
    out=$(timeout 120 "$ROOT/compare/blink_compare.sh" -t 2.51 -o 0.013 -n 10 -r 1 -d "$d/blink" -j "$d/blink" \
        "$d/interlaced_long.mpg" "$d/capture.dv" 2>&1) || { echo "blink_compare failed: $out"; return 1; }
    local line
    line=$(grep -E '^  Centre pair: LEFT [0-9.]+s, RIGHT [0-9.]+s, offset -?[0-9.]+s \(measured' <<<"$out") \
        || { echo "the centre pair was not measured: $out"; return 1; }
    python3 - "$d" "$line" <<'PY' || return 1
import re, subprocess, sys
import numpy as np
d, line = sys.argv[1], sys.argv[2]
left_t, right_t, offset = map(float, re.search(r"LEFT ([0-9.]+)s, RIGHT ([0-9.]+)s, offset (-?[0-9.]+)s", line).groups())
fps = 30000 / 1001
def gray(inputs, select=""):
    vf = (select + "," if select else "") + "scale=720:480"
    out = subprocess.run(["ffmpeg", "-v", "error"] + inputs + ["-vf", vf, "-frames:v", "1",
                          "-pix_fmt", "gray", "-f", "rawvideo", "-"], capture_output=True).stdout
    return np.frombuffer(out[:720 * 480], dtype=np.uint8).reshape(480, 720).astype(float)
start = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=start_time", "-of", "csv=p=0",
                              f"{d}/interlaced_long.mpg"], capture_output=True, text=True).stdout)
def mpg_at(t):          # the frame nearest t, by its own timestamp
    return gray(["-copyts", "-i", f"{d}/interlaced_long.mpg"], f"select='gte(t,{start + t - 0.5 / fps:.6f})'")
def pick(centre, candidates):
    return int(np.argmin([np.abs(centre - c).mean() for c in candidates])) - 2
centre_l = gray(["-i", f"{d}/blink/frames_left/frame_0006.jpg"])
centre_r = gray(["-i", f"{d}/blink/frames_right/frame_0006.jpg"])
lefts = [mpg_at(left_t + k / fps) for k in range(-2, 3)]
rights = [gray(["-i", f"{d}/capture.dv"], f"select='eq(n,{round(right_t * fps) + k})'") for k in range(-2, 3)]
bad = []
if pick(centre_l, lefts) != 0:
    bad.append(f"left centre is the frame {pick(centre_l, lefts):+d} from the {left_t} s it is named as")
if pick(centre_r, rights) != 0:
    bad.append(f"right centre is the frame {pick(centre_r, rights):+d} from the {right_t} s it is named as")
page = open(f"{d}/blink/index.html", encoding="utf-8").read()
if f"const savedOffset = ({offset} - adjustSecs);" not in page:
    bad.append("Save Offset does not start from the centre pair's offset")
if abs(offset - 0.013) * fps > 1.0:
    bad.append(f"the centre pair {offset} s is more than a frame from the 0.013 s asked for")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
}

# A moment in the first frames of one file has fewer frames before it than
# half the strip. Both strips must start the same number of frames before
# their centre, or the one clamped at the file's start slides against the
# other and nudge 0 shows two moments a second apart.
t_blink_near_a_files_start_keeps_the_centre_pair() {
    local d; d=$(workdir blink_start interlaced_long.mpg)
    ffmpeg -v error -y -i "$d/interlaced_long.mpg" -target ntsc-dv -an "$d/capture.dv" \
        || { echo "could not make the DV"; return 1; }
    local out
    out=$(timeout 120 "$ROOT/compare/blink_compare.sh" -t 1.0 -o 0.9 -n 20 -r 1 -d "$d/blink" -j "$d/blink" \
        "$d/interlaced_long.mpg" "$d/capture.dv" 2>&1) || { echo "blink_compare failed: $out"; return 1; }
    local line
    line=$(grep -E '^  Centre pair: LEFT [0-9.]+s, RIGHT [0-9.]+s, offset -?[0-9.]+s \(measured' <<<"$out") \
        || { echo "the centre pair was not measured: $out"; return 1; }
    python3 - "$d" "$line" <<'PY' || return 1
import re, subprocess, sys
import numpy as np
d, line = sys.argv[1], sys.argv[2]
left_t, right_t, offset = map(float, re.search(r"LEFT ([0-9.]+)s, RIGHT ([0-9.]+)s, offset (-?[0-9.]+)s", line).groups())
fps = 30000 / 1001
page = open(f"{d}/blink/index.html", encoding="utf-8").read()
nudge = int(re.search(r"const INITIAL_NUDGE = (\d+);", page).group(1))
def gray(inputs, select=""):
    vf = (select + "," if select else "") + "scale=720:480"
    out = subprocess.run(["ffmpeg", "-v", "error"] + inputs + ["-vf", vf, "-frames:v", "1",
                          "-pix_fmt", "gray", "-f", "rawvideo", "-"], capture_output=True).stdout
    return np.frombuffer(out[:720 * 480], dtype=np.uint8).reshape(480, 720).astype(float)
bad = []
if abs(right_t - 0.1) * fps > 1.0 or abs(offset - 0.9) * fps > 1.0:
    bad.append(f"the centre pair LEFT {left_t} s, RIGHT {right_t} s is not the moment asked for (0.1 s on the right)")
if nudge != round(right_t * fps):
    bad.append(f"the page's centre is frame {nudge}, not the {round(right_t * fps)} the right file has before its moment")
centre_r = gray(["-i", f"{d}/blink/frames_right/frame_{nudge + 1:04d}.jpg"])
rights = [gray(["-i", f"{d}/capture.dv"], f"select='eq(n,{round(right_t * fps) + k})'") for k in range(-2, 3)]
if int(np.argmin([np.abs(centre_r - c).mean() for c in rights])) != 2:
    bad.append("the right strip's centre frame is not the right file's frame at its moment")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
}

t_blink_comparison_workflows() {
    local d; d=$(workdir blink_workflows progressive.mp4 interlaced_long.mpg)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    local blink="$d/blink"
    timeout 120 "$ROOT/compare/blink_compare.sh" -t 0.2 -o 0.1 -n 2 -r 1 \
        -d "$blink" -l 'LEFT source' -L 'RIGHT source' -j "$d/survey" \
        "$d/progressive.mp4" "$d/right.mp4" >/dev/null 2>&1 \
        || { echo "blink_compare failed"; return 1; }
    [[ -s $blink/index.html ]] || { echo "blink comparator HTML was not produced"; return 1; }
    [[ $(find "$blink/frames_left" -type f -name '*.jpg' -printf . | wc -c) -eq 2 ]] \
        || { echo "blink comparator did not produce two left frames"; return 1; }
    [[ $(find "$blink/frames_right" -type f -name '*.jpg' -printf . | wc -c) -eq 2 ]] \
        || { echo "blink comparator did not produce two right frames"; return 1; }
    grep -qF 'left_label:      "LEFT source"' "$blink/index.html" \
        || { echo "left role/label missing from blink HTML"; return 1; }
    grep -qF 'right_label:     "RIGHT source"' "$blink/index.html" \
        || { echo "right role/label missing from blink HTML"; return 1; }
    grep -qF 'LEFT−RIGHT 0.1s' "$blink/index.html" \
        || { echo "timeline offset missing from blink HTML"; return 1; }
    grep -qF 'Save Offset' "$blink/index.html" \
        || { echo "alignment save control was not injected"; return 1; }

    # Regression: changing the browser's nudge range must not change the frame
    # represented by the requested alignment timestamp. Older extraction
    # sought relative to the beginning of each strip, so a long strip and a
    # short strip could decode different MPEG frames at their nominal centre.
    local blink_short="$d/blink-short" blink_long="$d/blink-long"
    timeout 120 "$ROOT/compare/blink_compare.sh" -t 1.5 -o 0 -n 2 -r 1 \
        -d "$blink_short" "$d/progressive.mp4" "$d/right.mp4" >/dev/null 2>&1 \
        || { echo "short blink comparison failed"; return 1; }
    timeout 120 "$ROOT/compare/blink_compare.sh" -t 1.5 -o 0 -n 20 -r 1 \
        -d "$blink_long" "$d/progressive.mp4" "$d/right.mp4" >/dev/null 2>&1 \
        || { echo "long blink comparison failed"; return 1; }
    cmp -s "$blink_short/frames_left/frame_0002.jpg" \
        "$blink_long/frames_left/frame_0011.jpg" \
        || { echo "blink target frame changes with comparison window length"; return 1; }
    local too_wide_output
    if too_wide_output=$(timeout 120 "$ROOT/compare/blink_compare.sh" \
        -t 1.5 -o 0 -n 60 -r 15 -d "$d/blink-too-wide" \
        "$d/interlaced_long.mpg" "$d/interlaced_long.mpg" 2>&1); then
        echo "blink comparator accepted a half-window wider than its target preroll"
        return 1
    fi
    grep -qF 'exceeds the fixed 15s target preroll' <<<"$too_wide_output" \
        || { echo "wide-window refusal did not explain the target-preroll limit"; return 1; }

    local calls="$d/survey-calls" stub="$d/blink-recorder"
    cat >"$stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\0' "$@" >>"$BLINK_STUB_LOG"
printf '\n' >>"$BLINK_STUB_LOG"
out=""
while (($#)); do
    if [[ $1 == -d ]]; then out=$2; shift 2; else shift; fi
done
mkdir -p "$out/frames_left" "$out/frames_right"
printf x >"$out/frames_left/frame_0001.jpg"
printf x >"$out/frames_right/frame_0001.jpg"
printf '<html></html>\n' >"$out/index.html"
STUB
    chmod +x "$stub"
    BLINK_STUB_LOG="$calls" timeout 120 "$ROOT/compare/blink_survey.sh" \
        -s 0 -e 1 -i 1 -n 2 -o 0.125 -d "$d/survey" -b "$stub" \
        -l 'LEFT survey' -L 'RIGHT survey' "$d/progressive.mp4" "$d/right.mp4" \
        >/dev/null 2>&1 || { echo "blink_survey failed"; return 1; }
    [[ -s $calls ]] || { echo "blink_survey never invoked blink_compare"; return 1; }
    [[ -s $d/survey/index.html ]] || { echo "survey index was not produced"; return 1; }
    python3 - "$calls" "$d/progressive.mp4" "$d/right.mp4" <<'PY' || return 1
import pathlib, sys
records = [[v for v in r.split('\0') if v] for r in pathlib.Path(sys.argv[1]).read_text().splitlines() if r]
if len(records) != 1:
    raise SystemExit(f"survey invoked comparator {len(records)} times, expected 1")
a = records[0]
def value(flag): return a[a.index(flag) + 1]
for flag, expected in {'-o':'0.125', '-n':'2', '-r':'1', '-l':'LEFT survey', '-L':'RIGHT survey'}.items():
    if value(flag) != expected:
        raise SystemExit(f"survey passed {flag}={value(flag)!r}, expected {expected!r}")
if a[-2:] != sys.argv[2:]:
    raise SystemExit("survey reversed or replaced the left/right inputs")
PY
}

t_alignment_audit_tools() {
    local d; d=$(workdir alignment_audits progressive.mp4)
    local sessions="$d/sessions" session="$d/sessions/compare_left_vs_right"
    mkdir -p "$d/empty-sessions"
    if "$ROOT/compare/audit_alignment_sessions.py" "$d/empty-sessions" \
        >"$d/empty-audit.log" 2>&1; then
        echo "session auditor accepted a directory with no alignment sessions"
        return 1
    fi
    [[ $(<"$d/empty-audit.log") == *"compare_*/alignment.json"* ]] || {
        echo "empty-session error did not explain the expected layout"; return 1;
    }
    mkdir -p "$session"
    cp -- "$d/progressive.mp4" "$d/left.mp4"
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    local left_size right_size
    left_size=$(stat -c %s "$d/left.mp4")
    right_size=$(stat -c %s "$d/right.mp4")
    python3 - "$session/alignment.json" "$d/left.mp4" "$d/right.mp4" \
        "$left_size" "$right_size" <<'PY'
import json, sys
path, left, right, left_size, right_size = sys.argv[1:]
data = {"left_file": left, "right_file": right,
        "left_file_size": int(left_size), "right_file_size": int(right_size),
        "offset": 0.0, "aligned_at_secs": 1.0,
        "offset_points": [
            {"secs": 0.5, "offset": 0.0,
             "extraction_revision": "fixed-target-preroll-v2"},
            {"secs": 1.0, "offset": 0.0,
             "extraction_revision": "fixed-target-preroll-v2"}]}
open(path, "w", encoding="utf-8").write(json.dumps(data, indent=2) + "\n")
PY
    python3 - "$d/requirements.json" <<'PY'
import json, sys
data={"sessions":[{"name":"compare_left_vs_right", "span":[0,2],
                   "checkpoints":[0.5,1.0]}]}
open(sys.argv[1],"w",encoding="utf-8").write(json.dumps(data)+"\n")
PY
    "$ROOT/compare/audit_alignment_sessions.py" "$sessions" \
        --requirements "$d/requirements.json" --json "$d/session-report.json" \
        >/dev/null || { echo "valid alignment session audit failed"; return 1; }
    python3 - "$d/session-report.json" <<'PY' || return 1
import json, sys
d=json.load(open(sys.argv[1]))
assert d["totals"]["errors"] == 0
assert d["sessions"][0]["missing_checkpoints"] == []
PY

    # A parent above the actual sessions directory must not pass an empty audit.
    if "$ROOT/compare/audit_alignment_sessions.py" "$d" >/dev/null 2>&1; then
        echo "session auditor accepted the wrong directory above the sessions"
        return 1
    fi
    # Required missing sessions must still produce their structured error report.
    if "$ROOT/compare/audit_alignment_sessions.py" "$d/empty-sessions" \
        --requirements "$d/requirements.json" --json "$d/missing-session.json" \
        >/dev/null 2>&1; then
        echo "session auditor accepted a missing required session"
        return 1
    fi
    python3 - "$d/missing-session.json" <<'PY' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
assert d["totals"]["errors"] == 1, d
assert d["sessions"][0]["errors"] == ["required session is missing"], d
PY

    python3 - "$d/requirements.json" <<'PY'
import json, sys
data={"sessions":[{"name":"compare_left_vs_right", "checkpoints":[1.8]}]}
open(sys.argv[1],"w",encoding="utf-8").write(json.dumps(data)+"\n")
PY
    if "$ROOT/compare/audit_alignment_sessions.py" "$sessions" \
        --requirements "$d/requirements.json" --tolerance 0.01 >/dev/null 2>&1; then
        echo "session auditor accepted a missing required checkpoint"
        return 1
    fi

    cp -- "$session/alignment.json" "$d/alignment-valid.json"
    python3 - "$session/alignment.json" <<'PY'
import json, sys
path=sys.argv[1]
data=json.load(open(path, encoding="utf-8"))
data["offset_points"][0].update(
    recovery_confidence="spot-check", recovery_nudge_frames="not-an-integer")
open(path,"w",encoding="utf-8").write(json.dumps(data,indent=2)+"\n")
PY
    if "$ROOT/compare/audit_alignment_sessions.py" "$sessions" \
        --json "$d/malformed-report.json" >/dev/null 2>&1; then
        echo "session auditor accepted malformed recovery metadata"
        return 1
    fi
    python3 - "$d/malformed-report.json" <<'PY' || return 1
import json, sys
d=json.load(open(sys.argv[1]))
assert any("invalid recovery metadata" in message
           for message in d["sessions"][0]["errors"]), d
PY
    cp -- "$d/alignment-valid.json" "$session/alignment.json"

    if python3 -S "$ROOT/compare/audit_alignment_points.py" \
        "$session/alignment.json" --output "$d/missing-modules-refusal.json" \
        >/dev/null 2>&1; then
        echo "visual auditor silently continued without Python modules"
        return 1
    fi
    python3 -S "$ROOT/compare/audit_alignment_points.py" \
        "$session/alignment.json" --continue-without-visual \
        --output "$d/missing-modules-continued.json" >/dev/null 2>&1 \
        || { echo "explicit continuation without visual modules failed"; return 1; }
    python3 - "$d/missing-modules-continued.json" <<'PY' || return 1
import json, sys
d=json.load(open(sys.argv[1]))
assert d["visual_audit_skipped"] is True
assert d["sessions"] == []
PY

}

t_alignment_visual_audit() {
    if ! python3 -c 'import cv2, numpy' >/dev/null 2>&1; then
        echo "needs Python modules cv2 and numpy"
        return 77
    fi

    local d; d=$(workdir alignment_visual_audit progressive.mp4)
    local session="$d/compare_left_vs_right"
    mkdir -p "$session"
    cp -- "$d/progressive.mp4" "$d/left.mp4"
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    python3 - "$session/alignment.json" "$d/left.mp4" "$d/right.mp4" <<'PY'
import json, sys
path, left, right = sys.argv[1:]
data = {"left_file": left, "right_file": right, "offset_points": [
    {"secs": 0.5, "offset": 0.0,
     "extraction_revision": "fixed-target-preroll-v2"},
    {"secs": 1.0, "offset": 0.0,
     "extraction_revision": "fixed-target-preroll-v2"}]}
open(path, "w", encoding="utf-8").write(json.dumps(data, indent=2) + "\n")
PY
    local before
    before=$(sha256sum "$session/alignment.json")
    if "$ROOT/compare/audit_alignment_points.py" "$session/alignment.json" \
        --frames 21 --max-nudge 1 --output "$d/invalid-point-report.json" \
        >/dev/null 2>&1; then
        echo "visual alignment auditor accepted --max-nudge 1"
        return 1
    fi
    "$ROOT/compare/audit_alignment_points.py" "$session/alignment.json" \
        --frames 21 --max-nudge 3 --output "$d/point-report.json" >/dev/null \
        || { echo "visual alignment-point audit failed"; return 1; }
    [[ $(sha256sum "$session/alignment.json") == "$before" ]] \
        || { echo "visual alignment auditor modified alignment.json"; return 1; }
    python3 - "$d/point-report.json" <<'PY' || return 1
import json, sys
d=json.load(open(sys.argv[1]))
assert d["read_only"] is True
rows=d["sessions"][0]["points"]
assert len(rows) == 2
assert all(row.get("nudge_frames") == 0 for row in rows), rows
PY
}

t_translated_chapter_cut_audit() {
    local d; d=$(workdir translated_cut_audit)
    mkdir -p "$d/source.annotations" "$d/translated.annotations"
    local filter="[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p"
    ffmpeg -v error -f lavfi -i 'color=red:size=160x120:rate=30000/1001:duration=1' \
        -f lavfi -i 'color=blue:size=160x120:rate=30000/1001:duration=1' \
        -filter_complex "$filter" -c:v ffv1 "$d/source.mkv" || return 1
    ffmpeg -v error -f lavfi -i 'color=red:size=160x120:rate=30000/1001:duration=1' \
        -f lavfi -i 'color=blue:size=160x120:rate=30000/1001:duration=1' \
        -filter_complex "$filter" -c:v mpeg2video -f mpeg "$d/translated.mpg" || return 1
    # 1.019 is 0.54 frames after the cut at 1.001: a player seeking there
    # shows the frame after the cut, so it is a non-cut mark, not a near one.
    printf 'dv_secs\ttc\ttitle\n0.500000\t00:00:00.500\tRed scene\n1.001000\t00:00:01.001\tBlue scene\n1.019000\t00:00:01.019\tBlue scene detail\n' \
        >"$d/source.annotations/chapters_raw.tsv"
    cp -- "$d/source.annotations/chapters_raw.tsv" \
        "$d/translated.annotations/chapters_raw.tsv"
    python3 - "$d/translated.annotations/chapter_seed_record.json" \
        "$d/source.annotations/chapters_raw.tsv" "$d/translated.mpg" <<'PY'
import json, sys
path, source, mpg = sys.argv[1:]
data={"dv_chapters_source":source,"mpg_file":mpg,"dv_span_secs":[0,1.020],
      "review_status":"UNREVIEWED","chapter_count":3}
open(path,"w",encoding="utf-8").write(json.dumps(data)+"\n")
PY
    # A relocated backup may retain absolute pointers to live media. It must
    # be reported as skipped rather than auditing the live MPG a second time.
    mkdir -p "$d/backup/translated.annotations"
    cp -- "$d/translated.annotations/chapter_seed_record.json" \
        "$d/backup/translated.annotations/chapter_seed_record.json"
    cp -- "$d/translated.annotations/chapters_raw.tsv" \
        "$d/backup/translated.annotations/chapters_raw.tsv"

    # A DV source remains unambiguous when same-stem derivatives coexist.
    touch "$d/source.dv" "$d/source.mp4"
    python3 - "$ROOT/chapters/audit_translated_chapter_cuts.py" \
        "$d/source.annotations/chapters_raw.tsv" "$d/source.dv" <<'PY' || return 1
import importlib.util, sys
spec=importlib.util.spec_from_file_location("audit",sys.argv[1])
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
assert module.source_media(module.Path(sys.argv[2])) == module.Path(sys.argv[3])
PY
    rm -f -- "$d/source.dv" "$d/source.mp4"
    local before_source before_target
    before_source=$(sha256sum "$d/source.annotations/chapters_raw.tsv")
    before_target=$(sha256sum "$d/translated.annotations/chapters_raw.tsv")
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d" \
        --json "$d/report.json" --manual-tsv "$d/manual.tsv" \
        --sample-rate 0 >/dev/null || return 1
    [[ $(sha256sum "$d/source.annotations/chapters_raw.tsv") == "$before_source" ]] || return 1
    [[ $(sha256sum "$d/translated.annotations/chapters_raw.tsv") == "$before_target" ]] || return 1
    python3 - "$d/report.json" "$d/manual.tsv" <<'PY' || return 1
import json, sys
report=json.load(open(sys.argv[1]))
assert report["read_only"] is True
assert report["counts"] == {"dv-non-cut": 2, "verified-cut": 1}, report
assert len(report["records"]) == 1, report
assert len(report["skipped_records"]) == 1, report
assert "not beside its referenced MPG" in report["skipped_records"][0]["reason"]
assert report["scan_summary"]["ffmpeg_invocations"] == 2, report
assert report["manual_review_count"] == 2
assert len(open(sys.argv[2],encoding="utf-8").read().splitlines()) == 3
PY
    printf 'record\tchapter\tstatus\tdv_mark\tmpg_mark\tmpg_delta_frames\ttitle\treason\ntranslated\t1\tdv-non-cut\t1.001000\t1.001000\t\tBlue scene\tsource DV mark is not on a detected cut\n' \
        >"$d/review.tsv"
    "$ROOT/chapters/review_translated_chapter_cuts.py" "$d/review.tsv" \
        --media-root "$d" --progress "$d/review.progress.json" --dry-run \
        >"$d/review-plan.txt" || return 1
    grep -Fq -- "'viewer-edit' '$d/translated.mpg'" "$d/review-plan.txt" \
        || { echo "manual-review wrapper did not select the flagged chapter"; return 1; }
    grep -Eq '^[[:space:]]*1[[:space:]]+1\.001' "$d/review-plan.txt" \
        || { echo "manual-review wrapper did not list the flagged chapter"; return 1; }
    [[ ! -e "$d/review.progress.json" ]] \
        || { echo "manual-review wrapper wrote progress during dry-run"; return 1; }
    printf 'missing\t1\tdv-non-cut\t1.001000\t1.001000\t\tMissing media\tsource DV mark is not on a detected cut\n' \
        >>"$d/review.tsv"
    python3 - "$d/review.progress.json" "$d/review.tsv" <<'PY'
import json, sys
data={"version":1,"completed":{"translated":{
    "reviewed_at":"2026-08-30T16:23:52-07:00", "chapters":[1],
    "manual_tsv":sys.argv[2]}}}
open(sys.argv[1],"w",encoding="utf-8").write(json.dumps(data)+"\n")
PY
    local sync_out
    sync_out=$("$ROOT/chapters/review_translated_chapter_cuts.py" "$d/review.tsv" \
        --media-root "$d" --progress "$d/review.progress.json" \
        --sync-reviewed-status 2>&1) || return 1
    grep -qF '[SKIP] incomplete review queue: missing' <<<"$sync_out" \
        || { echo "partial status synchronization did not report its skip"; return 1; }
    grep -qF '[REVIEWED] translated' <<<"$sync_out" \
        || { echo "an incomplete queue prevented synchronization of a completed one"; return 1; }
    python3 - "$d/translated.annotations/chapter_seed_record.json" <<'PY' || return 1
import json, sys
data=json.load(open(sys.argv[1],encoding="utf-8"))
assert data["review_status"] == "REVIEWED", data
assert data["reviewed_at"] == "2026-08-30T16:23:52-07:00", data
assert data["review_method"] == "translated-chapter-cut-audit", data
PY
}

# A seeded set the audit flags nothing on still has to be marked REVIEWED,
# or the DVD batch refuses it for good. The audit lists such a record in the
# manual queue with one "nothing flagged" row, and the review wrapper marks
# it, and a record whose only rows are control samples left out, without
# opening the viewer.
t_review_marks_nothing_flagged() {
    local d; d=$(workdir review_nothing_flagged interlaced.mpg ntsc.dv)
    local review="$ROOT/chapters/review_translated_chapter_cuts.py" out
    mv -- "$d/interlaced.mpg" "$d/single.mpg"
    cp -- "$d/single.mpg" "$d/sampled.mpg"
    mkdir -p "$d/ntsc.annotations" "$d/single.annotations" "$d/sampled.annotations"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOnly\n' >"$d/ntsc.annotations/chapters_raw.tsv"
    cp -- "$d/ntsc.annotations/chapters_raw.tsv" "$d/single.annotations/chapters_raw.tsv"
    cp -- "$d/ntsc.annotations/chapters_raw.tsv" "$d/sampled.annotations/chapters_raw.tsv"
    local name
    for name in single sampled; do
        python3 - "$d" "$name" <<'PY'
import json, sys
d, name = sys.argv[1:]
rec = {"dv_chapters_source": f"{d}/ntsc.annotations/chapters_raw.tsv", "mpg_file": f"{d}/{name}.mpg",
       "review_status": "UNREVIEWED", "chapter_count": 1}
open(f"{d}/{name}.annotations/chapter_seed_record.json", "w", encoding="utf-8").write(json.dumps(rec) + "\n")
PY
    done
    # The audit of `single`: its one mark is the file's start, nothing to inspect.
    rm -rf -- "$d/sampled.annotations"
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d" --json "$d/audit.json" \
        --manual-tsv "$d/review.tsv" --sample-rate 0 >/dev/null 2>&1 \
        || { echo "the audit failed: $(head -c 600 "$d/audit.json" 2>&1)"; return 1; }
    grep -qP '^single\t0\tnothing-flagged\t' "$d/review.tsv" \
        || { echo "the audit did not list the record it flagged nothing on: $(cat "$d/review.tsv")"; return 1; }
    mkdir -p "$d/sampled.annotations"
    cp -- "$d/ntsc.annotations/chapters_raw.tsv" "$d/sampled.annotations/chapters_raw.tsv"
    python3 - "$d" sampled <<'PY'
import json, sys
d, name = sys.argv[1:]
rec = {"dv_chapters_source": f"{d}/ntsc.annotations/chapters_raw.tsv", "mpg_file": f"{d}/{name}.mpg",
       "review_status": "UNREVIEWED", "chapter_count": 1}
open(f"{d}/{name}.annotations/chapter_seed_record.json", "w", encoding="utf-8").write(json.dumps(rec) + "\n")
PY
    printf 'sampled\t1\tverified-cut\t0.500000\t0.500000\t0\tOnly\tverification sample\n' >>"$d/review.tsv"

    out=$("$review" "$d/review.tsv" --media-root "$d" --progress "$d/progress.json" --dry-run 2>&1) \
        || { echo "the dry run failed: $out"; return 1; }
    for name in single sampled; do
        grep -qF "Would mark REVIEWED (the audit flagged nothing): $name" <<<"$out" \
            || { echo "the dry run did not name $name: $out"; return 1; }
    done
    [[ ! -e "$d/progress.json" ]] || { echo "the dry run recorded progress"; return 1; }
    grep -qF '"UNREVIEWED"' "$d/single.annotations/chapter_seed_record.json" \
        || { echo "the dry run changed a seed record"; return 1; }

    # --from chooses among every record, these included: starting at `single`
    # (a record with nothing flagged) leaves `sampled`, before it, alone.
    out=$("$review" "$d/review.tsv" --media-root "$d" --progress "$d/progress.json" \
        --from single --sync-reviewed-status 2>&1) || { echo "--from a cleared record failed: $out"; return 1; }
    grep -qF '"REVIEWED"' "$d/single.annotations/chapter_seed_record.json" \
        || { echo "--from single did not mark single: $out"; return 1; }
    grep -qF '"UNREVIEWED"' "$d/sampled.annotations/chapter_seed_record.json" \
        || { echo "--from single also marked the record before it: $out"; return 1; }

    out=$("$review" "$d/review.tsv" --media-root "$d" --progress "$d/progress.json" \
        --sync-reviewed-status 2>&1) || { echo "synchronising failed: $out"; return 1; }
    python3 - "$d" <<'PY' || { echo "the sets with nothing to inspect were not marked REVIEWED: $out"; return 1; }
import json, sys
d = sys.argv[1]
progress = json.load(open(f"{d}/progress.json", encoding="utf-8"))
for name in ("single", "sampled"):
    rec = json.load(open(f"{d}/{name}.annotations/chapter_seed_record.json", encoding="utf-8"))
    assert rec["review_status"] == "REVIEWED" and rec["review_method"] == "translated-chapter-cut-audit", rec
    assert progress["completed"][name]["nothing_flagged"] is True, progress
PY
}

# Placement measures instead of interpolating. The "DV" and the MPG are two
# copies of one picture sequence, the MPG with five frames prepended and three
# more inserted after the second scene, so the true offset is +5 and then +8.
# A cut chapter must land on the MPG cut's own timestamp; a non-cut chapter
# between two cut chapters that disagree must be decided by the pictures; the
# audit must then accept the whole set without a manual item beyond the file
# boundary; and the frame-exact tools must accept marks on the MPG's grid,
# which starts a fraction of a frame after zero.
# The DV/MPG pair the placement and apply tests share: three textured scenes
# with hard cuts, the MPG with five frames prepended and three inserted after
# the second scene (offsets +5 then +8), an audio lead-in so its frame grid
# starts a fraction of a frame after zero, and DV marks on frames 0, 90 (cut),
# 120, 180 (cut) and 210 seeded onto the MPG a few frames off.
make_mpg_placement_fixture() {  # make_mpg_placement_fixture <dir>
    local d=$1
    local fps='30000/1001'
    # Three textured scenes with hard cuts between them. testsrc2 moves, so
    # frames a few apart are distinguishable to the picture check.
    ffmpeg -v error -y \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003" \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003,hue=h=120,vflip" \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003,negate" \
        -filter_complex "[0:v][1:v][2:v]concat=n=3:v=1:a=0,format=yuv420p" \
        -c:v ffv1 "$d/tape.mkv" || return 1
    # Like a DVD, the audio starts before the first picture, so the MPG's
    # frame grid begins a fraction of a frame after player-time zero.
    ffmpeg -v error -y \
        -f lavfi -i "color=black:size=160x120:rate=$fps:duration=0.1668" \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003" \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003,hue=h=120,vflip" \
        -f lavfi -i "color=white:size=160x120:rate=$fps:duration=0.1001" \
        -f lavfi -i "testsrc2=size=160x120:rate=$fps:duration=3.003,negate" \
        -f lavfi -i "anullsrc=r=48000:cl=stereo:d=9.6" \
        -filter_complex "[0:v][1:v][2:v][3:v][4:v]concat=n=5:v=1:a=0,format=yuv420p,setpts=PTS+0.28/TB[v]" \
        -map '[v]' -map 5:a -c:v mpeg2video -q:v 2 -g 15 -c:a mp2 -vsync passthrough \
        -f mpeg "$d/disc.mpg" || return 1
    local frames; frames=$(ffprobe -v error -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$d/disc.mpg")
    [[ $frames == 278 ]] || { echo "MPG fixture has $frames frames, expected 278 (5+90+90+3+90)"; return 1; }

    mkdir -p "$d/tape.annotations" "$d/disc.annotations"
    # DV marks on the DV's frame timestamps: frames 0, 90 (cut), 120, 180 (cut), 210.
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tStart\n3.003000\t00:00:03.003\tSecond scene\n4.004000\t00:00:04.004\tMid second\n6.006000\t00:00:06.006\tThird scene\n7.007000\t00:00:07.007\tMid third\n' \
        >"$d/tape.annotations/chapters_raw.tsv"
    # The seeded MPG marks: roughly right (a few frames off), as a seed is.
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tStart\n3.300000\t00:00:03.300\tSecond scene\n4.300000\t00:00:04.300\tMid second\n6.300000\t00:00:06.300\tThird scene\n7.300000\t00:00:07.300\tMid third\n' \
        >"$d/disc.annotations/chapters_raw.tsv"
    python3 - "$d" <<'PY'
import json, sys
d = sys.argv[1]
rec = {"dv_chapters_source": f"{d}/tape.annotations/chapters_raw.tsv", "mpg_file": f"{d}/disc.mpg",
       "review_status": "REVIEWED", "chapter_count": 5}
open(f"{d}/disc.annotations/chapter_seed_record.json", "w", encoding="utf-8").write(json.dumps(rec) + "\n")
PY
}

t_mpg_chapter_placement() {
    local d; d=$(workdir mpg_placement)
    make_mpg_placement_fixture "$d" || return 1
    local out
    out=$("$ROOT/chapters/place_mpg_chapters.py" --cache "$d/cache" "$d/disc.mpg" 2>&1) \
        || { echo "placement plan failed: $out"; return 1; }
    grep -q '0 left for review' <<<"$out" || { echo "plan left marks for review: $out"; return 1; }
    [[ ! -e $d/disc.annotations/chapter_placement.json ]] \
        || { echo "plan wrote a placement record without --apply"; return 1; }
    out=$("$ROOT/chapters/place_mpg_chapters.py" --cache "$d/cache" --apply "$d/disc.mpg" 2>&1) \
        || { echo "placement apply failed: $out"; return 1; }
    [[ -f $d/disc.annotations/chapters_raw.tsv.pre_place_$(date +%Y%m%d).bak ]] \
        || { echo "no backup of the seeded marks"; return 1; }
    python3 - "$d" <<'PY' || return 1
import json, subprocess, sys
d = sys.argv[1]
fd = 1001 / 30000
start = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=start_time",
                              "-of", "csv=p=0", f"{d}/disc.mpg"], capture_output=True, text=True).stdout)
placement = json.load(open(f"{d}/disc.annotations/chapter_placement.json"))
origin = placement["frame_origin"]
assert 0.25 < origin < 0.3, f"MPG frame origin {origin} should be the video's lead-in delay"
assert abs((origin / fd) % 1 - 0.3) < 0.05, f"origin {origin} should sit a fraction of a frame off the zero grid"
rows = {r["chapter"]: r for r in placement["chapters"]}
expect = {2: (95, "cut", 5), 3: (125, "offset", 5), 4: (188, "cut", 8), 5: (218, "offset", 8)}
marks = [float(l.split("\t")[0]) for l in open(f"{d}/disc.annotations/chapters_raw.tsv").read().splitlines()[1:]]
assert abs(marks[0]) < 1e-9, marks
for ch, (frame, method, offset) in expect.items():
    row = rows[ch]
    assert row["method"] == method, (ch, row)
    assert row["resolved"], (ch, row)
    assert row["offset_frames"] == offset, (ch, row)
    assert abs(marks[ch - 1] - (origin + frame * fd)) < 1e-6, (ch, marks[ch - 1], origin + frame * fd)
assert rows[3]["picture"]["verdict"] == "decided", rows[3]
assert rows[5]["sides"] == 1, rows[5]
txt = open(f"{d}/disc.annotations/chapters.txt").read()
assert "CHAPTER02=00:00:0%.3f" % (origin + 95 * fd) in txt, txt
rec = json.load(open(f"{d}/disc.annotations/chapter_seed_record.json"))
assert rec["review_status"] == "REVIEWED" and rec.get("placed_at"), rec
PY
    # The audit sees a set it can pass without a manual item beyond the start.
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d/disc.annotations/chapter_seed_record.json" \
        --json "$d/audit.json" --manual-tsv "$d/audit.manual.tsv" --sample-rate 0 >/dev/null \
        || { echo "audit failed"; return 1; }
    python3 - "$d/audit.json" <<'PY' || return 1
import json, sys
report = json.load(open(sys.argv[1]))
assert report["counts"] == {"boundary": 1, "placed-non-cut": 2, "verified-cut": 2}, report["counts"]
assert report["manual_review_count"] == 0, report
PY
    # The frame-exact tools accept marks on the MPG's own grid.
    out=$("$ROOT/chapters/retime_chapters.py" "$d/disc.mpg" --shift 1 2>&1) \
        || { echo "retime refused placed marks: $out"; return 1; }
    grep -q 'frames from 0\.' <<<"$out" || { echo "retime did not report the MPG grid origin: $out"; return 1; }
    out=$("$ROOT/chapters/snap_chapters_to_frame.py" "$d/disc.annotations/chapters_raw.tsv" 2>&1) || return 1
    grep -q '0 snapped to frame, 0 flagged' <<<"$out" \
        || { echo "snap saw placed marks as off-grid: $out"; return 1; }
    # The seeded marks restored from the backup while the placement record
    # stays behind: it describes marks no longer on file, so it must not
    # clear them, and the reviewer is told why the record was withheld.
    cp -- "$d/disc.annotations/chapters_raw.tsv.pre_place_$(date +%Y%m%d).bak" "$d/disc.annotations/chapters_raw.tsv"
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d/disc.annotations/chapter_seed_record.json" \
        --json "$d/audit2.json" --manual-tsv "$d/audit2.manual.tsv" --sample-rate 0 >/dev/null \
        || { echo "stale-placement audit failed"; return 1; }
    python3 - "$d/audit2.json" <<'PY' || return 1
import json, sys
report = json.load(open(sys.argv[1]))
assert report["counts"] == {"boundary": 1, "dv-non-cut": 2, "off-cut": 2}, report["counts"]
assert report["manual_review_count"] == 4, report
assert [r["chapter"] for r in report["results"] if r.get("placement_stale")] == [2, 3, 4, 5], report
non_cut = [r for r in report["results"] if r["status"] == "dv-non-cut"]
assert all("placement record does not describe the current mark (placed at " in r["manual_reason"]
           for r in non_cut), non_cut
PY
    # Without any record, a seeded mark two frames late is off its cut, and
    # says by how much.
    rm -f -- "$d/disc.annotations/chapter_placement.json"
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d/disc.annotations/chapter_seed_record.json" \
        --json "$d/audit3.json" --manual-tsv "$d/audit3.manual.tsv" --sample-rate 0 >/dev/null \
        || { echo "third audit failed"; return 1; }
    python3 - "$d/audit3.json" <<'PY' || return 1
import json, sys
report = json.load(open(sys.argv[1]))
assert report["counts"] == {"boundary": 1, "dv-non-cut": 2, "off-cut": 2}, report["counts"]
assert not any(r.get("placement_stale") for r in report["results"]), report
off = [r for r in report["results"] if r["status"] == "off-cut"]
assert all("frames from its cut" in r["manual_reason"] for r in off), off
PY
}

# Two recordings with one stem in different directories are two records. A
# recursive audit names each by its path under the audited root, keeps each
# one's placement record to itself, and the review wrapper finds each one's
# media under that same root.
t_mpg_chapter_audit_same_stem() {
    local d; d=$(workdir mpg_audit_same_stem)
    mkdir -p "$d/first" "$d/second"
    make_mpg_placement_fixture "$d/first" || return 1
    make_mpg_placement_fixture "$d/second" || return 1
    "$ROOT/chapters/place_mpg_chapters.py" --cache "$d/first/cache" --apply "$d/first/disc.mpg" \
        >/dev/null 2>&1 || { echo "placement failed"; return 1; }
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d" \
        --json "$d/audit.json" --manual-tsv "$d/audit.manual.tsv" --sample-rate 0 >/dev/null \
        || { echo "audit failed"; return 1; }
    python3 - "$d/audit.json" <<'PY' || return 1
import json, sys
report = json.load(open(sys.argv[1]))
assert sorted(r["name"] for r in report["records"]) == ["first/disc", "second/disc"], report["records"]
counts = {}
for r in report["results"]:
    by_status = counts.setdefault(r["record"], {})
    by_status[r["status"]] = by_status.get(r["status"], 0) + 1
assert counts == {"first/disc": {"boundary": 1, "placed-non-cut": 2, "verified-cut": 2},
                  "second/disc": {"boundary": 1, "dv-non-cut": 2, "off-cut": 2}}, counts
assert not any(r.get("placement_stale") for r in report["results"]), \
    "one record's placement was read for the other"
PY
    "$ROOT/chapters/review_translated_chapter_cuts.py" "$d/audit.manual.tsv" \
        --media-root "$d" --progress "$d/review.progress.json" --dry-run >"$d/review-plan.txt" \
        || { echo "review wrapper could not resolve a nested record name"; return 1; }
    grep -Fq -- "'$d/second/disc.mpg'" "$d/review-plan.txt" \
        || { echo "review wrapper did not find the nested MPG"; return 1; }
    ! grep -Fq -- "$d/first/disc.mpg" "$d/review-plan.txt" \
        || { echo "review wrapper queued the placed set"; return 1; }
}

# A derivative of an MPG starts at its first picture, while the MPG's marks
# are container time. apply moves them earlier by the lead-in, so a placed
# mark lands on the derivative's exact output frame; --keep-timeline applies
# them as written.
t_mpg_chapter_apply_rebase() {
    local d; d=$(workdir mpg_apply_rebase)
    make_mpg_placement_fixture "$d" || return 1
    "$ROOT/chapters/place_mpg_chapters.py" --cache "$d/cache" --apply "$d/disc.mpg" >/dev/null 2>&1 \
        || { echo "placement failed"; return 1; }
    # The derivative: the MPG's pictures from the first one, as every encoder
    # here makes them, so frame k sits at k/fps.
    ffmpeg -v error -y -i "$d/disc.mpg" -an -c:v libx264 -preset ultrafast -crf 30 \
        -pix_fmt yuv420p "$d/derived.mp4" || return 1
    cp -- "$d/derived.mp4" "$d/kept.mp4"
    local out
    out=$("$ROOT/chapters/chapters.sh" apply -y "$d/derived.mp4" "$d/disc.annotations/chapters.txt" 2>&1) \
        || { echo "apply failed: $out"; return 1; }
    grep -q 'moved earlier by that' <<<"$out" || { echo "apply did not rebase: $out"; return 1; }
    out=$("$ROOT/chapters/chapters.sh" apply -y --keep-timeline "$d/kept.mp4" "$d/disc.annotations/chapters.txt" 2>&1) \
        || { echo "apply --keep-timeline failed: $out"; return 1; }
    python3 - "$d" <<'PY' || return 1
import json, subprocess, sys
d = sys.argv[1]
fd = 1001 / 30000
origin = json.load(open(f"{d}/disc.annotations/chapter_placement.json"))["frame_origin"]
def starts(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_chapters", "-of", "json", path],
                         capture_output=True, text=True, check=True).stdout
    return [float(c["start_time"]) for c in json.loads(out)["chapters"]]
rebased = starts(f"{d}/derived.mp4")
kept = starts(f"{d}/kept.mp4")
assert len(rebased) == 5 and len(kept) == 5, (rebased, kept)
for ch, frame in ((2, 95), (3, 125), (4, 188), (5, 218)):
    assert abs(rebased[ch - 1] - frame * fd) < 0.0015, (ch, rebased[ch - 1], frame * fd)
    assert abs(kept[ch - 1] - (origin + frame * fd)) < 0.0015, (ch, kept[ch - 1], origin + frame * fd)
assert rebased[0] == 0.0 and kept[0] == 0.0, (rebased[0], kept[0])
PY
    # A derivative of some other length is refused before anything is written.
    ffmpeg -v error -y -i "$d/disc.mpg" -an -t 4 -c:v libx264 -preset ultrafast -crf 30 \
        -pix_fmt yuv420p "$d/short.mp4" || return 1
    out=$("$ROOT/chapters/chapters.sh" apply -y "$d/short.mp4" "$d/disc.annotations/chapters.txt" 2>&1) && {
        echo "apply accepted a derivative 5 s shorter than the MPG: $out"; return 1; }
    grep -q 'differs from the MPG' <<<"$out" || { echo "wrong refusal: $out"; return 1; }
}

t_dual_viewer_orchestration() {
    local d; d=$(workdir dual_viewers progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin"
    local calls="$d/viewer-calls"
    cat >"$d/bin/vlc" <<'STUB'
#!/usr/bin/env bash
# One append per invocation: the two viewers run concurrently against a shared
# log, and separate writes would interleave mid-record.
record=$(printf 'vlc\t'; printf '%s\t' "$@")
printf '%s\n' "$record" >>"$VIEWER_STUB_LOG"
STUB
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
record=$(printf 'mpv\tview=%s\tleft=%s\tright=%s\toffset=%s\t' \
             "${DIFF_VIEW-}" "${DIFF_LEFT_LABEL-}" "${DIFF_RIGHT_LABEL-}" "${DIFF_OFFSET_LABEL-}"
         printf '%s\t' "$@")
printf '%s\n' "$record" >>"$VIEWER_STUB_LOG"
cp -- "$(dirname -- "$DIFF_RESUME_FILE")/alignment.json" "$VIEWER_STUB_LOG.alignment.json"
STUB
    cat >"$d/bin/xdg-open" <<'STUB'
#!/usr/bin/env bash
printf 'xdg-open\t%s\n' "$*" >>"$VIEWER_STUB_LOG"
STUB
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767\n'
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*

    printf '0.25\n0.50\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" \
        timeout 60 script -qec \
        "'$ROOT/compare/dual_vlc.sh' --left-label 'LEFT VLC' --right-label 'RIGHT VLC' '$d/progressive.mp4' '$d/right.mp4'" \
        /dev/null >/dev/null 2>&1 \
        || { echo "dual_vlc failed under its pseudo-terminal"; return 1; }
    # The two viewers are background jobs; allow their tiny recorder processes
    # to finish before inspecting the shared launch log.
    local launched=0
    for _ in {1..100}; do
        launched=$(grep -c '^vlc' "$calls" 2>/dev/null || echo 0)
        (( launched >= 2 )) && break
        sleep 0.05
    done
    (( launched == 2 )) \
        || { echo "dual_vlc recorded $launched viewer launches after 5s, expected exactly 2"; return 1; }
    grep -qF 'input-title-format=LEFT VIEW — LEFT VLC' "$calls" \
        || { echo "dual_vlc did not preserve the left role"; return 1; }
    grep -qF 'input-title-format=RIGHT VIEW — RIGHT VLC' "$calls" \
        || { echo "dual_vlc did not preserve the right role"; return 1; }

    mkdir -p "$d/sessions"
    VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 \
        "$ROOT/compare/dual_compare.sh" --aligned --diff --software-render \
        --compare-dir "$d/sessions" --left-label 'LEFT MPV' --right-label 'RIGHT MPV' \
        "$d/progressive.mp4" "$d/right.mp4" >/dev/null 2>&1 \
        || { echo "dual_compare aligned diff launch failed"; return 1; }
    [[ $(grep -c '^mpv' "$calls") -eq 1 ]] \
        || { echo "dual_compare did not launch exactly one diff viewer"; return 1; }
    grep -qF $'mpv\tview=side\tleft=LEFT MPV\tright=RIGHT MPV\toffset=0.0' "$calls" \
        || { echo "dual_compare viewer environment lost roles or alignment"; return 1; }
    grep -qF -- "--external-file=$d/right.mp4" "$calls" \
        || { echo "dual_compare did not attach the right input as the external stream"; return 1; }
    grep -qF 'hstack=inputs=2' "$calls" \
        || { echo "dual_compare did not launch its initial side-by-side graph"; return 1; }
    [[ ! -e $d/sessions/compare_progressive_vs_right ]] \
        || { echo "dual_compare persisted an unsaved temporary session"; return 1; }
    local alignment="$calls.alignment.json"
    [[ -s $alignment ]] || { echo "dual_compare did not provide zero-offset alignment"; return 1; }
    python3 - "$alignment" <<'PY' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
if d.get('offset') != 0 or d.get('left_label') != 'LEFT MPV' or d.get('right_label') != 'RIGHT MPV':
    raise SystemExit(f"wrong alignment record: {d}")
PY
}

# A comparison session is named for its (left, right) pair. Given the same two
# files the other way round, dual_compare.sh must notice the existing session
# and offer to exchange the inputs so it is reused untouched -- not start a
# second alignment from scratch, and not rewrite anything. Declining keeps the
# given order and starts a new session.
t_dual_compare_reversed_session_offer() {
    local d; d=$(workdir dual_reversed progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin"
    local calls="$d/viewer-calls"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
record=$(printf 'mpv\tview=%s\tleft=%s\tright=%s\toffset=%s\t' \
             "${DIFF_VIEW-}" "${DIFF_LEFT_LABEL-}" "${DIFF_RIGHT_LABEL-}" "${DIFF_OFFSET_LABEL-}"
         printf '%s\t' "$@")
printf '%s\n' "$record" >>"$VIEWER_STUB_LOG"
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767\n'
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*

    # An existing session for (progressive, right) with a non-zero offset and
    # a calibration point, exactly as a completed run leaves it.
    local session="$d/sessions/compare_progressive_vs_right"
    mkdir -p "$session"
    cat >"$session/alignment.json" <<'JSON'
{"offset": 0.25, "aligned_at_secs": 0, "left_label": "progressive", "right_label": "right",
 "offset_points": [{"secs": 0, "offset": 0.25, "saved_by": "test"}]}
JSON
    local before; before=$(sha256sum "$session/alignment.json")

    # Reversed on the command line; accept the exchange, then start from the
    # beginning at the saved-session prompt.
    local out="$d/accept.out"
    printf 'y\ny\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
        "'$ROOT/compare/dual_compare.sh' --diff --software-render --compare-dir '$d/sessions' '$d/right.mp4' '$d/progressive.mp4'" \
        /dev/null >"$out" 2>&1 \
        || { echo "reversed run (accepting the exchange) failed:"; tail -5 "$out"; return 1; }
    grep -qF 'exists for these inputs in the opposite order' "$out" \
        || { echo "the reversed session was not detected"; return 1; }
    grep -qF 'Inputs exchanged; reusing' "$out" \
        || { echo "accepting did not exchange the inputs"; return 1; }
    [[ ! -e $d/sessions/compare_right_vs_progressive ]] \
        || { echo "a second session directory was created despite the exchange"; return 1; }
    [[ $(sha256sum "$session/alignment.json") == "$before" ]] \
        || { echo "the reused alignment.json was modified"; return 1; }
    grep -qF $'mpv\tview=side\tleft=progressive\tright=right\toffset=0.25' "$calls" \
        || { echo "the viewer did not receive the saved orientation and offset:"; cat "$calls"; return 1; }

    # Reversed again, declining: the given order stands and --aligned lets the
    # run continue into a fresh session of its own.
    : >"$calls"
    out="$d/decline.out"
    printf 'n\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
        "'$ROOT/compare/dual_compare.sh' --aligned --diff --software-render --compare-dir '$d/sessions' '$d/right.mp4' '$d/progressive.mp4'" \
        /dev/null >"$out" 2>&1 \
        || { echo "reversed run (declining the exchange) failed:"; tail -5 "$out"; return 1; }
    grep -qF 'Keeping the given order' "$out" \
        || { echo "declining did not keep the given order"; return 1; }
    [[ ! -e $d/sessions/compare_right_vs_progressive ]] \
        || { echo "an --aligned run with nothing to save made a session in the given order"; return 1; }
    grep -qF $'mpv\tview=side\tleft=right\tright=progressive\toffset=0' "$calls" \
        || { echo "after declining, the viewer did not keep the given orientation:"; cat "$calls"; return 1; }
    [[ $(sha256sum "$session/alignment.json") == "$before" ]] \
        || { echo "the original session was modified by the declined run"; return 1; }

    # Both directories now exist: the given order is used without a prompt.
    mkdir -p "$d/sessions/compare_right_vs_progressive"
    printf '{"offset": 0, "left_label": "right", "right_label": "progressive"}\n' \
        >"$d/sessions/compare_right_vs_progressive/alignment.json"
    : >"$calls"; out="$d/both.out"
    printf 'y\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
        "'$ROOT/compare/dual_compare.sh' --diff --software-render --compare-dir '$d/sessions' '$d/right.mp4' '$d/progressive.mp4'" \
        /dev/null >"$out" 2>&1 \
        || { echo "run with both sessions present failed:"; tail -5 "$out"; return 1; }
    ! grep -qF 'opposite order' "$out" \
        || { echo "the exchange was offered although a session exists for the given order"; return 1; }
}

# The pair's alignment kept beside the media is where a session starts: the
# session's alignment.json becomes a copy of the sidecar, the copy is kept
# while the sidecar stands, taken again (the old copy kept as .prev) when it
# changes, and the sidecar itself is never written. One recorded at another
# file size is not used.
t_dual_compare_starts_from_the_sidecar() {
    local d; d=$(workdir dual_sidecar progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin" "$d/progressive.annotations" "$d/sessions"
    local calls="$d/viewer-calls"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
record=$(printf 'mpv\tview=%s\tleft=%s\tright=%s\toffset=%s\t' \
             "${DIFF_VIEW-}" "${DIFF_LEFT_LABEL-}" "${DIFF_RIGHT_LABEL-}" "${DIFF_OFFSET_LABEL-}"
         printf '%s\t' "$@")
printf '%s\n' "$record" >>"$VIEWER_STUB_LOG"
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767\n'
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*
    local sidecar="$d/progressive.annotations/alignment.json"
    sidecar_at() {   # OFFSET [RIGHT_SIZE]: the sidecar, its one point at OFFSET
        python3 - "$sidecar" "$d/progressive.mp4" "$d/right.mp4" "$1" "${2:-}" <<'PY'
import json, os, sys
path, left, right, offset, right_size = sys.argv[1:6]
json.dump({"left_file": left, "right_file": right, "offset": float(offset), "aligned_at_secs": 0,
           "left_label": "progressive", "right_label": "right",
           "left_file_size": os.path.getsize(left),
           "right_file_size": int(right_size) if right_size else os.path.getsize(right),
           "offset_points": [{"secs": 0, "offset": float(offset), "saved_by": "blink_compare.sh"}]},
          open(path, "w"))
PY
    }
    run_dual() {   # OUT [OPTIONS...]: one run, starting from the beginning at the saved-session prompt
        local out=$1; shift
        : >"$calls"
        printf 'y\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
            "'$ROOT/compare/dual_compare.sh' $* --diff --software-render --compare-dir '$d/sessions' '$d/progressive.mp4' '$d/right.mp4'" \
            /dev/null >"$out" 2>&1 \
            || { echo "dual_compare run failed:"; tail -5 "$out"; return 1; }
    }
    local session="$d/sessions/compare_progressive_vs_right"

    sidecar_at 0.25
    local before; before=$(sha256sum "$sidecar")
    run_dual "$d/first.out" || return 1
    grep -qF "Alignment: copied from $sidecar (1 point(s))" "$d/first.out" \
        || { echo "the sidecar was not copied into the session:"; cat "$d/first.out"; return 1; }
    grep -qF $'mpv\tview=side\tleft=progressive\tright=right\toffset=0.25' "$calls" \
        || { echo "the viewer did not get the sidecar's offset:"; cat "$calls"; return 1; }
    [[ -f $session/alignment_source.json ]] || { echo "the copy's source was not recorded"; return 1; }

    run_dual "$d/again.out" || return 1
    grep -qF "Alignment: this session's copy of $sidecar" "$d/again.out" \
        || { echo "an unchanged sidecar was copied again:"; cat "$d/again.out"; return 1; }
    [[ ! -e $session/alignment.json.prev ]] || { echo "an unchanged sidecar retired the copy"; return 1; }
    [[ $(sha256sum "$sidecar") == "$before" ]] || { echo "the sidecar was written"; return 1; }

    sidecar_at 0.5                                        # corrected since
    run_dual "$d/changed.out" || return 1
    grep -qF "Alignment: copied from $sidecar" "$d/changed.out" \
        && grep -qF 'kept as alignment.json.prev' "$d/changed.out" \
        || { echo "a changed sidecar did not replace the copy:"; cat "$d/changed.out"; return 1; }
    grep -qF $'offset=0.5\t' "$calls" \
        || { echo "the viewer did not get the corrected offset:"; cat "$calls"; return 1; }

    # The right file rebuilt since: the sidecar and the session's copy both
    # record its old size. Neither is used; the copy is retired and --aligned
    # starts from zero.
    printf 'rebuilt' >>"$d/right.mp4"
    before=$(sha256sum "$sidecar")
    run_dual "$d/stale.out" --aligned || return 1
    grep -qF 'or another (trimmed or rebuilt since?); not used' "$d/stale.out" \
        || { echo "a sidecar of another size was not reported:"; cat "$d/stale.out"; return 1; }
    ! grep -qF 'Alignment: copied from' "$d/stale.out" \
        || { echo "a sidecar of another size was used"; return 1; }
    grep -qF 'no longer describes these files' "$d/stale.out" \
        || { echo "the stale session alignment was not retired:"; cat "$d/stale.out"; return 1; }
    [[ $(sha256sum "$sidecar") == "$before" ]] || { echo "the sidecar was written"; return 1; }
    grep -qF $'offset=0.0\t' "$calls" \
        || { echo "--aligned did not run from zero without the sidecar:"; cat "$calls"; return 1; }

    # The annotations folder is never a session: its alignment.json is the sidecar.
    : >"$calls"
    local status=0
    printf 'y\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
        "'$ROOT/compare/dual_compare.sh' --resume '$d/progressive.annotations' --diff --software-render --compare-dir '$d/sessions' '$d/progressive.mp4' '$d/right.mp4'" \
        /dev/null >"$d/resume.out" 2>&1 || status=$?
    (( status != 0 )) || { echo "a session in the annotations folder ran:"; cat "$d/resume.out"; return 1; }
    grep -qF 'is an annotations folder kept beside the media' "$d/resume.out" \
        || { echo "a session in the annotations folder was not refused:"; cat "$d/resume.out"; return 1; }
    [[ ! -s $calls ]] || { echo "a viewer was launched on the annotations folder"; return 1; }
    [[ $(sha256sum "$sidecar") == "$before" ]] && [[ ! -e $d/progressive.annotations/resume.json ]] \
        || { echo "the annotations folder was written"; return 1; }

    # A session named with --resume whose alignment records a size its file
    # no longer has: retired, and the alignment measured again in that same
    # session -- Phase 1 starts there (and stops when the input runs out)
    # rather than the run ending on a missing alignment.json.
    python3 - "$session/alignment.json" "$d/progressive.mp4" "$d/right.mp4" <<'PY'
import json, os, sys
path, left, right = sys.argv[1:4]
json.dump({"offset": 0.5, "aligned_at_secs": 0, "left_file": left, "right_file": right,
           "left_file_size": os.path.getsize(left), "right_file_size": 1,
           "offset_points": [{"secs": 0, "offset": 0.5, "saved_by": "blink_compare.sh"}]}, open(path, "w"))
PY
    rm -f -- "$session/alignment.json.prev"
    printf 'y\n' | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
        "'$ROOT/compare/dual_compare.sh' --resume '$session' --diff --software-render --compare-dir '$d/sessions' '$d/progressive.mp4' '$d/right.mp4'" \
        /dev/null >"$d/resumed.out" 2>&1 || true
    grep -qF 'no longer describes these files' "$d/resumed.out" \
        && grep -qF 'Phase 1: Audio peak detection' "$d/resumed.out" \
        && ! grep -qF 'alignment.json not found' "$d/resumed.out" \
        || { echo "a resumed session with a stale alignment was not measured again:"; cat "$d/resumed.out"; return 1; }
    [[ -f $session/alignment.json.prev ]] \
        || { echo "the resumed session's alignment was not kept in that session"; return 1; }
}

# An --aligned comparison of a pair with no saved session writes nothing under
# the comparison root unless, when it ends, the user saves where playback
# stopped; the next run offers that position. --no-save neither uses nor makes
# a session and asks nothing. A stub viewer "stops" STOP seconds after where it
# was started, recording that as the real viewers do.
t_dual_compare_aligned_saves_only_when_asked() {
    local d; d=$(workdir dual_aligned_save progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin" "$d/tmp"
    local calls="$d/viewer-calls" root="$d/root"
    local session="$root/comparisons/compare_progressive_vs_right"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
printf 'mpv\t%s\n' "$*" >>"$VIEWER_STUB_LOG"
[[ -n ${MPV_STUB_STOP-} ]] || exit 0
if [[ -n ${DIFF_RESUME_FILE-} ]]; then
    printf '{"position_secs":%s}\n' "$MPV_STUB_STOP" >"$DIFF_RESUME_FILE"
elif [[ ${DUAL_SIDE-} == left && -n ${DUAL_RESUME_FILE-} ]]; then
    printf -v tc '00:00:%06.3f' "$MPV_STUB_STOP"
    printf '{"position_secs":%s,"position_tc":"%s"}\n' "$MPV_STUB_STOP" "$tc" >"$DUAL_RESUME_FILE"
fi
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767\n'
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*
    run_dual() {   # OUT ANSWERS STOP [OPTIONS...]: one run with ANSWERS typed
        local out=$1 answers=$2 stop=$3; shift 3
        : >"$calls"
        VIEWER_STUB_LOG="$calls" MPV_STUB_STOP="$stop" \
            VIDEO_PRESERVATION_ROOT="$root" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" \
            run_prompted_comparison "$answers" "$ROOT/compare/dual_compare.sh" "$@" \
            --software-render "$d/progressive.mp4" "$d/right.mp4" >"$out" 2>&1
    }
    position_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["position_secs"])' "$1"; }
    no_temporary_left() {
        [[ -z $(ls -A "$d/tmp") ]] || { echo "a temporary session was left behind: $(ls -A "$d/tmp")"; return 1; }
    }

    # Declined: nothing is made, not even the comparison root, and the
    # position is still given so it can be used by hand.
    run_dual "$d/declined.out" 'n\n' 1.5 --aligned --diff --blink-frames 120 --realign-threshold 0 \
        || { echo "the declined run failed:"; tail -5 "$d/declined.out"; return 1; }
    grep -qF 'Stopped at 00:00:01.500.' "$d/declined.out" \
        && grep -qF 'Nothing saved.' "$d/declined.out" \
        && grep -qF -- '--start 00:00:01.500' "$d/declined.out" \
        || { echo "the declined run did not say where it stopped:"; cat "$d/declined.out"; return 1; }
    [[ ! -e $root/comparisons ]] || { echo "a declined run wrote under the comparison root"; return 1; }
    no_temporary_left || return 1

    # Execute exactly the suggested command while the default comparisons
    # folder is still absent. Default/inapplicable options should be omitted.
    local replay_command
    replay_command=$(sed -n 's/^  To start there anyway: //p' "$d/declined.out" | tr -d '\r')
    python3 - "$replay_command" "$ROOT/compare/dual_compare.sh" "$d" <<'PY' || return 1
import shlex, sys
args = shlex.split(sys.argv[1])
assert args == [sys.argv[2], "--aligned", "--diff", "--software-render",
                "--start", "00:00:01.500", "--", sys.argv[3] + "/progressive.mp4",
                sys.argv[3] + "/right.mp4"], args
PY
    : >"$calls"
    VIEWER_STUB_LOG="$calls" MPV_STUB_STOP=0 VIDEO_PRESERVATION_ROOT="$root" \
        TMPDIR="$d/tmp" PATH="$d/bin:$PATH" run_prompted_comparison '' \
        bash -c "$replay_command" >"$d/replay.out" 2>&1 \
        || { echo "printed replay failed without a comparisons folder: $(cat "$d/replay.out")"; return 1; }
    grep -qF -- '--start=1.5 ' "$calls" \
        || { echo "printed replay did not start at the declined position: $(cat "$calls")"; return 1; }
    [[ ! -e $root/comparisons ]] || { echo "printed replay created an unsaved comparison folder"; return 1; }
    no_temporary_left || return 1

    # Playback keys typed early cannot answer the later save question. The
    # printed replay command must retain all settings and quoted labels.
    mkdir -p "$root/comparisons"
    (cd "$root" && VPT_TEST_TYPEAHEAD='y\n' run_dual "$d/options.out" 'n\n' 1.5 --aligned --diff \
        --compare-dir comparisons \
        --blend-mode difference --video-aspect 4:3 --no-deinterlace --screen TEST-1 \
        --left-label "Left's \$label" --right-label 'Right; literal') \
        || { echo "typed-ahead/replay run failed: $(cat "$d/options.out")"; return 1; }
    grep -qF 'Nothing saved.' "$d/options.out" && [[ ! -e $session ]] \
        || { echo "typed-ahead y was accepted: $(cat "$d/options.out")"; return 1; }
    python3 - "$d/options.out" "$root/comparisons" <<'PY' || return 1
import shlex, sys
line = next(line for line in open(sys.argv[1]) if "To start there anyway:" in line)
args = shlex.split(line.split("To start there anyway:", 1)[1])
for key, value in {"--blend-mode": "difference", "--video-aspect": "4:3",
                   "--screen": "TEST-1", "--compare-dir": sys.argv[2],
                   "--left-label": "Left's $label", "--right-label": "Right; literal",
                   "--start": "00:00:01.500"}.items():
    assert args[args.index(key) + 1] == value, args
assert all(key in args for key in ["--aligned", "--diff", "--no-deinterlace", "--software-render"]), args
PY
    no_temporary_left || return 1

    # Only y or n is an answer; yes keeps the alignment and the position, nothing else.
    run_dual "$d/saved.out" 'maybe\n\ny\n' 1.5 --aligned --diff \
        || { echo "the saving run failed:"; tail -5 "$d/saved.out"; return 1; }
    [[ $(grep -cF 'Please answer y or n.' "$d/saved.out") -eq 2 ]] \
        || { echo "an answer other than y or n was taken:"; cat "$d/saved.out"; return 1; }
    grep -qF "Saved: $session" "$d/saved.out" || { echo "the save was not reported:"; cat "$d/saved.out"; return 1; }
    [[ $(ls "$session" | tr '\n' ' ') == 'alignment.json resume.json ' ]] \
        || { echo "the saved session holds: $(ls "$session")"; return 1; }
    [[ $(position_of "$session/resume.json") == 1.5 ]] \
        || { echo "saved position: $(cat "$session/resume.json")"; return 1; }
    no_temporary_left || return 1

    # The next run offers the saved position, starts there, records where it
    # stops in the session and asks nothing more.
    run_dual "$d/resumed.out" 'y\n' 1.5 --aligned --diff \
        || { echo "the resumed run failed:"; tail -5 "$d/resumed.out"; return 1; }
    grep -qF 'Resume from 00:00:01.500?' "$d/resumed.out" \
        || { echo "the saved position was not offered:"; cat "$d/resumed.out"; return 1; }
    grep -qF -- '--start=1.5 ' "$calls" || { echo "the viewer did not start there:"; cat "$calls"; return 1; }
    [[ $(position_of "$session/resume.json") == 3.0 ]] \
        || { echo "position after the resumed run: $(cat "$session/resume.json")"; return 1; }
    [[ ! -e $session/diff_resume.json ]] || { echo "the in-run position file was left in the session"; return 1; }
    ! grep -qF 'Save this' "$d/resumed.out" || { echo "a saved session was asked to save again"; return 1; }
    run_dual "$d/again.out" 'y\n' '' --aligned --diff \
        || { echo "the second resumed run failed:"; tail -5 "$d/again.out"; return 1; }
    grep -qF -- '--start=3.0 ' "$calls" || { echo "the second resume did not start at 3.0:"; cat "$calls"; return 1; }

    # --no-save leaves the saved session unused and unchanged, and asks nothing.
    local before; before=$(sha256sum "$session"/*)
    run_dual "$d/nosave.out" '' 1.5 --aligned --diff --no-save \
        || { echo "the --no-save run failed:"; tail -5 "$d/nosave.out"; return 1; }
    grep -qE -- '--start=0(\.0+)? ' "$calls" || { echo "--no-save used the saved position:"; cat "$calls"; return 1; }
    ! grep -qE 'Resume from|Save this' "$d/nosave.out" || { echo "--no-save asked:"; cat "$d/nosave.out"; return 1; }
    [[ $(sha256sum "$session"/*) == "$before" ]] || { echo "--no-save changed the saved session"; return 1; }
    no_temporary_left || return 1
    local out rc
    out=$("$ROOT/compare/dual_compare.sh" --no-save "$d/progressive.mp4" "$d/right.mp4" 2>&1); rc=$?
    (( rc == 2 )) && grep -qF -- '--no-save is for --aligned comparisons' <<<"$out" \
        || { echo "--no-save without --aligned was accepted ($rc): $out"; return 1; }

    # Side-by-side playback ends the same way.
    rm -rf -- "$session"
    run_dual "$d/side.out" 'y\n' 2 --aligned \
        || { echo "the side-by-side run failed:"; tail -5 "$d/side.out"; return 1; }
    grep -qF 'Stopped at 00:00:02.000.' "$d/side.out" && grep -qF "Saved: $session" "$d/side.out" \
        || { echo "the side-by-side run did not offer to save:"; cat "$d/side.out"; return 1; }
    [[ $(position_of "$session/resume.json") == 2 ]] \
        || { echo "side-by-side saved position: $(cat "$session/resume.json")"; return 1; }
    no_temporary_left || return 1

    # Real viewers record zero and nonzero launch positions even when there
    # was no navigation. Neither mode should ask to save an unchanged start.
    local view start stop
    for view in diff dual; do
        local -a view_args=()
        [[ $view != diff ]] || view_args+=(--diff)
        for start in 0 1; do
            rm -rf -- "$session"
            stop=$start
            [[ $view != diff ]] || stop=0  # diff relay is relative to start
            run_dual "$d/unchanged.out" '' "$stop" --aligned "${view_args[@]}" --start "$start" \
                || { echo "unchanged $view run failed: $(cat "$d/unchanged.out")"; return 1; }
            grep -qF 'Nothing to save:' "$d/unchanged.out" && [[ ! -e $session ]] \
                || { echo "unchanged $view run asked to save: $(cat "$d/unchanged.out")"; return 1; }
            no_temporary_left || return 1
        done
    done
}

# Run the real generated diff Lua against a small mpv API harness. Shutdown
# deliberately loses time-pos, as mpv does after unloading a closed window.
t_dual_diff_stop_positions() {
    local d; d=$(workdir dual_diff_stop progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin" "$d/tmp" "$d/sessions"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        --script=*) viewer_lua=${arg#--script=} ;;
        --start=*) export MPV_STUB_START=${arg#--start=} ;;
    esac
done
exec texlua "$MPV_STUB_HARNESS" "$viewer_lua"
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    cat >"$d/harness.lua" <<'LUA'
local events, keys, observer, periodic = {}, {}, nil, nil
local pos = nil
mp = {
    observe_property = function(_, _, cb) observer = cb end,
    get_property_number = function(name) if name == "time-pos" then return pos end end,
    register_event = function(name, cb) events[name] = cb end,
    add_forced_key_binding = function(key, _, cb) keys[key] = cb end,
    add_periodic_timer = function(_, cb) periodic = cb end,
    add_timeout = function(_, cb) cb() end,
    osd_message = function() end,
    commandv = function() end,
}
dofile(arg[1])
events["file-loaded"]()
local base = tonumber(os.getenv("DIFF_LEFT_SEEK_BASE"))
if os.getenv("MPV_STUB_EXIT") == "nudges" then
    local path = os.getenv("MPV_STUB_LAUNCHES")
    local log = io.open(path, "r")
    local launches = log and log:read("*all") or ""
    if log then log:close() end
    local count = 0
    for _ in launches:gmatch("\n") do count = count + 1 end
    log = assert(io.open(path, "a"))
    log:write(os.getenv("MPV_STUB_START") .. "\n")
    log:close()
    pos = count == 0 and 120 or tonumber(os.getenv("MPV_STUB_START"))
    observer("time-pos", pos)
    if count == 0 then
        keys.LEFT() -- marks navigation; pos stands for the completed seek
        keys.x()
    elseif count == 1 then
        pos = pos + 0.04 -- lavfi priming should not move the adopted anchor
        observer("time-pos", pos)
        keys.x()
    else
        keys.q()
    end
    pos = nil
    events.shutdown()
    return
end
pos = base + 0.5
observer("time-pos", pos)
if os.getenv("MPV_STUB_EXIT") == "stale-X" then periodic() end
pos = tonumber(os.getenv("MPV_STUB_POS"))
observer("time-pos", pos)
if os.getenv("MPV_STUB_EXIT") == "q" then keys.q() end
pos = nil
observer("time-pos", nil)
events.shutdown()
LUA
    chmod +x "$d/bin/"*
    local mode stop out session="$d/sessions/compare_progressive_vs_right"
    for mode in q X stale-X; do
        for stop in 0 0.25 1.75; do
            rm -rf -- "$session"
            out=$(MPV_STUB_HARNESS="$d/harness.lua" MPV_STUB_EXIT="$mode" \
                MPV_STUB_POS="$stop" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" \
                run_prompted_comparison 'y\n' "$ROOT/compare/dual_compare.sh" --aligned --diff \
                --start 1 --software-render --compare-dir "$d/sessions" \
                "$d/progressive.mp4" "$d/right.mp4" 2>&1) || { echo "$mode at $stop failed: $out"; return 1; }
            python3 - "$session/resume.json" "$stop" <<'PY' || return 1
import json, sys
data = json.load(open(sys.argv[1]))
assert data["position_secs"] == float(sys.argv[2]), data
PY
            [[ -z $(ls -A "$d/tmp") ]] \
                || { echo "diff mode leaked temporary files: $(ls -A "$d/tmp")"; return 1; }
        done
    done
    rm -rf -- "$session"
    out=$(MPV_STUB_HARNESS="$d/harness.lua" MPV_STUB_EXIT=nudges \
        MPV_STUB_LAUNCHES="$d/launches" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" \
        run_prompted_comparison 'y\n' "$ROOT/compare/dual_compare.sh" --aligned --diff \
        --start 600 --software-render --compare-dir "$d/sessions" \
        "$d/progressive.mp4" "$d/right.mp4" 2>&1) \
        || { echo "backward seek and repeated nudges failed: $out"; return 1; }
    python3 - "$session/resume.json" "$d/launches" <<'PY' || return 1
import json, sys
assert json.load(open(sys.argv[1]))["position_secs"] == 120
starts = [float(line) for line in open(sys.argv[2])]
assert starts == [600, 120, 120], starts
PY
    [[ -z $(ls -A "$d/tmp") ]] || { echo "nudge run leaked helper files"; return 1; }
}

# Exercise interruption and save failures with real shell traps and child
# processes. The viewer saves a calibration, then writes its last position
# only when cleanup terminates it, proving writers finish before recovery.
t_dual_compare_session_recovery() {
    local d; d=$(workdir dual_recovery progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    mkdir -p "$d/bin" "$d/tmp" "$d/sessions"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env python3
import json, os, signal, subprocess, sys
from pathlib import Path
if os.environ.get("DUAL_SIDE") == "right":
    sys.exit(0)
diff = "DIFF_RESUME_FILE" in os.environ
resume = Path(os.environ["DIFF_RESUME_FILE" if diff else "DUAL_RESUME_FILE"])
alignment = resume.parent / "alignment.json"
if os.environ.get("MPV_STUB_START_LOG"):
    Path(os.environ["MPV_STUB_START_LOG"]).write_text(next(arg for arg in sys.argv if arg.startswith("--start=")))
empty = os.environ.get("MPV_STUB_EMPTY")
if empty:
    pass
elif diff:
    data = json.loads(alignment.read_text())
    data["offset_points"] = [{"secs": 1.0, "offset": 0.25}]
    alignment.write_text(json.dumps(data))
else:
    subprocess.run(["python3", os.environ["DUAL_OFFSET_HELPER"], "save",
                    str(alignment), "1", "0.25", "recovery-test"], check=True)
mode = os.environ["MPV_STUB_FAILURE"]
def stop(*_):
    resume.write_text('{"position_secs":0,"position_tc":"00:00:00.000"}' if empty else
                      '{"position_secs":1.5,"position_tc":"00:00:01.500"}')
    sys.exit(0)
if mode == "setup":
    sys.exit(7)
if mode in ("INT", "HUP", "TERM"):
    signal.signal(signal.SIGTERM, stop)
    os.kill(os.getppid(), getattr(signal, "SIG" + mode))
    while True:
        signal.pause()
if mode == "missing":
    Path(os.environ["MPV_STUB_COMPARE_DIR"]).rmdir()
elif mode == "collision":
    target = Path(os.environ["MPV_STUB_COMPARE_DIR"]) / "compare_progressive_vs_right"
    target.mkdir()
    (target / "existing").write_text("untouched")
stop()
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    chmod +x "$d/bin/"*
    local mode view rc out retained
    for view in diff dual; do
        local -a view_args=()
        [[ $view != diff ]] || view_args+=(--diff)
        for mode in INT HUP TERM eof missing collision copy; do
            mkdir -p "$d/sessions"
            rm -rf -- "$d/sessions/compare_progressive_vs_right"
            rm -f -- "$d/bin/cp"
            if [[ $mode == copy ]]; then
                printf '#!/usr/bin/env bash\nexit 1\n' >"$d/bin/cp"
                chmod +x "$d/bin/cp"
            fi
            if [[ $mode == eof ]]; then
                # The save question reads /dev/tty, not stdin: setsid leaves
                # it no terminal, so a run from a terminal does not wait on it.
                out=$(MPV_STUB_FAILURE="$mode" MPV_STUB_COMPARE_DIR="$d/sessions" \
                    TMPDIR="$d/tmp" PATH="$d/bin:$PATH" setsid -w timeout 60 \
                    "$ROOT/compare/dual_compare.sh" --aligned "${view_args[@]}" --software-render \
                    --compare-dir "$d/sessions" "$d/progressive.mp4" "$d/right.mp4" 2>&1 </dev/null); rc=$?
            else
                out=$(MPV_STUB_FAILURE="$mode" MPV_STUB_COMPARE_DIR="$d/sessions" \
                    TMPDIR="$d/tmp" PATH="$d/bin:$PATH" run_prompted_comparison 'y\n' \
                    "$ROOT/compare/dual_compare.sh" --aligned "${view_args[@]}" --software-render \
                    --compare-dir "$d/sessions" "$d/progressive.mp4" "$d/right.mp4" 2>&1); rc=$?
            fi
            (( rc != 0 && rc != 124 )) || { echo "$view $mode wrong status $rc: $out"; return 1; }
            retained=$(find "$d/tmp" -mindepth 1 -maxdepth 1 -type d -name 'dual_compare_*' -print)
            [[ -d $retained ]] && grep -qF "Session retained for recovery: $retained" <<<"$out" \
                || { echo "$view $mode lost its session: $out"; return 1; }
            python3 - "$retained" <<'PY' || return 1
import json, sys
from pathlib import Path
folder = Path(sys.argv[1])
assert json.loads((folder / "alignment.json").read_text())["offset_points"][-1]["offset"] == 0.25
assert json.loads((folder / "resume.json").read_text())["position_secs"] == 1.5
PY
            if [[ $mode == collision ]]; then
                [[ $(cat "$d/sessions/compare_progressive_vs_right/existing") == untouched ]] || return 1
            fi
            if [[ $mode == copy ]]; then
                [[ ! -e "$d/sessions/compare_progressive_vs_right" ]] \
                    || { echo "failed copy left a partial pair folder"; return 1; }
            fi
            [[ -z $(find "$d/sessions" -maxdepth 1 -name '.dual_compare_save_*' -print -quit) ]] \
                || { echo "failed save leaked its staging folder"; return 1; }
            grep -qF "cp -r -T -- $retained $d/sessions/compare_progressive_vs_right" <<<"$out" \
                || { echo "recovery did not name the pair's permanent folder: $out"; return 1; }
            [[ $view != diff ]] || grep -qF -- ' --diff ' <<<"$out" \
                || { echo "recovery lost diff options"; return 1; }
            if [[ $view == diff && $mode == INT ]]; then
                local copy_command replay_command
                copy_command=$(sed -n 's/^  \(test ! -e .*\)/\1/p' <<<"$out" | tr -d '\r')
                replay_command=$(sed -n "s|^  \($ROOT/compare/dual_compare.sh .*\)|\1|p" <<<"$out" | tr -d '\r')
                bash -c "$copy_command" || { echo "printed recovery copy failed"; return 1; }
                out=$(MPV_STUB_FAILURE=normal MPV_STUB_START_LOG="$d/recovered-start" \
                    TMPDIR="$d/tmp" PATH="$d/bin:$PATH" run_prompted_comparison 'y\n' \
                    bash -c "$replay_command" 2>&1) \
                    || { echo "recovered comparison failed: $out"; return 1; }
                grep -qF 'Resume from 00:00:01.500?' <<<"$out" \
                    && [[ $(cat "$d/recovered-start") == --start=1.5 ]] \
                    || { echo "next run did not discover the recovered pair: $out"; return 1; }
            fi
            rm -rf -- "$retained"
            [[ -z $(ls -A "$d/tmp") ]] || { echo "$view $mode leaked helper files"; return 1; }
        done
    done
    rm -f -- "$d/bin/cp"
    rm -rf -- "$d/sessions/compare_progressive_vs_right"
    for mode in setup INT HUP TERM blend; do
        local -a failure_args=()
        [[ $mode != blend ]] || failure_args+=(--blend-mode typo)
        out=$(MPV_STUB_EMPTY=1 MPV_STUB_FAILURE="$mode" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" \
            run_prompted_comparison '' "$ROOT/compare/dual_compare.sh" --aligned --diff \
            "${failure_args[@]}" --compare-dir "$d/sessions" \
            "$d/progressive.mp4" "$d/right.mp4" 2>&1); rc=$?
        (( rc != 0 && rc != 124 )) && ! grep -qF 'Session retained' <<<"$out" \
            && [[ -z $(ls -A "$d/tmp") ]] \
            || { echo "empty $mode failure leaked a session: $out"; return 1; }
    done
    # An explicit typo and a dangling default storage link must fail before mpv.
    for mode in explicit dangling ancestor; do
        local -a storage_args=()
        rm -rf -- "$d/root"
        mkdir -p "$d/root"
        case "$mode" in
            explicit) storage_args=(--compare-dir "$d/does-not-exist") ;;
            dangling) ln -s "$d/unmounted" "$d/root/comparisons" ;;
            ancestor) rmdir "$d/root"; ln -s "$d/unmounted" "$d/root" ;;
        esac
        out=$(VIDEO_PRESERVATION_ROOT="$d/root" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" \
            timeout 60 "$ROOT/compare/dual_compare.sh" --aligned --diff "${storage_args[@]}" \
            "$d/progressive.mp4" "$d/right.mp4" 2>&1 </dev/null); rc=$?
        (( rc != 0 && rc != 124 )) && grep -qF 'Compare directory not found' <<<"$out" \
            || { echo "$mode storage was not refused up front: $out"; return 1; }
        [[ -z $(ls -A "$d/tmp") ]] || { echo "$mode started a temporary session"; return 1; }
    done
}

t_dual_compare_no_save_prompts() {
    local d; d=$(workdir dual_no_prompts progressive.mp4 interlaced.mpg)
    mkdir -p "$d/bin" "$d/tmp"
    : >"$d/disc.iso"
    cp -- "$d/progressive.mp4" "$d/disc.mpg"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "wayland=${WAYLAND_DISPLAY:-}" "$@" >"$VIEWER_STUB_LOG"
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    chmod +x "$d/bin/"*
    local out
    # A Wayland session with XWayland: Wayland ignores --geometry's position,
    # so mpv must start without WAYLAND_DISPLAY and open an X11 window.
    out=$(WAYLAND_DISPLAY=wayland-test DISPLAY=:99 \
        VIEWER_STUB_LOG="$d/launch" TMPDIR="$d/tmp" PATH="$d/bin:$PATH" timeout 60 \
        "$ROOT/compare/dual_compare.sh" --aligned --diff --no-save --software-render \
        --compare-dir "$d/unused" "$d/disc.iso" "$d/interlaced.mpg" 2>&1 </dev/null) \
        || { echo "--no-save asked without a terminal: $out"; return 1; }
    ! grep -qE 'Reuse it\?|Exchange them.*\?|resume prompt on next launch|Save this' <<<"$out" \
        || { echo "--no-save still offered interaction or persistence: $out"; return 1; }
    grep -qxF -- "$d/disc.mpg" "$d/launch" \
        && grep -qxF -- "--external-file=$d/interlaced.mpg" "$d/launch" \
        || { echo "--no-save did not reuse extraction in the given order"; return 1; }
    [[ $(head -n 1 "$d/launch") == wayland= ]] \
        || { echo "mpv was started on the Wayland display, which ignores --geometry's position"; return 1; }
    [[ ! -e "$d/unused" && -z $(ls -A "$d/tmp") ]] \
        || { echo "--no-save left session state behind"; return 1; }
}

t_convert_vhs_dv_symlink_source() {
    local d; d=$(workdir vhs_symlink ntsc.dv)
    ln -s ntsc.dv "$d/linked.dv"
    local before out converted
    before=$(sha256sum "$d/ntsc.dv")
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 \
        "$ROOT/video_processing/convert_vhs_dv.sh" --yes --mask 0 --preset ultrafast \
        --output-dir "$d/output" "$d/linked.dv" 2>&1) \
        || { echo "linked DV conversion failed: $out"; return 1; }
    grep -qF 'Frame count verified:' <<<"$out" || { echo "no frame verification: $out"; return 1; }
    converted=$(find "$d/output" -name '*.mkv' -print -quit)
    [[ -f $converted ]] && [[ $(frames "$converted") == $(($(stat -c %s "$d/ntsc.dv") / 120000)) ]] \
        || { echo "converted frame count differs from source"; return 1; }
    [[ $(sha256sum "$d/ntsc.dv") == "$before" ]] || { echo "source was changed"; return 1; }
}

# dv_annotate.sh starts from the sidecar too, whichever input's annotations
# folder holds it: the DV is always its right input, so a sidecar made with
# the DV on the left is copied with the sides exchanged.
t_dv_annotate_starts_from_the_sidecar() {
    local d; d=$(workdir dv_annotate_sidecar progressive.mkv ntsc.dv)
    mkdir -p "$d/bin" "$d/cmp"
    : >"$d/started"
    local stub
    for stub in mpv vlc xdg-open zenity sleep; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/$stub"
    done
    chmod +x "$d/bin"/*
    local case left right folder out session
    for case in same reversed; do
        rm -rf -- "$d/cmp" "$d/progressive.annotations" "$d/ntsc.annotations"; mkdir -p "$d/cmp"
        if [[ $case == same ]]; then
            left=$d/progressive.mkv; right=$d/ntsc.dv; folder=$d/progressive.annotations
        else
            left=$d/ntsc.dv; right=$d/progressive.mkv; folder=$d/ntsc.annotations
        fi
        mkdir -p "$folder"
        python3 - "$folder/alignment.json" "$left" "$right" <<'PY'
import json, os, sys
path, left, right = sys.argv[1:4]
json.dump({"left_file": left, "right_file": right, "offset": 0.25, "aligned_at_secs": 1.0,
           "left_file_size": os.path.getsize(left), "right_file_size": os.path.getsize(right),
           "offset_points": [{"secs": 1.0, "offset": 0.25, "saved_by": "blink_compare.sh"}]}, open(path, "w"))
PY
        out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 180 \
            "$ROOT/dv/dv_annotate.sh" --aligned --compare-dir "$d/cmp" "$d/ntsc.dv" "$d/progressive.mkv" 2>&1 </dev/null) \
            || { echo "dv_annotate ($case) failed: $(tail -5 <<<"$out")"; return 1; }
        grep -qF "Alignment: copied from $folder/alignment.json" <<<"$out" \
            || { echo "dv_annotate ($case) did not start from the sidecar: $out"; return 1; }
        grep -qF 'Existing alignment.json found' <<<"$out" \
            || { echo "dv_annotate ($case) did not use the copied alignment: $out"; return 1; }
        session=$(find "$d/cmp" -name alignment_source.json -printf '%h\n' -quit)
        [[ -n $session ]] || { echo "dv_annotate ($case) recorded no copy"; return 1; }
        python3 - "$session/alignment.json" "$case" "$d/ntsc.dv" <<'PY' || return 1
import json, sys
path, case, dv = sys.argv[1:4]
d = json.load(open(path))
want = (0.25, 1.0) if case == "same" else (-0.25, 0.75)
got = (d["offset"], d["offset_points"][0]["secs"])
if got != want or d["right_file"] != dv:
    raise SystemExit(f"{case}: the session copy is {got} with {d['right_file']} on the right, not {want}")
PY
    done
    # Logs are kept only with --debug.
    [[ -z $(find "$VIDEO_PRESERVATION_ROOT/non-ai" "$d/cmp" -newer "$d/started" \
            \( -name run.log -o -name mpv_dual.log \) -print -quit) ]] \
        || { echo "a side-by-side session without --debug wrote a log"; return 1; }
}

# Given one .dv, dv_annotate.sh opens one window that marks the DV's own
# timeline. The real generated Lua runs against a small mpv API harness: keys
# are pressed at set positions, zenity answers from a queue, and the files the
# write helper leaves beside the DV, the saved position, and where the next
# launch starts are checked.
t_dv_annotate_one_dv() {
    local d; d=$(workdir dv_annotate_one ntsc.dv)
    mkdir -p "$d/bin" "$d/cmp"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in --script=*) viewer_lua=${arg#--script=} ;; esac
done
record=$(printf '%s\t' "wayland=${WAYLAND_DISPLAY:-}" "$@")
printf '%s\n' "$record" >>"$MPV_STUB_LAUNCHES"
exec texlua "$MPV_STUB_HARNESS" "$viewer_lua"
STUB
    cat >"$d/bin/zenity" <<'STUB'
#!/usr/bin/env bash
answer=$(head -n 1 "$ZENITY_QUEUE")
sed -i 1d "$ZENITY_QUEUE"
case " $* " in
    *" --question "*) [[ $answer == yes ]] ;;
    *) printf '%s\n' "$answer" ;;
esac
STUB
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*
    cat >"$d/harness.lua" <<'LUA'
local events, keys, observers, osd, commands = {}, {}, {}, {}, {}
local props = { pause = true, speed = 1.0 }
local pos = nil
local function at(p)
    pos = p
    for _, cb in ipairs(observers["time-pos"] or {}) do cb("time-pos", p) end
end
mp = {
    observe_property = function(name, _, cb)
        observers[name] = observers[name] or {}
        table.insert(observers[name], cb)
    end,
    get_property_number = function(name)
        if name == "time-pos" then return pos end
        if name == "speed" then return props.speed end
    end,
    get_property_bool = function(name) return props[name] end,
    set_property_bool = function(name, v) props[name] = v end,
    set_property = function(name, v) props[name] = v end,
    set_property_number = function(name, v) props[name] = v end,
    get_property_osd = function() return string.format("%.3f", pos or 0) end,
    set_osd_ass = function() end,
    get_time = function() return os.clock() end,
    register_event = function(name, cb) events[name] = cb end,
    add_forced_key_binding = function(k, _, cb) keys[k] = cb end,
    add_periodic_timer = function() end,
    osd_message = function(text) osd[#osd + 1] = text end,
    commandv = function(...) commands[#commands + 1] = table.concat({...}, " ") end,
    msg = { error = function(text) osd[#osd + 1] = "terminal: " .. text end },
}
dofile(arg[1])
events["file-loaded"]()
if os.getenv("MPV_STUB_PLAY") == "fail" then
    at(50); keys.c()               -- chapters_raw.tsv is read-only
elseif os.getenv("MPV_STUB_PLAY") == "marks" then
    at(12.5);  keys.c()            -- chapter "Arrival"
    at(20.25); keys.g()            -- glitch "dropout at the cut"
    at(30);    keys.c()            -- chapter "Lunch"
    at(31);    keys.c()            -- cancelled: nothing recorded
    keys.PGUP()                    -- back to chapter 1
    at(12.5);  keys.e()            -- renamed "Arrival home"
    at(30.5);  keys.DEL()          -- "Lunch" deleted after a yes
    keys.z(); keys["."]()
    at(45)
end
events.shutdown()
local report = assert(io.open(os.getenv("MPV_STUB_REPORT"), "a"))
for _, line in ipairs(osd) do report:write("osd\t", line, "\n") end
for _, line in ipairs(commands) do report:write("cmd\t", line, "\n") end
report:close()
LUA
    local start; start="$d/started"; : >"$start"
    # The session is a Wayland one with XWayland unless RUN_DISPLAY is set empty.
    run() {  # run <play> <zenity answers> <dv_annotate options...>
        local play=$1 answers=$2; shift 2
        printf '%b' "$answers" >"$d/zenity-queue"
        WAYLAND_DISPLAY=wayland-test DISPLAY="${RUN_DISPLAY-:99}" \
        MPV_STUB_PLAY="$play" MPV_STUB_HARNESS="$d/harness.lua" MPV_STUB_LAUNCHES="$d/launches" \
            MPV_STUB_REPORT="$d/report" ZENITY_QUEUE="$d/zenity-queue" PATH="$d/bin:$PATH" \
            timeout 120 "$ROOT/dv/dv_annotate.sh" --compare-dir "$d/cmp" "$@" "$d/ntsc.dv" </dev/null 2>&1
    }
    local out rc session="$d/cmp/annotate_ntsc" ann="$d/ntsc.annotations"
    out=$(run marks 'Arrival\ndropout at the cut\nLunch\n\nArrival home\nyes\n') \
        || { echo "the one-window session failed: $(tail -5 <<<"$out")"; return 1; }
    [[ $(wc -l <"$d/launches") == 1 ]] || { echo "expected one window:"; cat "$d/launches"; return 1; }
    local launch; launch=$(<"$d/launches")
    local want
    for want in $'--start=0\t' $'--vf=bwdif\t' $'--geometry=1360x1020+280+0\t' "$d/ntsc.dv"; do
        [[ $launch == *"$want"* ]] || { echo "the window lacks $want: $launch"; return 1; }
    done
    [[ $launch != *--af=* && $launch != *--input-ipc-server* ]] \
        || { echo "one window was given a pan filter or a peer socket: $launch"; return 1; }
    # Wayland ignores --geometry's position, so with XWayland present mpv
    # starts without WAYLAND_DISPLAY and opens an X11 window.
    [[ $launch == $'wayland=\t'* ]] \
        || { echo "mpv was started on the Wayland display, which ignores --geometry's position: $launch"; return 1; }
    [[ -z $(<"$d/zenity-queue") ]] || { echo "unused zenity answers: $(<"$d/zenity-queue")"; return 1; }
    python3 - "$ann" "$session/resume.json" "$d/report" "$(realpath -m -- "$d/ntsc.dv")" <<'PY' || return 1
import json, sys
ann, resume, report, dv = sys.argv[1:5]
raw = open(f"{ann}/chapters_raw.tsv").read().splitlines()
assert raw == ["dv_secs\ttc\ttitle", "12.500000\t00:00:12.500\tArrival home"], raw
txt = open(f"{ann}/chapters.txt").read().splitlines()
assert txt == ["CHAPTER01=00:00:12.500", "CHAPTER01NAME=Arrival home"], txt
glitches = [line.split("\t") for line in open(f"{ann}/glitches.tsv").read().splitlines()]
assert glitches[0][4] == "position_seconds" and len(glitches) == 2, glitches
row = dict(zip(glitches[0], glitches[1]))
assert (row["label"], row["source_file"], row["position_seconds"], row["event_type"], row["note"]) \
    == ("ntsc", dv, "20.250000", "manual", "dropout at the cut"), row
assert json.load(open(resume))["position_secs"] == 45, open(resume).read()
lines = open(report).read().splitlines()
for want in ("osd\tCHAPTER mark discarded", "cmd\tseek 12.500000 absolute+exact",
             "osd\tChapter 1 renamed", "osd\tChapter 2 deleted", "cmd\tframe-step",
             "osd\tz works against a second video -- this session has only the DV"):
    assert want in lines, (want, lines)
PY
    grep -qF "dv_annotate.sh --resume $session $(realpath -m -- "$d/ntsc.dv")" <<<"$out" \
        || { echo "the session did not print its resume command: $out"; return 1; }
    [[ -f $session/session_info.txt ]] || { echo "no session_info.txt in $session"; return 1; }
    # Logs are kept only with --debug.
    [[ ! -e $session/mpv_annotate.log ]] || { echo "a session without --debug wrote mpv_annotate.log"; return 1; }
    [[ -z $(find "$VIDEO_PRESERVATION_ROOT/non-ai" -path '*annotate-ntsc*' -name run.log -print -quit) ]] \
        || { echo "a session without --debug wrote run.log"; return 1; }
    [[ -z $(find /tmp -maxdepth 1 -name 'dv_annotate_*' -newer "$start" -print -quit) ]] \
        || { echo "temporary files were left in /tmp"; return 1; }

    # The next launch in the folder starts where this one stopped; --start
    # starts elsewhere.
    : >"$d/launches"
    out=$(run none '' --resume "$session") || { echo "resuming failed: $(tail -5 <<<"$out")"; return 1; }
    grep -qF -- $'--start=45.0\t' "$d/launches" \
        || { echo "--resume did not start at the saved position: $(<"$d/launches")"; return 1; }
    : >"$d/launches"
    out=$(RUN_DISPLAY='' run none '' --start 1:00) || { echo "--start failed: $(tail -5 <<<"$out")"; return 1; }
    grep -qF -- $'--start=60.0\t' "$d/launches" \
        || { echo "--start 1:00 did not start at 60 s: $(<"$d/launches")"; return 1; }
    # Without XWayland the window stays on Wayland, and the run says that the
    # desktop places it.
    grep -qF -- $'wayland=wayland-test\t' "$d/launches" \
        || { echo "mpv lost the Wayland display with no X display to use: $(<"$d/launches")"; return 1; }
    grep -qF 'Windows: placed by the desktop' <<<"$out" \
        || { echo "unplaceable windows not reported: $(tail -5 <<<"$out")"; return 1; }

    # A mark that cannot be written says so in the window and the terminal, and
    # is logged with the helper's reason without --debug, with nothing else.
    chmod a-w "$ann/chapters_raw.tsv"
    out=$(run fail 'Too late\n'); rc=$?
    chmod u+w "$ann/chapters_raw.tsv"
    (( rc == 0 )) || { echo "the failed-write session failed: $(tail -5 <<<"$out")"; return 1; }
    grep -qF $'osd\tCHAPTER NOT recorded' "$d/report" \
        || { echo "an unwritten chapter was not reported in the window: $(<"$d/report")"; return 1; }
    grep -q '^osd	terminal: chapter @ DV 50.000 not recorded in .*chapters_raw.tsv: ' "$d/report" \
        || { echo "an unwritten chapter was not reported in the terminal: $(<"$d/report")"; return 1; }
    grep -q 'ERROR: chapter @ DV 50.000 not recorded in .*chapters_raw.tsv: .*Permission denied' \
        "$session/mpv_annotate.log" 2>/dev/null \
        || { echo "an unwritten chapter was not logged with its reason: $(cat "$session/mpv_annotate.log" 2>&1)"; return 1; }
    ! grep -qv 'ERROR: ' "$session/mpv_annotate.log" \
        || { echo "without --debug the player log holds more than errors: $(<"$session/mpv_annotate.log")"; return 1; }
    ! grep -qF 'Too late' "$ann/chapters_raw.tsv" || { echo "the unwritten chapter was recorded"; return 1; }

    out=$(run none '' --debug) || { echo "--debug failed: $(tail -5 <<<"$out")"; return 1; }
    grep -qF 'startup v' "$session/mpv_annotate.log" 2>/dev/null \
        || { echo "--debug wrote no player log in $session"; return 1; }
    [[ -n $(find "$VIDEO_PRESERVATION_ROOT/non-ai" -path '*annotate-ntsc*' -name run.log -print -quit) ]] \
        || { echo "--debug wrote no run.log"; return 1; }
}

# One input must be a .dv; options that act on a second video, a side-by-side
# session folder, a bad --start, and a DV whose folder cannot take its marks
# are refused with one, before any run folder is made.
t_dv_annotate_one_input_refusals() {
    local d; d=$(workdir dv_annotate_refusals ntsc.dv progressive.mkv)
    mkdir -p "$d/bin" "$d/cmp" "$d/pair" "$d/readonly"
    cp -- "$d/ntsc.dv" "$d/readonly/readonly_capture.dv"
    chmod a-w "$d/readonly"
    local stub
    for stub in mpv zenity; do printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/$stub"; done
    chmod +x "$d/bin"/*
    printf '{"offset": 0}\n' >"$d/pair/alignment.json"
    local out rc
    check() {  # check <status> <message> <dv_annotate arguments...>
        local want=$1 msg=$2; shift 2
        rc=0; out=$(PATH="$d/bin:$PATH" timeout 60 "$ROOT/dv/dv_annotate.sh" "$@" </dev/null 2>&1) || rc=$?
        [[ $rc == "$want" ]] || { echo "dv_annotate $* exited $rc, not $want: $out"; return 1; }
        grep -qF -- "$msg" <<<"$out" || { echo "dv_annotate $* did not say '$msg': $out"; return 1; }
    }
    check 1 'A single input must be a .dv capture' --compare-dir "$d/cmp" "$d/progressive.mkv" || return 1
    check 2 '--aligned works with a second video' --aligned "$d/ntsc.dv" || return 1
    check 2 '--left-label works with a second video' --left-label L "$d/ntsc.dv" || return 1
    check 2 'give one .dv capture, or a .dv capture and a second video' \
        "$d/ntsc.dv" "$d/progressive.mkv" "$d/ntsc.dv" || return 1
    check 1 'is a side-by-side session' --compare-dir "$d/cmp" --resume "$d/pair" "$d/ntsc.dv" || return 1
    check 1 'Could not parse time value' --compare-dir "$d/cmp" --start 'TIME' "$d/ntsc.dv" || return 1
    check 1 'and that cannot be written there' "$d/readonly/readonly_capture.dv" || return 1
    chmod u+w "$d/readonly"
    [[ ! -e $d/ntsc.annotations && ! -e $d/readonly/readonly_capture.annotations ]] \
        || { echo "a refused run made an annotations folder"; return 1; }
    [[ -z $(find "$VIDEO_PRESERVATION_ROOT" -maxdepth 2 -name '*annotate-ntsc*' -newer "$d/pair/alignment.json" -print -quit) \
       && -z $(find "$VIDEO_PRESERVATION_ROOT" -maxdepth 2 -name '*annotate-readonly_capture*' -print -quit) ]] \
        || { echo "a refused run left a run folder"; return 1; }
}

# Phase 3's z/x nudges step the right window, and a container without a frame
# index (MPEG-PS here) cannot step backwards, so when the right file lacks an
# index and the left has one dual_compare.sh must warn and offer to exchange
# them. Accepting carries a session saved for the old order across, mirrored
# for the exchanged sides; declining keeps the given order; two files of the
# same kind prompt nothing.
t_dual_compare_unindexed_right_offer() {
    local d; d=$(workdir dual_unindexed progressive.mp4 interlaced.mpg progressive.mkv)
    mkdir -p "$d/bin"
    local calls="$d/viewer-calls"
    cat >"$d/bin/mpv" <<'STUB'
#!/usr/bin/env bash
record=$(printf 'mpv\tview=%s\tleft=%s\tright=%s\toffset=%s\tside=%s\t' \
             "${DIFF_VIEW-}" "${DIFF_LEFT_LABEL-}" "${DIFF_RIGHT_LABEL-}" "${DIFF_OFFSET_LABEL-}" "${DUAL_SIDE-}"
         printf '%s\t' "$@")
printf '%s\n' "$record" >>"$VIEWER_STUB_LOG"
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/xdg-open"
    cat >"$d/bin/xrandr" <<'STUB'
#!/usr/bin/env bash
printf 'Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767\n'
printf 'TEST-1 connected primary 1920x1080+0+0\n'
STUB
    chmod +x "$d/bin/"*
    run() {  # run <answers> <sessions-dir> <out> <left> <right>
        mkdir -p "$2"
        printf '%b' "$1" | VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 script -qec \
            "'$ROOT/compare/dual_compare.sh' --aligned --diff --software-render --compare-dir '$2' '$4' '$5'" \
            /dev/null >"$3" 2>&1
    }
    local out

    # MP4 left, MPEG-PS right: warned and exchanged. With nothing to save, the
    # --aligned run leaves no session for either order.
    : >"$calls"; out="$d/accept.out"
    run 'y\n' "$d/s1" "$out" "$d/progressive.mp4" "$d/interlaced.mpg" \
        || { echo "accepting the index exchange failed:"; tail -5 "$out"; return 1; }
    grep -qF 'right view [interlaced] is in a container with no frame index' "$out" \
        || { echo "the un-indexed right file was not warned about"; return 1; }
    grep -qF $'mpv\tview=side\tleft=interlaced\tright=progressive\toffset=0' "$calls" \
        || { echo "accepting did not put the indexed file on the right:"; cat "$calls"; return 1; }
    [[ ! -e $d/s1/compare_interlaced_vs_progressive && ! -e $d/s1/compare_progressive_vs_interlaced ]] \
        || { echo "an --aligned run with nothing to save left a session behind"; return 1; }

    # Side by side, the un-indexed file (now on the left) gets a demuxer
    # preroll so its seeks and back-steps land exactly; the MP4 does not.
    : >"$calls"; out="$d/sbs.out"
    mkdir -p "$d/s1"
    VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 "$ROOT/compare/dual_compare.sh" \
        --aligned --software-render --compare-dir "$d/s1" \
        "$d/interlaced.mpg" "$d/progressive.mp4" >"$out" 2>&1 </dev/null \
        || { echo "side-by-side launch failed:"; tail -5 "$out"; return 1; }
    grep -qF '[Seek] Left  : no frame index' "$out" && ! grep -qF '[Seek] Right' "$out" \
        || { echo "the preroll was not reported for the left side only"; return 1; }
    grep -P $'side=left\t.*--hr-seek-demuxer-offset=2\t.*interlaced\.mpg' "$calls" >/dev/null \
        || { echo "the un-indexed left window was launched without the preroll:"; cat "$calls"; return 1; }
    grep -P $'side=right\t' "$calls" | grep -qF -- '--hr-seek-demuxer-offset' \
        && { echo "the indexed right window was given a preroll:"; cat "$calls"; return 1; }

    # Declined: the given order stands.
    : >"$calls"; out="$d/decline.out"
    run 'n\n' "$d/s2" "$out" "$d/progressive.mp4" "$d/interlaced.mpg" \
        || { echo "declining the index exchange failed:"; tail -5 "$out"; return 1; }
    grep -qF 'Keeping the given order' "$out" \
        || { echo "declining was not acknowledged"; return 1; }
    grep -qF $'mpv\tview=side\tleft=progressive\tright=interlaced\toffset=0' "$calls" \
        || { echo "declining did not keep the given order:"; cat "$calls"; return 1; }

    # A session saved with the MPEG-PS on the right is carried across when
    # the exchange is accepted: mirrored into the new directory, the original
    # untouched.
    local old="$d/s3/compare_progressive_vs_interlaced"
    mkdir -p "$old"
    cat >"$old/alignment.json" <<'JSON'
{"offset": 0.25, "aligned_at_secs": 10, "left_label": "progressive", "right_label": "interlaced",
 "left_file": "/x/progressive.mp4", "right_file": "/x/interlaced.mpg",
 "offset_points": [{"secs": 10, "offset": 0.25, "saved_by": "test"},
                   {"secs": 100, "offset": 0.30, "saved_by": "test"}]}
JSON
    local before; before=$(sha256sum "$old/alignment.json")
    : >"$calls"; out="$d/migrate.out"
    run 'y\n' "$d/s3" "$out" "$d/progressive.mp4" "$d/interlaced.mpg" \
        || { echo "exchange with an existing session failed:"; tail -5 "$out"; return 1; }
    grep -qF 'Migrating session from old ordering to new' "$out" \
        || { echo "the existing session was not migrated"; return 1; }
    [[ $(sha256sum "$old/alignment.json") == "$before" ]] \
        || { echo "the original session was modified by the migration"; return 1; }
    python3 - "$d/s3/compare_interlaced_vs_progressive/alignment.json" <<'PY' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
pts = [(p["secs"], p["offset"]) for p in d["offset_points"]]
want = [(9.75, -0.25), (99.7, -0.3)]
if d["offset"] != -0.25 or d["aligned_at_secs"] != 9.75 or pts != want \
        or (d["left_label"], d["right_label"]) != ("interlaced", "progressive") \
        or (d["left_file"], d["right_file"]) != ("/x/interlaced.mpg", "/x/progressive.mp4"):
    raise SystemExit(f"mirrored alignment is wrong: {d}")
PY
    grep -qF $'mpv\tview=side\tleft=interlaced\tright=progressive\toffset=-0.25' "$calls" \
        || { echo "the viewer did not receive the mirrored offset:"; cat "$calls"; return 1; }

    # Same kind on both sides: no prompt, so no terminal is needed at all.
    cp -- "$d/interlaced.mpg" "$d/other.mpg"
    mkdir -p "$d/s4" "$d/s5"
    VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 "$ROOT/compare/dual_compare.sh" \
        --aligned --diff --software-render --compare-dir "$d/s4" \
        "$d/interlaced.mpg" "$d/other.mpg" >"$d/both_mpg.out" 2>&1 </dev/null \
        || { echo "two un-indexed inputs should run without a prompt:"; tail -5 "$d/both_mpg.out"; return 1; }
    VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 "$ROOT/compare/dual_compare.sh" \
        --aligned --diff --software-render --compare-dir "$d/s5" \
        "$d/progressive.mp4" "$d/progressive.mkv" >"$d/both_indexed.out" 2>&1 </dev/null \
        || { echo "two indexed inputs should run without a prompt:"; tail -5 "$d/both_indexed.out"; return 1; }
    ! grep -qF 'is in a container with no frame index' "$d/both_mpg.out" "$d/both_indexed.out" \
        || { echo "a warning was printed although no exchange could help"; return 1; }
    ! grep -qF '[Seek]' "$d/both_mpg.out" "$d/both_indexed.out" \
        || { echo "--diff has its own single-window preroll; no per-side report belongs there"; return 1; }
    : >"$calls"
    VIEWER_STUB_LOG="$calls" PATH="$d/bin:$PATH" timeout 120 "$ROOT/compare/dual_compare.sh" \
        --aligned --software-render --compare-dir "$d/s4" \
        "$d/interlaced.mpg" "$d/other.mpg" >"$d/both_mpg_sbs.out" 2>&1 </dev/null \
        || { echo "two un-indexed inputs side by side failed:"; tail -5 "$d/both_mpg_sbs.out"; return 1; }
    grep -qF '[Seek] Left  : no frame index' "$d/both_mpg_sbs.out" && grep -qF '[Seek] Right : no frame index' "$d/both_mpg_sbs.out" \
        || { echo "two un-indexed inputs should both be given the preroll"; return 1; }
    [[ $(grep -c -- '--hr-seek-demuxer-offset=2' "$calls") -eq 2 ]] \
        || { echo "both un-indexed windows should be launched with the preroll:"; cat "$calls"; return 1; }
}

t_sony_by_day_links() {
    local d="$TMPROOT/sony_by_day" source="$TMPROOT/sony_by_day/source"
    local target="$TMPROOT/sony_by_day/by-day"
    mkdir -p "$source" "$d/bin"
    printf a >"$source/00001.MTS"; printf b >"$source/00002.mts"; printf c >"$source/no-date.MTS"
    cat >"$d/bin/exiftool" <<'STUB'
#!/usr/bin/env bash
record=""; for a in "$@"; do record=$a; done
case ${record##*/} in
  00001.MTS) printf '20200102-030405\n' ;;
  00002.mts) printf '20200102-040506\n' ;;
  *) exit 0 ;;
esac
STUB
    chmod +x "$d/bin/exiftool"
    local out
    out=$(PATH="$d/bin:$PATH" timeout 60 "$ROOT/video_processing/sony_avchd_by_day.sh" \
        --source "$source" --target "$target" --dry-run 2>&1); local rc=$?
    (( rc != 0 )) || { echo "by-day dry run accepted missing capture metadata"; return 1; }
    grep -qF 'Would create:         2 link(s)' <<<"$out" \
        || { echo "by-day dry run planned the wrong link count: $out"; return 1; }
    [[ ! -e $target ]] || { echo "by-day dry run created its target tree"; return 1; }

    # Remove the deliberately invalid clip, apply, and verify relative links
    # resolve back to the exact originals even through a symlinked target root.
    mv -- "$source/no-date.MTS" "$d/no-date.ignored"
    mkdir -p "$d/actual-parent"
    ln -s "$d/actual-parent" "$d/linked-parent"
    target="$d/linked-parent/by-day"
    PATH="$d/bin:$PATH" timeout 60 "$ROOT/video_processing/sony_avchd_by_day.sh" \
        --source "$source" --target "$target" >/dev/null 2>&1 \
        || { echo "by-day link creation failed"; return 1; }
    local first="$d/actual-parent/by-day/20200102/sony.20200102-030405.00001.MTS"
    local second="$d/actual-parent/by-day/20200102/sony.20200102-040506.00002.MTS"
    [[ -L $first && -L $second ]] || { echo "expected by-day links were not created"; return 1; }
    [[ $(realpath "$first") == $(realpath "$source/00001.MTS") ]] \
        || { echo "first relative link resolves to the wrong source"; return 1; }
    [[ $(realpath "$second") == $(realpath "$source/00002.mts") ]] \
        || { echo "second relative link resolves to the wrong source"; return 1; }
    out=$(PATH="$d/bin:$PATH" timeout 60 "$ROOT/video_processing/sony_avchd_by_day.sh" \
        --source "$source" --target "$target" 2>&1) \
        || { echo "idempotent by-day run failed: $out"; return 1; }
    grep -qF 'Already current:      2 link(s)' <<<"$out" \
        || { echo "by-day rerun did not recognize current links"; return 1; }

    rm "$second"; ln -s ../../wrong.mts "$second"
    out=$(PATH="$d/bin:$PATH" timeout 60 "$ROOT/video_processing/sony_avchd_by_day.sh" \
        --source "$source" --target "$target" 2>&1); rc=$?
    (( rc != 0 )) || { echo "by-day run accepted a conflicting link"; return 1; }
    grep -qF '[WARNING] Conflict:' <<<"$out" \
        || { echo "conflicting by-day link was not reported"; return 1; }
    [[ $(readlink "$second") == ../../wrong.mts ]] \
        || { echo "by-day run overwrote a conflicting link"; return 1; }
}

build_avchd_clip() { # build_avchd_clip <path> [video-source]
    local video_source=${2:-testsrc2=size=1920x1080:rate=30000/1001:duration=0.25}
    ffmpeg -v error -y \
        -f lavfi -i "$video_source" \
        -f lavfi -i 'anullsrc=r=48000:cl=5.1' -t 0.25 \
        -vf setfield=tff -c:v libx264 -preset ultrafast -flags +ilme+ildct \
        -x264-params tff=1 -pix_fmt yuv420p -c:a ac3 -f mpegts "$1"
}

# Recursive grouping places each capture on the day it was recorded rather than
# the day someone filed it under, so a tree nobody has sorted becomes usable
# without moving files first. The synthetic fixture carries no camcorder subcode
# -- ffmpeg wrote it, not a camcorder -- which is exactly why the subcode-only
# mode must refuse it rather than fall back to the filename.
t_daily_dv_recursive_grouping() {
    local d="$TMPROOT/dv_recursive" tree="$TMPROOT/dv_recursive/tree"
    local root="$TMPROOT/dv_recursive/pres"
    mkdir -p "$tree/one/deeper" "$tree/two"
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy \
        "$tree/one/deeper/dv.20200102-030405.avi" || return 1
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy \
        "$tree/two/dv.20200102-113000.avi" || return 1
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy \
        "$tree/two/dv.20200305-090000.avi" || return 1

    local out
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --dry-run 2>&1) \
        || { echo "recursive plan failed: $out"; return 1; }
    grep -qF 'Days to process: 2 (grouped by resolved recording time)' <<<"$out" \
        || { echo "captures were not grouped into their two recording days: $out"; return 1; }
    grep -qF 'Captures: 3' <<<"$out" \
        || { echo "the capture total was not reported: $out"; return 1; }
    grep -qE '^20200102 \(2 capture' <<<"$out" \
        || { echo "the two same-day captures were not grouped together"; return 1; }
    [[ ! -d $root/non-ai ]] || { echo "a plan created a run directory"; return 1; }

    # Two plans are compared as text, so the plan a person reads has to outlive
    # the dry run and name each day the same way under both groupings; a day
    # labelled 20200102 in one and 20200102_Something in the other would mark
    # every day as changed and bury the captures that actually moved.
    local day_tree
    day_tree=$(sed -n 's/^  Day tree:  \([^ ]*\).*/\1/p' <<<"$out")
    [[ -s $day_tree ]] || { echo "the dry run left no readable day tree"; return 1; }
    grep -qx '20200102 (2 capture(s))' "$day_tree" \
        || { echo "the day tree does not name the day by its date"; return 1; }

    # A capture with no readable tape time cannot be placed in a plan declared
    # to come from the tape, and saying so beats guessing from the filename.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --time-source subcode --on-anomaly abort --dry-run 2>&1); local rc=$?
    (( rc != 0 )) || { echo "subcode-only grouping accepted captures with no subcode"; return 1; }
    grep -qF 'no usable subcode time' <<<"$out" \
        || { echo "the missing subcode was not explained: $out"; return 1; }

    # Without a controlling terminal and without a policy, an anomaly stops the
    # run. Redirecting stdin is not enough: the tool deliberately opens
    # /dev/tty so a command whose ordinary input is redirected can still ask
    # its operator. Start a new session here so /dev/tty genuinely is absent;
    # otherwise an interactive test run waits at the prompt until timeout.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 python3 -c '
import os, sys
os.setsid()
os.execv(sys.argv[1], sys.argv[1:])
' "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --time-source subcode --dry-run 2>&1); rc=$?
    (( rc != 0 )) || { echo "anomalies were resolved without a policy or a terminal"; return 1; }
    grep -qF 'no terminal to ask' <<<"$out" \
        || { echo "the non-interactive refusal was not explained: $out"; return 1; }

    # One MP4 per discovered day, all in one run, chaptered from resolved times.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 600 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --mode0 --preset ultrafast --crf 30 --yes 2>&1) \
        || { echo "recursive encode failed: $out"; return 1; }
    local run
    run=$(find "$root/non-ai" -mindepth 1 -maxdepth 1 -type d | head -1)
    [[ -n $run ]] || { echo "recursive encode made no run directory"; return 1; }
    [[ -f $run/videos/20200102.mp4 && -f $run/videos/20200305.mp4 ]] \
        || { echo "one MP4 per recording day was not produced"; return 1; }
    [[ -f $run/day-plan.tsv ]] || { echo "the run kept no day plan"; return 1; }
    [[ $(ffprobe -v error -show_chapters -of csv=p=0 "$run/videos/20200102.mp4" | wc -l) -eq 2 ]] \
        || { echo "the two-capture day did not get two chapters"; return 1; }
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$run/videos/20200102.mp4")
    [[ ${titles[0]} == '2020-01-02 03:04:05' && ${titles[1]} == '2020-01-02 11:30:00' ]] \
        || { echo "chapters are not labelled with the resolved recording times: ${titles[*]}"; return 1; }
    python3 - "$run" <<'PY' || return 1
import json, pathlib, sys
run = pathlib.Path(sys.argv[1])
data = json.loads((run / 'run.json').read_text())
assert len(data['videos']) == 2, data['videos']
assert data['finished'], data
PY
}

# New raw captures must reach the daily-video producer without being renamed
# into a collection-specific convention first. Their tape IDs need not sort
# in recording order; recursive grouping must still put the pictures and
# chapter labels on the resolved recording timeline.
t_daily_dv_capture_names() {
    local d="$TMPROOT/dv_capture_names" tree="$TMPROOT/dv_capture_names/tree"
    local root="$TMPROOT/dv_capture_names/pres" out run
    mkdir -p "$tree/session one" "$tree/session two" "$d/tmp"
    cp -- "$FIXTURES/ntsc.dv" "$tree/session one/tape-02_2020.01.02_03-04-05.dv"
    cp -- "$FIXTURES/ntsc.dv" "$tree/session one/tape-01_2020.01.02_11.30.00.dv"
    cp -- "$FIXTURES/ntsc.dv" "$tree/session two/tape-03_2020.03.05_09-00-00001.dv"
    cp -- "$FIXTURES/ntsc.dv" "$tree/session two/dv.20200306-090000.dv"
    # Unnamed analog captures and files still being captured are not inputs.
    cp -- "$FIXTURES/ntsc.dv" "$tree/session one/analog.dv"
    cp -- "$FIXTURES/ntsc.dv" "$tree/session one/.in-progress-tape-01_2020.01.02_12-00-00.dv"

    out=$(TMPDIR="$d/tmp" VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --dry-run 2>&1) \
        || { echo "capture-name plan failed: $out"; return 1; }
    grep -qF 'Captures: 4' <<<"$out" \
        || { echo "native and legacy captures were not discovered correctly: $out"; return 1; }
    python3 - "$d/tmp/dv-day-plan-recording-time-auto/day-plan.tsv" <<'PY' || return 1
import csv, sys
with open(sys.argv[1]) as fh:
    rows = list(csv.DictReader(fh, delimiter='\t'))
assert [r['recorded_at'] for r in rows] == [
    '2020-01-02 03:04:05', '2020-01-02 11:30:00',
    '2020-03-05 09:00:00', '2020-03-06 09:00:00'], rows
assert all(r['filename_time'] == r['recorded_at'] for r in rows), rows
assert all(r['status'] == 'included' for r in rows), rows
assert rows[0]['path'].endswith('tape-02_2020.01.02_03-04-05.dv'), rows
PY

    # The normal recursive encode must also use these files and their titles,
    # rather than merely showing a plausible plan.
    run="$root/non-ai/capture-names"
    out=$(TMPDIR="$d/tmp" VIDEO_PRESERVATION_ROOT="$root" timeout 180 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --input-root "$tree" --day 20200102 --run-id capture-names \
        --mode0 --preset ultrafast --threads 2 --yes 2>&1) \
        || { echo "capture-name encode failed: $out"; return 1; }
    local -a titles=()
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$run/videos/20200102.mp4")
    [[ ${titles[*]} == '2020-01-02 03:04:05 2020-01-02 11:30:00' ]] \
        || { echo "capture chapters lost recording order: ${titles[*]}"; return 1; }

    # The single-day interface and sweep must order filename timestamps ahead
    # of tape IDs: annual sorts before birthday but was recorded later.
    mkdir -p "$d/20200305" "$d/outputs" "$d/wrong-order"
    cp -- "$tree/session two/tape-03_2020.03.05_09-00-00001.dv" \
        "$d/20200305/birthday_2020.03.05_09-00-00001.dv"
    cp -- "$FIXTURES/ntsc.dv" "$d/20200305/annual_2020.03.05_10.30.00.dv"
    out=$(TMPDIR="$d/tmp" VIDEO_PRESERVATION_ROOT="$root" timeout 180 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --mode0 --preset ultrafast --threads 2 --yes \
        -o "$d/outputs/20200305.mp4" "$d/20200305" 2>&1) \
        || { echo "capture-name single-day encode failed: $out"; return 1; }
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$d/outputs/20200305.mp4")
    [[ ${titles[*]} == '2020-03-05 09:00:00 2020-03-05 10:30:00' ]] \
        || { echo "single-day captures are not in recording order: ${titles[*]}"; return 1; }

    # The independent auditor and batch preflight must recognize those same
    # sources, rather than reporting an empty day after a successful encode.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/check_daily_distribution.sh" --kind dv \
        --input-root "$d" --output-root "$d/outputs" --day 20200305 2>&1) \
        || { echo "capture-name audit failed: $out"; return 1; }
    grep -qF 'OK (all checks):            1' <<<"$out" \
        || { echo "the capture-name day was not independently verified: $out"; return 1; }

    # A copy whose chapter labels follow tape-ID order must be refused by the
    # independent auditor, even though all source clips are represented.
    cat >"$d/wrong-order.ffmetadata" <<'META'
;FFMETADATA1
[CHAPTER]
TIMEBASE=1/1000
START=0
END=1001
title=2020-03-05 10:30:00
[CHAPTER]
TIMEBASE=1/1000
START=1001
END=2002
title=2020-03-05 09:00:00
META
    ffmpeg -v error -i "$d/outputs/20200305.mp4" -f ffmetadata \
        -i "$d/wrong-order.ffmetadata" -map 0 -map_chapters 1 -c copy \
        "$d/wrong-order/20200305.mp4" || return 1
    local rc
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/check_daily_distribution.sh" --kind dv \
        --input-root "$d" --output-root "$d/wrong-order" --day 20200305 2>&1); rc=$?
    (( rc != 0 )) && grep -qF "Segment 1 order mismatch:" <<<"$out" \
        || { echo "the auditor accepted tape-ID chapter order: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 120 \
        "$ROOT/video_processing/build_daily_distributions.sh" --kind dv \
        --input-root "$d" --day 20200305 --run-id capture-sweep --no-probe 2>&1) \
        || { echo "capture-name sweep plan failed: $out"; return 1; }
    grep -qF 'To encode:    1' <<<"$out" \
        || { echo "the sweep did not recognize the capture-name day: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 180 \
        "$ROOT/video_processing/build_daily_distributions.sh" --kind dv \
        --input-root "$d" --day 20200305 --run-id capture-sweep \
        --mode0 --preset ultrafast --threads 2 --yes 2>&1) \
        || { echo "capture-name sweep encode failed: $out"; return 1; }
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$root/non-ai/capture-sweep/videos/20200305.mp4")
    [[ ${titles[*]} == '2020-03-05 09:00:00 2020-03-05 10:30:00' ]] \
        || { echo "the sweep lost recording order: ${titles[*]}"; return 1; }
}

t_daily_dv_encode_and_check() {
    local d="$TMPROOT/daily_dv" day="$TMPROOT/daily_dv/input/20200102"
    local outputs="$TMPROOT/daily_dv/outputs" bad="$TMPROOT/daily_dv/bad"
    mkdir -p "$day" "$outputs" "$bad"
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy "$day/dv.20200102-030405.avi" \
        || { echo "could not wrap first synthetic DV clip"; return 1; }
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -vf negate -c:v dvvideo \
        -pix_fmt yuv411p -c:a pcm_s16le -f dv "$d/second.dv" \
        || { echo "could not build second synthetic DV clip"; return 1; }
    ffmpeg -v error -y -f dv -i "$d/second.dv" -r 30000/1001 -c copy \
        "$day/dv.20200102-040506.avi" \
        || { echo "could not wrap second synthetic DV clip"; return 1; }
    printf ignored >"$day/dv.20200102-ignored.txt"

    local output="$outputs/20200102.mp4" out
    out=$(timeout 180 "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --mode0 --preset ultrafast --yes -o "$output" "$day" 2>&1) \
        || { echo "daily DV encode failed: $out"; return 1; }
    grep -qF 'Source files:   2' <<<"$out" \
        || { echo "daily DV encoder selected the wrong sources"; return 1; }
    [[ -s $output ]] || { echo "daily DV output was not produced"; return 1; }
    [[ $(ffprobe -v error -show_chapters -of csv=p=0 "$output" | wc -l) -eq 2 ]] \
        || { echo "daily DV output has the wrong chapter count"; return 1; }
    [[ $(vcodec "$output") == h264 && $(astream "$output") == aac,2 ]] \
        || { echo "daily DV output has the wrong stream contract"; return 1; }
    local colour; colour=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$output" | paste -sd, -)
    [[ $colour == smpte170m,smpte170m,smpte170m ]] \
        || { echo "daily DV output is not labelled SMPTE 170M: $colour"; return 1; }
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$output")
    [[ ${titles[*]} == '2020-01-02 03:04:05 2020-01-02 04:05:06' ]] \
        || { echo "daily DV chapters are absent or out of source-name order: ${titles[*]}"; return 1; }

    local original_sum; original_sum=$(sha256sum <"$output")
    out=$(timeout 180 "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --mode0 --preset ultrafast --yes -o "$output" "$day" 2>&1); local rc=$?
    (( rc != 0 )) || { echo "daily DV encoder overwrote an existing output without --force"; return 1; }
    grep -qF 'output already exists (use --force to replace it)' <<<"$out" \
        || { echo "daily DV collision refusal was not explained"; return 1; }
    [[ $(sha256sum <"$output") == "$original_sum" ]] \
        || { echo "daily DV collision changed the existing output"; return 1; }
    cp -- "$day/dv.20200102-030405.avi" "$day/dv.20200102-040506.avi"
    timeout 180 "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --mode0 --preset ultrafast --yes --force -o "$output" "$day" >/dev/null 2>&1 \
        || { echo "daily DV --force replacement failed"; return 1; }
    [[ $(sha256sum <"$output") != "$original_sum" ]] \
        || { echo "daily DV --force did not replace the changed day"; return 1; }

    out=$(timeout 120 "$ROOT/video_processing/check_daily_distribution.sh" --kind dv \
        --input-root "$d/input" --output-root "$outputs" --day 20200102 2>&1) \
        || { echo "checker rejected the generated daily DV output: $out"; return 1; }
    grep -qF 'OK (all checks):            1' <<<"$out" \
        || { echo "checker did not count the generated day as fully valid"; return 1; }
    grep -qF 'Source segments:     2 passed, 0 failed' <<<"$out" \
        || { echo "checker did not verify both source segment durations"; return 1; }

    # Without --day, the newest day with an output is the frontier: an earlier
    # day without one is a gap, and a later one has not been reached yet.
    local early="$d/input/20200101" late="$d/input/20200103"
    mkdir -p "$early" "$late"
    cp -- "$day/dv.20200102-030405.avi" "$early/dv.20200101-030405.avi"
    cp -- "$day/dv.20200102-030405.avi" "$late/dv.20200103-030405.avi"
    out=$(timeout 120 "$ROOT/video_processing/check_daily_distribution.sh" --kind dv \
        --input-root "$d/input" --output-root "$outputs" 2>&1); local rc=$?
    (( rc == 1 )) || { echo "a gap before the frontier exited $rc, expected 1: $out"; return 1; }
    grep -qF 'Processing frontier: 20200102 (latest produced day)' <<<"$out" \
        || { echo "the frontier is not the newest produced day: $out"; return 1; }
    grep -q '^GAP   \[20200101\]' <<<"$out" \
        || { echo "a day before the frontier without an output is not a gap: $out"; return 1; }
    grep -q '^PEND  \[20200103\]' <<<"$out" \
        || { echo "a day beyond the frontier is not pending: $out"; return 1; }
    rm -rf -- "$early" "$late"

    # A stream-identical copy with chapters stripped must be rejected for the
    # precise workflow property it lost, rather than passing format/duration.
    ffmpeg -v error -y -i "$output" -map 0 -map_chapters -1 -c copy "$bad/20200102.mp4" \
        || { echo "could not build chapterless checker negative"; return 1; }
    out=$(timeout 120 "$ROOT/video_processing/check_daily_distribution.sh" --kind dv \
        --input-root "$d/input" --output-root "$bad" --day 20200102 2>&1); local rc=$?
    (( rc != 0 )) || { echo "checker accepted a chapterless daily output"; return 1; }
    grep -qF 'No chapters found' <<<"$out" \
        || { echo "checker did not identify the missing chapters"; return 1; }
    grep -qF 'Missing from output: 2' <<<"$out" \
        || { echo "checker did not account for both omitted source clips"; return 1; }
}

# A command that fails under set -e, rather than a die, ends the daily DV
# encoder inside main(). Its EXIT trap must still remove the partial output
# and the work folder, and the run must end with the failed command's status.
# A clip's start is the earlier clips' lengths added up, each rounded to the
# microsecond, so it can fall just after the clip's first picture as well as
# just before it. The keyframe must be on that picture either way, at both
# output frame rates.
t_daily_dv_clip_keyframes() {
    local d="$TMPROOT/daily_dv_keyframes" day="$TMPROOT/daily_dv_keyframes/input/20200102"
    mkdir -p "$day"
    # 31 frames last 1.03436666...s, so the second clip starts at 1.034367s.
    { cat "$FIXTURES/ntsc.dv"; dd if="$FIXTURES/ntsc.dv" bs=120000 count=1 status=none; } \
        >"$d/first.dv" || { echo "could not build a 31-frame DV clip"; return 1; }
    ffmpeg -v error -y -f dv -i "$d/first.dv" -r 30000/1001 -c copy "$day/dv.20200102-030405.avi" \
        || { echo "could not wrap the 31-frame DV clip"; return 1; }
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy "$day/dv.20200102-040506.avi" \
        || { echo "could not wrap the second DV clip"; return 1; }
    local frames
    frames=$(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$day/dv.20200102-030405.avi")
    [[ $frames == 31 ]] || { echo "the first DV clip has ${frames:-no} frames, not 31"; return 1; }
    local mode output out
    local -a mode_args
    for mode in 29.97 59.94; do
        output="$d/$mode.mp4"
        mode_args=()
        [[ $mode == 29.97 ]] && mode_args=(--mode0)
        out=$(timeout 180 "$ROOT/video_processing/create_daily_dv_distribution.sh" \
            "${mode_args[@]}" --preset ultrafast --yes -o "$output" "$day" 2>&1) \
            || { echo "$mode fps daily DV encode failed: $out"; return 1; }
        grep -qF 'Clip keyframes OK: 1 clip start(s)' <<<"$out" \
            || { echo "$mode fps daily DV encode did not verify its clip keyframes: $out"; return 1; }
        ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags -of csv=p=0 "$output" \
            | awk -F, '$2 ~ /K/ {d = $1 - 31 * 1001 / 30000; if (d < 0) d = -d; if (d < 0.0005) found = 1}
                       END {exit !found}' \
            || { echo "$mode fps output has no keyframe on the second clip's first picture"; return 1; }
    done
}

t_daily_dv_cleanup_after_failure() {
    local d; d=$(workdir daily_dv_failure ntsc.dv)
    local day="$d/input/20200102" outputs="$d/outputs" bin="$d/bin"
    mkdir -p "$day" "$outputs" "$bin"
    ffmpeg -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$day/dv.20200102-030405.avi" \
        || { echo "could not wrap the synthetic DV clip"; return 1; }
    # The first stream check of the finished encode fails.
    local real_ffprobe; real_ffprobe=$(command -v ffprobe)
    cat >"$bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" stream=codec_name "* && " $* " == *"/.daily_distribution."* ]]; then
    exit 7
fi
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$bin/ffprobe"
    local id=daily-dv-failure out rc
    out=$(PATH="$bin:$PATH" REAL_FFPROBE="$real_ffprobe" timeout 180 \
        "$ROOT/video_processing/create_daily_dv_distribution.sh" --mode0 --preset ultrafast \
        --yes --run-id "$id" -o "$outputs/20200102.mp4" "$day" 2>&1); rc=$?
    (( rc == 7 )) \
        || { echo "the failed check did not end the run with its status 7 (exit $rc): $out"; return 1; }
    [[ -z $(find "$outputs" -mindepth 1 -print -quit) ]] \
        || { echo "the failed encode left files beside its output: $(ls -A "$outputs")"; return 1; }
    local run; run=$(find "$VIDEO_PRESERVATION_ROOT" -type d -name "$id" -print -quit)
    [[ -n $run ]] || { echo "the run folder was not found: $out"; return 1; }
    [[ ! -e $run/work ]] || { echo "the failed encode left its work folder: $(ls -A "$run/work")"; return 1; }
}

# AVI exposes DV audio as a separate container stream even though the same
# samples remain interleaved inside every DV video packet. The two views can
# carry different packet time bases, and a wrapper can even expose different
# sound. Assembly must therefore concatenate the embedded DV frame payloads,
# then take both picture and sound from that one frame-locked stream.
t_daily_dv_uses_embedded_audio() {
    local d="$TMPROOT/daily_dv_embedded" day="$TMPROOT/daily_dv_embedded/20200102"
    local raw="$d/embedded.dv" wrapper="$day/dv.20200102-020000.avi"
    local output="$d/20200102.mp4" extracted="$d/from-wrapper.dv" out
    mkdir -p "$day"

    ffmpeg -v error -y \
        -f lavfi -i 'testsrc2=size=720x480:rate=30000/1001:duration=1.001' \
        -f lavfi -i 'sine=frequency=300:sample_rate=48000:duration=1.001' \
        -map 0:v:0 -map 1:a:0 -vf setfield=tff -c:v dvvideo -pix_fmt yuv411p \
        -c:a pcm_s16le -ar 48000 -ac 2 -shortest -f dv "$raw" \
        || { echo "could not build embedded-DV fixture"; return 1; }
    # Preserve the DV packet bytes as the AVI video stream, but give the AVI's
    # separately exposed audio stream a 1200 Hz, 44.1 kHz mono tone. A tool
    # reading container audio will deliver both the wrong content and layout;
    # one reading the DV frame audio will deliver the original 300 Hz, 48 kHz
    # stereo pair.
    ffmpeg -v error -y -f dv -i "$raw" \
        -f lavfi -i 'sine=frequency=1200:sample_rate=44100:duration=1.001' \
        -map 0:v:0 -map 1:a:0 -c:v copy -c:a pcm_s16le -ar 44100 -ac 1 \
        -t 1.001 -f avi "$wrapper" \
        || { echo "could not build conflicting AVI wrapper"; return 1; }
    cp -- "$raw" "$day/dv.20200102-010000.dv"
    cp -- "$raw" "$day/dv.20200102-030000.dv"

    ffmpeg -v error -y -i "$wrapper" -map 0:v:0 -c:v copy -an -f data "$extracted" \
        || { echo "could not expose the AVI's embedded DV fixture"; return 1; }
    local wrapper_hz embedded_hz
    wrapper_hz=$(tone_hz "$wrapper" 0.2)
    embedded_hz=$(tone_hz "$extracted" 0.2)
    (( wrapper_hz > 1100 && wrapper_hz < 1300 )) \
        || { echo "AVI fixture audio is ${wrapper_hz}Hz, expected about 1200"; return 1; }
    (( embedded_hz > 250 && embedded_hz < 350 )) \
        || { echo "embedded DV fixture audio is ${embedded_hz}Hz, expected about 300"; return 1; }

    out=$(timeout 180 "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --mode0 --preset ultrafast --yes -o "$output" "$day" 2>&1) \
        || { echo "mixed raw-DV/AVI assembly failed: $out"; return 1; }
    grep -qF 'Assembly:       concatenate embedded DV frame payloads' <<<"$out" \
        || { echo "assembly did not report the embedded-DV path"; return 1; }
    grep -qF 'Audio span OK:' <<<"$out" \
        || { echo "assembly did not verify the delivered audio span"; return 1; }

    local delivered_hz video_duration audio_duration
    # This window is inside the AVI-wrapped middle clip. It must still contain
    # the 300 Hz audio embedded in that clip's DV frames, not its 1200 Hz AVI
    # audio stream.
    delivered_hz=$(tone_hz "$output" 1.3)
    (( delivered_hz > 250 && delivered_hz < 350 )) \
        || { echo "delivered middle-clip audio is ${delivered_hz}Hz, expected embedded ~300"; return 1; }
    [[ $(astream "$output") == aac,2 ]] \
        || { echo "delivered audio layout came from the AVI wrapper instead of embedded DV"; return 1; }
    video_duration=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=duration -of default=nw=1:nk=1 "$output")
    audio_duration=$(ffprobe -v error -select_streams a:0 \
        -show_entries stream=duration -of default=nw=1:nk=1 "$output")
    awk -v v="$video_duration" -v a="$audio_duration" \
        'BEGIN {d=v-a; if (d<0)d=-d; exit !(d <= 0.10)}' \
        || { echo "mixed-container output lost A/V duration lock: video=$video_duration audio=$audio_duration"; return 1; }
}

# Recursive grouping places each clip on the day the camera recorded it, so a
# camcorder's own STREAM directory of 00000.MTS clips needs no link tree first.
# The synthetic clips carry no DateTimeOriginal -- ffmpeg wrote them, not a
# camera -- which is why the default metadata mode must refuse them rather than
# fall back to a filename, and why --time-source auto is what exercises the
# grouping here.
t_daily_avchd_recursive_grouping() {
    local d="$TMPROOT/avchd_recursive" tree="$TMPROOT/avchd_recursive/tree"
    local root="$TMPROOT/avchd_recursive/pres"
    mkdir -p "$tree/one/deeper" "$tree/two"
    build_avchd_clip "$tree/one/deeper/sony.20200102-030405.00001.MTS" \
        || { echo "could not build first clip"; return 1; }
    build_avchd_clip "$tree/two/sony.20200102-113000.00002.MTS" \
        'smptebars=size=1920x1080:rate=30000/1001:duration=0.25' \
        || { echo "could not build second clip"; return 1; }
    build_avchd_clip "$tree/two/sony.20200305-090000.00003.MTS" \
        || { echo "could not build third clip"; return 1; }

    local out
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 180 \
        "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --input-root "$tree" --time-source auto --dry-run 2>&1) \
        || { echo "recursive plan failed: $out"; return 1; }
    grep -qF 'Days to process: 2 (grouped by resolved recording time)' <<<"$out" \
        || { echo "clips were not grouped into their two recording days: $out"; return 1; }
    [[ ! -d $root/non-ai ]] || { echo "a plan created a run directory"; return 1; }

    local day_tree
    day_tree=$(sed -n 's/^  Day tree:  \([^ ]*\).*/\1/p' <<<"$out")
    [[ -s $day_tree ]] || { echo "the dry run left no readable day tree"; return 1; }
    grep -qx '20200102 (2 capture(s))' "$day_tree" \
        || { echo "the day tree does not name the day by its date"; return 1; }

    # A clip with no readable camera time cannot be placed in a plan declared to
    # come from the camera, and saying so beats guessing from the filename.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 180 \
        "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --input-root "$tree" --on-anomaly abort --dry-run 2>&1); local rc=$?
    (( rc != 0 )) || { echo "metadata-only grouping accepted clips with no DateTimeOriginal"; return 1; }
    grep -qF 'no usable metadata time' <<<"$out" \
        || { echo "the missing camera time was not explained: $out"; return 1; }

    # One MP4 per discovered day, all in one run, chaptered from resolved times.
    out=$(VIDEO_PRESERVATION_ROOT="$root" timeout 600 \
        "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --input-root "$tree" --time-source auto --threads 4 --preset ultrafast --yes 2>&1) \
        || { echo "recursive encode failed: $out"; return 1; }
    local run
    run=$(find "$root/non-ai" -mindepth 1 -maxdepth 1 -type d | head -1)
    [[ -n $run ]] || { echo "recursive encode made no run directory"; return 1; }
    [[ -f $run/videos/20200102.mp4 && -f $run/videos/20200305.mp4 ]] \
        || { echo "one MP4 per recording day was not produced"; return 1; }
    [[ -f $run/day-tree.txt ]] || { echo "the run kept no day tree"; return 1; }
    mapfile -t titles < <(ffprobe -v error -show_entries chapter_tags=title \
        -of default=nw=1:nk=1 "$run/videos/20200102.mp4")
    [[ ${titles[0]} == '2020-01-02 03:04:05' && ${titles[1]} == '2020-01-02 11:30:00' ]] \
        || { echo "chapters are not labelled with the resolved recording times: ${titles[*]}"; return 1; }
}

t_daily_avchd_encode_and_check() {
    local d="$TMPROOT/daily_avchd" day="$TMPROOT/daily_avchd/input/20200102"
    local outputs="$TMPROOT/daily_avchd/outputs"
    mkdir -p "$day" "$outputs"
    build_avchd_clip "$day/sony.20200102-030405.00001.MTS" \
        || { echo "could not build first synthetic AVCHD clip"; return 1; }
    build_avchd_clip "$day/sony.20200102-040506.00002.MTS" \
        'smptebars=size=1920x1080:rate=30000/1001:duration=0.25' \
        || { echo "could not build second synthetic AVCHD clip"; return 1; }
    printf ignored >"$day/sony.20200102-ignored.txt"
    local out
    out=$(timeout 180 "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --threads 4 --preset ultrafast --yes \
        -o "$outputs/20200102.mp4" --log "$d/run.log" "$day" 2>&1) \
        || { echo "daily AVCHD encode failed: $out"; return 1; }
    grep -qF 'Source files:   2' <<<"$out" \
        || { echo "daily AVCHD planner selected the wrong files"; return 1; }
    grep -qF 'Input sizes:    1920x1080' <<<"$out" \
        || { echo "daily AVCHD planner did not recognize the supported layout"; return 1; }
    grep -qF 'Chapters:       2 (one per camera clip)' <<<"$out" \
        || { echo "daily AVCHD planner has the wrong chapter count"; return 1; }
    # The second clip starts at 0.256s, the first clip's container duration,
    # 5.8 ms after the nearest 59.94 fps picture.
    grep -qF 'Clip keyframes OK: 1 clip start(s)' <<<"$out" \
        || { echo "daily AVCHD encode did not verify its clip keyframes: $out"; return 1; }
    local first second
    first=$(grep -nF '2020-01-02 03:04:05' <<<"$out" | tail -1 | cut -d: -f1)
    second=$(grep -nF '2020-01-02 04:05:06' <<<"$out" | tail -1 | cut -d: -f1)
    [[ $first =~ ^[0-9]+$ && $second =~ ^[0-9]+$ && $first -lt $second ]] \
        || { echo "daily AVCHD chapter plan is absent or out of filename order"; return 1; }
    ! grep -Eq 'WARNING: -[0-9]+ nominal source frame' <<<"$out" \
        || { echo "daily AVCHD verifier reported an impossible negative decode loss"; return 1; }
    local output="$outputs/20200102.mp4"
    [[ -s $output ]] || { echo "daily AVCHD output was not produced"; return 1; }
    [[ $(vcodec "$output") == h264 && $(astream "$output") == aac,2 ]] \
        || { echo "daily AVCHD output has the wrong stream contract"; return 1; }
    [[ $(ffprobe -v error -show_chapters -of csv=p=0 "$output" | wc -l) -eq 2 ]] \
        || { echo "daily AVCHD output has the wrong chapter count"; return 1; }
    local original_sum; original_sum=$(sha256sum <"$output")
    out=$(timeout 180 "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --threads 4 --preset ultrafast --yes -o "$output" --log "$d/collision.log" "$day" 2>&1); local rc=$?
    (( rc != 0 )) || { echo "daily AVCHD encoder overwrote an existing output without --force"; return 1; }
    grep -qF 'output exists (use --force)' <<<"$out" \
        || { echo "daily AVCHD collision refusal was not explained"; return 1; }
    [[ $(sha256sum <"$output") == "$original_sum" ]] \
        || { echo "daily AVCHD collision changed the existing output"; return 1; }
    cp -- "$day/sony.20200102-030405.00001.MTS" "$day/sony.20200102-040506.00002.MTS"
    timeout 180 "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --threads 4 --preset ultrafast --yes --force -o "$output" \
        --log "$d/force.log" "$day" >/dev/null 2>&1 \
        || { echo "daily AVCHD --force replacement failed"; return 1; }
    [[ $(sha256sum <"$output") != "$original_sum" ]] \
        || { echo "daily AVCHD --force did not replace the changed day"; return 1; }
    out=$(timeout 120 "$ROOT/video_processing/check_daily_distribution.sh" --kind avchd \
        --input-root "$d/input" --output-root "$outputs" --day 20200102 2>&1) \
        || { echo "checker rejected the generated daily AVCHD output: $out"; return 1; }
    grep -qF 'OK (all checks):            1' <<<"$out" \
        || { echo "checker did not count the AVCHD day as fully valid"; return 1; }
    grep -qF 'Source segments:     2 passed, 0 failed' <<<"$out" \
        || { echo "checker did not verify both AVCHD segment durations"; return 1; }
}

# The daily AVCHD output is labelled BT.709, and labelling must not change the
# pictures. An unlabelled source counts as BT.601, so a conversion to BT.709
# would move this red's luma by about 11 levels.
t_daily_avchd_colour_labelled() {
    local d="$TMPROOT/daily_avchd_colour" day="$TMPROOT/daily_avchd_colour/input/20200102"
    mkdir -p "$day" "$d/outputs"
    local clip="$day/sony.20200102-030405.00001.MTS" output="$d/outputs/20200102.mp4"
    build_avchd_clip "$clip" 'color=c=0xC83228:size=1920x1080:rate=30000/1001:duration=0.25' \
        || { echo "could not build the synthetic AVCHD clip"; return 1; }
    local out
    out=$(timeout 180 "$ROOT/video_processing/create_daily_avchd_distribution.sh" \
        --threads 4 --preset ultrafast --yes -o "$output" --log "$d/run.log" "$day" 2>&1) \
        || { echo "daily AVCHD encode failed: $out"; return 1; }
    local colour; colour=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$output" | paste -sd, -)
    [[ $colour == bt709,bt709,bt709 ]] \
        || { echo "daily AVCHD output is not labelled BT.709: $colour"; return 1; }
    yuv_avg() {
        ffmpeg -v error -i "$1" -vf format=yuv444p,scale=1:1:flags=area -frames:v 1 \
            -f rawvideo - 2>/dev/null | od -An -tu1 | xargs
    }
    local source_yuv output_yuv
    source_yuv=$(yuv_avg "$clip"); output_yuv=$(yuv_avg "$output")
    awk -v a="$source_yuv" -v b="$output_yuv" 'BEGIN {
        if (split(a, x, " ") != 3 || split(b, y, " ") != 3) exit 1
        for (i = 1; i <= 3; i++) { d = x[i] - y[i]; if (d < -3 || d > 3) exit 1 }
    }' || { echo "labelling changed the pictures: source YUV $source_yuv, output $output_yuv"; return 1; }
}

t_sony_contact_sheets() {
    local d="$TMPROOT/contact_sheets" stream="$TMPROOT/contact_sheets/stream"
    local sheets="$TMPROOT/contact_sheets/sheets"
    mkdir -p "$stream" "$d/bin"
    cp -- "$FIXTURES/progressive.mp4" "$stream/00001.MTS"
    cp -- "$FIXTURES/progressive.mp4" "$stream/00002.MTS"
    cp -- "$FIXTURES/progressive.mp4" "$stream/00003.MTS"
    cat >"$d/bin/exiftool" <<'STUB'
#!/usr/bin/env bash
printf '00001.MTS\t2020:01:02 03:04:05\t1.000\n'
printf '00002.MTS\t2020:01:02 04:05:06\t1.000\n'
printf '00003.MTS\t2020:01:03 05:06:07\t1.000\n'
STUB
    chmod +x "$d/bin/exiftool"
    local out
    out=$(PATH="$d/bin:$PATH" timeout 120 "$ROOT/video_processing/sony_day_contact_sheets.sh" \
        --stream-dir "$stream" --output-dir "$sheets" --only 20200102 \
        --tile-width 120 --columns 6 2>&1) \
        || { echo "Sony contact-sheet build failed: $out"; return 1; }
    grep -qF 'Found 3 clips across 2 day(s).' <<<"$out" \
        || { echo "contact-sheet inventory did not retain both days"; return 1; }
    grep -qF '20200102  2 clips' <<<"$out" \
        || { echo "contact sheet did not include both selected-day clips"; return 1; }
    [[ -s $sheets/20200102.jpg && ! -e $sheets/20200103.jpg ]] \
        || { echo "--only did not restrict contact-sheet output"; return 1; }
    local dims
    dims=$(identify -format '%wx%h' "$sheets/20200102.jpg")
    [[ ${dims%x*} -ge 240 && ${dims#*x} -gt 100 ]] \
        || { echo "contact sheet has implausible dimensions: $dims"; return 1; }
    local before; before=$(sha256sum <"$sheets/20200102.jpg")
    out=$(PATH="$d/bin:$PATH" timeout 120 "$ROOT/video_processing/sony_day_contact_sheets.sh" \
        --stream-dir "$stream" --output-dir "$sheets" --only 20200102 \
        --tile-width 120 --columns 6 2>&1) \
        || { echo "contact-sheet idempotence run failed: $out"; return 1; }
    grep -qF 'exists, skipping (use --force)' <<<"$out" \
        || { echo "existing contact sheet was not explicitly skipped"; return 1; }
    [[ $(sha256sum <"$sheets/20200102.jpg") == "$before" ]] \
        || { echo "contact sheet changed without --force"; return 1; }
}

t_firewire_capture_contracts() {
    local d="$TMPROOT/firewire_capture" bin="$TMPROOT/firewire_capture/bin"
    local tape_root="$TMPROOT/firewire_capture/tape" pass_root="$TMPROOT/firewire_capture/pass"
    local calls="$TMPROOT/firewire_capture/dvgrab-calls"
    mkdir -p "$bin" "$tape_root" "$pass_root"
    cat >"$bin/ls" <<'STUB'
#!/usr/bin/env bash
case ${1-} in /dev/fw\*|/dev/raw1394) exit 0;; esac
exec /bin/ls "$@"
STUB
    cat >"$bin/dvgrab" <<'STUB'
#!/usr/bin/env bash
record="dvgrab"
for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
prefix=${!#}
if [[ -n ${CAPTURE_STUB_BLOCK-} ]]; then
    printf 'TRUNCATED' >"${prefix}001.dv"
    printf 'dvgrab-ready:%s\n' "$PPID" >>"$CAPTURE_READY_LOG"
    trap 'printf "dvgrab-signal:INT\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' INT
    trap 'printf "dvgrab-signal:TERM\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' TERM
    trap 'printf "dvgrab-signal:HUP\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' HUP
    while :; do sleep 0.1; done
fi
cp -- "$CAPTURE_DV_FIXTURE" "${prefix}001.dv"
printf '   30 frames timecode 00:00:01.00 date 2001.02.03 04:05:06 3.43 MiB\r'
STUB
    chmod +x "$bin/ls" "$bin/dvgrab"

    local out
    out=$(printf 'y\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" \
        PATH="$bin:$PATH" timeout 120 "$ROOT/capture/digital8/capture_tape.sh" \
        -o "$tape_root" -t hi8 'Tape 01' 'Family copy' 2>&1) \
        || { echo "capture_tape transport simulation failed: $out"; return 1; }
    grep -qF '[MODE] Analog Hi8' <<<"$out" \
        || { echo "capture_tape did not preserve the requested tape mode"; return 1; }
    grep -qF 'All 1 file(s) passed integrity check.' <<<"$out" \
        || { echo "capture_tape did not audit its captured DV"; return 1; }

    out=$(printf 'y\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" \
        PATH="$bin:$PATH" timeout 120 "$ROOT/capture/digital8/capture_passthrough.sh" \
        -o "$pass_root" -d 1 'VHS 02' 'Pass through' 2>&1) \
        || { echo "capture_passthrough transport simulation failed: $out"; return 1; }
    grep -qF 'Auto-stop after: 1' <<<"$out" \
        || { echo "passthrough capture did not retain its duration"; return 1; }
    grep -qF 'All 1 file(s) passed integrity check.' <<<"$out" \
        || { echo "passthrough capture did not audit its captured DV"; return 1; }

    [[ $(wc -l <"$calls") -eq 2 ]] \
        || { echo "dvgrab was invoked $(wc -l <"$calls") times, expected 2"; return 1; }
    local tape_call pass_call
    tape_call=$(sed -n '1p' "$calls"); pass_call=$(sed -n '2p' "$calls")
    # Value-bearing flags are matched together with their value. Searching for
    # the value alone proves nothing: the record embeds a session timestamp, so
    # a bare "0" matched nine times and "--size 999" passed while silently
    # reinstating the file split that "--size 0" exists to disable.
    local flag
    for flag in $'--format\traw' $'--size\t0'; do
        grep -qF -- "$flag" <<<"$tape_call" \
            || { echo "capture_tape lost dvgrab setting: ${flag//$'\t'/ }"; return 1; }
        grep -qF -- "$flag" <<<"$pass_call" \
            || { echo "capture_passthrough lost dvgrab setting: ${flag//$'\t'/ }"; return 1; }
    done
    # Bare switches carry no value, so token presence is the whole contract.
    for flag in $'\t--autosplit' $'\t--opendml' $'\t--showstatus'; do
        grep -qF -- "$flag" <<<"$tape_call" \
            || { echo "capture_tape omitted dvgrab switch: ${flag#$'\t'}"; return 1; }
        grep -qF -- "$flag" <<<"$pass_call" \
            || { echo "capture_passthrough omitted dvgrab switch: ${flag#$'\t'}"; return 1; }
    done
    ! grep -qF -- '--noavc' <<<"$tape_call" \
        || { echo "tape capture unexpectedly disabled camera transport control"; return 1; }
    grep -qF -- '--noavc' <<<"$pass_call" \
        || { echo "passthrough capture did not disable camera transport control"; return 1; }
    grep -qF -- $'--duration\t1' <<<"$pass_call" \
        || { echo "passthrough duration was not passed to dvgrab"; return 1; }

    local tape_dv pass_dv
    tape_dv=$(find "$tape_root" -type f -name '*.dv' -print -quit)
    pass_dv=$(find "$pass_root" -type f -name '*.dv' -print -quit)
    [[ -n $tape_dv && -n $pass_dv ]] \
        || { echo "one of the capture workflows produced no DV file"; return 1; }
    [[ -z $(find "$tape_root" "$pass_root" -type f -name '.in-progress-*.dv' -print -quit) ]] \
        || { echo "a successfully audited FireWire capture was not promoted"; return 1; }
    [[ $(frames "$tape_dv") -eq $(frames "$FIXTURES/ntsc.dv") ]] \
        || { echo "capture_tape audit accepted a frame-count change"; return 1; }
    [[ $(frames "$pass_dv") -eq $(frames "$FIXTURES/ntsc.dv") ]] \
        || { echo "capture_passthrough audit accepted a frame-count change"; return 1; }
    [[ -n $(find "$tape_root" -name '*.log' -print -quit) &&
       -n $(find "$pass_root" -name '*.log' -print -quit) ]] \
        || { echo "a capture workflow omitted its provenance log"; return 1; }

    local label root command ready signals runner capture_pid capture_pgid rc
    for label in tape passthrough; do
        root="$d/interrupted-$label"; ready="$d/$label-ready"; signals="$d/$label-signals"
        mkdir -p "$root"
        if [[ $label == tape ]]; then
            printf -v command "'%s' -o '%s' -t hi8 'Interrupted tape'" \
                "$ROOT/capture/digital8/capture_tape.sh" "$root"
        else
            printf -v command "'%s' -o '%s' -d 30 'Interrupted passthrough'" \
                "$ROOT/capture/digital8/capture_passthrough.sh" "$root"
        fi
        # A terminal starts a capture with SIGINT and SIGQUIT at their defaults,
        # but a script's background job starts with both ignored, and uutils
        # timeout passes that on, so the subshell restores them.
        ( trap - INT QUIT
          printf 'y\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" \
            CAPTURE_STUB_BLOCK=1 CAPTURE_READY_LOG="$ready" CAPTURE_SIGNAL_LOG="$signals" \
            PATH="$bin:$PATH" timeout --kill-after=2 10 script -qec "$command" /dev/null \
            >/dev/null 2>&1 ) &
        runner=$!; capture_pid=""
        for _ in {1..40}; do
            if [[ -s $ready ]]; then
                capture_pid=$(sed -n 's/^dvgrab-ready://p' "$ready" | head -1)
                break
            fi
            sleep 0.05
        done
        [[ $capture_pid =~ ^[0-9]+$ ]] \
            || { kill "$runner" 2>/dev/null || true; wait "$runner" 2>/dev/null || true; echo "$label interruption never reached dvgrab"; return 1; }
        capture_pgid=$(ps -o pgid= -p "$capture_pid" | tr -d ' ')
        [[ $capture_pgid =~ ^[0-9]+$ ]] \
            || { kill "$runner" 2>/dev/null || true; wait "$runner" 2>/dev/null || true; echo "$label capture had no foreground process group"; return 1; }
        kill -INT -- "-$capture_pgid"
        wait "$runner"; rc=$?
        (( rc != 0 )) || { echo "interrupted $label capture reported success"; return 1; }
        # timeout exits 124 when its time runs out and 137 when it had to kill.
        (( rc != 124 && rc != 137 )) \
            || { echo "interrupted $label capture ran on until timeout stopped it (exit $rc)"; return 1; }
        grep -qsx 'dvgrab-signal:INT' "$signals" \
            || { echo "the interrupt did not reach $label capture's dvgrab: $(cat -- "$signals" 2>/dev/null)"; return 1; }
        [[ -n $(find "$root" -type f -name '.in-progress-*.dv' -print -quit) ]] \
            || { echo "interrupted $label capture did not retain explicit in-progress media"; return 1; }
        [[ -z $(find "$root" -type f -name '*.dv' ! -name '.in-progress-*' -print -quit) ]] \
            || { echo "interrupted $label capture left a final-looking DV file"; return 1; }
    done
}

t_hauppauge_capture_contracts() {
    local d="$TMPROOT/hauppauge" bin="$TMPROOT/hauppauge/bin"
    local output="$TMPROOT/hauppauge/captures" calls="$TMPROOT/hauppauge/calls"
    mkdir -p "$bin" "$output"
    cat >"$bin/v4l2-ctl" <<'STUB'
#!/usr/bin/env bash
record="v4l2-ctl"; for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
case " $* " in
  *' --list-devices '*) printf 'Hauppauge USB-Live2:\n\t/dev/video9\n' ;;
  *' --list-ctrls '*)
    printf 'brightness 0x1 (int) : min=0 max=255 step=1 default=129 value=129\n'
    printf 'contrast 0x2 (int) : min=0 max=95 step=1 default=35 value=35\n'
    printf 'saturation 0x3 (int) : min=0 max=100 step=1 default=40 value=40\n'
    printf 'hue 0x4 (int) : min=-2000 max=2000 step=1 default=0 value=0\n'
    printf 'gamma 0x5 (int) : min=100 max=300 step=1 default=140 value=140\n'
    printf 'sharpness 0x6 (int) : min=0 max=70 step=1 default=5 value=5\n' ;;
  *' --get-ctrl=brightness '*) printf 'brightness: 140\n' ;;
  *' --get-ctrl=contrast '*) printf 'contrast: 35\n' ;;
  *' --get-ctrl=saturation '*) printf 'saturation: 40\n' ;;
  *' --get-ctrl=hue '*) printf 'hue: 0\n' ;;
  *' --get-ctrl=gamma '*) printf 'gamma: 140\n' ;;
  *' --get-ctrl=sharpness '*) printf 'sharpness: 5\n' ;;
esac
STUB
    cat >"$bin/arecord" <<'STUB'
#!/usr/bin/env bash
record="arecord"; for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
printf 'card 3: Cx231xx [Hauppauge USB-Live2], device 0: USB Audio\n'
STUB
    cat >"$bin/ffmpeg" <<'STUB'
#!/usr/bin/env bash
record="ffmpeg"; for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
for arg in "$@"; do
    case $arg in
      *'|[f=nut]pipe:1') output=${arg%%|*}; cp -- "$CAPTURE_MEDIA_FIXTURE" "$output" ;;
    esac
done
if [[ -n ${CAPTURE_STUB_BLOCK-} ]]; then
    printf 'ffmpeg-ready:%s\n' "$PPID" >>"$CAPTURE_READY_LOG"
    trap 'printf "ffmpeg-signal:INT\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' INT
    trap 'printf "ffmpeg-signal:TERM\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' TERM
    trap 'printf "ffmpeg-signal:HUP\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' HUP
    while :; do sleep 0.1; done
fi
[[ -z ${CAPTURE_STUB_FAIL-} ]] || exit 1
STUB
    cat >"$bin/ffplay" <<'STUB'
#!/usr/bin/env bash
record="ffplay"; for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
if [[ -n ${CAPTURE_STUB_BLOCK-} ]]; then
    printf 'ffplay-ready:%s\n' "$PPID" >>"$CAPTURE_READY_LOG"
    trap 'printf "ffplay-signal:INT\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' INT
    trap 'printf "ffplay-signal:TERM\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' TERM
    trap 'printf "ffplay-signal:HUP\n" >>"$CAPTURE_SIGNAL_LOG"; exit 130' HUP
    while :; do sleep 0.1; done
fi
STUB
    cat >"$bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
record="ffprobe"; for arg in "$@"; do printf -v record '%s\t%s' "$record" "$arg"; done
printf '%s\n' "$record" >>"$CAPTURE_STUB_LOG"
[[ -z ${CAPTURE_STUB_FAIL-} ]] || exit 1
case " $* " in
  *' -select_streams v:0 '*) printf 'ffv1\n' ;;
  *' -select_streams a:0 '*) printf 'pcm_s16le\n' ;;
esac
STUB
    chmod +x "$bin/"*

    local command out
    printf -v command "'%s' --svideo --brightness 140 --output-dir '%s' 'VHS 01' 'Test tape'" \
        "$ROOT/capture/Hauppauge610/capture-hauppauge.sh" "$output"
    out=$(printf '1\n\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_MEDIA_FIXTURE="$FIXTURES/progressive.mkv" \
        PATH="$bin:$PATH" timeout 60 script -qec "$command" /dev/null 2>&1) \
        || { echo "Hauppauge capture simulation failed: $out"; return 1; }
    grep -qF 'CAPTURE FINISHED SUCCESSFULLY' <<<"$out" \
        || { echo "Hauppauge capture did not validate its result"; return 1; }
    grep -qF 'Brightness: 140' <<<"$out" \
        || { echo "Hauppauge capture did not record control readback"; return 1; }
    local capture_file
    capture_file=$(find "$output" -type f -name '*_svideo_b140.mkv' -print -quit)
    [[ -s $capture_file ]] \
        || { echo "Hauppauge capture filename omitted input or non-default readback"; return 1; }
    [[ -z $(find "$output" -type f \( -name '*.incomplete.mkv' -o -name '*.in-progress.mkv' \) -print -quit) ]] \
        || { echo "successfully validated Hauppauge capture retained a staging name"; return 1; }

    local capture_ffmpeg capture_ffplay
    capture_ffmpeg=$(grep '^ffmpeg' "$calls" | tail -1)
    capture_ffplay=$(grep '^ffplay' "$calls" | tail -1)
    for pair in $'-f\tv4l2' $'-video_size\t720x480' $'-i\t/dev/video9' \
                $'-f\talsa' $'-i\thw:3,0' $'-t\t1' $'-c:v\tffv1' \
                $'-pix_fmt\tyuv422p' $'-c:a\tpcm_s16le' $'-f\ttee' \
                $'-map\t0:v' $'-map\t1:a'; do
        grep -qF -- "$pair" <<<"$capture_ffmpeg" \
            || { echo "Hauppauge capture lost ffmpeg setting: ${pair//$'\t'/ }"; return 1; }
    done
    grep -qF -- $'-window_title\tRECORDING MONITOR' <<<"$capture_ffplay" \
        || { echo "capture monitor title was not passed to ffplay"; return 1; }
    # The physical input must be switched, not merely named. A capture that
    # selected input 0 while labelling the file "svideo" produced a
    # correctly-named recording of the wrong source -- undetectable from the
    # artifact, and unrecoverable for a tape that cannot be recaptured.
    grep -qF -- $'v4l2-ctl\t-d\t/dev/video9\t-i\t1' "$calls" \
        || { echo "capture did not select S-Video input 1 on the discovered device"; return 1; }
    grep -qF -- $'--set-ctrl=brightness=140' "$calls" \
        || { echo "requested brightness was not applied to the device"; return 1; }
    grep -qF -- $'--get-ctrl=brightness' "$calls" \
        || { echo "applied brightness was not read back"; return 1; }

    local before_ffmpeg before_ffplay
    before_ffmpeg=$(grep -c '^ffmpeg' "$calls")
    before_ffplay=$(grep -c '^ffplay' "$calls")
    out=$(CAPTURE_STUB_LOG="$calls" CAPTURE_MEDIA_FIXTURE="$FIXTURES/progressive.mkv" \
        PATH="$bin:$PATH" timeout 60 "$ROOT/capture/Hauppauge610/monitor-hauppauge.sh" \
        --composite 2>&1) \
        || { echo "Hauppauge monitor simulation failed: $out"; return 1; }
    [[ $(grep -c '^ffmpeg' "$calls") -eq $((before_ffmpeg + 1)) &&
       $(grep -c '^ffplay' "$calls") -eq $((before_ffplay + 1)) ]] \
        || { echo "monitor did not launch exactly one ffmpeg and one ffplay"; return 1; }
    local monitor_ffmpeg monitor_ffplay
    monitor_ffmpeg=$(grep '^ffmpeg' "$calls" | tail -1)
    monitor_ffplay=$(grep '^ffplay' "$calls" | tail -1)
    for pair in $'-f\tv4l2' $'-i\t/dev/video9' $'-f\talsa' $'-i\thw:3,0' \
                $'-c:v\tcopy' $'-c:a\tcopy' $'-f\tnut'; do
        grep -qF -- "$pair" <<<"$monitor_ffmpeg" \
            || { echo "Hauppauge monitor lost ffmpeg setting: ${pair//$'\t'/ }"; return 1; }
    done
    grep -qF -- $'v4l2-ctl\t-d\t/dev/video9\t-i\t0' "$calls" \
        || { echo "monitor did not select composite input 0"; return 1; }
    grep -qF -- $'ffplay\t-i\t-' <<<"$monitor_ffplay" \
        || { echo "monitor did not connect ffplay to the ffmpeg pipe"; return 1; }

    # An unreadable writer failure may leave useful bytes, but never under the
    # normal archival name. It must be preserved with an explicit incomplete
    # suffix, and the in-progress staging name must be gone.
    local failed="$d/failed" failed_command
    mkdir -p "$failed"
    printf -v failed_command "'%s' --svideo --output-dir '%s' 'Failed tape'" \
        "$ROOT/capture/Hauppauge610/capture-hauppauge.sh" "$failed"
    out=$(printf '1\n\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_MEDIA_FIXTURE="$FIXTURES/progressive.mkv" \
        CAPTURE_STUB_FAIL=1 PATH="$bin:$PATH" timeout 60 script -qec "$failed_command" /dev/null 2>&1); local rc=$?
    (( rc != 0 )) || { echo "failed Hauppauge writer was reported as success"; return 1; }
    [[ -n $(find "$failed" -type f -name '*.incomplete.mkv' -print -quit) ]] \
        || { echo "failed Hauppauge bytes were not labelled incomplete"; return 1; }
    [[ -z $(find "$failed" -type f -name '*.in-progress.mkv' -print -quit) ]] \
        || { echo "failed Hauppauge staging file was not cleaned up"; return 1; }
    [[ -z $(find "$failed" -type f -name '*.mkv' ! -name '*.incomplete.mkv' -print -quit) ]] \
        || { echo "failed Hauppauge capture left a final-looking MKV"; return 1; }

    # Send SIGINT through a pseudo-terminal to the live two-process pipeline.
    # Both children must observe a signal, and cleanup must apply the same
    # incomplete-name contract as an ordinary writer failure.
    local interrupted="$d/interrupted" ready="$d/ready" signals="$d/signals" interrupt_command
    mkdir -p "$interrupted"
    printf -v interrupt_command "'%s' --svideo --output-dir '%s' 'Interrupted tape'" \
        "$ROOT/capture/Hauppauge610/capture-hauppauge.sh" "$interrupted"
    # A terminal starts a capture with SIGINT and SIGQUIT at their defaults,
    # but a script's background job starts with both ignored, and uutils
    # timeout passes that on, so the subshell restores them.
    ( trap - INT QUIT
      printf '1\n\n' | CAPTURE_STUB_LOG="$calls" CAPTURE_MEDIA_FIXTURE="$FIXTURES/progressive.mkv" \
        CAPTURE_STUB_BLOCK=1 CAPTURE_READY_LOG="$ready" CAPTURE_SIGNAL_LOG="$signals" \
        PATH="$bin:$PATH" timeout --kill-after=2 10 \
        script -qec "$interrupt_command" /dev/null >/dev/null 2>&1 ) &
    local runner=$! capture_pid="" capture_pgid=""
    for _ in {1..40}; do
        if [[ -f $ready && $(wc -l <"$ready") -ge 2 ]]; then
            capture_pid=$(sed -n 's/^ffmpeg-ready://p' "$ready" | head -1)
            break
        fi
        sleep 0.05
    done
    [[ $capture_pid =~ ^[0-9]+$ ]] \
        || { kill "$runner" 2>/dev/null || true; wait "$runner" 2>/dev/null || true; echo "could not identify the running capture shell"; return 1; }
    capture_pgid=$(ps -o pgid= -p "$capture_pid" | tr -d ' ')
    [[ $capture_pgid =~ ^[0-9]+$ ]] \
        || { kill "$runner" 2>/dev/null || true; wait "$runner" 2>/dev/null || true; echo "could not identify the capture foreground process group"; return 1; }
    # Ctrl+C from a real terminal targets the foreground process group, not
    # only the wrapper shell. Reproduce that exact signal topology.
    kill -INT -- "-$capture_pgid"
    wait "$runner"; rc=$?
    (( rc != 0 )) || { echo "interrupted Hauppauge capture reported success"; return 1; }
    # timeout exits 124 when its time runs out and 137 when it had to kill.
    (( rc != 124 && rc != 137 )) \
        || { echo "interrupted Hauppauge capture ran on until timeout stopped it (exit $rc)"; return 1; }
    grep -qF 'ffmpeg-ready' "$ready" && grep -qF 'ffplay-ready' "$ready" \
        || { echo "interruption occurred before both capture children launched"; return 1; }
    grep -qsx 'ffmpeg-signal:INT' "$signals" && grep -qsx 'ffplay-signal:INT' "$signals" \
        || { echo "the interrupt did not reach both capture children: $(cat -- "$signals" 2>/dev/null)"; return 1; }
    [[ -n $(find "$interrupted" -type f -name '*.incomplete.mkv' -print -quit) ]] \
        || { echo "interrupted Hauppauge bytes were not labelled incomplete: $(find "$interrupted" -type f -printf '%P ')"; return 1; }
    [[ -z $(find "$interrupted" -type f -name '*.mkv' ! -name '*.incomplete.mkv' -print -quit) ]] \
        || { echo "interrupted Hauppauge capture left a final-looking MKV"; return 1; }
}

# ---------------------------------------------------------------- GOP editing
# dvd_trim works on GOP boundaries, so it needs a source with several GOPs; on
# a single-GOP file it correctly refuses because the request resolves to the
# file's existing bounds.
#
# This does NOT assert "no re-encoding": the tool documents that --start is
# stream-copy and GOP-rounded while --end is frame-exact and re-encodes the
# short final span. Asserting the codec is still MPEG-2 would prove nothing,
# since a re-encode also produces MPEG-2. What is guaranteed, and checked here,
# is that the start lands on a keyframe and that GOP rounding retains at least
# the requested span rather than cutting inside it.
t_dvd_trim_multi_gop() {
    local d; d=$(workdir dvd_trim interlaced_long.mpg)
    local before; before=$(frames "$d/interlaced_long.mpg")
    ( cd "$d" && timeout 300 "$ROOT/dvd_preservation/dvd_trim.sh" \
        --start 1.0 --end 3.0 --no-save-trimmed --skip-decode-check \
        interlaced_long.mpg >/dev/null 2>&1 ) || { echo "dvd_trim failed"; return 1; }
    local out="$d/interlaced_long_trimmed.mpg"
    [[ -f $out ]] || { echo "no trimmed output"; return 1; }
    local after; after=$(frames "$out")
    (( after > 0 && after < before )) || { echo "frames $before -> $after"; return 1; }
    [[ $(vcodec "$out") == mpeg2video ]] || { echo "output is not MPEG-2"; return 1; }
    local first
    # csv output concatenates side-data onto the value (e.g. "1AVPanScan"),
    # so ask for the bare field instead.
    first=$(ffprobe -v error -select_streams v:0 -show_frames -read_intervals '%+#1' \
        -show_entries frame=key_frame -of default=nw=1:nk=1 "$out" 2>/dev/null | head -1)
    [[ $first == 1 ]] || { echo "trim did not start on a keyframe (key_frame=$first)"; return 1; }
    local dur
    dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out" 2>/dev/null)
    awk -v d="$dur" 'BEGIN { exit !(d >= 2.0) }' \
        || { echo "duration $dur is shorter than the requested 2.0s span"; return 1; }
}

# Start/end boundary modes have different implementations inside dvd_trim:
# start is GOP-rounded, end is frame-exact, and invalid ranges must be rejected
# before the normalization pass creates any work. Exercise those contracts as
# one matrix so additions cannot leave one mode silently untested.
t_dvd_trim_boundary_matrix() {
    local root="$TMPROOT/dvd_trim_matrix"; mkdir -p "$root"
    local source_sum; source_sum=$(sha256sum <"$FIXTURES/interlaced_long.mpg")
    local failures=()

    trim_case() { # trim_case <name> <arguments...>
        local name=$1; shift
        local d="$root/$name"; mkdir -p "$d"
        cp -- "$FIXTURES/interlaced_long.mpg" "$d/source.mpg"
        ( cd "$d" && timeout 300 "$ROOT/dvd_preservation/dvd_trim.sh" \
            "$@" --no-save-trimmed --skip-decode-check source.mpg ) \
            >/dev/null 2>&1 || return 1
        [[ -s $d/source_trimmed.mpg ]] || return 1
        [[ -s $d/source_trimmed.annotations/trim_record.json ]] || return 1
        [[ $(sha256sum <"$d/source.mpg") == "$source_sum" ]] || return 1
    }
    record_field() { # record_field <case> <json-key>
        python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' \
            "$root/$1/source_trimmed.annotations/trim_record.json" "$2"
    }

    # A request exactly on a GOP boundary must retain that boundary. A request
    # between GOPs rounds back to the containing GOP by default.
    trim_case on_gop --start 1.033867 \
        || failures+=("start exactly on a GOP failed")
    trim_case between_gops --start 1.2 \
        || failures+=("start between GOPs failed")
    local on_start between_start
    on_start=$(record_field on_gop actual_start_secs 2>/dev/null || true)
    between_start=$(record_field between_gops actual_start_secs 2>/dev/null || true)
    [[ $on_start == 1.033867 ]] \
        || failures+=("on-GOP start became ${on_start:-missing}, expected 1.033867")
    [[ $between_start == "$on_start" ]] \
        || failures+=("between-GOP start rounded to ${between_start:-missing}, expected containing GOP $on_start")

    # The explicit neighbouring-GOP policies must move one boundary in the
    # promised direction rather than behaving like aliases for the default.
    trim_case policy_default --start 1.7 \
        || failures+=("default GOP-policy start failed")
    trim_case previous_gop --start 1.7 --start-previous-gop \
        || failures+=("previous-GOP start failed")
    trim_case next_gop --start 1.7 --start-next-gop \
        || failures+=("next-GOP start failed")
    local policy_start previous_start next_start
    policy_start=$(record_field policy_default actual_start_secs 2>/dev/null || true)
    previous_start=$(record_field previous_gop actual_start_secs 2>/dev/null || true)
    next_start=$(record_field next_gop actual_start_secs 2>/dev/null || true)
    awk -v p="$previous_start" -v c="$policy_start" -v n="$next_start" \
        'BEGIN {exit !(p<c && c<n)}' \
        || failures+=("GOP policies are not ordered previous < containing < next: $previous_start, $policy_start, $next_start")

    # End-only is a distinct frame-exact path. Its record must contain no
    # requested start and must preserve the requested final-frame timestamp.
    trim_case end_only --end 3.0 || failures+=("end-only trim failed")
    [[ $(record_field end_only requested_start_secs 2>/dev/null || true) == None ]] \
        || failures+=("end-only trim unexpectedly recorded a requested start")
    [[ $(record_field end_only actual_end_secs 2>/dev/null || true) == 3.0 ]] \
        || failures+=("end-only trim did not land on 3.0s")

    # MPEG-PS normally starts at a non-zero PTS. A raw frame PTS near EOF can
    # therefore be greater than the zero-based (packet_count-1)/fps position;
    # this is the coordinate system extract_mpg_boundary_frames.sh reports.
    # The preflight must include the stream start rather than reject that valid
    # boundary as past EOF. This fixture starts at about 0.53s, so 5.2s covers
    # the regression while remaining comfortably within its raw PTS range.
    trim_case nonzero_pts_near_eof --end 5.2 \
        || failures+=("valid raw PTS near EOF was rejected for a non-zero-start MPG")
    [[ $(record_field nonzero_pts_near_eof actual_end_secs 2>/dev/null || true) == 5.2 ]] \
        || failures+=("non-zero-start raw-PTS end did not land on 5.2s")

    trim_case start_zero --start 0 --end 3.0 \
        || failures+=("--start 0 was not accepted as beginning-of-stream alias")
    [[ $(record_field start_zero requested_start_secs 2>/dev/null || true) == 0.533367 ]] \
        || failures+=("--start 0 was not normalized to the first real raw PTS")

    # These ranges must fail during the packet-count preflight. In addition to
    # a non-zero status, assert that no public output, annotation, staging
    # directory, or input mutation exists -- otherwise "fail fast" is false.
    local name args d out rc
    while IFS='|' read -r name args; do
        d="$root/reject_$name"; mkdir -p "$d"
        cp -- "$FIXTURES/interlaced_long.mpg" "$d/source.mpg"
        out=$(cd "$d" && timeout 60 "$ROOT/dvd_preservation/dvd_trim.sh" \
            $args --no-save-trimmed --skip-decode-check source.mpg </dev/null 2>&1)
        rc=$?
        (( rc != 0 )) || failures+=("$name boundary was accepted")
        grep -q 'No trim work was started' <<<"$out" \
            || failures+=("$name boundary did not report a preflight rejection")
        [[ ! -e $d/source_trimmed.mpg && ! -e $d/source_trimmed.annotations ]] \
            || failures+=("$name boundary left a public output or annotation")
        [[ -z $(find "$d" -maxdepth 1 -type d -name '.dvd_trim_work.*' -print -quit) ]] \
            || failures+=("$name boundary created a staging directory")
        [[ $(sha256sum <"$d/source.mpg") == "$source_sum" ]] \
            || failures+=("$name boundary modified the input")
    done <<'CASES'
zero_length|--start 2.0 --end 2.0
reversed|--start 3.0 --end 2.0
start_past_eof|--start 9.0
end_past_eof|--end 9.0
negative_start|--start -1.0
CASES

    # A start and end that round to one GOP, or an end in the GOP before a
    # --start-next-gop start, leave no whole GOP to stream-copy. That is only
    # known once the keyframes are scanned, so it is refused there, still
    # leaving no output, no work folder and the input unchanged.
    while IFS='|' read -r name args; do
        d="$root/reject_$name"; mkdir -p "$d"
        cp -- "$FIXTURES/interlaced_long.mpg" "$d/source.mpg"
        out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_trim.sh" \
            $args --no-save-trimmed --skip-decode-check source.mpg </dev/null 2>&1)
        rc=$?
        (( rc != 0 )) || failures+=("$name range was accepted")
        grep -q 'does not come after the start GOP' <<<"$out" \
            || failures+=("$name range was not refused for its GOPs: $(tail -n 3 <<<"$out")")
        [[ ! -e $d/source_trimmed.mpg && ! -e $d/source_trimmed.annotations ]] \
            || failures+=("$name range left a public output or annotation")
        [[ -z $(find "$d" -maxdepth 1 -type d -name '.dvd_trim_work.*' -print -quit) ]] \
            || failures+=("$name range left its work folder")
        [[ $(sha256sum <"$d/source.mpg") == "$source_sum" ]] \
            || failures+=("$name range modified the input")
    done <<'CASES'
same_gop|--start 1.1 --end 1.3
end_before_next_gop|--start 1.1 --start-next-gop --end 1.5
CASES

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

t_extract_mpg_chapter_range() {
    local d; d=$(workdir extract_mpg_chapter interlaced_long.mpg)
    local source="$d/interlaced_long.mpg"
    local annotations="$d/interlaced_long.annotations"
    local output="$d/middle.mpg"
    local source_sum; source_sum=$(sha256sum <"$source")
    mkdir -p "$annotations"
    python3 - "$annotations/chapters_raw.tsv" <<'PY'
import sys
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    handle.write("dv_secs\ttc\ttitle\n")
    handle.write("0.000000\t00:00:00.000\tOpening\n")
    handle.write("1.000000\t00:00:01.000\tMiddle\n")
    handle.write("3.000000\t00:00:03.000\tFinale\n")
PY
    printf '{"review_status":"UNREVIEWED"}\n' >"$annotations/chapter_seed_record.json"
    local seed_warning
    seed_warning=$("$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Middle --to Middle --dry-run "$source" 2>&1 >/dev/null) \
        || { echo "MPG chapter dry run failed"; return 1; }
    [[ "$seed_warning" == *"marked UNREVIEWED"* ]] \
        || { echo "unreviewed MPG seed did not produce a warning"; return 1; }

    # Marks are player time, counted from the container start (mpv's zero),
    # not from the video stream, whose first frame is 10 ms later in this
    # fixture and 2-10 frames later in a DVD recorder's file. The raw PTS
    # handed to dvd_trim must be container start + mark.
    local middle_plan format_start
    middle_plan=$("$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Middle --to Middle --dry-run "$source" 2>&1) \
        || { echo "MPG chapter plan failed"; return 1; }
    format_start=$(ffprobe -v error -show_entries format=start_time -of csv=p=0 "$source")
    [[ "$middle_plan" == *"Raw PTS:      $(awk -v s="$format_start" 'BEGIN { printf "%.6f", s + 1.0 }')s"* ]] \
        || { echo "mark at 1.000 was not translated from the container start ${format_start}s: $middle_plan"; return 1; }

    # A player-relative first chapter is the first decodable video frame. It
    # must not be translated to a container start PTS that can precede that
    # frame (a normal MPEG-PS condition) and then rejected by dvd_trim. Exercise
    # the real extraction too: later marks must retain their player-relative
    # spacing and actual_start_secs must remain zero after rebasing.
    local opening_plan
    opening_plan=$("$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Opening --to Opening --dry-run "$source" 2>&1) \
        || { echo "zero-start MPG chapter dry run failed"; return 1; }
    [[ "$opening_plan" == *"Raw PTS:      0.000000s"* ]] \
        || { echo "zero-start chapter did not preserve the beginning alias"; return 1; }
    "$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Opening --to Middle --skip-decode-check -o "$d/opening.mpg" "$source" \
        >/dev/null 2>&1 || { echo "zero-start MPG chapter extraction failed"; return 1; }
    python3 - "$d/opening.annotations" <<'PY' || return 1
import json, sys
from pathlib import Path

annotations = Path(sys.argv[1])
record = json.loads((annotations / "extract_record.json").read_text(encoding="utf-8"))
if abs(record["actual_start_secs"]) > 0.000001:
    raise SystemExit(f"zero-start actual_start_secs is {record['actual_start_secs']}, not zero")
if record.get("chapter_time_origin") != "format_start_time":
    raise SystemExit("zero-start extraction did not record its time origin")
rows = (annotations / "chapters_raw.tsv").read_text(encoding="utf-8").splitlines()
middle = float(rows[2].split("\t", 1)[0])
if abs(middle - 1.0) > 0.000001:
    raise SystemExit(f"second chapter was rebased to {middle}, not 1.0")
PY

    "$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Middle --to Middle --skip-decode-check -o "$output" "$source" \
        >/dev/null 2>&1 || { echo "MPG chapter extraction failed"; return 1; }
    [[ -s "$output" ]] || { echo "MPG chapter output is missing"; return 1; }
    ffmpeg -v error -xerror -i "$output" -map 0:v:0 -map 0:a:0 -f null - \
        >/dev/null 2>&1 || { echo "MPG chapter output does not decode"; return 1; }
    [[ $(sha256sum <"$source") == "$source_sum" ]] \
        || { echo "MPG chapter extraction modified its source"; return 1; }
    [[ $(sed -n '2p' "$d/middle.annotations/chapters_raw.tsv" | cut -f3) == Middle ]] \
        || { echo "rebased MPG sidecar lost the selected chapter"; return 1; }
    python3 - "$d/middle.annotations/extract_record.json" <<'PY' || return 1
import json, sys
r=json.load(open(sys.argv[1], encoding="utf-8"))
if r["requested_start_secs"] != 1.0 or abs(r["selected_last_frame_secs"] - 2.966633) > 0.000001:
    raise SystemExit("reviewed start or derived inclusive end was not preserved in the record")
if r.get("chapter_time_origin") != "format_start_time":
    raise SystemExit("MPG extraction did not record its time origin")
if r["range_end_exclusive_secs"] != 3.0:
    raise SystemExit("exclusive next-chapter boundary was not preserved")
if r["first_chapter_number"] != 2 or r["chapter_titles"] != ["Middle"]:
    raise SystemExit("wrong chapter was extracted")
if not r["frame_exact_end"]:
    raise SystemExit("MPG chapter end was not frame-exact")
PY

    printf 'preserve me\n' >"$d/middle.annotations/reviewed-note.txt"
    "$ROOT/dvd_preservation/extract_mpg_chapter_range.sh" \
        --from Middle --to Middle --skip-decode-check --force -o "$output" "$source" \
        >/dev/null 2>&1 || { echo "forced MPG chapter replacement failed"; return 1; }
    [[ -f "$d/middle.annotations/reviewed-note.txt" ]] \
        || { echo "--force removed an unrelated reviewed sidecar"; return 1; }
}

# ---------------------------------------------------------------- remuxing
# lossless_remux must move streams into MP4 without touching them.
t_lossless_remux_preserves_streams() {
    local d; d=$(workdir remux progressive.mkv)
    local before; before=$(frames "$d/progressive.mkv")
    ( cd "$d" && timeout 120 "$ROOT/lossless_remux.sh" progressive.mkv >/dev/null 2>&1 ) \
        || { echo "lossless_remux failed"; return 1; }
    local out="$d/progressive.mp4"
    [[ -f $out ]] || { echo "no MP4 produced"; return 1; }
    [[ $(vcodec "$out") == h264 ]] || { echo "video codec changed"; return 1; }
    [[ $(frames "$out") == "$before" ]] || { echo "frame count changed"; return 1; }
    timeout 120 "$ROOT/compare/compare_encoded_streams.sh" "$d/progressive.mkv" "$out" \
        >/dev/null 2>&1 || { echo "packet payloads changed: not a lossless remux"; return 1; }
}

# MKVs whose H.264 header disagrees with the display size the container sets
# after encoding. In seen.mkv the header carries no ratio and ffprobe reads the
# display size (SAR 4:3); in hidden.mkv the header carries none and only
# mkvmerge reads the display size (284x240, 71:80). A stream copy into MP4
# gives the first a container tag alone, which Firefox ignores, and the second
# nothing at all. In square.mkv the container says square (ffprobe reads 1:1)
# but the header says 8:9, so a copy would show square in Chrome and 8:9 in
# Firefox.
untagged_header_mkvs() {  # untagged_header_mkvs <dir>
    local d=$1
    ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=1' \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
        -vf setsar=0 -c:v libx264 -preset ultrafast -c:a aac "$d/untagged.mp4" || return 1
    ffmpeg -nostdin -v error -i "$d/untagged.mp4" -map 0 -c copy -aspect 16:9 "$d/seen.mkv" || return 1
    ffmpeg -nostdin -v error -i "$d/untagged.mp4" -map 0 -c copy "$d/hidden.mkv" || return 1
    mkvpropedit -q "$d/hidden.mkv" --edit track:v1 \
        --set display-width=284 --set display-height=240 || return 1
    ffmpeg -nostdin -v error -i "$d/untagged.mp4" -map 0 -c copy -aspect 4:3 \
        -bsf:v h264_metadata=sample_aspect_ratio=8/9 "$d/square.mkv" || return 1
    [[ $(h264_sar "$d/untagged.mp4") == unset && $(sar "$d/seen.mkv") == 4:3 \
        && $(sar "$d/hidden.mkv") =~ ^(N/A|1:1)?$ \
        && $(sar "$d/square.mkv") == 1:1 && $(h264_sar "$d/square.mkv") == 8:9 ]] || {
        echo "fixture: header $(h264_sar "$d/untagged.mp4"), seen $(sar "$d/seen.mkv"), hidden $(sar "$d/hidden.mkv")," \
            "square $(sar "$d/square.mkv") with header $(h264_sar "$d/square.mkv")"
        return 1
    }
}

# True when an MP4's pixel-aspect box and its stored H.264 header both give the
# ratio. No box means square pixels, so it counts as 1:1.
aspect_is() {  # aspect_is <mp4> <N:D>
    local box; box=$(mp4_pasp "$1")
    [[ $box == unset && $2 == 1:1 ]] && box=1:1
    [[ $box == "$2" && $(h264_sar "$1") == "$2" ]]
}

# lossless_remux must carry the MKV's pixel aspect into the MP4 in both places
# browsers read, leave the packets as they were, and leave no partial behind.
t_lossless_remux_pixel_aspect() {
    local d; d=$(workdir remux_aspect)
    untagged_header_mkvs "$d" || { echo "could not build the fixtures"; return 1; }
    local name expected out
    for name in seen:4:3 hidden:71:80 square:1:1; do
        expected=${name#*:}; name=${name%%:*}
        out=$( cd "$d" && timeout 120 "$ROOT/lossless_remux.sh" "$name.mkv" 2>&1 ) \
            || { echo "$name: lossless_remux failed: $out"; return 1; }
        aspect_is "$d/$name.mp4" "$expected" \
            || { echo "$name: box $(mp4_pasp "$d/$name.mp4"), header $(h264_sar "$d/$name.mp4"), expected $expected"; return 1; }
        timeout 120 "$ROOT/compare/compare_encoded_streams.sh" "$d/$name.mkv" "$d/$name.mp4" \
            >/dev/null 2>&1 || { echo "$name: packet payloads changed"; return 1; }
        [[ ! -e $d/$name.partial.mp4 ]] || { echo "$name: the partial MP4 was left behind"; return 1; }
    done
}

# convert_chaptered_container's MKV->MP4 direction must do the same, and keep
# the chapters.
t_convert_chaptered_container_pixel_aspect() {
    local d; d=$(workdir chaptered_aspect)
    untagged_header_mkvs "$d" || { echo "could not build the fixtures"; return 1; }
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Cake\n' \
        >"$d/chapters.txt"
    local name expected out
    for name in seen:4:3 hidden:71:80 square:1:1; do
        expected=${name#*:}; name=${name%%:*}
        mkvpropedit -q "$d/$name.mkv" --chapters "$d/chapters.txt" \
            || { echo "$name: could not add chapters"; return 1; }
        out=$( cd "$d" && timeout 120 "$ROOT/dvd_preservation/convert_chaptered_container.sh" \
            --force "$name.mkv" </dev/null 2>&1 ) || { echo "$name: conversion failed: $out"; return 1; }
        aspect_is "$d/$name.mp4" "$expected" \
            || { echo "$name: box $(mp4_pasp "$d/$name.mp4"), header $(h264_sar "$d/$name.mp4"), expected $expected"; return 1; }
        [[ $(chapter_rows "$d/$name.mp4" | cut -d'|' -f2 | tr '\n' ' ') == 'Opening Cake ' ]] \
            || { echo "$name: chapters are $(chapter_rows "$d/$name.mp4" | tr '\n' ' ')"; return 1; }
        timeout 120 "$ROOT/compare/compare_encoded_streams.sh" "$d/$name.mkv" "$d/$name.mp4" \
            >/dev/null 2>&1 || { echo "$name: packet payloads changed"; return 1; }
        [[ -z $(find "$d" -maxdepth 1 -name '.convert_chaptered_container_*') ]] \
            || { echo "$name: a temporary MP4 was left behind"; return 1; }
    done
}

# ---------------------------------------------------------------- encoding
# The video stream must survive untouched while only audio is converted.
t_convert_aac_preserves_video() {
    local d; d=$(workdir aac progressive.mp4)
    # The fixture is already stereo AAC, so converting it would also pass with
    # the audio simply copied. Give the tool non-AAC audio instead.
    ffmpeg -hide_banner -loglevel error -y -i "$d/progressive.mp4" \
        -c:v copy -c:a mp2 -b:a 128k -ac 2 "$d/source.mp4" 2>/dev/null \
        || { echo "could not build a non-AAC source"; return 1; }
    [[ $(astream "$d/source.mp4") == aac,2 ]] && { echo "source is still AAC"; return 1; }
    local before; before=$(frames "$d/source.mp4")
    ( cd "$d" && timeout 120 "$ROOT/video_processing/convert_aac.sh" source.mp4 >/dev/null 2>&1 ) \
        || { echo "convert_aac failed"; return 1; }
    local out="$d/source_aac.mp4"
    [[ -f $out ]] || { echo "no output produced"; return 1; }
    [[ $(vcodec "$out") == h264 ]] || { echo "video codec changed"; return 1; }
    [[ $(frames "$out") == "$before" ]] || { echo "frame count changed"; return 1; }
    [[ $(astream "$out") == aac,2 ]] || { echo "audio is $(astream "$out"), expected aac,2"; return 1; }

    # Channel layout is preserved, not downmixed. A stereo fixture cannot show
    # the difference -- preservation and a forced -ac 2 look identical on it --
    # so the contract is pinned with 5.1 AC-3, the codec this tool exists to
    # replace. ffprobe reports the resulting layout as "unknown" because the
    # native AAC encoder does not label it in MP4; the channel count is the
    # thing under test.
    ffmpeg -hide_banner -loglevel error -y -i "$d/progressive.mp4" \
        -c:v copy -c:a ac3 -ac 6 -b:a 384k "$d/surround.mp4" 2>/dev/null \
        || { echo "could not build a 5.1 source"; return 1; }
    [[ $(astream "$d/surround.mp4") == ac3,6 ]] \
        || { echo "the 5.1 source is $(astream "$d/surround.mp4"), expected ac3,6"; return 1; }
    ( cd "$d" && timeout 120 "$ROOT/video_processing/convert_aac.sh" surround.mp4 >/dev/null 2>&1 ) \
        || { echo "convert_aac failed on a 5.1 source"; return 1; }
    [[ $(astream "$d/surround_aac.mp4") == aac,6 ]] \
        || { echo "5.1 was not preserved: $(astream "$d/surround_aac.mp4")"; return 1; }
}

t_distribution_copy_is_compatible() {
    local d; d=$(workdir dist interlaced.mpg)
    local src="$d/interlaced.mpg" out="$d/dist.mp4"
    [[ $(vcodec "$src") == mpeg2video ]] \
        || { echo "source is not MPEG-2, so H.264 output would prove nothing"; return 1; }

    local src_frames src_sar src_dar src_audio rc msg
    src_frames=$(frames "$src"); src_sar=$(sar "$src"); src_dar=$(dar "$src")

    # The MPEG-PS fixture's audio starts 10 ms before its first frame (MP2
    # encoder delay; a DVD recorder's lead is 2-10 frames). Output audio
    # starts at the first frame, and a bitstream copy cannot be cut there,
    # so the copy is refused with the remedy, before any output exists.
    msg=$( cd "$d" && echo y | timeout 300 "$ROOT/video_processing/encode_distribution_copy.sh" \
        interlaced.mpg dist.mp4 2>&1 ); rc=$?
    (( rc != 0 )) || { echo "bitstream copy of leading audio was accepted"; return 1; }
    grep -q 'Source audio starts 0.01[0-9]*s before the first video frame' <<<"$msg" \
        || { echo "copy refusal not explained: $msg"; return 1; }
    grep -q 'Pass --aac' <<<"$msg" || { echo "copy refusal lacks the remedy: $msg"; return 1; }
    [[ ! -e $out ]] || { echo "refusal left an output"; return 1; }

    ( cd "$d" && echo y | timeout 300 "$ROOT/video_processing/encode_distribution_copy.sh" \
        --aac interlaced.mpg dist.mp4 >/dev/null 2>&1 ) || { echo "encode failed"; return 1; }
    [[ -f $out ]] || { echo "no output produced"; return 1; }
    [[ $(astream "$out") == aac,2 ]] || { echo "--aac produced $(astream "$out")"; return 1; }

    local pf; pf=$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt \
        -of default=nw=1:nk=1 "$out" 2>/dev/null)
    [[ $(vcodec "$out") == h264 && $pf == yuv420p ]] \
        || { echo "expected h264/yuv420p, got $(vcodec "$out")/$pf"; return 1; }

    # Every source picture must survive. A deinterlace that halved or doubled
    # the count, or a truncated encode, would still be h264/yuv420p.
    [[ $(frames "$out") == "$src_frames" ]] \
        || { echo "frame count $src_frames -> $(frames "$out")"; return 1; }

    # Aspect must carry over, or the copy displays stretched.
    [[ $(sar "$out") == "$src_sar" && $(dar "$out") == "$src_dar" ]] \
        || { echo "aspect changed: $src_sar/$src_dar -> $(sar "$out")/$(dar "$out")"; return 1; }

    # Metadata can be right while the file is undecodable.
    ffmpeg -v error -xerror -i "$out" -f null - >/dev/null 2>&1 \
        || { echo "output does not decode cleanly"; return 1; }

    # MP4-compatible audio that already starts with the picture is copied,
    # not re-encoded: the packets must be bit-identical, and the channel
    # count preserved. An MP4 places AAC priming in an edit list, so both
    # streams of this MPEG-2/AAC source begin together.
    ffmpeg -v error -y -f lavfi -i 'testsrc2=size=320x240:rate=30000/1001:duration=1' \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
        -c:v mpeg2video -b:v 2M -c:a aac -ac 2 -f mp4 "$d/together.mp4" 2>/dev/null \
        || { echo "could not build an MPEG-2/AAC source"; return 1; }
    src_audio=$(ffmpeg -v error -i "$d/together.mp4" -map 0:a -c copy -f md5 - 2>/dev/null)
    ( cd "$d" && echo y | timeout 300 "$ROOT/video_processing/encode_distribution_copy.sh" \
        together.mp4 copied.mp4 >/dev/null 2>&1 ) || { echo "copy-audio encode failed"; return 1; }
    [[ $(ffmpeg -v error -i "$d/copied.mp4" -map 0:a -c copy -f md5 - 2>/dev/null) == "$src_audio" ]] \
        || { echo "audio was re-encoded; a compatible stream should be copied"; return 1; }
    [[ $(astream "$d/copied.mp4") == *,2 ]] || { echo "audio is $(astream "$d/copied.mp4"), expected 2 channels"; return 1; }

    # The documented exception: PCM audio is not MP4-friendly and is converted.
    ffmpeg -v error -i "$src" -c:v copy -c:a pcm_s16le "$d/pcm.mkv" -y >/dev/null 2>&1 \
        || { echo "could not build a PCM-audio source"; return 1; }
    ( cd "$d" && echo y | timeout 300 "$ROOT/video_processing/encode_distribution_copy.sh" \
        pcm.mkv pcmdist.mp4 >/dev/null 2>&1 ) || { echo "PCM-source encode failed"; return 1; }
    [[ $(astream "$d/pcmdist.mp4") == aac,2 ]] \
        || { echo "PCM audio became $(astream "$d/pcmdist.mp4"), expected aac,2"; return 1; }
}

# A generic distribution encode must keep HD and SD colour standards distinct.
# Probe the actual encoded stream, including the final SAR-edit step, rather
# than merely checking the command line used to launch ffmpeg.
t_distribution_copy_colorimetry() {
    local d; d=$(workdir dist_colors)
    local standard size src out msg expected actual
    local -a tags=()
    for standard in bt709 smpte170m unknown; do
        size=320x240
        [[ $standard != bt709 ]] || size=1280x720
        src="$d/${standard}.mp4"
        out="$d/${standard}_copy.mp4"
        # setparams labels the pictures, and libx264 writes what it finds on
        # them; it does not write ffmpeg's output -color_primaries or -color_trc.
        tags=()
        if [[ $standard != unknown ]]; then
            tags=(-vf "setparams=color_primaries=$standard:color_trc=$standard:colorspace=$standard")
        fi
        ffmpeg -v error -f lavfi -i "testsrc2=size=${size}:rate=30:duration=0.2" \
            -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p "${tags[@]}" "$src" \
            || { echo "could not make $standard input"; return 1; }
        expected=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=color_space,color_transfer,color_primaries,color_range \
            -of default=nw=1 "$src")
        if [[ $standard != unknown ]]; then
            local field
            for field in color_space color_transfer color_primaries; do
                grep -qx "${field}=${standard}" <<<"$expected" \
                    || { echo "$standard input lacks $field: $expected"; return 1; }
            done
        fi
        msg=$(echo y | timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
            --preset ultrafast "$src" "$out" 2>&1) \
            || { echo "$standard encode failed: $msg"; return 1; }
        actual=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=color_space,color_transfer,color_primaries,color_range \
            -of default=nw=1 "$out")
        [[ $actual == "$expected" ]] \
            || { echo "$standard colour changed: $expected -> $actual"; return 1; }
    done

    # SD colour labels are applied only when explicitly requested.
    msg=$(echo y | timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
        --preset ultrafast --crf 21 --smpte170m "$d/unknown.mp4" 2>&1) \
        || { echo "explicit SD encode failed: $msg"; return 1; }
    actual=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$d/unknown_crf21.mp4" | paste -sd, -)
    [[ $actual == smpte170m,smpte170m,smpte170m ]] \
        || { echo "explicit SD tags missing: $actual"; return 1; }

    # --smpte170m changes the labels only. On an HD-labelled source the
    # pictures must decode exactly as the same encode without it, where a
    # conversion to the SD matrix would change every one of them.
    msg=$(echo y | timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
        --preset ultrafast --smpte170m "$d/bt709.mp4" "$d/bt709_sd.mp4" 2>&1) \
        || { echo "explicit SD encode of an HD source failed: $msg"; return 1; }
    actual=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$d/bt709_sd.mp4" | paste -sd, -)
    [[ $actual == smpte170m,smpte170m,smpte170m ]] \
        || { echo "explicit SD tags missing on the HD source: $actual"; return 1; }
    local plain relabelled
    plain=$(ffmpeg -v error -i "$d/bt709_copy.mp4" -map 0:v -f md5 - 2>/dev/null)
    relabelled=$(ffmpeg -v error -i "$d/bt709_sd.mp4" -map 0:v -f md5 - 2>/dev/null)
    [[ -n $plain && $plain == "$relabelled" ]] \
        || { echo "--smpte170m changed the pictures, not only their labels"; return 1; }

    # An RGB source has no matrix to keep. The conversion to YUV uses the
    # matrix players assume for unlabelled video of its size and labels it,
    # and the source's primaries and transfer are kept. QuickTime RLE without
    # labels reports no matrix at all, so only its pixel format says RGB.
    rgb_avg() {
        ffmpeg -v error -i "$1" -vf format=rgb24,scale=1:1:flags=area -frames:v 1 \
            -f rawvideo - 2>/dev/null | od -An -tu1 | xargs
    }
    ffmpeg -v error -f lavfi -i "color=c=0xC83228:size=320x240:rate=30:duration=0.2" \
        -vf format=rgb24 -c:v qtrle "$d/rgb_sd.mov" \
        || { echo "could not make the SD RGB input"; return 1; }
    ffmpeg -v error -f lavfi -i "color=c=0xC83228:size=1280x720:rate=30:duration=0.2" \
        -vf format=gbrp,setparams=color_primaries=bt709:color_trc=iec61966-2-1 \
        -c:v ffv1 "$d/rgb_hd.mkv" \
        || { echo "could not make the HD RGB input"; return 1; }
    local case input matrix
    for case in "rgb_sd.mov smpte170m,unknown,unknown" "rgb_hd.mkv bt709,iec61966-2-1,bt709"; do
        input=${case%% *}; expected=${case#* }; matrix=${expected%%,*}
        out="$d/${input%.*}_copy.mp4"
        msg=$(echo y | timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
            --preset ultrafast "$d/$input" "$out" 2>&1) \
            || { echo "RGB encode of $input failed: $msg"; return 1; }
        grep -qF "RGB converted with the $matrix matrix" <<<"$msg" \
            || { echo "the plan did not name the $matrix conversion of $input: $msg"; return 1; }
        actual=$(ffprobe -v error -select_streams v:0 \
            -show_entries stream=color_space,color_transfer,color_primaries \
            -of default=nw=1:nk=1 "$out" | paste -sd, -)
        [[ $actual == "$expected" ]] \
            || { echo "$input became $actual, expected $expected"; return 1; }
    done
    # Decoded by its labels, the HD copy shows the source's colour. The SD
    # matrix labelled BT.709 would show this red 8 to 10 levels off.
    local source_rgb copy_rgb
    source_rgb=$(rgb_avg "$d/rgb_hd.mkv"); copy_rgb=$(rgb_avg "$d/rgb_hd_copy.mp4")
    awk -v a="$source_rgb" -v b="$copy_rgb" 'BEGIN {
        if (split(a, x, " ") != 3 || split(b, y, " ") != 3) exit 1
        for (i = 1; i <= 3; i++) { d = x[i] - y[i]; if (d < -3 || d > 3) exit 1 }
    }' || { echo "the HD RGB copy decodes to $copy_rgb, the source to $source_rgb"; return 1; }

    # --smpte170m on an RGB source converts with the SD matrix it labels.
    msg=$(echo y | timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
        --preset ultrafast --smpte170m "$d/rgb_hd.mkv" "$d/rgb_hd_sd.mp4" 2>&1) \
        || { echo "explicit SD encode of the HD RGB source failed: $msg"; return 1; }
    grep -qF 'RGB converted with the smpte170m matrix; smpte170m tags applied' <<<"$msg" \
        || { echo "the plan did not name the SD conversion: $msg"; return 1; }
    actual=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$d/rgb_hd_sd.mp4" | paste -sd, -)
    [[ $actual == smpte170m,smpte170m,smpte170m ]] \
        || { echo "explicit SD tags missing on the RGB source: $actual"; return 1; }
}

# ---------------------------------------------------------------- chapters
# Chapter metadata must survive a write/read cycle intact, and writing it must
# not touch the streams: mkvpropedit edits the container in place, so a
# regression that remuxed instead would still "work" while silently re-encoding
# or reordering packets.
t_chapter_round_trip() {
    local d; d=$(workdir chapters progressive.mkv)
    local first='Café | 東京 = α:β / Привет' second='Über: finale — τέλος'
    # Punctuation and non-ASCII text must survive the plain-list converter,
    # OGM metadata, mkvpropedit, ffprobe, and the reporting tool unchanged.
    {
        printf '%s 00:00\n' "$first"
        printf '%s 00:01\n' "$second"
    } >"$d/list.txt"

    local before after
    before=$(vhash "$d/progressive.mkv")

    ( cd "$d" && "$ROOT/chapters/chapters.sh" apply --yes progressive.mkv list.txt ) \
        >/dev/null 2>&1 || { echo "chapters.sh apply failed"; return 1; }
    ( cd "$d" && "$ROOT/chapters/extract_chapters_from_videos.sh" -o report.txt . ) \
        >/dev/null 2>&1 || { echo "extract_chapters_from_videos failed"; return 1; }

    local report="$d/report.txt"
    [[ -f $report ]] || { echo "no report produced"; return 1; }
    grep -qF "$first" "$report" \
        || { echo "first chapter title absent from the report"; return 1; }
    grep -qF "$second" "$report" \
        || { echo "second chapter title absent from the report"; return 1; }
    grep -q '00:00:00\.000' "$report" || { echo "first timestamp not round-tripped"; return 1; }
    grep -q '00:00:01\.000' "$report" || { echo "second timestamp not round-tripped"; return 1; }

    after=$(vhash "$d/progressive.mkv")
    [[ -n $before && $before == "$after" ]] \
        || { echo "video stream changed by a metadata-only edit: $before -> $after"; return 1; }
}

# Invalid standalone lists must be rejected by the preferred public command
# before it reaches either container writer. Exit status alone is insufficient:
# pin the reason and the byte identity of the target after every refusal.
t_chapter_input_validation() {
    local d; d=$(workdir chapter_input progressive.mkv)
    local video="$d/progressive.mkv" original
    original=$(sha256sum <"$video")
    local label content expected out rc
    while IFS='|' read -r label content expected <&3; do
        printf '%b' "$content" >"$d/$label.txt"
        out=$("$ROOT/chapters/chapters.sh" apply --yes \
            "$video" "$d/$label.txt" </dev/null 2>&1); rc=$?
        (( rc != 0 )) || { echo "$label chapter list was accepted"; return 1; }
        grep -qF "$expected" <<<"$out" \
            || { echo "$label refusal did not explain the error: $out"; return 1; }
        [[ $(sha256sum <"$video") == "$original" ]] \
            || { echo "$label refusal changed the target video"; return 1; }
    done 3<<'CASES'
empty-title|0:00\n|empty title
bad-minutes|Impossible 60:00\n|Invalid chapter timestamp
bad-seconds|Impossible 0:60\n|Invalid chapter timestamp
duplicate|Opening 0:00\nAgain 0:00\n|duplicates the previous chapter
unsorted|Later 0:01\nEarlier 0:00\n|precedes the previous chapter
CASES
}

# ------------------------------------------------------- daily chapters
# Build a chaptered copy of a fixture with ffmpeg alone. A test of the chapter
# tools must not depend on another chapter tool to create its own input, or a
# shared bug in the pair would read as a pass.
embed_chapters() {  # embed_chapters <input> <output> <start_ms>:<title>...
    local input=$1 output=$2; shift 2
    local meta="$output.ffmetadata" entry i start end
    local -a starts=() titles=()
    for entry in "$@"; do starts+=("${entry%%:*}"); titles+=("${entry#*:}"); done
    local duration_us
    duration_us=$(awk -v s="$(duration "$input")" 'BEGIN {printf "%d", s * 1000000}')
    {
        printf 'FFMETADATA1\n'
        for i in "${!starts[@]}"; do
            start=$(( ${starts[i]} * 1000 ))
            if (( i + 1 < ${#starts[@]} )); then
                end=$(( ${starts[i+1]} * 1000 ))
            else
                end=$duration_us
            fi
            printf '\n[CHAPTER]\nTIMEBASE=1/1000000\nSTART=%d\nEND=%d\ntitle=%s\n' \
                "$start" "$end" "${titles[i]}"
        done
    } >"$meta"
    ffmpeg -hide_banner -nostdin -v error -y -i "$input" -f ffmetadata -i "$meta" \
        -map 0 -map_metadata 0 -map_chapters 1 -c copy "$output" || return 1
    rm -f -- "$meta"
}

# "start_time|title" for every embedded chapter, in order.
chapter_rows() {
    ffprobe -v error -show_chapters -of json "$1" 2>/dev/null | python3 -c '
import json, sys
for chapter in json.load(sys.stdin).get("chapters", []):
    tags = chapter.get("tags") or {}
    print("%.3f|%s" % (float(chapter["start_time"]), tags.get("title", "")))
'
}

# Ordered codec_type of every stream, space separated.
stream_kinds() {
    ffprobe -v error -show_entries stream=codec_type -of default=nw=1:nk=1 "$1" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

# Hash of one audio track's packets. A track that was re-encoded, or a
# different track kept in its place, cannot produce the same value.
ahash() {  # ahash <media> <audio ordinal>
    ffmpeg -v error -i "$1" -map "0:a:$2" -c copy -f md5 - 2>/dev/null
}

# Install daily_chapters.sh beside a stub viewer. The real viewer is an mpv
# session driven by zenity dialogs, which no test can operate; the stub renames
# every chapter the way a person would and records what it was handed. That
# record is the test's grip on the tool's central design decision: the viewer
# derives its annotations directory from the media path it is given, so the
# media handed to it is the persistent recovery symlink beside the video, whose
# annotations directory is the live recovery sidecar. Every rename is therefore
# durable the moment the viewer writes it. Passing the archived video's own path
# would instead name the sidecar after the video and leave it in the collection
# under a name nothing recognizes as recoverable work.
daily_chapters_toolkit() {  # daily_chapters_toolkit <dir>
    local kit=$1
    mkdir -p "$kit"
    cp -- "$ROOT/chapters/daily_chapters.sh" "$kit/daily_chapters.sh"
    # Only the interactive viewer is stubbed. chapters.sh, the apply command
    # and its implementation are the real ones, because delegating chapter
    # writing to them is part of what is under test.
    ln -s -- "$ROOT/chapters/chapters.sh" "$kit/chapters.sh"
    mkdir -p "$kit/libexec"
    local part
    for part in "$ROOT"/chapters/libexec/*; do
        [[ -f $part && ${part##*/} != viewer.sh ]] && ln -s -- "$part" "$kit/libexec/"
    done
    cat >"$kit/libexec/viewer.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
defer_apply=false
defer_apply_quiet=false
media=""
for argument in "$@"; do
    case "$argument" in
        --defer-apply) defer_apply=true ;;
        --defer-apply=quiet) defer_apply=true; defer_apply_quiet=true ;;
        *)
            [[ -z $media ]] || {
                printf 'unexpected viewer operand: %s\n' "$argument" >&2
                exit 1
            }
            media=$argument
            ;;
    esac
done
[[ $defer_apply == true ]] || {
    printf 'daily_chapters did not suppress the viewer apply prompt\n' >&2
    exit 1
}
printf 'defer_apply\tyes\n' >>"$VIEWER_STUB_LOG"
printf 'defer_apply_quiet\t%s\n' "$defer_apply_quiet" >>"$VIEWER_STUB_LOG"
[[ -n $media ]] || { printf 'viewer received no media\n' >&2; exit 1; }
annotations="$(dirname -- "$media")/$(basename -- "${media%.*}").annotations"
{
    printf 'symlink\t%s\n' "$([[ -L $media ]] && printf yes || printf no)"
    printf 'target\t%s\n' "$(readlink -f -- "$media")"
    printf 'media_dir\t%s\n' "$(cd -- "$(dirname -- "$media")" && pwd)"
} >>"$VIEWER_STUB_LOG"
cp -- "$annotations/chapters_raw.tsv" "$VIEWER_STUB_LOG.handed"
# Hold the session open so the test can deliver a signal while the viewer is
# still "running". The wrapper's pid is the stub's parent; both are reported so
# the test can clean up the stub after killing the wrapper outright.
stub_hold() {
    [[ -n ${STUB_HOLD-} ]] || return 0
    printf '%s %s\n' "$PPID" "$$" >"$STUB_HOLD"
    sleep 60
}
if [[ -n ${STUB_NO_EDIT-} ]]; then
    stub_hold
    exit 0
fi
# Rewrite both files, as the real viewer does: chapters_raw.tsv is the source
# of truth and chapters.txt is regenerated from it.
python3 - "$annotations/chapters_raw.tsv" "$annotations/chapters.txt" <<'PY'
import os
import sys

raw_path, ogm_path = sys.argv[1:3]
rows = []
with open(raw_path, encoding="utf-8") as source:
    next(source, None)
    for line in source:
        fields = line.rstrip("\n").split("\t", 2)
        if len(fields) == 3:
            rows.append((float(fields[0]), fields[1]))
with open(raw_path, "w", encoding="utf-8") as raw, \
     open(ogm_path, "w", encoding="utf-8") as ogm:
    raw.write("dv_secs\ttc\ttitle\n")
    for number, (seconds, timecode) in enumerate(rows, 1):
        title = f"Scene {number}"
        if os.environ.get("STUB_PAD_TITLES"):
            # Trailing on one, leading on another: MP4 discards both, MKV keeps
            # a leading run and discards a trailing one, so a single edited set
            # covers every way the container can hand a title back changed.
            if number == 1:
                title += "  "
            elif number == 2:
                title = "  " + title
        raw.write(f"{seconds:.6f}\t{timecode}\t{title}\n")
        ogm.write(f"CHAPTER{number:02d}={timecode}\n")
        ogm.write(f"CHAPTER{number:02d}NAME={title}\n")
PY
printf 'stub viewer wrote chapter edits\n' >"$annotations/review_chapters.log"
stub_hold
if [[ -n ${STUB_SIGNAL_AFTER_EDIT-} ]]; then
    kill -TERM "$PPID"
    exit 0
fi
if [[ -n ${STUB_FAIL_AFTER_EDIT-} ]]; then
    exit 7
fi
STUB
    chmod +x "$kit/libexec/viewer.sh"
}

# The edit path must change the titles of a finished video in place, leave no
# annotation sidecar beside it, and re-encode nothing. Each of those is a way
# the tool could appear to work while doing real damage to an archive.
t_daily_chapters_edit_in_place() {
    local d; d=$(workdir daily_chapters_edit progressive.mp4)
    local kit="$d/toolkit" log="$d/viewer-calls"
    daily_chapters_toolkit "$kit"
    local video="$d/video.mp4"
    embed_chapters "$d/progressive.mp4" "$video" \
        '0:2008-06-14 10:18:49' '1000:2008-06-14 10:37:02' \
        || { echo "could not build a chaptered fixture"; return 1; }
    local before; before=$(vhash "$video")

    local out
    out=$(VIEWER_STUB_LOG="$log" timeout 120 "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
        || { echo "edit failed: $out"; return 1; }

    # What the viewer was handed.
    grep -qF $'symlink\tyes' "$log" \
        || { echo "the viewer was handed the real file, not a symlink"; return 1; }
    grep -qF $'defer_apply\tyes' "$log" \
        || { echo "the viewer's duplicate apply prompt was not suppressed"; return 1; }
    grep -qF $'defer_apply_quiet\ttrue' "$log" \
        || { echo "the temporary-media apply command was not suppressed"; return 1; }
    grep -qF $'target\t'"$video" "$log" \
        || { echo "the symlink does not resolve to the video under edit"; return 1; }
    grep -qF $'media_dir\t'"$d" "$log" \
        || { echo "the viewer was not given the persistent recovery beside the video"; return 1; }
    grep -qF '2008-06-14 10:18:49' "$log.handed" \
        || { echo "the embedded chapters were not imported for editing"; return 1; }
    [[ $(awk 'NR > 1' "$log.handed" | wc -l) -eq 2 ]] \
        || { echo "wrong number of chapters imported"; return 1; }

    # What happened to the video.
    local rows; rows=$(chapter_rows "$video")
    [[ $rows == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "embedded chapters were not replaced by the edited titles: $rows"; return 1; }
    [[ $(vhash "$video") == "$before" ]] \
        || { echo "video packets changed: a chapter edit re-encoded the file"; return 1; }
    grep -q 'Updated and verified' <<<"$out" \
        || { echo "success was not reported: $out"; return 1; }
    # This stub never emits the real viewer's standalone hint, so this guards
    # only against daily_chapters.sh advertising the temporary path itself.
    # t_viewer_defer_apply separately executes and pins the production
    # --defer-apply=quiet branch.
    grep -q 'For standalone use, apply before this session exits with' <<<"$out" \
        && { echo "the daily workflow advertised a command for temporary media: $out"; return 1; }

    # What was left behind. The sidecar-free promise is the whole reason this
    # tool exists beside chapters.sh, and a surviving remux temporary would be
    # an unnoticed second copy of a large archived video.
    [[ ! -e "$d/video.annotations" ]] \
        || { echo "an annotations directory was left beside the video"; return 1; }
    [[ -z $(find "$d" -maxdepth 1 -name '.*tmp*' -print -quit) ]] \
        || { echo "a remux temporary was left in the video's directory"; return 1; }
    grep -qF "Live recovery sidecar: $d/video.mp4.daily-chapters-recovery.annotations" <<<"$out" \
        || { echo "the live recovery sidecar was not announced: $out"; return 1; }
    [[ ! -e "$d/video.mp4.daily-chapters-recovery.annotations" && \
       ! -e "$d/video.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "a successful edit left its recovery workspace behind"; return 1; }

    # An edit is valuable work awaiting publication, so Enter must apply it.
    # Refusing is deliberately two-step: `n` alone is not consent to destroy
    # the working sidecar, and only the exact word DISCARD may do that.
    local prompt_video="$d/prompt-default.mp4"
    embed_chapters "$d/progressive.mp4" "$prompt_video" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the prompt-default fixture"; return 1; }
    out=$(printf '\n' | VIEWER_STUB_LOG="$log.default" timeout 120 script -qfec \
        "'$kit/daily_chapters.sh' edit '$prompt_video'" /dev/null 2>&1) \
        || { echo "Enter did not accept the edited chapters: $out"; return 1; }
    [[ $(chapter_rows "$prompt_video") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "Enter discarded the edited chapters"; return 1; }
    grep -qF '[Y/n]' <<<"$out" \
        || { echo "the edit prompt does not show that applying is the default: $out"; return 1; }

    local mistaken_no="$d/mistaken-no.mp4"
    embed_chapters "$d/progressive.mp4" "$mistaken_no" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the mistaken-no fixture"; return 1; }
    out=$(printf 'n\nKEEP\n\n' | VIEWER_STUB_LOG="$log.mistaken" \
        timeout 120 script -qfec \
        "'$kit/daily_chapters.sh' edit '$mistaken_no'" /dev/null 2>&1) \
        || { echo "an unconfirmed discard did not return to applying: $out"; return 1; }
    grep -qF 'Discard was not confirmed; your edits are still pending.' <<<"$out" \
        || { echo "an answer other than DISCARD was not rejected: $out"; return 1; }
    [[ $(chapter_rows "$mistaken_no") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "an unconfirmed discard destroyed the edited chapters"; return 1; }

    local discarded="$d/explicit-discard.mp4" discarded_sum
    embed_chapters "$d/progressive.mp4" "$discarded" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the explicit-discard fixture"; return 1; }
    discarded_sum=$(sha256sum <"$discarded")
    out=$(printf 'n\nDISCARD\n' | VIEWER_STUB_LOG="$log.discard" \
        timeout 120 script -qfec \
        "'$kit/daily_chapters.sh' edit '$discarded'" /dev/null 2>&1) \
        || { echo "an explicit discard failed: $out"; return 1; }
    grep -qF 'Discard confirmed; the video was not modified.' <<<"$out" \
        || { echo "the explicit discard was not reported: $out"; return 1; }
    [[ $(sha256sum <"$discarded") == "$discarded_sum" ]] \
        || { echo "an explicit discard still modified the video"; return 1; }

    # A viewer can return nonzero after its helper has already written the
    # sidecar (the failure that lost a real 42-title session). The wrapper must
    # inspect the sidecar rather than letting set -e erase it, and --yes can
    # still publish and verify those edits.
    local failed_viewer="$d/failed-viewer.mp4"
    embed_chapters "$d/progressive.mp4" "$failed_viewer" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the failed-viewer fixture"; return 1; }
    out=$(VIEWER_STUB_LOG="$log.failed" STUB_FAIL_AFTER_EDIT=1 timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$failed_viewer" 2>&1) \
        || { echo "saved edits were lost after the viewer returned nonzero: $out"; return 1; }
    grep -qF 'exited with status 7 after saving edits' <<<"$out" \
        || { echo "the post-save viewer failure was not reported: $out"; return 1; }
    [[ $(chapter_rows "$failed_viewer") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "post-save viewer failure prevented application"; return 1; }
    [[ ! -e "$d/failed-viewer.mp4.daily-chapters-recovery.annotations" && \
       ! -e "$d/failed-viewer.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "verified application left a stale recovery sidecar"; return 1; }

    # A signal after the viewer writes must leave a persistent recovery beside
    # the video even though the original /tmp working directory is cleaned.
    local interrupted="$d/interrupted.mp4" interrupted_sum recovery
    embed_chapters "$d/progressive.mp4" "$interrupted" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the interrupted fixture"; return 1; }
    interrupted_sum=$(sha256sum <"$interrupted")
    out=$(VIEWER_STUB_LOG="$log.interrupted" STUB_SIGNAL_AFTER_EDIT=1 timeout 120 \
        "$kit/daily_chapters.sh" edit "$interrupted" 2>&1); rc=$?
    (( rc != 0 )) || { echo "an interrupted edit unexpectedly succeeded"; return 1; }
    recovery="$d/interrupted.mp4.daily-chapters-recovery.annotations"
    [[ -n $recovery && -f "$recovery/chapters_raw.tsv" && \
       -f "$recovery/chapters.txt" && -f "$recovery/review_chapters.log" ]] \
        || { echo "an interrupted edit left no persistent recovery: $out"; return 1; }
    grep -q $'\tScene 1$' "$recovery/chapters_raw.tsv" \
        || { echo "the persistent recovery does not contain the edit"; return 1; }
    grep -qF 'chapters.sh apply --yes' <<<"$out" \
        || { echo "the recovery was retained without an apply command: $out"; return 1; }
    [[ $(sha256sum <"$interrupted") == "$interrupted_sum" ]] \
        || { echo "the interrupted edit partially modified the video"; return 1; }
    # A subsequent unattended invocation must notice and apply the recovery,
    # rather than extracting the still-old embedded chapters and starting over.
    out=$(VIEWER_STUB_LOG="$log.resume" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$interrupted" 2>&1) \
        || { echo "the pending recovery could not be applied: $out"; return 1; }
    grep -qF 'Pending chapter recovery found' <<<"$out" \
        || { echo "the next edit ignored its pending recovery: $out"; return 1; }
    [[ $(chapter_rows "$interrupted") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "the pending recovery was not applied"; return 1; }
    [[ ! -e $recovery && ! -e "$d/interrupted.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "verified recovery application left the live sidecar behind"; return 1; }

    # A viewer session that changed nothing must not rewrite the video at all.
    local unchanged; unchanged=$(sha256sum <"$video")
    out=$(VIEWER_STUB_LOG="$log" STUB_NO_EDIT=1 timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
        || { echo "edit with no changes failed: $out"; return 1; }
    grep -q 'No chapter changes were made' <<<"$out" \
        || { echo "an unedited session did not report itself as such: $out"; return 1; }
    [[ $(sha256sum <"$video") == "$unchanged" ]] \
        || { echo "an unedited session rewrote the video"; return 1; }

    # Refusals must happen before anything is touched.
    local plain="$d/progressive.mp4" plain_sum rc
    plain_sum=$(sha256sum <"$plain")
    out=$(VIEWER_STUB_LOG="$log" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$plain" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a video with no embedded chapters was accepted"; return 1; }
    grep -q 'no embedded chapters found' <<<"$out" \
        || { echo "the refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$plain") == "$plain_sum" ]] \
        || { echo "a refused edit changed the video"; return 1; }

    local label args expected
    while IFS='|' read -r label args expected <&3; do
        out=$(VIEWER_STUB_LOG="$log" timeout 60 "$kit/daily_chapters.sh" $args 2>&1); rc=$?
        (( rc == 2 )) || { echo "$label exited $rc, expected 2"; return 1; }
        grep -qF -- "$expected" <<<"$out" || { echo "$label was refused without explaining why: $out"; return 1; }
    done 3<<CASES
no-command|--yes $video|a command is required
two-operands|edit --yes $video $video|edit requires exactly one VIDEO
dry-run-edit|edit --dry-run $video|--dry-run is only valid with copy
bad-tolerance|copy --tolerance x $video $video|--tolerance must be a non-negative number
unknown-option|edit --nope $video|unknown option
CASES
}

# The daily wrapper test above proves that it requests deferred application;
# this separately executes the real viewer tail and proves that the option
# suppresses the viewer's own prompt while retaining an actionable standalone
# command. GUI programs are stubs, but argument parsing, change detection and
# the post-viewer decision branch are the production implementation.
t_viewer_defer_apply() {
    local d; d=$(workdir viewer_defer progressive.mp4)
    local viewer="$ROOT/chapters/libexec/viewer.sh"
    local video="$d/progressive.mp4"
    local annotations="$d/progressive.annotations"
    mkdir -p "$annotations" "$d/bin"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOpening\n' \
        >"$annotations/chapters_raw.tsv"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n' \
        >"$annotations/chapters.txt"

    cat >"$d/bin/zenity" <<'STUB'
#!/usr/bin/env bash
sed -i 's/Opening/Changed/g' "$STUB_RAW" "$STUB_TXT"
exit 1
STUB
    printf '#!/usr/bin/env bash\nprintf "mpv must not run\\n" >&2\nexit 1\n' >"$d/bin/mpv"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$d/bin/xrandr"
    chmod +x "$d/bin"/*

    local before out rc
    before=$(sha256sum <"$video")
    out=$(PATH="$d/bin:$PATH" \
        STUB_RAW="$annotations/chapters_raw.tsv" \
        STUB_TXT="$annotations/chapters.txt" \
        timeout 60 script -qec \
        "'$viewer' --defer-apply '$video'" /dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "deferred viewer run failed: $out"; return 1; }
    grep -q 'Chapter application deferred to the calling workflow' <<<"$out" \
        || { echo "the real viewer did not take its deferred branch: $out"; return 1; }
    grep -q 'For standalone use, apply before this session exits with' <<<"$out" \
        || { echo "deferred standalone use printed no apply command: $out"; return 1; }
    grep -q 'Apply the edited chapters to' <<<"$out" \
        && { echo "the viewer still displayed its apply prompt: $out"; return 1; }
    grep -q $'\tChanged$' "$annotations/chapters_raw.tsv" \
        || { echo "the stub edit did not reach the viewer's change detector"; return 1; }
    [[ $(sha256sum <"$video") == "$before" ]] \
        || { echo "deferred application changed the media"; return 1; }

    # The caller-owned quiet form takes the same production branch but omits
    # the command, because a wrapper's temporary media path will soon vanish.
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOpening\n' \
        >"$annotations/chapters_raw.tsv"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n' \
        >"$annotations/chapters.txt"
    out=$(PATH="$d/bin:$PATH" \
        STUB_RAW="$annotations/chapters_raw.tsv" \
        STUB_TXT="$annotations/chapters.txt" \
        timeout 60 script -qec \
        "'$viewer' --defer-apply=quiet '$video'" /dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "quiet deferred viewer run failed: $out"; return 1; }
    grep -q 'Chapter application deferred to the calling workflow' <<<"$out" \
        || { echo "quiet deferral did not reach the real viewer branch: $out"; return 1; }
    grep -q 'For standalone use, apply before this session exits with' <<<"$out" \
        && { echo "quiet deferral advertised a temporary-media command: $out"; return 1; }
    grep -q 'Apply the edited chapters to' <<<"$out" \
        && { echo "quiet deferral still displayed the apply prompt: $out"; return 1; }
    return 0
}

# A person typing into the rename dialog can leave a trailing space. An MP4 text
# chapter comes back trimmed however it was written, so a verification that
# compares titles byte-for-byte condemns its own correct write: the chapters
# reach the file, and the tool then reports failure and retains a recovery for
# work that is already applied.
t_daily_chapters_title_whitespace_round_trip() {
    local d; d=$(workdir daily_chapters_whitespace progressive.mp4 progressive.mkv)
    local kit="$d/toolkit" log="$d/viewer-calls"
    daily_chapters_toolkit "$kit"

    # Left to themselves the writers disagree: MP4 discards a leading or
    # trailing run of spaces, MKV keeps a leading one. The apply path trims
    # before either writer sees the file, so what is asserted here is that the
    # two containers store the same thing -- and keep storing it if a future
    # MP4Box or mkvtoolnix changes its own handling of padding.
    local container video out stored
    local -a stored_sets=()
    for container in mp4 mkv; do
        video="$d/spaced.$container"
        embed_chapters "$d/progressive.$container" "$video" \
            '0:Original one' '1000:Original two' \
            || { echo "could not build the $container fixture"; return 1; }

        out=$(VIEWER_STUB_LOG="$log.$container" STUB_PAD_TITLES=1 timeout 120 \
            "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
            || { echo "padded titles failed verification in $container: $out"; return 1; }
        grep -qF 'Updated and verified' <<<"$out" \
            || { echo "the $container edit did not report a verified write: $out"; return 1; }
        stored=$(chapter_rows "$video")
        [[ $stored == $'0.000|Scene 1\n1.000|Scene 2' ]] \
            || { echo "$container stored a padded or unexpected title set: $stored"; return 1; }
        stored_sets+=( "$stored" )
        [[ ! -e "$video.daily-chapters-recovery.annotations" && \
           ! -e "$video.daily-chapters-recovery.$container" ]] \
            || { echo "a verified $container write retained a recovery for applied work"; return 1; }
    done
    [[ ${stored_sets[0]} == "${stored_sets[1]}" ]] \
        || { echo "the two containers stored different titles for one edit"; return 1; }

    # The same guarantee at the writer's own boundary, where a standalone list
    # reaches MP4Box and mkvpropedit without passing through the edit path.
    local direct out_direct
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=  padded both  \n' >"$d/padded.txt"
    for container in mp4 mkv; do
        direct="$d/direct.$container"
        cp -- "$d/progressive.$container" "$direct"
        out_direct=$(timeout 120 "$ROOT/chapters/chapters.sh" apply --yes \
            "$direct" "$d/padded.txt" 2>&1) \
            || { echo "a padded standalone list failed to apply to $container: $out_direct"; return 1; }
        [[ $(chapter_rows "$direct") == '0.000|padded both' ]] \
            || { echo "$container stored a padded title from a standalone list: $(chapter_rows "$direct")"; return 1; }
    done
}

# SIGKILL cannot be trapped, so this is the only way to establish the guarantee
# the design actually advertises: that a rename is durable the moment the
# viewer writes it, with no cooperation from the dying process. A graceful-exit
# test cannot distinguish "the trap saved the work" from "the work was already
# safe". A power loss behaves the same way as the kill below.
t_daily_chapters_recovery_survives_sigkill() {
    local d; d=$(workdir daily_chapters_sigkill progressive.mp4)
    local kit="$d/toolkit" log="$d/viewer-calls"
    daily_chapters_toolkit "$kit"
    local video="$d/killed.mp4" recovery="$d/killed.mp4.daily-chapters-recovery.annotations"
    embed_chapters "$d/progressive.mp4" "$video" \
        '0:Original opening' '1000:Original ending' \
        || { echo "could not build the fixture"; return 1; }
    local before; before=$(sha256sum <"$video")

    local hold="$d/hold" wrapper wrapper_pid stub_pid waited=0
    VIEWER_STUB_LOG="$log" STUB_HOLD="$hold" \
        "$kit/daily_chapters.sh" edit "$video" >"$d/killed.out" 2>&1 &
    wrapper=$!
    while [[ ! -s $hold ]]; do
        sleep 0.1
        (( ++waited < 600 )) || { echo "the viewer stub never opened its session"; return 1; }
        kill -0 "$wrapper" 2>/dev/null || { echo "the edit exited before the viewer held"; return 1; }
    done
    read -r wrapper_pid stub_pid <"$hold"
    [[ $wrapper_pid == "$wrapper" ]] \
        || { echo "the stub did not report the wrapper as its parent"; return 1; }
    # Nothing gets a chance to run: no EXIT trap, no signal handler, no flush.
    # The whole tree goes: every process of a session inherits the lock
    # descriptor, so a survivor would still hold the sidecar as live.
    pkill -9 -P "$stub_pid" 2>/dev/null
    kill -9 "$wrapper" "$stub_pid" 2>/dev/null
    wait "$wrapper" 2>/dev/null

    [[ -f "$recovery/chapters_raw.tsv" && -f "$recovery/chapters.txt" && \
       -f "$recovery/original.tsv" ]] \
        || { echo "SIGKILL destroyed the live recovery sidecar"; return 1; }
    grep -q $'\tScene 1$' "$recovery/chapters_raw.tsv" \
        || { echo "the edit was not durable at the moment of the kill"; return 1; }
    [[ -L "$d/killed.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "the recovery media symlink did not survive"; return 1; }
    [[ $(sha256sum <"$video") == "$before" ]] \
        || { echo "a killed session modified the video"; return 1; }

    # The killed work must still be reachable, and applying it must leave the
    # collection clean.
    local out
    out=$(VIEWER_STUB_LOG="$log.resume" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
        || { echo "the recovery from a killed session could not be applied: $out"; return 1; }
    grep -qF 'Pending chapter recovery found' <<<"$out" \
        || { echo "the killed session's recovery was not detected: $out"; return 1; }
    [[ $(chapter_rows "$video") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "the killed session's edit was not applied"; return 1; }
    [[ ! -e $recovery && ! -e "$d/killed.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "applying a killed session's recovery left the sidecar behind"; return 1; }

    # A session killed before any rename holds nothing but what is already in
    # the video. That is not a decision worth putting to a person: it must be
    # named as an abandoned session and cleared, not offered as a recovery.
    local unchanged_hold="$d/hold-unchanged"
    waited=0
    VIEWER_STUB_LOG="$log.noedit" STUB_HOLD="$unchanged_hold" STUB_NO_EDIT=1 \
        "$kit/daily_chapters.sh" edit "$video" >"$d/noedit.out" 2>&1 &
    wrapper=$!
    while [[ ! -s $unchanged_hold ]]; do
        sleep 0.1
        (( ++waited < 600 )) || { echo "the unedited stub never opened its session"; return 1; }
        kill -0 "$wrapper" 2>/dev/null || { echo "the unedited session exited early"; return 1; }
    done
    read -r wrapper_pid stub_pid <"$unchanged_hold"
    pkill -9 -P "$stub_pid" 2>/dev/null
    kill -9 "$wrapper" "$stub_pid" 2>/dev/null
    wait "$wrapper" 2>/dev/null
    [[ -d $recovery ]] || { echo "an interrupted session left no sidecar at all"; return 1; }

    out=$(VIEWER_STUB_LOG="$log.abandoned" STUB_NO_EDIT=1 timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
        || { echo "the abandoned unchanged session was not handled: $out"; return 1; }
    grep -qF 'Abandoned unchanged session found' <<<"$out" \
        || { echo "an unchanged abandoned session was not reported as such: $out"; return 1; }
    grep -qF 'Pending chapter recovery found' <<<"$out" \
        && { echo "an unchanged abandoned session was offered as a recovery decision: $out"; return 1; }
    [[ ! -e $recovery && ! -e "$d/killed.mp4.daily-chapters-recovery.mp4" ]] \
        || { echo "the abandoned unchanged session was not cleared"; return 1; }
}

# Two edits of one video share a single derived sidecar path. The dangerous
# moment is before the first viewer's first rename: its sidecar is then
# byte-identical to what it extracted, which is exactly the signature of an
# abandoned session. Classifying it that way deletes the directory the live
# viewer is still writing into. A held lock is what separates the two, and the
# kernel drops it however the holder exits, so no stale-pid reasoning is needed.
t_daily_chapters_active_session_is_not_abandoned() {
    local d; d=$(workdir daily_chapters_lock progressive.mp4)
    local kit="$d/toolkit"
    daily_chapters_toolkit "$kit"
    local video="$d/contested.mp4"
    local recovery="$video.daily-chapters-recovery.annotations"
    embed_chapters "$d/progressive.mp4" "$video" '0:Original one' '1000:Original two' \
        || { echo "could not build the fixture"; return 1; }

    # First session: viewer open, no rename made yet.
    local hold="$d/hold" wrapper wrapper_pid stub_pid waited=0
    VIEWER_STUB_LOG="$d/viewer.first" STUB_HOLD="$hold" STUB_NO_EDIT=1 \
        "$kit/daily_chapters.sh" edit "$video" >"$d/first.out" 2>&1 &
    wrapper=$!
    while [[ ! -s $hold ]]; do
        sleep 0.1
        (( ++waited < 600 )) || { echo "the first session never opened"; return 1; }
        kill -0 "$wrapper" 2>/dev/null || { echo "the first session exited early"; return 1; }
    done
    read -r wrapper_pid stub_pid <"$hold"
    [[ -f "$recovery/chapters_raw.tsv" ]] \
        || { echo "the first session made no sidecar"; return 1; }
    local guarded; guarded=$(sha256sum <"$recovery/chapters_raw.tsv")

    local out rc
    out=$(VIEWER_STUB_LOG="$d/viewer.second" timeout 120 \
        "$kit/daily_chapters.sh" edit "$video" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a second edit of a video already being edited was accepted"; return 1; }
    grep -qF 'Another chapter edit session is active' <<<"$out" \
        || { echo "the second edit did not report the live session: $out"; return 1; }
    grep -qF 'Abandoned unchanged session' <<<"$out" \
        && { echo "a live session was classified as abandoned: $out"; return 1; }
    grep -qF "  directory: $recovery" <<<"$out" \
        || { echo "the refusal did not name the live sidecar: $out"; return 1; }
    [[ -d $recovery && $(sha256sum <"$recovery/chapters_raw.tsv") == "$guarded" ]] \
        || { echo "a second edit removed or altered the live session's sidecar"; return 1; }

    # The lock lives only as long as the session holding it. Every process of
    # that session inherits the descriptor, which is what keeps a sidecar
    # protected while a viewer outlives its wrapper, so the whole tree goes.
    pkill -9 -P "$stub_pid" 2>/dev/null
    kill -9 "$wrapper" "$stub_pid" 2>/dev/null
    wait "$wrapper" 2>/dev/null
    out=$(VIEWER_STUB_LOG="$d/viewer.third" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$video" 2>&1) \
        || { echo "the sidecar stayed locked after its session died: $out"; return 1; }
    grep -qF 'Abandoned unchanged session found' <<<"$out" \
        || { echo "an unlocked unchanged sidecar was not classified as abandoned: $out"; return 1; }
    [[ $(chapter_rows "$video") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "the follow-up session did not edit the video"; return 1; }
    [[ ! -e $recovery && ! -e "$video.daily-chapters-recovery.mp4" ]] \
        || { echo "the follow-up session left a sidecar behind"; return 1; }
}

# Equivalent encodes of one day sit beside each other as foo.mp4 and foo.mkv.
# Both can be mid-edit at once, and a recovery stem that ignored the extension
# would give each session the other's chapters.
t_daily_chapters_parallel_container_recoveries() {
    local d; d=$(workdir daily_chapters_parallel progressive.mp4 progressive.mkv)
    local kit="$d/toolkit"
    daily_chapters_toolkit "$kit"
    local mp4="$d/day.mp4" mkv="$d/day.mkv"
    embed_chapters "$d/progressive.mp4" "$mp4" '0:MP4 one' '1000:MP4 two' \
        || { echo "could not build the MP4 fixture"; return 1; }
    embed_chapters "$d/progressive.mkv" "$mkv" '0:MKV one' '1200:MKV two' '1600:MKV three' \
        || { echo "could not build the MKV fixture"; return 1; }

    local hold wrapper stub_pid waited container
    local -a wrappers=() stubs=()
    for container in mp4 mkv; do
        hold="$d/hold.$container"
        VIEWER_STUB_LOG="$d/viewer.$container" STUB_HOLD="$hold" \
            "$kit/daily_chapters.sh" edit "$d/day.$container" \
            >"$d/out.$container" 2>&1 &
        wrappers+=( "$!" )
    done
    for container in mp4 mkv; do
        hold="$d/hold.$container"
        waited=0
        while [[ ! -s $hold ]]; do
            sleep 0.1
            (( ++waited < 600 )) || { echo "the $container session never opened"; return 1; }
        done
        read -r wrapper stub_pid <"$hold"
        stubs+=( "$stub_pid" )
    done
    for stub_pid in "${stubs[@]}"; do pkill -9 -P "$stub_pid" 2>/dev/null; done
    kill -9 "${wrappers[@]}" "${stubs[@]}" 2>/dev/null
    wait "${wrappers[@]}" 2>/dev/null

    # SIGKILL marks a process for death; it does not wait for it to exit, and
    # the session lock lives until the last process holding an inherited
    # descriptor has actually exited. The stubs and their children are not this
    # shell's children, so `wait` above cannot cover them -- and a recovery
    # attempted before they are gone is refused for a correct reason, which
    # would look like a defect in the locking rather than in this test.
    #
    # So wait on the lock itself, in the same place the session takes it, and
    # bounded. Acquiring it proves no conflicting lock remains -- not that every
    # session process has exited, since one could survive having closed its
    # descriptor -- and no conflicting lock is exactly the condition the
    # recovery below needs. The probe descriptor is closed again immediately so
    # that recovery can take it, and the lock file is left in place: unlinking
    # it would let a later process lock a different inode by the same name and
    # defeat the exclusion entirely.
    #
    # 200 tries at 0.05s is a nominal 10s ceiling; command overhead makes the
    # real bound slightly longer, which is fine for a bound whose only job is to
    # fail with evidence rather than hang.
    local container lock_file lock_fd waited_lock
    for container in mp4 mkv; do
        lock_file="$d/day.$container.daily-chapters-recovery.annotations/session.lock"
        [[ -e $lock_file ]] || continue
        waited_lock=0
        until lock_fd=""; exec {lock_fd}>>"$lock_file" \
              && flock -n "$lock_fd" 2>/dev/null; do
            [[ -z $lock_fd ]] || { exec {lock_fd}>&-; lock_fd=""; }
            sleep 0.05
            if (( ++waited_lock >= 200 )); then
                echo "the $container session lock was still held 10s after SIGKILL;" \
                     "processes still holding it:"
                fuser -v "$lock_file" 2>&1 | sed 's/^/    /'
                return 1
            fi
        done
        exec {lock_fd}>&-
    done

    local mp4_recovery="$d/day.mp4.daily-chapters-recovery.annotations"
    local mkv_recovery="$d/day.mkv.daily-chapters-recovery.annotations"
    [[ -d $mp4_recovery && -d $mkv_recovery ]] \
        || { echo "the two containers shared or lost a recovery directory"; return 1; }
    [[ $(readlink -f -- "$d/day.mp4.daily-chapters-recovery.mp4") == "$mp4" && \
       $(readlink -f -- "$d/day.mkv.daily-chapters-recovery.mkv") == "$mkv" ]] \
        || { echo "a recovery symlink points at the wrong container"; return 1; }
    # Each sidecar must hold its own timeline: the MKV fixture has three marks
    # and the MP4 two, so a crossed sidecar cannot go unnoticed.
    [[ $(grep -c $'^[0-9]' "$mp4_recovery/chapters_raw.tsv") == 2 && \
       $(grep -c $'^[0-9]' "$mkv_recovery/chapters_raw.tsv") == 3 ]] \
        || { echo "the recoveries were crossed between containers"; return 1; }

    local out
    out=$(VIEWER_STUB_LOG="$d/viewer.mp4.apply" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$mp4" 2>&1) \
        || { echo "the MP4 recovery could not be applied: $out"; return 1; }
    [[ $(chapter_rows "$mp4") == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "the MP4 received the wrong chapters"; return 1; }
    [[ -d $mkv_recovery ]] \
        || { echo "applying the MP4 recovery removed the MKV's pending recovery"; return 1; }
    out=$(VIEWER_STUB_LOG="$d/viewer.mkv.apply" timeout 120 \
        "$kit/daily_chapters.sh" edit --yes "$mkv" 2>&1) \
        || { echo "the MKV recovery could not be applied: $out"; return 1; }
    [[ $(chapter_rows "$mkv") == $'0.000|Scene 1\n1.200|Scene 2\n1.600|Scene 3' ]] \
        || { echo "the MKV received the wrong chapters"; return 1; }
    [[ ! -e $mp4_recovery && ! -e $mkv_recovery ]] \
        || { echo "a recovery outlived its verified application"; return 1; }
}

# Failing before the sidecar exists is not a session at risk. Announcing
# endangered work there teaches the operator to ignore the warning that matters,
# and holding the temporary directory open leaks one per attempt.
t_daily_chapters_no_recovery_before_session() {
    local d; d=$(workdir daily_chapters_readonly progressive.mp4 progressive.mkv)
    local kit="$d/toolkit"
    daily_chapters_toolkit "$kit"
    local archive="$d/archive"
    mkdir -p "$archive"
    embed_chapters "$d/progressive.mp4" "$archive/frozen.mp4" '0:One' '1000:Two' \
        || { echo "could not build the fixture"; return 1; }
    local scratch="$d/scratch"
    mkdir -p "$scratch"
    chmod a-w "$archive"

    local out rc
    out=$(VIEWER_STUB_LOG="$d/viewer" TMPDIR="$scratch" timeout 120 \
        "$kit/daily_chapters.sh" edit "$archive/frozen.mp4" 2>&1); rc=$?
    chmod u+w "$archive"
    (( rc != 0 )) || { echo "an unwritable media directory was accepted"; return 1; }
    grep -qF 'the directory holding the video must be writable' <<<"$out" \
        || { echo "the refusal did not name the writability requirement: $out"; return 1; }
    grep -qF 'Live chapter recovery is incomplete' <<<"$out" \
        && { echo "a failure before any edit claimed work was endangered: $out"; return 1; }
    grep -qF 'Temporary working files retained' <<<"$out" \
        && { echo "a failure before any edit retained working files: $out"; return 1; }
    local leaked
    leaked=$(find "$scratch" -maxdepth 1 -name 'daily_chapters.*' | wc -l)
    (( leaked == 0 )) || { echo "$leaked temporary directories leaked"; return 1; }

    # MKV is modified in place, unlike MP4. Its own write permission must be
    # rejected before the viewer opens, even when its directory is writable.
    local readonly_mkv="$d/readonly.mkv"
    cp -- "$d/progressive.mkv" "$readonly_mkv"
    chmod a-w "$readonly_mkv"
    out=$(VIEWER_STUB_LOG="$d/viewer.readonly-mkv" TMPDIR="$scratch" timeout 120 \
        "$kit/daily_chapters.sh" edit "$readonly_mkv" 2>&1); rc=$?
    chmod u+w "$readonly_mkv"
    (( rc != 0 )) || { echo "a read-only MKV was accepted for editing"; return 1; }
    grep -qF 'MKV is not writable' <<<"$out" \
        || { echo "the MKV refusal did not explain the permission problem: $out"; return 1; }
    [[ ! -e "$d/viewer.readonly-mkv" ]] \
        || { echo "the viewer opened before MKV writability was checked"; return 1; }
    [[ ! -e "$readonly_mkv.daily-chapters-recovery.annotations" && \
       ! -e "$readonly_mkv.daily-chapters-recovery.mkv" ]] \
        || { echo "a refused read-only MKV left a recovery sidecar"; return 1; }
    leaked=$(find "$scratch" -maxdepth 1 -name 'daily_chapters.*' | wc -l)
    (( leaked == 0 )) || { echo "$leaked temporary directories leaked after the MKV refusal"; return 1; }

    # A failure after mkdir but before the viewer opens is equally unable to
    # contain user work. Force chapter extraction to fail after the recovery
    # directory has been created and require this invocation's partial
    # sidecar to be removed. A pre-existing incomplete recovery is covered by
    # the edit test and remains protected instead of being mistaken for ours.
    local real_ffprobe bin="$d/bin"
    real_ffprobe=$(command -v ffprobe)
    mkdir -p "$bin"
    cat >"$bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" -show_chapters "* ]]; then
    printf 'show_chapters\n' >>"$FFPROBE_STUB_LOG"
    printf 'forced chapter extraction failure\n' >&2
    exit 1
fi
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$bin/ffprobe"
    local broken="$d/broken.mp4"
    local probe_log="$d/ffprobe-extraction-failure"
    cp -- "$d/progressive.mp4" "$broken"
    out=$(PATH="$bin:$PATH" REAL_FFPROBE="$real_ffprobe" \
        FFPROBE_STUB_LOG="$probe_log" \
        VIEWER_STUB_LOG="$d/viewer.extract-failure" TMPDIR="$scratch" \
        timeout 120 "$kit/daily_chapters.sh" edit "$broken" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a forced chapter-extraction failure was accepted"; return 1; }
    [[ $(<"$probe_log") == show_chapters ]] \
        || { echo "the extraction failure did not reach the intended point: $out"; return 1; }
    [[ ! -e "$broken.daily-chapters-recovery.annotations" && \
       ! -e "$broken.daily-chapters-recovery.mp4" ]] \
        || { echo "a pre-viewer extraction failure left a partial recovery"; return 1; }
    grep -qE 'Live chapter recovery is incomplete|Temporary working files retained' <<<"$out" \
        && { echo "an extraction failure was reported as endangered work: $out"; return 1; }
    leaked=$(find "$scratch" -maxdepth 1 -name 'daily_chapters.*' | wc -l)
    (( leaked == 0 )) || { echo "$leaked temporary directories leaked after extraction failure"; return 1; }

    # The other half of that distinction, and the half that protects real work:
    # a recovery this invocation did not create is never ours to tidy, however
    # incomplete it looks. It may be all that remains of an earlier session that
    # died mid-extraction, so the tool must refuse and leave it exactly as found.
    local stale="$d/stale.mp4" stale_dir stale_sum
    cp -- "$d/progressive.mp4" "$stale"
    stale_dir="$stale.daily-chapters-recovery.annotations"
    mkdir -p "$stale_dir"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tHalf-written work\n' \
        >"$stale_dir/chapters_raw.tsv"
    stale_sum=$(sha256sum <"$stale_dir/chapters_raw.tsv")
    out=$(VIEWER_STUB_LOG="$d/viewer.stale" TMPDIR="$scratch" timeout 120 \
        "$kit/daily_chapters.sh" edit "$stale" 2>&1); rc=$?
    (( rc != 0 )) || { echo "an incomplete pre-existing recovery was silently resumed"; return 1; }
    grep -qF 'Incomplete chapter recovery exists' <<<"$out" \
        || { echo "an incomplete pre-existing recovery was not reported: $out"; return 1; }
    # Recovering from a state the tool created must not require reading the
    # script: both artifacts are named, and neither is removed for the operator.
    grep -qF "  directory: $stale_dir" <<<"$out" \
        || { echo "the refusal did not name the recovery directory: $out"; return 1; }
    grep -qF "  symlink:   $stale.daily-chapters-recovery.mp4" <<<"$out" \
        || { echo "the refusal did not name the recovery media symlink: $out"; return 1; }
    grep -qF 'remove that' <<<"$out" \
        || { echo "the refusal did not say what to do next: $out"; return 1; }
    [[ -f "$stale_dir/chapters_raw.tsv" && \
       $(sha256sum <"$stale_dir/chapters_raw.tsv") == "$stale_sum" ]] \
        || { echo "a pre-existing incomplete recovery was removed or altered"; return 1; }
    leaked=$(find "$scratch" -maxdepth 1 -name 'daily_chapters.*' | wc -l)
    (( leaked == 0 )) || { echo "$leaked temporary directories leaked after refusing a stale recovery"; return 1; }
}

# A command that fails under set -e, rather than a die, ends daily_chapters.sh
# inside main(). Once the session is live its EXIT trap must still keep the
# edited recovery, say how to apply it, remove the verification scratch and
# end with the failed command's status.
t_daily_chapters_failure_in_live_session() {
    local d; d=$(workdir daily_chapters_live_failure progressive.mp4)
    local kit="$d/toolkit" log="$d/viewer-calls" bin="$d/bin" scratch="$d/scratch"
    daily_chapters_toolkit "$kit"
    mkdir -p "$bin" "$scratch"
    local video="$d/video.mp4"
    embed_chapters "$d/progressive.mp4" "$video" '0:One' '1000:Two' \
        || { echo "could not build a chaptered fixture"; return 1; }
    # Once the viewer has saved its edits, the stream check before they are
    # applied fails, as a probe of a file that has gone away would.
    local real_ffprobe; real_ffprobe=$(command -v ffprobe)
    cat >"$bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
if [[ -e $VIEWER_STUB_LOG.handed && " $* " == *" stream=codec_type "* ]]; then
    exit 7
fi
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$bin/ffprobe"
    local out rc
    out=$(PATH="$bin:$PATH" REAL_FFPROBE="$real_ffprobe" VIEWER_STUB_LOG="$log" \
        TMPDIR="$scratch" timeout 120 "$kit/daily_chapters.sh" edit --yes "$video" 2>&1); rc=$?
    (( rc == 7 )) \
        || { echo "the failed command did not end the edit with its status 7 (exit $rc): $out"; return 1; }
    local recovery="$video.daily-chapters-recovery.annotations"
    [[ -f $recovery/original.tsv && -f $recovery/chapters_raw.tsv && -f $recovery/chapters.txt ]] \
        || { echo "the edited recovery was not kept: $out"; return 1; }
    grep -qF 'Scene 1' "$recovery/chapters_raw.tsv" \
        || { echo "the kept recovery lost the viewer's edits"; return 1; }
    grep -qF "Edited chapters preserved for recovery: $recovery" <<<"$out" \
        || { echo "the kept recovery was not reported: $out"; return 1; }
    [[ -z $(find "$scratch" -mindepth 1 -maxdepth 1 -name 'daily_chapters.*' -print -quit) ]] \
        || { echo "the verification scratch was not removed"; return 1; }
    # The printed command is the user's way back, so it has to work as printed.
    local apply
    apply=$(sed -n '/^To apply this recovery later:$/{n;p;q}' <<<"$out")
    [[ -n $apply ]] || { echo "no command to apply the recovery was printed: $out"; return 1; }
    out=$(bash -c "$apply" 2>&1) \
        || { echo "the printed recovery command failed: $apply: $out"; return 1; }
    local rows; rows=$(chapter_rows "$video")
    [[ $rows == $'0.000|Scene 1\n1.000|Scene 2' ]] \
        || { echo "the printed recovery command did not apply the edits: $rows"; return 1; }
}

# A pending recovery is durable by design and can outlive the session that made
# it, so it sits in the collection while other batch tools run over the same
# directories. The symlink is a second name for a video already in their lists.
t_recovery_artifacts_ignored_by_batch_tools() {
    local d; d=$(workdir recovery_artifacts_batch progressive.mp4)
    local targets="$d/targets" annotations="$d/annotations"
    mkdir -p "$targets" "$annotations"
    cp -- "$d/progressive.mp4" "$d/real.mp4"
    ln -s -- "$d/real.mp4" "$targets/real.mp4.daily-chapters-recovery.mp4"

    # hi8dv_batch_apply_chapters.sh must not adopt the symlink as a target. It
    # has no annotation set of its own, so an unfiltered glob aborts the batch.
    local out rc
    out=$(timeout 60 "$ROOT/chapters/hi8dv_batch_apply_chapters.sh" \
        --target-dir "$targets" --annotations-root "$annotations" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a directory of only recovery symlinks was accepted"; return 1; }
    grep -qF 'No MP4 or MKV files found' <<<"$out" \
        || { echo "hi8dv treated a recovery symlink as a target video: $out"; return 1; }

    # Nor may a pending recovery directory be reported as a skipped annotation
    # set: it belongs to one interrupted edit, not to the DV annotations.
    mkdir -p "$annotations/real.mp4.daily-chapters-recovery.annotations"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Pending\n' \
        >"$annotations/real.mp4.daily-chapters-recovery.annotations/chapters.txt"
    cp -- "$d/progressive.mp4" "$targets/orphan.mp4"
    out=$(timeout 60 "$ROOT/chapters/hi8dv_batch_apply_chapters.sh" \
        --target-dir "$targets" --annotations-root "$annotations" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a target with no annotations was accepted"; return 1; }
    grep -qF 'daily-chapters-recovery' <<<"$out" \
        && { echo "hi8dv reported a pending recovery as an annotation set: $out"; return 1; }

    # The chapter index follows symlinks through is_file(), so an unguarded
    # pending recovery lists the same video twice under two names.
    local index="$d/index"
    mkdir -p "$index"
    cp -- "$d/progressive.mp4" "$index/day.mp4"
    ln -s -- "$index/day.mp4" "$index/day.mp4.daily-chapters-recovery.mp4"
    out=$(timeout 120 python3 "$ROOT/chapters/generate_video_chapter_index.py" \
        "$index" --output "$d/index.txt" 2>&1) \
        || { echo "the chapter index failed: $out"; return 1; }
    (( $(grep -c 'daily-chapters-recovery' "$d/index.txt") == 0 )) \
        || { echo "the chapter index listed a pending recovery symlink"; return 1; }
    (( $(grep -c '^day\.mp4' "$d/index.txt") == 1 )) \
        || { echo "the chapter index listed one video twice: $(<"$d/index.txt")"; return 1; }

    # check_daily_distribution.sh uses find -L, which resolves the symlink into
    # a second regular file for the day and doubles the day's output count.
    local outputs="$d/outputs" sources="$d/sources"
    mkdir -p "$outputs" "$sources/20080709"
    cp -- "$d/progressive.mp4" "$outputs/20080709.mp4"
    cp -- "$d/progressive.mp4" "$sources/20080709/dv.001.avi"
    ln -s -- "$outputs/20080709.mp4" "$outputs/20080709.mp4.daily-chapters-recovery.mp4"
    out=$(timeout 300 "$ROOT/video_processing/check_daily_distribution.sh" \
        --kind dv --input-root "$sources" --output-root "$outputs" \
        --day 20080709 2>&1); rc=$?
    # Prove the day was actually examined. An assertion on output the tool never
    # produced would pass for a usage error just as happily, so exit 2 -- usage
    # or configuration -- is a test defect rather than a finding about outputs.
    (( rc != 2 )) \
        || { echo "the distribution check was misconfigured by this test: $out"; return 1; }
    grep -qF '20080709' <<<"$out" \
        || { echo "the distribution check never examined the day: $out"; return 1; }
    grep -qF 'daily-chapters-recovery' <<<"$out" \
        && { echo "the distribution check counted a pending recovery symlink: $out"; return 1; }

    # The two chapter-apply entry points glob the enhanced directory for a
    # target. Offering the recovery symlink would write chapters through a
    # second name for a video whose own pending edits are still unapplied. With
    # only the symlink present, a guarded glob has no candidate at all.
    local applydir="$d/apply" annotations_stem="$d/day.annotations"
    mkdir -p "$applydir" "$annotations_stem"
    ln -s -- "$d/real.mp4" "$applydir/day.mp4.daily-chapters-recovery.mp4"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOne\n' \
        >"$annotations_stem/chapters_raw.tsv"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=One\n' \
        >"$annotations_stem/chapters.txt"
    out=$(timeout 60 "$ROOT/chapters/chapters.sh" apply --dir "$d" \
        --enhanced-dir "$applydir" day </dev/null 2>&1); rc=$?
    (( rc != 0 )) \
        || { echo "chapters.sh apply adopted a recovery symlink as its target: $out"; return 1; }
    grep -qF 'no MKV or MP4 matching day' <<<"$out" \
        || { echo "chapters.sh apply did not exclude the recovery symlink: $out"; return 1; }

    # fix_enhanced_audio_sync.sh --batch globs the same directories.
    local batch="$d/batch"
    mkdir -p "$batch"
    ln -s -- "$d/real.mp4" "$batch/real.mp4.daily-chapters-recovery.mp4"
    out=$(timeout 60 "$ROOT/fix_enhanced_audio_sync.sh" --batch "$batch" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a batch of only recovery symlinks was accepted"; return 1; }
    grep -qF 'no candidate .mp4 files' <<<"$out" \
        || { echo "audio sync treated a recovery symlink as an enhanced video: $out"; return 1; }
}

# copy and compare read two finished videos. compare must change neither, and
# copy must refuse a target whose timeline cannot be the same recording unless
# that judgement is explicitly overridden.
t_daily_chapters_copy_compare() {
    local d; d=$(workdir daily_chapters_transfer progressive.mp4 progressive.mkv)
    local source="$d/source.mp4" target="$d/target.mkv"
    embed_chapters "$d/progressive.mp4" "$source" '0:Opening' '1000:Cake' \
        || { echo "could not build the source"; return 1; }
    embed_chapters "$d/progressive.mkv" "$target" '0:Old one' '1200:Old two' \
        || { echo "could not build the target"; return 1; }

    local source_sum target_sum out
    source_sum=$(sha256sum <"$source"); target_sum=$(sha256sum <"$target")

    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" compare "$source" "$target" 2>&1) \
        || { echo "compare failed: $out"; return 1; }
    grep -q 'Chapters:  2 / 2' <<<"$out" || { echo "compare miscounted: $out"; return 1; }
    grep -q '+0.200s' <<<"$out" || { echo "compare did not report the time delta: $out"; return 1; }
    grep -qF 'Cake | Old two' <<<"$out" || { echo "compare did not pair differing titles: $out"; return 1; }
    [[ $(sha256sum <"$source") == "$source_sum" && $(sha256sum <"$target") == "$target_sum" ]] \
        || { echo "compare modified a file"; return 1; }

    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --dry-run "$source" "$target" 2>&1) \
        || { echo "copy --dry-run failed: $out"; return 1; }
    grep -q 'Chapter transfer plan' <<<"$out" || { echo "no transfer plan: $out"; return 1; }
    [[ $(sha256sum <"$target") == "$target_sum" ]] || { echo "copy --dry-run modified the target"; return 1; }

    local before; before=$(vhash "$target")
    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --yes "$source" "$target" 2>&1) \
        || { echo "copy failed: $out"; return 1; }
    local rows; rows=$(chapter_rows "$target")
    [[ $rows == $'0.000|Opening\n1.000|Cake' ]] \
        || { echo "the source chapters were not transferred: $rows"; return 1; }
    [[ $(vhash "$target") == "$before" ]] \
        || { echo "video packets changed: a chapter transfer re-encoded the target"; return 1; }
    [[ $(sha256sum <"$source") == "$source_sum" ]] || { echo "copy modified its source"; return 1; }

    # A target of a different length is not the same recording. Refuse it, and
    # leave it alone, until the operator says otherwise.
    local long="$d/long.mkv"
    printf "file '%s'\nfile '%s'\n" "$d/progressive.mkv" "$d/progressive.mkv" >"$d/concat.txt"
    ffmpeg -hide_banner -nostdin -v error -y -f concat -safe 0 -i "$d/concat.txt" \
        -c copy "$long" || { echo "could not build a longer target"; return 1; }
    local long_sum rc; long_sum=$(sha256sum <"$long")
    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --yes "$source" "$long" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a target of a different duration was accepted"; return 1; }
    grep -q 'exceeds' <<<"$out" || { echo "the duration refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$long") == "$long_sum" ]] || { echo "a refused copy changed the target"; return 1; }

    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --force --yes "$source" "$long" 2>&1) \
        || { echo "--force did not override the duration check: $out"; return 1; }
    rows=$(chapter_rows "$long")
    [[ $rows == $'0.000|Opening\n1.000|Cake' ]] \
        || { echo "--force did not transfer the chapters: $rows"; return 1; }

    # A source with nothing to transfer must not empty the target's chapters.
    local kept; kept=$(chapter_rows "$target")
    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --yes "$d/progressive.mp4" "$target" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a source with no chapters was accepted"; return 1; }
    grep -q 'no embedded chapters' <<<"$out" || { echo "the empty-source refusal did not explain itself: $out"; return 1; }
    [[ $(chapter_rows "$target") == "$kept" ]] || { echo "a refused copy changed the target's chapters"; return 1; }
}

# Chapters are written by one implementation for the whole toolkit: the shared
# apply command, MP4Box for MP4 and mkvpropedit for MKV. This tool must hand
# the file over rather than write chapter metadata a second way, which is how
# it drifted into dropping streams the shared writer preserves.
t_daily_chapters_streams_preserved() {
    local d; d=$(workdir daily_chapters_streams progressive.mp4)
    local source="$d/source.mp4" target="$d/target.mp4"
    embed_chapters "$d/progressive.mp4" "$source" '0:Opening' '1000:Cake' \
        || { echo "could not build the source"; return 1; }

    # A target with everything a naive rewrite loses: a second audio track
    # (digitally silent), a subtitle track, more chapters than are arriving,
    # so a carried-forward chapter track would be visible, and colour labels,
    # set in the copied H.264 stream itself.
    printf '1\n00:00:00,000 --> 00:00:01,000\ncaption\n\n' >"$d/subs.srt"
    ffmpeg -hide_banner -nostdin -v error -y -i "$d/progressive.mp4" \
        -f lavfi -t 2 -i anullsrc=r=48000:cl=stereo -i "$d/subs.srt" \
        -map 0:v:0 -map 0:a:0 -map 1:a:0 -map 2:s:0 \
        -c:v copy -bsf:v h264_metadata=colour_primaries=6:transfer_characteristics=6:matrix_coefficients=6 \
        -c:a:0 copy -c:a:1 aac -c:s mov_text "$d/layered.mp4" \
        || { echo "could not build a multi-track target"; return 1; }
    embed_chapters "$d/layered.mp4" "$target" '0:Old one' '500:Old two' '1200:Old three' \
        || { echo "could not chapter the multi-track target"; return 1; }

    local kinds; kinds=$(stream_kinds "$target")
    [[ $kinds == 'video audio audio subtitle data' ]] \
        || { echo "the prepared target has an unexpected layout: $kinds"; return 1; }
    local colour; colour=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$target" | paste -sd, -)
    [[ $colour == smpte170m,smpte170m,smpte170m ]] \
        || { echo "the prepared target is not labelled SMPTE 170M: $colour"; return 1; }
    local audible silent
    audible=$(ahash "$target" 0); silent=$(ahash "$target" 1)
    [[ -n $audible && -n $silent ]] || { echo "could not hash the audio tracks"; return 1; }

    local out
    out=$(timeout 120 "$ROOT/chapters/daily_chapters.sh" copy --yes "$source" "$target" 2>&1) \
        || { echo "copy failed: $out"; return 1; }

    # The shared writer's own validation line is the proof that this tool
    # delegated rather than writing chapter metadata itself.
    grep -q 'Validating remuxed MP4 before replacing the original' <<<"$out" \
        || { echo "chapters were not written by the shared apply command: $out"; return 1; }
    grep -q 'Streams:         1 video, 2 audio, 2 other' <<<"$out" \
        || { echo "the stream layout was not reported: $out"; return 1; }
    grep -q 'Silent audio:    track 2' <<<"$out" \
        || { echo "the silent track was not named: $out"; return 1; }

    # Every media stream survives, byte for byte, including the silent track:
    # naming it is the whole intervention, removing it is not this tool's job.
    kinds=$(stream_kinds "$target")
    [[ $kinds == 'video audio audio subtitle' ]] \
        || { echo "the rewrite did not preserve every media stream: $kinds"; return 1; }
    [[ $(ahash "$target" 0) == "$audible" && $(ahash "$target" 1) == "$silent" ]] \
        || { echo "an audio track was re-encoded or reordered"; return 1; }
    colour=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_space,color_transfer,color_primaries \
        -of default=nw=1:nk=1 "$target" | paste -sd, -)
    [[ $colour == smpte170m,smpte170m,smpte170m ]] \
        || { echo "the chapter rewrite lost the colour labels: $colour"; return 1; }
    local rows; rows=$(chapter_rows "$target")
    [[ $rows == $'0.000|Opening\n1.000|Cake' ]] \
        || { echo "chapters were not transferred: $rows"; return 1; }

    # An ordinary single-audio file has nothing to choose between, so the
    # silence scan -- a full audio decode -- must not run at all.
    embed_chapters "$d/progressive.mp4" "$d/plain.mp4" '0:Old one' '500:Old two' '1200:Old three' \
        || { echo "could not build a single-audio target"; return 1; }
    out=$(timeout 120 "$ROOT/chapters/daily_chapters.sh" copy --yes "$source" "$d/plain.mp4" 2>&1) \
        || { echo "single-audio copy failed: $out"; return 1; }
    grep -q 'Streams:         1 video, 1 audio' <<<"$out" \
        || { echo "the single-audio layout was not reported: $out"; return 1; }
    grep -q 'Silent audio' <<<"$out" \
        && { echo "a single-audio file was scanned for silence"; return 1; }

    # A file with no video is not something this tool should rewrite at all.
    ffmpeg -hide_banner -nostdin -v error -y -i "$d/progressive.mp4" -map 0:a:0 \
        -c copy "$d/audio_only.mp4" || { echo "could not build an audio-only file"; return 1; }
    local sum rc; sum=$(sha256sum <"$d/audio_only.mp4")
    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --yes \
        "$source" "$d/audio_only.mp4" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a file with no video stream was accepted"; return 1; }
    grep -q 'no video stream' <<<"$out" || { echo "the refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$d/audio_only.mp4") == "$sum" ]] \
        || { echo "a refused copy changed the file"; return 1; }

    out=$(timeout 60 "$ROOT/chapters/daily_chapters.sh" copy --silence-threshold loud \
        "$source" "$target" 2>&1); rc=$?
    (( rc == 2 )) || { echo "a non-numeric silence threshold exited $rc, expected 2"; return 1; }
    grep -qF -- '--silence-threshold must be a number in dB' <<<"$out" \
        || { echo "the threshold refusal did not explain itself: $out"; return 1; }
}

# ---------------------------------------------------------------- aspect
# fix_sar rewrites container metadata only. The streams must come through
# untouched, the new aspect must actually be readable back, and a second run
# must report the file as already correct -- otherwise a directory can never be
# confirmed clean.
t_fix_sar_metadata_only() {
    local d; d=$(workdir sar progressive.mkv)
    local before after
    before=$(vhash "$d/progressive.mkv")
    local frames_before; frames_before=$(frames "$d/progressive.mkv")
    [[ $(sar "$d/progressive.mkv") == 1:1 ]] \
        || { echo "fixture SAR is not 1:1, so a change would prove nothing"; return 1; }

    # --dry-run must not touch the file.
    python3 "$ROOT/video_processing/fix_sar.py" "$d/progressive.mkv" --sar 8:9 --dry-run \
        >/dev/null 2>&1 || { echo "--dry-run failed"; return 1; }
    [[ $(sar "$d/progressive.mkv") == 1:1 ]] || { echo "--dry-run modified the file"; return 1; }

    python3 "$ROOT/video_processing/fix_sar.py" "$d/progressive.mkv" --sar 8:9 \
        >/dev/null 2>&1 || { echo "fix_sar failed"; return 1; }

    # Matroska stores integer display dimensions, so 320 * 8/9 lands on 284 and
    # reads back as 71:80. Assert the achievable value, not the requested one.
    local got_sar got_dar
    got_sar=$(sar "$d/progressive.mkv"); got_dar=$(dar "$d/progressive.mkv")
    [[ $got_sar == 71:80 ]] || { echo "SAR is $got_sar, expected 71:80"; return 1; }
    [[ $got_dar == 71:60 ]] || { echo "DAR is $got_dar, expected 71:60"; return 1; }

    after=$(vhash "$d/progressive.mkv")
    [[ -n $before && $before == "$after" ]] \
        || { echo "video stream changed: metadata edit re-encoded"; return 1; }
    [[ $(frames "$d/progressive.mkv") == "$frames_before" ]] \
        || { echo "frame count changed"; return 1; }

    # Second run must recognise the file as already correct.
    local again
    again=$(python3 "$ROOT/video_processing/fix_sar.py" "$d/progressive.mkv" --sar 8:9 2>&1)
    grep -q 'Already correct: 1' <<<"$again" \
        || { echo "not idempotent: a second run does not report the file as correct"; return 1; }
}

# The pixel-aspect box of an MP4's first video track, N:D or "unset". Read
# from the boxes, because ffprobe reports the H.264 header's ratio when the
# box is absent.
mp4_pasp() {
    python3 - "$1" <<'PY'
import struct, sys
def boxes(data, start=0):
    while start + 8 <= len(data):
        size, kind = struct.unpack_from(">I4s", data, start); header = 8
        if size == 1:
            size, header = struct.unpack_from(">Q", data, start + 8)[0], 16
        elif size == 0:
            size = len(data) - start
        yield kind, data[start + header:start + size]
        start += size
def kid(data, kind, start=0):
    return next((p for k, p in boxes(data, start) if k == kind), None)
data = open(sys.argv[1], "rb").read()
for kind, trak in boxes(kid(data, b"moov")):
    mdia = kid(trak, b"mdia") if kind == b"trak" else None
    if mdia is None or kid(mdia, b"hdlr")[8:12] != b"vide":
        continue
    entry = next(boxes(kid(kid(kid(mdia, b"minf"), b"stbl"), b"stsd"), 8))[1]
    pasp = kid(entry, b"pasp", 78)  # a visual sample entry's fixed fields take 78 bytes
    print("%d:%d" % struct.unpack(">II", pasp[:8]) if pasp else "unset")
    break
PY
}

# The pixel aspect in each copy of the H.264 sequence header the first picture
# uses -- stored copies first, then any repeated in the first packet -- as N:D
# or "unset", space separated.
h264_sar() {
    ffmpeg -nostdin -v trace -i "$1" -map 0:v:0 -c copy -bsf:v trace_headers \
        -frames:v 1 -f null - 2>&1 | awk '
        BEGIN { n = split("1:1 12:11 10:11 16:11 40:33 24:11 20:11 32:11 80:33 18:11 15:11 64:33 160:99 4:3 3:2 2:1", table, " ") }
        !/^\[trace_headers @/ { next }
        { v = $NF }
        / (vui_parameters_present_flag|aspect_ratio_info_present_flag) / && v == 0 { out = out " unset" }
        / aspect_ratio_idc / { if (v >= 1 && v <= n) out = out " " table[v]; else if (v != 255) out = out " idc" v }
        / sar_width / { w = v }
        / sar_height / { out = out " " w ":" v }
        END { sub(/^ /, "", out); print out }'
}

# The same for every copy of the sequence header in the whole stream: stored
# copies first, then each copy repeated in a packet, wherever it is.
h264_sar_all() {
    ffmpeg -nostdin -v trace -i "$1" -map 0:v:0 -c copy \
        -bsf:v 'filter_units=pass_types=7,trace_headers' -f null - 2>&1 | awk '
        BEGIN { n = split("1:1 12:11 10:11 16:11 40:33 24:11 20:11 32:11 80:33 18:11 15:11 64:33 160:99 4:3 3:2 2:1", table, " ") }
        !/^\[trace_headers @/ { next }
        { v = $NF }
        / (vui_parameters_present_flag|aspect_ratio_info_present_flag) / && v == 0 { out = out " unset" }
        / aspect_ratio_idc / { if (v >= 1 && v <= n) out = out " " table[v]; else if (v != 255) out = out " idc" v }
        / sar_width / { w = v }
        / sar_height / { out = out " " w ":" v }
        END { sub(/^ /, "", out); print out }'
}

# Every packet's stream, timestamps, duration and flags, hashed.
packet_times() {
    ffprobe -v error -show_entries packet=stream_index,pts_time,dts_time,duration_time,flags \
        -of csv=p=0 "$1" 2>/dev/null | sha256sum | cut -d' ' -f1
}

# An MP4 records its pixel aspect twice: in the video track's pixel-aspect box,
# which Chrome reads, and in the H.264 sequence header, which Firefox reads.
# fix_sar must write both and leave every packet, the chapters and the timing
# as they were. A file tagged in only one place is shown at the wrong shape by
# one of those browsers, so it must not be reported as correct. The video track
# need not be track 1. A stream that repeats its header inside the video cannot
# be corrected in place, even when the copies start only part way through; it
# must be refused unchanged, with a command that works. A ratio is reduced to
# lowest terms, and one too large for the header is refused before anything is
# written. When MP4Box's result does not check out, the original is untouched.
t_fix_sar_mp4_both_tags() {
    local d; d=$(workdir sar_mp4 progressive.mp4)
    local tool="$ROOT/video_processing/fix_sar.py" f="$d/chaptered.mp4" out rc sum
    embed_chapters "$d/progressive.mp4" "$f" '0:Opening' '1000:Cake' \
        || { echo "could not build the chaptered fixture"; return 1; }
    [[ $(mp4_pasp "$f") == 1:1 && $(h264_sar "$f") == 1:1 ]] \
        || { echo "fixture is not 1:1 in the box and the header, so a change would prove nothing"; return 1; }
    local video audio chapters times
    video=$(vhash "$f"); audio=$(ahash "$f" 0); chapters=$(chapter_rows "$f"); times=$(packet_times "$f")
    [[ -n $chapters ]] || { echo "fixture has no chapters to protect"; return 1; }

    sum=$(sha256sum <"$f")
    python3 "$tool" "$f" --sar 8:9 --dry-run >/dev/null 2>&1 || { echo "--dry-run failed"; return 1; }
    [[ $(sha256sum <"$f") == "$sum" ]] || { echo "--dry-run modified the file"; return 1; }

    out=$(python3 "$tool" "$f" --sar 8:9 2>&1) || { echo "fix_sar failed: $out"; return 1; }
    [[ $(mp4_pasp "$f") == 8:9 ]] || { echo "pixel-aspect box is $(mp4_pasp "$f"), expected 8:9"; return 1; }
    [[ $(h264_sar "$f") == 8:9 ]] || { echo "H.264 header is $(h264_sar "$f"), expected 8:9"; return 1; }
    [[ $(vhash "$f") == "$video" ]] || { echo "video packets changed"; return 1; }
    [[ $(ahash "$f" 0) == "$audio" ]] || { echo "audio packets changed"; return 1; }
    [[ $(chapter_rows "$f") == "$chapters" ]] || { echo "chapters changed"; return 1; }
    [[ $(packet_times "$f") == "$times" ]] || { echo "packet timing changed"; return 1; }
    out=$(python3 "$tool" "$f" --sar 8:9 2>&1)
    grep -q 'Already correct: 1' <<<"$out" \
        || { echo "not idempotent: a second run does not report the file as correct"; return 1; }

    # Tagged in one place only.
    MP4Box -par 1=8:9 -out "$d/box_only.mp4" "$d/progressive.mp4" >/dev/null 2>&1 \
        || { echo "could not build the box-only fixture"; return 1; }
    ffmpeg -nostdin -v error -i "$d/progressive.mp4" -map 0 -c copy \
        -bsf:v h264_metadata=sample_aspect_ratio=8/9 "$d/header_only.mp4" \
        || { echo "could not build the header-only fixture"; return 1; }
    [[ $(mp4_pasp "$d/box_only.mp4") == 8:9 && $(h264_sar "$d/box_only.mp4") != 8:9 ]] \
        || { echo "box-only fixture is not tagged in the box alone"; return 1; }
    [[ $(mp4_pasp "$d/header_only.mp4") != 8:9 && $(h264_sar "$d/header_only.mp4") == 8:9 ]] \
        || { echo "header-only fixture is not tagged in the header alone"; return 1; }
    local one
    for one in box_only header_only; do
        out=$(python3 "$tool" "$d/$one.mp4" --sar 8:9 2>&1) || { echo "$one: fix_sar failed: $out"; return 1; }
        grep -q 'Already correct: 0' <<<"$out" || { echo "$one was taken for a correct file"; return 1; }
        [[ $(mp4_pasp "$d/$one.mp4") == 8:9 && $(h264_sar "$d/$one.mp4") == 8:9 ]] \
            || { echo "$one: box $(mp4_pasp "$d/$one.mp4"), header $(h264_sar "$d/$one.mp4")"; return 1; }
    done

    # Video in track 2.
    ffmpeg -nostdin -v error -i "$d/progressive.mp4" -map 0:a -map 0:v -c copy "$d/audio_first.mp4" \
        || { echo "could not build the audio-first fixture"; return 1; }
    out=$(python3 "$tool" "$d/audio_first.mp4" --sar 8:9 2>&1) || { echo "audio-first: fix_sar failed: $out"; return 1; }
    [[ $(mp4_pasp "$d/audio_first.mp4") == 8:9 && $(h264_sar "$d/audio_first.mp4") == 8:9 ]] \
        || { echo "audio-first: video track not corrected"; return 1; }

    # A header repeated in the video: refused unchanged; the printed command works.
    local rep="$d/repeated.mp4"
    ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=1' \
        -c:v libx264 -preset ultrafast -x264-params repeat-headers=1 "$rep" \
        || { echo "could not build the repeated-header fixture"; return 1; }
    [[ $(h264_sar "$rep") == '1:1 1:1' ]] \
        || { echo "fixture does not repeat its header in the first packet: $(h264_sar "$rep")"; return 1; }
    sum=$(sha256sum <"$rep")
    out=$(python3 "$tool" "$rep" --sar 8:9 2>&1); rc=$?
    (( rc == 1 )) || { echo "repeated header: exit $rc, expected 1"; return 1; }
    grep -q 'repeats its sequence header' <<<"$out" || { echo "the refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$rep") == "$sum" ]] || { echo "a refused file was changed"; return 1; }
    local -a words
    read -ra words <<<"$(grep -o 'ffmpeg -i IN\.mp4 .* OUT\.mp4' <<<"$out")"
    (( ${#words[@]} > 0 )) || { echo "the refusal printed no command: $out"; return 1; }
    words=("${words[@]/#IN.mp4/$rep}")
    words=("${words[@]/#OUT.mp4/$d/rewritten.mp4}")
    "${words[0]}" -nostdin -v error "${words[@]:1}" || { echo "the printed command failed"; return 1; }
    out=$(python3 "$tool" "$d/rewritten.mp4" --sar 8:9 2>&1) || { echo "rewritten file: fix_sar failed: $out"; return 1; }
    [[ $(mp4_pasp "$d/rewritten.mp4") == 8:9 && $(h264_sar "$d/rewritten.mp4") == '8:9 8:9' ]] \
        || { echo "rewritten file: box $(mp4_pasp "$d/rewritten.mp4"), header $(h264_sar "$d/rewritten.mp4")"; return 1; }

    # Repeated header copies that start only in the second of two joined clips.
    # Joined without the concat demuxer's conversion, the first packet has none.
    ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=2' \
        -c:v libx264 -preset ultrafast -g 30 "$d/plain_part.mp4" \
        || { echo "could not build the first part"; return 1; }
    ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=2' \
        -c:v libx264 -preset ultrafast -g 30 -x264-params repeat-headers=1 "$d/repeat_part.mp4" \
        || { echo "could not build the second part"; return 1; }
    printf "file '%s'\nfile '%s'\n" "$d/plain_part.mp4" "$d/repeat_part.mp4" >"$d/parts.txt"
    local late="$d/late_repeats.mp4"
    ffmpeg -nostdin -v error -f concat -safe 0 -auto_convert 0 -i "$d/parts.txt" -c copy "$late" \
        || { echo "could not join the parts"; return 1; }
    [[ $(h264_sar "$late") == 1:1 && $(h264_sar_all "$late") == '1:1 1:1 1:1' ]] \
        || { echo "fixture: first packet $(h264_sar "$late"), whole stream $(h264_sar_all "$late")"; return 1; }
    sum=$(sha256sum <"$late")
    out=$(python3 "$tool" "$late" --sar 8:9 2>&1); rc=$?
    (( rc == 1 )) || { echo "late repeats: exit $rc, expected 1: $out"; return 1; }
    grep -q 'repeats its sequence header' <<<"$out" || { echo "late repeats: the refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$late") == "$sum" ]] || { echo "late repeats: a refused file was changed"; return 1; }

    # Ratios: reduced to lowest terms; too large for the header, refused untouched.
    cp -- "$d/progressive.mp4" "$d/ratio.mp4"
    sum=$(sha256sum <"$d/ratio.mp4")
    out=$(python3 "$tool" "$d/ratio.mp4" --sar 65536:65537 2>&1); rc=$?
    (( rc == 2 )) || { echo "65536:65537: exit $rc, expected 2: $out"; return 1; }
    grep -q 'cannot be stored in an H.264' <<<"$out" || { echo "65536:65537: refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$d/ratio.mp4") == "$sum" ]] || { echo "65536:65537: the file was changed"; return 1; }
    out=$(python3 "$tool" "$d/ratio.mp4" --sar 131072:147456 2>&1) || { echo "131072:147456 failed: $out"; return 1; }
    aspect_is "$d/ratio.mp4" 8:9 \
        || { echo "131072:147456: box $(mp4_pasp "$d/ratio.mp4"), header $(h264_sar "$d/ratio.mp4"), expected 8:9"; return 1; }

    # An MP4Box whose result does not check out: the original stays as it was.
    # The stub reports success and changes nothing.
    mkdir -p "$d/stub"
    printf '%s\n' '#!/bin/sh' 'exit 0' >"$d/stub/MP4Box"
    chmod +x "$d/stub/MP4Box"
    cp -- "$d/progressive.mp4" "$d/stubbed.mp4"
    sum=$(sha256sum <"$d/stubbed.mp4")
    out=$(PATH="$d/stub:$PATH" python3 "$tool" "$d/stubbed.mp4" --sar 8:9 2>&1); rc=$?
    (( rc == 1 )) || { echo "failed MP4Box result: exit $rc, expected 1: $out"; return 1; }
    grep -q 'the original is unchanged' <<<"$out" || { echo "failed MP4Box result not explained: $out"; return 1; }
    [[ $(sha256sum <"$d/stubbed.mp4") == "$sum" ]] || { echo "failed MP4Box result changed the original"; return 1; }
    [[ -z $(find "$d" -maxdepth 1 -name '*.fix_sar.mp4') ]] || { echo "MP4Box's copy was left behind"; return 1; }

    # A file with two names (hard links): both get the change and stay one file.
    cp -- "$d/progressive.mp4" "$d/linked_a.mp4"
    ln -- "$d/linked_a.mp4" "$d/linked_b.mp4"
    out=$(python3 "$tool" "$d/linked_a.mp4" --sar 8:9 2>&1) || { echo "hard link: fix_sar failed: $out"; return 1; }
    { aspect_is "$d/linked_a.mp4" 8:9 && aspect_is "$d/linked_b.mp4" 8:9; } \
        || { echo "hard link: a $(mp4_pasp "$d/linked_a.mp4")/$(h264_sar "$d/linked_a.mp4"), b $(mp4_pasp "$d/linked_b.mp4")/$(h264_sar "$d/linked_b.mp4")"; return 1; }
    [[ $(stat -c %i -- "$d/linked_a.mp4") == "$(stat -c %i -- "$d/linked_b.mp4")" ]] \
        || { echo "hard link: the two names were split onto separate files"; return 1; }
    grep -q 'other name for this file' <<<"$out" || { echo "hard link: the other name was not mentioned: $out"; return 1; }

    # Failure or interruption during the non-atomic copy-back must identify a
    # complete recovery copy, even when the write itself raises before compare.
    python3 - "$tool" "$d/progressive.mp4" "$d" <<'PY' || return 1
import contextlib
from fractions import Fraction
import importlib.util
import io
import os
from pathlib import Path
import shlex
import shutil
import sys
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("fix_sar_recovery", sys.argv[1])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
fixture, folder = map(Path, sys.argv[2:])
real_copy = shutil.copyfile
for failure in ("write_error", "interrupt", "mismatch"):
    original = folder / f"recovery_{failure} & café's.mp4"
    alias = folder / f"recovery_{failure}_alias.mp4"
    shutil.copy2(fixture, original)
    os.link(original, alias)
    stdout, stderr = io.StringIO(), io.StringIO()

    def partial_copy(source, target, *args, **kwargs):
        if os.fspath(target) != str(original):
            return real_copy(source, target, *args, **kwargs)
        assert str(source) in stderr.getvalue(), "recovery path was not announced before the write"
        assert "Recovery command if the write fails: cp -- " in stderr.getvalue()
        assert "mv would split the hard links" in stderr.getvalue()
        original.write_bytes(b"partial write")
        if failure == "interrupt":
            raise KeyboardInterrupt()
        if failure == "write_error":
            raise OSError("injected disk-write error")
        return target  # success reported but comparison must detect the short write

    with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
        with patch.object(tool.shutil, "copyfile", side_effect=partial_copy):
            try:
                tool.fix_sar(str(original), "8:9")
            except BaseException as exc:
                caught = exc
            else:
                raise AssertionError(f"{failure}: failed copy-back reported success")
    assert isinstance(caught, KeyboardInterrupt if failure == "interrupt" else RuntimeError)
    retained = list(folder.glob(f".{original.name}.*.fix_sar.mp4"))
    assert len(retained) == 1, f"{failure}: complete recovery copy not retained"
    message = stderr.getvalue() if failure == "interrupt" else str(caught)
    assert str(retained[0]) in message, f"{failure}: recovery path missing from failure diagnostic"
    assert "may be incomplete" in message and "copy its contents" in message, message
    assert "mv would split the hard links" in message, message
    assert original.stat().st_ino == alias.stat().st_ino, "failure split the hard links"
    assert original.read_bytes() == alias.read_bytes() == b"partial write"
    aspect = tool.mp4_aspect(str(retained[0]))
    assert tool.mp4_aspect_matches(aspect, Fraction(8, 9)), "recovery copy is not correctly tagged"
    commands = [line.strip() for line in message.splitlines() if line.strip().startswith("cp -- ")]
    assert len(commands) == 1, "failure message must supply one runnable recovery command"
    command = shlex.split(commands[0])
    assert command == ["cp", "--", str(retained[0]), str(original)], command
    tool.subprocess.run(command, check=True)
    assert original.stat().st_ino == alias.stat().st_ino, "recovery command split the hard links"
    for name in (original, alias):
        assert tool.mp4_aspect_matches(tool.mp4_aspect(str(name)), Fraction(8, 9)), "recovery failed"
PY

    # A source whose ratio cannot be established must not be taken as square.
    # hidden.mkv's 71:80 display size is invisible to ffprobe; with mkvmerge
    # missing or failing, a correctly tagged copy must be left alone. Repeat
    # with square and non-square H.264 headers: ffprobe reports their ratios
    # while still ignoring the container's different display size (DisplayUnit=4).
    untagged_header_mkvs "$d" || { echo "could not build the MKV fixtures"; return 1; }
    ffmpeg -nostdin -v error -i "$d/progressive.mp4" -map 0 -c copy "$d/square_header_hidden.mkv" \
        || { echo "could not build the square-header MKV"; return 1; }
    mkvpropedit -q "$d/square_header_hidden.mkv" --edit track:v1 \
        --set display-width=284 --set display-height=240 --set display-unit=4 \
        || { echo "could not set the hidden display size"; return 1; }
    [[ $(sar "$d/square_header_hidden.mkv") == 1:1 ]] \
        || { echo "square-header fixture does not read 1:1 in ffprobe"; return 1; }
    local header name
    for header in 8:9 32:27; do
        name="header_${header/:/_}_hidden"
        ffmpeg -nostdin -v error -i "$d/progressive.mp4" -map 0 -c copy \
            -bsf:v "h264_metadata=sample_aspect_ratio=${header/:/\/}" "$d/$name.mkv" \
            || { echo "could not build the $header header fixture"; return 1; }
        mkvpropedit -q "$d/$name.mkv" --edit track:v1 \
            --set display-width=284 --set display-height=240 --set display-unit=4 \
            || { echo "could not set the $header fixture display size"; return 1; }
        [[ $(sar "$d/$name.mkv") == "$header" ]] \
            || { echo "$name: ffprobe does not read the conflicting header ratio $header"; return 1; }
    done
    cp -- "$d/untagged.mp4" "$d/tagged_copy.mp4"
    { python3 "$tool" "$d/tagged_copy.mp4" --sar 71:80 >/dev/null 2>&1 && aspect_is "$d/tagged_copy.mp4" 71:80; } \
        || { echo "could not tag the copy 71:80"; return 1; }
    sum=$(sha256sum <"$d/tagged_copy.mp4")
    local nomkv; nomkv=$(path_without "$d/no_mkvmerge" mkvmerge)
    # The earlier MP4Box stub must not mask an erroneous write when testing
    # a failing mkvmerge: that path needs the real MP4Box to expose the bug.
    rm -f -- "$d/stub/MP4Box"
    printf '%s\n' '#!/bin/sh' 'exit 2' >"$d/stub/mkvmerge"
    chmod +x "$d/stub/mkvmerge"
    local source
    for source in hidden square_header_hidden header_8_9_hidden header_32_27_hidden; do
        out=$(PATH=$nomkv python3 "$tool" "$d/tagged_copy.mp4" --source "$d/$source.mkv" 2>&1); rc=$?
        (( rc == 1 )) || { echo "$source, mkvmerge missing: exit $rc, expected 1: $out"; return 1; }
        grep -q 'cannot be established' <<<"$out" || { echo "$source: refusal did not explain itself: $out"; return 1; }
        [[ $(sha256sum <"$d/tagged_copy.mp4") == "$sum" ]] || { echo "$source: missing mkvmerge changed the copy"; return 1; }
        out=$(PATH="$d/stub:$PATH" python3 "$tool" "$d/tagged_copy.mp4" --source "$d/$source.mkv" 2>&1); rc=$?
        (( rc == 1 )) || { echo "$source, mkvmerge failing: exit $rc, expected 1: $out"; return 1; }
        grep -q 'cannot be established' <<<"$out" || { echo "$source: failed probe not explained: $out"; return 1; }
        [[ $(sha256sum <"$d/tagged_copy.mp4") == "$sum" ]] || { echo "$source: failing mkvmerge changed the copy"; return 1; }
        out=$(python3 "$tool" "$d/tagged_copy.mp4" --source "$d/$source.mkv" 2>&1) \
            || { echo "$source, mkvmerge working: fix_sar failed: $out"; return 1; }
        grep -q 'Already correct: 1' <<<"$out" || { echo "$source, mkvmerge working: copy was not taken as correct: $out"; return 1; }
        out=$(python3 "$tool" --check "$d/$source.mkv" 2>&1) \
            || { echo "$source: --check failed: $out"; return 1; }
        grep -q 'SAR        : 71:80' <<<"$out" \
            || { echo "$source: --check did not use the MKV display size: $out"; return 1; }
        grep -q 'DAR        : 71:60' <<<"$out" \
            || { echo "$source: --check reported a DAR inconsistent with its SAR: $out"; return 1; }
    done
}

# A PATH holding every command the current one does except those named, for
# checking what a tool does when one of its dependencies is not installed.
# Earlier PATH entries win, as they would in a lookup.
path_without() {  # path_without <new dir> <command>... ; prints the new dir
    local dir=$1; shift
    mkdir -p -- "$dir"
    local -a entries
    IFS=: read -ra entries <<<"$PATH"
    local i name
    for (( i = ${#entries[@]} - 1; i >= 0; i-- )); do
        [[ -d ${entries[i]} ]] || continue
        find "${entries[i]}" -maxdepth 1 \( -type f -o -type l \) -perm -u+x -print0 \
            | xargs -0 -r ln -sf -t "$dir" 2>/dev/null
    done
    for name in "$@"; do rm -f -- "${dir:?}/$name"; done
    printf '%s\n' "$dir"
}

# encode_distribution_copy must refuse an MKV source up front, before a long
# encode, when mkvmerge is missing: fix_sar.py cannot establish the source's
# pixel aspect without it and would refuse only after the encode.
t_distribution_copy_needs_mkvmerge_for_mkv() {
    local d; d=$(workdir dist_mkvmerge progressive.mkv)
    local nomkv out rc
    nomkv=$(path_without "$d/no_mkvmerge" mkvmerge)
    out=$( cd "$d" && echo y | PATH=$nomkv timeout 60 "$ROOT/video_processing/encode_distribution_copy.sh" \
        --aac progressive.mkv dist.mp4 2>&1 ); rc=$?
    (( rc == 1 )) || { echo "exit $rc, expected 1: $out"; return 1; }
    grep -q 'mkvmerge' <<<"$out" || { echo "the refusal did not name mkvmerge: $out"; return 1; }
    [[ ! -e $d/dist.mp4 ]] || { echo "an output was written before the refusal"; return 1; }
}

# ---------------------------------------------------------------- dv repair
# A frame-level repair must change exactly the frames it was asked to change.
# Checking only that the target frame now matches the donor would pass a tool
# that also corrupted its neighbours, so every frame in the file is compared.
t_dv_replace_frames_exact() {
    local d; d=$(workdir dvrepair ntsc.dv)
    cp -- "$d/ntsc.dv" "$d/donor.dv"
    local size_before; size_before=$(stat -c%s "$d/ntsc.dv")
    local orig_sum; orig_sum=$(sha256sum <"$d/ntsc.dv")

    # Frame 2 is replaced by donor frame 5; the fixture's moving pattern makes
    # those two frames genuinely different, so a no-op would fail.
    [[ $(dvframe "$d/ntsc.dv" 2) != "$(dvframe "$d/ntsc.dv" 5)" ]] \
        || { echo "fixture frames 2 and 5 are identical; the test would prove nothing"; return 1; }

    python3 "$ROOT/dv/dv_replace_frames.py" \
        --original "$d/ntsc.dv" --donor "$d/donor.dv" --output "$d/out.dv" \
        --original-start 2 --original-end 2 --donor-start 5 \
        --mode full-frame --record "$d/record.json" >/dev/null 2>&1 \
        || { echo "dv_replace_frames failed"; return 1; }

    [[ -f $d/out.dv ]] || { echo "no output produced"; return 1; }
    [[ $(stat -c%s "$d/out.dv") == "$size_before" ]] \
        || { echo "output size changed: a raw DV repair must be size-preserving"; return 1; }

    # Exactly one frame may differ, and it must be the requested one.
    local i changed=()
    for ((i = 0; i < size_before / 120000; i++)); do
        [[ $(dvframe "$d/ntsc.dv" "$i") == $(dvframe "$d/out.dv" "$i") ]] || changed+=("$i")
    done
    [[ ${#changed[@]} -eq 1 && ${changed[0]} == 2 ]] \
        || { echo "frames changed: ${changed[*]:-none}, expected exactly frame 2"; return 1; }
    [[ $(dvframe "$d/out.dv" 2) == $(dvframe "$d/ntsc.dv" 5) ]] \
        || { echo "frame 2 does not match donor frame 5"; return 1; }

    # The input is evidence and must survive untouched.
    [[ $(sha256sum <"$d/ntsc.dv") == "$orig_sum" ]] \
        || { echo "the original file was modified"; return 1; }

    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$d/record.json" 2>/dev/null \
        || { echo "provenance record is missing or not valid JSON"; return 1; }
}

# Boundary and refusal cases matter especially for tape repair: an off-by-one
# at either end can alter an adjacent good frame, while a range mismatch can
# silently substitute the wrong moment from the donor capture. Exercise the
# helper directly so its zero-based, inclusive frame contract is unambiguous.
t_dv_replace_frames_edges() {
    local d; d=$(workdir dvrepair_edges ntsc.dv)
    cp -- "$d/ntsc.dv" "$d/donor.dv"
    local helper="$ROOT/dv/dv_replace_frames.py"
    local total; total=$(frames "$d/ntsc.dv")

    # A two-frame repair beginning at frame zero proves both the inclusive
    # multi-frame count and the absence of a negative-prefix corner case.
    python3 "$helper" \
        --original "$d/ntsc.dv" --donor "$d/donor.dv" \
        --output "$d/first.dv" --record "$d/first.json" \
        --original-start 0 --original-end 1 --donor-start 3 \
        --mode full-frame >/dev/null 2>&1 \
        || { echo "multi-frame replacement at the first frame failed"; return 1; }
    [[ $(dvframe "$d/first.dv" 0) == $(dvframe "$d/donor.dv" 3) &&
       $(dvframe "$d/first.dv" 1) == $(dvframe "$d/donor.dv" 4) ]] \
        || { echo "first-boundary replacement did not copy both donor frames"; return 1; }
    [[ $(dvframe "$d/first.dv" 2) == $(dvframe "$d/ntsc.dv" 2) ]] \
        || { echo "first-boundary replacement altered the following good frame"; return 1; }

    # The final frame has a zero-length suffix, a separate boundary in the
    # copy and verification code.
    python3 "$helper" \
        --original "$d/ntsc.dv" --donor "$d/donor.dv" \
        --output "$d/last.dv" --record "$d/last.json" \
        --original-start "$((total - 1))" --original-end "$((total - 1))" \
        --donor-start 2 --mode full-frame >/dev/null 2>&1 \
        || { echo "replacement of the final frame failed"; return 1; }
    [[ $(dvframe "$d/last.dv" "$((total - 1))") == $(dvframe "$d/donor.dv" 2) ]] \
        || { echo "final frame does not match its donor"; return 1; }
    [[ $(dvframe "$d/last.dv" "$((total - 2))") == $(dvframe "$d/ntsc.dv" "$((total - 2))") ]] \
        || { echo "final-frame replacement altered the preceding good frame"; return 1; }

    # Video-only mode must form a hybrid frame: video DIF blocks come from the
    # donor, while audio, subcode, headers, and metadata remain from the
    # original. A whole-frame hash cannot prove that distinction.
    python3 "$helper" \
        --original "$d/ntsc.dv" --donor "$d/donor.dv" \
        --output "$d/video-only.dv" --record "$d/video-only.json" \
        --original-start 2 --original-end 2 --donor-start 5 \
        --mode video-only >/dev/null 2>&1 \
        || { echo "video-only replacement failed"; return 1; }
    python3 - "$d/ntsc.dv" "$d/donor.dv" "$d/video-only.dv" <<'PY'
import sys
FRAME = 120_000
BLOCK = 80
VIDEO = 4

def frame(path, number):
    with open(path, "rb") as stream:
        stream.seek(number * FRAME)
        data = stream.read(FRAME)
    if len(data) != FRAME:
        raise SystemExit("could not read a complete DV frame")
    return data

original = frame(sys.argv[1], 2)
donor = frame(sys.argv[2], 5)
result = frame(sys.argv[3], 2)
video_blocks = other_blocks = 0
for offset in range(0, FRAME, BLOCK):
    section = (original[offset] >> 5) & 7
    expected = donor[offset:offset + BLOCK] if section == VIDEO else original[offset:offset + BLOCK]
    if result[offset:offset + BLOCK] != expected:
        raise SystemExit(f"wrong source for DIF block {offset // BLOCK}, section {section}")
    if section == VIDEO:
        video_blocks += 1
    else:
        other_blocks += 1
if video_blocks != 1350 or not other_blocks:
    raise SystemExit(f"unexpected DIF layout: {video_blocks} video, {other_blocks} other")
PY
    [[ $? -eq 0 ]] || { echo "video-only mode did not preserve non-video DIF blocks"; return 1; }

    # Every invalid range must fail before creating either half of the result.
    local label start end donor_start out rc
    while IFS='|' read -r label start end donor_start; do
        out=$(python3 "$helper" \
            --original "$d/ntsc.dv" --donor "$d/donor.dv" \
            --output "$d/reject-$label.dv" --record "$d/reject-$label.json" \
            --original-start "$start" --original-end "$end" \
            --donor-start "$donor_start" --mode full-frame 2>&1); rc=$?
        (( rc != 0 )) || { echo "$label range was accepted"; return 1; }
        [[ ! -e $d/reject-$label.dv && ! -e $d/reject-$label.json &&
           ! -e $d/reject-$label.dv.partial ]] \
            || { echo "$label range left a partial result"; return 1; }
        grep -qE 'must be >=|outside the file' <<<"$out" \
            || { echo "$label range failed without a range-specific explanation"; return 1; }
    done <<EOF
reversed|4|3|0
negative-original|-1|0|0
past-original|$total|$total|0
negative-donor|0|0|-1
short-donor|0|2|$((total - 2))
EOF

    # PAL raw DV uses 144000-byte frames. The helper deliberately supports
    # NTSC only and must reject PAL rather than treating its bytes as a
    # malformed 120000-byte NTSC sequence.
    ffmpeg -v error -f lavfi -i testsrc2=size=720x576:rate=25 \
        -frames:v 1 -c:v dvvideo -pix_fmt yuv420p -f dv "$d/pal.dv" \
        || { echo "could not generate the one-frame PAL refusal fixture"; return 1; }
    out=$(python3 "$helper" \
        --original "$d/pal.dv" --donor "$d/pal.dv" \
        --output "$d/pal-out.dv" --record "$d/pal.json" \
        --original-start 0 --original-end 0 --donor-start 0 \
        --mode full-frame 2>&1); rc=$?
    (( rc != 0 )) || { echo "PAL DV was incorrectly accepted as NTSC"; return 1; }
    grep -qF 'only raw NTSC DV is supported' <<<"$out" \
        || { echo "PAL refusal did not explain the NTSC-only contract"; return 1; }
    [[ ! -e $d/pal-out.dv && ! -e $d/pal.json && ! -e $d/pal-out.dv.partial ]] \
        || { echo "PAL refusal left a partial result"; return 1; }
}

# ---------------------------------------------------------------- snapping
# NTSC's frame period is 1001/30000 s, so a millisecond-rounded timestamp is
# never exactly on a frame boundary. Three rows exercise the three outcomes:
# a truncation-sized delta that snaps, a delta too large to be truncation that
# must be flagged and left alone, and an unparseable value that must neither
# crash the run nor be silently dropped.
t_chapter_snap_boundaries() {
    local d="$TMPROOT/snap"; mkdir -p "$d"
    local tsv="$d/chapters_raw.tsv"
    {
        printf 'dv_secs\ttimecode\ttitle\n'
        printf '0.234000\t00:00:00;07\tTruncated\n'
        printf '0.520000\t00:00:00;15\tFarOff\n'
        printf 'not-a-number\t00:00:01;00\tBad\n'
    } >"$tsv"
    local original; original=$(cat "$tsv")

    # Dry run is the default and must not write.
    python3 "$ROOT/chapters/snap_chapters_to_frame.py" "$tsv" >/dev/null 2>&1 \
        || { echo "dry run exited non-zero"; return 1; }
    [[ $(cat "$tsv") == "$original" ]] || { echo "the default run modified the file"; return 1; }

    python3 "$ROOT/chapters/snap_chapters_to_frame.py" --apply "$tsv" >/dev/null 2>&1 \
        || { echo "--apply exited non-zero (an unparseable row must not crash it)"; return 1; }

    # Frame 7 is 7 * 1001/30000 = 0.233567 s; 0.234000 is that value truncated.
    grep -qP '^0\.233567\t' "$tsv" || { echo "truncated row was not snapped to 0.233567"; return 1; }
    # 0.520000 is 13.9 ms from the nearest boundary -- too far to be truncation.
    grep -qP '^0\.520000\t' "$tsv" || { echo "far-off row was altered instead of flagged"; return 1; }
    grep -qP '^not-a-number\t' "$tsv" || { echo "unparseable row was dropped"; return 1; }

    # --apply must leave a backup of what it replaced.
    local backup; backup=$(find "$d" -maxdepth 1 -name 'chapters_raw.tsv.bak-*' | head -1)
    [[ -n $backup ]] || { echo "no timestamped backup was written"; return 1; }
    [[ $(cat "$backup") == "$original" ]] || { echo "backup does not match the original"; return 1; }

    # Re-running must find nothing left to do.
    local again
    again=$(python3 "$ROOT/chapters/snap_chapters_to_frame.py" "$tsv" 2>&1) \
        || { echo "second dry run exited non-zero"; return 1; }
    grep -q 'would be corrected' <<<"$again" \
        && { echo "not idempotent: rows still reported as needing correction"; return 1; }
    return 0
}

# ---------------------------------------------------------------- segment cut
# Removing a segment must produce a file that is shorter by the removed span,
# starts on a keyframe, keeps both streams, and decodes end to end. Checking
# duration alone would pass a file whose audio was dropped or whose tail was
# truncated garbage.
t_dvd_remove_segment() {
    local d; d=$(workdir removeseg progressive.mp4)
    local in="$d/progressive.mp4" out="$d/out.mp4"
    local before_dur before_frames in_sum
    before_dur=$(duration "$in"); before_frames=$(frames "$in")
    in_sum=$(sha256sum <"$in")
    [[ -n $(astream "$in") ]] || { echo "fixture has no audio, so stream loss would go unseen"; return 1; }

    timeout 300 "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        -o "$out" --crf 20 --preset ultrafast "$in" 0.5 1.0 \
        </dev/null >/dev/null 2>&1 || { echo "dvd_remove_segment failed"; return 1; }

    [[ -f $out ]] || { echo "no output produced"; return 1; }

    # 0.5 s was removed. Measure the drop against the source rather than a
    # hardcoded bound, so the assertion survives a change of fixture length.
    local dur; dur=$(duration "$out")
    awk -v before="$before_dur" -v after="$dur" \
        'BEGIN { d = before - after; exit !(d > 0.45 && d < 0.55) }' \
        || { echo "duration ${before_dur}s -> ${dur}s; expected a drop of about 0.5s"; return 1; }

    local after_frames; after_frames=$(frames "$out")
    (( after_frames > 0 && after_frames < before_frames )) \
        || { echo "frame count $before_frames -> $after_frames"; return 1; }

    # A cut that does not start on a keyframe leaves an undecodable head.
    local first
    first=$(ffprobe -v error -select_streams v:0 -read_intervals '%+#1' \
        -show_entries frame=key_frame -of default=nw=1:nk=1 "$out" 2>/dev/null | head -1)
    [[ $first == 1 ]] || { echo "output does not start on a keyframe (key_frame=$first)"; return 1; }

    [[ $(vcodec "$out") == h264 ]] || { echo "video codec is $(vcodec "$out")"; return 1; }
    [[ -n $(astream "$out") ]] || { echo "audio stream was dropped"; return 1; }

    # Decode every packet: a file can carry correct metadata and still be broken.
    ffmpeg -v error -xerror -i "$out" -f null - >/dev/null 2>&1 \
        || { echo "output does not decode cleanly"; return 1; }

    [[ -f ${out%.mp4}_remove_segment.log ]] || { echo "no run log written"; return 1; }
    [[ $(sha256sum <"$in") == "$in_sum" ]] || { echo "the input was modified"; return 1; }
}

# --------------------------------------------------------- chapter extraction
# A chaptered MP4 whose chapter marks deliberately do NOT land on keyframes,
# which is the situation the real distribution encodes are in: keyint with
# scene detection, no forced keyframe per mark. Marks at 1.7s and 3.3s sit
# between the half-second keyframes, so every snap assertion below is exercised
# rather than accidentally satisfied by an aligned cut.
make_chaptered_mp4() {  # make_chaptered_mp4 <path>
    local target=$1 dir; dir=$(dirname -- "$target")
    ffmpeg -hide_banner -loglevel error -y \
        -f lavfi -i 'testsrc2=size=320x240:rate=30:duration=6' \
        -f lavfi -i 'sine=frequency=1000:sample_rate=48000:duration=6' \
        -map 0:v:0 -map 1:a:0 -c:v libx264 -preset ultrafast -crf 30 \
        -g 15 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 96k -ac 2 \
        "$dir/plain.mp4" 2>/dev/null || return 1
    printf '%s\n' \
        '00:00:00.000 Opening' \
        '00:00:01.700 Middle' \
        '00:00:03.300 Finale' >"$dir/chapters.txt"
    MP4Box -quiet -add "$dir/plain.mp4" -chap "$dir/chapters.txt" -new "$target" \
        >/dev/null 2>&1 || return 1
    rm -f -- "$dir/plain.mp4"
}

# start_time of chapter N (1-based) in a finished file.
# -show_chapters is deliberately absent: it overrides -show_entries and
# prints every chapter field, so the "title" of a chapter would come back as
# the whole comma-separated row.
chapter_start() { ffprobe -v error -show_entries chapter=start_time \
    -of csv=p=0 "$1" 2>/dev/null | sed -n "${2}p"; }
chapter_title() { ffprobe -v error -show_entries chapter_tags=title \
    -of csv=p=0 "$1" 2>/dev/null | sed -n "${2}p"; }

# The point of the tool is that the extracted file still describes itself: the
# selected chapters must survive, renumbered and rebased to the new start, and
# the copy must be a copy. Duration alone would pass a file with no chapters at
# all, and a chapter count alone would pass one whose marks still carried the
# source timeline and therefore pointed past the end.
t_extract_chapter_range() {
    local d; d=$(workdir extract_range)
    local in="$d/tape.mp4" out="$d/segment.mp4"
    make_chaptered_mp4 "$in" || { echo "could not build the chaptered fixture"; return 1; }
    local in_sum; in_sum=$(sha256sum <"$in")

    "$ROOT/video_processing/extract_chapter_range.sh" \
        --from Middle --to Finale -o "$out" "$in" >/dev/null 2>&1 \
        || { echo "extract_chapter_range failed"; return 1; }
    [[ -f $out ]] || { echo "no output produced"; return 1; }

    # Marks at 1.7s and 3.3s, keyframes every 0.5s: the forward snap must land
    # on 2.0s, so the segment runs 2.0s to the 6.0s end of the source.
    local dur; dur=$(duration "$out")
    awk -v d="$dur" 'BEGIN { exit !(d > 3.9 && d < 4.1) }' \
        || { echo "duration ${dur}s; expected about 4.0s from a 2.0s keyframe start"; return 1; }

    local count
    count=$(ffprobe -v error -show_entries chapter=id -of csv=p=0 "$out" \
        | grep -c . || true)
    (( count == 2 )) || { echo "expected 2 chapters, found $count"; return 1; }
    [[ $(chapter_title "$out" 1) == Middle ]] \
        || { echo "first chapter is $(chapter_title "$out" 1), not Middle"; return 1; }
    [[ $(chapter_title "$out" 2) == Finale ]] \
        || { echo "second chapter is $(chapter_title "$out" 2), not Finale"; return 1; }

    # The first retained chapter names what the segment opens with, so it sits
    # at zero; the second must be rebased by the actual start, not the mark.
    awk -v t="$(chapter_start "$out" 1)" 'BEGIN { exit !(t < 0.001) }' \
        || { echo "first chapter starts at $(chapter_start "$out" 1)s, not 0"; return 1; }
    awk -v t="$(chapter_start "$out" 2)" 'BEGIN { exit !(t > 1.25 && t < 1.35) }' \
        || { echo "second chapter starts at $(chapter_start "$out" 2)s; expected about 1.3s"; return 1; }

    local first
    first=$(ffprobe -v error -select_streams v:0 -read_intervals '%+#1' \
        -show_entries frame=key_frame -of default=nw=1:nk=1 "$out" 2>/dev/null | head -1)
    [[ $first == 1 ]] || { echo "output does not start on a keyframe (key_frame=$first)"; return 1; }

    [[ $(vcodec "$out") == h264 ]] || { echo "video codec is $(vcodec "$out")"; return 1; }
    [[ -n $(astream "$out") ]] || { echo "audio stream was dropped"; return 1; }
    ffmpeg -v error -xerror -i "$out" -f null - >/dev/null 2>&1 \
        || { echo "output does not decode cleanly"; return 1; }

    # The snap is the one number that cannot be recovered from the file later,
    # so the record has to carry it.
    local record="$d/segment.annotations/extract_record.json"
    [[ -f $record ]] || { echo "no extract record written"; return 1; }
    python3 - "$record" <<'PY' || return 1
import json
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))
if record["snap_direction"] != "forward":
    sys.exit("record says snap_direction=%s" % record["snap_direction"])
if not 0.25 < record["snap_distance_secs"] < 0.35:
    sys.exit("record says snap_distance_secs=%s; expected about 0.3"
             % record["snap_distance_secs"])
if record["chapter_titles"] != ["Middle", "Finale"]:
    sys.exit("record lists chapters %r" % (record["chapter_titles"],))
PY

    [[ $(sha256sum <"$in") == "$in_sum" ]] || { echo "the input was modified"; return 1; }
}

t_generate_video_chapter_index() {
    local d; d=$(workdir chapter_index)
    local one="$d/One.mp4" many="$d/Many.mp4" report="$d/INDEX.txt"
    ffmpeg -v error -f lavfi -i color=size=64x48:rate=10:duration=2 \
        -f lavfi -i anullsrc=r=48000:cl=stereo -shortest \
        -c:v libx264 -pix_fmt yuv420p -c:a aac "$one" || return 1
    make_chaptered_mp4 "$many" || return 1
    "$ROOT/chapters/generate_video_chapter_index.py" -o "$report" "$d" \
        >/dev/null || return 1
    grep -q '^One\.mp4$' "$report" \
        || { echo "chapter index omitted the single-chapter video"; return 1; }
    grep -q '^  Duration: 0:00:02$' "$report" \
        || { echo "chapter index omitted or misformatted the video duration"; return 1; }
    ! grep -q 'Chapter 1' "$report" \
        || { echo "chapter index expanded a zero/one-chapter video"; return 1; }
    grep -q '^Many\.mp4$' "$report" \
        || { echo "chapter index omitted the multi-chapter video"; return 1; }
    grep -q 'Opening' "$report" \
        || { echo "chapter index omitted the Opening chapter"; return 1; }
    grep -q 'Middle' "$report" \
        || { echo "chapter index omitted the Middle chapter"; return 1; }
    grep -q 'Finale' "$report" \
        || { echo "chapter index omitted the Finale chapter"; return 1; }
}

# Discontinuous selection must omit intervening chapters while retaining a
# correct, navigable chapter table across the stream-copy join.
t_extract_chapter_ranges_discontinuous() {
    local d; d=$(workdir extract_ranges_discontinuous)
    local in="$d/tape.mp4" out="$d/selected.mp4"
    make_chaptered_mp4 "$in" \
        || { echo "could not build the chaptered fixture"; return 1; }
    local in_sum; in_sum=$(sha256sum <"$in")

    local listed
    listed=$("$ROOT/video_processing/extract_chapter_range.sh" --list \
        --range 1 1 --range 3 3 "$in" 2>&1) \
        || { echo "--list with --range failed: $listed"; return 1; }
    grep -qF Opening <<<"$listed" && grep -qF Middle <<<"$listed" \
        || { echo "--list with --range did not list the source chapters"; return 1; }
    [[ ! -e $out ]] || { echo "--list with --range unexpectedly extracted media"; return 1; }

    "$ROOT/video_processing/extract_chapter_range.sh" \
        --range 1 1 --range 3 3 -o "$out" "$in" >/dev/null 2>&1 \
        || { echo "discontinuous extraction failed"; return 1; }

    local count
    count=$(ffprobe -v error -show_entries chapter=id -of csv=p=0 "$out" |
        grep -c . || true)
    (( count == 2 )) || { echo "expected 2 chapters, found $count"; return 1; }
    [[ $(chapter_title "$out" 1) == Opening ]] \
        || { echo "first chapter is not Opening"; return 1; }
    [[ $(chapter_title "$out" 2) == Finale ]] \
        || { echo "second chapter is not Finale"; return 1; }
    ! ffprobe -v error -show_entries chapter_tags=title -of csv=p=0 "$out" |
        grep -qF Middle || { echo "omitted chapter Middle survived"; return 1; }
    awk -v t="$(chapter_start "$out" 1)" 'BEGIN { exit !(t < 0.001) }' \
        || { echo "first retained chapter does not start at zero"; return 1; }
    awk -v t="$(chapter_start "$out" 2)" 'BEGIN { exit !(t > 1.5) }' \
        || { echo "second retained range was not rebased after the first"; return 1; }
    ffmpeg -v error -xerror -i "$out" -f null - >/dev/null 2>&1 \
        || { echo "combined output does not decode cleanly"; return 1; }
    [[ -n $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
        -of default=nw=1:nk=1 "$out") ]] || { echo "combined output lost audio"; return 1; }
    [[ $(sha256sum <"$in") == "$in_sum" ]] \
        || { echo "discontinuous extraction modified its source"; return 1; }

    python3 - "$d/selected.annotations/extract_record.json" <<'PY' || return 1
import json
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))
if not record.get("discontinuous"):
    sys.exit("record does not identify a discontinuous extraction")
if [(r["first_chapter_number"], r["last_chapter_number"])
        for r in record["ranges"]] != [(1, 1), (3, 3)]:
    sys.exit("record has the wrong ranges: %r" % record["ranges"])
if record["chapter_titles"] != ["Opening", "Finale"]:
    sys.exit("record has the wrong titles: %r" % record["chapter_titles"])
if not record.get("output_duration_secs", 0) > 0:
    sys.exit("record has no output duration")
PY


    # One --range is useful on its own and follows the same validated path.
    "$ROOT/video_processing/extract_chapter_range.sh" --range 2 2 \
        -o "$d/single.mp4" "$in" >/dev/null 2>&1 \
        || { echo "single --range was rejected"; return 1; }
    [[ $(chapter_title "$d/single.mp4" 1) == Middle ]] \
        || { echo "single --range selected the wrong chapter"; return 1; }

    local refused rc
    refused=$("$ROOT/video_processing/extract_chapter_range.sh" \
        --range 1 --dry-run "$in" 2>&1); rc=$?
    (( rc == 2 )) && grep -qF 'requires FROM and TO before the next option' <<<"$refused" \
        || { echo "incomplete --range refusal was unclear: $refused"; return 1; }

    refused=$("$ROOT/video_processing/extract_chapter_range.sh" \
        --range 3 3 --range 2 2 --dry-run "$in" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'chronological and non-overlapping' <<<"$refused" \
        || { echo "reordered ranges were not refused before extraction: $refused"; return 1; }
}

# The refusals are the interesting half: a wrong chapter name must never
# silently extract the wrong scene, and a snap large enough to cut into the
# wanted material must be reportable and refusable. --snap back is checked
# alongside them because it is the remedy the warning recommends.
t_extract_chapter_range_choices() {
    local d; d=$(workdir extract_choices)
    local in="$d/tape.mp4" tool="$ROOT/video_processing/extract_chapter_range.sh"
    make_chaptered_mp4 "$in" || { echo "could not build the chaptered fixture"; return 1; }

    local out rc
    # "Opening"/"Middle"/"Finale" share no substring, so an ambiguous request
    # has to be built from one that does: "e" appears in all three.
    local label spec expected
    while IFS='|' read -r label spec expected <&3; do
        # shellcheck disable=SC2086
        out=$("$tool" $spec --dry-run "$in" 2>&1); rc=$?
        (( rc == 2 )) || { echo "$label exited $rc, expected 2"; return 1; }
        grep -qF "$expected" <<<"$out" \
            || { echo "$label did not explain itself: $out"; return 1; }
    done 3<<'CASES'
ambiguous-title|--from e|matches 3 chapters
unknown-title|--from Nowhere|no chapter title matches
out-of-range|--from 9|is out of range
reversed-range|--from 3 --to 1|precedes --from
bad-direction|--snap sideways|must be 'forward' or 'back'
CASES

    # A snap that would cut 0.3s out of the wanted chapter is refused, not
    # quietly delivered, and nothing is left behind when it is.
    out=$("$tool" --from Middle --to Middle --max-snap 0.1 \
        -o "$d/refused.mp4" "$in" 2>&1); rc=$?
    (( rc == 1 )) || { echo "--max-snap exited $rc, expected 1"; return 1; }
    grep -qF 'over the --max-snap limit' <<<"$out" \
        || { echo "--max-snap refusal did not say why: $out"; return 1; }
    [[ ! -e $d/refused.mp4 ]] || { echo "a refused extract left an output behind"; return 1; }

    # Backward snapping keeps all of the wanted chapter by starting at the
    # previous keyframe: 1.5s rather than 2.0s, so the segment is half a
    # second longer than the forward one.
    "$tool" --from Middle --to Finale --snap back -o "$d/back.mp4" "$in" >/dev/null 2>&1 \
        || { echo "--snap back failed"; return 1; }
    local back; back=$(duration "$d/back.mp4")
    awk -v d="$back" 'BEGIN { exit !(d > 4.4 && d < 4.6) }' \
        || { echo "--snap back duration ${back}s; expected about 4.5s"; return 1; }

    # An existing output is not replaced without --force, and the refusal must
    # leave the earlier extract byte-identical.
    local before; before=$(sha256sum <"$d/back.mp4")
    out=$("$tool" --from Opening --snap back -o "$d/back.mp4" "$in" 2>&1); rc=$?
    (( rc == 1 )) || { echo "overwrite without --force exited $rc, expected 1"; return 1; }
    [[ $(sha256sum <"$d/back.mp4") == "$before" ]] \
        || { echo "a refused overwrite changed the existing output"; return 1; }
    "$tool" --from Opening --snap back --force -o "$d/back.mp4" "$in" >/dev/null 2>&1 \
        || { echo "--force did not replace the output"; return 1; }
    [[ $(sha256sum <"$d/back.mp4") != "$before" ]] \
        || { echo "--force left the previous output in place"; return 1; }
}

# ------------------------------------------------- capture alignment
# The two-point screen and the exhaustive scan answer different questions, and
# the difference is the whole point of the tool. A drop cancelled by a later
# duplication leaves the net offset unchanged, so the sampled modes call it
# stable -- correctly, since nothing after it is displaced -- while only the
# exhaustive walk sees the two events. Both behaviours are asserted here so
# neither can be "fixed" into the other by accident.
t_capture_alignment_modes() {
    local d; d=$(workdir capalign ntsc.dv)
    local tool="$ROOT/dv/check_capture_alignment.py"
    ffmpeg -hide_banner -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$d/tape.avi" \
        || { echo "could not build the DV-in-AVI fixture"; return 1; }

    # A clean head trim of 2 frames: offset +2 from beginning to end.
    dd if="$d/ntsc.dv" of="$d/clean.dv" bs=120000 skip=2 status=none
    # The same, but with capture frame 10 dropped and frame 20 duplicated, so
    # the offset returns to +2 before the final checkpoint.
    { dd if="$d/ntsc.dv" bs=120000 skip=2  count=8  status=none
      dd if="$d/ntsc.dv" bs=120000 skip=11 count=10 status=none
      dd if="$d/ntsc.dv" bs=120000 skip=20 count=1  status=none
      dd if="$d/ntsc.dv" bs=120000 skip=21 count=7  status=none
    } > "$d/cancelled.dv"
    ln -sf tape.avi "$d/clean.avi"; ln -sf tape.avi "$d/cancelled.avi"

    local out
    out=$(python3 "$tool" --capture-dir "$d" --margin 2 --span 30 --guess 2 \
        "$d/clean.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "clean two-point should be STABLE: $out"; return 1; }
    grep -q "offset +2" <<<"$out" \
        || { echo "clean two-point did not report offset +2: $out"; return 1; }

    # Documented blind spot, asserted deliberately: net displacement is zero.
    out=$(python3 "$tool" --capture-dir "$d" --margin 2 --span 30 --guess 2 \
        "$d/cancelled.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "cancelled two-point should read STABLE (net offset unchanged): $out"; return 1; }

    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/cancelled.dv" 2>&1)
    grep -q "verdict   CHANGED" <<<"$out" \
        || { echo "exhaustive should find the cancelled pair: $out"; return 1; }
    grep -q "capture frame(s) 10..10 absent" <<<"$out" \
        || { echo "exhaustive did not name the dropped capture frame: $out"; return 1; }
    grep -q "repeats capture frame 20" <<<"$out" \
        || { echo "exhaustive did not name the duplicated frame: $out"; return 1; }

    # A trim is not a defect: a cleanly trimmed file must certify as stable.
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/clean.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "exhaustive should certify a clean trim as STABLE: $out"; return 1; }
    grep -q "head 2" <<<"$out" \
        || { echo "exhaustive did not report the head trim: $out"; return 1; }

    # Hash equality is not frame identity. Where the picture repeats, the scan
    # must say so rather than certify: a drop cancelled by a duplication inside
    # such a run changes neither the hash sequence nor the frame count.
    { dd if="$d/ntsc.dv" bs=120000 count=5 status=none
      for _ in 1 2 3 4 5 6 7 8; do dd if="$d/ntsc.dv" bs=120000 skip=5 count=1 status=none; done
      dd if="$d/ntsc.dv" bs=120000 skip=13 count=17 status=none
    } > "$d/static_src.dv"
    ffmpeg -hide_banner -v error -y -i "$d/static_src.dv" -r 30000/1001 -c copy "$d/static.avi" \
        || { echo "could not build the static-run fixture"; return 1; }
    dd if="$d/static_src.dv" of="$d/static.dv" bs=120000 skip=2 status=none
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/static.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "static-run scan should still be STABLE: $out"; return 1; }
    grep -q "certified limited" <<<"$out" \
        || { echo "a repeated run must limit the certification claim: $out"; return 1; }
    grep -q "certified complete" <<<"$(python3 "$tool" --capture-dir "$d" --guess 2 \
        --exhaustive "$d/clean.dv" 2>&1)" \
        || { echo "a capture with no repeats should certify as complete"; return 1; }

    # Two separated runs must both be counted. An earlier implementation keyed
    # the run boundary off the frame buffer, which empties every frame during
    # normal lockstep, so it counted only the first.
    { dd if="$d/ntsc.dv" bs=120000 count=4 status=none
      for _ in 1 2 3 4; do dd if="$d/ntsc.dv" bs=120000 skip=4 count=1 status=none; done
      dd if="$d/ntsc.dv" bs=120000 skip=8 count=6 status=none
      for _ in 1 2 3; do dd if="$d/ntsc.dv" bs=120000 skip=14 count=1 status=none; done
      dd if="$d/ntsc.dv" bs=120000 skip=18 count=12 status=none
    } > "$d/two_src.dv"
    ffmpeg -hide_banner -v error -y -i "$d/two_src.dv" -r 30000/1001 -c copy "$d/tworuns.avi" \
        || { echo "could not build the two-run fixture"; return 1; }
    dd if="$d/two_src.dv" of="$d/tworuns.dv" bs=120000 skip=2 status=none
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/tworuns.dv" 2>&1)
    grep -q "2 consecutive run(s)" <<<"$out" \
        || { echo "both separated static runs should be counted: $out"; return 1; }
    grep -q "2 picture(s) recur across 7 capture frame(s)" <<<"$out" \
        || { echo "recurring-picture accounting is wrong: $out"; return 1; }

    # A scan that could not resolve has nothing to certify, and must not print a
    # clean scope alongside an inconclusive verdict.
    head -c 400000 "$d/tape.avi" > "$d/trunc.avi"
    cp "$d/clean.dv" "$d/trunc.dv"
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/trunc.dv" 2>&1)
    grep -q "verdict   INCONCLUSIVE" <<<"$out" \
        || { echo "a truncated capture must be INCONCLUSIVE: $out"; return 1; }
    grep -q "certified" <<<"$out" \
        && { echo "an unresolved scan must not emit a certification: $out"; return 1; }

    # A frame repaired in place is a substitution, not a timeline change: the
    # capture still holds its counterpart at the same position. Advancing the DV
    # without consuming that counterpart would desynchronise the walk and report
    # the next frame as a loss, so one repaired frame must yield exactly one
    # event and leave the alignment intact.
    python3 - "$d" <<'REPAIR'
import sys
work = sys.argv[1]
fb = 120000
data = bytearray(open(f"{work}/clean.dv", "rb").read())
for i in range(10 * fb + 700, 10 * fb + 900):
    data[i] ^= 0x5A          # a picture that appears nowhere in the capture
open(f"{work}/repaired.dv", "wb").write(bytes(data))
REPAIR
    ln -sf tape.avi "$d/repaired.avi"
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/repaired.dv" 2>&1)
    (( $(grep -c "    event " <<<"$out") == 1 )) \
        || { echo "a single repaired frame must produce exactly one event: $out"; return 1; }
    grep -q "picture differs from capture frame 12" <<<"$out" \
        || { echo "the repaired frame was not identified: $out"; return 1; }
    grep -q "certified complete" <<<"$out" \
        || { echo "a substitution leaves the alignment resolved: $out"; return 1; }

    # Provenance, not filename guessing. A recapture is declared out of scope
    # and must not read as a failed measurement; a segment needs its start
    # frame; a declared repair is expected, and one that is absent is a finding.
    cp "$d/clean.dv" "$d/recapture.dv"
    dd if="$d/ntsc.dv" of="$d/segment.dv" bs=120000 skip=12 count=14 status=none
    cat > "$d/manifest.json" <<'MANIFEST'
{
  "recapture.dv": { "excluded": "recapture; no comparable ancestor" },
  "segment.dv":   { "capture": "tape.avi", "capture_start": 12 },
  "repaired.dv":  { "capture": "tape.avi",
                    "expected_substitutions": [ { "dv_frame": 10, "note": "repair" } ] },
  "clean.dv":     { "capture": "tape.avi",
                    "expected_substitutions": [ { "dv_frame": 99, "note": "absent" } ] }
}
MANIFEST
    out=$(python3 "$tool" --manifest "$d/manifest.json" --exhaustive \
        "$d/recapture.dv" "$d/segment.dv" "$d/repaired.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "declared exclusions/repairs must not report findings: $out"; return 1; }
    grep -q "verdict   NOT-APPLICABLE" <<<"$out" \
        || { echo "an excluded recapture must be NOT-APPLICABLE: $out"; return 1; }
    grep -q "declared repair, verified" <<<"$out" \
        || { echo "the declared repair was not recognised: $out"; return 1; }
    grep -q "declared repair(s) verified in place" <<<"$out" \
        || { echo "a verified repair should leave the timeline stable: $out"; return 1; }
    (( $(grep -c "verdict   STABLE" <<<"$out") == 2 )) \
        || { echo "segment and repaired should both be STABLE: $out"; return 1; }

    out=$(python3 "$tool" --manifest "$d/manifest.json" --exhaustive "$d/clean.dv" 2>&1)
    grep -q "declared repair(s) not observed" <<<"$out" \
        || { echo "a declared repair that is absent is a finding: $out"; return 1; }

    # A segment must resolve in the SAMPLED modes too: offsets are absolute, so
    # the search has to start from the declared position in the combined capture
    # rather than from the head-trim guess.
    cat > "$d/segment.json" <<'SEGMENT'
{
  "segment.dv":  { "capture": "tape.avi", "capture_start": 12, "capture_frames": 14 },
  "repaired.dv": { "capture": "tape.avi",
                   "expected_substitutions": [ { "dv_frame": 10, "note": "repair" } ] }
}
SEGMENT
    out=$(python3 "$tool" --manifest "$d/segment.json" --margin 2 --span 40 --guess 0 \
        "$d/segment.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "a declared segment must resolve under the two-point screen: $out"; return 1; }
    grep -q "offset +12" <<<"$out" \
        || { echo "segment offsets should be absolute capture indices: $out"; return 1; }

    # Material after the declared segment belongs to another derivative and must
    # not be counted as tail trim or enter the uniqueness population.
    out=$(python3 "$tool" --manifest "$d/segment.json" --exhaustive "$d/segment.dv" 2>&1)
    grep -q "tail 0" <<<"$out" \
        || { echo "frames beyond the declared segment must not count as tail: $out"; return 1; }
    grep -q "capture frames 12..25" <<<"$out" \
        || { echo "the tested range should be reported: $out"; return 1; }

    # A sampled mode cannot inspect frame content, so a declared repair is
    # unverified there and the run must not claim a stable result.
    out=$(python3 "$tool" --manifest "$d/segment.json" --margin 2 --span 40 --guess 2 \
        "$d/repaired.dv" 2>&1)
    grep -q "verdict   INCONCLUSIVE" <<<"$out" \
        || { echo "an unverifiable declared repair must not read STABLE: $out"; return 1; }
    grep -q "not verified: only --exhaustive" <<<"$out" \
        || { echo "the unverified repair was not explained: $out"; return 1; }

    # The sampled search must stay inside the declared range even when --span
    # would otherwise reach past it into another derivative's material.
    out=$(python3 "$tool" --manifest "$d/segment.json" --margin 2 --span 400 --guess 0 \
        "$d/segment.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "a wide span must not break a bounded segment search: $out"; return 1; }
    grep -q "offset +12" <<<"$out" \
        || { echo "the bounded search resolved outside the segment: $out"; return 1; }

    # A malformed manifest is bad input: exit 2, with the offending entry named.
    local case
    while IFS= read -r case; do
        printf '%s\n' "$case" > "$d/bad.json"
        python3 "$tool" --manifest "$d/bad.json" "$d/clean.dv" >/dev/null 2>&1
        (( $? == 2 )) || { echo "manifest should be rejected with exit 2: $case"; return 1; }
    done <<'BADCASES'
{"a.dv":{"excluded":""}}
{"a.dv":{"excluded":"x","capture":"y.avi"}}
{"a.dv":{"capture_start":-3}}
{"a.dv":{"capture_frames":0}}
{"a.dv":{"capture_start":1.5}}
{"a.dv":{"expected_substitutions":[{"note":"no frame"}]}}
{"a.dv":{"expected_substitutions":[{"dv_frame":5},{"dv_frame":5}]}}
{"a.dv": 42}
["not an object"]
not json at all
BADCASES

    # The one-off range options describe one file. Across a batch they would
    # silently override every manifest entry's declared range.
    local opt
    for opt in --capture-start --capture-frames; do
        python3 "$tool" --manifest "$d/segment.json" "$opt" 12 \
            "$d/clean.dv" "$d/segment.dv" >/dev/null 2>&1
        (( $? == 2 )) || { echo "$opt with several DVs should exit 2"; return 1; }
    done
    python3 "$tool" --manifest "$d/segment.json" --capture "$d/tape.avi" \
        "$d/clean.dv" "$d/segment.dv" >/dev/null 2>&1
    (( $? == 2 )) || { echo "--capture with several DVs should exit 2"; return 1; }
    # ...and remain usable for a single one.
    out=$(python3 "$tool" --capture "$d/tape.avi" --capture-start 12 --capture-frames 14 \
        --margin 2 --span 40 --guess 0 "$d/segment.dv" 2>&1)
    grep -q "verdict   STABLE" <<<"$out" \
        || { echo "one-off range options should work for a single DV: $out"; return 1; }

    # An unreadable manifest is the same class of error, not a traceback.
    python3 "$tool" --manifest "$d/no-such-manifest.json" "$d/clean.dv" >/dev/null 2>&1
    (( $? == 2 )) || { echo "a missing manifest should exit 2"; return 1; }

    # Reaching EOF is not reading the whole capture. Here every DV frame aligns
    # inside the frames that survived truncation, so the walk completes and the
    # shortfall hides in what looks like the tail trim.
    dd if="$d/ntsc.dv" of="$d/shorttail.dv" bs=120000 skip=2 count=10 status=none
    head -c 2000000 "$d/tape.avi" > "$d/shorttail.avi"
    out=$(python3 "$tool" --capture-dir "$d" --guess 2 --exhaustive "$d/shorttail.dv" 2>&1)
    grep -q "verdict   INCONCLUSIVE" <<<"$out" \
        || { echo "a short capture read must not pass as stable: $out"; return 1; }
    grep -q "was not read in full" <<<"$out" \
        || { echo "short read was not explained: $out"; return 1; }

    # The JSON contract: the key is absent on an unresolved scan, not null.
    python3 - "$tool" "$d" <<'JSONCHECK' || return 1
import json
import subprocess
import sys

tool, work = sys.argv[1:3]


def record(dv):
    out = subprocess.run([sys.executable, tool, "--capture-dir", work, "--guess", "2",
                          "--exhaustive", "--json", f"{work}/{dv}"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return json.loads(out.stdout)[0]


unresolved = record("trunc.dv")
if "certification" in unresolved:
    sys.exit(f"unresolved JSON must omit the key, got {unresolved['certification']!r}")
resolved = record("clean.dv")
if not resolved.get("certification", "").startswith("complete"):
    sys.exit(f"resolved JSON should certify complete, got {resolved.get('certification')!r}")
if resolved["streamed_frames"] != resolved["avi_frames"]:
    sys.exit("a resolved scan must have streamed every declared capture frame")
JSONCHECK

    # An unresolvable checkpoint must never be reported as a stable offset.
    out=$(python3 "$tool" --capture-dir "$d" --margin 2 --span 1 --guess 999 \
        "$d/clean.dv" 2>&1)
    grep -q "verdict   INCONCLUSIVE" <<<"$out" \
        || { echo "unresolved checkpoints must be INCONCLUSIVE: $out"; return 1; }
}

# The renderer turns an exhaustive alignment report into visible evidence. It
# must fail rather than claim success when the named missing frame cannot be
# read, and an old output directory must never contaminate a later run.
t_render_dropped_frames_contract() {
    local d; d=$(workdir render_dropped ntsc.dv)
    local tool="$ROOT/dv/render_dropped_frames.py" out rc
    cat >"$d/audit.json" <<EOF
[{"dv":"$d/derived.dv","avi":"$d/capture.avi","scan":"exhaustive",
  "fps":29.97002997002997,"frame_bytes":120000,
  "events":[{"dv_frame":10,"kind":"capture-frames-absent",
             "avi_frames_absent":[10]}]}]
EOF

    # The DV the report describes, built to match it exactly: ntsc.dv with
    # capture frame 10 removed. --reference-start 0 is therefore correct, and
    # DV frame 10 holds capture frame 11 -- the anchor the alignment check uses.
    dd if="$d/ntsc.dv" of="$d/derived.dv" bs=120000 count=10 status=none
    dd if="$d/ntsc.dv" bs=120000 skip=11 status=none >>"$d/derived.dv"

    out=$(python3 "$tool" "$d/audit.json" --reference "$d/ntsc.dv" \
        --reference-start 0 --window 2 --no-label -o "$d/rendered" 2>&1); rc=$?
    (( rc == 0 )) || { echo "valid render failed: $out"; return 1; }
    (( $(find "$d/rendered" -type f -name '*.png' | wc -l) == 5 )) \
        || { echo "valid render did not create five frames: $out"; return 1; }
    [[ -f "$d/rendered/derived/capture0000010_MISSING.png" ]] \
        || { echo "missing frame was not visibly named"; return 1; }

    # A zero-width visible window still needs the post-gap frame internally to
    # verify --reference-start. That anchor is read but must not be rendered.
    out=$(python3 "$tool" "$d/audit.json" --reference "$d/ntsc.dv" \
        --reference-start 0 --window 0 --no-label -o "$d/zero-window" 2>&1); rc=$?
    (( rc == 0 )) && grep -qF 'alignment confirmed' <<<"$out" \
        || { echo "zero-window reference render could not verify alignment: $out"; return 1; }
    (( $(find "$d/zero-window" -type f -name '*.png' | wc -l) == 1 )) \
        || { echo "zero-window render published its internal alignment anchor"; return 1; }
    [[ -f "$d/zero-window/derived/capture0000010_MISSING.png" ]] \
        || { echo "zero-window render omitted the absent frame"; return 1; }

    out=$(python3 "$tool" "$d/audit.json" --reference "$d/ntsc.dv" \
        --reference-start 0 --window 0 --clips --clip-seconds 0.5 \
        --no-label -o "$d/with-clips" 2>&1); rc=$?
    (( rc == 0 )) || { echo "paired clip render failed: $out"; return 1; }
    local clip
    for clip in "$d/with-clips/derived/capture0000010_COMPLETE.mp4" \
                "$d/with-clips/derived/capture0000010_WORKING.mp4"; do
        [[ -s $clip ]] || { echo "paired clip missing: $clip"; return 1; }
        [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=codec_type \
            -of default=nw=1:nk=1 "$clip") == video ]] \
            || { echo "paired clip has no video: $clip"; return 1; }
        [[ $(ffprobe -v error -select_streams a:0 -show_entries stream=codec_type \
            -of default=nw=1:nk=1 "$clip") == audio ]] \
            || { echo "paired clip has no audio: $clip"; return 1; }
    done

    # The review wrapper must preserve pair roles and use ordinary aligned
    # viewing by default. A recorder stands in for the GUI viewer.
    local reviewer="$ROOT/compare/review_dropped_frame_clips.sh"
    cat >"$d/dual-recorder" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$REVIEW_LOG"
STUB
    chmod +x "$d/dual-recorder"
    REVIEW_LOG="$d/review.log" "$reviewer" --dual-compare "$d/dual-recorder" \
        "$d/with-clips/derived" >/dev/null 2>&1 \
        || { echo "paired-clip review wrapper failed"; return 1; }
    grep -qxF -- '--aligned' "$d/review.log" \
        && grep -qxF -- '--no-save' "$d/review.log" \
        && grep -qxF -- "$d/with-clips/derived/capture0000010_WORKING.mp4" "$d/review.log" \
        && grep -qxF -- "$d/with-clips/derived/capture0000010_COMPLETE.mp4" "$d/review.log" \
        || { echo "review wrapper lost aligned mode or pair roles"; return 1; }
    grep -qxF -- '--diff' "$d/review.log" \
        && { echo "review wrapper forced diff mode by default"; return 1; }

    REVIEW_LOG="$d/review-diff.log" "$reviewer" --diff \
        --dual-compare "$d/dual-recorder" "$d/with-clips/derived" >/dev/null 2>&1 \
        || { echo "optional diff review failed"; return 1; }
    grep -qxF -- '--diff' "$d/review-diff.log" \
        && grep -qxF -- '--blend-mode' "$d/review-diff.log" \
        || { echo "review --diff did not enable dual_compare diff mode"; return 1; }

    out=$("$reviewer" --dual-compare "$d/dual-recorder" --from 11 \
        --dry-run "$d/with-clips/derived" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'No clip pairs at or after capture frame 11' <<<"$out" \
        || { echo "review --from did not enforce its lower bound: $out"; return 1; }

    out=$(python3 "$tool" "$d/audit.json" --clips -o "$d/clips-without-reference" 2>&1); rc=$?
    (( rc == 2 )) && grep -qF -- '--clips currently requires --reference' <<<"$out" \
        || { echo "clips without a complete reference were accepted: $out"; return 1; }

    out=$(python3 "$tool" "$d/audit.json" --reference "$d/ntsc.dv" \
        --no-label -o "$d/rendered" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'output already exists' <<<"$out" \
        || { echo "existing output was not refused: $out"; return 1; }

    out=$(python3 "$tool" "$d/audit.json" --reference "$d/ntsc.dv" \
        --reference-start 999 --no-label -o "$d/bad-start" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'does not provide absent capture frame(s): 10' <<<"$out" \
        || { echo "unavailable missing frame looked successful: $out"; return 1; }
    [[ ! -e "$d/bad-start/derived" ]] \
        || { echo "failed extraction published an event directory"; return 1; }

    # Context that falls off the end of the reference is disclosed and the rest
    # still rendered. The reference is genuinely short here rather than
    # misaligned: a wrong --reference-start is refused outright, so it cannot
    # be used to manufacture this case.
    dd if="$d/ntsc.dv" of="$d/short_ref.dv" bs=120000 count=12 status=none
    out=$(python3 "$tool" "$d/audit.json" --reference "$d/short_ref.dv" \
        --reference-start 0 --window 2 --no-label -o "$d/clipped" 2>&1); rc=$?
    (( rc == 0 )) && grep -qF '1 context frame(s) fall outside' <<<"$out" \
        || { echo "clipped optional context was not disclosed: $out"; return 1; }
    (( $(find "$d/clipped" -type f -name '*.png' | wc -l) == 4 )) \
        || { echo "clipped render did not retain all available evidence"; return 1; }

    out=$(python3 "$tool" "$d/audit.json" --window -1 2>&1); rc=$?
    (( rc == 2 )) && grep -qF 'must be zero or greater' <<<"$out" \
        || { echo "negative window was not a usage error: $out"; return 1; }

    sed 's/"exhaustive"/"2-point"/' "$d/audit.json" >"$d/sampled.json"
    out=$(python3 "$tool" "$d/sampled.json" --reference "$d/ntsc.dv" \
        -o "$d/sampled" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'is not an exhaustive scan' <<<"$out" \
        || { echo "sampled report was accepted: $out"; return 1; }

    # --reference-start says which capture frame the reference begins at. A
    # wrong value does not fail on its own: it reads a real frame from the
    # wrong offset and captions it as the missing one, exiting 0 with every
    # image confidently mislabelled -- worse than no output, because it would
    # be acted on. So it must be verified against the DV the report describes.
    #
    # The anchor has to be independent of --reference-start. A check that
    # derives BOTH sides from it passes for any value, because the error
    # cancels -- that was the first attempt, and it accepted a start four
    # frames wrong. The report supplies an independent anchor: at DV frame
    # `dv_frame` the DV holds the capture frame immediately after the gap.
    # TWO events, deliberately. With one event the report's dv_frame and a
    # value derived from --reference-start coincide, so a circular check --
    # one that computes both sides from --reference-start and therefore passes
    # for any value -- is indistinguishable from a sound one. From the second
    # event onward they diverge, because each earlier drop shifts the DV by one.
    cat >"$d/audit2.json" <<EOF
[{"dv":"$d/derived2.dv","avi":"$d/capture.avi","scan":"exhaustive",
  "fps":29.97002997002997,"frame_bytes":120000,
  "events":[{"dv_frame":10,"kind":"capture-frames-absent","avi_frames_absent":[10]},
            {"dv_frame":19,"kind":"capture-frames-absent","avi_frames_absent":[20]}]}]
EOF
    # ntsc.dv with capture frames 10 and 20 removed: DV frame 10 holds capture
    # 11, and DV frame 19 holds capture 21.
    dd if="$d/ntsc.dv" of="$d/derived2.dv" bs=120000 count=10 status=none
    dd if="$d/ntsc.dv" bs=120000 skip=11 count=9 status=none >>"$d/derived2.dv"
    dd if="$d/ntsc.dv" bs=120000 skip=21 status=none >>"$d/derived2.dv"

    out=$(python3 "$tool" "$d/audit2.json" --reference "$d/ntsc.dv" \
        --reference-start 0 --window 2 --no-label -o "$d/aligned" 2>&1); rc=$?
    (( rc == 0 )) && grep -qF 'alignment confirmed' <<<"$out" \
        || { echo "a correct --reference-start was rejected: $out"; return 1; }

    out=$(python3 "$tool" "$d/audit2.json" --reference "$d/ntsc.dv" \
        --reference-start 1 --window 2 --no-label -o "$d/misaligned" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'does not line' <<<"$out" \
        || { echo "a --reference-start off by one was accepted: $out"; return 1; }
    [[ ! -e "$d/misaligned/derived" ]] \
        || { echo "a misaligned run published an event directory"; return 1; }

    # And it cannot be skipped by hiding the DV: without it nothing can be
    # checked, so there is no output worth producing.
    sed 's|"dv":"[^"]*"|"dv":"/nonexistent/gone.dv"|' "$d/audit.json" >"$d/nodv.json"
    out=$(python3 "$tool" "$d/nodv.json" --reference "$d/ntsc.dv" \
        --reference-start 0 --no-label -o "$d/nodv" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'is not readable' <<<"$out" \
        || { echo "an unreadable DV did not stop the render: $out"; return 1; }
    [[ ! -e "$d/nodv/derived" ]] \
        || { echo "an unverifiable run published an event directory"; return 1; }

    # The capture path, read for real. Every case above uses --reference or a
    # stub, so the one route that actually reads a capture went unexercised --
    # and it had a defect: the reader stops at the last frame anyone asked for,
    # which on a real capture is long before the end, so ffmpeg dies of EPIPE
    # and exits non-zero. Checking that status made our own deliberate stop
    # look like a read failure, which would have broken every real run.
    ffmpeg -v error -y -f lavfi -i testsrc=size=720x480:rate=30000/1001 -t 4 \
        -c:v dvvideo -pix_fmt yuv411p -s 720x480 -aspect 4:3 "$d/real.avi" 2>/dev/null \
        || { echo "could not build the capture fixture"; return 1; }
    local total; total=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=nb_frames -of default=nw=1:nk=1 "$d/real.avi")
    (( total > 40 )) || { echo "capture fixture too short to stop early in: $total"; return 1; }
    sed "s|$d/capture.avi|$d/real.avi|" "$d/audit.json" >"$d/real.json"
    out=$(python3 "$tool" "$d/real.json" --window 2 --no-label -o "$d/from-capture" 2>&1); rc=$?
    (( rc == 0 )) \
        || { echo "reading the capture failed although every wanted frame was collected: $out"; return 1; }
    (( $(find "$d/from-capture" -type f -name '*.png' | wc -l) == 5 )) \
        || { echo "capture read did not render the window: $out"; return 1; }
    [[ -f "$d/from-capture/derived/capture0000010_MISSING.png" ]] \
        || { echo "capture read did not name the missing frame"; return 1; }

    # And a capture that ends before the wanted frame is still a hard failure,
    # so the fix above cannot have turned every read error into a silent pass.
    head -c 900000 "$d/real.avi" >"$d/short.avi"
    sed "s|$d/capture.avi|$d/short.avi|" "$d/audit.json" \
        | sed 's/"avi_frames_absent":\[10\]/"avi_frames_absent":[900]/' >"$d/short.json"
    out=$(python3 "$tool" "$d/short.json" --no-label -o "$d/from-short" 2>&1); rc=$?
    (( rc != 0 )) \
        || { echo "a capture too short to hold the missing frame was accepted: $out"; return 1; }
    [[ ! -e "$d/from-short/derived" ]] \
        || { echo "a failed capture read published an event directory"; return 1; }

    # A real DV capture, so the codec check (ffprobe, not stubbed) passes and
    # the read itself is what fails.
    cp -- "$d/real.avi" "$d/capture.avi"
    mkdir "$d/bin"
    cat >"$d/bin/ffmpeg" <<'STUB'
#!/usr/bin/env bash
echo 'forced capture read failure' >&2
exit 7
STUB
    chmod +x "$d/bin/ffmpeg"
    out=$(PATH="$d/bin:$PATH" python3 "$tool" "$d/audit.json" \
        --no-label -o "$d/failed-read" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'ffmpeg failed reading' <<<"$out" \
        && grep -qF 'forced capture read failure' <<<"$out" \
        || { echo "ffmpeg capture failure was hidden: $out"; return 1; }
    [[ ! -e "$d/failed-read/derived" ]] \
        || { echo "failed ffmpeg read published an event directory"; return 1; }
}

# compare_dv_content separates "different bytes" from "different recording".
# A re-muxing trim repacks audio into fresh DIF blocks and regenerates
# timecode, so whole-frame bytes differ on every frame even where nothing was
# altered; and it can shift the audio against the picture, which leaves the
# samples bit-identical at a lag. Both must read as "same recording". Real
# degradation must not.
t_compare_dv_content_contract() {
    local d; d=$(workdir cmp_content)
    local tool="$ROOT/dv/compare_dv_content.py" out rc
    local FB=120000

    # Two sources with unrelated picture and unrelated audio. The audio must
    # not repeat: a periodic signal matches the probe window in several places,
    # and the offset measured from it would be an arbitrary choice among them.
    # Noise is used rather than a tone for exactly that reason.
    ffmpeg -v error -y -f lavfi -i "testsrc=size=720x480:rate=30000/1001" \
        -f lavfi -i "anoisesrc=color=pink:seed=1:sample_rate=48000:amplitude=0.5" \
        -t 15 -c:v dvvideo -pix_fmt yuv411p -s 720x480 -aspect 4:3 \
        -c:a pcm_s16le -ar 48000 -ac 2 -f dv "$d/A.dv" 2>/dev/null \
        || { echo "could not build source A"; return 1; }
    ffmpeg -v error -y -f lavfi -i "smptebars=size=720x480:rate=30000/1001" \
        -f lavfi -i "anoisesrc=color=white:seed=7:sample_rate=48000:amplitude=0.5" \
        -t 15 -c:v dvvideo -pix_fmt yuv411p -s 720x480 -aspect 4:3 \
        -c:a pcm_s16le -ar 48000 -ac 2 -f dv "$d/B.dv" 2>/dev/null \
        || { echo "could not build source B"; return 1; }

    # Every variant is built by substituting DIF blocks, never by re-encoding:
    # DV is lossy, so a rebuilt frame would differ from the original and the
    # test would be measuring the codec rather than the tool.
    python3 - "$d" <<'FIXTURES'
import sys
d = sys.argv[1]
FB = 120000
aud = [b for b in range(FB // 80) if (b % 150) >= 6 and ((b % 150) - 6) % 16 == 0]
vid = [b for b in range(FB // 80) if (b % 150) >= 6 and ((b % 150) - 6) % 16 != 0]
A = open(f"{d}/A.dv", "rb").read()
B = open(f"{d}/B.dv", "rb").read()
n = min(len(A), len(B)) // FB

def frames(buf, count):
    return [bytearray(buf[i * FB:(i + 1) * FB]) for i in range(count)]

# The DV the audit describes: A with capture frame 5 removed.
base = frames(A, n)[:5] + frames(A, n)[6:]
open(f"{d}/base.dv", "wb").write(b"".join(bytes(f) for f in base))

def substitute(dst, blocks, donor, shift=0):
    out = []
    for i, f in enumerate(frames(A, n)[:5] + frames(A, n)[6:]):
        j = i + shift
        if j >= len(donor):
            break
        for b in blocks:
            f[b * 80:(b + 1) * 80] = donor[j][b * 80:(b + 1) * 80]
        out.append(bytes(f))
    open(f"{d}/{dst}", "wb").write(b"".join(out))

base_frames = frames(A, n)[:5] + frames(A, n)[6:]
b_frames = frames(B, n)
substitute("shifted.dv", aud, base_frames, shift=1)   # audio one frame late

# A second derived copy whose absence sits in the MIDDLE of the file, so the
# span the tool would naturally choose straddles it unless it steps clear.
mid = frames(A, n)[:200] + frames(A, n)[201:]
open(f"{d}/midgap.dv", "wb").write(b"".join(bytes(f) for f in mid))
substitute("otheraudio.dv", aud, b_frames)            # unrelated audio
substitute("othervideo.dv", vid, b_frames)            # unrelated picture

# Audio differs near the start of the selected span but is A at its midpoint.
# A checker that certifies the span from only its central probe accepts this.
partial = frames(A, n)[:5] + frames(A, n)[6:]
for i in range(80, 101):
    for b in aud:
        partial[i][b * 80:(b + 1) * 80] = b_frames[i][b * 80:(b + 1) * 80]
open(f"{d}/partialaudio.dv", "wb").write(b"".join(bytes(f) for f in partial))
FIXTURES
    [[ -s $d/base.dv && -s $d/shifted.dv ]] || { echo "fixture build failed"; return 1; }
    local ref_frames; ref_frames=$(( $(stat -c%s "$d/A.dv") / FB ))

    audit() {
        cat >"$1" <<EOF
[{"dv":"$2","avi":"$d/capture.avi","scan":"exhaustive",
  "fps":29.97002997002997,"frame_bytes":120000,
  "events":[{"dv_frame":5,"kind":"capture-frames-absent","avi_frames_absent":[5]}]}]
EOF
    }
    run() { python3 "$tool" "$1" --reference "$d/A.dv" --spans 1 --span-frames "${2:-300}" 2>&1; }

    # --- the derived copy: same recording, no offset ------------------------
    audit "$d/base.json" "$d/base.dv"
    out=$(run "$d/base.json"); rc=$?
    (( rc == 0 )) || { echo "identical content was not reported identical: $out"; return 1; }
    grep -qF 'video identical' <<<"$out" || { echo "identical video not reported: $out"; return 1; }
    grep -qF 'no offset' <<<"$out" || { echo "unshifted audio not reported: $out"; return 1; }

    # --- audio moved against the picture: still the same recording ----------
    # The real case. A re-muxing trim repacks audio into fresh DIF blocks and
    # can shift it against the video; the samples stay bit-identical at a lag,
    # and reporting that as a content difference would be wrong.
    audit "$d/shifted.json" "$d/shifted.dv"
    out=$(run "$d/shifted.json"); rc=$?
    (( rc == 0 )) || { echo "an audio offset was called a content difference: $out"; return 1; }
    grep -qF 'video identical' <<<"$out" || { echo "video changed in the shifted fixture: $out"; return 1; }
    grep -qE 'audio identical, offset -33\.[0-9]+ ms' <<<"$out" \
        || { echo "a one-frame audio shift was not measured as ~-33ms: $out"; return 1; }

    # --- genuinely different audio ------------------------------------------
    audit "$d/otheraudio.json" "$d/otheraudio.dv"
    out=$(run "$d/otheraudio.json"); rc=$?
    (( rc != 0 )) || { echo "different audio was accepted as the same recording: $out"; return 1; }
    grep -qF 'audio DIFFERS' <<<"$out" || { echo "different audio was not named: $out"; return 1; }
    grep -qF 'video identical' <<<"$out" \
        || { echo "the audio-only difference was reported as a video difference too: $out"; return 1; }

    # --- a matching probe must not hide a difference elsewhere in the span -
    audit "$d/partialaudio.json" "$d/partialaudio.dv"
    out=$(run "$d/partialaudio.json"); rc=$?
    (( rc != 0 )) || { echo "audio outside the probe was not compared: $out"; return 1; }
    grep -qF 'remaining overlapping PCM samples differ' <<<"$out" \
        || { echo "partial audio difference was not explained: $out"; return 1; }

    # --- genuinely different video ------------------------------------------
    audit "$d/othervideo.json" "$d/othervideo.dv"
    out=$(run "$d/othervideo.json"); rc=$?
    (( rc != 0 )) || { echo "different video was accepted as the same recording: $out"; return 1; }
    grep -qF 'video DIFFERS' <<<"$out" || { echo "different video was not named: $out"; return 1; }

    # --- the span must step clear of a gap ----------------------------------
    # Past a missing frame the two files stop corresponding, so a span crossing
    # one differs at every later frame and measures nothing. This fixture's
    # absence sits where the span would naturally be chosen, so the nudge is
    # actually exercised rather than merely present.
    cat >"$d/midgap.json" <<EOF
[{"dv":"$d/midgap.dv","avi":"$d/capture.avi","scan":"exhaustive",
  "fps":29.97002997002997,"frame_bytes":120000,
  "events":[{"dv_frame":200,"kind":"capture-frames-absent","avi_frames_absent":[200]}]}]
EOF
    local first last
    # A smaller span here: after stepping past a gap at frame 200 the remainder
    # of a 15-second fixture cannot hold the default span. 150 frames is 5
    # seconds, still well above the one-second audio probe window.
    out=$(run "$d/midgap.json" 150); rc=$?
    (( rc == 0 )) || { echo "no drop-free span was found around a mid-file gap: $out"; return 1; }
    first=$(grep -oP 'capture \K[0-9]+(?=\.\.)' <<<"$out" | head -1)
    last=$(grep -oP 'capture [0-9]+\.\.\K[0-9]+' <<<"$out" | head -1)
    [[ -n $first && -n $last ]] || { echo "could not read the span back: $out"; return 1; }
    (( 200 < first || 200 > last )) \
        || { echo "the chosen span $first..$last straddles the absent frame 200"; return 1; }
    grep -qF 'video identical' <<<"$out" \
        || { echo "the span around a mid-file gap was misaligned: $out"; return 1; }

    # --- refusals ------------------------------------------------------------
    sed 's/"exhaustive"/"2-point"/' "$d/base.json" >"$d/sampled.json"
    out=$(run "$d/sampled.json"); rc=$?
    (( rc != 0 )) && grep -qF 'not an exhaustive scan' <<<"$out" \
        || { echo "a sampled report was accepted: $out"; return 1; }

    out=$(run "$d/base.json" "$(( ref_frames + 1000 ))"); rc=$?
    (( rc != 0 )) && grep -qF 'no drop-free span' <<<"$out" \
        || { echo "an impossible span size was accepted: $out"; return 1; }

    out=$(python3 "$tool" "$d/base.json" --reference "$d/A.dv" --span-frames 0 2>&1); rc=$?
    (( rc == 2 )) && grep -qF 'must be 1 or greater' <<<"$out" \
        || { echo "a zero span size was not a usage error: $out"; return 1; }

    sed 's|"dv":"[^"]*"|"dv":"/nonexistent/gone.dv"|' "$d/base.json" >"$d/nodv.json"
    out=$(run "$d/nodv.json"); rc=$?
    (( rc != 0 )) && grep -qF 'not readable' <<<"$out" \
        || { echo "an unreadable DV was accepted: $out"; return 1; }
}

# ------------------------------------------------- chapter range extraction
# The guarantee is that a forward-snapped extract begins at the keyframe at or
# after the mark, so it carries no whole frame of the preceding chapter. That
# cannot be checked by asserting the output starts on a keyframe: a backward
# seek also starts on one. The first output picture is therefore compared with
# the actual source keyframes either side, which is the only way to tell which
# one was used.
#
# The trap is real and was shipped: the tool used to replace the selected
# keyframe's timestamp with the chapter mark whenever they were within half a
# frame, and "-ss T -c copy" seeks to the keyframe at or BEFORE T, so a mark
# sitting a millisecond before its keyframe pulled in the whole previous GOP.
t_extract_chapter_range_boundary() {
    local d; d=$(workdir extractrange)
    local tool="$ROOT/video_processing/extract_chapter_range.sh"
    command -v MP4Box >/dev/null 2>&1 || { echo "MP4Box needed"; return 1; }

    # Keyframes exactly every 2 s, so the neighbours of a mark are known.
    ffmpeg -hide_banner -v error -y \
        -f lavfi -i "testsrc2=size=320x240:rate=30:duration=10" \
        -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=10" \
        -map 0:v -map 1:a -c:v libx264 -preset ultrafast -g 60 -sc_threshold 0 \
        -pix_fmt yuv420p -c:a aac -b:a 96k "$d/src.mp4" 2>/dev/null \
        || { echo "could not build the fixture"; return 1; }

    # Chapter 2 sits 10 ms BEFORE the keyframe at 4.0.
    printf '00:00:00.000 Opening\n00:00:03.990 Wanted\n' > "$d/chaps.txt"
    MP4Box -quiet -add "$d/src.mp4" -chap "$d/chaps.txt" -new "$d/trap.mp4" 2>/dev/null \
        || { echo "could not add chapters"; return 1; }

    bash "$tool" --from 2 --to 2 -o "$d/seg.mp4" "$d/trap.mp4" >/dev/null 2>&1 \
        || { echo "extraction failed"; return 1; }

    local got before after
    got=$(ffmpeg -v error -i "$d/seg.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    before=$(ffmpeg -v error -ss 2.0 -i "$d/src.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    after=$(ffmpeg -v error -ss 4.0 -i "$d/src.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    [[ $got == "$after" ]] \
        || { echo "first output picture is not the keyframe at or after the mark"; return 1; }
    [[ $got != "$before" ]] \
        || { echo "extract begins at the PRECEDING keyframe: a whole GOP of the previous chapter"; return 1; }

    # And the ordinary case still works: a mark well after its keyframe.
    printf '00:00:00.000 Opening\n00:00:05.000 Wanted\n' > "$d/chaps2.txt"
    MP4Box -quiet -add "$d/src.mp4" -chap "$d/chaps2.txt" -new "$d/plain.mp4" 2>/dev/null
    bash "$tool" --from 2 --to 2 -o "$d/seg2.mp4" "$d/plain.mp4" >/dev/null 2>&1 \
        || { echo "ordinary extraction failed"; return 1; }
    got=$(ffmpeg -v error -i "$d/seg2.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    after=$(ffmpeg -v error -ss 6.0 -i "$d/src.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    [[ $got == "$after" ]] \
        || { echo "a mark at 5.0 should snap forward to the keyframe at 6.0"; return 1; }

    # --snap back must take the preceding keyframe, deliberately.
    bash "$tool" --from 2 --to 2 --snap back -o "$d/seg3.mp4" "$d/plain.mp4" >/dev/null 2>&1 \
        || { echo "--snap back failed"; return 1; }
    got=$(ffmpeg -v error -i "$d/seg3.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    before=$(ffmpeg -v error -ss 4.0 -i "$d/src.mp4" -frames:v 1 -f rawvideo - 2>/dev/null | sha256sum)
    [[ $got == "$before" ]] \
        || { echo "--snap back should begin at the keyframe before the mark"; return 1; }
}

# The start of an extract is a matter of which source packet it begins with,
# and only content can show that: a copy that began a GOP early still starts at
# 0 and on a keyframe. The fixture has B-frames (the boundary test's ultrafast
# preset has none), and one copy of it is passed through Matroska, which rounds
# its timestamps to the millisecond: asked for a keyframe's exact time, ffmpeg's
# MP4 seek then lands on the keyframe before at 2.1 s in this fixture, and its
# Matroska seek always does.
t_extract_chapter_range_seek() {
    local d; d=$(workdir extract_seek)
    local tool="$ROOT/video_processing/extract_chapter_range.sh" out rc
    command -v MP4Box >/dev/null 2>&1 || { echo "MP4Box needed"; return 1; }

    ffmpeg -hide_banner -v error -y \
        -f lavfi -i "testsrc2=size=320x240:rate=60000/1001:duration=10" \
        -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=10" \
        -map 0:v -map 1:a -c:v libx264 -preset veryfast -bf 2 -g 125 -keyint_min 125 \
        -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 96k "$d/plain.mp4" 2>/dev/null \
        || { echo "could not build the fixture"; return 1; }
    printf '00:00:00.000 Opening\n00:00:02.086 Wanted\n00:00:04.171 After\n' > "$d/chaps.txt"
    MP4Box -quiet -add "$d/plain.mp4" -chap "$d/chaps.txt" -new "$d/src.mp4" 2>/dev/null \
        || { echo "could not add chapters"; return 1; }
    ffmpeg -v error -y -i "$d/src.mp4" -map 0 -c copy "$d/via.mkv" 2>/dev/null \
        && ffmpeg -v error -y -i "$d/via.mkv" -map 0:v -map '0:a?' -c copy "$d/rounded.mp4" 2>/dev/null \
        || { echo "could not build the remuxed fixture"; return 1; }

    # first_md5 FILE: the first video packet, in decode order, by content.
    first_md5() {
        ffprobe -v error -select_streams v:0 -read_intervals '%+#1' -show_entries packet=data_hash \
            -show_data_hash MD5 -of default=nw=1:nk=1 "$1" 2>/dev/null | awk 'NR == 1'
    }
    # keyframe_md5 FILE TIME: the keyframe packet at TIME as ffprobe prints it.
    keyframe_md5() {
        ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags,data_hash \
            -show_data_hash MD5 -of csv=p=0 "$1" 2>/dev/null \
            | awk -F, -v t="$2" '$1 == t && $2 ~ /K/ && !n++ { print $3 }'
    }

    # 1. The remuxed MP4: the chosen keyframe, and the record says so.
    out=$("$tool" --from Wanted --to Wanted -o "$d/rounded_cut.mp4" "$d/rounded.mp4" 2>&1) \
        || { echo "the remuxed MP4 was not cut: $out"; return 1; }
    local start
    start=$(python3 -c 'import json,sys; print("%.6f" % json.load(open(sys.argv[1]))["actual_start_secs"])' \
        "$d/rounded_cut.annotations/extract_record.json") || { echo "no record"; return 1; }
    [[ $(first_md5 "$d/rounded_cut.mp4") == "$(keyframe_md5 "$d/rounded.mp4" "$start")" ]] \
        || { echo "the extract does not begin with the keyframe its record names ($start s)"; return 1; }
    awk -v s="$start" 'BEGIN { exit !(s > 2.0 && s < 2.2) }' \
        || { echo "the record's start $start s is not the keyframe at the 2.086 mark"; return 1; }

    # 2. Matroska is refused by content, under its own name or an MP4 name.
    cp "$d/via.mkv" "$d/disguised.mp4"
    local input
    for input in "$d/via.mkv" "$d/disguised.mp4"; do
        out=$("$tool" --from Wanted --to Wanted -o "$d/refused.mp4" "$input" 2>&1); rc=$?
        (( rc == 2 )) && grep -q 'is not an MP4' <<<"$out" \
            || { echo "${input##*/}: exit $rc, expected a refusal: $out"; return 1; }
        [[ ! -e $d/refused.mp4 ]] || { echo "${input##*/}: an extract was written"; return 1; }
    done
    "$tool" --list "$d/via.mkv" >/dev/null 2>&1 || { echo "--list should read any container"; return 1; }

    # 3. The output is always an MP4, so it must be named as one.
    out=$("$tool" --from Wanted --to Wanted -o "$d/named.mkv" "$d/src.mp4" 2>&1); rc=$?
    (( rc == 2 )) && grep -q 'must end in .mp4' <<<"$out" && [[ ! -e $d/named.mkv ]] \
        || { echo "an .mkv output name was not refused (exit $rc): $out"; return 1; }

    # 4. Injected faults through an ffmpeg shim that moves the copy's -ss back by
    # SS_SHIFT and lengthens its -t by T_SHIFT: a seek that lands a GOP early
    # (even under --max-snap 0), and a copy that runs a second long. Neither
    # may write anything.
    mkdir -p "$d/fault"
    printf '#!/usr/bin/env bash\nargs=()\nwhile (( $# )); do\n  case $1 in\n    -ss) args+=(-ss "$(awk -v v="$2" -v s="${SS_SHIFT:-0}" '\''BEGIN { v -= s; if (v < 0) v = 0; printf "%%.6f", v }'\'')"); shift 2 ;;\n    -t) args+=(-t "$(awk -v v="$2" -v s="${T_SHIFT:-0}" '\''BEGIN { printf "%%.6f", v + s }'\'')"); shift 2 ;;\n    *) args+=("$1"); shift ;;\n  esac\ndone\nexec %q "${args[@]}"\n' \
        "$(command -v ffmpeg)" > "$d/fault/ffmpeg"
    chmod +x "$d/fault/ffmpeg"
    out=$(SS_SHIFT=1 PATH="$d/fault:$PATH" "$tool" --from After --to After --max-snap 0 \
        -o "$d/early.mp4" "$d/src.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q 'the copy began at the source keyframe at 2.0' <<<"$out" \
        || { echo "an early start was not refused (exit $rc): $out"; return 1; }
    [[ ! -e $d/early.mp4 && ! -e $d/early.annotations ]] || { echo "the early extract was written"; return 1; }
    out=$(T_SHIFT=1 PATH="$d/fault:$PATH" "$tool" --from Wanted --to Wanted -o "$d/long.mp4" "$d/src.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q 'more than 0.25 s apart' <<<"$out" \
        || { echo "an overlong extract was not refused (exit $rc): $out"; return 1; }
    [[ ! -e $d/long.mp4 ]] || { echo "the overlong extract was written"; return 1; }

    # Pieces encoded separately and joined by stream copy repeat byte-identical
    # packets: video only, no B-frames, constant QP, one thread.
    piece() {
        ffmpeg -hide_banner -v error -y -f lavfi -i "$1" -c:v libx264 -threads 1 -preset veryfast \
            -bf 0 -qp 20 -g 600 -sc_threshold 0 -pix_fmt yuv420p "$2" 2>/dev/null
    }
    # join_with_chapters OUT TITLE... PIECE...: joins the pieces and marks a
    # chapter, titled in order, at each of the joined file's keyframes.
    join_with_chapters() {
        local out=$1 count=$2; shift 2
        local -a titles=("${@:1:count}") pieces=("${@:count+1}") keys
        local p i
        : > "$d/list.txt"
        for p in "${pieces[@]}"; do printf "file '%s'\n" "$p" >> "$d/list.txt"; done
        ffmpeg -v error -y -f concat -safe 0 -i "$d/list.txt" -c copy "$d/joined.mp4" 2>/dev/null || return 1
        mapfile -t keys < <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags \
            -of csv=p=0 "$d/joined.mp4" | awk -F, '$2 ~ /K/ { print $1 }')
        : > "$d/joined_chapters.txt"
        for i in "${!titles[@]}"; do
            awk -v s="${keys[i]}" -v t="${titles[i]}" \
                'BEGIN { printf "%02d:%02d:%06.3f %s\n", int(s / 3600), int(s / 60) % 60, s - int(s / 60) * 60, t }' \
                >> "$d/joined_chapters.txt"
        done
        MP4Box -quiet -add "$d/joined.mp4" -chap "$d/joined_chapters.txt" -new "$out" 2>/dev/null
    }

    # 5. Identical keyframes, different pictures after them: two pieces open
    # with the same black frame. A seek moved back onto the first of them, with
    # the end kept so the length still passes, must be refused, not certified.
    piece "testsrc2=size=320x240:rate=30:duration=1.8" "$d/p1.mp4"
    piece "color=c=black:size=320x240:rate=30:duration=0.0334[k];testsrc2=size=320x240:rate=30:duration=0.0667,hue=h=90[x];[k][x]concat=n=2:v=1:a=0" "$d/p2.mp4"
    piece "color=c=black:size=320x240:rate=30:duration=0.0334[k];testsrc=size=320x240:rate=30:duration=0.9667[x];[k][x]concat=n=2:v=1:a=0" "$d/p3.mp4"
    piece "testsrc2=size=320x240:rate=30:duration=1.0,hue=h=200" "$d/p4.mp4"
    join_with_chapters "$d/repeat.mp4" 4 Opening Before Wanted After \
        "$d/p1.mp4" "$d/p2.mp4" "$d/p3.mp4" "$d/p4.mp4" || { echo "could not build the repeated-keyframe fixture"; return 1; }
    local -a keyed
    mapfile -t keyed < <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags,data_hash \
        -show_data_hash MD5 -of csv=p=0 "$d/repeat.mp4" | awk -F, '$2 ~ /K/ { print $1 "," $3 }')
    [[ ${keyed[1]##*,} == "${keyed[2]##*,}" ]] \
        || { echo "fixture: the keyframes at ${keyed[1]%%,*} and ${keyed[2]%%,*} are not identical"; return 1; }
    local gap; gap=$(awk -v a="${keyed[1]%%,*}" -v b="${keyed[2]%%,*}" 'BEGIN { printf "%.6f", b - a }')
    out=$(SS_SHIFT=$gap T_SHIFT=$gap PATH="$d/fault:$PATH" "$tool" --from Wanted --to Wanted --max-snap 0 \
        -o "$d/repeat_early.mp4" "$d/repeat.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q "the copy began at the source keyframe at ${keyed[1]%%,*}s" <<<"$out" \
        || { echo "a start on an identical earlier keyframe was not refused (exit $rc): $out"; return 1; }
    [[ ! -e $d/repeat_early.mp4 ]] || { echo "the misplaced extract was written"; return 1; }
    out=$("$tool" --from Wanted --to Wanted -o "$d/repeat_cut.mp4" "$d/repeat.mp4" 2>&1) \
        || { echo "the correct cut of the repeated-keyframe fixture failed: $out"; return 1; }

    # 6. A piece repeated three times: the extract matches more than one place,
    # so where it begins cannot be established and nothing is written.
    piece "testsrc2=size=320x240:rate=30:duration=2,hue=h=45" "$d/same.mp4"
    join_with_chapters "$d/periodic.mp4" 3 One Two Three "$d/same.mp4" "$d/same.mp4" "$d/same.mp4" \
        || { echo "could not build the periodic fixture"; return 1; }
    out=$("$tool" --from Two --to Two -o "$d/periodic_cut.mp4" "$d/periodic.mp4" 2>&1); rc=$?
    (( rc == 1 )) && grep -q 'where it begins cannot be established' <<<"$out" \
        && [[ ! -e $d/periodic_cut.mp4 ]] \
        || { echo "an ambiguous start was not refused (exit $rc): $out"; return 1; }

    # 7. A discontinuous extract keeps each range's evidence and the length the
    # joined file was checked against.
    out=$("$tool" --range Opening Opening --range After After -o "$d/multi.mp4" "$d/src.mp4" 2>&1) \
        || { echo "the discontinuous extract failed: $out"; return 1; }
    python3 - "$d/multi.annotations/extract_record.json" <<'PY' || { echo "the combined record lacks its evidence"; return 1; }
import json
import sys

record = json.load(open(sys.argv[1]))
assert len(record["ranges"]) == 2, record["ranges"]
for part in record["ranges"]:
    for key in ("planned_duration_secs", "output_duration_secs", "first_video_packet_md5",
                "start_verified_packets", "actual_start_secs"):
        assert key in part, f"range lacks {key}"
    assert part["start_verified_packets"] > 0
assert abs(record["planned_duration_secs"]
           - sum(p["planned_duration_secs"] for p in record["ranges"])) < 1e-5
assert abs(record["ranges_duration_secs"]
           - sum(p["output_duration_secs"] for p in record["ranges"])) < 0.002
assert abs(record["output_duration_secs"] - record["ranges_duration_secs"]) <= 0.25
assert record["ranges_video_packets"] > 0
PY
}

# ------------------------------------------------------------- PSNRf fields
# The PSNRf check compares a frame's two fields against each other, so a
# dropped or mistracked field shows up as a sharp drop. Two properties matter
# and neither is implied by the other: that dips are FOUND where the damage is,
# and that each dip carries a timestamp you can actually seek to.
#
# The timestamp half was broken in exactly the way a summary-only assertion
# would miss. The parser read pts_time from ffmpeg's psnr stats; this ffmpeg
# emits no such field, so every dip was reported at 00:00:00.000 while the
# counts and dB figures stayed perfectly correct.
t_psnrf_field_analysis() {
    local d; d=$(workdir psnrf fields_damaged.mkv fields_clean.mkv)
    local tool="$ROOT/capture/QualityChecks/hi8_quality.sh"

    ( cd "$d" && timeout 600 bash "$tool" --no-histogram fields_damaged.mkv ) \
        >"$d/damaged.out" 2>&1 || { echo "damaged run failed: $(tail -3 "$d/damaged.out")"; return 1; }
    local dir; dir=$(find "$d" -maxdepth 1 -type d -name 'hi8_quality_*' | head -1)
    [[ -n $dir ]] || { echo "no output directory produced"; return 1; }
    local log="$dir/psnrf_a.log" report="$dir/report.txt"
    [[ -f $log && -f $report ]] || { echo "psnrf_a.log or report.txt missing"; return 1; }

    # The damage occupies 1.0-1.5 s of a 29.97 fps fixture: frames 31-45.
    local dips; dips=$(grep -c '^frame=' "$log")
    (( dips == 15 )) || { echo "expected 15 dips, found $dips"; return 1; }

    local first; first=$(grep -m1 '^frame=' "$log")
    grep -q '^frame=31 ' <<<"$first" \
        || { echo "first dip should be frame 31, got: $first"; return 1; }

    # The assertion that matters: a real timestamp, not 00:00:00.000.
    grep -q 'time=00:00:01\.001' <<<"$first" \
        || { echo "frame 31 should sit at 00:00:01.001, got: $first"; return 1; }
    # Tested with "! grep -q", not "grep -c ... = 0": grep -c exits 1 when it
    # counts nothing, and this suite runs under pipefail, so the correct answer
    # would read as a failure.
    ! grep -q 'time=00:00:00\.000' "$log" \
        || { echo "some dips carry a zero timestamp; pts_time parsing has regressed"; return 1; }
    ! grep -q 'time=unavailable' "$log" \
        || { echo "frame rate should have been readable for this fixture"; return 1; }

    # Timestamps must advance with frame numbers, not merely be non-zero.
    awk -F'time=' '/^frame=/ { split($2, t, " "); print t[1] }' "$log" \
        | awk 'NR > 1 && $0 <= prev { bad = 1 } { prev = $0 } END { exit bad }' \
        || { echo "dip timestamps do not increase monotonically"; return 1; }

    # And the summary has to reach the report a reader actually opens.
    grep -q 'Dips below 30 dB' "$report" \
        || { echo "PSNRf summary is absent from report.txt"; return 1; }
    grep -qE 'Min  PSNRf .*1[0-9]\.' "$report" \
        || { echo "report does not carry the low minimum from the damaged window"; return 1; }

    # A clean capture must not manufacture dips.
    rm -rf "$d"/hi8_quality_*
    ( cd "$d" && timeout 600 bash "$tool" --no-histogram fields_clean.mkv ) \
        >"$d/clean.out" 2>&1 || { echo "clean run failed: $(tail -3 "$d/clean.out")"; return 1; }
    dir=$(find "$d" -maxdepth 1 -type d -name 'hi8_quality_*' | head -1)
    dips=$(grep -c '^frame=' "$dir/psnrf_a.log" || true)
    (( dips == 0 )) || { echo "clean fixture produced $dips dip(s)"; return 1; }
}

# When the analysis yields nothing the run must degrade to N/A, not abort. The
# script is under "set -euo pipefail", where a grep that matches nothing takes
# the pipeline -- and with it the whole run -- down at the assignment. That
# cannot be provoked with a real capture, so ffmpeg is stubbed for the one
# invocation that computes PSNR and left alone for every other.
t_psnrf_unavailable_degrades() {
    local d; d=$(workdir psnrfstub fields_damaged.mkv)
    local tool="$ROOT/capture/QualityChecks/hi8_quality.sh"
    local real; real=$(command -v ffmpeg) || { echo "ffmpeg not found"; return 1; }

    mkdir -p "$d/bin"
    cat > "$d/bin/ffmpeg" <<STUB
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in *"psnr=stats_file=-"*) exit 0 ;; esac
done
exec "$real" "\$@"
STUB
    chmod +x "$d/bin/ffmpeg"

    ( cd "$d" && PATH="$d/bin:$PATH" timeout 600 bash "$tool" --no-histogram fields_damaged.mkv ) \
        >"$d/out" 2>&1
    local rc=$?
    (( rc == 0 )) \
        || { echo "run aborted (exit $rc) instead of degrading: $(tail -3 "$d/out")"; return 1; }

    local dir; dir=$(find "$d" -maxdepth 1 -type d -name 'hi8_quality_*' | head -1)
    [[ -n $dir && -f $dir/report.txt ]] \
        || { echo "no report produced; the run stopped early"; return 1; }
    grep -q 'PSNRf analysis unavailable' "$dir/psnrf_a.log" \
        || { echo "the unavailable case was not recorded in psnrf_a.log"; return 1; }
    # The rest of the report must still be there: one missing metric is not a
    # reason to lose the dropout and signalstats work that already succeeded.
    grep -q 'Dropout' "$dir/report.txt" || grep -q 'YDIF' "$dir/report.txt" \
        || { echo "report lost its other sections when PSNRf was unavailable"; return 1; }
}

# ------------------------------------------------- DV conversion audit
# The tool answers one question -- does the .dv hold as many frames as the AVI
# it came from -- from two independent measurements: ffprobe's container index
# for the AVI, and arithmetic on file size for the DV. Both halves need
# exercising, because a wrong frame size or a mispaired file produces a
# confident number rather than an error.
#
# Frame sizes are fixed: 120000 bytes NTSC, 144000 PAL. The fixtures are built
# by truncating a real DV stream to an exact frame count, so the expected
# answers are arithmetic rather than guesses.
t_audit_dv_conversion() {
    local d; d=$(workdir dvaudit ntsc.dv)
    local tool="$ROOT/dv/audit_dv_conversion.sh"
    mkdir -p "$d/avi" "$d/dv" "$d/logs" "$d/empty"

    # A 30-frame NTSC AVI, and DVs derived from the same stream.
    ffmpeg -hide_banner -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$d/avi/tape_a.avi" \
        || { echo "could not build the AVI fixture"; return 1; }
    cp "$d/ntsc.dv" "$d/dv/tape_a.dv"
    touch -r "$d/avi/tape_a.avi" "$d/dv/tape_a.dv"

    local out rc
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "matching pair should exit 0, got $rc: $out"; return 1; }
    grep -q 'match' <<<"$out" || { echo "matching pair not reported: $out"; return 1; }
    grep -q 'Matching:      1' <<<"$out" || { echo "summary wrong: $out"; return 1; }

    # One frame short: a whole number of frames, so not truncation.
    cp "$d/avi/tape_a.avi" "$d/avi/tape_b.avi"
    head -c $((29 * 120000)) "$d/ntsc.dv" > "$d/dv/tape_b.dv"
    touch -r "$d/avi/tape_b.avi" "$d/dv/tape_b.dv"
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "a frame-count difference must exit 1, got $rc"; return 1; }
    grep -qE 'tape_b.*DIFFERS' <<<"$out" || { echo "difference not reported: $out"; return 1; }
    grep -qE 'tape_b .*-1' <<<"$out" || { echo "delta should be -1: $out"; return 1; }

    # Half a frame short: truncation, and the remainder must be named.
    rm -f "$d/avi/tape_b.avi" "$d/dv/tape_b.dv"
    cp "$d/avi/tape_a.avi" "$d/avi/tape_c.avi"
    head -c $((29 * 120000 + 60000)) "$d/ntsc.dv" > "$d/dv/tape_c.dv"
    touch -r "$d/avi/tape_c.avi" "$d/dv/tape_c.dv"
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "mid-frame truncation must exit 1, got $rc"; return 1; }
    grep -q 'TRUNCATED mid-frame (60000 bytes over)' <<<"$out" \
        || { echo "truncation remainder not reported: $out"; return 1; }

    # A capture with no .dv is not comparable, and not a failure on its own.
    rm -f "$d/avi/tape_c.avi" "$d/dv/tape_c.dv"
    cp "$d/avi/tape_a.avi" "$d/avi/tape_d.avi"
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "a missing counterpart alone should not fail: $out"; return 1; }
    grep -q 'no matching .dv' <<<"$out" || { echo "missing .dv not reported: $out"; return 1; }
    grep -q 'Not comparable: 1' <<<"$out" || { echo "not-comparable count wrong: $out"; return 1; }
    rm -f "$d/avi/tape_d.avi"

    # _original.dv wins over a trimmed derivative of the same stem: pairing
    # against the trimmed file would report a shortfall that is not loss.
    head -c $((20 * 120000)) "$d/ntsc.dv" > "$d/dv/tape_a_trimmed_stand_in.dv"
    mv "$d/dv/tape_a.dv" "$d/dv/tape_a_original.dv"
    head -c $((20 * 120000)) "$d/ntsc.dv" > "$d/dv/tape_a.dv"
    touch -r "$d/avi/tape_a.avi" "$d/dv/tape_a.dv" "$d/dv/tape_a_original.dv"
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "_original.dv should have been preferred, got exit $rc: $out"; return 1; }
    grep -q 'paired with tape_a_original.dv' <<<"$out" \
        || { echo "the _original pairing was not announced: $out"; return 1; }
    rm -f "$d/dv/tape_a_trimmed_stand_in.dv" "$d/dv/tape_a.dv"
    mv "$d/dv/tape_a_original.dv" "$d/dv/tape_a.dv"
    touch -r "$d/avi/tape_a.avi" "$d/dv/tape_a.dv"
}

# The capture log is a third, independent count, and the only one that reflects
# what the tape delivered. It is matched by an exact stem-derived prefix: a
# loose glob would pick up the neighbouring session's log and report its total
# against this file, which is worse than reporting nothing.
t_audit_dv_conversion_logs() {
    local d; d=$(workdir dvauditlog ntsc.dv)
    local tool="$ROOT/dv/audit_dv_conversion.sh"
    mkdir -p "$d/avi" "$d/dv" "$d/logs"
    ffmpeg -hide_banner -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$d/avi/hi8_19950622-19950715.avi" \
        || { echo "could not build the AVI fixture"; return 1; }
    cp "$d/ntsc.dv" "$d/dv/hi8_19950622-19950715.dv"
    touch -r "$d/avi/hi8_19950622-19950715.avi" "$d/dv/hi8_19950622-19950715.dv"

    # 30 NTSC frames is 1.001 s; the tool converts the duration, not any of the
    # several "N frames" strings a log carries.
    printf 'Capture summary\nDuration: 0:00:01 (1.001000s)\n' \
        > "$d/logs/19950622_19950715_20260101.log"
    local out
    out=$(bash "$tool" --log-dir "$d/logs" "$d/avi" "$d/dv" 2>&1)
    grep -q 'capture log: 30' <<<"$out" \
        || { echo "the matched capture log count is missing: $out"; return 1; }

    # Two candidates for one stem: say nothing rather than guess.
    printf 'Capture summary\nDuration: 0:00:02 (2.002000s)\n' \
        > "$d/logs/19950622_19950715_20260102.log"
    out=$(bash "$tool" --log-dir "$d/logs" "$d/avi" "$d/dv" 2>&1)
    grep -q 'capture log:' <<<"$out" \
        && { echo "an ambiguous log pair should be ignored, not reported: $out"; return 1; }
    grep -q 'match' <<<"$out" || { echo "the comparison itself should still run: $out"; return 1; }
}

# PAL frames are 144000 bytes, not 120000. Getting this wrong turns a correct
# PAL pair into a confident, wrong frame count rather than an error.
t_audit_dv_conversion_pal() {
    local d; d=$(workdir dvauditpal)
    local tool="$ROOT/dv/audit_dv_conversion.sh"
    mkdir -p "$d/avi" "$d/dv"
    ffmpeg -hide_banner -v error -y -f lavfi -i 'testsrc2=size=720x576:rate=25:duration=1' \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
        -map 0:v -map 1:a -target pal-dv "$d/pal.dv" 2>/dev/null \
        || { echo "could not build a PAL DV fixture"; return 1; }
    ffmpeg -hide_banner -v error -y -i "$d/pal.dv" -r 25 -c copy "$d/avi/pal_tape.avi" \
        || { echo "could not wrap the PAL DV"; return 1; }
    cp "$d/pal.dv" "$d/dv/pal_tape.dv"
    touch -r "$d/avi/pal_tape.avi" "$d/dv/pal_tape.dv"

    local size; size=$(stat -c%s "$d/pal.dv")
    (( size % 144000 == 0 )) \
        || { echo "PAL fixture is not a whole number of 144000-byte frames"; return 1; }

    local out rc
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "a matching PAL pair should exit 0, got $rc: $out"; return 1; }
    grep -q 'match' <<<"$out" \
        || { echo "PAL pair not recognised -- 120000-byte arithmetic?: $out"; return 1; }
}

# --quiet, awkward names, and the empty directory.
t_audit_dv_conversion_edges() {
    local d; d=$(workdir dvauditedge ntsc.dv)
    local tool="$ROOT/dv/audit_dv_conversion.sh"
    mkdir -p "$d/avi" "$d/dv" "$d/empty"

    local awkward='tape a & b — ünïcode'
    ffmpeg -hide_banner -v error -y -i "$d/ntsc.dv" -r 30000/1001 -c copy "$d/avi/${awkward}.avi" \
        || { echo "could not build an awkwardly named AVI"; return 1; }
    cp "$d/ntsc.dv" "$d/dv/${awkward}.dv"
    touch -r "$d/avi/${awkward}.avi" "$d/dv/${awkward}.dv"
    # And one whose name begins with a hyphen.
    cp "$d/avi/${awkward}.avi" "$d/avi/-leading.avi"
    head -c $((29 * 120000)) "$d/ntsc.dv" > "$d/dv/-leading.dv"
    touch -r "$d/avi/-leading.avi" "$d/dv/-leading.dv"

    local out rc
    out=$(bash "$tool" "$d/avi" "$d/dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "the hyphen-named mismatch should exit 1, got $rc: $out"; return 1; }
    grep -q "$awkward" <<<"$out" || { echo "awkward name mangled or dropped: $out"; return 1; }
    grep -q -- '-leading' <<<"$out" || { echo "hyphen-led name not handled: $out"; return 1; }

    # --quiet keeps the disagreements and the summary, and drops the matches.
    local quiet
    quiet=$(bash "$tool" --quiet "$d/avi" "$d/dv" 2>&1)
    grep -q -- '-leading' <<<"$quiet" || { echo "--quiet hid a disagreement: $quiet"; return 1; }
    grep -q 'Differing:     1' <<<"$quiet" || { echo "--quiet dropped the summary: $quiet"; return 1; }
    grep -q "$awkward" <<<"$quiet" \
        && { echo "--quiet should not list matching files: $quiet"; return 1; }

    # Having compared nothing is a usage error, not a pass. The likeliest way to
    # reach it is a mistyped directory that happens to exist, and the two
    # arguments can be wrong independently, so each is reported on its own.
    out=$(bash "$tool" "$d/empty" "$d/empty" 2>&1); rc=$?
    (( rc == 2 )) || { echo "an empty AVI directory must exit 2, got $rc: $out"; return 1; }
    grep -q 'no .avi files' <<<"$out" \
        || { echo "the empty run did not say what was wrong: $out"; return 1; }

    mkdir -p "$d/nodv"
    cp "$d/avi/${awkward}.avi" "$d/nodv/lonely.avi"
    out=$(bash "$tool" "$d/nodv" "$d/empty" 2>&1); rc=$?
    (( rc == 2 )) || { echo "AVIs with no .dv at all must exit 2, got $rc: $out"; return 1; }
    grep -q 'none had a .dv to compare against' <<<"$out" \
        || { echo "a wrong DV directory was not called out: $out"; return 1; }
}

# The wrapper requires explicit output-policy settings. Verify that each choice
# reaches the encoder and changes the resulting media as documented.
#
# Dimensions and frame rate are used as the probe because they are properties
# of the output rather than of the command line: an assertion on the arguments
# passed to enhance_video.sh would still pass if enhance_video.sh ignored them.
t_batch_enhance_video_explicit_settings() {
    local d; d=$(workdir enhance_vhs_explicit ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local source="$d/ntsc.dv"
    local out rc file dims fps

    # Source type selects hi8dv rather than VHS denoising.
    mkdir -p "$d/hi8"
    out=$("$wrapper" --no-chapters --source-type hi8 --scale 1 --frame-rate 30 --crf 23 --audio aac \
        --yes --output-dir "$d/hi8" \
        "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "Hi8 explicit-settings run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/hi8" -maxdepth 1 -type f -name '*.mp4' -print -quit)
    [[ -n $file ]] || { echo "Hi8 AAC settings did not create MP4 output"; return 1; }
    [[ ${file##*/} == *_crf23_* ]] \
        || { echo "filename does not identify CRF 23: ${file##*/}"; return 1; }
    grep -qF 'Source:  hi8 (hi8dv profile)' <<<"$out" \
        || { echo "Hi8 did not select the hi8dv profile: $out"; return 1; }
    grep -qF 'Settings: 1x, CRF 23, ~30fps, aac' <<<"$out" \
        || { echo "Hi8 settings summary was wrong: $out"; return 1; }
    grep -qF 'hqdn3d=2:3:5:5' <<<"$out" \
        || { echo "30fps Hi8 run did not use the 30fps denoise variant: $out"; return 1; }

    # Changing only frame rate selects the field-rate denoise variant as well
    # as bwdif mode=1; the profile runs after deinterlacing.
    mkdir -p "$d/hi8-60fps"
    out=$("$wrapper" --no-chapters --source-type hi8 --scale 1 --frame-rate 60 --crf 20 --audio pcm \
        --yes --output-dir "$d/hi8-60fps" \
        "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "Hi8 60fps run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/hi8-60fps" -maxdepth 1 -type f \( -name '*.mkv' -o -name '*.mp4' \) -print -quit)
    [[ -n $file && ${file##*/} == *_crf20_* ]] \
        || { echo "60fps filename does not identify CRF 20: ${file##*/}"; return 1; }
    grep -qF 'Settings: 1x, CRF 20, ~60fps, pcm' <<<"$out" \
        || { echo "Hi8 60fps settings summary was wrong: $out"; return 1; }
    grep -qF 'hqdn3d=2:3:2.5:2.5' <<<"$out" \
        || { echo "60fps Hi8 run did not use the 60fps denoise variant: $out"; return 1; }

    # Native Digital8 selects the lighter dv profile and, unlike analog tape,
    # inherits its 0px mask because there is no head-switching band to cover.
    mkdir -p "$d/digital8"
    out=$("$wrapper" --no-chapters --source-type digital8 --scale 1 --frame-rate 30 --crf 23 --audio aac --yes \
        --output-dir "$d/digital8" "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "Digital8 explicit-settings run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/digital8" -maxdepth 1 -type f -name '*.mp4' -print -quit)
    [[ -n $file ]] || { echo "Digital8 AAC settings did not create MP4 output"; return 1; }
    [[ ${file##*/} == *_dv_30fps_crf23_mask0_* ]] \
        || { echo "Digital8 filename does not identify dv/CRF23/mask0: ${file##*/}"; return 1; }
    grep -qF 'Source:  digital8 (dv profile)' <<<"$out" \
        || { echo "Digital8 did not select the dv profile: $out"; return 1; }
    grep -qF 'Light-moderate denoise. MiniDV/Digital8/DV AVI.' <<<"$out" \
        || { echo "Digital8 did not use the dv filter description: $out"; return 1; }

    # Explicit 2x, ~60 fps output. The fixture is 720x480, so 1440x960.
    mkdir -p "$d/high"
    out=$("$wrapper" --no-chapters --source-type vhs --scale 2 --frame-rate 60 --crf 16 --audio pcm \
        --yes --output-dir "$d/high" \
        "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "2x field-rate run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/high" -maxdepth 1 -type f \( -name '*.mkv' -o -name '*.mp4' \) -print -quit)
    [[ -n $file ]] || { echo "2x field-rate run produced no output"; return 1; }
    [[ ${file##*/} == *_crf16_* ]] \
        || { echo "high filename does not identify CRF 16: ${file##*/}"; return 1; }
    dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of default=nw=1:nk=1 "$file" | paste -sd x -)
    [[ $dims == 1440x960 ]] \
        || { echo "--scale 2 should produce 1440x960, got $dims"; return 1; }
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
        -of default=nw=1:nk=1 "$file")
    awk -F/ -v r="$fps" 'BEGIN { split(r, a, "/"); exit !(a[1] / a[2] > 50) }' \
        || { echo "--frame-rate 60 should be field-rate, got $fps"; return 1; }

    # Explicit native resolution, ~30 fps, and no AAC/MP4 forcing.
    mkdir -p "$d/native30"
    out=$("$wrapper" --no-chapters --source-type vhs --scale 1 --frame-rate 30 --crf 20 --audio pcm \
        --yes --output-dir "$d/native30" \
        "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "native 30fps run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/native30" -maxdepth 1 -type f \( -name '*.mkv' -o -name '*.mp4' \) -print -quit)
    [[ -n $file ]] || { echo "native 30fps run produced no output"; return 1; }
    dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of default=nw=1:nk=1 "$file" | paste -sd x -)
    [[ $dims == 720x480 ]] \
        || { echo "--scale 1 must keep native dimensions, got $dims"; return 1; }
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
        -of default=nw=1:nk=1 "$file")
    awk -F/ -v r="$fps" 'BEGIN { split(r, a, "/"); exit !(a[1] / a[2] < 40) }' \
        || { echo "--frame-rate 30 should be frame-rate output, got $fps"; return 1; }

    # The scale choices must produce different dimensions.
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=width \
        -of default=nw=1:nk=1 "$d/high"/*) != \
       $(ffprobe -v error -select_streams v:0 -show_entries stream=width \
        -of default=nw=1:nk=1 "$d/native30"/*) ]] \
        || { echo "--scale 1 and --scale 2 produced the same dimensions"; return 1; }

    # --mask reaches the encoder: a bottom mask blacks out the last rows.
    mkdir -p "$d/masked"
    out=$("$wrapper" --no-chapters --source-type vhs --scale 1 --frame-rate 30 --crf 20 --audio pcm \
        --mask 40 --yes \
        --output-dir "$d/masked" "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "--mask run failed: $(tail -5 <<<"$out")"; return 1; }
    file=$(find "$d/masked" -maxdepth 1 -type f \( -name '*.mkv' -o -name '*.mp4' \) -print -quit)
    [[ -n $file ]] || { echo "--mask run produced no output"; return 1; }
    # Crop the bottom 30 rows and check they are black.
    local mean
    mean=$(ffmpeg -hide_banner -v error -i "$file" -vf "crop=iw:30:0:ih-30,signalstats,metadata=print:file=-" \
        -frames:v 1 -f null - 2>/dev/null | awk -F= '/YAVG/ { print $2; exit }')
    awk -v m="${mean:-999}" 'BEGIN { exit !(m < 20) }' \
        || { echo "--mask 40 did not black the bottom rows (YAVG ${mean:-unknown})"; return 1; }
}

# Rejected arguments must all be answered the same way: exit 2, on stderr, with
# a pointer to --help. The script used to exit 2 for an unknown OPTION and 1 for
# an unknown VALUE, printing the latter to stdout, so a caller checking stderr
# saw nothing at all.
t_batch_enhance_video_argument_errors() {
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local case err rc
    while IFS='|' read -r label args expected <&3; do
        # shellcheck disable=SC2086
        err=$(bash "$wrapper" $args 2>&1 >/dev/null); rc=$?
        (( rc == 2 )) || { echo "$label exited $rc, expected 2"; return 1; }
        grep -qF "$expected" <<<"$err" \
            || { echo "$label did not explain itself on stderr: $err"; return 1; }
        grep -qF "for more information" <<<"$err" \
            || { echo "$label omitted the --help pointer"; return 1; }
    done 3<<'CASES'
unknown-option|--definitely-not-an-option|unknown option
removed-quality|--quality regular|unknown option
bad-scale|--scale 3|must be '1' or '2'
scale-no-value|--scale|requires an argument
bad-frame-rate|--frame-rate 24|must be '30' or '60'
frame-rate-no-value|--frame-rate|requires an argument
bad-crf|--crf 52|must be from 0 through 51
crf-no-value|--crf|requires an integer
bad-audio|--audio copy|must be 'pcm' or 'aac'
audio-no-value|--audio|requires an argument
mask-no-value|--mask|requires a numeric argument
mask-negative|--mask -3|non-negative integer
outdir-no-value|--output-dir|requires a directory argument
bad-source-type|--source-type video8|must be 'vhs', 'hi8', or 'digital8'
source-type-no-value|--source-type|requires an argument
no-sources||at least one SOURCE.dv is required
CASES
}

# Chapters are the batch's default, as in the DVD batch. Every source's list is
# checked before the first encode; each mark becomes a keyframe and is embedded;
# an MP4 is remuxed to do that, so its audio is checked again; and a chapter step
# that fails is retried without encoding again.
t_batch_enhance_video_chapters() {
    local d; d=$(workdir enhance_chapters ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local root="$d/root" out rc output
    local -a aac=(--source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes)
    chapters_of() { ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$1"; }
    cp -- "$d/ntsc.dv" "$d/tape.dv"
    cp -- "$d/ntsc.dv" "$d/other.dv"
    mkdir -p -- "$d/tape.annotations"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Inside the shot\n' \
        >"$d/tape.annotations/chapters.txt"

    # One missing list stops the whole batch before anything exists, names the
    # list, and says how to go on without it.
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" "$d/tape.dv" "$d/other.dv" 2>&1); rc=$?
    (( rc == 1 )) || { echo "a missing list exited $rc: $out"; return 1; }
    grep -qF "$d/other.annotations/chapters.txt" <<<"$out" || { echo "the missing list was not named: $out"; return 1; }
    grep -qF -- '--no-chapters' <<<"$out" || { echo "the refusal gave no way on: $out"; return 1; }
    [[ ! -e $root ]] || { echo "the refused batch left a run behind"; return 1; }

    # The mark falls inside a shot, where x264 has no reason to place a
    # keyframe, so a keyframe there is the batch's doing.
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id chaptered "$d/tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "chaptered batch exited $rc: $out"; return 1; }
    output="$root/non-ai/chaptered/videos/tape.mp4"
    grep -qF 'Chapters: forced as keyframes and embedded' <<<"$out" || { echo "the header does not state the chapters: $out"; return 1; }
    [[ $(chapters_of "$output") == $'0.000000\n0.500000' ]] || { echo "embedded chapters: $(chapters_of "$output")"; return 1; }
    ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags -of csv=p=0 "$output" \
        | awk -F, '$2 ~ /K/ && $1 > 0.49 && $1 < 0.51 { found = 1 } END { exit !found }' \
        || { echo "no keyframe at the 0.5 s mark"; return 1; }
    [[ $(grep -c 'A/V delay:     verified' <<<"$out") -eq 2 ]] \
        || { echo "the chaptered file's audio was not checked again: $out"; return 1; }

    # MP4Box failing leaves the encode, reports it, and the same command then
    # adds the chapters to it instead of encoding again.
    mkdir -p -- "$d/tools"
    printf '#!/bin/sh\nexit 1\n' >"$d/tools/MP4Box"
    chmod +x "$d/tools/MP4Box"
    out=$(PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id retry "$d/tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed chapter step reported success: $out"; return 1; }
    grep -qF '[FAIL] Chapters were not embedded for:' <<<"$out" || { echo "the failure was not reported: $out"; return 1; }
    output="$root/non-ai/retry/videos/tape.mp4"
    [[ -s $output && -z $(chapters_of "$output") ]] || { echo "the encode was not kept as it was"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id retry "$d/tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "the retry exited $rc: $out"; return 1; }
    grep -qF 'Already encoded; adding its chapters:' <<<"$out" || { echo "the retry did not name the kept encode: $out"; return 1; }
    grep -qF 'Full decode:' <<<"$out" && { echo "the retry encoded again: $out"; return 1; }
    [[ $(chapters_of "$output") == $'0.000000\n0.500000' ]] || { echo "the retry embedded: $(chapters_of "$output")"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id retry "$d/tape.dv" 2>&1)
    grep -qF '[SKIP] Already completed in this run:' <<<"$out" || { echo "the finished tape was not skipped: $out"; return 1; }

    # A run is not continued with marks other than its files were made with.
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n' >"$d/tape.annotations/chapters.txt"
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id retry "$d/tape.dv" 2>&1); rc=$?
    (( rc != 0 )) && grep -qF 'Run settings differ' <<<"$out" || { echo "a changed list continued the run: $out"; return 1; }

    # An MKV takes its chapters in place, from the list with one mark.
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" --source-type hi8 --scale 1 --frame-rate 60 --crf 23 \
        --audio pcm --yes --run-id pcm "$d/tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "PCM batch exited $rc: $out"; return 1; }
    [[ $(chapters_of "$root/non-ai/pcm/videos/tape.mkv") == 0.000000 ]] \
        || { echo "MKV chapters: $(chapters_of "$root/non-ai/pcm/videos/tape.mkv")"; return 1; }

    # --no-chapters looks for nothing and says so.
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --no-chapters --run-id none "$d/other.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "--no-chapters exited $rc: $out"; return 1; }
    grep -qF 'Chapters: none (--no-chapters)' <<<"$out" || { echo "--no-chapters was not stated: $out"; return 1; }
    [[ -z $(chapters_of "$root/non-ai/none/videos/other.mp4") ]] || { echo "--no-chapters embedded chapters"; return 1; }

    # A real chaptered MP4 kept after its final probe fails must go through
    # the real --verify-existing path, then finish without another encode.
    mkdir -p -- "$d/probe-tools"
    cat >"$d/probe-tools/ffprobe" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *' -select_streams a:0 -show_entries stream=index '* ]]; then
    echo 'injected final audio probe failure' >&2
    exit 1
fi
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$d/probe-tools/ffprobe"
    local real_ffprobe; real_ffprobe=$(command -v ffprobe)
    out=$(REAL_FFPROBE="$real_ffprobe" PATH="$d/probe-tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" \
        "$wrapper" "${aac[@]}" --run-id chaptered-recovery "$d/tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed final probe passed: $out"; return 1; }
    output="$root/non-ai/chaptered-recovery/videos/tape.mp4"
    [[ -s $output.unverified && ! -e $output ]] || { echo "the chaptered encode was not retained: $out"; return 1; }
    [[ $(chapters_of "$output.unverified") == 0.000000 ]] || { echo "the retained encode was not chaptered"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${aac[@]}" --run-id chaptered-recovery "$d/tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "real verification of the chaptered encode failed: $out"; return 1; }
    grep -qF 'Resuming verification without re-encoding:' <<<"$out" \
        || { echo "the chaptered encode was not reused: $out"; return 1; }
    [[ -s $output && ! -e $output.unverified && $(chapters_of "$output") == 0.000000 ]] \
        || { echo "the recovered chaptered output is not complete: $out"; return 1; }
}

# A tape filed elsewhere is given through a link in a working folder that holds
# its chapter list. The frame check measures the tape the link names.
t_batch_enhance_video_linked_source() {
    local d; d=$(workdir enhance_linked_source ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local root="$d/root" out rc
    mkdir -p -- "$d/filed" "$d/work/tape.annotations"
    mv -- "$d/ntsc.dv" "$d/filed/tape.dv"
    ln -s -- "$d/filed/tape.dv" "$d/work/tape.dv"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n' >"$d/work/tape.annotations/chapters.txt"
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" --source-type vhs --scale 1 --frame-rate 60 --crf 23 \
        --audio aac --yes --run-id linked "$d/work/tape.dv" 2>&1); rc=$?
    (( rc == 0 )) || { echo "a linked source exited $rc: $out"; return 1; }
    grep -qF 'Frame count:   verified' <<<"$out" || { echo "the frame count was not verified: $out"; return 1; }
    [[ -s $root/non-ai/linked/videos/tape.mp4 ]] || { echo "no verified copy in the run: $out"; return 1; }
}

# A retry reads back what the encoder reported for its source, so that record
# must be the source's own: a/tape.dv and b/tape.dv are two tapes with one name.
# The first chapter step fails, and the retry must give a's copy a's chapters.
t_batch_enhance_video_same_name_sources() {
    local d; d=$(workdir enhance_same_name ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh" root="$d/root" real n
    local -a run=(--source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --settings-in-name --yes
                  --run-id twins "$d/a/tape.dv" "$d/b/tape.dv")
    titles_of() { ffprobe -v error -show_entries chapter_tags=title -of csv=p=0 "$1" | paste -sd, -; }
    mkdir -p -- "$d/a/tape.annotations" "$d/b/tape.annotations" "$d/tools"
    for n in a b; do cp -- "$d/ntsc.dv" "$d/$n/tape.dv"; done
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Tape a\n' >"$d/a/tape.annotations/chapters.txt"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Tape b\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Tape b later\n' \
        >"$d/b/tape.annotations/chapters.txt"
    real=$(command -v MP4Box)
    cat >"$d/tools/MP4Box" <<STUB
#!/bin/sh
[ -e "$d/failed-once" ] && exec "$real" "\$@"
: >"$d/failed-once"
exit 1
STUB
    chmod +x "$d/tools/MP4Box"
    local out rc
    out=$(PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${run[@]}" 2>&1); rc=$?
    (( rc != 0 )) || { echo "the failed first chapter step reported success: $out"; return 1; }
    out=$(VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${run[@]}" 2>&1); rc=$?
    (( rc == 0 )) || { echo "the retry exited $rc: $out"; return 1; }
    local -a copies
    mapfile -t copies < <(find "$root/non-ai/twins/videos" -name 'tape_*.mp4' | sort)
    (( ${#copies[@]} == 2 )) || { echo "copies: ${copies[*]}"; return 1; }
    [[ $(titles_of "${copies[0]}") == 'Tape a' ]] || { echo "a's copy holds: $(titles_of "${copies[0]}")"; return 1; }
    [[ $(titles_of "${copies[1]}") == 'Tape b,Tape b later' ]] || { echo "b's copy holds: $(titles_of "${copies[1]}")"; return 1; }
    [[ $(find "$root/non-ai/twins/logs" -type f | wc -l) -eq 2 ]] || { echo "the two sources share a log"; return 1; }
}

# The stub reports success, but the audio of `tape` sits 0.3 s late, so only the
# check after embedding can catch it. The file is kept as .unverified, `other`
# still runs, and the batch reports the failure. The next run checks the kept
# file again rather than encoding, finds it still late, and keeps it; deleting
# it is what asks for a new encode.
t_batch_enhance_video_final_audio_failure() {
    local d; d=$(workdir enhance_chapters_audio ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local root="$d/root" stub="$d/enhance-stub" videos="$d/root/non-ai/late/videos" out rc stem
    for stem in tape other; do
        cp -- "$d/ntsc.dv" "$d/$stem.dv"
        mkdir -p -- "$d/$stem.annotations"
        printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n' >"$d/$stem.annotations/chapters.txt"
    done
    cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -eu
input=$1
shift
run_dir= chapters= kept=
printf '%s\n' "$input $*" >>"$TEST_STUB_LOG"
while (($#)); do
    case $1 in
        --run-dir) run_dir=$2; shift 2 ;;
        --chapter-keyframes) chapters=$2; shift 2 ;;
        --verify-existing) kept=$2; shift 2 ;;
        *) shift ;;
    esac
done
stem=${input##*/}; stem=${stem%.*}
late=0; [[ $stem != tape ]] || late=0.3
mkdir -p -- "$run_dir/videos" "$run_dir/artifacts"
output=${kept:-$run_dir/videos/$stem.mp4}
if [[ -z $kept ]]; then
    ffmpeg -v error -y -i "$input" -itsoffset "$late" -i "$input" -map 0:v -map 1:a \
        -vf setpts=PTS-STARTPTS -c:v libx264 -preset ultrafast -c:a aac -f mp4 "$output"
fi
cp -- "$chapters" "$run_dir/artifacts/$stem.chapters.txt"
printf '  A/V start:  video 0.000000s (first presented frame)\n'
printf '%s\n' "✅ Done! Output: $output" "   Chapters: $run_dir/artifacts/$stem.chapters.txt"
STUB
    chmod +x "$stub"
    local stub_log="$d/stub.log"
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" VIDEO_PRESERVATION_ROOT="$root" \
        "$wrapper" --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes --run-id late \
        "$d/tape.dv" "$d/other.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "late audio returned success: $out"; return 1; }
    grep -qF "audio verification failed or could not complete; kept as: $videos/tape.mp4.unverified" <<<"$out" \
        || { echo "the failure does not name the kept file: $out"; return 1; }
    [[ -f $videos/tape.mp4.unverified && ! -e $videos/tape.mp4 ]] \
        || { echo "the late output was not kept as .unverified: $(ls "$videos")"; return 1; }
    [[ -f $videos/other.mp4 ]] || { echo "the batch stopped before the second tape"; return 1; }
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" VIDEO_PRESERVATION_ROOT="$root" \
        "$wrapper" --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes --run-id late \
        "$d/tape.dv" "$d/other.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "the still-late file was accepted: $out"; return 1; }
    grep -q -- "tape.dv .*--verify-existing $videos/tape.mp4.unverified" "$stub_log" \
        || { echo "the kept file was not checked again: $(cat "$stub_log")"; return 1; }
    [[ $(grep -c 'tape.dv' "$stub_log") -eq 2 && $(grep -c 'other.dv' "$stub_log") -eq 1 ]] \
        || { echo "unexpected encoder runs: $(cat "$stub_log")"; return 1; }
    [[ -f $videos/tape.mp4.unverified && ! -e $videos/tape.mp4 ]] \
        || { echo "the still-late file was not kept: $(ls "$videos")"; return 1; }
    rm -- "$videos/tape.mp4.unverified"
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" VIDEO_PRESERVATION_ROOT="$root" \
        "$wrapper" --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes --run-id late \
        "$d/tape.dv" "$d/other.dv" 2>&1)
    [[ $(grep -c 'tape.dv' "$stub_log") -eq 3 && $(grep -c -- '--verify-existing' "$stub_log") -eq 1 ]] \
        || { echo "a deleted file was not encoded again: $(cat "$stub_log")"; return 1; }

    # The audio-presence probe itself can fail after chapters are embedded.
    # Empty stdout then means unchecked, not an audio-free, completed copy.
    mkdir -p -- "$d/tools"
    cat >"$d/tools/ffprobe" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *' -select_streams a:0 -show_entries stream=index '* ]]; then
    echo 'injected audio probe failure' >&2
    exit 1
fi
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$d/tools/ffprobe"
    local real_ffprobe; real_ffprobe=$(command -v ffprobe)
    out=$(REAL_FFPROBE="$real_ffprobe" PATH="$d/tools:$PATH" TEST_STUB_LOG="$stub_log" \
        VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" VIDEO_PRESERVATION_ROOT="$root" \
        "$wrapper" --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes \
        --run-id probe-failed "$d/tape.dv" 2>&1); rc=$?
    (( rc != 0 )) || { echo "an audio probe failure returned success: $out"; return 1; }
    grep -qF "could not probe the chaptered output's audio" <<<"$out" \
        || { echo "the probe failure was not reported: $out"; return 1; }
    videos="$root/non-ai/probe-failed/videos"
    [[ -s $videos/tape.mp4.unverified && ! -e $videos/tape.mp4 ]] \
        || { echo "the unchecked output was not kept as .unverified: $(ls "$videos")"; return 1; }
    [[ -z $(find "$root/non-ai/probe-failed/state" -name '*.output' -print -quit) ]] \
        || { echo "the unchecked output was marked complete"; return 1; }
}

# An encode that failed a check is kept as .unverified, and the next run checks
# it again rather than encoding it, so a check that was wrong costs a
# verification and not an encode. The stub makes the duration check fail for as
# long as it is on the PATH: the file is kept untouched, the batch says how to
# ask for a new encode, and once the check can pass the same command finishes
# the tape from that file, running the checks the failure skipped.
t_batch_enhance_video_recovers_unverified() {
    local d; d=$(workdir enhance_recovery ntsc.dv)
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh" root="$d/root" out rc before
    local videos="$root/non-ai/kept/videos" kept copy
    local -a run=(--source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --settings-in-name --yes
                  --run-id kept "$d/hi8_tape.dv")
    cp -- "$d/ntsc.dv" "$d/hi8_tape.dv"
    mkdir -p -- "$d/hi8_tape.annotations" "$d/tools"
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\nCHAPTER02=00:00:00.500\nCHAPTER02NAME=Inside\n' \
        >"$d/hi8_tape.annotations/chapters.txt"
    cat >"$d/tools/ffprobe" <<'STUB'
#!/usr/bin/env bash
args=" $* "
last=${!#}
if [[ $args == *' -select_streams v:0 '* && $args == *' -show_entries stream=duration '* \
        && $last == */non-ai/*/videos/* ]]; then
    printf '999.000000\n'
else
    exec "$REAL_FFPROBE" "$@"
fi
STUB
    chmod +x "$d/tools/ffprobe"
    local real_ffprobe; real_ffprobe=$(command -v ffprobe)
    failing() { REAL_FFPROBE="$real_ffprobe" PATH="$d/tools:$PATH" VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${run[@]}" 2>&1; }
    passing() { VIDEO_PRESERVATION_ROOT="$root" "$wrapper" "${run[@]}" 2>&1; }

    out=$(failing); rc=$?
    (( rc != 0 )) || { echo "the forced failure passed: $out"; return 1; }
    kept=$(find "$videos" -name '*.mp4.unverified')
    [[ -n $kept && $(wc -l <<<"$kept") -eq 1 ]] || { echo "kept: $(ls "$videos")"; return 1; }
    before=$(sha256sum -- "$kept")

    # A destination conflict is refused before another full verification,
    # keeping both files and giving a recovery-specific diagnostic.
    printf 'an existing final output' > "${kept%.unverified}"
    out=$(failing); rc=$?
    (( rc != 0 )) || { echo "a recovery destination conflict passed: $out"; return 1; }
    grep -qF 'Recovery destination already exists:' <<<"$out" \
        || { echo "the destination conflict was not explained: $out"; return 1; }
    grep -qF 'Resuming verification' <<<"$out" \
        && { echo "verification started despite the destination conflict: $out"; return 1; }
    [[ $(sha256sum -- "$kept") == "$before" && $(cat -- "${kept%.unverified}") == 'an existing final output' ]] \
        || { echo "a destination conflict changed an earlier file"; return 1; }
    rm -- "${kept%.unverified}"

    # Still failing: checked again, not encoded, and left as it was.
    out=$(failing); rc=$?
    (( rc != 0 )) || { echo "the second failure passed: $out"; return 1; }
    grep -qF "Already encoded; checking it again: $kept" <<<"$out" || { echo "the kept file was not named: $out"; return 1; }
    grep -qF "delete it to encode this tape again" <<<"$out" || { echo "the way to a new encode was not given: $out"; return 1; }
    [[ $(sha256sum -- "$kept") == "$before" ]] || { echo "the kept file was changed"; return 1; }
    [[ $(find "$videos" -type f | wc -l) -eq 1 ]] || { echo "a second file appeared: $(ls "$videos")"; return 1; }

    # Able to pass: the same file finishes, with the checks that were skipped.
    out=$(passing); rc=$?
    (( rc == 0 )) || { echo "recovery exited $rc: $out"; return 1; }
    copy=${kept%.unverified}
    [[ -f $copy && ! -e $kept ]] || { echo "the verified name was not restored: $(ls "$videos")"; return 1; }
    grep -qF 'Resuming verification without re-encoding:' <<<"$out" || { echo "recovery encoded: $out"; return 1; }
    grep -qF 'Chapter keys:  verified' <<<"$out" || { echo "chapter keys were not verified: $out"; return 1; }
    grep -qF 'Full decode:   verified' <<<"$out" || { echo "the full decode did not run: $out"; return 1; }
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$copy" | wc -l) -eq 2 ]] \
        || { echo "the recovered copy has no chapters"; return 1; }
    python3 - "$root/non-ai/kept/run.json" <<'PY' || { echo "the manifest does not describe the recovered copy"; return 1; }
import json, sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
paths = [v["path"] for v in run["videos"]]
assert run["finished"] and len(paths) == 1 and not paths[0].endswith(".unverified"), run
PY
    out=$(passing)
    grep -qF '[SKIP] Already completed in this run:' <<<"$out" || { echo "the recovered tape was not skipped: $out"; return 1; }
}

# Ctrl-C reaches the whole foreground job: the encoder, and every tee its output
# runs through. ffmpeg finishes a playable file on that signal, and the cleanup's
# first message then meets a dead pipe, which must not keep it from removing the
# truncated file: a rerun would leave it beside the complete copy. The stub
# signals its process group, as the terminal does; setsid keeps that to this job.
# The batch dies at once and the encoder only when ffmpeg returns, hence the wait.
t_batch_enhance_video_signal_to_the_job() {
    local d; d=$(workdir enhance_tee_gone ntsc.dv)
    mkdir -p -- "$d/tools" "$d/out"
    cat >"$d/tools/ffmpeg" <<'STUB'
#!/usr/bin/env bash
trap '' TERM
output=${!#}
printf 'looks finished\n' >"$output"
kill -TERM 0
sleep 0.5
exit 255
STUB
    chmod +x "$d/tools/ffmpeg"
    PATH="$d/tools:$PATH" setsid --wait "$ROOT/video_processing/batch_enhance_video.sh" --no-chapters \
        --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --yes \
        --output-dir "$d/out" "$d/ntsc.dv" >/dev/null 2>&1
    local tries
    for tries in {1..50}; do
        [[ -n $(find "$d/out" -type f -print -quit) ]] || return 0
        sleep 0.1
    done
    echo "the truncated output survived: $(ls "$d/out")"
    return 1
}

# ---------------------------------------------------------------- refusals
# The failure paths matter more than the happy path here: this tool exists to
# produce AAC audio, so anything it cannot convert must be refused loudly and
# must leave nothing resembling a finished file behind.
t_convert_aac_refusals() {
    local d; d=$(workdir aacfail progressive.mp4)

    # A video with no audio: there is nothing to convert.
    ffmpeg -v error -i "$d/progressive.mp4" -an -c:v copy "$d/noaudio.mp4" -y >/dev/null 2>&1 \
        || { echo "could not build an audio-free input"; return 1; }
    local out rc
    out=$("$ROOT/video_processing/convert_aac.sh" "$d/noaudio.mp4" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a file with no audio was accepted and reported success"; return 1; }
    grep -q 'No audio stream' <<<"$out" || { echo "no audio: unhelpful message: $out"; return 1; }
    [[ ! -e $d/noaudio_aac.mp4 ]] || { echo "an output was produced for an audio-free input"; return 1; }

    # A file that is not media at all.
    printf 'not a video\n' >"$d/bogus.mp4"
    out=$("$ROOT/video_processing/convert_aac.sh" "$d/bogus.mp4" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an unreadable file was accepted"; return 1; }
    grep -q 'Not a readable media file' <<<"$out" \
        || { echo "unreadable input misreported as missing audio: $out"; return 1; }
    [[ ! -e $d/bogus_aac.mp4 ]] || { echo "an output was produced for an unreadable input"; return 1; }

    # An existing output must never be overwritten.
    "$ROOT/video_processing/convert_aac.sh" "$d/progressive.mp4" </dev/null >/dev/null 2>&1 \
        || { echo "the valid conversion failed"; return 1; }
    [[ -f $d/progressive_aac.mp4 ]] || { echo "no output from the valid conversion"; return 1; }
    local guard_sum; guard_sum=$(sha256sum <"$d/progressive_aac.mp4")
    out=$("$ROOT/video_processing/convert_aac.sh" "$d/progressive.mp4" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an existing output was silently overwritten"; return 1; }
    grep -q 'Output already exists' <<<"$out" || { echo "overwrite refusal is unclear: $out"; return 1; }
    [[ $(sha256sum <"$d/progressive_aac.mp4") == "$guard_sum" ]] \
        || { echo "the existing output was modified despite the refusal"; return 1; }
}

# ---------------------------------------------------------------- atomicity
# A failed encode must not leave anything that looks like a finished file. The
# danger is specific: the partial carries the exact name the finished output
# would have, so nothing downstream can tell them apart, and a tool that
# refuses to overwrite an existing output will then refuse the retry too.
#
# The failure is forced with a stub ffmpeg placed ahead of the real one on
# PATH. It creates the file it was asked to write and then exits non-zero --
# the worst case, and the one a corrupt source or a full disk produces.
t_failure_leaves_no_partial() {
    local d="$TMPROOT/atomic"; mkdir -p "$d/bin"
    cat >"$d/bin/ffmpeg" <<'STUB'
#!/usr/bin/env bash
out=""
for a in "$@"; do out=$a; done
[[ -n $out && $out != -* ]] && printf 'PARTIAL' >"$out"
echo "[stub ffmpeg] simulated encoder failure" >&2
[[ -n ${FFMPEG_STUB_MARKER-} ]] && printf 'called\n' >>"$FFMPEG_STUB_MARKER"
exit 1
STUB
    chmod +x "$d/bin/ffmpeg"

    local tool fixture rc leftovers case_marker failures=()
    while read -r tool fixture; do
        [[ -z $tool ]] && continue
        local w; w="$d/$(basename "$tool" .sh)"
        mkdir -p "$w"
        cp -- "$FIXTURES/$fixture" "$w/"
        case_marker="$d/$(basename "$tool" .sh)-ffmpeg-called"
        ( cd "$w" && FFMPEG_STUB_MARKER="$case_marker" PATH="$d/bin:$PATH" \
            "$ROOT/$tool" "$fixture" ) </dev/null >/dev/null 2>&1
        rc=$?
        (( rc != 0 )) || failures+=("$tool reported success despite a failed encoder")
        [[ -s $case_marker ]] || failures+=("$tool never reached the failing ffmpeg stub")
        leftovers=$(cd "$w" && find . -mindepth 1 -maxdepth 1 \
            ! -name "$fixture" -printf '%P ')
        [[ -z $leftovers ]] || failures+=("$tool left behind: $leftovers")
    done <<'CASES'
lossless_remux.sh progressive.mkv
video_processing/convert_aac.sh progressive.mp4
CASES

    # This writer asks for confirmation before invoking ffmpeg. Supplying no
    # input would make it fail at the prompt and falsely look atomic without
    # ever reaching the injected encoder failure.
    local dist="$d/encode_distribution_copy" marker="$d/distribution-ffmpeg-called"
    mkdir -p "$dist"
    cp -- "$FIXTURES/interlaced.mpg" "$dist/"
    # --aac: the fixture's audio starts 10 ms before its first frame (MP2
    # encoder delay), and a bitstream copy of such audio is refused before
    # any encoder runs -- which would look atomic without proving anything.
    ( cd "$dist" && printf 'y\n' | FFMPEG_STUB_MARKER="$marker" PATH="$d/bin:$PATH" \
        "$ROOT/video_processing/encode_distribution_copy.sh" --aac interlaced.mpg ) \
        >/dev/null 2>&1
    rc=$?
    (( rc != 0 )) || failures+=("encode_distribution_copy.sh reported success despite a failed encoder")
    [[ -s $marker ]] || failures+=("encode_distribution_copy.sh never reached the failing ffmpeg stub")
    [[ ! -e $dist/interlaced_crf20.mp4 ]] \
        || failures+=("encode_distribution_copy.sh left a final-looking partial output")

    # dvd_remove_segment intentionally preserves hidden, explicitly reported
    # recovery segments after a failed cut. That is not a finished output: the
    # public destination must remain absent and the evidence input unchanged.
    local remove="$d/dvd_remove_segment" remove_marker="$d/remove-ffmpeg-called"
    mkdir -p "$remove"
    cp -- "$FIXTURES/progressive.mp4" "$remove/source.mp4"
    local remove_sum; remove_sum=$(sha256sum <"$remove/source.mp4")
    FFMPEG_STUB_MARKER="$remove_marker" PATH="$d/bin:$PATH" \
        "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        -o "$remove/out.mp4" --crf 20 --preset ultrafast \
        "$remove/source.mp4" 0.5 1.0 </dev/null >/dev/null 2>&1
    rc=$?
    (( rc != 0 )) || failures+=("dvd_remove_segment.sh reported success despite a failed encoder")
    [[ -s $remove_marker ]] || failures+=("dvd_remove_segment.sh never reached the failing ffmpeg stub")
    [[ ! -e $remove/out.mp4 ]] || failures+=("dvd_remove_segment.sh left a final-looking partial output")
    [[ $(sha256sum <"$remove/source.mp4") == "$remove_sum" ]] \
        || failures+=("dvd_remove_segment.sh modified its input after encoder failure")

    # dvd_trim performs several hidden staging passes before publishing
    # <stem>_trimmed.mpg. A failure in the first pass must clean that staging
    # directory and must never create the public target.
    local trim="$d/dvd_trim" trim_marker="$d/trim-ffmpeg-called"
    mkdir -p "$trim"
    cp -- "$FIXTURES/interlaced_long.mpg" "$trim/source.mpg"
    local trim_sum; trim_sum=$(sha256sum <"$trim/source.mpg")
    FFMPEG_STUB_MARKER="$trim_marker" PATH="$d/bin:$PATH" \
        "$ROOT/dvd_preservation/dvd_trim.sh" --start 1.0 --end 3.0 \
        --no-save-trimmed --skip-decode-check "$trim/source.mpg" \
        </dev/null >/dev/null 2>&1
    rc=$?
    (( rc != 0 )) || failures+=("dvd_trim.sh reported success despite a failed encoder")
    [[ -s $trim_marker ]] || failures+=("dvd_trim.sh never reached the failing ffmpeg stub")
    [[ ! -e $trim/source_trimmed.mpg ]] || failures+=("dvd_trim.sh left a final-looking partial output")
    [[ -z $(find "$trim" -maxdepth 1 -type d -name '.dvd_trim_work.*' -print -quit) ]] \
        || failures+=("dvd_trim.sh left its staging directory after encoder failure")
    [[ $(sha256sum <"$trim/source.mpg") == "$trim_sum" ]] \
        || failures+=("dvd_trim.sh modified its input after encoder failure")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ---------------------------------------------------------------- arg cases
# Awkward names and destinations are where unquoted expansions surface. Each
# case asserts both the exit status and what is left on disk, because "it
# failed" and "it failed cleanly" are different guarantees.
t_argument_and_filename_cases() {
    local d="$TMPROOT/argcases"; mkdir -p "$d"
    local fails=()

    # A name with spaces must round-trip through every expansion.
    local sp="$d/spaces"; mkdir -p "$sp"
    cp -- "$FIXTURES/progressive.mkv" "$sp/a file with spaces.mkv"
    ( cd "$sp" && "$ROOT/lossless_remux.sh" "a file with spaces.mkv" ) </dev/null >/dev/null 2>&1 \
        || fails+=("a filename containing spaces was rejected")
    [[ -f "$sp/a file with spaces.mp4" ]] \
        || fails+=("no output for a filename containing spaces")

    # A leading dash is an option unless disambiguated. Passed as ./name it is
    # a path and must work; passed bare it must be refused as an unknown
    # option, with exit 2 and the documented hint -- not treated as a file.
    local dash="$d/dash"; mkdir -p "$dash"
    cp -- "$FIXTURES/progressive.mkv" "$dash/-leading-dash.mkv"
    ( cd "$dash" && "$ROOT/lossless_remux.sh" "./-leading-dash.mkv" ) </dev/null >/dev/null 2>&1 \
        || fails+=("a leading-dash name was rejected even when given as ./name")
    local out rc
    out=$( cd "$dash" && "$ROOT/lossless_remux.sh" "-leading-dash.mkv" </dev/null 2>&1 ); rc=$?
    (( rc == 2 )) || fails+=("a bare leading-dash argument exited $rc, expected 2")
    grep -qF -- "--help' for more information" <<<"$out" \
        || fails+=("a bare leading-dash argument printed no usage hint")

    # A missing input must fail before anything is created.
    local miss="$d/missing"; mkdir -p "$miss"
    ( cd "$miss" && "$ROOT/lossless_remux.sh" absent.mkv ) </dev/null >/dev/null 2>&1 \
        && fails+=("a missing input was accepted")
    [[ -z $(ls -A "$miss") ]] || fails+=("a missing input still produced: $(ls "$miss")")

    # An unwritable destination must fail cleanly, leaving no partial. Skipped
    # for root, which can write to a mode-555 directory and would make the
    # assertion vacuous rather than wrong.
    if ((EUID == 0)) && $REQUIRE_DEPS; then
        fails+=("running as root: the unwritable-destination case cannot be exercised, and release mode requires it")
    fi
    if ((EUID != 0)); then
        local ro="$d/readonly"; mkdir -p "$ro"
        cp -- "$FIXTURES/progressive.mkv" "$ro/v.mkv"
        chmod a-w "$ro"
        ( cd "$ro" && "$ROOT/lossless_remux.sh" v.mkv ) </dev/null >/dev/null 2>&1 \
            && fails+=("an unwritable destination was reported as success")
        local left
        left=$(find "$ro" -mindepth 1 -maxdepth 1 ! -name v.mkv -printf '%P ')
        [[ -z $left ]] || fails+=("unwritable destination left behind: $left")
        chmod u+w "$ro"
    fi

    # convert_aac derives its own output name; the same name rules apply.
    local aac="$d/aac"; mkdir -p "$aac"
    cp -- "$FIXTURES/progressive.mp4" "$aac/two words.mp4"
    ( cd "$aac" && "$ROOT/video_processing/convert_aac.sh" "two words.mp4" ) </dev/null >/dev/null 2>&1 \
        || fails+=("convert_aac rejected a filename containing spaces")
    [[ -f "$aac/two words_aac.mp4" ]] \
        || fails+=("convert_aac produced no output for a name containing spaces")

    if ((${#fails[@]})); then
        printf '%s\n' "${fails[@]}"
        return 1
    fi
}

# Dominant colour channel of the frame at a given time: r, g, or b. Lets a test
# say which *content* is at a timestamp, not merely that something decodes.
dominant_colour() {
    ffmpeg -v error -ss "$2" -i "$1" -frames:v 1 -pix_fmt rgb24 -f rawvideo - 2>/dev/null \
        | python3 -c '
import sys
d = sys.stdin.buffer.read()
n = len(d) // 3
if not n:
    sys.exit(1)
means = (sum(d[0::3]) / n, sum(d[1::3]) / n, sum(d[2::3]) / n)
print("rgb"[max(range(3), key=lambda i: means[i])])'
}

# Dominant frequency of a short audio window, from the zero-crossing rate. A
# sine at f Hz crosses zero 2f times a second, which is enough to tell three
# widely spaced test tones apart without a spectral analyser.
tone_hz() {
    ffmpeg -v error -ss "$2" -t 0.3 -i "$1" -vn -ac 1 -ar 48000 -f s16le - 2>/dev/null \
        | python3 -c '
import sys, struct
b = sys.stdin.buffer.read()
n = len(b) // 2
if n < 480:
    sys.exit(1)
s = struct.unpack("<%dh" % n, b[:n * 2])
z = sum(1 for i in range(1, n) if (s[i - 1] < 0) != (s[i] < 0))
print(round(z / (n / 48000) / 2))'
}

# Three one-second sections that are unmistakable both visually and audibly, so
# a test can prove which content survived a cut rather than only how much.
build_tricolour() {  # build_tricolour <path>
    ffmpeg -v error -y \
        -f lavfi -i "color=c=red:s=320x240:r=30:d=1" \
        -f lavfi -i "sine=frequency=440:sample_rate=48000:d=1" \
        -f lavfi -i "color=c=green:s=320x240:r=30:d=1" \
        -f lavfi -i "sine=frequency=880:sample_rate=48000:d=1" \
        -f lavfi -i "color=c=blue:s=320x240:r=30:d=1" \
        -f lavfi -i "sine=frequency=1320:sample_rate=48000:d=1" \
        -filter_complex "[0:v][1:a][2:v][3:a][4:v][5:a]concat=n=3:v=1:a=1[v][a]" \
        -map "[v]" -map "[a]" -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
        -g 15 -c:a aac "$1" >/dev/null 2>&1
}

# Duration, keyframes and decodability are all satisfied by an implementation
# that simply truncated the tail. This proves the *named* content went and the
# surrounding content was rejoined in the right order.
t_dvd_remove_segment_content() {
    local d="$TMPROOT/segcontent"; mkdir -p "$d"
    build_tricolour "$d/src.mp4" || { echo "could not build the tricolour source"; return 1; }
    [[ $(dominant_colour "$d/src.mp4" 1.5) == g ]] \
        || { echo "source middle section is not green; the fixture build is wrong"; return 1; }

    # Remove the middle second: the green/880 Hz section.
    timeout 300 "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        -o "$d/out.mp4" --crf 20 --preset ultrafast "$d/src.mp4" 1.0 2.0 \
        </dev/null >/dev/null 2>&1 || { echo "removal failed"; return 1; }

    local dur; dur=$(duration "$d/out.mp4")
    awk -v x="$dur" 'BEGIN { exit !(x > 1.9 && x < 2.15) }' \
        || { echo "duration ${dur}s, expected about 2.0s"; return 1; }

    # The removed content must not appear anywhere in the result.
    local t
    for t in 0.1 0.4 0.7 1.2 1.5 1.8; do
        [[ $(dominant_colour "$d/out.mp4" "$t") != g ]] \
            || { echo "the removed green section is still present at ${t}s"; return 1; }
    done

    # What remains must be in the original order: red first, blue after.
    [[ $(dominant_colour "$d/out.mp4" 0.2) == r ]] \
        || { echo "output does not start with the red section"; return 1; }
    [[ $(dominant_colour "$d/out.mp4" 1.4) == b ]] \
        || { echo "the blue section is not where the join should place it"; return 1; }

    # Audio must be cut and rejoined with the video, not left behind.
    local lo hi
    lo=$(tone_hz "$d/out.mp4" 0.2); hi=$(tone_hz "$d/out.mp4" 1.3)
    (( lo > 400 && lo < 480 )) || { echo "audio before the join is ${lo}Hz, expected ~440"; return 1; }
    (( hi > 1240 && hi < 1400 )) || { echo "audio after the join is ${hi}Hz, expected ~1320"; return 1; }

    # Two ranges at once: the tool accepts several pairs, and each must apply.
    timeout 300 "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        -o "$d/two.mp4" --crf 20 --preset ultrafast "$d/src.mp4" 0.0 0.5 1.0 2.0 \
        </dev/null >/dev/null 2>&1 || { echo "multi-range removal failed"; return 1; }
    local dur2; dur2=$(duration "$d/two.mp4")
    awk -v x="$dur2" 'BEGIN { exit !(x > 1.4 && x < 1.65) }' \
        || { echo "multi-range duration ${dur2}s, expected about 1.5s"; return 1; }
    for t in 0.1 0.5 0.9 1.2; do
        [[ $(dominant_colour "$d/two.mp4" "$t") != g ]] \
            || { echo "multi-range: green survived at ${t}s"; return 1; }
    done
}

# ------------------------------------------------------- capture progress
# Locating a dropout in time is the whole point of the progress indicator: it
# is how an operator tells whether damage fell before the content started or
# after it ended. Every mechanism it depends on is a *rendering* concern, so
# none of it shows up in the captured file, in dvgrab's arguments, or in the
# audit -- the three things the other capture tests check. Removing stdbuf,
# changing awk's record separator, or deleting the PROGRESS output leaves a
# byte-perfect capture and a green suite, and this capability regressed
# silently twice during development before it settled.
t_capture_progress_reporting() {
    local d="$TMPROOT/capture_progress" bin="$TMPROOT/capture_progress/bin"
    local root="$TMPROOT/capture_progress/out" env_log="$TMPROOT/capture_progress/dvgrab-env"
    mkdir -p "$bin" "$root"

    cat >"$bin/ls" <<'STUB'
#!/usr/bin/env bash
case ${1-} in /dev/fw\*|/dev/raw1394) exit 0;; esac
exec /bin/ls "$@"
STUB
    # dvgrab writes progress as carriage-return-separated records with no
    # newline between them, and only ever advances the frame count. This stub
    # reproduces both, plus a frozen run that must trip stall detection.
    cat >"$bin/dvgrab" <<'STUB'
#!/usr/bin/env bash
# Record whether the caller asked for line-buffered output. stdbuf -oL exports
# _STDBUF_O; without it dvgrab's progress arrives in one block at the end of
# the tape, which is exactly too late to be useful.
printf 'stdbuf=%s\n' "${_STDBUF_O-unset}" >>"$PROGRESS_ENV_LOG"
prefix=${!#}
emit() { printf '   %d frames timecode %s date 2001.02.03 04:05:06 %s MiB\r' "$1" "$2" "$3"; }
# Frame counts far enough apart to cross the sampling interval twice.
emit 30      00:00:01.00  3.4
emit 1900    00:01:03.10  216.0
emit 3800    00:02:06.20  432.0
# Frozen count: the capture is running but no frames are arriving.
for _ in 1 2 3 4 5 6; do emit 3800 00:02:06.20 432.0; sleep 0.5; done
cp -- "$CAPTURE_DV_FIXTURE" "${prefix}001.dv"
STUB
    chmod +x "$bin/ls" "$bin/dvgrab"

    local out
    out=$(printf 'y\n' | PROGRESS_ENV_LOG="$env_log" CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" \
        STALL_TIMEOUT_SEC=1 PATH="$bin:$PATH" timeout 120 \
        "$ROOT/capture/digital8/capture_tape.sh" -o "$root" -t hi8 'Progress tape' 2>&1) \
        || { echo "progress capture simulation failed: $out"; return 1; }

    # Line buffering must be requested, or progress is batched to the end.
    grep -qF 'stdbuf=L' "$env_log" \
        || { echo "dvgrab was not run under stdbuf -oL; progress would arrive in one block"; return 1; }

    # Carriage-return record splitting: with RS left at newline the whole
    # stream is one record and at most a single progress line can appear.
    local progress_lines
    progress_lines=$(grep -c '^\[PROGRESS' <<<"$out")
    (( progress_lines >= 3 )) \
        || { echo "only $progress_lines rendered progress line(s); expected at least 3 from the carriage-return records"; return 1; }

    # Each line must carry a position, which is what makes a dropout locatable.
    grep -qE '^\[PROGRESS ~[0-9]+:[0-9]{2}:[0-9]{2} \|' <<<"$out" \
        || { echo "progress lines carry no elapsed position"; return 1; }
    # The position must advance rather than repeating the first sample.
    local positions
    positions=$(grep -oE '^\[PROGRESS ~[0-9]+:[0-9]{2}:[0-9]{2}' <<<"$out" | sort -u | wc -l)
    (( positions >= 2 )) \
        || { echo "progress position never advanced; a dropout could not be located in time"; return 1; }

    # A frozen frame count must be reported while the capture is still running.
    grep -qF 'WARNING: Capture stalled' <<<"$out" \
        || { echo "a frozen frame count did not raise a stall warning"; return 1; }
    grep -qE 'no frame progress for ~[0-9]+s' <<<"$out" \
        || { echo "stall warning did not report how long progress had been absent"; return 1; }
}

# ---------------------------------------------------------- chapter bounds
# A chapter at or past the end of the media can never be reached, and every
# player accepts it silently -- so a mistyped 10:00 for 1:00 leaves a file
# that looks correct and has an unreachable entry. The refusal must hold for
# --dry-run too, and must leave the existing chapter metadata untouched.
t_chapter_bounds_validation() {
    local d; d=$(workdir chapter_bounds progressive.mkv interlaced.mpg chapter_names.txt)
    local video="$d/progressive.mkv" failures=()
    local duration; duration=$(duration "$video")

    # Establish a known-good chapter set first: the refusal must not disturb it.
    printf '%s 00:00\n%s 00:01\n' "$(sed -n 1p "$d/chapter_names.txt")" \
        "$(sed -n 2p "$d/chapter_names.txt")" >"$d/valid.txt"
    "$ROOT/chapters/chapters.sh" apply --yes "$video" "$d/valid.txt" >/dev/null 2>&1 \
        || { echo "a valid chapter list was refused"; return 1; }
    local established; established=$(vhash "$video")
    local before_count
    before_count=$(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$video" | wc -l)
    (( before_count == 2 )) || { echo "setup did not write two chapters"; return 1; }

    local label list out rc after_count
    # Read the case table on fd 3: ffprobe and ffmpeg inside the loop read
    # stdin, and on fd 0 they consume the table a byte at a time -- the first
    # symptom was a label arriving as "xactly-at-end".
    while IFS='|' read -r label list <&3; do
        printf '%s\n' "$list" >"$d/$label.txt"
        out=$("$ROOT/chapters/chapters.sh" apply --yes "$video" "$d/$label.txt" \
            </dev/null 2>&1); rc=$?
        (( rc != 0 )) || failures+=("$label chapter was accepted despite lying outside the media")
        grep -qF 'at or beyond the end of the media' <<<"$out" \
            || failures+=("$label refusal did not explain the bound")
        grep -qE 'CHAPTER[0-9]+ at [0-9.]+s' <<<"$out" \
            || failures+=("$label refusal did not name the offending chapter and position")
        after_count=$(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$video" | wc -l)
        (( after_count == before_count )) \
            || failures+=("$label refusal changed the existing chapter metadata")
        [[ $(vhash "$video") == "$established" ]] \
            || failures+=("$label refusal altered the video stream")

        # --dry-run must reach the same verdict; a dry run that reports success
        # and a real run that then refuses is worse than no dry run at all.
        out=$("$ROOT/chapters/chapters.sh" apply --dry-run "$video" "$d/$label.txt" \
            </dev/null 2>&1); rc=$?
        (( rc != 0 )) || failures+=("$label chapter passed --dry-run but would fail a real run")
        grep -qF 'at or beyond the end of the media' <<<"$out" \
            || failures+=("$label --dry-run refusal did not explain the bound")
    done 3<<CASES
far-beyond|Way past the end 10:00
CASES

    # Chapters read from a media file's annotations meet the same bound as a
    # standalone list.
    mkdir -p "$d/annotated.annotations"
    printf 'dv_secs\ttc\ttitle\n600.000\t00:10:00;00\tAnnotated late\n' \
        >"$d/annotated.annotations/chapters_raw.tsv"
    printf 'CHAPTER01=00:10:00.000\nCHAPTER01NAME=Annotated late\n' \
        >"$d/annotated.annotations/chapters.txt"
    cp -- "$video" "$d/annotated.mkv"
    out=$("$ROOT/chapters/chapters.sh" apply --dry-run "$d/annotated.mkv" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("an unreachable chapter from annotations was accepted")
    grep -qF 'at or beyond the end of the media' <<<"$out" \
        || failures+=("the refusal of an annotated chapter did not explain the bound")

    # The bound is ">= duration": a chapter exactly at the end is unreachable
    # too. The fixture is 2.021s and the chapter format accepts only whole
    # seconds, so that boundary needs a file whose duration is a round number.
    ffmpeg -v error -y -f lavfi -i 'testsrc2=size=160x120:rate=30:duration=3' \
        -an -c:v libx264 -pix_fmt yuv420p "$d/three.mkv" \
        || { echo "could not build the exact-duration boundary fixture"; return 1; }
    printf 'Exactly at the end 0:03\n' >"$d/at-end.txt"
    out=$("$ROOT/chapters/chapters.sh" apply --yes "$d/three.mkv" "$d/at-end.txt" \
        </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a chapter exactly at the media duration was accepted")
    grep -qF 'at or beyond the end of the media' <<<"$out" \
        || failures+=("the exact-duration refusal did not explain the bound")

    # ...and one second inside the same file must still be accepted, so the
    # bound is not simply rejecting everything near the end.
    printf 'Just inside 0:02\n' >"$d/inside-three.txt"
    "$ROOT/chapters/chapters.sh" apply --yes "$d/three.mkv" "$d/inside-three.txt" \
        </dev/null >/dev/null 2>&1 \
        || failures+=("a chapter one second inside a three-second file was refused")

    # The boundary must not be over-tight: a chapter inside the media, even
    # close to the end, is legitimate and must still be accepted.
    printf 'Near the end 0:02\n' >"$d/inside.txt"
    "$ROOT/chapters/chapters.sh" apply --yes "$video" "$d/inside.txt" >/dev/null 2>&1 \
        || failures+=("a chapter inside the media (2.000s of ${duration}s) was wrongly refused")

    # dvd_add_chapters.sh applies the same rule, and must apply it to the
    # timestamps it will actually write -- which --offset can shift past the
    # end even when every value in the source file is inside the media.
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Start\n' >"$d/ok_chapters.txt"
    printf 'CHAPTER01=00:10:00.000\nCHAPTER01NAME=Late\n' >"$d/late_chapters.txt"
    cp -- "$FIXTURES/progressive.mkv" "$d/dvd.mkv"

    "$ROOT/dvd_preservation/dvd_add_chapters.sh" "$d/dvd.mkv" "$d/ok_chapters.txt" \
        </dev/null >/dev/null 2>&1 \
        || failures+=("dvd_add_chapters refused a chapter inside the media")
    local dvd_sum dvd_count
    dvd_sum=$(sha256sum <"$d/dvd.mkv")
    dvd_count=$(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$d/dvd.mkv" | wc -l)

    out=$("$ROOT/dvd_preservation/dvd_add_chapters.sh" "$d/dvd.mkv" "$d/late_chapters.txt" \
        </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("dvd_add_chapters accepted a chapter beyond the media")
    grep -qF 'at or beyond the end of the media' <<<"$out" \
        || failures+=("dvd_add_chapters refusal did not explain the bound")
    [[ $(sha256sum <"$d/dvd.mkv") == "$dvd_sum" ]] \
        || failures+=("dvd_add_chapters bounds refusal changed the existing MKV")
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$d/dvd.mkv" | wc -l) == "$dvd_count" ]] \
        || failures+=("dvd_add_chapters bounds refusal changed its chapter metadata")

    # MPEG program streams are deliberately checked against the
    # timestamp-repaired candidate, not the raw input: a VOB-derived MPG
    # reports a shorter, unreliable duration before +genpts. A chapter inside
    # the repaired media but outside the raw reading must be ACCEPTED --
    # moving the check earlier would refuse legitimate files, and only a case
    # inside that window can tell the two orderings apart. Two copies joined
    # byte for byte, as VOBs of a title are, restart their timestamps: the raw
    # reading covers one copy and the repaired media both.
    cat -- "$FIXTURES/interlaced.mpg" "$FIXTURES/interlaced.mpg" >"$d/window.mpg"
    local raw_duration repaired_duration
    raw_duration=$(duration "$d/window.mpg")
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Start\n' >"$d/window_chapters.txt"
    printf 'CHAPTER02=00:00:01.020\nCHAPTER02NAME=Inside the repaired media\n' \
        >>"$d/window_chapters.txt"
    awk -v raw="$raw_duration" 'BEGIN { exit !(raw < 1.020) }' \
        || failures+=("the raw MPG already reports ${raw_duration}s; the 1.020s case no longer sits in the repair window")
    "$ROOT/dvd_preservation/dvd_add_chapters.sh" "$d/window.mpg" "$d/window_chapters.txt" \
        </dev/null >/dev/null 2>&1 \
        || failures+=("a chapter inside the repaired MPG duration was refused against the raw reading")
    repaired_duration=$(duration "$d/window.mkv")
    awk -v repaired="$repaired_duration" 'BEGIN { exit !(repaired > 1.020) }' \
        || failures+=("the repaired MPG is only ${repaired_duration}s; the window case proves nothing")
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$d/window.mkv" \
        2>/dev/null | wc -l) -eq 2 ]] \
        || failures+=("both window chapters were not written to the repaired MPG output")

    # A source file that is entirely valid until --offset moves it.
    out=$("$ROOT/dvd_preservation/dvd_add_chapters.sh" --offset 100 \
        "$d/dvd.mkv" "$d/ok_chapters.txt" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("dvd_add_chapters accepted an offset that pushes a chapter past the end")
    grep -qF 'after the +100.000s offset' <<<"$out" \
        || failures+=("the offset refusal did not report the shift that caused it")
    [[ $(sha256sum <"$d/dvd.mkv") == "$dvd_sum" ]] \
        || failures+=("dvd_add_chapters offset refusal changed the existing MKV")

    # MPG inputs can have unreliable original container durations. They must be
    # checked against the timestamp-repaired MKV candidate, and that candidate
    # must be published only after the check and chapter write both succeed.
    cp -- "$d/interlaced.mpg" "$d/dvd-source.mpg"
    "$ROOT/dvd_preservation/dvd_add_chapters.sh" \
        "$d/dvd-source.mpg" "$d/ok_chapters.txt" </dev/null >/dev/null 2>&1 \
        || failures+=("dvd_add_chapters rejected a valid repaired-MPG chapter")
    local repaired="$d/dvd-source.mkv" repaired_sum
    [[ -f $repaired ]] || failures+=("valid MPG run did not publish its repaired MKV")
    [[ $(stat -c '%a' "$repaired" 2>/dev/null) == $(stat -c '%a' "$d/dvd-source.mpg") ]] \
        || failures+=("repaired MPG output did not inherit the source permissions")
    repaired_sum=$(sha256sum <"$repaired" 2>/dev/null || true)
    out=$("$ROOT/dvd_preservation/dvd_add_chapters.sh" \
        "$d/dvd-source.mpg" "$d/late_chapters.txt" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("repaired MPG path accepted an unreachable chapter")
    grep -qF 'at or beyond the end of the media' <<<"$out" \
        || failures+=("repaired MPG refusal did not explain the bound")
    [[ -n $repaired_sum && $(sha256sum <"$repaired") == "$repaired_sum" ]] \
        || failures+=("repaired MPG refusal replaced the existing output")
    [[ -z $(find "$d" -maxdepth 1 -name '.dvd_add_chapters_mpg_*.mkv' -print -quit) ]] \
        || failures+=("repaired MPG refusal left a staging file")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dv_replace_frames wrapper
# The Python helper is covered above; this is the shell wrapper around it,
# which had no coverage at all. It owns everything the helper does not: input
# normalisation, refusals, the frame mapping derived from --offset, decoded
# verification, publication, and mtime provenance. A repaired capture replaces
# an irreplaceable original, so the properties asserted here are archival ones:
# nothing final-looking may exist unless it was verified, and neither input may
# change.
#
# Driven with --offset, an explicit frame range, and --yes so no interactive
# alignment or prompt is reached. HOME is redirected: the tool scans
# ~/Downloads for browser-saved alignment files, which must never mean the
# person running the tests.
t_dv_replace_frames_wrapper() {
    local d; d=$(workdir dvrepair_wrapper ntsc.dv)
    local tool="$ROOT/dv/dv_replace_frames.sh"
    local failures=() out rc
    mkdir -p "$d/home"
    cp -- "$d/ntsc.dv" "$d/orig.dv"
    cp -- "$d/ntsc.dv" "$d/donor.dv"
    touch -d '2001-02-03 04:05:06' "$d/orig.dv"
    local orig_sum donor_sum orig_mtime
    orig_sum=$(sha256sum <"$d/orig.dv"); donor_sum=$(sha256sum <"$d/donor.dv")
    orig_mtime=$(stat -c%Y "$d/orig.dv")

    run_repair() {   # run_repair <workdir-name> <output> [extra args...]
        local wd=$1 output=$2; shift 2
        HOME="$d/home" timeout 180 "$tool" \
            --original "$d/orig.dv" --donor "$d/donor.dv" \
            --glitch-time 0.2 --offset 0 --output "$output" \
            --work-dir "$d/$wd" --yes --no-open "$@" 2>&1
    }

    # --- the ordinary repair -------------------------------------------------
    # --offset 0 means donor_frame == original_frame, so the frames the wrapper
    # asks the helper for are checkable directly against the donor.
    out=$(run_repair work1 "$d/out.dv" --start-frame 2 --end-frame 3 --mode full-frame); rc=$?
    (( rc == 0 )) || { echo "wrapper repair failed: $out"; return 1; }

    [[ -f $d/out.dv ]] || failures+=("no repaired output was published")
    [[ $(stat -c%s "$d/out.dv") == $(stat -c%s "$d/orig.dv") ]] \
        || failures+=("the repair changed the file size; a raw DV repair is size-preserving")
    # The wrapper's own job: turning --offset into a donor frame number and
    # handing the helper the right range in the right order. Reversing either
    # pair would still produce a valid-looking DV file.
    [[ $(dvframe "$d/out.dv" 2) == $(dvframe "$d/donor.dv" 2) &&
       $(dvframe "$d/out.dv" 3) == $(dvframe "$d/donor.dv" 3) ]] \
        || failures+=("the requested frames do not carry the mapped donor content")
    [[ $(dvframe "$d/out.dv" 1) == $(dvframe "$d/orig.dv" 1) &&
       $(dvframe "$d/out.dv" 4) == $(dvframe "$d/orig.dv" 4) ]] \
        || failures+=("frames outside the requested range were altered")

    # Provenance: the record must describe this operation well enough to
    # reproduce it, and the output must carry the capture time rather than the
    # time the repair happened to run.
    local rec="$d/work1/repair_record.json"
    [[ -f $rec ]] || failures+=("no repair record was written")
    python3 - "$rec" <<'PY' || failures+=("the repair record does not describe this operation")
import json, sys
r = json.load(open(sys.argv[1]))
need = {"original_start_frame": 2, "original_end_frame": 3, "donor_start_frame": 2}
assert all(r.get(k) == v for k, v in need.items()), r
assert r.get("replacement_frame_count") == 2, r
assert "output_sha256" in r, r
PY
    [[ $(stat -c%Y "$d/out.dv") == "$orig_mtime" ]] \
        || failures+=("the repaired file did not inherit the original capture mtime")
    [[ -f $d/work1/repaired_region.framemd5 && -f $d/work1/repaired_preview.dv ]] \
        || failures+=("the verification artefacts were not retained")
    python3 - "$d/work1/repaired_preview.dv" "$d/out.dv" <<'PY' \
        || failures+=("the preview is not whole frames of the repaired DV")
import sys
preview = open(sys.argv[1], "rb").read()
assert preview and len(preview) % 120000 == 0 and preview in open(sys.argv[2], "rb").read()
PY
    # Comparator payloads are transient; the compact evidence is not.
    [[ ! -d $d/work1/alignment ]] || failures+=("transient comparator output was retained")

    # --- video-only leaves the original audio in place -----------------------
    # The two modes differ only in which DIF blocks move. Distinguishing them
    # needs a donor whose audio differs from the original's, which the shared
    # fixture cannot provide -- so this asserts the mode reached the helper and
    # that the two modes are not silently the same operation.
    out=$(run_repair work2 "$d/vo.dv" --start-frame 2 --end-frame 3 --mode video-only); rc=$?
    (( rc == 0 )) || failures+=("video-only repair failed: $out")
    python3 - "$d/work2/repair_record.json" <<'PY' || failures+=("video-only did not record a DIF-block copy")
import json, sys
r = json.load(open(sys.argv[1]))
assert r.get("mode") == "video-only", r
assert r.get("video_dif_blocks_copied", 0) > 0, r
PY

    # --- refusals ------------------------------------------------------------
    # An existing output is evidence of an earlier repair. Overwriting it would
    # destroy the only copy of that work.
    out=$(run_repair work3 "$d/out.dv" --start-frame 2 --end-frame 3); rc=$?
    (( rc != 0 )) || failures+=("an existing output was overwritten")
    grep -qF 'already exists' <<<"$out" || failures+=("the existing-output refusal did not say why")

    # A work directory holding a completed record likewise belongs to a repair
    # that already happened. This must be refused up front, not after the
    # operator has been walked through alignment and a confirmation prompt.
    out=$(run_repair work1 "$d/out2.dv" --start-frame 2 --end-frame 3); rc=$?
    (( rc != 0 )) || failures+=("a completed work directory was reused")
    grep -qF 'Repair record already exists' <<<"$out" \
        || failures+=("the existing-record refusal did not identify the record")
    grep -qF 'Repair plan' <<<"$out" \
        && failures+=("the existing-record refusal came only after the repair plan and prompt")
    [[ ! -e $d/out2.dv ]] || failures+=("a refused run still produced an output")

    # A range that maps before the start of the donor cannot be satisfied, and
    # the wrapper must say so itself rather than letting the helper fail later
    # for its own reasons.
    out=$(run_repair work4 "$d/neg.dv" --start-frame 0 --end-frame 1 --offset 5); rc=$?
    (( rc != 0 )) || failures+=("a donor range mapping before frame zero was accepted")
    grep -qF 'Mapped donor frame is negative' <<<"$out" \
        || failures+=("the negative-mapping refusal was not the wrapper's own")
    [[ ! -e $d/neg.dv ]] || failures+=("a rejected mapping still produced an output")

    # --- the sign of the offset ---------------------------------------------
    # Everything above uses --offset 0, where the mapping direction cannot be
    # observed at all: donor_frame == original_frame either way. The documented
    # convention is donor_time = original_time - offset, so a positive offset
    # means the donor is EARLIER, and getting the sign backwards silently
    # splices in the wrong moment of the recapture -- valid DV, wrong content.
    # 0.0667333s is two frames at 30000/1001.
    out=$(run_repair work6 "$d/shifted.dv" \
          --start-frame 5 --end-frame 5 --offset 0.0667333 --mode full-frame); rc=$?
    (( rc == 0 )) || failures+=("a repair with a non-zero offset failed: $out")
    if [[ -f $d/shifted.dv ]]; then
        [[ $(dvframe "$d/shifted.dv" 5) == $(dvframe "$d/donor.dv" 3) ]] \
            || failures+=("a +2 frame offset did not map original frame 5 to donor frame 3")
        [[ $(dvframe "$d/shifted.dv" 5) != $(dvframe "$d/donor.dv" 7) ]] \
            || failures+=("the offset was applied in the wrong direction")
    fi
    python3 - "$d/work6/repair_record.json" <<'REC' || failures+=("the offset was not carried into the donor range")
import json, sys
r = json.load(open(sys.argv[1]))
assert r.get("donor_start_frame") == 3, r
REC

    # --- a failure after the helper leaves nothing final-looking -------------
    # This is the property that matters most. The helper writes a complete,
    # correctly sized DV file BEFORE it is decoded and verified; if verification
    # then fails and that file is sitting at the final path, it looks exactly
    # like a finished repair and can be trusted years later. It must be staged
    # and published only once verified.
    mkdir -p "$d/bin"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
# Fail only the decoded-verification pass, after the repair itself is written.
for a in "$@"; do [[ $a == framemd5 ]] && { echo "stub: verification failed" >&2; exit 1; }; done
exec "$REAL" "$@"
STUB
    } >"$d/bin/ffmpeg"
    chmod +x "$d/bin/ffmpeg"
    out=$(PATH="$d/bin:$PATH" run_repair work5 "$d/unverified.dv" --start-frame 2 --end-frame 3); rc=$?
    (( rc != 0 )) || failures+=("a failed verification was reported as success")
    [[ ! -e $d/unverified.dv ]] \
        || failures+=("an unverified repair was published to the final path")
    [[ -z $(find "$d" -name '.in-progress-*' -print -quit) ]] \
        || failures+=("a failed run left its staging file behind")
    # The record asserts that a repair happened. After a failed verification no
    # repair happened, so a record left behind is false provenance -- and,
    # because the early guard reads its presence as proof of a completed
    # repair, it also blocks the obvious response of running the command again.
    [[ ! -e $d/work5/repair_record.json ]] \
        || failures+=("a failed verification left a record claiming a completed repair")
    out=$(run_repair work5 "$d/unverified.dv" --start-frame 2 --end-frame 3); rc=$?
    (( rc == 0 )) || failures+=("retrying in the same work directory after a failure was refused: $out")
    [[ -f $d/unverified.dv ]] || failures+=("the retry produced no output")
    # And the record must name the repair that exists, not the staging file it
    # was written through.
    python3 - "$d/work5/repair_record.json" "$d/unverified.dv" <<'REC' \
        || failures+=("the published record does not name the published output")
import json, sys
r = json.load(open(sys.argv[1]))
assert r.get("output") == sys.argv[2], (r.get("output"), sys.argv[2])
REC

    # --- neither input may change, through any of the above -----------------
    [[ $(sha256sum <"$d/orig.dv") == "$orig_sum" ]] || failures+=("the original was modified")
    [[ $(sha256sum <"$d/donor.dv") == "$donor_sum" ]] || failures+=("the donor was modified")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract bitrate sanity
# check_vob_bitrate_sanity() exists because a VOB can be structurally readable
# and still be wrong by an order of magnitude -- the failure looks like a
# plausible file whose size and duration disagree. Two of its properties are
# recorded in the script as reproduced field failures on a real disc:
#
#   1. An inconclusive result is NOT a failure. The function is called as a
#      plain statement under `set -e`, so a bare `return` inheriting the status
#      of the preceding failing test terminated the ENTIRE extraction the
#      moment any VOB's duration could not be determined. Every early exit must
#      be an explicit `return 0`.
#   2. The implied-bitrate check is unconditional. A file far larger than its
#      duration allows is flagged even when the decode log is completely clean,
#      because nothing in a decode log reports this class of damage.
#
# The function is defined inside main(), so it is extracted and evaluated
# rather than sourced -- the same technique the unit suite uses for the
# corruption detectors.
t_dvd_extract_bitrate_sanity() {
    local d; d=$(workdir dvd_bitrate)
    local src="$ROOT/dvd_preservation/dvd_extract.sh"
    local failures=()

    # Clean: an ordinary DVD-rate VOB, ~4 Mbps against a 15.12 Mbps ceiling.
    cp -- "$FIXTURES/interlaced.mpg" "$d/clean.vob"
    # Suspect: readable, honest half-second duration, but far too many bytes
    # for it. This is the shape of the real defect.
    ffmpeg -v error -y -f lavfi -i testsrc=size=1280x720:rate=30 -t 0.5 \
        -c:v mpeg2video -b:v 150M -minrate 150M -maxrate 150M -bufsize 40M \
        -f mpeg "$d/oversize.vob" 2>/dev/null \
        || { echo "could not build the oversize VOB fixture"; return 1; }
    # Suspect for a second reason: a structurally valid VOB with garbage
    # appended. Its honest duration stays put while its size does not.
    ffmpeg -v error -y -f lavfi -i testsrc=size=352x288:rate=30 -t 0.5 \
        -c:v mpeg2video -f mpeg "$d/padded.vob" 2>/dev/null \
        || { echo "could not build the padded VOB fixture"; return 1; }
    head -c 4000000 /dev/zero >>"$d/padded.vob"
    # The three inconclusive cases, one per explicit `return 0` in the
    # function: an unstattable path, a zero-length file, and a readable file
    # with no duration from either ffprobe source.
    head -c 100000 /dev/urandom >"$d/junk.vob"
    : >"$d/empty.vob"

    # Confirm the fixtures really are what the cases require, so a silent
    # change in ffprobe cannot turn any assertion below into a tautology.
    local dur
    dur=$(ffprobe -v error -show_entries format=duration \
          -of default=nokey=1:noprint_wrappers=1 "$d/junk.vob" 2>/dev/null)
    [[ -z $dur || $dur == N/A ]] \
        || { echo "the no-duration fixture still reports a duration ($dur)"; return 1; }
    dur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration \
          -of default=nokey=1:noprint_wrappers=1 "$d/oversize.vob" 2>/dev/null)
    [[ -n $dur && $dur != N/A ]] \
        || { echo "the oversize fixture has no duration, so it tests the wrong branch"; return 1; }
    dur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration \
          -of default=nokey=1:noprint_wrappers=1 "$d/padded.vob" 2>/dev/null)
    [[ -n $dur && $dur != N/A ]] \
        || { echo "the padded fixture lost its duration, so it tests the wrong branch"; return 1; }

    # Each case runs in its own `bash -e` so the historical crash -- the whole
    # script dying on an inconclusive VOB -- is observable as a non-zero exit
    # rather than being swallowed by this suite's own shell options.
    verdict() {
        local vob=$1
        bash -e -c '
            eval "$(awk "
                /^DVD_MAX_BITRATE_/ { print; next }
                /^[[:space:]]*check_vob_bitrate_sanity\(\)[[:space:]]*\{/ { grab = 1; depth = 0 }
                grab {
                    print
                    depth += gsub(/\{/, \"{\")
                    depth -= gsub(/\}/, \"}\")
                    if (depth <= 0) grab = 0
                }" "$1")"
            declare -F check_vob_bitrate_sanity >/dev/null || { echo unextractable; exit 0; }
            BITRATE_SANITY_OK= BITRATE_SANITY_MBPS=
            # Called as a plain statement, exactly as the extraction loop calls
            # it. Under set -e this is where a bare return kills the script.
            check_vob_bitrate_sanity "$2"
            printf "%s %s\n" "$BITRATE_SANITY_OK" "${BITRATE_SANITY_MBPS:-none}"
        ' _ "$src" "$vob" 2>&1
        printf 'rc=%s\n' "$?"
    }

    local out
    out=$(verdict "$d/clean.vob")
    grep -q '^true ' <<<"$out" || failures+=("an ordinary DVD-rate VOB was flagged: $out")
    grep -qx 'rc=0' <<<"$out" || failures+=("a clean VOB did not exit cleanly: $out")

    out=$(verdict "$d/oversize.vob")
    grep -q '^false ' <<<"$out" \
        || failures+=("a VOB with an impossible implied bitrate was not flagged: $out")
    grep -qx 'rc=0' <<<"$out" || failures+=("flagging a VOB terminated the caller: $out")
    # The reported figure is what the operator acts on, so it must be the real
    # implied rate, not a placeholder.
    local mbps; mbps=$(awk '{print $2}' <<<"$out" | head -1)
    [[ $mbps =~ ^[0-9]+\.[0-9]+$ ]] && (( $(echo "$mbps > 15.12" | bc -l) )) \
        || failures+=("the reported implied bitrate was '$mbps', not a figure above the ceiling")

    out=$(verdict "$d/padded.vob")
    grep -q '^false ' <<<"$out" \
        || failures+=("a VOB padded far beyond its duration was not flagged: $out")

    # The historical crash: each of these reaches one of the three early
    # returns, and none of them is a failure.
    local case_name
    for case_name in junk empty missing; do
        out=$(verdict "$d/$case_name.vob")
        grep -qx 'rc=0' <<<"$out" \
            || failures+=("$case_name: an inconclusive VOB terminated the script under set -e: $out")
        grep -q '^true ' <<<"$out" \
            || failures+=("$case_name: an inconclusive result was reported as a failed check: $out")
        grep -q 'unextractable' <<<"$out" \
            && failures+=("$case_name: check_vob_bitrate_sanity could not be extracted")
    done

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract verify matrix
# The verify pass is what stands between a damaged disc and an archive that
# believes it holds a good copy. Its history is a list of things that went
# wrong on real discs, and none of it is reachable without driving the script
# end to end -- so this builds a synthetic VIDEO_TS and stubs only the decode.
#
# The stub replaces ffmpeg ONLY for the `-f null -` verification decode; every
# other ffmpeg call passes through to the real binary, so extraction itself is
# genuine. Four scripted decodes cover the recorded failures:
#
#   clean    -- advancing progress, no signatures.
#   corrupt  -- a signature partway through, then it keeps running. The tool
#               must stop it there rather than decoding the rest of the title.
#   benign   -- "Error submitting packet to decoder", which occurs at healthy
#               multi-VOB boundaries and must NOT be treated as damage.
#   stall    -- progress that stops advancing while the process stays alive,
#               the case confirmed on a real disc where the decoder got stuck
#               without ever printing an error or exiting.
t_dvd_audio_rejection() {
    local d; d=$(workdir dvd_audio_rejection)
    mkdir -p "$d/disc/VIDEO_TS" "$d/out"
    cat "$FIXTURES/interlaced.mpg" "$FIXTURES/interlaced.mpg" > "$d/disc/VIDEO_TS/VTS_01_1.VOB"
    printf 'keep existing output\n' > "$d/out/disc.mpg"
    local out rc
    out=$(setsid -w "$ROOT/dvd_preservation/dvd_extract.sh" -o "$d/out" "$d/disc" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo 'extraction accepted discontinuous audio'; return 1; }
    grep -q 'Audio timing verification failed' <<< "$out" || { echo "$out"; return 1; }
    [[ $(cat "$d/out/disc.mpg") == 'keep existing output' ]] || return 1
    [[ -z $(find "$d/out" -name '.dvd_extract_work.*' -print -quit) ]] || return 1
    cp "$d/disc/VIDEO_TS/VTS_01_1.VOB" "$d/bad.mpg"
    out=$("$ROOT/dvd_preservation/dvd_trim.sh" --start 0 "$d/bad.mpg" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo 'trim accepted discontinuous audio'; return 1; }
    grep -q 'Audio timing verification failed' <<< "$out" || { echo "$out"; return 1; }
    [[ ! -e $d/bad_trimmed.mpg ]] || return 1
}

t_dvd_extract_verify_matrix() {
    local d; d=$(workdir dvd_extract_verify)
    local disc="$d/disc" bin="$d/bin" out="$d/out"
    mkdir -p "$disc/VIDEO_TS" "$bin" "$out"
    # Split one continuous stream at a pack boundary. Repeating the same
    # fixture would restart its audio timestamps, so it is not a clean disc.
    python3 - "$FIXTURES/interlaced.mpg" "$disc/VIDEO_TS" <<'PYDISC'
import sys
from pathlib import Path
data = Path(sys.argv[1]).read_bytes()
cut = max(2048, len(data) // 4096 * 2048)
Path(sys.argv[2], 'VTS_01_1.VOB').write_bytes(data[:cut])
Path(sys.argv[2], 'VTS_01_2.VOB').write_bytes(data[cut:])
PYDISC
    # A menu VOB, which must be excluded from the content extraction.
    head -c 20000 "$FIXTURES/interlaced.mpg" >"$disc/VIDEO_TS/VTS_01_0.VOB"

    # The real binary is resolved now and baked in: a stub that re-runs
    # "ffmpeg" would find itself on PATH and recurse forever.
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
# Only the verification decode is scripted; anything else is the real ffmpeg.
is_verify=0
for a in "$@"; do [[ $a == null ]] && is_verify=1; done
(( is_verify )) || exec "$REAL" "$@"
printf '%s\n' "$*" >>"$STUB_ARGS"
case ${STUB_MODE:-clean} in
  clean)
    for t in 1 2 3; do echo "frame= 10 time=00:00:0$t.00 bitrate=N/A"; sleep 0.2; done ;;
  corrupt)
    echo "frame= 10 time=00:00:01.00 bitrate=N/A"
    echo "[mpeg2video @ 0x55] Packet corrupt (stream = 0, dts = 12345)."
    # Still decoding. If the tool waits for this, it wasted the rest of the
    # title on a disc it already knows is damaged -- and the marker appears.
    sleep 10
    touch "$STUB_ARGS.ran-to-completion"
    echo "frame= 99 time=00:00:99.00 bitrate=N/A" ;;
  benign)
    echo "frame= 10 time=00:00:01.00 bitrate=N/A"
    echo "Error submitting packet to decoder"
    echo "[mpegts @ 0x55] Non-monotonic DTS in output stream 0:0"
    echo "frame= 20 time=00:00:02.00 bitrate=N/A" ;;
  stall)
    echo "frame= 10 time=00:00:01.00 bitrate=N/A"
    sleep 300 ;;
esac
STUB
    } >"$bin/ffmpeg"
    chmod +x "$bin/ffmpeg"

    local failures=() mode out_text rc args
    run_extract() {   # run_extract <mode>
        args="$d/args-$1"; : >"$args"
        rm -f "$out"/* 2>/dev/null || true
        PATH="$bin:$PATH" STUB_MODE=$1 STUB_ARGS="$args" DVD_VERIFY_STALL_SEC=2 \
            timeout 180 "$ROOT/dvd_preservation/dvd_extract.sh" \
            -o "$out" --verify "$disc" </dev/null 2>&1
    }

    # --- no controlling terminal ---------------------------------------------
    # Every case below passes --verify, which skips the interactive offer
    # entirely. The offer itself reads /dev/tty, and under set -e that read
    # failing exited 1 AFTER a successful extraction had already written its
    # output. Run once without --verify and with no terminal to reach it.
    rm -f "$out"/* 2>/dev/null || true
    out_text=$(setsid -w timeout 180 "$ROOT/dvd_preservation/dvd_extract.sh" \
                   -o "$out" "$disc" </dev/null 2>&1); rc=$?
    (( rc == 0 )) \
        || failures+=("a successful extraction with no terminal exited $rc")
    [[ -f $out/disc.mpg ]] || failures+=("the no-terminal run produced no MPG")
    grep -qF '/dev/tty' <<<"$out_text" \
        && failures+=("the no-terminal run tried to read /dev/tty and reported the failure")
    # The offer must simply not be made -- not made and silently declined, and
    # certainly not answered by something else.
    grep -qF 'Verify the extracted source now' <<<"$out_text" \
        && failures+=("an offer was printed with no terminal to answer it")
    grep -qF 'Verifying source (decoding fully' <<<"$out_text" \
        && failures+=("verification ran although it was never requested or accepted")

    # --- clean ---------------------------------------------------------------
    out_text=$(run_extract clean); rc=$?
    (( rc == 0 )) || failures+=("a clean extraction exited $rc; a successful run must exit 0")
    grep -qF 'No data-corruption signatures found' <<<"$out_text" \
        || failures+=("a clean verify did not report a clean result")
    [[ -f $out/disc.mpg ]] || failures+=("no extracted MPG was produced")
    # Content VOBs only: the two content segments, never the menu VOB.
    local expect_size
    expect_size=$(( $(stat -c%s "$disc/VIDEO_TS/VTS_01_1.VOB") \
                  + $(stat -c%s "$disc/VIDEO_TS/VTS_01_2.VOB") ))
    [[ $(stat -c%s "$out/disc.mpg" 2>/dev/null) == "$expect_size" ]] \
        || failures+=("the extraction did not consist of exactly the content VOBs")
    [[ -z $(find "$out" -name '*_verify_warnings.log' -print -quit) ]] \
        || failures+=("a clean verify left a warnings log behind")
    # The stall monitor can only work if ffmpeg is asked to report progress at
    # a known interval; without it there is no heartbeat to watch.
    grep -qF -- '-stats_period 1' "$d/args-clean" \
        || failures+=("the verify decode did not request a progress heartbeat")

    # --- corrupt -------------------------------------------------------------
    out_text=$(run_extract corrupt); rc=$?
    (( rc == 0 )) || failures+=("a run that found corruption exited $rc rather than reporting it")
    grep -qF 'Corruption signatures found' <<<"$out_text" \
        || failures+=("a corruption signature was not reported")
    local warn_log; warn_log=$(find "$out" -name '*_verify_warnings.log' -print -quit)
    [[ -n $warn_log ]] || failures+=("the corruption log was not preserved as evidence")
    [[ ! -e $d/args-corrupt.ran-to-completion ]] \
        || failures+=("the decode continued after a confirmed signature instead of stopping")
    # The log is the evidence someone else has to read. mktemp creates its
    # file 0600, and publishing it by a bare mv carried that private mode onto
    # the one artefact of the run that most needs to be readable -- while the
    # extracted MPG beside it stayed group-readable.
    if [[ -n $warn_log ]]; then
        local warn_mode; warn_mode=$(stat -c '%a' "$warn_log")
        [[ $warn_mode == *[4-7][4-7] ]] \
            || failures+=("the corruption log was published mode $warn_mode, readable only by its writer")
    fi

    # --- benign: the negative control ---------------------------------------
    # Two-directional. Without this, a detector that fired on everything would
    # satisfy the corrupt case above.
    out_text=$(run_extract benign); rc=$?
    (( rc == 0 )) || failures+=("a benign multi-VOB boundary message failed the run")
    grep -qF 'No data-corruption signatures found' <<<"$out_text" \
        || failures+=("an ordinary segment-boundary message was treated as damage")
    [[ -z $(find "$out" -name '*_verify_warnings.log' -print -quit) ]] \
        || failures+=("a benign message left a corruption log behind")

    # --- stall ---------------------------------------------------------------
    # Damage that hangs the decoder without an error line. Wall-clock time
    # cannot distinguish this from a slow decode, so the tool watches whether
    # ffmpeg's own time= is still advancing.
    out_text=$(run_extract stall); rc=$?
    (( rc == 0 )) || failures+=("a stalled decode exited $rc rather than reporting the stall")
    grep -qF 'No decode progress' <<<"$out_text" \
        || failures+=("a stalled decode was not detected")
    grep -qF 'Treated as corrupt due to stalled decode' <<<"$out_text" \
        || failures+=("a stalled decode was not treated as corrupt")
    [[ -n $(find "$out" -name '*_verify_warnings.log' -print -quit) ]] \
        || failures+=("the stalled decode's log was not preserved")
    # And the other direction: the clean case above advances slowly, one
    # progress line every 0.2s against a 2s stall limit, and must survive.
    grep -qF 'No decode progress' <<<"$(run_extract clean)" \
        && failures+=("a slow but advancing decode was killed as a stall")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- published file modes
# mktemp creates its file 0600. Several tools stage a generated file with
# mktemp and publish it with mv, which carries that private mode onto the
# published artefact -- and, where the target already existed, downgrades it.
# The history records this for the chapter writers; it was found again in the
# DVD tools' logs, and in this path for any target that was not an in-place
# edit.
#
# The mode is set on the staged file BEFORE the rename, so the published file
# is never briefly private, and a failure to set it refuses to publish rather
# than falling through. `|| true` there would publish the mktemp file at 0600 --
# exactly the defect the chmod exists to prevent -- and would do it silently,
# which is why the failure case below is a stub rather than an inspection.
t_chapter_publication_mode() {
    local d; d=$(workdir chapter_modes)
    local tool="$ROOT/dvd_preservation/dvd_add_chapters.sh"
    local failures=() out rc
    ffmpeg -v error -y -f lavfi -i testsrc=size=320x240:rate=30 -t 2 \
        -c:v libx264 -pix_fmt yuv420p "$d/in.mp4" 2>/dev/null \
        || { echo "could not build the MP4 fixture"; return 1; }
    printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=One\nCHAPTER02=00:00:01.000\nCHAPTER02NAME=Two\n' \
        >"$d/ch.txt"

    # --- a new target is published readable --------------------------------
    out=$("$tool" "$d/in.mp4" "$d/ch.txt" -o "$d/new.mp4" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "chapter injection failed: $(tail -3 <<<"$out")"; return 1; }
    local mode; mode=$(stat -c '%a' "$d/new.mp4")
    [[ $mode == *[4-7][0-7] || $mode == *[0-7][4-7] ]] \
        || failures+=("a new chaptered MP4 was published mode $mode, readable only by its owner")

    # --- an in-place edit keeps the mode it replaced ------------------------
    # Not the same requirement: here the file already had a mode, chosen by
    # whoever put it there, and adding chapters must not change it.
    cp -- "$d/in.mp4" "$d/inplace.mp4"
    chmod 0640 "$d/inplace.mp4"
    out=$("$tool" "$d/inplace.mp4" "$d/ch.txt" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || failures+=("in-place chapter injection failed: $(tail -3 <<<"$out")")
    [[ $(stat -c '%a' "$d/inplace.mp4") == 640 ]] \
        || failures+=("an in-place edit changed the target's mode to $(stat -c '%a' "$d/inplace.mp4")")

    # --- a failed chmod must stop before the rename ------------------------
    # The stub fails only for the staged file, so everything else in the run
    # behaves normally and the refusal can only come from this check.
    mkdir -p "$d/bin"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v chmod)"
      cat <<'STUB'
for a in "$@"; do
    [[ $a == *.dvd_add_chapters_tmp_*.mp4 ]] && { echo "chmod: stubbed failure" >&2; exit 1; }
done
exec "$REAL" "$@"
STUB
    } >"$d/bin/chmod"
    chmod +x "$d/bin/chmod"
    # A pre-existing target proves the refusal leaves it alone rather than
    # replacing it with something unreadable.
    cp -- "$d/in.mp4" "$d/guarded.mp4"
    chmod 0644 "$d/guarded.mp4"
    local before; before=$(sha256sum <"$d/guarded.mp4")
    out=$(PATH="$d/bin:$PATH" "$tool" "$d/in.mp4" "$d/ch.txt" -o "$d/guarded.mp4" \
          </dev/null 2>&1); rc=$?
    (( rc != 0 )) \
        || failures+=("publication continued although the staged file could not be made readable")
    grep -qF 'refusing to publish' <<<"$out" \
        || failures+=("the refusal did not say why it refused")
    [[ $(sha256sum <"$d/guarded.mp4") == "$before" ]] \
        || failures+=("a refused run replaced the existing target anyway")
    [[ $(stat -c '%a' "$d/guarded.mp4") == 644 ]] \
        || failures+=("a refused run changed the existing target's mode")
    [[ -z $(find "$d" -name '.dvd_add_chapters_tmp_*' -print -quit) ]] \
        || failures+=("a refused run left its staged file behind")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract audio/title map
# The audio mapping exists because lsdvd's substream ID and ffmpeg's 0:a:N
# selection index are different things that usually agree and have been observed
# on real discs not to. Getting it wrong hands dvd_transcode.sh the wrong track,
# which is not visible until someone plays the result.
#
# Everything here needs the --chapters path, so lsdvd and dvdxchap are stubbed
# and the disc is synthetic. The VOB itself is real: its two AC3 tracks carry
# genuine [0x80] and [0x81] substream IDs, so the mapping is resolved from the
# extracted file exactly as it would be from a disc.
t_dvd_extract_audio_and_titles() {
    local d; d=$(workdir dvd_extract_audio)
    local disc="$d/disc" bin="$d/bin" out="$d/out"
    mkdir -p "$disc/VIDEO_TS" "$bin" "$out"
    ffmpeg -v error -y -f lavfi -i testsrc=size=352x288:rate=30 \
        -f lavfi -i "sine=frequency=440:sample_rate=48000" \
        -f lavfi -i "sine=frequency=880:sample_rate=48000" \
        -t 2 -map 0:v -map 1:a -map 2:a -c:v mpeg2video -b:v 2M -c:a ac3 -b:a 192k \
        -f vob "$disc/VIDEO_TS/VTS_01_1.VOB" 2>/dev/null \
        || { echo "could not build the two-audio VOB fixture"; return 1; }
    # Confirm the fixture carries the substream IDs the mapping depends on;
    # without them every assertion below would be about nothing.
    local ids; ids=$(ffmpeg -i "$disc/VIDEO_TS/VTS_01_1.VOB" 2>&1 \
                     | grep -oP 'Stream #0:\d+\[0x[0-9a-f]+\]: Audio' | grep -oP '0x[0-9a-f]+')
    [[ $(tr '\n' ' ' <<<"$ids") == "0x80 0x81 " ]] \
        || { echo "the fixture's audio substream IDs are '$ids', not 0x80 and 0x81"; return 1; }

    cat >"$bin/dvdxchap" <<'STUB'
#!/usr/bin/env bash
printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter 01\n'
STUB
    # lsdvd deliberately declares English as the SECOND substream. If the code
    # took lsdvd's own ordering as the ffmpeg index, English would come out as
    # --audio-stream 0; the file says otherwise, and the file is the authority.
    cat >"$bin/lsdvd" <<'STUB'
#!/usr/bin/env bash
case ${LSDVD_MODE:-ok} in
  garbage)  echo "libdvdread: Can't open disc!"; echo "not a python dict at all"; exit 0 ;;
  # Parses as Python and starts with "= {", but is a set, not a dict. The
  # helper's own guards do not catch this, so it dies with a traceback and
  # prints nothing -- which is how a non-numeric title count reaches the shell.
  notadict) echo "lsdvd = {1, 2, 3}"; exit 0 ;;
esac
cat <<EOF
libdvdread: Using libdvdcss version 1.4.3 for DVD access
lsdvd = {
 'device' : '/dev/dvd',
 'title' : 'MYDISC',
 'track' : [
  {
   'ix' : 1,
   'length' : ${T1_LENGTH:-65.5},
   'chapter' : [ { 'ix' : 1, 'length' : 65.5 } ],
   'audio' : [ { 'ix' : 1, 'langcode' : 'en', 'language' : 'English', 'streamid' : '0x81' },
               { 'ix' : 2, 'langcode' : 'fr', 'language' : 'Francais', 'streamid' : '0x80' } ],
  },
  {
   'ix' : 2,
   'length' : 900.25,
   'chapter' : [ { 'ix' : 1, 'length' : 900.25 } ],
   'audio' : [ { 'ix' : 1, 'langcode' : 'en', 'language' : 'English', 'streamid' : '0x80' } ],
  },
 ],
 'longest_track' : 2,
}
EOF
STUB
    chmod +x "$bin/dvdxchap" "$bin/lsdvd"

    local failures=() out_text rc
    run_disc() {   # run_disc [env assignments handled by caller]
        rm -f "$out"/* 2>/dev/null || true
        setsid -w timeout 180 "$ROOT/dvd_preservation/dvd_extract.sh" \
            -o "$out" "$disc" </dev/null 2>&1
    }

    # --- the mapping is read from the extracted file ------------------------
    out_text=$(PATH="$bin:$PATH" run_disc); rc=$?
    (( rc == 0 )) || { echo "chaptered extraction failed ($rc): $(tail -5 <<<"$out_text")"; return 1; }
    grep -qE 'English \(en\), StreamID 0x81 -> --audio-stream 1' <<<"$out_text" \
        || failures+=("English/0x81 was not mapped to the index the file actually gives it")
    grep -qE 'Francais \(fr\), StreamID 0x80 -> --audio-stream 0' <<<"$out_text" \
        || failures+=("Francais/0x80 was not mapped to the index the file actually gives it")
    # Note the deliberate disagreement: lsdvd lists English first. Taking that
    # order as the ffmpeg index is the historical mistake.
    grep -qE 'English \(en\), StreamID 0x81 -> --audio-stream 0' <<<"$out_text" \
        && failures+=("the mapping followed lsdvd's own ordering instead of the file's")

    # --- ffmpeg -i exiting non-zero is its normal contract -------------------
    # `ffmpeg -i FILE` with no output always exits non-zero after printing the
    # stream table. Treating that as a probe failure would discard a perfectly
    # good result, so the mapping above already proves the contract with the
    # real binary. Prove the same for a probe that prints and then fails.
    # The real binary is resolved now and baked in. A stub that re-runs
    # "ffmpeg" would find itself on PATH and recurse forever.
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
case ${PROBE_MODE:-passthrough} in
  killed)  exit 137 ;;                       # what timeout -s KILL reports
  silent)  exit 1 ;;                         # no recognisable output at all
  *)       "$REAL" "$@"; exit 1 ;;           # prints its streams, then fails
esac
STUB
    } >"$bin/ffmpeg"
    chmod +x "$bin/ffmpeg"
    out_text=$(PATH="$bin:$PATH" PROBE_MODE=passthrough run_disc); rc=$?
    (( rc == 0 )) || failures+=("a probe that printed its streams and then exited non-zero failed the run")
    grep -qF 'StreamID 0x81 -> --audio-stream 1' <<<"$out_text" \
        || failures+=("a non-zero probe exit discarded a usable stream table")

    # --- a killed probe gets the timeout diagnostic, not the generic one -----
    # 137 is what `timeout -s KILL` reports. It means something is genuinely
    # wrong -- a header read normally finishes in well under a second -- and
    # says so, rather than reporting the same "no audio lines" as an ordinary
    # unrecognised file.
    out_text=$(PATH="$bin:$PATH" PROBE_MODE=killed run_disc); rc=$?
    (( rc == 0 )) || failures+=("a killed probe aborted the whole extraction")
    grep -qF 'did not finish within 10s' <<<"$out_text" \
        || failures+=("a killed probe did not get the timeout diagnostic")
    grep -qF 'produced no recognisable audio lines' <<<"$out_text" \
        && failures+=("a killed probe was reported as an ordinary empty result")
    # It must still fall back to what lsdvd does know, so the operator can
    # finish the mapping by hand.
    grep -qF 'StreamID 0x81' <<<"$out_text" \
        || failures+=("the killed-probe fallback did not report the known languages")

    # --- and the other direction: an ordinary empty probe ---------------------
    out_text=$(PATH="$bin:$PATH" PROBE_MODE=silent run_disc); rc=$?
    (( rc == 0 )) || failures+=("an unreadable probe aborted the whole extraction")
    grep -qF 'produced no recognisable audio lines' <<<"$out_text" \
        || failures+=("an empty probe result did not get the ordinary diagnostic")
    grep -qF 'did not finish within 10s' <<<"$out_text" \
        && failures+=("an ordinary empty probe was blamed on a timeout")
    rm -f "$bin/ffmpeg"

    # --- one malformed title row must not truncate the rest ------------------
    # A title whose length cannot be read still has to appear, with a duration
    # the longest-title comparison can never pick, and every later title has to
    # survive it. A nonnumeric value must also never reach shell arithmetic.
    out_text=$(PATH="$bin:$PATH" T1_LENGTH="'N/A'" run_disc); rc=$?
    (( rc == 0 )) || failures+=("a malformed title row aborted the extraction ($rc)")
    grep -qF '2 title(s) found on disc' <<<"$out_text" \
        || failures+=("a malformed title row changed the reported title count")
    grep -qE '^  1 +00:00:00\.00 +\?' <<<"$out_text" \
        || failures+=("the malformed title was dropped instead of shown as unusable")
    grep -qE '^  2 +00:15:00\.25' <<<"$out_text" \
        || failures+=("the title after the malformed one was truncated")
    grep -qiE 'integer expression|syntax error|unbound variable' <<<"$out_text" \
        && failures+=("a nonnumeric duration reached shell arithmetic")

    # --- a title count that is not a number never reaches arithmetic ---------
    # The helper signals its own parse failures by printing 0, but it can still
    # die outside those guards and print nothing at all. An empty or non-numeric
    # count going into a [[ -eq ]] comparison is a shell error, not a handled
    # "unknown" -- and under set -e it takes the whole extraction with it. The
    # run then ended with no output and no explanation.
    #
    # Two guards now cover this: the helper catches the wider failure, and the
    # assignment does not adopt its exit status. Either alone is enough, so
    # this pins the pair rather than each one -- removing both reproduces the
    # original silent no-op.
    out_text=$(PATH="$bin:$PATH" LSDVD_MODE=notadict run_disc); rc=$?
    (( rc == 0 )) || failures+=("a non-numeric title count aborted the extraction ($rc)")
    grep -qiE 'integer expression|unbound variable|syntax error' <<<"$out_text" \
        && failures+=("a non-numeric title count reached shell arithmetic")
    grep -qF 'title count unknown' <<<"$out_text" \
        || failures+=("a non-numeric title count was not reported as unknown")
    [[ -f $out/disc.mpg ]] || failures+=("a non-numeric title count cost the extraction itself")

    # --- unparseable lsdvd output is a known-unknown, not a crash ------------
    out_text=$(PATH="$bin:$PATH" LSDVD_MODE=garbage run_disc); rc=$?
    (( rc == 0 )) || failures+=("unparseable lsdvd output aborted the extraction ($rc)")
    grep -qF 'title count unknown' <<<"$out_text" \
        || failures+=("unparseable lsdvd output was not reported as unknown")
    [[ -f $out/disc.mpg ]] || failures+=("unparseable lsdvd output cost the extraction itself")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract hostile paths
# Disc and output names come from whatever is on the shelf, and the tool hands
# them to python3, awk, ffmpeg, and its own stubs. A path containing a quote, a
# colon, parentheses or a semicolon must stay data at every one of those
# boundaries. The marker file is the point: an assertion that the run merely
# succeeded would pass even if a fragment of the name had been executed.
t_dvd_extract_hostile_paths() {
    local d; d=$(workdir dvd_extract_hostile)
    # Every awkward class in one name: spaces, a single quote, a colon,
    # parentheses, a semicolon, and a command substitution that must never run.
    # Deliberately no '/': that would be a subdirectory, not an injection, and
    # would make the assertions below test path splitting instead.
    local stem="my disc (v2); touch INJECTED_A 10:30 \$(touch INJECTED_B) 'apos'"
    local disc="$d/$stem" out="$d/out dir (2)" bin="$d/bin"
    mkdir -p "$disc/VIDEO_TS" "$out" "$bin"
    cp -- "$FIXTURES/interlaced.mpg" "$disc/VIDEO_TS/VTS_01_1.VOB"
    cat >"$bin/dvdxchap" <<'STUB'
#!/usr/bin/env bash
# One line per argument, tagged with the tool: joining them back into a
# string would hide word splitting, and pooling both tools' arguments would
# let one tool's intact path satisfy an assertion about the other's.
for a in "$@"; do printf '%s\t%s\n' dvdxchap "$a"; done >>"$STUB_ARGV"
printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter 01\n'
STUB
    cat >"$bin/lsdvd" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do printf '%s\t%s\n' lsdvd "$a"; done >>"$STUB_ARGV"
cat <<'EOF'
lsdvd = {
 'device' : '/dev/dvd',
 'title' : 'MYDISC',
 'track' : [ { 'ix' : 1, 'length' : 65.5,
               'chapter' : [ { 'ix' : 1, 'length' : 65.5 } ],
               'audio' : [ { 'ix' : 1, 'langcode' : 'en', 'language' : 'English',
                             'streamid' : '0x80' } ] } ],
 'longest_track' : 1,
}
EOF
STUB
    chmod +x "$bin/dvdxchap" "$bin/lsdvd"

    local failures=() out_text rc argv="$d/argv"
    : >"$argv"
    out_text=$(PATH="$bin:$PATH" STUB_ARGV="$argv" setsid -w timeout 180 \
                   "$ROOT/dvd_preservation/dvd_extract.sh" \
                   -o "$out" "$disc" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "extraction from an awkward path failed ($rc): $(tail -5 <<<"$out_text")"; return 1; }

    # Nothing may have been executed out of the name, anywhere under the tree
    # or in the working directory the suite runs from.
    [[ -z $(find "$d" -name 'INJECTED_*' -print -quit) ]] \
        || failures+=("part of the path was executed: an INJECTED_ file exists")
    [[ ! -e INJECTED_A && ! -e INJECTED_B && ! -e "$ROOT/INJECTED_A" && ! -e "$ROOT/INJECTED_B" ]] \
        || failures+=("part of the path was executed outside the test tree")

    # The output must be named for the disc, with the name intact.
    [[ -f "$out/$stem.mpg" ]] \
        || failures+=("no output named for the disc: $(ls "$out" 2>/dev/null | tr '\n' ' ')")
    [[ -f "$out/${stem}_title_01_chapters.txt" ]] \
        || failures+=("the chapter file did not carry the disc name through")
    [[ $(stat -c%s "$out/$stem.mpg" 2>/dev/null) \
       == $(stat -c%s "$disc/VIDEO_TS/VTS_01_1.VOB") ]] \
        || failures+=("the extraction from an awkward path was not the content VOB")

    # The path reached the external tools whole, rather than word-split into
    # fragments that happened to resolve to something readable.
    # -Fx: the path must arrive as ONE argument equal to itself. A substring
    # match would still pass when the name had been split into words that
    # happen to rejoin into the same text.
    local tool
    for tool in lsdvd dvdxchap; do
        grep -qFx -- "$(printf '%s\t%s' "$tool" "$disc")" "$argv" \
            || failures+=("the disc path did not reach $tool as a single argument")
    done

    # The run must not have quietly degraded to a no-chapter path either.
    grep -qF '1 title(s) found on disc' <<<"$out_text" \
        || failures+=("the disc structure was not read at all from an awkward path")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract chapter pruning
# A disc carries one chapter file per DVD-Video title, but only one title's
# content was actually extracted. Keeping the wrong one puts chapter marks in
# the wrong places, and nothing about the resulting file looks wrong until
# someone uses it.
#
# The selection is by duration distance against the extracted MPG, NOT by
# assuming title N lives in VTS_N -- a title set can hold more than one title,
# and that assumption is exactly what picks the wrong file when it does not
# hold. Two things then have to be true, and they pull in opposite directions:
# a defensible single match must prune everything else, and a genuine tie must
# prune nothing that is tied, because matching durations do not imply matching
# chapter timestamps.
#
# The disc here is VTS_03 only, so the selected title set is 03 while lsdvd's
# titles are numbered 2, 3 and 5. Nothing lines up by position, which is the
# point: a rule that sorted, or that assumed title == title set, gets it wrong.
# Title 2 is also the numerically CLOSER match, so the language map following
# title 3 cannot be explained by distance either -- it follows the title set
# that was actually extracted.
t_dvd_extract_chapter_pruning() {
    local d; d=$(workdir dvd_extract_pruning)
    local disc="$d/disc" bin="$d/bin" out="$d/out"
    mkdir -p "$disc/VIDEO_TS" "$bin" "$out"
    cp -- "$FIXTURES/interlaced.mpg" "$disc/VIDEO_TS/VTS_03_1.VOB"
    local mpg_dur near_dur
    mpg_dur=$(ffprobe -v error -show_entries format=duration \
              -of default=nokey=1:noprint_wrappers=1 "$disc/VIDEO_TS/VTS_03_1.VOB")
    [[ -n $mpg_dur ]] || { echo "could not read the fixture duration"; return 1; }
    # Title 3 is 0.05s off -- inside the tie margin, but NOT an exact match.
    # Equal distances would tie under any margin at all, including none, so the
    # margin itself would go untested.
    near_dur=$(awk -v x="$mpg_dur" 'BEGIN { printf "%.6f", x - 0.05 }')

    # Chapter marks differ per title by a whole second, so the pairwise
    # comparison of a tie has something real to report.
    cat >"$bin/dvdxchap" <<'STUB'
#!/usr/bin/env bash
t=1
while [[ $# -gt 0 ]]; do case $1 in -t) t=$2; shift 2 ;; *) shift ;; esac; done
case $t in
  2) printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter 01\nCHAPTER02=00:00:00.400\nCHAPTER02NAME=Chapter 02\n' ;;
  3) printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter 01\nCHAPTER02=00:00:01.400\nCHAPTER02NAME=Chapter 02\n' ;;
  5) printf 'CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter 01\n' ;;
  *) exit 1 ;;   # dvdxchap exits non-zero for a title that does not exist
esac
STUB
    # Titles 2 and 3 are the same length as the extracted MPG and so cannot be
    # told apart by duration; title 5 is nowhere near. Their audio lists differ
    # so the reported language map identifies which title was chosen.
    cat >"$bin/lsdvd" <<STUB
#!/usr/bin/env bash
cat <<'EOF'
lsdvd = {
 'device' : '/dev/dvd',
 'title' : 'MYDISC',
 'track' : [
  { 'ix' : 1, 'length' : 0.0, 'chapter' : [], 'audio' : [] },
  { 'ix' : 2, 'length' : $mpg_dur,
    'chapter' : [ { 'ix' : 1, 'length' : $mpg_dur } ],
    'audio' : [ { 'ix' : 1, 'langcode' : 'de', 'language' : 'Deutsch', 'streamid' : '0x80' },
                { 'ix' : 2, 'langcode' : 'it', 'language' : 'Italiano', 'streamid' : '0x81' } ] },
  { 'ix' : 3, 'length' : $near_dur,
    'chapter' : [ { 'ix' : 1, 'length' : $mpg_dur } ],
    'audio' : [ { 'ix' : 1, 'langcode' : 'en', 'language' : 'English', 'streamid' : '0x80' },
                { 'ix' : 2, 'langcode' : 'fr', 'language' : 'Francais', 'streamid' : '0x81' } ] },
  { 'ix' : 4, 'length' : 0.0, 'chapter' : [], 'audio' : [] },
  { 'ix' : 5, 'length' : 900.0,
    'chapter' : [ { 'ix' : 1, 'length' : 900.0 } ],
    'audio' : [] },
 ],
 'longest_track' : 5,
}
EOF
STUB
    chmod +x "$bin/dvdxchap" "$bin/lsdvd"

    local failures=() out_text rc
    out_text=$(PATH="$bin:$PATH" setsid -w timeout 180 \
                   "$ROOT/dvd_preservation/dvd_extract.sh" \
                   -o "$out" "$disc" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "chaptered extraction failed ($rc): $(tail -5 <<<"$out_text")"; return 1; }

    # --- the tie is kept whole, and only the unrelated title is pruned ------
    local kept
    kept=$(cd "$out" && ls *_chapters.txt 2>/dev/null | tr '\n' ' ')
    [[ $kept == *title_02* && $kept == *title_03* ]] \
        || failures+=("a tied title's chapter file was discarded; kept: ${kept:-none}")
    [[ $kept != *title_05* ]] \
        || failures+=("a title nowhere near the extracted duration was kept: $kept")
    grep -qF 'too closely to tell apart' <<<"$out_text" \
        || failures+=("the ambiguity was not reported")

    # --- the tie is described, not guessed at ------------------------------
    # Equal durations do not mean equal chapter marks: these are typically two
    # separately authored tracks for the same programme. The fixture puts a
    # full second between chapter 2 in the two files, which is well past the
    # threshold for "either will do".
    grep -qE 'largest single chapter' <<<"$out_text" \
        || failures+=("the tied files' chapter timestamps were never compared")
    grep -qF 'large enough to matter' <<<"$out_text" \
        || failures+=("a one-second chapter difference was not called out as significant")

    # --- the language map follows the selected title set -------------------
    # Titles 2 and 3 are tied. VTS_03 was extracted, so title 3's languages are
    # the ones that apply. Picking whichever tied title sorted first -- title 2
    # -- would report Deutsch and Italiano for a disc whose extracted title set
    # is English and Francais.
    grep -qE "Matched to title 3's languages" <<<"$out_text" \
        || failures+=("the language map did not follow the selected title set")
    grep -qE "Matched to title 2's languages" <<<"$out_text" \
        && failures+=("the language map followed sort order rather than the title set")
    # Scoped to the matched section: the survey table above it lists every
    # title's languages on purpose, so a whole-output search would find the
    # other title's entries there and mean nothing.
    local matched
    matched=$(sed -n "/Matched to title .*'s languages/,/^\s*$/p" <<<"$out_text")
    grep -qF 'English' <<<"$matched" \
        || failures+=("the selected title's languages were not the ones mapped")
    grep -qF 'Deutsch' <<<"$matched" \
        && failures+=("the other tied title's languages were mapped instead")

    # --- every kept file carries its own PTS offset ------------------------
    # The extracted MPG can contain pre-roll before the title's logical start,
    # so chapter timestamps need shifting. The offset is per title and is
    # written into the file itself.
    local f
    for f in "$out"/*_title_0[23]_chapters.txt; do
        [[ -f $f ]] || continue
        grep -q '^# CHAPTER_PTS_OFFSET=' "$f" \
            || failures+=("$(basename "$f") has no PTS offset header")
        grep -q '^CHAPTER01=' "$f" \
            || failures+=("$(basename "$f") lost its chapter marks")
    done

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_extract recorder grid
# A DVD recorder marks a chapter every few minutes whatever was recorded. Such
# a grid says nothing about the content, so its chapter file is dropped, and
# the summary says why; authored chapters are kept. The marks come from a
# dvdxchap stub, so each set below is the whole of what the tool sees.
t_dvd_extract_recorder_grid() {
    local d; d=$(workdir dvd_extract_grid)
    local disc="$d/disc" bin="$d/bin" out="$d/out"
    mkdir -p "$disc/VIDEO_TS" "$bin" "$out"
    cp -- "$FIXTURES/interlaced.mpg" "$disc/VIDEO_TS/VTS_01_1.VOB"
    cat >"$bin/dvdxchap" <<'STUB'
#!/usr/bin/env bash
n=0
for mark in $CHAPTER_MARKS; do
    n=$((n + 1))
    printf 'CHAPTER%02d=%s\nCHAPTER%02dNAME=Chapter %02d\n' "$n" "$mark" "$n" "$n"
done
STUB
    cat >"$bin/lsdvd" <<'STUB'
#!/usr/bin/env bash
cat <<'EOF'
lsdvd = {
 'device' : '/dev/dvd',
 'title' : 'MYDISC',
 'track' : [ { 'ix' : 1, 'length' : 65.5,
               'chapter' : [ { 'ix' : 1, 'length' : 65.5 } ],
               'audio' : [ { 'ix' : 1, 'langcode' : 'en', 'language' : 'English',
                             'streamid' : '0x80' } ] } ],
 'longest_track' : 1,
}
EOF
STUB
    chmod +x "$bin/dvdxchap" "$bin/lsdvd"

    local failures=() label marks expected out_text rc chapters="$out/disc_title_01_chapters.txt"
    while IFS='|' read -r label marks expected <&3; do
        rm -rf "$out" "$d/vp"; mkdir -p "$out"
        out_text=$(PATH="$bin:$PATH" CHAPTER_MARKS="$marks" VIDEO_PRESERVATION_ROOT="$d/vp" \
                   setsid -w timeout 180 "$ROOT/dvd_preservation/dvd_extract.sh" \
                   -o "$out" "$disc" </dev/null 2>&1); rc=$?
        (( rc == 0 )) || { echo "$label: extraction failed ($rc): $(tail -5 <<<"$out_text")"; return 1; }
        if [[ $expected == kept ]]; then
            [[ -f $chapters ]] || failures+=("$label: the chapter file was dropped")
            grep -qF "automatic grid" <<<"$out_text" \
                && failures+=("$label: called a recorder's grid")
        else
            [[ ! -e $chapters ]] || failures+=("$label: the grid's chapter file was kept")
            grep -qF "disc_title_01_chapters.txt: chapter marks every $expected min are a recorder's automatic grid, not authored chapters; dropped." <<<"$out_text" \
                || failures+=("$label: the drop was not announced")
            grep -qF "Dropped disc_title_01_chapters.txt: marks every $expected min, the recorder's automatic grid." <<<"$out_text" \
                || failures+=("$label: the summary does not name the dropped file")
        fi
    done 3<<'CASES'
five-minute grid|00:00:00.000 00:05:00.000 00:10:00.033 00:14:59.967|5
grid with a short first interval|00:00:00.000 00:02:13.400 00:07:13.400 00:12:13.433|5
ten-minute grid|00:00:00.000 00:10:00.000 00:20:00.000|10
authored chapters|00:00:00.000 00:03:12.000 00:09:47.500 00:14:05.000|kept
regular but not whole minutes|00:00:00.000 00:04:30.000 00:09:00.000 00:13:30.000|kept
two marks|00:00:00.000 00:05:00.000|kept
CASES

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- dvd_repair_timestamps
# This tool replaces its input in place with no backup, on the stated grounds
# that the MPG can be extracted from the disc again. That makes its refusal
# path as important as its success path: a repair that does not validate must
# leave the original exactly as it was, byte for byte, mode and mtime included.
#
# It had no coverage at all, and a completely successful repair exited 1 --
# its EXIT trap ended in a test that is false precisely when there is no
# leftover temporary file to remove, which is the successful case.
# The condition dvd_repair_timestamps.sh exists to fix, end to end. A DVD MPG
# concatenated across a title boundary restarts its timestamps, and the older
# test never built one -- it exercised an ordinary remux, so nothing proved the
# detector fires, that the repair fixes what it claims, or that the two tools
# agree about the same file. This matters more than most: the repair replaces
# its input and deliberately keeps no backup, so a wrong repair is unrecoverable
# from anything but the disc.
# ------------------------------------------------ exact-frame join integrity
# Every frame the operator asked to keep must appear exactly once, in order.
# This is dvd_remove_segment.sh's own output contract rather than the historical
# concat-demuxer defect: it cuts with the concat FILTER over re-encoded
# segments. The contract was being broken -- segments are cut by time, so each
# one's audio ends wherever codec framing puts it, and a combined
# concat=v=1:a=1 reconciled that against the video by repeating a frame at the
# junction. Two removals produced 43 frames where 42 were kept.
#
# The fixture makes that visible: each source frame is a flat luma level
# 16 + 4*N, so signalstats YAVG recovers the source frame index exactly and a
# lost or repeated frame is arithmetic rather than judgement.
frame_marker_source() {  # frame_marker_source <path> [container args...]
    local out=$1; shift
    # 30 fps and 48 kHz divide evenly: 1600 samples per frame, so every cut
    # below lands on both a frame and a sample boundary. anullsrc is bounded by
    # an explicit sample count rather than -shortest, which would leave the
    # audio a fraction of a frame short and hide the very raggedness under test.
    ffmpeg -hide_banner -loglevel error -y \
        -f lavfi -i 'nullsrc=s=320x240:r=30' \
        -f lavfi -i 'anullsrc=r=48000:cl=mono' \
        -filter_complex "[0:v]geq=lum='16+N*4':cb=128:cr=128,trim=end_frame=60,setpts=PTS-STARTPTS[v];[1:a]atrim=end_sample=96000,asetpts=PTS-STARTPTS[a]" \
        -map "[v]" -map "[a]" "$@" "$out"
}

# Recovered source-frame indices from a marker fixture, as "count|runs|dupes".
# The luma step differs per fixture (4 for the 30 fps MP4, 2 for the 90-frame
# NTSC MPEG-PS), so it is a parameter rather than a constant.
frame_markers() {
    ffprobe -v error -f lavfi -i "movie=$1,signalstats" \
        -show_entries frame_tags=lavfi.signalstats.YAVG -of default=nw=1:nk=1 2>/dev/null | \
        python3 -c '
import sys
step = int(sys.argv[1])
values = [round((float(x) - 16) / step) for x in sys.stdin if x.strip()]
runs = []
for value in values:
    if runs and value == runs[-1][-1] + 1:
        runs[-1].append(value)
    else:
        runs.append([value])
duplicates = sorted({v for v in values if values.count(v) > 1})
print("%d|%s|%s" % (len(values),
                    ",".join("%d-%d" % (r[0], r[-1]) for r in runs),
                    ",".join(str(d) for d in duplicates)))
' "${2:-4}"
}

audio_samples() {
    ffmpeg -v error -i "$1" -map 0:a -f s16le - 2>/dev/null | wc -c | awk '{print $1 / 2}'
}

t_dvd_remove_segment_frame_exact() {
    local d="$TMPROOT/segment_frames"; mkdir -p "$d"
    local tool="$ROOT/dvd_preservation/dvd_remove_segment.sh"

    # Level 1: the concat mechanics, in PCM/Matroska. AAC priming would blur a
    # sample count by a thousand samples or so, which is enough to hide the
    # drift this level exists to measure.
    frame_marker_source "$d/src.mkv" -c:v ffv1 -c:a pcm_s16le \
        || { echo "could not build the PCM marker source"; return 1; }
    [[ $(frames "$d/src.mkv") -eq 60 ]] \
        || { echo "the marker source is not 60 frames"; return 1; }
    [[ $(audio_samples "$d/src.mkv") -eq 96000 ]] \
        || { echo "the marker source is not 96000 audio samples"; return 1; }

    # Level 2: the tool itself, on the H.264/AAC MP4 scan copy it documents.
    frame_marker_source "$d/src.mp4" -c:v libx264 -preset ultrafast -crf 18 \
        -pix_fmt yuv420p -g 15 -c:a aac -b:a 128k \
        || { echo "could not build the MP4 marker source"; return 1; }
    [[ $(frames "$d/src.mp4") -eq 60 ]] \
        || { echo "the MP4 marker source is not 60 frames"; return 1; }

    # One removal is one junction, two are two: the defect only appeared at the
    # second, so a single-cut case alone would have reported everything well.
    local label ranges expect_count expect_runs got
    while IFS='|' read -r label ranges expect_count expect_runs <&3; do
        rm -f "$d/out.mp4"
        ( cd "$d" && timeout 300 "$tool" -o out.mp4 --crf 20 --preset ultrafast \
            src.mp4 $ranges </dev/null >/dev/null 2>&1 ) \
            || { echo "$label: removal failed"; return 1; }
        got=$(frame_markers "$d/out.mp4")
        [[ $got == "$expect_count|$expect_runs|" ]] \
            || { echo "$label: expected $expect_count frames as $expect_runs with no duplicates, got $got"; return 1; }
    done 3<<'CASES'
one cut|0.5 0.8|51|0-14,24-59
two cuts|0.5 0.8 1.2 1.5|42|0-14,24-35,45-59
adjacent cuts|0.5 0.8 0.8 1.1|42|0-14,33-59
cut at zero|0 0.3|51|9-59
cut to the end|1.7 2.0|51|0-50
CASES
}

# MPEG-PS is refused up front. v2.0.0 dropped program-stream support along with
# the byte-concatenation workflow, and every cut now re-encodes from a scan
# copy. Letting a .mpg through instead produces a confusing failure much later:
# seeking into a program stream lands mid-frame, ffmpeg emits one audio decode
# error, and CORRUPTION_PATTERNS correctly reads that as a damaged source --
# sending the operator to look for a fault that is not there.
t_dvd_remove_segment_refuses_mpeg_ps() {
    local d="$TMPROOT/segment_mpegps"; mkdir -p "$d"
    cp -- "$FIXTURES/interlaced_long.mpg" "$d/source.mpg"
    local before; before=$(sha256sum <"$d/source.mpg")

    local out rc
    out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        -o out.mp4 source.mpg 1.0 1.5 </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an MPEG-PS source was accepted"; return 1; }
    grep -q 'MPEG-PS input is not supported' <<<"$out" \
        || { echo "the refusal did not name the format: $out"; return 1; }
    grep -q 'dvd_transcode.sh' <<<"$out" \
        || { echo "the refusal did not name the transcode that produces a supported input: $out"; return 1; }
    # Refused before any work: no output, no preserved segments, source intact.
    [[ ! -e $d/out.mp4 ]] || { echo "an output was produced for a refused input"; return 1; }
    [[ -z $(find "$d" -maxdepth 1 -name '.dvd_remove_segment_*' -print -quit) ]] \
        || { echo "cutting began before the refusal"; return 1; }
    [[ $(sha256sum <"$d/source.mpg") == "$before" ]] \
        || { echo "the refused source was modified"; return 1; }
}

# --------------------------------------------------- dvd_trim seam integrity
# dvd_trim.sh joins a stream-copied kept segment to a re-encoded tail-out with
# the concat demuxer. That demuxer was documented to drop one frame at the join,
# and the tool compensated by padding the tail by a frame -- unconditionally.
# On an FFmpeg that does NOT drop it, the pad survived as content: a 47-frame
# span published 48 frames with the seam frame twice. The old seam check could
# not see it, because it accepted "sum or sum-1" of two pieces that already
# contained the pad, so a correct drop and an uncorrected pad both verified.
#
# The splice is now attempted unpadded and measured. These tests pin the
# measured path end to end; the drop-and-recover branch cannot occur where the
# join drops nothing, as it does here, so it is pinned separately as a decision
# in tests/run_unit_tests.sh.
t_dvd_trim_seam_frame_exact() {
    local d="$TMPROOT/trim_seam"; mkdir -p "$d"
    local tool="$ROOT/dvd_preservation/dvd_trim.sh"

    # NTSC MPEG-PS at 30000/1001 with per-frame markers. mp2 audio is bounded by
    # an explicit sample count rather than -shortest: 90 frames is
    # 90 * 48000 * 1001 / 30000 = 144144 samples. The program stream's own
    # initial PTS offset is kept -- content runs 0.533367s to 3.503003s -- since
    # it exercises the tool's raw-PTS handling rather than a tidied timeline.
    ffmpeg -hide_banner -loglevel error -y \
        -f lavfi -i 'nullsrc=s=352x240:r=30000/1001' \
        -f lavfi -i 'sine=f=440:r=48000' \
        -filter_complex "[0:v]geq=lum='16+N*2':cb=128:cr=128,trim=end_frame=90,setpts=PTS-STARTPTS[v];[1:a]atrim=end_sample=144144,asetpts=PTS-STARTPTS[a]" \
        -map "[v]" -map "[a]" -c:v mpeg2video -g 15 -b:v 2000k -c:a mp2 -b:a 192k \
        -f mpeg "$d/src.mpg" \
        || { echo "could not build the NTSC MPEG-PS marker source"; return 1; }
    [[ $(frames "$d/src.mpg") -eq 90 ]] \
        || { echo "the marker source is not 90 frames"; return 1; }

    # The content-range probe divides by avg_frame_rate, so its arithmetic is
    # sensitive to how that rate is formatted. A bare awk print gives "29.97"
    # for 30000/1001 and the reported last frame lands on 3.503003 instead of
    # 3.503000 -- three microseconds here, 0.0072s (0.216 frames) over a
    # two-hour tape. Asserting the refusal message pins the tool's own call
    # site, which a unit test on the format string cannot reach.
    local out rc
    out=$(cd "$d" && timeout 120 "$tool" --start 0.1 --end 2.5 src.mpg </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a start before the content was accepted"; return 1; }
    grep -q 'Valid raw-PTS frame range: 0\.533367 through 3\.503000s' <<<"$out" \
        || { echo "the reported content range lost precision: $out"; return 1; }

    cp -- "$d/src.mpg" "$d/work.mpg"
    local source_before; source_before=$(sha256sum <"$d/work.mpg")

    out=$(cd "$d" && timeout 600 "$tool" --start 1.0 --end 2.5 work.mpg </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "trim failed: $out"; return 1; }

    # The join is measured, and the run says which path it took.
    grep -q 'Seam verified: unpadded seam preserved all frames' <<<"$out" \
        || { echo "the seam path was not reported: $out"; return 1; }

    # Frames 13 through 59 inclusive, once each: 47 frames as ONE run. The
    # padded splice produced 48 with frame 57 twice.
    local markers; markers=$(frame_markers "$d/work_trimmed.mpg" 2)
    [[ $markers == '47|13-59|' ]] \
        || { echo "expected 47 frames as one run 13-59 with no duplicates, got $markers"; return 1; }

    # Timestamps advance, and the duration matches the frame count rather than
    # the padded piece arithmetic.
    ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of default=nw=1:nk=1 \
        "$d/work_trimmed.mpg" | awk '
            $1 != "N/A" { if (seen && $1 + 0 <= previous) { bad = 1 } previous = $1 + 0; seen = 1 }
            END { exit bad ? 1 : 0 }' \
        || { echo "the trimmed output has non-advancing timestamps"; return 1; }
    # Duration is a secondary, deliberately loose check: the frame count above
    # is the exact one, and an MPEG-PS container reports a PTS-span estimate
    # rather than frames x interval. 47 NTSC frames is 1.568s; two frames of
    # slack either side catches a piece lost or gained without pretending the
    # container's own figure is exact.
    local dur; dur=$(duration "$d/work_trimmed.mpg")
    awk -v d="$dur" 'BEGIN { exit !(d > 1.501 && d < 1.635) }' \
        || { echo "duration ${dur}s is not consistent with 47 NTSC frames"; return 1; }

    # Audio stays with the picture. The bound is derived from the fixture's own
    # grids rather than picked: video ends on a 1001/30000 s frame boundary and
    # audio on MP2's fixed 24 ms packet boundary, so the two endpoints cannot
    # coincide exactly and the worst legitimate gap is one of each. Measured
    # here at 37.5 ms -- just over one video frame, which is why a strict
    # one-frame bound would fail on a correct trim.
    local vdur adur
    vdur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=nw=1:nk=1 "$d/work_trimmed.mpg")
    adur=$(ffprobe -v error -select_streams a:0 -show_entries stream=duration -of default=nw=1:nk=1 "$d/work_trimmed.mpg")
    awk -v v="$vdur" -v a="$adur" \
        'BEGIN { frame = 1001 / 30000; packet = 0.024
                 d = v - a; if (d < 0) d = -d
                 exit !(d <= frame + packet) }' \
        || { echo "audio (${adur}s) and video (${vdur}s) are more than one video frame plus one MP2 packet apart"; return 1; }

    # The input is never the output, and the discarded ends are retained.
    [[ $(sha256sum <"$d/work.mpg") == "$source_before" ]] \
        || { echo "the source was modified"; return 1; }
    [[ -s $d/work_trim_preview_start.mpg && -s $d/work_trim_preview_end.mpg ]] \
        || { echo "the discarded segments were not retained"; return 1; }
}

# render_video_comparison.sh takes four numeric or time values on the command
# line and used to build python3 and awk programs out of them by string
# interpolation. Two were confirmed to execute: -o and -z each ran a payload
# that created a file. parse_time was injectable in the same way through a
# value containing a quote, which closes the Python string literal the part was
# interpolated into. Values are now checked at parse time and passed as
# arguments, so neither half depends on the other.
t_render_comparison_cli_is_not_code() {
    local d; d=$(workdir render_injection progressive.mp4)
    cp -- "$d/progressive.mp4" "$d/right.mp4"
    local marker="$d/EXECUTED"
    local tool="$ROOT/compare/render_video_comparison.sh"
    local out rc option payload

    # Each option, with a payload shaped for the interpreter it reaches.
    while IFS='|' read -r option payload <&3; do
        rm -f "$marker"
        out=$(cd "$d" && timeout 120 "$tool" "$option" "$payload" \
            progressive.mp4 right.mp4 </dev/null 2>&1); rc=$?
        [[ ! -e $marker ]] || { echo "$option executed the injected payload"; return 1; }
        (( rc == 2 )) || { echo "$option accepted an injected value (exit $rc): $out"; return 1; }
    done 3<<CASES
-o|0)+__import__("os").system("touch $marker")+(0
-z|1)+__import__("os").system("touch $marker")+(1
-d|1)+__import__("os").system("touch $marker")+(1
-t|1') + __import__('os').system('touch $marker') + float('0
-o|1; system("touch $marker")
CASES

    # The values these options legitimately take still work, including a
    # negative offset and every documented time format.
    local value
    for value in 5 1:30 00:01:30 90.5 0.5; do
        rm -rf "$d/run"; mkdir -p "$d/run"
        cp -- "$d/progressive.mp4" "$d/right.mp4" "$d/run/"
        ( cd "$d/run" && timeout 180 "$tool" -t "$value" -d 1 progressive.mp4 right.mp4 \
            </dev/null >/dev/null 2>&1 ) \
            || { echo "the documented time format '$value' was refused"; return 1; }
    done
    rm -rf "$d/run"; mkdir -p "$d/run"
    cp -- "$d/progressive.mp4" "$d/right.mp4" "$d/run/"
    ( cd "$d/run" && timeout 180 "$tool" -o -1.5 -z 2 -d 1 progressive.mp4 right.mp4 \
        </dev/null >/dev/null 2>&1 ) \
        || { echo "a negative offset with a zoom factor was refused"; return 1; }
    local rendered; rendered=$(find "$d/run" -maxdepth 1 -name 'comparison_*.mp4' -print -quit)
    [[ -n $rendered ]] || { echo "no comparison was rendered for valid values"; return 1; }
    # -z multiplies the source dimensions: the fixture is 320x240 side by side,
    # so 2x is 1280x480. Pinning a dimension keeps the zoom contract visible.
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of default=nw=1:nk=1 "$rendered" | paste -sd, -) == '1280,480' ]] \
        || { echo "-z 2 did not double the side-by-side dimensions"; return 1; }

    # A leading zero is still a whole number: Python's int() reads 08 as 8, and
    # only the shell's own arithmetic would have called it octal. Asserting the
    # dimensions proves it was applied as 8 rather than rejected, defaulted or
    # truncated. A 16x16 pair keeps that proof cheap -- the same case on the
    # 320x240 fixture is a 5120x1920 encode, which is a lot of work for every
    # run of the suite to carry on a constrained machine.
    rm -rf "$d/run"; mkdir -p "$d/run"
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'testsrc2=s=16x16:r=30' \
        -f lavfi -i 'sine=f=440:r=48000' -map 0:v -map 1:a \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -frames:v 60 \
        "$d/run/tiny_left.mp4" \
        || { echo "could not build the tiny zoom fixture"; return 1; }
    cp -- "$d/run/tiny_left.mp4" "$d/run/tiny_right.mp4"
    ( cd "$d/run" && timeout 120 "$tool" -z 08 -d 1 tiny_left.mp4 tiny_right.mp4 \
        </dev/null >/dev/null 2>&1 ) \
        || { echo "-z 08 was refused; a leading zero is still a whole number"; return 1; }
    rendered=$(find "$d/run" -maxdepth 1 -name 'comparison_*.mp4' -print -quit)
    # 16x16 side by side is 32x16; at a factor of 8 that is 256x128.
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of default=nw=1:nk=1 "$rendered" | paste -sd, -) == '256,128' ]] \
        || { echo "-z 08 was not applied as a factor of 8"; return 1; }

    # The factor is applied as a whole number and always was: int(ZOOM) used to
    # truncate 1.5 to 1 silently. It is now refused rather than surprising,
    # which keeps the original contract without hiding the rounding.
    for value in 1.5 0 00 abc; do
        out=$(cd "$d" && timeout 120 "$tool" -z "$value" -d 1 \
            progressive.mp4 right.mp4 </dev/null 2>&1); rc=$?
        (( rc == 2 )) || { echo "-z $value exited $rc, expected 2"; return 1; }
        grep -q 'requires a positive whole number' <<<"$out" \
            || { echo "-z $value was refused without naming the contract: $out"; return 1; }
        # No shell arithmetic diagnostic may appear alongside the refusal.
        # Validating with `(( value > 0 ))` exits 2 with the right message too,
        # but prints a bash error first on a leading-zero value, so the exit
        # code and message alone cannot tell the two implementations apart.
        # This checks for that noise specifically, not that the refusal is the
        # only output.
        if grep -qE '\(\(:|value too great|syntax error' <<<"$out"; then
            echo "-z $value produced a shell diagnostic before its refusal: $out"
            return 1
        fi
    done
}

# The arithmetic descendants of validated values were converted from
# interpolation to sys.argv/awk -v. That is defence in depth: their inputs are
# already numeric, so most of it supports no behavioural test at all, and an
# equivalence check over a value matrix is what actually pins it -- 5135 pairs
# of old and new SHELL fragments, run through bash so the quoting is exercised
# too, with no divergence on any input the old form accepted.
#
# One case is genuinely behavioural. `-n 08` passes require_number, because
# int("08") is 8 and a leading zero is a reasonable thing to type. Pasted into
# the source it became the literal `08`, which Python refuses outright:
#
#     SyntaxError: leading zeros in decimal integer literals are not permitted
#
# So the conversion fixed a reachable malformed-input defect, not only a
# theoretical one, and this pins it. The check is for the SyntaxError text
# rather than the exit status: the tool carried on past the failed command
# substitution with an empty value.
t_leading_zero_count_is_not_source() {
    local d; d=$(workdir leading_zero progressive.mp4)
    cp "$d/progressive.mp4" "$d/right.mp4"
    local out
    out=$(cd "$d" && timeout 180 "$ROOT/compare/blink_compare.sh" -t 0 -n 08 -r 1 \
        -d "$d/out" "$d/progressive.mp4" "$d/right.mp4" 2>&1 </dev/null)
    grep -q 'leading zeros' <<<"$out" \
        && { echo "-n 08 still reaches python3 as source: $out"; return 1; }
    grep -q 'SyntaxError' <<<"$out" \
        && { echo "-n 08 produced a python syntax error: $out"; return 1; }
    return 0
}

# Every numeric option of the two blink tools was demonstrated executing a
# payload: the value went straight into a `python3 -c` program. Six options,
# and each was found by exactly one of two payload shapes -- an arithmetic one
# for a value landing in an expression, a quote-breaking one for a value landing
# inside a string literal. Neither shape alone found more than half of them,
# which is why both are run against every option here.
#
# A leftover output directory from an earlier probe made blink_compare.sh refuse
# before it reached the interpolation, reporting a live injection as clean, so
# every case below gets its own directory.
t_blink_numeric_options_are_not_code() {
    local d; d=$(workdir blink_numeric progressive.mp4)
    cp "$d/progressive.mp4" "$d/right.mp4"
    local tool option shape payload case_dir marker out

    for shape in arithmetic quote-breaking; do
        while IFS='|' read -r tool option <&3; do
            case_dir=$(mktemp -d "$d/case.XXXXXX")
            marker="$case_dir/EXECUTED"
            if [[ $shape == arithmetic ]]; then
                payload="0 if __import__('os').system('touch $marker') else 1"
            else
                payload="0'),__import__('os').system('touch $marker"
            fi
            # -t/-s and -e keep each tool past its own argument checks so the
            # option under test is what decides the outcome.
            out=$(cd "$case_dir" && case "$tool" in
                    *blink_compare*) timeout 180 "$ROOT/$tool" -t 0 \
                        "$option" "$payload" "$d/progressive.mp4" "$d/right.mp4" ;;
                    *) timeout 180 "$ROOT/$tool" -s 0 -e 1 -d "$case_dir/out" \
                        "$option" "$payload" "$d/progressive.mp4" "$d/right.mp4" ;;
                  esac 2>&1 </dev/null)
            [[ ! -e $marker ]] \
                || { echo "${tool##*/} $option: a $shape payload executed"; return 1; }
            grep -q 'requires' <<<"$out" \
                || { echo "${tool##*/} $option: a $shape payload was not refused: $out"
                     return 1; }
        done 3<<OPTIONS
compare/blink_compare.sh|-o
compare/blink_compare.sh|-n
compare/blink_compare.sh|-r
compare/blink_survey.sh|-o
compare/blink_survey.sh|-i
compare/blink_survey.sh|-n
OPTIONS
    done

    # The grammar itself, driven directly. require_number is copied into three
    # tools; a value it admits must be one python3 will convert, and the
    # spellings it refuses are the same finite-decimal narrowing parse_time
    # makes -- no exponent, no leading whitespace, no nan or inf.
    local kind value verdict
    for tool in compare/blink_compare.sh compare/blink_survey.sh \
                compare/render_video_comparison.sh; do
        while IFS='|' read -r kind value verdict <&3; do
            out=$(bash -c "
                    set -uo pipefail
                    usage_error() { echo \"REFUSED: \$*\"; exit 2; }
                    eval \"\$(awk '/^require_number\(\) \{/,/^\}/' '$ROOT/$tool')\"
                    require_number -x \"\$1\" '$kind' && echo ACCEPTED
                " _ "$value" 2>&1)
            case "$verdict" in
                accept) [[ $out == ACCEPTED ]] \
                    || { echo "${tool##*/}: $kind '$value' should be accepted: $out"
                         return 1; } ;;
                refuse) grep -q '^REFUSED' <<<"$out" \
                    || { echo "${tool##*/}: $kind '$value' should be refused: $out"
                         return 1; } ;;
            esac
        done 3<<GRAMMAR
signed|-0.5|accept
signed|.5|accept
signed|45.|accept
signed|0|accept
signed|1e3|refuse
signed|nan|refuse
signed|inf|refuse
signed|+5|refuse
signed|x|refuse
signed||refuse
positive|0.5|accept
positive|0|refuse
positive|-1|refuse
positive-integer|08|accept
positive-integer|1|accept
positive-integer|0|refuse
positive-integer|2.5|refuse
positive-integer|-1|refuse
GRAMMAR
    done
}

# parse_time() is copied into five tools. Every copy split a time string on ':'
# and pasted the components into Python string literals, so a component holding
# a quote closed the literal and the rest ran as code. Unlike find_peak, whose
# input is ffmpeg's own output, this one is fed directly by the command line
# (blink_compare.sh -t, --start) and by answers typed at interactive prompts
# during a run; blink_compare.sh -t was demonstrated executing a payload.
#
# The function is exercised directly, as find_peak's test is: it is defined at
# the top level of each tool, and two of the copies are only reachable after an
# interactive alignment stage that needs a terminal.
#
# The supported formats are pinned as well as the refusals, because the
# cheapest way to "fix" an injection is to narrow what the tool accepts. Each
# value in the accepted table returns the same number the pre-fix copies
# returned, including the ones a stricter pattern would have quietly dropped:
# a bare leading point, a trailing point, a leading zero that is not octal to
# Python, and a negative time. Negatives reach a downstream guard that can say
# whether -t or the offset produced one; refusing them here would replace that
# with a generic format complaint.
#
# This table pins the supported and historically relevant spellings. It is NOT
# a compatibility proof against int()/float(): the new grammar is deliberately
# narrower than those, and the last four refusals below are values the pre-fix
# copies converted happily. nan and inf are the ones that justify the
# narrowing -- both parsed, and both put the literal text "nan" or "inf" into
# the seek arithmetic downstream, where no guard was looking for it.
t_parse_time_components_are_not_code() {
    local d; d=$(workdir parse_time); local marker="$d/EXECUTED"
    local tool label value expected out

    for tool in compare/blink_compare.sh compare/blink_survey.sh \
                compare/dual_compare.sh dv/dv_annotate.sh \
                compare/render_video_comparison.sh; do
        while IFS='|' read -r label value expected <&3; do
            rm -f "$marker"
            # Source just the function -- and the diagnostic helper the two
            # interactive copies delegate their message to -- then call it.
            out=$(cd "$d" && bash -c "
                    set -uo pipefail
                    eval \"\$(awk '/^time_format_error\(\) \{/,/^\}/' '$ROOT/$tool')\"
                    eval \"\$(awk '/^parse_time\(\) \{/,/^\}/' '$ROOT/$tool')\"
                    parse_time \"\$1\"
                " _ "$value" 2>&1)
            [[ ! -e $marker ]] \
                || { echo "${tool##*/}: a $label executed"; return 1; }
            if [[ $expected == REFUSED ]]; then
                grep -qE 'Invalid time format|Could not parse time value' <<<"$out" \
                    || { echo "${tool##*/}: a $label was not refused clearly: $out"
                         return 1; }
                # A traceback means the value reached the interpreter and the
                # refusal came from Python, not from the guard. Written as an
                # `if`: a `grep && { ... }` here is the loop body's last
                # command, and a non-matching grep would return 1 from the
                # whole function under set -e -- a pass reported as a failure.
                if grep -q 'Traceback' <<<"$out"; then
                    echo "${tool##*/}: a $label reached python3: $out"
                    return 1
                fi
            elif [[ $out != "$expected" ]]; then
                echo "${tool##*/}: $label '$value' gave '$out', expected '$expected'"
                return 1
            fi
        done 3<<CASES
raw seconds|45.2|45.2
whole second|0|0.0
leading point|.5|0.5
trailing point|45.|45.0
MM:SS|1:30|90.0
HH:MM:SS|1:06:11|3971.0
HH:MM:SS with a fraction|01:06:11.000|3971.0
leading zero, not octal|08:30|510.0
negative time|-5|-5.0
placeholder copied from a printed example|TIME|REFUSED
empty value||REFUSED
lone point|.|REFUSED
lone sign|-|REFUSED
trailing sign|1-|REFUSED
double point|1.2.3|REFUSED
too many components|1:2:3:4|REFUSED
non-numeric minutes|a:30|REFUSED
python spelling outside the time contract: exponent|1e3|REFUSED
python spelling outside the time contract: explicit plus|+5|REFUSED
python spelling outside the time contract: leading space| 5|REFUSED
python spelling outside the time contract: underscore|1_0|REFUSED
not a finite time: nan|nan|REFUSED
not a finite time: inf|inf|REFUSED
not a finite time: signed inf|-inf|REFUSED
not a finite time: infinity|infinity|REFUSED
fractional minutes int() would reject|1.5:30|REFUSED
payload in the seconds component|0'),__import__('os').system('touch $marker|REFUSED
payload in the MM:SS seconds|1:0'),__import__('os').system('touch $marker|REFUSED
payload in the HH:MM:SS seconds|1:1:0'),__import__('os').system('touch $marker|REFUSED
payload in the minutes component|0'),0)#|REFUSED
CASES
    done
}

# find_peak() is copied into four tools -- dv_annotate.sh, dual_compare.sh and
# the two QualityChecks reports -- and every copy built a Python expression by
# interpolating two values into it. Neither is attacker-supplied today: START is
# a second parameter no caller passes, so it is always the literal 0, and
# PEAK_TIME is scraped from ffmpeg's own ametadata output. But the shape is the
# one that executed in render_video_comparison.sh and dvd_splice_scan.sh, and a
# PEAK_TIME that is merely malformed produced a Python traceback rather than the
# NOT_FOUND the function documents.
#
# The function is exercised directly: it is defined at the top level of each
# tool, so the test sources the body and drives it with a stub ffmpeg, which is
# the only way to control what the scrape returns.
#
# What this can and cannot distinguish: removing the numeric guard is caught
# here, because a malformed scrape then reaches float() and the traceback
# returns. Restoring the interpolation while the guard stands is NOT catchable
# and cannot be -- the guard admits only numeric syntax, so nothing that reaches
# the program can behave differently either way. The argument passing is
# eliminated risk and defence in depth, not a behaviour this fixture can pin.
# The lone-sign and trailing-sign cases exist because a looser `case` pattern in
# two of the copies accepted them and let float() fail.
t_find_peak_scraped_value_is_data() {
    local d; d=$(workdir find_peak progressive.mp4); mkdir -p "$d/bin"
    local marker="$d/EXECUTED"

    # A stub standing in for the astats pass, emitting whatever the case needs.
    # The real invocation asks ametadata to write to a file named inside its own
    # -af argument, so the stub has to find that name and write there; printing
    # to stdout would leave the scrape reading an empty file.
    cat >"$d/bin/ffmpeg" <<'STUB'
#!/usr/bin/env bash
printf 'called\n' >>"$FFMPEG_STUB_LOG"
target=""
for argument in "$@"; do
    case "$argument" in *file=*) target=${argument##*file=}; target=${target%\"} ;; esac
done
[[ -n $target ]] || exit 0
{
    printf 'frame:0 pts:0 pts_time:%s\n' "$PEAK_PTS"
    printf 'lavfi.astats.Overall.Peak_level=-12.0\n'
} >"$target"
exit 0
STUB
    chmod +x "$d/bin/ffmpeg"

    local tool label value expected out
    for tool in dv/dv_annotate.sh compare/dual_compare.sh \
                capture/QualityChecks/hi8_quality.sh capture/QualityChecks/vhs_quality.sh; do
        while IFS='|' read -r label value expected <&3; do
            rm -f "$marker"
            # Source just the function, then call it with the stub on PATH.
            out=$(cd "$d" && PATH="$d/bin:$PATH" PEAK_PTS="$value" PEAK_WINDOW=5 \
                FFMPEG_STUB_LOG="$d/ffmpeg-calls" \
                bash -c "
                    set -uo pipefail
                    eval \"\$(awk '/^find_peak\(\) \{/,/^\}/' '$ROOT/$tool')\"
                    find_peak '$d/progressive.mp4'
                " 2>&1)
            [[ ! -e $marker ]] \
                || { echo "${tool##*/}: a scraped $label executed"; return 1; }
            [[ $out == "$expected" ]] \
                || { echo "${tool##*/}: a scraped $label gave '$out', expected '$expected'"; return 1; }
        done 3<<CASES
number|1.5|1.5
negative number|-2.25|-2.25
malformed value|N/A|NOT_FOUND
empty value||NOT_FOUND
lone sign|-|NOT_FOUND
lone point|.|NOT_FOUND
sign and point|-.|NOT_FOUND
trailing sign|1-|NOT_FOUND
double point|1.2.3|NOT_FOUND
python payload|1) + __import__('os').system('touch $marker') + (0|NOT_FOUND
CASES

        # START is find_peak's optional second argument. It is what ffmpeg's
        # -ss receives, so it has to be checked before the decode rather than
        # after it -- a guard below the ffmpeg call cannot stop a nonsense seek,
        # and the no-peak return would skip it entirely.
        out=$(cd "$d" && PATH="$d/bin:$PATH" PEAK_PTS=1.5 PEAK_WINDOW=5 \
            FFMPEG_STUB_LOG="$d/ffmpeg-calls" \
            bash -c "
                set -uo pipefail
                eval \"\$(awk '/^find_peak\(\) \{/,/^\}/' '$ROOT/$tool')\"
                find_peak '$d/progressive.mp4' 2.5
            " 2>&1)
        [[ $out == '4.0' ]] \
            || { echo "${tool##*/}: an offset start gave '$out', expected 4.0"; return 1; }

        : >"$d/ffmpeg-calls"
        out=$(cd "$d" && PATH="$d/bin:$PATH" PEAK_PTS=1.5 PEAK_WINDOW=5 \
            FFMPEG_STUB_LOG="$d/ffmpeg-calls" \
            bash -c "
                set -uo pipefail
                eval \"\$(awk '/^find_peak\(\) \{/,/^\}/' '$ROOT/$tool')\"
                find_peak '$d/progressive.mp4' 'nonsense'
            " 2>&1)
        [[ $out == 'NOT_FOUND' ]] \
            || { echo "${tool##*/}: a malformed start gave '$out', expected NOT_FOUND"; return 1; }
        [[ ! -s $d/ffmpeg-calls ]] \
            || { echo "${tool##*/}: ffmpeg was decoded before the start was checked"; return 1; }
    done
}

# view_dropout.sh takes a timestamp and a duration positionally and built five
# python3 expressions out of them. Both executed, each needing a payload shaped
# for its own context: DURATION lands inside `v = CENTER - DURATION/2`, so an
# arithmetic-shaped value runs, while TIMESTAMP is pasted into a quoted literal
# and needs a quote to break out. A single payload shape finds neither, which is
# why the earlier eight-tool sweep reported this tool clean.
t_view_dropout_positionals_are_not_code() {
    local d; d=$(workdir view_dropout progressive.mp4); mkdir -p "$d/bin"
    local tool="$ROOT/capture/QualityChecks/Dropouts/view_dropout.sh"
    local marker="$d/EXECUTED"
    # The tool ends by handing the clip to a viewer; stub it so a valid run
    # completes instead of waiting for a person.
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/mpv"
    chmod +x "$d/bin/mpv"
    local out rc

    rm -f "$marker"
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 120 "$tool" progressive.mp4 0.5 \
        "0; __import__('os').system('touch $marker'); y=1" </dev/null 2>&1); rc=$?
    [[ ! -e $marker ]] || { echo "an arithmetic-shaped DURATION executed"; return 1; }
    (( rc == 2 )) || { echo "an injected DURATION exited $rc, expected 2: $out"; return 1; }
    grep -q 'DURATION must be a positive number' <<<"$out" \
        || { echo "the DURATION refusal did not explain itself: $out"; return 1; }

    rm -f "$marker"
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 120 "$tool" progressive.mp4 \
        "0'; __import__('os').system('touch $marker'); ts='0" 2 </dev/null 2>&1); rc=$?
    [[ ! -e $marker ]] || { echo "a quote-breaking TIMESTAMP executed"; return 1; }
    (( rc == 2 )) || { echo "an injected TIMESTAMP exited $rc, expected 2: $out"; return 1; }
    grep -q 'TIMESTAMP must be seconds' <<<"$out" \
        || { echo "the TIMESTAMP refusal did not explain itself: $out"; return 1; }

    # Every documented timestamp form still works, and so does a duration.
    local value
    for value in 0.5 0:01 00:00:01; do
        rm -rf "$d/run"; mkdir -p "$d/run"; cp -- "$d/progressive.mp4" "$d/run/"
        ( cd "$d/run" && PATH="$d/bin:$PATH" timeout 120 "$tool" progressive.mp4 "$value" 1 \
            </dev/null >/dev/null 2>&1 ) \
            || { echo "the documented timestamp '$value' was refused"; return 1; }
    done
}

# ------------------------------------------------- interpreter injection
# Numeric CLI values that end up inside an awk or python program are a way to
# run code, not merely a way to get a wrong answer. dvd_splice_scan.sh built an
# awk BEGIN block by string interpolation, so --audio-window '1; system("...")'
# executed. The fix is both halves: reject values that are not numbers, and pass
# the number as data (awk -v) so even an accepted value is never program text.
t_cli_values_are_not_program_text() {
    local d; d=$(workdir cli_injection interlaced.mpg)
    local marker="$d/EXECUTED"
    local payload="1; system(\"touch $marker\")"
    local out rc

    # The demonstrated case.
    out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
        --audio-window "$payload" interlaced.mpg </dev/null 2>&1); rc=$?
    # Checked first, and before the exit status: whether code ran is the
    # question, and a refusal that still executed the payload would otherwise
    # be reported as a wrong exit code.
    [[ ! -e $marker ]] || { echo "the injected awk code ran"; return 1; }
    (( rc == 2 )) || { echo "an injected --audio-window exited $rc, expected 2: $out"; return 1; }
    grep -q 'requires a non-negative number' <<<"$out" \
        || { echo "the refusal did not explain itself: $out"; return 1; }

    # Its siblings reach the same expressions, so they are checked the same way.
    local option
    for option in --scene-threshold --audio-ratio --match-window; do
        out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
            "$option" "$payload" interlaced.mpg </dev/null 2>&1); rc=$?
        (( rc == 2 )) || { echo "$option accepted a non-numeric value (exit $rc)"; return 1; }
        [[ ! -e $marker ]] || { echo "$option executed the injected code"; return 1; }
    done

    # Values that ARE numbers still work: the scan runs and reports its windows.
    out=$(cd "$d" && timeout 300 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
        --audio-window 0.5 interlaced.mpg </dev/null 2>&1) \
        || { echo "a valid --audio-window was refused: $out"; return 1; }
    grep -qE 'Captured [0-9]+ audio window' <<<"$out" \
        || { echo "the audio window was not applied: $out"; return 1; }

    # Syntax is not the whole contract: a value can parse as a number and still
    # be one the tool cannot act on. Each option's documented domain is checked
    # at parse time, before any scanning starts.
    local option value expected
    while IFS='|' read -r option value expected <&3; do
        out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
            "$option" "$value" interlaced.mpg </dev/null 2>&1); rc=$?
        (( rc == 2 )) \
            || { echo "$option $value exited $rc, expected 2: $out"; return 1; }
        grep -qF "$expected" <<<"$out" \
            || { echo "$option $value was refused without naming its range: $out"; return 1; }
    done 3<<'CASES'
--audio-window|0|must be greater than 0
--scene-threshold|2|must be at most 1
--audio-ratio|0|must be at least 3
CASES

    # --match-window 0 is documented as valid -- it asks for exact coincidence
    # between a visual and an audio hit -- so the zero-inclusive boundary is
    # pinned as deliberately as the rejections above. Without this, tightening
    # the range to N > 0 would break a documented use and no test would notice.
    out=$(cd "$d" && timeout 300 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
        --match-window 0 interlaced.mpg </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "the documented --match-window 0 was refused: $out"; return 1; }
    grep -qF 'Match window      : +/- 0s' <<<"$out" \
        || { echo "--match-window 0 was not applied: $out"; return 1; }

    # An option whose value never arrived must not fall back to the default.
    out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_splice_scan.sh" \
        interlaced.mpg --audio-window </dev/null 2>&1); rc=$?
    (( rc == 2 )) || { echo "a dangling option exited $rc, expected 2: $out"; return 1; }
    grep -q -- '--audio-window requires a value' <<<"$out" \
        || { echo "the dangling option was not named: $out"; return 1; }

    # dvd_remove_segment.sh already validates its cut times; keep it that way,
    # since the same interpolation style is used throughout it.
    out=$(cd "$d" && timeout 120 "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
        interlaced.mpg "$payload" 2 </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an injected cut_start was accepted"; return 1; }
    [[ ! -e $marker ]] || { echo "an injected cut_start executed"; return 1; }
}

# --------------------------------------------------- MPG chapter seeding
# seed_mpg_chapters.sh copies DV chapter titles onto an MPG as draft positions.
# Marks landing past the end of a shorter trimmed MPG are legitimate here --
# they are placeholders awaiting retiming, and refusing them would discard the
# titles and their order, which is the only thing the tool claims to provide.
# Silence is the failure mode worth testing: an unreachable mark would otherwise
# be discovered by hand, later, in the viewer.
t_seed_mpg_duration_warning() {
    local d; d=$(workdir seed_mpg interlaced.mpg interlaced_long.mpg ntsc.dv)
    local tool="$ROOT/chapters/seed_mpg_chapters.sh"
    mv -- "$d/interlaced.mpg" "$d/short.mpg"
    mv -- "$d/interlaced_long.mpg" "$d/long.mpg"
    mkdir -p "$d/ntsc.annotations"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOpening\n0.500000\t00:00:00.500\tMiddle\n4.000000\t00:00:04.000\tLate\n' \
        >"$d/ntsc.annotations/chapters_raw.tsv"

    # The short MPG runs about 1.0s, so the 4.0s mark is beyond its end.
    local out rc
    out=$(cd "$d" && timeout 120 "$tool" ntsc.dv short.mpg 2>&1); rc=$?
    (( rc == 0 )) \
        || { echo "a seed with marks beyond the MPG duration was rejected: $out"; return 1; }
    grep -q '1 seeded mark(s) fall beyond the MPG duration of 1\.011s' <<<"$out" \
        || { echo "the count or duration was not reported: $out"; return 1; }
    grep -q 'First: 00:00:04\.000  Late' <<<"$out" \
        || { echo "the first offending chapter was not named: $out"; return 1; }
    grep -q 'draft was still' <<<"$out" \
        || { echo "the warning did not say the draft was written anyway: $out"; return 1; }
    # Warned, not refused: every title survives, in order.
    [[ $(awk 'NR > 1 && NF >= 3' "$d/short.annotations/chapters_raw.tsv" | wc -l) -eq 3 ]] \
        || { echo "the seeded draft is missing marks"; return 1; }
    # Matched on the timecode and title rather than the seconds field: the
    # seeder writes 4.000 where the DV sidecar held 4.000000, and the number of
    # decimal places is not what this test is about.
    grep -qF $'00:00:04.000\tLate' "$d/short.annotations/chapters_raw.tsv" \
        || { echo "the out-of-range mark was dropped from the draft"; return 1; }

    # Every mark fits inside the longer MPG: no warning at all.
    out=$(cd "$d" && timeout 120 "$tool" ntsc.dv long.mpg 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding onto the longer MPG failed: $out"; return 1; }
    grep -q 'WARNING' <<<"$out" \
        && { echo "an in-range seed produced a warning: $out"; return 1; }

    # A bare stem resolved through --mpg-dir must be probed too. The check
    # looked at the literal argument before, so this form reported the media as
    # unresolvable even with the file sitting right there.
    mkdir -p "$d/media"
    cp -- "$d/short.mpg" "$d/media/transfer.mpg"
    out=$(cd "$d" && timeout 120 "$tool" --mpg-dir media ntsc.dv transfer 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding a bare stem failed: $out"; return 1; }
    grep -q '1 seeded mark(s) fall beyond the MPG duration of 1\.011s' <<<"$out" \
        || { echo "a bare stem was not probed for its duration: $out"; return 1; }

    # An annotations directory finds its media beside it.
    out=$(cd "$d" && timeout 120 "$tool" --force ntsc.dv media/transfer.annotations 2>&1); rc=$?
    (( rc == 0 )) || { echo "re-seeding an annotations directory failed: $out"; return 1; }
    grep -q 'fall beyond the MPG duration' <<<"$out" \
        || { echo "an annotations directory did not find its sibling media: $out"; return 1; }

    # No MPG media to measure: say so rather than skipping the check silently.
    mkdir -p "$d/mpgonly.annotations"
    out=$(cd "$d" && timeout 120 "$tool" ntsc.dv mpgonly.annotations 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding into a bare annotations directory failed: $out"; return 1; }
    grep -q 'could not be resolved' <<<"$out" \
        || { echo "an unresolvable MPG did not say so: $out"; return 1; }
    grep -q 'duration validation was not performed' <<<"$out" \
        || { echo "an unresolvable MPG did not report that the check was skipped: $out"; return 1; }
}

# Through the pair's alignment each DV mark moves by the offset at its own
# position, interpolated between the points on the DV timeline. The marks
# below are arithmetic on the alignment, not on pictures: the MPG fixture runs
# 5.015 s, and the alignment kept beside it (MPG on the left, offset = MPG - DV)
# has points at DV 0.1 (+0.5) and DV 2.0 (+0.7).
t_seed_mpg_through_alignment() {
    local d; d=$(workdir seed_mpg_aligned interlaced_long.mpg ntsc.dv)
    local tool="$ROOT/chapters/seed_mpg_chapters.sh" out rc
    mv -- "$d/interlaced_long.mpg" "$d/tape.mpg"
    cp -- "$d/ntsc.dv" "$d/other.dv"
    mkdir -p "$d/ntsc.annotations" "$d/other.annotations" "$d/tape.annotations" "$d/root"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOpening\n1.000000\t00:00:01.000\tMiddle\n2.000000\t00:00:02.000\tLate\n4.900000\t00:00:04.900\tPast the DVD\n' \
        >"$d/ntsc.annotations/chapters_raw.tsv"
    printf 'dv_secs\ttc\ttitle\n0.500000\t00:00:00.500\tIntro\n1.000000\t00:00:01.000\tWalk\n2.000000\t00:00:02.000\tRun\n' \
        >"$d/other.annotations/chapters_raw.tsv"
    # write_alignment FILE LEFT RIGHT LEFT_SIZE RIGHT_SIZE POINTS_JSON
    write_alignment() {
        python3 - "$@" <<'PY'
import json, sys
path, left, right, left_size, right_size, points = sys.argv[1:]
data = {"left_file": left, "right_file": right, "offset": 0.0, "offset_points": json.loads(points)}
if left_size:
    data.update(left_file_size=int(left_size), right_file_size=int(right_size))
open(path, "w", encoding="utf-8").write(json.dumps(data) + "\n")
PY
    }
    local mpg_size dv_size
    mpg_size=$(stat -c %s "$d/tape.mpg"); dv_size=$(stat -c %s "$d/ntsc.dv")
    write_alignment "$d/tape.annotations/alignment.json" "$d/tape.mpg" "$d/ntsc.dv" \
        "$mpg_size" "$dv_size" '[{"secs": 0.6, "offset": 0.5}, {"secs": 2.7, "offset": 0.7}]'

    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" "$d/ntsc.dv" "$d/tape.mpg" 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding through the kept alignment failed: $out"; return 1; }
    grep -qF 'kept beside the media' <<<"$out" \
        || { echo "the alignment beside the MPG was not used: $out"; return 1; }
    grep -qF '1 chapter(s) outside the MPG left out' <<<"$out" \
        || { echo "the mark beyond the MPG was not reported as left out: $out"; return 1; }
    python3 - "$d" <<'PY' || return 1
import json, sys
d = sys.argv[1]
rows = [l.rstrip("\n").split("\t") for l in open(f"{d}/tape.annotations/chapters_raw.tsv", encoding="utf-8")][1:]
got = [(round(float(r[0]), 6), r[1], r[2]) for r in rows]
# Opening is the first chapter at the DV's start: the MPG's start. Middle at
# DV 1.0 takes 0.5 + 0.9/1.9 * 0.2; Late at DV 2.0 the second point's +0.7.
want = [(0.0, "00:00:00.000", "Opening"), (1.594737, "00:00:01.595", "Middle"),
        (2.7, "00:00:02.700", "Late")]
assert got == want, got
txt = open(f"{d}/tape.annotations/chapters.txt", encoding="utf-8").read()
assert "CHAPTER02=00:00:01.595\nCHAPTER02NAME=Middle\n" in txt, txt
rec = json.load(open(f"{d}/tape.annotations/chapter_seed_record.json", encoding="utf-8"))
assert rec["review_status"] == "UNREVIEWED" and rec["chapter_count"] == 3, rec
assert rec["dv_span_secs"] == [0.0, 4.9], rec
assert rec["mpg_file"] == f"{d}/tape.mpg" and rec["dv_media"] == f"{d}/ntsc.dv", rec
assert rec["dv_chapters_source"] == f"{d}/ntsc.annotations/chapters_raw.tsv", rec
assert rec["alignment_file"] == f"{d}/tape.annotations/alignment.json", rec
aligned = json.load(open(rec["alignment_file"], encoding="utf-8"))
assert rec["alignment_points"] == aligned["offset_points"], rec
PY
    # The audit reads the record: the DV's marks within its span pair with the
    # MPG's, in order, so the counts agree and nothing is refused.
    "$ROOT/chapters/audit_translated_chapter_cuts.py" "$d" --json "$d/audit.json" \
        --manual-tsv "$d/review.tsv" --sample-rate 0 >/dev/null 2>&1
    python3 - "$d/audit.json" <<'PY' || { echo "the audit did not read the seeded record: $(head -c 600 "$d/audit.json" 2>&1)"; return 1; }
import json, sys
report = json.load(open(sys.argv[1], encoding="utf-8"))
assert len(report["records"]) == 1 and not report["errors"], report["errors"]
assert len(report["results"]) == 3, report["results"]
PY

    # Named with --alignment, the DV on the left (offset = DV - MPG = 0.8):
    # Intro maps before the MPG's start and is the chapter under way there.
    write_alignment "$d/dv_left.json" "$d/other.dv" "$d/tape.mpg" "" "" '[{"secs": 1.5, "offset": 0.8}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force --alignment "$d/dv_left.json" \
        "$d/other.dv" "$d/tape.mpg" 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding through a named DV-left alignment failed: $out"; return 1; }
    grep -qF 'named with --alignment' <<<"$out" || { echo "the named alignment was not used: $out"; return 1; }
    [[ $(cut -f1,3 "$d/tape.annotations/chapters_raw.tsv" | tail -n +2 | tr '\t\n' ' |') \
        == '0.000000 Intro|0.200000 Walk|1.200000 Run|' ]] \
        || { echo "the DV-left alignment placed the marks wrongly: $(cat "$d/tape.annotations/chapters_raw.tsv")"; return 1; }
    # A larger offset (1.1) puts Walk under way at the start, and Intro wholly
    # before the MPG: Intro is left out and the span starts at Walk.
    write_alignment "$d/dv_left.json" "$d/other.dv" "$d/tape.mpg" "" "" '[{"secs": 1.5, "offset": 1.1}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force --alignment "$d/dv_left.json" \
        "$d/other.dv" "$d/tape.mpg" 2>&1) || { echo "re-seeding with a larger offset failed: $out"; return 1; }
    [[ $(cut -f1,3 "$d/tape.annotations/chapters_raw.tsv" | tail -n +2 | tr '\t\n' ' |') \
        == '0.000000 Walk|0.900000 Run|' ]] \
        || { echo "the chapter under way at the start was not placed there: $(cat "$d/tape.annotations/chapters_raw.tsv")"; return 1; }
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["dv_span_secs"] == [1.0, 2.001], r' \
        "$d/tape.annotations/chapter_seed_record.json" || { echo "the span does not start at the chapter under way"; return 1; }
    # The DV's own first chapter, at the DV's start, starts the MPG only when
    # the MPG reaches it. Here the MPG begins 1.1 s into the DV: Opening is
    # left out, and Middle, under way there, starts the MPG.
    write_alignment "$d/ntsc_left.json" "$d/ntsc.dv" "$d/tape.mpg" "" "" '[{"secs": 1.5, "offset": 1.1}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force --alignment "$d/ntsc_left.json" \
        "$d/ntsc.dv" "$d/tape.mpg" 2>&1) || { echo "seeding an MPG that starts later failed: $out"; return 1; }
    [[ $(cut -f1,3 "$d/tape.annotations/chapters_raw.tsv" | tail -n +2 | tr '\t\n' ' |') \
        == '0.000000 Middle|0.900000 Late|3.800000 Past the DVD|' ]] \
        || { echo "a DV start the MPG does not reach was kept: $(cat "$d/tape.annotations/chapters_raw.tsv")"; return 1; }
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["dv_span_secs"] == [1.0, 4.901], r' \
        "$d/tape.annotations/chapter_seed_record.json" || { echo "the span does not start at Middle"; return 1; }
    # An MPG lying wholly within one chapter (here DV 1 to 6 s, inside a
    # chapter from 0 to 8 s) has no chapter boundary of its own: the chapter
    # under way starts it, and is all it holds.
    mkdir -p "$d/whole.annotations"
    cp -- "$d/ntsc.dv" "$d/whole.dv"
    printf 'dv_secs\ttc\ttitle\n0.000000\t00:00:00.000\tOnly\n8.000000\t00:00:08.000\tLater\n' \
        >"$d/whole.annotations/chapters_raw.tsv"
    write_alignment "$d/whole_left.json" "$d/whole.dv" "$d/tape.mpg" "" "" '[{"secs": 3.0, "offset": 1.0}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force --alignment "$d/whole_left.json" \
        "$d/whole.dv" "$d/tape.mpg" 2>&1) || { echo "an MPG within one chapter was refused: $out"; return 1; }
    [[ $(cut -f1,3 "$d/tape.annotations/chapters_raw.tsv" | tail -n +2 | tr '\t\n' ' |') == '0.000000 Only|' ]] \
        || { echo "the chapter under way was not kept: $(cat "$d/tape.annotations/chapters_raw.tsv")"; return 1; }
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["dv_span_secs"] == [0.0, 8.0], r' \
        "$d/tape.annotations/chapter_seed_record.json" || { echo "the span is not the one chapter"; return 1; }

    # An alignment measured on another version of the MPG describes another
    # timeline: refused when named, passed over when found, and then a
    # comparison session's alignment is used.
    write_alignment "$d/tape.annotations/alignment.json" "$d/tape.mpg" "$d/ntsc.dv" \
        "$((mpg_size + 1))" "$dv_size" '[{"secs": 0.6, "offset": 0.5}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force \
        --alignment "$d/tape.annotations/alignment.json" "$d/ntsc.dv" "$d/tape.mpg" 2>&1); rc=$?
    (( rc != 0 )) || { echo "an alignment of another version of the MPG was accepted when named"; return 1; }
    grep -qF 'measured on another version of tape.mpg' <<<"$out" \
        || { echo "the refusal did not say why: $out"; return 1; }
    mkdir -p "$d/root/non-ai/compare_tape_vs_ntsc"
    write_alignment "$d/root/non-ai/compare_tape_vs_ntsc/alignment.json" "$d/tape.mpg" "$d/ntsc.dv" \
        "" "" '[{"secs": 1.0, "offset": 1.0}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force "$d/ntsc.dv" "$d/tape.mpg" 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding through a session's alignment failed: $out"; return 1; }
    grep -qF "a comparison session's" <<<"$out" \
        || { echo "the session's alignment was not used after the stale one: $out"; return 1; }
    grep -qF 'not used' <<<"$out" || { echo "the stale alignment was passed over silently: $out"; return 1; }

    # No alignment anywhere: the DV's times copied unchanged, still recorded.
    rm -rf -- "$d/root/non-ai" "$d/tape.annotations/alignment.json"
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --force "$d/ntsc.dv" "$d/tape.mpg" 2>&1); rc=$?
    (( rc == 0 )) || { echo "seeding without an alignment failed: $out"; return 1; }
    grep -qF "the DV's times are copied unchanged" <<<"$out" \
        || { echo "the copy was not announced: $out"; return 1; }
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["review_status"] == "UNREVIEWED" and r["alignment_file"] == "" and r["chapter_count"] == 4 and "dv_span_secs" not in r and r["translation"].startswith("DV times copied"), r' \
        "$d/tape.annotations/chapter_seed_record.json" || { echo "the copied seed's record is wrong"; return 1; }

    # A translated time within half a millisecond of a minute is written as
    # the next minute: a seconds field of 60 is no time a muxer accepts. With
    # no MPG beside its annotations nothing is left out, so the mark stays.
    mkdir -p "$d/late.annotations" "$d/nomedia.annotations"
    cp -- "$d/ntsc.dv" "$d/late.dv"
    printf 'dv_secs\ttc\ttitle\n59.900000\t00:00:59.900\tOn the minute\n' >"$d/late.annotations/chapters_raw.tsv"
    write_alignment "$d/minute.json" "$d/nomedia.mpg" "$d/late.dv" "" "" '[{"secs": 60.0, "offset": 0.0997}]'
    out=$(VIDEO_PRESERVATION_ROOT="$d/root" timeout 120 "$tool" --alignment "$d/minute.json" \
        "$d/late.dv" "$d/nomedia.annotations" 2>&1) || { echo "seeding onto the minute failed: $out"; return 1; }
    grep -qxF 'CHAPTER01=00:01:00.000' "$d/nomedia.annotations/chapters.txt" \
        || { echo "a time on the minute was not carried into it: $(cat "$d/nomedia.annotations/chapters.txt")"; return 1; }
    grep -qF $'\t00:01:00.000\tOn the minute' "$d/nomedia.annotations/chapters_raw.tsv" \
        || { echo "the raw timecode disagrees: $(cat "$d/nomedia.annotations/chapters_raw.tsv")"; return 1; }
}

# --------------------------------------------------- row-spatial sobel gate
# The optional sobel edge-energy gate (--row-spatial). Its whole purpose is to
# separate the two things temporal metrics cannot: blocky corruption filling a
# band with new edges, and a smooth luma shift in the same band that the
# temporal gates score the same way. Altering one source frame produces TWO YDIF
# transitions -- into the altered frame and back out of it -- so each fixture
# below is a two-frame event at the same timestamp, in the same band, of the
# same type. They differ only in magnitude (107.5 against 40.0), which is
# exactly why the temporal gates cannot be asked to tell them apart: both clear
# every one of them. Only the blocky fixture also spikes the edge energy, so the
# gate is tested from both sides on real encoded video rather than by assertion.
t_dropout_row_spatial_matrix() {
    local d="$TMPROOT/dropout_row_spatial"; mkdir -p "$d"
    local detector="$ROOT/capture/QualityChecks/Dropouts/detect_dropouts.py" out
    # A gently textured background: 8-line stripes 20 levels apart. It has to
    # carry real edge energy (a flat field would make any edge an infinite
    # spike, passing the gate trivially) while leaving headroom above it.
    local bg='if(lt(mod(Y\,16)\,8),140,120)'
    local flags=(--no-yavg --no-ydif --rows 4 --row-crop-bottom 0 --no-view-script)

    # Blocky: frame 30, band 1 (rows 30-59) replaced by high-contrast 4px bars.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30)*between(Y,30,59), if(lt(mod(X\,8)\,4),235,20), $bg)':cb=128:cr=128" \
        -c:v ffv1 "$d/blocky.mkv" \
        || { echo "could not build the blocky row-band fixture"; return 1; }
    # Smooth: the same band, same frame, shifted +40 levels. A uniform offset
    # leaves every gradient in the band exactly as it was.
    ffmpeg -v error -y -f lavfi -i 'nullsrc=s=160x120:r=30:d=2' \
        -vf "geq=lum='if(eq(N,30)*between(Y,30,59), $bg+40, $bg)':cb=128:cr=128" \
        -c:v ffv1 "$d/smooth.mkv" \
        || { echo "could not build the smooth row-band fixture"; return 1; }

    # Without the gate the two are the same event to the detector: same
    # timestamp, duration, frame count and type, differing only in peak. If
    # they ever stopped agreeing on that shape, the comparison below would be
    # between two different situations rather than between two verdicts.
    local fixture peak
    for fixture in blocky:107.5 smooth:40.0; do
        peak=${fixture#*:}; fixture=${fixture%:*}
        out=$(python3 "$detector" "${flags[@]}" "$d/$fixture.mkv" 2>&1) \
            || { echo "detector failed on $fixture: $out"; return 1; }
        grep -qF 'Detected 1 event(s)' <<<"$out" \
            || { echo "$fixture is not a single event without the spatial gate: $out"; return 1; }
        grep -qE "00:00:01\.000 +0\.067s +2 +$peak +$peak +band" <<<"$out" \
            || { echo "$fixture does not have the shared two-frame shape at peak $peak: $out"; return 1; }
    done

    # With the gate, the blocky defect survives -- at the same frame, band and
    # classification it had before.
    out=$(python3 "$detector" "${flags[@]}" --row-spatial "$d/blocky.mkv" 2>&1) \
        || { echo "detector failed on the blocky fixture: $out"; return 1; }
    grep -qF 'Detected 1 event(s)' <<<"$out" \
        || { echo "the spatial gate rejected blocky corruption: $out"; return 1; }
    # One frame, not two. The band's return to normal on frame 31 is another
    # YDIF transition of the same size, and the temporal gates flag it too --
    # without the spatial gate this event spans 0.067s. Only the corrupt frame
    # carries new edges, so asserting the exact range is what pins the gate's
    # effect on the event's shape, not merely on whether it survives.
    grep -qE '00:00:01\.000 +0\.033s +1 +107\.5 +107\.5 +band' <<<"$out" \
        || { echo "blocky range or classification is wrong: $out"; return 1; }

    # And the smooth transient does not.
    out=$(python3 "$detector" "${flags[@]}" --row-spatial "$d/smooth.mkv" 2>&1) \
        || { echo "detector failed on the smooth fixture: $out"; return 1; }
    grep -qF 'No dropout events detected' <<<"$out" \
        || { echo "the spatial gate passed a smooth motion transient: $out"; return 1; }

    # The measured margins, from the tool's own diagnostic table. Asserting
    # these keeps the fixtures honest: if a future encoder change moved the
    # blocky spike down to 1.6x, the case above would still pass while proving
    # almost nothing.
    # The event table does not print the band, so the hot band each fixture
    # lands in -- the "same band" the comparison depends on -- is read from the
    # diagnostic table instead, along with the edge-energy ratios.
    local dump blocky_jump smooth_jump blocky_band smooth_band
    dump=$(python3 "$detector" "${flags[@]}" --row-spatial --row-dump "$d/blocky.mkv" 2>/dev/null)
    blocky_jump=$(awk '$1 == 30 { print $NF }' <<<"$dump")
    blocky_band=$(awk '$1 == 30 { print $7 }' <<<"$dump")
    awk -v j="$blocky_jump" 'BEGIN { exit !(j >= 4.0) }' \
        || { echo "blocky edge-energy spike is only ${blocky_jump}x; the fixture no longer clears the gate with margin"; return 1; }
    dump=$(python3 "$detector" "${flags[@]}" --row-spatial --row-dump "$d/smooth.mkv" 2>/dev/null)
    smooth_jump=$(awk '$1 == 30 { print $NF }' <<<"$dump")
    smooth_band=$(awk '$1 == 30 { print $7 }' <<<"$dump")
    awk -v j="$smooth_jump" 'BEGIN { exit !(j <= 1.1) }' \
        || { echo "smooth transient shows a ${smooth_jump}x edge-energy spike; it is no longer a negative control"; return 1; }
    # Rows 30-59 of a 120-line frame in 4 bands is band 1 for both fixtures.
    [[ $blocky_band == b1 && $smooth_band == b1 ]] \
        || { echo "the fixtures no longer share a hot band: blocky=$blocky_band smooth=$smooth_band"; return 1; }

    python3 - "$detector" "$blocky_jump" "$smooth_jump" <<'PY' \
        || { echo "the spatial gate's shipped defaults or controls are ineffective"; return 1; }
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("detect_dropouts", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
blocky_jump, smooth_jump = float(sys.argv[2]), float(sys.argv[3])

# Read the shipped defaults; a duplicated numeric copy here would keep passing
# after the real default moved, which is the failure this whole file is written
# to avoid.
SPATIAL_JUMP = mod.ROW_SPATIAL_JUMP_DEFAULT
BASELINE_WIN = mod.ROW_BASELINE_WIN_DEFAULT

# The shipped default has to sit strictly between the two fixtures, or one of
# the encoded cases above is vacuous rather than passing on merit.
assert smooth_jump < SPATIAL_JUMP < blocky_jump, (
    f"spatial-jump default {SPATIAL_JUMP} no longer separates the smooth "
    f"control ({smooth_jump}x) from the blocky defect ({blocky_jump}x)")
assert mod.ROW_SPATIAL_DEFAULT is False, "the spatial pass is no longer opt-in"

# The gate compares against a trailing median, so the window must be long
# enough for one spike not to dominate its own baseline. The encoded fixtures
# put the defect at frame 30, so the window must also fit before it.
assert BASELINE_WIN >= 3, f"baseline window {BASELINE_WIN} is too short for a median to mean anything"
# The encoded fixtures put the defect at frame 30, so a window of 30 uses
# frames 0-29 and fits exactly. Wider than that and the baseline would be
# clamped rather than full, which is a weaker control than the fixtures assume.
assert BASELINE_WIN <= 30, f"baseline window {BASELINE_WIN} no longer fits before the defect frame in the fixtures above"

DEFAULTS = dict(ratio=mod.ROW_RATIO_DEFAULT, floor=mod.ROW_FLOOR_DEFAULT,
                min_frames=mod.ROW_MIN_FRAMES_DEFAULT, jump=mod.ROW_JUMP_DEFAULT,
                baseline_win=BASELINE_WIN, return_frac=mod.ROW_RETURN_FRAC_DEFAULT)

def detect(bands, spatial=None, spatial_jump=SPATIAL_JUMP):
    return mod.detect_row_band_events(bands, bands_spatial=spatial,
                                      spatial_jump=spatial_jump, **DEFAULTS)

def series(value, frames=40, bands=4):
    return [[value] * frames for _ in range(bands)]

# One band, one frame, well past every temporal gate.
ydif = series(0.0)
ydif[1][20] = 100.0

# Steady edge energy: the temporal gates fire, the spatial gate does not.
flat_edges = series(20.0)
assert detect(ydif) and not detect(ydif, flat_edges), (
    "the spatial gate does not reject a frame whose edge energy is unchanged")

# The same frame with an edge-energy spike passes.
spiking = series(20.0)
spiking[1][20] = 20.0 * SPATIAL_JUMP * 1.5
events = detect(ydif, spiking)
assert len(events) == 1 and events[0]["start_frame"] == 20 and events[0]["hot_band"] == 1, (
    f"an edge-energy spike in the hot band was not reported: {events}")

# Both sides of the gate around the shipped default, so neither direction can
# quietly stop mattering.
just_under = series(20.0)
just_under[1][20] = 20.0 * SPATIAL_JUMP * 0.95
assert not detect(ydif, just_under), "a spike just under the default was accepted"
just_over = series(20.0)
just_over[1][20] = 20.0 * SPATIAL_JUMP * 1.05
assert detect(ydif, just_over), "a spike just over the default was rejected"

# The spike must be in the HOT band. Edge energy rising in a different band is
# not confirmation, and accepting it would defeat the localisation the whole
# row-band detector exists for.
wrong_band = series(20.0)
wrong_band[2][20] = 20.0 * SPATIAL_JUMP * 1.5
assert not detect(ydif, wrong_band), (
    "an edge-energy spike in a band other than the hot one was accepted")

# spatial_jump = 0 disables the gate, which is what the CLI default relies on.
assert detect(ydif, flat_edges, spatial_jump=0.0), (
    "a zero spatial jump did not disable the gate")
PY
}

# ------------------------------------------------------- DVD authoring
# The first real coverage of dvd_authoring/. Nothing here is stubbed: dvdauthor
# and genisoimage run for real against a synthetic capture, and the resulting
# ISO is opened and inspected. Authoring is the step whose output nobody can
# check by eye -- a structurally wrong ISO plays on the machine that made it and
# fails in a set-top player years later -- so the assertions are about the
# artifact's structure and streams, not about the run's exit status.
t_dvd_authoring_iso() {
    local d; d=$(workdir dvd_authoring interlaced_long.mpg)
    local tool="$ROOT/dvd_authoring/encode_dvd_iso.sh"
    mv -- "$d/interlaced_long.mpg" "$d/source.mpg"
    local before; before=$(sha256sum <"$d/source.mpg")
    printf '# chapters\n00:00:02  Middle\n' >"$d/chapters.txt"

    # --yes is what lets this run unattended; --force covers only overwriting.
    # stdin is closed deliberately: if the confirmation prompt were still
    # reached the read would fail rather than silently consume something.
    local out rc
    out=$(cd "$d" && timeout 600 "$tool" source.mpg \
        --chapter-file chapters.txt --force --yes </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "authoring failed: $out"; return 1; }
    grep -q 'Do you wish to begin encoding' <<<"$out" \
        && { echo "--yes did not suppress the confirmation prompt"; return 1; }

    # One ISO, named for the source stem with the run's timestamp.
    local isos; mapfile -t isos < <(find "$d" -maxdepth 1 -name 'source_*.iso')
    (( ${#isos[@]} == 1 )) \
        || { echo "expected exactly one ISO, found ${#isos[@]}"; return 1; }
    local iso="${isos[0]}"

    # Volume label: the stem, uppercased, as the README documents.
    isoinfo -i "$iso" -d 2>/dev/null | grep -q '^Volume id: SOURCE$' \
        || { echo "wrong volume id: $(isoinfo -i "$iso" -d 2>/dev/null | grep -i '^Volume id')"; return 1; }

    # A DVD-Video structure, not merely a readable ISO. The .BUP copies matter:
    # a player falls back to them when an IFO is unreadable, and an ISO without
    # them looks fine until exactly that happens.
    local listing; listing=$(isoinfo -i "$iso" -l 2>/dev/null)
    local required
    for required in VIDEO_TS.IFO VIDEO_TS.BUP VTS_01_0.IFO VTS_01_0.BUP VTS_01_1.VOB; do
        grep -q "$required" <<<"$listing" \
            || { echo "the ISO has no $required"; return 1; }
    done

    # The authored title: one title, both chapters, full duration.
    local titles; titles=$(lsdvd -c "$iso" 2>/dev/null)
    grep -q 'Chapters: 02' <<<"$titles" \
        || { echo "the authored title does not carry two chapters: $titles"; return 1; }
    [[ $(grep -c '^Title: ' <<<"$titles") -eq 1 ]] \
        || { echo "expected exactly one authored title: $titles"; return 1; }
    # Compared numerically rather than by pattern: a regex loose enough to allow
    # cell rounding also allows a title a fifth shorter than the recording.
    local title_seconds
    title_seconds=$(sed -n 's/^Title: 01, Length: 00:00:\([0-9.]*\).*/\1/p' <<<"$titles")
    awk -v t="$title_seconds" 'BEGIN { exit !(t > 4.8 && t < 5.3) }' \
        || { echo "the authored title runs ${title_seconds}s, expected about 5s"; return 1; }
    # DVD chapters land on cell boundaries, so the second mark lands near the
    # requested 2 s rather than exactly on it. Half a second is generous enough
    # for that quantisation and far too tight for a mark that was ignored.
    local first_chapter
    first_chapter=$(sed -n 's/.*Chapter: 01, Length: 00:00:\([0-9.]*\).*/\1/p' <<<"$titles")
    awk -v c="$first_chapter" 'BEGIN { exit !(c > 1.5 && c < 2.5) }' \
        || { echo "chapter 2 starts at ${first_chapter}s, expected near 2s"; return 1; }

    # The streams inside, extracted from the ISO rather than from any working
    # file the run may have left behind.
    isoinfo -i "$iso" -x '/VIDEO_TS/VTS_01_1.VOB;1' >"$d/vts.vob" 2>/dev/null
    [[ -s $d/vts.vob ]] || { echo "could not extract the VOB from the ISO"; return 1; }
    # One line per stream, its values joined by commas; CSV output would end
    # a stream that has side data with an empty field.
    local streams; streams=$(ffprobe -v error \
        -show_entries stream=codec_name,width,height,sample_rate,channels,bit_rate \
        -of default=nk=1 "$d/vts.vob" \
        | awk '/^\[\/STREAM\]$/ { print row; row = ""; next } /^\[/ { next } { row = row == "" ? $0 : row "," $0 }')
    grep -q '^mpeg2video,720,480' <<<"$streams" \
        || { echo "video is not 720x480 MPEG-2: $streams"; return 1; }
    grep -q '^ac3,48000,2,192000$' <<<"$streams" \
        || { echo "audio is not 192 kb/s 48 kHz stereo AC-3: $streams"; return 1; }
    grep -q '^dvd_nav_packet' <<<"$streams" \
        || { echo "the VOB carries no DVD navigation packets"; return 1; }
    local vob_duration; vob_duration=$(duration "$d/vts.vob")
    awk -v v="$vob_duration" 'BEGIN { exit !(v > 4.8 && v < 5.3) }' \
        || { echo "the authored VOB runs ${vob_duration}s, expected about 5s"; return 1; }

    # Chapter titles cannot live in an IFO, so the tool prints them instead --
    # including the opening chapter it adds itself. That printout is the only
    # record the operator gets, so it is part of the contract.
    grep -q 'Chapter 1: Introduction' <<<"$out" \
        || { echo "the automatic opening chapter was not reported: $out"; return 1; }
    grep -q 'Chapter 2: Middle' <<<"$out" \
        || { echo "the supplied chapter title was not reported: $out"; return 1; }

    # Working files are removed, and the capture is untouched.
    [[ -z $(find "$d" -maxdepth 1 -name 'source_dvd_*' -print -quit) ]] \
        || { echo "an intermediate VOB or authoring directory survived"; return 1; }
    [[ $(sha256sum <"$d/source.mpg") == "$before" ]] \
        || { echo "the capture was modified"; return 1; }
}

# Checkpoint 2 of the DVD-authoring work: re-authoring chapter positions into an
# existing ISO. The tool's central promise is that it does not re-encode, so the
# test proves that directly -- the video and audio payloads either survive the
# round trip byte for byte or they do not.
#
# reauthor_dvd_iso.sh reads its input with "sudo mount -o loop,ro", a privileged
# boundary the suite must never actually cross. sudo is stubbed on PATH: the
# stub extracts the ISO into the directory the tool asked for, which is what a
# read-only loop mount would have presented, and records every invocation so the
# mount options themselves can be asserted. mountpoint is stubbed alongside it so
# the tool's cleanup takes its unmount path rather than skipping it.
t_dvd_reauthor_iso() {
    local d; d=$(workdir dvd_reauthor interlaced_long.mpg)
    local encoder="$ROOT/dvd_authoring/encode_dvd_iso.sh"
    local tool="$ROOT/dvd_authoring/reauthor_dvd_iso.sh"
    mv -- "$d/interlaced_long.mpg" "$d/source.mpg"

    # A real authored ISO, not a hand-built fixture: this checkpoint has to
    # consume what the previous one produces.
    printf '00:00:02  Middle\n' >"$d/authored.txt"
    local out rc
    out=$(cd "$d" && timeout 600 "$encoder" source.mpg \
        --chapter-file authored.txt --force --yes </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "could not author the input ISO: $out"; return 1; }
    local isos; mapfile -t isos < <(find "$d" -maxdepth 1 -name 'source_*.iso')
    (( ${#isos[@]} == 1 )) || { echo "expected one authored ISO"; return 1; }
    local iso="${isos[0]}"
    mv -- "$iso" "$d/input.iso"; iso="$d/input.iso"

    mkdir -p "$d/bin"
    cat >"$d/bin/sudo" <<'STUB'
#!/usr/bin/env bash
# Stands in for the privileged loop mount. One append per invocation so the
# recorded command line can be asserted, then the ISO's contents are presented
# at the requested directory exactly as a read-only mount would have.
printf '%s\n' "$*" >>"$SUDO_STUB_LOG"
if [[ $1 == mount ]]; then
    iso=""; dir=""
    for argument in "$@"; do
        case "$argument" in *.iso) iso="$argument" ;; esac
        dir="$argument"
    done
    [[ -n $iso && -d $dir ]] || exit 1
    bsdtar -xf "$iso" -C "$dir" || exit 1
fi
exit 0
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/mountpoint"
    chmod +x "$d/bin"/*
    local log="$d/sudo.log"

    # Three chapters where the source had two, at positions of our choosing.
    printf '00:00:01  One\n00:00:03  Two\n' >"$d/chapters.txt"
    local iso_before; iso_before=$(sha256sum <"$iso")
    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "re-authoring failed: $out"; return 1; }

    # The privileged boundary: read-only, and released again afterwards.
    local mount_line umount_line mounted_dir
    mount_line=$(grep '^mount ' "$log")
    umount_line=$(grep '^umount ' "$log")
    [[ $mount_line == "mount -o loop,ro input.iso "* ]] \
        || { echo "the ISO was not mounted read-only: $(cat "$log")"; return 1; }
    mounted_dir=${mount_line##* }
    [[ $umount_line == "umount $mounted_dir" ]] \
        || { echo "the mounted directory was not released: $(cat "$log")"; return 1; }

    local output="$d/input_reauthored.iso"
    [[ -f $output ]] || { echo "no re-authored ISO at the default name"; return 1; }
    [[ $(sha256sum <"$iso") == "$iso_before" ]] \
        || { echo "the source ISO was modified"; return 1; }

    # The chapters changed, and landed where they were asked to.
    local titles; titles=$(lsdvd -c "$output" 2>/dev/null)
    grep -q 'Chapters: 03' <<<"$titles" \
        || { echo "expected three chapters after re-authoring: $titles"; return 1; }
    local first second third_start
    first=$(sed -n 's/.*Chapter: 01, Length: 00:00:\([0-9.]*\).*/\1/p' <<<"$titles")
    second=$(sed -n 's/.*Chapter: 02, Length: 00:00:\([0-9.]*\).*/\1/p' <<<"$titles")
    third_start=$(awk -v a="$first" -v b="$second" 'BEGIN { printf "%.6f", a + b }')
    awk -v a="$first" -v b="$third_start" \
        'BEGIN { exit !(a > 0.5 && a < 1.5 && b > 2.5 && b < 3.5) }' \
        || { echo "chapter boundaries landed at ${first}s and ${third_start}s, expected near 1s and 3s"; return 1; }
    grep -q '^Disc Title: INPUT$' <<<"$titles" \
        || { echo "the volume label is not the source stem: $titles"; return 1; }

    # The promise: no re-encode. Payloads are compared, not durations.
    isoinfo -i "$iso" -x '/VIDEO_TS/VTS_01_1.VOB;1' >"$d/before.vob" 2>/dev/null
    isoinfo -i "$output" -x '/VIDEO_TS/VTS_01_1.VOB;1' >"$d/after.vob" 2>/dev/null
    [[ -s $d/before.vob && -s $d/after.vob ]] \
        || { echo "could not extract a VOB from one of the ISOs"; return 1; }
    local v_before v_after a_before a_after
    v_before=$(ffmpeg -v error -i "$d/before.vob" -map 0:v -c copy -f md5 - 2>/dev/null)
    v_after=$(ffmpeg -v error -i "$d/after.vob" -map 0:v -c copy -f md5 - 2>/dev/null)
    a_before=$(ffmpeg -v error -i "$d/before.vob" -map 0:a:0 -c copy -f md5 - 2>/dev/null)
    a_after=$(ffmpeg -v error -i "$d/after.vob" -map 0:a:0 -c copy -f md5 - 2>/dev/null)
    [[ -n $v_before && $v_before == "$v_after" ]] \
        || { echo "video was re-encoded: $v_before -> $v_after"; return 1; }
    [[ -n $a_before && $a_before == "$a_after" ]] \
        || { echo "audio was re-encoded: $a_before -> $a_after"; return 1; }

    # --yes does not imply --force: an existing output is still protected, and
    # a refused run leaves it exactly as it was.
    local output_before; output_before=$(sha256sum <"$output")
    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an existing output was overwritten without --force"; return 1; }
    grep -q 'Use --force to replace it' <<<"$out" \
        || { echo "--yes did not refuse the existing output clearly: $out"; return 1; }
    grep -q 'overwrite? ' <<<"$out" \
        && { echo "--yes still reached the overwrite prompt: $out"; return 1; }
    [[ $(sha256sum <"$output") == "$output_before" ]] \
        || { echo "a refused run changed the existing output"; return 1; }

    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --yes --force </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "--force did not permit replacement: $out"; return 1; }

    # An explicit --output path is honoured, and nothing is left behind.
    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --output named.iso --yes </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "--output was refused: $out"; return 1; }
    [[ -f $d/named.iso ]] || { echo "--output did not produce the named ISO"; return 1; }
    [[ $(stat -c '%a' "$d/named.iso") == 644 ]] \
        || { echo "the re-authored ISO has mode $(stat -c '%a' "$d/named.iso"), expected 644"; return 1; }

    # A failed staged image write leaves neither a final-looking ISO nor its
    # hidden temporary behind. The stub writes first so this proves cleanup,
    # rather than merely proving that genisoimage was reached.
    cat >"$d/bin/genisoimage" <<'STUB'
#!/usr/bin/env bash
for argument in "$@"; do
    [[ -n ${take:-} ]] && { head -c 1024 /dev/zero >"$argument"; break; }
    [[ $argument == -o ]] && take=1
done
exit 1
STUB
    chmod +x "$d/bin/genisoimage"
    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --output failed.iso --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed re-author image write was reported as success"; return 1; }
    [[ ! -e $d/failed.iso ]] || { echo "a partial re-authored ISO was published"; return 1; }
    [[ -z $(find "$d" -maxdepth 1 -name '.reauthor_dvd_iso_*' -print -quit) ]] \
        || { echo "the unfinished re-authored ISO was left behind"; return 1; }
    rm -f "$d/bin/genisoimage"

    # --force cannot turn a directory into an ISO destination. Refusal happens
    # before mounting, so neither privileged operation nor authoring is begun.
    mkdir "$d/not-an-iso"
    : >"$log"
    out=$(cd "$d" && SUDO_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 600 \
        "$tool" input.iso --chapter-file chapters.txt --output not-an-iso \
        --yes --force </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a directory was accepted as the re-authored ISO"; return 1; }
    grep -q 'not a regular file' <<<"$out" \
        || { echo "the non-regular output refusal was unclear: $out"; return 1; }
    [[ ! -s $log ]] || { echo "a non-regular output was refused only after mounting: $(cat "$log")"; return 1; }
    rmdir "$d/not-an-iso"

    # Nothing but the stub directory should remain beside the ISOs. -mindepth 1
    # matters: the test's own working directory is named dvd_reauthor, and
    # without it find matches that and reports a leftover that never existed.
    local strays
    strays=$(find "$d" -mindepth 1 -maxdepth 1 -type d ! -name bin)
    [[ -z $strays ]] || { echo "a working directory survived: $strays"; return 1; }
}

# Checkpoint 3: the optical boundary. Nothing here may address a real drive, so
# the writer and the device queries are stubbed on PATH and the test asserts the
# complete invocation instead. That invocation IS the contract: growisofs's
# flags decide whether the disc plays in a set-top player, and they are not
# something a later test can recover from.
t_dvd_burn_invocation() {
    local d; d=$(workdir dvd_burn)
    local tool="$ROOT/dvd_authoring/burn_dvd.sh"
    mkdir -p "$d/bin"
    local log="$d/burn.log"
    cat >"$d/bin/growisofs" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$BURN_STUB_LOG"
exit 0
STUB
    cat >"$d/bin/udevadm" <<'STUB'
#!/usr/bin/env bash
# Poisoned: with --device given, discovery must never run. If it does, this
# lands in the log and the invocation assertions below fail -- which is how the
# test proves it does not depend on a /dev/sr* node existing.
printf 'udevadm %s\n' "$*" >>"$BURN_STUB_LOG"
exit 1
STUB
    chmod +x "$d/bin"/*
    head -c 4096 /dev/zero >"$d/disc.iso"
    # A harmless stand-in for the drive. --device is what makes this test
    # portable: stubbing udevadm can only classify a /dev/sr* node that already
    # exists, so discovery would still fail on a host with no optical drive --
    # which is every CI machine.
    : >"$d/fake_drive"

    local out rc
    out=$(cd "$d" && BURN_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device fake_drive disc.iso <<<"" 2>&1); rc=$?
    (( rc == 0 )) || { echo "burn failed: $out"; return 1; }

    grep -q '^udevadm ' "$log" \
        && { echo "device discovery ran despite --device: $(cat "$log")"; return 1; }
    [[ $(wc -l <"$log") -eq 1 ]] \
        || { echo "expected exactly one writer invocation: $(cat "$log")"; return 1; }
    local invocation; invocation=$(cat "$log")
    # -dvd-compat closes the disc so set-top players accept it; the speed and
    # the notray flag are equally deliberate. Assert the whole line, not that
    # growisofs merely ran.
    [[ $invocation == "-dvd-compat -speed=4 -use-the-force-luke=notray -Z fake_drive=disc.iso" ]] \
        || { echo "unexpected writer invocation: $invocation"; return 1; }

    # A missing ISO must be refused before the drive is touched at all.
    : >"$log"
    out=$(cd "$d" && BURN_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device fake_drive absent.iso <<<"" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a missing ISO was accepted"; return 1; }
    [[ ! -s $log ]] \
        || { echo "the writer ran for a missing ISO: $(cat "$log")"; return 1; }

    # A named device that does not exist is refused before the writer runs.
    out=$(cd "$d" && BURN_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device absent_drive disc.iso <<<"" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a missing device was accepted"; return 1; }
    grep -q 'No such device' <<<"$out" \
        || { echo "the missing-device refusal did not explain itself: $out"; return 1; }
    [[ ! -s $log ]] \
        || { echo "the writer ran for a missing device: $(cat "$log")"; return 1; }

    out=$(cd "$d" && BURN_STUB_LOG="$log" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device= disc.iso 2>&1); rc=$?
    (( rc == 2 )) || { echo "an empty --device was not a usage error: $out"; return 1; }
    grep -q -- '--device requires a path' <<<"$out" \
        || { echo "the empty-device refusal was unclear: $out"; return 1; }
    [[ ! -s $log ]] \
        || { echo "an empty --device reached discovery or the writer: $(cat "$log")"; return 1; }
}

# Verification reads the disc back and compares it with the ISO. The subtle part
# is how much it reads: a burned DVD is padded well beyond the image, so
# comparing the whole device could never match. The tool reads exactly the
# ISO's own extent, and that is what these stubs make visible.
t_dvd_verify_comparison() {
    local d; d=$(workdir dvd_verify)
    local tool="$ROOT/dvd_authoring/verify_dvd.sh"
    mkdir -p "$d/bin"
    local log="$d/verify.log"

    # A deterministic 200 KiB "image", and a "disc" holding it followed by
    # padding. Zeros make the later one-byte corruption unconditionally
    # different; random input would be flaky when the chosen byte was already
    # the replacement value.
    head -c 204800 /dev/zero >"$d/disc.iso"
    cat "$d/disc.iso" >"$d/fake_disc"
    head -c 65536 /dev/zero >>"$d/fake_disc"

    # isosize answers twice: a readiness probe, and the sector count the tool
    # uses to bound its read.
    cat >"$d/bin/isosize" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == -d ]]; then
    printf '%s\n' "$FAKE_SECTORS"
fi
exit 0
STUB
    cat >"$d/bin/eject" <<'STUB'
#!/usr/bin/env bash
printf 'eject %s\n' "$*" >>"$VERIFY_STUB_LOG"
exit 0
STUB
    # Stands in for reading the optical device: records the request, then serves
    # exactly the bytes asked for from the fake disc.
    cat >"$d/bin/dd" <<'STUB'
#!/usr/bin/env bash
printf 'dd %s\n' "$*" >>"$VERIFY_STUB_LOG"
bs=0; count=0
for argument in "$@"; do
    case "$argument" in
        bs=*) bs=${argument#bs=} ;;
        count=*) count=${argument#count=} ;;
    esac
done
head -c "$(( bs * count ))" "$FAKE_DISC"
STUB
    cat >"$d/bin/udevadm" <<'STUB'
#!/usr/bin/env bash
# Poisoned, as in the burn test: --device must bypass discovery entirely.
printf 'udevadm %s\n' "$*" >>"$VERIFY_STUB_LOG"
exit 1
STUB
    chmod +x "$d/bin"/*
    # See the burn test: --device is what removes the /dev/sr* dependency, and
    # with it the assumption that the host has an optical drive at all.
    : >"$d/fake_drive"

    local sectors; sectors=$(( $(stat -c%s "$d/disc.iso") / 2048 ))
    local out rc
    out=$(cd "$d" && VERIFY_STUB_LOG="$log" FAKE_DISC="$d/fake_disc" \
        FAKE_SECTORS="$sectors" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device fake_drive disc.iso <<<$'Y\n\n' 2>&1); rc=$?
    (( rc == 0 )) || { echo "verification of a matching disc failed: $out"; return 1; }
    grep -q 'Verification PASSED' <<<"$out" \
        || { echo "a matching disc was not reported as passing: $out"; return 1; }

    # The read is bounded by the image, not by the disc: reading the padding
    # too would make every verification of a real burn fail.
    local calls device
    mapfile -t calls <"$log"
    (( ${#calls[@]} == 2 )) \
        || { echo "expected one eject followed by one read: $(cat "$log")"; return 1; }
    [[ ${calls[0]} == "eject fake_drive" ]] \
        || { echo "the tray was not ejected before reading: $(cat "$log")"; return 1; }
    device=${calls[0]#eject }
    [[ ${calls[1]} == "dd if=$device bs=2048 count=$sectors status=progress" ]] \
        || { echo "the same drive was not read as exactly $sectors image sectors: $(cat "$log")"; return 1; }

    # A disc that differs must be reported, and must fail the run.
    printf 'x' | dd of="$d/fake_disc" bs=1 seek=1024 conv=notrunc status=none
    out=$(cd "$d" && VERIFY_STUB_LOG="$log" FAKE_DISC="$d/fake_disc" \
        FAKE_SECTORS="$sectors" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device fake_drive disc.iso <<<$'Y\n\n' 2>&1); rc=$?
    (( rc != 0 )) || { echo "a differing disc was reported as verified"; return 1; }
    grep -q 'Verification FAILED' <<<"$out" \
        || { echo "a differing disc did not report a failure: $out"; return 1; }

    : >"$log"
    out=$(cd "$d" && VERIFY_STUB_LOG="$log" FAKE_DISC="$d/fake_disc" \
        FAKE_SECTORS="$sectors" PATH="$d/bin:$PATH" timeout 120 \
        "$tool" --device= disc.iso 2>&1); rc=$?
    (( rc == 2 )) || { echo "an empty --device was not a usage error: $out"; return 1; }
    grep -q -- '--device requires a path' <<<"$out" \
        || { echo "the empty-device refusal was unclear: $out"; return 1; }
    [[ ! -s $log ]] \
        || { echo "an empty --device reached discovery or the disc reader: $(cat "$log")"; return 1; }
}

# Checkpoint 4: what the authoring tools leave behind when they fail, and what
# they refuse to overwrite. These are the failures that look like success -- a
# truncated .iso is indistinguishable from a finished one until a player rejects
# it, and an authoring run abandons files the size of the finished disc.
t_dvd_authoring_failure_cleanup() {
    local d; d=$(workdir dvd_failures interlaced_long.mpg)
    local encoder="$ROOT/dvd_authoring/encode_dvd_iso.sh"
    mv -- "$d/interlaced_long.mpg" "$d/source.mpg"
    local before; before=$(sha256sum <"$d/source.mpg")
    printf '00:00:02  Middle\n' >"$d/chapters.txt"
    mkdir -p "$d/bin"

    # A fixed timestamp makes the tool's output names predictable, which is what
    # lets the overwrite guard below be reached at all: in ordinary use the
    # names carry the run's own second and never collide.
    cat >"$d/bin/date" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == +%Y%m%d_%H%M%S ]]; then
    printf '20070414_120000\n'
    exit 0
fi
exec /usr/bin/date "$@"
STUB
    chmod +x "$d/bin/date"
    local stem="$d/source" iso="$d/source_20070414_120000.iso"
    local vob="$d/source_dvd_20070414_120000.vob"
    local dvd_dir="$d/source_dvd_20070414_120000"

    local out rc
    # 1. A failure while writing the image publishes nothing.
    cat >"$d/bin/genisoimage" <<'STUB'
#!/usr/bin/env bash
# Write something first, so the test distinguishes "cleaned up" from
# "never created".
for argument in "$@"; do
    [[ -n ${take:-} ]] && { head -c 1024 /dev/zero >"$argument"; break; }
    [[ $argument == -o ]] && take=1
done
exit 1
STUB
    chmod +x "$d/bin/genisoimage"
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed image write was reported as success"; return 1; }
    [[ ! -e $iso ]] || { echo "a partial ISO was published at $iso"; return 1; }
    [[ -z $(find "$d" -maxdepth 1 -name '.encode_dvd_iso_*' -print -quit) ]] \
        || { echo "the unfinished ISO was left behind"; return 1; }
    [[ ! -e $vob && ! -e $dvd_dir ]] \
        || { echo "authoring intermediates survived a failure"; return 1; }

    # 2. A failure during authoring, before any image exists, cleans up too.
    rm -f "$d/bin/genisoimage"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$d/bin/dvdauthor"
    chmod +x "$d/bin/dvdauthor"
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a failed authoring run was reported as success"; return 1; }
    [[ ! -e $iso ]] || { echo "an ISO appeared despite authoring failing"; return 1; }
    [[ ! -e $vob && ! -e $dvd_dir ]] \
        || { echo "authoring intermediates survived a dvdauthor failure"; return 1; }
    rm -f "$d/bin/dvdauthor"

    # 3. The real run now succeeds and publishes exactly one ISO.
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "authoring failed: $out"; return 1; }
    [[ -f $iso ]] || { echo "no ISO at the expected fixed-timestamp name"; return 1; }
    [[ ! -e $vob && ! -e $dvd_dir ]] \
        || { echo "intermediates survived a successful run"; return 1; }
    # Staging through mktemp would publish at 0600 -- readable only by the
    # person who ran it, which for a disc image is a defect the conformance
    # suite also checks for statically.
    [[ $(stat -c '%a' "$iso") == 644 ]] \
        || { echo "the published ISO has mode $(stat -c '%a' "$iso"), expected 644"; return 1; }

    # 4. With the names now taken, a second run is refused and changes nothing.
    local iso_before; iso_before=$(sha256sum <"$iso")
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "an existing output was overwritten without --force"; return 1; }
    grep -q 'Output already exists' <<<"$out" \
        || { echo "the refusal did not explain itself: $out"; return 1; }
    [[ $(sha256sum <"$iso") == "$iso_before" ]] \
        || { echo "a refused run changed the existing ISO"; return 1; }

    # 5. --force replaces it, and the capture is untouched throughout.
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes --force </dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "--force did not permit replacement: $out"; return 1; }
    [[ -f $iso ]] || { echo "--force left no ISO"; return 1; }
    [[ $(sha256sum <"$d/source.mpg") == "$before" ]] \
        || { echo "the capture was modified"; return 1; }

    # Even --force may replace only a regular ISO, never a directory at the
    # intended final pathname. This must fail before another encode begins.
    rm -f -- "$iso"
    mkdir -- "$iso"
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 600 "$encoder" source.mpg \
        --chapter-file chapters.txt --yes --force </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a directory was accepted as the ISO output"; return 1; }
    grep -q 'not a regular file' <<<"$out" \
        || { echo "the non-regular ISO refusal was unclear: $out"; return 1; }
    [[ -d $iso ]] || { echo "the non-regular ISO destination was changed"; return 1; }
}

t_timestamp_reset_detect_and_repair() {
    local d; d=$(workdir ts_reset interlaced_long.mpg interlaced.mpg ntsc.dv)
    local annotate="$ROOT/dv/dv_annotate.sh"
    local repair="$ROOT/dvd_preservation/dvd_repair_timestamps.sh"
    mkdir -p "$d/cmp" "$d/bin"
    # dv_annotate reaches an interactive alignment stage once the file passes
    # its timestamp gate; the viewers are stubbed so the run is about the gate.
    local stub
    # Stub every GUI launcher, not only the viewers. A real xdg-open can start
    # a browser descendant that inherits run_test's captured stdout pipe; the
    # command substitution then waits forever even after dv_annotate exits.
    for stub in mpv vlc zenity xdg-open; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/$stub"
    done
    chmod +x "$d/bin"/*

    # Byte-concatenating two program streams reproduces a title-boundary reset:
    # the join restarts PTS, so the container advertises only the first part's
    # duration while carrying every packet of both.
    cat "$d/interlaced_long.mpg" "$d/interlaced.mpg" >"$d/reset.mpg"
    local packets reported
    packets=$(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$d/reset.mpg")
    reported=$(duration "$d/reset.mpg")
    [[ $packets -eq 180 ]] \
        || { echo "fixture holds $packets video packets, expected 180"; return 1; }
    awk -v r="$reported" 'BEGIN { exit !(r < 2) }' \
        || { echo "fixture reports ${reported}s; a reset must under-report its content"; return 1; }

    # 1. The detector refuses, names the offending pair, and names the repair.
    local out rc
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 120 setsid "$annotate" \
        --compare-dir "$d/cmp" reset.mpg ntsc.dv </dev/null 2>&1); rc=$?
    (( rc != 0 )) || { echo "a reference with a timestamp reset was accepted"; return 1; }
    grep -q 'backward timestamp reset' <<<"$out" \
        || { echo "the refusal did not name the condition: $out"; return 1; }
    grep -q '5\.505000 -> 0\.533367' <<<"$out" \
        || { echo "the refusal did not report the actual reset: $out"; return 1; }
    grep -q 'dvd_repair_timestamps\.sh' <<<"$out" \
        || { echo "the refusal did not name the repair tool: $out"; return 1; }

    # A clean MPG must pass the same gate, or the check proves nothing. Absence
    # of the refusal is not enough on its own: a run that failed earlier, or
    # refused for some other reason, would satisfy it. Require the same
    # downstream stage marker the repaired file has to reach.
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 120 setsid "$annotate" \
        --compare-dir "$d/cmp" interlaced_long.mpg ntsc.dv </dev/null 2>&1)
    grep -q 'backward timestamp reset' <<<"$out" \
        && { echo "a clean reference was rejected as reset"; return 1; }
    grep -q 'Timeline difference' <<<"$out" \
        || { echo "a clean reference did not reach alignment: $out"; return 1; }
    # The frame distance uses the right input's rate, here raw DV, whose rate is
    # its r_frame_rate: FFmpeg reports a raw DV stream's avg_frame_rate as 60000.
    grep -qF 'frames at 29.970029970fps)' <<<"$out" \
        || { echo "the frame distance did not use the DV's 29.97 fps: $(grep -F 'frames at' <<<"$out")"; return 1; }

    # 2. The repair is lossless, and preserves the archival file's mode and
    # DVD-derived modification time.
    local before; before=$(vhash "$d/reset.mpg")
    chmod 640 "$d/reset.mpg"
    touch -d '2007-04-14 12:00:00' "$d/reset.mpg"
    local mode_before mtime_before
    mode_before=$(stat -c '%a' "$d/reset.mpg"); mtime_before=$(stat -c '%Y' "$d/reset.mpg")

    out=$(timeout 300 "$repair" "$d/reset.mpg" 2>&1); rc=$?
    (( rc == 0 )) || { echo "repair failed: $out"; return 1; }

    [[ $(vhash "$d/reset.mpg") == "$before" ]] \
        || { echo "video packets changed: the repair re-encoded"; return 1; }
    [[ $(stat -c '%a' "$d/reset.mpg") == "$mode_before" ]] \
        || { echo "the repair did not preserve the file mode"; return 1; }
    [[ $(stat -c '%Y' "$d/reset.mpg") == "$mtime_before" ]] \
        || { echo "the repair did not preserve the modification time"; return 1; }

    # Every packet is still there, no reset-scale backward jump remains, and the
    # container now reports the whole recording instead of its first part. This
    # is deliberately not a strict-monotonicity check: it uses dv_annotate.sh's
    # own one-second threshold, because small PTS reversals are normal with
    # reordered MPEG frames and are not what either tool is about.
    [[ $(ffprobe -v error -select_streams v:0 -count_packets \
            -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$d/reset.mpg") -eq 180 ]] \
        || { echo "the repair lost or added packets"; return 1; }
    ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of default=nw=1:nk=1 \
        "$d/reset.mpg" | awk '
            $1 != "N/A" { current = $1 + 0
                if (seen && current < previous - 1) { backward = 1 }
                previous = current; seen = 1 }
            END { exit backward ? 1 : 0 }' \
        || { echo "the repaired file still contains a reset-scale backward jump"; return 1; }
    local after; after=$(duration "$d/reset.mpg")
    awk -v a="$after" 'BEGIN { exit !(a > 5.9) }' \
        || { echo "the repaired file reports ${after}s, expected the full recording"; return 1; }

    # 3. The two tools agree: what the repair produced, the detector accepts.
    out=$(cd "$d" && PATH="$d/bin:$PATH" timeout 120 setsid "$annotate" \
        --compare-dir "$d/cmp" reset.mpg ntsc.dv </dev/null 2>&1)
    grep -q 'backward timestamp reset' <<<"$out" \
        && { echo "the repaired file is still refused: $out"; return 1; }
    grep -q 'Timeline difference' <<<"$out" \
        || { echo "the repaired file did not reach alignment: $out"; return 1; }
}

t_dvd_repair_timestamps() {
    local d; d=$(workdir dvd_repair_ts)
    local tool="$ROOT/dvd_preservation/dvd_repair_timestamps.sh"
    local failures=() out rc
    cp -- "$FIXTURES/interlaced.mpg" "$d/disc.mpg"
    chmod 0640 "$d/disc.mpg"
    touch -d '2001-02-03 04:05:06' "$d/disc.mpg"
    local before_v before_a before_vhash before_mtime
    before_mtime=$(stat -c '%Y' "$d/disc.mpg")
    before_v=$(vcodec "$d/disc.mpg"); before_a=$(astream "$d/disc.mpg")
    # The video packets themselves, not just the codec name: re-encoding to the
    # same codec leaves every codec string identical while changing every byte.
    before_vhash=$(vhash "$d/disc.mpg")

    # --- the successful repair ----------------------------------------------
    out=$("$tool" "$d/disc.mpg" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || failures+=("a successful repair exited $rc: $(tail -2 <<<"$out")")
    grep -qF 'passed validation' <<<"$out" || failures+=("the repair did not report validation")
    [[ -f $d/disc.mpg ]] || failures+=("the repaired file is not at the input path")

    # A stream copy, not a transcode: the codecs must be untouched.
    [[ $(vcodec "$d/disc.mpg") == "$before_v" ]] \
        || failures+=("the video codec changed; this is meant to be a stream copy")
    [[ $(astream "$d/disc.mpg") == "$before_a" ]] \
        || failures+=("the audio stream changed; this is meant to be a stream copy")
    [[ $(vhash "$d/disc.mpg") == "$before_vhash" ]] \
        || failures+=("the video packets were rewritten; the repair re-encoded rather than remuxed")
    # The point of the repair: a duration that can be read at all.
    local dur; dur=$(duration "$d/disc.mpg")
    [[ -n $dur ]] && (( $(echo "$dur > 0" | bc -l) )) \
        || failures+=("the repaired file still has no usable duration")

    # Provenance: mode and capture time belong to the original, not to the
    # moment the repair happened to run.
    [[ $(stat -c '%a' "$d/disc.mpg") == 640 ]] \
        || failures+=("the repair changed the file's mode to $(stat -c '%a' "$d/disc.mpg")")
    [[ $(stat -c '%Y' "$d/disc.mpg") == "$before_mtime" ]] \
        || failures+=("the repair did not preserve the original mtime")
    [[ -z $(find "$d" -name '.dvd_repair_timestamps_*' -print -quit) ]] \
        || failures+=("a successful repair left its temporary file behind")

    # --- a repair that does not validate must change nothing -----------------
    # The tool overwrites its input with no backup, so this is the property
    # that decides whether a failed run costs the only copy. The stub produces
    # an output ffprobe reports a nonsense duration for, which is exactly what
    # the validation exists to catch.
    cp -- "$FIXTURES/interlaced.mpg" "$d/guarded.mpg"
    chmod 0600 "$d/guarded.mpg"
    local guarded_sum; guarded_sum=$(sha256sum <"$d/guarded.mpg")
    mkdir -p "$d/bin"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
# Write a token file instead of the remux: valid enough to exist, far too
# short for its packet count, so validation must reject it.
out=${!#}
case $out in
  *.mpg) head -c 2000 /dev/urandom >"$out"; exit 0 ;;
esac
exec "$REAL" "$@"
STUB
    } >"$d/bin/ffmpeg"
    chmod +x "$d/bin/ffmpeg"
    out=$(PATH="$d/bin:$PATH" "$tool" "$d/guarded.mpg" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a repair that failed validation reported success")
    [[ $(sha256sum <"$d/guarded.mpg") == "$guarded_sum" ]] \
        || failures+=("a failed repair replaced the original anyway")
    [[ $(stat -c '%a' "$d/guarded.mpg") == 600 ]] \
        || failures+=("a failed repair changed the original's mode")
    [[ -z $(find "$d" -name '.dvd_repair_timestamps_*' -print -quit) ]] \
        || failures+=("a failed repair left its temporary file behind")

    # --- refusals ------------------------------------------------------------
    out=$("$tool" "$d/no-such-file.mpg" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a missing input was accepted")
    grep -qF 'not found' <<<"$out" || failures+=("the missing-input refusal did not say why")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- daily DV: layout agreement
# A day is concatenated as one timeline, so its embedded DV streams must
# genuinely agree on layout. Wrapper metadata is outside that contract.
#
# A real day failed on exactly that: nine files reported channel_layout=stereo
# and one reported it unset, all of them 2-channel pcm_s16le at 48000. The
# undeclared one sorted first, so it became the reference and the other nine
# were reported as the deviants.
t_daily_dv_layout_agreement() {
    local d; d=$(workdir daily_dv_layout)
    local tool="$ROOT/video_processing/create_daily_dv_distribution.sh"
    local failures=() out rc

    build_clip() {   # build_clip PATH RATE [ntsc|pal]
        # Keep the construction intermediate outside the day. Its .dv suffix
        # would otherwise make it a third source now that raw DV is supported.
        local raw standard=${3:-ntsc} video_source pixel_format
        raw=$(mktemp "$d/embedded.XXXXXX.dv") || return
        if [[ $standard == pal ]]; then
            video_source='testsrc=size=720x576:rate=25'
            pixel_format=yuv420p
        else
            video_source='testsrc=size=720x480:rate=30000/1001'
            pixel_format=yuv411p
        fi
        ffmpeg -v error -y -f lavfi -i "$video_source" \
            -f lavfi -i "sine=frequency=440:sample_rate=$2" -t 1 \
            -c:v dvvideo -pix_fmt "$pixel_format" -aspect 4:3 \
            -c:a pcm_s16le -ar "$2" -ac 2 -f dv "$raw" 2>/dev/null || return
        ffmpeg -v error -y -f dv -i "$raw" -c copy "$1" 2>/dev/null
        local status=$?
        rm -f -- "$raw"
        return "$status"
    }

    # --- an undeclared layout is not a layout difference --------------------
    # Two byte-identical clips, with ffprobe stubbed to report the layout as
    # "unknown" for the first one only. Whether a given container records a
    # channel layout is an ffmpeg-version and muxer detail -- a raw .dv reports
    # stereo where the same content in AVI reports unknown -- so building the
    # difference for real would make this test about ffmpeg rather than about
    # the tool. Everything else the tool reads stays genuine.
    #
    # The undeclared file sorts first, so it becomes the reference: the
    # arrangement that made the real report blame the nine correct files.
    local day="$d/20200102_Undeclared"
    mkdir -p "$day" "$d/bin"
    build_clip "$day/dv.20200102-100000.avi" 48000 \
        || { echo "could not build the DV clip"; return 1; }
    cp -- "$day/dv.20200102-100000.avi" "$day/dv.20200102-110000.avi"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffprobe)"
      cat <<'STUB'
out=$("$REAL" "$@")
status=$?
# Only the whole-file JSON probe is rewritten, and only for the named file.
for a in "$@"; do
    case $a in
        *dv.20200102-100000.avi)
            printf '%s' "$out" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for st in d.get("streams", []):
    if st.get("codec_type") == "audio":
        st["channel_layout"] = "unknown"
print(json.dumps(d))
' && exit $status ;;
    esac
done
printf '%s
' "$out"
exit $status
STUB
    } >"$d/bin/ffprobe"
    chmod +x "$d/bin/ffprobe"
    # Confirm the stub actually produces the difference; otherwise the
    # assertion below would pass for the wrong reason.
    local first_layout second_layout
    first_layout=$(PATH="$d/bin:$PATH" ffprobe -v error -show_streams -of json \
        "$day/dv.20200102-100000.avi" 2>/dev/null | grep -c '"channel_layout": "unknown"')
    second_layout=$(PATH="$d/bin:$PATH" ffprobe -v error -show_streams -of json \
        "$day/dv.20200102-110000.avi" 2>/dev/null | grep -c '"channel_layout": "unknown"')
    if [[ $first_layout -eq 0 || $second_layout -ne 0 ]]; then
        echo "fixture did not reproduce the mismatch (first=$first_layout second=$second_layout)"
        return 1
    fi
    out=$(PATH="$d/bin:$PATH" timeout 180 "$tool" --dry-run --output-dir "$d/out" "$day" 2>&1); rc=$?
    (( rc == 0 )) \
        || failures+=("a day differing only in an undeclared channel layout was refused: $(grep -A6 'Stream layout' <<<"$out" | head -7)")
    grep -qF 'Source files:   2' <<<"$out" \
        || failures+=("the undeclared-layout day did not plan both files")

    # --- a genuine embedded-DV difference is refused, and says which ---------
    local faulty="$d/20200103_Faulty"
    mkdir -p "$faulty"
    build_clip "$faulty/dv.20200103-100000.avi" 48000 ntsc || return 1
    build_clip "$faulty/dv.20200103-110000.avi" 48000 pal || return 1
    out=$(timeout 180 "$tool" --dry-run --output-dir "$d/out" "$faulty" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a day mixing NTSC and PAL DV was accepted")
    grep -qF 'Stream layout differs within day' <<<"$out" \
        || failures+=("the mismatch was not reported as a layout difference")
    # Both files must be named. The reference is only "whichever sorted first",
    # so an error naming just the second file sends the reader to a file that
    # may well be the correct one.
    grep -qF 'dv.20200103-100000.avi' <<<"$out" \
        || failures+=("the error did not name the reference file")
    grep -qF 'dv.20200103-110000.avi' <<<"$out" \
        || failures+=("the error did not name the differing file")
    # And it must say WHICH field, rather than leaving two long pipe-delimited
    # strings to be diffed by eye.
    grep -qE 'Differing field: (height|pix_fmt|fps)' <<<"$out" \
        || failures+=("the error did not identify the differing field")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- DV frame-count integrity
# Frames lost in a conversion or a trim are invisible afterwards: the result
# plays, and is simply shorter than the tape. Nothing downstream can tell the
# difference between a recording that was 10 seconds long and one that lost a
# second on the way through, so these two tools have to establish it at the
# moment they write.
#
# Raw DV makes that exact rather than approximate: NTSC frames are 120,000
# bytes each and PAL 144,000, with no variable-length frames, so a size is a
# frame count. Two failures are distinguishable and are asserted separately --
# a size that is not a whole number of frames means truncation mid-frame, and a
# whole but wrong number means frames were dropped.
t_dv_frame_count_integrity() {
    local d; d=$(workdir dv_frame_counts)
    local conv="$ROOT/dv/avi_to_dv.sh" trim="$ROOT/dv/dv_trim.sh"
    local failures=() out rc
    # A DV-in-AVI source, which is what these tools are given in practice.
    ffmpeg -v error -y -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy "$d/src.avi" \
        || { echo "could not build the DV AVI fixture"; return 1; }
    local src_frames; src_frames=$(frames "$d/src.avi")
    [[ $src_frames =~ ^[0-9]+$ ]] && (( src_frames > 4 )) \
        || { echo "fixture frame count is unusable: $src_frames"; return 1; }

    # --- conversion preserves every frame ------------------------------------
    out=$("$conv" "$d/src.avi" "$d/conv.dv" </dev/null 2>&1); rc=$?
    (( rc == 0 )) || failures+=("conversion failed: $(tail -2 <<<"$out")")
    if [[ -f $d/conv.dv ]]; then
        local conv_bytes; conv_bytes=$(stat -c%s "$d/conv.dv")
        (( conv_bytes % 120000 == 0 )) \
            || failures+=("converted DV is not a whole number of frames")
        (( conv_bytes / 120000 == src_frames )) \
            || failures+=("conversion changed the frame count: $src_frames in, $(( conv_bytes / 120000 )) out")
    else
        failures+=("conversion produced no output")
    fi
    grep -qE "Verified: $src_frames frames" <<<"$out" \
        || failures+=("the conversion did not report a verified frame count")

    # --- a conversion that loses frames is refused ---------------------------
    # The stub writes a short but frame-aligned output and exits 0, which is
    # exactly how a silent drop presents: no error, valid DV, fewer frames.
    mkdir -p "$d/bin"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
out=${!#}
case $out in
  *.dv) head -c 240000 /dev/urandom >"$out"; exit 0 ;;   # two frames, whatever was asked
esac
exec "$REAL" "$@"
STUB
    } >"$d/bin/ffmpeg"
    chmod +x "$d/bin/ffmpeg"
    out=$(PATH="$d/bin:$PATH" "$conv" "$d/src.avi" "$d/short.dv" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a conversion that dropped frames reported success")
    grep -qF 'Frame count changed' <<<"$out" \
        || failures+=("the frame-count failure was not named as such")
    [[ ! -e $d/short.dv ]] \
        || failures+=("a conversion that lost frames left its output behind")

    # --- and a truncated one is refused differently --------------------------
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v ffmpeg)"
      cat <<'STUB'
out=${!#}
case $out in
  *.dv) head -c 180001 /dev/urandom >"$out"; exit 0 ;;   # a frame and a half
esac
exec "$REAL" "$@"
STUB
    } >"$d/bin/ffmpeg"
    out=$(PATH="$d/bin:$PATH" "$conv" "$d/src.avi" "$d/partial.dv" </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a mid-frame truncation reported success")
    grep -qF 'not a whole number of' <<<"$out" \
        || failures+=("a mid-frame truncation was reported as a count mismatch instead")
    [[ ! -e $d/partial.dv ]] || failures+=("a truncated conversion left its output behind")

    # --- trimming keeps exactly the frames it says ---------------------------
    # Every boundary is checked against the arithmetic, not against a
    # tolerance: at 29.97 fps the old +/-2s duration tolerance on the container
    # path is about sixty frames of slack.
    trim_frames() {   # trim_frames LABEL EXPECTED [args...]
        local label=$1 expect=$2; shift 2
        local work="$d/$label"
        mkdir -p "$work"
        cp -- "$d/conv.dv" "$work/clip.dv"
        local o; o=$(printf 'n\n' | timeout 180 "$trim" "$@" "$work/clip.dv" 2>&1)
        local st=$?
        if (( st != 0 )); then
            failures+=("$label: trim failed: $(tail -2 <<<"$o")")
            return
        fi
        local got=$(( $(stat -c%s "$work/clip.dv") / 120000 ))
        (( got == expect )) \
            || failures+=("$label: kept $got frames, expected $expect")
        grep -qE "Verified: $expect frames written" <<<"$o" \
            || failures+=("$label: the trim did not report the frames it wrote")
    }
    # 0.0667333s is two frames at 30000/1001; --end names the LAST frame kept.
    trim_frames from_start "$(( src_frames - 2 ))" --start 0.0667333
    trim_frames to_end 3 --end 0.0667333
    trim_frames both 2 --start 0.0333667 --end 0.0667333
    trim_frames single_frame 1 --start 0.0333667 --end 0.0333667

    # --- a range past the end is refused, not silently shortened -------------
    # dd reports success on a short read, so "count" past EOF would otherwise
    # produce fewer frames than asked for with nothing to show for it.
    mkdir -p "$d/past"
    cp -- "$d/conv.dv" "$d/past/clip.dv"
    local past_secs
    past_secs=$(awk -v n="$(( src_frames + 30 ))" 'BEGIN { printf "%.6f", n * 1001/30000 }')
    out=$(printf 'n\n' | timeout 180 "$trim" --end "$past_secs" "$d/past/clip.dv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("an --end past the end of the file was accepted")
    grep -qF 'past the end of the file' <<<"$out" \
        || failures+=("the out-of-range refusal did not say the range was past the end")
    [[ $(stat -c%s "$d/past/clip.dv") == $(stat -c%s "$d/conv.dv") ]] \
        || failures+=("a refused trim modified the source")

    # --- a short copy is caught even with no --end ---------------------------
    # This is the case the older duration check structurally could not see. With
    # --end, the expected frame count comes from the request, so a short copy
    # disagrees with it. Without --end, the old check derived the expected count
    # from the OUTPUT's own size -- so a short copy agreed with itself and
    # passed. The expectation now comes from the source, before the copy.
    #
    # dd reports success on a short read, so the stub reproduces it exactly:
    # fewer frames than asked for, exit 0, no diagnostic.
    mkdir -p "$d/shortread"
    cp -- "$d/conv.dv" "$d/shortread/clip.dv"
    { printf '#!/usr/bin/env bash\nREAL=%q\n' "$(command -v dd)"
      cat <<'STUB'
seen_count=0
for a in "$@"; do case $a in count=*) seen_count=1 ;; esac; done
if (( seen_count )); then
    exec "$REAL" "$@"
fi
# Copy-to-EOF case: stop two frames short, exit 0, say nothing.
total=0
for a in "$@"; do case $a in if=*) src=${a#if=} ;; skip=*) skip=${a#skip=} ;; esac; done
total=$(( $(stat -c%s "$src") / 120000 - ${skip:-0} - 2 ))
exec "$REAL" "$@" count="$total"
STUB
    } >"$d/bin/dd"
    chmod +x "$d/bin/dd"
    out=$(printf 'n\n' | PATH="$d/bin:$PATH" timeout 180 "$trim" \
          --start 0.0333667 "$d/shortread/clip.dv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a short copy with no --end was accepted as complete")
    grep -qE 'frame\(s\) short|expected [0-9]+' <<<"$out" \
        || failures+=("the short copy was not reported as a size mismatch")
    [[ $(stat -c%s "$d/shortread/clip.dv") == $(stat -c%s "$d/conv.dv") ]] \
        || failures+=("a failed short copy replaced the source")
    rm -f "$d/bin/dd"

    # --- a source that is not a whole number of frames is refused ------------
    # Trimming a truncated capture produces a smaller truncated capture, and
    # the frame arithmetic would round the partial frame away in silence.
    mkdir -p "$d/trunc"
    head -c $(( 5 * 120000 + 17 )) "$d/conv.dv" >"$d/trunc/clip.dv"
    out=$(printf 'n\n' | timeout 180 "$trim" --start 0.0333667 "$d/trunc/clip.dv" 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a source truncated mid-frame was trimmed anyway")
    grep -qF 'truncated' <<<"$out" \
        || failures+=("the truncated-source refusal did not say why")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# Every tool that unwraps a DV AVI must write the DV packets exactly as the AVI
# stores them, as avi_to_dv.sh does. FFmpeg's DV muxer ("-f dv") does not: it
# resets the VAUX and subcode date packs to 1970-01-01 even under -c copy, and
# without -map it also takes a DV2 AVI's separate PCM track and rebuilds every
# audio block from it, so the audio is no longer the audio recorded with each
# picture. The fixture is written by that same muxer, so its packs already hold
# the muxer's defaults and a regeneration would reproduce them unseen; the date
# packs are therefore stamped with a real date first, and the AVI is given a
# separate PCM track that differs from the embedded audio.
t_dv_packets_survive_extraction() {
    local d; d=$(workdir dv_packets ntsc.dv)
    local failures=() out rc
    python3 - "$d/ntsc.dv" "$d/marked.dv" <<'PY' || { echo "could not stamp the fixture"; return 1; }
import sys
data = bytearray(open(sys.argv[1], 'rb').read())
stamped = 0
for frame in range(0, len(data), 120000):
    for seq in range(10):
        base = frame + seq * 150 * 80
        # VAUX: blocks 3-5, fifteen 5-byte packs after a 3-byte header.
        for blk in (3, 4, 5):
            for p in range(15):
                at = base + blk * 80 + 3 + p * 5
                if data[at] == 0x62:
                    data[at:at + 5] = b'\x62\xff\xc3\x05\x98'; stamped += 1
        # Subcode: blocks 1-2, six 8-byte SSYB packets with a 5-byte pack last.
        for blk in (1, 2):
            for p in range(6):
                at = base + blk * 80 + 3 + p * 8 + 3
                if data[at] == 0x62:
                    data[at:at + 5] = b'\x62\xff\xc3\x05\x98'; stamped += 1
if not stamped:
    sys.exit("no 0x62 date pack found to stamp")
open(sys.argv[2], 'wb').write(data)
PY
    ffmpeg -v error -y -i "$d/marked.dv" \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000' \
        -map 0:v:0 -map 1:a:0 -r 30000/1001 -c:v copy -c:a pcm_s16le -ar 48000 -ac 2 -shortest \
        "$d/src.avi" || { echo "could not build the DV2 AVI fixture"; return 1; }
    [[ $(ffprobe -v error -select_streams a -show_entries stream=codec_name \
        -of default=nw=1:nk=1 "$d/src.avi") == pcm_s16le ]] \
        || { echo "the AVI fixture has no separate PCM track"; return 1; }

    # The regression this guards against, shown on the fixture itself: if the
    # DV muxer left these packets alone, the test below could not tell. The
    # muxed copy keeps the embedded audio (-an), so it differs from the AVI's
    # packets only in the regenerated packs, as the archive's first
    # conversions did.
    ffmpeg -v error -y -i "$d/src.avi" -map 0:v:0 -c:v copy -an -f dv "$d/muxed.dv" 2>/dev/null
    ! cmp -s "$d/marked.dv" "$d/muxed.dv" \
        || { echo "the DV muxer no longer rewrites the fixture; this test proves nothing"; return 1; }

    # --- dv_trim.sh: AVI input is unwrapped, then trimmed --------------------
    mkdir -p "$d/trim"
    cp -- "$d/src.avi" "$d/trim/clip.avi"
    out=$(printf 'n\n' | timeout 180 "$ROOT/dv/dv_trim.sh" --start 0.0333667 \
        "$d/trim/clip.avi" 2>&1); rc=$?
    if (( rc != 0 )); then
        failures+=("dv_trim.sh failed on AVI input: $(tail -2 <<<"$out")")
    elif ! cmp -s <(tail -c +120001 "$d/marked.dv") "$d/trim/clip.dv"; then
        failures+=("dv_trim.sh rewrote DV packets while unwrapping an AVI")
    fi

    # --- dv_replace_frames.sh: an AVI original is normalised to raw DV -------
    mkdir -p "$d/home"
    cp -- "$d/marked.dv" "$d/donor.dv"
    out=$(HOME="$d/home" timeout 180 "$ROOT/dv/dv_replace_frames.sh" \
        --original "$d/src.avi" --donor "$d/donor.dv" \
        --glitch-time 0.2 --offset 0 --output "$d/repaired.dv" \
        --work-dir "$d/repair" --yes --no-open \
        --start-frame 2 --end-frame 3 --mode full-frame 2>&1); rc=$?
    if [[ ! -f $d/repair/original.dv ]]; then
        failures+=("dv_replace_frames.sh did not normalise the AVI (rc $rc): $(tail -2 <<<"$out")")
    elif ! cmp -s "$d/marked.dv" "$d/repair/original.dv"; then
        failures+=("dv_replace_frames.sh rewrote DV packets while unwrapping an AVI")
    fi

    # --- compare_dv_data.sh: the payload is the AVI's packets, not the muxer's
    out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/src.avi" "$d/marked.dv" 2>&1)
    grep -q 'Extracted DV payloads are byte-for-byte identical' <<<"$out" \
        || failures+=("compare_dv_data.sh did not match an AVI to its exact unwrap")
    out=$(timeout 120 "$ROOT/compare/compare_dv_data.sh" "$d/src.avi" "$d/muxed.dv" 2>&1)
    grep -q 'Extracted DV payloads differ' <<<"$out" \
        || failures+=("compare_dv_data.sh did not see packets rewritten by the DV muxer")

    if ((${#failures[@]})); then
        printf '%s\n' "${failures[@]}"
        return 1
    fi
}

# ------------------------------------------------- capture autosplit
# The autosplit segment boundary is where this tool has failed most often, and
# the single-segment progress test above cannot reach any of it. Each of these
# was a separate defect during development:
#
#   - Progress stopped after the first DV segment. dvgrab emits a
#     newline-terminated filename announcement mixed into its \r stream, and
#     the frame-count regex missed the next record.
#   - Bitrate collapsed after the first segment (28 -> 20 -> 15 -> 7 Mbps)
#     because the frame count resets to zero at each boundary.
#   - ">>> NEW SEGMENT" announcements went missing: the segment guard excluded
#     the line that carries both the filename and a frame count.
#   - Bitrate deflated by counting the pre-capture wait as elapsed time.
#   - Bitrate climbed after boundaries because dvgrab resets its MiB counter
#     per segment, so it has to be banked across segments.
#
# The tape ID is deliberately "damaged tape 3". dvgrab embeds the output path
# in its segment announcements, and the lifecycle-message rule used to match
# the whole line -- so an ID containing "damaged", "missing", "invalid" or
# "error" made every announcement look like a warning and silently suppressed
# both progress and NEW SEGMENT output. Those are the natural names for a
# problem tape, which is exactly when this output matters most.
#
# The stub therefore reproduces dvgrab's real multi-segment shape: a
# \n-terminated announcement per segment interleaved with \r progress
# records, with BOTH the frame count and the MiB counter restarting.
#
# --autosplit is passed deliberately in BOTH modes, but a split does not mean
# the same thing in each, and the tools are asserted differently for that
# reason:
#
#   Digital8 tape  -- a split is an ordinary boundary between recordings on the
#                     tape. It is announced neutrally (NEW SEGMENT / SEGMENT
#                     DONE) and several files are the expected result.
#   Passthrough    -- the source is an external analog deck (Hi8, VHS) that is
#                     meant to play continuously and must never be paused
#                     during capture. A split can therefore only mean the DV
#                     signal stopped: an abnormal interruption, signal or
#                     tracking loss, a transport fault, or a failure in the
#                     capture path. One clean pass produces exactly one file.
#
# So the passthrough case asserts an evidence-of-a-problem contract rather than
# a progress contract: every file that was written is audited and published
# (content is missing BETWEEN the files, so none of them may be discarded), the
# split is raised as prominently as a failed integrity check, and the summary
# never reads as an all-clear. The clean single-segment run at the end is the
# other half of that -- without it, a tool that cried interruption on every
# capture would satisfy everything above.
t_capture_autosplit_segments() {
    local label root bin out clean_root clean_bin

    # --- the split case: both tools must survive a boundary ----------------
    for label in tape hi8 passthrough; do
        root="$TMPROOT/autosplit_$label"; bin="$TMPROOT/autosplit_$label/bin"
        mkdir -p "$bin" "$root"
        cat >"$bin/ls" <<'STUB'
#!/usr/bin/env bash
case ${1-} in /dev/fw\*|/dev/raw1394) exit 0;; esac
exec /bin/ls "$@"
STUB
        cat >"$bin/dvgrab" <<'STUB'
#!/usr/bin/env bash
prefix=${!#}
emit() { printf '   %d frames timecode %s date 2001.02.03 04:05:06 %s MiB\r' "$1" "$2" "$3"; }
announce() { printf '"%s%03d.dv": %d frames timecode %s date 2001.02.03 04:05:06 %s MiB\n' \
                    "$prefix" "$1" "$2" "$3" "$4"; }
# Segment 1: announcement, then progress crossing the sampling interval twice.
announce 1 30 00:00:01.00 3.4
# Reported bitrate is suppressed until enough wall-clock time has passed for
# the figure to mean anything, so a stub that finishes instantly can never
# show a bitrate at all. STUB_SLEEP buys just enough elapsed time to make the
# cross-segment arithmetic observable.
emit 1900 00:01:03.10 216.0
# The sleep must follow a \r-terminated record: RS="\r" means the reader sees
# nothing at all until the first carriage return arrives, so sleeping before it
# leaves every record landing in the same wall-clock second.
[[ ${STUB_SLEEP:-0} -gt 0 ]] && sleep "$STUB_SLEEP"
emit 3800 00:02:06.20 432.0
# Segment 2: dvgrab restarts BOTH counters at the boundary -- the frame count
# and the MiB total. A tool that does not reset its own sampling state stops
# printing progress for the whole of this segment.
if [[ ${STUB_SEGMENTS:-2} -ge 2 ]]; then
  # One more status record that does NOT cross the sampling interval, carrying
  # a larger MiB total, immediately before the split. This is the normal shape
  # of a real capture: the last record before an interruption is almost never a
  # sampled one. A tool that only remembers sizes it happened to print banks
  # 432 here instead of 720, and undercounts the closed segment from then on.
  # These MiB figures are not physical -- no DV stream grows that fast -- they
  # are chosen so a stale reading and a correct one cannot be confused with each
  # other by a one-second tick of the whole-second elapsed clock.
  emit 3900 00:02:09.00 720.0
  announce 2 30 00:00:01.00 3.4
  emit 1900 00:01:03.10 216.0
  emit 3800 00:02:06.20 432.0
else
  emit 5700 00:03:09.30 648.0
  emit 7600 00:04:12.40 864.0
fi
cp -- "$CAPTURE_DV_FIXTURE" "${prefix}001.dv"
[[ ${STUB_SEGMENTS:-2} -ge 2 ]] && cp -- "$CAPTURE_DV_FIXTURE" "${prefix}002.dv"
STUB
        chmod +x "$bin/ls" "$bin/dvgrab"

        if [[ $label == tape ]]; then
            out=$(printf 'y\n' | CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" \
                PATH="$bin:$PATH" timeout 120 \
                "$ROOT/capture/digital8/capture_tape.sh" -o "$root" -t dv 'damaged tape 3' 2>&1) \
                || { echo "$label autosplit capture failed: $out"; return 1; }
        elif [[ $label == hi8 ]]; then
            # -t hi8 is capture_tape.sh's default and the analog path: the same
            # tool, the same dvgrab stream, but a split means the opposite thing.
            out=$(printf 'y\n' | CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" STUB_SLEEP=6 \
                PATH="$bin:$PATH" timeout 120 \
                "$ROOT/capture/digital8/capture_tape.sh" -o "$root" -t hi8 'damaged tape 3' 2>&1) \
                || { echo "$label autosplit capture failed: $out"; return 1; }
        else
            out=$(printf 'y\n' | CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" STUB_SLEEP=6 \
                PATH="$bin:$PATH" timeout 120 \
                "$ROOT/capture/digital8/capture_passthrough.sh" -o "$root" -d 1 'damaged tape 3' 2>&1) \
                || { echo "$label autosplit capture failed: $out"; return 1; }
        fi

        # Progress must continue past the first segment. Four sampling
        # points are emitted in total, two per segment. The two tools use
        # different markers: capture_tape reports a tape position, while
        # passthrough has no position reference and reports elapsed time.
        local marker progress_lines
        [[ $label == passthrough ]] && marker='^\[ELAPSED' || marker='^\[PROGRESS'
        progress_lines=$(grep -c "$marker" <<<"$out")
        (( progress_lines >= 4 )) \
            || { echo "$label: only $progress_lines progress line(s); progress stopped at the first segment boundary"; return 1; }

        # dvgrab announces each new file on a line that also carries a frame
        # count, and that line must be processed for progress rather than
        # swallowed -- which is exactly what a lifecycle rule matching the whole
        # line (output path included) used to do when the tape name contained a
        # word like "damaged". capture_passthrough passes the raw dvgrab text
        # through, so the announcement-derived sample is the only one naming a
        # .dv file; capture_tape renders the filename as its own field and is
        # covered by the per-segment attribution check below.
        if [[ $label != tape ]]; then
            grep -qE "$marker.*\.dv\":" <<<"$out" \
                || { echo "$label: no progress line came from a segment announcement; it was swallowed before progress handling"; return 1; }
        fi

        # Each boundary must be announced. The announcement line carries a
        # frame count as well as a filename, which is what the old guard
        # dropped. The two tools announce it differently on purpose: on a
        # Digital8 tape a split is an ordinary recording boundary, whereas in
        # passthrough the source is meant to play continuously and a split can
        # only mean the DV signal stopped -- so it is raised as a fault.
        local announcements
        if [[ $label == tape ]]; then
            announcements=$(grep -cE 'NEW SEGMENT|SEGMENT DONE' <<<"$out")
            (( announcements >= 2 )) \
                || { echo "$label: $announcements segment announcement(s) for two segments"; return 1; }
            # And the other direction: on a Digital8 tape a split follows a
            # timecode discontinuity between recordings and is entirely normal.
            # Raising it as a fault here would train the operator to ignore the
            # banner on the analog paths, where it is the whole point.
            grep -qE 'SIGNAL INTERRUPTED|CAPTURE INTERRUPTED|NOT complete' <<<"$out" \
                && { echo "$label: an ordinary Digital8 recording boundary was reported as a fault"; return 1; }
        else
            grep -qF 'SIGNAL INTERRUPTED' <<<"$out" \
                || { echo "$label: a mid-capture split was not reported as a fault"; return 1; }
            # Nothing may be quietly dropped: both filenames must be named so
            # the operator can find the gap.
            grep -qE '!!!.*001\.dv' <<<"$out" && grep -qE '!!!.*002\.dv' <<<"$out" \
                || { echo "$label: the interruption did not name both files, so the gap cannot be located"; return 1; }
            # Progress has to resume afterwards. Without resetting the sampling
            # state, the restarted frame count never reaches the previous
            # segment's threshold again and output stops silently for the whole
            # of segment 2 -- the defect capture_tape.sh had first.
            local after
            after=$(sed -n '/SIGNAL INTERRUPTED/,$p' <<<"$out" | grep -c "$marker")
            (( after >= 2 )) \
                || { echo "$label: $after progress line(s) after the split; progress stalled for the second segment"; return 1; }

            # Every reported bitrate must equal the figure the fixture's own
            # numbers imply. dvgrab restarts its MiB counter with each new file,
            # so a tool that reads that figure as a running total shows the rate
            # falling off a cliff at every split (28 -> 20 -> 15 -> 7 Mbps was
            # the observed shape) exactly when the operator most needs a
            # trustworthy number.
            #
            # Checked against a derived value rather than against the shape of
            # the sequence. A cumulative average is not monotonic in general --
            # it falls whenever later throughput is lower -- so "never
            # decreases" would be both unsound and satisfiable by the wrong
            # arithmetic. Each line carries everything needed: its own elapsed
            # time, and the per-segment MiB reading in the passed-through dvgrab
            # text. The only unknown is the banked total, which is 0 before the
            # split and the closed segment's final size after it -- and that
            # final size comes from an UNSAMPLED record, so a tool banking only
            # what it printed gets it wrong.
            #
            # Where the elapsed time comes from differs between the two, which
            # is why the tolerance does:
            #   passthrough -- prints the wall-clock elapsed used as the
            #                  denominator, so the expected rate is exact.
            #   hi8         -- prints a frame-derived tape position instead, so
            #                  elapsed cannot be read back. STUB_SLEEP pins it
            #                  to the sleep length, allowing for one tick of the
            #                  whole-second clock, and the fixture sizes are far
            #                  enough apart that no candidate elapsed makes a
            #                  stale reading look like a correct one.
            local seg1_final=720.0 banked=0 rate elapsed_hms seg_mib expect line
            local checked=0 cand ok_line
            while IFS= read -r line; do
                case $line in
                    *'SIGNAL INTERRUPTED'*) banked=$seg1_final; continue ;;
                    '[ELAPSED'*|'[PROGRESS'*) ;;
                    *) continue ;;
                esac
                rate=$(sed -n 's/^\[[A-Z]* [^|]*| \([0-9.]*\) Mbps\].*/\1/p' <<<"$line")
                [[ -n $rate ]] || continue   # N/A before enough time has passed
                seg_mib=$(sed -n 's/.* \([0-9.]*\) MiB.*/\1/p' <<<"$line")
                [[ -n $seg_mib ]] \
                    || { echo "$label: could not read the size back from: $line"; return 1; }

                local candidates
                if [[ $label == passthrough ]]; then
                    elapsed_hms=$(sed -n 's/^\[ELAPSED \([0-9:]*\) .*/\1/p' <<<"$line")
                    [[ -n $elapsed_hms ]] \
                        || { echo "$label: could not read elapsed back from: $line"; return 1; }
                    local h m sec
                    IFS=: read -r h m sec <<<"$elapsed_hms"
                    candidates=$(( 10#$h * 3600 + 10#$m * 60 + 10#$sec ))
                    (( candidates > 0 )) || continue
                else
                    candidates="6 7"
                fi

                ok_line=0
                for cand in $candidates; do
                    expect=$(echo "scale=4; (($banked + $seg_mib) * 1048576 * 8) / $cand / 1000000" | bc)
                    # 3% covers the %.2f rounding and the whole-second clock; the
                    # stale-banking error it must catch is a 1.7x shortfall.
                    (( $(echo "define abs(x){if(x<0) return -x; return x}; abs($rate - $expect) <= $expect * 3 / 100" | bc -l) )) \
                        && { ok_line=1; break; }
                done
                (( ok_line )) \
                    || { echo "$label: reported $rate Mbps, but $banked banked + $seg_mib MiB over ${candidates}s implies $expect Mbps"; return 1; }
                (( checked++ ))
            done <<<"$out"
            (( checked >= 3 )) \
                || { echo "$label: only $checked bitrate line(s) could be checked; the arithmetic went unverified"; return 1; }

            # The fault framing must not leak into the Digital8 vocabulary: a
            # neutral "NEW SEGMENT" here would tell the operator a split was
            # routine, which on an analog source it never is.
            grep -qF '>>> NEW SEGMENT' <<<"$out" \
                && { echo "$label: an abnormal split was announced as a routine new segment"; return 1; }
        fi

        # Each progress line must name the segment it belongs to. An
        # empty filename field means segment detection never fired, which is
        # how the announcement-line regression showed itself. Both segments
        # must be represented, which also proves continuity from the other side.
        if [[ $label == tape ]]; then
            local seg1 seg2
            seg1=$(grep -c '^\[PROGRESS.*001\.dv' <<<"$out")
            seg2=$(grep -c '^\[PROGRESS.*002\.dv' <<<"$out")
            (( seg1 >= 2 && seg2 >= 2 )) \
                || { echo "$label: progress attributed to segment 1 x$seg1, segment 2 x$seg2; each segment needs its own progress"; return 1; }
            grep -qE '^\[PROGRESS [^|]*\|[[:space:]]*\|' <<<"$out" \
                && { echo "$label: a progress line carries an empty segment filename; segment detection did not fire"; return 1; }
            grep -qF '>>> SEGMENT DONE' <<<"$out" \
                || { echo "$label: the closed segment was never reported done"; return 1; }
        fi

        # Note: the per-segment bitrate arithmetic listed above is
        # not observable here. In DV mode progress reports cumulative MiB rather
        # than Mbps, and SEGMENT DONE reports "N/A Mbps" whenever a segment
        # closes in under a second, as it does against a stub. Covering it needs
        # a Hi8-mode fixture with real elapsed time, which is left undone rather
        # than asserted weakly here.

        # Both segments must be audited and published, not just the last one.
        # A split is evidence of a problem, never a reason to discard material:
        # every file that was written has to survive to the final directory.
        local published
        published=$(find "$root" -type f -name '*.dv' ! -name '.in-progress-*' | wc -l)
        (( published == 2 )) \
            || { echo "$label: $published published DV file(s), expected 2"; return 1; }
        grep -qF 'All 2 file(s) passed integrity check.' <<<"$out" \
            || { echo "$label: the integrity audit did not cover every segment"; return 1; }
        [[ -z $(find "$root" -name '.in-progress-*' -print -quit) ]] \
            || { echo "$label: a segment was left staged rather than published"; return 1; }

        if [[ $label != tape ]]; then
            # The audit summary must not read as an all-clear. Each file being
            # individually intact says nothing about what was lost between them.
            grep -qF 'CAPTURE INTERRUPTED' <<<"$out" \
                || { echo "$label: the audit summary did not flag the split"; return 1; }
            grep -qF 'NOT complete' <<<"$out" \
                || { echo "$label: a split capture was reported as if it were whole"; return 1; }
        fi
    done

    # --- the clean case: the fault reporting must not fire on a good run ---
    # Without this control every assertion above would still pass if the tool
    # simply declared an interruption unconditionally.
    local clean_published
    for label in hi8 passthrough; do
        clean_root="$TMPROOT/autosplit_clean_$label"; clean_bin="$clean_root/bin"
        mkdir -p "$clean_bin" "$clean_root"
        cp "$TMPROOT/autosplit_passthrough/bin/ls" \
           "$TMPROOT/autosplit_passthrough/bin/dvgrab" "$clean_bin/"
        if [[ $label == hi8 ]]; then
            out=$(printf 'y\n' | CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" STUB_SEGMENTS=1 \
                PATH="$clean_bin:$PATH" timeout 120 \
                "$ROOT/capture/digital8/capture_tape.sh" -o "$clean_root" -t hi8 'good tape' 2>&1) \
                || { echo "clean $label capture failed: $out"; return 1; }
        else
            out=$(printf 'y\n' | CAPTURE_DV_FIXTURE="$FIXTURES/ntsc.dv" STUB_SEGMENTS=1 \
                PATH="$clean_bin:$PATH" timeout 120 \
                "$ROOT/capture/digital8/capture_passthrough.sh" -o "$clean_root" -d 1 'good tape' 2>&1) \
                || { echo "clean $label capture failed: $out"; return 1; }
        fi

        clean_published=$(find "$clean_root" -type f -name '*.dv' ! -name '.in-progress-*' | wc -l)
        (( clean_published == 1 )) \
            || { echo "clean $label: $clean_published published DV file(s), expected exactly 1"; return 1; }
        grep -qE 'SIGNAL INTERRUPTED|CAPTURE INTERRUPTED|NOT complete' <<<"$out" \
            && { echo "clean $label: an uninterrupted capture was reported as interrupted"; return 1; }
        grep -qF 'All 1 file(s) passed integrity check.' <<<"$out" \
            || { echo "clean $label: the single captured file was not audited"; return 1; }
    done
}

# ------------------------------------------------ daily-distribution sweep
# The sweep is mostly orchestration, so a stub producer makes its contracts
# observable without encoding: plans are read-only, completed days resume, and
# an interrupted producer yields the documented stopped status rather than an
# ordinary encode failure.
t_build_daily_distributions() {
    local d="$TMPROOT/daily_sweep" tools="$TMPROOT/daily_sweep/tools"
    local input="$d/input" run="$d/run"
    local output="$run/videos" logs="$run/logs"
    mkdir -p "$tools" "$input/20200101"
    cp -- "$ROOT/video_processing/build_daily_distributions.sh" "$tools/"
    # The sweep resolves the layout through lib/run_lib.sh, so the copy needs
    # the library beside it exactly as the repository has it.
    mkdir -p "$TMPROOT/daily_sweep/lib"
    cp -- "$ROOT/lib/run_lib.sh" "$ROOT/lib/run_manifest.py" \
        "$ROOT/lib/capture_grouping.sh" "$TMPROOT/daily_sweep/lib/"
    : >"$input/20200101/dv.120000.avi"

    cat >"$tools/create_daily_dv_distribution.sh" <<'STUB'
#!/usr/bin/env bash
set -u
run_dir= dry=false day=
while (($#)); do
    case $1 in
        --run-dir) run_dir=$2; shift 2 ;;
        --dry-run) dry=true; shift ;;
        -y|-f|--mode0) shift ;;
        --crf|--preset|--audio-bitrate|--threads|--mask) shift 2 ;;
        *) day=$1; shift ;;
    esac
done
name=${day##*/}
output_dir="$run_dir/videos"
if $dry; then
    printf 'Source day: %s\nVideo: H.264 CRF 20\nOutput: %s/%s.mp4\n' "$name" "$output_dir" "$name"
    exit 0
fi
if [[ -n ${STUB_STARTED-} ]]; then
    : >"$STUB_STARTED"
    trap 'exit 130' INT TERM
    sleep 30
fi
mkdir -p -- "$output_dir"
: >"$output_dir/${name}_distribution.mp4"
STUB
    chmod +x "$tools/create_daily_dv_distribution.sh"
    cp -- "$tools/create_daily_dv_distribution.sh" "$tools/create_daily_avchd_distribution.sh"

    local tool="$tools/build_daily_distributions.sh" out rc

    # A plan for a first run must not require or create its destination roots.
    out=$("$tool" --kind dv --input-root "$input" --run-dir "$run" \
        --no-probe 2>&1); rc=$?
    (( rc == 0 )) || { echo "first-run plan failed: $out"; return 1; }
    [[ ! -e $run ]] \
        || { echo "plan created a run directory"; return 1; }

    # A real run creates the roots and output; a second plan recognises it.
    out=$("$tool" --kind dv --input-root "$input" --run-dir "$run" --yes 2>&1); rc=$?
    (( rc == 0 )) || { echo "stub sweep failed: $out"; return 1; }
    [[ -f $output/20200101_distribution.mp4 && -f $run/state/settings-dv ]] \
        || { echo "sweep did not publish its output and settings"; return 1; }
    [[ -f $run/run.json && -f $run/run.md && -f $run/run.log ]] \
        || { echo "sweep did not write a self-describing run directory"; return 1; }
    out=$("$tool" --kind dv --input-root "$input" --run-dir "$run" \
        --no-probe 2>&1); rc=$?
    if (( rc != 0 )) || ! grep -qF 'Nothing to encode' <<<"$out"; then
        echo "completed day was not recognised on resume: $out"
        return 1
    fi

    # Remove the result so the producer runs again, then interrupt the whole
    # foreground process group. The wrapper promises exit 3 for this path.
    rm -f -- "$output/20200101_distribution.mp4"
    local started="$d/started" transcript="$d/interrupted.log" pid
    STUB_STARTED="$started" setsid "$tool" --kind dv --input-root "$input" \
        --run-dir "$run" --yes >"$transcript" 2>&1 &
    pid=$!
    local tries=0
    while [[ ! -e $started && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries + 1)); done
    [[ -e $started ]] || { kill -TERM -- "-$pid" 2>/dev/null || true; wait "$pid" || true;
        echo "stub producer never started"; return 1; }
    # SIGTERM is not inherited as ignored by an asynchronously launched shell,
    # unlike SIGINT in a non-interactive test harness. The wrapper installs the
    # same handler for both signals.
    kill -TERM -- "-$pid"
    wait "$pid"; rc=$?
    (( rc == 3 )) || { echo "interrupted sweep exited $rc: $(tail -5 "$transcript")"; return 1; }
    grep -qF '[ABANDONED] 20200101' "$transcript" \
        || { echo "interrupted day was not identified as abandoned"; return 1; }
    [[ ! -e $output/20200101_distribution.mp4 ]] \
        || { echo "interrupted producer left a completed-looking output"; return 1; }
}

# A command that fails under set -e ends the sweep inside main(). Its EXIT
# trap must still wait for the logging tee, so the log and the terminal have
# the last message once the sweep returns, and the sweep must end with the
# failed command's status.
t_build_daily_distributions_failure_cleanup() {
    local d="$TMPROOT/daily_sweep_failure"
    local tools="$d/tools" input="$d/input" run_dir="$d/run" bin="$d/bin"
    mkdir -p "$tools" "$d/lib" "$input/20200101" "$input/20200102" "$run_dir" "$bin"
    cp -- "$ROOT/video_processing/build_daily_distributions.sh" "$tools/"
    cp -- "$ROOT/lib/run_lib.sh" "$ROOT/lib/run_manifest.py" \
        "$ROOT/lib/capture_grouping.sh" "$d/lib/"
    : >"$input/20200101/dv.120000.avi"
    : >"$input/20200102/dv.120000.avi"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$tools/create_daily_dv_distribution.sh"
    chmod +x "$tools/create_daily_dv_distribution.sh"
    # A stale STOP file makes the sweep log a message before it fails.
    : >"$run_dir/STOP"
    # Reading the second day's name fails.
    local real_basename; real_basename=$(command -v basename)
    cat >"$bin/basename" <<'STUB'
#!/usr/bin/env bash
[[ ${!#} == */20200102 ]] && exit 7
exec "$REAL_BASENAME" "$@"
STUB
    chmod +x "$bin/basename"
    # The transcript is a file, not a pipe, so the sweep's return does not
    # wait for tee unless the sweep itself does.
    local transcript="$d/transcript" rc
    PATH="$bin:$PATH" REAL_BASENAME="$real_basename" timeout 60 \
        "$tools/build_daily_distributions.sh" --kind dv --input-root "$input" \
        --run-dir "$run_dir" --yes >"$transcript" 2>&1; rc=$?
    local tee_left=false
    pgrep -f -- "tee -a $run_dir/run.log" >/dev/null && tee_left=true
    (( rc == 7 )) \
        || { echo "the failed command did not end the sweep with its status 7 (exit $rc): $(cat "$transcript")"; return 1; }
    [[ $tee_left == false ]] || { echo "the sweep returned before its log was complete"; return 1; }
    grep -qF 'Removed stale STOP file from a previous run' "$run_dir/run.log" \
        || { echo "the log lost the sweep's last message: $(cat "$run_dir/run.log")"; return 1; }
    grep -qF 'Removed stale STOP file from a previous run' "$transcript" \
        || { echo "the terminal lost the sweep's last message: $(cat "$transcript")"; return 1; }
}

# ------------------------------------------------ VHS enhancement contracts
t_enhance_video_chapter_keyframes() {
    local d; d=$(workdir enhance_chapter_keys interlaced_long.mpg)
    local source="$d/interlaced_long.mpg"
    local chapters="$FIXTURES/chapters.ogm.txt"
    local out output key_at_one

    out=$("$ROOT/video_processing/enhance_video.sh" "$source" \
        --profile dvd_hq --scale 1 --audio aac --preset ultrafast --crf 23 \
        --chapter-keyframes "$chapters" --output-dir "$d" --yes 2>&1) \
        || { echo "chapter-keyframe encode failed: $out"; return 1; }
    output=$(find "$d" -maxdepth 1 -type f -name '*.mp4' -print -quit)
    [[ -n $output ]] || { echo "chapter-keyframe encode made no MP4"; return 1; }
    grep -qF 'hqdn3d=1.5:2:1.5:1.5' <<< "$out" \
        || { echo "dvd_hq 60fps temporal strengths were not selected"; return 1; }
    ! grep -qF 'pp=' <<< "$out" \
        || { echo "dvd_hq unexpectedly enabled MPEG deblocking"; return 1; }
    key_at_one=$(ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 "$output" \
        | awk -F, '$2 ~ /K/ {d=$1-1; if(d<0)d=-d; if(d<0.019){print $1; exit}}')
    [[ -n $key_at_one ]] || { echo "no forced keyframe near chapter at 1.000000s"; return 1; }
    grep -qF 'Chapter keys:  verified (1 mark(s)' <<< "$out" \
        || { echo "post-encode chapter-key verification was not reported"; return 1; }

    out=$("$ROOT/video_processing/enhance_video.sh" "$source" --audio aac \
        --chapter-keyframes "$d/missing.txt" --output-dir "$d" --yes 2>&1); local rc=$?
    (( rc != 0 )) || { echo "missing chapter file was accepted"; return 1; }
    grep -qF 'Chapter keyframe file not found' <<< "$out" \
        || { echo "missing chapter file refusal was unclear: $out"; return 1; }
}

# Preserve a source's legitimate short audio tail instead of imposing a
# universal 250 ms zero-gap assumption.
t_enhance_video_short_audio_tail() {
    local d; d=$(workdir enhance_short_audio)
    local out
    ffmpeg -v error -f lavfi -i 'testsrc2=size=160x120:rate=30:duration=2' \
        -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1.6' \
        -c:v mpeg4 -c:a aac "$d/short-audio.mp4" || return 1
    mkdir -p "$d/short-audio-output"
    out=$("$ROOT/video_processing/enhance_video.sh" "$d/short-audio.mp4" \
        --profile balanced --scale 1 --audio aac --preset ultrafast --crf 23 \
        --output-dir "$d/short-audio-output" --yes 2>&1) \
        || { echo "source A/V-tail preservation was falsely rejected: $out"; return 1; }
    grep -qF 'expected 1.600000s = source audio end 1.600000s - video origin 0.000000s' <<<"$out" \
        || { echo "source A/V tail was not the reference: $out"; return 1; }
}

t_batch_denoise_dvd_mpg() {
    local d; d=$(workdir batch_dvd_mpg interlaced_long.mpg chapters.ogm.txt)
    local source="$d/family_trimmed.mpg"
    local annotations="$d/family_trimmed.annotations"
    local output_dir="$d/output"
    local tool="$ROOT/video_processing/batch_denoise_dvd_mpg.sh"
    local out output before after

    mv -- "$d/interlaced_long.mpg" "$source"
    mkdir -p -- "$annotations" "$output_dir"
    cp -- "$d/chapters.ogm.txt" "$annotations/chapters.txt"
    printf '{"review_status":"REVIEWED"}\n' >"$annotations/chapter_seed_record.json"

    # Profile selection follows the probed average, not the filename. Extending
    # a copy sparsely raises size/duration above the 7 Mb/s test threshold
    # without spending time generating a second long fixture.
    cp -- "$source" "$d/family_high_trimmed.mpg"
    truncate -s 6000000 "$d/family_high_trimmed.mpg"
    mkdir -p -- "$d/family_high_trimmed.annotations"
    cp -- "$annotations/chapters.txt" "$d/family_high_trimmed.annotations/chapters.txt"
    cp -- "$annotations/chapter_seed_record.json" \
        "$d/family_high_trimmed.annotations/chapter_seed_record.json"
    out=$("$tool" --dry-run --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1) \
        || { echo "DVD MPG profile plan failed: $out"; return 1; }
    grep -A1 -F 'family_trimmed.mpg' <<<"$out" | grep -qF 'profile: balanced' \
        || { echo "ordinary DVD did not plan balanced: $out"; return 1; }
    grep -A1 -F 'family_high_trimmed.mpg' <<<"$out" | grep -qF 'profile: dvd_hq' \
        || { echo "high-bitrate DVD did not plan dvd_hq: $out"; return 1; }

    # --only narrows the plan to the named source, by stem, by file name or
    # by glob, and says what it selected; a name matching nothing is refused.
    local only
    for only in family_high_trimmed family_high_trimmed.mpg 'family_h*'; do
        out=$("$tool" --dry-run --only "$only" --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1) \
            || { echo "--only $only plan failed: $out"; return 1; }
        grep -qF "Selection       : --only $only  (1 of 2 files)" <<<"$out" \
            || { echo "--only $only did not report its selection: $out"; return 1; }
        grep -qF '[1/1] family_high_trimmed.mpg' <<<"$out" \
            || { echo "--only $only did not select the named file alone: $out"; return 1; }
        ! grep -qF 'family_trimmed.mpg' <<<"$out" \
            || { echo "--only $only still planned the other file: $out"; return 1; }
    done
    out=$("$tool" --dry-run --only nosuchtape --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); local only_rc=$?
    (( only_rc != 0 )) || { echo "--only with no match was accepted: $out"; return 1; }
    grep -qF -- '--only nosuchtape matched none of the 2 *_trimmed.mpg files' <<<"$out" \
        || { echo "unmatched --only was not explained: $out"; return 1; }
    rm -rf -- "$d/family_high_trimmed.mpg" "$d/family_high_trimmed.annotations"

    # Reading the plan on fd 3 must leave the terminal on stdin for the
    # underlying encoder's optional interactive confirmation.
    out=$(printf 'n\n' | script -qfec \
        "'$tool' --run-dir '$d/run' --output-dir '$output_dir' '$d'" /dev/null 2>&1); local interactive_rc=$?
    ! grep -qF 'standard input is not a terminal' <<<"$out" \
        || { echo "batch plan loop stole interactive stdin: $out"; return 1; }
    grep -qF 'Ready to encode? (y/n):' <<<"$out" \
        || { echo "interactive encoder confirmation was not reached: $out"; return 1; }
    (( interactive_rc != 0 )) \
        || { echo "declined interactive batch unexpectedly succeeded"; return 1; }

    out=$("$tool" --yes --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1) \
        || { echo "DVD MPG batch failed: $out"; return 1; }
    output=$(find "$output_dir" -maxdepth 1 -type f -name '*.mp4' -print -quit)
    [[ -n $output ]] || { echo "DVD MPG batch made no MP4"; return 1; }
    grep -qF 'profile: balanced' <<<"$out" \
        || { echo "ordinary DVD input did not select balanced: $out"; return 1; }
    grep -qF 'Chapter policy  : force and embed every reviewed chapter' <<<"$out" \
        || { echo "batch did not report the all-chapter keyframe policy"; return 1; }
    [[ $(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$output" | wc -l) -ge 1 ]] \
        || { echo "batch output has no embedded chapters"; return 1; }
    # The reviewed mark at 1.000 is player time from the MPG's container
    # start; the fixture's first frame is 10 ms after that (MP2 encoder
    # delay), so on the MP4's timeline the chapter belongs at 0.990. Embedding
    # the reviewed file verbatim would put it at 1.000, one third of a frame
    # late here and ten frames late on a recorder that opens its audio early.
    local embedded lead
    lead=$(ffprobe -v error -show_entries format=start_time -of csv=p=0 "$source")
    lead=$(awk -v fmt="$lead" -v v="$(ffprobe -v error -select_streams v:0 -show_entries stream=start_time -of default=nw=1:nk=1 "$source")" 'BEGIN { printf "%.3f", v - fmt }')
    embedded=$(ffprobe -v error -show_entries chapter=start_time -of csv=p=0 "$output" | sed -n '2p')
    awk -v e="$embedded" -v s="$lead" 'BEGIN { d = e - (1.0 - s); if (d < 0) d = -d; exit !(d <= 0.0015) }' \
        || { echo "embedded chapter at ${embedded}s, expected $(awk -v s="$lead" 'BEGIN { printf "%.3f", 1.0 - s }')s (1.000 moved onto the output timeline)"; return 1; }
    grep -R -qF '"status": "complete"' "$d/run/state/dvd_mpg_batch_records" \
        || { echo "batch did not write a completion record"; return 1; }
    grep -R -q '"chapters_applied": ".*/artifacts/.*\.chapters\.txt"' "$d/run/state/dvd_mpg_batch_records" \
        || { echo "completion record does not name the rebased chapter list"; return 1; }
    local run_log
    run_log=$(grep -Rl -m1 -F '[INFO] Complete, chaptered output:' \
        "$d/run/run.log" | head -1 || true)
    [[ -n $run_log ]] || { echo "batch did not retain a run log"; return 1; }

    before=$(sha256sum -- "$output")
    out=$("$tool" --yes --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1) \
        || { echo "DVD MPG batch resume failed: $out"; return 1; }
    after=$(sha256sum -- "$output")
    [[ $before == "$after" ]] || { echo "resume modified the completed output"; return 1; }
    grep -qF '] SKIP family_trimmed.mpg' <<<"$out" \
        || { echo "resume did not identify the completed input: $out"; return 1; }

    printf '{"review_status":"UNREVIEWED"}\n' >"$annotations/chapter_seed_record.json"
    out=$("$tool" --dry-run --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); local rc=$?
    (( rc != 0 )) || { echo "batch accepted an UNREVIEWED chapter record"; return 1; }
    grep -qF 'chapters are not REVIEWED' <<<"$out" \
        || { echo "UNREVIEWED refusal was unclear: $out"; return 1; }

    # Chapters marked on the MPG itself have no seed record: nothing was
    # seeded, so nothing waits for review.
    rm -- "$annotations/chapter_seed_record.json"
    out=$("$tool" --dry-run --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1) \
        || { echo "batch refused chapters marked on the MPG itself (no seed record): $out"; return 1; }
}

# The chapter remux rewrites the file enhance_video.sh verified, so the batch
# checks the chaptered file's audio again. That failure takes the batch's own
# verification-failure path: the stub below reports success, but the audio of
# `first` sits 0.3 s late; with --continue-on-failure it is kept as
# .unverified, recorded verification_failed and counted, `second` still runs,
# and the next run resumes verification of the kept file instead of encoding.
# Without the flag the batch stops, the file still kept as .unverified.
t_batch_denoise_defers_final_audio_failure() {
    local d; d=$(workdir batch_dvd_final_audio interlaced_long.mpg chapters.ogm.txt)
    local tool="$ROOT/video_processing/batch_denoise_dvd_mpg.sh"
    local output_dir="$d/output" stub="$d/enhance-stub" out rc stem
    mkdir -p -- "$output_dir"
    for stem in first second; do
        cp -- "$d/interlaced_long.mpg" "$d/${stem}_trimmed.mpg"
        mkdir -p -- "$d/${stem}_trimmed.annotations"
        cp -- "$d/chapters.ogm.txt" "$d/${stem}_trimmed.annotations/chapters.txt"
        printf '{"review_status":"REVIEWED"}\n' \
            >"$d/${stem}_trimmed.annotations/chapter_seed_record.json"
    done
    cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -eu
input=$1
shift
output_dir= verify_existing= run_dir= chapters=
printf '%s\n' "$input $*" >>"$TEST_STUB_LOG"
origin=$(ffprobe -v error -select_streams v:0 -show_entries frame=best_effort_timestamp_time \
    -read_intervals '%+#30' -of default=nw=1:nk=1 "$input" | grep -m1 -E '^[0-9]')
printf '  A/V start:  video %ss (first presented frame)\n' "$origin"
while (($#)); do
    case $1 in
        --output-dir) output_dir=$2; shift 2 ;;
        --verify-existing) verify_existing=$2; shift 2 ;;
        --run-dir) run_dir=$2; shift 2 ;;
        --chapter-keyframes) chapters=$2; shift 2 ;;
        *) shift ;;
    esac
done
stem=${input##*/}; stem=${stem%.*}
output=${verify_existing:-$output_dir/${stem}.mp4}
if [[ -z $verify_existing ]]; then
    late=0; [[ $stem != first_trimmed ]] || late=0.3
    ffmpeg -v error -y -i "$input" -itsoffset "$late" -i "$input" -map 0:v -map 1:a \
        -vf setpts=PTS-STARTPTS -c:v libx264 -preset ultrafast -c:a aac -f mp4 "$output"
fi
rebased="$run_dir/artifacts/$(basename -- "${output%.unverified}").chapters.txt"
mkdir -p -- "$run_dir/artifacts"
cp -- "$chapters" "$rebased"
printf '%s\n' "✅ Done! Output: $output" "   Chapters: $rebased"
STUB
    chmod +x "$stub"

    local stub_log="$d/stub.log"
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" "$tool" --yes \
        --continue-on-failure --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); rc=$?
    (( rc != 0 )) || { echo "a deferred final audio failure returned success: $out"; return 1; }
    grep -q '^\[ERROR\] A/V origin verification failed: audio starts at 0.29[0-9]*s, 29[0-9.]* ms after the picture' <<<"$out" \
        || { echo "the chaptered output's audio was not checked: $out"; return 1; }
    grep -qF 'verification failures deferred 1' <<<"$out" \
        || { echo "the failure was not deferred: $out"; return 1; }
    grep -qF 'Complete, chaptered output:' <<<"$out" && grep -q "second_trimmed.mp4" <<<"$out" \
        || { echo "the batch stopped before the second file: $out"; return 1; }
    [[ -f $output_dir/first_trimmed.mp4.unverified && ! -e $output_dir/first_trimmed.mp4 ]] \
        || { echo "the failed output was not kept as .unverified: $(ls "$output_dir")"; return 1; }
    python3 - "$d/run" "$output_dir/first_trimmed.mp4.unverified" <<'PY' || return 1
import json, pathlib, sys
run, kept = pathlib.Path(sys.argv[1]), sys.argv[2]
rows = {r["input"].rsplit("/", 1)[-1]: r for r in
        (json.loads(p.read_text()) for p in (run / "state/dvd_mpg_batch_records").glob("*.json"))}
first = rows["first_trimmed.mpg"]
assert first["status"] == "verification_failed" and first["output"] == kept, first
assert first["failed_check"] == "chaptered output audio", first
assert rows["second_trimmed.mpg"]["status"] == "complete", rows
PY

    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" "$tool" --yes \
        --continue-on-failure --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); rc=$?
    grep -q -- "first_trimmed.mpg .*--verify-existing $output_dir/first_trimmed.mp4.unverified" "$stub_log" \
        || { echo "the next run did not resume verification of the kept output: $(cat "$stub_log")"; return 1; }
    [[ $(grep -c '^.*first_trimmed.mpg' "$stub_log") -eq 2 ]] \
        || { echo "the kept output was encoded again: $(cat "$stub_log")"; return 1; }
    (( rc != 0 )) && [[ -f $output_dir/first_trimmed.mp4.unverified ]] \
        || { echo "the still-late output was accepted on recovery (exit $rc): $out"; return 1; }

    rm -rf -- "$d/run2" "$output_dir"; mkdir -p -- "$output_dir"
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" "$tool" --yes \
        --run-dir "$d/run2" --output-dir "$output_dir" "$d" 2>&1); rc=$?
    (( rc != 0 )) || { echo "the final audio failure was accepted without --continue-on-failure: $out"; return 1; }
    grep -qF "audio verification failed or could not complete; kept as: $output_dir/first_trimmed.mp4.unverified" <<<"$out" \
        || { echo "the stop does not name the kept file: $out"; return 1; }
    [[ -f $output_dir/first_trimmed.mp4.unverified && ! -e $output_dir/second_trimmed.mp4 ]] \
        || { echo "without --continue-on-failure the batch did not stop at the first file: $(ls "$output_dir")"; return 1; }
}

t_batch_denoise_defers_verification_failures() {
    local d; d=$(workdir batch_dvd_deferred interlaced_long.mpg chapters.ogm.txt)
    local tool="$ROOT/video_processing/batch_denoise_dvd_mpg.sh"
    local output_dir="$d/output" stub="$d/enhance-stub" out rc stem
    mkdir -p -- "$output_dir"
    for stem in first second; do
        cp -- "$d/interlaced_long.mpg" "$d/${stem}_trimmed.mpg"
        mkdir -p -- "$d/${stem}_trimmed.annotations"
        cp -- "$d/chapters.ogm.txt" "$d/${stem}_trimmed.annotations/chapters.txt"
        printf '{"review_status":"REVIEWED"}\n' \
            >"$d/${stem}_trimmed.annotations/chapter_seed_record.json"
    done
    cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -eu
input=$1
shift
output_dir=
verify_existing=
run_dir=
chapters=
printf '%s\n' "$input $*" >>"$TEST_STUB_LOG"
# The real tool reports where the source's first picture sits; the batch
# checks the chaptered output's audio against it.
origin=$(ffprobe -v error -select_streams v:0 -show_entries frame=best_effort_timestamp_time \
    -read_intervals '%+#30' -of default=nw=1:nk=1 "$input" | grep -m1 -E '^[0-9]')
printf '  A/V start:  video %ss (first presented frame)\n' "$origin"
while (($#)); do
    case $1 in
        --output-dir) output_dir=$2; shift 2 ;;
        --verify-existing) verify_existing=$2; shift 2 ;;
        --run-dir) run_dir=$2; shift 2 ;;
        --chapter-keyframes) chapters=$2; shift 2 ;;
        *) shift ;;
    esac
done
if [[ -n $verify_existing ]]; then
    # The real tool reports the reviewed marks rebased onto the output
    # timeline as a run artifact; the batch embeds that list.
    rebased="$run_dir/artifacts/$(basename -- "${verify_existing%.unverified}").chapters.txt"
    mkdir -p -- "$run_dir/artifacts"
    cp -- "$chapters" "$rebased"
    printf '%s\n' "✅ Done! Output: $verify_existing" "   Chapters: $rebased"
    exit 0
fi
stem=${input##*/}; stem=${stem%.*}
if [[ $stem == first_trimmed ]]; then
    printf '%s\n' '[ERROR] simulated encoder failure'
    exit 17
fi
preserved="$output_dir/${stem}.mp4.unverified"
ffmpeg -v error -y -i "$input" -c:v libx264 -c:a aac -f mp4 "$preserved"
printf '%s\n' "[PRESERVED] Validation did not complete; output renamed to: $preserved"
exit 1
STUB
    chmod +x "$stub"

    local stub_log="$d/stub.log"
    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" "$tool" --yes \
        --continue-on-failure --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); rc=$?
    (( rc != 0 )) || { echo "deferred failures returned success"; return 1; }
    grep -qF 'encoding failures deferred     1' <<<"$out" \
        || { echo "batch did not defer the encoding failure: $out"; return 1; }
    grep -qF 'verification failures deferred 1' <<<"$out" \
        || { echo "batch did not continue to the verification failure: $out"; return 1; }
    [[ $(find "$output_dir" -maxdepth 1 -name '*.unverified' | wc -l) -eq 1 ]] \
        || { echo "batch did not preserve the completed failed output"; return 1; }
    python3 - "$d/run/state/dvd_mpg_batch_records" <<'PY' || return 1
import json, pathlib, sys
rows=[json.loads(p.read_text()) for p in pathlib.Path(sys.argv[1]).glob("*.json")]
assert len(rows) == 2, rows
assert {r["status"] for r in rows} == {"encoding_failed", "verification_failed"}, rows
assert all(r.get("batch_log") for r in rows), rows
encoding = next(r for r in rows if r["status"] == "encoding_failed")
assert encoding["enhance_exit_status"] == 17, encoding
assert encoding["output"] is None, encoding
PY

    out=$(TEST_STUB_LOG="$stub_log" VIDEO_PRESERVATION_ENHANCE_VIDEO="$stub" "$tool" --yes \
        --continue-on-failure --run-dir "$d/run" --output-dir "$output_dir" "$d" 2>&1); rc=$?
    (( rc != 0 )) || { echo "remaining encoding failure unexpectedly returned success"; return 1; }
    grep -qF 'Recovered verified encode without re-encoding:' <<<"$out" \
        || { echo "batch did not recover preserved output: $out"; return 1; }
    [[ -z $(find "$output_dir" -maxdepth 1 -name '*.unverified' -print -quit) ]] \
        || { echo "recovered output retained .unverified suffix"; return 1; }
    python3 - "$d/run/state/dvd_mpg_batch_records" <<'PY' || return 1
import json, pathlib, sys
rows=[json.loads(p.read_text()) for p in pathlib.Path(sys.argv[1]).glob("*.json")]
assert {r["status"] for r in rows} == {"encoding_failed", "complete"}, rows
complete = next(r for r in rows if r["status"] == "complete")
assert pathlib.Path(complete["output"]).is_file(), complete
PY
    [[ $(grep -c -- '--verify-existing' "$stub_log") -eq 1 ]] \
        || { echo "preserved output was not verified exactly once"; return 1; }
}

t_batch_enhance_video_contracts() {
    local d
    d=$(workdir enhance_vhs_contracts ntsc.dv)
    local source="$d/ntsc.dv"
    local enhance="$ROOT/video_processing/enhance_video.sh"
    local wrapper="$ROOT/video_processing/batch_enhance_video.sh"
    local out rc

    # Non-interactive execution must refuse loudly unless consent is explicit.
    mkdir -p "$d/non_tty"
    out=$("$enhance" "$source" --test --output-dir "$d/non_tty" </dev/null 2>&1); rc=$?
    (( rc == 2 )) || { echo "non-TTY run exited $rc instead of 2: $out"; return 1; }
    grep -qF 'pass --yes' <<<"$out" \
        || { echo "non-TTY refusal did not explain --yes: $out"; return 1; }
    [[ -z $(find "$d/non_tty" -type f -print -quit) ]] \
        || { echo "non-TTY refusal created output"; return 1; }

    # The wrapper depends on enhance_video's documented exit 3 to count a
    # declined preflight as cancelled rather than failed.
    mkdir -p "$d/cancel"
    out=$(printf 'n' | script -qfec \
        "'$wrapper' --no-chapters --source-type vhs --scale 1 --frame-rate 30 --crf 23 --audio aac --output-dir '$d/cancel' '$source'" /dev/null 2>&1); rc=$?
    (( rc == 0 )) || { echo "wrapper cancellation exited $rc: $out"; return 1; }
    grep -qF 'Cancelled: 1' <<<"$out" \
        || { echo "wrapper did not classify exit 3 as cancellation: $out"; return 1; }
    [[ -z $(find "$d/cancel" -type f -print -quit) ]] \
        || { echo "cancelled preflight created output"; return 1; }

    # Explicit unattended consent exercises the AAC/MP4 settings contract.
    mkdir -p "$d/aac"
    out=$("$wrapper" --no-chapters --source-type vhs --scale 1 --frame-rate 30 --crf 23 --audio aac \
        --yes --output-dir "$d/aac" "$source" 2>&1); rc=$?
    (( rc == 0 )) || { echo "AAC encode failed: $out"; return 1; }
    local aac_output
    aac_output=$(find "$d/aac" -maxdepth 1 -type f -name '*.mp4' -print -quit)
    [[ -n $aac_output ]] || { echo "AAC settings did not create MP4"; return 1; }
    [[ $(vcodec "$aac_output") == h264 && $(astream "$aac_output") == aac,2 ]] \
        || { echo "output streams are not H.264/AAC stereo"; return 1; }
    [[ $(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of default=nw=1:nk=1 "$aac_output" | paste -sd x -) == 720x480 ]] \
        || { echo "--scale 1 did not retain native dimensions"; return 1; }
    grep -qF 'Full decode:   verified' <<<"$out" \
        || { echo "AAC run did not complete verification"; return 1; }
    grep -qF './dual_compare.sh --aligned \' <<<"$out" \
        || { echo "AAC run did not recommend the known-aligned comparison path"; return 1; }
    grep -qF "      \"$(realpath -- "$source")\" \\" <<<"$out" \
        || { echo "comparison command did not use the absolute source path: $out"; return 1; }

    # A signal while ffmpeg owns a newly created output means it is genuinely
    # partial and must be deleted rather than preserved as evidence.
    local tools="$d/signal-tools"
    mkdir -p "$tools" "$d/signal"
    cat >"$tools/ffmpeg" <<'STUB'
#!/usr/bin/env bash
output=${!#}
: >"$output"
kill -TERM "$PPID"
sleep 2
exit 143
STUB
    chmod +x "$tools/ffmpeg"
    out=$(PATH="$tools:$PATH" "$enhance" "$source" --yes --output-dir "$d/signal" 2>&1); rc=$?
    (( rc == 143 )) || { echo "signalled encode exited $rc: $out"; return 1; }
    grep -qF '[CLEANUP] Removing incomplete output:' <<<"$out" \
        || { echo "signal path did not report partial cleanup: $out"; return 1; }
    [[ -z $(find "$d/signal" -type f -print -quit) ]] \
        || { echo "signal path retained a partial output"; return 1; }

    # Once real ffmpeg succeeds, force the duration verifier to reject the
    # result. The completed encode must remain available under .unverified.
    mkdir -p "$d/validation-tools" "$d/validation"
    local real_ffprobe
    real_ffprobe=$(command -v ffprobe)
    cat >"$d/validation-tools/ffprobe" <<'STUB'
#!/usr/bin/env bash
args=" $* "
last=${!#}
if [[ $args == *' -select_streams v:0 '* && $args == *' -show_entries stream=duration '* \
        && $last == */validation/* ]]; then
    printf '999.000000\n'
else
    exec "$REAL_FFPROBE" "$@"
fi
STUB
    chmod +x "$d/validation-tools/ffprobe"
    out=$(REAL_FFPROBE="$real_ffprobe" PATH="$d/validation-tools:$PATH" \
        "$enhance" "$source" --test --yes --preset ultrafast \
        --output-dir "$d/validation" 2>&1); rc=$?
    (( rc != 0 )) || { echo "forced validation failure unexpectedly passed"; return 1; }
    grep -qF '[PRESERVED] Validation did not complete' <<<"$out" \
        || { echo "validation failure did not report preservation: $out"; return 1; }
    [[ -z $(find "$d/validation" -type f \( -name '*.mp4' -o -name '*.mkv' \) -print -quit) ]] \
        || { echo "validation failure retained a completed-looking output"; return 1; }
    local unverified
    unverified=$(find "$d/validation" -type f -name '*.unverified*' -print -quit)
    [[ -n $unverified ]] \
        || { echo "validation failure did not retain .unverified evidence"; return 1; }

    out=$("$enhance" "$source" --test --yes --preset ultrafast \
        --output-dir "$d/validation" --verify-existing "$unverified" 2>&1); rc=$?
    (( rc == 0 )) || { echo "resumed verification failed: $out"; return 1; }
    grep -qF 'Resuming verification without re-encoding:' <<<"$out" \
        || { echo "resumed verification did not identify no-encode path: $out"; return 1; }
    grep -qF 'Full decode:   verified' <<<"$out" \
        || { echo "resumed verification omitted full decode: $out"; return 1; }
}

printf '\nFunctional tests (%d; some encode video and take a while)\n\n' "$TOTAL"
# What every test's record shares, worked out once here: fixed_lines runs in
# a command substitution, where a value it caches is lost when it returns.
runner_hash >/dev/null
PYTHON_ENV=$(pr_python_lines)
run_test 'probe_video: progressive is detected'         ffprobe,python3,timeout  t_probe_progressive
run_test 'probe_video: MPEG-2 TFF is detected'          ffprobe,python3,timeout  t_probe_interlaced_tff
run_test 'probe_video: DV BFF is detected'              ffprobe,python3,timeout  t_probe_dv_bff
run_test 'dv_split: split is lossless and frame-exact'  cmp,ffprobe,stat,timeout,touch t_dv_split_lossless
run_test 'dv_trim: trims and retains the original'      ffmpeg,ffprobe,sha256sum,stat,timeout t_dv_trim_keeps_original
run_test 'extract_boundary_frames: exact, frame-aligned pts' awk,ffmpeg,ffprobe,sha256sum,timeout t_extract_boundary_frames
run_test 'compare_dv_data: identical files'             ffmpeg,ffprobe,timeout   t_compare_dv_identical
run_test 'compare_dv_data: differing files'             ffmpeg,ffprobe,timeout   t_compare_dv_different
run_test 'DV readers refuse video that is not DV'   ffmpeg,ffprobe,python3,timeout t_dv_readers_refuse_non_dv
run_test 'verify_dv_against_avi: complete copies only'  dd,ffmpeg,ffprobe,python3,stat t_verify_dv_against_avi
run_test 'audit_dv_audio.sh --drift: offset of a continuous track' ffmpeg,ffprobe,python3 t_audit_dv_audio_drift
run_test 'compare_encoded_streams: identical files'     ffmpeg,ffprobe,timeout   t_compare_streams_identical
run_test 'compare_encoded_streams: re-encoded copy'     ffmpeg,ffprobe           t_compare_streams_reencoded
run_test 'compare_dv_frame_bytes: identical files'      timeout                  t_compare_dv_frame_bytes_identical
run_test 'compare_dv_frame_bytes: differing frames'     python3,timeout          t_compare_dv_frame_bytes_differing
run_test 'compare_dv_frame_bytes: unequal lengths'      timeout                  t_compare_dv_frame_bytes_length
run_test 'compare_reencode: window around a repair'   ffmpeg,ffprobe,mediainfo,python3,script,timeout t_compare_reencode_window
run_test 'enhance_video: 40 ms audio shortfall rejected' ffmpeg,ffprobe           t_enhance_video_av_shortfall_rejected
run_test 'enhance_video: audio aligned to the first frame' ffmpeg,ffprobe         t_enhance_video_audio_origin
run_test 'enhance_video: test clip of early or late audio' ffmpeg,ffprobe        t_enhance_video_test_clip_audio_offset
run_test 'profiles: every filter chain runs on this FFmpeg' ffmpeg           t_profile_chains_run
run_test 'objective report: reference chain is the hi8dv profile' sed  t_objective_report_reference_chain
run_test 'enhance_video: cancel removes unused run'     ffmpeg,ffprobe,script,timeout t_enhance_video_cancel_removes_run
run_test 'batch_enhance_video: cancel removes unused run' ffmpeg,ffprobe,script,timeout t_batch_enhance_cancel_removes_run
run_test 'examples/enhance_hi8_tape: fixed command'      timeout                  t_examples_enhance_hi8_tape_command
run_test 'examples/enhance_tape_distribution: plan'     timeout                  t_examples_enhance_tape_distribution_plan
run_test 'examples/enhance_tape_distribution: the same command again' MP4Box,ffmpeg,ffprobe,python3 t_examples_enhance_tape_distribution_rerun
run_test 'examples/enhance_tape_distribution: default captures' python3 t_examples_enhance_tape_distribution_default_sources
run_test 'examples/enhance_tape_distribution: an encode that failed a check' MP4Box,ffmpeg,ffprobe,python3 t_examples_enhance_tape_distribution_kept_encode
run_test 'examples/enhance_tape_distribution: output in the filing folder' MP4Box,ffmpeg,ffprobe,python3 t_examples_enhance_tape_distribution_filing_folder_output
run_test 'audio alignment: known impulse offset and sign' ffmpeg,ffprobe,python3 t_find_audio_offset_impulse
run_test 'dropout detection: flash/blank and controls'    ffmpeg,ffprobe,python3 t_dropout_yavg_matrix
run_test 'dropout detection: YDIF spike/run and guards'   ffmpeg,ffprobe,python3 t_dropout_ydif_matrix
run_test 'dropout detection: row-band transient and gates' ffmpeg,ffprobe,python3 t_dropout_row_band_matrix
run_test 'dropout detection: row-spatial sobel gate' awk,ffmpeg,ffprobe,python3 t_dropout_row_spatial_matrix
run_test 'dropout detection: field-disparity one-field defect' ffmpeg,ffprobe,python3 t_dropout_field_disparity_matrix
run_test 'dropout detection: per-line single-field defects' ffmpeg,ffprobe,python3 t_dropout_line_matrix
run_test 'dropout detection: series export and timestamps' ffmpeg,ffprobe,python3 t_dropout_series_export
run_test 'dropout classification against the DVD'         ffmpeg,ffprobe,python3 t_dropout_classify_against_dvd
run_test 'MPG seeding: marks beyond the MPG duration warn' awk,ffprobe,python3,timeout t_seed_mpg_duration_warning
run_test 'MPG seeding: marks moved through the alignment' ffmpeg,ffprobe,python3,stat,timeout t_seed_mpg_through_alignment
run_test 'CLI values are data, not interpreter code' awk,ffmpeg,ffprobe,python3,timeout t_cli_values_are_not_program_text
run_test 'render comparison: CLI values are not code' ffmpeg,ffprobe,python3,timeout t_render_comparison_cli_is_not_code
run_test 'blink: a leading-zero count is not source' ffmpeg,ffprobe,python3,timeout t_leading_zero_count_is_not_source
run_test 'blink: numeric options are data, not code' awk,ffmpeg,ffprobe,python3,timeout t_blink_numeric_options_are_not_code
run_test 'parse_time: components are data, not code' awk,python3 t_parse_time_components_are_not_code
run_test 'find_peak: scraped values are data, not code' awk,python3,timeout t_find_peak_scraped_value_is_data
run_test 'view_dropout: positionals are not code' awk,ffmpeg,ffprobe,python3,timeout t_view_dropout_positionals_are_not_code
run_test 'comparison tools: single-dimension matrix'    ffmpeg,ffprobe,mkvpropedit,timeout t_comparison_dimension_matrix
run_test 'render comparison: side-by-side and wipe'     ffmpeg,ffprobe,python3,timeout t_render_comparison_layouts
run_test 'blink comparison: artifacts and survey orchestration' cmp,ffmpeg,ffprobe,python3,timeout t_blink_comparison_workflows
run_test 'blink: mixed frame rates share one clock' cmp,ffmpeg,ffprobe,python3,timeout t_blink_mixed_frame_rates
run_test 'blink: the centre pair is the one Save Offset records' ffmpeg,ffprobe,python3,timeout t_blink_centre_pair_is_the_saved_one
run_test 'blink: near the start of a file both strips keep the centre pair' ffmpeg,ffprobe,python3,timeout t_blink_near_a_files_start_keeps_the_centre_pair
run_test 'alignment audits: coverage and dependency handling' ffmpeg,python3,stat t_alignment_audit_tools
run_test 'alignment audits: read-only visual check' ffmpeg,python3,sha256sum t_alignment_visual_audit
run_test 'translated chapter cuts: paired MPG/DV audit' ffmpeg,ffprobe,python3,sha256sum t_translated_chapter_cut_audit
run_test 'translated chapter cuts: nothing flagged is still reviewed' ffmpeg,ffprobe,python3 t_review_marks_nothing_flagged
run_test 'MPG chapters: placed from measured cuts and pictures' ffmpeg,ffprobe,python3 t_mpg_chapter_placement
run_test 'MPG chapters: same-stem records audited apart'   ffmpeg,ffprobe,python3 t_mpg_chapter_audit_same_stem
run_test 'MPG chapters: apply rebases to the first picture' MP4Box,ffmpeg,ffprobe,python3 t_mpg_chapter_apply_rebase
run_test 'dual viewers: roles, offset, and launch contract' ffmpeg,ffprobe,python3,script,timeout t_dual_viewer_orchestration
run_test 'dual_compare: reversed inputs reuse the session' ffmpeg,ffprobe,python3,script,timeout t_dual_compare_reversed_session_offer
run_test 'dual_compare: un-indexed right input is offered a swap' ffmpeg,ffprobe,python3,script,timeout t_dual_compare_unindexed_right_offer
run_test 'dual_compare: a session starts from the sidecar alignment' ffmpeg,ffprobe,python3,script,timeout t_dual_compare_starts_from_the_sidecar
run_test 'dual_compare: --aligned saves only when asked' ffmpeg,ffprobe,python3,script,socat,timeout t_dual_compare_aligned_saves_only_when_asked
run_test 'dual_compare: diff quit and window close save the final position' ffmpeg,ffprobe,python3,texlua,script,timeout t_dual_diff_stop_positions
run_test 'dual_compare: interrupted and failed saves retain calibrations' ffmpeg,ffprobe,python3,script,setsid,socat,timeout t_dual_compare_session_recovery
run_test 'dual_compare: --no-save skips ISO and index prompts' ffmpeg,ffprobe,python3,timeout t_dual_compare_no_save_prompts
run_test 'convert_vhs_dv: linked source passes frame verification' ffmpeg,ffprobe,python3,sha256sum,stat,timeout t_convert_vhs_dv_symlink_source
run_test 'dv_annotate: a session starts from the sidecar alignment' ffmpeg,ffprobe,python3,timeout t_dv_annotate_starts_from_the_sidecar
run_test 'dv_annotate: one DV opens one window and marks its timeline' ffmpeg,ffprobe,python3,texlua,timeout t_dv_annotate_one_dv
run_test 'dv_annotate: one input refuses what needs a second video' python3,timeout t_dv_annotate_one_input_refusals
run_test 'sony by-day: timestamp links and conflicts'      exiftool,realpath,timeout t_sony_by_day_links
run_test 'daily DV: recursive grouping by recorded day' ffmpeg,ffprobe,python3,timeout t_daily_dv_recursive_grouping
run_test 'daily DV: capture-script filenames' ffmpeg,ffprobe,python3,timeout t_daily_dv_capture_names
run_test 'daily DV: encode and independent verification'    ffmpeg,ffprobe,python3,sha256sum,timeout t_daily_dv_encode_and_check
run_test 'daily DV: every clip starts on a keyframe' ffmpeg,ffprobe,python3,timeout t_daily_dv_clip_keyframes
run_test 'daily DV: a failed check cleans up after itself' ffmpeg,ffprobe,python3,timeout t_daily_dv_cleanup_after_failure
run_test 'daily DV: audio comes from embedded DV frames'     ffmpeg,ffprobe,python3,timeout t_daily_dv_uses_embedded_audio
run_test 'daily DV: layout agreement within a day' ffmpeg,ffprobe,python3,timeout t_daily_dv_layout_agreement
run_test 'daily AVCHD: recursive grouping by recorded day' ffmpeg,ffprobe,python3,exiftool,timeout t_daily_avchd_recursive_grouping
run_test 'daily AVCHD: encode and independent verification' ffmpeg,ffprobe,python3,sha256sum,timeout t_daily_avchd_encode_and_check
run_test 'daily AVCHD: colour labelled, not converted' ffmpeg,ffprobe,python3,timeout t_daily_avchd_colour_labelled
run_test 'daily sweep: plan, resume, and interrupted day' setsid,timeout t_build_daily_distributions
run_test 'daily sweep: a failed command leaves the log whole' pgrep,timeout t_build_daily_distributions_failure_cleanup
run_test 'batch enhancement: AAC, consent, and recovery' bc,ffmpeg,ffprobe,realpath,script,timeout t_batch_enhance_video_contracts
run_test 'enhance_video: reviewed chapters force keyframes' ffmpeg,ffprobe,bc t_enhance_video_chapter_keyframes
run_test 'enhance_video: a short source audio tail is kept' ffmpeg,ffprobe,bc t_enhance_video_short_audio_tail
run_test 'DVD MPG batch: chaptered output and resume' MP4Box,ffmpeg,ffprobe,bc,python3,script,sha256sum,truncate t_batch_denoise_dvd_mpg
run_test 'DVD MPG batch: defer encoding and verification failures' ffmpeg,ffprobe,python3,sha256sum t_batch_denoise_defers_verification_failures
run_test 'DVD MPG batch: defer a chaptered output audio failure' MP4Box,ffmpeg,ffprobe,python3,sha256sum t_batch_denoise_defers_final_audio_failure
run_test 'Sony contact sheets: selection and idempotence'   convert,ffmpeg,ffprobe,identify,montage,sha256sum,timeout t_sony_contact_sheets
run_test 'FireWire capture: tape and passthrough contracts'  bc,ffprobe,gawk,ps,script,stdbuf,timeout t_firewire_capture_contracts
run_test 'capture progress: dropout localisation survives'  bc,ffprobe,gawk,stdbuf,timeout t_capture_progress_reporting
run_test 'capture autosplit: progress across segment boundaries' bc,ffprobe,gawk,stdbuf,timeout t_capture_autosplit_segments
run_test 'Hauppauge capture: controls, archive, and monitor'  ps,script,timeout t_hauppauge_capture_contracts
run_test 'dvd_trim: trims across GOP boundaries'        ffmpeg,ffprobe,gawk,timeout t_dvd_trim_multi_gop
run_test 'dvd_trim: boundary-mode matrix'                ffmpeg,ffprobe,gawk,python3,sha256sum,timeout t_dvd_trim_boundary_matrix
run_test 'dvd_trim: seam keeps every frame once' awk,ffmpeg,ffprobe,python3,sha256sum,timeout t_dvd_trim_seam_frame_exact
run_test 'MPG chapters: reviewed range extraction'       ffmpeg,ffprobe,gawk,python3,realpath,sha256sum t_extract_mpg_chapter_range
run_test 'lossless_remux: MKV to MP4 without re-encode' MP4Box,ffmpeg,ffprobe,mkvmerge,python3,timeout t_lossless_remux_preserves_streams
run_test 'lossless_remux: pixel aspect in box and header' MP4Box,ffmpeg,ffprobe,mkvmerge,mkvpropedit,python3,timeout t_lossless_remux_pixel_aspect
run_test 'convert_chaptered_container: MP4 pixel aspect and chapters' MP4Box,ffmpeg,ffprobe,mkvextract,mkvmerge,mkvpropedit,python3,timeout t_convert_chaptered_container_pixel_aspect
run_test 'convert_aac: video preserved, audio to AAC'   ffmpeg,ffprobe,timeout   t_convert_aac_preserves_video
run_test 'encode_distribution_copy: full stream contract' ffmpeg,ffprobe,python3,timeout t_distribution_copy_is_compatible
run_test 'encode_distribution_copy: preserve source colour metadata' ffmpeg,ffprobe,python3,timeout t_distribution_copy_colorimetry
run_test 'encode_distribution_copy: MKV source needs mkvmerge' ffmpeg,ffprobe,python3,timeout t_distribution_copy_needs_mkvmerge_for_mkv
run_test 'chapters: write/read round trip, streams intact' ffmpeg,ffprobe,mkvpropedit,mediainfo,python3 t_chapter_round_trip
run_test 'chapters: reject ambiguous standalone lists' ffprobe,python3,sha256sum t_chapter_input_validation
run_test 'chapters: refuse timestamps outside the media' ffmpeg,ffprobe,mkvpropedit,python3,sha256sum,stat,xxhsum,zenity t_chapter_bounds_validation
run_test 'daily chapters: edit in place, no sidecars' MP4Box,ffmpeg,ffprobe,flock,python3,sha256sum,timeout t_daily_chapters_edit_in_place
run_test 'chapters: padded titles are trimmed for every writer' MP4Box,ffmpeg,ffprobe,flock,mkvpropedit,python3,timeout t_daily_chapters_title_whitespace_round_trip
run_test 'daily chapters: recovery survives SIGKILL' MP4Box,ffmpeg,ffprobe,flock,pkill,python3,sha256sum,timeout t_daily_chapters_recovery_survives_sigkill
run_test 'daily chapters: an active session is not abandoned' MP4Box,ffmpeg,ffprobe,flock,pkill,python3,sha256sum,timeout t_daily_chapters_active_session_is_not_abandoned
run_test 'daily chapters: parallel MP4/MKV recoveries' MP4Box,ffmpeg,ffprobe,flock,mkvpropedit,pkill,python3,sha256sum,timeout t_daily_chapters_parallel_container_recoveries
run_test 'daily chapters: no recovery claimed before a session' MP4Box,ffmpeg,ffprobe,flock,python3,timeout t_daily_chapters_no_recovery_before_session
run_test 'daily chapters: a failure in a live session keeps the recovery' MP4Box,ffmpeg,ffprobe,flock,python3,timeout t_daily_chapters_failure_in_live_session
run_test 'batch tools ignore pending chapter recoveries' ffmpeg,ffprobe,python3,timeout,zenity t_recovery_artifacts_ignored_by_batch_tools
run_test 'chapter viewer: deferred application suppresses prompt' ffprobe,python3,script,sha256sum,timeout t_viewer_defer_apply
run_test 'daily chapters: compare, transfer, and refusals' MP4Box,ffmpeg,ffprobe,mkvpropedit,python3,sha256sum,timeout t_daily_chapters_copy_compare
run_test 'daily chapters: streams preserved and reported' MP4Box,ffmpeg,ffprobe,python3,sha256sum,timeout t_daily_chapters_streams_preserved
run_test 'fix_sar: metadata-only, idempotent'           ffmpeg,ffprobe,mkvpropedit,mkvmerge,python3 t_fix_sar_metadata_only
run_test 'fix_sar: MP4 box and H.264 header, streams kept' MP4Box,ffmpeg,ffprobe,mkvmerge,mkvpropedit,python3,sha256sum t_fix_sar_mp4_both_tags
run_test 'read_offset: the offset grammar is finite decimal' awk t_read_offset_grammar
run_test 'dual_compare offset model: helper rules' awk,python3 t_dual_offset_model_helper
run_test 'dual_compare offset model: Lua mirrors helper' awk,python3,texlua t_dual_offset_model_lua_mirrors_helper
run_test 'alignment json: labels and paths are data, not code' ffmpeg,ffprobe,python3,timeout t_alignment_json_values_are_data
run_test 'dvd_transcode: bitrate advisory fires on both sides' awk,ffmpeg,ffprobe,timeout t_dvd_transcode_bitrate_advisory
run_test 'dvd_transcode: defaults, profile cadence and conflicts' bc,ffmpeg,ffprobe,python3 t_dvd_transcode_profile_cadence
run_test 'dvd_transcode: safe output publication' bc,cmp,ffmpeg,ffprobe,mkvmerge,python3,stat t_dvd_transcode_publication
run_test 'dvd_transcode: test clip of early or late audio' ffmpeg,ffprobe     t_dvd_transcode_test_clip_audio_offset
run_test 'dvd tools: audio aligned to the first frame' ffmpeg,ffprobe,python3     t_dvd_tools_audio_origin
run_test 'DV frame counts survive conversion and trimming' ffmpeg,ffprobe,gawk,stat,timeout t_dv_frame_count_integrity
run_test 'DV packets survive AVI extraction unchanged'  cmp,dd,ffmpeg,ffprobe,gawk,python3,sha256sum,stat,timeout t_dv_packets_survive_extraction
run_test 'dv_replace_frames: only the named frame changes' dd,python3,sha256sum,stat t_dv_replace_frames_exact
run_test 'dv_replace_frames: boundaries, modes, and refusals' ffmpeg,ffprobe,python3,dd,sha256sum t_dv_replace_frames_edges
run_test 'dv_replace_frames.sh: mapping, refusals, publication' dd,ffmpeg,ffprobe,python3,realpath,sha256sum,stat,timeout t_dv_replace_frames_wrapper
run_test 'chapter snap: NTSC boundaries and bad rows'   python3                  t_chapter_snap_boundaries
run_test 'chapters: published files are deliberately readable' MP4Box,ffmpeg,ffprobe,python3,sha256sum,stat,xxhsum t_chapter_publication_mode
run_test 'dvd_extract: reject bad audio before publication' ffmpeg,ffprobe,python3,setsid t_dvd_audio_rejection
run_test 'dvd_extract: audio index mapping and title rows' du,ffmpeg,ffprobe,gawk,setsid,timeout,xxhsum t_dvd_extract_audio_and_titles
run_test 'dvd_extract: awkward disc and output paths' du,ffmpeg,ffprobe,gawk,setsid,timeout,xxhsum t_dvd_extract_hostile_paths
run_test 'dvd_extract: chapter pruning and tied titles' du,ffmpeg,ffprobe,gawk,setsid,timeout,xxhsum t_dvd_extract_chapter_pruning
run_test 'dvd_extract: a recorder chapter grid is dropped' du,ffmpeg,ffprobe,gawk,setsid,timeout,xxhsum t_dvd_extract_recorder_grid
run_test 'dvd_repair_timestamps: repair, provenance, refusal' bc,ffmpeg,ffprobe,gawk,sha256sum,stat t_dvd_repair_timestamps
run_test 'timestamp reset: detection, repair, acceptance' awk,ffmpeg,ffprobe,setsid,stat,timeout t_timestamp_reset_detect_and_repair
run_test 'DVD authoring: real ISO structure and streams' awk,bc,dvdauthor,ffmpeg,ffprobe,genisoimage,isoinfo,lsdvd,sha256sum,timeout t_dvd_authoring_iso
run_test 'DVD re-authoring: chapters replaced, streams intact' awk,bc,bsdtar,dvdauthor,ffmpeg,ffprobe,genisoimage,isoinfo,lsdvd,sha256sum,timeout t_dvd_reauthor_iso
run_test 'DVD burn: exact writer invocation, no drive touched' timeout t_dvd_burn_invocation
run_test 'DVD verify: image-bounded read and mismatch' md5sum,stat,timeout t_dvd_verify_comparison
run_test 'DVD authoring: failure cleanup and overwrite refusal' bc,dvdauthor,ffmpeg,ffprobe,genisoimage,sha256sum,stat,timeout t_dvd_authoring_failure_cleanup
run_test 'dvd_extract: verify decode, stalls, and corruption' du,ffmpeg,ffprobe,gawk,setsid,stat,timeout,xxhsum t_dvd_extract_verify_matrix
run_test 'dvd_extract: implied-bitrate sanity and inconclusive VOBs' bc,ffmpeg,ffprobe,gawk t_dvd_extract_bitrate_sanity
run_test 'dvd_remove_segment: duration, keyframe, streams' ffmpeg,ffprobe,python3,sha256sum,timeout t_dvd_remove_segment
run_test 'dvd_remove_segment: the right content is removed' ffmpeg,ffprobe,python3,sha256sum,timeout t_dvd_remove_segment_content
run_test 'dvd_remove_segment: every kept frame exactly once' awk,ffmpeg,ffprobe,python3,timeout t_dvd_remove_segment_frame_exact
run_test 'dvd_remove_segment: MPEG-PS refused up front' ffprobe,sha256sum,timeout t_dvd_remove_segment_refuses_mpeg_ps
run_test 'extract_chapter_range: rebased chapters, clean copy' MP4Box,ffmpeg,ffprobe,python3,sha256sum t_extract_chapter_range
run_test 'chapter index: compact standalone viewing report' MP4Box,ffmpeg,ffprobe,grep,python3 t_generate_video_chapter_index
run_test 'extract_chapter_range: discontinuous ranges retain chapters' MP4Box,ffmpeg,ffprobe,python3,sha256sum t_extract_chapter_ranges_discontinuous
run_test 'extract_chapter_range: snap direction and refusals' MP4Box,ffmpeg,ffprobe,python3,sha256sum t_extract_chapter_range_choices
run_test 'check_capture_alignment: screen vs exhaustive scan' ffmpeg,ffprobe,python3,dd t_capture_alignment_modes
run_test 'render_dropped_frames: complete evidence or refusal' dd,ffmpeg,ffprobe,python3 t_render_dropped_frames_contract
run_test 'compare_dv_content: same recording vs real difference' ffmpeg,ffprobe,python3,stat t_compare_dv_content_contract
run_test 'extract_chapter_range: forward snap never crosses back' MP4Box,ffmpeg,ffprobe,sha256sum t_extract_chapter_range_boundary
run_test 'extract_chapter_range: start checked by content, MP4 only' MP4Box,ffmpeg,ffprobe,python3 t_extract_chapter_range_seek
run_test 'PSNRf: dips found with seekable timestamps' awk,ffmpeg,ffprobe,timeout t_psnrf_field_analysis
run_test 'PSNRf: unavailable analysis degrades to N/A' ffmpeg,ffprobe t_psnrf_unavailable_degrades
run_test 'audit_dv_conversion: match, differ, truncation, pairing' ffmpeg,ffprobe t_audit_dv_conversion
run_test 'audit_dv_conversion: capture log matching' ffmpeg,ffprobe t_audit_dv_conversion_logs
run_test 'audit_dv_conversion: PAL frame size' ffmpeg,ffprobe,stat t_audit_dv_conversion_pal

# ------------------------------------------------------------------------------
# Values reaching an interpreter as DATA, not as program text.
#
# The timecode and frame-rate helpers are the shape the interpolation audit was
# about: a caller's value pasted into a `python3 -c` or `awk` program, where a
# tape label, a prompted offset or a container's own frame rate became source
# the interpreter then ran. Each is now passed as an argument.
#
# The test asserts the two halves that matter together. A helper that stopped
# executing its input but also stopped producing the right answer would pass a
# safety check alone; one that still formats correctly proves nothing about the
# payload. So every helper is asked for a real answer AND handed a payload.
#
# Malformed CONTAINER metadata is the same question asked of a value nobody
# typed: ffprobe reports "N/A" for a stream it cannot read, and the old form
# made that a syntax error inside the program. It must now be an ordinary
# failed conversion -- non-zero, no output, and nothing executed.
# ------------------------------------------------------------------------------
t_interpreter_values_are_data() {
    local d; d=$(workdir interpreter_values)
    local failures=()

    # Extract one shell function from a tool and run it in its own shell.
    helper() {
        local src=$1 fn=$2; shift 2
        bash -c '
            eval "$(awk "
                /^[[:space:]]*'"$fn"'\(\)[[:space:]]*\{/ { grab = 1; depth = 0 }
                grab {
                    print
                    depth += gsub(/\{/, \"{\")
                    depth -= gsub(/\}/, \"}\")
                    if (depth <= 0) grab = 0
                }" "$1")"
            declare -F '"$fn"' >/dev/null || { echo UNEXTRACTABLE; exit 3; }
            shift
            '"$fn"' "$@"
        ' _ "$src" "$@" 2>&1
        printf 'rc=%s\n' "$?"
    }

    local out
    # A payload that announces itself if any interpreter ever runs it. The awk
    # helpers would run system(), the python ones os.system(), if the value
    # were still program text.
    # -x throughout: a failing conversion prints the payload back inside its
    # own error message, so a substring match would report every correctly
    # REJECTED value as an execution. Only a line that is exactly the marker
    # means echo actually ran.
    local awk_payload='0; system("echo PWNED")'
    local py_payload="0'); import os; os.system('echo PWNED'); float('0"

    # --- seconds_to_hms: awk, two copies -------------------------------------
    local tool
    for tool in "$ROOT/dvd_preservation/dvd_remove_segment.sh" \
                "$ROOT/dvd_preservation/dvd_rescue_encode.sh"; do
        [[ -f $tool ]] || { failures+=("missing tool: $tool"); continue; }
        out=$(helper "$tool" seconds_to_hms 3661.5)
        # awk printf writes no trailing newline, so rc= lands on this line too.
        [[ $out == 01:01:01.500* ]] \
            || failures+=("${tool##*/} seconds_to_hms lost its formatting: $out")
        out=$(helper "$tool" seconds_to_hms "$awk_payload")
        grep -qx PWNED <<<"$out" \
            && failures+=("${tool##*/} seconds_to_hms still executes its argument")
    done

    # --- format_tc: python, two copies ---------------------------------------
    for tool in "$ROOT/compare/dual_compare.sh" "$ROOT/dv/dv_annotate.sh"; do
        [[ -f $tool ]] || { failures+=("missing tool: $tool"); continue; }
        out=$(helper "$tool" format_tc 3661.5)
        grep -q '^01:01:01.500$' <<<"$out" \
            || failures+=("${tool##*/} format_tc lost its formatting: $out")
        out=$(helper "$tool" format_tc "$py_payload")
        grep -qx PWNED <<<"$out" \
            && failures+=("${tool##*/} format_tc still executes its argument")
        grep -qx 'rc=0' <<<"$out" \
            && failures+=("${tool##*/} format_tc accepted a non-numeric argument")
    done

    # --- fps_to_float: python, container metadata ----------------------------
    tool="$ROOT/compare/blink_compare.sh"
    if [[ -f $tool ]]; then
        out=$(helper "$tool" fps_to_float 30000/1001)
        grep -q '^29.970030$' <<<"$out" \
            || failures+=("fps_to_float lost its precision: $out")
        # What ffprobe reports for a stream it cannot read. The old form made
        # this a syntax error inside the program; it must now simply fail.
        out=$(helper "$tool" fps_to_float 'N/A')
        grep -qx 'rc=0' <<<"$out" \
            && failures+=("fps_to_float accepted N/A as a frame rate: $out")
        grep -qx PWNED <<<"$out" \
            && failures+=("fps_to_float still executes its argument")
        out=$(helper "$tool" fps_to_float "$py_payload")
        grep -qx PWNED <<<"$out" \
            && failures+=("fps_to_float still executes a payload")
    else
        failures+=("missing tool: $tool")
    fi

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}


# ------------------------------------------------------------------------------
# An unreadable probe result is an absence, not a zero.
#
# Passing values with `awk -v` closed the code-execution hole, but it changed
# what an unusable value MEANS. Interpolated, an empty or "N/A" duration made
# the awk program malformed and the site failed loudly. Passed with -v it is a
# strnum worth 0 -- silent, and plausible. Three consequential decisions were
# reachable that way, and each is checked here against a pass-through ffprobe
# stub that reports "N/A" for one specific probe and defers everything else to
# the real binary:
#
#   - the trailing content decision in dvd_remove_segment.sh, where a zero
#     source duration made the final kept segment look empty and DROPPED it;
#   - that tool's duration verification, where two unreadable durations agree
#     with each other and reported [OK] having compared nothing;
#   - dvd_transcode.sh's disk-space check, where an unsizable encode estimates
#     0 bytes, and 0 always fits.
#
# Each assertion is paired: the documented unavailable path must appear AND the
# pass it replaced must not. Checking only for the new message would still pass
# if the tool printed both.
# ------------------------------------------------------------------------------
t_unusable_metadata_is_not_zero() {
    local d; d=$(workdir unusable_meta progressive.mp4 interlaced.mpg)
    mkdir -p "$d/bin"
    local failures=()
    # Resolved BEFORE the stub is on PATH. Resolved after, `command -v ffprobe`
    # finds the stub, the stub execs itself, and the tool hangs in a fork loop
    # with no diagnostic -- which is exactly what happened while writing this.
    local real_ffprobe; real_ffprobe=$(command -v ffprobe) \
        || { echo "ffprobe not found"; return 1; }

    # Reports N/A for one probe against one target and passes everything else
    # through, so each tool behaves normally apart from the single unreadable
    # value under test.
    cat >"$d/bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
target=${@: -1}
for argument in "$@"; do
    if [[ $argument == *"$FAKE_ENTRY"* && $target == *$FAKE_TARGET* ]]; then
        printf 'N/A\n'
        exit 0
    fi
done
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$d/bin/ffprobe"

    probe_run() {  # probe_run <entry> <target> <stdin> <timeout> <tool> [args...]
        local entry=$1 target=$2 feed=$3 limit=$4; shift 4
        printf '%s' "$feed" | ( cd "$d" && PATH="$d/bin:$PATH" \
            REAL_FFPROBE="$real_ffprobe" FAKE_ENTRY="$entry" \
            FAKE_TARGET="$target" timeout "$limit" "$@" 2>&1 )
    }

    local out tool="$ROOT/dvd_preservation/dvd_remove_segment.sh"

    # --- 1. an unreadable SOURCE duration must not drop trailing content -----
    out=$(probe_run 'format=duration' 'progressive.mp4' '' 300 \
        "$tool" -o "$d/out1.mp4" --crf 20 --preset ultrafast \
        "$d/progressive.mp4" 0.5 1.0)
    grep -q 'Could not read the source duration' <<<"$out" \
        || failures+=("an unreadable source duration was not refused")
    grep -q 'Final kept segment is empty' <<<"$out" \
        && failures+=("the trailing segment was declared empty on no information")

    # --- 2. an unreadable KEPT segment duration must not read as an empty cut -
    out=$(probe_run 'format=duration' '.dvd_remove_segment_K' '' 300 \
        "$tool" -o "$d/out2.mp4" --crf 20 --preset ultrafast \
        "$d/progressive.mp4" 0.5 1.0)
    grep -q 'Could not read the duration of at least one kept segment' <<<"$out" \
        || failures+=("an unreadable kept-segment duration was not refused")
    # The refusal it used to give blamed the cut position for a measurement
    # failure, sending the operator to re-check a cut_end that was correct.
    grep -q 'appears to be at' <<<"$out" \
        && failures+=("an unreadable duration was misreported as a bad cut_end")

    # --- 3. an unreadable REMOVED duration must not verify the removed total --
    out=$(probe_run 'format=duration' '.dvd_remove_segment_R' '' 300 \
        "$tool" -o "$d/out3.mp4" --crf 20 --preset ultrafast \
        "$d/progressive.mp4" 0.5 1.0)
    grep -q 'Removed-duration check could NOT run' <<<"$out" \
        || failures+=("an unreadable removed-segment duration was not reported")
    # Only the removed total is unknown here, so the delivered duration must
    # still be checked normally rather than swept into the same doubt.
    grep -q 'Duration could NOT be verified' <<<"$out" \
        && failures+=("an unreadable removed duration wrongly voided the output check")

    # --- 4. an unsizable encode must not pass the disk-space check -----------
    # 'y' rather than 'n': the space check sits AFTER the confirmation prompt,
    # so declining never reaches it.
    out=$(probe_run 'format=bit_rate' 'interlaced.mpg' 'y' 300 \
        "$ROOT/dvd_preservation/dvd_transcode.sh" --mode0 --test \
        "$d/interlaced.mpg")
    grep -q 'Disk-space check skipped' <<<"$out" \
        || failures+=("an unsizable encode did not report the space check as skipped")
    grep -qE 'Estimated needed: ~0(\.0)?GB' <<<"$out" \
        && failures+=("an unsizable encode was estimated at zero bytes and passed")

    # --- 5. an unmeasurable OUTPUT must not verify as matching the source ----
    # The encode finishes; only the delivered file's duration is unreadable.
    # Both the stream= and format= spellings are answered, because the tool
    # falls back from one to the other -- and that fallback can itself return
    # "N/A", which is the case the original guard missed. `0 - 0` is inside the
    # 2.0s tolerance, so this reported "[OK] Video duration matches source
    # within tolerance" having compared nothing. 'y' is required: the check
    # runs after the confirmation prompt and after the encode.
    # A FULL encode, not --test: the whole sanity block is gated on
    # `[[ "$TEST_MODE" != true ]]`, so a test encode never reaches this check.
    # The one-second fixture keeps that affordable. Only the staged candidate
    # is made unreadable; the source is outside the .dvd_transcode. directory.
    local duration_rc
    out=$(probe_run 'duration' '.dvd_transcode.' 'y' 300 \
        "$ROOT/dvd_preservation/dvd_transcode.sh" --mode0 "$d/interlaced.mpg"); duration_rc=$?
    (( duration_rc != 0 )) || failures+=("an unreadable output duration returned success")
    grep -q 'Video duration check skipped' <<<"$out" \
        || failures+=("an unreadable output duration was not reported as skipped")
    grep -q 'Video duration matches source within tolerance' <<<"$out" \
        && failures+=("an unreadable output duration was delivered as a pass")
    # The skip has to reach the verdict too. Reported as skipped but still
    # summarised as passing, it would be a pass by another route.
    grep -q 'All sanity checks passed' <<<"$out" \
        && failures+=("a skipped duration check still summarised as passing")

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}


# ------------------------------------------------------------------------------
# read_offset's RE-PROMPT LOOP, as opposed to its grammar.
#
# t_read_offset_grammar above extracts the regex and tests values against it.
# That pins which strings are acceptable, and nothing else: it never runs the
# function, so it cannot see whether a refused value re-prompts, whether the
# accepted value is what comes back, or whether abandoning the prompt is
# distinguishable from answering it. The loop reads from /dev/tty, which is
# why it went untested -- but `script -qec` supplies a pseudo-terminal, the
# same technique the dual-viewer test already uses, so no operator is needed.
#
# The function is driven exactly as it appears in each tool, extracted rather
# than copied, so a change to the real loop is what this test sees.
# ------------------------------------------------------------------------------
t_read_offset_loop() {
    local d; d=$(workdir read_offset_loop)
    local failures=()

    cat >"$d/drive.sh" <<'DRIVER'
#!/usr/bin/env bash
set -uo pipefail
eval "$(awk '/^read_offset\(\) \{/,/^\}/' "$1")"
declare -F read_offset >/dev/null || { printf 'UNEXTRACTABLE\n'; exit 3; }
if value=$(read_offset '  Enter confirmed offset (seconds): '); then
    printf 'RESULT=[%s]\n' "$value"
else
    printf 'ABANDONED\n'
fi
DRIVER
    chmod +x "$d/drive.sh"

    drive() {  # drive <tool> <keystrokes>
        printf '%b' "$2" | timeout 30 script -qec "$d/drive.sh '$1'" /dev/null 2>&1
    }

    local tool name out
    for tool in "$ROOT/compare/dual_compare.sh" "$ROOT/dv/dv_annotate.sh"; do
        name=${tool##*/}

        # Two refusals then an answer: the loop must survive both and hand back
        # the third value, not the first thing typed.
        out=$(drive "$tool" 'TIME\n1e3\n-0.75\n')
        grep -q 'RESULT=\[-0.75\]' <<<"$out" \
            || failures+=("$name: the loop did not return the accepted value: $out")
        [[ $(grep -c 'Not a number of seconds' <<<"$out") -eq 2 ]] \
            || failures+=("$name: expected two refusals before the accepted value")

        # A refused value must not reach a shell. Nothing in read_offset should
        # run it, and the marker file proves the extraction did not either.
        rm -f "$d/pwned"
        out=$(drive "$tool" "0; touch '$d/pwned'\n0.5\n")
        [[ -e "$d/pwned" ]] \
            && failures+=("$name: a refused offset was executed")
        grep -q 'RESULT=\[0.5\]' <<<"$out" \
            || failures+=("$name: the loop did not recover after a payload: $out")

        # Abandoning the prompt is its own outcome. Reported as an offset of 0
        # it would silently mean "perfectly aligned".
        out=$(drive "$tool" '')
        grep -q 'ABANDONED' <<<"$out" \
            || failures+=("$name: a closed terminal was not reported as abandoned: $out")
        grep -q 'RESULT=' <<<"$out" \
            && failures+=("$name: abandoning the prompt still produced a value")
    done

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}


# ------------------------------------------------------------------------------
# The alignment-JSON READERS, as opposed to the writers.
#
# t_alignment_json_values_are_data covers the writers: a label reaches the file
# and comes back byte for byte. The readers are a separate risk and were a
# separate defect. Every one of them was built by interpolation --
# `json.load(open('$ALIGNMENT_JSON'))` -- so the PATH, not the label, was the
# value pasted into the program. A session directory holding an apostrophe
# ended the string literal and the read died before anything was recovered.
#
# The path is what this test makes hostile, therefore, and the label is checked
# alongside it only to confirm the value survives the round trip: reading the
# file successfully but returning the wrong label would otherwise pass.
# ------------------------------------------------------------------------------
t_alignment_json_paths_are_data() {
    local d; d=$(workdir alignment_read progressive.mp4)
    local failures=()
    cp -- "$d/progressive.mp4" "$d/right.mp4"

    # An apostrophe ends a Python string literal, a double quote ends the shell
    # word carrying the program, and the space breaks an unquoted expansion.
    local odd="$d/ses'sion \"odd\" dir"
    mkdir -p "$odd"
    python3 - "$odd/alignment.json" <<'PY'
import json, sys
json.dump({"offset": -1.25, "left_label": "Ray's \"master\" tape",
           "right_label": "B-roll", "aligned_at": "2026-02-03 04:05:06"},
          open(sys.argv[1], "w"))
PY

    local stub="$d/blink-recorder"
    cat >"$stub" <<'STUB'
#!/usr/bin/env bash
out=""
while (($#)); do
    if [[ $1 == -d ]]; then out=$2; shift 2; else shift; fi
done
mkdir -p "$out/frames_left" "$out/frames_right"
printf x >"$out/frames_left/frame_0001.jpg"
printf x >"$out/frames_right/frame_0001.jpg"
printf '<html></html>\n' >"$out/index.html"
STUB
    chmod +x "$stub"

    local out rc
    out=$(timeout 120 "$ROOT/compare/blink_survey.sh" \
        -f "$odd/alignment.json" \
        -s 0 -e 1 -i 1 -n 2 -o 0.125 -d "$d/survey" -b "$stub" \
        "$d/progressive.mp4" "$d/right.mp4" 2>&1); rc=$?

    (( rc == 0 )) \
        || failures+=("reading an alignment file from an awkward path failed (rc=$rc): $out")
    grep -qF -- '-1.25' <<<"$out" \
        || failures+=("the stored offset was not recovered from the alignment file")
    grep -qF '2026-02-03 04:05:06' <<<"$out" \
        || failures+=("the stored alignment timestamp was not recovered")
    # A path that ended the literal used to abort the read; a SyntaxError or
    # traceback reaching the operator is the old failure resurfacing.
    grep -qE 'SyntaxError|Traceback|unterminated' <<<"$out" \
        && failures+=("the reader reported a Python error on an awkward path")

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}


# ------------------------------------------------------------------------------
# Two sites the interpolation audit reached that nothing else drives.
#
# 1. dv_annotate.sh writes a HELPER SCRIPT at run time, inside a heredoc with a
#    quoted delimiter. Nothing in that body expands when dv_annotate runs, so
#    its `python3 -c "s=float('$1')"` belonged to the generated script's own
#    argument -- invisible to a scan of the writing tool, and to every test
#    that drives the writing tool. It is extracted from the heredoc and driven
#    directly, which is the only way to exercise it without an mpv session.
#
# 2. render_video_comparison.sh's probe_field refused an EMPTY probe result but
#    passed "N/A" through, where ffprobe uses it to say it could not read the
#    field at all. It reached the frame-rate split as data and the operator got
#    a Python traceback instead of the tool's own diagnosis.
# ------------------------------------------------------------------------------
t_generated_helper_and_probe_field() {
    local d; d=$(workdir generated_helper progressive.mp4)
    mkdir -p "$d/bin"
    local failures=()

    # --- 1. the generated timecode helper ------------------------------------
    # Taken from the heredoc body as it is actually written out, so a change to
    # the generated script is what this sees.
    awk "/cat > \"\\\$WRITE_HELPER\" << 'HELPEREOF'/{grab=1; next} \
         /^HELPEREOF\$/{grab=0} grab" \
        "$ROOT/dv/dv_annotate.sh" >"$d/helper.sh"
    [[ -s $d/helper.sh ]] \
        || { echo "the generated helper body could not be extracted"; return 1; }
    grep -q 'secs_to_tc' "$d/helper.sh" \
        || { echo "the extracted body does not define secs_to_tc"; return 1; }

    local out
    out=$(bash -c 'eval "$(sed -n "/^secs_to_tc() {/,/^}/p" "$1")"; secs_to_tc "$2"' \
        _ "$d/helper.sh" 3661.5 2>&1)
    [[ $out == 01:01:01.500 ]] \
        || failures+=("generated secs_to_tc returned '$out', expected 01:01:01.500")

    rm -f "$d/pwned"
    out=$(bash -c 'eval "$(sed -n "/^secs_to_tc() {/,/^}/p" "$1")"; secs_to_tc "$2"' \
        _ "$d/helper.sh" "0'); import os; os.system('touch $d/pwned'); float('0" 2>&1)
    [[ -e "$d/pwned" ]] \
        && failures+=("the generated helper still executes its argument")
    grep -qF '01:' <<<"$out" \
        && failures+=("the generated helper formatted a non-numeric argument")

    # --- 2. an unreadable frame rate is diagnosed, not traced back -----------
    local real_ffprobe; real_ffprobe=$(command -v ffprobe) \
        || { echo "ffprobe not found"; return 1; }
    cat >"$d/bin/ffprobe" <<'STUB'
#!/usr/bin/env bash
for argument in "$@"; do
    if [[ $argument == stream=r_frame_rate ]]; then
        printf 'N/A\n'
        exit 0
    fi
done
exec "$REAL_FFPROBE" "$@"
STUB
    chmod +x "$d/bin/ffprobe"
    cp -- "$d/progressive.mp4" "$d/right.mp4"

    out=$(cd "$d" && PATH="$d/bin:$PATH" REAL_FFPROBE="$real_ffprobe" \
        timeout 120 "$ROOT/compare/render_video_comparison.sh" \
        "$d/progressive.mp4" "$d/right.mp4" "$d/out.mp4" </dev/null 2>&1)
    grep -q 'could not read r_frame_rate' <<<"$out" \
        || failures+=("an unreadable frame rate was not diagnosed: $out")
    grep -qE 'Traceback|ValueError' <<<"$out" \
        && failures+=("an unreadable frame rate surfaced as a Python traceback")

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}

run_test 'generated helper and probe_field refusals' ffmpeg,ffprobe,python3,awk,timeout t_generated_helper_and_probe_field
run_test 'alignment json: awkward paths are read back' ffmpeg,ffprobe,python3,timeout t_alignment_json_paths_are_data
run_test 'read_offset: the re-prompt loop, not just its grammar' awk,script t_read_offset_loop
run_test 'interpreter values are data, not program text' python3,awk t_interpreter_values_are_data

# ------------------------------------------------------------------------------
# extract_dvd_menu_labels.sh, which had no functional coverage at all.
#
# The disc is authored during the test from an existing fixture, the way the
# DVD-authoring tests already do it, so nothing is added to the generated
# fixture set and no dependency is added either -- dvdauthor, genisoimage,
# isoinfo and lsdvd are already declared by those tests.
#
# An authored disc carries no menu, which is not a gap here: "no menu VOB on
# disc" is a documented outcome of this tool, and the chapter skeleton still
# has to come out right, since the IFO is where the times come from.
#
# The property worth protecting is the merge. menu_label is the one column the
# script cannot regenerate -- it is typed by hand from a contact sheet -- and a
# re-run that dropped it would destroy the only expensive thing in the file.
# The seeded labels carry an apostrophe and double quotes on purpose: they are
# transcribed from what is drawn on a menu screen, so they are arbitrary text.
# ------------------------------------------------------------------------------
t_extract_dvd_menu_labels() {
    local d; d=$(workdir menu_labels interlaced_long.mpg)
    mv -- "$d/interlaced_long.mpg" "$d/source.mpg"
    printf '# chapters\n00:00:02  Middle\n' >"$d/chapters.txt"
    mkdir -p "$d/discs"

    ( cd "$d" && timeout 600 "$ROOT/dvd_authoring/encode_dvd_iso.sh" source.mpg \
        --chapter-file chapters.txt --force --yes </dev/null >/dev/null 2>&1 ) \
        || { echo "could not author the disc this test needs"; return 1; }
    local isos; mapfile -t isos < <(find "$d" -maxdepth 1 -name 'source_*.iso')
    (( ${#isos[@]} == 1 )) \
        || { echo "expected one authored ISO, found ${#isos[@]}"; return 1; }
    mv -- "${isos[0]}" "$d/discs/TestDisc.iso"

    local tool="$ROOT/dvd_preservation/extract_dvd_menu_labels.sh"
    local tsv="$d/analysis/DVD_Menu_Labels.tsv"
    local failures=() out

    out=$(timeout 300 "$tool" --dvd-dir "$d/discs" --output-dir "$d/analysis" \
        --max-frames 4 </dev/null 2>&1) \
        || { echo "extract_dvd_menu_labels failed: $out"; return 1; }
    [[ -s $tsv ]] || { echo "no transcription skeleton was written"; return 1; }

    # One row per chapter, the times taken from the IFO, the label left blank.
    local rows; rows=$(awk -F'\t' 'NR>1 && $1=="TestDisc.iso"' "$tsv" | wc -l)
    (( rows == 2 )) \
        || failures+=("expected 2 chapter rows for the disc, got $rows")
    awk -F'\t' 'NR>1 && $7 != "" { exit 1 }' "$tsv" \
        || failures+=("menu_label was not left blank on a first run")
    grep -q 'no menu VOB on disc' "$tsv" \
        || failures+=("an authored disc without menus was not noted as such")
    # A chapter list that came back with no times would still have two rows.
    awk -F'\t' 'NR==3 && ($5 == "" || $6 == "" || $6+0 <= 0) { exit 1 }' "$tsv" \
        || failures+=("the second chapter has no start or duration")

    # --- the merge, which is what protects hand-typed work ------------------
    local typed="Ray's \"opening\" reel"
    awk -F'\t' -v OFS='\t' -v a="$typed" -v b='Middle' \
        'NR==2{$7=a} NR==3{$7=b} 1' "$tsv" >"$tsv.seeded" && mv -- "$tsv.seeded" "$tsv"

    out=$(timeout 300 "$tool" --dvd-dir "$d/discs" --output-dir "$d/analysis" \
        --max-frames 4 </dev/null 2>&1) \
        || { echo "the re-run failed: $out"; return 1; }
    grep -q 'Merging 2 existing menu_label value' <<<"$out" \
        || failures+=("the re-run did not report carrying the labels forward")
    [[ -f "$tsv.bak" ]] \
        || failures+=("the previous file was not kept when labels were merged")
    [[ $(awk -F'\t' 'NR==2{print $7}' "$tsv") == "$typed" ]] \
        || failures+=("a hand-typed label was lost or altered by a re-run")
    [[ $(awk -F'\t' 'NR==3{print $7}' "$tsv") == 'Middle' ]] \
        || failures+=("the second chapter's label did not survive the re-run")

    # --no-merge is documented as destroying them. It has to actually do that,
    # or the warning on the option is wrong in the more dangerous direction.
    out=$(timeout 300 "$tool" --dvd-dir "$d/discs" --output-dir "$d/analysis" \
        --max-frames 4 --no-merge </dev/null 2>&1) \
        || { echo "the --no-merge run failed: $out"; return 1; }
    awk -F'\t' 'NR>1 && $7 != "" { exit 1 }' "$tsv" \
        || failures+=("--no-merge kept labels it documents itself as discarding")

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}


# ------------------------------------------------------------------------------
# vhs_quality.sh and hi8_quality.sh, which had no tool-level coverage: only the
# find_peak they share with two other tools was tested.
#
# A session directory is just a directory holding one video. The dvgrab log is
# OPTIONAL -- without it the integrity check falls back to frame-count
# arithmetic and says so -- which is what makes these runnable from the fixture
# set with no capture hardware and no hand-recorded log.
#
# --no-histogram is used deliberately. The histogram needs python3-numpy, and a
# Python module cannot be declared in a run_test dependency list, so asserting
# on it would make the result depend on the host in a way this suite cannot
# see. The flag's own documented effect is asserted instead: the histogram file
# must not be written. The histogram path itself stays uncovered, knowingly.
# ------------------------------------------------------------------------------
t_capture_quality_reports() {
    local d; d=$(workdir capture_quality ntsc.dv)
    local failures=() tool name out rc session report

    for tool in capture/QualityChecks/vhs_quality.sh capture/QualityChecks/hi8_quality.sh; do
        name=${tool##*/}
        rm -rf "$d/session_$name"
        mkdir -p "$d/session_$name"
        cp -- "$d/ntsc.dv" "$d/session_$name/"

        out=$(timeout 600 "$ROOT/$tool" --no-histogram "$d/session_$name" \
            </dev/null 2>&1); rc=$?
        (( rc == 0 )) || { echo "$name failed (rc=$rc): $(tail -3 <<<"$out")"; return 1; }

        # Absent log is a documented fallback, not a silent one.
        grep -q 'frame-count arithmetic only' <<<"$out" \
            || failures+=("$name: a missing dvgrab log was not reported as a fallback")

        session=$(sed -n 's/^Report *: //p' <<<"$out" | tail -1); session=${session%/report.txt}
        [[ -n $session ]] \
            || { echo "$name produced no output directory"; return 1; }

        local artefact
        for artefact in a_stats.log psnrf_a.log audio_metrics_a.txt report.txt; do
            [[ -s "$session/$artefact" ]] \
                || failures+=("$name: $artefact is missing or empty")
        done
        # dropouts_a.txt is a list, and an empty list is the correct answer for
        # a clean synthetic capture. It must exist -- its absence would mean the
        # detector never ran -- but requiring content would only be asserting
        # that the fixture is damaged.
        [[ -e "$session/dropouts_a.txt" ]] \
            || failures+=("$name: dropouts_a.txt was never written")
        [[ -e "$session/luma_hist_a.txt" ]] \
            && failures+=("$name: --no-histogram still wrote the luma histogram")

        # A report that analysed nothing would still be non-empty, so pin the
        # frame count against the fixture rather than merely checking for text.
        report="$session/report.txt"
        local frames; frames=$(awk -F: '/Frames analysed/ {gsub(/ /,"",$2); print $2}' "$report")
        [[ $frames == 30 ]] \
            || failures+=("$name: reported $frames frames analysed, expected 30")
        grep -q 'Mean brightness' "$report" \
            || failures+=("$name: the brightness calibration section is missing")
    done

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}

# ------------------------------------------------------------------------------
# The correction script vhs_quality.sh WRITES, and its reverse arithmetic.
#
# This is the interpolation audit's "generated" bucket, and until now it was
# only reasoned about: the script is emitted from a heredoc with a quoted
# delimiter, so nothing in it expands when vhs_quality runs, and its own
# `awk -v c="$CONTRAST"` sites belong to a run that no test ever performed.
#
# --reverse prints each parameter beside its inverse, which is precisely where
# those sites live, and --dry-run reaches that table without encoding. The
# inverses are exact reciprocals, so they can be asserted as values rather than
# merely as output that appeared.
# ------------------------------------------------------------------------------
t_vhs_adjust_script() {
    local d; d=$(workdir vhs_adjust ntsc.dv)
    local failures=()
    mkdir -p "$d/session"
    cp -- "$d/ntsc.dv" "$d/session/"

    timeout 600 "$ROOT/capture/QualityChecks/vhs_quality.sh" --no-histogram \
        "$d/session" </dev/null >/dev/null 2>&1 \
        || { echo "vhs_quality failed while producing the adjustment script"; return 1; }

    local script="$d/session/ntsc_adjust.sh"
    [[ -s $script ]] || { echo "no adjustment script was generated"; return 1; }
    bash -n "$script" 2>/dev/null \
        || { echo "the generated adjustment script is not valid bash"; return 1; }

    # Exact reciprocals: 1/2 = 0.500, 1/4 = 0.250, 1/0.5 = 2.000.
    # After the table, --reverse asks for confirmation on /dev/tty, which
    # stdin from /dev/null does not cover: run from a terminal, the test sat
    # on a prompt nobody could see until the timeout killed it, reading
    # whatever was typed meanwhile. setsid leaves it no terminal, so the read
    # fails at once; the table has already been printed.
    local out
    out=$(setsid timeout 120 bash "$script" --reverse --dry-run \
        --gamma 2.0 --contrast 2.0 --saturation 4.0 --colour-r 0.5 \
        </dev/null 2>&1)
    local row
    while IFS='|' read -r row <&3; do
        local field forward inverse
        IFS=' ' read -r field forward inverse <<<"$row"
        # Braced: `$field[[:space:]]` reads as an array subscript otherwise.
        grep -qE "^[[:space:]]*${field}[[:space:]]+${forward}[[:space:]]+${inverse}([[:space:]]|$)" \
            <<<"$out" \
            || failures+=("$field $forward should invert to $inverse; table said: $(grep -E "^[[:space:]]*${field}[[:space:]]" <<<"$out" | head -1)")
    done 3<<'ROWS'
GAMMA 2.0 0.500
CONTRAST 2.0 0.500
SATURATION 4.0 0.250
COLOUR_R 0.5 2.000
ROWS

    # --dry-run has to stop short of writing anything.
    [[ -e "$d/session/ntsc_adjusted.mkv" ]] \
        && failures+=("--dry-run produced an output file")

    # A .dv output would go through FFmpeg's DV muxer, which drops pictures and
    # still exits 0, so a correction of DV is Matroska and its pictures are counted.
    local produced="$d/session/ntsc_adjusted.mkv" pictures
    grep -q '^OUTPUT=.*ntsc_adjusted.mkv$' "$script" \
        || failures+=("the correction of a .dv is not written as .mkv")
    out=$(setsid timeout 120 bash "$script" --yes </dev/null 2>&1) \
        || failures+=("the correction failed: $(tail -3 <<<"$out")")
    pictures=$(ffprobe -v error -select_streams v:0 -count_frames \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$d/session/ntsc.dv")
    grep -qF "Verified: $pictures pictures, matching the source." <<<"$out" \
        || failures+=("the correction did not report its picture count: $out")
    cp -- "$produced" "$d/earlier.mkv"
    rm -f -- "$produced"

    # ffmpeg exits 0 with pictures missing: the count alone catches it.
    mkdir -p "$d/tools"
    cat >"$d/tools/ffmpeg" <<'STUB'
#!/usr/bin/env bash
args=("$@")
last=${args[-1]}
unset 'args[-1]'
exec "$REAL_FFMPEG" "${args[@]}" -frames:v 5 "$last"
STUB
    chmod +x "$d/tools/ffmpeg"
    local rc
    out=$(REAL_FFMPEG="$(command -v ffmpeg)" PATH="$d/tools:$PATH" setsid timeout 120 bash "$script" \
        --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("a correction missing pictures reported success")
    grep -qF "$pictures pictures in, 5 out" <<<"$out" \
        || failures+=("the shortfall was not reported: $out")
    [[ -f $produced.unverified && ! -e $produced ]] \
        || failures+=("the short correction was not kept as .unverified")
    rm -f -- "$produced.unverified"

    # A count that cannot be read proves nothing, on either side. A real run of
    # ffmpeg first, so there is an output to look after. PROBE_IN and PROBE_OUT
    # are what ffprobe says of the source and of the output; "fail" fails.
    mkdir -p "$d/probe"
    cat >"$d/probe/ffprobe" <<'STUB'
#!/usr/bin/env bash
case ${!#} in
    *.mkv) say=$PROBE_OUT ;;
    *) say=$PROBE_IN ;;
esac
[[ $say != fail ]] || exit 1
printf '%s\n' "$say"
STUB
    chmod +x "$d/probe/ffprobe"
    local said in_says out_says
    for said in 'N/A|N/A' 'fail|fail' '|' '0|0' "fail|$pictures" "$pictures|fail" "$pictures|N/A" 'seven|seven'; do
        IFS='|' read -r in_says out_says <<<"$said"
        out=$(PROBE_IN=$in_says PROBE_OUT=$out_says PATH="$d/probe:$PATH" setsid timeout 120 bash "$script" \
            --yes </dev/null 2>&1); rc=$?
        (( rc != 0 )) || failures+=("counts of '$said' were accepted: $(tail -1 <<<"$out")")
        ! grep -q '^Verified:' <<<"$out" || failures+=("counts of '$said' were reported as verified")
        grep -qF "kept as: $produced.unverified" <<<"$out" \
            || failures+=("counts of '$said' did not say where the output went: $(tail -1 <<<"$out")")
        [[ -f $produced.unverified && ! -e $produced ]] \
            || failures+=("counts of '$said' left the output under its own name")
        rm -f -- "$produced" "$produced.unverified"
    done

    # ffmpeg failing part way leaves a file that must not pass for a result.
    cat >"$d/tools/ffmpeg" <<'STUB'
#!/usr/bin/env bash
[[ ${WRITE_FIRST:-} != yes ]] || printf '%s' "${PART_CONTENT:-part of a file}" >"${!#}"
exit 3
STUB
    out=$(WRITE_FIRST=yes PATH="$d/tools:$PATH" setsid timeout 120 bash "$script" --yes </dev/null 2>&1); rc=$?
    (( rc == 3 )) || failures+=("ffmpeg's failure was not passed on: rc=$rc")
    grep -qF "kept as: $produced.unverified" <<<"$out" \
        || failures+=("the failed ffmpeg's output was not named: $out")
    [[ -f $produced.unverified && ! -e $produced ]] \
        || failures+=("a failed ffmpeg left its output under its own name")
    rm -f -- "$produced.unverified"

    # A failure before FFmpeg writes anything leaves the earlier result alone.
    printf 'an earlier result' >"$produced"
    out=$(PATH="$d/tools:$PATH" setsid timeout 120 bash "$script" --yes </dev/null 2>&1); rc=$?
    (( rc == 3 )) || failures+=("the failure before writing was not passed on: rc=$rc")
    [[ $(cat -- "$produced") == 'an earlier result' && ! -e $produced.unverified ]] \
        || failures+=("a failure before writing moved the earlier result")

    # A replacement that fails after writing must preserve the earlier good
    # result and keep the partial file under an unverified name.
    cp -- "$d/earlier.mkv" "$produced"
    local earlier_sum; earlier_sum=$(sha256sum <"$produced")
    out=$(WRITE_FIRST=yes PATH="$d/tools:$PATH" setsid timeout 120 bash "$script" --yes </dev/null 2>&1); rc=$?
    (( rc == 3 )) || failures+=("the failed replacement lost ffmpeg's exit status: $rc")
    [[ $(sha256sum <"$produced") == "$earlier_sum" ]] \
        || failures+=("a failed replacement damaged the earlier good output")
    [[ -f $produced.unverified && $(cat -- "$produced.unverified") == 'part of a file' ]] \
        || failures+=("the failed replacement was not kept as .unverified")

    # Repeated failures must keep the earlier .unverified as well. The next
    # failed encode gets its own name rather than overwriting that evidence.
    out=$(WRITE_FIRST=yes PART_CONTENT='another failed replacement' PATH="$d/tools:$PATH" \
        setsid timeout 120 bash "$script" --yes </dev/null 2>&1); rc=$?
    local later_kept
    later_kept=$(sed -n 's/^\[ERROR\] Unverified output kept as: //p' <<<"$out" | tail -1)
    (( rc == 3 )) || failures+=("the repeated failure lost ffmpeg's exit status: $rc")
    [[ $(sha256sum <"$produced") == "$earlier_sum" \
        && $(cat -- "$produced.unverified") == 'part of a file' ]] \
        || failures+=("a repeated failure overwrote an earlier result or failed encode")
    if [[ -n $later_kept && $later_kept != "$produced.unverified" && -f $later_kept ]]; then
        [[ $(cat -- "$later_kept") == 'another failed replacement' ]] \
            || failures+=("the later failed encode was not retained")
        rm -f -- "$later_kept"
        rmdir -- "${later_kept%/*}"
    else
        failures+=("the repeated failure did not preserve its own output: $out")
    fi
    rm -f -- "$produced.unverified"

    # A successful encode whose verification fails is still not a replacement.
    out=$(PROBE_IN=fail PROBE_OUT=fail PATH="$d/probe:$PATH" setsid timeout 120 bash "$script" \
        --yes </dev/null 2>&1); rc=$?
    (( rc != 0 )) || failures+=("the unverified replacement reported success")
    [[ $(sha256sum <"$produced") == "$earlier_sum" && -s $produced.unverified ]] \
        || failures+=("a verification failure did not preserve both the old result and the new encode")
    rm -f -- "$produced.unverified"

    # A signal after writing must not publish the replacement either.
    cat >"$d/tools/ffmpeg" <<'STUB'
#!/usr/bin/env bash
printf 'interrupted replacement' >"${!#}"
kill -TERM "$PPID"
exit 143
STUB
    out=$(PATH="$d/tools:$PATH" setsid timeout 120 bash "$script" --yes </dev/null 2>&1); rc=$?
    (( rc == 143 )) || failures+=("the interrupted replacement did not exit 143: $rc")
    [[ $(sha256sum <"$produced") == "$earlier_sum" && -s $produced.unverified ]] \
        || failures+=("an interrupted replacement damaged the old result or lost the partial encode")
    rm -f -- "$produced.unverified"

    # Only a verified replacement takes the final name. Changing brightness
    # makes this distinguish an actual replacement from simply retaining it.
    out=$(setsid timeout 120 bash "$script" --yes --brightness 0.1 </dev/null 2>&1); rc=$?
    (( rc == 0 )) || failures+=("a verified replacement failed: $(tail -3 <<<"$out")")
    [[ $(sha256sum <"$produced") != "$earlier_sum" && ! -e $produced.unverified ]] \
        || failures+=("the verified replacement did not take the final name")
    [[ $(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$produced") == "$pictures" ]] \
        || failures+=("the published replacement has the wrong picture count")
    [[ -z $(find "$d/session" -name '*.in-progress.*' -print -quit) ]] \
        || failures+=("the adjustment left staging files behind")

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}

run_test 'capture quality: single-capture reports and log fallback' ffmpeg,ffprobe,awk,python3,timeout t_capture_quality_reports

# ------------------------------------------------------------------------------
# Two-capture mode, and the audio-peak alignment arithmetic inside it.
#
# The single-capture test above never reaches this: the peak comparison and the
# frame-offset computation are both inside `if [ "$SINGLE_MODE" -eq 0 ]`, so a
# one-directory run leaves the two sites the interpolation audit converted here
# entirely unexercised.
#
# Two copies of the same capture would exercise them without discriminating,
# because equal peaks give an offset of zero -- which a broken computation also
# gives. Capture B is therefore built with its first half attenuated, moving
# its audio peak to 0.5s, and the expected offset is an exact figure:
# round(0.5 * 29.97) = 15 frames. The pair is then run both ways round, because
# whichever capture peaks later is the one trimmed, and the two orders go
# through different branches using FPS_A and FPS_B respectively. vhs_quality.sh
# and hi8_quality.sh each carry this code, so both run it. The captures are raw
# DV, whose frame rate the tools must read as r_frame_rate: FFmpeg reports a raw
# DV stream's avg_frame_rate as its 1/60000 time base.
# ------------------------------------------------------------------------------
t_capture_quality_paired_alignment() {
    local d; d=$(workdir capture_paired ntsc.dv)
    local failures=()
    mkdir -p "$d/A" "$d/B"
    mv -- "$d/ntsc.dv" "$d/A/ntsc.dv"
    # -target ntsc-dv, not a stream copy: DV carries its audio inside the video
    # frames, so the audio cannot be altered without re-encoding both.
    ffmpeg -v error -y -i "$d/A/ntsc.dv" \
        -af "volume=enable='lt(t,0.5)':volume=0.05" \
        -target ntsc-dv "$d/B/ntsc.dv" 2>/dev/null \
        || { echo "could not build the delayed-peak capture"; return 1; }

    local tool name out session artefact
    for tool in capture/QualityChecks/vhs_quality.sh capture/QualityChecks/hi8_quality.sh; do
        name=${tool##*/}
        # B peaks later, so B is the one trimmed; this branch converts with FPS_B.
        # Two-capture mode writes its output directory into the CURRENT directory,
        # not beside the captures the way single-capture mode does. Run from $d so
        # the results land in the test's own workdir instead of wherever the suite
        # happens to have been started.
        out=$( cd "$d" && timeout 600 "$ROOT/$tool" --no-histogram "$d/A" "$d/B" \
            </dev/null 2>&1 ) \
            || { echo "$name: the paired run failed: $(tail -3 <<<"$out")"; return 1; }
        grep -qE 'Peak A: 0\.0s' <<<"$out" \
            || failures+=("$name: capture A's peak was not found at the start")
        grep -qE 'Peak B: 0\.5s' <<<"$out" \
            || failures+=("$name: capture B's peak was not found at 0.5s")
        grep -qE 'B log will be trimmed by 15 frames' <<<"$out" \
            || failures+=("$name: expected a 15-frame trim of B; got: $(grep -i 'trimmed by' <<<"$out" | head -1)")

        session=$(sed -n 's/^Report *: //p' <<<"$out" | tail -1); session=${session%/report.txt}
        [[ -n $session ]] || { echo "$name: the paired run produced no output directory"; return 1; }
        # hi8_quality.sh names its output directory relative to where it ran.
        [[ $session == /* ]] || session=$d/$session
        for artefact in a_aligned.log b_aligned.log paired_frames.txt; do
            [[ -s "$session/$artefact" ]] \
                || failures+=("$name: paired artefact $artefact is missing or empty")
        done

        # Swapped, the delayed capture is now A; this branch converts with FPS_A.
        out=$( cd "$d" && timeout 600 "$ROOT/$tool" --no-histogram "$d/B" "$d/A" \
            </dev/null 2>&1 ) \
            || { echo "$name: the swapped paired run failed: $(tail -3 <<<"$out")"; return 1; }
        grep -qE 'A log will be trimmed by 15 frames' <<<"$out" \
            || failures+=("$name: swapping the pair did not trim A by 15 frames; got: $(grep -i 'trimmed by' <<<"$out" | head -1)")
    done

    ((${#failures[@]} == 0)) || { printf '%s\n' "${failures[@]}"; return 1; }
}

run_test 'vhs adjustment script: generated, valid, and reversible' ffmpeg,ffprobe,awk,python3,setsid,sha256sum,timeout t_vhs_adjust_script
run_test 'capture quality: paired peak alignment offset' ffmpeg,ffprobe,awk,python3,timeout t_capture_quality_paired_alignment
run_test 'menu labels: chapter skeleton and hand-typed merge' awk,bc,dvdauthor,ffmpeg,ffprobe,genisoimage,isoinfo,lsdvd,montage,python3,realpath,timeout t_extract_dvd_menu_labels
run_test 'an unusable probe result is not a zero' ffmpeg,ffprobe,awk,timeout t_unusable_metadata_is_not_zero
run_test 'audit_dv_conversion: quiet, awkward names, empty dir' ffmpeg,ffprobe t_audit_dv_conversion_edges
run_test 'batch_enhance_video: explicit output settings' ffmpeg,ffprobe,timeout t_batch_enhance_video_explicit_settings
run_test 'batch_enhance_video: rejected arguments' ffmpeg t_batch_enhance_video_argument_errors
run_test 'batch_enhance_video: chapters forced and embedded' MP4Box,ffmpeg,ffprobe,mkvpropedit,python3 t_batch_enhance_video_chapters
run_test 'batch_enhance_video: a source given through a link' MP4Box,ffmpeg,ffprobe,python3 t_batch_enhance_video_linked_source
run_test 'batch_enhance_video: two sources of one name' MP4Box,ffmpeg,ffprobe,paste,python3 t_batch_enhance_video_same_name_sources
run_test 'batch_enhance_video: final audio check' MP4Box,ffmpeg,ffprobe,python3 t_batch_enhance_video_final_audio_failure
run_test 'batch_enhance_video: an .unverified encode is checked again' MP4Box,ffmpeg,ffprobe,python3,sha256sum t_batch_enhance_video_recovers_unverified
run_test 'batch_enhance_video: signal to the whole job' ffprobe,python3,setsid t_batch_enhance_video_signal_to_the_job
run_test 'convert_aac: refuses what it cannot convert'  ffmpeg,ffprobe,sha256sum t_convert_aac_refusals
run_test 'a failed encode leaves no partial output'     MP4Box,ffmpeg,ffprobe,mkvmerge,python3,sha256sum t_failure_leaves_no_partial
run_test 'awkward names, missing input, unwritable dir' MP4Box,ffmpeg,ffprobe,mkvmerge,python3 t_argument_and_filename_cases

t_run_layout_batch_contract() {
    local d="$TMPROOT/run_layout" run="$TMPROOT/run_layout/preservation/runs/test-batch"
    mkdir -p "$d"
    cp "$FIXTURES/progressive.mp4" "$d/first.mp4"
    cp "$FIXTURES/progressive.mp4" "$d/second.mp4"
    local out
    out=$(VIDEO_PRESERVATION_ROOT="$d/preservation" "$ROOT/video_processing/batch_enhance_video.sh" \
        --no-chapters --run-dir "$run" --source-type digital8 --scale 1 --frame-rate 30 \
        --crf 30 --audio aac --yes "$d/first.mp4" "$d/second.mp4" 2>&1) \
        || { echo "default-layout batch failed: $out"; return 1; }
    python3 - "$run" <<'PY' || return 1
import json, pathlib, sys
run = pathlib.Path(sys.argv[1])
data = json.loads((run / 'run.json').read_text())
assert data['entry_point'] == 'batch_enhance_video.sh', data
assert len(data['sources']) == 2, data
assert len(data['videos']) == 2, data
assert data['finished'], data
assert {p.name for p in (run/'videos').glob('*.mp4')} == {'first.mp4','second.mp4'}
assert (run/'run.md').is_file() and (run/'run.log').is_file()
assert not (run/'work').exists()
PY
    # Explicit resume does not re-encode or erase the original manifest.
    local before; before=$(sha256sum "$run/videos/first.mp4")
    out=$(VIDEO_PRESERVATION_ROOT="$d/preservation" "$ROOT/video_processing/batch_enhance_video.sh" \
        --no-chapters --run-dir "$run" --source-type digital8 --scale 1 --frame-rate 30 \
        --crf 30 --audio aac --yes "$d/first.mp4" "$d/second.mp4" 2>&1) \
        || { echo "batch resume failed: $out"; return 1; }
    [[ $(sha256sum "$run/videos/first.mp4") == "$before" ]] || return 1
    grep -qF '[SKIP] Already completed in this run:' <<<"$out" || return 1

    local day="$d/20200101"
    mkdir "$day"
    ffmpeg -v error -i "$FIXTURES/ntsc.dv" -r 30000/1001 -c copy "$day/dv.20200101-120000.avi" || return 1
    VIDEO_PRESERVATION_ROOT="$d/plan-only" "$ROOT/video_processing/create_daily_dv_distribution.sh" \
        --dry-run "$day" >/dev/null 2>&1 || return 1
    [[ ! -e $d/plan-only ]] || { echo 'a plan created durable storage'; return 1; }
}
run_test 'storage: batch ownership, resume, scratch, and read-only plan' ffmpeg,ffprobe,python3 t_run_layout_batch_contract

# ---------------------------------------------------------- test environment
# tests/setup_env.sh makes and updates .venv. It runs here from a scratch copy
# of the repository with a stand-in python3, so nothing is downloaded and the
# real .venv is never touched.
se_fake_python() {  # se_fake_python <path>: the stand-in, also .venv/bin/python
    cat >"$1" <<'FAKE'
#!/usr/bin/env bash
printf '%s %s\n' "$0" "${*//$'\n'/ }" >>"$SE_LOG"  # one line a call
cfg=$(dirname -- "$0")/../pyvenv.cfg
if [[ -f $cfg ]]; then
    version=$(sed -n 's/^version = \([0-9]*\.[0-9]*\).*/\1/p' "$cfg")
else
    version=${SE_VERSION:-3.14}
fi
case "$1 ${2-}" in
    "-c "*realpath*)
        # The installation: a .venv's records the one it was made from.
        if [[ -f $cfg ]]; then
            sed -n 's/^base-prefix = //p' "$cfg"
        else
            printf '%s\n' "${SE_INSTALLATION:-/usr}"
        fi
        exit 0
        ;;
    "-c "*base_prefix*)
        printf '%s\n' "$0"
        exit 0
        ;;
    "-c "*find_spec*)
        [[ -z ${SE_MISSING-} ]] || printf '%s\n' $SE_MISSING
        exit 0
        ;;
    "-c "*)
        printf '%s\n' "$version"
        exit 0
        ;;
    "- "*)
        cat >/dev/null
        [[ -z ${SE_CHECK_FAIL-} ]] || exit 1
        printf "[OK]   numpy 2.3.5, the tools' own, from /usr/lib/python3/dist-packages\n[OK]   chromium 161.0 starts\n"
        exit 0
        ;;
    "-m venv")
        [[ -z ${SE_VENV_FAIL-} ]] || exit 1
        dir=${*: -1}
        mkdir -p -- "$dir/bin"
        printf 'home = /usr/bin\nversion = %s.4\nbase-prefix = %s\n' "$version" "${SE_INSTALLATION:-/usr}" \
            >"$dir/pyvenv.cfg"
        [[ $* != *--system-site-packages* ]] \
            || printf 'include-system-site-packages = true\n' >>"$dir/pyvenv.cfg"
        ln -s -- "$SE_PYTHON" "$dir/bin/python"
        exit 0
        ;;
    "-m pip")
        if [[ ${*: -1} == pip ]]; then
            [[ -z ${SE_PIP_SELF_FAIL-} ]] || exit 1
        else
            [[ -z ${SE_PIP_FAIL-} ]] || exit 1
        fi
        exit 0
        ;;
    "-m playwright")
        [[ -z ${SE_PLAYWRIGHT_FAIL-} ]] || exit 1
        exit 0
        ;;
esac
exit 99
FAKE
    chmod 755 "$1"
}
se_setup() {  # se_setup <dir>: the stand-in, and a copy in "<dir>/repo copy & ü"
    export SE_BIN="$1/fake bin" SE_LOG="$1/python.log" SE_VERSION=3.14
    export SE_PYTHON="$SE_BIN/python3"
    mkdir -p -- "$SE_BIN" "$1/repo copy & ü/tests"
    se_fake_python "$SE_PYTHON"
    cp -- "$ROOT/tests/setup_env.sh" "$1/repo copy & ü/tests/"
    cp -- "$ROOT/requirements-dev.txt" "$1/repo copy & ü/"
}
# se_run <repo> [answers]: runs the copy's setup_env.sh with the stand-in first
# on PATH, after $SE_FIRST when set, typing the answers into a terminal when
# there are any. Sets out, rc.
se_run() {
    local repo=$1 answers=${2-}
    : >"$SE_LOG"
    if [[ -n $answers ]]; then
        out=$(printf '%b' "$answers" | PATH="${SE_FIRST:+$SE_FIRST:}$SE_BIN:$PATH" SHELL=/bin/bash timeout 60 \
            script -qec "$(printf '%q' "$repo/tests/setup_env.sh")" /dev/null 2>&1); rc=$?
        out=${out//$'\r'/}
    else
        out=$(PATH="${SE_FIRST:+$SE_FIRST:}$SE_BIN:$PATH" timeout 60 "$repo/tests/setup_env.sh" </dev/null 2>&1); rc=$?
    fi
    return 0
}
se_calls() {  # se_calls <repo>: the stand-in's calls, short names, version checks left out
    sed "s|^$SE_PYTHON |python3 |; s|^$1/.venv/bin/python |venv-python |" "$SE_LOG" | grep -vF -- ' -c '
}
# se_stale_venv <repo> [version]: a .venv made by Python 3.10, or by this one
# without python3's own packages, with a marker
se_stale_venv() {
    rm -rf -- "$1/.venv"
    mkdir -p -- "$1/.venv/bin"
    printf 'home = /usr/bin\nversion = %s\ninclude-system-site-packages = false\n' \
        "${2:-3.10.12}" >"$1/.venv/pyvenv.cfg"
    printf 'keep\n' >"$1/.venv/marker"
    ln -s -- "$SE_PYTHON" "$1/.venv/bin/python"
}

t_setup_env_new_and_update() {
    local d; d=$(workdir setup_env_new)
    se_setup "$d"
    local repo out rc expected
    repo=$(cd -- "$d/repo copy & ü" && pwd -P)
    se_run "$repo"
    (( rc == 0 )) || { echo "a new .venv: exit $rc: $out"; return 1; }
    [[ $(tail -n 1 <<<"$out") == 'Verdict: .venv is ready, with Python 3.14 and the versions above.' ]] \
        || { echo "a new .venv: the verdict is not last: $out"; return 1; }
    expected="python3 -m venv --system-site-packages -- $repo/.venv
venv-python -m pip install --disable-pip-version-check --upgrade pip
venv-python -m pip install --disable-pip-version-check --upgrade --upgrade-strategy eager -r $repo/requirements-dev.txt
venv-python -m playwright install chromium
venv-python - $repo/requirements-dev.txt"
    [[ $(se_calls "$repo") == "$expected" ]] \
        || { printf 'a new .venv: expected these calls:\n%s\ngot:\n%s\n' "$expected" "$(se_calls "$repo")"; return 1; }
    grep -qF '[OK]   chromium 161.0 starts' <<<"$out" || { echo "the check's own lines are not shown: $out"; return 1; }
    # Run again: the same .venv is updated, with no question.
    se_run "$repo"
    (( rc == 0 )) && [[ $out != *'[y/n]'* ]] || { echo "an existing .venv: exit $rc: $out"; return 1; }
    [[ $(se_calls "$repo") == "${expected#*$'\n'}" ]] \
        || { printf 'an existing .venv: expected the updates alone, got:\n%s\n' "$(se_calls "$repo")"; return 1; }
}
# An active environment's python3, whose packages are not the tools': it says
# its base Python is the stand-in, or a Python that is gone.
t_setup_env_active_environment() {
    local d; d=$(workdir setup_env_active)
    se_setup "$d"
    local repo out rc active="$d/active env/bin" expected
    repo=$(cd -- "$d/repo copy & ü" && pwd -P)
    mkdir -p -- "$active"
    cat >"$active/python3" <<'ACTIVE'
#!/usr/bin/env bash
printf '%s %s\n' "$0" "${*//$'\n'/ }" >>"$SE_LOG"
case "$1 ${2-}" in
    "-c "*base_prefix*) printf '%s\n' "${SE_ACTIVE_BASE:-$SE_PYTHON}" ;;
    "-c "*find_spec*) printf 'python3-numpy\npython3-opencv\npython3-pil\n' ;;
    "-c "*) printf '3.14\n' ;;
    *) exit 99 ;;
esac
ACTIVE
    chmod 755 "$active/python3"
    SE_FIRST=$active se_run "$repo"
    (( rc == 0 )) && [[ $out == *'using the Python it was made from'* && $out == *'is ready'* ]] \
        || { echo "an active environment: expected its base Python used: exit $rc: $out"; return 1; }
    expected="python3 -m venv --system-site-packages -- $repo/.venv"
    if [[ $(se_calls "$repo" | head -n 1) != "$expected" ]] || grep -qF -- "$active/python3 -m" "$SE_LOG"; then
        printf 'an active environment: expected .venv made by the base Python, got:\n%s\n' "$(<"$SE_LOG")"
        return 1
    fi
    rm -rf -- "$repo/.venv"
    SE_ACTIVE_BASE="$d/no such python" SE_FIRST=$active se_run "$repo"
    (( rc == 1 )) && [[ $out == *'which is gone'* && ! -e $repo/.venv ]] \
        || { echo "an active environment whose base is gone: expected exit 1 and no .venv: exit $rc: $out"; return 1; }
}
t_setup_env_other_python() {
    local d; d=$(workdir setup_env_stale)
    se_setup "$d"
    local repo out rc
    repo=$(cd -- "$d/repo copy & ü" && pwd -P)
    se_stale_venv "$repo"
    se_run "$repo"
    (( rc == 1 )) && [[ $out == *'made by Python 3.10, and python3 is now 3.14'* && $out == *'in a terminal'* \
        && -f $repo/.venv/marker ]] || { echo "no terminal: expected exit 1, why, and .venv kept: exit $rc: $out"; return 1; }
    se_run "$repo" 'n\n'
    (( rc == 1 )) && [[ $out == *'nothing was changed'* && -f $repo/.venv/marker ]] \
        || { echo "answer n: expected exit 1 and .venv kept: exit $rc: $out"; return 1; }
    se_run "$repo" 'yes\ny\n'
    (( rc == 0 )) && [[ $out == *'Please answer y or n.'* && ! -e $repo/.venv/marker \
        && $(<"$repo/.venv/pyvenv.cfg") == *'version = 3.14'* ]] \
        || { echo "answer yes, then y: expected the question again, then a new .venv: exit $rc: $out"; return 1; }
    se_stale_venv "$repo"
    rm -f -- "$repo/.venv/bin/python"
    se_run "$repo" 'y\n'
    (( rc == 0 )) && [[ $out == *'no longer runs'* && ! -e $repo/.venv/marker ]] \
        || { echo "its Python gone, answer y: expected a new .venv: exit $rc: $out"; return 1; }
    se_stale_venv "$repo" 3.14.4
    printf 'base-prefix = /usr\n' >>"$repo/.venv/pyvenv.cfg"
    se_run "$repo" 'y\n'
    (( rc == 0 )) && [[ $out == *"cannot see python3's own packages"* && ! -e $repo/.venv/marker \
        && $(<"$repo/.venv/pyvenv.cfg") == *'include-system-site-packages = true'* ]] \
        || { echo "blind to python3's packages, answer y: expected a new .venv: exit $rc: $out"; return 1; }
    # Made by another installation of the same version: its packages are not python3's.
    printf 'keep\n' >"$repo/.venv/marker"
    SE_INSTALLATION=/opt/other-python se_run "$repo"
    (( rc == 1 )) && [[ $out == *'made from the Python in /usr, and python3 is the one in /opt/other-python'* \
        && -f $repo/.venv/marker ]] \
        || { echo "another installation, no terminal: expected exit 1, why, and .venv kept: exit $rc: $out"; return 1; }
    SE_INSTALLATION=/opt/other-python se_run "$repo" 'y\n'
    (( rc == 0 )) && [[ ! -e $repo/.venv/marker && $(<"$repo/.venv/pyvenv.cfg") == *'base-prefix = /opt/other-python'* ]] \
        || { echo "another installation, answer y: expected .venv made again from it: exit $rc: $out"; return 1; }
}
t_setup_env_leaves_other_things_alone() {
    local d; d=$(workdir setup_env_other)
    se_setup "$d"
    local repo out rc
    repo=$(cd -- "$d/repo copy & ü" && pwd -P)
    mkdir -p -- "$d/elsewhere"
    printf 'keep\n' >"$d/elsewhere/marker"
    ln -s -- "$d/elsewhere" "$repo/.venv"
    se_run "$repo" 'y\n'
    (( rc == 1 )) && [[ $out == *'is a link'* && -L $repo/.venv && -f $d/elsewhere/marker ]] \
        || { echo "a link at .venv: expected exit 1 and nothing changed: exit $rc: $out"; return 1; }
    rm -f -- "$repo/.venv"
    mkdir -- "$repo/.venv"
    printf 'keep\n' >"$repo/.venv/marker"
    se_run "$repo" 'y\n'
    (( rc == 1 )) && [[ $out == *'not a Python environment'* && -f $repo/.venv/marker ]] \
        || { echo "a folder without pyvenv.cfg: expected exit 1 and nothing changed: exit $rc: $out"; return 1; }
}
t_setup_env_failures() {
    local d; d=$(workdir setup_env_failures)
    se_setup "$d"
    local repo out rc step expect
    repo=$(cd -- "$d/repo copy & ü" && pwd -P)
    SE_VERSION=3.9 se_run "$repo"
    (( rc == 1 )) && [[ $out == *'need Python 3.10 or later'* && ! -e $repo/.venv ]] \
        || { echo "python3 3.9: expected exit 1 and no .venv: exit $rc: $out"; return 1; }
    SE_MISSING='python3-opencv python3-pil' se_run "$repo"
    (( rc == 1 )) && [[ $out == *'sudo apt install python3-opencv python3-pil'* && ! -e $repo/.venv ]] \
        || { echo "OpenCV and Pillow missing: expected exit 1 naming both, and no .venv: exit $rc: $out"; return 1; }
    SE_VENV_FAIL=1 se_run "$repo"
    (( rc == 1 )) && [[ $out == *'sudo apt install python3-venv'* ]] \
        || { echo "venv fails: expected exit 1 naming python3-venv: exit $rc: $out"; return 1; }
    for step in 'SE_PIP_SELF_FAIL|pip could not update itself' \
                'SE_PIP_FAIL|pip could not install requirements-dev.txt' \
                'SE_PLAYWRIGHT_FAIL|Playwright could not download Chromium' \
                'SE_CHECK_FAIL|The environment check failed'; do
        expect=${step#*|}
        export "${step%%|*}=1"
        se_run "$repo"
        unset "${step%%|*}"
        (( rc == 1 )) && [[ $out == *"$expect"* && $out != *'is ready'* ]] \
            || { echo "${step%%|*}: expected exit 1, '$expect', no ready verdict: exit $rc: $out"; return 1; }
    done
}

# install_gpac.sh runs here sourced, with its prefix and link moved into a
# scratch folder and stand-ins for git, make, sudo, cc and pkg-config, so
# nothing is fetched, built or installed for real.
ig_setup() {  # ig_setup <dir>: the stand-ins, in "<dir>/fake bin"
    export IG_BIN="$1/fake bin" IG_LOG="$1/calls.log" IG_LINKDIR="$1/local bin"
    export IG_PREFIX="$1/opt & ü/gpac-26.07.0" IG_LINK="$1/local bin/MP4Box"
    export IG_COMMIT=a07cbfff238a331233e11e916f9fb185d5da8604
    mkdir -p -- "$IG_BIN" "$IG_LINKDIR"
    cat >"$IG_BIN/git" <<'FAKE'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >>"$IG_LOG"
case " $* " in
    *' clone '*)
        dir=${*: -1}
        mkdir -p -- "$dir"
        printf '#!/bin/sh\nexit 0\n' >"$dir/configure"
        chmod 755 "$dir/configure"
        ;;
    *' rev-parse '*) printf '%s\n' "$IG_COMMIT" ;;
esac
FAKE
    cat >"$IG_BIN/make" <<'FAKE'
#!/usr/bin/env bash
printf 'make %s\n' "$*" >>"$IG_LOG"
dest=''
for arg; do [[ $arg != DESTDIR=* ]] || dest=${arg#DESTDIR=}; done
if [[ -n $dest ]]; then
    mkdir -p -- "$dest$IG_PREFIX/bin"
    printf '#!/bin/sh\necho "MP4Box - GPAC version 26.07-rev0-ga07cbfff-master"\n' >"$dest$IG_PREFIX/bin/MP4Box"
    chmod 755 "$dest$IG_PREFIX/bin/MP4Box"
fi
FAKE
    cat >"$IG_BIN/sudo" <<'FAKE'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >>"$IG_LOG"
[[ ${1-} != -- ]] || shift
exec "$@"
FAKE
    printf '#!/bin/sh\nexit 0\n' >"$IG_BIN/cc"
    # shellcheck disable=SC2016 # the stand-in's own variable
    printf '#!/bin/sh\n[ -z "$IG_NO_ZLIB" ]\n' >"$IG_BIN/pkg-config"
    chmod 755 "$IG_BIN"/*
}
# ig_run: install_gpac.sh's main with the scratch prefix and link, after
# $IG_FIRST on PATH when set. Sets out, rc.
ig_run() {
    : >"$IG_LOG"
    # shellcheck disable=SC2016 # expanded by the inner bash
    out=$(PATH="${IG_FIRST:+$IG_FIRST:}$IG_LINKDIR:$IG_BIN:$PATH" timeout 60 bash -c \
        'source "$1" && PREFIX=$2 && LINK=$3 && main' _ "$ROOT/install_gpac.sh" "$IG_PREFIX" "$IG_LINK" \
        </dev/null 2>&1); rc=$?
    return 0
}

t_install_gpac_builds_and_links() {
    local d; d=$(workdir install_gpac)
    ig_setup "$d"
    local out rc
    ig_run
    (( rc == 0 )) && [[ $(tail -n 1 <<<"$out") == *'the tools find it as'* && -L $IG_LINK \
        && $(readlink -- "$IG_LINK") == "$IG_PREFIX/bin/MP4Box" && -x $IG_PREFIX/bin/MP4Box ]] \
        || { echo "a first install: expected the link to the prefix and the verdict last: exit $rc: $out"; return 1; }
    if ! grep -qF -- '--branch v26.07.0' "$IG_LOG" || ! grep -qE '^sudo -- cp ' "$IG_LOG" \
        || grep -qE '^sudo -- (git|make|\./configure)' "$IG_LOG"; then
        printf 'a first install: expected v26.07.0 built as the user and copied by sudo, got:\n%s\n' "$(<"$IG_LOG")"
        return 1
    fi
    ig_run
    if ! { (( rc == 0 )) && [[ $out == *'installed already'* ]]; } || grep -q '^git ' "$IG_LOG"; then
        echo "run again: expected nothing fetched or built: exit $rc: $out"
        return 1
    fi
    IG_FIRST="$d/apt bin"
    mkdir -p -- "$IG_FIRST"
    printf '#!/bin/sh\necho "MP4Box - GPAC version 2.2.1"\n' >"$IG_FIRST/MP4Box"
    chmod 755 "$IG_FIRST/MP4Box"
    ig_run
    IG_FIRST=''
    (( rc == 1 )) && [[ $out == *"The tools find $d/apt bin/MP4Box"* && $out == *'do not find it first'* ]] \
        || { echo "another MP4Box first on PATH: expected exit 1 naming it: exit $rc: $out"; return 1; }
    rm -rf -- "${IG_PREFIX%/*}" "$IG_LINK"
    IG_COMMIT=0000000000000000000000000000000000000000 ig_run
    (( rc == 1 )) && [[ $out == *'nothing was built'* && ! -e $IG_PREFIX && ! -L $IG_LINK ]] \
        || { echo "a tag naming another commit: expected exit 1 and nothing installed: exit $rc: $out"; return 1; }
}
t_install_gpac_leaves_other_things_alone() {
    local d; d=$(workdir install_gpac_other)
    ig_setup "$d"
    local out rc
    printf 'keep\n' >"$IG_LINK"
    ig_run
    if ! { (( rc == 1 )) && [[ $out == *'left alone'* && $(<"$IG_LINK") == keep ]]; } || grep -q '^git ' "$IG_LOG"; then
        echo "an MP4Box it did not make: expected exit 1 and it kept: exit $rc: $out"
        return 1
    fi
    rm -f -- "$IG_LINK"
    mkdir -p -- "$IG_PREFIX"
    ig_run
    if ! { (( rc == 1 )) && [[ $out == *'Remove it'* && -d $IG_PREFIX ]]; } || grep -q '^git ' "$IG_LOG"; then
        echo "a prefix without a working MP4Box: expected exit 1 and it kept: exit $rc: $out"
        return 1
    fi
    # Its MP4Box names the release but fails: it is not working either.
    mkdir -p -- "$IG_PREFIX/bin"
    printf '#!/bin/sh\necho "MP4Box - GPAC version 26.07-rev0-ga07cbfff-master"\nexit 42\n' >"$IG_PREFIX/bin/MP4Box"
    chmod 755 "$IG_PREFIX/bin/MP4Box"
    ig_run
    if ! { (( rc == 1 )) && [[ $out == *'Remove it'* && ! -e $IG_LINK ]]; } \
        || grep -q '^git ' "$IG_LOG"; then
        echo "an MP4Box that names the release but fails: expected exit 1 and it kept: exit $rc: $out"
        return 1
    fi
    rm -rf -- "${IG_PREFIX%/*}"
    IG_NO_ZLIB=1 ig_run
    if ! { (( rc == 1 )) && [[ $out == *"zlib's headers"*'sudo apt install build-essential pkg-config git zlib1g-dev'* ]]; } \
        || grep -q '^git ' "$IG_LOG"; then
        echo "no zlib headers: expected exit 1 naming the packages: exit $rc: $out"
        return 1
    fi
}

# tests/lib/python_env.sh puts .venv/bin first on PATH for the runners, unless
# python3 already is .venv's or .venv has no Python that runs.
t_python_env_puts_venv_first() {
    local d; d=$(workdir python_env)
    local root="$d/repo & ü" lib="$ROOT/tests/lib/python_env.sh" out rc
    # shellcheck disable=SC2016 # expanded by the inner bash
    local probe='before=$PATH; source "$1"; use_repo_venv "$2"
        [[ $PATH == "$before" ]] && printf "same " || printf "%s " "$(command -v python3)"
        printf "%s\n" "${VIRTUAL_ENV-unset}"'
    mkdir -p -- "$root/.venv/bin" "$root/tests/lib"
    printf '#!/bin/sh\nexit 0\n' >"$root/.venv/bin/python3"
    chmod 755 "$root/.venv/bin/python3"
    out=$(cd / && env -u VIRTUAL_ENV bash -c "$probe" _ "$lib" "$root")
    [[ $out == "$root/.venv/bin/python3 $root/.venv" ]] \
        || { echo "a .venv: expected its python3 first and VIRTUAL_ENV set, got: $out"; return 1; }
    out=$(env -u VIRTUAL_ENV PATH="$root/.venv/bin:$PATH" bash -c "$probe" _ "$lib" "$root")
    [[ $out == 'same unset' ]] || { echo "python3 already .venv's: expected no change, got: $out"; return 1; }
    rm -f -- "$root/.venv/bin/python3"
    ln -s -- "$d/no such python" "$root/.venv/bin/python3"
    out=$(env -u VIRTUAL_ENV bash -c "$probe" _ "$lib" "$root")
    [[ $out == 'same unset' ]] || { echo "its Python gone: expected no change, got: $out"; return 1; }
    rm -rf -- "$root/.venv"
    out=$(env -u VIRTUAL_ENV bash -c "$probe" _ "$lib" "$root")
    [[ $out == 'same unset' ]] || { echo "no .venv: expected no change, got: $out"; return 1; }

    # A runner uses it: run_python_tests.sh asks .venv's python3 for pytest.
    mkdir -p -- "$root/.venv/bin"
    # shellcheck disable=SC2016 # the stub's own variables
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$VENV_PYTHON_LOG"\nexit 1\n' >"$root/.venv/bin/python3"
    chmod 755 "$root/.venv/bin/python3"
    cp -- "$ROOT/tests/run_python_tests.sh" "$root/tests/"
    cp -- "$ROOT/tests/lib/python_env.sh" "$ROOT/tests/lib/pass_records.sh" "$root/tests/lib/"
    out=$(cd / && env -u VIRTUAL_ENV VENV_PYTHON_LOG="$d/venv-python.log" "$root/tests/run_python_tests.sh" 2>&1); rc=$?
    if ! { (( rc == 0 )) && [[ $out == *'pytest is not installed'*'tests/setup_env.sh'* ]] \
        && grep -qF 'import pytest' "$d/venv-python.log"; }; then
        echo "run_python_tests.sh did not ask .venv's python3 for pytest: exit $rc: $out"
        return 1
    fi
}
run_test 'setup_env: makes .venv, updates pip and the test tools, checks Chromium' timeout t_setup_env_new_and_update
run_test 'setup_env: an unsuitable .venv is made again only on y' script,timeout t_setup_env_other_python
run_test "setup_env: an active environment's python3 leads to its base Python" timeout t_setup_env_active_environment
run_test 'setup_env: a link or a folder that is no environment is left alone' script,timeout t_setup_env_leaves_other_things_alone
run_test 'setup_env: each failing step stops it without a ready verdict' timeout t_setup_env_failures
run_test 'python_env: runners put .venv first unless python3 already is it' env t_python_env_puts_venv_first
run_test 'install_gpac: builds the named release as the user, links it once' timeout t_install_gpac_builds_and_links
run_test 'install_gpac: an MP4Box or prefix it did not make is left alone' timeout t_install_gpac_leaves_other_things_alone

# Local suites run last, after everything that ships with the repository, so a
# failure in one is never mistaken for a failure of the portable suite. Each is
# sourced, not executed, so it registers with run_test and shares every helper
# here. A local test whose material is absent returns 77 to skip with a reason.
if ((${#LOCAL_SUITES[@]})); then
    IN_LOCAL_SUITE=true
    for local_suite in "${LOCAL_SUITES[@]}"; do
        # shellcheck disable=SC1090
        source "$local_suite" || {
            FAIL=$((FAIL+1))
            FAILURES+=("local suite ${local_suite##*/} -- could not be sourced")
        }
    done
fi

# The fixtures are inputs, never outputs: a tool that wrote back into the
# fixture directory would silently poison every later run.
if $FIXTURES_READY; then
    RUN=$((RUN+1))
    if $CHANGED_ONLY; then
        printf '  [%2d] %-56s ' "$RUN" 'fixtures unmodified by the run'
    else
        printf '  [%2d/%2d] %-50s ' "$RUN" "$TOTAL" 'fixtures unmodified by the run'
    fi
    # Checksums cover every fixture, including the container and chapter files
    # that a frame count cannot describe.
    if [[ ! -f $FIXTURES/.sha256 ]]; then
        integrity='fixture checksum manifest is missing -- regenerate the fixtures'
    elif [[ $(cat "$FIXTURES/.complete") != "$EXPECTED_SET" ]]; then
        integrity='fixture set version changed during the run'
    elif ( cd "$FIXTURES" && sha256sum --quiet --check .sha256 ) >/dev/null 2>&1; then
        integrity=''
    else
        altered=$( ( cd "$FIXTURES" && sha256sum --check .sha256 2>/dev/null ) \
            | grep -v ': OK$' | cut -d: -f1 | tr '\n' ' ')
        integrity="fixtures modified by the test run: ${altered:-unknown}"
    fi
    if [[ -z $integrity ]]; then
        PASS=$((PASS+1)); printf 'ok\n'
    else
        FAIL=$((FAIL+1)); FAILURES+=("$integrity")
        printf 'FAIL\n'; printf '          %s\n' "$integrity"
    fi
fi

printf '\nSummary\n  passed  %d\n  failed  %d\n  skipped %d\n' "$PASS" "$FAIL" "$SKIP"
$CHANGED_ONLY && printf '  unchanged %d (passed before with these exact inputs; --rerun-functional reruns them)\n' "$UNCHANGED"
if ((FAIL)); then
    printf '\n%d failure(s):\n' "$FAIL"
    printf '  - %s\n' "${FAILURES[@]}"
    exit 1
fi
printf '\nAll functional tests passed.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
