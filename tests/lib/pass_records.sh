#!/usr/bin/env bash
# Pass records: rerun a check only when something it depends on has changed.
# Sourced by tests/run_tests.sh, tests/run_python_tests.sh and
# tests/run_functional_tests.sh.
#
# A check that passes is recorded with what it depended on, one line per
# input: "kind<TAB>item<TAB>signature". Two kinds come from here -- each
# repository file the check opened ("file", signed by content) and each
# directory it listed ("dir", signed by its listing) -- and the caller adds
# its own: the check's code, the tools it ran, the mode of a file. Lines of
# kind "result" are not inputs; they hold what the check reported, so a
# caller can repeat it without rerunning.
#
# The files are observed rather than declared. tests/watch_file_access.py
# reports what was opened under the repository between two markers, so a
# check that reaches a file through a sourced library, an imported module or
# another tool is recorded with it, and no list has to be kept by hand.
#
# The records live outside the repository because the prepublication helpers
# run the suites in a throwaway copy; a record written there would be lost.
# They are keyed by content and repository-relative paths, so the copy and
# the working tree share them.

# This is a sourced library; direct execution only exposes its identity/help.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
VERSION="1.0.0"
    case ${1:-} in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION" ;;
        -h|--help|'') printf 'Usage: source tests/lib/pass_records.sh\nPass-record helpers for the test runners.\n  -V, --version  Print the version.\n' ;;
        *) printf "[ERROR] unknown option: %s\n" "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
    exit 0
fi

PR_DIR=${VPT_TEST_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/video-preservation-tools}
PR_FILE=''
PR_ROOT=''
PR_MARKS=''
PR_SPAN=0
PR_RECORDING=false
# Discovery and directory signatures share the watcher's exclusion policy.
PR_POLICY_FILE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/watch_file_access.py

# pr_start <records file name> <repository root> <empty scratch directory>
# Starts the watcher. Without python3 or inotify nothing is recorded, and
# every check runs; PR_RECORDING says which.
pr_start() {
    PR_FILE="$PR_DIR/$1"; PR_ROOT=$2; PR_MARKS=$3
    command -v python3 >/dev/null 2>&1 || return 0
    mkdir -p -- "$PR_MARKS" || return 0
    coproc PR_WATCHER {
        exec python3 "$PR_ROOT/tests/watch_file_access.py" "$PR_ROOT" "$PR_MARKS" 2>/dev/null
    }
    local ready
    if read -r -t 30 -u "${PR_WATCHER[0]}" ready && [[ $ready == READY ]]; then
        PR_RECORDING=true
    fi
    return 0
}

# The watcher also exits when its input closes, which happens when the shell
# that started it does; this stops it sooner, from an EXIT trap.
pr_stop() {
    [[ -n ${PR_WATCHER_PID-} ]] && kill "$PR_WATCHER_PID" 2>/dev/null
    return 0
}

# pr_begin; <the check>; pr_opened -- prints what the check opened. Fails
# when the span cannot be trusted -- the kernel dropped events, or the
# watcher stopped answering -- so that no record is written from it.
pr_begin() {
    PR_SPAN=$((PR_SPAN + 1))
    $PR_RECORDING && : >"$PR_MARKS/b$PR_SPAN"
    return 0
}
pr_opened() {
    $PR_RECORDING || return 1
    local id=$PR_SPAN line inside=false
    : >"$PR_MARKS/e$id"
    while read -r -t 30 -u "${PR_WATCHER[0]}" line; do
        case $line in
            "MARK b$id") inside=true ;;
            "MARK e$id") return 0 ;;
            MARK\ *) ;;
            OVERFLOW) $inside && return 1 ;;
            *) $inside && printf '%s\n' "$line" ;;
        esac
    done
    PR_RECORDING=false
    return 1
}

# pr_tool_lines <command>... -- each command by resolved path, size and
# modification time: an upgrade reruns the checks that use it.
pr_tool_lines() {
    local tool resolved
    for tool in "$@"; do
        resolved=$(command -v "$tool" 2>/dev/null)
        if [[ -n $resolved && -f $resolved ]]; then
            printf 'tool\t%s=%s\t%s\n' "$tool" "$resolved" "$(stat -Lc '%s:%Y' -- "$resolved")"
        else
            printf 'tool\t%s\tmissing\n' "$tool"
        fi
    done
}

