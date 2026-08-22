#!/usr/bin/env python3
"""
dv_repair_toggle.py - Switches a repaired DV capture between its repairs and
    the frames as captured, in place, and back again, from the sidecar
    folder kept beside it. It needs only Python 3 and those two files: keep a
    copy beside the captures and it works without the repository it came
    from.

A repair made by apply_repairs.py leaves two things beside the capture:
<stem>_repaired.dv, the capture with some frames' video repaired, and a
sidecar folder <capture>.dv-repair_<time> holding

  repair_record.json       "output": the repaired file's name, size and
                           SHA-256; "source": the capture the repair was made
                           on, with its SHA-256; "frame_bytes"; and "frames",
                           one entry per frame repaired: its number, where in
                           the folder that frame is kept as captured
                           ("original") and as repaired ("repaired"), and the
                           SHA-256 of each
  source_frames.sha256.gz  the SHA-256 of every frame of the capture, one a line
  original/f<frame>.dv     each repaired frame as captured, byte for byte
  repaired/f<frame>.dv     each repaired frame as repaired, byte for byte

Every other frame of the repaired file is the capture's own. Writing the
frames of original/ into it makes it the capture again, byte for byte;
writing those of repaired/ makes it the repaired file again.

What the file holds now -- `status` -- is read from the repaired frames
alone, each against its two SHA-256:

  REPAIRED  every recorded frame as repaired
  ORIGINAL  every recorded frame as captured
  MIXED     some each: frames backed out one by one (apply_repairs.py backout
            --frame), or a switch stopped part way
  UNKNOWN   some frame is neither: this program writes nothing to that file

A recorded frame whose bytes are the same as captured and as repaired (a fill
that changed no video segment) is either, and decides nothing; a record
whose every frame is so leaves the file UNCHANGED.

A frame being written when the machine stopped (power lost) is part as
captured and part as repaired, each 512-byte disk sector one or the other's.
Such a frame is recognised and finished by either switch; a frame with any
sector that is neither is UNKNOWN.

A switch (`original`, `repaired`, or `toggle` to the other state) checks
every recorded frame first, and every frame it is to write against the
record; anything amiss and nothing is written. It asks before writing (y or
n), writes the frames in place, flushes them to the disk, reads them back
from the disk, and keeps the file's modification time: a repaired DV keeps
its capture's. Each switch is logged in the sidecar folder's backout.json,
the log `apply_repairs.py backout` keeps too. The file keeps its name: a
_repaired.dv switched to ORIGINAL is still called _repaired.dv, and `status`
says what it holds. A switch stopped by Ctrl-C once it began writing prints
the command that finishes it -- `original` or `repaired`, never `toggle`,
which would switch a finished one back. `verify` reads every frame of the
file, recorded or not, against the record and the capture's checksums.

Which record: those beside the DV whose "output" names it. A record named in
a newer record's "supersedes" describes a file since replaced, and is left
out. Records of an earlier tool (version 1, dv_replace_frames.sh) hold no
per-frame checksums: they are listed, not switched. Where
two current records name one DV, --record picks which.

A repair made on a repaired file is a later layer of it: a record beside
the DV whose input is this record's output (by SHA-256), or the output of
one of those, and so on. A record with later layers is switched only when
every frame a later layer changed is as this record's input had it (its
source_frames.sha256.gz) -- every later layer switched to ORIGINAL first,
the newest first -- its own frames checked as ever. Only those frames are
read; anything else, and nothing is written.

Writing needs the drive writable; on a read-only mount this program says how
to remount it and writes nothing.

Usage:
    dv_repair_toggle.py status   [DV or FOLDER ...]
    dv_repair_toggle.py toggle   DV [--record DIR] [--yes]
    dv_repair_toggle.py original DV [--record DIR] [--yes]
    dv_repair_toggle.py repaired DV [--record DIR] [--yes]
    dv_repair_toggle.py verify   DV [--record DIR]

Exit status: 0 done, or nothing to do; 1 refused or failed; 2 usage;
3 not approved; 130 stopped by Ctrl-C.
"""
from __future__ import annotations

