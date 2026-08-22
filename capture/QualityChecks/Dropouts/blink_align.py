#!/usr/bin/env python3
"""
blink_align.py - Set and check a DV/DVD pair's alignment by blink comparison,
    the only way a findings tree's alignments change.

A tape with a DVD transfer is judged against it through the pair's
alignment: which DVD moment is which DV moment. A still can show how bad a
defect is, not that two transfers are paired frame for frame; a blink
(compare/blink_compare.sh) shows it, frame for frame with a nudge control,
and its Save Offset is what this tool installs into the pair's working
alignment (ROOT/alignment/<pair>.alignment.json), which the next build
judges against and build_dropout_findings.py --copy-alignments later copies
to the alignment kept beside the DVD.

What to blink, by mode:
    --survey [MINUTES]
                      every tape: a blink either side of each break, enough
                      between that no stretch is longer than MINUTES (3 unless
                      given) without one, one at each point no blink has
                      measured or confirmed, one at each proposal, and
                      bisections that locate a jump in the offset
    --proposals       the points the DVD comparison proposes (a recording
                      break's anchors, a defect both transfers carry), each at
                      the offset it proposes
    --points          the points of the working alignment no blink has
                      measured or confirmed
    --misaligned      every finding the DVD comparison left misaligned (it
                      could not tell it was looking at the same moment) that
                      no blink has checked, before it is decided; a rebuild
                      then judges it on the blink's alignment
    --repairs         every event REVIEW_PLAN.md decides a splice or
                      recapture for, or ticks misaligned, at its own moment,
                      where nothing vouches for the DVD frame: ticked
                      misaligned, at a break, or where the judge's
                      alignment check did not hold on both sides (a repair
                      is made on the DV's own frame, and needs no blink)
    --changes         where the working alignment moved furthest from the
                      archive's (the default when no mode is given)
    --at TIME, --anchors
                      chosen moments; the accepted break anchors

Usage:
    blink_align.py [--root TREE] --survey --walk [TAPE_OR_PAIR ...]
    blink_align.py [--root TREE] --install

--walk goes through the blinks in the browser one after another; without it
the blinks go under ROOT/blinks/<timestamp>/ with an index.html. --list
prints what would be blinked and extracts nothing.

A blink opened on its own saves into the browser's download folder
(~/Downloads) as alignment.json, alignment (1).json and so on; --install
reads those back -- and a walk's saves waiting in its blink folders -- and
installs each saved offset into its pair's working alignment as a point
whose source is the blink. Each save it has handled is moved into the blink
folder it came from as saved_offset_<time>.json (an earlier save of the same
moment as superseded_offset_<time>.json), so the evidence for a point sits
beside the frames it was judged on. A blink decides only the point it was
placed at: nudged, it replaces that point and records the old one as
declined. A point nearby that a nudged blink disagrees with is left to a
blink of its own -- a walk puts that check next.
"""
from __future__ import annotations

import argparse
import contextlib
import io
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse
import csv
import html
import json
import math
import os
import glob
import shlex
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from typing import NamedTuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import judge_dropouts as cls              # noqa: E402
import detect_dropouts as dd                # noqa: E402
import build_dropout_findings as rev                  # noqa: E402
sys.path.append(os.path.join(rev.REPO, "lib"))
import alignment_sidecar as sidecar                    # noqa: E402

__version__ = "1.0.0"
BLINK = os.path.join(rev.REPO, "compare", "blink_compare.sh")
SUPERSEDE_WITHIN = 10.0          # DV seconds around a nudged blink in which a point it disagrees with is checked
STEEP = rev.STEEP


class Region(NamedTuple):
    """A stretch of the DV timeline where the two models differ, and the
    moment within it where they differ most."""
    start: float                 # DV seconds
    end: float
    dv_secs: float               # the peak
    left_secs: float             # the peak in the left file, for blink_compare -t
    new_offset: float            # left - right, the working model
    old_offset: float            # left - right, the archive model
    fps: float                   # the DV's frame rate: 30000/1001 or 25
    frames: int = 0              # the blink's strip, when placed for one
    note: str = ""               # why the strip is narrower than the change needs
    contested: bool = False      # a point a later blink disagrees with: settled by its own check (point_spots),
                                 # not by the blink nearby, which is often its own earlier reading

    @property
    def change_frames(self) -> float:
        return (self.new_offset - self.old_offset) * self.fps


def _sign(alignment: dict) -> int:
    left = str(alignment.get("left_file", "")).lower()
    return -1 if left.endswith((".dv", ".dif")) else 1


def dv_path(alignment: dict) -> str:
    return str(alignment.get("left_file" if _sign(alignment) < 0 else "right_file", ""))


_DVD_SECONDS: dict[str, float | None] = {}


def dvd_seconds(path: str) -> float | None:
    """A DVD file's length in seconds (its container's duration), or None
    when it cannot be read."""
    if path not in _DVD_SECONDS:
        try:
            out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                  "-of", "default=nw=1:nk=1", path], capture_output=True, text=True).stdout
            _DVD_SECONDS[path] = float(out.strip())
        except (OSError, ValueError):
            _DVD_SECONDS[path] = None
    return _DVD_SECONDS[path]


def covered(pair: Pair) -> tuple[float, float]:
    """The DV stretch (seconds) the DVD also holds, by the working model:
    a DVD recorded from part of the tape (a "PART" transfer) ends -- or
    starts -- inside the DV, and a blink past it has no DVD frame to show."""
    sign = _sign(pair.new)
    dvd = str(pair.new.get("left_file" if sign > 0 else "right_file", ""))
    length = dvd_seconds(dvd) if dvd else None
    if not length:
        return 0.0, pair.duration

    def dv_at(dvd_secs: float) -> float:
        # DVD time = DV time + offset (DVD left) or DV time - offset (DVD
        # right); the offset is read at the DV moment itself.
        t = dvd_secs
        for _ in range(3):
            o = cls.offset_for_dv(pair.new, sign, t)
            t = dvd_secs - o if sign > 0 else dvd_secs + o
        return t
    return max(0.0, dv_at(0.0)), min(pair.duration, dv_at(length))


def dv_standard(path: str) -> tuple[float, float]:
    """(frame rate, duration) of a raw DV capture: NTSC or PAL, by the
    probed rate and verified by frame size, as detect_dropouts reads it."""
    if not os.path.isfile(path):
        raise ValueError(f"DV capture not found: {path}")
    fps = dd.probe_fps(path)
    frame_bytes = dd.raw_dv_frame_bytes(path, fps)
    if not frame_bytes:
        raise ValueError(f"not a raw NTSC or PAL DV stream: {path}")
    return fps, os.path.getsize(path) // frame_bytes / fps


def reach_frames(change_frames: float, fps: float, frames: int) -> int:
    """Frames for a blink: the strip is centred on the working model, so it
    must reach the archive model's frame on its side with a second to
    spare, or the nudge cannot show which of the two is right."""
    return max(frames, 2 * (int(abs(change_frames)) + 1 + round(fps)))


steps = rev.alignment_steps


def clear_spans(start: float, end: float, blocked: list[tuple[float, float]]) -> list[tuple[float, float]]:
    """[start, end] less the blocked spans, as the gaps between them."""
    gaps, at = [], start
    for a, b in sorted(blocked):
        if b < start or a > end:
            continue
        if a > at:
            gaps.append((at, a))
        at = max(at, b)
    if at < end:
        gaps.append((at, end))
    return gaps


def changed_regions(old: dict, new: dict, duration: float, fps: float, min_frames: float = 1.0,
                    margin: float = 0.0, frames: int = 0) -> list[Region]:
    """Every stretch where the models differ by min_frames or more, the
    largest difference first.

    Both models are straight lines between their points on the DV
    timeline, so their difference is too: it is evaluated at every point of
    either model, and a stretch's ends are the exact crossings of the
    threshold, however brief the change. The peak is at a point; a peak held
    over a plateau is taken at the plateau's middle.

    A change that only touches the threshold at an instant is a region of
    no width. A recording break or a splice makes the offset step, and a
    blink reaching across one shows two scenes that no nudge lines up. The
    steps are the steep spans of either model (steps()). With `frames` (the
    smallest strip), each region is given the strip its largest change
    needs and placed as near its peak as keeps the whole strip, and a
    second more, clear of every step and inside the tape. Where the gap
    between the steps around the peak is too short, the blink goes to its
    middle with the strip narrowed to stay a second clear of its ends (a
    quarter of the gap when it is under four seconds), and the region says
    so. Without `frames`, the moment is kept `margin` seconds inside its
    stretch."""
    sign = _sign(new)
    threshold = min_frames / fps
    eps = 1e-9

    def diff(t: float) -> float:
        return cls.offset_for_dv(new, sign, t) - cls.offset_for_dv(old, sign, t)

    knots = sorted({0.0, duration} | {t for model in (old, new)
                                      for t, _ in cls.dv_timeline_points(model, sign) if 0.0 < t < duration})
    # Pieces of the timeline where |diff| >= threshold, cut at exact crossings.
    pieces = []
    for a, b in zip(knots, knots[1:]):
        da, db = diff(a), diff(b)
        cuts = [a, b]
        for level in (threshold, -threshold):
            if (da - level) * (db - level) < 0:
                cuts.append(a + (level - da) / (db - da) * (b - a))
        cuts.sort()
        for u, v in zip(cuts, cuts[1:]):
            if v - u > eps and abs(diff((u + v) / 2)) >= threshold - eps:
                pieces.append((u, v))
    # A change that only touches the threshold -- a peak of exactly one frame
    # at a point, the plausible case with frame-derived offsets -- has no
    # width, and is a region all the same.
    for k in knots:
        if abs(diff(k)) >= threshold - eps and not any(u - eps <= k <= v + eps for u, v in pieces):
            pieces.append((k, k))
    pieces.sort()
    stretches = []
    for u, v in pieces:
        if stretches and u - stretches[-1][1] <= eps:
            stretches[-1] = (stretches[-1][0], v)
        else:
            stretches.append((u, v))

    blocked = steps(new, sign) + steps(old, sign)
    regions = []
    for start, end in stretches:
        candidates = sorted({start, end} | {k for k in knots if start <= k <= end})
        peak = max(abs(diff(t)) for t in candidates)
        at_peak = [t for t in candidates if abs(diff(t)) >= peak - 1e-6]
        t_dv = at_peak[0]
        middle = (at_peak[0] + at_peak[-1]) / 2
        if abs(diff(middle)) >= peak - 1e-6:
            t_dv = middle
        strip, note = 0, ""
        if frames:
            strip = reach_frames(peak * fps, fps, frames)
            spare = strip / fps / 2 + 1.0
            # Clear of the breaks and of the tape's ends; a region's own ends
            # are only where the change crosses the threshold, and the strip
            # may reach past them (a region can be a single instant).
            gaps = clear_spans(0.0, duration, blocked) or [(0.0, duration)]

            def distance(g):
                return 0.0 if g[0] <= t_dv <= g[1] else min(abs(t_dv - g[0]), abs(t_dv - g[1]))
            roomy = [(a + spare, b - spare) for a, b in gaps if b - a >= 2 * spare]
            home = min(gaps, key=distance)
            if roomy and (home[1] - home[0] >= 2 * spare or not (home[0] <= t_dv <= home[1])):
                lo, hi = min(roomy, key=distance)
                t_dv = min(max(t_dv, lo), hi)
            else:
                a, b = home
                length = b - a
                t_dv = (a + b) / 2
                half = length / 2 - 1.0 if length > 4.0 else length / 4
                fitted = max(2, 2 * int(half * fps))
                if fitted < strip:
                    strip = fitted
                    if fitted // 2 < peak * fps:
                        note = (f"narrowed to {fitted} frames to stay clear of breaks in a {length:.1f} s gap: "
                                f"the nudge reaches {fitted // 2} frames, short of the archive model "
                                f"{peak * fps:.0f} away")
        else:
            lo, hi = start + margin, end - margin
            if lo <= hi:
                t_dv = min(max(t_dv, lo), hi)
        n, o = cls.offset_for_dv(new, sign, t_dv), cls.offset_for_dv(old, sign, t_dv)
        left = t_dv + n if sign > 0 else t_dv
        regions.append(Region(start, end, t_dv, left, n, o, fps, strip, note))
    return sorted(regions, key=lambda r: -abs(r.new_offset - r.old_offset))


class Pair(NamedTuple):
    name: str
    tape: str
    working: str
    archive: str
    old: dict
    new: dict
    fps: float                   # the DV's
    duration: float              # the DV's, seconds


def changed_pairs(root: str, standard=dv_standard) -> list[Pair]:
    """The pairs whose working alignment holds accepted points the archive
    does not: only those have a new model to check. A pair whose DV cannot
    be read is reported and left out: its frame rate is not assumed."""
    pairs = []
    for name, working, archive in rev.accepted_alignment_changes(root):
        with open(working, encoding="utf-8") as fh:
            new = json.load(fh)
        with open(archive, encoding="utf-8") as fh:
            old = json.load(fh)
        try:
            fps, duration = standard(dv_path(new))
        except ValueError as exc:
            print(f"[ERROR] {name}: {exc}", file=sys.stderr)
            continue
        pairs.append(Pair(name, rev.tape_of(dv_path(new)), working, archive, old, new, fps, duration))
    return pairs


def every_pair(root: str, standard=dv_standard) -> list[Pair]:
    """A pair for every tape folder of the tree, changed or not: the archive
    alignment it was built from and its working alignment -- the file every
    blink checks and installs into, points no blink has checked included
    (a build falls back to the archive while it holds those, and blinking
    them is what clears it) -- or the archive while there is no working file."""
    pairs, seen = [], set()
    updates = os.path.join(root, rev.ALIGNMENT_DIR)
    for vpath in sorted(glob.glob(os.path.join(root, "*", "verdicts.json"))):
        if os.path.basename(os.path.dirname(vpath)).endswith((".building", ".previous")):
            continue
        try:
            with open(vpath, encoding="utf-8") as fh:
                verdicts = json.load(fh)
            archive = str(verdicts.get("archive_alignment") or verdicts.get("alignment") or "")
            if os.path.dirname(os.path.abspath(archive)) == updates:
                archive = rev.archive_alignment_for(root, archive)
            if not archive or not os.path.isfile(archive):
                continue
            with open(archive, encoding="utf-8") as fh:
                old = json.load(fh)
            name = rev.pair_name(archive)
            working = os.path.join(updates, f"{name}.alignment.json")
            with open(working if os.path.isfile(working) else archive, encoding="utf-8") as fh:
                new = json.load(fh)
        except (OSError, ValueError, TypeError, AttributeError):
            continue
        if name in seen:
            continue
        seen.add(name)
        try:
            fps, duration = standard(dv_path(new))
        except ValueError as exc:
            print(f"[ERROR] {name}: {exc}", file=sys.stderr)
            continue
        pairs.append(Pair(name, rev.tape_of(dv_path(new)), working, archive, old, new, fps, duration))
    return pairs


DECIDED_REPAIRS = ("splice", "recapture", "misaligned")   # a repair is made on the DV's own frame: no blink
BLINK_KB_PER_FRAME = 63          # two JPEG strips, measured on the Hi8 blinks
BLINK_SECONDS = 15               # extraction time of one blink, roughly


recorded_breaks = rev.recorded_breaks


BREAK_SIDE = 30.0                # seconds beside a break in which a saved blink covers that side


DRIFT_PER_HOUR = 9.0             # frames: faster than the drift between breaks (at most ~5 an hour measured)
BISECT_DONE = 4.0                # seconds: a jump bracketed this closely is located


def verified_readings(root: str, pair: Pair) -> list[tuple[float, float]]:
    """(DV seconds, offset) of every blink-verified moment of a pair's tape:
    the working alignment's blink readings and blink-confirmed points, and
    the saves still waiting for --install in the blink folders -- each
    folder's latest, the one installing keeps (rev.latest_pending_saves)."""
    sign = _sign(pair.new)
    out = []
    for p in pair.new.get("offset_points") or []:
        if str(p.get("saved_by", "")).startswith("blink_compare.sh") or p.get("blink_confirmed_at"):
            secs, offset = float(p["secs"]), float(p["offset"])
            out.append((secs - offset if sign > 0 else secs, offset))
    for path, data in rev.latest_pending_saves(root):
        folder = os.path.dirname(path)
        try:
            with open(os.path.join(os.path.dirname(folder), "regions.tsv"), encoding="utf-8") as fh:
                row = next((r for r in csv.DictReader(fh, delimiter="\t")
                            if r.get("blink") == os.path.basename(folder)), None)
            if not row or row.get("tape") != pair.tape:
                continue
            secs, offset = float(data["aligned_at_secs"]), float(data["offset"])
        except (OSError, ValueError, KeyError, TypeError):
            continue
        out.append((secs - offset if sign > 0 else secs, offset))
    return sorted(out)


def unexplained_jumps(readings: list[tuple[float, float]], fps: float,
                      breaks: list[tuple[float, float]]) -> list[tuple[float, float, float, float]]:
    """(t1, o1, t2, o2) for each pair of neighbouring verified readings
    further apart than a frame plus the drift their distance allows
    (DRIFT_PER_HOUR), with no recording break between them and more than
    BISECT_DONE apart: the offset jumps somewhere between, and nothing says
    where. The DVD transfers run continuously, so such a jump is in the DV
    capture, and only blinks between can place it. Drift is not a jump: its
    midpoint lies between the two readings, not on either."""
    out = []
    for (t1, o1), (t2, o2) in zip(readings, readings[1:]):
        if abs(o2 - o1) * fps <= 1.0 + DRIFT_PER_HOUR * (t2 - t1) / 3600 or t2 - t1 <= BISECT_DONE:
            continue
        if any(a <= t2 and b >= t1 for a, b in breaks):
            continue
        out.append((t1, o1, t2, o2))
    return out