# pr_python_lines -- the Python environment the checks run in, which no file
# under the repository would show. One line signs the installed distributions
# the checks can load, with their versions: those providing the third-party
# modules the repository imports (found in its .py files), pytest and the
# plugins it loads by itself, and everything those require on this platform
# and Python, following the extras each requirement asks for (an optional
# extra nobody asks for is left out). A distribution nothing here needs -- one
# a system tool brought in, or one only Windows installs -- can be upgraded
# without rerunning anything. Then one line per imported
# third-party module, as python3 would load it: version and loaded file, or
# "missing". A check that passed with numpy or cv2 present reruns once one is
# removed, upgraded or shadowed by another copy. Without python3, one line
# says so.
pr_python_lines() {
    command -v python3 >/dev/null 2>&1 || { printf 'python\tpython3\tmissing\n'; return 0; }
    python3 - "$PR_ROOT" "$PR_POLICY_FILE" <<'PY'
import ast, hashlib, importlib.metadata as md, importlib.util, os, re, sys
root = sys.argv[1]
spec = importlib.util.spec_from_file_location("input_policy", sys.argv[2])
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)
names, local = set(), set()
for d, sub, files in policy.repository_walk(root):
    local.update(sub)
    for f in files:
        if not f.endswith(".py"):
            continue
        local.add(f[:-3])
        try:
            tree = ast.parse(open(os.path.join(d, f), encoding="utf-8").read())
        except (SyntaxError, UnicodeDecodeError, OSError, ValueError):
            continue
        for n in ast.walk(tree):
            if isinstance(n, ast.Import):
                names.update(a.name.split(".")[0] for a in n.names)
            elif isinstance(n, ast.ImportFrom) and n.module and not n.level:
                names.add(n.module.split(".")[0])
dist_of = md.packages_distributions()
third_party = sorted(names - local - set(sys.stdlib_module_names) - {"__future__"})


def key(name):  # a distribution name as pip compares them
    return re.sub(r"[-_.]+", "-", name).lower()


try:                                       # pytest requires it, so it is nearly always here
    from packaging.requirements import InvalidRequirement, Requirement
except ImportError:
    Requirement = None


def needed(requirement, extras):
    """(distribution, extras asked of it) for a requirement this Python installs
    for a distribution asked for with these extras, or None when its marker
    (platform, Python version, extra) rules it out here. Without the packaging
    library, or for a requirement it cannot read, every requirement counts,
    with its extras: more reruns, never a stale pass."""
    if Requirement is not None:
        try:
            req = Requirement(requirement)
        except InvalidRequirement:
            req = None
        if req is not None:
            if req.marker is not None:
                try:
                    if not any(req.marker.evaluate({"extra": e}) for e in ("", *sorted(extras))):
                        return None
                except Exception:          # a marker this packaging cannot evaluate counts
                    pass
            return key(req.name), frozenset(req.extras)
    found = re.match(r"\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*(?:\[([^]]*)\])?", requirement)
    if not found:
        return None
    return key(found.group(1)), frozenset(e.strip() for e in (found.group(2) or "").split(",") if e.strip())


installed = {}
for dist in md.distributions():            # sys.path order: the copy python3 loads comes first
    # A .dist-info folder without METADATA has no name (Ubuntu 26.04's
    # python3-tqdm installs one). Nothing can require a nameless distribution,
    # so it is left out. get() returns None for it where indexing warns.
    name = dist.metadata.get("Name")
    if name:
        installed.setdefault(key(name), dist)
queue = [(key(d), frozenset()) for name in third_party for d in dist_of.get(name, [])]
queue += [("pytest", frozenset())]
queue += [(k, frozenset()) for k, dist in installed.items()
          if any(ep.group == "pytest11" for ep in dist.entry_points)]
followed = {}                              # distribution -> the extras already followed
while queue:
    k, extras = queue.pop()
    if k not in installed or (k in followed and extras <= followed[k]):
        continue
    extras = extras | followed.get(k, frozenset())
    followed[k] = extras
    for requirement in installed[k].requires or []:
        follow = needed(requirement, extras)
        if follow:
            queue.append(follow)
dists = sorted(f"{installed[k].metadata['Name']}=={installed[k].version}" for k in followed)
print(f"packages\tpython\t{hashlib.sha256(chr(10).join(dists).encode()).hexdigest()}")
for name in third_party:
    try:
        spec = importlib.util.find_spec(name)
    except (ImportError, ValueError):
        spec = None
    if spec is None:
        print(f"module\t{name}\tmissing")
        continue
    versions = []
    for dist in sorted(set(dist_of.get(name, []))):
        try:
            versions.append(f"{dist}=={md.version(dist)}")
        except md.PackageNotFoundError:
            pass
    where = spec.origin or ""
    try:
        st = os.stat(where)
        where = f"{where}:{st.st_size}:{st.st_mtime_ns}"
    except OSError:
        pass
    print(f"module\t{name}\t{','.join(versions) or '-'}:{hashlib.sha256(where.encode()).hexdigest()[:16]}")
