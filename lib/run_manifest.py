#!/usr/bin/env python3
"""Read and write a run's manifest, and render it for a person.

docs/output-layout.md describes the layout; this and run_lib.sh are the only
places that implement it, so the layout is defined once rather than reassembled
from string concatenation in every tool.

Every write goes through a temporary file and a rename, so an interrupted run
leaves either the previous manifest or the new one and never a truncated file.
A half-written manifest would make the run unreadable to the tools that adopt,
verify and export it, which is worse than an out-of-date one.

JSON rather than the AI pipeline's jq-driven equivalent: this repository already
depends on python3 throughout and does not use jq anywhere, so the layout is
shared without importing a new dependency into twenty-odd scripts.
"""
import argparse
import json
import os
import sys
import shlex
import tempfile
from datetime import datetime, timezone

__version__ = "1.0.0"

FIELDS = ("run_id", "class", "entry_point", "preservation_root", "started",
          "finished", "command", "settings", "sources", "videos", "artifacts",
          "notes")


def manifest_path(run_dir):
    return os.path.join(run_dir, "run.json")


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load(run_dir):
    path = manifest_path(run_dir)
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
            if not isinstance(data, dict):
                raise ValueError("manifest must be a JSON object")
            return data
    except FileNotFoundError:
        sys.exit("run_manifest: no manifest at %s" % path)
    except ValueError as exc:
        sys.exit("run_manifest: unreadable manifest %s: %s" % (path, exc))


def save(run_dir, data):
    path = manifest_path(run_dir)
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=directory, prefix="run.json.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=False)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def render_md(data):
    """The manifest as prose, for whoever opens the drive years from now.

    Written so the run explains itself with no access to this repository: what
    was processed, with what settings, and what the files beside it are.
    """
    lines = []
    lines.append("# %s" % data.get("run_id", "run"))
    lines.append("")
    state = "finished %s" % data["finished"] if data.get("finished") else "in progress"
    lines.append("A %s run by `%s`, started %s, %s."
                 % (data.get("class", "other"), data.get("entry_point", "?"),
                    data.get("started", "?"), state))
    lines.append("")
    if data.get("command"):
        lines.append("## Command")
        lines.append("")
        lines.append("```")
        lines.append(shlex.join(data["command"]))
        lines.append("```")
        lines.append("")
    if data.get("settings"):
        lines.append("## Settings")
        lines.append("")
        for key in sorted(data["settings"]):
            lines.append("- %s: %s" % (key, data["settings"][key]))
        lines.append("")
    if data.get("sources"):
        lines.append("## Sources")
        lines.append("")
        for src in data["sources"]:
            lines.append("- %s" % src)
        lines.append("")
    for key, heading in (("videos", "Videos"), ("artifacts", "Artifacts")):
        if data.get(key):
            lines.append("## %s" % heading)
            lines.append("")
            for item in data[key]:
                if isinstance(item, dict):
                    name = item.get("path", "?")
                    detail = item.get("detail")
                    lines.append("- %s%s" % (name, " — %s" % detail if detail else ""))
                    if item.get("completed") and item.get("source"):
                        lines.append("  - Completed from: %s" % item["source"])
                else:
                    lines.append("- %s" % item)
            lines.append("")
    if data.get("notes"):
        lines.append("## Notes")
        lines.append("")
        for note in data["notes"]:
            lines.append("- %s" % note)
        lines.append("")
    lines.append("Copy this directory to keep the run records and its contained outputs. "
                 "Sources and explicitly selected output paths outside this directory "
                 "must be retained separately.")
    lines.append("")
    return "\n".join(lines)


def write_md(run_dir, data):
    path = os.path.join(run_dir, "run.md")
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=directory, prefix="run.md.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(render_md(data))
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def cmd_init(args):
    # Resumption and child producers must never erase a run's history.
    if os.path.exists(manifest_path(args.run_dir)):
        data = load(args.run_dir)
        if data.get("class") != args.run_class or data.get("entry_point") != args.entry_point:
            sys.exit("run_manifest: run belongs to another entry point")
        data["finished"] = None
        data.setdefault("resumptions", []).append({"at": now(), "command": json.loads(args.command_json)})
        save(args.run_dir, data)
        write_md(args.run_dir, data)
        return
    data = {
        "run_id": os.path.basename(os.path.abspath(args.run_dir)),
        "class": args.run_class,
        "entry_point": args.entry_point,
        "preservation_root": args.preservation_root,
        "started": now(),
        "finished": None,
        "command": json.loads(args.command_json),
        "working_directory": os.getcwd(),
        "settings": {},
        "sources": [],
        "videos": [],
        "artifacts": [],
        "notes": [],
    }
    save(args.run_dir, data)
    write_md(args.run_dir, data)


