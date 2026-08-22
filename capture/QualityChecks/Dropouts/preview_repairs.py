#!/usr/bin/env python3
"""
preview_repairs.py - Each finding a fill could mend, beside its two
    repairs: the damaged DV frame as captured, the same frame with the
    damaged field's lines taken from the neighbouring frames, and with them
    rebuilt from the other field -- for a verdict by eye on whether a repair
    alone will do, and which.

A line or field dropout on one field, up to REPAIR_MAX_FRAMES frames, can be
filled (the findings tree's "repair possible" rule). So can a band, spike or
corrupt event (MEASURED_KINDS), which names no field: it is measured on the
capture first (measure_frames) -- its damaged frames, the finding's, any
across which the damage is held, and any beside them, up to BRACKET_REACH
either side; the nearest clean frame either side, which it is measured
against and filled from; and on each damaged frame which lines of each
field are far from that pair, a field damaged as a whole filled whole.
Where one field alone is damaged, the other field's fill can mend it;
where both are, the neighbouring frames' fill takes both over those rows.
A side with no clean frame within reach is left out, its damaged frames
still joining the run up to the first frame clean on the rows the run is
damaged on. A line event over MEASURED_LINE_ROWS rows is measured too, in
its own field, the damage found added to its own fill; so is anything you
marked in a glitches.tsv -- a mark with nothing detected on it, measured
whole, or a finding one falls on -- previewed whatever it proposes, in the
overscan or not. For a line or field dropout, the rows filled are the
detected ones widened by FILL_MARGIN -- the detector names the rows where a
line is strongest -- and grown over each further line of the field that is
unlike the other field's lines either side of it, up to GROW_REACH rows; a
run of the other field's lines damaged too is marked (yellow). Two fills:

  - from the neighbouring frames: the same lines of the nearest frames
    outside the event, before and after, each shifted to line up with this
    one on its clean lines, and averaged -- the field keeps its full detail,
    and where both fields are damaged both are taken. Where something moves
    between them -- a person walking, which no shift of the whole frame
    lines up -- each field is moved along the motion between them (dense
    optical flow, OpenCV) to this frame's moment, so it shows once, not
    twice (following); the still says so, and a verdict given on the plain
    average is not this one's
  - from the other field: each damaged line replaced by the mean of the
    lines above and below it, the other field's -- half the vertical detail
    on those rows, nothing from another moment; where the other field is
    damaged too it cannot mend the picture

Both use the DV alone -- no DVD, no donor, no alignment -- so nothing has to
be blinked to see them. This tool draws them for every finding of a findings
tree (build_dropout_findings.py) a fill could mend that is not decided
ignore -- decided repair, recapture or splice, or proposing one -- leaving
out the overscan (the first lines, and the rows from FILL_BOTTOM_OVERSCAN
down, which a television does not show) unless decided repair, and names a repair already made on
the capture (a `<capture>-repair_*` folder beside it); in a repair session,
a finding every frame of which a layer of the session's DV made, as its
session.json pinned them, is left out, as a run leaves it as it is, unless
named with --repair-again. Every finding left
out is in left_out.tsv, with why; those you decided on -- decided recapture
or splice in the overscan, or decided repair with no fill to give -- are
named with their times at the
end of a build, by serve, in REPORT.md and in apply_repairs.py's plan, with
how to mark their damage by hand. The verdicts are kept
in reviews.tsv by the finding's own key, with the fills they were given on
(FILL_VERSION and the rows: drawn otherwise, the preview is not yet
reviewed), apart from the review's decisions, and summed up per tape in
REPORT.md: how many of the moments decided recapture a repair would do for.

The fills are previews, drawn in RGB from the decoded frames; the repair
itself is made on the DV.

A repair session (apply_repairs.py session start) names one tape and the DV
it repairs -- a repaired file, often, not the capture the findings were made
on. `build --session` draws that tape alone, from that DV, into the
session's own previews folder, and records them as so drawn (CAPTURE): every
later build of that folder, and the plan and run made from it, take that
tape and DV alone. It refuses a DV changed since the session began.

Usage:
    preview_repairs.py build  --findings ROOT --dir DIR [--jobs N]
    preview_repairs.py build  --session DIR [--jobs N]
    preview_repairs.py serve  --dir DIR [--port N] [--no-open]
    preview_repairs.py report --dir DIR

The page: each frame a finding would repair is an entry of its own, with
its own verdict -- none passes unseen; a finding is looked at once every
frame of it is. The frame as captured beside its two repairs (s: the
damaged rows of every frame of the finding magnified, the three one above
another), fit or zoomed; the verdict
buttons, or keys 1-5: good from the neighbouring frames, good from the other
field, needs a recapture or splice, can't tell, nothing to repair on this
frame (set aside in its finding's verdict); m: the repairs miss damage --
both fill the same rows -- so measure the finding from its detected rows
at the next build, its fainter edges followed and clean frames to fill
from chosen on those rows, and each frame's damage followed on past where
the clean frames' plain average shows it (kept in
MEASURE_REQUESTS, apart from the verdicts); rows the repairs still miss,
marked by dragging up or down over the side-by-side picture -- a finding
with rows marked measured at the next build, the frames it is filled from
chosen clean on them and never one you marked, and the rows filled in both
fields, marked in cyan; a mark that cannot be filled is said to be, with
why, and one on a frame with no entry of its own is listed on each of its
finding's, to be cleared there (kept in HAND_ROWS by finding and frame,
apart from the verdicts; x clears the frame's); a note; previous/next
(left/right, or j/k), next not reviewed (u), the view (s), the zoom (z), a
position to go to (click the counter, or g). Stepping past a finding
records nothing. The list is made when its tape and filter are chosen and
holds still while it is worked through. While any finding is not yet
reviewed, the page opens on those, every tape's, from the first; with none
left it opens where it was left. The page's "finished: stop the page" button
stops it, and so does Ctrl-C in the terminal.

e explores the original capture around the current preview: arrows or [ ]
step capture frames, a time or frame number jumps to any frame, and dragging up
or down marks damaged rows even where the detector found nothing (dragging
sideways moves a zoomed picture). The buttons "marked rows damaged in: both
fields | even lines | odd lines" (or f) say where a frame's marked rows are
damaged. x clears those marks; Esc returns to the preview. Rebuild the previews and review the new
manual findings before applying them. A frame marked so is repaired on the
rows marked alone -- never on what the measuring finds elsewhere on it, a
date stamp's hard edges read as damage -- from the neighbouring frames, in
both fields or the one said; with one field said, from the other field too.
Manual marks are kept in hand_rows.tsv; marked frames are never used as
clean reference frames for nearby repairs.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import csv
import glob
import io
import json
import os
import shlex
import shutil
import sys
import threading
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import blink_align as blk                    # noqa: E402
import build_dropout_findings as bf          # noqa: E402
import compare_capture_units as cu           # noqa: E402

__version__ = "1.0.0"

WHOLE_FIELD_ROWS = 400          # a fill over this many rows rebuilds the whole field: half the vertical detail
CONTEXT = 24                    # rows shown above and below the filled ones in the magnified view
MARK_MARGIN = 20                # the margins beside a frame in a side-by-side still, its filled rows marked in
MARK_MIN_ROWS = 24              # a mark there at least this tall, centred on its rows: a short one goes unseen
MAGNIFY = 3                     # the magnified view's scale, for a fill of up to MAGNIFY_ROWS rows with its context
MAGNIFY_ROWS = 160
FILL_MARGIN = 4                 # rows either side of the detected ones always filled: the detector names the rows
                                # where a line is strongest, and its fainter edges lie beside them
GROW_REACH = 96                 # rows beyond the detected ones a fill grows to, line by line, while the next line
                                # of the field is damaged too
GROW_FACTOR = 2.0               # a line is damaged when it differs from both lines beside it this many times as
GROW_FLOOR = 4.0                # much as the frame's typical line does, and by this many levels more -- a picture's
                                # own edge is like the line on one side of it, a dropout like neither
BOTH_FLOOR = 6.0                # the same floor for a line of the other field, against its own field's lines
BOTH_RUN = 2                    # the other field's lines damaged in a row before the fill is said not to mend them
SHIFT_ROWS = 48                 # rows either side of the fill whose clean field lines up a neighbouring frame
SHIFT_DY, SHIFT_DX = 8, 12      # how far (rows, even; columns) a neighbouring frame is shifted to line up
SHIFT_MARGIN = 16               # columns at either side left out of the lining up
APART_FACTOR = 3.0              # a line of the other field is damaged too when it is this many times as far from
APART_FLOOR = 20.0              # the lined-up neighbouring frames as the typical line beside the fill, and by
                                # this many levels more: garbage is unlike them, the picture's own motion is not
BRACKET_REACH = 6               # frames either side of a measured finding searched for the nearest clean frame
SHIFT_REACH = 4                 # the farthest apart, in frames, a measured frame's shift is searched for as such
MOTION_BLUR = 9                 # pixels square the clean frames' difference is averaged over: noise apart, motion not
MOTION_LOW = 12.0               # levels the clean frames either side, lined up, differ by there before the fill
MOTION_HIGH = 24.0              # follows what moves between them, and by which it follows it wholly (following)
MOVED_BLOCK = (8, 16)           # rows, columns: a fill that follows motion looks other than the plain average where
MOVED_LEVELS = 20.0             # the pixels it fills within these differ by this many levels on average -- a second
                                # edge beside a moving leg; below, the two are not told apart even magnified
MEASURE_ROWS = range(0, 480, 3)  # the rows a whole frame is lined up on before its damage is known
MEASURE_MARGIN = 28             # columns at either side left out of the measuring: a shifted frame's edges repeat
QUIET_SHARE = 25.0              # the percentile of a field's lines' distances that is a frame's quiet line: damage
                                # over most of the frame does not raise it, as it raises the typical line
REPEAT_LIMIT = 2.0              # a line within this many levels of the same line of the next frame, unshifted,
                                # repeats it: a held picture; a picture taken again always differs by its noise
CUT_FACTOR = 3.0                # a frame is across a scene change from the damaged one when, in both fields, it
CUT_FLOOR = 20.0                # is this many times as far from it as from its own neighbour, and this many more
WHOLE_FACTOR = 2.0              # a field is damaged as a whole when its typical line is this many times as far
WHOLE_FLOOR = 4.0               # from the clean frames as the other field's typical line, and this many levels more
FILL_VERSION = "v3"             # the fills a preview shows; a verdict given on another version is not this one's
VERDICTS = bf.FILL_VERDICTS
REVIEWS = "reviews.tsv"
REVIEW_COLUMNS = ["key", "tape", "verdict", "note", "reviewed_at", "fill"]   # fill: the one it was given on
MEASURE_REQUESTS = "measure.tsv"   # the findings you asked to have measured from their detected rows (m)
MEASURE_COLUMNS = ["finding", "tape", "asked_at"]
HAND_ROWS = "hand_rows.tsv"     # rows you marked on a frame for its repair to take, dragged over it on the page
HAND_COLUMNS = ["finding", "tape", "frame", "rows", "marked_at", "field"]   # field: where a frame marked
                                                                        # while exploring is damaged: even,
                                                                        # odd, or both ("")
HAND_COLOUR = (0, 200, 255)     # their mark beside a frame in a still
FIELD_COPY_FLOOR = 15.0         # a compensator's copied line differs from the other field's beside it this much
FIELD_COPY_RUN = 24             # over a run at least this wide
FIELD_COPY_LEAST = 2            # this many copied lines in one field, and
FIELD_COPY_LEAD = 3             # this many times the other field's, name it the torn one
LEFT_COLUMNS = ["key", "tape", "time", "frame", "frames", "dv", "dv_id", "why", "type", "rows", "decided", "note"]
REPAIRED_BEFORE = "repaired before"   # a session's finding whose every frame an earlier repair of its DV made
LEFT_COVERED = "rows you marked on it are previewed"    # a note there: the hand-marked rows of its frame are
LEFT_HAND_STEPS = ("To repair one, mark its damage by hand: on the page, at a finding of the same tape, click "
                   "\"explore neighbouring frames\", type its time in \"Time or frame\", click \"go\", and drag "
                   "over the damaged rows of each frame; then build again (dv/REPAIR.md, \"Mark damage the "
                   "detector missed\").")
SESSION = "session.json"       # a repair session's: its tape, the DV it repairs, the findings, the DV's identity
SESSION_PREVIEWS = "previews"   # the session's previews folder, in the session's folder
CAPTURE = "capture.json"        # previews drawn for a session: {"tape", "dv", "session"}, the one tape and DV
DEFAULT_PORT = 38473
_LOCK = threading.RLock()       # the page's threads: one change to the verdicts at a time


def say(*args) -> None:
    print(*args, flush=True)


# ---------------------------------------------------------------- the fill

def fill_field(frame, field: str, a: int, b: int):
    """`frame` (H x W x 3) with each line of `field` -- even: rows 0, 2,
    4 ...; odd: 1, 3, 5 ... -- from row a to row b replaced by the mean of
    the lines above and below it, the other field's (the one line there is,
    at the picture's edge). A copy; the frame is not changed."""
    import numpy as np
    out = frame.copy()
    src = frame.astype(np.int16)
    h = frame.shape[0]
    for y in range(a, b + 1):
        if y % 2 != (0 if field == "even" else 1):
            continue
        up, down = (y - 1 if y > 0 else y + 1), (y + 1 if y + 1 < h else y - 1)
        out[y] = ((src[up] + src[down] + 1) // 2).astype(np.uint8)
    return out


def field_view(picture, field: str):
    """`picture` with only `field`'s lines -- even: rows 0, 2, 4 ...; odd: 1,
    3, 5 ... -- each drawn on its own row and the one below it: the field
    alone, its rows where they are in the frame."""
    import numpy as np
    h = picture.shape[0]
    if field == "even":
        return np.repeat(picture[0::2], 2, axis=0)[:h]
    return np.concatenate([picture[1:2], np.repeat(picture[1::2], 2, axis=0)])[:h]


def copied_lines(picture, rows: list[list[int]]) -> dict | None:
    """Which field of `picture` a dropout compensator filled on `rows`: per
    field, how many of its lines there are the same field's line above
    copied (bf.cls.DVD_COPY_RATIO) while unlike the other field's lines
    beside them (FIELD_COPY_FLOOR), over a run of FIELD_COPY_RUN px -- the
    compensator's fill, which on Hi8 repeats the line above over a block
    of lines -- and the field that names, with FIELD_COPY_LEAST such lines
    and FIELD_COPY_LEAD times the other's, else none. None without rows."""
    import numpy as np
    if not rows:
        return None
    g = picture.astype(np.int16).mean(axis=2)
    h = g.shape[0]
    box = np.ones(bf.cls.DVD_COPY_BOX) / bf.cls.DVD_COPY_BOX
    out = {}
    for name, parity in (("even", 0), ("odd", 1)):
        lines = sorted({y for a, b in rows for y in range(max(a, 2), min(b, h - 2) + 1) if y % 2 == parity})
        copies = 0
        for y in lines:
            up = np.convolve(np.abs(g[y] - g[y - 2]), box, mode="same")
            beside = np.convolve(np.minimum(np.abs(g[y] - g[y - 1]), np.abs(g[y] - g[y + 1])), box, mode="same")
            mask = (beside >= FIELD_COPY_FLOOR) & (up <= bf.cls.DVD_COPY_RATIO * beside)
            edges = np.flatnonzero(np.diff(np.concatenate(([0], mask.astype(np.int8), [0]))))
            copies += any(x1 - x0 >= FIELD_COPY_RUN for x0, x1 in zip(edges[::2], edges[1::2]))
        out[name] = [int(copies), len(lines)]
    (e, _), (o, _) = out["even"], out["odd"]
    out["torn"] = ("even" if e >= FIELD_COPY_LEAST and e >= FIELD_COPY_LEAD * o else
                   "odd" if o >= FIELD_COPY_LEAST and o >= FIELD_COPY_LEAD * e else "")
    return out


def unlike(g, y: int, step: int) -> float:
    """How far line y of a grey frame `g` is from the lines `step` rows
    above and below it -- the smaller of the two: a picture's horizontal
    edge is like the line on one side of it, a dropout is like neither."""
    import numpy as np
    h = g.shape[0]
    up = y - step if y >= step else y + step
    down = y + step if y + step < h else y - step
    return float(min(np.abs(g[y] - g[up]).mean(), np.abs(g[y] - g[down]).mean()))


def plan_fill(frames: list, field: str, a: int, b: int) -> dict:
    """Which rows to fill, over the event's frames: the detected rows a-b
    widened by FILL_MARGIN, then grown line by line of the damaged field --
    up to GROW_REACH rows beyond the detected ones -- while the next line is
    unlike the other field's lines either side of it (GROW_FACTOR, against
    the frame's typical line); and, within those rows, the runs of BOTH_RUN
    or more lines of the other field unlike their own field's lines -- the
    other field damaged too, where a field fill cannot mend the picture. A
    band of the other field alike from line to line shows in the repaired
    picture without being named here.
    {"fill": [lo, hi], "both": [[first, last], ...] on any frame,
    "both_by_frame": [the runs on each frame]}"""
    import numpy as np
    p = 0 if field == "even" else 1
    lo, hi = max(0, a - FILL_MARGIN), min(cu.H - 1, b + FILL_MARGIN)
    grey = [f.astype(np.float32).mean(axis=2) for f in frames]
    for g in grey:
        h = g.shape[0]
        near = [unlike(g, y, 1) for y in range(h)]
        typical = float(np.median(near[p::2]))
        limit = max(GROW_FACTOR * typical, typical + GROW_FLOOR)
        y = hi + 1 if (hi + 1) % 2 == p else hi + 2
        while y <= min(h - 1, b + GROW_REACH) and near[y] > limit:
            hi, y = y, y + 2
        y = lo - 1 if (lo - 1) % 2 == p else lo - 2
        while y >= max(0, a - GROW_REACH) and near[y] > limit:
            lo, y = y, y - 2
    by_frame = []
    for g in grey:
        own = {y: unlike(g, y, 2) for y in range(1 - p, g.shape[0], 2)}
        typical = float(np.median(list(own.values())))
        limit = max(GROW_FACTOR * typical, typical + BOTH_FLOOR)
        by_frame.append(field_runs(y for y in range(lo, hi + 1) if y % 2 != p and own[y] > limit))
    return {"fill": [lo, hi], "both": all_runs(by_frame), "both_by_frame": by_frame}


def field_runs(lines) -> list[list[int]]:
    """The runs of BOTH_RUN or more lines of one field among `lines`, as
    [[first, last], ...]."""
    runs: list[list[int]] = []
    for y in sorted(lines):
        if runs and y - runs[-1][1] == 2:
            runs[-1][1] = y
        else:
            runs.append([y, y])
    return [r for r in runs if (r[1] - r[0]) // 2 + 1 >= BOTH_RUN]


def all_runs(by_frame: list[list[list[int]]]) -> list[list[int]]:
    """The runs of the frames' runs together: the rows damaged on any frame."""
    return field_runs({y for runs in by_frame for a, b in runs for y in range(a, b + 1, 2)})


def fill_id(item: dict) -> str:
    """The fills a preview shows, as a verdict records it: given on other
    fills, a verdict is not this one's. Each frame of an event is filled on
    its own other-field damage, so an event of several frames names the
    frame of each run -- and of each fill, where the frames' fills differ
    (a measured finding's); a measured finding names the clean frames it was
    filled from as well, and a line one its own where they are not the frames
    either side of it. The capture the pictures were drawn from is named
    by its digest (bf.capture_digest): a verdict on another capture's
    pictures is not this one's. A fill from the neighbouring frames that
    follows what moves between them visibly (following) says so: where
    nothing moves it is their plain average, as a verdict before was
    given on."""
    if not item.get("fill"):
        return ""
    first = (item.get("run") or [item.get("frame", 0)])[0]
    per = item.get("both_by_frame") or [item.get("both") or []]
    at = (lambda k: "") if len(per) == 1 else (lambda k: f" f{first + k}")
    fills = item.get("fill_by_frame") or [[item["fill"]]]
    spans = lambda ranges: ",".join(f"{a}-{b}" for a, b in ranges) or "none"
    if all(f == fills[0] for f in fills):
        rows = spans(fills[0])
    else:
        rows = " ".join(f"f{first + k} {spans(f)}" for k, f in enumerate(fills))
    both = "".join(f" both{at(k)} {a}-{b}" for k, runs in enumerate(per) for a, b in runs)
    # The frames it is filled from: a measured finding's always, each frame's
    # own where a scene change parts them; a line's where they are not the
    # frames either side of it.
    usual = [item.get("frame", 0) - 1, item.get("frame", 0) + item.get("frames", 1)]
    sources = item.get("neighbours")
    pair = " from " + " ".join(f"f{x}" for x in sources) \
        if sources is not None and (item.get("measured") or sources != usual) else ""
    per = item.get("refs_by_frame") or []
    if any(refs != sources for refs in per):
        pair += " each from " + " ".join(f"f{first + k}:" + "+".join(f"f{x}" for x in refs) for k, refs in enumerate(per))
    grown = " grown" if item.get("grown") else ""
    moving = " moving" if item.get("moving") else ""
    capture = f" capture {item['capture']}" if item.get("capture") else ""
    return f"{FILL_VERSION} {item['field']} {rows}{both}{pair}{grown}{moving}{capture}"


def line_up(target, frame, rows, reach: int = 1, odd: bool = False, every: int = 1) -> tuple[float, int, int]:
    """(residual, dy, dx): the shift that brings `frame` (grey) closest to
    `target` (grey) on `rows`, the mean difference left there; tried up to
    SHIFT_DY and SHIFT_DX, `reach` times as far for a frame that many frames
    away. dy is even, so each field stays itself -- or, `odd`, odd: a
    picture that moved by a line lines up only so, each field meeting the
    other, a field's time apart. Compared on `every` column -- 2 for the
    many line-ups of measuring, the shift still to the column."""
    import numpy as np
    h, w = target.shape
    rows = np.asarray(rows)
    ref = np.ascontiguousarray(target[rows, SHIFT_MARGIN:w - SHIFT_MARGIN:every])
    n = ref.shape[1]
    reach_x = SHIFT_DX * reach
    diff = np.empty_like(ref)
    best = None
    reach_y = SHIFT_DY * reach
    for dy in (range(-reach_y + 1, reach_y, 2) if odd else range(-reach_y, reach_y + 1, 2)):
        # The rows shifted, their edge columns repeated out to the farthest
        # shift, and split into the `every` sets of columns a comparison
        # can take: each shift is then a plain slice of one of them.
        src = np.pad(frame[np.clip(rows + dy, 0, h - 1)], ((0, 0), (reach_x, reach_x)), mode="edge")
        phases = [np.ascontiguousarray(src[:, p::every]) for p in range(every)]
        for dx in range(-reach_x, reach_x + 1):
            start = reach_x + SHIFT_MARGIN + dx
            np.subtract(phases[start % every][:, start // every:start // every + n], ref, out=diff)
            e = float(np.abs(diff, out=diff).mean())
            if best is None or e < best[0]:
                best = (e, dy, dx)
    return best


def shifted(frame, dy: int, dx: int):
    """`frame` sampled at (y + dy, x + dx), the edges repeated."""
    import numpy as np
    h, w = frame.shape[:2]
    return frame[np.clip(np.arange(h) + dy, 0, h - 1)][:, np.clip(np.arange(w) + dx, 0, w - 1)]


def following(lined: list, at: float):
    """The clean frames either side of a damaged one (`lined`: the one
    before, then the one after, each lined up with it, as floats), `at` of
    the way from the first to the second: their average where they agree;
    where something in the picture moves between them -- they differ by
    MOTION_LOW levels, averaged over MOTION_BLUR pixels square, wholly so
    from MOTION_HIGH -- each field moved along the motion between them
    (dense optical flow, found both ways) to that moment, the nearer frame
    weighed the more: one picture of what moves, never the two an average
    leaves. Lining up shifts a whole frame; it cannot follow a person
    walking. (the picture as floats; how far each pixel of it is from the
    average, grey, where a television shows the picture -- zero elsewhere,
    and where nothing moves)"""
    import cv2
    import numpy as np
    a, b = lined
    plain = (a + b) / 2
    h, w = plain.shape[:2]
    apart = cv2.blur(np.abs(a.mean(axis=2) - b.mean(axis=2)), (MOTION_BLUR, MOTION_BLUR))
    weight = np.clip((apart - MOTION_LOW) / (MOTION_HIGH - MOTION_LOW), 0, 1).astype(np.float32)
    if not weight.any():
        return plain, np.zeros((h, w), np.float32)
    dis = cv2.DISOpticalFlow_create(cv2.DISOPTICAL_FLOW_PRESET_MEDIUM)
    moving = np.empty_like(plain)
    for p in (0, 1):
        fa, fb = np.ascontiguousarray(a[p::2]), np.ascontiguousarray(b[p::2])
        rows = fa.shape[0]
        # A field is half the picture's height: its motion is found on it
        # stretched to that height, then halved back to the field's lines.
        tall = [cv2.resize(np.clip(f.mean(axis=2), 0, 255).astype(np.uint8), (w, 2 * rows),
                           interpolation=cv2.INTER_LINEAR) for f in (fa, fb)]
        ab, ba = (np.ascontiguousarray(dis.calc(x, y, None)[::2]) for x, y in (tall, tall[::-1]))
        ab[..., 1] /= 2
        ba[..., 1] /= 2
        gx, gy = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(rows, dtype=np.float32))

        def moved_by(f, flow):
            return cv2.remap(f, gx + flow[..., 0], gy + flow[..., 1], cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
        moving[p::2] = (1 - at) * moved_by(fa, -at * ab) + at * moved_by(fb, -(1 - at) * ba)
    out = plain + weight[..., None] * (moving - plain)
    moved = np.abs(out - plain).mean(axis=2)
    moved[:, :MEASURE_MARGIN] = 0
    moved[:, w - MEASURE_MARGIN:] = 0
    moved[:bf.cls.TOP_LINE_ROWS] = 0
    moved[bf.FILL_BOTTOM_OVERSCAN:] = 0
    return out, moved


def moved_on(moved, field: str, fills: list, both: list) -> bool:
    """Whether a frame's fill from the neighbouring frames follows motion
    visibly (`moved`, following's): the pixels it fills -- its field's
    lines of `fills`, and every line of `both` -- within some MOVED_BLOCK,
    MOVED_LEVELS from the plain average on average."""
    import cv2
    import numpy as np
    if moved is None:
        return False
    p = 0 if field == "even" else 1
    filled = np.zeros(moved.shape, np.float32)
    for a, b in fills:
        filled[a + (a - p) % 2:b + 1:2] = 1
    for a, b in both:
        filled[a:b + 1] = 1
    ksize = (MOVED_BLOCK[1], MOVED_BLOCK[0])
    share = cv2.blur(filled, ksize)
    mean = cv2.blur(moved * filled, ksize) / np.maximum(share, 1e-6)
    return bool((mean[share > 0.2] >= MOVED_LEVELS).any())


def lined_up(frame, neighbours: list, field: str, fill: list[int], both: list[list[int]] | None = None,
             at: float | None = None):
    """The neighbouring frames (the nearest outside the event, before and
    after), each shifted to line up with `frame`, and averaged -- following
    what moves between them (following), `at` of the way from the one
    before to the one after, where there are both. They are
    lined up on the rows within SHIFT_ROWS of the fill, outside it -- and,
    once the other field's damage is known (`both`), on that field's lines
    within the fill as well, but those: the clean field over the very rows
    to fill is the surest guide to where they lie. (the mean as floats, or
    None without neighbours; [[residual, dy, dx] per neighbour]; how far
    following moved it from the plain average, or None)"""
    import numpy as np
    lo, hi = fill
    p = 0 if field == "even" else 1
    rows = [y for y in range(max(0, lo - SHIFT_ROWS), min(cu.H, hi + 1 + SHIFT_ROWS)) if not lo <= y <= hi]
    if both is not None:
        spoiled = {y for a, b in both for y in range(a, b + 1)}
        rows = sorted(rows + [y for y in range(lo, hi + 1) if y % 2 != p and y not in spoiled])
    if len(rows) < 8:                     # the fill spans the picture: its other field's lines, then
        rows = [y for y in range(lo, hi + 1) if y % 2 != p]
    grey = frame.astype(np.float32).mean(axis=2)
    lined, shifts = [], []
    for n in neighbours:
        e, dy, dx = line_up(grey, n.astype(np.float32).mean(axis=2), rows)
        shifts.append([round(e, 2), dy, dx])
        lined.append(shifted(n, dy, dx).astype(np.float32))
    if at is not None and len(lined) == 2:
        mean, moved = following(lined, at)
        return mean, shifts, moved
    return (sum(lined) / len(lined) if lined else None), shifts, None


def damaged_too(frame, mean, field: str, fill: list[int]) -> list[list[int]]:
    """The runs of BOTH_RUN or more lines of the other field, within the
    fill, far from the lined-up neighbouring frames (`mean`): APART_FACTOR
    times the typical line within SHIFT_ROWS outside the fill, and by
    APART_FLOOR levels more -- the other field damaged too."""
    import numpy as np
    lo, hi = fill
    p = 0 if field == "even" else 1
    g = frame.astype(np.float32)
    apart = lambda y: float(np.abs(g[y] - mean[y]).mean())
    outside = [apart(y) for y in range(max(0, lo - SHIFT_ROWS), min(cu.H, hi + 1 + SHIFT_ROWS))
               if y % 2 != p and not lo <= y <= hi]
    if not outside:
        return []
    typical = float(np.median(outside))
    limit = max(APART_FACTOR * typical, typical + APART_FLOOR)
    return field_runs(y for y in range(lo, hi + 1) if y % 2 != p and apart(y) > limit)


def neighbour_fills(frames: list, neighbours: list, field: str, fill: list[int], both_by_frame: list):
    """Each damaged frame repaired from the neighbouring frames on its own:
    lined up with them, its other field's damage found beside them
    (damaged_too), lined up again on its clean lines and filled -- one
    frame's damage never takes another frame's clean lines; with a frame
    either side, the fill follows what moves between them to each frame's
    moment (following), the damage found beside their plain average. ([the repaired frame], [its runs of the other field
    damaged too], [its shifts, lined_up's], [whether its fill follows
    motion visibly, moved_on]), each per frame; without neighbours, the
    frames unchanged, with the runs given (plan_fill's), no shifts, and
    nothing followed."""
    if not neighbours:
        return ([f.copy() for f in frames], [list(runs) for runs in both_by_frame], [[] for _ in frames],
                [False for _ in frames])
    out, by_frame, shifts, moving = [], [], [], []
    for k, f in enumerate(frames):
        mean, _, _ = lined_up(f, neighbours, field, fill)
        # Beside the neighbouring frames, the other field's damage shows for
        # what it is: lines far from them, not merely unlike the lines beside.
        both = damaged_too(f, mean, field, fill)
        mean, lined, moved = lined_up(f, neighbours, field, fill, both, (k + 1) / (len(frames) + 1))
        out.append(neighbour_fill(f, mean, field, fill, both))
        by_frame.append(both)
        shifts.append(lined)
        moving.append(moved_on(moved, field, [fill], both))
    return out, by_frame, shifts, moving


def neighbour_fill(frame, mean, field: str, fill: list[int], both: list[list[int]]):
    """`frame` with the damaged field's lines on the rows `fill` -- and both
    fields' on the rows `both`, where the other is damaged too -- taken from
    the lined-up neighbouring frames (`mean`, lined_up): the field keeps its
    full detail. Without neighbours, the frame unchanged."""
    import numpy as np
    out = frame.copy()
    if mean is None:
        return out
    p = 0 if field == "even" else 1
    spoiled = {y for a, b in both for y in range(a, b + 1)}
    take = np.clip(np.rint(mean), 0, 255).astype(np.uint8)
    for y in range(fill[0], fill[1] + 1):
        if y % 2 == p or y in spoiled:
            out[y] = take[y]
    return out


# ---------------------------------------------------------------- measuring

def apart_from(frame, refs: list, reaches: list[int], rows, at: float | None = None):
    """The frames `refs`, each shifted to line up with `frame` on `rows`
    (line_up, reaching as many times as far as it is frames away, up to
    SHIFT_REACH, by whichever shift, even or odd, lines it up the closer),
    and averaged -- the mean, of two either side of it (`at`: its moment,
    that much of the way from the first to the second), following what
    moves between them (following), the distances still from their plain
    average;
    and per row, how far the frame is from them -- the mean difference,
    MEASURE_MARGIN columns at either side left out -- or, where nearer, from
    them each lined up by an even shift: a picture that moved by a line is
    near only by an odd one, but a picture in motion is nearer with each
    field meeting itself than the other, a field's time apart; damage is far
    either way. NaN on the rows a shift leaves without a picture, and on the
    overscan (the first TOP_LINE_ROWS lines and those from
    FILL_BOTTOM_OVERSCAN down), whose noise a television does not show.
    (the rows' distances, the mean as floats, [[residual, dy, dx] per ref],
    how far following moved the mean from the plain average, or None)"""
    import numpy as np
    g = frame.astype(np.float32).mean(axis=2)
    h = frame.shape[0]
    m = MEASURE_MARGIN
    fits = []
    for ref, reach in zip(refs, reaches):
        grey = ref.astype(np.float32).mean(axis=2)
        reach = min(reach, SHIFT_REACH)
        even = line_up(g, grey, list(rows), reach, every=2)
        fits.append((even, min(even, line_up(g, grey, list(rows), reach, odd=True, every=2))))

    def lined(shifts, at=None):
        lost = np.zeros(h, bool)
        for _, dy, _ in shifts:
            if dy > 0:
                lost[h - dy:] = True
            elif dy < 0:
                lost[:-dy] = True
        each = [shifted(ref, dy, dx).astype(np.float32) for ref, (_, dy, dx) in zip(refs, shifts)]
        mean = sum(each) / len(each)
        score = np.abs(frame[:, m:-m].astype(np.float32) - mean[:, m:-m]).mean(axis=(1, 2))
        score[lost] = np.nan
        if at is not None and len(each) == 2:
            return score, *following(each, at)
        return score, mean, None
    best = [b for _, b in fits]
    score, mean, moved = lined(best, at)
    score = np.fmin(score, lined([e for e, _ in fits])[0])
    score[:bf.cls.TOP_LINE_ROWS] = np.nan
    score[bf.FILL_BOTTOM_OVERSCAN:] = np.nan
    return score, mean, [[round(e, 2), dy, dx] for e, dy, dx in best], moved


def typical_lines(score) -> list[float]:
    """Each field's typical line, even then odd: the median of its lines'
    distances."""
    import numpy as np
    return [float(np.nanmedian(score[p::2])) for p in (0, 1)]


def far_lines(score, base: float) -> list[list[list[int]]]:
    """[the even field's runs, the odd field's]: the runs of BOTH_RUN or
    more lines of each whose distance is APART_FACTOR times `base`, and
    APART_FLOOR levels more -- each grown over its field's lines beside it
    while they are GROW_FACTOR times `base`, and GROW_FLOOR levels more: a
    band of damage is fainter at its edges than at its middle."""
    import numpy as np
    s = np.nan_to_num(score, nan=0.0)
    high = max(APART_FACTOR * base, base + APART_FLOOR)
    return grown_runs([field_runs(y for y in range(p, len(s), 2) if s[y] > high) for p in (0, 1)], score, base)


def grown_runs(runs: list, score, base: float) -> list[list[list[int]]]:
    """Runs of lines ([even, odd]), each grown over its field's lines beside
    it while they are GROW_FACTOR times `base`, and GROW_FLOOR levels more."""
    import numpy as np
    s = np.nan_to_num(score, nan=0.0)
    low = max(GROW_FACTOR * base, base + GROW_FLOOR)
    out = []
    for p in (0, 1):
        grown: set[int] = set()
        for a, b in runs[p]:
            while a - 2 >= 0 and s[a - 2] > low:
                a -= 2
            while b + 2 < len(s) and s[b + 2] > low:
                b += 2
            grown.update(range(a, b + 1, 2))
        out.append(field_runs(grown))
    return out


def rows_apart(frame, picture):
    """Per row, how far `frame` is from `picture` -- the mean difference,
    MEASURE_MARGIN columns at either side left out; NaN on the overscan."""
    import numpy as np
    m = MEASURE_MARGIN
    score = np.abs(frame[:, m:-m].astype(np.float32) - picture[:, m:-m]).mean(axis=(1, 2))
    score[:bf.cls.TOP_LINE_ROWS] = np.nan
    score[bf.FILL_BOTTOM_OVERSCAN:] = np.nan
    return score


def quiet_line(score) -> float:
    """A frame's quiet line: the QUIET_SHARE percentile of each field's
    lines' distances, the smaller."""
    import numpy as np
    return min(float(np.nanpercentile(score[p::2], QUIET_SHARE)) for p in (0, 1))


def faint_rows(score, base: float, within):
    """The lines within `within` (a mask) GROW_FACTOR times `base` and
    GROW_FLOOR levels more, in runs of BOTH_RUN or more of a field: damage
    fainter than far_lines asks for, looked for only where damage is known
    to be -- each line in its own field, so a field's damage does not
    count against the other. A mask."""
    import numpy as np
    s = np.nan_to_num(score, nan=0.0)
    low = max(GROW_FACTOR * base, base + GROW_FLOOR)
    far = (s > low) & within
    out = np.zeros(len(s), bool)
    for p in (0, 1):
        for a, b in field_runs(y for y in range(p, len(s), 2) if far[y]):
            out[a:b + 1:2] = True
    return out


def grown_from(score, base: float, seeds: tuple[int, int]):
    """The rows a finding's detected rows (`seeds`) are damaged over: each
    run of line pairs among them whose either line is GROW_FACTOR times
    `base` and GROW_FLOOR levels more, grown pair by pair while the next
    pair is so too -- a band the detector found the strongest rows of,
    followed out to its fainter edges in both fields; stretches apart
    within the detected rows kept apart, never the clean rows between them
    taken in. A mask; empty when no seed row is so far."""
    import numpy as np
    s = np.nan_to_num(score, nan=0.0)
    low = max(GROW_FACTOR * base, base + GROW_FLOOR)
    pairs = np.maximum(s[0::2], s[1::2]) > low
    a, b = seeds[0] // 2, min(seeds[1] // 2, len(pairs) - 1)
    out = np.zeros(len(s), bool)
    k = a
    while k <= b:
        if not pairs[k]:
            k += 1
            continue
        lo = hi = k
        while lo - 1 >= 0 and pairs[lo - 1]:
            lo -= 1
        while hi + 1 < len(pairs) and pairs[hi + 1]:
            hi += 1
        out[2 * lo:2 * hi + 2] = True
        k = hi + 1
    return out


def outward_damage(frame, outward: list, within=None):
    """The rows of a frame beside a finding far from any of the frames
    further out (`outward`: the next frame out, then the one after it, each
    lined up with it), in runs of lines, judged against the typical line of
    its cleaner field -- the picture's own motion moves both fields alike,
    and a field damaged as a whole cannot hide itself in its own typical
    line: a mask of the rows, None with nothing further out. Agreeing with
    the next frame out does not show a line clean, for that frame may carry
    the same damage; and the frame further in is never asked, for it may
    carry the finding's. Within the rows `within` (a mask), where damage is
    known to be, fainter damage counts too (faint_rows)."""
    import numpy as np
    far = None
    for reach, other in enumerate(outward, 1):
        score = apart_from(frame, [other], [reach], MEASURE_ROWS)[0]
        far = score if far is None else np.fmax(far, score)
    if far is None:
        return None
    rows = np.zeros(frame.shape[0], bool)
    base = min(typical_lines(far))
    for runs in far_lines(far, base):
        for a, b in runs:
            rows[a:b + 1] = True
    if within is not None:
        rows |= faint_rows(far, base, within)
    return rows


def across_cut(edge, frame, reach: int, beyond) -> bool:
    """Whether `frame` is across a scene change from `edge`, the run's frame
    nearest it, `reach` frames away: in both fields its typical line is
    CUT_FACTOR times as far from the edge frame as from `beyond`, the next
    frame out, and CUT_FLOOR levels more -- another picture, which no
    damage makes; a field damaged as a whole leaves the other field alike."""
    near = typical_lines(apart_from(frame, [beyond], [1], MEASURE_ROWS)[0])
    far = typical_lines(apart_from(frame, [edge], [reach], MEASURE_ROWS)[0])
    return all(far[p] > max(CUT_FACTOR * near[p], near[p] + CUT_FLOOR) for p in (0, 1))


def damaged_frame(frame, outward: list, within=None) -> bool:
    """Whether a frame beside a finding is damaged as well (outward_damage)
    -- on the rows `within` (a mask), when given: a frame need only be clean
    where it is to fill, and there it must be clean of fainter damage too."""
    rows = outward_damage(frame, outward, within)
    if rows is None:
        return False
    return bool((rows & within).any() if within is not None else rows.any())


def held_far_runs(score, lines: set[int]) -> bool:
    """Whether a run of `lines` is far, by `score` (far_lines)."""
    runs = far_lines(score, min(typical_lines(score)))
    return any(field_runs(y for r0, r1 in runs[p] for y in range(r0, r1 + 1, 2) if y in lines) for p in (0, 1))


def held_far(frame, other, reach: int, lines: set[int]) -> bool:
    """Whether a run of a frame's `lines` is far from `other`, lined up with
    it `reach` frames away."""
    return held_far_runs(apart_from(frame, [other], [reach], MEASURE_ROWS)[0], lines)


def held_damage(frames: dict, run: list[int]) -> list[int]:
    """`run` ([first, last] frame numbers) grown over damage held unchanged
    across its ends: the lines the frame beside it repeats, unshifted,
    within REPEAT_LIMIT, from the frame at its end -- each followed through
    every frame that goes on repeating it, both ways, across the run as well
    -- that are far from a frame where the hold ends, lined up with it as
    the frames apart they are: the
    held picture there unlike the pictures before and after it -- each
    such frame settled, like the frame past it in turn on those lines, for
    one unlike both is itself the damage. Grown again over what is held
    across its new ends. A capture that holds a damaged
    picture shows its very lines again, frame after frame, and beside each
    other they look clean; a picture taken again differs by its noise. A
    hold not seen to end, on either side, among the frames read is not
    judged: a still picture repeats too, until it changes."""
    import numpy as np
    m = MEASURE_MARGIN
    repeats = {}
    for f, x in frames.items():
        nxt = frames.get(f + 1)
        if x is not None and nxt is not None:
            same = np.abs(x[:, m:-m].astype(np.float32) - nxt[:, m:-m].astype(np.float32)).mean(axis=(1, 2))
            same = same <= REPEAT_LIMIT
            same[:bf.cls.TOP_LINE_ROWS] = False
            same[bf.FILL_BOTTOM_OVERSCAN:] = False
            repeats[f] = same
    lo, hi = run
    while True:
        holds: dict[tuple[int, int], set[int]] = {}
        for f in (lo - 1, hi):
            for y in np.flatnonzero(repeats[f]) if f in repeats else []:
                a, b = f, f + 1
                while a - 1 in repeats and repeats[a - 1][y]:
                    a -= 1
                while b in repeats and repeats[b][y]:
                    b += 1
                holds.setdefault((a, b), set()).add(int(y))
        grown = False
        for (a, b), lines in holds.items():
            if lo <= a and b <= hi:
                continue
            # Where the hold ends, the frame past it -- read, not repeating
            # it, and settled: like the frame past it in turn on the held
            # lines. One unlike both is itself the damage, and says nothing
            # of the hold.
            far = None
            for x, seen, beyond in ((a - 1, a - 1 in repeats, a - 2), (b + 1, b in repeats, b + 2)):
                if not seen:
                    continue
                if frames.get(beyond) is not None and held_far(frames[x], frames[beyond], 1, lines):
                    continue
                score = apart_from(frames[a], [frames[x]], [abs(x - a)], MEASURE_ROWS)[0]
                far = score if far is None else np.fmin(far, score)
            if far is not None and held_far_runs(far, lines):
                lo, hi, grown = min(lo, a), max(hi, b), True
        if not grown:
            return [lo, hi]


def measure_frames(frames: dict, first: int, n: int, seeds: tuple[int, int] | None = None,
                   marked: dict | None = None, avoid=()) -> dict:
    """A finding the detector named no field for (bf.MEASURED_KINDS),
    measured on the capture's frames around it (`frames`: frame number ->
    picture, None where unread). The frames damaged: the finding's, those
    across which damage is held unchanged (held_damage), and those beside
    them damaged as well (damaged_frame, judged against the frames further
    out), up to BRACKET_REACH either side -- the search stops at a frame
    that cannot be read, or with nothing further out to judge by -- and the
    nearest clean frame either side, the pair the damage is measured
    against and filled from. A side with no frame clean all over within
    reach is left out, never a frame found damaged taken instead -- its
    damaged frames joining the run up to the nearest frame clean on the
    rows the run is damaged on; with none either side, the frames next to
    the run stand in. Then on each damaged frame, lined up with that pair,
    the runs of
    lines far from it, judged against the smaller of how far the
    clean pair are from each other and the frame's cleaner field's typical
    line -- neither of which the damage raises -- and whether a field is
    damaged as a whole: its typical line WHOLE_FACTOR times the other's.
    {"run": [first, count], "pair": [frame numbers], "clean": [whether each
    of them was found clean], "refs": per frame, those of the pair on its
    side of any scene change within the finding (none: nothing measured or
    filled there), "frames", "means", "shifts", "runs": per frame [even, odd],
    "whole": per frame [even, odd], "moved": per frame, how far following
    moved its mean -- the pair's picture to fill from, following what moves
    between them (following), so a person walking shows once in the fill,
    not twice -- from the plain average (None: not followed), "apart": the
    frames marked that the run does not take in, each with why}.
    FramesUnread with no frame either
    side to measure against. A finding's detected rows (`seeds`) are known
    damage: grown out from (grown_from) to the rows the clean frames are
    judged on, fainter damage counting there (faint_rows), and filled on
    each frame of the run where its damage is fainter too; and each frame's
    damage found is followed on, line by line, while the line is far from
    the pair's picture following what moves between them, judged against
    the frame's quiet line (quiet_line) -- a smear fainter than the pair
    are from each other, which people walking would match. Rows you marked
    (`marked`: frame -> [[first, last], ...]) are known damage on your word:
    a frame marked within BRACKET_REACH of the finding's, every frame from
    the run to it read, is one of the run, never filled from, and the clean frames are chosen clean on the rows
    marked, fainter damage counting there -- and found on the run's other
    frames there. A frame marked for another finding (`avoid`, frame
    numbers) is never a clean frame either, but joins no run: it is that
    finding's to repair, and on it, where a run takes it in, nothing is
    found or filled."""
    import numpy as np

    def side(start, step, within=None):
        edge = start - step
        for f in range(start, start + step * BRACKET_REACH, step):
            outward = []
            for x in (f + step, f + 2 * step):
                if frames.get(x) is None:
                    break
                outward.append(frames[x])
            if frames.get(f) is None or not outward or across_cut(frames[edge], frames[f], abs(f - edge), outward[0]):
                break
            if (marked or {}).get(f) or f in avoid:
                continue
            if not damaged_frame(frames[f], outward, within):
                return f
        return None

    def beside(f, edge):
        """The frame next to the run, to stand in: read, and not across a
        scene change from it."""
        nxt = frames.get(f + (f - edge))
        if (marked or {}).get(f) or f in avoid or frames.get(f) is None \
                or (nxt is not None and across_cut(frames[edge], frames[f], 1, nxt)):
            return None
        return f
    held = held_damage(frames, [first, first + n - 1])
    # A frame you marked joins the run, the nearest first, when every frame
    # from the run to it can be read; one that cannot is kept apart, with why.
    apart: dict[int, str] = {}
    for f in sorted((f for f, rows in (marked or {}).items() if rows), key=lambda f: abs(f - first)):
        if not first - BRACKET_REACH <= f <= first + n - 1 + BRACKET_REACH:
            apart[f] = f"it is more than {BRACKET_REACH} frames from the finding's"
            continue
        lo, hi = min(held[0], f), max(held[1], f)
        gap = [x for x in range(lo, hi + 1) if frames.get(x) is None]
        if gap:
            apart[f] = ("that frame could not be read" if f in gap
                        else f"f{gap[0]}, between it and the finding's, could not be read")
            continue
        held = [lo, hi]
    before, after = side(held[0] - 1, -1), side(held[1] + 1, 1)
    clean_before, clean_after = before is not None, after is not None
    ends: dict[int, int] = {}
    if clean_before != clean_after:
        # One side has no frame clean all over within reach: where the run's
        # damage ends there is the nearest frame clean on the rows the run is
        # damaged on, against the clean side -- the frames before it join the
        # run, and their damage the rows to be clean on, searched again until
        # the frame found holds. It is not filled from: a frame in a damaged
        # stretch may share its neighbours' fainter damage, unseen beside them.
        found, step = (before, 1) if clean_before else (after, -1)
        need = np.zeros(frames[found].shape[0], bool)
        seen: set[int] = set()
        span, other = range(held[0], held[1] + 1), None
        for _ in range(BRACKET_REACH):
            for x in (x for x in span if x not in seen and frames.get(x) is not None):
                seen.add(x)
                score = apart_from(frames[x], [frames[found]], [abs(x - found)], MEASURE_ROWS)[0]
                typical = typical_lines(score)
                for p, runs in enumerate(far_lines(score, min(typical))):
                    if typical[p] > max(WHOLE_FACTOR * typical[1 - p], typical[1 - p] + WHOLE_FLOOR):
                        need[:] = True
                    for a, b in widened(runs):
                        need[a:b + 1] = True
            if not need.any():
                break
            got = side(held[1] + 1, 1, need) if clean_before else side(held[0] - 1, -1, need)
            if got is None or got == other:
                other = got
                break
            other = got
            span = range(held[1] + 1, other) if clean_before else range(other + 1, held[0])
        if other is not None:
            ends[1 if clean_before else -1] = other
    if before is None and after is None:
        # No clean frame either side: the frames next to the run stand in.
        before, after = beside(held[0] - 1, held[0]), beside(held[1] + 1, held[1])
    sides = [(f, clean) for f, clean in ((before, clean_before), (after, clean_after)) if f is not None]
    if not sides:
        raise FramesUnread(f"no frame either side of frame(s) {first}-{first + n - 1} could be read, "
                           "or of the same scene")
    # A scene change within the finding's own frames -- the search never
    # crosses one beyond them -- parts the run: each frame is measured
    # against, and filled from, only the clean frames on its own side of it.
    cuts = [k for k in range(held[0], held[1])
            if frames.get(k + 2) is not None and across_cut(frames[k], frames[k + 1], 1, frames[k + 2])]

    def own_side(x, refs):
        return [c for c in refs if not any(min(c, x) <= k < max(c, x) for k in cuts)]
    need = None
    if seeds is not None:
        # The finding's detected rows followed out to the band's fainter
        # edges, in both fields, against the frames found so far: the rows
        # the clean frames must be clean on, fainter damage counting there --
        # searched for again so -- and the rows fainter damage is filled on.
        found = [f for f, _ in sides]
        grown = np.zeros(frames[found[0]].shape[0], bool)
        for x in range(first, first + n):
            refs = own_side(x, found)
            if frames.get(x) is not None and refs:
                score = apart_from(frames[x], [frames[c] for c in refs], [abs(x - c) for c in refs], MEASURE_ROWS)[0]
                grown |= grown_from(score, min(typical_lines(score)), seeds)
        if grown.any():
            need = np.zeros_like(grown)
            for y in np.flatnonzero(grown):
                need[max(0, y - FILL_MARGIN):y + FILL_MARGIN + 1] = True
    # The rows you marked are known damage as well.
    for rows in (marked or {}).values():
        for a, b in rows:
            if need is None:
                need = np.zeros(frames[held[0]].shape[0], bool)
            need[max(0, a):b + 1] = True
    if need is not None:
        before, after, ends = side(held[0] - 1, -1, need), side(held[1] + 1, 1, need), {}
        clean_before, clean_after = before is not None, after is not None
        if before is None and after is None:
            before, after = beside(held[0] - 1, held[0]), beside(held[1] + 1, held[1])
        sides = [(f, clean) for f, clean in ((before, clean_before), (after, clean_after)) if f is not None]
    pair, clean = [f for f, _ in sides], [c for _, c in sides]
    lo = before + 1 if before is not None else (ends[-1] + 1 if -1 in ends else held[0])
    hi = after - 1 if after is not None else (ends[1] - 1 if 1 in ends else held[1])
    between = float("inf")
    if len(pair) == 2:
        between = float(np.nanmedian(apart_from(frames[before], [frames[after]], [after - before], MEASURE_ROWS)[0]))
    out = {"run": [lo, hi - lo + 1], "pair": pair, "clean": clean, "refs": [],
           "frames": [frames[x] for x in range(lo, hi + 1)], "means": [], "shifts": [], "runs": [], "whole": [],
           "moved": [], "apart": apart}
    for x in range(lo, hi + 1):
        refs = own_side(x, pair)
        out["refs"].append(refs)
        if not refs or x in avoid:
            for key, value in (("means", None), ("shifts", []), ("runs", [[], []]), ("whole", [False, False]),
                               ("moved", None)):
                out[key].append(value)
            continue
        reference = between if len(refs) == 2 else float("inf")
        at = (x - refs[0]) / (refs[1] - refs[0]) if len(refs) == 2 else None
        rows = list(MEASURE_ROWS)
        for _ in range(2):
            score, mean, shifts, moved = apart_from(frames[x], [frames[c] for c in refs], [abs(x - c) for c in refs],
                                                    rows, at)
            typical = typical_lines(score)
            runs = far_lines(score, min(reference, *typical))
            if need is not None:
                faint = faint_rows(score, min(reference, *typical), need)
                runs = [field_runs({y for a, b in runs[p] for y in range(a, b + 1, 2)}
                                   | {y for y in range(p, len(faint), 2) if faint[y]}) for p in (0, 1)]
            whole = [typical[p] > max(WHOLE_FACTOR * typical[1 - p], typical[1 - p] + WHOLE_FLOOR) for p in (0, 1)]
            # Lined up again on the lines found clean: the damage pulls a
            # shift toward itself.
            spoiled = {y for p in (0, 1) for a, b in runs[p] for y in range(a, b + 1, 2)}
            rows = [y for y in MEASURE_ROWS if y not in spoiled and not whole[y % 2]] or list(MEASURE_ROWS)
        if seeds is not None and moved is not None:
            # Asked for: the damage found grown on, line by line, while the
            # line is far from the clean pair's picture following what moves
            # between them, judged against the frame's quiet line -- damage
            # fainter than the clean pair are from each other, three frames
            # apart, where people walking need not count as damage.
            followed = rows_apart(frames[x], mean)
            runs = grown_runs(runs, followed, quiet_line(followed))
        for key, value in (("means", mean), ("shifts", shifts), ("runs", runs), ("whole", whole), ("moved", moved)):
            out[key].append(value)
    return out


def measure(dv: str, first: int, n: int, seeds: tuple[int, int] | None = None, marked: dict | None = None,
            avoid=()) -> dict:
    """measure_frames on the capture: its frames up to BRACKET_REACH and two
    more either side of the finding's -- and as many more as a frame marked
    within BRACKET_REACH of it takes the search out to."""
    marks = [f for f, rows in (marked or {}).items() if rows and first - BRACKET_REACH <= f <= first + n - 1 + BRACKET_REACH]
    lo = min([first] + marks) - BRACKET_REACH - 2
    hi = max([first + n - 1] + marks) + BRACKET_REACH + 2
    got = cu.rgb_frames(dv, lo, hi - lo + 1)
    return measure_frames({lo + k: f for k, f in enumerate(got)}, first, n, seeds, marked, avoid)


def widened(runs: list[list[int]]) -> list[list[int]]:
    """Runs of lines as rows to fill: each widened by FILL_MARGIN, those that
    then meet merged."""
    out: list[list[int]] = []
    for a, b in sorted(runs):
        a, b = max(0, a - FILL_MARGIN), min(cu.H - 1, b + FILL_MARGIN)
        if out and a <= out[-1][1] + 1:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def merged(ranges: list[list[int]]) -> list[list[int]]:
    """Rows to fill, those that meet merged."""
    out: list[list[int]] = []
    for a, b in sorted(ranges):
        if out and a <= out[-1][1] + 1:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def measured_fill(runs_by_frame: list, whole_by_frame: list, field: str = "") -> dict:
    """The fill a measured finding gets: its own field, if it names one,
    else the field with more damaged lines over its frames (one damaged as
    a whole counting all its lines), filled,
    on each frame, over the rows of its damaged runs widened (widened) -- the
    whole frame where it is damaged as a whole or those rows come to
    WHOLE_FIELD_ROWS; and the rows where the other field is damaged too
    (widened the same), where the neighbouring frames' fill takes both
    fields and a field fill cannot mend the picture. {"field",
    "fill_by_frame", "both_by_frame" (each a list of [first, last] rows per
    frame), "found": whether any line was found damaged}"""
    h = cu.H
    count = [0, 0]
    for runs, whole in zip(runs_by_frame, whole_by_frame):
        for p in (0, 1):
            count[p] += h // 2 if whole[p] else sum((b - a) // 2 + 1 for a, b in runs[p])
    p = (0 if field == "even" else 1) if field else (0 if count[0] >= count[1] else 1)
    fills, boths = [], []
    for runs, whole in zip(runs_by_frame, whole_by_frame):
        fill = [[0, h - 1]] if whole[p] else widened(runs[p])
        if sum(b - a + 1 for a, b in fill) >= WHOLE_FIELD_ROWS:
            fill = [[0, h - 1]]
        fills.append(fill)
        boths.append([[0, h - 1]] if whole[1 - p] else widened(runs[1 - p]))
    return {"field": "even" if p == 0 else "odd", "fill_by_frame": fills, "both_by_frame": boths,
            "found": any(fills) or any(boths)}


def earlier_repairs(dv: str) -> list[dict]:
    """The repairs made on a capture before (each a `<capture>-repair_<time>`
    folder beside it, as dv_replace_frames.sh and apply_repairs.py leave
    one), and those that made it, a repaired file (a record beside it whose
    output it is, by name): {"first", "last" (frames), "at", "output",
    "how"} -- one for each run of frames a record of many repaired."""
    out = []
    mine = set(glob.glob(glob.escape(dv) + "-repair_*/repair_record.json"))
    for record in glob.glob(os.path.join(glob.escape(os.path.dirname(dv)), "*-repair_*", "repair_record.json")):
        with contextlib.suppress(OSError, ValueError, AttributeError):
            with open(record, encoding="utf-8") as fh:
                r = json.load(fh)
            made = r.get("output")
            if os.path.basename(str(made.get("name") or "") if isinstance(made, dict) else str(made or "")) \
                    == os.path.basename(dv):
                mine.add(record)
    for record in sorted(mine):
        try:
            with open(record, encoding="utf-8") as fh:
                r = json.load(fh)
            if "frames" in r:
                runs: list[list[int]] = []
                for x in sorted(int(f["frame"]) for f in r["frames"]):
                    if runs and x == runs[-1][1] + 1:
                        runs[-1][1] = x
                    else:
                        runs.append([x, x])
                hows = {int(f["frame"]): str(f.get("how") or "") for f in r["frames"]}
                output = str((r.get("output") or {}).get("name") or "")
            else:
                runs = [[int(r["original_start_frame"]), int(r["original_end_frame"])]]
                hows, output = {}, str(r.get("output") or "")
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
        how = ""
        with contextlib.suppress(OSError, ValueError, AttributeError):
            with open(os.path.join(os.path.dirname(record), "synthesis_record.json"), encoding="utf-8") as fh:
                how = json.load(fh).get("method") or ""
        for first, last in runs:
            out.append({"first": first, "last": last, "at": str(r.get("repaired_at") or "")[:10],
                        "output": output, "how": hows.get(first) or how})
    return out


# ---------------------------------------------------------------- choosing

def tape_dv(findings: str, tape: str) -> str:
    """The DV capture a tape's findings were made on (its events.json)."""
    return bf.tape_capture(findings, tape)


def input_identity(path: str) -> dict:
    """A file as a repair session pins it: written, replaced or touched
    since, it is not the same file."""
    st = os.stat(path)
    return {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "inode": st.st_ino, "ctime_ns": st.st_ctime_ns}


def session_capture(session: str) -> dict:
    """A repair session's own record (SESSION), its DV checked to be the
    file the session began with -- or ValueError saying why not."""
    try:
        with open(os.path.join(session, SESSION), encoding="utf-8") as fh:
            s = json.load(fh)
        dv, tape, findings = s["dv"], s["tape"], s["findings"]
        pinned = {k: s["input"][k] for k in ("size", "mtime_ns", "inode", "ctime_ns")}
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise ValueError(f"{session} is not a repair session ({exc})") from None
    try:
        now = input_identity(dv)
    except OSError as exc:
        raise ValueError(f"{dv}, the session's DV, cannot be read ({exc.strerror})") from None
    if now != pinned:
        raise ValueError(f"{dv} has changed since the session began ({', '.join(k for k in now if now[k] != pinned[k])}"
                         "): start a new session on it")
    return {"tape": tape, "dv": dv, "findings": findings, "session": os.path.abspath(session)}


def session_made(only: dict | None) -> dict[int, str]:
    """The frames the layers of the session previews are drawn for
    (built_for) made -- its session.json's, pinned when it began, as its
    plan and run take them -- each with the newest such layer's record
    folder; {} for previews of the findings tree's captures."""
    if not only:
        return {}
    with open(os.path.join(only["session"], SESSION), encoding="utf-8") as fh:
        layers = json.load(fh).get("layers") or []
    out: dict[int, str] = {}
    for x in reversed(layers):
        for f in x.get("frames", []):
            out[int(f)] = x["name"]
    return out


def built_for(d: str) -> dict | None:
    """The one tape and DV previews `d` are drawn for, when drawn for a
    repair session (CAPTURE); None for previews of the findings tree's
    captures."""
    path = os.path.join(d, CAPTURE)
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as fh:
        got = json.load(fh)
    if not isinstance(got, dict) or not got.get("tape") or not got.get("dv"):
        raise ValueError(f"{path} names no tape and DV")
    return got


def candidates(findings: str, only: dict | None = None) -> tuple[list[dict], list[tuple[dict, str, tuple]]]:
    """The findings to preview, as items, and those left out, each (row,
    why, its decision's marks): each one a fill could mend that is not
    decided ignore and not in the overscan
    (build_dropout_findings.fill_candidates), its rows on the picture and
    its capture found. `only` ({"tape", "dv"}: built_for): that tape's
    alone, drawn from that DV."""
    rows = bf.listed_rows(findings)
    if only:
        rows = [r for r in rows if r["tape"] == only["tape"]]
    chosen, left = bf.fill_candidates(rows, bf.shared_decisions(findings))
    dvs: dict[str, str] = {only["tape"]: only["dv"]} if only else {}
    done: dict[str, list[dict]] = {}
    ids: dict[str, str] = {}
    items = []
    for r, fill, marks in chosen:
        key = bf.item_key(r)
        a, b = fill["rows"]
        if b >= cu.H:
            left.append((r, f"rows {a}-{b} are past the picture", marks))
            continue
        if r["tape"] not in dvs:
            dvs[r["tape"]] = tape_dv(findings, r["tape"])
        if not dvs[r["tape"]]:
            left.append((r, "no DV capture found", marks))
            continue
        f0 = int(r["dv_frame"])
        shown = int(r["shown_frame"]) if (r.get("shown_frame") or "").isdigit() else f0
        if not f0 <= shown < f0 + fill["frames"]:
            shown = f0
        name = f"{r['dv_time'].replace(':', '-')}_{r['type']}_{a}-{b}"
        dv = dvs[r["tape"]]
        if dv not in done:
            done[dv], ids[dv] = earlier_repairs(dv), bf.capture_digest(dv)
        repaired = next((x for x in done[dv] if x["first"] <= f0 + fill["frames"] - 1 and f0 <= x["last"]), None)
        items.append({
            "key": key, "tape": r["tape"], "short": bf.short_tape(r["tape"]), "time": r["dv_time"],
            "frame": f0, "frames": fill["frames"], "shown": shown, "type": r["type"], "rows": [a, b],
            "field": fill["field"], "measured": fill["measured"], "marked": fill["marked"],
            "whole": bool(fill["field"]) and b - a + 1 >= WHOLE_FIELD_ROWS, "decided": ",".join(marks),
            "proposed": r.get("action", ""), "dvd": r.get("verdict", ""), "donor": r.get("donor", ""),
            "dv": dv, "capture": ids[dv], "repaired": repaired, "row": r,
            "pair": f"{name}_pair.jpg", "zoomed": f"{name}_rows.png"})
    items.sort(key=lambda i: (i["tape"], i["frame"]))
    return items, left


# ---------------------------------------------------------------- stills

def other(field: str) -> str:
    return "odd" if field == "even" else "even"


class FramesUnread(Exception):
    """A frame a preview needs could not be read from the capture."""


def to_repair(fill_by_frame: list, both_by_frame: list, shown: int, marked=()) -> list[int]:
    """Which frames of a run (by index) get a side-by-side still, each to be
    looked at apart: those with something to fill outside the overscan, and
    those you marked rows on (`marked`), filled or not. A frame in the run
    with nothing found, or damaged only on rows a television does not show,
    is seen in the magnified rows instead; a finding with no frame to repair
    is looked at on its `shown` frame."""
    def seen(ranges):
        return any(not bf.fill_overscan(tuple(r)) for r in ranges)
    todo = [k for k, (fills, both) in enumerate(zip(fill_by_frame, both_by_frame))
            if seen(fills) or seen(both) or k in marked]
    return todo or [min(max(shown, 0), len(fill_by_frame) - 1)]


def repaired_frames(item: dict) -> tuple[list, list, list, int, int, set[int]]:
    """A finding's frames and their two repairs, as its previews show them
    and apply_repairs.py writes them: (the run's frames as captured, each
    repaired from the neighbouring frames (neighbour_fill), each repaired
    from the other field (fill_field), the run's first frame, its count,
    the frames you marked rows on). A damaged frame that cannot be read
    raises FramesUnread: no repair is made of a picture that is not the
    capture's. A measured finding (bf.MEASURED_KINDS) is measured first
    (measure, measured_fill): its damaged frames, the clean pair either
    side it is filled from, and its field and rows, frame by frame -- a
    wide line event's own fill (plan_fill) added on its own frames; the
    item is given what was found, its fill_id, and the frames it repairs
    (pair_frames) with their stills' names (pairs)."""
    first, n = item["frame"], item["frames"]
    around = cu.rgb_frames(item["dv"], first - 2, n + 4)
    missing = [first + j for j, f in enumerate(around[2:-2]) if f is None]
    if missing:
        raise FramesUnread(f"frame(s) {', '.join(map(str, missing))} of {item['dv']} could not be read")
    hand = {int(f): rows for f, rows in (item.pop("hand", None) or {}).items() if rows}
    said = {int(f): field for f, field in (item.get("hand_fields") or {}).items()}
    # Frames marked for other findings are never filled from, nor taken into
    # this one's run: each is repaired, and previewed, by its own finding.
    avoid = {int(f) for f, rows in (item.get("reference_hand") or {}).items() if rows} \
        - set(hand) - set(range(first, first + n))
    if item.get("measured"):
        seeds = tuple(item["rows"]) if item.get("grown") else None
        m = measure(item["dv"], first, n, seeds, hand, avoid)
        if item.get("asked") and seeds is None:
            # Asked for, with no rows of its own (the whole frame): grown from
            # the rows its first measuring finds damaged on its own frames.
            found = [y for j in range(m["run"][1]) if first <= m["run"][0] + j < first + n
                     for runs in m["runs"][j] for a, b in runs for y in (a, b)]
            if found:
                m = measure(item["dv"], first, n, (min(found), max(found)), hand, avoid)
                item["grown"] = True
        named = item["field"]
        # A finding the detector named no field for fills the one field you
        # said its own frames' marked rows are damaged in, whatever the
        # measuring counts more of.
        told = {said[f] for f in range(first, first + n) if hand.get(f) and said.get(f) in ("even", "odd")}
        item.update(measured_fill(m["runs"], m["whole"], named or (told.pop() if len(told) == 1 else "")))
        if named:
            # A line event as wide as a band: its own rows filled as well,
            # on its own frames, over what was measured; where the other
            # field is damaged too is the measuring's to say.
            own = [j for j in range(m["run"][1]) if first <= m["run"][0] + j < first + n]
            plan = plan_fill([m["frames"][j] for j in own], item["field"], *item["rows"])
            for j in own:
                item["fill_by_frame"][j] = merged(item["fill_by_frame"][j] + [plan["fill"]])
            item["found"] = True
        # Rows you marked on a frame: damage the measuring did not find,
        # filled from the clean pair -- in the field this finding fills, where
        # you said they are damaged in that field alone, which the other field
        # can then mend too; in both fields otherwise. Rows that cannot be --
        # a frame with nothing on its side of a scene change to fill from, or
        # no longer among those measured -- are kept apart, with why.
        run = range(m["run"][0], m["run"][0] + m["run"][1])
        item["hand_by_frame"], unfilled = [], {}
        for j, f in enumerate(run):
            rows = merged(hand.get(f, []))
            if rows and m["means"][j] is None:
                unfilled[f], rows = "no frame on its side of a scene change could be read to fill it from", []
            item["hand_by_frame"].append(rows)
            into = "fill_by_frame" if said.get(f) == item["field"] else "both_by_frame"
            item[into][j] = merged(item[into][j] + rows)
        for f in sorted(f for f, rows in hand.items() if rows and f not in run):
            unfilled[f] = m["apart"].get(f, "that frame is no longer among those measured damaged")
        item["found"] = item["found"] or any(item["hand_by_frame"])
        if unfilled:
            item["hand_unfilled"] = {str(f): why for f, why in sorted(unfilled.items())}
        # The run's frames beyond the finding's own with nothing found
        # against the clean pair, and no rows you marked, are not part of
        # the repair.
        keep = [j for j in range(m["run"][1]) if item["fill_by_frame"][j] or item["both_by_frame"][j]
                or first <= m["run"][0] + j < first + n or m["run"][0] + j in hand]
        if item.get("manual"):
            # Other manual marks exclude damaged donors, but each manual
            # finding previews and approves its own frame only.
            keep = [j for j in keep if first <= m["run"][0] + j < first + n]
        j0, j1 = min(keep), max(keep) + 1
        for key in ("fill_by_frame", "both_by_frame", "hand_by_frame"):
            item[key] = item[key][j0:j1]
        if item.get("manual"):
            # A frame marked while exploring is repaired on the rows you
            # marked alone -- not on what the measuring finds elsewhere on it
            # (a date stamp's hard edges move a little from frame to frame,
            # and read as damage) -- in the field you said is damaged there,
            # which the other field can then mend, or in both.
            chosen = item.get("hand_field") or ""
            if chosen:
                item["field"] = chosen
            marked = item["hand_by_frame"]
            item["fill_by_frame"] = [list(r) for r in marked] if chosen else [[] for _ in marked]
            item["both_by_frame"] = [[] for _ in marked] if chosen else [list(r) for r in marked]
        first, n, frames = m["run"][0] + j0, j1 - j0, m["frames"][j0:j1]
        item["neighbours"], item["clean"], item["shifts_by_frame"] = m["pair"], m["clean"], m["shifts"][j0:j1]
        item["refs_by_frame"] = m["refs"][j0:j1]
        item["moving_by_frame"] = [moved_on(moved, item["field"], fills, both) for moved, fills, both
                                   in zip(m["moved"][j0:j1], item["fill_by_frame"], item["both_by_frame"])]
        from_frames = []
        for f, mean, fills, both in zip(frames, m["means"][j0:j1], item["fill_by_frame"], item["both_by_frame"]):
            for a, b in fills:
                f = neighbour_fill(f, mean, item["field"], [a, b], [])
            for a, b in both:
                f = neighbour_fill(f, mean, item["field"], [a, b], [[a, b]])
            from_frames.append(f)
    else:
        frames = around[2:-2]
        item.update(plan_fill(frames, item["field"], *item["rows"]))
        # The frame either side, unless across a scene change from the event:
        # another picture, never filled from.
        neighbours = [(first + j, f) for j, f, edge, beyond in ((-1, around[1], frames[0], around[0]),
                                                                (n, around[-2], frames[-1], around[-1]))
                      if f is not None and (beyond is None or not across_cut(edge, f, 1, beyond))]
        from_frames, item["both_by_frame"], item["shifts_by_frame"], item["moving_by_frame"] = neighbour_fills(
            frames, [x for _, x in neighbours], item["field"], item["fill"], item["both_by_frame"])
        item["fill_by_frame"] = [[list(item["fill"])] for _ in frames]
        item["hand_by_frame"] = [[] for _ in frames]
        item["neighbours"] = [number for number, _ in neighbours]
    spans = [r for fills in item["fill_by_frame"] + item["both_by_frame"] for r in fills]
    item["fill"] = [min(a for a, _ in spans), max(b for _, b in spans)] if spans else list(item["rows"])
    item["whole"] = any(b - a + 1 >= WHOLE_FIELD_ROWS for fills in item["fill_by_frame"] for a, b in fills)
    item["run"] = [first, n]
    item["both"] = all_runs(item["both_by_frame"])
    item["moving"] = any(item["moving_by_frame"])
    item["fill_id"] = fill_id(item)
    from_field = []
    for f, fills in zip(frames, item["fill_by_frame"]):
        for a, b in fills:
            f = fill_field(f, item["field"], a, b)
        from_field.append(f)
    # The frames it repairs, each an entry on the page with a still of its own.
    todo = to_repair(item["fill_by_frame"], item["both_by_frame"], item["shown"] - first,
                     [k for k in range(n) if first + k in hand])
    base, ext = os.path.splitext(item["pair"])
    item["pair_frames"] = [first + k for k in todo]
    item["pairs"] = [item["pair"]] if len(todo) == 1 else [f"{base}_f{first + k}{ext}" for k in todo]
    return frames, from_frames, from_field, first, n, set(hand)


def write_stills(item: dict, out_dir: str) -> None:
    """The finding's stills (repaired_frames): `pairs` -- for each frame it
    repairs, the frame as captured, then repaired from the neighbouring
    frames, then repaired from the other field, at full size, the filled
    rows marked in the margins -- and `zoomed` -- each damaged frame's
    filled rows with CONTEXT rows either side, magnified, the three one
    above another. Every label is written in a band above its picture."""
    from PIL import Image, ImageDraw
    frames, from_frames, from_field, first, n, hand = repaired_frames(item)
    fa, fb = item["fill"]
    todo = [f - first for f in item["pair_frames"]]

    def ticks(draw, x0, y0, fills, both, scale=1, width=cu.TICK_MARGIN, top=0, least=0, hand=()):
        """Red beside the rows the frame has filled (`fills`), yellow over
        them where its other field is damaged too (`both`), HAND_COLOUR over
        those where you marked the rows (`hand`) -- a red mark at least
        `least` rows tall, centred on its rows, and a yellow or a marked one
        too where it has no red one to lie on."""
        def alone(r):
            return not any(a <= r[1] and r[0] <= b for a, b in fills)
        for (r0, r1), colour, grow in [(tuple(r), (255, 0, 0), True) for r in fills] + \
                [(tuple(r), (255, 220, 0), alone(r)) for r in both] + \
                [(tuple(r), HAND_COLOUR, alone(r)) for r in hand]:
            short = least - (r1 - r0 + 1)
            if grow and short > 0:
                r0, r1 = r0 - short // 2, r1 + short - short // 2
            r0, r1 = max(r0, top), min(r1, top + cu.H - 1)
            if r1 >= r0:
                draw.rectangle((x0 + 2, y0 + (r0 - top) * scale, x0 + width - 3, y0 + (r1 - top + 1) * scale - 1),
                               fill=colour)
    side = MARK_MARGIN + cu.W + MARK_MARGIN
    for j, (k, name) in enumerate(zip(todo, item["pairs"])):
        fills = ", ".join(f"{a}-{b}" for a, b in item["fill_by_frame"][k]) or "nothing found to fill"
        refs = (item.get("refs_by_frame") or [item["neighbours"]] * n)[k]
        labels = (f"AS CAPTURED  f{first + k}  "
                  + (item["time"] if len(todo) == 1 else f"frame {j + 1} of {len(todo)} to repair"),
                  "FROM THE NEIGHBOURING FRAMES  " + (" and ".join(f"f{x}" for x in refs) or "none")
                  + ("  FOLLOWING MOTION" if item["moving_by_frame"][k] else ""),
                  ("OTHER FIELD: say which field is damaged (f) to repair from the other"
                   if item.get("manual") and not item.get("hand_field") else
                   f"FROM THE {other(item['field']).upper()} FIELD  {item['field']} lines {fills}"))
        img = Image.new("RGB", (3 * side + 2 * cu.PAIR_GAP, cu.LABEL_BAND + cu.H), (40, 40, 40))
        draw = ImageDraw.Draw(img)
        for j, (frame, text) in enumerate(zip((frames[k], from_frames[k], from_field[k]), labels)):
            x0 = j * (side + cu.PAIR_GAP)
            img.paste(Image.fromarray(frame), (x0 + MARK_MARGIN, cu.LABEL_BAND))
            for edge in (x0, x0 + MARK_MARGIN + cu.W):
                ticks(draw, edge, cu.LABEL_BAND, item["fill_by_frame"][k], item["both_by_frame"][k],
                      width=MARK_MARGIN, least=MARK_MIN_ROWS, hand=item["hand_by_frame"][k])
            fitted(draw, (x0 + MARK_MARGIN, 5), text, 18, cu.W + MARK_MARGIN)
        cu._save(img, os.path.join(out_dir, name))

    lo, hi = max(0, fa - CONTEXT), min(cu.H, fb + 1 + CONTEXT)
    m = MAGNIFY if hi - lo <= MAGNIFY_ROWS else 1
    crop_h, width = (hi - lo) * m, cu.W * m
    tick = cu.TICK_MARGIN * m // 2
    sheet = Image.new("RGB", (tick + width + tick, n * 3 * (cu.LABEL_BAND + crop_h)), (40, 40, 40))
    draw = ImageDraw.Draw(sheet)
    y = 0
    for j in range(n):
        number = first + j
        texts = (f"AS CAPTURED  f{number}  rows {lo}-{hi - 1}", f"FROM THE NEIGHBOURING FRAMES  f{number}"
                 + ("  FOLLOWING MOTION" if item["moving_by_frame"][j] else ""),
                 f"FROM THE {other(item['field']).upper()} FIELD  f{number}")
        for frame, text in zip((frames[j], from_frames[j], from_field[j]), texts):
            fitted(draw, (tick, y + 5), text, 18, width)
            part = Image.fromarray(frame[lo:hi]).resize((width, crop_h), Image.NEAREST)
            sheet.paste(part, (tick, y + cu.LABEL_BAND))
            for x0 in (0, tick + width):
                ticks(draw, x0, y + cu.LABEL_BAND, item["fill_by_frame"][j], item["both_by_frame"][j], m, tick, lo,
                      hand=item["hand_by_frame"][j])
            y += cu.LABEL_BAND + crop_h
    path = os.path.join(out_dir, item["zoomed"])
    tmp = path + ".tmp.png"
    sheet.save(tmp)
    os.replace(tmp, path)


def fitted(draw, xy, text: str, size: int, width: int) -> None:
    """A label in a still, its type made smaller until it fits `width`:
    never over the next picture's."""
    while size > 10 and draw.textlength(text, font=cu._font(size)) > width:
        size -= 1
    cu._label(draw, xy, text, size)


def frames_of(item: dict) -> list[dict]:
    """A drawn finding as the frames it would repair (its "pair_frames",
    write_stills), one item each, to be looked at and given a verdict apart
    -- none passed over unseen: each keyed by its finding's key and frame
    ("finding": the finding's own), the frame its own side-by-side still; a
    finding with one frame to look at keeps its key."""
    frames = item["pair_frames"]
    if len(frames) == 1:
        return [dict(item, finding=item["key"], part=[1, 1], shown=frames[0], pair=item["pairs"][0])]
    return [dict(item, key=f"{item['key']} f{f}", finding=item["key"], part=[k + 1, len(frames)], shown=f,
                 pair=item["pairs"][k]) for k, f in enumerate(frames)]


def prepared(findings: str, d: str, again=()) -> tuple[list[dict], dict[str, int]]:
    """The findings to preview (candidates), with what was asked of them in
    the previews `d`: a finding you asked to have measured (the page's m)
    is measured from its detected rows -- grown out from them -- where it
    has rows of its own, one whose rows are the whole frame from the rows
    its measuring finds damaged (write_stills); one with rows you marked on
    its frames (the page's drag) is measured, for those rows to be filled
    in both fields from its clean pair. Previews drawn for a repair session
    (built_for) take its tape alone, from its DV; a finding every frame of
    which a layer of that DV made (session_made) is left out, as a run
    leaves it as it is, unless a frame of it is named in `again`
    (--repair-again)."""
    only = built_for(d)
    items, left = candidates(findings, only)
    made = session_made(only)
    shown = []
    for i in items:
        row, frames = i.pop("row", None), range(i["frame"], i["frame"] + i["frames"])
        if row is not None and made and all(f in made for f in frames) and not set(again) & set(frames):
            left.append((row, f"{REPAIRED_BEFORE}: by {made[i['frame']]}", i["decided"].split(",")))
        else:
            shown.append(i)
    items = shown
    asked = read_requests(d)
    hand = read_hand_rows(d)
    hand_fields = read_hand_fields(d)
    # Every frame you marked rows on -- explored, or on a finding's frames,
    # on its preview or explored -- is damage on your word: never a clean
    # frame to fill from (prepared's reach, below).
    manual_by_tape: dict[str, dict[int, list[list[int]]]] = {}
    owned_by_tape: dict[str, dict[int, list[list[int]]]] = {}
    seen = set()
    for line in read_hand_lines(d):
        key, tape = line.get("finding", ""), line.get("tape", "")
        try:
            frame = int(line["frame"])
        except (KeyError, ValueError):
            continue
        if (key, frame) not in seen and hand.get(key, {}).get(frame):
            seen.add((key, frame))
            by_tape = manual_by_tape if key == manual_key(tape, frame) else owned_by_tape
            marks = by_tape.setdefault(tape, {})
            marks[frame] = merged(marks.get(frame, []) + hand[key][frame])
    # Marks made while exploring the capture are findings in their own right:
    # they must survive even when the detector never listed that frame.
    seen = set()
    for line in read_hand_lines(d):
        key, tape = line.get("finding", ""), line.get("tape", "")
        try:
            frame = int(line["frame"])
        except (KeyError, ValueError):
            continue
        if key != manual_key(tape, frame) or key in seen or not hand.get(key) or (only and tape != only["tape"]):
            continue
        seen.add(key)
        dv = only["dv"] if only else tape_dv(findings, tape)
        if not dv:
            raise FramesUnread(f"capture for manually marked frame {frame} of {tape} cannot be found")
        name = f"manual_f{frame:07d}"
        items.append({"key": key, "tape": tape, "short": bf.short_tape(tape), "time": bf.hms(frame / cu.FPS),
                      "frame": frame, "frames": 1, "shown": frame, "type": "manual", "rows": [0, cu.H - 1],
                      "field": "", "measured": True, "marked": True, "manual": True, "whole": False,
                      "decided": "repair", "proposed": "repair", "dvd": "not compared", "donor": "",
                      "dv": dv, "capture": bf.capture_digest(dv), "repaired": None,
                      "hand_field": hand_fields.get(key, {}).get(frame, ""),
                      "pair": name + "_pair.jpg", "zoomed": name + "_rows.png"})
    for i in items:
        if i["key"] in asked:
            i["asked"] = True
            if tuple(i["rows"]) != (0, cu.H - 1):
                i["measured"] = i["grown"] = True
        if i["key"] in hand:
            i["hand"], i["measured"] = hand[i["key"]], True
            if not i.get("manual"):
                i["hand_fields"] = hand_fields.get(i["key"], {})
        reach = 2 * BRACKET_REACH + 2     # the measured run plus its outer reference search
        lo, hi = i["frame"] - reach, i["frame"] + i["frames"] - 1 + reach
        nearby = {f: rows for f, rows in manual_by_tape.get(i["tape"], {}).items() if lo <= f <= hi}
        # A finding's marked frames are damage to the fills near them too. A
        # plain fill, which fills from the frame either side, is measured for
        # them only when one of those is marked -- a mark further off changes
        # nothing it would fill from; a measured fill takes every one, its
        # search for clean frames going past the frame either side.
        owned = {f: rows for f, rows in owned_by_tape.get(i["tape"], {}).items() if lo <= f <= hi}
        if not (i["measured"] or nearby or {i["frame"] - 1, i["frame"] + i["frames"]} & owned.keys()):
            owned = {}
        for f, rows in owned.items():
            nearby[f] = merged(nearby.get(f, []) + rows)
        if nearby:
            i["reference_hand"], i["measured"] = nearby, True
    return sorted(items, key=lambda i: (i["tape"], i["frame"], i["key"])), left


def build(findings: str, d: str, jobs: int = 4, log=say, again=()) -> int:
    """Choose the findings (prepared), draw their stills, and write
    items.json, a finding's frames one item each (frames_of) -- whole, and
    only once every still is drawn. A finding whose
    frames cannot be read is left out, and said to be. Stills no item names
    go, the folders of tapes with none left among them. `again`: frames
    named with --repair-again, previewed though an earlier repair made them."""
    items, left = prepared(findings, d, again)
    os.makedirs(d, exist_ok=True)
    by_tape: dict[str, list[dict]] = {}
    for i in items:
        by_tape.setdefault(i["tape"], []).append(i)
    unread = []

    def draw(item, out):
        try:
            write_stills(item, out)
        except FramesUnread as exc:
            return item, str(exc)
        return item, ""
    for tape, mine in by_tape.items():
        out = cu.stills_dir(d, tape)
        log(f"== {tape}: {len(mine)} finding(s) to preview")
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            for item, why in pool.map(lambda i: draw(i, out), mine):
                if why:
                    unread.append(item)
                    log(f"[WARN] {tape} {item['time']}: left out -- {why}")
                for f, why in (item.get("hand_unfilled") or {}).items():
                    log(f"[WARN] {tape} {item['time']}: the rows you marked on f{f} are not filled -- {why}")
    if unread:
        gone = {id(i) for i in unread}
        items = [i for i in items if id(i) not in gone]
    findings_drawn = len(items)
    # Rows you marked while exploring are previewed on their own: a finding
    # left out with such rows on one of its frames is said to be covered.
    hand = {(i["tape"], i["frame"]) for i in items if i.get("manual")}

    def covered(r: dict) -> bool:
        try:
            first, n = int(r.get("dv_frame") or ""), int(r.get("frames") or 1)
        except ValueError:          # a moment not known on this capture, or frames that cannot be read
            return False
        return any((r["tape"], f) in hand for f in range(first, first + n))
    fills = lambda marks: ",".join(m for m in marks if m in bf.FILL_ACTIONS)
    out = [{"key": bf.item_key(r), "tape": r["tape"], "time": r["dv_time"], "frame": r.get("dv_frame") or "",
            "frames": r.get("frames") or "1", "dv": "", "dv_id": "", "why": why, "type": r.get("type", ""),
            "rows": r.get("rows") or "", "decided": fills(marks), "note": LEFT_COVERED if covered(r) else ""}
           for r, why, marks in left]
    out += [{"key": i["key"], "tape": i["tape"], "time": i["time"], "frame": i["frame"], "frames": i["frames"],
             "dv": i["dv"], "dv_id": bf.capture_identity(i["dv"]), "why": bf.LEFT_UNREAD, "type": i["type"],
             "rows": f"{i['rows'][0]}-{i['rows'][1]}", "decided": fills(i["decided"].split(",")), "note": ""}
            for i in unread]
    items = [part for i in items for part in frames_of(i)]
    # Every finding left out is kept, with why; one whose frames could not
    # be read, with what that rested on -- the finding's frames and the
    # capture file -- so the findings summary does not wait for verdicts on
    # it while those hold. The report names them.
    table = io.StringIO()
    w = csv.DictWriter(table, LEFT_COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                       lineterminator="\n")
    w.writeheader()
    w.writerows(out)
    path = os.path.join(d, bf.PREVIEWS_LEFT_OUT)
    with open(path + ".tmp", "w", encoding="utf-8", newline="") as fh:
        fh.write(table.getvalue())
    os.replace(path + ".tmp", path)
    wanted = {(i["tape"], i[k]) for i in items for k in ("pair", "zoomed")}
    base = os.path.join(d, "stills")
    for tape in sorted(os.listdir(base)) if os.path.isdir(base) else []:
        folder = os.path.join(base, tape)
        if not os.path.isdir(folder) or os.path.islink(folder):
            continue
        for name in os.listdir(folder):
            if (tape, name) not in wanted and os.path.isfile(os.path.join(folder, name)):
                os.remove(os.path.join(folder, name))
        if not os.listdir(folder):
            os.rmdir(folder)
    path = os.path.join(d, "items.json")
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        json.dump(items, fh)
    os.replace(path + ".tmp", path)
    reviews = read_reviews(d)
    before = [e for e in out if repaired_before(e)]
    decided = [e for e in out if e["decided"] and not repaired_before(e)]
    if decided:
        log("")
        log(f"Not previewed, though you decided on them ({len(decided)}):")
        for line in left_out_lines(decided):
            log(f"   {line}")
        if any(not e["note"] for e in decided):
            log(f"   {LEFT_HAND_STEPS}")
        bare = sorted({e["tape"] for e in decided if not e["note"]} - {i["tape"] for i in items})
        if bare:
            log(f"   [WARN] Nothing of {', '.join(bf.short_tape(t) for t in bare)} is previewed, so the page "
                "cannot open its capture to mark it.")
    if before:
        log("")
        log(repaired_line(before))
    made = session_made(built_for(d))
    for f in sorted(set(again) - set(made)):
        log(f"[WARN] --repair-again {f}: no repair of the session's DV made that frame; it adds no preview")
    counts: dict[str, int] = {}
    for e in out:
        counts[e["why"].split(":")[0]] = counts.get(e["why"].split(":")[0], 0) + 1
    log("")
    log(f"Done: {findings_drawn} finding(s) a fill could mend, {len(items)} frame(s) to look at, from {findings}"
        + ("; left out: " + ", ".join(f"{n} {why}" for why, n in counts.items())
           + f", each in {os.path.join(d, bf.PREVIEWS_LEFT_OUT)}" if counts else "") + ".")
    done = sum(1 for i in items if verdict_on(reviews, i) in VERDICTS)
    me, there = shlex.quote(os.path.relpath(os.path.abspath(__file__))), shlex.quote(d)
    if done < len(items):
        log(f"Next: look at the {len(items) - done} not yet reviewed on the page, then write REPORT.md:")
        log(f"   python3 {me} serve --dir {there}")
    else:
        log("Next: every one is reviewed; write REPORT.md:")
    log(f"   python3 {me} report --dir {there}")
    return 0


# ---------------------------------------------------------------- verdicts

def read_reviews(d: str) -> dict[str, dict]:
    path = os.path.join(d, REVIEWS)
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        return {r["key"]: r for r in csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\")}


def read_left_out(d: str) -> list[dict]:
    """The findings the last build left out, and why (bf.PREVIEWS_LEFT_OUT)."""
    try:
        with open(os.path.join(d, bf.PREVIEWS_LEFT_OUT), encoding="utf-8") as fh:
            return list(csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\"))
    except OSError:
        return []


def decided_left_out(d: str, tapes=None, decided=bf.FILL_ACTIONS) -> list[dict]:
    """The findings you decided one of `decided` on that the last build left
    out (read_left_out), of `tapes` if named."""
    return [e for e in read_left_out(d) if (not tapes or e["tape"] in tapes)
            and any(m in decided for m in (e.get("decided") or "").split(","))]


def left_out_lines(entries: list[dict]) -> list[str]:
    """A line for each finding left out (read_left_out): where it is, what
    you decided, and why it has no preview."""
    return [f"{bf.short_tape(e['tape'])}  {e['time']}  {e.get('type') or 'finding'}"
            + (f" rows {e['rows']}" if e.get("rows") else "")
            + f", decided {e['decided']}: {e['why']}" + (f" -- {e['note']}" if e.get("note") else "")
            for e in entries]


def repaired_before(e: dict) -> bool:
    """A finding left out (read_left_out) because an earlier repair of the
    session's DV made every frame of it."""
    return (e.get("why") or "").startswith(REPAIRED_BEFORE)


def repaired_line(entries: list[dict]) -> str:
    """The findings left out as repaired before, in one line, with how to
    have one previewed to repair it on top of the earlier repair."""
    return (f"Repaired before, so not previewed ({len(entries)}): "
            + ", ".join(f"{e['time']} (f{e['frame']})" for e in entries)
            + ". A run leaves them as they are; to repair one on top, build the previews with --repair-again "
              "FRAME, judge it, and plan and run with the same --repair-again FRAME.")


def review_of(reviews: dict[str, dict], item: dict) -> dict:
    """The verdict and note given on this preview -- on its finding, with
    the fill it shows now -- or {}."""
    r = reviews.get(item["key"]) or {}
    return r if r.get("fill") == item.get("fill_id") else {}


def verdict_on(reviews: dict[str, dict], item: dict) -> str:
    return review_of(reviews, item).get("verdict") or ""


def read_requests(d: str) -> dict[str, dict]:
    """The findings you asked to have measured from their detected rows
    (MEASURE_REQUESTS), by finding key."""
    try:
        with open(os.path.join(d, MEASURE_REQUESTS), encoding="utf-8") as fh:
            return {r["finding"]: r for r in csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE,
                                                             escapechar="\\")}
    except OSError:
        return {}


def write_request(d: str, finding: str, tape: str, on: bool) -> None:
    """Ask, or no longer ask, for a finding to be measured from its
    detected rows at the next build -- kept apart from the verdicts, which
    are on the previews a build draws."""
    with _LOCK:
        rows = read_requests(d)
        if on:
            rows.setdefault(finding, {"finding": finding, "tape": tape,
                                      "asked_at": datetime.now(timezone.utc).isoformat(timespec="seconds")})
        else:
            rows.pop(finding, None)
        out = io.StringIO()
        w = csv.DictWriter(out, MEASURE_COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                           lineterminator="\n", extrasaction="ignore")
        w.writeheader()
        for r in sorted(rows.values(), key=lambda r: r["finding"]):
            w.writerow({k: str(r.get(k) or "").replace("\t", " ").replace("\n", " ") for k in MEASURE_COLUMNS})
        path = os.path.join(d, MEASURE_REQUESTS)
        with open(path + ".tmp", "w", encoding="utf-8", newline="") as fh:
            fh.write(out.getvalue())
        os.replace(path + ".tmp", path)


def read_hand_lines(d: str) -> list[dict]:
    """HAND_ROWS as it is kept: one line per run of rows marked."""
    try:
        with open(os.path.join(d, HAND_ROWS), encoding="utf-8") as fh:
            return list(csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\"))
    except OSError:
        return []


def read_hand_rows(d: str) -> dict[str, dict[int, list[list[int]]]]:
    """The rows you marked on the page for a finding's repair to take
    (HAND_ROWS): by finding key, then frame, the runs of each frame merged."""
    out: dict[str, dict[int, list[list[int]]]] = {}
    for r in read_hand_lines(d):
        try:
            a, b = (int(v) for v in r["rows"].split("-"))
            out.setdefault(r["finding"], {}).setdefault(int(r["frame"]), []).append([a, b])
        except (KeyError, ValueError):
            continue
    return {f: {n: merged(runs) for n, runs in frames.items()} for f, frames in out.items()}


def manual_key(tape: str, frame: int) -> str:
    return f"manual:{tape}:f{frame}"


def frame_owner(items: list[dict], tape: str, frame: int) -> dict | None:
    """The previewed finding whose own frame `frame` of `tape` is: rows
    marked on it while exploring are that finding's, as on its preview, and
    filled as its are."""
    return next((i for i in items if i["tape"] == tape and i["shown"] == frame and not i.get("manual")), None)


def adopt_explored_marks(d: str, tape: str, frame: int, finding: str) -> None:
    """Rows marked on a finding's own frame while exploring and kept for the
    frame (manual_key) made the finding's, before they are changed: one
    record of the frame's rows, and one field said of them -- the finding's
    own, if one is said, else the one said of those."""
    found = manual_key(tape, frame)
    on = lambda r, key: r.get("finding") == key and str(r.get("frame")) == str(frame)    # noqa: E731
    said = lambda rows: next((r["field"] for r in rows if r.get("field") in ("even", "odd")), "")  # noqa: E731
    with _LOCK:
        lines = read_hand_lines(d)
        theirs = [r for r in lines if on(r, found)]
        if not theirs:
            return
        field = said([r for r in lines if on(r, finding)]) or said(theirs)
        for r in lines:
            if on(r, found):
                r["finding"] = finding
            if on(r, finding):
                r["field"] = field
        write_hand_lines(d, lines)


def capture_frame(item: dict, frame: int):
    """Read an exact capture frame; neither the path nor the bounds come from the client."""
    if not 0 <= frame < cu.frame_count(item["dv"]):
        raise ValueError("frame is outside this capture")
    try:
        picture = cu.rgb_frames(item["dv"], frame, 1)[0]
    except Exception as exc:
        # Decoder/process failures must reach both explore endpoints as JSON,
        # just like an unreadable frame, before any rows can be saved.
        raise ValueError(f"frame {frame} cannot be decoded; no mark was saved") from exc
    if picture is None:
        raise ValueError(f"frame {frame} cannot be decoded; no mark was saved")
    return picture


def frame_at(text: str, frames: int) -> int:
    """The frame on the screen at a typed time (HH:MM:SS, MM:SS or SS, each
    with an optional fraction) in a capture of `frames` frames. A time the
    page shows is a frame's start rounded to the millisecond: a millisecond
    more keeps the rounding from naming the frame before."""
    try:
        secs = blk.parse_time(text)
    except ValueError:
        raise ValueError(f"{text.strip()} is not a time: type it as 0:18:55.034 or 18:55") from None
    frame = (secs + 0.001) * cu.FPS
    if frame >= frames:
        raise ValueError(f"{text.strip()} is past the end of this capture, {bf.hms((frames - 1) / cu.FPS)}")
    return int(frame)


def write_hand_rows(d: str, finding: str, tape: str, frame: int, rows: list[int] | None) -> list[list[int]]:
    """Mark rows of a finding's frame for its repair to take -- `rows`,
    the first and last, either way round -- or, with None, clear the rows marked on it: kept apart
    from the verdicts, which are on the previews a build draws, and taken up
    by the next build. The frame's rows marked, as they then are."""
    if rows is not None:
        a, b = sorted(int(v) for v in rows)
        if not 0 <= a <= b < cu.H:
            raise ValueError(f"rows {a}-{b} are not within the picture's 0-{cu.H - 1}")
    with _LOCK:
        lines = read_hand_lines(d)
        mine = lambda r: r.get("finding") == finding and str(r.get("frame")) == str(frame)    # noqa: E731
        field = next((r.get("field") or "" for r in lines if mine(r)), "")
        lines = [r for r in lines if rows is not None or not mine(r)]
        if rows is not None:
            lines.append({"finding": finding, "tape": tape, "frame": str(frame), "rows": f"{a}-{b}",
                          "marked_at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "field": field})
        write_hand_lines(d, lines)
    return read_hand_rows(d).get(finding, {}).get(int(frame), [])


def write_hand_lines(d: str, lines: list[dict]) -> None:
    """HAND_ROWS written whole, as read_hand_lines reads it."""
    out = io.StringIO()
    w = csv.DictWriter(out, HAND_COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                       lineterminator="\n", extrasaction="ignore")
    w.writeheader()
    for r in lines:
        w.writerow({k: str(r.get(k) or "").replace("\t", " ").replace("\n", " ") for k in HAND_COLUMNS})
    path = os.path.join(d, HAND_ROWS)
    with open(path + ".tmp", "w", encoding="utf-8", newline="") as fh:
        fh.write(out.getvalue())
    os.replace(path + ".tmp", path)


def write_hand_field(d: str, finding: str, frame: int, field: str) -> str:
    """Where the rows marked on a frame are damaged -- "even", "odd", or ""
    for both fields -- kept with each of them: a frame marked while
    exploring is repaired in that field alone, and can then be repaired
    from the other field too. ValueError for a frame with no rows marked."""
    if field not in ("", "even", "odd"):
        raise ValueError(f"the field is even, odd or both, not {field!r}")
    with _LOCK:
        lines = read_hand_lines(d)
        mine = [r for r in lines if r.get("finding") == finding and str(r.get("frame")) == str(frame)]
        if not mine:
            raise ValueError(f"no rows are marked on f{frame}: mark the damaged rows first")
        for r in mine:
            r["field"] = field
        write_hand_lines(d, lines)
    return field


def read_hand_fields(d: str) -> dict[str, dict[int, str]]:
    """The field each frame's marked rows are damaged in (write_hand_field),
    by finding key, then frame: only frames said to be one field."""
    out: dict[str, dict[int, str]] = {}
    for r in read_hand_lines(d):
        with contextlib.suppress(KeyError, ValueError):
            if r.get("field") in ("even", "odd"):
                out.setdefault(r["finding"], {})[int(r["frame"])] = r["field"]
    return out


def write_review(d: str, key: str, tape: str, verdict: str, note: str, fill: str = "") -> None:
    """Keep one verdict (an empty verdict and note withdraw it), at once and
    whole, with the fill it was given on."""
    if verdict and verdict not in VERDICTS:
        raise ValueError(f"unknown verdict {verdict!r}")
    note = " ".join(str(note).split())
    with _LOCK:
        rows = read_reviews(d)
        if verdict or note:
            rows[key] = {"key": key, "tape": tape, "verdict": verdict, "note": note, "fill": fill,
                         "reviewed_at": datetime.now(timezone.utc).isoformat(timespec="seconds")}
        else:
            rows.pop(key, None)
        out = io.StringIO()
        w = csv.DictWriter(out, REVIEW_COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                           lineterminator="\n", extrasaction="ignore")
        w.writeheader()
        for r in sorted(rows.values(), key=lambda r: r["key"]):
            w.writerow({k: str(r.get(k) or "").replace("\t", " ").replace("\n", " ") for k in REVIEW_COLUMNS})
        path = os.path.join(d, REVIEWS)
        with open(path + ".tmp", "w", encoding="utf-8", newline="") as fh:
            fh.write(out.getvalue())
        os.replace(path + ".tmp", path)


# ---------------------------------------------------------------- report

def finding_verdict(reviews: dict[str, dict], parts: list[dict]) -> str:
    """A finding's verdict from its frames' (frames_of): "" -- not reviewed
    -- until every frame has one, whatever the others say; a frame with
    nothing to repair set aside -- every frame so, nothing to repair; then
    needs a recapture or splice if any frame does, else can't tell if any
    is, else the one way all were good, or "mixed"."""
    got = [verdict_on(reviews, p) for p in parts]
    if any(g not in VERDICTS for g in got):
        return ""
    got = [g for g in got if g != "nothing"]
    if not got:
        return "nothing"
    for worst in ("needs", "unsure"):
        if worst in got:
            return worst
    return got[0] if len(set(got)) == 1 else "mixed"


def report(d: str) -> str:
    """REPORT.md: per tape, the findings previewed and their verdicts, the
    moments decided recapture or splice a repair would do for, and those
    that still need one."""
    with open(os.path.join(d, "items.json"), encoding="utf-8") as fh:
        items = json.load(fh)
    reviews = read_reviews(d)
    findings: dict[str, list[dict]] = {}
    for i in items:
        findings.setdefault(i.get("finding", i["key"]), []).append(i)
    rows = [parts[0] for parts in findings.values()]
    verdicts = {parts[0]["key"]: finding_verdict(reviews, parts) for parts in findings.values()}
    v = lambda i: verdicts[i["key"]]
    other_way = lambda i: any(m in ("recapture", "splice") for m in i["decided"].split(","))
    out = ["# Field-fill repairs, looked at by eye", "",
           f"From {d} on {datetime.now().date().isoformat()}. Each finding a fill could mend -- a line or "
           "field dropout on one field, up to three frames, or a band, spike or corrupt event measured on the "
           "capture; not decided ignore, and not in the overscan unless decided repair -- with "
           "the damaged field's lines rebuilt from the neighbouring frames and, apart, from the other field, and "
           "the reviewer's verdict on each frame it repairs (finding_verdict).", "",
           "| Tape | Previewed | Good from the neighbouring frames | Good from the other field | "
           "Good, each frame its own way | Nothing to repair | Needs a recapture or splice | Can't tell | "
           "Not reviewed | Decided recapture or splice, a repair would do |",
           "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    tapes = list(dict.fromkeys(i["tape"] for i in rows))
    for tape in tapes + [None]:
        mine = [i for i in rows if tape is None or i["tape"] == tape]
        good = lambda i: v(i) in ("frames", "field", "mixed")
        cells = [len(mine)] + [sum(1 for i in mine if v(i) == x)
                               for x in ("frames", "field", "mixed", "nothing", "needs", "unsure")]
        cells += [sum(1 for i in mine if not v(i)), sum(1 for i in mine if good(i) and other_way(i))]
        name = "**all**" if tape is None else bf.short_tape(tape)
        out.append(f"| {name} | " + " | ".join(str(c) for c in cells) + " |")
    # A frame that needs a recapture or splice settles its finding's need,
    # though the finding is not reviewed until every frame of it is.
    parts_of = lambda i: findings[i.get("finding", i["key"])]
    need = [i for i in rows if any(verdict_on(reviews, p) == "needs" for p in parts_of(i))]
    notes = lambda i: "; ".join(n for n in (review_of(reviews, p).get("note") for p in parts_of(i)) if n)
    out += ["", f"## Needing a recapture or splice ({len(need)})", ""]
    out += [f"- {i['short']}  {i['time']}  {i['type']} rows {i['rows'][0]}-{i['rows'][1]} -- decided "
            f"{i['decided'] or 'nothing'}" + (f"; {notes(i)}" if notes(i) else "")
            + ("" if v(i) else " (not every frame reviewed yet)")
            for i in need] or ["None."]
    before = [i for i in rows if i.get("repaired")]
    if before:
        out += ["", f"## Repaired before ({len(before)})", ""]
        out += [f"- {i['short']}  {i['time']} -- {i['repaired']['at']}, in "
                f"{os.path.basename(i['repaired']['output'])}" + (f": {i['repaired']['how']}" if i['repaired']['how'] else "")
                for i in before]
    decided = [e for e in decided_left_out(d) if not repaired_before(e)]
    if decided:
        out += ["", f"## Not previewed, though decided on ({len(decided)})", ""]
        out += [f"- {line}" for line in left_out_lines(decided)]
        if any(not e.get("note") for e in decided):
            out += ["", LEFT_HAND_STEPS]
    kept = [e for e in read_left_out(d) if repaired_before(e)]
    if kept:
        out += ["", f"## Repaired before, so not previewed ({len(kept)})", "", repaired_line(kept)]
    unread = [e for e in read_left_out(d) if e["why"] == bf.LEFT_UNREAD]
    if unread:
        out += ["", f"## Left out: frames that could not be read ({len(unread)})", "",
                "Not previewed -- whether a repair would do is unknown; the capture's frames there did not decode:", ""]
        out += [f"- {bf.short_tape(r['tape'])}  {r['time']}" for r in unread]
    text = "\n".join(out) + "\n"
    with open(os.path.join(d, "REPORT.md"), "w", encoding="utf-8") as fh:
        fh.write(text)
    return text


# ---------------------------------------------------------------- the page

PAGE = r"""<!doctype html>
<html><head><meta charset="utf-8"><title>Repair previews</title>
<style>
:root { --bg:#16181c; --panel:#20232a; --fg:#e6e6e6; --dim:#9aa0a6; --accent:#4fc3f7; --bad:#ef5350; }
* { box-sizing:border-box; }
html { font-size:clamp(14px, 0.55vw, 24px); }
html, body { margin:0; height:100%; background:var(--bg); color:var(--fg); font-family:system-ui, sans-serif; }
#app { display:grid; grid-template-rows:minmax(0, 1fr) auto; height:100vh; }
#view { position:relative; overflow:auto; background:#000; min-height:0; }
#view img { display:block; margin:0 auto; cursor:zoom-in; }
#view.zoomed img { cursor:zoom-out; }
/* The bar is one height whatever it says, and every text that changes from
   finding to finding or frame to frame has a place of its own: no button
   moves under the pointer, and the picture keeps its size. */
#bar { background:var(--panel); padding:0.5em 0.8em; display:grid; grid-template-columns:auto 1fr auto; gap:0.8em;
       align-items:end; height:min(26em, 55vh); overflow:hidden; }
#middle { align-self:stretch; display:flex; flex-direction:column; align-items:flex-start; min-height:0;
          overflow-y:auto; }
#info { align-self:stretch; flex:1 1 0; min-height:2.6em; overflow-y:auto; }
#reading, #status { align-self:stretch; flex:none; height:2.6em; overflow-y:auto; }
#contextControls, #verdicts { flex:none; }
#pos { display:inline-block; min-width:5.5em; text-align:center; }
#bar select { max-width:15em; }
/* A narrow screen: the lists and the moves between findings share the top
   row, the rest the full width under them. */
@media (max-width:1500px) {
  #bar { grid-template-columns:auto 1fr; grid-template-rows:auto minmax(0, 1fr); }
  #bar > div:first-child { grid-column:1; grid-row:1; }
  #bar > div:last-child { grid-column:2; grid-row:1; justify-self:end; }
  #middle { grid-column:1 / span 2; grid-row:2; }
}
select, button, input, textarea { background:#2b2f37; color:var(--fg); border:1px solid #3a3f48; border-radius:4px;
       padding:4px 8px; font:inherit; }
button.on { background:var(--accent); color:#000; }
button.measured { outline:2px dashed #ffb74d; outline-offset:1px; }
#verdicts button { margin:2px; } button kbd { color:var(--dim); margin-left:4px; }
button.on kbd { color:#000; }
#title { font-weight:bold; } #what { color:var(--dim); white-space:pre-line; }
#status { color:var(--dim); } #status.bad { color:var(--bad); }
#note { width:100%; height:3.2em; }
#goto { width:6em; }
#marks { position:absolute; left:0; top:0; width:0; height:0; pointer-events:none; }
#marks div { position:absolute; background:rgba(0, 200, 255, 0.22); outline:1px solid rgba(0, 200, 255, 0.9); }
#apart { color:#ffb74d; } #apart button { margin-left:0.5em; padding:0 6px; }
</style></head><body><div id="app">
<div id="view"><img id="img" alt="" draggable="false"><div id="marks"></div></div>
<div id="bar">
  <div>
    <select id="tape"></select>
    <select id="filter">
      <option value="all">every finding</option>
      <option value="open">not yet reviewed</option>
      <option value="other">decided recapture or splice</option>
      <option value="repair">decided repair only</option>
      <option value="done">reviewed</option>
    </select><br>
    view <kbd>s</kbd>: <button data-view="pair">side by side</button><button data-view="zoomed">rows magnified</button>
    zoom <kbd>z</kbd>: <button data-zoom="1">fit</button><button data-zoom="2">2x</button><button data-zoom="4">4x</button>
  </div>
  <div id="middle">
    <div id="info"><div id="title"></div><div id="what"></div><div id="apart"></div></div>
    <button id="explore">explore neighbouring frames<kbd>e</kbd></button>
    <div id="contextControls" hidden>
      <button id="frameBack10">−10 frames</button><button id="frameBack">← frame<kbd>[</kbd></button>
      <label>Time or frame <input id="contextFrame" type="text" style="width:9em"
        title="a time, as 0:18:55.034 or 18:55, or a frame number"></label>
      <button id="frameGo">go</button><button id="frameNext">frame →<kbd>]</kbd></button>
      <button id="frameNext10">+10 frames</button><button id="returnPreview">return to repair preview<kbd>Esc</kbd></button>
      <div id="showButtons">show:
        <button data-show="">whole frame</button><button data-show="even">even lines</button><button
        data-show="odd">odd lines</button><kbd>v</kbd></div>
      <div id="fieldButtons">marked rows damaged in:
        <button data-field="">both fields</button><button data-field="even">even lines</button><button
        data-field="odd">odd lines</button><kbd>f</kbd></div>
      <div id="reading"></div>
      <div id="contextHelp">Drag up or down over damaged rows (sideways moves a zoomed picture). "show" draws one
        field alone: the torn one has broken blocks -- say which under "marked rows damaged in" (the measured one
        is outlined); only one field can be mended from the other. Marks save at once; rebuild the previews to
        see them filled.</div>
    </div>
    <div id="verdicts">
      <button data-v="frames">good: from the neighbouring frames<kbd>1</kbd></button>
      <button data-v="field">good: from the other field<kbd>2</kbd></button>
      <button data-v="needs">needs a recapture or splice<kbd>3</kbd></button>
      <button data-v="unsure">can't tell<kbd>4</kbd></button>
      <button data-v="nothing">nothing to repair here<kbd>5</kbd></button>
      <button id="measure">the repairs miss damage: measure it<kbd>m</kbd></button>
      <button id="clearRows" title="drag up or down over the picture to mark damaged rows">clear marked rows<kbd>x</kbd></button>
    </div>
    <textarea id="note" placeholder="note (n; Esc to leave it)"></textarea>
    <div id="status"></div>
  </div>
  <div>
    <button id="first">&#8676; first<kbd>Home</kbd></button><button id="prev">&larr; previous<kbd>&larr; j</kbd></button>
    <span id="pos" title="go to a position (g)"></span><input id="goto" type="number" min="1" hidden>
    <button id="next">next &rarr;<kbd>&rarr; k</kbd></button><button id="last">last &#8677;<kbd>End</kbd></button><br>
    <button id="open">next not reviewed &#8677;<kbd>u</kbd></button>
    <button id="stop" title="save what is typed, then stop this page: the command in the terminal ends">finished: stop the page</button>
  </div>
</div>
</div>
<script>
const $ = id => document.getElementById(id);
let all = [], shown = [], at = 0, view = "pair", zoom = 1;
let fieldShown = "";            // exploring: the whole frame, or one field alone ("even", "odd")
let context = null, contextRequest = 0;
const VERDICTS = ["frames", "field", "needs", "unsure", "nothing"];
const reviewed = i => VERDICTS.includes(i.verdict);
const otherWay = i => i.decided.split(",").some(m => m === "recapture" || m === "splice");
function matches(i, tape, f) {
  return (!tape || i.tape === tape) && (f === "all" || (f === "open" && !reviewed(i)) ||
    (f === "done" && reviewed(i)) || (f === "other" && otherWay(i)) || (f === "repair" && !otherWay(i)));
}
function keep() { try { localStorage.setItem("repair-previews", JSON.stringify(
  {tape: $("tape").value, filter: $("filter").value, key: shown[at] && shown[at].key, view, zoom})); } catch (e) {} }
// The list is made when the tape or filter is chosen, and on loading, and
// holds still while it is worked through; a finding `key` it no longer
// holds is followed by the next one it does.
function refilter(key) {
  const tape = $("tape").value, f = $("filter").value;
  shown = all.filter(i => matches(i, tape, f));
  const place = new Map(all.map((i, n) => [i, n]));
  const from = key ? all.findIndex(i => i.key === key) : -1;
  at = Math.max(0, shown.findIndex(i => place.get(i) >= from)); show();
}
function status(t, bad) { $("status").textContent = t || ""; $("status").className = bad ? "bad" : ""; }
function show() {
  context = null; contextRequest++;
  $("contextControls").hidden = true; $("explore").hidden = false;
  $("note").disabled = false; $("note").hidden = false; $("measure").hidden = false;
  for (const b of document.querySelectorAll("[data-v]")) { b.disabled = false; b.hidden = false; }
  const i = shown[at];
  $("pos").textContent = shown.length ? `${at + 1} / ${shown.length}` : "nothing to show";
  for (const b of document.querySelectorAll("[data-view]")) b.classList.toggle("on", b.dataset.view === view);
  for (const b of document.querySelectorAll("[data-zoom]")) b.classList.toggle("on", +b.dataset.zoom === zoom);
  if (!i) { $("img").removeAttribute("src"); $("title").textContent = ""; $("what").textContent = ""; return; }
  const first = i.run ? i.run[0] : i.frame, count = i.run ? i.run[1] : i.frames;
  $("title").textContent = `${i.short}  ${i.time}  (${i.type}` +
    (i.measured && i.type !== "line" ? `, the field measured: ${i.field || "-"}`
      : ` rows ${i.rows[0]}-${i.rows[1]}, ${i.field} field${i.measured ? ", measured" : ""}`) +
    `${count > 1 ? ", " + count + " frames" : ""})` +
    (i.part && i.part[1] > 1 ? `  --  frame ${i.part[0]} of ${i.part[1]} to repair: f${i.shown}` : "");
  const other = i.field === "even" ? "odd" : "even";
  // Each frame is filled on its own damage and lined up on its own: an
  // event of several frames names the frame of each run and fill, and the
  // shifts are the shown frame's.
  const spans = runs => runs.map(r => `${r[0]}-${r[1]}`).join(", ");
  const perFrame = i.both_by_frame && i.both_by_frame.length > 1;
  const damaged = perFrame
    ? i.both_by_frame.map((runs, k) => runs.length ? `f${first + k} rows ${spans(runs)}` : "").filter(Boolean).join("; ")
    : (i.both.length ? `rows ${spans(i.both)}` : "");
  const fills = i.fill_by_frame || [[i.fill]];
  const sameFill = fills.every(f => JSON.stringify(f) === JSON.stringify(fills[0]));
  const filled = sameFill ? spans(fills[0]) : fills.map((f, k) => `f${first + k} ` + (spans(f) || "none")).join("; ");
  const shifts = (i.shifts_by_frame || [])[i.shown - first] || [];
  const hand = i.hand || [], applied = (i.hand_by_frame || [])[i.shown - first] || [];
  const unfilled = (i.hand_unfilled || {})[i.shown], waiting = minus(hand, applied), done = minus(hand, waiting);
  // The field the still was drawn with, and the one said now, for the next build.
  const drawnWith = i.manual ? i.hand_field : (i.hand_fields || {})[i.shown];
  const fieldOf = f => f && (i.manual || f === i.field) ? `the ${f} lines` : "both fields" +
    (f ? ` (you said the ${f} lines; this finding fills the ${i.field} lines)` : "");
  const where = fieldOf(drawnWith), next = fieldOf(i.field_said ?? drawnWith);
  const refs = (i.refs_by_frame || [])[i.shown - first] || i.neighbours;
  const measured = !i.measured ? "" :
    `\nmeasured on the capture: ` + (count > 1 ? `frames f${first}-f${first + count - 1}` : `frame f${first}`) +
    ` damaged (the finding: ${i.frames > 1 ? `f${i.frame}-f${i.frame + i.frames - 1}` : `f${i.frame}`})` +
    (i.clean ? i.neighbours.map((f, n) => i.clean[n] ? "" : `; no clean frame found near f${f}, which stands in`).join("") : "") +
    (i.neighbours.length === 1 ? `; no clean frame found close by ${i.neighbours[0] < first ? "after" : "before"} it: ` +
      `filled from f${i.neighbours[0]} alone` : "");
  $("what").textContent = (i.manual ? "damage marked manually while exploring the capture, in " +
      (i.hand_field ? `the ${i.hand_field} lines` : "both fields") + " (f while exploring says which)\n"
    : i.marked ? "marked by you in glitches.tsv\n" : "") +
    `decided: ${i.decided || "nothing yet"} -- proposed ${i.proposed.toUpperCase()}, ` +
    `DVD: ${i.dvd || "-"}` + measured +
    (i.measured && i.found === false ? "\nno damaged lines found against the clean frames: the fills change nothing"
      : `\nfilled: ${i.field} lines ${filled}` + (i.measured && i.type !== "line" ? "" : ` (detected ${i.rows[0]}-${i.rows[1]})`)) +
    (damaged ? `; the ${other} field is damaged too on ${damaged} (yellow): a field fill cannot mend those` : "") +
    (i.whole ? "\nthe whole field rebuilt: the frame at half its vertical detail" : "") +
    (shifts.length ? `\nfrom the ${i.measured ? "clean" : "neighbouring"} frames, lined up with f${i.shown}: ` + refs.map((f, n) => `f${f} shifted ${shifts[n][1]} rows, ${shifts[n][2]} columns (left ${shifts[n][0]} apart)`).join("; ") +
      ((i.moving_by_frame || [])[i.shown - first] ? "; what moves between them followed to this frame's moment" : "") : "") +
    (hand.length ? "\nrows you marked on this frame: " + (unfilled ? `${spans(hand)} -- not filled: ${unfilled}`
      : [done.length ? `${spans(done)} -- filled in ${where} (cyan)` +
           (next !== where ? `, in ${next} at the next build` : "") : "",
         waiting.length ? `${spans(waiting)} -- the next build fills ${next} there` : ""].filter(Boolean).join("; "))
      : "") +
    (i.repaired ? `\nrepaired before, ${i.repaired.at}: in ${i.repaired.output}` +
      (i.repaired.how ? ` -- ${i.repaired.how}` : "") : "") +
    (i.donor ? `\ndonor: ${i.donor}` : "") +
    (i.grown ? "\nmeasured from its detected rows, as you asked (m to stop)"
      : i.asked ? "\nmeasuring asked for: build the previews again to see it" : "");
  // Rows you marked on frames of the finding with no entry of their own.
  $("apart").innerHTML = Object.entries(i.hand_elsewhere || {}).map(([f, rows]) => {
    const why = (i.hand_unfilled || {})[f];
    return `<div>rows you marked on f${f}: ${spans(rows)} -- ` +
      (why ? `not filled: ${why}` : "that frame has no preview of its own; the next build takes them in if it can") +
      `<button data-frame="${f}">clear them</button></div>`;
  }).join("");
  $("measure").classList.toggle("on", !!i.asked);
  for (const b of document.querySelectorAll("[data-v]")) {
    b.classList.toggle("on", b.dataset.v === i.verdict);
    b.disabled = !!i.manual && !i.hand_field && b.dataset.v === "field";
  }
  $("note").value = i.note || "";
  const src = `/stills/${encodeURIComponent(i.tape)}/${encodeURIComponent(view === "pair" ? i.pair : i.zoomed)}`;
  if ($("img").getAttribute("src") !== src) $("img").src = src; else place();
  drawMarks();
  status(reviewed(i) ? "reviewed" : "not yet reviewed");
  keep();
}
// Every change the page saves joins one queue the moment it is made, and is
// sent in turn. One the server refuses, or that cannot reach it, is kept
// with what it was for (`what`: the record it is saved to, and the frame)
// until a later change to the same thing is saved -- or, for `cancels(what)`
// of a change saved, any older one it makes moot (rows cleared from a frame:
// the marks before it on that frame), and in turn what each of those would
// have made moot before it (a clear made moot by a mark saved after it still
// takes the marks before it); "finished: stop the page" sends those again
// first, in the order they were made, each with its own `cancels`, and stops
// the page only once every change is saved. Which change is older is the
// order they were made in (`order`), never when one was last sent: sent
// again, a change keeps its place -- an old clear saved at last makes moot
// only the marks made before it.
let chain = Promise.resolve(), made = 0;
const latest = new Map(), failed = new Map();
function enqueue(what, op, cancels = () => false, order = undefined) {
  if (order === undefined) { order = ++made; latest.set(what, order); }
  chain = chain.then(async () => {
    let ok = false;
    try { ok = await op(order); } catch (e) { status("not saved: " + e.message, true); }
    if (ok) {
      // This change, sent again at last, or an older one of the same thing.
      if ((failed.get(what)?.order ?? Infinity) <= order) failed.delete(what);
      const moot = [{order, test: w => w === what || cancels(w)}];
      while (moot.length) {
        const by = moot.pop();
        for (const [w, f] of [...failed]) {
          if (f.order < by.order && by.test(w)) { failed.delete(w); moot.push({order: f.order, test: f.cancels}); }
        }
      }
    } else if (latest.get(what) === order) failed.set(what, {op, order, cancels});
  });
  return chain;
}
// Each entry keeps the verdict the server last confirmed (i.savedVerdict).
// A save refused, with no later save of the entry waiting behind it, puts
// the verdict shown back to that -- nothing unsaved counts as reviewed --
// while the note typed stays in its box, kept to be sent again.
function save(i, verdict, note) {
  const what = "review " + i.key;
  i.verdict = verdict; i.note = note; if (shown[at] === i) show();
  const body = JSON.stringify({key: i.key, verdict, note});
  return enqueue(what, async order => {
    try {
      const r = await fetch("/api/review", {method: "POST", headers: {"Content-Type": "application/json"}, body});
      const out = await r.json();
      if (!r.ok) throw new Error(out.error || "not saved");
      i.savedVerdict = verdict;
      if (latest.get(what) === order) i.verdict = verdict;
      if (shown[at] === i) { show(); status("saved"); }
      return true;
    } catch (e) {
      if (latest.get(what) === order) { i.verdict = i.savedVerdict || ""; if (shown[at] === i) show(); }
      status("not saved: " + e.message + " -- finished: stop the page sends it again", true);
      return false;
    }
  });
}
function verdict(v) { const i = shown[at];
  if (i && !(i.manual && !i.hand_field && v === "field")) return save(i, i.verdict === v ? "" : v, $("note").value); }
async function exploreFrame(frame, time) {
  const i = shown[at]; if (!i) return;
  const request = ++contextRequest;
  const previous = context;
  const asked = time ? `capture at ${time}` : `capture frame ${frame}`;
  if (time) frame = previous ? previous.frame : i.shown;    // stepped from until the server names the time's frame
  view = "pair"; drag = null;
  context = {frame, total: previous?.total, ready: false, rows: []};
  $("note").disabled = true;
  $("note").hidden = true; $("measure").hidden = true;
  $("contextControls").hidden = false; $("explore").hidden = true;
  for (const b of document.querySelectorAll("[data-v]")) { b.disabled = true; b.hidden = true; }
  $("title").textContent = `${i.short}: loading ${asked}…`;
  $("img").removeAttribute("src"); $("marks").innerHTML = "";
  try {
    const query = time ? `time=${encodeURIComponent(time)}` : `frame=${frame}`;
    const r = await fetch(`/api/context?key=${encodeURIComponent(i.key)}&${query}`);
    const out = await r.json();
    if (request !== contextRequest) return;     // an older decode must not replace the requested frame
    if (!r.ok) throw new Error(out.error || "frame cannot be read");
    context = {...out, ready: false}; showField(); showReading();
    $("contextFrame").value = out.time;
    $("frameBack").disabled = $("frameBack10").disabled = out.frame === 0;
    $("frameNext").disabled = $("frameNext10").disabled = out.frame === out.total - 1;
    const n = Math.abs(out.apart), from = out.apart === 0 ? "the finding's own frame"
      : `${n} frame${n === 1 ? "" : "s"} ${out.apart > 0 ? "after" : "before"} the finding's (${out.from})`;
    $("title").textContent = `${i.short}  ${out.time}  capture frame ${out.frame} / ${out.total - 1} -- ${from}`;
    $("what").textContent = out.owner
      ? `Original capture: the frame of the finding at ${out.owner.time}. Rows you mark here are that ` +
        `finding's, as on its preview. It fills the ${out.owner.field} lines: rows you say are damaged in ` +
        "them alone the other field can mend too."
      : "Original capture. Drag over damage even if the detector found nothing here.";
    $("apart").textContent = "";
    showView();
    status("loading the picture; marking is enabled once it is visible");
  } catch (e) {
    if (request === contextRequest) { context = previous ? {...previous, ready: false} : {frame, ready: false, rows: []};
      status(e.message, true); }
  }
}
async function startExplore(frame, time) {
  await flush(); return exploreFrame(frame === undefined ? shown[at]?.shown : frame, time); }
function stepFrame(delta) {
  const i = shown[at]; if (!i) return;
  const frame = context ? context.frame : i.shown;
  const last = context && context.total ? context.total - 1 : Infinity;
  return startExplore(Math.max(0, Math.min(last, frame + delta)));
}
$("explore").onclick = () => startExplore();
$("frameBack").onclick = () => stepFrame(-1); $("frameNext").onclick = () => stepFrame(1);
$("frameBack10").onclick = () => stepFrame(-10); $("frameNext10").onclick = () => stepFrame(10);
// A whole number is a frame; anything with a colon is a time, which the
// server turns into the frame on the screen then.
$("frameGo").onclick = () => { const v = $("contextFrame").value.trim();
  if (/^\d+$/.test(v)) return startExplore(Number(v));
  if (v.includes(":")) return startExplore(undefined, v);
  status("type a time, as 0:18:55.034 or 18:55, or a whole frame number", true); };
$("returnPreview").onclick = () => show();
$("contextFrame").onkeydown = e => { if (e.key === "Enter") $("frameGo").onclick();
  else if (e.key === "Escape") show(); };
let noteTimer = null;
$("note").oninput = () => { clearTimeout(noteTimer); noteTimer = setTimeout(() => {
  noteTimer = null; const i = shown[at]; if (i) save(i, i.verdict || "", $("note").value); }, 800); };
function flushNote() { if (noteTimer) { clearTimeout(noteTimer); noteTimer = null;
  const i = shown[at]; if (i) save(i, i.verdict || "", $("note").value); } }
async function flush() { flushNote(); await chain; }
// Stepping past a finding records nothing: a repair is good enough only
// when it is seen to be.
async function goTo(k) { await flush(); if (!shown.length) { show(); return; }
  at = Math.min(shown.length - 1, Math.max(0, k)); show(); }
const go = d => goTo(at + d);
function nextOpen() { for (let n = 1; n <= shown.length; n++) { const k = (at + n) % shown.length;
  if (!reviewed(shown[k])) return k; } return at; }
for (const b of document.querySelectorAll("[data-v]")) b.onclick = () => verdict(b.dataset.v);
// Asking for a finding to be measured from its detected rows -- every frame
// of it -- is kept apart from the verdicts, and taken up by the next build.
function askMeasure() {
  if (context) { status("return to the repair preview to request remeasurement"); return; }
  flushNote();                                       // a note still being typed is saved first
  const i = shown[at]; if (!i) return;
  const on = !i.asked, finding = i.finding || i.key;
  return enqueue("measure " + finding, async () => {
    const r = await fetch("/api/measure", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({key: i.key, on})});
    if (!r.ok) { status("not saved: measuring not asked for", true); return false; }
    for (const x of all) if ((x.finding || x.key) === finding) x.asked = on;
    show();
    status(on ? "measuring asked for: the next preview build measures this finding from its detected rows"
              : "no longer asked for");
    return true;
  });
}
$("measure").onclick = askMeasure;
// Rows the repairs miss, marked by dragging up or down over the side-by-side
// picture -- any of its three panels, the rows the same in each -- are kept
// with the frame shown, apart from the verdicts, and filled from the
// neighbouring frames at the next build -- in both fields, unless said while
// exploring to be in the field the finding fills; x clears the frame's.
const BAND = __BAND__, ROWS = __ROWS__;          // a still's label band over its picture; the picture's rows
function rowAt(y) {
  const im = $("img"), r = im.getBoundingClientRect ? im.getBoundingClientRect() : null;
  if (!r || !r.height || !im.naturalHeight) return null;
  return Math.floor((y - r.top) / r.height * im.naturalHeight) - (context ? 0 : BAND);
}
const span = (a, b) => [Math.max(0, Math.min(a, b)), Math.min(ROWS - 1, Math.max(a, b))];
// A field shown alone draws each of its lines on two rows (field_view): even
// line 2k on rows 2k and 2k+1, odd line 2k+1 on rows 2k+1 and 2k+2 (and on
// row 0). A drag over it marks the lines drawn where it starts and ends.
const lineAt = (row, field) => field === "even" ? row - row % 2 : row === 0 ? 1 : row % 2 ? row : row - 1;
const fieldLines = rows => context && fieldShown ? rows.map(r => lineAt(r, fieldShown)) : rows;
// The rows of `ranges` ([[first, last], ...]) outside those of `taken`.
function minus(ranges, taken) {
  let out = ranges.map(r => r.slice());
  for (const [a, b] of taken)
    out = out.flatMap(([x, y]) => [[x, Math.min(y, a - 1)], [Math.max(x, b + 1), y]]).filter(r => r[0] <= r[1]);
  return out;
}
function drawMarks(extra) {
  // Over the picture: rows being dragged, and rows marked that wait for a
  // build or could not be filled. Rows a build has filled are left clear to
  // be judged, marked beside the frame in the still's margins (cyan).
  const i = shown[at], im = $("img"), nh = im.naturalHeight;
  const first = i ? (i.run ? i.run[0] : i.frame) : 0;
  const waiting = context ? context.rows : i ? minus(i.hand || [], (i.hand_by_frame || [])[i.shown - first] || []) : [];
  const rows = view === "pair" && i && nh ? waiting.concat(extra ? [extra] : []) : [];
  const k = nh ? im.offsetHeight / nh : 0;
  $("marks").innerHTML = rows.filter(r => r[1] >= r[0]).map(([a, b]) => `<div style="left:${im.offsetLeft}px;` +
    `width:${im.offsetWidth}px;top:${im.offsetTop + ((context ? 0 : BAND) + a) * k}px;height:${(b - a + 1) * k}px"></div>`).join("");
}
// A drag marks rows only if, from where it began to where it ends, it went
// more up or down than sideways. Once it goes further sideways than up or
// down it moves a zoomed picture instead, and marks nothing, whatever it
// did first.
let drag = null, dragged = false;
$("img").onmousedown = e => {
  dragged = false;
  if (context && !context.ready) return;
  if (view !== "pair" || e.button !== 0) return;
  const a = rowAt(e.clientY); if (a === null) return;
  const v = $("view");
  e.preventDefault(); drag = {x: e.clientX || 0, y: e.clientY, a, moving: false, left: v.scrollLeft || 0, top: v.scrollTop || 0};
};
const upright = (dx, dy) => Math.abs(dy) > 3 && Math.abs(dy) >= Math.abs(dx);
document.addEventListener("mousemove", e => {
  if (!drag) return;
  const dx = (e.clientX || 0) - drag.x, dy = e.clientY - drag.y;
  if (Math.max(Math.abs(dx), Math.abs(dy)) > 3) dragged = true;
  if (!drag.moving && Math.abs(dx) > 8 && Math.abs(dx) > Math.abs(dy)) { drag.moving = true; drawMarks(); }
  if (drag.moving) { $("view").scrollLeft = drag.left - dx; $("view").scrollTop = drag.top - dy; return; }
  const b = rowAt(e.clientY);
  if (b !== null) drawMarks(upright(dx, dy) ? span(drag.a, b) : undefined);
});
document.addEventListener("mouseup", e => {
  if (!drag) return;
  const dx = (e.clientX || 0) - drag.x, dy = e.clientY - drag.y;
  const a = drag.a, b = rowAt(e.clientY), moving = drag.moving; drag = null;
  if (moving || !upright(dx, dy)) { drawMarks(); return; }
  if (b !== null) markRows(fieldLines(span(a, b)));
});
function markRows(rows) {
  if (context) return saveContextRows(rows);
  flushNote();                                       // a note still being typed is saved first
  const i = shown[at]; if (!i) return;
  if (rows[0] > rows[1]) { drawMarks(); return; }   // wholly over the label, not the picture
  const frame = i.shown, record = i.finding || i.key;
  return enqueue(`rows ${record} ${frame} ${rows}`, async () => {
    const r = await fetch("/api/rows", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({key: i.key, rows})});
    const out = await r.json();
    if (!r.ok) { drawMarks(); status("not saved: " + (out.error || ""), true); return false; }
    i.hand = out.rows; i.field_said = out.field || ""; if (shown[at] === i) show();
    status(`rows ${rows[0]}-${rows[1]} marked on f${frame}: the next build fills them in both fields, unless ` +
           "you say which field they are damaged in -- explore neighbouring frames, then the buttons there");
    return true;
  }, w => w === `clear ${record} ${frame}`);
}
function clearRows(frame) {
  if (context) return saveContextRows(null);
  flushNote();
  const i = shown[at]; if (!i) return;
  if (frame === undefined) { if (!(i.hand || []).length) return; frame = i.shown; }
  const record = i.finding || i.key;
  return enqueue(`clear ${record} ${frame}`, async () => {
    const r = await fetch("/api/rows", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({key: i.key, clear: true, frame})});
    const out = await r.json();
    if (!r.ok) { status("not cleared: " + (out.error || ""), true); return false; }
    if (frame === i.shown) { i.hand = out.rows; i.field_said = out.field || ""; }
    else for (const x of all) if ((x.finding || x.key) === (i.finding || i.key) && x.hand_elsewhere) delete x.hand_elsewhere[frame];
    if (shown[at] === i) show();
    status(`the rows marked on f${frame} cleared`);
    return true;
  }, w => w.startsWith(`rows ${record} ${frame} `));
}
$("clearRows").onclick = () => clearRows();
const FIELDS = ["", "even", "odd"];
const fieldSaid = f => f ? `the ${f} lines` : "both fields";
// The field a frame's marked rows are damaged in: the one its button names,
// or with f the one after the field saved last -- worked out in the queue of
// saves, never before the save before it is done, however fast they come.
function showField() {
  for (const b of document.querySelectorAll("[data-field]"))
    b.classList.toggle("on", !!context && b.dataset.field === (context.field || ""));
}
// One field alone, its lines doubled where they are in the frame: the torn
// field shows torn, the other whole -- which an interlaced frame hides.
const pictureOf = c => (fieldShown && c[fieldShown]) || c.image;
function showView() {
  for (const b of document.querySelectorAll("[data-show]")) b.classList.toggle("on", b.dataset.show === fieldShown);
  if (context && context.image) $("img").src = pictureOf(context);
}
function setShown(f) { fieldShown = f; showView(); }
$("showButtons").onclick = e => {
  const f = e.target && e.target.dataset ? e.target.dataset.show : undefined;
  if (f !== undefined) setShown(f);
};
// What the server measured on the frame's marked rows (copied_lines): the
// field it names outlined, to be checked with "show" and said, or not.
function showReading() {
  const r = context && context.reading;
  for (const b of document.querySelectorAll("[data-field]"))
    b.classList.toggle("measured", !!r && !!r.torn && b.dataset.field === r.torn);
  $("reading").textContent = !r ? "" :
    `measured on the rows marked -- lines the dropout compensator copied: even ${r.even[0]} of ${r.even[1]}, ` +
    `odd ${r.odd[0]} of ${r.odd[1]}: ` + (r.torn
      ? `the ${r.torn} lines look torn (outlined). Check with "show", then say so.`
      : `not enough to tell which field -- compare "show: even lines" and "odd lines".`);
}
function setField(chosen) {
  const current = context, i = shown[at];
  if (!current || !current.ready || !i) return;
  let field = chosen;
  const record = current.owner ? current.owner.finding : `manual:${i.tape}:f${current.frame}`;
  return enqueue(`field ${record} ${current.frame}`, async () => {
  if (!(current.rows || []).length) { status("mark the damaged rows first, then say which field they are in", true); return true; }
  // f: the field after the one saved last, worked out when its turn comes;
  // sent again, the same one.
  if (field === undefined) field = FIELDS[(FIELDS.indexOf(current.field || "") + 1) % FIELDS.length];
  try {
    const r = await fetch("/api/rows", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({key: i.key, context: true, frame: current.frame, capture: current.capture, field})});
    const out = await r.json(); if (!r.ok) throw new Error(out.error || "not saved");
    current.field = out.field;
    const owner = current.owner;
    for (const x of all) if ((x.finding || x.key) === record && x.shown === current.frame) x.field_said = out.field;
    if (context === current) {
      showField();
      status(`f${current.frame}: damaged in ${fieldSaid(out.field)}` + (!out.field ? ""
        : owner && out.field !== owner.field
          ? ` -- but the finding fills the ${owner.field} lines: the next build fills these rows in both ` +
            "fields, from the neighbouring frames alone"
          : " -- the next build can repair those lines from the other field too"));
    }
    return true;
  } catch (e) { status("not saved: " + e.message, true); return false; }
  });
}
function saveContextRows(rows) {
  const current = context, i = shown[at];
  if (!current || !current.ready || !i || (rows && rows[0] > rows[1])) return;
  flushNote();
  // A finding's own frame keeps its marks with the finding, as its preview
  // does; any other, for the tape's frame, whichever finding it was explored from.
  const record = current.owner ? current.owner.finding : `manual:${i.tape}:f${current.frame}`;
  const marks = `rows ${record} ${current.frame} `, clear = `clear ${record} ${current.frame}`;
  return enqueue(rows ? marks + rows : clear, async () => {
  try {
    const r = await fetch("/api/rows", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({key: i.key, context: true, frame: current.frame,
        capture: current.capture, ...(rows ? {rows} : {clear: true})})});
    const out = await r.json(); if (!r.ok) throw new Error(out.error || "not saved");
    current.rows = out.rows; current.field = out.field || ""; current.reading = out.reading;
    for (const x of all) if ((x.finding || x.key) === record && x.shown === current.frame) {
      if (current.owner) x.hand = out.owned;
      x.field_said = out.field || "";
    }
    if (context === current) {
      drawMarks(); showField(); showReading();
      status(current.owner
        ? (rows ? `rows ${rows[0]}-${rows[1]} marked on f${current.frame}, the finding's own frame, damaged in ` +
                  `${fieldSaid(current.field)} (the buttons above change it): rebuild the previews, then review it`
                : `the rows marked on f${current.frame} cleared`)
        : rows ? `marked f${current.frame}, damaged in ${fieldSaid(current.field)} (the buttons above change it): ` +
                 "rebuild the previews, then review the new manual repair"
               : `manual marks on f${current.frame} cleared`);
    }
    return true;
  } catch (e) { status("not saved: " + e.message, true); return false; }
  }, rows ? w => w === clear : w => w.startsWith(marks));
}
$("fieldButtons").onclick = e => {
  const f = e.target && e.target.dataset ? e.target.dataset.field : undefined;
  if (f !== undefined) setField(f);
};
$("apart").onclick = e => { const f = e.target && e.target.dataset && e.target.dataset.frame; if (f) clearRows(+f); };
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
  drawMarks();
}
function setZoom(z, cx, cy) {
  zoom = z;
  for (const b of document.querySelectorAll("[data-zoom]")) b.classList.toggle("on", +b.dataset.zoom === z);
  keep(); place(cx, cy);
}
$("img").onload = () => {
  if (context && $("img").getAttribute("src") === pictureOf(context)) {
    context.ready = true;
    status("drag over damaged rows; [ and ] step capture frames; Esc returns to the preview" +
           ((context.rows || []).length ? `; marked rows damaged in ${fieldSaid(context.field)}` : ""));
  }
  place();
};
window.addEventListener("resize", () => place());
$("img").onclick = e => {
  if (dragged) { dragged = false; return; }          // the end of a drag marking rows, not a click
  const r = $("img").getBoundingClientRect();
  if (zoom > 1) setZoom(1, 0.5, 0.5);
  else setZoom(2, (e.clientX - r.left) / r.width, (e.clientY - r.top) / r.height);
};
for (const b of document.querySelectorAll("[data-zoom]")) b.onclick = () => setZoom(+b.dataset.zoom);
$("prev").onclick = () => go(-1); $("next").onclick = () => go(1);
$("first").onclick = () => goTo(0); $("last").onclick = () => goTo(shown.length - 1);
// Finished: what is typed is saved, then the page's server is stopped -- the
// command that started it in the terminal ends, as Ctrl-C there would.
$("stop").onclick = async () => {
  // What could not be saved before this click is sent again, once each,
  // unless a later change to the same thing has been saved since. What
  // fails now is sent again by the next click.
  const before = [...failed].sort((a, b) => a[1].order - b[1].order);
  await flush();
  for (const [what, f] of before) if (failed.get(what) === f) enqueue(what, f.op, f.cancels, f.order);
  await chain;
  if (failed.size) {
    status(`not stopped: ${failed.size} change(s) could not be saved (${[...failed.keys()].join("; ")}) -- ` +
           "the page stays open; click finished again to try once more, or note them first", true);
    return;
  }
  try {
    const r = await fetch("/api/stop", {method: "POST", headers: {"Content-Type": "application/json"}, body: "{}"});
    if (!r.ok) throw new Error("refused");
    status("stopped: close this tab; the command in the terminal has ended");
  } catch (e) { status("the page could not be stopped from here: press Ctrl-C in the terminal", true); }
}; $("open").onclick = () => goTo(nextOpen());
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
// A focused list keeps the keys that work it (up and down choose, one choice
// after another). Any other key is the page's, and must not move the list as
// well: a closed list moves on left, right, Home, End, PageUp, PageDown and
// a typed letter.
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
  if (k === "Escape" && context) { e.preventDefault(); show(); return; }
  if (k === "e") { e.preventDefault(); if (context) show(); else startExplore(); return; }
  if (k === "[" || k === "]") { e.preventDefault(); stepFrame(k === "[" ? -1 : 1); return; }
  if (k === "f" && context) { e.preventDefault(); setField(); return; }
  if (k === "v" && context) { e.preventDefault(); setShown(FIELDS[(FIELDS.indexOf(fieldShown) + 1) % FIELDS.length]); return; }
  if (context && (k === "ArrowLeft" || k === "ArrowRight")) {
    e.preventDefault(); stepFrame(k === "ArrowLeft" ? -1 : 1); return;
  }
  if (context && ((k >= "1" && k <= "5") || k === "s")) return;
  if (k >= "1" && k <= "5") { e.preventDefault(); verdict(VERDICTS[+k - 1]); }
  else if (k === "ArrowRight" || k === "k") { e.preventDefault(); go(1); }
  else if (k === "ArrowLeft" || k === "j") { e.preventDefault(); go(-1); }
  else if (k === "Home") { e.preventDefault(); goTo(0); }
  else if (k === "End") { e.preventDefault(); goTo(shown.length - 1); }
  else if (k === "u") { e.preventDefault(); goTo(nextOpen()); }
  else if (k === "s") { e.preventDefault(); view = view === "pair" ? "zoomed" : "pair"; show(); }
  else if (k === "z") { e.preventDefault(); setZoom(zoom === 1 ? 2 : zoom === 2 ? 4 : 1); }
  else if (k === "g") { e.preventDefault(); askPosition(); }
  else if (k === "n") { e.preventDefault(); $("note").focus(); }
  else if (k === "m") { e.preventDefault(); askMeasure(); }
  else if (k === "x") { e.preventDefault(); clearRows(); }
});
async function load() {
  const r = await fetch("/api/items");
  if (!r.ok) { status((await r.json()).error || "the findings cannot be read", true); return; }
  all = await r.json();
  for (const i of all) i.savedVerdict = i.verdict || "";
  const tapes = [...new Set(all.map(i => i.tape))];
  $("tape").innerHTML = '<option value="">every tape</option>' + tapes.map(t => `<option>${t}</option>`).join("");
  let s = {};
  try { s = JSON.parse(localStorage.getItem("repair-previews") || "{}"); } catch (e) {}
  if (s.view === "pair" || s.view === "zoomed") view = s.view; if ([1, 2, 4].includes(s.zoom)) zoom = s.zoom;
  // What waits for a verdict is what the page opens on, every tape's, from
  // the first; with nothing waiting it opens where it was left.
  if (all.some(i => !reviewed(i))) { $("filter").value = "open"; refilter(); return; }
  if (s.tape && tapes.includes(s.tape)) $("tape").value = s.tape;
  if (s.filter) $("filter").value = s.filter;
  refilter(s.key);
}
load();
</script></body></html>
""".replace("__BAND__", str(cu.LABEL_BAND)).replace("__ROWS__", str(cu.H))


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

    def items(self, include_dv: bool = False) -> list[dict]:
        with _LOCK:
            with open(os.path.join(self.root, "items.json"), encoding="utf-8") as fh:
                items = json.load(fh)
            reviews = read_reviews(self.root)
            asked = read_requests(self.root)
            hand = read_hand_rows(self.root)
            fields = read_hand_fields(self.root)
        # Rows marked on a frame the previews show no entry for -- one the
        # build kept apart, with why -- are shown on every entry of their
        # finding, to be seen and cleared.
        entries: dict[str, set[int]] = {}
        for i in items:
            entries.setdefault(i.get("finding", i["key"]), set()).add(i["shown"])
        for i in items:
            r = review_of(reviews, i)
            finding = i.get("finding", i["key"])
            i["verdict"], i["note"] = r.get("verdict", ""), r.get("note", "")
            i["asked"] = finding in asked
            marks = hand.get(finding, {})
            i["hand"] = marks.get(i["shown"], [])
            # The field said of them now, for the next build; the still shows
            # the one said when it was drawn (hand_field, hand_fields).
            i["field_said"] = fields.get(finding, {}).get(i["shown"], "")
            i["hand_elsewhere"] = {str(f): rows for f, rows in sorted(marks.items()) if f not in entries[finding]}
            if not include_dv:
                i.pop("dv", None)
            if i.get("repaired"):
                i["repaired"] = {**i["repaired"], "output": os.path.basename(i["repaired"].get("output") or "")}
        return items

    def do_GET(self):
        path = unquote(urlparse(self.path).path)
        if path == "/":
            return self.send(200, PAGE.encode(), "text/html; charset=utf-8")
        if path == "/api/items":
            try:
                return self.send(200, json.dumps(self.items()).encode(), "application/json")
            except (OSError, ValueError) as exc:
                return self.send(503, json.dumps({"error": f"the findings cannot be read: {exc}"}).encode(),
                                 "application/json")
        if path == "/api/context":
            try:
                from PIL import Image
                args = parse_qs(urlparse(self.path).query)
                items = self.items(include_dv=True)
                item = next(i for i in items if i["key"] == args["key"][0])
                if "time" in args:
                    frame = frame_at(args["time"][0], cu.frame_count(item["dv"]))
                else:
                    frame = int(args["frame"][0])
                picture = capture_frame(item, frame)

                def png(arr) -> str:
                    data = io.BytesIO()
                    Image.fromarray(arr).save(data, format="PNG")
                    return "data:image/png;base64," + base64.b64encode(data.getvalue()).decode()
                # A finding's own frame shows the rows marked on its preview
                # too: they and any marked here are the frame's.
                hand, found = read_hand_rows(self.root), manual_key(item["tape"], frame)
                owner = frame_owner(items, item["tape"], frame)
                owned = hand.get(owner.get("finding", owner["key"]), {}).get(frame, []) if owner else []
                rows = merged(owned + hand.get(found, {}).get(frame, []))
                said = read_hand_fields(self.root)
                field = ((said.get(owner.get("finding", owner["key"]), {}).get(frame, "") if owner else "")
                         or said.get(found, {}).get(frame, ""))       # as adopt_explored_marks keeps it
                body = {"frame": frame, "time": bf.hms(frame / cu.FPS), "total": cu.frame_count(item["dv"]),
                        "capture": bf.capture_digest(item["dv"]), "rows": rows, "field": field, "owned": owned,
                        "owner": {"finding": owner.get("finding", owner["key"]), "time": owner["time"],
                                  "field": owner.get("field", "")} if owner else None,
                        "apart": frame - item["shown"], "from": bf.hms(item["shown"] / cu.FPS),
                        "reading": copied_lines(picture, rows), "image": png(picture),
                        "even": png(field_view(picture, "even")), "odd": png(field_view(picture, "odd"))}
                return self.send(200, json.dumps(body).encode(), "application/json")
            except (KeyError, ValueError, OSError, StopIteration) as exc:
                return self.send(400, json.dumps({"error": str(exc) or "finding no longer exists"}).encode(),
                                 "application/json")
        if path.startswith("/stills/"):
            base = os.path.realpath(os.path.join(self.root, "stills"))
            real = os.path.realpath(os.path.join(base, path[len("/stills/"):]))
            if real.startswith(base + os.sep) and os.path.isfile(real):
                with open(real, "rb") as fh:
                    kind = "image/png" if real.endswith(".png") else "image/jpeg"
                    return self.send(200, fh.read(), kind)
        return self.send(404, b"not found", "text/plain")

    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/api/stop":
            # The page's "finished" button: the server stops once this reply is
            # sent, serve_forever returns, and the command that started it ends.
            self.send(200, json.dumps({"stopped": True}).encode(), "application/json")
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            return
        if path not in ("/api/review", "/api/measure", "/api/rows"):
            return self.send(404, b"not found", "text/plain")
        try:
            data = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
            key = str(data["key"])
            items = self.items(include_dv=True)
            item = next((i for i in items if i["key"] == key), None)
            if item is None:
                raise KeyError(f"no finding {key}")
            if path == "/api/rows":
                # Rows are marked on the frame shown; they are cleared from it,
                # or from another frame of the finding with rows marked.
                frame = int(data.get("frame", item["shown"]))
                if data.get("context") and "field" in data:
                    if data.get("capture") != bf.capture_digest(item["dv"]):
                        raise ValueError("capture changed since this frame was displayed; reload it before marking")
                    found = manual_key(item["tape"], frame)
                    owner = frame_owner(items, item["tape"], frame)
                    if owner:
                        # Said of every row the frame shows, all the finding's.
                        record = owner.get("finding", owner["key"])
                        adopt_explored_marks(self.root, item["tape"], frame, record)
                        field = write_hand_field(self.root, record, frame, str(data["field"]))
                        hand = read_hand_rows(self.root)
                        owned = hand.get(record, {}).get(frame, [])
                        return self.send(200, json.dumps({
                            "saved": key, "frame": frame, "rows": merged(owned + hand.get(found, {}).get(frame, [])),
                            "owned": owned, "field": field}).encode(), "application/json")
                    field = write_hand_field(self.root, found, frame, str(data["field"]))
                    marked = read_hand_rows(self.root).get(found, {}).get(frame, [])
                    return self.send(200, json.dumps({"saved": key, "frame": frame, "rows": marked,
                                                      "field": field}).encode(), "application/json")
                rows = None if data.get("clear") else [int(v) for v in data["rows"]]
                if rows is not None and len(rows) != 2:
                    raise ValueError("rows are [first, last]")
                if data.get("context"):
                    if data.get("capture") != bf.capture_digest(item["dv"]):
                        raise ValueError("capture changed since this frame was displayed; reload it before marking")
                    picture = capture_frame(item, frame)
                    found = manual_key(item["tape"], frame)
                    owner = frame_owner(items, item["tape"], frame)
                    if owner:
                        # Marked as on the finding's preview; cleared, every row the frame shows.
                        record = owner.get("finding", owner["key"])
                        adopt_explored_marks(self.root, item["tape"], frame, record)
                        owned = write_hand_rows(self.root, record, item["tape"], frame, rows)
                        marked = merged(owned + read_hand_rows(self.root).get(found, {}).get(frame, []))
                        field = read_hand_fields(self.root).get(record, {}).get(frame, "")
                        return self.send(200, json.dumps({"saved": key, "frame": frame, "rows": marked,
                                                          "owned": owned, "field": field,
                                                          "reading": copied_lines(picture, marked)}).encode(),
                                         "application/json")
                    marked = write_hand_rows(self.root, found, item["tape"], frame, rows)
                    field = read_hand_fields(self.root).get(found, {}).get(frame, "")
                    return self.send(200, json.dumps({"saved": key, "frame": frame, "rows": marked, "field": field,
                                                      "reading": copied_lines(picture, marked)}).encode(),
                                     "application/json")
                if frame != item["shown"] and (rows is not None or frame not in [
                        int(f) for f in item.get("hand_elsewhere", {})]):
                    raise ValueError(f"rows are marked on the frame shown, f{item['shown']}; "
                                     f"f{frame} has none of this finding's to clear")
                marked = write_hand_rows(self.root, item.get("finding", key), item["tape"], frame, rows)
                field = read_hand_fields(self.root).get(item.get("finding", key), {}).get(frame, "")
                return self.send(200, json.dumps({"saved": key, "frame": frame, "rows": marked,
                                                  "field": field}).encode(), "application/json")
            if path == "/api/measure":
                write_request(self.root, item.get("finding", key), item["tape"], bool(data.get("on")))
            else:
                if item.get("manual") and not item.get("hand_field") and data.get("verdict") == "field":
                    raise ValueError("the rows marked are damaged in both fields, as far as you said: the other "
                                     "field cannot mend them -- explore the frame and say which field (f)")
                write_review(self.root, key, item["tape"], str(data.get("verdict") or ""),
                             str(data.get("note") or ""), item.get("fill_id", ""))
        except (KeyError, ValueError, TypeError, OSError) as exc:
            return self.send(400, json.dumps({"error": str(exc)}).encode(), "application/json")
        return self.send(200, json.dumps({"saved": key}).encode(), "application/json")


def serve(d: str, port: int = 0) -> ThreadingHTTPServer:
    handler = type("BoundHandler", (Handler,), {"root": d})
    return ThreadingHTTPServer(("127.0.0.1", port), handler)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="choose the findings and draw each beside its fill")
    b.add_argument("--findings", help="the findings tree (build_dropout_findings.py --root)")
    b.add_argument("--dir", help="where the previews and their verdicts are kept")
    b.add_argument("--session", help="instead of those two: a repair session (apply_repairs.py session start) -- "
                                     "its tape alone, drawn from its DV into its own previews folder")
    b.add_argument("--jobs", type=int, default=4, help="findings drawn at once (default: 4)")
    b.add_argument("--repair-again", type=int, action="append", default=[], metavar="N",
                   help="with --session: preview frame N though an earlier repair of the DV made it, to repair it "
                        "on top (apply_repairs.py session plan/run --repair-again N); again for more")
    s = sub.add_parser("serve", help="the review page")
    s.add_argument("--dir", required=True)
    s.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"(default: {DEFAULT_PORT})")
    s.add_argument("--no-open", action="store_true", help="do not open a browser")
    r = sub.add_parser("report", help="REPORT.md from the verdicts")
    r.add_argument("--dir", required=True)
    args = p.parse_args(argv)
    if args.cmd == "build":
        if args.session and (args.findings or args.dir) or not args.session and not (args.findings and args.dir):
            print("[ERROR] build takes --findings and --dir, or --session alone", file=sys.stderr)
            print(f"Try '{p.prog} build --help' for more information.", file=sys.stderr)
            return 2
        if args.repair_again and not args.session:
            print("[ERROR] --repair-again is for a session's build (--session): only a session's run repairs "
                  "a frame again", file=sys.stderr)
            return 2
        if not shutil.which("ffmpeg"):
            print("[ERROR] build needs ffmpeg", file=sys.stderr)
            return 2
        only = None
        if args.session:
            try:
                only = session_capture(os.path.abspath(os.path.expanduser(args.session)))
            except ValueError as exc:
                print(f"[ERROR] {exc}", file=sys.stderr)
                return 1
            findings, d = only.pop("findings"), os.path.join(only["session"], SESSION_PREVIEWS)
        else:
            findings, d = (os.path.abspath(os.path.expanduser(x)) for x in (args.findings, args.dir))
        if not os.path.isfile(os.path.join(findings, "REVIEW_PLAN.md")):
            print(f"[ERROR] no findings tree at {findings} (no REVIEW_PLAN.md)", file=sys.stderr)
            return 2
        try:
            drawn_for = built_for(d)
        except (OSError, ValueError) as exc:
            print(f"[ERROR] {exc}", file=sys.stderr)
            return 1
        if drawn_for != only and (drawn_for or os.path.exists(os.path.join(d, "items.json"))):
            print(f"[ERROR] the previews in {d} are drawn for "
                  + (f"the session {drawn_for.get('session')}" if drawn_for else "the findings tree's captures")
                  + (f", not the session {only['session']}" if only else ": build them with --session"), file=sys.stderr)
            return 1
        if only:
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, CAPTURE), "w", encoding="utf-8") as fh:
                json.dump(only, fh, indent=2)
                fh.write("\n")
        return build(findings, d, args.jobs, again=args.repair_again)
    d = os.path.abspath(os.path.expanduser(args.dir))
    if not os.path.exists(os.path.join(d, "items.json")):
        print(f"[ERROR] no items.json in {d}: build first", file=sys.stderr)
        return 2
    if args.cmd == "report":
        report(d)
        print(f"Report: {os.path.join(d, 'REPORT.md')}")
        return 0
    decided = [e for e in decided_left_out(d) if not repaired_before(e)]
    if decided:
        print(f"Not on the page, though you decided on them ({len(decided)}):")
        for line in left_out_lines(decided):
            print(f"   {line}")
        if any(not e.get("note") for e in decided):
            print(f"   {LEFT_HAND_STEPS}")
    kept = [e for e in read_left_out(d) if repaired_before(e)]
    if kept:
        print(repaired_line(kept))
    server = serve(d, args.port)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"Review: {url}   (the page's \"finished: stop the page\" button stops it, or Ctrl-C here)", flush=True)
    if not args.no_open:
        webbrowser.open(url)
    try:
        server.serve_forever()
        print("Stopped from the page.", flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