import argparse
import contextlib
import errno
import glob
import gzip
import hashlib
import json
import os
import shlex
import sys
from datetime import datetime, timezone

__version__ = "1.0.0"

RECORD = "repair_record.json"
LOG = "backout.json"              # apply_repairs.py backout logs here too
SECTOR = 512                      # the smallest unit a disk writes whole
CHUNK_FRAMES = 64                 # frames read at a time by verify
STATES = ("original", "repaired")
AS = {"original": "as captured", "repaired": "as repaired"}


def say(*args) -> None:
    print(*args, flush=True)


class Refused(Exception):
    """Nothing was written, for the reason given."""


class Stopped(KeyboardInterrupt):
    """Ctrl-C once a switch began writing: what to run to finish it."""


def command(*args: str) -> str:
    """The line that runs this program with `args` from the current folder."""
    return shlex.join(["python3", os.path.relpath(os.path.abspath(__file__)), *args])


def sha(data) -> str:
    return hashlib.sha256(data).hexdigest()


def spans(frames) -> str:
    """Frame numbers as runs: 3, 7-9."""
    out: list[str] = []
    run: list[int] = []
    for f in sorted(frames):
        if run and f == run[-1] + 1:
            run.append(f)
            continue
        if run:
            out.append(f"{run[0]}" if len(run) == 1 else f"{run[0]}-{run[-1]}")
        run = [f]
    if run:
        out.append(f"{run[0]}" if len(run) == 1 else f"{run[0]}-{run[-1]}")
    return ", ".join(out)


# ---------------------------------------------------------------- records

def made_name(record: dict) -> str:
    """The file name of the DV a record's repair made."""
    out = record.get("output")
    if isinstance(out, dict):
        return str(out.get("name") or "")
    return os.path.basename(str(out or ""))


def switchable(record: dict) -> bool:
    """A record keeping every repaired frame as captured and as repaired,
    with the SHA-256 of each."""
    frames = record.get("frames")
    return (isinstance(record.get("version"), int) and record["version"] >= 2
            and isinstance(record.get("output"), dict) and bool(record.get("frame_bytes"))
            and isinstance(frames, list) and bool(frames)
            and all(isinstance(fr, dict) and all(k in fr for k in ("frame", "original", "repaired",
                                                                      "original_sha256", "repaired_sha256"))
                    for fr in frames))


def records_in(folder: str) -> dict[str, tuple[list[str], list[str]]]:
    """The repair records in a folder, by the DV name each says it made:
    {name: (sidecar folders this program can switch, older ones it
    cannot)}. A record a newer one supersedes is left out."""
    found: dict[str, dict] = {}
    for path in sorted(glob.glob(os.path.join(glob.escape(folder), "*-repair_*", RECORD))):
        with contextlib.suppress(OSError, ValueError):
            with open(path, encoding="utf-8") as fh:
                record = json.load(fh)
            if isinstance(record, dict):
                found[os.path.dirname(path)] = record
    superseded = {os.path.basename(os.path.dirname(str(p)))
                  for sidecar, r in found.items() for p in r.get("supersedes") or []
                  if os.path.basename(os.path.dirname(str(p))) != os.path.basename(sidecar)}
    out: dict[str, tuple[list[str], list[str]]] = {}
    for sidecar, record in found.items():
        if os.path.basename(sidecar) in superseded or not made_name(record):
            continue
        current, older = out.setdefault(made_name(record), ([], []))
        (current if switchable(record) else older).append(sidecar)
    return out


def chosen_record(dv: str, record: str | None) -> str:
    """The sidecar folder a switch of `dv` reads: the one given, or the one
    current record beside it that names it."""
    if record:
        if not os.path.isfile(os.path.join(record, RECORD)):
            raise Refused(f"{record} holds no {RECORD}")
        return record
    current, older = records_in(os.path.dirname(os.path.abspath(dv))).get(os.path.basename(dv), ([], []))
    if len(current) == 1:
        return current[0]
    if current:
        listed = "\n".join(f"   {os.path.basename(c)}" for c in current)
        raise Refused(f"{len(current)} repair records name {dv}; give the one to switch with --record:\n{listed}")
    if older:
        raise Refused(f"the repair records naming {dv} ({', '.join(os.path.basename(o) for o in older)}) were "
                      "made by an earlier tool and keep no copies of the frames to switch between")
    raise Refused(f"no repair record beside {dv} names it; give its sidecar folder with --record")