PY
}

# pr_path_lines <relative path>... -- a path ending in "/" is a directory,
# signed by its listing: a tool that discovers files there behaves
# differently when one is added. Only what can be discovered as code counts --
# visible subdirectories and .py and .sh files, except directories excluded
# by the shared watcher/discovery policy. Logs, metadata, installed
# environments and generated test folders do not change the listing.
# A file actually read counts by content, except under folders the watcher
# skips; installed Python packages are covered by pr_python_lines instead.
pr_path_lines() {
    local path
    local -a files=() directories=()
    for path in "$@"; do
        if [[ $path == */ ]]; then
            directories+=("$path")
        elif [[ -f $PR_ROOT/$path ]]; then
            files+=("$path")
        else
            printf 'file\t%s\tmissing\n' "$path"
        fi
    done
    if ((${#directories[@]})); then
        python3 - "$PR_ROOT" "$PR_POLICY_FILE" "${directories[@]}" <<'PY'
import hashlib, importlib.util, os, sys
root = sys.argv[1]
spec = importlib.util.spec_from_file_location("input_policy", sys.argv[2])
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)
for path in sys.argv[3:]:
    if policy.skipped_directory(path):
        continue
    if os.path.isdir(os.path.join(root, path)):
        names = "".join(name + "\n" for name in policy.directory_entries(root, path))
        signature = hashlib.sha256(os.fsencode(names)).hexdigest()
    else:
        signature = "missing"
    print(f"dir\t{path}\t{signature}")
PY
    fi
    if ((${#files[@]})); then
        ( cd "$PR_ROOT" && sha256sum -- "${files[@]}" ) \
            | awk '{ h = $1; sub(/^[^ ]+  /, ""); printf "file\t%s\t%s\n", $0, h }'
    fi
}

# pr_now <fixed lines> <path>... -- the current inputs, sorted.
pr_now() {
    local fixed=$1; shift
    { [[ -n $fixed ]] && printf '%s\n' "$fixed"; pr_path_lines "$@"; } | LC_ALL=C sort
}

pr_recorded() {  # pr_recorded <key> -> the record's lines, sorted, results included
    [[ -r $PR_FILE ]] || return 0
    awk -F '\t' -v k="$1" '$1 == k { print $2 FS $3 FS $4 }' "$PR_FILE" | LC_ALL=C sort
}

# pr_unchanged <key> <fixed lines>: true when a record exists and every input
# it lists still has the signature it had when the check passed.
pr_unchanged() {
    local recorded
    recorded=$(pr_recorded "$1" | grep -v $'^result\t')
    [[ -n $recorded ]] || return 1
    local -a paths=()
    mapfile -t paths < <(awk -F '\t' '$1 == "file" || $1 == "dir" { print $2 }' <<<"$recorded")
    [[ $(pr_now "$2" "${paths[@]}") == "$recorded" ]]
}

pr_results() {  # pr_results <key> -> "item<TAB>signature" for each result line
    pr_recorded "$1" | awk -F '\t' '$1 == "result" { print $2 FS $3 }'
}

# pr_record <key> <fixed lines> <result lines> <path>... -- replaces the
# check's record. Result lines are "item<TAB>value".
pr_record() {
    local key=$1 fixed=$2 results=$3; shift 3
    local -a lines=()
    mapfile -t lines < <(
        { pr_now "$fixed" "$@"
          [[ -n $results ]] && sed 's/^/result\t/' <<<"$results"
        } | awk -v k="$key" -v t="$(date --iso-8601=seconds)" '{ print k "\t" $0 "\t" t }'
    )
    pr_write "$key" "${lines[@]}"
}

pr_forget() { pr_write "$1"; }  # pr_forget <key> -- the check runs next time

# pr_write <key> [line]... replaces the key's lines, under a lock when flock
# is installed, since a manual run and a prepublication run may overlap.
pr_write() {
    local key=$1; shift
    local tmp lock_fd=''
    [[ -n $PR_FILE ]] || return 0
    mkdir -p -- "${PR_FILE%/*}" || return 0
    if command -v flock >/dev/null 2>&1; then
        exec {lock_fd}>>"$PR_FILE.lock" && flock "$lock_fd"
    fi
    if tmp=$(mktemp "$PR_FILE.XXXXXX"); then
        [[ -f $PR_FILE ]] && awk -F '\t' -v k="$key" '$1 != k' "$PR_FILE" >"$tmp"
        (($#)) && printf '%s\n' "$@" >>"$tmp"
        chmod 0644 -- "$tmp"
        mv -f -- "$tmp" "$PR_FILE"
    fi
    [[ -n $lock_fd ]] && exec {lock_fd}>&-
    return 0
}