def bisect_spot(pair: Pair, t1: float, o1: float, t2: float, o2: float, frames: int,
                mid: float | None = None) -> Region:
    """The blink between two readings that disagree -- halfway, or at `mid`
    -- centred between their offsets with a strip that reaches both:
    whichever the pictures match there tells which side the jump is on."""
    sign, fps = _sign(pair.new), pair.fps
    mid = (t1 + t2) / 2 if mid is None else mid
    o_mid = (o1 + o2) / 2
    strip = max(frames, 2 * (int(abs(o2 - o1) * fps / 2) + 1 + round(fps)))
    note = (f"bisect: {(o2 - o1) * fps:+.1f} fr jump between DV {hms(t1)} and {hms(t2)} "
            f"({t2 - t1:.0f} s); nudge to whichever side matches")
    return Region(t1, t2, mid, mid + o_mid if sign > 0 else mid, o_mid,
                  cls.offset_for_dv(pair.old, sign, mid), fps, strip, note)


def bisect_region(pair: Pair, t1: float, o1: float, t2: float, o2: float, frames: int,
                  avoid: list[float] = ()) -> Region:
    """bisect_spot at the moment of the middle half of the interval where
    the DV picture moves most: a still picture matches either offset, so a
    blink there cannot say which side of it the jump is."""
    quarter = (t2 - t1) / 4
    return bisect_spot(pair, t1, o1, t2, o2, frames,
                       moving_moment(pair, t1 + quarter, t2 - quarter, (t1 + t2) / 2, frames, avoid))


def jump_frames(region: Region) -> float:
    """The jump a bisection blink was made to locate, in frames (from its
    note); 0 for any other blink."""
    m = re.match(r"bisect: ([+-]?\d+(?:\.\d+)?) fr jump", region.note)
    return float(m.group(1)) if m else 0.0


MOVING_SAMPLES = 24              # at most this many moments, 5 s apart, sampled for movement across a range
STILL_NEAR = 2.0                 # a moment within this of one found too still is not offered again


def motion(pair: Pair, dv: float, frames: int) -> float:
    """How much the DV picture changes from frame to frame across a strip
    centred at `dv` (mean grey-level difference of consecutive thumbnails);
    0 without picture."""
    import numpy as np
    thumbs = cls.dv_thumbnails(dv_path(pair.new), round(max(0.0, dv - frames / pair.fps / 2) * pair.fps), frames,
                               frame_bytes=dv_frame_bytes(pair))
    if len(thumbs) < 2 or sum(flat(t) for t in thumbs) >= BLANK_SHARE * len(thumbs):
        return 0.0
    return float(np.abs(np.diff(thumbs, axis=0)).mean())


def moving_moment(pair: Pair, lo: float, hi: float, near: float, frames: int,
                  avoid: list[float] = ()) -> float:
    """The moment of lo..hi where the DV picture moves most, of
    up to MOVING_SAMPLES spread across it and away from `avoid` (moments found too
    still to judge); `near` when nothing there moves or can be read."""
    if hi - lo < 1.0:
        return near
    n = min(MOVING_SAMPLES, max(3, int((hi - lo) / 5)))
    candidates = [lo + (hi - lo) * (k + 0.5) / n for k in range(n)]
    candidates = [t for t in candidates if all(abs(t - a) >= STILL_NEAR for a in avoid)]
    best, score = near, 0.0
    for t in candidates:
        try:
            m = motion(pair, t, frames)
        except (OSError, ValueError):
            continue
        if m > score:
            best, score = t, m
    return best


FIELD_FRAMES = 40                # DV frames (80 fields) matched field by field
FIELD_CLEAR = 1.15               # the best field shift is clear when both its neighbours are this much worse
FIELD_SIZE = (160, 60)           # a field's thumbnail: vertical detail halved, as a field's is
FIELD_TOOLS = ("ffmpeg", "ffprobe")
BETWEEN_REACH = 3                # frames either side of the nudge shown that `between two nudges` looks


class FieldMatch(NamedTuple):
    """The offset at which the DVD's fields match the DV's, to a field."""
    offset: float                # in the alignment's own sense (left minus right)
    between: bool                # an odd number of fields: half a frame from any frame pairing
    clear: bool                  # the best shift stands out from both of its neighbours
    distance: float
    neighbour: float


def dv_frame_bytes(pair: Pair) -> int:
    """A raw DV frame's size: 120000 bytes NTSC, 144000 PAL."""
    return 144000 if pair.fps < 27 else 120000