class Repair:
    """A repaired DV and the record it is switched by."""

    def __init__(self, dv: str, sidecar: str):
        if not os.path.isfile(dv):
            raise Refused(f"{dv} is not a file")
        self.dv, self.sidecar = dv, sidecar
        try:
            with open(os.path.join(sidecar, RECORD), encoding="utf-8") as fh:
                self.record = json.load(fh)
        except (OSError, ValueError) as exc:
            raise Refused(f"{os.path.join(sidecar, RECORD)} cannot be read: {exc}") from None
        if not switchable(self.record):
            raise Refused(f"{os.path.join(sidecar, RECORD)} keeps no copies of the frames to switch between "
                          "(made by an earlier tool, or incomplete)")
        self.frame_bytes = int(self.record["frame_bytes"])
        self.frames = sorted(self.record["frames"], key=lambda fr: int(fr["frame"]))
        size = os.path.getsize(dv)
        if size != int(self.record["output"].get("size") or size):
            raise Refused(f"{dv} is {size} bytes; the repaired file was {self.record['output']['size']}")
        if any((int(fr["frame"]) + 1) * self.frame_bytes > size for fr in self.frames):
            raise Refused(f"{dv} is shorter than the frames its record repaired")

    def kept(self, fr: dict, which: str) -> bytes:
        """A frame as the sidecar folder keeps it, `which` "original" or
        "repaired", checked against its record."""
        path = os.path.join(self.sidecar, fr[which])
        try:
            with open(path, "rb") as fh:
                data = fh.read()
        except OSError as exc:
            raise Refused(f"{path} cannot be read: {exc.strerror}") from None
        if len(data) != self.frame_bytes or sha(data) != fr[which + "_sha256"]:
            raise Refused(f"{path} is not frame {fr['frame']} {AS[which]} as the record has it")
        return data

    def source_name(self) -> str:
        return os.path.basename(str((self.record.get("source") or {}).get("path") or ""))

    def manifest(self) -> list[str]:
        """The SHA-256 of every frame of this repair's input."""
        try:
            return read_manifest(os.path.join(self.sidecar, str(self.record.get("source_frames_sha256")
                                                                 or "source_frames.sha256.gz")))
        except (OSError, ValueError, EOFError) as exc:
            raise Refused(f"the capture's frame checksums in {self.sidecar} cannot be read: {exc}") from None


def later_layers(rep: Repair) -> list[tuple[str, dict]]:
    """The records beside the DV made on top of this one, into a file of the
    DV's name: from its output (by SHA-256), or from the output of one of
    those, and so on -- (sidecar folder, record), newest first."""
    folder, name = os.path.dirname(os.path.abspath(rep.dv)), os.path.basename(rep.dv)
    others = []
    for path in sorted(glob.glob(os.path.join(glob.escape(folder), "*-repair_*", RECORD))):
        if os.path.realpath(os.path.dirname(path)) == os.path.realpath(rep.sidecar):
            continue
        with contextlib.suppress(OSError, ValueError):
            with open(path, encoding="utf-8") as fh:
                record = json.load(fh)
            if switchable(record) and made_name(record) == name:
                others.append((os.path.dirname(path), record))
    outputs, found = {rep.record["output"].get("sha256")} - {None}, []
    grown = True
    while grown:
        grown = False
        for sidecar, record in others:
            if all(sidecar != f for f, _ in found) and (record.get("source") or {}).get("sha256") in outputs:
                found.append((sidecar, record))
                outputs.add(record["output"].get("sha256"))
                grown = True
    return found[::-1]


