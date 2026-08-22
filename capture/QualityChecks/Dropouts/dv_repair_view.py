#!/usr/bin/env python3
"""
dv_repair_view.py - Shows what was repaired in the DV captures beside it:
    each repaired frame before and after its repair, side by side, with the
    frames around it, and what the repair was for. It needs only Python 3
    with tkinter, ffmpeg, and the sidecar folders the repairs left: keep a
    copy beside the captures and it works without the repository it came
    from. It reads and never writes.

What it reads. A repair made by apply_repairs.py leaves beside the capture
<stem>_repaired.dv and a sidecar folder <capture>.dv-repair_<time>. The
folder holds repair_record.json: each repaired frame's number and time, how
it was repaired, the picture rows filled, and the findings that asked for
it. It also holds each repaired frame twice, byte for byte:
original/f<frame>.dv as the repair found it and repaired/f<frame>.dv as
repaired. Every other frame of the repaired DV is the capture's own, so the
frames around a repair are read from the DV itself. A DV frame is a fixed
number of bytes, so frame N is read exactly where it lies. A repaired
frame's pictures come from its sidecar folder, not from the DV. They are
the same whether the DV holds its repairs now or has been switched back to
the frames as captured (dv_repair_toggle.py), and the window says which the
DV holds.

A DV repaired more than once has a record for each repair, each made on the
file the one before made; they are linked by their SHA-256, not their times.
Where a later repair changed a frame an earlier one had repaired, its left
picture is the frame as the earlier repair left it, and says so. A record of
the earlier tool dv_replace_frames.sh keeps no copy of the frame as
captured. Its frames are listed and shown as repaired, the left picture
naming what is missing. A record a newer one supersedes, and a sidecar
folder that cannot be read, are left out; the window and --list name each.

The window. The list at the bottom left holds every repaired DV, its
repairs, and each frame repaired, by time. Choosing a frame shows it: on the
left as before the repair, on the right as repaired. Pictures keep the
shape of the pixels the DV stores, which are 8:9, so a picture looks 12% too
wide. Red bars in the margins mark the rows the repair filled. The text
beside the list says how the frame was repaired, what found it, what the DV
holds there now, and which repair folder records it. The bar between the
pictures and the list sits just under the pictures, and moves with them, so
the list and its text take the rest of the window. Dragged, it stays where
it is put.

  Previous frame, Next frame    a frame back or on in the DV, either side
                                of the repair; a frame no repair changed is
                                the capture's own, the same on both sides
  Back to the repair            the frame chosen in the list again
  Previous repair, Next repair  the repaired frame before or after it in the
                                list
  Go to                         a time typed as h:mm:ss.sss, m:ss or
                                seconds, or a frame number: that frame of
                                the DV, the nearest repaired frame chosen in
                                the list
  Side by side, Blink           the two pictures beside each other, or one
                                place showing each in turn twice a second
  All lines, Even lines, Odd lines  the whole picture, or one field alone,
                                each of its lines shown twice: a repair made
                                from the other field shows plainly here
  Fit window, 1x, 2x, 3x        how large the pictures are. Fit window, the
                                default, makes them as large as the window
                                allows, and fits them again when it changes
                                size, but never smaller than the DV stores
                                them: a smaller picture would drop lines.
                                Pictures are enlarged by repeating pixels,
                                never smoothed. The scroll bars move both
                                pictures together.
  Quit                          closes the window

Keys: Left and Right a frame back or on, Home back to the repair, b side by
side or blink, Ctrl+Q quit. In the list, Up and Down go from repair to
repair.

--list prints every repair instead, with no window; it needs neither ffmpeg
nor tkinter.

With no DV or FOLDER: the current folder, or, where it holds no repair
folders, the folder this program is kept in.

Exit status: 0 done; 1 nothing to show, or no window can be opened; 2 usage;
130 stopped by Ctrl-C.

Usage:
    dv_repair_view.py [DV or FOLDER] [--at TIME]
    dv_repair_view.py --list [DV or FOLDER]
"""
from __future__ import annotations

import argparse
import contextlib
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections import OrderedDict
from typing import NamedTuple

try:
    import tkinter as tk
    from tkinter import font as tkfont
    from tkinter import ttk
except ImportError:                       # --list works without it
    tk = tkfont = ttk = None

__version__ = "1.0.0"

RECORD = "repair_record.json"
# Frame bytes: picture width, height, and frame rate as a fraction.
FORMATS = {120000: (720, 480, 30000, 1001), 144000: (720, 576, 25, 1)}
NTSC = 120000
MARGIN = 20                 # beside a picture: the rows its repair filled are marked here
GAP = 16                    # between the two pictures
BAND = 30                   # above a picture: its label is written here
BLINK_MS = 500
CACHE_FRAMES = 64           # decoded pictures kept
MAX_ZOOM = 8                # Fit window repeats pixels at most this many times before keeping every 2nd or 3rd
RESIZE_MS = 150             # Fit window waits this long after the window last changed size
SASH = 6                    # the bar between the pictures and the list
SLACK = 4                   # spare height left under the pictures
BACKGROUND = "#282828"
COLOURS = {"before": "#ffd84a", "after": "#8fe38f", "same": "#d0d0d0"}
MARK = "#e02020"
AS = {"original": "as the repair found it", "repaired": "as repaired"}


def say(*args) -> None:
    print(*args, flush=True)


def sha(data) -> str:
    return hashlib.sha256(data).hexdigest()


def frame_format(fb: int) -> tuple[int, int, int, int]:
    return FORMATS.get(fb, FORMATS[NTSC])


def clock(frame: int, fb: int = NTSC) -> str:
    """The time a frame begins, hh:mm:ss.sss."""
    _, _, num, den = frame_format(fb)
    ms = round(frame * den * 1000 / num)
    return f"{ms // 3600000:02d}:{ms // 60000 % 60:02d}:{ms // 1000 % 60:02d}.{ms % 1000:03d}"