def cmd_set(args):
    data = load(args.run_dir)
    value = json.loads(args.value)
    if args.key == "settings" and data.get("settings") and data["settings"] != value:
        if os.environ.get("VPT_ALLOW_SETTINGS_CHANGE") != "true":
            sys.exit("run_manifest: settings differ; use a new run directory")
        data.setdefault("settings_history", []).append({"at": now(), "settings": data["settings"]})
    data[args.key] = value
    save(args.run_dir, data)
    write_md(args.run_dir, data)


def cmd_append(args):
    data = load(args.run_dir)
    value = json.loads(args.value)
    items = data.setdefault(args.key, [])
    if value not in items:
        items.append(value)
    save(args.run_dir, data)
    write_md(args.run_dir, data)


def cmd_get(args):
    data = load(args.run_dir)
    value = data.get(args.key)
    if value is None:
        return 1
    print(value if isinstance(value, str) else json.dumps(value))
    return 0


def cmd_record_output(args):
    """Keep completed source/output associations after transient state is gone."""
    data = load(args.run_dir)
    output = os.path.abspath(args.output)
    if not os.path.isfile(output) or os.path.getsize(output) == 0:
        sys.exit("run_manifest: completed output is missing or empty: %s" % output)
    relative = os.path.relpath(output, args.run_dir)
    canonical = output if relative == ".." or relative.startswith(".." + os.sep) else relative
    items = []
    target = None
    for entry in data.get("videos", []):
        item = dict(entry) if isinstance(entry, dict) else {"path": entry}
        if os.path.realpath(os.path.join(args.run_dir, item["path"])) == os.path.realpath(output):
            if target is None:
                target = item
                items.append(target)
            else:
                for key, value in item.items():
                    target.setdefault(key, value)
        else:
            items.append(entry)
    if target is None:
        target = {}
        items.append(target)
    target.update(path=canonical, source=os.path.realpath(args.source), completed=True)
    data["videos"] = items
    save(args.run_dir, data)
    write_md(args.run_dir, data)


def cmd_source_output(args):
    data = load(args.run_dir)
    source = os.path.realpath(args.source)
    for item in reversed(data.get("videos", [])):
        if not isinstance(item, dict) or item.get("completed") is not True:
            continue
        if item.get("source") != source:
            continue
        output = os.path.abspath(os.path.join(args.run_dir, item["path"]))
        if os.path.isfile(output) and os.path.getsize(output) > 0:
            print(output)
            return 0
    return 1


def cmd_finish(args):
    data = load(args.run_dir)
    # Record output created by tools which write several artifacts in one pass.
    for directory, key in (("videos", "videos"), ("artifacts", "artifacts")):
        items = data.setdefault(key, [])
        recorded = {item.get("path") if isinstance(item, dict) else item for item in items}
        for root, dirs, files in os.walk(os.path.join(args.run_dir, directory)):
            for name in sorted(files):
                rel = os.path.relpath(os.path.join(root, name), args.run_dir)
                if rel not in recorded:
                    items.append({"path": rel})
    data["finished"] = now()
    save(args.run_dir, data)
    write_md(args.run_dir, data)


def runs_newest_first(root):
    """Read runs once and order by their start instants, independent of names.

    A missing or invalid start time cannot establish recency. Skip it with a
    warning rather than guessing from a custom directory name or file mtime.
    Equal instants use the directory name as a deterministic tie-breaker.
    """
    if not os.path.isdir(root):
        return []
    runs = []
    for name in os.listdir(root):
        run_dir = os.path.join(root, name)
        if not os.path.isfile(manifest_path(run_dir)):
            continue
        try:
            data = load(run_dir)
            value = data.get("started")
            if not isinstance(value, str):
                raise ValueError("started must be an ISO timestamp with a time zone")
            started = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if started.tzinfo is None:
                raise ValueError("started must include its time zone")
        except (OSError, ValueError, SystemExit) as exc:
            print(f"run_manifest: cannot order {run_dir} by started: {exc}", file=sys.stderr)
            continue
        runs.append((started, name, run_dir, data))
    runs.sort(key=lambda row: (row[0], row[1]), reverse=True)
    return [(run_dir, data) for _, _, run_dir, data in runs]


