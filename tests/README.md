# Tests

## Development setup

The checks are made for Ubuntu 26.04, with its own Python and packages; on
GitHub they run there too, with Node.js 20.20.0. From the repository root,
install the system packages listed in [ci-apt-packages.txt](ci-apt-packages.txt),
build MP4Box with [install_gpac.sh](../install_gpac.sh), since Ubuntu 26.04 has
no gpac package, then make the test environment, `.venv`, with
[setup_env.sh](setup_env.sh):

```bash
sudo apt-get update
xargs sudo apt-get install -y --no-install-recommends < tests/ci-apt-packages.txt
./install_gpac.sh
tests/setup_env.sh
```

`.venv` sees `python3`'s own packages, so the tests use the numpy, OpenCV and
Pillow the tools use: Ubuntu's, as in the [main README](../README.md)'s
install command. `setup_env.sh` stops before changing anything when they are
missing. With another environment active, it uses the Python that environment
was made from. Into `.venv` it installs only the
[test tools](../requirements-dev.txt), which pin no versions, and it downloads
the Chromium the browser tests use. It then lists the versions and checks that
Chromium starts. Run it again to update pip and the test tools to their latest
versions; after a Python upgrade it offers to make `.venv` again. If Chromium
does not start on a machine without a desktop, its system libraries are
missing, and `sudo .venv/bin/python -m playwright install-deps chromium`
installs them on the Ubuntu releases Playwright supports.

Install Node.js 20.20.0 separately and put `node` on `PATH` for the JavaScript
tests. The shared [.flake8](../.flake8) configuration checks Python syntax,
invalid control flow and undefined names. It does not enforce the full set of
style rules.

## Running the checks

From the repository root. The runners use `.venv` by themselves, through
[python_env.sh](lib/python_env.sh), so nothing has to be activated:

```console
.venv/bin/python -m flake8 .          # Python error checks, also run by CI
./tests/fixtures/generate_fixtures.sh # media used by Python and functional tests
./tests/run_unit_tests.sh             # shell unit tests
./tests/run_python_tests.sh           # Python tests
./tests/run_tests.sh                  # conformance checks
./tests/run_functional_tests.sh       # functional tests
./tests/check_doc_links.py            # documentation links and anchors only
```

On Ubuntu 26.04, run the Python tests from VS Code's integrated terminal. Two
tests in `test_repair_sessions.py` mount temporary filesystems in an
unprivileged user namespace. Ubuntu's AppArmor blocks that in an ordinary
terminal, and allows it in programs whose AppArmor profile permits it, as VS
Code's does. Elsewhere the two tests are skipped, and with `--require-deps`,
which the local publication checks use, a skipped test fails the run. This
shows whether a terminal will do:

```bash
unshare --user --map-root-user --mount true && echo "namespaces work"
```

`check_doc_links.py` reports each broken link with its file, line and reason:
a missing file, a heading that does not exist, or a target git ignores and so
never publishes. Give it Markdown files to check just those; with none it
checks every published one. External links are counted but not fetched. The
conformance checks run it over every tracked Markdown file, so a broken link
fails them.

The Python, conformance and functional runners also take `-v` and
`--only PATTERN`. The Python runner also takes `--exclude PATTERN`, which
leaves out matching files and names them. Each suite has its own rerun
option; the archive options belong to the functional runner:

| Option | Effect |
|---|---|
| `--rerun-conformance` | recheck scripts unchanged since all their conformance checks passed |
| `--rerun-python` | rerun Python test files unchanged since they last passed |
| `--rerun-functional` | rerun functional tests unchanged since they last passed |
| `--local` | also run the real-archive tests, reusing their recorded passes |
| `--rerun-local` | the same, ignoring those passes |
| `--full-archive` | also run the exhaustive archive audits, which take hours (implies `--local`) |

Real-archive tests never run unless one of the last three is given.

Small synthetic media fixtures used by Python probes and functional tests can be generated
locally with `./tests/fixtures/generate_fixtures.sh`. See
[`fixtures/README.md`](fixtures/README.md) for their coverage and example uses.
The generated binaries are ignored because they are reproducible and include a
fixed-bitrate DV file; only the generator and documentation are committed.

## Local publication checks

