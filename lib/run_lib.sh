#!/usr/bin/env bash
# The run directory: creation, adoption, logging, manifest, and layout.
# Sourced by every entry point that produces durable output.
#
# docs/output-layout.md describes the layout. This file and run_manifest.py are
# the only places that turn it into paths, so the layout is defined once rather
# than reassembled from string concatenation in every tool.
#
# One run, one directory. Everything a run produces -- its videos, its logs, its
# manifest and its transient work -- lives under a single run id, so the run can
# be copied to an external device in one command and read there on its own.
# Splitting a run's video from its log across separate trees means a backup has
# to reconstruct which log belongs to which video, and that mapping is not
# recorded anywhere the drive carries.

# This is a sourced library; direct execution only exposes its identity/help.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
VERSION="1.0.0"
    case ${1:-} in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION" ;;
        -h|--help|'') printf 'Usage: source lib/run_lib.sh\nRun directory helpers.\n  -V, --version  Print the version.\n' ;;
        *) printf "[ERROR] unknown option: %s\n" "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
    exit 0
fi

# Callers must define die(). Guard against sourcing twice.
[[ -n ${RUN_LIB_SOURCED:-} ]] && return 0
RUN_LIB_SOURCED=1

RUN_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RUN_MANIFEST_TOOL="$RUN_LIB_DIR/run_manifest.py"

# The logical root shared by every video-preservation tool. The root or any of
# its children may be a symbolic link, so sources, runs and completed work can
# live on different filesystems while keeping one set of paths.
run_preservation_root() {
    printf '%s\n' "${1:-${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}}"
}

# The directory holding every run this repository creates. Nothing else lives
# here. The AI pipeline keeps its own runs in ai/ under the same root, and the
# two are separate because they are managed by separately installed tools.
run_root() {
    printf '%s/non-ai\n' "$(run_preservation_root "${1:-}")"
}

# A run id sorts chronologically and says what was processed:
#   <YYYYMMDD-HHMMSS>_<label>
# The label is sanitised because it is derived from a day name, a source
# filename or a tape label, any of which may contain characters that would make
# the id awkward as a path component.
run_make_id() {
    local label=$1 clean
    clean=$(printf '%s' "$label" | tr -c '[:alnum:]._-' '_' | sed 's/__*/_/g; s/^_//; s/_$//')
    [[ -n $clean ]] || clean=run
    local id base suffix=1
    base="$(date +%Y%m%d-%H%M%S)_$clean"
    id=$base
    while [[ -e "$(run_root)/$id" ]]; do
        suffix=$((suffix + 1)); id="${base}_$suffix"
    done
    printf '%s\n' "$id"
}

# Subdirectories are created on demand by whatever writes into them, so an
# absent directory means nothing was written there: a run that never resumed has
# no state/, and a finished run has no work/.
run_videos_dir()    { printf '%s/videos\n' "$1"; }
run_artifacts_dir() { printf '%s/artifacts\n' "$1"; }
run_logs_dir()      { printf '%s/logs\n' "$1"; }
run_state_dir()     { printf '%s/state\n' "$1"; }
run_work_dir()      { printf '%s/work\n' "$1"; }
run_manifest()      { printf '%s/run.json\n' "$1"; }
run_log_path()      { printf '%s/run.log\n' "$1"; }

# Everything recorded about processing one source lives together, named for the
# source rather than for the moment the log was archived. This is for a driver
# with several sources to keep apart; a run with a single source writes its logs
# directly into logs/, since the extra level would only repeat the name the run
# directory already carries.
run_source_log_dir() {
    local run_dir=$1 source_path=$2 stem
    stem=$(basename -- "$source_path"); stem=${stem%.*}
    printf '%s/logs/%s\n' "$run_dir" "$stem"
}

run_create() {
    local run_dir=$1
    mkdir -p -- "$run_dir" || return 1
    printf '%s\n' "$run_dir"
}

# A run records work. One that was declined at the preflight prompt, or
# refused before any encode started, records nothing, and leaving it beside
# real runs is clutter that the next listing has to explain away. Callers use
# this only for a run they created in this invocation; a resumed or adopted
# run is someone else's record. The videos and artifacts check is a guard,
# not the rule: anything produced makes the run a record and it stays.
run_discard_unstarted() {
    local run_dir=$1
    [[ -d $run_dir ]] || return 0
    if find "$run_dir/videos" "$run_dir/artifacts" -type f -print -quit 2>/dev/null | grep -q .; then
        return 1
    fi
    rm -rf -- "$run_dir"
}

