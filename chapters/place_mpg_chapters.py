#!/usr/bin/env python3
"""Place a DVD MPG's chapter marks exactly, from measured cuts.

A DV capture and a DVD of the same tape are two playbacks of one recording, so
a DV chapter mark names a picture that exists in the MPG too, some whole
number of frames away. That offset is constant for long stretches and steps
where one playback dropped or repeated a frame. The seed that first translated
the marks interpolated between a few alignment points made by eye; between
those points it could only guess where the steps were, and a guess is off by
a frame or three. This tool measures instead:

  cut      The DV mark sits on a scene cut. The same cut is found in the MPG
           near the expected position and the mark is placed on that frame's
           own timestamp. The offset it implies is recorded.
  offset   The DV mark is not on a cut, so the picture cannot say where it
           belongs -- but the offset can. Every cut in the DV between the
           nearest placed chapters is matched to the MPG, which shows where
           the offset holds and where it steps. When the cuts either side of
           the chapter agree, the offset is known and the mark is placed on
           the frame it names. When they disagree, the step lies somewhere
           between them and the chapter is left for review, with both
           candidate positions given.
  start    A mark at the start of the file stays there.

Marks land on the MPG frame's exact timestamp in player time (its PTS less the
container's start), not on a 1/fps grid counted from zero: on a DVD program
stream the pictures sit a fraction of a frame off that grid, and a mark on the
grid then shows the wrong picture in one player or another. A player shows
the first frame at or after a mark, so the frame's own timestamp is the one
position right everywhere.

Nothing is written without --apply. Both chapters.txt and chapters_raw.tsv are
rewritten together, backed up first, and chapter_placement.json beside them
records how each mark was derived, which audit_translated_chapter_cuts.py
reads to accept an offset-placed mark it cannot see a cut for.
"""
from __future__ import annotations

import argparse
import datetime
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "libexec"))
import cut_scan  # noqa: E402

__version__ = "1.0.0"
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")

# A spike this high in the scene score is a cut; below it is motion. The
# scanner's own default (0.05) is for finding what a mark might be near; here
# a DV spike is matched to an MPG spike at one frame, and motion would match
# motion just as well, so the bar only has to keep out noise.
CUT_SCORE = 0.12
# A mark sits on its cut when cut - ON_CUT_BEFORE < mark <= cut + ON_CUT_AFTER,
# in frames -- the audit's rule, and the player's.
ON_CUT_BEFORE = 0.5
ON_CUT_AFTER = 0.15
# How far from the seeded position the true cut is looked for, in frames.
SEARCH_FRAMES = 20
# Adjacent detections are one cut (interlaced pairs); two frames apart is two.
SAME_CUT = 2

FRAME_LINE = re.compile(r"^frame:(\d+)\s+pts:(-?\d+)", re.MULTILINE)
SCORE_LINE = re.compile(r"^lavfi\.scene_score=([0-9.]+)$", re.MULTILINE)


