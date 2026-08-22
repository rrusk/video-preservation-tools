#!/usr/bin/env python3
"""Report which repository files are opened, test by test.

The functional suite runs its tests one at a time and asks this watcher which
files under the repository each one read: the tool it ran, every script that
tool ran or sourced, every Python module it imported. A test that passed is
recorded with those files, so a later run can tell whether anything it
depends on has changed without anyone listing the dependencies by hand.

The kernel's inotify interface does the observing, so nothing is injected into
the processes under test: no tracer, no wrapper, no interpreter hook. Tests
that signal process groups or drive a terminal behave exactly as they would
unwatched.

Protocol (stdout, one line each, flushed):
    READY               every directory is watched; tests may start
    MARK <name>         <name> was opened in the marker directory
    <relative path>     a file was opened; a directory ends with "/"
    OVERFLOW            the kernel dropped events; the current span is
                        incomplete and must not be trusted
A path is reported once between two marks. A compiled module
(__pycache__/name.cpython-*.pyc) is reported as the source it was compiled
from, because Python opens only the cache when it is current.

The watcher exits when its standard input closes, so it never outlives the
suite that started it.
"""
from __future__ import annotations

import argparse
import ctypes
import os
import re
import select
import struct
import sys

__version__ = "1.0.0"

IN_OPEN = 0x00000020
IN_CREATE = 0x00000100
IN_Q_OVERFLOW = 0x00004000
IN_ONLYDIR = 0x01000000
IN_ISDIR = 0x40000000
IN_CLOEXEC = 0o2000000
EVENT = struct.Struct("iIII")

# Never dependencies of a test (skipped_directory): hidden folders -- version
# control, tool caches, .venv; compiled-module caches, which the watcher alone
# enters, to report a module read from one as its source; installed
# environments; and, in SKIP_PATHS, the generated fixtures (their manifest is
# part of every record instead), coverage output, the machine-local suites and
# the other generated test folders.
SKIP_DIRS = {"__pycache__", "venv", "node_modules"}
SKIP_PATHS = {"tests/fixtures/generated", "tests/coverage-shell",
              "tests/coverage-html", "tests/local", "tests/work", "tests/tmp",
              "tests/output", "tests/results", "tests/artifacts"}
# pytest writes its rewritten modules through a temporary name ending in a
# number, so that form is mapped to its source too.
PYC = re.compile(r"^(?P<dir>(?:.*/)?)__pycache__/(?P<mod>[^/.]+)\..*\.pyc(?:\.\d+)?$")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="watch_file_access.py",
        description="Report files opened under ROOT, delimited by markers "
                    "opened in MARKS. Used by tests/run_functional_tests.sh.",
    )
    parser.add_argument("root", help="repository root to watch")
    parser.add_argument("marks", help="directory whose opened files are marks")
    parser.add_argument("-V", "--version", action="version",
                        version=f"%(prog)s {__version__}")
    return parser.parse_args(argv)


def skipped_directory(rel: str, *, watch_bytecode: bool = False) -> bool:
    """One directory policy for discovery, listing signatures and watching.

    Hidden directories are metadata, not discoverable repository code.
    The watcher alone enters __pycache__ to map reads back to source files;
    the cache directory's own listing is never an input.
    """
    rel = os.path.normpath(rel).replace(os.sep, "/")
    if rel == ".":
        return False
    return (any(part.startswith(".") or
                (part in SKIP_DIRS and not (watch_bytecode and part == "__pycache__"))
                for part in rel.split("/"))
            or any(rel == p or rel.startswith(p + "/") for p in SKIP_PATHS))


def repository_walk(root: str, *, watch_bytecode: bool = False):
    """Walk repository code without opening excluded subdirectories."""
    for here, subdirs, files in os.walk(root):
        rel = os.path.relpath(here, root)
        subdirs[:] = sorted(s for s in subdirs if not skipped_directory(
            os.path.join(rel, s), watch_bytecode=watch_bytecode))
        yield here, subdirs, files


def directory_entries(root: str, rel: str) -> list[str]:
    """Visible subdirectories and Python/shell names that discovery can see."""
    with os.scandir(os.path.join(root, rel)) as entries:
        return sorted(e.name for e in entries if (
            not skipped_directory(os.path.join(rel, e.name))
            if e.is_dir(follow_symlinks=False) else e.name.endswith((".py", ".sh"))))


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    root = os.path.realpath(args.root)
    marks = os.path.realpath(args.marks)
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(IN_CLOEXEC)
    if fd < 0:
        print(f"inotify_init1: {os.strerror(ctypes.get_errno())}", file=sys.stderr)
        return 1
    dirs: dict[int, str] = {}       # watch descriptor -> path relative to root
    mark_wd = -1

    def watch(rel: str) -> None:
        path = os.path.join(root, rel) if rel else root
        wd = libc.inotify_add_watch(fd, os.fsencode(path),
                                    IN_OPEN | IN_CREATE | IN_ONLYDIR)
        if wd >= 0:
            dirs[wd] = rel

    for here, _, _ in repository_walk(root, watch_bytecode=True):
        rel = os.path.relpath(here, root)
        rel = "" if rel == "." else rel
        watch(rel)
    mark_wd = libc.inotify_add_watch(fd, os.fsencode(marks), IN_OPEN | IN_ONLYDIR)
    if mark_wd < 0:
        print(f"cannot watch {marks}: {os.strerror(ctypes.get_errno())}",
              file=sys.stderr)
        return 1

    out = sys.stdout
    seen: set[str] = set()
    print("READY", file=out, flush=True)
    stdin = sys.stdin.fileno()
    while True:
        ready, _, _ = select.select([fd, stdin], [], [])
        if stdin in ready and not os.read(stdin, 4096):
            return 0
        if fd not in ready:
            continue
        data = os.read(fd, 65536)
        lines = []
        for offset in iter_events(data):
            wd, mask, _, length = EVENT.unpack_from(data, offset)
            raw = data[offset + EVENT.size:offset + EVENT.size + length]
            name = os.fsdecode(raw.rstrip(b"\0"))
            if mask & IN_Q_OVERFLOW:
                lines.append("OVERFLOW")
                continue
            if wd == mark_wd:
                if mask & IN_OPEN and name:
                    lines.append(f"MARK {name}")
                    seen.clear()
                continue
            parent = dirs.get(wd)
            if parent is None:
                continue
            rel = f"{parent}/{name}" if parent and name else (parent or name)
            if mask & IN_CREATE:
                # A directory made during the run -- typically a new
                # __pycache__ -- is read from by later tests.
                if mask & IN_ISDIR and not skipped_directory(rel, watch_bytecode=True):
                    watch(rel)
                continue
            if not mask & IN_OPEN:
                continue
            if mask & IN_ISDIR:
                if skipped_directory(rel):
                    continue
                # A directory reports its own opening twice: on its watch with
                # no name, and on its parent's. Keep the first; a listing of
                # the root has only the nameless form.
                if name or not parent:
                    rel = (rel + "/") if rel else "./"
                else:
                    continue
            else:
                match = PYC.match(rel)
                if match:
                    rel = f"{match['dir']}{match['mod']}.py"
                if skipped_directory(os.path.dirname(rel)):
                    continue
            if rel not in seen:
                seen.add(rel)
                lines.append(rel)
        if lines:
            out.write("\n".join(lines) + "\n")
            out.flush()


def iter_events(data: bytes):
    offset = 0
    while offset + EVENT.size <= len(data):
        yield offset
        offset += EVENT.size + EVENT.unpack_from(data, offset)[3]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
