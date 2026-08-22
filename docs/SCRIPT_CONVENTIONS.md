# Bash script conventions

These conventions make repository tools behave predictably without requiring
the user to learn a different command-line style for every script.

## Structure

- Put executable work in `main()`, `set` options, argument parsing and
  dependency checks included. Outside it there are only function definitions
  and assignments that run nothing (no `$( )` or `<( )`), so sourcing the file
  prints nothing, creates nothing, and leaves the caller's shell options and
  traps as they were.
- Every tool opens an outer `{` group before `main()` is defined and ends that
  group with the guard, with nothing after it, so Bash parses the whole file
  before any of it runs. `main` is called nowhere but the guard:

  ```bash
  {
  main() {
  ...
  }

  if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
      main "$@"
      exit $?
  fi
  } # end pre-parsed script group
  ```

  `tests/run_unit_tests.sh` checks all of this for every tracked script except
  the sourced libraries in `lib/` and `tests/lib/`: the structure from
  `shfmt`'s syntax tree, the rest by sourcing each tool in a scratch home. The
  check is skipped, and says so, where `shfmt` is not installed.
- Keep reusable functions focused, quote pathnames, use arrays for commands,
  and pass `--` before pathname operands when the called tool supports it.
- Use `set -euo pipefail`, but handle expected nonzero statuses explicitly.
- Git is the changelog. Put enduring explanations beside the relevant code,
  option, warning, or workflow documentation instead of keeping revision logs.

## Command line

- Accept `-h` and `--help`; print help to stdout and exit 0 before dependency
  checks or other work.
- Every tool declares a version and accepts `-V` and `--version`. Print
  exactly `<program> <version>` on one line and exit 0, and list the option
  in the help text. Shell tools declare it as `VERSION=` (or
  `SCRIPT_VERSION=`) at the start of a line; Python tools as `__version__`.
  The conformance suite checks all of this, so an unversioned tool fails the
  build rather than being quietly skipped.
- Put options before positional arguments in examples. Parsers should accept
  options in either position where doing so is unambiguous.
- Use consistent names: `--output`, `--output-dir`, `--start`, `--end`,
  `--duration`, `--dry-run`, `--force`, `--quiet`, and `--verbose`.
- Prefer positional arguments for primary inputs. Use named input options only
  when several roles would otherwise be ambiguous.
- Use exit 2 for command-line errors and print
  `Try 'script --help' for more information.` Do not print the full help text.
- Use exit 1 for processing failures and 0 for success.
- Do not retain obsolete aliases indefinitely. When an interface must change,
  update known callers and report the replacement clearly.

## Help layout

Use these sections as applicable, in this order:

1. `Usage`
2. `Description`
3. `Arguments`
4. `Options`
5. `Controls` for interactive tools
6. `Examples`
7. `Dependencies`

Keep workflow explanations in the relevant README rather than making `--help`
difficult to scan.

## Runtime behavior

- Check required dependencies before lengthy work. Name the missing command;
  do not silently substitute reduced functionality.
- Report detected and effective media settings before a long encode, including
  frame rate, scan/deinterlace behavior, dimensions, SAR/DAR, audio handling,
  output path, and resume position when relevant.
- Use `[INFO]`, `[WARNING]`, and `[ERROR]` consistently. Warnings and errors go
  to stderr. Summaries must identify items needing review, not only count them.
- Do not overwrite output without explicit authorization. Use `--force` where
  replacement is a legitimate operation and `--dry-run` where a useful plan can
  be produced without side effects.
- Prompt only with a controlling terminal. Noninteractive execution must either
  have an explicit option such as `--yes` or fail with actionable guidance.
- Use private `mktemp` work directories and traps that preserve the original
  exit status. Preserve useful diagnostics on failure when appropriate.
- A `mktemp` file that becomes a real output needs its mode set before the
  rename, because `mktemp` creates it 0600. Restore a replaced file's mode
  with `chmod --reference`, and give a newly created output `chmod 0644`.
  Private scratch files and state no other user reads may stay 0600.
- Long interactive workflows should save enough state to resume safely and
  state the precedence of explicit options, saved state, detected values, and
  defaults.
- Format computed numeric seconds with an explicit fixed decimal count wherever
  they are passed to a media tool or used for a boundary decision. awk's bare
  `print` sends such a value through `OFMT` (`%.6g`), which keeps six
  significant digits, so precision shrinks as a timestamp grows. Keep the format
  explicit even where the value currently passes through untouched, since only
  computed values are affected and a later edit can make it one. Deliberately
  integral values and textual timecodes are outside this rule.
- A non-predicate function's last command must not accidentally be a bare test.
  `[[ ... ]] && { ... }` in that position returns the test's status, so a
  successful run ends non-zero and `set -e` kills the caller silently. Use an
  `if` block or an explicit `return 0`. A predicate function may deliberately
  return the test status where callers consume it as such.

## Media and interactive terminology

- Identify views as left and right and report corresponding timestamps. Avoid
  unexplained relative terms such as “leading” and “lagging.”
- Distinguish stored dimensions, display dimensions, SAR, DAR, frame rate,
  field rate, container timestamps, and stream PTS.
- Accept seconds, `MM:SS`, and `HH:MM:SS.mmm` consistently where times are used,
  and state which timeline they reference.
- mpv workflow scripts disable mpv defaults and the user's input configuration,
  then implement the shared contract documented by `mpv-keybindings.md` in the
  video-preservation-tools repository. AI-side callers should discover those
  installed tools through `PATH`, not assume that repository is nested here.

## Minimum checks

For each changed script, test:

- `bash -n`
- `--help` and `--version`
- an unknown option and a missing required argument
- pathnames containing spaces, `&`, Unicode, and leading hyphens where relevant
- existing-output collision and interruption/cleanup paths where relevant
- ShellCheck, documenting intentional exceptions
- that sourcing the file defines its functions without running the tool, if any
  test reaches them that way: a guard on `main()` alone does not do this

Search repository callers, documentation, generated resume commands, symlinks,
and staged copies before changing an established interface.

## Follow-up

After the Bash cleanup is complete, review the repository's Python command-line
tools against the same user-facing conventions: help layout, option names,
positional arguments, exit statuses, dependency errors, logging, overwrite
safety, temporary files, interruption behavior, and pathname handling.
