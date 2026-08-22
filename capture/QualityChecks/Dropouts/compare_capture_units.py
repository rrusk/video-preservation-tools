#!/usr/bin/env python3
"""
compare_capture_units.py - Compare two captures of the same tape moment by
    moment, by eye: at every dropout the detector found in either capture,
    is the first capture damaged there, the second, both (the tape) or
    neither (a false alarm)?

Two playbacks of one tape share the tape's own damage and differ by their
own: a camcorder that adds dropouts of its own shows them where the other
capture is clean. The detector cannot tell these apart -- most of what it
flags is the picture itself -- so every moment it flags in either capture is
put in front of the reviewer: the two captures' frames at that moment side by
side, and the frames around it, one capture above the other. The verdicts
are kept in reviews.tsv, each with the events of the moment it was given on,
and summed up per capture in REPORT.md. A rebuild keeps a verdict on the
moment with exactly those events, whatever it is now named; one whose moment
was split, merged or changed is moved to reviews_detached.tsv, with why.
The moments and the verdicts are written as one change (commit.json names
it while it is under way); one interrupted is finished before anything --
the build, the page, the report -- reads them. DIR/.lock is held, across
processes, while anything reads or writes the two together -- the page's
reads and saves, a build's change (only once its matching is done), a
redraw's -- so the page never shows the moments of one build with the
verdicts of another. Each build or redraw draws a tape's stills in a folder
of its own, stills/<tape>/<version>, which its moments name; a still once
drawn is never drawn over, and the folder a change replaced is removed only
after it is in. A verdict sent from a page loaded before a rebuild or redraw
changed its moment or its stills is refused: the page is to be reloaded.

The directory DIR holds pairs.tsv (tape, label_a, dv_a, label_b, dv_b: the
two captures of each tape, raw NTSC DV, and what to call each; and, optionally,
mask_bottom: how many rows at the bottom of the picture are the tape's
head-switching noise, events wholly within which are left out -- a tape whose
band is taller than the rows the detector leaves out otherwise floods the
review with it) and scans/,
the full detection scan of every capture as scans/<capture stem>.scan.json
(detect_dropouts.py --events-json). `build` places capture B against
capture A by matching pictures (every ANCHOR_EVERY seconds, where a capture
lost frames between two of those where the loss is, then exactly around each
moment; one no match places exactly is placed by the loss's side, and the
page says so), puts the events of both on A's frame numbers, groups
those that fall within SAME_MOMENT frames of each other into one moment,
and writes the stills and items.json. `serve` is the review page. `report`
writes REPORT.md from the verdicts.

Usage:
    compare_capture_units.py build  --dir DIR [--tape TAPE] [--jobs N]
    compare_capture_units.py redraw --dir DIR [--tape TAPE] [--jobs N]
    compare_capture_units.py serve  --dir DIR [--port N] [--no-open]
    compare_capture_units.py report --dir DIR

The page: the moment's two frames side by side (capture A left, B right),
or the frames around it (A above, B below), fit or zoomed; the verdict
buttons, or keys 1-5: damaged in A only, in B only, in both (the tape),
in neither (a false alarm), can't tell; a note; previous/next (left/right),
next not reviewed (u), the view (s), the zoom (z), a position to go to
(click the counter, or g). Most moments are false alarms, so a moment with
no verdict is shown as one, and stepping past it (previous or next) records
it so, as the decisions page records ignore; a jump (first, a position, next
not reviewed) decides nothing. Moments only in the overscan (the first
OVERSCAN_ROWS lines, which a television does not show) are not put to the
reviewer, nor drawn: one line on the page and in REPORT.md gives the
detector's counts of them, flagged in A only, B only and both. The list
is made when its tape and filter are chosen and holds still while it is
worked through. Ctrl-C in the terminal stops the page.
"""
from __future__ import annotations

import argparse
import contextlib
import csv
import fcntl
import io
import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import threading
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

__version__ = "1.0.0"

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

FPS = 30000 / 1001
FRAME_BYTES = 120000            # a raw NTSC DV frame
W, H = 720, 480
SAME_MOMENT = 2                 # events this many frames apart, or closer, are one moment
MOMENT_SPAN = 15                # but a moment is cut after this many frames, so a dense stretch stays reviewable
AROUND = 3                      # frames either side shown in the "frames around" view
ANCHOR_EVERY = 30.0             # seconds between the pictures matched across the whole tape
FIRST_REACH = 60.0              # seconds either way the first match is searched
ANCHOR_REACH = 45               # frames either way each later match is searched, from the one before
RUN = 15                        # frames in a run of pictures matched
CONTEXT_GAP = 4                 # frames left clear either side of a moment when it is placed exactly
MOMENT_REACH = 3                # frames either way of the anchors' offset a moment's placement is searched
JUMP_JUNK = 0.3                 # a frame this unlike B at both offsets either side of a loss of frames is
                                # damaged or blank in a capture: it says nothing about where the loss is
FLAT = 4.0                      # a run of thumbnails with less spread than this is a blank: nothing to match
CLEAR = 0.8                     # the best match must beat any other offset (not beside it) by this factor
OVERSCAN_ROWS = 8               # a line event wholly within the first rows is in the overscan
VERDICTS = ("a", "b", "both", "neither", "unsure")
REVIEWS = "reviews.tsv"
REVIEWS_DETACHED = "reviews_detached.tsv"      # verdicts whose moment a rebuild split, merged or changed
REVIEW_COLUMNS = ["key", "tape", "verdict", "note", "reviewed_at", "events"]
DETACHED_COLUMNS = REVIEW_COLUMNS + ["detached_at", "why"]
COMMIT = "commit.json"              # files staged together and not yet all in place (commit, recover)
DIR_LOCK = ".lock"                  # held while the moments and verdicts are read or written together (locked)
_LOCK = threading.RLock()           # this process's threads: one at a time takes DIR_LOCK
_HELD: set[str] = set()             # the directories whose DIR_LOCK this process holds
DEFAULT_PORT = 38472


def say(*args) -> None:
    """A line of the build's progress, written at once: piped through tee, a
    buffered line would appear only when the build ends."""
    print(*args, flush=True)


def hms(frame: float) -> str:
    secs = frame / FPS
    return f"{int(secs // 3600):02d}:{int(secs % 3600 // 60):02d}:{secs % 60:06.3f}"


# ---------------------------------------------------------------- reading

TAPE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.+-]*")     # a folder name under stills/: no path, not "." or ".."
STILLS_VERSION = re.compile(r"\d{8}T\d{6}Z-[0-9a-f]{6}")   # a build's or redraw's own folder of a tape's stills


def read_pairs(d: str) -> list[dict]:
    """pairs.tsv's rows, each tape a plain name: it names the tape's folder
    under stills/, from which a build removes the stills it replaced."""
    with open(os.path.join(d, "pairs.tsv"), encoding="utf-8") as fh:
        rows = [r for r in csv.DictReader((l for l in fh if not l.startswith("#")), delimiter="\t")]
    for r in rows:
        if not TAPE_NAME.fullmatch(r.get("tape") or ""):
            raise SystemExit(f"[ERROR] pairs.tsv: tape {r.get('tape')!r} is not a plain name (letters, digits and "
                             f"_ . + -, starting with a letter or digit): it names a folder under stills/")
    return rows


def stills_dir(d: str, tape: str) -> str:
    """The tape's folder of stills, made if need be: DIR/stills/<tape> and
    nowhere else, however `tape` is spelled or linked."""
    base = os.path.realpath(os.path.join(d, "stills"))
    path = os.path.realpath(os.path.join(base, tape))
    if not TAPE_NAME.fullmatch(tape) or os.path.dirname(path) != base:
        raise SystemExit(f"[ERROR] the stills of tape {tape!r} would not be in {base}")
    os.makedirs(path, exist_ok=True)
    return path


def new_version() -> str:
    """A name for the folder one build or redraw draws a tape's stills in."""
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + secrets.token_hex(3)


def still_path(item: dict, which: str) -> str:
    """A moment's still (`which`: "pair" or "around") under stills/: in the
    folder of the build or redraw that drew it, never drawn over; a moment
    of a build before these folders has its stills in the tape's own."""
    return "/".join(x for x in (item["tape"], item.get("stills") or "", item[which]) if x)


def drop_stills(d: str, tapes, replaced: set[tuple[str, str]], log=say) -> None:
    """With DIR held, the change that uses them in: of `tapes`, remove each
    folder of stills `replaced` names (tape, version) that no moment of
    items.json uses -- those its moments used before, and those drawn for
    one that did not go in -- and the stills of the layout before folders,
    once no moment uses that. A folder of stills nothing names is left, and
    said: another build may be drawing it."""
    with locked(d):
        recover(d)
        items = []
        if os.path.exists(os.path.join(d, "items.json")):
            with open(os.path.join(d, "items.json"), encoding="utf-8") as fh:
                items = json.load(fh)
        for tape in tapes:
            folder = stills_dir(d, tape)
            used = {i.get("stills") or "" for i in items if i["tape"] == tape}
            for name in sorted(os.listdir(folder)):
                path = os.path.join(folder, name)
                try:
                    if os.path.isfile(path) and "" not in used:
                        os.remove(path)
                    elif os.path.isdir(path) and STILLS_VERSION.fullmatch(name) and name not in used:
                        if (tape, name) in replaced:
                            shutil.rmtree(path)
                        else:
                            log(f"[NOTE] {path}: no moment uses these stills -- left by a build or redraw that did "
                                f"not finish, or drawn by one still running; remove it when none is")
                except OSError as exc:
                    log(f"[WARN] {path}: no moment uses it, and it could not be removed: {exc}")