The maintainer's local checks before committing and publishing use
`run_all_tests_wrapper.sh` and `prepublish_wrapper.sh`. These wrappers and
`tests/privacy_checks_wrapper.sh` are ignored, machine-local files and are
not included in a clone. Use the committed runners above on a fresh checkout.

When these local files are present:

```console
./run_all_tests_wrapper.sh              # privacy, whitespace, lint, unit, Python and conformance
./run_all_tests_wrapper.sh --functional # also functional tests whose inputs changed
```

`prepublish_wrapper.sh` calls `run_all_tests_wrapper.sh` for verification,
adding an RCS checkpoint. Verification is the default; an amend requires
`--amend` and is refused for a tip held by a remote-tracking branch. Publishing
is manual. The test options above are also accepted by these local wrappers.

## GitHub checks

[checks.yml](../.github/workflows/checks.yml) runs on pushes, pull requests and
manual dispatches, as four jobs side by side. Every job uses Ubuntu 26.04 with
its own Python, installs the shared [system package list](ci-apt-packages.txt),
builds MP4Box with [install_gpac.sh](../install_gpac.sh), and makes `.venv` with
[setup_env.sh](setup_env.sh), as on a development machine: the tests use
Ubuntu's numpy, OpenCV and Pillow. Every job also disables Python user-site
packages and automatic pytest plugin loading.

| Job | Runs |
|---|---|
| Lint, unit and conformance checks | flake8 with the same configuration as local checks, the shell unit tests, and the conformance checks, documentation links included |
| Python tests (repair tools) | The Python test files whose names contain `repair` (`--only repair`) |
| Python tests (other tools) | Every other Python test file (`--exclude repair`); its log names the files left out |
| Functional tests | Synthetic fixtures, then the functional suite |

The Python suite takes longest, so it runs as two parts, and a new test file
always lands in exactly one of them. Both parts generate fixtures for the
Python probe tests, install Node.js and Playwright's Chromium for the
JavaScript and browser tests, and check that unprivileged mount namespaces
work for the copy-back tests. They run under Xvfb, a virtual display, because
the DV repair viewer's tests open a Tk window. The lint job installs Node.js
for the JavaScript unit tests.

Every job starts by recording the machine it runs on: processor model, core
count, memory and free disk, in the job log and on the run's summary page.
Hosted runners vary in speed from run to run on the same code, so a slow run
can be matched to the hardware it got.

The workflow gives the virtual environment and Ubuntu's installed tools
precedence on `PATH`, retaining the selected Node.js version where it is
installed. This keeps runner-provided media tools and linters from overriding
the Ubuntu packages.

The unit, Python and
functional runners fail on a missing dependency or fixture (`--require-deps`,
`--require-fixtures`). The conformance runner has no such option: without
`shellcheck` it reports those checks as skipped and still passes, so the job
relies on the system package list installing `shellcheck`.

CI keeps pass records and generated run outputs under the runner's temporary
directory. It restores no test records and passes each suite's `--rerun-*`
option, so every test runs on each invocation. Local checks retain their
incremental pass records. No CI job uses the private privacy-check
script or asks for `--local` or `--full-archive`.

## Rerunning only what a change affects

The conformance checks of each script, each Python test file and each
functional test are recorded when they pass, with what they depended on:

- the repository files opened while they ran, and the listings of the
  directories read (counting visible subdirectories and `.py` and `.sh`
  files only, excluding hidden metadata/cache directories, `__pycache__`,
  `venv`, `node_modules` and generated test folders; a file actually read
  counts by content except under folders the watcher skips);
- the commands they use, by size and modification time;
- for conformance, the script's mode and the code of `run_tests.sh`;
- for Python, the installed packages and each third-party module the
  repository imports, by version and the file python3 loads, or as missing,
  so an upgraded, removed or shadowed numpy or cv2 reruns the tests
  (functional tests too, whose tools import them);
- for functional tests, the test's function body, every suite helper it calls,
  and the fixture manifest (`tests/fixtures/generated/.sha256`).

The files are observed, not declared. `tests/watch_file_access.py` uses
inotify to report what was opened under the repository between two markers,
so a check that reaches a file through another tool, a sourced library, an
imported module or a lifted function is recorded with all of them. Recording
happens on every run, whatever is selected; `tests/lib/pass_records.sh` holds
the shared code.