def under_later(rep: Repair, later: list[tuple[str, dict]]) -> list[int]:
    """The frames the later layers changed, outside this record's own, that
    are not as this record's input had them -- read from the disk, those
    alone: none once every later layer is switched to ORIGINAL."""
    own = {int(fr["frame"]) for fr in rep.frames}
    theirs = sorted({int(fr["frame"]) for _, record in later for fr in record["frames"]} - own)
    if not theirs:
        return []
    manifest = rep.manifest()
    out = []
    fd = os.open(rep.dv, os.O_RDONLY)
    try:
        from_disk(fd)
        for f in theirs:
            if f >= len(manifest) or sha(read_at(fd, rep.frame_bytes, f * rep.frame_bytes)) != manifest[f]:
                out.append(f)
    finally:
        os.close(fd)
    return out


def from_disk(fd: int) -> None:
    """The file's pages held in memory dropped, so the reads that follow come
    from the disk."""
    if hasattr(os, "posix_fadvise"):
        with contextlib.suppress(OSError):
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)


def read_at(fd: int, size: int, offset: int) -> bytes:
    parts, got = [], 0
    while got < size:
        part = os.pread(fd, size - got, offset + got)
        if not part:
            break
        parts.append(part)
        got += len(part)
    return b"".join(parts)


def torn(data: bytes, a: bytes, b: bytes, offset: int) -> bool:
    """Each disk sector of `data` (a frame at `offset` in its file) is `a`'s
    or `b`'s: a frame whose write from one to the other was cut off."""
    start = 0
    while start < len(data):
        end = min(len(data), start + SECTOR - (offset + start) % SECTOR)
        if data[start:end] != a[start:end] and data[start:end] != b[start:end]:
            return False
        start = end
    return True


def survey(rep: Repair) -> dict[int, str]:
    """Each recorded frame's state in the file now: "original",
    "repaired", "unchanged" (the repair left it as captured, so both),
    "between" (a write cut off) or "neither"."""
    out: dict[int, str] = {}
    fd = os.open(rep.dv, os.O_RDONLY)
    try:
        from_disk(fd)
        for fr in rep.frames:
            f = int(fr["frame"])
            data = read_at(fd, rep.frame_bytes, f * rep.frame_bytes)
            h = sha(data)
            if h == fr["original_sha256"] == fr["repaired_sha256"]:
                out[f] = "unchanged"
            elif h == fr["repaired_sha256"]:
                out[f] = "repaired"
            elif h == fr["original_sha256"]:
                out[f] = "original"
            elif torn(data, rep.kept(fr, "original"), rep.kept(fr, "repaired"), f * rep.frame_bytes):
                out[f] = "between"
            else:
                out[f] = "neither"
    finally:
        os.close(fd)
    return out


def overall(states: dict[int, str]) -> str:
    kinds = set(states.values()) - {"unchanged"}
    if "neither" in kinds:
        return "unknown"
    if not kinds:
        return "unchanged"
    if kinds == {"repaired"}:
        return "repaired"
    if kinds == {"original"}:
        return "original"
    return "mixed"


def describe(states: dict[int, str]) -> str:
    n = len(states)
    state = overall(states)
    same = [f for f, s in states.items() if s == "unchanged"]
    also = f"; the repair left {len(same)} of them unchanged ({spans(same)})" if same else ""
    if state == "unchanged":
        return f"UNCHANGED -- the repair left all {n} recorded frame(s) as captured"
    if state == "repaired":
        return f"REPAIRED -- all {n} recorded frame(s) as repaired" + also
    if state == "original":
        return f"ORIGINAL -- all {n} recorded frame(s) as captured" + also
    parts = []
    for kind, words in (("repaired", "as repaired"), ("original", "as captured"),
                        ("unchanged", "unchanged by the repair"),
                        ("between", "part written (a switch cut off)"), ("neither", "NEITHER")):
        frames = [f for f, s in states.items() if s == kind]
        if frames:
            parts.append(f"{len(frames)} {words} ({spans(frames)})")
    return f"{state.upper()} -- " + "; ".join(parts)


def notes(rep: Repair) -> list[str]:
    made = rep.record.get("repaired_at") or ""
    lines = [f"   record {os.path.basename(rep.sidecar)}" + (f", repaired {made}" if made else "")]
    if rep.source_name() == os.path.basename(rep.dv):
        lines.append("   as captured here means as this repair found it: its input was already a repaired file")
    return lines


# ---------------------------------------------------------------- commands