def field_order(path: str) -> str:
    """'tff' or 'bff' for a video file, by its stream's field order; tff
    when it says nothing (MPEG-2 from a DVD recorder is top first)."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                          "stream=field_order", "-of", "default=nw=1:nk=1", path],
                         capture_output=True, text=True).stdout.strip()
    return "bff" if out in ("bb", "bt") else "tff"


def _fields(raw: bytes):
    import numpy as np
    n = FIELD_SIZE[0] * FIELD_SIZE[1]
    a = np.frombuffer(raw, dtype=np.uint8)
    a = a[:len(a) // n * n].reshape(-1, n).astype(float)
    return (a - a.mean(axis=1, keepdims=True)) / (a.std(axis=1, keepdims=True) + 1.0)


def field_match(pair: Pair, region: Region, frames: int = FIELD_FRAMES) -> FieldMatch | None:
    """Match FIELD_FRAMES of DV around the blink's moment against the DVD
    field by field, within reach of the offset the blink was made with. A
    blink pairs whole frames, so when the two transfers are an odd number
    of fields apart -- the DV capture gained or lost one field somewhere --
    the best pairing lies between two nudges; this finds it. Each field is
    normalised, so the transfers' different levels do not count. None when
    either file cannot be read there."""
    if any(shutil.which(t) is None for t in FIELD_TOOLS):
        return None                                   # the walk goes on without field matching
    sign, fps = _sign(pair.new), pair.fps
    dv, dvd = dv_path(pair.new), str(pair.new.get("right_file" if sign < 0 else "left_file", ""))
    field = 1 / (2 * fps)
    first = max(0, round((region.dv_secs - frames / fps / 2) * fps))
    dv_first = first / fps
    w, h = FIELD_SIZE
    scale = f"separatefields,scale={w}:{h}"
    d = _fields(subprocess.run(["bash", "-c", f"dd if={shlex.quote(dv)} bs={dv_frame_bytes(pair)} skip={first} "
                                              f"count={frames} status=none | ffmpeg -nostdin -v error -i - "
                                              f"-vf setfield=bff,{scale} -pix_fmt gray -f rawvideo -"],
                               capture_output=True).stdout)
    reach = max(0.35, min(1.0, region.frames / fps / 2))
    start = dv_first + sign * region.new_offset - reach
    dvd_start = cls.probe_start_time(dvd)
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "info", "-ss", f"{max(0.0, start - 1.0):.3f}", "-copyts",
                        "-i", dvd, "-an", "-vf",
                        f"select='gte(pts*TB,{start + dvd_start - 0.5 / fps:.4f})',showinfo,"
                        f"setfield={field_order(dvd)},{scale}",
                        "-frames:v", str(2 * (frames + int(2 * reach * fps) + 2)), "-pix_fmt", "gray",
                        "-f", "rawvideo", "-"],
                       capture_output=True)
    # pts_time is printed to 10 ms; the pts and its time base are exact.
    base = re.search(rb"config in time_base: (\d+)/(\d+)", r.stderr)
    pts = re.search(rb" pts:\s*(-?\d+)", r.stderr)
    e = _fields(r.stdout)
    if len(d) < 2 * frames or base is None or pts is None or len(e) <= len(d) + 2:
        return None
    dvd_first = int(pts.group(1)) * int(base.group(1)) / int(base.group(2)) - dvd_start
    k, distance, neighbour, clear = field_shift(d, e)
    return FieldMatch(round(sign * (dvd_first + k * field - dv_first), 6), k % 2 == 1, clear, distance, neighbour)


def field_shift(d, e) -> tuple[int, float, float, bool]:
    """(k, distance, the better neighbour's distance, clear): the shift k at
    which the run of DV fields `d` best matches the DVD fields `e[k:]`. It
    is clear when both neighbouring shifts are FIELD_CLEAR worse and it is
    not at either end of the search."""
    import numpy as np
    dist = np.array([np.abs(e[k:k + len(d)] - d).mean() for k in range(len(e) - len(d) + 1)])
    k = int(dist.argmin())
    neighbour = min(dist[j] for j in (k - 1, k + 1) if 0 <= j < len(dist))
    return k, float(dist[k]), float(neighbour), bool(neighbour >= FIELD_CLEAR * dist[k]) and 0 < k < len(dist) - 1


FLAT = 6.0                       # a frame's grey spread under this (twice this when near black) has no picture
BLANK_SHARE = 0.8                # a strip this much of which has no picture cannot be judged


def flat(pixels) -> bool:
    """No picture: a flat frame, or a near-black one whose spread is only
    noise. A dark picture with detail is a picture."""
    import numpy as np
    a = np.asarray(pixels, dtype=float)
    return a.std() < FLAT or (a.mean() < 20 and a.std() < 2 * FLAT)


def strip_blank(folder: str) -> bool:
    """Whether a made blink shows no picture to judge: most frames of either
    strip are flat or black -- a recording break, the tape before its first
    recording or after its last, a stretch never recorded on."""
    from PIL import Image
    for side in ("frames_left", "frames_right"):
        path = os.path.join(folder, side)
        names = sorted(n for n in os.listdir(path) if n.endswith(".jpg")) if os.path.isdir(path) else []
        if not names:
            continue
        empty = 0
        for n in names:
            try:
                with Image.open(os.path.join(path, n)) as im:
                    empty += flat(im.convert("L").resize((64, 48)))
            except (OSError, ValueError):
                pass                                  # unreadable: not known to be empty
        if empty >= BLANK_SHARE * len(names):
            return True
    return False


def dv_picture(pair: Pair, dv: float, frames: int) -> bool:
    """Whether the DV has picture across a strip centred at `dv`: its first,
    middle and last frames, read directly from the capture."""
    half = frames / pair.fps / 2
    for t in (dv - half, dv, dv + half):
        thumb = cls.dv_thumbnails(dv_path(pair.new), round(max(0.0, t) * pair.fps), 1,
                                  frame_bytes=dv_frame_bytes(pair))
        if len(thumb) == 0 or flat(thumb[0]):
            return False
    return True


def picture_moment(pair: Pair, region: Region, frames: int, step: float = 2.0) -> float | None:
    """The moment nearest a blank blink's own, within the range it may move
    in (region.start to region.end), where the DV has picture; None when
    there is none, or it may not move (a point's check)."""
    if region.end - region.start < step:
        return None
    k = 1
    while True:
        tried = False
        for t in (region.dv_secs + k * step, region.dv_secs - k * step):
            if region.start <= t <= region.end:
                tried = True
                if dv_picture(pair, t, frames):
                    return t
        if not tried:
            return None
        k += 1


def moved(pair: Pair, region: Region, t: float, why: str = "blank there") -> Region:
    """The blink moved to DV `t`: a bisection keeps the offset between its
    two sides, and a proposal the offset it proposes (what the blink is to
    test); any other takes the working model's offset there."""
    sign = _sign(pair.new)
    keep = region.note.startswith(("bisect", "proposed"))
    offset = region.new_offset if keep else cls.offset_for_dv(pair.new, sign, t)
    return region._replace(dv_secs=t, left_secs=t + offset if sign > 0 else t, new_offset=offset,
                           old_offset=cls.offset_for_dv(pair.old, sign, t),
                           note=re.sub(r" \(moved from DV [^)]*\)$", "", region.note)
                           + f" (moved from DV {hms(region.dv_secs)}: {why})")


def survey_spots(pair: Pair, minutes: float, frames: int, breaks: list[tuple[float, float]] = (),
                 done: list[float] = ()) -> list[tuple[str, Region]]:
    """A survey of a pair's alignment: a blink wholly on each side of every
    break -- the steps of either model and the recording breaks the
    classifier found -- and between them blinks enough that no stretch of
    tape is longer than `minutes` without one. Between breaks the offset drifts a few frames an hour, so these
    confirm or correct the model everywhere an event can fall. A grid blink
    whose strip would reach into a break moves to the nearest clear moment
    of its interval, or goes when a break's own blink is within ten seconds.
    The points accepted from the older still-based review that no blink has
    confirmed are part of the model too, and each gets a blink at its own
    moment (point_spots); a grid blink within ten seconds of one goes.

    `done` are the DV moments of this tape already blinked and saved, in
    any walk and by any mode. The survey asks for coverage, not particular
    moments: the gaps are measured between the blinks already saved, and a
    break's blink goes when one lies on that side of it within BREAK_SIDE
    seconds, so a survey rerun -- or one after blinks made for other
    reasons, or with a smaller `minutes` -- asks only for what is still
    missing."""
    sign, fps = _sign(pair.new), pair.fps
    spare = frames / fps / 2 + 1.0
    spans = sorted(steps(pair.new, sign) + steps(pair.old, sign) + list(breaks))
    merged: list[list[float]] = []
    for a, b in spans:
        if merged and a <= merged[-1][1] + 2 * spare:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    first, last = covered(pair)
    lo, hi = first + spare, last - spare
    points = reachable_points(pair, frames)
    out, _ = drop_blinked([(pair, 0, r, "") for r in points if not r.contested], {pair.tape: list(done)})
    out = [("point", e[2]) for e in out] + [("contested", r) for r in points if r.contested]
    for a, b in merged:
        if lo <= a - spare <= hi and not any(a - BREAK_SIDE <= d <= a for d in done):
            out.append(("before", spot(pair, a - spare, frames)._replace(
                start=max(lo, a - BREAK_SIDE), end=a - spare, note=f"before the break at DV {hms(a)}")))
        if lo <= b + spare <= hi and not any(b <= d <= b + BREAK_SIDE for d in done):
            out.append(("after", spot(pair, b + spare, frames)._replace(
                start=b + spare, end=min(hi, b + BREAK_SIDE), note=f"after the break at DV {hms(b)}")))

    def clear(t):
        return lo <= t <= hi and not any(a - spare < t < b + spare for a, b in merged)
    # No stretch longer than `minutes` without a blink: every gap between
    # the moments already blinked or asked for (and the ends of the DVD's
    # pictures) that is longer gets blinks evenly spaced across it. A blink
    # that would reach into a break moves to the nearest clear moment of its
    # gap, or goes.
    step = minutes * 60.0
    known = sorted({lo, hi} | {d for d in done if lo <= d <= hi} | {r.dv_secs for _, r in out})
    for a, b in zip(known, known[1:]):
        if b - a <= step:
            continue
        n = math.ceil((b - a) / step) - 1
        for j in range(1, n + 1):
            t = a + (b - a) * j / (n + 1)
            if not clear(t):
                near = [x for c, d in merged for x in (c - spare, d + spare) if clear(x) and a < x < b]
                if not near:
                    continue
                t = min(near, key=lambda x: abs(x - t))
            if any(abs(r.dv_secs - t) < 10.0 for _, r in out):
                continue
            out.append(("survey", spot(pair, t, frames)._replace(
                start=max(lo, t - step / 2), end=min(hi, t + step / 2), note=f"every {minutes:g} min")))
    return sorted(out, key=lambda x: x[1].dv_secs)


def holds(span: tuple[float, float], dv: float) -> bool:
    """Whether the DVD has a frame at DV `dv`, given covered()'s span: its
    end is the container's duration, where no frame begins, so exclusive."""
    return span[0] <= dv < span[1]


def reachable_points(pair: Pair, frames: int) -> list[Region]:
    """point_spots where the DVD has a frame (covered): the points a blink
    can check."""
    span = covered(pair)
    return [r for r in point_spots(pair, frames) if holds(span, r.dv_secs)]


def out_of_reach(pair: Pair, dv: float) -> str:
    """Where a DV moment lies that no blink can show, or "" when a blink
    can: before the DV's first frame or after its last, or where the DVD
    has no frame (outside covered)."""
    if dv < 0.0:
        return "before the DV's first frame"
    if dv >= pair.duration:
        return "after the DV's last frame"
    first, last = covered(pair)
    return "" if holds((first, last), dv) else \
        f"where the DVD has no frame (it holds DV {hms(first)}-{hms(last)})"


def report_unreachable(pair: Pair, beyond: list[Region]) -> None:
    for r in beyond:
        print(f"== {pair.tape}: the point at DV {hms(r.dv_secs)} ({r.new_offset:+.3f} s) lies "
              f"{out_of_reach(pair, r.dv_secs)}: it cannot be blinked. Check or remove it in {pair.working}.")


def unreachable_points(pair: Pair, frames: int, done: list[float] = ()) -> list[Region]:
    """The points a survey would check that lie where no blink can show
    them (out_of_reach) and no blink has settled: they cannot be blinked,
    so the survey names them rather than calling the tape complete. A
    point outside the DV is never settled by a blink beside it: a blink
    asked for DV 0 shows the frames from DV 0 on, not the point before."""
    beyond = [r for r in point_spots(pair, frames) if out_of_reach(pair, r.dv_secs)]
    outside = [r for r in beyond if not 0.0 <= r.dv_secs < pair.duration]
    kept, _ = drop_blinked([(pair, 0, r, "") for r in beyond if r not in outside], {pair.tape: list(done)})
    return sorted(outside + [e[2] for e in kept], key=lambda r: r.dv_secs)


def held_both_sides(root: str, tape: str) -> set[tuple[str, str]]:
    """The findings of a tape, by index and first frame, where the judge's
    picture check of the alignment (judge_dropouts.alignment_check) held a
    second before the event and a second after -- as recorded in the tape's
    verdicts.json (alignment_held), not as its status says: "ok" is also
    one side checked alone, an anchor's or a blink's. Empty when it cannot
    be read."""
    try:
        with open(os.path.join(root, tape, "verdicts.json"), encoding="utf-8") as fh:
            results = json.load(fh).get("results") or []
    except (OSError, ValueError, AttributeError):
        return set()
    return {(str(e.get("index")), str(e.get("start_frame"))) for e in results
            if isinstance(e.get("alignment_held"), list) and {"before", "after"} <= set(e["alignment_held"])}


def decided_spots(root: str, pair: Pair, frames: int) -> list[tuple[Region, str]]:
    """(blink, plan item) for every event of the pair's tape that REVIEW_PLAN.md
    decides a splice or recapture for, or ticks misaligned, where nothing
    vouches for the DVD frame the decision rests on: a moment ticked
    misaligned; one where the judge's picture check of the alignment is not
    recorded as holding on both sides (held_both_sides); and one in a step
    of the working model, between the anchors either side of a break, where
    the offset is drawn across the break, not measured. Elsewhere the
    survey has blinked the model every few minutes, the judge's check
    placed the DVD within three frames of it on both sides, and the verdict
    searched judge_dropouts.SEARCH_FRAMES_DEFAULT frames either side: a
    blink there could not change the verdict. Each is blinked at the
    event's own moment, so its alignment can be corrected and the event
    judged again. A repair is made on the DV's own frame and is not
    blinked."""
    decisions = rev.plan_decisions(os.path.join(root, "REVIEW_PLAN.md"))
    held = held_both_sides(root, pair.tape)
    model_steps = steps(pair.new, _sign(pair.new))
    out = []
    for r in rev.plan_rows(root):
        if r["tape"] != pair.tape:
            continue
        key = rev.item_key(r)
        dec = decisions.get(key)
        wanted = [m for m in DECIDED_REPAIRS if dec and m in dec.marks]
        if not wanted:
            continue
        dv = finding_moment(pair, r)
        if "misaligned" not in wanted and (str(r.get("index")), str(r.get("dv_frame"))) in held \
                and not any(a < dv < b for a, b in model_steps):
            continue
        region = spot(pair, dv, frames)
        what = key.split("  ", 2)[-1]
        note = f"decided {'/'.join(wanted)}: {what}" + (f"; {region.note}" if region.note else "")
        out.append((region._replace(note=note), key))
    return sorted(out, key=lambda x: x[0].dv_secs)


def proposal_spots(root: str, pair: Pair, frames: int) -> list[Region]:
    """A blink at each of the pair's open proposals (rev.open_proposals, the
    same list the plan counts), centred on the point with its own offset: a
    proposal is where to blink, the blink says what is so. A blink within
    PROPOSAL_REACH of it, no break between, answers it as well as one at its
    own moment, so the blink may move within that stretch -- to picture, or
    where the picture moves ("can't tell: move") -- when the proposal's own
    moment cannot be judged."""
    sign = _sign(pair.new)
    breaks = rev.proposal_breaks(root, pair.tape, pair.fps, pair.new)
    span = covered(pair)
    out = []
    for record in rev.open_proposals(root, pair.working).open:
        p = record.get("point", record)
        secs, offset, dv = float(p["secs"]), float(p["offset"]), float(record["dv"])
        if not holds(span, dv):
            continue
        # The stretch the blink may move in: within reach of the proposal,
        # on its side of every break and alignment step, where the DVD has
        # frames.
        lo = max([dv - rev.PROPOSAL_REACH, span[0]] + [b for a, b in breaks if b <= dv])
        hi = min([dv + rev.PROPOSAL_REACH, span[1] - 1.0 / pair.fps] + [a for a, b in breaks if a >= dv])
        which = record.get("which") or ""
        event = record.get("event")
        note = ("proposed: " + (f"{which} anchor of a break" if which in ("before", "after") else "a defect both carry")
                + (f", event #{event}" if event is not None else ""))
        out.append(Region(lo, hi, dv, secs, offset, cls.offset_for_dv(pair.old, sign, dv), pair.fps, frames, note))
    return sorted(out, key=lambda r: r.dv_secs)


def misaligned_spots(root: str, pair: Pair, frames: int, waiting: set[str] | None = None) -> list[tuple[Region, str]]:
    """(blink, plan item) for every finding of the pair's tape the DVD
    comparison left misaligned -- it could not tell it was looking at the
    same moment -- that no blink has checked yet: none installed within
    reach on the same stretch of the alignment (judge_dropouts.blink_checked,
    the test the next build applies), and no save --install would install
    waiting for this finding (`waiting`, the plan items of those saves:
    waiting_items). A blink there settles the alignment, and the rebuild
    then judges the finding. The blink may move within that reach when its
    own moment cannot be judged."""
    sign = _sign(pair.new)
    if waiting is None:
        waiting = waiting_items(root)
    span = covered(pair)
    recorded = recorded_breaks(root, pair.tape, pair.fps)
    walls = rev.proposal_breaks(root, pair.tape, pair.fps, pair.new)     # recorded breaks and alignment steps
    out = []
    for r in rev.plan_rows(root):
        if r["tape"] != pair.tape or r.get("verdict") != "misaligned":
            continue
        key = rev.item_key(r)
        dv = finding_moment(pair, r)
        if key in waiting or cls.blink_checked(pair.new, sign, dv, pair.fps, recorded) or not holds(span, dv):
            continue
        region = spot(pair, dv, frames)
        # The stretch the blink may move in: within reach, on the finding's
        # side of every recorded break and alignment step -- a reading on
        # the far side would not settle it (judge_dropouts.blink_checked).
        lo = max([span[0], dv - cls.BLINK_REACH] + [b for a, b in walls if b <= dv])
        hi = min([span[1] - 1.0 / pair.fps, dv + cls.BLINK_REACH] + [a for a, b in walls if a >= dv])
        note = (f"misaligned: the comparison could not tell the DVD row is the same moment -- "
                f"{key.split('  ', 2)[-1]}" + (f"; {region.note}" if region.note else ""))
        out.append((region._replace(start=lo, end=hi, note=note), key))
    return sorted(out, key=lambda x: x[0].dv_secs)


def hms(secs: float) -> str:
    return rev.hms(secs)


def parse_time(text: str) -> float:
    """Seconds from SS, MM:SS or HH:MM:SS, each with an optional fraction."""
    parts = text.strip().split(":")
    if not 1 <= len(parts) <= 3 or not all(parts):
        raise ValueError(f"not a time: {text!r}")
    secs = 0.0
    for part in parts:
        value = float(part)
        if value < 0 or value != value:
            raise ValueError(f"not a time: {text!r}")
        secs = secs * 60 + value
    return secs


def crossed_steps(pair: Pair, dv: float, frames: int) -> list[tuple[float, float]]:
    half = frames / pair.fps / 2
    return [(a, b) for a, b in steps(pair.new, _sign(pair.new)) + steps(pair.old, _sign(pair.old))
            if a < dv + half and b > dv - half]


def finding_moment(pair: Pair, r: dict) -> float:
    """The DV moment a blink of a finding is centred on: the frame its
    stills show large beside the DVD (shown_frame, the event's worst), so
    the blink's centre pair is the frame that was judged; the event's first
    frame for findings built before the stills' frame was recorded."""
    return rev.finding_secs(r, pair.fps)


def spot(pair: Pair, dv: float, frames: int) -> Region:
    """A blink at a DV moment of your choosing, centred on the working model.
    It is placed where asked; a strip that reaches a break or splice says so."""
    sign = _sign(pair.new)
    n, o = cls.offset_for_dv(pair.new, sign, dv), cls.offset_for_dv(pair.old, sign, dv)
    crossed = crossed_steps(pair, dv, frames)
    note = ("the strip reaches the break or splice at DV " + ", ".join(f"{hms(a)}-{hms(b)}" for a, b in crossed)
            + ": judge the frames on this moment's side of it") if crossed else ""
    return Region(dv, dv, dv, dv + n if sign > 0 else dv, n, o, pair.fps, frames, note)


def settled_at(p: dict) -> str:
    """When a blink of this tool last measured or confirmed the point, ""
    if none has -- or if the point has been contested since."""
    source = str(p.get("saved_by", ""))
    settled = max(str(p.get("blink_confirmed_at") or ""),
                  str(p.get("reviewed_at") or "") if source.startswith("blink_compare.sh") else "")
    return settled if settled and str(p.get("contested_at") or "") <= settled else ""


def point_spots(pair: Pair, frames: int) -> list[Region]:
    """A blink at each point of the model that no blink of this tool has
    measured or confirmed, centred on the point with its own offset: the
    archive's points -- blinks made with an older blink_compare, or offsets
    recovered from them automatically -- and those accepted from
    the older still-based review, judged from stills. The model is a straight line
    between its points, so one wrong point misplaces the DVD all the way to
    its neighbours, and a blink elsewhere cannot see it. At nudge 0 the
    import records the confirmation on the point; nudged, it replaces the
    point with the blink's reading."""
    sign = _sign(pair.new)
    archive = pair.old.get("offset_points") or []
    spans = steps(pair.new, sign)
    out = []
    for p in pair.new.get("offset_points") or []:
        source = str(p.get("saved_by", ""))
        settled = max(str(p.get("blink_confirmed_at") or ""),
                      str(p.get("reviewed_at") or "") if source.startswith("blink_compare.sh") else "")
        if settled and str(p.get("contested_at") or "") <= settled:
            continue                                  # measured or confirmed by a blink, and not contested since
        try:
            secs, offset = float(p["secs"]), float(p["offset"])
        except (KeyError, TypeError, ValueError):
            continue
        dv = secs - offset if sign > 0 else secs
        contested = bool(p.get("contested_at") and str(p["contested_at"]) > settled and settled)
        if contested:
            kind = f"point contested by {p.get('contested_by', 'a later blink')}"
        elif any(rev.same_alignment_point(p, q) for q in archive):
            kind = "archive point" + (f" ({source.split(' from ')[0]})" if source else
                                      " (no provenance)" if not p.get("extraction_revision") else "")
        elif source.startswith(("judge_dropouts", "classify_events_against_dvd")):
            kind = "review-accepted " + ("break anchor" if "break anchor" in source else "defect point")
        else:
            kind = f"point ({source or 'no provenance'})"
        side = (" before a break: judge the frames up to the centre" if any(abs(a - dv) < 1e-6 for a, _ in spans)
                else " after a break: judge the frames from the centre on" if any(abs(b - dv) < 1e-6 for _, b in spans)
                else "")
        out.append(Region(dv, dv, dv, secs, offset, cls.offset_for_dv(pair.old, sign, dv), pair.fps, frames,
                          f"{kind}{side}", contested))
    return sorted(out, key=lambda r: r.dv_secs)


def anchor_spots(pair: Pair, frames: int) -> list[Region]:
    """A blink at each accepted break anchor of a pair, centred on the
    anchor with its own offset: the break's edge on both transfers, so the
    frames either side show whether the anchor pairs the same pictures.
    The half of the strip past the break shows the other scene."""
    sign = _sign(pair.new)
    archive = pair.old.get("offset_points") or []
    spans = steps(pair.new, sign)
    out = []
    for p in pair.new.get("offset_points") or []:
        if "break anchor" not in str(p.get("saved_by", "")) or any(rev.same_alignment_point(p, q) for q in archive):
            continue
        secs, offset = float(p["secs"]), float(p["offset"])
        dv = secs - offset if sign > 0 else secs
        side = ("before a break: judge the frames up to the centre" if any(abs(a - dv) < 1e-6 for a, _ in spans)
                else "after a break: judge the frames from the centre on" if any(abs(b - dv) < 1e-6 for _, b in spans)
                else "a break anchor")
        out.append(Region(dv, dv, dv, secs, offset, cls.offset_for_dv(pair.old, sign, dv), pair.fps, frames,
                          f"anchor {side}"))
    return sorted(out, key=lambda r: r.dv_secs)


def strip_frames(region: Region, frames: int) -> int:
    """Frames for a region's blink: the strip it was placed for, widened
    when it would not reach the archive model's frame (reach_frames)."""
    return max(region.frames, reach_frames(region.change_frames, region.fps, frames))


def blink(pair: Pair, region: Region, out_dir: str, frames: int) -> subprocess.CompletedProcess:
    left, right = pair.new["left_file"], pair.new["right_file"]
    return subprocess.run([BLINK, "-t", f"{region.left_secs:.3f}", "-o", f"{region.new_offset:.6f}",
                           "-n", str(frames), "-r", "1", "-d", out_dir, "-j", out_dir,
                           "-l", pair.new.get("left_label") or os.path.basename(left),
                           "-L", pair.new.get("right_label") or os.path.basename(right),
                           left, right], capture_output=True, text=True)


def write_index(out: str, rows: list[tuple[Pair, int, Region, str]], min_frames: float, chosen: bool = False,
                root: str = "<root>") -> str:
    cells = []
    current = None
    for pair, number, region, status in rows:
        if pair.name != current:
            current = pair.name
            cells.append(f'<tr class="pair"><th colspan="7">{html.escape(pair.tape)} '
                         f'<span>({html.escape(pair.name)})</span></th></tr>')
        link = (f'<a href="{html.escape(status)}/index.html">blink</a>' if not status.startswith("failed")
                else html.escape(status))
        cells.append(f"<tr><td>{number}</td><td>{hms(region.dv_secs)}</td><td>{hms(region.left_secs)}</td>"
                     f"<td>{region.new_offset:+.3f}</td><td>{region.old_offset:+.3f}</td>"
                     f"<td>{region.change_frames:+.1f}</td><td>{link}</td></tr>")
        if region.note:
            cells.append(f'<tr><td></td><td colspan="6" class="note">{html.escape(region.note)}</td></tr>')
    page = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Alignment changes</title>
<style>
:root {{ --bg:#fff; --fg:#1b1b1b; --muted:#666; --line:#ddd; --band:#f3f3f3; --link:#0b57d0; }}
@media (prefers-color-scheme: dark) {{ :root {{ --bg:#161616; --fg:#e8e8e8; --muted:#999;
  --line:#333; --band:#222; --link:#8ab4f8; }} }}
body {{ background:var(--bg); color:var(--fg); font:15px/1.45 system-ui,sans-serif; margin:24px 16px; }}
table {{ border-collapse:collapse; }} td,th {{ padding:4px 12px; border-bottom:1px solid var(--line);
  text-align:right; font-variant-numeric:tabular-nums; }}
tr.pair th {{ text-align:left; background:var(--band); padding-top:10px; }}
pre {{ background:var(--band); padding:8px 12px; overflow-x:auto; }}
tr.pair span, p, td.note {{ color:var(--muted); }} td.note {{ text-align:left; }} a {{ color:var(--link); }}
</style></head><body>
<h1>Where the accepted alignment moved</h1>
<p>{("Each blink is centred on a moment of a survey (--survey: either side of each break and at a steady "
     "interval between), on a moment asked for with --at, or on an event REVIEW_PLAN.md decides a "
     "splice or recapture for, or ticks misaligned (--repairs), with the working model's offset, or on an "
     "accepted break anchor (--anchors), with the anchor's own offset: the break's edge on both transfers, "
     "so the frames on the anchor's side show whether it pairs the same pictures. A note says which side "
     "to judge.") if chosen else
    (f"Each blink is centred on the moment the working alignment differs most from the archive's within a "
     f"stretch of at least {min_frames:g} frame(s), clear of breaks and splices, and uses the working model's "
     f"offset.")} If the offset is right, the pairs match at nudge 0; <em>change</em> is how many frames
the archive model would put the DVD from there.</p>
<p>Where a blink is wrong, nudge it until the pairs match and press Save Offset (at nudge 0 too, to
confirm the working model there). Then install every saved offset -- the import moves each save it
handles out of the download folder into the blink's own folder:</p>
<pre>{html.escape(chr(10).join(rev.run_in_repo(
    f"capture/QualityChecks/Dropouts/blink_align.py --root {shlex.quote(root)} --install")[1:-1]))}</pre>
<table><tr><th>#</th><th>DV time</th><th>left time</th><th>working offset</th><th>archive offset</th>
<th>change (frames)</th><th></th></tr>
{chr(10).join(cells)}
</table></body></html>
"""
    path = os.path.join(out, "index.html")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(page)
    return path


class Save(NamedTuple):
    """One Save Offset download, matched to its pair."""
    path: str
    pair: Pair
    point: dict                  # as it goes into the working alignment
    dv_secs: float
    saved_at: str
    survey: str                  # the blink folder it was saved from
    superseded: tuple = ()       # earlier saves of the same moment, replaced by this one
    centre: float | None = None  # the offset the blink was made with; the nudge is measured from it
    placed: float | None = None  # the left-file time the blink was placed at (its point, for a point's check)


def blink_placed(survey: str) -> float | None:
    """The left-file time a blink was placed at, from its run's regions.tsv.
    A save lands on the centre pair blink_compare could show, which near
    either end of a file is not where the blink was placed: a check of a
    point at 0 s is centred a second in."""
    try:
        with open(os.path.join(os.path.dirname(survey), "regions.tsv"), encoding="utf-8") as fh:
            for row in csv.DictReader(fh, delimiter="\t"):
                if row.get("blink") == os.path.basename(survey):
                    return float(row["left_secs"])
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def sits_on(save: Save, secs: float) -> bool:
    """Whether a point at left-file time `secs` is the one the save sits on:
    within POINT_NEAR of where its blink was placed -- the moment it was
    made to judge -- or, for a save whose placement is not recorded, of the
    save itself. Only one of the two, so a blink decides one point."""
    at = save.placed if save.placed is not None else save.point["secs"]
    return abs(secs - at) < rev.POINT_NEAR


def blink_centre(survey: str) -> float | None:
    """The offset a blink was made with, from its run's regions.tsv. A save
    minus this is the nudge; the model at the save's moment is not a
    substitute, since a save beside a break sits on the ramp into it."""
    try:
        with open(os.path.join(os.path.dirname(survey), "regions.tsv"), encoding="utf-8") as fh:
            for row in csv.DictReader(fh, delimiter="\t"):
                if row.get("blink") == os.path.basename(survey):
                    return float(row["working_offset"])
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def blink_folder(root: str, path: str) -> str:
    """`path` resolved, when it is a blink's folder of this tree -- exactly
    blinks/<run>/<blink>, reached without a symlink -- else "".
    Saves are moved into it and its frames deleted, so a path that only
    reads as though it were inside (a "..", a link) must not pass."""
    if not path:
        return ""
    base = os.path.realpath(os.path.join(root, rev.BLINKS_DIR))
    real = os.path.realpath(path)
    rel = os.path.relpath(real, base)
    parts = rel.split(os.sep)
    if rel.startswith(os.pardir) or len(parts) != 2 or os.path.isabs(rel):
        return ""
    if os.path.islink(os.path.join(base, parts[0])) or os.path.islink(real):
        return ""
    return real


def blink_saves(root: str, files: list[str], pairs: list[Pair]) -> tuple[list[Save], list[str]]:
    """The Save Offset downloads that belong to this tree's blinks, the
    latest save for each moment; and a complaint for each that does not.

    A download names the blink it came from (survey_dir) and both files;
    the pair is the one whose working alignment names the same two files."""
    blinks = os.path.join(root, rev.BLINKS_DIR) + os.sep
    by_files = {(p.new.get("left_file"), p.new.get("right_file")): p for p in pairs}
    latest: dict[tuple[str, float], Save] = {}
    complaints = []
    for path in files:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
            if data.get("aligned_by") != "blink_compare.sh":
                continue                                    # another tool's download
            survey = blink_folder(root, str(data.get("survey_dir") or ""))
            if not survey:
                if str(data.get("survey_dir") or "").startswith(blinks):
                    complaints.append(f"{path}: its blink folder is not inside {blinks}")
                continue                                    # a blink of another tree, or none
            pair = by_files.get((data.get("left_file"), data.get("right_file")))
            if pair is None:
                complaints.append(f"{path}: no changed pair has these files")
                continue
            secs, offset = float(data["aligned_at_secs"]), float(data["offset"])
        except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
            complaints.append(f"{path}: {exc}")
            continue
        saved_at = str(data.get("aligned_at") or "")
        point = {"secs": round(secs, 6), "offset": round(offset, 6),
                 "extraction_revision": data.get("extraction_revision", "fixed-target-preroll-v2"),
                 "saved_at": saved_at,
                 "saved_by": f"blink_compare.sh, {os.path.basename(survey.rstrip(os.sep))}"}
        if data.get("measured_by"):
            point["measured_by"] = str(data["measured_by"])
        dv_secs = secs - offset if _sign(pair.new) > 0 else secs
        save = Save(path, pair, point, dv_secs, saved_at, survey.rstrip(os.sep),
                    centre=blink_centre(survey.rstrip(os.sep)), placed=blink_placed(survey.rstrip(os.sep)))
        keep_latest(latest, (pair.working, "folder", save.survey), save)
    # A blink folder is one blink, so its latest save is its answer, whatever
    # left-file time each save recorded; then, across folders, the latest
    # save of each moment.
    by_moment: dict[tuple, Save] = {}
    for save in latest.values():
        keep_latest(by_moment, (save.pair.working, round(save.point["secs"], 3)), save)
    return sorted(by_moment.values(), key=lambda s: (s.pair.name, s.dv_secs)), complaints


def keep_latest(latest: dict, key: tuple, save: Save) -> None:
    """Keep the later of two saves under `key`, the other (and whatever it
    had superseded) recorded as superseded by it."""
    old = latest.get(key)
    if old is None:
        latest[key] = save
    elif save.saved_at > old.saved_at:
        latest[key] = save._replace(superseded=old.superseded + (old.path,) + save.superseded)
    else:
        latest[key] = old._replace(superseded=old.superseded + (save.path,) + save.superseded)


def keep_receipt(save: Save) -> list[str]:
    """Move a handled save, and the earlier saves it replaced, out of the
    download folder into the blink folder it came from.

    The browser can only save into its download folder; left there, the
    evidence for an accepted point lives somewhere that gets cleaned out, and
    every later import reads it again. In the blink folder it sits beside the
    frames it was judged on."""
    os.makedirs(save.survey, exist_ok=True)
    kept = []
    for path, kind in [(save.path, "saved_offset")] + [(p, "superseded_offset") for p in save.superseded]:
        if not os.path.isfile(path):
            continue
        stem = f"{kind}_{''.join(c if c.isalnum() else '-' for c in save.saved_at) or 'undated'}"
        target, n = os.path.join(save.survey, stem + ".json"), 2
        while os.path.exists(target):
            with open(target, "rb") as a, open(path, "rb") as b:
                if a.read() == b.read():
                    break
            target, n = os.path.join(save.survey, f"{stem}-{n}.json"), n + 1
        if not os.path.exists(target):
            shutil.move(path, target)
        elif not os.path.samefile(path, target):
            os.remove(path)                   # the same save, already kept
        kept.append(target)
    return kept


def overruled(save: Save, working: dict, archive_points: list[dict] = ()) -> list[dict]:
    """The point a nudged blink replaces: the one it sits on (sits_on) and
    disagrees with by half a frame or more -- the blink was
    made to check that point, and it is the only one a blink decides. A
    blink saved at nudge 0 replaces no point: one beside it that it
    disagrees with is contested (contradicted) and checked by a blink of its
    own. Its own earlier install is replaced (earlier_installs)."""
    if not nudged(save, working):
        return []
    half_frame = 0.5 / save.pair.fps
    return [p for p in working.get("offset_points") or []
            if sits_on(save, float(p.get("secs", -1e9)))
            and abs(float(p.get("offset", 1e9)) - save.point["offset"]) >= half_frame]


def contradicted(save: Save, working: dict, breaks: list[tuple[float, float]] = ()) -> list[dict]:
    """The points a nudged blink disagrees with nearby: within
    SUPERSEDE_WITHIN of it on the DV timeline, on the same side of every
    break -- the model's steps and the recording `breaks` the classifier
    found, which the model may not know of yet -- by half a frame or more -- other than the one it sits on. A blink
    does not replace them; each is decided by a blink of its own, which a
    walk inserts at once and --points or a survey makes later (point_spots
    includes a point measured or confirmed before it was contested).
    A step the model takes at a point no blink has settled does not shield
    that point when the step's other end is a point a blink has settled
    that agrees with this save: the save and that point are one scene, and
    the step is made by the unsettled point alone -- a wrong point would
    otherwise be out of reach of every blink beside it."""
    if not corrects(save, working):
        return []
    sign, half_frame = _sign(working), 0.5 / save.pair.fps
    model_steps = steps(working, sign)
    at_dv = []
    for q in working.get("offset_points") or []:
        try:
            at_dv.append((float(q["secs"]) - float(q["offset"]) if sign > 0 else float(q["secs"]), q))
        except (KeyError, TypeError, ValueError):
            continue

    def agrees_settled(t: float) -> bool:
        return any(abs(t_q - t) < 1e-6 and settled_at(q)
                   and abs(float(q["offset"]) - save.point["offset"]) < half_frame for t_q, q in at_dv)
    out = []
    for dv, p in at_dv:
        secs, offset = float(p["secs"]), float(p["offset"])
        lo, hi = min(dv, save.dv_secs), max(dv, save.dv_secs)
        if sits_on(save, secs) or hi - lo > SUPERSEDE_WITHIN:
            continue
        own = [] if settled_at(p) else [(a, b) for a, b in model_steps
                                        if (abs(a - dv) < 1e-6 and agrees_settled(b))
                                        or (abs(b - dv) < 1e-6 and agrees_settled(a))]
        # Only the model's own steps can be set aside: a recorded break is
        # the classifier's evidence of a scene change, whatever span it shares
        # with a step.
        if any(a < hi and b > lo for a, b in [s for s in model_steps if s not in own] + list(breaks)):
            continue                                  # across a break: the other scene
        if abs(offset - save.point["offset"]) >= half_frame:
            out.append(p)
    return out


def nudged(save: Save, working: dict) -> bool:
    """Whether the save was nudged: half a frame or more from the offset its
    blink was made with (nudges are whole frames). Without that record, from
    the working model at the save's moment."""
    centre = save.centre
    if save.point.get("measured_by"):
        # Measured to a field: it moves the model when it is a field or more
        # from the model there, whatever the blink was made with.
        centre = cls.offset_for_dv(working, _sign(working), save.dv_secs)
        return abs(save.point["offset"] - centre) >= 0.25 / save.pair.fps
    if centre is None:
        centre = cls.offset_for_dv(working, _sign(working), save.dv_secs)
    return abs(save.point["offset"] - centre) >= 0.5 / save.pair.fps


def own_installs(save: Save, working: dict) -> list[dict]:
    """The points this very save was installed as: the same blink
    (saved_by) saved at the same moment (saved_at)."""
    return [p for p in working.get("offset_points") or []
            if p.get("saved_by") == save.point.get("saved_by") and p.get("saved_at") == save.point.get("saved_at")]


def superseded_identities(save: Save) -> set[tuple[str, str]]:
    """(saved_by, saved_at) of each earlier save of the same moment this one
    supersedes (blink_saves keeps only the latest), as its install was
    recorded."""
    out = set()
    for path in save.superseded:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            continue
        folder = os.path.basename(str(data.get("survey_dir") or "").rstrip(os.sep))
        if folder:
            out.add((f"blink_compare.sh, {folder}", str(data.get("aligned_at") or "")))
    return out


def earlier_installs(save: Save, working: dict) -> list[dict]:
    """What this save, and each earlier save of the same moment it
    supersedes, was installed as before that it would not be installed as
    now, judged against the model without them: its reading where it
    corrects that model (corrects), a point on the model's line where it
    agrees with it. Installing it again replaces these -- as when an earlier
    installer stored on the model's line a reading that corrects it."""
    earlier = superseded_identities(save)
    own = own_installs(save, working) + [p for p in working.get("offset_points") or []
                                         if (p.get("saved_by"), p.get("saved_at")) in earlier]
    rest = dict(working, offset_points=[p for p in working.get("offset_points") or []
                                        if not any(p is o for o in own)])
    if corrects(save, rest):
        return [p for p in own if not rev.same_alignment_point(save.point, p)]
    model = cls.offset_for_dv(rest, _sign(rest), save.dv_secs)
    return [p for p in own if abs(float(p["offset"]) - model) >= 0.5 / save.pair.fps]


def corrects(save: Save, working: dict) -> bool:
    """Whether the save corrects the model: nudged from the offset its blink
    was made with (nudged), or a whole frame or more (ON_MODEL_WITHIN) from
    the model's offset at its moment. A save made at nudge 0 on a blink shown
    at another offset -- a proposal's own -- says that offset is right, and
    corrects the model as a nudged one does. One closer agrees with the
    model: a blink's time base and a nudge's rounding put a nudge-0 save up
    to about 0.7 frame from a model that is right."""
    if nudged(save, working):
        return True
    model = cls.offset_for_dv(working, _sign(working), save.dv_secs)
    return abs(save.point["offset"] - model) >= ON_MODEL_WITHIN / save.pair.fps


def confirmed(save: Save, working: dict) -> list[dict]:
    """The points a blink confirms rather than adds to: those within
    POINT_NEAR of it that agree with it within half a frame. A nudge-0 save at an
    existing point lands there, and is a check of that point, not a second
    point beside it. A confirmed point is checked frame by frame, so it takes
    the blink's provenance (extraction_revision), which dv_annotate and
    chapter seeding keep; its own offset stays as it was measured."""
    # A save measured to a field confirms only within a quarter frame: past
    # that it is a correction (nudged).
    tolerance = (0.25 if save.point.get("measured_by") else 0.5) / save.pair.fps
    return [p for p in working.get("offset_points") or []
            if sits_on(save, float(p.get("secs", -1e9)))
            and abs(float(p.get("offset", 1e9)) - save.point["offset"]) < tolerance]


def fresh_confirmation(save: Save, point: dict, by: str) -> bool:
    """An open contest needs a save made after it, even when the check's
    generated name was used before. Replaying an older receipt cannot
    settle it. Otherwise an already recorded confirmation stays unchanged."""
    if point.get("contested_at") and not settled_at(point):
        try:
            saved = datetime.fromisoformat(save.saved_at.replace("Z", "+00:00"))
            contested = datetime.fromisoformat(str(point["contested_at"]).replace("Z", "+00:00"))
            return saved > contested
        except (TypeError, ValueError):
            return False
    return point.get("blink_confirmed_by") != by


def report_receipt(save: Save) -> None:
    record_on_plan(save)
    for target in keep_receipt(save):
        print(f"  Kept:  {target}")
    freed = drop_frames(save.survey)
    if freed:
        print(f"  Freed: {freed / 2 ** 20:.0f} MB of frames; the save and regions.tsv remain")


def drop_frames(folder: str) -> int:
    """Delete an imported blink's frames and page -- several megabytes that
    a blink made again reproduces -- keeping its saves. The saves and the
    run's regions.tsv are the record, and what a later survey counts as
    covered. `folder` must be a blink folder (blink_folder); a frames folder
    that is a link is left alone rather than followed. Returns the bytes
    freed."""
    freed = 0
    for sub in ("frames_left", "frames_right"):
        path = os.path.join(folder, sub)
        if os.path.isdir(path) and not os.path.islink(path):
            freed += sum(os.path.getsize(os.path.join(path, f)) for f in os.listdir(path))
            shutil.rmtree(path)
    page = os.path.join(folder, "index.html")
    if os.path.isfile(page) and not os.path.islink(page):
        freed += os.path.getsize(page)
        os.remove(page)
    return freed


def clean_imported(root: str) -> tuple[int, int]:
    """Drop the frames of every blink whose save has been imported; blinks
    with a save still waiting, or none, are left for --install or a walk to
    carry on. Returns (blinks cleaned, bytes freed)."""
    cleaned = freed = 0
    base = os.path.join(root, rev.BLINKS_DIR)
    for found in sorted(glob.glob(os.path.join(glob.escape(base), "*", "*", ""))):
        folder = blink_folder(root, found.rstrip(os.sep))
        if not folder:
            continue                                  # reached through a link: not ours to delete from
        if glob.glob(os.path.join(glob.escape(folder), "saved_offset_*.json")) and \
                not glob.glob(os.path.join(glob.escape(folder), "pending_offset_*.json")):
            n = drop_frames(folder)
            if n:
                cleaned, freed = cleaned + 1, freed + n
    return cleaned, freed


def blink_item(survey: str) -> str:
    """The REVIEW_PLAN.md item a blink was made for (a --repairs blink), or ""."""
    try:
        with open(os.path.join(os.path.dirname(survey), "regions.tsv"), encoding="utf-8") as fh:
            for row in csv.DictReader(fh, delimiter="\t"):
                if row.get("blink") == os.path.basename(survey):
                    return row.get("item") or ""
    except OSError:
        pass
    return ""


def record_on_plan(save: Save) -> None:
    """Say on the plan item a --repairs blink was made for what the blink
    showed: at nudge 0 that the DVD frame is the right one, which clears a
    misaligned mark; nudged, that it was not -- the item is ticked
    misaligned, and the corrected alignment makes its tape due a rebuild,
    after which its verdict may change."""
    key = blink_item(save.survey)
    if not key or save.centre is None:
        return
    root = os.path.dirname(os.path.dirname(os.path.dirname(save.survey)))
    plan = os.path.join(root, "REVIEW_PLAN.md")
    dec = rev.plan_decisions(plan).get(key) or rev.Decision((), "")
    frames = (save.point["offset"] - save.centre) * save.pair.fps
    day = (save.saved_at or datetime.now(timezone.utc).isoformat())[:10]
    if abs(frames) < 0.5:
        # A confirmed frame settles the alignment, including a misaligned
        # mark an earlier, nudged blink of this moment set before the
        # alignment was corrected.
        text = f"blink {day}: the DVD frame is the right one."
        marks = tuple(m for m in dec.marks if m != "misaligned")
    else:
        text = (f"blink {day}: the DVD frame was {frames:+.0f} frame(s) off; the alignment is corrected, "
                f"rebuild the tape and look again.")
        marks = dec.marks + (() if "misaligned" in dec.marks else ("misaligned",))
    if text in dec.note:
        return
    updated = rev.Decision(marks, rev.add_to_note(dec.note, text))
    if rev.set_decision(plan, key, updated):
        rev.set_decision(os.path.join(root, "RECAPTURE_PLAN.md"), key, updated)
        rev.confirm_decision(root, key, updated)
        rev.amend_decision(root, key, updated)
        print(f"  Plan:  {key}: {text}")


def record_sizes(working: dict, save: Save) -> None:
    """The sizes of the two files the blink was made on, when neither has
    changed since it was saved: how a player knows the alignment, copied
    beside the media, still describes them (lib/alignment_sidecar.py)."""
    sizes = sidecar.sizes_since(working, sidecar.moment(save.saved_at))
    if isinstance(sizes, dict):
        working.update(sizes)


def import_saves(root: str, files: list[str], pairs: list[Pair]) -> int:
    """Install each saved blink offset into its pair's working alignment,
    or record it on the point it confirms."""
    saves, complaints = blink_saves(root, files, pairs)
    for complaint in complaints:
        print(f"[ERROR] {complaint}", file=sys.stderr)
    if not saves:
        print("No saves waiting to import: no walk save not yet installed, and no Save Offset download "
              "from this tree's blinks.")
        return 1 if complaints else 0
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    changed, failures = set(), len(complaints)
    for save in saves:
        if not os.path.exists(save.pair.working):
            rev._atomic_copy(save.pair.archive, save.pair.working)     # its first accepted point
        with open(save.pair.working, encoding="utf-8") as fh:
            working = json.load(fh)
        points = working.setdefault("offset_points", [])
        by = f"blink_compare by eye, {save.point['saved_by'].split(', ', 1)[-1]}"
        print(f"\n{save.pair.tape}: blink at DV {hms(save.dv_secs)}  offset {save.point['offset']:+.3f} s "
              f"({os.path.basename(save.path)})")
        earlier = earlier_installs(save, working)
        previous = own_installs(save, working) + [
            p for p in points
            if rev.same_alignment_point(save.point, p) and p.get("saved_by") == save.point["saved_by"]]
        if not earlier and previous and not any(
                p.get("contested_at") and not settled_at(p) and fresh_confirmation(save, p, by)
                for p in previous):
            print("  Already installed.")
            report_receipt(save)
            continue
        if earlier:
            # Installed again: what this save was installed as before goes,
            # recorded as declined, and the save is judged against the
            # model without it.
            working["offset_points"] = points = [p for p in points if not any(p is e for e in earlier)]
            rev._write_alignment(save.pair.working, working)
            rev.record_decline(save.pair.working, earlier,
                               by=f"installed again from its save, blink_align {__version__}")
            changed.add(save.pair.tape)
            for p in earlier:
                print(f"  Replaces how it was installed before: {float(p['secs']):.3f} s / "
                      f"{float(p['offset']):+.3f} s, recorded as declined.")
        agree = confirmed(save, working)
        if agree:
            fresh = [p for p in agree if fresh_confirmation(save, p, by)]
            if not fresh:
                print("  Confirmation already recorded.")
                report_receipt(save)
                continue
            for p in fresh:
                p["blink_confirmed_at"] = stamp
                p["blink_confirmed_by"] = by
                p["blink_confirmed_offset"] = save.point["offset"]
                p.setdefault("extraction_revision", save.point["extraction_revision"])
            record_sizes(working, save)
            rev._write_alignment(save.pair.working, working)
            print(f"  Confirms the point at {float(agree[0]['secs']):.3f} s / {float(agree[0]['offset']):+.3f} s "
                  f"within a frame; recorded on it.")
            report_receipt(save)
            continue
        archive_points = rev._points_of(save.pair.archive)
        gone = overruled(save, working, archive_points)
        # A save within half a frame of the model confirms it there. It is
        # stored on the model's line, which leaves the model -- and every
        # verdict -- exactly as it was; the blink's own reading is kept beside
        # it. A save anywhere else moves the model and needs a rebuild,
        # whether it was nudged or saved at nudge 0 on a blink shown at
        # another offset (corrects).
        sign = _sign(working)
        model = cls.offset_for_dv(working, sign, save.dv_secs)
        moves = corrects(save, working)
        disputed = contradicted(save, working, recorded_breaks(root, save.pair.tape, save.pair.fps))
        installed = dict(save.point)
        if not moves:
            installed.update(offset=model, secs=save.dv_secs + model if sign > 0 else save.dv_secs,
                             blink_confirmed_at=stamp, blink_confirmed_by=by,
                             blink_confirmed_offset=save.point["offset"],
                             blink_confirmed_secs=save.point["secs"])
        installed["reviewed_at"] = stamp
        installed["reviewed_by"] = f"blink_compare by eye, installed by blink_align {__version__}"
        working["offset_points"] = sorted([p for p in points if not any(p is g for g in gone)] + [installed],
                                          key=lambda p: float(p.get("secs", 0)))
        for p in disputed:
            # A point already measured or confirmed by a blink is checked
            # again; any other is on the list of points to check anyway.
            if str(p.get("saved_by", "")).startswith("blink_compare.sh") or p.get("blink_confirmed_at"):
                p["contested_at"] = stamp
                p["contested_by"] = f"the blink at DV {hms(save.dv_secs)} ({os.path.basename(save.survey)})"
        record_sizes(working, save)
        rev._write_alignment(save.pair.working, working)
        beyond = [(p, where) for p in disputed
                  for where in [out_of_reach(save.pair, float(p["secs"]) - float(p["offset"]) if sign > 0
                                             else float(p["secs"]))] if where]
        if len(disputed) > len(beyond):
            print(f"  {len(disputed) - len(beyond)} point(s) nearby disagree with it; each is decided by a blink "
                  f"of its own (--points, or a survey, blinks them)")
        for p, where in beyond:
            print(f"  The point at {float(p['secs']):.3f} s / {float(p['offset']):+.3f} s nearby disagrees with it "
                  f"and lies {where}: no blink can check it; remove it in {save.pair.working}")
        if gone:
            rev.record_decline(save.pair.working, gone,
                               by=f"replaced by its check, the blink at DV {hms(save.dv_secs)}, "
                                  f"blink_align {__version__}")
        print("  Installed" + (f"; the point it checked is replaced and recorded as declined" if gone else "")
              + ("" if moves or gone else "; it agrees with the model, which it leaves unchanged")
              + ".")
        report_receipt(save)
        if moves or gone:
            changed.add(save.pair.tape)
    rev.print_rebuild_hint(changed)
    return 1 if failures else 0


ROUTINE_SAVE = ("agrees with the model, which it leaves unchanged", "  Confirms the point",
                "Confirmation already recorded", "  Already installed.")


def notable_saves(text: str) -> list[str]:
    """The saves in an import's report (import_saves' output) worth a look:
    each that changed the alignment, or met a disagreement or an error --
    not one that agreed with the model or confirmed a point -- as its lines
    less where its files went (Kept, Freed). The rest of the report (the
    rebuild hint among it) is left to import.log and the walk's end."""
    out = []
    for block in text.split("\n\n"):
        lines = [line for line in block.strip("\n").splitlines()
                 if line.strip() and not line.startswith(("  Kept:", "  Freed:"))]
        if not lines or ": blink at DV " not in lines[0]:
            continue
        if any(r in block for r in ROUTINE_SAVE) and "[ERROR]" not in block and "disagree" not in block:
            continue
        out.append("\n".join(lines))
    return out


REGIONS_HEADER = ("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
                  "change_frames\tstretch_start\tstretch_end\tblink\titem\tframes\tnote\n")


def regions_row(pair: Pair, number: int, region: Region, status: str, item: str) -> str:
    return "\t".join(str(x) for x in (
        pair.tape, pair.name, number, f"{region.dv_secs:.3f}", f"{region.left_secs:.3f}",
        f"{region.new_offset:.6f}", f"{region.old_offset:.6f}", f"{region.change_frames:.2f}",
        f"{region.start:.3f}", f"{region.end:.3f}", status, item, region.frames,
        " ".join(region.note.split()))) + "\n"


marked_moments = rev.marked_moments


def blinked_moments(root: str, exclude: str = "", downloads: str = "") -> dict[str, list[float]]:
    """The DV moments of each tape already blinked and saved -- a save
    waiting for --install or one imported -- in any walk or run under
    blinks/ except `exclude` (the walk being carried on), and the
    Save Offset downloads in `downloads` still waiting for --install. A save
    set aside by hand (rejected_offset_*) does not count."""
    out: dict[str, list[float]] = {}
    waiting: set[str] = set()
    for path in glob.glob(os.path.join(glob.escape(downloads), "alignment*.json")) if downloads else []:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            continue
        folder = blink_folder(root, str(data.get("survey_dir") or "")) \
            if isinstance(data, dict) and data.get("aligned_by") == "blink_compare.sh" else ""
        if folder:
            waiting.add(folder)
    base = os.path.join(root, rev.BLINKS_DIR)
    skip = os.path.realpath(exclude) if exclude else ""
    for tsv in glob.glob(os.path.join(glob.escape(base), "*", "regions.tsv")):
        run = os.path.dirname(tsv)
        if skip and os.path.realpath(run) == skip:
            continue
        try:
            with open(tsv, encoding="utf-8") as fh:
                rows = list(csv.DictReader(fh, delimiter="\t"))
        except OSError:
            continue
        for row in rows:
            folder = os.path.join(run, row.get("blink") or "")
            if not row.get("blink") or not os.path.isdir(folder):
                continue
            if glob.glob(os.path.join(glob.escape(folder), "pending_offset_*.json")) or \
                    glob.glob(os.path.join(glob.escape(folder), "saved_offset_*.json")) or \
                    os.path.isfile(os.path.join(folder, "blank.json")) or \
                    os.path.realpath(folder) in waiting:
                try:
                    out.setdefault(row["tape"], []).append(float(row["dv_secs"]))
                except (KeyError, ValueError):
                    pass
    return out


def drop_blinked(plan: list, done: dict[str, list[float]], within: float = 1.0) -> tuple[list, int]:
    """The plan less the blinks at moments already blinked and saved -- the
    same tape, within `within` seconds, and no step of either model between
    them: the two anchors of a break can be a fraction of a second apart
    and are different scenes at different offsets. A save of the blink's
    own frame (within half a frame) is of the same moment, inside a step
    too. How many were dropped comes second. Each kept blink keeps its
    name, so a walk carried on finds its own folders."""
    def crosses(pair: Pair, t: float, d: float) -> bool:
        if abs(t - d) < 0.5 / pair.fps:
            return False
        lo, hi = min(t, d), max(t, d)
        return any(a < hi and b > lo for a, b in steps(pair.new, _sign(pair.new)) + steps(pair.old, _sign(pair.old)))
    kept = [entry for entry in plan
            if not any(abs(entry[2].dv_secs - t) <= within and not crosses(entry[0], entry[2].dv_secs, t)
                       for t in done.get(entry[0].tape, ()))]
    return kept, len(plan) - len(kept)


OWN_RULE = ("_proposal_", "_misaligned_", "_contested_")   # in a blink's name: settled by its own rule,
                                                             # not by drop_blinked


def drop_measured(plan: list, done: dict[str, list[float]]) -> tuple[list, int]:
    """The final filter of every mode's plan, in its order: the blinks at
    moments already measured left out (drop_blinked) -- but a proposal, a
    misaligned finding or a contested point, settled by its own rule
    (proposal_spots, misaligned_spots, point_spots), which the plan's counts
    use too. How many were left out comes second."""
    position = {e[3]: k for k, e in enumerate(plan)}
    own = [e for e in plan if any(k in e[3] for k in OWN_RULE)]
    kept, dropped = drop_blinked([e for e in plan if not any(k in e[3] for k in OWN_RULE)], done)
    return sorted(kept + own, key=lambda e: position[e[3]]), dropped


def survey_name(pair: Pair, kind: str, number: int, region: Region) -> str:
    """A survey blink's name: its tape, kind, number and DV moment."""
    return f"{pair.tape}_{kind}_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"


def pending_saves(root: str) -> list[str]:
    """Saves a walk recorded in its blinks' folders, not yet imported."""
    return sorted(glob.glob(os.path.join(glob.escape(os.path.join(root, rev.BLINKS_DIR)), "*", "*",
                                         "pending_offset_*.json")))


class Walk:
    """A walk through a list of blinks in the browser: each blink is made a
    few ahead of the one being looked at, served with a bar naming where it
    is, and its Save Offset recorded in its own folder before the next blink
    is shown. `--install` then installs the saves as it does downloads."""
    AHEAD = 3

    def __init__(self, out: str, plan: list, frames: int, items: dict[str, str], root: str = "",
                 readings: dict[str, list[tuple[float, float]]] | None = None,
                 breaks: dict[str, list[tuple[float, float]]] | None = None,
                 stills: dict[str, list[float]] | None = None):
        self.out, self.plan, self.frames, self.items, self.root = out, plan, frames, items, root
        # Blink-verified (DV seconds, offset) per tape, this walk's saves added
        # as they come, and the recording breaks: a save that jumps from its
        # neighbour with no break between is bisected there and then.
        self.readings = {t: sorted(v) for t, v in (readings or {}).items()}
        self.breaks = breaks or {}
        # Moments found too still to judge: a blink is not made there again.
        self.stills = {t: list(v) for t, v in (stills or {}).items()}
        self.inserted: set[str] = set()
        # Per blink: the reading its last save added, and the checks and
        # bisections that save put into the walk -- withdrawn when the blink
        # is saved again, since they answered a reading that no longer stands.
        self.reading_of: dict[str, tuple[str, tuple[float, float]]] = {}
        self.spawned: dict[str, list[str]] = {}
        # Per blink: the offset of a save refused as a lone disagreement;
        # the same offset saved again is kept (Walk.lone_disagreement).
        self.refused: dict[str, float] = {}
        self.last_tape = ""                   # the tape of the blink last shown
        self.notice: tuple[int, str] = (-1, "")   # what the import of the tape just left did, for the next page
        self.finished = threading.Event()     # set once the walk has gone past its last blink
        self.stopping = threading.Event()     # set by stop(): work() makes no further blink
        self.importing = threading.Lock()
        self.cond = threading.Condition()
        # By blink name: the walk inserts checks as it goes, which moves the
        # blinks after them along the list.
        self.ready: set[str] = set()
        self.failed: dict[str, str] = {}
        for _, _, _, name in plan:
            if os.path.isfile(os.path.join(out, name, "index.html")):
                self.ready.add(name)                  # made by an earlier session of this walk
        # Work starts where the reviewer will: blinks already saved (and
        # perhaps cleaned since) are made again only when gone back to.
        self.current = self.first_open()

    def saved(self, i: int) -> bool:
        folder = os.path.join(self.out, self.plan[i][3])
        return bool(glob.glob(os.path.join(glob.escape(folder), "pending_offset_*.json"))
                    or glob.glob(os.path.join(glob.escape(folder), "saved_offset_*.json")))

    def blank(self, i: int) -> bool:
        return os.path.isfile(os.path.join(self.out, self.plan[i][3], "blank.json"))

    def still(self, i: int) -> bool:
        return os.path.isfile(os.path.join(self.out, self.plan[i][3], "still.json"))

    def done(self, i: int) -> bool:
        """Saved, found to have no picture to judge, or moved on from as too
        still (its replacement is a blink of its own)."""
        return self.saved(i) or self.blank(i) or self.still(i)

    def first_open(self) -> int:
        return next((i for i in range(len(self.plan)) if not self.done(i)), len(self.plan))

    def stop(self) -> None:
        """End work() before it starts another blink; one being made is
        finished first, so a caller that joins the worker waits for it."""
        with self.cond:
            self.stopping.set()
            self.cond.notify_all()

    def work(self) -> None:
        """Make the blinks, never more than AHEAD past the one being looked
        at, until stop()."""
        while not self.stopping.is_set():
            with self.cond:
                todo = None
                while todo is None and not self.stopping.is_set():
                    todo = next((i for i in range(self.current, min(len(self.plan), self.current + self.AHEAD + 1))
                                 if self.plan[i][3] not in self.ready and self.plan[i][3] not in self.failed
                                 and not self.blank(i) and not self.still(i) and (i == self.current or not self.done(i))), None)
                    if todo is not None:
                        entry = self.plan[todo]
                    if todo is None:
                        self.cond.wait(1.0)
                if todo is None:
                    return
            try:
                entry = self.away_from_still(entry)
            except Exception as exc:                  # made where it was planned
                print(f"  could not look for movement near {entry[3]}: {exc}", flush=True)
            pair, number, region, name = entry
            r = blink(pair, region, os.path.join(self.out, name), strip_frames(region, self.frames))
            try:
                if r.returncode == 0 and strip_blank(os.path.join(self.out, name)):
                    name, r = self.unblank(entry)
            except Exception as exc:                  # the blink stays offered as it was made
                print(f"  could not check {name} for picture: {exc}", flush=True)
            if r is not None and r.returncode == 0:
                self.field(name, pair, entry[2] if entry[3] == name else self.region_of(name))
            with self.cond:
                if r is None:
                    pass                              # marked blank: nothing to judge, skipped
                elif r.returncode == 0:
                    self.ready.add(name)
                else:
                    self.failed[name] = ((r.stderr or r.stdout).strip().splitlines() or ["no output"])[-1]
                self.cond.notify_all()

    def region_of(self, name: str) -> Region | None:
        with self.cond:
            return next((e[2] for e in self.plan if e[3] == name), None)

    def field(self, name: str, pair: Pair, region: Region | None) -> dict | None:
        """The blink's field match (field_match), measured once and kept in
        its folder as field.json; None when it could not be measured."""
        path = os.path.join(self.out, name, "field.json")
        try:
            with open(path, encoding="utf-8") as fh:
                return json.load(fh)
        except (OSError, ValueError):
            pass
        if region is None or not os.path.isdir(os.path.dirname(path)):
            return None
        try:
            m = field_match(pair, region)
        except Exception as exc:                      # the blink is still offered, without it
            print(f"  could not match {name} by fields: {exc}", flush=True)
            return None
        data = m._asdict() if m else {"offset": None}
        try:
            _write_new_json(path, data)
        except OSError:
            pass                                      # the folder went (cleaned, or remade elsewhere)
        return data

    def replace(self, old: str, entry: tuple) -> tuple:
        """Put `entry` in the plan where the blink named `old` was, and into
        regions.tsv, with the plan item `old` was made for -- a blink moved
        still answers its finding."""
        pair, number, region, name = entry
        with self.cond:
            at = next((k for k, e in enumerate(self.plan) if e[3] == old), None)
            if at is not None:
                self.plan[at] = entry
            self.ready.discard(old)
            item = self.items.get(old, "")
            if item:
                self.items[name] = item
            with open(os.path.join(self.out, "regions.tsv"), "a", encoding="utf-8") as tsv:
                tsv.write(regions_row(pair, number, region, name, item))
            self.cond.notify_all()
        return entry

    def elsewhere(self, entry: tuple, why: str) -> tuple | None:
        """The blink remade (not yet made) at the moment of its range where
        the picture moves most, away from the moments found too still; None
        when it may not move (a point's check) or nowhere else moves."""
        pair, number, region, name = entry
        if region.end - region.start < 1.0:
            return None
        t = moving_moment(pair, region.start, region.end, region.dv_secs, self.frames,
                          self.stills.get(pair.tape, []))
        if abs(t - region.dv_secs) < STILL_NEAR:
            return None
        there = moved(pair, region, t, why)
        return pair, number, there, f"{pair.tape}_moved_{len(self.plan) + 1:03d}_{hms(t).replace(':', '-')}"

    def away_from_still(self, entry: tuple) -> tuple:
        """A blink planned at a moment found too still to judge (in this walk
        or an earlier one) moves before it is made."""
        pair, number, region, name = entry
        if not any(abs(region.dv_secs - a) < STILL_NEAR for a in self.stills.get(pair.tape, [])):
            return entry
        there = self.elsewhere(entry, "too still there")
        return self.replace(name, there) if there else entry

    def move(self, i: int) -> str:
        """The reviewer can't tell at blink i -- too little movement: the
        moment is marked too still (still.json) and the blink moves to where
        the picture moves most within its range. The address to show next."""
        with self.cond:
            entry = self.plan[i]
        pair, number, region, name = entry
        there = self.elsewhere(entry, "too still there")
        if there is None:
            self.notice = (i, "ERROR: this blink cannot move (a point's check), or nothing else in its "
                              "range moves: skip it")
            return f"/b/{i}/"
        folder = os.path.join(self.out, name)
        if os.path.isdir(folder):
            drop_frames(folder)
            _write_new_json(os.path.join(folder, "still.json"),
                            {"dv_secs": region.dv_secs, "note": region.note, "reason": "too little movement to judge"})
        with self.cond:
            self.stills.setdefault(pair.tape, []).append(region.dv_secs)
        self.replace(name, there)
        print(f"  too still at DV {hms(region.dv_secs)} on {pair.tape}: moved to DV {hms(there[2].dv_secs)}",
              flush=True)
        self.notice = (i, f"moved from DV {hms(region.dv_secs)}")
        return f"/b/{i}/"

    def unblank(self, entry: tuple):
        """A blink that came out blank: remade at the nearest moment with
        picture within its range, or marked blank (blank.json) and skipped
        -- a walk never offers a blink there is nothing to judge in.
        (the name now in the plan, the blink's result or None)."""
        pair, number, region, name = entry
        folder = os.path.join(self.out, name)
        t = picture_moment(pair, region, self.frames)
        if t is not None:
            there = moved(pair, region, t)
            new_name = f"{pair.tape}_moved_{len(self.plan) + 1:03d}_{hms(t).replace(':', '-')}"
            r = blink(pair, there, os.path.join(self.out, new_name), strip_frames(there, self.frames))
            if r.returncode == 0 and not strip_blank(os.path.join(self.out, new_name)):
                with self.cond:
                    at = next((k for k, e in enumerate(self.plan) if e[3] == name), None)
                    if at is not None:
                        self.plan[at] = (pair, number, there, new_name)
                    item = self.items.get(name, "")
                    if item:
                        self.items[new_name] = item
                    with open(os.path.join(self.out, "regions.tsv"), "a", encoding="utf-8") as tsv:
                        tsv.write(regions_row(pair, number, there, new_name, item))
                shutil.rmtree(folder, ignore_errors=True)
                print(f"  blank at DV {hms(region.dv_secs)} on {pair.tape}: moved to DV {hms(t)}", flush=True)
                return new_name, r
            shutil.rmtree(os.path.join(self.out, new_name), ignore_errors=True)
        drop_frames(folder)
        with self.cond:
            self.breaks.setdefault(pair.tape, []).append((region.dv_secs, region.dv_secs))
        _write_new_json(os.path.join(folder, "blank.json"),
                        {"dv_secs": region.dv_secs, "note": region.note,
                         "reason": "no picture to judge here" + ("" if region.end > region.start
                                                                 else "; a point's check cannot move")})
        print(f"  blank at DV {hms(region.dv_secs)} on {pair.tape}, nothing with picture in reach: skipped "
              f"({region.note})", flush=True)
        return name, None

    def bar(self, i: int) -> str:
        pair, number, region, name = self.plan[i]
        done = sum(1 for k in range(len(self.plan)) if self.saved(k))
        prev = f'<a href="/b/{i - 1}/">&larr; previous</a>' if i > 0 else ""
        return (f'<div id="walkbar" style="position:fixed;bottom:0;left:0;right:0;z-index:1000;display:flex;'
                f'gap:18px;align-items:center;height:34px;padding:0 14px;box-sizing:border-box;'
                f'background:#12324a;color:#e8f4ff;font:14px system-ui">'
                + (f'<span style="background:{"#7a1f1f" if "ERROR" in self.notice[1] else "#1f5a32"};'
                   f'padding:2px 8px;border-radius:3px">{html.escape(self.notice[1])}</span>'
                   if self.notice[0] == i else "") +
                f'<b>{i + 1} / {len(self.plan)}</b><span>{html.escape(pair.tape)}</span>'
                f'<span>DV {hms(region.dv_secs)}</span><span style="opacity:.8">{html.escape(region.note)}</span>'
                + self.field_note(i) +
                f'<span style="margin-left:auto">{"saved &#10003;" if self.saved(i) else ""} {done} saved</span>'
                + (f'<a href="/move/{i}">can&rsquo;t tell: move</a>' if region.end - region.start >= 1.0 else "")
                + f'{prev}<a href="/b/{i + 1}/" style="color:#9fd4ff" title="next blink, nothing saved" '
                  f'onclick="return typeof nudge === \'undefined\' || nudge === 0 || confirm(\'Skip without '
                  f'saving? The nudge of \' + nudge + \' is not kept -- Save Offset keeps it.\')">'
                  f'skip, don&rsquo;t save &rarr;</a></div>'
                f'<style>#walkbar a{{color:#9fd4ff}} body{{padding-bottom:50px !important}}</style>'
                f'<script>window.BLINK_POST = "/save/{i}";</script>')

    def field_note(self, i: int) -> str:
        """The bar's `between two nudges` button, for a reviewer who finds the
        best pairing lies between two nudges: it saves the nudge they chose,
        which the walk replaces with the field match beside it (save)."""
        pair, number, region, name = self.plan[i]
        if name not in self.ready:
            return ""
        return ('<button style="font:inherit" title="When no nudge lines up: the fields are matched within '
                f'{BETWEEN_REACH} frames of this nudge and the offset between the two frames around the match '
                'is saved" '
                'onclick="window.BLINK_BETWEEN=true;document.getElementById(\'btn-save-offset\').click()">'
                'between two nudges</button>')

    def import_tape(self, tape: str) -> str:
        """Install this walk's saves of a tape, as soon as the walk moves off
        it, so a problem with them shows while the tape is fresh. The
        import's output goes whole to import.log; the terminal gets the
        one-line summary returned for the bar, and under it each save that
        needs a look (notable_saves)."""
        if not self.root:
            return ""
        with self.cond:
            folders = {os.path.realpath(os.path.join(self.out, e[3])) for e in self.plan if e[0].tape == tape}
        files = [f for f in pending_saves(self.root) if os.path.realpath(os.path.dirname(f)) in folders]
        if not files:
            return ""
        with self.importing:
            captured = io.StringIO()
            with contextlib.redirect_stdout(captured), contextlib.redirect_stderr(captured):
                try:
                    status = import_saves(self.root, files, every_pair(self.root))
                except Exception as exc:          # reported on the page, never lost in a thread
                    print(f"[ERROR] the import stopped: {exc}")
                    status = 1
            text = captured.getvalue()
            with open(os.path.join(self.out, "import.log"), "a", encoding="utf-8") as log:
                log.write(f"== {datetime.now().isoformat(timespec='seconds')} import of {tape}\n{text}\n")
        installed = text.count("  Installed")
        agreed = text.count("agrees with the model, which it leaves unchanged")
        confirmed = text.count("  Confirms") + text.count("Confirmation already recorded")
        disputed = sum(1 for line in text.splitlines() if "nearby disagree" in line)
        errors = text.count("[ERROR]")
        summary = (f"{tape}: imported {len(files)} save(s) -- {agreed} agree with the model, "
                   f"{installed - agreed} correct it, {confirmed} confirmed"
                   + (f", {disputed} with nearby points to check" if disputed else "")
                   + (f", {errors} ERROR(S): see import.log" if errors or status else ""))
        print("\n".join([summary] + ["  " + line for save in notable_saves(text) for line in save.splitlines()]),
              flush=True)
        return summary

    def page(self, i: int) -> tuple[int, bytes, str]:
        # Moving onto another tape (or past the last) installs the saves of
        # the tape just left.
        tape = self.plan[i][0].tape if i < len(self.plan) else ""
        if self.last_tape and tape != self.last_tape:
            summary = self.import_tape(self.last_tape)
            if summary:
                self.notice = (i, summary)
        self.last_tape = tape or self.last_tape
        if i >= len(self.plan):
            imported = f"<p>{html.escape(self.notice[1])}</p>" if self.notice[0] == i else ""
            text = (f"<h2>All {len(self.plan)} blinks done</h2><p>{sum(self.saved(k) for k in range(len(self.plan)))} "
                    f"saved; each tape's saves were installed as the walk left it.</p>{imported}"
                    "<p>The walk has ended: the terminal it was started from says what to do next.</p>")
            self.finished.set()
            return 200, f"<!doctype html><meta charset=utf-8><body style='font:15px system-ui;margin:2em'>{text}".encode(), "text/html"
        with self.cond:
            self.current = i
            self.cond.notify_all()
            ready, failed = self.plan[i][3] in self.ready, self.failed.get(self.plan[i][3])
        if self.blank(i):
            body = (f"<!doctype html><meta charset=utf-8><body style='font:15px system-ui;margin:0'>{self.bar(i)}"
                    f"<p style='margin:2em'>No picture here to judge (a break, or tape never recorded on), and "
                    f"none within its reach: skipped. Use &ldquo;skip, don&rsquo;t save&rdquo; to go on.</p>")
            return 200, body.encode(), "text/html"
        if self.still(i):
            body = (f"<!doctype html><meta charset=utf-8><body style='font:15px system-ui;margin:0'>{self.bar(i)}"
                    f"<p style='margin:2em'>Too still to judge here: moved to a moment that moves. "
                    f"Use &ldquo;skip, don&rsquo;t save&rdquo; to go on.</p>")
            return 200, body.encode(), "text/html"
        if failed:
            body = (f"<!doctype html><meta charset=utf-8><body style='font:15px system-ui;margin:0'>{self.bar(i)}"
                    f"<p style='margin:2em'>This blink could not be made: {html.escape(failed)}</p>")
            return 200, body.encode(), "text/html"
        if not ready:
            body = (f"<!doctype html><meta charset=utf-8><meta http-equiv=refresh content=1>"
                    f"<body style='font:15px system-ui;margin:0'>{self.bar(i)}"
                    f"<p style='margin:2em'>Making this blink&hellip;</p>")
            return 200, body.encode(), "text/html"
        self.field(self.plan[i][3], self.plan[i][0], self.plan[i][2])   # a blink made before field matching
        with open(os.path.join(self.out, self.plan[i][3], "index.html"), encoding="utf-8") as fh:
            page = fh.read()
        at = page.find("<body")
        at = page.find(">", at) + 1 if at >= 0 else 0
        return 200, (page[:at] + self.bar(i) + page[at:]).encode(), "text/html; charset=utf-8"

    def save(self, i: int, data: dict) -> str:
        """Record a Save Offset in the blink's folder, and put a check of each
        nearby point it contradicts right after it; the next blink's address."""
        if data.get("aligned_by") != "blink_compare.sh":
            raise ValueError("not a blink_compare save")
        with self.cond:
            pair, number, region, name = self.plan[i]
        try:
            offset = float(data["offset"])
        except (KeyError, TypeError, ValueError):
            offset = None
        if data.get("between_nudges"):
            data.update(self.between(i, data, offset))    # the caller reports what was saved
            offset = float(data["offset"])
        if offset is not None and not data.get("measured_by") and abs(jump_frames(region)) >= 2 and abs(offset - region.new_offset) < 0.5 / pair.fps:
            raise ValueError("a bisection blink saved at nudge 0 records the halfway offset, which neither side "
                             "has: nudge to whichever side matches, or use \u201ccan\u2019t tell: move\u201d")
        lone = self.lone_disagreement(i, data)
        if lone and self.refused.get(name) != round(offset, 6):
            self.refused[name] = round(offset, 6)
            raise ValueError(lone + " Save this nudge again to keep it anyway.")
        folder = os.path.join(self.out, name)
        stamp = "".join(c if c.isalnum() else "-" for c in str(data.get("aligned_at") or "")) or "undated"
        self.withdraw(name)
        _write_new_json(os.path.join(folder, f"pending_offset_{stamp}.json"), data)
        self.spawned[name] = self.add_checks(i, data) + self.add_bisections(i, data)
        with self.cond:
            nxt = next((k for k in range(i + 1, len(self.plan)) if not self.done(k)), len(self.plan))
        return f"/b/{nxt}/"

    def lone_disagreement(self, i: int, data: dict) -> str:
        """Why a save is doubted, or "": it jumps from the verified readings
        on both sides of it, which agree with each other, with no recording
        break between them. The offset steps only at a break, never up and
        back down between two readings that agree, so the save is the one
        out of line -- most often a shot too still for the nudges to differ
        (a rail, a wall), where the page's opening offset looked as right as
        any. Bisecting towards it would only bring the same shot back."""
        with self.cond:
            pair, number, region, name = self.plan[i]
            own = self.reading_of.get(name, (None, None))[1]
            readings = [r for r in self.readings.get(pair.tape, []) if r != own]
        try:
            secs, offset = float(data["aligned_at_secs"]), float(data["offset"])
        except (KeyError, TypeError, ValueError):
            return ""
        dv = secs - offset if _sign(pair.new) > 0 else secs
        before = [r for r in readings if r[0] < dv]
        after = [r for r in readings if r[0] > dv]
        if not before or not after:
            return ""
        (t1, o1), (t2, o2) = before[-1], after[0]
        if any(a <= t2 and b >= t1 for a, b in self.breaks.get(pair.tape, [])):
            return ""

        def jumps(ta, oa, tb, ob):
            return abs(ob - oa) * pair.fps > 1.0 + DRIFT_PER_HOUR * abs(tb - ta) / 3600
        if not (jumps(t1, o1, dv, offset) and jumps(dv, offset, t2, o2)) or jumps(t1, o1, t2, o2):
            return ""
        return (f"This save is {(offset - o1) * pair.fps:+.1f} frames from the blink at DV {hms(t1)} and "
                f"{(offset - o2) * pair.fps:+.1f} from the one at DV {hms(t2)}, which agree with each other, "
                f"with no recording break between: the offset does not step up and back down. The shot may be "
                f"too still to tell the nudges apart -- look again, or use \u201ccan\u2019t tell: move\u201d.")

    def withdraw(self, name: str) -> list[str]:
        """Blink `name` is being saved again: the reading its earlier save
        added leaves the walk's readings, and the checks and bisections that
        save put in, not yet saved, leave the walk (their frames with them).
        Returns their names."""
        withdrawn = []
        with self.cond:
            old = self.reading_of.pop(name, None)
            if old:
                tape, reading = old
                if reading in self.readings.get(tape, []):
                    self.readings[tape].remove(reading)
            for child in self.spawned.pop(name, []):
                k = next((j for j, e in enumerate(self.plan) if e[3] == child), None)
                if k is None or self.saved(k):
                    continue
                del self.plan[k]
                self.inserted.discard(child)
                self.ready.discard(child)
                self.failed.pop(child, None)
                shutil.rmtree(os.path.join(self.out, child), ignore_errors=True)
                withdrawn.append(child)
            self.cond.notify_all()
        if withdrawn:
            print(f"  saved again: the {len(withdrawn)} blink(s) the earlier save put next are withdrawn", flush=True)
        return withdrawn

    def between(self, i: int, data: dict, offset: float | None) -> dict:
        """A save made with `between two nudges`: the field match of the
        blink replaces the nudge shown, when the fields match between two
        nudges (or on one) within BETWEEN_REACH frames of it -- which is for
        the fields to say, not the reviewer; otherwise it is refused."""
        pair, number, region, name = self.plan[i]
        m = self.field(name, pair, region) or {}
        if offset is None or m.get("offset") is None or not m.get("clear"):
            raise ValueError("the fields show no clear match here: save the closer nudge")
        if abs(float(m["offset"]) - offset) > BETWEEN_REACH / pair.fps:
            raise ValueError(f"the fields match at {m['offset']:+.4f} s, more than {BETWEEN_REACH} frames "
                             f"from this nudge: nudge towards it first")
        where = "between two nudges" if m.get("between") else "on a nudge"
        return dict(data, offset=float(m["offset"]), nudged_offset=offset,
                    measured_by=f"field match ({where}), blink_align")

    def insert(self, after: int, pair: Pair, number: int, region: Region, kind: str) -> str:
        """Put a blink into the walk after `after`, and into regions.tsv."""
        with self.cond:
            name = f"{pair.tape}_{kind}_{len(self.plan) + 1:03d}_{hms(region.dv_secs).replace(':', '-')}"
            at = after + 1
            while at < len(self.plan) and self.plan[at][3] in self.inserted:
                at += 1                               # after the ones already put there
            self.plan.insert(at, (pair, number, region, name))
            self.inserted.add(name)
            with open(os.path.join(self.out, "regions.tsv"), "a", encoding="utf-8") as tsv:
                tsv.write(regions_row(pair, number, region, name, ""))
            self.cond.notify_all()
        return name

    def add_bisections(self, i: int, data: dict) -> list[str]:
        """After a save, a blink halfway to each neighbouring verified reading
        of its tape that it jumps from with no recording break between --
        until the jump is bracketed within BISECT_DONE -- unless the walk
        already has a blink waiting in that interval."""
        with self.cond:
            pair, number, region, name = self.plan[i]
        try:
            secs, offset = float(data["aligned_at_secs"]), float(data["offset"])
        except (KeyError, TypeError, ValueError):
            return []
        dv = secs - offset if _sign(pair.new) > 0 else secs
        tape = pair.tape
        readings = sorted(self.readings.get(tape, []) + [(dv, offset)])
        self.readings[tape] = readings
        self.reading_of[name] = (tape, (dv, offset))
        k = readings.index((dv, offset))
        neighbours = [readings[j] for j in (k - 1, k + 1) if 0 <= j < len(readings)]
        added = []
        span = covered(pair)
        for t, o in neighbours:
            (t1, o1), (t2, o2) = sorted([(t, o), (dv, offset)])
            if not (holds(span, t1) and holds(span, t2)):
                continue                              # a reading where the DVD has no frame: no blink between
            if not unexplained_jumps([(t1, o1), (t2, o2)], pair.fps, self.breaks.get(tape, [])):
                continue
            with self.cond:
                waiting = any(e[0].tape == tape and t1 < e[2].dv_secs < t2 and not self.saved(j)
                              for j, e in enumerate(self.plan) if j != i)
            if waiting:
                continue
            added.append(self.insert(i, pair, number, bisect_region(pair, t1, o1, t2, o2, self.frames,
                                                                    self.stills.get(tape, [])), "bisect"))
        if added:
            print(f"  a jump with no break between: {len(added)} bisection blink(s) put next", flush=True)
        return added

    def add_checks(self, i: int, data: dict) -> list[str]:
        """Checks of the points a nudged save disagrees with nearby
        (contradicted), inserted after blink i, unless the walk already has a
        blink at the point. A blink decides only the point it checks, so the
        disagreement is settled here, by blinking the point, rather than by
        a question at import. Returns the checks' names."""
        with self.cond:
            pair, number, region, name = self.plan[i]
        try:
            secs, offset = float(data["aligned_at_secs"]), float(data["offset"])
        except (KeyError, TypeError, ValueError):
            return []
        sign = _sign(pair.new)
        dv = secs - offset if sign > 0 else secs
        point = {"secs": secs, "offset": offset, **({"measured_by": data["measured_by"]}
                                                     if data.get("measured_by") else {})}
        save = Save("", pair, point, dv, str(data.get("aligned_at") or ""),
                    os.path.join(self.out, name), (), region.new_offset, region.left_secs)
        added = []
        for p in contradicted(save, pair.new, self.breaks.get(pair.tape, [])):
            p_secs, p_offset = float(p["secs"]), float(p["offset"])
            p_dv = p_secs - p_offset if sign > 0 else p_secs
            where = out_of_reach(pair, p_dv)
            if where:
                # A check there would show the frames beside it, not the point.
                print(f"  the point at DV {hms(p_dv)} ({p_offset:+.3f} s) the save disagrees with lies {where}: "
                      f"no blink can check it; remove it in {pair.working}", flush=True)
                continue
            with self.cond:
                # A blink of the point still to come decides it; one already
                # passed or saved does not -- this save contests it.
                if any(e[0].tape == pair.tape and abs(e[2].dv_secs - p_dv) <= 1.0 and k > i and not self.done(k)
                       for k, e in enumerate(self.plan)):
                    continue
                frames = (p_offset - offset) * pair.fps
                source = str(p.get("saved_by") or "no provenance").split(" from ")[0]
                check = Region(p_dv, p_dv, p_dv, p_secs, p_offset, cls.offset_for_dv(pair.old, sign, p_dv),
                               pair.fps, reach_frames(frames, pair.fps, self.frames),
                               f"check: {frames:+.0f} frame(s) from your save at DV {hms(dv)} ({source})")
                check_name = f"{pair.tape}_check_{len(self.plan) + 1:03d}_{hms(p_dv).replace(':', '-')}"
                at = i + 1 + len(added)
                self.plan.insert(at, (pair, number, check, check_name))
                with open(os.path.join(self.out, "regions.tsv"), "a", encoding="utf-8") as tsv:
                    tsv.write(regions_row(pair, number, check, check_name, ""))
                added.append(check_name)
                self.cond.notify_all()
        if added:
            print(f"  added {len(added)} check(s) of point(s) the save disagrees with", flush=True)
        return added

    def handler(self):
        walk = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def reply(self, status, body, kind):
                # The browser may have gone before the answer -- a second
                # click, the page left: whatever was asked is already done.
                try:
                    self.send_response(status)
                    self.send_header("Content-Type", kind)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def do_GET(self):
                path = unquote(urlparse(self.path).path)
                if path == "/":
                    self.send_response(302)
                    self.send_header("Location", f"/b/{walk.first_open()}/")
                    self.end_headers()
                    return
                m = re.match(r"^/move/(\d+)$", path)
                if m and int(m.group(1)) < len(walk.plan):
                    self.send_response(302)
                    self.send_header("Location", walk.move(int(m.group(1))))
                    self.end_headers()
                    return
                m = re.match(r"^/b/(\d+)/(.*)$", path)
                if not m:
                    return self.reply(404, b"not found", "text/plain")
                i, rest = int(m.group(1)), m.group(2)
                if not rest:
                    return self.reply(*walk.page(i))
                if i >= len(walk.plan):
                    return self.reply(404, b"not found", "text/plain")
                base = os.path.realpath(os.path.join(walk.out, walk.plan[i][3]))
                full = os.path.realpath(os.path.join(base, rest))
                if not full.startswith(base + os.sep) or not os.path.isfile(full):
                    return self.reply(404, b"not found", "text/plain")
                kind = {".jpg": "image/jpeg", ".png": "image/png", ".json": "application/json"}.get(
                    os.path.splitext(full)[1].lower(), "application/octet-stream")
                with open(full, "rb") as fh:
                    return self.reply(200, fh.read(), kind)

            def do_POST(self):
                m = re.match(r"^/save/(\d+)$", urlparse(self.path).path)
                if not m or int(m.group(1)) >= len(walk.plan):
                    return self.reply(404, b"not found", "text/plain")
                try:
                    data = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                    nxt = walk.save(int(m.group(1)), data)
                except (ValueError, TypeError, OSError) as exc:
                    return self.reply(400, json.dumps({"error": str(exc)}).encode(), "application/json")
                return self.reply(200, json.dumps({"next": nxt}).encode(), "application/json")
        return Handler


def _write_new_json(path: str, data: dict) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)


def open_in_browser(path: str, popen=subprocess.Popen) -> bool:
    """Open a page in the desktop's browser without waiting for it. Nothing
    happens without a desktop session or xdg-open; the caller prints the
    path either way."""
    if not (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")) or not shutil.which("xdg-open"):
        return False
    try:
        popen(["xdg-open", path], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
              stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return False
    return True


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Set and check DV/DVD alignments by blink comparison.",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    parser.add_argument("--root", default=rev.DEFAULT_ROOT, metavar="DIR",
                        help=f"the findings tree (default: {rev.DEFAULT_ROOT})")
    parser.add_argument("only", nargs="*", metavar="TAPE_OR_PAIR", help="limit the run to these")
    parser.add_argument("--list", action="store_true", help="print what would be blinked; extract nothing")
    parser.add_argument("--changes", action="store_true",
                        help="blink where each working alignment moved furthest from its archive's "
                             "(the default when no other mode is given)")
    parser.add_argument("--top", type=int, default=3, metavar="N",
                        help="regions per pair, largest change first (default 3)")
    parser.add_argument("--min-frames", type=float, default=1.0, metavar="F",
                        help="smallest change that makes a region (default 1 frame)")
    parser.add_argument("--frames", type=int, default=60, metavar="N",
                        help="consecutive frames per blink at least (default 60, two seconds); "
                             "widened where the change needs a longer nudge")
    parser.add_argument("--at", action="append", default=[], metavar="TIME",
                        help="blink the one named tape at this DV time (HH:MM:SS.sss, MM:SS or seconds), "
                             "centred on the working alignment; repeat for more")
    parser.add_argument("--anchors", action="store_true",
                        help="blink every accepted break anchor of the named tapes (or of every changed "
                             "tape), each centred on the anchor with its own offset")
    parser.add_argument("--survey", type=float, metavar="MINUTES", nargs="?", const=rev.SURVEY_MINUTES,
                        help="survey the alignment of the named tapes (or every tape): a blink either side of "
                             "every break, enough between that no stretch is longer than MINUTES "
                             f"(default {rev.SURVEY_MINUTES:g}) without a blink (blinks already saved count), "
                             "and the --points and --proposals blinks")
    parser.add_argument("--proposals", action="store_true",
                        help="blink every point the DVD comparison proposes that no blink has settled, at the "
                             "offset it proposes (--survey includes these)")
    parser.add_argument("--points", action="store_true",
                        help="blink every point of the working alignments no blink has measured or confirmed, "
                             "at its own moment with its own offset (--survey includes these)")
    parser.add_argument("--misaligned", action="store_true",
                        help="blink every finding the DVD comparison left misaligned that no blink has checked, "
                             "at its own moment, before it is decided: the blink settles the alignment and the "
                             "rebuild then judges the finding")
    parser.add_argument("--repairs", action="store_true",
                        help="blink every event REVIEW_PLAN.md decides a splice or recapture for, or ticks "
                             "misaligned, where nothing vouches for the DVD frame -- ticked misaligned, at a "
                             "break, or where the judge's alignment check did not hold on both sides -- at its "
                             "own moment, on the named tapes (or every tape); a repair needs none")
    parser.add_argument("--again", action="store_true",
                        help="include moments already blinked and saved in an earlier walk or run "
                             "(left out by default, so a survey can be rerun to pick up where it left off)")
    parser.add_argument("--clean", action="store_true",
                        help="delete the frames of every blink already imported (--install does this for "
                             "each blink it installs); the saves and regions.tsv are kept")
    parser.add_argument("--walk", action="store_true",
                        help="go through the blinks in the browser one after another: Save Offset records "
                             "the save and shows the next blink; no index page. Rerun with --output-dir "
                             "<the walk's folder> to carry on where you stopped")
    parser.add_argument("--install", dest="import_saves", action="store_true",
                        help="install the offsets saved from blinks: a walk's saves not yet installed, and "
                             "Save Offset downloads (read from --downloads)")
    parser.add_argument("--downloads", metavar="DIR", default=DOWNLOADS,
                        help="where the browser saved them (default ~/Downloads)")
    parser.add_argument("--port", type=int, default=0, metavar="N", help="--walk: port on this machine (default any)")
    parser.add_argument("--no-install", dest="no_import", action="store_true",
                        help="--walk: leave the saves for --install rather than installing each tape's as the "
                             "walk moves off it, and the rest when it ends")
    parser.add_argument("--no-open", action="store_true",
                        help="do not open the index page in the browser when the blinks are made")
    parser.add_argument("--output-dir", metavar="DIR",
                        help="where the blinks go (default ROOT/blinks/<timestamp>)")
    parser.add_argument("-V", "--version", action="version", version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    if args.top < 1 or args.frames < 1 or args.min_frames <= 0:
        parser.error("--top and --frames must be at least 1, --min-frames above 0")
    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        parser.error(f"not a directory: {root}")
    if args.survey is not None and args.survey <= 0:
        parser.error("--survey needs a positive number of minutes")
    if args.clean:
        cleaned, freed = clean_imported(root)
        print(f"Cleaned {cleaned} imported blink(s): {freed / 2 ** 30:.2f} GB of frames freed; "
              f"their saves and regions.tsv remain.")
        return 0
    modes = [m for m, on in (("--survey", args.survey is not None), ("--proposals", args.proposals),
                             ("--points", args.points), ("--repairs", args.repairs),
                             ("--misaligned", args.misaligned), ("--changes", args.changes),
                             ("--at/--anchors", bool(args.at or args.anchors)), ("--install", args.import_saves))
             if on]
    if len(modes) > 1:
        parser.error(f"choose one mode: {', '.join(modes)}")
    everywhere = args.repairs or args.misaligned or args.import_saves or args.survey is not None or args.points \
        or args.proposals
    pool = every_pair(root) if everywhere else changed_pairs(root)
    pairs = [p for p in pool if not args.only or p.name in args.only or p.tape in args.only]
    if args.only:
        unknown = [o for o in args.only if not any(o in (p.name, p.tape) for p in pairs)]
        if unknown:
            print(f"[ERROR] {'no such tape' if everywhere else 'no changed alignment'} for: {', '.join(unknown)}",
                  file=sys.stderr)
            return 2
    if args.import_saves:
        files = sorted(glob.glob(os.path.join(glob.escape(args.downloads), "alignment*.json"))) + pending_saves(root)
        status = import_saves(root, files, pairs)
        # Whether a tape needs a rebuild is the tree's question, not one
        # save's: a blink that leaves the model unchanged can still settle a
        # misaligned finding the next build judges again.
        summary = rebuild_summary(root)
        print("\n" + (summary or "No tape needs a rebuild: every tape was judged with the alignment it now has."))
        return status
    building = [d for d in os.listdir(root) if d.endswith(".building")]
    if building:
        print(f"WARNING: a rebuild is in progress ({', '.join(building)}); "
              f"the blinks compete with it for the disks.", file=sys.stderr)

    out = os.path.abspath(args.output_dir or os.path.join(
        root, rev.BLINKS_DIR, datetime.now().strftime("%Y%m%d-%H%M%S")))
    done_by_tape = {} if args.again else covered_moments(root, pairs, args.downloads, exclude=out)
    plan = []
    items: dict[str, str] = {}
    blanks, stills = marked_moments(root, "blank.json"), marked_moments(root, "still.json")
    unreachable = 0
    # A walk shows each blink in the browser, and lists them in its folder's
    # regions.tsv: the list below, made before the moments already measured
    # are left out, is printed for --list; a walk prints only its warnings.
    walking = args.walk and not args.list
    listing, held = io.StringIO(), contextlib.ExitStack()
    if walking:
        held.enter_context(contextlib.redirect_stdout(listing))
    if args.survey is not None:
        for pair in pairs:
            spots, beyond = survey_for(root, pair, args.survey, args.frames, done_by_tape.get(pair.tape, []),
                                       blanks, stills)
            unreachable += len(beyond)
            kinds = {k: sum(1 for x, _ in spots if x == k)
                     for k in ("survey", "before", "after", "point", "contested", "proposal", "bisect")}
            report_unreachable(pair, beyond)
            if not spots:
                print(f"== {pair.tape}  ({pair.name}): " + ("complete" if not beyond else
                                                           f"nothing to blink; {len(beyond)} point(s) out of reach"))
                continue
            parts = [(kinds["survey"], f"every {args.survey:g} min"), (kinds["before"] + kinds["after"], "beside breaks"),
                     (kinds["point"] + kinds["contested"], "at points to check"), (kinds["proposal"], "at proposals"),
                     (kinds["bisect"], "to locate jumps")]
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} blink(s) -- "
                  + ", ".join(f"{n} {what}" for n, what in parts if n))
            for number, (kind, region) in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.3f} s  -- {region.note}")
                plan.append((pair, number, region, survey_name(pair, kind, number, region)))
    elif args.proposals:
        for pair in pairs:
            spots = proposal_spots(root, pair, args.frames)
            if not spots:
                continue
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} proposal(s) to blink")
            for number, region in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.4f} s  -- {region.note}")
                plan.append((pair, number, region,
                             f"{pair.tape}_proposal_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"))
    elif args.misaligned:
        waiting = waiting_items(root, args.downloads)
        for pair in pairs:
            spots = misaligned_spots(root, pair, args.frames, waiting)
            if not spots:
                continue
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} misaligned finding(s) to blink")
            for number, (region, key) in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.3f} s  -- {region.note}")
                name = f"{pair.tape}_misaligned_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"
                items[name] = key
                plan.append((pair, number, region, name))
    elif args.repairs:
        for pair in pairs:
            spots = decided_spots(root, pair, args.frames)
            if not spots:
                continue
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} decided item(s) to check")
            for number, (region, key) in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.3f} s  -- {region.note}")
                name = f"{pair.tape}_repair_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"
                items[name] = key
                plan.append((pair, number, region, name))
    elif args.points:
        for pair in pairs:
            spots = reachable_points(pair, args.frames)
            beyond = unreachable_points(pair, args.frames, done_by_tape.get(pair.tape, []))
            unreachable += len(beyond)
            report_unreachable(pair, beyond)
            if not spots:
                continue
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} point(s) to check")
            for number, region in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.4f} s  -- {region.note}")
                kind = "contested" if region.contested else "point"
                plan.append((pair, number, region, f"{pair.tape}_{kind}_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"))
    elif args.at or args.anchors:
        if args.at and len(pairs) != 1:
            parser.error("--at needs exactly one tape named")
        for pair in pairs:
            spots = []
            for text in args.at:
                try:
                    dv = parse_time(text)
                except ValueError as exc:
                    parser.error(str(exc))
                if dv > pair.duration:
                    parser.error(f"--at {text} is past the end of {pair.tape} ({hms(pair.duration)})")
                spots.append(("at", spot(pair, dv, args.frames)))
            if args.anchors:
                spots += [("anchor", r) for r in anchor_spots(pair, args.frames)]
            print(f"== {pair.tape}  ({pair.name}): {len(spots)} blink(s)")
            for number, (kind, region) in enumerate(spots, 1):
                print(f"  {number}. DV {hms(region.dv_secs)}  offset {region.new_offset:+.3f} s, archive "
                      f"{region.old_offset:+.3f} s  ({region.change_frames:+.1f} frames)"
                      + (f"  -- {region.note}" if region.note else ""))
                plan.append((pair, number, region, f"{pair.tape}_{kind}_{number:02d}_{hms(region.dv_secs).replace(':', '-')}"))
    else:
        chosen = changes_plan(pairs, args.top, args.min_frames, args.frames)
        for pair in pairs:
            regions = changed_regions(pair.old, pair.new, pair.duration, pair.fps, args.min_frames,
                                      frames=args.frames)
            shown = [e for e in chosen if e[0] is pair]
            print(f"== {pair.tape}  ({pair.name}): {len(regions)} region(s) of {args.min_frames:g}+ frame(s)"
                  + (f", the {len(shown)} largest" if len(regions) > len(shown) else ""))
            for _, number, region, _ in shown:
                print(f"  {number}. DV {hms(region.dv_secs)} (stretch {hms(region.start)}-{hms(region.end)})  "
                      f"offset {region.new_offset:+.3f} s, archive {region.old_offset:+.3f} s  "
                      f"({region.change_frames:+.1f} frames)")
                if region.note:
                    print(f"     {region.note}")
        plan += chosen
    held.close()
    print("".join(f"{line}\n" for line in listing.getvalue().splitlines() if "cannot be blinked" in line), end="")
    dropped = 0
    if not args.again:
        plan, dropped = drop_measured(plan, done_by_tape)
        if not (args.survey is not None or args.proposals or args.points or args.repairs or args.misaligned
                or args.at or args.anchors):
            plan, answered = drop_answered_changes(root, plan, measured_moments(root, pairs, args.downloads))
            dropped += answered
        if dropped:
            print(f"\n{dropped} moment(s) a blink has already measured are left out (--again includes them).")
    if plan and (args.survey is not None or args.walk):
        mb = len(plan) * 2 * args.frames * BLINK_KB_PER_FRAME / 1024
        print(f"{len(plan)} blink(s) to make on {len({e[0].tape for e in plan})} tape(s): about {mb / 1024:.1f} GB "
              f"and {len(plan) * BLINK_SECONDS / 60:.0f} minutes to extract"
              + (", a few ahead of you as you go." if args.walk else "."))
    if args.list or not plan:
        if not plan and dropped:
            print("Nothing left to blink: a blink has already measured every moment.")
        elif not plan:
            print("Nothing to blink: " + ("no splice or recapture REVIEW_PLAN.md decides here, and nothing it "
                                          "ticks misaligned, lacks an alignment that vouches for its DVD frame "
                                          "(a repair needs no blink)." if args.repairs else
                                          "every misaligned finding has been blinked." if args.misaligned else
                                          "every proposal has been blinked." if args.proposals else
                                          ("every point the DVD holds has been measured or confirmed by a blink"
                                           + (f"; {unreachable} point(s) lie where the DVD has no frame (above)."
                                              if unreachable else "."))
                                          if args.points else
                                          (f"the survey is complete -- every {args.survey:g} minutes, both sides "
                                           "of every break and every point the DVD holds have a saved blink, and "
                                           "no jump is left to locate"
                                           + (f"; {unreachable} point(s) lie where the DVD has no frame (above)."
                                              if unreachable else "."))
                                          if args.survey is not None else
                                          "no accepted alignment differs from its archive by that much"
                                          + (", and no accepted break anchor" if args.anchors else "") + "."))
        return 0

    if args.walk:
        return walk(out, plan, args, items)
    os.makedirs(out, exist_ok=False)
    rows, failures = [], 0
    with open(os.path.join(out, "regions.tsv"), "w", encoding="utf-8") as tsv:
        tsv.write(REGIONS_HEADER)
        for pair, number, region, name in plan:
            print(f"Blink: {pair.tape} #{number} at DV {hms(region.dv_secs)}", flush=True)
            r = blink(pair, region, os.path.join(out, name), strip_frames(region, args.frames))
            status = name
            if r.returncode != 0:
                failures += 1
                status = f"failed: {(r.stderr or r.stdout).strip().splitlines()[-1:] or ['no output']}"
                print(f"  [ERROR] {status}", file=sys.stderr)
            rows.append((pair, number, region, status))
            tsv.write(regions_row(pair, number, region, status, items.get(name, "")))
    index = write_index(out, rows, args.min_frames,
                        chosen=bool(args.at or args.anchors or args.repairs or args.misaligned or args.points
                                    or args.proposals
                                    or args.survey is not None), root=root)
    print(f"\nIndex:  {index}")
    if args.no_open or not open_in_browser(index):
        print(f"Open:   xdg-open {shlex.quote(index)}")
    return 1 if failures else 0