def stem(dv: str) -> str:
    return os.path.basename(dv)[:-3] if dv.endswith(".dv") else os.path.basename(dv)


def scan_events(path: str) -> list[dict]:
    """A scan's events, each with its first frame, frame count, kind and
    rows (a (first, last) pair, or None for a whole-frame event). A band
    event names its band, not its rows: they are the rows the row-band pass
    measured it on (judge_dropouts.band_rows_of)."""
    import judge_dropouts as judge
    with open(path, encoding="utf-8") as fh:
        rec = json.load(fh)
    out = []
    for e in rec.get("events", []):
        f = e.get("start_frame")
        f = int(f) if f is not None else round(float(e["start_secs"]) * FPS)
        rows = e.get("rows")
        if not rows and e.get("type") == "band" and e.get("hot_band") is not None and e.get("n_bands"):
            rows = judge.band_rows_of(e["hot_band"], e["n_bands"], H, rec.get("row_crop_bottom"))
        out.append({"frame": f, "frames": max(1, int(e.get("frame_count") or 1)), "type": e.get("type", "?"),
                    "rows": (int(rows[0]), int(rows[1])) if rows else None, "field": e.get("field") or ""})
    return out


def frame_count(dv: str) -> int:
    return os.path.getsize(dv) // FRAME_BYTES