def cmd_adoptable(args):
    """Print the newest run that this invocation may continue into.

    A run is adoptable when it is unfinished, of the same class, and its
    settings match what the caller is about to do. Matching settings is what
    stops a resume with different options from appending incompatible output to
    an earlier run.
    """
    want = json.loads(args.settings)
    for run_dir, data in runs_newest_first(args.root):
        if data.get("finished") is not None:
            continue
        if data.get("class") != args.run_class:
            continue
        if data.get("settings") != want:
            continue
        print(run_dir)
        return 0
    return 1


def cmd_latest(args):
    """Print the newest run of a class, optionally matching settings.

    Auditing and exporting tools need to find a run without being told its id.
    Unlike adoption this does not require the run to be unfinished: a finished
    run is exactly what those tools want to look at.
    """
    want = dict(pair.split("=", 1) for pair in args.where) if args.where else {}
    for run_dir, data in runs_newest_first(args.root):
        if args.run_class and data.get("class") != args.run_class:
            continue
        settings = data.get("settings") or {}
        if any(str(settings.get(k)) != v for k, v in want.items()):
            continue
        print(run_dir)
        return 0
    return 1


def cmd_source_logs(args):
    source = os.path.realpath(args.source)
    for run, data in runs_newest_first(args.root):
        if data.get("class") != "capture":
            continue
        paths = [item.get("path", "") if isinstance(item, dict) else item
                 for item in data.get("videos", [])]
        paths = [os.path.realpath(os.path.join(run, path)) for path in paths]
        if source not in paths:
            continue
        logdir = os.path.join(run, "logs")
        if os.path.isdir(logdir):
            for filename in sorted(os.listdir(logdir)):
                if filename.endswith(".log"):
                    print(os.path.join(logdir, filename))
            return 0
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("source-logs")
    p.add_argument("root")
    p.add_argument("source")
    p.set_defaults(func=cmd_source_logs)

    p = sub.add_parser("init")
    p.add_argument("run_dir")
    p.add_argument("--class", dest="run_class", required=True)
    p.add_argument("--entry-point", required=True)
    p.add_argument("--preservation-root", required=True)
    p.add_argument("--command-json", default="[]",
                   help="the command line as a JSON array")
    p.set_defaults(func=cmd_init)

    p = sub.add_parser("set")
    p.add_argument("run_dir"); p.add_argument("key"); p.add_argument("value")
    p.set_defaults(func=cmd_set)

    p = sub.add_parser("append")
    p.add_argument("run_dir"); p.add_argument("key"); p.add_argument("value")
    p.set_defaults(func=cmd_append)

    p = sub.add_parser("get")
    p.add_argument("run_dir"); p.add_argument("key")
    p.set_defaults(func=cmd_get)

    p = sub.add_parser("record-output")
    p.add_argument("run_dir"); p.add_argument("source"); p.add_argument("output")
    p.set_defaults(func=cmd_record_output)

    p = sub.add_parser("source-output")
    p.add_argument("run_dir"); p.add_argument("source")
    p.set_defaults(func=cmd_source_output)

    p = sub.add_parser("finish")
    p.add_argument("run_dir")
    p.set_defaults(func=cmd_finish)

    p = sub.add_parser("latest")
    p.add_argument("root")
    p.add_argument("--class", dest="run_class")
    p.add_argument("--where", action="append",
                   help="settings key=value the run must match; repeatable")
    p.set_defaults(func=cmd_latest)

    p = sub.add_parser("adoptable")
    p.add_argument("root")
    p.add_argument("--class", dest="run_class", required=True)
    p.add_argument("--settings", required=True)
    p.set_defaults(func=cmd_adoptable)

    args = parser.parse_args()
    sys.exit(args.func(args) or 0)


if __name__ == "__main__":
    main()