# --- Manifest ----------------------------------------------------------------

run_manifest_init() {
    # run_manifest_init <run_dir> <class> <entry_point> <root> [command...]
    local run_dir=$1 class=$2 entry=$3 root=$4; shift 4
    python3 "$RUN_MANIFEST_TOOL" init "$run_dir" --class "$class" \
        --entry-point "$entry" --preservation-root "$root" \
        --command-json "$(run_json_array "$entry" "$@")"
}

run_manifest_set() {
    # run_manifest_set <run_dir> <key> <json value>
    python3 "$RUN_MANIFEST_TOOL" set "$1" "$2" "$3"
}

run_manifest_append() {
    # run_manifest_append <run_dir> <key> <json value>
    python3 "$RUN_MANIFEST_TOOL" append "$1" "$2" "$3"
}

run_manifest_get() {
    python3 "$RUN_MANIFEST_TOOL" get "$1" "$2"
}

run_manifest_finish() {
    python3 "$RUN_MANIFEST_TOOL" finish "$1"
}

# Renames one of the run's videos, and its entry in the run manifest.
run_rename_video() {
    # run_rename_video <run_dir> <old path> <new path>
    mv -- "$2" "$3" || return 1
    run_update_video_path "$1" "$2" "$3"
}

# Also usable after the file moved but its manifest update failed.
run_update_video_path() {
    run_manifest_set "$1" videos "$(python3 -c 'import json,os,sys
run,old,new=sys.argv[1:]
data=json.load(open(os.path.join(run,"run.json")))
items=[]; target=None
rel=os.path.relpath(new,run)
canonical=os.path.abspath(new) if rel==".." or rel.startswith(".."+os.sep) else rel
for entry in data.get("videos",[]):
    item=dict(entry) if isinstance(entry,dict) else {"path":entry}
    actual=os.path.realpath(os.path.join(run,item.get("path","")))
    if actual in (os.path.realpath(old),os.path.realpath(new)):
        item["path"]=canonical
        if target is None:
            target=item; items.append(target)
        else:
            for key,value in item.items(): target.setdefault(key,value)
    else:
        items.append(entry)
print(json.dumps(items))' "$1" "$2" "$3")"
}

run_unverified_path() {
    local candidate="$1.unverified" base number=1
    if [[ -e "$candidate" || -L "$candidate" ]]; then
        base="$candidate.$(date +%Y%m%d_%H%M%S)"
        candidate=$base
        while [[ -e "$candidate" || -L "$candidate" ]]; do
            candidate="$base.$number"; number=$((number + 1))
        done
    fi
    printf '%s\n' "$candidate"
}

# Per-source recovery state is independent of stdout and any logging pipe.
# The alternate path covers an interrupted rename or a failed manifest update.
run_save_encode_state() {
    # STATE unverified|verified PATH FINAL [ALTERNATE [CHAPTERS ORIGIN GENPTS]]
    python3 - "$@" <<'PY'
import json, os, sys, tempfile
state, phase, path, final, *extra = sys.argv[1:]
if phase not in ("unverified", "verified"):
    sys.exit("invalid encode recovery phase")
folder = os.path.dirname(os.path.abspath(state))
os.makedirs(folder, exist_ok=True)
data = {"phase": phase, "path": os.path.abspath(path), "final": os.path.abspath(final),
        "alternate": os.path.abspath(extra[0]) if extra and extra[0] else ""}
if os.path.isfile(state):
    with open(state, encoding="utf-8") as f:
        previous = json.load(f)
    data["metadata"] = previous.get("metadata", {})
else:
    previous = {}
data["recorded"] = (data["path"] if data["path"] != data["final"] else
                    previous.get("recorded", previous.get("path", data["path"])))
if len(extra) > 1:
    data["metadata"] = {"chapters": extra[1], "origin": extra[2], "genpts": extra[3] == "true"}
existing = next((p for p in (data["path"], data["alternate"]) if p and os.path.isfile(p)), "")
if existing:
    st = os.stat(existing)
    data["identity"] = [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns]
fd, tmp = tempfile.mkstemp(prefix=".encode-state-", dir=folder)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, state)
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    raise
PY
}