def rgb_frames(dv: str, first: int, count: int) -> list:
    """Frames first .. first+count-1 of a raw DV file as (H, W, 3) arrays,
    None for each frame outside the file or that does not decode."""
    import numpy as np
    total = frame_count(dv)
    lo, hi = max(first, 0), min(first + count, total)
    got = []
    if hi > lo:
        raw = subprocess.run(["bash", "-o", "pipefail", "-c",
                              f"dd if={shlex.quote(dv)} bs={FRAME_BYTES} skip={lo} count={hi - lo} status=none | "
                              f"ffmpeg -nostdin -v quiet -i - -pix_fmt rgb24 -f rawvideo -"],
                             capture_output=True).stdout
        size = W * H * 3
        got = [np.frombuffer(raw[k * size:(k + 1) * size], np.uint8).reshape(H, W, 3)
               for k in range(len(raw) // size)]
    out = []
    for f in range(first, first + count):
        k = f - lo
        out.append(got[k] if lo <= f < hi and 0 <= k < len(got) else None)
    return out


THUMB = (16, 12)                # the thumbnail a moment is matched by, as the DVD comparison's


def thumbs(dv: str, first: int, count: int):
    """((count, n) thumbnails of consecutive frames, each scaled to zero mean
    and unit spread so two playbacks' differing levels do not decide a
    match -- fewer at either end of the file; the run's spread before that,
    which tells a blank). Decoded here, with no cache shared between the
    threads that place moments at once."""
    import numpy as np
    n = THUMB[0] * THUMB[1]
    lo, hi = max(first, 0), min(first + count, frame_count(dv))
    if hi <= lo:
        return np.zeros((0, n)), 0.0
    raw = subprocess.run(["bash", "-o", "pipefail", "-c",
                          f"dd if={shlex.quote(dv)} bs={FRAME_BYTES} skip={lo} count={hi - lo} status=none | "
                          f"ffmpeg -nostdin -v quiet -i - -vf scale={THUMB[0]}:{THUMB[1]} -pix_fmt gray -f rawvideo -"],
                         capture_output=True).stdout
    a = np.frombuffer(raw, np.uint8)
    t = a[:len(a) // n * n].reshape(-1, n).astype(float)
    if not len(t):
        return t, 0.0
    spread = float(t.std())
    t = t - t.mean(axis=1, keepdims=True)
    return t / np.maximum(t.std(axis=1, keepdims=True), 1.0), spread


# ---------------------------------------------------------------- placing B against A

def best_offset(dv_a: str, dv_b: str, runs: list[tuple[int, int]], guess: int, reach: int):
    """The offset o (B's frame = A's frame + o) within guess +- reach at
    which B's pictures best match A's over `runs` ((first, count) of A),
    blank runs left out: (o, its score, the best score of any offset not
    beside it), or None when there is nothing to match."""
    import numpy as np
    usable = []
    for first, count in runs:
        if first < 0:
            continue
        t, spread = thumbs(dv_a, first, count)
        if len(t) == count and spread >= FLAT:
            usable.append((first, t))
    if not usable:
        return None
    b0 = max(0, min(f for f, _ in usable) + guess - reach)
    b1 = max(f + len(t) for f, t in usable) + guess + reach
    tb, _ = thumbs(dv_b, b0, b1 - b0)
    scores = {}
    for o in range(guess - reach, guess + reach + 1):
        total = []
        for first, t in usable:
            s = first + o - b0
            if s < 0 or s + len(t) > len(tb):
                break
            total.append(float(np.abs(tb[s:s + len(t)] - t).mean()))
        else:
            scores[o] = sum(total) / len(total)
    if not scores:
        return None
    best = min(scores, key=scores.get)
    rival = min((v for o, v in scores.items() if abs(o - best) > 1), default=float("inf"))
    return best, scores[best], rival


def anchors(dv_a: str, dv_b: str, log=say) -> list[dict]:
    """B placed against A every ANCHOR_EVERY seconds along A: [{a, offset,
    score, rival}], each searched from the one before (the first, and any
    after a match that was not clear, over FIRST_REACH seconds)."""
    n_a, step, run = frame_count(dv_a), round(ANCHOR_EVERY * FPS), RUN
    out, guess, reach = [], 0, round(FIRST_REACH * FPS)
    for a in range(step // 2, n_a - run, step):
        m = best_offset(dv_a, dv_b, [(a, run), (a + run * 3, run)], guess, reach)
        if m is None:
            continue
        o, score, rival = m
        if score > CLEAR * rival and reach < round(FIRST_REACH * FPS):
            m = best_offset(dv_a, dv_b, [(a, run), (a + run * 3, run)], guess, round(FIRST_REACH * FPS))
            if m is None:
                continue
            o, score, rival = m
        clear = score <= CLEAR * rival
        out.append({"a": a, "offset": o, "score": round(score, 4), "rival": round(rival, 4), "clear": clear})
        if clear:
            guess, reach = o, ANCHOR_REACH
        else:
            reach = round(FIRST_REACH * FPS)
    log(f"    {len(out)} anchors, {sum(1 for x in out if x['clear'])} clear; offsets "
        f"{sorted({x['offset'] for x in out if x['clear']})[:12]}")
    return out


def anchor_offset(anch: list[dict], a: int) -> int:
    """The clear anchors' offset at A's frame a: the nearest one's."""
    clear = [x for x in anch if x["clear"]] or anch
    return min(clear, key=lambda x: abs(x["a"] - a))["offset"] if clear else 0


def anchor_window(anch: list[dict], a: int, jumped: list[dict] = ()) -> tuple[int, int]:
    """(guess, reach) for placing a moment at A's frame a: the nearest clear
    anchor's offset -- or, between two whose offsets differ (`jumped`), the
    offset of the side of the loss the moment is on -- searched far enough
    to take in the clear anchors either side."""
    clear = [x for x in anch if x["clear"]] or anch
    if not clear:
        return 0, MOMENT_REACH
    before = [x["offset"] for x in clear if x["a"] <= a][-1:]
    after = [x["offset"] for x in clear if x["a"] > a][:1]
    guess = anchor_offset(anch, a)
    for j in jumped:
        if j["a1"] <= a < j["a2"]:
            guess = j["o1"] if a < j["at"] else j["o2"]
    return guess, MOMENT_REACH + max(abs(o - guess) for o in before + after + [guess])


def jumps(dv_a: str, dv_b: str, anch: list[dict]) -> list[dict]:
    """Each stretch between two clear anchors whose offsets differ by more
    than a frame or two -- one capture lost frames in it -- with where:
    [{a1, o1, a2, o2, at, lo, hi}], `at` the first A frame taken to be at
    o2, somewhere from lo to hi (locate_jump)."""
    clear = [x for x in anch if x["clear"]]
    out = []
    for x, y in zip(clear, clear[1:]):
        if abs(x["offset"] - y["offset"]) > 2:
            at, lo, hi = locate_jump(dv_a, dv_b, x["a"], x["offset"], y["a"], y["offset"])
            out.append({"a1": x["a"], "o1": x["offset"], "a2": y["a"], "o2": y["offset"], "at": at, "lo": lo, "hi": hi})
    return out


def locate_jump(dv_a: str, dv_b: str, a1: int, o1: int, a2: int, o2: int) -> tuple[int, int, int]:
    """(at, lo, hi): the first A frame between anchors at a1 (offset o1) and
    a2 (o2) at which B stands at o2 -- any from lo to hi, as far as the
    pictures say, `at` the middle. Each A frame votes for the offset, of the
    two (each within a frame), whose B picture is clearly the nearer its
    own; a frame unlike B at both (JUMP_JUNK), damaged or blank in a
    capture, does not vote; the change goes where the fewest votes disagree
    with it. Only the two offsets are weighed, so damage around the loss,
    which leaves no one offset a clear match, still shows which side each
    frame is on; where it leaves no frame voting, lo to hi spans it. The
    frames lost have no picture in the other capture, so lo to hi spans at
    least them."""
    import numpy as np
    ta, _ = thumbs(dv_a, a1, a2 - a1)
    # B's frames from a frame before the stretch at the lower offset to one
    # after it at the higher, read from B's first where that is later.
    lo = max(a1 + min(o1, o2) - 1, 0)
    tb, _ = thumbs(dv_b, lo, a1 + max(o1, o2) + 1 + len(ta) - lo)
    k = np.arange(len(ta))

    def nearest(o):
        d = np.full(len(ta), np.inf)
        for near in (o - 1, o, o + 1):
            j = k + a1 + near - lo
            ok = (j >= 0) & (j < len(tb))
            d[ok] = np.minimum(d[ok], np.abs(tb[j[ok]] - ta[k[ok]]).mean(axis=1))
        return d
    d1, d2 = nearest(o1), nearest(o2)
    near, far = np.minimum(d1, d2), np.maximum(d1, d2)
    vote = np.where((near <= JUMP_JUNK) & (near <= CLEAR * far), np.sign(d1 - d2), 0)    # 1: o2's side
    cost = (np.concatenate([[0], np.cumsum(vote > 0)])                       # o2's votes before the change
            + np.concatenate([np.cumsum((vote < 0)[::-1])[::-1], [0]]))      # o1's from it on
    best = np.flatnonzero(cost == cost.min())
    return a1 + int(best[len(best) // 2]), a1 + int(best[0]), a1 + int(best[-1])


def a_frame_for_b(anch: list[dict], b: int) -> int:
    """A's frame for B's frame b, by the anchor whose B frame is nearest."""
    clear = [x for x in anch if x["clear"]] or anch
    if not clear:
        return b
    x = min(clear, key=lambda x: abs(x["a"] + x["offset"] - b))
    return b - x["offset"]


def place_moment(dv_a: str, dv_b: str, first: int, last: int, guess: int, reach: int = MOMENT_REACH):
    """The exact offset at a moment [first, last] of A: B's pictures matched
    with A's clean runs before and after it (CONTEXT_GAP frames clear of
    it, where either capture may be damaged). (offset, clear) -- the
    anchors' offset `guess`, unclear, when nothing could be matched or the
    best match is not clear: an unclear best can be anywhere in the reach."""
    runs = [(first - CONTEXT_GAP - RUN, RUN), (last + 1 + CONTEXT_GAP, RUN)]
    m = best_offset(dv_a, dv_b, runs, guess, reach)
    if m is None:
        return guess, False
    o, score, rival = m
    return (o, True) if score <= CLEAR * rival else (guess, False)


# ---------------------------------------------------------------- moments

def group_moments(events: list[dict]) -> list[dict]:
    """Events of both captures on A's frame numbers ({"side": "a" or "b",
    "frame": on A, ...}) grouped into moments: an event within SAME_MOMENT
    frames of the moment before joins it, up to MOMENT_SPAN frames from its
    first. Each moment: first, last (A frames), events, flagged ("a", "b"
    or "both")."""
    out = []
    for e in sorted(events, key=lambda e: (e["frame"], e["side"])):
        end = e["frame"] + e["frames"] - 1
        m = out[-1] if out else None
        if m and e["frame"] <= m["last"] + SAME_MOMENT and e["frame"] - m["first"] <= MOMENT_SPAN:
            m["last"] = max(m["last"], end)
            m["events"].append(e)
        else:
            out.append({"first": e["frame"], "last": end, "events": [e]})
    for m in out:
        sides = {e["side"] for e in m["events"]}
        m["flagged"] = "both" if sides == {"a", "b"} else sides.pop()
    return out


def settle_moments(events: list[dict], place, log=say, rounds: int = 4) -> list[dict]:
    """Moments whose bounds and grouping rest on each one's exact placement.
    B's events come onto A's clock by the anchors' offset, which near frames
    one capture lost can be several frames out: grouped as they stand, one
    defect could become two moments. So the moments are grouped, each placed
    exactly (`place`: moments -> [(offset, clear)]), B's events put on A's
    clock by their moment's placement, and grouped again -- until the
    grouping no longer changes. Each moment carries "offset" and "placed"."""
    moments = group_moments(events)
    for _ in range(rounds):
        placed = place(moments)
        by_members = {}
        for m, (o, clear) in zip(moments, placed):
            for e in m["events"]:
                if e["side"] == "b":
                    e["frame"] = e["frame_own"] - o
            by_members[frozenset(id(e) for e in m["events"])] = (o, clear)
        again = group_moments([e for m in moments for e in m["events"]])
        if all(frozenset(id(e) for e in m["events"]) in by_members for m in again):
            for m in again:
                m["offset"], m["placed"] = by_members[frozenset(id(e) for e in m["events"])]
            return again
        moments = again
    log(f"[WARN] the moments still regrouped after {rounds} placements; the last grouping is kept")
    for m, (o, clear) in zip(moments, place(moments)):
        for e in m["events"]:
            if e["side"] == "b":
                e["frame"] = e["frame_own"] - o
        m["first"] = min(e["frame"] for e in m["events"])
        m["last"] = max(e["frame"] + e["frames"] - 1 for e in m["events"])
        m["offset"], m["placed"] = o, clear
    return moments


def pair_frames(events: list[dict], offset: int) -> tuple[int, int]:
    """(A's frame, B's frame) the side-by-side shows: one moment in both
    captures -- B's frame is A's plus the moment's offset -- at the frame of
    A's clock the most events flag (the earliest of equals). Each capture's
    own event may land a frame or two from the other's, so showing each at
    its own would set two different moments side by side."""
    votes: dict[int, int] = {}
    for e in events:
        f = e["frame_own"] if e["side"] == "a" else e["frame_own"] - offset
        votes[f] = votes.get(f, 0) + 1
    fa = min(votes, key=lambda f: (-votes[f], f))
    return fa, fa + offset


def describe(events: list[dict]) -> str:
    parts = []
    for e in events:
        what = e["type"]
        if e["rows"]:
            what += f" rows {e['rows'][0]}-{e['rows'][1]}"
        if e["field"]:
            what += f" ({e['field']})"
        if e["frames"] > 1:
            what += f" x{e['frames']}"
        parts.append(what)
    return "; ".join(parts)


def overscan(m: dict) -> bool:
    """Whether every event of the moment lies in the overscan's first rows,
    which a television does not show."""
    return all(e["rows"] and e["rows"][1] <= OVERSCAN_ROWS for e in m["events"])


# ---------------------------------------------------------------- stills

def _font(size: int):
    from PIL import ImageFont
    for path in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
        if os.path.exists(path):
            return ImageFont.truetype(path, size)
    return ImageFont.load_default()


LABEL_BAND = 30                 # the band above a frame its label is written in: no label covers a picture
TICK_MARGIN = 12                # the margins beside a frame its flagged rows are marked in
PAIR_GAP = 16                   # between the two frames of a pair
TILE_BAND = 20                  # the band above a frames-around tile its label is written in
TILE_GAP = 6                    # between the tiles; a flagged frame's red border lies in it


def _label(draw, xy, text, size):
    draw.text(xy, text, fill=(255, 230, 0), font=_font(size))


def _ticks(draw, x0, y0, rows_own, rows_other):
    """Marks in the margin at x0 (TICK_MARGIN wide), beside a frame whose
    top row is at y0, at the rows flagged: red where this capture flagged
    them, yellow where only the other did."""
    for rows, colour in ((rows_other, (255, 220, 0)), (rows_own, (255, 0, 0))):
        for a, b in rows:
            draw.rectangle((x0 + 2, y0 + a, x0 + TICK_MARGIN - 3, y0 + max(a, b) + 1), fill=colour)


def _save(img, path: str) -> None:
    """Write a still whole or not at all: the review page may be reading it."""
    tmp = path + ".tmp.jpg"
    img.save(tmp, quality=93)
    os.replace(tmp, path)


def write_stills(item: dict, dv_a: str, dv_b: str, labels: tuple[str, str], out_dir: str) -> None:
    """The moment's two stills: `pair` -- each capture's frame at the moment,
    A left and B right, at full size, its flagged rows marked in the margins
    beside it -- and `around` -- the frames around it, A above and B below.
    Every label is written in a band above its picture, never on it."""
    import numpy as np
    from PIL import Image, ImageDraw
    fa, fb, o = item["frame_a"], item["frame_b"], item["offset"]
    rows_a = [tuple(e["rows"]) for e in item["events"] if e["side"] == "a" and e["rows"]]
    rows_b = [tuple(e["rows"]) for e in item["events"] if e["side"] == "b" and e["rows"]]
    blank = np.zeros((H, W, 3), np.uint8)
    (pa,), (pb,) = rgb_frames(dv_a, fa, 1), rgb_frames(dv_b, fb, 1)
    side = TICK_MARGIN + W + TICK_MARGIN
    img = Image.new("RGB", (2 * side + PAIR_GAP, LABEL_BAND + H), (40, 40, 40))
    draw = ImageDraw.Draw(img)
    for x0, frame, own, other, text in ((0, pa, rows_a, rows_b, f"A: {labels[0]}  f{fa}  {hms(fa)}"),
                                        (side + PAIR_GAP, pb, rows_b, rows_a, f"B: {labels[1]}  f{fb}  {hms(fb)}")):
        img.paste(Image.fromarray(frame if frame is not None else blank), (x0 + TICK_MARGIN, LABEL_BAND))
        _ticks(draw, x0, LABEL_BAND, own, other)
        _ticks(draw, x0 + TICK_MARGIN + W, LABEL_BAND, own, other)
        _label(draw, (x0 + TICK_MARGIN, 5), text, 18)
    _save(img, os.path.join(out_dir, item["pair"]))

    first = item["first"] - AROUND
    n = item["last"] - item["first"] + 1 + 2 * AROUND
    n = min(n, MOMENT_SPAN + 1 + 2 * AROUND)
    ra, rb = rgb_frames(dv_a, first, n), rgb_frames(dv_b, first + o, n)
    tw, th = W // 2, H // 2
    cell_w, cell_h = tw + TILE_GAP, TILE_BAND + th + TILE_GAP
    sheet = Image.new("RGB", (TILE_GAP + n * cell_w, 2 * cell_h + TILE_GAP), (40, 40, 40))
    draw = ImageDraw.Draw(sheet)
    own_a = {f for e in item["events"] if e["side"] == "a" for f in range(e["frame_own"], e["frame_own"] + e["frames"])}
    own_b = {f for e in item["events"] if e["side"] == "b" for f in range(e["frame_own"], e["frame_own"] + e["frames"])}
    for row, (frames, base, own, tag) in enumerate(((ra, first, own_a, "A"), (rb, first + o, own_b, "B"))):
        for k, f in enumerate(frames):
            x, y = TILE_GAP + k * cell_w, TILE_GAP + row * cell_h
            if base + k in own:
                draw.rectangle((x - 3, y + TILE_BAND - 3, x + tw + 2, y + TILE_BAND + th + 2), fill=(255, 0, 0))
            sheet.paste(Image.fromarray(f if f is not None else blank).resize((tw, th)), (x, y + TILE_BAND))
            _label(draw, (x + 2, y + 2), f"{tag} f{base + k}", 14)
    _save(sheet, os.path.join(out_dir, item["around"]))


def redraw(d: str, only: str = "", jobs: int = 4, log=say) -> int:
    """Draw every moment's stills again from items.json, matching nothing
    again: the moments, and the verdicts keyed by them, stay as they are.
    The frames the side-by-side shows are worked out again (pair_frames).
    Each tape is drawn in a folder of its own, which its moments name only
    once all are drawn; should a build change a tape's moments meanwhile,
    the tape's new stills go and it is to be redrawn."""
    path = os.path.join(d, "items.json")
    with locked(d):
        recover(d)
        with open(path, encoding="utf-8") as fh:
            before = json.load(fh)
    pairs = {p["tape"]: p for p in read_pairs(d)}
    made: dict[str, str] = {}           # tape -> the folder drawn for it, until its moments name it
    drawn: dict[str, list[dict]] = {}
    try:
        for tape in dict.fromkeys(i["tape"] for i in before if not only or i["tape"] == only):
            p, made[tape] = pairs[tape], new_version()
            out = os.path.join(stills_dir(d, tape), made[tape])
            os.makedirs(out)
            drawn[tape] = [dict(i, stills=made[tape]) for i in before if i["tape"] == tape]
            for i in drawn[tape]:
                i["frame_a"], i["frame_b"] = pair_frames(i["events"], i["offset"])
            mine = [i for i in drawn[tape] if not i["overscan"]]
            log(f"== {tape}: drawing the stills of {len(mine)} moments")
            with ThreadPoolExecutor(max_workers=jobs) as pool:
                list(pool.map(lambda i: write_stills(i, p["dv_a"], p["dv_b"], (p["label_a"], p["label_b"]), out), mine))
        with locked(d):
            recover(d)
            with open(path, encoding="utf-8") as fh:
                now = json.load(fh)
            changed = [t for t in drawn if [i for i in now if i["tape"] == t] != [i for i in before if i["tape"] == t]]
            if changed:
                raise SystemExit(f"[ERROR] a build changed the moments of {', '.join(changed)} while they were "
                                 f"drawn: redraw again")
            again = {i["key"]: i for t in drawn for i in drawn[t]}
            commit(d, {"items.json": json.dumps([again.get(i["key"], i) for i in now])})
            replaced = {(i["tape"], i.get("stills") or "") for i in before if i["tape"] in drawn}
            made, kept = {}, made
            drop_stills(d, drawn, replaced | set(kept.items()), log)
    finally:
        if made:
            with contextlib.suppress(Exception):
                drop_stills(d, made, set(made.items()), log)
    log(f"{sum(len(m) for m in drawn.values())} moments drawn")
    return 0


# ---------------------------------------------------------------- build

def build_tape(d: str, pair: dict, version: str, jobs: int = 4, log=say) -> list[dict]:
    """The tape's moments, their stills drawn in stills/<tape>/<version>,
    a folder no moment yet names."""
    tape, dv_a, dv_b = pair["tape"], pair["dv_a"], pair["dv_b"]
    scan_a = os.path.join(d, "scans", f"{stem(dv_a)}.scan.json")
    scan_b = os.path.join(d, "scans", f"{stem(dv_b)}.scan.json")
    for p in (scan_a, scan_b):
        if not os.path.exists(p):
            raise SystemExit(f"[ERROR] {tape}: no scan {p} (run the scans first)")
    log(f"== {tape}")
    log(f"   A {stem(dv_a)} ({pair['label_a']}); B {stem(dv_b)} ({pair['label_b']})")
    anch = anchors(dv_a, dv_b, log)
    if not any(x["clear"] for x in anch):
        raise SystemExit(f"[ERROR] {tape}: the two captures could not be matched anywhere")
    jumped = jumps(dv_a, dv_b, anch)
    for j in jumped:
        where = (f"at about A f{j['at']} ({hms(j['at'])})" if j["hi"] - j["lo"] <= abs(j["o2"] - j["o1"]) + 2 else
                 f"somewhere between A f{j['lo']} and f{j['hi']} ({hms(j['lo'])}-{hms(j['hi'])}), "
                 f"taken as f{j['at']}")
        log(f"   {'B' if j['o2'] < j['o1'] else 'A'} lost {abs(j['o2'] - j['o1'])} frame(s) {where}")
    n_a, n_b = frame_count(dv_a), frame_count(dv_b)
    mask = int(pair.get("mask_bottom") or 0)
    events, outside, masked = [], 0, 0

    def head_switching(e):
        return bool(mask) and e["rows"] is not None and e["rows"][0] >= H - mask
    for e in scan_events(scan_a):
        if head_switching(e):
            masked += 1
            continue
        e.update(side="a", frame_own=e["frame"])
        events.append(e)
    for e in scan_events(scan_b):
        if head_switching(e):
            masked += 1
            continue
        a = a_frame_for_b(anch, e["frame"])
        if not 0 <= a < n_a:
            outside += 1
            continue
        e.update(side="b", frame_own=e["frame"], frame=a)
        events.append(e)
    def place_all(ms):
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            return list(pool.map(lambda m: place_moment(dv_a, dv_b, m["first"], m["last"],
                                                        *anchor_window(anch, m["first"], jumped)), ms))
    moments = settle_moments(events, place_all, log)
    items, kept = [], []
    for m in moments:
        o, clear = m["offset"], m["placed"]
        if not 0 <= m["first"] + o < n_b:
            outside += sum(1 for e in m["events"] if e["side"] == "a")
            continue
        kept.append((m, o, clear))
    stills = os.path.join(stills_dir(d, tape), version)
    os.makedirs(stills)
    for n, (m, o, clear) in enumerate(kept, 1):
        ev_a = [e for e in m["events"] if e["side"] == "a"]
        ev_b = [e for e in m["events"] if e["side"] == "b"]
        fa, fb = pair_frames(m["events"], o)
        tag = f"{n:04d}_f{m['first']}"
        loss = next((j for j in jumped if j["a1"] <= m["first"] < j["a2"]), None)
        items.append({
            "key": f"{tape}@{m['first']}", "tape": tape, "n": n, "first": m["first"], "last": m["last"],
            "time": hms(m["first"]), "frame_a": fa, "frame_b": fb, "offset": o, "placed": clear,
            "jump": [loss["at"], loss["o2"] - loss["o1"], loss["lo"], loss["hi"]] if loss else None,
            "flagged": m["flagged"], "overscan": overscan(m),
            "events": [{k: e[k] for k in ("side", "type", "rows", "field", "frames", "frame_own")} for e in m["events"]],
            "what_a": describe(ev_a), "what_b": describe(ev_b),
            "label_a": pair["label_a"], "label_b": pair["label_b"], "stills": version,
            "pair": f"{tag}_pair.jpg", "around": f"{tag}_around.jpg"})
    log(f"   {len(events)} events -> {len(items)} moments "
        f"(A only {sum(1 for i in items if i['flagged'] == 'a')}, B only {sum(1 for i in items if i['flagged'] == 'b')}, "
        f"both {sum(1 for i in items if i['flagged'] == 'both')}); {outside} event(s) outside the other capture left out; "
        + (f"{masked} event(s) on the bottom {mask} rows (head switching) left out; " if mask else "")
        + f"{sum(1 for i in items if not i['placed'])} moment(s) placed by the anchors alone")
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(lambda i: write_stills(i, dv_a, dv_b, (pair["label_a"], pair["label_b"]), stills),
                      [i for i in items if not i["overscan"]]))
    with open(os.path.join(stills, "anchors.json"), "w", encoding="utf-8") as fh:
        json.dump(anch, fh, indent=1)
    return items


def build(d: str, only: str = "", jobs: int = 4, log=say) -> int:
    path = os.path.join(d, "items.json")
    pairs = [p for p in read_pairs(d) if not only or p["tape"] == only]
    if not pairs:
        raise SystemExit(f"[ERROR] no tape {only!r} in {os.path.join(d, 'pairs.tsv')}")
    made: dict[str, str] = {}           # tape -> the folder its stills are drawn in, until its moments name it
    try:
        built = {}
        for p in pairs:
            made[p["tape"]] = new_version()
            built[p["tape"]] = build_tape(d, p, made[p["tape"]], jobs, log)
        order = [p["tape"] for p in read_pairs(d)]
        # The moments before are those the verdicts saved meanwhile were
        # given on; they and the verdicts are read, and the new moments and
        # the verdicts joined to them put in, as one change no reader sees
        # half of. The stills those moments showed go only then.
        with locked(d):
            recover(d)
            old = []
            if os.path.exists(path):
                with open(path, encoding="utf-8") as fh:
                    old = json.load(fh)
            items = [i for i in old if i["tape"] not in built] + [i for t in built for i in built[t]]
            items.sort(key=lambda i: (order.index(i["tape"]) if i["tape"] in order else len(order), i["first"]))
            carry_reviews(d, old, items, log, items=items)
            replaced = {(i["tape"], i.get("stills") or "") for i in old if i["tape"] in built}
            made, kept = {}, made
            drop_stills(d, built, replaced | set(kept.items()), log)
            reviews = read_reviews(d)
    finally:
        if made:
            # Drawn for moments that did not go in -- unless a commit begun
            # is finished, and they did.
            with contextlib.suppress(Exception):
                drop_stills(d, made, set(made.items()), log)
    for line in standing(d, items, reviews):
        log(line)
    return 0


def standing(d: str, items: list[dict], reviews: dict[str, dict]) -> list[str]:
    """The build's last lines: each tape's moments to review and how many
    have a verdict, and what to run next."""
    width = max((len(i["tape"]) for i in items), default=0)
    out = ["", f"Done: {len(items)} moments in {os.path.join(d, 'items.json')}, "
               f"{sum(1 for i in items if i['overscan'])} of them in the overscan (counted, not reviewed)."]
    still_open = 0
    for tape in dict.fromkeys(i["tape"] for i in items):
        mine = [i for i in items if i["tape"] == tape and not i["overscan"]]
        done = sum(1 for i in mine if (reviews.get(i["key"]) or {}).get("verdict") in VERDICTS)
        still_open += len(mine) - done
        out.append(f"   {tape:<{width}}  {len(mine):5d} to review: "
                   + ("every one has a verdict" if done == len(mine) else f"{done} with a verdict, {len(mine) - done} open"))
    me, there = shlex.quote(os.path.relpath(os.path.abspath(__file__))), shlex.quote(d)
    if still_open:
        out += [f"Next: review the {still_open} open moments on the page, then write REPORT.md:",
                f"   python3 {me} serve --dir {there}",
                f"   python3 {me} report --dir {there}"]
    else:
        out += ["Next: every moment has a verdict; write REPORT.md:", f"   python3 {me} report --dir {there}"]
    return out


# ---------------------------------------------------------------- reviews

def read_reviews(d: str) -> dict[str, dict]:
    path = os.path.join(d, REVIEWS)
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        return {r["key"]: r for r in csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\")}


def moment_events(item: dict) -> str:
    """A moment's detector events as a verdict records them -- each by its
    capture, its own first frame, its kind, its rows, its length in frames
    and its field, sorted: what makes a moment of another build the same
    moment, on the same evidence."""
    def one(e):
        rows = f"{e['rows'][0]}-{e['rows'][1]}" if e.get("rows") else ""
        return f"{e['side']}:{e['frame_own']}:{e['type']}:{rows}:{e.get('frames') or 1}:{e.get('field') or ''}"
    return ";".join(sorted(one(e) for e in item["events"]))


def short_events(events: str) -> str:
    """A signature in the shorter form verdicts were first recorded in --
    capture, first frame, kind and rows, without length and field."""
    return ";".join(sorted(":".join(e.split(":")[:4]) for e in events.split(";") if e))


def is_short(events: str) -> bool:
    return all(len(e.split(":")) == 4 for e in events.split(";") if e)


def write_review(d: str, key: str, tape: str, verdict: str, note: str, events: str = "") -> None:
    """Keep one verdict (an empty verdict and note withdraw it), at once and
    atomically, with the events of the moment it was given on
    (moment_events), which a rebuild finds it by."""
    if verdict and verdict not in VERDICTS:
        raise ValueError(f"unknown verdict {verdict!r}")
    note = " ".join(str(note).split())
    with locked(d):
        recover(d)
        rows = read_reviews(d)
        if verdict or note:
            rows[key] = {"key": key, "tape": tape, "verdict": verdict, "note": note,
                         "reviewed_at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "events": events}
        else:
            rows.pop(key, None)
        write_reviews(d, rows)


def _table(columns: list[str], rows) -> str:
    out = io.StringIO()
    w = csv.DictWriter(out, columns, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\", lineterminator="\n",
                       extrasaction="ignore")
    w.writeheader()
    for r in rows:
        w.writerow({k: str(r.get(k) or "").replace("\t", " ").replace("\n", " ") for k in columns})
    return out.getvalue()


def reviews_text(rows: dict[str, dict]) -> str:
    return _table(REVIEW_COLUMNS, sorted(rows.values(), key=lambda r: r["key"]))


def read_detached(d: str) -> list[dict]:
    path = os.path.join(d, REVIEWS_DETACHED)
    if not os.path.isfile(path):
        return []
    with open(path, encoding="utf-8") as fh:
        return list(csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\"))


def write_reviews(d: str, rows: dict[str, dict]) -> None:
    """reviews.tsv, whole and at once."""
    path = os.path.join(d, REVIEWS)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as fh:
        fh.write(reviews_text(rows))
    os.replace(tmp, path)


@contextlib.contextmanager
def locked(d: str):
    """Hold DIR against every other process and thread that reads or writes
    its moments and verdicts together (DIR_LOCK, an flock: let go of when
    the holder ends, however it ends). The holder may take it again."""
    with _LOCK:
        key = os.path.realpath(d)
        if key in _HELD:
            yield
            return
        with open(os.path.join(d, DIR_LOCK), "a") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            _HELD.add(key)
            try:
                yield
            finally:
                _HELD.discard(key)


def commit(d: str, files: dict[str, str]) -> None:
    """Write several files of DIR as one change: the moments and the verdicts
    joined to them by name must never be read from different builds. Each
    is staged in full as <name>.new; then COMMIT names them; then each is put
    in place, in the order given, and COMMIT removed (recover). A failure
    before COMMIT is written leaves every file as it was, the staged ones
    removed; one after it is finished by recover(), which everything that
    reads or writes these files runs first."""
    tried, marker = [], os.path.join(d, COMMIT)
    with locked(d):
        try:
            for name, content in files.items():
                tried.append(name + ".new")
                with open(os.path.join(d, name + ".new"), "w", encoding="utf-8", newline="") as fh:
                    fh.write(content)
            with open(marker + ".tmp", "w", encoding="utf-8") as fh:
                json.dump([[name + ".new", name] for name in files], fh)
            os.replace(marker + ".tmp", marker)
        except BaseException:
            for staged in tried + [COMMIT + ".tmp"]:
                with contextlib.suppress(OSError):
                    os.remove(os.path.join(d, staged))
            raise
        recover(d)


def recover(d: str) -> bool:
    """Finish a commit begun and not ended: put each file COMMIT names in
    place, in its order, and remove COMMIT. Returns whether there was one.
    A file that still cannot be put in place raises, COMMIT kept, so that
    nothing reads the files half changed."""
    marker = os.path.join(d, COMMIT)
    with locked(d):
        if not os.path.exists(marker):
            return False
        with open(marker, encoding="utf-8") as fh:
            moves = json.load(fh)
        for staged, final in moves:
            if os.path.exists(os.path.join(d, staged)):
                os.replace(os.path.join(d, staged), os.path.join(d, final))
        os.remove(marker)
        return True


def carry_reviews(d: str, old: list[dict], new: list[dict], log=say,
                  items: list[dict] | None = None) -> tuple[int, int]:
    """Keep each verdict on the moment it was given on, through a rebuild:
    the one moment of the new build whose detector events are exactly those
    the verdict was given on (its `events`, or for a verdict that does not
    record them, those of its moment in the build before, `old`), whatever
    that moment is now named. A verdict no single moment matches exactly --
    its moment split, merged with another, or changed under the same name --
    or whose events are not known is detached: moved to REVIEWS_DETACHED
    with why, never left on a moment it was not given on. Of two verdicts
    for one moment the later stays. The detached verdicts, the live ones and
    -- given `items`, the build's moments -- items.json are written as one
    change (commit), the archive first, the verdicts read and written with
    DIR held (locked). Returns (renamed, detached)."""
    with locked(d):
        reviews = read_reviews(d)
        if not reviews:
            if items is not None:
                commit(d, {"items.json": json.dumps(items)})
            return 0, 0
        old_by_key = {i["key"]: i for i in old}
        by_events: dict[tuple[str, str], list[dict]] = {}
        for i in new:
            by_events.setdefault((i["tape"], moment_events(i)), []).append(i)
        kept: dict[str, dict] = {}
        detached: list[tuple[dict, str]] = []
        for key, r in sorted(reviews.items(), key=lambda kv: kv[1].get("reviewed_at") or ""):
            events = r.get("events") or (moment_events(old_by_key[key]) if key in old_by_key else "")
            if events and is_short(events):
                # Recorded without lengths and fields: its moment in the build
                # before supplies them, if it is that moment; else they cannot
                # be checked.
                was = old_by_key.get(key)
                events = moment_events(was) if was is not None and short_events(moment_events(was)) == events else ""
                if not events:
                    detached.append((r, "recorded without its events' lengths and fields, and its moment is not in "
                                        "the build before to supply them"))
                    continue
            if not events:
                detached.append((r, "the events of the moment it was given on are not known"))
                continue
            match = by_events.get((r["tape"], events), [])
            if len(match) != 1:
                detached.append((r, "no single moment of this build has exactly its events: "
                                    "its moment was split, merged with another or changed"))
                continue
            to = match[0]["key"]
            given_on = old_by_key.get(key)
            moved = (abs(match[0]["offset"] - given_on["offset"])
                     if given_on and "offset" in given_on and "offset" in match[0] else 0)
            if moved > 1:
                detached.append((r, f"given on a side-by-side this build places B {moved} frames differently "
                                    f"in: the pictures it was given on were not the moment's"))
                continue
            if to in kept:
                was = kept[to]
                detached.append((dict(was, key=was["_from"]), f"a later verdict was given on the same moment ({to})"))
            kept[to] = dict(r, key=to, events=events, _from=key)
        renamed = sum(1 for to, r in kept.items() if r["_from"] != to)
        files: dict[str, str] = {}
        if detached:
            now = datetime.now(timezone.utc).isoformat(timespec="seconds")
            files[REVIEWS_DETACHED] = _table(DETACHED_COLUMNS, read_detached(d) + [
                dict(r, events=r.get("events") or "", detached_at=now, why=why) for r, why in detached])
        files[REVIEWS] = reviews_text(kept)
        if items is not None:
            files["items.json"] = json.dumps(items)
        commit(d, files)
        log(f"Verdicts: {len(kept)} kept on their moments"
            + (f" ({renamed} following its moment to a new name: the moment's first frame moved)" if renamed else "")
            + ".")
        if detached:
            log(f"[WARN] {len(detached)} verdict(s) detached to {os.path.join(d, REVIEWS_DETACHED)}, on no moment of "
                f"this build; why, and on which tapes:")
            by_why: dict[str, dict[str, int]] = {}
            for r, why in detached:
                tapes = by_why.setdefault(why.split(" (")[0], {})
                tapes[r["tape"]] = tapes.get(r["tape"], 0) + 1
            for why, tapes in by_why.items():
                log(f"   {sum(tapes.values()):5d}  {why} -- " + ", ".join(f"{t} {n}" for t, n in tapes.items()))
        return renamed, len(detached)


# ---------------------------------------------------------------- report

def overscan_line(items: list[dict]) -> str:
    """The overscan moments of a tape in one line: the detector's own counts,
    by which capture it flagged each moment in. They are not put to the
    reviewer, the first lines being ones a television does not show."""
    ov = [i for i in items if i["overscan"]]
    return (f"Overscan (rows 0-{OVERSCAN_ROWS}), not reviewed -- moments the detector flagged: "
            f"in A only {sum(1 for i in ov if i['flagged'] == 'a')}, in B only {sum(1 for i in ov if i['flagged'] == 'b')}, "
            f"in both {sum(1 for i in ov if i['flagged'] == 'both')} ({len(ov)} in all).")


def report(d: str) -> str:
    """REPORT.md: per tape of pairs.tsv -- one with no moments left saying
    so -- how many moments each verdict got, by what the detector flagged;
    what each capture shows damaged that the other does not; and the
    moments still to review."""
    with locked(d):
        recover(d)
        with open(os.path.join(d, "items.json"), encoding="utf-8") as fh:
            items = json.load(fh)
        reviews = read_reviews(d)
    out = ["# Two captures of the same tape, compared by eye", "",
           f"From {d} on {datetime.now().date().isoformat()}. A moment is every dropout the detector found in "
           "either capture within two frames of each other; the verdict is the reviewer's, from the two "
           "captures' frames side by side. Overscan moments (only the first lines, which a television does "
           "not show) are counted apart.", ""]
    pairs = {p["tape"]: p for p in read_pairs(d)} if os.path.exists(os.path.join(d, "pairs.tsv")) else {}
    for tape in dict.fromkeys(list(pairs) + [i["tape"] for i in items]):
        mine = [i for i in items if i["tape"] == tape]
        p = pairs.get(tape) or mine[0]
        out += [f"## {tape}", "", f"A: {p['label_a']}  ", f"B: {p['label_b']}", ""]
        if not mine:
            out += ["No moments: neither capture's scan flagged anything this comparison keeps (events on the "
                    "masked bottom rows, or where only one capture has pictures, are left out by the build).", ""]
            continue
        out += [overscan_line(mine), ""]
        for part, sel in (("Visible picture", lambda i: not i["overscan"]),):
            sub = [i for i in mine if sel(i)]
            if not sub:
                out += [f"### {part}: no moments", ""]
                continue
            v = lambda i: (reviews.get(i["key"]) or {}).get("verdict") or ""
            out += [f"### {part}: {len(sub)} moments", "",
                    "| Flagged by the detector in | Moments | Damaged in A only | in B only | in both (the tape) | "
                    "in neither (false alarm) | can't tell | not reviewed |",
                    "|---|---:|---:|---:|---:|---:|---:|---:|"]
            for flag, name in (("a", "A only"), ("b", "B only"), ("both", "both"), (None, "**all**")):
                s = [i for i in sub if flag is None or i["flagged"] == flag]
                counts = [sum(1 for i in s if v(i) == x) for x in VERDICTS] + [sum(1 for i in s if not v(i))]
                out.append(f"| {name} | {len(s)} | " + " | ".join(str(c) for c in counts) + " |")
            dmg_a = sum(1 for i in sub if v(i) in ("a", "both"))
            dmg_b = sum(1 for i in sub if v(i) in ("b", "both"))
            out += ["", f"Damaged moments: A {dmg_a} ({sum(1 for i in sub if v(i) == 'a')} its own), "
                        f"B {dmg_b} ({sum(1 for i in sub if v(i) == 'b')} its own); "
                        f"the tape's own (both) {sum(1 for i in sub if v(i) == 'both')}.", ""]
        own = [i for i in mine if not i["overscan"] and (reviews.get(i["key"]) or {}).get("verdict") in ("a", "b")]
        if own:
            out += ["Moments damaged in one capture only:", "",
                    "| Time (A) | Damaged in | Flagged | Note | Stills |", "|---|---|---|---|---|"]
            for i in own:
                r = reviews[i["key"]]
                out.append(f"| {i['time']} | {r['verdict'].upper()} | {i['flagged']} | {r['note']} | "
                           f"[pair](stills/{still_path(i, 'pair')}) · [around](stills/{still_path(i, 'around')}) |")
            out.append("")
    text = "\n".join(out) + "\n"
    with open(os.path.join(d, "REPORT.md"), "w", encoding="utf-8") as fh:
        fh.write(text)
    return text


# ---------------------------------------------------------------- page

PAGE = r"""<!doctype html>
<html><head><meta charset="utf-8"><title>Capture comparison</title>
<style>
:root { --bg:#16181c; --panel:#20232a; --fg:#e6e6e6; --dim:#9aa0a6; --accent:#4fc3f7; --bad:#ef5350; }
* { box-sizing:border-box; }
/* The controls grow with the window, as on the decisions page: 14px text on
   a 1920-wide one, about 21px on a 4K one. */
html { font-size:clamp(14px, 0.55vw, 24px); }
html, body { margin:0; height:100%; background:var(--bg); color:var(--fg); font-family:system-ui, sans-serif; }
/* The picture takes every pixel the controls do not; the controls are one
   strip of the same height on every moment, so the picture never moves. */
#app { display:grid; grid-template-rows:1fr 9.5em; height:100vh; }
#view { position:relative; overflow:auto; background:#000; min-height:0; }
#view img { display:block; margin:0 auto; cursor:zoom-in; }
#view.zoomed img { cursor:zoom-out; }
#bar { background:var(--panel); padding:0.5em 0.8em; display:grid; grid-template-columns:auto 1fr auto; gap:0.8em;
       min-height:0; overflow:auto; }
select, button, input, textarea { background:#2b2f37; color:var(--fg); border:1px solid #3a3f48; border-radius:4px;
       padding:4px 8px; font:inherit; }
button.on { background:var(--accent); color:#000; }
#verdicts button { margin:2px; } button kbd { color:var(--dim); margin-left:4px; }
button.on kbd { color:#000; }
#title { font-weight:bold; } #what { color:var(--dim); white-space:pre-line; } #overscan { color:var(--dim); }
#status { color:var(--dim); } #status.bad { color:var(--bad); }
#note { width:100%; height:3.2em; }
#goto { width:6em; }
</style></head><body><div id="app">
<div id="view"><img id="img" alt=""></div>
<div id="bar">
  <div>
    <select id="tape"></select>
    <select id="filter">
      <option value="all">every moment</option>
      <option value="open">not yet reviewed</option>
      <option value="one">flagged in one capture only</option>
      <option value="both">flagged in both</option>
      <option value="done">reviewed</option>
    </select><br>
    view <kbd>s</kbd>: <button id="v-pair" data-view="pair">side by side</button><button id="v-around" data-view="around">frames around</button>
    zoom <kbd>z</kbd>: <button id="z1" data-zoom="1">fit</button><button id="z2" data-zoom="2">2x</button><button id="z4" data-zoom="4">4x</button>
  </div>
  <div>
    <div id="title"></div><div id="what"></div><div id="overscan"></div>
    <div id="verdicts">
      <button data-v="a">A only<kbd>1</kbd></button><button data-v="b">B only<kbd>2</kbd></button>
      <button data-v="both">both: the tape<kbd>3</kbd></button><button data-v="neither">neither: false alarm<kbd>4</kbd></button>
      <button data-v="unsure">can't tell<kbd>5</kbd></button>
    </div>
    <textarea id="note" placeholder="note (n; Esc to leave it)"></textarea>
    <div id="status"></div>
  </div>
  <div>
    <button id="first">&#8676; first<kbd>Home</kbd></button><button id="prev">&larr; previous<kbd>&larr; j</kbd></button>
    <span id="pos" title="go to a position (g)"></span><input id="goto" type="number" min="1" hidden>
    <button id="next">next &rarr;<kbd>&rarr; k</kbd></button><br><button id="open">next not reviewed &#8677;<kbd>u</kbd></button>
  </div>
</div>
</div>
<script>
const $ = id => document.getElementById(id);
let all = [], shown = [], at = 0, view = "pair", zoom = 1;
const VERDICTS = ["a", "b", "both", "neither", "unsure"];
const reviewed = i => VERDICTS.includes(i.verdict);
// Overscan moments (the first lines, which a television does not show) are
// not put to the reviewer: one line counts them by who flagged them.
function matches(i, tape, f) {
  return (!tape || i.tape === tape) && !i.overscan && (f === "all" || (f === "open" && !reviewed(i)) || (f === "done" && reviewed(i)) ||
    (f === "one" && i.flagged !== "both") || (f === "both" && i.flagged === "both"));
}
function keep() { try { localStorage.setItem("capture-comparison", JSON.stringify(
  {tape: $("tape").value, filter: $("filter").value, key: shown[at] && shown[at].key, view, zoom})); } catch (e) {} }
// The list is made when the tape or filter is chosen, and on loading, and
// holds still while it is worked through; a moment `key` it no longer
// holds is followed by the next one it does.
function overscanLine() {
  const tape = $("tape").value, ov = all.filter(i => i.overscan && (!tape || i.tape === tape));
  const n = f => ov.filter(i => i.flagged === f).length;
  $("overscan").textContent = ov.length ? `Overscan (rows 0-8), not shown -- moments the detector flagged` +
    `${tape ? "" : " on every tape"}: in A only ${n("a")}, in B only ${n("b")}, in both ${n("both")} (${ov.length} in all)` : "";
}
function refilter(key) {
  overscanLine();
  const tape = $("tape").value, f = $("filter").value;
  shown = all.filter(i => matches(i, tape, f));
  const place = new Map(all.map((i, n) => [i, n]));
  const from = key ? all.findIndex(i => i.key === key) : -1;
  at = Math.max(0, shown.findIndex(i => place.get(i) >= from)); show();
}
function status(t, bad) { $("status").textContent = t || ""; $("status").className = bad ? "bad" : ""; }
function show() {
  const i = shown[at];
  $("pos").textContent = shown.length ? `${at + 1} / ${shown.length}` : "nothing to show";
  for (const b of document.querySelectorAll("[data-view]")) b.classList.toggle("on", b.dataset.view === view);
  for (const b of document.querySelectorAll("[data-zoom]")) b.classList.toggle("on", +b.dataset.zoom === zoom);
  if (!i) { $("img").removeAttribute("src"); $("title").textContent = ""; $("what").textContent = ""; return; }
  $("title").textContent = `${i.tape}  ${i.time}  (moment ${i.n}; flagged in ${i.flagged === "both" ? "both" : i.flagged.toUpperCase() + " only"}${i.overscan ? ", overscan" : ""})`;
  $("what").textContent = `A ${i.label_a}: ${i.what_a || "nothing flagged"}\nB ${i.label_b}: ${i.what_b || "nothing flagged"}` +
    placement(i);
  for (const b of document.querySelectorAll("[data-v]")) b.classList.toggle("on", b.dataset.v === (i.verdict || DEFAULT));
  $("note").value = i.note || "";
  const src = `/stills/${encodeURIComponent(i.tape)}/${i.stills ? encodeURIComponent(i.stills) + "/" : ""}` +
    (view === "pair" ? i.pair : i.around);
  if ($("img").getAttribute("src") !== src) $("img").src = src; else place();
  status(reviewed(i) ? "reviewed" : "not yet reviewed: a false alarm unless you choose otherwise");
  keep();
}
// Why B could not be placed exactly, and how far out it may be.
function placement(i) {
  if (i.placed) return "";
  let s = "\n(B could not be matched exactly here -- the picture too still, or a capture damaged around it -- " +
    "and is placed by the matches either side, which can be a frame or two out";
  if (i.jump) {
    const [at, d, lo, hi] = i.jump, from = i.first - at, who = d < 0 ? "B" : "A", n = Math.abs(d);
    const side = from >= 0 ? "after" : "before";
    if (hi - lo <= n + 2)                  // the lost frames themselves have no picture in the other capture
      s += `; ${who} lost ${n} frames at about A f${at}, ${Math.abs(from)} frames ${from >= 0 ? "before" : "after"} ` +
        `this moment, and it is placed ${side} that loss`;
    else if (lo <= i.first && i.first <= hi)
      s += `; ${who} lost ${n} frames somewhere between A f${lo} and f${hi}, where the pictures do not say where, ` +
        `and this moment is in that stretch: placed ${side} the loss, it may be ${n} frames out`;
    else
      s += `; ${who} lost ${n} frames somewhere between A f${lo} and f${hi}, ${side === "after" ? "before" : "after"} ` +
        `this moment, and it is placed ${side} that loss`;
  }
  return s + ")";
}
let chain = Promise.resolve();
function save(i, verdict, note) {
  const before = {verdict: i.verdict, note: i.note};
  i.verdict = verdict; i.note = note; if (shown[at] === i) show();
  const body = JSON.stringify({key: i.key, signature: i.signature, stills: i.stills || "", verdict, note});
  chain = chain.then(async () => {
    try {
      const r = await fetch("/api/review", {method: "POST", headers: {"Content-Type": "application/json"}, body});
      const out = await r.json();
      if (!r.ok) throw new Error(out.error || "not saved");
      if (shown[at] === i) status("saved");
    } catch (e) {
      i.verdict = before.verdict; i.note = before.note;
      if (shown[at] === i) show();
      status("not saved: " + e.message, true);
    }
  });
  return chain;
}
function verdict(v) { const i = shown[at]; if (i) return save(i, i.verdict === v ? "" : v, $("note").value); }
let noteTimer = null;
$("note").oninput = () => { clearTimeout(noteTimer); noteTimer = setTimeout(() => {
  noteTimer = null; const i = shown[at]; if (i) save(i, i.verdict || "", $("note").value); }, 800); };
async function flush() { if (noteTimer) { clearTimeout(noteTimer); noteTimer = null;
  const i = shown[at]; if (i) save(i, i.verdict || "", $("note").value); } await chain; }
// Most moments are false alarms: one with no verdict is shown as one, and
// stepping past it -- previous or next -- records it so. A jump (goTo) leaves
// it as it was.
const DEFAULT = "neither";
function settleDefault() {
  const i = shown[at];
  return i && !reviewed(i) ? save(i, DEFAULT, $("note").value) : chain;
}
async function go(d) { await flush(); await settleDefault(); if (!shown.length) { show(); return; }
  at = Math.min(shown.length - 1, Math.max(0, at + d)); show(); }
async function goTo(k) { await flush(); if (!shown.length) { show(); return; }
  at = Math.min(shown.length - 1, Math.max(0, k)); show(); }
function nextOpen() { for (let n = 1; n <= shown.length; n++) { const k = (at + n) % shown.length;
  if (!reviewed(shown[k])) return k; } return at; }
for (const b of document.querySelectorAll("[data-v]")) b.onclick = () => verdict(b.dataset.v);
for (const b of document.querySelectorAll("[data-view]")) b.onclick = () => { view = b.dataset.view; show(); };
// The stills draw DV's frames on its 720x480 grid, 3:2; they are seen at the
// picture's 4:3. Fit is the whole still as large as the view allows; 2x and
// 4x are that doubled and doubled again, the view kept on the place looked at.
const SQUEEZE = (4 / 3) / (720 / 480);
function place(cx, cy) {
  const v = $("view"), im = $("img"), nw = im.naturalWidth * SQUEEZE, nh = im.naturalHeight;
  if (!nw || !nh || !v.clientWidth) return;
  const frac = (at, size) => Math.min(1, Math.max(0, at / (size || 1)));
  const fx = cx === undefined ? frac(v.scrollLeft + v.clientWidth / 2 - im.offsetLeft, im.offsetWidth) : cx;
  const fy = cy === undefined ? frac(v.scrollTop + v.clientHeight / 2 - im.offsetTop, im.offsetHeight) : cy;
  const s = Math.min(v.clientWidth / nw, v.clientHeight / nh);
  const w = Math.floor(nw * s * zoom), h = Math.floor(nh * s * zoom);
  im.style.width = w + "px"; im.style.height = h + "px";
  im.style.marginTop = h < v.clientHeight ? Math.floor((v.clientHeight - h) / 2) + "px" : "0";
  v.classList.toggle("zoomed", zoom > 1);
  v.scrollLeft = im.offsetLeft + fx * w - v.clientWidth / 2;
  v.scrollTop = im.offsetTop + fy * h - v.clientHeight / 2;
}
function setZoom(z, cx, cy) {
  zoom = z;
  for (const b of document.querySelectorAll("[data-zoom]")) b.classList.toggle("on", +b.dataset.zoom === z);
  keep(); place(cx, cy);
}
$("img").onload = () => place();
window.addEventListener("resize", () => place());
// Clicking the picture zooms in where it was clicked; clicking it zoomed fits it again.
$("img").onclick = e => {
  const r = $("img").getBoundingClientRect();
  if (zoom > 1) setZoom(1, 0.5, 0.5);
  else setZoom(2, (e.clientX - r.left) / r.width, (e.clientY - r.top) / r.height);
};
for (const b of document.querySelectorAll("[data-zoom]")) b.onclick = () => setZoom(+b.dataset.zoom);
$("prev").onclick = () => go(-1); $("next").onclick = () => go(1);
$("first").onclick = () => goTo(0); $("open").onclick = () => goTo(nextOpen());
$("tape").onchange = async () => { await flush(); refilter(); };
$("filter").onchange = async () => { await flush(); refilter(); };
function askPosition() { if (!shown.length) return; const f = $("goto"); f.max = String(shown.length);
  f.value = String(at + 1); $("pos").hidden = true; f.hidden = false; f.focus(); if (f.select) f.select(); }
function closePosition() { $("goto").hidden = true; $("pos").hidden = false; }
$("pos").onclick = askPosition;
$("goto").onkeydown = e => {
  if (e.key === "Enter") { e.preventDefault(); const n = parseInt($("goto").value, 10); closePosition();
    if (n >= 1) goTo(Math.min(n, shown.length) - 1); }
  else if (e.key === "Escape") { e.preventDefault(); closePosition(); } };
$("goto").onblur = closePosition;
// A focused list keeps the keys that work it (up and down choose, as they
// should, one choice after another). Any other key is the page's, and must
// not move the list as well: a closed list moves on left, right, Home, End,
// PageUp, PageDown and a typed letter.
const LIST_KEYS = ["ArrowUp", "ArrowDown", " ", "Enter", "Tab"];
const LIST_MOVES = ["ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown"];
function takeFromList(e) {
  if (LIST_KEYS.includes(e.key)) return false;
  if (e.key.length === 1 || LIST_MOVES.includes(e.key)) e.preventDefault();
  e.target.blur();
  return true;
}
document.addEventListener("keydown", e => {
  if (e.ctrlKey || e.metaKey || e.altKey) return;     // the browser's shortcuts: no key of the page's has one
  const tag = (e.target && e.target.tagName) || "";
  if (tag === "TEXTAREA" || tag === "INPUT") { if (e.key === "Escape" && e.target.blur) e.target.blur(); return; }
  if (tag === "SELECT" && !takeFromList(e)) return;
  const k = e.key;
  if (k >= "1" && k <= "5") { e.preventDefault(); verdict(VERDICTS[+k - 1]); }
  else if (k === "ArrowRight" || k === "k") { e.preventDefault(); go(1); }
  else if (k === "ArrowLeft" || k === "j") { e.preventDefault(); go(-1); }
  else if (k === "Home") { e.preventDefault(); goTo(0); }
  else if (k === "End") { e.preventDefault(); goTo(shown.length - 1); }
  else if (k === "u") { e.preventDefault(); goTo(nextOpen()); }
  else if (k === "s") { e.preventDefault(); view = view === "pair" ? "around" : "pair"; show(); }
  else if (k === "z") { e.preventDefault(); setZoom(zoom === 1 ? 2 : zoom === 2 ? 4 : 1); }
  else if (k === "g") { e.preventDefault(); askPosition(); }
  else if (k === "n") { e.preventDefault(); $("note").focus(); }
});
async function load() {
  const r = await fetch("/api/items");
  if (!r.ok) { status((await r.json()).error || "the moments cannot be read", true); return; }
  all = await r.json();
  const tapes = [...new Set(all.map(i => i.tape))];
  $("tape").innerHTML = '<option value="">every tape</option>' + tapes.map(t => `<option>${t}</option>`).join("");
  let s = {};
  try { s = JSON.parse(localStorage.getItem("capture-comparison") || "{}"); } catch (e) { s = {}; }
  if (s.tape !== undefined && tapes.includes(s.tape)) $("tape").value = s.tape;
  if (s.filter) $("filter").value = s.filter;
  if (s.view) view = s.view; if ([1, 2, 4].includes(s.zoom)) zoom = s.zoom;
  refilter(s.key);
}
load();
</script></body></html>
"""


class Handler(BaseHTTPRequestHandler):
    root = ""

    def log_message(self, fmt, *args):
        pass

    def send(self, status: int, body: bytes, kind: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def items(self) -> list[dict]:
        """The moments, each with its verdict and its signature
        (moment_events), which a save sends back with the moment's folder
        of stills to say which moment, as shown, the verdict was given on."""
        with locked(self.root):
            recover(self.root)
            with open(os.path.join(self.root, "items.json"), encoding="utf-8") as fh:
                items = json.load(fh)
            reviews = read_reviews(self.root)
        for i in items:
            r = reviews.get(i["key"]) or {}
            i["verdict"], i["note"], i["signature"] = r.get("verdict", ""), r.get("note", ""), moment_events(i)
        return items

    def do_GET(self):
        path = unquote(urlparse(self.path).path)
        if path == "/":
            return self.send(200, PAGE.encode(), "text/html; charset=utf-8")
        if path == "/api/items":
            try:
                return self.send(200, json.dumps(self.items()).encode(), "application/json")
            except OSError as exc:
                return self.send(503, json.dumps({"error": f"the moments cannot be read: {exc}"}).encode(),
                                 "application/json")
        if path.startswith("/stills/"):
            base = os.path.realpath(os.path.join(self.root, "stills"))
            real = os.path.realpath(os.path.join(base, path[len("/stills/"):]))
            if real.startswith(base + os.sep) and os.path.isfile(real):
                with open(real, "rb") as fh:
                    return self.send(200, fh.read(), "image/jpeg")
        return self.send(404, b"not found", "text/plain")

    def do_POST(self):
        if urlparse(self.path).path != "/api/review":
            return self.send(404, b"not found", "text/plain")
        try:
            data = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
            key = str(data["key"])
            # Looked up and saved with DIR held, so a rebuild cannot change
            # the moment between; and only on the moment, and its stills,
            # the page showed.
            with locked(self.root):
                item = next((i for i in self.items() if i["key"] == key), None)
                if item is None:
                    raise KeyError(f"no moment {key}")
                shown = (str(data.get("signature") or "") == item["signature"]
                         and str(data.get("stills") or "") == (item.get("stills") or ""))
                if shown:
                    write_review(self.root, key, item["tape"], str(data.get("verdict") or ""),
                                 str(data.get("note") or ""), item["signature"])
        except (KeyError, ValueError, TypeError, OSError) as exc:
            return self.send(400, json.dumps({"error": str(exc)}).encode(), "application/json")
        if not shown:
            return self.send(409, json.dumps({"error": f"{key} is not the moment, or these are not the stills, "
                                              "this page shows any more: the moments were rebuilt or redrawn after "
                                              "it was loaded -- reload the page"}).encode(), "application/json")
        return self.send(200, json.dumps({"saved": key}).encode(), "application/json")


def serve(d: str, port: int = 0) -> ThreadingHTTPServer:
    recover(d)
    handler = type("BoundHandler", (Handler,), {"root": d})
    return ThreadingHTTPServer(("127.0.0.1", port), handler)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="match the captures and make the stills")
    b.add_argument("--dir", required=True)
    b.add_argument("--tape", default="", help="only this tape of pairs.tsv")
    b.add_argument("--jobs", type=int, default=4, help="moments placed and drawn at once (default: 4)")
    s = sub.add_parser("serve", help="the review page")
    s.add_argument("--dir", required=True)
    s.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"(default: {DEFAULT_PORT})")
    s.add_argument("--no-open", action="store_true", help="do not open a browser")
    w = sub.add_parser("redraw", help="draw the stills again, the moments and verdicts unchanged")
    w.add_argument("--dir", required=True)
    w.add_argument("--tape", default="", help="only this tape")
    w.add_argument("--jobs", type=int, default=4, help="moments drawn at once (default: 4)")
    r = sub.add_parser("report", help="REPORT.md from the verdicts")
    r.add_argument("--dir", required=True)
    args = p.parse_args(argv)
    d = os.path.abspath(os.path.expanduser(args.dir))
    if args.cmd == "build":
        if not shutil.which("ffmpeg"):
            print("[ERROR] build needs ffmpeg", file=sys.stderr)
            return 2
        return build(d, args.tape, args.jobs)
    if args.cmd == "redraw":
        if not shutil.which("ffmpeg") or not os.path.exists(os.path.join(d, "items.json")):
            print(f"[ERROR] redraw needs ffmpeg and a build's items.json in {d}", file=sys.stderr)
            return 2
        return redraw(d, args.tape, args.jobs)
    if args.cmd == "report":
        if not os.path.exists(os.path.join(d, "items.json")):
            print(f"[ERROR] no items.json in {d}: build first", file=sys.stderr)
            return 2
        report(d)
        print(f"Report: {os.path.join(d, 'REPORT.md')}")
        return 0
    if not os.path.exists(os.path.join(d, "items.json")):
        print(f"[ERROR] no items.json in {d}: build first", file=sys.stderr)
        return 2
    server = serve(d, args.port)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"Review: {url}   (Ctrl-C stops it)", flush=True)
    if not args.no_open:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