def status(paths: list[str], log=say) -> int:
    """What each repaired DV named, or found in each folder named, holds."""
    worst = 0
    for path in paths or ["."]:
        if os.path.isdir(path):
            folder, names = path, None
        else:
            folder, names = os.path.dirname(os.path.abspath(path)), [os.path.basename(path)]
        grouped = records_in(folder)
        if names is None:
            names = sorted(grouped)
            if not names:
                log(f"{folder}: no repair records")
        for name in names:
            dv = os.path.join(folder, name)
            current, older = grouped.get(name, ([], []))
            if not current and not older:
                log(f"{dv}: " + ("no repair record beside it names it" if os.path.exists(dv) else "not found"))
                worst = max(worst, 1)
                continue
            if not os.path.isfile(dv):
                log(f"{dv}: not here (named by {', '.join(os.path.basename(s) for s in current + older)})")
                continue
            for sidecar in current:
                try:
                    rep = Repair(dv, sidecar)
                    states = survey(rep)
                except Refused as exc:
                    log(f"{name}: [ERROR] {exc}")
                    worst = 1
                    continue
                log(f"{name}: {describe(states)}")
                for line in notes(rep):
                    log(line)
                if overall(states) == "unknown":
                    worst = 1
            for sidecar in older:
                log(f"{name}: earlier repair {os.path.basename(sidecar)} -- made by an earlier tool; "
                    "not switched by this program")
    return worst


def ask_yes_no(question: str) -> bool:
    """y or n: anything else, a bare Enter included, asks again. Keys typed
    before the question appeared are discarded; closed input refuses."""
    if sys.stdin.isatty():
        with contextlib.suppress(ImportError, OSError):
            import termios
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
    while True:
        print(f"{question} [y/n] ", end="", flush=True)
        line = sys.stdin.readline()
        if not line:
            print(flush=True)
            raise Refused("input closed before a y or n answer: nothing written")
        answer = line.strip().lower()
        if answer in ("y", "n"):
            return answer == "y"
        print("Answer y or n.", flush=True)


def mount_point(path: str) -> str:
    path = os.path.realpath(path)
    while not os.path.ismount(path):
        path = os.path.dirname(path)
    return path


def open_to_write(dv: str) -> int:
    try:
        return os.open(dv, os.O_RDWR)
    except OSError as exc:
        if exc.errno == errno.EROFS:
            mp = mount_point(dv)
            raise Refused(f"{dv} is on a read-only drive. Make it writable (sudo mount -o remount,rw {mp}), "
                          f"run this again, then make it read-only again (sudo mount -o remount,ro {mp}). "
                          "Nothing written.") from None
        raise Refused(f"{dv} cannot be written ({exc.strerror}): nothing written") from None


def write_at(fd: int, data: bytes, offset: int) -> None:
    done = 0
    while done < len(data):
        done += os.pwrite(fd, data[done:], offset + done)


def log_switch(rep: Repair, to: str, frames: list[int], finished: bool, log=say) -> None:
    path = os.path.join(rep.sidecar, LOG)
    entries = []
    with contextlib.suppress(OSError, ValueError):
        with open(path, encoding="utf-8") as fh:
            entries = json.load(fh)
    if not isinstance(entries, list):
        entries = []
    entries.append({"at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                    "tool": f"dv_repair_toggle.py {__version__}", "file": os.path.abspath(rep.dv), "to": to,
                    "frames": frames, "finished": finished})
    try:
        with open(path + ".tmp", "w", encoding="utf-8") as fh:
            json.dump(entries, fh, indent=2)
            fh.write("\n")
        os.replace(path + ".tmp", path)
    except OSError as exc:
        log(f"[WARN] the switch is made, but could not be logged in {path}: {exc.strerror}")