inotify does not say which process opened a file, so whatever another program
opens under the repository while a check runs is recorded with that check too.
Anything that walks the tree lists every folder: another `prepublish_wrapper.sh`
run copying the repository, `git status`, or an editor's indexing. A check
recorded during one depends on all of those listings and reruns more often than
it needs to, until it next passes undisturbed. `prepublish_wrapper.sh` runs the
suites in its own copy of the repository, which nothing else walks.

Discovery, directory signatures and the watcher share the exclusions in
`tests/watch_file_access.py`. Recursive CLI discovery and the Python import
scan prune those folders before entering them. Generated test folders excluded
are `tests/fixtures/generated`, `tests/coverage-shell`, `tests/coverage-html`,
`tests/local`, `tests/work`, `tests/tmp`, `tests/output`, `tests/results` and
`tests/artifacts`. The fixture manifest and installed Python environment are
tracked separately. The watcher still observes bytecode reads inside
`__pycache__` and records the corresponding source file, not the cache listing.

By default each runner recomputes those signatures and skips whatever still
matches. After editing `detect_dropouts.py`, only that script's conformance
checks, the Python test files that import it, and the functional tests that
run it are run again. A skipped script's conformance results are reported
from its record, so the tallies read the same either way. These always run:

- anything with no record: new tests and scripts, anything that failed last
  time, a Python test file in which a test was skipped, and anything never run
  on this machine;
- anything whose record was written from an incomplete observation, for
  example after the kernel dropped events.

On a machine with no records, the first run is therefore a full one. Each
`--rerun-*` option runs its suite in full, and combines with `--only` to force
particular files or tests. `run_coverage.sh` always passes
`--rerun-functional`, since a skipped test measures nothing.

Each Python test file runs in its own pytest process. Within one process, a
module imported by an earlier file is not opened again, so a later file
relying on it would be recorded without it.

The records are kept in `$VPT_TEST_CACHE_DIR`, by default
`${XDG_CACHE_HOME:-~/.cache}/video-preservation-tools/`, one file per suite.
They live outside the tree because the prepublication helpers test a throwaway
copy, and they are keyed by content, so the copy and the working tree share
them. Deleting a file makes that suite's next run a full one.

The records cannot see these, so a change to any of them needs the suite's
`--rerun-*` option, alone or with `--only`:

- files outside the repository, other than installed Python packages;
- top-level code in the functional runner outside any function;
- comments in a functional test: a comment-only edit does not count as a
  change.

Real-archive tests keep their own records and are never selected this way.
No `--rerun-*` option other than `--rerun-local` runs them: they load only with
`--local`, `--rerun-local` or `--full-archive`.

## Functional tests

The functional runner uses generated media to check the tools' output and
recovery behavior. Each test gets private copies of its fixtures, so a tool
that changes its input cannot affect another test.

| Area | Main checks |
|---|---|
| DV handling | Frame counts, byte-preserving splits and joins, trimming, and capture counters. |
| DVD extraction and editing | Title selection, audio mapping, corruption checks, GOP boundaries, splice seams, and source preservation. |
| Encoding | Frame count, audio origin and end, chapter keyframes, and verification of completed outputs. |
| Batch recovery | Resume without duplicate encodes; keep failed verification outputs; recover chapters and manifests after interruption. |
| Chapters | Alignment-based seeding, partial-tape coverage, frame placement, audit queues, review selection, and extraction. |
| Comparison and alignment | Offset signs, frame selection, saved sessions, blink navigation, and recovery after copy or storage failures. |
| Dropout analysis | Blank/flash, temporal, row-band, field and line signals; negative controls; DVD comparisons. |
| Capture scripts | Command construction, live progress reporting, stalls, and cleanup using simulated capture commands. |
| Input handling | Numeric values remain data; malformed input is refused; labels and paths survive quoting and JSON serialization. |
| Run storage | Manifest ownership, external output paths, scratch cleanup, dry runs, and read-only destinations. |

For individual assertions, see the named test functions and `run_test`
declarations in [run_functional_tests.sh](run_functional_tests.sh). The runner
prints each selected test's name. Use `--only` to focus on one area:

```bash
./tests/run_functional_tests.sh --only 'MPG seeding' --rerun-functional \
    --require-fixtures --require-deps
```

### Require every selected check to run

By default, missing fixtures or tools produce skips. A suite can therefore
exit successfully without exercising its selected workflows. For a release
check, generate fixtures first and require dependencies:

```bash
./tests/fixtures/generate_fixtures.sh
./tests/run_unit_tests.sh --require-deps
./tests/run_python_tests.sh --require-deps --rerun-python
./tests/run_tests.sh --rerun-conformance
./tests/run_functional_tests.sh --require-fixtures --require-deps --rerun-functional
```

Install ShellCheck before running conformance checks: that runner skips
ShellCheck when it is absent. A release run must also use an ordinary user
account, since a permission-refusal test cannot exercise its intended case as
root.

The functional runner's per-test declarations list the commands each test
needs. `--require-deps` turns unavailable dependencies and unexercised subcases
into failures. Exit status is 0 when all selected checks pass and 1 when any
fails.

## Local tests against real material

The committed suite uses synthetic fixtures and the dependencies listed above.
It needs no personal archive. Those fixtures do not carry real camcorder
metadata, so they cannot establish whether an archive's timestamps agree with
how its recordings are filed.

Tests that need real material live in `tests/local/*.sh`, which is gitignored.
They are opt-in: pass `--local` to the functional runner and it sources every
file it finds there after all the built-in tests, counting their `run_test`
declarations in the total. Without `--local` the directory is not read at all,
so the portable suite is the same run whether or not this machine holds an
archive, and no caller has to move the directory aside to get it.

```bash
tests/run_functional_tests.sh --require-fixtures --require-deps   # portable only
tests/run_functional_tests.sh --local --only 'real archive'        # archive pass
```

An exhaustive check that reads an entire archive uses the `full archive audit`
test-name prefix. The runner holds such tests back unless `--full-archive` is
given, so `--local` can never start one.

Successful real-archive results are cached by their test definition, declared
production-code dependencies, and declared executable tools. Archive media is
deliberately not part of the cache key: adding or replacing media does not start
hours of work automatically. Use `--rerun-local` to ignore the cache after a
deliberate archive change.

A local suite is sourced, not executed: it registers with `run_test` and uses
the same helpers, `$ROOT`, and `$TMPROOT` as everything else.

```bash
# tests/local/real_archive.sh
: "${VPT_REAL_MEDIA_ROOT:=/mnt/archive/Videos}"

t_real_avchd_groupings_agree() {
    [[ -d $VPT_REAL_MEDIA_ROOT/Sony ]] || { echo "no AVCHD archive"; return 77; }
    ...
}

run_test 'real archive: AVCHD by-day tree matches recorded times' \
    ffmpeg,ffprobe,exiftool,timeout t_real_avchd_groupings_agree
```

Two rules keep a local suite honest:

- **Return 77 when the material is absent**, with a reason. The machine that
  has the Digital8 captures may not have the AVCHD archive, and a local suite
  has to stay runnable on both. `--require-deps` promotes those skips to
  failures, so a release check cannot pass by skipping everything.
- **Locate material through a variable**, not a hard-coded path, so the same
  file works on another machine. `VPT_REAL_MEDIA_ROOT` is the convention.

Everything a local test writes belongs under `$TMPROOT`, and it must set its
own `TMPDIR` when the tool under test writes to a predictable place there --
otherwise it overwrites the operator's own working files while the suite runs.
The runner already redirects `VIDEO_PRESERVATION_ROOT` and `TMPDIR` for the
suite as a whole; a test that overrides either must point them somewhere
disposable.

Real material is never copied into the repository. A local test reads the
archive where it lives and writes only its own findings.

## What is covered

The conformance runner checks the interface and file hygiene required by
[Script conventions](../docs/SCRIPT_CONVENTIONS.md).

| Scope | Checks |
|---|---|
| Repository | A license is present; untracked files are reported. |
| Tracked files | No trailing whitespace or CRLF endings; a final newline is present. |
| Shell scripts | Bash syntax, shebang, executable mode, and ShellCheck at error severity. |
| Command-line interfaces | Help succeeds; unknown options exit 2 with a help hint; both version flags print `<program> 1.0.0`. |
| Python scripts | Compilation, executable mode, a source guard, and the same CLI contract, checked by the Python suite. |

Help and version checks invoke the tools with stdin closed and a ten-second
timeout. This catches dependency checks, banners or prompts that run before
argument parsing, as well as commands that hang.

## Unit tests

```console
./tests/run_unit_tests.sh
```

Shell unit tests source tools and call individual functions. They check:

- seconds arithmetic and keyframe selection at timestamps beyond the short
  fixtures' duration;
- each splice-seam decision, including branches a particular FFmpeg build
  may not reach in an end-to-end test;
- the corruption signatures used to recognize FFmpeg messages;
- source guards, so importing a tool's functions does not start its main work.

The report names the script and functions being exercised. The runner's
`--require-deps` option makes missing test dependencies fail the run.

## Python tests

```console
./tests/run_python_tests.sh
```

The runner executes each test file in its own pytest process and records its
dependencies. Each file runs through a symlink at the same relative path in a
scratch folder, from a scratch working directory. Run in place, pytest would
list every folder from the repository root down to the file, and a tested
tool's `python3 -` or `-c` would list the working directory, so every file would
depend on the listings of the root, `tests/` and `tests/python/`, and a new
test file or script there would rerun the whole suite. pytest therefore reads
no `conftest.py` or pytest configuration from the repository, and the runner
refuses to start while one exists. For a direct pytest run without incremental
pass records:

```console
python3 -m pytest tests/python -q
```

| Area | Examples of assertions |
|---|---|
| CLI contracts | Help, version output, unknown-option errors, and safe module imports. |
| DV integrity | Capture-counter gaps and repeats, truncated frames, and refusal to write DV through FFmpeg's DV muxer. |
| Audio timing | Encoder delay, audio origin, final sample time, container precision, and unusable probe results. |
| Chapters | Conversion, frame timing, bounds, metadata preservation, and verification after embedding. |
| Dropout decisions | Candidate ranking, alignment timelines, break anchors, decision persistence, and repair previews. |
| Recovery | Atomic records, retained outputs, interrupted publication, manifest updates, and invalidation after a file changes. |
| Repair and review interfaces | Frame selection, field views, saved decisions, browser controls, and undo operations. |

See [python/](python/) for the individual tests. Tests inject failures where a
normal run cannot reliably arrange them, including a signal immediately after
a filesystem rename. Recovery is checked against the resulting files, rather
than only against the return value of the interrupted operation.

### Verification and recovery contracts

An unreadable probe result must remain unknown. It must not become numeric
zero and accidentally approve a trim, duration check or disk-space estimate.
Tests supply missing, malformed and `N/A` results through controlled probes.

An output is accepted only after the required checks complete. Recovery tests
confirm that interrupted verification retains a discoverable output, that a
changed file is checked again, and that a finished encode can resume chapter
or manifest work without encoding again.

The meaning of `.unverified` depends on the producer:

- `enhance_video.sh` retains completed encodes whose checks did not finish;
  incomplete encodes are removed.
- Generated VHS adjustment scripts may retain incomplete work inside private
  `.in-progress.*` directories. Those files require manual inspection and are
  not resumed automatically.

### Capture progress

Progress reporting is tested separately from the captured bytes. Buffering or
incorrect parsing of carriage-return records can leave a valid DV file while
showing no useful live progress. Simulated capture commands exercise that
rendering path and the stall timeout without needing a physical camcorder.

## What is not covered

The portable tests use synthetic media. They cannot establish the condition
of a tape, the behavior of a physical capture device, or the readability of a
particular disc. Optional local suites cover archive-specific checks.

Some tools have only interface checks; others also have unit or end-to-end
coverage. A passing interface check establishes how a tool starts and handles
arguments, not whether every media workflow succeeds. Use the test sources
and the functional runner's named results to see what was exercised.

## Coverage

```console
./tests/run_coverage.sh            # summary
./tests/run_coverage.sh --html     # plus tests/coverage-html/
```

Python coverage uses coverage.py. Imported functions contribute to the report;
CLI checks that run a tool as a separate subprocess do not contribute coverage
for that subprocess. A low percentage can therefore coexist with useful CLI
checks.

Shell coverage uses kcov and writes `tests/coverage-shell/`. It runs the
functional suite with `--rerun-functional`, since reusing pass records would
measure no execution. Coverage runs are slower than ordinary tests.

kcov uses stdout for its own bookkeeping, so the functional runner reports on
stderr during coverage. Interleaved xtrace fragments can come from kcov rather
than from a test failure. When invoking kcov directly, name the suite itself;
wrapping it in `bash -c` measures the wrapper instead.

The coverage runner reports unavailable coverage tools as skipped. Install
kcov separately if you need the shell report.