def restore_checks(out: str, plan: list, frames: int) -> list:
    """Carrying on a walk: the checks an earlier session inserted are not in
    a plan made afresh; each whose folder is there goes back in, after the
    blink of its tape before it, so it is still walked and its save still
    found."""
    plan = list(plan)
    try:
        with open(os.path.join(out, "regions.tsv"), encoding="utf-8") as fh:
            earlier = list(csv.DictReader(fh, delimiter="\t"))
    except OSError:
        earlier = []
    names = {e[3] for e in plan}
    for row in earlier:
        name = row.get("blink") or ""
        pair = next((e[0] for e in plan if e[0].tape == row.get("tape")), None)
        if name in names or pair is None or not os.path.isdir(os.path.join(out, name)):
            continue
        try:
            dv = float(row["dv_secs"])
            # The blink as it was placed -- its range, strip and note (a
            # bisection's note carries its jump) -- where the row records it.
            start = float(row.get("stretch_start") or dv)
            end = float(row.get("stretch_end") or dv)
            region = Region(start, end, dv, float(row["left_secs"]), float(row["working_offset"]),
                            float(row["archive_offset"]), pair.fps, int(row.get("frames") or frames),
                            row.get("note") or "check from an earlier session")
        except (KeyError, ValueError):
            continue
        at = max((k for k, e in enumerate(plan) if e[0].tape == pair.tape and e[2].dv_secs <= dv), default=-1) + 1
        plan.insert(at, (pair, int(row.get("region") or 0), region, name))
        names.add(name)
    return plan