run_read_encode_metadata() {
    # Emits chapters, origin, genpts and availability of the output filesystem.
    python3 - "$1" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
meta = data.get("metadata", {})
chapters, origin = meta.get("chapters", ""), meta.get("origin", "")
if not isinstance(chapters, str) or not isinstance(origin, str):
    sys.exit("invalid encode recovery metadata")
expected_dev = (data.get("identity") or [None])[0]
available = True
for path in (data["path"], data["alternate"], data["final"]):
    if not path:
        continue
    parent = os.path.dirname(path)
    if not os.path.isdir(parent) or (expected_dev is not None and os.stat(parent).st_dev != expected_dev):
        available = False
genpts = ("true" if meta["genpts"] else "false") if "genpts" in meta else ""
for value in (chapters, origin, genpts, "available" if available else "unavailable"):
    sys.stdout.buffer.write(os.fsencode(value) + b"\0")
PY
}

run_read_encode_state() {
    # Emits NUL-separated phase, existing file, final name, recorded path.
    python3 - "$1" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
if data["phase"] not in ("unverified", "verified"):
    sys.exit("invalid encode recovery phase")
for key in ("path", "final", "alternate"):
    if not isinstance(data[key], str) or ((key != "alternate" or data[key]) and not os.path.isabs(data[key])):
        sys.exit("invalid encode recovery path")
actual = next((p for p in (data["path"], data["alternate"]) if p and os.path.isfile(p) and os.path.getsize(p)), "")
if actual and data["phase"] == "verified":
    st = os.stat(actual)
    if data.get("identity") != [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns]:
        data["phase"] = "unverified"
for value in (data["phase"], actual, data["final"], data.get("recorded", data["path"])):
    sys.stdout.buffer.write(os.fsencode(value) + b"\0")
PY
}

# A run is adoptable when it is unfinished, of the same class, and configured
# the same way, which is what lets an interrupted batch continue into its
# existing directory instead of opening a second one beside it.
run_find_adoptable() {
    # run_find_adoptable <root> <class> <settings json>
    python3 "$RUN_MANIFEST_TOOL" adoptable "$1" --class "$2" --settings "$3"
}

# The newest run of a class, whether or not it finished. Auditing and exporting
# read a completed run, which adoption deliberately refuses to return.
run_find_latest() {
    # run_find_latest <root> <class> [settings-key=value ...]
    local root=$1 class=$2; shift 2
    local -a where=()
    local pair
    for pair in "$@"; do where+=(--where "$pair"); done
    python3 "$RUN_MANIFEST_TOOL" latest "$root" --class "$class" ${where[@]+"${where[@]}"}
}

# Quote a value for the manifest without depending on jq.
run_json_string() {
    python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"
}

run_json_array() {
    python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"
}

# --- Logging -----------------------------------------------------------------
#
# One continuous log per run, kept beside the output it describes. Appended
# rather than truncated so a resumed run keeps the record of its earlier
# attempts: what a run did the first time is part of what the directory has to
# explain.
run_begin_log() {
    local run_dir=$1 log
    log=$(run_log_path "$run_dir")
    mkdir -p -- "$(dirname -- "$log")" || return 1
    exec > >(tee -a "$log") 2>&1
    printf 'Run:     %s\n' "$(basename -- "$run_dir")"
    printf 'Started: %s\n' "$(date --iso-8601=seconds)"
    printf 'Log:     %s\n' "$log"
}

# Hold ownership for the entire invocation, including inherited child processes.
# Never unlink this file: replacing its inode would defeat exclusion.
run_validate_id() {
    [[ $1 != . && $1 != .. && $1 =~ ^[[:alnum:]_.-]+$ ]] || {
        printf '[ERROR] Run id must be a single filename component: %s\n' "$1" >&2
        return 1
    }
}

# Complete an artifact-producing entry point without replacing its own traps.
# Call at its successful endpoint; failed invocations retain an unfinished manifest.
run_record_artifact() {
    local run_dir=$1 path=$2
    run_manifest_append "$run_dir" artifacts "$(python3 -c 'import json,os,sys; print(json.dumps({"path":os.path.relpath(sys.argv[2],sys.argv[1])}))' "$run_dir" "$path")"
}

# Start a standalone report/extraction run after argument validation. Explicit
# output paths remain supported and are recorded as external references.
run_start() {
    local class=$1 label=$2 entry=$3; shift 3
    RUN_DIR="$(run_root)/$(run_make_id "$label")"
    run_create "$RUN_DIR" >/dev/null || return 1
    run_manifest_init "$RUN_DIR" "$class" "$entry" "$(run_preservation_root)" "$@" || return 1
    run_begin_log "$RUN_DIR"
}