def switch(dv: str, record: str | None, to: str | None, yes: bool = False, log=say, ask=ask_yes_no) -> int:
    """The recorded frames of `dv` put `to` "original" or "repaired" --
    None, whichever it is not now."""
    rep = Repair(dv, chosen_record(dv, record))
    states = survey(rep)
    now = overall(states)
    name = os.path.basename(dv)
    later = later_layers(rep)
    first = (f": later repairs of it are beside it -- switch them to ORIGINAL first, the newest first: "
             f"{', '.join(os.path.basename(f) for f, _ in later)}") if later else ""
    if now == "unknown":
        bad = [f for f, s in states.items() if s == "neither"]
        raise Refused(f"{name}: {len(bad)} recorded frame(s) are neither as captured nor as repaired "
                      f"({spans(bad)}){first}: nothing written")
    under = under_later(rep, later)
    if under:
        raise Refused(f"{name}: {len(under)} frame(s) a later repair changed are not as this repair's input had "
                      f"them ({spans(under)}){first}: nothing written")
    if to is None:
        if now == "mixed":
            raise Refused(f"{name}: {describe(states)}\n"
                          "   Part one, part the other: say which to make it, original or repaired.")
        to = "original" if now == "repaired" else "repaired"
    todo = [fr for fr in rep.frames if states[int(fr["frame"])] not in (to, "unchanged")]
    log(f"{name}: {describe(states)}")
    for line in notes(rep):
        log(line)
    if not todo:
        log("Nothing to write: the repair changed none of its frames." if now == "unchanged" else
            f"Already {to.upper()}: nothing to write.")
        return 0
    data = {int(fr["frame"]): rep.kept(fr, to) for fr in todo}
    frames = sorted(data)
    log(f"   to make it {to.upper()}: {len(frames)} frame(s) written {AS[to]} ({spans(frames)}), in place")
    if not yes and not ask(f"Write {len(frames)} frame(s) into {dv}?"):
        log("Nothing written.")
        return 3
    given = ["--record", record] if record else []
    try:
        return put_frames(rep, data, to, given, log)
    except KeyboardInterrupt:
        raise Stopped(f"Stopped while writing: {name} may be part as captured, part as repaired. "
                      f"To finish making it {to.upper()}, run:\n   {command(to, dv, *given)}") from None


def put_frames(rep: Repair, data: dict[int, bytes], to: str, given: list[str], log=say) -> int:
    """`data` written into the DV frame by frame, in place, its times kept,
    and read back from the disk. `given`: the options naming its record."""
    dv, name, frames = rep.dv, os.path.basename(rep.dv), sorted(data)
    fd = open_to_write(dv)
    st = os.fstat(fd)
    begun: list[int] = []
    finished = False
    try:
        for f in frames:
            begun.append(f)
            write_at(fd, data[f], f * rep.frame_bytes)
        finished = True
    finally:
        if begun:
            os.utime(dv, ns=(st.st_atime_ns, st.st_mtime_ns))
        os.fsync(fd)
        os.close(fd)
        if begun:
            log_switch(rep, to, begun, finished, log)
    fd = os.open(dv, os.O_RDONLY)
    try:
        from_disk(fd)
        wrong = [f for f in frames if read_at(fd, rep.frame_bytes, f * rep.frame_bytes) != data[f]]
    finally:
        os.close(fd)
    if wrong:
        log(f"[ERROR] read back from the disk, {len(wrong)} frame(s) are not as written: {spans(wrong)}")
        return 1
    log(f"Wrote {len(frames)} frame(s), read back from the disk: {name} is {to.upper()}.")
    if to == "original":
        source = rep.source_name()
        log(f"   It holds {source}'s frames under the name {name}." if source and source != name else
            "   It holds the frames as this repair found them.")
    log(f"   To check every frame of the file (reads all {os.path.getsize(dv) / 1e9:.1f} GB): "
        f"{command('verify', dv, *given)}")
    return 0


def read_manifest(path: str) -> list[str]:
    with gzip.open(path, "rt", encoding="ascii") as fh:
        return fh.read().split()