def walk(out: str, plan: list, args, items: dict[str, str]) -> int:
    """Serve the plan's blinks as a walk (see Walk) until it goes past its
    last blink, or Ctrl-C; then say what to do next."""
    os.makedirs(out, exist_ok=True)
    plan = restore_checks(out, plan, args.frames)
    # A walk carried on: the plan items its earlier session recorded -- for
    # blinks it restores, moved ones included -- before regions.tsv is
    # written afresh.
    try:
        with open(os.path.join(out, "regions.tsv"), encoding="utf-8") as fh:
            for row in csv.DictReader(fh, delimiter="\t"):
                if row.get("blink") and row.get("item") and row["blink"] not in items:
                    items[row["blink"]] = row["item"]
    except OSError:
        pass
    with open(os.path.join(out, "regions.tsv"), "w", encoding="utf-8") as tsv:
        tsv.write(REGIONS_HEADER)
        for pair, number, region, name in plan:
            tsv.write(regions_row(pair, number, region, name, items.get(name, "")))
    root = os.path.abspath(args.root)
    pairs = {e[0].tape: e[0] for e in plan}
    blanks = marked_moments(root, "blank.json")
    w = Walk(out, plan, args.frames, items, root="" if args.no_import else root,
             readings={t: verified_readings(root, p) for t, p in pairs.items()},
             breaks={t: recorded_breaks(root, t, p.fps) + [(g, g) for g in blanks.get(t, [])]
                     for t, p in pairs.items()},
             stills=marked_moments(root, "still.json"))
    # The server first: a port in use fails here, before there is a worker.
    server = ThreadingHTTPServer(("127.0.0.1", args.port), w.handler())
    worker = threading.Thread(target=w.work, daemon=True)
    try:
        worker.start()
        url = f"http://127.0.0.1:{server.server_address[1]}/"
        first = w.first_open()
        print(f"\nWalk:   {url}   ({len(plan)} blinks, starting at {first + 1}; it ends after the last, "
              f"or Ctrl-C stops it)")
        print(f"Folder: {out}  (import.log: every save's install in full)")
        print(f"Carry on later with the same command and --output-dir {shlex.quote(out)}.")
        if not args.no_open:
            open_in_browser(url)

        def end_when_finished():
            w.finished.wait()
            time.sleep(1.0)                   # the end page reaches the browser first
            server.shutdown()
        threading.Thread(target=end_when_finished, daemon=True).start()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            print()
    finally:
        server.server_close()
        # However the walk ends, nothing is made behind the import below,
        # and nothing is left printing when the interpreter exits.
        w.stop()
        if worker.is_alive():
            worker.join()
    done = sum(w.saved(i) for i in range(len(w.plan)))
    print(f"\nWalk ended: {done} of {len(w.plan)} blinks saved.")
    if args.no_import:
        print("Install them with --install.")
        return 0
    root = os.path.abspath(args.root)
    files = sorted(glob.glob(os.path.join(glob.escape(args.downloads), "alignment*.json"))) + pending_saves(root)
    status = 0
    if files:
        print("Importing the saves still waiting:")
        status = import_saves(root, files, every_pair(root))
    # What comes next is what the plans would say: a rebuild of the tapes
    # the blinks corrected, then whatever waits after it.
    print("\n" + "\n".join(rev.next_steps(root)))
    return status