def parse_position(text: str, fb: int = NTSC) -> int:
    """A frame from what was typed: a time (h:mm:ss.sss, m:ss, or seconds
    with a fraction), the frame beginning nearest it; or a whole number, a
    frame number."""
    t = text.strip()
    if re.fullmatch(r"\d+", t):
        return int(t)
    parts = t.split(":")
    if len(parts) > 3 or not re.fullmatch(r"\d+(\.\d*)?", parts[-1]) or \
            not all(re.fullmatch(r"\d+", p) for p in parts[:-1]):
        raise ValueError(f"not a time or a frame number: {text.strip()!r} -- type a time as h:mm:ss.sss, "
                         "m:ss or seconds, or a frame number")
    secs = 0.0
    for p in parts:
        secs = secs * 60 + float(p)
    _, _, num, den = frame_format(fb)
    return round(secs * num / den)


def rows_text(runs) -> str:
    """Picture rows as runs: 4-9, 12, and every other row as 1-479 (odd
    lines)."""
    rows = sorted({y for a, b in runs for y in range(int(a), int(b) + 1)})
    spans: list[list[int]] = []
    for y in rows:
        if spans and y == spans[-1][1] + 1:
            spans[-1][1] = y
        else:
            spans.append([y, y])
    out, i = [], 0
    while i < len(spans):
        a, b = spans[i]
        j = i
        while a == b and j + 1 < len(spans) and spans[j + 1][0] == spans[j + 1][1] == spans[j][0] + 2:
            j += 1
        if j > i:
            out.append(f"{a}-{spans[j][0]} ({'even' if a % 2 == 0 else 'odd'} lines)")
            i = j + 1
            continue
        out.append(f"{a}" if a == b else f"{a}-{b}")
        i += 1
    return ", ".join(out)


def finding_text(finding: dict) -> str:
    """What found a repaired frame, without the tape's name: what was seen
    and where it began, or a mark made by hand."""
    text = str(finding.get("finding") or finding.get("entry") or "").strip()
    if text.startswith("manual:"):
        return "marked by hand"
    parts = [p.strip() for p in text.split("  ") if p.strip()]
    if len(parts) >= 3 and re.fullmatch(r"\d+:\d\d:\d\d(\.\d+)?", parts[1]):
        return f"{'  '.join(parts[2:])}, beginning {parts[1]}"
    return text


# ---------------------------------------------------------------- records

class Record:
    """One repair's sidecar folder: the frames it repaired, and the copies
    it keeps of each before and after."""

    def __init__(self, folder: str, data: dict):
        self.folder, self.data, self.name = folder, data, os.path.basename(folder)
        self.version = data["version"] if isinstance(data.get("version"), int) else 1
        self.fb = int(data.get("frame_bytes") or NTSC)
        self.made = str(data.get("repaired_at") or "")[:10] or "undated"
        out, src = data.get("output"), data.get("source")
        self.dv_name = os.path.basename(str((out.get("name") if isinstance(out, dict) else out) or ""))
        self.output_sha = out.get("sha256") if isinstance(out, dict) else data.get("output_sha256")
        self.source_sha = src.get("sha256") if isinstance(src, dict) else None
        self.parent: Record | None = None
        self.frames: dict[int, dict] = {}
        entries = data.get("frames")
        if isinstance(entries, list):
            for e in entries:
                with contextlib.suppress(KeyError, TypeError, ValueError):
                    self.frames[int(e["frame"])] = e
        elif isinstance(data.get("original_start_frame"), int) and isinstance(data.get("original_end_frame"), int):
            donor = os.path.basename(str(data.get("donor") or "")) or "a recapture"
            first = data.get("donor_start_frame")
            _, h, _, _ = frame_format(self.fb)
            for i, f in enumerate(range(data["original_start_frame"], data["original_end_frame"] + 1)):
                where = f"frame {first + i} of " if isinstance(first, int) else ""
                self.frames[f] = {"frame": f, "rows": [[0, h - 1]],
                                  "how": f"the picture from {where}a recapture ({donor}); the sound the capture's"}
        # Copies of every frame before and after, with their checksums.
        self.kept = bool(self.frames) and all(
            all(k in e for k in ("original", "repaired", "original_sha256", "repaired_sha256"))
            for e in self.frames.values())
        # Frame files in the folder that the record does not list.
        listed = {os.path.normpath(str(e.get(k))) for e in self.frames.values() for k in ("original", "repaired")
                  if e.get(k)}
        self.extras = []
        for sub in ("original", "repaired") if self.kept else ():
            with contextlib.suppress(OSError):
                self.extras += [f"{sub}/{n}" for n in sorted(os.listdir(os.path.join(folder, sub)))
                                if n.endswith(".dv") and os.path.join(sub, n) not in listed]

    def time(self, f: int) -> str:
        return str(self.frames[f].get("time") or clock(f, self.fb))

    def copy(self, f: int, which: str) -> tuple[bytes | None, str]:
        """Frame `f` as this folder keeps it, `which` "original" or
        "repaired", checked against the record: (bytes, "") or (None,
        why not)."""
        e = self.frames[f]
        rel = e.get(which)
        if not rel:
            return None, f"this repair keeps no copy of the frame {AS[which]}"
        path = os.path.join(self.folder, str(rel))
        try:
            with open(path, "rb") as fh:
                data = fh.read(self.fb + 1)
        except OSError as exc:
            return None, f"{self.name}/{rel} cannot be read: {exc.strerror}"
        want = e.get(which + "_sha256")
        if len(data) != self.fb or (want and sha(data) != want):
            return None, f"{self.name}/{rel} is not the frame its record names: its SHA-256 differs"
        return data, ""

    def ancestors(self) -> list[Record]:
        """The repairs this one was made on top of, the nearest first."""
        out, seen, p = [], {id(self)}, self.parent
        while p is not None and id(p) not in seen:
            out.append(p)
            seen.add(id(p))
            p = p.parent
        return out

    def when(self) -> str:
        return f"repaired {self.made}" + (f", on top of the {self.parent.made} repair" if self.parent else "")

    def describe(self) -> str:
        n = len(self.frames)
        return f"{self.when()}: {n} frame{'s' if n != 1 else ''}"