def verify(dv: str, record: str | None, log=say) -> int:
    """Every frame of `dv` read from the disk: those the record repaired as
    captured or as repaired, every other the capture's."""
    rep = Repair(dv, chosen_record(dv, record))
    manifest = rep.manifest()
    fb, total = rep.frame_bytes, len(manifest)
    if os.path.getsize(dv) != total * fb:
        raise Refused(f"{dv} is {os.path.getsize(dv)} bytes; the capture was {total * fb}")
    recorded = {int(fr["frame"]): fr for fr in rep.frames}
    found: dict[str, list[int]] = {"original": [], "repaired": [], "unchanged": [], "differ": []}
    whole = hashlib.sha256()
    log(f"{os.path.basename(dv)}: reading all {total} frames from the disk")
    step = max(1, total // 10)
    fd = os.open(dv, os.O_RDONLY)
    try:
        from_disk(fd)
        n = 0
        while n < total:
            count = min(CHUNK_FRAMES, total - n)
            chunk = memoryview(read_at(fd, count * fb, n * fb))
            if len(chunk) != count * fb:
                raise Refused(f"{dv} could not be read whole at frame {n}")
            whole.update(chunk)
            for i in range(count):
                f, h = n + i, sha(chunk[i * fb:(i + 1) * fb])
                fr = recorded.get(f)
                if fr is None:
                    if h != manifest[f]:
                        found["differ"].append(f)
                elif h == fr["original_sha256"] == fr["repaired_sha256"]:
                    found["unchanged"].append(f)
                elif h == fr["repaired_sha256"]:
                    found["repaired"].append(f)
                elif h == fr["original_sha256"]:
                    found["original"].append(f)
                else:
                    found["differ"].append(f)
            if (n + count) // step > n // step and n + count < total:
                log(f"   {100 * (n + count) // total}%")
            n += count
    finally:
        os.close(fd)
    if found["differ"]:
        log(f"[ERROR] {len(found['differ'])} frame(s) are not as the record has them: {spans(found['differ'][:50])}"
            + (" ..." if len(found["differ"]) > 50 else ""))
        return 1
    digest = whole.hexdigest()
    others = total - len(recorded)
    if not found["repaired"]:
        same = digest == (rep.record.get("source") or {}).get("sha256")
        log(f"ORIGINAL -- every frame as captured: the file is {rep.source_name() or 'the capture'}, byte for byte"
            f" (SHA-256 {digest})" if same else
            f"ORIGINAL -- every frame as captured, frame by frame (SHA-256 {digest})")
    elif not found["original"]:
        same = digest == rep.record["output"].get("sha256")
        log(f"REPAIRED -- every frame as repaired: the file as the repair made it, byte for byte (SHA-256 {digest})"
            if same else f"REPAIRED -- every frame as repaired, frame by frame (SHA-256 {digest})")
    else:
        same = f", {len(found['unchanged'])} unchanged by the repair" if found["unchanged"] else ""
        log(f"MIXED -- {len(found['repaired'])} as repaired, {len(found['original'])} as captured "
            f"({spans(found['original'])}){same}; the other {others} frame(s) the capture's own")
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                epilog="Run `dv_repair_toggle.py COMMAND --help` for a command's options.",
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("status", help="what each repaired DV holds now (reads only its repaired frames)")
    s.add_argument("paths", nargs="*", metavar="DV or FOLDER", help="default: the current folder")
    for name, text in (("toggle", "switch to whichever state the DV is not in now"),
                       ("original", "put every repaired frame back as captured"),
                       ("repaired", "put every repaired frame back as repaired"),
                       ("verify", "read every frame of the DV against its record (minutes for a whole tape)")):
        s = sub.add_parser(name, help=text, description=text)
        s.add_argument("dv", metavar="DV", help="the repaired DV")
        s.add_argument("--record", metavar="DIR", help="its sidecar folder (default: the one beside it naming it)")
        if name != "verify":
            s.add_argument("--yes", action="store_true", help="write without asking")
    args = p.parse_args(argv)
    try:
        if args.cmd == "status":
            return status(args.paths)
        if args.cmd == "verify":
            return verify(args.dv, args.record)
        return switch(args.dv, args.record, None if args.cmd == "toggle" else args.cmd, args.yes)
    except Refused as exc:
        print(f"[ERROR] {exc}", file=sys.stderr, flush=True)
        return 1
    except OSError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr, flush=True)
        return 1
    except Stopped as exc:
        print(f"\n{exc}", file=sys.stderr, flush=True)
        return 130
    except KeyboardInterrupt:
        print("\nStopped." if args.cmd in ("status", "verify") else "\nStopped: nothing written.",
              file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    sys.exit(main())