DOWNLOADS = os.path.expanduser("~/Downloads")    # where a browser saves a Save Offset made outside a walk


def covered_moments(root: str, pairs: list[Pair], downloads: str = DOWNLOADS,
                    exclude: str = "") -> dict[str, list[float]]:
    """The DV moments of each tape a blink already covers: saves in the
    blink folders, installed or waiting (blinked_moments, less the walk
    `exclude` being carried on), Save Offset downloads waiting in
    `downloads`, and the blink readings the working alignment holds,
    whichever tree's blink folder they came from. Every mode's plan leaves
    these out, and so does any count of what a mode would blink."""
    done = blinked_moments(root, exclude=exclude, downloads=downloads)
    for pair in pairs:
        done.setdefault(pair.tape, []).extend(t for t, _ in verified_readings(root, pair))
    return done


def download_files(downloads: str) -> list[str]:
    """The Save Offset downloads in the browser's folder."""
    return sorted(glob.glob(os.path.join(glob.escape(downloads), "alignment*.json"))) if downloads else []


def measured_moments(root: str, pairs: list[Pair], downloads: str = DOWNLOADS) -> dict[str, list[float]]:
    """The DV moments of each tape where a blink measured the offset: the
    working alignment's blink readings, the walk saves waiting to be
    installed (verified_readings), and the Save Offset downloads from this
    tree's blinks waiting in `downloads`. Unlike covered_moments, no blink
    that found no picture: a blank blink measured nothing, so it covers its
    own moment and nothing beside it."""
    out = {pair.tape: [t for t, _ in verified_readings(root, pair)] for pair in pairs}
    saves, _ = blink_saves(root, download_files(downloads), pairs)
    for save in saves:
        out.setdefault(save.pair.tape, []).append(save.dv_secs)
    return out