def load_module(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


retime = load_module("retime_chapters")


class PlacementError(RuntimeError):
    pass


# --- Inputs -----------------------------------------------------------------

def read_marks(path):
    rows = []
    with open(path, encoding="utf-8") as handle:
        if not next(handle, "").startswith("dv_secs"):
            raise PlacementError(f"not a chapters_raw.tsv (no dv_secs header): {path}")
        for line in handle:
            if not line.strip():
                continue
            parts = line.rstrip("\n").split("\t", 2)
            if len(parts) != 3:
                raise PlacementError(f"invalid chapter row in {path}: {line.rstrip()}")
            rows.append((float(parts[0]), parts[2]))
    return rows


def source_media(chapters_path):
    """The media a DV chapter set belongs to: <stem>.dv beside its annotations."""
    annotations = os.path.dirname(os.path.abspath(chapters_path))
    if not annotations.endswith(".annotations"):
        raise PlacementError(f"DV chapters are not in a .annotations directory: {chapters_path}")
    stem = os.path.basename(annotations)[:-len(".annotations")]
    parent = os.path.dirname(annotations)
    candidates = [os.path.join(parent, name) for name in os.listdir(parent)
                  if name.startswith(stem + ".") and os.path.isfile(os.path.join(parent, name))
                  and os.path.splitext(name)[1].lower() in (".dv", ".avi", ".mkv", ".mp4", ".mpg")]
    dv = [c for c in candidates if c.lower().endswith(".dv")]
    if len(dv) == 1:
        return dv[0]
    if len(candidates) == 1:
        return candidates[0]
    raise PlacementError(f"could not identify one DV source beside {annotations}")


# --- The MPG's frames -------------------------------------------------------

def scan_frames(media, cache_dir=None):
    """Every frame's (player time, scene score), in presentation order.

    One full decode with -copyts, so each frame reports its own PTS; the
    result is the frame table the offset arithmetic indexes into, and the
    cut list. Cached by stem when a cache directory is given, since a scan
    takes minutes and a placement is usually run twice: plan, then apply.
    """
    stem = os.path.splitext(os.path.basename(media))[0]
    cache = os.path.join(cache_dir, stem + ".scene_scan.txt") if cache_dir else None
    text = None
    if cache and os.path.isfile(cache) and os.path.getsize(cache):
        with open(cache, encoding="utf-8") as handle:
            text = handle.read()
    if text is None:
        handle = tempfile.NamedTemporaryFile("w", suffix=".scene_scan.txt", delete=False)
        handle.close()
        try:
            proc = subprocess.run(
                ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error", "-copyts",
                 "-i", media, "-an",
                 "-vf", f"select='gte(scene,0)',metadata=print:key=lavfi.scene_score:file={handle.name}",
                 "-vsync", "passthrough", "-f", "null", "-"],
                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if proc.returncode != 0:
                detail = (proc.stderr or "").strip().splitlines()
                raise PlacementError(f"ffmpeg failed scanning {media}: "
                                     f"{detail[-1] if detail else 'no message'}")
            with open(handle.name, encoding="utf-8") as scanned:
                text = scanned.read()
            if cache:
                os.makedirs(cache_dir, exist_ok=True)
                shutil.move(handle.name, cache)
        finally:
            if os.path.exists(handle.name):
                os.unlink(handle.name)
    base = float(cut_scan.time_base(media))
    origin = cut_scan.container_start(media)
    frames = []
    pending = None
    for line in text.splitlines():
        match = FRAME_LINE.match(line)
        if match:
            pending = int(match.group(2)) * base - origin
            continue
        match = SCORE_LINE.match(line)
        if match and pending is not None:
            frames.append((pending, float(match.group(1))))
            pending = None
    if not frames:
        raise PlacementError(f"no frames scanned from {media}")
    return frames


def cut_frames(frames, threshold=CUT_SCORE):
    """Indices of the frames that begin a cut."""
    cuts = []
    for index, (_, score) in enumerate(frames):
        if score >= threshold and (not cuts or index - cuts[-1] >= SAME_CUT):
            cuts.append(index)
    return set(cuts)


def frame_at(frames, seconds):
    """Index of the frame a player shows at `seconds`: the last one starting
    at or before it."""
    lo, hi = 0, len(frames) - 1
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if frames[mid][0] <= seconds:
            lo = mid
        else:
            hi = mid - 1
    return lo


# --- DV cuts ------------------------------------------------------------------
#
# The DV is scanned in full once, like the MPG, so every question about its
# cuts is answered from the table. Decoding a window per question was fine for
# a chapter on a cut and hopeless for one in continuous footage, whose window
# is the whole stretch to the next placed chapter, asked once per chapter.

class DvCuts:
    def __init__(self, frames, fps):
        self.frames = frames
        self.times = sorted(frames[i][0] for i in cut_frames(frames))
        self.fps = fps

    def at(self, mark):
        """The DV cut the mark sits on, or None."""
        for cut in self.between(mark - 1.0, mark + 1.0):
            delta = (mark - cut) * self.fps
            if -ON_CUT_BEFORE < delta <= ON_CUT_AFTER:
                return cut
        return None

    def between(self, start, end):
        import bisect
        lo = bisect.bisect_right(self.times, start)
        hi = bisect.bisect_left(self.times, end)
        return self.times[lo:hi]


# --- Pictures -----------------------------------------------------------------
#
# A cut matched by time alone could be a different cut in a busy scene, and an
# offset carried across from neighbouring cuts could be wrong if the step lies
# closer than the cuts can show. The pictures settle both: the DV frames at a
# chapter and the MPG frames around its placed position are compared as small
# luma thumbnails by normalised correlation, which is indifferent to the level
# and gain differences between two captures of one tape. The best-correlated
# MPG frame should be the placed one.

THUMB_W, THUMB_H = 64, 48
SHOWINFO = re.compile(r"\bpts:\s*(-?\d+)")


def decode_gray(media, start, duration):
    """[(player time, thumbnail bytes)] for the frames decoded in a window."""
    base = float(cut_scan.time_base(media))
    origin = cut_scan.container_start(media)
    proc = subprocess.run(
        ["ffmpeg", "-hide_banner", "-nostdin", "-v", "info", "-nostats", "-copyts",
         "-ss", f"{max(0.0, start):.6f}", "-t", f"{duration:.6f}", "-i", media, "-an",
         "-vf", f"showinfo,scale={THUMB_W}:{THUMB_H}:flags=area,format=gray",
         "-f", "rawvideo", "pipe:1"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=False)
    if proc.returncode != 0:
        raise PlacementError(f"ffmpeg failed decoding {media} at {start:.3f}s")
    times = [int(m.group(1)) * base - origin
             for m in SHOWINFO.finditer(proc.stderr.decode("utf-8", "replace"))]
    size = THUMB_W * THUMB_H
    data = proc.stdout
    count = min(len(times), len(data) // size)
    return [(times[i], data[i * size:(i + 1) * size]) for i in range(count)]


def frames_between(media, first, last, fps):
    """Thumbnails of the frames from `first` to `last` (player time), whatever
    the seek does: it is asked for a lead-in, and asked again with a longer
    one if the first frame it returns comes after `first`."""
    fd = 1.0 / fps
    lead = 1.0
    for _ in range(4):
        decoded = decode_gray(media, first - lead, last - first + lead + 0.5)
        kept = [(t, thumb) for t, thumb in decoded if first - 0.5 * fd <= t <= last + 0.5 * fd]
        if kept and (kept[0][0] <= first + 0.5 * fd or first - lead <= 0):
            return kept
        lead *= 4
    raise PlacementError(f"could not decode {media} from {first:.3f}s: the seek keeps "
                         f"landing late")


def ncc(a, b):
    n = len(a)
    if n == 0 or n != len(b):
        return 0.0
    sa = sum(a); sb = sum(b)
    ma = sa / n; mb = sb / n
    cov = va = vb = 0.0
    for x, y in zip(a, b):
        dx = x - ma; dy = y - mb
        cov += dx * dy; va += dx * dx; vb += dy * dy
    if va <= 0 or vb <= 0:
        return 0.0
    return cov / (va * vb) ** 0.5


# The DV reference is a block of frames centred on the mark, so at a cut it
# spans both scenes: matched one frame off, a frame of the old scene meets a
# frame of the new and the score collapses, which is what makes the peak sharp.
PICTURE_DEPTH = 5


def picture_score_at(dv, dv_secs, mpg, mpg_secs, fps):
    """The block correlation with the MPG frames at exactly mpg_secs."""
    result = picture_match(dv, dv_secs, mpg, mpg_secs, fps, reach=0)
    return result[1] if result else 0.0


def picture_match(dv, dv_secs, mpg, mpg_secs, fps, reach=SEARCH_FRAMES):
    """Where the DV pictures at dv_secs sit among the MPG frames near mpg_secs.

    Returns (best offset in frames from mpg_secs, its score, the best score
    two or more frames away from it), or None when either side could not be
    decoded. A clear winner within a frame of 0 confirms the placement; a
    clear winner elsewhere contradicts it; no clear winner is a scene the
    picture cannot decide (static, or a dropout).
    """
    fd = 1.0 / fps
    half = PICTURE_DEPTH // 2
    ref = frames_between(dv, dv_secs - half * fd, dv_secs + half * fd, fps)
    if len(ref) < PICTURE_DEPTH:
        return None
    ref = ref[:PICTURE_DEPTH]
    window = frames_between(mpg, mpg_secs - (reach + half) * fd,
                            mpg_secs + (reach + half) * fd, fps)
    if len(window) < PICTURE_DEPTH:
        return None
    scores = []
    for j in range(half, len(window) - half):
        off = round((window[j][0] - mpg_secs) * fps)
        if abs(off) > reach:
            continue
        score = sum(ncc(ref[i][1], window[j - half + i][1])
                    for i in range(PICTURE_DEPTH)) / PICTURE_DEPTH
        scores.append((off, score))
    if not scores:
        return None
    best = max(scores, key=lambda x: x[1])
    others = [sc for off, sc in scores if abs(off - best[0]) >= 2]
    return best[0], best[1], (max(others) if others else 0.0)


# --- Matching ---------------------------------------------------------------

def match_offset(frames, cuts, dv_frame, guess, window=SEARCH_FRAMES):
    """Offsets (MPG frame - DV frame) at which the MPG has a cut for a DV cut.

    Sorted by distance from the guess: the seed was approximately right, so
    the nearest consistent offset is the likeliest.
    """
    found = []
    for offset in range(guess - window, guess + window + 1):
        index = dv_frame + offset
        if 0 <= index < len(frames) and index in cuts:
            found.append(offset)
    return sorted(found, key=lambda o: (abs(o - guess), o))


# --- Placement ----------------------------------------------------------------

def place(args, mpg, dv, dv_marks, mpg_marks, frames, dv_cuts, fps):
    fd = 1.0 / fps
    cuts = cut_frames(frames)
    rows = []
    for number, ((dv_mark, title), (mpg_mark, _)) in enumerate(zip(dv_marks, mpg_marks), 1):
        row = {"chapter": number, "title": title, "dv_mark": dv_mark, "from": mpg_mark}
        # A first chapter at the DV's start names the tape's start, wherever
        # the seed's translation of second zero landed it.
        if mpg_mark <= 1.5 * fd or (number == 1 and dv_mark <= 1.5 * fd):
            row.update(method="start", mark=0.0, resolved=True)
            rows.append(row)
            continue
        dv_cut = dv_cuts.at(dv_mark)
        if dv_cut is None:
            row.update(method="offset", resolved=False)
            rows.append(row)
            continue
        dv_frame = round(dv_cut * fps)
        guess = frame_at(frames, mpg_mark) - dv_frame
        offsets = match_offset(frames, cuts, dv_frame, guess)
        if not offsets:
            row.update(method="offset", resolved=False, dv_cut=dv_cut,
                       note=f"DV cut at {dv_cut:.3f}s has no MPG cut within "
                            f"{SEARCH_FRAMES} frames of the seeded position")
            rows.append(row)
            continue
        offset = offsets[0]
        if len(offsets) > 1:
            # Several cuts within reach: two scenes changing close together,
            # or inserted frames making two cuts of one. The nearest to the
            # seed's guess is not the likeliest, the one showing the DV's
            # pictures is.
            scored = sorted(((picture_score_at(dv, dv_cut, mpg, frames[dv_frame + o][0], fps), o)
                             for o in offsets), key=lambda x: (-x[0], abs(x[1] - guess)))
            row["alternatives"] = [(o, round(sc, 3)) for sc, o in scored]
            if scored[0][0] - scored[1][0] >= PICTURE_MARGIN:
                offset = scored[0][1]
        index = dv_frame + offset
        row.update(method="cut", resolved=True, dv_cut=dv_cut, dv_frame=dv_frame,
                   mpg_frame=index, mpg_cut=frames[index][0], offset_frames=offset,
                   mark=frames[index][0])
        rows.append(row)

    # The cut placements are checked against the pictures before anything is
    # derived from them: an offset carried from a wrong cut is wrong twice.
    verify_pictures(rows, dv, mpg, frames, fps, cuts, only="cut")

    # Offsets for the marks the picture could not place. The cuts between the
    # nearest placed chapters say where the offset holds and where it steps.
    placed = [(r["dv_mark"], r["offset_frames"]) for r in rows
              if r["method"] == "cut" and r.get("resolved")]
    for row in rows:
        if row["method"] != "offset" or row["resolved"]:
            continue
        t = row["dv_mark"]
        before = [p for p in placed if p[0] < t]
        after = [p for p in placed if p[0] > t]
        if not before and not after:
            row["note"] = "no chapter on a cut anywhere in this set to measure an offset from"
            continue
        lo = before[-1] if before else None
        hi = after[0] if after else None
        if lo and hi and lo[1] == hi[1]:
            resolve(row, lo[1], frames, fps,
                    f"cut chapters at {lo[0]:.3f}s and {hi[0]:.3f}s both give {lo[1]:+d}")
            continue
        # Walk the DV cuts between the neighbours and match each to the MPG at
        # the offsets in play, to find which side of the step the mark is on.
        start = lo[0] if lo else max(0.0, t - 600.0)
        end = hi[0] if hi else t + 600.0
        known = sorted({p[1] for p in (lo, hi) if p})
        guess = known[0] if len(known) == 1 else None
        matched = []
        for dv_cut in dv_cuts.between(start, end):
            dv_frame = round(dv_cut * fps)
            centre = guess if guess is not None else (known[0] + known[-1]) // 2
            span = SEARCH_FRAMES if guess is not None else abs(known[-1] - known[0]) // 2 + 2
            offsets = match_offset(frames, cuts, dv_frame, centre, span)
            if not offsets:
                continue
            # Busy footage can offer a cut at several offsets by coincidence;
            # one already measured either side of this stretch is the likelier.
            familiar = [o for o in offsets if o in known]
            matched.append((dv_cut, familiar[0] if familiar else offsets[0]))
        row["matched_cuts"] = [(round(c, 6), o) for c, o in matched]
        left = [m for m in matched if m[0] < t]
        right = [m for m in matched if m[0] > t]
        left_offset = left[-1][1] if left else (lo[1] if lo else None)
        right_offset = right[0][1] if right else (hi[1] if hi else None)
        if left_offset is not None and right_offset is not None and left_offset == right_offset:
            resolve(row, left_offset, frames, fps,
                    f"cuts at {(left[-1][0] if left else lo[0]):.3f}s and "
                    f"{(right[0][0] if right else hi[0]):.3f}s both give {left_offset:+d}")
        elif left_offset is not None and right_offset is None:
            resolve(row, left_offset, frames, fps,
                    f"last measured offset before it, {left_offset:+d} at "
                    f"{(left[-1][0] if left else lo[0]):.3f}s, with nothing after to contradict it", sides=1)
        elif right_offset is not None and left_offset is None:
            resolve(row, right_offset, frames, fps,
                    f"first measured offset after it, {right_offset:+d} at "
                    f"{(right[0][0] if right else hi[0]):.3f}s, with nothing before to contradict it", sides=1)
        else:
            row["candidates"] = [
                {"offset_frames": o, "mark": mark_for(frames, t, o, fps)}
                for o in sorted({left_offset, right_offset})]
            row["note"] = (f"offset steps from {left_offset:+d} to {right_offset:+d} "
                           f"between the cuts either side of this mark; no cut between "
                           f"them to say which side it is on")
    verify_pictures(rows, dv, mpg, frames, fps, cuts, only="offset")
    return rows


# The picture has the last word. A placed mark whose DV pictures correlate
# best with a different MPG frame is contradicted and goes to review; an
# unresolved mark whose candidates the picture can tell apart is resolved.
# The margin is between the best score and the best two or more frames away:
# within a frame the cut logic is the finer instrument, and in slow footage
# adjacent frames score alike without meaning anything is wrong. A flat curve
# still says something when it is high: the same scene, at a place where the
# two captures differ in quality -- a dropout one of them repaired, typically,
# which is also where offsets step. Below SAME_SCENE the picture says nothing.
PICTURE_MARGIN = 0.10
SAME_SCENE = 0.45


def verify_pictures(rows, dv, mpg, frames, fps, cuts, only):
    for row in rows:
        if row["method"] == "start":
            row["confidence"] = "high"
            continue
        if row["method"] != only:
            continue
        if row.get("resolved"):
            result = picture_match(dv, row["dv_mark"], mpg, row["mark"], fps)
            if result is None:
                row["picture"] = "unavailable"
                row["confidence"] = "low"
                continue
            off, best, runner = result
            row["picture"] = {"best_offset": off, "score": round(best, 3),
                              "runner_up": round(runner, 3)}
            # What the picture adds depends on what the placement already
            # rests on. A cut match is one frame's evidence, so the picture
            # carries it; an offset measured from cuts on both sides is
            # already well founded, and a picture that merely cannot see
            # (static scene) does not weaken it.
            two_sided = row["method"] == "offset" and row.get("sides") == 2
            if best - runner < PICTURE_MARGIN:
                if best >= SAME_SCENE:
                    row["picture"]["verdict"] = "consistent"
                    row["confidence"] = "high" if two_sided else "medium"
                else:
                    row["picture"]["verdict"] = "indistinct"
                    row["confidence"] = "medium" if two_sided else "low"
            elif abs(off) <= 1:
                row["picture"]["verdict"] = "confirmed"
                row["confidence"] = "high"
            elif row["method"] == "offset":
                # A non-cut mark has no cut to be on; where the pictures put
                # it is where it goes.
                row.update(offset_frames=row["offset_frames"] + off,
                           mpg_frame=row["mpg_frame"] + off,
                           mark=frames[row["mpg_frame"] + off][0],
                           basis=f"the picture, {off:+d} frames from the offset the cuts gave "
                                 f"(correlation {best:.2f} vs {runner:.2f} elsewhere)")
                row["picture"].update(verdict="corrected", moved_frames=off)
                row["confidence"] = "medium"
            elif row["method"] == "cut" and (row["mpg_frame"] + off) in cuts:
                # The pictures say another cut nearby is the one: two cuts of
                # one transition, and the seed's guess favoured the wrong one.
                index = row["mpg_frame"] + off
                row.update(mpg_frame=index, mpg_cut=frames[index][0], mark=frames[index][0],
                           offset_frames=row["offset_frames"] + off)
                row["picture"].update(verdict="corrected", moved_frames=off)
                row["confidence"] = "medium"
            else:
                row["picture"]["verdict"] = "contradicted"
                row["confidence"] = "low"
                row["resolved"] = False
                row["note"] = (f"the picture puts this mark {off:+d} frames from where the "
                               f"{row['method']} placed it (correlation {best:.2f} vs "
                               f"{runner:.2f} elsewhere)")
                row["candidates"] = [{"offset_frames": row.get("offset_frames"),
                                      "mark": row["mark"]},
                                     {"offset_frames": (row.get("offset_frames") or 0) + off,
                                      "mark": mark_for(frames, row["dv_mark"],
                                                       (row.get("offset_frames") or 0) + off, fps)}]
        elif row.get("candidates"):
            scored = []
            for candidate in row["candidates"]:
                result = picture_match(dv, row["dv_mark"], mpg, candidate["mark"], fps, reach=2)
                if result is None:
                    continue
                off, best, _ = result
                scored.append((best if off == 0 else 0.0, candidate))
            if len(scored) == len(row["candidates"]) and scored:
                scored.sort(key=lambda x: -x[0])
                if len(scored) == 1 or scored[0][0] - scored[1][0] >= PICTURE_MARGIN:
                    chosen = scored[0][1]
                    resolve(row, chosen["offset_frames"], frames, fps,
                            f"the picture: correlation {scored[0][0]:.2f} at {chosen['offset_frames']:+d}"
                            + (f" vs {scored[1][0]:.2f} at {scored[1][1]['offset_frames']:+d}"
                               if len(scored) > 1 else ""))
                    row["picture"] = {"verdict": "decided",
                                      "scores": [(c["offset_frames"], round(sc, 3)) for sc, c in scored]}
                    row["confidence"] = "medium"
                else:
                    row["picture"] = {"verdict": "indistinct",
                                      "scores": [(c["offset_frames"], round(sc, 3)) for sc, c in scored]}


def mark_for(frames, dv_secs, offset, fps):
    index = round(dv_secs * fps) + offset
    index = max(0, min(len(frames) - 1, index))
    return frames[index][0]


def resolve(row, offset, frames, fps, basis, sides=2):
    index = round(row["dv_mark"] * fps) + offset
    if not 0 <= index < len(frames):
        row["note"] = f"offset {offset:+d} puts the mark outside the MPG"
        return
    row.update(resolved=True, offset_frames=offset, mpg_frame=index,
               mark=frames[index][0], basis=basis, sides=sides)


# --- Reporting and writing --------------------------------------------------

def print_plan(mpg, rows, fps):
    print(f"{mpg}   {len(rows)} chapters at {fps:.6f} fps")
    print(f"{'ch':>4} {'from':>13} {'to':>13} {'move':>7} {'offset':>7}  method  picture       title")
    moved = 0
    for row in rows:
        if row.get("resolved"):
            to = row["mark"]
            move = (to - row["from"]) * fps
            changed = "" if abs(move) < 1e-6 else " *"
            moved += bool(changed)
            offset = f"{row['offset_frames']:+d}" if "offset_frames" in row else ""
            picture = row.get("picture")
            verdict = picture.get("verdict", "") if isinstance(picture, dict) else (picture or "")
            print(f"{row['chapter']:>4} {retime.hms(row['from']):>13} {retime.hms(to):>13} "
                  f"{move:+7.2f} {offset:>7}  {row['method']:<7} {verdict:<11}{changed}  {row['title'][:32]}")
        else:
            print(f"{row['chapter']:>4} {retime.hms(row['from']):>13} {'?':>13} "
                  f"{'':>7} {'':>7}  {'REVIEW':<7} {'':<11}   {row['title'][:32]}")
    unresolved = [r for r in rows if not r.get("resolved")]
    low = [r["chapter"] for r in rows if r.get("resolved") and r.get("confidence") == "low"]
    print(f"\n{moved} of {len(rows)} marks would move; {len(unresolved)} left for review"
          + (f"; {len(low)} placed at low confidence (chapters {low}), which the audit "
             f"lists for a look" if low else ""))
    for row in unresolved:
        print(f"  chapter {row['chapter']}: {row.get('note', 'unplaced')}")
        for candidate in row.get("candidates", []):
            print(f"      offset {candidate['offset_frames']:+d} -> {retime.hms(candidate['mark'])}")


def check_order(rows, frames):
    problems = []
    marks = [(r["chapter"], r["mark"]) for r in rows if r.get("resolved")]
    for (a_number, a), (b_number, b) in zip(marks, marks[1:]):
        if b <= a:
            problems.append(f"chapter {b_number} would not advance past chapter {a_number}")
    for number, mark in marks:
        if mark > frames[-1][0]:
            problems.append(f"chapter {number} would land past the end of the MPG")
    return problems


def write_outputs(args, annotations, raw_path, txt_path, rows, record, mpg, dv, dv_source, fps):
    stamp = datetime.datetime.now().strftime("%Y%m%d")
    for path in (raw_path, txt_path):
        if os.path.isfile(path):
            backup = f"{path}.pre_{args.reason}_{stamp}.bak"
            if os.path.exists(backup):
                sys.exit(f"[ERROR] backup already exists: {backup}\n"
                         f"        use a different --reason rather than overwriting it")
            shutil.copy2(path, backup)
            print(f"[INFO] backed up {os.path.basename(path)} -> {os.path.basename(backup)}")

    header, raw_rows = retime.read_raw(raw_path)
    new_rows = []
    for row, raw in zip(rows, raw_rows):
        secs = row["mark"] if row.get("resolved") else raw[0]
        new_rows.append([secs, raw[1], raw[2], raw[3]])
    retime.write_set(raw_path, txt_path, header, new_rows)
    print(f"[INFO] wrote {raw_path} and {txt_path}")

    placement = {
        "version": 1,
        "placed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "placed_by": f"{os.path.basename(__file__)} {__version__}",
        "mpg_file": mpg, "dv_media": dv, "dv_chapters_source": dv_source,
        "fps": fps,
        "container_start": cut_scan.container_start(mpg),
        "frame_origin": cut_scan.frame_origin(mpg),
        "cut_score": CUT_SCORE,
        "chapters": rows,
    }
    path = os.path.join(annotations, "chapter_placement.json")
    retime.publish(path, json.dumps(placement, indent=2) + "\n")
    print(f"[INFO] wrote {path}")

    unresolved = [r["chapter"] for r in rows if not r.get("resolved")]
    record["placed_at"] = placement["placed_at"]
    record["placement"] = "measured cuts (place_mpg_chapters.py)"
    # The batch encodes only REVIEWED chapters; a set with a mark still to be
    # placed by eye is not one. The status the record had before placement
    # is kept so a later, fully resolved placement can hand it back.
    record.setdefault("review_status_before_placement", record.get("review_status"))
    if unresolved:
        record["review_status"] = "PLACED-UNRESOLVED"
        record["unresolved_chapters"] = unresolved
    else:
        record["review_status"] = record["review_status_before_placement"]
        record.pop("unresolved_chapters", None)
    record_path = os.path.join(annotations, "chapter_seed_record.json")
    retime.publish(record_path, json.dumps(record, indent=2) + "\n")
    print(f"[INFO] updated {record_path}"
          + (f" (review_status PLACED-UNRESOLVED: chapters {unresolved})" if unresolved else ""))


# --- Main ---------------------------------------------------------------------

def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(__file__),
        description="Place a DVD MPG's chapter marks exactly, from measured cuts.",
        epilog="Nothing is written without --apply.")
    parser.add_argument("mpg", help="the MPG whose <stem>.annotations/ holds the seeded chapters")
    parser.add_argument("--dv", metavar="FILE",
                        help="the DV capture (default: found beside the DV chapters the "
                             "seed record names)")
    parser.add_argument("--cache", metavar="DIR",
                        help="keep the MPG's frame scan here, so a plan and its apply "
                             "share one decode")
    parser.add_argument("--scan-only", action="store_true",
                        help="make the MPG's and DV's scans in --cache and stop; for "
                             "filling a cache ahead of time, several files at once")
    parser.add_argument("--reason", default="place", metavar="LABEL",
                        help="word used in the backup filenames (default: place)")
    parser.add_argument("--apply", action="store_true",
                        help="write the changes; without it, only the plan is printed")
    parser.add_argument("-V", "--version", action="version",
                        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args(argv)


def main(argv=None):
    try:
        return run(argv)
    except (PlacementError, cut_scan.CutScanError) as exc:
        sys.exit(f"[ERROR] {exc}")


def run(argv=None):
    args = parse_args(argv)
    missing = [command for command in REQUIRED_TOOLS if shutil.which(command) is None]
    if missing:
        sys.exit(f"[ERROR] not found: {', '.join(missing)} (sudo apt install ffmpeg)")
    mpg = os.path.abspath(args.mpg)
    if not os.path.isfile(mpg):
        sys.exit(f"[ERROR] MPG not found: {mpg}")
    stem, _ = os.path.splitext(mpg)
    annotations = stem + ".annotations"
    raw_path = os.path.join(annotations, "chapters_raw.tsv")
    txt_path = os.path.join(annotations, "chapters.txt")
    record_path = os.path.join(annotations, "chapter_seed_record.json")
    for path in (raw_path, record_path):
        if not os.path.isfile(path):
            sys.exit(f"[ERROR] missing: {path}")
    with open(record_path, encoding="utf-8") as handle:
        record = json.load(handle)
    dv_source = record.get("dv_chapters_source", "")
    if not os.path.isfile(dv_source):
        sys.exit(f"[ERROR] the seed record's DV chapters are missing: {dv_source}")
    dv = os.path.abspath(args.dv) if args.dv else source_media(dv_source)
    if not os.path.isfile(dv):
        sys.exit(f"[ERROR] DV not found: {dv}")

    dv_marks = read_marks(dv_source)
    span = record.get("dv_span_secs")
    if span:
        start, end = map(float, span)
        dv_marks = [(secs, title) for secs, title in dv_marks if start - 0.050 <= secs < end]
    mpg_marks = read_marks(raw_path)
    if len(dv_marks) != len(mpg_marks):
        sys.exit(f"[ERROR] chapter count differs: DV {len(dv_marks)}, MPG {len(mpg_marks)}")
    for number, ((_, dv_title), (_, mpg_title)) in enumerate(zip(dv_marks, mpg_marks), 1):
        if dv_title != mpg_title:
            sys.exit(f"[ERROR] chapter {number} title differs: {dv_title!r} != {mpg_title!r}")

    mpg_rate = cut_scan.frame_rate(mpg)
    dv_rate = cut_scan.frame_rate(dv)
    if mpg_rate[0] * dv_rate[1] != dv_rate[0] * mpg_rate[1]:
        sys.exit(f"[ERROR] frame rates differ: MPG {mpg_rate}, DV {dv_rate}; "
                 f"a whole-frame offset needs one rate")
    fps = mpg_rate[0] / mpg_rate[1]

    if args.scan_only and not args.cache:
        sys.exit("[ERROR] --scan-only needs --cache DIR to put the scans in")
    for media in (mpg, dv):
        print(f"[INFO] scanning {os.path.basename(media)} for its frames and cuts"
              + (" (cached)" if args.cache else ""))
    frames = scan_frames(mpg, args.cache)
    dv_cuts = DvCuts(scan_frames(dv, args.cache), fps)
    if args.scan_only:
        print(f"[INFO] scans in {args.cache}: {os.path.basename(mpg)} ({len(frames)} frames), "
              f"{os.path.basename(dv)} ({len(dv_cuts.frames)} frames)")
        return 0
    rows = place(args, mpg, dv, dv_marks, mpg_marks, frames, dv_cuts, fps)
    print_plan(mpg, rows, fps)
    problems = check_order(rows, frames)
    for problem in problems:
        print(f"[ERROR] {problem}", file=sys.stderr)
    if problems:
        return 1
    if not args.apply:
        print("Plan only. Re-run with --apply to write it.")
        return 0
    write_outputs(args, annotations, raw_path, txt_path, rows, record, mpg, dv, dv_source, fps)
    print("[INFO] the media itself is unchanged; audit with audit_translated_chapter_cuts.py")
    return 0


if __name__ == "__main__":
    sys.exit(main())