def read_records(folder: str) -> tuple[list[Record], list[str]]:
    """The repair records in a folder, and a line naming each sidecar
    folder left out, and why."""
    found: list[Record] = []
    left_out: list[str] = []
    for path in sorted(glob.glob(os.path.join(glob.escape(folder), "*-repair_*"))):
        name = os.path.basename(path)
        if not os.path.isdir(path):
            continue
        if not os.path.isfile(os.path.join(path, RECORD)):
            if ".dv-repair_" in name:
                left_out.append(f"{name}: holds no {RECORD}")
            continue
        try:
            with open(os.path.join(path, RECORD), encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            left_out.append(f"{name}: its {RECORD} cannot be read ({exc})")
            continue
        if not isinstance(data, dict):
            left_out.append(f"{name}: its {RECORD} is not a repair record")
            continue
        rec = Record(path, data)
        if not rec.dv_name:
            left_out.append(f"{name}: its record names no repaired DV")
        elif not rec.frames:
            left_out.append(f"{name}: its record lists no repaired frames")
        else:
            found.append(rec)
    superseded = {}
    for rec in found:
        for p in rec.data.get("supersedes") or []:
            old = os.path.basename(os.path.dirname(str(p)))
            if old != rec.name:
                superseded[old] = rec.name
    kept = []
    for rec in found:
        if rec.name in superseded:
            left_out.append(f"{rec.name}: superseded by {superseded[rec.name]}")
            continue
        kept.append(rec)
        if rec.extras:
            left_out.append(f"{rec.name}: {', '.join(rec.extras)} -- not a frame its record lists as repaired, "
                            "so a file left over from making the repair; when the repair was made, the DV's "
                            "frames outside its list were checked to be as it found them")
    return kept, left_out


class Tape:
    """A repaired DV and its repairs, each after the one it was made on."""

    def __init__(self, folder: str, name: str, records: list[Record]):
        self.folder, self.name = folder, name
        self.path = os.path.join(folder, name)
        by_output = {r.output_sha: r for r in records if r.output_sha}
        for r in records:
            parent = by_output.get(r.source_sha) if r.source_sha else None
            r.parent = parent if parent is not r else None
        self.records = sorted(records, key=lambda r: (len(r.ancestors()), r.made, r.name))
        self.fb = self.records[0].fb
        self.width, self.height, _, _ = frame_format(self.fb)
        self.size = os.path.getsize(self.path) if os.path.isfile(self.path) else None

    @property
    def total(self) -> int:
        return (self.size or 0) // self.fb

    def repaired(self) -> list[tuple[int, Record]]:
        """Every repaired frame with its record, in the list's order."""
        return [(f, r) for r in self.records for f in sorted(r.frames)]

    def holders(self, f: int) -> list[Record]:
        return [r for r in self.records if f in r.frames]

    def dv_frame(self, f: int) -> bytes | None:
        if self.size is None or f < 0 or (f + 1) * self.fb > self.size:
            return None
        try:
            fd = os.open(self.path, os.O_RDONLY)
        except OSError:
            return None
        try:
            parts, got = [], 0
            while got < self.fb:
                part = os.pread(fd, self.fb - got, f * self.fb + got)
                if not part:
                    break
                parts.append(part)
                got += len(part)
        finally:
            os.close(fd)
        data = b"".join(parts)
        return data if len(data) == self.fb else None

    def held(self, f: int, now: bytes | None) -> str:
        """What the DV holds at a repaired frame now."""
        if now is None:
            return "the DV is not here" if self.size is None else "the DV is too short to hold this frame"
        holders = self.holders(f)
        if not any(r.kept for r in holders):
            return "not checked (this repair's record keeps no checksum of the frame)"
        h = sha(now)
        for i in range(len(holders) - 1, -1, -1):
            e = holders[i].frames[f]
            if h == e.get("repaired_sha256"):
                if i < len(holders) - 1:
                    return f"as the {holders[i].made} repair made it: the later repair of it is switched off"
                return "as repaired" if len(holders) == 1 else \
                    f"as repaired by the {holders[i].made} repair, the latest of it"
            if i == 0 and h == e.get("original_sha256"):
                return "as captured: the repair is switched off (dv_repair_toggle.py switches it back on)"
        return "NEITHER as captured nor as any repair made it: the DV has changed since it was repaired " \
               "(dv_repair_toggle.py verify reads it all)"


def tapes_at(path: str) -> tuple[list[Tape], list[str], str]:
    """The repaired DVs a path names -- one DV, or every one in a folder --
    the sidecar folders left out, and the folder."""
    if os.path.isdir(path):
        folder, only = path, None
    else:
        folder, only = os.path.dirname(os.path.abspath(path)), os.path.basename(path)
    records, left_out = read_records(folder)
    by: dict[str, list[Record]] = {}
    for r in records:
        by.setdefault(r.dv_name, []).append(r)
    names = sorted(by) if only is None else [only] if only in by else []
    return [Tape(folder, n, by[n]) for n in names], left_out, folder


def default_folder() -> str:
    """The current folder, or the one this program is kept in where the
    current folder holds no repair folders."""
    here = os.getcwd()
    if glob.glob(os.path.join(glob.escape(here), "*-repair_*", RECORD)):
        return here
    return os.path.dirname(os.path.abspath(__file__))


# ---------------------------------------------------------------- views

class Side(NamedTuple):
    data: bytes | None      # a DV frame
    label: str
    kind: str               # "before", "after" or "same": the label's colour
    note: str               # where data is None: why


class View(NamedTuple):
    before: Side
    after: Side
    record: Record | None
    rows: list
    lines: list[str]


def view(tape: Tape, f: int, chosen: Record | None = None, anchor: int | None = None) -> View:
    """Frame `f` of a tape before and after its repair -- by `chosen`
    where that repaired it, else the latest repair of it -- or, where no
    repair changed it, the DV's own frame on both sides. `anchor`: the
    repaired frame chosen in the list."""
    holders = tape.holders(f)
    rec = chosen if chosen in holders else (holders[-1] if holders else None)
    now = tape.dv_frame(f)
    t = clock(f, tape.fb)
    if rec is None:
        note = "" if now is not None else ("the DV is not here: only its repaired frames can be shown"
                                           if tape.size is None else "past the end of the DV")
        same = Side(now, f"NOT REPAIRED  f{f}  {t}", "same", note)
        lines = [tape.name, f"{t}  frame {f}: not repaired -- the capture's own frame, the same on both sides"]
        if anchor is not None and anchor != f:
            n = abs(f - anchor)
            lines.append(f"{n} frame{'s' if n != 1 else ''} {'after' if f > anchor else 'before'} "
                         f"the repaired frame at {clock(anchor, tape.fb)}")
        return View(same, same, None, [], lines)
    e = rec.frames[f]
    t = rec.time(f)
    earlier = [r for r in rec.ancestors() if f in r.frames]
    if rec.kept:
        before, before_note = rec.copy(f, "original")
        after, after_note = rec.copy(f, "repaired")
    else:
        before, before_note = None, ("the frame as captured is not kept: this repair was made by an earlier tool "
                                     f"(README.md in {rec.name} says what it did)")
        later = [r for r in tape.records if rec in r.ancestors() and f in r.frames and r.kept]
        if later:
            after, after_note = later[0].copy(f, "original")
        else:
            after, after_note = now, "" if now is not None else "the DV is not here"
    first = f"BEFORE THIS REPAIR  f{f}  {t}" if earlier else f"AS CAPTURED  f{f}  {t}"
    if not rec.kept:
        first = f"AS CAPTURED: NOT KEPT  f{f}  {t}"
    how = str(e.get("how") or "")
    lines = [tape.name, f"{t}  frame {f}, {rec.when()}", f"How: {how}" if how else "How: not recorded"]
    if e.get("rows"):
        lines.append(f"Rows filled: {rows_text(e['rows'])}")
    found = [finding_text(x) for x in e.get("findings") or [] if isinstance(x, dict)]
    if found:
        lines.append("Found: " + "; ".join(dict.fromkeys(found)))
    if not rec.kept:
        lines.append("Left picture: not kept by this repair")
    elif earlier:
        lines.append(f"Left picture: as the {earlier[0].made} repair left it (that repair changed this frame too)")
    else:
        lines.append("Left picture: as captured")
    lines.append(f"The DV holds this frame now: {tape.held(f, now)}")
    lines.append(f"Recorded in: {rec.name}")
    return View(Side(before, first, "before", before_note),
                Side(after, f"REPAIRED {rec.made}  {how}", "after", after_note), rec, e.get("rows") or [], lines)


def listing(tapes: list[Tape], left_out: list[str], folder: str) -> list[str]:
    """Every repair, frame by frame, as --list prints it."""
    total = sum(len(r.frames) for t in tapes for r in t.records)
    lines = [f"Repairs recorded in {folder}: {total} frame{'s' if total != 1 else ''} of {len(tapes)} "
             f"DV{'s' if len(tapes) != 1 else ''}", ""]
    for t in tapes:
        n = sum(len(r.frames) for r in t.records)
        lines.append(f"{t.name}: {n} frame{'s' if n != 1 else ''} repaired, by {len(t.records)} "
                     f"repair{'s' if len(t.records) != 1 else ''}")
        if t.size is None:
            lines.append("  the DV is not here: its repairs are listed from their sidecar folders")
        for r in t.records:
            lines.append(f"  {r.describe()} -- {r.name}")
            if not r.kept:
                lines.append("    made by an earlier tool: the frame as captured is not kept "
                             "(README.md in its folder says what it did)")
            for f in sorted(r.frames):
                e = r.frames[f]
                lines.append(f"    {r.time(f)}  f{f}  {e.get('how') or ''}".rstrip())
                if e.get("rows"):
                    lines.append(f"      rows {rows_text(e['rows'])}")
                for found in dict.fromkeys(finding_text(x) for x in e.get("findings") or [] if isinstance(x, dict)):
                    lines.append(f"      found: {found}")
        lines.append("")
    if left_out:
        lines.append("Left out:")
        lines.extend(f"  {x}" for x in left_out)
    return lines


# ---------------------------------------------------------------- pictures

def decode(frames: list[bytes], width: int, height: int) -> list[bytes | None]:
    """RGB pictures of DV frames, each decoded by ffmpeg on its own; None
    for a frame it cannot decode. Frames are not decoded together: ffmpeg
    passes over a frame it cannot read and repeats a neighbour's picture in
    its place."""
    size = width * height * 3
    out: list[bytes | None] = []
    for data in frames:
        try:
            run = subprocess.run(["ffmpeg", "-v", "error", "-f", "dv", "-i", "pipe:0",
                                  "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
                                 input=data, capture_output=True, timeout=60)
            out.append(run.stdout if run.returncode == 0 and len(run.stdout) == size else None)
        except (OSError, subprocess.TimeoutExpired):
            out.append(None)
    return out


def one_field(rgb: bytes, width: int, height: int, parity: int) -> bytes:
    """The even (0) or odd (1) lines of a picture alone, each shown twice."""
    stride = width * 3
    return b"".join(rgb[(y + parity) * stride:(y + parity + 1) * stride] * 2 for y in range(0, height - 1, 2))


def shown(n: int, a: int, b: int) -> int:
    """Where pixel n of a picture lands once enlarged a/b times by Tk: each
    pixel repeated a times (zoom), then every b-th kept (subsample). Pixel
    n is shown from shown(n) up to shown(n + 1), and a picture n pixels
    across becomes shown(n) across."""
    return -(-n * a // b)


def fit_scale(room_w: int, room_h: int, width: int, height: int, pictures: int) -> tuple[int, int]:
    """The largest enlargement a/b at which `pictures` pictures side by
    side, each with its margins and the label above, fit the room. Never
    below 1: a picture made smaller would drop lines, and a fault in one
    field can lie in the lines dropped."""
    best = (1, 1)
    for b in (1, 2, 3):
        for a in range(b, MAX_ZOOM + 1):
            if a * best[1] > best[0] * b and \
                    pictures * (2 * MARGIN + shown(width, a, b)) + (pictures - 1) * GAP <= room_w and \
                    BAND + shown(height, a, b) <= room_h:
                best = (a, b)
    return best


def divider_at(total: int, below: int, room_w: int, bar: int, width: int, height: int, pictures: int,
               zoom: tuple[int, int] | None = None) -> int:
    """Where the bar between the pictures and the list goes, `total` high
    together: just under the pictures -- enlarged `zoom` times, or as large
    as fit above the list at its own height `below` -- so the list and its
    text take the rest. `bar`: the height of the scroll bar under the
    pictures."""
    most = max(1, total - below - SASH)
    a, b = zoom or fit_scale(room_w, most - bar - SLACK, width, height, pictures)
    return min(most, BAND + shown(height, a, b) + bar + SLACK)


class Pictures:
    """Decoded pictures, the most recent kept."""

    def __init__(self, width: int, height: int):
        self.width, self.height = width, height
        self.cache: OrderedDict[str, bytes | None] = OrderedDict()

    def get(self, frames: list[bytes | None]) -> list[bytes | None]:
        keys = [sha(d) if d is not None else None for d in frames]
        todo = {k: d for k, d in zip(keys, frames) if k is not None and k not in self.cache}
        if todo:
            for k, rgb in zip(todo, decode(list(todo.values()), self.width, self.height)):
                self.cache[k] = rgb
        for k in keys:
            if k is not None:
                self.cache.move_to_end(k)
        while len(self.cache) > CACHE_FRAMES:
            self.cache.popitem(last=False)
        return [self.cache.get(k) if k is not None else None for k in keys]


# ---------------------------------------------------------------- window

class Window:
    """The repairs of some DVs, a frame at a time."""

    def __init__(self, root, tapes: list[Tape], left_out: list[str], folder: str,
                 start: tuple[int, int] | None = None):
        self.root, self.tapes, self.left_out = root, tapes, left_out
        self.pictures = {id(t): Pictures(t.width, t.height) for t in tapes}
        self.tape = tapes[0]
        self.record: Record | None = None
        self.anchor: int | None = None
        self.pos = 0
        self.current: View | None = None
        self.shown_item: str | None = None        # the list item shown now
        self.to_rows = False                      # next drawing scrolls to the rows filled
        self.images: list = []
        self.blink_job = None
        self.blink_shown = "before"
        self.mode = tk.StringVar(root, "side")
        self.lines = tk.StringVar(root, "all")
        self.zoom = tk.StringVar(root, "fit")
        self.drawn_scale: tuple[int, int] | None = None
        self.drawn_width = 0
        self.resize_job = None
        self.divider_auto = True                  # until the bar above the list is dragged by hand
        self.closed = False
        self.status = tk.StringVar(root, "")
        self.label_font = tkfont.nametofont("TkDefaultFont").copy()
        self.label_font.configure(size=11, weight="bold")
        root.title(f"DV repairs: {folder}")
        root.protocol("WM_DELETE_WINDOW", self.close)
        self.build()
        self.fit_to_screen()
        if start is not None:
            ti, f = start
            self.tape = tapes[ti]
            self.go_to(f)
        else:
            first = self.frame_items()
            if first:
                self.select(first[0])

    # -------------------------------------------------- layout

    def build(self) -> None:
        root = self.root
        root.columnconfigure(0, weight=1)
        root.rowconfigure(1, weight=1)
        bar = ttk.Frame(root, padding=(6, 4))
        bar.grid(row=0, column=0, sticky="ew")
        moves = ttk.Frame(bar)
        moves.pack(side="top", fill="x")
        for text, command in (("◀ Previous frame", lambda: self.step(-1)), ("Next frame ▶", lambda: self.step(1)),
                              ("Back to the repair", self.back), ("Previous repair", lambda: self.next_repair(-1)),
                              ("Next repair", lambda: self.next_repair(1))):
            ttk.Button(moves, text=text, command=command).pack(side="left", padx=(0, 4))
        ttk.Label(moves, text="   Go to time or frame:").pack(side="left")
        self.entry = ttk.Entry(moves, width=14)
        self.entry.pack(side="left", padx=4)
        self.entry.bind("<Return>", lambda _e: self.go())
        ttk.Button(moves, text="Go", command=self.go).pack(side="left")
        self.quit_button = ttk.Button(moves, text="Quit", command=self.close)
        self.quit_button.pack(side="right")
        looks = ttk.Frame(bar)
        looks.pack(side="top", fill="x", pady=(4, 0))
        for text, value in (("Side by side", "side"), ("Blink", "blink")):
            ttk.Radiobutton(looks, text=text, value=value, variable=self.mode, command=self.remode).pack(side="left")
        ttk.Label(looks, text="     ").pack(side="left")
        for text, value in (("All lines", "all"), ("Even lines", "even"), ("Odd lines", "odd")):
            ttk.Radiobutton(looks, text=text, value=value, variable=self.lines, command=self.draw).pack(side="left")
        ttk.Label(looks, text="     Zoom:").pack(side="left")
        for text, value in (("Fit window", "fit"), ("1x", "1"), ("2x", "2"), ("3x", "3")):
            ttk.Radiobutton(looks, text=text, value=value, variable=self.zoom, command=self.rezoom).pack(side="left")
        ttk.Label(looks, text="     Keys: ← → a frame, Home back to the repair, b blink, Ctrl+Q quit.  "
                              "Drag the bar above the list to give the pictures more room or less.",
                  foreground="#666").pack(side="left")

        # The pictures above, the list below. The bar between them sits
        # under the pictures until it is dragged.
        self.panes = panes = ttk.PanedWindow(root, orient="vertical")
        panes.grid(row=1, column=0, sticky="nsew")
        panes.bind("<Configure>", lambda _e: self.place_divider())
        panes.bind("<ButtonPress-1>", self.divider_dragged)
        pics = ttk.Frame(panes)
        pics.columnconfigure(0, weight=1)
        pics.rowconfigure(0, weight=1)
        self.canvas = tk.Canvas(pics, background=BACKGROUND, highlightthickness=0)
        self.xs = xs = ttk.Scrollbar(pics, orient="horizontal", command=self.canvas.xview)
        self.ys = ys = ttk.Scrollbar(pics, orient="vertical", command=self.canvas.yview)
        self.canvas.configure(xscrollcommand=xs.set, yscrollcommand=ys.set)
        self.canvas.grid(row=0, column=0, sticky="nsew")
        ys.grid(row=0, column=1, sticky="ns")
        xs.grid(row=1, column=0, sticky="ew")
        self.canvas.bind("<Button-4>", lambda e: self.scroll(e, -1))
        self.canvas.bind("<Button-5>", lambda e: self.scroll(e, 1))
        self.canvas.bind("<MouseWheel>", lambda e: self.scroll(e, -1 if e.delta > 0 else 1))
        self.canvas.bind("<Configure>", self.on_resize)

        self.below = below = ttk.Frame(panes, padding=(6, 4))
        below.columnconfigure(1, weight=1)
        below.rowconfigure(0, weight=1)
        panes.add(pics, weight=1)
        panes.add(below, weight=0)
        listed = ttk.Frame(below)
        self.tree = ttk.Treeview(listed, columns=("frame", "how"), height=8, selectmode="browse")
        self.tree.heading("#0", text="Repaired DV, repair, time")
        self.tree.heading("frame", text="Frame")
        self.tree.heading("how", text="How")
        self.tree.column("#0", width=370, stretch=False)
        self.tree.column("frame", width=70, stretch=False, anchor="e")
        self.tree.column("how", width=230, stretch=False)
        ts = ttk.Scrollbar(listed, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=ts.set)
        self.tree.pack(side="left", fill="y")
        ts.pack(side="left", fill="y")
        listed.grid(row=0, column=0, sticky="ns")
        self.details = tk.Text(below, height=10, wrap="word", relief="flat", padx=8, pady=4)
        self.details.grid(row=0, column=1, sticky="nsew", padx=(8, 0))
        self.details.configure(state="disabled")
        ttk.Label(root, textvariable=self.status, padding=(8, 2), anchor="w").grid(row=2, column=0, sticky="ew")

        for ti, t in enumerate(self.tapes):
            n = sum(len(r.frames) for r in t.records)
            tid = self.tree.insert("", "end", iid=f"t{ti}", text=t.name, open=True,
                                   values=("", f"{n} frame{'s' if n != 1 else ''}, {len(t.records)} "
                                               f"repair{'s' if len(t.records) != 1 else ''}"))
            for ri, r in enumerate(t.records):
                rid = self.tree.insert(tid, "end", iid=f"t{ti}r{ri}", open=True, text=r.describe(),
                                       values=("", "" if r.kept else "earlier tool: before not kept"))
                for f in sorted(r.frames):
                    self.tree.insert(rid, "end", iid=f"t{ti}r{ri}f{f}", text=r.time(f),
                                     values=(f, r.frames[f].get("how") or ""))
        if self.left_out:
            lid = self.tree.insert("", "end", iid="left", text=f"Not shown ({len(self.left_out)})", open=False)
            for i, line in enumerate(self.left_out):
                self.tree.insert(lid, "end", iid=f"left{i}", text=line)
        self.tree.bind("<<TreeviewSelect>>", self.on_select)
        # The item shown kept in sight when the list changes size.
        self.tree.bind("<Configure>", lambda _e: self.tree.exists(self.shown_item or "") and
                       self.tree.see(self.shown_item))
        for widget in (self.tree, self.canvas):
            widget.bind("<Left>", lambda _e: self.step(-1) or "break")
            widget.bind("<Right>", lambda _e: self.step(1) or "break")
            widget.bind("<Home>", lambda _e: self.back() or "break")
        self.root.bind("<Key-b>", self.key_blink)
        self.root.bind("<Control-q>", lambda _e: self.close())

    def place_divider(self) -> None:
        """The bar above the list put just under the pictures, at the zoom
        chosen; the list and its text take the rest. Left where it is once
        dragged by hand."""
        total = self.panes.winfo_height()
        if not self.divider_auto or total <= 1:
            return
        zoom = None if self.zoom.get() == "fit" else (int(self.zoom.get()), 1)
        at = divider_at(total, self.below.winfo_reqheight(), self.panes.winfo_width() - self.ys.winfo_reqwidth(),
                        self.xs.winfo_reqheight(), self.tape.width, self.tape.height,
                        1 if self.mode.get() == "blink" else 2, zoom)
        if at != self.panes.sashpos(0):
            self.panes.sashpos(0, at)

    def divider_dragged(self, _event=None) -> None:
        """A press on the bar itself: the panes' children cover the rest."""
        self.divider_auto = False

    def fit_to_screen(self) -> None:
        """Most of the screen, whatever its size: Fit window fills it."""
        sw, sh = self.root.winfo_screenwidth(), self.root.winfo_screenheight()
        w, h = int(sw * 0.9), int(sh * 0.88)
        self.root.geometry(f"{w}x{h}+{(sw - w) // 2}+{(sh - h) // 3}")

    def on_resize(self, _event=None) -> None:
        """The pictures fitted and centred again once the window stops
        changing size."""
        if self.resize_job is not None:
            self.root.after_cancel(self.resize_job)
        self.resize_job = self.root.after(RESIZE_MS, self.refit)

    def refit(self) -> None:
        self.resize_job = None
        if self.scale() != self.drawn_scale or self.canvas.winfo_width() != self.drawn_width:
            self.draw()

    def scale(self) -> tuple[int, int]:
        """The pictures' enlargement, a/b."""
        if self.zoom.get() != "fit":
            return int(self.zoom.get()), 1
        return fit_scale(self.canvas.winfo_width(), self.canvas.winfo_height(), self.tape.width, self.tape.height,
                         1 if self.mode.get() == "blink" else 2)

    def scroll(self, event, units: int) -> None:
        if event.state & 0x1:               # Shift: sideways
            self.canvas.xview_scroll(units, "units")
        else:
            self.canvas.yview_scroll(units, "units")

    # -------------------------------------------------- moving

    def frame_items(self) -> list[str]:
        return [f"t{ti}r{ri}f{f}" for ti, t in enumerate(self.tapes)
                for ri, r in enumerate(t.records) for f in sorted(r.frames)]

    def on_select(self, _event=None) -> None:
        """An item chosen in the list. Tk reports a selection this program
        made too, after the item is shown: a report of the item shown now
        is passed over, so a position Go to chose stays."""
        sel = self.tree.selection()
        if sel and sel[0] != self.shown_item:
            self.show_item(sel[0])

    def show_item(self, iid: str, pos: int | None = None) -> None:
        self.shown_item = iid
        m = re.fullmatch(r"t(\d+)(?:r(\d+)(?:f(\d+))?)?", iid)
        if not m:
            if iid.startswith("left"):
                self.write_details(["Not shown:"] + self.left_out)
            return
        tape = self.tapes[int(m.group(1))]
        rec = tape.records[int(m.group(2))] if m.group(2) else tape.records[0]
        f = int(m.group(3)) if m.group(3) else min(rec.frames)
        self.tape, self.record, self.anchor = tape, rec, f
        self.pos = f if pos is None else pos
        self.to_rows = True
        self.show()

    def rezoom(self) -> None:
        self.to_rows = True
        self.place_divider()
        self.draw()

    def remode(self) -> None:
        """Side by side or blink: blink's one picture can be taller."""
        self.place_divider()
        self.draw()

    def step(self, n: int) -> None:
        if self.tape.size is None:
            self.say("The DV is not here: only its repaired frames, kept in the repair folders, can be shown.")
            return
        f = self.pos + n
        if not 0 <= f < self.tape.total:
            self.say("That is the DV's first frame." if f < 0 else "That is the DV's last frame.")
            return
        self.pos = f
        self.show()

    def back(self) -> None:
        if self.anchor is not None:
            self.pos = self.anchor
            self.show()

    def next_repair(self, n: int) -> None:
        items = self.frame_items()
        here = f"t{self.tapes.index(self.tape)}r{self.tape.records.index(self.record)}f{self.anchor}" \
            if self.record is not None else None
        i = items.index(here) + n if here in items else 0
        if not 0 <= i < len(items):
            self.say("That is the first repaired frame." if i < 0 else "That is the last repaired frame.")
            return
        self.select(items[i])

    def select(self, iid: str, pos: int | None = None) -> None:
        """An item chosen in the list by this program and shown: at frame
        `pos` of the DV, else at its own frame."""
        self.show_item(iid, pos)
        if self.tree.selection() != (iid,):
            self.tree.selection_set(iid)
        self.tree.see(iid)

    def go(self) -> None:
        try:
            f = parse_position(self.entry.get(), self.tape.fb)
        except ValueError as exc:
            self.say(str(exc))
            return
        self.go_to(f)

    def go_to(self, f: int) -> None:
        """Frame `f` of the DV shown, the repaired frame nearest it chosen in
        the list."""
        tape = self.tape
        if tape.size is not None and f >= tape.total:
            self.say(f"Past the end of the DV: its last frame begins at {clock(tape.total - 1, tape.fb)}.")
            return
        ti = self.tapes.index(tape)
        f0, rec = min(tape.repaired(), key=lambda fr: (abs(fr[0] - f), fr[0]))
        iid = f"t{ti}r{tape.records.index(rec)}f{f0}"
        if tape.size is None:
            self.select(iid)
            self.say(f"The DV is not here: showing the repaired frame nearest {clock(f, tape.fb)}, "
                     f"at {rec.time(f0)}.")
            return
        self.select(iid, pos=f)
        if f0 == f:
            self.say(f"{clock(f, tape.fb)} is a repaired frame.")
        else:
            n = abs(f0 - f)
            self.say(f"Not a repaired frame. The nearest repair is at {rec.time(f0)}, {n} frame"
                     f"{'s' if n != 1 else ''} {'later' if f0 > f else 'earlier'} (Back to the repair).")

    def key_blink(self, event) -> None:
        if isinstance(event.widget, (tk.Entry, ttk.Entry)):
            return
        self.mode.set("side" if self.mode.get() == "blink" else "blink")
        self.remode()

    # -------------------------------------------------- showing

    def say(self, text: str) -> None:
        self.status.set(text)

    def write_details(self, lines: list[str]) -> None:
        self.details.configure(state="normal")
        self.details.delete("1.0", "end")
        self.details.insert("1.0", "\n".join(lines))
        self.details.configure(state="disabled")

    def show(self) -> None:
        self.current = view(self.tape, self.pos, self.record, self.anchor)
        self.write_details(self.current.lines)
        self.say("")
        self.draw()

    def fit(self, text: str, width: int) -> str:
        if self.label_font.measure(text) <= width:
            return text
        while text and self.label_font.measure(text + "…") > width:
            text = text[:-1]
        return text + "…"

    def draw(self) -> None:
        if self.current is None:
            return
        c, v, tape = self.canvas, self.current, self.tape
        lines, blink = self.lines.get(), self.mode.get() == "blink"
        za, zb = self.drawn_scale = self.scale()
        self.drawn_width = c.winfo_width()
        x_seen, y_seen = c.xview()[0], c.yview()[0]
        c.delete("all")
        self.images = []
        pw, ph = shown(tape.width, za, zb), shown(tape.height, za, zb)
        block = MARGIN + pw + MARGIN
        wide = block if blink else 2 * block + GAP
        left = max(0, (c.winfo_width() - wide) // 2)          # centred where the window is wider
        pictures = self.pictures[id(tape)].get([v.before.data, v.after.data])
        for i, (tag, side, rgb) in enumerate((("before", v.before, pictures[0]), ("after", v.after, pictures[1]))):
            x0 = left + (0 if blink else i * (block + GAP))
            if rgb is not None:
                if lines != "all":
                    rgb = one_field(rgb, tape.width, tape.height, 0 if lines == "even" else 1)
                img = tk.PhotoImage(master=self.root, format="ppm",
                                    data=b"P6 %d %d 255\n" % (tape.width, tape.height) + rgb)
                if za > 1:
                    img = img.zoom(za)
                if zb > 1:
                    img = img.subsample(zb)
                self.images.append(img)
                c.create_image(x0 + MARGIN, BAND, image=img, anchor="nw", tags=(tag,))
            else:
                why = side.note or ("ffmpeg could not decode this frame" if side.data is not None else "not available")
                c.create_rectangle(x0 + MARGIN, BAND, x0 + MARGIN + pw, BAND + ph, fill="#3a3a3a", outline="",
                                   tags=(tag,))
                c.create_text(x0 + MARGIN + pw // 2, BAND + ph // 2, text=why, fill="white", width=pw - 60,
                              justify="center", font=self.label_font, tags=(tag,))
            c.create_text(x0 + MARGIN, 6, anchor="nw", text=self.fit(side.label, pw + MARGIN), fill=COLOURS[side.kind],
                          font=self.label_font, tags=(tag,))
            for a, b in v.rows:
                for edge in (x0, x0 + MARGIN + pw):
                    c.create_rectangle(edge + 3, BAND + shown(int(a), za, zb), edge + MARGIN - 3,
                                       BAND + shown(int(b) + 1, za, zb), fill=MARK, outline="", tags=(tag,))
        c.configure(scrollregion=(0, 0, left + wide, BAND + ph))
        c.xview_moveto(x_seen)
        if self.to_rows and v.rows:
            # The first filled row a little below the top of what is seen.
            first_row = min(int(a) for a, _ in v.rows)
            y_seen = max(0.0, (BAND + shown(first_row, za, zb) - 60) / (BAND + ph))
        self.to_rows = False
        c.yview_moveto(y_seen)
        if blink:
            self.show_blink()
            if self.blink_job is None:
                self.blink_job = self.root.after(BLINK_MS, self.tick)
        else:
            self.stop_blink()

    def show_blink(self) -> None:
        other = "after" if self.blink_shown == "before" else "before"
        self.canvas.itemconfigure(self.blink_shown, state="normal")
        self.canvas.itemconfigure(other, state="hidden")

    def tick(self) -> None:
        self.blink_shown = "after" if self.blink_shown == "before" else "before"
        self.show_blink()
        self.blink_job = self.root.after(BLINK_MS, self.tick)

    def stop_blink(self) -> None:
        if self.blink_job is not None:
            self.root.after_cancel(self.blink_job)
            self.blink_job = None

    def close(self) -> None:
        """The window closed: by Quit, Ctrl+Q or the window's own close."""
        if self.closed:
            return
        self.closed = True
        self.stop_blink()
        if self.resize_job is not None:
            self.root.after_cancel(self.resize_job)
            self.resize_job = None
        self.root.destroy()


# ---------------------------------------------------------------- main

def open_window(tapes: list[Tape], left_out: list[str], folder: str, start: tuple[int, int] | None) -> int:
    if tk is None:
        print("[ERROR] The window needs Python's tkinter, which is not installed here (on Debian or Ubuntu: "
              "sudo apt install python3-tk). --list prints the repairs without it.", file=sys.stderr, flush=True)
        return 1
    if shutil.which("ffmpeg") is None:
        print("[ERROR] The pictures are decoded by ffmpeg, which is not installed here (on Debian or Ubuntu: "
              "sudo apt install ffmpeg). --list prints the repairs without it.", file=sys.stderr, flush=True)
        return 1
    try:
        root = tk.Tk()
    except tk.TclError as exc:
        print(f"[ERROR] No window can be opened here ({exc}). --list prints the repairs without one.",
              file=sys.stderr, flush=True)
        return 1
    for line in left_out:
        say(f"Not shown: {line}")
    Window(root, tapes, left_out, folder, start)
    root.mainloop()
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\nUsage:")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    p.add_argument("path", nargs="?", metavar="DV or FOLDER",
                   help="a repaired DV, or the folder holding the DVs and their repair folders (default: the "
                        "current folder, or this program's own where the current folder holds no repairs)")
    p.add_argument("--list", action="store_true", help="print every repair instead of opening a window")
    p.add_argument("--at", metavar="TIME", help="open at this time of the DV: h:mm:ss.sss, m:ss, seconds, "
                                               "or a frame number")
    args = p.parse_args(argv)
    path = os.path.expanduser(args.path) if args.path else default_folder()
    if not os.path.exists(path) and not os.path.isdir(os.path.dirname(os.path.abspath(path))):
        print(f"[ERROR] {path}: not found", file=sys.stderr, flush=True)
        return 1
    try:
        tapes, left_out, folder = tapes_at(path)
        if not tapes:
            if os.path.isdir(path):
                print(f"[ERROR] {folder}: no repair folders (<capture>.dv-repair_<time>) with a repair record",
                      file=sys.stderr, flush=True)
            else:
                print(f"[ERROR] {path}: no repair record beside it names it", file=sys.stderr, flush=True)
            for line in left_out:
                print(f"   not shown: {line}", file=sys.stderr, flush=True)
            return 1
        if args.list:
            for line in listing(tapes, left_out, folder):
                say(line)
            return 0
        start = None
        if args.at is not None:
            if len(tapes) != 1:
                p.error(f"--at needs one DV, and {folder} holds {len(tapes)} repaired DVs: name the DV")
            try:
                start = (0, parse_position(args.at, tapes[0].fb))
            except ValueError as exc:
                p.error(f"--at: {exc}")
        return open_window(tapes, left_out, folder, start)
    except KeyboardInterrupt:
        print("\nStopped.", file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    sys.exit(main())