def installable_saves(root: str, downloads: str = DOWNLOADS) -> list[Save]:
    """The saves --install would install: each walk folder's latest save
    still waiting, and the Save Offset downloads from this tree's blinks --
    the same files it reads, validated and grouped the way it does
    (blink_saves). A save whose files match no pair, or that cannot be
    read, is not among them."""
    saves, _ = blink_saves(root, download_files(downloads) + pending_saves(root), every_pair(root))
    return saves


def saves_waiting(root: str, downloads: str = DOWNLOADS) -> int:
    """How many saves --install would install (installable_saves)."""
    return len(installable_saves(root, downloads))


def waiting_items(root: str, downloads: str = DOWNLOADS) -> set[str]:
    """The plan items of the saves --install would install: a finding whose
    blink is saved and waiting is not asked for again -- and one whose
    save --install would refuse is, since nothing will settle it."""
    return {item for item in (blink_item(save.survey) for save in installable_saves(root, downloads)) if item}


def changes_plan(pairs: list[Pair], top: int, min_frames: float, frames: int) -> list[tuple]:
    """--changes: the `top` regions of each pair where its working alignment
    moved furthest from its archive's, by `min_frames` or more."""
    plan = []
    for pair in pairs:
        regions = changed_regions(pair.old, pair.new, pair.duration, pair.fps, min_frames, frames=frames)[:top]
        plan += [(pair, n, r, f"{pair.tape}_{n:02d}_{hms(r.dv_secs).replace(':', '-')}")
                 for n, r in enumerate(regions, 1)]
    return plan


CHANGE_REACH = rev.SURVEY_MINUTES * 30.0   # seconds: half a survey interval, the coverage a survey gives
ON_MODEL_WITHIN = 1.0           # frames: a nudge-0 save this close to the model agrees with it (corrects)


def drop_answered_changes(root: str, plan: list, measured: dict[str, list[float]]) -> tuple[list, int]:
    """--changes: the plan less the regions the blinks already answer -- a
    reading (measured_moments) within CHANGE_REACH of the region's moment
    with no recording break or alignment step between (rev.answered). --changes checks a
    corrected alignment where it moved furthest from the archive's; a survey
    (a blink every SURVEY_MINUTES and either side of every break) checks the
    same alignment everywhere, and where it has, the place the two
    alignments differ most -- beside a jump the blinks located, or where an
    archive point a blink replaced left the archive wrong -- is measured."""
    kept = []
    for entry in plan:
        pair, region = entry[0], entry[2]
        breaks = rev.proposal_breaks(root, pair.tape, pair.fps, pair.new)
        if not rev.answered(region.dv_secs, measured.get(pair.tape, []), breaks, reach=CHANGE_REACH):
            kept.append(entry)
    return kept, len(plan) - len(kept)


def survey_for(root: str, pair: Pair, minutes: float, frames: int, done: list[float],
               blanks: dict[str, list[float]], stills: dict[str, list[float]]) -> tuple[list, list[Region]]:
    """A tape's survey, in DV order: (kind, blink) for each blink either side
    of each break, each grid blink no saved blink covers (`done`), each point
    and proposal to check, and each bisection of a jump no blink of this
    survey already lies in; and the points out of the DVD's reach."""
    breaks = recorded_breaks(root, pair.tape, pair.fps)
    spots = survey_spots(pair, minutes, frames, breaks, done)
    spots += [("proposal", r) for r in proposal_spots(root, pair, frames)]
    # A jump whose interval holds a blink of this survey waits for it:
    # judged, that blink narrows the interval itself (Walk.add_bisections).
    # A stretch found to have no picture explains a jump across it.
    gaps = [(t, t) for t in blanks.get(pair.tape, [])]
    span = covered(pair)
    spots += [("bisect", bisect_region(pair, *jump, frames, stills.get(pair.tape, [])))
              for jump in unexplained_jumps(verified_readings(root, pair), pair.fps, breaks + gaps)
              if not any(jump[0] < r.dv_secs < jump[2] for _, r in spots)
              and holds(span, jump[0]) and holds(span, jump[2])]
    spots.sort(key=lambda x: x[1].dv_secs)
    return spots, unreachable_points(pair, frames, done)


def survey_to_blink(root: str, minutes: float = rev.SURVEY_MINUTES, frames: int = 60,
                    downloads: str = DOWNLOADS) -> dict[str, int]:
    """How many blinks `--survey` would make, by tape, for the tapes whose
    survey is not complete -- the command's own inputs, so the count and
    the command agree."""
    pairs = every_pair(root)
    done = covered_moments(root, pairs, downloads)
    blanks, stills = marked_moments(root, "blank.json"), marked_moments(root, "still.json")
    counts = {}
    for pair in pairs:
        spots, _ = survey_for(root, pair, minutes, frames, done.get(pair.tape, []), blanks, stills)
        plan, _ = drop_measured([(pair, n, region, survey_name(pair, kind, n, region))
                                 for n, (kind, region) in enumerate(spots, 1)], done)
        if plan:
            counts[pair.tape] = len(plan)
    return counts


def repairs_to_blink(root: str, frames: int = 60, downloads: str = DOWNLOADS) -> int:
    """How many blinks --repairs would make: the decided items to blink
    (decided_spots) less the moments a blink already covers
    (covered_moments) -- the command's own inputs, so the count and the
    command agree."""
    pairs = every_pair(root)
    plan = [(pair, n, region, key) for pair in pairs
            for n, (region, key) in enumerate(decided_spots(root, pair, frames), 1)]
    return len(drop_blinked(plan, covered_moments(root, pairs, downloads))[0])


def misaligned_to_blink(root: str, frames: int = 60, downloads: str = DOWNLOADS) -> int:
    """How many blinks --misaligned would make (misaligned_spots), with the
    saves --install would install in the same places it looks."""
    waiting = waiting_items(root, downloads)
    return sum(len(misaligned_spots(root, pair, frames, waiting)) for pair in every_pair(root))


def changes_to_blink(root: str, top: int = 3, min_frames: float = 1.0, frames: int = 60,
                     downloads: str = DOWNLOADS) -> int:
    """How many blinks `--changes` would make with its defaults: its plan
    (changes_plan) less the moments a blink already covers (covered_moments)
    -- the command's own inputs, so the count and the command agree. The
    check before build_dropout_findings.py --copy-alignments copies a working
    alignment into the archive."""
    pairs = changed_pairs(root)
    plan = drop_blinked(changes_plan(pairs, top, min_frames, frames), covered_moments(root, pairs, downloads))[0]
    return len(drop_answered_changes(root, plan, measured_moments(root, pairs, downloads))[0])


def rebuild_summary(root: str) -> str:
    """Every tape whose findings were judged with an alignment the blinks
    have since changed, and the one command that judges them all again on
    their kept scans; "" when there are none."""
    due = rev.tapes_due_rebuild(root)
    if not due:
        return ""
    names = " ".join(shlex.quote(tape) for tape, _ in due)
    return (f"{len(due)} tape(s) were judged with an alignment the blinks have since changed:\n"
            + "".join(f"  {tape}: {n} change(s)\n" for tape, n in due)
            + "Judge them again -- on their kept scans, no detection scan; the build regenerates REVIEW_PLAN.md:\n\n"
            + f"    {shlex.quote(os.path.join(rev.REPO, rev.EXAMPLE))} {names}\n")


if __name__ == "__main__":
    sys.exit(main())
